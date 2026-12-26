import AppKit
import SwiftUI
@testable import zshell

private final class PaletteApplication: NSApplication {
    weak var fixture: NSWindow?
    override var isActive: Bool { true }
    override var keyWindow: NSWindow? { fixture }
}

private final class PaletteWindow: NSWindow {
    override var isKeyWindow: Bool { NSApp.keyWindow === self }
    private(set) var focusedParkedSession = false

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        if (responder as? NSView)?.superview is TerminalParkingContainerView { focusedParkedSession = true }
        return super.makeFirstResponder(responder)
    }
}

@main
@MainActor
struct AgentPaletteSurfaceTests {
    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        let home = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
        precondition(FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path == home.path)
        QuickTerminalOffscreen.install()
        let app = PaletteApplication.shared as! PaletteApplication
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                run(app)
                exit(0)
            }
        }
        app.run()
    }

    private static func run(_ app: PaletteApplication) {
        let settings = AppSettings.shared
        settings.language = .english
        AppLocalization.apply(.english)
        settings.terminalBackend = TerminalBackend(rawValue: CommandLine.arguments[1])!
        settings.focusFollowsMouse = false
        settings.preserveTerminalSessions = false
        settings.terminalStartupProgram = "/bin/cat"
        let manager = TerminalManager()
        precondition(manager.projects.count == 1 && manager.selectedProject?.tabs.count == 1, "Restored a different backend's workspace")
        let window = PaletteWindow(
            contentRect: NSRect(x: -100000, y: -100000, width: 1100, height: 680),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        app.fixture = window
        manager.attach(to: window)
        window.contentView = NSHostingView(rootView: ContentView(manager: manager).environment(\.locale, AppLocalization.current.locale))
        window.orderFront(nil)
        defer {
            TerminalManager.prepareForApplicationQuit(endAll: true)
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown", timeout: 0.5)
            window.orderOut(nil)
        }
        let first = manager.selectedProject!
        first.customName = "Orchid"
        let codex = first.selectedSession!
        let second = manager.newProject()
        second.customName = "Cedar"
        let claude = second.selectedSession!
        let destination = manager.newProject()
        let source = destination.selectedSession!
        for session in [codex, claude, source] { AgentAutomationMonitor.shared.unregister(session) }
        func report(_ session: TerminalSession, _ phase: ZshellAgentPhase, alias: String = "TwinWorker") {
            session.updateAutomationAgentStatus(
                alias: alias, kind: session === codex ? .codex : .claude,
                phase: phase, authority: .command, reason: "", processID: nil, unseen: phase == .done)
        }
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func agentField() -> NSSearchField? {
            views(window.contentView!.superview!).compactMap { $0 as? NSSearchField }.first { $0.placeholderString == "Search agents…" }
        }
        func query(_ text: String) -> NSTextView {
            manager.toggleCommandPalette()
            settle()
            let fields = views(window.contentView!).compactMap { $0 as? NSTextField }
            guard
                let field = fields.first(where: {
                    ($0.placeholderAttributedString?.string ?? $0.placeholderString) == "Search commands, files, and sessions…"
                })
            else {
                fatalError("Missing command field: \(text), \(manager.isCommandPaletteVisible), \(fields.compactMap(\.placeholderString))")
            }
            precondition(window.makeFirstResponder(field))
            let editor = field.currentEditor() as! NSTextView
            editor.insertText(text, replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
            settle()
            return editor
        }
        func submit(_ editor: NSTextView) {
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            settle()
        }
        report(codex, .blocked, alias: "Agent Sessions Helper")
        report(claude, .done)
        settle()
        precondition(window.makeFirstResponder(source.surface))
        submit(query("Agent Sessions"))
        guard let field = agentField(), let editor = field.currentEditor() as? NSTextView else {
            fatalError("Command palette did not hand search focus to the agent list")
        }
        let table = views(field.superview!).compactMap { $0 as? NSTableView }.first!
        precondition(!manager.isCommandPaletteVisible && table.numberOfRows == 2 && table.selectedRow == 0)
        precondition(claude.agentStatus?.phase == .done, "Reading the list acknowledged a completion")
        report(codex, .blocked)
        settle()
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        editor.insertText("TwinWorker", replacementRange: NSRange(location: 0, length: 0))
        settle()
        precondition(table.selectedRow == 0, "New query retained the previous row")
        report(codex, .working)
        settle()
        precondition(table.selectedRow == 1, "Live status reorder lost the selected session")
        let moved = first.detachTabForTransfer(id: first.selectedTab!.id)!
        destination.adoptTransferredTab(moved, manager: manager)
        destination.selectTab(destination.tabs.first { $0.sessions.contains(source) }!.id, countingUsage: false)
        submit(editor)
        precondition(manager.selectedProject === destination, "Jump kept the wrong project: \(manager.selectedProject?.name ?? "nil")")
        precondition(manager.selectedSession === codex, "Duplicate agent names jumped to the wrong session")
        precondition(!window.focusedParkedSession, "Focused a parked surface before it reached its pane")
        precondition(window.firstResponder === codex.surface, "The transferred terminal did not receive keyboard focus")
        report(codex, .blocked)
        manager.selectedProjectID = second.id
        let direct = query("TwinWorker")
        report(codex, .done)
        report(claude, .blocked)
        settle()
        submit(direct)
        precondition(manager.selectedSession === codex && !manager.isCommandPaletteVisible, "Return followed the new row order")
        precondition(window.firstResponder === codex.surface, "Direct result did not focus the terminal")
        precondition(!window.focusedParkedSession, "A command restored focus to a parked terminal")
        precondition(codex.agentStatus?.phase != .done, "A revealed completion remained unseen")
        report(codex, .done)
        manager.toggleAgentPalette()
        settle()
        precondition(table.selectedRow == 0, "Reopening must prefer the first blocked session")
        claude.agentStatus = nil
        submit(field.currentEditor() as! NSTextView)
        precondition(agentField() != nil && manager.selectedSession === codex && table.numberOfRows == 1)
        report(claude, .blocked)
        settle()
        func click(_ point: NSPoint) {
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(
                    with: type, location: table.convert(point, to: nil), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            NSApp.postEvent(event(.leftMouseUp), atStart: true)
            table.mouseDown(with: event(.leftMouseDown))
            settle()
        }
        click(NSPoint(x: 40, y: table.rect(ofRow: 1).maxY + 10))
        precondition(agentField() != nil && manager.selectedSession === codex, "Blank click jumped to a session")
        click(NSPoint(x: 40, y: table.rect(ofRow: 0).midY))
        precondition(agentField() == nil && manager.selectedSession === claude && window.firstResponder === claude.surface)
        let stale = query("TwinWorker")
        claude.agentStatus = nil
        settle()
        submit(stale)
        precondition(manager.selectedSession === codex && !manager.isCommandPaletteVisible, "A removed selection blocked Return")

        report(claude, .blocked)
        precondition(manager.revealAgentSession(id: claude.id))
        manager.toggleAgentPalette()
        settle()
        precondition(agentField()?.currentEditor() === window.firstResponder, "Deferred focus displaced the reopened agent list")
        manager.toggleAgentPalette()
        manager.toggleAgentPalette()
        settle()
        precondition(agentField()?.currentEditor() === window.firstResponder, "Closing a previous list displaced the reopened list")
        manager.toggleAgentPalette()
        let reopenedCommands = query("Agent Sessions")
        precondition(reopenedCommands === window.firstResponder, "Closing the list displaced command search")
        submit(reopenedCommands)
        manager.toggleAgentPalette()
        settle()

        settings.setCommandEnabled(false, for: .agentPalette)
        submit(query("Agent Sessions"))
        precondition(
            manager.isCommandPaletteVisible && agentField() == nil,
            "Disabled agent command stayed in command results")
        manager.dismissCommandPalette()
        settle()

        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("search")
        try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for name in ["InboxSearchAaaa.txt", "InboxSearchBbbb.txt"] {
            try! name.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        destination.customDirectory = folder.path
        let files = query("InboxSearchAaaa")
        files.insertText("InboxSearchBbbb", replacementRange: NSRange(location: 0, length: files.string.utf16.count))
        settle()
        submit(files)
        precondition(
            manager.selectedProject === destination && destination.focusedContent?.title == "InboxSearchBbbb.txt",
            "The second search retained a stale file selection")
        print(
            "PASS \(CommandLine.arguments[1]): command priority, handoff, reorder, transfer, focus, stale results, click, Return and file search"
        )
    }

    private static func settle() {
        let end = Date().addingTimeInterval(0.2)
        while Date() < end {
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }
}
