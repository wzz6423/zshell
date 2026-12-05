import AppKit
import ObjectiveC.runtime
@testable import zshell

private enum NavigationSurfaceFailure: Error { case failed(String) }

@MainActor
private final class NavigationApplication: NSApplication {
    static let fixtureKeyMarker: Int64 = 0x5A53_4845_4C4C
    weak var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? { fixtureWindow ?? super.keyWindow }

    override func sendEvent(_ event: NSEvent) {
        // Unrelated keyboard input must not contaminate the disposable shell.
        if [.keyDown, .keyUp, .flagsChanged].contains(event.type),
            event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.fixtureKeyMarker
        {
            return
        }
        super.sendEvent(event)
    }
}

@main
@MainActor
struct TerminalCommandNavigationSurfaceTests {
    private static var checks = 0

    static func main() {
        let app = NavigationApplication.shared
        app.setActivationPolicy(ProcessInfo.processInfo.environment["ZSHELL_TEST_COMMAND_BLOCK_GUI"] == "1" ? .regular : .prohibited)
        Timer.scheduledTimer(withTimeInterval: 0, repeats: false) { _ in
            MainActor.assumeIsolated {
                do {
                    try run()
                    exit(0)
                } catch {
                    fputs("Command navigation surface failed: \(error)\n", stderr)
                    exit(1)
                }
            }
        }
        app.run()
    }

    private static func run() throws {
        setbuf(stdout, nil)
        let app = NavigationApplication.shared as! NavigationApplication
        let gui = ProcessInfo.processInfo.environment["ZSHELL_TEST_COMMAND_BLOCK_GUI"] == "1"
        let previousApplication = NSWorkspace.shared.frontmostApplication
        if !gui { QuickTerminalOffscreen.install() }
        defer { if gui { previousApplication?.activate(options: []) } }
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let backend = CommandLine.arguments[2]
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard ["/tmp/zshell-command-block-tests-", "/private/tmp/zshell-command-block-tests-"].contains(where: home.path.hasPrefix) else {
            throw NavigationSurfaceFailure.failed("navigation surface tests require a disposable HOME")
        }
        // Foundation ignores the fixture TMPDIR on macOS; native exports must use the directory it validates.
        setenv("TMPDIR", FileManager.default.temporaryDirectory.path, 1)
        try """
        HISTFILE=/dev/null
        unsetopt SHARE_HISTORY INC_APPEND_HISTORY INC_APPEND_HISTORY_TIME APPEND_HISTORY
        bindkey -e
        PROMPT='NAV_READY> '
        RPROMPT=''
        PS2=''
        """.write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let settings = AppSettings.shared
        settings.language = .english
        settings.terminalBackend = backend == "ghostty" ? .libghostty : .alacritty
        settings.terminalStartupProgram = ""
        settings.restoreTerminalHistory = false
        settings.preserveTerminalSessions = false
        settings.resumeAgentConversations = false
        settings.commandHistoryEnabled = false
        settings.promptQueueAutoDispatch = false
        settings.notifyOnError = false
        AppMenuController.shared.install()
        let manager = TerminalManager()
        manager.projects.forEach { manager.close($0) }
        let project = Project(fallbackName: "Command navigation fixture", manager: manager, createInitialSession: false)
        project.customDirectory = root.path
        manager.projects.append(project)
        manager.selectedProjectID = project.id
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 480),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.identifier = .init("main-command-navigation-fixture")
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        guard let session = project.newSession(directory: root.path) else { throw NavigationSurfaceFailure.failed("shell missing") }
        let surface = session.surface
        window.contentView = surface
        window.makeKeyAndOrderFront(nil)
        if gui { NSApp.activate(ignoringOtherApps: true) } else { app.fixtureWindow = window }
        window.makeFirstResponder(surface)
        surface.setSurfaceVisible(true)
        defer {
            GlobalTerminalOverlay.shared.stop()
            settings.quickTerminalEnabled = false
            manager.windowClosed()
            pump(0.3)
            window.contentView = nil
            window.close()
            app.fixtureWindow = nil
        }
        try focus(surface, in: window)
        guard let mainMenu = NSApp.mainMenu, let terminal = AppMenuController.submenu(.terminal, in: mainMenu),
            let previous = terminal.items.first(where: { $0.identifier?.rawValue == "terminal-previous-command-output" }),
            let next = terminal.items.first(where: { $0.identifier?.rawValue == "terminal-next-command-output" })
        else { throw NavigationSurfaceFailure.failed("native command navigation menu missing") }
        try check(
            previous.keyEquivalent == "\u{f700}" && next.keyEquivalent == "\u{f701}", "navigation exposes native arrow key equivalents")
        try check(previous.keyEquivalentModifierMask == [.command, .shift], "navigation uses Command-Shift arrows")
        let first = try run("printf 'NAV_FIRST_START\\n'; for n in {1..70}; do printf 'NAV_FIRST_%s\\n' \"$n\"; done", in: session)
        let second = try run("printf 'NAV_SECOND_START\\n'; for n in {1..70}; do printf 'NAV_SECOND_%s\\n' \"$n\"; done", in: session)
        for n in 1 ... 3 { _ = try run("printf 'NAV_SHORT_\(n)\\n'", in: session) }
        try check(validate(previous) && !validate(next), "live bottom initially offers previous only")
        try invoke(previous, in: surface)
        try check(!validate(next), "first previous selects the newest short command despite bottom clamping")
        try invoke(previous, in: surface)
        try check(validate(next), "a second previous advances through short commands sharing the viewport")
        try invoke(previous, in: surface)
        try invoke(previous, in: surface)
        try wait("four previous actions reach the second command's real output") { topLine(surface).contains("NAV_SECOND_START") }
        try invoke(previous, in: surface)
        try wait("consecutive navigation reaches the oldest command") { topLine(surface).contains("NAV_FIRST_START") }
        try check(!validate(previous), "oldest native command disables previous")
        try invoke(next, in: surface)
        try wait("next reverses to the adjacent command output") { topLine(surface).contains("NAV_SECOND_START") }
        surface.isReadOnly = true
        try invoke(previous, in: surface)
        try wait("read-only navigation scrolls without unlocking") { topLine(surface).contains("NAV_FIRST_START") }
        try check(surface.isReadOnly, "navigation preserves the input lock")
        surface.isReadOnly = false
        window.setContentSize(NSSize(width: 1_800, height: 480))
        surface.frame = window.contentView!.bounds
        pump(0.25)
        surface.scroll(toFraction: 1)
        pump(0.15)
        try invoke(previous, in: surface)
        try invoke(previous, in: surface)
        try check(validate(next), "short-command navigation has an anchor before width-only resize")
        let beforeWidthResize = session.commandScrollPosition
        let beforeColumns = surface.commandOutputColumns
        window.setContentSize(NSSize(width: 1_900, height: 480))
        surface.frame = window.contentView!.bounds
        pump(0.25)
        try check(
            surface.commandOutputColumns != beforeColumns
                && session.commandScrollPosition?.totalRows == beforeWidthResize?.totalRows
                && session.commandScrollPosition?.viewportRows == beforeWidthResize?.viewportRows,
            "width-only resize changes columns without changing scrollbar row counts")
        try check(!validate(next), "width-only resize resets short-command navigation at live bottom")
        for size in [NSSize(width: 440, height: 400), NSSize(width: 980, height: 550)] {
            window.setContentSize(size)
            surface.frame = window.contentView!.bounds
            pump(0.25)
            surface.scroll(toFraction: 1)
            pump(0.15)
            for _ in 0 ..< 5 { try invoke(previous, in: surface) }
            try wait("navigation resolves live command tokens after resize") { topLine(surface).contains("NAV_FIRST_START") }
        }
        try invoke(next, in: surface)
        try check(surface.revealCommand(at: first.outputLocation!), "history or bookmark reveal targets the first command")
        pump(0.15)
        try check(!validate(previous), "external command reveal discards the old sequential anchor")
        surface.scroll(toFraction: 1)
        pump(0.15)
        try invoke(previous, in: surface)
        surface.beginFind("NAV_FIRST_START")
        surface.stepFind(forward: false)
        pump(0.25)
        surface.endFind()
        try focus(surface, in: window)
        try check(NSApp.keyWindow === window && window.firstResponder === surface, "find leaves the native terminal focused")
        try check(!validate(previous), "find navigation resets the old anchor to the actual viewport")
        surface.scroll(toFraction: 1)
        pump(0.15)
        try invoke(previous, in: surface)
        guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: 2_000, wheel2: 0, wheel3: 0),
            let wheelEvent = NSEvent(cgEvent: wheel)
        else { throw NavigationSurfaceFailure.failed("wheel event missing") }
        for _ in 0 ..< 16 {
            if session.commandScrollPosition?.topRow == 0 { break }
            surface.scrollWheel(with: wheelEvent)
            pump(0.05)
        }
        try wait("wheel scrolling reaches the oldest viewport") { session.commandScrollPosition?.topRow == 0 }
        try check(!validate(previous), "wheel scrolling resets navigation at the oldest viewport")
        surface.scroll(toFraction: 1)
        pump(0.15)
        try invoke(previous, in: surface)
        let homeKey = key(code: 115, character: "\u{f729}", flags: .command, in: window)
        surface.keyDown(with: homeKey)
        pump(0.2)
        try check(!validate(previous), "Command-Home resets navigation before native keyboard scrolling")
        let blocking = surface.commandRouting.contextMenuItem()
        _ = NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        try check(!validate(previous) && !validate(next), "Block Zshell Commands disables command navigation chords")
        _ = NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        try check(surface.revealCommand(at: second.outputLocation!), "keyboard navigation starts at the second command's output")
        pump(0.15)
        let count = session.commandRecords.count
        let up = key(code: 126, character: "\u{f700}", flags: [.command, .shift], in: window)
        try focus(surface, in: window)
        try check(mainMenu.performKeyEquivalent(with: up), "the actual AppKit menu dispatches Command-Shift-Up")
        try wait("Command-Shift-Up reveals the previous command's output") { topLine(surface).contains("NAV_FIRST_START") }
        let down = key(code: 125, character: "\u{f701}", flags: [.command, .shift], in: window)
        try focus(surface, in: window)
        try check(mainMenu.performKeyEquivalent(with: down), "the actual AppKit menu dispatches Command-Shift-Down")
        try wait("Command-Shift-Down reveals the next command's output") { topLine(surface).contains("NAV_SECOND_START") }
        try check(
            session.commandRecords.count == count && session.terminalPromptQueueIsReady,
            "navigation does not type or execute terminal input")
        try blockedChordCheck(session: session, window: window, previous: previous, next: next, root: root)
        try editorChordCheck(session: session, window: window, previous: previous, next: next)
        try copyModeChordCheck(session: session, window: window, previous: previous, next: next)
        try findFieldChordCheck(session: session, window: window, previous: previous, next: next)
        try check(surface.revealCommand(at: second.outputLocation!), "returning to the terminal starts at the second command")
        pump(0.15)
        try dispatch(key(code: 126, character: "\u{f700}", flags: [.command, .shift], in: window), to: surface, in: window)
        try wait("the first shortcut after restoring terminal focus navigates without opening a menu") {
            topLine(surface).contains("NAV_FIRST_START")
        }
        let overlay = GlobalTerminalOverlay.shared
        settings.quickTerminalEnabled = true
        settings.quickTerminalMode = .reuse
        overlay.toggle()
        try wait("Quick Terminal opens its own terminal surface") { overlay.workspace?.sessions.first?.surface.window?.isVisible == true }
        guard let quick = overlay.workspace?.sessions.first, let panel = quick.surface.window else {
            throw NavigationSurfaceFailure.failed("Quick Terminal shell missing")
        }
        if !gui { app.fixtureWindow = panel }
        panel.makeFirstResponder(quick.surface)
        _ = try run("for n in {1..80}; do printf 'NAV_QUICK_%s\\n' \"$n\"; done", in: quick)
        try invoke(previous, in: quick.surface)
        try wait("Quick Terminal navigation reveals its own output") { topLine(quick.surface).contains("NAV_QUICK_1") }
        try check(
            surface.commandRegion(at: second.outputLocation!) != nil, "Quick Terminal navigation preserves the main terminal's records")
        overlay.stop()
        window.makeKeyAndOrderFront(nil)
        if !gui { app.fixtureWindow = window }
        window.makeFirstResponder(surface)
        guard session.sendCommand("printf '\\033[?1049hNAV_ALTERNATE_READY'; read -r -k 1; printf '\\033[?1049l'", asPaste: true),
            session.sendEnter()
        else { throw NavigationSurfaceFailure.failed("alternate-screen fixture command rejected") }
        try wait("fixture enters the real alternate screen") {
            surface.readVisibleText(maxLines: 100, maxColumns: 1_000)?.contains("NAV_ALTERNATE_READY") == true
        }
        try check(!validate(previous) && !validate(next), "alternate screen disables navigation to shell command blocks")
        surface.sendText("x")
        try wait("fixture returns from the alternate screen") { session.terminalPromptQueueIsReady }
        surface.clearScreen()
        pump(0.25)
        try check(!validate(previous) && !validate(next), "clearing terminal output disables stale navigation")
        session.terminate()
        try check(!validate(previous) && !validate(next), "closed terminals cannot receive a retained navigation action")
        if !gui { try check(QuickTerminalOffscreen.isSafe(), "offscreen fixtures do not take system focus") }
        print("Command navigation \(backend) surfaces: \(checks) checks passed")
    }

    private static func blockedChordCheck(
        session: TerminalSession, window: NSWindow, previous: NSMenuItem, next: NSMenuItem, root: URL
    ) throws {
        let script = root.appendingPathComponent("capture-key.py")
        let captured = root.appendingPathComponent("key-bytes")
        let ready = root.appendingPathComponent("capture-ready")
        try """
        import os, pathlib, select, sys, termios, time, tty
        original = termios.tcgetattr(0)
        try:
            tty.setraw(0)
            termios.tcflush(0, termios.TCIFLUSH)
            pathlib.Path(sys.argv[2]).touch()
            data = b''
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                readable, _, _ = select.select([0], [], [], 0.1)
                if readable:
                    data += os.read(0, 1024)
                    if b'\\x04' in data:
                        break
            pathlib.Path(sys.argv[1]).write_bytes(data.partition(b'\\x04')[0])
        finally:
            termios.tcsetattr(0, termios.TCSADRAIN, original)
        """.write(to: script, atomically: true, encoding: .utf8)
        let blocking = session.surface.commandRouting.contextMenuItem()
        _ = NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        defer { _ = NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking) }
        try check(!validate(previous) && !validate(next), "blocking keeps both navigation menu shortcuts unavailable")
        let selector = #selector(NSResponder.keyDown(with:))
        guard let method = class_getInstanceMethod(type(of: session.surface), selector) else {
            throw NavigationSurfaceFailure.failed("native key handler missing")
        }
        let implementation = method_getImplementation(method)
        typealias KeyHandler = @convention(c) (NSView, Selector, NSEvent) -> Void
        let nativeHandler = unsafeBitCast(implementation, to: KeyHandler.self)
        // Native Command-arrow handling can emit no bytes, so observe dispatch as well.
        var received: [UInt16] = []
        let observer: @convention(block) (NSView, NSEvent) -> Void = { view, event in
            if event.modifierFlags.intersection([.command, .shift, .option, .control]) == [.command, .shift],
                [126, 125].contains(event.keyCode)
            {
                received.append(event.keyCode)
            }
            nativeHandler(view, selector, event)
        }
        let observedImplementation = imp_implementationWithBlock(observer)
        method_setImplementation(method, observedImplementation)
        defer {
            method_setImplementation(method, implementation)
            imp_removeBlock(observedImplementation)
        }
        guard let menu = previous.menu, next.menu === menu else { throw NavigationSurfaceFailure.failed("navigation menu missing") }
        let previousIndex = menu.index(of: previous)
        let nextIndex = menu.index(of: next)
        func capture(withNavigation: Bool) throws -> Data {
            if !withNavigation {
                menu.removeItem(next)
                menu.removeItem(previous)
            }
            defer {
                if !withNavigation {
                    menu.insertItem(previous, at: previousIndex)
                    menu.insertItem(next, at: nextIndex)
                }
            }
            try? FileManager.default.removeItem(at: ready)
            try? FileManager.default.removeItem(at: captured)
            let command = "/usr/bin/python3 '\(script.path)' '\(captured.path)' '\(ready.path)'"
            guard session.sendCommand(command, asPaste: true), session.sendEnter() else {
                throw NavigationSurfaceFailure.failed("capture fixture command rejected")
            }
            try wait("foreground raw TUI fixture starts") { FileManager.default.fileExists(atPath: ready.path) }
            try focus(session.surface, in: window)
            let position = session.commandScrollPosition
            received.removeAll()
            for (code, character) in [(UInt16(126), "\u{f700}"), (UInt16(125), "\u{f701}")] {
                let event = key(code: code, character: character, flags: [.command, .shift], in: window)
                // Both captures use AppKit's current event and the existing command blocker.
                NSApp.postEvent(event, atStart: false)
            }
            pump(0.1)
            try check(received == [126, 125], "each blocked shortcut reaches the native surface exactly once")
            try check(session.commandScrollPosition == position, "blocked arrow chords do not navigate the terminal viewport")
            try check(!session.terminalPromptQueueIsReady, "blocked shortcuts leave the raw foreground program running")
            session.surface.sendText("\u{04}")
            try wait("raw TUI fixture exits without executing another command") { session.terminalPromptQueueIsReady }
            return try Data(contentsOf: captured)
        }
        let native = try capture(withNavigation: false)
        let routed = try capture(withNavigation: true)
        try check(
            routed == native,
            "blocked shortcuts preserve the real foreground TUI's native backend key behavior (native=\(native as NSData), navigation=\(routed as NSData))"
        )
    }

    private static func editorChordCheck(
        session: TerminalSession, window: NSWindow, previous: NSMenuItem, next: NSMenuItem
    ) throws {
        let editor = NSTextView(frame: window.contentView!.bounds)
        editor.string = "first line\nsecond line\nlast line"
        editor.isRichText = false
        session.surface.setSurfaceVisible(false)
        window.contentView = editor
        window.makeFirstResponder(editor)
        defer {
            window.contentView = session.surface
            session.surface.setSurfaceVisible(true)
            window.makeFirstResponder(session.surface)
        }
        try check(!validate(previous) && !validate(next), "an editor first responder leaves terminal navigation unavailable")
        let count = session.commandRecords.count
        try selectionChords(in: editor, startingAt: 15, window: window, previous: previous, next: next)
        try check(session.commandRecords.count == count, "editor selection does not dispatch terminal input")
    }

    private static func copyModeChordCheck(
        session: TerminalSession, window: NSWindow, previous: NSMenuItem, next: NSMenuItem
    ) throws {
        TerminalCopyModeController.shared.open(from: session.surface)
        try wait("Copy Mode loads the real terminal snapshot") {
            (window.firstResponder as? TerminalCopyModeTextView)?.string.contains("NAV_FIRST_START") == true
        }
        guard let editor = window.firstResponder as? TerminalCopyModeTextView else {
            throw NavigationSurfaceFailure.failed("Copy Mode editor missing")
        }
        defer { editor.cancelOperation(nil) }
        try check(!validate(previous) && !validate(next), "Copy Mode leaves terminal navigation unavailable")
        let position = session.commandScrollPosition
        try selectionChords(
            in: editor, startingAt: editor.string.utf16.count / 2, window: window, previous: previous, next: next)
        try check(session.commandScrollPosition == position, "Copy Mode selection preserves the underlying terminal viewport")
    }

    private static func findFieldChordCheck(
        session: TerminalSession, window: NSWindow, previous: NSMenuItem, next: NSMenuItem
    ) throws {
        let field = NSTextField(frame: NSRect(x: 10, y: 10, width: 300, height: 24))
        field.stringValue = "NAV_FIRST_START"
        let host = NSView(frame: window.contentView!.bounds)
        window.contentView = host
        host.addSubview(session.surface)
        session.find.present()
        // The production find overlay is a sibling of the terminal surface.
        host.addSubview(field)
        window.makeFirstResponder(field)
        defer {
            session.find.dismiss()
            field.removeFromSuperview()
            window.contentView = session.surface
            window.makeFirstResponder(session.surface)
        }
        guard let editor = field.currentEditor() else { throw NavigationSurfaceFailure.failed("find field editor missing") }
        try check(!validate(previous) && !validate(next), "a find field leaves terminal navigation unavailable")
        try selectionChords(in: editor, startingAt: 4, window: window, previous: previous, next: next)
    }

    private static func selectionChords(
        in editor: NSText, startingAt location: Int, window: NSWindow, previous: NSMenuItem, next: NSMenuItem
    ) throws {
        guard let menu = previous.menu, next.menu === menu else { throw NavigationSurfaceFailure.failed("navigation menu missing") }
        let previousIndex = menu.index(of: previous)
        let nextIndex = menu.index(of: next)
        for (code, character) in [(UInt16(126), "\u{f700}"), (UInt16(125), "\u{f701}")] {
            func selection(withNavigation: Bool) throws -> NSRange {
                if !withNavigation {
                    menu.removeItem(next)
                    menu.removeItem(previous)
                }
                defer {
                    if !withNavigation {
                        menu.insertItem(previous, at: previousIndex)
                        menu.insertItem(next, at: nextIndex)
                    }
                }
                editor.selectedRange = NSRange(location: location, length: 0)
                try dispatch(key(code: code, character: character, flags: [.command, .shift], in: window), to: editor, in: window)
                try wait("the native text system completes the selection command") { editor.selectedRange.length > 0 }
                return editor.selectedRange
            }
            let baseline = try selection(withNavigation: false)
            let selected = try selection(withNavigation: true)
            try check(
                selected == baseline,
                "navigation menu items preserve the exact native text selection")
        }
    }

    private static func run(_ command: String, in session: TerminalSession) throws -> TerminalCommandRecord {
        try wait("zsh reaches an empty prompt") { session.terminalPromptQueueIsReady }
        let existing = Set(session.commandRecords.map(\.id))
        guard session.sendCommand(command, asPaste: true), session.sendEnter() else {
            throw NavigationSurfaceFailure.failed("fixture command rejected")
        }
        try wait("real shell reports command completion") {
            session.terminalPromptQueueIsReady && session.commandRecords.contains { !existing.contains($0.id) && $0.finishedAt != nil }
        }
        pump(0.2)
        return session.commandRecords.first { !existing.contains($0.id) }!
    }

    private static func topLine(_ surface: any TerminalBackendSurface) -> String {
        surface.readVisibleSnapshot()?.rows.first?.text ?? ""
    }

    private static func validate(_ item: NSMenuItem) -> Bool {
        (item.target as? NSMenuItemValidation)?.validateMenuItem(item) ?? false
    }

    private static func invoke(_ item: NSMenuItem, in surface: any TerminalBackendSurface) throws {
        guard let window = surface.window else { throw NavigationSurfaceFailure.failed("navigation surface window missing") }
        try focus(surface, in: window)
        if !validate(item) {
            let responder = NSApp.keyWindow?.firstResponder
            let session = (responder as? any TerminalBackendSurface)?.events as? TerminalSession
            print("Unavailable navigation: key=\(String(describing: NSApp.keyWindow)), responder=\(String(describing: responder))")
            if let session {
                print("Navigation: \(session.commandNavigation); position: \(String(describing: session.commandScrollPosition))")
                print(
                    "Commands: \(session.surface.commandRecords.map { ($0.command, $0.outputLocation.flatMap { session.surface.commandRegion(at: $0)?.outputStart.row }) })"
                )
            }
        }
        try check(validate(item), "native navigation menu is available")
        try check(NSApp.sendAction(item.action!, to: item.target, from: item), "native navigation action dispatches")
        pump(0.15)
    }

    private static func key(code: UInt16, character: String, flags: NSEvent.ModifierFlags, in window: NSWindow) -> NSEvent {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: character,
            charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)!
        let native = event.cgEvent!
        native.setIntegerValueField(.eventSourceUserData, value: NavigationApplication.fixtureKeyMarker)
        return NSEvent(cgEvent: native)!
    }

    private static func focus(_ responder: NSResponder, in window: NSWindow) throws {
        let gui = ProcessInfo.processInfo.environment["ZSHELL_TEST_COMMAND_BLOCK_GUI"] == "1"
        if gui {
            window.makeKeyAndOrderFront(nil)
            if !window.styleMask.contains(.nonactivatingPanel) { NSApp.activate(ignoringOtherApps: true) }
        }
        window.makeFirstResponder(responder)
        try wait("native fixture has the expected keyboard focus") {
            NSApp.keyWindow === window && window.firstResponder === responder
                && (!gui || window.isKeyWindow && (NSApp.isActive || window.styleMask.contains(.nonactivatingPanel)))
        }
    }

    private static func dispatch(_ event: NSEvent, to responder: NSResponder, in window: NSWindow) throws {
        try focus(responder, in: window)
        if ProcessInfo.processInfo.environment["ZSHELL_TEST_COMMAND_BLOCK_GUI"] == "1" {
            NSApp.postEvent(event, atStart: false)
        } else {
            window.sendEvent(event)
        }
        pump(0.05)
    }

    private static func check(_ value: @autoclosure () -> Bool, _ message: String) throws {
        guard value() else { throw NavigationSurfaceFailure.failed(message) }
        checks += 1
        print("PASS \(message)")
    }

    private static func wait(_ message: String, until condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(15)
        while !condition() && Date() < deadline { pump(0.02) }
        try check(condition(), message)
    }

    private static func pump(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}
