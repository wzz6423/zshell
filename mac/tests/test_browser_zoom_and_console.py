"""Exercise browser page zoom, console log capture, AppKit popover, and automation router in real WebKit."""

import argparse
import os
from pathlib import Path
import platform
import plistlib
import signal
import subprocess
import tempfile
import uuid


root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--derived-data", type=Path)
options = parser.parse_args()

derived_data = options.derived_data or Path(os.environ.get("ZSHELL_TEST_DERIVED_DATA", root / "mac/build/debug"))
build = derived_data.resolve() / "Build"
products = build / "Products/Debug"
bundle = products / "zshell Debug.app"
library = bundle / "Contents/MacOS/zshell.debug.dylib"
if not library.is_file():
    raise SystemExit(f"Build the Debug app in {build.parent} before running browser zoom and console checks.")

with tempfile.TemporaryDirectory(prefix="zshell-browser-zoom-console-tests-", dir="/tmp") as directory:
    temporary = Path(directory)
    arguments = [
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-warnings-as-errors",
        "-target", f"{platform.machine()}-apple-macos15.6",
        "-module-cache-path", str(temporary / "modules"),
        "-I", str(products), "-I", str(products / "include"), "-F", str(products),
    ]
    for modulemap in (build / "Intermediates.noindex/GeneratedModuleMaps").glob("*.modulemap"):
        arguments += ["-Xcc", f"-fmodule-map-file={modulemap}"]
    for include in (
        "STTextView/Sources/STObjCLandShim/include", "swift-cmark/src/include",
        "swift-cmark/extensions/include", "swift-markdown/Sources/CAtomic/include",
    ):
        path = root / "mac/Vendor" / include
        arguments += ["-I", str(path), "-Xcc", f"-fmodule-map-file={path / 'module.modulemap'}"]
    arguments += [
        "-I", str(root / "mac/Vendor/alacritty-bridge/include"),
        "-I", str(root / "mac/Vendor/tree-sitter/lib/include"), str(library),
        "-Xlinker", "-rpath", "-Xlinker", str(products),
        "-Xlinker", "-rpath", "-Xlinker", str(library.parent),
    ]
    contents = temporary / "BrowserZoomAndConsoleTests.app/Contents"
    binary = contents / "MacOS/BrowserZoomAndConsoleTests"
    binary.parent.mkdir(parents=True)
    (contents / "Resources").symlink_to(bundle / "Contents/Resources", target_is_directory=True)
    domain = "sh.zshell.browser-zoom-console-test." + uuid.uuid4().hex
    (contents / "Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": domain, "CFBundleExecutable": binary.name,
        "CFBundlePackageType": "APPL", "CFBundleDevelopmentRegion": "en", "LSUIElement": True,
        "SUPublicEDKey": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
        "SUFeedURL": "https://example.com/appcast.xml",
        "ZshellReleaseFallbackAppcastURL": "https://example.com/fallback/appcast.xml",
    }))
    subprocess.run(
        arguments + [
            str(root / "mac/tests/BrowserZoomAndConsoleTests.swift"),
            str(root / "mac/tests/QuickTerminalOffscreen.swift"),
            "-o", str(binary),
        ],
        cwd=root, check=True, timeout=240,
    )
    home = temporary / "home"
    home.mkdir()
    config = home / ".config/zshell-dev/config.toml"
    config.parent.mkdir(parents=True)
    config.write_text(
        'ai.enabled = false\nterminal.backend = "alacritty"\n'
        'quick-terminal.enabled = false\nterminal.preserve-sessions = false\n'
    )
    environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
    environment.update({
        "HOME": str(home), "CFFIXED_USER_HOME": str(home), "ZDOTDIR": str(home),
        "XDG_CONFIG_HOME": str(home / ".config"), "XDG_DATA_HOME": str(home / ".local/share"),
        "ZSHELL_PTY_MUX_DIRECTORY": str(home / "pty-mux"),
        "ZSHELL_TEST_EXECUTABLE": str(bundle / "Contents/MacOS/zshell"),
    })
    process = None
    try:
        process = subprocess.Popen([str(binary)], cwd=root, env=environment, start_new_session=True)
        if process.wait(timeout=70) != 0:
            raise subprocess.CalledProcessError(process.returncode, [str(binary)])
    finally:
        if process is not None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            if process.poll() is None:
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.wait(timeout=5)
        subprocess.run(
            ["/usr/bin/defaults", "delete", domain],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
        )
