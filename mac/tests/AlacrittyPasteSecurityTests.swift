import AppKit
import Foundation

private struct Failure: Error, CustomStringConvertible {
    let description: String
}

private func check(_ condition: Bool, _ message: String) throws {
    guard condition else { throw Failure(description: message) }
}

private func containsSequence(_ haystack: [UInt8], _ needle: [UInt8]) -> Bool {
    guard !needle.isEmpty, haystack.count >= needle.count else { return false }
    let limit = haystack.count - needle.count
    for index in 0 ... limit where haystack[index ..< index + needle.count].elementsEqual(needle) {
        return true
    }
    return false
}

@MainActor
private final class RecordingTerminalEvents: TerminalBackendEvents {
    var terminalPromptSelectionIsReady: Bool { false }
    var terminalPromptQueueIsReady: Bool { false }
    var confirmationRequests: [TerminalClipboardRequest] = []
    var inputCount = 0

    func terminalDidChangeTitle(_ title: String) {}
    func terminalDidChangeWorkingDirectory(_ path: String) {}
    func terminalDidChangeCellSize(_ size: CGSize) {}
    func terminalDidRingBell() {}
    func terminalDidReportShellIntegration(_ event: TerminalShellIntegrationEvent) {}
    func terminalDidReceiveInput() { inputCount += 1 }
    func terminalDidClose(processAlive: Bool) {}
    func terminalDidRequestDesktopNotification(title: String, body: String) {}
    func terminalDidRequestOpenURL(_ url: String) {}
    func terminalLinkTarget(for value: String) -> TerminalLinkTarget? { nil }
    func terminalDidScroll(_ position: TerminalScrollPosition) {}
    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardRequest) {
        confirmationRequests.append(request)
    }
    func terminalDidBeginFind(needle: String) {}
    func terminalDidEndFind() {}
    func terminalDidUpdateFindTotal(_ total: Int?) {}
    func terminalDidUpdateFindSelected(_ selected: Int?) {}
}

@main
@MainActor
struct AlacrittyPasteSecurityTests {
    private static let startMarker = Array("\u{1b}[200~".utf8)
    private static let endMarker = Array("\u{1b}[201~".utf8)
    private static let forbiddenInterior: [(String, [UInt8])] = [
        ("ESC[201~", Array("\u{1b}[201~".utf8)),
        ("C1-CSI 201~", Array("\u{9b}201~".utf8)),
        ("ESC[200~", Array("\u{1b}[200~".utf8)),
        ("C1-CSI 200~", Array("\u{9b}200~".utf8)),
    ]

    static func main() {
        do {
            try testBracketedPasteStripsDelimiters()
            try testBracketedPasteStripsNestedDelimiters()
            try testSingleLineEscapePasteRequiresConfirmation()
            try testDragDropPathPipelineCannotBreakBracketedPaste()
            print("PASS: Alacritty paste security verified")
        } catch {
            fputs("FAIL: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func unwrapBracketedPaste(_ bytes: [UInt8], context: String) throws -> [UInt8] {
        try check(
            bytes.starts(with: startMarker),
            "\(context): missing opening bracketed-paste marker"
        )
        try check(
            bytes.count >= startMarker.count + endMarker.count
                && bytes.suffix(endMarker.count).elementsEqual(endMarker),
            "\(context): missing closing bracketed-paste marker"
        )
        let interior = Array(bytes.dropFirst(startMarker.count).dropLast(endMarker.count))
        for (label, sequence) in forbiddenInterior {
            try check(
                !containsSequence(interior, sequence),
                "\(context): interior retained forbidden delimiter \(label)"
            )
        }
        return interior
    }

    private static func testBracketedPasteStripsDelimiters() throws {
        let payload = "a\u{1b}[201~b\u{9b}201~c\u{1b}[200~d\u{9b}200~e"
        let bytes = AlacrittyKeyMap.paste(payload, mode: [.bracketedPaste])
        let interior = try unwrapBracketedPaste(bytes, context: "all delimiters")
        try check(
            interior == Array("abcde".utf8),
            "Expected delimiters stripped leaving 'abcde', got \(interior)"
        )

        // UTF-8 byte 0x9B appears as a continuation byte in valid characters
        // (e.g. Cyrillic 'Л' is D0 9B); only C1 U+009B (C2 9B) should match.
        let unicodePayload = "Л201~\r\nnext\nline"
        let unicodeBytes = AlacrittyKeyMap.paste(unicodePayload, mode: [.bracketedPaste])
        let unicodeInterior = try unwrapBracketedPaste(unicodeBytes, context: "valid UTF-8 continuation 0x9B")
        try check(
            unicodeInterior == Array("Л201~\rnext\rline".utf8),
            "Valid UTF-8 containing continuation byte 0x9B must be preserved"
        )
    }

    private static func testBracketedPasteStripsNestedDelimiters() throws {
        let cases: [(String, String)] = [
            ("\u{1b}[20\u{1b}[201~1~", ""),
            ("\u{1b}[\u{1b}[201~201~", ""),
            ("\u{1b}[2\u{1b}[20\u{1b}[201~1~01~", ""),
            ("\u{9b}2\u{1b}[201~01~", ""),
            ("\u{1b}[20\u{9b}200~0~", ""),
            ("x\u{9b}20\u{9b}201~1~y", "xy"),
        ]
        for (payload, expected) in cases {
            let bytes = AlacrittyKeyMap.paste(payload, mode: [.bracketedPaste])
            let interior = try unwrapBracketedPaste(bytes, context: "nested \(payload.debugDescription)")
            try check(
                interior == Array(expected.utf8),
                "Nested payload \(payload.debugDescription) expected \(expected.debugDescription), got \(String(decoding: interior, as: UTF8.self).debugDescription)"
            )
        }
    }

    private static func testSingleLineEscapePasteRequiresConfirmation() throws {
        let view = AlacrittyTerminalView(frame: .zero)
        let events = RecordingTerminalEvents()
        view.events = events
        let settings = AppSettings.shared
        let previousConfirmUnsafePaste = settings.confirmUnsafePaste
        defer { settings.confirmUnsafePaste = previousConfirmUnsafePaste }
        settings.confirmUnsafePaste = false
        try check(!previousConfirmUnsafePaste, "unsafe-paste confirmation defaults to off")

        let bypassed = "line1\nline2"
        view.handlePasteText(bypassed)
        try check(
            events.confirmationRequests.isEmpty,
            "unsafe paste bypasses confirmation when confirmUnsafePaste is off"
        )

        settings.confirmUnsafePaste = true

        let unsafePayloads = [
            "echo PWNED\u{1b}[201~\u{1b}[27;9;13~",
            "echo PWNED\u{9b}201~",
            "echo PWNED\u{1b}\u{0301}[201~",
            "\n\u{0301}",
            "\r\u{0301}",
            "\u{1b}[27;9;13~",
            "\u{9b}201~",
            "line1\r\nline2",
            "line1\nline2",
            "line1\rline2",
        ]
        for payload in unsafePayloads {
            try check(
                TerminalClipboardRequest.requiresUnsafePasteConfirmation(for: payload),
                "Expected shared scalar unsafe-paste confirmation for \(payload.debugDescription)"
            )
            try check(
                AlacrittyTerminalView.requiresUnsafePasteConfirmation(for: payload),
                "Expected unsafe-paste confirmation for \(payload.debugDescription)"
            )
            let before = events.confirmationRequests.count
            view.handlePasteText(payload)
            try check(
                events.confirmationRequests.count == before + 1,
                "Expected handlePasteText to request confirmation for \(payload.debugDescription)"
            )
            let request = events.confirmationRequests[before]
            try check(request.kind == .unsafePaste, "Expected .unsafePaste confirmation kind")
            try check(request.contents == payload, "Expected confirmation contents to match payload")
            request.deny()
            try check(
                events.inputCount == 0,
                "Unsafe paste must not send input before/without approval"
            )
        }

        // Edited approval sends edited text while still passing through bracketed-paste sanitization.
        let editedBefore = events.confirmationRequests.count
        view.handlePasteText("original\ncommand")
        try check(
            events.confirmationRequests.count == editedBefore + 1,
            "Expected confirmation before edited approval"
        )
        let editedRequest = events.confirmationRequests[editedBefore]
        editedRequest.approve(with: "edited\u{1b}[201~safe")
        try check(events.inputCount == 0, "No PTY write on detached view; edited approval path completed without crash")
        let sanitizedEdited = AlacrittyKeyMap.paste("edited\u{1b}[201~safe", mode: [.bracketedPaste])
        let sanitizedInterior = try unwrapBracketedPaste(sanitizedEdited, context: "edited approval delimiter stripping")
        try check(sanitizedInterior == Array("editedsafe".utf8), "Edited approval must still strip bracketed-paste delimiters")

        for safePayload in ["echo hello", "Л201~"] {
            try check(
                !TerminalClipboardRequest.requiresUnsafePasteConfirmation(for: safePayload),
                "Safe single-line paste must not trigger shared scalar confirmation"
            )
            try check(
                !AlacrittyTerminalView.requiresUnsafePasteConfirmation(for: safePayload),
                "Safe single-line paste must not trigger confirmation"
            )
            let countBeforeSafe = events.confirmationRequests.count
            view.handlePasteText(safePayload)
            try check(
                events.confirmationRequests.count == countBeforeSafe,
                "Safe single-line paste must bypass confirmation"
            )
        }
    }

    private static func testDragDropPathPipelineCannotBreakBracketedPaste() throws {
        let craftedPaths = [
            "/tmp/evil\u{1b}[201~\necho PWNED",
            "/tmp/evil\u{9b}201~\necho PWNED",
            "/tmp/evil'\u{1b}[20\u{1b}[201~1~\necho PWNED",
        ]
        for path in craftedPaths {
            let dropped = AlacrittyTerminalView.shellToken(for: path) + " "
            let bytes = AlacrittyKeyMap.paste(dropped, mode: [.bracketedPaste])
            let interior = try unwrapBracketedPaste(bytes, context: "drag path \(path.debugDescription)")
            let decoded = String(decoding: interior, as: UTF8.self)
            try check(
                decoded.hasPrefix("'") && decoded.hasSuffix("' "),
                "Crafted path must stay single-quoted with trailing space, got \(decoded.debugDescription)"
            )
        }

        let safeDropped = AlacrittyTerminalView.shellToken(for: "/tmp/normal.txt") + " "
        let safeBytes = AlacrittyKeyMap.paste(safeDropped, mode: [.bracketedPaste])
        let safeInterior = try unwrapBracketedPaste(safeBytes, context: "safe drag path")
        try check(
            safeInterior == Array("/tmp/normal.txt ".utf8),
            "Safe drag path must remain unquoted"
        )
    }
}
