"""Run production session, split, close, and process-restart paths for both backends.

Build Debug first; ZSHELL_TEST_DERIVED_DATA selects an isolated build.
Project windows stay hidden; Quick Terminal windows remain offscreen without input capture.
Git fixtures, defaults, homes, binaries, and PTYs are disposable.
"""
import argparse
import json
import os
from pathlib import Path
import platform
import plistlib
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--backend", choices=("libghostty", "alacritty"))
options = parser.parse_args()
build = Path(os.environ.get("ZSHELL_TEST_DERIVED_DATA", ROOT / "mac/build/debug")) / "Build"
products = build / "Products/Debug"
library = products / "zshell Debug.app/Contents/MacOS/zshell.debug.dylib"
if not library.is_file():
    raise SystemExit(f"Build the Debug app in {build.parent} before running lifecycle tests.")

with tempfile.TemporaryDirectory(prefix="zshell-worktree-lifecycle-", dir="/tmp") as directory:
    temporary = Path(directory)
    bundle = temporary / "Lifecycle Probe.app"
    binary = bundle / "Contents/MacOS/probe"
    binary.parent.mkdir(parents=True)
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
        str(ROOT / "mac/tests/SessionWorktreeLifecycleTests.swift"),
        str(ROOT / "mac/tests/QuickTerminalOffscreen.swift"), "-o", str(binary),
    ]
    subprocess.run(arguments, cwd=ROOT, check=True)
    for backend in ([options.backend] if options.backend else ("libghostty", "alacritty")):
        fixture = temporary / backend
        home = fixture / "home"
        repo = fixture / "repo"
        config = home / ".config/zshell-dev"
        config.mkdir(parents=True)
        (config / "config.toml").write_text(f'ai.enabled = false\nterminal.backend = "{backend}"\n')
        (home / ".zshenv").write_text('export HOME="$CFFIXED_USER_HOME"\n')
        (home / ".zprofile").write_text("")
        (home / ".zshrc").write_text("PROMPT='LIFECYCLE> '; RPROMPT=''; HISTFILE=/dev/null\n")
        repo.mkdir()
        with (bundle / "Contents/Info.plist").open("wb") as info:
            plistlib.dump({"CFBundleIdentifier": f"sh.zshell.test.worktree.{uuid.uuid4().hex}",
                          "CFBundleExecutable": "probe", "CFBundlePackageType": "APPL"}, info)
        environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
        environment.update({"HOME": str(home), "CFFIXED_USER_HOME": str(home), "ZDOTDIR": str(home),
                            "ZSHELL_PTY_MUX_DIRECTORY": str(fixture / "pty"),
                            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null"})
        for command in (
            ["init", "-q", "--initial-branch=main"], ["config", "user.name", "Lifecycle Fixture"],
            ["config", "user.email", "fixture@example.invalid"], ["config", "commit.gpgsign", "false"],
            ["config", "core.hooksPath", "/dev/null"], ["commit", "--allow-empty", "-qm", "base"],
        ):
            subprocess.run(["/usr/bin/git", *command], cwd=repo, env=environment, check=True)
        def fixture_git(*command):
            subprocess.run(["/usr/bin/git", *command], cwd=repo, env=environment, check=True)

        setup = repo / ".zshell/worktree.toml"
        for branch, configuration in (
            ("setup-alternate", 'setup = ' + json.dumps("printf preserved > preserve.txt; exit 23") + "\n"),
            ("setup-invalid", 'setup = "printf hidden"\nsetup = "printf other"\n'),
            ("setup-symlink", None),
        ):
            fixture_git("switch", "-qc", branch)
            setup.parent.mkdir(exist_ok=True)
            if configuration is None:
                setup.symlink_to("../../external-worktree.toml")
                (fixture / "external-worktree.toml").write_text('setup = "printf external"\n')
            else:
                setup.write_text(configuration)
            fixture_git("add", "--", ".zshell/worktree.toml")
            fixture_git("commit", "-qm", branch)
            fixture_git("switch", "-q", "main")
        fixture_git("branch", "setup-missing")
        fixture_git("branch", "setup-moved", "setup-alternate")
        command = (
            "printf '%s\\n' \"$(pwd -P)\" >> ../setup-runs.txt\n"
            "printf '%s\\n' \"$(/usr/bin/git branch --show-current)\" >> ../setup-branches.txt\n"
            "[ -z \"${GIT_INDEX_FILE+x}\" ] || printf redirected > ../setup-wrong-index\n"
            "while [ ! -f ../setup-release ]; do /bin/sleep 0.1; done"
        )
        setup.parent.mkdir(exist_ok=True)
        setup.write_text("setup = " + json.dumps(command) + "\n")
        fixture_git("add", "--", ".zshell/worktree.toml")
        fixture_git("commit", "-qm", "worktree setup")
        setup.write_text('setup = "printf uncommitted > ../setup-uncommitted"\n')
        for phase in ("exercise", "restore"):
            subprocess.run([str(binary), phase, backend, str(fixture)], cwd=ROOT,
                           env=environment, check=True, timeout=90)
