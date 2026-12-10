//
//  SettingsShortcutsPane.swift
//  zshell
//

import AppKit

final class SettingsShortcutsPane: SettingsPaneViewController {
    private var recorders: [AppCommand: CommandShortcutRecorder] = [:]
    private var switches: [AppCommand: SettingsSwitch] = [:]
    private var rows: [AppCommand: SettingsRow] = [:]
    private var clearButtons: [AppCommand: SettingsActionButton] = [:]
    private var restoreButtons: [AppCommand: SettingsActionButton] = [:]

    private lazy var resetRow = SettingsButtonRow(
        title: String(localized: "Restore Default Shortcuts"),
        alignTrailing: true
    ) { [weak self] in
        self?.settings.resetCommandShortcuts()
        self?.rows.forEach { command, row in row.setDescription(command.usageDescription ?? "") }
    }

    override func makeGroups() -> [NSView] {
        var groups: [NSView] = AppCommand.Category.allCases.map { category in
            let controls = AppCommand.allCases.filter { $0.category == category }.map { command -> NSView in
                let toggle = SettingsSwitch { AppSettings.shared.setCommandEnabled($0, for: command) }
                toggle.setAccessibilityLabel(command.title)
                switches[command] = toggle

                let recorder = CommandShortcutRecorder(frame: .zero)
                recorder.setAccessibilityLabel(command.title)
                recorder.onShortcutChanged = { [weak self] shortcut in
                    self?.apply(shortcut, to: command) ?? false
                }
                recorders[command] = recorder

                let clear = SettingsActionButton(title: "") { [weak self] in
                    _ = self?.settings.setCommandShortcut(nil, for: command)
                    self?.rows[command]?.setDescription(command.usageDescription ?? "")
                }
                clear.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: String(localized: "Clear Shortcut"))
                clear.toolTip = String(localized: "Clear Shortcut")
                clearButtons[command] = clear

                let restore = SettingsActionButton(title: String(localized: "Reset")) { [weak self] in
                    if let conflict = self?.settings.restoreDefaultCommandShortcut(for: command) {
                        self?.rows[command]?.setDescription(Self.conflictDescription(for: conflict))
                        return
                    }
                    self?.rows[command]?.setDescription(command.usageDescription ?? "")
                }
                restore.toolTip = String(localized: "Restore Default Shortcuts")
                restoreButtons[command] = restore

                let controls = NSStackView(views: command.supportsShortcut ? [toggle, recorder, clear, restore] : [toggle])
                controls.orientation = .horizontal
                controls.spacing = 6
                let row = SettingsRow(title: command.title, description: command.usageDescription ?? "", control: controls)
                row.identifier = .init(command.rawValue)
                rows[command] = row
                return row
            }
            return SettingsGroup(header: category.title, rows: controls)
        }
        groups.append(resetRow)
        return groups
    }

    override func syncFromSettings() {
        for command in AppCommand.allCases {
            switches[command]?.isOn = settings.isCommandEnabled(command)
            let shortcut = settings.resolvedCommandShortcut(for: command)
            recorders[command]?.setShortcut(shortcut)
            clearButtons[command]?.isEnabled = shortcut != nil
            restoreButtons[command]?.isEnabled =
                settings.commandShortcuts[command] != nil
                || settings.unboundCommandShortcuts.contains(command)
        }
        resetRow.button.isEnabled = !settings.commandShortcuts.isEmpty || !settings.unboundCommandShortcuts.isEmpty
    }

    private func apply(_ shortcut: CommandShortcut, to command: AppCommand) -> Bool {
        guard let conflict = settings.setCommandShortcut(shortcut, for: command) else {
            rows[command]?.setDescription(command.usageDescription ?? "")
            return true
        }
        rows[command]?.setDescription(Self.conflictDescription(for: conflict))
        return false
    }

    static func conflictDescription(
        for conflict: AppSettings.CommandShortcutConflict
    ) -> String {
        switch conflict {
        case .command(let command):
            String(
                localized: "Already used by “\(command.title)”",
                comment: "A recorded shortcut is taken by another command. The placeholder is that command's name."
            )
        case .quickTerminal:
            String(localized: "Already used by the Quick Terminal")
        case .reserved(let title):
            String(
                localized: "Already used by “\(title)”",
                comment: "A recorded shortcut is taken by another command. The placeholder is that command's name.")
        case .invalid: String(localized: "Press shortcut")
        }
    }
}
