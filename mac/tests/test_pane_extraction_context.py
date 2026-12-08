"""Exercise pane extraction and directory context without starting terminals.

Run: python3 -B mac/tests/test_pane_extraction_context.py [--source-ref <git-ref>]
Compiles the complete production pane model and the project's extraction,
selection and tab-observation methods. Binaries and module caches are temporary.
"""

import argparse
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def method(source, marker):
    start = source.index(marker)
    return source[start:source.index("\n    }", start) + len("\n    }")]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-ref", help="Compile production sources from this revision")
    options = parser.parse_args()

    def read_source(path):
        if options.source_ref:
            return subprocess.check_output(
                ["git", "show", f"{options.source_ref}:{path}"], cwd=ROOT, text=True,
            )
        return (ROOT / path).read_text()

    project = read_source("mac/zshell/Project.swift")
    methods = "\n".join(method(project, marker) for marker in (
        "    var selectedSession: TerminalSession? {",
        "    @discardableResult\n    func register(_ tab: PaneTab) -> PaneTab {",
        "    @discardableResult\n    func extractPaneAsAdjacentTab(",
    ))
    with tempfile.TemporaryDirectory(prefix="zshell-pane-context-", dir="/tmp") as directory:
        temporary = Path(directory)
        pane_source = temporary / "Panes.swift"
        pane_source.write_text(read_source("mac/zshell/Panes.swift"))
        project_source = temporary / "Project.swift"
        project_source.write_text("import Combine\nimport Foundation\nextension Project {\n" + methods + "\n}\n")
        binary = temporary / "pane-context-tests"
        subprocess.run([
            "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
            "-default-isolation", "MainActor", "-warnings-as-errors",
            "-module-cache-path", str(temporary / "ModuleCache"),
            str(pane_source), str(project_source),
            str(ROOT / "mac/tests/PaneExtractionContextTests.swift"), "-o", str(binary),
        ], cwd=ROOT, check=True, timeout=60)
        subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=15)


if __name__ == "__main__":
    main()
