//
//  GitHunkPatch.swift
//  zshell
//

import CryptoKit
import Foundation

nonisolated struct GitDiffHunk: Identifiable, Equatable, Sendable {
    let id: String
    let index: Int
    let header: String
    let rawHeader: Data
    let oldStart: Int
    let oldCount: Int
    let newStart: Int
    let newCount: Int
    let summary: String
    /// Raw unified-diff body lines preserving original bytes, CRLF endings,
    /// and `\ No newline at end of file` markers.
    let lines: [Data]
}

nonisolated struct GitFileHunkSet: Equatable, Sendable {
    let fileHeader: Data
    let hunks: [GitDiffHunk]
}

nonisolated enum GitHunkError: LocalizedError, Equatable, Sendable {
    case invalidHunkIndex
    case truncated
    case staleHunk(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidHunkIndex:
            return String(localized: "The hunk is no longer valid. Refresh and try again.")
        case .truncated:
            return String(localized: "The diff is too large to apply individual hunks.")
        case .staleHunk(let message):
            return message
        case .commandFailed(let message):
            return message
        }
    }
}

enum GitHunkPatch {
    private nonisolated static let hunkHeaderRegex = try! NSRegularExpression(
        pattern: #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@"#
    )
    private nonisolated static let hunkHeaderMarker = Data([0x40, 0x40, 0x20]) // "@@ "
    private nonisolated static let diffGitHeaderMarker = Data("diff --git ".utf8)
    private nonisolated static let newFileModeMarker = Data("new file mode ".utf8)
    private nonisolated static let devNullOldMarker = Data("--- /dev/null".utf8)
    private nonisolated static let symlinkModeHeaderMarkers: [Data] = [
        Data("old mode 120000".utf8),
        Data("new mode 120000".utf8),
        Data("deleted file mode 120000".utf8),
        Data("new file mode 120000".utf8),
    ]

    nonisolated static func loadHunks(
        path: String, staged: Bool, in repoRoot: String
    ) -> Result<GitFileHunkSet, GitHunkError> {
        var args = [
            "-c", "diff.noprefix=false",
            "-c", "diff.mnemonicPrefix=false",
            "--literal-pathspecs", "diff", "-U3",
            "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames",
            "--src-prefix=a/", "--dst-prefix=b/",
        ]
        if staged {
            let head = GitCommandRunner.runData(["rev-parse", "--verify", "HEAD"], in: repoRoot)
            args.append("--cached")
            if head.status != 0 {
                // Unborn repositories have no HEAD yet; diff the index against
                // the repository's empty tree so both SHA-1 and SHA-256 repos work.
                let emptyTree = GitCommandRunner.runData(
                    ["hash-object", "-t", "tree", "/dev/null"], in: repoRoot
                )
                guard emptyTree.status == 0,
                    let treeOID = String(data: emptyTree.stdout, encoding: .utf8)?
                        .trimmingCharacters(in: .whitespacesAndNewlines),
                    !treeOID.isEmpty
                else {
                    let detail = emptyTree.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .failure(.commandFailed(readFailureMessage(detail)))
                }
                args.append(treeOID)
            }
        }
        args += ["--", path]

        let result = GitCommandRunner.runData(args, in: repoRoot)
        if result.truncated {
            return .failure(.truncated)
        }
        guard result.status == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(.commandFailed(readFailureMessage(detail)))
        }
        let fileSet = parsePatch(result.stdout)
        // Worktree diffs run with `--no-renames`, so intent-to-add (`.A`) and
        // worktree rename/copy (`.R`/`.C`) files appear as `/dev/null -> path`
        // creations. Reversing such a hunk with `git apply --reverse` would
        // permanently unlink the worktree file. Keep staged creations intact
        // so unborn repository staging/unstaging continues to work.
        if !staged, isFileCreationHeader(fileSet.fileHeader) {
            return .success(GitFileHunkSet(fileHeader: Data(), hunks: []))
        }
        return .success(fileSet)
    }

    nonisolated static func parsePatch(_ data: Data) -> GitFileHunkSet {
        let rawLines = splitRawLines(data)
        var fileHeader = Data()
        var hunks: [GitDiffHunk] = []
        var sawDiffHeader = false
        var currentHeader: (header: String, rawHeader: Data, oldStart: Int, oldCount: Int, newStart: Int, newCount: Int)?
        var currentLines: [Data] = []

        func finishCurrent() {
            guard let active = currentHeader else { return }
            var digest = SHA256()
            digest.update(data: active.rawHeader)
            digest.update(data: Data([0]))
            for line in currentLines {
                digest.update(data: line)
            }
            let id = digest.finalize().map { String(format: "%02x", $0) }.joined()
            hunks.append(
                GitDiffHunk(
                    id: id,
                    index: hunks.count,
                    header: active.header,
                    rawHeader: active.rawHeader,
                    oldStart: active.oldStart,
                    oldCount: active.oldCount,
                    newStart: active.newStart,
                    newCount: active.newCount,
                    summary: summary(
                        oldStart: active.oldStart, oldCount: active.oldCount,
                        newStart: active.newStart, newCount: active.newCount
                    ),
                    lines: currentLines
                ))
            currentHeader = nil
            currentLines = []
        }

        for rawLine in rawLines {
            if rawLine.starts(with: diffGitHeaderMarker) {
                // Typechanges (`100644 <-> 120000`) emit a deletion block and a
                // creation block; parsing both together corrupts hunk payloads.
                if sawDiffHeader {
                    return GitFileHunkSet(fileHeader: Data(), hunks: [])
                }
                sawDiffHeader = true
            }
            if let parsed = parseHunkHeader(rawLine) {
                finishCurrent()
                currentHeader = (
                    parsed.header, rawLine, parsed.oldStart, parsed.oldCount,
                    parsed.newStart, parsed.newCount
                )
            } else if currentHeader != nil {
                currentLines.append(rawLine)
            } else {
                if symlinkModeHeaderMarkers.contains(where: { rawLine.starts(with: $0) }) {
                    return GitFileHunkSet(fileHeader: Data(), hunks: [])
                }
                fileHeader.append(rawLine)
            }
        }
        finishCurrent()
        return GitFileHunkSet(fileHeader: fileHeader, hunks: hunks)
    }

    private nonisolated static func isFileCreationHeader(_ fileHeader: Data) -> Bool {
        for rawLine in splitRawLines(fileHeader) {
            if rawLine.starts(with: newFileModeMarker) || rawLine.starts(with: devNullOldMarker) {
                return true
            }
        }
        return false
    }

    nonisolated static func singleHunkPatch(from fileSet: GitFileHunkSet, at index: Int) -> Data? {
        guard !fileSet.fileHeader.isEmpty, fileSet.hunks.indices.contains(index) else {
            return nil
        }
        let hunk = fileSet.hunks[index]
        var patch = Data()
        let bodySize = hunk.lines.reduce(0) { $0 + $1.count }
        patch.reserveCapacity(fileSet.fileHeader.count + hunk.rawHeader.count + bodySize)
        patch.append(fileSet.fileHeader)
        patch.append(hunk.rawHeader)
        for line in hunk.lines {
            patch.append(line)
        }
        return patch
    }

    nonisolated static func stageHunk(
        from fileSet: GitFileHunkSet, at index: Int, in repoRoot: String
    ) -> Result<Void, GitHunkError> {
        apply(
            ["apply", "--cached", "--whitespace=nowarn", "-"],
            fileSet: fileSet, at: index, in: repoRoot
        )
    }

    nonisolated static func unstageHunk(
        from fileSet: GitFileHunkSet, at index: Int, in repoRoot: String
    ) -> Result<Void, GitHunkError> {
        apply(
            ["apply", "--cached", "--reverse", "--whitespace=nowarn", "-"],
            fileSet: fileSet, at: index, in: repoRoot
        )
    }

    nonisolated static func discardHunk(
        from fileSet: GitFileHunkSet, at index: Int, in repoRoot: String
    ) -> Result<Void, GitHunkError> {
        apply(
            ["apply", "--reverse", "--whitespace=nowarn", "-"],
            fileSet: fileSet, at: index, in: repoRoot
        )
    }

    nonisolated static func summary(
        oldStart: Int, oldCount: Int, newStart: Int, newCount: Int
    ) -> String {
        if newCount > 0 {
            let end = newStart + newCount - 1
            return newCount == 1 ? "L\(newStart)" : "L\(newStart)–L\(end)"
        }
        if oldCount > 0 {
            let end = oldStart + oldCount - 1
            return oldCount == 1 ? "L\(oldStart)" : "L\(oldStart)–L\(end)"
        }
        return "L\(max(newStart, oldStart))"
    }

    private nonisolated static func apply(
        _ args: [String], fileSet: GitFileHunkSet, at index: Int, in repoRoot: String
    ) -> Result<Void, GitHunkError> {
        guard let patch = singleHunkPatch(from: fileSet, at: index) else {
            return .failure(.invalidHunkIndex)
        }
        let result = GitCommandRunner.runData(args, in: repoRoot, input: patch)
        guard result.status == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if isStaleError(detail) {
                return .failure(
                    .staleHunk(
                        String(
                            localized: "The hunk no longer matches the file. Refresh and try again.",
                            comment: "Shown when git apply rejects a stale or conflicting hunk."
                        )))
            }
            return .failure(.commandFailed(applyFailureMessage(detail)))
        }
        return .success(())
    }

    private nonisolated static func isStaleError(_ stderr: String) -> Bool {
        let lower = stderr.lowercased()
        return lower.contains("patch does not apply")
            || lower.contains("patch failed")
            || lower.contains("does not match index")
            || lower.contains("already exists in index")
            || lower.contains("already exists in working directory")
            || lower.contains("no such file or directory")
    }

    private nonisolated static func readFailureMessage(_ detail: String) -> String {
        let fallback = detail.isEmpty ? "git diff failed" : detail
        return String(
            localized: "Could not read diff hunks: \(fallback)",
            comment: "Diff hunk load error followed by Git stderr."
        )
    }

    private nonisolated static func applyFailureMessage(_ detail: String) -> String {
        let fallback = detail.isEmpty ? "git apply failed" : detail
        return String(
            localized: "Could not apply hunk: \(fallback)",
            comment: "Diff hunk apply error followed by Git stderr."
        )
    }

    private nonisolated static func splitRawLines(_ data: Data) -> [Data] {
        guard !data.isEmpty else { return [] }
        var lines: [Data] = []
        var start = data.startIndex
        while start < data.endIndex {
            if let lf = data[start...].firstIndex(of: 0x0A) {
                let end = data.index(after: lf)
                lines.append(Data(data[start ..< end]))
                start = end
            } else {
                lines.append(Data(data[start...]))
                break
            }
        }
        return lines
    }

    private nonisolated static func parseHunkHeader(
        _ rawLine: Data
    ) -> (header: String, oldStart: Int, oldCount: Int, newStart: Int, newCount: Int)? {
        var trimmed = rawLine
        if trimmed.last == 0x0A { trimmed.removeLast() }
        if trimmed.last == 0x0D { trimmed.removeLast() }
        guard trimmed.starts(with: hunkHeaderMarker) else { return nil }
        let text = String(decoding: trimmed, as: UTF8.self)
        let range = NSRange(text.startIndex..., in: text)
        guard let match = hunkHeaderRegex.firstMatch(in: text, range: range) else { return nil }
        func number(_ group: Int, default defaultValue: Int) -> Int {
            guard let groupRange = Range(match.range(at: group), in: text) else {
                return defaultValue
            }
            return Int(text[groupRange]) ?? defaultValue
        }
        return (
            header: text,
            oldStart: number(1, default: 0),
            oldCount: number(2, default: 1),
            newStart: number(3, default: 0),
            newCount: number(4, default: 1)
        )
    }
}
