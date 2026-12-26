"""Verify delayed terminal sleep and immediate wake with real PTYs and views."""
import argparse
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time
import uuid

sys.dont_write_bytecode = True
from test_file_tree_background import built_app_arguments, compiler_arguments

ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--backend", choices=("alacritty", "libghostty"))
options = parser.parse_args()
BUILD = Path(os.environ.get("ZSHELL_TEST_DERIVED_DATA", ROOT / "mac/build/debug")) / "Build"
PRODUCTS = BUILD / "Products/Debug"
APP = PRODUCTS / "zshell Debug.app"
LIBRARY = APP / "Contents/MacOS/zshell.debug.dylib"
if not LIBRARY.is_file():
    raise SystemExit("Build the isolated Debug app before running this surface test.")

with tempfile.TemporaryDirectory(prefix="zshell-terminal-sleep-", dir="/tmp") as directory:
    temporary = Path(directory)
    contents = temporary / "SleepTests.app/Contents"
    binary = contents / "MacOS/sleep-tests"
    binary.parent.mkdir(parents=True)
    (contents / "Resources").symlink_to(APP / "Contents/Resources", target_is_directory=True)
    metadata = plistlib.loads((APP / "Contents/Info.plist").read_bytes())
    metadata.update(CFBundleIdentifier="sh.zshell.sleep-tests." + uuid.uuid4().hex,
                    CFBundleExecutable=binary.name, CFBundlePackageType="APPL",
                    CFBundleDevelopmentRegion="en", LSUIElement=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps(metadata))
    command = compiler_arguments(temporary) + built_app_arguments(APP)
    command += [str(ROOT / "mac/tests/TerminalBackgroundSleepSurfaceTests.swift"),
                str(ROOT / "mac/tests/QuickTerminalOffscreen.swift"), "-o", str(binary)]
    subprocess.run(command, cwd=ROOT, check=True, timeout=120)
    for backend in (options.backend,) if options.backend else ("alacritty", "libghostty"):
        home = temporary / backend
        home.mkdir(mode=0o700)
        (home / "tmp").mkdir()
        (home / ".config/zshell-dev").mkdir(parents=True)
        (home / ".config/zshell-dev/config.toml").write_text(
            "ai.enabled = false\nquick-terminal.enabled = false\n")
        (home / ".zshenv").write_text(f"export HOME={home}\nHISTFILE=/dev/null\n")
        environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
        mux_directory = home / "mux"
        environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home), ZDOTDIR=str(home),
                           TMPDIR=str(home / "tmp") + "/", ZSHELL_PTY_MUX_DIRECTORY=str(mux_directory),
                           ZSHELL_SSH_AGENT_RESOLVED="1")
        try:
            subprocess.run([str(binary), backend], cwd=ROOT, env=environment, check=True, timeout=90)
        finally:
            mux = [str(APP / "Contents/MacOS/zshell"), "+pty-mux"]
            listing = subprocess.run(mux + ["list"], env=environment, capture_output=True, text=True, timeout=10)
            if listing.returncode == 0:
                for session in json.loads(listing.stdout):
                    subprocess.run(mux + ["terminate", session["id"]], env=environment,
                                   capture_output=True, timeout=10)
                time.sleep(0.35)
                subprocess.run(mux + ["shutdown"], env=environment, capture_output=True, check=True, timeout=10)
