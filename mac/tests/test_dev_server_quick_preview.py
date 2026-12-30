"""Run dev server quick preview regressions against Debug with real local TCP listeners."""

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
parser.add_argument("--derived-data", type=Path, required=True)
options = parser.parse_args()
build = options.derived_data.resolve() / "Build"
products = build / "Products/Debug"
bundle = products / "zshell Debug.app"
library = bundle / "Contents/MacOS/zshell.debug.dylib"
if not library.is_file():
    parser.error(f"Build Debug first: {library}")

with tempfile.TemporaryDirectory(prefix="zshell-dev-server-test-", dir="/tmp") as directory:
    temporary = Path(directory)
    contents = temporary / "DevServerQuickPreviewTests.app/Contents"
    binary = contents / "MacOS/DevServerQuickPreviewTests"
    binary.parent.mkdir(parents=True)
    (contents / "Resources").symlink_to(bundle / "Contents/Resources", target_is_directory=True)
    domain = "sh.zshell.dev-server-test." + uuid.uuid4().hex
    info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    info.update(
        CFBundleIdentifier=domain,
        CFBundleExecutable=binary.name,
        LSUIElement=True,
        SUEnableAutomaticChecks=False,
    )
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    arguments = [
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-default-isolation", "MainActor",
        "-target", f"{platform.machine()}-apple-macos15.6",
        "-module-cache-path", str(temporary / "modules"),
        "-I", str(products), "-I", str(products / "include"), "-F", str(products),
    ]
    for modulemap in (build / "Intermediates.noindex/GeneratedModuleMaps").glob("*.modulemap"):
        arguments += ["-Xcc", f"-fmodule-map-file={modulemap}"]
    for include in (
        "STTextView/Sources/STObjCLandShim/include",
        "swift-cmark/src/include",
        "swift-cmark/extensions/include",
        "swift-markdown/Sources/CAtomic/include",
    ):
        include_path = ROOT / "mac/Vendor" / include
        arguments += ["-I", str(include_path), "-Xcc", f"-fmodule-map-file={include_path / 'module.modulemap'}"]
    arguments += [
        "-I", str(ROOT / "mac/Vendor/alacritty-bridge/include"),
        "-I", str(ROOT / "mac/Vendor/tree-sitter/lib/include"),
        str(library),
        "-Xlinker", "-rpath", "-Xlinker", str(products),
        "-Xlinker", "-rpath", "-Xlinker", str(library.parent),
        str(ROOT / "mac/tests/DevServerQuickPreviewTests.swift"),
        "-o", str(binary),
    ]
    subprocess.run(arguments, cwd=ROOT, check=True)
    try:
        home = temporary / "home"
        (home / "tmp").mkdir(parents=True)
        config = home / ".config/zshell-dev/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text(
            'ai.enabled = false\n'
            'terminal.preserve-sessions = false\n'
            'terminal.restore-history = false\n'
            'terminal.startup-program = "/bin/cat"\n'
            'quick-terminal.enabled = false\n'
        )
        environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
        environment.update(
            HOME=str(home),
            CFFIXED_USER_HOME=str(home),
            ZDOTDIR=str(home),
            XDG_CONFIG_HOME=str(home / ".config"),
            TMPDIR=str(home / "tmp"),
            ZSHELL_PTY_MUX_DIRECTORY=str(home / "mux"),
            ZSHELL_SSH_AGENT_RESOLVED="1",
        )
        process = subprocess.Popen(
            [str(binary)],
            cwd=home,
            env=environment,
            start_new_session=True,
        )
        try:
            result = process.wait(timeout=90)
            if result:
                raise subprocess.CalledProcessError(result, process.args)
        finally:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            process.wait()
    finally:
        subprocess.run(
            ["defaults", "delete", domain],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=False,
        )
