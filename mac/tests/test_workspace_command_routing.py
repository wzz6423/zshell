"""Exercise production workspace key handlers without building or opening the app."""

import argparse
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--core-root", type=Path, default=ROOT)
options = parser.parse_args()
core = options.core_root.resolve() / "mac/zshell"
shortcuts = (core / "CommandShortcuts.swift").read_text()
settings = (core / "AppSettings.swift").read_text()
settings_api = settings[settings.index("    func resolvedCommandShortcut("):
                        settings.index("    func setCommandEnabled(")]
switcher = (ROOT / "mac/zshell/TabSwitcherView.swift").read_text()
switcher = switcher[:switcher.index("struct TabSwitcherEventMonitor:")]
quick = (ROOT / "mac/zshell/QuickTerminalWorkspaceView.swift").read_text()
quick = quick[quick.index("    func handleKeyEquivalent("):quick.index("    private func updateLayout()")]
manager = (ROOT / "mac/zshell/TerminalManager.swift").read_text()
manager_actions = (manager[manager.index("    func splitRight()"):manager.index("    static var lastActivePaneTarget:")]
                   + manager[manager.index("    func togglePaneZoom()"):manager.index("    func selectNextTab()")])

fixture = r'''
import AppKit
import Combine
import SwiftUI

enum QuickTerminalShortcut {
    static func keyCode(for character: Character) -> UInt32? { nil }
}
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    @Published var commandShortcuts: [AppCommand: CommandShortcut] = [:]
    @Published var disabledCommands: Set<AppCommand> = []
    @Published var unboundCommandShortcuts: Set<AppCommand> = []
    var commandPaletteEnabled = true
    var promptQueueEnabled = true
    var terminalTextHints = true
    var terminalOutputTriggers = OutputTriggers()
    __SETTINGS_API__
}
struct OutputTriggers { var enabled = true }
enum TerminalCommandRouting {
    static func isBlockingCommands(in window: NSWindow?) -> Bool { false }
}
enum SettingsCategory { case terminal }
enum SettingsWindowController {
    static let shared = SettingsWindowControllerFixture()
}
final class SettingsWindowControllerFixture {
    func show(category: SettingsCategory, section: String) {}
}
enum PaneDropEdge { case left, right, top, bottom }
enum PaneDirection { case left, right, up, down }
final class PromptQueue {
    func togglePresentation() {}
}
final class TerminalSession {
    let id = UUID()
    let surface = NSView()
    let promptQueue = PromptQueue()
}
enum PaneContent {
    case session(TerminalSession)
    var id: UUID { switch self { case .session(let session): session.id } }
}
final class PaneTab {
    let id = UUID()
    var sessions: [TerminalSession] = []
    var allContents: [PaneContent] { sessions.map(PaneContent.session) }
    var focusedContent: PaneContent? { sessions.first.map(PaneContent.session) }
    var actions: [String] = []
    var canSplit = true
    var hasMultiplePanes = true
    var isZoomed = false
    func focusLeft() { actions.append("left") }
    func focusRight() { actions.append("right") }
    func focusUp() { actions.append("up") }
    func focusDown() { actions.append("down") }
    func focusPrevious() { actions.append("previous") }
    func focusNext() { actions.append("next") }
    func focusLastActivePane() { actions.append("last") }
    func toggleZoom() { actions.append("zoom") }
    func equalize() { actions.append("equalize") }
    func resizeLeft() { actions.append("resize-left") }
    func resizeRight() { actions.append("resize-right") }
    func resizeUp() { actions.append("resize-up") }
    func resizeDown() { actions.append("resize-down") }
    func swapPane(toward direction: PaneDirection) { actions.append("swap-\(direction)") }
}
final class Project {
    var tabs = [PaneTab(), PaneTab(), PaneTab()]
    var selectedTabID: UUID?
    var tabsByRecency: [PaneTab] { tabs }
    var tabsInStripOrder: [PaneTab] { tabs }
    var selectedTab: PaneTab? { tabs.first { $0.id == selectedTabID } }
    func split(toward edge: PaneDropEdge) { selectedTab?.actions.append("split-\(edge)") }
    init() { selectedTabID = tabs[0].id }
}
final class TerminalManager {
    var selectedProject: Project? = Project()
    __MANAGER_ACTIONS__
}
final class GlobalTerminalOverlay {
    static let shared = GlobalTerminalOverlay()
    var focusedWorkspace: PaneTab?
    func split(toward edge: PaneDropEdge) { focusedWorkspace?.actions.append("split-\(edge)") }
}
enum TerminalHistorySerializer {
    static func previewText(from: NSView, maxLines: Int, maxColumns: Int) -> String? { "preview" }
}
@MainActor
final class QuickTerminalWorkspaceView: NSView {
    let tab = PaneTab()
    var splits: [PaneDropEdge] = []
    var closes = 0
    func splitAction(_ edge: PaneDropEdge) { splits.append(edge) }
    func closeAction() { closes += 1 }
    __QUICK_HANDLER__
}
'''.replace("__SETTINGS_API__", settings_api).replace("__QUICK_HANDLER__", quick).replace("__MANAGER_ACTIONS__", manager_actions)

with tempfile.TemporaryDirectory(prefix="zshell-workspace-routing-", dir="/tmp") as directory:
    temporary = Path(directory)
    generated = temporary / "Fixture.swift"
    generated.write_text(shortcuts + "\n" + fixture + "\n" + switcher)
    binary = temporary / "WorkspaceCommandRoutingTests"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
                    "-module-cache-path", str(temporary / "modules"), str(generated),
                    str(ROOT / "mac/tests/WorkspaceCommandRoutingTests.swift"), "-o", str(binary)],
                   cwd=ROOT, check=True)
    subprocess.run([str(binary)], cwd=temporary, check=True)
