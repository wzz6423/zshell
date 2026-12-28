"""Compile real settings, recorders and workspace handlers in an isolated app probe."""

import os
from pathlib import Path
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def source(name):
    return (ROOT / "mac/zshell" / name).read_text()


def section(text, start, end):
    return text[text.index(start):text.index(end)]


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

switcher = source("TabSwitcherView.swift").split("private enum TabSwitcherLayout", 1)[0]
quick = section(source("QuickTerminalWorkspaceView.swift"), "    func handleKeyEquivalent(", "    private func updateLayout()")
quick += section(source("QuickTerminalWorkspaceView.swift"), "    private func splitFromMenu(", "    private func updateFocus()")
manager = source("TerminalManager.swift")
manager_actions = (section(manager, "    func splitRight()", "    static var lastActivePaneTarget:")
                   + section(manager, "    func togglePaneZoom()", "    func selectNextTab()"))
manager_actions += section(manager, "    func requestNewProject(", "    @discardableResult\n    func newProject()")
manager_actions += section(manager, "    func promptForSSHProject()", "    func promptForRemoteHosts()")
manager_actions += section(manager, "    func newSSHProject(", "    /// Verifies connectivity once at creation")
ssh_controller = source("SSHProjectController.swift")
ssh_actions = section(ssh_controller, "    @objc private func connectSelectedClicked()", "    private func editEntry(")
ssh_actions += section(ssh_controller, "    private func updateConnectButton()", "    private func reloadList()")
ssh_settings = ""
if "        AppSettings.shared.$disabledCommands" in ssh_controller:
    ssh_settings = section(ssh_controller, "        AppSettings.shared.$disabledCommands", "    }\n\n    private var lifetime")
header = source("AppKitPaneHeaderView.swift").split("private final class PaneHeaderTitleNSView:", 1)[0]
titlebar = section(source("GlobalTerminalOverlay.swift"), "@MainActor\nprivate final class GlobalTerminalTitlebarView:",
                   "@MainActor\nprivate final class GlobalTerminalResizeHandle:").replace("private final class", "final class", 1)
chrome = source("WorkspaceChromeViews.swift").split("final class WorkspaceWindowDragView:", 1)[0]

fixture = r'''
import AppKit
import Combine
import SwiftUI

final class ThemeChanges: ObservableObject {}
extension Theme {
    static let changes = ThemeChanges()
    static let background = NSColor.white
    static let accent = NSColor.blue
}
enum TerminalCommandRouting {
    static var blocked = false
    static func isBlockingCommands(in window: NSWindow?) -> Bool { blocked }
}
enum SettingsWindowController { static let shared = SettingsWindowControllerFixture() }
final class SettingsWindowControllerFixture {
    func show(category: SettingsCategory, section: String) {}
}
enum PaneDropEdge { case left, right, top, bottom }
enum PaneDirection { case left, right, up, down }
final class PromptQueue { func togglePresentation() {} }
final class TerminalSession: ObservableObject {
    let id = UUID()
    let surface = NSView()
    let promptQueue = PromptQueue()
}
final class FileTab: ObservableObject { let id = UUID() }
final class BrowserTab: ObservableObject { let id = UUID() }
final class DiffTab: ObservableObject { let id = UUID() }
enum PaneContent {
    case session(TerminalSession), file(FileTab), browser(BrowserTab), diff(DiffTab)
    var id: UUID {
        switch self {
        case .session(let content): content.id
        case .file(let content): content.id
        case .browser(let content): content.id
        case .diff(let content): content.id
        }
    }
    var isDiff: Bool { if case .diff = self { return true }; return false }
}
final class PaneTab {
    let id = UUID()
    var focusedPaneID = UUID()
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
    func toggleZoom() { isZoomed.toggle(); actions.append("zoom") }
    func equalize() { actions.append("equalize") }
    func resizeLeft() { actions.append("resize-left") }
    func resizeRight() { actions.append("resize-right") }
    func resizeUp() { actions.append("resize-up") }
    func resizeDown() { actions.append("resize-down") }
    func swapPane(toward direction: PaneDirection) { actions.append("swap-\(direction)") }
    func rotatePanes(forward: Bool) { actions.append(forward ? "rotate-forward" : "rotate-backward") }
}
final class Project {
    var customName: String?
    var tabs = [PaneTab(), PaneTab(), PaneTab()]
    var selectedTabID: UUID?
    var tabsByRecency: [PaneTab] { tabs }
    var tabsInStripOrder: [PaneTab] { tabs }
    var selectedTab: PaneTab? { tabs.first { $0.id == selectedTabID } }
    func split(toward edge: PaneDropEdge) { selectedTab?.actions.append("split-\(edge)") }
    init() { selectedTabID = tabs[0].id }
}
final class ProjectGroup {}
enum SSHAuthentication {
    case agent, password
    var requiresCredential: Bool { self == .password }
    enum Error: Swift.Error { case missingCredential }
}
struct SSHEndpoint {
    let host: String
    init(host: String, user: String? = nil, port: Int? = nil) throws { self.host = host }
    var destination: String { host }
}
struct SSHProjectEntry {
    let id = UUID()
    var host = "fixture.invalid"
    var user: String?
    var port: Int?
    var directory: String?
    var authentication = SSHAuthentication.password
}
enum ProjectLocation {
    case ssh(endpoint: SSHEndpoint, remoteDirectory: String?, authentication: SSHAuthentication, credentialID: UUID?)
}
final class SSHCredentialStore {
    static let shared = SSHCredentialStore()
    var reads = 0
    func load(_ id: UUID) throws -> String? { reads += 1; return "fixture" }
}
enum AppWindowPresentation {
    static var hides = 0
    static func hideChild(_ window: NSWindow) { hides += 1; window.orderOut(nil) }
}
final class SSHProjectController: NSObject {
    static let shared = SSHProjectController()
    var presentations = 0
    var window: NSWindow?
    var hostWindow: NSWindow?
    var manager: TerminalManager?
    var selectedEntry: SSHProjectEntry?
    var lifetime: [AnyCancellable] = []
    let hostField = NSTextField()
    let connectButton = NSButton()
    override init() {
        super.init()
        connectButton.target = self
        connectButton.action = #selector(connectSelectedClicked)
        __SSH_SETTINGS_OBSERVER__
    }
    func present(for manager: TerminalManager) { presentations += 1 }
    func refreshConnect() { updateConnectButton() }
    func invokeConnect(_ entry: SSHProjectEntry) { connect(entry) }
    func fillForm(from entry: SSHProjectEntry) {}
    func showForm() {}
    func showError(_ message: String) { preconditionFailure(message) }
    __SSH_ACTIONS__
}
final class TerminalManager {
    var selectedProject: Project? = Project()
    var createdProjects = 0
    var createdGroupedProjects = 0
    var createdSSHProjects = 0
    var insertedSSHProjects = 0
    var sshProbes = 0
    func makeProject(location: ProjectLocation) -> Project { createdSSHProjects += 1; return Project() }
    func insert(_ project: Project) { insertedSSHProjects += 1 }
    func probeRemoteConnection(_ project: Project, endpoint: SSHEndpoint, authentication: SSHAuthentication, credentialID: UUID?) { sshProbes += 1 }
    func newProject() { createdProjects += 1 }
    func newProject(in group: ProjectGroup) { createdGroupedProjects += 1 }
    __MANAGER_ACTIONS__
}
final class GlobalTerminalOverlay {
    static let shared = GlobalTerminalOverlay()
    var focusedWorkspace: PaneTab?
    func split(toward edge: PaneDropEdge) { focusedWorkspace?.actions.append("split-\(edge)") }
    func reloadHotkey() {}
    func beginHotkeyRecording() {}
    func endHotkeyRecording() {}
}
enum TerminalHistorySerializer {
    static func previewText(from: NSView, maxLines: Int, maxColumns: Int) -> String? { "preview" }
}
final class PaneHeaderTitleNSView: NSView {
    var allowsMove = false
    var onFocus: (() -> Void)?
    var onMove: ((CGPoint) -> Void)?
    var onMoveEnded: (() -> Void)?
    func apply(content: PaneContent, isFocused: Bool, appearance: NSAppearance) {}
}
final class QuickTerminalWorkspaceView: NSView {
    let tab = PaneTab()
    var splits: [PaneDropEdge] = []
    var closes = 0
    func splitAction(_ edge: PaneDropEdge) { splits.append(edge) }
    func closeAction() { closes += 1 }
    func flashFocusedPane() { tab.actions.append("flash") }
    func invokeMenuSplit(_ edge: PaneDropEdge, paneID: UUID) { splitFromMenu(edge, paneID: paneID) }
    __QUICK_HANDLER__
}
'''.replace("__QUICK_HANDLER__", quick).replace("__MANAGER_ACTIONS__", manager_actions).replace("__SSH_ACTIONS__", ssh_actions).replace("__SSH_SETTINGS_OBSERVER__", ssh_settings)

with tempfile.TemporaryDirectory(prefix="zshell-workspace-routing-", dir="/tmp") as directory:
    temporary = Path(directory)
    generated = temporary / "Fixture.swift"
    generated.write_text(dependencies + fixture + switcher + header + titlebar + chrome)
    binary = temporary / "WorkspaceCommandRoutingTests"
    names = [
        "AppSettings.swift", "TerminalOutputTriggerConfiguration.swift", "TerminalContrast.swift",
        "TerminalSessionDirectory.swift", "TerminalScrollSettings.swift", "KeepAwakeMode.swift",
        "TerminalRightClickAction.swift", "TerminalProfiles.swift", "TerminalEnvironmentSettings.swift",
        "TerminalFontFeatures.swift", "SettingsConfigFile.swift", "ExternalEditor.swift", "CommandShortcuts.swift",
        "AppLocalization.swift", "GitProxy.swift", "MainActorIsolation.swift", "CenteredIconButtonCell.swift",
        "Settings/CommandShortcutRecorder.swift",
    ]
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5", "-default-isolation", "MainActor",
                    "-D", "DEBUG", "-module-cache-path", str(temporary / "modules"),
                    *[str(ROOT / "mac/zshell" / name) for name in names], str(generated),
                    str(ROOT / "mac/tests/WorkspaceCommandRoutingTests.swift"), "-o", str(binary)],
                   cwd=ROOT, check=True)
    home = temporary / "home"
    home.mkdir()
    environment = dict(os.environ, HOME=str(home), CFFIXED_USER_HOME=str(home))
    subprocess.run([str(binary), str(home)], cwd=temporary, env=environment, timeout=35, check=True)
