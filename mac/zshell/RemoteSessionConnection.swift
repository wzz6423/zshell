import AppKit
import Combine
import Darwin
import Foundation

nonisolated struct RemoteRelayConfiguration: Codable {
    var host: RemoteHost
    let project: String
    let sessionID: UUID
    let clientID: UUID
    let createIfMissing: Bool
    let command: [String]?
    let environment: [String: String]
    let initializationCommand: String?
    let shellCompletions: Bool
}

nonisolated struct RemoteRelayControl: Codable {
    static let maximumActions = 32

    nonisolated struct ControlAction: Codable, Equatable {
        let sequence: UInt64
        let action: String
    }

    let sequence: UInt64
    let action: String
    var actions: [ControlAction]? = nil
    var wakeSequence: UInt64? = nil

    private enum CodingKeys: String, CodingKey {
        case sequence, action, actions, wakeSequence
    }

    init(
        sequence: UInt64, action: String,
        actions: [ControlAction]? = nil, wakeSequence: UInt64? = nil
    ) {
        self.sequence = sequence
        self.action = action
        self.actions = actions
        self.wakeSequence = wakeSequence
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedActions = try container.decodeIfPresent([ControlAction].self, forKey: .actions)
        actions = decodedActions
        wakeSequence = try container.decodeIfPresent(UInt64.self, forKey: .wakeSequence)
        // Accept queue-only payloads and legacy single-slot payloads alike.
        sequence = try container.decodeIfPresent(UInt64.self, forKey: .sequence) ?? decodedActions?.last?.sequence ?? 0
        action = try container.decodeIfPresent(String.self, forKey: .action) ?? decodedActions?.last?.action ?? ""
    }

    var orderedActions: [ControlAction] {
        let entries: [ControlAction]
        if let actions, !actions.isEmpty {
            entries = actions
        } else if sequence > 0, !action.isEmpty {
            entries = [ControlAction(sequence: sequence, action: action)]
        } else {
            return []
        }
        return entries.sorted { $0.sequence < $1.sequence }
    }
}

nonisolated struct RemoteRelayStatus: Codable, Equatable, Sendable {
    enum State: String, Codable, Sendable { case connecting, connected, detached, failed, exited }
    var state: State
    var message: String?
    var relayPID: Int32?
    var remotePID: Int32?
    var exitCode: Int32?
    var clients = 0
    var activeClientID: String?
    var agentStatus: RemoteAgentStatus?
    var conversation: ZshellJSONValue?
    var sessionCommand: [String]?
    var profileContext: TerminalProfileContext?

    var connectionState: RemoteConnectionState {
        switch state {
        case .connecting: .checking
        case .connected: .connected
        case .detached: .failed(String(localized: "Remote session detached"))
        case .failed: .failed(message ?? String(localized: "Connection failed"))
        case .exited: .failed(String(localized: "Exited with status \(exitCode ?? 0)"))
        }
    }

    var label: String {
        switch state {
        case .connecting: String(localized: "Connecting…")
        case .connected: String(localized: "Connected")
        case .detached: String(localized: "Detached")
        case .failed: String(localized: "Reconnecting…")
        case .exited: String(localized: "Exited with status \(exitCode ?? 0)")
        }
    }
}

@MainActor
final class RemoteSessionConnection: ObservableObject {
    let sessionID: UUID
    let clientID: UUID
    let directoryURL: URL
    let configurationURL: URL
    let statusURL: URL
    private let controlURL: URL
    private var configuration: RemoteRelayConfiguration
    private var controlSequence: UInt64 = 0
    private var controlActions: [RemoteRelayControl.ControlAction] = []
    private var wakeSequence: UInt64 = 0
    private var timer: Timer?
    private var wakeObserver: NSObjectProtocol?
    private var isDetached = false
    private var statusReadTask: Task<RemoteRelayStatus?, Never>?
    private var monitoringGeneration: UInt64 = 0
    private(set) var pasteGeneration: UInt64 = 0
    @Published private(set) var status = RemoteRelayStatus(state: .connecting)

    var host: RemoteHost { configuration.host }
    var projectDirectory: String { configuration.project }
    var command: [String]? { configuration.command }
    var initializationCommand: String? { configuration.initializationCommand }
    var isActiveClient: Bool { status.activeClientID == clientID.uuidString.lowercased() }
    var launchArguments: [String] {
        [Bundle.main.executableURL?.path ?? CommandLine.arguments[0], RemoteSessionRelay.argument, configurationURL.path]
    }

    init(
        host: RemoteHost, directory: String, sessionID: UUID, createIfMissing: Bool,
        command: [String]?, launchSettings: TerminalLaunchSettings
    ) throws {
        self.sessionID = sessionID
        clientID = UUID()
        directoryURL = FileManager.default.temporaryDirectory.appendingPathComponent(
            "zshell-remote-\(UUID().uuidString)", isDirectory: true)
        configurationURL = directoryURL.appendingPathComponent("configuration.json")
        statusURL = directoryURL.appendingPathComponent("status.json")
        controlURL = directoryURL.appendingPathComponent("control.json")
        configuration = RemoteRelayConfiguration(
            host: host, project: directory, sessionID: sessionID, clientID: clientID,
            createIfMissing: createIfMissing, command: command,
            environment: launchSettings.environment.filter {
                !TerminalLaunchSettings.isProtectedEnvironmentVariable($0.key)
            }.merging(["TERM": AppSettings.shared.terminalTerm], uniquingKeysWith: { _, term in term }),
            initializationCommand: command == nil ? launchSettings.initializationCommand : nil,
            shellCompletions: AppSettings.shared.shellCompletions
        )
        do {
            try FileManager.default.createDirectory(
                at: directoryURL, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            try Self.writePrivate(configuration, to: configurationURL)
        } catch {
            try? FileManager.default.removeItem(at: directoryURL)
            throw error
        }
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            guard let self else { return }
            assumeMainActor { self.readStatus() }
        }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            let connection = self
            assumeMainActor { connection?.checkAfterWake() }
        }
    }

    deinit {
        timer?.invalidate()
        statusReadTask?.cancel()
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        try? FileManager.default.removeItem(at: directoryURL)
    }

    func reconnect() { isDetached = false; pasteGeneration &+= 1; sendControl("reconnect") }
    func detach() { isDetached = true; pasteGeneration &+= 1; sendControl("detach") }
    func takeControl() { sendControl("claim") }
    func markAgentSeen() { sendControl("agentSeen") }
    func stopMonitoring() {
        pasteGeneration &+= 1
        timer?.invalidate()
        timer = nil
        monitoringGeneration &+= 1
        statusReadTask?.cancel()
        statusReadTask = nil
        if let wakeObserver { NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver) }
        wakeObserver = nil
    }

    func update(host: RemoteHost) throws {
        configuration.host = host
        try Self.writePrivate(configuration, to: configurationURL)
        reconnect()
    }

    private func sendControl(_ action: String) {
        controlSequence &+= 1
        controlActions.append(.init(sequence: controlSequence, action: action))
        if controlActions.count > RemoteRelayControl.maximumActions {
            controlActions.removeFirst(controlActions.count - RemoteRelayControl.maximumActions)
        }
        writeControl()
    }

    private func writeControl() {
        do {
            try Self.writePrivate(
                RemoteRelayControl(
                    sequence: controlSequence,
                    action: controlActions.last?.action ?? "",
                    actions: controlActions.isEmpty ? nil : controlActions,
                    wakeSequence: wakeSequence), to: controlURL)
        } catch { status = RemoteRelayStatus(state: .failed, message: error.localizedDescription) }
    }

    private func checkAfterWake() {
        guard timer != nil, !isDetached, status.state == .connected || status.state == .failed else { return }
        // 唤醒不能覆盖 relay 尚未读到的主动重连、控制权或 detach 指令。
        wakeSequence &+= 1
        writeControl()
        readStatus()
    }

    private func readStatus() {
        guard timer != nil, statusReadTask == nil else { return }
        let url = statusURL
        let generation = monitoringGeneration
        let task = Task.detached(priority: .utility) { Self.readStatus(from: url) }
        statusReadTask = task
        Task { @MainActor [weak self] in
            let current = await task.value
            guard let self, self.timer != nil, self.monitoringGeneration == generation else { return }
            self.statusReadTask = nil
            if let current, current != self.status {
                if current.state != self.status.state || current.activeClientID != self.status.activeClientID {
                    self.pasteGeneration &+= 1
                }
                self.status = current
            }
            if current?.state == .exited { self.stopMonitoring() }
        }
    }

    nonisolated static let maximumStatusBytes = PTYMuxConstants.maximumFrameBytes + 64 * 1024

    nonisolated static func readStatus(from url: URL) -> RemoteRelayStatus? {
        let limit = maximumStatusBytes
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
            metadata.st_size >= 0, metadata.st_size <= limit, !Task.isCancelled
        else { return nil }
        // Bound the read as well: the file can grow after fstat.
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let bytes = try? handle.read(upToCount: limit + 1), bytes.count <= limit,
            !Task.isCancelled
        else { return nil }
        return try? JSONDecoder().decode(RemoteRelayStatus.self, from: bytes)
    }

    nonisolated static func encodeStatus(_ status: RemoteRelayStatus, maximumBytes: Int = maximumStatusBytes) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        var bytes = try encoder.encode(status)
        if bytes.count <= maximumBytes { return bytes }
        var compact = status
        if let agentStatus = compact.agentStatus, !agentStatus.records.isEmpty {
            compact.agentStatus = RemoteAgentStatus(
                phase: agentStatus.phase, app: agentStatus.app, message: agentStatus.message,
                attention: agentStatus.attention, progress: agentStatus.progress,
                records: [], generation: agentStatus.generation)
            bytes = try encoder.encode(compact)
            if bytes.count <= maximumBytes { return bytes }
        }
        compact.sessionCommand = nil
        compact.profileContext = nil
        compact.conversation = nil
        bytes = try encoder.encode(compact)
        if bytes.count <= maximumBytes { return bytes }
        compact.agentStatus = nil
        bytes = try encoder.encode(compact)
        if bytes.count <= maximumBytes { return bytes }
        if let message = compact.message {
            compact.message = utf8Prefix(message, maxBytes: 16 * 1024)
            bytes = try encoder.encode(compact)
            if bytes.count <= maximumBytes { return bytes }
        }
        throw RemoteHostError.message("Remote relay status exceeds \(maximumBytes) bytes.")
    }

    nonisolated static func writeStatus(_ status: RemoteRelayStatus, to url: URL) throws {
        let bytes = try encodeStatus(status)
        try bytes.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    nonisolated static func utf8Prefix(_ text: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        var count = 0
        // Step through the scalar view: String indices advance by grapheme cluster (CRLF, ZWJ, combining marks).
        var end = text.unicodeScalars.startIndex
        for scalar in text.unicodeScalars {
            let width = scalar.utf8.count
            if width > maxBytes - count { break }
            count += width
            end = text.unicodeScalars.index(after: end)
        }
        return String(text.unicodeScalars[..<end])
    }

    nonisolated static func writePrivate<T: Encodable>(_ value: T, to url: URL) throws {
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
