import AppKit
import Darwin
import Foundation

#if ZSHELL_DIFF_RENAME_BUILT_APP
    @testable import zshell
#endif

nonisolated final class DiffGitCommands: @unchecked Sendable {
    static let shared = DiffGitCommands()
    private let lock = NSLock()
    private var commands: [[String]] = []
    private var statusFailureRequested = false

    func record(_ arguments: [String]) {
        lock.lock()
        commands.append(arguments)
        lock.unlock()
    }

    func take() -> [[String]] {
        lock.lock()
        defer { lock.unlock() }
        defer { commands.removeAll() }
        return commands
    }

    func failNextStatus() {
        lock.lock()
        statusFailureRequested = true
        lock.unlock()
    }

    func failStatusIfRequested() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        defer { statusFailureRequested = false }
        return statusFailureRequested
    }
}

@main struct DiffRenameBaselineTests {
    @MainActor private static var failures = 0
    @MainActor private static var checks = 0
    private nonisolated static let base = (0 ..< 40).map { "base line \($0)\n" }.joined()
    private nonisolated static let edited = base + "worktree edit\n"

    @MainActor private static func check(_ passed: Bool, _ name: String) {
        checks += 1
        if !passed {
            failures += 1
            print("FAIL \(name)")
        }
    }

    @MainActor private static func tab(
        root: String, path: String, original: String? = nil, staged: Bool = false, untracked: Bool = false,
        commitHash: String? = nil, treeComparison: DiffTab.TreeComparison? = nil
    ) -> DiffTab {
        #if ZSHELL_DIFF_RENAME_BUILT_APP
            return DiffTab(
                repoRoot: root, path: path, staged: staged, untracked: untracked, origPath: original,
                commitHash: commitHash, treeComparison: treeComparison)
        #else
            return DiffTab(
                root: root, path: path, original: original, staged: staged, untracked: untracked,
                commitHash: commitHash, treeComparison: treeComparison)
        #endif
    }

    private nonisolated static func git(_ arguments: [String], in root: URL) throws -> String {
        let result = GitCommandRunner.runData(arguments, in: root.path)
        guard result.status == 0 else {
            throw NSError(
                domain: "DiffRenameBaselineTests", code: Int(result.status),
                userInfo: [NSLocalizedDescriptionKey: result.stderr])
        }
        return String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private nonisolated static func repository(_ root: URL, name: String, original: String, content: Data) throws -> URL {
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try git(["init", "-q", "--initial-branch=main"], in: directory)
        _ = try git(["config", "user.name", "Fixture"], in: directory)
        _ = try git(["config", "user.email", "fixture@example.invalid"], in: directory)
        _ = try git(["config", "core.autocrlf", "false"], in: directory)
        try content.write(to: directory.appendingPathComponent(original))
        _ = try git(["--literal-pathspecs", "add", "--", original], in: directory)
        _ = try git(["commit", "-qm", "base"], in: directory)
        return directory
    }

    @MainActor private static func load(_ tab: DiffTab) async throws -> [[String]] {
        _ = DiffGitCommands.shared.take()
        tab.reload()
        for _ in 0 ..< 1000 {
            if !tab.isLoading { return DiffGitCommands.shared.take() }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "DiffRenameBaselineTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Diff load did not finish"])
    }

    @MainActor private static func expect(
        _ tab: DiffTab, old: String, new: String, original: String?, name: String,
        statusProcesses: Int? = nil
    ) async throws {
        #if ZSHELL_DIFF_RENAME_BUILT_APP
            _ = try await load(tab)
        #else
            let commands = try await load(tab)
        #endif
        check(tab.error == nil, "\(name): no read error")
        check(tab.web.oldContent == old, "\(name): current before content")
        check(tab.web.newContent == new, "\(name): current after content")
        check(tab.web.oldFileName == original, "\(name): current before filename")
        #if !ZSHELL_DIFF_RENAME_BUILT_APP
            if let statusProcesses {
                check(commands.filter { $0.contains("status") }.count == statusProcesses, "\(name): bounded status processes")
            }
            if tab.untracked, tab.origPath == nil {
                check(!commands.contains { $0.contains("status") && $0.last != tab.path }, "\(name): no repository-wide status")
            }
        #endif
    }

    @MainActor private static func retainedUntracked(root: URL, hasHead: Bool) async throws {
        let name = hasHead ? "untracked" : "unborn-untracked"
        let original = "source.txt", path = "new.txt"
        let directory: URL
        if hasHead {
            directory = try repository(root, name: name, original: original, content: Data(base.utf8))
        } else {
            directory = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            _ = try git(["init", "-q", "--initial-branch=main"], in: directory)
        }
        let file = directory.appendingPathComponent(path)
        try Data(base.utf8).write(to: file)
        let tab = tab(root: directory.path, path: path, untracked: true)
        try await expect(tab, old: "", new: base, original: nil, name: name)
        check(tab.reviewSnapshot != nil, "\(name): untracked file can be reviewed")

        _ = try git(["add", "--", path], in: directory)
        try Data(edited.utf8).write(to: file)
        try await expect(tab, old: base, new: edited, original: nil, name: "\(name)-edited")
        _ = try git(["add", "--", path], in: directory)
        try await expect(tab, old: edited, new: edited, original: nil, name: "\(name)-staged")
        check(tab.reviewSnapshot == nil, "\(name): fully staged file has no worktree review")
        try FileManager.default.removeItem(at: file)
        try await expect(tab, old: edited, new: "", original: nil, name: "\(name)-deleted")
        check(tab.reviewSnapshot != nil, "\(name): worktree deletion can be reviewed")

        guard hasHead else { return }
        try FileManager.default.moveItem(at: directory.appendingPathComponent(original), to: file)
        _ = try git(["add", "--", original, path], in: directory)
        try await expect(tab, old: base, new: base, original: nil, name: "\(name)-staged-rename")
        _ = try git(["commit", "-qm", "rename"], in: directory)
        _ = try git(["rm", "-q", "--", path], in: directory)
        try Data(edited.utf8).write(to: file)
        try await expect(tab, old: "", new: edited, original: nil, name: "\(name)-recreated")
    }

    @MainActor private static func retainedRename(root: URL, name: String, original: String, path: String) async throws {
        let directory = try repository(root, name: name, original: original, content: Data(base.utf8))
        try FileManager.default.moveItem(at: directory.appendingPathComponent(original), to: directory.appendingPathComponent(path))
        let renamed = base + "rename edit\n"
        try Data(renamed.utf8).write(to: directory.appendingPathComponent(path))
        _ = try git(["--literal-pathspecs", "add", "-N", "--", path], in: directory)
        let status = try git(["--literal-pathspecs", "status", "--porcelain=v2", "-z", "--", path, original], in: directory)
        check(status.hasPrefix("2 .R "), "\(name): fixture starts with a worktree rename")
        let tab = tab(root: directory.path, path: path, original: original)
        try await expect(tab, old: base, new: renamed, original: original, name: "\(name)-worktree", statusProcesses: 1)

        _ = try git(["--literal-pathspecs", "add", "--", path, original], in: directory)
        try await expect(tab, old: renamed, new: renamed, original: nil, name: "\(name)-staged")
        try Data(edited.utf8).write(to: directory.appendingPathComponent(path))
        try await expect(tab, old: renamed, new: edited, original: nil, name: "\(name)-edited")

        _ = try git(["--literal-pathspecs", "reset", "-q", "HEAD", "--", path, original], in: directory)
        try await expect(tab, old: "", new: edited, original: nil, name: "\(name)-untracked")

        _ = try git(["--literal-pathspecs", "add", "-N", "--", path], in: directory)
        try await expect(tab, old: base, new: edited, original: original, name: "\(name)-renamed-again")
        _ = try git(["--literal-pathspecs", "add", "--", path, original], in: directory)
        try await expect(tab, old: edited, new: edited, original: nil, name: "\(name)-restaged")
        _ = try git(["commit", "-qm", "rename"], in: directory)
        try await expect(tab, old: edited, new: edited, original: nil, name: "\(name)-committed")

        try Data("unrelated replacement\n".utf8).write(to: directory.appendingPathComponent(original))
        _ = try git(["--literal-pathspecs", "add", "--", original], in: directory)
        try await expect(tab, old: edited, new: edited, original: nil, name: "\(name)-reused-source")
        check(tab.origPath == original, "\(name): retained metadata still permits a later worktree rename")
        _ = try git(["--literal-pathspecs", "rm", "--cached", "-q", "--", path], in: directory)
        try await expect(tab, old: "", new: edited, original: nil, name: "\(name)-removed-from-index")
    }

    @MainActor private static func retainedStagedRename(root: URL, name: String, original: String, path: String) async throws {
        let directory = try repository(root, name: name, original: original, content: Data(base.utf8))
        try FileManager.default.moveItem(at: directory.appendingPathComponent(original), to: directory.appendingPathComponent(path))
        try Data(edited.utf8).write(to: directory.appendingPathComponent(path))
        _ = try git(["--literal-pathspecs", "add", "--", original, path], in: directory)
        let tab = tab(root: directory.path, path: path, original: original, staged: true)
        try await expect(tab, old: base, new: edited, original: original, name: "\(name)-staged", statusProcesses: 1)
        check(tab.reviewSnapshot != nil, "\(name): staged rename can be reviewed")

        _ = try git(["commit", "-qm", "rename"], in: directory)
        try await expect(tab, old: edited, new: edited, original: nil, name: "\(name)-committed", statusProcesses: 1)
        check(tab.reviewSnapshot == nil, "\(name): committed rename has no review snapshot")
        try Data("unrelated replacement\n".utf8).write(to: directory.appendingPathComponent(original))
        _ = try git(["--literal-pathspecs", "add", "--", original], in: directory)
        try await expect(tab, old: edited, new: edited, original: nil, name: "\(name)-reused-source", statusProcesses: 1)

        let restaged = edited + "staged edit\n"
        try Data(restaged.utf8).write(to: directory.appendingPathComponent(path))
        _ = try git(["--literal-pathspecs", "add", "--", path], in: directory)
        try await expect(tab, old: edited, new: restaged, original: nil, name: "\(name)-restaged", statusProcesses: 1)
        check(tab.reviewSnapshot != nil, "\(name): restaged destination can be reviewed")
        check(!tab.web.canEdit, "\(name): staged tab remains read-only")

        _ = try git(["--literal-pathspecs", "reset", "-q", "HEAD", "--", path], in: directory)
        try await expect(tab, old: edited, new: edited, original: nil, name: "\(name)-unstaged", statusProcesses: 1)
        _ = try git(["--literal-pathspecs", "rm", "--cached", "-q", "--", path], in: directory)
        try await expect(tab, old: edited, new: "", original: nil, name: "\(name)-deleted", statusProcesses: 1)
        check(tab.origPath == original, "\(name): retained metadata remains available")
    }

    @MainActor private static func retainedRenameSource(root: URL, staged: Bool) async throws {
        let name = staged ? "staged-source-switch" : "worktree-source-switch"
        let original = "alpha.txt", replacement = "bravo.txt", path = "target.txt"
        let directory = try repository(root, name: name, original: original, content: Data(base.utf8))
        let replacementBase = (0 ..< 40).map { "replacement line \($0)\n" }.joined()
        try Data(replacementBase.utf8).write(to: directory.appendingPathComponent(replacement))
        _ = try git(["add", "--", replacement], in: directory)
        _ = try git(["commit", "-qm", "second source"], in: directory)
        try FileManager.default.moveItem(at: directory.appendingPathComponent(original), to: directory.appendingPathComponent(path))
        _ = try git(staged ? ["add", "--", original, path] : ["add", "-N", "--", path], in: directory)
        let tab = tab(root: directory.path, path: path, original: original, staged: staged)
        try await expect(tab, old: base, new: base, original: original, name: "\(name)-initial", statusProcesses: 1)

        _ = try git(["restore", "--source=HEAD", "--staged", "--worktree", "--", original, path], in: directory)
        try FileManager.default.moveItem(at: directory.appendingPathComponent(replacement), to: directory.appendingPathComponent(path))
        let replacementEdit = replacementBase + "second edit\n"
        try Data(replacementEdit.utf8).write(to: directory.appendingPathComponent(path))
        _ = try git(staged ? ["add", "--", replacement, path] : ["add", "-N", "--", path], in: directory)
        let status = try git(["status", "--porcelain=v2", "-z", "--untracked-files=all"], in: directory)
        let entry = GitStatusModel.parseStatus(status).entries.first { $0.path == path }
        check(
            entry?.origPath == replacement && (staged ? entry?.staged : entry?.unstaged) == "R",
            "\(name): fixture resolves the replacement source")
        try await expect(
            tab, old: replacementBase, new: replacementEdit, original: replacement,
            name: "\(name)-replacement", statusProcesses: 1)
        check(tab.reviewSnapshot != nil, "\(name): replacement source can be reviewed")
    }

    @MainActor private static func retainedStagedCopy(root: URL) async throws {
        let original = "source.txt", path = "copy.txt"
        let directory = try repository(root, name: "staged-copy", original: original, content: Data(base.utf8))
        _ = try git(["config", "status.renames", "copies"], in: directory)
        try Data(edited.utf8).write(to: directory.appendingPathComponent(original))
        try Data(base.utf8).write(to: directory.appendingPathComponent(path))
        _ = try git(["add", "--", original, path], in: directory)
        let status = try git(["status", "--porcelain=v2", "-z", "--", original, path], in: directory)
        let entry = GitStatusModel.parseStatus(status).entries.first { $0.path == path }
        check(entry?.staged == "C" && entry?.origPath == original, "copy: fixture starts with a staged copy")
        let tab = tab(root: directory.path, path: path, original: original, staged: true)
        try await expect(tab, old: base, new: base, original: original, name: "staged-copy", statusProcesses: 1)
        _ = try git(["commit", "-qm", "copy"], in: directory)
        try await expect(tab, old: base, new: base, original: nil, name: "committed-copy", statusProcesses: 1)
        try Data("replacement\n".utf8).write(to: directory.appendingPathComponent(original))
        _ = try git(["add", "--", original], in: directory)
        try await expect(tab, old: base, new: base, original: nil, name: "copy-reused-source", statusProcesses: 1)
    }

    @MainActor private static func stagePrefixedPaths(root: URL) async throws {
        let directory = try repository(root, name: "stage-prefix", original: "report.txt", content: Data("unrelated\n".utf8))
        let paths = (0 ... 3).map { "\($0):report.txt" }
        for path in paths { try Data(base.utf8).write(to: directory.appendingPathComponent(path)) }
        _ = try git(["add", "--"] + paths, in: directory)
        _ = try git(["commit", "-qm", "prefixed paths"], in: directory)
        for path in paths {
            let file = directory.appendingPathComponent(path)
            let indexed = "index \(path)\n"
            try Data(indexed.utf8).write(to: file)
            _ = try git(["add", "--", path], in: directory)
            try Data(edited.utf8).write(to: file)
            let staged = tab(root: directory.path, path: path, staged: true)
            let worktree = tab(root: directory.path, path: path)
            try await expect(staged, old: base, new: indexed, original: nil, name: "\(path)-staged", statusProcesses: 0)
            try await expect(worktree, old: indexed, new: edited, original: nil, name: "\(path)-worktree", statusProcesses: 0)
            check(staged.reviewSnapshot != nil && worktree.reviewSnapshot != nil, "\(path): both layers can be reviewed")
        }

        _ = try git(["rm", "-f", "--", paths[1]], in: directory)
        _ = try git(["commit", "-qam", "ours"], in: directory)
        _ = try git(["switch", "-qc", "other", "HEAD^"], in: directory)
        for path in paths.prefix(2) { try Data("theirs\n".utf8).write(to: directory.appendingPathComponent(path)) }
        _ = try git(["commit", "-qam", "theirs"], in: directory)
        _ = try git(["switch", "-q", "main"], in: directory)
        let merge = GitCommandRunner.runData(["merge", "other"], in: directory.path)
        check(merge.status == 1, "stage prefix: fixture merge conflicts")
        for (path, before) in [(paths[0], edited), (paths[1], base)] {
            let conflict = tab(root: directory.path, path: path)
            _ = try await load(conflict)
            check(conflict.isUnmerged && conflict.web.oldContent == before, "\(path): conflict prefers ours, then the merge base")
        }
    }

    @MainActor private static func otherLayers(root: URL) async throws {
        let original = "before.txt", path = "after.txt"
        let directory = try repository(root, name: "layers", original: original, content: Data(base.utf8))
        let parent = try git(["rev-parse", "HEAD"], in: directory)
        try FileManager.default.moveItem(at: directory.appendingPathComponent(original), to: directory.appendingPathComponent(path))
        try Data(edited.utf8).write(to: directory.appendingPathComponent(path))
        _ = try git(["add", "--", original, path], in: directory)
        let staged = tab(root: directory.path, path: path, original: original, staged: true)
        try await expect(staged, old: base, new: edited, original: original, name: "staged-rename", statusProcesses: 1)
        _ = try git(["commit", "-qm", "rename"], in: directory)
        let commit = try git(["rev-parse", "HEAD"], in: directory)
        let historical = tab(root: directory.path, path: path, original: original, commitHash: commit)
        try await expect(historical, old: base, new: edited, original: original, name: "historical-rename", statusProcesses: 0)
        let comparison = tab(root: directory.path, path: path, original: original, treeComparison: .init(before: parent, after: commit))
        try await expect(comparison, old: base, new: edited, original: original, name: "tree-rename", statusProcesses: 0)
        let ordinary = tab(root: directory.path, path: path)
        try Data((edited + "later\n").utf8).write(to: directory.appendingPathComponent(path))
        try await expect(ordinary, old: edited, new: edited + "later\n", original: nil, name: "ordinary", statusProcesses: 0)
    }

    @MainActor private static func imageRename(root: URL) async throws {
        let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        image.setColor(.red, atX: 0, y: 0)
        let data = image.representation(using: .png, properties: [:])!
        let directory = try repository(root, name: "image", original: "old.png", content: data)
        try FileManager.default.moveItem(at: directory.appendingPathComponent("old.png"), to: directory.appendingPathComponent("new.png"))
        _ = try git(["add", "--", "old.png", "new.png"], in: directory)
        let tab = tab(root: directory.path, path: "new.png", original: "old.png")
        _ = try await load(tab)
        check(tab.error == nil && tab.imageComparison?.beforeData == data, "image: staged rename keeps current index bytes")
        check(tab.imageComparison?.afterData == data, "image: worktree bytes remain intact")
        check(tab.web.oldFileName == nil, "image: staged rename clears the old filename")
    }

    #if !ZSHELL_DIFF_RENAME_BUILT_APP
        @MainActor private static func failedStatus(root: URL) async throws {
            let directory = try repository(root, name: "failed-status", original: "old.txt", content: Data(base.utf8))
            try FileManager.default.moveItem(
                at: directory.appendingPathComponent("old.txt"), to: directory.appendingPathComponent("new.txt"))
            _ = try git(["add", "-N", "--", "new.txt"], in: directory)
            let tab = tab(root: directory.path, path: "new.txt", original: "old.txt")
            _ = try await load(tab)
            check(tab.web.canEdit, "failed status: fixture starts editable")
            try Data(edited.utf8).write(to: directory.appendingPathComponent("new.txt"))
            _ = try git(["add", "--", "old.txt", "new.txt"], in: directory)
            DiffGitCommands.shared.failNextStatus()
            _ = try await load(tab)
            check(tab.error != nil, "failed status: stale rename metadata reports an error")
            check(!tab.web.canEdit, "failed status: stale before content cannot be edited")
            check(tab.reviewSnapshot == nil, "failed status: stale before content cannot be reviewed")
            try await expect(tab, old: edited, new: edited, original: nil, name: "status-recovered")
        }
    #endif

    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try await retainedUntracked(root: root, hasHead: true)
        try await retainedUntracked(root: root, hasHead: false)
        try await retainedRename(root: root, name: "plain", original: "before.txt", path: "after.txt")
        try await retainedRename(root: root, name: "literal", original: "old [*]\t\\name\n.txt", path: ":new [?]\n\\name.txt")
        try await retainedStagedRename(root: root, name: "staged-plain", original: "before.txt", path: "after.txt")
        try await retainedStagedRename(root: root, name: "staged-literal", original: "old [*]\t\\name\n.txt", path: ":new [?]\n\\name.txt")
        try await retainedRenameSource(root: root, staged: true)
        try await retainedRenameSource(root: root, staged: false)
        try await stagePrefixedPaths(root: root)
        try await retainedStagedCopy(root: root)
        try await otherLayers(root: root)
        try await imageRename(root: root)
        #if !ZSHELL_DIFF_RENAME_BUILT_APP
            try await failedStatus(root: root)
        #endif
        print("Diff rename baselines: \(checks - failures) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
