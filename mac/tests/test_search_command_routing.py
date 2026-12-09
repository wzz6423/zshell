"""Exercise unchanged production Find and file-search routing with a suspended read fixture.

python3 -B mac/tests/test_search_command_routing.py
"""

from pathlib import Path
import re
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def declaration(source, pattern, indent=""):
    match = re.search(rf"^{indent}{pattern}.*?^{indent}}}", source, re.MULTILINE | re.DOTALL)
    if match is None:
        raise AssertionError(f"Missing production declaration: {pattern}")
    return match[0] + "\n"


with tempfile.TemporaryDirectory(prefix="zshell-search-routing-", dir="/tmp") as directory:
    temporary = Path(directory)
    manager = (ROOT / "mac/zshell/TerminalManager.swift").read_text()
    sidebar = (ROOT / "mac/zshell/RightSidebarView.swift").read_text()
    routing = temporary / "Routing.swift"
    routing.write_text("import Foundation\n" + declaration(manager, r"enum FindAction\b")
                       + "@MainActor extension TerminalManager {\n"
                       + declaration(manager, r"func performFindAction\(", "    ") + "}\n"
                       + "@MainActor final class RightSidebarRouting {\n"
                       + "    let manager: TerminalManager\n"
                       + "    init(_ manager: TerminalManager) { self.manager = manager }\n"
                       + "    func open(_ match: FileContentSearchModel.Match) { openSearchResult(match) }\n"
                       + declaration(sidebar, r"private func openSearchResult\(", "    ") + "}\n")
    binary = temporary / "search-routing"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-warnings-as-errors",
        "-default-isolation", "MainActor", "-module-cache-path", str(temporary / "modules"),
        str(ROOT / "mac/tests/fixtures/SearchCommandSettingsFixture.swift"), str(routing),
        str(ROOT / "mac/tests/SearchCommandRoutingTests.swift"), "-o", str(binary),
    ], cwd=ROOT, check=True, timeout=60)
    subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=15)
