import AppKit
import Foundation
@testable import zshell

@MainActor private final class ConfirmationApplication: NSApplication {
    weak var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? { fixtureWindow ?? super.keyWindow }
    override var isActive: Bool { true }
}

@MainActor private final class ConfirmationWindow: NSWindow {
    override var isKeyWindow: Bool { NSApp.keyWindow === self }
}

@MainActor private func pump(_ seconds: TimeInterval = 0.02) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
    }
}

@main struct TerminalUnsafePasteConfirmationSurfaceTests {
    @MainActor static func main() {
        let app = ConfirmationApplication.shared as! ConfirmationApplication
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                do {
                    try run()
                    exit(0)
                } catch {
                    fputs("Unsafe-paste confirmation surface failed: \(error)\n", stderr)
                    exit(1)
                }
            }
        }
        app.run()
    }

    @MainActor static func run() throws {
        setbuf(stdout, nil)
        AppLocalization.apply(.english)
        QuickTerminalOffscreen.install()
        let backend = CommandLine.arguments[1]
        let fixture = CommandLine.arguments[2]
        let record = URL(fileURLWithPath: CommandLine.arguments[3])
        let settings = AppSettings.shared
        settings.language = .english
        settings.preserveTerminalSessions = false
        settings.restoreTerminalHistory = false
        settings.resumeAgentConversations = false
        settings.terminalBackend = backend == "ghostty" ? .libghostty : .alacritty
        settings.copyOnSelect = false
        settings.focusFollowsMouse = false
        settings.automaticallyApplyTerminalProfiles = false
        settings.quickTerminalEnabled = false

        func quote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let launchArgs = ["/usr/bin/python3", fixture, record.path]
        let session = TerminalSession(commandArguments: launchArgs)
        let surface = session.surface
        let window = ConfirmationWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 900, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSView(frame: window.contentView!.bounds)
        window.contentView = host
        surface.frame = host.bounds
        surface.autoresizingMask = [.width, .height]
        host.addSubview(surface)
        let app = NSApp as! ConfirmationApplication
        app.fixtureWindow = window
        window.orderFront(nil)
        host.layoutSubtreeIfNeeded()
        window.makeFirstResponder(surface)
        surface.setSurfaceVisible(true)

        let clipboard = NSPasteboard.general
        let saved = (clipboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        var ownedClipboardCount = clipboard.changeCount
        defer {
            settings.confirmUnsafePaste = false
            if clipboard.changeCount == ownedClipboardCount {
                clipboard.clearContents()
                clipboard.writeObjects(
                    saved.map { entries in
                        let item = NSPasteboardItem()
                        for (type, bytes) in entries { item.setData(bytes, forType: type) }
                        return item
                    })
            }
            session.terminate()
            window.contentView = nil
            window.close()
            app.fixtureWindow = nil
        }

        var checks = 0
        func check(_ condition: Bool, _ label: String) throws {
            guard condition else { throw NSError(domain: label, code: 1) }
            checks += 1
            print("PASS \(backend) unsafe-paste: \(label)")
        }
        func wait(_ label: String, timeout: TimeInterval = 8, _ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition(), Date() < deadline { pump(0.02) }
            try check(condition(), label)
        }
        func descendants(_ root: NSView) -> [NSView] {
            [root] + root.subviews.flatMap(descendants)
        }
        func findButton(_ title: String, in view: NSView) -> NSButton? {
            descendants(view).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        func findTextView(_ identifier: String, in view: NSView) -> NSTextView? {
            descendants(view).compactMap { $0 as? NSTextView }.first { $0.identifier?.rawValue == identifier }
        }
        func findSwitch(titled title: String, in view: NSView) -> NSSwitch? {
            for candidate in descendants(view).compactMap({ $0 as? NSSwitch }) {
                if candidate.accessibilityLabel() == title { return candidate }
                if let row = candidate.superview as? NSStackView,
                    descendants(row).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue == title })
                {
                    return candidate
                }
            }
            return nil
        }
        func bytes() -> Data { (try? Data(contentsOf: record)) ?? Data() }
        func clipboardText(_ text: String) {
            clipboard.clearContents()
            clipboard.setString(text, forType: .string)
            ownedClipboardCount = clipboard.changeCount
        }
        func expectedPayload(_ text: String) -> Data {
            let normalized = text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r")
            return Data(normalized.utf8)
        }

        // Wait for raw PTY fixture (non-bracketed mode so Ghostty flags multiline pastes too).
        do {
            try wait("raw PTY fixture is ready", timeout: 15) {
                surface.readVisibleSnapshot()?.rows.contains { $0.text.contains("UNSAFE_PASTE_READY") } == true
                    || surface.readVisibleText(maxLines: 20, maxColumns: 120)?.contains("UNSAFE_PASTE_READY") == true
            }
        } catch {
            let visible = surface.readVisibleText(maxLines: 20, maxColumns: 120) ?? "<nil>"
            throw NSError(
                domain: "raw PTY fixture is ready (exited=\(session.hasExited), frame=\(surface.frame), visible=\(visible))",
                code: 1
            )
        }
        _ = quote("ok")

        // 1. Default off: multiline paste writes immediately without opening a sheet.
        try check(!settings.confirmUnsafePaste, "confirmUnsafePaste defaults to off")
        clipboardText("default-off-1\ndefault-off-2")
        let start1 = bytes().count
        NSApp.sendAction(#selector(NSText.paste(_:)), to: surface, from: nil)
        try wait("default-off multiline paste writes immediately") {
            bytes().dropFirst(start1) == expectedPayload("default-off-1\ndefault-off-2")
        }
        try check(window.attachedSheet == nil, "no confirmation sheet opens when confirmUnsafePaste is off")

        // 2. Enabling confirmUnsafePaste on an already-open terminal activates confirmation immediately.
        settings.confirmUnsafePaste = true
        let original = "echo original-1\necho original-2"
        clipboardText(original)
        let savedClipboardChange = clipboard.changeCount
        let start2 = bytes().count
        NSApp.sendAction(#selector(NSText.paste(_:)), to: surface, from: nil)
        try wait("confirmation sheet opens after live enable") { window.attachedSheet != nil }
        try check(bytes().count == start2, "no bytes sent before approval")

        // 3. Sheet presents editable plain-text NSTextView with smart substitutions disabled.
        let sheet1 = window.attachedSheet!
        guard let editor1 = findTextView("unsafe-paste-editor", in: sheet1.contentView!),
            let paste1 = findButton("Paste", in: sheet1.contentView!)
        else { throw NSError(domain: "unsafe-paste editor or Paste button missing", code: 1) }
        try check(editor1.isEditable, "editor is editable")
        try check(editor1.isSelectable, "editor is selectable")
        try check(!editor1.isRichText, "editor is plain text")
        try check(editor1.allowsUndo, "editor allows undo")
        try check(!editor1.isAutomaticQuoteSubstitutionEnabled, "smart quotes disabled")
        try check(!editor1.isAutomaticDashSubstitutionEnabled, "smart dashes disabled")
        try check(!editor1.isAutomaticTextReplacementEnabled, "text replacement disabled")
        try check(!editor1.isContinuousSpellCheckingEnabled, "spell checking disabled")
        try check(!editor1.isGrammarCheckingEnabled, "grammar checking disabled")
        try check(!editor1.isAutomaticLinkDetectionEnabled, "link detection disabled")
        try check(!editor1.isAutomaticDataDetectionEnabled, "data detection disabled")
        try check(editor1.string == original, "editor contains full original text")
        try check(paste1.isEnabled, "Paste button starts enabled")

        // 4. Editing text and clicking Paste sends edited text and leaves NSPasteboard unchanged.
        let edited1 = "echo edited-1\necho edited-2"
        editor1.string = edited1
        editor1.didChangeText()
        paste1.performClick(nil)
        try wait("edited sheet closes") { window.attachedSheet == nil }
        try wait("real PTY receives edited text") {
            bytes().dropFirst(start2) == expectedPayload(edited1)
        }
        try check(
            clipboard.changeCount == savedClipboardChange && clipboard.string(forType: .string) == original,
            "system clipboard remains unchanged after edited paste"
        )

        // 5. Cmd+Return approves edited text; clearing disables Paste; Escape cancels without sending bytes.
        clipboardText("first-line\nsecond-line")
        let start3 = bytes().count
        NSApp.sendAction(#selector(NSText.paste(_:)), to: surface, from: nil)
        try wait("second confirmation sheet opens") { window.attachedSheet != nil }
        let sheet2 = window.attachedSheet!
        guard let editor2 = findTextView("unsafe-paste-editor", in: sheet2.contentView!),
            let paste2 = findButton("Paste", in: sheet2.contentView!)
        else { throw NSError(domain: "second sheet editor missing", code: 1) }
        editor2.string = ""
        editor2.didChangeText()
        pump(0.05)
        try check(!paste2.isEnabled, "clearing editor disables Paste button")
        editor2.string = "cmd-return-1\ncmd-return-2"
        editor2.didChangeText()
        pump(0.05)
        try check(paste2.isEnabled, "restoring text re-enables Paste button")
        let cmdReturn = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet2.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        )!
        _ = editor2.performKeyEquivalent(with: cmdReturn)
        try wait("Cmd+Return closes sheet") { window.attachedSheet == nil }
        try wait("real PTY receives Cmd+Return edited text") {
            bytes().dropFirst(start3) == expectedPayload("cmd-return-1\ncmd-return-2")
        }

        clipboardText("cancel-me\nline-2")
        let start4 = bytes().count
        NSApp.sendAction(#selector(NSText.paste(_:)), to: surface, from: nil)
        try wait("cancel confirmation sheet opens") { window.attachedSheet != nil }
        let sheet3 = window.attachedSheet!
        guard let editor3 = findTextView("unsafe-paste-editor", in: sheet3.contentView!) else {
            throw NSError(domain: "cancel sheet editor missing", code: 1)
        }
        let esc = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: sheet3.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53
        )!
        editor3.keyDown(with: esc)
        try wait("Escape closes sheet") { window.attachedSheet == nil }
        pump(0.15)
        try check(bytes().count == start4, "Escape cancels paste without sending bytes")

        // 6. Oversized unsafe paste (> 256 KiB) falls back to read-only preview and approves complete original text.
        let oversized = String(repeating: "a", count: 270_000) + "\nend"
        var oversizedResult: String?
        let oversizedRequest = TerminalClipboardRequest(kind: .unsafePaste, contents: oversized) { approvedText in
            oversizedResult = approvedText
        }
        session.terminalDidRequestClipboardConfirmation(oversizedRequest)
        try wait("oversized unsafe-paste sheet opens") { window.attachedSheet != nil }
        let sheet4 = window.attachedSheet!
        guard let preview4 = findTextView("clipboard-confirmation-preview", in: sheet4.contentView!),
            let paste4 = findButton("Paste", in: sheet4.contentView!)
        else { throw NSError(domain: "oversized read-only preview missing", code: 1) }
        try check(!preview4.isEditable, "oversized preview is read-only")
        try check(preview4.string.count == 4096, "oversized preview truncates display to 4096 chars")
        paste4.performClick(nil)
        try wait("oversized sheet closes") { window.attachedSheet == nil }
        try wait("oversized approval returns complete untruncated payload") { oversizedResult == oversized }

        // 7. OSC 52 programRead still prompts when confirmUnsafePaste is off, stays read-only, and ignores custom text.
        settings.confirmUnsafePaste = false
        var programReadResult: String?
        let programReadRequest = TerminalClipboardRequest(kind: .programRead, contents: "secret-clip") { approvedText in
            programReadResult = approvedText
        }
        session.terminalDidRequestClipboardConfirmation(programReadRequest)
        try wait("programRead sheet opens even when confirmUnsafePaste is off") { window.attachedSheet != nil }
        let sheet5 = window.attachedSheet!
        guard let preview5 = findTextView("clipboard-confirmation-preview", in: sheet5.contentView!) else {
            throw NSError(domain: "programRead read-only preview missing", code: 1)
        }
        try check(!preview5.isEditable, "programRead preview stays strictly read-only")
        try check(preview5.string == "secret-clip", "programRead preview shows clipboard contents")
        programReadRequest.approve(with: "tampered")
        try check(programReadResult == "secret-clip", "programRead ignores tampered approval text")
        if let cancel5 = findButton("Deny", in: sheet5.contentView!) { cancel5.performClick(nil) }
        try wait("programRead sheet closes") { window.attachedSheet == nil }

        // 8. Toggling confirmUnsafePaste back to false disables confirmation on the already-open terminal.
        clipboardText("after-off-1\nafter-off-2")
        let start5 = bytes().count
        NSApp.sendAction(#selector(NSText.paste(_:)), to: surface, from: nil)
        try wait("live disable lets multiline paste write immediately") {
            bytes().dropFirst(start5) == expectedPayload("after-off-1\nafter-off-2")
        }
        try check(window.attachedSheet == nil, "no sheet opens after disabling confirmUnsafePaste live")

        // 9. Native SettingsTerminalPane switch defaults off, toggles setting, and reflects external changes.
        let pane = SettingsTerminalPane()
        let paneView = pane.view
        guard let toggle = findSwitch(titled: "Ask before pasting unsafe text", in: paneView) else {
            throw NSError(domain: "Ask before pasting unsafe text switch missing", code: 1)
        }
        try check(toggle.state == .off, "Settings switch starts off")
        toggle.state = .on
        _ = NSApp.sendAction(toggle.action!, to: toggle.target, from: toggle)
        try check(settings.confirmUnsafePaste, "Settings switch enables confirmUnsafePaste")
        settings.confirmUnsafePaste = false
        pump(0.1)
        try check(toggle.state == .off, "Settings switch reflects external disable")

        print("Unsafe-paste confirmation surface \(backend): \(checks) checks passed")
    }
}
