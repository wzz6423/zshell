#!/usr/bin/env python3
"""Compare local Zshell Release builds using a private home and a real terminal."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shlex
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid


ROWS = 8000
COMMANDS = 12


def drive_terminal(path):
    # Like an interactive shell, own the foreground group even under a login wrapper.
    if os.getpgrp() != os.getpid():
        previous = signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        os.setpgid(0, 0)
        os.tcsetpgrp(1, os.getpid())
        signal.signal(signal.SIGTTOU, previous)
    # The app publishes command.finished after its synchronous history refresh.
    with socket.socket(socket.AF_UNIX) as control:
        control.connect(path)
        events = subprocess.Popen([os.environ["ZSHELL_EXECUTABLE"], "+events", "--event", "command.finished"],
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE)
        try:
            if json.loads(events.stdout.readline())["event"] != "stream.ready":
                raise RuntimeError("event stream unavailable")
            # Let AppKit finish sizing the terminal before comparing grids.
            time.sleep(2)
            size = os.get_terminal_size()
            control.sendall(f"{os.environ['ZSHELL_TERM']} {size.columns}x{size.lines}\n".encode())
            for index in range(COMMANDS + 1):
                if control.recv(1) != b"+":
                    return
                print(f"\033]133;A\a$ \033]133;B\abuild {index}\n\033]133;C\a", end="")
                if index == 0:
                    for row in range(ROWS):
                        print(f"\033[32mstep {row:05}\033[0m  compiling src/module_{row:05}.swift  中文 é")
                print(f"completed-{index:03}\n\033]133;D;0\a", end="", flush=True)
                event = json.loads(events.stdout.readline())
                if (event["event"] != "command.finished" or event["data"]["exit_code"] != 0
                        or event["data"]["completion_sequence"] != index + 1):
                    raise RuntimeError("missing or unexpected completion")
                if os.get_terminal_size() != size:
                    raise RuntimeError("terminal resized during measurement")
                control.sendall(b"+")
            control.recv(1)
        finally:
            events.terminate()
            events.wait(timeout=5)


def prepare_app(source, home, backend):
    app = home / "zshell.app"
    info = plistlib.loads((source / "Contents/Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != "sh.zshell" or info["CFBundleExecutable"] != "zshell":
        raise ValueError("expected a local Release build of zshell.app")
    subprocess.run(["/bin/cp", "-R", str(source), str(app)], check=True)
    domain = "sh.zshell.performance." + uuid.uuid4().hex
    info.update(CFBundleIdentifier=domain, SUEnableAutomaticChecks=False, SUAutomaticallyUpdate=False)
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    subprocess.run(["codesign", "--force", "--sign", "-", str(app)], check=True, capture_output=True)
    config = home / ".config/zshell/config.toml"
    config.parent.mkdir(parents=True)
    arguments = shlex.join(["-I", "-B", str(Path(__file__).resolve()), "--fixture", str(home / "control")])
    config.write_text(f'ai.enabled = false\nquick-terminal.enabled = false\nterminal.backend = "{backend}"\n'
                      'terminal.restore-history = true\nterminal.preserve-sessions = false\n'
                      f'terminal.startup-program = {json.dumps(sys.executable)}\n'
                      f'terminal.startup-arguments = {json.dumps(arguments, ensure_ascii=False)}\n')
    env = dict(HOME=str(home), CFFIXED_USER_HOME=str(home), ZDOTDIR=str(home), TMPDIR=tempfile.gettempdir() + "/",
               PATH="/usr/bin:/bin:/usr/sbin:/sbin", LANG="en_US.UTF-8", SHELL="/bin/zsh",
               ZSHELL_PTY_MUX_DIRECTORY=str(home / "mux"), ZSHELL_SSH_AGENT_RESOLVED="1")
    return app / "Contents/MacOS/zshell", domain, env


def saved_history(path):
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if path.exists():
            history, = json.loads(path.read_text()).values()
            if f"completed-{COMMANDS:03}" in history:
                if (len(history.split("\r\n")) != 500 or f"module_{ROWS - 1:05}.swift" not in history
                        or any(f"completed-{n:03}" not in history for n in range(COMMANDS + 1))):
                    raise RuntimeError("incomplete saved history")
                return history.encode()
        time.sleep(0.025)
    raise TimeoutError("the final command was not saved")


def is_frontmost(pid):
    value = subprocess.check_output([
        "osascript", "-l", "JavaScript", "-e",
        f'ObjC.import("AppKit"); $.NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier === {pid}',
    ], text=True, timeout=10).strip()
    if value not in ("true", "false"):
        raise RuntimeError("could not determine whether the app is frontmost")
    return value == "true"


def quit_app(process):
    if process.poll() is not None:
        raise RuntimeError("unexpected app exit")
    subprocess.run(["osascript", "-l", "JavaScript", "-e",
                    f'ObjC.import("AppKit"); $.NSRunningApplication.runningApplicationWithProcessIdentifier({process.pid}).terminate'],
                   timeout=10, check=True, stdout=subprocess.DEVNULL)
    if process.wait(timeout=15) != 0:
        raise RuntimeError("unexpected app exit")


def measure(source, backend, idle):
    sys.dont_write_bytecode = True
    from monitor_performance import Monitor

    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="zs-perf-") as directory, socket.socket(socket.AF_UNIX) as server:
        home = Path(directory)
        executable, domain, env = prepare_app(source, home, backend)
        server.bind(str(home / "control"))
        server.settimeout(30)
        server.listen(1)
        process = subprocess.Popen([str(executable)], cwd=home, env=env, start_new_session=True,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            client, _ = server.accept()
            with client:
                client.settimeout(30)
                with client.makefile("rb") as handshake:
                    actual, grid = handshake.readline(64).decode().split()
                if actual != backend.removeprefix("lib"):
                    raise RuntimeError("unexpected terminal backend")
                frontmost = is_frontmost(process.pid)
                monitor = Monitor(process.pid)
                time.sleep(idle)
                idle_end = monitor.read()
                if is_frontmost(process.pid) != frontmost:
                    raise RuntimeError("app focus changed during idle sampling")
                before = monitor.read()
                for index in range(COMMANDS + 1):
                    client.sendall(b"+")
                    if client.recv(1) != b"+":
                        raise RuntimeError(f"no command completion at step {index}")
                    if index == 0:
                        filled = monitor.read()
                acknowledged = monitor.read()
                # Wait beyond the 500 ms autosave debounce. Quit captures the live
                # screen again, so verify the cached command snapshot before quitting.
                path = home / "Library/Application Support/zshell/terminal-history.json"
                time.sleep(0.75)
                history = saved_history(path)
                end = monitor.read()
                if is_frontmost(process.pid) != frontmost:
                    raise RuntimeError("app focus changed during the workload")
                quit_app(process)
            if saved_history(path) != history:
                raise RuntimeError("autosave and quit captured different histories")
            return {"grid": grid, "frontmost": frontmost,
                    "idle": monitor.measure(monitor.start, idle_end), "fill": monitor.measure(before, filled),
                    "commands": monitor.measure(filled, acknowledged), "ack_seconds": acknowledged[0] - filled[0],
                    "drain": monitor.measure(acknowledged, end),
                    "workload": monitor.measure(before, end), "history_sha256": hashlib.sha256(history).hexdigest()}
        finally:
            if process.poll() is None:
                try:
                    quit_app(process)
                except (OSError, RuntimeError, subprocess.SubprocessError):
                    process.kill()
                    process.wait()
            subprocess.run(["defaults", "delete", domain], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", action="append", nargs=2, required=True, metavar=("LABEL", "PATH"))
    parser.add_argument("--backend", choices=("libghostty", "alacritty"))
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--idle", type=int, default=10, help="seconds of idle sampling")
    args = parser.parse_args()
    if args.rounds < 1 or args.idle < 1:
        parser.error("rounds and idle must be positive")
    if len({label for label, _ in args.app}) != len(args.app):
        parser.error("app labels must be unique")
    reference = {}
    for index in range(args.rounds):
        apps = args.app if index % 2 == 0 else reversed(args.app)
        for label, path in apps:
            for backend in ([args.backend] if args.backend else ["libghostty", "alacritty"]):
                result = measure(Path(path).resolve(), backend, args.idle)
                for key in ("grid", "frontmost", "history_sha256"):
                    if reference.setdefault((backend, key), result[key]) != result[key]:
                        raise RuntimeError(f"{backend} {key} changed across runs")
                print(json.dumps(dict(label=label, round=index + 1, backend=backend,
                                      rows=ROWS, commands_count=COMMANDS, **result)), flush=True)


if __name__ == "__main__":
    if sys.argv[1:2] == ["--fixture"]:
        drive_terminal(sys.argv[2])
    else:
        main()
