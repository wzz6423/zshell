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

nonisolated struct SSHEndpoint: Equatable, Sendable {
    let host: String
}

/// A bounded transport double checks that the model preserves the remote task
/// context and surfaces transport errors; it makes no network requests.
nonisolated struct OpenSSHTransport {
    enum TransportError: LocalizedError {
        case timedOut
        case failed(status: Int32, output: GitCommandResult)
        var errorDescription: String? { "Fixture SSH timeout" }
    }

    static let lock = NSLock()
    nonisolated(unsafe) static var started = false
    nonisolated(unsafe) static var cancelled = false

    func run(endpoint: SSHEndpoint, command: [String]) throws -> GitCommandResult {
        Self.lock.withLock { Self.started = true }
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
    }
}
