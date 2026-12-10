import AppKit

final class SettingsFeaturesPane: SettingsPaneViewController {
    private var switches: [AppCommand: SettingsSwitch] = [:]

    override func makeGroups() -> [NSView] {
        AppCommand.Category.allCases.map { category in
            let rows = AppCommand.allCases.filter { $0.category == category }.map { command -> NSView in
                let toggle = SettingsSwitch { AppSettings.shared.setCommandEnabled($0, for: command) }
                switches[command] = toggle
                let row = SettingsRow(
                    title: command.title,
                    description: command == .commandPalette ? nil : command.usageDescription,
                    control: toggle)
                row.identifier = .init(command.rawValue)
                return row
            }
            return SettingsGroup(header: category.title, rows: rows)
        }
    }

    override func syncFromSettings() {
        for (command, toggle) in switches {
            toggle.isOn = settings.isCommandEnabled(command)
        }
    }
}
