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

    nonisolated private static let reset = "\u{1b}[0m"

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

    nonisolated struct LegacyThemePalette: Sendable, Equatable, Hashable {
        let foreground: UInt32
        let background: UInt32
        let ansi: [UInt32]
    }

    private nonisolated enum LegacySGRColor: Equatable {
        case `default`
        case ansi(UInt8)
        case indexed(UInt8)
        case rgb(UInt32)
    }

    private nonisolated struct LegacySGRStyle: Equatable {
        var foreground: LegacySGRColor = .default
        var background: LegacySGRColor = .default
        var flags: UInt16 = 0

        var hasSGR: Bool {
            foreground != .default || background != .default || flags != 0
        }
    }

    private nonisolated struct LegacyRun: Equatable {
        var text: String
        var style: LegacySGRStyle
        var hyperlink: String?
    }

    private nonisolated struct PreparedLegacyTheme {
        let palette: LegacyThemePalette
        let dimForeground: UInt32
        let ansiColors: Set<UInt32>
        let dimAnsiColors: Set<UInt32>

        init(_ palette: LegacyThemePalette) {
            self.palette = palette
            dimForeground = TerminalHistorySerializer.dim(palette.foreground)
            ansiColors = Set(palette.ansi.prefix(16))
            dimAnsiColors = Set(palette.ansi.prefix(8).map(TerminalHistorySerializer.dim))
        }
    }

    /// Rewrites history captured by older `vt_snapshot.rs` builds (including
    /// copies re-exported once through Ghostty) that baked default and ANSI
    /// colors into explicit 24-bit RGB SGR sequences.
    nonisolated static func upgradingLegacyBakedHistory(
        _ history: String,
        themes: [LegacyThemePalette]
    ) -> String {
        guard !themes.isEmpty, history.contains("38;2;"), history.contains("48;2;") else {
            return history
        }

        let prepared = themes.map(PreparedLegacyTheme.init)
        let bytes = Array(history.utf8)
        var rawLines: [(text: String, separator: String)] = []
        var lineStart = 0
        var index = 0
        while index < bytes.count {
            if bytes[index] == 10 {
                let hasCR = index > lineStart && bytes[index - 1] == 13
                let lineEnd = hasCR ? index - 1 : index
                rawLines.append(
                    (
                        String(decoding: bytes[lineStart ..< lineEnd], as: UTF8.self),
                        hasCR ? "\r\n" : "\n"
                    ))
                lineStart = index + 1
            }
            index += 1
        }
        if lineStart <= bytes.count {
            rawLines.append((String(decoding: bytes[lineStart...], as: UTF8.self), ""))
        }

        let parsedLines = rawLines.map { parseLegacyLine($0.text) }
        var themeScores = Array(repeating: 0, count: prepared.count)
        var lineScores: [[Int]?] = Array(repeating: nil, count: parsedLines.count)

        for (lineIndex, runs) in parsedLines.enumerated() {
            guard let runs else { continue }
            var scores = Array(repeating: 0, count: prepared.count)
            for (themeIndex, theme) in prepared.enumerated() {
                let score = legacyMatchScore(runs: runs, theme: theme)
                scores[themeIndex] = score
                themeScores[themeIndex] += score
            }
            lineScores[lineIndex] = scores
        }

        let dominantThemeIndex = themeScores.enumerated()
            .filter { $0.element > 0 }
            .max(by: { left, right in
                left.element == right.element ? left.offset > right.offset : left.element < right.element
            })?.offset

        var changed = false
        var output = ""
        output.reserveCapacity(history.utf8.count)

        for (lineIndex, entry) in rawLines.enumerated() {
            let rewritten: String?
            if let runs = parsedLines[lineIndex], let scores = lineScores[lineIndex] {
                let selectedIndex: Int?
                if let dominantThemeIndex,
                    lineUsesBackground(prepared[dominantThemeIndex].palette.background, in: runs)
                {
                    selectedIndex = dominantThemeIndex
                } else {
                    selectedIndex =
                        scores.enumerated()
                        .filter { $0.element > 0 }
                        .max(by: { left, right in
                            left.element == right.element ? left.offset > right.offset : left.element < right.element
                        })?.offset
                }
                rewritten = selectedIndex.map { rewriteLegacyLine(runs: runs, theme: prepared[$0]) }
            } else {
                rewritten = nil
            }
            if let rewritten {
                output += rewritten
                if rewritten != entry.text { changed = true }
            } else {
                output += entry.text
            }
            output += entry.separator
        }

        guard changed else { return history }
        guard containsANSI(in: output) else { return output }
        if !startsWithReset(output) { output = reset + output }
        if !endsWithReset(output) { output += reset }
        return output
    }

    private nonisolated static func dim(_ rgb: UInt32) -> UInt32 {
        let scale: (UInt32) -> UInt32 = { ($0 * 2 / 3) & 0xff }
        return (scale((rgb >> 16) & 0xff) << 16)
            | (scale((rgb >> 8) & 0xff) << 8)
            | scale(rgb & 0xff)
    }

    private nonisolated static func parseLegacyLine(_ line: String) -> [LegacyRun]? {
        guard !line.utf8.contains(13) else { return nil }
        let scalars = Array(line.unicodeScalars)
        var runs: [LegacyRun] = []
        var activeStyle = LegacySGRStyle()
        var activeLink: String?
        var pendingText = ""
        var index = 0

        func flush() {
            guard !pendingText.isEmpty else { return }
            runs.append(LegacyRun(text: pendingText, style: activeStyle, hyperlink: activeLink))
            pendingText = ""
        }

        while index < scalars.count {
            if let sequence = oscSequence(in: scalars, at: index) {
                let payload = scalars[sequence.payload]
                guard payload.count >= 2,
                    payload[payload.startIndex].value == 0x38,
                    payload[payload.index(after: payload.startIndex)].value == 0x3b
                else { return nil }
                flush()
                let restStart = payload.index(payload.startIndex, offsetBy: 2)
                let rest = String(String.UnicodeScalarView(payload[restStart...]))
                guard let separator = rest.firstIndex(of: ";") else { return nil }
                let uri = rest[rest.index(after: separator)...]
                activeLink = uri.isEmpty ? nil : rest
                index = sequence.end
                continue
            }
            if let end = csiSequenceEnd(in: scalars, at: index) {
                guard scalars[end - 1].value == 0x6d else { return nil }
                let paramStart = scalars[index].value == 0x9b ? index + 1 : index + 2
                flush()
                guard applyLegacySGR(scalars[paramStart ..< (end - 1)], to: &activeStyle) else {
                    return nil
                }
                index = end
                continue
            }
            let value = scalars[index].value
            if value == 0x1b || value == 0x7f || (value < 0x20 && value != 0x09)
                || (0x80 ... 0x9f).contains(value)
            {
                return nil
            }
            pendingText.unicodeScalars.append(scalars[index])
            index += 1
        }
        flush()

        guard !runs.isEmpty else { return nil }
        for run in runs {
            guard case .rgb = run.style.foreground, case .rgb = run.style.background else {
                return nil
            }
        }
        return runs
    }

    private nonisolated static func applyLegacySGR(
        _ parameters: ArraySlice<Unicode.Scalar>,
        to style: inout LegacySGRStyle
    ) -> Bool {
        if parameters.isEmpty {
            style = LegacySGRStyle()
            return true
        }
        var codes: [Int] = []
        var value = 0
        var hasDigit = false
        for scalar in parameters {
            let code = scalar.value
            if code == 0x3b {
                codes.append(hasDigit ? value : 0)
                value = 0
                hasDigit = false
            } else if (0x30 ... 0x39).contains(code) {
                value = value * 10 + Int(code - 0x30)
                guard value <= 65_535 else { return false }
                hasDigit = true
            } else {
                return false
            }
        }
        codes.append(hasDigit ? value : 0)

        var index = 0
        while index < codes.count {
            let code = codes[index]
            switch code {
            case 0: style = LegacySGRStyle()
            case 1: style.flags |= 1 << 0
            case 2: style.flags |= 1 << 1
            case 3: style.flags |= 1 << 2
            case 4: style.flags |= 1 << 3
            case 7: style.flags |= 1 << 4
            case 8: style.flags |= 1 << 5
            case 9: style.flags |= 1 << 6
            case 22: style.flags &= ~((1 << 0) | (1 << 1))
            case 23: style.flags &= ~(1 << 2)
            case 24: style.flags &= ~(1 << 3)
            case 27: style.flags &= ~(1 << 4)
            case 28: style.flags &= ~(1 << 5)
            case 29: style.flags &= ~(1 << 6)
            case 30 ... 37: style.foreground = .ansi(UInt8(code - 30))
            case 39: style.foreground = .default
            case 40 ... 47: style.background = .ansi(UInt8(code - 40))
            case 49: style.background = .default
            case 90 ... 97: style.foreground = .ansi(UInt8(code - 90 + 8))
            case 100 ... 107: style.background = .ansi(UInt8(code - 100 + 8))
            case 38, 48:
                guard index + 1 < codes.count else { return false }
                let color: LegacySGRColor
                if codes[index + 1] == 5 {
                    guard index + 2 < codes.count, (0 ... 255).contains(codes[index + 2]) else {
                        return false
                    }
                    color = .indexed(UInt8(codes[index + 2]))
                    index += 2
                } else if codes[index + 1] == 2 {
                    guard index + 4 < codes.count,
                        (0 ... 255).contains(codes[index + 2]),
                        (0 ... 255).contains(codes[index + 3]),
                        (0 ... 255).contains(codes[index + 4])
                    else { return false }
                    let rgb =
                        (UInt32(codes[index + 2]) << 16)
                        | (UInt32(codes[index + 3]) << 8)
                        | UInt32(codes[index + 4])
                    color = .rgb(rgb)
                    index += 4
                } else {
                    return false
                }
                if code == 38 { style.foreground = color } else { style.background = color }
            default:
                return false
            }
            index += 1
        }
        return true
    }

    private nonisolated static func legacyMatchScore(
        runs: [LegacyRun],
        theme: PreparedLegacyTheme
    ) -> Int {
        var score = 0
        for run in runs {
            guard case .rgb(let fg) = run.style.foreground,
                case .rgb(let bg) = run.style.background,
                bg == theme.palette.background
            else { continue }
            let isDim = run.style.flags & (1 << 1) != 0
            if fg == theme.palette.foreground
                || (isDim && fg == theme.dimForeground)
                || theme.ansiColors.contains(fg)
                || (isDim && theme.dimAnsiColors.contains(fg))
            {
                score += 1
            }
        }
        return score
    }

    private nonisolated static func lineUsesBackground(
        _ background: UInt32,
        in runs: [LegacyRun]
    ) -> Bool {
        runs.contains { run in
            if case .rgb(let bg) = run.style.background { return bg == background }
            return false
        }
    }

    private nonisolated static func rewriteLegacyLine(
        runs: [LegacyRun],
        theme: PreparedLegacyTheme
    ) -> String {
        let palette = theme.palette
        let ansi = Array(palette.ansi.prefix(16))
        var output = ""
        var activeStyle = LegacySGRStyle()
        var activeLink: String?

        for run in runs {
            var style = run.style
            if case .rgb(let bg) = style.background {
                if bg == palette.background {
                    style.background = .default
                } else if let ansiIndex = ansi.firstIndex(of: bg) {
                    style.background = .ansi(UInt8(ansiIndex))
                }
            }
            if case .rgb(let fg) = style.foreground {
                let isDim = style.flags & (1 << 1) != 0
                if fg == palette.foreground || (isDim && fg == theme.dimForeground) {
                    style.foreground = .default
                } else if let ansiIndex = ansi.firstIndex(of: fg) {
                    style.foreground = .ansi(UInt8(ansiIndex))
                } else if isDim,
                    let ansiIndex = ansi.prefix(8).firstIndex(where: { dim($0) == fg })
                {
                    style.foreground = .ansi(UInt8(ansiIndex))
                }
            }

            if activeLink != run.hyperlink {
                if activeLink != nil { output += "\u{1b}]8;;\u{1b}\\" }
                if let link = run.hyperlink { output += "\u{1b}]8;\(link)\u{1b}\\" }
                activeLink = run.hyperlink
            }
            if activeStyle != style {
                output += legacySGRSequence(for: style)
                activeStyle = style
            }
            output += run.text
        }
        if activeLink != nil { output += "\u{1b}]8;;\u{1b}\\" }
        if activeStyle.hasSGR { output += reset }
        return output
    }

    private nonisolated static func legacySGRSequence(for style: LegacySGRStyle) -> String {
        var codes = ["0"]
        switch style.foreground {
        case .default: break
        case .ansi(let index) where index < 8: codes.append(String(30 + Int(index)))
        case .ansi(let index): codes.append(String(90 + Int(index) - 8))
        case .indexed(let index): codes.append("38;5;\(index)")
        case .rgb(let rgb):
            codes.append("38;2;\((rgb >> 16) & 0xff);\((rgb >> 8) & 0xff);\(rgb & 0xff)")
        }
        switch style.background {
        case .default: break
        case .ansi(let index) where index < 8: codes.append(String(40 + Int(index)))
        case .ansi(let index): codes.append(String(100 + Int(index) - 8))
        case .indexed(let index): codes.append("48;5;\(index)")
        case .rgb(let rgb):
            codes.append("48;2;\((rgb >> 16) & 0xff);\((rgb >> 8) & 0xff);\(rgb & 0xff)")
        }
        let flags: [(UInt16, String)] = [
            (1 << 0, "1"), (1 << 1, "2"), (1 << 2, "3"), (1 << 3, "4"),
            (1 << 4, "7"), (1 << 5, "8"), (1 << 6, "9"),
        ]
        for (bit, code) in flags where style.flags & bit != 0 {
            codes.append(code)
        }
        return "\u{1b}[" + codes.joined(separator: ";") + "m"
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

    nonisolated private static func containsANSI(in string: String) -> Bool {
        string.unicodeScalars.contains {
            $0.value == 0x1b || (0x80 ... 0x9f).contains($0.value)
        }
    }

    nonisolated private static func startsWithReset(_ string: String) -> Bool {
        string.hasPrefix(reset) || string.hasPrefix("\u{1b}[m")
            || string.hasPrefix("\u{9b}0m") || string.hasPrefix("\u{9b}m")
    }

    nonisolated private static func endsWithReset(_ string: String) -> Bool {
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
