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
        window.setContentSize(NSSize(width: 650, height: 640))
        window.setFrameOrigin(NSPoint(x: -4000, y: -4000))
        window.orderBack(nil)
        defer { window.close() }
        window.displayIfNeeded()
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap(descendants)
        }
        let check = SettingsReloadTests.check
        let table = (pane.view as! NSScrollView).documentView as! NSTableView
        let initialRows = descendants(table).compactMap { $0 as? SettingsRow }
        check(!initialRows.isEmpty && initialRows.count < AppCommand.allCases.count / 2, "only nearby command rows load on opening")
        func reveal(_ command: AppCommand) -> SettingsRow {
            check(
                pane.revealSearchResult(command.title, in: command.category.title, identifier: command.rawValue),
                "settings locates the precise command row: \(command.rawValue)")
            window.displayIfNeeded()
            let matches = descendants(table).compactMap { $0 as? SettingsRow }.filter {
                $0.identifier?.rawValue == command.rawValue && !$0.bounds.intersection($0.visibleRect).isEmpty
            }
            check(matches.count == 1, "search shows one visible native row for \(command.rawValue)")
            return matches[0]
        }
        func checkRowLayout() {
            SettingsReloadTests.wait(
                {
                    window.displayIfNeeded()
                    let visible = table.rows(in: table.visibleRect)
                    return visible.length > 0
                        && (visible.location ..< visible.upperBound).allSatisfy { index in
                            guard let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) else { return false }
                            let frame = table.rect(ofRow: index)
                            guard abs(cell.fittingSize.height - frame.height) < 1, abs(cell.frame.width - frame.width) < 1 else {
                                return false
                            }
                            return descendants(cell).compactMap { $0 as? SettingsRow }.allSatisfy {
                                frame.contains($0.convert($0.bounds, to: table))
                            }
                        }
                }, "shortcut rows fit their cells after scrolling, switching panes and resizing")
        }
        checkRowLayout()
        _ = reveal(.workspaceTemplates)
        window.contentViewController = nil
        window.contentViewController = pane
        for width in [650, 480, 650, 420, 650] {
            window.setContentSize(NSSize(width: width, height: 640))
            _ = reveal(.workspaceTemplates)
            checkRowLayout()
        }
        // Check synchronous reveal stability in a narrow window without waiting for async resize turns.
        window.setContentSize(NSSize(width: 480, height: 640))
        let orderedCommands = AppCommand.Category.allCases.flatMap { category in
            AppCommand.allCases.filter { $0.category == category }
        }
        func checkImmediateReveal(_ command: AppCommand) {
            let row = reveal(command)
            let rowIndex = table.row(for: row)
            check(
                rowIndex >= 0 && table.visibleRect.contains(table.rect(ofRow: rowIndex)),
                "revealed row rect stays inside the viewport immediately for \(command.rawValue)")
            let visible = table.rows(in: table.visibleRect)
            check(
                visible.length > 0
                    && (visible.location ..< visible.upperBound).allSatisfy { index in
                        guard let cell = table.view(atColumn: 0, row: index, makeIfNecessary: false) else { return false }
                        let frame = table.rect(ofRow: index)
                        return abs(cell.fittingSize.height - frame.height) < 1
                    },
                "visible shortcut cell heights match row rects immediately after revealing \(command.rawValue)")
        }
        check(
            table.view(atColumn: 0, row: orderedCommands.count, makeIfNecessary: false) == nil,
            "the last command row is unrealized before jumping across the narrow shortcuts table")
        checkImmediateReveal(orderedCommands.first!)
        checkImmediateReveal(orderedCommands.last!)
        checkImmediateReveal(.workspaceTemplates)
        window.setContentSize(NSSize(width: 650, height: 640))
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
        for category in AppCommand.Category.allCases {
            for command in AppCommand.allCases where command.category == category { _ = reveal(command) }
        }
        check(pane.revealSearchResult(String(localized: "Restore Default Shortcuts")), "search locates the reset button")

        check(settings.setCommandShortcut(nil, for: .newSession) == nil, "default restoration fixture releases the session shortcut")
        let sessionDefault = AppCommand.newSession.defaultShortcut!
        check(settings.setCommandShortcut(sessionDefault, for: .clearTerminal) == nil, "another command can use a released default")
        let sessionRow = reveal(.newSession)
        let resetButton = descendants(sessionRow).compactMap { $0 as? SettingsActionButton }
            .first { $0.title == String(localized: "Reset") }!
        pane.syncFromSettings()
        resetButton.performClick(nil)
        check(
            settings.resolvedCommandShortcut(for: .newSession) == nil,
            "the native reset button preserves the unbound value when the default belongs to another command")
        check(
            descendants(sessionRow).compactMap { $0 as? NSTextField }.contains {
                $0.stringValue == SettingsShortcutsPane.conflictDescription(for: .command(.clearTerminal))
            }, "native reset displays the command that owns the default")
        check(
            settings.setCommandShortcut(sessionDefault, for: .newSession) == .command(.clearTerminal),
            "recording a default cannot bypass another command's configured binding")
        settings.resetCommandShortcuts()
        check(settings.setCommandShortcut(nil, for: .newSession) == nil, "quick terminal default fixture clears the session binding")
        let originalQuick = settings.quickTerminalShortcut
        settings.quickTerminalShortcut = .init(keyCode: UInt32(sessionDefault.ansiKeyCode!), modifiers: sessionDefault.carbonModifiers)
        check(
            settings.setCommandShortcut(sessionDefault, for: .newSession) == .quickTerminal
                && settings.resolvedCommandShortcut(for: .newSession) == nil,
            "restoring a default cannot shadow the global Quick Terminal shortcut")
        settings.quickTerminalShortcut = originalQuick
        settings.resetCommandShortcuts()
        for fixedCommand in [AppCommand.switchProject, .switchTab] {
            check(!fixedCommand.supportsShortcut, "fixed numeric families have no shortcut recorder")
            let fixedRow = reveal(fixedCommand)
            check(!descendants(fixedRow).contains { $0 is CommandShortcutRecorder }, "fixed numeric rows only expose the feature switch")
            check(
                settings.setCommandShortcut(CommandShortcut(character: "y", modifiers: [.command, .option]), for: fixedCommand) == .invalid,
                "fixed numeric families reject a custom shortcut instead of silently ignoring it")
        }
        let reservedContextMenu = CommandShortcut(character: "\u{f70d}", modifiers: .shift)
        check(
            settings.setCommandShortcut(reservedContextMenu, for: .newSession)
                == .reserved(String(localized: "Show Terminal Context Menu")),
            "Shift-F10 remains reserved for the native terminal context menu")
        check(
            settings.quickTerminalShortcutConflict(
                .init(
                    keyCode: UInt32(reservedContextMenu.ansiKeyCode!),
                    modifiers: reservedContextMenu.carbonModifiers)) == .reserved(String(localized: "Show Terminal Context Menu")),
            "reverse global conflict checking also reserves Shift-F10")
        settings.applyImported([
            "shortcuts.switch-project": .string("u79:cmd+opt"),
            "shortcuts.switch-tab": .string("u79:cmd+opt"),
        ])
        check(
            settings.resolvedCommandShortcut(for: .switchProject) == nil && settings.resolvedCommandShortcut(for: .switchTab) == nil,
            "import rejects shortcuts for fixed numeric families")
        settings.applyImported(snapshot)

        let command = AppCommand.newSession
        settings.setCommandEnabled(false, for: command)
        pane.syncFromSettings()
        let row = reveal(command)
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
