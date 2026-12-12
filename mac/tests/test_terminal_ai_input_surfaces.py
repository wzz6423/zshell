"""Run real terminal views and PTYs against the Debug app's compiled code.

Build mac/build/debug first, then run:
    python3 mac/tests/test_terminal_ai_input_surfaces.py
No live app window, Claude account, or user draft is used.

Set ZSHELL_TEST_ZSHRC to a zsh configuration file to load its widgets before
the deterministic prompt fixture. This mode disables command-history writes.
Set ZSHELL_TEST_DERIVED_DATA to use an isolated Debug build instead of mac/build/debug.
Pass --persistent to test retained shells, reattachment, stale files and drafts.
"""

import argparse
import json
import os
from pathlib import Path
import platform
import subprocess
import tempfile
import time


root = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--persistent", action="store_true", help="Include retained shells, reattachment, stale launch files and a saved draft")
options = parser.parse_args()
build = Path(os.environ.get("ZSHELL_TEST_DERIVED_DATA", root / "mac/build/debug")) / "Build"
products = build / "Products/Debug"
library = products / "zshell Debug.app/Contents/MacOS/zshell.debug.dylib"
if not library.is_file():
    raise SystemExit(f"Build the Debug app in {build.parent} before running surface tests.")

with tempfile.TemporaryDirectory(prefix="zi-", dir="/tmp") as directory:
    binary = Path(directory) / "terminal-input-tests"
    arguments = [
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-target", f"{platform.machine()}-apple-macos15.6",
        "-module-cache-path", str(Path(directory) / "ModuleCache"),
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
        "-I", str(root / "mac/Vendor/tree-sitter/lib/include"),
        str(library),
        "-Xlinker", "-rpath", "-Xlinker", str(products),
        "-Xlinker", "-rpath", "-Xlinker", str(library.parent), "-o", str(binary),
    ]
    for suite in ("TerminalPromptSelectionSurfaceTests", "TerminalAIInputSurfaceTests"):
        source = root / "mac/tests" / (suite + ".swift")
        subprocess.run(arguments + [str(source), str(root / "mac/tests/QuickTerminalOffscreen.swift")], cwd=root, check=True)
        lifecycles = (
            ("direct", "persistent", "restore", "stale", "draft")
            if options.persistent and suite == "TerminalPromptSelectionSurfaceTests"
            else ("direct",)
        )
        for backend in ("alacritty", "ghostty"):
            for lifecycle in lifecycles:
                home = Path(directory) / f"{suite}-{backend}-{lifecycle}"
                home.mkdir(mode=0o700)
                environment = {
                    key: value for key, value in os.environ.items()
                    if not key.startswith("ZSHELL_") or key == "ZSHELL_TEST_ZSHRC"
                }
                environment.update({
                    "HOME": str(home), "CFFIXED_USER_HOME": str(home), "ZDOTDIR": str(home),
                    "SHELL": "/bin/zsh", "ZSHELL_SSH_AGENT_RESOLVED": "1",
                    "ZSHELL_PTY_MUX_DIRECTORY": str(home.parent / f"mux-{backend}-{lifecycle}"),
                })
                mux = [str(products / "zshell Debug.app/Contents/MacOS/zshell"), "+pty-mux"]
                try:
                    result = subprocess.run([
                        str(binary), backend, str(root / "mac/tests/fixtures/claude.py"), lifecycle,
                    ], cwd=root, check=True, timeout=90, env=environment, capture_output=True, text=True)
                    print(result.stdout, end="", flush=True)
                    if suite == "TerminalPromptSelectionSurfaceTests" and (
                        f"PROMPT_SELECTION {backend} {lifecycle} passed" not in result.stdout
                    ):
                        raise RuntimeError("The prompt fixture exited without completing its assertions")
                except subprocess.CalledProcessError as error:
                    print(error.stdout or "", end="", flush=True)
                    print(error.stderr or "", end="", flush=True)
                    raise
                finally:
                    listing = subprocess.run(mux + ["list"], env=environment, capture_output=True, text=True, timeout=10)
                    if listing.returncode == 0:
                        for session in json.loads(listing.stdout):
                            if session["running"]:
                                subprocess.run(mux + ["terminate", session["id"]], env=environment, capture_output=True, timeout=10)
                        deadline = time.monotonic() + 5
                        while True:
                            shutdown = subprocess.run(
                                mux + ["shutdown"], env=environment, capture_output=True, text=True, timeout=10)
                            if shutdown.returncode == 0 or "sessions_running" not in shutdown.stderr:
                                break
                            if time.monotonic() >= deadline:
                                raise RuntimeError("The isolated PTY daemon still has running sessions")
                            time.sleep(0.05)
