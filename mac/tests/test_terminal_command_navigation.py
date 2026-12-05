"""Check sequential command navigation against live-token and viewport fixtures."""

from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
with tempfile.TemporaryDirectory(prefix="zshell-command-navigation-tests-", dir="/tmp") as directory:
    temporary = Path(directory)
    binary = temporary / "navigation-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
        "-module-cache-path", str(temporary / "ModuleCache"),
        str(ROOT / "mac/zshell/TerminalCommandRecord.swift"),
        str(ROOT / "mac/zshell/TerminalCommandNavigation.swift"),
        str(ROOT / "mac/tests/TerminalCommandNavigationTests.swift"), "-o", str(binary),
    ], cwd=ROOT, check=True)
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=30)
