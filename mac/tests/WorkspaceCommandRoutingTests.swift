import AppKit
import Carbon.HIToolbox

@main
@MainActor
struct WorkspaceCommandRoutingTests {
    static var checks = 0
    static var failures = 0

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        check(AppSettings.configURL.path.hasPrefix(CommandLine.arguments[1] + "/"), "production settings use the isolated HOME")
        AppSettings.shared.language = .english
        AppLocalization.apply(.english)
        verifySwitcher()
        verifyQuickTerminal()
        verifyMenuTarget()
        verifyCancellationEvents()
        verifyNativeSpecialKeys()
        verifyButtons()
        verifyProjectRequests()
        verifySSHFinalSubmission()
        print("\(failures == 0 ? "PASS" : "FAIL"): \(checks) workspace command routing checks, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }

    private static func verifyProjectRequests() {
        let settings = AppSettings.shared
        let manager = TerminalManager()
        let group = ProjectGroup()
        settings.setCommandEnabled(false, for: .newProject)
        manager.requestNewProject()
        manager.requestNewProject(in: group)
        check(
            manager.createdProjects == 0 && manager.createdGroupedProjects == 0,
            "disabled new-project requests create no local or grouped project")
        settings.setCommandEnabled(true, for: .newProject)
        manager.requestNewProject()
        manager.requestNewProject(in: group)
        check(
            manager.createdProjects == 1 && manager.createdGroupedProjects == 1,
            "enabled new-project requests preserve plain and grouped creation")
        let presentations = SSHProjectController.shared.presentations
        settings.setCommandEnabled(false, for: .newSSHProject)
        manager.promptForSSHProject()
        check(
            SSHProjectController.shared.presentations == presentations,
            "disabled new-SSH-project calls cannot present the creation controller")
        settings.setCommandEnabled(true, for: .newSSHProject)
        manager.promptForSSHProject()
        check(SSHProjectController.shared.presentations == presentations + 1, "enabled SSH creation keeps the existing presentation path")
    }

    private static func verifySSHFinalSubmission() {
        let settings = AppSettings.shared
        settings.setCommandEnabled(true, for: .newSSHProject)
        let manager = TerminalManager()
        let controller = SSHProjectController()
        let entry = SSHProjectEntry()
        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 200, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        controller.window = window
        controller.hostWindow = window
        controller.manager = manager
        window.orderFront(nil)
        defer { window.close() }
        controller.refreshConnect()
        check(!controller.connectButton.isEnabled, "enabled SSH creation still requires a selected entry")
        controller.selectedEntry = entry
        controller.refreshConnect()
        check(controller.connectButton.isEnabled, "selected SSH entry enables Connect before the feature is disabled")
        let reads = SSHCredentialStore.shared.reads
        let hides = AppWindowPresentation.hides
        settings.setCommandEnabled(false, for: .newSSHProject)
        controller.invokeConnect(entry)
        _ = NSApp.sendAction(controller.connectButton.action!, to: controller, from: controller.connectButton)
        check(
            manager.createdSSHProjects == 0 && SSHCredentialStore.shared.reads == reads && AppWindowPresentation.hides == hides,
            "pending settings notification cannot allow final Connect to create a project, read credentials or hide the window")
        let deadline = Date().addingTimeInterval(1)
        while controller.connectButton.isEnabled && Date() < deadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        check(!controller.connectButton.isEnabled, "disabling SSH creation updates the already-open native Connect button")
        controller.invokeConnect(entry)
        _ = NSApp.sendAction(controller.connectButton.action!, to: controller, from: controller.connectButton)
        check(
            SSHCredentialStore.shared.reads == reads && AppWindowPresentation.hides == hides,
            "disabled final Connect does not read credentials or hide the existing creation window")
        let endpoint = try! SSHEndpoint(host: entry.host)
        manager.newSSHProject(
            endpoint: endpoint, remoteDirectory: entry.directory,
            authentication: entry.authentication, credentialID: entry.id)
        check(
            manager.createdSSHProjects == 0 && manager.insertedSSHProjects == 0 && manager.sshProbes == 0,
            "disabled direct SSH creation does not allocate a project, insert it or start connectivity probing")
        check(
            controller.selectedEntry?.id == entry.id && controller.hostWindow === window,
            "disabling SSH creation preserves the selected saved entry and host window")
        settings.setCommandEnabled(true, for: .newSSHProject)
        let enableDeadline = Date().addingTimeInterval(1)
        while !controller.connectButton.isEnabled && Date() < enableDeadline {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        check(controller.connectButton.isEnabled, "re-enabling SSH creation restores the existing native Connect button")
        controller.connectButton.performClick(nil)
        check(
            manager.createdSSHProjects == 1 && manager.insertedSSHProjects == 1 && manager.sshProbes == 1,
            "enabled final Connect preserves the original creation and probing path")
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
        settings.setCommandEnabled(false, for: .tabSwitcherForward)
        settle()
        check(!controller.isPresented && project.selectedTabID == original, "disabling cancels immediately without release")
        _ = controller.handle(flags([]), manager: manager)
        check(project.selectedTabID == original, "release after disable cannot commit preview")
        settings.setCommandEnabled(true, for: .tabSwitcherForward)
        _ = controller.handle(key("j", code: 38, flags: [.command, .option]), manager: manager)
        check(settings.setCommandShortcut(nil, for: .tabSwitcherForward) == nil, "real settings API unbinds the switcher")
        settle()
        check(!controller.isPresented && project.selectedTabID == original, "unbinding cancels immediately")
        check(controller.handle(key("j", code: 38, flags: [.command, .option]), manager: manager) != nil, "unbound chord passes through")
        check(controller.handle(key("\t", code: 48, flags: []), manager: manager) != nil, "later ordinary Tab remains unaffected")
        settings.resetCommandShortcuts()

        settings.commandShortcuts[.tabSwitcherForward] = CommandShortcut(character: "j", modifiers: .command)
        _ = controller.handle(key("j", code: 38, flags: .command), manager: manager)
        check(controller.isPresented, "Command-only binding opens without Control")
        _ = controller.handle(flags(.command), manager: manager)
        check(controller.isPresented, "absence of Control cannot finish a Command gesture")
        _ = controller.handle(flags([]), manager: manager)
        check(!controller.isPresented && project.selectedTabID == project.tabs[1].id, "Command release commits")
        project.selectedTabID = original
        _ = controller.handle(key("j", code: 38, flags: .command), manager: manager)
        settings.setCommandEnabled(false, for: .tabSwitcherForward)
        controller.select(project.tabs[1].id, in: project)
        controller.finish()
        check(
            project.selectedTabID == original && !controller.isPresented,
            "pending settings notification cannot allow click or finish to commit")
        settings.setCommandEnabled(true, for: .tabSwitcherForward)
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
        settings.setCommandEnabled(false, for: .splitRight)
        let splitCount = workspace.splits.count
        check(
            !workspace.handleKeyEquivalent(key("j", code: 38, flags: .option)) && workspace.splits.count == splitCount,
            "disabled split leaves existing panes intact")
        settings.setCommandEnabled(true, for: .splitRight)
        check(settings.setCommandShortcut(nil, for: .splitRight) == nil, "real settings API unbinds the split")
        check(!workspace.handleKeyEquivalent(key("d", code: 2, flags: .command)), "unbound split has no fallback")
        settings.resetCommandShortcuts()

        for command in [
            AppCommand.focusLastActivePane, .flashFocusedPane, .swapPaneLeft, .swapPaneRight, .swapPaneUp, .swapPaneDown,
            .rotatePanesForward, .rotatePanesBackward,
        ] {
            settings.commandShortcuts[command] = CommandShortcut(character: "j", modifiers: .option)
            let actionCount = workspace.tab.actions.count
            check(workspace.handleKeyEquivalent(key("j", code: 38, flags: .option)), "new configurable action routes: \(command)")
            check(workspace.tab.actions.count == actionCount + 1, "one action per chord: \(command)")
            if command == .rotatePanesForward || command == .rotatePanesBackward || command == .flashFocusedPane {
                let expected =
                    command == .flashFocusedPane
                    ? "flash" : (command == .rotatePanesForward ? "rotate-forward" : "rotate-backward")
                check(workspace.tab.actions.last == expected, "Quick Terminal dispatches \(command)")
                workspace.tab.hasMultiplePanes = false
                check(!workspace.handleKeyEquivalent(key("j", code: 38, flags: .option)), "single pane passes through \(command)")
                workspace.tab.hasMultiplePanes = true
            }
            settings.setCommandEnabled(false, for: command)
            check(!workspace.handleKeyEquivalent(key("j", code: 38, flags: .option)), "disabled configurable action stops: \(command)")
            settings.setCommandEnabled(true, for: command)
            settings.commandShortcuts[command] = nil
        }
        check(workspace.handleKeyEquivalent(key("\u{f702}", code: 123, flags: [.command, .option])), "default arrow chord routes")
        check(workspace.tab.actions.last == "left", "arrow selects correct direction")
        settings.setCommandEnabled(false, for: .closePane)
        check(
            !workspace.handleKeyEquivalent(key("w", code: 13, flags: .command)) && workspace.closes == 0,
            "disabled close shortcut does not end sessions")
        settings.setCommandEnabled(true, for: .closePane)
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
        AppSettings.shared.setCommandEnabled(false, for: .focusPaneRight)
        AppSettings.shared.setCommandEnabled(false, for: .splitDown)
        manager.focusPaneRight()
        manager.splitDown()
        check(quick.actions.count == 3 && background.actions.isEmpty, "disabled menu dispatch cannot mutate either workspace")
        AppSettings.shared.setCommandEnabled(true, for: .focusPaneRight)
        AppSettings.shared.setCommandEnabled(true, for: .splitDown)
        GlobalTerminalOverlay.shared.focusedWorkspace = nil
        manager.focusPaneLeft()
        check(background.actions == ["left"], "normal manager dispatch remains unchanged")
        background.isZoomed = true
        AppSettings.shared.setCommandEnabled(false, for: .togglePaneZoom)
        manager.exitPaneZoom()
        check(!background.isZoomed, "exit zoom remains reachable after disabling the toggle command")
        AppSettings.shared.setCommandEnabled(true, for: .togglePaneZoom)
    }

    private static func verifyCancellationEvents() {
        let manager = TerminalManager()
        let controller = TabSwitcherController()
        let project = manager.selectedProject!
        let original = project.selectedTabID
        for cancel in ["escape", "disable", "unbind", "focus"] {
            AppSettings.shared.resetCommandShortcuts()
            AppSettings.shared.setCommandEnabled(true, for: .tabSwitcherForward)
            _ = controller.handle(key("\t", code: 48, flags: .control), manager: manager)
            switch cancel {
            case "escape": _ = controller.handle(key("\u{1b}", code: 53, flags: .control), manager: manager)
            case "disable": AppSettings.shared.setCommandEnabled(false, for: .tabSwitcherForward)
            case "unbind": _ = AppSettings.shared.setCommandShortcut(nil, for: .tabSwitcherForward)
            default: controller.cancel()
            }
            settle()
            check(!controller.isPresented && project.selectedTabID == original, "\(cancel) does not commit")
            let release = flags([])
            check(controller.handle(release, manager: manager) === release, "\(cancel) preserves modifier release")
            for (character, code) in [("\t", UInt16(48)), ("\u{1b}", UInt16(53)), ("a", UInt16(0))] {
                let down = key(character, code: code, flags: [])
                let up = key(character, code: code, flags: [], type: .keyUp)
                check(controller.handle(down, manager: manager) === down, "\(cancel) preserves ordinary key-down")
                check(controller.handle(up, manager: manager) === up, "\(cancel) preserves ordinary key-up")
            }
        }
        AppSettings.shared.resetCommandShortcuts()
        AppSettings.shared.setCommandEnabled(true, for: .tabSwitcherForward)
    }

    private static func verifyNativeSpecialKeys() {
        let settings = AppSettings.shared
        let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close(); settings.resetCommandShortcuts() }
        let recorder = CommandShortcutRecorder(frame: .zero)
        window.contentView = recorder
        recorder.onShortcutChanged = { settings.setCommandShortcut($0, for: .tabSwitcherForward) == nil }
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_F6), keyDown: true)!
        let down = NSEvent(cgEvent: event)!
        check(window.makeFirstResponder(recorder), "real recorder accepts focus")
        recorder.keyDown(with: down)
        check(settings.matches(down, command: .tabSwitcherForward), "real recorder binds a native bare function key")
        let manager = TerminalManager()
        let controller = TabSwitcherController()
        let project = manager.selectedProject!
        let original = project.selectedTabID
        check(controller.handle(down, manager: manager) == nil && controller.isPresented, "bare function key starts preview")
        let up = NSEvent(cgEvent: CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_F6), keyDown: false)!)!
        check(
            controller.handle(up, manager: manager) == nil && !controller.isPresented && project.selectedTabID != original,
            "bare function-key release commits")
        settings.resetCommandShortcuts()
        let shifted = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(kVK_Tab), keyDown: true)!
        shifted.flags = [.maskControl, .maskShift]
        let backward = NSEvent(cgEvent: shifted)!
        check(
            settings.matches(backward, command: .tabSwitcherBackward), "CORE: native Ctrl-Shift-Tab U+0019 matches the default Tab binding")
        check(
            CommandShortcut(event: backward) == AppCommand.tabSwitcherBackward.defaultShortcut,
            "CORE: real recorder normalizes native shifted Tab")
    }

    private static func verifyButtons() {
        let settings = AppSettings.shared
        let header = PaneHeaderNSView(frame: .zero)
        var closes = 0
        var splits = 0
        header.configure(
            content: .session(TerminalSession()), isFocused: true, allowsMove: false,
            focus: {}, onMove: { _ in }, onMoveEnded: {}, onSplit: { _ in splits += 1 }, onClose: { closes += 1 })
        let close = header.closeButton
        let right = header.subviews.compactMap { $0 as? NSButton }.first { $0.toolTip?.hasPrefix(AppCommand.splitRight.title) == true }!
        settings.setCommandEnabled(false, for: .closePane)
        settings.setCommandEnabled(false, for: .splitRight)
        settle()
        check(!close.isEnabled && !right.isEnabled, "pane header responds to disabled commands")
        header.closeButton.onAction?()
        (right as? WorkspaceChromeButton)?.onAction?()
        check(closes == 0 && splits == 0, "retained pane header callbacks cannot bypass disable")
        settings.setCommandEnabled(true, for: .closePane)
        settings.setCommandEnabled(true, for: .splitRight)
        _ = settings.setCommandShortcut(nil, for: .splitRight)
        settle()
        check(
            right.toolTip == AppCommand.splitRight.title && right.isEnabled, "unbound pane button stays clickable without a false shortcut")
        settings.resetCommandShortcuts()
        let titlebar = GlobalTerminalTitlebarView(
            isPinned: false, split: { _ in splits += 1 }, close: { closes += 1 },
            togglePinned: {}, showSettings: { _ in })
        settings.setCommandEnabled(false, for: .splitDown)
        settings.setCommandEnabled(false, for: .closePane)
        settle()
        let buttons = titlebar.subviews.compactMap { $0 as? NSButton }
        check(
            buttons.filter { $0.action == NSSelectorFromString("splitDownPressed") || $0.action == NSSelectorFromString("closePressed") }
                .allSatisfy { !$0.isEnabled }, "Quick Terminal titlebar updates disabled buttons")
        _ = NSApp.sendAction(NSSelectorFromString("splitDownPressed"), to: titlebar, from: nil)
        _ = NSApp.sendAction(NSSelectorFromString("closePressed"), to: titlebar, from: nil)
        check(closes == 0 && splits == 0, "Quick Terminal titlebar callbacks cannot bypass disable")
        settings.setCommandEnabled(true, for: .splitDown)
        settings.setCommandEnabled(true, for: .closePane)
        settings.resetCommandShortcuts()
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
        if !condition { failures += 1; print("FAIL \(message)") }
    }
}
