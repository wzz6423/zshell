"""Exercise shortcut recorder lifecycle, GlobalTerminalOverlay suppression, and config write coalescing."""

import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import uuid

from test_file_tree_background import ROOT, built_app_arguments, compiler_arguments


derived = Path(os.environ.get("ZSHELL_TEST_DERIVED_DATA", ROOT / "mac/build/debug")).resolve()
app = derived / "Build/Products/Debug/zshell Debug.app"
with tempfile.TemporaryDirectory(prefix="zshell-settings-recorder-config-", dir="/tmp") as directory:
    temporary = Path(directory)
    contents = temporary / "SettingsRecorderProbe.app/Contents"
    executable = contents / "MacOS/probe"
    executable.parent.mkdir(parents=True)
    arguments = compiler_arguments(temporary) + built_app_arguments(app)
    subprocess.run(
        arguments + [str(ROOT / "mac/tests/SettingsRecorderAndConfigTests.swift"), "-o", str(executable)],
        check=True,
    )
    (contents / "Resources").symlink_to(app / "Contents/Resources", target_is_directory=True)
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    domain = "sh.zshell.settings-recorder-test." + uuid.uuid4().hex
    info.update(CFBundleIdentifier=domain, CFBundleExecutable=executable.name, SUEnableAutomaticChecks=False)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    home = temporary / "home"
    home.mkdir()
    environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
    environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home))
    try:
        subprocess.run([str(executable), str(home)], env=environment, check=True, timeout=35)
    finally:
        subprocess.run(["defaults", "delete", domain], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
