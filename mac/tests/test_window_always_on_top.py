"""Compile and run real WindowAlwaysOnTopController, AppWindowPresentation, and AppSettings tests."""

import os
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]


def source(name):
    return (ROOT / "mac/zshell" / name).read_text()


def section(text, start, end):
    return text[text.index(start):text.index(end)]


def build_dependencies():
    dependencies = "import AppKit\nimport Combine\nimport Carbon.HIToolbox\n"
    for name, start, end in [
        ("Theme.swift", "enum AppTheme:", "/// Publishes when"),
        ("GlobalTerminalOverlay.swift", "struct QuickTerminalShortcut:", "/// The independent quick terminal"),
        ("QuickTerminalWorkspaceView.swift", "enum QuickTerminalMode:", "@MainActor\nenum QuickTerminalWorkspaceSnapshot"),
        ("ApplicationPresenceController.swift", "enum ApplicationPresence:", "@MainActor\nfinal class ApplicationPresenceController"),
        ("BrowserContentBlocker.swift", "nonisolated struct BrowserFilterSource:", "/// One serialized pipeline"),
    ]:
        dependencies += section(source(name), start, end) + "\n"
    dependencies += section(source("TerminalBackend.swift"), "enum TerminalBackend:", "    /// Builds this backend's surface") + "}\n"
    dependencies += "struct TerminalBackendHighlight { let title: String; let isPositive: Bool }\n"
    dependencies += section(source("TerminalCursorSettings.swift"), "enum TerminalCursorShape:", "    var ghosttyValue:") + "}\n"
    dependencies += section(source("Settings/SettingsWindowController.swift"), "enum SettingsCategory:", "    func makePane()") + "}\n"
    launch_fixtures = (ROOT / "mac/tests/SettingsReloadTests.swift").read_text().split("@main", 1)[0]
    overlay_start = launch_fixtures.index("@MainActor final class GlobalTerminalOverlay")
    integration_start = launch_fixtures.index("@MainActor enum IntegrationFixture")
    dependencies += launch_fixtures[:overlay_start] + launch_fixtures[integration_start:]
    dependencies += r"""
@MainActor final class GlobalTerminalOverlay {
    static let shared = GlobalTerminalOverlay()
    func reloadHotkey() {}
}
"""
    return dependencies


class WindowAlwaysOnTopTestCase(unittest.TestCase):
    def test_window_always_on_top_lifecycle(self):
        with tempfile.TemporaryDirectory(prefix="zshell-always-on-top-", dir="/tmp") as directory:
            temporary = Path(directory)
            generated = temporary / "Dependencies.swift"
            generated.write_text(build_dependencies())
            binary = temporary / "WindowAlwaysOnTopTests"
            names = [
                "AppSettings.swift",
                "TerminalOutputTriggerConfiguration.swift",
                "TerminalContrast.swift",
                "TerminalSessionDirectory.swift",
                "TerminalScrollSettings.swift",
                "KeepAwakeMode.swift",
                "TerminalRightClickAction.swift",
                "TerminalProfiles.swift",
                "TerminalEnvironmentSettings.swift",
                "TerminalFontFeatures.swift",
                "SettingsConfigFile.swift",
                "ExternalEditor.swift",
                "CommandShortcuts.swift",
                "AppLocalization.swift",
                "GitProxy.swift",
                "MainActorIsolation.swift",
                "AppWindowPresentation.swift",
                "WindowAlwaysOnTopController.swift",
            ]
            compiled = subprocess.run(
                [
                    "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
                    "-default-isolation", "MainActor", "-D", "DEBUG",
                    "-module-cache-path", str(temporary / "modules"),
                    *[str(ROOT / "mac/zshell" / name) for name in names],
                    str(generated),
                    str(ROOT / "mac/tests/WindowAlwaysOnTopTests.swift"),
                    "-o", str(binary),
                ],
                cwd=ROOT,
                capture_output=True,
                text=True,
            )
            self.assertEqual(compiled.returncode, 0, compiled.stderr)

            home = temporary / "home"
            home.mkdir()
            environment = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home))
            result = subprocess.run(
                [str(binary), str(home)],
                cwd=temporary,
                env=environment,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(result.returncode, 0, f"{result.stdout}\n{result.stderr}")
            self.assertIn("PASS:", result.stdout)
            print(result.stdout.strip())


if __name__ == "__main__":
    unittest.main()
