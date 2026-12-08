import AppKit

enum FeatureCommandSettingsTests {
    @MainActor static func run() throws {
        let settings = AppSettings.shared
        let snapshot = TOML.parseStrictly(text: settings.serializedConfig()).values
        defer { settings.applyImported(snapshot) }
        let pane = SettingsShortcutsPane()
        pane.setCategory(.shortcuts)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 600),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = pane
        defer { window.close() }
        pane.view.layoutSubtreeIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let allViews = descendants(pane.view)
        let rows = allViews.compactMap { $0 as? SettingsRow }
        let check = SettingsReloadTests.check
        for modifiers: NSEvent.ModifierFlags in [.control, [.control, .shift]] {
            let binding = CommandShortcut(character: "\t", modifiers: modifiers)
            for characters in ["\t", "\u{19}", ""] {
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                    windowNumber: 0, context: nil, characters: characters, charactersIgnoringModifiers: characters,
                    isARepeat: false, keyCode: 48)!
                check(
                    CommandShortcut(event: event) == binding && binding.matches(event),
                    "physical Tab normalizes printable, control-coded and empty event characters")
                check(
                    CommandShortcut(persistedValue: binding.persistedValue)?.matches(event) == true,
                    "normalized Tab events preserve their binding after persistence")
                let command: AppCommand = modifiers.contains(.shift) ? .tabSwitcherBackward : .tabSwitcherForward
                check(settings.matches(event, command: command), "Tab switcher defaults match their normalized events")
            }
        }
        let additions: [(AppCommand, String, AppCommand.Category)] = [
            (.navigateBrowser, "navigate-browser", .browser),
            (.browserBack, "browser-back", .browser),
            (.browserForward, "browser-forward", .browser),
            (.gitCopyCommitHash, "git-copy-commit-hash", .git),
            (.gitCopyCommitMessage, "git-copy-commit-message", .git),
            (.gitOpenPullRequest, "git-open-pull-request", .git),
            (.gitOpenPullRequestChecks, "git-open-pull-request-checks", .git),
            (.gitReviewChanges, "git-review-changes", .git),
        ]
        for (command, identifier, category) in additions {
            check(
                AppCommand.identified(by: identifier) == command && command.category == category,
                "new panel commands own stable identifiers and functional categories")
            check(
                settings.resolvedCommandShortcut(for: command) == nil,
                "context-only commands do not register an artificial global shortcut")
        }
        check(
            AppCommand.searchTerminalLogs.defaultShortcut == CommandShortcut(character: "f", modifiers: [.command, .shift]),
            "terminal log search preserves its existing default")
        check(
            AppCommand.gitCommit.defaultShortcut == CommandShortcut(character: "\r", modifiers: .command),
            "Git commit preserves its existing contextual default")
        check(
            Set(rows.compactMap { $0.identifier?.rawValue }) == Set(AppCommand.allCases.map(\.rawValue)),
            "every catalog command owns one discoverable native settings row")
        for command in AppCommand.allCases {
            check(
                pane.revealSearchResult(command.title, in: command.category.title, identifier: command.rawValue),
                "settings locates the precise command row: \(command.rawValue)")
        }

        let command = AppCommand.newSession
        settings.setCommandEnabled(false, for: command)
        pane.syncFromSettings()
        let row = rows.first { $0.identifier?.rawValue == command.rawValue }!
        let controls = descendants(row)
        check(
            controls.compactMap { $0 as? SettingsSwitch }.first?.isOn == false,
            "disabled commands retain an editable native row")
        let recorder = controls.compactMap { $0 as? CommandShortcutRecorder }.first!
        let shortcut = CommandShortcut(character: "\u{f708}", modifiers: [.control, .option])
        check(
            recorder.onShortcutChanged?(shortcut) == true && settings.resolvedCommandShortcut(for: command) == shortcut,
            "the production row records special keys even while disabled")
        check(
            settings.setCommandShortcut(shortcut, for: .newProject) == .command(command),
            "disabled bindings remain reserved")
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: shortcut.modifiers,
            timestamp: 0, windowNumber: 0, context: nil, characters: String(shortcut.character),
            charactersIgnoringModifiers: String(shortcut.character), isARepeat: false, keyCode: shortcut.ansiKeyCode!)!
        check(
            shortcut.matches(event) && !settings.matches(event, command: command),
            "shared event matching includes the effective enabled state")
        let quick = QuickTerminalShortcut(keyCode: UInt32(shortcut.ansiKeyCode!), modifiers: shortcut.carbonModifiers)
        check(
            settings.quickTerminalShortcutConflict(quick) == .command(command),
            "global recording detects a special-key command binding in the reverse direction")

        let fixture = PaletteMenuFixture(manager: TerminalManager())
        var invocations = 0
        let item = fixture.item(for: command) { invocations += 1 }
        let context = NSObject()
        item.representedObject = context
        settings.configureCommandMenuItem(item, for: command)
        check(
            item.representedObject as? NSObject === context && item.keyEquivalent.isEmpty && !item.isEnabled,
            "menu configuration preserves clicked context and removes disabled key equivalents")
        fixture.menu.performActionForItem(at: fixture.menu.index(of: item))
        check(
            invocations == 0 && !fixture.menu.performKeyEquivalent(with: event),
            "disabled production menu actions neither run nor consume the shortcut")
        settings.setCommandEnabled(true, for: command)
        settings.configureCommandMenuItem(item, for: command)
        check(
            fixture.menu.performKeyEquivalent(with: event) && invocations == 1,
            "the same menu action uses the restored special binding")

        settings.setCommandEnabled(false, for: command)
        settings.resetCommandShortcuts()
        check(!settings.isCommandEnabled(command), "restoring shortcuts does not reset the feature switch")
        check(settings.setCommandShortcut(nil, for: command) == nil, "a binding can be explicitly cleared")
        pane.syncFromSettings()
        check(recorder.title == String(localized: "No Shortcut"), "an empty binding has an accurate recorder title")
        let exported = settings.serializedConfig()
        settings.applyImported(TOML.parseStrictly(text: exported).values)
        check(
            settings.resolvedCommandShortcut(for: command) == nil && !settings.isCommandEnabled(command),
            "import keeps cleared bindings and feature switches independent")

        settings.applyImported([
            "terminal.output-triggers.enabled": .bool(true),
            "terminal.output-triggers.1.pattern": .string("ready"),
            "terminal.output-triggers.1.label": .string("Ready"),
        ])
        settings.setCommandEnabled(false, for: .terminalOutputTriggers)
        check(
            !settings.terminalOutputTriggers.enabled
                && settings.serializedConfig().contains("terminal.output-triggers.1.pattern"),
            "disabling output triggers preserves their actual stored rules")
        settings.setCommandEnabled(true, for: .terminalOutputTriggers)
        check(
            settings.terminalOutputTriggers.activeEntries.first?.pattern == "ready",
            "re-enabling output triggers restores the retained rules")
        check(
            settings.setCommandShortcut(shortcut, for: .terminalOutputTriggers) == .invalid,
            "automatic features do not advertise a fake shortcut action")
        print(
            "FeatureCommandSettings: native rows, exact discovery, special keys, menu execution, empty bindings, conflicts and real feature flags passed"
        )
    }
}
