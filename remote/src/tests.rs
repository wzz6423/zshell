use super::*;
use crate::daemon::Daemon;
use serde_json::Value;
use std::os::unix::fs::PermissionsExt;

struct Fixture {
    daemon: Arc<Daemon>,
    root: PathBuf,
    project: PathBuf,
    other: PathBuf,
}
impl Fixture {
    fn new() -> Self {
        let root = std::env::temp_dir().join(format!("zshell-remote-test-{}", new_id().unwrap()));
        let project = root.join("远端 project");
        let other = root.join("other");
        fs::create_dir_all(&project).unwrap();
        fs::create_dir(&other).unwrap();
        Self {
            daemon: Daemon::new(&root.join("state")).unwrap(),
            root,
            project,
            other,
        }
    }

    fn request(&self, kind: &str, id: &str) -> Frame {
        let mut frame = Frame::new(kind);
        frame.project = Some(self.project.to_str().unwrap().into());
        frame.session_id = Some(id.into());
        frame
    }

    fn create(&self, id: &str, command: Vec<&str>) -> Value {
        let mut frame = self.request("create", id);
        frame.command = Some(command.into_iter().map(str::to_owned).collect());
        self.daemon.request(&frame).unwrap()
    }

    fn attach(&self, id: &str, columns: u16, rows: u16) -> (Stream, Vec<u8>, String) {
        let (client, server) = UnixStream::pair().unwrap();
        let daemon = self.daemon.clone();
        thread::spawn(move || {
            let _ = daemon.handle(Stream::Unix(server));
        });
        let mut stream = Stream::Unix(client);
        stream
            .deadlines(Duration::from_secs(4), Duration::from_secs(4))
            .unwrap();
        client_handshake(&mut stream).unwrap();
        let mut request = self.request("attach", id);
        let client_id = new_id().unwrap();
        request.client_id = Some(client_id.clone());
        request.columns = Some(columns);
        request.rows = Some(rows);
        write_frame(&mut stream, &request).unwrap();
        let attached = read_frame(&mut stream).unwrap();
        assert_eq!(attached.kind, "attached", "{attached:?}");
        let snapshot = collect_until(&mut stream, |frame, _| frame.kind == "snapshotEnd");
        (stream, snapshot, client_id)
    }

    fn get(&self, id: &str) -> Value {
        self.daemon.request(&self.request("get", id)).unwrap()
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.daemon.request(&Frame::new("shutdown"));
        thread::sleep(Duration::from_millis(650));
        let _ = fs::remove_dir_all(&self.root);
    }
}

fn collect_until(stream: &mut Stream, mut predicate: impl FnMut(&Frame, &[u8]) -> bool) -> Vec<u8> {
    let mut output = Vec::new();
    for _ in 0..16384 {
        let frame = read_frame(stream).unwrap();
        if matches!(frame.kind.as_str(), "snapshot" | "output") {
            output.extend(
                STANDARD
                    .decode(frame.data.as_deref().unwrap_or(""))
                    .unwrap(),
            );
        }
        assert!(frame.error.is_none(), "{frame:?}");
        if predicate(&frame, &output) {
            return output;
        }
    }
    panic!(
        "Expected remote output did not arrive after {} bytes",
        output.len()
    );
}

fn input(stream: &mut Stream, text: &str) {
    let mut frame = Frame::new("input");
    frame.data = Some(STANDARD.encode(text));
    write_frame(stream, &frame).unwrap();
}

#[test]
fn profile_context_tracks_the_real_foreground_process_and_directory() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let (mut stream, _, _) = fixture.attach(&id, 80, 24);
    input(&mut stream, "cd ../other; printf '\\nPROFILE_READY\\n'\r");
    collect_until(&mut stream, |_, output| {
        output
            .windows(15)
            .any(|bytes| bytes == b"PROFILE_READY\r\n")
    });
    let context = fixture.get(&id)["profileContext"].clone();
    assert!(context["host"]
        .as_str()
        .is_some_and(|value| !value.is_empty()));
    assert!(context["user"]
        .as_str()
        .is_some_and(|value| !value.is_empty()));
    assert_eq!(
        fs::canonicalize(context["directory"].as_str().unwrap()).unwrap(),
        fs::canonicalize(&fixture.other).unwrap()
    );

    input(&mut stream, "/bin/sleep 3\r");
    let mut foreground = false;
    for _ in 0..30 {
        let context = fixture.get(&id)["profileContext"].clone();
        if context["program"]
            .as_str()
            .is_some_and(|value| value.ends_with("/sleep"))
        {
            foreground = true;
            break;
        }
        thread::sleep(Duration::from_millis(50));
    }
    assert!(foreground, "foreground executable was not reported");
    write_frame(&mut stream, &Frame::new("ping")).unwrap();
    loop {
        let frame = read_frame(&mut stream).unwrap();
        if frame.kind == "pong" {
            assert!(frame.result.unwrap()["profileContext"]["program"]
                .as_str()
                .is_some_and(|value| value.ends_with("/sleep")));
            break;
        }
    }
    stream.shutdown();
}

#[test]
fn zsh_completions_use_remote_pty_and_clean_up_after_exit() {
    if !crate::pty::login_shell().ends_with("/zsh") {
        eprintln!("Skipping zsh completion session test: login shell is not zsh");
        return;
    }
    let fixture = Fixture::new();
    let home = fixture.root.join("shell ' home");
    fs::create_dir(&home).unwrap();
    let dump = home.join("buffer");
    let sentinel = home.join("executed");
    let quote = |path: &Path| format!("'{}'", path.to_string_lossy().replace('\'', "'\\''"));
    let config = format!(
        "bindkey -e; PROMPT='READY> '; RPROMPT=''; HISTFILE=/dev/null\n\
         autoload -Uz compinit; compinit -D -i\n\
         _fixture() {{ compadd alpha bravo; }}; compdef _fixture zfixture\n\
         zfixture() {{ print ran >| {}; }}\n\
         _dump() {{ print -rn -- \"$BUFFER\" >| {}; }}; zle -N _dump; bindkey '^T' _dump\n",
        quote(&sentinel),
        quote(&dump)
    );
    fs::write(home.join(".zshrc"), &config).unwrap();
    let id = new_id().unwrap();
    let mut request = fixture.request("create", &id);
    request.shell_completions = Some(true);
    request.environment = Some(
        [
            ("HOME".into(), home.to_string_lossy().into_owned()),
            ("ZDOTDIR".into(), home.to_string_lossy().into_owned()),
            ("LC_ALL".into(), "en_US.UTF-8".into()),
        ]
        .into(),
    );
    fixture.daemon.request(&request).unwrap();
    let state = fixture.root.join("state");
    let integration = fs::read_dir(&state)
        .unwrap()
        .map(|entry| entry.unwrap().path())
        .find(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with("shell-completions-")
        })
        .expect("private completion integration exists while the shell is running");
    assert_eq!(
        fs::metadata(&integration).unwrap().permissions().mode() & 0o777,
        0o700
    );

    let (mut active, snapshot, _) = fixture.attach(&id, 80, 24);
    if !String::from_utf8_lossy(&snapshot).contains("READY> ") {
        collect_until(&mut active, |_, output| {
            String::from_utf8_lossy(output).contains("READY> ")
        });
    }
    input(&mut active, "zfixture ");
    collect_until(&mut active, |_, output| {
        String::from_utf8_lossy(output).contains("alpha")
    });
    let (mut inactive, _, _) = fixture.attach(&id, 80, 24);
    input(&mut inactive, "UNWANTED");
    write_frame(&mut inactive, &Frame::new("ping")).unwrap();
    collect_until(&mut inactive, |frame, _| frame.kind == "pong");
    input(&mut active, "\t");
    collect_until(&mut active, |_, output| {
        String::from_utf8_lossy(output).contains("bravo")
    });
    input(&mut active, "\u{1b}[C\r\u{14}");
    let deadline = Instant::now() + Duration::from_secs(4);
    while !dump.exists() && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(fs::read_to_string(&dump).unwrap(), "zfixture bravo ");
    assert!(
        !sentinel.exists(),
        "accepting a completion must not execute it"
    );
    assert_eq!(fs::read_to_string(home.join(".zshrc")).unwrap(), config);

    input(&mut active, "\u{15}exit\r");
    let deadline = Instant::now() + Duration::from_secs(4);
    while integration.exists() && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
    assert!(
        !integration.exists(),
        "session resources must be removed after shell exit"
    );
    inactive.shutdown();
    active.shutdown();
}

#[test]
fn real_pty_survives_disconnect_replays_and_accepts_input() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    let original = fixture.create(&id, vec!["/bin/sh", "-i"]);
    let pid = original["pid"].as_i64().unwrap();
    let (mut first, _, _) = fixture.attach(&id, 80, 24);
    input(&mut first, "printf '\\nBEFORE_MARK\\n'; sleep 0.25; printf 'OFFLINE_MARK\\n'; sleep 0.25; printf 'AFTER_MARK\\n'\r");
    collect_until(&mut first, |_, output| {
        output
            .windows(15)
            .any(|bytes| bytes == b"\r\nBEFORE_MARK\r\n")
    });
    first.shutdown();
    thread::sleep(Duration::from_millis(650));
    assert_eq!(fixture.get(&id)["pid"].as_i64(), Some(pid));
    assert_eq!(fixture.get(&id)["running"], true);
    let (mut second, snapshot, _) = fixture.attach(&id, 80, 24);
    let snapshot = String::from_utf8_lossy(&snapshot);
    for marker in ["BEFORE_MARK", "OFFLINE_MARK", "AFTER_MARK"] {
        assert!(snapshot.contains(marker), "Missing {marker}");
    }
    input(&mut second, "printf '\\nINPUT_OK\\n'\r");
    let output = collect_until(&mut second, |_, output| {
        output.windows(12).any(|bytes| bytes == b"\r\nINPUT_OK\r\n")
    });
    assert!(output.windows(8).any(|bytes| bytes == b"INPUT_OK"));
    second.shutdown();
}

#[test]
fn attach_caps_colored_scrollback_and_finishes_snapshot_on_both_screens() {
    let fixture = Fixture::new();
    let line = format!(
        "{}\r\n",
        "\x1b[38;2;101;102;103;48;2;111;112;113mX\x1b[38;2;201;202;203;48;2;211;212;213mY"
            .repeat(256)
    );
    for alternate in [false, true] {
        let id = new_id().unwrap();
        let path = fixture.root.join("colored-output");
        let mut bytes = line.repeat(1100).into_bytes();
        bytes.extend_from_slice(b"\x1b[0mLATEST PRIMARY");
        if alternate {
            bytes.extend_from_slice(b"\x1b[?1049h\x1b[HLATEST ALTERNATE");
        }
        bytes.extend_from_slice(
            b"\x1b[?2004h\x1b[?1003h\x1b[?25l\x1b[>1u\x1b[>3u\x1b[=31u\x1b[3;7H\x1b[38;2;",
        );
        fs::write(&path, &bytes).unwrap();
        let mut create = fixture.request("create", &id);
        create.columns = Some(512);
        create.rows = Some(6);
        create.command = Some(vec!["/bin/cat".into(), path.to_str().unwrap().into()]);
        fixture.daemon.request(&create).unwrap();
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let info = fixture.get(&id);
            if info["running"] == false
                && info["totalOutputBytes"].as_u64().unwrap() >= bytes.len() as u64
            {
                break;
            }
            assert!(Instant::now() < deadline, "Colored output did not drain");
            thread::sleep(Duration::from_millis(20));
        }
        let (stream, snapshot, client_id) = fixture.attach(&id, 512, 6);
        assert!(snapshot.len() <= MAX_SNAPSHOT, "{}", snapshot.len());
        assert!(snapshot.windows(14).any(|bytes| bytes == b"LATEST PRIMARY"));
        assert!(snapshot.ends_with(b"\x1b[38;2;"));
        assert_eq!(fixture.get(&id)["clientCount"], 1);
        assert_eq!(fixture.get(&id)["activeClientId"], client_id);
        let mut restored = crate::terminal::Terminal::new(512, 6).unwrap();
        restored.feed(&snapshot, false);
        assert!(restored.viewport_footer().contains(if alternate {
            "LATEST ALTERNATE"
        } else {
            "LATEST PRIMARY"
        }));
        let replies = restored.feed(
            b"100;101;102mZ\x1b[6n\x1b[?2004$p\x1b[?1003$p\x1b[?25$p\x1b[?u",
            true,
        );
        for reply in [
            b"\x1b[3;8R".as_slice(),
            b"\x1b[?2004;1$y",
            b"\x1b[?1003;1$y",
            b"\x1b[?25;2$y",
            b"\x1b[?3u",
        ] {
            assert!(
                replies.windows(reply.len()).any(|bytes| bytes == reply),
                "{replies:?}"
            );
        }
        if alternate {
            restored.feed(b"\x1b[?1049l", false);
            assert!(restored.viewport_footer().contains("LATEST PRIMARY"));
        }
        stream.shutdown();
        let deadline = Instant::now() + Duration::from_secs(4);
        while fixture.get(&id)["clientCount"] != 0 {
            assert!(Instant::now() < deadline, "Attachment was not removed");
            thread::sleep(Duration::from_millis(20));
        }
        assert!(fixture.get(&id)["activeClientId"].is_null());
    }
}

#[test]
fn two_clients_share_output_and_only_active_client_resizes_or_types() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let (mut first, _, first_id) = fixture.attach(&id, 80, 24);
    let (mut second, _, second_id) = fixture.attach(&id, 100, 30);
    assert_eq!(fixture.get(&id)["clientCount"], 2);
    assert_eq!(fixture.get(&id)["columns"], 80);
    let mut resize = Frame::new("resize");
    resize.columns = Some(120);
    resize.rows = Some(35);
    write_frame(&mut second, &resize).unwrap();
    collect_until(&mut second, |frame, _| {
        frame.kind == "state"
            && frame
                .result
                .as_ref()
                .is_some_and(|info| info["activeClientId"] == first_id)
    });
    assert_eq!(fixture.get(&id)["columns"], 80);
    input(&mut second, ": > inactive-client-sentinel\r");
    write_frame(&mut second, &Frame::new("ping")).unwrap();
    collect_until(&mut second, |frame, _| frame.kind == "pong");
    assert!(!fixture.project.join("inactive-client-sentinel").exists());
    write_frame(&mut second, &Frame::new("claim")).unwrap();
    collect_until(&mut second, |frame, _| {
        frame.kind == "state"
            && frame
                .result
                .as_ref()
                .is_some_and(|info| info["activeClientId"] == second_id)
    });
    assert_eq!(fixture.get(&id)["columns"], 120);
    assert_eq!(fixture.get(&id)["rows"], 35);
    input(&mut second, "printf '\\nSHARED_MARK\\n'; stty size\r");
    let first_output = collect_until(&mut first, |_, output| {
        output.windows(13).any(|bytes| bytes == b"SHARED_MARK\r\n")
    });
    let second_output = collect_until(&mut second, |_, output| {
        output.windows(8).any(|bytes| bytes == b"35 120\r\n")
    });
    for output in [first_output, second_output] {
        assert!(!String::from_utf8_lossy(&output).contains("SHOULD_NOT_TYPE"));
    }
    second.shutdown();
    thread::sleep(Duration::from_millis(100));
    assert_eq!(fixture.get(&id)["clientCount"], 1);
    assert_eq!(fixture.get(&id)["activeClientId"], first_id);
    assert_eq!(fixture.get(&id)["columns"], 80);
    first.shutdown();
    thread::sleep(Duration::from_millis(100));
    assert_eq!(fixture.get(&id)["clientCount"], 0);
}

#[test]
fn slow_client_is_disconnected_without_blocking_the_active_client() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let (mut fast, _, fast_id) = fixture.attach(&id, 80, 24);
    let (slow, _, _) = fixture.attach(&id, 80, 24);
    input(&mut fast, "i=0; while [ $i -lt 64 ]; do dd if=/dev/zero bs=65536 count=1 2>/dev/null; sleep 0.01; i=$((i + 1)); done; printf '\\nBACKPRESSURE_DONE\\n'\r");
    let marker = b"BACKPRESSURE_DONE\r\n";
    let output = collect_until(&mut fast, |_, output| {
        let start = output.len().saturating_sub(16 * 1024 + marker.len());
        output[start..]
            .windows(marker.len())
            .any(|bytes| bytes == marker)
    });
    assert!(output.len() >= 4 * 1024 * 1024);
    for _ in 0..20 {
        if fixture.get(&id)["clientCount"] == 1 {
            break;
        }
        thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(fixture.get(&id)["clientCount"], 1);
    assert_eq!(fixture.get(&id)["activeClientId"], fast_id);
    assert_eq!(fixture.get(&id)["running"], true);
    slow.shutdown();
    fast.shutdown();
}

#[test]
fn reconnecting_the_same_client_replaces_only_its_old_attachment() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let (first, _, client_id) = fixture.attach(&id, 80, 24);
    let (client, server) = UnixStream::pair().unwrap();
    let daemon = fixture.daemon.clone();
    thread::spawn(move || {
        let _ = daemon.handle(Stream::Unix(server));
    });
    let mut second = Stream::Unix(client);
    second
        .deadlines(Duration::from_secs(4), Duration::from_secs(4))
        .unwrap();
    client_handshake(&mut second).unwrap();
    let mut request = fixture.request("attach", &id);
    request.client_id = Some(client_id.clone());
    write_frame(&mut second, &request).unwrap();
    assert_eq!(read_frame(&mut second).unwrap().kind, "attached");
    collect_until(&mut second, |frame, _| frame.kind == "snapshotEnd");
    first.shutdown();
    thread::sleep(Duration::from_millis(100));
    assert_eq!(fixture.get(&id)["clientCount"], 1);
    assert_eq!(fixture.get(&id)["activeClientId"], client_id);
    input(&mut second, "printf '\\nREPLACED_OK\\n'\r");
    collect_until(&mut second, |_, output| {
        output
            .windows(15)
            .any(|bytes| bytes == b"\r\nREPLACED_OK\r\n")
    });
    second.shutdown();
}

#[test]
fn exited_sessions_release_resources_without_losing_replay() {
    let test = "tests::exited_sessions_release_resources_without_losing_replay";
    if !isolated_resource_probe(test) {
        return;
    }
    let fixture = Fixture::new();
    let baseline = session_resource_counts();
    let sessions: Vec<_> = (0..6)
        .map(|_| {
            let id = new_id().unwrap();
            fixture.create(&id, vec!["/bin/sh", "-c", "count=0; while [ $count -lt 2048 ]; do printf 'drain-padding\\n'; count=$((count + 1)); done; printf 'exit-history\\nXYZ'; exit 7"]);
            id
        })
        .collect();
    let deadline = Instant::now() + Duration::from_secs(6);
    while sessions.iter().any(|id| fixture.get(id)["running"] == true) {
        assert!(Instant::now() < deadline, "Sessions did not exit");
        thread::sleep(Duration::from_millis(20));
    }
    wait_for_session_resources(baseline);
    let padding = b"drain-padding";
    let final_output = b"exit-history\r\nXYZ";
    for id in sessions {
        assert!(
            fixture.get(&id)["totalOutputBytes"].as_u64().unwrap()
                >= (2048 * (padding.len() + 2) + final_output.len()) as u64
        );
        let (mut stream, snapshot, _) = fixture.attach(&id, 100, 30);
        assert_eq!(fixture.get(&id)["columns"], 100);
        assert_eq!(fixture.get(&id)["rows"], 30);
        assert_eq!(
            snapshot
                .split(|byte| *byte == b'\n')
                .filter(|line| line.windows(padding.len()).any(|bytes| bytes == padding))
                .count(),
            2048,
            "Every padding line must survive output drain and replay"
        );
        assert!(String::from_utf8_lossy(&snapshot).contains("exit-history"));
        assert!(String::from_utf8_lossy(&snapshot).contains("XYZ"));
        collect_until(&mut stream, |frame, _| {
            if frame.kind != "exited" {
                return false;
            }
            assert_eq!(frame.exit_code, Some(7));
            true
        });
        stream.shutdown();
    }
}

#[test]
fn session_resources_wait_for_child_exit_and_output_drain() {
    let test = "tests::session_resources_wait_for_child_exit_and_output_drain";
    if !isolated_resource_probe(test) {
        return;
    }
    let fixture = Fixture::new();
    let baseline = session_resource_counts();
    let id = new_id().unwrap();
    fixture.create(
        &id,
        vec![
            "/bin/sh",
            "-c",
            "exec 0<&- 1>&- 2>&-; : > closed; while [ ! -f release ]; do sleep 0.02; done; exit 9",
        ],
    );
    let deadline = Instant::now() + Duration::from_secs(4);
    while !fixture.project.join("closed").exists() {
        assert!(
            Instant::now() < deadline,
            "Child did not close its standard streams"
        );
        thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(fixture.get(&id)["running"], true);
    // Active PTY owns master + wake_rx + wake_tx (3 FDs), all released on close.
    assert_eq!(session_resource_counts().0, baseline.0 + 3);
    fs::write(fixture.project.join("release"), "").unwrap();
    wait_for_session_resources(baseline);
    assert_eq!(fixture.get(&id)["exitCode"], 9);

    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-c", "(trap '' HUP; : > ready; while [ ! -f drain ]; do sleep 0.02; done; printf 'BACKGROUND_DRAIN\\n') & while [ ! -f ready ]; do sleep 0.02; done; wait; exit 7"]);
    let deadline = Instant::now() + Duration::from_secs(6);
    while !fixture.project.join("ready").exists() {
        assert!(
            Instant::now() < deadline,
            "Background process did not start"
        );
        thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(session_resource_counts().0, baseline.0 + 3);
    fs::write(fixture.project.join("drain"), "").unwrap();
    wait_for_session_resources(baseline);
    let (mut stream, snapshot, _) = fixture.attach(&id, 80, 24);
    assert!(String::from_utf8_lossy(&snapshot).contains("BACKGROUND_DRAIN"));
    collect_until(&mut stream, |frame, _| {
        if frame.kind != "exited" {
            return false;
        }
        assert_eq!(frame.exit_code, Some(7));
        true
    });
    stream.shutdown();
}

#[cfg(target_os = "linux")]
#[test]
fn exited_session_drains_background_output_after_reaper_timeout() {
    let test = "tests::exited_session_drains_background_output_after_reaper_timeout";
    if !isolated_resource_probe(test) {
        return;
    }
    let fixture = Fixture::new();
    let baseline = session_resource_counts();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-c", "(trap '' HUP; : > ready; while [ ! -f drain ]; do sleep 0.02; done; printf 'LATE_DRAIN\\n') & while [ ! -f ready ]; do sleep 0.02; done; exit 7"]);
    let deadline = Instant::now() + Duration::from_secs(6);
    while fixture.get(&id)["running"] == true {
        assert!(Instant::now() < deadline, "Parent shell did not exit");
        thread::sleep(Duration::from_millis(20));
    }
    assert_eq!(session_resource_counts().0, baseline.0 + 3);
    fs::write(fixture.project.join("drain"), "").unwrap();
    wait_for_session_resources(baseline);
    let (stream, snapshot, _) = fixture.attach(&id, 80, 24);
    assert!(String::from_utf8_lossy(&snapshot).contains("LATE_DRAIN"));
    assert_eq!(fixture.get(&id)["exitCode"], 7);
    stream.shutdown();
}

pub(crate) fn isolated_resource_probe(test: &str) -> bool {
    if std::env::var("ZSHELL_RESOURCE_PROBE").as_deref() == Ok(test) {
        return true;
    }
    let output = Command::new(std::env::current_exe().unwrap())
        .args(["--exact", test, "--nocapture"])
        .env("ZSHELL_RESOURCE_PROBE", test)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    false
}

pub(crate) fn wait_for_session_resources(baseline: (usize, usize)) {
    let deadline = Instant::now() + Duration::from_secs(4);
    loop {
        let resources = session_resource_counts();
        if resources == baseline {
            return;
        }
        assert!(
            Instant::now() < deadline,
            "Exited sessions retained resources (file descriptors, threads): baseline={baseline:?}, exited={resources:?}"
        );
        thread::sleep(Duration::from_millis(20));
    }
}

pub(crate) fn session_resource_counts() -> (usize, usize) {
    #[cfg(target_os = "linux")]
    {
        (
            fs::read_dir("/proc/self/fd").unwrap().count(),
            fs::read_dir("/proc/self/task").unwrap().count(),
        )
    }
    #[cfg(target_os = "macos")]
    {
        let pid = std::process::id().to_string();
        let files = Command::new("/usr/sbin/lsof")
            .args(["-nP", "-p", &pid, "-Ff"])
            .output()
            .unwrap();
        assert!(files.status.success());
        let threads = Command::new("/bin/ps")
            .args(["-M", "-p", &pid])
            .output()
            .unwrap();
        assert!(threads.status.success());
        (
            String::from_utf8_lossy(&files.stdout)
                .lines()
                .filter(|line| {
                    line.strip_prefix('f')
                        .is_some_and(|fd| fd.parse::<u32>().is_ok())
                })
                .count(),
            String::from_utf8_lossy(&threads.stdout).lines().count() - 1,
        )
    }
}

#[test]
fn reconnect_recovers_input_after_pty_write_timeout() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    let original = fixture.create(
        &id,
        vec![
            "/bin/sh",
            "-c",
            "stty raw -echo min 0 time 1; printf 'INPUT_READY'; \
             while [ ! -f input-release ]; do dd bs=4096 count=1 of=/dev/null 2>/dev/null; sleep 0.2; done; \
             stty min 1 time 0; printf 'INPUT_RESUMED'; exec cat",
        ],
    );
    let (mut first, snapshot, _) = fixture.attach(&id, 80, 24);
    if !String::from_utf8_lossy(&snapshot).contains("INPUT_READY") {
        collect_until(&mut first, |_, output| {
            output.windows(11).any(|bytes| bytes == b"INPUT_READY")
        });
    }
    let mut frame = Frame::new("input");
    frame.data = Some(STANDARD.encode(vec![b'x'; MAX_INPUT / 2]));
    let started = Instant::now();
    write_frame(&mut first, &frame).unwrap();
    loop {
        match read_frame(&mut first) {
            Ok(frame) => assert!(frame.error.is_none(), "{frame:?}"),
            Err(error) => {
                assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
                break;
            }
        }
    }
    assert!(started.elapsed() >= Duration::from_secs(2));
    assert_eq!(fixture.get(&id)["running"], true);
    let (mut second, _, _) = fixture.attach(&id, 80, 24);
    fs::write(fixture.project.join("input-release"), "").unwrap();
    collect_until(&mut second, |_, output| {
        output.windows(13).any(|bytes| bytes == b"INPUT_RESUMED")
    });
    input(&mut second, "RECOVERED_INPUT");
    collect_until(&mut second, |_, output| {
        output.windows(15).any(|bytes| bytes == b"RECOVERED_INPUT")
    });
    assert_eq!(fixture.get(&id)["running"], true);
    assert_eq!(fixture.get(&id)["pid"], original["pid"]);
    second.shutdown();
}

#[test]
fn reconnect_discards_input_queued_before_pty_write_failure() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    let original = fixture.create(
        &id,
        vec![
            "/bin/sh",
            "-c",
            "stty raw -echo; printf 'INPUT_READY'; while [ ! -f input-release ]; do sleep 0.02; done; exec cat",
        ],
    );
    let (mut first, snapshot, _) = fixture.attach(&id, 80, 24);
    if !String::from_utf8_lossy(&snapshot).contains("INPUT_READY") {
        collect_until(&mut first, |_, output| {
            output.windows(11).any(|bytes| bytes == b"INPUT_READY")
        });
    }
    for (byte, length) in [(b'x', MAX_INPUT / 2), (b'y', MAX_INPUT / 4)] {
        let mut frame = Frame::new("input");
        frame.data = Some(STANDARD.encode(vec![byte; length]));
        write_frame(&mut first, &frame).unwrap();
    }
    write_frame(&mut first, &Frame::new("ping")).unwrap();
    collect_until(&mut first, |frame, _| frame.kind == "pong");
    loop {
        match read_frame(&mut first) {
            Ok(frame) => assert!(frame.error.is_none(), "{frame:?}"),
            Err(error) => {
                assert_eq!(error.kind(), io::ErrorKind::UnexpectedEof);
                break;
            }
        }
    }
    let (mut second, _, _) = fixture.attach(&id, 80, 24);
    let deadline = Instant::now() + Duration::from_millis(2300);
    while Instant::now() < deadline {
        write_frame(&mut second, &Frame::new("ping")).unwrap();
        collect_until(&mut second, |frame, _| frame.kind == "pong");
        thread::sleep(Duration::from_millis(50));
    }
    fs::write(fixture.project.join("input-release"), "").unwrap();
    for (index, length) in [64 * 1024, 64 * 1024, 72 * 1024].into_iter().enumerate() {
        let mut recovered = vec![b'z'; length];
        if index == 2 {
            recovered.extend_from_slice(b"RECOVERED_INPUT");
        }
        let mut frame = Frame::new("input");
        frame.data = Some(STANDARD.encode(recovered));
        write_frame(&mut second, &frame).unwrap();
    }
    let output = collect_until(&mut second, |_, output| {
        output.windows(15).any(|bytes| bytes == b"RECOVERED_INPUT")
    });
    assert!(!output.contains(&b'y'), "Stale input reached the PTY");
    assert_eq!(fixture.get(&id)["running"], true);
    assert_eq!(fixture.get(&id)["pid"], original["pid"]);
    second.shutdown();
}

#[test]
fn reconnect_and_input_during_exit_preserve_final_output() {
    let fixture = Fixture::new();
    for _ in 0..8 {
        let id = new_id().unwrap();
        fixture.create(
            &id,
            vec![
                "/bin/sh",
                "-c",
                "stty -echo; printf 'READY\\n'; read -r line; printf 'FINAL_DRAIN\\n'; exit 7",
            ],
        );
        let (mut first, _, client_id) = fixture.attach(&id, 80, 24);
        let (client, server) = UnixStream::pair().unwrap();
        let daemon = fixture.daemon.clone();
        thread::spawn(move || {
            let _ = daemon.handle(Stream::Unix(server));
        });
        let mut second = Stream::Unix(client);
        second
            .deadlines(Duration::from_secs(4), Duration::from_secs(4))
            .unwrap();
        client_handshake(&mut second).unwrap();
        let writer = thread::spawn(move || {
            let mut frame = Frame::new("input");
            frame.data = Some(STANDARD.encode("finish\r"));
            let _ = write_frame(&mut first, &frame);
            first.shutdown();
        });
        let mut request = fixture.request("attach", &id);
        request.client_id = Some(client_id);
        write_frame(&mut second, &request).unwrap();
        assert_eq!(read_frame(&mut second).unwrap().kind, "attached");
        input(&mut second, "finish\r");
        let output = collect_until(&mut second, |frame, _| {
            if frame.kind != "exited" {
                return false;
            }
            assert_eq!(frame.exit_code, Some(7));
            true
        });
        assert!(String::from_utf8_lossy(&output).contains("FINAL_DRAIN"));
        writer.join().unwrap();
        let mut resize = Frame::new("resize");
        resize.columns = Some(100);
        resize.rows = Some(30);
        write_frame(&mut second, &resize).unwrap();
        write_frame(&mut second, &Frame::new("claim")).unwrap();
        input(&mut second, ": > input-after-exit\r");
        write_frame(&mut second, &Frame::new("ping")).unwrap();
        collect_until(&mut second, |frame, _| frame.kind == "pong");
        assert!(!fixture.project.join("input-after-exit").exists());
        second.shutdown();
    }
}

#[test]
fn exit_status_is_preserved_for_a_later_attachment() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(
        &id,
        vec!["/bin/sh", "-c", "printf 'exit-history\\n'; exit 7"],
    );
    thread::sleep(Duration::from_millis(150));
    let (mut stream, snapshot, _) = fixture.attach(&id, 80, 24);
    assert!(String::from_utf8_lossy(&snapshot).contains("exit-history"));
    let mut code = None;
    collect_until(&mut stream, |frame, _| {
        if frame.kind == "exited" {
            code = frame.exit_code;
            true
        } else {
            false
        }
    });
    assert_eq!(code, Some(7));
    assert_eq!(fixture.get(&id)["running"], false);
    stream.shutdown();
}

#[test]
fn utf8_terminal_titles_with_c1_continuation_bytes_survive_late_attachment() {
    let fixture = Fixture::new();
    for (osc, expected_title) in [
        ("\x1b]0;✳ Claude Code\x07", "✳ Claude Code"),
        (
            "\x1b]2;在项目修复 ✓ | 550e8400-e29b-41d4-a716-446655440000\x1b\\",
            "在项目修复 ✓ | 550e8400-e29b-41d4-a716-446655440000",
        ),
    ] {
        let id = new_id().unwrap();
        let command = format!("printf '%s' '{osc}'; exit 0");
        fixture.create(&id, vec!["/bin/sh", "-c", &command]);
        let deadline = Instant::now() + Duration::from_secs(4);
        while fixture.get(&id)["running"] == true {
            assert!(Instant::now() < deadline, "Session did not exit");
            thread::sleep(Duration::from_millis(20));
        }
        let (stream, snapshot, _) = fixture.attach(&id, 80, 24);
        let expected = format!("\x1b]2;{expected_title}\x1b\\");
        assert!(
            snapshot
                .windows(expected.len())
                .any(|window| window == expected.as_bytes()),
            "Snapshot missing intact UTF-8 title {expected_title:?}"
        );
        stream.shutdown();
    }
}

#[test]
fn exited_sessions_make_room_for_new_sessions() {
    let fixture = Fixture::new();
    let watched = new_id().unwrap();
    fixture.create(&watched, vec!["/bin/sh", "-c", "exit 3"]);
    let (stream, _, _) = fixture.attach(&watched, 80, 24);
    // The parent must wait for the child to ignore SIGHUP before leaving its PTY.
    let survivor = fixture.root.join("survivor.pid");
    let ready = fixture.root.join("survivor.ready");
    let script = format!(
        "(trap '' HUP; : > '{0}'; exec sleep 30) & echo $! > '{1}'; while [ ! -f '{0}' ]; do sleep 0.01; done; exit 0",
        ready.display(), survivor.display()
    );
    let exited: Vec<_> = (1..MAX_SESSIONS)
        .map(|index| {
            let id = new_id().unwrap();
            fixture.create(
                &id,
                if index == 1 {
                    vec!["/bin/sh", "-c", &script]
                } else {
                    vec!["/bin/sh", "-c", "exit 0"]
                },
            );
            id
        })
        .collect();
    let deadline = Instant::now() + Duration::from_secs(10);
    while [&watched]
        .into_iter()
        .chain(&exited)
        .any(|id| fixture.get(id)["running"] == true)
    {
        assert!(Instant::now() < deadline, "Sessions did not exit");
        thread::sleep(Duration::from_millis(20));
    }
    let survivor: i32 = fs::read_to_string(&survivor)
        .unwrap()
        .trim()
        .parse()
        .unwrap();
    assert_eq!(unsafe { libc::kill(survivor, 0) }, 0);
    // A launch that fails after reserving a slot keeps the exited sessions.
    let mut failing = fixture.request("create", &new_id().unwrap());
    failing.command = Some(vec!["/bin/sh".into()]);
    failing.environment = Some([("ZSHELL_CLI_TOKEN".into(), "secret".into())].into());
    assert!(fixture.daemon.request(&failing).is_err());
    assert_eq!(fixture.get(&exited[0])["running"], false);
    let fresh = new_id().unwrap();
    assert_eq!(
        fixture.create(&fresh, vec!["/bin/sh", "-i"])["running"],
        true
    );
    assert_eq!(fixture.get(&watched)["exitCode"], 3);
    assert!(fixture
        .daemon
        .request(&fixture.request("get", &exited[0]))
        .is_err());
    thread::sleep(Duration::from_millis(700));
    let alive = unsafe { libc::kill(survivor, 0) } == 0;
    if alive {
        unsafe {
            libc::kill(survivor, libc::SIGKILL);
        }
    }
    assert!(
        !alive,
        "An evicted session left its SIGHUP-ignoring child running"
    );
    assert_eq!(fixture.get(&exited[1])["running"], false);
    stream.shutdown();
}

#[test]
fn concurrent_creates_spawn_one_session_per_id() {
    let fixture = Arc::new(Fixture::new());
    let id = new_id().unwrap();
    let workers: Vec<_> = (0..8)
        .map(|_| {
            let fixture = fixture.clone();
            let id = id.clone();
            thread::spawn(move || {
                let mut frame = fixture.request("create", &id);
                frame.command = Some(vec!["/bin/sh".into(), "-i".into()]);
                fixture
                    .daemon
                    .request(&frame)
                    .ok()
                    .map(|info| info["pid"].as_i64())
            })
        })
        .collect();
    let pids: Vec<_> = workers
        .into_iter()
        .filter_map(|worker| worker.join().unwrap())
        .collect();
    assert!(!pids.is_empty());
    assert!(pids.iter().all(|pid| *pid == pids[0]));
    let mut list = Frame::new("list");
    list.project = fixture.request("list", &id).project;
    assert_eq!(
        fixture
            .daemon
            .request(&list)
            .unwrap()
            .as_array()
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn shutdown_rejects_new_sessions() {
    let fixture = Fixture::new();
    fixture.daemon.request(&Frame::new("shutdown")).unwrap();
    let mut create = fixture.request("create", &new_id().unwrap());
    create.command = Some(vec!["/bin/sh".into(), "-i".into()]);
    let error = fixture.daemon.request(&create).unwrap_err();
    assert!(error.to_string().contains("shutting down"));
}

#[test]
fn shutdown_ends_sessions_that_are_still_starting() {
    let mut raced = 0;
    for _ in 0..20 {
        let fixture = Arc::new(Fixture::new());
        let id = new_id().unwrap();
        let create = {
            let fixture = fixture.clone();
            let id = id.clone();
            thread::spawn(move || {
                let mut frame = fixture.request("create", &id);
                frame.command = Some(
                    ["/bin/sh", "-c", "trap '' HUP; exec sleep 5"]
                        .map(str::to_owned)
                        .to_vec(),
                );
                loop {
                    // The probe below may win the reservation for a moment.
                    if let Ok(info) = fixture.daemon.request(&frame) {
                        return info["pid"].as_i64().unwrap() as i32;
                    }
                }
            })
        };
        // A probe for the same ID reports the first create while it is spawning;
        // its relative command makes it fail fast if it wins the reservation.
        let mut probe = fixture.request("create", &id);
        probe.command = Some(vec!["sh".into()]);
        let spawning = loop {
            match fixture.daemon.request(&probe) {
                Err(error) if error.to_string().contains("still starting") => break true,
                Ok(_) => break false,
                Err(_) => thread::yield_now(),
            }
        };
        if spawning {
            fixture.daemon.request(&Frame::new("shutdown")).unwrap();
        }
        let pid = create.join().unwrap();
        if !spawning {
            continue;
        }
        raced += 1;
        thread::sleep(Duration::from_millis(700));
        let alive = unsafe { libc::kill(pid, 0) } == 0;
        if alive {
            unsafe {
                libc::kill(pid, libc::SIGKILL);
            }
        }
        assert!(
            !alive,
            "A session that was starting during shutdown outlived it"
        );
    }
    assert!(raced > 0);
}

#[test]
fn project_scoping_and_invalid_launches_are_rejected() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let mut request = fixture.request("get", &id);
    request.project = Some(fixture.other.to_str().unwrap().into());
    for kind in ["get", "create", "terminate"] {
        request.kind = kind.into();
        assert!(fixture.daemon.request(&request).is_err());
    }
    request.kind = "list".into();
    assert_eq!(
        fixture.daemon.request(&request).unwrap(),
        serde_json::json!([])
    );
    let mut invalid = fixture.request("create", &new_id().unwrap());
    invalid.command = Some(vec!["sh".into()]);
    assert!(fixture.daemon.request(&invalid).is_err());
    invalid.command = Some(vec!["/bin/sh".into()]);
    invalid.environment = Some([("ZSHELL_CLI_TOKEN".into(), "secret".into())].into());
    assert!(fixture.daemon.request(&invalid).is_err());
    invalid.environment = None;
    invalid.columns = Some(513);
    assert!(fixture.daemon.request(&invalid).is_err());
    let link = fixture.root.join("alias");
    std::os::unix::fs::symlink(&fixture.project, &link).unwrap();
    request.kind = "get".into();
    request.project = Some(link.to_str().unwrap().into());
    assert_eq!(fixture.daemon.request(&request).unwrap()["sessionId"], id);
}

#[test]
fn sessions_remain_manageable_after_the_project_directory_disappears() {
    for rename in [true, false] {
        let mut fixture = Fixture::new();
        let id = new_id().unwrap();
        let created = fixture.create(&id, vec!["/bin/sh", "-i"]);
        fixture.project = PathBuf::from(created["project"].as_str().unwrap());
        let project = fixture.project.to_str().unwrap().to_owned();
        let pid = created["pid"].as_i64().unwrap() as i32;
        let alias = fixture.root.join("alias");
        std::os::unix::fs::symlink(&fixture.project, &alias).unwrap();
        let mut aliased = fixture.request("get", &id);
        aliased.project = Some(alias.to_str().unwrap().into());
        assert_eq!(fixture.daemon.request(&aliased).unwrap()["sessionId"], id);

        if rename {
            fs::rename(&fixture.project, fixture.root.join("renamed project")).unwrap();
        } else {
            fs::remove_dir(&fixture.project).unwrap();
        }
        assert_eq!(fixture.get(&id)["sessionId"], id);
        assert_eq!(
            fixture.daemon.request(&Frame::new("projects")).unwrap(),
            serde_json::json!([project])
        );
        assert_eq!(
            fixture
                .daemon
                .request(&fixture.request("list", &id))
                .unwrap()[0]["sessionId"],
            id
        );
        assert_eq!(
            fixture
                .daemon
                .request(&fixture.request("agentHistory", &id))
                .unwrap(),
            serde_json::json!([])
        );
        assert!(fixture
            .daemon
            .request(&fixture.request("processes", &id))
            .unwrap()
            .is_array());
        assert!(fixture
            .daemon
            .request(&fixture.request("create", &new_id().unwrap()))
            .is_err());
        assert!(fixture.daemon.request(&aliased).is_err());

        for other in [
            fixture.other.to_str().unwrap().to_owned(),
            format!("{project}-neighbor"),
            format!(
                "{project}/../{}",
                fixture.project.file_name().unwrap().to_str().unwrap()
            ),
        ] {
            for kind in ["get", "processes", "terminate"] {
                let mut request = fixture.request(kind, &id);
                request.project = Some(other.clone());
                assert!(fixture.daemon.request(&request).is_err(), "{kind}: {other}");
            }

            let (client, server) = UnixStream::pair().unwrap();
            let daemon = fixture.daemon.clone();
            thread::spawn(move || {
                let _ = daemon.handle(Stream::Unix(server));
            });
            let mut stream = Stream::Unix(client);
            stream
                .deadlines(Duration::from_secs(4), Duration::from_secs(4))
                .unwrap();
            client_handshake(&mut stream).unwrap();
            let mut request = fixture.request("attach", &id);
            request.project = Some(other.clone());
            request.client_id = Some(new_id().unwrap());
            write_frame(&mut stream, &request).unwrap();
            assert!(read_frame(&mut stream).unwrap().error.is_some(), "{other}");
            stream.shutdown();
        }

        std::os::unix::fs::symlink(&fixture.other, &fixture.project).unwrap();
        for kind in ["get", "processes", "terminate"] {
            assert!(fixture.daemon.request(&fixture.request(kind, &id)).is_err());
        }
        assert_eq!(
            fixture
                .daemon
                .request(&fixture.request("list", &id))
                .unwrap(),
            serde_json::json!([])
        );
        fs::remove_file(&fixture.project).unwrap();

        let (mut stream, _, _) = fixture.attach(&id, 80, 24);
        let mut resize = Frame::new("resize");
        resize.columns = Some(100);
        resize.rows = Some(30);
        write_frame(&mut stream, &resize).unwrap();
        write_frame(&mut stream, &Frame::new("ping")).unwrap();
        collect_until(&mut stream, |frame, _| frame.kind == "pong");
        let resized = fixture.get(&id);
        assert_eq!(resized["columns"], 100);
        assert_eq!(resized["rows"], 30);
        input(
            &mut stream,
            "printf '\\nMISSING_PROJECT_STILL_RUNNING\\n'\r",
        );
        collect_until(&mut stream, |_, output| {
            String::from_utf8_lossy(output).contains("\r\nMISSING_PROJECT_STILL_RUNNING\r\n")
        });
        fixture
            .daemon
            .request(&fixture.request("terminate", &id))
            .unwrap();
        let deadline = Instant::now() + Duration::from_secs(3);
        while unsafe { libc::kill(pid, 0) } == 0 && Instant::now() < deadline {
            thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(
            unsafe { libc::kill(pid, 0) },
            -1,
            "terminated shell is still alive"
        );
        assert!(fixture
            .daemon
            .request(&fixture.request("get", &id))
            .is_err());
        stream.shutdown();
    }
}

#[test]
fn history_remains_readable_after_the_project_directory_disappears() {
    for rename in [true, false] {
        let mut fixture = Fixture::new();
        fixture.project = fs::canonicalize(&fixture.project).unwrap();
        let project = fixture.project.to_str().unwrap().to_owned();
        let state = fixture.root.join("state");
        let id = new_id().unwrap();
        let conversation = new_id().unwrap();
        let history = agent_history::History::open(&state).unwrap();
        history
            .note(
                agent_history::Identity {
                    provider: "claude".into(),
                    session_id: conversation.clone(),
                    working_directory: project.clone(),
                    config_directory: None,
                    session_file: None,
                    alias: None,
                    configuration_environment: None,
                },
                &project,
                &id,
            )
            .unwrap();
        fixture.daemon = Daemon::new(&state).unwrap();
        if rename {
            fs::rename(&fixture.project, fixture.root.join("renamed project")).unwrap();
        } else {
            fs::remove_dir(&fixture.project).unwrap();
        }

        assert_eq!(
            fixture.daemon.request(&Frame::new("projects")).unwrap(),
            serde_json::json!([project])
        );
        assert_eq!(
            fixture
                .daemon
                .request(&fixture.request("list", &id))
                .unwrap(),
            serde_json::json!([])
        );
        let records = fixture
            .daemon
            .request(&fixture.request("agentHistory", &id))
            .unwrap();
        assert_eq!(records.as_array().unwrap().len(), 1);
        assert_eq!(records[0]["identity"]["sessionID"], conversation);
        for kind in ["create", "agentResume", "agentFork"] {
            let mut request = fixture.request(kind, &id);
            request.provider = Some("claude".into());
            request.conversation_id = Some(conversation.clone());
            assert_eq!(
                fixture.daemon.request(&request).unwrap_err().kind(),
                io::ErrorKind::NotFound
            );
        }
        for other in [
            format!("{project}-neighbor"),
            format!("{project}/../project"),
        ] {
            for kind in ["list", "agentHistory"] {
                let mut request = fixture.request(kind, &id);
                request.project = Some(other.clone());
                assert!(fixture.daemon.request(&request).is_err(), "{kind}: {other}");
            }
        }
        std::os::unix::fs::symlink(&fixture.other, &fixture.project).unwrap();
        for kind in ["list", "agentHistory"] {
            assert_eq!(
                fixture.daemon.request(&fixture.request(kind, &id)).unwrap(),
                serde_json::json!([])
            );
        }
    }
}

#[test]
fn processes_lists_only_the_sessions_own_descendants() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-c", "sleep 30; exit 0"]);
    let request = fixture.request("processes", &id);
    let mut names = Vec::new();
    for _ in 0..50 {
        let result = fixture.daemon.request(&request).unwrap();
        names = result
            .as_array()
            .unwrap()
            .iter()
            .map(|item| item["name"].as_str().unwrap().to_owned())
            .collect();
        if !names.is_empty() {
            break;
        }
        thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(names, ["sleep"]);
    let result = fixture.daemon.request(&request).unwrap();
    assert!(result[0]["pid"].as_i64().unwrap() > 1);
    assert!(result[0]["memoryKB"].is_u64());
    let mut other = request.clone();
    other.project = Some(fixture.other.to_str().unwrap().into());
    assert!(fixture.daemon.request(&other).is_err());
    fixture
        .daemon
        .request(&fixture.request("terminate", &id))
        .unwrap();
    assert!(fixture.daemon.request(&request).is_err());
}

#[cfg(target_os = "linux")]
#[test]
fn processes_report_the_full_linux_executable() {
    let fixture = Fixture::new();
    let worker = fs::canonicalize(&fixture.root)
        .unwrap()
        .join("long-running-process-worker");
    let id = new_id().unwrap();
    // The session copies the binary itself: a copy written here can still be
    // open in a child another test thread just forked, and exec then fails
    // with ETXTBSY. A shell is copied, not `sleep`: a multi-call coreutils
    // (uutils on Ubuntu 26.04) refuses to run under an unknown name.
    let script = format!(
        "cp /bin/sh '{0}' && '{0}' -c \"sleep 30; exit 0\"; exit 0",
        worker.display()
    );
    fixture.create(&id, vec!["/bin/sh", "-c", &script]);
    let request = fixture.request("processes", &id);
    let mut result = Value::Null;
    for _ in 0..100 {
        result = fixture.daemon.request(&request).unwrap();
        if result[0]["name"] == "long-running-process-worker" {
            break;
        }
        thread::sleep(Duration::from_millis(50));
    }
    assert_eq!(result[0]["name"], "long-running-process-worker");
    assert_eq!(result[0]["executable"], worker.to_str().unwrap());
    fixture
        .daemon
        .request(&fixture.request("terminate", &id))
        .unwrap();
}

#[test]
fn tailscale_owner_allowlist_and_local_identity_boundary() {
    let root =
        std::env::temp_dir().join(format!("zshell-remote-tailnet-test-{}", new_id().unwrap()));
    fs::create_dir(&root).unwrap();
    let program = root.join("tailscale");
    let status = r#"{"BackendState":"Running","Self":{"TailscaleIPs":["100.64.0.1"],"UserID":42},"User":{"42":{"LoginName":"owner@example.com"}}}"#;
    let write_fake = |login: &str, tags: &str| {
        let who =
            format!(r#"{{"Node":{{"Tags":{tags}}},"UserProfile":{{"LoginName":"{login}"}}}}"#);
        fs::write(&program, format!("#!/bin/sh\ncase \"$1\" in\nstatus) printf '%s' '{status}' ;;\nwhois) printf '%s' '{who}' ;;\nesac\n")).unwrap();
        fs::set_permissions(&program, fs::Permissions::from_mode(0o700)).unwrap();
        // A child another test thread forks while the write fd above is open
        // keeps it until that child execs, and exec here fails with ETXTBSY
        // meanwhile. Wait until the script can run before using it.
        for attempt in 0.. {
            match std::process::Command::new(&program).status() {
                Err(error) if error.raw_os_error() == Some(26) && attempt < 100 => {
                    thread::sleep(Duration::from_millis(20))
                }
                result => {
                    result.unwrap();
                    break;
                }
            }
        }
    };
    let mut policy = TailnetPolicy {
        executable: program.clone(),
        allow: Vec::new(),
    };
    write_fake("owner@example.com", "[]");
    assert!(policy.authorize("100.64.0.2:1234".parse().unwrap()).is_ok());
    assert!(policy
        .authorize("100.64.0.1:1234".parse().unwrap())
        .is_err());
    assert!(policy.authorize("127.0.0.1:1234".parse().unwrap()).is_err());
    write_fake("guest@example.com", "[]");
    assert!(policy
        .authorize("100.64.0.2:1234".parse().unwrap())
        .is_err());
    policy.allow.push("guest@example.com".into());
    assert!(policy.authorize("100.64.0.2:1234".parse().unwrap()).is_ok());
    write_fake("guest@example.com", "[\"tag:ci\"]");
    assert!(policy
        .authorize("100.64.0.2:1234".parse().unwrap())
        .is_err());
    fs::remove_dir_all(root).unwrap();
}

fn paste_transport(fixture: &Fixture) -> Stream {
    let (client, server) = UnixStream::pair().unwrap();
    let daemon = fixture.daemon.clone();
    thread::spawn(move || {
        let _ = daemon.handle(Stream::Unix(server));
    });
    let mut stream = Stream::Unix(client);
    stream
        .deadlines(Duration::from_secs(4), Duration::from_secs(4))
        .unwrap();
    client_handshake(&mut stream).unwrap();
    stream
}

fn paste_exchange(stream: &mut Stream, request: &Frame) -> Frame {
    write_frame(stream, request).unwrap();
    read_frame(stream).unwrap()
}

#[test]
fn file_paste_is_bound_to_active_attachment_and_project() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let (first, _, client_id) = fixture.attach(&id, 80, 24);
    let (mut second, _, second_id) = fixture.attach(&id, 80, 24);
    let mut upload = paste_transport(&fixture);
    let mut request = fixture.request("pasteStart", &id);
    request.client_id = Some(second_id.clone());
    request.paste_files = Some(vec![PasteFile {
        name: "binary.png".into(),
        size: 3,
    }]);
    assert!(paste_exchange(&mut upload, &request)
        .error
        .unwrap()
        .contains("active client"));
    request.client_id = Some(client_id.clone());
    request.project = Some(fixture.other.to_str().unwrap().into());
    assert!(paste_exchange(&mut upload, &request)
        .error
        .unwrap()
        .contains("different project"));
    request.project = Some(fixture.project.to_str().unwrap().into());
    let started = paste_exchange(&mut upload, &request);
    assert!(started.error.is_none(), "{started:?}");
    let upload_id = started.result.unwrap()["uploadId"]
        .as_str()
        .unwrap()
        .to_owned();
    let pending = fixture
        .root
        .join("state/pastes")
        .join(format!("pending-{upload_id}"));
    assert!(pending.is_dir());
    request.kind = "pasteChunk".into();
    request.upload_id = Some(upload_id);
    request.file_index = Some(0);
    request.offset = Some(0);
    request.data = Some(STANDARD.encode([0, 1, 255]));
    assert!(paste_exchange(&mut upload, &request).error.is_none());
    write_frame(&mut second, &Frame::new("claim")).unwrap();
    collect_until(&mut second, |frame, _| {
        frame.kind == "state"
            && frame
                .result
                .as_ref()
                .is_some_and(|value| value["activeClientId"] == second_id)
    });
    request.kind = "pasteCommit".into();
    assert!(paste_exchange(&mut upload, &request)
        .error
        .unwrap()
        .contains("active client"));
    assert!(!pending.exists());
    first.shutdown();
    second.shutdown();
    upload.shutdown();
}

#[test]
fn file_paste_upload_commit_and_disconnect_cleanup() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let (client, _, client_id) = fixture.attach(&id, 80, 24);
    let mut upload = paste_transport(&fixture);
    let mut request = fixture.request("pasteStart", &id);
    request.client_id = Some(client_id);
    request.paste_files = Some(vec![PasteFile {
        name: "image 'quoted'.png".into(),
        size: 3,
    }]);
    let started = paste_exchange(&mut upload, &request);
    request.upload_id = Some(
        started.result.unwrap()["uploadId"]
            .as_str()
            .unwrap()
            .to_owned(),
    );
    request.kind = "pasteChunk".into();
    request.file_index = Some(0);
    request.offset = Some(0);
    request.data = Some(STANDARD.encode([0, 1, 255]));
    assert!(paste_exchange(&mut upload, &request).error.is_none());
    request.kind = "pasteCommit".into();
    let committed = paste_exchange(&mut upload, &request);
    assert!(committed.error.is_none(), "{committed:?}");
    let paths = committed.result.unwrap();
    let path = PathBuf::from(paths["paths"][0].as_str().unwrap());
    assert_eq!(fs::read(&path).unwrap(), [0, 1, 255]);
    assert_eq!(
        fs::metadata(&path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    upload.shutdown();
    let mut partial = paste_transport(&fixture);
    request.kind = "pasteStart".into();
    request.upload_id = None;
    let started = paste_exchange(&mut partial, &request);
    let upload_id = started.result.unwrap()["uploadId"]
        .as_str()
        .unwrap()
        .to_owned();
    let pending = fixture
        .root
        .join("state/pastes")
        .join(format!("pending-{upload_id}"));
    assert!(pending.exists());
    partial.shutdown();
    let deadline = Instant::now() + Duration::from_secs(2);
    while pending.exists() && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
    assert!(!pending.exists());
    assert!(path.exists());
    client.shutdown();
}

#[test]
fn file_paste_clears_pending_state_after_commit_abort_and_attach() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let (client, _, client_id) = fixture.attach(&id, 80, 24);
    let pastes = fixture.root.join("state/pastes");

    let mut upload = paste_transport(&fixture);
    let commit_file = |stream: &mut Stream, name: &str, bytes: &[u8]| -> (String, PathBuf) {
        let mut request = fixture.request("pasteStart", &id);
        request.client_id = Some(client_id.clone());
        request.paste_files = Some(vec![PasteFile {
            name: name.into(),
            size: bytes.len() as u64,
        }]);
        let started = paste_exchange(stream, &request);
        assert!(started.error.is_none(), "{started:?}");
        let upload_id = started.result.unwrap()["uploadId"]
            .as_str()
            .unwrap()
            .to_owned();
        request.kind = "pasteChunk".into();
        request.upload_id = Some(upload_id.clone());
        request.file_index = Some(0);
        request.offset = Some(0);
        request.data = Some(STANDARD.encode(bytes));
        let chunk = paste_exchange(stream, &request);
        assert!(chunk.error.is_none(), "{chunk:?}");
        request.kind = "pasteCommit".into();
        let committed = paste_exchange(stream, &request);
        assert!(committed.error.is_none(), "{committed:?}");
        let path = PathBuf::from(committed.result.unwrap()["paths"][0].as_str().unwrap());
        (upload_id, path)
    };

    // 1. Commit the first upload on this connection.
    let (_, first_path) = commit_file(&mut upload, "first.bin", &[1, 2, 3]);
    assert_eq!(fs::read(&first_path).unwrap(), [1, 2, 3]);
    assert_eq!(
        fs::metadata(&first_path).unwrap().permissions().mode() & 0o777,
        0o600
    );

    // 2. Immediately start and commit a second upload on the same connection
    // before any error path can mask stale pending_paste state.
    let (second_upload_id, second_path) = commit_file(&mut upload, "second.bin", &[4, 5, 6, 7]);
    assert_eq!(fs::read(&second_path).unwrap(), [4, 5, 6, 7]);
    assert_eq!(
        fs::metadata(&second_path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    assert_eq!(fs::read(&first_path).unwrap(), [1, 2, 3]);

    // 3. Replaying pasteCommit with the completed uploadId must see no active upload.
    let mut replay = fixture.request("pasteCommit", &id);
    replay.client_id = Some(client_id.clone());
    replay.upload_id = Some(second_upload_id);
    let replay_error = paste_exchange(&mut upload, &replay).error.unwrap();
    assert!(
        replay_error.contains("Start a paste upload first"),
        "{replay_error}"
    );

    // 4. Aborting a paste removes pending-<id> and lets a subsequent upload commit.
    let mut start_abort = fixture.request("pasteStart", &id);
    start_abort.client_id = Some(client_id.clone());
    start_abort.paste_files = Some(vec![PasteFile {
        name: "aborted.bin".into(),
        size: 2,
    }]);
    let started = paste_exchange(&mut upload, &start_abort);
    assert!(started.error.is_none(), "{started:?}");
    let aborted_id = started.result.unwrap()["uploadId"]
        .as_str()
        .unwrap()
        .to_owned();
    let aborted_pending = pastes.join(format!("pending-{aborted_id}"));
    assert!(aborted_pending.is_dir());

    let mut abort = fixture.request("pasteAbort", &id);
    abort.client_id = Some(client_id.clone());
    abort.upload_id = Some(aborted_id);
    let aborted = paste_exchange(&mut upload, &abort);
    assert!(aborted.error.is_none(), "{aborted:?}");
    assert!(!aborted_pending.exists());

    let (_, third_path) = commit_file(&mut upload, "third.bin", &[8, 9]);
    assert_eq!(fs::read(&third_path).unwrap(), [8, 9]);
    assert_eq!(
        fs::metadata(&third_path).unwrap().permissions().mode() & 0o777,
        0o600
    );
    upload.shutdown();

    // 5. Switching a connection from pasteStart to attach clears pending-<id>
    // before entering attach mode, not after detach.
    let mut transitioning = paste_transport(&fixture);
    let mut start_attach = fixture.request("pasteStart", &id);
    start_attach.client_id = Some(client_id);
    start_attach.paste_files = Some(vec![PasteFile {
        name: "abandoned.bin".into(),
        size: 2,
    }]);
    let started = paste_exchange(&mut transitioning, &start_attach);
    assert!(started.error.is_none(), "{started:?}");
    let abandoned_id = started.result.unwrap()["uploadId"]
        .as_str()
        .unwrap()
        .to_owned();
    let abandoned_pending = pastes.join(format!("pending-{abandoned_id}"));
    assert!(abandoned_pending.is_dir());

    let mut attach = fixture.request("attach", &id);
    attach.client_id = Some(new_id().unwrap());
    attach.columns = Some(80);
    attach.rows = Some(24);
    write_frame(&mut transitioning, &attach).unwrap();
    let attached = read_frame(&mut transitioning).unwrap();
    assert_eq!(attached.kind, "attached", "{attached:?}");
    collect_until(&mut transitioning, |frame, _| frame.kind == "snapshotEnd");
    assert!(!abandoned_pending.exists());

    write_frame(&mut transitioning, &Frame::new("detach")).unwrap();
    transitioning.shutdown();
    client.shutdown();
}

#[test]
fn attach_caps_clients_per_session_and_allows_existing_reconnect() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let mut clients: Vec<(Stream, String)> = (0..MAX_CLIENTS_PER_SESSION)
        .map(|_| {
            let (stream, _, client_id) = fixture.attach(&id, 80, 24);
            (stream, client_id)
        })
        .collect();
    assert_eq!(fixture.get(&id)["clientCount"], MAX_CLIENTS_PER_SESSION);

    let extra_id = new_id().unwrap();
    let (client, server) = UnixStream::pair().unwrap();
    let daemon = fixture.daemon.clone();
    thread::spawn(move || {
        let _ = daemon.handle(Stream::Unix(server));
    });
    let mut extra = Stream::Unix(client);
    extra
        .deadlines(Duration::from_secs(4), Duration::from_secs(4))
        .unwrap();
    client_handshake(&mut extra).unwrap();
    let mut request = fixture.request("attach", &id);
    request.client_id = Some(extra_id);
    request.columns = Some(80);
    request.rows = Some(24);
    write_frame(&mut extra, &request).unwrap();
    let rejected = read_frame(&mut extra).unwrap();
    assert!(
        rejected
            .error
            .as_deref()
            .is_some_and(|message| message.contains("client limit reached")),
        "{rejected:?}"
    );
    extra.shutdown();
    assert_eq!(fixture.get(&id)["clientCount"], MAX_CLIENTS_PER_SESSION);

    // Reconnecting an existing client ID must still succeed at capacity.
    let existing_id = clients[0].1.clone();
    let (old_stream, _) = std::mem::replace(
        &mut clients[0],
        (
            {
                let (client, server) = UnixStream::pair().unwrap();
                let daemon = fixture.daemon.clone();
                thread::spawn(move || {
                    let _ = daemon.handle(Stream::Unix(server));
                });
                let mut stream = Stream::Unix(client);
                stream
                    .deadlines(Duration::from_secs(4), Duration::from_secs(4))
                    .unwrap();
                client_handshake(&mut stream).unwrap();
                let mut reconnect = fixture.request("attach", &id);
                reconnect.client_id = Some(existing_id.clone());
                reconnect.columns = Some(80);
                reconnect.rows = Some(24);
                write_frame(&mut stream, &reconnect).unwrap();
                assert_eq!(read_frame(&mut stream).unwrap().kind, "attached");
                collect_until(&mut stream, |frame, _| frame.kind == "snapshotEnd");
                stream
            },
            existing_id,
        ),
    );
    old_stream.shutdown();
    assert_eq!(fixture.get(&id)["clientCount"], MAX_CLIENTS_PER_SESSION);

    // Detaching one client frees a slot for a new client ID.
    let (removed, _) = clients.pop().unwrap();
    removed.shutdown();
    let deadline = Instant::now() + Duration::from_secs(4);
    while fixture.get(&id)["clientCount"] != MAX_CLIENTS_PER_SESSION - 1 {
        assert!(Instant::now() < deadline, "Client did not detach");
        thread::sleep(Duration::from_millis(20));
    }
    let (replacement, _, _) = fixture.attach(&id, 80, 24);
    assert_eq!(fixture.get(&id)["clientCount"], MAX_CLIENTS_PER_SESSION);
    replacement.shutdown();
    for (stream, _) in clients {
        stream.shutdown();
    }
}

#[test]
fn terminate_releases_resources_with_setsid_grandchild_and_skips_drained_session() {
    let test =
        "tests::terminate_releases_resources_with_setsid_grandchild_and_skips_drained_session";
    if !isolated_resource_probe(test) {
        return;
    }

    struct GrandchildGuard {
        pid: i32,
        marker: String,
    }
    impl Drop for GrandchildGuard {
        fn drop(&mut self) {
            if crate::agent_process::process(self.pid).is_some_and(|process| {
                process
                    .arguments
                    .iter()
                    .any(|arg| arg.contains(&self.marker))
            }) {
                unsafe {
                    libc::kill(self.pid, libc::SIGKILL);
                }
            }
        }
    }

    let fixture = Fixture::new();
    let baseline = session_resource_counts();

    let drained_id = new_id().unwrap();
    fixture.create(&drained_id, vec!["/bin/sh", "-c", "exit 0"]);
    let drained_session = fixture.daemon.session_arc(&drained_id);
    let deadline = Instant::now() + Duration::from_secs(4);
    while fixture.get(&drained_id)["running"] == true {
        assert!(Instant::now() < deadline, "Short session did not exit");
        thread::sleep(Duration::from_millis(20));
    }
    wait_for_session_resources(baseline);
    assert_eq!(drained_session.pty_terminate_calls(), 0);
    drained_session.terminate();
    thread::sleep(Duration::from_millis(600));
    assert_eq!(drained_session.pty_terminate_calls(), 0);
    drop(drained_session);
    fixture
        .daemon
        .request(&fixture.request("terminate", &drained_id))
        .unwrap();

    let id = new_id().unwrap();
    let ready = fixture.root.join("setsid-ready");
    let marker = format!("zshell-setsid-guard-{}", new_id().unwrap());
    let script = format!(
        "import os, pathlib, sys, time\nif os.fork() == 0:\n    os.setsid()\n    pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n    time.sleep(60) # {marker}\ntime.sleep(60)"
    );
    fixture.create(
        &id,
        vec![
            "/usr/bin/env",
            "python3",
            "-c",
            &script,
            ready.to_str().unwrap(),
        ],
    );
    let deadline = Instant::now() + Duration::from_secs(6);
    while !ready.exists() {
        assert!(
            Instant::now() < deadline,
            "setsid grandchild did not become ready"
        );
        thread::sleep(Duration::from_millis(20));
    }
    let grandchild_pid: i32 = fs::read_to_string(&ready).unwrap().trim().parse().unwrap();
    let _grandchild = GrandchildGuard {
        pid: grandchild_pid,
        marker,
    };
    fixture
        .daemon
        .request(&fixture.request("terminate", &id))
        .unwrap();
    // Forced teardown wakes read_pty after ~500ms even while the setsid grandchild
    // keeps the PTY slave open, so FDs and threads return to baseline within 2s.
    let deadline = Instant::now() + Duration::from_secs(2);
    loop {
        if session_resource_counts() == baseline {
            break;
        }
        assert!(
            Instant::now() < deadline,
            "terminate leaked resources with setsid grandchild: baseline={baseline:?}, current={:?}",
            session_resource_counts()
        );
        thread::sleep(Duration::from_millis(25));
    }
    assert_eq!(
        unsafe { libc::kill(grandchild_pid, 0) },
        0,
        "setsid grandchild should still be alive after parent session teardown"
    );
}

#[test]
fn wait_for_local_daemon_handles_concurrent_lock_holder() {
    let spawn_failing = || {
        Command::new("/bin/sh")
            .args(["-c", "exit 1"])
            .spawn()
            .unwrap()
    };

    // Winner holds daemon.lock while finishing bind; retry succeeds on attempt 3.
    let mut attempts = 0usize;
    let stream = wait_for_local_daemon(
        spawn_failing(),
        Instant::now() + Duration::from_secs(2),
        || {
            attempts += 1;
            if attempts >= 3 {
                Ok(Stream::Unix(UnixStream::pair().unwrap().0))
            } else {
                Err(io::Error::from(io::ErrorKind::NotFound))
            }
        },
        || true,
    )
    .expect("peer holding daemon.lock should keep cold start retrying");
    drop(stream);
    assert!(attempts >= 3);

    // Winner bound control.sock just before try_wait reported failure.
    let mut immediate_attempts = 0usize;
    let stream = wait_for_local_daemon(
        spawn_failing(),
        Instant::now() + Duration::from_secs(2),
        || {
            immediate_attempts += 1;
            if immediate_attempts >= 2 {
                Ok(Stream::Unix(UnixStream::pair().unwrap().0))
            } else {
                Err(io::Error::from(io::ErrorKind::NotFound))
            }
        },
        || false,
    )
    .expect("retry after child exit should connect if winner just bound");
    drop(stream);

    // No peer holds daemon.lock and socket never appears -> fail fast.
    let start = Instant::now();
    let error = wait_for_local_daemon(
        spawn_failing(),
        Instant::now() + Duration::from_secs(4),
        || Err(io::Error::from(io::ErrorKind::NotFound)),
        || false,
    )
    .err()
    .expect("genuine startup failure must fail immediately");
    assert!(error.to_string().contains("could not start"), "{error}");
    assert!(start.elapsed() < Duration::from_secs(1));

    // Verify daemon_lock_held reflects an actual flock held on daemon.lock.
    let root = std::env::temp_dir().join(format!("zshell-lock-held-{}", new_id().unwrap()));
    let state = root.join("state");
    assert!(!daemon_lock_held(&state));
    let guard = lock_state(&state).unwrap();
    assert!(daemon_lock_held(&state));
    drop(guard);
    assert!(!daemon_lock_held(&state));
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn osc_133a_and_reset_skip_reconcile_when_session_is_unbound() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-i"]);
    let session = fixture.daemon.session_arc(&id);

    assert!(!session.scan_output_osc_for_test(b"\x1b]133;A\x07"));
    assert!(!session.scan_output_osc_for_test(b"\x1bc"));

    session.set_codex_title_for_test("550e8400-e29b-41d4-a716-446655440000");
    assert!(session.scan_output_osc_for_test(b"\x1b]133;A\x07"));
    assert!(!session.scan_output_osc_for_test(b"\x1b]133;A\x07"));

    session.set_shared_codex_for_test(true);
    assert!(session.scan_output_osc_for_test(b"\x1bc"));
    session.set_shared_codex_for_test(false);
    assert!(!session.scan_output_osc_for_test(b"\x1bc"));
}

fn daemon_client(fixture: &Fixture) -> Stream {
    let (client, server) = UnixStream::pair().unwrap();
    let daemon = fixture.daemon.clone();
    thread::spawn(move || {
        let _ = daemon.handle(Stream::Unix(server));
    });
    let mut stream = Stream::Unix(client);
    stream
        .deadlines(Duration::from_secs(6), Duration::from_secs(6))
        .unwrap();
    client_handshake(&mut stream).unwrap();
    stream
}

fn exchange_wire(stream: &mut Stream, mut request: Frame) -> Frame {
    if request.request_id.is_none() {
        request.request_id = Some(new_id().unwrap());
    }
    write_frame(stream, &request).unwrap();
    read_frame(stream).unwrap()
}

fn emit_heavy_osc_7501(fixture: &Fixture, id: &str) {
    let osc_file = fixture.root.join(format!("osc-{id}.bin"));
    let heavy = STANDARD.encode("\"".repeat(2048));
    let mut payload = Vec::new();
    payload.extend_from_slice(
        format!("\x1b]7501;state=blocked:id=task00:app=codex:kind=permission:msg={heavy}\x07")
            .as_bytes(),
    );
    for index in 1..63usize {
        payload.extend_from_slice(
            format!("\x1b]7501;state=working:id=task{index:02}:app=codex:msg={heavy}\x07")
                .as_bytes(),
        );
    }
    payload.extend_from_slice(b"\x1b]7501;state=working:id=sentinel:app=codex\x07");
    fs::write(&osc_file, payload).unwrap();
    fixture.create(
        id,
        vec![
            "/bin/sh",
            "-c",
            &format!("cat '{}'; sleep 30", osc_file.to_string_lossy()),
        ],
    );
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let info = fixture.get(id);
        let ready = info["agentStatus"]["records"]
            .as_array()
            .is_some_and(|records| records.iter().any(|record| record["id"] == "sentinel"));
        if ready {
            break;
        }
        assert!(Instant::now() < deadline, "OSC 7501 records did not apply");
        thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn heavy_osc_7501_records_keep_get_list_attach_and_ping_within_max_frame() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    emit_heavy_osc_7501(&fixture, &id);

    let mut client = daemon_client(&fixture);
    let get_resp = exchange_wire(&mut client, fixture.request("get", &id));
    assert!(get_resp.error.is_none(), "{get_resp:?}");
    let get_info = get_resp.result.unwrap();
    assert_eq!(get_info["agentStatus"]["phase"], "blocked");
    assert_eq!(
        get_info["agentStatus"]["message"].as_str().unwrap().len(),
        2048
    );
    let records_bytes = serde_json::to_vec(&get_info["agentStatus"]["records"]).unwrap();
    assert!(
        records_bytes.len() <= 32 * 1024,
        "records={} bytes",
        records_bytes.len()
    );

    let list_resp = exchange_wire(&mut client, fixture.request("list", &id));
    assert!(list_resp.error.is_none(), "{list_resp:?}");
    assert_eq!(list_resp.result.unwrap().as_array().unwrap().len(), 1);
    client.shutdown();

    let (mut stream, _, _) = fixture.attach(&id, 80, 24);
    write_frame(&mut stream, &Frame::new("ping")).unwrap();
    collect_until(&mut stream, |frame, _| frame.kind == "pong");
    write_frame(&mut stream, &Frame::new("detach")).unwrap();
    stream.shutdown();
}

#[test]
fn agent_history_with_200_full_conversations_stays_within_max_frame() {
    let mut fixture = Fixture::new();
    fixture.project = fs::canonicalize(&fixture.project).unwrap();
    let project = fixture.project.to_str().unwrap().to_owned();
    let state = fixture.root.join("state");
    let history = agent_history::History::open(&state).unwrap();
    let mut oldest_id = String::new();
    let mut newest_id = String::new();
    let padding = "segment/".repeat(45);
    for index in 0..200usize {
        let conversation_id = format!("00000000-0000-4000-8000-{index:012x}");
        if index == 0 {
            oldest_id = conversation_id.clone();
        }
        newest_id = conversation_id.clone();
        let mut env = std::collections::BTreeMap::new();
        for key in [
            "XDG_CONFIG_HOME",
            "XDG_DATA_HOME",
            "XDG_STATE_HOME",
            "OPENCODE_CONFIG_DIR",
            "OPENCODE_CONFIG",
            "OPENCODE_TUI_CONFIG",
        ] {
            env.insert(key.into(), format!("/opt/profiles/{index}/{padding}{key}"));
        }
        history
            .note(
                agent_history::Identity {
                    provider: "opencode".into(),
                    session_id: format!("ses_{index:016x}"),
                    working_directory: project.clone(),
                    config_directory: Some(format!("/opt/config/{index}/{padding}cfg")),
                    session_file: None,
                    alias: Some(format!("agent-{index}")),
                    configuration_environment: Some(env),
                },
                &project,
                &conversation_id,
            )
            .unwrap();
    }
    let disk_bytes = fs::read(state.join("conversations.json")).unwrap();
    assert!(
        disk_bytes.len() > MAX_FRAME && disk_bytes.len() <= 2 * 1024 * 1024,
        "expected >256 KiB and <=2 MiB on disk, got {}",
        disk_bytes.len()
    );

    fixture.daemon = Daemon::new(&state).unwrap();
    let mut client = daemon_client(&fixture);
    let mut req = fixture.request("agentHistory", &new_id().unwrap());
    req.request_id = Some(new_id().unwrap());
    let resp = exchange_wire(&mut client, req);
    assert!(resp.error.is_none(), "{resp:?}");
    let items = resp.result.unwrap();
    let array = items.as_array().unwrap();
    assert!(!array.is_empty() && array.len() < 200);
    assert_eq!(array[0]["remoteSessionID"], newest_id);
    assert!(array[0]["identity"]["configurationEnvironment"].is_object());
    // Follow-up request proves the connection was not dropped.
    let hello = exchange_wire(&mut client, Frame::new("hello"));
    assert!(hello.error.is_none(), "{hello:?}");
    client.shutdown();

    // Older records remain preserved on disk for exact lookup/resume.
    let _ = oldest_id;
    assert_eq!(
        history
            .find(&project, "opencode", "ses_0000000000000000")
            .unwrap()
            .remote_session_id,
        "00000000-0000-4000-8000-000000000000"
    );
}

#[test]
fn list_compacts_heavy_sessions_and_stays_within_max_frame() {
    let fixture = Fixture::new();
    let mut ids = Vec::new();
    for _ in 0..10 {
        let id = new_id().unwrap();
        emit_heavy_osc_7501(&fixture, &id);
        ids.push(id);
    }
    let full_bytes = serde_json::to_vec(
        &fixture
            .daemon
            .request(&fixture.request("list", &ids[0]))
            .unwrap(),
    )
    .unwrap();
    assert!(
        full_bytes.len() <= MAX_FRAME,
        "full list frame={} bytes",
        full_bytes.len()
    );
    let mut client = daemon_client(&fixture);
    let resp = exchange_wire(&mut client, fixture.request("list", &ids[0]));
    assert!(resp.error.is_none(), "{resp:?}");
    let items = resp.result.unwrap();
    let array = items.as_array().unwrap();
    assert_eq!(array.len(), 10);
    assert_eq!(array[0]["agentStatus"]["phase"], "blocked");
    assert_eq!(
        array[0]["agentStatus"]["records"].as_array().unwrap().len(),
        0
    );
    let hello = exchange_wire(&mut client, Frame::new("hello"));
    assert!(hello.error.is_none(), "{hello:?}");
    client.shutdown();
}

#[test]
fn oversized_response_returns_error_frame_without_dropping_connection() {
    let fixture = Fixture::new();
    let mut client = daemon_client(&fixture);
    let mut oversized = Frame::new("hello");
    oversized.request_id = Some("x".repeat(MAX_FRAME - 128));
    let resp = exchange_wire(&mut client, oversized);
    assert!(
        resp.error
            .as_deref()
            .is_some_and(|message| message.contains("256 KiB")),
        "{resp:?}"
    );
    let follow_up = exchange_wire(&mut client, Frame::new("hello"));
    assert!(follow_up.error.is_none(), "{follow_up:?}");
    client.shutdown();
}

#[test]
fn single_session_frames_compact_when_command_and_status_exceed_max_frame() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    let osc_file = fixture.root.join(format!("osc-big-{id}.bin"));
    let heavy = STANDARD.encode("\"".repeat(2048));
    let mut payload = Vec::new();
    payload.extend_from_slice(
        format!("\x1b]7501;state=blocked:id=task00:app=codex:kind=permission:msg={heavy}\x07")
            .as_bytes(),
    );
    for index in 1..63usize {
        payload.extend_from_slice(
            format!("\x1b]7501;state=working:id=task{index:02}:app=codex:msg={heavy}\x07")
                .as_bytes(),
        );
    }
    payload.extend_from_slice(b"\x1b]7501;state=working:id=sentinel:app=codex\x07");
    let osc_len = payload.len() as u64;
    fs::write(&osc_file, payload).unwrap();
    let arg = "a".repeat(58_000);
    fixture.create(
        &id,
        vec![
            "/bin/sh",
            "-c",
            &format!("cat '{}'; sleep 30", osc_file.to_string_lossy()),
            "sh",
            &arg,
            &arg,
            &arg,
            &arg,
        ],
    );
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let info = fixture.get(&id);
        // fixture.get compacts oversized SessionInfo by clearing records, so wait
        // for all emitted OSC bytes and verify the blocked phase instead.
        if info["totalOutputBytes"].as_u64().unwrap_or(0) >= osc_len
            && info["agentStatus"]["phase"] == "blocked"
        {
            break;
        }
        assert!(Instant::now() < deadline, "OSC 7501 records did not apply");
        thread::sleep(Duration::from_millis(20));
    }

    let mut client = daemon_client(&fixture);
    let get_resp = exchange_wire(&mut client, fixture.request("get", &id));
    assert!(get_resp.error.is_none(), "{get_resp:?}");
    let get_info = get_resp.result.unwrap();
    assert_eq!(get_info["agentStatus"]["phase"], "blocked");
    assert_eq!(
        get_info["agentStatus"]["records"].as_array().unwrap().len(),
        0
    );
    let hello = exchange_wire(&mut client, Frame::new("hello"));
    assert!(hello.error.is_none(), "{hello:?}");
    client.shutdown();

    let (mut stream, _, _) = fixture.attach(&id, 80, 24);
    write_frame(&mut stream, &Frame::new("ping")).unwrap();
    collect_until(&mut stream, |frame, _| frame.kind == "pong");
    write_frame(&mut stream, &Frame::new("detach")).unwrap();
    stream.shutdown();
}

fn seed_heavy_agent_history(fixture: &mut Fixture) -> (String, String, String, Vec<String>) {
    fixture.project = fs::canonicalize(&fixture.project).unwrap();
    let project = fixture.project.to_str().unwrap().to_owned();
    let state = fixture.root.join("state");
    let history = agent_history::History::open(&state).unwrap();
    let padding = "segment/".repeat(45);
    let mut expected_session_ids = Vec::with_capacity(200);
    for index in 0..200usize {
        let conversation_id = format!("00000000-0000-4000-8000-{index:012x}");
        let mut env = std::collections::BTreeMap::new();
        for key in [
            "XDG_CONFIG_HOME",
            "XDG_DATA_HOME",
            "XDG_STATE_HOME",
            "OPENCODE_CONFIG_DIR",
            "OPENCODE_CONFIG",
            "OPENCODE_TUI_CONFIG",
        ] {
            env.insert(key.into(), format!("/opt/profiles/{index}/{padding}{key}"));
        }
        history
            .note(
                agent_history::Identity {
                    provider: "opencode".into(),
                    session_id: format!("ses_{index:016x}"),
                    working_directory: project.clone(),
                    config_directory: Some(format!("/opt/config/{index}/{padding}cfg")),
                    session_file: None,
                    alias: Some(format!("agent-{index}")),
                    configuration_environment: Some(env),
                },
                &project,
                &conversation_id,
            )
            .unwrap();
        expected_session_ids.push(conversation_id);
    }
    expected_session_ids.reverse();
    let disk_bytes = fs::read(state.join("conversations.json")).unwrap();
    assert!(
        disk_bytes.len() > MAX_FRAME && disk_bytes.len() <= 2 * 1024 * 1024,
        "expected >256 KiB and <=2 MiB on disk, got {}",
        disk_bytes.len()
    );
    fixture.daemon = Daemon::new(&state).unwrap();
    let newest = expected_session_ids[0].clone();
    let oldest = expected_session_ids[199].clone();
    (project, newest, oldest, expected_session_ids)
}

#[test]
fn hello_advertises_catalog_pagination() {
    let fixture = Fixture::new();
    let mut client = daemon_client(&fixture);
    let hello = exchange_wire(&mut client, Frame::new("hello"));
    assert!(hello.error.is_none(), "{hello:?}");
    let capabilities = hello.result.unwrap()["capabilities"]
        .as_array()
        .cloned()
        .unwrap();
    assert!(
        capabilities.iter().any(|cap| cap == "catalogPagination"),
        "expected catalogPagination in {capabilities:?}"
    );
    client.shutdown();
}

#[test]
fn paginated_agent_history_returns_all_200_conversations_across_max_frame_pages() {
    let mut fixture = Fixture::new();
    let (_project, newest, oldest, expected_ids) = seed_heavy_agent_history(&mut fixture);

    let mut client = daemon_client(&fixture);
    let mut offset = 0u64;
    let mut collected = Vec::new();
    let mut pages = 0usize;
    loop {
        let mut req = fixture.request("agentHistory", &new_id().unwrap());
        req.offset = Some(offset);
        let resp = exchange_wire(&mut client, req);
        assert!(resp.error.is_none(), "{resp:?}");
        assert!(json_len(&resp).unwrap() <= MAX_FRAME);
        let page = resp.result.unwrap();
        assert_eq!(page["total"], 200);
        let items = page["items"].as_array().unwrap();
        pages += 1;
        collected.extend(items.iter().cloned());
        match page.get("nextOffset").and_then(Value::as_u64) {
            Some(next) => {
                assert!(!items.is_empty(), "page with nextOffset must make progress");
                assert!(next > offset, "nextOffset {next} must exceed {offset}");
                offset = next;
            }
            None => break,
        }
    }
    assert!(pages > 1, "expected >1 page, got {pages}");
    assert_eq!(collected.len(), 200);
    let collected_ids: Vec<&str> = collected
        .iter()
        .map(|item| item["remoteSessionID"].as_str().unwrap())
        .collect();
    assert_eq!(collected_ids[0], newest);
    assert_eq!(collected_ids[199], oldest);
    let expected_refs: Vec<&str> = expected_ids.iter().map(String::as_str).collect();
    assert_eq!(collected_ids, expected_refs);
    for item in &collected {
        assert!(item["identity"]["configurationEnvironment"].is_object());
    }

    // Legacy offset-less request remains a bounded single array.
    let legacy = exchange_wire(
        &mut client,
        fixture.request("agentHistory", &new_id().unwrap()),
    );
    assert!(legacy.error.is_none(), "{legacy:?}");
    let legacy_array = legacy.result.unwrap();
    let array = legacy_array.as_array().unwrap();
    assert!(!array.is_empty() && array.len() < 200);
    assert_eq!(array[0]["remoteSessionID"], newest);
    client.shutdown();
}

#[test]
fn paginated_list_returns_all_heavy_sessions_with_full_records() {
    let fixture = Fixture::new();
    let mut ids = Vec::new();
    for _ in 0..10 {
        let id = new_id().unwrap();
        emit_heavy_osc_7501(&fixture, &id);
        ids.push(id);
    }

    let mut client = daemon_client(&fixture);
    let mut offset = 0u64;
    let mut collected = Vec::new();
    let mut pages = 0usize;
    loop {
        let mut req = fixture.request("list", &ids[0]);
        req.offset = Some(offset);
        let resp = exchange_wire(&mut client, req);
        assert!(resp.error.is_none(), "{resp:?}");
        assert!(json_len(&resp).unwrap() <= MAX_FRAME);
        let page = resp.result.unwrap();
        assert_eq!(page["total"], 10);
        let items = page["items"].as_array().unwrap();
        pages += 1;
        collected.extend(items.iter().cloned());
        match page.get("nextOffset").and_then(Value::as_u64) {
            Some(next) => {
                assert!(!items.is_empty(), "page with nextOffset must make progress");
                assert!(next > offset, "nextOffset {next} must exceed {offset}");
                offset = next;
            }
            None => break,
        }
    }
    assert!(pages > 1, "expected >1 page, got {pages}");
    assert_eq!(collected.len(), 10);
    for pair in collected.windows(2) {
        let a_time = pair[0]["startedAt"].as_f64().unwrap();
        let b_time = pair[1]["startedAt"].as_f64().unwrap();
        let a_id = pair[0]["sessionId"].as_str().unwrap();
        let b_id = pair[1]["sessionId"].as_str().unwrap();
        assert!(
            a_time
                .total_cmp(&b_time)
                .then_with(|| a_id.cmp(b_id))
                .is_le(),
            "sessions must be ordered deterministically by startedAt then sessionId"
        );
    }
    for item in &collected {
        let session_id = item["sessionId"].as_str().unwrap();
        let expected = fixture.get(session_id);
        let records = item["agentStatus"]["records"].as_array().unwrap();
        assert!(
            !records.is_empty(),
            "paginated list must keep records for {session_id}"
        );
        assert!(
            records.iter().any(|record| record["id"] == "sentinel"),
            "missing sentinel record for {session_id}"
        );
        assert_eq!(
            item["agentStatus"]["records"],
            expected["agentStatus"]["records"]
        );
    }

    // Legacy offset-less request still compacts all 10 sessions into one array.
    let legacy = exchange_wire(&mut client, fixture.request("list", &ids[0]));
    assert!(legacy.error.is_none(), "{legacy:?}");
    let legacy_items = legacy.result.unwrap();
    let legacy_array = legacy_items.as_array().unwrap();
    assert_eq!(legacy_array.len(), 10);
    assert_eq!(
        legacy_array[0]["agentStatus"]["records"]
            .as_array()
            .unwrap()
            .len(),
        0
    );
    client.shutdown();
}

#[test]
fn paginated_catalog_offset_beyond_total_returns_empty_page() {
    let mut fixture = Fixture::new();
    let (_project, _newest, _oldest, _expected_ids) = seed_heavy_agent_history(&mut fixture);
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-c", "sleep 30"]);

    let mut client = daemon_client(&fixture);
    for (kind, total) in [("agentHistory", 200usize), ("list", 1usize)] {
        for raw_offset in [total as u64, (total + 5) as u64, u64::MAX] {
            let mut req = fixture.request(kind, &id);
            req.offset = Some(raw_offset);
            let resp = exchange_wire(&mut client, req);
            assert!(resp.error.is_none(), "{kind} offset={raw_offset}: {resp:?}");
            let page = resp.result.unwrap();
            assert_eq!(page["items"].as_array().unwrap().len(), 0);
            assert!(page.get("nextOffset").is_none());
            assert_eq!(page["total"], total);
        }
    }
    client.shutdown();
}

#[test]
fn paginated_list_compacts_single_oversized_session() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    let osc_file = fixture.root.join(format!("osc-page-big-{id}.bin"));
    let heavy = STANDARD.encode("\"".repeat(2048));
    let mut payload = Vec::new();
    payload.extend_from_slice(
        format!("\x1b]7501;state=blocked:id=task00:app=codex:kind=permission:msg={heavy}\x07")
            .as_bytes(),
    );
    for index in 1..63usize {
        payload.extend_from_slice(
            format!("\x1b]7501;state=working:id=task{index:02}:app=codex:msg={heavy}\x07")
                .as_bytes(),
        );
    }
    payload.extend_from_slice(b"\x1b]7501;state=working:id=sentinel:app=codex\x07");
    let osc_len = payload.len() as u64;
    fs::write(&osc_file, payload).unwrap();
    let arg = "a".repeat(58_000);
    fixture.create(
        &id,
        vec![
            "/bin/sh",
            "-c",
            &format!("cat '{}'; sleep 30", osc_file.to_string_lossy()),
            "sh",
            &arg,
            &arg,
            &arg,
            &arg,
        ],
    );
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let info = fixture.get(&id);
        if info["totalOutputBytes"].as_u64().unwrap_or(0) >= osc_len
            && info["agentStatus"]["phase"] == "blocked"
        {
            break;
        }
        assert!(Instant::now() < deadline, "OSC 7501 records did not apply");
        thread::sleep(Duration::from_millis(20));
    }

    let mut client = daemon_client(&fixture);
    let mut req = fixture.request("list", &id);
    req.offset = Some(0);
    let resp = exchange_wire(&mut client, req);
    assert!(resp.error.is_none(), "{resp:?}");
    assert!(json_len(&resp).unwrap() <= MAX_FRAME);
    let page = resp.result.unwrap();
    assert_eq!(page["total"], 1);
    assert!(page.get("nextOffset").is_none());
    let items = page["items"].as_array().unwrap();
    assert_eq!(items.len(), 1);
    assert_eq!(items[0]["sessionId"], id);
    assert_eq!(items[0]["agentStatus"]["phase"], "blocked");
    client.shutdown();
}

#[test]
fn attached_session_flushes_error_frame_before_disconnect() {
    let fixture = Fixture::new();
    let id = new_id().unwrap();
    fixture.create(&id, vec!["/bin/sh", "-c", "sleep 30"]);

    let (mut stream, _, _) = fixture.attach(&id, 80, 24);
    let mut unknown = Frame::new("unknown");
    unknown.request_id = Some(new_id().unwrap());
    write_frame(&mut stream, &unknown).unwrap();
    let error = loop {
        let frame = read_frame(&mut stream)
            .expect("Expected error frame before attached-session disconnect");
        if frame.kind == "error" {
            break frame;
        }
    };
    assert_eq!(error.request_id, unknown.request_id);
    assert_eq!(
        error.error.as_deref(),
        Some("Unsupported attached-session request")
    );
    assert_eq!(
        read_frame(&mut stream).unwrap_err().kind(),
        io::ErrorKind::UnexpectedEof
    );

    let (mut stream, _, _) = fixture.attach(&id, 80, 24);
    let mut invalid_resize = Frame::new("resize");
    invalid_resize.request_id = Some(new_id().unwrap());
    invalid_resize.columns = Some(0);
    invalid_resize.rows = Some(24);
    write_frame(&mut stream, &invalid_resize).unwrap();
    let error = loop {
        let frame = read_frame(&mut stream)
            .expect("Expected resize error frame before attached-session disconnect");
        if frame.kind == "error" {
            break frame;
        }
    };
    assert_eq!(error.request_id, invalid_resize.request_id);
    assert_eq!(error.error.as_deref(), Some("Invalid terminal dimensions"));
    assert_eq!(
        read_frame(&mut stream).unwrap_err().kind(),
        io::ErrorKind::UnexpectedEof
    );
}

#[test]
fn catalog_queries_skip_unrelated_session_info_probes() {
    let fixture = Fixture::new();
    let project_a = fs::canonicalize(&fixture.project).unwrap();
    let project_b = fs::canonicalize(&fixture.other).unwrap();
    let project_c_dir = fixture.root.join("third");
    fs::create_dir(&project_c_dir).unwrap();
    let project_c = fs::canonicalize(&project_c_dir).unwrap();

    let create_in = |project: &Path| {
        let id = new_id().unwrap();
        let mut req = Frame::new("create");
        req.project = Some(project.to_str().unwrap().into());
        req.session_id = Some(id.clone());
        req.command = Some(vec!["/bin/sh".into(), "-c".into(), "sleep 30".into()]);
        fixture.daemon.request(&req).unwrap();
        let session = fixture.daemon.session_arc(&id);
        (id, session)
    };

    let (id_a1, session_a1) = create_in(&project_a);
    let (id_a2, session_a2) = create_in(&project_a);
    let (_id_b, session_b) = create_in(&project_b);
    let (id_c, session_c) = create_in(&project_c);

    let baseline = [
        session_a1.profile_context_probes(),
        session_a2.profile_context_probes(),
        session_b.profile_context_probes(),
        session_c.profile_context_probes(),
    ];

    let projects = fixture
        .daemon
        .request(&Frame::new("projects"))
        .unwrap()
        .as_array()
        .unwrap()
        .iter()
        .filter_map(Value::as_str)
        .map(str::to_owned)
        .collect::<Vec<_>>();
    for project in [&project_a, &project_b, &project_c] {
        assert!(projects
            .iter()
            .any(|item| item == project.to_str().unwrap()));
    }
    assert_eq!(
        [
            session_a1.profile_context_probes(),
            session_a2.profile_context_probes(),
            session_b.profile_context_probes(),
            session_c.profile_context_probes(),
        ],
        baseline,
        "projects query must not probe Session::info()"
    );

    let mut list_a = Frame::new("list");
    list_a.project = Some(project_a.to_str().unwrap().into());
    let listed_a = fixture.daemon.request(&list_a).unwrap();
    let listed_a_ids = listed_a
        .as_array()
        .unwrap()
        .iter()
        .map(|item| item["sessionId"].as_str().unwrap().to_owned())
        .collect::<Vec<_>>();
    assert_eq!(listed_a_ids.len(), 2);
    assert!(listed_a_ids.contains(&id_a1));
    assert!(listed_a_ids.contains(&id_a2));
    assert_eq!(session_a1.profile_context_probes(), baseline[0] + 1);
    assert_eq!(session_a2.profile_context_probes(), baseline[1] + 1);
    assert_eq!(session_b.profile_context_probes(), baseline[2]);
    assert_eq!(session_c.profile_context_probes(), baseline[3]);

    // Deleting project C exercises existing_project_path without probing A or B.
    fs::remove_dir(&project_c_dir).unwrap();
    let mut list_c = Frame::new("list");
    list_c.project = Some(project_c.to_str().unwrap().into());
    let listed_c = fixture.daemon.request(&list_c).unwrap();
    let listed_c_ids = listed_c
        .as_array()
        .unwrap()
        .iter()
        .map(|item| item["sessionId"].as_str().unwrap().to_owned())
        .collect::<Vec<_>>();
    assert_eq!(listed_c_ids, vec![id_c]);
    assert_eq!(session_a1.profile_context_probes(), baseline[0] + 1);
    assert_eq!(session_a2.profile_context_probes(), baseline[1] + 1);
    assert_eq!(session_b.profile_context_probes(), baseline[2]);
    assert_eq!(session_c.profile_context_probes(), baseline[3] + 1);
}

#[test]
fn hot_path_and_global_lock_requests_avoid_extra_session_info_probes() {
    let mut fixture = Fixture::new();
    let project_a = fs::canonicalize(&fixture.project).unwrap();
    let project_b = fs::canonicalize(&fixture.other).unwrap();
    let project_a_str = project_a.to_str().unwrap().to_owned();
    let project_b_str = project_b.to_str().unwrap().to_owned();
    let state = fixture.root.join("state");
    let id_a = new_id().unwrap();
    let conversation_id = new_id().unwrap();
    let identity = agent_history::Identity {
        provider: "claude".into(),
        session_id: conversation_id.clone(),
        working_directory: project_a_str.clone(),
        config_directory: None,
        session_file: None,
        alias: None,
        configuration_environment: None,
    };
    let history = agent_history::History::open(&state).unwrap();
    history
        .note(identity.clone(), &project_a_str, &id_a)
        .unwrap();
    fixture.daemon = Daemon::new(&state).unwrap();

    let create_in = |id: &str, project: &str, command: Vec<&str>| {
        let mut req = Frame::new("create");
        req.project = Some(project.into());
        req.session_id = Some(id.into());
        req.command = Some(command.into_iter().map(str::to_owned).collect());
        fixture.daemon.request(&req).unwrap();
        fixture.daemon.session_arc(id)
    };

    let session_a = create_in(&id_a, &project_a_str, vec!["/bin/sh", "-c", "sleep 30"]);
    session_a.set_conversation_for_test(identity);
    let id_a_other = new_id().unwrap();
    let session_a_other = create_in(
        &id_a_other,
        &project_a_str,
        vec!["/bin/sh", "-c", "sleep 30"],
    );
    let id_b = new_id().unwrap();
    let session_b = create_in(&id_b, &project_b_str, vec!["/bin/sh", "-c", "sleep 30"]);
    let id_exited = new_id().unwrap();
    let session_exited = create_in(&id_exited, &project_a_str, vec!["/bin/sh", "-c", "exit 0"]);
    let deadline = Instant::now() + Duration::from_secs(5);
    while session_exited.eviction_candidate().is_none() {
        assert!(Instant::now() < deadline, "exited session did not finish");
        thread::sleep(Duration::from_millis(10));
    }
    assert_eq!(
        session_exited.eviction_candidate().map(|(id, _)| id),
        Some(id_exited.clone())
    );

    let (client, _, client_id) = fixture.attach(&id_a, 80, 24);
    let mut upload = paste_transport(&fixture);
    let baseline = [
        session_a.profile_context_probes(),
        session_a_other.profile_context_probes(),
        session_b.profile_context_probes(),
    ];

    // pasteStart + multiple pasteChunk + pasteCommit must not probe Session::info().
    let mut paste = Frame::new("pasteStart");
    paste.project = Some(project_a_str.clone());
    paste.session_id = Some(id_a.clone());
    paste.client_id = Some(client_id);
    paste.paste_files = Some(vec![PasteFile {
        name: "probe.bin".into(),
        size: 4,
    }]);
    let started = paste_exchange(&mut upload, &paste);
    assert!(started.error.is_none(), "{started:?}");
    paste.upload_id = Some(
        started.result.unwrap()["uploadId"]
            .as_str()
            .unwrap()
            .to_owned(),
    );
    paste.kind = "pasteChunk".into();
    paste.file_index = Some(0);
    for (offset, bytes) in [(0u64, [0u8, 1]), (2u64, [2u8, 3])] {
        paste.offset = Some(offset);
        paste.data = Some(STANDARD.encode(bytes));
        let chunk = paste_exchange(&mut upload, &paste);
        assert!(chunk.error.is_none(), "{chunk:?}");
    }
    paste.kind = "pasteCommit".into();
    let committed = paste_exchange(&mut upload, &paste);
    assert!(committed.error.is_none(), "{committed:?}");
    let path = PathBuf::from(committed.result.unwrap()["paths"][0].as_str().unwrap());
    assert_eq!(fs::read(&path).unwrap(), [0, 1, 2, 3]);
    assert_eq!(
        [
            session_a.profile_context_probes(),
            session_a_other.profile_context_probes(),
            session_b.profile_context_probes(),
        ],
        baseline,
        "paste requests must not probe Session::info()"
    );

    // eviction_candidate skips running sessions without kernel probes.
    assert_eq!(session_a.eviction_candidate(), None);
    assert_eq!(session_b.eviction_candidate(), None);
    assert_eq!(
        [
            session_a.profile_context_probes(),
            session_a_other.profile_context_probes(),
            session_b.profile_context_probes(),
        ],
        baseline,
        "eviction_candidate must not probe Session::info()"
    );

    // agentResume in project A probes only the matched session, skipping A's other session and B.
    let mut resume = Frame::new("agentResume");
    resume.project = Some(project_a_str.clone());
    resume.provider = Some("claude".into());
    resume.conversation_id = Some(conversation_id);
    let resumed = fixture.daemon.request(&resume).unwrap();
    assert_eq!(resumed["sessionId"], id_a);
    assert_eq!(
        session_a.profile_context_probes(),
        baseline[0] + 1,
        "agentResume should probe only the matched live session"
    );
    assert_eq!(session_a_other.profile_context_probes(), baseline[1]);
    assert_eq!(session_b.profile_context_probes(), baseline[2]);

    // create with an existing session ID from another project must not probe Session::info().
    let mut collide = Frame::new("create");
    collide.project = Some(project_b_str.clone());
    collide.session_id = Some(id_a.clone());
    assert!(fixture
        .daemon
        .request(&collide)
        .unwrap_err()
        .to_string()
        .contains("different project"));
    assert_eq!(session_a.profile_context_probes(), baseline[0] + 1);
    assert_eq!(session_a_other.profile_context_probes(), baseline[1]);
    assert_eq!(session_b.profile_context_probes(), baseline[2]);

    // get probes Session::info() once (not twice).
    let mut get_a = Frame::new("get");
    get_a.project = Some(project_a_str.clone());
    get_a.session_id = Some(id_a.clone());
    assert_eq!(fixture.daemon.request(&get_a).unwrap()["sessionId"], id_a);
    assert_eq!(
        session_a.profile_context_probes(),
        baseline[0] + 2,
        "get should probe Session::info() exactly once"
    );
    assert_eq!(session_a_other.profile_context_probes(), baseline[1]);
    assert_eq!(session_b.profile_context_probes(), baseline[2]);

    // terminate must not probe Session::info() (0 probes, not 2).
    for (id, project) in [(&id_a, &project_a_str), (&id_b, &project_b_str)] {
        let mut term = Frame::new("terminate");
        term.project = Some(project.clone());
        term.session_id = Some(id.clone());
        assert_eq!(
            fixture.daemon.request(&term).unwrap()["terminated"],
            Value::Bool(true)
        );
    }
    assert_eq!(
        session_a.profile_context_probes(),
        baseline[0] + 2,
        "terminate must not probe Session::info()"
    );
    assert_eq!(session_a_other.profile_context_probes(), baseline[1]);
    assert_eq!(
        session_b.profile_context_probes(),
        baseline[2],
        "terminate must not probe Session::info()"
    );

    upload.shutdown();
    client.shutdown();
}
