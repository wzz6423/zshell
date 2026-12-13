"""Measure a private PTY relay at idle and check resize, I/O and shutdown."""

import argparse
import json
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import tempfile
import termios
import time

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
        print(json.dumps(metrics))
        if args.check_idle and metrics["unix_syscalls"] >= args.idle * 5:
            raise SystemExit("idle relay still makes repeated system calls")
