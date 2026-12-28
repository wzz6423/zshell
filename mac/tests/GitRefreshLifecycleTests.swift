import Darwin
import Foundation

private nonisolated func require(_ condition: @autoclosure () -> Bool, _ message: String) {
    guard condition() else {
        print("FAIL: \(message)")
        exit(EXIT_FAILURE)
    }
}

@MainActor private func eventually(_ message: String, _ condition: () -> Bool) async throws {
    let deadline = ContinuousClock.now.advanced(by: .seconds(4))
    while !condition() {
        require(ContinuousClock.now < deadline, "Timed out: \(message)")
        try await Task.sleep(for: .milliseconds(5))
    }
}

private nonisolated struct RepositoryFixture {
    let root: URL
    var pids: URL { root.appendingPathComponent(".git/worker-pids") }

    init(_ parent: URL, name: String) throws {
        root = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        git(["init", "-q", "-b", "main"])
        git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-qm", "fixture"])
    }

    func git(_ args: [String]) {
        let result = GitCommandRunner.runData(args, in: root.path, timeout: 2)
        require(result.status == 0, "Fixture Git failed: \(result.stderr)")
    }

    func holdStatus() throws {
        let script = root.appendingPathComponent(".git/hold-status")
        try """
        #!/bin/sh
        trap '' TERM
        printf '%s\\n' "$$" > '\(pids.path)'
        /bin/sleep 3 &
        printf '%s\\n' "$!" >> '\(pids.path)'
        wait
        printf 'fixture\\000'
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        git(["config", "core.fsmonitor", script.path])
    }

    var workers: [pid_t] {
        (try? String(contentsOf: pids, encoding: .utf8))?
            .split(whereSeparator: \.isWhitespace).compactMap { pid_t($0) } ?? []
    }

    var stopped: Bool {
        !workers.isEmpty && workers.allSatisfy { Darwin.kill($0, 0) < 0 && errno == ESRCH }
    }
}

nonisolated enum SSHAuthentication: Equatable, Sendable {
    case agent
    case password
    case privateKeyPath(String)
    case privateKeyContent
}

nonisolated struct RemoteFileSource: Equatable, Sendable {
    let endpoint: SSHEndpoint
    let root: String
    var authentication: SSHAuthentication = .agent
    var credentialID: UUID?
}

nonisolated enum FileSource: Equatable, Sendable {
    case local
    case remote(RemoteFileSource)
    case unavailableRemote
}

nonisolated struct SSHEndpoint: Equatable, Sendable {
    let host: String
}

/// A bounded transport double checks that the model preserves the remote task
/// context, forwards SSH credentials, and surfaces transport errors; it makes
/// no network requests.
nonisolated struct OpenSSHTransport {
    struct Call: Equatable, Sendable {
        let endpoint: SSHEndpoint
        let command: [String]
        let authentication: SSHAuthentication
        let credentialID: UUID?
    }

    enum TransportError: LocalizedError {
        case timedOut
        case failed(status: Int32, output: GitCommandResult)
        var errorDescription: String? { "Fixture SSH timeout" }
    }

    static let lock = NSLock()
    nonisolated(unsafe) static var started = false
    nonisolated(unsafe) static var cancelled = false
    nonisolated(unsafe) static var calls: [Call] = []

    static func resetCalls() {
        lock.withLock { calls.removeAll() }
    }

    static func recordedCalls() -> [Call] {
        lock.withLock { calls }
    }

    func run(
        endpoint: SSHEndpoint,
        command: [String],
        authentication: SSHAuthentication = .agent,
        credentialID: UUID? = nil
    ) throws -> GitCommandResult {
        Self.lock.withLock {
            Self.started = true
            Self.calls.append(
                Call(
                    endpoint: endpoint,
                    command: command,
                    authentication: authentication,
                    credentialID: credentialID
                ))
        }
        if endpoint.host == "auth-fixture" {
            let label: String
            let additions: Int
            switch (authentication, credentialID?.uuidString.prefix(8)) {
            case (.privateKeyPath(let path), _):
                label = "key-\((path as NSString).lastPathComponent)"
                additions = 1
            case (.password, let prefix):
                label = "pw-\(prefix ?? "none")"
                additions = prefix == "11111111" ? 2 : 3
            default:
                label = "other"
                additions = 9
            }
            if command.contains("rev-parse") {
                return GitCommandResult(status: 0, stdout: "/remote/repo\n", stderr: "")
            }
            if command.contains("status") {
                let status = "# branch.oid 1111111111111111111111111111111111111111\0# branch.head \(label)\0"
                return GitCommandResult(status: 0, stdout: status, stderr: "")
            }
            if command.contains("diff") {
                return GitCommandResult(status: 0, stdout: "\(additions)\t0\tfile.txt\n", stderr: "")
            }
        }
        if endpoint.host == "timeout" { throw TransportError.timedOut }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if Task.isCancelled {
                Self.lock.withLock { Self.cancelled = true }
                throw CancellationError()
            }
            Thread.sleep(forTimeInterval: 0.005)
        }
        throw TransportError.timedOut
    }
}

@main struct GitRefreshLifecycleTests {
    @MainActor static func main() async throws {
        setbuf(Darwin.stdout, nil)
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let ready = try RepositoryFixture(root, name: "ready")
        let old = try RepositoryFixture(root, name: "old")
        try old.holdStatus()
        let model = GitStatusModel()
        model.sync(root: old.root.path)
        try await eventually("old Git process started") { old.workers.count == 2 }
        let oldWatchdog = model.testStatusWatchdog!
        let oldWorker = model.testStatusTask!
        let switchedAt = Date()
        model.sync(root: ready.root.path)
        try await eventually("new repository resolved") { model.hasResolvedStatus && !model.isRefreshing }
        try await eventually("old Git process stopped") { old.stopped }
        require(Date().timeIntervalSince(switchedAt) < 1.5, "Old snapshot ran until its natural exit")
        require(oldWorker.isCancelled && oldWatchdog.isCancelled, "Switch lost worker/watchdog ownership")
        require(
            model.isRepo && model.repoRoot == ready.root.path,
            "New repository state: isRepo=\(model.isRepo), root=\(model.repoRoot), expected=\(ready.root.path), error=\(model.statusError ?? "none")"
        )
        require(model.statusError == nil && model.testStatusWatchdog == nil, "Cancelled watchdog published an error")
        print("PASS cwd switch cancelled the detached Git worker and watchdog")

        model.refresh()
        let completedWatchdog = model.testStatusWatchdog!
        try await eventually("normal refresh finished") { !model.isRefreshing }
        require(completedWatchdog.isCancelled && model.testStatusTask == nil, "Completed refresh kept a timer or worker")
        print("PASS successful refresh released its worker and cancelled its watchdog")

        try ready.holdStatus()
        model.refresh()
        try await eventually("pre-operation snapshot started") { ready.workers.count == 2 }
        let preOperationWorker = model.testStatusTask!
        ready.git(["config", "--unset", "core.fsmonitor"])
        model.stageAll()
        try await eventually("Git operation completed") { !model.isBusy && model.operation?.isSuccess == true && !model.isRefreshing }
        try await eventually("pre-operation worker stopped") { ready.stopped }
        require(preOperationWorker.isCancelled, "Git mutation did not cancel the old snapshot")
        require(model.isRepo && model.statusError == nil, "Cancelled snapshot damaged the operation result")
        print("PASS mutation cancelled the pre-operation snapshot and refreshed after success")

        let discarded = try RepositoryFixture(root, name: "discarded")
        try discarded.holdStatus()
        var releasedModel: GitStatusModel? = GitStatusModel()
        weak let weakModel = releasedModel
        releasedModel!.sync(root: discarded.root.path)
        try await eventually("discarded worker started") { discarded.workers.count == 2 }
        let discardedWorker = releasedModel!.testStatusTask!
        let discardedWatchdog = releasedModel!.testStatusWatchdog!
        releasedModel = nil
        require(weakModel == nil, "Refresh retained its model")
        try await eventually("deinit stopped Git worker") { discarded.stopped }
        require(discardedWorker.isCancelled && discardedWatchdog.isCancelled, "Deinit left refresh tasks active")
        print("PASS model deinit cancelled its worker and watchdog")

        model.configureRemote(SSHEndpoint(host: "waiting"))
        model.sync(root: "/remote")
        try await eventually("remote transport started") { OpenSSHTransport.lock.withLock { OpenSSHTransport.started } }
        let remoteWorker = model.testStatusTask!
        model.configureRemote(nil)
        model.sync(root: ready.root.path)
        try await eventually("remote worker observed cancellation") { OpenSSHTransport.lock.withLock { OpenSSHTransport.cancelled } }
        try await eventually("local repository restored") { model.isRepo && !model.isRefreshing }
        require(remoteWorker.isCancelled && model.repoRoot == ready.root.path, "Stale remote result replaced local state")
        model.configureRemote(SSHEndpoint(host: "timeout"))
        model.sync(root: "/remote")
        try await eventually("remote timeout surfaced") { model.hasResolvedStatus && !model.isRefreshing }
        require(model.statusError == "Fixture SSH timeout", "Remote timeout diagnostic changed")
        require(model.testStatusTask == nil && model.testStatusWatchdog == nil, "Remote failure retained tasks")
        print("PASS remote cancellation kept task context and preserved transport timeout errors")

        let authEndpoint = SSHEndpoint(host: "auth-fixture")
        let authModel = GitStatusModel()
        let keyAuth = SSHAuthentication.privateKeyPath("/tmp/fixture-id")
        let idA = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let idB = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!

        OpenSSHTransport.resetCalls()
        authModel.configureRemote(authEndpoint, authentication: keyAuth, credentialID: nil)
        authModel.sync(root: "/remote/repo")
        try await eventually("privateKeyPath remote status resolved") {
            authModel.hasResolvedStatus && !authModel.isRefreshing
        }
        let keyCalls = OpenSSHTransport.recordedCalls()
        require(keyCalls.count == 3, "Expected 3 remote Git commands for privateKeyPath, got \(keyCalls.count)")
        require(
            keyCalls.allSatisfy {
                $0.endpoint == authEndpoint && $0.authentication == keyAuth && $0.credentialID == nil
            },
            "privateKeyPath authentication or credentialID was dropped on remote Git commands"
        )
        require(authModel.branch == "key-fixture-id" && authModel.lineAdditions == 1, "Unexpected privateKeyPath status")

        // Switching auth on the same endpoint and root must clear cached status
        // and re-query all three commands with the new credentials.
        OpenSSHTransport.resetCalls()
        authModel.configureRemote(authEndpoint, authentication: .password, credentialID: idA)
        require(!authModel.isRepo && !authModel.hasResolvedStatus && authModel.branch == nil, "Credential switch kept stale cached state")
        authModel.sync(root: "/remote/repo")
        try await eventually("password credential A remote status resolved") {
            authModel.hasResolvedStatus && !authModel.isRefreshing
        }
        let pwACalls = OpenSSHTransport.recordedCalls()
        require(pwACalls.count == 3, "Expected 3 remote Git commands for password credential A, got \(pwACalls.count)")
        require(
            pwACalls.allSatisfy {
                $0.endpoint == authEndpoint && $0.authentication == .password && $0.credentialID == idA
            },
            "Password authentication or credentialID A was dropped on remote Git commands"
        )
        require(authModel.branch == "pw-11111111" && authModel.lineAdditions == 2, "Stale cache masked credential A status")

        // Switching only credentialID on the same endpoint and auth must also
        // invalidate the cache and forward the replacement credential ID.
        OpenSSHTransport.resetCalls()
        authModel.configureRemote(authEndpoint, authentication: .password, credentialID: idB)
        require(
            !authModel.isRepo && !authModel.hasResolvedStatus && authModel.branch == nil, "Credential ID switch kept stale cached state")
        authModel.sync(root: "/remote/repo")
        try await eventually("password credential B remote status resolved") {
            authModel.hasResolvedStatus && !authModel.isRefreshing
        }
        let pwBCalls = OpenSSHTransport.recordedCalls()
        require(pwBCalls.count == 3, "Expected 3 remote Git commands for password credential B, got \(pwBCalls.count)")
        require(
            pwBCalls.allSatisfy {
                $0.endpoint == authEndpoint && $0.authentication == .password && $0.credentialID == idB
            },
            "Replacement credentialID B was dropped on remote Git commands"
        )
        require(authModel.branch == "pw-22222222" && authModel.lineAdditions == 3, "Stale cache masked credential B status")
        print("PASS remote Git forwarded SSH credentials and cleared cache when switching credentials")

        let syncHarness = SyncGitHarness(git: authModel)
        OpenSSHTransport.resetCalls()
        syncHarness.manager.selectedProject = FixtureProject(
            isRemote: true,
            fileSource: .remote(
                RemoteFileSource(
                    endpoint: authEndpoint, root: "/remote/repo",
                    authentication: .password, credentialID: idA)),
            remoteEndpoint: authEndpoint,
            remoteDirectory: "/remote/repo",
            selectedSession: FixtureSession()
        )
        syncHarness.syncGit()
        try await eventually("ContentView.syncGit resolved credential A") {
            authModel.hasResolvedStatus && !authModel.isRefreshing && authModel.branch == "pw-11111111"
        }
        let syncCalls = OpenSSHTransport.recordedCalls()
        require(syncCalls.count == 3, "ContentView.syncGit expected 3 remote calls, got \(syncCalls.count)")
        require(
            syncCalls.allSatisfy {
                $0.endpoint == authEndpoint && $0.authentication == .password && $0.credentialID == idA
            },
            "ContentView.syncGit did not forward SSH credentials from project.fileSource"
        )
        syncHarness.manager.selectedProject = FixtureProject(
            isRemote: true,
            fileSource: .unavailableRemote,
            remoteEndpoint: nil,
            remoteDirectory: nil,
            selectedSession: FixtureSession()
        )
        syncHarness.syncGit()
        require(!authModel.isRepo && authModel.rootPath.isEmpty, "ContentView.syncGit kept remote state for unavailableRemote")
        print("PASS ContentView.syncGit forwarded fileSource SSH credentials and cleared unavailable remote state")
    }
}
