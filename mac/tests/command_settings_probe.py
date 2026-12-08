import os
from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]


def command_settings_sources(temporary):
    source_root = Path(os.environ.get("ZSHELL_TEST_COMMAND_SETTINGS_SOURCE_ROOT", ROOT))
    source = source_root / "mac/zshell"
    settings = (source / "AppSettings.swift").read_text()
    methods = settings[settings.index("    func resolvedCommandShortcut("):settings.index("    func setCommandEnabled(")]
    overlay = (source / "GlobalTerminalOverlay.swift").read_text()
    quick_shortcut = overlay[overlay.index("struct QuickTerminalShortcut:"):overlay.index("/// The independent quick terminal")]
    support = temporary / "CommandSettingsSupport.swift"
    support.write_text("import AppKit\nimport Carbon.HIToolbox\n" + quick_shortcut + """
@MainActor
final class AppSettings {
    struct OutputTriggersFixture { var enabled = false }
    static let shared = AppSettings()
    var commandShortcuts: [AppCommand: CommandShortcut] = [:]
    var unboundCommandShortcuts: Set<AppCommand> = []
    var disabledCommands: Set<AppCommand> = []
    var commandPaletteEnabled = true
    var promptQueueEnabled = true
    var terminalTextHints = true
    var terminalOutputTriggers = OutputTriggersFixture()
""" + methods + "}\n")
    return [str(source / "CommandShortcuts.swift"), str(support)]
