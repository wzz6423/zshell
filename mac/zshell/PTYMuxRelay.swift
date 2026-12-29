import Darwin
import Foundation

enum PTYMuxRelay {
    static func run() -> Never {
        do {
            guard let text = CommandLine.arguments.dropFirst(2).first,
                let id = UUID(uuidString: text)
            else {
                throw PTYMuxError.message("A terminal id is required for the PTY relay.")
            }
            try pump(id: id)
            exit(0)
        } catch {
            fputs("zshell pty relay: \(error)\n", stderr)
            exit(1)
        }
    }

    private static func dimensions(id: UUID) -> [String: ZshellJSONValue] {
        var size = winsize()
        _ = ioctl(STDIN_FILENO, TIOCGWINSZ, &size)
        let columns = min(max(Int(size.ws_col), 1), 512)
        let rows = min(max(Int(size.ws_row), 1), min(256, 65_536 / columns))
        return [
            "id": .string(id.uuidString),
            "columns": .number(Double(columns)), "rows": .number(Double(rows)),
            "cellWidth": .number(Double(size.ws_xpixel) / Double(columns)),
            "cellHeight": .number(Double(size.ws_ypixel) / Double(rows)),
        ]
    }

    private static func pump(id: UUID) throws {
        let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard socket >= 0 else { throw PTYMuxWire.errnoError("socket") }
        defer { Darwin.close(socket) }
        try PTYMuxWire.configureSocket(socket)
        var address = try PTYMuxWire.address(for: PTYMuxPaths.socketPath)
        let connected = withUnsafePointer(to: &address.0) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(socket, $0, address.1)
            }
        }
        guard connected == 0 else { throw PTYMuxWire.errnoError("connect") }
        // Watch before reading the initial size. A resize during attach or
        // between I/O and poll stays pending without a periodic wakeup.
        let eventQueue = kqueue()
        guard eventQueue >= 0 else { throw PTYMuxWire.errnoError("kqueue") }
        defer { Darwin.close(eventQueue) }
        signal(SIGWINCH, SIG_IGN)
        var resize = kevent64_s()
        resize.ident = UInt64(SIGWINCH)
        resize.filter = Int16(EVFILT_SIGNAL)
        resize.flags = UInt16(EV_ADD | EV_CLEAR)
        guard kevent64(eventQueue, &resize, 1, nil, 0, 0, nil) == 0 else {
            throw PTYMuxWire.errnoError("register SIGWINCH")
        }
        // Best-effort stdout hangup watch: descriptors like /dev/null reject
        // EVFILT_WRITE (EINVAL), in which case poll() monitors STDOUT_FILENO directly.
        var stdoutWatch = kevent64_s()
        stdoutWatch.ident = UInt64(STDOUT_FILENO)
        stdoutWatch.filter = Int16(EVFILT_WRITE)
        stdoutWatch.flags = UInt16(EV_ADD | EV_CLEAR)
        let watchesStdoutHangup = kevent64(eventQueue, &stdoutWatch, 1, nil, 0, 0, nil) == 0
        let request = PTYMuxRequest(
            version: PTYMuxConstants.protocolVersion, id: UUID().uuidString,
            method: "attach", params: dimensions(id: id)
        )
        try PTYMuxWire.writeFrame(request, to: socket)
        let response = try PTYMuxWire.readFrame(PTYMuxResponse.self, from: socket)
        guard response.ok, response.id == request.id, response.version == request.version else {
            throw PTYMuxError.message(response.error?.message ?? "Could not attach the PTY relay.")
        }
        let info = response.result?.objectValue
        var cursorRestore = PTYMuxCursorRestore(
            shellPID: info?["pid"]?.intValue.flatMap { pid_t(exactly: $0) },
            foregroundPID: info?["foregroundPid"]?.intValue.flatMap { pid_t(exactly: $0) },
            launchDirectoryURL: info?["launchDirectory"]?.stringValue.map { URL(fileURLWithPath: $0) },
            restoresDefaultCursor: info?["restoresDefaultCursor"]?.boolValue == true
        )
        var original = termios()
        guard tcgetattr(STDIN_FILENO, &original) == 0 else { throw PTYMuxWire.errnoError("tcgetattr") }
        var raw = original
        cfmakeraw(&raw)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &raw) == 0 else { throw PTYMuxWire.errnoError("tcsetattr") }
        defer { _ = tcsetattr(STDIN_FILENO, TCSANOW, &original) }
        signal(SIGPIPE, SIG_IGN)
        for descriptor in [socket, STDIN_FILENO, STDOUT_FILENO] {
            let flags = fcntl(descriptor, F_GETFL, 0)
            guard flags >= 0, fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0 else {
                throw PTYMuxWire.errnoError("fcntl")
            }
        }
        var output = Data()
        var input = Data()
        var ended = false
        let maximum = PTYMuxConstants.maximumBacklogBytes
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while !ended || !output.isEmpty {
            let socketEvents = Int16(
                (!ended && output.count < maximum ? POLLIN : 0)
                    | (!input.isEmpty ? POLLOUT : 0))
            let stdinEvents = Int16(!ended && input.count < maximum ? POLLIN : 0)
            let stdoutEvents = Int16(!output.isEmpty ? POLLOUT : 0)
            // POSIX poll(2) still reports POLLHUP/POLLERR/POLLNVAL when events is 0,
            // which busy-spins if socket or stdin closes while paused. Conversely,
            // macOS poll(2) omits POLLHUP when events is 0, so kqueue EVFILT_WRITE |
            // EV_CLEAR monitors idle stdout hangup with zero idle wakeups, letting us
            // pass fd = -1 for idle descriptors whenever that watch is active.
            var descriptors = [
                pollfd(fd: socketEvents == 0 ? -1 : socket, events: socketEvents, revents: 0),
                pollfd(fd: stdinEvents == 0 ? -1 : STDIN_FILENO, events: stdinEvents, revents: 0),
                pollfd(
                    fd: stdoutEvents == 0 && watchesStdoutHangup ? -1 : STDOUT_FILENO,
                    events: stdoutEvents, revents: 0),
                pollfd(fd: eventQueue, events: Int16(POLLIN), revents: 0),
            ]
            let ready = Darwin.poll(&descriptors, nfds_t(descriptors.count), -1)
            if ready < 0 { if errno == EINTR { continue }; throw PTYMuxWire.errnoError("poll") }
            if descriptors[3].revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 {
                throw PTYMuxError.message("PTY event queue closed.")
            }
            if descriptors[3].revents & Int16(POLLIN) != 0 {
                var events = [kevent64_s](repeating: kevent64_s(), count: 4)
                let count = kevent64(
                    eventQueue, nil, 0, &events, Int32(events.count),
                    UInt32(KEVENT_FLAG_IMMEDIATE), nil)
                if count < 0, errno != EINTR { throw PTYMuxWire.errnoError("read events") }
                for index in 0 ..< Int(max(count, 0)) {
                    let event = events[index]
                    if event.filter == Int16(EVFILT_SIGNAL), event.ident == UInt64(SIGWINCH), !ended {
                        _ = try? PTYMuxCommandLine.exchange(method: "resize", params: dimensions(id: id))
                    } else if event.filter == Int16(EVFILT_WRITE),
                        event.ident == UInt64(STDOUT_FILENO),
                        event.flags & UInt16(EV_EOF | EV_ERROR) != 0
                    {
                        return
                    }
                }
            }
            if descriptors[0].revents & Int16(POLLIN | POLLHUP) != 0 && !ended && output.count < maximum {
                let count = Darwin.read(socket, &buffer, buffer.count)
                if count > 0 {
                    output.append(cursorRestore.process(Data(buffer.prefix(count))))
                } else if count == 0 {
                    ended = true; output.append(cursorRestore.finish())
                } else if errno != EINTR && errno != EAGAIN {
                    throw PTYMuxWire.errnoError("read")
                }
            }
            if descriptors[1].revents & Int16(POLLIN | POLLHUP) != 0 && !ended {
                let count = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
                if count > 0 {
                    input.append(contentsOf: buffer.prefix(count))
                } else if count == 0 {
                    return
                } else if errno != EINTR && errno != EAGAIN {
                    return
                }
            }
            if descriptors[0].revents & Int16(POLLOUT) != 0 { try flush(&input, to: socket) }
            if descriptors[2].revents & Int16(POLLOUT) != 0 { try flush(&output, to: STDOUT_FILENO) }
            if descriptors[0].revents & Int16(POLLERR | POLLNVAL) != 0 {
                ended = true
                output.append(cursorRestore.finish())
            }
            if descriptors[1].revents & Int16(POLLERR | POLLNVAL) != 0
                || descriptors[2].revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0
            {
                return
            }
        }
    }

    private static func flush(_ data: inout Data, to descriptor: Int32) throws {
        guard !data.isEmpty else { return }
        let count = data.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        if count > 0 {
            data.removeFirst(count)
        } else if count < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK {
            throw PTYMuxWire.errnoError("write")
        }
    }
}
