//
//  ZshellAutomationRouter.swift
//  zshell
//

import AppKit
import Foundation

/// Main-actor command router behind the authenticated Unix socket. A caller's
/// capability resolves to one terminal and therefore one project. Targets are
/// searched only inside that project; no request can reach another window or
/// project by guessing a UUID.
@MainActor
enum ZshellAutomationRouter {
    struct PaneContext {
        let manager: TerminalManager
        let project: Project
        let tab: PaneTab
        let pane: Pane

        var session: TerminalSession? {
            guard case .session(let session) = pane.content else { return nil }
            return session
        }
    }

    static func route(
        _ request: ZshellAutomationRequest,
        callerTerminalID: UUID
    ) async -> ZshellAutomationResponse {
        if let response = await routeCodexNativeHook(request) { return response }
        guard let caller = context(forSession: callerTerminalID) else {
            return failure(
                request, "caller_closed",
                "The terminal that owned this capability is no longer open."
            )
        }

        if let tool = ZshellProjectMCPTool(rawValue: request.method) {
            // A caller can move to a different project while the stdio process remains open.
            let startup = tool == .currentPane && request.params.isEmpty
            let projectID = request.params["project_id"]?.stringValue.flatMap(UUID.init(uuidString:))
            guard startup || (request.params.count == 1 && projectID == caller.project.id) else {
                return failure(request, "project_scope_violation", "The terminal no longer belongs to this MCP server's project.")
            }
            return success(request, mcpSnapshot(tool, caller: caller))
        }

        switch request.method {
        case let method where method.hasPrefix("session."):
            return await ZshellSessionAutomationRouter.route(request, manager: caller.manager, project: caller.project, caller: caller)
        case "protocol.info":
            return success(
                request,
                .object([
                    "version": .number(1),
                    "scope": .string("project"),
                    "current_terminal_id": .string(callerTerminalID.uuidString),
                    "reads_mark_seen": .bool(false),
                    "split_focus_default": .bool(false),
                    "agent_report_lifetime_seconds": .number(ZshellAgentReport.lifetime),
                    "agent_report_max_tasks": .number(Double(ZshellAgentReport.maximumTasks)),
                    "event_stream": .bool(true),
                    "browser_automation": .bool(true),
                    "browser_max_timeout_ms": .number(Double(BrowserAutomation.maximumTimeoutMS)),
                ]))

        case "pane.current":
            return success(request, paneSnapshot(caller, caller: caller))

        case "pane.list":
            return success(
                request,
                .array(
                    projectContexts(caller.project, manager: caller.manager).map {
                        paneSnapshot($0, caller: caller)
                    })
            )

        case "pane.get":
            guard let target = targetPane(request, caller: caller) else {
                return failure(request, "pane_not_found", "No matching pane exists in this project.")
            }
            return success(request, paneSnapshot(target, caller: caller))

        case "pane.split":
            return splitPane(request, caller: caller)

        case "pane.run":
            return runInPane(request, caller: caller)

        case "pane.task":
            return commandTask(request, caller: caller)

        case "pane.send":
            return sendToPane(request, caller: caller)

        case "pane.read":
            return await readPane(request, caller: caller)

        case let method where method.hasPrefix("browser."):
            return await routeBrowser(request, caller: caller)

        case "agent.list":
            let agents = projectContexts(caller.project, manager: caller.manager)
                .compactMap { context -> ZshellJSONValue? in
                    guard context.session?.agentStatus != nil else { return nil }
                    return paneSnapshot(context, caller: caller)
                }
            return success(request, .array(agents))

        case let method where method.hasPrefix("agent.history."):
            return await AgentConversationHistoryRouter.scoped(request, caller: caller)

        case "agent.get":
            guard let target = targetAgent(request, caller: caller) else {
                return failure(request, "agent_not_found", "No matching agent exists in this project.")
            }
            return success(request, paneSnapshot(target, caller: caller))

        case "agent.start":
            return startAgent(request, caller: caller)

        case "agent.prompt":
            return await promptAgent(request, caller: caller)

        case "agent.report":
            return await reportAgent(request, caller: caller)

        case "agent.lifecycle":
            return await reportAgentLifecycle(request, caller: caller)

        case "agent.clear":
            guard request.params.isEmpty, let session = caller.session,
                let peer = request.peerProcessID,
                session.clearAutomationProgram(peerProcessID: peer)
            else {
                return failure(request, "invalid_report_owner", "Only a reporting program can clear its own terminal report.")
            }
            return success(request, paneSnapshot(caller, caller: caller))

        case "agent.session.start":
            guard let session = caller.session else {
                return failure(request, "terminal_required", "The caller is not a terminal pane.")
            }
            guard let value = request.params["identity"],
                let data = try? JSONEncoder().encode(value),
                let identity = try? JSONDecoder().decode(AgentConversationIdentity.self, from: data),
                let pid = request.params["reporter_pid"]?.intValue,
                let reporterPID = Int32(exactly: pid), reporterPID > 1
            else {
                return failure(request, "invalid_agent_session", "A valid provider session identity and reporting process are required.")
            }
            guard
                session.acceptAgentConversation(
                    .init(
                        identity: identity, reporterPID: reporterPID,
                        source: request.params["source"]?.stringValue
                    ), peerProcessID: request.peerProcessID)
            else {
                return failure(
                    request, "agent_session_not_attached", "The reporting agent process does not own this terminal's foreground job.")
            }
            return success(request, .object(["accepted": .bool(true)]))

        case "agent.session.clear":
            guard let session = caller.session,
                let name = request.params["provider"]?.stringValue,
                let provider = AgentConversationIdentity.Provider(rawValue: name),
                let pid = request.params["reporter_pid"]?.intValue,
                let reporterPID = Int32(exactly: pid), reporterPID > 1
            else {
                return failure(request, "invalid_agent_session", "A valid provider and reporting process are required.")
            }
            guard
                session.clearAgentConversation(
                    provider: provider, reporterPID: reporterPID, peerProcessID: request.peerProcessID
                )
            else {
                return failure(
                    request, "agent_session_not_attached", "The reporting agent process does not own this terminal's foreground job.")
            }
            return success(request, .object(["accepted": .bool(true)]))

        default:
            return failure(
                request, "method_not_found",
                "Unknown automation method \(request.method)."
            )
        }
    }

    /// This is the only cross-pane daemon path. The private descriptor still
    /// grants no general reads or input to a process carrying another pane's env.
    static func routeCodexNativeHook(_ request: ZshellAutomationRequest) async -> ZshellAutomationResponse? {
        guard ["agent.session.start", "agent.lifecycle"].contains(request.method),
            let peer = request.peerProcessID,
            CodexDaemonBinding.service(peerPID: peer, reporterPID: peer) != nil
        else { return nil }
        if request.method == "agent.session.start" {
            guard let value = request.params["identity"],
                let data = try? JSONEncoder().encode(value),
                let identity = try? JSONDecoder().decode(AgentConversationIdentity.self, from: data),
                identity.provider == .codex,
                let number = request.params["reporter_pid"]?.intValue,
                let reporter = pid_t(exactly: number), reporter > 1,
                CodexDaemonBinding.accept(
                    .init(
                        identity: identity, reporterPID: reporter,
                        source: request.params["source"]?.stringValue
                    ), peerPID: peer)
            else {
                return failure(
                    request, "invalid_agent_session", "A valid Codex daemon session identity and reporting process are required.")
            }
            return success(request, .object(["accepted": .bool(true)]))
        }
        guard request.params["provider"]?.stringValue == "codex",
            let payload = request.params["event"]?.objectValue,
            (payload["parent_session_id"]?.stringValue ?? "").isEmpty,
            let sessionID = payload["session_id"]?.stringValue,
            let target = CodexDaemonBinding.lifecycleTarget(
                sessionID: sessionID, peerPID: peer, reporterPID: peer
            )
        else {
            return failure(request, "agent_session_not_attached", "The Codex daemon event does not match one live foreground conversation.")
        }
        return await reportAgentLifecycle(request, caller: target, daemonSessionID: sessionID)
    }

    private static func splitPane(
        _ request: ZshellAutomationRequest,
        caller: PaneContext
    ) -> ZshellAutomationResponse {
        guard let target = targetPane(request, caller: caller) else {
            return failure(request, "pane_not_found", "No matching pane exists in this project.")
        }
        guard !target.pane.content.isDiff else {
            return failure(request, "pane_not_splittable", "Diff panes cannot be split.")
        }
        guard let edgeName = request.params["edge"]?.stringValue,
            let edge = paneEdge(edgeName)
        else {
            return failure(
                request, "invalid_params",
                "edge must be one of left, right, top, or bottom."
            )
        }
        let focus = request.params["focus"]?.boolValue ?? false
        let directory = request.params["cwd"]?.stringValue
        if let directory {
            var isDirectory: ObjCBool = false
            guard
                FileManager.default.fileExists(
                    atPath: directory, isDirectory: &isDirectory
                ), isDirectory.boolValue
            else {
                return failure(
                    request, "invalid_directory",
                    "The requested working directory does not exist."
                )
            }
        }
        let argv: [String]?
        if let value = request.params["argv"] {
            guard let arguments = validatedCommandArguments(value) else {
                return failure(
                    request, "invalid_params",
                    "argv must contain 1 to 256 control-free arguments. Direct exit, logout, or exec cannot return command results; use /bin/sh -c for a finite subprocess."
                )
            }
            argv = arguments
        } else {
            argv = nil
        }
        if argv != nil {
            guard case .local = caller.project.location, TerminalSession.canLaunchCommandTaskShell else {
                return failure(request, "command_wait_unsupported", unsupportedCommandWaitMessage)
            }
            guard TerminalCommandTaskStore.shared.canSubmit else {
                return failure(request, "task_limit", commandTaskLimitMessage)
            }
        }

        guard
            let created = caller.project.automationSplitTerminal(
                beside: target.pane.id,
                toward: edge,
                directory: directory,
                focus: focus,
                // A requested argv needs the integrated shell; a matching
                // profile's startup program would leave the task unsupported.
                usesConfiguredStartupCommand: argv == nil
            )
        else {
            return failure(request, "pane_not_splittable", "The target pane could not be split.")
        }
        if focus { TerminalManager.revealSession(id: created.session.id) }
        let context = PaneContext(
            manager: caller.manager,
            project: caller.project,
            tab: created.tab,
            pane: created.pane
        )
        guard let argv else { return success(request, paneSnapshot(context, caller: caller)) }
        let task = TerminalCommandTaskStore.shared.submit(
            argv: argv, projectID: caller.project.id, paneID: created.pane.id,
            session: created.session, afterShellStartup: true
        )
        return success(request, paneWithTask(context, caller: caller, task: task))
    }

    private static func runInPane(
        _ request: ZshellAutomationRequest,
        caller: PaneContext
    ) -> ZshellAutomationResponse {
        guard let target = targetPane(request, caller: caller),
            let session = target.session
        else {
            return failure(request, "terminal_required", "The target pane is not a terminal.")
        }
        guard !session.isReadOnly else { return readOnlyFailure(request) }
        if request.params["require_command_result"]?.boolValue == true,
            session.id == caller.session?.id
        {
            return failure(request, "wait_deadlock", commandWaitDeadlockMessage)
        }
        guard session.isShellAvailableForAutomation else {
            if request.params["require_command_result"]?.boolValue == true,
                session.surface.foregroundPid != session.shellPid,
                let foregroundPID = session.surface.foregroundPid,
                let executable = processExecutablePath(pid: foregroundPID),
                ["zsh", "bash", "fish", "sh"].contains((executable as NSString).lastPathComponent)
            {
                return failure(request, "command_wait_unsupported", unsupportedCommandWaitMessage)
            }
            return failure(
                request, "shell_busy",
                "The target terminal does not have an available foreground shell."
            )
        }
        guard let argv = validatedCommandArguments(request.params["argv"]) else {
            return failure(
                request, "invalid_params",
                "argv must contain 1 to 256 control-free arguments. Direct exit, logout, or exec cannot return command results; use /bin/sh -c for a finite subprocess."
            )
        }
        guard !TerminalCommandTaskStore.shared.hasActiveTask(terminalID: session.id) else {
            return failure(request, "shell_busy", commandTaskBusyMessage)
        }
        if session.isCommandTaskShellReady {
            guard TerminalCommandTaskStore.shared.canSubmit else {
                return failure(request, "task_limit", commandTaskLimitMessage)
            }
            let task = TerminalCommandTaskStore.shared.submit(
                argv: argv, projectID: caller.project.id, paneID: target.pane.id,
                session: session
            )
            return success(request, paneWithTask(target, caller: caller, task: task))
        }
        if request.params["require_command_result"]?.boolValue == true {
            return failure(request, "command_wait_unsupported", unsupportedCommandWaitMessage)
        }
        if session.supportsCommandTaskShellIntegration,
            session.surface.foregroundPid == session.shellPid
        {
            return failure(request, "shell_not_ready", unsupportedCommandWaitMessage)
        }
        let task = TerminalCommandTaskStore.shared.recordUnsupported(
            argv: argv, projectID: caller.project.id, paneID: target.pane.id, terminalID: session.id
        )
        let command = argv.map(shellQuote).joined(separator: " ")
        guard session.sendCommand(command), session.sendEnter() else { return inputFailure(request, session: session) }
        return success(request, paneWithTask(target, caller: caller, task: task))
    }

    private static var unsupportedCommandWaitMessage: String {
        TerminalCommandTaskStore.unsupportedMessage
    }

    private static var commandTaskBusyMessage: String {
        String(localized: "This terminal already has a pending or running command task.")
    }

    private static var commandTaskLimitMessage: String {
        String(localized: "Zshell already has 64 pending or running command tasks. Wait for one to finish before starting another.")
    }

    private static var commandWaitDeadlockMessage: String {
        String(localized: "A command cannot wait for its own terminal. Run or wait from another pane, or create a split with --wait.")
    }

    private static func validatedCommandArguments(_ value: ZshellJSONValue?) -> [String]? {
        guard let argv = stringArray(value), !argv.isEmpty, argv.count <= 256,
            !argv[0].isEmpty,
            !TerminalCommandTaskShellIntegration.replacesOriginalShell(argv),
            argv.allSatisfy({ $0.utf8.count <= 16_384 && isSafeShellArgument($0) }),
            argv.map(TerminalSession.shellQuote).joined(separator: " ").utf8.count <= 65_536
        else { return nil }
        return argv
    }

    private static func paneWithTask(
        _ target: PaneContext, caller: PaneContext, task: TerminalCommandTask
    ) -> ZshellJSONValue {
        var value = paneSnapshot(target, caller: caller).objectValue ?? [:]
        value["task_id"] = .string(task.id.uuidString)
        value["task"] = task.json
        return .object(value)
    }

    private static func commandTask(
        _ request: ZshellAutomationRequest, caller: PaneContext
    ) -> ZshellAutomationResponse {
        guard let value = request.params["task_id"]?.stringValue,
            let id = UUID(uuidString: value)
        else {
            return failure(request, "invalid_params", "task_id must be a command task UUID.")
        }
        guard let task = TerminalCommandTaskStore.shared.task(id: id, projectID: caller.project.id) else {
            return failure(
                request, "task_not_found",
                String(
                    localized:
                        "No matching command task is retained in this project. The task may belong to another project, have expired, or predate this app session."
                ))
        }
        if let target = context(forSession: task.terminalID), target.project.id != caller.project.id {
            return failure(
                request, "task_not_found",
                String(
                    localized:
                        "No matching command task is retained in this project. The task may belong to another project, have expired, or predate this app session."
                ))
        }
        if request.params["wait"]?.boolValue == true, !task.state.isTerminal,
            task.terminalID == caller.session?.id
        {
            return failure(request, "wait_deadlock", commandWaitDeadlockMessage)
        }
        return success(
            request,
            .object([
                "task_id": .string(id.uuidString),
                "task": task.json,
            ]))
    }

    static func commandTaskIsInOriginalProject(_ task: TerminalCommandTask) -> Bool {
        context(forSession: task.terminalID)?.project.id == task.projectID
    }

    private static func sendToPane(
        _ request: ZshellAutomationRequest,
        caller: PaneContext
    ) -> ZshellAutomationResponse {
        guard let target = targetPane(request, caller: caller),
            let session = target.session
        else {
            return failure(request, "terminal_required", "The target pane is not a terminal.")
        }
        guard !session.isReadOnly else { return readOnlyFailure(request) }
        guard let text = request.params["text"]?.stringValue,
            text.utf8.count <= 262_144
        else {
            return failure(
                request, "invalid_params",
                "text is required and is limited to 256 KiB."
            )
        }
        guard session.sendCommand(text) else { return inputFailure(request, session: session) }
        if request.params["enter"]?.boolValue == true {
            guard session.sendEnter() else { return inputFailure(request, session: session) }
        }
        return success(request, paneSnapshot(target, caller: caller))
    }

    private static func readPane(
        _ request: ZshellAutomationRequest,
        caller: PaneContext
    ) async -> ZshellAutomationResponse {
        guard let callerSessionID = caller.session?.id else {
            return failure(
                request, "caller_closed",
                "The terminal that owned this capability is no longer open."
            )
        }
        guard let target = targetPane(request, caller: caller),
            let session = target.session
        else {
            return failure(request, "terminal_required", "The target pane is not a terminal.")
        }
        let targetPaneID = target.pane.id
        let targetSessionID = session.id
        let lines = min(max(request.params["lines"]?.intValue ?? 80, 1), 500)
        let columns = min(max(request.params["columns"]?.intValue ?? 400, 1), 2_000)
        do {
            let text = try await session.automationReadText(
                maxLines: lines,
                maxColumns: columns,
                requireIdleAgentForHistory:
                    request.params["require_idle_agent"]?.boolValue == true
            )
            guard let currentCaller = context(forSession: callerSessionID) else {
                return failure(
                    request, "caller_closed",
                    "The terminal that owned this capability is no longer open."
                )
            }
            guard let currentTarget = targetPane(request, caller: currentCaller),
                currentTarget.pane.id == targetPaneID,
                currentTarget.session?.id == targetSessionID
            else {
                return failure(
                    request, "pane_not_found",
                    "No matching pane exists in this project."
                )
            }
            return success(
                request,
                .object([
                    "pane": paneSnapshot(currentTarget, caller: currentCaller),
                    "text": .string(text),
                    "lines": .number(Double(lines)),
                    "columns": .number(Double(columns)),
                ]))
        } catch ZshellAutomationReadError.agentNotIdle {
            return failure(
                request,
                "agent_not_idle",
                "Alternate-screen transcript history is available only after the agent settles. Wait for idle or done, then read again."
            )
        } catch {
            return failure(
                request,
                "read_failed",
                "Zshell could not read the terminal transcript."
            )
        }
    }

    private static func startAgent(
        _ request: ZshellAutomationRequest,
        caller: PaneContext
    ) -> ZshellAutomationResponse {
        guard let target = targetPane(request, caller: caller),
            let session = target.session
        else {
            return failure(request, "terminal_required", "The target pane is not a terminal.")
        }
        guard !session.isReadOnly else { return readOnlyFailure(request) }
        guard session.isShellAvailableForAutomation else {
            return failure(
                request, "shell_busy",
                "Agents can start only in an existing terminal with an available shell."
            )
        }
        guard !TerminalCommandTaskStore.shared.hasActiveTask(terminalID: session.id) else {
            return failure(request, "shell_busy", commandTaskBusyMessage)
        }
        guard session.agentStatus == nil else {
            return failure(
                request, "agent_already_declared",
                "This terminal already has an active or pending agent."
            )
        }
        guard let alias = request.params["alias"]?.stringValue,
            isValidAlias(alias)
        else {
            return failure(
                request, "invalid_alias",
                "alias must be 1 to 64 ASCII letters, numbers, dots, underscores, or hyphens."
            )
        }
        guard let kindName = request.params["kind"]?.stringValue,
            let kind = ZshellAgentKind(rawValue: kindName), kind != .program
        else {
            return failure(
                request, "invalid_agent_kind",
                "Supported kinds: \(ZshellAgentKind.allCases.filter { $0 != .program }.map(\.rawValue).joined(separator: ", "))."
            )
        }
        let duplicate = caller.project.sessions.contains {
            $0.id != session.id && $0.agentStatus?.alias == alias
        }
        guard !duplicate else {
            return failure(
                request, "alias_in_use",
                "Another agent in this project already uses alias \(alias)."
            )
        }
        let extra = stringArray(request.params["argv"]) ?? []
        guard extra.count <= 128,
            extra.allSatisfy({
                $0.utf8.count <= 16_384 && isSafeShellArgument($0)
            })
        else {
            return failure(
                request, "invalid_params",
                "Agent arguments exceed the protocol limits or contain terminal control characters."
            )
        }

        let command = ([kind.executable] + extra).map(shellQuote).joined(separator: " ")
        guard session.sendCommand(command), session.sendEnter() else { return inputFailure(request, session: session) }
        session.declareAutomationAgent(alias: alias, kind: kind)
        if request.params["focus"]?.boolValue == true {
            TerminalManager.revealSession(id: session.id)
        }
        return success(request, paneSnapshot(target, caller: caller))
    }

    private static func promptAgent(
        _ request: ZshellAutomationRequest,
        caller: PaneContext
    ) async -> ZshellAutomationResponse {
        guard let callerSession = caller.session else {
            return failure(request, "caller_closed", "The terminal that owned this capability is no longer open.")
        }
        guard let target = targetAgent(request, caller: caller),
            let session = target.session,
            let status = session.agentStatus
        else {
            return failure(request, "agent_not_found", "No matching agent exists in this project.")
        }
        guard !session.isReadOnly else { return readOnlyFailure(request) }
        let inputGeneration = session.surface.inputGeneration
        let foregroundPID = session.surface.foregroundPid
        guard
            status.phase == .created
                || status.phase == .working
                || status.phase == .idle
                || status.phase == .done
        else {
            return failure(
                request, "agent_not_ready",
                "\(status.alias) is \(status.phase.rawValue); guarded prompts require created, working, idle, or done. Use +pane send for explicit raw input."
            )
        }
        guard session.isAutomationAgentRunning(kind: status.kind) else {
            return failure(
                request, "agent_not_running",
                "\(status.alias) has exited; start it again before sending a guarded prompt."
            )
        }
        guard let prompt = request.params["text"]?.stringValue,
            !prompt.isEmpty, prompt.utf8.count <= 262_144,
            isSafePromptText(prompt)
        else {
            return failure(
                request, "invalid_prompt",
                "Prompt text must be non-empty, contain no terminal control characters, and fit within 256 KiB."
            )
        }

        let startedTurn = status.phase != .working && session.remoteConnection == nil && session.remotePasteTarget == nil
        let turnID: UUID?
        if startedTurn {
            turnID = await AgentTurnReviewStore.shared.begin(
                sessionID: session.id, alias: status.alias,
                directory: session.currentDirectoryPath, event: .guardedPrompt
            )
        } else {
            turnID = nil
        }
        func abortStartedTurn() {
            if let turnID {
                AgentTurnReviewStore.shared.abort(sessionID: session.id, turnID: turnID)
            }
        }
        // Snapshot capture can suspend while panes move or another agent takes this terminal.
        guard let currentCaller = context(forSession: callerSession.id), currentCaller.session === callerSession else {
            abortStartedTurn()
            return failure(request, "caller_closed", "The terminal that owned this capability is no longer open.")
        }
        guard let currentTarget = targetAgent(request, caller: currentCaller),
            currentTarget.pane.id == target.pane.id, currentTarget.session === session,
            let currentStatus = session.agentStatus,
            currentStatus.alias == status.alias, currentStatus.kind == status.kind,
            currentStatus.processID == status.processID, currentStatus.recognitionID == status.recognitionID,
            session.surface.foregroundPid == foregroundPID
        else {
            abortStartedTurn()
            return failure(request, "agent_not_found", "No matching agent exists in this project.")
        }
        guard [.created, .working, .idle, .done].contains(currentStatus.phase) else {
            abortStartedTurn()
            return failure(request, "agent_not_ready", "The agent is no longer ready for a guarded prompt.")
        }
        guard !session.isReadOnly, session.surface.inputGeneration == inputGeneration else {
            abortStartedTurn()
            return readOnlyFailure(request)
        }
        guard !session.hasExited, session.isAutomationAgentRunning(kind: status.kind) else {
            if let turnID {
                AgentTurnReviewStore.shared.abort(sessionID: session.id, turnID: turnID)
            } else if !startedTurn, session.remoteConnection == nil, session.remotePasteTarget == nil {
                AgentTurnReviewStore.shared.abort(sessionID: session.id)
            }
            return failure(request, "agent_not_running", "The agent exited before the prompt was submitted.")
        }
        if startedTurn {
            // Ensure a superseded prompt never sends input after a concurrent call starts a newer turn.
            guard let turnID, AgentTurnReviewStore.shared.isActiveTurn(turnID, for: session.id) else {
                return failure(request, "agent_not_ready", "Another prompt superseded this review snapshot.")
            }
        }
        let normalized =
            prompt
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let input = normalized.contains("\n") ? "\u{1b}[200~" + normalized + "\u{1b}[201~" : normalized
        guard session.sendCommand(input), session.sendEnter() else {
            abortStartedTurn()
            return inputFailure(request, session: session)
        }
        session.markAutomationAgentPrompted()
        return success(request, paneSnapshot(currentTarget, caller: currentCaller))
    }

    private static func reportAgent(
        _ request: ZshellAutomationRequest,
        caller: PaneContext
    ) async -> ZshellAutomationResponse {
        guard let session = caller.session else {
            return failure(request, "terminal_required", "The caller is not a terminal pane.")
        }
        if let last = session.agentObservation.lastProgramReportAt,
            Date().timeIntervalSince(last) < 0.1
        {
            return failure(request, "report_rate_limited", "Program reports are limited to 10 updates per second.")
        }
        let report: ZshellAgentReport
        do { report = try ZshellAgentReport(params: request.params) } catch {
            return failure(request, "invalid_params", String(describing: error))
        }
        guard
            !caller.project.sessions.contains(where: {
                $0.id != session.id && $0.agentStatus?.alias == report.name
            })
        else {
            return failure(request, "alias_in_use", "Another agent or program in this project already uses that name.")
        }
        guard let peer = request.peerProcessID,
            let ownerNumber = request.params["process_id"]?.intValue,
            let owner = pid_t(exactly: ownerNumber),
            session.reportAutomationProgram(report, ownerPID: owner, peerProcessID: peer)
        else {
            return failure(
                request, "invalid_report_owner",
                "process_id must be a live ancestor of the reporting client inside this terminal."
            )
        }
        return success(request, paneSnapshot(caller, caller: caller))
    }

    private static func readOnlyFailure(_ request: ZshellAutomationRequest) -> ZshellAutomationResponse {
        failure(request, "terminal_read_only", TerminalReadOnlyController.rejectionMessage)
    }

    private static func inputFailure(_ request: ZshellAutomationRequest, session: TerminalSession) -> ZshellAutomationResponse {
        session.isReadOnly
            ? readOnlyFailure(request)
            : failure(request, "terminal_unavailable", "The target terminal is not accepting input.")
    }

    private static func reportAgentLifecycle(
        _ request: ZshellAutomationRequest,
        caller: PaneContext,
        daemonSessionID: String? = nil
    ) async -> ZshellAutomationResponse {
        guard let session = caller.session,
            let peer = request.peerProcessID,
            let name = request.params["provider"]?.stringValue,
            let provider = ZshellAgentKind(rawValue: name), provider != .program
        else {
            return failure(request, "invalid_lifecycle", "A lifecycle report requires its provider and a terminal process.")
        }
        let phase: ZshellAgentPhase
        let reason: String
        var attention: ZshellAgentAttention?
        var task: ZshellAgentTaskStatus?
        var endsSession = false
        var interrupted = false
        var hookEvent: String?
        if provider == .codex || provider == .claude {
            guard let payload = request.params["event"]?.objectValue,
                let event = ZshellAgentLifecycleEvent.parse(provider: provider, payload: payload),
                event.belongs(to: session.agentResume, provider: provider)
            else {
                return failure(request, "invalid_lifecycle", "Unsupported provider lifecycle event.")
            }
            phase = event.phase
            reason = event.reason
            attention = event.attention
            task = event.task
            endsSession = event.endsSession
            interrupted = event.interrupted
            hookEvent = payload["hook_event_name"]?.stringValue
        } else {
            guard [.pi, .opencode, .grok].contains(provider),
                let name = request.params["state"]?.stringValue,
                let value = ZshellAgentPhase(rawValue: name),
                [.working, .blocked, .idle].contains(value)
            else {
                return failure(request, "invalid_lifecycle", "Unsupported provider lifecycle state.")
            }
            phase = value
            reason = "\(provider.displayName) lifecycle integration"
            if let value = request.params["attention"]?.stringValue {
                guard phase == .blocked, let parsed = ZshellAgentAttention(rawValue: value) else {
                    return failure(request, "invalid_lifecycle", "Invalid attention reason.")
                }
                attention = parsed
            }
        }
        guard
            session.reportAutomationAgent(
                phase: phase, reason: reason, provider: provider, peerProcessID: peer,
                attention: attention, task: task, endsSession: endsSession,
                daemonSessionID: daemonSessionID, interrupted: interrupted
            )
        else {
            return failure(
                request, "agent_not_recognized",
                "Native lifecycle reports require a live matching provider ancestor in this terminal."
            )
        }
        guard task == nil, session.remoteConnection == nil, session.remotePasteTarget == nil else {
            return success(request, paneSnapshot(caller, caller: caller))
        }
        // Tool and authentication notifications also report working or idle.
        // Only root prompt and stop events delimit a complete native turn.
        if interrupted || endsSession || hookEvent == "SessionStart" || hookEvent == "StopFailure" {
            AgentTurnReviewStore.shared.abort(sessionID: session.id)
        } else if phase == .working, hookEvent == nil || hookEvent == "UserPromptSubmit", let status = session.agentStatus {
            await AgentTurnReviewStore.shared.begin(
                sessionID: session.id, alias: status.alias,
                directory: session.currentDirectoryPath, event: hookEvent == nil ? .working : .nativePrompt
            )
        } else if phase == .idle || phase == .done, hookEvent == nil || hookEvent == "Stop" {
            await AgentTurnReviewStore.shared.finish(sessionID: session.id)
        } else if phase == .unknown {
            AgentTurnReviewStore.shared.abort(sessionID: session.id)
        }
        return success(request, paneSnapshot(caller, caller: caller))
    }

    private static func targetPane(
        _ request: ZshellAutomationRequest,
        caller: PaneContext
    ) -> PaneContext? {
        guard let value = request.params["pane_id"] else { return caller }
        guard let string = value.stringValue, let id = UUID(uuidString: string) else {
            return nil
        }
        return projectContexts(caller.project, manager: caller.manager)
            .first { $0.pane.id == id }
    }

    private static func targetAgent(
        _ request: ZshellAutomationRequest,
        caller: PaneContext
    ) -> PaneContext? {
        if request.params["pane_id"] != nil {
            guard let pane = targetPane(request, caller: caller),
                pane.session?.agentStatus != nil
            else { return nil }
            return pane
        }
        if let alias = request.params["alias"]?.stringValue {
            return projectContexts(caller.project, manager: caller.manager).first {
                $0.session?.agentStatus?.alias == alias
            }
        }
        return caller.session?.agentStatus == nil ? nil : caller
    }

    static func context(forSession id: UUID) -> PaneContext? {
        for manager in TerminalManager.automationManagers {
            for project in manager.projects {
                for tab in project.tabs {
                    for pane in tab.allPanes {
                        guard case .session(let session) = pane.content,
                            session.id == id
                        else { continue }
                        return PaneContext(
                            manager: manager, project: project, tab: tab, pane: pane
                        )
                    }
                }
            }
        }
        return nil
    }

    static func projectContexts(
        _ project: Project,
        manager: TerminalManager
    ) -> [PaneContext] {
        project.tabs.flatMap { tab in
            tab.allPanes.map {
                PaneContext(manager: manager, project: project, tab: tab, pane: $0)
            }
        }
    }

    private static func mcpSnapshot(_ tool: ZshellProjectMCPTool, caller: PaneContext) -> ZshellJSONValue {
        if tool == .currentPane {
            return paneSnapshot(caller, caller: caller, metadataOnly: true)
        }
        let limit = 64
        let contexts = projectContexts(caller.project, manager: caller.manager).lazy.filter {
            tool == .listPanes || $0.session?.agentStatus != nil
        }
        let page = Array(contexts.prefix(limit + 1))
        return .object([
            tool == .listPanes ? "panes" : "agents": .array(
                page.prefix(limit).map { paneSnapshot($0, caller: caller, metadataOnly: true) }),
            "truncated": .bool(page.count > limit),
        ])
    }

    static func paneSnapshot(
        _ context: PaneContext,
        caller: PaneContext?,
        metadataOnly: Bool = false
    ) -> ZshellJSONValue {
        let contentKind: String =
            switch context.pane.content {
            case .session: "terminal"
            case .file: "file"
            case .browser: "browser"
            case .diff: "diff"
            }
        var object: [String: ZshellJSONValue] = [
            "project_id": .string(context.project.id.uuidString),
            "tab_id": .string(context.tab.id.uuidString),
            "pane_id": .string(context.pane.id.uuidString),
            "content": .string(contentKind),
            "is_caller": .bool(context.pane.id == caller?.pane.id),
            "is_focused": .bool(
                context.manager.selectedProjectID == context.project.id
                    && context.project.selectedTabID == context.tab.id
                    && context.tab.focusedPaneID == context.pane.id
            ),
        ]
        if let session = context.session {
            object["terminal_id"] = .string(session.id.uuidString)
            object["shell_available"] = .bool(session.isShellAvailableForAutomation)
            object["exited"] = .bool(session.hasExited)
            object["read_only"] = .bool(session.isReadOnly)
            object["agent"] = session.agentStatus.map { agentSnapshot($0, metadataOnly: metadataOnly) } ?? .null
        }
        if metadataOnly { return .object(object) }
        object["project_name"] = .string(context.project.name)
        object["title"] = .string(context.pane.content.title)
        if let session = context.session {
            object["cwd"] = .string(session.currentDirectoryPath)
            object["worktree"] = session.worktree?.snapshot ?? .null
        }
        if case .browser(let browser) = context.pane.content {
            object["browser_id"] = .string(browser.id.uuidString)
        }
        return .object(object)
    }

    static func agentSnapshot(_ status: ZshellAgentStatus) -> ZshellJSONValue {
        agentSnapshot(status, metadataOnly: false)
    }

    private static func agentSnapshot(_ status: ZshellAgentStatus, metadataOnly: Bool) -> ZshellJSONValue {
        var object: [String: ZshellJSONValue] = [
            "kind": .string(status.kind.rawValue),
            "state": .string(status.phase.rawValue),
            "authority": .string(status.authority.rawValue),
            "unseen": .bool(status.unseen),
            "inferred": .bool(status.authority == .screen),
            "progress": status.progress.map { .number(Double($0)) } ?? .null,
            "attention": status.attention.map { .string($0.rawValue) } ?? .null,
        ]
        if metadataOnly { return .object(object) }
        object["alias"] = .string(status.alias)
        object["recognition_id"] = status.recognitionID.map(ZshellJSONValue.string) ?? .null
        object["name"] = .string(status.displayName)
        object["reason"] = .string(status.reason)
        object["updated_at"] = .string(ISO8601DateFormatter().string(from: status.updatedAt))
        object["process_id"] = status.processID.map { .number(Double($0)) } ?? .null
        object["tasks"] = .array(status.tasks.map(\.snapshot))
        return .object(object)
    }

    private static func paneEdge(_ value: String) -> PaneDropEdge? {
        switch value {
        case "left": return .left
        case "right": return .right
        case "top", "up": return .top
        case "bottom", "down": return .bottom
        default: return nil
        }
    }

    private static func stringArray(_ value: ZshellJSONValue?) -> [String]? {
        guard let values = value?.arrayValue else { return nil }
        let strings = values.compactMap(\.stringValue)
        return strings.count == values.count ? strings : nil
    }

    private static func isValidAlias(_ value: String) -> Bool {
        guard (1 ... 64).contains(value.utf8.count) else { return false }
        return value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (65 ... 90).contains($0)
                || (97 ... 122).contains($0) || $0 == 45 || $0 == 46 || $0 == 95
        }
    }

    private static func isSafePromptText(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x20 && !(0x7F ... 0x9F).contains(scalar.value))
                || scalar.value == 0x0A
                || scalar.value == 0x0D
                || scalar.value == 0x09
        }
    }

    private static func isSafeShellArgument(_ value: String) -> Bool {
        value.unicodeScalars.allSatisfy {
            $0.value >= 0x20 && !(0x7F ... 0x9F).contains($0.value)
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func success(
        _ request: ZshellAutomationRequest,
        _ result: ZshellJSONValue
    ) -> ZshellAutomationResponse {
        .success(id: request.id, result: result)
    }

    private static func failure(
        _ request: ZshellAutomationRequest,
        _ code: String,
        _ message: String
    ) -> ZshellAutomationResponse {
        .failure(id: request.id, code: code, message: message)
    }
}
