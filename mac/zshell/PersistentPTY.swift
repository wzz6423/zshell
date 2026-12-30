import AppKit
import Darwin
import Foundation

/// A renderer-independent handle. Foreground polling stays off the main
/// thread. Sleeping panes read the foreground group on demand to keep
/// automation and queued input independent of the slower daemon poll.
final class PersistentPTY: @unchecked Sendable {
    let id: UUID
    let shellPID: pid_t
    let bindingToken: String
    let launchDirectoryURL: URL?
    private let daemonIdentity: ZshellAgentProcessIdentity?
    private var lastWorkingDirectory: String
    private let lock = NSLock()
    private var foreground: pid_t
    private var monitor: DispatchSourceTimer?
    private var backgroundSleeping = false
    private let shellIdentity: ZshellAgentProcessIdentity?

    private init?(result: ZshellJSONValue, daemonIdentity: ZshellAgentProcessIdentity?) {
        guard let info = result.objectValue,
            let text = info["id"]?.stringValue, let id = UUID(uuidString: text),
            let pid = info["pid"]?.intValue, pid > 1,
            info["running"]?.boolValue == true
        else { return nil }
        self.id = id
        shellPID = pid_t(pid)
        shellIdentity = ZshellAgentProcessIdentity(pid: pid_t(pid))
        self.daemonIdentity = daemonIdentity
        foreground = pid_t(info["foregroundPid"]?.intValue ?? pid)
        bindingToken = info["bindingToken"]?.stringValue ?? ""
        launchDirectoryURL = info["launchDirectory"]?.stringValue.map { URL(fileURLWithPath: $0) }
        lastWorkingDirectory = info["workingDirectory"]?.stringValue ?? NSHomeDirectory()
    }

    var daemonIsAlive: Bool? { daemonIdentity?.isAlive }

    /// Checks whether the shell process incarnation is still alive. Unlike
    /// `kill(pid, 0)`, this treats unreaped zombies (`SZOMB`) and reused PIDs
    /// whose start time no longer matches as exited.
    nonisolated static func isShellAlive(
        pid: pid_t, expectedIdentity: ZshellAgentProcessIdentity?
    ) -> Bool {
        guard let current = ZshellAgentProcessIdentity(pid: pid) else { return false }
        if let expectedIdentity {
            return current.pid == expectedIdentity.pid
                && current.startedSeconds == expectedIdentity.startedSeconds
                && current.startedMicroseconds == expectedIdentity.startedMicroseconds
        }
        return true
    }

    nonisolated var isShellAlive: Bool {
        Self.isShellAlive(pid: shellPID, expectedIdentity: shellIdentity)
    }

    var workingDirectory: String {
        get { lock.withLock { lastWorkingDirectory } }
        set { lock.withLock { lastWorkingDirectory = newValue } }
    }

    var foregroundPID: pid_t? {
        lock.lock()
        defer { lock.unlock() }
        if backgroundSleeping { return shellIdentity?.foregroundProcessGroup }
        return foreground > 0 ? foreground : nil
    }

    static func reconnect(id: UUID) -> PersistentPTY? {
        var daemonIdentity: ZshellAgentProcessIdentity?
        guard
            let response = try? PTYMuxCommandLine.exchange(
                method: "get", params: ["id": .string(id.uuidString)], timeout: 0.2,
                onPeerConnected: { daemonIdentity = $0 }
            ), let result = response.result
        else { return nil }
        return Self(result: result, daemonIdentity: daemonIdentity)
    }

    static func create(id: UUID, launch: TerminalLaunch, launchDirectoryURL: URL?, theme: ZshellTheme) throws -> PersistentPTY {
        try PTYMuxCommandLine.startDaemonIfNeeded()
        var theme = theme
        let encodedTheme = withUnsafeBytes(of: &theme) { Data($0).base64EncodedString() }
        var params: [String: ZshellJSONValue] = [
            "id": .string(id.uuidString),
            "workingDirectory": .string(launch.workingDirectory),
            "command": .array(([launch.program] + launch.arguments).map(ZshellJSONValue.string)),
            "environment": .object(launch.environment.mapValues(ZshellJSONValue.string)),
            "executable": .string(executablePath),
            "theme": .string(encodedTheme),
        ]
        if let launchDirectoryURL { params["launchDirectory"] = .string(launchDirectoryURL.path) }
        var daemonIdentity: ZshellAgentProcessIdentity?
        let response = try PTYMuxCommandLine.exchange(
            method: "create", params: params, onPeerConnected: { daemonIdentity = $0 })
        guard let result = response.result, let pty = Self(result: result, daemonIdentity: daemonIdentity) else {
            throw PTYMuxError.message("Could not create persistent PTY.")
        }
        return pty
    }

    static var executablePath: String {
        Bundle.main.executableURL?.path
            ?? URL(fileURLWithPath: CommandLine.arguments[0]).standardizedFileURL.path
    }

    func relayLaunch(from launch: TerminalLaunch) -> TerminalLaunch {
        let command = "exec \(TerminalSession.shellQuote(Self.executablePath)) \(PTYMuxCommandLine.relayArgument) \(id.uuidString)"
        return TerminalLaunch(
            program: Self.executablePath, arguments: [PTYMuxCommandLine.relayArgument, id.uuidString],
            commandLine: TerminalSession.ghosttyCommandLine(for: command), interactiveShell: launch.interactiveShell,
            workingDirectory: launch.workingDirectory,
            environment: launch.environment,
            foregroundProcessProvider: { [weak self] in self?.foregroundPID }
        )
    }

    /// One daemon read of the foreground pid. ``foregroundPID`` is only the
    /// last poll, so a command can exit while that cache still names the child.
    func fetchForegroundPID() -> pid_t? {
        guard
            let response = try? PTYMuxCommandLine.exchange(
                method: "get", params: ["id": .string(id.uuidString)], timeout: 0.2
            ), let value = response.result?.objectValue?["foregroundPid"]?.intValue
        else {
            return nil
        }
        let pid = pid_t(value)
        return pid > 0 ? pid : nil
    }

    func setBackgroundSleeping(_ asleep: Bool) {
        let current = shellIdentity?.foregroundProcessGroup
        // Without a controlling terminal we still need the daemon's tcgetpgrp.
        let slow = asleep && current != nil
        lock.withLock {
            backgroundSleeping = slow
            if let current { foreground = current }
        }
        if slow {
            monitor?.schedule(deadline: .now() + 5, repeating: .seconds(5), leeway: .seconds(1))
        } else {
            monitor?.schedule(deadline: .now(), repeating: .milliseconds(350), leeway: .milliseconds(100))
        }
    }

    func startMonitoring() {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "sh.zshell.pty-mux.foreground.\(id)"))
        timer.schedule(deadline: .now(), repeating: .milliseconds(350), leeway: .milliseconds(100))
        timer.setEventHandler { [weak self] in
            guard let self,
                let response = try? PTYMuxCommandLine.exchange(
                    method: "get", params: ["id": .string(self.id.uuidString)], timeout: 0.2
                ), let info = response.result?.objectValue, let value = info["foregroundPid"]?.intValue
            else { return }
            self.lock.lock()
            self.foreground = pid_t(value)
            if info["running"]?.boolValue == true, let directory = info["workingDirectory"]?.stringValue {
                self.lastWorkingDirectory = directory
            }
            self.lock.unlock()
        }
        monitor = timer
        timer.resume()
    }

    func stopMonitoring() {
        monitor?.cancel()
        monitor = nil
    }

    func terminate() {
        stopMonitoring()
        _ = try? PTYMuxCommandLine.exchange(method: "terminate", params: ["id": .string(id.uuidString)])
        PersistentCLIConnection.remove(for: id)
    }

    func updateTheme(_ theme: ZshellTheme) {
        var theme = theme
        let encoded = withUnsafeBytes(of: &theme) { Data($0).base64EncodedString() }
        DispatchQueue.global(qos: .utility).async { [id] in
            _ = try? PTYMuxCommandLine.exchange(
                method: "theme",
                params: [
                    "id": .string(id.uuidString), "theme": .string(encoded),
                ])
        }
    }

    deinit { monitor?.cancel() }
}
