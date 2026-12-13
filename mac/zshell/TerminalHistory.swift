//
//  TerminalHistory.swift
//  zshell
//

import AppKit
import Darwin
import Foundation

/// Captures styled history from a backend's in-memory VT tail or validated
/// screen export without reaching into the emulator's grid.
enum TerminalHistorySerializer {
    nonisolated enum CaptureResult: Sendable {
        case captured(String?)
        case failed
    }

    private static let reset = "\u{1b}[0m"

    nonisolated struct LogCapture: Sendable {
        private let file: CaptureFile

        enum ReadFailure: Error { case unreadable, tooLarge }

        fileprivate init(file: CaptureFile) { self.file = file }

        /// The emulator has already interpreted VT. Only its styled dump is
        /// normalized here, on the search worker rather than the UI thread.
        func read() -> String? {
            defer { removeCaptureFile(file) }
            guard let data = try? Data(contentsOf: file.fileURL),
                let text = String(data: data, encoding: .utf8)
            else { return nil }
            return plainLogText(in: text)
        }

        func read(maxBytes: Int) throws -> String {
            defer { removeCaptureFile(file) }
            guard maxBytes > 0, maxBytes < Int.max else { throw ReadFailure.tooLarge }
            guard let handle = try? FileHandle(forReadingFrom: file.fileURL) else { throw ReadFailure.unreadable }
            defer { try? handle.close() }
            guard let size = try? handle.seekToEnd() else { throw ReadFailure.unreadable }
            guard size <= UInt64(maxBytes) else { throw ReadFailure.tooLarge }
            do { try handle.seek(toOffset: 0) } catch { throw ReadFailure.unreadable }
            guard let data = try? handle.read(upToCount: maxBytes + 1) else { throw ReadFailure.unreadable }
            guard data.count <= maxBytes else { throw ReadFailure.tooLarge }
            guard let text = String(data: data, encoding: .utf8) else { throw ReadFailure.unreadable }
            return plainLogText(in: text)
        }

        func discard() { removeCaptureFile(file) }
    }

    @MainActor
    static func takeLogCapture(from surface: any TerminalBackendSurface) -> LogCapture? {
        validatedCaptureFile(for: surface.exportScreenFile()).map { LogCapture(file: $0) }
    }

    nonisolated static func plainLogText(in text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            // Alacritty keeps a printed tab as one '\t' cell before the blank
            // cells it skips; index it as the blank it draws, like its reveal.
            .map { visibleText(in: String($0).replacingOccurrences(of: "\t", with: " ")) }
            .joined(separator: "\n")
    }

    /// Captures the screen and scrollback a backend exports, keeping at most
    /// the last `maxLines` rows.
    @MainActor
    static func capture(
        from surface: any TerminalBackendSurface, maxLines: Int
    ) -> CaptureResult {
        guard maxLines > 0 else { return .failed }
        if let tail = surface.historyTail(maxLines: maxLines),
            case .captured(let history) = normalizedHistory(from: tail.text, maxLines: maxLines, truncated: tail.truncated)
        {
            return .captured(history)
        }
        guard let captureFile = validatedCaptureFile(for: surface.exportScreenFile()) else { return .failed }
        defer { removeCaptureFile(captureFile) }

        guard let capturedVT = try? String(contentsOf: captureFile.fileURL, encoding: .utf8) else {
            return .failed
        }
        return normalizedHistory(from: capturedVT, maxLines: maxLines, truncated: false)
    }

    /// Plain visible rows for the Ctrl-Tab thumbnail. This uses the backend's
    /// screen export instead of AppKit bitmap caching because a framebuffer-
    /// only Metal layer cannot be captured reliably. Only the tail of a large
    /// export is read, keeping interactive tab switching bounded even when a
    /// session has megabytes of scrollback.
    @MainActor
    static func previewText(
        from surface: any TerminalBackendSurface,
        maxLines: Int,
        maxColumns: Int
    ) -> String? {
        guard maxLines > 0, maxColumns > 0,
            let captureFile = validatedCaptureFile(for: surface.exportScreenFile())
        else { return nil }
        defer { removeCaptureFile(captureFile) }

        guard let handle = try? FileHandle(forReadingFrom: captureFile.fileURL) else {
            return nil
        }
        defer { try? handle.close() }

        // Enough for many full terminal viewports, while staying cheap if the
        // exported file contains Zshell's full scrollback allowance.
        let byteLimit: UInt64 = 128 * 1024
        guard let end = try? handle.seekToEnd() else { return nil }
        let start = end > byteLimit ? end - byteLimit : 0
        do {
            try handle.seek(toOffset: start)
        } catch {
            return nil
        }
        guard let data = try? handle.read(upToCount: Int(end - start)),
            !data.isEmpty
        else { return nil }

        var capture = String(decoding: data, as: UTF8.self)
        // A tail read can start halfway through a UTF-8 scalar or ANSI run.
        // Discard its first partial row so no fragment reaches the thumbnail.
        if start > 0, let newline = capture.firstIndex(of: "\n") {
            capture.removeSubrange(...newline)
        }
        capture =
            capture
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var lines =
            capture
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { visibleText(in: String($0)) }

        while let last = lines.last,
            last.trimmingCharacters(in: .whitespaces).isEmpty
        {
            lines.removeLast()
        }
        guard !lines.isEmpty else { return nil }

        return lines.suffix(maxLines).map { line in
            var cropped = String(line.prefix(maxColumns))
            while cropped.last == " " || cropped.last == "\t" {
                cropped.removeLast()
            }
            return cropped
        }
        .joined(separator: "\n")
    }

    /// A positive-only probe for a primary-buffer scrollback snapshot. A
    /// backend does not export scrollback while an alternate buffer is active,
    /// but an empty primary buffer also produces no file, so false is
    /// inconclusive.
    @MainActor
    static func hasPrimaryScrollback(_ surface: any TerminalBackendSurface) -> Bool {
        guard
            let captureFile = validatedCaptureFile(
                for: surface.exportScrollbackFile()
            )
        else { return false }
        removeCaptureFile(captureFile)
        return true
    }

    /// The root shell owns the primary screen only while it is the foreground
    /// process.
    ///
    /// `promptStart` is not a capture point. Alacritty emits that marker for
    /// prompt redraws, and a full screen export each time is extra I/O. The
    /// shell emits the finished-command marker after the command returns, so
    /// that refresh runs on the primary screen and includes the command's
    /// output.
    ///
    /// An alternate screen is not exported. There is no backend API for the
    /// hidden primary grid while a TUI is visible, and capturing the visible
    /// screen would replace shell scrollback with the TUI. A finished command
    /// whose foreground pid is not the root shell leaves the cached snapshot
    /// untouched.
    nonisolated static func rootShellIsForeground(
        shellPID: pid_t?, foregroundPID: pid_t?
    ) -> Bool {
        shellPID != nil && foregroundPID == shellPID
    }

    /// Replaces the cached shell scrollback when a command has just returned
    /// to the root shell. A TUI must not overwrite that cache.
    @MainActor
    static func refreshSnapshotAfterCommandFinished(
        _ snapshot: inout String?,
        from surface: any TerminalBackendSurface,
        shellPID: pid_t?,
        foregroundPID: pid_t?,
        maxLines: Int
    ) {
        guard rootShellIsForeground(shellPID: shellPID, foregroundPID: foregroundPID) else {
            return
        }
        storeCapturedScreen(into: &snapshot, from: surface, maxLines: maxLines)
    }

    /// Applies the screen captured at completion, never a later TUI screen.
    /// A failed foreground query cannot authorize replacing the cache.
    @MainActor
    static func storeFinishedCommandCapture(
        _ capture: CaptureResult,
        into snapshot: inout String?,
        shellPID: pid_t?,
        foregroundPID: pid_t?
    ) {
        guard rootShellIsForeground(shellPID: shellPID, foregroundPID: foregroundPID),
            case .captured(let captured) = capture
        else { return }
        snapshot = captured
    }

    /// Snapshot for quit and last-window close. The alternate-screen guard
    /// stays: no scrollback export and a non-shell foreground return the
    /// cache without reading the visible screen.
    @MainActor
    static func liveHistorySnapshot(
        _ snapshot: inout String?,
        from surface: any TerminalBackendSurface,
        shellPID: pid_t?,
        foregroundPID: pid_t?,
        maxLines: Int
    ) -> String? {
        if !rootShellIsForeground(shellPID: shellPID, foregroundPID: foregroundPID),
            !hasPrimaryScrollback(surface)
        {
            // A primary screen with no rows above the viewport and an
            // alternate screen both have no scrollback export. The root shell
            // is foreground only in the former case; a TUI owns its own
            // foreground process group in the latter.
            return snapshot
        }
        storeCapturedScreen(into: &snapshot, from: surface, maxLines: maxLines)
        return snapshot
    }

    /// Writes a successful screen export into the cache. A failed export
    /// keeps the previous snapshot, matching quit-time capture.
    @MainActor
    private static func storeCapturedScreen(
        into snapshot: inout String?,
        from surface: any TerminalBackendSurface,
        maxLines: Int
    ) {
        if case .captured(let captured) = capture(from: surface, maxLines: maxLines) {
            snapshot = captured
        }
    }

    /// Label shown in the restored-history divider.
    private static let restoredBannerSourceLabel = "Session Contents Restored"
    static let restoredBannerLabel = String(
        localized: "Session Contents Restored",
        comment: "Divider between restored terminal scrollback and a new live shell."
    )

    /// The rule that brackets the label on each side of the divider.
    private static let restoredBannerRule = String(repeating: "\u{2500}", count: 4)

    /// The divider's plain, unstyled text — `<rule> <label> <rule>`. `visibleText`
    /// yields exactly this for a divider row, so recognizing one is an equality
    /// check against it.
    private static func restoredBannerText(label: String) -> String {
        "\(restoredBannerRule) \(label) \(restoredBannerRule)"
    }

    /// A saved capture may have been written under a different app language.
    /// Recognize every bundled translation so changing languages never replays
    /// an old divider as terminal output.
    private static let restoredBannerTexts: Set<String> = {
        var labels = Set([restoredBannerSourceLabel, restoredBannerLabel])
        for localization in Bundle.main.localizations {
            guard
                let path = Bundle.main.path(
                    forResource: localization,
                    ofType: "lproj"
                ), let bundle = Bundle(path: path)
            else { continue }
            labels.insert(
                bundle.localizedString(
                    forKey: restoredBannerSourceLabel,
                    value: restoredBannerSourceLabel,
                    table: "Localizable"
                )
            )
        }
        return Set(labels.map { restoredBannerText(label: $0) })
    }()

    /// A single-line divider fed into the terminal directly beneath replayed
    /// scrollback, marking where the restored output ends and the live shell
    /// begins. Rendered with default colors so it tracks the light/dark theme:
    /// a fixed run of dim rule characters brackets the normal-weight label.
    ///
    /// The rule is a fixed width rather than one spanning the terminal on
    /// purpose. The column count is not reliably known when the banner is built
    /// — the view has not been laid out at its final size yet — so a full-width
    /// rule sized to the wrong count wraps onto a second line. A short rule
    /// always fits and reads the same at any width.
    static func restoredBanner() -> String {
        let dim = "\u{1b}[2m"
        let normal = "\u{1b}[22m"
        return dim + restoredBannerRule + " " + normal
            + restoredBannerLabel + dim + " " + restoredBannerRule + reset
    }

    /// Normalizes a backend-emitted VT stream for replay into a fresh terminal.
    private static func normalizedHistory(from capture: String, maxLines: Int, truncated: Bool) -> CaptureResult {
        // A palette OSC can span rows. Remove it before locating line boundaries,
        // then walk backwards so discarded scrollback never becomes an array of strings.
        var text = strippingColorConfigurationOSC(from: capture)
        if text.utf8.contains(13) {
            // Preserve Foundation's handling of combining marks after a carriage return.
            text = text.replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        }
        let bytes = text.utf8
        var end = bytes.endIndex
        var lines: [String] = []
        while lines.count < maxLines {
            let separator = bytes[..<end].lastIndex(of: 10)
            let start = separator.map { bytes.index(after: $0) } ?? bytes.startIndex
            let line = String(decoding: bytes[start ..< end], as: UTF8.self)
            if !isRestoredBanner(line), !lines.isEmpty || !isVisiblyBlank(line) {
                lines.append(line)
            }
            guard let separator else { break }
            end = separator
        }
        // Blank rows and old dividers may have consumed the entire suffix.
        // In that case retry with the full export instead of shortening history.
        guard !truncated || lines.count == maxLines else { return .failed }
        guard !lines.isEmpty else { return .captured(nil) }

        let history = lines.reversed().joined(separator: "\r\n")
        guard containsANSI(in: history) else { return .captured(history) }

        // A capped capture may begin in the middle of an attribute run, and a
        // backend dump must never leak its final SGR state into the live prompt.
        var wrapped = history
        if !startsWithReset(wrapped) { wrapped = reset + wrapped }
        if !endsWithReset(wrapped) { wrapped += reset }
        return .captured(wrapped)
    }

    /// Removes only palette/default-color OSC commands. SGR and semantic OSC
    /// sequences such as hyperlinks remain byte-for-byte intact.
    private static func strippingColorConfigurationOSC(from input: String) -> String {
        // Look for ESC ] or U+009D before allocating a scalar array for the whole export.
        var previous: UInt8 = 0
        let hasOSC = input.utf8.contains { byte in
            defer { previous = byte }
            return (previous == 0x1b && byte == 0x5d) || (previous == 0xc2 && byte == 0x9d)
        }
        guard hasOSC else { return input }
        let scalars = Array(input.unicodeScalars)
        var output = ""
        var index = 0

        while index < scalars.count {
            guard let sequence = oscSequence(in: scalars, at: index) else {
                output.unicodeScalars.append(scalars[index])
                index += 1
                continue
            }

            if !isColorConfigurationCommand(in: scalars[sequence.payload]) {
                output.unicodeScalars.append(contentsOf: scalars[index ..< sequence.end])
            }
            index = sequence.end
        }
        return output
    }

    private static func isColorConfigurationCommand(
        in payload: ArraySlice<Unicode.Scalar>
    ) -> Bool {
        var command = 0
        var digitCount = 0
        var index = payload.startIndex
        while index < payload.endIndex {
            let value = payload[index].value
            guard (48 ... 57).contains(value) else { break }
            digitCount += 1
            // Every color command of interest is at most three digits. Bail
            // out before arithmetic on an attacker-controlled OSC can overflow.
            guard digitCount <= 3 else { return false }
            command = command * 10 + Int(value - 48)
            index += 1
        }

        guard digitCount > 0,
            index == payload.endIndex || payload[index].value == 59
        else { return false }

        switch command {
        case 4, 5, 10 ... 19, 104, 105, 110 ... 119:
            return true
        default:
            return false
        }
    }

    /// Finds a complete OSC introduced by either ESC ] or the C1 OSC scalar.
    /// BEL, ESC \\, and the C1 ST scalar are all accepted terminators.
    nonisolated private static func oscSequence(
        in scalars: [Unicode.Scalar], at index: Int
    ) -> (payload: Range<Int>, end: Int)? {
        let payloadStart: Int
        if scalars[index].value == 0x9d {
            payloadStart = index + 1
        } else if scalars[index].value == 0x1b,
            index + 1 < scalars.count,
            scalars[index + 1].value == 0x5d
        {
            payloadStart = index + 2
        } else {
            return nil
        }

        var cursor = payloadStart
        while cursor < scalars.count {
            switch scalars[cursor].value {
            case 0x07, 0x9c:
                return (payloadStart ..< cursor, cursor + 1)
            case 0x1b
            where cursor + 1 < scalars.count
                && scalars[cursor + 1].value == 0x5c:
                return (payloadStart ..< cursor, cursor + 2)
            default:
                cursor += 1
            }
        }
        return nil
    }

    private static func isRestoredBanner(_ line: String) -> Bool {
        // The rule survives even when style sequences separate its glyphs.
        guard line.unicodeScalars.contains("\u{2500}") else { return false }
        return restoredBannerTexts.contains(visibleText(in: line).trimmingCharacters(in: .whitespaces))
    }

    private static func isVisiblyBlank(_ line: String) -> Bool {
        visibleText(in: line).trimmingCharacters(in: .whitespaces).isEmpty
    }

    /// Drops non-printing OSC and CSI sequences for comparisons only. The
    /// original line, including SGR and hyperlinks, is retained in the capture.
    nonisolated private static func visibleText(in input: String) -> String {
        let scalars = Array(input.unicodeScalars)
        var output = ""
        var index = 0

        while index < scalars.count {
            if let sequence = oscSequence(in: scalars, at: index) {
                index = sequence.end
                continue
            }
            if let end = csiSequenceEnd(in: scalars, at: index) {
                index = end
                continue
            }

            let value = scalars[index].value
            if value >= 0x20 && value != 0x7f {
                output.unicodeScalars.append(scalars[index])
            }
            index += 1
        }
        return output
    }

    nonisolated private static func csiSequenceEnd(
        in scalars: [Unicode.Scalar], at index: Int
    ) -> Int? {
        let parameterStart: Int
        if scalars[index].value == 0x9b {
            parameterStart = index + 1
        } else if scalars[index].value == 0x1b,
            index + 1 < scalars.count,
            scalars[index + 1].value == 0x5b
        {
            parameterStart = index + 2
        } else {
            return nil
        }

        var cursor = parameterStart
        while cursor < scalars.count {
            if (0x40 ... 0x7e).contains(scalars[cursor].value) {
                return cursor + 1
            }
            cursor += 1
        }
        return nil
    }

    private static func containsANSI(in string: String) -> Bool {
        string.unicodeScalars.contains {
            $0.value == 0x1b || (0x80 ... 0x9f).contains($0.value)
        }
    }

    private static func startsWithReset(_ string: String) -> Bool {
        string.hasPrefix(reset) || string.hasPrefix("\u{1b}[m")
            || string.hasPrefix("\u{9b}0m") || string.hasPrefix("\u{9b}m")
    }

    private static func endsWithReset(_ string: String) -> Bool {
        string.hasSuffix(reset) || string.hasSuffix("\u{1b}[m")
            || string.hasSuffix("\u{9b}0m") || string.hasSuffix("\u{9b}m")
    }

    nonisolated fileprivate struct CaptureFile: Sendable {
        let fileURL: URL
        let parentURL: URL
    }

    /// Accept only a regular file in a direct, non-symlink child of the OS temp
    /// directory. That child is the unique directory Ghostty creates for this
    /// screen dump and is the only directory cleanup may remove.
    /// Holds a backend's export to its side of the bargain: a regular file,
    /// alone in a fresh subdirectory of the process temporary directory, with
    /// no symlink anywhere on the path. Anything else is refused unread.
    private static func validatedCaptureFile(for emittedPath: String?) -> CaptureFile? {
        guard let emittedPath else { return nil }
        let path = emittedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard path.hasPrefix("/"), !path.contains("\0") else { return nil }

        let manager = FileManager.default
        let unresolvedFile = URL(fileURLWithPath: path).standardizedFileURL
        let unresolvedParent = unresolvedFile.deletingLastPathComponent()
        guard
            let fileValues = try? unresolvedFile.resourceValues(
                forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
            fileValues.isRegularFile == true,
            fileValues.isSymbolicLink != true,
            let parentValues = try? unresolvedParent.resourceValues(
                forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
            parentValues.isDirectory == true,
            parentValues.isSymbolicLink != true
        else { return nil }

        let fileURL = unresolvedFile.resolvingSymlinksInPath()
        let parentURL = fileURL.deletingLastPathComponent()
        let temporaryDirectory = manager.temporaryDirectory
            .standardizedFileURL
            .resolvingSymlinksInPath()

        guard parentURL.deletingLastPathComponent() == temporaryDirectory else {
            return nil
        }
        return CaptureFile(fileURL: fileURL, parentURL: parentURL)
    }

    nonisolated private static func removeCaptureFile(_ capture: CaptureFile) {
        let manager = FileManager.default
        guard (try? manager.removeItem(at: capture.fileURL)) != nil else { return }

        // `rmdir` is deliberately non-recursive: if anything else appeared in
        // the supposedly unique directory, leave it untouched.
        capture.parentURL.withUnsafeFileSystemRepresentation { path in
            guard let path else { return }
            _ = Darwin.rmdir(path)
        }
    }

}

/// Persists per-session terminal history to a sidecar file, keyed by an opaque
/// string that the session layout snapshot (in `UserDefaults`) references. Kept
/// out of the snapshot itself so `UserDefaults` never holds large blobs.
///
/// Changed history rewrites the file from the live set of sessions, so keys
/// belonging to sessions that no longer exist are pruned automatically.
@MainActor
enum TerminalHistoryStore {
    /// Debug builds keep their state under `zshell-dev`, matching `AppSettings`
    /// and the separate `sh.zshell.dev` bundle id, so a dev build never clobbers
    /// an installed production build's history.
    private static let fileURL: URL = {
        #if DEBUG
            let directory = "zshell-dev"
        #else
            let directory = "zshell"
        #endif
        let base =
            FileManager.default.urls(
                for: .applicationSupportDirectory, in: .userDomainMask
            ).first ?? FileManager.default.temporaryDirectory
        return
            base
            .appendingPathComponent(directory, isDirectory: true)
            .appendingPathComponent("terminal-history.json")
    }()

    // Layout autosaves reuse the sessions' cached strings. Sharing those values
    // avoids encoding and replacing the same history on every selection change.
    private static var savedHistories: [String: String]?

    static func save(_ histories: [String: String]) {
        guard histories != savedHistories else { return }
        do {
            if histories.isEmpty {
                // Remove stale output when history restore is disabled or no
                // remaining session has a saved capture.
                do { try FileManager.default.removeItem(at: fileURL) } catch let error as CocoaError where error.code == .fileNoSuchFile {}
            } else {
                let data = try JSONEncoder().encode(histories)
                try FileManager.default.createDirectory(
                    at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: fileURL, options: .atomic)
            }
            savedHistories = histories
        } catch {
            NSLog("zshell: failed to write \(fileURL.path): \(error)")
        }
    }

    static func load() -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
            let histories = try? JSONDecoder().decode([String: String].self, from: data)
        else {
            savedHistories = nil
            return [:]
        }
        savedHistories = histories
        return histories
    }
}
