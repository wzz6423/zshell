import AppKit
import Combine

@MainActor
final class AgentContextDraft {
    nonisolated static let maximumBytes = 262_144
    nonisolated static let maximumSources = 64

    struct Source {
        enum Kind { case selection, commandOutput, diff, browserElement, browserSelection, browserConsole }
        let kind: Kind
        let title: String
        let command: String?

        init(kind: Kind, title: String, command: String?) {
            self.kind = kind
            self.title = AgentConversationHistoryRecord.normalizedText(title, maximumBytes: 320) ?? ""
            self.command = AgentConversationHistoryRecord.normalizedText(command, maximumBytes: 320)
        }

        var label: String {
            let kindLabel =
                switch kind {
                case .selection: String(localized: "Selection")
                case .commandOutput: String(localized: "Command Output")
                case .diff: String(localized: "Git Diff", comment: "Source label in an Agent Context Draft.")
                case .browserElement: String(localized: "Browser Element", comment: "Source label in an Agent Context Draft.")
                case .browserSelection: String(localized: "Browser Selection", comment: "Source label in an Agent Context Draft.")
                case .browserConsole: String(localized: "Browser Console", comment: "Source label in an Agent Context Draft.")
                }
            return "\(kindLabel) · \(title)" + (command.map { " · \($0)" } ?? "")
        }
    }

    private(set) var text = ""
    private(set) var sources: [Source] = []
    var target: AgentContextDraftTarget?

    @discardableResult
    func append(_ text: String, source: Source) -> Bool {
        append(text, comment: nil, source: source)
    }

    @discardableResult
    func append(_ text: String, comment: String?, source: Source) -> Bool {
        let trimmedComment = comment?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let entry = trimmedComment.isEmpty ? text : "Comment: \(trimmedComment)\n\n\(text)"
        let separator = self.text.isEmpty ? "" : "\n\n"
        guard !text.isEmpty, sources.count < Self.maximumSources,
            entry.utf8.count + separator.utf8.count <= Self.maximumBytes - self.text.utf8.count
        else { return false }
        self.text += separator + entry
        sources.append(source)
        return true
    }

    @discardableResult
    func edit(_ text: String) -> Bool {
        guard text.utf8.count <= Self.maximumBytes else { return false }
        self.text = text
        if text.isEmpty { sources.removeAll() }
        return true
    }

    @discardableResult
    func copy(to pasteboard: NSPasteboard) -> Bool {
        guard !text.isEmpty else { return false }
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
}

/// A draft points at a local process incarnation or remote session identity and
/// conversation, never the pane's next occupant. Changing focus or moving tabs
/// cannot silently retarget it.
@MainActor
struct AgentContextDraftTarget: Equatable {
    enum Identity: Equatable {
        case local(ZshellAgentProcessIdentity)
        case remote(connectionID: ObjectIdentifier?, hostLabel: String)
    }

    let projectID: UUID
    let terminalID: UUID
    let identity: Identity
    // Paired with ObjectIdentifier so an address reused after deallocation
    // cannot match a new relay session or client.
    private let remoteSessionID: UUID?
    private let remoteClientID: UUID?
    private let remotePasteTarget: RemotePasteTarget?
    let conversation: AgentConversationIdentity?
    let kind: ZshellAgentKind
    let recognitionID: String?
    let alias: String
    let agentName: String
    let tabName: String

    var process: ZshellAgentProcessIdentity? {
        if case let .local(process) = identity { return process }
        return nil
    }

    var isRemote: Bool {
        if case .remote = identity { return true }
        return false
    }

    var remoteHostLabel: String? {
        if case let .remote(_, hostLabel) = identity { return hostLabel }
        return nil
    }

    var name: String {
        switch identity {
        case .local:
            let suffix = String(localized: "Local", comment: "Suffix identifying a local agent target in Agent Context Draft.")
            return "\(agentName) · \(tabName) · \(suffix)"
        case let .remote(_, hostLabel):
            let suffix = String(
                localized: "Remote (\(hostLabel))",
                comment: "Suffix identifying a remote agent target and host label in Agent Context Draft.")
            return "\(agentName) · \(tabName) · \(suffix)"
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.projectID == rhs.projectID && lhs.terminalID == rhs.terminalID
            && lhs.identity == rhs.identity
            && lhs.remoteSessionID == rhs.remoteSessionID
            && lhs.remoteClientID == rhs.remoteClientID
            && lhs.remotePasteTarget == rhs.remotePasteTarget
            && lhs.conversation == rhs.conversation
            && lhs.kind == rhs.kind && lhs.recognitionID == rhs.recognitionID && lhs.alias == rhs.alias
    }

    init?(context: ZshellAutomationRouter.PaneContext) {
        guard let session = context.session, !session.hasExited, !session.isTerminating,
            let status = session.agentStatus
        else { return nil }
        let isRemoteSession = session.remoteConnection != nil || session.remotePasteTarget != nil
        if isRemoteSession {
            if let connection = session.remoteConnection {
                guard (session.remoteStatus ?? connection.status).state != .exited else { return nil }
                guard let hostLabel = Self.remoteHostLabel(for: session), !hostLabel.isEmpty else { return nil }
                identity = .remote(connectionID: ObjectIdentifier(connection), hostLabel: hostLabel)
                remoteSessionID = connection.sessionID
                remoteClientID = connection.clientID
                remotePasteTarget = session.remotePasteTarget
            } else {
                guard let pasteTarget = session.remotePasteTarget, pasteTarget != .unavailable,
                    let hostLabel = Self.remoteHostLabel(for: session), !hostLabel.isEmpty
                else { return nil }
                identity = .remote(connectionID: nil, hostLabel: hostLabel)
                remoteSessionID = nil
                remoteClientID = nil
                remotePasteTarget = pasteTarget
            }
        } else {
            guard let pid = session.surface.foregroundPid,
                let process = ZshellAgentProcessIdentity(pid: pid),
                session.isAutomationAgentRunning(kind: status.kind)
            else { return nil }
            identity = .local(process)
            remoteSessionID = nil
            remoteClientID = nil
            remotePasteTarget = nil
        }
        projectID = context.project.id
        terminalID = session.id
        conversation = session.agentResume
        kind = status.kind
        recognitionID = status.recognitionID
        alias = status.alias
        agentName = AgentConversationHistoryRecord.normalizedText(status.displayName, maximumBytes: 320) ?? status.kind.displayName
        tabName = AgentConversationHistoryRecord.normalizedText(context.tab.displayTitle ?? session.title, maximumBytes: 320) ?? ""
    }

    func context(in project: Project) -> ZshellAutomationRouter.PaneContext? {
        guard project.id == projectID,
            let context = ZshellAutomationRouter.context(forSession: terminalID),
            context.project === project, context.manager.projects.contains(where: { $0 === project }),
            let session = context.session, !session.hasExited, !session.isTerminating,
            session.agentResume == conversation,
            let status = session.agentStatus, status.kind == kind,
            status.alias == alias, status.recognitionID == recognitionID
        else { return nil }
        switch identity {
        case let .local(process):
            guard process.isAlive,
                session.remoteConnection == nil, session.remotePasteTarget == nil,
                session.surface.foregroundPid == process.pid,
                session.isAutomationAgentRunning(kind: kind)
            else { return nil }
        case let .remote(connectionID, hostLabel):
            guard session.remoteConnection != nil || session.remotePasteTarget != nil,
                session.remoteConnection.map(ObjectIdentifier.init) == connectionID,
                session.remoteConnection?.sessionID == remoteSessionID,
                session.remoteConnection?.clientID == remoteClientID,
                session.remotePasteTarget == remotePasteTarget,
                Self.remoteHostLabel(for: session) == hostLabel
            else { return nil }
            if let connection = session.remoteConnection {
                guard (session.remoteStatus ?? connection.status).state != .exited else { return nil }
            } else {
                guard session.remotePasteTarget != .unavailable else { return nil }
            }
        }
        return context
    }

    private static func remoteHostLabel(for session: TerminalSession) -> String? {
        if let connection = session.remoteConnection {
            let name = connection.host.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty {
                return AgentConversationHistoryRecord.normalizedText(name, maximumBytes: 120)
            }
            return AgentConversationHistoryRecord.normalizedText(connection.host.address, maximumBytes: 120)
        }
        if case let .ssh(endpoint, _, _) = session.remotePasteTarget {
            return AgentConversationHistoryRecord.normalizedText(endpoint.destination, maximumBytes: 120)
        }
        return nil
    }
}

@MainActor
final class AgentContextDraftMenuTarget: NSObject, NSMenuItemValidation {
    private weak var session: TerminalSession?
    private weak var project: Project?
    private let location: TerminalCommandOutputLocation?

    private init(session: TerminalSession, project: Project, location: TerminalCommandOutputLocation?) {
        self.session = session
        self.project = project
        self.location = location
    }

    static func item(for surface: any TerminalBackendSurface, location: TerminalCommandOutputLocation? = nil) -> NSMenuItem {
        let item = NSMenuItem(
            title: location == nil ? String(localized: "Add Selection to Agent Draft") : String(localized: "Add Output to Agent Draft"),
            action: #selector(add(_:)), keyEquivalent: "")
        item.identifier = .init(location == nil ? "zshell-draft-selection" : "zshell-draft-output")
        if let session = surface.events as? TerminalSession, session.surface === surface,
            let context = ZshellAutomationRouter.context(forSession: session.id), context.session === session
        {
            let target = AgentContextDraftMenuTarget(session: session, project: context.project, location: location)
            item.target = target
            item.representedObject = target
            item.isEnabled = target.validateMenuItem(item)
        } else {
            item.isEnabled = false
        }
        return item
    }

    private func sourceContext() -> ZshellAutomationRouter.PaneContext? {
        guard let session, let project,
            let context = ZshellAutomationRouter.context(forSession: session.id),
            context.session === session, context.project === project
        else { return nil }
        return context
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let session, sourceContext() != nil else { return false }
        if let location {
            guard let region = session.surface.commandRegion(at: location) else { return false }
            return region.outputStart < region.outputEnd
        }
        return session.surface.hasSelection
    }

    @objc private func add(_ sender: NSMenuItem) {
        guard let context = sourceContext(), let session else { return }
        let surface = session.surface
        let text: String?
        let source: AgentContextDraft.Source
        if let location {
            text =
                surface.commandRegion(at: location) == nil
                ? nil : surface.commandText(at: location, part: .output, maxBytes: AgentContextDraft.maximumBytes)
            let command = surface.commandRecords.first { $0.outputLocation == location }?.command
            source = .init(kind: .commandOutput, title: session.title, command: command)
        } else {
            text = surface.readSelectedText(maxBytes: AgentContextDraft.maximumBytes)
            source = .init(kind: .selection, title: session.title, command: nil)
        }
        AgentContextDraftController.shared.append(text, source: source, for: context.project, manager: context.manager)
    }
}
