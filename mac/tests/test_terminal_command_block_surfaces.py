"""Exercise command-block menus through a compiled Debug app and native zsh PTYs.

Build Debug first, then pass --derived-data. Each backend uses a disposable HOME,
preferences, and PTY fixture. The copy-last-output suite uses a named pasteboard;
the other suites restore the clipboard. Temporary bundles and module caches are removed.

Final validation: python3 -B mac/tests/test_terminal_command_block_surfaces.py
  --derived-data <build-directory> --suite copy-last-output
Use --backend ghostty or --backend alacritty for separate runs. The optional
--source-shell-integration flag loads the current zsh shim into an older app;
it does not replace native libraries and must be omitted for final validation.
"""

import argparse
import os
from pathlib import Path
import platform
import plistlib
import subprocess
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--derived-data", type=Path, default=os.environ.get("ZSHELL_TEST_DERIVED_DATA"))
parser.add_argument("--backend", choices=("ghostty", "alacritty"), action="append")
parser.add_argument("--suite", choices=("command-block", "command-navigation", "copy-last-output", "paste-selection"), default="command-block")
parser.add_argument("--gui", action="store_true", help="Use actual native window focus; acquire the GUI lease first")
parser.add_argument("--source-shell-integration", action="store_true", help="Test current zsh integration through an existing copy-last-output app build")
options = parser.parse_args()
if options.source_shell_integration and options.suite != "copy-last-output":
    parser.error("--source-shell-integration requires --suite copy-last-output")
if not options.derived_data:
    parser.error("--derived-data must point to a completed Debug app build")
build = options.derived_data.resolve() / "Build"
products = build / "Products/Debug"
bundle = products / "zshell Debug.app"
library = bundle / "Contents/MacOS/zshell.debug.dylib"
if not library.is_file():
    raise SystemExit(f"Build Debug in {options.derived_data} first")

with tempfile.TemporaryDirectory(prefix="zshell-command-block-tests-", dir="/tmp") as directory:
    temporary = Path(directory).resolve()
    contents = temporary / "CommandBlockProbe.app/Contents"
    binary = contents / "MacOS/CommandBlockProbe"
    binary.parent.mkdir(parents=True)
    (contents / "Resources").symlink_to(bundle / "Contents/Resources", target_is_directory=True)
    domain = "sh.zshell.command-block-test." + uuid.uuid4().hex
    information = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
    information.update({
        "CFBundleIdentifier": domain, "CFBundleExecutable": binary.name,
        "CFBundlePackageType": "APPL", "CFBundleDevelopmentRegion": "en", "LSUIElement": not options.gui,
        "SUEnableAutomaticChecks": False,
    })
    (contents / "Info.plist").write_bytes(plistlib.dumps(information))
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
        str(ROOT / "mac/tests" / {
            "command-block": "TerminalCommandBlockSurfaceTests.swift",
            "command-navigation": "TerminalCommandNavigationSurfaceTests.swift",
            "copy-last-output": "TerminalCopyLastOutputSurfaceTests.swift",
            "paste-selection": "TerminalPasteSelectionSurfaceTests.swift",
        }[options.suite]),
        str(ROOT / "mac/tests/QuickTerminalOffscreen.swift"), "-o", str(binary),
    ]
    if options.source_shell_integration:
        arguments += [str(ROOT / "mac/zshell/TerminalCommandTaskShellIntegration.swift")]
    subprocess.run(arguments, cwd=ROOT, check=True)
    try:
        for backend in options.backend or ("alacritty", "ghostty"):
            home = temporary / backend
            (home / "fixture").mkdir(parents=True)
            (home / "tmp").mkdir()
            config = home / ".config/zshell-dev/config.toml"
            config.parent.mkdir(parents=True)
            config.write_text('ai.enabled = false\nquick-terminal.enabled = false\n'
                              'terminal.preserve-sessions = false\nterminal.restore-history = false\n')
            environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
            environment.update({
                "HOME": str(home), "CFFIXED_USER_HOME": str(home), "ZDOTDIR": str(home),
                "XDG_CONFIG_HOME": str(home / ".config"), "XDG_DATA_HOME": str(home / ".local/share"),
                "TMPDIR": str(home / "tmp") + "/", "ZSHELL_PTY_MUX_DIRECTORY": str(home / "pty-mux"),
                "ZSHELL_TEST_COMMAND_BLOCK_GUI": "1" if options.gui else "0",
                "ZSHELL_TEST_SOURCE_SHELL_INTEGRATION": "1" if options.source_shell_integration else "0",
            })
            if options.suite == "paste-selection" and options.gui:
                output = home / "stdout.log"
                errors = home / "stderr.log"
                command = ["/usr/bin/open", "-n", "-W", "--stdout", str(output), "--stderr", str(errors)]
                for key in ("HOME", "CFFIXED_USER_HOME", "ZDOTDIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME",
                            "TMPDIR", "ZSHELL_PTY_MUX_DIRECTORY", "ZSHELL_TEST_COMMAND_BLOCK_GUI"):
                    command += ["--env", f"{key}={environment[key]}"]
                command += ["--env", "ZSHELL_CLI_STATE=", "--env", "ZSHELL_CLI_TOKEN=",
                            str(contents.parent), "--args", str(home / "fixture"), backend]
                subprocess.run(command, cwd=ROOT, env=environment, check=True, timeout=120)
                text = output.read_text() if output.exists() else ""
                diagnostic = errors.read_text() if errors.exists() else ""
                print(text, end="", flush=True)
                print(diagnostic, end="", flush=True)
                if f"Paste Selection {backend}:" not in text or "checks passed" not in text:
                    raise RuntimeError(f"GUI Paste Selection failed for {backend}; stdout={output}; stderr={errors}")
            else:
                subprocess.run([str(binary), str(home / "fixture"), backend], cwd=ROOT,
                               env=environment, check=True, timeout=120)
    finally:
        subprocess.run(["/usr/bin/defaults", "delete", domain], stdout=subprocess.DEVNULL,
                       stderr=subprocess.DEVNULL, check=False)
