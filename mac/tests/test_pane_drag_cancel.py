"""Exercise PaneHeaderTitleNSView drag cancellation against a Debug build.

Run: python3 -B mac/tests/test_pane_drag_cancel.py --built-app '/path/to/zshell Debug.app'
The existing compiled module is reused; no full app rebuild is performed.
"""

import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import uuid

from test_file_tree_background import ROOT, built_app_arguments, compiler_arguments


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--built-app", required=True, type=Path)
    application = parser.parse_args().built_app.resolve()
    with tempfile.TemporaryDirectory(prefix="zshell-pane-drag-cancel-", dir="/tmp") as directory:
        temporary = Path(directory)
        contents = temporary / "PaneDragCancelProbe.app/Contents"
        binary = contents / "MacOS/pane-drag-cancel-probe"
        binary.parent.mkdir(parents=True)
        domain = "sh.zshell.tests.pane-drag-cancel." + uuid.uuid4().hex
        info = plistlib.loads((application / "Contents/Info.plist").read_bytes())
        info.update({
            "CFBundleIdentifier": domain,
            "CFBundleExecutable": binary.name,
            "CFBundlePackageType": "APPL",
            "LSUIElement": True,
        })
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        (contents / "Resources").symlink_to(application / "Contents/Resources", target_is_directory=True)
        arguments = compiler_arguments(temporary) + built_app_arguments(application)
        arguments += [str(ROOT / "mac/tests/PaneDragCancelTests.swift"), "-o", str(binary)]
        subprocess.run(arguments, cwd=ROOT, check=True, timeout=120)
        try:
            home = temporary / "home"
            config = home / ".config/zshell-dev/config.toml"
            config.parent.mkdir(parents=True)
            config.write_text("ai.enabled = false\nterminal.preserve-sessions = false\n")
            environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
            environment.update(
                HOME=str(home),
                CFFIXED_USER_HOME=str(home),
                ZDOTDIR=str(home),
                XDG_CONFIG_HOME=str(home / ".config"),
            )
            subprocess.run([str(binary)], cwd=ROOT, env=environment, check=True, timeout=30)
        finally:
            subprocess.run(["defaults", "delete", domain], capture_output=True, check=False)


if __name__ == "__main__":
    main()
