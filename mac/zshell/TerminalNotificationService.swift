import AppKit
import Foundation
import UserNotifications

nonisolated struct TerminalNotificationAuthorization: Sendable {
    enum Status: Sendable { case allowed, undetermined, denied }
    let status: Status
    var needsSoundUpgrade = false
}

@MainActor
protocol TerminalNotificationDelivery: AnyObject {
    func configure(delegate: any UNUserNotificationCenterDelegate)
    func settings(_ completion: @escaping @Sendable (TerminalNotificationAuthorization) -> Void)
    func authorize(_ completion: @escaping @Sendable (Bool) -> Void)
    func deliver(_ record: TerminalNotificationRecord)
    func remove(ids: [UUID])
}

@MainActor
private final class SystemTerminalNotificationDelivery: TerminalNotificationDelivery {
    // Fixtures inject delivery before the system center is ever initialized,
    // so testing native panes cannot trigger a macOS permission sheet.
    private lazy var center = UNUserNotificationCenter.current()

    func configure(delegate: any UNUserNotificationCenterDelegate) { center.delegate = delegate }

    func settings(_ completion: @escaping @Sendable (TerminalNotificationAuthorization) -> Void) {
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                completion(.init(status: .allowed, needsSoundUpgrade: settings.soundSetting == .notSupported))
            case .notDetermined: completion(.init(status: .undetermined))
            default: completion(.init(status: .denied))
            }
        }
    }

    func authorize(_ completion: @escaping @Sendable (Bool) -> Void) {
        center.requestAuthorization(options: [.alert, .sound]) { granted, error in
            if let error { NSLog("Zshell: notification authorization failed: %@", String(describing: error)) }
            completion(granted)
        }
    }

    func deliver(_ record: TerminalNotificationRecord) {
        let content = UNMutableNotificationContent()
        content.title = "Zshell"
        content.body = record.target.remoteHostName.map { "\($0): \(record.message)" } ?? record.message
        content.sound = .default
        content.userInfo = [TerminalNotificationService.recordIDKey: record.id.uuidString]
        if let id = record.target.terminalID { content.userInfo[TerminalNotificationService.sessionIDKey] = id.uuidString }
        center.add(UNNotificationRequest(identifier: record.id.uuidString, content: content, trigger: nil)) { error in
            if let error { NSLog("Zshell: terminal notification failed: %@", String(describing: error)) }
        }
    }

    func remove(ids: [UUID]) {
        let identifiers = ids.map(\.uuidString)
        center.removeDeliveredNotifications(withIdentifiers: identifiers)
        center.removePendingNotificationRequests(withIdentifiers: identifiers)
    }
}

@MainActor
final class TerminalNotificationService: NSObject, UNUserNotificationCenterDelegate {
    static var shared = TerminalNotificationService()
    nonisolated static let sessionIDKey = "sessionID"
    nonisolated static let recordIDKey = "notificationID"

    let history: TerminalNotificationHistoryStore
    private let delivery: any TerminalNotificationDelivery
    private var isConfigured = false
    private var isCheckingSettings = false
    private var isRequestingAuthorization = false
    private var authorizationCompletions: [@MainActor @Sendable (Bool) -> Void] = []
    private enum DeliveryPreference { case unrestricted, agentAttention, agentCompletion }
    private struct DeliveryCandidate {
        let id: UUID
        let preference: DeliveryPreference
    }
    private var deliveryCandidates: [DeliveryCandidate] = []
    private var waitingForHistory: [(eventKey: String, preference: DeliveryPreference)] = []
    private var loadingAgents: [String: AgentSample] = [:]
    /// Separate windows can attach to one remote session and poll its status
    /// independently, so a lagging pane may still report an older generation.
    private var remoteGenerations: [String: UInt64] = [:]

    private struct AgentSample {
        let target: TerminalNotificationTarget
        let status: ZshellAgentStatus?
        let previous: ZshellAgentStatus?
        let isFocused: Bool
        let owner: String
        let remoteGeneration: UInt64?
        let reportedPhase: ZshellAgentPhase?
    }

    init(history: TerminalNotificationHistoryStore? = nil, delivery: (any TerminalNotificationDelivery)? = nil) {
        self.history = history ?? TerminalNotificationHistoryStore()
        self.delivery = delivery ?? SystemTerminalNotificationDelivery()
        super.init()
        self.history.onLoaded = { [weak self] in self?.historyLoaded() }
    }

    func configure() {
        guard !isConfigured else { return }
        isConfigured = true
        delivery.configure(delegate: self)
        delivery.settings { [weak self] settings in
            Task { @MainActor [weak self] in
                if settings.status == .allowed, settings.needsSoundUpgrade {
                    self?.requestAuthorization(upgradingExistingAuthorization: true)
                }
            }
        }
    }

    static func target(for sessionID: UUID?) -> TerminalNotificationTarget {
        guard let sessionID else { return .init(terminalID: nil) }
        if let context = ZshellAutomationRouter.context(forSession: sessionID), let session = context.session {
            return target(for: session, context: context)
        }
        if let session = GlobalTerminalOverlay.shared.notificationPane(for: sessionID)?.session {
            return target(for: session)
        }
        return .init(terminalID: sessionID)
    }

    static func target(for session: TerminalSession, context: ZshellAutomationRouter.PaneContext? = nil) -> TerminalNotificationTarget {
        let context = context ?? ZshellAutomationRouter.context(forSession: session.id)
        let remote = session.remoteConnection
        let quick = context == nil ? GlobalTerminalOverlay.shared.notificationPane(for: session.id) : nil
        return .init(
            terminalID: session.id, projectID: context?.project.id, tabID: context?.tab.id ?? quick?.tab.id,
            paneID: context?.pane.id ?? quick?.pane.id,
            projectName: AgentConversationHistoryRecord.normalizedText(context?.project.name)
                ?? (quick == nil ? nil : String(localized: "Quick Terminal")),
            tabName: AgentConversationHistoryRecord.normalizedText(context?.tab.displayTitle),
            remoteHostID: remote?.host.id, remoteSessionID: remote?.sessionID,
            remoteHostName: AgentConversationHistoryRecord.normalizedText(remote?.host.name))
    }

    func post(
        message: String, sessionID: UUID? = nil, kind: TerminalNotificationRecord.Kind = .terminal,
        eventKey: String? = nil, isFailure: Bool = false, notify: Bool = true
    ) {
        post(
            message: message, target: Self.target(for: sessionID), kind: kind,
            eventKey: eventKey, isFailure: isFailure, isPending: false, notify: notify)
    }

    func postOutputTrigger(label: String, session: TerminalSession, commandID: UUID) {
        var target = Self.target(for: session)
        // The shell can supply titles. Keep routing IDs without persisting those strings.
        target.projectName = nil
        target.tabName = nil
        post(
            message: label, target: target, kind: .command,
            eventKey: "output-trigger:\(commandID)", isFailure: false, isPending: false, notify: true)
    }

    private func post(
        message: String, target: TerminalNotificationTarget, kind: TerminalNotificationRecord.Kind,
        eventKey: String?, isFailure: Bool, isPending: Bool, notify: Bool
    ) {
        let result = history.note(
            message: message, target: target, kind: kind, eventKey: eventKey,
            isFailure: isFailure, isPending: isPending)
        guard notify, result.isNew, let record = result.record else { return }
        let preference: DeliveryPreference =
            kind == .agent
            ? (isPending ? .agentAttention : .agentCompletion) : .unrestricted
        guard allowsDelivery(preference, target: record.target) else { return }
        if history.isLoading {
            waitingForHistory = Array(
                (waitingForHistory + [(record.eventKey, preference)])
                    .suffix(TerminalNotificationHistoryStore.maximumRecords))
        } else {
            requestDelivery(.init(id: record.id, preference: preference))
        }
    }

    func agentChanged(in session: TerminalSession, previous: ZshellAgentStatus?) {
        guard !session.hasExited, session.remoteConnection == nil || session.remoteStatus?.state == .connected else {
            terminalClosed(session)
            return
        }
        let owner = session.agentObservation.integrationOwner ?? session.agentObservation.programReport?.owner
        let identity =
            owner.map { "\($0.pid):\($0.startedSeconds):\($0.startedMicroseconds)" }
            ?? session.agentStatus?.processID.map { String($0) } ?? "agent"
        // A stale program report can outlive a native agent started in the same
        // pane; its done phase only applies while the report owns the status.
        let localReportPhase =
            session.agentStatus?.authority == .report
            ? session.agentObservation.programReport?.report.activityPhase : nil
        let sample = AgentSample(
            target: Self.target(for: session), status: session.agentStatus, previous: previous,
            isFocused: (TerminalManager.automationIsSessionFocused(session.id) || session.surface.hasEffectiveTerminalFocus)
                && session.surface.window?.isMiniaturized != true,
            owner: identity,
            remoteGeneration: session.remoteStatus?.agentStatus?.generation,
            reportedPhase: session.remoteStatus?.agentStatus.flatMap { ZshellAgentPhase(rawValue: $0.phase) }
                ?? localReportPhase)
        if history.isLoading {
            let existing = loadingAgents[sample.target.sourceKey]
            if let generation = sample.remoteGeneration, let latest = existing?.remoteGeneration, generation < latest { return }
            if loadingAgents.count < TerminalNotificationHistoryStore.maximumEpisodes || existing != nil {
                loadingAgents[sample.target.sourceKey] = sample
            }
            return
        }
        observe(sample)
    }

    private func observe(_ sample: AgentSample) {
        let source = sample.target.sourceKey
        if let generation = sample.remoteGeneration {
            if let latest = remoteGenerations[source], generation < latest { return }
            remoteGenerations[source] = generation
        }
        guard let status = sample.status else {
            history.resolvePending(sourceKey: source)
            // The local report was cleared or expired; remote agents keep their
            // generation-keyed episodes for replay deduplication.
            if sample.previous?.authority == .report, sample.remoteGeneration == nil {
                history.endAgentEpisode(sourceKey: source)
            }
            return
        }
        guard status.authority == .integration || status.authority == .report || status.authority == .command else {
            history.resolvePending(sourceKey: source)
            return
        }
        let phase =
            sample.reportedPhase == .done
            ? ZshellAgentPhase.done
            : status.authority == .integration && sample.previous?.authority == .integration
                && status.phase == .idle && (sample.previous?.phase == .working || sample.previous?.phase == .blocked)
                ? .done : status.phase
        guard phase == .blocked || phase == .done else {
            history.resolvePending(sourceKey: source)
            if phase == .working || phase == .created {
                _ = history.agentEventKey(sourceKey: source, signature: "working:\(sample.owner)")
            }
            return
        }
        guard status.authority != .command else { return }
        let attention = status.attention ?? status.tasks.first(where: { $0.phase == .blocked })?.attention
        let taskID = status.tasks.first(where: { $0.phase == .blocked })?.id ?? ""
        let remoteCompletion = phase == .done ? sample.remoteGeneration.map { ":\($0)" } ?? "" : ""
        let signature =
            "\(sample.owner):\(status.kind.rawValue):\(phase.rawValue):\(attention?.rawValue ?? ""):\(taskID)\(remoteCompletion)"
        // A remote completion is identified by its generation, so replaying it
        // from another pane maps to the same record instead of a fresh alert.
        let stableKey = phase == .done ? sample.remoteGeneration.map { "\(source):done:\($0)" } : nil
        let key = history.agentEventKey(sourceKey: source, signature: signature, stableKey: stableKey)
        history.resolvePending(sourceKey: source, exceptEventKey: key)
        let message =
            phase == .blocked
            ? String(localized: "\(status.alias) needs attention")
            : String(localized: "\(status.alias) finished")
        post(
            message: message, target: sample.target, kind: .agent, eventKey: key,
            isFailure: attention == .error, isPending: phase == .blocked, notify: !sample.isFocused)
    }

    func remoteChanged(in session: TerminalSession, status: RemoteRelayStatus) {
        if status.state == .connected {
            agentChanged(in: session, previous: session.agentStatus)
            return
        }
        let target = Self.target(for: session)
        if let other = TerminalManager.connectedRemoteNotificationSession(for: target, excluding: session.id) {
            agentChanged(in: other, previous: other.agentStatus)
        } else {
            remoteGenerations[target.sourceKey] = nil
            history.resolvePending(sourceKey: target.sourceKey)
        }
        if status.state == .exited, let exitCode = status.exitCode, exitCode != 0 {
            post(
                message: String(localized: "Exited with status \(exitCode)"), target: target, kind: .command,
                eventKey: "\(target.sourceKey):exit", isFailure: true, isPending: false, notify: true)
        }
    }

    func terminalClosed(_ session: TerminalSession) {
        let target = Self.target(for: session)
        loadingAgents[target.sourceKey] = nil
        if let other = TerminalManager.connectedRemoteNotificationSession(for: target, excluding: session.id) {
            agentChanged(in: other, previous: other.agentStatus)
        } else {
            remoteGenerations[target.sourceKey] = nil
            history.resolvePending(sourceKey: target.sourceKey)
        }
    }

    private func historyLoaded() {
        let samples = Array(loadingAgents.values)
        loadingAgents.removeAll()
        samples.forEach(observe)
        for record in history.records where record.isPending {
            guard let session = TerminalManager.notificationSession(for: record.target), !session.hasExited,
                session.remoteConnection == nil || session.remoteStatus?.state == .connected,
                let status = session.agentStatus, status.phase == .blocked,
                status.authority == .integration || status.authority == .report
            else {
                history.resolvePending(sourceKey: record.target.sourceKey)
                continue
            }
        }
        let keys = waitingForHistory
        waitingForHistory.removeAll()
        for candidate in keys where !history.wasRestored(eventKey: candidate.eventKey) {
            if let record = history.records.first(where: { $0.eventKey == candidate.eventKey }) {
                requestDelivery(.init(id: record.id, preference: candidate.preference))
            }
        }
    }

    static func allowsProjectNotifications(for sessionID: UUID) -> Bool {
        ZshellAutomationRouter.context(forSession: sessionID).map { !$0.project.notificationsMuted } ?? true
    }

    private static func allowsProjectNotifications(for target: TerminalNotificationTarget) -> Bool {
        // Tabs retain terminal IDs when moved; their current owner decides
        // delivery even if the queued record still names the former project.
        if let id = target.terminalID, let context = ZshellAutomationRouter.context(forSession: id) {
            return !context.project.notificationsMuted
        }
        guard let id = target.projectID else { return true }
        let project = TerminalManager.automationManagers.lazy.flatMap(\.projects).first { $0.id == id }
        return project.map { !$0.notificationsMuted } ?? false
    }

    private func allowsDelivery(_ preference: DeliveryPreference, target: TerminalNotificationTarget) -> Bool {
        switch preference {
        case .unrestricted: break
        case .agentAttention: return AppSettings.shared.notifyOnAgentAttention
        case .agentCompletion:
            guard AppSettings.shared.notifyOnAgentCompletion else { return false }
        }
        return Self.allowsProjectNotifications(for: target)
    }

    private func allowsDelivery(_ candidate: DeliveryCandidate) -> Bool {
        guard let record = history.record(id: candidate.id) else { return false }
        return allowsDelivery(candidate.preference, target: record.target)
    }

    private func requestDelivery(_ candidate: DeliveryCandidate) {
        guard allowsDelivery(candidate) else { return }
        // Only an open permission prompt coalesces to the latest banner; events
        // that arrive during a settings lookup are all still eligible.
        if isRequestingAuthorization {
            deliveryCandidates = [candidate]
        } else {
            deliveryCandidates = Array((deliveryCandidates + [candidate]).suffix(TerminalNotificationHistoryStore.maximumRecords))
        }
        guard !isCheckingSettings, !isRequestingAuthorization else { return }
        isCheckingSettings = true
        delivery.settings { [weak self] settings in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isCheckingSettings = false
                switch settings.status {
                case .allowed:
                    if settings.needsSoundUpgrade { self.requestAuthorization() } else { self.deliverCandidates() }
                case .undetermined: self.requestAuthorization()
                case .denied: self.deliveryCandidates.removeAll()
                }
            }
        }
    }

    func readAuthorization(_ completion: @escaping @Sendable (TerminalNotificationAuthorization) -> Void) {
        delivery.settings(completion)
    }

    func requestAuthorization(_ completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        authorizationCompletions.append(completion)
        requestAuthorization(upgradingExistingAuthorization: true)
    }

    private func requestAuthorization(upgradingExistingAuthorization: Bool = false) {
        guard !isRequestingAuthorization else { return }
        deliveryCandidates.removeAll { !allowsDelivery($0) }
        guard upgradingExistingAuthorization || !deliveryCandidates.isEmpty else { return }
        isRequestingAuthorization = true
        deliveryCandidates = Array(deliveryCandidates.suffix(1))
        delivery.authorize { [weak self] granted in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isRequestingAuthorization = false
                if granted { self.deliverCandidates() } else { self.deliveryCandidates.removeAll() }
                let completions = self.authorizationCompletions
                self.authorizationCompletions.removeAll()
                completions.forEach { $0(granted) }
            }
        }
    }

    private func deliverCandidates() {
        let ids = deliveryCandidates
        deliveryCandidates.removeAll()
        for candidate in ids {
            guard let record = history.record(id: candidate.id), allowsDelivery(candidate.preference, target: record.target),
                !record.isRead
            else { continue }
            delivery.deliver(record)
        }
    }

    @discardableResult
    func open(id: UUID) -> Bool {
        guard let record = history.record(id: id) else { return false }
        markRead(id: id)
        return TerminalManager.revealNotification(target: record.target)
    }

    func revealLatestUnread() async -> Bool {
        await history.waitUntilLoaded()
        for record in history.filtered(.unread).sorted(by: { $0.createdAt > $1.createdAt }) {
            guard TerminalManager.revealNotification(target: record.target) else { continue }
            markRead(id: record.id)
            return true
        }
        return false
    }

    func markRead(id: UUID) { history.markRead(id: id); delivery.remove(ids: [id]) }
    func markAllRead() { delivery.remove(ids: history.records.map(\.id)); history.markAllRead() }
    func remove(id: UUID) { delivery.remove(ids: [id]); history.remove(id: id) }
    func clear() { delivery.remove(ids: history.records.map(\.id)); history.clear() }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let info = response.notification.request.content.userInfo
        let recordID = (info[Self.recordIDKey] as? String).flatMap(UUID.init(uuidString:))
        let sessionID = (info[Self.sessionIDKey] as? String).flatMap(UUID.init(uuidString:))
        Task { @MainActor [weak self] in
            await self?.history.flush()
            if let recordID, let self, self.history.record(id: recordID) != nil {
                if !self.open(id: recordID) { TerminalNotificationCenterController.shared.show() }
            } else if let sessionID {
                TerminalManager.revealSession(id: sessionID)
            } else {
                NSApp.activate(); TerminalNotificationCenterController.shared.show()
            }
        }
        completionHandler()
    }
}
