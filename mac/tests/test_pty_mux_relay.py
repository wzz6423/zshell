"""Measure a private PTY relay at idle and check resize, I/O and shutdown."""

import argparse
import json
import os
from pathlib import Path
import platform
import re
import select
import signal
import socket
import subprocess
import sys
import tempfile
import termios
import threading
import time
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from monitor_performance import Monitor


def expect(fd, marker):
    deadline = time.monotonic() + 5
    data = bytearray()
    while marker not in data:
        if not select.select([fd], [], [], max(0, deadline - time.monotonic()))[0]:
            raise TimeoutError(f"missing PTY output {marker!r}")
        chunk = os.read(fd, 16384)
        if not chunk:
            raise RuntimeError("relay disconnected early")
        data.extend(chunk)


def reply_for(peer, method, session, size):
    peer.settimeout(4)
    with peer.makefile("rb") as stream:
        length = int.from_bytes(stream.read(4), "big")
        request = json.loads(stream.read(length))
    params = request["params"]
    if request["method"] != method or params["id"] != session or (params["rows"], params["columns"]) != size:
        raise AssertionError(f"expected {method} for {session} at {size}, got {request}")
    reply = json.dumps({"version": request["version"], "id": request["id"], "ok": True, "result": {}}).encode()
    return len(reply).to_bytes(4, "big") + reply


def run(app, home, idle):
    executable = str(app.resolve() / "Contents/MacOS/zshell")
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), PATH="/usr/bin:/bin",
               ZSHELL_PTY_MUX_DIRECTORY=str(home / "mux"))

    def mux(*args):
        return json.loads(subprocess.check_output([executable, "+pty-mux", *args], env=env, cwd=home, timeout=10))

    master, slave = os.openpty()
    relay = None
    try:
        termios.tcsetwinsize(slave, (24, 90))
        session = mux("create", "--", "/bin/sh", "-c", 'while read -r line; do printf "reply-%s\\n" "$line"; done')["id"]
        relay = subprocess.Popen([executable, "--pty-mux-relay", session], stdin=slave, stdout=slave, env=env, cwd=home)
        expect(master, b"\x1b[")
        os.write(master, b"before\r")
        expect(master, b"reply-before")
        time.sleep(0.5)
        monitor = Monitor(relay.pid)
        time.sleep(idle)
        result = monitor.measure(monitor.start, monitor.read())
        # Simulate the window manager without requiring a controlling terminal.
        for rows, columns in [(35, 101), (27, 91), (52, 133)]:
            termios.tcsetwinsize(slave, (rows, columns))
            relay.send_signal(signal.SIGWINCH)
        deadline = time.monotonic() + 4
        while True:
            info = mux("get", session)
            if (info["rows"], info["columns"]) == (52, 133):
                break
            if time.monotonic() > deadline:
                raise TimeoutError("idle relay did not propagate final size")
            time.sleep(0.05)
        os.write(master, b"after\r")
        expect(master, b"reply-after")
        mux("terminate", session)
        if relay.wait(timeout=5):
            raise RuntimeError("relay failed to exit cleanly")

        # Hold the attach reply until Quick Terminal's initial 1×1 layout has changed.
        # The child claims the controlling PTY so the resize itself delivers SIGWINCH.
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(home / "control.sock"))
            listener.listen()
            listener.settimeout(4)
            termios.tcsetwinsize(slave, (1, 1))
            relay = subprocess.Popen([executable, "--pty-mux-child", executable, "--pty-mux-relay", session],
                                     stdin=slave, stdout=slave, cwd=home, start_new_session=True,
                                     env=dict(env, ZSHELL_PTY_MUX_DIRECTORY=str(home)))
            with listener.accept()[0] as attachment:
                reply = reply_for(attachment, "attach", session, (1, 1))
                termios.tcsetwinsize(slave, (34, 116))
                attachment.sendall(reply)
                if not select.select([listener], [], [], 4)[0]:
                    raise TimeoutError("relay lost the window resize during attach")
                with listener.accept()[0] as resize:
                    resize.sendall(reply_for(resize, "resize", session, (34, 116)))
            if relay.wait(timeout=5):
                raise RuntimeError("relay failed to exit after resizing during attach")
        return result
    finally:
        os.close(master)
        os.close(slave)
        if relay and relay.poll() is None:
            relay.kill()
            relay.wait()
        if (home / "mux/control.sock").exists():
            # A failed create response may still have started a shell in our private mux.
            for item in mux("list"):
                if item["running"]:
                    mux("terminate", item["id"])
            deadline = time.monotonic() + 5
            while any(item["running"] for item in mux("list")):
                if time.monotonic() >= deadline:
                    raise TimeoutError("fixture PTYs still running")
                time.sleep(0.05)
            mux("shutdown")


def check_blocked_stdout_hup(app, home):
    """Ensure POLLHUP on a paused socket with a full >1 MiB backlog does not spin."""
    executable = str(app.resolve() / "Contents/MacOS/zshell")
    relay_home = home / "blocked-stdout"
    relay_home.mkdir()
    env = dict(HOME=str(relay_home), CFFIXED_USER_HOME=str(relay_home), PATH="/usr/bin:/bin",
               ZSHELL_PTY_MUX_DIRECTORY=str(relay_home))
    session = str(uuid.uuid4()).upper()
    line_count = 20_000
    payload = b"".join(f"line-{index:06d}-0123456789abcdef0123456789abcdef0123456789abcdef\n".encode()
                       for index in range(line_count))
    assert len(payload) > 1024 * 1024 + 131_072
    master, slave = os.openpty()
    out_r, out_w = os.pipe()
    relay = None
    sender_error = []
    sent_done = threading.Event()
    try:
        termios.tcsetwinsize(slave, (24, 90))
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(relay_home / "control.sock"))
            listener.listen()
            listener.settimeout(5)
            relay = subprocess.Popen([executable, "--pty-mux-relay", session],
                                     stdin=slave, stdout=out_w, env=env, cwd=relay_home)
            os.close(out_w)
            out_w = -1
            attachment = listener.accept()[0]
            try:
                attachment.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 512 * 1024)
                attachment.sendall(reply_for(attachment, "attach", session, (24, 90)))
            except Exception:
                attachment.close()
                raise

            def send_and_close():
                try:
                    # On macOS AF_UNIX, poll/select reports unwritable once the peer's
                    # 8 KiB SO_RCVBUF fills even while our 512 KiB SO_SNDBUF accepts sends.
                    attachment.setblocking(False)
                    offset = 0
                    deadline = time.monotonic() + 10
                    while offset < len(payload):
                        if time.monotonic() >= deadline:
                            raise TimeoutError(f"server socket send stalled at {offset}/{len(payload)} bytes")
                        try:
                            offset += attachment.send(memoryview(payload)[offset:offset + 65_536])
                        except BlockingIOError:
                            time.sleep(0.005)
                except OSError as error:
                    sender_error.append(error)
                finally:
                    attachment.close()
                    sent_done.set()

            thread = threading.Thread(target=send_and_close, daemon=True)
            thread.start()
            # Give the relay time to fill the pipe and its 1 MiB output backlog before EOF arrives.
            if not sent_done.wait(timeout=12):
                raise TimeoutError("server socket sendall did not complete")
            if sender_error:
                raise RuntimeError(f"server socket send failed: {sender_error[0]}")
            time.sleep(0.25)
            if relay.poll() is not None:
                raise RuntimeError(f"relay exited before stdout was unblocked: {relay.returncode}")
            monitor = Monitor(relay.pid)
            time.sleep(1.0)
            blocked = monitor.measure(monitor.start, monitor.read())
            if blocked["cpu_percent"] >= 15.0 or blocked["unix_syscalls"] >= 50:
                raise AssertionError(f"relay busy-spun on POLLHUP while stdout was blocked: {blocked}")

            received = bytearray()
            deadline = time.monotonic() + 10
            while True:
                remaining = max(0, deadline - time.monotonic())
                if not select.select([out_r], [], [], remaining)[0]:
                    raise TimeoutError(f"timed out draining stdout after {len(received)}/{len(payload)} bytes")
                chunk = os.read(out_r, 65_536)
                if not chunk:
                    break
                received.extend(chunk)
            exit_code = relay.wait(timeout=5)
            if exit_code != 0:
                raise RuntimeError(f"relay exited with status {exit_code} after draining stdout")
            if bytes(received) != payload:
                mismatch = next((i for i, (a, b) in enumerate(zip(received, payload)) if a != b),
                                min(len(received), len(payload)))
                raise AssertionError(
                    f"stdout payload mismatch: got {len(received)} bytes, expected {len(payload)}, "
                    f"first diff at offset {mismatch}"
                )
            return blocked
    finally:
        if out_w >= 0:
            os.close(out_w)
        os.close(out_r)
        os.close(master)
        os.close(slave)
        if relay and relay.poll() is None:
            relay.kill()
            relay.wait()


def check_idle_stdout_hup(app, home):
    """Ensure an idle relay exits promptly when stdout hangs up while stdin stays open."""
    executable = str(app.resolve() / "Contents/MacOS/zshell")
    relay_home = home / "idle-stdout-hup"
    relay_home.mkdir()
    env = dict(HOME=str(relay_home), CFFIXED_USER_HOME=str(relay_home), PATH="/usr/bin:/bin",
               ZSHELL_PTY_MUX_DIRECTORY=str(relay_home))
    session = str(uuid.uuid4()).upper()
    master, slave = os.openpty()
    out_r, out_w = os.pipe()
    relay = None
    attachment = None
    try:
        termios.tcsetwinsize(slave, (24, 90))
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(relay_home / "control.sock"))
            listener.listen()
            listener.settimeout(5)
            relay = subprocess.Popen([executable, "--pty-mux-relay", session],
                                     stdin=slave, stdout=out_w, env=env, cwd=relay_home)
            os.close(out_w)
            out_w = -1
            attachment = listener.accept()[0]
            attachment.sendall(reply_for(attachment, "attach", session, (24, 90)))
            # Let the relay settle into poll() with an empty output buffer and open stdin/socket.
            time.sleep(0.25)
            if relay.poll() is not None:
                raise RuntimeError(f"relay exited before stdout hangup: {relay.returncode}")
            os.close(out_r)
            out_r = -1
            start = time.monotonic()
            exit_code = relay.wait(timeout=3)
            elapsed = time.monotonic() - start
            if exit_code != 0:
                raise RuntimeError(f"relay exited with status {exit_code} after idle stdout hangup")
            return {"exit_code": exit_code, "elapsed_seconds": round(elapsed, 4)}
    finally:
        if attachment is not None:
            attachment.close()
        if out_w >= 0:
            os.close(out_w)
        if out_r >= 0:
            os.close(out_r)
        os.close(master)
        os.close(slave)
        if relay and relay.poll() is None:
            relay.kill()
            relay.wait()


def check_posix_poll_fd_mask(home):
    """Verify PTYMuxRelay passes fd=-1 whenever socket, stdin, or stdout events are 0.

    Some Darwin kernels omit POLLHUP when events == 0, unlike strict POSIX
    poll(2). Interposing poll(2) on a standalone production PTYMuxRelay binary
    proves idle descriptors are ignored via fd=-1 across the idle, >1 MiB
    blocked stdout backlog, and EOF drain paths (kqueue monitors idle stdout).
    """
    root = Path(__file__).resolve().parents[2]
    probe_dir = home / "poll-fd-probe"
    probe_dir.mkdir()
    protocol = (root / "mac/zshell/ZshellAutomationProtocol.swift").read_text()
    identity = (root / "mac/zshell/AgentStatusReporting.swift").read_text()
    support = probe_dir / "Support.swift"
    support.write_text(protocol[:protocol.index("nonisolated struct ZshellAutomationRequest")]
                       + identity[identity.index("struct ZshellAgentProcessIdentity"):identity.index("struct ZshellAgentReport")]
                       + """
enum CLIError: Error { case message(String) }
struct ZshellTheme { var foreground: UInt32 = 0; var background: UInt32 = 0; var cursor: UInt32 = 0 }
final class PTYMuxSession {
    var startedAt = Date()
    var isRunning: Bool { false }
    func snapshot(tailBytes: Int) -> ZshellJSONValue { .object([:]) }
    func attach(_ client: PTYMuxAttachment, reply: () throws -> Void) throws {}
    func observe(_ client: PTYMuxAttachment, reply: () throws -> Void) throws {}
    func detach(_ client: PTYMuxAttachment) {}
    func write(_ bytes: Data, from client: PTYMuxAttachment) {}
    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) {}
    func setTheme(_ theme: ZshellTheme) {}
    func terminate() {}
}
final class PTYMuxAttachment {
    init(descriptor: Int32) {}
    func finish() {}
}
final class PTYMuxSessionStore {
    func create(
        id: String = UUID().uuidString, workingDirectory: String, command: [String],
        environment: [String: String] = [:], launchDirectoryURL: URL? = nil,
        executable: String = CommandLine.arguments[0], columns: UInt16 = 80, rows: UInt16 = 24,
        theme: ZshellTheme
    ) throws -> PTYMuxSession { throw PTYMuxError.message("stub") }
    func list() -> [PTYMuxSession] { [] }
    func session(id: String) -> PTYMuxSession? { nil }
    func terminateAll() {}
}
@main struct RelayProbeMain {
    static func main() { PTYMuxRelay.run() }
}
""")
    binary = probe_dir / "relay-probe"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-target", f"{platform.machine()}-apple-macos15.6",
        "-module-cache-path", str(probe_dir / "ModuleCache"),
        "-default-isolation", "MainActor",
        "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
        "-warnings-as-errors",
        str(support),
        str(root / "mac/zshell/PTYMux.swift"),
        str(root / "mac/zshell/PTYMuxCursorRestore.swift"),
        str(root / "mac/zshell/PTYMuxRelay.swift"),
        "-o", str(binary),
    ], cwd=root, check=True, timeout=60)

    interpose_c = probe_dir / "poll_interpose.c"
    interpose_c.write_text(r'''
#include <poll.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static size_t poll_calls = 0;
static size_t socket_idle_violations = 0;
static size_t stdin_idle_violations = 0;
static size_t stdout_idle_violations = 0;
static size_t socket_ignored_calls = 0;
static size_t stdin_ignored_calls = 0;
static size_t stdout_ignored_calls = 0;

static int fixture_poll(struct pollfd *fds, nfds_t nfds, int timeout) {
    if (fds && nfds == 4) {
        pthread_mutex_lock(&lock);
        poll_calls++;
        if (fds[0].events == 0) {
            if (fds[0].fd >= 0) socket_idle_violations++;
            else socket_ignored_calls++;
        }
        if (fds[1].events == 0) {
            if (fds[1].fd >= 0) stdin_idle_violations++;
            else stdin_ignored_calls++;
        }
        if (fds[2].events == 0) {
            if (fds[2].fd >= 0) stdout_idle_violations++;
            else stdout_ignored_calls++;
        }
        pthread_mutex_unlock(&lock);
    }
    return poll(fds, nfds, timeout);
}

__attribute__((used)) static const struct {
    const void *replacement;
    const void *original;
} replacements[] __attribute__((section("__DATA,__interpose"))) = {
    {(const void *)&fixture_poll, (const void *)&poll},
};

__attribute__((destructor)) static void report_poll_stats(void) {
    fprintf(stderr,
            "relay-poll-stats calls=%zu socket_violations=%zu stdin_violations=%zu stdout_violations=%zu "
            "socket_ignored=%zu stdin_ignored=%zu stdout_ignored=%zu\n",
            poll_calls, socket_idle_violations, stdin_idle_violations, stdout_idle_violations,
            socket_ignored_calls, stdin_ignored_calls, stdout_ignored_calls);
}
''')
    interposer = probe_dir / "poll_interpose.dylib"
    subprocess.run([
        "xcrun", "clang", "-dynamiclib", "-Wall", "-Werror",
        str(interpose_c), "-o", str(interposer),
    ], check=True, timeout=30)

    relay_home = probe_dir / "home"
    relay_home.mkdir()
    env = {key: value for key, value in os.environ.items()
           if not key.startswith("ZSHELL_") and key != "DYLD_INSERT_LIBRARIES"}
    env.update(HOME=str(relay_home), CFFIXED_USER_HOME=str(relay_home), PATH="/usr/bin:/bin",
               ZSHELL_PTY_MUX_DIRECTORY=str(relay_home), DYLD_INSERT_LIBRARIES=str(interposer))
    session = str(uuid.uuid4()).upper()
    line_count = 20_000
    payload = b"".join(f"line-{index:06d}-0123456789abcdef0123456789abcdef0123456789abcdef\n".encode()
                       for index in range(line_count))
    master, slave = os.openpty()
    out_r, out_w = os.pipe()
    relay = None
    sender_error = []
    sent_done = threading.Event()
    try:
        termios.tcsetwinsize(slave, (24, 90))
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(str(relay_home / "control.sock"))
            listener.listen()
            listener.settimeout(5)
            relay = subprocess.Popen([str(binary), "--pty-mux-relay", session],
                                     stdin=slave, stdout=out_w, stderr=subprocess.PIPE,
                                     env=env, cwd=relay_home)
            os.close(out_w)
            out_w = -1
            attachment = listener.accept()[0]
            try:
                attachment.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 512 * 1024)
                attachment.sendall(reply_for(attachment, "attach", session, (24, 90)))
            except Exception:
                attachment.close()
                raise

            def send_and_close():
                try:
                    attachment.setblocking(False)
                    offset = 0
                    deadline = time.monotonic() + 10
                    while offset < len(payload):
                        if time.monotonic() >= deadline:
                            raise TimeoutError(f"probe server send stalled at {offset}/{len(payload)} bytes")
                        try:
                            offset += attachment.send(memoryview(payload)[offset:offset + 65_536])
                        except BlockingIOError:
                            time.sleep(0.005)
                except OSError as error:
                    sender_error.append(error)
                finally:
                    attachment.close()
                    sent_done.set()

            # Pause briefly so poll() is observed while output is still empty.
            time.sleep(0.05)
            threading.Thread(target=send_and_close, daemon=True).start()
            if not sent_done.wait(timeout=12):
                raise TimeoutError("probe server sendall did not complete")
            if sender_error:
                stderr_output = ""
                if relay.poll() is not None:
                    stderr_output = relay.stderr.read().decode(errors="replace")
                raise RuntimeError(f"probe server send failed (rc={relay.poll()}): {sender_error[0]} {stderr_output}")
            time.sleep(0.25)
            received = bytearray()
            deadline = time.monotonic() + 10
            while True:
                remaining = max(0, deadline - time.monotonic())
                if not select.select([out_r], [], [], remaining)[0]:
                    raise TimeoutError(f"probe timed out after {len(received)}/{len(payload)} bytes")
                chunk = os.read(out_r, 65_536)
                if not chunk:
                    break
                received.extend(chunk)
            stderr_output = relay.stderr.read().decode(errors="replace")
            exit_code = relay.wait(timeout=5)
            if exit_code != 0:
                raise RuntimeError(f"relay probe exited {exit_code}: {stderr_output}")
            if bytes(received) != payload:
                raise AssertionError(f"relay probe payload mismatch: {len(received)} != {len(payload)}")
            matches = re.findall(
                r"relay-poll-stats calls=(\d+) socket_violations=(\d+) stdin_violations=(\d+) "
                r"stdout_violations=(\d+) socket_ignored=(\d+) stdin_ignored=(\d+) stdout_ignored=(\d+)",
                stderr_output,
            )
            if not matches:
                raise AssertionError(f"missing relay-poll-stats: {stderr_output}")
            (calls, socket_violations, stdin_violations, stdout_violations,
             socket_ignored, stdin_ignored, stdout_ignored) = map(int, matches[-1])
            if socket_violations != 0 or stdin_violations != 0 or stdout_violations != 0:
                raise AssertionError(f"poll() received fd>=0 with events==0: {matches[-1]}")
            if calls == 0 or socket_ignored == 0 or stdin_ignored == 0 or stdout_ignored == 0:
                raise AssertionError(f"probe did not reach idle socket/stdin/stdout poll states: {matches[-1]}")
            return {
                "calls": calls,
                "socket_ignored": socket_ignored,
                "stdin_ignored": stdin_ignored,
                "stdout_ignored": stdout_ignored,
            }
    finally:
        if out_w >= 0:
            os.close(out_w)
        os.close(out_r)
        os.close(master)
        os.close(slave)
        if relay and relay.poll() is None:
            relay.kill()
            relay.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--built-app", type=Path, required=True)
    parser.add_argument("--idle", type=int, default=5)
    parser.add_argument("--check-idle", action="store_true")
    args = parser.parse_args()
    if args.idle < 1:
        parser.error("idle must be positive")
    with tempfile.TemporaryDirectory(prefix="zs-relay-", dir="/private/tmp") as directory:
        metrics = run(args.built_app, Path(directory), args.idle)
        metrics["blocked_hup"] = check_blocked_stdout_hup(args.built_app, Path(directory))
        metrics["idle_stdout_hup"] = check_idle_stdout_hup(args.built_app, Path(directory))
        metrics["poll_fd_mask"] = check_posix_poll_fd_mask(Path(directory))
        print(json.dumps(metrics))
        if args.check_idle and metrics["unix_syscalls"] >= args.idle * 5:
            raise SystemExit("idle relay still makes repeated system calls")
