import AppKit
import ObjectiveC.runtime
import SwiftUI
@testable import zshell

@MainActor
private final class SwapPaneApplication: NSApplication {
    weak var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? { SwapPaneTests.gui ? super.keyWindow : fixtureWindow }
    override var isActive: Bool { SwapPaneTests.gui ? super.isActive : true }
    override func sendEvent(_ event: NSEvent) {
        if [.keyDown, .keyUp, .flagsChanged].contains(event.type) { return }
        super.sendEvent(event)
    }
}

extension NSWindow {
    @objc(swapPane_isKeyWindow) fileprivate func swapPane_isKeyWindow() -> Bool {
        NSApp.keyWindow === self
    }
}

@main
@MainActor
struct SwapPaneTests {
    static var checks = 0
    static let gui = ProcessInfo.processInfo.environment["ZSHELL_SWAP_PANE_GUI"] == "1"
    static let directions: [PaneDirection] = [.left, .right, .up, .down]

    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        try! String(getpid()).write(
            to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("probe.pid"),
            atomically: true, encoding: .utf8)
        let app = SwapPaneApplication.shared as! SwapPaneApplication
        app.setActivationPolicy(gui ? .regular : .prohibited)
        app.finishLaunching()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                run()
                exit(0)
            }
        }
        app.run()
    }

    static func run() {
        setbuf(stdout, nil)
        if !gui {
            QuickTerminalOffscreen.install()
            method_exchangeImplementations(
                class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.isKeyWindow))!,
                class_getInstanceMethod(NSWindow.self, #selector(NSWindow.swapPane_isKeyWindow))!)
        }
        let app = NSApp as! SwapPaneApplication
        let settings = AppSettings.shared
        AppLocalization.apply(.english)
        settings.language = .english
        settings.preserveTerminalSessions = false
        settings.restoreTerminalHistory = false
        settings.resumeAgentConversations = false
        settings.terminalBackend = TerminalBackend(rawValue: CommandLine.arguments[1])!
        settings.terminalStartupProgram = "/bin/cat"
        settings.focusFollowsMouse = false
        settings.quickTerminalEnabled = false
        AppMenuController.shared.install()
        if gui {
            runGUI()
            return
        }
        let manager = TerminalManager()
        let project = manager.selectedProject!
        project.newSession(commandArguments: ["/bin/cat"])
        let tab = project.selectedTab!
        for _ in 0 ..< 3 { project.splitRight() }
        let panes = tab.allPanes
        check(panes.count == 4, "production fixture starts with exactly four panes")
        let window = NSWindow(
            contentRect: NSRect(x: -100000, y: -100000, width: 1400, height: 800),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        app.fixtureWindow = window
        window.contentView = NSHostingView(rootView: ContentView(manager: manager))
        window.orderFront(nil)
        defer {
            GlobalTerminalOverlay.shared.stop()
            TerminalManager.prepareForApplicationQuit(endAll: true)
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown", timeout: 0.5)
            app.fixtureWindow = nil
            NSApp.windows.forEach { $0.orderOut(nil) }
        }
        wait("four live terminal surfaces mount") {
            tab.sessions.allSatisfy { $0.surface.window === window && $0.surface.bounds.width > 20 }
        }
        verifyModel(panes)
        let tabsMenu = AppMenuController.submenu(.tabs, in: NSApp.mainMenu!)!
        let menu = tabsMenu.items.first { $0.title == "Swap Pane" }!.submenu!
        check(menu.items.map(\.title) == ["Left", "Right", "Up", "Down"], "native directional submenu")
        check(menu.items.allSatisfy { $0.keyEquivalent.isEmpty }, "swap has no conflicting shortcuts")
        let originalLayout = tab.layout
        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            AppMenuController.shared.refresh()
            check(menu.title == String(localized: "Swap Pane"), "submenu localizes in \(language)")
            check(menu.items[0].title == String(localized: "Left"), "directions localize in \(language)")
            for (axis, focused, id, title): (PaneSplitAxis, Pane, String, String) in [
                (.horizontal, panes[1], "swap-pane-left", String(localized: "Swap Pane Left")),
                (.horizontal, panes[0], "swap-pane-right", String(localized: "Swap Pane Right")),
                (.vertical, panes[1], "swap-pane-up", String(localized: "Swap Pane Up")),
                (.vertical, panes[0], "swap-pane-down", String(localized: "Swap Pane Down")),
            ] {
                tab.layout = .split(PaneSplit(axis: axis, fraction: 0.5, first: .pane(panes[0]), second: .pane(panes[1])))
                tab.focusedPaneID = focused.id
                let palette = PaletteCommand.swapPaneCommands()
                check(palette.map(\.id) == [id], "palette only lists the available direction")
                check(palette.first?.title == title, "palette uses the current language in \(language)")
                check(
                    language == .english || title != id.replacingOccurrences(of: "-", with: " ").capitalized, "palette translation exists")
            }
            tab.layout = originalLayout
            tab.focusedPaneID = panes.last!.id
        }
        AppLocalization.apply(.english)
        AppMenuController.shared.refresh()
        let right = menu.items[1]
        let left = menu.items[0]
        let sessions = tab.sessions
        wait("terminal processes start") { sessions.allSatisfy { $0.shellPid != nil } }
        let pids = sessions.map(\.shellPid)
        let surfaces = sessions.map { ObjectIdentifier($0.surface) }
        check(sessions[0].surface.sendText("swap-live-marker\n"), "write into live PTY")
        wait("terminal renders marker before swap") {
            sessions[0].surface.readVisibleText(maxLines: 100, maxColumns: 200)?.contains("swap-live-marker") == true
        }
        focus(panes[0], in: tab, window: window)
        invoke(right)
        check(tab.focusedPaneID == panes[0].id && window.firstResponder === surface(panes[0]), "main native responder follows moved pane")
        check(tab.allPanes[1].id == panes[0].id, "menu dispatch exchanges leaf positions")
        check(tab.sessions.contains { $0 === sessions[0] }, "session identity survives native swap")
        check(sessions.map(\.shellPid) == pids && sessions.allSatisfy { !$0.hasExited && !$0.isTerminating }, "PTY processes survive swap")
        check(sessions.map { ObjectIdentifier($0.surface) } == surfaces, "backend surface identities survive swap")
        check(
            sessions[0].surface.readVisibleText(maxLines: 100, maxColumns: 200)?.contains("swap-live-marker") == true,
            "terminal contents survive swap")
        focus(panes.last!, in: tab, window: window)
        check(!available(right), "edge direction is disabled")
        let order = tab.allPanes.map(\.id)
        let stale = PaletteCommand.swapPaneCommands().first!
        tab.focusedPaneID = tab.allPanes.first!.id
        stale.action()
        check(tab.allPanes.map(\.id) == order, "palette action checks target availability again at dispatch")
        focus(panes.last!, in: tab, window: window)
        invoke(right)
        check(tab.allPanes.map(\.id) == order, "disabled menu dispatch is harmless")
        verifyGuards(left, tab: tab, window: window, app: app)
        focus(panes[0], in: tab, window: window)
        tab.toggleZoom()
        settle()
        invoke(right)
        check(!tab.isZoomed && window.firstResponder === surface(panes[0]), "zoomed native swap restores layout and same responder")
        verifyMixedContent(project, window: window)
        verifyQuickTerminal(menu, app: app, mainTab: tab)
        check(NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid(), "offscreen fixture never takes desktop focus")
        print("PASS \(CommandLine.arguments[1]): \(checks) pane-swap model, native responder, mixed-content and Quick Terminal checks")
    }

    private static func runGUI() {
        let previousApplication = NSWorkspace.shared.frontmostApplication
        let manager = TerminalManager()
        let project = manager.selectedProject!
        project.newSession(commandArguments: ["/bin/cat"])
        let tab = project.selectedTab!
        let first = tab.focusedPane!
        project.splitRight()
        let second = tab.focusedPane!
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 1200, height: 700),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "Zshell pane swap GUI — \(getpid())"
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        window.contentView = NSHostingView(rootView: ContentView(manager: manager))
        defer {
            GlobalTerminalOverlay.shared.stop()
            TerminalManager.prepareForApplicationQuit(endAll: true)
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown", timeout: 0.5)
            NSApp.windows.forEach { $0.orderOut(nil) }
            previousApplication?.activate(options: [])
        }
        activate(window)
        wait("native GUI terminals mount") {
            tab.sessions.allSatisfy { $0.surface.window === window && $0.surface.bounds.width > 20 }
        }
        let tabsMenu = AppMenuController.submenu(.tabs, in: NSApp.mainMenu!)!
        let menu = tabsMenu.items.first { $0.title == "Swap Pane" }!.submenu!
        focus(first, in: tab, window: window)
        let session = tab.sessions.first { $0.id == first.content.id }!
        let surfaceID = ObjectIdentifier(session.surface)
        invoke(menu.items[1])
        check(tab.allPanes.map(\.id) == [second.id, first.id], "native GUI main-window swap exchanges leaves")
        check(tab.focusedPaneID == first.id && window.firstResponder === session.surface, "native GUI swap keeps original responder")
        check(NSApp.keyWindow === window && window.isKeyWindow && NSApp.isActive, "main-window GUI routing uses actual key state")
        check(ObjectIdentifier(session.surface) == surfaceID && !session.isTerminating, "native GUI main-window swap preserves session")
        check(!available(menu.items[1]), "native GUI edge action disables")
        invoke(menu.items[0])
        check(tab.allPanes.map(\.id) == [first.id, second.id], "native GUI main-window reverse swap")
        let overlay = GlobalTerminalOverlay.shared
        AppSettings.shared.quickTerminalMode = .reuse
        AppSettings.shared.quickTerminalEnabled = true
        overlay.toggle()
        let quickTab = overlay.workspace!
        let quickWindow = quickTab.sessions[0].surface.window!
        activate(quickWindow)
        let quickFirst = quickTab.focusedPane!
        let split = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: quickWindow.windowNumber, context: nil, characters: "d",
            charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2)!
        check(quickWindow.performKeyEquivalent(with: split), "native GUI Quick Terminal split")
        settle()
        let quickSecond = quickTab.focusedPane!
        focus(quickFirst, in: quickTab, window: quickWindow)
        let quickSurface = surface(quickFirst)
        check(TerminalManager.paneCommandTarget === quickTab, "native GUI routes swap to foreground Quick Terminal")
        invoke(menu.items[1])
        check(quickTab.allPanes.map(\.id) == [quickSecond.id, quickFirst.id], "native GUI Quick Terminal exchanges leaves")
        check(
            quickTab.focusedPaneID == quickFirst.id && quickWindow.firstResponder === quickSurface,
            "native GUI Quick Terminal rebuild restores original responder")
        check(
            NSApp.keyWindow === quickWindow && quickWindow.isKeyWindow && NSApp.isActive, "Quick Terminal GUI routing uses actual key state"
        )
        check(tab.allPanes.map(\.id) == [first.id, second.id], "native GUI Quick Terminal leaves main layout unchanged")
        print("PASS GUI \(CommandLine.arguments[1]): \(checks) native main-window and Quick Terminal swap checks")
    }

    private static func activate(_ window: NSWindow) {
        print("GUI target pid=\(getpid()) windowNumber=\(window.windowNumber) title=\(window.title)")
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        wait("exact GUI window receives native key status") {
            NSApp.keyWindow === window && window.isKeyWindow && NSApp.isActive
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
        }
    }

    static func verifyModel(_ panes: [Pane]) {
        let first = panes[0]
        let second = panes[1]
        for (axis, forward, backward): (PaneSplitAxis, PaneDirection, PaneDirection) in [
            (.horizontal, .right, .left), (.vertical, .down, .up),
        ] {
            let layout = PaneNode.split(PaneSplit(axis: axis, fraction: 0.37, first: .pane(first), second: .pane(second)))
            let tab = PaneTab(layout: layout, focusedPaneID: first.id)
            check(tab.focusPane(second.id) && tab.focusPane(first.id), "seed distinct history")
            assertSwap(tab, toward: forward, target: second)
            tab.focusLastActivePane()
            check(tab.focusedPaneID == second.id, "history still points to previous pane after swap")
            tab.focusLastActivePane()
            check(tab.focusedPaneID == first.id, "history toggles back to moved pane")
            tab.toggleZoom()
            assertSwap(tab, toward: backward, target: second)
            check(!tab.isZoomed, "valid swap exits zoom")
            tab.toggleZoom()
            let order = tab.allPanes.map(\.id)
            check(!tab.canSwapPane(toward: backward), "no neighbor is unavailable")
            tab.swapPane(toward: backward)
            check(tab.allPanes.map(\.id) == order && tab.isZoomed, "invalid swap preserves layout and zoom")
        }
        let single = PaneTab(layout: .pane(first), focusedPaneID: first.id)
        for direction in directions {
            check(!single.canSwapPane(toward: direction), "single pane has no eligible direction")
            single.swapPane(toward: direction)
            check(single.allPanes.map(\.id) == [first.id] && !single.canFocusLastActivePane, "single pane swap is no-op")
        }
        let nested = PaneNode.split(
            PaneSplit(
                axis: .horizontal, fraction: 0.4, first: .pane(first),
                second: .split(PaneSplit(axis: .vertical, fraction: 0.3, first: .pane(second), second: .pane(panes[2])))))
        let tab = PaneTab(layout: nested, focusedPaneID: first.id)
        assertSwap(tab, toward: .right, target: panes[2])
        assertSwap(tab, toward: .up, target: second)
        assertSwap(tab, toward: .left, target: panes[2])
        let grid = PaneNode.split(
            PaneSplit(
                axis: .horizontal, fraction: 0.6,
                first: .split(PaneSplit(axis: .vertical, fraction: 0.3, first: .pane(first), second: .pane(second))),
                second: .split(PaneSplit(axis: .vertical, fraction: 0.7, first: .pane(panes[2]), second: .pane(panes[3])))))
        for pane in panes {
            for direction in directions {
                let reference = PaneTab(layout: grid, focusedPaneID: pane.id)
                switch direction {
                case .left: reference.focusLeft()
                case .right: reference.focusRight()
                case .up: reference.focusUp()
                case .down: reference.focusDown()
                }
                let target = reference.focusedPane!
                let candidate = PaneTab(layout: grid, focusedPaneID: pane.id)
                if target.id != pane.id {
                    assertSwap(candidate, toward: direction, target: target)
                } else {
                    check(!candidate.canSwapPane(toward: direction), "grid edge has no neighbor")
                }
            }
        }
    }

    static func assertSwap(_ tab: PaneTab, toward direction: PaneDirection, target: Pane) {
        let focused = tab.focusedPane!
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let before = tab.layout.geometry(in: bounds, gap: 10)
        check(tab.canSwapPane(toward: direction), "direction has a neighbor")
        tab.swapPane(toward: direction)
        let after = tab.layout.geometry(in: bounds, gap: 10)
        check(tab.focusedPaneID == focused.id, "focus stays on moved pane")
        check(
            after.panes.first { $0.id == focused.id }!.frame == before.panes.first { $0.id == target.id }!.frame,
            "focused pane takes target's rectangle")
        check(
            after.panes.first { $0.id == target.id }!.frame == before.panes.first { $0.id == focused.id }!.frame,
            "target takes focused pane's rectangle")
        check(
            after.dividers.map(\.id) == before.dividers.map(\.id) && after.dividers.map(\.frame) == before.dividers.map(\.frame),
            "split identities and fractions stay intact")
        check(Set(after.panes.map(\.id)) == Set(before.panes.map(\.id)), "pane identities stay intact")
        check(after.panes.first { $0.id == focused.id }!.pane.content.id == focused.content.id, "live content stays with its pane")
    }

    private static func verifyGuards(_ item: NSMenuItem, tab: PaneTab, window: NSWindow, app: SwapPaneApplication) {
        let order = tab.allPanes.map(\.id)
        let blocking = surface(tab.focusedPane!).commandRouting.contextMenuItem()
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        check(!available(item), "command blocking disables swap")
        check(PaletteCommand.swapPaneCommands().isEmpty, "command blocking hides palette swaps")
        invoke(item)
        check(tab.allPanes.map(\.id) == order, "blocked dispatch preserves layout")
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet)
        settle()
        check(!available(item), "sheet disables swap")
        check(PaletteCommand.swapPaneCommands().isEmpty, "sheet hides palette swaps")
        invoke(item)
        check(tab.allPanes.map(\.id) == order, "sheet dispatch preserves layout")
        window.endSheet(sheet)
        sheet.orderOut(nil)
        let modal = NSApp.beginModalSession(for: sheet)
        _ = NSApp.runModalSession(modal)
        check(!available(item), "modal session disables swap")
        invoke(item)
        check(tab.allPanes.map(\.id) == order, "modal dispatch preserves layout")
        NSApp.endModalSession(modal)
        sheet.orderOut(nil)
        app.fixtureWindow = sheet
        check(!available(item), "unmanaged key window disables swap")
        invoke(item)
        check(tab.allPanes.map(\.id) == order, "unmanaged window cannot change background panes")
        app.fixtureWindow = nil
        check(!available(item), "no key window disables swap")
        app.fixtureWindow = window
        check(available(item), "command resumes after guards clear")
    }

    static func verifyMixedContent(_ project: Project, window: NSWindow) {
        project.newSession(commandArguments: ["/bin/cat"])
        let tab = project.selectedTab!
        let terminal = tab.focusedPane!
        let fileURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("draft.txt")
        try! "saved text\n".write(to: fileURL, atomically: true, encoding: .utf8)
        project.openFileToSide(fileURL.path)
        let filePane = tab.focusedPane!
        guard case .file(let file) = filePane.content else { fatalError("Expected file pane") }
        wait("file model loads") {
            if case .text = file.content { return true }; return false
        }
        let browser = project.newBrowserPane(toward: .bottom, initialFocus: .none)!
        let browserPane = tab.focusedPane!
        browser.webView.loadHTMLString("<html><body><input id='draft' value='browser draft'></body></html>", baseURL: nil)
        focus(terminal, in: tab, window: window)
        wait("mixed native views mount") { file.editorView?.window === window && browser.webView.window === window }
        file.text = "unsaved draft\n"
        file.refreshDirtyState()
        file.editorState = EditorState(selectionLocation: 4, selectionLength: 2, scrollX: 0, scrollY: 0)
        let editor = file.editorView!
        let webView = browser.webView
        let state = file.editorState
        assertSwap(tab, toward: .right, target: filePane)
        settle()
        check(window.firstResponder === surface(terminal), "mixed-content swap keeps terminal responder")
        check(file.editorView === editor && file.text == "unsaved draft\n" && file.isDirty, "mounted editor and unsaved draft survive swap")
        check(file.editorState == state, "cursor and scroll state survive swap")
        assertSwap(tab, toward: .down, target: browserPane)
        settle()
        check(browser.webView === webView && !browser.isClosed, "live browser view survives swap")
        var browserValue: String?
        browser.webView.evaluateJavaScript("document.getElementById('draft').value") { value, _ in browserValue = value as? String }
        wait("browser DOM survives swap") { browserValue == "browser draft" }
        check(tab.allPanes.first { $0.id == filePane.id }?.content.id == file.id, "file content identity survives swap")
        check(try! String(contentsOf: fileURL, encoding: .utf8) == "saved text\n", "swap never saves the unsaved draft")
        file.discardDraftBackup()
    }

    private static func verifyQuickTerminal(_ menu: NSMenu, app: SwapPaneApplication, mainTab: PaneTab) {
        let previous = mainTab.focusedPaneID
        let overlay = GlobalTerminalOverlay.shared
        AppSettings.shared.quickTerminalMode = .reuse
        AppSettings.shared.quickTerminalEnabled = true
        overlay.toggle()
        let tab = overlay.workspace!
        let window = tab.sessions[0].surface.window!
        app.fixtureWindow = window
        let first = tab.focusedPane!
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "d",
            charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2)!
        check(window.performKeyEquivalent(with: event), "Quick Terminal native split dispatch")
        settle()
        let second = tab.focusedPane!
        focus(first, in: tab, window: window)
        check(TerminalManager.paneCommandTarget === tab, "swap targets foreground Quick Terminal")
        let surfaces = tab.sessions.map { ObjectIdentifier($0.surface) }
        invoke(menu.items[1])
        check(tab.allPanes.map(\.id) == [second.id, first.id], "Quick Terminal exchanges leaves")
        check(
            tab.focusedPaneID == first.id && window.firstResponder === surface(first),
            "Quick Terminal tree rebuild keeps original native responder")
        check(Set(tab.sessions.map { ObjectIdentifier($0.surface) }) == Set(surfaces), "Quick Terminal preserves live surfaces")
        tab.focusLastActivePane()
        settle()
        check(tab.focusedPaneID == second.id && window.firstResponder === surface(second), "Quick Terminal history survives swap")
        check(!available(menu.items[0]), "Quick Terminal edge action is disabled")
        check(mainTab.focusedPaneID == previous, "Quick Terminal swap leaves main window untouched")
        overlay.stop()
    }

    static func surface(_ pane: Pane) -> any TerminalBackendSurface {
        guard case .session(let session) = pane.content else { fatalError("Expected terminal") }
        return session.surface
    }

    static func focus(_ pane: Pane, in tab: PaneTab, window: NSWindow) {
        tab.focusPane(pane.id)
        settle()
        check(window.makeFirstResponder(surface(pane)), "native surface accepts focus")
        settle()
    }

    static func available(_ item: NSMenuItem) -> Bool {
        (item.target as! NSMenuItemValidation).validateMenuItem(item)
    }

    static func invoke(_ item: NSMenuItem) {
        let dispatched = NSApp.sendAction(item.action!, to: item.target, from: item)
        if !dispatched, NSApp.modalWindow != nil {
            _ = item.target?.perform(item.action!, with: item)
        } else {
            check(dispatched, "native menu dispatch")
        }
        settle()
    }

    static func check(_ condition: Bool, _ message: String) {
        checks += 1
        guard condition else { fatalError("FAIL \(checks): \(message)") }
    }

    static func settle() {
        let end = Date().addingTimeInterval(0.15)
        while Date() < end {
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    static func wait(_ message: String, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(8)
        while !condition() && Date() < end { settle() }
        check(condition(), message)
    }
}
