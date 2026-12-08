import AppKit
import ObjectiveC.runtime
@testable import zshell

private enum CopyLastOutputFailure: Error { case failed(String) }

@MainActor
private final class CopyLastOutputApplication: NSApplication {
    weak var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? { fixtureWindow ?? super.keyWindow }

    override func sendEvent(_ event: NSEvent) {
        if [.keyDown, .keyUp, .flagsChanged].contains(event.type) { return }
        super.sendEvent(event)
    }
}

@main
@MainActor
struct TerminalCopyLastOutputSurfaceTests {
    private static var checks = 0
    private static let clipboard = NSPasteboard(name: .init("sh.zshell.copy-last-output-test.\(UUID().uuidString)"))
    private static var gui: Bool { ProcessInfo.processInfo.environment["ZSHELL_TEST_COMMAND_BLOCK_GUI"] == "1" }

    static func main() {
        let app = CopyLastOutputApplication.shared
        app.setActivationPolicy(gui ? .regular : .prohibited)
        Timer.scheduledTimer(withTimeInterval: 0, repeats: false) { _ in
            MainActor.assumeIsolated {
                do {
                    try run()
                    exit(0)
                } catch {
                    fputs("Copy last output surface failed: \(error)\n", stderr)
                    exit(1)
                }
            }
        }
        app.run()
    }

    private static func run() throws {
        setbuf(stdout, nil)
        let app = CopyLastOutputApplication.shared as! CopyLastOutputApplication
        let previousApplication = NSWorkspace.shared.frontmostApplication
        if !gui { QuickTerminalOffscreen.install() }
        defer { if gui { previousApplication?.activate(options: []) } }
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard ["/tmp/zshell-command-block-tests-", "/private/tmp/zshell-command-block-tests-"].contains(where: home.path.hasPrefix) else {
            throw CopyLastOutputFailure.failed("probe requires a disposable HOME")
        }
        guard let pasteboardMethod = class_getClassMethod(NSPasteboard.self, NSSelectorFromString("generalPasteboard")) else {
            throw CopyLastOutputFailure.failed("pasteboard getter unavailable")
        }
        let replacement: @convention(block) (AnyObject) -> NSPasteboard = { _ in clipboard }
        let replacementIMP = imp_implementationWithBlock(replacement)
        let originalIMP = method_setImplementation(pasteboardMethod, replacementIMP)
        defer {
            method_setImplementation(pasteboardMethod, originalIMP)
            imp_removeBlock(replacementIMP)
            clipboard.releaseGlobally()
        }
        try check(NSPasteboard.general === clipboard, "production clipboard calls use only the named fixture pasteboard")
        try """
        HISTFILE=/dev/null
        unsetopt SHARE_HISTORY INC_APPEND_HISTORY INC_APPEND_HISTORY_TIME APPEND_HISTORY
        PROMPT='COPY_READY> '
        RPROMPT=''
        PS2=''
        """.write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        if ProcessInfo.processInfo.environment["ZSHELL_TEST_SOURCE_SHELL_INTEGRATION"] == "1" {
            let integration = home.appendingPathComponent("boundary-integration", isDirectory: true)
            try FileManager.default.createDirectory(
                at: integration.appendingPathComponent("command-tasks"), withIntermediateDirectories: true)
            try TerminalCommandTaskShellIntegration.script(in: integration)
                .write(to: home.appendingPathComponent(".zlogin"), atomically: true, encoding: .utf8)
        }
        let root = CommandLine.arguments[1]
        let backend = CommandLine.arguments[2]
        let settings = AppSettings.shared
        settings.language = .english
        settings.terminalBackend = backend == "ghostty" ? .libghostty : .alacritty
        settings.terminalStartupProgram = ""
        settings.restoreTerminalHistory = false
        settings.preserveTerminalSessions = false
        settings.resumeAgentConversations = false
        settings.commandHistoryEnabled = false
        settings.promptQueueAutoDispatch = false
        settings.copyOnSelect = false
        settings.notifyOnError = false
        AppMenuController.shared.install()
        guard let mainMenu = NSApp.mainMenu, let terminal = AppMenuController.submenu(.terminal, in: mainMenu),
            let item = terminal.items.first(where: { $0.identifier?.rawValue == "terminal-copy-last-command-output" })
        else { throw CopyLastOutputFailure.failed("Terminal menu is missing Copy Last Command Output") }
        try check(item.keyEquivalent.isEmpty, "copy action adds no keyboard shortcut")
        let manager = TerminalManager()
        manager.projects.forEach { manager.close($0) }
        let project = Project(fallbackName: "Copy output fixture", manager: manager, createInitialSession: false)
        project.customDirectory = root
        manager.projects.append(project)
        manager.selectedProjectID = project.id
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 480),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.identifier = .init("main-copy-last-output-fixture")
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        guard let session = project.newSession(directory: root) else { throw CopyLastOutputFailure.failed("shell missing") }
        let surface = session.surface
        window.contentView = surface
        window.makeKeyAndOrderFront(nil)
        surface.setSurfaceVisible(true)
        defer {
            GlobalTerminalOverlay.shared.stop()
            settings.quickTerminalEnabled = false
            manager.windowClosed()
            pump(0.2)
            window.contentView = nil
            window.close()
            app.fixtureWindow = nil
        }
        try focus(surface, in: window)
        try wait("initial shell prompt becomes ready") { session.terminalPromptQueueIsReady }
        try unavailable(item, "new shell has no completed command")
        for (command, expected, status) in [
            ("printf 'hello'", "hello", 0),
            ("printf 'hello%%'", "hello%", 0),
            ("printf 'hello\\n'", "hello", 0),
            ("printf 'failed%%'; false", "failed%", 1),
        ] {
            let record = try run(command, in: session)
            try check(record.exitCode == status, "output boundary preserves the command exit code")
            try copy(item, expected: expected)
            try check(surface.commandRegion(at: record.outputLocation!) != nil, "prompt decoration retains a navigable command region")
        }
        let fullWidth = surface.commandOutputColumns!
        let fullWidthRecord = try run("printf '%*s' \(fullWidth) '' | tr ' ' Z", in: session)
        let fullWidthText = surface.commandText(at: fullWidthRecord.outputLocation!, part: .output)
        try check(
            fullWidthText?.count == fullWidth,
            "full-width output retains all \(fullWidth) characters; extracted \(fullWidthText?.count ?? -1)")
        try copy(item, expected: String(repeating: "Z", count: fullWidth))
        try check(surface.selectCommand(at: fullWidthRecord.outputLocation!), "full-width output can be selected")
        try check(
            surface.readSelectedText(maxBytes: fullWidth * 4) == String(repeating: "Z", count: fullWidth),
            "full-width selection retains the last output character")
        let first = try run("for n in {1..70}; do printf 'OLDER_%s\\n' \"$n\"; done", in: session)
        let latest = try run("printf '\\033[31m你好 café 👩🏽‍💻\\033[0m\\n第二行\\n'", in: session)
        let expected = surface.commandText(at: latest.outputLocation!, part: .output)!
        try check(
            expected.contains("你好 café 👩🏽‍💻\n第二行") && !expected.contains("\u{1b}"),
            "native extraction preserves Unicode and removes terminal styles")
        try check(surface.selectCommand(at: first.outputLocation!), "fixture selects older output away from the live bottom")
        pump(0.15)
        let selected = surface.readSelectedText(maxBytes: 100_000)
        let visible = surface.readVisibleText(maxLines: 500, maxColumns: 2_000)
        let position = session.commandScrollPosition
        let records = surface.commandRecords
        try copy(item, expected: expected)
        try check(surface.readSelectedText(maxBytes: 100_000) == selected, "copy preserves the original selection")
        try check(
            surface.readVisibleText(maxLines: 500, maxColumns: 2_000) == visible && session.commandScrollPosition == position,
            "copy preserves viewport and scroll position")
        try check(surface.commandRecords == records && session.terminalPromptQueueIsReady, "copy never submits terminal input")
        surface.isReadOnly = true
        try copy(item, expected: expected)
        try check(surface.isReadOnly, "copy leaves read-only mode enabled")
        surface.isReadOnly = false

        let host = NSView(frame: window.contentView!.bounds)
        window.contentView = host
        host.addSubview(surface)
        let editor = NSTextView(frame: NSRect(x: 10, y: 10, width: 250, height: 80))
        host.addSubview(editor)
        try focus(editor, in: window)
        try unavailable(item, "editor focus blocks validation and retained action dispatch")
        editor.removeFromSuperview()
        let field = NSSearchField(frame: NSRect(x: 10, y: 10, width: 250, height: 26))
        host.addSubview(field)
        try focus(field, in: window, fieldEditor: true)
        try unavailable(item, "find-field focus does not fall back to the selected terminal")
        field.removeFromSuperview()
        window.makeFirstResponder(nil)
        try unavailable(item, "no terminal responder preserves the clipboard")
        window.contentView = surface
        try focus(surface, in: window)
        let otherWindow = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 250, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        let otherEditor = NSTextView(frame: otherWindow.contentView!.bounds)
        otherWindow.contentView = otherEditor
        try focus(otherEditor, in: otherWindow)
        try unavailable(item, "another key window cannot copy the workspace terminal")
        otherWindow.close()
        try focus(surface, in: window)
        try copy(item, expected: expected)

        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 250, height: 100), styleMask: [.titled], backing: .buffered, defer: false)
        window.beginSheet(sheet)
        pump(0.1)
        try unavailable(item, "attached sheet blocks copying from the underlying terminal")
        window.endSheet(sheet)
        sheet.orderOut(nil)
        try focus(surface, in: window)
        let modalSession = NSApp.beginModalSession(for: otherWindow)
        try check(NSApp.modalWindow != nil, "fixture establishes an actual AppKit modal session")
        try unavailable(item, "modal session blocks underlying terminal copying")
        NSApp.endModalSession(modalSession)
        try focus(surface, in: window)

        let blocking = surface.commandRouting.contextMenuItem()
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        try unavailable(item, "Block Zshell Commands prevents app-level copying")
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        try start("printf 'RUNNING_ONLY\\n'; read -r -k 1; printf '\\nFINISHED_ONLY\\n'", in: session)
        try wait("in-progress command has an unfinished live record") {
            surface.commandRecords.last?.finishedAt == nil && surface.commandRecords.last?.id != latest.id
        }
        try copy(item, expected: expected)
        surface.sendText("x")
        try wait("streaming command finishes") { session.terminalPromptQueueIsReady && surface.commandRecords.last?.finishedAt != nil }
        let completed = surface.commandRecords.last!
        try copy(item, expected: surface.commandText(at: completed.outputLocation!, part: .output)!)
        _ = try run(":", in: session)
        try unavailable(item, "empty latest output never falls back to earlier output")
        try start("printf 'BUSY_AFTER_EMPTY\\n'; read -r -k 1", in: session)
        try wait("command after empty output is running") { surface.commandRecords.last?.finishedAt == nil }
        try unavailable(item, "running output never replaces the latest empty completed result")
        surface.sendText("x")
        try wait("busy fixture completes") { session.terminalPromptQueueIsReady }

        _ = try run("printf 'BEFORE_ALTERNATE\\n'", in: session)
        try start("printf '\\033[?1049hCOPY_ALTERNATE_READY'; read -r -k 1; printf '\\033[?1049l'", in: session)
        try wait("real terminal enters alternate screen") {
            surface.readVisibleText(maxLines: 100, maxColumns: 1_000)?.contains("COPY_ALTERNATE_READY") == true
        }
        try unavailable(item, "alternate screen cannot copy retained primary-buffer output")
        surface.sendText("x")
        try wait("terminal returns to main buffer") { session.terminalPromptQueueIsReady }
        _ = try run("for n in {1..11000}; do printf 'EXPIRE_%s\\n' \"$n\"; done", in: session)
        let expired = surface.commandRecords.last!
        try check(
            expired.outputLocation.flatMap { surface.commandRegion(at: $0) } == nil,
            "latest completed output actually expires from retained scrollback")
        try unavailable(item, "expired latest output preserves clipboard")
        _ = try run("printf 'CLEAR_ME\\n'", in: session)
        try check(validate(item), "valid output enables action before clearing")
        surface.clearScreen()
        try unavailable(item, "execution rechecks cleared output before writing")

        let overlay = GlobalTerminalOverlay.shared
        settings.quickTerminalEnabled = true
        settings.quickTerminalMode = .reuse
        overlay.toggle()
        try wait("Quick Terminal opens its independent surface") { overlay.workspace?.sessions.first?.surface.window?.isVisible == true }
        guard let quick = overlay.workspace?.sessions.first, let panel = quick.surface.window else {
            throw CopyLastOutputFailure.failed("quick shell missing")
        }
        try focus(quick.surface, in: panel)
        try unavailable(item, "fresh Quick Terminal never falls back to workspace output")
        let quickRecord = try run("printf 'QUICK_ONLY\\n第二行\\n'", in: quick)
        quick.surface.isReadOnly = true
        try copy(item, expected: quick.surface.commandText(at: quickRecord.outputLocation!, part: .output)!)
        try check(quick.surface.isReadOnly, "Quick Terminal copying respects the input lock")
        try check(validate(item), "live terminal enables the action before termination")
        quick.terminate()
        try unavailable(item, "terminated session rejects previously enabled action")
        overlay.stop()
        try focus(surface, in: window)
        if !gui { try check(QuickTerminalOffscreen.isSafe(), "offscreen test never acquires system focus") }
        print("Copy last output \(backend) surfaces: \(checks) checks passed")
    }

    private static func validate(_ item: NSMenuItem) -> Bool {
        (item.target as? NSMenuItemValidation)?.validateMenuItem(item) ?? false
    }

    private static func unavailable(_ item: NSMenuItem, _ message: String) throws {
        clipboard.clearContents()
        clipboard.setString("COPY_SENTINEL", forType: .string)
        clipboard.setData(Data([1, 2, 3]), forType: .init("sh.zshell.fixture"))
        let revision = clipboard.changeCount
        try check(!validate(item), message)
        try invoke(item, permitsModalRejection: true)
        try check(
            clipboard.changeCount == revision && clipboard.string(forType: .string) == "COPY_SENTINEL",
            "unavailable action leaves pasteboard contents and revision unchanged")
    }

    private static func copy(_ item: NSMenuItem, expected: String) throws {
        clipboard.clearContents()
        clipboard.setData(Data([1, 2, 3]), forType: .init("sh.zshell.fixture"))
        try check(validate(item), "native copy menu validation succeeds")
        try invoke(item)
        try check(clipboard.string(forType: .string) == expected, "menu copies exactly the newest completed output as plain text")
        try check(clipboard.data(forType: .init("sh.zshell.fixture")) == nil, "successful copy clears previous pasteboard types")
    }

    private static func invoke(_ item: NSMenuItem, permitsModalRejection: Bool = false) throws {
        guard let action = item.action else { throw CopyLastOutputFailure.failed("menu selector missing") }
        let dispatched = NSApp.sendAction(action, to: item.target, from: item)
        if !dispatched, permitsModalRejection,
            let target = item.target as? NSObject, target.responds(to: action)
        {
            target.perform(action, with: item)
            try check(true, "retained selector revalidates even when AppKit blocks modal dispatch")
        } else {
            try check(dispatched, "AppKit dispatches the production menu selector")
        }
    }

    private static func start(_ command: String, in session: TerminalSession) throws {
        try wait("shell accepts fixture input") { session.terminalPromptQueueIsReady }
        guard session.sendCommand(command, asPaste: true), session.sendEnter() else {
            throw CopyLastOutputFailure.failed("fixture input rejected")
        }
    }

    private static func run(_ command: String, in session: TerminalSession) throws -> TerminalCommandRecord {
        let previous = Set(session.surface.commandRecords.map(\.id))
        try start(command, in: session)
        try wait("fixture command finishes with native metadata") {
            session.terminalPromptQueueIsReady
                && session.surface.commandRecords.contains { !previous.contains($0.id) && $0.finishedAt != nil }
        }
        pump(0.1)
        return session.surface.commandRecords.last!
    }

    private static func focus(_ responder: NSResponder, in window: NSWindow, fieldEditor: Bool = false) throws {
        if gui {
            window.makeKeyAndOrderFront(nil)
            if !window.styleMask.contains(.nonactivatingPanel) { NSApp.activate(ignoringOtherApps: true) }
        } else {
            (NSApp as! CopyLastOutputApplication).fixtureWindow = window
        }
        window.makeFirstResponder(responder)
        try wait("fixture owns the expected native responder") {
            NSApp.keyWindow === window
                && (fieldEditor ? (window.firstResponder as? NSTextView)?.isFieldEditor == true : window.firstResponder === responder)
                && (!gui || window.isKeyWindow)
        }
    }

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw CopyLastOutputFailure.failed(message) }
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
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }
}
