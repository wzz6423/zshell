import AppKit
import Foundation
import UserNotifications

@MainActor
final class NotificationDeliveryFixture: TerminalNotificationDelivery {
    var current = TerminalNotificationAuthorization(status: .denied)
    var authorizationRequests = 0
    var settingsRequests = 0
    var authorization: (@Sendable (Bool) -> Void)?
    var delivered: [TerminalNotificationRecord] = []
    var removed: [UUID] = []
    var defersSettings = false
    var pendingSettings: [@Sendable (TerminalNotificationAuthorization) -> Void] = []

    func configure(delegate: any UNUserNotificationCenterDelegate) {}
    func settings(_ completion: @escaping @Sendable (TerminalNotificationAuthorization) -> Void) {
        settingsRequests += 1
        if defersSettings { pendingSettings.append(completion) } else { completion(current) }
    }
    func finishSettings() {
        let callbacks = pendingSettings
        pendingSettings.removeAll()
        callbacks.forEach { $0(current) }
    }
    func authorize(_ completion: @escaping @Sendable (Bool) -> Void) {
        authorizationRequests += 1
        authorization = completion
    }
    func deliver(_ record: TerminalNotificationRecord) { delivered.append(record) }
    func remove(ids: [UUID]) { removed += ids }
}

@main
@MainActor
struct TerminalNotificationServiceTests {
    static func settle() async {
        for _ in 0 ..< 20 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(20))
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        await verifyUnreadJump(in: root)
        let history = TerminalNotificationHistoryStore(url: root.appendingPathComponent("service/records.json"))
        let delivery = NotificationDeliveryFixture()
        let service = TerminalNotificationService(history: history, delivery: delivery)
        await history.flush()
        service.configure()
        await settle()
        for index in 0 ..< 250 { service.post(message: "Event \(index)", sessionID: UUID()) }
        await settle()
        precondition(history.records.count == 200 && delivery.delivered.isEmpty && delivery.authorizationRequests == 0)
        service.markAllRead()
        await history.flush()
        precondition(history.filtered(.unread).isEmpty)
        print("PASS denied system permissions preserve bounded app history and never request authorization")

        delivery.current = .init(status: .undetermined)
        service.post(message: "Permission fixture", sessionID: UUID())
        await settle()
        for index in 0 ..< 300 { service.post(message: "Pending \(index)", sessionID: UUID()) }
        await settle()
        precondition(delivery.authorizationRequests == 1)
        var permissionAnswers: [Bool] = []
        service.requestAuthorization { permissionAnswers.append($0) }
        service.requestAuthorization { permissionAnswers.append($0) }
        precondition(
            delivery.authorizationRequests == 1,
            "The settings page must join an in-flight notification permission prompt")
        delivery.authorization?(true)
        await settle()
        precondition(delivery.delivered.count == 1 && delivery.delivered.last?.message == "Pending 299")
        precondition(permissionAnswers == [true, true], "Every settings requester must receive the shared answer")
        print("PASS permission request storm retains only the latest banner and one authorization request")

        let manualHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("manual/records.json"))
        let manualDelivery = NotificationDeliveryFixture()
        let manualService = TerminalNotificationService(history: manualHistory, delivery: manualDelivery)
        await manualHistory.flush()
        var manualAnswer: Bool?
        manualService.requestAuthorization { manualAnswer = $0 }
        precondition(
            manualDelivery.authorizationRequests == 1,
            "The permissions page must be able to request authorization without posting a notification")
        manualDelivery.authorization?(false)
        await settle()
        precondition(manualAnswer == false && manualDelivery.delivered.isEmpty && manualHistory.records.isEmpty)
        print("PASS explicit permission requests share delivery authorization without manufacturing notifications")

        delivery.current = .init(status: .allowed)
        let session = TerminalSession()
        func update(
            _ phase: ZshellAgentPhase, authority: ZshellAgentStateAuthority = .integration,
            attention: ZshellAgentAttention? = nil, progress: Int? = nil
        ) {
            let previous = session.agentStatus
            session.agentStatus = ZshellAgentStatus(
                alias: "Fixture Agent", kind: .codex, phase: phase,
                authority: authority, reason: "fixture", updatedAt: Date(), processID: nil,
                unseen: phase == .done, progress: progress, attention: attention, tasks: [])
            service.agentChanged(in: session, previous: previous)
        }
        let before = history.records.count
        update(.blocked, authority: .screen, attention: .approval)
        precondition(history.records.count == before && history.filtered(.pending).isEmpty)
        update(.working)
        update(.blocked, attention: .approval)
        let waiting = history.filtered(.pending).first!
        update(.blocked, attention: .approval, progress: 40)
        await settle()
        precondition(history.filtered(.pending).count == 1 && history.filtered(.pending)[0].id == waiting.id)
        service.markRead(id: waiting.id)
        update(.blocked, attention: .approval, progress: 41)
        precondition(history.record(id: waiting.id)?.isRead == true)
        update(.blocked, authority: .screen, attention: .approval)
        precondition(history.filtered(.pending).isEmpty)
        update(.blocked, attention: .approval)
        precondition(history.filtered(.pending).count == 1 && history.record(id: waiting.id)?.isRead == true)
        update(.working)
        precondition(history.filtered(.pending).isEmpty)
        update(.blocked, attention: .error)
        precondition(history.filtered(.failed).contains { $0.kind == .agent })
        update(.working)
        update(.idle)
        precondition(history.records.contains { $0.kind == .agent && $0.message.contains("finished") })
        update(.blocked, attention: .input)
        session.hasExited = true
        service.terminalClosed(session)
        precondition(history.filtered(.pending).isEmpty)
        print(
            "PASS explicit lifecycle: screen hints ignored, progress deduplicated, read state stable, pending resolved, errors classified")

        service.clear()
        let replaySession = TerminalSession()
        replaySession.agentStatus = ZshellAgentStatus(
            alias: "Fixture Agent", kind: .codex, phase: .blocked,
            authority: .report, reason: "fixture", updatedAt: Date(), processID: nil,
            unseen: false, progress: nil, attention: .input, tasks: [])
        service.agentChanged(in: replaySession, previous: nil)
        let record = history.filtered(.pending).first!
        service.markRead(id: record.id)
        await history.flush()
        let resumedHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("service/records.json"))
        let resumedDelivery = NotificationDeliveryFixture()
        let resumedService = TerminalNotificationService(history: resumedHistory, delivery: resumedDelivery)
        await resumedHistory.flush()
        resumedService.agentChanged(in: replaySession, previous: nil)
        precondition(resumedHistory.records.count == 1 && resumedHistory.records[0].isRead)
        resumedService.clear()
        resumedService.agentChanged(in: replaySession, previous: nil)
        precondition(resumedHistory.records.isEmpty)
        await resumedHistory.flush()
        print("PASS persisted agent episode replay neither duplicates read history nor resurrects cleared history")

        let remoteHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("remote/records.json"))
        let remoteService = TerminalNotificationService(history: remoteHistory, delivery: NotificationDeliveryFixture())
        await remoteHistory.flush()
        let host = RemoteHost(id: UUID(), name: "Fixture host")
        let remoteID = UUID()
        let first = TerminalSession(), second = TerminalSession()
        let blocked = ZshellAgentStatus(
            alias: "Remote agent", kind: .codex, phase: .blocked,
            authority: .report, reason: "fixture", updatedAt: Date(), processID: nil,
            unseen: false, progress: nil, attention: .input, tasks: [])
        let connected = RemoteRelayStatus(state: .connected, agentStatus: nil, exitCode: nil)
        let disconnected = RemoteRelayStatus(state: .failed, agentStatus: nil, exitCode: nil)
        for session in [first, second] {
            session.remoteConnection = RemoteConnection(host: host, sessionID: remoteID)
            session.remoteStatus = connected
            session.agentStatus = blocked
        }
        remoteService.agentChanged(in: first, previous: nil)
        let pending = remoteHistory.filtered(.pending).first!
        remoteService.markRead(id: pending.id)
        TerminalManager.connectedRemoteSession = second
        first.remoteStatus = disconnected
        remoteService.remoteChanged(in: first, status: disconnected)
        precondition(remoteHistory.filtered(.pending).count == 1 && remoteHistory.records.count == 1)
        remoteService.terminalClosed(first)
        precondition(remoteHistory.filtered(.pending).count == 1 && remoteHistory.record(id: pending.id)?.isRead == true)
        second.remoteStatus = disconnected
        remoteService.remoteChanged(in: second, status: disconnected)
        precondition(remoteHistory.filtered(.pending).isEmpty)
        second.remoteStatus = connected
        remoteService.remoteChanged(in: second, status: connected)
        precondition(
            remoteHistory.filtered(.pending).count == 1 && remoteHistory.records.count == 1
                && remoteHistory.record(id: pending.id)?.isRead == true)
        let exited = RemoteRelayStatus(state: .exited, agentStatus: nil, exitCode: 7)
        second.remoteStatus = exited
        remoteService.remoteChanged(in: second, status: exited)
        remoteService.remoteChanged(in: second, status: exited)
        precondition(remoteHistory.filtered(.pending).isEmpty && remoteHistory.filtered(.failed).count == 1)
        TerminalManager.connectedRemoteSession = nil
        await remoteHistory.flush()
        print("PASS shared remote disconnect, reconnect, read-state stability, and deduplicated exit")

        let focusHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("focus/records.json"))
        let focusDelivery = NotificationDeliveryFixture()
        focusDelivery.current = .init(status: .allowed)
        let focusService = TerminalNotificationService(history: focusHistory, delivery: focusDelivery)
        await focusHistory.flush()
        let minimized = TerminalSession()
        minimized.surface = Surface(hasEffectiveTerminalFocus: true, window: Window(isMiniaturized: true))
        minimized.agentStatus = blocked
        focusService.agentChanged(in: minimized, previous: nil)
        await settle()
        precondition(focusDelivery.delivered.count == 1 && focusHistory.filtered(.pending).count == 1)
        minimized.surface.window = Window(isMiniaturized: false)
        let previous = minimized.agentStatus
        minimized.agentStatus = ZshellAgentStatus(
            alias: "Remote agent", kind: .codex, phase: .done,
            authority: .report, reason: "fixture", updatedAt: Date(), processID: nil,
            unseen: false, progress: nil, attention: nil, tasks: [])
        focusService.agentChanged(in: minimized, previous: previous)
        await settle()
        precondition(focusDelivery.delivered.count == 1 && focusHistory.records.count == 2)
        await focusHistory.flush()
        print("PASS minimized focused pane delivers a banner while a visible focused pane only records history")

        let burstHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("burst/records.json"))
        let burstDelivery = NotificationDeliveryFixture()
        burstDelivery.current = .init(status: .allowed)
        let burstService = TerminalNotificationService(history: burstHistory, delivery: burstDelivery)
        await burstHistory.flush()
        burstService.post(message: "First command finished", sessionID: UUID())
        burstService.post(message: "Second command finished", sessionID: UUID())
        await settle()
        precondition(burstDelivery.delivered.map(\.message) == ["First command finished", "Second command finished"])
        await burstHistory.flush()
        print("PASS granted permission delivers every banner posted during one settings lookup")

        let preferenceHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("preferences/records.json"))
        let preferenceDelivery = NotificationDeliveryFixture()
        preferenceDelivery.current = .init(status: .allowed)
        let preferenceService = TerminalNotificationService(history: preferenceHistory, delivery: preferenceDelivery)
        await preferenceHistory.flush()
        let preferenceSession = TerminalSession()
        func preferenceEvent(_ phase: ZshellAgentPhase) {
            let previous = preferenceSession.agentStatus
            preferenceSession.agentStatus = ZshellAgentStatus(
                alias: "Preference agent", kind: .codex, phase: phase,
                authority: .integration, reason: "fixture", updatedAt: Date(), processID: nil,
                unseen: phase == .done, progress: nil, attention: phase == .blocked ? .approval : nil, tasks: [])
            preferenceService.agentChanged(in: preferenceSession, previous: previous)
        }
        AppSettings.shared.notifyOnAgentAttention = false
        preferenceEvent(.working)
        preferenceEvent(.blocked)
        await settle()
        precondition(preferenceHistory.filtered(.pending).count == 1 && preferenceDelivery.settingsRequests == 0)
        preferenceEvent(.working)
        preferenceEvent(.done)
        await settle()
        precondition(preferenceDelivery.delivered.count == 1 && preferenceHistory.records.count == 2)
        AppSettings.shared.notifyOnAgentAttention = true
        AppSettings.shared.notifyOnAgentCompletion = false
        preferenceEvent(.working)
        preferenceEvent(.blocked)
        await settle()
        precondition(preferenceDelivery.delivered.count == 2)
        preferenceEvent(.working)
        preferenceEvent(.done)
        await settle()
        precondition(preferenceDelivery.delivered.count == 2 && preferenceHistory.records.count == 4)
        preferenceEvent(.working)
        preferenceEvent(.blocked)
        AppSettings.shared.notifyOnAgentAttention = false
        preferenceEvent(.working)
        await settle()
        precondition(
            preferenceDelivery.delivered.count == 2,
            "queued attention keeps its type after its pending record resolves")
        AppSettings.shared.notifyOnAgentAttention = true
        AppSettings.shared.notifyOnAgentCompletion = true
        await preferenceHistory.flush()
        print("PASS independent agent notification switches preserve history and suppress queued banners after settings change")

        let staleHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("stale/records.json"))
        var staleService = TerminalNotificationService(history: staleHistory, delivery: NotificationDeliveryFixture())
        await staleHistory.flush()
        let staleID = UUID()
        let leading = TerminalSession(), lagging = TerminalSession()
        func remote(_ session: TerminalSession, _ phase: ZshellAgentPhase, generation: UInt64) {
            let previous = session.agentStatus
            session.remoteConnection = RemoteConnection(host: host, sessionID: staleID)
            session.remoteStatus = RemoteRelayStatus(
                state: .connected,
                agentStatus: RemoteAgentStatus(generation: generation, phase: phase.rawValue), exitCode: nil)
            session.agentStatus = ZshellAgentStatus(
                alias: "Remote agent", kind: .codex, phase: phase,
                authority: .report, reason: "fixture", updatedAt: Date(), processID: nil,
                unseen: phase == .done, progress: nil, attention: nil, tasks: [])
            staleService.agentChanged(in: session, previous: previous)
        }
        remote(leading, .done, generation: 4)
        let finished = staleHistory.records.first!
        staleService.markRead(id: finished.id)
        remote(leading, .working, generation: 5)
        remote(lagging, .done, generation: 4)
        precondition(staleHistory.records.count == 1 && staleHistory.records[0].isRead)
        staleService.clear()
        remote(leading, .done, generation: 4)
        precondition(staleHistory.records.isEmpty)
        remote(leading, .done, generation: 6)
        precondition(staleHistory.records.count == 1 && !staleHistory.records[0].isRead)
        staleService.clear()
        await staleHistory.flush()
        // A relaunched app has no generation watermark; the stable key still
        // keeps a replayed, already-cleared completion from coming back.
        let relaunchedHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("stale/records.json"))
        staleService = TerminalNotificationService(history: relaunchedHistory, delivery: NotificationDeliveryFixture())
        await relaunchedHistory.flush()
        remote(lagging, .working, generation: 3)
        remote(lagging, .done, generation: 4)
        precondition(relaunchedHistory.records.isEmpty)
        await relaunchedHistory.flush()
        print("PASS stale remote generations from another pane neither resurrect read nor cleared completions")

        let reportedHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("reported/records.json"))
        let reportedService = TerminalNotificationService(history: reportedHistory, delivery: NotificationDeliveryFixture())
        await reportedHistory.flush()
        let reported = TerminalSession()
        reported.agentObservation.programReport = Observation(
            owner: ProcessIdentity(pid: 41, startedSeconds: 1, startedMicroseconds: 0),
            report: Report(activityPhase: .done))
        func native(_ phase: ZshellAgentPhase, authority: ZshellAgentStateAuthority = .integration, attention: ZshellAgentAttention? = nil)
        {
            let previous = reported.agentStatus
            reported.agentStatus = ZshellAgentStatus(
                alias: "Native Agent", kind: .codex, phase: phase,
                authority: authority, reason: "fixture", updatedAt: Date(), processID: 41,
                unseen: false, progress: nil, attention: attention, tasks: [])
            reportedService.agentChanged(in: reported, previous: previous)
        }
        native(.working)
        native(.blocked, attention: .approval)
        precondition(reportedHistory.filtered(.pending).count == 1)
        precondition(!reportedHistory.records.contains { $0.message.contains("finished") })
        native(.working)
        precondition(reportedHistory.filtered(.pending).isEmpty && reportedHistory.records.count == 1)
        native(.working, authority: .report)
        precondition(reportedHistory.records.contains { $0.message.contains("finished") })
        await reportedHistory.flush()
        print("PASS a live program report does not turn a native agent's working or blocked states into completions")

        let clearedHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("cleared/records.json"))
        let clearedDelivery = NotificationDeliveryFixture()
        clearedDelivery.current = .init(status: .allowed)
        let clearedService = TerminalNotificationService(history: clearedHistory, delivery: clearedDelivery)
        await clearedHistory.flush()
        let program = TerminalSession()
        func report(_ phase: ZshellAgentPhase?) {
            let previous = program.agentStatus
            program.agentStatus = phase.map {
                ZshellAgentStatus(
                    alias: "Program", kind: .codex, phase: $0,
                    authority: .report, reason: "fixture", updatedAt: Date(), processID: 42,
                    unseen: false, progress: nil, attention: .input, tasks: [])
            }
            clearedService.agentChanged(in: program, previous: previous)
        }
        report(.blocked)
        await settle()
        let firstRequest = clearedHistory.filtered(.pending).first!
        clearedService.markRead(id: firstRequest.id)
        report(nil)
        report(.blocked)
        await settle()
        let secondRequest = clearedHistory.filtered(.pending).first!
        precondition(secondRequest.id != firstRequest.id && !secondRequest.isRead)
        precondition(clearedDelivery.delivered.map(\.id) == [firstRequest.id, secondRequest.id])
        await clearedHistory.flush()
        print("PASS clearing a program report ends its episode so an identical new request alerts again")

        let loadingDelivery = NotificationDeliveryFixture()
        loadingDelivery.current = .init(status: .allowed)
        let loadingHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("loading/records.json"))
        let loadingService = TerminalNotificationService(history: loadingHistory, delivery: loadingDelivery)
        precondition(loadingHistory.isLoading)
        for index in 0 ..< 3 { loadingService.post(message: "Before load \(index)", sessionID: UUID()) }
        await loadingHistory.flush()
        await settle()
        precondition(
            Set(loadingDelivery.delivered.map(\.message)) == ["Before load 0", "Before load 1", "Before load 2"],
            "\(loadingDelivery.delivered.map(\.message))")
        print("PASS every banner posted before history finishes loading is delivered after it loads")

        let policyHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("policy/records.json"))
        let policyDelivery = NotificationDeliveryFixture()
        policyDelivery.current = .init(status: .allowed)
        let policyService = TerminalNotificationService(history: policyHistory, delivery: policyDelivery)
        await policyHistory.flush()
        let muted = Project(), audible = Project()
        muted.notificationsMuted = true
        let firstManager = TerminalManager(), secondManager = TerminalManager()
        firstManager.projects = [muted]; secondManager.projects = [audible]
        TerminalManager.automationManagers = [firstManager, secondManager]
        let policySession = TerminalSession(), audibleSession = TerminalSession()
        func assign(_ session: TerminalSession, to project: Project) {
            ZshellAutomationRouter.contexts[session.id] = .init(
                project: project, tab: .init(id: UUID(), displayTitle: nil), pane: .init(id: UUID()), session: session)
        }
        assign(policySession, to: muted); assign(audibleSession, to: audible)
        for kind in [TerminalNotificationRecord.Kind.terminal, .bell, .command] {
            policyService.post(message: "Muted \(kind)", sessionID: policySession.id, kind: kind, isFailure: kind == .command)
        }
        policyService.post(message: "Other project", sessionID: audibleSession.id)
        policyService.post(message: "No project", sessionID: nil)
        await settle()
        precondition(policyHistory.records.count == 5 && policyHistory.filtered(.failed).count == 1)
        precondition(Set(policyDelivery.delivered.map(\.message)) == ["Other project", "No project"])
        precondition(!TerminalNotificationService.allowsProjectNotifications(for: policySession.id))
        print("PASS project UUID mutes terminal, bell and failed commands while preserving history and other identically named projects")

        func policyAgent(_ phase: ZshellAgentPhase, attention: ZshellAgentAttention? = nil) {
            let previous = policySession.agentStatus
            policySession.agentStatus = ZshellAgentStatus(
                alias: "Muted Agent", kind: .codex, phase: phase,
                authority: .integration, reason: "fixture", updatedAt: Date(), processID: nil,
                unseen: phase == .done, progress: nil, attention: attention, tasks: [])
            policyService.agentChanged(in: policySession, previous: previous)
        }
        policyAgent(.working); policyAgent(.done)
        policyAgent(.working); policyAgent(.blocked, attention: .approval)
        policyAgent(.blocked, attention: .approval)
        await settle()
        precondition(policyDelivery.delivered.count == 3 && policyHistory.filtered(.pending).count == 1)
        let approval = policyHistory.filtered(.pending).first!
        precondition(policyDelivery.delivered.last?.id == approval.id)
        policyAgent(.working); policyAgent(.blocked, attention: .error)
        await settle()
        precondition(policyDelivery.delivered.count == 4 && policyDelivery.delivered.last?.isFailure == true)
        policyAgent(.working)
        AppSettings.shared.notifyOnAgentAttention = false
        policyAgent(.blocked, attention: .input)
        await settle()
        precondition(policyDelivery.delivered.count == 4 && policyHistory.filtered(.pending).count == 1)
        AppSettings.shared.notifyOnAgentAttention = true
        print(
            "PASS muted projects still deliver deduplicated approval and error attention, suppress completion, and respect global attention settings"
        )

        muted.notificationsMuted = false
        policyDelivery.defersSettings = true
        policyService.post(message: "Queued before mute", sessionID: policySession.id, kind: .command)
        muted.notificationsMuted = true
        policyDelivery.finishSettings()
        await settle()
        precondition(policyDelivery.delivered.count == 4)
        muted.notificationsMuted = false
        policyService.post(message: "Queued before transfer", sessionID: policySession.id)
        assign(policySession, to: audible)
        audible.notificationsMuted = true
        policyDelivery.finishSettings()
        await settle()
        precondition(policyDelivery.delivered.count == 4)
        audible.notificationsMuted = false
        policyService.post(message: "Live owner beats old project", sessionID: policySession.id)
        firstManager.projects.removeAll()
        policyDelivery.finishSettings()
        await settle()
        precondition(policyDelivery.delivered.last?.message == "Live owner beats old project")
        print("PASS delayed settings delivery rechecks mute and current ownership after a tab moves across windows")

        policyService.post(message: "Queued before close", sessionID: policySession.id)
        ZshellAutomationRouter.contexts[policySession.id] = nil
        secondManager.projects.removeAll()
        policyDelivery.finishSettings()
        await settle()
        precondition(policyDelivery.delivered.count == 5)
        print("PASS closing a project cancels queued ordinary delivery without deleting its history")

        secondManager.projects = [audible]
        assign(policySession, to: audible)
        policyDelivery.current = .init(status: .undetermined)
        policyService.post(message: "Waiting for authorization", sessionID: policySession.id)
        policyDelivery.finishSettings()
        await settle()
        precondition(policyDelivery.authorizationRequests == 1)
        audible.notificationsMuted = true
        policyDelivery.authorization?(true)
        await settle()
        precondition(policyDelivery.delivered.count == 5)
        print("PASS muting during authorization prevents the queued banner after access is granted")

        audible.notificationsMuted = false
        policyService.post(message: "Muted before permission request", sessionID: policySession.id)
        audible.notificationsMuted = true
        policyDelivery.finishSettings()
        await settle()
        precondition(policyDelivery.authorizationRequests == 1)
        print("PASS muting during a settings lookup avoids a new authorization prompt")

        audible.notificationsMuted = false
        policyService.post(message: "Authorization starter", sessionID: policySession.id)
        policyDelivery.finishSettings()
        await settle()
        precondition(policyDelivery.authorizationRequests == 2)
        audible.notificationsMuted = true
        policyAgent(.working); policyAgent(.blocked, attention: .approval)
        policyService.post(message: "Muted ordinary must not replace approval", sessionID: policySession.id)
        policyDelivery.authorization?(true)
        await settle()
        precondition(policyDelivery.delivered.count == 6 && policyDelivery.delivered.last?.isPending == true)
        print("PASS a muted ordinary event cannot displace pending approval during authorization")

        let policyLoadingHistory = TerminalNotificationHistoryStore(url: root.appendingPathComponent("policy-loading/records.json"))
        let policyLoadingDelivery = NotificationDeliveryFixture()
        policyLoadingDelivery.current = .init(status: .allowed)
        let policyLoadingService = TerminalNotificationService(history: policyLoadingHistory, delivery: policyLoadingDelivery)
        audible.notificationsMuted = false
        policyLoadingService.post(message: "Loading command", sessionID: policySession.id, kind: .command)
        audible.notificationsMuted = true
        await policyLoadingHistory.flush()
        await settle()
        precondition(policyLoadingHistory.records.count == 1 && policyLoadingDelivery.delivered.isEmpty)
        precondition(policyLoadingDelivery.settingsRequests == 0)
        await policyHistory.flush()
        TerminalManager.automationManagers.removeAll()
        ZshellAutomationRouter.contexts.removeAll()
        print("PASS history-load completion rechecks current project mute before requesting delivery")
    }

    static func verifyUnreadJump(in root: URL) async {
        let url = root.appendingPathComponent("jump/records.json")
        let saved = TerminalNotificationHistoryStore(url: url)
        let older = TerminalNotificationTarget(terminalID: UUID())
        let latest = TerminalNotificationTarget(terminalID: UUID())
        let unavailable = TerminalNotificationTarget(terminalID: UUID())
        let start = Date(timeIntervalSinceReferenceDate: 123)
        let latestRecord = saved.note(message: "Latest", target: latest, eventKey: "latest", at: start + 2).record!
        let unavailableRecord = saved.note(message: "Closed", target: unavailable, at: start + 3).record!
        await saved.flush()

        let history = TerminalNotificationHistoryStore(url: url)
        let delivery = NotificationDeliveryFixture()
        let service = TerminalNotificationService(history: history, delivery: delivery)
        precondition(history.isLoading)
        history.note(message: "Latest", target: latest, eventKey: "latest", at: start + 2)
        let olderRecord = history.note(message: "Older", target: older, at: start).record!
        TerminalManager.reachableNotificationTargets = [older.terminalID!, latest.terminalID!]
        defer {
            TerminalManager.reachableNotificationTargets = []
            TerminalManager.notificationRevealAttempts = []
        }

        let jumpedLatest = await service.revealLatestUnread()
        precondition(jumpedLatest && delivery.removed == [latestRecord.id])
        precondition(TerminalManager.notificationRevealAttempts == [unavailable.terminalID!, latest.terminalID!])
        precondition(history.filtered(.unread).map(\.id) == [unavailableRecord.id, olderRecord.id])
        precondition(history.records.count == 3 && history.record(id: latestRecord.id)?.isRead == true)

        // Insert an older event after the newer one to exercise chronological selection.
        let earlierRecord = history.note(message: "Earlier", target: latest, at: start - 1).record!
        let jumpedOlder = await service.revealLatestUnread()
        let jumpedEarlier = await service.revealLatestUnread()
        let jumpedUnavailable = await service.revealLatestUnread()
        precondition(jumpedOlder && jumpedEarlier && !jumpedUnavailable)
        precondition(delivery.removed == [latestRecord.id, olderRecord.id, earlierRecord.id])
        precondition(history.filtered(.unread).map(\.id) == [unavailableRecord.id])
        await history.flush()
        print(
            "PASS unread jump waits for persisted history, preserves deduplication, routes in timestamp order, and marks only successful jumps read"
        )
    }
}
