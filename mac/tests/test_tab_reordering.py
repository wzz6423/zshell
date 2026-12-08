"""Exercise tab order and native command dispatch against the built Debug module."""

import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import signal
import subprocess
import tempfile
import time
import uuid


ROOT = Path(__file__).resolve().parents[2]


def terminate_fixture_process(pid):
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        result = subprocess.run(["ps", "-p", str(pid), "-o", "stat="], capture_output=True, text=True, check=False)
        if not result.stdout.strip() or result.stdout.strip().startswith("Z"):
            return
        time.sleep(0.05)
    raise RuntimeError(f"Fixture process {pid} did not exit within five seconds of SIGTERM")


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--derived-data", type=Path, required=True)
parser.add_argument("--gui", action="store_true", help="Requires the exclusive GUI lease; use native foreground routing")
parser.add_argument("--gui-cua", action="store_true", help="Requires the GUI lease and cua-driver; deliver a real Return key")
options = parser.parse_args()
if options.gui_cua:
    options.gui = True
build = options.derived_data.resolve() / "Build"
products = build / "Products/Debug"
bundle = products / "zshell Debug.app"
library = bundle / "Contents/MacOS/zshell.debug.dylib"
if not library.is_file():
    parser.error(f"Build Debug first: {library}")

with tempfile.TemporaryDirectory(prefix="zshell-tab-reorder-", dir="/tmp") as directory:
    temporary = Path(directory)
    contents = temporary / "TabReorderingTests.app/Contents"
    binary = contents / "MacOS/TabReorderingTests"
    binary.parent.mkdir(parents=True)
    (contents / "Resources").symlink_to(bundle / "Contents/Resources", target_is_directory=True)
    domain = "sh.zshell.tab-reorder-test." + uuid.uuid4().hex
    info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    info.update(CFBundleIdentifier=domain, CFBundleExecutable=binary.name,
                LSUIElement=True, SUEnableAutomaticChecks=False)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    arguments = ["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
                 "-target", f"{platform.machine()}-apple-macos15.6",
                 "-module-cache-path", str(temporary / "modules"), "-I", str(products),
                 "-I", str(products / "include"), "-F", str(products)]
    for modulemap in (build / "Intermediates.noindex/GeneratedModuleMaps").glob("*.modulemap"):
        arguments += ["-Xcc", f"-fmodule-map-file={modulemap}"]
    for include in ("STTextView/Sources/STObjCLandShim/include", "swift-cmark/src/include",
                    "swift-cmark/extensions/include", "swift-markdown/Sources/CAtomic/include"):
        path = ROOT / "mac/Vendor" / include
        arguments += ["-I", str(path), "-Xcc", f"-fmodule-map-file={path / 'module.modulemap'}"]
    arguments += ["-I", str(ROOT / "mac/Vendor/alacritty-bridge/include"),
                  "-I", str(ROOT / "mac/Vendor/tree-sitter/lib/include"), str(library),
                  "-Xlinker", "-rpath", "-Xlinker", str(products),
                  "-Xlinker", "-rpath", "-Xlinker", str(library.parent),
                  str(ROOT / "mac/tests/TabReorderingTests.swift"),
                  str(ROOT / "mac/tests/QuickTerminalOffscreen.swift"), "-o", str(binary)]
    subprocess.run(arguments, cwd=ROOT, check=True)
    try:
        for backend in ("libghostty", "alacritty"):
            subprocess.run(["defaults", "delete", domain], stdout=subprocess.DEVNULL,
                           stderr=subprocess.DEVNULL, check=False)
            home = temporary / backend
            home.mkdir()
            (home / "tmp").mkdir()
            (home / "fixture.txt").write_text("Tab reorder fixture\n")
            config = home / ".config/zshell-dev/config.toml"
            config.parent.mkdir(parents=True)
            config.write_text(f'ai.enabled = false\nterminal.backend = "{backend}"\n'
                              'terminal.preserve-sessions = false\nterminal.restore-history = false\n'
                              'terminal.startup-program = "/bin/cat"\nquick-terminal.enabled = false\n')
            environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
            environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), ZDOTDIR=str(home),
                               XDG_CONFIG_HOME=str(home / ".config"), TMPDIR=str(home / "tmp"),
                               ZSHELL_PTY_MUX_DIRECTORY=str(home / "mux"), ZSHELL_SSH_AGENT_RESOLVED="1")
            command = [str(binary), backend, str(home)]
            output = home / "stdout.log"
            errors = home / "stderr.log"
            if options.gui:
                environment["ZSHELL_TAB_REORDER_GUI"] = "1"
                environment["ZSHELL_TAB_REORDER_CUA"] = "1" if options.gui_cua else "0"
                command = ["/usr/bin/open", "-n", "-W", "--stdout", str(output), "--stderr", str(errors)]
                for key in ("HOME", "CFFIXED_USER_HOME", "ZDOTDIR", "XDG_CONFIG_HOME", "TMPDIR",
                            "ZSHELL_PTY_MUX_DIRECTORY", "ZSHELL_SSH_AGENT_RESOLVED", "ZSHELL_TAB_REORDER_GUI", "ZSHELL_TAB_REORDER_CUA"):
                    command += ["--env", f"{key}={environment[key]}"]
                command += ["--env", "ZSHELL_CLI_STATE=", "--env", "ZSHELL_CLI_TOKEN=",
                            str(contents.parent), "--args", backend, str(home)]
            process = subprocess.Popen(command, cwd=home,
                                       env=environment, start_new_session=True)
            try:
                if options.gui_cua:
                    deadline = time.monotonic() + 60
                    target = None
                    while time.monotonic() < deadline and process.poll() is None:
                        text = output.read_text() if output.exists() else ""
                        if target is None and "GUI activation ready:" in text:
                            pid = int((home / "probe.pid").read_text())
                            target = {"pid": pid, "session": "tab-reorder-gui"}
                            listing = json.loads(subprocess.check_output(
                                ["cua-driver", "call", "list_windows", json.dumps(target)], text=True))
                            windows = [window for window in listing["windows"] if window["layer"] == 0]
                            if len(windows) != 1:
                                raise RuntimeError(f"Expected one fixture window: {windows}")
                            target["window_id"] = windows[0]["window_id"]
                            activation = json.loads(subprocess.check_output(
                                ["cua-driver", "call", "bring_to_front", json.dumps(target)], text=True))
                            print(json.dumps(activation, ensure_ascii=False), flush=True)
                        if target is not None and "GUI Return ready:" in text:
                            snapshot = json.loads(subprocess.check_output([
                                "cua-driver", "call", "get_window_state",
                                json.dumps(dict(target, query="Move Tab Left", include_screenshot=False))], text=True))
                            print(json.dumps(snapshot, ensure_ascii=False), flush=True)
                            result = json.loads(subprocess.check_output([
                                "cua-driver", "call", "run_steps", json.dumps(dict(
                                    target, delivery_mode="foreground", steps=[{"press_key": {"key": "return"}}], observe={}))], text=True))
                            print(json.dumps(result, ensure_ascii=False), flush=True)
                            if not result.get("ok"):
                                raise RuntimeError("Cua Return delivery failed")
                            break
                        time.sleep(0.05)
                result = process.wait(timeout=90)
                if options.gui:
                    text = output.read_text() if output.exists() else ""
                    diagnostic = errors.read_text() if errors.exists() else ""
                    print(text, end="", flush=True)
                    print(diagnostic, end="", flush=True)
                    if f"PASS {backend}:" not in text:
                        raise RuntimeError(f"GUI probe failed for {backend}: {diagnostic}")
                if result:
                    raise subprocess.CalledProcessError(result, process.args)
            finally:
                try:
                    os.killpg(process.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                process.wait()
                pid_file = home / "probe.pid"
                if pid_file.exists():
                    pid = int(pid_file.read_text())
                    running = subprocess.run(["ps", "-p", str(pid), "-o", "comm="], capture_output=True, text=True)
                    if running.stdout.strip() in (str(binary), str(binary.resolve())):
                        terminate_fixture_process(pid)
                command_lines = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True,
                                               text=True, check=True).stdout.splitlines()
                for line in command_lines:
                    fields = line.strip().split(maxsplit=1)
                    if len(fields) == 2 and any(fields[1].startswith(path + " --pty-mux-")
                                                for path in (str(binary), str(binary.resolve()))):
                        terminate_fixture_process(int(fields[0]))
    finally:
        subprocess.run(["defaults", "delete", domain], stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, check=False)
