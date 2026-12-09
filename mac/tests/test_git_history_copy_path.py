"""Compile the production Git panel and exercise history copy command routing.

Run: python3 -B mac/tests/test_git_history_copy_path.py --built-app '/path/to/zshell Debug.app'
The supplied Debug module provides unchanged dependencies, including history.
The panel source is compiled afresh; --source-ref replays an earlier panel.
Probe bundles, repositories, preferences, binaries and caches are temporary.
"""

import argparse
import os
from pathlib import Path
import plistlib
import subprocess
import tempfile
import uuid

from test_file_tree_background import built_app_arguments, compiler_arguments


ROOT = Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--built-app", required=True, type=Path)
    parser.add_argument("--source-ref")
    options = parser.parse_args()
    panel_path = "mac/zshell/AppKitGitPanelView.swift"
    panel = (subprocess.check_output(["git", "show", f"{options.source_ref}:{panel_path}"],
                                     cwd=ROOT).decode() if options.source_ref
             else (ROOT / panel_path).read_text())
    with tempfile.TemporaryDirectory(prefix="zshell-history-copy-", dir="/tmp") as directory:
        temporary = Path(directory)
        home = temporary / "home"
        config = home / ".config/zshell-dev/config.toml"
        config.parent.mkdir(parents=True)
        config.write_text("ai.enabled = false\ngit.show-pull-request-status = false\n")
        environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
        environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home),
                           GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")
        repo = temporary / "repo"
        repo.mkdir()
        path = "历史目录/file with 'quotes'\nand newline.txt"
        tracked = repo / path
        tracked.parent.mkdir()
        tracked.write_text("history fixture\n")
        for args in (("init", "-q", "-b", "main"), ("config", "user.name", "History Fixture"),
                     ("config", "user.email", "fixture@example.invalid"),
                     ("config", "commit.gpgsign", "false"), ("config", "core.hooksPath", "/dev/null"),
                     ("add", "."), ("commit", "-qm", "history fixture")):
            subprocess.run(["/usr/bin/git", *args], cwd=repo, env=environment,
                           check=True, capture_output=True)
        nonrepo = temporary / "nonrepo"
        nonrepo.mkdir()
        contents = temporary / "History Copy Probe.app/Contents"
        binary = contents / "MacOS/history-copy-probe"
        binary.parent.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "sh.zshell.tests.history-copy." + uuid.uuid4().hex,
            "CFBundleExecutable": binary.name, "CFBundlePackageType": "APPL", "LSUIElement": True,
        }))
        application = options.built_app.resolve()
        (contents / "Resources").symlink_to(application / "Contents/Resources", target_is_directory=True)
        source = temporary / "HistoryCopy.swift"
        source.write_text("@testable import zshell\n" + panel + "\n" +
                          (ROOT / "mac/tests/GitHistoryCopyPathTests.swift").read_text())
        arguments = compiler_arguments(temporary) + built_app_arguments(application)
        subprocess.run(arguments + [str(source), "-o", str(binary)], cwd=ROOT,
                       check=True, timeout=180)
        subprocess.run([str(binary), str(repo), str(nonrepo), path], cwd=ROOT,
                       env=environment, check=True, timeout=60)
    print("History copy probe, repository, preferences, binary and cache cleaned")


if __name__ == "__main__":
    main()
