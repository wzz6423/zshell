"""Compile production config IO/monitor and exercise disposable file fixtures."""

from pathlib import Path
import os
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]

with tempfile.TemporaryDirectory(prefix="zshell-settings-config-") as temporary:
    directory = Path(temporary)
    binary = directory / "config-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-default-isolation", "MainActor",
        "-module-cache-path", str(directory / "modules"),
        str(ROOT / "mac/zshell/SettingsConfigFile.swift"),
        str(ROOT / "mac/tests/SettingsConfigFileTests.swift"),
        "-o", str(binary),
    ], check=True, cwd=ROOT)
    subprocess.run([str(binary), str(directory)], check=True, timeout=35)

    # Keep launch-capable dependencies out of the probe while compiling the
    # complete production settings class and its file monitor.
    dependency_sources = {
        "AppTheme": ("Theme.swift", "enum AppTheme:", "/// Publishes when"),
        "QuickTerminalShortcut": ("GlobalTerminalOverlay.swift", "struct QuickTerminalShortcut:", "/// The independent quick terminal"),
        "QuickTerminalMode": ("QuickTerminalWorkspaceView.swift", "enum QuickTerminalMode:", "@MainActor\nenum QuickTerminalWorkspaceSnapshot"),
        "ApplicationPresence": ("ApplicationPresenceController.swift", "enum ApplicationPresence:", "@MainActor\nfinal class ApplicationPresenceController"),
        "BrowserFilterSource": ("BrowserContentBlocker.swift", "nonisolated struct BrowserFilterSource:", "/// One serialized pipeline"),
        "TerminalBackend": ("TerminalBackend.swift", "enum TerminalBackend:", "    /// Builds this backend's surface"),
    }
    dependencies = "import AppKit\nimport Foundation\nimport Carbon.HIToolbox\n"
    for name, (filename, start, end) in dependency_sources.items():
        source = (ROOT / "mac/zshell" / filename).read_text()
        fragment = source[source.index(start):source.index(end)]
        if name == "TerminalBackend":
            fragment += "}\nstruct TerminalBackendHighlight { let title: String; let isPositive: Bool }\n"
        dependencies += fragment + "\n"
    cursor = (ROOT / "mac/zshell/TerminalCursorSettings.swift").read_text()
    dependencies += cursor[cursor.index("enum TerminalCursorShape:"):cursor.index("    var ghosttyValue:")] + "}\n"
    category = (ROOT / "mac/zshell/Settings/SettingsWindowController.swift").read_text()
    dependencies += category[category.index("enum SettingsCategory:"):category.index("    func makePane()")] + "}\n"
    source_path = directory / "SettingsDependencies.swift"
    source_path.write_text(dependencies)
    manager = (ROOT / "mac/zshell/TerminalManager.swift").read_text()
    observation = manager[manager.index("        commandPaletteObservation ="):manager.index("        settingsObservation =")]
    methods = manager[manager.index("    func toggleCommandPalette()"):manager.index("    /// Opens the Quick Launch overlay")]
    menu = (ROOT / "mac/zshell/AppMenuController.swift").read_text()
    registration = menu[menu.index("        managed(view, .commandPalette)"):menu.index("        managed(view, .quickLaunch)")]
    menu_item_start = menu.index("@MainActor\nprivate final class AppCommandMenuItem:")
    menu_methods = menu[menu.index("    @discardableResult\n    private func command("):menu.rindex("\n}", 0, menu_item_start)]
    localization = (ROOT / "mac/zshell/AppMenuLocalization.swift").read_text()
    menu_observation = localization[localization.index("        let settings = AppSettings.shared"):localization.index("        for name in")]
    palette_fixture = directory / "CommandPaletteFixture.swift"
    palette_fixture.write_text('''import AppKit
import Combine

@MainActor final class AgentPaletteFixture {
    var isPresented = false
    func dismissForHandoff() -> NSResponder? { isPresented = false; return nil }
}

@MainActor final class TerminalManager {
    var isCommandPaletteVisible = false
    private var commandPaletteObservation: AnyCancellable?
    let agentPalette = AgentPaletteFixture()
    private weak var commandPalettePreviousResponder: NSResponder?
    private weak var commandPaletteWindow: NSWindow?
    static func isStableWorkspaceResponder(_ responder: NSResponder) -> Bool { true }
    init() {
''' + observation + '''    }
''' + methods + '''}

@MainActor final class PaletteMenuFixture {
    private var manager: TerminalManager?
    private var titleUpdates: [() -> Void] = []
    private var shortcutUpdates: [() -> Void] = []
    private var shortcutObservation: AnyCancellable?
    let menu = NSMenu()
    init(manager: TerminalManager?) {
        self.manager = manager
        let view = menu
''' + registration + menu_observation + '''
        refresh()
    }
    func refresh() { shortcutUpdates.forEach { $0() }; menu.update() }
    func item(for command: AppCommand, action: @escaping () -> Void) -> NSMenuItem {
        self.command(menu, command, action: action)
    }
''' + menu_methods + "\n}\n" + menu[menu_item_start:])
    reload_binary = directory / "settings-reload-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-default-isolation", "MainActor",
        "-D", "DEBUG", "-module-cache-path", str(directory / "modules"),
        str(ROOT / "mac/zshell/AppSettings.swift"),
        str(ROOT / "mac/zshell/TerminalOutputTriggerConfiguration.swift"),
        str(ROOT / "mac/zshell/TerminalContrast.swift"),
        str(ROOT / "mac/zshell/TerminalSessionDirectory.swift"),
        str(ROOT / "mac/zshell/TerminalScrollSettings.swift"),
        str(ROOT / "mac/zshell/KeepAwakeMode.swift"),
        str(ROOT / "mac/zshell/TerminalRightClickAction.swift"),
        str(ROOT / "mac/zshell/TerminalProfiles.swift"),
        str(ROOT / "mac/zshell/TerminalEnvironmentSettings.swift"),
        str(ROOT / "mac/zshell/TerminalFontFeatures.swift"),
        str(ROOT / "mac/zshell/SettingsConfigFile.swift"),
        str(ROOT / "mac/zshell/ExternalEditor.swift"),
        str(ROOT / "mac/zshell/CommandShortcuts.swift"),
        str(ROOT / "mac/zshell/AppLocalization.swift"),
        str(ROOT / "mac/zshell/GitProxy.swift"),
        str(ROOT / "mac/zshell/Settings/SettingsPaneKit.swift"),
        str(ROOT / "mac/zshell/Settings/SettingsRows.swift"),
        str(ROOT / "mac/zshell/Settings/SettingsPaneViewController.swift"),
        str(ROOT / "mac/zshell/ScrollEdgeMotion.swift"),
        str(ROOT / "mac/zshell/Settings/SettingsNavigationMotion.swift"),
        str(ROOT / "mac/zshell/Settings/SettingsShortcutsPane.swift"),
        str(ROOT / "mac/zshell/Settings/CommandShortcutRecorder.swift"),
        str(ROOT / "mac/tests/FeatureCommandSettingsTests.swift"),
        str(source_path), str(palette_fixture), str(ROOT / "mac/tests/SettingsReloadTests.swift"),
        "-o", str(reload_binary),
    ], check=True, cwd=ROOT)
    home = directory / "home"
    home.mkdir()
    environment = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home))
    subprocess.run([str(reload_binary), str(home)], env=environment, check=True, timeout=35)

    startup_home = directory / "startup-home"
    startup_config = startup_home / ".config/zshell-dev/config.toml"
    startup_config.parent.mkdir(parents=True)
    startup_config.write_text('terminal.term = "xterm;invalid"\n')
    startup_environment = dict(environment, HOME=str(startup_home), CFFIXED_USER_HOME=str(startup_home))
    for phase in ("invalid-term", "recovered-term"):
        subprocess.run([str(reload_binary), str(startup_home), phase],
                       env=startup_environment, check=True, timeout=35)
