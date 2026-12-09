import AppKit
import Carbon

@main @MainActor struct SecureKeyboardEntryTests {
    private static var checks = 0

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        precondition(condition, message)
    }

    static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        var focused = true
        var enables = 0
        var disables = 0
        var enableResult: OSStatus = noErr
        var disableResult: OSStatus = noErr
        let controller = SecureKeyboardEntryController(
            events: .init(
                enable: {
                    enables += 1; return enableResult
                },
                disable: {
                    disables += 1; return disableResult
                }),
            hasTerminalFocus: { focused })
        controller.start()
        check(!controller.isActive && enables == 0, "startup is opt-in")
        controller.setRequested(true)
        check(controller.isRequested && controller.isActive && enables == 1, "explicit request protects focused terminal")
        controller.terminalDidResignFocus(NSView())
        check(controller.isActive && disables == 0, "unrelated surface cannot release the focused terminal's hold")
        let menu = controller.menuItem()
        check(menu.state == .on && menu.identifier?.rawValue == "secure-keyboard-entry", "menu reflects actual ownership")
        for _ in 0 ..< 5 { controller.refresh() }
        controller.start()
        check(enables == 1, "duplicate focus and startup reports do not increment Carbon's count")
        focused = false
        controller.refresh()
        check(!controller.isActive && controller.isRequested && disables == 1, "losing terminal focus releases its own hold")
        _ = controller.validateMenuItem(menu)
        check(menu.state == .mixed && menu.toolTip?.contains("paused") == true, "paused request is distinguishable from active protection")
        focused = true
        controller.refresh()
        check(controller.isActive && enables == 2, "returning to terminal reacquires once")
        focused = false
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        check(!controller.isActive && disables == 2, "application deactivation releases")
        focused = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: nil)
        check(controller.isActive && enables == 3, "key window change reapplies requested protection")
        controller.stop()
        check(!controller.isRequested && !controller.isActive && disables == 3, "shutdown releases its own hold")
        controller.stop()
        controller.refresh()
        check(disables == 3 && enables == 3, "repeated shutdown never releases another owner's hold")

        controller.start()
        enableResult = -50
        controller.setRequested(true)
        _ = controller.validateMenuItem(menu)
        check(!controller.isActive && controller.lastError == -50 && menu.state == .off, "failed enable never claims protection")
        check(menu.toolTip?.contains("-50") == true, "enable error remains inspectable")
        controller.setRequested(false)
        check(controller.lastError == nil && disables == 3, "cancelling failed request does not disable an unowned hold")
        enableResult = noErr
        controller.setRequested(true)
        disableResult = -50
        controller.setRequested(false)
        _ = controller.validateMenuItem(menu)
        check(controller.isActive && controller.lastError == -50 && menu.state == .on, "failed release retains truthful ownership")
        let before = enables
        controller.setRequested(true)
        check(enables == before && controller.isActive, "re-enabling after failed release never acquires twice")
        disableResult = noErr
        controller.stop()
        check(!controller.isActive && controller.lastError == nil, "successful shutdown retry releases retained ownership")

        controller.start()
        controller.setRequested(true)
        disableResult = -50
        focused = false
        controller.setRequested(false)
        let beforeRetry = disables
        check(controller.isActive && controller.lastError == -50, "failed release schedules an automatic retry")
        disableResult = noErr
        let retryDeadline = Date().addingTimeInterval(1.2)
        while Date() < retryDeadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        check(
            !controller.isActive && controller.lastError == nil && disables == beforeRetry + 1,
            "timer alone releases the retained hold once")
        let settledDeadline = Date().addingTimeInterval(1.2)
        while Date() < settledDeadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        check(disables == beforeRetry + 1, "successful timer release never repeats")
        controller.stop()

        var disposed = 0
        var transient: SecureKeyboardEntryController? = SecureKeyboardEntryController(
            events: .init(
                enable: { noErr },
                disable: {
                    disposed += 1; return noErr
                }),
            hasTerminalFocus: { true })
        transient?.start()
        transient?.setRequested(true)
        transient = nil
        check(disposed == 1, "deinit balances an owned enable")

        let gated = SecureKeyboardEntryController(events: .init(enable: { noErr }, disable: { noErr }), hasTerminalFocus: { true })
        gated.start()
        gated.setRequested(true)
        let settings = AppSettings.shared
        let gatedMenu = gated.menuItem()
        settings.commandShortcuts[.secureKeyboardEntry] = CommandShortcut(character: "s", modifiers: [.command, .control])
        _ = gated.validateMenuItem(gatedMenu)
        check(gatedMenu.keyEquivalent == "s", "secure-input menu uses the configured shortcut")
        settings.disabledCommands.insert(.secureKeyboardEntry)
        _ = gated.validateMenuItem(gatedMenu)
        check(
            gated.isRequested && gated.isActive && gatedMenu.keyEquivalent.isEmpty,
            "disabling the command preserves the requested protection without consuming its shortcut")
        check(gated.validateMenuItem(gatedMenu), "active secure input keeps its release action available")
        _ = gated.perform(gatedMenu.action!, with: gatedMenu)
        check(!gated.isRequested && !gated.isActive, "the disabled command's menu still permits explicit release")
        gated.setRequested(true)
        check(!gated.isRequested && !gated.isActive, "disabled command cannot acquire secure input")
        settings.disabledCommands.remove(.secureKeyboardEntry)
        gated.stop()

        // A real Carbon hold proves that the production API closures link and
        // balance without assuming this process owns the global secure state.
        check(SecureKeyboardEntryController.Events.system.enable() == noErr, "real Carbon enable succeeds")
        check(IsSecureEventInputEnabled(), "system reports secure event input after enable")
        check(SecureKeyboardEntryController.Events.system.disable() == noErr, "real Carbon disable balances only our hold")
        print("Secure Keyboard Entry: \(checks) lifecycle, failure, ownership and Carbon checks passed")
    }
}
