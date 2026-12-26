"""Compile real AppKit agent surfaces and core bindings without an app build."""

from pathlib import Path
import os
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
SOURCE = ROOT / "mac/zshell"


def member(source, signature):
    start = source.index(signature)
    end = source.index("\n    }", start) + len("\n    }")
    return source[start:end]


with tempfile.TemporaryDirectory(prefix="zshell-agent-command-settings-", dir="/tmp") as directory:
    temporary = Path(directory)
    settings = (SOURCE / "AppSettings.swift").read_text()
    overlay = (SOURCE / "GlobalTerminalOverlay.swift").read_text()
    manager = (SOURCE / "TerminalManager.swift").read_text()
    core_methods = "\n".join(member(settings, signature) for signature in (
        "    func resolvedCommandShortcut(", "    func matches(",
        "    func applyCommandShortcut(", "    func isCommandEnabled(",
        "    func quickTerminalShortcutConflict(", "    private static var reservedCommandShortcuts:",
        "    enum CommandShortcutConflict:",
    ))
    monitor = manager[manager.index("        if agentPaletteKeyMonitor == nil {"):
                      manager.index("        Self.isOpeningWindow = false", manager.index("    func attach(to window:"))]
    harness = (ROOT / "mac/tests/AgentCommandSettingsTests.swift.in").read_text()
    harness = harness.replace("__SETTINGS_METHODS__", core_methods)
    harness = harness.replace("__QUICK_TERMINAL_TYPE__", overlay[
        overlay.index("struct QuickTerminalShortcut:"):overlay.index("/// The independent quick terminal")])
    harness = harness.replace("__AGENT_MONITOR__", monitor.replace(
        "NSEvent.addLocalMonitorForEvents", "installAgentPaletteKeyMonitor"))
    harness = harness.replace("__AGENT_TOGGLE__", member(manager, "    func toggleAgentPalette()"))
    harness = harness.replace("__HOTKEY_METHODS__", "\n".join(member(overlay, signature) for signature in (
        "    func refreshHotkeyRegistration()", "    func setHotkey(",
    )))
    conversation = (SOURCE / "TerminalConversationHistory.swift").read_text()
    harness = harness.replace("__REMOTE_FORK__", member(conversation, "    private func forkRemoteConversation("))
    support = temporary / "Probe.swift"
    support.write_text(harness)
    fuzzy = temporary / "libFuzzyMatch.dylib"
    subprocess.run([
        "xcrun", "swiftc", "-emit-library", "-emit-module", "-module-name", "FuzzyMatch",
        "-module-cache-path", str(temporary / "modules"),
        *map(str, sorted((ROOT / "mac/Vendor/FuzzyMatch/Sources/FuzzyMatch").rglob("*.swift"))),
        "-emit-module-path", str(temporary / "FuzzyMatch.swiftmodule"), "-o", str(fuzzy),
    ], cwd=ROOT, check=True)
    binary = temporary / "agent-command-settings-tests"
    subprocess.run([
        "xcrun", "swiftc", "-parse-as-library", "-default-isolation", "MainActor",
        "-module-cache-path", str(temporary / "modules"), "-I", str(temporary), "-L", str(temporary),
        "-lFuzzyMatch", "-Xlinker", "-rpath", "-Xlinker", str(temporary),
        str(SOURCE / "ScrollEdgeMotion.swift"),
        str(SOURCE / "CommandShortcuts.swift"), str(SOURCE / "AgentPalette.swift"),
        str(SOURCE / "AgentConversationHistoryController.swift"),
        str(SOURCE / "TerminalNotificationCenter.swift"),
        str(SOURCE / "QuickLaunch.swift"), str(SOURCE / "QuickLaunchEditorController.swift"),
        str(SOURCE / "QuickLaunchPanelController.swift"), str(SOURCE / "RowButtonTableView.swift"),
        str(SOURCE / "AppWindowPresentation.swift"), str(support), "-o", str(binary),
    ], cwd=ROOT, check=True)
    home = temporary / "home"
    home.mkdir()
    environment = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home))
    subprocess.run([str(binary), str(home)], cwd=ROOT, env=environment, check=True, timeout=30)
