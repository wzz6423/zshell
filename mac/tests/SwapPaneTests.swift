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
    static let rotations: [AppCommand] = [.rotatePanesForward, .rotatePanesBackward]

    static func menuItem(_ command: AppCommand, in menu: NSMenu) -> NSMenuItem {
        guard let item = menu.items.first(where: { $0.identifier?.rawValue == command.rawValue }) else {
            fatalError("Missing \(command.rawValue) in \(menu.title)")
        }
        return item
    }

    static func rotationItem(_ command: AppCommand) -> NSMenuItem {
        menuItem(command, in: AppMenuController.submenu(.tabs, in: NSApp.mainMenu!)!)
    }

    static func rotationCommand(_ command: AppCommand, in tab: PaneTab, window: NSWindow) -> PaletteCommand {
        requireTarget(tab, window: window)
        let commands = PaletteCommand.rotatePaneCommands()
        guard let item = commands.first(where: { $0.appCommand == command }) else {
            fatalError("Missing \(command.rawValue) for \(tab.allPanes.count) panes, found \(commands.map(\.id))")
        }
        return item
    }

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
        // Automatic profile matching looks up the host name, which can prompt for local network access.
        settings.automaticallyApplyTerminalProfiles = false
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
        let rotationItems = rotations.map(rotationItem)
        check(rotationItems.map(\.title) == ["Rotate Panes Forward", "Rotate Panes Backward"], "both rotations in Window > Tabs")
        check(rotationItems.allSatisfy { $0.keyEquivalent.isEmpty }, "no default rotation shortcuts")
        check(rotations.allSatisfy { $0.category == .panes && $0.supportsShortcut }, "pane settings expose both shortcuts")
        let originalLayout = tab.layout
        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            AppMenuController.shared.refresh()
            check(menu.title == String(localized: "Swap Pane"), "submenu localizes in \(language)")
            check(menuItem(.swapPaneLeft, in: menu).title == String(localized: "Left"), "directions localize in \(language)")
            let titles = rotationItems.map(\.title)
            let rotationPalette = PaletteCommand.rotatePaneCommands()
            check(rotationPalette.map(\.id) == ["rotate-panes-forward", "rotate-panes-backward"], "stable rotation commands")
            check(titles == rotations.map(\.title) && titles == rotationPalette.map(\.title), "rotation titles match in \(language)")
            check(language == .english || titles.allSatisfy { !$0.hasPrefix("Rotate Panes") }, "rotation translations exist")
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
        let right = menuItem(.swapPaneRight, in: menu)
        let left = menuItem(.swapPaneLeft, in: menu)
        let sessions = tab.sessions
        wait("terminal processes start") { sessions.allSatisfy { $0.shellPid != nil } }
        let pids = sessions.map(\.shellPid)
        let surfaces = sessions.map { ObjectIdentifier($0.surface) }
        check(sessions[0].surface.sendText("swap-live-marker\n"), "write into live PTY")
        wait("terminal renders marker before swap") {
            sessions[0].surface.readVisibleText(maxLines: 100, maxColumns: 200)?.contains("swap-live-marker") == true
        }
        focus(panes[0], in: tab, window: window)
        verifyNativeRotation(tab, window: window, fromZoom: true)
        check(
            tab.sessions.map(\.shellPid) == pids && tab.sessions.map { ObjectIdentifier($0.surface) } == surfaces,
            "live PTYs survive rotation")
        check(
            sessions[0].surface.readVisibleText(maxLines: 100, maxColumns: 200)?.contains("swap-live-marker") == true,
            "terminal contents survive rotation")
        verifyRotationSettings(tab, window: window, dispatch: NSApp.mainMenu!.performKeyEquivalent(with:))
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
        guard let stale = PaletteCommand.swapPaneCommands().first(where: { $0.appCommand == .swapPaneLeft }) else {
            fatalError("Expected an available swap to the left")
        }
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
        wait("zoomed swap remounts the focused terminal") { window.firstResponder === surface(panes[0]) }
        check(!tab.isZoomed && window.firstResponder === surface(panes[0]), "zoomed native swap restores layout and same responder")
        verifyMixedContent(project, window: window)
        verifyQuickTerminal(menu, app: app, mainTab: tab)
        check(NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid(), "offscreen fixture never takes desktop focus")
        print("PASS \(CommandLine.arguments[1]): \(checks) pane swap, rotation, responder, mixed-content and Quick Terminal checks")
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
        verifyNativeRotation(tab, window: window)
        let right = menuItem(.swapPaneRight, in: menu)
        requireTarget(tab, window: window)
        invoke(right)
        check(tab.allPanes.map(\.id) == [second.id, first.id], "native GUI main-window swap exchanges leaves")
        check(tab.focusedPaneID == first.id && window.firstResponder === session.surface, "native GUI swap keeps original responder")
        check(NSApp.keyWindow === window && window.isKeyWindow && NSApp.isActive, "main-window GUI routing uses actual key state")
        check(ObjectIdentifier(session.surface) == surfaceID && !session.isTerminating, "native GUI main-window swap preserves session")
        check(!available(right), "native GUI edge action disables")
        invoke(menuItem(.swapPaneLeft, in: menu))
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
        verifyNativeRotation(quickTab, window: quickWindow)
        requireTarget(quickTab, window: quickWindow)
        check(TerminalManager.paneCommandTarget === quickTab, "native GUI routes swap to foreground Quick Terminal")
        invoke(right)
        check(quickTab.allPanes.map(\.id) == [quickSecond.id, quickFirst.id], "native GUI Quick Terminal exchanges leaves")
        check(
            quickTab.focusedPaneID == quickFirst.id && quickWindow.firstResponder === quickSurface,
            "native GUI Quick Terminal rebuild restores original responder")
        check(
            NSApp.keyWindow === quickWindow && quickWindow.isKeyWindow && NSApp.isActive, "Quick Terminal GUI routing uses actual key state"
        )
        check(tab.allPanes.map(\.id) == [first.id, second.id], "native GUI Quick Terminal leaves main layout unchanged")
        print("PASS GUI \(CommandLine.arguments[1]): \(checks) native main-window and Quick Terminal swap and rotation checks")
    }

    private static func activate(_ window: NSWindow) {
        print("GUI target pid=\(getpid()) windowNumber=\(window.windowNumber) title=\(window.title)")
        func isForeground() -> Bool {
            NSApp.keyWindow === window && window.isKeyWindow && NSApp.isActive
                && NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid()
        }
        let deadline = Date().addingTimeInterval(8)
        while !isForeground() && Date() < deadline {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            settle()
        }
        check(isForeground(), "exact GUI window receives native key status, \(windowState(window))")
    }

    private static func windowState(_ window: NSWindow) -> String {
        let responder = window.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
        return "window=\(window.windowNumber), key=\(NSApp.keyWindow?.windowNumber ?? -1), isKey=\(window.isKeyWindow), "
            + "visible=\(window.isVisible), active=\(NSApp.isActive), responder=\(responder)"
    }

    private static func requireTarget(_ tab: PaneTab, window: NSWindow) {
        // A foreground handoff can interrupt the probe while AppKit remounts the terminal views.
        if gui && !NSApp.isActive { activate(window) }
        wait("pane commands target window \(window.windowNumber) and the expected tab") {
            NSApp.keyWindow === window && window.isKeyWindow && TerminalManager.paneCommandTarget === tab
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
        for forward in [true, false] {
            single.rotatePanes(forward: forward)
            check(single.allPanes.map(\.id) == [first.id] && single.focusedPaneID == first.id, "single pane rotation is a no-op")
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
        verifyRotation(in: grid, panes: panes)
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

    static func verifyRotation(in grid: PaneNode, panes: [Pane]) {
        let tab = PaneTab(layout: grid, focusedPaneID: panes[0].id)
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let before = grid.geometry(in: bounds, gap: 10)
        tab.focusNext()
        check(tab.focusedPaneID == panes[1].id, "focus order descends the first subtree before crossing columns")
        tab.toggleZoom()
        tab.rotatePanes(forward: true)
        let after = tab.layout.geometry(in: bounds, gap: 10)
        let rotated = [panes[3], panes[0], panes[1], panes[2]]
        check(tab.allPanes.map(\.id) == rotated.map(\.id), "forward sends every pane to its next slot with wraparound")
        check(tab.allContents.map(\.id) == rotated.map(\.content.id), "each content stays with its pane")
        check(!tab.isZoomed && tab.focusedPaneID == panes[1].id, "rotation exits zoom and follows the focused pane")
        check(
            after.panes.map(\.frame) == before.panes.map(\.frame) && after.dividers.map(\.id) == before.dividers.map(\.id)
                && after.dividers.map(\.frame) == before.dividers.map(\.frame),
            "nested split IDs, axes and unequal fractions stay intact")
        tab.focusLastActivePane()
        check(tab.focusedPaneID == panes[0].id, "rotation keeps the previous focus history")
        tab.rotatePanes(forward: false)
        check(tab.allPanes.map(\.id) == panes.map(\.id), "backward reverses forward")
        for forward in [false, true] {
            for _ in panes { tab.rotatePanes(forward: forward) }
            check(tab.allPanes.map(\.id) == panes.map(\.id) && tab.focusedPaneID == panes[0].id, "one full cycle restores all positions")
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

    static func verifyNativeRotation(_ tab: PaneTab, window: NSWindow, fromZoom: Bool = false) {
        func frames() -> [NSRect] {
            tab.sessions.map { $0.surface.convert($0.surface.bounds, to: nil) }
        }
        let original = tab.allPanes.map(\.id)
        let focused = tab.focusedPane!
        let slots = frames()
        let expected = surface(focused)
        func verifyFocus(_ marker: String) {
            wait("focus follows rotation, \(windowState(window)), focused=\(tab.focusedPaneID), expected=\(focused.id)") {
                !tab.isZoomed && tab.focusedPaneID == focused.id && window.firstResponder === expected
                    && NSApp.keyWindow === window && window.isVisible && expected.hasEffectiveTerminalFocus
            }
            guard gui else { return }
            // Deliver to the window so the actual first responder routes input to its PTY.
            for digit in marker {
                let code = CommandShortcut(character: digit, modifiers: []).ansiKeyCode!
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                        windowNumber: window.windowNumber, context: nil, characters: String(digit),
                        charactersIgnoringModifiers: String(digit), isARepeat: false, keyCode: code)!
                    window.sendEvent(event)
                }
            }
            wait("only the original pane receives the rotation input") {
                tab.sessions.filter { $0.surface.readVisibleText(maxLines: 500, maxColumns: 100)?.contains(marker) == true }
                    .map(\.id) == [focused.content.id]
            }
        }
        if fromZoom {
            tab.toggleZoom()
            settle()
            check(tab.isZoomed && tab.focusedPaneID == focused.id, "rotation starts on the zoomed pane")
        }
        requireTarget(tab, window: window)
        check(rotations.map(rotationItem).allSatisfy(available), "multi-pane workspace enables both rotations")
        invoke(rotationItem(.rotatePanesForward))
        check(tab.allPanes.map(\.id) == [original.last!] + original.dropLast(), "forward menu wraps in the active workspace")
        wait("rotated native surfaces occupy the same split rectangles") {
            tab.sessions.allSatisfy { $0.surface.window === window } && frames() == slots
        }
        verifyFocus("7325")
        rotationCommand(.rotatePanesBackward, in: tab, window: window).action()
        settle()
        check(tab.allPanes.map(\.id) == original, "backward palette restores the layout")
        verifyFocus("4816")
    }

    static func verifyRotationSettings(_ tab: PaneTab, window: NSWindow, dispatch: (NSEvent) -> Bool) {
        let settings = AppSettings.shared
        let item = rotationItem(.rotatePanesForward)
        let original = tab.allPanes.map(\.id)
        let shortcut = CommandShortcut(character: "j", modifiers: [.control, .command])
        check(settings.setCommandShortcut(shortcut, for: .rotatePanesForward) == nil, "settings can bind rotation")
        AppMenuController.shared.refresh()
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: shortcut.modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "j", charactersIgnoringModifiers: "j",
            isARepeat: false, keyCode: shortcut.ansiKeyCode!)!
        let stale = rotationCommand(.rotatePanesForward, in: tab, window: window)
        check(stale.configured(using: settings)?.shortcut == shortcut.displayString, "palette shows the custom shortcut")
        check(dispatch(event), "AppKit dispatches the recorded rotation chord")
        settle()
        check(tab.allPanes.map(\.id) == [original.last!] + original.dropLast(), "custom shortcut rotates exactly once")
        invoke(rotationItem(.rotatePanesBackward))
        settings.setCommandEnabled(false, for: .rotatePanesForward)
        AppMenuController.shared.refresh()
        check(
            !available(item) && item.keyEquivalent.isEmpty && stale.configured(using: settings) == nil,
            "disable removes all entry points")
        check(available(rotationItem(.rotatePanesBackward)), "opposite direction remains enabled")
        invoke(item)
        stale.action()
        check(tab.allPanes.map(\.id) == original, "disabled dispatch and stale palette action preserve layout")
        settings.setCommandEnabled(true, for: .rotatePanesForward)
        settings.setCommandShortcut(nil, for: .rotatePanesForward)
        AppMenuController.shared.refresh()
    }

    private static func verifyGuards(_ item: NSMenuItem, tab: PaneTab, window: NSWindow, app: SwapPaneApplication) {
        let order = tab.allPanes.map(\.id)
        let blocking = surface(tab.focusedPane!).commandRouting.contextMenuItem()
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        check(!available(item), "command blocking disables swap")
        check(!available(rotationItem(.rotatePanesForward)) && PaletteCommand.rotatePaneCommands().isEmpty, "blocking disables rotation")
        check(PaletteCommand.swapPaneCommands().isEmpty, "command blocking hides palette swaps")
        invoke(item)
        check(tab.allPanes.map(\.id) == order, "blocked dispatch preserves layout")
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        let sheet = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet)
        settle()
        check(!available(item), "sheet disables swap")
        check(!available(rotationItem(.rotatePanesBackward)) && PaletteCommand.rotatePaneCommands().isEmpty, "sheet disables rotation")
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
        check(rotations.map(rotationItem).allSatisfy { !available($0) }, "single pane disables both rotations")
        check(PaletteCommand.rotatePaneCommands().isEmpty, "single pane hides palette rotations")
        invoke(rotationItem(.rotatePanesForward))
        check(tab.allPanes.map(\.id) == [terminal.id], "disabled rotation preserves the only pane")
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
        invoke(rotationItem(.rotatePanesForward))
        check(tab.allPanes.map(\.id) == [browserPane.id, terminal.id, filePane.id], "mixed ABC rotates to CAB")
        check(file.editorView === editor && file.text == "unsaved draft\n" && file.isDirty, "rotation preserves editor and draft")
        check(file.editorState == state && window.firstResponder === surface(terminal), "rotation preserves selection and responder")
        check(browser.webView === webView && !browser.isClosed, "rotation preserves the browser")
        invoke(rotationItem(.rotatePanesBackward))
        check(tab.allPanes.map(\.id) == [terminal.id, filePane.id, browserPane.id], "mixed layout restored")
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
        let background = mainTab.allPanes.map(\.id)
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
        verifyNativeRotation(tab, window: window)
        check(mainTab.allPanes.map(\.id) == background, "Quick Terminal rotations leave the main layout untouched")
        invoke(menuItem(.swapPaneRight, in: menu))
        check(tab.allPanes.map(\.id) == [second.id, first.id], "Quick Terminal exchanges leaves")
        check(
            tab.focusedPaneID == first.id && window.firstResponder === surface(first),
            "Quick Terminal tree rebuild keeps original native responder")
        check(Set(tab.sessions.map { ObjectIdentifier($0.surface) }) == Set(surfaces), "Quick Terminal preserves live surfaces")
        tab.focusLastActivePane()
        settle()
        check(tab.focusedPaneID == second.id && window.firstResponder === surface(second), "Quick Terminal history survives swap")
        check(!available(menuItem(.swapPaneLeft, in: menu)), "Quick Terminal edge action is disabled")
        check(mainTab.focusedPaneID == previous, "Quick Terminal swap leaves main window untouched")
        check(window.performKeyEquivalent(with: event), "Quick Terminal creates a third pane for directional shortcuts")
        settle()
        verifyRotationSettings(tab, window: window, dispatch: window.performKeyEquivalent(with:))
        check(mainTab.allPanes.map(\.id) == background, "Quick Terminal shortcut leaves background panes untouched")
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

    static func wait(_ message: @autoclosure () -> String, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(8)
        while !condition() && Date() < end { settle() }
        check(condition(), message())
    }
}
