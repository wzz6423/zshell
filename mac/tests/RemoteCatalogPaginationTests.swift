import Darwin
import Foundation

@main
struct RemoteCatalogPaginationTests {
    private static func makeSessionJSON(id: String, project: String, startedAt: Double) -> ZshellJSONValue {
        .object([
            "sessionId": .string(id),
            "project": .string(project),
            "command": .array([.string("/bin/sh")]),
            "pid": .number(42),
            "startedAt": .number(startedAt),
            "running": .bool(true),
            "columns": .number(80),
            "rows": .number(24),
            "clientCount": .number(1),
            "totalOutputBytes": .number(0),
        ])
    }

    private static func makeConversationJSON(
        provider: String, sessionID: String, project: String, remoteSessionID: String,
        updatedAt: Double, env: [String: ZshellJSONValue]
    ) -> ZshellJSONValue {
        .object([
            "identity": .object([
                "provider": .string(provider),
                "sessionID": .string(sessionID),
                "workingDirectory": .string(project),
                "configurationEnvironment": .object(env),
            ]),
            "project": .string(project),
            "remoteSessionID": .string(remoteSessionID),
            "startedAt": .number(updatedAt - 10),
            "updatedAt": .number(updatedAt),
        ])
    }

    private static func writeExact(_ fd: Int32, _ data: Data, timeout: TimeInterval = 10) throws {
        let deadline = Date().addingTimeInterval(timeout)
        try data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let remaining = max(0, Int32(deadline.timeIntervalSinceNow * 1000))
                guard remaining > 0 else {
                    throw RemoteHostError.message("wire write timed out")
                }
                var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, min(remaining, 250))
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { throw PTYMuxWire.errnoError("poll") }
                let written = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && (errno == EINTR || errno == EAGAIN) {
                    continue
                } else {
                    throw PTYMuxWire.errnoError("write")
                }
            }
        }
    }

    private static func readExact(_ fd: Int32, _ count: Int, timeout: TimeInterval = 10) throws -> Data {
        var buffer = Data(count: count)
        let deadline = Date().addingTimeInterval(timeout)
        try buffer.withUnsafeMutableBytes { raw in
            var offset = 0
            while offset < count {
                let remaining = max(0, Int32(deadline.timeIntervalSinceNow * 1000))
                guard remaining > 0 else {
                    throw RemoteHostError.message("wire read timed out")
                }
                var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = Darwin.poll(&descriptor, 1, min(remaining, 250))
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { throw PTYMuxWire.errnoError("poll") }
                let received = Darwin.read(fd, raw.baseAddress!.advanced(by: offset), count - offset)
                if received > 0 {
                    offset += received
                } else if received < 0 && (errno == EINTR || errno == EAGAIN) {
                    continue
                } else {
                    throw RemoteHostError.message("wire connection closed")
                }
            }
        }
        return buffer
    }

    static func main() throws {
        var passed = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else {
                throw NSError(
                    domain: "RemoteCatalogPaginationTests", code: 1,
                    userInfo: [NSLocalizedDescriptionKey: message])
            }
            passed += 1
        }

        let project = "/tmp/paginated-project"

        // 1. Multi-page list + agentHistory with duplicate overlap across pages.
        do {
            let s1 = "11111111-1111-4111-8111-111111111111"
            let s2 = "22222222-2222-4222-8222-222222222222"
            let s3 = "33333333-3333-4333-8333-333333333333"
            let c1 = makeConversationJSON(
                provider: "opencode", sessionID: "ses_0001", project: project, remoteSessionID: s1, updatedAt: 100,
                env: ["XDG_CONFIG_HOME": .string("/a"), "OPENCODE_CONFIG": .string("/b")])
            let c2First = makeConversationJSON(
                provider: "opencode", sessionID: "ses_0002", project: project, remoteSessionID: s2, updatedAt: 200,
                env: ["XDG_CONFIG_HOME": .string("/c"), "OPENCODE_CONFIG": .string("/d")])
            // Duplicate of c2 with keys supplied in a different dictionary order.
            let c2Duplicate = makeConversationJSON(
                provider: "opencode", sessionID: "ses_0002", project: project, remoteSessionID: s2, updatedAt: 201,
                env: ["OPENCODE_CONFIG": .string("/d"), "XDG_CONFIG_HOME": .string("/c")])
            let c3 = makeConversationJSON(
                provider: "opencode", sessionID: "ses_0003", project: project, remoteSessionID: s3, updatedAt: 300,
                env: ["XDG_CONFIG_HOME": .string("/e")])

            var seenRequests: [(String, UInt64?)] = []
            let listings = try RemoteHostClient.catalog { frame in
                seenRequests.append((frame.kind, frame.offset))
                switch (frame.kind, frame.offset) {
                case ("hello", nil):
                    return RemoteFrame(
                        kind: "result",
                        result: .object([
                            "capabilities": .array([.string("agentHistory"), .string("catalogPagination")])
                        ]))
                case ("projects", nil):
                    return RemoteFrame(kind: "result", result: .array([.string(project)]))
                case ("list", 0):
                    return RemoteFrame(
                        kind: "result",
                        result: .object([
                            "items": .array([
                                makeSessionJSON(id: s1, project: project, startedAt: 1),
                                makeSessionJSON(id: s2, project: project, startedAt: 2),
                            ]),
                            "nextOffset": .number(2),
                            "total": .number(3),
                        ]))
                case ("list", 2):
                    return RemoteFrame(
                        kind: "result",
                        result: .object([
                            "items": .array([
                                makeSessionJSON(id: s2, project: project, startedAt: 2),
                                makeSessionJSON(id: s3, project: project, startedAt: 3),
                            ]),
                            "total": .number(3),
                        ]))
                case ("agentHistory", 0):
                    return RemoteFrame(
                        kind: "result",
                        result: .object([
                            "items": .array([c1, c2First]),
                            "nextOffset": .number(2),
                            "total": .number(3),
                        ]))
                case ("agentHistory", 2):
                    return RemoteFrame(
                        kind: "result",
                        result: .object([
                            "items": .array([c2Duplicate, c3]),
                            "total": .number(3),
                        ]))
                default:
                    throw RemoteHostError.message("unexpected frame: \(frame.kind) offset=\(String(describing: frame.offset))")
                }
            }
            try check(listings.count == 1, "expected 1 project listing")
            try check(listings[0].directory == project, "unexpected project directory")
            try check(listings[0].sessions.map(\.sessionId) == [s1, s2, s3], "sessions did not deduplicate in order")
            try check(
                listings[0].conversations.map(\.remoteSessionID) == [s1, s2, s3],
                "conversations did not deduplicate in order")
            try check(
                listings[0].conversations[1].updatedAt == 200,
                "first occurrence of duplicate conversation should be preserved")
            try check(
                seenRequests.map(\.0) == ["hello", "projects", "list", "list", "agentHistory", "agentHistory"],
                "unexpected request sequence: \(seenRequests)")
        }

        // 2. Legacy server without catalogPagination falls back to unpaginated raw arrays.
        do {
            let s1 = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
            var seenOffsets: [UInt64?] = []
            let listings = try RemoteHostClient.catalog { frame in
                if frame.kind == "list" || frame.kind == "agentHistory" {
                    seenOffsets.append(frame.offset)
                }
                switch frame.kind {
                case "hello":
                    return RemoteFrame(
                        kind: "result",
                        result: .object(["capabilities": .array([.string("agentHistory"), .string("agentFork")])]))
                case "projects":
                    return RemoteFrame(kind: "result", result: .array([.string(project)]))
                case "list":
                    return RemoteFrame(
                        kind: "result", result: .array([makeSessionJSON(id: s1, project: project, startedAt: 1)]))
                case "agentHistory":
                    return RemoteFrame(
                        kind: "result",
                        result: .array([
                            makeConversationJSON(
                                provider: "opencode", sessionID: "ses_legacy", project: project,
                                remoteSessionID: s1, updatedAt: 10, env: [:])
                        ]))
                default:
                    throw RemoteHostError.message("unexpected legacy frame: \(frame.kind)")
                }
            }
            try check(seenOffsets == [nil, nil], "legacy server must receive nil offsets, got \(seenOffsets)")
            try check(listings[0].sessions.map(\.sessionId) == [s1], "legacy list decoding failed")
            try check(
                listings[0].conversations.map(\.remoteSessionID) == [s1],
                "legacy agentHistory decoding failed")
        }

        // 3. Malformed nextOffset <= offset fails immediately without looping.
        for badNext: UInt64 in [0, 1, 2] {
            var calls = 0
            var failed = false
            do {
                _ = try RemoteHostClient.catalog { frame in
                    switch frame.kind {
                    case "hello":
                        return RemoteFrame(
                            kind: "result",
                            result: .object(["capabilities": .array([.string("catalogPagination")])]))
                    case "projects":
                        return RemoteFrame(kind: "result", result: .array([.string(project)]))
                    case "list":
                        calls += 1
                        let offset = frame.offset ?? 0
                        if offset == 0 && badNext != 0 {
                            return RemoteFrame(
                                kind: "result",
                                result: .object(["items": .array([]), "nextOffset": .number(2), "total": .number(10)]))
                        }
                        return RemoteFrame(
                            kind: "result",
                            result: .object([
                                "items": .array([]), "nextOffset": .number(Double(badNext)), "total": .number(10),
                            ]))
                    default:
                        throw RemoteHostError.message("unexpected frame")
                    }
                }
            } catch RemoteHostError.message {
                failed = true
            }
            let expectedCalls = badNext == 0 ? 1 : 2
            try check(failed && calls == expectedCalls, "badNext=\(badNext) failed=\(failed) calls=\(calls)")
        }

        // 4. Server exceeding 256 pages fails cleanly without hanging.
        do {
            var pageCalls = 0
            var failed = false
            do {
                _ = try RemoteHostClient.catalog { frame in
                    switch frame.kind {
                    case "hello":
                        return RemoteFrame(
                            kind: "result",
                            result: .object(["capabilities": .array([.string("catalogPagination")])]))
                    case "projects":
                        return RemoteFrame(kind: "result", result: .array([.string(project)]))
                    case "list":
                        pageCalls += 1
                        let next = (frame.offset ?? 0) + 1
                        return RemoteFrame(
                            kind: "result",
                            result: .object([
                                "items": .array([]), "nextOffset": .number(Double(next)), "total": .number(10_000),
                            ]))
                    default:
                        throw RemoteHostError.message("unexpected frame")
                    }
                }
            } catch RemoteHostError.message {
                failed = true
            }
            try check(failed && pageCalls == 256, "expected failure at 256 pages, got failed=\(failed) calls=\(pageCalls)")
        }

        // 5. Live end-to-end wire test against zshell-server over real ZSRM0001 framing.
        guard let serverPath = ProcessInfo.processInfo.environment["ZSHELL_TEST_SERVER_BINARY"], !serverPath.isEmpty else {
            throw RemoteHostError.message("ZSHELL_TEST_SERVER_BINARY environment variable is required")
        }
        // Use /tmp with a short name so state/control.sock stays well below macOS's 104-byte sun_path limit.
        let tempRoot = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("zs-pg-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let stateURL = tempRoot.appendingPathComponent("state", isDirectory: true)
        let projectURL = tempRoot.appendingPathComponent("project", isDirectory: true)
        try FileManager.default.createDirectory(
            at: stateURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try FileManager.default.createDirectory(
            at: projectURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        // Foundation's resolvingSymlinksInPath() strips /private from /tmp; realpath matches Rust's fs::canonicalize.
        guard let resolved = Darwin.realpath(projectURL.path, nil) else {
            throw PTYMuxWire.errnoError("realpath")
        }
        defer { free(resolved) }
        let canonicalProject = String(cString: resolved)
        let padding = String(repeating: "segment/", count: 45)
        var conversations: [[String: Any]] = []
        var expectedIDs: [String] = []
        // Store newest first to match History::note ordering on disk.
        for index in (0 ..< 200).reversed() {
            let remoteID = String(format: "00000000-0000-4000-8000-%012x", index)
            expectedIDs.append(remoteID)
            var env: [String: String] = [:]
            for key in [
                "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
                "OPENCODE_CONFIG_DIR", "OPENCODE_CONFIG", "OPENCODE_TUI_CONFIG",
            ] {
                env[key] = "/opt/profiles/\(index)/\(padding)\(key)"
            }
            conversations.append([
                "identity": [
                    "provider": "opencode",
                    "sessionID": String(format: "ses_%016x", index),
                    "workingDirectory": canonicalProject,
                    "configDirectory": "/opt/config/\(index)/\(padding)cfg",
                    "sessionFile": NSNull(),
                    "alias": "agent-\(index)",
                    "configurationEnvironment": env,
                ],
                "project": canonicalProject,
                "remoteSessionID": remoteID,
                "startedAt": Double(index + 1),
                "updatedAt": Double(index + 1),
                "endedAt": Double(index + 2),
                "title": "Conversation \(index)",
            ])
        }
        let historyData = try JSONSerialization.data(withJSONObject: conversations, options: [.withoutEscapingSlashes])
        try check(
            historyData.count > PTYMuxConstants.maximumFrameBytes && historyData.count <= 2 * 1024 * 1024,
            "expected >256 KiB and <=2 MiB conversations.json, got \(historyData.count) bytes")
        let historyURL = stateURL.appendingPathComponent("conversations.json")
        FileManager.default.createFile(
            atPath: historyURL.path, contents: historyData, attributes: [.posixPermissions: 0o600])

        let bridge = Process()
        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        bridge.executableURL = URL(fileURLWithPath: serverPath)
        bridge.arguments = ["bridge", "--state", stateURL.path]
        bridge.standardInput = stdinPipe
        bridge.standardOutput = stdoutPipe
        bridge.standardError = stderrPipe
        try bridge.run()
        defer {
            try? stdinPipe.fileHandleForWriting.close()
            let stop = Process()
            stop.executableURL = URL(fileURLWithPath: serverPath)
            stop.arguments = ["stop", "--state", stateURL.path]
            stop.standardOutput = FileHandle.nullDevice
            stop.standardError = FileHandle.nullDevice
            try? stop.run()
            stop.waitUntilExit()
            if bridge.isRunning { bridge.terminate() }
            bridge.waitUntilExit()
        }
        stdinPipe.fileHandleForReading.closeFile()
        stdoutPipe.fileHandleForWriting.closeFile()
        stderrPipe.fileHandleForWriting.closeFile()
        let stderrLock = NSLock()
        var stderrData = Data()
        let stderrDone = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .utility).async {
            defer { stderrDone.signal() }
            while let data = try? stderrPipe.fileHandleForReading.read(upToCount: 4096), !data.isEmpty {
                stderrLock.lock()
                if stderrData.count < 8_192 {
                    stderrData.append(data.prefix(8_192 - stderrData.count))
                }
                stderrLock.unlock()
            }
        }
        func bridgeStderr() -> String {
            _ = stderrDone.wait(timeout: .now() + 0.2)
            stderrLock.lock()
            let copy = stderrData
            stderrLock.unlock()
            return String(decoding: copy, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let writeFD = stdinPipe.fileHandleForWriting.fileDescriptor
        let readFD = stdoutPipe.fileHandleForReading.fileDescriptor
        let magic = Data("ZSRM0001".utf8)
        let replyMagic: Data
        do {
            try writeExact(writeFD, magic)
            replyMagic = try readExact(readFD, 8)
        } catch {
            throw RemoteHostError.message("\(error.localizedDescription); stderr=\(bridgeStderr())")
        }
        try check(replyMagic == magic, "unexpected ZSRM0001 handshake reply")

        var wireKinds: [(String, UInt64?, Int)] = []
        let liveListings = try RemoteHostClient.catalog { frame in
            var request = frame
            request.requestId = UUID().uuidString
            let payload = try JSONEncoder().encode(request)
            try check(payload.count <= PTYMuxConstants.maximumFrameBytes, "request exceeded MAX_FRAME")
            var length = UInt32(payload.count).bigEndian
            var wire = withUnsafeBytes(of: &length) { Data($0) }
            wire.append(payload)
            try writeExact(writeFD, wire)
            let prefix = try readExact(readFD, 4)
            let responseLength = prefix.withUnsafeBytes { Int(UInt32(bigEndian: $0.loadUnaligned(as: UInt32.self))) }
            try check(
                (1 ... PTYMuxConstants.maximumFrameBytes).contains(responseLength),
                "response frame length out of bounds: \(responseLength)")
            let responseBytes = try readExact(readFD, responseLength)
            let response = try JSONDecoder().decode(RemoteFrame.self, from: responseBytes)
            try check(response.version == 1 && response.requestId == request.requestId, "invalid response header")
            if let error = response.error {
                throw RemoteHostError.message(error)
            }
            wireKinds.append((frame.kind, frame.offset, responseBytes.count))
            return response
        }

        let historyPages = wireKinds.filter { $0.0 == "agentHistory" }
        try check(wireKinds.first?.0 == "hello", "expected hello before projects, got \(wireKinds)")
        try check(
            liveListings.count == 1 && liveListings[0].conversations.count == 200,
            "expected 200 live conversations, got listings=\(liveListings.count) count=\(liveListings.first?.conversations.count ?? -1) wire=\(wireKinds)"
        )
        try check(
            historyPages.count > 1,
            "expected multiple agentHistory pages, got \(historyPages.count) wire=\(wireKinds) historyBytes=\(historyData.count)")
        try check(historyPages.first?.1 == 0, "expected first agentHistory page at offset 0")
        try check(
            historyPages.allSatisfy { $0.2 <= PTYMuxConstants.maximumFrameBytes },
            "every agentHistory wire frame must stay <= 256 KiB")
        try check(liveListings.count == 1, "expected 1 live project listing")
        try check(liveListings[0].directory == canonicalProject, "live project mismatch")
        try check(
            liveListings[0].conversations.map(\.remoteSessionID) == expectedIDs,
            "live paginated catalog did not return all 200 conversations losslessly in order")
        try check(
            liveListings[0].conversations.allSatisfy {
                $0.identity.objectValue?["configurationEnvironment"]?.objectValue != nil
            },
            "live paginated conversations lost configurationEnvironment")

        print("Remote catalog pagination tests: \(passed) passed, 0 failed")
    }
}
