import AppKit
import Darwin
import Foundation

@main
struct RemoteRelayBackpressureTests {
    @MainActor static func main() throws {
        var passed = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else {
                throw NSError(
                    domain: "RemoteRelayBackpressureTests", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: message])
            }
            passed += 1
        }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("zshell-relay-bp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let statusURL = directory.appendingPathComponent("status.json")
        let controlURL = directory.appendingPathComponent("control.json")

        // 1. A 100 KiB RemoteRelayStatus (above the old 64 KiB cap) round-trips cleanly.
        let largeRecords = (0 ..< 50).map { index in
            RemoteAgentStatus.Record(
                id: "task-\(index)", state: "working", app: "codex",
                message: String(repeating: "m", count: 1_900),
                title: "Task \(index)", kind: "", progress: index, updatedAt: UInt64(index))
        }
        let largeStatus = RemoteRelayStatus(
            state: .connected, relayPID: 100, remotePID: 200, clients: 2,
            activeClientID: UUID().uuidString.lowercased(),
            agentStatus: RemoteAgentStatus(
                phase: "working", app: "codex", message: "active",
                attention: nil, progress: 50, records: largeRecords, generation: 7))
        let largeBytes = try RemoteSessionConnection.encodeStatus(largeStatus)
        try check(
            largeBytes.count > 95 * 1024 && largeBytes.count < RemoteSessionConnection.maximumStatusBytes,
            "expected ~100 KiB status JSON, got \(largeBytes.count) bytes")
        try RemoteSessionRelay.writeStatus(largeStatus, to: statusURL)
        try check(
            RemoteSessionConnection.readStatus(from: statusURL) == largeStatus,
            "100 KiB RemoteRelayStatus did not decode cleanly")

        // 2. Boundary checks: maximumStatusBytes accepted, maximumStatusBytes + 1 rejected.
        var atLimit = largeBytes
        atLimit.append(Data(repeating: 32, count: RemoteSessionConnection.maximumStatusBytes - atLimit.count))
        try atLimit.write(to: statusURL, options: .atomic)
        try check(
            RemoteSessionConnection.readStatus(from: statusURL) == largeStatus,
            "status at maximumStatusBytes was rejected")
        atLimit.append(32)
        try atLimit.write(to: statusURL, options: .atomic)
        try check(
            RemoteSessionConnection.readStatus(from: statusURL) == nil,
            "status above maximumStatusBytes was accepted")

        // 3. Oversized status (> maximumStatusBytes) compacts instead of failing writeStatus.
        let hugeCommand = Array(repeating: String(repeating: "a/", count: 2_000), count: 90)
        let hugeStatus = RemoteRelayStatus(
            state: .connected, relayPID: 100, remotePID: 200, clients: 1,
            agentStatus: RemoteAgentStatus(
                phase: "blocked", app: "codex", message: "approval needed",
                attention: "approval", progress: nil, records: largeRecords, generation: 9),
            sessionCommand: hugeCommand)
        let hugeEncodedCount = try JSONEncoder().encode(hugeStatus).count
        try check(
            hugeEncodedCount > RemoteSessionConnection.maximumStatusBytes,
            "fixture status must exceed maximumStatusBytes")
        try RemoteSessionRelay.writeStatus(hugeStatus, to: statusURL)
        let compacted = RemoteSessionConnection.readStatus(from: statusURL)
        try check(compacted?.state == .connected, "compacted status did not persist")
        try check(compacted?.agentStatus?.phase == "blocked", "compacted status lost agent phase")
        try check(compacted?.sessionCommand == nil, "compacted status retained oversized command")

        // 4. Stdin backpressure threshold and enqueue headroom for control frames.
        try check(
            RemoteSessionRelay.canAcceptStdin(
                outgoingCount: PTYMuxConstants.maximumBacklogBytes - RemoteSessionRelay.inputBackpressureHeadroomBytes - 1),
            "stdin should be accepted just below the backpressure threshold")
        try check(
            !RemoteSessionRelay.canAcceptStdin(
                outgoingCount: PTYMuxConstants.maximumBacklogBytes - RemoteSessionRelay.inputBackpressureHeadroomBytes),
            "stdin should pause once within inputBackpressureHeadroomBytes of backlog limit")

        var fullOutgoing = Data(repeating: 0, count: PTYMuxConstants.maximumBacklogBytes)
        for control in [
            RemoteFrame(kind: "resize", columns: 120, rows: 40),
            RemoteFrame(kind: "ping"),
            RemoteFrame(kind: "claim"),
            RemoteFrame(kind: "agentSeen"),
        ] {
            try RemoteSessionRelay.enqueue(control, into: &fullOutgoing)
        }
        var atInputLimit = Data(repeating: 0, count: PTYMuxConstants.maximumBacklogBytes - 10)
        var rejectedInput = false
        do {
            try RemoteSessionRelay.enqueue(
                RemoteFrame(kind: "input", data: Data(repeating: 0xFF, count: 16).base64EncodedString()),
                into: &atInputLimit)
        } catch { rejectedInput = true }
        try check(rejectedInput, "input frame beyond maximumBacklogBytes must still be rejected")

        var atControlLimit = Data(
            repeating: 0, count: PTYMuxConstants.maximumBacklogBytes + RemoteSessionRelay.controlBacklogHeadroomBytes)
        var rejectedControl = false
        do {
            try RemoteSessionRelay.enqueue(RemoteFrame(kind: "ping"), into: &atControlLimit)
        } catch { rejectedControl = true }
        try check(rejectedControl, "control frame beyond controlBacklogHeadroomBytes must be rejected")

        // Worst-case 16 KiB raw chunk (all 0xFF -> '/' in base64) stays under 32 KiB headroom.
        var worstCase = Data()
        try RemoteSessionRelay.enqueue(
            RemoteFrame(kind: "input", data: Data(repeating: 0xFF, count: RemoteSessionRelay.stdinBufferBytes).base64EncodedString()),
            into: &worstCase)
        try check(
            worstCase.count <= RemoteSessionRelay.inputBackpressureHeadroomBytes,
            "worst-case 16 KiB input frame (\(worstCase.count)) exceeded headroom (\(RemoteSessionRelay.inputBackpressureHeadroomBytes))")

        // 5. Real 1.5 MiB slow-drain stdin paste (with 0xFF bytes) through RemoteSessionRelay.pump.
        let payloadSize = 1_536 * 1024
        var payload = Data(count: payloadSize)
        payload.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for index in 0 ..< payloadSize {
                // Half 0xFF bytes to exercise dense '/' base64 output alongside deterministic data.
                ptr[index] = index % 2 == 0 ? 0xFF : UInt8((index / 2) % 251)
            }
        }
        var stdinPipe: [Int32] = [-1, -1]
        var stdoutPipe: [Int32] = [-1, -1]
        var transportPair: [Int32] = [-1, -1]
        guard pipe(&stdinPipe) == 0, pipe(&stdoutPipe) == 0,
            socketpair(AF_UNIX, SOCK_STREAM, 0, &transportPair) == 0
        else { throw PTYMuxWire.errnoError("pipe/socketpair") }
        defer {
            for fd in stdinPipe + stdoutPipe + transportPair where fd >= 0 { Darwin.close(fd) }
        }
        var smallBuffer: Int32 = 16 * 1024
        _ = setsockopt(transportPair[0], SOL_SOCKET, SO_SNDBUF, &smallBuffer, socklen_t(MemoryLayout<Int32>.size))
        _ = setsockopt(transportPair[1], SOL_SOCKET, SO_RCVBUF, &smallBuffer, socklen_t(MemoryLayout<Int32>.size))
        for fd in [stdinPipe[0], stdoutPipe[1], transportPair[0], transportPair[1]] {
            let flags = fcntl(fd, F_GETFL, 0)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw PTYMuxWire.errnoError("fcntl")
            }
        }

        // Write claim + wake ping control before the paste fills the backlog.
        try RemoteSessionConnection.writePrivate(
            RemoteRelayControl(sequence: 1, action: "claim", wakeSequence: 1), to: controlURL)

        let lock = NSLock()
        var receivedInput = Data()
        var seenKinds: Set<String> = []
        var serverError: Error?
        var serverDone = false
        let serverFinished = DispatchSemaphore(value: 0)
        let releaseStdin = DispatchSemaphore(value: 0)
        let serverFD = transportPair[1]
        let sessionInfo = ZshellJSONValue.object([
            "sessionId": .string(UUID().uuidString.lowercased()),
            "project": .string("/tmp/project"),
            "command": .array([.string("/bin/sh")]),
            "pid": .number(42),
            "startedAt": .number(1),
            "running": .bool(true),
            "columns": .number(80),
            "rows": .number(24),
            "clientCount": .number(1),
            "totalOutputBytes": .number(0),
        ])
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                releaseStdin.signal()
                serverFinished.signal()
            }
            var incoming = Data()
            var readBuffer = [UInt8](repeating: 0, count: 8 * 1024)
            var sentExited = false
            do {
                let deadline = Date().addingTimeInterval(30)
                while Date() < deadline {
                    var descriptor = pollfd(fd: serverFD, events: Int16(POLLIN), revents: 0)
                    let ready = Darwin.poll(&descriptor, 1, 20)
                    if ready > 0 {
                        let count = Darwin.read(serverFD, &readBuffer, readBuffer.count)
                        if count == 0 { break }
                        if count > 0 {
                            incoming.append(contentsOf: readBuffer.prefix(count))
                            while let frame = try RemoteSessionRelay.takeFrame(from: &incoming) {
                                lock.lock()
                                seenKinds.insert(frame.kind)
                                if frame.kind == "input", let text = frame.data, let chunk = Data(base64Encoded: text) {
                                    receivedInput.append(chunk)
                                }
                                let total = receivedInput.count
                                lock.unlock()
                                if frame.kind == "ping" {
                                    let pong = RemoteFrame(kind: "pong", result: sessionInfo)
                                    let wire = try JSONEncoder().encode(pong)
                                    var length = UInt32(wire.count).bigEndian
                                    var bytes = withUnsafeBytes(of: &length) { Data($0) }
                                    bytes.append(wire)
                                    _ = bytes.withUnsafeBytes { Darwin.write(serverFD, $0.baseAddress, $0.count) }
                                }
                                if total == payloadSize && !sentExited {
                                    sentExited = true
                                    let exited = RemoteFrame(kind: "exited", exitCode: 0)
                                    let wire = try JSONEncoder().encode(exited)
                                    var length = UInt32(wire.count).bigEndian
                                    var bytes = withUnsafeBytes(of: &length) { Data($0) }
                                    bytes.append(wire)
                                    _ = bytes.withUnsafeBytes { Darwin.write(serverFD, $0.baseAddress, $0.count) }
                                }
                            }
                            // Pace reads so outgoing fills toward 1 MiB and triggers real backpressure.
                            if !sentExited { Thread.sleep(forTimeInterval: 0.004) }
                        }
                    }
                    if sentExited { break }
                }
                lock.lock()
                serverDone = sentExited
                lock.unlock()
            } catch {
                lock.lock()
                serverError = error
                lock.unlock()
            }
        }

        let writerFinished = DispatchSemaphore(value: 0)
        let writeFD = stdinPipe[1]
        stdinPipe[1] = -1
        var writerError: Error?
        DispatchQueue.global(qos: .userInitiated).async {
            defer {
                _ = releaseStdin.wait(timeout: .now() + 30)
                Darwin.close(writeFD)
                writerFinished.signal()
            }
            payload.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let count = Darwin.write(writeFD, raw.baseAddress!.advanced(by: offset), min(64 * 1024, raw.count - offset))
                    if count > 0 {
                        offset += count
                    } else if count < 0 && errno != EINTR {
                        writerError = PTYMuxWire.errnoError("write stdin")
                        return
                    }
                }
            }
        }

        var output = Data()
        var status = RemoteRelayStatus(state: .connected, relayPID: getpid(), remotePID: 42, clients: 1)
        var controls = RemoteSessionRelay.Controls()
        let exitCode = try RemoteSessionRelay.pump(
            transportInput: transportPair[0], transportOutput: transportPair[0],
            stdinFD: stdinPipe[0], stdoutFD: stdoutPipe[1],
            output: &output, status: &status, statusURL: statusURL,
            controlURL: controlURL, controls: &controls)
        try check(writerFinished.wait(timeout: .now() + 10) == .success, "stdin writer did not finish")
        try check(serverFinished.wait(timeout: .now() + 10) == .success, "fake server did not finish")
        lock.lock()
        let finalReceived = receivedInput
        let finalKinds = seenKinds
        let finalError = serverError
        let finalDone = serverDone
        lock.unlock()
        try check(writerError == nil, "stdin writer failed: \(String(describing: writerError))")
        try check(finalError == nil, "fake server failed: \(String(describing: finalError))")
        try check(finalDone && exitCode == 0, "relay exited unexpectedly: code=\(String(describing: exitCode))")
        try check(finalReceived == payload, "received \(finalReceived.count) bytes, expected \(payloadSize) matching bytes")
        try check(finalKinds.contains("claim") && finalKinds.contains("ping"), "control frames missing: \(finalKinds)")

        // 6. Ordered control action queue in control.json.
        func makeNonblockingPair() throws -> (stdin: [Int32], stdout: [Int32], transport: [Int32]) {
            var inPipe: [Int32] = [-1, -1]
            var outPipe: [Int32] = [-1, -1]
            var pair: [Int32] = [-1, -1]
            guard pipe(&inPipe) == 0, pipe(&outPipe) == 0, socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0 else {
                throw PTYMuxWire.errnoError("pipe/socketpair")
            }
            for fd in [inPipe[0], outPipe[1], pair[0], pair[1]] {
                let flags = fcntl(fd, F_GETFL, 0)
                guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
                    throw PTYMuxWire.errnoError("fcntl")
                }
            }
            return (inPipe, outPipe, pair)
        }

        func runQueuedPump(
            controlURL: URL, controls: inout RemoteSessionRelay.Controls,
            status: inout RemoteRelayStatus, expectedKinds: [String]
        ) throws -> (exitCode: Int32?, receivedKinds: [String]) {
            let fds = try makeNonblockingPair()
            defer {
                for fd in fds.stdin + fds.stdout + fds.transport where fd >= 0 { Darwin.close(fd) }
            }
            let serverLock = NSLock()
            var receivedKinds: [String] = []
            var serverErr: Error?
            let done = DispatchSemaphore(value: 0)
            let serverFD = fds.transport[1]
            DispatchQueue.global(qos: .userInitiated).async {
                defer { done.signal() }
                var incoming = Data()
                var readBuffer = [UInt8](repeating: 0, count: 4 * 1024)
                var sentExit = false
                do {
                    let deadline = Date().addingTimeInterval(5)
                    while Date() < deadline && !sentExit {
                        var descriptor = pollfd(fd: serverFD, events: Int16(POLLIN), revents: 0)
                        if Darwin.poll(&descriptor, 1, 20) <= 0 { continue }
                        let count = Darwin.read(serverFD, &readBuffer, readBuffer.count)
                        if count <= 0 { break }
                        incoming.append(contentsOf: readBuffer.prefix(count))
                        while let frame = try RemoteSessionRelay.takeFrame(from: &incoming) {
                            if frame.kind == "ping" {
                                let pong = RemoteFrame(kind: "pong", result: sessionInfo)
                                let wire = try JSONEncoder().encode(pong)
                                var length = UInt32(wire.count).bigEndian
                                var bytes = withUnsafeBytes(of: &length) { Data($0) }
                                bytes.append(wire)
                                _ = bytes.withUnsafeBytes { Darwin.write(serverFD, $0.baseAddress, $0.count) }
                                continue
                            }
                            serverLock.lock()
                            receivedKinds.append(frame.kind)
                            let enough = expectedKinds.allSatisfy { receivedKinds.contains($0) }
                            serverLock.unlock()
                            if !expectedKinds.isEmpty && enough && !sentExit {
                                sentExit = true
                                let exited = RemoteFrame(kind: "exited", exitCode: 0)
                                let wire = try JSONEncoder().encode(exited)
                                var length = UInt32(wire.count).bigEndian
                                var bytes = withUnsafeBytes(of: &length) { Data($0) }
                                bytes.append(wire)
                                _ = bytes.withUnsafeBytes { Darwin.write(serverFD, $0.baseAddress, $0.count) }
                            }
                        }
                    }
                } catch {
                    serverLock.lock()
                    serverErr = error
                    serverLock.unlock()
                }
            }
            var pumpOutput = Data()
            let code = try RemoteSessionRelay.pump(
                transportInput: fds.transport[0], transportOutput: fds.transport[0],
                stdinFD: fds.stdin[0], stdoutFD: fds.stdout[1],
                output: &pumpOutput, status: &status, statusURL: statusURL,
                controlURL: controlURL, controls: &controls)
            if expectedKinds.isEmpty {
                Darwin.close(fds.transport[0])
            }
            _ = done.wait(timeout: .now() + 5)
            serverLock.lock()
            let finalErr = serverErr
            let kinds = receivedKinds
            serverLock.unlock()
            try check(finalErr == nil, "queued control fake server failed: \(String(describing: finalErr))")
            return (code, kinds)
        }

        // (a) Back-to-back takeControl() + markAgentSeen() delivers both frames in order.
        let host = try RemoteHost(name: "Queue fixture", address: "ssh://example.com", serverPath: "/usr/local/bin/zshell-server")
        let connection = try RemoteSessionConnection(
            host: host, directory: "/srv/project", sessionID: UUID(),
            createIfMissing: false, command: nil, launchSettings: TerminalLaunchSettings())
        defer { connection.stopMonitoring() }
        let queueControlURL = connection.directoryURL.appendingPathComponent("control.json")

        connection.takeControl()
        connection.markAgentSeen()
        let claimAndSeen = try JSONDecoder().decode(RemoteRelayControl.self, from: Data(contentsOf: queueControlURL))
        try check(
            claimAndSeen.actions?.map(\.action) == ["claim", "agentSeen"]
                && claimAndSeen.sequence == 2 && claimAndSeen.action == "agentSeen",
            "control.json records both back-to-back actions while retaining latest compatibility fields")
        var queueControls = RemoteSessionRelay.Controls()
        var queueStatus = RemoteRelayStatus(state: .connected, relayPID: getpid(), remotePID: 42, clients: 1)
        let firstPump = try runQueuedPump(
            controlURL: queueControlURL, controls: &queueControls,
            status: &queueStatus, expectedKinds: ["claim", "agentSeen"])
        try check(
            firstPump.exitCode == 0 && firstPump.receivedKinds == ["claim", "agentSeen"],
            "back-to-back takeControl + markAgentSeen delivered \(firstPump.receivedKinds)")

        // (b) detach() -> paused -> back-to-back reconnect() + takeControl() exits pause and sends claim.
        connection.detach()
        var idleStdin: [Int32] = [-1, -1]
        var idleStdout: [Int32] = [-1, -1]
        guard pipe(&idleStdin) == 0, pipe(&idleStdout) == 0 else { throw PTYMuxWire.errnoError("pipe") }
        defer {
            for fd in idleStdin + idleStdout where fd >= 0 { Darwin.close(fd) }
        }
        let pausedPump = try runQueuedPump(
            controlURL: queueControlURL, controls: &queueControls,
            status: &queueStatus, expectedKinds: [])
        try check(
            pausedPump.exitCode == nil && queueControls.paused && queueStatus.state == .detached,
            "detach pauses relay pump")
        var idleOutput = Data()
        let stayedAlive = try RemoteSessionRelay.idle(
            until: Date().addingTimeInterval(0.05), stdinFD: idleStdin[0], stdoutFD: idleStdout[1],
            output: &idleOutput, controlURL: queueControlURL, controls: &queueControls)
        try check(stayedAlive && queueControls.paused && !queueControls.reconnect, "relay stays paused while detached")
        connection.reconnect()
        connection.takeControl()
        let wokeFromPause = try RemoteSessionRelay.idle(
            until: Date().addingTimeInterval(1.0), stdinFD: idleStdin[0], stdoutFD: idleStdout[1],
            output: &idleOutput, controlURL: queueControlURL, controls: &queueControls)
        try check(
            wokeFromPause && !queueControls.paused && queueControls.reconnect && queueControls.claim,
            "back-to-back reconnect + takeControl exits paused state with claim queued")
        queueControls.reconnect = false
        let reconnectedPump = try runQueuedPump(
            controlURL: queueControlURL, controls: &queueControls,
            status: &queueStatus, expectedKinds: ["claim"])
        try check(
            reconnectedPump.exitCode == 0 && reconnectedPump.receivedKinds == ["claim"],
            "reconnected relay delivered queued claim frame: \(reconnectedPump.receivedKinds)")

        // (c) Queue is capped to the last 32 entries.
        for index in 0 ..< 40 {
            if index % 2 == 0 { connection.takeControl() } else { connection.markAgentSeen() }
        }
        let capped = try JSONDecoder().decode(RemoteRelayControl.self, from: Data(contentsOf: queueControlURL))
        try check(
            capped.actions?.count == RemoteRelayControl.maximumActions
                && capped.actions?.first?.sequence == 14
                && capped.actions?.last?.sequence == 45
                && capped.sequence == 45 && capped.action == "agentSeen",
            "control queue stays capped at last \(RemoteRelayControl.maximumActions) actions")

        // (d) Legacy single-slot, queue-only, unsorted/duplicate, and reconnect->detach decoding.
        let legacyURL = directory.appendingPathComponent("legacy-control.json")
        try Data(#"{"sequence":1,"action":"claim","wakeSequence":2}"#.utf8).write(to: legacyURL, options: .atomic)
        var compatControls = RemoteSessionRelay.Controls()
        RemoteSessionRelay.readControls(legacyURL, into: &compatControls)
        try check(
            compatControls.lastSequence == 1 && compatControls.claim
                && compatControls.wakeSequence == 2 && compatControls.wake,
            "legacy single-slot control.json still decodes")
        compatControls.claim = false
        compatControls.wake = false
        try Data(
            #"{"actions":[{"sequence":3,"action":"agentSeen"},{"sequence":2,"action":"claim"},{"sequence":2,"action":"claim"}],"wakeSequence":2}"#
                .utf8
        ).write(to: legacyURL, options: .atomic)
        RemoteSessionRelay.readControls(legacyURL, into: &compatControls)
        try check(
            compatControls.lastSequence == 3 && compatControls.claim && compatControls.agentSeen && !compatControls.wake,
            "queue-only unsorted control.json replays newer entries in sequence order")
        compatControls.claim = false
        compatControls.agentSeen = false
        RemoteSessionRelay.readControls(legacyURL, into: &compatControls)
        try check(!compatControls.claim && !compatControls.agentSeen, "already-consumed sequences are not replayed")
        try Data(
            #"{"actions":[{"sequence":4,"action":"reconnect"},{"sequence":5,"action":"detach"}]}"#.utf8
        ).write(to: legacyURL, options: .atomic)
        RemoteSessionRelay.readControls(legacyURL, into: &compatControls)
        try check(
            compatControls.lastSequence == 5 && compatControls.paused && !compatControls.reconnect && !compatControls.wake,
            "queued reconnect followed by detach clears reconnect and stays paused")

        // 7. utf8Prefix and oversized status messages truncate on unicodeScalar boundaries.
        let messageBudget = 16 * 1024
        let rawEncoder = JSONEncoder()
        rawEncoder.outputFormatting = [.withoutEscapingSlashes]
        for (label, message) in [
            ("CRLF", String(repeating: "\r\n", count: 170_000)),
            ("ZWJ emoji", String(repeating: "👨‍👩‍👧‍👦", count: 14_000)),
            ("combining marks", String(repeating: "a" + String(repeating: "\u{0301}", count: 40), count: 4_100)),
        ] {
            let oversized = RemoteRelayStatus(state: .failed, message: message)
            let rawSize = try rawEncoder.encode(oversized).count
            try check(
                rawSize > RemoteSessionConnection.maximumStatusBytes,
                "\(label) fixture must exceed maximumStatusBytes (got \(rawSize) bytes)")
            let encoded = try RemoteSessionConnection.encodeStatus(oversized)
            try check(
                encoded.count <= RemoteSessionConnection.maximumStatusBytes,
                "\(label) encoded status exceeded maximumStatusBytes (\(encoded.count))")
            let decoded = try JSONDecoder().decode(RemoteRelayStatus.self, from: encoded)
            let truncated = decoded.message ?? ""
            try check(
                decoded.state == .failed && !truncated.isEmpty && truncated.utf8.count <= messageBudget,
                "\(label) status message was not truncated within \(messageBudget) UTF-8 bytes (got \(truncated.utf8.count))")
            try check(
                message.unicodeScalars.starts(with: truncated.unicodeScalars),
                "\(label) truncated message is not a unicodeScalar prefix of the input")
        }
        try check(RemoteSessionConnection.utf8Prefix("abc", maxBytes: 0) == "", "maxBytes 0 must return empty string")
        try check(RemoteSessionConnection.utf8Prefix("abc", maxBytes: -5) == "", "negative maxBytes must return empty string")
        try check(RemoteSessionConnection.utf8Prefix("", maxBytes: 16) == "", "empty string must return empty string")
        try check(
            Array(RemoteSessionConnection.utf8Prefix("\r\n\r\n", maxBytes: 3).utf8) == Array("\r\n\r".utf8),
            "utf8Prefix must stop on scalar boundary inside CRLF")
        try check(
            Array(RemoteSessionConnection.utf8Prefix("👨‍👩‍👧‍👦", maxBytes: 4).utf8) == Array("👨".utf8),
            "utf8Prefix must fit first scalar of ZWJ emoji within 4 bytes")
        try check(
            Array(RemoteSessionConnection.utf8Prefix("👨‍👩‍👧‍👦", maxBytes: 6).utf8) == Array("👨".utf8),
            "utf8Prefix must not exceed 6 bytes when next ZWJ scalar is 3 bytes")
        try check(
            Array(RemoteSessionConnection.utf8Prefix("👨‍👩‍👧‍👦", maxBytes: 7).utf8) == Array("👨\u{200D}".utf8),
            "utf8Prefix must include 3-byte ZWJ scalar at exactly 7 bytes")
        try check(
            Array(RemoteSessionConnection.utf8Prefix("a\u{0301}\u{0301}", maxBytes: 2).utf8) == Array("a".utf8),
            "utf8Prefix must stop before combining mark that exceeds budget")
        try check(
            Array(RemoteSessionConnection.utf8Prefix("a\u{0301}\u{0301}", maxBytes: 3).utf8) == Array("a\u{0301}".utf8),
            "utf8Prefix must include combining mark that fits exact byte budget")
        try check(
            RemoteSessionConnection.utf8Prefix("abc", maxBytes: Int.max) == "abc",
            "utf8Prefix must handle Int.max without overflow")

        print("Remote relay backpressure tests: \(passed) passed, 0 failed")
    }
}
