import Darwin
import Foundation

enum ZshellAgentKind: String, Sendable {
    case codex, claude, program
    var displayName: String { rawValue }
}

extension ZshellAgentPhase {
    var statusDescription: String { rawValue }
}

enum TerminalReadOnlyController {
    static let rejectionMessage = "Terminal is read-only"
}

@MainActor
final class TerminalSession {
    let id: UUID
    var agentStatus: ZshellAgentStatus?
    var remoteConnection: String?
    var remotePasteTarget: String?
    var isReadOnly = false
    var hasExited = false
    let surface = Surface()
    let currentDirectoryPath = "/fixture"
    let isShellAvailableForAutomation = false
    let worktree: Worktree? = nil
    var runningKind: ZshellAgentKind = .codex
    var input: [String] = []
    var prompted = false

    struct Worktree { var snapshot: ZshellJSONValue { .null } }
    final class Surface {
        var inputGeneration: UInt64 = 0
        var foregroundPid: pid_t? = 100
    }

    init(id: UUID = UUID()) { self.id = id }

    func isAutomationAgentRunning(kind: ZshellAgentKind) -> Bool { !hasExited && runningKind == kind }
    func sendCommand(_ value: String) -> Bool { input.append(value); return true }
    func sendEnter() -> Bool { input.append("ENTER"); return true }
    func markAutomationAgentPrompted() { prompted = true }
}

@MainActor
struct Pane {
    let id = UUID()
    var content: Content
    struct Browser { let id = UUID() }
    enum Content {
        case session(TerminalSession), file, browser(Browser), diff
        var title: String { "Fixture" }
    }
    init(_ session: TerminalSession) { content = .session(session) }
}

@MainActor
final class PaneTab {
    let id = UUID()
    var allPanes: [Pane]
    var focusedPaneID: UUID? { allPanes.first?.id }
    init(_ panes: [Pane]) { allPanes = panes }
}

@MainActor
final class Project {
    let id = UUID()
    let name = "Fixture"
    var tabs: [PaneTab] = []
    var selectedTabID: UUID? { tabs.first?.id }
}

@MainActor
final class TerminalManager {
    static var automationManagers: [TerminalManager] = []
    var projects: [Project] = []
    var selectedProjectID: UUID? { projects.first?.id }
}

@MainActor
final class AgentTurnReviewStore {
    enum StartEvent { case guardedPrompt }
    static let shared = AgentTurnReviewStore()
    var duringBegin: (() -> Void)?
    var started: [UUID] = []
    var aborted: [UUID] = []

    func begin(sessionID: UUID, alias: String, directory: String, event: StartEvent) async {
        started.append(sessionID)
        await Task.yield()
        duringBegin?()
    }

    func abort(sessionID: UUID) { aborted.append(sessionID) }

    func reset() {
        duringBegin = nil
        started = []
        aborted = []
    }
}

@MainActor
final class PromptFixture {
    let manager = TerminalManager()
    let project = Project()
    let otherProject = Project()
    let caller = TerminalSession()
    let target = TerminalSession()
    let replacement = TerminalSession()
    let callerPane: Pane
    let targetPane: Pane
    let replacementPane: Pane
    let callerTab: PaneTab
    let targetTab: PaneTab
    let replacementTab: PaneTab

    init() {
        callerPane = Pane(caller)
        targetPane = Pane(target)
        replacementPane = Pane(replacement)
        callerTab = PaneTab([callerPane])
        targetTab = PaneTab([targetPane])
        replacementTab = PaneTab([replacementPane])
        project.tabs = [callerTab, targetTab]
        manager.projects = [project, otherProject]
        TerminalManager.automationManagers = [manager]
        AgentTurnReviewStore.shared.reset()
        target.agentStatus = status()
        replacement.agentStatus = status()
    }

    func status(
        alias: String = "worker", kind: ZshellAgentKind = .codex, phase: ZshellAgentPhase = .idle,
        processID: pid_t? = 100, recognitionID: String? = "codex", reason: String = "Ready"
    ) -> ZshellAgentStatus {
        ZshellAgentStatus(
            alias: alias, kind: kind, phase: phase, authority: .process,
            reason: reason, updatedAt: Date(), processID: processID,
            unseen: false, progress: nil, attention: nil, tasks: [], recognitionID: recognitionID
        )
    }

    func move(_ tab: PaneTab, from source: Project, to destination: Project) {
        source.tabs.removeAll { $0 === tab }
        destination.tabs.append(tab)
    }

    func request(selector: String, text: String = "follow up") -> ZshellAutomationRequest {
        var params: [String: ZshellJSONValue] = ["text": .string(text)]
        if selector == "pane" { params["pane_id"] = .string(targetPane.id.uuidString) }
        if selector == "alias" { params["alias"] = .string("worker") }
        return ZshellAutomationRequest(
            version: 1, id: "prompt", method: "agent.prompt", token: "fixture",
            terminalID: caller.id.uuidString, params: params
        )
    }
}

@main
struct AgentPromptScopeTests {
    @MainActor
    static func main() async {
        var failures: [String] = []
        var count = 0

        func check(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }

        func run(
            _ name: String, selector: String = "alias", error: String? = nil,
            phase: ZshellAgentPhase = .idle, text: String = "follow up", remote: Bool = false, ssh: Bool = false,
            mutate: @escaping (PromptFixture) -> Void = { _ in }
        ) async {
            count += 1
            let fixture = PromptFixture()
            if remote { fixture.target.remoteConnection = "fixture" }
            if ssh { fixture.target.remotePasteTarget = "fixture" }
            fixture.target.agentStatus = fixture.status(phase: phase)
            AgentTurnReviewStore.shared.duringBegin = { mutate(fixture) }
            let callerID = selector == "self" ? fixture.target.id : fixture.caller.id
            let result = await ZshellAutomationRouter.submit(fixture.request(selector: selector, text: text), callerID: callerID)
            let label = "\(name) [\(selector)]"
            check(result.error?.code == error, "\(label): expected \(error ?? "success"), got \(result.error?.code ?? "success")")
            check(result.ok == (error == nil), "\(label): incorrect success flag")
            check(fixture.replacement.input.isEmpty, "\(label): wrote to replacement agent")
            check(fixture.caller.input.isEmpty, "\(label): wrote to caller")
            if error != nil {
                check(fixture.target.input.isEmpty, "\(label): wrote \(fixture.target.input) after scope/state changed")
                check(!fixture.target.prompted, "\(label): marked rejected prompt as submitted")
                check(AgentTurnReviewStore.shared.aborted == [fixture.target.id], "\(label): left rejected review active")
            } else {
                let normalized = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
                let input = normalized.contains("\n") ? "\u{1b}[200~" + normalized + "\u{1b}[201~" : normalized
                check(fixture.target.input == [input, "ENTER"], "\(label): prompt was not submitted exactly once")
                check(fixture.target.prompted, "\(label): prompt was not marked submitted")
                check(AgentTurnReviewStore.shared.aborted.isEmpty, "\(label): aborted an accepted review")
                let current = ZshellAutomationRouter.context(forSession: fixture.target.id)!
                let snapshot = result.result?.objectValue
                check(snapshot?["project_id"] == .string(current.project.id.uuidString), "\(label): stale project snapshot")
                check(snapshot?["tab_id"] == .string(current.tab.id.uuidString), "\(label): stale tab snapshot")
                check(snapshot?["terminal_id"] == .string(fixture.target.id.uuidString), "\(label): wrong terminal snapshot")
            }
            check(
                AgentTurnReviewStore.shared.started == (phase == .working || remote || ssh ? [] : [fixture.target.id]),
                "\(label): wrong review preparation")
            AgentTurnReviewStore.shared.reset()
        }

        for selector in ["alias", "pane"] {
            await run("unchanged", selector: selector)
            await run("target moved", selector: selector, error: "agent_not_found") {
                $0.move($0.targetTab, from: $0.project, to: $0.otherProject)
            }
            await run("caller moved", selector: selector, error: "agent_not_found") {
                $0.move($0.callerTab, from: $0.project, to: $0.otherProject)
            }
            await run("caller closed", selector: selector, error: "caller_closed") { fixture in
                fixture.project.tabs.removeAll { $0 === fixture.callerTab }
            }
            await run("target closed", selector: selector, error: "agent_not_found") { $0.targetTab.allPanes = [] }
            await run("caller rebound", selector: selector, error: "caller_closed") {
                $0.callerTab.allPanes[0].content = .session($0.replacement)
            }
            await run("caller UUID reused", selector: selector, error: "caller_closed") {
                $0.callerTab.allPanes[0].content = .session(TerminalSession(id: $0.caller.id))
            }
            await run("target rebound", selector: selector, error: "agent_not_found") {
                $0.targetTab.allPanes[0].content = .session($0.replacement)
            }
            await run("session UUID reused", selector: selector, error: "agent_not_found") {
                let replacement = TerminalSession(id: $0.target.id)
                replacement.agentStatus = $0.status()
                $0.targetTab.allPanes[0].content = .session(replacement)
            }
            await run("agent renamed", selector: selector, error: "agent_not_found") { $0.target.agentStatus = $0.status(alias: "another") }
            await run("agent replaced", selector: selector, error: "agent_not_found") {
                $0.target.agentStatus = $0.status(kind: .claude)
                $0.target.runningKind = .claude
            }
            await run("process replaced", selector: selector, error: "agent_not_found") {
                $0.target.agentStatus = $0.status(processID: 200)
                $0.target.surface.foregroundPid = 200
            }
            await run("foreground changed before status refresh", selector: selector, error: "agent_not_found") {
                $0.target.surface.foregroundPid = 200
            }
            await run("recognition changed", selector: selector, error: "agent_not_found") {
                $0.target.agentStatus = $0.status(recognitionID: "custom")
            }
            await run("agent cleared", selector: selector, error: "agent_not_found") { $0.target.agentStatus = nil }
            for phase in [ZshellAgentPhase.blocked, .unknown] {
                await run("agent became \(phase)", selector: selector, error: "agent_not_ready") {
                    $0.target.agentStatus = $0.status(phase: phase)
                }
            }
            await run("metadata refresh", selector: selector) { $0.target.agentStatus = $0.status(reason: "Fresh observation") }
            for phase in [ZshellAgentPhase.created, .working, .done] {
                await run("agent became \(phase)", selector: selector) { $0.target.agentStatus = $0.status(phase: phase) }
            }
            await run("target tab changed inside project", selector: selector) {
                $0.targetTab.allPanes = []
                $0.project.tabs.append(PaneTab([$0.targetPane]))
            }
            await run("caller and target moved together", selector: selector) {
                $0.move($0.callerTab, from: $0.project, to: $0.otherProject)
                $0.move($0.targetTab, from: $0.project, to: $0.otherProject)
            }
            await run("target moved to another window", selector: selector, error: "agent_not_found") { fixture in
                let manager = TerminalManager()
                manager.projects = [fixture.otherProject]
                fixture.manager.projects = [fixture.project]
                TerminalManager.automationManagers.append(manager)
                fixture.move(fixture.targetTab, from: fixture.project, to: fixture.otherProject)
            }
            await run("caller and target moved to another window", selector: selector) { fixture in
                let manager = TerminalManager()
                manager.projects = [fixture.otherProject]
                fixture.manager.projects = [fixture.project]
                TerminalManager.automationManagers.append(manager)
                fixture.move(fixture.callerTab, from: fixture.project, to: fixture.otherProject)
                fixture.move(fixture.targetTab, from: fixture.project, to: fixture.otherProject)
            }
            await run("read-only enabled", selector: selector, error: "terminal_read_only") { $0.target.isReadOnly = true }
            await run("input generation changed", selector: selector, error: "terminal_read_only") {
                $0.target.surface.inputGeneration += 1
            }
            await run("agent exited", selector: selector, error: "agent_not_running") { $0.target.hasExited = true }
            await run("window removed", selector: selector, error: "caller_closed") { _ in TerminalManager.automationManagers = [] }
        }
        await run("alias rebound in original project", error: "agent_not_found") {
            $0.move($0.targetTab, from: $0.project, to: $0.otherProject)
            $0.project.tabs.append($0.replacementTab)
        }
        await run("alias rebound in caller destination", error: "agent_not_found") {
            $0.move($0.callerTab, from: $0.project, to: $0.otherProject)
            $0.otherProject.tabs.append($0.replacementTab)
        }
        for phase in [ZshellAgentPhase.created, .working, .done] {
            await run("allowed \(phase)", phase: phase)
        }
        await run("multiline", text: "one\r\ntwo\rthree")
        await run("remote path must not trigger local capture", remote: true)
        await run("ssh path must not trigger local capture", ssh: true)
        await run("self", selector: "self")
        await run("self moved", selector: "self") { $0.move($0.targetTab, from: $0.project, to: $0.otherProject) }
        await run("self closed", selector: "self", error: "caller_closed") { $0.targetTab.allPanes = [] }

        for failure in failures { print("FAIL: \(failure)") }
        print("Agent prompt scope: \(count) scenarios, \(failures.count) failures")
        if !failures.isEmpty { exit(1) }
    }
}
