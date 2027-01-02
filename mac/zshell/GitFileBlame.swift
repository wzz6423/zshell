//
//  GitFileBlame.swift
//  zshell
//

import Foundation

nonisolated struct GitBlameLine: Equatable, Sendable {
    let lineNumber: Int
    let originalLineNumber: Int
    let commitHash: String
    let isUncommitted: Bool
    let author: String
    let authorMail: String?
    let authorTime: Date?
    let summary: String
    let previousHash: String?
    let previousPath: String?
    let filename: String?

    var shortHash: String {
        isUncommitted ? "" : String(commitHash.prefix(7))
    }

    func relativeDate(locale: Locale = AppLocalization.current.locale, relativeTo now: Date = .now) -> String {
        guard let authorTime else { return "" }
        return authorTime.formatted(
            Date.RelativeFormatStyle(presentation: .named, unitsStyle: .abbreviated, locale: locale)
        )
    }
}

nonisolated struct GitFileBlame: Equatable, Sendable {
    let repoRoot: String
    let relativePath: String
    let lines: [Int: GitBlameLine]

    func line(_ number: Int) -> GitBlameLine? {
        lines[number]
    }
}

nonisolated struct GitFileCommit: Identifiable, Equatable, Sendable {
    var id: String { hash }
    let hash: String
    let parentHash: String?
    let author: String
    let authorEmail: String
    let date: Date
    let subject: String
    let status: Character
    let path: String
    let originalPath: String?

    var shortHash: String {
        String(hash.prefix(7))
    }

    func relativeDate(locale: Locale = AppLocalization.current.locale, relativeTo now: Date = .now) -> String {
        date.formatted(
            Date.RelativeFormatStyle(presentation: .named, unitsStyle: .abbreviated, locale: locale)
        )
    }
}

nonisolated struct GitCommitDiffTarget: Equatable, Sendable {
    let repoRoot: String
    let path: String
    let commitHash: String
    let parentHash: String?
    let status: Character
    let origPath: String?
}

nonisolated struct GitFileHistoryResult: Equatable, Sendable {
    let repoRoot: String
    let relativePath: String
    let commits: [GitFileCommit]
}

nonisolated enum GitFileBlameError: LocalizedError, Equatable, Sendable {
    case remoteFile
    case notInRepository
    case untrackedFile
    case truncated
    case cancelled
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .remoteFile:
            return String(
                localized: "Git blame and history are only available for local files",
                comment: "Shown when Git blame or file history is requested for a remote SSH file."
            )
        case .notInRepository:
            return String(
                localized: "File is not inside a Git repository",
                comment: "Shown when Git blame or file history is requested outside a Git repository."
            )
        case .untrackedFile:
            return String(
                localized: "File is not tracked by Git",
                comment: "Shown when Git blame or file history is requested for an untracked or ignored file."
            )
        case .truncated:
            return String(
                localized: "Git output exceeded the size limit",
                comment: "Shown when git blame or git log output is truncated for safety."
            )
        case .cancelled:
            return String(
                localized: "Git operation was cancelled",
                comment: "Shown when a running git blame or git log operation is cancelled."
            )
        case .commandFailed(let detail):
            if detail.isEmpty {
                return String(
                    localized: "Could not read Git information",
                    comment: "Fallback error when git blame or git log fails without stderr details."
                )
            }
            return detail
        }
    }
}

nonisolated enum GitFileBlameLoader {
    static let maxBlameOutputBytes = 8 << 20
    static let maxHistoryOutputBytes = 4 << 20
    static let defaultHistoryLimit = 50
    static let commandTimeout: TimeInterval = 15

    /// Accepts 40-char SHA-1 or 64-char SHA-256 commit IDs emitted by `git blame --porcelain`.
    static func isBlameOID(_ oid: String) -> Bool {
        guard oid.count == 40 || oid.count == 64 else { return false }
        return oid.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (65 ... 70).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    static func isUncommittedOID(_ oid: String) -> Bool {
        isBlameOID(oid) && oid.utf8.allSatisfy { $0 == 0x30 }
    }

    static func decodeLossyUTF8(_ data: Data) -> String {
        String(decoding: data, as: UTF8.self)
    }

    /// Lightweight ancestor check for context-menu gating on the main thread
    /// without spawning a Git process. Handles both `.git` directories and
    /// worktree `.git` pointer files.
    static func hasGitRepositoryAncestor(for path: String) -> Bool {
        guard path.hasPrefix("/") else { return false }
        var directory = (path as NSString).deletingLastPathComponent
        let fm = FileManager.default
        for _ in 0 ..< 64 {
            guard !directory.isEmpty else { return false }
            let marker = (directory as NSString).appendingPathComponent(".git")
            if fm.fileExists(atPath: marker) { return true }
            let parent = (directory as NSString).deletingLastPathComponent
            if parent == directory { return false }
            directory = parent
        }
        return false
    }

    static func loadBlame(for filePath: String) async -> Result<GitFileBlame, GitFileBlameError> {
        if Task.isCancelled { return .failure(.cancelled) }
        let resolved: (repoRoot: String, relativePath: String)
        switch await resolveRepositoryFileAsync(for: filePath) {
        case .success(let value):
            resolved = value
        case .failure(let error):
            return .failure(error)
        }
        if Task.isCancelled { return .failure(.cancelled) }

        let tracked = await runDataAsync(
            ["--literal-pathspecs", "ls-files", "--error-unmatch", "--", resolved.relativePath],
            in: resolved.repoRoot,
            limit: 64 << 10,
            timeout: 5
        )
        if tracked.status == -3 || Task.isCancelled { return .failure(.cancelled) }
        guard tracked.status == 0 else {
            return .failure(.untrackedFile)
        }

        let result = await runDataAsync(
            ["-c", "core.quotePath=false", "--literal-pathspecs", "blame", "--porcelain", "--", resolved.relativePath],
            in: resolved.repoRoot,
            limit: maxBlameOutputBytes,
            timeout: commandTimeout
        )
        if result.status == -3 || Task.isCancelled { return .failure(.cancelled) }
        if result.truncated { return .failure(.truncated) }
        guard result.status == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = detail.lowercased()
            if lower.contains("no such path") || lower.contains("does not have any commits yet") {
                return .failure(.untrackedFile)
            }
            if lower.contains("not a git repository") {
                return .failure(.notInRepository)
            }
            return .failure(.commandFailed(detail))
        }

        let blame = parsePorcelain(
            result.stdout,
            repoRoot: resolved.repoRoot,
            relativePath: resolved.relativePath
        )
        return .success(blame)
    }

    static func loadHistory(
        for filePath: String,
        maxCount: Int = defaultHistoryLimit
    ) async -> Result<GitFileHistoryResult, GitFileBlameError> {
        if Task.isCancelled { return .failure(.cancelled) }
        let resolved: (repoRoot: String, relativePath: String)
        switch await resolveRepositoryFileAsync(for: filePath) {
        case .success(let value):
            resolved = value
        case .failure(let error):
            return .failure(error)
        }
        if Task.isCancelled { return .failure(.cancelled) }

        let tracked = await runDataAsync(
            ["--literal-pathspecs", "ls-files", "--error-unmatch", "--", resolved.relativePath],
            in: resolved.repoRoot,
            limit: 64 << 10,
            timeout: 5
        )
        if tracked.status == -3 || Task.isCancelled { return .failure(.cancelled) }
        guard tracked.status == 0 else {
            return .failure(.untrackedFile)
        }

        let count = max(1, min(maxCount, 500))
        let result = await runDataAsync(
            [
                "-c", "core.quotePath=false",
                "--literal-pathspecs",
                "log",
                "--follow",
                "--name-status",
                "-z",
                "--max-count=\(count)",
                "--format=%x1e%H%x00%P%x00%an%x00%ae%x00%at%x00%s%x00",
                "--",
                resolved.relativePath,
            ],
            in: resolved.repoRoot,
            limit: maxHistoryOutputBytes,
            timeout: commandTimeout
        )
        if result.status == -3 || Task.isCancelled { return .failure(.cancelled) }
        if result.truncated { return .failure(.truncated) }
        guard result.status == 0 else {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = detail.lowercased()
            if lower.contains("does not have any commits yet") {
                return .success(
                    GitFileHistoryResult(
                        repoRoot: resolved.repoRoot,
                        relativePath: resolved.relativePath,
                        commits: []
                    )
                )
            }
            if lower.contains("not a git repository") {
                return .failure(.notInRepository)
            }
            return .failure(.commandFailed(detail))
        }

        let commits = parseHistoryLog(result.stdout, currentPath: resolved.relativePath)
        return .success(
            GitFileHistoryResult(
                repoRoot: resolved.repoRoot,
                relativePath: resolved.relativePath,
                commits: commits
            )
        )
    }

    static func resolveCommitDiffTarget(
        for line: GitBlameLine,
        in blame: GitFileBlame
    ) async -> GitCommitDiffTarget? {
        guard !line.isUncommitted, GitStatusModel.isValidCommitHash(line.commitHash) else { return nil }
        let lookup = await runDataAsync(
            ["rev-list", "--parents", "-n", "1", line.commitHash],
            in: blame.repoRoot,
            limit: 16 << 10,
            timeout: 5
        )
        if lookup.status == -3 || Task.isCancelled { return nil }

        var parentHash: String?
        if lookup.status == 0 {
            let text = decodeLossyUTF8(lookup.stdout)
            if let firstLine = text.split(whereSeparator: \.isNewline).first {
                let tokens = firstLine.split(separator: " ", omittingEmptySubsequences: true)
                if tokens.count >= 2 {
                    let candidate = String(tokens[1])
                    if GitStatusModel.isValidCommitHash(candidate) {
                        parentHash = candidate
                    }
                }
            }
        }

        let path = line.filename ?? blame.relativePath
        let origPath: String?
        let status: Character
        if parentHash == nil {
            origPath = nil
            status = "A"
        } else if let prev = line.previousPath, !prev.isEmpty, prev != path {
            origPath = prev
            status = "R"
        } else {
            origPath = nil
            status = "M"
        }
        return GitCommitDiffTarget(
            repoRoot: blame.repoRoot,
            path: path,
            commitHash: line.commitHash,
            parentHash: parentHash,
            status: status,
            origPath: origPath
        )
    }

    static func commitDiffTarget(
        for commit: GitFileCommit,
        repoRoot: String
    ) -> GitCommitDiffTarget? {
        guard GitStatusModel.isValidCommitHash(commit.hash) else { return nil }
        return GitCommitDiffTarget(
            repoRoot: repoRoot,
            path: commit.path,
            commitHash: commit.hash,
            parentHash: commit.parentHash,
            status: commit.status,
            origPath: commit.originalPath
        )
    }

    /// Parses `git blame --porcelain` output, caching commit headers per OID
    /// because Git omits repeated metadata lines after a commit's first block.
    static func parsePorcelain(
        _ data: Data,
        repoRoot: String,
        relativePath: String
    ) -> GitFileBlame {
        struct CachedMetadata {
            var author = ""
            var authorMail: String?
            var authorTime: Date?
            var summary = ""
            var previousHash: String?
            var previousPath: String?
            var filename: String?
        }

        var cache: [String: CachedMetadata] = [:]
        var lines: [Int: GitBlameLine] = [:]

        var activeOID: String?
        var activeOrigLine = 0
        var activeFinalLine = 0
        var activePreviousHash: String?
        var activePreviousPath: String?
        var activeFilename: String?

        func finishEntry() {
            guard let oid = activeOID, activeFinalLine > 0 else {
                activeOID = nil
                return
            }
            let cached = cache[oid] ?? CachedMetadata()
            let uncommitted = isUncommittedOID(oid)
            let author = uncommitted && cached.author.isEmpty ? "Not Committed Yet" : cached.author
            lines[activeFinalLine] = GitBlameLine(
                lineNumber: activeFinalLine,
                originalLineNumber: activeOrigLine,
                commitHash: oid,
                isUncommitted: uncommitted,
                author: author,
                authorMail: cached.authorMail,
                authorTime: cached.authorTime,
                summary: cached.summary,
                previousHash: activePreviousHash ?? cached.previousHash,
                previousPath: activePreviousPath ?? cached.previousPath,
                filename: activeFilename ?? cached.filename
            )
            activeOID = nil
            activeOrigLine = 0
            activeFinalLine = 0
            activePreviousHash = nil
            activePreviousPath = nil
            activeFilename = nil
        }

        let rawLines = splitLines(data, delimiter: 0x0A)
        for rawLine in rawLines {
            // Content lines always begin with a literal TAB and terminate the current entry.
            if rawLine.first == 0x09 {
                finishEntry()
                continue
            }
            var trimmed = rawLine
            if trimmed.last == 0x0D { trimmed.removeLast() }
            if trimmed.isEmpty { continue }

            let text = decodeLossyUTF8(trimmed)
            if activeOID == nil {
                let parts = text.split(separator: " ", omittingEmptySubsequences: true)
                guard parts.count >= 3 else { continue }
                let oid = String(parts[0])
                guard isBlameOID(oid),
                    let origLine = Int(parts[1]),
                    let finalLine = Int(parts[2]),
                    finalLine > 0
                else { continue }
                activeOID = oid
                activeOrigLine = origLine
                activeFinalLine = finalLine
                activePreviousHash = nil
                activePreviousPath = nil
                activeFilename = nil
                if cache[oid] == nil {
                    cache[oid] = CachedMetadata()
                }
                continue
            }

            guard let oid = activeOID else { continue }
            var metadata = cache[oid] ?? CachedMetadata()
            if text.hasPrefix("author ") {
                metadata.author = String(text.dropFirst("author ".count))
                cache[oid] = metadata
            } else if text.hasPrefix("author-mail ") {
                let mail = String(text.dropFirst("author-mail ".count))
                metadata.authorMail = mail.isEmpty ? nil : mail
                cache[oid] = metadata
            } else if text.hasPrefix("author-time ") {
                if let seconds = TimeInterval(text.dropFirst("author-time ".count)) {
                    metadata.authorTime = Date(timeIntervalSince1970: seconds)
                }
                cache[oid] = metadata
            } else if text.hasPrefix("summary ") {
                metadata.summary = String(text.dropFirst("summary ".count))
                cache[oid] = metadata
            } else if text.hasPrefix("previous ") {
                let rest = text.dropFirst("previous ".count)
                if let space = rest.firstIndex(of: " ") {
                    let prevHash = String(rest[..<space])
                    let prevPath = String(rest[rest.index(after: space)...])
                    if isBlameOID(prevHash) {
                        activePreviousHash = prevHash
                        activePreviousPath = prevPath
                        metadata.previousHash = prevHash
                        metadata.previousPath = prevPath
                        cache[oid] = metadata
                    }
                }
            } else if text.hasPrefix("filename ") {
                let name = String(text.dropFirst("filename ".count))
                activeFilename = name
                metadata.filename = name
                cache[oid] = metadata
            }
        }

        return GitFileBlame(repoRoot: repoRoot, relativePath: relativePath, lines: lines)
    }

    /// Parses `git log --follow --name-status -z --format=%x1e%H%x00%P%x00%an%x00%ae%x00%at%x00%s%x00`.
    static func parseHistoryLog(_ data: Data, currentPath: String) -> [GitFileCommit] {
        guard !data.isEmpty else { return [] }
        let records = splitLines(data, delimiter: 0x1E)
        var commits: [GitFileCommit] = []
        var trackedPath = currentPath

        for record in records where !record.isEmpty {
            let fields = record.split(separator: 0x00, omittingEmptySubsequences: false).map { Data($0) }
            guard fields.count >= 6 else { continue }

            let hash = decodeLossyUTF8(fields[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard GitStatusModel.isValidCommitHash(hash) else { continue }

            let parentsText = decodeLossyUTF8(fields[1])
            let parentHash =
                parentsText
                .split(separator: " ", omittingEmptySubsequences: true)
                .first
                .map(String.init)
                .flatMap { GitStatusModel.isValidCommitHash($0) ? $0 : nil }

            let author = decodeLossyUTF8(fields[2])
            let authorEmail = decodeLossyUTF8(fields[3])
            let timestamp = TimeInterval(decodeLossyUTF8(fields[4]).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            let subject = decodeLossyUTF8(fields[5])

            // Git writes a newline between the pretty format string and `--name-status -z`.
            var statusTokens: [String] = []
            for rawField in fields.dropFirst(6) {
                var trimmed = rawField
                while trimmed.first == 0x0A || trimmed.first == 0x0D {
                    trimmed.removeFirst()
                }
                if trimmed.isEmpty { continue }
                statusTokens.append(decodeLossyUTF8(trimmed))
            }

            let status: Character
            let path: String
            let originalPath: String?
            if let rawStatus = statusTokens.first, let letter = rawStatus.first {
                if (letter == "R" || letter == "C"), statusTokens.count >= 3 {
                    status = letter
                    originalPath = statusTokens[1]
                    path = statusTokens[2]
                    trackedPath = statusTokens[1]
                } else if statusTokens.count >= 2 {
                    status = letter
                    originalPath = nil
                    path = statusTokens[1]
                    trackedPath = statusTokens[1]
                } else {
                    status = letter
                    originalPath = nil
                    path = trackedPath
                }
            } else {
                status = "M"
                originalPath = nil
                path = trackedPath
            }

            commits.append(
                GitFileCommit(
                    hash: hash,
                    parentHash: parentHash,
                    author: author,
                    authorEmail: authorEmail,
                    date: Date(timeIntervalSince1970: timestamp),
                    subject: subject,
                    status: status,
                    path: path,
                    originalPath: originalPath
                )
            )
        }

        return commits
    }

    private static func resolveRepositoryFileAsync(
        for absolutePath: String
    ) async -> Result<(repoRoot: String, relativePath: String), GitFileBlameError> {
        guard absolutePath.hasPrefix("/") else { return .failure(.notInRepository) }
        var isDirectory: ObjCBool = false
        let fm = FileManager.default
        if fm.fileExists(atPath: absolutePath, isDirectory: &isDirectory), isDirectory.boolValue {
            return .failure(.notInRepository)
        }
        let parent = (absolutePath as NSString).deletingLastPathComponent
        guard !parent.isEmpty, fm.fileExists(atPath: parent) else {
            return .failure(.notInRepository)
        }

        let topLevel = await runDataAsync(
            ["rev-parse", "--show-toplevel"],
            in: parent,
            limit: 64 << 10,
            timeout: 5
        )
        if topLevel.status == -3 || Task.isCancelled { return .failure(.cancelled) }
        guard topLevel.status == 0 else { return .failure(.notInRepository) }

        let rawRoot = decodeLossyUTF8(topLevel.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawRoot.isEmpty else { return .failure(.notInRepository) }

        let canonicalRoot = URL(fileURLWithPath: rawRoot).resolvingSymlinksInPath().path
        let canonicalParent = URL(fileURLWithPath: parent).resolvingSymlinksInPath().path
        let fileName = (absolutePath as NSString).lastPathComponent
        let canonicalFile = (canonicalParent as NSString).appendingPathComponent(fileName)

        if let relative = relativePath(for: canonicalFile, under: canonicalRoot) {
            return .success((repoRoot: canonicalRoot, relativePath: relative))
        }
        let resolvedFile = URL(fileURLWithPath: absolutePath).resolvingSymlinksInPath().path
        if let relative = relativePath(for: resolvedFile, under: canonicalRoot) {
            return .success((repoRoot: canonicalRoot, relativePath: relative))
        }
        return .failure(.notInRepository)
    }

    private static func relativePath(for path: String, under rootPath: String) -> String? {
        guard !rootPath.isEmpty else { return nil }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let relative = String(path.dropFirst(prefix.count))
        guard !relative.isEmpty,
            relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({
                !$0.isEmpty && $0 != "." && $0 != ".."
            })
        else { return nil }
        return relative
    }

    private static func runDataAsync(
        _ args: [String],
        in directory: String,
        limit: Int,
        timeout: TimeInterval
    ) async -> GitCommandDataResult {
        // Detached task preserves Swift's cooperative Task.isCancelled inside
        // GitCommandRunner.runData so cancelling the caller terminates Git.
        let task = Task.detached(priority: .userInitiated) {
            GitCommandRunner.runData(args, in: directory, limit: limit, timeout: timeout)
        }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func splitLines(_ data: Data, delimiter: UInt8) -> [Data] {
        guard !data.isEmpty else { return [] }
        var slices: [Data] = []
        var start = data.startIndex
        while start < data.endIndex {
            if let index = data[start...].firstIndex(of: delimiter) {
                slices.append(Data(data[start ..< index]))
                start = data.index(after: index)
            } else {
                slices.append(Data(data[start...]))
                break
            }
        }
        return slices
    }
}
