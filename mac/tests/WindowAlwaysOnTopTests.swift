import AppKit

@MainActor
private final class OffscreenWindow: NSWindow {
    var simulatedFullScreen = false

    override var styleMask: NSWindow.StyleMask {
        get {
            var mask = super.styleMask
            if simulatedFullScreen {
                mask.insert(.fullScreen)
            }
            return mask
        }
        set {
            super.styleMask = newValue
        }
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private final class OffscreenPanel: NSPanel {
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

@MainActor
private final class MenuItemValidator: NSObject, NSMenuItemValidation {
    let controller: WindowAlwaysOnTopController
    var keyWindowProvider: () -> NSWindow?
    var mainWindowProvider: () -> NSWindow?

    init(
        controller: WindowAlwaysOnTopController,
        keyWindowProvider: @escaping () -> NSWindow?,
        mainWindowProvider: @escaping () -> NSWindow?
    ) {
        self.controller = controller
        self.keyWindowProvider = keyWindowProvider
        self.mainWindowProvider = mainWindowProvider
    }

    func makeMenuItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: AppCommand.toggleWindowAlwaysOnTop.title,
            action: #selector(toggle(_:)),
            keyEquivalent: ""
        )
        item.identifier = .init(AppCommand.toggleWindowAlwaysOnTop.rawValue)
        item.target = self
        return item
    }

    private func target() -> NSWindow? {
        controller.targetWindow(keyWindow: keyWindowProvider(), mainWindow: mainWindowProvider())
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        AppSettings.shared.applyCommandShortcut(to: menuItem, for: .toggleWindowAlwaysOnTop)
        let window = target()
        menuItem.state = controller.isFloating(window) ? .on : .off
        return AppSettings.shared.isCommandEnabled(.toggleWindowAlwaysOnTop) && controller.canToggle(window)
    }

    @objc private func toggle(_ sender: NSMenuItem) {
        guard validateMenuItem(sender) else { return }
        _ = controller.toggle(target())
        _ = validateMenuItem(sender)
    }
}

@main
@MainActor
struct WindowAlwaysOnTopTests {
    static var checks = 0
    static var failures = 0

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        check(
            AppSettings.configURL.path.hasPrefix(CommandLine.arguments[1] + "/"),
            "settings stay isolated inside the temporary HOME"
        )
        AppSettings.shared.language = .english
        AppLocalization.apply(.english)

        verifyCommandMetadata()
        verifyBasicToggleAndNotifications()
        verifyNonMainWindowRejection()
        verifyMultiWindowIndependence()
        verifyChildWindowLevelCoordination()
        verifyFullScreenSuspendAndRestore()
        verifyCloseAndDeallocationCleanup()
        verifyMenuStateAndDisabledCommandGating()

        print("\(failures == 0 ? "PASS" : "FAIL"): \(checks) window always-on-top checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    private static func makeMainWindow(_ number: Int) -> OffscreenWindow {
        let window = OffscreenWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 640, height: 420),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.identifier = NSUserInterfaceItemIdentifier("main-AppWindow-\(number)")
        window.orderFront(nil)
        return window
    }

    private static func makeAuxWindow(identifier: String?) -> OffscreenWindow {
        let window = OffscreenWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 480, height: 320),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        if let identifier {
            window.identifier = NSUserInterfaceItemIdentifier(identifier)
        }
        window.orderFront(nil)
        return window
    }

    private static func makePanel(identifier: String? = nil) -> OffscreenPanel {
        let panel = OffscreenPanel(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 400, height: 260),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.animationBehavior = .none
        if let identifier {
            panel.identifier = NSUserInterfaceItemIdentifier(identifier)
        }
        return panel
    }

    private static func verifyCommandMetadata() {
        let command = AppCommand.toggleWindowAlwaysOnTop
        check(command.rawValue == "toggle-window-always-on-top", "command rawValue matches spec")
        check(command.category == .workspace, "command lives in workspace category")
        check(command.title == "Keep Window on Top", "command title matches spec without ellipsis")
        check(!command.title.hasSuffix("…") && !command.title.hasSuffix("..."), "command title has no ellipsis")
        check(command.defaultShortcut == nil, "command ships with no default shortcut")
        check(command.supportsShortcut, "command allows custom shortcut binding")
        check(
            AppCommand.identified(by: "toggle-window-always-on-top") == .toggleWindowAlwaysOnTop,
            "command resolves by raw identifier"
        )
        check(
            NSWindow.Level.statusBar.rawValue > NSWindow.Level.floating.rawValue
                && NSWindow.Level.statusBar.rawValue - 1 > NSWindow.Level.floating.rawValue,
            "Quick Terminal (.statusBar) and its backdrop stay strictly above .floating workspace windows"
        )
    }

    private static func verifyBasicToggleAndNotifications() {
        let center = NotificationCenter()
        let controller = WindowAlwaysOnTopController(notificationCenter: center)
        let window = makeMainWindow(1)
        defer {
            window.close()
            controller.stop()
        }

        var notifications = 0
        let observer = center.addObserver(
            forName: WindowAlwaysOnTopController.didChangeNotification,
            object: window,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { notifications += 1 }
        }
        defer { center.removeObserver(observer) }

        check(window.level == .normal, "main window starts at normal level")
        check(!controller.isPinned(window) && !controller.isFloating(window), "main window starts unpinned")
        check(controller.canToggle(window), "eligible main window can toggle")

        check(controller.toggle(window), "first toggle pins the main window")
        check(window.level == .floating, "pinned window uses .floating level")
        check(controller.isPinned(window) && controller.isFloating(window), "pinned window reports floating state")
        check(controller.trackedWindowCount == 1, "controller tracks the pinned window")
        check(notifications == 1, "pinning posts didChangeNotification")

        check(controller.toggle(window), "second toggle unpins the main window")
        check(window.level == .normal, "unpinned window returns to .normal level")
        check(!controller.isPinned(window) && !controller.isFloating(window), "unpinned window clears floating state")
        check(controller.trackedWindowCount == 0, "unpinning drops entry immediately")
        check(notifications == 2, "unpinning posts didChangeNotification")
    }

    private static func verifyNonMainWindowRejection() {
        let center = NotificationCenter()
        let controller = WindowAlwaysOnTopController(notificationCenter: center)
        let main = makeMainWindow(2)
        let settings = makeAuxWindow(identifier: "settings")
        let untagged = makeAuxWindow(identifier: nil)
        let quickTerminal = makePanel(identifier: nil)
        quickTerminal.level = .statusBar
        quickTerminal.orderFront(nil)
        let sheet = makeAuxWindow(identifier: "sheet-fixture")
        defer {
            if sheet.sheetParent === main { main.endSheet(sheet) }
            sheet.close()
            quickTerminal.close()
            untagged.close()
            settings.close()
            main.close()
            controller.stop()
        }

        check(!WindowAlwaysOnTopController.isMainWorkspaceWindow(settings), "settings window is not a main window")
        check(!controller.canToggle(settings) && !controller.toggle(settings), "settings window cannot be pinned")
        check(settings.level == .normal, "settings window level stays untouched")
        check(
            controller.targetWindow(keyWindow: settings, mainWindow: main) == nil,
            "focusing settings does not fall back to background main window"
        )

        check(!controller.canToggle(untagged) && !controller.toggle(untagged), "untagged window cannot be pinned")
        check(untagged.level == .normal, "untagged window level stays untouched")

        check(
            !controller.canToggle(quickTerminal) && !controller.toggle(quickTerminal),
            "Quick Terminal panel cannot be pinned by workspace controller"
        )
        check(quickTerminal.level == .statusBar, "Quick Terminal level stays .statusBar")
        check(
            controller.targetWindow(keyWindow: quickTerminal, mainWindow: main) == nil,
            "focusing Quick Terminal does not fall back to background main window"
        )

        main.beginSheet(sheet)
        check(!controller.canToggle(sheet) && !controller.toggle(sheet), "modal sheet cannot be pinned")
        check(!controller.canToggle(main) && !controller.toggle(main), "main window with active sheet cannot toggle")
        check(
            controller.targetWindow(keyWindow: sheet, mainWindow: main) == nil,
            "focusing modal sheet does not resolve to parent main window"
        )
        main.endSheet(sheet)
        check(controller.canToggle(main), "dismissing sheet restores main window eligibility")
        check(controller.trackedWindowCount == 0, "rejected windows are never tracked")
    }

    private static func verifyMultiWindowIndependence() {
        let center = NotificationCenter()
        let controller = WindowAlwaysOnTopController(notificationCenter: center)
        let windowA = makeMainWindow(10)
        let windowB = makeMainWindow(11)
        defer {
            windowA.close()
            windowB.close()
            controller.stop()
        }

        check(controller.toggle(windowA), "Window A pins successfully")
        check(windowA.level == .floating && controller.isFloating(windowA), "Window A floats")
        check(windowB.level == .normal && !controller.isFloating(windowB), "Window B remains normal")
        check(
            controller.targetWindow(keyWindow: windowA, mainWindow: windowB) === windowA
                && controller.isFloating(controller.targetWindow(keyWindow: windowA, mainWindow: windowB)),
            "focusing Window A reports pinned state"
        )
        check(
            controller.targetWindow(keyWindow: windowB, mainWindow: windowA) === windowB
                && !controller.isFloating(controller.targetWindow(keyWindow: windowB, mainWindow: windowA)),
            "switching focus to Window B reports unpinned state"
        )

        check(controller.toggle(windowB), "Window B pins independently")
        check(windowA.level == .floating && windowB.level == .floating, "both windows can float simultaneously")
        check(controller.trackedWindowCount == 2, "both windows tracked independently")

        check(controller.toggle(windowA), "unpinning Window A leaves Window B unaffected")
        check(windowA.level == .normal && windowB.level == .floating, "Window B stays floating after Window A unpins")
        check(controller.trackedWindowCount == 1, "only Window B remains tracked")
    }

    private static func verifyChildWindowLevelCoordination() {
        let center = NotificationCenter()
        let controller = WindowAlwaysOnTopController(notificationCenter: center)
        let host = makeMainWindow(20)
        let attachedWhileFloating = makePanel(identifier: "quick-launch-fixture")
        let attachedBeforeFloating = makePanel(identifier: "agent-history-fixture")
        let transientPopup = makePanel(identifier: "popup-fixture")
        defer {
            AppWindowPresentation.hideChild(attachedWhileFloating)
            AppWindowPresentation.hideChild(attachedBeforeFloating)
            host.removeChildWindow(transientPopup)
            attachedWhileFloating.close()
            attachedBeforeFloating.close()
            transientPopup.close()
            host.close()
            controller.stop()
        }

        // 1. Attaching a child panel to an already-floating host inherits `.floating`.
        check(controller.setAlwaysOnTop(true, for: host), "host becomes floating")
        attachedWhileFloating.isFloatingPanel = true
        AppWindowPresentation.attach(attachedWhileFloating, to: host, placement: .topCentered(48))
        attachedWhileFloating.orderFront(nil)
        check(attachedWhileFloating.parent === host, "panel attaches to floating host")
        check(!attachedWhileFloating.isFloatingPanel, "NSPanel clears isFloatingPanel before matching host level")
        check(
            attachedWhileFloating.level == .floating,
            "child panel attached to a floating host stays at .floating level"
        )
        AppWindowPresentation.hideChild(attachedWhileFloating)
        check(
            attachedWhileFloating.parent == nil && attachedWhileFloating.level == .normal,
            "hiding child detaches it and resets level to .normal"
        )

        // 2. Toggling a host that already has an attached child panel synchronizes the child level.
        check(controller.setAlwaysOnTop(false, for: host), "host returns to .normal")
        AppWindowPresentation.attach(attachedBeforeFloating, to: host, placement: .centered)
        attachedBeforeFloating.orderFront(nil)
        check(attachedBeforeFloating.level == .normal, "child starts at .normal on normal host")
        check(
            controller.targetWindow(keyWindow: attachedBeforeFloating, mainWindow: host) === host,
            "focusing an attached non-sheet child panel resolves its main host window"
        )

        host.addChildWindow(transientPopup, ordered: .above)
        transientPopup.level = .popUpMenu
        transientPopup.orderFront(nil)

        check(controller.toggle(host), "toggling host on floats both host and attached child panel")
        check(host.level == .floating && attachedBeforeFloating.level == .floating, "existing child upgrades to .floating")
        check(transientPopup.level == .popUpMenu, "higher-level transient child stays at .popUpMenu")

        check(controller.toggle(host), "toggling host off restores both host and attached child panel")
        check(host.level == .normal && attachedBeforeFloating.level == .normal, "existing child returns to .normal")
        check(transientPopup.level == .popUpMenu, "higher-level transient child is not lowered when host unpins")
    }

    private static func verifyFullScreenSuspendAndRestore() {
        let center = NotificationCenter()
        let controller = WindowAlwaysOnTopController(notificationCenter: center)
        let pinnedHost = makeMainWindow(30)
        let child = makePanel(identifier: "command-history-fixture")
        let normalHost = makeMainWindow(31)
        let styleMaskFullScreenHost = makeMainWindow(32)
        defer {
            AppWindowPresentation.hideChild(child)
            child.close()
            pinnedHost.close()
            normalHost.close()
            styleMaskFullScreenHost.close()
            controller.stop()
        }

        // Pinned window + child panel entering and exiting full screen via notifications.
        check(controller.setAlwaysOnTop(true, for: pinnedHost), "pin host before full screen")
        AppWindowPresentation.attach(child, to: pinnedHost, placement: .centered)
        child.orderFront(nil)
        check(pinnedHost.level == .floating && child.level == .floating, "host and child float before full screen")

        center.post(name: NSWindow.willEnterFullScreenNotification, object: pinnedHost)
        check(pinnedHost.level == .normal && child.level == .normal, "entering full screen suspends host and child to .normal")
        check(controller.isInFullScreen(pinnedHost), "window reports in full screen after willEnterFullScreen")
        check(controller.isPinned(pinnedHost) && !controller.isFloating(pinnedHost), "pin intent remembered while floating suspended")
        check(!controller.canToggle(pinnedHost) && !controller.toggle(pinnedHost), "toggling is disabled while entering full screen")

        center.post(name: NSWindow.didEnterFullScreenNotification, object: pinnedHost)
        check(pinnedHost.level == .normal && !controller.canToggle(pinnedHost), "remains suspended after didEnterFullScreen")

        center.post(name: NSWindow.didExitFullScreenNotification, object: pinnedHost)
        check(!controller.isInFullScreen(pinnedHost), "exiting full screen clears suspension")
        check(pinnedHost.level == .floating && child.level == .floating, "exiting full screen restores host and child to .floating")
        check(controller.isFloating(pinnedHost) && controller.canToggle(pinnedHost), "exiting full screen re-enables toggling")

        // Failed full-screen entry also restores floating immediately.
        center.post(name: NSWindow.willEnterFullScreenNotification, object: pinnedHost)
        check(pinnedHost.level == .normal && !controller.isFloating(pinnedHost), "suspended during failed full screen attempt")
        controller.handleFullScreenEntryFailed(for: pinnedHost)
        check(pinnedHost.level == .floating && child.level == .floating, "failed full screen entry restores floating")
        check(controller.canToggle(pinnedHost), "failed full screen entry re-enables toggling")

        // Unpinned window entering & exiting full screen never floats and leaves no stale state.
        center.post(name: NSWindow.willEnterFullScreenNotification, object: normalHost)
        check(!controller.canToggle(normalHost) && normalHost.level == .normal, "unpinned full-screen window disables toggle")
        center.post(name: NSWindow.didExitFullScreenNotification, object: normalHost)
        check(
            controller.canToggle(normalHost) && normalHost.level == .normal && !controller.isPinned(normalHost),
            "unpinned window stays normal after exiting full screen"
        )

        // Window already reporting `.fullScreen` in styleMask is rejected even without prior notifications.
        styleMaskFullScreenHost.simulatedFullScreen = true
        check(controller.isInFullScreen(styleMaskFullScreenHost), "styleMask .fullScreen is detected")
        check(
            !controller.canToggle(styleMaskFullScreenHost) && !controller.toggle(styleMaskFullScreenHost),
            "window with .fullScreen styleMask cannot toggle"
        )
        check(styleMaskFullScreenHost.level == .normal, "styleMask .fullScreen window stays .normal")
        styleMaskFullScreenHost.simulatedFullScreen = false
    }

    private static func verifyCloseAndDeallocationCleanup() {
        // 1. Explicit window close via NSWindow.willCloseNotification on NotificationCenter.default.
        let controller = WindowAlwaysOnTopController(notificationCenter: .default)
        defer { controller.stop() }
        let closingWindow = makeMainWindow(40)
        check(controller.toggle(closingWindow), "pin window before close")
        check(controller.trackedWindowCount == 1, "tracked count is 1 before close")
        closingWindow.close()
        check(controller.trackedWindowCount == 0, "closing window immediately removes tracked entry")
        check(!controller.isPinned(closingWindow) && closingWindow.level == .normal, "closed window resets to normal")

        // 2. Deallocation without close notification never leaks or retains the window.
        weak var weakWindow: NSWindow?
        autoreleasepool {
            let ephemeral = OffscreenWindow(
                contentRect: NSRect(x: -100_000, y: -100_000, width: 400, height: 300),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            ephemeral.isReleasedWhenClosed = false
            ephemeral.identifier = NSUserInterfaceItemIdentifier("main-AppWindow-41")
            weakWindow = ephemeral
            check(controller.toggle(ephemeral), "pin ephemeral window")
            check(controller.trackedWindowCount == 1, "ephemeral window tracked while alive")
        }
        check(weakWindow == nil, "controller does not retain pinned windows")
        check(controller.trackedWindowCount == 0, "deallocated window entry is pruned cleanly")
    }

    private static func verifyMenuStateAndDisabledCommandGating() {
        let settings = AppSettings.shared
        settings.setCommandEnabled(true, for: .toggleWindowAlwaysOnTop)
        _ = settings.setCommandShortcut(nil, for: .toggleWindowAlwaysOnTop)

        let center = NotificationCenter()
        let controller = WindowAlwaysOnTopController(notificationCenter: center)
        let windowA = makeMainWindow(50)
        let windowB = makeMainWindow(51)
        let settingsWindow = makeAuxWindow(identifier: "settings")
        defer {
            settings.setCommandEnabled(true, for: .toggleWindowAlwaysOnTop)
            _ = settings.setCommandShortcut(nil, for: .toggleWindowAlwaysOnTop)
            settingsWindow.close()
            windowB.close()
            windowA.close()
            controller.stop()
        }

        var activeKey: NSWindow? = windowA
        var activeMain: NSWindow? = windowA
        let validator = MenuItemValidator(
            controller: controller,
            keyWindowProvider: { activeKey },
            mainWindowProvider: { activeMain }
        )
        let item = validator.makeMenuItem()

        check(validator.validateMenuItem(item), "menu item enabled for active main window")
        check(item.state == .off && item.keyEquivalent.isEmpty, "menu item starts unchecked with no default shortcut")

        // Bind a custom shortcut and verify it applies to the menu item.
        let customShortcut = CommandShortcut(character: "t", modifiers: [.command, .control, .option])
        check(
            settings.setCommandShortcut(customShortcut, for: .toggleWindowAlwaysOnTop) == nil,
            "user can bind a custom shortcut in Settings"
        )
        check(validator.validateMenuItem(item), "menu item remains enabled with custom shortcut")
        check(
            item.keyEquivalent == "t" && item.keyEquivalentModifierMask == [.command, .control, .option],
            "custom shortcut applies to Window menu item"
        )

        // Trigger the menu action to pin Window A.
        _ = NSApp.sendAction(item.action!, to: item.target, from: item)
        check(windowA.level == .floating && item.state == .on, "menu action pins Window A and sets checkmark .on")

        // Switching focus to Window B updates checkmark to .off while Window A stays pinned.
        activeKey = windowB
        activeMain = windowB
        check(validator.validateMenuItem(item) && item.state == .off, "switching focus to Window B shows .off")

        // Switching focus to Settings disables the item and clears checkmark.
        activeKey = settingsWindow
        activeMain = settingsWindow
        check(!validator.validateMenuItem(item) && item.state == .off, "focusing Settings disables menu item")

        // No active window disables the item.
        activeKey = nil
        activeMain = nil
        check(!validator.validateMenuItem(item) && item.state == .off, "no active window disables menu item")

        // Return focus to pinned Window A, then disable command in Settings.
        activeKey = windowA
        activeMain = windowA
        check(validator.validateMenuItem(item) && item.state == .on, "returning focus to Window A restores .on")

        settings.setCommandEnabled(false, for: .toggleWindowAlwaysOnTop)
        check(!validator.validateMenuItem(item), "disabling command in Settings disables Window menu item")
        check(!controller.canToggle(windowA), "disabling command in Settings gates controller.canToggle")
        check(!controller.toggle(windowA) && windowA.level == .floating, "disabling command blocks toggling Window A")
        check(!controller.setAlwaysOnTop(true, for: windowB) && windowB.level == .normal, "disabling command blocks pinning Window B")
        check(item.keyEquivalent.isEmpty, "disabling command clears active menu shortcut")

        // Re-enabling restores control and unpins cleanly.
        settings.setCommandEnabled(true, for: .toggleWindowAlwaysOnTop)
        check(validator.validateMenuItem(item) && item.state == .on, "re-enabling command restores enabled menu item")
        _ = NSApp.sendAction(item.action!, to: item.target, from: item)
        check(windowA.level == .normal && item.state == .off, "re-enabled menu item unpins Window A cleanly")
    }

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            print("FAIL \(message)")
        }
    }
}
