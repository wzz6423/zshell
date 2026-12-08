import AppKit
import ObjectiveC.runtime
import SwiftUI
@testable import zshell

@MainActor
private final class LastPaneApplication: NSApplication {
    weak var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? { FocusLastPaneTests.gui ? super.keyWindow : fixtureWindow }
    override var isActive: Bool { FocusLastPaneTests.gui ? super.isActive : true }
    override func sendEvent(_ event: NSEvent) {
        if [.keyDown, .keyUp, .flagsChanged].contains(event.type) { return }
        super.sendEvent(event)
    }
}

@MainActor
private final class LastPaneWindow: NSWindow {
    override var isKeyWindow: Bool { FocusLastPaneTests.gui ? super.isKeyWindow : NSApp.keyWindow === self }
}

extension NSWindow {
    @objc(lastPane_isKeyWindow) fileprivate func lastPane_isKeyWindow() -> Bool {
        NSApp.keyWindow === self
    }
}

@main
@MainActor
struct FocusLastPaneTests {
    static var checks = 0
    static let gui = ProcessInfo.processInfo.environment["ZSHELL_LAST_PANE_GUI"] == "1"

    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        try! String(getpid()).write(
            to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("probe.pid"),
            atomically: true, encoding: .utf8)
        let app = LastPaneApplication.shared as! LastPaneApplication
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
        let app = NSApp as! LastPaneApplication
        if !gui { QuickTerminalOffscreen.install() }
        if !gui {
            method_exchangeImplementations(
                class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.isKeyWindow))!,
                class_getInstanceMethod(NSWindow.self, #selector(NSWindow.lastPane_isKeyWindow))!)
        }
        let previousApplication = NSWorkspace.shared.frontmostApplication
        setbuf(stdout, nil)
        precondition(
            FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
                == URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.path)
        let settings = AppSettings.shared
        settings.language = .english
        AppLocalization.apply(.english)
        settings.preserveTerminalSessions = false
        settings.restoreTerminalHistory = false
        settings.resumeAgentConversations = false
        settings.terminalBackend = TerminalBackend(rawValue: CommandLine.arguments[1])!
        settings.terminalStartupProgram = "/bin/cat"
        settings.focusFollowsMouse = false
        settings.quickTerminalEnabled = false
        AppMenuController.shared.install()

        let manager = TerminalManager()
        let project = manager.selectedProject!
        let window = makeWindow(manager)
        app.fixtureWindow = window
        defer {
            GlobalTerminalOverlay.shared.stop()
            TerminalManager.prepareForApplicationQuit(endAll: true)
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown", timeout: 0.5)
            app.fixtureWindow = nil
            NSApp.windows.forEach { $0.orderOut(nil) }
            if gui { previousApplication?.activate(options: []) }
        }
        let tab = project.selectedTab!
        let first = tab.focusedPane!
        project.splitRight()
        let second = tab.focusedPane!
        project.splitRight()
        let third = tab.focusedPane!
        window.contentView = NSHostingView(rootView: ContentView(manager: manager))
        window.orderFront(nil)
        foreground(window, app: app)
        settle()
        wait("three production surfaces mount") {
            tab.sessions.allSatisfy { $0.surface.window === window && $0.surface.bounds.width > 20 }
        }
        let tabsMenu = AppMenuController.submenu(.tabs, in: NSApp.mainMenu!)!
        let item = tabsMenu.items.first { $0.title == "Focus Last Active Pane" }!
        check(item.keyEquivalent.isEmpty, "last-pane does not claim an existing shortcut")
        check(tabsMenu.items.first { $0.title == "Focus Previous Pane" }?.keyEquivalent == "[", "tree-order shortcut preserved")
        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            AppMenuController.shared.refresh()
            let expected = String(localized: "Focus Last Active Pane")
            check(
                item.title == expected && (language == .english || expected != "Focus Last Active Pane"),
                "native menu localizes in \(language)")
        }
        AppLocalization.apply(.english)
        AppMenuController.shared.refresh()
        click(first, in: window)
        click(third, in: window)
        check(tab.focusedPaneID == third.id, "surface interaction updates production pane model")
        invoke(item)
        expect(first, in: tab, window: window, "history skips the middle pane in a three-pane tree")
        invoke(item)
        expect(third, in: tab, window: window, "repeated command toggles back")
        click(third, in: window)
        tab.focusedPaneID = third.id
        invoke(item)
        expect(first, in: tab, window: window, "repeated click and direct same-ID assignment preserve history")
        tab.focusedPaneID = second.id
        settle()
        invoke(item)
        expect(first, in: tab, window: window, "direct assignment participates in history")
        tab.toggleZoom()
        settle()
        check(tab.isZoomed, "zoom is enabled before navigation")
        invoke(item)
        expect(second, in: tab, window: window, "last-pane exits zoom and mounts the actual destination responder")
        check(!tab.isZoomed, "last-pane leaves zoom")
        tab.toggleZoom()
        tab.toggleZoom()
        settle()
        invoke(item)
        expect(first, in: tab, window: window, "toggling zoom alone preserves focus history")

        verifyFocusedRemoval(item, project: project, window: window, originalTab: tab)

        project.newSession(commandArguments: ["/bin/cat"])
        let otherTab = project.selectedTab!
        settle()
        check(!available(item), "fresh tab has no inherited history")
        invoke(item)
        check(otherTab.focusedPaneID == otherTab.allPanes[0].id, "disabled menu has no effect")
        project.selectedTabID = tab.id
        settle()
        invoke(item)
        expect(second, in: tab, window: window, "returning to tab restores its independent history")

        click(first, in: window)
        let moved = project.extractPaneAsAdjacentTab(second.id, from: tab.id)!
        check(!moved.canFocusLastActivePane, "moved pane starts without another tab's history")
        project.selectedTabID = tab.id
        settle()
        check(!available(item), "moving the historical pane out disables navigation")
        invoke(item)
        check(tab.focusedPaneID == first.id, "moved pane cannot be selected")
        click(third, in: window)
        click(first, in: window)
        project.closeContent(third.content)
        settle()
        check(!available(item), "closing the historical pane disables navigation")

        project.splitRight()
        let replacement = tab.focusedPane!
        click(first, in: window)
        project.closeContent(first.content)
        settle()
        check(tab.focusedPaneID == replacement.id && !tab.canFocusLastActivePane, "closed focused pane cannot become history")
        let snapshot = QuickTerminalWorkspaceSnapshot.capture(tab)
        let restored = QuickTerminalWorkspaceSnapshot.restore(snapshot)
        check(!restored.canFocusLastActivePane, "snapshot restoration does not persist focus history")
        restored.sessions.forEach { $0.terminate() }

        project.splitRight()
        let latest = tab.focusedPane!
        let otherProject = manager.newProject()
        settle()
        check(!available(item), "project selection does not inherit history")
        manager.selectedProjectID = project.id
        settle()
        let otherManager = TerminalManager()
        let otherWindow = makeWindow(otherManager)
        otherWindow.orderFront(nil)
        foreground(otherWindow, app: app)
        check(!available(item), "another window cannot use the first window's history")
        foreground(window, app: app)
        invoke(item)
        expect(replacement, in: tab, window: window, "original window retains its own history")
        let unrelated = LastPaneWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        unrelated.isReleasedWhenClosed = false
        unrelated.orderFront(nil)
        foreground(unrelated, app: app)
        check(!available(item), "unmanaged foreground window disables command")
        invoke(item)
        check(tab.focusedPaneID == replacement.id, "unmanaged window never routes to background manager")
        app.fixtureWindow = nil
        if gui { unrelated.resignKey() }
        check(!available(item), "no foreground window disables command")
        foreground(window, app: app)
        let blocking = surface(replacement).commandRouting.contextMenuItem()
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        check(!available(item), "terminal command blocking disables menu")
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        invoke(item)
        expect(latest, in: tab, window: window, "menu resumes after command blocking")
        let sheet = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 80), styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        window.beginSheet(sheet)
        settle()
        check(!available(item), "attached sheet disables focus navigation")
        window.endSheet(sheet)
        sheet.orderOut(nil)
        foreground(window, app: app)
        check(otherProject.selectedTab?.canFocusLastActivePane == false, "other project history remains untouched")

        verifyQuickTerminal(item, app: app, mainTab: tab)
        if !gui { check(NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid(), "fixture never takes desktop focus") }
        print(
            "PASS \(CommandLine.arguments[1]): \(checks) last-pane production model, native menu, AppKit responder and Quick Terminal checks"
        )
    }

    private static func verifyQuickTerminal(_ item: NSMenuItem, app: LastPaneApplication, mainTab: PaneTab) {
        let previous = mainTab.focusedPaneID
        let overlay = GlobalTerminalOverlay.shared
        AppSettings.shared.quickTerminalMode = .reuse
        AppSettings.shared.quickTerminalEnabled = true
        overlay.toggle()
        guard let tab = overlay.workspace, let window = tab.sessions.first?.surface.window else {
            fatalError("Quick Terminal did not mount")
        }
        foreground(window, app: app)
        check(TerminalManager.lastActivePaneTarget === tab, "native menu routes to foreground Quick Terminal")
        let first = tab.focusedPane!
        for _ in 0 ..< 2 {
            let event = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "d",
                charactersIgnoringModifiers: "d", isARepeat: false, keyCode: 2)!
            check(window.performKeyEquivalent(with: event), "Quick Terminal native split command")
            settle()
        }
        let last = tab.focusedPane!
        click(first, in: window)
        click(last, in: window)
        invoke(item)
        expect(first, in: tab, window: window, "Quick Terminal menu updates the actual responder")
        invoke(item)
        expect(last, in: tab, window: window, "Quick Terminal alternates its last two panes")
        let middle = tab.allPanes[1]
        click(middle, in: window)
        click(last, in: window)
        tab.preservingFocus {
            check(window.makeFirstResponder(surface(first)), "presentation fixture temporarily focuses another real surface")
        }
        settle()
        expect(last, in: tab, window: window, "presentation restores the chosen responder")
        invoke(item)
        expect(middle, in: tab, window: window, "transient presentation responder does not replace focus history")
        click(last, in: window)
        overlay.toggle()
        settle()
        check(!window.isVisible, "reusable Quick Terminal hides without closing its workspace")
        overlay.toggle()
        foreground(window, app: app)
        settle()
        check(overlay.workspace === tab, "Quick Terminal reuses the same pane history")
        expect(last, in: tab, window: window, "reopening Quick Terminal restores its chosen responder")
        invoke(item)
        expect(middle, in: tab, window: window, "hide/show preserves the last active pane")
        check(mainTab.focusedPaneID == previous, "Quick Terminal menu does not mutate main-window focus")
        overlay.stop()
    }

    private static func verifyFocusedRemoval(_ item: NSMenuItem, project: Project, window: NSWindow, originalTab: PaneTab) {
        for extract in [false, true] {
            project.newSession(commandArguments: ["/bin/cat"])
            let tab = project.selectedTab!
            let first = tab.focusedPane!
            project.splitRight()
            let second = tab.focusedPane!
            project.splitRight()
            let third = tab.focusedPane!
            settle()
            click(first, in: window)
            click(second, in: window)
            var extracted: PaneTab?
            if extract {
                extracted = project.extractPaneAsAdjacentTab(second.id, from: tab.id)
                check(extracted != nil, "focused pane extracts through the production project path")
                project.selectedTabID = tab.id
            } else {
                project.closeContent(second.content)
            }
            settle()
            expect(third, in: tab, window: window, "removing the focused middle pane selects the next survivor")
            check(available(item), "removing the focused pane retains distinct surviving history")
            invoke(item)
            expect(first, in: tab, window: window, "last-pane returns to the surviving historical pane after focused removal")
            project.close(tab)
            if let extracted { project.close(extracted) }
        }
        project.selectedTabID = originalTab.id
        settle()
    }

    private static func makeWindow(_ manager: TerminalManager) -> LastPaneWindow {
        let window = LastPaneWindow(
            contentRect: NSRect(x: -100000, y: -100000, width: 1200, height: 650),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        if gui { window.setFrameOrigin(NSPoint(x: 100, y: 100)) }
        manager.attach(to: window)
        return window
    }

    private static func foreground(_ window: NSWindow, app: LastPaneApplication) {
        app.fixtureWindow = window
        if gui {
            app.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            let deadline = Date().addingTimeInterval(10)
            while (NSApp.keyWindow !== window || !window.isKeyWindow || !NSApp.isActive), Date() < deadline { settle() }
            print(
                "Native focus: pid=\(getpid()), app=\(type(of: app)), keyWindow=\(NSApp.keyWindow === window), isKeyWindow=\(window.isKeyWindow), isActive=\(NSApp.isActive), runningActive=\(NSRunningApplication.current.isActive), visible=\(window.isVisible)"
            )
            check(NSApp.keyWindow === window && window.isKeyWindow && NSApp.isActive, "actual AppKit key window receives native focus")
        }
    }

    static func surface(_ pane: Pane) -> any TerminalBackendSurface {
        guard case .session(let session) = pane.content else { fatalError("Expected terminal pane") }
        return session.surface
    }

    static func click(_ pane: Pane, in window: NSWindow) {
        let view = surface(pane)
        let point = view.convert(NSPoint(x: 15, y: 15), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            if type == .leftMouseDown { view.mouseDown(with: event) } else { view.mouseUp(with: event) }
        }
        settle()
        check(window.firstResponder === view, "interaction point reaches the terminal responder")
    }

    static func available(_ item: NSMenuItem) -> Bool {
        (item.target as! NSMenuItemValidation).validateMenuItem(item)
    }

    static func invoke(_ item: NSMenuItem) {
        check(NSApp.sendAction(item.action!, to: item.target, from: item), "native menu action dispatch")
        settle()
    }

    static func expect(_ pane: Pane, in tab: PaneTab, window: NSWindow, _ message: String) {
        wait(message) { tab.focusedPaneID == pane.id && window.firstResponder === surface(pane) }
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
        let end = Date().addingTimeInterval(4)
        while !condition() && Date() < end { settle() }
        check(condition(), message)
    }
}
