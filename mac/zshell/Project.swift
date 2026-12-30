//
//  Project.swift
//  zshell
//

import AppKit
import Combine
import Foundation
import WebKit

/// A project groups tabs and appears as one row in the left sidebar. Each tab
/// is a recursive split layout of terminal, file, browser, and diff panes; see
/// `PaneTab`. It always starts with one session; closing the last tab leaves
/// the project open but empty — only the explicit "Close Project" action (see
/// `TerminalManager.close(_:)`) removes it from the manager.
@MainActor
final class Project: nonisolated ObservableObject, nonisolated Identifiable {
    nonisolated let id = UUID()
    var selectionCount = 0
    var conversationHistoryProjectID = UUID()
    let agentContextDraft = AgentContextDraft()

    @Published private(set) var location: ProjectLocation

    /// User-assigned name; when nil the project title follows the
    /// selected session's terminal title.
    @Published var customName: String?
    @Published var isPinned: Bool
    @Published var markerColor: ProjectTabMarkerColor?
    @Published var notificationsMuted = false
    /// User-pinned project directory ("Set Project Directory…" on the
    /// project row). While it exists, the file tree and git panels anchor
    /// here. Nil means automatic, following the terminal's foreground
    /// repository and working directory (see `panelRoot(followingSessionAt:)`).
    @Published var customDirectory: String?
    /// Used when the project no longer owns a local terminal.
    var lastSessionDirectory: String?
    /// The sidebar group this project sits under, nil when ungrouped. The
    /// group's kind decides where new terminals of the project start: a
    /// folder group starts them in its folder (the group's directory sits
    /// behind an explicit project directory in the chain below).
    @Published var groupID: UUID?
    /// Launch configuration inherited by terminals created after it changes.
    /// Existing PTYs intentionally keep the environment they started with.
    @Published var launchSettings = TerminalLaunchSettings()
    @Published var tabs: [PaneTab] = [] {
        didSet {
            cachedUsageOrder = nil
            tabSelectionCycle = nil
            ZshellAutomationEventHub.shared.topologyChanged()
        }
    }
    @Published private(set) var tabGroups: [SessionTabGroup] = [] {
        didSet {
            cachedUsageOrder = nil
            tabSelectionCycle = nil
        }
    }
    private var cachedUsageOrder: [PaneTab]?
    private var tabSelectionCycle: WorkspaceSelectionCycle?
    private var isRestoringTabs = false
    @Published private(set) var activeTabID: UUID?
    var selectedTabID: UUID? {
        get { activeTabID }
        set { selectTab(newValue, countingUsage: true) }
    }

    func selectTab(_ tabID: UUID?, countingUsage: Bool) {
        tabSelectionCycle = nil
        let previous = activeTabID
        activeTabID = tabID
        ZshellAutomationEventHub.shared.topologyChanged()
        if !isRestoringTabs { revealSelectedTabGroup() }
        guard let tabID, tabID != previous else { return }
        if countingUsage, !isRestoringTabs, previous != nil, manager?.selectedProjectID == id,
            let tab = selectedTab, tab.selectionCount < .max
        {
            tab.selectionCount += 1
            cachedUsageOrder = nil
        }
        recentTabIDs.removeAll { $0 == tabID }
        recentTabIDs.insert(tabID, at: 0)
    }

    /// Tab IDs newest-used first. Kept here rather than in the switcher
    /// because every way of reaching a tab — strip click, Ctrl-number,
    /// opening a file — counts as a use.
    private var recentTabIDs: [UUID] = []

    private let fallbackName: String
    private weak var manager: TerminalManager?
    /// Sessions publish their own changes (title, directory); re-publish them
    /// so the project name and views observing the project stay current.
    private var sessionObservations: [UUID: AnyCancellable] = [:]
    /// Tabs publish layout changes (splits, focus, resize); re-publish them so
    /// the strip re-renders and autosave fires.
    private var tabObservations: [UUID: AnyCancellable] = [:]
    /// Browser navigation changes the tab's automatic title and persisted URL.
    /// Re-publish it through the project just like a terminal's live title and
    /// working directory.
    private var browserObservations: [UUID: AnyCancellable] = [:]
    private var browserConnectionObservations: [UUID: AnyCancellable] = [:]
    private var browserRouting: BrowserRemoteRouting?

    /// Set by the owning `TerminalManager`. Invoked when a user action closes
    /// a terminal session — ⌘W, a tab close, Close Others / to the Right /
    /// All — so the manager can offer "Reopen Closed Session". Paths that
    /// tear down a whole project or the app (`TerminalManager.close(_:)`,
    /// window close, quit) terminate sessions without this: there is no
    /// single closed session there for the command to undo.
    var onSessionClosed: ((ClosedSessionRecord) -> Void)?

    /// Pass `createInitialSession: false` when restoring a saved project;
    /// the caller then rebuilds the tabs itself.
    init(
        fallbackName: String,
        manager: TerminalManager,
        location: ProjectLocation = .local,
        isPinned: Bool = false,
        createInitialSession: Bool = true
    ) {
        self.fallbackName = fallbackName
        self.manager = manager
        self.location = location
        self.isPinned = isPinned
        if case .ssh = location {
            remoteConnectionState = .checking
        }
        if createInitialSession {
            newSession()
        }
    }

    var isRemote: Bool { location.isRemote }

    var sharedHost: RemoteHost? {
        if case .shared(let host, _) = location { return host }
        return nil
    }

    /// The directory the project's sidebar group hands to new terminals
    /// (home for a plain group, its folder for a folder group); nil when the
    /// project is ungrouped or belongs to a group that no longer exists.
    private var groupSessionDirectory: String? {
        manager?.projectGroup(id: groupID)?.sessionDirectory
    }

    /// Files and Git keep using SSH, including on a Tailscale host. Its SSH
    /// user and port come from the existing OpenSSH configuration.
    var remoteEndpoint: SSHEndpoint? {
        if case .ssh(let endpoint, _, _, _) = location { return endpoint }
        if let host = sharedHost, let endpoint = try? host.endpoint() {
            switch endpoint {
            case .ssh(let endpoint): return endpoint
            case .tailscale(let hostname, _): return try? SSHEndpoint(host: hostname)
            }
        }
        return nil
    }

    var fileSource: FileSource {
        if case let .ssh(endpoint, directory, authentication, credentialID) = location {
            return .remote(
                RemoteFileSource(
                    endpoint: endpoint, root: directory ?? "~",
                    authentication: authentication, credentialID: credentialID))
        }
        if isRemote {
            guard let endpoint = remoteEndpoint else { return .unavailableRemote }
            return .remote(RemoteFileSource(endpoint: endpoint, root: remoteDirectory ?? "~"))
        }
        return .local
    }

    /// The directory sessions start in on the remote host, nil when unset.
    var remoteDirectory: String? {
        if case .ssh(_, let directory, _, _) = location { return directory }
        if case .shared(_, let directory) = location { return directory }
        return nil
    }

    /// Result of the creation-time connectivity probe. Meaningful only for
    /// SSH projects; local projects default to `.connected`.
    @Published private(set) var remoteConnectionState: RemoteConnectionState = .connected

    /// Records the connectivity probe result (see `TerminalManager`).
    func finishRemoteConnectionProbe(_ state: RemoteConnectionState) {
        remoteConnectionState = state
    }

    var browserDataStore: WKWebsiteDataStore { routingForBrowser()?.dataStore ?? .default() }

    private func routingForBrowser() -> BrowserRemoteRouting? {
        guard isRemote else { return nil }
        if browserRouting == nil {
            browserRouting = BrowserRemoteRouting(location: location, storageID: conversationHistoryProjectID)
        }
        return browserRouting
    }

    private func updateBrowserConnection() {
        guard sharedHost != nil else { return }
        let statuses = sessions.compactMap(\.remoteStatus)
        let available = statuses.isEmpty || statuses.contains { $0.state == .connected }
        browserRouting?.setAvailable(available, projectID: id)
        for browser in tabs.flatMap(\.browsers) {
            browser.remoteRouting?.setAvailable(available, projectID: id)
        }
    }

    var name: String {
        if let customName = Self.normalizedCustomName(customName) {
            return customName
        }
        guard let title = selectedSession?.title,
            !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            return fallbackName
        }
        return title
    }

    /// Manual project names are user-authored labels, not terminal protocol
    /// payloads. Normalize only surrounding whitespace.
    static func normalizedCustomName(_ name: String?) -> String? {
        guard let name else { return nil }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Every terminal session across every pane in every tab.
    var sessions: [TerminalSession] {
        tabs.flatMap(\.sessions)
    }

    var selectedTab: PaneTab? {
        tabs.first { $0.id == selectedTabID }
    }

    /// Tabs by recency of use, selected first. Tabs not yet selected this
    /// session trail in strip order, so the sequence covers every tab even
    /// before any switching has happened.
    var tabsByRecency: [PaneTab] {
        var seen = Set<UUID>()
        var ordered: [PaneTab] = []
        func add(_ tab: PaneTab) {
            guard seen.insert(tab.id).inserted else { return }
            ordered.append(tab)
        }
        if let selectedTab { add(selectedTab) }
        for id in recentTabIDs {
            guard let tab = tabs.first(where: { $0.id == id }) else { continue }
            add(tab)
        }
        tabsInStripOrder.forEach(add)
        return ordered
    }

    /// Drops recorded recency, leaving strip order behind the selected tab.
    /// Restoring a window selects each tab as it is rebuilt; without this the
    /// order would just mirror the rebuild.
    func resetRecency() {
        recentTabIDs = selectedTabID.map { [$0] } ?? []
    }

    /// Content of the focused pane in the selected tab.
    var focusedContent: PaneContent? {
        selectedTab?.focusedContent
    }

    var hasFiles: Bool {
        tabs.contains { $0.allContents.contains { $0.isFile } }
    }

    var hasDiffs: Bool {
        tabs.contains { $0.allContents.contains { $0.isDiff } }
    }

    /// Every diff shown anywhere, paired with the id of its containing tab so
    /// the content view can tell which one is currently on screen.
    var diffPlacements: [(diff: DiffTab, tabID: UUID)] {
        tabs.flatMap { tab in tab.diffs.map { (diff: $0, tabID: tab.id) } }
    }

    /// The focused terminal session; while a file, browser, or diff pane is
    /// focused it has no directory of its own, so panels that need a working
    /// directory (file tree, git, info) track a terminal that does: one sharing
    /// the tab (a split), else the session the content was opened from (the
    /// tab's `contextSession`), else the project's first session.
    var selectedSession: TerminalSession? {
        if case .session(let session)? = focusedContent {
            return session
        }
        if let session = selectedTab?.sessions.first { return session }
        // An editor can outlive its context terminal or still reference one moved to another project.
        if let session = selectedTab?.contextSession, sessionObservations[session.id] != nil { return session }
        return sessions.first
    }

    /// Whether the selected tab's focused pane can be split (false for diffs).
    var canSplit: Bool {
        selectedTab?.canSplit ?? false
    }

    // MARK: - Project directory

    /// Which rule produced the panel root, so labels can describe it
    /// truthfully instead of just saying "automatic".
    enum PanelRootSource: Equatable {
        /// The directory pinned on the project row.
        case pinned
        /// The repository the shell itself sits in.
        case shell
        /// The repository the terminal's foreground job sits in — a coding
        /// agent that moved to another checkout of the same project. Whether
        /// that checkout is a linked worktree is resolved here, once per
        /// refresh, so views can label it without touching the disk.
        case foreground(isWorktree: Bool)
    }

    /// Root for the file tree and git panels: the pinned directory when the
    /// user set one (and it still exists on disk), else the repository the
    /// terminal's foreground job moved to (an agent's worktree), else the
    /// closest git repository containing `cwd`, else `cwd` itself — the
    /// follow-the-terminal behavior used before projects had a directory.
    /// Everything but the pin is re-derived on every call, so the panels
    /// track the session in and out of repositories without sticking.
    func panelRoot(
        followingSessionAt cwd: String, foregroundAt foregroundCwd: String? = nil
    ) -> (root: String, source: PanelRootSource) {
        if let pinned = customDirectory, FileManager.default.fileExists(atPath: pinned) {
            return (pinned, .pinned)
        }
        let shellRoot = Self.closestGitRepository(containing: cwd) ?? cwd
        // Only a *different repository* re-roots the panels. A foreground job
        // running in a subdirectory of the shell's own checkout resolves to
        // the same root and is ignored, which keeps the file tree from
        // collapsing its expanded rows every time a command runs.
        if let foregroundCwd,
            let foregroundRoot = Self.closestGitRepository(containing: foregroundCwd),
            foregroundRoot != shellRoot
        {
            return (foregroundRoot, .foreground(isWorktree: Self.isLinkedWorktree(foregroundRoot)))
        }
        return (shellRoot, .shell)
    }

    /// Whether `root` is a linked worktree rather than a normal checkout: its
    /// `.git` is a file pointing into the main repository's `worktrees`
    /// directory (a submodule's points into `modules` instead).
    private static func isLinkedWorktree(_ root: String) -> Bool {
        let gitPath = (root as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: gitPath, isDirectory: &isDirectory),
            !isDirectory.boolValue,
            let contents = try? String(contentsOfFile: gitPath, encoding: .utf8)
        else { return false }
        return contents.contains("/worktrees/")
    }

    /// The directory of the nearest enclosing git repository: walks up from
    /// `path` looking for a `.git` entry — a directory in normal checkouts,
    /// a file in worktrees and submodules.
    private static func closestGitRepository(containing path: String) -> String? {
        var dir = (path as NSString).standardizingPath
        guard dir.hasPrefix("/") else { return nil }
        let fm = FileManager.default
        while true {
            if fm.fileExists(atPath: (dir as NSString).appendingPathComponent(".git")) {
                return dir
            }
            let parent = (dir as NSString).deletingLastPathComponent
            if parent == dir { return nil }
            dir = parent
        }
    }

    // MARK: - Sessions

    /// Explicit, pinned, and group directories take precedence over the global
    /// policy. Remote projects keep using their remote connection directory.
    @discardableResult
    func newSession(
        directory: String? = nil,
        directoryContext: TerminalSessionDirectory.Context? = nil,
        commandArguments: [String]? = nil,
        environmentPath: String? = nil,
        tabTitle: String? = nil,
        worktree: SessionWorktree? = nil,
        worktreeSetup: SessionWorktreeSetup.Launch? = nil,
        launchSettings: TerminalLaunchSettings? = nil,
        remoteSessionID: UUID? = nil,
        usesConfiguredStartupCommand: Bool = true,
        usesConfiguredInitializationCommand: Bool = true,
        focus: Bool = true
    ) -> TerminalSession? {
        let localDirectory = isRemote ? nil : sessionDirectory(directory, context: directoryContext)
        if let localDirectory, TerminalManager.isRemovingWorktree(containing: localDirectory) {
            NSSound.beep()
            return nil
        }
        let session = makeSession(
            directory: directory,
            resolvedLocalDirectory: localDirectory,
            commandArguments: commandArguments,
            environmentPath: environmentPath,
            launchSettings: launchSettings ?? self.launchSettings,
            remoteSessionID: remoteSessionID,
            worktree: worktree,
            worktreeSetup: worktreeSetup,
            usesConfiguredStartupCommand: usesConfiguredStartupCommand,
            usesConfiguredInitializationCommand: usesConfiguredInitializationCommand
        )
        let tab = makeTab(content: .session(session))
        // Only a reopened session carries a title — the user-assigned name
        // of the tab it was closed in; a plain new session has none.
        tab.customName = Project.normalizedCustomName(tabTitle)
        insertNextToSelected(tab)
        if focus { selectedTabID = tab.id }
        return session
    }

    @discardableResult
    func resumeConversation(
        _ record: AgentConversationHistoryRecord, focus: Bool, restoredTerminalID: UUID? = nil
    ) -> TerminalSession {
        let previousSelection = selectedTabID
        let session = makeSession(
            directory: record.identity.workingDirectory,
            agentResume: record.identity,
            isRestoredSession: true,
            restoredSessionID: restoredTerminalID,
            explicitlyResumeConversation: true
        )
        session.agentConversationHistoryID = record.id
        session.agentConversationResumeDeadline =
            session.reconnectedToPersistentPTY
            ? nil : Date().addingTimeInterval(30)
        let tab = makeTab(content: .session(session))
        tab.customName = Self.normalizedCustomName(record.title)
        insertNextToSelected(tab)
        selectedTabID = focus ? tab.id : previousSelection
        AgentConversationHistoryStore.shared.note(
            record.identity, projectID: conversationHistoryProjectID, projectName: name,
            title: record.title, terminalID: session.id
        )
        return session
    }

    @discardableResult
    func forkConversation(_ record: AgentConversationHistoryRecord, focus: Bool) -> TerminalSession {
        let previousSelection = selectedTabID
        let session = makeSession(directory: record.identity.workingDirectory, agentFork: record.identity)
        let tab = makeTab(content: .session(session))
        tab.customName = Self.normalizedCustomName(record.title)
        insertNextToSelected(tab)
        selectedTabID = focus ? tab.id : previousSelection
        return session
    }

    /// Builds a session wired for exit + change observation, without placing
    /// it in a tab — shared by new tabs and splits. `restoredHistory` seeds the
    /// scrollback when reopening a saved session.
    private func makeSession(
        directory: String? = nil,
        resolvedLocalDirectory: String? = nil,
        restoredHistory: String? = nil,
        commandArguments: [String]? = nil,
        environmentPath: String? = nil,
        launchSettings: TerminalLaunchSettings? = nil,
        agentResume: AgentConversationIdentity? = nil,
        agentFork: AgentConversationIdentity? = nil,
        isRestoredSession: Bool = false,
        restoredSessionID: UUID? = nil,
        explicitlyResumeConversation: Bool = false,
        remoteSessionID: UUID? = nil,
        worktree: SessionWorktree? = nil,
        worktreeSetup: SessionWorktreeSetup.Launch? = nil,
        usesConfiguredStartupCommand: Bool = true,
        usesConfiguredInitializationCommand: Bool = true
    ) -> TerminalSession {
        let initialDirectory: String?
        let launchArguments: [String]?
        let additionalEnvironment: [String: String]
        let sshMaterial: SSHAuthenticationMaterial?
        let remoteConnection: RemoteSessionConnection?
        let remotePasteTarget: RemotePasteTarget?
        var initialTerminalProfile: TerminalProfile?
        switch location {
        case .local:
            initialDirectory = resolvedLocalDirectory ?? sessionDirectory(directory)
            launchArguments = commandArguments
            additionalEnvironment = [:]
            sshMaterial = nil
            remoteConnection = nil
            remotePasteTarget = nil
        case let .shared(host, directory):
            initialDirectory = nil
            additionalEnvironment = [:]
            sshMaterial = nil
            do {
                let context: TerminalProfileContext
                switch try host.endpoint() {
                case .ssh(let endpoint):
                    context = .init(host: endpoint.host, user: endpoint.user, directory: directory)
                case .tailscale(let name, _):
                    context = .init(host: name, directory: directory)
                }
                initialTerminalProfile =
                    AppSettings.shared.automaticallyApplyTerminalProfiles
                    ? TerminalProfile.firstMatch(
                        in: AppSettings.shared.terminalProfiles, context: context
                    ) : nil
                let base = launchSettings ?? self.launchSettings
                let configuredLaunch =
                    initialTerminalProfile?.applyingLaunchSettings(
                        to: base, usesConfiguredInitializationCommand: usesConfiguredInitializationCommand
                    ) ?? base
                let remoteStartup = initialTerminalProfile.flatMap { profile -> [String]? in
                    guard !isRestoredSession, usesConfiguredStartupCommand, commandArguments == nil,
                        case .success(let startup?) = TerminalStartupCommand.resolve(
                            program: profile.startupProgram, arguments: profile.startupArguments,
                            requireLocalExecutable: false
                        )
                    else { return nil }
                    return startup.argv
                }
                let connection = try RemoteSessionConnection(
                    host: host, directory: directory, sessionID: remoteSessionID ?? restoredSessionID ?? UUID(),
                    createIfMissing: !isRestoredSession, command: commandArguments ?? remoteStartup,
                    launchSettings: configuredLaunch
                )
                remoteConnection = connection
                remotePasteTarget = nil
                launchArguments = connection.launchArguments
            } catch {
                remoteConnection = nil
                remotePasteTarget = .unavailable
                launchArguments = ["/bin/sh", "-c", "printf '%s\\n' \"$1\" >&2; exit 1", "zshell", error.localizedDescription]
            }
        case let .ssh(endpoint, remoteDirectory, authentication, credentialID):
            remotePasteTarget = .ssh(endpoint: endpoint, authentication: authentication, credentialID: credentialID)
            initialDirectory = nil
            remoteConnection = nil
            do {
                let material = try authentication.makeMaterial(credentialID: credentialID)
                launchArguments =
                    ["/usr/bin/ssh"]
                    + (try endpoint.terminalArguments(
                        remoteDirectory: remoteDirectory,
                        authentication: authentication,
                        identityFile: authentication.identityFile(material: material)
                    ))
                var environment = material?.environment ?? [:]
                if authentication == .password {
                    // Saved passwords must use askpass even though an SSH
                    // terminal has a TTY, otherwise OpenSSH prompts instead.
                    environment["SSH_ASKPASS_REQUIRE"] = "force"
                    environment["DISPLAY"] = "zshell"
                }
                additionalEnvironment = environment
                sshMaterial = material
            } catch {
                // Do not let a missing Keychain item silently retry with an
                // unrelated agent identity. The probe reports the same error.
                launchArguments = [
                    "/bin/sh", "-c",
                    "printf '%s\\n' \"$1\" >&2; exit 1",
                    "zshell", error.localizedDescription,
                ]
                additionalEnvironment = [:]
                sshMaterial = nil
            }
        }
        let session = TerminalSession(
            initialDirectory: initialDirectory,
            restoredHistory: restoredHistory,
            commandArguments: launchArguments,
            restoredSessionID: restoredSessionID,
            environmentPath: environmentPath,
            launchSettings: launchSettings ?? self.launchSettings,
            initialTerminalProfile: initialTerminalProfile,
            additionalEnvironment: additionalEnvironment,
            agentResume: isRemote ? nil : agentResume,
            agentFork: isRemote ? nil : agentFork,
            worktree: isRemote
                ? nil
                : worktree
                    ?? selectedSession?.worktree.flatMap {
                        SessionWorktreeService.contains(initialDirectory ?? "", in: $0.path) ? $0 : nil
                    },
            worktreeSetup: isRemote || isRestoredSession ? nil : worktreeSetup,
            isRestoredSession: isRestoredSession,
            allowsPersistence: sharedHost == nil,
            explicitlyResumeConversation: explicitlyResumeConversation,
            remoteConnection: remoteConnection,
            remotePasteTarget: remotePasteTarget,
            resolvesSSHAgent: isRemote,
            usesConfiguredStartupCommand: usesConfiguredStartupCommand,
            usesConfiguredInitializationCommand: usesConfiguredInitializationCommand
        )
        register(session)
        if let sshMaterial {
            session.retainForSessionLifetime(sshMaterial)
            let existingOnExited = session.onExited
            session.onExited = { exitedSession in
                sshMaterial.cleanup()
                existingOnExited?(exitedSession)
            }
        }
        manager.map { session.transferHost(to: $0) }
        return session
    }

    func attachRemoteSession(_ info: RemoteSessionInfo, countingUsage: Bool = true) {
        guard sharedHost != nil, let id = UUID(uuidString: info.sessionId),
            !sessions.contains(where: { $0.remoteConnection?.sessionID == id })
        else { return }
        let session = makeSession(isRestoredSession: true, remoteSessionID: id)
        append(PaneTab(content: .session(session)), countingUsage: countingUsage)
    }

    func updateSharedHost(_ host: RemoteHost) throws {
        guard case .shared(_, let directory) = location else { return }
        for session in sessions { try session.remoteConnection?.update(host: host) }
        location = .shared(host: host, directory: directory)
        browserRouting?.update(location: location)
        for browser in tabs.flatMap(\.browsers) { browser.remoteRouting?.update(location: location) }
    }

    func terminateAll() {
        for tab in tabs { for case .file(let file) in tab.allContents { file.close() } }
        for browser in tabs.flatMap(\.browsers) { browser.close() }
        for session in sessions {
            session.terminate()
        }
    }

    var newSessionDirectoryContext: TerminalSessionDirectory.Context {
        guard !isRemote else { return .init() }
        let session = selectedSession
        guard let directory = session?.currentDirectoryPath ?? lastSessionDirectory else { return .init() }
        return .init(
            currentDirectory: directory,
            projectDirectory: AppSettings.shared.newSessionDirectoryPolicy == .project
                ? panelRoot(followingSessionAt: directory, foregroundAt: session?.foregroundDirectoryPath).root : nil
        )
    }

    private func sessionDirectory(
        _ directory: String? = nil,
        context: TerminalSessionDirectory.Context? = nil,
        policy: NewSessionDirectoryPolicy? = nil
    ) -> String {
        let groupDirectory = groupSessionDirectory
        return TerminalSessionDirectory.resolve(
            explicitDirectory: directory,
            pinnedDirectory: customDirectory,
            groupDirectory: groupDirectory,
            context: directory != nil || customDirectory != nil || groupDirectory != nil
                ? .init() : context ?? newSessionDirectoryContext,
            policy: policy ?? AppSettings.shared.newSessionDirectoryPolicy,
            customDirectory: AppSettings.shared.newSessionCustomDirectory
        )
    }

    // MARK: - Splits

    func splitRight() { split(toward: .right) }
    func splitLeft() { split(toward: .left) }
    func splitDown() { split(toward: .bottom) }
    func splitUp() { split(toward: .top) }

    /// Splits the focused pane's rectangle on `edge` with a fresh terminal.
    /// No-op while a diff is focused.
    func split(toward edge: PaneDropEdge) {
        let command: AppCommand
        switch edge {
        case .right: command = .splitRight
        case .left: command = .splitLeft
        case .top: command = .splitUp
        case .bottom: command = .splitDown
        }
        guard AppSettings.shared.isCommandEnabled(command) else { return }
        guard let tab = selectedTab, tab.canSplit else { return }
        let directory = selectedSession?.currentDirectoryPath ?? sessionDirectory(policy: .current)
        let localDirectory = isRemote ? nil : sessionDirectory(directory)
        if let localDirectory, TerminalManager.isRemovingWorktree(containing: localDirectory) { NSSound.beep(); return }
        let session = makeSession(
            directory: directory,
            resolvedLocalDirectory: localDirectory,
            launchSettings: launchSettings.applying(tab.launchSettingsOverride)
        )
        tab.split(Pane(content: .session(session)), toward: edge)
    }

    /// Creates a terminal beside an exact pane for the local automation API.
    /// The caller chooses whether focus follows; the safe default at the API
    /// boundary is false so background agents cannot disrupt the user.
    func automationSplitTerminal(
        beside targetPaneID: UUID,
        toward edge: PaneDropEdge,
        directory: String?,
        focus: Bool,
        usesConfiguredStartupCommand: Bool = true
    ) -> (tab: PaneTab, pane: Pane, session: TerminalSession)? {
        guard let tab = tabs.first(where: { $0.layout.contains(targetPaneID) }),
            let target = tab.allPanes.first(where: { $0.id == targetPaneID }),
            !target.content.isDiff
        else { return nil }

        let contextDirectory: String? =
            switch target.content {
            case .session(let session): session.currentDirectoryPath
            default:
                tab.sessions.first?.currentDirectoryPath
                    ?? tab.contextSession?.currentDirectoryPath
            }
        let directory = directory ?? contextDirectory ?? sessionDirectory(policy: .current)
        let localDirectory = isRemote ? nil : sessionDirectory(directory)
        if let localDirectory, TerminalManager.isRemovingWorktree(containing: localDirectory) {
            return nil
        }
        let session = makeSession(
            directory: directory,
            resolvedLocalDirectory: localDirectory,
            commandArguments: usesConfiguredStartupCommand ? nil : TerminalSession.commandTaskStartupArguments,
            launchSettings: launchSettings.applying(tab.launchSettingsOverride),
            usesConfiguredStartupCommand: usesConfiguredStartupCommand
        )
        let pane = Pane(content: .session(session))
        tab.split(
            pane,
            toward: edge,
            beside: targetPaneID,
            focusInserted: focus
        )
        if focus { selectedTabID = tab.id }
        return (tab, pane, session)
    }

    func focusLeft() {
        guard AppSettings.shared.isCommandEnabled(.focusPaneLeft) else { return }
        selectedTab?.focusLeft()
    }
    func focusRight() {
        guard AppSettings.shared.isCommandEnabled(.focusPaneRight) else { return }
        selectedTab?.focusRight()
    }
    func focusUp() {
        guard AppSettings.shared.isCommandEnabled(.focusPaneUp) else { return }
        selectedTab?.focusUp()
    }
    func focusDown() {
        guard AppSettings.shared.isCommandEnabled(.focusPaneDown) else { return }
        selectedTab?.focusDown()
    }
    func focusNextPane() {
        guard AppSettings.shared.isCommandEnabled(.focusNextPane) else { return }
        selectedTab?.focusNext()
    }
    func focusPreviousPane() {
        guard AppSettings.shared.isCommandEnabled(.focusPreviousPane) else { return }
        selectedTab?.focusPrevious()
    }

    func togglePaneZoom() {
        guard AppSettings.shared.isCommandEnabled(.togglePaneZoom) else { return }
        selectedTab?.toggleZoom()
    }
    func equalizePanes() {
        guard AppSettings.shared.isCommandEnabled(.equalizePanes) else { return }
        selectedTab?.equalize()
    }
    func resizePaneUp() {
        guard AppSettings.shared.isCommandEnabled(.resizePaneUp) else { return }
        selectedTab?.resizeUp()
    }
    func resizePaneDown() {
        guard AppSettings.shared.isCommandEnabled(.resizePaneDown) else { return }
        selectedTab?.resizeDown()
    }
    func resizePaneLeft() {
        guard AppSettings.shared.isCommandEnabled(.resizePaneLeft) else { return }
        selectedTab?.resizeLeft()
    }
    func resizePaneRight() {
        guard AppSettings.shared.isCommandEnabled(.resizePaneRight) else { return }
        selectedTab?.resizeRight()
    }

    /// Whether the selected tab is a split layout — gates zoom, resize and
    /// equalize.
    var hasSplitPanes: Bool { selectedTab?.hasMultiplePanes ?? false }

    /// Whether the selected tab is showing a zoomed pane.
    var isPaneZoomed: Bool { selectedTab?.isZoomed ?? false }

    // MARK: - Files

    /// Opens `path` according to the caller's file-tab intent.
    /// `editorState` seeds scroll/cursor state when restoring; a
    /// `revealSelection` request in it also lands on its line when the file
    /// was already open (see `FileTab.revealSelection(at:)`).
    func openFile(
        _ path: String,
        behavior: FileOpenBehavior = .pinned,
        editorState: EditorState? = nil
    ) {
        guard AppSettings.shared.isCommandEnabled(.openFile) else { return }
        if behavior != .newPinned,
            let (tab, paneID) = behavior == .pinned
                ? findFilePreviewPane(path: path) ?? findFilePane(path: path)
                : findFilePane(path: path)
        {
            if behavior == .pinned { tab.pinFilePreview() }
            selectedTabID = tab.id
            tab.focusedPaneID = paneID
            if let location = editorState?.selectionLocation,
                let pane = tab.allPanes.first(where: { $0.id == paneID }),
                case .file(let file) = pane.content
            {
                file.revealSelection(at: location)
            }
            return
        }

        // Capture the current directory context *before* selection moves to the
        // new tab, so its panels track the tab the file was opened from.
        let context = selectedSession
        let file = FileTab(path: path, source: fileSource)
        if let editorState {
            file.editorState = editorState
        }
        if behavior == .preview,
            let tab = tabs.first(where: \.canReplaceFilePreview),
            tab.replaceFilePreview(with: file)
        {
            tab.contextSession = context
            selectedTabID = tab.id
            return
        }
        let tab = makeTab(
            content: .file(file),
            filePreview: behavior == .preview
        )
        tab.contextSession = context
        insertNextToSelected(tab)
        selectedTabID = tab.id
    }

    /// Opens `path` as a new pane beside the focused one in the current tab
    /// ("Open to the Side"). Falls back to a fresh tab when the current tab
    /// can't take a split (e.g. it's a diff) or none is selected.
    func openFileToSide(_ path: String) {
        guard AppSettings.shared.isCommandEnabled(.openFileToSide) else { return }
        guard let tab = selectedTab, tab.canSplit else {
            openFile(path, behavior: .pinned)
            return
        }
        if let existing = tab.allPanes.first(where: {
            if case .file(let file) = $0.content { return file.path == path }
            return false
        }) {
            tab.pinFilePreview()
            tab.focusedPaneID = existing.id
            return
        }
        tab.split(Pane(content: .file(FileTab(path: path, source: fileSource))), toward: .right)
    }

    private func findFilePreviewPane(path: String) -> (tab: PaneTab, paneID: UUID)? {
        for tab in tabs where tab.canReplaceFilePreview {
            guard let pane = tab.allPanes.first,
                case .file(let file) = pane.content,
                file.path == path
            else { continue }
            return (tab, pane.id)
        }
        return nil
    }

    private func findFilePane(path: String) -> (tab: PaneTab, paneID: UUID)? {
        for tab in tabs {
            if let pane = tab.allPanes.first(where: {
                if case .file(let file) = $0.content { return file.path == path }
                return false
            }) {
                return (tab, pane.id)
            }
        }
        return nil
    }

    // MARK: - Browser

    /// Opens a native browser as a new tab beside the current selection.
    @discardableResult
    func newBrowserTab(
        initialURL: String? = nil,
        initialFocus: BrowserTab.InitialFocus = .addressBar,
        focus: Bool = true
    ) -> BrowserTab {
        let context = selectedSession
        let browser = makeBrowser(
            initialURL: initialURL,
            initialFocus: initialFocus
        )
        let tab = makeTab(content: .browser(browser))
        tab.contextSession = context
        insertNextToSelected(tab)
        if focus { selectedTabID = tab.id }
        return browser
    }

    /// Opens a native browser to the right of the focused pane in the current
    /// tab. Unlike a normal terminal split, the new pane owns a WKWebView.
    @discardableResult
    func newBrowserPane(
        toward edge: PaneDropEdge = .right,
        initialURL: String? = nil,
        initialFocus: BrowserTab.InitialFocus = .addressBar,
        beside targetPaneID: UUID? = nil,
        focus: Bool = true
    ) -> BrowserTab? {
        guard AppSettings.shared.isCommandEnabled(.newBrowserPane) else { return nil }
        let tab =
            targetPaneID.flatMap { id in
                tabs.first(where: { $0.layout.contains(id) })
            } ?? selectedTab
        guard let tab,
            let target = tab.allPanes.first(where: {
                $0.id == (targetPaneID ?? tab.focusedPaneID)
            }), !target.content.isDiff
        else { return nil }
        let browser = makeBrowser(
            initialURL: initialURL,
            initialFocus: initialFocus
        )
        tab.split(
            Pane(content: .browser(browser)), toward: edge,
            beside: target.id, focusInserted: focus
        )
        if focus { selectedTabID = tab.id }
        return browser
    }

    private func makeBrowser(
        initialURL: String?,
        initialFocus: BrowserTab.InitialFocus
    ) -> BrowserTab {
        let browser = BrowserTab(
            initialURL: initialURL,
            initialFocus: initialFocus,
            remoteRouting: routingForBrowser(),
            projectID: id
        )
        manager.map { browser.transferHost(to: $0) }
        register(browser)
        return browser
    }

    // MARK: - File paths

    /// After a rename on disk, re-points any open file pane at its new path —
    /// the renamed file itself, or any file beneath a renamed directory.
    func updateFilePaths(from oldPath: String, to newPath: String) {
        for tab in tabs {
            for case .file(let file) in tab.allContents {
                if file.path == oldPath {
                    file.updatePath(newPath)
                } else if file.path.hasPrefix(oldPath + "/") {
                    file.updatePath(newPath + String(file.path.dropFirst(oldPath.count)))
                }
            }
        }
    }

    // MARK: - Diffs

    /// Opens a git diff as a new tab, reusing (and reloading) an existing tab
    /// for the same file and stage side.
    func openDiff(
        repoRoot: String, path: String, staged: Bool, untracked: Bool, origPath: String?
    ) {
        guard AppSettings.shared.isCommandEnabled(.openDiff) else { return }
        if let (tab, pane) = findDiffPane(
            repoRoot: repoRoot, path: path, staged: staged, commitHash: nil
        ),
            case .diff(let diff) = pane.content
        {
            diff.untracked = untracked
            diff.origPath = origPath
            diff.reload()
            selectedTabID = tab.id
            tab.focusedPaneID = pane.id
            return
        }
        let context = selectedSession
        let diff = DiffTab(
            repoRoot: repoRoot, path: path, staged: staged,
            untracked: untracked, origPath: origPath
        )
        let tab = makeTab(content: .diff(diff))
        tab.contextSession = context
        insertNextToSelected(tab)
        selectedTabID = tab.id
    }

    /// Opens one file as it changed in a historical commit, comparing the
    /// commit's first parent with the selected commit.
    func openCommitDiff(
        repoRoot: String,
        path: String,
        commitHash: String,
        parentHash: String?,
        status: Character,
        origPath: String?
    ) {
        guard AppSettings.shared.isCommandEnabled(.openCommitDiff) else { return }
        if let (tab, pane) = findDiffPane(
            repoRoot: repoRoot, path: path, staged: false, commitHash: commitHash
        ), case .diff(let diff) = pane.content {
            diff.origPath = origPath
            diff.reload()
            selectedTabID = tab.id
            tab.focusedPaneID = pane.id
            return
        }
        let context = selectedSession
        let diff = DiffTab(
            repoRoot: repoRoot,
            path: path,
            staged: false,
            untracked: false,
            origPath: origPath,
            commitHash: commitHash,
            commitParentHash: parentHash,
            commitStatus: status
        )
        let tab = makeTab(content: .diff(diff))
        tab.contextSession = context
        insertNextToSelected(tab)
        selectedTabID = tab.id
    }

    /// Opens one file captured in a Git stash, diffing tracked files against
    /// `stash^1` and untracked files from `stash^3` against an empty base.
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
        if let (tab, pane) = findDiffPane(
            repoRoot: repoRoot, path: path, staged: false,
            commitHash: stashOID, untracked: untracked
        ), case .diff(let diff) = pane.content {
            diff.origPath = origPath
            diff.reload()
            selectedTabID = tab.id
            tab.focusedPaneID = pane.id
            return
        }
        let context = selectedSession
        let diff = DiffTab(
            repoRoot: repoRoot,
            path: path,
            staged: false,
            untracked: untracked,
            origPath: origPath,
            commitHash: stashOID,
            commitParentHash: untracked ? nil : parentOID,
            commitStatus: status,
            stashReference: stashReference
        )
        let tab = makeTab(content: .diff(diff))
        tab.contextSession = context
        insertNextToSelected(tab)
        selectedTabID = tab.id
    }

    private func findDiffPane(
        repoRoot: String, path: String, staged: Bool, commitHash: String?, untracked: Bool? = nil
    ) -> (tab: PaneTab, pane: Pane)? {
        for tab in tabs {
            if let pane = tab.allPanes.first(where: {
                if case .diff(let diff) = $0.content {
                    return diff.repoRoot == repoRoot
                        && diff.path == path
                        && diff.staged == staged
                        && diff.commitHash == commitHash
                        && (untracked == nil || diff.untracked == untracked)
                }
                return false
            }) {
                return (tab, pane)
            }
        }
        return nil
    }

    // MARK: - Closing

    /// Closes one piece of content: terminates a session, prompts before
    /// discarding a dirty file, then removes its pane (dropping the tab when
    /// that was its last pane). `terminate` is false when a shell has already
    /// exited on its own.
    func closeContent(_ content: PaneContent, terminate: Bool = true, confirmWorktree: Bool = true, recordClosedSession: Bool = true) {
        switch content {
        case .session(let session):
            if terminate, confirmWorktree, session.worktree != nil, let manager {
                Task { @MainActor in
                    _ = await manager.requestCloseWorktreeSession(session, in: self)
                }
                return
            }
            if !isRemote { lastSessionDirectory = session.currentDirectoryPath }
            if terminate {
                // Capture while the shell is still alive. Only closes the
                // user initiated reach the reopen stack; a shell that exits
                // on its own (`terminate: false`) is not an action the
                // command is meant to undo.
                if recordClosedSession { onSessionClosed?(closedSessionRecord(for: session)) }
                session.terminate()
            }
            removePaneWithContent(content.id)
        case .file(let file):
            guard file.isDirty else {
                removePaneWithContent(content.id)
                return
            }
            let window = manager?.presentationWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
            Task { @MainActor in
                _ = await confirmCloseUnsaved(content, in: window)
            }
        case .browser(let browser):
            browser.close()
            removePaneWithContent(content.id)
        case .diff(let diff):
            guard diff.isDirty else {
                removePaneWithContent(content.id)
                return
            }
            let window = manager?.presentationWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
            Task { @MainActor in
                _ = await confirmCloseUnsaved(content, in: window)
            }
        }
    }

    /// Closes the focused pane of the selected tab (⌘W).
    func closeFocusedPane() {
        guard let content = focusedContent else { return }
        closePane(content)
    }

    func closePane(_ content: PaneContent) {
        guard AppSettings.shared.isCommandEnabled(.closePane) else { return }
        if case .session = content, AppSettings.shared.confirmTerminalClose {
            closeBatch([content])
            return
        }
        closeContent(content)
    }

    func closeSelected() {
        closeFocusedPane()
    }

    /// Closes an entire tab — every pane it holds.
    func close(_ tab: PaneTab) {
        guard AppSettings.shared.isCommandEnabled(.closePane) else { return }
        closeBatch(tab.allContents)
    }

    /// Closes every tab except `keep`.
    func closeOthers(_ keep: PaneTab) {
        guard AppSettings.shared.isCommandEnabled(.closePane) else { return }
        guard tabs.contains(where: { $0 === keep }) else { return }
        closeBatch(tabs.filter { $0.id != keep.id }.flatMap(\.allContents), keeping: keep)
    }

    /// Closes every tab positioned to the right of `tab` in the strip.
    func closeToRight(of tab: PaneTab) {
        guard AppSettings.shared.isCommandEnabled(.closePane) else { return }
        let order = tabsInStripOrder
        guard let index = order.firstIndex(where: { $0.id == tab.id }) else { return }
        closeBatch(order.suffix(from: index + 1).flatMap(\.allContents))
    }

    /// Closes every file pane while leaving other content in split tabs open.
    func closeFiles() {
        guard AppSettings.shared.isCommandEnabled(.closePane) else { return }
        closeBatch(tabs.flatMap(\.allContents).filter { $0.isFile })
    }

    /// Closes every diff pane while leaving other content in split tabs open.
    func closeDiffs() {
        guard AppSettings.shared.isCommandEnabled(.closePane) else { return }
        closeBatch(tabs.flatMap(\.allContents).filter { $0.isDiff })
    }

    /// Closes every tab, leaving the project open but empty. Close All still
    /// records every closed session for reopen — to the user it is a close
    /// like any other — but the reopen stack's cap means a large project is
    /// not guaranteed to come back in full; partial recovery beats none, and
    /// recording is nearly free.
    func closeAll() {
        guard AppSettings.shared.isCommandEnabled(.closePane) else { return }
        closeBatch(tabs.flatMap(\.allContents))
    }

    /// The reopen snapshot for one user-closed session, taken while the
    /// shell is still alive. Batch closes record every session they tear
    /// down, so the stack holds individual panes rather than whole tabs.
    private func closedSessionRecord(for session: TerminalSession) -> ClosedSessionRecord {
        ClosedSessionRecord(
            projectID: id,
            customTitle: tabs.first { $0.paneID(forContent: session.id) != nil }?.customName,
            workingDirectory: session.currentDirectoryPath,
            closedAt: Date(),
            tabGroupID: tabs.first { $0.paneID(forContent: session.id) != nil }?.tabGroupID,
            worktree: session.worktree
        )
    }

    var hasUnsavedChanges: Bool { tabs.flatMap(\.allContents).contains(where: \.isDirty) }

    func needsUnsavedConfirmation(_ confirmation: UnsavedChangesConfirmation) -> Bool {
        tabs.flatMap(\.allContents).contains { confirmation.requiresConfirmation($0) }
    }

    /// Keep every pane mounted until the complete project/window/quit request
    /// succeeds. A later cancellation also retains buffers approved for discard.
    func confirmUnsavedChanges(using confirmation: UnsavedChangesConfirmation, in window: NSWindow?) async -> Bool {
        while let content = tabs.flatMap(\.allContents).first(where: { confirmation.requiresConfirmation($0) }) {
            manager?.selectedProjectID = id
            if let tab = tabs.first(where: { $0.paneID(forContent: content.id) != nil }),
                let paneID = tab.paneID(forContent: content.id)
            {
                selectedTabID = tab.id
                tab.focusedPaneID = paneID
            }
            if let window {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
            guard await confirmation.confirm(content, in: window) else { return false }
        }
        return true
    }

    /// Single-pane closes still remove the pane after Save or Don't Save.
    /// Cancel and failed writes keep the pane and its draft intact.
    @discardableResult
    private func confirmCloseUnsaved(_ content: PaneContent, in window: NSWindow?) async -> Bool {
        guard let confirmation = UnsavedChangesConfirmation() else { return true }
        guard await confirmation.confirm(content, in: window),
            !confirmation.requiresConfirmation(content)
        else { return true }
        confirmation.commitDiscards()
        removePaneWithContent(content.id)
        return false
    }

    /// Hold all panes until the terminal, save and worktree decisions are complete.
    private func closeBatch(_ targets: [PaneContent], keeping keep: PaneTab? = nil) {
        guard !UnsavedChangesConfirmation.isPending else { return }
        let terminals = targets.compactMap { content -> TerminalSession? in
            guard case .session(let session) = content else { return nil }
            return session
        }
        let hasWorktrees = terminals.contains { $0.worktree != nil }
        let confirmTerminals = AppSettings.shared.confirmTerminalClose && !terminals.isEmpty
        let askForTerminals =
            confirmTerminals && !(AppSettings.shared.confirmWorktreeOnClose && terminals.allSatisfy { $0.worktree != nil })
        guard askForTerminals || targets.contains(where: \.isDirty) || hasWorktrees else {
            if let keep { selectedTabID = keep.id }
            targets.forEach { closeContent($0) }
            return
        }
        guard let confirmation = UnsavedChangesConfirmation() else { return }
        let window = manager?.presentationWindow ?? NSApp.keyWindow ?? NSApp.mainWindow
        Task { @MainActor in
            if askForTerminals {
                guard manager?.presentationWindow === window, await confirmation.confirmTerminalClose(terminals, in: window) else { return }
            }
            @MainActor
            func confirmTargets() async -> Bool {
                while let content = targets.first(where: { content in
                    confirmation.requiresConfirmation(content)
                        && tabs.contains { $0.paneID(forContent: content.id) != nil }
                }) {
                    guard await confirmation.confirm(content, in: window) else { return false }
                }
                return true
            }
            guard await confirmTargets() else { return }
            var choices: [(session: TerminalSession, removeWorktree: Bool)] = []
            if let manager {
                let worktreeSessions = terminals.filter { session in
                    session.worktree != nil && sessions.contains(where: { $0 === session })
                }
                for session in worktreeSessions where sessions.contains(where: { $0 === session }) {
                    guard let remove = await manager.confirmCloseWorktreeSession(session, in: self, closingSessions: worktreeSessions)
                    else { return }
                    choices.append((session, remove))
                }
            }
            guard await confirmTargets() else { return }
            if confirmTerminals {
                guard AppSettings.shared.isCommandEnabled(.closePane), let manager,
                    manager.projects.contains(where: { $0 === self }), manager.presentationWindow === window,
                    askForTerminals || AppSettings.shared.confirmWorktreeOnClose
                else { return }
                let current = Set(sessions.map(ObjectIdentifier.init))
                guard terminals.allSatisfy({ current.contains(ObjectIdentifier($0)) }) else { return }
            }
            if let keep {
                guard tabs.contains(where: { $0 === keep }) else { return }
                selectedTabID = keep.id
            }
            confirmation.commitDiscards()
            closeApprovedContents(targets, preserving: choices.map(\.session))
            if let manager {
                do { try await manager.closeApprovedWorktreeSessions(choices, in: self) } catch {
                    await manager.showWorktreeError(error, in: window)
                }
            }
        }
    }

    /// Unmount confirmed buffers before worktree teardown yields to new edits.
    func closeApprovedContents(_ targets: [PaneContent], preserving sessions: [TerminalSession]) {
        for content in targets where tabs.contains(where: { $0.paneID(forContent: content.id) != nil }) {
            if case .session(let session) = content, sessions.contains(where: { $0 === session }) { continue }
            if content.isDirty {
                removePaneWithContent(content.id)
            } else {
                closeContent(content, confirmWorktree: false)
            }
        }
    }

    // MARK: - Tab groups

    func tabGroup(id: UUID?) -> SessionTabGroup? {
        guard let id else { return nil }
        return tabGroups.first { $0.id == id }
    }

    /// Keep the manual sequence for drag-and-drop and session snapshots.
    var tabsInStripOrder: [PaneTab] {
        guard AppSettings.shared.sortTabsByUsage else { return tabs }
        if let cachedUsageOrder { return cachedUsageOrder }
        let ordered = orderedTabs(in: tabGroupPositions, byUsage: true)
        cachedUsageOrder = ordered
        return ordered
    }

    var visibleTabs: [PaneTab] {
        tabsInStripOrder.filter { tabGroup(id: $0.tabGroupID)?.isCollapsed != true }
    }

    @discardableResult
    func createTabGroup(containing tab: PaneTab? = nil) -> SessionTabGroup {
        createTabGroup(named: String(localized: "New Tab Group"), containing: tab)
    }

    @discardableResult
    func createTabGroup(named name: String, containing tab: PaneTab? = nil) -> SessionTabGroup {
        let group = SessionTabGroup(name: name)
        tabGroups.append(group)
        if let tab { moveTab(tab.id, toGroup: group.id) }
        return group
    }

    func renameTabGroup(_ id: UUID, to name: String) {
        guard let name = Self.normalizedCustomName(name),
            let index = tabGroups.firstIndex(where: { $0.id == id })
        else { return }
        tabGroups[index].name = name
    }

    func setTabGroupColor(_ color: ProjectTabMarkerColor?, id: UUID) {
        guard let index = tabGroups.firstIndex(where: { $0.id == id }) else { return }
        tabGroups[index].markerColor = color
    }

    func setTabGroupCollapsed(_ collapsed: Bool, id: UUID) {
        guard let index = tabGroups.firstIndex(where: { $0.id == id }),
            tabGroups[index].isCollapsed != collapsed
        else { return }
        tabGroups[index].isCollapsed = collapsed
    }

    func removeTabGroup(_ id: UUID) {
        for tab in tabs where tab.tabGroupID == id { tab.tabGroupID = nil }
        tabGroups.removeAll { $0.id == id }
        normalizeTabOrder()
    }

    func moveTabGroup(_ id: UUID, to targetID: UUID) {
        guard id != targetID,
            let source = tabGroups.firstIndex(where: { $0.id == id }),
            let target = tabGroups.firstIndex(where: { $0.id == targetID })
        else { return }
        let group = tabGroups.remove(at: source)
        tabGroups.insert(group, at: target)
        normalizeTabOrder()
    }

    func moveTab(_ id: UUID, toGroup groupID: UUID?) {
        guard let index = tabs.firstIndex(where: { $0.id == id }),
            groupID == nil || tabGroup(id: groupID) != nil
        else { return }
        let tab = tabs[index]
        if tab.tabGroupID != groupID || (groupID != nil && tab.isPinned) {
            tabs.remove(at: index)
            if groupID != nil { tab.isPinned = false }
            tab.tabGroupID = groupID
            // A group-header drop appends after its existing members. Using
            // the source's old global position would unexpectedly insert it
            // before tabs already organized in the destination.
            tabs.append(tab)
            normalizeTabOrder()
        }
        if let groupID { setTabGroupCollapsed(false, id: groupID) }
    }

    @discardableResult
    func newSession(inTabGroup groupID: UUID) -> TerminalSession? {
        guard AppSettings.shared.isCommandEnabled(.newSession) else { return nil }
        guard tabGroup(id: groupID) != nil else { return nil }
        let localDirectory = isRemote ? nil : sessionDirectory()
        if let localDirectory, TerminalManager.isRemovingWorktree(containing: localDirectory) { NSSound.beep(); return nil }
        let session = makeSession(resolvedLocalDirectory: localDirectory, launchSettings: launchSettings)
        let tab = makeTab(content: .session(session))
        insertNextToSelected(tab)
        // Assign the destination before selection can expand the previous group.
        moveTab(tab.id, toGroup: groupID)
        selectedTabID = tab.id
        return session
    }

    func beginRestoringTabGroups(_ groups: [SessionTabGroup]) {
        isRestoringTabs = true
        var seen = Set<UUID>()
        tabGroups = groups.compactMap { group in
            guard seen.insert(group.id).inserted else { return nil }
            var group = group
            group.name =
                Self.normalizedCustomName(group.name)
                ?? String(localized: "New Tab Group")
            return group
        }
    }

    func finishRestoringTabGroups() {
        // The saved active tab can belong to a group the user left collapsed.
        normalizeTabOrder()
        isRestoringTabs = false
    }

    private func revealSelectedTabGroup() {
        guard let groupID = selectedTab?.tabGroupID else { return }
        setTabGroupCollapsed(false, id: groupID)
    }

    /// Keep each group contiguous so visual order, keyboard navigation and
    /// "Close Tabs to the Right" all describe the same sequence. Fixed tabs
    /// occupy their own section and leave a group when pinned.
    private func normalizeTabOrder() {
        let positions = tabGroupPositions
        for tab in tabs where tab.isPinned || tab.tabGroupID.map({ positions[$0] == nil }) == true {
            if tab.tabGroupID != nil { tab.tabGroupID = nil }
        }
        let ordered = orderedTabs(in: positions, byUsage: false)
        if ordered.map(\.id) != tabs.map(\.id) { tabs = ordered }
    }

    private var tabGroupPositions: [UUID: Int] {
        Dictionary(uniqueKeysWithValues: tabGroups.enumerated().map { ($0.element.id, $0.offset) })
    }

    private func orderedTabs(in positions: [UUID: Int], byUsage: Bool) -> [PaneTab] {
        func section(_ tab: PaneTab) -> Int {
            if tab.isPinned { return -2 }
            return tab.tabGroupID.flatMap { positions[$0] } ?? -1
        }
        return tabs.sorted {
            let first = section($0), second = section($1)
            if first != second { return first < second }
            return byUsage && $0.selectionCount > $1.selectionCount
        }
    }

    // MARK: - Tab selection

    func setPinned(_ pinned: Bool, for tab: PaneTab) {
        guard tab.isPinned != pinned,
            let index = tabs.firstIndex(where: { $0.id == tab.id })
        else { return }

        tabs.remove(at: index)
        tab.isPinned = pinned
        if pinned { tab.tabGroupID = nil }
        let destination = tabs.firstIndex(where: { !$0.isPinned }) ?? tabs.endIndex
        tabs.insert(tab, at: destination)
        normalizeTabOrder()
    }

    /// Reorders a tab within its pinned or unpinned section. Cross-project
    /// moves go through `TerminalManager.moveTab` so ownership changes as one
    /// transaction; selection continues to follow the dragged tab's ID.
    func moveTab(_ draggedID: UUID, to targetID: UUID) {
        guard draggedID != targetID,
            let draggedIndex = tabs.firstIndex(where: { $0.id == draggedID }),
            let targetIndex = tabs.firstIndex(where: { $0.id == targetID }),
            tabs[draggedIndex].isPinned == tabs[targetIndex].isPinned
        else { return }

        var reorderedTabs = tabs
        let draggedTab = reorderedTabs.remove(at: draggedIndex)
        draggedTab.tabGroupID = tabs[targetIndex].tabGroupID
        reorderedTabs.insert(draggedTab, at: targetIndex)
        tabs = reorderedTabs
        normalizeTabOrder()
        revealSelectedTabGroup()
    }

    func canMoveSelectedTab(by offset: Int) -> Bool {
        AppSettings.shared.isCommandEnabled(offset < 0 ? .moveTabLeft : .moveTabRight) && tabReorderTarget(by: offset) != nil
    }

    func moveSelectedTab(by offset: Int) {
        guard AppSettings.shared.isCommandEnabled(offset < 0 ? .moveTabLeft : .moveTabRight) else { return }
        guard let selectedTabID, let target = tabReorderTarget(by: offset) else { return }
        moveTab(selectedTabID, to: target.id)
    }

    private func tabReorderTarget(by offset: Int) -> PaneTab? {
        guard !AppSettings.shared.sortTabsByUsage, offset == -1 || offset == 1,
            let selectedTab, tabGroup(id: selectedTab.tabGroupID)?.isCollapsed != true
        else { return nil }
        let order = visibleTabs.filter { $0.isPinned == selectedTab.isPinned && $0.tabGroupID == selectedTab.tabGroupID }
        guard let index = order.firstIndex(where: { $0.id == selectedTab.id }),
            order.indices.contains(index + offset)
        else { return nil }
        let target = order[index + offset]
        return target
    }

    /// Pulls one live pane out of a split tab and places it in an adjacent tab.
    /// The existing pane and content objects move intact so terminal surfaces,
    /// editor state, and browser state are never torn down during the transfer.
    @discardableResult
    func extractPaneAsAdjacentTab(_ paneID: UUID, from sourceTabID: UUID) -> PaneTab? {
        ZshellAutomationEventHub.shared.beginTopologyChange()
        defer { ZshellAutomationEventHub.shared.endTopologyChange() }
        guard let sourceIndex = tabs.firstIndex(where: { $0.id == sourceTabID }) else {
            return nil
        }
        let source = tabs[sourceIndex]
        let panesBefore = source.allPanes
        guard panesBefore.count > 1,
            let paneIndex = panesBefore.firstIndex(where: { $0.id == paneID }),
            !panesBefore[paneIndex].content.isDiff
        else { return nil }

        let result = source.layout.removingPane(paneID)
        guard let movedPane = result.pane, let remainingLayout = result.node else {
            return nil
        }

        let detached = PaneTab(
            layout: .pane(movedPane),
            focusedPaneID: movedPane.id,
            isPinned: source.isPinned
        )
        detached.tabGroupID = source.tabGroupID
        detached.launchSettingsOverride = source.launchSettingsOverride
        detached.contextSession = source.contextSession ?? source.sessions.first

        source.layout = remainingLayout
        if case .session(let session) = movedPane.content, source.sessions.isEmpty {
            source.contextSession = session
        }
        if source.focusedPaneID == paneID {
            let survivors = source.allPanes
            source.focusedPaneID = survivors[min(paneIndex, survivors.count - 1)].id
        }
        source.isZoomed = false

        register(detached)
        tabs.insert(detached, at: sourceIndex + 1)
        selectedTabID = detached.id
        return detached
    }

    /// Moves a tab into another tab's pane tree at the indicated drop edge.
    /// The source layout is grafted intact, so dragging a tab that already has
    /// splits preserves those panes and their proportions. Diff tabs stay
    /// standalone, matching the same constraint as every other split path.
    @discardableResult
    func moveTab(
        _ draggedID: UUID,
        into targetTabID: UUID,
        toward edge: PaneDropEdge,
        beside targetPaneID: UUID
    ) -> Bool {
        ZshellAutomationEventHub.shared.beginTopologyChange()
        defer { ZshellAutomationEventHub.shared.endTopologyChange() }
        guard draggedID != targetTabID,
            let draggedIndex = tabs.firstIndex(where: { $0.id == draggedID }),
            let draggedTab = tabs.first(where: { $0.id == draggedID }),
            let targetTab = tabs.first(where: { $0.id == targetTabID }),
            draggedTab.isPinned == targetTab.isPinned,
            !draggedTab.allContents.contains(where: \.isDiff),
            let targetPane = targetTab.allPanes.first(where: { $0.id == targetPaneID }),
            !targetPane.content.isDiff
        else { return false }

        targetTab.insert(
            draggedTab.layout,
            focusedPaneID: draggedTab.focusedPaneID,
            toward: edge,
            beside: targetPaneID
        )
        if targetTab.contextSession == nil {
            targetTab.contextSession = draggedTab.contextSession
        }

        // Contents remain alive and keep their project-level observations;
        // only the now-empty source tab's forwarding observation is removed.
        tabObservations[draggedID] = nil
        recentTabIDs.removeAll { $0 == draggedID }
        tabs.remove(at: draggedIndex)
        selectedTabID = targetTabID
        return true
    }

    /// Detaches a tab without closing its contents. Only the manager-level
    /// transfer path may call this, because sessions have to be adopted by the
    /// destination before the main actor yields.
    func detachTabForTransfer(id: UUID) -> PaneTab? {
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return nil }
        let tab = tabs[index]
        if !isRemote, let session = selectedSession { lastSessionDirectory = session.currentDirectoryPath }
        unregisterTransferOwnership(of: tab)
        recentTabIDs.removeAll { $0 == id }
        removeTab(at: index)
        tab.tabGroupID = nil
        return tab
    }

    /// Adopts the same long-lived tab and its content objects, preserving pane
    /// IDs, split geometry, terminal surfaces, browser state, and focus.
    func adoptTransferredTab(_ tab: PaneTab, manager: TerminalManager) {
        self.manager = manager
        let movedSessionIDs = Set(tab.sessions.map(\.id))
        if let context = tab.contextSession, !movedSessionIDs.contains(context.id) {
            tab.contextSession = nil
        }
        tab.sessions.forEach { $0.transferHost(to: manager) }
        tab.browsers.forEach { $0.transferHost(to: manager) }
        tab.browsers.forEach { $0.bind(projectID: id, routing: routingForBrowser()) }
        tab.tabGroupID = nil
        registerTransferOwnership(of: tab)
        tabs.append(tab)
        normalizeTabOrder()
        selectTab(tab.id, countingUsage: false)
    }

    private func registerTransferOwnership(of tab: PaneTab) {
        register(tab)
        tab.sessions.forEach(register)
        tab.browsers.forEach(register)
    }

    private func unregisterTransferOwnership(of tab: PaneTab) {
        tabObservations[tab.id] = nil
        for session in tab.sessions {
            session.onExited = nil
            sessionObservations[session.id] = nil
            browserConnectionObservations[session.id] = nil
        }
        for browser in tab.browsers {
            browserObservations[browser.id] = nil
        }
    }

    private func register(_ session: TerminalSession) {
        session.onAgentConversationChanged = { [weak self] session, identity in
            guard let self, !self.isRemote || self.sharedHost != nil else { return }
            let store = AgentConversationHistoryStore.shared
            let title =
                self.tabs.first(where: { $0.sessions.contains(where: { $0 === session }) })?.customName
                ?? session.agentStatus?.alias
            if let id = session.agentConversationHistoryID {
                let continues = identity.map { store.record(id: id)?.matches($0) == true } ?? false
                if !continues { store.ended(id: id, terminalID: session.id, title: title) }
            }
            session.agentConversationHistoryID = identity.map {
                store.note(
                    $0, projectID: self.conversationHistoryProjectID, projectName: self.name,
                    title: title, terminalID: session.id)
            }
        }
        session.onExited = { [weak self] session in
            // Already dead — just drop its pane, no second terminate.
            self?.closeContent(.session(session), terminate: false)
        }
        sessionObservations[session.id] = session.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        if sharedHost != nil {
            browserConnectionObservations[session.id] = session.$remoteStatus
                .receive(on: DispatchQueue.main).sink { [weak self] _ in
                    self?.updateBrowserConnection()
                }
        }
        if session.agentConversationOwner?.isAlive == true || session.remoteStatus?.state == .connected, let identity = session.agentResume
        {
            session.onAgentConversationChanged?(session, identity)
        }
    }

    private func register(_ browser: BrowserTab) {
        updateBrowserConnection()
        browserObservations[browser.id] = browser.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }

    func select(index: Int) {
        guard tabs.indices.contains(index) else { return }
        selectedTabID = tabs[index].id
    }

    func selectNext() {
        guard AppSettings.shared.isCommandEnabled(.nextTab) else { return }
        shiftSelection(by: 1)
    }

    func selectPrevious() {
        guard AppSettings.shared.isCommandEnabled(.previousTab) else { return }
        shiftSelection(by: -1)
    }

    func resetTabSelectionCycle() {
        tabSelectionCycle = nil
    }

    private func shiftSelection(by offset: Int) {
        let cycle = tabSelectionCycle ?? WorkspaceSelectionCycle(tabsInStripOrder.map(\.id))
        guard let next = cycle.destination(from: selectedTabID, by: offset) else { return }
        selectedTabID = next
        if AppSettings.shared.sortTabsByUsage { tabSelectionCycle = cycle }
    }

    // MARK: - Layout mutation plumbing

    /// Uses the normal creation path for the first leaf, then wires its
    /// siblings without inserting temporary tabs or reconnecting saved PTYs.
    /// `remoteSessionIDs` names remote sessions created moments ago by the
    /// application preflight, keyed by pane position.
    func appendTemplateTab(_ recipe: WorkspaceTemplate.Tab, remoteSessionIDs: [Int: UUID] = [:]) {
        let contents = WorkspaceTemplate.contents(in: recipe.layout)
        let commands = Dictionary(uniqueKeysWithValues: recipe.terminals.map { ($0.paneIndex, $0) })
        guard let first = contents.first else { return }
        switch first {
        case .session(let directory):
            guard
                newSession(
                    directory: directory, commandArguments: commands[0]?.argv,
                    launchSettings: TerminalLaunchSettings(initializationCommand: commands[0]?.initializationCommand),
                    remoteSessionID: remoteSessionIDs[0], usesConfiguredStartupCommand: false,
                    usesConfiguredInitializationCommand: false
                ) != nil
            else { return }
        case .browser(let url):
            newBrowserTab(initialURL: url, initialFocus: .none)
        case .file, .diff, .commitDiff: return
        }
        guard let tab = selectedTab, let firstPane = tab.allPanes.first else { return }
        var index = 0
        func rebuild(_ snapshot: WorkspaceTemplate.Layout) -> PaneNode {
            switch snapshot {
            case .pane(let pane):
                let paneIndex = index
                index += 1
                if paneIndex == 0 { return .pane(firstPane) }
                let content: PaneContent
                switch pane.content {
                case .session(let directory):
                    content = .session(
                        makeSession(
                            directory: directory, commandArguments: commands[paneIndex]?.argv,
                            launchSettings: TerminalLaunchSettings(initializationCommand: commands[paneIndex]?.initializationCommand),
                            remoteSessionID: remoteSessionIDs[paneIndex], usesConfiguredStartupCommand: false,
                            usesConfiguredInitializationCommand: false
                        ))
                case .browser(let url): content = .browser(makeBrowser(initialURL: url, initialFocus: .none))
                case .file, .diff, .commitDiff: preconditionFailure("Template layouts are validated before application")
                }
                return .pane(Pane(content: content))
            case .split(let axis, let fraction, let first, let second):
                return .split(
                    PaneSplit(
                        axis: axis, fraction: CGFloat(fraction),
                        first: rebuild(first), second: rebuild(second)))
            }
        }
        tab.layout = rebuild(recipe.layout)
        tab.focusedPaneID = tab.allPanes[recipe.focusedPaneIndex].id
        tab.customName = recipe.name
    }

    private func makeTab(
        content: PaneContent,
        filePreview: Bool = false
    ) -> PaneTab {
        register(PaneTab(content: content, filePreview: filePreview))
    }

    /// Wires a tab's change observation and returns it — used for fresh tabs
    /// and for tabs rebuilt during restore.
    @discardableResult
    func register(_ tab: PaneTab) -> PaneTab {
        tabObservations[tab.id] = tab.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
        }
        return tab
    }

    /// Rebuilds a saved tab's pane layout — recreating its sessions (wired for
    /// exit + observation), files and diffs — then registers and appends it.
    /// Skips panes whose content can't be rebuilt; a tab with none is dropped.
    @discardableResult
    func restoreTab(
        from snap: SessionSnapshot.ProjectSnapshot.TabSnapshot,
        histories: [String: String] = [:]
    ) -> PaneTab? {
        let effectiveSettings = launchSettings.applying(snap.launchSettingsOverride)
        let layout = restoreLayout(
            from: snap.layout,
            histories: histories,
            launchSettings: effectiveSettings
        )
        let panes = layout.allPanes
        guard !panes.isEmpty else { return nil }
        let focusedIndex = min(max(0, snap.focusedPaneIndex), panes.count - 1)
        let tab = PaneTab(
            layout: layout,
            focusedPaneID: panes[focusedIndex].id,
            isPinned: snap.isPinned
        )
        tab.customName = snap.customName
        tab.selectionCount = snap.selectionCount
        tab.tabGroupID = tabGroup(id: snap.tabGroupID)?.id
        tab.markerColor = snap.markerColorHex.flatMap(ProjectTabMarkerColor.init(hex:))
        tab.launchSettingsOverride = snap.launchSettingsOverride
        append(tab)
        return tab
    }

    private func restoreLayout(
        from snap: SessionSnapshot.ProjectSnapshot.LayoutSnapshot,
        histories: [String: String],
        launchSettings: TerminalLaunchSettings
    ) -> PaneNode {
        switch snap {
        case .pane(let pane):
            let restoredHistory = pane.historyKey.flatMap { histories[$0] }
            return .pane(
                Pane(
                    content: makeContent(
                        from: pane.content,
                        restoredHistory: restoredHistory,
                        launchSettings: launchSettings,
                        agentResume: pane.agentResume,
                        restoredSessionID: pane.terminalID,
                        remoteSessionID: pane.remoteSessionID,
                        worktree: pane.worktree,
                        draftID: pane.draftID
                    )))
        case .split(let axis, let fraction, let first, let second):
            return .split(
                PaneSplit(
                    axis: axis,
                    fraction: CGFloat(fraction),
                    first: restoreLayout(
                        from: first,
                        histories: histories,
                        launchSettings: launchSettings
                    ),
                    second: restoreLayout(
                        from: second,
                        histories: histories,
                        launchSettings: launchSettings
                    )
                ))
        }
    }

    func makeContent(
        from snap: SessionSnapshot.ProjectSnapshot.PaneContentSnapshot,
        restoredHistory: String? = nil,
        launchSettings: TerminalLaunchSettings,
        agentResume: AgentConversationIdentity? = nil,
        restoredSessionID: UUID? = nil,
        remoteSessionID: UUID? = nil,
        worktree: SessionWorktree? = nil,
        draftID: UUID? = nil
    ) -> PaneContent {
        switch snap {
        case .session(let workingDirectory):
            return .session(
                makeSession(
                    directory: workingDirectory,
                    restoredHistory: restoredHistory,
                    launchSettings: launchSettings,
                    agentResume: agentResume,
                    isRestoredSession: true,
                    restoredSessionID: restoredSessionID,
                    remoteSessionID: remoteSessionID,
                    worktree: worktree
                ))
        case .file(let path, let editorState):
            let file = FileTab(path: path, source: fileSource, draftID: draftID ?? UUID(), recoveringDraft: draftID != nil)
            if let editorState { file.editorState = editorState }
            return .file(file)
        case .browser(let url):
            return .browser(makeBrowser(initialURL: url, initialFocus: .none))
        case .diff(let repoRoot, let path, let staged, let untracked, let origPath):
            return .diff(
                DiffTab(
                    repoRoot: repoRoot, path: path, staged: staged,
                    untracked: untracked, origPath: origPath,
                    draftID: draftID ?? UUID(), recoveringDraft: draftID != nil
                ))
        case .commitDiff(
            let repoRoot, let path, let commitHash, let parentHash, let status, let origPath,
            let untracked, let stashReference
        ):
            return .diff(
                DiffTab(
                    repoRoot: repoRoot,
                    path: path,
                    staged: false,
                    untracked: untracked ?? false,
                    origPath: origPath,
                    commitHash: commitHash,
                    commitParentHash: parentHash,
                    commitStatus: status.first,
                    stashReference: stashReference
                ))
        }
    }

    /// Inserts a newly created unpinned tab next to the current unpinned
    /// selection. When the current tab is pinned, starts the unpinned section.
    private func insertNextToSelected(_ tab: PaneTab) {
        if let selectedTabID,
            let index = tabs.firstIndex(where: { $0.id == selectedTabID }),
            !tabs[index].isPinned
        {
            tab.tabGroupID = tabs[index].tabGroupID
            tabs.insert(tab, at: index + 1)
        } else {
            let destination = tabs.firstIndex(where: { !$0.isPinned }) ?? tabs.endIndex
            tabs.insert(tab, at: destination)
        }
    }

    /// Appends a tab and selects it — used while restoring, which builds tabs
    /// in saved order.
    func append(_ tab: PaneTab, countingUsage: Bool = true) {
        register(tab)
        tabs.append(tab)
        selectTab(tab.id, countingUsage: countingUsage)
    }

    /// Removes the pane holding `contentID` from whichever tab owns it, and
    /// drops the tab if that pane was its last.
    private func removePaneWithContent(_ contentID: UUID) {
        for tab in tabs {
            guard let paneID = tab.paneID(forContent: contentID) else { continue }
            for case .file(let file) in tab.allContents where file.id == contentID { file.close() }
            // Keyed by content id; no-ops for the other content kinds.
            sessionObservations[contentID] = nil
            browserConnectionObservations[contentID] = nil
            browserObservations[contentID] = nil
            if !tab.removePane(paneID) {
                remove(tabID: tab.id)
            }
            updateBrowserConnection()
            return
        }
    }

    private func remove(tabID: UUID) {
        guard let index = tabs.firstIndex(where: { $0.id == tabID }) else { return }
        let tab = tabs[index]
        for case .file(let file) in tab.allContents { file.close() }
        for session in tab.sessions {
            sessionObservations[session.id] = nil
            browserConnectionObservations[session.id] = nil
        }
        for browser in tab.browsers {
            browserObservations[browser.id] = nil
        }
        tabObservations[tabID] = nil
        recentTabIDs.removeAll { $0 == tabID }
        removeTab(at: index)
        // Emptying the project does not close it — the project row stays in the
        // sidebar until the user explicitly closes it.
    }

    private func removeTab(at index: Int) {
        let removedID = tabs[index].id
        guard selectedTabID == removedID else {
            tabs.remove(at: index)
            return
        }
        let order = tabsInStripOrder
        let neighbor = order.firstIndex(where: { $0.id == removedID }).flatMap { position in
            order.dropFirst(position + 1).first ?? order.prefix(position).last
        }
        tabs.remove(at: index)
        selectTab(neighbor?.id, countingUsage: false)
    }
}
