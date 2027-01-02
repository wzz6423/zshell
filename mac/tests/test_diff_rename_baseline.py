"""Exercise retained rename diff tabs after real Git index mutations.

python3 -B mac/tests/test_diff_rename_baseline.py
python3 -B mac/tests/test_diff_rename_baseline.py --source-ref 429e371
python3 -B mac/tests/test_diff_rename_baseline.py --derived-data /path/to/DerivedData

The production reload method, content readers, status parser and review store run
against disposable repositories. Only the surrounding UI is stubbed. The probe
also checks that ordinary and historical tabs do not add a status process.
All binaries, module caches, preferences and repositories are temporary.
"""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import tempfile

sys.dont_write_bytecode = True
from swift_test_source import extract_enum
from test_file_tree_background import built_app_arguments, compiler_arguments

ROOT = Path(__file__).resolve().parents[2]


def between(source, start, end):
    return source[source.index(start):source.index(end)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--source-ref", help="Run the same assertions against an earlier revision")
    mode.add_argument("--derived-data", type=Path, help="Run the assertions against a built Debug app")
    options = parser.parse_args()

    def source(path):
        return (subprocess.check_output(["git", "show", f"{options.source_ref}:{path}"],
                                        cwd=ROOT, text=True)
                if options.source_ref else (ROOT / path).read_text())

    diff = source("mac/zshell/DiffViewerView.swift")
    model = source("mac/zshell/GitStatusModel.swift")
    review = source("mac/zshell/DiffReview.swift")
    reload = between(diff, "    func reload(force:", "    // Git distinguishes canonically equivalent text")
    readers = between(diff, "    private nonisolated enum GitContent", "\n}\n\n/// Font handling for the diff web view")
    definitions = between(review, "enum DiffReviewLayer:", "enum DiffReviewFingerprint")
    definitions += extract_enum(review, "DiffReviewFingerprint")
    definitions += between(review, "@MainActor\nfinal class DiffReviewStore:", "@MainActor\nfinal class DiffReviewButton:")
    runner = between(model, "    nonisolated static func runGit(", "    /// Runs Git over SSH")
    runner = runner.replace("        let result = GitCommandRunner.runData(",
                            """        DiffGitCommands.shared.record(args)
        if args.contains("status"), DiffGitCommands.shared.failStatusIfRequested() {
            return (-2, "", "fixture status timeout")
        }
        let result = GitCommandRunner.runData(""", 1)
    definitions += "\nnonisolated enum GitStatusModel {\n" + runner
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
        var fileID = "", oldContent = "", newContent = ""
        var oldFileName: String?
        var canEdit = false
    }
    nonisolated struct TreeComparison { let before: String; let after: String }
    nonisolated struct ImageComparison: Equatable, Sendable {
        let beforeData: Data?; let afterData: Data?
    }
    private nonisolated static let maxBytes = 5 << 20
    let repoRoot: String
    let path: String
    let staged: Bool
    var untracked: Bool
    var origPath: String?
    var commitHash: String?
    var stashReference: String?
    var treeComparison: TreeComparison?
    var web = Web()
    var webHostView: NSView?
    var isRestoringDraft = false, isEditing = false, isDirty = false
    var isLoading = false, isUnmerged = false, isEditable = false
    var reloadGeneration: UInt = 0
    var savedNewContent = "", editedNewContent = ""
    var error: String?, saveError: String?
    var hunkSet: GitFileHunkSet?
    var hunks: [GitDiffHunk] = []
    var selectedHunkIndex = 0
    var hunkActionError: String?
    var reviewSnapshot: DiffReviewSnapshot?
    var imageComparison: ImageComparison?
    var saveBaseline: FileSaveSnapshot?
    var hasTextChanges: Bool { !(web.oldContent as NSString).isEqual(to: web.newContent) }
    init(root: String, path: String, original: String? = nil, staged: Bool = false, untracked: Bool = false,
         commitHash: String? = nil, treeComparison: TreeComparison? = nil) {
        repoRoot = root; self.path = path; origPath = original
        self.staged = staged; self.untracked = untracked
        self.commitHash = commitHash; self.treeComparison = treeComparison
        web.fileID = path
    }
    func discardDraftBackup() {}
"""
    with tempfile.TemporaryDirectory(prefix="zshell-diff-rename-") as directory:
        temporary = Path(directory)
        generated = temporary / "Production.swift"
        generated.write_text("import AppKit\nimport Combine\nimport CryptoKit\nimport Darwin\n"
                             "import Foundation\nimport UniformTypeIdentifiers\n"
                             + definitions + scaffold + reload + readers + "\n}\n")
        sources = []
        for name in ("GitProxy", "GitCommandRunner", "GitHunkPatch", "FileSaveCoordinator", "AgentTurnReview"):
            path = temporary / f"{name}.swift"
            path.write_text(source(f"mac/zshell/{name}.swift"))
            sources.append(str(path))
        binary = temporary / "probe"
        if options.derived_data:
            app = options.derived_data.resolve() / "Build/Products/Debug/zshell Debug.app"
            command = compiler_arguments(temporary) + ["-D", "ZSHELL_DIFF_RENAME_BUILT_APP"] + built_app_arguments(app)
        else:
            command = compiler_arguments(temporary) + sources + [str(generated)]
        subprocess.run(command + [str(ROOT / "mac/tests/DiffRenameBaselineTests.swift"), "-o", str(binary)],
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
