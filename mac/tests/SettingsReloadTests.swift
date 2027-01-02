import AppKit
import Carbon.HIToolbox
import Combine
import Foundation

// Only dependencies that can launch terminal surfaces or install into a real
// agent home are fixtures. AppSettings, TOML and config IO are production code.
@MainActor enum Theme {
    static let defaultDarkThemeName = "Default Dark"
    static let defaultLightThemeName = "Default Light"
    static var reloads = 0
    static func isCommonTheme(named: String, dark: Bool) -> Bool {
        named == (dark ? defaultDarkThemeName : defaultLightThemeName)
            || named == (dark ? "Dracula" : "GitHub")
    }
    static func reloadSelection(light: String, dark: String, terminalOnly: Bool) { reloads += 1 }
}

@MainActor final class GlobalTerminalOverlay {
    static let shared = GlobalTerminalOverlay()
    var hotkeyReloads = 0
    func reloadHotkey() { hotkeyReloads += 1 }
    func beginHotkeyRecording() {}
    func endHotkeyRecording() {}
}

@MainActor enum IntegrationFixture {
    static var operations: [String] = []
    static var failPreflight = false
    enum Failure: Error { case unavailable }
    static func preflight(_ name: String) throws {
        operations.append(name)
        if failPreflight { throw Failure.unavailable }
    }
}

@MainActor enum ZshellAgentIntegrations {
    static func preflightInstallAvailable() throws { try IntegrationFixture.preflight("integrations-preflight-install") }
    static func preflightUninstallManaged() throws { try IntegrationFixture.preflight("integrations-preflight-uninstall") }
    static func installAvailable() throws { IntegrationFixture.operations.append("integrations-install") }
    static func uninstallManaged() throws { IntegrationFixture.operations.append("integrations-uninstall") }
}

@MainActor enum ZshellAgentLifecycleHooks {
    static func preflightInstallAvailable() throws { try IntegrationFixture.preflight("hooks-preflight-install") }
    static func preflightUninstallManaged() throws { try IntegrationFixture.preflight("hooks-preflight-uninstall") }
    static func installAvailable() throws { IntegrationFixture.operations.append("hooks-install") }
    static func uninstallManaged() throws { IntegrationFixture.operations.append("hooks-uninstall") }
}

@MainActor enum ZshellAutomationSkill {
    enum Destination: CaseIterable { case fixture }
    static func install(destinations: [Destination], force: Bool) throws -> Bool {
        IntegrationFixture.operations.append("skill-install")
        return true
    }
    static func uninstall(destinations: [Destination], force: Bool) throws -> Bool {
        IntegrationFixture.operations.append("skill-uninstall")
        return true
    }
}

@MainActor final class TerminalOutputTriggers {
    static let shared = TerminalOutputTriggers()
    func replaceRules(_ configuration: TerminalOutputTriggerConfiguration) {}
}

@MainActor final class AgentAutomationMonitor {
    static let shared = AgentAutomationMonitor()
    func recognitionSettingsChanged(invalidateAliases: Bool = true) {}
}

@main
struct SettingsReloadTests {
    @MainActor static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }

    @MainActor static func wait(_ condition: () -> Bool, _ message: String) {
        let deadline = Date().addingTimeInterval(6)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.025))
        }
        check(condition(), message)
    }

    @MainActor static func spin(_ seconds: TimeInterval) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.025))
        }
    }

    @MainActor static func paletteKeyPress(shift: Bool = false) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: shift ? [.command, .shift] : .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: shift ? "P" : "p", charactersIgnoringModifiers: "p",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_P))!
    }

    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let settings = AppSettings.shared
        let url = AppSettings.configURL
        check(url.path.hasPrefix(CommandLine.arguments[1]), "fixture config remains in disposable home")
        check(settings.terminalMinimumContrast == 3, "existing contrast behavior remains the default")
        check(!settings.serializedConfig().contains("terminal.minimum-contrast"), "default contrast key is omitted")
        if CommandLine.arguments.count > 2 {
            let expectedInvalid = CommandLine.arguments[2] == "invalid-term"
            check(
                settings.terminalTerm == "xterm-256color" && settings.terminalTermIsInvalid == expectedInvalid,
                "invalid startup TERM uses the default and recovered TERM stays valid after restart")
            check(
                settings.diffWrapLines == expectedInvalid && settings.fileTreeDragImport == expectedInvalid
                    && settings.remoteFileWritesEnabled == expectedInvalid,
                "startup enables omitted file preferences and preserves explicit false after restart")
            check(settings.commandPaletteEnabled == expectedInvalid, "palette startup defaults and persisted disable survive restart")
            if expectedInvalid {
                settings.commandPaletteEnabled = false
                settings.diffWrapLines = false
                settings.fileTreeDragImport = false
                settings.remoteFileWritesEnabled = false
                check(
                    settings.setTerminalTerm("xterm-256color") && !settings.terminalTermIsInvalid,
                    "accepting the startup fallback clears the error")
                NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
                check(
                    TOML.parse(at: url)?["terminal.term"] == nil,
                    "accepting the unchanged default removes the invalid startup value from disk")
            }
            print("SettingsReload: startup TERM state and persisted recovery passed (\(CommandLine.arguments[2]))")
            return
        }
        var changes = 0
        let observation = settings.objectWillChange.sink { changes += 1 }
        withExtendedLifetime(observation) {}
        wait({ FileManager.default.fileExists(atPath: url.path) }, "initial config save")
        check(!settings.focusFollowsMouse, "pointer focus is disabled by default")
        check(!settings.sortProjectsByUsage && !settings.sortTabsByUsage, "workspace order is manual by default")
        settings.sortProjectsByUsage = true
        let projectOrderConfig = TOML.parseStrictly(text: settings.serializedConfig()).values
        check(
            projectOrderConfig["workspace.sort-projects-by-usage"] == .bool(true)
                && projectOrderConfig["workspace.sort-tabs-by-usage"] == nil && !settings.isAtDefaults,
            "project sorting can be exported independently")
        settings.applyImported(["workspace.sort-tabs-by-usage": .bool(true)])
        check(!settings.sortProjectsByUsage && settings.sortTabsByUsage, "import applies each sorting switch independently")
        settings.resetToDefaults()
        check(!settings.sortProjectsByUsage && !settings.sortTabsByUsage, "reset restores manual workspace order")
        check(
            !settings.browserAccessEnabled && settings.browserAccessInterface == "loopback" && settings.browserAccessPort == 7443,
            "browser access defaults remain local and disabled")
        check(settings.terminalRightClickAction == .contextMenu, "right-click keeps the context menu by default")
        check(settings.shellCompletions, "shell completions are enabled by default")
        check(settings.remotePasteUpload && settings.remoteDropUpload, "remote file uploads are enabled by default")
        check(
            settings.diffWrapLines && settings.fileTreeDragImport && settings.remoteFileWritesEnabled,
            "diff wrapping, file drag import and remote writes are enabled by default")
        check(
            settings.vimCommandHints && settings.restoreTerminalHistory && settings.notifyOnError,
            "new configurations use the enabled preference defaults")
        check(
            settings.protectEditorSaves && settings.recoverEditorDrafts && settings.quickTerminalEnabled && settings.commandHistoryEnabled
                && settings.terminalTextHints
                && settings.automaticallyApplyTerminalProfiles && settings.notifyOnAgentAttention
                && settings.notifyOnAgentCompletion && settings.showPullRequestStatus
                && settings.customAgentRecognitionRules && settings.agentScreenInference,
            "feature switches preserve existing behavior by default")
        check(settings.isAtDefaults, "fresh settings expose the correct reset state")
        try FeatureCommandSettingsTests.run()
        let paletteShortcut = CommandShortcut(character: "p", modifiers: [.command, .shift])
        let defaultShortcut = AppCommand.commandPalette.defaultShortcut
        check(settings.commandPaletteEnabled, "command palette defaults to enabled")
        check(!settings.serializedConfig().contains("command-palette.enabled"), "default palette switch is omitted")
        let firstManager = TerminalManager()
        let secondManager = TerminalManager()
        let paletteMenu = PaletteMenuFixture(manager: firstManager)
        let paletteItem = paletteMenu.menu.items[0]
        let defaultShortcutEvent = paletteKeyPress()
        let shortcutEvent = paletteKeyPress(shift: true)
        check(paletteMenu.menu.performKeyEquivalent(with: defaultShortcutEvent), "enabled menu consumes the default shortcut")
        settings.commandPaletteEnabled = false
        wait(
            { !firstManager.isCommandPaletteVisible && paletteItem.keyEquivalent.isEmpty },
            "disabling closes the palette and unbinds its menu")
        check(!paletteMenu.menu.performKeyEquivalent(with: defaultShortcutEvent), "disabled menu does not consume the default shortcut")
        check(!settings.isAtDefaults, "disabling the palette alone enables reset")
        check(
            settings.setCommandShortcut(paletteShortcut, for: .commandPalette) == nil, "palette shortcut can be customized while disabled")
        settings.commandPaletteEnabled = true
        wait({ paletteItem.keyEquivalentModifierMask == [.command, .shift] }, "enabling installs the configured shortcut")
        check(paletteMenu.menu.performKeyEquivalent(with: shortcutEvent), "enabled menu consumes its customized shortcut")
        check(firstManager.isCommandPaletteVisible && !secondManager.isCommandPaletteVisible, "menu opens only its target workspace")
        secondManager.toggleCommandPalette()
        check(firstManager.isCommandPaletteVisible && secondManager.isCommandPaletteVisible, "palette opens in both workspaces")
        settings.commandPaletteEnabled = false
        wait(
            { !firstManager.isCommandPaletteVisible && !secondManager.isCommandPaletteVisible && paletteItem.keyEquivalent.isEmpty },
            "disabling closes every workspace palette and clears the menu binding")
        firstManager.agentPalette.isPresented = true
        firstManager.toggleCommandPalette()
        check(firstManager.agentPalette.isPresented, "disabled calls do not dismiss the Agent palette")
        firstManager.agentPalette.isPresented = false
        secondManager.toggleCommandPalette()
        check(!paletteItem.isEnabled, "disabled palette menu rejects the shortcut")
        check(!paletteMenu.menu.performKeyEquivalent(with: shortcutEvent), "disabled menu does not consume the customized shortcut")
        paletteMenu.menu.performActionForItem(at: 0)
        check(!firstManager.isCommandPaletteVisible && !secondManager.isCommandPaletteVisible, "disabled menu and direct calls cannot open")
        wait(
            { TOML.parse(at: url)?["command-palette.enabled"] == .bool(false) },
            "disabled palette persists to the isolated config")
        let paletteConfig = TOML.parseStrictly(text: settings.serializedConfig()).values
        check(
            paletteConfig["command-palette.enabled"] == .bool(false)
                && paletteConfig["shortcuts.command-palette"] == .string(paletteShortcut.persistedValue),
            "export keeps the switch and custom shortcut independently")
        check(
            settings.setCommandShortcut(paletteShortcut, for: .newProject) == .command(.commandPalette),
            "disabled palette keeps existing shortcut conflict protection")
        settings.commandPaletteEnabled = true
        wait({ paletteItem.isEnabled && paletteItem.keyEquivalent == "p" }, "re-enabled menu restores its key equivalent")
        check(paletteMenu.menu.performKeyEquivalent(with: shortcutEvent), "re-enabled menu consumes the same custom shortcut")
        check(firstManager.isCommandPaletteVisible, "re-enabled menu opens the palette")
        check(settings.commandShortcut(for: .commandPalette) == paletteShortcut, "re-enabling preserves the custom shortcut")
        settings.applyImported(paletteConfig)
        wait({ !firstManager.isCommandPaletteVisible }, "imported disable closes the open palette")
        check(!settings.commandPaletteEnabled, "import restores the disabled preference")
        settings.resetToDefaults()
        check(
            settings.commandPaletteEnabled && settings.commandShortcut(for: .commandPalette) == defaultShortcut && settings.isAtDefaults,
            "reset enables the palette and restores default shortcuts")
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        let livePaletteConfig = try SettingsConfigFile.read(at: url)
        try (livePaletteConfig + "command-palette.enabled = false\nshortcuts.command-palette = \"\(paletteShortcut.persistedValue)\"\n")
            .write(to: url, atomically: true, encoding: .utf8)
        wait(
            { !settings.commandPaletteEnabled && settings.commandShortcut(for: .commandPalette) == paletteShortcut },
            "external reload applies disabled palette and custom shortcut")
        try (livePaletteConfig + "shortcuts.command-palette = \"\(paletteShortcut.persistedValue)\"\n")
            .write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.commandPaletteEnabled }, "omitted key restores the enabled default on live reload")
        wait(
            { paletteItem.isEnabled && paletteItem.keyEquivalentModifierMask == [.command, .shift] },
            "reload restores the custom menu binding")
        check(settings.commandShortcut(for: .commandPalette) == paletteShortcut, "reload re-enable retains the configured shortcut")
        paletteMenu.menu.performActionForItem(at: 0)
        secondManager.toggleCommandPalette()
        check(
            firstManager.isCommandPaletteVisible && secondManager.isCommandPaletteVisible,
            "both workspaces are open before external disable")
        try (livePaletteConfig + "command-palette.enabled = false\n").write(to: url, atomically: true, encoding: .utf8)
        wait(
            { !settings.commandPaletteEnabled && !firstManager.isCommandPaletteVisible && !secondManager.isCommandPaletteVisible },
            "external disable closes every workspace palette")
        settings.resetToDefaults()
        settings.remotePasteUpload = false
        settings.remoteDropUpload = false
        check(!settings.isAtDefaults, "remote upload switches enable reset")
        wait(
            { (try? String(contentsOf: url, encoding: .utf8))?.contains("terminal.remote-drop-upload = false") == true },
            "remote upload switches persist")
        let uploadConfig = TOML.parseStrictly(text: settings.serializedConfig()).values
        check(
            uploadConfig["terminal.remote-paste-upload"]?.bool == false
                && uploadConfig["terminal.remote-drop-upload"]?.bool == false, "remote upload preferences export as booleans")
        settings.remotePasteUpload = true
        settings.remoteDropUpload = true
        check(settings.isAtDefaults, "restoring remote upload switches clears reset state")
        check(settings.terminalPaddingColor == .extend, "padding keeps automatic extension by default")
        settings.terminalPaddingColor = .background
        check(!settings.isAtDefaults, "padding policy enables reset")
        check(
            settings.serializedConfig().contains("terminal.padding-color = \"background\""),
            "padding policy persists")
        settings.terminalPaddingColor = .extend
        check(settings.isAtDefaults, "default padding restores reset state")
        check(
            settings.promptQueueEnabled && !settings.promptQueueAutoDispatch,
            "prompt queues are enabled with explicit sending by default")
        settings.promptQueueEnabled = false
        settings.promptQueueAutoDispatch = true
        check(!settings.isAtDefaults, "prompt queue settings enable reset")
        let queueConfig = TOML.parseStrictly(text: settings.serializedConfig()).values
        check(
            queueConfig["terminal.prompt-queue-enabled"] == .bool(false)
                && queueConfig["terminal.prompt-queue-auto-dispatch"] == .bool(true),
            "prompt queue settings export even while automatic sending is disabled by the master switch")
        settings.promptQueueEnabled = true
        settings.promptQueueAutoDispatch = false
        check(
            settings.promptQueueEnabled && !settings.promptQueueAutoDispatch && settings.isAtDefaults,
            "manual queue defaults restore the reset state")
        settings.applyImported(queueConfig)
        check(
            !settings.promptQueueEnabled && settings.promptQueueAutoDispatch,
            "import restores both prompt queue settings")
        settings.promptQueueEnabled = true
        settings.promptQueueAutoDispatch = false
        settings.terminalRightClickAction = .paste
        check(!settings.isAtDefaults, "right-click paste enables reset")
        check(settings.serializedConfig().contains("terminal.right-click-action = \"paste\""), "right-click paste persists and exports")
        var rightClickConfig = TOML.parseStrictly(text: settings.serializedConfig()).values
        rightClickConfig["terminal.right-click-action"] = .string("copy-or-paste")
        settings.applyImported(rightClickConfig)
        check(settings.terminalRightClickAction == .copyOrPaste, "right-click copy or paste imports")
        rightClickConfig["terminal.right-click-action"] = .string("invalid")
        settings.applyImported(rightClickConfig)
        check(
            settings.terminalRightClickAction == .contextMenu && settings.isAtDefaults,
            "invalid right-click action restores the default menu")
        let legacyUsageKeys = ["ai.usage-enabled", "ai.claude-usage-enabled", "ai.codex-usage-enabled"]
        let usageIntegrations = IntegrationFixture.operations
        let defaultUsageConfig = TOML.parseStrictly(text: settings.serializedConfig()).values
        for enabled in [true, false] {
            var usageConfig = defaultUsageConfig
            for key in legacyUsageKeys { usageConfig[key] = .bool(enabled) }
            settings.applyImported(usageConfig)
            check(settings.isAtDefaults, "removed account usage settings do not change the reset state")
            let usageExport = TOML.parseStrictly(text: settings.serializedConfig()).values
            check(
                legacyUsageKeys.allSatisfy { usageExport[$0] == nil },
                "removed account usage settings are ignored on import and omitted from export")
        }
        check(
            IntegrationFixture.operations == usageIntegrations,
            "legacy account usage settings never change agent lifecycle integration")
        check(settings.keepAwakeMode == .off, "sleep prevention is off by default")
        check(
            settings.sidebarDoubleClickNewSession,
            "empty-space gesture is enabled by default")
        check(
            settings.newSessionDirectoryPolicy == .current && settings.newSessionCustomDirectory.isEmpty,
            "new sessions inherit their current context by default")
        settings.newSessionDirectoryPolicy = .project
        check(!settings.isAtDefaults, "directory policy enables reset")
        settings.newSessionDirectoryPolicy = .current
        settings.newSessionCustomDirectory = "~/work"
        check(!settings.isAtDefaults, "retained custom directory enables reset")
        settings.newSessionCustomDirectory = ""
        check(settings.isAtDefaults, "directory preferences restore default state")
        check(
            settings.mouseScrollMultiplier == 1 && settings.trackpadScrollMultiplier == 1,
            "device scrolling preserves the existing speed by default")
        check(!settings.serializedConfig().contains("scroll-multiplier"), "default scroll multipliers are omitted")
        settings.mouseScrollMultiplier = 0.1
        settings.trackpadScrollMultiplier = 10
        check(!settings.isAtDefaults, "scrolling preferences enable reset")
        var scrollConfig = TOML.parseStrictly(text: settings.serializedConfig()).values
        check(
            scrollConfig["terminal.mouse-scroll-multiplier"]?.double == 0.1
                && scrollConfig["terminal.trackpad-scroll-multiplier"]?.double == 10,
            "independent device scrolling values persist")
        for invalid in [Double.nan, .infinity, -.infinity, 0, -1, 10.1] {
            scrollConfig["terminal.mouse-scroll-multiplier"] = .number(invalid)
            scrollConfig["terminal.trackpad-scroll-multiplier"] = .number(invalid)
            settings.applyImported(scrollConfig)
            check(
                settings.mouseScrollMultiplier == 1 && settings.trackpadScrollMultiplier == 1,
                "invalid imported scroll multipliers restore compatible defaults")
        }
        settings.mouseScrollMultiplier = .nan
        settings.trackpadScrollMultiplier = .infinity
        check(settings.isAtDefaults, "invalid direct scroll settings are normalized before persistence")
        settings.keepAwakeMode = .whileRunning
        check(!settings.isAtDefaults, "sleep prevention enables reset")
        check(settings.serializedConfig().contains("keep-awake = \"on\""), "sleep mode persists")
        var sleepConfig = TOML.parseStrictly(text: settings.serializedConfig()).values
        sleepConfig["keep-awake"] = .string("agents")
        let sleepIntegrations = IntegrationFixture.operations
        settings.applyImported(sleepConfig)
        check(settings.keepAwakeMode == .whileAgentsWork, "import changes the sleep mode")
        check(IntegrationFixture.operations == sleepIntegrations, "sleep mode does not reinstall agent integrations")
        sleepConfig["keep-awake"] = .string("invalid")
        settings.applyImported(sleepConfig)
        check(settings.keepAwakeMode == .off && settings.isAtDefaults, "invalid sleep mode falls back to off")
        settings.shellCompletions = false
        check(!settings.isAtDefaults, "disabled completions enable reset")
        wait(
            { (try? String(contentsOf: url, encoding: .utf8))?.contains("terminal.shell-completions = false") == true },
            "completion preference persists")
        var completionConfig = TOML.parse(at: url) ?? [:]
        completionConfig["terminal.shell-completions"] = .bool(true)
        settings.applyImported(completionConfig)
        check(settings.shellCompletions, "import restores the completion preference")
        check(settings.isAtDefaults, "restored completions restore default state")
        check(settings.terminalTerm == "xterm-256color", "missing TERM preserves the existing default")
        check(
            settings.setTerminalTerm("screen-256color") && !settings.isAtDefaults,
            "valid terminal type applies and enables reset")
        let termConfig = settings.serializedConfig()
        check(
            TOML.parseStrictly(text: termConfig).values["terminal.term"]?.string == "screen-256color",
            "terminal type serializes without losing its identity")
        for invalidTerm in [
            "", "xterm\nother", " xterm", "xterm ", "xterm/256", "xterm;echo", "xterm\0", "终端", String(repeating: "x", count: 129),
        ] {
            check(
                !settings.setTerminalTerm(invalidTerm) && settings.terminalTerm == "screen-256color"
                    && settings.terminalTermIsInvalid, "invalid terminal type preserves the previous setting")
            check(settings.serializedConfig() == termConfig, "invalid UI values never reach the saved file")
            var invalidConfig = TOML.parseStrictly(text: termConfig).values
            invalidConfig["terminal.term"] = .string(invalidTerm)
            settings.applyImported(invalidConfig)
            check(
                settings.terminalTerm == "screen-256color" && settings.terminalTermIsInvalid,
                "invalid imported terminal type retains the previous value and reports an error")
        }
        var wrongTypeConfig = TOML.parseStrictly(text: termConfig).values
        wrongTypeConfig["terminal.term"] = .number(42)
        settings.applyImported(wrongTypeConfig)
        check(
            settings.terminalTerm == "screen-256color" && settings.terminalTermIsInvalid,
            "wrong TOML type cannot erase the last valid terminal identity")
        settings.applyImported(TOML.parseStrictly(text: termConfig).values)
        check(
            settings.terminalTerm == "screen-256color" && !settings.terminalTermIsInvalid,
            "exported terminal type imports through production settings")
        check(
            settings.setTerminalTerm("A0.-_+") && settings.setTerminalTerm(String(repeating: "a", count: 128)),
            "allowed ASCII punctuation and length boundary are supported")
        settings.resetToDefaults()
        check(
            settings.terminalTerm == "xterm-256color" && settings.isAtDefaults
                && !settings.serializedConfig().contains("terminal.term"), "reset omits the default terminal type")
        settings.fileTreeDragImport = false
        check(!settings.isAtDefaults, "disabled file import enables reset")
        wait(
            { (try? String(contentsOf: url, encoding: .utf8))?.contains("files.drag-import = false") == true },
            "file import preference persists")
        let importConfig = TOML.parse(at: url) ?? [:]
        settings.fileTreeDragImport = true
        settings.applyImported(importConfig)
        check(!settings.fileTreeDragImport && !settings.isAtDefaults, "import preserves disabled file drag setting")
        settings.resetToDefaults()
        check(settings.fileTreeDragImport && settings.isAtDefaults, "reset enables file drag import")
        check(settings.remoteFileWritesEnabled, "remote writes are enabled by default")
        settings.remoteFileWritesEnabled = false
        check(!settings.isAtDefaults, "disabled remote writes enable reset")
        wait(
            { (try? String(contentsOf: url, encoding: .utf8))?.contains("files.remote-write-enabled = false") == true },
            "remote write preference persists")
        let remoteWriteConfig = TOML.parse(at: url) ?? [:]
        settings.remoteFileWritesEnabled = true
        settings.applyImported(remoteWriteConfig)
        check(!settings.remoteFileWritesEnabled && !settings.isAtDefaults, "import preserves disabled remote writes")
        settings.resetToDefaults()
        check(settings.remoteFileWritesEnabled && settings.isAtDefaults, "reset enables remote writes")
        settings.commandShortcuts[.newSession] = CommandShortcut(persistedValue: "u7a:cmd+shift")!
        check(!settings.isAtDefaults, "shortcut overrides enable reset")
        settings.resetCommandShortcuts()
        check(settings.isAtDefaults, "reset shortcuts restore default state")
        let shortcutDefaults = settings.commandShortcuts
        check(settings.setCommandShortcut(nil, for: .commandPalette) == nil, "a default shortcut can be cleared")
        let clearedShortcuts = TOML.parseStrictly(text: settings.serializedConfig()).values
        check(clearedShortcuts["shortcuts.command-palette"] == .bool(false), "an empty binding persists without changing feature state")
        settings.restoreDefaultCommandShortcut(for: .commandPalette)
        check(
            settings.resolvedCommandShortcut(for: .commandPalette) == AppCommand.commandPalette.defaultShortcut,
            "restoring a binding removes only its override")
        check(
            settings.setCommandShortcut(AppCommand.openTerminalHint.defaultShortcut, for: .openTerminalHint) == nil,
            "an existing reserved default remains restorable")
        settings.applyImported([
            "shortcuts.new-session": .string("u79:cmd+opt+shift"),
            "shortcuts.new-project": .string("u79:cmd+opt+shift"),
        ])
        check(
            settings.resolvedCommandShortcut(for: .newProject) == CommandShortcut(character: "y", modifiers: [.command, .option, .shift])
                && settings.resolvedCommandShortcut(for: .newSession) == AppCommand.newSession.defaultShortcut,
            "import resolves conflicting overrides deterministically and preserves the stable default")
        settings.applyImported([:])
        check(settings.commandShortcuts == shortcutDefaults, "import reset removes shortcut overrides")

        let specialKeys: [(String, String)] = [("\u{f700}", "↑"), ("\u{f701}", "↓"), ("\r", "↩"), ("\t", "⇥"), ("\u{f704}", "F1")]
        for (key, label) in specialKeys {
            let shortcut = CommandShortcut(character: Character(key), modifiers: .command)
            check(
                shortcut.isValid && shortcut.displayString == "⌘" + label,
                "special shortcut label round-trips: \(label)")
            check(
                CommandShortcut(persistedValue: shortcut.persistedValue) == shortcut,
                "special shortcut TOML round-trips: \(label)")
        }
        settings.setTerminalOutputTriggersEnabled(true)
        check(
            settings.terminalOutputTriggers.enabled && settings.serializedConfig().contains("terminal.output-triggers.enabled = true"),
            "command setting updates the real output trigger flag")
        settings.setTerminalOutputTriggersEnabled(false)
        settings.quickTerminalEnabled = false
        check(
            settings.setCommandShortcut(
                CommandShortcut(character: "i", modifiers: [.command]),
                for: .newSession) == .quickTerminal,
            "disabled Quick Terminal still reserves its chord for re-enabling")
        check(settings.commandShortcuts.isEmpty, "conflicting recording preserves core shortcuts")
        settings.quickTerminalEnabled = true
        spin(0.4)
        let configuration = """
            app-icon = "light"
            app-presence = "dock-and-menu-bar"
            theme = "dark"
            theme-dark = "Dracula"
            theme-light = "GitHub"
            terminal.theme-only = true
            terminal.minimum-contrast = 7.25
            font-family = "Fixture Mono"
            terminal.font-fallback-family = "Fixture CJK"
            font-size = 19
            sidebar.font-size = 18
            sidebar.double-click-new-session = false
            interface.scale = 1.3
            toolbar.visibility = "always"
            git.proxy-enabled = true
            git.proxy = "socks5h://127.0.0.1:1080"
            terminal.font-thicken = true
            terminal.font-thicken-strength = 99
            terminal.line-height = 1.4
            terminal.mouse-scroll-multiplier = 2.5
            terminal.trackpad-scroll-multiplier = 0.5
            terminal.cell-width = 1.35
            terminal.font-features = "ss01, zero=1"
            terminal.font-ligatures = false
            terminal.cursor-shape = "underline"
            terminal.cursor-blinking = false
            terminal.macos-option-as-alt = true
            terminal.bell = false
            terminal.vim-command-hints = true
            terminal.shift-enter-newline = false
            editor.wrap-lines = false
            editor.diff-wrap-lines = true
            editor.protect-saves = false
            editor.recover-drafts = false
            editor.external-editor = "zed"
            terminal.restore-history = true
            terminal.preserve-sessions = true
            terminal.confirm-close = true
            terminal.confirm-worktree-on-close = true
            terminal.confirm-unsafe-paste = true
            terminal.copy-on-select = false
            terminal.remote-paste-upload = false
            terminal.remote-drop-upload = false
            terminal.right-click-action = "paste"
            terminal.focus-follows-mouse = true
            terminal.background-opacity = 0.6
            terminal.background-blur = true
            terminal.padding-color = "always"
            terminal.notify-finish-seconds = 30
            terminal.notify-on-error = true
            terminal.command-history = false
            terminal.text-hints = false
            terminal.prompt-queue-enabled = false
            terminal.prompt-queue-auto-dispatch = true
            terminal.auto-profiles = false
            quick-terminal.enabled = false
            quick-terminal.size = 0.5
            quick-terminal.opacity = 0.8
            quick-terminal.shortcut = "40:256"
            quick-terminal.mode = "fresh"
            shortcuts.new-session = "u79:cmd+opt+shift"
            panes.show-focus-ring = false
            panes.focus-ring-opacity = 0.4
            ai.enabled = false
            ai.resume-conversations = false
            ai.custom-recognition-rules = false
            ai.screen-inference = false
            ai.notify-on-attention = false
            ai.notify-on-completion = false
            ai.usage-enabled = true
            ai.claude-usage-enabled = false
            ai.codex-usage-enabled = false
            git.pull-request-status = false
            terminal.backend = "alacritty"
            terminal.term = "screen-256color"
            terminal.startup-program = "/bin/zsh"
            terminal.startup-arguments = "-l"
            terminal.new-session-directory = "custom"
            terminal.custom-directory = "~/work"
            browser.content-blocking = false
            browser.filter-lists = "https://example.test/filter.txt"
            browser-access.enabled = true
            browser-access.interface = "en0|192.168.0.10"
            browser-access.port = 8443
            terminal.profiles.0.id = "71DA4706-872C-4D96-ACDC-3FC8201F86B7"
            terminal.profiles.0.name = "Fixture profile"
            terminal.profiles.0.directory = "/tmp/*"
            terminal.profiles.0.font-size = 18
            terminal.profiles.0.environment.MODE = "profile"

            """
        let parsed = TOML.parseStrictly(text: configuration)
        check(parsed.malformed == nil, "fixture is valid config")
        let oldThemeReloads = Theme.reloads
        let oldHotkeyReloads = GlobalTerminalOverlay.shared.hotkeyReloads
        settings.applyImported(parsed.values)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        let imported = settings.serializedConfig()
        let written = try SettingsConfigFile.read(at: url)
        check(written == imported, "import saves final state once")
        check(
            settings.terminalProfiles.first?.appearance.fontSize == 18,
            "profiles import through production settings")
        check(
            settings.newSessionDirectoryPolicy == .custom && settings.newSessionCustomDirectory == "~/work",
            "directory policy and path import without discarding unavailable folders")
        check(
            settings.terminalProfiles.first?.launchSettings.environment["MODE"] == "profile",
            "profile launch settings round trip through config")
        let roundTrip = TOML.parseStrictly(text: imported).values
        check(
            settings.browserAccessEnabled && settings.browserAccessInterface == "en0|192.168.0.10"
                && settings.browserAccessPort == 8443, "browser access configuration imports and persists")
        check(settings.terminalPaddingColor == .always, "import applies padding policy")
        check(settings.terminalTerm == "screen-256color", "terminal type imports into production settings")
        check(settings.terminalCellWidth == 1.35, "column spacing imports into production settings")
        check(settings.terminalMinimumContrast == 7.25, "contrast imports into production settings")
        check(
            settings.fontFeatures == "ss01, zero=1" && !settings.fontLigatures,
            "font features compose with column spacing through import and reload")
        check(settings.focusFollowsMouse && !settings.isAtDefaults, "pointer focus imports and changes default state")
        check(settings.confirmTerminalClose, "terminal close confirmation imports")
        check(settings.confirmWorktreeOnClose, "worktree close confirmation imports")
        check(settings.confirmUnsafePaste, "unsafe paste confirmation imports")
        check(!settings.remotePasteUpload && !settings.remoteDropUpload, "import applies both remote upload preferences")
        check(settings.diffWrapLines, "diff line wrapping imports through production settings")
        check(settings.terminalRightClickAction == .paste, "right-click action survives the full settings round trip")
        check(GitProxy.address == "socks5h://127.0.0.1:1080", "imported Git proxy reaches Git processes")
        for (key, value) in parsed.values {
            if legacyUsageKeys.contains(key) {
                check(roundTrip[key] == nil, "removed account usage settings do not persist: \(key)")
            } else {
                check(roundTrip[key] == value, "all persisted keys import and serialize: \(key)")
            }
        }
        check(Theme.reloads == oldThemeReloads + 1, "import combines theme reloads")
        check(GlobalTerminalOverlay.shared.hotkeyReloads == oldHotkeyReloads + 1, "import updates hotkey once")
        check(settings.commandShortcuts[.newSession]?.persistedValue == "u79:cmd+opt+shift", "menu shortcuts import")
        check(
            IntegrationFixture.operations == [
                "integrations-preflight-uninstall", "hooks-preflight-uninstall", "skill-uninstall", "integrations-uninstall",
                "hooks-uninstall",
            ], "import AI disable uses production lifecycle order")

        let importedIntegrations = IntegrationFixture.operations
        var withoutAI = parsed.values
        withoutAI.removeValue(forKey: "ai.enabled")
        settings.applyImported(withoutAI)
        check(!settings.aiEnabled, "import without AI preference preserves the current choice")
        check(IntegrationFixture.operations == importedIntegrations, "omitted imported AI preference does not reinstall")

        spin(0.4)
        let unchanged = changes
        let unchangedThemeReloads = Theme.reloads
        let unchangedHotkeyReloads = GlobalTerminalOverlay.shared.hotkeyReloads
        let unchangedIntegrations = IntegrationFixture.operations
        let decorated = "# preserve my hand edit\n" + imported + "unknown.example = true\n"
        try decorated.write(to: url, atomically: true, encoding: .utf8)
        spin(0.7)
        check(changes == unchanged, "same settings do not publish changes")
        check(Theme.reloads == unchangedThemeReloads, "same themes do not reload")
        check(GlobalTerminalOverlay.shared.hotkeyReloads == unchangedHotkeyReloads, "same shortcut does not re-register")
        check(IntegrationFixture.operations == unchangedIntegrations, "same AI setting does not reinstall")
        check(try SettingsConfigFile.read(at: url) == decorated, "external edits retain comments and unknown keys without writing back")

        let changed = decorated.replacingOccurrences(of: "font-size = 19", with: "font-size = 20")
        try changed.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.fontSize == 20 }, "external font edit applies")
        check(changes == unchanged + 1, "single setting edit publishes once")
        check(try SettingsConfigFile.read(at: url) == changed, "external update does not rewrite source")
        let paddingChanged = changed.replacingOccurrences(
            of: "terminal.padding-color = \"always\"",
            with: "terminal.padding-color = \"background\"")
        try paddingChanged.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalPaddingColor == .background }, "external padding edit applies")
        check(try SettingsConfigFile.read(at: url) == paddingChanged, "padding reload preserves source")
        let paddingInvalid = changed.replacingOccurrences(
            of: "terminal.padding-color = \"always\"",
            with: "terminal.padding-color = \"invalid\"")
        try paddingInvalid.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalPaddingColor == .extend }, "invalid padding policy falls back to automatic")
        let directoryChanged = changed.replacingOccurrences(
            of: "terminal.new-session-directory = \"custom\"",
            with: "terminal.new-session-directory = \"home\"")
        try directoryChanged.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.newSessionDirectoryPolicy == .home }, "external directory policy edit applies")
        let invalidPolicy = directoryChanged.replacingOccurrences(
            of: "terminal.new-session-directory = \"home\"",
            with: "terminal.new-session-directory = \"unknown\"")
        try invalidPolicy.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.newSessionDirectoryPolicy == .current }, "unknown policy preserves the compatible current default")
        let termChanged = changed.replacingOccurrences(of: "terminal.term = \"screen-256color\"", with: "terminal.term = \"vt100\"")
        try termChanged.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalTerm == "vt100" }, "external terminal type edit applies")
        let invalidTermEdit = termChanged.replacingOccurrences(of: "terminal.term = \"vt100\"", with: "terminal.term = \"xterm\\nother\"")
        try invalidTermEdit.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalTermIsInvalid }, "invalid external terminal type reports an error")
        check(settings.terminalTerm == "vt100", "invalid external terminal type preserves the last valid value")
        check(try SettingsConfigFile.read(at: url) == invalidTermEdit, "invalid external TERM edit does not overwrite the user's buffer")
        check(
            settings.setTerminalTerm("vt100") && !settings.terminalTermIsInvalid,
            "accepting the unchanged terminal type clears the external edit error")
        wait(
            { TOML.parse(at: url)?["terminal.term"]?.string == "vt100" },
            "accepting the unchanged terminal type repairs the invalid file value")
        try invalidTermEdit.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalTermIsInvalid }, "another invalid external TERM edit reports an error")
        try changed.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalTerm == "screen-256color" && !settings.terminalTermIsInvalid }, "valid external TERM clears the error")
        let enabledQueue = changed.replacingOccurrences(
            of: "terminal.prompt-queue-enabled = false", with: "terminal.prompt-queue-enabled = true"
        )
        .replacingOccurrences(of: "terminal.prompt-queue-auto-dispatch = true", with: "terminal.prompt-queue-auto-dispatch = false")
        try enabledQueue.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.promptQueueEnabled && !settings.promptQueueAutoDispatch }, "external edit restores manual queue mode")
        check(try SettingsConfigFile.read(at: url) == enabledQueue, "queue reload keeps external configuration intact")
        let changedScroll = enabledQueue.replacingOccurrences(
            of: "terminal.mouse-scroll-multiplier = 2.5", with: "terminal.mouse-scroll-multiplier = 0.1")
        try changedScroll.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.mouseScrollMultiplier == 0.1 }, "external mouse scroll edit applies live")
        check(settings.trackpadScrollMultiplier == 0.5, "mouse scroll reload leaves trackpad independent")
        let rightClickChanged = changedScroll.replacingOccurrences(
            of: "terminal.right-click-action = \"paste\"", with: "terminal.right-click-action = \"copy-or-paste\"")
        try rightClickChanged.write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalRightClickAction == .copyOrPaste }, "external right-click edit applies to live settings")
        check(try SettingsConfigFile.read(at: url) == rightClickChanged, "external right-click update does not rewrite source")
        let usageChangeCount = changes
        let usageIntegrationsBeforeReload = IntegrationFixture.operations
        let usageChanged = rightClickChanged + "ai.usage-enabled = true\nai.claude-usage-enabled = true\nai.codex-usage-enabled = true\n"
        try usageChanged.write(to: url, atomically: true, encoding: .utf8)
        spin(0.7)
        check(
            changes == usageChangeCount && IntegrationFixture.operations == usageIntegrationsBeforeReload,
            "external legacy usage settings do not publish changes or alter agent integrations")
        let usageReloadExport = TOML.parseStrictly(text: settings.serializedConfig()).values
        check(
            legacyUsageKeys.allSatisfy { usageReloadExport[$0] == nil },
            "legacy usage settings remain omitted after external reload")
        check(try SettingsConfigFile.read(at: url) == usageChanged, "usage reload preserves the edited file")
        check(
            settings.mouseScrollMultiplier == 0.1 && settings.trackpadScrollMultiplier == 0.5,
            "usage reload retains both independent scrolling choices")
        check(settings.terminalRightClickAction == .copyOrPaste, "usage reload retains the right-click action")
        for invalid in [
            "font-size = 23\nunfinished", "font-size = 23\ntheme = \"dark\" junk", "font-size = 23\n[]",
            "font-size = 23\nsidebar.font-size = nan",
        ] {
            try invalid.write(to: url, atomically: true, encoding: .utf8)
            spin(0.6)
            check(settings.fontSize == 20, "invalid editor buffer keeps last valid settings")
        }

        try FileManager.default.removeItem(at: url)
        spin(0.5)
        check(settings.fontSize == 20, "deleted config keeps last valid settings")
        let withAI = changed.replacingOccurrences(of: "ai.enabled = false", with: "ai.enabled = true")
        IntegrationFixture.failPreflight = true
        try withAI.write(to: url, atomically: true, encoding: .utf8)
        wait({ IntegrationFixture.operations.last == "integrations-preflight-install" }, "external edit attempts AI preflight")
        check(!settings.aiEnabled, "failed preflight never applies AI flag")
        check(IntegrationFixture.operations.last == "integrations-preflight-install", "failed preflight stops install")
        check(try SettingsConfigFile.read(at: url) == withAI, "failed external preflight does not overwrite user config")
        IntegrationFixture.failPreflight = false
        try (withAI + "# retry\n").write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.aiEnabled }, "valid external AI enable reaches lifecycle")
        check(
            Array(IntegrationFixture.operations.suffix(5)) == [
                "integrations-preflight-install", "hooks-preflight-install", "skill-install", "integrations-install", "hooks-install",
            ], "external enable follows production preflight order")

        try "".write(to: url, atomically: true, encoding: .utf8)
        spin(0.4)
        check(settings.fontSize == 20, "transient empty editor file preserves current values")
        wait(
            { settings.fontSize == AppSettings.defaultFontSize && settings.commandShortcuts.isEmpty },
            "stable empty file applies existing-file defaults")
        check(
            !settings.vimCommandHints && !settings.restoreTerminalHistory && !settings.notifyOnError,
            "empty existing config preserves the legacy omitted-key defaults")
        check(!settings.focusFollowsMouse, "pointer focus resets on external config reload")
        check(!settings.confirmTerminalClose, "omitted terminal close confirmation defaults to off on reload")
        check(!settings.confirmWorktreeOnClose, "omitted worktree close confirmation defaults to off on reload")
        check(!settings.confirmUnsafePaste, "omitted unsafe paste confirmation defaults to off on reload")
        check(settings.remotePasteUpload && settings.remoteDropUpload, "omitted remote upload preferences restore compatible defaults")
        check(
            !settings.browserAccessEnabled && settings.browserAccessInterface == "loopback" && settings.browserAccessPort == 7443,
            "empty external config closes browser access and resets network configuration")
        check(settings.terminalMinimumContrast == 3, "omitted contrast restores the compatible default")
        check(
            settings.diffWrapLines && settings.fileTreeDragImport && settings.remoteFileWritesEnabled,
            "omitted file preferences restore enabled defaults on external reload")
        check(
            settings.sidebarDoubleClickNewSession,
            "omitted sidebar gesture key restores the default on external reload")
        check(
            settings.newSessionDirectoryPolicy == .current && settings.newSessionCustomDirectory.isEmpty,
            "empty config resets both directory preferences")
        check(
            settings.terminalTerm == "xterm-256color" && !settings.terminalTermIsInvalid,
            "missing terminal type on reload restores the compatible default")
        check(
            settings.promptQueueEnabled && !settings.promptQueueAutoDispatch,
            "omitted queue settings restore explicit sending without automatic replay")
        check(
            settings.mouseScrollMultiplier == 1 && settings.trackpadScrollMultiplier == 1,
            "omitted scroll preferences restore compatible defaults on reload")
        check(settings.terminalRightClickAction == .contextMenu, "omitted right-click action restores the menu on external reload")
        check(
            !settings.gitProxyEnabled && settings.gitProxyAddress == GitProxy.defaultAddress && GitProxy.address == nil,
            "Git proxy resets to off with the default address prefilled")
        check(try SettingsConfigFile.read(at: url) == "", "default reload leaves empty source unchanged")
        check(
            settings.protectEditorSaves && settings.recoverEditorDrafts && settings.quickTerminalEnabled && settings.commandHistoryEnabled
                && settings.terminalTextHints
                && settings.automaticallyApplyTerminalProfiles && settings.notifyOnAgentAttention
                && settings.notifyOnAgentCompletion && settings.showPullRequestStatus
                && settings.customAgentRecognitionRules && settings.agentScreenInference,
            "omitted feature switches restore compatible defaults on external reload")
        let disabledFilePreferences = "editor.diff-wrap-lines = false\nfiles.drag-import = false\nfiles.remote-write-enabled = false\n"
        try disabledFilePreferences.write(to: url, atomically: true, encoding: .utf8)
        wait(
            { !settings.diffWrapLines && !settings.fileTreeDragImport && !settings.remoteFileWritesEnabled },
            "external reload preserves explicitly disabled file preferences")
        check(
            try SettingsConfigFile.read(at: url) == disabledFilePreferences,
            "file preference reload preserves the external config")

        settings.resetToDefaults()
        check(settings.isAtDefaults, "reset covers every configurable preference")
        settings.confirmTerminalClose = true
        check(!settings.isAtDefaults, "terminal close confirmation enables reset")
        check(
            TOML.parseStrictly(text: settings.serializedConfig()).values["terminal.confirm-close"] == .bool(true), "terminal close persists"
        )
        settings.resetToDefaults()
        check(!settings.confirmTerminalClose, "reset disables terminal close confirmation")
        settings.confirmWorktreeOnClose = true
        check(!settings.isAtDefaults, "worktree close confirmation enables reset")
        check(
            TOML.parseStrictly(text: settings.serializedConfig()).values["terminal.confirm-worktree-on-close"] == .bool(true),
            "worktree close confirmation persists")
        settings.resetToDefaults()
        check(!settings.confirmWorktreeOnClose, "reset disables worktree close confirmation")
        settings.confirmUnsafePaste = true
        check(!settings.isAtDefaults, "unsafe paste confirmation enables reset")
        check(
            TOML.parseStrictly(text: settings.serializedConfig()).values["terminal.confirm-unsafe-paste"] == .bool(true),
            "unsafe paste confirmation persists"
        )
        settings.resetToDefaults()
        check(!settings.confirmUnsafePaste, "reset disables unsafe paste confirmation")
        settings.browserAccessEnabled = true
        check(!settings.isAtDefaults, "browser access enables reset")
        settings.resetToDefaults()
        check(
            !settings.browserAccessEnabled && !settings.preserveTerminalSessions,
            "reset disables sharing without enabling persistent sessions")
        settings.diffWrapLines = false
        check(!settings.isAtDefaults, "disabled diff line wrapping enables reset")
        let diffConfig = TOML.parseStrictly(text: settings.serializedConfig()).values
        check(diffConfig["editor.diff-wrap-lines"] == .bool(false), "disabled diff wrapping exports explicitly")
        settings.diffWrapLines = true
        settings.applyImported(diffConfig)
        check(!settings.diffWrapLines, "import preserves disabled diff wrapping")
        settings.resetToDefaults()
        check(settings.diffWrapLines && settings.isAtDefaults, "reset restores wrapped diff lines")
        check(settings.terminalPaddingColor == .extend, "reset restores automatic padding")
        let featureSwitches: [ReferenceWritableKeyPath<AppSettings, Bool>] = [
            \.protectEditorSaves, \.recoverEditorDrafts, \.quickTerminalEnabled, \.commandHistoryEnabled, \.terminalTextHints,
            \.promptQueueEnabled,
            \.automaticallyApplyTerminalProfiles, \.notifyOnAgentAttention,
            \.notifyOnAgentCompletion, \.showPullRequestStatus, \.sidebarDoubleClickNewSession,
            \.remotePasteUpload, \.remoteDropUpload,
            \.customAgentRecognitionRules, \.agentScreenInference,
        ]
        for keyPath in featureSwitches {
            settings[keyPath: keyPath] = false
            check(!settings.isAtDefaults, "each feature switch enables reset")
            settings[keyPath: keyPath] = true
        }
        check(settings.isAtDefaults, "restored feature switches restore default state")

        for ratio in [1.0, 3, 7, 21, 7.25] {
            settings.terminalMinimumContrast = ratio
            let exported = TOML.parseStrictly(text: settings.serializedConfig()).values
            check(
                exported["terminal.minimum-contrast"]?.double == (ratio == 3 ? nil : ratio),
                "contrast serializes with locale-independent numeric syntax")
            settings.applyImported(exported)
            check(settings.terminalMinimumContrast == ratio, "contrast import/export round trip")
            check(settings.isAtDefaults == (ratio == 3), "contrast participates in the reset state")
        }
        settings.terminalMinimumContrast = 7.256
        check(settings.terminalMinimumContrast == 7.26, "contrast uses shared hundredth precision")
        for invalid in [Double.nan, Double.infinity, -Double.infinity, 0, 0.99, 21.01, 100] {
            settings.terminalMinimumContrast = invalid
            check(settings.terminalMinimumContrast == 3, "invalid direct contrast restores the default")
            settings.applyImported(["terminal.minimum-contrast": .number(invalid)])
            check(settings.terminalMinimumContrast == 3, "invalid imported contrast restores the default")
        }
        settings.resetToDefaults()
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        spin(0.4)
        let baseline = try SettingsConfigFile.read(at: url)
        try (baseline + "terminal.minimum-contrast = 1\n").write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalMinimumContrast == 1 }, "external contrast edit disables ANSI adjustment")
        try (baseline + "[terminal]\nminimum-contrast = 21\n").write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalMinimumContrast == 21 }, "table-style contrast edit applies live")
        try (baseline + "terminal.minimum-contrast = nan\n").write(to: url, atomically: true, encoding: .utf8)
        spin(0.6)
        check(settings.terminalMinimumContrast == 21, "malformed contrast editor buffer retains last valid config")
        try (baseline + "terminal.minimum-contrast = 22\n").write(to: url, atomically: true, encoding: .utf8)
        wait({ settings.terminalMinimumContrast == 3 }, "out-of-range external contrast restores the default")
        settings.terminalMinimumContrast = 7
        settings.resetToDefaults()
        check(settings.terminalMinimumContrast == 3 && settings.isAtDefaults, "reset restores minimum contrast")

        settings.terminalCellWidth = 1.333
        check(
            settings.terminalCellWidth == 1.33 && !settings.isAtDefaults,
            "column spacing uses shared whole percentages and enables reset")
        for invalidWidth in [Double.nan, Double.infinity, 0.5, 3] {
            settings.terminalCellWidth = invalidWidth
            check(settings.terminalCellWidth == 1, "invalid direct spacing restores native width")
            settings.applyImported(["terminal.cell-width": .number(invalidWidth)])
            check(settings.terminalCellWidth == 1, "invalid imported spacing restores native width")
        }
        settings.terminalCellWidth = 1.5
        settings.fontFeatures = "ss01, zero=1"
        settings.fontLigatures = false
        settings.resetFont()
        check(
            settings.terminalCellWidth == 1 && !settings.serializedConfig().contains("terminal.cell-width"),
            "font reset restores column spacing and omits the default config key")
        check(
            settings.fontFeatures.isEmpty && settings.fontLigatures,
            "font reset also restores features after combined spacing changes")

        for size in 8 ... 32 { settings.fontSize = Double(size) }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        check(TOML.parse(at: url)?["font-size"]?.double == 32, "termination flush saves last UI update")
        check(Theme.reloads == unchangedThemeReloads + 1, "reset reloads changed themes once")
        try checkLineEndings(settings: settings, url: url)
        try checkTableComments(settings: settings, url: url)
        print(
            "SettingsReload: all \(parsed.values.count) config keys, changed-only publication, theme/hotkey batching, invalid/delete/empty edits, AI contracts, CRLF/CR/BOM TOML handling and termination flush passed"
        )
        withExtendedLifetime(observation) {}
    }

    @MainActor private static func checkLineEndings(settings: AppSettings, url: URL) throws {
        let lfConfig = [
            "# Windows-edited config fixture",
            "",
            "font-size = 21",
            "font-family = \"CRLF Mono\" # inline comment",
            "",
            "[terminal]",
            "minimum-contrast = 6.5",
            "font-ligatures = false",
            "cursor-shape = \"block\"",
            "term = \"vt100\"",
            "",
        ].joined(separator: "\n")
        let crlfConfig = lfConfig.replacingOccurrences(of: "\n", with: "\r\n")
        let crConfig = lfConfig.replacingOccurrences(of: "\n", with: "\r")
        let bomCrlfConfig = "\u{FEFF}" + crlfConfig

        let lfParsed = TOML.parseStrictly(text: lfConfig)
        check(lfParsed.malformed == nil, "LF fixture parses cleanly")
        let crlfParsed = TOML.parseStrictly(text: crlfConfig)
        check(
            crlfParsed.malformed == nil && crlfParsed.values == lfParsed.values,
            "CRLF config parses identically to LF in strict text mode")
        let crParsed = TOML.parseStrictly(text: crConfig)
        check(
            crParsed.malformed == nil && crParsed.values == lfParsed.values,
            "standalone CR config parses identically to LF")
        let bomCrlfParsed = TOML.parseStrictly(text: bomCrlfConfig)
        check(
            bomCrlfParsed.malformed == nil && bomCrlfParsed.values == lfParsed.values,
            "UTF-8 BOM + CRLF config parses identically to LF")

        let fixtureURL = url.deletingLastPathComponent().appendingPathComponent("crlf-fixture.toml")
        defer { try? FileManager.default.removeItem(at: fixtureURL) }
        try Data(crlfConfig.utf8).write(to: fixtureURL, options: .atomic)
        check(TOML.parse(at: fixtureURL) == lfParsed.values, "TOML.parse(at:) parses CRLF files identically to LF")
        let strictFile = TOML.parseStrictly(at: fixtureURL)
        check(
            strictFile?.malformed == nil && strictFile?.values == lfParsed.values,
            "TOML.parseStrictly(at:) parses CRLF files identically to LF")

        try Data([0xEF, 0xBB, 0xBF] + Array(crlfConfig.utf8)).write(to: fixtureURL, options: .atomic)
        check(TOML.parse(at: fixtureURL) == lfParsed.values, "TOML.parse(at:) strips UTF-8 BOM from CRLF files")
        let strictBOMFile = TOML.parseStrictly(at: fixtureURL)
        check(
            strictBOMFile?.malformed == nil && strictBOMFile?.values == lfParsed.values,
            "TOML.parseStrictly(at:) strips UTF-8 BOM from CRLF files")

        try Data(crConfig.utf8).write(to: fixtureURL, options: .atomic)
        check(TOML.parse(at: fixtureURL) == lfParsed.values, "TOML.parse(at:) parses standalone CR files")

        let malformedCRLF = [
            "# header comment",
            "",
            "[terminal]",
            "font-ligatures = false",
            "not-a-key-value",
            "font-size = 18",
        ].joined(separator: "\r\n")
        let malformedResult = TOML.parseStrictly(text: malformedCRLF)
        check(
            malformedResult.malformed?.number == 5 && malformedResult.malformed?.text == "not-a-key-value",
            "malformed line inside CRLF config reports exact 1-based line number")

        let mixedLineEndingsMalformed = "font-size = 18\r\r\nbroken-line\r\n"
        let mixedMalformedResult = TOML.parseStrictly(text: mixedLineEndingsMalformed)
        check(
            mixedMalformedResult.malformed?.number == 3 && mixedMalformedResult.malformed?.text == "broken-line",
            "mixed CR + CRLF blank line preserves exact 1-based line number")

        let specialString = "line1\rline2\nline3\r\nline4\t\"quoted\"\\slash"
        let quoted = TOML.quote(specialString)
        check(
            !quoted.unicodeScalars.contains("\r") && !quoted.unicodeScalars.contains("\n"),
            "TOML.quote escapes CR, LF, and CRLF without emitting raw line breaks")
        let escapedRoundTrip = TOML.parseStrictly(text: "sample = \(quoted)\r\n")
        check(
            escapedRoundTrip.malformed == nil && escapedRoundTrip.values["sample"] == .string(specialString),
            "TOML.quote and TOML.parseStrictly round-trip CR, LF, CRLF, tab, quote, and backslash")

        let legacy = "A\"\u{0301}B"
        let legacyConfig = "sample = \"A\"\u{0301}B\"\r\n"
        check(
            TOML.parseStrictly(text: legacyConfig).values["sample"] == .string(legacy),
            "a quote with a combining mark in a previously saved value stays part of the value")
        check("sample = \(TOML.quote(legacy))\r\n" == legacyConfig, "shared quoting preserves the existing form")

        settings.applyImported(strictFile?.values ?? [:])
        check(
            settings.fontSize == 21 && settings.fontFamily == "CRLF Mono"
                && settings.terminalMinimumContrast == 6.5 && !settings.fontLigatures
                && settings.cursorShape == .block && settings.terminalTerm == "vt100",
            "importing parsed CRLF config applies every setting")

        settings.resetToDefaults()
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        spin(0.4)

        let liveCRLF = [
            "# Live-reloaded CRLF config",
            "",
            "font-size = 22",
            "font-family = \"Reload CRLF Mono\"",
            "",
            "[terminal]",
            "minimum-contrast = 8.5",
            "font-ligatures = false",
            "cursor-shape = \"underline\"",
            "term = \"screen-256color\"",
            "",
        ].joined(separator: "\r\n")
        try Data(liveCRLF.utf8).write(to: url, options: .atomic)
        wait(
            {
                settings.fontSize == 22 && settings.fontFamily == "Reload CRLF Mono"
                    && settings.terminalMinimumContrast == 8.5 && !settings.fontLigatures
                    && settings.cursorShape == .underline && settings.terminalTerm == "screen-256color"
            },
            "live reload applies settings from a CRLF config.toml file")
        check(try SettingsConfigFile.read(at: url) == liveCRLF, "live CRLF reload preserves the external file on disk")

        let liveBOMCRLF = "\u{FEFF}" + liveCRLF.replacingOccurrences(of: "font-size = 22", with: "font-size = 23")
        try Data(liveBOMCRLF.utf8).write(to: url, options: .atomic)
        wait({ settings.fontSize == 23 }, "live reload applies settings from a UTF-8 BOM + CRLF config.toml file")
    }

    @MainActor private static func checkTableComments(settings: AppSettings, url: URL) throws {
        let config = """
            [terminal] # Session settings
            custom-directory = "~/工作 #1"
            [editor]#\u{0301} wrap-lines = true [default]
            wrap-lines = false
            """
        try Data(config.utf8).write(to: url, options: .atomic)
        let expected: [String: TOML.Value] = ["terminal.custom-directory": .string("~/工作 #1"), "editor.wrap-lines": .bool(false)]
        let imported = TOML.parseStrictly(at: url)
        check(imported?.malformed == nil && imported?.values == expected, "import ignores table comments but keeps hashes inside strings")
        check(TOML.parse(at: url) == expected, "startup reads settings under commented table headers")
        wait(
            { settings.newSessionCustomDirectory == "~/工作 #1" && !settings.wrapLines },
            "live reload applies every table with a commented header")
        let invalid = TOML.parseStrictly(text: "[terminal] extra # comment")
        check(invalid.malformed?.number == 1, "non-comment text after a table header remains invalid")
    }
}
