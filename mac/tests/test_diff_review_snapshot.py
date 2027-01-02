"""Exercise the production diff loader and review store during concurrent writes.

python3 -B mac/tests/test_diff_review_snapshot.py
python3 -B mac/tests/test_diff_review_snapshot.py --source-ref b291210

The probe compiles the complete reload method and its real content/fingerprint
readers. Only the surrounding UI is stubbed. A temporary source copy pauses after
the displayed contents are read, while another thread writes real bytes or stages
them with Git. No production test hook, app build, or visible window is required.
"""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from swift_test_source import extract_enum
from test_file_tree_background import compiler_arguments

ROOT = Path(__file__).resolve().parents[2]


def between(source, start, end):
    return source[source.index(start):source.index(end)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--source-ref", help="Run the same assertions against an earlier revision")
    options = parser.parse_args()

    def source(path):
        return (subprocess.check_output(["git", "show", f"{options.source_ref}:{path}"],
                                        cwd=ROOT, text=True)
                if options.source_ref else (ROOT / path).read_text())

    diff = source("mac/zshell/DiffViewerView.swift")
    reload_end = (
        "    // Git distinguishes canonically equivalent text"
        if "    // Git distinguishes canonically equivalent text" in diff
        else "    /// Refreshes a live diff"
    )
    reload = between(diff, "    func reload(force:", reload_end)
    has_hunks = "GitHunkPatch." in reload
    boundary = "                let editable =\n"
    if reload.count(boundary) != 1:
        raise SystemExit("Expected exactly one diff content-read boundary")
    reload = reload.replace(boundary, "                DiffReviewWriteBarrier.shared.pauseAfterRead()\n" + boundary)
    before = "                let old: GitContent\n"
    if reload.count(before) != 1:
        raise SystemExit("Expected exactly one diff before-content boundary")
    reload = reload.replace(before, "                DiffReviewWriteBarrier.beforeRead.pauseAfterRead()\n" + before)
    if "DiffReviewFingerprint.matchingContents(" not in reload:
        reload = reload.replace("                return (\n", "                DiffReviewWriteBarrier.afterFingerprint.pauseAfterRead()\n                return (\n", 1)
    readers = between(diff, "    private nonisolated enum GitContent", "\n}\n\n/// Font handling for the diff web view")
    model = source("mac/zshell/GitStatusModel.swift")
    review = source("mac/zshell/DiffReview.swift")
    definitions = between(review, "enum DiffReviewLayer:", "enum DiffReviewFingerprint")
    definitions += extract_enum(review, "DiffReviewFingerprint")
    if "DiffReviewFingerprint.matchingContents(" in reload:
        definitions = definitions.replace("        let oldPath = originalPath ?? path\n",
            "        DiffReviewWriteBarrier.afterFingerprint.pauseAfterRead()\n        let oldPath = originalPath ?? path\n")
    definitions += between(review, "@MainActor\nfinal class DiffReviewStore:", "@MainActor\nfinal class DiffReviewButton:")
    definitions += "\nnonisolated enum GitStatusModel {\n" + between(
        model, "    nonisolated static func runGit(", "    /// Runs Git over SSH")
    definitions += between(model, "    nonisolated struct Entry:", "    /// Compact Explorer-style decoration")
    definitions += """
    struct StatusResult {
        var entries: [Entry] = []
        var ignoredPaths: Set<String> = []
        var hasHead = false
        var headOID: String?, branch: String?, upstream: String?
        var ahead = 0, behind = 0
    }
"""
    definitions += between(model, "    /// Parses NUL-delimited porcelain v2.", "    nonisolated static func parseWorktrees(") + "}\n"
    definitions += between(diff, "private nonisolated final class DiffPipeData:", "/// Lightweight UI state")
    scaffold = """
@MainActor final class DiffWebHostingView: NSView {
    func clearReviewSelection() {}
}
@MainActor final class DiffTab {
    struct Web {
        var fileID = "file.txt", oldContent = "", newContent = ""
        var oldFileName: String?
        var canEdit = false
    }
    nonisolated struct TreeComparison { let before: String; let after: String }
    nonisolated struct ImageComparison: Equatable, Sendable {
        let beforeData: Data?; let afterData: Data?
    }
    private nonisolated static let maxBytes = 5 << 20
    let repoRoot: String
    let path = "file.txt"
    let staged: Bool
    var untracked: Bool
    let origPath: String?
    var commitHash: String?
    var treeComparison: TreeComparison?
    var web = Web()
    var webHostView: NSView?
    var isRestoringDraft = false, isEditing = false, isDirty = false
    var isLoading = false, isUnmerged = false, isEditable = false
    var reloadGeneration: UInt = 0
    var savedNewContent = "", editedNewContent = ""
    var error: String?, saveError: String?
    var reviewSnapshot: DiffReviewSnapshot?
    var imageComparison: ImageComparison?
    var saveBaseline: FileSaveSnapshot?
""" + ("""    var stashReference: String?
    var hunkSet: GitFileHunkSet?
    var hunks: [GitDiffHunk] = []
    var selectedHunkIndex = 0
    var hunkActionError: String?
    var hasTextChanges: Bool { !(web.oldContent as NSString).isEqual(to: web.newContent) }
""" if has_hunks else "") + """    init(root: String, staged: Bool, untracked: Bool, originalPath: String? = nil) {
        repoRoot = root; self.staged = staged; self.untracked = untracked; origPath = originalPath
    }
    func discardDraftBackup() {}
"""
    with tempfile.TemporaryDirectory(prefix="zshell-diff-review-snapshot-") as directory:
        temporary = Path(directory)
        generated = temporary / "Production.swift"
        generated.write_text("import AppKit\nimport Combine\nimport CryptoKit\nimport Darwin\n"
                             "import Foundation\nimport UniformTypeIdentifiers\n"
                             + definitions + scaffold + reload + readers + "\n}\n")
        sources = []
        source_names = (
            ("GitProxy", "GitCommandRunner", "GitHunkPatch", "FileSaveCoordinator", "AgentTurnReview")
            if has_hunks
            else ("GitProxy", "GitCommandRunner", "FileSaveCoordinator", "AgentTurnReview")
        )
        for name in source_names:
            path = temporary / f"{name}.swift"
            path.write_text(source(f"mac/zshell/{name}.swift"))
            sources.append(str(path))
        binary = temporary / "probe"
        flags = ["-D", "CAPTURED_CONTENT_REVIEW"] if "DiffReviewFingerprint.matchingContents(" in reload else []
        subprocess.run(compiler_arguments(temporary) + flags + sources + [str(generated),
                       str(ROOT / "mac/tests/DiffReviewSnapshotTests.swift"), "-o", str(binary)],
                       cwd=ROOT, check=True, timeout=120)
        home = temporary / "home"
        home.mkdir()
        environment = {key: value for key, value in os.environ.items() if not key.startswith("ZSHELL_")}
        environment.update(HOME=str(home), CFFIXED_USER_HOME=str(home),
                           GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL="/dev/null")
        result = subprocess.run([str(binary), str(temporary / "fixtures")],
                                cwd=ROOT, env=environment, timeout=60)
    raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
