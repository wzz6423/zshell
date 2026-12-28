//
//  AgentTurnReview.swift
//  zshell
//

import Combine
import CryptoKit
import Darwin
import Foundation

nonisolated enum AgentReviewError: Error, LocalizedError {
    case git(String)
    case limit
    case unsafePath
    case stale
    case conflict
    case unavailable
    case active
    case overlapping
    case missingParent
    case concurrent(String)

    var errorDescription: String? {
        switch self {
        case .git(let message): message
        case .limit: String(localized: "Review snapshot exceeded its size or time limit.")
        case .unsafePath: String(localized: "This file cannot be safely reviewed or reverted.")
        case .stale: String(localized: "The file changed after this review snapshot. Revert was cancelled.")
        case .conflict: String(localized: "The turn conflicts with later edits or staged changes. Revert was cancelled.")
        case .unavailable: String(localized: "No completed turn snapshot is available for this agent.")
        case .active: String(localized: "Wait for all agents in this repository to finish before reverting.")
        case .overlapping: String(localized: "Concurrent agent turns share this snapshot. Revert is unavailable.")
        case .missingParent: String(localized: "This file cannot be safely reviewed or reverted.")
        case .concurrent(let path):
            String(
                localized: "Concurrent edits were preserved at \(path). Inspect them before retrying.",
                comment: "The placeholder is the path holding a concurrent edit that could not be restored safely."
            )
        }
    }
}

nonisolated struct AgentWorkspaceSnapshot: Sendable {
    let root: String
    let tree: String
    let head: String?
    let branch: String?
    let excluded: Set<String>
    var staged: [String: String] = [:]
}

nonisolated struct AgentReviewFile: Identifiable, Sendable {
    let path: String
    let status: String
    let beforeMode: String
    let afterMode: String
    let beforeBlob: String?
    let afterBlob: String?
    var excluded = false
    var id: String { path }
    var supportsHunks: Bool {
        !excluded
            && [beforeMode, afterMode].allSatisfy {
                $0 == "000000" || $0 == "100644" || $0 == "100755"
            }
    }
}

nonisolated struct AgentReviewHunk: Identifiable, Sendable {
    let id: String
    let header: String
    let oldStart: Int
    let newStart: Int
    let before: [String]
    let after: [String]
}

nonisolated struct AgentReviewFileContents: Sendable {
    let before: Data?
    let after: Data?
    let hunks: [AgentReviewHunk]
}

/// Snapshot trees live in Git's object store, but never enter the user's index,
/// refs, or reflog. Only dirty and untracked paths need to be read and hashed.
nonisolated enum AgentReviewGit {
    static let maxFileBytes = 5 << 20
    static let maxSnapshotBytes = 25 << 20
    static let maxPaths = 2_048

    static func command(
        _ args: [String], in root: String,
        environment: [String: String] = [:], input: Data? = nil,
        limit: Int = 10 << 20, deadline: Date? = nil
    ) throws -> Data {
        let timeout: TimeInterval?
        if let deadline {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw AgentReviewError.limit }
            timeout = max(0.05, remaining)
        } else {
            timeout = nil
        }
        let result = GitCommandRunner.runData(
            ["-c", "core.fsmonitor=false", "--literal-pathspecs"] + args,
            in: root, environment: environment, input: input, limit: limit, timeout: timeout
        )
        guard !result.truncated, result.status != -2 else { throw AgentReviewError.limit }
        guard result.status == 0 else { throw AgentReviewError.git("\(args.joined(separator: " ")): \(result.stderr)") }
        return result.stdout
    }

    static func string(_ args: [String], in root: String, deadline: Date? = nil) throws -> String {
        let data = try command(args, in: root, deadline: deadline)
        return String(decoding: data.last == 10 ? data.dropLast() : data[...], as: UTF8.self)
    }

    private static func optionalString(_ args: [String], in root: String, deadline: Date? = nil) throws -> String? {
        do {
            return try string(args, in: root, deadline: deadline)
        } catch AgentReviewError.limit {
            throw AgentReviewError.limit
        } catch {
            return nil
        }
    }

    private static func stagedPaths(in root: String, deadline: Date? = nil) throws -> [String: String] {
        // A staged version can differ from HEAD even when the worktree matches HEAD.
        let raw = try command(
            ["diff", "--cached", "--raw", "--no-abbrev", "--no-renames", "--no-ext-diff", "-z", "--"],
            in: root, deadline: deadline
        )
        guard let text = String(data: raw, encoding: .utf8) else { throw AgentReviewError.unsafePath }
        let records = text.split(separator: "\0")
        guard records.count.isMultiple(of: 2) else { throw AgentReviewError.unsafePath }
        guard records.count / 2 <= maxPaths else { throw AgentReviewError.limit }
        var staged: [String: String] = [:]
        for index in stride(from: 0, to: records.count, by: 2) {
            staged[String(records[index + 1])] = String(records[index])
        }
        return staged
    }

    static func capture(
        in directory: String, deadline: Date = Date().addingTimeInterval(10)
    ) throws -> AgentWorkspaceSnapshot {
        guard Date() < deadline else { throw AgentReviewError.limit }
        let root = try string(["rev-parse", "--show-toplevel"], in: directory, deadline: deadline)
        let canonicalRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let head = try optionalString(["rev-parse", "--verify", "HEAD"], in: canonicalRoot, deadline: deadline)
        let branch = try optionalString(["symbolic-ref", "--quiet", "--short", "HEAD"], in: canonicalRoot, deadline: deadline)
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("zshell-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let environment = ["GIT_INDEX_FILE": temporary.appendingPathComponent("index").path]
        _ = try command(["read-tree", head ?? "--empty"], in: canonicalRoot, environment: environment, deadline: deadline)

        let tracked = try command(
            head == nil
                ? ["ls-files", "--cached", "-z"]
                : ["diff", "--name-only", "--no-renames", "--no-ext-diff", "--no-textconv", "-z", head!, "--"],
            in: canonicalRoot, deadline: deadline
        )
        let untracked = try command(["ls-files", "--others", "--exclude-standard", "-z"], in: canonicalRoot, deadline: deadline)
        guard let pathsText = String(data: tracked + untracked, encoding: .utf8) else {
            throw AgentReviewError.unsafePath
        }
        let paths = Set(pathsText.split(separator: "\0").map(String.init))
        guard paths.count <= maxPaths, Date() < deadline else { throw AgentReviewError.limit }
        let emptyBlob = try string(["hash-object", "--stdin"], in: canonicalRoot, deadline: deadline)
        var updates = Data()
        var excluded = Set<String>()
        var bytes = 0
        for path in paths.sorted() {
            guard Date() < deadline else { throw AgentReviewError.limit }
            let content: WorktreeFile?
            do {
                content = try readFile(root: canonicalRoot, path: path)
            } catch AgentReviewError.limit {
                excluded.insert(path)
                continue
            } catch AgentReviewError.unsafePath {
                excluded.insert(path)
                continue
            }
            if let content {
                bytes += content.data.count
                guard bytes <= maxSnapshotBytes else { throw AgentReviewError.limit }
                let hash = try command(
                    ["hash-object", "-w", "--stdin"], in: canonicalRoot, input: content.data, deadline: deadline
                )
                let oid = String(decoding: hash, as: UTF8.self).trimmingCharacters(in: .newlines)
                updates.append(Data("\(content.mode) \(oid)\t\(path)\0".utf8))
            } else {
                updates.append(Data("0 \(emptyBlob)\t\(path)\0".utf8))
            }
        }
        _ = try command(
            ["update-index", "-z", "--index-info"], in: canonicalRoot,
            environment: environment, input: updates, deadline: deadline
        )
        let treeData = try command(["write-tree"], in: canonicalRoot, environment: environment, deadline: deadline)
        let staged = try stagedPaths(in: canonicalRoot, deadline: deadline)
        let currentHead = try optionalString(["rev-parse", "--verify", "HEAD"], in: canonicalRoot, deadline: deadline)
        let currentBranch = try optionalString(["symbolic-ref", "--quiet", "--short", "HEAD"], in: canonicalRoot, deadline: deadline)
        guard head == currentHead, branch == currentBranch else { throw AgentReviewError.stale }
        guard Date() < deadline else { throw AgentReviewError.limit }
        return AgentWorkspaceSnapshot(
            root: canonicalRoot,
            tree: String(decoding: treeData, as: UTF8.self).trimmingCharacters(in: .newlines),
            head: head, branch: branch, excluded: excluded, staged: staged
        )
    }

    static func files(
        from before: AgentWorkspaceSnapshot, to after: AgentWorkspaceSnapshot
    ) throws -> [AgentReviewFile] {
        guard before.root == after.root else { throw AgentReviewError.stale }
        let raw = try command(
            [
                "diff", "--raw", "--no-abbrev", "--no-renames", "--no-ext-diff", "-z",
                before.tree, after.tree, "--",
            ], in: after.root)
        guard let text = String(data: raw, encoding: .utf8) else { throw AgentReviewError.unsafePath }
        let records = text.split(separator: "\0", omittingEmptySubsequences: true)
        var entries: [AgentReviewFile] = []
        let excluded = before.excluded.union(after.excluded)
        var index = 0
        while index + 1 < records.count {
            let fields = records[index].split(separator: " ")
            guard fields.count == 5, fields[0].first == ":" else { throw AgentReviewError.unsafePath }
            let path = String(records[index + 1])
            if !excluded.contains(path) {
                entries.append(
                    AgentReviewFile(
                        path: path, status: String(fields[4]),
                        beforeMode: String(fields[0].dropFirst()), afterMode: String(fields[1]),
                        beforeBlob: fields[2].allSatisfy({ $0 == "0" }) ? nil : String(fields[2]),
                        afterBlob: fields[3].allSatisfy({ $0 == "0" }) ? nil : String(fields[3])
                    ))
            }
            index += 2
        }
        entries += excluded.map {
            AgentReviewFile(
                path: $0, status: "!", beforeMode: "000000", afterMode: "000000",
                beforeBlob: nil, afterBlob: nil, excluded: true
            )
        }
        return entries.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static func comparisonBase(
        in root: String, branch: Bool, reference: String? = nil
    ) throws -> AgentWorkspaceSnapshot {
        var base = try? string(["rev-parse", "--verify", "HEAD^{tree}"], in: root)
        let head = try? string(["rev-parse", "--verify", "HEAD"], in: root)
        let currentBranch = try? string(["symbolic-ref", "--quiet", "--short", "HEAD"], in: root)
        if branch {
            let remoteHead = try? string(["symbolic-ref", "--quiet", "refs/remotes/origin/HEAD"], in: root)
            let candidates = [reference, remoteHead, "refs/heads/main", "refs/heads/master"].compactMap { $0 }
            guard
                let reference = candidates.first(where: {
                    (try? string(["rev-parse", "--verify", $0], in: root)) != nil
                })
            else { throw AgentReviewError.unavailable }
            base = try string(["merge-base", "HEAD", reference], in: root)
        }
        if base == nil {
            base = String(decoding: try command(["mktree"], in: root, input: Data()), as: UTF8.self)
                .trimmingCharacters(in: .newlines)
        }
        return AgentWorkspaceSnapshot(root: root, tree: base!, head: head, branch: currentBranch, excluded: [])
    }

    static func contents(
        for file: AgentReviewFile, before: AgentWorkspaceSnapshot, after: AgentWorkspaceSnapshot
    ) throws -> AgentReviewFileContents {
        guard !file.excluded else { throw AgentReviewError.limit }
        func blob(_ oid: String?) throws -> Data? {
            guard let oid else { return nil }
            guard let size = Int(try string(["cat-file", "-s", oid], in: after.root)),
                size <= maxFileBytes
            else { throw AgentReviewError.limit }
            return try command(["cat-file", "blob", oid], in: after.root, limit: maxFileBytes)
        }
        let old = try blob(file.beforeBlob)
        let new = try blob(file.afterBlob)
        guard file.supportsHunks,
            [old, new].allSatisfy({ $0 == nil || (!$0!.contains(0) && String(data: $0!, encoding: .utf8) != nil) })
        else { return AgentReviewFileContents(before: old, after: new, hunks: []) }
        let patch = try command(
            [
                "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--no-renames", "--unified=3",
                before.tree, after.tree, "--", file.path,
            ], in: after.root)
        return AgentReviewFileContents(before: old, after: new, hunks: try parseHunks(patch))
    }

    static func lines(_ data: Data) throws -> [String] {
        guard let text = String(data: data, encoding: .utf8) else { throw AgentReviewError.unsafePath }
        let parts = text.components(separatedBy: "\n")
        return parts.enumerated().compactMap { index, line in
            let last = index == parts.count - 1
            return last ? (line.isEmpty ? nil : line) : line + "\n"
        }
    }

    static func parseHunks(_ patch: Data) throws -> [AgentReviewHunk] {
        let regex = try NSRegularExpression(pattern: #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@"#)
        var hunks: [AgentReviewHunk] = []
        var header: String?
        var oldStart = 0
        var newStart = 0
        var before: [String] = []
        var after: [String] = []
        var lastPrefix: Unicode.Scalar?
        func finish() {
            guard let header else { return }
            let fingerprint = SHA256.hash(data: Data((header + before.joined() + "\0" + after.joined()).utf8))
                .map { String(format: "%02x", $0) }.joined()
            hunks.append(
                AgentReviewHunk(
                    id: fingerprint, header: header, oldStart: oldStart, newStart: newStart,
                    before: before, after: after
                ))
        }
        for line in try lines(patch) {
            let range = NSRange(line.startIndex..., in: line)
            if let match = regex.firstMatch(in: line, range: range) {
                finish()
                header = line.trimmingCharacters(in: .newlines)
                func number(_ group: Int) -> Int {
                    guard let range = Range(match.range(at: group), in: line) else { return 0 }
                    return Int(line[range]) ?? 0
                }
                oldStart = number(1)
                newStart = number(3)
                before = []; after = []; lastPrefix = nil
            } else if header != nil, let prefix = line.unicodeScalars.first {
                // Inspect scalars rather than Character clusters so leading combining
                // marks do not merge with the diff marker and CRLF does not hide LF.
                let content = String(line.unicodeScalars.dropFirst())
                switch prefix {
                case " ": before.append(content); after.append(content)
                case "-": before.append(content)
                case "+": after.append(content)
                case "\\":
                    if lastPrefix == " " || lastPrefix == "-", before.last?.unicodeScalars.last == "\n" {
                        before[before.count - 1].unicodeScalars.removeLast()
                    }
                    if lastPrefix == " " || lastPrefix == "+", after.last?.unicodeScalars.last == "\n" {
                        after[after.count - 1].unicodeScalars.removeLast()
                    }
                default: throw AgentReviewError.unsafePath
                }
                if prefix != "\\" { lastPrefix = prefix }
            }
        }
        finish()
        guard hunks.count <= maxPaths else { throw AgentReviewError.limit }
        return hunks
    }

    /// Rebuild the expected current file from the immutable end snapshot and
    /// previous decisions. Any later edit, even outside this hunk, rejects a write.
    static func revertedContents(
        _ contents: AgentReviewFileContents, revertedIDs: Set<String>
    ) throws -> Data {
        var result = try lines(contents.after ?? Data())
        for hunk in contents.hunks.reversed() where revertedIDs.contains(hunk.id) {
            let start = max(0, hunk.newStart - 1)
            guard start <= result.count, start + hunk.after.count <= result.count,
                Array(result[start ..< (start + hunk.after.count)]) == hunk.after
            else { throw AgentReviewError.stale }
            result.replaceSubrange(start ..< (start + hunk.after.count), with: hunk.before)
        }
        return Data(result.joined().utf8)
    }

    static func revert(
        file: AgentReviewFile, contents: AgentReviewFileContents,
        hunk: AgentReviewHunk, revertedIDs: Set<String>,
        before: AgentWorkspaceSnapshot, after: AgentWorkspaceSnapshot
    ) throws {
        guard file.supportsHunks, contents.hunks.contains(where: { $0.id == hunk.id }),
            !revertedIDs.contains(hunk.id)
        else { throw AgentReviewError.unsafePath }
        let expected = try revertedContents(contents, revertedIDs: revertedIDs)
        let updated = try revertedContents(contents, revertedIDs: revertedIDs.union([hunk.id]))
        let wasDeleted = file.afterBlob == nil && revertedIDs.isEmpty
        let expectedMode = wasDeleted ? nil : (file.afterBlob == nil ? file.beforeMode : file.afterMode)
        let remove = file.beforeBlob == nil && updated.isEmpty
        let live = try readFile(root: after.root, path: file.path)
        guard live?.data == (wasDeleted ? nil : expected), live?.mode == expectedMode else { throw AgentReviewError.stale }
        let change = try Replacement(root: after.root, file: file, live: live, updated: remove ? nil : updated)
        try apply([change], files: [file], before: before, after: after)
    }

    struct WorktreeFile: Equatable {
        let data: Data
        let mode: String
        let permissions: mode_t
    }

    private nonisolated final class Replacement {
        let parent: Int32
        let name: String
        let temporary = ".zshell-review-\(UUID().uuidString)"
        let recovery: AgentReviewError
        let root: String
        let path: String
        let live: WorktreeFile?
        let replacement: WorktreeFile?
        var applied = false
        var ownsTemporary = false

        init(root: String, file: AgentReviewFile, live: WorktreeFile?, updated: Data?) throws {
            self.root = root
            path = file.path
            (parent, name) = try withParent(root: root, path: file.path) { parent, name in
                let descriptor = fcntl(parent, F_DUPFD_CLOEXEC, 0)
                guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                return (descriptor, name)
            }
            recovery = .concurrent(
                URL(fileURLWithPath: root).appendingPathComponent(file.path)
                    .deletingLastPathComponent().appendingPathComponent(temporary).path)
            self.live = live
            let mode = live?.mode ?? file.beforeMode
            replacement = updated.map {
                WorktreeFile(data: $0, mode: mode, permissions: live?.permissions ?? (mode == "100755" ? 0o755 : 0o644))
            }
            guard let replacement else { return }
            let descriptor = openat(parent, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            ownsTemporary = true
            defer { close(descriptor) }
            try FileHandle(fileDescriptor: descriptor, closeOnDealloc: false).write(contentsOf: replacement.data)
            if live != nil {
                let original = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
                guard original >= 0 else { throw AgentReviewError.stale }
                defer { close(original) }
                guard fcopyfile(original, descriptor, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL)) == 0 else {
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
            }
            guard fchmod(descriptor, replacement.permissions) == 0, fsync(descriptor) == 0 else {
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
        }

        deinit {
            if ownsTemporary { unlinkat(parent, temporary, 0) }
            close(parent)
        }

        func install() throws {
            try verifyParent()
            guard try readFile(parent: parent, name: name) == live,
                try readFile(parent: parent, name: temporary) == replacement
            else { throw AgentReviewError.stale }
            let result =
                replacement == nil
                ? renameatx_np(parent, name, parent, temporary, UInt32(RENAME_EXCL))
                : renameatx_np(parent, temporary, parent, name, UInt32(live == nil ? RENAME_EXCL : RENAME_SWAP))
            guard result == 0 else { throw AgentReviewError.stale }
            ownsTemporary = false
            applied = true
            try verify()
        }

        func verify() throws {
            try verifyParent()
            guard try readFile(parent: parent, name: temporary) == live,
                try readFile(parent: parent, name: name) == replacement
            else { throw AgentReviewError.stale }
        }

        func verifyParent() throws {
            try withParent(root: root, path: path) { current, _ in
                var expectedStat = stat()
                var currentStat = stat()
                guard fstat(parent, &expectedStat) == 0, fstat(current, &currentStat) == 0,
                    expectedStat.st_dev == currentStat.st_dev, expectedStat.st_ino == currentStat.st_ino
                else { throw AgentReviewError.stale }
            }
        }

        func restore() throws {
            guard applied else { return }
            if live == nil {
                guard renameatx_np(parent, name, parent, temporary, UInt32(RENAME_EXCL)) == 0 else { throw AgentReviewError.stale }
            } else {
                let flags = UInt32(replacement == nil ? RENAME_EXCL : RENAME_SWAP)
                guard renameatx_np(parent, temporary, parent, name, flags) == 0 else { throw recovery }
            }
            if let replacement {
                guard (try? readFile(parent: parent, name: temporary)) == replacement else { throw recovery }
                ownsTemporary = true
            }
        }
    }

    private static func apply(
        _ changes: [Replacement], files: [AgentReviewFile], before: AgentWorkspaceSnapshot, after: AgentWorkspaceSnapshot
    ) throws {
        func validate() throws {
            let head = try? string(["rev-parse", "--verify", "HEAD"], in: after.root)
            let branch = try? string(["symbolic-ref", "--quiet", "--short", "HEAD"], in: after.root)
            guard before.root == after.root, before.head == after.head, before.branch == after.branch,
                head == after.head, branch == after.branch
            else { throw AgentReviewError.stale }
            let staged = try stagedPaths(in: after.root)
            for file in files {
                guard staged[file.path]?.hasSuffix(" U") != true,
                    before.staged[file.path] == after.staged[file.path], after.staged[file.path] == staged[file.path]
                else { throw AgentReviewError.conflict }
            }
        }
        do {
            try validate()
            for change in changes { try change.install() }
            try validate()
            for change in changes { try change.verify() }
        } catch {
            var failure = error
            for change in changes.reversed() {
                do { try change.restore() } catch { failure = error }
            }
            throw failure
        }
        for change in changes where change.live != nil {
            _ = unlinkat(change.parent, change.temporary, 0)
        }
    }

    private static func uniqueRange(_ block: Data, in data: Data) throws -> Range<Int> {
        guard !block.isEmpty, let range = data.range(of: block),
            range.lowerBound == 0 || data[range.lowerBound - 1] == 10,
            block.last == 10 || range.upperBound == data.endIndex,
            data.range(of: block, in: (range.lowerBound + 1) ..< data.endIndex) == nil
        else { throw AgentReviewError.conflict }
        return range
    }

    private static func reverseRemaining(
        _ contents: AgentReviewFileContents, reverted: Set<String>, live: Data
    ) throws -> Data {
        guard let before = contents.before, let after = contents.after,
            !live.contains(0), String(data: live, encoding: .utf8) != nil
        else { throw AgentReviewError.conflict }
        let expected = reverted.isEmpty ? after : try revertedContents(contents, revertedIDs: reverted)
        if live == expected { return before }
        var result = live
        var upperBound = live.endIndex
        for hunk in contents.hunks.reversed() where !reverted.contains(hunk.id) {
            let block = Data(hunk.after.joined().utf8)
            _ = try uniqueRange(block, in: expected)
            let range = try uniqueRange(block, in: live)
            let replacement = Data(hunk.before.joined().utf8)
            // Restoring a non-terminated block before later lines would fuse them.
            guard range.upperBound <= upperBound,
                replacement.isEmpty || replacement.last == 10 || range.upperBound == live.endIndex
            else { throw AgentReviewError.conflict }
            upperBound = range.lowerBound
            result.replaceSubrange(range, with: replacement)
        }
        return result
    }

    static func revertTurn(before: AgentWorkspaceSnapshot, after: AgentWorkspaceSnapshot, reverted: Set<String>) throws {
        let entries = try files(from: before, to: after)
        guard !entries.isEmpty, entries.count <= maxPaths, before.head == after.head, before.branch == after.branch else {
            throw AgentReviewError.stale
        }
        var changes: [Replacement] = []
        var bytes = 0
        for file in entries {
            guard file.supportsHunks, file.beforeMode == file.afterMode || file.beforeBlob == nil || file.afterBlob == nil else {
                throw AgentReviewError.unsafePath
            }
            let data = try contents(for: file, before: before, after: after)
            guard !data.hunks.isEmpty || (data.before ?? Data()).isEmpty && (data.after ?? Data()).isEmpty else {
                throw AgentReviewError.unsafePath
            }
            let undone = Set(data.hunks.filter { reverted.contains(file.path + "\0" + $0.id) }.map(\.id))
            if !undone.isEmpty && undone.count == data.hunks.count { continue }
            let live = try readFile(root: after.root, path: file.path)
            let updated: Data?
            if file.afterBlob == nil {
                guard live == nil else { throw AgentReviewError.conflict }
                updated = data.before
            } else {
                guard let live, live.mode == file.afterMode else { throw AgentReviewError.conflict }
                if file.beforeBlob == nil {
                    guard live.data == data.after else { throw AgentReviewError.conflict }
                    updated = nil
                } else {
                    updated = try reverseRemaining(data, reverted: undone, live: live.data)
                }
            }
            bytes += (live?.data.count ?? 0) + (updated?.count ?? 0)
            guard bytes <= 2 * maxSnapshotBytes else { throw AgentReviewError.limit }
            changes.append(try Replacement(root: after.root, file: file, live: live, updated: updated))
        }
        try apply(changes, files: entries, before: before, after: after)
    }

    static func readFile(root: String, path: String) throws -> WorktreeFile? {
        do {
            return try withParent(root: root, path: path) { try readFile(parent: $0, name: $1) }
        } catch AgentReviewError.missingParent {
            return nil
        }
    }

    private static func readFile(parent: Int32, name: String) throws -> WorktreeFile? {
        let descriptor = openat(parent, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            if errno == ENOENT { return nil }
            throw AgentReviewError.unsafePath
        }
        defer { close(descriptor) }
        var initial = stat()
        guard fstat(descriptor, &initial) == 0, initial.st_mode & S_IFMT == S_IFREG else {
            throw AgentReviewError.unsafePath
        }
        guard initial.st_size <= maxFileBytes else { throw AgentReviewError.limit }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        var data = Data()
        while data.count <= maxFileBytes {
            guard let chunk = try handle.read(upToCount: min(64 << 10, maxFileBytes + 1 - data.count)),
                !chunk.isEmpty
            else { break }
            data.append(chunk)
        }
        guard data.count <= maxFileBytes else { throw AgentReviewError.limit }
        var final = stat()
        guard fstat(descriptor, &final) == 0,
            initial.st_size == final.st_size,
            initial.st_mtimespec.tv_sec == final.st_mtimespec.tv_sec,
            initial.st_mtimespec.tv_nsec == final.st_mtimespec.tv_nsec,
            data.count == initial.st_size
        else { throw AgentReviewError.stale }
        return WorktreeFile(
            data: data, mode: initial.st_mode & 0o111 == 0 ? "100644" : "100755",
            permissions: initial.st_mode & 0o7777
        )
    }

    private static func withParent<T>(
        root: String, path: String, body: (Int32, String) throws -> T
    ) throws -> T {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !path.hasPrefix("/"), !path.utf8.contains(0),
            components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && $0.lowercased() != ".git" }),
            let name = components.last
        else { throw AgentReviewError.unsafePath }
        var descriptor = open(root, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard descriptor >= 0 else { throw AgentReviewError.unsafePath }
        defer { close(descriptor) }
        for component in components.dropLast() {
            let next = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else {
                // Missing ancestors mean a tracked file was deleted with its directory.
                if errno == ENOENT { throw AgentReviewError.missingParent }
                throw AgentReviewError.unsafePath
            }
            close(descriptor)
            descriptor = next
        }
        return try body(descriptor, name)
    }
}

struct AgentReviewTurn: Identifiable, Sendable {
    let id: UUID
    let number: UInt
    let sessionID: UUID
    let alias: String
    let directory: String
    let startedAt: Date
    var before: AgentWorkspaceSnapshot?
    var after: AgentWorkspaceSnapshot?
    var isActive = true
    var awaitingNativePrompt = false
    var overlapped = false
    var failure: String?
    var kept: Set<String> = []
    var reverted: Set<String> = []
    var revertedTurn = false
}

@MainActor
final class AgentTurnReviewStore: ObservableObject {
    enum StartEvent { case working, guardedPrompt, nativePrompt }

    static let shared = AgentTurnReviewStore()
    @Published private(set) var revision: UInt = 0
    private var turns: [UUID: AgentReviewTurn] = [:]
    private var active: [UUID: UUID] = [:]
    private var nextNumber: UInt = 1
    private var starts: [UUID: Task<AgentWorkspaceSnapshot, Error>] = [:]
    private var finishes: [UUID: Task<Void, Never>] = [:]
    private var mutations: Set<String> = []
    var activeAgentCheck: ((String) -> Bool)?

    func records(in root: String) -> [AgentReviewTurn] {
        turns.values.filter { belongs($0, to: root) }.sorted { $0.number > $1.number }
    }

    private func belongs(_ turn: AgentReviewTurn, to root: String) -> Bool {
        if let snapshot = turn.before { return snapshot.root == root }
        return turn.directory == root || turn.directory.hasPrefix(root + "/")
    }

    func hasActiveTurn(in root: String) -> Bool {
        turns.values.contains { $0.isActive && belongs($0, to: root) }
            || (activeAgentCheck?(root) ?? false)
    }

    @discardableResult
    func begin(sessionID: UUID, alias: String, directory: String, event: StartEvent = .working) async -> UUID? {
        let deadline = Date().addingTimeInterval(10)
        // A revert owns this short interval. Let it finish before releasing a
        // new agent prompt or native turn-start hook back to the provider.
        let canonicalDirectory = URL(fileURLWithPath: directory).resolvingSymlinksInPath().path
        while true {
            if let finishing = finishes[sessionID] {
                await finishing.value
            } else if let id = active[sessionID] {
                // A guarded prompt and its provider hook share one baseline. A second
                // prompt without a Stop must not inherit the previous turn's edits.
                if event == .working || (event == .nativePrompt && turns[id]?.awaitingNativePrompt == true) {
                    if event == .nativePrompt { turns[id]?.awaitingNativePrompt = false }
                    _ = try? await starts[sessionID]?.value
                    return nil
                }
                abort(sessionID: sessionID)
            } else if mutations.contains(where: { canonicalDirectory == $0 || canonicalDirectory.hasPrefix($0 + "/") }) {
                try? await Task.sleep(for: .milliseconds(10))
                await Task.yield()
            } else {
                break
            }
        }
        let turn = AgentReviewTurn(
            id: UUID(), number: nextNumber, sessionID: sessionID, alias: alias,
            directory: canonicalDirectory, startedAt: Date(), awaitingNativePrompt: event == .guardedPrompt
        )
        nextNumber &+= 1
        turns[turn.id] = turn
        // Another turn can finish before this baseline returns or even if capture fails.
        for id in active.values {
            if let root = turns[id]?.before?.root, belongs(turn, to: root) {
                turns[turn.id]?.overlapped = true
                turns[id]?.overlapped = true
            }
        }
        active[sessionID] = turn.id
        revision &+= 1
        let task = Task.detached(priority: .userInitiated) {
            try AgentReviewGit.capture(in: directory, deadline: deadline)
        }
        starts[sessionID] = task
        do {
            let snapshot = try await task.value
            guard active[sessionID] == turn.id else { return nil }
            recordBaseline(snapshot, for: turn)
        } catch {
            if active[sessionID] == turn.id { turns[turn.id]?.failure = error.localizedDescription }
        }
        revision &+= 1
        return active[sessionID] == turn.id ? turn.id : nil
    }

    func isActiveTurn(_ turnID: UUID, for sessionID: UUID) -> Bool {
        active[sessionID] == turnID
    }

    private func recordBaseline(_ snapshot: AgentWorkspaceSnapshot, for turn: AgentReviewTurn) {
        turns[turn.id]?.before = snapshot
        for other in turns.values where other.id != turn.id && other.isActive && belongs(other, to: snapshot.root) {
            turns[turn.id]?.overlapped = true
            turns[other.id]?.overlapped = true
        }
    }

    func finish(sessionID: UUID) async {
        if let finishing = finishes[sessionID] { await finishing.value; return }
        guard let id = active[sessionID], let turn = turns[id] else { return }
        let task = Task { [weak self] in
            await self?.finishTurn(sessionID: sessionID, turn: turn)
            self?.finishes.removeValue(forKey: sessionID)
        }
        finishes[sessionID] = task
        await task.value
    }

    private func finishTurn(sessionID: UUID, turn: AgentReviewTurn) async {
        if let baseline = try? await starts[sessionID]?.value,
            active[sessionID] == turn.id, turns[turn.id]?.before == nil
        {
            recordBaseline(baseline, for: turn)
        }
        guard active[sessionID] == turn.id else { return }
        if let before = turns[turn.id]?.before {
            do {
                let after = try await Task.detached(priority: .userInitiated) {
                    try AgentReviewGit.capture(in: before.root)
                }.value
                guard active[sessionID] == turn.id else { return }
                turns[turn.id]?.after = after
            } catch {
                if active[sessionID] == turn.id { turns[turn.id]?.failure = error.localizedDescription }
            }
        }
        guard active[sessionID] == turn.id else { return }
        complete(sessionID: sessionID)
    }

    func abort(sessionID: UUID) {
        guard let id = active[sessionID] else { return }
        turns[id]?.failure = String(localized: "The agent exited before its turn completed.")
        complete(sessionID: sessionID)
    }

    func abort(sessionID: UUID, turnID: UUID) {
        guard active[sessionID] == turnID else { return }
        abort(sessionID: sessionID)
    }

    private func complete(sessionID: UUID) {
        guard let id = active.removeValue(forKey: sessionID) else { return }
        turns[id]?.isActive = false
        starts.removeValue(forKey: sessionID)
        if turns.count - active.count > 64,
            let oldest = turns.values.filter({ !$0.isActive }).min(by: { $0.number < $1.number })
        {
            turns.removeValue(forKey: oldest.id)
        }
        revision &+= 1
    }

    static func decisionKey(file: AgentReviewFile, hunk: AgentReviewHunk) -> String {
        file.path + "\0" + hunk.id
    }

    func keep(turn: AgentReviewTurn, file: AgentReviewFile, hunk: AgentReviewHunk) throws {
        guard let current = turns[turn.id], !current.isActive, !current.revertedTurn else {
            throw AgentReviewError.unavailable
        }
        let key = Self.decisionKey(file: file, hunk: hunk)
        guard !current.reverted.contains(key) else { throw AgentReviewError.stale }
        turns[turn.id]?.kept.insert(key)
        revision &+= 1
    }

    func revert(turn: AgentReviewTurn) async throws {
        guard let current = turns[turn.id], !current.revertedTurn, !current.isActive,
            current.failure == nil, let before = current.before, let after = current.after
        else { throw AgentReviewError.unavailable }
        guard !hasActiveTurn(in: after.root), !mutations.contains(after.root) else { throw AgentReviewError.active }
        guard !current.overlapped else { throw AgentReviewError.overlapping }
        mutations.insert(after.root)
        defer { mutations.remove(after.root) }
        try await Task.detached(priority: .userInitiated) {
            try AgentReviewGit.revertTurn(before: before, after: after, reverted: current.reverted)
        }.value
        turns[turn.id]?.revertedTurn = true
        turns[turn.id]?.kept.removeAll()
        revision &+= 1
    }

    func revert(
        turn: AgentReviewTurn, file: AgentReviewFile,
        contents: AgentReviewFileContents, hunk: AgentReviewHunk
    ) async throws {
        guard let current = turns[turn.id], !current.revertedTurn,
            !current.isActive, let before = current.before, let after = current.after
        else {
            throw AgentReviewError.unavailable
        }
        guard !hasActiveTurn(in: after.root), !mutations.contains(after.root) else { throw AgentReviewError.active }
        guard !current.overlapped else { throw AgentReviewError.overlapping }
        let key = Self.decisionKey(file: file, hunk: hunk)
        let reverted = Set(
            contents.hunks.filter {
                current.reverted.contains(Self.decisionKey(file: file, hunk: $0))
            }.map(\.id))
        mutations.insert(after.root)
        defer { mutations.remove(after.root) }
        try await Task.detached(priority: .userInitiated) {
            try AgentReviewGit.revert(
                file: file, contents: contents, hunk: hunk,
                revertedIDs: reverted, before: before, after: after
            )
        }.value
        turns[turn.id]?.reverted.insert(key)
        turns[turn.id]?.kept.remove(key)
        revision &+= 1
    }
}
