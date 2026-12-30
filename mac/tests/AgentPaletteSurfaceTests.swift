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

    func resetFocusedParkedSession() { focusedParkedSession = false }

    override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if current is TerminalParkingContainerView {
                focusedParkedSession = true
                break
            }
            view = current.superview
        }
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
        settings.setCommandEnabled(true, for: .agentPalette)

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

        // Regression checks for zoomed-pane parking, container cleanup,
        // focus restore guards, and Agent Palette caching/selection updates.
        var regressions: [String] = []
        func expect(_ condition: Bool, _ message: String) {
            if !condition { regressions.append(message) }
        }
        func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() {
                if Date() >= deadline { return false }
                while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                    NSApp.sendEvent(event)
                }
                _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            }
            return true
        }
        func containerCounts(_ container: NSView) -> (terminals: Int, scrollbars: Int, queueBars: Int) {
            let terminals = container.subviews.filter { $0 is any TerminalBackendSurface }.count
            let scrollbars = container.subviews.filter { $0 is OverlayScrollbarView }.count
            let queueBars = container.subviews.filter { $0 is PromptQueueBarView }.count
            return (terminals, scrollbars, queueBars)
        }

        // 1. Same-tab zoomed two-pane revealSession(pane2).
        let zoomA = manager.newProject()
        zoomA.customName = "ZoomProjectA"
        let zoomA1 = zoomA.selectedSession!
        zoomA.split(toward: .right)
        let zoomTabA = zoomA.selectedTab!
        let zoomA2 = zoomTabA.sessions.first { $0 !== zoomA1 }!
        for session in [zoomA1, zoomA2] { AgentAutomationMonitor.shared.unregister(session) }
        settle()
        zoomTabA.toggleZoom()
        settle()
        expect(zoomTabA.isZoomed, "Zoom project A tab failed to zoom")
        expect(
            zoomA2.surface.superview is TerminalContainerView && zoomA2.surface.window === window,
            "Zoomed focused pane A2 was stolen from its container during zoom transition")
        expect(
            zoomA1.surface.superview is TerminalParkingContainerView
                && zoomA1.surface.window === window
                && !zoomA1.surface.isSurfaceVisible,
            "Hidden zoomed sibling in project A was not parked with isSurfaceVisible == false (superview=\(String(describing: zoomA1.surface.superview)), sameWindow=\(zoomA1.surface.window === window), visible=\(zoomA1.surface.isSurfaceVisible), focusedA1=\(zoomTabA.focusedPane?.content.id == zoomA1.id))"
        )
        manager.revealSession(zoomA1)
        settle()
        expect(!zoomTabA.isZoomed, "revealSession on hidden zoomed sibling did not unzoom tab")
        expect(window.firstResponder === zoomA1.surface, "revealSession did not focus unzoomed sibling surface")
        if let containerA1 = zoomA1.surface.superview as? TerminalContainerView {
            let counts = containerCounts(containerA1)
            expect(
                counts == (1, 1, 1),
                "Expected single terminal/scrollbar/queueBar after unzoom, got \(counts)")
        } else {
            expect(false, "Unzoomed sibling surface is not mounted in TerminalContainerView")
        }

        // 2. Two zoomed projects cross-project switch.
        let zoomA2PaneID = zoomTabA.paneID(forContent: zoomA2.id)!
        zoomTabA.focusPane(zoomA2PaneID)
        zoomTabA.toggleZoom()
        settle()
        let zoomB = manager.newProject()
        zoomB.customName = "ZoomProjectB"
        let zoomB1 = zoomB.selectedSession!
        zoomB.split(toward: .right)
        let zoomTabB = zoomB.selectedTab!
        let zoomB2 = zoomTabB.sessions.first { $0 !== zoomB1 }!
        for session in [zoomB1, zoomB2] { AgentAutomationMonitor.shared.unregister(session) }
        settle()
        zoomTabB.toggleZoom()
        settle()
        manager.selectedProjectID = zoomA.id
        settle()
        manager.selectedProjectID = zoomB.id
        settle()
        expect(window.firstResponder === zoomB2.surface, "Cross-project switch to zoomed project B did not focus zoomB2")
        if let containerB2 = zoomB2.surface.superview as? TerminalContainerView {
            let forbidden = Set(
                [
                    zoomA1.surface, zoomA1.overlayScrollbar, zoomA1.promptQueueBar,
                    zoomA2.surface, zoomA2.overlayScrollbar, zoomA2.promptQueueBar,
                    zoomB1.surface, zoomB1.overlayScrollbar, zoomB1.promptQueueBar,
                ].map(ObjectIdentifier.init))
            let leaked = containerB2.subviews.contains { forbidden.contains(ObjectIdentifier($0)) }
            let counts = containerCounts(containerB2)
            expect(!leaked && counts == (1, 1, 1), "Zoomed project B container retained foreign or duplicate subviews: \(counts)")
        } else {
            expect(false, "Zoomed project B surface is not mounted in TerminalContainerView")
        }
        expect(
            zoomB1.surface.superview is TerminalParkingContainerView
                && zoomB1.surface.window === window
                && !zoomB1.surface.isSurfaceVisible,
            "Hidden zoomed sibling in project B was not parked with isSurfaceVisible == false")
        expect(
            zoomA1.surface.superview is TerminalParkingContainerView && !zoomA1.surface.isSurfaceVisible
                && zoomA2.surface.superview is TerminalParkingContainerView && !zoomA2.surface.isSurfaceVisible,
            "Inactive zoomed project A sessions were not parked with isSurfaceVisible == false")

        // 3. Command Palette switch from focused terminal to empty, Diff, and ordinary session projects.
        let emptyProject = manager.newProject()
        emptyProject.customName = "EmptyDest"
        emptyProject.closePane(.session(emptyProject.selectedSession!))
        let diffProject = manager.newProject()
        diffProject.customName = "DiffDest"
        let diffInitial = diffProject.selectedSession!
        diffProject.openDiff(
            repoRoot: folder.path, path: "InboxSearchAaaa.txt", staged: false, untracked: true, origPath: nil)
        diffProject.closePane(.session(diffInitial))
        let ordinaryProject = manager.newProject()
        ordinaryProject.customName = "OrdinaryDest"
        let ordinarySession = ordinaryProject.selectedSession!
        AgentAutomationMonitor.shared.unregister(ordinarySession)
        ordinarySession.agentStatus = nil
        ordinarySession.title = "PlainTargetSession"

        func focusZoomB2() {
            manager.selectedProjectID = zoomB.id
            settle()
            _ = window.makeFirstResponder(zoomB2.surface)
            settle()
            window.resetFocusedParkedSession()
        }

        focusZoomB2()
        submit(query("EmptyDest"))
        expect(manager.selectedProject === emptyProject, "Command palette did not switch to empty project")
        expect(!window.focusedParkedSession, "Command palette switch to empty project focused parked terminal A")
        expect(window.firstResponder !== zoomB2.surface, "Command palette switch to empty project left parked terminal A focused")
        if manager.isCommandPaletteVisible { manager.dismissCommandPalette(); settle() }

        focusZoomB2()
        submit(query("DiffDest"))
        expect(manager.selectedProject === diffProject, "Command palette did not switch to diff project")
        expect(!window.focusedParkedSession, "Command palette switch to diff project focused parked terminal A")
        expect(window.firstResponder !== zoomB2.surface, "Command palette switch to diff project left parked terminal A focused")
        if manager.isCommandPaletteVisible { manager.dismissCommandPalette(); settle() }

        focusZoomB2()
        submit(query("PlainTargetSession"))
        expect(manager.selectedSession === ordinarySession, "Command palette did not switch to ordinary session")
        expect(!window.focusedParkedSession, "Command palette switch to ordinary session focused parked terminal A")
        expect(window.firstResponder !== zoomB2.surface, "Command palette switch to ordinary session left parked terminal A focused")
        if manager.isCommandPaletteVisible { manager.dismissCommandPalette(); settle() }

        // 4. Agent Palette dismiss after external project switch must not focus parked terminal.
        focusZoomB2()
        manager.toggleAgentPalette()
        settle()
        expect(agentField()?.currentEditor() === window.firstResponder, "Agent palette did not take focus before external switch")
        manager.selectedProjectID = emptyProject.id
        settle()
        window.resetFocusedParkedSession()
        manager.toggleAgentPalette()
        settle()
        expect(!window.focusedParkedSession, "Agent palette dismiss after external switch focused parked terminal")
        expect(window.firstResponder !== zoomB2.surface, "Agent palette dismiss restored focus to parked terminal")

        // 5. Agent Palette filter typing must not re-query foregroundDirectoryPath, and selection change updates only old/new rows.
        let dirC = folder.appendingPathComponent("ShellRootDir")
        let dirInitial = folder.appendingPathComponent("InitialFgDir")
        let dirMoved = folder.appendingPathComponent("MovedFgDir")
        for dir in [dirC, dirInitial, dirMoved] {
            try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let triggerFile = folder.appendingPathComponent("fg-move-trigger")
        let exitFile = folder.appendingPathComponent("fg-exit-trigger")
        defer { try? "exit".write(to: exitFile, atomically: true, encoding: .utf8) }
        let chdirScript = #"""
            set -m
            /bin/sh -c 'cd "$1"; while [ ! -f "$2" ]; do sleep 0.02; done; cd "$3"; while [ ! -f "$4" ]; do sleep 0.05; done' _ "$1" "$2" "$3" "$4"
            :
            """#
        let filterProject = manager.newProject()
        filterProject.customName = "FilterProject"
        let chdirSession = filterProject.newSession(
            directory: dirC.path,
            commandArguments: [
                "/bin/sh", "-c", chdirScript, "_", dirInitial.path, triggerFile.path, dirMoved.path, exitFile.path,
            ],
            usesConfiguredStartupCommand: false,
            usesConfiguredInitializationCommand: false
        )!
        AgentAutomationMonitor.shared.unregister(chdirSession)
        let resolvedInitial = dirInitial.resolvingSymlinksInPath().path
        let resolvedMoved = dirMoved.resolvingSymlinksInPath().path
        let initialReady = waitUntil(8) {
            chdirSession.foregroundDirectoryPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == resolvedInitial
        }
        expect(
            initialReady,
            "Foreground child never entered initial directory (shellPid=\(String(describing: chdirSession.shellPid)), fgPid=\(String(describing: chdirSession.surface.foregroundPid)), fgDir=\(String(describing: chdirSession.foregroundDirectoryPath)), curDir=\(chdirSession.currentDirectoryPath), expected=\(resolvedInitial))"
        )
        report(codex, .blocked, alias: "BetaRow")
        report(claude, .done, alias: "GammaRow")
        report(chdirSession, .working, alias: "AlphaFilter")
        settle()
        manager.toggleAgentPalette()
        settle()
        guard let perfField = agentField(), let perfEditor = perfField.currentEditor() as? NSTextView else {
            fatalError("Agent palette did not open for caching/selection checks")
        }
        let perfTable = views(perfField.superview!).compactMap { $0 as? NSTableView }.first!
        expect(perfTable.numberOfRows == 3 && perfTable.selectedRow == 0, "Expected 3 agent rows with row 0 selected")
        let initialToolTip = perfTable.view(atColumn: 0, row: 2, makeIfNecessary: false)?.toolTip ?? ""
        expect(
            initialToolTip.contains("InitialFgDir"),
            "Expected initial cached foreground directory in tooltip, got \(initialToolTip)")

        try! "go".write(to: triggerFile, atomically: true, encoding: .utf8)
        let movedReady = waitUntil(8) {
            chdirSession.foregroundDirectoryPath.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == resolvedMoved
        }
        expect(
            movedReady,
            "Foreground child never moved to second directory (fgDir=\(String(describing: chdirSession.foregroundDirectoryPath)), expected=\(resolvedMoved))"
        )
        perfEditor.insertText("AlphaFilter", replacementRange: NSRange(location: 0, length: perfEditor.string.utf16.count))
        settle()
        let filteredToolTip = perfTable.view(atColumn: 0, row: 0, makeIfNecessary: false)?.toolTip ?? ""
        expect(
            perfTable.numberOfRows == 1
                && filteredToolTip.contains("InitialFgDir")
                && !filteredToolTip.contains("MovedFgDir"),
            "Typing filter re-queried foregroundDirectoryPath: \(filteredToolTip)")
        perfEditor.insertText("MovedFgDir", replacementRange: NSRange(location: 0, length: perfEditor.string.utf16.count))
        settle()
        expect(perfTable.numberOfRows == 0, "Typing moved foreground directory matched stale cache")

        // Clear filter with Escape and verify selection change updates only old and new rows.
        perfEditor.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        settle()
        expect(perfTable.numberOfRows == 3 && perfTable.selectedRow == 0, "Clearing filter did not restore 3 rows")
        if perfTable.numberOfRows == 3,
            let row0 = perfTable.view(atColumn: 0, row: 0, makeIfNecessary: false),
            let row1 = perfTable.view(atColumn: 0, row: 1, makeIfNecessary: false),
            let row2 = perfTable.view(atColumn: 0, row: 2, makeIfNecessary: false)
        {
            row0.toolTip = "SENTINEL_0"
            row1.toolTip = "SENTINEL_1"
            row2.toolTip = "SENTINEL_2"
            let sentinelColor = NSColor.systemPurple.cgColor
            row2.wantsLayer = true
            row2.layer?.backgroundColor = sentinelColor
            perfTable.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            settle()
            expect(!row0.isAccessibilitySelected(), "Old selected row remained selected")
            expect(row1.isAccessibilitySelected(), "New selected row did not become selected")
            expect(!row2.isAccessibilitySelected(), "Unrelated row became selected")
            expect(
                row0.toolTip == "SENTINEL_0" && row1.toolTip == "SENTINEL_1" && row2.toolTip == "SENTINEL_2",
                "Selection change reloaded table rows instead of updating selection appearance")
            expect(
                row2.layer?.backgroundColor == sentinelColor,
                "Selection change modified an unrelated row's selection appearance")
        }
        manager.toggleAgentPalette()
        settle()

        // 6. Sibling overlayHeader must stay below AgentPaletteOverlayView and yield
        // visibility and hit testing while Agent Palette, Command Palette, or Tab Switcher is presented.
        let container = window.contentView!.superview!
        guard let headerOverlay = container.subviews.first(where: { $0 is MainHeaderNSView }) else {
            fatalError("Missing sibling overlayHeader in window container")
        }
        func isInside(_ view: NSView?, _ ancestor: NSView) -> Bool {
            var current = view
            while let node = current {
                if node === ancestor { return true }
                current = node.superview
            }
            return false
        }
        expect(!headerOverlay.isHidden, "overlayHeader should be visible while no modal overlay is presented")
        let headerMidPoint = NSPoint(x: headerOverlay.frame.midX, y: headerOverlay.frame.midY)
        expect(
            headerOverlay.frame.width > 0 && headerOverlay.frame.height > 0,
            "overlayHeader must have a non-empty frame")
        expect(
            isInside(container.hitTest(headerMidPoint), headerOverlay),
            "overlayHeader should receive hits when no modal overlay is presented")

        manager.toggleAgentPalette()
        settle()
        guard let paletteOverlay = container.subviews.first(where: { $0 is AgentPaletteOverlayView }) else {
            fatalError("Missing AgentPaletteOverlayView while Agent Palette is presented")
        }
        expect(
            container.subviews.firstIndex(of: headerOverlay)! < container.subviews.firstIndex(of: paletteOverlay)!,
            "overlayHeader rose above AgentPaletteOverlayView")
        expect(headerOverlay.isHidden, "overlayHeader stayed visible while Agent Palette was presented")
        expect(
            !isInside(container.hitTest(headerMidPoint), headerOverlay),
            "overlayHeader intercepted hit testing while Agent Palette was presented")
        NotificationCenter.default.post(name: NSWindow.didResizeNotification, object: window)
        settle()
        expect(
            container.subviews.firstIndex(of: headerOverlay)! < container.subviews.firstIndex(of: paletteOverlay)!,
            "syncWindowOverlay raised overlayHeader above AgentPaletteOverlayView")
        expect(headerOverlay.isHidden, "syncWindowOverlay revealed overlayHeader while Agent Palette was presented")
        manager.toggleAgentPalette()
        settle()
        expect(!headerOverlay.isHidden, "overlayHeader did not reappear after Agent Palette dismissed")

        manager.toggleCommandPalette()
        settle()
        expect(headerOverlay.isHidden, "overlayHeader stayed visible while Command Palette was presented")
        expect(
            headerOverlay.hitTest(NSPoint(x: headerOverlay.bounds.midX, y: headerOverlay.bounds.midY)) == nil,
            "hidden overlayHeader accepted hit testing while Command Palette was presented")
        expect(
            !isInside(container.hitTest(headerMidPoint), headerOverlay),
            "overlayHeader intercepted hit testing while Command Palette was presented")
        manager.dismissCommandPalette()
        settle()
        expect(!headerOverlay.isHidden, "overlayHeader did not reappear after Command Palette dismissed")

        let switcherWindow = PaletteWindow(
            contentRect: NSRect(x: -100000, y: -100000, width: 800, height: 120),
            styleMask: [.titled], backing: .buffered, defer: false)
        let tabSwitcher = TabSwitcherController()
        let standaloneHeader = MainHeaderNSView(
            manager: manager, tabDrag: TabSplitDragCoordinator(), tabSwitcher: tabSwitcher)
        switcherWindow.contentView = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 120))
        standaloneHeader.frame = NSRect(x: 0, y: 82, width: 800, height: MainHeaderNSView.height)
        switcherWindow.contentView!.addSubview(standaloneHeader)
        standaloneHeader.layoutSubtreeIfNeeded()
        settle()
        let switcherOverlay = switcherWindow.contentView!.superview!.subviews.first { $0 is MainHeaderNSView }!
        expect(!switcherOverlay.isHidden, "standalone overlayHeader should start visible")
        if let project = manager.selectedProject {
            if project.tabs.count < 2 {
                project.append(PaneTab(content: .file(FileTab(path: "/tmp/switcher-tab.txt"))))
            }
            let shortcut = AppSettings.shared.resolvedCommandShortcut(for: .tabSwitcherForward)
            let cycleEvent = NSEvent.keyEvent(
                with: .keyDown, location: .zero,
                modifierFlags: shortcut?.modifiers ?? .control,
                timestamp: 0, windowNumber: switcherWindow.windowNumber, context: nil,
                characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48)!
            _ = tabSwitcher.handle(cycleEvent, manager: manager)
            settle()
            expect(tabSwitcher.isPresented, "tab switcher did not open for overlayHeader check")
            expect(switcherOverlay.isHidden, "overlayHeader stayed visible while Tab Switcher was presented")
            tabSwitcher.cancel()
            settle()
            expect(!switcherOverlay.isHidden, "overlayHeader did not reappear after Tab Switcher dismissed")
        }
        switcherWindow.contentView = nil
        switcherWindow.close()

        precondition(regressions.isEmpty, regressions.joined(separator: "\n"))
        print(
            "PASS \(CommandLine.arguments[1]): command priority, handoff, reorder, transfer, focus, stale results, click, Return, file search, zoomed parking, palette focus guards, cached filter, partial row selection, and overlayHeader z-order/visibility"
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
