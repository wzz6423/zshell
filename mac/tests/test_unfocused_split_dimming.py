"""Exercise unfocused split dimming and Flash Focused Pane against production code.

Run standalone (no Xcode build required):
    python3 -B mac/tests/test_unfocused_split_dimming.py

Run full Debug app integration (SettingsAppearancePane, AppMenuController,
CommandPalette, QuickTerminalWorkspaceView, and live Ghostty/Alacritty splits):
    python3 -B mac/tests/test_unfocused_split_dimming.py --derived-data <derived-data>
"""

import argparse
import os
from pathlib import Path
import platform
import plistlib
import re
import signal
import subprocess
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "mac/zshell"
VENDOR = ROOT / "mac/Vendor"


def read_app(relative_path: str) -> str:
    return (APP / relative_path).read_text()


def section(text: str, start: str, end: str) -> str:
    return text[text.index(start):text.index(end)]


def metadata_enum(source: str, name: str, stop_before: str) -> str:
    match = re.search(rf"^enum {name}\b.*?^}}", source, re.MULTILINE | re.DOTALL)
    if match is None or stop_before not in match[0]:
        raise AssertionError(f"could not extract {name} metadata")
    return match[0].split(stop_before, 1)[0] + "\n}\n"


STANDALONE_STUBS = r'''
import AppKit
import Carbon.HIToolbox
import Combine
import Foundation

@MainActor final class GlobalTerminalOverlay {
    static let shared = GlobalTerminalOverlay()
    func reloadHotkey() {}
    func beginHotkeyRecording() {}
    func endHotkeyRecording() {}
}

@MainActor enum ZshellAgentIntegrations {
    static func preflightInstallAvailable() throws {}
    static func preflightUninstallManaged() throws {}
    static func installAvailable() throws {}
    static func uninstallManaged() throws {}
}

@MainActor enum ZshellAgentLifecycleHooks {
    static func preflightInstallAvailable() throws {}
    static func preflightUninstallManaged() throws {}
    static func installAvailable() throws {}
    static func uninstallManaged() throws {}
}

@MainActor enum ZshellAutomationSkill {
    enum Destination: CaseIterable { case fixture }
    static func install(destinations: [Destination], force: Bool) throws -> Bool { true }
    static func uninstall(destinations: [Destination], force: Bool) throws -> Bool { true }
}

@MainActor final class TerminalOutputTriggers {
    static let shared = TerminalOutputTriggers()
    func replaceRules(_ configuration: TerminalOutputTriggerConfiguration) {}
}

@MainActor final class AgentAutomationMonitor {
    static let shared = AgentAutomationMonitor()
    func recognitionSettingsChanged(invalidateAliases: Bool = true) {}
}

@MainActor final class Updater {
    static let shared = Updater()
    var automaticallyChecksForUpdates = true
    var allowsAutomaticUpdates = true
    var automaticallyDownloadsUpdates = true
}

enum TerminalCommandRouting {
    static func isBlockingCommands(in window: NSWindow?) -> Bool { false }
}

@MainActor final class SettingsWindowController {
    static let shared = SettingsWindowController()
    func show(category: SettingsCategory, section: String? = nil) {}
}

enum SessionSnapshot {
    enum ProjectSnapshot {
        struct TabSnapshot {
            let layout: LayoutSnapshot
            let focusedPaneIndex: Int
        }
        enum ContentSnapshot {
            case session(workingDirectory: String?)
        }
        struct PaneSnapshot {
            let content: ContentSnapshot
            let weight: Double
            let terminalID: UUID?
        }
        indirect enum LayoutSnapshot {
            case pane(PaneSnapshot)
            case split(axis: PaneSplitAxis, fraction: Double, first: LayoutSnapshot, second: LayoutSnapshot)
        }
    }
}

@MainActor final class SplitTarget {
    var onSplit: ((PaneDropEdge) -> Void)?
}

@MainActor final class FixtureTerminalSurface: NSView {
    var onBecomeFirstResponder: (() -> Void)?
    let splitTarget = SplitTarget()
    func setBackgroundOpacity(_ value: CGFloat) {}
}

@MainActor final class FixturePromptQueue {
    func togglePresentation() {}
}

@MainActor final class FixturePromptQueueBar: NSView {
    var onLayoutChange: (() -> Void)?
}

@MainActor final class TerminalSession: ObservableObject {
    let id = UUID()
    let title = "zsh"
    var isBroadcastWritable = true
    var currentDirectoryPath: String? = NSTemporaryDirectory()
    let surface = FixtureTerminalSurface()
    let overlayScrollbar = NSView()
    let promptQueue = FixturePromptQueue()
    let promptQueueBar = FixturePromptQueueBar()
    let isDirty = false
    init(initialDirectory: String? = nil, restoredSessionID: UUID? = nil, isRestoredSession: Bool = false) {
        currentDirectoryPath = initialDirectory
    }
    func applyTheme(backgroundOpacity: CGFloat) {}
    func terminate() {}
}

enum ProjectTabMarkerColor: String, CaseIterable { case blue }

@MainActor final class ZshellAutomationEventHub {
    static let shared = ZshellAutomationEventHub()
    func topologyChanged() {}
}

enum TerminalReadOnlyController {
    static let didChange = Notification.Name("fixture.readOnlyDidChange")
}

@MainActor final class TerminalBroadcastController {
    static let shared = TerminalBroadcastController()
    static let eligibilityDidChange = Notification.Name("fixture.broadcastEligibilityDidChange")
    func canToggle(_ tab: PaneTab?) -> Bool {
        guard let tab else { return false }
        return tab.isBroadcastInputEnabled || (AppSettings.shared.isCommandEnabled(.broadcastInput) && tab.canEnableBroadcastInput)
    }
    @discardableResult
    func toggle(_ tab: PaneTab?) -> Bool {
        guard let tab, canToggle(tab) else { return false }
        tab.isBroadcastInputEnabled.toggle()
        return true
    }
}

@MainActor final class FileTab: ObservableObject {
    let id = UUID()
    let name = "file.swift"
    @Published var path = "/tmp/file.swift"
    @Published var isDirty = false
    var text = ""
    var saveError: String? = nil
    var isRemote = false
    var draftID: UUID? = nil
    func save() -> Bool { true }
    func saveAndWait() async -> Bool { true }
    func discardDraftBackup() {}
}

@MainActor final class BrowserTab: ObservableObject {
    let id = UUID()
    let title = "Browser"
    let isDirty = false
}

@MainActor final class DiffTab: ObservableObject {
    let id = UUID()
    let title = "Diff"
    let path = "/tmp/diff.swift"
    @Published var isDirty = false
    var unsavedText: String? = nil
    var saveError: String? = nil
    var draftID: UUID? = nil
    func save() -> Bool { true }
    func discardDraftBackup() {}
}

@MainActor final class TerminalContainerView: NSView {
    weak var terminal: NSView?
    var focusOnAppear = true
    func mount(_ terminal: NSView, scrollbar: NSView, queueBar: NSView? = nil) {
        self.terminal = terminal
        terminal.translatesAutoresizingMaskIntoConstraints = false
        addSubview(terminal)
        NSLayoutConstraint.activate([
            terminal.leadingAnchor.constraint(equalTo: leadingAnchor),
            terminal.trailingAnchor.constraint(equalTo: trailingAnchor),
            terminal.topAnchor.constraint(equalTo: topAnchor),
            terminal.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    func activateSurfaceAfterLayout() {}
}
'''


def run_standalone() -> None:
    with tempfile.TemporaryDirectory(prefix="zshell-unfocused-dim-") as directory:
        temporary = Path(directory)
        contents = temporary / "DimmingProbe.app/Contents"
        resources = contents / "Resources"
        resources.mkdir(parents=True)
        binary = contents / "MacOS/DimmingProbe"
        binary.parent.mkdir()
        domain = "sh.zshell.unfocused-dim-test." + uuid.uuid4().hex
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": domain,
            "CFBundleExecutable": binary.name,
            "CFBundleDevelopmentRegion": "en",
            "CFBundlePackageType": "APPL",
        }))
        subprocess.run([
            "xcrun", "xcstringstool", "compile", str(APP / "Localizable.xcstrings"),
            "--output-directory", str(resources),
        ], check=True, capture_output=True, text=True)

        compiler = [
            "xcrun", "swiftc", "-parse-as-library",
            "-target", f"{platform.machine()}-apple-macos15.6",
            "-module-cache-path", str(temporary / "modules"),
            "-I", str(temporary),
        ]

        def compile_module(name: str, sources: list[Path]) -> Path:
            output = temporary / f"{name}.o"
            subprocess.run([
                *compiler, "-whole-module-optimization", "-emit-module", "-emit-object",
                "-module-name", name, "-emit-module-path", str(temporary / f"{name}.swiftmodule"),
                *(str(source) for source in sources), "-o", str(output),
            ], check=True, timeout=120)
            return output

        ghostty = VENDOR / "libghostty-spm/Sources"
        configuration = ghostty / "GhosttyTerminal/Configuration"
        terminal_configuration = temporary / "TerminalConfiguration.swift"
        terminal_configuration.write_text("import Foundation\n" + (configuration / terminal_configuration.name).read_text())
        color_scheme = temporary / "TerminalColorScheme.swift"
        color_scheme.write_text("public enum TerminalColorScheme { case light, dark }\n")
        terminal_obj = compile_module("GhosttyTerminal", [
            terminal_configuration, configuration / "TerminalTheme.swift", color_scheme,
        ])
        theme_obj = compile_module("GhosttyTheme", sorted((ghostty / "GhosttyTheme").rglob("*.swift")))

        extracted = temporary / "ExtractedMetadata.swift"
        extracted.write_text("\n".join([
            "import AppKit",
            "import Carbon.HIToolbox",
            "import Combine",
            section(read_app("GlobalTerminalOverlay.swift"), "struct QuickTerminalShortcut:", "/// The independent quick terminal"),
            section(read_app("ApplicationPresenceController.swift"), "enum ApplicationPresence:", "@MainActor\nfinal class ApplicationPresenceController"),
            section(read_app("BrowserContentBlocker.swift"), "nonisolated struct BrowserFilterSource:", "/// One serialized pipeline"),
            metadata_enum(read_app("TerminalBackend.swift"), "TerminalBackend", "    /// Builds this backend's surface"),
            "struct TerminalBackendHighlight { let title: String; let isPositive: Bool }",
            metadata_enum(read_app("TerminalCursorSettings.swift"), "TerminalCursorShape", "    var ghosttyValue:"),
            metadata_enum(read_app("Settings/SettingsWindowController.swift"), "SettingsCategory", "    func makePane()"),
            STANDALONE_STUBS,
        ]))

        sources = [
            "AppSettings.swift",
            "PaneFocusRingView.swift",
            "Panes.swift",
            "QuickTerminalWorkspaceView.swift",
            "Theme.swift",
            "CommandShortcuts.swift",
            "AppLocalization.swift",
            "RecommendedTool.swift",
            "KeepAwakeMode.swift",
            "TerminalOutputTriggerConfiguration.swift",
            "TerminalContrast.swift",
            "TerminalSessionDirectory.swift",
            "TerminalScrollSettings.swift",
            "TerminalRightClickAction.swift",
            "TerminalProfiles.swift",
            "TerminalEnvironmentSettings.swift",
            "TerminalFontFeatures.swift",
            "SettingsConfigFile.swift",
            "ExternalEditor.swift",
            "GitProxy.swift",
            "MainActorIsolation.swift",
            "Settings/SettingsVisibility.swift",
            "Settings/SettingsSearch.swift",
            "Settings/SettingsPermission.swift",
        ]

        subprocess.run([
            *compiler, "-swift-version", "5", "-default-isolation", "MainActor", "-D", "DEBUG",
            str(terminal_obj), str(theme_obj),
            *(str(APP / name) for name in sources),
            str(extracted),
            str(ROOT / "mac/tests/UnfocusedSplitDimmingTests.swift"),
            "-o", str(binary),
        ], cwd=ROOT, check=True, timeout=180)

        home = temporary / "home"
        home.mkdir()
        (home / "tmp").mkdir()
        environment = {k: v for k, v in os.environ.items() if not k.startswith("ZSHELL_")}
        environment.update(
            HOME=str(home),
            CFFIXED_USER_HOME=str(home),
            XDG_CONFIG_HOME=str(home / ".config"),
            TMPDIR=str(home / "tmp"),
        )
        try:
            subprocess.run([str(binary)], cwd=home, env=environment, check=True, timeout=60)
        finally:
            subprocess.run(["defaults", "delete", domain], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)


def run_full_integration(derived_data: Path) -> None:
    build = derived_data.resolve() / "Build"
    products = build / "Products/Debug"
    bundle = products / "zshell Debug.app"
    library = bundle / "Contents/MacOS/zshell.debug.dylib"
    if not library.is_file():
        raise SystemExit(f"Build Debug first: {library}")

    with tempfile.TemporaryDirectory(prefix="zshell-unfocused-dim-full-", dir="/tmp") as directory:
        temporary = Path(directory)
        contents = temporary / "UnfocusedDimIntegration.app/Contents"
        binary = contents / "MacOS/UnfocusedDimIntegration"
        binary.parent.mkdir(parents=True)
        (contents / "Resources").symlink_to(bundle / "Contents/Resources", target_is_directory=True)
        domain = "sh.zshell.unfocused-dim-full." + uuid.uuid4().hex
        info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
        info.update(
            CFBundleIdentifier=domain,
            CFBundleExecutable=binary.name,
            LSUIElement=True,
            SUEnableAutomaticChecks=False,
        )
        (contents / "Info.plist").write_bytes(plistlib.dumps(info))
        arguments = [
            "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
            "-D", "ZSHELL_FULL_INTEGRATION",
            "-target", f"{platform.machine()}-apple-macos15.6",
            "-module-cache-path", str(temporary / "modules"),
            "-I", str(products), "-I", str(products / "include"), "-F", str(products),
        ]
        for modulemap in (build / "Intermediates.noindex/GeneratedModuleMaps").glob("*.modulemap"):
            arguments += ["-Xcc", f"-fmodule-map-file={modulemap}"]
        for include in (
            "STTextView/Sources/STObjCLandShim/include",
            "swift-cmark/src/include",
            "swift-cmark/extensions/include",
            "swift-markdown/Sources/CAtomic/include",
        ):
            include_path = VENDOR / include
            arguments += ["-I", str(include_path), "-Xcc", f"-fmodule-map-file={include_path / 'module.modulemap'}"]
        arguments += [
            "-I", str(VENDOR / "alacritty-bridge/include"),
            "-I", str(VENDOR / "tree-sitter/lib/include"),
            str(library),
            "-Xlinker", "-rpath", "-Xlinker", str(products),
            "-Xlinker", "-rpath", "-Xlinker", str(library.parent),
            str(ROOT / "mac/tests/UnfocusedSplitDimmingTests.swift"),
            str(ROOT / "mac/tests/QuickTerminalOffscreen.swift"),
            "-o", str(binary),
        ]
        subprocess.run(arguments, cwd=ROOT, check=True, timeout=180)
        try:
            for backend in ("libghostty", "alacritty"):
                home = temporary / backend
                home.mkdir()
                (home / "tmp").mkdir()
                config = home / ".config/zshell-dev/config.toml"
                config.parent.mkdir(parents=True)
                config.write_text(
                    f'ai.enabled = false\nterminal.backend = "{backend}"\n'
                    'terminal.preserve-sessions = false\nterminal.restore-history = false\n'
                    'terminal.startup-program = "/bin/cat"\nquick-terminal.enabled = false\n'
                )
                environment = {k: v for k, v in os.environ.items() if not k.startswith("ZSHELL_")}
                environment.update(
                    HOME=str(home),
                    CFFIXED_USER_HOME=str(home),
                    ZDOTDIR=str(home),
                    XDG_CONFIG_HOME=str(home / ".config"),
                    TMPDIR=str(home / "tmp"),
                    ZSHELL_PTY_MUX_DIRECTORY=str(home / "mux"),
                    ZSHELL_SSH_AGENT_RESOLVED="1",
                )
                process = subprocess.Popen([str(binary), backend], cwd=home, env=environment, start_new_session=True)
                try:
                    code = process.wait(timeout=120)
                    if code:
                        raise subprocess.CalledProcessError(code, process.args)
                finally:
                    try:
                        os.killpg(process.pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                    process.wait()
        finally:
            subprocess.run(["defaults", "delete", domain], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--derived-data", type=Path, help="Also run full Debug app integration checks")
    args = parser.parse_args()
    run_standalone()
    if args.derived_data:
        run_full_integration(args.derived_data)


if __name__ == "__main__":
    main()
