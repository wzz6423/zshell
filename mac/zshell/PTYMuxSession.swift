import Darwin
import Foundation

nonisolated struct PTYSessionProcesses: Sendable {
    let root: pid_t
    let processes: [ZshellAgentProcessIdentity]

    init?(root: pid_t?, foreground: pid_t? = nil) {
        let leader = root.flatMap(ZshellAgentProcessIdentity.init(pid:))
        guard let member = leader ?? foreground.flatMap(ZshellAgentProcessIdentity.init(pid:)) else { return nil }
        let session = getsid(member.pid)
        guard session > 1, session != getsid(getpid()), leader != nil || root == nil || root == session else { return nil }
        self.root = session
        processes = [member] + Self.sessionProcesses(root: session)
    }

    init(root: pid_t, processes: [ZshellAgentProcessIdentity]) {
        self.root = root
        self.processes = processes
    }

    func refreshing() -> Self {
        // A backend may reap the leader during the grace period. Only an
        // original member or the unreaped leader can reserve the old session ID.
        guard hasSessionAnchor else { return self }
        let current = Self.sessionProcesses(root: root)
        guard hasSessionAnchor else { return self }
        return Self(root: root, processes: processes + current)
    }

    private var hasSessionAnchor: Bool {
        processes.contains { Self.isCurrentSessionProcess($0, root: root) || isUnreapedLeader($0) }
    }

    func signal(_ signal: Int32) {
        var groups: [pid_t: ZshellAgentProcessIdentity] = [:]
        for process in processes where Self.isCurrentSessionProcess(process, root: root) {
            let group = getpgid(process.pid)
            if group > 1 && group != getpgrp() { groups[group] = process }
        }
        for (group, process) in groups
        where Self.isCurrentSessionProcess(process, root: root)
            && getpgid(process.pid) == group
        {
            _ = Darwin.kill(-group, signal)
        }
        for process in processes where Self.isCurrentSessionProcess(process, root: root) {
            _ = Darwin.kill(process.pid, signal)
        }
    }

    static func isCurrentSessionProcess(_ process: ZshellAgentProcessIdentity, root: pid_t) -> Bool {
        process.pid != getpid() && process.isAlive && getsid(process.pid) == root
    }

    static func sessionProcesses(root: pid_t) -> [ZshellAgentProcessIdentity] {
        let bytes = proc_listallpids(nil, 0)
        guard bytes > 0 else { return ZshellAgentProcessIdentity(pid: root).map { [$0] } ?? [] }
        var pids = [pid_t](repeating: 0, count: Int(bytes) + 32)
        let count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return ZshellAgentProcessIdentity(pid: root).map { [$0] } ?? [] }
        return pids.prefix(Int(count)).filter { $0 > 1 && getsid($0) == root }
            .compactMap { ZshellAgentProcessIdentity(pid: $0) }
    }

    private func isUnreapedLeader(_ process: ZshellAgentProcessIdentity) -> Bool {
        guard process.pid == root, root > 1, root != getpid() else { return false }
        // proc_pidinfo excludes zombies on macOS, but sysctl preserves their
        // start time until waitpid releases the PID. Never accept a new occupant.
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, root]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0,
            size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_stat == Int8(SZOMB)
        else { return false }
        let started = info.kp_proc.p_un.__p_starttime
        return UInt64(exactly: started.tv_sec) == process.startedSeconds
            && UInt64(exactly: started.tv_usec) == process.startedMicroseconds
    }
}

final class PTYMuxAttachment {
    let descriptor: Int32
    private let lock = NSLock()
    private let writer = DispatchQueue(label: "sh.zshell.pty-mux.attachment")
    private var pendingBytes = 0
    private var pendingLiveBytes = 0
    private var closed = false

    init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    func send(_ data: Data, snapshot: Bool = false) {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        guard pendingBytes + data.count <= PTYMuxConstants.maximumSnapshotBytes + PTYMuxConstants.maximumBacklogBytes,
            snapshot || pendingLiveBytes + data.count <= PTYMuxConstants.maximumBacklogBytes
        else {
            lock.unlock()
            disconnect()
            return
        }
        pendingBytes += data.count
        if !snapshot { pendingLiveBytes += data.count }
        lock.unlock()
        writer.async { [self] in
            lock.lock()
            let canWrite = !closed
            lock.unlock()
            if canWrite {
                do { try PTYMuxWire.writeAll(data, to: descriptor) } catch { disconnect() }
            }
            lock.lock()
            pendingBytes -= data.count
            if !snapshot { pendingLiveBytes -= data.count }
            lock.unlock()
        }
    }

    func disconnect() {
        lock.lock()
        guard !closed else { lock.unlock(); return }
        closed = true
        lock.unlock()
        _ = shutdown(descriptor, SHUT_RDWR)
    }

    func closeAfterDraining() {
        writer.async { [self] in disconnect() }
    }

    /// The daemon worker is the single close owner. Finish queued writes first
    /// so no task can write to an unrelated descriptor that reused this number.
    func finish() {
        disconnect()
        writer.sync {}
    }
}

final class PTYMuxSession: @unchecked Sendable {
    let id: String
    let pid: pid_t
    let startedAt = Date()
    let workingDirectory: String
    let command: [String]
    let bindingToken: String
    let launchDirectoryURL: URL?
    private let usesBashIntegration: Bool
    private var lastBashInputPromptSequence: UInt64?

    private let master: Int32
    private let state: PersistentTerminalState
    private let io: DispatchQueue
    private var attachment: PTYMuxAttachment?
    private var observers: [ObjectIdentifier: PTYMuxAttachment] = [:]
    private var columns: UInt16
    private var rows: UInt16
    private var processExited = false
    private var terminationStarted = false
    private var waitStatus: Int32?
    private var masterClosed = false
    private var masterDescriptorClosed = false
    private var activeMasterSources = 0
    private var totalBytes: UInt64 = 0
    private var tail = Data()
    private var input = Data()
    private var readSource: DispatchSourceRead?
    private var writeSource: DispatchSourceWrite?
    private var reapSource: DispatchSourceProcess?

    init(
        id: String, pid: pid_t, master: Int32, workingDirectory: String,
        command: [String], bindingToken: String, launchDirectoryURL: URL?,
        state: PersistentTerminalState, columns: UInt16 = 80, rows: UInt16 = 24
    ) {
        self.id = id
        self.pid = pid
        self.master = master
        self.workingDirectory = workingDirectory
        self.command = command
        self.bindingToken = bindingToken
        self.launchDirectoryURL = launchDirectoryURL
        usesBashIntegration =
            launchDirectoryURL.map {
                FileManager.default.fileExists(atPath: $0.appendingPathComponent("bash-integration/bashrc").path)
            } ?? false
        self.state = state
        self.columns = columns
        self.rows = rows
        io = DispatchQueue(label: "sh.zshell.pty-mux.session.\(id)")
        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: io)
        activeMasterSources += 1
        source.setEventHandler { [weak self] in self?.drainOutput() }
        // Retain self until cancellation finishes so master is closed exactly
        // once after libdispatch unregisters the source; closeMaster cancels
        // every active source so no retain cycle can persist.
        source.setCancelHandler { [self] in finishMasterSource() }
        readSource = source
        source.resume()
        let reap = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: io)
        reap.setEventHandler { [weak self] in self?.reap() }
        reapSource = reap
        reap.resume()
    }

    deinit {
        // Guard against leaking master if initialization or future startup paths
        // ever exit without creating any DispatchSource for the descriptor.
        if !masterDescriptorClosed {
            Darwin.close(master)
        }
    }

    var isRunning: Bool { io.sync { !processExited } }

    func attach(_ client: PTYMuxAttachment, reply: () throws -> Void) throws {
        try io.sync {
            guard !processExited else { throw PTYMuxError.message("PTY session has exited.") }
            guard attachment == nil else {
                throw PTYMuxError.message("PTY session is already attached to another terminal.")
            }
            let snapshot = try state.snapshot()
            try reply()
            attachment = client
            client.send(snapshot, snapshot: true)
        }
    }

    func detach(_ client: PTYMuxAttachment) {
        io.sync {
            observers.removeValue(forKey: ObjectIdentifier(client))
            guard attachment === client else { return }
            attachment = nil
        }
    }

    func write(_ bytes: Data, from client: PTYMuxAttachment) {
        io.sync {
            guard attachment === client || observers[ObjectIdentifier(client)] === client,
                !processExited
            else { return }
            if !bytes.isEmpty, usesBashIntegration, let launchDirectoryURL {
                let prompt = TerminalBashShellIntegration.readPromptSequence(shellPID: pid, directory: launchDirectoryURL) ?? 0
                let foreground = masterClosed ? 0 : tcgetpgrp(master)
                let sequence = foreground != pid && prompt < UInt64.max ? prompt + 1 : prompt
                if sequence != lastBashInputPromptSequence {
                    if TerminalBashShellIntegration.recordPersistentInput(
                        shellPID: pid, directory: launchDirectoryURL, inputSequence: sequence)
                    {
                        lastBashInputPromptSequence = sequence
                    } else {
                        try? FileManager.default.removeItem(at: launchDirectoryURL.appendingPathComponent("command-task-ready.pid"))
                    }
                }
            }
            enqueueInput(bytes)
        }
    }

    /// Browser streams have their own attachment and cannot replace the GUI's
    /// relay. Framing preserves resize boundaries without parsing terminal data.
    func observe(_ client: PTYMuxAttachment, reply: () throws -> Void) throws {
        try io.sync {
            guard !processExited, observers.count < 8 else {
                throw PTYMuxError.message("PTY observer limit reached or session exited.")
            }
            let snapshot = try state.snapshot()
            try reply()
            observers[ObjectIdentifier(client)] = client
            client.send(PTYMuxObserverFrame.encode(kind: .reset, data: dimensionBytes), snapshot: true)
            for offset in stride(from: 0, to: snapshot.count, by: 32 * 1024) {
                client.send(
                    PTYMuxObserverFrame.encode(
                        kind: .output,
                        data: snapshot.subdata(in: offset ..< min(offset + 32 * 1024, snapshot.count))), snapshot: true)
            }
            client.send(PTYMuxObserverFrame.encode(kind: .ready), snapshot: true)
        }
    }

    private var dimensionBytes: Data {
        Data([UInt8(columns >> 8), UInt8(columns & 255), UInt8(rows >> 8), UInt8(rows & 255)])
    }

    func resize(columns: UInt16, rows: UInt16, cellWidth: UInt16, cellHeight: UInt16) {
        io.sync {
            guard !masterClosed else { return }
            var size = winsize(
                ws_row: rows, ws_col: columns,
                ws_xpixel: UInt16(clamping: Int(columns) * Int(cellWidth)),
                ws_ypixel: UInt16(clamping: Int(rows) * Int(cellHeight))
            )
            _ = ioctl(master, TIOCSWINSZ, &size)
            state.resize(columns: columns, rows: rows, cellWidth: cellWidth, cellHeight: cellHeight)
            self.columns = columns
            self.rows = rows
            let frame = PTYMuxObserverFrame.encode(kind: .resize, data: dimensionBytes)
            for observer in observers.values { observer.send(frame) }
        }
    }

    func setTheme(_ theme: ZshellTheme) { io.sync { state.setTheme(theme) } }

    func snapshot(tailBytes: Int) -> ZshellJSONValue {
        io.sync {
            let foreground = masterClosed ? 0 : tcgetpgrp(master)
            return .object([
                "id": .string(id),
                "pid": .number(Double(pid)),
                "foregroundPid": .number(Double(foreground > 0 ? foreground : pid)),
                "running": .bool(!processExited),
                "columns": .number(Double(columns)),
                "rows": .number(Double(rows)),
                "waitStatus": waitStatus.map { .number(Double($0)) } ?? .null,
                "startedAt": .number(startedAt.timeIntervalSince1970),
                "workingDirectory": .string(processWorkingDirectory(pid: pid) ?? workingDirectory),
                "command": .array(command.map(ZshellJSONValue.string)),
                "bindingToken": .string(bindingToken),
                "launchDirectory": launchDirectoryURL.map { .string($0.path) } ?? .null,
                "restoresDefaultCursor": .bool(true),
                "totalOutputBytes": .number(Double(totalBytes)),
                "tailBase64": .string(Data(tail.suffix(tailBytes)).base64EncodedString()),
            ])
        }
    }

    func terminate() {
        io.async { [self] in
            guard !processExited, !terminationStarted else { return }
            terminationStarted = true
            // Job control creates a new process group for agents and servers.
            // Signal every group in this PTY session, including background jobs.
            let processes = PTYSessionProcesses(root: pid)
            processes?.signal(SIGHUP)
            io.asyncAfter(deadline: .now() + .milliseconds(250)) { [self] in
                // Reaping already ended the jobs and released the leader PID.
                // Do not rescan a reused ID or delete a replacement's files.
                guard !processExited else { return }
                processes?.refreshing().signal(SIGKILL)
                cleanupFiles()
            }
        }
    }

    static func isCurrentSessionProcess(_ process: ZshellAgentProcessIdentity, root: pid_t) -> Bool {
        PTYSessionProcesses.isCurrentSessionProcess(process, root: root)
    }

    private func drainOutput() {
        guard !masterClosed else { return }
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        // Yield to attach/input work even when a program writes continuously.
        for _ in 0 ..< 64 {
            let count = Darwin.read(master, &buffer, buffer.count)
            if count > 0 {
                let bytes = Data(buffer.prefix(count))
                totalBytes &+= UInt64(count)
                tail.append(bytes)
                if tail.count > PTYMuxConstants.maximumTailBytes {
                    tail.removeFirst(tail.count - PTYMuxConstants.maximumTailBytes)
                }
                let replies = state.feed(bytes, answerQueries: attachment == nil)
                if !replies.isEmpty { enqueueInput(replies) }
                attachment?.send(bytes)
                let frame = observers.isEmpty ? Data() : PTYMuxObserverFrame.encode(kind: .output, data: bytes)
                for observer in observers.values { observer.send(frame) }
            } else if count < 0 && errno == EINTR {
                continue
            } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                return
            } else {
                closeMaster()
                attachment?.closeAfterDraining()
                for observer in observers.values { observer.closeAfterDraining() }
                return
            }
        }
    }

    private func enqueueInput(_ bytes: Data) {
        guard !masterClosed, input.count + bytes.count <= PTYMuxConstants.maximumInputBytes else {
            attachment?.disconnect()
            for observer in observers.values { observer.disconnect() }
            return
        }
        input.append(bytes)
        flushInput()
    }

    private func flushInput() {
        while !input.isEmpty && !masterClosed {
            let count = input.withUnsafeBytes { Darwin.write(master, $0.baseAddress, $0.count) }
            if count > 0 {
                input.removeFirst(count)
            } else if count < 0 && errno == EINTR {
                continue
            } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
                if writeSource == nil {
                    let source = DispatchSource.makeWriteSource(fileDescriptor: master, queue: io)
                    activeMasterSources += 1
                    source.setEventHandler { [weak self] in self?.flushInput() }
                    source.setCancelHandler { [self] in finishMasterSource() }
                    writeSource = source
                    source.resume()
                }
                return
            } else {
                input.removeAll(); break
            }
        }
        writeSource?.cancel()
        writeSource = nil
    }

    private func reap() {
        // The unreaped leader still reserves this session ID, so its remaining
        // jobs can be ended before any unrelated process reuses the number.
        PTYSessionProcesses(root: pid, processes: PTYSessionProcesses.sessionProcesses(root: pid)).signal(SIGKILL)
        var status: Int32 = 0
        var result: pid_t
        repeat { result = waitpid(pid, &status, 0) } while result < 0 && errno == EINTR
        processExited = true
        waitStatus = result == pid ? status : nil
        reapSource?.cancel()
        reapSource = nil
        drainOutput()
        closeMaster()
        attachment?.closeAfterDraining()
        for observer in observers.values { observer.closeAfterDraining() }
        cleanupFiles()
    }

    private func closeMaster() {
        guard !masterClosed else { return }
        masterClosed = true
        readSource?.cancel()
        readSource = nil
        writeSource?.cancel()
        writeSource = nil
        closeMasterIfReady()
    }

    private func finishMasterSource() {
        activeMasterSources -= 1
        closeMasterIfReady()
    }

    private func closeMasterIfReady() {
        // DispatchSource cancellation is asynchronous. Deferring close(master)
        // until every cancel handler finishes prevents a concurrent openpty or
        // accept from reusing the descriptor while a source still monitors it.
        guard masterClosed, !masterDescriptorClosed, activeMasterSources == 0 else { return }
        masterDescriptorClosed = true
        Darwin.close(master)
    }

    private func cleanupFiles() {
        if let launchDirectoryURL { try? FileManager.default.removeItem(at: launchDirectoryURL) }
        if let id = UUID(uuidString: id) { PersistentCLIConnection.remove(for: id) }
    }
}
