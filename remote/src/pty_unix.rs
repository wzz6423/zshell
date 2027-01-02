use crate::protocol::invalid;
use std::collections::BTreeMap;
use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::{Child, Command, Stdio};
#[cfg(test)]
use std::sync::atomic::AtomicUsize;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

struct PtyIo {
    master: File,
    wake_rx: File,
}

pub struct Pty {
    master: RwLock<Option<PtyIo>>,
    wake_tx: Mutex<Option<File>>,
    closed: AtomicBool,
    pid: i32,
    started: Option<u64>,
    #[cfg(test)]
    terminate_calls: AtomicUsize,
}

pub struct PtyChild(Child);

impl PtyChild {
    pub fn wait(&mut self) -> i32 {
        self.0
            .wait()
            .map(|status| {
                status
                    .code()
                    .unwrap_or_else(|| 128 + status.signal().unwrap_or(0))
            })
            .unwrap_or(1)
    }
}

impl Pty {
    pub fn spawn(
        command: &[String],
        project: &str,
        environment: BTreeMap<String, String>,
        environment_removals: &[&str],
        columns: u16,
        rows: u16,
    ) -> io::Result<(Arc<Self>, PtyChild)> {
        let term = environment
            .get("TERM")
            .cloned()
            .unwrap_or_else(|| "xterm-256color".into());
        if term.is_empty()
            || term.len() > 128
            || !term
                .bytes()
                .all(|byte| byte.is_ascii_alphanumeric() || b".-_+".contains(&byte))
        {
            return Err(invalid("Invalid terminal type"));
        }
        let (master, slave) = open_pty(columns, rows)?;
        let (wake_rx, wake_tx) = open_wake_pipe()?;
        let mut launch = Command::new(&command[0]);
        launch
            .args(&command[1..])
            .current_dir(project)
            .stdin(Stdio::from(slave.try_clone()?))
            .stdout(Stdio::from(slave.try_clone()?))
            .stderr(Stdio::from(slave));
        for (key, _) in std::env::vars().filter(|(key, _)| key.starts_with("ZSHELL_")) {
            launch.env_remove(key);
        }
        for key in environment_removals {
            launch.env_remove(key);
        }
        launch
            .envs(environment)
            .env("TERM", term)
            .env("COLORTERM", "truecolor")
            .env("TERM_PROGRAM", "ghostty");
        unsafe {
            launch.pre_exec(|| {
                // Reset inherited signal mask and ignored dispositions so shells do not
                // inherit blocked signals or SIG_IGN from the daemon/SSH environment;
                // POSIX sh cannot re-enable a trap for an inherited ignored signal, and
                // ignored SIGPIPE breaks pipelines.
                let mut empty: libc::sigset_t = std::mem::zeroed();
                if libc::sigemptyset(&mut empty) != 0
                    || libc::sigprocmask(libc::SIG_SETMASK, &empty, std::ptr::null_mut()) != 0
                {
                    return Err(io::Error::last_os_error());
                }
                let mut default_action: libc::sigaction = std::mem::zeroed();
                default_action.sa_sigaction = libc::SIG_DFL;
                default_action.sa_flags = 0;
                if libc::sigemptyset(&mut default_action.sa_mask) != 0 {
                    return Err(io::Error::last_os_error());
                }
                for signal in [
                    libc::SIGHUP,
                    libc::SIGINT,
                    libc::SIGQUIT,
                    libc::SIGTERM,
                    libc::SIGTSTP,
                    libc::SIGTTIN,
                    libc::SIGTTOU,
                    libc::SIGCHLD,
                    libc::SIGPIPE,
                ] {
                    if libc::sigaction(signal, &default_action, std::ptr::null_mut()) != 0 {
                        return Err(io::Error::last_os_error());
                    }
                }
                if libc::setsid() < 0 || libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let child = launch.spawn()?;
        let pid = child.id() as i32;
        // Capture start time even if the leader already exited into a zombie or is setuid.
        let started = crate::agent_process::process_start_time(pid);
        let pty = Arc::new(Self {
            master: RwLock::new(Some(PtyIo { master, wake_rx })),
            wake_tx: Mutex::new(Some(wake_tx)),
            closed: AtomicBool::new(false),
            pid,
            started,
            #[cfg(test)]
            terminate_calls: AtomicUsize::new(0),
        });
        Ok((pty, PtyChild(child)))
    }
    pub fn pid(&self) -> i32 {
        self.pid
    }
    #[cfg(test)]
    pub fn terminate_calls(&self) -> usize {
        self.terminate_calls.load(Ordering::Acquire)
    }
    pub fn foreground_pid(&self) -> Option<i32> {
        let master = self.master.read().unwrap();
        let pid = unsafe { libc::tcgetpgrp(master.as_ref()?.master.as_raw_fd()) };
        (pid > 1).then_some(pid)
    }
    pub fn owns_process(&self, _pid: i32) -> bool {
        true
    }
    pub fn write(&self, bytes: &[u8]) -> io::Result<()> {
        let master = self.master.read().unwrap();
        let io = master.as_ref().ok_or_else(|| invalid("PTY has closed"))?;
        write_pty(io.master.as_raw_fd(), bytes)
    }
    pub fn read(&self, bytes: &mut [u8]) -> io::Result<usize> {
        if self.closed.load(Ordering::Acquire) {
            return Ok(0);
        }
        let master = self.master.read().unwrap();
        let Some(io) = master.as_ref() else {
            return Ok(0);
        };
        read_pty(io.master.as_raw_fd(), io.wake_rx.as_raw_fd(), bytes, |_| {})
    }
    pub fn wake(&self) {
        self.closed.store(true, Ordering::Release);
        if let Some(wake_tx) = self.wake_tx.lock().unwrap().as_ref() {
            let byte = [1u8];
            loop {
                let result = unsafe { libc::write(wake_tx.as_raw_fd(), byte.as_ptr().cast(), 1) };
                if result >= 0 {
                    return;
                }
                if io::Error::last_os_error().kind() == io::ErrorKind::Interrupted {
                    continue;
                }
                // WouldBlock means a wake byte is already queued in the pipe.
                return;
            }
        }
    }
    pub fn close(&self) {
        self.wake();
        self.master.write().unwrap().take();
        self.wake_tx.lock().unwrap().take();
    }
    pub fn resize(&self, columns: u16, rows: u16) -> io::Result<()> {
        let master = self.master.read().unwrap();
        let io = master.as_ref().ok_or_else(|| invalid("PTY has closed"))?;
        let size = libc::winsize {
            ws_col: columns,
            ws_row: rows,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        if unsafe { libc::ioctl(io.master.as_raw_fd(), libc::TIOCSWINSZ as _, &size) } == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }
    pub fn terminate(&self, force: bool) {
        #[cfg(test)]
        self.terminate_calls.fetch_add(1, Ordering::AcqRel);
        signal_session(
            self.pid,
            self.started,
            if force { libc::SIGKILL } else { libc::SIGHUP },
        );
    }
    pub fn has_live_members(&self) -> bool {
        let Some(expected_started) = self.started else {
            return false;
        };
        !session_signal_targets(
            self.pid,
            expected_started,
            session_processes(self.pid),
            crate::agent_process::process,
            |pid| unsafe { libc::getsid(pid) },
        )
        .is_empty()
    }
}

fn open_pty(columns: u16, rows: u16) -> io::Result<(File, File)> {
    let mut master = -1;
    let mut slave = -1;
    let mut size = libc::winsize {
        ws_col: columns,
        ws_row: rows,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    if unsafe {
        libc::openpty(
            &mut master,
            &mut slave,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            &mut size,
        )
    } != 0
    {
        return Err(io::Error::last_os_error());
    }
    let master = unsafe { File::from_raw_fd(master) };
    let slave = unsafe { File::from_raw_fd(slave) };
    for fd in [master.as_raw_fd(), slave.as_raw_fd()] {
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    let flags = unsafe { libc::fcntl(master.as_raw_fd(), libc::F_GETFL) };
    if flags < 0
        || unsafe { libc::fcntl(master.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0
    {
        return Err(io::Error::last_os_error());
    }
    Ok((master, slave))
}

fn open_wake_pipe() -> io::Result<(File, File)> {
    let mut fds = [-1; 2];
    if unsafe { libc::pipe(fds.as_mut_ptr()) } != 0 {
        return Err(io::Error::last_os_error());
    }
    let rx = unsafe { File::from_raw_fd(fds[0]) };
    let tx = unsafe { File::from_raw_fd(fds[1]) };
    for fd in [rx.as_raw_fd(), tx.as_raw_fd()] {
        if unsafe { libc::fcntl(fd, libc::F_SETFD, libc::FD_CLOEXEC) } < 0 {
            return Err(io::Error::last_os_error());
        }
        let flags = unsafe { libc::fcntl(fd, libc::F_GETFL) };
        if flags < 0 || unsafe { libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0 {
            return Err(io::Error::last_os_error());
        }
    }
    Ok((rx, tx))
}

fn read_pty(
    fd: RawFd,
    wake_fd: RawFd,
    bytes: &mut [u8],
    mut on_poll: impl FnMut(i32),
) -> io::Result<usize> {
    loop {
        let mut descriptors = [
            libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            },
            libc::pollfd {
                fd: wake_fd,
                events: libc::POLLIN,
                revents: 0,
            },
        ];
        // Block until the PTY master is readable, hung up, errored, or woken by Pty::wake so
        // idle sessions do not wake on a timer and forced teardown cannot deadlock on close.
        let timeout_ms = -1;
        on_poll(timeout_ms);
        if unsafe { libc::poll(descriptors.as_mut_ptr(), 2, timeout_ms) } < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        if descriptors[1].revents != 0 {
            return Ok(0);
        }
        if descriptors[0].revents == 0 {
            continue;
        }
        let count =
            unsafe { libc::read(descriptors[0].fd, bytes.as_mut_ptr().cast(), bytes.len()) };
        if count >= 0 {
            return Ok(count as usize);
        }
        let error = io::Error::last_os_error();
        if matches!(
            error.kind(),
            io::ErrorKind::Interrupted | io::ErrorKind::WouldBlock
        ) {
            continue;
        }
        return Err(error);
    }
}

fn write_pty(fd: RawFd, bytes: &[u8]) -> io::Result<()> {
    let deadline = Instant::now() + Duration::from_secs(2);
    let mut offset = 0;
    while offset < bytes.len() {
        if Instant::now() >= deadline {
            return Err(invalid("PTY input timed out"));
        }
        let count =
            unsafe { libc::write(fd, bytes[offset..].as_ptr().cast(), bytes.len() - offset) };
        if count > 0 {
            offset += count as usize;
            continue;
        }
        if count == 0 {
            return Err(io::ErrorKind::WriteZero.into());
        }
        let error = io::Error::last_os_error();
        if error.kind() == io::ErrorKind::Interrupted {
            continue;
        }
        if error.kind() != io::ErrorKind::WouldBlock {
            return Err(error);
        }
        let mut descriptor = libc::pollfd {
            fd,
            events: libc::POLLOUT,
            revents: 0,
        };
        let remaining = deadline.saturating_duration_since(Instant::now());
        let wait = remaining.as_nanos().div_ceil(1_000_000) as i32;
        if unsafe { libc::poll(&mut descriptor, 1, wait) } < 0 {
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted {
                return Err(error);
            }
        }
    }
    Ok(())
}

fn root_pid_reused(
    root: i32,
    expected_started: u64,
    lookup: impl FnOnce(i32) -> Option<crate::agent_process::Process>,
) -> bool {
    lookup(root).is_some_and(|process| process.started != expected_started)
}

fn session_signal_targets(
    root: i32,
    expected_started: u64,
    candidates: Vec<i32>,
    mut lookup: impl FnMut(i32) -> Option<crate::agent_process::Process>,
    mut getsid: impl FnMut(i32) -> i32,
) -> Vec<(i32, i32, u64)> {
    if root_pid_reused(root, expected_started, &mut lookup) {
        return Vec::new();
    }
    candidates
        .into_iter()
        .filter_map(|pid| {
            if getsid(pid) != root {
                return None;
            }
            let process = lookup(pid)?;
            (process.started >= expected_started).then_some((pid, process.group, process.started))
        })
        .collect()
}

fn signal_session(root: i32, expected_started: Option<u64>, signal: i32) {
    let Some(expected_started) = expected_started else {
        return;
    };
    let targets = session_signal_targets(
        root,
        expected_started,
        session_processes(root),
        crate::agent_process::process,
        |pid| unsafe { libc::getsid(pid) },
    );
    let mut groups = std::collections::HashSet::new();
    for &(_, group, _) in &targets {
        if group > 1 && group != unsafe { libc::getpgrp() } {
            groups.insert(group);
        }
    }
    for group in groups {
        let group_verified = targets.iter().any(|&(pid, target_group, started)| {
            target_group == group
                && unsafe { libc::getsid(pid) } == root
                && crate::agent_process::process(pid)
                    .is_some_and(|process| process.started == started)
        });
        if group_verified && !root_pid_reused(root, expected_started, crate::agent_process::process)
        {
            unsafe {
                libc::kill(-group, signal);
            }
        }
    }
    for (pid, _, started) in targets {
        if root_pid_reused(root, expected_started, crate::agent_process::process) {
            return;
        }
        if unsafe { libc::getsid(pid) } == root
            && crate::agent_process::process(pid).is_some_and(|process| process.started == started)
        {
            unsafe {
                libc::kill(pid, signal);
            }
        }
    }
}

#[cfg(target_os = "linux")]
fn session_processes(root: i32) -> Vec<i32> {
    std::fs::read_dir("/proc")
        .into_iter()
        .flatten()
        .filter_map(Result::ok)
        .filter_map(|entry| entry.file_name().to_str()?.parse::<i32>().ok())
        .filter(|pid| *pid > 1 && unsafe { libc::getsid(*pid) } == root)
        .collect()
}

#[cfg(target_os = "macos")]
fn session_processes(root: i32) -> Vec<i32> {
    unsafe extern "C" {
        fn proc_listallpids(buffer: *mut libc::c_void, buffersize: libc::c_int) -> libc::c_int;
    }
    let count = unsafe { proc_listallpids(std::ptr::null_mut(), 0) };
    if count <= 0 {
        return vec![root];
    }
    let mut pids = vec![0; count as usize + 64];
    let actual = unsafe {
        proc_listallpids(
            pids.as_mut_ptr().cast(),
            (pids.len() * std::mem::size_of::<i32>()) as i32,
        )
    };
    pids.into_iter()
        .take(actual.max(0) as usize)
        .filter(|pid| *pid > 1 && unsafe { libc::getsid(*pid) } == root)
        .collect()
}

pub fn login_shell() -> String {
    let mut entry = unsafe { std::mem::zeroed::<libc::passwd>() };
    let mut buffer = vec![0; 16 * 1024];
    let mut result = std::ptr::null_mut();
    if unsafe {
        libc::getpwuid_r(
            libc::geteuid(),
            &mut entry,
            buffer.as_mut_ptr().cast(),
            buffer.len(),
            &mut result,
        )
    } == 0
        && !result.is_null()
        && !entry.pw_shell.is_null()
    {
        let shell = unsafe { std::ffi::CStr::from_ptr(entry.pw_shell) }
            .to_string_lossy()
            .into_owned();
        if shell.starts_with('/') && std::path::Path::new(&shell).is_file() {
            return shell;
        }
    }
    "/bin/sh".into()
}

pub fn default_command(initialization: Option<&str>) -> Vec<String> {
    match initialization {
        Some(initialization) => vec![
            "/bin/sh".into(),
            "-c".into(),
            format!("{initialization}\nexec \"$1\" -l"),
            "zshell-remote".into(),
            login_shell(),
        ],
        None => vec![login_shell(), "-l".into()],
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::new_id;
    use std::path::PathBuf;
    use std::sync::atomic::Ordering;
    use std::sync::mpsc;
    use std::thread;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new() -> Self {
            let path = std::env::temp_dir().join(format!("zshell-pty-test-{}", new_id().unwrap()));
            std::fs::create_dir_all(&path).unwrap();
            Self(path)
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    struct ChildGuard {
        pty: Arc<Pty>,
        child: Option<PtyChild>,
    }

    impl ChildGuard {
        fn spawn(args: &[&str], dir: &std::path::Path) -> Self {
            let command = args.iter().map(|arg| (*arg).to_owned()).collect::<Vec<_>>();
            let (pty, child) = Pty::spawn(
                &command,
                dir.to_str().unwrap(),
                BTreeMap::new(),
                &[],
                80,
                24,
            )
            .unwrap();
            Self {
                pty,
                child: Some(child),
            }
        }

        fn wait(&mut self) -> i32 {
            self.child.take().unwrap().wait()
        }
    }

    impl Drop for ChildGuard {
        fn drop(&mut self) {
            if let Some(mut child) = self.child.take() {
                self.pty.terminate(true);
                let _ = child.wait();
            }
            self.pty.close();
        }
    }

    fn is_eof(result: &io::Result<usize>) -> bool {
        match result {
            Ok(0) => true,
            #[cfg(target_os = "linux")]
            Err(error) => error.raw_os_error() == Some(libc::EIO),
            _ => false,
        }
    }

    fn read_until_eof(pty: &Pty, mut output: Vec<u8>) -> Vec<u8> {
        let mut buffer = [0u8; 4096];
        loop {
            let result = pty.read(&mut buffer);
            if is_eof(&result) {
                return output;
            }
            let count = result.expect("PTY read failed before EOF");
            output.extend_from_slice(&buffer[..count]);
        }
    }

    #[test]
    fn read_delivers_output_and_eof_after_idle_wait() {
        let dir = TestDir::new();
        let mut child =
            ChildGuard::spawn(&["/bin/sh", "-c", "sleep 0.4; printf 'READY\\n'"], &dir.0);
        let pty = child.pty.clone();
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let _ = tx.send(read_until_eof(&pty, Vec::new()));
        });
        let output = rx
            .recv_timeout(Duration::from_secs(4))
            .expect("PTY reader did not wake for output and EOF");
        assert!(
            String::from_utf8_lossy(&output).contains("READY"),
            "Unexpected PTY output: {:?}",
            String::from_utf8_lossy(&output)
        );
        assert_eq!(child.wait(), 0);
    }

    #[test]
    fn read_waits_with_infinite_poll_timeout() {
        let dir = TestDir::new();
        let mut child =
            ChildGuard::spawn(&["/bin/sh", "-c", "sleep 0.4; printf 'READY\\n'"], &dir.0);
        let poll_calls = Arc::new(AtomicUsize::new(0));
        let timeouts = Arc::new(Mutex::new(Vec::new()));
        let pty = child.pty.clone();
        let reader_calls = poll_calls.clone();
        let reader_timeouts = timeouts.clone();
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut buffer = [0u8; 4096];
            let result = {
                let master = pty.master.read().unwrap();
                let io = master.as_ref().unwrap();
                read_pty(
                    io.master.as_raw_fd(),
                    io.wake_rx.as_raw_fd(),
                    &mut buffer,
                    |timeout_ms| {
                        reader_calls.fetch_add(1, Ordering::AcqRel);
                        reader_timeouts.lock().unwrap().push(timeout_ms);
                    },
                )
            };
            let _ = tx.send(result.map(|count| buffer[..count].to_vec()));
        });
        let first = rx
            .recv_timeout(Duration::from_secs(4))
            .expect("PTY reader did not wake for output")
            .expect("PTY read failed");
        let observed = timeouts.lock().unwrap().clone();
        assert_eq!(observed, vec![-1]);
        assert_eq!(poll_calls.load(Ordering::Acquire), 1);
        let output = read_until_eof(&child.pty, first);
        assert!(
            String::from_utf8_lossy(&output).contains("READY"),
            "Unexpected PTY output: {:?}",
            String::from_utf8_lossy(&output)
        );
        assert_eq!(child.wait(), 0);
    }

    #[test]
    fn read_retries_after_eintr() {
        let test = "pty::implementation::tests::read_retries_after_eintr";
        if !crate::tests::isolated_resource_probe(test) {
            return;
        }

        static SIGNAL_COUNT: AtomicUsize = AtomicUsize::new(0);
        extern "C" fn handle_sigusr1(_signal: libc::c_int) {
            SIGNAL_COUNT.fetch_add(1, Ordering::Relaxed);
        }
        struct SignalGuard(libc::sigaction);
        impl Drop for SignalGuard {
            fn drop(&mut self) {
                unsafe {
                    libc::sigaction(libc::SIGUSR1, &self.0, std::ptr::null_mut());
                }
            }
        }
        #[derive(Clone, Copy)]
        struct ThreadId(libc::pthread_t);
        unsafe impl Send for ThreadId {}

        let mut action: libc::sigaction = unsafe { std::mem::zeroed() };
        action.sa_sigaction = handle_sigusr1 as *const () as libc::sighandler_t;
        action.sa_flags = 0;
        unsafe { libc::sigemptyset(&mut action.sa_mask) };
        let mut previous: libc::sigaction = unsafe { std::mem::zeroed() };
        assert_eq!(
            unsafe { libc::sigaction(libc::SIGUSR1, &action, &mut previous) },
            0
        );
        let _signal_guard = SignalGuard(previous);
        SIGNAL_COUNT.store(0, Ordering::Release);

        let dir = TestDir::new();
        let mut child = ChildGuard::spawn(
            &["/bin/sh", "-c", "read -r _ && printf 'AFTER_SIGNAL\\n'"],
            &dir.0,
        );
        let poll_calls = Arc::new(AtomicUsize::new(0));
        let reader_calls = poll_calls.clone();
        let pty = child.pty.clone();
        let (thread_tx, thread_rx) = mpsc::channel();
        let (result_tx, result_rx) = mpsc::channel();
        let reader = thread::spawn(move || {
            let _ = thread_tx.send(ThreadId(unsafe { libc::pthread_self() }));
            let mut buffer = [0u8; 4096];
            let result = {
                let master = pty.master.read().unwrap();
                let io = master.as_ref().unwrap();
                read_pty(
                    io.master.as_raw_fd(),
                    io.wake_rx.as_raw_fd(),
                    &mut buffer,
                    |_| {
                        reader_calls.fetch_add(1, Ordering::AcqRel);
                    },
                )
            };
            let _ = result_tx.send(result.map(|count| buffer[..count].to_vec()));
        });

        let target = thread_rx
            .recv_timeout(Duration::from_secs(2))
            .expect("Reader thread did not report its thread ID");
        let deadline = Instant::now() + Duration::from_secs(2);
        while poll_calls.load(Ordering::Acquire) < 1 {
            assert!(Instant::now() < deadline, "Reader did not enter poll");
            thread::sleep(Duration::from_millis(5));
        }
        while poll_calls.load(Ordering::Acquire) < 2 {
            assert!(Instant::now() < deadline, "SIGUSR1 did not interrupt poll");
            if let Ok(premature) = result_rx.try_recv() {
                panic!("PTY read returned early instead of retrying EINTR: {premature:?}");
            }
            thread::sleep(Duration::from_millis(20));
            assert_eq!(unsafe { libc::pthread_kill(target.0, libc::SIGUSR1) }, 0);
            thread::sleep(Duration::from_millis(20));
        }
        assert!(SIGNAL_COUNT.load(Ordering::Acquire) >= 1);

        child.pty.write(b"\n").unwrap();
        let first = result_rx
            .recv_timeout(Duration::from_secs(4))
            .expect("PTY read did not wake after child wrote output")
            .expect("PTY read failed after EINTR");
        reader.join().unwrap();
        let output = read_until_eof(&child.pty, first);
        assert!(
            String::from_utf8_lossy(&output).contains("AFTER_SIGNAL"),
            "Unexpected PTY output: {:?}",
            String::from_utf8_lossy(&output)
        );
        assert_eq!(child.wait(), 0);
    }

    #[test]
    fn read_handles_immediate_slave_close() {
        let dir = TestDir::new();
        // Pty::spawn acquires a controlling terminal via TIOCSCTTY. On Linux closing 0/1/2 drops
        // the slave immediately; on macOS the session keeps the controlling tty referenced until
        // it exits, so exit after a short sleep rather than gating exit on EOF.
        let mut child =
            ChildGuard::spawn(&["/bin/sh", "-c", "exec 0<&- 1>&- 2>&-; sleep 0.3"], &dir.0);
        let pty = child.pty.clone();
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut buffer = [0u8; 4096];
            let _ = tx.send(pty.read(&mut buffer));
        });
        let result = rx
            .recv_timeout(Duration::from_secs(4))
            .expect("PTY read did not wake after slave close");
        assert!(
            is_eof(&result),
            "Expected EOF or Linux EIO after slave close, got {result:?}"
        );
        assert_eq!(child.wait(), 0);
    }

    #[test]
    fn read_wakes_immediately_on_wake_pipe_without_deadlock() {
        let dir = TestDir::new();
        let mut child = ChildGuard::spawn(&["/bin/sh", "-c", "sleep 30"], &dir.0);
        let pty = child.pty.clone();
        let (tx, rx) = mpsc::channel();
        let reader = thread::spawn(move || {
            let mut buffer = [0u8; 4096];
            let _ = tx.send(pty.read(&mut buffer));
        });
        thread::sleep(Duration::from_millis(50));
        let started = Instant::now();
        child.pty.wake();
        let result = rx
            .recv_timeout(Duration::from_secs(2))
            .expect("PTY reader did not wake on self-pipe");
        assert_eq!(result.unwrap(), 0);
        assert!(started.elapsed() < Duration::from_millis(500));
        reader.join().unwrap();
        child.pty.close();
        child.pty.terminate(true);
        let _ = child.wait();
    }

    #[test]
    fn session_signal_targets_guard_against_pid_reuse() {
        let process = |group, started| crate::agent_process::Process {
            parent: 1,
            group,
            started,
            executable: "/bin/sh".into(),
            arguments: Vec::new(),
        };
        let reused = session_signal_targets(
            100,
            500,
            vec![100, 101],
            |pid| match pid {
                100 => Some(process(100, 900)),
                101 => Some(process(100, 910)),
                _ => None,
            },
            |_| 100,
        );
        assert!(reused.is_empty());

        let matching = session_signal_targets(
            100,
            500,
            vec![100, 101, 102, 103],
            |pid| match pid {
                100 => None,
                101 => Some(process(101, 550)),
                102 => Some(process(102, 499)),
                103 => Some(process(103, 600)),
                _ => None,
            },
            |pid| if pid == 103 { 200 } else { 100 },
        );
        assert_eq!(matching, vec![(101, 101, 550)]);
    }

    #[test]
    fn spawn_captures_start_time_for_exiting_zombie_leader_and_reaps_members() {
        let dir = TestDir::new();
        let pidfile = dir.0.join("sleeper.pid");
        let mut child = ChildGuard::spawn(
            &[
                "/bin/sh",
                "-c",
                "trap '' HUP; sleep 30 </dev/null >/dev/null 2>&1 & printf '%s' \"$!\" > \"$1\"; exit 0",
                "sh",
                pidfile.to_str().unwrap(),
            ],
            &dir.0,
        );
        let deadline = Instant::now() + Duration::from_secs(5);
        let sleeper_pid = loop {
            if let Ok(text) = std::fs::read_to_string(&pidfile) {
                if let Ok(pid) = text.trim().parse::<i32>() {
                    if pid > 1 {
                        break pid;
                    }
                }
            }
            assert!(
                Instant::now() < deadline,
                "Background sleeper did not record its PID"
            );
            thread::sleep(Duration::from_millis(10));
        };
        // Wait until the shell leader has exited into an unreaped zombie so
        // process_start_time is exercised on the zombie leader path too.
        while crate::agent_process::process(child.pty.pid()).is_some() {
            assert!(
                Instant::now() < deadline,
                "Shell leader did not become a zombie before timeout"
            );
            thread::sleep(Duration::from_millis(10));
        }
        assert!(child.pty.started.is_some());
        assert_eq!(
            crate::agent_process::process_start_time(child.pty.pid()),
            child.pty.started
        );
        #[cfg(target_os = "macos")]
        {
            assert_eq!(
                crate::agent_process::process_start_time_sysctl(child.pty.pid()),
                child.pty.started
            );
            let self_pid = std::process::id() as i32;
            assert_eq!(
                crate::agent_process::process_start_time_sysctl(self_pid),
                crate::agent_process::process(self_pid).map(|process| process.started)
            );
        }
        assert!(child.pty.has_live_members());
        child.pty.terminate(true);
        let reap_deadline = Instant::now() + Duration::from_secs(5);
        loop {
            let alive = unsafe { libc::kill(sleeper_pid, 0) };
            if alive == -1 && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH) {
                break;
            }
            assert!(
                Instant::now() < reap_deadline,
                "Background sleeper {sleeper_pid} survived terminate(true)"
            );
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(child.wait(), 0);
    }

    #[test]
    fn spawn_resets_inherited_signal_mask_and_ignored_dispositions() {
        let test =
            "pty::implementation::tests::spawn_resets_inherited_signal_mask_and_ignored_dispositions";
        if !crate::tests::isolated_resource_probe(test) {
            return;
        }

        struct RestoreSignals {
            hup: libc::sigaction,
            int: libc::sigaction,
            mask: libc::sigset_t,
        }
        impl Drop for RestoreSignals {
            fn drop(&mut self) {
                unsafe {
                    libc::sigaction(libc::SIGHUP, &self.hup, std::ptr::null_mut());
                    libc::sigaction(libc::SIGINT, &self.int, std::ptr::null_mut());
                    libc::sigprocmask(libc::SIG_SETMASK, &self.mask, std::ptr::null_mut());
                }
            }
        }

        let mut prev_hup: libc::sigaction = unsafe { std::mem::zeroed() };
        let mut prev_int: libc::sigaction = unsafe { std::mem::zeroed() };
        let mut prev_mask: libc::sigset_t = unsafe { std::mem::zeroed() };
        assert_eq!(
            unsafe { libc::sigaction(libc::SIGHUP, std::ptr::null(), &mut prev_hup) },
            0
        );
        assert_eq!(
            unsafe { libc::sigaction(libc::SIGINT, std::ptr::null(), &mut prev_int) },
            0
        );
        assert_eq!(
            unsafe { libc::sigprocmask(libc::SIG_SETMASK, std::ptr::null(), &mut prev_mask) },
            0
        );
        let _restore = RestoreSignals {
            hup: prev_hup,
            int: prev_int,
            mask: prev_mask,
        };

        let mut ignore: libc::sigaction = unsafe { std::mem::zeroed() };
        ignore.sa_sigaction = libc::SIG_IGN;
        ignore.sa_flags = 0;
        assert_eq!(unsafe { libc::sigemptyset(&mut ignore.sa_mask) }, 0);
        assert_eq!(
            unsafe { libc::sigaction(libc::SIGHUP, &ignore, std::ptr::null_mut()) },
            0
        );
        assert_eq!(
            unsafe { libc::sigaction(libc::SIGINT, &ignore, std::ptr::null_mut()) },
            0
        );
        let mut blocked: libc::sigset_t = unsafe { std::mem::zeroed() };
        assert_eq!(unsafe { libc::sigemptyset(&mut blocked) }, 0);
        assert_eq!(unsafe { libc::sigaddset(&mut blocked, libc::SIGTERM) }, 0);
        assert_eq!(
            unsafe { libc::sigprocmask(libc::SIG_BLOCK, &blocked, std::ptr::null_mut()) },
            0
        );
        let mut active_mask: libc::sigset_t = unsafe { std::mem::zeroed() };
        assert_eq!(
            unsafe { libc::sigprocmask(libc::SIG_SETMASK, std::ptr::null(), &mut active_mask) },
            0
        );
        assert_eq!(unsafe { libc::sigismember(&active_mask, libc::SIGTERM) }, 1);

        let dir = TestDir::new();
        for (trap_name, signal, marker) in [
            ("HUP", libc::SIGHUP, "GOT_HUP"),
            ("TERM", libc::SIGTERM, "GOT_TERM"),
            ("INT", libc::SIGINT, "GOT_INT"),
        ] {
            let script = format!(
                "sleep 30 &\nsleeper=$!\ntrap 'kill \"$sleeper\" 2>/dev/null; wait \"$sleeper\" 2>/dev/null; printf \"{marker}\\n\"; exit 0' {trap_name}\nprintf 'READY\\n'\nwait \"$sleeper\""
            );
            let mut child = ChildGuard::spawn(&["/bin/sh", "-c", &script], &dir.0);
            let pty = child.pty.clone();
            let (tx, rx) = mpsc::channel();
            let reader = thread::spawn(move || {
                let mut buffer = [0u8; 4096];
                loop {
                    let result = pty.read(&mut buffer);
                    if is_eof(&result) {
                        break;
                    }
                    let Ok(count) = result else {
                        break;
                    };
                    if tx.send(buffer[..count].to_vec()).is_err() {
                        break;
                    }
                }
            });

            let deadline = Instant::now() + Duration::from_secs(5);
            let mut output = Vec::new();
            while !String::from_utf8_lossy(&output).contains("READY") {
                let remaining = deadline
                    .checked_duration_since(Instant::now())
                    .unwrap_or_else(|| {
                        panic!(
                            "Child did not become ready for {trap_name}; output={:?}",
                            String::from_utf8_lossy(&output)
                        )
                    });
                let chunk = rx.recv_timeout(remaining).unwrap_or_else(|error| {
                    panic!(
                        "Timed out or disconnected waiting for READY ({trap_name}): {error}; output={:?}",
                        String::from_utf8_lossy(&output)
                    )
                });
                output.extend_from_slice(&chunk);
            }

            assert_eq!(unsafe { libc::kill(child.pty.pid(), signal) }, 0);

            loop {
                let remaining = deadline
                    .checked_duration_since(Instant::now())
                    .unwrap_or_else(|| {
                        panic!(
                            "Child did not exit after {trap_name}; output={:?}",
                            String::from_utf8_lossy(&output)
                        )
                    });
                match rx.recv_timeout(remaining) {
                    Ok(chunk) => output.extend_from_slice(&chunk),
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    Err(mpsc::RecvTimeoutError::Timeout) => {
                        panic!(
                            "Timed out waiting for EOF after {trap_name}; output={:?}",
                            String::from_utf8_lossy(&output)
                        );
                    }
                }
            }
            reader.join().unwrap();
            let text = String::from_utf8_lossy(&output);
            assert!(
                text.contains(marker),
                "Expected {marker} after {trap_name}, got {text:?}"
            );
            assert_eq!(child.wait(), 0, "Unexpected exit status after {trap_name}");
        }
    }
}
