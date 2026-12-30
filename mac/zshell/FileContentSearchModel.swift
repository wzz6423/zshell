//
//  FileContentSearchModel.swift
//  zshell
//

import AppKit
import Combine
import Darwin
import Foundation

/// File-content search over the Files panel's project directory: BSD grep
/// (`/usr/bin/grep -r -n -I`) in literal (`-F`) or extended-regex (`-E`)
/// mode, with optional whole-word (`-w`) and include/exclude glob filters,
/// streamed through `Process` + `Pipe` so results appear on a ~200 ms cadence
/// instead of after the whole tree is scanned. One search runs at a time;
/// reaching the match cap terminates grep, and re-rooting the panel cancels it.
@MainActor
final class FileContentSearchModel: ObservableObject {

    /// One matched line: the path relative to the project root, its 1-based
    /// line number, and the matched line content (length-capped for display).
    nonisolated struct Match: Identifiable, Equatable, Sendable {
        let id: Int
        let path: String
        let line: Int
        let content: String
    }

    /// Directories grep never descends into — build, dependency, and tooling
    /// artifacts that dominate large trees. One `--exclude-dir` per entry.
    static let excludedDirectories: [String] = [
        ".git", "node_modules", ".build", "dist", "target", "vendor",
        "DerivedData", "Pods", ".venv", "__pycache__", ".cache",
    ]
    /// Hard cap on collected matches; grep is terminated once it is reached.
    static let maxMatches = 2000
    /// Hard cap on parsed glob patterns per filter field so `ARG_MAX` stays bounded.
    nonisolated static let maxGlobsPerField = 32
    /// Cadence between UI flushes of streamed matches.
    private static let flushInterval: TimeInterval = 0.2
    /// Line content is capped in characters for display (bytes are capped
    /// while parsing, so multi-megabyte minified lines stay bounded).
    private static let maxContentLength = 240
    /// Files the editor refuses to open (see `FileTab`) have no line to
    /// reveal, so mapping a grep line to a caret offset skips them.
    private nonisolated static let maxRevealFileBytes = 5 << 20

    /// Root the search is anchored to — the Files panel's project directory.
    @Published private(set) var rootPath = ""
    /// Only grep and the scope label follow the folder. Hits still open relative to rootPath.
    @Published private(set) var folderPath: String?
    var searchPath: String { folderPath ?? rootPath }
    /// The query survives deactivating the search row and re-rooting.
    @Published var query = ""
    /// Off by default, mapping to grep's `-i`.
    @Published var isCaseSensitive = false
    /// Off by default; when true, passes `-w` to match whole words only.
    @Published var isWholeWord = false
    /// Off by default (`-F`); when true, passes `-E` for POSIX extended regex.
    @Published var isRegularExpression = false
    /// Comma-separated file basename globs passed via `--include=`.
    @Published var includeGlobs = ""
    /// Comma-separated file basename globs (`--exclude=`) or trailing-slash
    /// directory names (`--exclude-dir=`).
    @Published var excludeGlobs = ""
    /// Whether either glob filter contains at least one usable pattern.
    var hasActiveFileFilters: Bool {
        !Self.parsedGlobs(from: includeGlobs).isEmpty
            || !Self.parsedGlobs(from: excludeGlobs).isEmpty
    }
    @Published private(set) var isActive = false
    /// One-shot focus request, set by `activate()` and consumed by the
    /// mounting search panel — so returning to the Files tab while a search
    /// is showing does not steal focus from wherever the user works.
    private(set) var needsFocus = false

    /// Hands the one-shot focus request to the mounting search panel and
    /// consumes it.
    func consumeFocusRequest() -> Bool {
        defer { needsFocus = false }
        return needsFocus
    }
    @Published private(set) var isRunning = false
    /// Set when grep was terminated because it reached the match cap.
    @Published private(set) var isTruncated = false
    /// Set when the user stopped a still-running search.
    @Published private(set) var wasStopped = false
    @Published private(set) var matches: [Match] = []
    /// Why grep could not run, or its first stderr line when it failed
    /// without producing matches. Verbatim process output, not localized.
    @Published private(set) var failureMessage: String?

    /// The running grep and its output buffer. Spawn, stop, and flush happen
    /// on the main actor; `deinit` terminates any surviving child process. The
    /// pipe handlers only feed the lock-guarded buffer and request work.
    private nonisolated(unsafe) var process: Process?
    private var buffer: MatchBuffer?
    private var flushScheduled = false
    /// Guard against a replaced search's late termination handler touching
    /// the state of the run that replaced it.
    private var runID = 0
    var resultRevision: Int { runID }
    private let grepExecutableURL: URL
    private let makeReaderGroup: () -> DispatchGroup
    private var settingsObservation: AnyCancellable?

    init(
        grepExecutableURL: URL = URL(fileURLWithPath: "/usr/bin/grep"),
        makeReaderGroup: @escaping () -> DispatchGroup = { DispatchGroup() }
    ) {
        self.grepExecutableURL = grepExecutableURL
        self.makeReaderGroup = makeReaderGroup
        settingsObservation = AppSettings.shared.$disabledCommands
            .map { $0.contains(.searchFileContents) }.removeDuplicates()
            .sink { [weak self] disabled in
                guard disabled, let self else { return }
                self.runID += 1
                self.deactivate()
                self.buffer = nil
                self.isRunning = false
                self.flushScheduled = false
            }
    }

    deinit {
        if let process, process.isRunning {
            process.terminate()
        }
    }

    // MARK: - Visibility

    /// Shows the search row in place of the file tree.
    func activate(in folder: String? = nil) {
        guard AppSettings.shared.isCommandEnabled(.searchFileContents) else { return }
        if folderPath != folder {
            folderPath = folder
            cancelAndClear()
        }
        if let folder, !isSearchableFolder(folder) {
            failureMessage = String(localized: "The selected directory is no longer available.")
        }
        isActive = true
        needsFocus = true
    }

    /// Hides the search row (restoring the tree) and stops a running search.
    func deactivate() {
        isActive = false
        needsFocus = false
        if folderPath != nil {
            folderPath = nil
            cancelAndClear()
        } else {
            stop()
        }
    }

    func toggle() {
        if isActive { deactivate() } else { activate() }
    }

    // MARK: - Search

    /// Re-anchors the search to the Files panel's root. A root change — a
    /// project switch, or the panels following the terminal elsewhere —
    /// cancels a running grep and drops the results, which belong to the
    /// root they ran in. The query and search options survive.
    func sync(root: String) {
        guard root != rootPath else { return }
        rootPath = root
        folderPath = nil
        cancelAndClear()
    }

    private func isSearchableFolder(_ folder: String) -> Bool {
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard rootPath.unicodeScalars.first == "/", !folder.utf8.contains(0), folder.utf8.starts(with: prefix.utf8) else { return false }
        let relative = String(decoding: folder.utf8.dropFirst(prefix.utf8.count), as: UTF8.self)
        guard !relative.isEmpty, (relative as NSString).pathComponents.allSatisfy({ $0 != "/" && $0 != "." && $0 != ".." }) else {
            return false
        }
        // The project root itself can be an alias (e.g. /tmp), but no component below it may redirect grep.
        let parent = open(rootPath, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard parent >= 0 else { return false }
        defer { close(parent) }
        let child = openat(parent, relative, O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard child >= 0 else { return false }
        close(child)
        return true
    }

    /// Parses a comma-separated glob list into safe, bounded patterns.
    /// Entries containing NUL or embedded line breaks are dropped so control
    /// characters cannot reach grep arguments, and each field is capped at
    /// `maxGlobsPerField` patterns to stay well below `ARG_MAX`.
    nonisolated static func parsedGlobs(from raw: String) -> [String] {
        var result: [String] = []
        result.reserveCapacity(min(8, maxGlobsPerField))
        for part in raw.split(separator: ",", omittingEmptySubsequences: true) {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                !trimmed.unicodeScalars.contains(where: { $0 == "\0" || $0 == "\n" || $0 == "\r" })
            else { continue }
            result.append(trimmed)
            if result.count == maxGlobsPerField { break }
        }
        return result
    }

    /// BSD grep treats newlines in `-e` as separate patterns, so a
    /// trailing newline becomes an empty pattern matching every line.
    private static func sanitizedPattern(from query: String) -> String {
        query.unicodeScalars
            .split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .map { String(String.UnicodeScalarView($0)) }
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? ""
    }

    /// Runs the current query against the current root. No-op while the
    /// query is empty — an empty pattern would match every line of every
    /// file.
    func run() {
        let pattern = Self.sanitizedPattern(from: query)
        guard AppSettings.shared.isCommandEnabled(.searchFileContents),
            !pattern.isEmpty,
            !rootPath.isEmpty
        else { return }
        // A directory can disappear or become a link while the user is typing.
        if let folderPath, !isSearchableFolder(folderPath) {
            cancelAndClear()
            failureMessage = String(localized: "The selected directory is no longer available.")
            return
        }
        stopProcess()
        startProcess(pattern: pattern, root: searchPath)
    }

    /// Stops a running search, keeping whatever matches already arrived.
    func stop() {
        guard isRunning else { return }
        wasStopped = true
        stopProcess()
    }

    /// Replaces the in-flight search and its results with a clean slate.
    private func cancelAndClear() {
        // Orphan the in-flight termination handling: a cancelled search owns
        // no state afterwards, so grep's late SIGTERM exit must neither land
        // in the fresh state nor surface as a failure.
        runID += 1
        stopProcess()
        buffer = nil
        flushScheduled = false
        isRunning = false
        matches = []
        isTruncated = false
        wasStopped = false
        failureMessage = nil
    }

    // MARK: - grep process

    private func startProcess(pattern: String, root: String) {
        matches = []
        isTruncated = false
        wasStopped = false
        failureMessage = nil
        runID += 1
        flushScheduled = false
        let runID = self.runID
        isRunning = true

        let buffer = MatchBuffer(
            root: rootPath,
            maxMatches: Self.maxMatches,
            maxContentLength: Self.maxContentLength
        )
        self.buffer = buffer

        let process = Process()
        process.executableURL = grepExecutableURL
        // -F keeps the query literal while -E enables POSIX extended regex;
        // -I skips binary files, which the editor could not show a hit in
        // anyway. -D skip avoids blocking on FIFOs and reading devices during
        // recursive traversal.
        var arguments = [
            "-r", "-n", "-I", isRegularExpression ? "-E" : "-F",
            "-H", "--null", "-D", "skip",
        ]
        // BSD grep -r defaults to -p (follows no symlinks, not even root).
        // -O follows a symlinked project root while leaving subtree links untouched.
        // Scoped folder searches already validated real directories via O_NOFOLLOW_ANY.
        if folderPath == nil { arguments.append("-O") }
        if !isCaseSensitive { arguments.append("-i") }
        if isWholeWord { arguments.append("-w") }
        for directory in Self.excludedDirectories {
            arguments.append("--exclude-dir=\(directory)")
        }
        for glob in Self.parsedGlobs(from: includeGlobs) {
            arguments.append("--include=\(glob)")
        }
        for glob in Self.parsedGlobs(from: excludeGlobs) {
            if glob.hasSuffix("/") {
                var directory = glob
                while directory.hasSuffix("/") { directory.removeLast() }
                if !directory.isEmpty {
                    arguments.append("--exclude-dir=\(directory)")
                }
            } else {
                arguments.append("--exclude=\(glob)")
            }
        }
        // -e keeps a query that starts with "-" a pattern, not an option.
        arguments += ["-e", pattern, root]
        process.arguments = arguments

        let stdout = Pipe()
        process.standardOutput = stdout
        let stderr = Pipe()
        process.standardError = stderr
        let readers = makeReaderGroup()
        readers.enter()
        readers.enter()
        process.terminationHandler = { [weak self] process in
            let terminationStatus = process.terminationStatus
            // Process exit can arrive before the pipes deliver their last chunk.
            readers.notify(queue: .main) { [weak self] in
                guard let model = self else { return }
                assumeMainActor {
                    model.processDidTerminate(exitStatus: terminationStatus, ofRun: runID)
                }
            }
        }

        do {
            try process.run()
        } catch {
            // Clear the handler before discarding an unlaunched Process so Foundation
            // does not retain the closure and its captured group, and balance both
            // reader entries since neither pipe-reader thread starts.
            process.terminationHandler = nil
            readers.leave()
            readers.leave()
            isRunning = false
            self.buffer = nil
            failureMessage = String(localized: "Search failed")
            return
        }
        self.process = process

        let stdoutReader = Thread { [weak self] in
            defer { readers.leave() }
            let handle = stdout.fileHandleForReading
            while let chunk = try? handle.read(upToCount: 16_384), !chunk.isEmpty {
                buffer.ingest(chunk)
                self?.requestFlush(ofRun: runID)
                if buffer.hasReachedLimit() {
                    self?.stopAtLimitFromHandler(ofRun: runID)
                }
            }
        }
        stdoutReader.qualityOfService = .userInitiated
        stdoutReader.start()
        // Drained so a chatty grep (unreadable paths, and so on) cannot fill
        // the pipe and stall; kept only to explain a failed search.
        let stderrReader = Thread {
            defer { readers.leave() }
            let handle = stderr.fileHandleForReading
            while let chunk = try? handle.read(upToCount: 8_192), !chunk.isEmpty {
                buffer.appendError(chunk)
            }
        }
        stderrReader.qualityOfService = .utility
        stderrReader.start()
    }

    /// Terminates the running grep, if any. Its termination handler still
    /// fires and performs the final flush under its run ID.
    private func stopProcess() {
        guard let process else { return }
        self.process = nil
        if process.isRunning {
            process.terminate()
        }
    }

    private func processDidTerminate(exitStatus: Int32, ofRun runID: Int) {
        guard runID == self.runID, AppSettings.shared.isCommandEnabled(.searchFileContents) else { return }
        isRunning = false
        process = nil
        buffer?.ingestFragmentEnd()
        flushPending()
        // grep exits 2 on errors (exit 1 is just "no matches"); a SIGTERM
        // from stop() or the match cap also reports > 1, so only an error
        // that ends a search with no results surfaces as a failure.
        if exitStatus > 1, !isTruncated, !wasStopped, matches.isEmpty {
            let detail = (buffer?.errorText ?? "").split(separator: "\n").first
            failureMessage =
                detail.map(String.init)
                ?? String(localized: "Search failed")
        }
        buffer = nil
    }

    // MARK: - Throttled flush

    /// Called from grep's stdout handler; coalesces into ~200 ms main-actor
    /// batches so a fast stream never floods the UI.
    private nonisolated func requestFlush(ofRun runID: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            assumeMainActor {
                guard runID == self.runID, AppSettings.shared.isCommandEnabled(.searchFileContents) else { return }
                self.scheduleFlush()
            }
        }
    }

    private func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        let runID = self.runID
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flushInterval) { [weak self] in
            guard let self else { return }
            assumeMainActor {
                guard runID == self.runID else { return }
                self.flushPending()
            }
        }
    }

    /// Moves buffered matches into the published list, respecting the cap,
    /// and terminates grep when it has produced more than the cap.
    private func flushPending() {
        flushScheduled = false
        guard AppSettings.shared.isCommandEnabled(.searchFileContents), let buffer else { return }
        let room = Self.maxMatches - matches.count
        guard room > 0 else {
            finishAtLimit()
            return
        }
        let taken = buffer.takePending(max: room)
        if !taken.isEmpty {
            matches.append(contentsOf: taken)
        }
        if buffer.hasReachedLimit() {
            finishAtLimit()
        }
    }

    /// Marks results truncated, delivers whatever fits under the cap, and
    /// stops grep — the search is over once the cap is reached.
    private func finishAtLimit() {
        guard !isTruncated else { return }
        isTruncated = true
        flushPending()
        stopProcess()
    }

    /// Called from grep's stdout handler once the buffer reports the cap.
    private nonisolated func stopAtLimitFromHandler(ofRun runID: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            assumeMainActor {
                guard runID == self.runID, AppSettings.shared.isCommandEnabled(.searchFileContents) else { return }
                self.finishAtLimit()
            }
        }
    }

    // MARK: - Revealing a hit

    /// UTF-16 offset of the start of `line` (1-based) in the file at `path`,
    /// in the same string the editor displays, so a search hit's caret lands
    /// exactly on its matched line. The read and scan run off the main
    /// thread; nil means the line cannot be mapped (unreadable, non-UTF-8,
    /// or past the size the editor opens).
    nonisolated static func lineStartLocation(
        line: Int, filePath: String
    ) async -> Int? {
        guard line >= 1, !Task.isCancelled else { return nil }
        let reader = Task.detached(priority: .userInitiated) {
            Self.revealLocation(line: line, filePath: filePath)
        }
        return await withTaskCancellationHandler {
            let location = await reader.value
            return Task.isCancelled ? nil : location
        } onCancel: {
            reader.cancel()
        }
    }

    private nonisolated static func revealLocation(line: Int, filePath: String) -> Int? {
        guard !Task.isCancelled else { return nil }
        // A search result can become a FIFO before it is opened; inspect one
        // nonblocking descriptor so replacements cannot redirect the read.
        let descriptor = open(filePath, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0,
            metadata.st_mode & S_IFMT == S_IFREG,
            metadata.st_size >= 0, metadata.st_size <= maxRevealFileBytes
        else { return nil }

        do {
            var data = Data()
            data.reserveCapacity(Int(metadata.st_size))
            while data.count <= maxRevealFileBytes {
                try Task.checkCancellation()
                let remaining = min(64 << 10, maxRevealFileBytes + 1 - data.count)
                guard let chunk = try handle.read(upToCount: remaining), !chunk.isEmpty else { break }
                data.append(chunk)
            }
            guard data.count <= maxRevealFileBytes,
                try handle.seekToEnd() == UInt64(data.count),
                !Task.isCancelled,
                let text = String(data: data, encoding: .utf8)
            else { return nil }
            return lineStartLocation(ofLine: line, in: text)
        } catch {
            return nil
        }
    }

    private nonisolated static func lineStartLocation(ofLine line: Int, in text: String) -> Int? {
        guard line >= 1 else { return nil }
        var offset = 0
        var currentLine = 1
        for scalar in text.unicodeScalars {
            if currentLine == line { return offset }
            offset += scalar.value > 0xFFFF ? 2 : 1
            if scalar == "\n" { currentLine += 1 }
        }
        return currentLine == line ? offset : nil
    }
}

/// Accumulates grep's output between throttled UI flushes. All state is
/// lock-guarded: it is written from grep's pipe handler queues and read on
/// the main actor.
private nonisolated final class MatchBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private var fragment: [UInt8] = []
    private var hasPathSeparator = false
    private var pending: [FileContentSearchModel.Match] = []
    private var deliveredCount = 0
    private var nextID = 0
    private var errorData = Data()
    private var reachedLimit = false

    /// Long lines are capped while parsing so a multi-megabyte minified line
    /// cannot grow the buffer; the path and line number sit at the front.
    private nonisolated static let maxLineBytes = 65536
    private nonisolated static let maxErrorBytes = 4096

    /// Root matches are reported relative to; fixed per run, because a root
    /// change cancels the run.
    private let rootPrefix: [UInt8]
    private let maxMatches: Int
    private let maxContentLength: Int

    init(root: String, maxMatches: Int, maxContentLength: Int) {
        // Match Process's filesystem encoding. A leading combining mark in a name
        // can join the preceding slash into one Swift Character.
        let prefix = root.hasSuffix("/") ? root : root + "/"
        rootPrefix = Array(String(cString: (prefix as NSString).fileSystemRepresentation).utf8)
        self.maxMatches = maxMatches
        self.maxContentLength = maxContentLength
    }

    func hasReachedLimit() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return reachedLimit
    }

    /// Parses one stdout chunk into complete matches. A trailing partial
    /// line is held back until `ingestFragmentEnd()`. Called from grep's
    /// stdout handler queue.
    func ingest(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        for byte in chunk {
            if byte == 0x0A, hasPathSeparator {
                appendLine(fragment)
                fragment.removeAll(keepingCapacity: true)
                hasPathSeparator = false
            } else if fragment.count < Self.maxLineBytes {
                // The path and line number sit at the front of the line, so
                // dropping the tail of an oversized line still yields a
                // usable (byte-capped) content preview.
                fragment.append(byte)
                if byte == 0 { hasPathSeparator = true }
            }
        }
        if !reachedLimit, deliveredCount + pending.count >= maxMatches {
            reachedLimit = true
        }
    }

    /// Emits the final line when grep's output ended without a newline.
    func ingestFragmentEnd() {
        lock.lock()
        defer { lock.unlock() }
        guard !fragment.isEmpty else { return }
        appendLine(fragment)
        fragment.removeAll(keepingCapacity: true)
        hasPathSeparator = false
    }

    /// Moves up to `max` buffered matches out, in order. Called on the main
    /// actor during throttled flushes.
    func takePending(max: Int) -> [FileContentSearchModel.Match] {
        lock.lock()
        defer { lock.unlock() }
        let taken = Array(pending.prefix(max))
        pending.removeFirst(taken.count)
        deliveredCount += taken.count
        if deliveredCount >= maxMatches {
            reachedLimit = true
        }
        return taken
    }

    func appendError(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard errorData.count < Self.maxErrorBytes else { return }
        errorData.append(chunk)
        if errorData.count > Self.maxErrorBytes {
            // Re-based so later appends do not inherit slice indices.
            errorData = Data(errorData.prefix(Self.maxErrorBytes))
        }
    }

    var errorText: String {
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: errorData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `--null` keeps colons and newlines in file names distinct from the
    /// line number and content delimiters.
    private func appendLine(_ bytes: [UInt8]) {
        guard !reachedLimit else { return }
        guard let separator = bytes.firstIndex(of: 0),
            let colon = bytes[(separator + 1)...].firstIndex(of: 0x3A),
            let lineNumber = Int(String(decoding: bytes[(separator + 1) ..< colon], as: UTF8.self))
        else { return }

        guard bytes[..<separator].starts(with: rootPrefix) else { return }
        let path = String(decoding: bytes[rootPrefix.count ..< separator], as: UTF8.self)

        var content = String(decoding: bytes[(colon + 1)...], as: UTF8.self)
        if content.count > maxContentLength {
            content = String(content.prefix(maxContentLength))
        }

        pending.append(
            FileContentSearchModel.Match(
                id: nextID, path: path, line: lineNumber, content: content
            )
        )
        nextID += 1
    }
}
