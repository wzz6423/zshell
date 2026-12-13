"""Check production line offsets and optionally the compiled AppKit navigation sheet.

Run with --derived-data after a Debug build for native editor integration checks.
All probe executables, private app state and fixture files are removed on exit.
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
options = parser.parse_args()

with tempfile.TemporaryDirectory(prefix="zshell-editor-line-", dir="/tmp") as directory:
    temporary = Path(directory)
    binary = temporary / "line-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-warnings-as-errors",
        "-module-cache-path", str(temporary / "modules"),
        str(ROOT / "mac/zshell/EditorLineLocation.swift"),
        str(ROOT / "mac/tests/EditorLineLocationTests.swift"), "-o", str(binary),
    ], cwd=ROOT, check=True, timeout=60)
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=15)
    if options.derived_data:
        build = options.derived_data.resolve() / "Build"
        products = build / "Products/Debug"
        app = products / "zshell Debug.app"
        library = app / "Contents/MacOS/zshell.debug.dylib"
        if not library.is_file():
            raise SystemExit(f"Build the Debug app in {build.parent} first")
        contents = temporary / "Editor Line Probe.app/Contents"
        binary = contents / "MacOS/probe"
        binary.parent.mkdir(parents=True)
        domain = "sh.zshell.editor-line-test." + uuid.uuid4().hex
        metadata = plistlib.loads((app / "Contents/Info.plist").read_bytes())
        metadata.update(CFBundleIdentifier=domain, CFBundleExecutable="probe", LSBackgroundOnly=True,
                        CFBundleName="Editor Line Probe", SUEnableAutomaticChecks=False)
        (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
        (contents / "Resources").symlink_to(app / "Contents/Resources", target_is_directory=True)
        arguments = ["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-warnings-as-errors",
                     "-target", f"{platform.machine()}-apple-macos15.6", "-module-cache-path", str(temporary / "modules"),
                     "-I", str(products), "-I", str(products / "include"), "-F", str(products)]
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
                      str(ROOT / "mac/tests/EditorLineNavigationSurfaceTests.swift"),
                      str(ROOT / "mac/tests/QuickTerminalOffscreen.swift"), "-o", str(binary)]
        subprocess.run(arguments, cwd=ROOT, check=True, timeout=120)
        fixture = temporary / "fixture"
        fixture.mkdir()
        (fixture / "tmp").mkdir()
        config = fixture / ".config/zshell-dev/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text("ai.enabled = false\nquick-terminal.enabled = false\n"
                          "terminal.preserve-sessions = false\nterminal.restore-history = false\n"
                          'terminal.startup-program = "/bin/sleep 60"\n')
        environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
        environment.update(HOME=str(fixture), CFFIXED_USER_HOME=str(fixture), ZDOTDIR=str(fixture),
                           XDG_CONFIG_HOME=str(fixture / ".config"), TMPDIR=str(fixture / "tmp"),
                           ZSHELL_PTY_MUX_DIRECTORY=str(fixture / "mux"), ZSHELL_SSH_AGENT_RESOLVED="1")
        process = subprocess.Popen([str(binary), str(fixture)], cwd=temporary, env=environment, start_new_session=True)
        try:
            result = process.wait(timeout=60)
            if result:
                raise subprocess.CalledProcessError(result, process.args)
        finally:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            process.wait()
            commands = subprocess.run(["ps", "-axo", "pid=,command="], capture_output=True,
                                      text=True, check=True).stdout.splitlines()
            for entry in commands:
                fields = entry.strip().split(maxsplit=1)
                if len(fields) == 2 and fields[1].startswith(str(binary) + " --pty-mux-"):
                    try:
                        os.kill(int(fields[0]), signal.SIGTERM)
                    except ProcessLookupError:
                        pass
            subprocess.run(["defaults", "delete", domain], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            preference = Path.home() / "Library/Preferences" / (domain + ".plist")
            if preference.exists() and plistlib.loads(preference.read_bytes()) == {}:
                preference.unlink()
