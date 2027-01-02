import AppKit
import ObjectiveC.runtime
import SwiftUI
@testable import zshell

@MainActor
private final class BroadcastApplication: NSApplication {
    weak var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? { fixtureWindow }
    override var isActive: Bool { true }
    override func sendEvent(_ event: NSEvent) {
        if [.keyDown, .keyUp, .flagsChanged].contains(event.type) { return }
        super.sendEvent(event)
    }
}

extension NSWindow {
    @objc(broadcast_isKeyWindow) fileprivate func broadcast_isKeyWindow() -> Bool {
        NSApp.keyWindow === self
    }
}

@main
@MainActor
struct TerminalBroadcastInputTests {
    static var checks = 0
    static var failures = 0
    static var logDirectory = URL(fileURLWithPath: "/tmp")

    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        let app = BroadcastApplication.shared as! BroadcastApplication
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                run()
                exit(failures == 0 ? 0 : 1)
            }
        }
        app.run()
    }

    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        checks += 1
        let passed = condition()
        if !passed {
            failures += 1
            print("FAIL \(name)")
        } else {
            print("PASS \(name)")
        }
    }

    static func wait(_ description: String, timeout: TimeInterval = 5, until predicate: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !predicate(), Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        if !predicate() {
            check(false, "timeout waiting for: \(description)")
        }
    }

    static func descendants(_ root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap(descendants)
    }

    static func readBytes(_ url: URL) -> Data {
        (try? Data(contentsOf: url)) ?? Data()
    }

    static var logOffsets: [URL: Int] = [:]

    static func clearLog(_ url: URL) {
        logOffsets[url] = readBytes(url).count
    }

    static func readNewBytes(_ url: URL) -> Data {
        let data = readBytes(url)
        let offset = logOffsets[url] ?? 0
        guard offset <= data.count else { return data }
        return data.subdata(in: offset ..< data.count)
    }

    static func keyEvent(
        keyCode: UInt16,
        characters: String,
        ignoringModifiers: String? = nil,
        modifiers: NSEvent.ModifierFlags = [],
        windowNumber: Int
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: windowNumber,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: ignoringModifiers ?? characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }

    static func loggerArgs(for url: URL) -> [String] {
        let path = url.path.replacingOccurrences(of: "'", with: "'\\''")
        return ["/bin/sh", "-c", "stty raw -echo; exec /bin/cat >> '\(path)'"]
    }

    static func run() {
        setbuf(stdout, nil)
        let backendName = CommandLine.arguments[1]
        logDirectory = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
        QuickTerminalOffscreen.install()
        method_exchangeImplementations(
            class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.isKeyWindow))!,
            class_getInstanceMethod(NSWindow.self, #selector(NSWindow.broadcast_isKeyWindow))!)

        let app = NSApp as! BroadcastApplication
        let settings = AppSettings.shared
        AppLocalization.apply(.english)
        settings.language = .english
        settings.preserveTerminalSessions = false
        settings.restoreTerminalHistory = false
        settings.resumeAgentConversations = false
        settings.terminalBackend = TerminalBackend(rawValue: backendName)!
        settings.terminalStartupProgram = "/bin/cat"
        settings.focusFollowsMouse = false
        settings.automaticallyApplyTerminalProfiles = false
        settings.quickTerminalEnabled = false
        settings.macosOptionAsAlt = true
        settings.shiftEnterNewline = true
        AppMenuController.shared.install()

        // 1. Command metadata
        check(AppCommand.broadcastInput.rawValue == "broadcast-input", "command rawValue")
        check(AppCommand.broadcastInput.category == .terminal, "command category is terminal")
        check(AppCommand.broadcastInput.defaultShortcut == nil, "command defaultShortcut is nil")
        check(AppCommand.broadcastInput.supportsShortcut, "command supports custom shortcut")
        check(AppCommand.broadcastInput.title == "Broadcast Input to All Panes", "english command title")
        check(!AppCommand.broadcastInput.title.hasSuffix("…"), "no trailing ellipsis on command title")

        let log0 = logDirectory.appendingPathComponent("pane0.bin")
        let log1 = logDirectory.appendingPathComponent("pane1.bin")
        let log2 = logDirectory.appendingPathComponent("pane2.bin")
        [log0, log1, log2].forEach(clearLog)

        let manager = TerminalManager()
        let project = manager.selectedProject!
        let session0 = project.newSession(commandArguments: loggerArgs(for: log0))!
        let tab = project.selectedTab!
        let pane0 = tab.allPanes[0]
        let session1 = TerminalSession(commandArguments: loggerArgs(for: log1))
        let session2 = TerminalSession(commandArguments: loggerArgs(for: log2))
        session1.transferHost(to: manager)
        session2.transferHost(to: manager)
        let pane1 = Pane(content: .session(session1))
        let pane2 = Pane(content: .session(session2))

        let window = NSWindow(
            contentRect: NSRect(x: -100000, y: -100000, width: 1200, height: 700),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        app.fixtureWindow = window
        let host = NSHostingView(rootView: ContentView(manager: manager))
        window.contentView = host
        window.orderFront(nil)

        defer {
            GlobalTerminalOverlay.shared.stop()
            TerminalManager.prepareForApplicationQuit(endAll: true)
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown", timeout: 0.5)
            app.fixtureWindow = nil
            NSApp.windows.forEach { $0.orderOut(nil) }
        }

        // Single-pane guard
        check(!tab.canEnableBroadcastInput, "cannot enable broadcast on single pane")
        tab.isBroadcastInputEnabled = true
        check(!tab.isBroadcastInputEnabled, "single pane rejects direct broadcast enable")

        tab.split(pane1, toward: .right)
        tab.split(pane2, toward: .right)
        tab.focusPane(pane0.id)

        wait("three live terminal surfaces mount and start loggers") {
            tab.sessions.allSatisfy { $0.surface.window === window && $0.surface.bounds.width > 20 && $0.shellPid != nil }
        }
        // Let stty raw -echo settle before injecting control bytes.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.25))
        [log0, log1, log2].forEach(clearLog)

        // Check Terminal menu and context menu before enabling
        let terminalMenu = AppMenuController.submenu(.terminal, in: NSApp.mainMenu!)!
        let menuItem = terminalMenu.items.first { $0.identifier?.rawValue == AppCommand.broadcastInput.rawValue }!
        check(TerminalBroadcastController.shared.validateMenuItem(menuItem), "menu item enabled with 3 writable panes")
        check(menuItem.state == .off, "menu item starts off")
        check(menuItem.keyEquivalent.isEmpty, "menu item has no default shortcut")
        let contextMenu = TerminalContextMenu.make(for: session0.surface, linkTarget: nil)
        let contextItem = contextMenu.items.first { $0.identifier?.rawValue == AppCommand.broadcastInput.rawValue }
        check(contextItem != nil && contextItem!.isEnabled, "context menu item enabled with 3 writable panes")

        // Header stop button hidden initially
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
        let headerStopButton = descendants(host).compactMap { $0 as? NSButton }.first {
            $0.identifier?.rawValue == "main-header-broadcast-button"
        }
        check(headerStopButton?.isHidden == true, "main header broadcast stop button hidden when off")

        // Palette lists broadcast command
        let paletteCommands = PaletteCommand.broadcastInputCommands()
        check(paletteCommands.map(\.id) == ["broadcast-input"], "palette exposes broadcast command")
        check(paletteCommands.first?.subtitle == "Off", "palette subtitle shows Off")

        // Enable broadcast via controller
        check(TerminalBroadcastController.shared.toggle(tab), "toggle enables broadcast")
        check(tab.isBroadcastInputEnabled, "tab broadcast enabled")
        check(TerminalBroadcastController.shared.validateMenuItem(menuItem), "menu item enabled while active")
        check(menuItem.state == .on, "menu item state is on")
        check(PaletteCommand.broadcastInputCommands().first?.subtitle == "On", "palette subtitle shows On")

        wait("main header broadcast stop button visible when on") {
            host.layoutSubtreeIfNeeded()
            return headerStopButton?.isHidden == false
        }
        check(headerStopButton?.isHidden == false, "main header broadcast stop button visible when on")
        let rings = descendants(host).compactMap { $0 as? PaneFocusRingView }
        check(
            rings.count == 3 && rings.allSatisfy { $0.isBroadcasting && !$0.isBroadcastBadgeVisible },
            "all 3 focus rings show amber border without pill in main workspace")
        let indicators = descendants(host).filter { $0.identifier?.rawValue == "terminal-broadcast-indicator" }
        check(indicators.count == 3 && indicators.allSatisfy { !$0.isHidden }, "all 3 pane headers show broadcast icon")
        check(indicators.allSatisfy { $0.toolTip == "Broadcasting input to all panes" }, "header icon tooltip")

        // Test live insertText (ASCII + CJK UTF-8)
        let source = session0.surface
        (source as? any NSTextInputClient)?.insertText("hi 你好", replacementRange: NSRange(location: NSNotFound, length: 0))
        let expectedUTF8 = Data("hi 你好".utf8)
        wait("siblings receive insertText UTF-8") {
            readNewBytes(log1) == expectedUTF8 && readNewBytes(log2) == expectedUTF8
        }
        check(readNewBytes(log1) == expectedUTF8, "pane1 exact insertText bytes")
        check(readNewBytes(log2) == expectedUTF8, "pane2 exact insertText bytes")
        check(readNewBytes(log0).isEmpty || readNewBytes(log0) == expectedUTF8, "source never receives duplicate insertText")

        // Test keyDown control keys (Return, Ctrl-C, Up arrow, Backspace, Tab, Option-f)
        [log0, log1, log2].forEach(clearLog)
        let controlEvents: [(NSEvent, [UInt8], String)] = [
            (keyEvent(keyCode: 36, characters: "\r", windowNumber: window.windowNumber), [0x0d], "Return"),
            (
                keyEvent(keyCode: 8, characters: "\u{03}", ignoringModifiers: "c", modifiers: .control, windowNumber: window.windowNumber),
                [0x03], "Ctrl-C"
            ),
            (keyEvent(keyCode: 126, characters: "\u{f700}", windowNumber: window.windowNumber), [0x1b, 0x5b, 0x41], "Up Arrow"),
            (keyEvent(keyCode: 51, characters: "\u{7f}", windowNumber: window.windowNumber), [0x7f], "Backspace"),
            (keyEvent(keyCode: 48, characters: "\t", windowNumber: window.windowNumber), [0x09], "Tab"),
            (
                keyEvent(keyCode: 3, characters: "ƒ", ignoringModifiers: "f", modifiers: .option, windowNumber: window.windowNumber),
                [0x1b, 0x66], "Option-f"
            ),
        ]
        var expectedControl = Data()
        for (event, bytes, _) in controlEvents {
            source.keyDown(with: event)
            expectedControl.append(contentsOf: bytes)
        }
        wait("siblings receive exact control key bytes without double-send") {
            readNewBytes(log1).count >= expectedControl.count && readNewBytes(log2).count >= expectedControl.count
        }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        check(
            readNewBytes(log1) == expectedControl,
            "pane1 exact control bytes (\(readNewBytes(log1) as NSData) vs \(expectedControl as NSData))")
        check(
            readNewBytes(log2) == expectedControl,
            "pane2 exact control bytes (\(readNewBytes(log2) as NSData) vs \(expectedControl as NSData))")
        check(readNewBytes(log0).count <= expectedControl.count, "source received no duplicate control bytes")

        // Single-line paste
        [log0, log1, log2].forEach(clearLog)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("paste-one", forType: .string)
        NSApp.sendAction(#selector(NSText.paste(_:)), to: source, from: nil)
        let expectedPaste = Data("paste-one".utf8)
        wait("siblings receive single-line paste") {
            readNewBytes(log1) == expectedPaste && readNewBytes(log2) == expectedPaste
        }
        check(readNewBytes(log1) == expectedPaste, "pane1 single-line paste")
        check(readNewBytes(log2) == expectedPaste, "pane2 single-line paste")

        // Finder file URL paste broadcasts quoted path to source and siblings
        [log0, log1, log2].forEach(clearLog)
        let spacedFileURL = logDirectory.appendingPathComponent("file with space.txt")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([spacedFileURL as NSURL])
        let expectedFilePaste = Data(AlacrittyTerminalView.shellToken(for: spacedFileURL.path).utf8)
        NSApp.sendAction(#selector(NSText.paste(_:)), to: source, from: nil)
        wait("siblings receive Finder file URL paste") {
            readNewBytes(log0) == expectedFilePaste
                && readNewBytes(log1) == expectedFilePaste
                && readNewBytes(log2) == expectedFilePaste
        }
        check(readNewBytes(log0) == expectedFilePaste, "source Finder file URL paste")
        check(readNewBytes(log1) == expectedFilePaste, "pane1 Finder file URL paste")
        check(readNewBytes(log2) == expectedFilePaste, "pane2 Finder file URL paste")

        // Default off: multiline paste broadcasts immediately without a sheet
        check(!settings.confirmUnsafePaste, "unsafe-paste confirmation defaults to off")
        [log0, log1, log2].forEach(clearLog)
        let directMultiline = "direct-1\ndirect-2"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(directMultiline, forType: .string)
        NSApp.sendAction(#selector(NSText.paste(_:)), to: source, from: nil)
        let expectedDirectMultiline = Data("direct-1\rdirect-2".utf8)
        wait("siblings receive multiline paste directly when confirmation is off") {
            readNewBytes(log1) == expectedDirectMultiline && readNewBytes(log2) == expectedDirectMultiline
        }
        check(window.attachedSheet == nil, "no sheet opens for multiline paste when confirmUnsafePaste is off")
        check(readNewBytes(log1) == expectedDirectMultiline, "pane1 direct multiline paste")
        check(readNewBytes(log2) == expectedDirectMultiline, "pane2 direct multiline paste")

        settings.confirmUnsafePaste = true

        // Unsafe paste (multiline, combining-mark breaks, raw ESC, C1 CSI): DENY must NOT broadcast
        let unsafeDenyCases: [(String, String)] = [
            ("multiline", "multi-deny-1\nmulti-deny-2"),
            ("combining-mark LF", "multi-deny\n\u{0301}"),
            ("combining-mark CR", "multi-deny\r\u{0301}"),
            ("single-line ESC submit", "escape\u{1b}[27;9;13~"),
            ("single-line C1 CSI terminator", "c1\u{9b}201~"),
        ]
        for (label, payload) in unsafeDenyCases {
            [log0, log1, log2].forEach(clearLog)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(payload, forType: .string)
            NSApp.sendAction(#selector(NSText.paste(_:)), to: source, from: nil)
            wait("\(label) deny confirmation sheet appears") { window.attachedSheet != nil }
            if let sheet = window.attachedSheet,
                let cancelButton = sheet.contentView.flatMap({ view in
                    descendants(view).compactMap { $0 as? NSButton }.first { $0.title == "Cancel" }
                })
            {
                cancelButton.performClick(nil)
            } else if let sheet = window.attachedSheet {
                window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            }
            wait("\(label) deny sheet closes") { window.attachedSheet == nil }
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.2))
            check(
                readNewBytes(log0).isEmpty && readNewBytes(log1).isEmpty && readNewBytes(log2).isEmpty,
                "denied \(label) paste does not reach source or siblings")
        }

        // Multiline paste: APPROVE broadcasts once
        [log0, log1, log2].forEach(clearLog)
        let multilineApprove = "multi-ok-1\nmulti-ok-2"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(multilineApprove, forType: .string)
        NSApp.sendAction(#selector(NSText.paste(_:)), to: source, from: nil)
        wait("multiline approve confirmation sheet appears") { window.attachedSheet != nil }
        if let sheet = window.attachedSheet,
            let pasteButton = sheet.contentView.flatMap({ view in
                descendants(view).compactMap { $0 as? NSButton }.first { $0.title == "Paste" }
            })
        {
            pasteButton.performClick(nil)
        } else if let sheet = window.attachedSheet {
            window.endSheet(sheet, returnCode: .alertFirstButtonReturn)
        }
        wait("multiline approve sheet closes") { window.attachedSheet == nil }
        // Both Ghostty's sendText and Alacritty's AlacrittyKeyMap.paste normalize LF to CR for terminal submission.
        let expectedMultiline = Data("multi-ok-1\rmulti-ok-2".utf8)
        wait("siblings receive approved multiline paste") {
            readNewBytes(log1).count >= expectedMultiline.count && readNewBytes(log2).count >= expectedMultiline.count
        }
        check(
            readNewBytes(log1) == expectedMultiline,
            "pane1 approved multiline paste (\(readNewBytes(log1) as NSData) vs \(expectedMultiline as NSData))")
        check(
            readNewBytes(log2) == expectedMultiline,
            "pane2 approved multiline paste (\(readNewBytes(log2) as NSData) vs \(expectedMultiline as NSData))")

        // Multiline paste: EDIT before APPROVE broadcasts edited text to source and siblings
        [log0, log1, log2].forEach(clearLog)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString("orig-1\norig-2", forType: .string)
        NSApp.sendAction(#selector(NSText.paste(_:)), to: source, from: nil)
        wait("multiline edit confirmation sheet appears") { window.attachedSheet != nil }
        if let sheet = window.attachedSheet, let contentView = sheet.contentView {
            let editor = descendants(contentView).compactMap { $0 as? NSTextView }.first {
                $0.identifier?.rawValue == "unsafe-paste-editor"
            }
            check(editor?.isEditable == true, "broadcast confirmation sheet editor is editable")
            editor?.string = "edited-1\nedited-2"
            editor?.didChangeText()
            if let pasteButton = descendants(contentView).compactMap({ $0 as? NSButton }).first(where: { $0.title == "Paste" }) {
                pasteButton.performClick(nil)
            }
        }
        wait("multiline edit sheet closes") { window.attachedSheet == nil }
        let expectedEdited = Data("edited-1\redited-2".utf8)
        wait("source and siblings receive edited multiline paste") {
            readNewBytes(log0) == expectedEdited
                && readNewBytes(log1) == expectedEdited
                && readNewBytes(log2) == expectedEdited
        }
        check(readNewBytes(log0) == expectedEdited, "source received edited broadcast paste")
        check(readNewBytes(log1) == expectedEdited, "pane1 received edited broadcast paste")
        check(readNewBytes(log2) == expectedEdited, "pane2 received edited broadcast paste")
        settings.confirmUnsafePaste = false

        // Stop button turns off broadcast
        headerStopButton?.performClick(nil)
        check(!tab.isBroadcastInputEnabled, "main header stop button disables broadcast")
        check(TerminalBroadcastController.shared.toggle(tab), "re-enable broadcast")

        // Hint mode suppression
        [log0, log1, log2].forEach(clearLog)
        source.hintMode.present(action: .copy)
        TerminalBroadcastController.shared.broadcastText("hint-suppressed", from: source)
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.12))
        check(readNewBytes(log1).isEmpty && readNewBytes(log2).isEmpty, "hint mode suppresses broadcast")
        source.hintMode.dismiss(restoringFocus: false)

        // Copy Mode suppression
        [log0, log1, log2].forEach(clearLog)
        let copyTextView = TerminalCopyModeTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        host.addSubview(copyTextView)
        let previousResponder = window.firstResponder
        window.makeFirstResponder(copyTextView)
        if TerminalCopyModeController.isPresented(in: window) {
            TerminalBroadcastController.shared.broadcastText("copy-suppressed", from: source)
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.12))
            check(readNewBytes(log1).isEmpty && readNewBytes(log2).isEmpty, "copy mode suppresses broadcast")
        } else {
            check(false, "copy mode responder fixture failed to activate")
        }
        window.makeFirstResponder(previousResponder)
        copyTextView.removeFromSuperview()

        // Read-only exclusion (3 -> 2 writable stays on, pane2 excluded)
        session2.surface.isReadOnly = true
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        check(tab.isBroadcastInputEnabled, "broadcast stays enabled when 2 writable panes remain")
        check(
            tab.broadcastTargetSessions.count == 2 && !tab.broadcastTargetSessions.contains(where: { $0 === session2 }),
            "read-only pane excluded from targets")
        check(!tab.isBroadcastParticipant(session2), "read-only pane is not a broadcast participant")
        [log0, log1, log2].forEach(clearLog)
        TerminalBroadcastController.shared.broadcastText("ro-check", from: source)
        wait("pane1 receives while read-only pane2 does not") { readNewBytes(log1) == Data("ro-check".utf8) }
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        check(readNewBytes(log2).isEmpty, "read-only pane2 receives no broadcast bytes")

        // Second read-only pane leaves only 1 writable -> auto-disable
        session1.surface.isReadOnly = true
        check(!tab.isBroadcastInputEnabled, "auto-disables when fewer than 2 writable panes remain")

        // Re-enable after unlocking
        session1.surface.isReadOnly = false
        session2.surface.isReadOnly = false
        check(TerminalBroadcastController.shared.toggle(tab), "re-enable after unlocking")

        // Zoom auto-disable
        tab.isZoomed = true
        check(!tab.isBroadcastInputEnabled, "auto-disables when zoomed")
        check(!tab.canEnableBroadcastInput, "cannot enable broadcast while zoomed")
        tab.isZoomed = false
        check(TerminalBroadcastController.shared.toggle(tab), "re-enable after unzoom")

        // Disabled command auto-disable (and disallow re-enable)
        settings.setCommandEnabled(false, for: .broadcastInput)
        check(!tab.isBroadcastInputEnabled, "auto-disables when command disabled")
        check(!TerminalBroadcastController.shared.canToggle(tab), "cannot enable when command disabled")
        settings.setCommandEnabled(true, for: .broadcastInput)
        check(TerminalBroadcastController.shared.toggle(tab), "re-enable after command re-enabled")

        // Close/exit leaving < 2 writable panes
        tab.removePane(pane2.id)
        check(tab.isBroadcastInputEnabled, "stays enabled with 2 remaining panes")
        session1.hasExited = true
        check(!tab.isBroadcastInputEnabled, "auto-disables when session exit leaves < 2 writable panes")

        // Quick Terminal badge + key equivalent toggle
        let qLog0 = logDirectory.appendingPathComponent("q0.bin")
        let qLog1 = logDirectory.appendingPathComponent("q1.bin")
        let qSession0 = TerminalSession(commandArguments: loggerArgs(for: qLog0))
        let qSession1 = TerminalSession(commandArguments: loggerArgs(for: qLog1))
        let qTab = PaneTab(content: .session(qSession0))
        qTab.split(Pane(content: .session(qSession1)), toward: .right)
        let qWorkspace = QuickTerminalWorkspaceView(tab: qTab, split: { _ in }, close: {})
        let qWindow = NSWindow(
            contentRect: NSRect(x: -100000, y: -100000, width: 800, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        qWindow.isReleasedWhenClosed = false
        qWindow.contentView = qWorkspace
        qWindow.orderFront(nil)
        qWorkspace.layoutSubtreeIfNeeded()
        // Wait for both Quick Terminal surfaces to settle before checking live broadcast toggling.
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        let qShortcut = CommandShortcut(character: "b", modifiers: [.command, .control, .option])
        check(settings.setCommandShortcut(qShortcut, for: .broadcastInput) == nil, "bind Quick Terminal test shortcut")
        let toggleEvent = keyEvent(
            keyCode: 11, characters: "b", modifiers: [.command, .control, .option], windowNumber: qWindow.windowNumber)
        check(qWorkspace.handleKeyEquivalent(toggleEvent), "Quick Terminal handles broadcast shortcut")
        check(qTab.isBroadcastInputEnabled, "Quick Terminal broadcast enabled")
        let qOverlay0 = qWorkspace.focusOverlay(for: qTab.allPanes[0].id)!
        let qOverlay1 = qWorkspace.focusOverlay(for: qTab.allPanes[1].id)!
        check(qOverlay0.isBroadcasting && qOverlay0.isBroadcastBadgeVisible, "Quick Terminal pane 0 shows Broadcast badge")
        check(qOverlay1.isBroadcasting && qOverlay1.isBroadcastBadgeVisible, "Quick Terminal pane 1 shows Broadcast badge")
        check(qWorkspace.handleKeyEquivalent(toggleEvent), "Quick Terminal toggles broadcast off")
        check(!qTab.isBroadcastInputEnabled && !qOverlay0.isBroadcastBadgeVisible, "Quick Terminal hides Broadcast badge when off")
        settings.restoreDefaultCommandShortcut(for: .broadcastInput)
        qSession0.terminate()
        qSession1.terminate()
        qWindow.orderOut(nil)

        // Localization check across all 17 languages
        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            AppMenuController.shared.refresh()
            let commandTitle = AppCommand.broadcastInput.title
            check(menuItem.title == commandTitle, "menu title matches localization in \(language)")
            if language != .english {
                check(commandTitle != "Broadcast Input to All Panes", "command title translated in \(language)")
                check(String(localized: "Broadcast") != "Broadcast", "badge translated in \(language)")
                check(String(localized: "Broadcast Input") != "Broadcast Input", "a11y value translated in \(language)")
                check(
                    String(localized: "Broadcasting input to all panes") != "Broadcasting input to all panes",
                    "tooltip translated in \(language)")
                check(String(localized: "Stop Broadcasting Input") != "Stop Broadcasting Input", "stop label translated in \(language)")
            }
        }
        AppLocalization.apply(.english)
        AppMenuController.shared.refresh()

        print("Broadcast input tests (\(backendName)): \(checks - failures) passed, \(failures) failed")
    }
}
