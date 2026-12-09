import AppKit
@testable import GhosttyTerminal
@testable import zshell

@MainActor
private final class FontZoomApplication: NSApplication {
    static let fixtureKeyMarker: Int64 = 0x5A53_5A4F_4F4D
    weak var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? {
        CommandLine.arguments.contains("--gui") ? super.keyWindow : fixtureWindow ?? super.keyWindow
    }

    override func sendEvent(_ event: NSEvent) {
        if [.keyDown, .keyUp, .flagsChanged].contains(event.type),
            event.cgEvent?.getIntegerValueField(.eventSourceUserData) != Self.fixtureKeyMarker
        {
            return
        }
        super.sendEvent(event)
    }
}

@main
@MainActor
struct TerminalFontZoomSurfaceTests {
    private static var lastInputContext: String?

    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        let app = FontZoomApplication.shared
        app.setActivationPolicy(CommandLine.arguments.contains("--gui") ? .regular : .prohibited)
        app.finishLaunching()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                do { try run(); exit(0) } catch { fputs("FAIL: \(error)\n", stderr); exit(1) }
            }
        }
        app.run()
    }

    private static func pump(_ duration: TimeInterval = 0.15) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    private static func check(_ condition: Bool, _ message: String, failureContext: String? = nil) throws {
        guard condition else {
            let context = (failureContext ?? lastInputContext).map { " (\($0))" } ?? ""
            throw NSError(domain: "\(message)\(context)", code: 1)
        }
        print("PASS \(CommandLine.arguments[1]): \(message)")
    }

    private static func run() throws {
        setbuf(stdout, nil)
        let app = FontZoomApplication.shared as! FontZoomApplication
        let gui = CommandLine.arguments.contains("--gui")
        let previousApplication = NSWorkspace.shared.frontmostApplication
        if !gui { QuickTerminalOffscreen.install() }
        defer { if gui { previousApplication?.activate(options: []) } }
        let root = URL(fileURLWithPath: CommandLine.arguments[2])
        try String(getpid()).write(to: root.appendingPathComponent("probe.pid"), atomically: true, encoding: .utf8)
        try check(
            AppSettings.configURL.resolvingSymlinksInPath().path.hasPrefix(root.resolvingSymlinksInPath().path),
            "settings use a private home")
        let settings = AppSettings.shared
        AppLocalization.apply(.english)
        settings.terminalBackend = TerminalBackend(rawValue: CommandLine.arguments[1])!
        settings.terminalStartupProgram = "/bin/cat"
        settings.browserAccessEnabled = false
        settings.preserveTerminalSessions = false
        settings.quickTerminalEnabled = false
        settings.fontFamily = "Menlo"
        settings.fontSize = 13
        settings.cursorBlinking = false
        settings.automaticallyApplyTerminalProfiles = false
        AppMenuController.shared.install()
        let manager = TerminalManager()
        manager.projects.forEach { manager.close($0) }
        let project = Project(fallbackName: "Font zoom fixture", manager: manager, createInitialSession: false)
        project.customDirectory = root.path
        manager.projects.append(project)
        manager.selectedProjectID = project.id
        let session = project.newSession(commandArguments: ["/bin/cat"])!
        let surface = session.surface
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 150, width: 900, height: 420),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "Terminal font zoom: \(settings.terminalBackend.displayName)"
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        app.fixtureWindow = window
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 420))
        window.contentView = content
        surface.frame = content.bounds
        surface.autoresizingMask = [.width, .height]
        content.addSubview(surface)
        window.makeKeyAndOrderFront(nil)
        if gui { NSApp.activate(ignoringOtherApps: true) }
        window.makeFirstResponder(surface)
        surface.setSurfaceVisible(true)
        if let ghostty = surface as? ZshellTerminalView, !gui { ghostty.core.onMouseShapeChange = { _ in } }
        defer {
            GlobalTerminalOverlay.shared.stop()
            manager.windowClosed()
            pump(0.3)
            window.contentView = nil
            window.close()
            app.fixtureWindow = nil
        }
        pump(1)
        surface.sendText("ZOOM_READY 中文\n")
        pump(0.5)
        func snapshot() throws -> TerminalViewportSnapshot {
            guard let value = surface.readVisibleSnapshot() else { throw NSError(domain: "missing live snapshot", code: 1) }
            return value
        }
        func focusState(_ makeFirstResponderAccepted: Bool? = nil) -> String {
            let responder = window.firstResponder.map { String(reflecting: type(of: $0)) } ?? "nil"
            let keyWindow = NSApp.keyWindow?.title ?? "nil"
            let modalWindow = NSApp.modalWindow?.title ?? "nil"
            let sheet = window.attachedSheet?.title ?? "nil"
            let accepted = makeFirstResponderAccepted.map { $0 ? "true" : "false" } ?? "not requested"
            return "active=\(NSApp.isActive), keyWindow=\(keyWindow), appKeyIsFixture=\(NSApp.keyWindow === window), "
                + "fixtureKey=\(window.isKeyWindow), "
                + "visible=\(window.isVisible), responder=\(responder), surfaceFocused=\(window.firstResponder === surface), "
                + "surfaceMounted=\(surface.window === window), modal=\(modalWindow), sheet=\(sheet), "
                + "commandsBlocked=\(surface.commandRouting.blocksCommands), makeFirstResponderAccepted=\(accepted)"
        }
        func activateFixtureWindow() throws {
            let responder = window.firstResponder
            if gui {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
            let deadline = Date().addingTimeInterval(1)
            while Date() < deadline {
                let appWindowIsKey = !gui || (NSApp.isActive && NSApp.keyWindow === window && window.isKeyWindow)
                if appWindowIsKey, window.firstResponder === responder {
                    return
                }
                pump(0.05)
            }
            throw NSError(domain: "fixture window not ready for keyboard input (\(focusState()))", code: 1)
        }
        func focusTerminalForCommand(_ command: AppCommand) throws {
            let accepted = window.makeFirstResponder(surface)
            try activateFixtureWindow()
            guard accepted, window.firstResponder === surface, surface.window === window,
                NSApp.modalWindow == nil, window.attachedSheet == nil,
                !surface.commandRouting.blocksCommands
            else {
                throw NSError(
                    domain: "terminal focus not ready for \(command.rawValue) (\(focusState(accepted)), "
                        + "commandEnabled=\(settings.isCommandEnabled(command)))", code: 1)
            }
        }
        func invoke(_ command: AppCommand) throws {
            try focusTerminalForCommand(command)
            guard let terminal = AppMenuController.submenu(.terminal, in: NSApp.mainMenu!),
                let item = terminal.items.first(where: { $0.title == command.title }), let action = item.action,
                let validator = item.target as? NSMenuItemValidation
            else { throw NSError(domain: "missing native font command", code: 1) }
            try check(
                validator.validateMenuItem(item), "native menu admits \(command.rawValue)",
                failureContext: "\(focusState()), commandEnabled=\(settings.isCommandEnabled(command))")
            try check(NSApp.sendAction(action, to: item.target, from: item), "native menu executes \(command.rawValue)")
            pump()
        }
        func press(_ shortcut: CommandShortcut, code: UInt16) throws {
            try activateFixtureWindow()
            let before = surface.fontZoom.adjustment
            let beforeFocus = focusState()
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: shortcut.modifiers,
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, characters: String(shortcut.character), charactersIgnoringModifiers: String(shortcut.character),
                    isARepeat: false, keyCode: code)!
                let native = event.cgEvent!
                native.setIntegerValueField(.eventSourceUserData, value: FontZoomApplication.fixtureKeyMarker)
                NSApp.postEvent(NSEvent(cgEvent: native)!, atStart: false)
            }
            pump(0.4)
            lastInputContext =
                "lastKey=\(shortcut.displayString), code=\(code), before=\(before), "
                + "after=\(surface.fontZoom.adjustment), beforeFocus=[\(beforeFocus)], afterFocus=[\(focusState())]"
        }
        try activateFixtureWindow()
        if gui {
            try check(
                NSApp.isActive && NSApp.keyWindow === window, "real foreground window owns command routing",
                failureContext: focusState())
        }
        let baseline = try snapshot()
        try check(baseline.rows.contains { $0.text.contains("ZOOM_READY 中文") }, "real PTY output reaches the viewport")
        let config = settings.serializedConfig()
        try invoke(.increaseTerminalFontSize)
        let increased = try snapshot()
        print("GEOMETRY: \(baseline.cellSize), \(baseline.columns) columns -> \(increased.cellSize), \(increased.columns) columns")
        try check(
            increased.cellSize.height > baseline.cellSize.height && increased.columns <= baseline.columns,
            "increase changes native glyph geometry while respecting rounded cell widths")
        try check(settings.serializedConfig() == config && settings.fontSize == 13, "zoom never writes global settings")
        try press(AppCommand.decreaseTerminalFontSize.defaultShortcut!, code: 27)
        try check(surface.fontZoom.adjustment == 0, "posted default decrease passes through the application and surface")
        try press(AppCommand.increaseTerminalFontSize.defaultShortcut!, code: 24)
        try check(surface.fontZoom.adjustment == 1, "posted default increase passes through the application and surface")
        try press(AppCommand.resetTerminalFontSize.defaultShortcut!, code: 29)
        try check(surface.fontZoom.adjustment == 0, "posted default reset passes through the application and surface")
        try invoke(.increaseTerminalFontSize)
        settings.theme = .dark
        session.applyTheme()
        pump()
        try check(
            try snapshot().cellSize == increased.cellSize && surface.fontZoom.adjustment == 1,
            "theme refresh retains temporary zoom")
        let profile = TerminalProfile(name: "Zoom base", appearance: .init(fontSize: 20))
        settings.terminalProfiles = [profile]
        session.selectTerminalProfile(.profile(profile.id))
        pump()
        try check(
            surface.fontZoom.size(basedOn: surface.profileAppearance.effectiveFontSize) == 21,
            "profile switch retains an independent point adjustment")
        try check(try snapshot().cellSize.width > increased.cellSize.width, "profile switch updates live rendering")
        try invoke(.resetTerminalFontSize)
        let profileSize = try snapshot().cellSize
        try check(
            surface.fontZoom.adjustment == 0 && surface.profileAppearance.effectiveFontSize == 20,
            "reset uses the current profile base")
        try invoke(.decreaseTerminalFontSize)
        try check(try snapshot().cellSize.width < profileSize.width, "decrease changes live glyph geometry")
        session.selectTerminalProfile(.original)
        pump()
        try check(
            surface.fontZoom.size(basedOn: surface.profileAppearance.effectiveFontSize) == 12,
            "original profile restores the global base without losing zoom")
        settings.fontSize = 15
        session.applyTheme()
        try invoke(.resetTerminalFontSize)
        try check(
            surface.fontZoom.size(basedOn: surface.profileAppearance.effectiveFontSize) == 15,
            "reset follows the latest global base")
        let custom = CommandShortcut(character: "j", modifiers: [.command, .option, .shift])
        try check(
            settings.setCommandShortcut(custom, for: .increaseTerminalFontSize) == nil,
            "font shortcut can be remapped")
        AppMenuController.shared.refresh()
        try press(custom, code: 38)
        try check(surface.fontZoom.adjustment == 1, "remapped shortcut changes only the current terminal")
        surface.isReadOnly = true
        try press(custom, code: 38)
        try check(surface.isReadOnly && surface.fontZoom.adjustment == 2, "read-only panes still permit display zoom")
        let blocking = surface.commandRouting.contextMenuItem()
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        try press(custom, code: 38)
        try press(AppCommand.decreaseTerminalFontSize.defaultShortcut!, code: 27)
        try press(AppCommand.resetTerminalFontSize.defaultShortcut!, code: 29)
        try check(surface.fontZoom.adjustment == 2, "blocked commands cannot zoom a read-only terminal through posted events")
        surface.isReadOnly = false
        try press(custom, code: 38)
        try check(surface.fontZoom.adjustment == 2, "blocking routes a remapped key to the terminal without zooming")
        NSApp.sendAction(blocking.action!, to: blocking.target, from: blocking)
        try press(custom, code: 38)
        try check(surface.fontZoom.adjustment == 3, "unblocking restores the posted remapped shortcut")
        let retainedCommand = PaletteCommand.terminalFontZoomCommands(for: manager).first!
        settings.setCommandEnabled(false, for: .increaseTerminalFontSize)
        AppMenuController.shared.refresh()
        let disabledItem = AppMenuController.submenu(.terminal, in: NSApp.mainMenu!)!.items.first {
            $0.identifier?.rawValue == AppCommand.increaseTerminalFontSize.rawValue
        }!
        try check(
            TerminalFontZoomController.commands.allSatisfy { $0.category == .terminal && $0.supportsShortcut },
            "font commands belong to the configurable terminal category")
        try check(
            !(disabledItem.target as! NSMenuItemValidation).validateMenuItem(disabledItem) && disabledItem.keyEquivalent.isEmpty,
            "disabling a font command removes its menu shortcut and availability")
        try check(
            !PaletteCommand.terminalFontZoomCommands(for: manager).contains { $0.id == AppCommand.increaseTerminalFontSize.rawValue },
            "disabled font command disappears from the palette")
        try press(custom, code: 38)
        retainedCommand.action()
        try check(surface.fontZoom.adjustment == 3, "disabled shortcut and retained palette action cannot change zoom")
        settings.setCommandEnabled(true, for: .increaseTerminalFontSize)
        AppMenuController.shared.refresh()
        try check(
            settings.resolvedCommandShortcut(for: .increaseTerminalFontSize) == custom,
            "re-enabling retains the user's recorded shortcut")
        settings.setCommandShortcut(nil, for: .increaseTerminalFontSize)
        AppMenuController.shared.refresh()
        try press(custom, code: 38)
        try check(
            surface.fontZoom.adjustment == 3 && disabledItem.keyEquivalent.isEmpty,
            "clearing the shortcut removes the event binding without disabling the command")
        try check(
            settings.restoreDefaultCommandShortcut(for: .increaseTerminalFontSize) == nil,
            "reset restores the default font shortcut")
        AppMenuController.shared.refresh()
        try press(AppCommand.increaseTerminalFontSize.defaultShortcut!, code: 24)
        try check(surface.fontZoom.adjustment == 4, "restored default shortcut reaches the terminal")
        settings.setCommandShortcut(custom, for: .increaseTerminalFontSize)
        AppMenuController.shared.refresh()
        let beforeParking = try snapshot().cellSize
        surface.setSurfaceVisible(false)
        pump()
        surface.setSurfaceVisible(true)
        pump()
        try check(try snapshot().cellSize == beforeParking, "park/unpark keeps the display adjustment")
        let firstPaneID = project.selectedTab!.focusedPaneID
        project.splitRight()
        guard case .session(let newSession)? = project.focusedContent else {
            throw NSError(domain: "missing split terminal", code: 1)
        }
        let newSurface = newSession.surface
        try check(newSurface !== surface && newSurface.fontZoom.adjustment == 0, "new split pane never inherits zoom")
        project.selectedTab!.focusedPaneID = firstPaneID
        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            AppMenuController.shared.refresh()
            let commands = PaletteCommand.terminalFontZoomCommands(for: manager)
            try check(
                commands.map(\.title) == TerminalFontZoomController.commands.map(\.title),
                "palette and menu titles share the \(language.rawValue) translations")
        }
        AppLocalization.apply(.english)
        let palette = PaletteCommand.terminalFontZoomCommands(for: manager)
        try check(palette.first?.shortcut == custom.displayString, "palette displays the configured shortcut")
        palette.last!.action()
        pump()
        try check(
            surface.fontZoom.adjustment == 0 && newSurface.fontZoom.adjustment == 0,
            "palette reset targets only its originating terminal")
        session.find.present()
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 30))
        content.addSubview(editor)
        window.makeFirstResponder(editor)
        try check(surface.window === window && session.find.isPresented, "terminal stays mounted with its find UI open")
        try press(custom, code: 38)
        try check(
            TerminalFontZoomController.focusedSurface == nil && surface.fontZoom.adjustment == 0,
            "editor focus cannot zoom the mounted terminal while find remains open")
        let search = NSSearchField(frame: NSRect(x: 100, y: 0, width: 200, height: 30))
        content.addSubview(search)
        window.makeFirstResponder(search)
        try press(custom, code: 38)
        try check(
            TerminalFontZoomController.focusedSurface == nil && surface.fontZoom.adjustment == 0,
            "command-palette-style search focus cannot use the open-find fallback")
        session.find.dismiss()
        editor.removeFromSuperview()
        search.removeFromSuperview()
        window.makeFirstResponder(surface)
        surface.applyAppearance()
        pump()
        try check(try snapshot().rows.contains { $0.text.contains("ZOOM_READY 中文") }, "output survives every display update")
        if gui { pump(1) }
        print("PASS: \(gui ? "GUI" : "offscreen") production font zoom surface checks")
    }
}
