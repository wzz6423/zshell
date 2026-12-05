import AppKit
import Carbon
@testable import zshell

@main @MainActor struct SecureKeyboardEntrySurfaceTests {
    private static var checks = 0
    private static var previousApplication: NSRunningApplication?
    private static var applicationDelegate: ZshellApplicationDelegate?
    private static var terminationObservation: NSObjectProtocol?
    private static var workspaceController: ZshellWorkspaceWindowController?

    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        try! String(ProcessInfo.processInfo.processIdentifier).write(
            to: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("probe.pid"), atomically: true, encoding: .utf8)
        let app = NSApplication.shared
        previousApplication = NSWorkspace.shared.frontmostApplication
        app.setActivationPolicy(CommandLine.arguments.contains("--menu-failures-only") ? .prohibited : .regular)
        app.finishLaunching()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated { run() }
        }
        app.run()
    }

    private static func run() {
        setbuf(stdout, nil)
        AppLocalization.apply(.english)
        if CommandLine.arguments.contains("--menu-failures-only") {
            verifyMenuReleaseRetry()
            print("Secure Keyboard Entry: \(checks) AppKit menu failure checks passed")
            exit(0)
        }
        AppSettings.shared.terminalBackend = TerminalBackend(rawValue: CommandLine.arguments[1])!
        AppSettings.shared.preserveTerminalSessions = false
        AppSettings.shared.restoreTerminalHistory = false
        let session = TerminalSession(
            commandArguments: ["/bin/cat"], allowsPersistence: false,
            usesConfiguredStartupCommand: false, usesConfiguredInitializationCommand: false)
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 640, height: 360),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: window.contentLayoutRect)
        window.contentView = root
        session.surface.frame = NSRect(x: 0, y: 40, width: 640, height: 320)
        root.addSubview(session.surface)
        let field = NSTextField(frame: NSRect(x: 10, y: 5, width: 300, height: 25))
        root.addSubview(field)
        session.surface.setSurfaceVisible(true)
        let controller = SecureKeyboardEntryController.shared
        controller.start()
        AppMenuController.shared.install()
        let application = NSApp.mainMenu!.items.first!.submenu!
        let item = application.items.first { $0.identifier?.rawValue == "secure-keyboard-entry" }!
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(session.surface)
        let activationDeadline = Date().addingTimeInterval(CommandLine.arguments.contains("--wait-for-activation") ? 50 : 5)
        while (!window.isKeyWindow || !NSApp.isActive), Date() < activationDeadline { pump(0.05) }
        check(
            window.isKeyWindow && NSApp.isActive && SecureKeyboardEntryController.terminalHasFocus(),
            "real key terminal is eligible (key=\(window.isKeyWindow), active=\(NSApp.isActive), responder=\(String(describing: window.firstResponder)))"
        )
        check(!controller.isActive && item.state == .off, "protection starts disabled")
        NSApp.sendAction(item.action!, to: item.target, from: item)
        check(controller.isActive && IsSecureEventInputEnabled(), "native menu enables real secure input")
        window.makeFirstResponder(field)
        pump(0.05)
        check(!controller.isActive && controller.isRequested, "terminal-to-field focus releases secure input")
        AppMenuController.shared.refresh()
        check(item.state == .mixed && item.toolTip?.contains("paused") == true, "menu shows paused request")
        window.makeFirstResponder(session.surface)
        pump(0.05)
        check(controller.isActive, "returning from editor field restores protection")

        let secondSession = TerminalSession(
            commandArguments: ["/bin/cat"], allowsPersistence: false,
            usesConfiguredStartupCommand: false, usesConfiguredInitializationCommand: false)
        let secondWindow = NSWindow(
            contentRect: NSRect(x: 150, y: 150, width: 640, height: 360),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        secondWindow.isReleasedWhenClosed = false
        secondWindow.contentView = secondSession.surface
        secondSession.surface.setSurfaceVisible(true)
        secondWindow.makeFirstResponder(secondSession.surface)
        for target in [secondWindow, window, secondWindow, window] {
            target.makeKeyAndOrderFront(nil)
            wait("pre-focused terminal remains protected across workspace windows") {
                target.isKeyWindow && controller.isActive && SecureKeyboardEntryController.terminalHasFocus()
            }
        }
        secondSession.surface.removeFromSuperview()
        pump(0.05)
        check(
            controller.isActive && window.firstResponder === session.surface,
            "closing a background terminal that retains firstResponder cannot release the key terminal's hold")
        secondSession.terminate()
        secondWindow.close()

        let settings = SettingsWindowController.shared
        settings.show(category: .terminal)
        pump(0.05)
        check(settings.window?.isKeyWindow == true && !controller.isActive, "actual settings window releases terminal's secure-input hold")
        settings.close()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(session.surface)
        pump(0.05)
        check(controller.isActive, "terminal key window restores protection")
        previousApplication?.activate(options: [])
        let inactiveDeadline = Date().addingTimeInterval(5)
        while NSApp.isActive, Date() < inactiveDeadline { pump(0.05) }
        check(
            !controller.isActive && !NSApp.isActive,
            "application deactivation releases protection (active=\(NSApp.isActive), protected=\(controller.isActive), key=\(String(describing: NSApp.keyWindow)), frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"))"
        )

        AppSettings.shared.quickTerminalMode = .fresh
        AppSettings.shared.quickTerminalEnabled = true
        AppSettings.shared.terminalStartupProgram = "/bin/cat"
        let overlay = GlobalTerminalOverlay.shared
        overlay.toggle()
        pump(0.3)
        let quickSession = overlay.focusedPromptQueueSession!
        let panel = quickSession.surface.window!
        check(
            NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid()
                && panel.isKeyWindow && panel.styleMask.contains(.nonactivatingPanel)
                && panel.firstResponder === quickSession.surface && SecureKeyboardEntryController.terminalHasFocus()
                && controller.isActive && IsSecureEventInputEnabled(),
            "actual Quick Terminal protects its keyboard focus while another application is active (active=\(NSApp.isActive), key=\(panel.isKeyWindow), nonactivating=\(panel.styleMask.contains(.nonactivatingPanel)), protected=\(controller.isActive), responder=\(String(describing: panel.firstResponder)), frontmost=\(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "nil"))"
        )
        panel.makeFirstResponder(nil)
        pump(0.05)
        check(!controller.isActive, "nonactivating panel without terminal responder releases")
        panel.makeFirstResponder(quickSession.surface)
        pump(0.05)
        check(controller.isActive, "nonactivating panel can reacquire")
        overlay.toggle()
        pump(0.1)
        check(!controller.isActive && overlay.focusedPromptQueueSession == nil, "hiding actual Quick Terminal releases protection")
        overlay.toggle()
        pump(0.2)
        check(controller.isActive, "reopening actual Quick Terminal restores protection")
        overlay.toggle()
        pump(0.1)
        verifyWorkspace()

        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            AppMenuController.shared.refresh()
            check(item.title == String(localized: "Secure Keyboard Entry"), "menu refreshes for \(language.rawValue)")
        }
        session.terminate()
        window.close()
        verifyMenuReleaseRetry()
        overlay.toggle()
        pump(0.2)
        check(controller.isActive && IsSecureEventInputEnabled(), "application quit starts with an owned Carbon hold")
        applicationDelegate = ZshellApplicationDelegate()
        NSApp.delegate = applicationDelegate
        terminationObservation = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: NSApp, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                check(!controller.isActive && !controller.isRequested, "real application delegate releases protection before termination")
                print("Secure Keyboard Entry: \(checks) real AppKit/Carbon checks passed (\(CommandLine.arguments[1]))")
            }
        }
        Timer.scheduledTimer(withTimeInterval: 20, repeats: false) { _ in
            MainActor.assumeIsolated { check(false, "real application termination completes") }
        }
        NSApp.terminate(nil)
    }

    private static func verifyWorkspace() {
        let controller = SecureKeyboardEntryController.shared
        let workspace = ZshellWorkspaceWindowController(number: 99)
        workspaceController = workspace
        let window = workspace.window!
        workspace.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        let project = workspace.manager.selectedProject!
        let session = project.selectedSession!
        let terminalTab = project.selectedTabID
        wait("actual workspace mounts terminal") { session.surface.window === window }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(session.surface)
        wait("actual workspace terminal acquires protection") {
            NSApp.keyWindow === window && window.isKeyWindow && NSApp.isActive
                && window.firstResponder === session.surface
                && controller.isActive && SecureKeyboardEntryController.terminalHasFocus()
        }
        check(
            TerminalCopyModeController.shared.canOpen(in: workspace.manager),
            "actual workspace Copy Mode is available (sourceWindow=\(session.surface.window === window), key=\(NSApp.keyWindow === window), visible=\(window.isVisible), sheet=\(String(describing: window.attachedSheet)), hidden=\(session.surface.isHiddenOrHasHiddenAncestor))"
        )
        TerminalCopyModeController.shared.open(from: session.surface)
        check(TerminalCopyModeController.isPresented(in: window) && !controller.isActive, "actual Copy Mode releases terminal protection")
        window.firstResponder?.cancelOperation(nil)
        pump(0.1)
        check(controller.isActive, "closing Copy Mode restores terminal protection")
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("inspection.txt")
        try! "Secure keyboard input workspace check\n".write(to: file, atomically: true, encoding: .utf8)
        workspace.manager.openFile(file.path)
        wait("actual workspace mounts source editor") {
            window.contentView.map { descendants($0).contains { $0 is FocusReportingTextView } } == true
        }
        let editor = descendants(window.contentView!).first { $0 is FocusReportingTextView }!
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(editor)
        wait("actual workspace source editor releases terminal protection") {
            window.isKeyWindow && NSApp.isActive && window.firstResponder === editor && !controller.isActive
        }
        project.selectedTabID = terminalTab
        pump(0.2)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window.makeFirstResponder(session.surface)
        wait("returning from actual workspace source editor restores protection") {
            NSApp.keyWindow === window && window.isKeyWindow && NSApp.isActive
                && window.firstResponder === session.surface
                && controller.isActive && SecureKeyboardEntryController.terminalHasFocus()
        }
        window.orderOut(nil)
        pump(0.1)
    }

    private static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    private static func wait(_ message: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { pump(0.05) }
        check(condition(), message)
    }

    private static func verifyMenuReleaseRetry() {
        var enables = 0
        var disables = 0
        var failRelease = true
        let controller = SecureKeyboardEntryController(
            events: .init(
                enable: {
                    enables += 1; return noErr
                },
                disable: {
                    disables += 1; return failRelease ? -50 : noErr
                }),
            hasTerminalFocus: { true })
        controller.start()
        controller.setRequested(true)
        let item = controller.menuItem()
        let closeReleaseAlert = Timer(timeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.stopModal(withCode: .cancel) }
        }
        RunLoop.main.add(closeReleaseAlert, forMode: .modalPanel)
        NSApp.sendAction(item.action!, to: item.target, from: item)
        check(
            controller.isActive && !controller.isRequested && item.state == .on, "failed close keeps checked ownership and pending release")
        let previousDisables = disables
        failRelease = false
        NSApp.sendAction(item.action!, to: item.target, from: item)
        check(
            !controller.isActive && !controller.isRequested && item.state == .off && enables == 1 && disables == previousDisables + 1,
            "clicking the checked item again retries closing instead of requesting another hold")
        controller.stop()

        var failEnable = true
        var enableAttempts = 0
        let enabling = SecureKeyboardEntryController(
            events: .init(
                enable: {
                    enableAttempts += 1; return failEnable ? -50 : noErr
                },
                disable: { noErr }),
            hasTerminalFocus: { true })
        enabling.start()
        let enableItem = enabling.menuItem()
        let closeEnableAlert = Timer(timeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated { NSApp.stopModal(withCode: .cancel) }
        }
        RunLoop.main.add(closeEnableAlert, forMode: .modalPanel)
        NSApp.sendAction(enableItem.action!, to: enableItem.target, from: enableItem)
        check(!enabling.isActive && enabling.isRequested && enableItem.state == .off, "failed enable remains visibly off")
        failEnable = false
        let previousAttempts = enableAttempts
        NSApp.sendAction(enableItem.action!, to: enableItem.target, from: enableItem)
        check(
            enabling.isActive && enabling.isRequested && enableItem.state == .on && enableAttempts == previousAttempts + 1,
            "clicking the unchecked item retries enabling instead of cancelling a failed request")
        enabling.stop()
    }

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        guard condition else {
            fputs(
                "Secure Keyboard Entry state: active=\(NSApp.isActive), key=\(String(describing: NSApp.keyWindow)), responder=\(String(describing: NSApp.keyWindow?.firstResponder)), protected=\(SecureKeyboardEntryController.shared.isActive)\n",
                stderr)
            SecureKeyboardEntryController.shared.stop()
            fputs("Secure Keyboard Entry surface failed: \(message)\n", stderr)
            exit(1)
        }
        print("PASS \(message)")
    }

    private static func pump(_ interval: TimeInterval) {
        let deadline = Date().addingTimeInterval(interval)
        while Date() < deadline {
            if let event = NSApp.nextEvent(matching: .any, until: Date().addingTimeInterval(0.005), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
    }
}
