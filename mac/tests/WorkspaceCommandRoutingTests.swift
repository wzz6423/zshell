import AppKit

@main
@MainActor
struct WorkspaceCommandRoutingTests {
    static var checks = 0

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        verifySwitcher()
        verifyQuickTerminal()
        verifyMenuTarget()
        print("PASS: \(checks) workspace command routing checks")
    }

    private static func verifySwitcher() {
        let settings = AppSettings.shared
        let manager = TerminalManager()
        let project = manager.selectedProject!
        let controller = TabSwitcherController()
        let original = project.selectedTabID
        check(controller.handle(key("\t", code: 48, flags: []), manager: manager) != nil, "ordinary Tab passes through")
        check(controller.handle(key("\t", code: 48, flags: .control), manager: manager) == nil, "default Ctrl-Tab opens")
        check(controller.isPresented && project.selectedTabID == original, "highlight does not commit selection")
        check(controller.handle(key("\t", code: 48, flags: .control, type: .keyUp), manager: manager) == nil, "matching key-up is consumed")
        check(controller.handle(flags(.control), manager: manager) != nil && controller.isPresented, "holding Control preserves preview")
        _ = controller.handle(flags([]), manager: manager)
        check(!controller.isPresented && project.selectedTabID == project.tabs[1].id, "Control release commits default preview")

        project.selectedTabID = original
        _ = controller.handle(key("\t", code: 48, flags: [.control, .shift]), manager: manager)
        check(controller.highlightedTabID == project.tabs.last!.id, "default backward chord reverses order")
        _ = controller.handle(flags(.control), manager: manager)
        check(controller.isPresented, "releasing direction Shift does not commit")
        _ = controller.handle(key("\u{1b}", code: 53, flags: .control), manager: manager)
        check(!controller.isPresented && project.selectedTabID == original, "Escape cancels without committing")
        check(controller.handle(key("\u{1b}", code: 53, flags: [], type: .keyUp), manager: manager) == nil, "Escape key-up is consumed")

        settings.commandShortcuts[.tabSwitcherForward] = CommandShortcut(character: "j", modifiers: [.command, .option])
        settings.commandShortcuts[.tabSwitcherBackward] = CommandShortcut(character: "k", modifiers: [.command, .option])
        check(controller.handle(key("\t", code: 48, flags: .control), manager: manager) != nil, "old chord passes through after remap")
        _ = controller.handle(key("j", code: 38, flags: [.command, .option]), manager: manager)
        check(controller.isPresented, "recorded Command-Option-J opens switcher")
        _ = controller.handle(key("k", code: 40, flags: [.command, .option]), manager: manager)
        check(controller.highlightedTabID == original, "independent backward binding cycles preview")
        _ = controller.handle(key("j", code: 38, flags: [.command, .option]), manager: manager)
        _ = controller.handle(flags(.command), manager: manager)
        check(!controller.isPresented && project.selectedTabID == project.tabs[1].id, "releasing a required Option commits")
        check(controller.handle(key("j", code: 38, flags: [], type: .keyUp), manager: manager) == nil, "remapped key-up is consumed")

        project.selectedTabID = original
        _ = controller.handle(key("j", code: 38, flags: [.command, .option]), manager: manager)
        settings.disabledCommands.insert(.tabSwitcherForward)
        settle()
        check(!controller.isPresented && project.selectedTabID == original, "disabling cancels immediately without release")
        _ = controller.handle(flags([]), manager: manager)
        check(project.selectedTabID == original, "release after disable cannot commit preview")
        settings.disabledCommands.remove(.tabSwitcherForward)
        _ = controller.handle(key("j", code: 38, flags: [.command, .option]), manager: manager)
        settings.commandShortcuts[.tabSwitcherForward] = nil
        settings.unboundCommandShortcuts.insert(.tabSwitcherForward)
        settle()
        check(!controller.isPresented && project.selectedTabID == original, "unbinding cancels immediately")
        check(controller.handle(key("j", code: 38, flags: [.command, .option]), manager: manager) != nil, "unbound chord passes through")
        check(controller.handle(key("\t", code: 48, flags: []), manager: manager) != nil, "later ordinary Tab remains unaffected")
        settings.commandShortcuts = [:]
        settings.unboundCommandShortcuts = []

        settings.commandShortcuts[.tabSwitcherForward] = CommandShortcut(character: "j", modifiers: .command)
        _ = controller.handle(key("j", code: 38, flags: .command), manager: manager)
        check(controller.isPresented, "Command-only binding opens without Control")
        _ = controller.handle(flags(.command), manager: manager)
        check(controller.isPresented, "absence of Control cannot finish a Command gesture")
        _ = controller.handle(flags([]), manager: manager)
        check(!controller.isPresented && project.selectedTabID == project.tabs[1].id, "Command release commits")
        project.selectedTabID = original
        _ = controller.handle(key("j", code: 38, flags: .command), manager: manager)
        settings.disabledCommands.insert(.tabSwitcherForward)
        controller.select(project.tabs[1].id, in: project)
        controller.finish()
        check(
            project.selectedTabID == original && !controller.isPresented,
            "pending settings notification cannot allow click or finish to commit")
        settings.disabledCommands = []
        settings.commandShortcuts = [:]
    }

    private static func verifyQuickTerminal() {
        let settings = AppSettings.shared
        let workspace = QuickTerminalWorkspaceView(frame: .zero)
        check(workspace.handleKeyEquivalent(key("d", code: 2, flags: .command)), "default split routes")
        check(workspace.splits == [.right], "default split preserves direction")
        settings.commandShortcuts[.splitRight] = CommandShortcut(character: "j", modifiers: .option)
        check(!workspace.handleKeyEquivalent(key("d", code: 2, flags: .command)), "old Quick Terminal chord stops routing")
        check(workspace.handleKeyEquivalent(key("j", code: 38, flags: .option)), "remapped Quick Terminal chord routes")
        settings.disabledCommands.insert(.splitRight)
        let splitCount = workspace.splits.count
        check(
            !workspace.handleKeyEquivalent(key("j", code: 38, flags: .option)) && workspace.splits.count == splitCount,
            "disabled split leaves existing panes intact")
        settings.disabledCommands.remove(.splitRight)
        settings.commandShortcuts[.splitRight] = nil
        settings.unboundCommandShortcuts.insert(.splitRight)
        check(!workspace.handleKeyEquivalent(key("d", code: 2, flags: .command)), "unbound split has no fallback")
        settings.unboundCommandShortcuts = []

        for command in [AppCommand.focusLastActivePane, .swapPaneLeft, .swapPaneRight, .swapPaneUp, .swapPaneDown] {
            settings.commandShortcuts[command] = CommandShortcut(character: "j", modifiers: .option)
            let actionCount = workspace.tab.actions.count
            check(workspace.handleKeyEquivalent(key("j", code: 38, flags: .option)), "new configurable action routes: \(command)")
            check(workspace.tab.actions.count == actionCount + 1, "one action per chord: \(command)")
            settings.disabledCommands.insert(command)
            check(!workspace.handleKeyEquivalent(key("j", code: 38, flags: .option)), "disabled configurable action stops: \(command)")
            settings.disabledCommands.remove(command)
            settings.commandShortcuts[command] = nil
        }
        check(workspace.handleKeyEquivalent(key("\u{f702}", code: 123, flags: [.command, .option])), "default arrow chord routes")
        check(workspace.tab.actions.last == "left", "arrow selects correct direction")
        settings.disabledCommands.insert(.closePane)
        check(
            !workspace.handleKeyEquivalent(key("w", code: 13, flags: .command)) && workspace.closes == 0,
            "disabled close shortcut does not end sessions")
        settings.disabledCommands = []
    }

    private static func verifyMenuTarget() {
        let manager = TerminalManager()
        let background = manager.selectedProject!.selectedTab!
        let quick = PaneTab()
        GlobalTerminalOverlay.shared.focusedWorkspace = quick
        manager.focusPaneLeft()
        manager.equalizePanes()
        manager.splitRight()
        check(
            quick.actions == ["left", "equalize", "split-right"] && background.actions.isEmpty,
            "pane menu dispatch targets the Quick Terminal instead of its fallback manager")
        quick.canSplit = false
        check(!manager.canSplit, "pane menu availability follows Quick Terminal")
        AppSettings.shared.disabledCommands = [.focusPaneRight, .splitDown]
        manager.focusPaneRight()
        manager.splitDown()
        check(quick.actions.count == 3 && background.actions.isEmpty, "disabled menu dispatch cannot mutate either workspace")
        AppSettings.shared.disabledCommands = []
        GlobalTerminalOverlay.shared.focusedWorkspace = nil
        manager.focusPaneLeft()
        check(background.actions == ["left"], "normal manager dispatch remains unchanged")
    }

    private static func key(_ character: String, code: UInt16, flags: NSEvent.ModifierFlags, type: NSEvent.EventType = .keyDown) -> NSEvent
    {
        NSEvent.keyEvent(
            with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0,
            context: nil, characters: character, charactersIgnoringModifiers: character,
            isARepeat: false, keyCode: code)!
    }

    private static func flags(_ modifiers: NSEvent.ModifierFlags) -> NSEvent {
        key("", code: 0, flags: modifiers, type: .flagsChanged)
    }

    private static func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.03))
    }

    private static func check(_ condition: Bool, _ message: String) {
        checks += 1
        precondition(condition, message)
    }
}
