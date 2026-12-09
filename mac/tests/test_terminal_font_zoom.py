"""Check font zoom logic, optionally exercise the compiled app's two backends.

Use --derived-data for offscreen PTY/surface checks. Acquire a GUI runtime slot
before adding --gui. All probe binaries and private homes are removed on exit.
"""

import argparse
import os
from pathlib import Path
import platform
import plistlib
import signal
import subprocess
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--derived-data", type=Path)
parser.add_argument("--compile-only", action="store_true")
parser.add_argument("--gui", action="store_true")
options = parser.parse_args()
if (options.compile_only or options.gui) and options.derived_data is None:
    parser.error("--compile-only and --gui require --derived-data")

with tempfile.TemporaryDirectory(prefix="zshell-font-zoom-", dir="/tmp") as directory:
    temporary = Path(directory)
    binary = temporary / "logic-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-module-cache-path", str(temporary / "ModuleCache"),
        str(ROOT / "mac/zshell/TerminalFontZoom.swift"),
        str(ROOT / "mac/tests/TerminalFontZoomTests.swift"), "-o", str(binary),
    ], cwd=ROOT, check=True)
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=30)
    if options.derived_data:
        build = options.derived_data.resolve() / "Build"
        products = build / "Products/Debug"
        app = products / "zshell Debug.app"
        library = app / "Contents/MacOS/zshell.debug.dylib"
        if not library.is_file():
            raise SystemExit(f"Build the Debug app in {build.parent} first")
        contents = temporary / "FontZoomTests.app/Contents"
        binary = contents / "MacOS/FontZoomTests"
        binary.parent.mkdir(parents=True)
        (contents / "Resources").symlink_to(app / "Contents/Resources", target_is_directory=True)
        metadata = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        domain = "sh.zshell.font-zoom-tests." + uuid.uuid4().hex
        metadata.update({"CFBundleIdentifier": domain, "CFBundleExecutable": binary.name, "LSUIElement": True})
        (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
        arguments = [
            "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
            "-target", f"{platform.machine()}-apple-macos15.6",
            "-module-cache-path", str(temporary / "ModuleCache"),
            "-I", str(products), "-I", str(products / "include"), "-F", str(products),
        ]
        for modulemap in (build / "Intermediates.noindex/GeneratedModuleMaps").glob("*.modulemap"):
            arguments += ["-Xcc", f"-fmodule-map-file={modulemap}"]
        for include in (
            "STTextView/Sources/STObjCLandShim/include", "swift-cmark/src/include",
            "swift-cmark/extensions/include", "swift-markdown/Sources/CAtomic/include",
        ):
            path = ROOT / "mac/Vendor" / include
            arguments += ["-I", str(path), "-Xcc", f"-fmodule-map-file={path / 'module.modulemap'}"]
        arguments += [
            "-I", str(ROOT / "mac/Vendor/alacritty-bridge/include"),
            "-I", str(ROOT / "mac/Vendor/tree-sitter/lib/include"), str(library),
            "-Xlinker", "-rpath", "-Xlinker", str(products),
            "-Xlinker", "-rpath", "-Xlinker", str(library.parent),
            str(ROOT / "mac/tests/TerminalFontZoomSurfaceTests.swift"),
            str(ROOT / "mac/tests/QuickTerminalOffscreen.swift"), "-o", str(binary),
        ]
        subprocess.run(arguments, cwd=ROOT, check=True)
        if not options.compile_only:
            try:
                for backend in ("libghostty", "alacritty"):
                    home = temporary / backend
                    home.mkdir()
                    config = home / ".config/zshell-dev/config.toml"
                    config.parent.mkdir(parents=True)
                    config.write_text("ai.enabled = false\nquick-terminal.enabled = false\n"
                                      "terminal.preserve-sessions = false\nterminal.restore-history = false\n")
                    environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
                    environment.update({
                        "HOME": str(home), "CFFIXED_USER_HOME": str(home), "ZDOTDIR": str(home),
                        "XDG_CONFIG_HOME": str(home / ".config"),
                        "ZSHELL_PTY_MUX_DIRECTORY": str(home / "mux"), "ZSHELL_SSH_AGENT_RESOLVED": "1",
                    })
                    command = [str(binary), backend, str(home)]
                    output = home / "stdout.log"
                    errors = home / "stderr.log"
                    if options.gui:
                        command = ["/usr/bin/open", "-n", "-W", "--stdout", str(output), "--stderr", str(errors)]
                        for key in ("HOME", "CFFIXED_USER_HOME", "ZDOTDIR", "XDG_CONFIG_HOME",
                                    "ZSHELL_PTY_MUX_DIRECTORY", "ZSHELL_SSH_AGENT_RESOLVED"):
                            command += ["--env", f"{key}={environment[key]}"]
                        command += ["--env", "ZSHELL_CLI_STATE=", "--env", "ZSHELL_CLI_TOKEN=",
                                    str(contents.parent), "--args", backend, str(home), "--gui"]
                    process = subprocess.Popen(command, cwd=home, env=environment, start_new_session=True)
                    try:
                        result = process.wait(timeout=120)
                        if options.gui:
                            text = output.read_text() if output.exists() else ""
                            diagnostic = errors.read_text() if errors.exists() else ""
                            print(text, end="", flush=True)
                            print(diagnostic, end="", flush=True)
                            if "PASS: GUI production font zoom surface checks" not in text:
                                raise RuntimeError(f"GUI font zoom failed for {backend}")
                        if result:
                            raise subprocess.CalledProcessError(result, command)
                    finally:
                        try:
                            os.killpg(process.pid, signal.SIGTERM)
                        except ProcessLookupError:
                            pass
                        process.wait()
                        pid_file = home / "probe.pid"
                        if options.gui and pid_file.exists():
                            pid = int(pid_file.read_text())
                            running = subprocess.run(["ps", "-p", str(pid), "-o", "comm="], capture_output=True, text=True)
                            if running.stdout.strip() == str(binary):
                                os.kill(pid, signal.SIGTERM)
            finally:
                subprocess.run(["/usr/bin/defaults", "delete", domain],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
