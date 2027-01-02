import AppKit
import Foundation
@testable import zshell

private enum Failure: Error { case check(String) }

@MainActor
private final class LogTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var isVisible: Bool { true }
}

@MainActor
private final class FindProbe: NSObject {
    var fired = false
    @objc func find(_ sender: Any?) { fired = true }
}

@main
struct WorkspaceLogSearchSurfaceTests {
    @MainActor static func main() {
        do { try run() } catch { fputs("Workspace log test failed: \(error)\n", stderr); exit(1) }
    }

    @MainActor private static func run() throws {
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        QuickTerminalOffscreen.install()
        let backend = CommandLine.arguments[1]
        let fixture = CommandLine.arguments[2]
        AppSettings.shared.terminalBackend = backend == "ghostty" ? .libghostty : .alacritty
        AppSettings.shared.terminalStartupProgram = ""
        AppSettings.shared.preserveTerminalSessions = false
        AppSettings.shared.restoreTerminalHistory = false

        func pump(_ seconds: TimeInterval) {
            let deadline = Date().addingTimeInterval(seconds)
            while Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        }
        func wait(_ message: String, _ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(12)
            while !condition(), Date() < deadline { pump(0.03) }
            guard condition() else { throw Failure.check(message) }
            print("PASS \(backend): \(message)")
        }
        func check(_ condition: Bool, _ message: String) throws {
            guard condition else { throw Failure.check(message) }
            print("PASS \(backend): \(message)")
        }
        // LogTestWindow reports itself key and visible, so check what the
        // window server actually placed instead of QuickTerminalOffscreen.isSafe().
        func offscreen() -> Bool {
            let displays = NSScreen.screens.compactMap { screen -> CGRect? in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber).map { CGDisplayBounds($0.uint32Value) }
            }
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            return !NSApp.isActive
                && windows.filter { ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == getpid() }.allSatisfy { record in
                    guard let bounds = record[kCGWindowBounds as String] as? [String: Any],
                        let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary)
                    else { return false }
                    return frame.isEmpty || !displays.contains { $0.intersects(frame) }
                }
        }
        func session(_ name: String) -> TerminalSession {
            TerminalSession(
                initialDirectory: NSTemporaryDirectory(),
                commandArguments: ["/usr/bin/python3", "-u", fixture, name],
                allowsPersistence: false)
        }
        func capture(_ session: TerminalSession) -> String {
            TerminalHistorySerializer.takeLogCapture(from: session.surface)?.read() ?? ""
        }
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }

        let mainMenu = NSMenu()
        let find = FindProbe()
        for (title, action, key) in [("Zshell", nil, ""), ("Edit", #selector(FindProbe.find(_:)), "f"), ("Terminal", nil, "")]
            as [(String, Selector?, String)]
        {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            if title == "Terminal" { item.identifier = .init(AppMenuController.Menu.terminal.rawValue) }
            item.submenu = NSMenu(title: title)
            if let action {
                let findItem = NSMenuItem(title: "Find…", action: action, keyEquivalent: key)
                findItem.target = find
                item.submenu?.addItem(findItem)
            }
            mainMenu.addItem(item)
        }
        app.mainMenu = mainMenu
        let delegate = ZshellApplicationDelegate()
        delegate.restoreTerminalMenus()
        delegate.restoreTerminalMenus()
        let searchItems = mainMenu.items.compactMap(\.submenu).flatMap(\.items).filter {
            $0.action == NSSelectorFromString("searchTerminalLogs")
        }
        guard searchItems.count == 1, let searchItem = searchItems.first,
            let terminalMenu = AppMenuController.submenu(.terminal, in: mainMenu), searchItem.menu === terminalMenu,
            searchItem.title == String(localized: "Search Terminal Logs"),
            searchItem.keyEquivalent == "f", searchItem.keyEquivalentModifierMask == [.command, .shift]
        else {
            throw Failure.check("Terminal menu does not contain one Search Terminal Logs command with Command-Shift-F")
        }
        print("PASS \(backend): Terminal menu contains Search Terminal Logs with Command-Shift-F")

        let manager = TerminalManager()
        manager.projects.forEach { $0.terminateAll() }
        let project = Project(fallbackName: "Fixture Project", manager: manager, createInitialSession: false)
        let a = session("A"), b = session("B"), c = session("C")
        a.title = "Pane A"; b.title = "Pane B"; c.title = "Pane C"
        let paneA = Pane(content: .session(a)), paneB = Pane(content: .session(b))
        let split = PaneSplit(axis: .horizontal, fraction: 0.5, first: .pane(paneA), second: .pane(paneB))
        let tab1 = PaneTab(layout: .split(split), focusedPaneID: paneA.id)
        tab1.customName = "Split tab"
        let tab2 = PaneTab(content: .session(c))
        tab2.customName = "Other tab"
        project.tabs = [tab1, tab2]
        project.selectedTabID = tab1.id
        manager.projects = [project]
        manager.selectedProjectID = project.id

        let window = LogTestWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 480),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("main-log-fixture")
        QuickTerminalOffscreen.prepare(window)
        let content = NSView(frame: window.contentRect(forFrameRect: window.frame))
        window.contentView = content
        for (index, session) in [a, b, c].enumerated() {
            session.surface.frame = NSRect(x: CGFloat(index) * 300, y: 0, width: 300, height: 440)
            content.addSubview(session.surface)
            session.surface.setSurfaceVisible(true)
        }
        manager.attach(to: window)
        defer {
            WorkspaceLogSearchController.shared.close()
            [a, b, c].forEach { $0.terminate() }
            manager.windowClosed()
            window.contentView = nil
            window.close()
        }
        try wait("three real PTYs have produced output") {
            [a, b, c].allSatisfy { $0.surface.readVisibleText(maxLines: 100, maxColumns: 500)?.contains("NEW-") == true }
        }
        for (name, session) in [("A", a), ("B", b), ("C", c)] {
            let text = capture(session)
            guard text.contains("OLD-\(name)-needle"), text.contains("NEW-\(name)-needle") else {
                throw Failure.check("full scrollback missing for \(name)")
            }
            let result = WorkspaceLogSearchIndex.search(text: text, query: "needle", limit: 20)
            guard result.total == 3 else { throw Failure.check("unexpected match count \(result.total) for \(name)") }
        }
        print("PASS \(backend): searches complete scrollback in three panes")

        AppSettings.shared.setCommandEnabled(false, for: .find)
        manager.performFindAction(.show)
        try check(!a.find.isPresented, "disabled Find does not present the terminal search bar")
        AppSettings.shared.setCommandEnabled(true, for: .find)
        manager.performFindAction(.show)
        try check(a.find.isPresented, "reenabled Find presents the terminal search bar")
        AppSettings.shared.setCommandEnabled(false, for: .find)
        manager.performFindAction(.hide)
        try check(!a.find.isPresented, "closing Find stays available while the command is disabled")
        AppSettings.shared.setCommandEnabled(true, for: .find)

        a.surface.selectAll(nil)
        try wait("terminal selection exists before scanning") { a.surface.hasSelection }
        let controller = WorkspaceLogSearchController.shared
        func logShortcut(keyCode: CGKeyCode = 3) throws -> NSEvent {
            guard let cgEvent = CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true) else {
                throw Failure.check("could not create log shortcut event")
            }
            cgEvent.flags = [.maskCommand, .maskShift]
            guard let event = NSEvent(cgEvent: cgEvent) else {
                throw Failure.check("could not bridge log shortcut event")
            }
            return event
        }
        guard try mainMenu.performKeyEquivalent(with: logShortcut()), !find.fired else {
            throw Failure.check("Command-Shift-F did not run Search Terminal Logs")
        }
        withExtendedLifetime(delegate) {}
        guard let panel = app.windows.first(where: { $0.identifier?.rawValue == "workspace-log-search-panel" }), panel.isVisible,
            let content = panel.contentView,
            let field = descendants(content).compactMap({ $0 as? NSSearchField }).first,
            let table = descendants(content).compactMap({ $0 as? NSTableView }).first
        else {
            throw Failure.check("search panel was not installed")
        }
        field.stringValue = "NEEDLE"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try wait("panel lists all matching panes") { table.numberOfRows == 9 }
        guard a.surface.hasSelection else { throw Failure.check("scanning changed the terminal selection") }
        try check(offscreen(), "search panel and fixture window stay offscreen")
        try check(AppSettings.shared.setCommandShortcut(nil, for: .searchTerminalLogs) == nil, "log shortcut can be unbound")
        delegate.restoreTerminalMenus()
        let oldShortcut = try logShortcut()
        try check(
            searchItem.keyEquivalent.isEmpty && !mainMenu.performKeyEquivalent(with: oldShortcut), "unbinding removes the old log shortcut")
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        _ = controller.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        AppSettings.shared.setCommandEnabled(false, for: .searchTerminalLogs)
        delegate.restoreTerminalMenus()
        controller.show(for: manager)
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        pump(0.5)
        try check(!panel.isVisible && table.numberOfRows == 0, "disabling closes log search and cancels pending navigation")
        try check([a, b, c].allSatisfy { !$0.find.isPresented }, "disabled navigation does not start terminal Find")
        try check(!delegate.validateMenuItem(searchItem) && searchItem.keyEquivalent.isEmpty, "disabled log menu has no binding")
        try check(project.tabs.count == 2 && project.sessions.count == 3, "disabling search preserves tabs and sessions")
        _ = controller.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        AppSettings.shared.setCommandEnabled(true, for: .searchTerminalLogs)
        let remapped = CommandShortcut(character: "j", modifiers: [.command, .shift])
        try check(AppSettings.shared.setCommandShortcut(remapped, for: .searchTerminalLogs) == nil, "log shortcut can be remapped")
        delegate.restoreTerminalMenus()
        let remappedEvent = try logShortcut(keyCode: 38)
        try check(mainMenu.performKeyEquivalent(with: remappedEvent) && panel.isVisible, "remapped shortcut opens log search")
        field.stringValue = "NEEDLE"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        AppSettings.shared.setCommandEnabled(false, for: .searchTerminalLogs)
        AppSettings.shared.setCommandEnabled(true, for: .searchTerminalLogs)
        pump(0.4)
        try check(!panel.isVisible && table.numberOfRows == 0, "rapid disable and enable does not revive a queued search")
        AppSettings.shared.restoreDefaultCommandShortcut(for: .searchTerminalLogs)
        delegate.restoreTerminalMenus()
        controller.show(for: manager)
        field.stringValue = "NEEDLE"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try wait("reenabling runs a fresh log search") { table.numberOfRows == 9 }
        field.stringValue = "filler"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try check(table.numberOfRows == 0, "editing the query leaves no old result clickable")
        pump(0.3)
        field.stringValue = "NEEDLE"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try wait("new query replaces the previous scan") { table.numberOfRows == 9 }
        a.surface.sendText("input-check\n")
        try wait("terminal still receives input while search is open") { capture(a).contains("INPUT-A-input-check") }
        try wait("search results refresh after terminal output") { table.numberOfRows == 9 }

        var target: Int?
        for row in 0 ..< table.numberOfRows {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { continue }
            if descendants(cell).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue.contains("OLD-B-needle") }) {
                target = row
                break
            }
        }
        guard let target else { throw Failure.check("old match in pane B missing") }
        table.selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false)
        a.surface.sendText("refresh-check\n")
        let rescanDeadline = Date().addingTimeInterval(6)
        while table.numberOfRows == 9, Date() < rescanDeadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        guard table.numberOfRows < 9 else { throw Failure.check("results did not rescan after terminal output") }
        try wait("rescanned results keep the selected match") {
            table.numberOfRows == 9 && table.selectedRow >= 0
                && table.view(atColumn: 0, row: table.selectedRow, makeIfNecessary: true).map {
                    descendants($0).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("OLD-B-needle") }
                } == true
        }
        _ = controller.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        try wait("clicking old result focuses its pane and scrollback") {
            tab1.focusedPaneID == paneB.id && b.surface.readVisibleText(maxLines: 100, maxColumns: 500)?.contains("OLD-B-needle") == true
        }
        controller.show(for: manager)
        field.stringValue = "e\u{301}"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try wait("combining-character results are listed") { table.numberOfRows == 3 }
        a.surface.setFrameSize(NSSize(width: 350, height: 440))
        var unicodeTarget: Int?
        for row in 0 ..< table.numberOfRows {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { continue }
            if descendants(cell).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue.contains("OLD-A-needle") }) {
                unicodeTarget = row
                break
            }
        }
        guard let unicodeTarget else { throw Failure.check("combining-character result missing") }
        table.selectRowIndexes(IndexSet(integer: unicodeTarget), byExtendingSelection: false)
        _ = controller.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        try wait("combining-character result reveals its old terminal row") {
            tab1.focusedPaneID == paneA.id && a.surface.readVisibleText(maxLines: 100, maxColumns: 500)?.contains("OLD-A-needle") == true
        }
        controller.show(for: manager)
        field.stringValue = "7TAB-"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        pump(0.6)
        try wait("a tab is not indexed as adjacent text") { table.numberOfRows == 0 }
        field.stringValue = "7 TAB-"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try wait("a tab is indexed as the blank it draws") { table.numberOfRows == 3 }
        var tabTarget: Int?
        for row in 0 ..< table.numberOfRows {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { continue }
            if descendants(cell).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue.contains("TAB-B") }) {
                tabTarget = row
                break
            }
        }
        guard let tabTarget else { throw Failure.check("tab result in pane B missing") }
        table.selectRowIndexes(IndexSet(integer: tabTarget), byExtendingSelection: false)
        _ = controller.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        try wait("tab result reveals its terminal row") { tab1.focusedPaneID == paneB.id && !panel.isVisible }
        controller.show(for: manager)
        field.stringValue = "NEEDLE"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try wait("all panes are searchable after reopening") { table.numberOfRows == 9 }
        // Pane A appends an unrelated line every 100 ms, so its buffer never
        // matches the indexed capture again; the unchanged match must still open.
        let busy = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { _ in
            _ = MainActor.assumeIsolated { a.surface.sendText("busy\n") }
        }
        try wait("busy pane is producing output") { capture(a).contains("INPUT-A-busy") }
        var busyTarget: Int?
        for row in 0 ..< table.numberOfRows {
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { continue }
            if descendants(cell).compactMap({ $0 as? NSTextField }).contains(where: { $0.stringValue.contains("OLD-A-needle") }) {
                busyTarget = row
                break
            }
        }
        guard let busyTarget else { throw Failure.check("old match in busy pane A missing") }
        table.selectRowIndexes(IndexSet(integer: busyTarget), byExtendingSelection: false)
        _ = controller.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        try wait("unchanged match in a busy pane opens") { tab1.focusedPaneID == paneA.id && !panel.isVisible }
        busy.invalidate()
        try check(offscreen(), "revealed terminal window stays offscreen")
        controller.show(for: manager)
        field.stringValue = "NEEDLE"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: field))
        try wait("results return after the busy pane settles") { table.numberOfRows == 9 }
        project.tabs.removeAll { $0.id == tab2.id }
        c.terminate()
        try wait("closing a tab removes its matches") { table.numberOfRows == 6 }
        controller.close()

        // Verify initial Find auto-reveals index 0 on Alacritty, and repeated
        // Cmd-E after dismiss() auto-reveals a match on both backends.
        a.find.dismiss()
        a.find.query = "needle"
        a.find.present()
        do {
            try wait("initial find reports total and reveals a match") {
                (a.find.total ?? 0) >= 3 && a.find.selected != nil
            }
        } catch {
            throw Failure.check(
                "initial find timed out: presented=\(a.find.isPresented) query=\(a.find.query) total=\(String(describing: a.find.total)) selected=\(String(describing: a.find.selected)) hasSelection=\(a.surface.hasSelection)"
            )
        }
        if backend == "alacritty" {
            try check(a.find.selected == 0, "initial find auto-reveals index 0 (not 1)")
        }
        a.find.dismiss()
        try check(!a.find.isPresented && a.find.selected == nil, "dismiss clears find state")

        // Double-click the standalone "needle" word in "NEW-A-needle needle"
        // (or scroll to bottom first so it sits inside the viewport).
        a.surface.scroll(toFraction: 1)
        try wait("viewport shows NEW-A-needle needle") {
            a.surface.readVisibleSnapshot()?.rows.contains(where: { $0.text.contains("NEW-A-needle needle") }) == true
        }
        guard let snapshot = a.surface.readVisibleSnapshot(),
            let rowIndex = snapshot.rows.firstIndex(where: { $0.text.contains("NEW-A-needle needle") }),
            case let needleRange = (snapshot.rows[rowIndex].text as NSString).range(of: " needle"),
            needleRange.location != NSNotFound,
            let wordColumns = snapshot.rows[rowIndex].columns(
                for: NSRange(location: needleRange.location + 1, length: needleRange.length - 1))
        else {
            throw Failure.check("could not locate selectable needle word in viewport")
        }
        let wordRect = snapshot.rect(row: rowIndex, columns: wordColumns)
        let localPoint = NSPoint(
            x: wordRect.midX,
            y: a.surface.isFlipped ? wordRect.midY : a.surface.bounds.height - wordRect.midY)
        let windowPoint = a.surface.convert(localPoint, to: nil)
        for clickCount in 1 ... 2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard
                    let event = NSEvent.mouseEvent(
                        with: type, location: windowPoint, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil,
                        eventNumber: clickCount, clickCount: clickCount, pressure: type == .leftMouseDown ? 1 : 0)
                else { throw Failure.check("could not create mouse event") }
                if type == .leftMouseDown { a.surface.mouseDown(with: event) } else { a.surface.mouseUp(with: event) }
            }
        }
        try wait("double-click selects needle before Cmd-E") { a.surface.hasSelection }
        a.find.perform(.useSelection)
        do {
            try wait("Cmd-E after dismiss auto-reveals a match") {
                a.find.isPresented && (a.find.total ?? 0) >= 3 && a.find.selected != nil
            }
        } catch {
            throw Failure.check(
                "Cmd-E timed out: presented=\(a.find.isPresented) query=\(a.find.query) total=\(String(describing: a.find.total)) selected=\(String(describing: a.find.selected)) hasSelection=\(a.surface.hasSelection)"
            )
        }
        if backend == "alacritty" {
            try check(a.find.selected == 0, "Cmd-E after dismiss reveals index 0 on Alacritty")
        }
        a.find.dismiss()
        print("Workspace log surface \(backend) passed")
    }
}
