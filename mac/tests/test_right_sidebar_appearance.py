"""Resolve the production sidebar's layer colors under an opposite drawing appearance.

Needs macOS and Xcode's Swift compiler. App services and the palette are replaced
with small fixtures; the AppKit container, dynamic-color resolution and view
attachment are real. The executable and compiler cache are temporary.
"""

import argparse
from pathlib import Path
import subprocess
import tempfile

from test_file_tree_background import compiler_arguments


ROOT = Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-ref", help="Check the sidebar container at this Git ref")
    options = parser.parse_args()
    path = "mac/zshell/RightSidebarView.swift"
    if options.source_ref:
        source = subprocess.check_output(["git", "show", f"{options.source_ref}:{path}"], cwd=ROOT).decode()
    else:
        source = (ROOT / path).read_text()
    container = source[source.index("final class RightPanelContainer:"):source.index("private struct RightSidebarDivider:")]

    with tempfile.TemporaryDirectory(prefix="zshell-sidebar-appearance-") as directory:
        temporary = Path(directory)
        production = temporary / "RightPanelContainer.swift"
        production.write_text("import AppKit\n\n" + container)
        binary = temporary / "sidebar-appearance"
        command = compiler_arguments(temporary) + [
            str(production), str(ROOT / "mac/tests/RightSidebarAppearanceTests.swift"), "-o", str(binary),
        ]
        subprocess.run(command, cwd=ROOT, check=True, timeout=120)
        subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=30)


if __name__ == "__main__":
    main()
