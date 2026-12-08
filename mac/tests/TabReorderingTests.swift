import AppKit
import SwiftUI
@testable import zshell

@MainActor
private final class TabReorderingApplication: NSApplication {
    weak var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? { TabReorderingTests.gui ? super.keyWindow : fixtureWindow }
    override func sendEvent(_ event: NSEvent) {
        if !TabReorderingTests.gui, [.keyDown, .keyUp, .flagsChanged].contains(event.type) { return }
        super.sendEvent(event)
    }
}

@MainActor
private final class TabReorderingWindow: NSWindow {
    override var isKeyWindow: Bool { TabReorderingTests.gui ? super.isKeyWindow : NSApp.keyWindow === self }
}

@main
@MainActor
struct TabReorderingTests {
    static var checks = 0
    static let gui = ProcessInfo.processInfo.environment["ZSHELL_TAB_REORDER_GUI"] == "1"

    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        try! String(getpid()).write(
            to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("probe.pid"),
            atomically: true, encoding: .utf8)
        if !gui { QuickTerminalOffscreen.install() }
        let app = TabReorderingApplication.shared as! TabReorderingApplication
        let policy: NSApplication.ActivationPolicy = gui ? .regular : .prohibited
        guard app.setActivationPolicy(policy) else {
            fatalError("Could not set activation policy to \(policy.rawValue); effective=\(app.activationPolicy().rawValue)")
        }
        app.finishLaunching()
        print("Activation policy: requested=\(policy.rawValue), effective=\(app.activationPolicy().rawValue), pid=\(getpid())")
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                run(app)
                exit(0)
            }
        }
        app.run()
    }

    private static func run(_ app: TabReorderingApplication) {
        setbuf(stdout, nil)
        let previousApplication = NSWorkspace.shared.frontmostApplication
        check(
            FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
                == URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.path,
            "preferences and session state are isolated")
        let settings = AppSettings.shared
        settings.language = .english
        AppLocalization.apply(.english)
        settings.preserveTerminalSessions = false
        settings.restoreTerminalHistory = false
        settings.resumeAgentConversations = false
        settings.terminalStartupProgram = "/bin/cat"
        settings.terminalBackend = TerminalBackend(rawValue: CommandLine.arguments[1])!
        settings.sortTabsByUsage = false
        settings.focusFollowsMouse = false
        settings.quickTerminalEnabled = false
        AppMenuController.shared.install()
        let manager = TerminalManager()
        let project = manager.selectedProject!
        let window = makeWindow(manager)
        app.fixtureWindow = window
        if gui {
            print("GUI activation ready: pid=\(getpid()), window=\(window.windowNumber)")
            app.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            let deadline = Date().addingTimeInterval(30)
            while (NSApp.keyWindow !== window || !window.isKeyWindow || !NSApp.isActive), Date() < deadline { settle() }
            check(
                NSApp.keyWindow === window && window.isKeyWindow && NSApp.isActive,
                "native AppKit key window and active application: key=\(NSApp.keyWindow === window), window=\(window.isKeyWindow), active=\(NSApp.isActive)"
            )
        }
        defer {
            TerminalManager.prepareForApplicationQuit(endAll: true)
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown", timeout: 0.5)
            app.fixtureWindow = nil
            NSApp.windows.forEach { $0.orderOut(nil) }
            if gui { previousApplication?.activate(options: []) }
        }
        let menu = AppMenuController.submenu(.tabs, in: NSApp.mainMenu!)!
        let left = menu.items.first { $0.title == "Move Tab Left" }!
        let right = menu.items.first { $0.title == "Move Tab Right" }!
        check(left.keyEquivalent.isEmpty && right.keyEquivalent.isEmpty, "reordering leaves existing shortcuts intact")
        check(!available(left) && !available(right), "single tab disables both directions")
        if gui {
            project.newSession()
            let selected = project.selectedTab!
            window.contentView = NSHostingView(
                rootView: ContentView(manager: manager).environment(\.locale, AppLocalization.current.locale))
            settle()
            let surface = selected.sessions.first!.surface
            check(window.makeFirstResponder(surface), "real terminal surface accepts native focus")
            invoke(left)
            settle()
            check(
                project.tabs.first === selected && window.firstResponder === surface,
                "native menu left move keeps the actual surface focused")
            invoke(right)
            settle()
            check(
                project.tabs.last === selected && window.firstResponder === surface,
                "native menu right move keeps the actual surface focused")
            verifyPalette(manager, project: project, window: window)
            check(
                NSApp.keyWindow === window && window.isKeyWindow && NSApp.isActive,
                "native key window remains active after palette dismissal")
            print(
                "PASS \(CommandLine.arguments[1]): \(checks) GUI checks with native keyWindow/isActive, menu, Cmd+P search and Return, terminal responder"
            )
            return
        }
        let first = project.selectedTab!
        project.newSession()
        let second = project.selectedTab!
        project.newSession()
        let third = project.selectedTab!
        project.selectedTabID = second.id
        let visits = second.selectionCount
        check(available(left) && available(right), "middle tab enables both directions")
        invoke(left)
        order(project, [second, first, third], "menu moves selected tab one place left")
        check(project.selectedTab === second && second.selectionCount == visits, "moving preserves selection and usage count")
        check(!available(left) && available(right), "first tab disables left without wrapping")
        invoke(left)
        order(project, [second, first, third], "disabled menu dispatch is a no-op")
        invoke(right)
        order(project, [first, second, third], "first right move stops at the middle tab")
        invoke(right)
        order(project, [first, third, second], "right moves to the section boundary")
        check(!available(right), "last tab disables right without wrapping")
        project.moveSelectedTab(by: 0)
        project.moveSelectedTab(by: 2)
        order(project, [first, third, second], "invalid offsets do not mutate order")

        project.setPinned(true, for: first)
        project.setPinned(true, for: third)
        project.selectedTabID = third.id
        check(available(left) && !available(right), "pinned tabs stop at the unpinned boundary")
        invoke(left)
        order(project, [third, first, second], "pinned tabs can reorder within the fixed section")
        check(first.isPinned && third.isPinned && !second.isPinned, "reordering preserves pin state")
        project.selectedTabID = second.id
        check(!available(left) && !available(right), "single unpinned tab cannot cross pinned boundary")

        let group = project.createTabGroup(containing: second)
        project.newSession(inTabGroup: group.id)
        let grouped = project.selectedTab!
        project.newSession(inTabGroup: group.id)
        let lastGrouped = project.selectedTab!
        project.selectedTabID = grouped.id
        invoke(left)
        order(project, [third, first, grouped, second, lastGrouped], "group members reorder internally")
        check(!available(left) && available(right), "group boundary remains separate from pinned tabs")
        project.newSession()
        let otherGrouped = project.selectedTab!
        let otherGroup = project.createTabGroup(containing: otherGrouped)
        project.selectedTabID = lastGrouped.id
        check(!available(right), "expanded neighboring group cannot absorb the selected tab")
        project.setTabGroupCollapsed(true, id: otherGroup.id)
        check(!available(right), "collapsed neighboring group cannot absorb the selected tab")
        invoke(right)
        check(
            lastGrouped.tabGroupID == group.id && project.tabGroup(id: otherGroup.id)?.isCollapsed == true,
            "disabled movement never expands a neighboring group")
        project.setTabGroupCollapsed(true, id: group.id)
        let collapsedOrder = project.tabs.map(\.id)
        check(!available(left) && !available(right), "selected tab hidden by its collapsed group cannot move")
        invoke(left)
        check(
            project.tabs.map(\.id) == collapsedOrder && project.tabGroup(id: group.id)?.isCollapsed == true,
            "hidden selection stays hidden without modifying manual order")
        project.setTabGroupCollapsed(false, id: group.id)
        project.moveTab(first.id, toGroup: nil)
        project.setPinned(false, for: first)
        project.setPinned(false, for: third)
        project.selectedTabID = first.id
        check(available(left) && !available(right), "ungrouped tabs stop before the first group")
        invoke(left)
        check(first.tabGroupID == nil && third.tabGroupID == nil, "ungrouped reordering preserves membership")

        let manual = project.tabs.map(\.id)
        settings.sortTabsByUsage = true
        check(!available(left) && !available(right), "usage sorting disables native reorder actions")
        check(PaletteCommand.tabReorderingCommands(for: manager).isEmpty, "usage sorting omits palette reorder actions")
        invoke(right)
        project.moveSelectedTab(by: 1)
        check(project.tabs.map(\.id) == manual, "usage sorting never changes the hidden manual sequence")
        settings.sortTabsByUsage = false
        project.selectedTabID = first.id
        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            AppMenuController.shared.refresh()
            check(
                left.title == String(localized: "Move Tab Left") && right.title == String(localized: "Move Tab Right"),
                "native titles refresh in \(language)")
            check(
                language == .english || (left.title != "Move Tab Left" && right.title != "Move Tab Right"),
                "both titles have translations in \(language)")
            let commands = PaletteCommand.tabReorderingCommands(for: manager)
            check(
                commands.allSatisfy { $0.title == ($0.id == "move-tab-left" ? left.title : right.title) } && !commands.isEmpty,
                "palette and menu share localization in \(language): \(commands.map { $0.id + ": " + $0.title })")
        }
        AppLocalization.apply(.english)
        AppMenuController.shared.refresh()

        verifyRecoveredDraft(manager)
        manager.selectedProjectID = project.id
        verifyLiveContents(manager, project: project, window: window, menu: menu)
        verifyPalette(manager, project: project, window: window)
        verifyGating(manager, project: project, window: window, app: app, left: left, right: right)
        check(NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid(), "fixture never takes desktop focus")
        print("PASS \(CommandLine.arguments[1]): \(checks) tab reorder model, native menu, palette, lifecycle and localization checks")
    }

    private static func verifyLiveContents(_ manager: TerminalManager, project: Project, window: NSWindow, menu: NSMenu) {
        project.newSession()
        let tab = project.selectedTab!
        project.moveTab(tab.id, toGroup: nil)
        let terminal = tab.sessions.first!
        project.openFileToSide(CommandLine.arguments[2] + "/fixture.txt")
        let browser = project.newBrowserPane(initialURL: "about:blank", initialFocus: .none)!
        if case .split(var split) = tab.layout {
            split.fraction = 0.31
            tab.layout = .split(split)
        }
        let bounds = CGRect(x: 0, y: 0, width: 1100, height: 600)
        let frames = tab.layout.geometry(in: bounds, gap: 5).panes.map(\.frame)
        let panes = tab.allPanes
        let focus = tab.focusedPaneID
        guard case .file(let file) = tab.allContents.first(where: \.isFile)! else { fatalError("Missing file pane") }
        let surfaces = tab.sessions.map { ObjectIdentifier($0.surface) }
        let visits = tab.selectionCount
        let orderedBefore = project.tabs.map(\.id)
        check(available(menu.items.first { $0.title == "Move Tab Left" }!), "mixed-content tab has a left neighbor")
        manager.moveSelectedTab(by: -1)
        check(project.tabs.map(\.id) != orderedBefore && project.selectedTab === tab, "mixed-content tab moves without reselection")
        check(
            tab.allPanes.map(\.id) == panes.map(\.id) && tab.allContents.map(\.id) == panes.map { $0.content.id },
            "split pane and content identities are retained")
        check(tab.layout.geometry(in: bounds, gap: 5).panes.map(\.frame) == frames, "non-default split geometry survives reordering")
        check(
            tab.sessions.first === terminal && tab.browsers.first === browser
                && tab.allContents.contains {
                    if case .file(let candidate) = $0 { return candidate === file }
                    return false
                },
            "terminal, browser and file objects are retained")
        check(
            tab.focusedPaneID == focus && tab.selectionCount == visits
                && tab.sessions.map { ObjectIdentifier($0.surface) } == surfaces,
            "focus, usage and renderer instances survive reordering")
        let directory = CommandLine.arguments[2]
        project.openDiff(repoRoot: directory, path: "fixture.txt", staged: false, untracked: true, origPath: nil)
        let diffTab = project.selectedTab!
        let diff = diffTab.diffs.first!
        var expected = project.tabs
        let position = expected.firstIndex { $0 === diffTab }!
        check(position > 0, "diff tab has a left neighbor")
        expected.swapAt(position, position - 1)
        manager.moveSelectedTab(by: -1)
        order(project, expected, "diff tab swaps with its left neighbor")
        check(project.selectedTab === diffTab && diffTab.diffs.first === diff, "diff tab reorders without recreating its content")
        project.selectedTabID = tab.id
        let strip = SessionTabsNSView(frame: NSRect(x: 0, y: 0, width: 1000, height: 32))
        strip.configure(manager: manager, project: project, tabDrag: TabSplitDragCoordinator())
        window.contentView!.addSubview(strip)
        strip.layoutSubtreeIfNeeded()
        let rows = views(strip).compactMap { $0 as? WorkspaceItemView }
        manager.moveSelectedTab(by: 1)
        strip.configure(manager: manager, project: project, tabDrag: TabSplitDragCoordinator())
        strip.layoutSubtreeIfNeeded()
        let after = views(strip).compactMap { $0 as? WorkspaceItemView }
        check(
            Set(rows.map(ObjectIdentifier.init)) == Set(after.map(ObjectIdentifier.init)),
            "native strip reuses existing tab rows after reordering")
        AppMenuController.shared.refresh()
        check(
            menu.items.filter { $0.keyEquivalentModifierMask == .control && Int($0.keyEquivalent) != nil }.map(\.title)
                == project.tabsInStripOrder.prefix(9).enumerated().map { $0.element.displayTitle ?? "Tab \($0.offset + 1)" },
            "numbered native menus follow the new strip order")
        strip.removeFromSuperview()
    }

    private static func verifyRecoveredDraft(_ manager: TerminalManager) {
        let project = manager.newProject()
        project.customDirectory = CommandLine.arguments[2]
        let first = project.selectedTab!
        project.newSession()
        let grouped = project.selectedTab!
        project.createTabGroup(containing: grouped)
        let path = CommandLine.arguments[2] + "/recovered.txt"
        try! "Draft baseline\n".write(toFile: path, atomically: true, encoding: .utf8)
        let file = FileTab(path: path)
        let deadline = Date().addingTimeInterval(4)
        while file.saveBaseline == nil, Date() < deadline { settle() }
        let record = EditorDraftRecord(id: UUID(), source: .file(path: path), text: "Recovered text\n", baseline: file.saveBaseline!)
        check(manager.restoreEditorDraft(record), "production draft recovery appends a recovered file tab")
        let recovered = project.selectedTab!
        order(project, [first, grouped, recovered], "draft recovery exposes raw interleaved sections")
        check(project.canMoveSelectedTab(by: -1), "displayed ungrouped neighbor remains eligible across raw group interleaving")
        manager.moveSelectedTab(by: -1)
        order(project, [recovered, first, grouped], "recovered tab moves left and normalizes section order")
        manager.moveSelectedTab(by: 1)
        order(project, [first, recovered, grouped], "recovered tab moves right within its displayed section")
    }

    private static func verifyPalette(_ manager: TerminalManager, project: Project, window: NSWindow) {
        project.newSession()
        let selected = project.selectedTab!
        project.moveTab(selected.id, toGroup: nil)
        let surface = selected.sessions.first!.surface
        window.contentView = NSHostingView(rootView: ContentView(manager: manager).environment(\.locale, AppLocalization.current.locale))
        settle()
        check(window.makeFirstResponder(surface), "terminal accepts focus before command palette")
        let previous = project.tabs.map(\.id)
        let command = NSApp.mainMenu!.items.flatMap { $0.submenu?.items ?? [] }.first { $0.title == AppCommand.commandPalette.title }!
        check(command.keyEquivalent == "p" && command.keyEquivalentModifierMask == .command, "Cmd+P opens the command palette")
        invoke(command)
        settle()
        guard
            let search = views(window.contentView!).compactMap({ $0 as? NSTextField }).first(where: {
                $0.isEditable && $0.placeholderString == String(localized: "Search commands, files, and sessions…")
            })
        else {
            fatalError(
                "FAIL: production palette search field did not mount: \(views(window.contentView!).map { String(describing: type(of: $0)) })"
            )
        }
        check(manager.isCommandPaletteVisible && window.makeFirstResponder(search), "production command palette opens with search focus")
        let editor = search.currentEditor() as! NSTextView
        editor.insertText("Move Tab Left", replacementRange: NSRange(location: 0, length: editor.string.utf16.count))
        settle()
        check(search.stringValue == "Move Tab Left", "search text reaches production palette filter")
        if gui {
            if ProcessInfo.processInfo.environment["ZSHELL_TAB_REORDER_CUA"] == "1" {
                print("GUI Return ready: pid=\(getpid()), window=\(window.windowNumber)")
                let deadline = Date().addingTimeInterval(30)
                while manager.isCommandPaletteVisible, Date() < deadline { settle() }
            } else {
                let enter = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                    isARepeat: false, keyCode: 36)!
                NSApp.sendEvent(enter)
            }
            settle()
        } else {
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        }
        settle()
        check(
            !manager.isCommandPaletteVisible,
            gui
                ? "Return invokes the production onSubmit and dismisses palette"
                : "production palette submits Move Tab Left from CommandPaletteView.commands")
        check(
            project.tabs.map(\.id) != previous && project.selectedTab === selected,
            "palette action moves the selected tab after dismissal")
        let deadline = Date().addingTimeInterval(4)
        while (window.firstResponder !== surface || surface.window !== window), Date() < deadline { settle() }
        check(
            window.firstResponder === surface && surface.window === window,
            "palette restoration retains the moved tab's terminal responder")
        let commands = PaletteCommand.tabReorderingCommands(for: manager)
        let retained = commands.first!
        AppSettings.shared.sortTabsByUsage = true
        let manual = project.tabs.map(\.id)
        retained.action()
        check(project.tabs.map(\.id) == manual, "retained palette command revalidates usage sorting before dispatch")
        AppSettings.shared.sortTabsByUsage = false
    }

    private static func verifyGating(
        _ manager: TerminalManager, project: Project, window: NSWindow, app: TabReorderingApplication,
        left: NSMenuItem, right: NSMenuItem
    ) {
        let selected = project.selectedTab!
        let original = project.tabs.map(\.id)
        func disabled(_ message: String) {
            check(!available(left) && !available(right), message)
            check(PaletteCommand.tabReorderingCommands(for: manager).isEmpty, "unavailable context omits palette actions")
            invoke(left)
            manager.moveSelectedTab(by: -1)
            check(project.tabs.map(\.id) == original && project.selectedTab === selected, "blocked dispatch preserves background project")
        }
        let otherProject = manager.newProject()
        disabled("another project's single tab cannot reorder the original project")
        manager.selectedProjectID = nil
        disabled("no selected project disables both menu directions")
        manager.selectedProjectID = project.id
        let otherManager = TerminalManager()
        let otherWindow = makeWindow(otherManager)
        app.fixtureWindow = otherWindow
        disabled("another workspace window cannot reorder a background project")
        let unrelated = TabReorderingWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        unrelated.isReleasedWhenClosed = false
        unrelated.orderFront(nil)
        app.fixtureWindow = unrelated
        disabled("unmanaged key window never falls back to a background workspace")
        app.fixtureWindow = nil
        disabled("no key window disables reordering")
        app.fixtureWindow = window
        window.orderOut(nil)
        disabled("hidden workspace disables reordering")
        window.orderFront(nil)
        let surface = selected.sessions.first!.surface
        check(window.makeFirstResponder(surface), "terminal accepts focus for command blocking")
        let blocking = surface.commandRouting.contextMenuItem()
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        disabled("terminal command blocking disables reordering")
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet)
        settle()
        disabled("attached sheet disables both directions")
        window.endSheet(sheet)
        sheet.orderOut(nil)
        settle()
        let modal = NSApp.beginModalSession(for: unrelated)
        check(NSApp.modalWindow != nil, "actual AppKit modal session is active")
        disabled("modal session disables both directions")
        NSApp.endModalSession(modal)
        check(available(left) || available(right), "closing sheet and modal restores command availability")
        check(otherProject.tabs.count == 1, "other project remains untouched")
        let tabs = project.tabs
        project.tabs = []
        check(!available(left) && !available(right), "empty project disables both directions")
        project.tabs = tabs
    }

    private static func makeWindow(_ manager: TerminalManager) -> TabReorderingWindow {
        let window = TabReorderingWindow(
            contentRect: NSRect(x: -100000, y: -100000, width: 1200, height: 650),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        if gui { window.setFrameOrigin(NSPoint(x: 100, y: 100)) }
        manager.attach(to: window)
        window.orderFront(nil)
        return window
    }

    private static func views(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(views) }

    private static func order(_ project: Project, _ expected: [PaneTab], _ message: String) {
        check(project.tabs.map(\.id) == expected.map(\.id) && project.tabsInStripOrder.map(\.id) == expected.map(\.id), message)
    }

    private static func available(_ item: NSMenuItem) -> Bool {
        (item.target as! NSMenuItemValidation).validateMenuItem(item)
    }

    private static func invoke(_ item: NSMenuItem) {
        let dispatched = NSApp.sendAction(item.action!, to: item.target, from: item)
        if !dispatched, NSApp.modalWindow != nil {
            (item.target as! NSObject).perform(item.action!, with: item)
        } else {
            check(dispatched, "AppKit dispatches the native menu action")
        }
    }

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        guard condition else { fatalError("FAIL \(checks): \(message)") }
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
