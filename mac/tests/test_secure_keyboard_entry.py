"""Check secure-input ownership, failures and optional built-app focus surfaces.

Pass --built-app to exercise native key windows, both terminal backends and a
nonactivating panel. That optional probe claims focus; acquire the GUI lease.
"""

import argparse
import os
from pathlib import Path
import plistlib
import signal
import subprocess
import tempfile
import uuid

from test_file_tree_background import built_app_arguments, compiler_arguments
from command_settings_probe import command_settings_sources

ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--built-app", type=Path)
parser.add_argument("--wait-for-activation", action="store_true", help="Allow a native UI controller to activate the probe")
parser.add_argument("--backend", choices=("libghostty", "alacritty"))
parser.add_argument("--menu-failures-only", action="store_true", help="Run native menu failure actions without requesting window focus")
options = parser.parse_args()

with tempfile.TemporaryDirectory(prefix="zshell-secure-input-", dir="/tmp") as directory:
    temporary = Path(directory)
    support = temporary / "Support.swift"
    support.write_text("import AppKit\n@MainActor protocol TerminalBackendSurface: NSView {\n"
                       "    var hasEffectiveTerminalFocus: Bool { get }\n}\n")
    binary = temporary / "secure-input-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-module-cache-path", str(temporary / "modules"),
        *command_settings_sources(temporary),
        str(support), str(ROOT / "mac/zshell/SecureKeyboardEntryController.swift"),
        str(ROOT / "mac/tests/SecureKeyboardEntryTests.swift"), "-o", str(binary),
    ], cwd=ROOT, check=True)
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=30)
    if options.built_app:
        app = options.built_app.resolve()
        contents = temporary / "SecureKeyboardEntryTests.app/Contents"
        executable = contents / "MacOS/secure-keyboard-entry"
        executable.parent.mkdir(parents=True)
        (contents / "Resources").symlink_to(app / "Contents/Resources", target_is_directory=True)
        domain = "sh.zshell.secure-keyboard-entry-test." + uuid.uuid4().hex
        metadata = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        metadata.update(CFBundleIdentifier=domain, CFBundleExecutable=executable.name, LSUIElement=True,
                        CFBundleName="Secure Keyboard Entry Probe", CFBundleDisplayName="Secure Keyboard Entry Probe")
        (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
        subprocess.run(compiler_arguments(temporary) + built_app_arguments(app) + [
            str(ROOT / "mac/tests/SecureKeyboardEntrySurfaceTests.swift"), "-o", str(executable),
        ], cwd=ROOT, check=True)
        try:
            backends = (options.backend,) if options.backend else (("libghostty",) if options.menu_failures_only else ("libghostty", "alacritty"))
            for backend in backends:
                home = temporary / backend
                config = home / ".config/zshell-dev/config.toml"
                config.parent.mkdir(parents=True)
                config.write_text("ai.enabled = false\nquick-terminal.enabled = false\n"
                                  "terminal.preserve-sessions = false\nterminal.restore-history = false\n")
                environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
                environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), ZDOTDIR=str(home),
                                   XDG_CONFIG_HOME=str(home / ".config"), XDG_DATA_HOME=str(home / ".local/share"),
                                   ZSHELL_PTY_MUX_DIRECTORY=str(home / "pty-mux"))
                output = home / "stdout.log"
                errors = home / "stderr.log"
                command = [str(executable), backend]
                if options.wait_for_activation:
                    command += ["--wait-for-activation"]
                if options.menu_failures_only:
                    command += ["--menu-failures-only"]
                print(f"Launching {backend} probe: {contents.parent}; bundle: {domain}; home: {home}", flush=True)
                try:
                    with output.open("w") as stdout, errors.open("w") as stderr:
                        result = subprocess.run(command, cwd=ROOT, env=environment, stdout=stdout, stderr=stderr, timeout=60)
                    text = output.read_text() if output.exists() else ""
                    diagnostic = errors.read_text() if errors.exists() else ""
                    print(text, end="")
                    expected = "AppKit menu failure checks passed" if options.menu_failures_only else "real AppKit/Carbon checks passed"
                    if result.returncode != 0 or expected not in text:
                        raise RuntimeError(diagnostic)
                finally:
                    pid_file = home / "probe.pid"
                    if pid_file.exists():
                        pid = int(pid_file.read_text())
                        running = subprocess.run(["/bin/ps", "-p", str(pid), "-o", "comm="], capture_output=True, text=True)
                        if running.stdout.strip() == str(executable):
                            os.kill(pid, signal.SIGTERM)
        finally:
            subprocess.run(["/usr/bin/defaults", "delete", domain], check=False,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
