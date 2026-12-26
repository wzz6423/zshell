use crate::protocol::invalid;
use std::collections::BTreeMap;
use std::fs::File;
use std::io;
use std::os::fd::{AsRawFd, FromRawFd, RawFd};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::{Child, Command, Stdio};
use std::sync::{Arc, RwLock};
use std::time::{Duration, Instant};

pub struct Pty {
    master: RwLock<Option<File>>,
    pid: i32,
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
                if libc::setsid() < 0 || libc::ioctl(0, libc::TIOCSCTTY as _, 0) < 0 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let child = launch.spawn()?;
        let pty = Arc::new(Self {
            master: RwLock::new(Some(master)),
            pid: child.id() as i32,
        });
        Ok((pty, PtyChild(child)))
    }
    pub fn pid(&self) -> i32 {
        self.pid
    }
    pub fn foreground_pid(&self) -> Option<i32> {
        let master = self.master.read().unwrap();
        let pid = unsafe { libc::tcgetpgrp(master.as_ref()?.as_raw_fd()) };
        (pid > 1).then_some(pid)
    }
    pub fn owns_process(&self, _pid: i32) -> bool {
        true
    }
    pub fn write(&self, bytes: &[u8]) -> io::Result<()> {
        let master = self.master.read().unwrap();
        let master = master.as_ref().ok_or_else(|| invalid("PTY has closed"))?;
        write_pty(master.as_raw_fd(), bytes)
    }
    pub fn read(&self, bytes: &mut [u8]) -> io::Result<usize> {
        let master = self.master.read().unwrap();
        let Some(master) = master.as_ref() else {
            return Ok(0);
        };
        read_pty(master.as_raw_fd(), bytes, |_| {})
    }
    pub fn close(&self) {
        self.master.write().unwrap().take();
    }
    pub fn resize(&self, columns: u16, rows: u16) -> io::Result<()> {
        let master = self.master.read().unwrap();
        let master = master.as_ref().ok_or_else(|| invalid("PTY has closed"))?;
        let size = libc::winsize {
            ws_col: columns,
            ws_row: rows,
            ws_xpixel: 0,
            ws_ypixel: 0,
        };
        if unsafe { libc::ioctl(master.as_raw_fd(), libc::TIOCSWINSZ as _, &size) } == 0 {
            Ok(())
        } else {
            Err(io::Error::last_os_error())
        }
    }
    pub fn terminate(&self, force: bool) {
        signal_session(self.pid, if force { libc::SIGKILL } else { libc::SIGHUP });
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

fn read_pty(fd: RawFd, bytes: &mut [u8], mut on_poll: impl FnMut(i32)) -> io::Result<usize> {
    loop {
        let mut descriptor = libc::pollfd {
            fd,
            events: libc::POLLIN,
            revents: 0,
        };
        // Block until the PTY master is readable, hung up, or errored so idle sessions do not
        // wake on a timer. Pty::close runs only after output_drained is set, and terminate
        // signals the session so slave closure wakes poll immediately.
        let timeout_ms = -1;
        on_poll(timeout_ms);
        if unsafe { libc::poll(&mut descriptor, 1, timeout_ms) } < 0 {
            let error = io::Error::last_os_error();
            if error.kind() == io::ErrorKind::Interrupted {
                continue;
            }
            return Err(error);
        }
        if descriptor.revents == 0 {
            continue;
        }
        let count = unsafe { libc::read(descriptor.fd, bytes.as_mut_ptr().cast(), bytes.len()) };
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

fn signal_session(root: i32, signal: i32) {
    let pids = session_processes(root);
    let mut groups = std::collections::HashSet::new();
    for pid in &pids {
        let group = unsafe { libc::getpgid(*pid) };
        if group > 1 && group != unsafe { libc::getpgrp() } {
            groups.insert(group);
        }
    }
    for group in groups {
        unsafe {
            libc::kill(-group, signal);
        }
    }
    for pid in pids {
        if unsafe { libc::getsid(pid) } == root {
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
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{mpsc, Mutex};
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
                let fd = master.as_ref().unwrap().as_raw_fd();
                read_pty(fd, &mut buffer, |timeout_ms| {
                    reader_calls.fetch_add(1, Ordering::AcqRel);
                    reader_timeouts.lock().unwrap().push(timeout_ms);
                })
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
                let fd = master.as_ref().unwrap().as_raw_fd();
                read_pty(fd, &mut buffer, |_| {
                    reader_calls.fetch_add(1, Ordering::AcqRel);
                })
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
}
