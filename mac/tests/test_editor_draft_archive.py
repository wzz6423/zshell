"""Exercise production draft archive quota eviction with subsecond file timestamps.

Run: python3 -B mac/tests/test_editor_draft_archive.py
Use --source-ref <commit> to reproduce the same cases against older production code.
No app build or visible windows are required. All files and binaries are temporary.
"""

import argparse
from pathlib import Path
import platform
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-ref")
    options = parser.parse_args()

    def source(path):
        if options.source_ref:
            return subprocess.check_output(
                ["git", "show", f"{options.source_ref}:{path}"], cwd=ROOT, text=True)
        return (ROOT / path).read_text()

    archive = source("mac/zshell/EditorDraftStore.swift")
    archive = archive[:archive.index("@MainActor\nfinal class EditorDraftStore:")]
    archive = archive.replace("import PierreDiffsSwift\n", "")
    editor = source("mac/zshell/SourceTextEditor.swift")
    editor = editor[editor.index("nonisolated struct EditorState:"):editor.index("/// Editor colors")]
    with tempfile.TemporaryDirectory(prefix="zshell-draft-archive-") as directory:
        temporary = Path(directory).resolve()
        production = temporary / "Archive.swift"
        production.write_text(archive + editor)
        save = temporary / "FileSaveCoordinator.swift"
        save.write_text(source("mac/zshell/FileSaveCoordinator.swift"))
        state = temporary / "PierreEditorState.swift"
        state.write_text(source("mac/Vendor/PierreDiffsSwift/Sources/PierreDiffsSwift/Types/PierreEditorState.swift"))
        binary = temporary / "draft-archive-tests"
        subprocess.run([
            "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-O",
            "-default-isolation", "MainActor", "-enable-upcoming-feature", "NonisolatedNonsendingByDefault",
            "-warnings-as-errors", "-target", f"{platform.machine()}-apple-macos15.6",
            "-module-cache-path", str(temporary / "ModuleCache"),
            str(production), str(save), str(state),
            str(ROOT / "mac/tests/EditorDraftArchiveTests.swift"), "-o", str(binary),
        ], cwd=ROOT, check=True, timeout=120)
        subprocess.run([str(binary), str(temporary / "fixtures")], cwd=ROOT, check=True, timeout=60)


if __name__ == "__main__":
    main()
