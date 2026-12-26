"""Exercise the production controller with retained-record boundary fixtures."""

from pathlib import Path
import subprocess
import tempfile
from command_settings_probe import command_settings_sources


ROOT = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix="zshell-copy-last-output-tests-", dir="/tmp") as directory:
    temporary = Path(directory)
    binary = temporary / "copy-tests"
    context = (ROOT / "mac/zshell/TerminalContextMenu.swift").read_text()
    command_block = temporary / "CommandBlockController.swift"
    command_block.write_text(context[:context.index("    static func handleRightClick(")]
                             + "}\n" + context[context.index("@MainActor\nprivate final class TerminalCommandBlockShortcutController:"):])
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-module-cache-path", str(temporary / "ModuleCache"),
        *command_settings_sources(temporary),
        str(ROOT / "mac/zshell/TerminalCommandRecord.swift"),
        str(ROOT / "mac/zshell/TerminalCopyLastOutputController.swift"),
        str(ROOT / "mac/zshell/TerminalCommandNavigation.swift"),
        str(ROOT / "mac/zshell/TerminalCommandNavigationController.swift"),
        str(ROOT / "mac/zshell/TerminalCommandBookmarks.swift"),
        str(ROOT / "mac/zshell/TerminalCommandBookmarkController.swift"),
        str(ROOT / "mac/zshell/ScrollEdgeMotion.swift"),
        str(ROOT / "mac/zshell/TerminalCopyMode.swift"),
        str(ROOT / "mac/zshell/TerminalReadOnlyController.swift"),
        str(command_block),
        str(ROOT / "mac/tests/TerminalCommandSettingsFixtures.swift"),
        str(ROOT / "mac/tests/TerminalCopyLastOutputTests.swift"), "-o", str(binary),
    ], cwd=ROOT, check=True)
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=30)
