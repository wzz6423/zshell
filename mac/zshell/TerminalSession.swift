//
//  TerminalSession.swift
//  zshell
//

import AppKit
import Combine
import Darwin
import Foundation

/// One long-lived terminal process rendered by one terminal surface. Normally
/// that process is the user's login shell; a CLI-created project can instead
/// exec an explicit argv directly. SwiftUI only reparents the same surface, so
/// PTY state, selection, and scrollback survive tab and split-layout changes.
///
/// Which emulator draws that surface is `TerminalBackend`'s business: this
/// type talks to ``TerminalBackendSurface`` and hears back through
/// ``TerminalBackendEvents``, and names no emulator's types itself.
@MainActor
final class TerminalSession: NSObject, nonisolated ObservableObject, nonisolated Identifiable {
    nonisolated let id: UUID

    @Published var title: String
    @Published var workingDirectory: String?
    @Published var hasExited = false {
        didSet {
            if hasExited {
                cancelBackgroundSleep()
                TerminalOutputTriggers.shared.cancel(for: id)
                commandBookmarks.close()
                cancelNextCommandNotification()
                cancelPromptQueueDispatch()
                promptQueueBar.setPaneVisible(false)
                AgentAutomationMonitor.shared.unregister(self)
                NotificationCenter.default.post(name: TerminalBroadcastController.eligibilityDidChange, object: self)
            }
        }
    }
    @Published private(set) var commandLifecycle = TerminalCommandLifecycle()
    @Published private(set) var commandRecords: [TerminalCommandRecord] = []
    @Published var nextCommandNotification: TerminalNextCommandNotification?
    var nextCommandNotificationTask: Task<Void, Never>?
    var nextCommandNotificationReadID: UUID?
    var commandBookmarks = TerminalCommandBookmarks()
    var commandNavigation = TerminalCommandNavigation()
    private(set) var commandScrollPosition: TerminalScrollPosition?
    @Published private(set) var terminalCellSize: CGSize?
    @Published private(set) var remoteStatus: RemoteRelayStatus?
    @Published private(set) var activeTerminalProfileID: UUID?
    @Published private(set) var terminalProfileSelection = TerminalProfileSelection.automatic
    let launchTerminalProfileID: UUID?
    /// Recognized coding agent occupying this terminal, if any. The monitor
    /// reconciles foreground process identity with explicit lifecycle events.
    @Published var agentStatus: ZshellAgentStatus? {
        didSet {
            ZshellAutomationEventHub.shared.agentChanged(in: self, previous: oldValue)
            TerminalNotificationService.shared.agentChanged(in: self, previous: oldValue)
            if agentStatus?.phase != oldValue?.phase { AgentAutomationMonitor.shared.agentActivityChanged() }
        }
    }
    @Published private(set) var agentResume: AgentConversationIdentity?
    @Published var worktree: SessionWorktree?
    private(set) var agentConversationProcessID: pid_t?
    private(set) var agentConversationOwner: ZshellAgentProcessIdentity?
    var agentConversationHistoryID: UUID?
    var agentConversationResumeDeadline: Date?
    var agentConversationForkSource: AgentConversationIdentity?
    /// The native fork's provider process once observed. Its exit without a
    /// confirmed identity retires `agentConversationForkSource`.
    var agentConversationForkProcess: ZshellAgentProcessIdentity?
    var onAgentConversationChanged: ((TerminalSession, AgentConversationIdentity?) -> Void)?

    /// The emulator driving this session. Fixed for the session's lifetime —
    /// changing the setting only affects terminals opened afterwards.
    let backend: TerminalBackend
    let surface: any TerminalBackendSurface
    private(set) var backgroundSleepTimer: Timer?
    private(set) var isBackgroundSleeping = false
    var isReadOnly: Bool { surface.isReadOnly }
    var isBroadcastWritable: Bool {
        guard !hasExited, !isTerminating, !isReadOnly else { return false }
        if let remoteConnection {
            let status = remoteStatus ?? remoteConnection.status
            return status.state == .connected && status.activeClientID == remoteConnection.clientID.uuidString.lowercased()
        }
        return true
    }
    let reconnectedToPersistentPTY: Bool
    var persistentSessionID: UUID? { persistentPTY == nil ? nil : id }
    let remoteConnection: RemoteSessionConnection?
    let remotePasteTarget: RemotePasteTarget?
    let startupCommandForTemplate: [String]?
    let initializationCommandForTemplate: String?
    let overlayScrollbar = OverlayScrollbarView()
    /// Find-in-terminal state for this session's pane (⌘F).
    let find: TerminalFind
    var onExited: ((TerminalSession) -> Void)?

    /// Identity of the manager currently allowed to host this surface. Moving a
    /// tab updates it synchronously so stale parking/visible hosts in the source
    /// window cannot reparent the terminal after destination adoption.
    private(set) var hostManagerID: ObjectIdentifier?

    private static let persistedHistoryLineLimit = 500

    private let shellPath: String
    private var lastKnownWorkingDirectory: String
    private let launchDirectoryURL: URL?
    private let shellPidFileURL: URL?
    let supportsCommandTaskShellIntegration: Bool
    private var didAttachTerminalEvents = false
    private var cachedShellPid: pid_t?
    private var lastHistorySnapshot: String?
    private var clearedHistorySequence: UInt64?
    private(set) var isTerminating = false {
        didSet {
            if isTerminating != oldValue {
                NotificationCenter.default.post(name: TerminalBroadcastController.eligibilityDidChange, object: self)
            }
        }
    }
    private var lastRemoteBroadcastWritable: Bool?
    private var teardownTask: Task<Void, Never>?
    private let persistentPTY: PersistentPTY?
    private var preservesLaunchArtifacts = false
    private var didReleaseSessionResources = false
    private var commandExecutionStartedAtNanos: UInt64?
    private var bashInputPromptSequence: UInt64?
    /// Session-scoped material such as SSH askpass files must survive pane
    /// transfers, then be released only after the terminal process ends.
    private var retainedSessionResources: [AnyObject] = []
    private var remoteObservation: AnyCancellable?
    private var terminalProfileObservation: AnyCancellable?
    private var promptQueueSettingsObservation: AnyCancellable?
    private var lastTerminalProfileContext: TerminalProfileContext?
    var remoteAgentGeneration: UInt64?
    var acknowledgedRemoteAgentGeneration: UInt64?
    private var clipboardPasteTask: Task<Void, Never>?
    private var quickCommandController: QuickCommandInvocationWindowController?
    private var clipboardPasteGeneration: UInt64 = 0
    private var unsafePasteConfirmations: [ObjectIdentifier: (TerminalClipboardRequest, NSAlert)] = [:]
    let browserInputGate = BrowserAccessInputGate()
    /// Alternate-screen transcript paging must begin at the live prompt, never
    /// from text the user has scrolled back to inspect.
    var terminalIsAtLiveBottom = true
    let agentObservation = ZshellAgentObservationState()
    /// Typed-ahead prompts for this session (the ⌘⇧M pane-bottom bar).
    /// In-memory by design — see ``TerminalPromptQueue``.
    let promptQueue = TerminalPromptQueue()
    /// The queue's bar, session-owned like `overlayScrollbar` so its open
    /// state and contents survive a pane being parked and remounted.
    let promptQueueBar = PromptQueueBarView()
    /// Scheduled auto-dispatch for `promptQueue`. Scheduling and the
    /// readiness gate live in TerminalPromptQueue.swift.
    var promptQueueDispatchTask: Task<Void, Never>?
    var promptQueueDispatchGeneration: UInt64 = 0
    var promptQueueSentToken: UUID?

    init(
        initialDirectory: String? = nil,
        restoredHistory: String? = nil,
        commandArguments: [String]? = nil,
        restoredSessionID: UUID? = nil,
        environmentPath: String? = nil,
        launchSettings: TerminalLaunchSettings = .init(),
        initialTerminalProfile: TerminalProfile? = nil,
        additionalEnvironment: [String: String] = [:],
        agentResume: AgentConversationIdentity? = nil,
        agentFork: AgentConversationIdentity? = nil,
        worktree: SessionWorktree? = nil,
        worktreeSetup: SessionWorktreeSetup.Launch? = nil,
        isRestoredSession: Bool = false,
        allowsPersistence: Bool = true,
        explicitlyResumeConversation: Bool = false,
        remoteConnection: RemoteSessionConnection? = nil,
        remotePasteTarget: RemotePasteTarget? = nil,
        resolvesSSHAgent: Bool = false,
        usesConfiguredStartupCommand: Bool = true,
        usesConfiguredInitializationCommand: Bool = true
    ) {
        let restoredHistory = restoredHistory.map {
            TerminalHistorySerializer.upgradingLegacyBakedHistory(
                $0, themes: AlacrittyTheme.legacyHistoryPalettes()
            )
        }
        let sessionID = restoredSessionID ?? UUID()
        let existingPTY = remoteConnection == nil ? restoredSessionID.flatMap { PersistentPTY.reconnect(id: $0) } : nil
        let preserve =
            remoteConnection == nil && allowsPersistence
            && (AppSettings.shared.preserveTerminalSessions
                || AppSettings.shared.browserAccessEnabled && remotePasteTarget == nil || existingPTY != nil)
        let resumeLaunch =
            agentFork?.forkLaunch()
            ?? agentResume?.resumeLaunch(
                enabled: AppSettings.shared.aiEnabled
                    && (explicitlyResumeConversation || isRestoredSession && AppSettings.shared.resumeAgentConversations),
                hasLiveTerminal: existingPTY != nil
            )
        let directory = TerminalSessionDirectory.validatedOrHome(
            existingPTY?.workingDirectory ?? resumeLaunch?.workingDirectory ?? initialDirectory
        )
        let requestedCommand =
            resumeLaunch?.arguments
            ?? commandArguments.flatMap { $0.isEmpty ? nil : $0 }
            ?? (isRestoredSession || !usesConfiguredStartupCommand ? nil : Self.configuredStartupCommand())
        let initialProfile =
            initialTerminalProfile
            ?? (AppSettings.shared.automaticallyApplyTerminalProfiles
                && remoteConnection == nil && remotePasteTarget == nil
                ? TerminalProfile.firstMatch(
                    in: AppSettings.shared.terminalProfiles,
                    context: .init(
                        host: ProcessInfo.processInfo.hostName, user: NSUserName(), directory: directory,
                        program: requestedCommand?.first ?? Self.loginShell(), hostAlias: "localhost"
                    )) : nil)
        let launchSettings =
            remoteConnection == nil
            ? initialProfile?.applyingLaunchSettings(
                to: launchSettings, usesConfiguredInitializationCommand: usesConfiguredInitializationCommand
            ) ?? launchSettings : launchSettings
        let profileCommand = initialProfile.flatMap { profile -> [String]? in
            guard !isRestoredSession, usesConfiguredStartupCommand, commandArguments == nil, resumeLaunch == nil,
                case .success(let startup?) = TerminalStartupCommand.resolve(
                    program: profile.startupProgram, arguments: profile.startupArguments
                )
            else { return nil }
            return startup.argv
        }
        let directCommand =
            resumeLaunch?.arguments
            ?? commandArguments.flatMap { $0.isEmpty ? nil : $0 }
            ?? profileCommand ?? requestedCommand
        let shellPath = directCommand?.first ?? Self.loginShell()
        let usesBashIntegration =
            remoteConnection == nil && remotePasteTarget == nil
            && TerminalBashShellIntegration.interactiveArguments(directCommand ?? [shellPath])
        let initialAppearance = initialProfile?.appearance ?? TerminalProfileAppearance()
        launchTerminalProfileID = initialProfile?.id
        let backend = AppSettings.shared.terminalBackend
        let artifacts =
            existingPTY.map {
                let integration = $0.launchDirectoryURL?.appendingPathComponent(
                    usesBashIntegration ? "bash-integration" : "zsh-integration", isDirectory: true)
                return LaunchArtifacts(
                    directoryURL: $0.launchDirectoryURL, pidFileURL: nil,
                    replayFileURL: nil,
                    shellIntegrationDirectoryURL: integration.flatMap {
                        FileManager.default.fileExists(atPath: $0.path) ? $0 : nil
                    })
            }
            ?? Self.makeLaunchArtifacts(
                restoredHistory: restoredHistory,
                backend: backend,
                shellPath: directCommand == nil || usesBashIntegration ? shellPath : nil,
                persistentSessionID: preserve ? sessionID : nil
            )
        let launchScript = Self.makeLaunchScript(
            backend: backend,
            shellPath: shellPath,
            commandArguments: directCommand,
            initializationCommand: (directCommand == nil || usesBashIntegration) && !isRestoredSession
                ? launchSettings.initializationCommand : nil,
            pidFileURL: artifacts.pidFileURL,
            replayFileURL: artifacts.replayFileURL,
            shellIntegrationDirectoryURL: artifacts.shellIntegrationDirectoryURL,
            worktreeSetupScript: worktreeSetup.map { $0.script(claimIn: artifacts.directoryURL, quote: Self.shellQuote) },
            resumeLaunch: resumeLaunch,
            conversationFork: agentFork != nil,
            resumeFailed: AppSettings.shared.aiEnabled
                && (explicitlyResumeConversation || isRestoredSession && AppSettings.shared.resumeAgentConversations)
                && agentResume != nil && resumeLaunch == nil && existingPTY == nil
        )
        let script = resolvesSSHAgent ? SSHAgentEnvironment.shared.terminalLaunchScript(launchScript) : launchScript
        let launchEnvironment = additionalEnvironment.merging(
            resumeLaunch?.environment ?? [:], uniquingKeysWith: { _, saved in saved }
        )
        var environment = Self.surfaceEnvironment(
            pathOverride: environmentPath, configuredEnvironment: launchSettings.environment,
            sessionID: sessionID, additionalEnvironment: launchEnvironment,
            usesGitProxy: remoteConnection == nil
        )
        var canPersist =
            preserve && (existingPTY != nil || artifacts.directoryURL == PersistentCLIConnection.launchDirectory(for: sessionID))
        if canPersist {
            do {
                environment = try ZshellCLIService.shared.persistentTerminalEnvironment(
                    for: sessionID,
                    bindingToken: existingPTY?.bindingToken ?? UUID().uuidString + UUID().uuidString,
                    environment: environment
                )
            } catch {
                canPersist = false
                NSLog("zshell: could not prepare persistent terminal connection: \(error)")
            }
        }
        var launch = TerminalLaunch(
            program: "/bin/sh",
            arguments: ["-c", script],
            commandLine: Self.ghosttyCommandLine(for: script),
            interactiveShell: directCommand == nil || usesBashIntegration ? shellPath : nil,
            workingDirectory: directory,
            environment: environment,
            reportsLocalWorkingDirectory: remoteConnection == nil
        )
        var pty = existingPTY
        if pty == nil, canPersist {
            do {
                pty = try PersistentPTY.create(
                    id: sessionID, launch: launch,
                    launchDirectoryURL: artifacts.directoryURL,
                    theme: AlacrittyTheme.current(initialAppearance))
            } catch {
                ZshellCLIService.shared.revokeTerminal(id: sessionID)
                var fallback = Self.surfaceEnvironment(
                    pathOverride: environmentPath, configuredEnvironment: launchSettings.environment,
                    sessionID: sessionID, additionalEnvironment: launchEnvironment,
                    usesGitProxy: remoteConnection == nil
                )
                for key in ["ZSHELL_PERSISTENT_CONNECTION", "ZSHELL_PERSISTENT_TOKEN"] { fallback.removeValue(forKey: key) }
                launch = TerminalLaunch(
                    program: launch.program, arguments: launch.arguments, commandLine: launch.commandLine,
                    interactiveShell: launch.interactiveShell, workingDirectory: launch.workingDirectory,
                    environment: fallback
                )
                NSLog("zshell: could not start persistent PTY; starting a local shell: \(error)")
            }
        }

        id = sessionID
        self.shellPath = shellPath
        self.backend = backend
        persistentPTY = pty
        self.remoteConnection = remoteConnection
        self.remotePasteTarget = remotePasteTarget
        // Provider resume argv and SSH relay configuration carry live identities,
        // unlike the launch configuration a user chose for a fresh local shell.
        if let remoteConnection {
            startupCommandForTemplate = isRestoredSession ? nil : remoteConnection.command
            initializationCommandForTemplate = isRestoredSession ? nil : remoteConnection.initializationCommand
        } else {
            startupCommandForTemplate =
                agentResume == nil && agentFork == nil && remotePasteTarget == nil
                    && !isRestoredSession ? directCommand : nil
            initializationCommandForTemplate =
                directCommand == nil && !isRestoredSession
                ? launchSettings.initializationCommand : nil
        }
        reconnectedToPersistentPTY = existingPTY != nil
        cachedShellPid = pty?.shellPID
        lastKnownWorkingDirectory = directory
        launchDirectoryURL = artifacts.directoryURL
        shellPidFileURL = artifacts.pidFileURL
        supportsCommandTaskShellIntegration =
            (directCommand == nil || usesBashIntegration)
            && artifacts.shellIntegrationDirectoryURL != nil
        title = (shellPath as NSString).lastPathComponent
        agentStatus = nil
        self.agentResume = agentResume
        agentConversationForkSource = agentFork
        if let remoteConnection {
            title = remoteConnection.host.name + ":" + (remoteConnection.projectDirectory as NSString).lastPathComponent
            workingDirectory = URL(fileURLWithPath: remoteConnection.projectDirectory).absoluteString
        }
        self.worktree = worktree

        let surface = Self.makeSurface(backend: backend, launch: pty?.relayLaunch(from: launch) ?? launch)
        self.surface = surface
        find = TerminalFind(surface: surface)
        lastHistorySnapshot = restoredHistory
        super.init()

        surface.profileAppearance = initialAppearance
        activeTerminalProfileID = initialProfile?.id
        surface.splitTarget.profileMenuTarget.session = self
        terminalProfileObservation = Publishers.CombineLatest(
            AppSettings.shared.$terminalProfiles,
            AppSettings.shared.$automaticallyApplyTerminalProfiles.removeDuplicates()
        )
        .dropFirst().receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.lastTerminalProfileContext = nil
            self?.refreshTerminalProfile()
        }

        remoteObservation = remoteConnection?.$status.sink { [weak self, weak remoteConnection] status in
            self?.remoteStatus = status
            self?.acceptRemoteAgentStatus(status)
            if let self { TerminalNotificationService.shared.remoteChanged(in: self, status: status) }
            self?.refreshTerminalProfile()
            if status.state != .connected || status.activeClientID != remoteConnection?.clientID.uuidString.lowercased() {
                self?.cancelClipboardPaste()
            }
            let remoteWritable = status.state == .connected && status.activeClientID == remoteConnection?.clientID.uuidString.lowercased()
            if let self, self.lastRemoteBroadcastWritable != remoteWritable {
                self.lastRemoteBroadcastWritable = remoteWritable
                NotificationCenter.default.post(name: TerminalBroadcastController.eligibilityDidChange, object: self)
            }
        }

        surface.events = self
        didAttachTerminalEvents = true
        configureQuickCommandMenu()
        installOverlayScrollbar()
        promptQueueBar.attach(queue: promptQueue, session: self)
        promptQueueSettingsObservation = Publishers.CombineLatest(
            AppSettings.shared.$promptQueueEnabled.removeDuplicates(),
            AppSettings.shared.$promptQueueAutoDispatch.removeDuplicates()
        ).dropFirst().sink { [weak self] enabled, _ in
            self?.cancelPromptQueueDispatch()
            if !enabled { self?.promptQueue.dismiss() }
        }
        applyTheme()
        if resumeLaunch != nil, let identity = agentResume,
            let kind = ZshellAgentKind(rawValue: identity.provider.rawValue)
        {
            declareAutomationAgent(alias: identity.alias ?? kind.rawValue, kind: kind)
        }
        if remoteConnection == nil { AgentAutomationMonitor.shared.register(self) }
        pty?.startMonitoring()
    }

    @discardableResult
    func recordAgentConversation(_ identity: AgentConversationIdentity?, processID: pid_t?) -> Bool {
        if let source = agentConversationForkSource, let identity {
            guard source.acceptsFork(identity) else {
                // A provider is alive while it reports, so its exit is observable.
                if agentConversationForkProcess == nil {
                    agentConversationForkProcess = processID.flatMap(ZshellAgentProcessIdentity.init(pid:))
                }
                return false
            }
            agentConversationForkSource = nil
            agentConversationForkProcess = nil
        }
        agentConversationProcessID = processID
        agentConversationOwner = processID.flatMap(ZshellAgentProcessIdentity.init(pid:))
        agentConversationResumeDeadline = nil
        if agentResume != identity { agentResume = identity }
        onAgentConversationChanged?(self, identity)
        return true
    }

    deinit {
        backgroundSleepTimer?.invalidate()
        clipboardPasteTask?.cancel()
        nextCommandNotificationTask?.cancel()
        if let launchDirectoryURL { TerminalNextCommandNotificationRequest.clear(in: launchDirectoryURL) }
        if !preservesLaunchArtifacts, let launchDirectoryURL {
            try? FileManager.default.removeItem(at: launchDirectoryURL)
        }
    }

    /// `makeSurface` returns nil only for a backend this build has no surface
    /// for, and `AppSettings` refuses to store one — so this is belt and
    /// braces, preferring a working terminal over an empty pane.
    private static func makeSurface(
        backend: TerminalBackend, launch: TerminalLaunch
    ) -> any TerminalBackendSurface {
        if let surface = backend.makeSurface(launch: launch) { return surface }
        NSLog("zshell: no surface for terminal backend \(backend.rawValue)")
        return ZshellTerminalView(launch: launch)
    }

    private func installOverlayScrollbar() {
        overlayScrollbar.alphaValue = 0
        overlayScrollbar.onScroll = { [weak self] position in
            self?.surface.scroll(toFraction: position)
        }
    }

    /// Changes which window may host this session without restarting or
    /// replacing its backend surface.
    func transferHost(to manager: TerminalManager) {
        if hostManagerID != ObjectIdentifier(manager) { cancelClipboardPaste() }
        hostManagerID = ObjectIdentifier(manager)
    }

    func belongs(to manager: TerminalManager) -> Bool {
        hostManagerID == ObjectIdentifier(manager)
    }

    func retainForSessionLifetime(_ resource: AnyObject) {
        retainedSessionResources.append(resource)
    }

    /// Context-menu actions retain the terminal they came from, even if another
    /// Zshell window becomes key while the menu is open.
    private func configureQuickCommandMenu() {
        surface.splitTarget.onInsertQuickCommand = { [weak self] preset in
            self?.invokeQuickCommand(preset, run: false)
        }
        surface.splitTarget.onRunQuickCommand = { [weak self] preset in
            self?.invokeQuickCommand(preset, run: true)
        }
        surface.splitTarget.onManageQuickCommands = { [weak self] in
            guard let self else { return }
            QuickCommandEditor.show(relativeTo: self.surface.window)
        }
    }

    private func invokeQuickCommand(_ preset: QuickCommandPreset, run: Bool) {
        guard AppSettings.shared.isCommandEnabled(.quickCommands), !isTerminating, !hasExited, !isReadOnly, preset.isValid else { return }
        guard !preset.parameters.isEmpty else {
            if sendCommand(preset.command), run { sendEnter() }
            return
        }
        guard let window = surface.window, window.attachedSheet == nil else { return }
        let controller = QuickCommandInvocationWindowController(preset: preset, session: self, run: run)
        controller.onClose = { [weak self] in self?.quickCommandController = nil }
        quickCommandController = controller
        controller.present(relativeTo: window)
    }

    /// Reconfigures the surface in place when appearance or terminal settings
    /// change. The main window owns overall opacity; with blur, the terminal
    /// palette tints the material instead of exposing its unthemed gray fill.
    func applyTheme(backgroundOpacity: CGFloat? = nil) {
        let settings = AppSettings.shared
        surface.setBackgroundOpacity(
            backgroundOpacity
                ?? (settings.isTerminalBackgroundBlurActive
                    ? CGFloat(settings.effectiveTerminalBackgroundOpacity) : 1)
        )
        applyProfileAppearance()
    }

    /// Profile switches keep the opacity the hosting window last applied: a
    /// translucent Quick Terminal must not fall back to the main window's value.
    private func applyProfileAppearance() {
        surface.applyAppearance()
        persistentPTY?.updateTheme(AlacrittyTheme.current(surface.profileAppearance))
    }

    func selectTerminalProfile(_ selection: TerminalProfileSelection) {
        terminalProfileSelection = selection
        lastTerminalProfileContext = nil
        refreshTerminalProfile()
    }

    func refreshTerminalProfile() {
        guard !hasExited, !isTerminating else { return }
        let profiles = AppSettings.shared.terminalProfiles
        if profiles.isEmpty && activeTerminalProfileID == nil { return }
        let profile: TerminalProfile?
        switch terminalProfileSelection {
        case .automatic:
            if AppSettings.shared.automaticallyApplyTerminalProfiles {
                let context = terminalProfileContext
                guard context != lastTerminalProfileContext else { return }
                lastTerminalProfileContext = context
                profile = TerminalProfile.firstMatch(in: profiles, context: context)
            } else {
                profile = nil
            }
        case .original:
            profile = nil
        case .profile(let id):
            profile = profiles.first { $0.id == id }
        }
        if activeTerminalProfileID != profile?.id { activeTerminalProfileID = profile?.id }
        let appearance = profile?.appearance ?? TerminalProfileAppearance()
        guard surface.profileAppearance != appearance else { return }
        surface.profileAppearance = appearance
        applyProfileAppearance()
    }

    /// Stops the whole PTY job before releasing the surface. The backend's
    /// teardown owns the final reap; sending HUP first gives shells the same
    /// close signal they received before the backend migration.
    func terminate() {
        guard !isTerminating, !hasExited || persistentPTY != nil else { return }
        cancelBackgroundSleep()
        TerminalOutputTriggers.shared.cancel(for: id)
        cancelNextCommandNotification()
        cancelPromptQueueDispatch()
        quickCommandController?.dismiss()
        TerminalNotificationService.shared.terminalClosed(self)
        isTerminating = true
        remoteConnection?.stopMonitoring()
        persistentPTY?.terminate()
        beginTeardown(processAlive: true, notifyExit: false)
    }

    func waitUntilStarted() async -> Bool {
        for _ in 0 ..< 50 {
            if hasExited || isTerminating { return false }
            if let pid = shellPid, Darwin.kill(pid, 0) == 0 {
                // The launch shim writes its PID before exec; let immediate
                // failures reach the backend before reporting a live session.
                try? await Task.sleep(for: .milliseconds(100))
                return !hasExited && !isTerminating && Darwin.kill(pid, 0) == 0
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func waitUntilTerminated() async -> Bool {
        for _ in 0 ..< 50 {
            if hasExited, shellPid.map({ Darwin.kill($0, 0) != 0 && errno == ESRCH }) ?? true { return true }
            try? await Task.sleep(for: .milliseconds(40))
        }
        return hasExited && (shellPid.map { Darwin.kill($0, 0) != 0 && errno == ESRCH } ?? true)
    }

    func waitForTeardown() async {
        await teardownTask?.value
    }

    /// On quit the renderer and relay may go away while the daemon keeps the
    /// real PTY and its startup files. Closing a pane still calls terminate().
    func prepareForApplicationQuit(preserve: Bool) {
        guard !isTerminating else { return }
        cancelBackgroundSleep()
        TerminalOutputTriggers.shared.cancel(for: id)
        cancelNextCommandNotification()
        commandBookmarks.close()
        cancelPromptQueueDispatch()
        quickCommandController?.dismiss()
        promptQueueBar.setPaneVisible(false)
        AgentAutomationMonitor.shared.unregister(self)
        if let remoteConnection {
            remoteConnection.detach()
            terminate()
            return
        }
        if preserve, let persistentPTY {
            isTerminating = true
            preservesLaunchArtifacts = true
            persistentPTY.stopMonitoring()
            surface.events = nil
            surface.setSurfaceVisible(false)
            surface.detach()
            ZshellCLIService.shared.revokeTerminal(id: id)
        } else {
            terminate()
        }
    }

    /// Keeps the session and surface alive until the child has either exited
    /// or been force-stopped. Detaching first can make a backend wait
    /// synchronously for a process that ignored SIGHUP.
    private func beginTeardown(processAlive: Bool, notifyExit: Bool) {
        cancelNextCommandNotification()
        AgentAutomationMonitor.shared.unregister(self)
        TerminalNotificationService.shared.terminalClosed(self)
        recordAgentConversation(nil, processID: nil)
        releaseSessionResources()

        // A backend can close its PTY before the delayed kill; its raw file
        // descriptor may already belong to a newly opened terminal by then.
        let processes =
            processAlive && persistentPTY == nil
            ? PTYSessionProcesses(root: shellPid, foreground: surface.foregroundPid) : nil
        processes?.signal(SIGHUP)

        teardownTask = Task { @MainActor [self] in
            if processAlive, persistentPTY == nil {
                // Give well-behaved shells a moment to unwind, then guarantee
                // surface teardown cannot wait indefinitely.
                try? await Task.sleep(for: .milliseconds(120))
                processes?.refreshing().signal(SIGKILL)
            } else {
                // Avoid freeing the surface reentrantly from the backend's
                // process-close callback.
                await Task.yield()
            }
            surface.detach()
            hasExited = true
            clearAutomationAgentStatus()
            removeLaunchArtifacts()
            if notifyExit { onExited?(self) }
            teardownTask = nil
        }
    }

    private func removeLaunchArtifacts() {
        ZshellCLIService.shared.revokeTerminal(id: id)
        retainedSessionResources.removeAll()
        guard let launchDirectoryURL else { return }
        try? FileManager.default.removeItem(at: launchDirectoryURL)
    }

    /// Idempotently releases observers, active command tasks, retained
    /// resources, and PaneView-owned callbacks. Call before `surface.detach()`
    /// so command tasks can still read viewport output, and on natural exits
    /// so parked surfaces cannot retain the session in a cycle.
    private func releaseSessionResources() {
        guard !didReleaseSessionResources else { return }
        didReleaseSessionResources = true
        commandBookmarks.close()
        cancelPromptQueueDispatch()
        promptQueueBar.setPaneVisible(false)
        terminalProfileObservation = nil
        promptQueueSettingsObservation = nil
        surface.splitTarget.profileMenuTarget.session = nil
        cancelClipboardPaste()
        AgentTurnReviewStore.shared.abort(sessionID: id)
        TerminalCommandTaskStore.shared.terminalClosed(in: self)
        // TerminalHostView normally clears these while dismantling, but close
        // teardown and parked natural exits must not depend on a later SwiftUI
        // reconciliation pass. These callbacks originate on PaneView and
        // capture this session.
        surface.setSurfaceVisible(false)
        surface.onBecomeFirstResponder = nil
        surface.splitTarget.onSplit = nil
        surface.splitTarget.onNewBrowserTab = nil
        surface.splitTarget.onNewBrowserPane = nil
        surface.splitTarget.onNewFileTab = nil
        surface.splitTarget.onNewFilePane = nil
        surface.splitTarget.onInsertQuickCommand = nil
        surface.splitTarget.onRunQuickCommand = nil
        surface.splitTarget.onManageQuickCommands = nil
        retainedSessionResources.removeAll()
    }

    /// Short label for the sidebar: the tail of the current directory, if known.
    var directoryLabel: String? {
        guard let dir = workingDirectory else { return nil }
        let path = URL(string: dir)?.path ?? dir
        let tail = (path as NSString).lastPathComponent
        return tail.isEmpty ? nil : tail
    }

    /// Best-effort live shell directory: OSC 7 first, kernel process metadata
    /// second. Retain the last kernel observation after the shell exits.
    var currentDirectoryPath: String {
        if let dir = workingDirectory {
            if let url = URL(string: dir), url.isFileURL { return url.path }
            if dir.hasPrefix("/") { return dir }
        }
        if let remoteConnection { return remoteConnection.projectDirectory }
        if !hasExited, let shellPid, let path = processWorkingDirectory(pid: shellPid) {
            if let persistentPTY { persistentPTY.workingDirectory = path } else { lastKnownWorkingDirectory = path }
            return path
        }
        return persistentPTY?.workingDirectory ?? lastKnownWorkingDirectory
    }

    /// Working directory of the terminal's foreground job, when that job is
    /// something other than the shell itself. Coding agents change their own
    /// process directory when they move to another checkout — Claude Code's
    /// worktree switch is a `chdir` inside the running `claude` process — and
    /// the shell never moves, so no OSC 7 arrives and `currentDirectoryPath`
    /// keeps describing the old tree. This is deliberately a separate fact:
    /// `currentDirectoryPath` must stay true to the shell.
    var foregroundDirectoryPath: String? {
        guard remoteConnection == nil else { return nil }
        guard let foreground = surface.foregroundPid, foreground > 0,
            foreground != shellPid
        else { return nil }
        return processWorkingDirectory(pid: foreground)
    }

    @discardableResult
    func sendCommand(_ text: String, asPaste: Bool = false) -> Bool {
        guard !isReadOnly else { return false }
        agentObservation.pendingInterrupt = nil
        remoteConnection?.takeControl()
        if asPaste { return surface.sendPaste(text) }
        return surface.sendText(text)
    }

    /// Reserve the exact submitted line until the shell acknowledges its
    /// acceptance and subsequent empty prompt, including parked panes.
    func reservePromptQueueSend(for command: String) -> Bool {
        guard !isTerminating, canSendQueuedPrompt,
            let launchDirectoryURL, let shellPID = shellPid
        else { return false }
        let token = UUID()
        let request = "\(shellPID)\n\(token.uuidString)\n\(command)\n"
        do {
            try Data(request.utf8).write(
                to: launchDirectoryURL.appendingPathComponent("prompt-queue.request"),
                options: .atomic
            )
        } catch { return false }
        promptQueueSentToken = token
        return true
    }

    var promptQueueCompletedToken: UUID? {
        guard let launchDirectoryURL, let shellPID = shellPid,
            let value = try? String(
                contentsOf: launchDirectoryURL.appendingPathComponent("prompt-queue.completed"),
                encoding: .utf8
            )
        else { return nil }
        let fields = value.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, pid_t(fields[0]) == shellPID else { return nil }
        return UUID(uuidString: String(fields[1]))
    }

    @discardableResult
    func sendEnter() -> Bool {
        guard !isReadOnly else { return false }
        agentObservation.pendingInterrupt = nil
        remoteConnection?.takeControl()
        return surface.sendEnter()
    }

    func terminalDidBecomeFocused() {
        remoteConnection?.takeControl()
        acknowledgeRemoteAgent()
    }

    /// Clears the emulator's visible screen and scrollback, then asks the
    /// foreground shell to repaint its prompt at the top.
    func clear() {
        // A pending foreground PID query must not restore the pre-clear capture.
        clearedHistorySequence = commandLifecycle.completionSequence
        lastHistorySnapshot = nil
        commandBookmarks.clear()
        surface.clearScreen()
    }

    /// Styled VT snapshot used by the existing sidecar history store. A
    /// scrollback/PID heuristic keeps a full-screen alternate buffer from
    /// replacing the last saved shell scrollback in normal shell/TUI use.
    func serializedHistory(captureLive: Bool) -> String? {
        guard remoteConnection == nil else { return nil }
        guard AppSettings.shared.restoreTerminalHistory else { return nil }
        guard captureLive else { return lastHistorySnapshot }

        return TerminalHistorySerializer.liveHistorySnapshot(
            &lastHistorySnapshot,
            from: surface,
            shellPID: shellPid,
            foregroundPID: surface.foregroundPid,
            maxLines: Self.persistedHistoryLineLimit
        )
    }

    /// The finished-command marker arrives after the shell has restored the
    /// primary screen. Refreshing here keeps that output when a later TUI
    /// hides the grid that quit is allowed to export.
    ///
    /// A persistent session's surface pid is the last 350 ms daemon poll, so
    /// the command that just exited can still look like the foreground
    /// process. Capture this completion's screen before querying the daemon
    /// off the main thread. Its reply only authorizes that immutable capture;
    /// reading the surface afterwards could capture the next command's TUI.
    private func refreshHistoryAfterCommandFinished() {
        guard remoteConnection == nil else { return }
        guard AppSettings.shared.restoreTerminalHistory else { return }
        guard let persistentPTY else {
            refreshFinishedCommandSnapshot(foregroundPID: surface.foregroundPid)
            return
        }
        let capture = TerminalHistorySerializer.capture(
            from: surface, maxLines: Self.persistedHistoryLineLimit
        )
        guard case .captured = capture else { return }
        let shellPID = shellPid
        let generation = commandLifecycle.completionSequence
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fresh = persistentPTY.fetchForegroundPID()
            Task { @MainActor [weak self] in
                guard let self, !self.hasExited, !self.isTerminating,
                    AppSettings.shared.restoreTerminalHistory,
                    self.commandLifecycle.phase != .executing,
                    self.commandLifecycle.completionSequence == generation,
                    self.clearedHistorySequence != generation
                else { return }
                TerminalHistorySerializer.storeFinishedCommandCapture(
                    capture, into: &self.lastHistorySnapshot,
                    shellPID: shellPID, foregroundPID: fresh
                )
            }
        }
    }

    private func refreshFinishedCommandSnapshot(foregroundPID: pid_t?) {
        TerminalHistorySerializer.refreshSnapshotAfterCommandFinished(
            &lastHistorySnapshot,
            from: surface,
            shellPID: shellPid,
            foregroundPID: foregroundPID,
            maxLines: Self.persistedHistoryLineLimit
        )
    }

    var shellName: String {
        (shellPath as NSString).lastPathComponent
    }

    /// Persisted PTY adoption must preserve this directory along with the
    /// shell's original launch artifacts; a new directory cannot identify a
    /// command already running in that shell.
    var commandTaskDirectoryURL: URL? {
        guard supportsCommandTaskShellIntegration else { return nil }
        return launchDirectoryURL?.appendingPathComponent("command-tasks", isDirectory: true)
    }

    static var canLaunchCommandTaskShell: Bool {
        if let startup = configuredStartupCommand() {
            return TerminalBashShellIntegration.interactiveArguments(startup)
        }
        return ["zsh", "bash"].contains((loginShell() as NSString).lastPathComponent)
    }

    static var commandTaskStartupArguments: [String]? {
        configuredStartupCommand().flatMap { TerminalBashShellIntegration.interactiveArguments($0) ? $0 : nil }
    }

    /// PID of the root terminal process. The launch shim records its own PID
    /// before `exec`, so this remains stable while a shell's foreground PID
    /// moves to child jobs and back.
    var shellPid: pid_t? {
        if let cachedShellPid, cachedShellPid > 0 { return cachedShellPid }
        guard !hasExited, let shellPidFileURL,
            let text = try? String(contentsOf: shellPidFileURL, encoding: .utf8),
            let value = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)),
            value > 0
        else { return nil }
        cachedShellPid = value
        return value
    }

    // MARK: - Launch

    private static func surfaceEnvironment(
        pathOverride: String?,
        configuredEnvironment: [String: String],
        sessionID: UUID,
        additionalEnvironment: [String: String],
        usesGitProxy: Bool
    ) -> [String: String] {
        var environment = [
            "TERM": AppSettings.shared.terminalTerm,
            "COLORTERM": "truecolor",
        ]
        environment.merge(
            ZshellCLIService.shared.terminalEnvironment(for: sessionID),
            uniquingKeysWith: { _, cliValue in cliValue }
        )
        environment.merge(
            configuredEnvironment.filter {
                !TerminalLaunchSettings.isProtectedEnvironmentVariable($0.key)
            },
            uniquingKeysWith: { _, configuredValue in configuredValue }
        )
        if let pathOverride, !pathOverride.isEmpty {
            environment["PATH"] = pathOverride
        }
        environment.merge(
            additionalEnvironment.filter {
                $0.key != "TERM" || TerminalLaunchSettings.isValidTermName($0.value)
            },
            uniquingKeysWith: { _, additionalValue in
                additionalValue
            })
        // A remote shell resolves the proxy's loopback address on its own host,
        // so only local shells inherit the Settings proxy, and only for Git.
        if usesGitProxy {
            environment.merge(
                GitProxy.terminalEnvironment(
                    inheriting: ProcessInfo.processInfo.environment
                        .merging(environment, uniquingKeysWith: { _, launchValue in launchValue })),
                uniquingKeysWith: { _, proxyValue in proxyValue }
            )
        }
        // Locale belongs to the user's shell environment. Zshell's app language
        // must never synthesize or override LANG/LC_* for terminal processes.
        return environment
    }

    private struct LaunchArtifacts {
        let directoryURL: URL?
        let pidFileURL: URL?
        let replayFileURL: URL?
        let shellIntegrationDirectoryURL: URL?
    }

    private static func makeLaunchArtifacts(
        restoredHistory: String?,
        backend: TerminalBackend,
        shellPath: String?,
        persistentSessionID: UUID? = nil
    ) -> LaunchArtifacts {
        let fileManager = FileManager.default
        let directory =
            persistentSessionID.map(PersistentCLIConnection.launchDirectory(for:))
            ?? fileManager.temporaryDirectory.appendingPathComponent("zshell-terminal-\(UUID().uuidString)", isDirectory: true)
        var createdDirectory = false
        do {
            if let persistentSessionID {
                try PersistentCLIConnection.prepare(for: persistentSessionID)
                if fileManager.fileExists(atPath: directory.path) {
                    // A reboot can leave launch files behind. A failed reconnect alone
                    // does not prove the old shell is gone (the daemon may be busy).
                    try PersistentCLIConnection.verifyPrivateDirectory(directory)
                    try PTYMuxCommandLine.startDaemonIfNeeded()
                    let response = try PTYMuxCommandLine.exchange(method: "list", timeout: 0.2)
                    guard let sessions = response.result?.arrayValue,
                        !sessions.contains(where: {
                            $0.objectValue?["id"]?.stringValue == persistentSessionID.uuidString
                                && $0.objectValue?["running"]?.boolValue == true
                        })
                    else { throw CocoaError(.fileWriteFileExists) }
                    try fileManager.removeItem(at: directory)
                }
            }
            try fileManager.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            createdDirectory = true
            let pidFile = directory.appendingPathComponent("shell.pid")
            var replayFile: URL?
            if AppSettings.shared.restoreTerminalHistory,
                let restoredHistory,
                !restoredHistory.isEmpty
            {
                let file = directory.appendingPathComponent("history.vt")
                let separator = restoredHistory.hasSuffix("\n") ? "" : "\r\n"
                let contents =
                    restoredHistory + separator
                    + TerminalHistorySerializer.restoredBanner() + "\r\n"
                try Data(contents.utf8).write(to: file, options: .atomic)
                try fileManager.setAttributes(
                    [.posixPermissions: 0o600], ofItemAtPath: file.path
                )
                replayFile = file
            }
            let shellIntegrationDirectory = try makeShellIntegrationArtifacts(
                in: directory,
                shellPath: shellPath
            )
            return LaunchArtifacts(
                directoryURL: directory,
                pidFileURL: pidFile,
                replayFileURL: replayFile,
                shellIntegrationDirectoryURL: shellIntegrationDirectory
            )
        } catch {
            if createdDirectory { try? fileManager.removeItem(at: directory) }
            NSLog("zshell: failed to prepare terminal launch files: \(error)")
            if persistentSessionID != nil {
                return makeLaunchArtifacts(restoredHistory: restoredHistory, backend: backend, shellPath: shellPath)
            }
            return LaunchArtifacts(
                directoryURL: nil,
                pidFileURL: nil,
                replayFileURL: nil,
                shellIntegrationDirectoryURL: nil
            )
        }
    }

    /// The `sh` script every pane starts with: record the process PID, replay
    /// any restored scrollback, advertise the emulator, then become either the
    /// requested argv or the user's login shell.
    private static func makeLaunchScript(
        backend: TerminalBackend,
        shellPath: String,
        commandArguments: [String]?,
        initializationCommand: String?,
        pidFileURL: URL?,
        replayFileURL: URL?,
        shellIntegrationDirectoryURL: URL?,
        worktreeSetupScript: String? = nil,
        resumeLaunch: AgentConversationIdentity.ResumeLaunch? = nil,
        conversationFork: Bool = false,
        resumeFailed: Bool = false
    ) -> String {
        var commands: [String] = []
        if let pidFileURL {
            // The PID file is the only thing this script creates, so the
            // tightened mask stays inside a subshell: `umask` outlives the
            // `exec` below, and a terminal that leaves the user's shell at 077
            // silently makes every file they create private. `$$` keeps
            // expanding to this shell's PID inside the subshell — the same PID
            // `exec` hands to the shell itself.
            commands.append(
                "(umask 077; printf '%s\\n' \"$$\" > \(shellQuote(pidFileURL.path)))"
            )
        }
        if let replayFileURL {
            let path = shellQuote(replayFileURL.path)
            commands.append("if [ -r \(path) ]; then /bin/cat \(path); /bin/rm -f \(path); fi")
        }
        let resumeFailure =
            conversationFork
            ? String(localized: "Could not fork the recorded agent conversation. Check the provider’s output above.")
            : String(localized: "Could not resume the recorded agent conversation. Opening a new shell.")
        if resumeFailed {
            commands.append("printf '%s\\n' \(shellQuote(resumeFailure)) >&2")
        }
        // ZSHELL_TERM exposes the actual surface. TERM_PROGRAM remains a
        // capability hint so tools select protocols Zshell can actually render.
        commands.append("export ZSHELL_TERM=\(shellQuote(backend.environmentName))")
        let termProgram = backend.termProgram
        commands.append("export TERM_PROGRAM=\(shellQuote(termProgram.name))")
        if !termProgram.version.isEmpty {
            commands.append(
                "export TERM_PROGRAM_VERSION=\(shellQuote(termProgram.version))"
            )
        } else {
            commands.append("unset TERM_PROGRAM_VERSION")
        }
        if let worktreeSetupScript {
            commands.append(worktreeSetupScript)
        }
        if let shellIntegrationDirectoryURL,
            (shellPath as NSString).lastPathComponent == "bash"
        {
            commands.append(
                TerminalBashShellIntegration.bootstrap(
                    in: shellIntegrationDirectoryURL.deletingLastPathComponent(),
                    initialization: initializationCommand))
            let argv = (commandArguments ?? [shellPath, "-l"]).map(shellQuote).joined(separator: " ")
            commands.append("exec \(argv)")
        } else if let commandArguments {
            let argv = commandArguments.map(shellQuote).joined(separator: " ")
            // `env` resolves argv[0] against the caller's PATH. Every argument
            // is quoted independently, so no command text is reparsed or
            // expanded by the launch shim.
            if let resumeLaunch {
                // User CLI paths often come from interactive dotfiles, not
                // the GUI's PATH. Reapply the original profile after dotfiles.
                let resumeShell = Self.loginShell()
                var variables = resumeLaunch.configurationVariables
                if conversationFork, commandArguments[0] == "codex" { variables.insert("CODEX_THREAD_ID") }
                let unset = variables.subtracting(resumeLaunch.environment.keys)
                    .sorted().map { "-u \(shellQuote($0))" }.joined(separator: " ")
                let environment = resumeLaunch.environment.sorted { $0.key < $1.key }
                    .map { shellQuote("\($0.key)=\($0.value)") }.joined(separator: " ")
                let fallback = "printf '%s\\n' \(shellQuote(resumeFailure)) >&2; exec \(shellQuote(resumeShell)) -l"
                let invocation = "/usr/bin/env \(unset) -- \(environment) \(argv)"
                // Keep failed native forks visible; a failed CLI must not close
                // the new pane or make it look like the source was resumed.
                // The wrapper outlives the provider, so job control makes the
                // provider the terminal's foreground process group: pane state
                // reads the agent, and ^C stops only the agent. TSTP stays
                // ignored because nothing can resume a stopped agent here.
                let run =
                    conversationFork
                    ? "set -m; trap '' TSTP; \(invocation); result=$?; trap - TSTP; set +m; if [ \"$result\" -ne 0 ]; then printf '%s\\n' \(shellQuote(resumeFailure)) >&2; fi; exec \(shellQuote(resumeShell)) -l"
                    : "exec \(invocation)"
                let restore =
                    "if command -v \(shellQuote(commandArguments[0])) >/dev/null 2>&1 "
                    + "&& cd \(shellQuote(resumeLaunch.workingDirectory)); then "
                    + "\(run); else \(fallback); fi"
                commands.append("if [ -n \"$ZSHELL_ORIGINAL_ZDOTDIR\" ]; then export ZDOTDIR=\"$ZSHELL_ORIGINAL_ZDOTDIR\"; fi")
                commands.append("unset ZSHELL_INIT_COMMAND")
                // /bin/sh may be zsh, which never hands its `set -m` job the
                // terminal, or dash, which dies with the agent on ^C.
                let wrapper = conversationFork ? "/bin/bash" : "/bin/sh"
                commands.append("exec \(shellQuote(resumeShell)) -l -i -c \(shellQuote("exec \(wrapper) -c \(shellQuote(restore))"))")
            } else {
                commands.append("exec /usr/bin/env -- \(argv)")
            }
        } else {
            let initialization = initializationCommand?.trimmingCharacters(
                in: .whitespacesAndNewlines
            )
            let command = initialization.flatMap { $0.isEmpty ? nil : $0 }
            if let shellIntegrationDirectoryURL {
                let path = shellQuote(shellIntegrationDirectoryURL.path)
                commands.append(
                    "ZSHELL_ORIGINAL_ZDOTDIR=\"${ZDOTDIR:-$HOME}\"; "
                        + "export ZSHELL_ORIGINAL_ZDOTDIR; "
                        + "export ZDOTDIR=\(path); "
                        + "export ZSHELL_INIT_COMMAND=\(shellQuote(command ?? "")); "
                        + "exec \(shellQuote(shellPath)) -l"
                )
            } else if let command {
                commands.append(
                    "exec \(shellQuote(shellPath)) -l -c "
                        + shellQuote(initializationScript(command: command, shellPath: shellPath))
                )
            } else {
                commands.append("exec \(shellQuote(shellPath)) -l")
            }
        }
        // Ghostty's macOS launcher prepends `exec -l` to a shell command.
        // Keeping the setup as one compound command means `exec -l` does not
        // stop after the first shell builtin.
        return commands.joined(separator: "; ")
    }

    /// Zshell launches panes through `/bin/sh -c`, so the proxy preserves the
    /// user's regular zsh startup files and adds the OSC prompt markers both
    /// terminal backends use for prompt-local mouse editing. It lives in the
    /// session's 0700 temp directory.
    private static func makeShellIntegrationArtifacts(
        in directory: URL,
        shellPath: String?
    ) throws -> URL? {
        guard let shellPath else { return nil }
        if (shellPath as NSString).lastPathComponent == "bash" {
            return try TerminalBashShellIntegration.makeArtifacts(in: directory)
        }
        guard (shellPath as NSString).lastPathComponent == "zsh" else { return nil }

        let integrationDirectory =
            directory
            .appendingPathComponent("zsh-integration", isDirectory: true)
        try FileManager.default.createDirectory(
            at: integrationDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        let integrationDirectoryPath = shellQuote(integrationDirectory.path)
        let stateDirectoryPath = shellQuote(directory.path)
        let selectionStatePath = shellQuote(directory.appendingPathComponent("prompt-selection.pid").path)
        let promptQueueStatePath = shellQuote(directory.appendingPathComponent("prompt-queue.pid").path)
        let promptQueueRequestPath = shellQuote(directory.appendingPathComponent("prompt-queue.request").path)
        let promptQueueCompletedPath = shellQuote(directory.appendingPathComponent("prompt-queue.completed").path)
        var files = [
            ".zshenv": """
            # ZLE displays queued input itself. Kernel echo during slow startup
            # leaves duplicate text and a partial-line marker above the prompt.
            if [[ -o interactive && -t 0 ]] && /bin/stty -echo; then
              _zshell_startup_echo_suppressed=1
            fi
            [[ -r \"$ZSHELL_ORIGINAL_ZDOTDIR/.zshenv\" ]] && source \"$ZSHELL_ORIGINAL_ZDOTDIR/.zshenv\"
            if [[ -n \"$ZSHELL_INIT_COMMAND\" ]]; then
              if [[ \"${ZDOTDIR:-$HOME}\" != \(integrationDirectoryPath) ]]; then
                export ZSHELL_ORIGINAL_ZDOTDIR=\"${ZDOTDIR:-$HOME}\"
              fi
              export ZDOTDIR=\(integrationDirectoryPath)
            fi
            """,
            ".zprofile": """
            [[ -r \"$ZSHELL_ORIGINAL_ZDOTDIR/.zprofile\" ]] && source \"$ZSHELL_ORIGINAL_ZDOTDIR/.zprofile\"
            """,
            ".zshrc": """
            # /etc/zshrc and the user's own config both derive paths from ZDOTDIR --
            # HISTFILE, compinit's dump, plugin caches -- and ours points at a
            # per-session temp directory that is deleted with the session. Restore
            # the real one before any of that is read, and correct what /etc/zshrc
            # has already derived from it: otherwise every pane opens on an empty
            # history, saves none of its own, and rebuilds .zcompdump from scratch.
            if [[ -n \"$ZSHELL_ORIGINAL_ZDOTDIR\" ]]; then
              [[ \"$HISTFILE\" == \"$ZDOTDIR\"/* ]] && HISTFILE=\"$ZSHELL_ORIGINAL_ZDOTDIR/.zsh_history\"
              export ZDOTDIR=\"$ZSHELL_ORIGINAL_ZDOTDIR\"
            fi
            [[ -r \"$ZSHELL_ORIGINAL_ZDOTDIR/.zshrc\" ]] && source \"$ZSHELL_ORIGINAL_ZDOTDIR/.zshrc\"
            autoload -Uz add-zsh-hook add-zle-hook-widget
            _zshell_prompt_marker() {
              if (( ${+_zshell_startup_echo_suppressed} )); then
                # ZLE restores echo itself; a shell with ZLE disabled needs it
                # restored explicitly before its first prompt and commands.
                [[ -o zle ]] || /bin/stty echo
                unset _zshell_startup_echo_suppressed
              fi
              _zshell_selection_active=0
              REGION_ACTIVE=0
              if [[ -n $_zshell_prompt_queue_active ]]; then
                _zshell_prompt_queue_completed=$_zshell_prompt_queue_active
                _zshell_prompt_queue_active=''
              fi
              builtin print -n $'\\e]133;A;cl=line\\a'
            }
            _zshell_selection_active=0
            _zshell_prompt_queue_empty=0
            _zshell_prompt_queue_active=''
            _zshell_prompt_queue_completed=''
            _zshell_prompt_queue_submitted=0
            _zshell_write_prompt_state() {
              # 临时目录可能在 shell 仍存活时被清理；仅在丢失时重建，且不改变用户的 umask。
              if [[ ! -d \(stateDirectoryPath) ]]; then
                (umask 077; /bin/mkdir -m 700 -p -- \(stateDirectoryPath)) 2>/dev/null || return 1
              fi
              builtin print -rn -- "$2" 2>/dev/null >| "$1"
            }
            _zshell_prompt_queue_ready() {
              (( ZSH_SUBSHELL == 0 )) || return
              [[ -f \(selectionStatePath) ]] || _zshell_selection_ready || return
              local _zshell_queue_now_empty=$(( ${#BUFFER} == 0 ))
              if (( _zshell_queue_now_empty == _zshell_prompt_queue_empty )) && [[ -f \(promptQueueStatePath) ]] \
                  && [[ -z $_zshell_prompt_queue_completed || -f \(promptQueueCompletedPath) ]]; then
                return
              fi
              if (( _zshell_queue_now_empty )); then
                _zshell_write_prompt_state \(promptQueueStatePath) "$$" || return
                if [[ -n $_zshell_prompt_queue_completed ]]; then
                  _zshell_write_prompt_state \(promptQueueCompletedPath) "$$:$_zshell_prompt_queue_completed" || return
                fi
              else
                _zshell_write_prompt_state \(promptQueueStatePath) '' || return
              fi
              _zshell_prompt_queue_empty=$_zshell_queue_now_empty
            }
            _zshell_prompt_queue_accept() {
              (( ZSH_SUBSHELL == 0 )) || return 0
              (( _zshell_prompt_queue_submitted )) || return 0
              _zshell_prompt_queue_submitted=0
              [[ -f \(promptQueueRequestPath) ]] || return 0
              local _zshell_queue_pid _zshell_queue_token _zshell_queue_command
              {
                IFS= builtin read -r _zshell_queue_pid && \
                IFS= builtin read -r _zshell_queue_token && \
                IFS= builtin read -r _zshell_queue_command
              } 2>/dev/null < \(promptQueueRequestPath) || return 0
              # Keymap changes clear readiness too; only an accepted matching
              # line may acknowledge this request at its next empty prompt.
              [[ $_zshell_queue_pid == $$ && -n $_zshell_queue_token && $BUFFER == "$_zshell_queue_command" ]] || return 0
              _zshell_prompt_queue_active=$_zshell_queue_token
              /bin/rm -f -- \(promptQueueRequestPath)
              return 0
            }
            _zshell_prompt_queue_submit() {
              _zshell_prompt_queue_submitted=1
              zle accept-line
            }
            zle -N _zshell_prompt_queue_submit
            _zshell_begin_selection() {
              MARK=$CURSOR
              REGION_ACTIVE=1
              _zshell_selection_active=1
            }
            _zshell_activate_selection() {
              if (( _zshell_selection_active )); then
                REGION_ACTIVE=1
              fi
            }
            # A mouse selection stays armed until a wrapped widget consumes it, so a key
            # that only moves the cursor would leave kill-region covering text the pane has
            # already stopped drawing as selected. The pane disarms it here first.
            _zshell_cancel_selection() {
              _zshell_selection_active=0
              REGION_ACTIVE=0
            }
            # Succeeds only when a region really went away. That keystroke is then spent on
            # the kill, so a wrapped delete widget must not also run -- otherwise Backspace
            # removes the selection plus one more character.
            _zshell_kill_selection() {
              (( _zshell_selection_active || REGION_ACTIVE )) || return 1
              if (( MARK == CURSOR )); then
                _zshell_selection_active=0
                REGION_ACTIVE=0
                return 1
              fi
              zle kill-region
              local _zshell_kill_status=$?
              _zshell_selection_active=0
              REGION_ACTIVE=0
              return $_zshell_kill_status
            }
            # Wrap on top of whatever is already bound instead of replacing it: `zle -A`
            # snapshots the live widget (builtin or plugin) and $WIDGET carries the bound
            # name, so one handler pair serves every widget and zsh-autosuggestions or
            # zsh-syntax-highlighting keep running.
            _zshell_replace_widget() {
              _zshell_kill_selection
              zle "_zshell_saved_$WIDGET" -- "$@"
            }
            _zshell_consume_widget() {
              _zshell_kill_selection && return
              zle "_zshell_saved_$WIDGET" -- "$@"
            }
            _zshell_wrap_widget() {
              zle -A "$1" "_zshell_saved_$1" 2>/dev/null || return
              zle -N "$1" "$2"
            }
            _zshell_wrap_widget self-insert _zshell_replace_widget
            _zshell_wrap_widget bracketed-paste _zshell_replace_widget
            # Backspace and forward delete reach different widgets per keymap and per
            # framework, so cover every spelling a single keypress can land on.
            _zshell_delete_widgets=(
              backward-delete-char vi-backward-delete-char
              delete-char vi-delete-char delete-char-or-list
            )
            for _zshell_widget in $_zshell_delete_widgets; do
              _zshell_wrap_widget $_zshell_widget _zshell_consume_widget
            done
            unset _zshell_widget _zshell_delete_widgets
            zle -N _zshell_begin_selection
            zle -N _zshell_activate_selection
            zle -N _zshell_cancel_selection
            # Config reloads may rebuild the keymaps. Reinstall our private bindings
            # before advertising readiness; a nested or exec'd zsh has no such widgets.
            _zshell_selection_ready() {
              # Completion workers inherit these hooks but do not own the root PTY.
              (( ZSH_SUBSHELL == 0 )) || return
              _zshell_selection_finished
              local _zshell_keymap
              for _zshell_keymap in emacs viins vicmd "$KEYMAP"; do
                bindkey -M "$_zshell_keymap" $'\\x1f' _zshell_begin_selection || return
                bindkey -M "$_zshell_keymap" $'\\x1e' _zshell_activate_selection || return
                bindkey -M "$_zshell_keymap" $'\\e[27;2;27~' _zshell_cancel_selection || return
                bindkey -M "$_zshell_keymap" $'\\e[27;9;13~' _zshell_prompt_queue_submit || return
              done
              _zshell_write_prompt_state \(selectionStatePath) "$$"
            }
            _zshell_selection_finished() {
              _zshell_write_prompt_state \(selectionStatePath) ''
              _zshell_write_prompt_state \(promptQueueStatePath) ''
              _zshell_prompt_queue_empty=0
            }
            add-zsh-hook precmd _zshell_prompt_marker
            _zshell_line_init() {
              _zshell_selection_active=0
              _zshell_prompt_queue_submitted=0
              REGION_ACTIVE=0
              _zshell_selection_ready
              _zshell_prompt_queue_ready
              # 程序退出后恢复用户的默认光标，不让 TUI 的 DECSCUSR 样式留在提示符里。
              builtin print -n $'\\e[0 q\\e]133;P;k=i\\a\\e]133;B\\a'
            }
            add-zle-hook-widget line-init _zshell_line_init
            add-zle-hook-widget line-finish _zshell_selection_finished
            # Keep the dispatcher identity so later registrations use its live
            # hook list, but acknowledge the final buffer even if a hook fails.
            functions -c azhw:zle-line-finish _zshell_line_finish_hooks
            azhw:zle-line-finish() {
              local _zshell_finish_status=0
              _zshell_line_finish_hooks "$@" || _zshell_finish_status=$?
              _zshell_prompt_queue_accept
              (( _zshell_finish_status )) && _zshell_selection_finished
              return $_zshell_finish_status
            }
            add-zle-hook-widget keymap-select _zshell_selection_ready
            add-zle-hook-widget line-pre-redraw _zshell_prompt_queue_ready
            _zshell_insert_newline() { LBUFFER+=$'\\n'; }
            zle -N _zshell_insert_newline
            for _zshell_keymap in emacs viins; do
              bindkey -M "$_zshell_keymap" $'\\e[27;2;13~' _zshell_insert_newline
              bindkey -M "$_zshell_keymap" $'\\e[13;2u' _zshell_insert_newline
              bindkey -M "$_zshell_keymap" $'\\e\\r' _zshell_insert_newline
            done
            unset _zshell_keymap
            """,
            ".zlogin": """
            _zshell_login_zdotdir=\"${_zshell_init_zdotdir:-$ZSHELL_ORIGINAL_ZDOTDIR}\"
            unset _zshell_init_zdotdir
            export ZDOTDIR=\"$_zshell_login_zdotdir\"
            unset _zshell_login_zdotdir
            [[ -r \"$ZDOTDIR/.zlogin\" ]] && source \"$ZDOTDIR/.zlogin\"
            if [[ -n \"$ZSHELL_INIT_COMMAND\" ]]; then
              eval -- \"$ZSHELL_INIT_COMMAND\" || builtin print -u2 -- \"zshell: initialization command failed ($?)\"
              unset ZSHELL_INIT_COMMAND
            fi
            """,
        ]
        TerminalShellCompletions.configure(&files)
        files[".zshrc"]? += TerminalCommandNotificationShellIntegration.script(
            in: directory, finishSeconds: AppSettings.shared.notifyFinishSeconds, onError: AppSettings.shared.notifyOnError)
        for (name, contents) in files {
            let file = integrationDirectory.appendingPathComponent(name)
            // .zshrc restores ZDOTDIR, so the proxy .zlogin is no longer a
            // reliable injection point after the user's configuration loads.
            let taskIntegration =
                name == ".zshrc"
                ? TerminalCommandTaskShellIntegration.script(in: directory) : ""
            // The user's rc needs its real ZDOTDIR, but zsh must return to the
            // proxy for .zlogin so initialization runs after the user's login file.
            let initializationIntegration =
                name == ".zshrc"
                ? """

                if [[ -n \"$ZSHELL_INIT_COMMAND\" ]]; then
                  _zshell_init_zdotdir=\"${ZDOTDIR:-$HOME}\"
                  [[ \"$_zshell_init_zdotdir\" == \(integrationDirectoryPath) ]] && _zshell_init_zdotdir=\"$ZSHELL_ORIGINAL_ZDOTDIR\"
                  export ZDOTDIR=\(integrationDirectoryPath)
                fi
                """ : ""
            try Data((contents + taskIntegration + initializationIntegration + "\n").utf8).write(to: file, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600], ofItemAtPath: file.path
            )
        }
        return integrationDirectory
    }

    private static func initializationScript(command: String, shellPath: String) -> String {
        let quotedShell = shellQuote(shellPath)
        return "\(command) || printf 'zshell: initialization command failed (%s)\\n' \"$?\" >&2; "
            + "exec \(quotedShell) -l"
    }

    /// Single-quote shell escaping. Internal because Quick Launch embeds
    /// user-host strings inside its own launch script.
    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Ghostty renders `command` as one config line. Encoding the launch shim
    /// keeps user-provided multiline startup commands from splitting that line.
    static func ghosttyCommandLine(for script: String) -> String {
        let encoded = Data(script.utf8).base64EncodedString()
        let decode = "/usr/bin/printf %s \(shellQuote(encoded)) | /usr/bin/base64 -D"
        return "/bin/sh -c \(shellQuote("eval \"$(\(decode))\""))"
    }

    /// The configured argv is read once when a pane is created. CLI launches
    /// bypass this helper, so an explicit CLI argv still wins for its terminal.
    private static func configuredStartupCommand() -> [String]? {
        let settings = AppSettings.shared
        switch TerminalStartupCommand.resolve(
            program: settings.terminalStartupProgram,
            arguments: settings.terminalStartupArguments
        ) {
        case .success(let command):
            return command?.argv
        case .failure:
            return nil
        }
    }

    /// The command Quick Launch returns to after its action completes. Unlike
    /// an ordinary session this is always an argv, so callers preserve custom
    /// programs and their parsed arguments without assuming shell flags.
    static func quickLaunchStartupCommand() -> [String] {
        configuredStartupCommand() ?? [loginShell(), "-l"]
    }

    /// Internal so Quick Launch entries build their launch argv around the
    /// same shell a plain session would get.
    static func loginShell() -> String {
        SSHAgentEnvironment.loginShell()
    }
}

// MARK: - Terminal surface callbacks

extension TerminalSession: TerminalBackendEvents, NSMenuItemValidation {
    func terminalReadOnlyDidChange() {
        browserInputGate.isReadOnly = isReadOnly
        objectWillChange.send()
        guard isReadOnly else { return }
        cancelPromptQueueDispatch()
        cancelClipboardPaste()
        TerminalCommandTaskStore.shared.terminalBecameReadOnly(id: id)
        let pending = Array(unsafePasteConfirmations.values)
        unsafePasteConfirmations.removeAll()
        for (request, alert) in pending {
            request.deny()
            if let window = alert.window.sheetParent { window.endSheet(alert.window, returnCode: .alertSecondButtonReturn) }
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(uploadFiles(_:)) || canUploadFiles
    }

    var terminalPromptSelectionIsReady: Bool {
        guard !hasExited, let launchDirectoryURL, let foregroundPID = surface.foregroundPid,
            let value = try? String(
                contentsOf: launchDirectoryURL.appendingPathComponent("prompt-selection.pid"),
                encoding: .utf8
            ),
            let readyPID = pid_t(value.trimmingCharacters(in: .whitespacesAndNewlines))
        else { return false }
        return readyPID > 0 && readyPID == foregroundPID
    }

    var terminalPromptQueueIsReady: Bool {
        guard terminalPromptSelectionIsReady,
            let launchDirectoryURL, let foregroundPID = surface.foregroundPid,
            let value = try? String(
                contentsOf: launchDirectoryURL.appendingPathComponent("prompt-queue.pid"),
                encoding: .utf8
            )
        else { return false }
        return value.trimmingCharacters(in: .whitespacesAndNewlines) == String(foregroundPID)
    }

    func terminalDidChangeTitle(_ title: String) {
        guard !title.isEmpty else { return }
        self.title = CodexDaemonBinding.titleChanged(in: self, title: title)
    }

    func terminalDidChangeWorkingDirectory(_ path: String) {
        guard !path.isEmpty else { return }
        workingDirectory =
            path.hasPrefix("/")
            ? URL(fileURLWithPath: path).absoluteString : path
    }

    func terminalDidChangeCellSize(_ size: CGSize) {
        guard size.width > 0, size.height > 0,
            terminalCellSize != size
        else { return }
        terminalCellSize = size
    }

    func terminalDidRingBell() {
        let announcement = String(localized: "Terminal bell")
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: announcement,
                .priority: NSAccessibilityPriorityLevel.low.rawValue,
            ]
        )

        guard AppSettings.shared.terminalBell else { return }
        let notificationsAllowed = TerminalNotificationService.allowsProjectNotifications(for: id)
        if notificationsAllowed { NSSound.beep() }
        // A miniaturized key window keeps its first responder, so the focus
        // check alone still reads "focused" while the user cannot see the
        // surface at all — minimized terminals need the notification too.
        let windowMiniaturized = surface.window?.isMiniaturized == true
        guard !surface.hasEffectiveTerminalFocus || windowMiniaturized else { return }
        TerminalNotificationService.shared.post(
            message: announcement,
            sessionID: id,
            kind: .bell
        )
        if notificationsAllowed, !NSApp.isActive || windowMiniaturized {
            NSApp.requestUserAttention(.informationalRequest)
        }
    }

    func terminalDidReportShellIntegration(_ event: TerminalShellIntegrationEvent) {
        var lifecycle = commandLifecycle
        switch event {
        case .promptStart:
            lifecycle.phase = .prompt
            // The Alacritty path: the zsh shim marks every redrawn prompt.
            promptQueueDidObservePromptReturn()
        case .commandStart:
            lifecycle.phase = .input
        case .commandExecuting:
            lifecycle.phase = .executing
            commandExecutionStartedAtNanos = DispatchTime.now().uptimeNanoseconds
        case let .commandFinished(exitCode, reportedDuration):
            let measuredDuration = commandExecutionStartedAtNanos.flatMap { started in
                let now = DispatchTime.now().uptimeNanoseconds
                return now >= started ? now - started : nil
            }
            lifecycle.phase = .idle
            lifecycle.lastExitCode = exitCode
            lifecycle.lastDurationNanos = reportedDuration ?? measuredDuration
            lifecycle.completionSequence &+= 1
            commandExecutionStartedAtNanos = nil
            // The libghostty path: the shell integration's completed-command
            // report is the one "back at the prompt" event it exposes.
            promptQueueDidObservePromptReturn()
        }
        commandLifecycle = lifecycle
        if case .commandFinished = event {
            // After the sequence is published, so a completion that arrives
            // while the persistent-pid read is in flight can supersede it.
            refreshHistoryAfterCommandFinished()
            observeNextCommandNotification()
            TerminalCommandTaskStore.shared.observeCompletion(in: self)
            ZshellAutomationEventHub.shared.commandFinished(in: self)
        }
    }

    func terminalDidReceiveInput() {
        commandNavigation.reset()
        guard shellName == "bash" else { return }
        let sequence = bashCommandTaskPromptSequence ?? 0
        let isBusy =
            commandLifecycle.phase == .executing
            || surface.foregroundPid != shellPid
        bashInputPromptSequence = isBusy && sequence < UInt64.max ? sequence + 1 : sequence
    }

    var bashCommandTaskPromptSequence: UInt64? {
        guard let directory = commandTaskDirectoryURL?.deletingLastPathComponent(), let shellPID = shellPid else { return nil }
        return TerminalBashShellIntegration.readPromptSequence(shellPID: shellPID, directory: directory)
    }

    var bashCommandTaskPromptIsReady: Bool {
        guard let sequence = bashCommandTaskPromptSequence,
            let shellPID = shellPid, let directory = commandTaskDirectoryURL?.deletingLastPathComponent(),
            TerminalBashShellIntegration.persistentInputIsClean(shellPID: shellPID, directory: directory, promptSequence: sequence)
        else { return false }
        // Bash 3.2 cannot inspect Readline's draft. Any input remains dirty
        // until a later prompt; startup input also survives the first prompt.
        return TerminalBashShellIntegration.inputIsClean(promptSequence: sequence, inputSequence: bashInputPromptSequence)
    }

    func terminalDidUpdateCommandRecords(_ records: [TerminalCommandRecord]) {
        guard commandRecords != records else { return }
        let previous = commandRecords
        if previous.last?.id != records.last?.id { commandNavigation.reset() }
        if AppSettings.shared.commandHistoryEnabled {
            TerminalCommandHistoryStore.shared.observe(records, previous: previous, terminalID: id)
        }
        commandRecords = records
        commandBookmarks.reconcile(records)
        if didAttachTerminalEvents, supportsCommandTaskShellIntegration, remoteConnection == nil,
            remotePasteTarget == nil, !hasExited, !isTerminating
        {
            TerminalOutputTriggers.shared.observe(records, previous: previous, in: self)
        }
    }

    func terminalDidClose(processAlive: Bool) {
        cancelBackgroundSleep()
        quickCommandController?.dismiss()
        guard !isTerminating else { return }
        TerminalOutputTriggers.shared.cancel(for: id)
        cancelNextCommandNotification()
        AgentAutomationMonitor.shared.unregister(self)
        TerminalNotificationService.shared.terminalClosed(self)
        if remoteConnection != nil {
            Task { @MainActor [self] in
                await Task.yield()
                wakeBackgroundTerminal()
                surface.events = nil
                hasExited = true
                ZshellCLIService.shared.revokeTerminal(id: id)
            }
            return
        }
        // Losing a relay never sends signals to the daemon-owned job.
        if let persistentPTY {
            persistentPTY.stopMonitoring()
            preservesLaunchArtifacts = true
            Task { @MainActor [self] in
                await Task.yield()
                guard !isTerminating else { return }
                surface.events = nil
                let shellExited = !persistentPTY.isShellAlive
                let daemonIsAlive = persistentPTY.daemonIsAlive
                if shellExited {
                    recordAgentConversation(nil, processID: nil)
                }
                if shellExited, daemonIsAlive == true {
                    // Release callbacks and finalize command tasks while the
                    // surface is still attached so viewport output can be read.
                    releaseSessionResources()
                }
                surface.detach()
                hasExited = true
                // Keep tabs after daemon loss so relaunch can rebuild them.
                // Dead launch files would block recreating a shell with the same ID.
                if shellExited, daemonIsAlive == false {
                    removeLaunchArtifacts()
                    return
                }
                ZshellCLIService.shared.revokeTerminal(id: id)
                if shellExited, daemonIsAlive == true {
                    clearAutomationAgentStatus()
                    onExited?(self)
                }
            }
            return
        }
        isTerminating = true
        beginTeardown(processAlive: processAlive, notifyExit: true)
    }

    func terminalDidRequestDesktopNotification(title: String, body: String) {
        let message = body.isEmpty ? title : body
        guard !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let result = TerminalCommandNotificationResult.parse(title: title)
        TerminalNotificationService.shared.post(
            message: message, sessionID: id,
            kind: result == nil ? .terminal : .command,
            eventKey: result.map { "command:\($0.id):\($0.sequence)" },
            isFailure: result.map { $0.exitCode != 0 } ?? false)
    }

    func terminalDidRequestOpenURL(_ value: String) {
        guard let target = terminalLinkTarget(for: value) else { return }
        switch target {
        case .file(let fileURL):
            NSWorkspace.shared.activateFileViewerSelecting([fileURL])
        case .url(let url):
            NSWorkspace.shared.open(url)
        }
    }

    /// Classifies a detected terminal link only after proving a local path
    /// exists, a non-file URL has a scheme, or a scheme-less value is a bare
    /// web address. Context menus and Command-click use this same answer, so
    /// neither offers an action it cannot perform.
    func terminalLinkTarget(for value: String) -> TerminalLinkTarget? {
        if let fileURL = existingFileURL(from: value) {
            return .file(fileURL)
        }
        // URL treats a bare host followed by a port as a custom scheme.
        if let url = Self.bareWebURL(from: value) {
            return .url(url)
        }
        if let url = URL(string: value),
            url.scheme != nil,
            !url.isFileURL
        {
            return .url(url)
        }
        return nil
    }

    /// Characters that end a sentence around a pasted or printed URL. The
    /// Alacritty bridge trims these before the link arrives; the same trim
    /// here keeps Ghostty-sourced values honest too.
    private static let trailingSentencePunctuation = Set("。，、；：？！）.,;:?!")

    /// Scheme-less pattern for `www.baidu.com`, `baidu.com/docs`,
    /// `baidu.com:8080`, and `localhost:3000`. The TLD allowlist mirrors
    /// `LINK_REGEX` in the Alacritty bridge, so ordinary dotted words (file
    /// names, version strings) never become links and both backends agree on
    /// what is clickable.
    private static let bareWebAddressPattern: NSRegularExpression? = {
        let tlds =
            "com|net|org|edu|gov|mil|int|info|xyz|top|site|online|cloud|vip|app|dev|io|ai|me|cc|tv|fm|gg|sh|so|co"
            + "|cn|jp|de|uk|ru|fr|kr|us|nl|se|no|fi|dk|es|it|pt|pl|cz|at|ch|be|au|br|mx|in|hk|tw|sg|my|id|ca|ie|nz|za"
        let host = "(?:www\\.)?[a-z0-9](?:[a-z0-9-]*[a-z0-9])?(?:\\.[a-z0-9](?:[a-z0-9-]*[a-z0-9])?)*\\.(?:\(tlds))"
        let tail = "(?::\\d{1,5})?(?:[/?#]\\S*)?"
        return try? NSRegularExpression(
            pattern: "^\(host)\(tail)$|^localhost\(tail)$",
            options: .caseInsensitive
        )
    }()

    /// Builds an openable URL from a scheme-less web address: `https` for
    /// real domains, `http` for `localhost`, where dev servers rarely serve
    /// a TLS handshake. Returns nil for anything the allowlist does not
    /// recognize as a bare web address.
    private static func bareWebURL(from value: String) -> URL? {
        var candidate = value
        while let last = candidate.last, trailingSentencePunctuation.contains(last) {
            candidate.removeLast()
        }
        // IP hints share the same host action as Command-clicked URLs.
        // URLComponents requires brackets around a bare IPv6 address.
        let octets = candidate.split(separator: ".", omittingEmptySubsequences: false)
        if octets.count == 4, octets.allSatisfy({ Int($0).map { (0 ... 255).contains($0) } == true }) {
            return URL(string: "http://\(candidate)")
        }
        if candidate.contains(":"), !candidate.contains("/"),
            candidate.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "0123456789abcdefABCDEF:").contains($0) }),
            let components = URLComponents(string: "http://[\(candidate)]"), components.host != nil
        {
            return components.url
        }
        guard let pattern = bareWebAddressPattern,
            let match = pattern.firstMatch(in: candidate, range: NSRange(candidate.startIndex..., in: candidate)),
            match.range.length == candidate.utf16.count,
            !candidate.isEmpty
        else { return nil }
        guard var components = URLComponents(string: "https://\(candidate)") else { return nil }
        if components.host?.lowercased() == "localhost" { components.scheme = "http" }
        return components.url
    }

    /// Resolves terminal links the way the shell would: `file:` URLs are
    /// already absolute, `~` belongs to the current user, and other paths are
    /// relative to this pane's live working directory. Diagnostics commonly
    /// append `:line[:column]`, so try the literal path before peeling those
    /// numeric locations off.
    private func existingFileURL(from value: String) -> URL? {
        guard remoteConnection == nil else { return nil }
        let candidate: URL
        if let url = URL(string: value), url.isFileURL {
            candidate = url
        } else {
            let decoded = value.removingPercentEncoding ?? value
            let expanded = (decoded as NSString).expandingTildeInPath
            if expanded.hasPrefix("/") {
                candidate = URL(fileURLWithPath: expanded)
            } else {
                let basePath = foregroundDirectoryPath ?? currentDirectoryPath
                candidate = URL(
                    fileURLWithPath: expanded,
                    relativeTo: URL(fileURLWithPath: basePath, isDirectory: true)
                )
            }
        }

        var url = candidate.standardizedFileURL
        while true {
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
            let strippedPath = url.path.replacingOccurrences(
                of: #":\d+$"#,
                with: "",
                options: .regularExpression
            )
            guard strippedPath != url.path else { return nil }
            url = URL(fileURLWithPath: strippedPath).standardizedFileURL
        }
    }

    func terminalDidScroll(_ position: TerminalScrollPosition) {
        if commandScrollPosition?.totalRows != position.totalRows || commandScrollPosition?.viewportRows != position.viewportRows {
            commandNavigation.reset()
        }
        commandScrollPosition = position
        terminalIsAtLiveBottom = position.position >= 0.999
        guard !isBackgroundSleeping else { return }
        updateOverlayScrollbar(position)
    }

    private func updateOverlayScrollbar(_ position: TerminalScrollPosition) {
        overlayScrollbar.update(
            position: position.position,
            proportion: position.proportion,
            active: position.isScrollable
        )
    }

    func terminalWillChangeViewport() { commandNavigation.reset() }

    func terminalDidBeginFind(needle: String) {
        find.started(needle: needle)
    }

    func terminalDidEndFind() {
        find.ended()
    }

    func terminalDidUpdateFindTotal(_ total: Int?) {
        find.update(total: total)
    }

    func terminalDidUpdateFindSelected(_ selected: Int?) {
        find.update(selected: selected)
    }

    private var isInBackground: Bool {
        guard surface.isSurfaceVisible, let window = surface.window,
            window.isVisible, !window.isMiniaturized
        else { return true }
        // An unfocused window can still be displaying a live log beside the active one.
        return !window.isKeyWindow && !window.occlusionState.contains(.visible)
    }

    private func cancelBackgroundSleep() {
        backgroundSleepTimer?.invalidate()
        backgroundSleepTimer = nil
    }

    private func wakeBackgroundTerminal() {
        cancelBackgroundSleep()
        guard isBackgroundSleeping else { return }
        isBackgroundSleeping = false
        persistentPTY?.setBackgroundSleeping(false)
        refreshTerminalProfile()
        surface.setRenderingAsleep(false)
        if let commandScrollPosition { updateOverlayScrollbar(commandScrollPosition) }
    }

    func terminalPresentationDidChange() {
        guard !isTerminating, !hasExited else { return }
        guard isInBackground else {
            wakeBackgroundTerminal()
            return
        }
        guard !isBackgroundSleeping, backgroundSleepTimer == nil else { return }
        let timer = Timer(timeInterval: 5 * 60, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.backgroundSleepTimer = nil
                guard self.isInBackground, !self.isTerminating, !self.hasExited else { return }
                self.isBackgroundSleeping = true
                self.surface.setRenderingAsleep(true)
                self.persistentPTY?.setBackgroundSleeping(true)
            }
        }
        backgroundSleepTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func terminalDidResignFocus() {
        cancelClipboardPaste()
    }

    private func cancelClipboardPaste() {
        clipboardPasteGeneration &+= 1
        clipboardPasteTask?.cancel()
        clipboardPasteTask = nil
    }

    func terminalHandleUserPaste(_ pasteboard: NSPasteboard, paste: @escaping (String) -> Void) -> Bool {
        guard !isReadOnly else { return true }
        agentObservation.pendingInterrupt = nil
        let isRemote = remoteConnection != nil || remotePasteTarget != nil
        // Local file URLs already have backend-specific quoting and drag/paste
        // behavior. Only a clipboard image needs a new local file.
        if !isRemote, pasteboard.types?.contains(.fileURL) == true { return false }
        let input: RemotePasteInput
        do {
            guard let captured = try RemotePasteInput.capture(pasteboard) else { return false }
            if !isRemote, case .files = captured { return false }
            input = captured
        } catch {
            if isRemote, !AppSettings.shared.remotePasteUpload { return true }
            showClipboardPasteError(error, remote: isRemote)
            return true
        }
        if isRemote, !AppSettings.shared.remotePasteUpload { return true }
        return performFileUpload(input, paste: paste)
    }

    var terminalAllowsFileDrop: Bool {
        !isReadOnly
            && (remoteConnection == nil && remotePasteTarget == nil
                || AppSettings.shared.remoteDropUpload && canUploadFiles)
    }

    func terminalHandleFileDrop(_ urls: [URL], paste: @escaping (String) -> Void) -> Bool {
        guard !isReadOnly else { return true }
        guard remoteConnection != nil || remotePasteTarget != nil else { return false }
        guard AppSettings.shared.remoteDropUpload else { return true }
        agentObservation.pendingInterrupt = nil
        return performFileUpload(.files(urls), paste: paste)
    }

    var terminalFileUploadMenuItem: NSMenuItem? {
        guard remoteConnection != nil || remotePasteTarget != nil else { return nil }
        let item = NSMenuItem(title: String(localized: "Upload Files…"), action: #selector(uploadFiles(_:)), keyEquivalent: "")
        item.target = self
        item.isEnabled = canUploadFiles
        return item
    }

    private var canUploadFiles: Bool {
        !isReadOnly && !isTerminating && !hasExited && clipboardPasteTask == nil && remotePasteTarget != .unavailable
            && (remoteConnection != nil || remotePasteTarget != nil)
            && (remoteConnection == nil || remoteConnection?.status.state == .connected && remoteConnection?.isActiveClient == true)
    }

    @objc private func uploadFiles(_ sender: NSMenuItem) {
        guard canUploadFiles, let window = surface.window, window.attachedSheet == nil else { return }
        let connection = remoteConnection
        let generation = connection?.pasteGeneration
        let managerID = hostManagerID
        let panel = NSOpenPanel()
        let inputGeneration = surface.inputGeneration
        panel.title = String(localized: "Upload Files…")
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.resolvesAliases = false
        panel.beginSheetModal(for: window) { [weak self, weak window] response in
            guard response == .OK else { return }
            let urls = panel.urls
            // Wait until AppKit restores the terminal's window after the sheet.
            DispatchQueue.main.async {
                guard let self, let window, self.surface.window === window, window.isKeyWindow,
                    self.hostManagerID == managerID, self.canUploadFiles, self.surface.inputGeneration == inputGeneration,
                    self.remoteConnection === connection, connection?.pasteGeneration == generation
                else { return }
                window.makeFirstResponder(self.surface)
                self.agentObservation.pendingInterrupt = nil
                _ = self.uploadSelectedFiles(urls, paste: { [weak self] text in self?.surface.sendPaste(text + " ") })
            }
        }
    }

    /// Explicit file selection is independent of the automatic paste/drop settings.
    func uploadSelectedFiles(_ urls: [URL], paste: @escaping (String) -> Void) -> Bool {
        guard canUploadFiles else { return true }
        return performFileUpload(.files(urls), paste: paste)
    }

    private func performFileUpload(_ input: RemotePasteInput, paste: @escaping (String) -> Void) -> Bool {
        let connection = remoteConnection
        let target = remotePasteTarget
        let isRemote = connection != nil || target != nil
        guard !isReadOnly, !isTerminating, !hasExited, surface.hasEffectiveTerminalFocus else { return true }
        guard target != .unavailable,
            connection == nil || connection?.status.state == .connected && connection?.isActiveClient == true
        else {
            showClipboardPasteError(
                RemoteHostError.message(String(localized: "Reconnect and take control of the remote terminal before pasting files.")),
                remote: true)
            return true
        }
        guard clipboardPasteTask == nil else { NSSound.beep(); return true }
        let host = connection?.host
        let project = connection?.projectDirectory
        let sessionID = connection?.sessionID
        let clientID = connection?.clientID
        let generation = connection?.pasteGeneration
        let managerID = hostManagerID
        clipboardPasteGeneration &+= 1
        let pasteGeneration = clipboardPasteGeneration
        let inputGeneration = surface.inputGeneration
        clipboardPasteTask = Task { @MainActor [weak self, weak connection] in
            let worker = Task.detached(priority: .userInitiated) {
                if let host, let project, let sessionID, let clientID {
                    return try RemotePasteUpload.upload(input, host: host, project: project, sessionID: sessionID, clientID: clientID)
                }
                if case .ssh(let endpoint, let authentication, let credentialID) = target {
                    return try RemotePasteUpload.uploadSSH(
                        input, endpoint: endpoint, authentication: authentication, credentialID: credentialID)
                }
                if !isRemote, case .image(let bytes) = input {
                    return [try LocalClipboardImageStore.save(bytes).path]
                }
                throw RemoteHostError.message(String(localized: "Reconnect and take control of the remote terminal before pasting files."))
            }
            do {
                let paths = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
                var pasted = false
                defer {
                    if !isRemote, !pasted, let path = paths.first {
                        Task.detached(priority: .utility) { LocalClipboardImageStore.discard(URL(fileURLWithPath: path)) }
                    }
                }
                // Cancellation can race with a finished upload. Match the original
                // pane and control generation before inserting into a prompt.
                guard let self, self.clipboardPasteGeneration == pasteGeneration else { return }
                self.clipboardPasteTask = nil
                guard !Task.isCancelled, !self.isReadOnly, self.surface.inputGeneration == inputGeneration,
                    !self.isTerminating, !self.hasExited,
                    self.hostManagerID == managerID, self.remotePasteTarget == target,
                    self.surface.hasEffectiveTerminalFocus
                else { return }
                if let connection {
                    guard self.remoteConnection === connection, connection.host == host,
                        connection.pasteGeneration == generation, connection.status.state == .connected,
                        connection.isActiveClient
                    else { return }
                } else {
                    guard let pid = self.shellPid, Darwin.kill(pid, 0) == 0 else { return }
                }
                let quoted = try paths.map {
                    try RemotePasteUpload.quotePath($0)
                }
                paste(quoted.joined(separator: " "))
                pasted = true
            } catch {
                guard let self, self.clipboardPasteGeneration == pasteGeneration else { return }
                self.clipboardPasteTask = nil
                if !Task.isCancelled, !(error is CancellationError), !self.isTerminating {
                    self.showClipboardPasteError(error, remote: isRemote)
                }
            }
        }
        return true
    }

    private func showClipboardPasteError(_ error: Error, remote: Bool) {
        guard let window = surface.window else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText =
            remote
            ? String(localized: "Couldn’t upload files to the remote terminal")
            : String(localized: "Couldn’t paste the clipboard image")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK"))
        alert.beginSheetModal(for: window)
    }

    private static let maximumEditableClipboardPreviewBytes = 262_144

    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardRequest) {
        guard request.kind != .unsafePaste || !isReadOnly else { request.deny(); return }
        guard let window = surface.window else {
            request.deny()
            return
        }

        let editable = request.kind == .unsafePaste && request.contents.utf8.count <= Self.maximumEditableClipboardPreviewBytes
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch request.kind {
        case .unsafePaste:
            alert.messageText = String(localized: "Warning: Potentially Unsafe Paste")
            alert.informativeText =
                editable
                ? String(
                    localized:
                        "Pasting this text to the terminal may be dangerous because it looks like one or more commands may execute. You can edit the text below before pasting."
                )
                : String(
                    localized:
                        "Pasting this text to the terminal may be dangerous because it looks like one or more commands may execute. This paste is too large to edit here; pasting sends the full original text."
                )
        case .programRead:
            alert.messageText = String(localized: "Authorize Clipboard Access")
            alert.informativeText =
                String(localized: "A program is attempting to read from the clipboard. The current clipboard contents are shown below.")
        }
        let pasteButton = alert.addButton(
            withTitle: request.kind == .unsafePaste
                ? String(localized: "Paste")
                : String(localized: "Allow"))
        let cancel = alert.addButton(
            withTitle: request.kind == .unsafePaste
                ? String(localized: "Cancel")
                : String(localized: "Deny")
        )
        cancel.keyEquivalent = "\u{1b}"
        let confirmAction: (() -> Void)? =
            editable
            ? { [weak pasteButton] in
                guard pasteButton?.isEnabled == true else { return }
                pasteButton?.performClick(nil)
            } : nil
        let cancelAction: (() -> Void)? =
            editable
            ? { [weak cancel] in
                cancel?.performClick(nil)
            } : nil
        let preview = Self.clipboardPreview(
            request.contents,
            editable: editable,
            onConfirm: confirmAction,
            onCancel: cancelAction
        )
        alert.accessoryView = preview.container
        if editable {
            pasteButton.isEnabled = !preview.textView.string.isEmpty
        }
        let inputGeneration = surface.inputGeneration
        let id = ObjectIdentifier(request)
        if request.kind == .unsafePaste { unsafePasteConfirmations[id] = (request, alert) }

        Task { @MainActor [weak self, weak pasteButton] in
            if request.kind == .unsafePaste {
                guard let self, !self.isReadOnly, self.surface.inputGeneration == inputGeneration,
                    self.unsafePasteConfirmations[id] != nil
                else {
                    self?.unsafePasteConfirmations[id] = nil
                    request.deny()
                    return
                }
            }
            let textView = preview.textView
            let observer =
                editable
                ? NotificationCenter.default.addObserver(
                    forName: NSText.didChangeNotification,
                    object: textView,
                    queue: .main
                ) { [weak pasteButton, weak textView] _ in
                    MainActor.assumeIsolated {
                        pasteButton?.isEnabled = !(textView?.string.isEmpty ?? true)
                    }
                } : nil
            defer {
                if let observer { NotificationCenter.default.removeObserver(observer) }
            }
            let response = await alert.beginSheetModal(for: window)
            self?.unsafePasteConfirmations[id] = nil
            if response == .alertFirstButtonReturn, let self,
                request.kind != .unsafePaste || !self.isReadOnly && self.surface.inputGeneration == inputGeneration
            {
                if editable {
                    let editedText = textView.string
                    if editedText.isEmpty { request.deny() } else { request.approve(with: editedText) }
                } else {
                    request.approve()
                }
            } else {
                request.deny()
            }
        }
    }

    /// Plain-text preview of the text under decision. Unsafe pastes up to
    /// 256 KiB are editable before sending; larger pastes and OSC 52 reads
    /// stay read-only and truncate only the displayed preview.
    private static func clipboardPreview(
        _ contents: String,
        editable: Bool,
        onConfirm: (() -> Void)?,
        onCancel: (() -> Void)?
    ) -> (container: NSView, textView: NSTextView) {
        let size = editable ? NSSize(width: 440, height: 150) : NSSize(width: 400, height: 120)
        let scroll = NSScrollView(frame: NSRect(origin: .zero, size: size))
        scroll.useThinScrollers()
        scroll.borderType = .bezelBorder
        let text = ClipboardConfirmationTextView(frame: NSRect(origin: .zero, size: scroll.contentSize))
        text.isEditable = editable
        text.isSelectable = true
        text.isRichText = false
        text.importsGraphics = false
        text.allowsUndo = editable
        text.isAutomaticQuoteSubstitutionEnabled = false
        text.isAutomaticDashSubstitutionEnabled = false
        text.isAutomaticTextReplacementEnabled = false
        text.isAutomaticSpellingCorrectionEnabled = false
        text.isContinuousSpellCheckingEnabled = false
        text.isGrammarCheckingEnabled = false
        text.isAutomaticLinkDetectionEnabled = false
        text.isAutomaticDataDetectionEnabled = false
        text.isAutomaticTextCompletionEnabled = false
        text.smartInsertDeleteEnabled = false
        text.drawsBackground = true
        text.backgroundColor = .textBackgroundColor
        text.textColor = .textColor
        text.insertionPointColor = .textColor
        text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        text.textContainerInset = NSSize(width: 4, height: 6)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.minSize = NSSize(width: 0, height: scroll.contentSize.height)
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.widthTracksTextView = true
        text.autoresizingMask = [.width]
        // A pathological clipboard can be arbitrarily large; read-only previews
        // only need a glimpse while keeping the full original payload for approval.
        text.string = editable ? contents : String(contents.prefix(4096))
        text.onConfirm = onConfirm
        text.onCancel = onCancel
        text.identifier = NSUserInterfaceItemIdentifier(editable ? "unsafe-paste-editor" : "clipboard-confirmation-preview")
        text.setAccessibilityLabel(
            editable ? String(localized: "Text to paste") : String(localized: "Clipboard contents")
        )
        scroll.documentView = text
        return (scroll, text)
    }
}

@MainActor
private final class ClipboardConfirmationTextView: NSTextView {
    var onConfirm: (() -> Void)?
    var onCancel: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleConfirmationShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard !hasMarkedText() else {
            super.keyDown(with: event)
            return
        }
        if handleConfirmationShortcut(event) { return }
        if event.keyCode == 53, let onCancel {
            onCancel()
            return
        }
        super.keyDown(with: event)
    }

    private func handleConfirmationShortcut(_ event: NSEvent) -> Bool {
        guard !hasMarkedText(), event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76 else {
            return false
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard modifiers == .command, let onConfirm else { return false }
        onConfirm()
        return true
    }
}
