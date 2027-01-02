//
//  DevServerMonitor.swift
//  zshell
//

import AppKit
import Combine
import Foundation

/// Monitors listening local TCP ports across every live local terminal session
/// in the owning window's selected project, independent of Info panel visibility.
@MainActor
final class DevServerMonitor: ObservableObject {
    typealias PortScanner = @Sendable ([pid_t]) -> [SessionInfoModel.PortItem]

    nonisolated static let defaultPollInterval: TimeInterval = 4.0

    @Published private(set) var ports: [SessionInfoModel.PortItem] = []
    private(set) var monitoredProjectID: UUID?

    var isPolling: Bool { timer != nil }

    private weak var manager: TerminalManager?
    private weak var window: NSWindow?
    private let pollInterval: TimeInterval
    private let portScanner: PortScanner
    private let windowEligibility: @MainActor (NSWindow?) -> Bool

    private var observations = Set<AnyCancellable>()
    nonisolated(unsafe) private var windowObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var timer: Timer?
    nonisolated(unsafe) private var refreshTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    private var isRefreshing = false
    private var isWindowClosed = false
    private var reconcileScheduled = false

    init(
        pollInterval: TimeInterval = DevServerMonitor.defaultPollInterval,
        portScanner: @escaping PortScanner = { SessionInfoModel.listeningPorts(forShellPids: $0) },
        windowEligibility: @escaping @MainActor (NSWindow?) -> Bool = DevServerMonitor.defaultWindowEligibility
    ) {
        self.pollInterval = pollInterval
        self.portScanner = portScanner
        self.windowEligibility = windowEligibility
    }

    deinit {
        timer?.invalidate()
        refreshTask?.cancel()
        windowObservers.forEach(NotificationCenter.default.removeObserver)
    }

    static func defaultWindowEligibility(_ window: NSWindow?) -> Bool {
        guard let window else { return false }
        return window.isVisible && window.isKeyWindow && !window.isMiniaturized
    }

    static func hasLiveLocalSession(in project: Project) -> Bool {
        guard !project.isRemote else { return false }
        return project.sessions.contains { !$0.hasExited && !$0.isTerminating && $0.remoteConnection == nil }
    }

    static func liveLocalShellPids(in project: Project) -> [pid_t] {
        guard !project.isRemote else { return [] }
        return Array(
            Set(
                project.sessions.compactMap { session -> pid_t? in
                    guard !session.hasExited, !session.isTerminating, session.remoteConnection == nil,
                        let pid = session.shellPid, pid > 0
                    else { return nil }
                    return pid
                })
        ).sorted()
    }

    func bind(to manager: TerminalManager) {
        self.manager = manager
        observations.removeAll()
        manager.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleReconcile() }
            .store(in: &observations)
        AppSettings.shared.$disabledCommands
            .map { $0.contains(.devServerPreview) }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.reconcile() }
            .store(in: &observations)
        reconcile()
    }

    func attach(to window: NSWindow) {
        guard self.window !== window else {
            isWindowClosed = false
            reconcile()
            return
        }
        removeWindowObservers()
        self.window = window
        isWindowClosed = false
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didExposeNotification,
        ]
        for name in names {
            windowObservers.append(
                NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in
                    MainActor.assumeIsolated { self?.reconcile() }
                })
        }
        windowObservers.append(
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.isWindowClosed = true
                    self?.stopAndClear()
                }
            })
        reconcile()
    }

    func stop() {
        stopAndClear()
        removeWindowObservers()
        observations.removeAll()
    }

    func scheduleReconcile() {
        guard !reconcileScheduled else { return }
        reconcileScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reconcileScheduled = false
            self.reconcile()
        }
    }

    func reconcile() {
        guard let target = activeTarget() else {
            stopAndClear()
            return
        }
        let projectChanged = monitoredProjectID != target.projectID
        if projectChanged {
            cancelInFlightRefresh()
            monitoredProjectID = target.projectID
            setPorts([])
        }
        let startedTimer = startTimerIfNeeded()
        if projectChanged || startedTimer {
            refresh()
        }
    }

    func refresh() {
        guard let target = activeTarget() else {
            stopAndClear()
            return
        }
        if monitoredProjectID != target.projectID {
            cancelInFlightRefresh()
            monitoredProjectID = target.projectID
            setPorts([])
        }
        // Keep the poll timer active while a live local session's shell.pid is
        // still initializing asynchronously so monitoring starts on its own once
        // the PID file appears.
        if target.shellPids.isEmpty {
            cancelInFlightRefresh()
            setPorts([])
            return
        }
        guard !isRefreshing else { return }
        isRefreshing = true
        let requestGeneration = generation
        let projectID = target.projectID
        let shellPids = target.shellPids
        let scanner = portScanner

        refreshTask = Task.detached(priority: .utility) { [weak self] in
            let detected = scanner(shellPids)
            await MainActor.run { [weak self] in
                guard let self else { return }
                guard !Task.isCancelled, self.generation == requestGeneration else { return }
                self.isRefreshing = false
                self.refreshTask = nil
                guard self.monitoredProjectID == projectID,
                    let current = self.activeTarget(),
                    current.projectID == projectID
                else {
                    self.stopAndClear()
                    return
                }
                if current.shellPids.isEmpty {
                    self.setPorts([])
                    return
                }
                self.setPorts(detected)
            }
        }
    }

    private func activeTarget() -> (projectID: UUID, shellPids: [pid_t])? {
        guard !isWindowClosed,
            windowEligibility(window),
            AppSettings.shared.isCommandEnabled(.devServerPreview),
            let project = manager?.selectedProject,
            !project.isRemote,
            Self.hasLiveLocalSession(in: project)
        else { return nil }
        return (project.id, Self.liveLocalShellPids(in: project))
    }

    private func startTimerIfNeeded() -> Bool {
        guard timer == nil else { return false }
        let scheduled = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        scheduled.tolerance = min(0.4, pollInterval * 0.1)
        timer = scheduled
        return true
    }

    private func cancelInFlightRefresh() {
        generation &+= 1
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshing = false
    }

    private func stopAndClear() {
        timer?.invalidate()
        timer = nil
        cancelInFlightRefresh()
        monitoredProjectID = nil
        setPorts([])
    }

    private func removeWindowObservers() {
        windowObservers.forEach(NotificationCenter.default.removeObserver)
        windowObservers.removeAll()
    }

    private func setPorts(_ next: [SessionInfoModel.PortItem]) {
        if ports != next {
            ports = next
        }
    }
}

/// Shared native AppKit menu builder for detected local dev server ports.
@MainActor
enum DevServerPreviewMenu {
    static func pillTitle(for ports: [SessionInfoModel.PortItem]) -> String {
        guard !ports.isEmpty else { return "" }
        if ports.count == 1 {
            return ":\(ports[0].port)"
        }
        let count = ports.count
        return String(
            localized: "\(count) ports",
            comment: "Compact header pill showing the number of detected local dev server ports."
        )
    }

    static func accessibilityDescription(for ports: [SessionInfoModel.PortItem]) -> String {
        guard !ports.isEmpty else { return AppCommand.devServerPreview.title }
        if ports.count == 1 {
            let port = ports[0]
            let portText = String(port.port)
            return String(
                localized: "Local dev server on port \(portText) (\(port.processName))",
                comment: "Accessibility label and tooltip for one detected local dev server."
            )
        }
        let count = ports.count
        let summary = ports.map { "localhost:\($0.port) (\($0.processName))" }.joined(separator: ", ")
        return String(
            localized: "Local dev servers (\(count)): \(summary)",
            comment: "Accessibility label and tooltip listing multiple detected local dev servers."
        )
    }

    static func makeMenu(
        for ports: [SessionInfoModel.PortItem],
        manager: TerminalManager,
        settings: AppSettings? = nil
    ) -> NSMenu {
        let resolvedSettings = settings ?? .shared
        let menu = NSMenu(title: AppCommand.devServerPreview.title)
        menu.autoenablesItems = false
        guard !ports.isEmpty else { return menu }

        if ports.count == 1, let port = ports.first {
            let header = NSMenuItem(
                title: "localhost:\(port.port) · \(port.processName)",
                action: nil,
                keyEquivalent: ""
            )
            header.isEnabled = false
            header.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
            menu.addItem(header)
            menu.addItem(.separator())
            for item in actionItems(for: port, manager: manager, settings: resolvedSettings) {
                menu.addItem(item)
            }
            return menu
        }

        for port in ports {
            let entry = NSMenuItem(
                title: "localhost:\(port.port) · \(port.processName)",
                action: nil,
                keyEquivalent: ""
            )
            entry.image = NSImage(systemSymbolName: "network", accessibilityDescription: nil)
            let submenu = NSMenu(title: entry.title)
            submenu.autoenablesItems = false
            for item in actionItems(for: port, manager: manager, settings: resolvedSettings) {
                submenu.addItem(item)
            }
            entry.submenu = submenu
            menu.addItem(entry)
        }
        return menu
    }

    private static func actionItems(
        for port: SessionInfoModel.PortItem,
        manager: TerminalManager,
        settings: AppSettings
    ) -> [NSMenuItem] {
        let url = port.url
        let urlString = "http://localhost:\(port.port)"
        let validURL = url.map { TerminalManager.isValidLocalDevServerURL($0) } == true
        let previewEnabled = settings.isCommandEnabled(.devServerPreview) && manager.selectedProject?.isRemote == false && validURL
        let canOpenPane = previewEnabled && settings.isCommandEnabled(.newBrowserPane)
        let canOpenTab = previewEnabled && settings.isCommandEnabled(.newBrowserTab)
        let canOpenDefault = validURL && settings.isCommandEnabled(.openInDefaultBrowser)
        let canCopyURL = settings.isCommandEnabled(.copyURL)

        let openPane = DevServerMenuItem(
            title: String(localized: "Preview in Browser Pane"),
            symbol: "rectangle.split.2x1",
            enabled: canOpenPane
        ) { [weak manager, weak settings] in
            let currentSettings = settings ?? .shared
            guard currentSettings.isCommandEnabled(.devServerPreview),
                currentSettings.isCommandEnabled(.newBrowserPane),
                let url
            else { return }
            manager?.openDevServerPreview(url: url, asTab: false)
        }
        let openTab = DevServerMenuItem(
            title: String(localized: "Preview in Browser Tab"),
            symbol: "globe",
            enabled: canOpenTab
        ) { [weak manager, weak settings] in
            let currentSettings = settings ?? .shared
            guard currentSettings.isCommandEnabled(.devServerPreview),
                currentSettings.isCommandEnabled(.newBrowserTab),
                let url
            else { return }
            manager?.openDevServerPreview(url: url, asTab: true)
        }
        let openExternal = DevServerMenuItem(
            title: String(localized: "Open in Default Browser"),
            symbol: "arrow.up.forward.app",
            enabled: canOpenDefault
        ) { [weak settings] in
            let currentSettings = settings ?? .shared
            guard currentSettings.isCommandEnabled(.openInDefaultBrowser),
                let url,
                TerminalManager.isValidLocalDevServerURL(url)
            else { return }
            NSWorkspace.shared.open(url)
        }
        let copyURL = DevServerMenuItem(
            title: String(localized: "Copy URL"),
            symbol: "doc.on.doc",
            enabled: canCopyURL
        ) { [weak settings] in
            let currentSettings = settings ?? .shared
            guard currentSettings.isCommandEnabled(.copyURL) else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(urlString, forType: .string)
        }
        return [openPane, openTab, openExternal, copyURL]
    }
}

@MainActor
private final class DevServerMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, symbol: String?, enabled: Bool, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
        isEnabled = enabled
        if let symbol {
            image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        }
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func invoke() {
        guard isEnabled else { return }
        handler()
    }
}

extension PaletteCommand {
    @MainActor
    static func devServerCommands(for manager: TerminalManager) -> [PaletteCommand] {
        let settings = AppSettings.shared
        guard settings.isCommandEnabled(.devServerPreview),
            let project = manager.selectedProject, !project.isRemote
        else { return [] }
        let ports = manager.devServerMonitor.ports
        guard !ports.isEmpty else { return [] }
        let canOpenPane = settings.isCommandEnabled(.newBrowserPane)
        let canOpenTab = settings.isCommandEnabled(.newBrowserTab)
        guard canOpenPane || canOpenTab else { return [] }

        var commands: [PaletteCommand] = []
        for port in ports {
            guard let url = port.url, TerminalManager.isValidLocalDevServerURL(url) else { continue }
            let portText = String(port.port)
            if canOpenPane {
                let title = String(
                    localized: "Preview localhost:\(portText) in Browser Pane",
                    comment: "Command palette action to open a detected local dev server in a split browser pane."
                )
                commands.append(
                    PaletteCommand(
                        id: "dev-server-preview-pane-\(port.pid)-\(port.port)",
                        verbatimTitle: title,
                        systemImage: "network",
                        subtitle: port.processName,
                        searchText: "\(title) \(port.processName) localhost:\(portText) \(portText) dev server preview pane"
                    ) { [weak manager] in
                        manager?.openDevServerPreview(url: url, asTab: false)
                    }
                )
            }
            if canOpenTab {
                let title = String(
                    localized: "Preview localhost:\(portText) in Browser Tab",
                    comment: "Command palette action to open a detected local dev server in a new browser tab."
                )
                commands.append(
                    PaletteCommand(
                        id: "dev-server-preview-tab-\(port.pid)-\(port.port)",
                        verbatimTitle: title,
                        systemImage: "globe",
                        subtitle: port.processName,
                        searchText: "\(title) \(port.processName) localhost:\(portText) \(portText) dev server preview tab"
                    ) { [weak manager] in
                        manager?.openDevServerPreview(url: url, asTab: true)
                    }
                )
            }
        }
        return commands
    }
}
