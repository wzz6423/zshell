"""Run worktree local ignored file copy, TOML parsing, AppKit UI, and E2E tests.

Build Debug first; ZSHELL_TEST_DERIVED_DATA selects an isolated build.
All Git repositories, defaults, homes, binaries, and PTYs are disposable.
"""
import os
from pathlib import Path
import platform
import plistlib
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[2]
build = Path(os.environ.get("ZSHELL_TEST_DERIVED_DATA", ROOT / "mac/build/debug")) / "Build"
products = build / "Products/Debug"
library = products / "zshell Debug.app/Contents/MacOS/zshell.debug.dylib"
if not library.is_file():
    raise SystemExit(f"Build the Debug app in {build.parent} before running worktree file copy tests.")

with tempfile.TemporaryDirectory(prefix="zshell-worktree-copy-tests-", dir="/tmp") as directory:
    temporary = Path(directory)
    bundle = temporary / "Copy Probe.app"
    binary = bundle / "Contents/MacOS/probe"
    resources = bundle / "Contents/Resources"
    binary.parent.mkdir(parents=True)
    resources.mkdir(parents=True)
    # Compile localization catalogs so live en <-> zh-Hans refresh checks real strings.
    for catalog in (ROOT / "mac/zshell").glob("*.xcstrings"):
        subprocess.run([
            "xcrun", "xcstringstool", "compile", str(catalog),
            "--output-directory", str(resources),
        ], check=True)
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
        str(ROOT / "mac/tests/SessionWorktreeFileCopyTests.swift"),
        str(ROOT / "mac/tests/QuickTerminalOffscreen.swift"), "-o", str(binary),
    ]
    subprocess.run(arguments, cwd=ROOT, check=True)
    home = temporary / "home"
    config = home / ".config/zshell-dev"
    config.mkdir(parents=True)
    (config / "config.toml").write_text('ai.enabled = false\nterminal.backend = "libghostty"\n')
    (home / ".zshenv").write_text('export HOME="$CFFIXED_USER_HOME"\n')
    (home / ".zprofile").write_text("")
    (home / ".zshrc").write_text("PROMPT='COPY> '; RPROMPT=''; HISTFILE=/dev/null\n")
    with (bundle / "Contents/Info.plist").open("wb") as info:
        plistlib.dump({
            "CFBundleIdentifier": f"sh.zshell.test.worktree-copy.{uuid.uuid4().hex}",
            "CFBundleExecutable": "probe",
            "CFBundleDevelopmentRegion": "en",
            "CFBundlePackageType": "APPL",
        }, info)
    environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
    environment.update({
        "HOME": str(home),
        "CFFIXED_USER_HOME": str(home),
        "ZDOTDIR": str(home),
        "ZSHELL_PTY_MUX_DIRECTORY": str(temporary / "pty"),
        "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
    })
    subprocess.run([str(binary), str(temporary / "fixtures")], cwd=ROOT, env=environment, check=True, timeout=90)
