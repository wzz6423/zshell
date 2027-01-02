//
//  TerminalManager.swift
//  zshell
//

import AppKit
import Combine
import Foundation
import SwiftUI
import WebKit

/// Panels available in the right sidebar. Raw values are stable names
/// persisted in `SessionSnapshot`.
enum RightPanel: String, Codable {
    case files
    case git
    case info
}

/// One Find menu command, routed from the menu bar to whichever find
/// implementation the focused pane owns: Ghostty's own search in a terminal,
/// `NSTextFinder`'s find bar in a file editor.
enum FindAction {
    case show
    case replace
    case hide
    case next
    case previous
    case useSelection
}

/// One closed terminal session, kept so "Reopen Closed Session" (⇧⌘T) can
/// recreate it as a fresh shell in the same project and directory. Only the
/// identity needed for that is captured — the owning project, the
/// user-assigned tab title, and the working directory at close time.
/// Scrollback and pane layout are deliberately not recorded: a reopened
/// session is an ordinary new session, not a restored one.
struct ClosedSessionRecord: Equatable {
    /// Project the session was closed in. Every session lives in a project
    /// today, so this is always set; optional so the reopen lookup degrades
    /// to the fallback chain if that ever stops holding.
    let projectID: UUID?
    /// User-assigned tab title (`PaneTab.customName`) at close time, if any.
    /// The automatic terminal title is not captured — a fresh shell grows a
    /// fresh one.
    let customTitle: String?
    /// The shell's working directory when the session was closed.
    let workingDirectory: String
    /// When the session was closed.
    let closedAt: Date
    var tabGroupID: UUID? = nil
    var worktree: SessionWorktree? = nil
}

/// Owns the list of projects and the current selection. Each project holds
/// its own terminal sessions; the "selected session" is the selected
/// project's selected session.
@MainActor
final class TerminalManager: nonisolated ObservableObject {
    nonisolated let conversationHistoryWindowID = UUID()
    @Published var projects: [Project] = [] {
        didSet {
            projectCycle = nil
            ZshellAutomationEventHub.shared.topologyChanged()
        }
    }
    @Published private var preferredSidebarOrder: [ProjectSidebarItem] = []
    private var projectCycle: WorkspaceSelectionCycle?
    private var isRestoringProjects = false
    private var isSynchronizingRemoteHost = false
    @Published var selectedProjectID: UUID? {
        willSet {
            // Diff hosts are expensive WebKit trees. Once a project has put
            // them in this window, keep that project's stack mounted across
            // project switches just as ContentView already does across tab
            // switches. Reattaching every open diff can otherwise block the
            // main thread while AppKit rebuilds the window/view hierarchy.
            if let selectedProjectID, selectedProjectID != newValue {
                retainedDiffProjectIDs.insert(selectedProjectID)
            }
        }
        didSet {
            // Two projects can share a root, and SSH projects skip local search sync.
            if oldValue != selectedProjectID, fileContentSearch.folderPath != nil { fileContentSearch.sync(root: "") }
            projectCycle = nil
            ZshellAutomationEventHub.shared.topologyChanged()
            devServerMonitor.reconcile()
            guard !isRestoringProjects, let project = selectedProject else { return }
            if oldValue != project.id { project.resetTabSelectionCycle() }
            // Startup and the fallback after closing a project are automatic selections.
            if !isSynchronizingRemoteHost, let oldValue, oldValue != project.id, project.selectionCount < Int.max,
                projects.contains(where: { $0.id == oldValue })
            {
                project.selectionCount += 1
            }
            guard var group = projectGroup(id: project.groupID), group.isCollapsed else { return }
            group.isCollapsed = false
            ProjectGroupStore.shared.update(group)
        }
    }
    let rightSidebarMotion = SidebarMotion(edge: .right)
    let leftSidebarMotion = SidebarMotion(edge: .left)
    @Published var isPanelVisible = false {
        willSet {
            if newValue != isPanelVisible { rightSidebarMotion.prepare(showing: newValue, in: window) }
        }
    }
    @Published var panelTab: RightPanel = .files
    /// Visibility of the left project sidebar (⌘B). `isPanelVisible` above is
    /// the separate right panel.
    @Published var isLeftSidebarVisible = true {
        willSet {
            if newValue != isLeftSidebarVisible { leftSidebarMotion.prepare(showing: newValue, in: window) }
        }
    }
    /// Debug FPS badge in the sidebar header. Deliberately not persisted:
    /// every launch starts with it hidden.
    @Published var isFPSCounterVisible = false
    @Published private(set) var isCommandPaletteVisible = false
    var isWorkspacePaletteVisible: Bool { isCommandPaletteVisible || agentPalette.isPresented }

    /// File-content search for the Files panel, anchored to the selected
    /// project's panel root (see `RightSidebarView.syncModels`). Not
    /// published through the manager: the search view and the Files panel
    /// observe the model directly.
    let fileContentSearch = FileContentSearchModel()
    let fileTree = FileTreeModel()
    let devServerMonitor: DevServerMonitor
    var fileTreeImportDirectory: String?

    /// Projects publish their own changes (session list, session selection);
    /// re-publish them so views observing the manager stay current.
    private var projectObservations: [UUID: AnyCancellable] = [:]
    let diffWorkspaceLayout = DiffWorkspaceLayout()
    /// Stable menu payload for a transfer target. Actions resolve these IDs
    /// again when invoked so a menu cannot move a tab into a closed project.
    struct TabMoveDestination: Identifiable {
        let managerID: ObjectIdentifier
        let projectID: UUID
        let title: String
        let windowTitle: String?
        let isEnabled: Bool

        var id: String { "\(managerID)-\(projectID.uuidString)" }
    }

    enum TabMoveFailure {
        case unavailable
        case containsDiff
        case incompatibleLocation
        case agentAliasConflict(String)

        var message: String {
            switch self {
            case .unavailable:
                return String(localized: "The tab or destination project is no longer available.")
            case .containsDiff:
                return String(localized: "Tabs containing diffs can’t be moved between projects.")
            case .incompatibleLocation:
                return String(localized: "Move this tab to a project with the same local or SSH location, or create a new project from it.")
            case .agentAliasConflict(let alias):
                return String(
                    localized: "The destination project already has an agent named “\(alias)”.",
                    comment: "Tab move failure. The placeholder is an agent alias."
                )
            }
        }
    }

    struct TabMoveResult {
        let failure: TabMoveFailure?
        var succeeded: Bool { failure == nil }
    }

    enum ProjectMoveFailure {
        case unavailable
        case containsDiff
        case incompatibleLocation
        case agentAliasConflict(String)

        var message: String {
            switch self {
            case .unavailable:
                return String(localized: "The project or destination project is no longer available.")
            case .containsDiff:
                return String(localized: "Projects containing diffs can’t be moved into another project.")
            case .incompatibleLocation:
                return String(localized: "Move this project to a project with the same local or SSH location.")
            case .agentAliasConflict(let alias):
                return String(
                    localized: "The destination project already has an agent named “\(alias)”.",
                    comment: "Project move failure. The placeholder is an agent alias."
                )
            }
        }
    }

    struct ProjectMoveResult {
        let failure: ProjectMoveFailure?
        var succeeded: Bool { failure == nil }
    }

    /// Projects whose diff stacks have already been mounted in this window.
    /// Unvisited restored projects stay lazy so launch does not instantiate all
    /// of their WKWebViews at once.
    private var retainedDiffProjectIDs: Set<UUID> = []
    private var projectCounter = 0
    private var settingsObservation: AnyCancellable?
    private var commandPaletteObservation: AnyCancellable?
    private var orderObservations = Set<AnyCancellable>()
    private var translucencyObservation: AnyCancellable?
    private var accessibilityDisplayObserver: NSObjectProtocol?
    private var autosaveObservation: AnyCancellable?
    private var groupObservation: AnyCancellable?
    private var terminationObservation: AnyCancellable?
    private let agentPalette = AgentPaletteController()
    private var agentPaletteKeyMonitor: Any?
    /// The stable terminal/editor responder displaced by the command palette's
    /// search field. AppKit field editors are deliberately excluded because a
    /// SwiftUI TextField can reuse the same responder for the palette itself.
    private weak var commandPalettePreviousResponder: NSResponder?
    private weak var commandPaletteWindow: NSWindow?
    /// Window hosting this manager, once SwiftUI has attached its content.
    /// Finder service requests use it to target the active Zshell window.
    private weak var window: NSWindow?
    private var isConfirmingWindowClose = false
    private var windowCloseIsApproved = false
    /// The host window for singleton panels opened by this manager.
    var presentationWindow: NSWindow? { window }
    /// The untouched project created before the first window appears. A Finder
    /// request arriving during launch replaces it instead of leaving an extra
    /// home-directory project beside the requested folder.
    private var startupProjectID: UUID?

    /// Newest-last stack of sessions the user closed in this window, for
    /// "Reopen Closed Session" (⇧⌘T). In memory only and scoped to the
    /// window: the undo belongs to the window that closed the session, and
    /// persisting it would blur into the restart-restore snapshot, whose
    /// semantics are "restore what the user left open" — not resurrect
    /// things they closed.
    private var closedSessionRecords: [ClosedSessionRecord] = []
    /// FIFO cap for the reopen stack; the oldest entry falls off first.
    private static let closedSessionRecordLimit = 10

    /// Live managers in window-creation order; the persisted snapshot is
    /// one entry per registered manager.
    private static var registry: [TerminalManager] = []
    /// Read-only module access for the authenticated local automation router.
    /// Mutation and window ownership remain private to `TerminalManager`.
    static var automationManagers: [TerminalManager] { registry }
    private struct CLIProjectLaunch {
        let arguments: [String]
        let directory: String
        let path: String?
    }
    /// Folder requests can arrive while macOS is still launching Zshell, before
    /// a WindowGroup has produced a manager/window to receive them.
    private static var pendingDirectories: [String] = []
    /// Captured from SwiftUI's openWindow environment so a Finder request can
    /// reopen Zshell after the user has closed its last window.
    private static var windowOpener: (() -> Void)?
    /// Coalesces launch-time service requests while SwiftUI is still deciding
    /// whether it will create the initial WindowGroup window itself.
    private static var windowRequestScheduled = false
    private static var isOpeningWindow = false
    /// Window snapshots loaded from disk that no window has claimed yet.
    /// Each new manager claims the next; extras beyond the saved count
    /// start fresh.
    private static var pendingRestores: [SessionSnapshot] = []
    /// Terminal scrollback loaded from the sidecar store, keyed by the
    /// `historyKey` each restoring session pane carries. Shared across windows
    /// (keys are unique per pane), so restores read from it without consuming.
    private static var pendingHistories: [String: String] = [:]
    private static var hasLoadedStore = false
    /// Set on app termination so window teardown can't re-save a partial
    /// snapshot over the final full one.
    private static var isQuitting = false
    private static var quittingSessions: [TerminalSession] = []
    private static var isConfirmingApplicationQuit = false
    private static var quitEndsAllSessions = false
    private static var didReopenWindows = false

    init(devServerMonitor: DevServerMonitor? = nil) {
        self.devServerMonitor = devServerMonitor ?? DevServerMonitor()
        _ = AgentConversationHistoryStore.shared
        if !Self.hasLoadedStore {
            Self.hasLoadedStore = true
            Self.pendingRestores = SessionStore.load()
            Self.pendingHistories = TerminalHistoryStore.load()
        }
        Self.registry.append(self)
        var restored = false
        if !Self.pendingRestores.isEmpty {
            restored = restore(from: Self.pendingRestores.removeFirst())
        }
        // Only a window still claiming a snapshot reads the scrollback blobs,
        // so once the last one is claimed they are dead weight — several
        // hundred lines per restored session, held for the life of the process.
        if Self.pendingRestores.isEmpty, !Self.pendingHistories.isEmpty {
            Self.pendingHistories = [:]
        }
        let queuedDirectories = Self.takePendingDirectories()
        if !restored, queuedDirectories.isEmpty {
            startupProjectID = newProject().id
        }
        for directory in queuedDirectories {
            openOrFocusDirectories([directory])
        }
        commandPaletteObservation = AppSettings.shared.$commandPaletteEnabled
            .removeDuplicates()
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                if !enabled { self?.dismissCommandPalette() }
            }
        // Reconfigure live sessions only when font, appearance, theme, or
        // terminal input settings change. Delivery is scheduled onto the main
        // queue because @Published emits in willSet — by then `didSet` has
        // pushed the theme onto NSApp (and the selection into `Theme`), so
        // `refreshAppearance` reads the new state.
        settingsObservation = Publishers.CombineLatest4(
            Publishers.CombineLatest3(
                Publishers.CombineLatest4(
                    AppSettings.shared.$fontFamily.removeDuplicates(),
                    AppSettings.shared.$fontFallbackFamily.removeDuplicates(),
                    AppSettings.shared.$fontSize.removeDuplicates(),
                    AppSettings.shared.$fontThicken.removeDuplicates()
                ),
                Publishers.CombineLatest(
                    Publishers.CombineLatest4(
                        AppSettings.shared.$fontThickenStrength.removeDuplicates(),
                        AppSettings.shared.$terminalLineHeight.removeDuplicates(),
                        AppSettings.shared.$terminalCellWidth.removeDuplicates(),
                        AppSettings.shared.$terminalMinimumContrast.removeDuplicates()
                    ),
                    Publishers.CombineLatest(
                        AppSettings.shared.$fontFeatures.removeDuplicates(),
                        AppSettings.shared.$fontLigatures.removeDuplicates()
                    )
                ),
                Publishers.CombineLatest(
                    AppSettings.shared.$theme.removeDuplicates(),
                    AppSettings.shared.$terminalPaddingColor.removeDuplicates()
                )
            ),
            Publishers.CombineLatest(
                AppSettings.shared.$themeDark.removeDuplicates(),
                AppSettings.shared.$themeLight.removeDuplicates()
            ),
            Publishers.CombineLatest(
                AppSettings.shared.$macosOptionAsAlt.removeDuplicates(),
                AppSettings.shared.$shiftEnterNewline.removeDuplicates()
            ),
            Publishers.CombineLatest(
                AppSettings.shared.$cursorShape.removeDuplicates(),
                AppSettings.shared.$cursorBlinking.removeDuplicates()
            )
        )
        .dropFirst()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.refreshAppearance()
        }
        translucencyObservation = Publishers.CombineLatest(
            AppSettings.shared.$terminalBackgroundOpacity.removeDuplicates(),
            AppSettings.shared.$terminalBackgroundBlur.removeDuplicates()
        )
        .dropFirst()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.refreshTranslucency()
        }
        accessibilityDisplayObserver =
            NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                let manager = self
                assumeMainActor { manager?.refreshTranslucency() }
            }
        groupObservation = ProjectGroupStore.shared.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
        AppSettings.shared.$sortProjectsByUsage.removeDuplicates().dropFirst()
            .sink { [weak self] _ in
                self?.projectCycle = nil
                self?.objectWillChange.send()
            }.store(in: &orderObservations)
        AppSettings.shared.$sortTabsByUsage.removeDuplicates().dropFirst()
            .sink { [weak self] _ in
                self?.projects.forEach { $0.resetTabSelectionCycle() }
                self?.objectWillChange.send()
            }.store(in: &orderObservations)
        // Every project/tab/selection change re-publishes through the manager,
        // so a debounced sink snapshots layout after mutations settle without
        // reading live terminal contents.
        autosaveObservation =
            objectWillChange
            .debounce(for: .milliseconds(500), scheduler: DispatchQueue.main)
            .sink { _ in
                TerminalManager.saveAll(captureTerminalHistory: false)
            }
        // The debounce can swallow changes made just before quitting;
        // capture a final snapshot while the shells are still alive.
        terminationObservation = NotificationCenter.default
            .publisher(for: NSApplication.willTerminateNotification)
            .sink { _ in
                guard !TerminalManager.isQuitting else { return }
                TerminalManager.prepareForApplicationQuit()
            }
        self.devServerMonitor.bind(to: self)
    }

    deinit {
        if let accessibilityDisplayObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(
                accessibilityDisplayObserver
            )
        }
    }

    var selectedProject: Project? {
        projects.first { $0.id == selectedProjectID }
    }

    var selectedSession: TerminalSession? {
        selectedProject?.selectedSession
    }

    /// Diff stacks that should remain in the window hierarchy. The selected
    /// project is included immediately; previously selected projects remain
    /// only when they actually own a diff.
    var projectsWithMountedDiffs: [Project] {
        projects.filter {
            $0.id == selectedProjectID
                || (retainedDiffProjectIDs.contains($0.id) && $0.hasDiffs)
        }
    }

    // MARK: - Projects

    func requestNewProject(in group: ProjectGroup? = nil) {
        guard AppSettings.shared.isCommandEnabled(.newProject) else { return }
        if let group { newProject(in: group) } else { newProject() }
    }

    @discardableResult
    func newProject() -> Project {
        let context = selectedProject?.newSessionDirectoryContext
        let project = makeProject(createInitialSession: false)
        project.newSession(directoryContext: context)
        insert(project)
        return project
    }

    @discardableResult
    func applyWorkspaceTemplate(_ template: WorkspaceTemplate, projectRoot: String) throws -> Project {
        let resolved = try template.resolved(forProjectRoot: projectRoot)
        for tab in resolved.tabs {
            for content in WorkspaceTemplate.contents(in: tab.layout) {
                if case .session(let directory) = content,
                    Self.isRemovingWorktree(containing: directory)
                {
                    throw WorkspaceTemplateError.missingDirectory(directory)
                }
            }
        }
        let project = makeProject(createInitialSession: false)
        project.customName = resolved.name
        project.customDirectory = URL(fileURLWithPath: projectRoot, isDirectory: true).standardizedFileURL.path
        for tab in resolved.tabs { project.appendTemplateTab(tab) }
        project.select(index: resolved.selectedTabIndex)
        insert(project)
        return project
    }

    /// Creates the first template terminal on the host before any project
    /// exists. That proves the host and directory, and yields the canonical
    /// project path the host uses to group its sessions. Every pane is a new
    /// remote session; saved session IDs are never reused.
    @discardableResult
    func applyRemoteWorkspaceTemplate(_ template: WorkspaceTemplate, host: RemoteHost, directory: String) async throws -> Project {
        var recipe = template
        guard recipe.remote != nil else { throw WorkspaceTemplateError.invalidRemote }
        recipe.remote?.directory = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        try recipe.validate()
        guard let remote = recipe.remote,
            let (tabIndex, terminal) = recipe.tabs.enumerated().lazy
                .compactMap({ index, tab in tab.terminals.min { $0.paneIndex < $1.paneIndex }.map { (index, $0) } }).first
        else { throw WorkspaceTemplateError.invalidRemote }
        let sessionID = UUID()
        let directory = remote.directory, command = terminal.argv, initializationCommand = terminal.initializationCommand
        let info = try await Task.detached(priority: .userInitiated) {
            try RemoteHostClient.create(
                host: host, directory: directory, sessionID: sessionID,
                command: command, initializationCommand: initializationCommand)
        }.value
        let project = makeProject(location: .shared(host: host, directory: info.project), createInitialSession: false)
        project.customName = recipe.name
        for (index, tab) in recipe.tabs.enumerated() {
            project.appendTemplateTab(tab, remoteSessionIDs: index == tabIndex ? [terminal.paneIndex: sessionID] : [:])
        }
        project.select(index: recipe.selectedTabIndex)
        insert(project)
        return project
    }

    /// The sidebar group with `id`, if it still exists.
    func projectGroup(id: UUID?) -> ProjectGroup? {
        ProjectGroupStore.shared.group(id: id)
    }

    /// Creates a project inside `group` and selects it. The group decides
    /// where the first terminal starts: a plain group opens in the home
    /// directory and a folder group opens in its folder. Group membership is
    /// deliberately separate from a user-pinned project directory, so moving
    /// the project later never leaves a hidden directory override behind.
    @discardableResult
    func newProject(in group: ProjectGroup) -> Project {
        let project = makeProject(createInitialSession: false)
        project.groupID = group.id
        project.newSession(directory: group.sessionDirectory)
        insert(project)
        persistSidebarGrouping()
        return project
    }

    /// Moves `project` into `group` (nil = out of any group). Existing tabs,
    /// working directories, and an explicit project directory are untouched;
    /// the destination group only supplies the default for future sessions.
    func moveProject(_ project: Project, to group: ProjectGroup?) {
        guard projects.contains(where: { $0 === project }),
            group == nil || projectGroup(id: group?.id) != nil
        else { return }
        let previousGroupID = project.groupID
        project.groupID = group?.id
        if var group, group.isCollapsed {
            group.isCollapsed = false
            ProjectGroupStore.shared.update(group)
        }
        if previousGroupID != project.groupID { persistSidebarGrouping() }
    }

    /// Deletes a global group without closing its projects. Groups are shared
    /// by every Zshell window, so clear membership in every live manager before
    /// removing the saved definition; otherwise projects in another window
    /// retain a stale id and disappear from both grouped and ungrouped lists.
    func deleteProjectGroup(_ group: ProjectGroup) {
        for manager in Self.registry {
            manager.projectCycle = nil
            for project in manager.projects where project.groupID == group.id {
                project.groupID = nil
            }
        }
        ProjectGroupStore.shared.remove(group)
        persistSidebarGrouping()
    }

    func promptForSSHProject() {
        guard AppSettings.shared.isCommandEnabled(.newSSHProject) else { return }
        SSHProjectController.shared.present(for: self)
    }

    func promptForRemoteHosts() { RemoteHostsController.shared.present(for: self) }

    func synchronizeRemoteHost(_ host: RemoteHost, projects listings: [RemoteProjectListing]) throws {
        for project in projects where project.sharedHost?.id == host.id { try project.updateSharedHost(host) }
        let selection = selectedProjectID
        // Catalog insertion uses selection to position each new project beside the previous one.
        isSynchronizingRemoteHost = true
        defer { isSynchronizingRemoteHost = false }
        for listing in listings {
            let project = sharedProject(host: host, directory: listing.directory)
            AgentConversationHistoryStore.shared.importRemote(listing.conversations, host: host, project: project)
            for info in listing.sessions where projectContaining(info) == nil { project.attachRemoteSession(info, countingUsage: false) }
        }
        if let selection { selectedProjectID = selection }
    }

    func openSharedProject(host: RemoteHost, session: RemoteSessionInfo) {
        let project = projectContaining(session) ?? sharedProject(host: host, directory: session.project)
        project.attachRemoteSession(session)
        selectedProjectID = project.id
    }

    /// Template projects can share a host directory with another project, so
    /// a remote session already open anywhere is never attached twice.
    private func projectContaining(_ session: RemoteSessionInfo) -> Project? {
        guard let id = UUID(uuidString: session.sessionId) else { return nil }
        return projects.first { $0.sessions.contains { $0.remoteConnection?.sessionID == id } }
    }

    func sharedProject(host: RemoteHost, directory: String, focus: Bool = true) -> Project {
        if let project = projects.first(where: { $0.sharedHost?.id == host.id && $0.remoteDirectory == directory }) { return project }
        let project = makeProject(location: .shared(host: host, directory: directory), createInitialSession: false)
        project.customName = (directory as NSString).lastPathComponent
        insert(project, focus: focus)
        return project
    }

    func newSSHProject(
        endpoint: SSHEndpoint,
        remoteDirectory: String?,
        authentication: SSHAuthentication = .agent,
        credentialID: UUID? = nil
    ) {
        guard AppSettings.shared.isCommandEnabled(.newSSHProject) else { return }
        let location = ProjectLocation.ssh(
            endpoint: endpoint,
            remoteDirectory: remoteDirectory,
            authentication: authentication,
            credentialID: credentialID
        )
        let project = makeProject(location: location)
        project.customName = endpoint.destination
        insert(project)
        probeRemoteConnection(
            project,
            endpoint: endpoint,
            authentication: authentication,
            credentialID: credentialID
        )
    }

    /// Verifies connectivity once at creation so the Info panel can state the
    /// truth instead of assuming. The project's terminal is the primary
    /// connection path; this only reports its reachability.
    private func probeRemoteConnection(
        _ project: Project,
        endpoint: SSHEndpoint,
        authentication: SSHAuthentication,
        credentialID: UUID?
    ) {
        Task.detached(priority: .utility) {
            let transport = OpenSSHTransport(timeout: 8)
            let state: RemoteConnectionState
            do {
                _ = try transport.run(
                    endpoint: endpoint,
                    command: [":"],
                    authentication: authentication,
                    credentialID: credentialID
                )
                state = .connected
            } catch let error as OpenSSHTransport.TransportError {
                switch error {
                case .failed(_, let output):
                    // The remote's own refusal ("Permission denied", DNS
                    // failures) says more than the generic status message.
                    let detail = [output.stderr, output.stdout]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first { !$0.isEmpty }
                    state = .failed(detail ?? error.localizedDescription)
                case .timedOut:
                    state = .failed(error.localizedDescription)
                }
            } catch {
                state = .failed(error.localizedDescription)
            }
            await MainActor.run {
                project.finishRemoteConnectionProbe(state)
            }
        }
    }

    /// Creates a project rooted at `directory`, with its first terminal
    /// launched there. Used by Zshell's Finder service.
    private func newProject(directory: String, worktree: SessionWorktree? = nil) {
        let project = makeProject(createInitialSession: false)
        project.customName =
            URL(
                fileURLWithPath: directory,
                isDirectory: true
            ).lastPathComponent
        project.customDirectory = directory
        project.newSession(directory: directory, worktree: worktree)
        insert(project)
    }

    /// Creates a CLI-requested project. An empty argv
    /// starts the normal login shell; otherwise the terminal directly execs
    /// the preserved argument vector with the caller's PATH.
    private func newProject(cliLaunch: CLIProjectLaunch) {
        let project = makeProject(createInitialSession: false)
        project.newSession(
            directory: cliLaunch.directory,
            commandArguments: cliLaunch.arguments.isEmpty ? nil : cliLaunch.arguments,
            environmentPath: cliLaunch.path
        )
        insert(project)
    }

    private func insert(_ project: Project, focus: Bool = true) {
        // New projects are unpinned. Keep the existing adjacent insertion within
        // that section; a pinned selection starts the regular section instead.
        if let selectedProjectID,
            let index = projects.firstIndex(where: { $0.id == selectedProjectID }),
            !projects[index].isPinned
        {
            projects.insert(project, at: index + 1)
        } else {
            let destination = projects.firstIndex(where: { !$0.isPinned }) ?? projects.endIndex
            projects.insert(project, at: destination)
        }
        if focus { selectedProjectID = project.id }
    }

    /// The manager hosted by the active Zshell window. AppKit menu commands use
    /// this instead of depending on SwiftUI's focused-value routing.
    static var activeWindowManager: TerminalManager? {
        registry.first { $0.window === NSApp.keyWindow }
            ?? registry.first { $0.window === NSApp.mainWindow }
            ?? registry.last { $0.window != nil }
    }

    /// Opens or focuses projects rooted at `directories` in this window.
    /// Returns the number of projects created; existing paths only move focus.
    @discardableResult
    func openOrFocusDirectories(_ directories: [String]) -> Int {
        var createdCount = 0
        for directory in directories {
            if let project = projects.first(where: {
                $0.customDirectory.flatMap(ZshellApplicationDelegate.normalizedDirectory)
                    == directory
            }) {
                selectedProjectID = project.id
            } else {
                newProject(directory: directory)
                createdCount += 1
            }
        }
        return createdCount
    }

    /// Routes folders from the Finder service into the active Zshell window.
    /// If no window exists yet, the next WindowGroup manager claims them.
    static func openDirectories(_ directories: [String]) {
        guard !directories.isEmpty else { return }
        guard let manager = activeWindowManager else {
            pendingDirectories.append(contentsOf: directories)
            requestWindowForPendingDirectories()
            return
        }

        manager.openOrFocusDirectories(directories)
        manager.window?.makeKeyAndOrderFront(nil)
    }

    /// Called as soon as SwiftUI gives this manager an AppKit window. A
    /// launch-time Finder request may have been queued before that happened.
    func attach(to window: NSWindow) {
        self.window = window
        devServerMonitor.attach(to: window)
        ApplicationPresenceController.shared.attach(to: window)
        refreshTranslucency()
        if agentPaletteKeyMonitor == nil {
            agentPaletteKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) {
                [weak self, weak window] event in
                guard let self, let window,
                    event.window === window,
                    !TerminalCommandRouting.isBlockingCommands(in: window),
                    AppSettings.shared.matches(event, command: .agentPalette)
                else { return event }
                self.toggleAgentPalette()
                return nil
            }
        }
        Self.isOpeningWindow = false
        let directories = Self.takePendingDirectories()
        if !directories.isEmpty, let startupProjectID,
            let startupProject = projects.first(where: { $0.id == startupProjectID })
        {
            startupProject.terminateAll()
            remove(startupProject)
        }
        startupProjectID = nil
        openOrFocusDirectories(directories)
        if !directories.isEmpty {
            window.makeKeyAndOrderFront(nil)
        }
    }

    private static func takePendingDirectories() -> [String] {
        let directories = pendingDirectories
        pendingDirectories = []
        return directories
    }

    /// Creates a fresh project beside the current one for the bundled CLI.
    static func openCLIProject(
        arguments: [String],
        directory: String,
        path: String?
    ) {
        let manager =
            registry.first { $0.window === NSApp.keyWindow }
            ?? registry.first { $0.window === NSApp.mainWindow }
            ?? registry.last { $0.window != nil }
        guard let manager else { return }
        if arguments.count == 1,
            let entry = QuickLaunchStore.shared.entries.first(where: { $0.name == arguments[0] })
        {
            manager.runQuickLaunchEntry(entry)
            manager.window?.makeKeyAndOrderFront(nil)
            return
        }
        manager.newProject(
            cliLaunch: CLIProjectLaunch(
                arguments: arguments,
                directory: directory,
                path: path
            )
        )
        manager.window?.makeKeyAndOrderFront(nil)
    }

    /// Installs SwiftUI's WindowGroup opener before any window needs to appear.
    /// Commands are constructed during app launch even when macOS starts Zshell
    /// solely to handle a service request.
    static func registerWindowOpener(_ open: @escaping () -> Void) {
        windowOpener = open
        requestWindowForPendingDirectories()
    }

    static func showWorkspace() {
        NSApp.activate()
        if let window = activeWindowManager?.window {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            windowOpener?()
        }
    }

    private static func requestWindowForPendingDirectories() {
        guard !pendingDirectories.isEmpty,
            !registry.contains(where: { $0.window != nil }),
            !windowRequestScheduled,
            !isOpeningWindow
        else { return }

        windowRequestScheduled = true
        // Give SwiftUI's normal cold-launch window one turn to attach first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            windowRequestScheduled = false
            guard !pendingDirectories.isEmpty,
                !registry.contains(where: { $0.window != nil }),
                !isOpeningWindow
            else { return }

            isOpeningWindow = true
            if let window = NSApp.windows.first(where: {
                $0.identifier?.rawValue.hasPrefix("main") == true
            }) {
                window.makeKeyAndOrderFront(nil)
            } else if let windowOpener {
                windowOpener()
            } else {
                isOpeningWindow = false
            }
        }
    }

    private func makeProject(
        location: ProjectLocation = .local,
        isPinned: Bool = false,
        createInitialSession: Bool = true
    ) -> Project {
        projectCounter += 1
        let project = Project(
            fallbackName: "Project \(projectCounter)",
            manager: self,
            location: location,
            isPinned: isPinned,
            createInitialSession: createInitialSession
        )
        // Close instrumentation flows from the project (where every close
        // path converges) into this window's reopen stack.
        project.onSessionClosed = { [weak self] record in
            self?.recordClosedSession(record)
        }
        projectObservations[project.id] = project.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        return project
    }

    func makeConversationHistoryProject(_ record: AgentConversationHistoryRecord, focus: Bool) -> Project {
        let project = makeProject(createInitialSession: false)
        project.conversationHistoryProjectID = record.projectID
        project.customName = Project.normalizedCustomName(record.projectName)
        project.customDirectory = record.identity.workingDirectory
        projects.append(project)
        if focus { selectedProjectID = project.id }
        return project
    }

    func close(_ project: Project) {
        guard AppSettings.shared.isCommandEnabled(.closeProject) else { return }
        guard projects.contains(where: { $0 === project }), !Self.isQuitting,
            !Self.isConfirmingApplicationQuit, !isConfirmingWindowClose,
            !UnsavedChangesConfirmation.isPending
        else { return }
        let worktreeSessions = project.sessions.filter { $0.worktree != nil }
        guard project.hasUnsavedChanges || !worktreeSessions.isEmpty else {
            project.terminateAll()
            remove(project)
            return
        }
        guard let confirmation = UnsavedChangesConfirmation() else { return }
        Task { @MainActor in
            var choices: [(session: TerminalSession, removeWorktree: Bool)] = []
            // Edits and new worktree sessions can arrive while a sheet is open.
            while true {
                guard projects.contains(where: { $0 === project }),
                    await project.confirmUnsavedChanges(using: confirmation, in: window)
                else { return }
                guard
                    let session = project.sessions.first(where: { session in
                        session.worktree != nil && !choices.contains(where: { $0.session === session })
                    })
                else { break }
                let closing =
                    choices.map(\.session)
                    + project.sessions.filter { candidate in
                        !choices.contains(where: { $0.session === candidate })
                    }
                guard let remove = await confirmCloseWorktreeSession(session, in: project, closingSessions: closing) else { return }
                choices.append((session, remove))
            }
            confirmation.commitDiscards()
            project.closeApprovedContents(project.tabs.flatMap(\.allContents), preserving: choices.map(\.session))
            do { try await closeApprovedWorktreeSessions(choices, in: project) } catch {
                await showWorktreeError(error, in: window); return
            }
            // Content opened during cleanup has not been approved for closing.
            if project.tabs.isEmpty { remove(project) }
        }
    }

    private func remove(_ project: Project) {
        guard let index = projects.firstIndex(where: { $0.id == project.id }) else { return }
        let order = selectedProjectID == project.id && AppSettings.shared.sortProjectsByUsage ? sidebarOrderedProjects : projects
        projects.remove(at: index)
        projectObservations[project.id] = nil
        if selectedProjectID == project.id, let position = order.firstIndex(where: { $0.id == project.id }) {
            selectedProjectID = (order.dropFirst(position + 1).first ?? order.prefix(position).last)?.id
        }
        retainedDiffProjectIDs.remove(project.id)
        // Nothing left to inspect once the last project is gone, so collapse
        // the right sidebar — its panels all track the selected session.
        if projects.isEmpty {
            isPanelVisible = false
        }
    }

    func setPinned(_ pinned: Bool, for project: Project) {
        guard project.isPinned != pinned,
            let index = projects.firstIndex(where: { $0.id == project.id })
        else { return }

        projects.remove(at: index)
        project.isPinned = pinned
        let destination = projects.firstIndex(where: { !$0.isPinned }) ?? projects.endIndex
        projects.insert(project, at: destination)
    }

    /// Moves a dragged project across `targetID` within its pinned or unpinned
    /// section. Selection continues to follow its project ID.
    func moveProject(_ draggedID: UUID, to targetID: UUID) {
        guard draggedID != targetID,
            let draggedIndex = projects.firstIndex(where: { $0.id == draggedID }),
            let targetIndex = projects.firstIndex(where: { $0.id == targetID }),
            projects[draggedIndex].isPinned == projects[targetIndex].isPinned
        else { return }

        var reorderedProjects = projects
        let draggedProject = reorderedProjects.remove(at: draggedIndex)
        reorderedProjects.insert(draggedProject, at: targetIndex)
        projects = reorderedProjects
    }

    /// Dragging and session snapshots always use the underlying manual order.
    private var sidebarTopLevelItems: [ProjectSidebarItem] {
        let groups = ProjectGroupStore.shared.groups
        let groupIDs = Set(groups.map(\.id))
        let projectIDs = projects.compactMap { project in
            project.groupID.map { groupIDs.contains($0) } == true ? nil : project.id
        }
        return ProjectSidebarOrder.normalized(
            preferredSidebarOrder,
            projectIDs: projectIDs,
            groupIDs: groups.map(\.id)
        )
    }

    func moveSidebarItem(_ item: ProjectSidebarItem, to target: ProjectSidebarItem?) {
        let current = sidebarTopLevelItems
        var targetOrder: [ProjectSidebarItem]?
        if case .group = item, AppSettings.shared.sortProjectsByUsage {
            // A header drops into a visible slot even when the project in that slot has moved.
            let topLevel = Set(current)
            targetOrder = sidebarRows().filter(topLevel.contains)
        }
        let moved = ProjectSidebarOrder.moving(item, to: target, in: current, targetOrder: targetOrder)
        guard moved != current else { return }
        preferredSidebarOrder = moved
        persistSidebarGrouping()
    }

    func sidebarRows(includingCollapsed: Bool = false) -> [ProjectSidebarItem] {
        var members: [UUID: [UUID]] = [:]
        var usage: [UUID: (isPinned: Bool, count: Int)] = [:]
        let sortByUsage = AppSettings.shared.sortProjectsByUsage
        for project in projects {
            if let id = project.groupID { members[id, default: []].append(project.id) }
            if sortByUsage { usage[project.id] = (project.isPinned, project.selectionCount) }
        }
        let collapsed = includingCollapsed ? [] : Set(ProjectGroupStore.shared.groups.filter(\.isCollapsed).map(\.id))
        return ProjectSidebarOrder.rows(in: sidebarTopLevelItems, members: members, collapsedGroups: collapsed, usage: usage)
    }

    private func sidebarProjects(includingCollapsed: Bool) -> [Project] {
        let byID = Dictionary(uniqueKeysWithValues: projects.map { ($0.id, $0) })
        return sidebarRows(includingCollapsed: includingCollapsed).compactMap { row in
            row.projectID.flatMap { byID[$0] }
        }
    }

    var sidebarOrderedProjects: [Project] {
        sidebarProjects(includingCollapsed: true)
    }

    var visibleSidebarProjects: [Project] {
        sidebarProjects(includingCollapsed: false)
    }

    func selectProject(index: Int) {
        guard AppSettings.shared.isCommandEnabled(.switchProject) else { return }
        let visible = visibleSidebarProjects
        guard visible.indices.contains(index) else { return }
        selectedProjectID = visible[index].id
    }

    func selectNextProject() {
        guard AppSettings.shared.isCommandEnabled(.nextProject) else { return }
        shiftProjectSelection(by: 1)
    }

    func selectPreviousProject() {
        guard AppSettings.shared.isCommandEnabled(.previousProject) else { return }
        shiftProjectSelection(by: -1)
    }

    private func shiftProjectSelection(by offset: Int) {
        let cycling = AppSettings.shared.sortProjectsByUsage
        let cycle = (cycling ? projectCycle : nil) ?? WorkspaceSelectionCycle(sidebarRows(includingCollapsed: true).compactMap(\.projectID))
        guard let next = cycle.destination(from: selectedProjectID, by: offset) else { return }
        selectedProjectID = next
        if cycling { projectCycle = cycle }
    }

    // MARK: - Sessions

    /// New session in the current project; creates a project if none exist.
    /// `commandArguments` execs an explicit argv instead of the login shell.
    func newSession(directory: String? = nil, commandArguments: [String]? = nil) {
        guard AppSettings.shared.isCommandEnabled(.newSession) else { return }
        guard let project = selectedProject else {
            if let commandArguments {
                let project = makeProject(createInitialSession: false)
                project.newSession(directory: directory, commandArguments: commandArguments)
                insert(project)
            } else if let directory {
                newProject(directory: directory)
            } else {
                newProject()
            }
            return
        }
        project.newSession(directory: directory, commandArguments: commandArguments)
    }

    /// Runs a Quick Launch entry in a fresh project. The entry's action runs
    /// first, then the effective terminal startup argv keeps the project open
    /// at a normal shell prompt.
    func runQuickLaunchEntry(_ entry: QuickLaunchEntry) {
        guard AppSettings.shared.isCommandEnabled(.quickLaunch) else { return }
        let arguments = entry.launchArguments(
            startupCommand: TerminalSession.quickLaunchStartupCommand()
        )
        let directory: String?
        if case .command(_, let pinned) = entry.kind {
            directory = pinned
        } else {
            directory = nil
        }
        let project = makeProject(createInitialSession: false)
        project.customName = entry.name
        project.customDirectory = directory
        project.newSession(
            directory: directory, directoryContext: selectedProject?.newSessionDirectoryContext,
            commandArguments: arguments)
        insert(project)
    }

    /// Whether "Reopen Closed Session" (⇧⌘T) has history to act on.
    var canReopenClosedSession: Bool {
        !closedSessionRecords.isEmpty
    }

    /// Reopens the most recently closed session as a fresh shell: in its
    /// original project while that project is still open here, else in the
    /// focused project, else in a new project — the same fallback a plain
    /// new session follows. One call pops one entry, so repeating the
    /// command walks back through the close history.
    func reopenClosedSession() {
        guard AppSettings.shared.isCommandEnabled(.reopenClosedSession) else { return }
        guard let record = closedSessionRecords.popLast() else { return }
        let worktree = record.worktree.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
        let directory =
            record.worktree != nil && worktree == nil
            ? record.worktree!.repositoryRoot : record.workingDirectory
        if let project = record.projectID.flatMap({ projectID in
            projects.first { $0.id == projectID }
        }) ?? selectedProject {
            selectedProjectID = project.id
            project.newSession(
                directory: directory,
                tabTitle: record.customTitle,
                worktree: worktree
            )
            if let tab = project.selectedTab {
                project.moveTab(tab.id, toGroup: project.tabGroup(id: record.tabGroupID)?.id)
            }
        } else {
            // No project left in this window: start one anchored at the
            // recorded directory. The tab title is only carried when a
            // project already exists to open the tab in.
            newProject(directory: directory, worktree: worktree)
        }
    }

    private func recordClosedSession(_ record: ClosedSessionRecord) {
        closedSessionRecords.append(record)
        // Appends happen one at a time, so at most one entry sits past the
        // cap; the oldest is evicted first.
        if closedSessionRecords.count > Self.closedSessionRecordLimit {
            closedSessionRecords.removeFirst()
        }
    }

    /// Opens a browser tab in the current project. Zshell remains
    /// project-oriented, so invoking it from the no-project state first creates
    /// the normal project shell and places the browser beside it.
    func newBrowserTab(initialURL: String? = nil) {
        guard AppSettings.shared.isCommandEnabled(.newBrowserTab) else { return }
        let project = selectedProject ?? newProject()
        project.newBrowserTab(
            initialURL: initialURL,
            initialFocus: initialURL == nil ? .addressBar : .webContent
        )
    }

    /// Opens a browser beside the focused pane in the current tab.
    func newBrowserPane(
        toward edge: PaneDropEdge = .right,
        initialURL: String? = nil
    ) {
        guard AppSettings.shared.isCommandEnabled(.newBrowserPane) else { return }
        selectedProject?.newBrowserPane(
            toward: edge,
            initialURL: initialURL,
            initialFocus: initialURL == nil ? .addressBar : .webContent
        )
    }

    /// Current transfer targets for a native tab menu. Every project in every
    /// other live manager is eligible unless moving would violate the two
    /// content-scope constraints checked again by `moveTab`.
    func tabMoveDestinations(for tabID: UUID, in sourceProjectID: UUID) -> [TabMoveDestination] {
        guard let source = projects.first(where: { $0.id == sourceProjectID }),
            let tab = source.tabs.first(where: { $0.id == tabID })
        else { return [] }

        let aliases = Set(tab.sessions.compactMap { $0.agentStatus?.alias })
        return Self.registry.flatMap { manager in
            manager.projects.compactMap { project in
                guard manager !== self || project.id != sourceProjectID else { return nil }
                let destinationAliases = Set(project.sessions.compactMap { $0.agentStatus?.alias })
                return TabMoveDestination(
                    managerID: ObjectIdentifier(manager),
                    projectID: project.id,
                    title: project.name,
                    windowTitle: manager === self ? nil : manager.window?.title,
                    isEnabled: tab.diffs.isEmpty && source.location == project.location
                        && aliases.isDisjoint(with: destinationAliases)
                )
            }
        }
    }

    /// Moves one live tab across project and window ownership as a synchronous
    /// main-actor transaction. No close/terminate path runs, so the complete
    /// pane tree and each long-lived content object survive intact.
    @discardableResult
    func moveTab(
        id tabID: UUID,
        from sourceProjectID: UUID,
        to destinationProjectID: UUID,
        in destinationManagerID: ObjectIdentifier
    ) -> TabMoveResult {
        guard let source = projects.first(where: { $0.id == sourceProjectID }),
            let tab = source.tabs.first(where: { $0.id == tabID }),
            let destinationManager = Self.registry.first(where: {
                ObjectIdentifier($0) == destinationManagerID
            }),
            let destination = destinationManager.projects.first(where: {
                $0.id == destinationProjectID
            }),
            source !== destination
        else { return TabMoveResult(failure: .unavailable) }

        guard tab.diffs.isEmpty else {
            return TabMoveResult(failure: .containsDiff)
        }
        guard source.location == destination.location else {
            return TabMoveResult(failure: .incompatibleLocation)
        }
        let destinationAliases = Set(destination.sessions.compactMap { $0.agentStatus?.alias })
        if let conflict = tab.sessions.compactMap({ $0.agentStatus?.alias })
            .first(where: destinationAliases.contains)
        {
            return TabMoveResult(failure: .agentAliasConflict(conflict))
        }

        guard let moved = source.detachTabForTransfer(id: tabID) else {
            return TabMoveResult(failure: .unavailable)
        }
        destination.adoptTransferredTab(moved, manager: destinationManager)
        destinationManager.selectedProjectID = destination.id
        destinationManager.window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return TabMoveResult(failure: nil)
    }

    /// Pulls a live tab out into a newly created project. Passing a group puts
    /// that project under its sidebar section; nil creates an ungrouped
    /// project. The tab is adopted without recreating its PTYs or pane tree.
    /// If validation fails, no placeholder project is left behind.
    @discardableResult
    func moveTabToNewProject(
        id tabID: UUID,
        from sourceProjectID: UUID,
        in group: ProjectGroup?
    ) -> TabMoveResult {
        guard let source = projects.first(where: { $0.id == sourceProjectID }),
            let tab = source.tabs.first(where: { $0.id == tabID })
        else { return TabMoveResult(failure: .unavailable) }

        guard tab.diffs.isEmpty else {
            return TabMoveResult(failure: .containsDiff)
        }

        let destination = makeProject(location: source.location, createInitialSession: false)
        destination.launchSettings = source.launchSettings
        destination.customDirectory = source.customDirectory
        destination.finishRemoteConnectionProbe(source.remoteConnectionState)
        destination.groupID = group?.id
        insert(destination)
        guard let moved = source.detachTabForTransfer(id: tabID) else {
            remove(destination)
            return TabMoveResult(failure: .unavailable)
        }
        destination.adoptTransferredTab(moved, manager: self)
        return TabMoveResult(failure: nil)
    }

    /// Folds every live tab from one project into another project as a new tab
    /// group. Terminal processes and pane trees remain intact; only ownership
    /// changes before the now-empty source project is removed.
    @discardableResult
    func moveProjectTabs(
        from sourceProjectID: UUID,
        to destinationProjectID: UUID
    ) -> ProjectMoveResult {
        guard sourceProjectID != destinationProjectID,
            let source = projects.first(where: { $0.id == sourceProjectID }),
            let destination = projects.first(where: { $0.id == destinationProjectID }),
            !source.tabs.isEmpty
        else { return ProjectMoveResult(failure: .unavailable) }

        guard source.tabs.allSatisfy({ $0.diffs.isEmpty }) else {
            return ProjectMoveResult(failure: .containsDiff)
        }
        guard source.location == destination.location else {
            return ProjectMoveResult(failure: .incompatibleLocation)
        }
        let destinationAliases = Set(destination.sessions.compactMap { $0.agentStatus?.alias })
        if let conflict = source.sessions.compactMap({ $0.agentStatus?.alias })
            .first(where: destinationAliases.contains)
        {
            return ProjectMoveResult(failure: .agentAliasConflict(conflict))
        }

        let sourceName = source.name
        let sourceSelection = source.selectedTabID
        let tabIDs = source.tabs.map(\.id)
        let shouldCreateGroup =
            tabIDs.count > 1
            && source.tabs.contains(where: { !$0.isPinned })
        let group =
            shouldCreateGroup
            ? destination.createTabGroup(named: sourceName)
            : nil
        for tabID in tabIDs {
            guard let tab = source.detachTabForTransfer(id: tabID) else { continue }
            destination.adoptTransferredTab(tab, manager: self)
            if !tab.isPinned, let group {
                destination.moveTab(tab.id, toGroup: group.id)
            }
        }
        if let sourceSelection,
            destination.tabs.contains(where: { $0.id == sourceSelection })
        {
            destination.selectedTabID = sourceSelection
        }
        remove(source)
        selectedProjectID = destination.id
        return ProjectMoveResult(failure: nil)
    }

    /// Folds every project in a sidebar group into one destination project.
    /// Validation covers the complete batch before ownership changes so a
    /// rejected group drag never leaves only part of the group transferred.
    @discardableResult
    func moveGroupTabs(
        from sourceGroupID: UUID,
        to destinationProjectID: UUID
    ) -> ProjectMoveResult {
        guard ProjectGroupStore.shared.group(id: sourceGroupID) != nil,
            let destination = projects.first(where: { $0.id == destinationProjectID })
        else { return ProjectMoveResult(failure: .unavailable) }

        let sources = projects.filter {
            $0.groupID == sourceGroupID && $0.id != destination.id && !$0.tabs.isEmpty
        }
        guard !sources.isEmpty else { return ProjectMoveResult(failure: .unavailable) }

        guard
            sources.allSatisfy({ source in
                source.location == destination.location
                    && source.tabs.allSatisfy { $0.diffs.isEmpty }
            })
        else {
            if sources.contains(where: { $0.location != destination.location }) {
                return ProjectMoveResult(failure: .incompatibleLocation)
            }
            return ProjectMoveResult(failure: .containsDiff)
        }

        var aliases = Set(destination.sessions.compactMap { $0.agentStatus?.alias })
        for source in sources {
            if let conflict = source.sessions.compactMap({ $0.agentStatus?.alias })
                .first(where: aliases.contains)
            {
                return ProjectMoveResult(failure: .agentAliasConflict(conflict))
            }
            aliases.formUnion(source.sessions.compactMap { $0.agentStatus?.alias })
        }

        let plans = sources.map { source in
            (
                projectID: source.id,
                sourceName: source.name,
                selectedTabID: source.selectedTabID,
                tabIDs: source.tabs.map(\.id),
                shouldCreateGroup: source.tabs.count > 1
                    && source.tabs.contains(where: { !$0.isPinned })
            )
        }
        for plan in plans {
            guard let source = projects.first(where: { $0.id == plan.projectID }) else { continue }
            let group =
                plan.shouldCreateGroup
                ? destination.createTabGroup(named: plan.sourceName)
                : nil
            for tabID in plan.tabIDs {
                guard let tab = source.detachTabForTransfer(id: tabID) else { continue }
                destination.adoptTransferredTab(tab, manager: self)
                if !tab.isPinned, let group {
                    destination.moveTab(tab.id, toGroup: group.id)
                }
            }
            if let selectedTabID = plan.selectedTabID,
                destination.tabs.contains(where: { $0.id == selectedTabID })
            {
                destination.selectedTabID = selectedTabID
            }
            remove(source)
        }
        selectedProjectID = destination.id
        return ProjectMoveResult(failure: nil)
    }

    /// Brings `session` to the foreground: selects its project and tab, then
    /// focuses its pane. Backs the command palette's session switcher; a no-op
    /// if the session is no longer open anywhere.
    func revealSession(_ session: TerminalSession) {
        for project in projects {
            for tab in project.tabs {
                guard let paneID = tab.paneID(forContent: session.id) else { continue }
                selectedProjectID = project.id
                project.selectedTabID = tab.id
                tab.focusPane(paneID)
                return
            }
        }
    }

    /// Activates Zshell and reveals the session that emitted a desktop
    /// notification. Searches every open window; if the session is gone,
    /// still brings the app forward so the click isn't a dead end.
    static func revealSession(id: UUID) {
        NSApp.activate()
        for manager in registry {
            for project in manager.projects {
                for session in project.sessions where session.id == id {
                    manager.revealSession(session)
                    manager.window?.makeKeyAndOrderFront(nil)
                    return
                }
            }
        }
        // Session closed since the banner was posted — surface any live window.
        if let manager = registry.first(where: { $0.window != nil }) {
            manager.window?.makeKeyAndOrderFront(nil)
        }
    }

    static func notificationContext(
        for target: TerminalNotificationTarget, requiringWindow: Bool = false
    ) -> ZshellAutomationRouter.PaneContext? {
        var remoteFallback: ZshellAutomationRouter.PaneContext?
        for manager in registry where !requiringWindow || manager.window != nil {
            for project in manager.projects {
                for context in ZshellAutomationRouter.projectContexts(project, manager: manager) {
                    guard let session = context.session, !session.hasExited else { continue }
                    if let hostID = target.remoteHostID, let remoteID = target.remoteSessionID {
                        if session.remoteConnection?.host.id == hostID && session.remoteConnection?.sessionID == remoteID {
                            if session.id == target.terminalID { return context }
                            if remoteFallback == nil { remoteFallback = context }
                        }
                    } else if session.id == target.terminalID {
                        return context
                    }
                }
            }
        }
        return remoteFallback
    }

    static func connectedRemoteNotificationSession(
        for target: TerminalNotificationTarget, excluding excludedID: UUID? = nil
    ) -> TerminalSession? {
        guard let hostID = target.remoteHostID, let remoteID = target.remoteSessionID else { return nil }
        for manager in registry {
            for project in manager.projects {
                for context in ZshellAutomationRouter.projectContexts(project, manager: manager) {
                    guard let session = context.session, session.id != excludedID, !session.hasExited,
                        session.remoteConnection?.host.id == hostID,
                        session.remoteConnection?.sessionID == remoteID,
                        session.remoteStatus?.state == .connected
                    else { continue }
                    return session
                }
            }
        }
        return nil
    }

    static func notificationSession(for target: TerminalNotificationTarget) -> TerminalSession? {
        if let session = notificationContext(for: target)?.session {
            if session.remoteConnection != nil, session.remoteStatus?.state != .connected {
                return connectedRemoteNotificationSession(for: target) ?? session
            }
            return session
        }
        guard target.remoteHostID == nil, let id = target.terminalID else { return nil }
        return GlobalTerminalOverlay.shared.notificationPane(for: id)?.session
    }

    static func notificationAvailable(for target: TerminalNotificationTarget) -> Bool {
        if notificationContext(for: target, requiringWindow: true) != nil { return true }
        guard target.remoteHostID == nil, let id = target.terminalID else { return false }
        return GlobalTerminalOverlay.shared.canRevealNotification(sessionID: id)
    }

    @discardableResult
    static func revealNotification(target: TerminalNotificationTarget) -> Bool {
        guard let context = notificationContext(for: target, requiringWindow: true), let session = context.session,
            let window = context.manager.window
        else {
            guard target.remoteHostID == nil, let id = target.terminalID else { return false }
            return GlobalTerminalOverlay.shared.revealNotification(sessionID: id)
        }
        NSApp.activate()
        context.manager.revealSession(session)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        // The project/tab selection reparents the surface on the next UI pass.
        // Recheck focus so a second click cannot be undone by this deferred work.
        DispatchQueue.main.async { [weak window, weak session] in
            guard let window, window.isKeyWindow, let session, session.surface.window === window,
                let current = notificationContext(for: target, requiringWindow: true), current.session === session,
                current.project.selectedTabID == current.tab.id,
                current.manager.selectedProjectID == current.project.id,
                current.tab.focusedPaneID == current.pane.id
            else { return }
            window.makeFirstResponder(session.surface)
        }
        session.markAutomationAgentSeen()
        return true
    }

    /// "Seen" is a model focus decision, not an API read. A background CLI can
    /// inspect output repeatedly without clearing a finished badge; selecting
    /// the pane through any UI path clears it on the next monitor tick.
    static var automationFocusedSessionID: UUID? {
        guard NSApp.isActive else { return nil }
        for manager in registry where manager.window?.isKeyWindow == true {
            guard let project = manager.selectedProject,
                let tab = project.selectedTab,
                let pane = tab.focusedPane,
                case .session(let session) = pane.content
            else { continue }
            return session.id
        }
        return nil
    }

    static func automationIsSessionFocused(_ id: UUID) -> Bool {
        automationFocusedSessionID == id
    }

    var hasAgentAttention: Bool {
        projects.contains { project in
            project.sessions.contains {
                $0.agentStatus?.phase == .blocked || $0.agentStatus?.phase == .done
            }
        }
    }

    @discardableResult
    func revealAgentSession(id: UUID) -> Bool {
        guard AppSettings.shared.isCommandEnabled(.agentPalette),
            let session = projects.lazy.flatMap(\.sessions).first(where: { $0.id == id }),
            !session.hasExited, session.agentStatus != nil, let window
        else { return false }
        revealSession(session)
        session.markAutomationAgentSeen()
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async { [weak self, weak session] in
            guard let self, let session else { return }
            self.focusAgentSession(session, attemptsRemaining: 8)
        }
        return true
    }

    private func focusAgentSession(_ session: TerminalSession, attemptsRemaining: Int) {
        guard let window, window.isKeyWindow, !isWorkspacePaletteVisible,
            case .session(let focused)? = selectedProject?.focusedContent, focused === session
        else { return }
        if session.surface.window === window, let container = session.surface.superview as? TerminalContainerView,
            container.focusOnAppear, !container.isHiddenOrHasHiddenAncestor
        {
            window.makeFirstResponder(session.surface)
            if window.firstResponder === session.surface { return }
        }
        guard attemptsRemaining > 0 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) { [weak self, weak session] in
            guard let self, let session else { return }
            self.focusAgentSession(session, attemptsRemaining: attemptsRemaining - 1)
        }
    }

    func toggleAgentPalette() {
        if agentPalette.isPresented {
            agentPalette.dismiss(restoreFocus: true)
            return
        }
        guard AppSettings.shared.isCommandEnabled(.agentPalette) else { return }
        guard let window else { return }
        if isCommandPaletteVisible {
            let displacedResponder = commandPalettePreviousResponder
            dismissCommandPalette()
            agentPalette.present(
                for: self,
                in: window,
                restoring: displacedResponder
            )
            return
        }
        agentPalette.present(for: self, in: window)
    }

    /// Cycles blocked agents first, then unseen completions, preserving project,
    /// tab, and split-tree order within each state. Only an explicit focus
    /// action acknowledges `done`; automation reads never call this path.
    func focusNextAgentAttention() {
        guard AppSettings.shared.isCommandEnabled(.agentAttention) else { return }
        let ordered = projects.flatMap { project in
            project.tabs.flatMap(\.sessions)
        }
        let attention =
            ordered.filter { $0.agentStatus?.phase == .blocked }
            + ordered.filter { $0.agentStatus?.phase == .done }
        guard !attention.isEmpty else { return }

        let currentID: UUID? = {
            guard let pane = selectedProject?.selectedTab?.focusedPane,
                case .session(let session) = pane.content
            else { return nil }
            return session.id
        }()
        let next: TerminalSession
        if let currentID,
            let index = attention.firstIndex(where: { $0.id == currentID })
        {
            next = attention[(index + 1) % attention.count]
        } else {
            next = attention[0]
        }
        revealSession(next)
        next.markAutomationAgentSeen()
        window?.makeKeyAndOrderFront(nil)
    }

    /// Clears the terminal in the focused pane. No-op while another content
    /// kind is focused, so ⌘K never wipes an off-screen terminal.
    func clearActiveTerminal() {
        if case .session(let session)? = selectedProject?.focusedContent {
            session.clear()
        }
    }

    /// Whether ⌘K has a terminal on screen to act on right now.
    var canClearActiveTerminal: Bool {
        if case .session? = selectedProject?.focusedContent { return true }
        return false
    }

    /// Toggles the focused session's prompt queue bar. Terminal-scoped like
    /// clearActiveTerminal, so ⌘⇧M never opens a bar over a file, browser, or
    /// diff pane.
    func togglePromptQueue() {
        if case .session(let session)? = selectedProject?.focusedContent {
            guard AppSettings.shared.promptQueueEnabled else {
                SettingsWindowController.shared.show(category: .terminal, section: String(localized: "Prompt Queue"))
                return
            }
            session.promptQueue.togglePresentation()
        }
    }

    /// Whether ⌘⇧M has a terminal pane to act on right now.
    var canTogglePromptQueue: Bool {
        if case .session? = selectedProject?.focusedContent { return true }
        return false
    }

    /// Routes a Find menu command to the focused pane. Driven off the focused
    /// pane rather than the first responder, so ⌘F and ⌘G keep working while
    /// the find bar's own field holds keyboard focus.
    func performFindAction(_ action: FindAction) {
        let command: AppCommand? =
            switch action {
            case .show: .find
            case .replace: .findAndReplace
            case .next: .findNext
            case .previous: .findPrevious
            case .useSelection: .useSelectionForFind
            case .hide: nil
            }
        if let command, !AppSettings.shared.isCommandEnabled(command) { return }
        switch selectedProject?.focusedContent {
        case .session(let session): session.find.perform(action)
        case .file(let file): file.performFindAction(action)
        case .browser(let browser): browser.performFindAction(action)
        case .diff, .none: break
        }
    }

    /// Swaps the focused markdown file between its rendered form and its
    /// source. The choice is global, like the diff viewer's review/edit mode.
    func toggleMarkdownPreview() {
        guard canToggleMarkdownPreview else { return }
        MarkdownViewPreferences.shared.showsSource.toggle()
    }

    var canToggleMarkdownPreview: Bool {
        guard case .file(let file)? = selectedProject?.focusedContent else { return false }
        return FileViewerContainerView.isMarkdown(file.path)
    }

    /// Whether the Find menu has something searchable on screen right now.
    /// Diffs render their own views rather than a searchable text view.
    var canFind: Bool {
        switch selectedProject?.focusedContent {
        case .session, .file, .browser: return true
        case .diff, .none: return false
        }
    }

    /// Whether Find and Replace has an editable pane to act on: terminal
    /// output and diffs are read-only, so replace is only offered for a file —
    /// and not for rendered markdown.
    var canReplace: Bool {
        guard case .file(let file)? = selectedProject?.focusedContent else { return false }
        return !file.showsRenderedMarkdown
    }

    /// Closes the focused pane (⌘W). When it's the last pane in its tab the
    /// tab closes too — matching the old single-content-tab behavior. Once the
    /// project has no tabs left, ⌘W closes the project itself.
    func closeSelectedTab() {
        guard AppSettings.shared.isCommandEnabled(.closePane) else { return }
        if GlobalTerminalOverlay.shared.focusedWorkspace != nil {
            GlobalTerminalOverlay.shared.closeFocusedPane()
            return
        }
        guard let project = selectedProject else { return }
        if project.tabs.isEmpty {
            close(project)
        } else {
            project.closeFocusedPane()
        }
    }

    // MARK: - Panes

    func splitRight() { split(toward: .right) }
    func splitLeft() { split(toward: .left) }
    func splitDown() { split(toward: .bottom) }
    func splitUp() { split(toward: .top) }
    func split(toward edge: PaneDropEdge) {
        guard GlobalTerminalOverlay.shared.focusedWorkspace != nil else {
            selectedProject?.split(toward: edge)
            return
        }
        let command: AppCommand
        switch edge {
        case .right: command = .splitRight
        case .left: command = .splitLeft
        case .top: command = .splitUp
        case .bottom: command = .splitDown
        }
        guard AppSettings.shared.isCommandEnabled(command) else { return }
        GlobalTerminalOverlay.shared.split(toward: edge)
    }

    private var paneCommandTab: PaneTab? {
        GlobalTerminalOverlay.shared.focusedWorkspace ?? selectedProject?.selectedTab
    }

    private func performPaneCommand(_ command: AppCommand, action: (PaneTab) -> Void) {
        guard AppSettings.shared.isCommandEnabled(command), let tab = paneCommandTab else { return }
        action(tab)
    }

    func focusPaneLeft() { performPaneCommand(.focusPaneLeft) { $0.focusLeft() } }
    func focusPaneRight() { performPaneCommand(.focusPaneRight) { $0.focusRight() } }
    func focusPaneUp() { performPaneCommand(.focusPaneUp) { $0.focusUp() } }
    func focusPaneDown() { performPaneCommand(.focusPaneDown) { $0.focusDown() } }
    func focusNextPane() { performPaneCommand(.focusNextPane) { $0.focusNext() } }
    func focusPreviousPane() { performPaneCommand(.focusPreviousPane) { $0.focusPrevious() } }

    static var lastActivePaneTarget: PaneTab? {
        paneCommandTarget
    }

    static var paneCommandTarget: PaneTab? {
        guard let window = NSApp.keyWindow, window.isVisible, window.attachedSheet == nil,
            NSApp.modalWindow == nil, !TerminalCommandRouting.isBlockingCommands(in: window)
        else { return nil }
        if let tab = GlobalTerminalOverlay.shared.focusedWorkspace { return tab }
        return registry.first { $0.window === window }?.selectedProject?.selectedTab
    }

    static func focusLastActivePane() {
        guard AppSettings.shared.isCommandEnabled(.focusLastActivePane) else { return }
        lastActivePaneTarget?.focusLastActivePane()
    }

    static func swapPane(toward direction: PaneDirection) {
        let command: AppCommand
        switch direction {
        case .left: command = .swapPaneLeft
        case .right: command = .swapPaneRight
        case .up: command = .swapPaneUp
        case .down: command = .swapPaneDown
        }
        guard AppSettings.shared.isCommandEnabled(command) else { return }
        paneCommandTarget?.swapPane(toward: direction)
    }

    static func rotatePanes(forward: Bool) {
        guard AppSettings.shared.isCommandEnabled(forward ? .rotatePanesForward : .rotatePanesBackward) else { return }
        paneCommandTarget?.rotatePanes(forward: forward)
    }

    static var canFlashFocusedPane: Bool {
        paneCommandTarget?.hasMultiplePanes == true
    }

    static func flashFocusedPane() {
        guard AppSettings.shared.isCommandEnabled(.flashFocusedPane),
            canFlashFocusedPane,
            let window = NSApp.keyWindow
        else { return }
        PaneFocusRingView.postFlash(in: window)
    }

    static var isBroadcastInputEnabled: Bool {
        paneCommandTarget?.isBroadcastInputEnabled == true
    }

    static var canToggleBroadcastInput: Bool {
        TerminalBroadcastController.shared.canToggle(paneCommandTarget)
    }

    static func toggleBroadcastInput() {
        _ = TerminalBroadcastController.shared.toggle(paneCommandTarget)
    }

    func togglePaneZoom() { performPaneCommand(.togglePaneZoom) { $0.toggleZoom() } }
    func exitPaneZoom() {
        guard let tab = selectedProject?.selectedTab, tab.isZoomed else { return }
        tab.isZoomed = false
    }
    func equalizePanes() { performPaneCommand(.equalizePanes) { $0.equalize() } }
    func resizePaneUp() { performPaneCommand(.resizePaneUp) { $0.resizeUp() } }
    func resizePaneDown() { performPaneCommand(.resizePaneDown) { $0.resizeDown() } }
    func resizePaneLeft() { performPaneCommand(.resizePaneLeft) { $0.resizeLeft() } }
    func resizePaneRight() { performPaneCommand(.resizePaneRight) { $0.resizeRight() } }

    /// Whether the focused pane can be split right now (false for diffs / no
    /// project).
    var canSplit: Bool { paneCommandTab?.canSplit ?? false }

    /// Whether the selected tab holds more than one pane — gates the zoom,
    /// resize and equalize commands.
    var hasSplitPanes: Bool { paneCommandTab?.hasMultiplePanes ?? false }

    /// Whether the selected tab is showing a zoomed pane — drives the header's
    /// exit-zoom indicator.
    var isPaneZoomed: Bool { paneCommandTab?.isZoomed ?? false }

    func selectNextTab() {
        guard AppSettings.shared.isCommandEnabled(.nextTab) else { return }
        selectedProject?.selectNext()
    }

    func selectPreviousTab() {
        guard AppSettings.shared.isCommandEnabled(.previousTab) else { return }
        selectedProject?.selectPrevious()
    }

    private var tabReorderingProject: Project? {
        guard let window, NSApp.keyWindow === window, window.isVisible, window.attachedSheet == nil,
            NSApp.modalWindow == nil, !TerminalCommandRouting.isBlockingCommands(in: window)
        else { return nil }
        return selectedProject
    }

    func canMoveSelectedTab(by offset: Int) -> Bool {
        guard AppSettings.shared.isCommandEnabled(offset < 0 ? .moveTabLeft : .moveTabRight) else { return false }
        return tabReorderingProject?.canMoveSelectedTab(by: offset) ?? false
    }

    func moveSelectedTab(by offset: Int) {
        guard AppSettings.shared.isCommandEnabled(offset < 0 ? .moveTabLeft : .moveTabRight) else { return }
        tabReorderingProject?.moveSelectedTab(by: offset)
    }

    func selectTab(index: Int) {
        guard AppSettings.shared.isCommandEnabled(.switchTab) else { return }
        guard let project = selectedProject else { return }
        let order = project.tabsInStripOrder
        if order.indices.contains(index) { project.selectedTabID = order[index].id }
    }

    // MARK: - Browser

    private var selectedBrowser: BrowserTab? {
        if case .browser(let browser)? = selectedProject?.focusedContent {
            return browser
        }
        return nil
    }

    var hasSelectedBrowser: Bool {
        selectedBrowser != nil
    }

    func focusBrowserAddressBar() {
        guard AppSettings.shared.isCommandEnabled(.focusBrowserAddressBar) else { return }
        selectedBrowser?.requestAddressFocus()
    }

    var canNavigateSelectedBrowser: Bool {
        selectedBrowser != nil && BrowserTab.canSubmitAddress(in: presentationWindow)
    }

    func navigateSelectedBrowser() {
        guard canNavigateSelectedBrowser else { return }
        BrowserTab.submitAddress(in: presentationWindow)
    }

    func goBackInSelectedBrowser() { selectedBrowser?.goBack() }
    func goForwardInSelectedBrowser() { selectedBrowser?.goForward() }
    var canGoBackInSelectedBrowser: Bool { selectedBrowser?.canGoBack == true }
    var canGoForwardInSelectedBrowser: Bool { selectedBrowser?.canGoForward == true }

    func reloadSelectedBrowser() {
        guard AppSettings.shared.isCommandEnabled(.reloadBrowser) else { return }
        selectedBrowser?.reload()
    }

    func stopSelectedBrowser() {
        guard AppSettings.shared.isCommandEnabled(.stopBrowserLoading) else { return }
        selectedBrowser?.stopLoading()
    }

    func openSelectedPageInDefaultBrowser() {
        guard AppSettings.shared.isCommandEnabled(.openInDefaultBrowser) else { return }
        selectedBrowser?.openInDefaultBrowser()
    }

    /// Only allow HTTP/HTTPS loopback URLs without embedded credentials for
    /// local dev server quick previews.
    static func isValidLocalDevServerURL(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
            url.host?.isEmpty == false,
            BrowserRemoteRouting.isLoopback(url),
            url.user == nil, url.password == nil
        else { return false }
        if let port = url.port, !(1 ... 65535).contains(port) { return false }
        return true
    }

    var canPreviewDevServer: Bool {
        AppSettings.shared.isCommandEnabled(.devServerPreview)
            && selectedProject?.isRemote == false
            && !devServerMonitor.ports.isEmpty
            && (AppSettings.shared.isCommandEnabled(.newBrowserPane)
                || AppSettings.shared.isCommandEnabled(.newBrowserTab))
    }

    @discardableResult
    func openDevServerPreview(url: URL, asTab: Bool = false) -> BrowserTab? {
        guard AppSettings.shared.isCommandEnabled(.devServerPreview),
            let project = selectedProject, !project.isRemote,
            Self.isValidLocalDevServerURL(url)
        else { return nil }
        let requiredCommand: AppCommand = asTab ? .newBrowserTab : .newBrowserPane
        guard AppSettings.shared.isCommandEnabled(requiredCommand) else { return nil }
        let urlString = url.absoluteString
        if asTab {
            return project.newBrowserTab(initialURL: urlString, initialFocus: .webContent)
        }
        if let pane = project.newBrowserPane(initialURL: urlString, initialFocus: .webContent) {
            return pane
        }
        // Focused diff panes reject split browser panes; fall back to a tab when allowed.
        guard AppSettings.shared.isCommandEnabled(.newBrowserTab) else { return nil }
        return project.newBrowserTab(initialURL: urlString, initialFocus: .webContent)
    }

    func openSelectedDevServerPreview() {
        guard canPreviewDevServer else { return }
        let ports = devServerMonitor.ports
        if ports.count == 1, let url = ports[0].url {
            let openAsTab = !AppSettings.shared.isCommandEnabled(.newBrowserPane)
            openDevServerPreview(url: url, asTab: openAsTab)
            return
        }
        let menu = DevServerPreviewMenu.makeMenu(for: ports, manager: self)
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }

    var canPickBrowserElementForAgentDraft: Bool {
        guard AppSettings.shared.isCommandEnabled(.browserPickElementForAgentDraft),
            AppSettings.shared.isCommandEnabled(.agentContextDraft),
            let browser = selectedBrowser, !browser.isClosed, !browser.isBlank
        else { return false }
        return browser.webView.elementPicker.canActivate
    }

    var isBrowserElementPickerActive: Bool {
        selectedBrowser?.webView.elementPicker.isActive == true
    }

    func toggleBrowserElementPickerForAgentDraft() {
        guard canPickBrowserElementForAgentDraft else { return }
        selectedBrowser?.toggleElementPickerForAgentDraft()
    }

    var canZoomInSelectedBrowser: Bool {
        AppSettings.shared.isCommandEnabled(.browserZoomIn) && selectedBrowser?.canZoomIn == true
    }

    var canZoomOutSelectedBrowser: Bool {
        AppSettings.shared.isCommandEnabled(.browserZoomOut) && selectedBrowser?.canZoomOut == true
    }

    var canResetZoomInSelectedBrowser: Bool {
        AppSettings.shared.isCommandEnabled(.browserResetZoom) && selectedBrowser?.isZoomed == true
    }

    func zoomInSelectedBrowser() {
        guard AppSettings.shared.isCommandEnabled(.browserZoomIn) else { return }
        selectedBrowser?.zoomIn()
    }

    func zoomOutSelectedBrowser() {
        guard AppSettings.shared.isCommandEnabled(.browserZoomOut) else { return }
        selectedBrowser?.zoomOut()
    }

    func resetZoomInSelectedBrowser() {
        guard AppSettings.shared.isCommandEnabled(.browserResetZoom) else { return }
        selectedBrowser?.resetZoom()
    }

    func toggleSelectedBrowserConsole() {
        guard AppSettings.shared.isCommandEnabled(.browserConsole) else { return }
        selectedBrowser?.toggleConsole()
    }

    func toggleSelectedBrowserViewport() {
        guard AppSettings.shared.isCommandEnabled(.browserViewport) else { return }
        selectedBrowser?.toggleViewportPopover()
    }

    // MARK: - Files

    /// Opens `path` as a pinned file tab in the current project.
    func openFile(_ path: String) {
        guard AppSettings.shared.isCommandEnabled(.openFile) else { return }
        selectedProject?.openFile(path)
    }

    /// Opens `path` using the file tree's replaceable preview tab.
    func previewFile(_ path: String) {
        guard AppSettings.shared.isCommandEnabled(.openFile) else { return }
        selectedProject?.openFile(path, behavior: .preview)
    }

    /// Opens `path` in a fresh pinned tab even when that path is already open.
    func openFileInNewPinnedTab(_ path: String) {
        guard AppSettings.shared.isCommandEnabled(.openFile) else { return }
        selectedProject?.openFile(path, behavior: .newPinned)
    }

    /// Opens `path` in its indexed project. A stale result is a no-op if the
    /// project was closed while the palette remained open.
    func openFile(_ path: String, inProject projectID: UUID) {
        guard AppSettings.shared.isCommandEnabled(.openFile) else { return }
        guard let project = projects.first(where: { $0.id == projectID }) else { return }
        selectedProjectID = project.id
        project.openFile(path)
    }

    /// Opens `path` as a pane beside the focused one in the current tab.
    func openFileToSide(_ path: String) {
        guard AppSettings.shared.isCommandEnabled(.openFileToSide) else { return }
        selectedProject?.openFileToSide(path)
    }

    /// Shows the Files panel with its content-search row active — the
    /// "Search File Contents" command palette command.
    func showFileContentSearch() {
        guard AppSettings.shared.isCommandEnabled(.searchFileContents) else { return }
        panelTab = .files
        isPanelVisible = true
        fileContentSearch.activate()
    }

    @Published private(set) var workspaceSearchRequested = false
    private var workspaceSearchSettingsObservation: AnyCancellable?

    func showWorkspaceSearch() {
        guard AppSettings.shared.isCommandEnabled(.searchWorkspace) else { return }
        if workspaceSearchSettingsObservation == nil {
            workspaceSearchSettingsObservation = AppSettings.shared.$disabledCommands
                .map { $0.contains(.searchWorkspace) }.removeDuplicates()
                .sink { [weak self] disabled in
                    if disabled { self?.workspaceSearchRequested = false }
                }
        }
        if !isLeftSidebarVisible { isLeftSidebarVisible = true }
        workspaceSearchRequested = true
    }

    func consumeWorkspaceSearchRequest() -> Bool {
        guard workspaceSearchRequested else { return false }
        workspaceSearchRequested = false
        return AppSettings.shared.isCommandEnabled(.searchWorkspace)
    }

    var canImportFiles: Bool {
        AppSettings.shared.isCommandEnabled(.importFiles) && selectedProject?.isRemote == false && selectedSession != nil
            && !FileTreeImportController.shared.isImporting
    }

    func syncFileTree() {
        guard let project = selectedProject, let session = project.selectedSession else {
            fileTree.configureRemote(nil)
            fileTree.sync(root: "")
            fileTreeImportDirectory = nil
            return
        }
        let oldRoot = fileTree.rootPath
        if project.isRemote {
            if case .remote(let source) = project.fileSource {
                fileTree.configureRemote(source.endpoint, authentication: source.authentication, credentialID: source.credentialID)
            } else {
                fileTree.configureRemote(nil)
            }
            fileTree.sync(root: project.remoteEndpoint == nil ? "" : project.remoteDirectory ?? "~")
        } else {
            fileTree.configureRemote(nil)
            let root = project.panelRoot(
                followingSessionAt: session.currentDirectoryPath,
                foregroundAt: session.foregroundDirectoryPath
            ).root
            fileTree.sync(root: root)
        }
        if oldRoot != fileTree.rootPath { fileTreeImportDirectory = nil }
    }

    func importFiles(into directory: String? = nil) {
        guard canImportFiles else { return }
        syncFileTree()
        guard !fileTree.rootPath.isEmpty else { return }
        if let saved = fileTreeImportDirectory,
            (try? FileTreeImportService.destination(root: fileTree.rootPath, directory: saved)) == nil
        {
            fileTreeImportDirectory = nil
        }
        let destination = directory ?? fileTreeImportDirectory ?? fileTree.rootPath
        panelTab = .files
        isPanelVisible = true
        FileTreeImportController.shared.chooseFiles(manager: self, directory: destination)
    }

    /// Opens a git diff tab in the current project.
    func openDiff(
        repoRoot: String, path: String, staged: Bool, untracked: Bool, origPath: String?
    ) {
        guard AppSettings.shared.isCommandEnabled(.openDiff) else { return }
        selectedProject?.openDiff(
            repoRoot: repoRoot, path: path, staged: staged,
            untracked: untracked, origPath: origPath
        )
    }

    /// Opens the selected path as changed by one historical commit.
    func openCommitDiff(
        repoRoot: String,
        path: String,
        commitHash: String,
        parentHash: String?,
        status: Character,
        origPath: String?
    ) {
        guard AppSettings.shared.isCommandEnabled(.openCommitDiff) else { return }
        selectedProject?.openCommitDiff(
            repoRoot: repoRoot,
            path: path,
            commitHash: commitHash,
            parentHash: parentHash,
            status: status,
            origPath: origPath
        )
    }

    /// Opens the selected path as captured in a Git stash.
    func openStashDiff(
        repoRoot: String,
        path: String,
        stashOID: String,
        stashReference: String,
        parentOID: String?,
        status: Character,
        untracked: Bool,
        origPath: String?
    ) {
        guard AppSettings.shared.isCommandEnabled(.openStashDiff) else { return }
        selectedProject?.openStashDiff(
            repoRoot: repoRoot,
            path: path,
            stashOID: stashOID,
            stashReference: stashReference,
            parentOID: parentOID,
            status: status,
            untracked: untracked,
            origPath: origPath
        )
    }

    /// Saves the focused pane if it holds a file or an editable diff.
    func saveSelectedFile() {
        guard AppSettings.shared.isCommandEnabled(.saveFile) else { return }
        selectedProject?.focusedContent?.save()
    }

    private var focusedDiff: DiffTab? {
        guard case .diff(let diff)? = selectedProject?.focusedContent else { return nil }
        return diff
    }

    func canPerformDiffHunkCommand(_ command: AppCommand) -> Bool {
        guard AppSettings.shared.isCommandEnabled(command), let diff = focusedDiff else { return false }
        switch command {
        case .gitStageHunk: return diff.canStageSelectedHunk
        case .gitUnstageHunk: return diff.canUnstageSelectedHunk
        case .gitDiscardHunk: return diff.canDiscardSelectedHunk
        default: return false
        }
    }

    func performDiffHunkCommand(_ command: AppCommand) {
        guard canPerformDiffHunkCommand(command), let diff = focusedDiff else { return }
        switch command {
        case .gitStageHunk:
            diff.stageSelectedHunk()
        case .gitUnstageHunk:
            diff.unstageSelectedHunk()
        case .gitDiscardHunk:
            guard let view = diffWorkspaceLayout.viewer(for: diff.id) else { return }
            view.requestDiscardSelectedHunk()
        default:
            break
        }
    }

    /// Returns the window manager and project that own `file`, so detached
    /// controls like the editor Git blame bar can route commit diffs reliably.
    static func owner(of file: FileTab) -> (manager: TerminalManager, project: Project)? {
        for manager in registry {
            for project in manager.projects {
                if project.tabs.contains(where: { tab in
                    tab.allContents.contains {
                        if case .file(let candidate) = $0 { return candidate === file }
                        return false
                    }
                }) {
                    return (manager, project)
                }
            }
        }
        return nil
    }

    var isFocusedFileBlameEnabled: Bool {
        guard case .file(let file)? = selectedProject?.focusedContent else { return false }
        return file.isBlameEnabled
    }

    var canToggleEditorGitBlame: Bool {
        guard let target = EditorCommandTarget(manager: self, command: .editorToggleGitBlame)?.current else { return false }
        return !target.project.isRemote && !target.file.isRemote
            && GitFileBlameLoader.hasGitRepositoryAncestor(for: target.file.path)
    }

    func toggleEditorGitBlame() {
        guard canToggleEditorGitBlame,
            let target = EditorCommandTarget(manager: self, command: .editorToggleGitBlame)?.current
        else { return }
        target.file.isBlameEnabled.toggle()
    }

    var canShowEditorFileGitHistory: Bool {
        guard let target = EditorCommandTarget(manager: self, command: .editorFileGitHistory)?.current else { return false }
        return !target.project.isRemote && !target.file.isRemote
            && GitFileBlameLoader.hasGitRepositoryAncestor(for: target.file.path)
    }

    func showEditorFileGitHistory() {
        guard canShowEditorFileGitHistory,
            let target = EditorCommandTarget(manager: self, command: .editorFileGitHistory)?.current
        else { return }
        let anchor = target.file.editorView ?? target.textView
        let path = target.file.path
        FileGitHistoryPopoverController.present(
            forPath: path,
            relativeTo: anchor,
            preferredEdge: .minY
        ) { [weak self, weak project = target.project] diffTarget in
            guard AppSettings.shared.isCommandEnabled(.openCommitDiff), let self, let project else { return }
            self.selectedProjectID = project.id
            project.openCommitDiff(
                repoRoot: diffTarget.repoRoot,
                path: diffTarget.path,
                commitHash: diffTarget.commitHash,
                parentHash: diffTarget.parentHash,
                status: diffTarget.status,
                origPath: diffTarget.origPath
            )
        }
    }

    func performPanelCommand(_ command: AppCommand) {
        guard canPerformPanelCommand(command) else { return }
        if [.gitStageHunk, .gitUnstageHunk, .gitDiscardHunk].contains(command) {
            performDiffHunkCommand(command)
            return
        }
        if command == .editorFileGitHistory, canShowEditorFileGitHistory {
            showEditorFileGitHistory()
            return
        }
        if panelTab == .info {
            _ = SessionInfoPanelView.performCommand(command, for: self)
        } else if panelTab == .git {
            _ = GitPanelNSView.performCommand(command, for: self)
        } else {
            _ = AppKitFileTreePanel.performCommand(command, for: self)
        }
    }

    func canPerformPanelCommand(_ command: AppCommand) -> Bool {
        guard AppSettings.shared.isCommandEnabled(command) else { return false }
        if [.gitStageHunk, .gitUnstageHunk, .gitDiscardHunk].contains(command) {
            return canPerformDiffHunkCommand(command)
        }
        if command == .editorFileGitHistory, canShowEditorFileGitHistory {
            return true
        }
        if panelTab == .info { return SessionInfoPanelView.canPerformCommand(command, for: self) }
        if panelTab == .git { return GitPanelNSView.canPerformCommand(command, for: self) }
        return AppKitFileTreePanel.canPerformCommand(command, for: self)
    }

    /// Propagates a file-tree rename to every open file tab across all
    /// projects, so tabs for the moved file (or files under a moved
    /// directory) keep pointing at the right place.
    func fileRenamed(from oldPath: String, to newPath: String, source: FileSource = .local) {
        for project in projects where project.fileSource.sharesFilesystem(with: source) {
            project.updateFilePaths(from: oldPath, to: newPath)
        }
    }

    // MARK: - Panels & appearance

    func toggleSidebar() {
        isPanelVisible.toggle()
    }

    func toggleLeftSidebar() {
        isLeftSidebarVisible.toggle()
    }

    func toggleFPSCounter() {
        isFPSCounterVisible.toggle()
    }

    func toggleCommandPalette() {
        guard AppSettings.shared.commandPaletteEnabled else { return }
        let displacedResponder =
            agentPalette.isPresented
            ? agentPalette.dismissForHandoff()
            : nil
        if isCommandPaletteVisible {
            dismissCommandPalette()
        } else {
            commandPaletteWindow = NSApp.keyWindow
            if let displacedResponder {
                commandPalettePreviousResponder = displacedResponder
            } else if let responder = commandPaletteWindow?.firstResponder,
                Self.isStableWorkspaceResponder(responder)
            {
                commandPalettePreviousResponder = responder
            } else {
                commandPalettePreviousResponder = nil
            }
            isCommandPaletteVisible = true
        }
    }

    func dismissCommandPalette() {
        guard isCommandPaletteVisible else { return }
        isCommandPaletteVisible = false
    }

    /// Opens the Quick Launch overlay for this window, or closes it when it's
    /// already up. The overlay is a plain AppKit panel, so unlike the command
    /// palette no responder save-and-restore dance is needed: the main window
    /// keeps its first responder and regains key status when the panel closes.
    func toggleQuickLaunch() {
        QuickLaunchPanelController.shared.toggle(manager: self)
    }

    /// Called by the palette after SwiftUI has actually removed its focused
    /// search field from the window.
    func restoreFocusAfterCommandPalette() {
        // The AppKit agent palette may have taken over while SwiftUI was
        // dismantling this view. Its controller owns the displaced responder
        // in that handoff, so restoring here would steal focus back from its
        // search field.
        guard !agentPalette.isPresented else {
            commandPaletteWindow = nil
            commandPalettePreviousResponder = nil
            return
        }
        let window = commandPaletteWindow
        let responder = commandPalettePreviousResponder
        commandPaletteWindow = nil
        commandPalettePreviousResponder = nil

        // Let the removal transaction finish before restoring the displaced
        // AppKit responder.
        DispatchQueue.main.async { [weak self] in
            guard let window, let responder, self?.isWorkspacePaletteVisible == false else { return }
            // A palette command may already have focused a new terminal or
            // editor. Never let restoration race that newer focus and win.
            if let current = window.firstResponder,
                current !== responder,
                Self.isStableWorkspaceResponder(current)
            {
                return
            }
            guard Self.canRestoreWorkspaceResponder(responder, in: window) else { return }
            window.makeFirstResponder(responder)
        }
    }

    /// Ensures a saved responder is still attached to `window`, visible, and
    /// not parked or faded out before palette dismissal restores focus to it.
    static func canRestoreWorkspaceResponder(_ responder: NSResponder, in window: NSWindow) -> Bool {
        guard isStableWorkspaceResponder(responder) else { return false }
        if let view = responder as? NSView {
            guard view.window === window,
                !view.isHiddenOrHasHiddenAncestor,
                view.alphaValue > 0.01
            else { return false }
            var current: NSView? = view
            while let ancestor = current {
                if ancestor is TerminalParkingContainerView || ancestor.alphaValue <= 0.01 {
                    return false
                }
                current = ancestor.superview
            }
        }
        return true
    }

    /// Terminal and editor responders are public host views. WebKit instead
    /// makes a private descendant of WKWebView first responder, so walk its
    /// AppKit ancestry before deciding whether palette dismissal can restore
    /// the page's keyboard focus.
    static func isStableWorkspaceResponder(_ responder: NSResponder) -> Bool {
        if responder is any TerminalBackendSurface || responder is FocusReportingTextView || responder is TerminalCopyModeTextView {
            return true
        }
        var view = responder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    /// Shows the sidebar on `panel`, or hides it if already showing that panel.
    func togglePanel(_ panel: RightPanel) {
        if isPanelVisible && panelTab == panel {
            isPanelVisible = false
        } else {
            panelTab = panel
            isPanelVisible = true
        }
    }

    /// Applies main-window opacity. With blur, terminal surfaces tint the
    /// material with their theme background; window alpha still controls
    /// the complete workspace, including its text and chrome.
    private func refreshTranslucency() {
        let settings = AppSettings.shared
        window?.alphaValue = CGFloat(settings.effectiveTerminalBackgroundOpacity)
        window?.isOpaque = !settings.isTerminalBackgroundTranslucent
        window?.backgroundColor =
            settings.isTerminalBackgroundTranslucent
            ? .clear
            : .windowBackgroundColor
        for project in projects {
            for session in project.sessions {
                session.applyTheme()
            }
        }
        objectWillChange.send()
    }

    /// Re-themes every session after a light/dark appearance change.
    func refreshAppearance() {
        for project in projects {
            for session in project.sessions {
                session.applyTheme()
            }
        }
    }

    /// Re-themes every open window for app-wide changes that do not mutate an
    /// `AppSettings` publisher, such as a transient CLI theme preview.
    static func refreshAllAppearances() {
        for manager in registry {
            manager.refreshAppearance()
        }
    }

    /// After the first window appears, reopen one window per unclaimed
    /// saved snapshot; each new window's manager claims the next one.
    /// Deferred a runloop tick so windows the system itself restores can
    /// claim theirs first.
    static func openRestoredWindows(_ open: @escaping () -> Void) {
        registerWindowOpener(open)
        guard !didReopenWindows else { return }
        didReopenWindows = true
        DispatchQueue.main.async {
            for _ in 0 ..< pendingRestores.count {
                open()
            }
        }
    }

    var hasUnsavedChanges: Bool { projects.contains(where: \.hasUnsavedChanges) }

    private func confirmUnsavedChanges(using confirmation: UnsavedChangesConfirmation) async -> Bool {
        while let project = projects.first(where: { $0.needsUnsavedConfirmation(confirmation) }) {
            guard await project.confirmUnsavedChanges(using: confirmation, in: window) else { return false }
        }
        return true
    }

    /// AppKit retries the close only after every project's edits are approved.
    /// The presence delegate handles a retained last window before reaching here.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if windowCloseIsApproved || Self.isQuitting { return true }
        guard !isConfirmingWindowClose, !Self.isConfirmingApplicationQuit,
            !UnsavedChangesConfirmation.isPending
        else { return false }
        guard hasUnsavedChanges else { return true }
        guard let confirmation = UnsavedChangesConfirmation() else { return false }
        isConfirmingWindowClose = true
        Task { @MainActor in
            defer { isConfirmingWindowClose = false }
            guard await confirmUnsavedChanges(using: confirmation),
                Self.registry.contains(where: { $0 === self }), !Self.isQuitting
            else { return }
            confirmation.commitDiscards()
            windowCloseIsApproved = true
            defer { windowCloseIsApproved = false }
            sender.performClose(nil)
        }
        return false
    }

    /// Called when this manager's window closes: drop it from the
    /// persisted set — except for the last window, whose snapshot is kept
    /// saved and queued so reopening (or relaunching) restores it — and
    /// kill its shells.
    func windowClosed() {
        guard !Self.isQuitting else { return }
        AgentConversationHistoryController.shared.close(ifOwnedBy: self)
        WorkspaceLogSearchController.shared.close(ifOwnedBy: self)
        WorkspaceTemplateController.shared.close(ifOwnedBy: self)
        TerminalCommandHistoryController.shared.close(ifOwnedBy: self, restoreFocus: false)
        agentPalette.dismiss(restoreFocus: false)
        fileContentSearch.deactivate()
        if let agentPaletteKeyMonitor {
            NSEvent.removeMonitor(agentPaletteKeyMonitor)
            self.agentPaletteKeyMonitor = nil
        }
        Self.registry.removeAll { $0 === self }
        ZshellAutomationEventHub.shared.topologyChanged()
        if Self.registry.isEmpty {
            // These shells are about to be destroyed, so this is their final
            // capture even though the macOS app may remain open with no window.
            let window = makeWindowSnapshot(captureTerminalHistory: true)
            // Last window: keep its snapshot and scrollback saved and queued so
            // reopening (or relaunching) restores them.
            SessionStore.save([window.snapshot])
            TerminalHistoryStore.save(window.histories)
            Self.pendingRestores = [window.snapshot]
            Self.pendingHistories = window.histories
        } else {
            Self.saveAll(captureTerminalHistory: false)
        }
        for project in projects {
            project.terminateAll()
        }
    }

    // MARK: - Persistence

    private func persistSidebarGrouping() {
        projectCycle = nil
        Self.saveAll(captureTerminalHistory: false)
    }

    private static func saveAll(captureTerminalHistory: Bool) {
        guard !registry.isEmpty else { return }
        var snapshots: [SessionSnapshot] = []
        var histories: [String: String] = [:]
        for manager in registry {
            let window = manager.makeWindowSnapshot(
                captureTerminalHistory: captureTerminalHistory
            )
            snapshots.append(window.snapshot)
            histories.merge(window.histories) { _, new in new }
        }
        SessionStore.save(snapshots)
        TerminalHistoryStore.save(histories)
    }

    static func requestApplicationQuit(endAll: Bool = false) {
        guard !isQuitting, !isConfirmingApplicationQuit else { return }
        quitEndsAllSessions = endAll
        NSApp.terminate(nil)
    }

    static func confirmApplicationQuit() async -> Bool {
        guard !isConfirmingApplicationQuit, let confirmation = UnsavedChangesConfirmation() else {
            quitEndsAllSessions = false
            return false
        }
        isConfirmingApplicationQuit = true
        defer { isConfirmingApplicationQuit = false }
        while let manager = registry.first(where: { manager in
            manager.projects.contains { $0.needsUnsavedConfirmation(confirmation) }
        }) {
            guard await manager.confirmUnsavedChanges(using: confirmation) else {
                quitEndsAllSessions = false
                return false
            }
        }
        confirmation.commitDiscards()
        return true
    }

    static func prepareForApplicationQuit(endAll: Bool = false) {
        guard !isQuitting else { return }
        isQuitting = true
        quittingSessions =
            registry.flatMap { $0.projects.flatMap(\.sessions) }
            + GlobalTerminalOverlay.shared.allSessions
        saveAll(captureTerminalHistory: true)
        let endAll = endAll || quitEndsAllSessions
        quitEndsAllSessions = false
        let preserve = AppSettings.shared.preserveTerminalSessions && !endAll
        GlobalTerminalOverlay.shared.prepareForApplicationQuit(preserve: preserve, endAll: endAll)
        for manager in registry {
            for project in manager.projects {
                for session in project.sessions { session.prepareForApplicationQuit(preserve: preserve) }
            }
        }
        if !preserve {
            _ = try? PTYMuxCommandLine.exchange(method: "terminateAll", timeout: 0.5)
        }
        AgentConversationHistoryStore.shared.flush()
        TerminalCommandHistoryStore.shared.flush()
        EditorDraftStore.shared.flush()
    }

    static func waitForApplicationQuitTeardown() async {
        let sessions =
            quittingSessions + registry.flatMap { $0.projects.flatMap(\.sessions) }
            + GlobalTerminalOverlay.shared.allSessions
        quittingSessions.removeAll()
        for session in sessions { await session.waitForTeardown() }
    }

    /// Builds this window's layout snapshot and, alongside it, the scrollback
    /// to persist for its sessions. Each captured session keeps a stable
    /// `historyKey` stored on both sides so restore can pair them; sessions
    /// with no history (feature off, empty, or unserializable) get no key.
    private func makeWindowSnapshot(
        captureTerminalHistory: Bool
    ) -> (snapshot: SessionSnapshot, histories: [String: String]) {
        typealias ProjectSnapshot = SessionSnapshot.ProjectSnapshot
        var histories: [String: String] = [:]
        let snapshot = SessionSnapshot(
            projects: projects.map { project in
                let projectSessions = project.sessions
                let tabs = project.tabs.map { tab -> ProjectSnapshot.TabSnapshot in
                    let layout = Self.layoutSnapshot(
                        tab.layout,
                        captureTerminalHistory: captureTerminalHistory,
                        histories: &histories
                    )
                    let focusedPaneIndex =
                        tab.allPanes.firstIndex {
                            $0.id == tab.focusedPaneID
                        } ?? 0
                    return ProjectSnapshot.TabSnapshot(
                        layout: layout,
                        focusedPaneIndex: focusedPaneIndex,
                        customName: tab.customName,
                        isPinned: tab.isPinned,
                        selectionCount: tab.selectionCount,
                        markerColorHex: tab.markerColor?.hex,
                        tabGroupID: tab.tabGroupID,
                        launchSettingsOverride: tab.launchSettingsOverride,
                        contextSessionIndex: tab.contextSession.flatMap { context in
                            projectSessions.firstIndex { $0.id == context.id }
                        }
                    )
                }
                return ProjectSnapshot(
                    customName: project.customName,
                    isPinned: project.isPinned,
                    selectionCount: project.selectionCount,
                    notificationsMuted: project.notificationsMuted,
                    markerColorHex: project.markerColor?.hex,
                    customDirectory: project.customDirectory,
                    lastSessionDirectory: project.lastSessionDirectory,
                    groupID: project.groupID,
                    conversationHistoryProjectID: project.conversationHistoryProjectID,
                    tabGroups: project.tabGroups,
                    launchSettings: project.launchSettings,
                    location: project.location,
                    tabs: tabs,
                    selectedTabIndex: project.tabs.firstIndex { $0.id == project.selectedTabID }
                )
            },
            selectedProjectIndex: projects.firstIndex { $0.id == selectedProjectID },
            sidebarOrder: sidebarTopLevelItems.compactMap { item in
                switch item {
                case .project(let id):
                    return projects.firstIndex(where: { $0.id == id })
                        .map(SessionSnapshot.SidebarItemSnapshot.project)
                case .group(let id):
                    return .group(id)
                }
            },
            isLeftSidebarVisible: isLeftSidebarVisible,
            isRightPanelVisible: isPanelVisible,
            rightPanelTab: panelTab
        )
        return (snapshot, histories)
    }

    private static func layoutSnapshot(
        _ layout: PaneNode,
        captureTerminalHistory: Bool,
        histories: inout [String: String]
    ) -> SessionSnapshot.ProjectSnapshot.LayoutSnapshot {
        typealias ProjectSnapshot = SessionSnapshot.ProjectSnapshot
        switch layout {
        case .pane(let pane):
            var historyKey: String?
            var agentResume: AgentConversationIdentity?
            var terminalID: UUID?
            var remoteSessionID: UUID?
            var worktree: SessionWorktree?
            if case .session(let session) = pane.content {
                agentResume = session.conversationIdentityForPersistence
                terminalID = session.id
                remoteSessionID = session.remoteConnection?.sessionID
                worktree = session.worktree
            }
            if case .session(let session) = pane.content,
                let history = session.serializedHistory(
                    captureLive: captureTerminalHistory
                ), !history.isEmpty
            {
                let key = session.id.uuidString
                histories[key] = history
                historyKey = key
            }
            return .pane(
                ProjectSnapshot.PaneSnapshot(
                    content: contentSnapshot(pane.content),
                    weight: 1,
                    historyKey: historyKey,
                    agentResume: agentResume,
                    terminalID: terminalID,
                    remoteSessionID: remoteSessionID,
                    worktree: worktree,
                    draftID: pane.content.draftID
                ))
        case .split(let split):
            return .split(
                axis: split.axis,
                fraction: Double(split.fraction),
                first: layoutSnapshot(
                    split.first,
                    captureTerminalHistory: captureTerminalHistory,
                    histories: &histories
                ),
                second: layoutSnapshot(
                    split.second,
                    captureTerminalHistory: captureTerminalHistory,
                    histories: &histories
                )
            )
        }
    }

    static func contentSnapshot(
        _ content: PaneContent
    ) -> SessionSnapshot.ProjectSnapshot.PaneContentSnapshot {
        switch content {
        case .session(let session):
            return .session(workingDirectory: session.currentDirectoryPath)
        case .file(let file):
            return .file(path: file.path, editorState: file.editorState)
        case .browser(let browser):
            return .browser(url: browser.snapshotURL)
        case .diff(let diff):
            if let commitHash = diff.commitHash {
                return .commitDiff(
                    repoRoot: diff.repoRoot,
                    path: diff.path,
                    commitHash: commitHash,
                    parentHash: diff.commitParentHash,
                    status: diff.commitStatus.map(String.init) ?? "M",
                    origPath: diff.origPath,
                    untracked: diff.untracked,
                    stashReference: diff.stashReference
                )
            }
            return .diff(
                repoRoot: diff.repoRoot, path: diff.path, staged: diff.staged,
                untracked: diff.untracked, origPath: diff.origPath
            )
        }
    }

    /// Rebuilds projects and tabs from a saved window snapshot. Returns
    /// false when the snapshot holds nothing restorable. Sidebar state is
    /// applied even then — the window claimed this snapshot's layout.
    private func restore(from snapshot: SessionSnapshot) -> Bool {
        // A restored selection must not undo the saved collapsed sidebar state.
        isRestoringProjects = true
        defer { isRestoringProjects = false }
        if let visible = snapshot.isLeftSidebarVisible { isLeftSidebarVisible = visible }
        if let visible = snapshot.isRightPanelVisible { isPanelVisible = visible }
        if let tab = snapshot.rightPanelTab { panelTab = tab }
        for saved in snapshot.projects {
            let project = makeProject(
                location: saved.location ?? .local,
                isPinned: saved.isPinned,
                createInitialSession: false
            )
            project.customName = Project.normalizedCustomName(saved.customName)
            project.selectionCount = saved.selectionCount
            project.conversationHistoryProjectID = saved.conversationHistoryProjectID ?? UUID()
            project.notificationsMuted = saved.notificationsMuted
            project.markerColor = saved.markerColorHex.flatMap(ProjectTabMarkerColor.init(hex:))
            project.customDirectory = saved.customDirectory
            project.lastSessionDirectory = saved.lastSessionDirectory
            // A group may have been deleted while this window was closed or
            // by another live window. Treat an orphaned id as ungrouped so the
            // restored project never disappears from the sidebar.
            project.groupID =
                ProjectGroupStore.shared.group(id: saved.groupID) == nil
                ? nil
                : saved.groupID
            project.launchSettings = saved.launchSettings
            project.beginRestoringTabGroups(saved.tabGroups)
            var restoredContexts: [(tab: PaneTab, sessionIndex: Int)] = []
            for savedTab in saved.tabs {
                guard
                    let tab = project.restoreTab(
                        from: savedTab, histories: Self.pendingHistories
                    )
                else { continue }
                if let sessionIndex = savedTab.contextSessionIndex {
                    restoredContexts.append((tab, sessionIndex))
                }
            }
            let restoredSessions = project.sessions
            for context in restoredContexts
            where restoredSessions.indices.contains(context.sessionIndex) {
                context.tab.contextSession = restoredSessions[context.sessionIndex]
            }
            if let index = saved.selectedTabIndex, project.tabs.indices.contains(index) {
                project.selectedTabID = project.tabs[index].id
            }
            project.finishRestoringTabGroups()
            project.resetRecency()
            projects.append(project)
        }
        preferredSidebarOrder =
            snapshot.sidebarOrder?.compactMap { item in
                switch item {
                case .project(let index):
                    return projects.indices.contains(index) ? .project(projects[index].id) : nil
                case .group(let id):
                    return .group(id)
                }
            } ?? []
        guard !projects.isEmpty else { return false }
        if let index = snapshot.selectedProjectIndex, projects.indices.contains(index) {
            selectedProjectID = projects[index].id
        } else {
            selectedProjectID = projects.first?.id
        }
        return true
    }
}

extension PaletteCommand {
    @MainActor
    static func gitStashCommands(for manager: TerminalManager) -> [PaletteCommand] {
        let candidates: [(AppCommand, String)] = [
            (.gitStash, "tray.and.arrow.down"),
            (.gitStashApply, "tray.and.arrow.up"),
            (.gitStashPop, "arrow.uturn.up"),
            (.gitStashDrop, "trash"),
        ]
        return candidates.compactMap { command, symbol in
            guard manager.canPerformPanelCommand(command) else { return nil }
            return PaletteCommand(
                id: command.rawValue,
                verbatimTitle: command.title,
                systemImage: symbol
            ) {
                manager.performPanelCommand(command)
            }
        }
    }

    @MainActor
    static func gitCommitCommands(for manager: TerminalManager) -> [PaletteCommand] {
        let candidates: [(AppCommand, String)] = [
            (.gitCreateBranchFromCommit, "arrow.triangle.branch"),
            (.gitCherryPickCommit, "arrow.triangle.merge"),
            (.gitRevertCommit, "arrow.uturn.backward"),
        ]
        return candidates.compactMap { command, symbol in
            guard manager.canPerformPanelCommand(command) else { return nil }
            return PaletteCommand(
                id: command.rawValue,
                verbatimTitle: command.title,
                systemImage: symbol
            ) {
                manager.performPanelCommand(command)
            }
        }
    }

    @MainActor
    static func gitHunkCommands(for manager: TerminalManager) -> [PaletteCommand] {
        let candidates: [(AppCommand, String)] = [
            (.gitStageHunk, "plus.circle"),
            (.gitUnstageHunk, "minus.circle"),
            (.gitDiscardHunk, "arrow.uturn.backward"),
        ]
        return candidates.compactMap { command, symbol in
            guard manager.canPerformPanelCommand(command) else { return nil }
            return PaletteCommand(
                id: command.rawValue,
                verbatimTitle: command.title,
                systemImage: symbol
            ) {
                manager.performPanelCommand(command)
            }
        }
    }

    @MainActor
    static func gitPullRequestCommands(for manager: TerminalManager) -> [PaletteCommand] {
        guard manager.canPerformPanelCommand(.gitCreatePullRequest) else { return [] }
        return [
            PaletteCommand(
                id: AppCommand.gitCreatePullRequest.rawValue,
                verbatimTitle: AppCommand.gitCreatePullRequest.title,
                systemImage: "arrow.triangle.pull"
            ) {
                manager.performPanelCommand(.gitCreatePullRequest)
            }
        ]
    }

    @MainActor
    static func editorGitBlameCommands(for manager: TerminalManager) -> [PaletteCommand] {
        var commands: [PaletteCommand] = []
        if manager.canToggleEditorGitBlame {
            commands.append(
                PaletteCommand(
                    id: AppCommand.editorToggleGitBlame.rawValue,
                    verbatimTitle: AppCommand.editorToggleGitBlame.title,
                    systemImage: "person.text.rectangle"
                ) {
                    manager.toggleEditorGitBlame()
                }
            )
        }
        if manager.canPerformPanelCommand(.editorFileGitHistory) {
            commands.append(
                PaletteCommand(
                    id: AppCommand.editorFileGitHistory.rawValue,
                    verbatimTitle: AppCommand.editorFileGitHistory.title,
                    systemImage: "clock.arrow.circlepath"
                ) {
                    manager.performPanelCommand(.editorFileGitHistory)
                }
            )
        }
        return commands
    }
}
