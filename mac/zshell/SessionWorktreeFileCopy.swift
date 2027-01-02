import Darwin
import Foundation

/// Validates, detects, plans, and safely copies approved local ignored files
/// from a source checkout into a newly created Git worktree.
///
/// Every path traversal walks component-by-component via `openat` with
/// `O_NOFOLLOW` from verified directory descriptors so neither source nor
/// destination symlinks can escape the checkout roots.
nonisolated enum SessionWorktreeFileCopy {
    static let maximumFileCount = 32
    static let maximumFileBytes: Int64 = 10 * 1024 * 1024
    static let maximumTotalBytes: Int64 = 50 * 1024 * 1024
    static let maximumPathBytes = 1024
    static let maximumDetectedFiles = 32
    static let maximumDetectionOutputBytes = 512 * 1024
    static let maximumDetectionEntries = 4_096
    static let detectionTimeout: TimeInterval = 2.0

    private static let copyBufferSize = 64 * 1024

    // Exclude heavy cache/dependency trees so detection stays bounded even in large monorepos.
    private static let excludedDirectoryNames: Set<String> = [
        "node_modules", ".build", "target", "deriveddata", "dist",
        ".next", ".nuxt", ".cache", ".venv", "venv", "__pycache__",
        "pods", "carthage", ".gradle", ".turbo", ".parcel-cache",
        ".pytest_cache", ".mypy_cache", ".swiftpm", "coverage",
        ".output", ".git", ".hg", ".svn",
    ]

    private static let excludedPathspecDirectoryNames: [String] = [
        "node_modules", ".build", "target", "DerivedData", "dist",
        ".next", ".nuxt", ".cache", ".venv", "venv", "__pycache__",
        "Pods", "Carthage", ".gradle", ".turbo", ".parcel-cache",
        ".pytest_cache", ".mypy_cache", ".swiftpm", "coverage", ".output",
    ]

    private static let exactConfigFileNames: Set<String> = [
        ".env", ".env.local", ".env.development", ".env.development.local",
        ".env.production", ".env.production.local", ".env.test", ".env.test.local",
        ".env.staging", ".env.staging.local", ".envrc",
        ".npmrc", ".yarnrc", ".yarnrc.yml", ".pnpmrc", ".pypirc", ".netrc",
        ".tool-versions", ".mise.local.toml", ".dev.vars",
        "local.properties", "local.settings.json",
        "appsettings.local.json", "appsettings.development.json",
        "secrets.json", "secrets.yaml", "secrets.yml", "secrets.toml",
        "docker-compose.override.yml", "docker-compose.override.yaml",
        "compose.override.yml", "compose.override.yaml",
    ]

    enum ValidationError: Error, Equatable, Sendable {
        case emptyPath
        case tooLong
        case controlCharacter
        case absolutePath
        case trailingSlash
        case invalidSegment
        case gitMetadata

        var message: String {
            switch self {
            case .emptyPath:
                return String(localized: "File path cannot be empty.")
            case .tooLong:
                return String(localized: "File path is too long.")
            case .controlCharacter:
                return String(localized: "File path contains control characters.")
            case .absolutePath:
                return String(localized: "Absolute paths are not allowed.")
            case .trailingSlash:
                return String(localized: "Directories are not allowed.")
            case .invalidSegment:
                return String(localized: "Path traversal and empty or dot segments are not allowed.")
            case .gitMetadata:
                return String(localized: "Files inside .git cannot be copied.")
            }
        }
    }

    struct PlannedFile: Equatable, Sendable {
        enum Status: Equatable, Sendable {
            case ready(byteCount: Int64)
            case missing
            case rejected(reason: String)
        }

        let relativePath: String
        let status: Status

        var isReady: Bool {
            if case .ready = status { return true }
            return false
        }
    }

    struct Plan: Equatable, Sendable {
        let repositoryRoot: String
        let sourceRootIdentity: SessionWorktree.FileIdentity?
        let files: [PlannedFile]

        var copyablePaths: [String] {
            files.compactMap { $0.isReady ? $0.relativePath : nil }
        }

        var totalReadyBytes: Int64 {
            files.reduce(0) { sum, file in
                if case .ready(let byteCount) = file.status { return sum + byteCount }
                return sum
            }
        }

        var isEmpty: Bool { files.isEmpty }
    }

    struct Approval: Equatable, Sendable {
        let target: SessionWorktreeService.Creation.Target
        let sourceRepositoryRoot: String
        let sourceRootIdentity: SessionWorktree.FileIdentity
        let paths: [String]
    }

    struct FileResult: Equatable, Sendable {
        enum Outcome: Equatable, Sendable {
            case copied(byteCount: Int64)
            case skippedMissing
            case skippedExisting
            case skippedRejected(reason: String)
            case failed(reason: String)
        }

        let relativePath: String
        let outcome: Outcome
    }

    struct ExecutionReport: Equatable, Sendable {
        let results: [FileResult]

        var copiedCount: Int {
            results.filter {
                if case .copied = $0.outcome { return true }
                return false
            }.count
        }

        var skippedCount: Int {
            results.filter {
                switch $0.outcome {
                case .skippedMissing, .skippedExisting, .skippedRejected: return true
                case .copied, .failed: return false
                }
            }.count
        }

        var failedCount: Int {
            results.filter {
                if case .failed = $0.outcome { return true }
                return false
            }.count
        }

        var hasIssues: Bool {
            skippedCount > 0 || failedCount > 0
        }

        func detailLines() -> [String] {
            results.compactMap { result in
                switch result.outcome {
                case .copied:
                    return nil
                case .skippedMissing:
                    return "\(result.relativePath) — \(String(localized: "Missing"))"
                case .skippedExisting:
                    return "\(result.relativePath) — \(String(localized: "Already exists"))"
                case .skippedRejected(let reason):
                    return "\(result.relativePath) — \(String(localized: "Rejected: \(reason)"))"
                case .failed(let reason):
                    return "\(result.relativePath) — \(String(localized: "Copy failed: \(reason)"))"
                }
            }
        }

        func summaryMessage() -> String? {
            guard hasIssues else { return nil }
            let header = String(localized: "Copied: \(copiedCount) · Skipped: \(skippedCount) · Failed: \(failedCount)")
            let details = detailLines().joined(separator: "\n")
            return details.isEmpty ? header : "\(header)\n\n\(details)"
        }
    }

    /// Rejects absolute paths, empty/control/trailing-slash paths, `.` / `..`
    /// traversal segments, empty `//` segments, and anything inside `.git`.
    static func validateRelativePath(_ rawPath: String) -> Result<String, ValidationError> {
        if rawPath.isEmpty || rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(.emptyPath)
        }
        if rawPath.utf8.count > maximumPathBytes {
            return .failure(.tooLong)
        }
        if rawPath.unicodeScalars.contains(where: { $0.value == 0 || $0.value < 0x20 || $0.value == 0x7F }) {
            return .failure(.controlCharacter)
        }
        if rawPath.hasPrefix("/") {
            return .failure(.absolutePath)
        }
        if rawPath.hasSuffix("/") {
            return .failure(.trailingSlash)
        }
        let segments = rawPath.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.isEmpty else {
            return .failure(.emptyPath)
        }
        for segment in segments {
            if segment.isEmpty || segment == "." || segment == ".." {
                return .failure(.invalidSegment)
            }
        }
        if segments.contains(where: { $0.lowercased() == ".git" }) {
            return .failure(.gitMetadata)
        }
        return .success(rawPath)
    }

    /// Deduplicates exact entries while preserving order.
    static func normalizedUniquePaths(_ rawPaths: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for path in rawPaths where seen.insert(path).inserted {
            result.append(path)
        }
        return result
    }

    static func isLikelyLocalConfigFile(_ relativePath: String) -> Bool {
        guard case .success = validateRelativePath(relativePath) else { return false }
        let segments = relativePath.split(separator: "/")
        guard let fileNameSubstring = segments.last else { return false }
        for directory in segments.dropLast() {
            if excludedDirectoryNames.contains(directory.lowercased()) {
                return false
            }
        }
        let name = fileNameSubstring.lowercased()
        if name.hasSuffix(".example") || name.hasSuffix(".sample") || name.hasSuffix(".template")
            || name.hasSuffix(".dist") || name.contains(".example.") || name.contains(".sample.")
            || name.contains(".template.")
        {
            return false
        }
        if exactConfigFileNames.contains(name) {
            return true
        }
        if name.hasPrefix(".env.") || name.hasPrefix(".dev.vars.") {
            return true
        }
        if name.hasSuffix(".xcconfig") || name.hasSuffix(".local.json") || name.hasSuffix(".local.toml")
            || name.hasSuffix(".local.yaml") || name.hasSuffix(".local.yml") || name.hasSuffix(".local.env")
        {
            return true
        }
        return false
    }

    /// Runs a bounded `git ls-files --others --ignored --exclude-standard -z`
    /// scan to surface common local ignored config files without descending into
    /// build/dependency caches.
    static func detectLocalConfigFiles(
        in repositoryRoot: String,
        excluding alreadyListed: Set<String> = [],
        listIgnored: (@Sendable (String) async -> GitCommandDataResult)? = nil
    ) async -> [PlannedFile] {
        let canonicalRoot = SessionWorktreeService.canonical(repositoryRoot)
        let result: GitCommandDataResult
        if let listIgnored {
            result = await listIgnored(canonicalRoot)
        } else {
            let args = ignoredListArguments()
            result = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(
                        returning: GitCommandRunner.runData(
                            args, in: canonicalRoot,
                            limit: maximumDetectionOutputBytes,
                            timeout: detectionTimeout))
                }
            }
        }
        guard result.status == 0 else { return [] }
        let rootFD = Darwin.open(canonicalRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { return [] }
        defer { Darwin.close(rootFD) }

        // Parse only complete NUL-terminated entries so truncated output never yields a partial filename.
        let rawBytes = result.stdout
        var candidates: [String] = []
        var seen = alreadyListed
        var scanned = 0
        var sliceStart = rawBytes.startIndex
        while sliceStart < rawBytes.endIndex, scanned < maximumDetectionEntries {
            guard let nulIndex = rawBytes[sliceStart...].firstIndex(of: 0) else { break }
            if nulIndex > sliceStart {
                scanned += 1
                let entry = String(decoding: rawBytes[sliceStart ..< nulIndex], as: UTF8.self)
                if !seen.contains(entry), isLikelyLocalConfigFile(entry) {
                    seen.insert(entry)
                    candidates.append(entry)
                }
            }
            sliceStart = rawBytes.index(after: nulIndex)
        }

        candidates.sort { $0.localizedStandardCompare($1) == .orderedAscending }
        var detected: [PlannedFile] = []
        for path in candidates {
            guard detected.count < maximumDetectedFiles else { break }
            if case .success(let valid) = validateRelativePath(path),
                case .ready(let byteCount) = inspectSource(relativePath: valid, inRootFD: rootFD, remainingTotalBytes: maximumTotalBytes)
            {
                detected.append(PlannedFile(relativePath: valid, status: .ready(byteCount: byteCount)))
            }
        }
        return detected
    }

    static func ignoredListArguments() -> [String] {
        var args = ["ls-files", "--others", "--ignored", "--exclude-standard", "-z", "--", "."]
        for directory in excludedPathspecDirectoryNames {
            args.append(":(exclude)\(directory)")
            args.append(":(glob,exclude)**/\(directory)/**")
        }
        return args
    }

    /// Inspects every configured path against `repositoryRoot` without following symlinks.
    static func plan(rawPaths: [String], in repositoryRoot: String) -> Plan {
        let canonicalRoot = SessionWorktreeService.canonical(repositoryRoot)
        let rootIdentity = SessionWorktreeService.fileIdentity(canonicalRoot)
        let rootFD = Darwin.open(canonicalRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        defer { if rootFD >= 0 { Darwin.close(rootFD) } }

        let unique = normalizedUniquePaths(rawPaths)
        var totalReady: Int64 = 0
        var files: [PlannedFile] = []
        files.reserveCapacity(unique.count)

        for (index, rawPath) in unique.enumerated() {
            if index >= maximumFileCount {
                files.append(
                    PlannedFile(
                        relativePath: rawPath,
                        status: .rejected(reason: String(localized: "Exceeds the 32-file limit."))))
                continue
            }
            guard case .success(let validPath) = validateRelativePath(rawPath) else {
                if case .failure(let error) = validateRelativePath(rawPath) {
                    files.append(PlannedFile(relativePath: rawPath, status: .rejected(reason: error.message)))
                }
                continue
            }
            guard rootFD >= 0 else {
                files.append(
                    PlannedFile(
                        relativePath: validPath,
                        status: .rejected(reason: String(localized: "The source repository changed before files could be copied."))))
                continue
            }
            let remaining = maximumTotalBytes - totalReady
            let status = inspectSource(relativePath: validPath, inRootFD: rootFD, remainingTotalBytes: remaining)
            if case .ready(let byteCount) = status {
                totalReady += byteCount
            }
            files.append(PlannedFile(relativePath: validPath, status: status))
        }

        return Plan(repositoryRoot: canonicalRoot, sourceRootIdentity: rootIdentity, files: files)
    }

    /// Verifies source, common Git directory, and destination worktree identities
    /// before copying approved regular files exclusively (never overwriting).
    static func execute(
        _ approval: Approval,
        into worktree: SessionWorktree,
        destinationIdentity: SessionWorktree.FileIdentity
    ) throws -> ExecutionReport {
        guard worktree.path == approval.target.path,
            worktree.branch == approval.target.branch,
            worktree.commonGitDirectory == approval.target.commonGitDirectory,
            let expectedCommonIdentity = approval.target.commonGitIdentity,
            SessionWorktreeService.fileIdentity(worktree.commonGitDirectory) == expectedCommonIdentity
        else {
            throw SessionWorktreeError(
                message: String(localized: "The worktree target changed. Review the copy list and try again."))
        }

        let destRootFD = Darwin.open(worktree.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard destRootFD >= 0 else {
            throw SessionWorktreeError(
                message: String(localized: "The worktree target changed. Review the copy list and try again."))
        }
        defer { Darwin.close(destRootFD) }
        guard directoryIdentity(of: destRootFD) == destinationIdentity else {
            throw SessionWorktreeError(
                message: String(localized: "The worktree target changed. Review the copy list and try again."))
        }

        let sourceRootFD = Darwin.open(approval.sourceRepositoryRoot, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceRootFD >= 0 else {
            throw SessionWorktreeError(
                message: String(localized: "The source repository changed before files could be copied."))
        }
        defer { Darwin.close(sourceRootFD) }
        guard directoryIdentity(of: sourceRootFD) == approval.sourceRootIdentity else {
            throw SessionWorktreeError(
                message: String(localized: "The source repository changed before files could be copied."))
        }

        var results: [FileResult] = []
        var seen = Set<String>()
        var totalCopiedBytes: Int64 = 0
        var processedUniqueCount = 0

        for rawPath in approval.paths {
            guard seen.insert(rawPath).inserted else { continue }
            processedUniqueCount += 1
            if processedUniqueCount > maximumFileCount {
                results.append(
                    FileResult(
                        relativePath: rawPath,
                        outcome: .skippedRejected(reason: String(localized: "Exceeds the 32-file limit."))))
                continue
            }
            guard case .success(let validPath) = validateRelativePath(rawPath) else {
                if case .failure(let error) = validateRelativePath(rawPath) {
                    results.append(FileResult(relativePath: rawPath, outcome: .skippedRejected(reason: error.message)))
                }
                continue
            }
            let remaining = maximumTotalBytes - totalCopiedBytes
            let outcome = copySingleFile(
                relativePath: validPath,
                fromRootFD: sourceRootFD,
                toRootFD: destRootFD,
                remainingTotalBytes: remaining)
            if case .copied(let byteCount) = outcome {
                totalCopiedBytes += byteCount
            }
            results.append(FileResult(relativePath: validPath, outcome: outcome))
        }

        return ExecutionReport(results: results)
    }

    private static func inspectSource(
        relativePath: String,
        inRootFD rootFD: Int32,
        remainingTotalBytes: Int64
    ) -> PlannedFile.Status {
        switch openSourceRegularFile(relativePath: relativePath, fromRootFD: rootFD) {
        case .missing:
            return .missing
        case .rejected(let reason):
            return .rejected(reason: reason)
        case .failed(let reason):
            return .rejected(reason: reason)
        case .opened(let fd, let size, _):
            Darwin.close(fd)
            if size > maximumFileBytes {
                return .rejected(reason: String(localized: "File exceeds the 10 MiB limit."))
            }
            if size > remainingTotalBytes {
                return .rejected(reason: String(localized: "Total copied size exceeds the 50 MiB limit."))
            }
            return .ready(byteCount: size)
        }
    }

    private enum SourceOpenResult {
        case opened(fd: Int32, size: Int64, mode: mode_t)
        case missing
        case rejected(String)
        case failed(String)
    }

    private static func openSourceRegularFile(relativePath: String, fromRootFD rootFD: Int32) -> SourceOpenResult {
        let components = relativePath.split(separator: "/").map(String.init)
        guard let fileName = components.last else {
            return .rejected(ValidationError.emptyPath.message)
        }
        let parentComponents = components.dropLast()
        var currentFD = rootFD
        var ownsCurrentFD = false
        defer { if ownsCurrentFD, currentFD >= 0 { Darwin.close(currentFD) } }

        for component in parentComponents {
            let nextFD = Darwin.openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                let code = errno
                switch code {
                case ENOENT:
                    return .missing
                case ELOOP:
                    return .rejected(String(localized: "Symlinks are not allowed."))
                case ENOTDIR:
                    return .rejected(String(localized: "A parent path is not a directory."))
                default:
                    return .failed(String(localized: "Could not read file: \(posixMessage(code))"))
                }
            }
            if ownsCurrentFD { Darwin.close(currentFD) }
            currentFD = nextFD
            ownsCurrentFD = true
        }

        let fileFD = Darwin.openat(currentFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fileFD < 0 {
            let code = errno
            switch code {
            case ENOENT:
                return .missing
            case ELOOP:
                return .rejected(String(localized: "Symlinks are not allowed."))
            case EISDIR:
                return .rejected(String(localized: "Only regular files can be copied."))
            default:
                return .failed(String(localized: "Could not read file: \(posixMessage(code))"))
            }
        }
        var metadata = stat()
        guard Darwin.fstat(fileFD, &metadata) == 0 else {
            let code = errno
            Darwin.close(fileFD)
            return .failed(String(localized: "Could not read file: \(posixMessage(code))"))
        }
        guard (metadata.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fileFD)
            return .rejected(String(localized: "Only regular files can be copied."))
        }
        let size = max(Int64(0), metadata.st_size)
        return .opened(fd: fileFD, size: size, mode: mode_t(metadata.st_mode & 0o777))
    }

    private static func copySingleFile(
        relativePath: String,
        fromRootFD sourceRootFD: Int32,
        toRootFD destRootFD: Int32,
        remainingTotalBytes: Int64
    ) -> FileResult.Outcome {
        let components = relativePath.split(separator: "/").map(String.init)
        guard let fileName = components.last else {
            return .skippedRejected(reason: ValidationError.emptyPath.message)
        }
        let parentComponents = Array(components.dropLast())

        let sourceOpen = openSourceRegularFile(relativePath: relativePath, fromRootFD: sourceRootFD)
        guard case .opened(let srcFD, let expectedSize, let fileMode) = sourceOpen else {
            switch sourceOpen {
            case .missing: return .skippedMissing
            case .rejected(let reason): return .skippedRejected(reason: reason)
            case .failed(let reason): return .failed(reason: reason)
            case .opened: return .failed(reason: posixMessage(EIO))
            }
        }
        defer { Darwin.close(srcFD) }

        if expectedSize > maximumFileBytes {
            return .skippedRejected(reason: String(localized: "File exceeds the 10 MiB limit."))
        }
        if expectedSize > remainingTotalBytes {
            return .skippedRejected(reason: String(localized: "Total copied size exceeds the 50 MiB limit."))
        }

        // Check destination existence before creating any missing parent folders.
        if let existingOutcome = checkDestinationEntry(parentComponents: parentComponents, fileName: fileName, inRootFD: destRootFD) {
            return existingOutcome
        }

        var createdDirectories: [[String]] = []
        let parentFD: Int32
        switch openOrCreateDestinationParents(
            parentComponents, inRootFD: destRootFD, createdDirectories: &createdDirectories)
        {
        case .opened(let fd):
            parentFD = fd
        case .outcome(let outcome):
            removeEmptyDirectories(createdDirectories, inRootFD: destRootFD)
            return outcome
        }
        let ownsParentFD = !parentComponents.isEmpty
        defer { if ownsParentFD { Darwin.close(parentFD) } }

        // O_CREAT | O_EXCL | O_NOFOLLOW guarantees tracked/existing targets are never overwritten.
        let dstFD = Darwin.openat(
            parentFD, fileName,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            fileMode)
        if dstFD < 0 {
            let code = errno
            removeEmptyDirectories(createdDirectories, inRootFD: destRootFD)
            switch code {
            case EEXIST:
                return .skippedExisting
            case ELOOP:
                return .skippedRejected(reason: String(localized: "Symlinks are not allowed."))
            default:
                return .failed(reason: String(localized: "Could not write file: \(posixMessage(code))"))
            }
        }

        var buffer = [UInt8](repeating: 0, count: copyBufferSize)
        var totalWritten: Int64 = 0
        var copyError: FileResult.Outcome?

        while copyError == nil {
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer -> Int in
                while true {
                    let count = Darwin.read(srcFD, rawBuffer.baseAddress, rawBuffer.count)
                    if count < 0 && errno == EINTR { continue }
                    return count
                }
            }
            if bytesRead == 0 {
                break
            }
            if bytesRead < 0 {
                let code = errno
                copyError = .failed(reason: String(localized: "Could not read file: \(posixMessage(code))"))
                break
            }
            let nextTotal = totalWritten + Int64(bytesRead)
            if nextTotal > maximumFileBytes {
                copyError = .skippedRejected(reason: String(localized: "File exceeds the 10 MiB limit."))
                break
            }
            if nextTotal > remainingTotalBytes {
                copyError = .skippedRejected(reason: String(localized: "Total copied size exceeds the 50 MiB limit."))
                break
            }
            var offset = 0
            while offset < bytesRead {
                let written = buffer.withUnsafeBytes { rawBuffer -> Int in
                    while true {
                        let count = Darwin.write(
                            dstFD, rawBuffer.baseAddress!.advanced(by: offset), bytesRead - offset)
                        if count < 0 && errno == EINTR { continue }
                        return count
                    }
                }
                if written <= 0 {
                    let code = errno
                    copyError = .failed(reason: String(localized: "Could not write file: \(posixMessage(code))"))
                    break
                }
                offset += written
            }
            totalWritten = nextTotal
        }

        Darwin.close(dstFD)
        if let copyError {
            _ = Darwin.unlinkat(parentFD, fileName, 0)
            removeEmptyDirectories(createdDirectories, inRootFD: destRootFD)
            return copyError
        }
        return .copied(byteCount: totalWritten)
    }

    private static func checkDestinationEntry(
        parentComponents: [String],
        fileName: String,
        inRootFD rootFD: Int32
    ) -> FileResult.Outcome? {
        var currentFD = rootFD
        var ownsCurrentFD = false
        defer { if ownsCurrentFD, currentFD >= 0 { Darwin.close(currentFD) } }

        for component in parentComponents {
            let nextFD = Darwin.openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 {
                let code = errno
                switch code {
                case ENOENT:
                    return nil
                case ELOOP:
                    return .skippedRejected(reason: String(localized: "Symlinks are not allowed."))
                case ENOTDIR:
                    return .skippedRejected(reason: String(localized: "A parent path is not a directory."))
                default:
                    return .failed(reason: String(localized: "Could not write file: \(posixMessage(code))"))
                }
            }
            if ownsCurrentFD { Darwin.close(currentFD) }
            currentFD = nextFD
            ownsCurrentFD = true
        }

        var existing = stat()
        if Darwin.fstatat(currentFD, fileName, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            if (existing.st_mode & S_IFMT) == S_IFLNK {
                return .skippedRejected(reason: String(localized: "Symlinks are not allowed."))
            }
            return .skippedExisting
        }
        if errno == ENOENT { return nil }
        return .failed(reason: String(localized: "Could not write file: \(posixMessage(errno))"))
    }

    private enum DestinationParentResult {
        case opened(Int32)
        case outcome(FileResult.Outcome)
    }

    private static func openOrCreateDestinationParents(
        _ parentComponents: [String],
        inRootFD rootFD: Int32,
        createdDirectories: inout [[String]]
    ) -> DestinationParentResult {
        var currentFD = rootFD
        var ownsCurrentFD = false
        var walked: [String] = []

        for component in parentComponents {
            var nextFD = Darwin.openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if nextFD < 0 && errno == ENOENT {
                if Darwin.mkdirat(currentFD, component, 0o755) == 0 {
                    createdDirectories.append(walked + [component])
                } else if errno != EEXIST {
                    let code = errno
                    if ownsCurrentFD { Darwin.close(currentFD) }
                    return .outcome(.failed(reason: String(localized: "Could not write file: \(posixMessage(code))")))
                }
                nextFD = Darwin.openat(currentFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            if nextFD < 0 {
                let code = errno
                if ownsCurrentFD { Darwin.close(currentFD) }
                switch code {
                case ELOOP:
                    return .outcome(.skippedRejected(reason: String(localized: "Symlinks are not allowed.")))
                case ENOTDIR:
                    return .outcome(.skippedRejected(reason: String(localized: "A parent path is not a directory.")))
                default:
                    return .outcome(.failed(reason: String(localized: "Could not write file: \(posixMessage(code))")))
                }
            }
            if ownsCurrentFD { Darwin.close(currentFD) }
            currentFD = nextFD
            ownsCurrentFD = true
            walked.append(component)
        }
        return .opened(currentFD)
    }

    private static func removeEmptyDirectories(_ directories: [[String]], inRootFD rootFD: Int32) {
        for components in directories.reversed() {
            guard let leaf = components.last else { continue }
            var currentFD = rootFD
            var ownsCurrentFD = false
            var ok = true
            for parent in components.dropLast() {
                let nextFD = Darwin.openat(currentFD, parent, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if nextFD < 0 {
                    ok = false
                    break
                }
                if ownsCurrentFD { Darwin.close(currentFD) }
                currentFD = nextFD
                ownsCurrentFD = true
            }
            if ok {
                _ = Darwin.unlinkat(currentFD, leaf, AT_REMOVEDIR)
            }
            if ownsCurrentFD { Darwin.close(currentFD) }
        }
    }

    private static func directoryIdentity(of descriptor: Int32) -> SessionWorktree.FileIdentity? {
        var value = stat()
        guard Darwin.fstat(descriptor, &value) == 0, value.st_mode & S_IFMT == S_IFDIR else { return nil }
        return SessionWorktree.FileIdentity(device: value.st_dev, inode: value.st_ino)
    }

    private static func posixMessage(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        if strerror_r(code, &buffer, buffer.count) == 0 {
            let end = buffer.firstIndex(of: 0) ?? buffer.endIndex
            return String(decoding: buffer[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
        }
        return "POSIX error \(code)"
    }
}
