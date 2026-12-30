"""Run direct reply composer checks offscreen against a Debug build on both backends."""

import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import uuid

from test_file_tree_background import ROOT, built_app_arguments, compiler_arguments


parser = argparse.ArgumentParser(description=__doc__)
group = parser.add_mutually_exclusive_group(required=True)
group.add_argument("--derived-data", type=Path)
group.add_argument("--built-app", type=Path)
args = parser.parse_args()

application = (
    (args.derived_data / "Build/Products/Debug/zshell Debug.app").resolve()
    if args.derived_data
    else args.built_app.resolve()
)

with tempfile.TemporaryDirectory(prefix="zshell-agent-direct-reply-", dir="/tmp") as directory:
    temporary = Path(directory).resolve()
    contents = temporary / "AgentDirectReplyProbe.app/Contents"
    binary = contents / "MacOS/AgentDirectReplyProbe"
    binary.parent.mkdir(parents=True)
    domain = "sh.zshell.tests.agent-direct-reply." + uuid.uuid4().hex
    info = plistlib.loads((application / "Contents/Info.plist").read_bytes())
    info.update(CFBundleIdentifier=domain, CFBundleExecutable=binary.name, LSUIElement=True)
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    (contents / "Resources").symlink_to(application / "Contents/Resources", target_is_directory=True)
    arguments = compiler_arguments(temporary) + built_app_arguments(application)
    arguments.remove("-O")
    arguments += [
        ROOT / "mac/tests/AgentPaletteDirectReplyTests.swift",
        ROOT / "mac/tests/QuickTerminalOffscreen.swift",
        "-o",
        binary,
    ]
    subprocess.run(arguments, cwd=ROOT, check=True, timeout=120)
    for backend in ("libghostty", "alacritty"):
        try:
            home = temporary / backend
            config = home / ".config/zshell-dev/config.toml"
            config.parent.mkdir(parents=True)
            config.write_text(
                'ai.enabled = false\nterminal.preserve-sessions = false\nterminal.restore-history = false\n'
                'terminal.startup-program = "/bin/cat"\nquick-terminal.enabled = false\n'
            )
            (home / "tmp").mkdir()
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
            subprocess.run([binary, backend, home], cwd=home, env=environment, check=True, timeout=60)
        finally:
            subprocess.run(["defaults", "delete", domain], capture_output=True, check=False)
