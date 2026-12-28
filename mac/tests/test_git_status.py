"""Exercise GitStatusModel's porcelain parser with a real duplicate-path repository.

Run: python3 mac/tests/test_git_status.py
Only the standard library, git, and swiftc are required.
"""
from pathlib import Path
import subprocess
import tempfile
import unittest

SOURCE = Path(__file__).resolve().parents[1] / "zshell/GitStatusModel.swift"
REVIEW_SOURCE = Path(__file__).resolve().parents[1] / "zshell/DiffReview.swift"
DUPLICATE_PATH = "duplicate status.txt"


class GitStatusParserTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory(prefix="zshell-git-status-test-")
        cls.addClassCleanup(cls.build.cleanup)
        source = SOURCE.read_text()
        entry = source[
            source.index("    nonisolated struct Entry: Identifiable"):
            source.index("    /// Compact Explorer-style decoration")
        ]
        result = source[
            source.index("    nonisolated struct StatusResult:"):
            source.index("    /// Runs Git while draining stdout")
        ]
        parser = source[
            source.index("    /// Parses NUL-delimited porcelain v2."):
            source.index("    nonisolated static func parseWorktrees(")
        ]
        # #67's review wiring reaches into the parsed slices: Entry carries a
        # reviewSnapshot helper over DiffReview's value types and StatusResult
        # keys ReviewFingerprints by path. Pull in exactly those definitions so
        # the harness keeps compiling against the current sources.
        review_types = REVIEW_SOURCE.read_text()[
            REVIEW_SOURCE.read_text().index("enum DiffReviewLayer"):
            REVIEW_SOURCE.read_text().index("enum DiffReviewFingerprint")
        ]
        review_fingerprints = source[
            source.index("    nonisolated struct ReviewFingerprints"):
            source.index("    nonisolated struct StatusResult:")
        ]
        helper = Path(cls.build.name) / "main.swift"
        helper.write_text(
            "import Foundation\n"
            "import CryptoKit\n"
            "struct Worktree: Equatable, Sendable {}\n"
            "struct RecentCommit: Equatable, Sendable {}\n"
            "struct StashEntry: Equatable, Sendable {}\n"
            + review_types + "\n"
            "struct GitStatusModel {\n"
            + review_fingerprints + entry + result + parser
            + "}\n"
            + "let data = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))\n"
            + "let output = String(decoding: data, as: UTF8.self)\n"
            + "let entries = GitStatusModel.parseStatus(output).entries\n"
            + "precondition(entries.count == 1, \"duplicate path was not collapsed\")\n"
            + "let entry = entries[0]\n"
            + "precondition(entry.path == CommandLine.arguments[2], \"unexpected path\")\n"
            + "precondition(entry.staged == \"D\" && entry.unstaged == \".\", "
            + "\"first staged deletion did not win\")\n"
            + "let byPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path, $0.staged) })\n"
            + "precondition(byPath.count == 1, \"entries are not safe to key by path\")\n"
            + "print(\"Git status parser: 4 passed, 0 failed\")\n"
        )
        cls.helper = Path(cls.build.name) / "git-status-parser"
        subprocess.run(["swiftc", str(helper), "-o", str(cls.helper)], check=True)

    def test_staged_deletion_and_untracked_share_one_path(self):
        with tempfile.TemporaryDirectory(prefix="zshell-git-fixture-") as temp:
            repo = Path(temp)
            self.git(repo, "init", "-q")
            self.git(repo, "config", "user.name", "Regression Test")
            self.git(repo, "config", "user.email", "regression@example.invalid")
            (repo / DUPLICATE_PATH).write_text("tracked\n")
            self.git(repo, "add", "--", DUPLICATE_PATH)
            self.git(repo, "commit", "-qm", "fixture")
            self.git(repo, "rm", "--cached", "-q", "--", DUPLICATE_PATH)

            status = subprocess.check_output([
                "/usr/bin/git", "status", "--porcelain=v2", "--branch", "-z",
                "--untracked-files=all", "--ignored=matching",
            ], cwd=repo)
            records = [record for record in status.split(b"\0") if record]
            path = DUPLICATE_PATH.encode()
            matching = [record for record in records if record.endswith(path)]
            self.assertEqual(len(matching), 2)
            self.assertTrue(matching[0].startswith(b"1 D."))
            self.assertEqual(matching[1], b"? " + path)

            status_file = repo / "status.bin"
            status_file.write_bytes(status)
            run = subprocess.run(
                [str(self.helper), str(status_file), DUPLICATE_PATH],
                check=True, capture_output=True, text=True,
            )
            self.assertIn("4 passed, 0 failed", run.stdout)

    @staticmethod
    def git(repo, *args):
        subprocess.run(["/usr/bin/git", *args], cwd=repo, check=True)


class GitDecorationPathTests(unittest.TestCase):
    def test_posix_paths_keep_literal_backslashes(self):
        source = SOURCE.read_text()
        decoration = source[source.index("    nonisolated enum FileDecoration:"):
                            source.index("    nonisolated struct RecentCommit:")]
        method = source[source.index("    func fileDecoration(for absolutePath:"):
                        source.index("    // MARK: - Remote projects")]
        with tempfile.TemporaryDirectory(prefix="zshell-git-paths-") as temporary:
            script = Path(temporary) / "main.swift"
            script.write_text("import Foundation\n" + r'''
struct GitStatusModel {
    var isRepo = true
    var topLevel: String
    var fileDecorations: [String: FileDecoration]
    var ignoredPaths: Set<String> = []
    private var directoryDecorations: [String: FileDecoration]

    init(topLevel: String, fileDecorations: [String: FileDecoration], ignoredPaths: Set<String> = []) {
        self.topLevel = topLevel
        self.fileDecorations = fileDecorations
        self.ignoredPaths = ignoredPaths
        self.directoryDecorations = Self.directoryDecorations(for: fileDecorations)
    }
''' + decoration + method + "}\n" + r'''
let model = GitStatusModel(topLevel: "/repo",
    fileDecorations: [#"literal\file.txt"#: .modified, "sub/file.txt": .added])
precondition(model.fileDecoration(for: #"/repo/literal\file.txt"#, isDirectory: false) == .modified)
precondition(model.fileDecoration(for: "/repo/literal/file.txt", isDirectory: false) == nil)
precondition(model.fileDecoration(for: "/repo/sub", isDirectory: true) == .added)
precondition(model.fileDecoration(for: #"/repo-other/literal\file.txt"#, isDirectory: false) == nil)
for leading in ["\u{0301}", "\u{0903}", "\u{200D}", "\u{FE0F}"] {
    let modified = leading + "modified.txt"
    let ignored = leading + "ignored.txt"
    let changed = GitStatusModel(topLevel: "/repo", fileDecorations: [modified: .modified], ignoredPaths: [ignored])
    precondition(changed.fileDecoration(for: "/repo/" + modified, isDirectory: false) == .modified,
        "Combining filename lost its repository prefix: \(modified.debugDescription)")
    precondition(changed.fileDecoration(for: "/repo/" + ignored, isDirectory: false) == .ignored)
    precondition(changed.fileDecoration(for: "/repo-other/" + modified, isDirectory: false) == nil)
}
// POSIX separators remain slashes when adjacent scalars form one grapheme.
for prepend in ["", "\u{0600}", "\u{0605}", "\u{06DD}", "\u{070F}", "\u{110BD}"] {
    let directory = "dir" + prepend
    for child in ["child.txt", "\u{0301}child.txt", "\u{0301}/nested.txt"] {
        let path = directory + "/" + child
        let changed = GitStatusModel(topLevel: "/repo", fileDecorations: [path: .modified])
        precondition(changed.fileDecoration(for: "/repo/" + directory, isDirectory: true) == .modified,
            "Directory status missed a scalar slash: \(path.debugDescription)")
        precondition(changed.fileDecoration(for: "/repo/" + path, isDirectory: false) == .modified)
        let ignored = GitStatusModel(topLevel: "/repo", fileDecorations: [:], ignoredPaths: [directory + "/"])
        precondition(ignored.fileDecoration(for: "/repo/" + directory, isDirectory: true) == .ignored)
        precondition(ignored.fileDecoration(for: "/repo/" + path, isDirectory: false) == .ignored,
            "Ignored ancestor missed a scalar slash: \(path.debugDescription)")
        precondition(ignored.fileDecoration(for: "/repo/" + directory + "-other/" + child, isDirectory: false) == nil)
    }
}
print("Git path decorations: 4 passed, 0 failed")
print("Unicode scalar separators: 18 path cases passed")
''')
            binary = Path(temporary) / "git-path-decorations"
            subprocess.run(["swiftc", str(script), "-o", str(binary)], check=True)
            result = subprocess.run([str(binary)], capture_output=True, text=True, check=True)
            self.assertIn("4 passed, 0 failed", result.stdout)
            self.assertIn("18 path cases passed", result.stdout)

    def test_directory_index_matches_scan_and_reports_query_cost(self):
        source = SOURCE.read_text()
        decoration = source[source.index("    nonisolated enum FileDecoration:"):
                            source.index("    nonisolated struct RecentCommit:")]
        method = source[source.index("    func fileDecoration(for absolutePath:"):
                        source.index("    // MARK: - Remote projects")]
        with tempfile.TemporaryDirectory(prefix="zshell-git-decoration-index-") as temporary:
            script = Path(temporary) / "main.swift"
            script.write_text("import Foundation\n" + r'''
struct GitStatusModel {
    var isRepo = true
    var topLevel = "/repo"
    var fileDecorations: [String: FileDecoration]
    var ignoredPaths: Set<String>
    private var directoryDecorations: [String: FileDecoration]

    init(_ files: [String: FileDecoration], ignored: Set<String>) {
        fileDecorations = files
        ignoredPaths = ignored
        directoryDecorations = Self.directoryDecorations(for: files)
    }

    // Keep the previous scan as an independent oracle and a comparable workload.
    func scannedDecoration(for relative: String, isDirectory: Bool) -> FileDecoration? {
        if let value = fileDecorations[relative] { return value }
        if ignoredPaths.contains(where: { ignored in
            if ignored.hasSuffix("/") {
                let path = String(ignored.dropLast())
                return relative == path || relative.hasPrefix(path + "/")
            }
            return relative == ignored
        }) { return .ignored }
        guard isDirectory, !relative.isEmpty else { return nil }
        return fileDecorations.filter { $0.key.hasPrefix(relative + "/") }.map(\.value)
            .max { $0.directoryPriority < $1.directoryPriority }
    }
''' + decoration + method + "}\n" + r'''
var files: [String: GitStatusModel.FileDecoration] = [:]
let states: [GitStatusModel.FileDecoration] = [.modified, .added, .untracked, .deleted, .renamed, .copied, .conflict]
for folder in 0 ..< 400 {
    for file in 0 ..< 25 { files["dir\(folder)/nested/file\(file)"] = states[(folder + file) % states.count] }
}
files["literal\\name/leaf"] = .added
files["direct"] = .renamed
files["direct/child"] = .conflict
files["ignored/changed"] = .modified
files["ignored/changed/deep"] = .conflict
let ignored: Set<String> = ["ignored/", "single.txt", "literal\\ignored/", "dir1/nested/file0"]
let buildStart = Date()
let model = GitStatusModel(files, ignored: ignored)
let buildElapsed = Date().timeIntervalSince(buildStart)
let edgePaths = ["", "direct", "direct/child", "ignored", "ignored/changed", "ignored/missing",
    "single.txt", "single.txt/child", "literal\\name", "literal/name", "literal\\ignored/child",
    "dir1", "dir1/nested", "dir1/nested/file0", "dir10", "absent"]
for path in edgePaths + Array(files.keys) {
    for isDirectory in [false, true] {
        precondition(model.fileDecoration(for: "/repo/" + path, isDirectory: isDirectory)
            == model.scannedDecoration(for: path, isDirectory: isDirectory), "Decoration mismatch: \(path)")
    }
}
precondition(model.fileDecoration(for: "/repo-other/dir1", isDirectory: true) == nil)
var outsideRepository = model
outsideRepository.isRepo = false
precondition(outsideRepository.fileDecoration(for: "/repo/dir1", isDirectory: true) == nil)
let empty = GitStatusModel([:], ignored: [])
precondition(empty.fileDecoration(for: "/repo/dir1", isDirectory: true) == nil)
var checksum = 0
let scanStart = Date()
for _ in 0 ..< 4 {
    for folder in 0 ..< 400 { checksum += model.scannedDecoration(for: "dir\(folder)", isDirectory: true)!.directoryPriority }
}
let scanElapsed = Date().timeIntervalSince(scanStart)
let indexStart = Date()
for _ in 0 ..< 4 {
    for folder in 0 ..< 400 { checksum += model.fileDecoration(for: "/repo/dir\(folder)", isDirectory: true)!.directoryPriority }
}
let indexElapsed = Date().timeIntervalSince(indexStart)
precondition(checksum == 25_600)
print("Directory index: \(files.count) paths, 1600 queries; scan \(scanElapsed)s, indexed \(indexElapsed)s, build \(buildElapsed)s; parity passed")
''')
            binary = Path(temporary) / "git-decoration-index"
            subprocess.run(["swiftc", "-O", str(script), "-o", str(binary)], check=True)
            result = subprocess.run([str(binary)], capture_output=True, text=True, check=True, timeout=30)
            self.assertIn("parity passed", result.stdout)
            print(result.stdout.strip())


if __name__ == "__main__":
    unittest.main(verbosity=2)
