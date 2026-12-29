//
//  RemoteSSH.swift
//  zshell
//

import Darwin
import Foundation
import Security

nonisolated struct SSHEndpoint: Codable, Equatable, Sendable {
    enum ValidationError: LocalizedError, Equatable {
        case missingHost
        case invalidHost
        case invalidUser
        case invalidPort
        case invalidConfiguration

        var errorDescription: String? {
            switch self {
            case .missingHost:
                String(localized: "Enter a host.")
            case .invalidHost:
                String(localized: "The host can’t begin with “-” or contain whitespace.")
            case .invalidUser:
                String(localized: "The user can’t contain “@” or whitespace.")
            case .invalidPort:
                String(localized: "Enter a port from 1 to 65535.")
            case .invalidConfiguration:
                String(localized: "SSH configuration must be an existing readable file at an absolute path.")
            }
        }
    }

    let host: String
    let user: String?
    let port: Int?

    private enum CodingKeys: String, CodingKey {
        case host, user, port
    }

    init(host: String, user: String? = nil, port: Int? = nil) throws {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { throw ValidationError.missingHost }
        guard !host.hasPrefix("-"),
            !host.contains(where: \Character.isWhitespace),
            !host.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else {
            throw ValidationError.invalidHost
        }
        let user = user?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let user, !user.isEmpty,
            user.hasPrefix("-") || user.contains("@") || user.contains(where: \Character.isWhitespace)
                || user.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        {
            throw ValidationError.invalidUser
        }
        if let port, !(1 ... 65_535).contains(port) {
            throw ValidationError.invalidPort
        }
        self.host = host
        self.user = user.flatMap { $0.isEmpty ? nil : $0 }
        self.port = port
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            host: container.decode(String.self, forKey: .host),
            user: container.decodeIfPresent(String.self, forKey: .user),
            port: container.decodeIfPresent(Int.self, forKey: .port)
        )
    }

    var destination: String {
        user.map { "\($0)@\(host)" } ?? host
    }

    func terminalArguments(
        remoteDirectory: String?,
        authentication: SSHAuthentication = .agent,
        identityFile: String? = nil
    ) throws -> [String] {
        var arguments =
            try connectionArguments + authentication.arguments(identityFile: identityFile) + [
                "-o", "StrictHostKeyChecking=ask",
                "-o", "ConnectTimeout=10",
            ]
        arguments.append(contentsOf: ["-t", "--", destination])
        if let remoteDirectory {
            arguments.append(
                "cd -- \(Self.shellWord(remoteDirectory)) && exec \"${SHELL:-/bin/sh}\" -l"
            )
        }
        return arguments
    }

    func transportArguments(
        connectTimeout: TimeInterval,
        command: [String],
        authentication: SSHAuthentication = .agent,
        identityFile: String? = nil
    ) throws -> [String] {
        let timeoutSeconds = max(1, Int(connectTimeout.rounded(.up)))
        return try connectionArguments + authentication.arguments(identityFile: identityFile) + [
            "-o", "StrictHostKeyChecking=yes",
            "-o", "ConnectionAttempts=1",
            "-o", "ConnectTimeout=\(timeoutSeconds)",
            "-T",
            "--",
            destination,
            command.map(Self.shellWord).joined(separator: " "),
        ]
    }

    func forwardingArguments(
        controlPath: String,
        connectTimeout: TimeInterval,
        authentication: SSHAuthentication = .agent,
        identityFile: String? = nil
    ) throws -> [String] {
        try connectionArguments + authentication.arguments(identityFile: identityFile) + [
            "-o", "StrictHostKeyChecking=yes",
            "-o", "ConnectionAttempts=1",
            "-o", "ConnectTimeout=\(max(1, Int(connectTimeout.rounded(.up))))",
            "-o", "ControlMaster=yes",
            "-o", "ControlPersist=no",
            // User-configured forwards belong to their terminal, not this browser.
            "-o", "ClearAllForwardings=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=2",
            "-S", controlPath, "-N", "--", destination,
        ]
    }

    private var connectionArguments: [String] {
        get throws {
            var arguments = try Self.configurationArguments()
            if let port { arguments += ["-p", String(port)] }
            return arguments
        }
    }

    static func configurationArguments(environment: [String: String] = ProcessInfo.processInfo.environment) throws -> [String] {
        guard let path = environment["ZSHELL_SSH_CONFIG_FILE"], !path.isEmpty else { return [] }
        var isDirectory = ObjCBool(false)
        guard path.hasPrefix("/"), !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
            FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
            FileManager.default.isReadableFile(atPath: path)
        else { throw ValidationError.invalidConfiguration }
        return ["-F", path]
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quotes one word of a remote shell command. A leading tilde stays
    /// unquoted so the remote shell still expands `~` and `~user`; the rest
    /// of the word is single-quoted. Paths without a tilde are quoted whole.
    static func shellWord(_ value: String) -> String {
        guard value.hasPrefix("~") else { return shellQuote(value) }
        if value == "~" { return value }
        let tildePrefix: String?
        if value.hasPrefix("~/") {
            tildePrefix = "~/"
        } else if let slash = value.firstIndex(of: "/") {
            let user = value[..<slash]
            // Only a plain user name may stay unquoted; anything odd falls
            // back to a fully quoted, unexpanded word.
            let isPlainName =
                !user.isEmpty
                && user.dropFirst().allSatisfy {
                    $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "."
                }
            tildePrefix = isPlainName ? String(user) + "/" : nil
        } else if value.dropFirst().allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "." }) {
            return value
        } else {
            tildePrefix = nil
        }
        guard let tildePrefix else { return shellQuote(value) }
        return tildePrefix + shellQuote(String(value.dropFirst(tildePrefix.count)))
    }

    /// One parsed row of a remote directory listing.
    struct DirectoryEntry: Codable, Equatable, Sendable {
        let name: String
        let isDirectory: Bool
    }

    /// Parses `ls -1Ap` output: one entry per line, directories suffixed
    /// with `/`. File names containing newlines are outside this format and
    /// will split; `ls` cannot delimit them portably.
    static func parseDirectoryListing(_ output: String) -> [DirectoryEntry] {
        output.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            var name = String(line)
            guard !name.isEmpty else { return nil }
            var isDirectory = false
            if name.hasSuffix("/") {
                isDirectory = true
                name.removeLast()
            }
            // The local tree hides `.git` too; a remote listing should read
            // the same way.
            guard name != ".git" else { return nil }
            return DirectoryEntry(name: name, isDirectory: isDirectory)
        }
    }
}

/// Metadata for one SSH authentication method. Passwords and pasted private
/// keys are deliberately absent: they are stored in the user's Keychain under
/// the saved project's UUID instead of in project or session JSON.
nonisolated enum SSHAuthentication: Equatable, Sendable {
    case agent
    case password
    case privateKeyPath(String)
    case privateKeyContent

    enum Error: LocalizedError {
        case missingCredential

        var errorDescription: String? {
            switch self {
            case .missingCredential:
                String(localized: "The saved SSH credential is unavailable.")
            }
        }
    }

    private enum Kind: String, Codable {
        case agent, password, privateKeyPath, privateKeyContent
    }

    private enum CodingKeys: String, CodingKey {
        case kind, path
    }

    var requiresCredential: Bool {
        switch self {
        case .password, .privateKeyContent:
            true
        case .agent, .privateKeyPath:
            false
        }
    }

    private var configuredIdentityFile: String? {
        if case .privateKeyPath(let path) = self { return path }
        return nil
    }

    /// SSH options specific to authentication. A typed key is passed as an
    /// explicit identity and disables default identities, so a missing saved
    /// key cannot silently fall back to an unrelated SSH agent identity.
    fileprivate func arguments(identityFile: String?) -> [String] {
        switch self {
        case .agent:
            return [
                "-o", "BatchMode=yes",
                "-o", "NumberOfPasswordPrompts=0",
            ]
        case .password:
            return [
                "-o", "BatchMode=no",
                "-o", "NumberOfPasswordPrompts=1",
                "-o", "PasswordAuthentication=yes",
                "-o", "KbdInteractiveAuthentication=yes",
                "-o", "PubkeyAuthentication=no",
                "-o", "PreferredAuthentications=password,keyboard-interactive",
            ]
        case .privateKeyPath, .privateKeyContent:
            var arguments = [
                "-o", "BatchMode=yes",
                "-o", "NumberOfPasswordPrompts=0",
                "-o", "PasswordAuthentication=no",
                "-o", "KbdInteractiveAuthentication=no",
                "-o", "IdentitiesOnly=yes",
                "-o", "IdentityFile=none",
            ]
            if let identityFile {
                arguments.append(contentsOf: ["-i", identityFile])
            }
            return arguments
        }
    }

    func makeMaterial(
        credentialID: UUID?,
        credentialStore: SSHCredentialStore = .shared
    ) throws -> SSHAuthenticationMaterial? {
        switch self {
        case .agent, .privateKeyPath:
            return nil
        case .password:
            guard let credentialID,
                let secret = try credentialStore.load(credentialID)
            else { throw Error.missingCredential }
            return try SSHAuthenticationMaterial(password: secret)
        case .privateKeyContent:
            guard let credentialID,
                let secret = try credentialStore.load(credentialID)
            else { throw Error.missingCredential }
            return try SSHAuthenticationMaterial(privateKey: secret)
        }
    }

    func identityFile(material: SSHAuthenticationMaterial?) -> String? {
        material?.identityFile ?? configuredIdentityFile
    }
}

extension SSHAuthentication: Codable {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Kind.self, forKey: .kind) {
        case .agent:
            self = .agent
        case .password:
            self = .password
        case .privateKeyPath:
            self = .privateKeyPath(try container.decode(String.self, forKey: .path))
        case .privateKeyContent:
            self = .privateKeyContent
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .agent:
            try container.encode(Kind.agent, forKey: .kind)
        case .password:
            try container.encode(Kind.password, forKey: .kind)
        case .privateKeyPath(let path):
            try container.encode(Kind.privateKeyPath, forKey: .kind)
            try container.encode(path, forKey: .path)
        case .privateKeyContent:
            try container.encode(Kind.privateKeyContent, forKey: .kind)
        }
    }
}

/// Small Keychain wrapper for sensitive saved SSH credentials. The account is
/// an opaque project UUID, never an endpoint or a secret-derived identifier.
nonisolated struct SSHCredentialStore {
    static let shared = SSHCredentialStore(
        service: (Bundle.main.bundleIdentifier ?? "sh.zshell") + ".ssh-project-authentication"
    )

    enum Error: LocalizedError {
        case keychain(OSStatus)

        var errorDescription: String? {
            String(localized: "Couldn’t save the SSH credential in Keychain.")
        }
    }

    private let service: String

    init(service: String) {
        self.service = service
    }

    func save(_ value: String, for id: UUID) throws {
        let query = baseQuery(for: id)
        let data = Data(value.utf8)
        let addQuery = query.merging([
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        ]) { _, new in new }
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let updateStatus = SecItemUpdate(
                query as CFDictionary,
                [kSecValueData as String: data] as CFDictionary
            )
            guard updateStatus == errSecSuccess else { throw Error.keychain(updateStatus) }
            return
        }
        guard status == errSecSuccess else { throw Error.keychain(status) }
    }

    func load(_ id: UUID) throws -> String? {
        var query = baseQuery(for: id)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess,
            let data = result as? Data,
            let value = String(data: data, encoding: .utf8)
        else { throw Error.keychain(status) }
        return value
    }

    func remove(_ id: UUID) {
        let status = SecItemDelete(baseQuery(for: id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { return }
    }

    private func baseQuery(for id: UUID) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: id.uuidString,
        ]
    }
}

/// Ephemeral OpenSSH material. The owner removes its 0700 directory after the
/// command or terminal session ends; nothing here is persisted or logged.
nonisolated final class SSHAuthenticationMaterial {
    let identityFile: String?
    let environment: [String: String]

    let temporaryDirectoryURL: URL
    private let lock = NSLock()
    private var isCleanedUp = false

    init(password: String) throws {
        let directory = try Self.makeDirectory()
        do {
            let passwordFile = directory.appendingPathComponent("password")
            let askpassFile = directory.appendingPathComponent("askpass")
            try Self.write(password, to: passwordFile, permissions: 0o600)
            try Self.write(
                "#!/bin/sh\nexec /bin/cat \"\(passwordFile.path)\"\n",
                to: askpassFile,
                permissions: 0o700
            )
            temporaryDirectoryURL = directory
            identityFile = nil
            environment = ["SSH_ASKPASS": askpassFile.path]
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    init(privateKey: String) throws {
        let directory = try Self.makeDirectory()
        do {
            let keyFile = directory.appendingPathComponent("identity")
            try Self.write(privateKey, to: keyFile, permissions: 0o600)
            temporaryDirectoryURL = directory
            identityFile = keyFile.path
            environment = [:]
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    deinit {
        cleanup()
    }

    func cleanup() {
        lock.lock()
        defer { lock.unlock() }
        guard !isCleanedUp else { return }
        isCleanedUp = true
        try? FileManager.default.removeItem(at: temporaryDirectoryURL)
    }

    private static func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zshell-ssh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        return directory
    }

    private static func write(_ value: String, to file: URL, permissions: Int16) throws {
        try Data(value.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: permissions)],
            ofItemAtPath: file.path
        )
    }
}

/// Result of the connectivity probe taken when an SSH project is created.
enum RemoteConnectionState: Equatable {
    case checking
    case connected
    case failed(String)
}

enum ProjectLocation: Codable, Equatable, Sendable {
    case local
    case shared(host: RemoteHost, directory: String)
    case ssh(
        endpoint: SSHEndpoint,
        remoteDirectory: String?,
        authentication: SSHAuthentication = .agent,
        credentialID: UUID? = nil
    )

    var isRemote: Bool {
        switch self {
        case .local: false
        case .ssh, .shared: true
        }
    }
}

extension ProjectLocation {
    private enum CodingKeys: String, CodingKey {
        case local, ssh, shared
    }

    private enum SSHCodingKeys: String, CodingKey {
        case endpoint, remoteDirectory, authentication, credentialID
    }

    private enum SharedCodingKeys: String, CodingKey { case host, directory }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.local) {
            self = .local
            return
        }
        if container.contains(.shared) {
            let shared = try container.nestedContainer(keyedBy: SharedCodingKeys.self, forKey: .shared)
            self = .shared(
                host: try shared.decode(RemoteHost.self, forKey: .host),
                directory: try shared.decode(String.self, forKey: .directory))
            return
        }
        let ssh = try container.nestedContainer(keyedBy: SSHCodingKeys.self, forKey: .ssh)
        self = .ssh(
            endpoint: try ssh.decode(SSHEndpoint.self, forKey: .endpoint),
            remoteDirectory: try ssh.decodeIfPresent(String.self, forKey: .remoteDirectory),
            authentication: try ssh.decodeIfPresent(SSHAuthentication.self, forKey: .authentication)
                ?? .agent,
            credentialID: try ssh.decodeIfPresent(UUID.self, forKey: .credentialID)
        )
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .local:
            _ = container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .local)
        case let .shared(host, directory):
            var shared = container.nestedContainer(keyedBy: SharedCodingKeys.self, forKey: .shared)
            try shared.encode(host, forKey: .host)
            try shared.encode(directory, forKey: .directory)
        case let .ssh(endpoint, remoteDirectory, authentication, credentialID):
            var ssh = container.nestedContainer(keyedBy: SSHCodingKeys.self, forKey: .ssh)
            try ssh.encode(endpoint, forKey: .endpoint)
            try ssh.encodeIfPresent(remoteDirectory, forKey: .remoteDirectory)
            if authentication != .agent {
                try ssh.encode(authentication, forKey: .authentication)
            }
            try ssh.encodeIfPresent(credentialID, forKey: .credentialID)
        }
    }

    private enum EmptyCodingKeys: CodingKey {}
}

nonisolated struct BoundedProcessOutput: Equatable, Sendable {
    let stdout: String
    let stderr: String
    let wasTruncated: Bool
    var stdoutIsValidUTF8 = true
}

nonisolated struct BoundedProcessResult: Equatable, Sendable {
    let terminationStatus: Int32
    let timedOut: Bool
    let output: BoundedProcessOutput
}

nonisolated struct BoundedProcessRunner {
    static func run(
        executableURL: URL,
        arguments: [String],
        timeout: TimeInterval,
        outputLimit: Int,
        environment: [String: String]? = nil,
        standardInput: Data? = nil,
        cancellable: Bool = true
    ) throws -> BoundedProcessResult {
        if cancellable { try Task.checkCancellation() }

        let resolvedEnvironment = environment ?? ProcessInfo.processInfo.environment
        let argumentStrings = [executableURL.path] + arguments
        let environmentStrings = resolvedEnvironment.map { "\($0.key)=\($0.value)" }
        guard argumentStrings.allSatisfy({ !$0.utf8.contains(0) }),
            environmentStrings.allSatisfy({ !$0.utf8.contains(0) })
        else {
            throw posixError(EINVAL)
        }

        let stdoutPipe = try SpawnPipe()
        let stderrPipe = try SpawnPipe()
        let hasInput = standardInput.map { !$0.isEmpty } ?? false
        let stdinPipe = hasInput ? try SpawnPipe() : nil
        var nullDescriptor: Int32 = -1
        defer {
            if nullDescriptor >= 0 { Darwin.close(nullDescriptor) }
        }
        if stdinPipe == nil {
            let opened = Darwin.open("/dev/null", O_RDONLY)
            try check(opened, errnoBased: true)
            nullDescriptor = opened
            nullDescriptor = try descriptorAboveStandard(nullDescriptor)
        }

        try makeNonblocking(stdoutPipe.readDescriptor)
        try makeNonblocking(stderrPipe.readDescriptor)
        if let stdinPipe {
            try makeNonblocking(stdinPipe.writeDescriptor)
            try check(fcntl(stdinPipe.writeDescriptor, F_SETNOSIGPIPE, 1), errnoBased: true)
        }

        let pid = try spawn(
            executablePath: executableURL.path,
            argumentStrings: argumentStrings,
            environmentStrings: environmentStrings,
            stdout: stdoutPipe,
            stderr: stderrPipe,
            stdin: stdinPipe,
            nullDescriptor: nullDescriptor
        )
        stdoutPipe.closeWrite()
        stderrPipe.closeWrite()
        stdinPipe?.closeRead()
        if nullDescriptor >= 0 {
            Darwin.close(nullDescriptor)
            nullDescriptor = -1
        }

        let collector = BoundedOutputCollector(limit: max(0, outputLimit))
        let readers = DispatchGroup()
        let inputWriter = DispatchGroup()
        let stdoutEnd = stdoutPipe.takeReadEnd()
        let stderrEnd = stderrPipe.takeReadEnd()
        let writeEnd = stdinPipe?.takeWriteEnd()
        let deadline = DispatchTime.now() + max(0, timeout)

        if let writeEnd, let standardInput {
            inputWriter.enter()
            DispatchQueue.global(qos: .utility).async {
                defer {
                    writeEnd.close()
                    inputWriter.leave()
                }
                let descriptor = writeEnd.descriptor
                standardInput.withUnsafeBytes { bytes in
                    guard let baseAddress = bytes.baseAddress else { return }
                    var offset = 0
                    while offset < bytes.count, !writeEnd.isStopped, DispatchTime.now() < deadline {
                        var ready = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                        let status = Darwin.poll(&ready, 1, 25)
                        if status == 0 || (status < 0 && errno == EINTR) { continue }
                        guard status > 0, ready.revents & Int16(POLLERR | POLLHUP | POLLNVAL) == 0 else { return }
                        let written = Darwin.write(descriptor, baseAddress.advanced(by: offset), bytes.count - offset)
                        if written > 0 {
                            offset += written
                        } else if written < 0, errno == EINTR || errno == EAGAIN {
                            continue
                        } else {
                            return
                        }
                    }
                }
            }
        }
        drain(stdoutEnd, stream: .stdout, into: collector, group: readers)
        drain(stderrEnd, stream: .stderr, into: collector, group: readers)

        var cancelled = false
        var exited = false
        var ownsChild = true
        while true {
            if cancellable, Task.isCancelled {
                cancelled = true
                break
            }
            var info = siginfo_t()
            let waitResult = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if waitResult == 0, info.si_pid == pid {
                exited = true
                break
            }
            if waitResult < 0 {
                if errno == ECHILD {
                    ownsChild = false
                    exited = true
                    break
                }
                if errno != EINTR {
                    break
                }
            }
            if DispatchTime.now() >= deadline {
                break
            }
            Thread.sleep(forTimeInterval: 0.01)
        }

        let timedOut = !exited && !cancelled
        writeEnd?.requestStop()
        if !exited || timedOut || cancelled, ownsChild {
            signalSession(pid, SIGTERM)
            let killDeadline = DispatchTime.now() + 0.25
            while DispatchTime.now() < killDeadline {
                var info = siginfo_t()
                let waitResult = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
                if waitResult == 0, info.si_pid == pid {
                    exited = true
                    break
                }
                if waitResult < 0, errno == ECHILD {
                    ownsChild = false
                    exited = true
                    break
                }
                Thread.sleep(forTimeInterval: 0.01)
            }
            // WNOWAIT keeps pid reserved until waitpid below, so signaling
            // the detached session cannot hit a reused PID and stops helpers
            // still holding inherited stdout/stderr pipes.
            signalSession(pid, SIGKILL)
        }

        var rawStatus: Int32 = 0
        var reaped: pid_t = -1
        if ownsChild {
            repeat {
                reaped = waitpid(pid, &rawStatus, 0)
            } while reaped < 0 && errno == EINTR
        }
        let terminationStatus: Int32
        if ownsChild, reaped == pid {
            terminationStatus = (rawStatus & 0x7f) == 0 ? ((rawStatus >> 8) & 0xff) : (rawStatus & 0x7f)
        } else {
            terminationStatus = -1
        }

        if readers.wait(timeout: .now() + 1) == .timedOut {
            stdoutEnd.requestStop()
            stderrEnd.requestStop()
            _ = readers.wait(timeout: .now() + 0.25)
        }
        _ = inputWriter.wait(timeout: .now() + 1)
        if cancelled || (cancellable && Task.isCancelled) { throw CancellationError() }

        return BoundedProcessResult(
            terminationStatus: terminationStatus,
            timedOut: timedOut,
            output: collector.output
        )
    }

    private static func spawn(
        executablePath: String,
        argumentStrings: [String],
        environmentStrings: [String],
        stdout: SpawnPipe,
        stderr: SpawnPipe,
        stdin: SpawnPipe?,
        nullDescriptor: Int32
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        try check(posix_spawn_file_actions_init(&actions))
        defer { posix_spawn_file_actions_destroy(&actions) }

        let inputDescriptor = stdin?.readDescriptor ?? nullDescriptor
        try check(posix_spawn_file_actions_adddup2(&actions, inputDescriptor, STDIN_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stdout.writeDescriptor, STDOUT_FILENO))
        try check(posix_spawn_file_actions_adddup2(&actions, stderr.writeDescriptor, STDERR_FILENO))
        for pipe in [stdout, stderr] + (stdin.map { [$0] } ?? []) {
            try check(posix_spawn_file_actions_addclose(&actions, pipe.readDescriptor))
            try check(posix_spawn_file_actions_addclose(&actions, pipe.writeDescriptor))
        }
        if stdin == nil {
            try check(posix_spawn_file_actions_addclose(&actions, nullDescriptor))
        }

        var attributes: posix_spawnattr_t?
        try check(posix_spawnattr_init(&attributes))
        defer { posix_spawnattr_destroy(&attributes) }
        // Start each child in a detached session without a controlling TTY so
        // interactive login shells never stop on SIGTTIN during probes.
        try check(
            posix_spawnattr_setflags(
                &attributes,
                Int16(
                    POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSID
                        | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF)
            ))
        var emptyMask = sigset_t()
        sigemptyset(&emptyMask)
        try check(posix_spawnattr_setsigmask(&attributes, &emptyMask))
        var defaultSignals = sigset_t()
        sigemptyset(&defaultSignals)
        for signal in [SIGPIPE, SIGHUP, SIGINT, SIGTERM, SIGQUIT, SIGCHLD, SIGTTIN, SIGTTOU, SIGTSTP] {
            sigaddset(&defaultSignals, signal)
        }
        try check(posix_spawnattr_setsigdefault(&attributes, &defaultSignals))

        let pointers = (argumentStrings + environmentStrings).map { strdup($0) }
        defer { pointers.forEach { free($0) } }
        guard pointers.allSatisfy({ $0 != nil }) else { throw posixError(ENOMEM) }
        var argv = Array(pointers.prefix(argumentStrings.count)) + [nil]
        var envp = Array(pointers.dropFirst(argumentStrings.count)) + [nil]
        var pid: pid_t = 0
        try check(posix_spawn(&pid, executablePath, &actions, &attributes, &argv, &envp))
        return pid
    }

    private static func signalSession(_ pid: pid_t, _ signal: Int32) {
        guard pid > 1, pid != getpid(), pid != getpgrp() else { return }
        _ = Darwin.kill(-pid, signal)
    }

    private static func drain(
        _ readEnd: SpawnPipeEnd,
        stream: BoundedOutputCollector.Stream,
        into collector: BoundedOutputCollector,
        group: DispatchGroup
    ) {
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            defer {
                readEnd.close()
                group.leave()
            }
            let descriptor = readEnd.descriptor
            var buffer = [UInt8](repeating: 0, count: 8_192)
            while !readEnd.isStopped {
                var ready = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let status = Darwin.poll(&ready, 1, 50)
                if status == 0 || (status < 0 && errno == EINTR) { continue }
                guard status > 0, ready.revents & Int16(POLLNVAL) == 0 else { return }
                while !readEnd.isStopped {
                    let count = Darwin.read(descriptor, &buffer, buffer.count)
                    if count > 0 {
                        collector.append(Data(buffer.prefix(count)), to: stream)
                    } else if count == 0 {
                        return
                    } else if errno == EINTR {
                        continue
                    } else if errno == EAGAIN {
                        break
                    } else {
                        return
                    }
                }
            }
        }
    }

    private static func makeNonblocking(_ descriptor: Int32) throws {
        let flags = fcntl(descriptor, F_GETFL, 0)
        try check(flags, errnoBased: true)
        try check(fcntl(descriptor, F_SETFL, flags | O_NONBLOCK), errnoBased: true)
    }

    fileprivate static func descriptorAboveStandard(_ descriptor: Int32) throws -> Int32 {
        // Move spawn source descriptors above STDERR_FILENO so adddup2 cannot
        // clobber another pipe when the parent starts with a closed std FD.
        guard descriptor <= STDERR_FILENO else {
            try check(fcntl(descriptor, F_SETFD, FD_CLOEXEC), errnoBased: true)
            return descriptor
        }
        let replacement = fcntl(descriptor, F_DUPFD_CLOEXEC, STDERR_FILENO + 1)
        try check(replacement, errnoBased: true)
        Darwin.close(descriptor)
        return replacement
    }

    fileprivate static func check(_ result: Int32, errnoBased: Bool = false) throws {
        if errnoBased ? result < 0 : result != 0 {
            throw posixError(errnoBased ? errno : result)
        }
    }

    fileprivate static func posixError(_ code: Int32) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    }
}

private nonisolated final class SpawnPipeEnd: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var descriptor: Int32
    private var stopRequested = false

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    deinit {
        close()
    }

    var isStopped: Bool {
        lock.withLock { stopRequested }
    }

    func requestStop() {
        lock.withLock { stopRequested = true }
    }

    func close() {
        let toClose = lock.withLock { () -> Int32 in
            let current = descriptor
            descriptor = -1
            return current
        }
        if toClose >= 0 { Darwin.close(toClose) }
    }
}

private nonisolated final class SpawnPipe {
    private(set) var readDescriptor: Int32 = -1
    private(set) var writeDescriptor: Int32 = -1

    init() throws {
        var descriptors: [Int32] = [-1, -1]
        try BoundedProcessRunner.check(Darwin.pipe(&descriptors), errnoBased: true)
        readDescriptor = descriptors[0]
        writeDescriptor = descriptors[1]
        do {
            readDescriptor = try BoundedProcessRunner.descriptorAboveStandard(readDescriptor)
            writeDescriptor = try BoundedProcessRunner.descriptorAboveStandard(writeDescriptor)
        } catch {
            closeRead()
            closeWrite()
            throw error
        }
    }

    deinit {
        closeRead()
        closeWrite()
    }

    func closeRead() {
        guard readDescriptor >= 0 else { return }
        Darwin.close(readDescriptor)
        readDescriptor = -1
    }

    func closeWrite() {
        guard writeDescriptor >= 0 else { return }
        Darwin.close(writeDescriptor)
        writeDescriptor = -1
    }

    func takeReadEnd() -> SpawnPipeEnd {
        let end = SpawnPipeEnd(descriptor: readDescriptor)
        readDescriptor = -1
        return end
    }

    func takeWriteEnd() -> SpawnPipeEnd {
        let end = SpawnPipeEnd(descriptor: writeDescriptor)
        writeDescriptor = -1
        return end
    }
}

nonisolated struct OpenSSHTransport: Sendable {
    enum TransportError: LocalizedError {
        case timedOut(BoundedProcessOutput)
        case failed(status: Int32, output: BoundedProcessOutput)

        var errorDescription: String? {
            switch self {
            case .timedOut:
                String(localized: "The SSH command timed out.")
            case .failed:
                String(localized: "The SSH command failed.")
            }
        }
    }

    var executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
    var timeout: TimeInterval = 10
    var outputLimit = 1_048_576

    func run(
        endpoint: SSHEndpoint,
        command: [String],
        authentication: SSHAuthentication = .agent,
        credentialID: UUID? = nil,
        additionalEnvironment: [String: String] = [:],
        standardInput: Data? = nil,
        cancellable: Bool = true
    ) throws -> BoundedProcessOutput {
        let material = try authentication.makeMaterial(credentialID: credentialID)
        defer { material?.cleanup() }
        let environment = Self.environment(
            authentication: authentication, material: material, additional: additionalEnvironment
        )
        let result = try BoundedProcessRunner.run(
            executableURL: executableURL,
            arguments: try endpoint.transportArguments(
                connectTimeout: timeout,
                command: command,
                authentication: authentication,
                identityFile: authentication.identityFile(material: material)
            ),
            timeout: timeout,
            outputLimit: outputLimit,
            environment: environment,
            standardInput: standardInput, cancellable: cancellable
        )
        if result.timedOut { throw TransportError.timedOut(result.output) }
        guard result.terminationStatus == 0 else {
            throw TransportError.failed(
                status: result.terminationStatus,
                output: result.output
            )
        }
        return result.output
    }

    /// OpenSSH owns SOCKS and TCP forwarding, including HTTP upgrades. Keeping
    /// the original origin avoids rewriting page resources, cookies and CSP.
    func startDynamicForwarding(
        endpoint: SSHEndpoint,
        authentication: SSHAuthentication = .agent,
        credentialID: UUID? = nil
    ) throws -> OpenSSHDynamicForward {
        let material = try authentication.makeMaterial(credentialID: credentialID)
        defer { material?.cleanup() }
        return try OpenSSHDynamicForward(
            executableURL: executableURL, endpoint: endpoint, timeout: timeout,
            authentication: authentication, identityFile: authentication.identityFile(material: material),
            environment: Self.environment(authentication: authentication, material: material)
        )
    }

    private static func environment(
        authentication: SSHAuthentication, material: SSHAuthenticationMaterial?, additional: [String: String] = [:]
    ) -> [String: String] {
        var environment = SSHAgentEnvironment.shared.resolvedEnvironment()
        environment.merge(material?.environment ?? [:], uniquingKeysWith: { _, value in value })
        environment.merge(additional, uniquingKeysWith: { _, value in value })
        environment["SSH_ASKPASS_REQUIRE"] = authentication == .password ? "force" : "never"
        if authentication == .password { environment["DISPLAY"] = "zshell" }
        return environment
    }

    func listDirectory(
        endpoint: SSHEndpoint, directory: String,
        authentication: SSHAuthentication = .agent, credentialID: UUID? = nil
    ) throws -> [SSHEndpoint.DirectoryEntry] {
        let output = try run(
            endpoint: endpoint,
            command: [
                "/bin/sh", "-c",
                """
                test -d "$1" && test -r "$1" && test -x "$1" || exit 1
                for item in "$1"/.[!.]* "$1"/..?* "$1"/*; do
                  test -e "$item" || test -L "$item" || continue
                  name=${item##*/}
                  test "$name" != .git || continue
                  case "$name" in .zshell-trash|.zshell-file-*) continue ;; esac
                  kind=0
                  if test ! -L "$item" && test -d "$item"; then kind=1; fi
                  printf '%s\\0%s\\0' "$kind" "$name"
                done
                """, "zshell-files", directory,
            ],
            authentication: authentication, credentialID: credentialID
        )
        guard !output.wasTruncated, output.stdoutIsValidUTF8 else { throw TransportError.failed(status: -1, output: output) }
        let fields = output.stdout.split(separator: "\0", omittingEmptySubsequences: false)
        guard fields.count % 2 == 1, fields.last == "" else { throw TransportError.failed(status: -1, output: output) }
        return stride(from: 0, to: fields.count - 1, by: 2).compactMap { index in
            let name = String(fields[index + 1])
            guard !name.isEmpty, !name.contains("/"), name != ".", name != ".." else { return nil }
            return SSHEndpoint.DirectoryEntry(name: name, isDirectory: fields[index] == "1")
        }
    }

}

nonisolated final class OpenSSHDynamicForward: @unchecked Sendable {
    private let process: Process
    private let directory: URL
    private let errorHandle: FileHandle
    private let lock = NSLock()
    private var closed = false
    private(set) var port: UInt16 = 0

    var isRunning: Bool { process.isRunning }
    var processID: Int32 { process.processIdentifier }

    fileprivate init(
        executableURL: URL, endpoint: SSHEndpoint, timeout: TimeInterval,
        authentication: SSHAuthentication, identityFile: String?, environment: [String: String]
    ) throws {
        directory = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("zsb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700])
        let controlPath = directory.appendingPathComponent("control").path
        process = Process()
        let errors = Pipe()
        errorHandle = errors.fileHandleForReading
        let collector = BoundedOutputCollector(limit: 16_384)
        process.executableURL = executableURL
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        process.environment = environment
        do {
            process.arguments = try endpoint.forwardingArguments(
                controlPath: controlPath, connectTimeout: timeout,
                authentication: authentication, identityFile: identityFile
            )
            try process.run()
            errors.fileHandleForWriting.closeFile()
            DispatchQueue.global(qos: .utility).async { [handle = errorHandle] in
                while let bytes = try? handle.read(upToCount: 4096), !bytes.isEmpty {
                    collector.append(bytes, to: .stderr)
                }
            }
            let deadline = Date().addingTimeInterval(timeout)
            // Control commands address this authenticated master directly;
            // loading the user's config here could add unrelated forwards.
            let controlArguments = ["-F", "/dev/null", "-S", controlPath]
            while true {
                try Task.checkCancellation()
                guard process.isRunning else {
                    throw OpenSSHTransport.TransportError.failed(status: process.terminationStatus, output: collector.output)
                }
                if FileManager.default.fileExists(atPath: controlPath) {
                    let check = try BoundedProcessRunner.run(
                        executableURL: executableURL, arguments: controlArguments + ["-O", "check", "--", endpoint.destination],
                        timeout: 1, outputLimit: 4096, environment: environment
                    )
                    if !check.timedOut, check.terminationStatus == 0 { break }
                }
                guard deadline.timeIntervalSinceNow > 0 else {
                    throw OpenSSHTransport.TransportError.timedOut(collector.output)
                }
                Thread.sleep(forTimeInterval: 0.05)
            }
            for attempt in 0 ..< 3 {
                try Task.checkCancellation()
                let candidate = try Self.availableLoopbackPort()
                let forward = try BoundedProcessRunner.run(
                    executableURL: executableURL,
                    arguments: controlArguments + ["-O", "forward", "-D", "127.0.0.1:\(candidate)", "--", endpoint.destination],
                    timeout: 2, outputLimit: 4096, environment: environment
                )
                if !forward.timedOut, forward.terminationStatus == 0 {
                    port = candidate
                    return
                }
                if attempt == 2 {
                    throw OpenSSHTransport.TransportError.failed(status: forward.terminationStatus, output: forward.output)
                }
            }
        } catch {
            close()
            throw error
        }
    }

    deinit { close() }

    func close() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()
        if process.isRunning { process.terminate() }
        // The app can exit before the reaper runs; the master is already told to stop.
        try? FileManager.default.removeItem(at: directory)
        // Reaping an SSH process must not block the browser's main actor.
        DispatchQueue.global(qos: .utility).async { [process, handle = errorHandle] in
            let deadline = Date().addingTimeInterval(1)
            while process.isRunning, deadline.timeIntervalSinceNow > 0 { Thread.sleep(forTimeInterval: 0.02) }
            if process.isRunning { _ = Darwin.kill(process.processIdentifier, SIGKILL) }
            if process.processIdentifier > 0 { process.waitUntilExit() }
            try? handle.close()
        }
    }

    private static func availableLoopbackPort() throws -> UInt16 {
        let descriptor = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw POSIXError(.ENOBUFS) }
        defer { Darwin.close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else { throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard named == 0 else { throw POSIXError(.EADDRNOTAVAIL) }
        return UInt16(bigEndian: address.sin_port)
    }
}

private nonisolated final class BoundedOutputCollector: @unchecked Sendable {
    enum Stream {
        case stdout
        case stderr
    }

    private let lock = NSLock()
    private var remaining: Int
    private var stdout = Data()
    private var stderr = Data()
    private var truncated = false

    init(limit: Int) {
        remaining = limit
    }

    func append(_ data: Data, to stream: Stream) {
        lock.lock()
        defer { lock.unlock() }
        let count = min(remaining, data.count)
        if count < data.count { truncated = true }
        guard count > 0 else { return }
        switch stream {
        case .stdout:
            stdout.append(data.prefix(count))
        case .stderr:
            stderr.append(data.prefix(count))
        }
        remaining -= count
    }

    var output: BoundedProcessOutput {
        lock.lock()
        defer { lock.unlock() }
        return BoundedProcessOutput(
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self),
            wasTruncated: truncated,
            stdoutIsValidUTF8: String(data: stdout, encoding: .utf8) != nil
        )
    }
}
