import AppKit
import Combine
import Darwin
import Foundation
@testable import zshell

private nonisolated struct ChildServer {
    let process: Process
    let port: Int
    var pid: pid_t { process.processIdentifier }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }
}

private func spawnChildTCPServer(wrappedInShell: Bool = false) throws -> ChildServer {
    let script = """
        import signal, socket, sys, time
        sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        sock.bind(("127.0.0.1", 0))
        sock.listen(1)
        print(sock.getsockname()[1], flush=True)
        def handle(_sig, _frame):
            sock.close()
            sys.exit(0)
        signal.signal(signal.SIGTERM, handle)
        while True:
            time.sleep(0.5)
        """
    let process = Process()
    if wrappedInShell {
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            "trap 'kill \"$child\" 2>/dev/null; wait \"$child\" 2>/dev/null; exit 0' TERM INT; /usr/bin/python3 -u -c \"$1\" & child=$!; wait \"$child\"",
            "sh",
            script,
        ]
    } else {
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", script]
    }
    let stdout = Pipe()
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = stdout
    process.standardError = FileHandle.nullDevice
    try process.run()

    var buffer = Data()
    while true {
        let byte = stdout.fileHandleForReading.readData(ofLength: 1)
        if byte.isEmpty { break }
        if byte == Data([0x0a]) { break }
        buffer.append(byte)
    }
    guard let text = String(data: buffer, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
        let port = Int(text), (1 ... 65535).contains(port)
    else {
        if process.isRunning { process.terminate(); process.waitUntilExit() }
        throw NSError(
            domain: "DevServerQuickPreviewTests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Child server did not report port"])
    }
    return ChildServer(process: process, port: port)
}

private func openOwnTCPListener() -> (fd: Int32, port: Int)? {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let bindResult = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard bindResult == 0, listen(fd, 1) == 0 else {
        close(fd)
        return nil
    }
    var bound = sockaddr_in()
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let nameResult = withUnsafeMutablePointer(to: &bound) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            getsockname(fd, $0, &length)
        }
    }
    guard nameResult == 0 else {
        close(fd)
        return nil
    }
    return (fd, Int(UInt16(bigEndian: bound.sin_port)))
}

private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: @MainActor () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if predicate() { return true }
        RunLoop.current.run(until: Date().addingTimeInterval(0.02))
    }
    return predicate()
}

private func drainMainRunLoop(_ seconds: TimeInterval = 0.08) {
    RunLoop.current.run(until: Date().addingTimeInterval(seconds))
}

private nonisolated final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T
    init(_ value: T) { storage = value }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return storage }
    func set(_ value: T) { lock.lock(); defer { lock.unlock() }; storage = value }
    func update<R>(_ body: (inout T) -> R) -> R { lock.lock(); defer { lock.unlock() }; return body(&storage) }
}

@MainActor
private func mountSessions(of project: Project, in window: NSWindow) {
    let container = window.contentView ?? NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
    window.contentView = container
    for session in project.sessions {
        if session.surface.superview !== container {
            session.surface.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
            container.addSubview(session.surface)
        }
    }
    container.layoutSubtreeIfNeeded()
}

@main
struct DevServerQuickPreviewTests {
    @MainActor
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        AppLocalization.apply(.english)
        AppSettings.shared.language = .english
        drainMainRunLoop(0.05)

        var passed = 0
        var failed = 0
        func check(_ condition: Bool, _ message: String) {
            if condition {
                passed += 1
            } else {
                fputs("FAIL: \(message)\n", stderr)
                failed += 1
            }
        }

        // Preserve pasteboard contents across Copy URL verification.
        let pasteboard = NSPasteboard.general
        let savedPasteboard = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let savedPasteboard { pasteboard.setString(savedPasteboard, forType: .string) }
            AppLocalization.apply(.english)
            AppSettings.shared.setCommandEnabled(true, for: .devServerPreview)
            AppSettings.shared.setCommandEnabled(true, for: .newBrowserPane)
            AppSettings.shared.setCommandEnabled(true, for: .newBrowserTab)
            AppSettings.shared.setCommandEnabled(true, for: .openInDefaultBrowser)
            AppSettings.shared.setCommandEnabled(true, for: .copyURL)
        }

        check(AppCommand.devServerPreview.rawValue == "dev-server-preview", "AppCommand rawValue")
        check(AppCommand.devServerPreview.category == .browser, "AppCommand category is browser")
        check(AppCommand.devServerPreview.defaultShortcut == nil, "AppCommand defaultShortcut is nil")

        // 1. Shared SessionInfoModel.listeningPorts(forShellPids:) with real ephemeral listeners.
        let ownListener = openOwnTCPListener()
        check(ownListener != nil, "open own TCP listener")
        defer { if let ownListener { close(ownListener.fd) } }

        let serverA = try spawnChildTCPServer(wrappedInShell: true)
        let serverB = try spawnChildTCPServer(wrappedInShell: true)
        let serverAPid = serverA.pid
        defer {
            serverA.stop()
            serverB.stop()
        }

        let detectedBoth = SessionInfoModel.listeningPorts(forShellPids: [serverA.pid, serverB.pid, serverA.pid, 0, -5])
        let detectedPorts = detectedBoth.map(\.port)
        check(detectedPorts.contains(serverA.port), "detects child server A port \(serverA.port)")
        check(detectedPorts.contains(serverB.port), "detects child server B port \(serverB.port)")
        check(detectedBoth.count == Set(detectedBoth.map(\.id)).count, "deduplicates by (port, pid)")
        let sortedBoth = detectedBoth.sorted { ($0.port, $0.pid) < ($1.port, $1.pid) }
        check(detectedBoth == sortedBoth, "sorts ascending by (port, pid)")

        let detectedOnlyA = SessionInfoModel.listeningPorts(forShellPids: [serverA.pid])
        check(detectedOnlyA.map(\.port) == [serverA.port], "scopes strictly to requested shell PID subtree")

        let detectedParent = SessionInfoModel.listeningPorts(forShellPids: [getpid()])
        if let ownListener {
            check(!detectedParent.map(\.port).contains(ownListener.port), "excludes shell PID's own listening socket")
        }
        check(SessionInfoModel.listeningPorts(forShellPids: []).isEmpty, "empty shell PIDs returns []")
        check(SessionInfoModel.listeningPorts(forShellPids: [999_999]).isEmpty, "non-existent PID returns []")

        // 2. URL validation helper.
        check(TerminalManager.isValidLocalDevServerURL(URL(string: "http://localhost:3000/")!), "accepts localhost http")
        check(TerminalManager.isValidLocalDevServerURL(URL(string: "http://127.0.0.1:5173/")!), "accepts 127.0.0.1 http")
        check(TerminalManager.isValidLocalDevServerURL(URL(string: "https://localhost:8443/")!), "accepts localhost https")
        check(!TerminalManager.isValidLocalDevServerURL(URL(string: "http://example.com:3000/")!), "rejects non-loopback host")
        check(!TerminalManager.isValidLocalDevServerURL(URL(string: "file:///etc/hosts")!), "rejects file scheme")
        check(!TerminalManager.isValidLocalDevServerURL(URL(string: "javascript:alert(1)")!), "rejects javascript scheme")
        check(!TerminalManager.isValidLocalDevServerURL(URL(string: "http://user:pass@localhost:3000/")!), "rejects credentials")

        // 3. DevServerMonitor default window eligibility (hidden/non-key window must not poll).
        let hiddenWindow = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 800, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        hiddenWindow.isReleasedWhenClosed = false
        defer { hiddenWindow.close() }

        let hiddenMonitor = DevServerMonitor(pollInterval: 0.2)
        let hiddenManager = TerminalManager(devServerMonitor: hiddenMonitor)
        defer { hiddenManager.projects.forEach { $0.terminateAll() } }
        hiddenManager.attach(to: hiddenWindow)
        drainMainRunLoop(0.05)
        check(!hiddenMonitor.isPolling, "default eligibility refuses to poll for hidden/non-key window")
        check(hiddenMonitor.ports.isEmpty, "hidden window has empty ports")

        // 4. DevServerMonitor active polling using real child listener without Info panel open.
        let realMonitor = DevServerMonitor(
            pollInterval: 0.25,
            portScanner: { _ in SessionInfoModel.listeningPorts(forShellPids: [serverAPid]) },
            windowEligibility: { window in window != nil }
        )
        let manager = TerminalManager(devServerMonitor: realMonitor)
        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 800, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer {
            realMonitor.stop()
            manager.projects.forEach { $0.terminateAll() }
            window.close()
        }
        manager.attach(to: window)
        guard let projectA = manager.selectedProject else {
            check(false, "manager created initial local project")
            exit(1)
        }
        check(realMonitor.isPolling, "DevServerMonitor starts polling before shell PID initializes")
        mountSessions(of: projectA, in: window)
        let gotShellPid = waitUntil(timeout: 5.0) {
            !DevServerMonitor.liveLocalShellPids(in: projectA).isEmpty
        }
        check(gotShellPid, "initial local project spawned live shell PID")
        let detectedLive = waitUntil(timeout: 5.0) {
            realMonitor.ports.map(\.port) == [serverA.port]
        }
        check(detectedLive, "DevServerMonitor detects real server port without Info panel open")
        check(realMonitor.isPolling, "DevServerMonitor polls when eligible")

        // Disabling dev-server-preview stops polling and clears ports immediately.
        AppSettings.shared.setCommandEnabled(false, for: .devServerPreview)
        drainMainRunLoop(0.06)
        check(!realMonitor.isPolling, "disabling dev-server-preview stops polling")
        check(realMonitor.ports.isEmpty, "disabling dev-server-preview clears ports")

        AppSettings.shared.setCommandEnabled(true, for: .devServerPreview)
        drainMainRunLoop(0.06)
        let restored = waitUntil(timeout: 5.0) { realMonitor.ports.map(\.port) == [serverA.port] }
        check(restored, "re-enabling dev-server-preview restores ports")

        // Switching to a remote project stops polling and clears ports immediately.
        let endpoint = try SSHEndpoint(host: "dev.example.com")
        let remoteProject = Project(
            fallbackName: "Remote",
            manager: manager,
            location: .ssh(endpoint: endpoint, remoteDirectory: "/srv/app"),
            createInitialSession: false
        )
        manager.projects.append(remoteProject)
        manager.selectedProjectID = remoteProject.id
        check(!realMonitor.isPolling, "remote project stops polling")
        check(realMonitor.ports.isEmpty, "remote project clears ports")
        check(PaletteCommand.devServerCommands(for: manager).isEmpty, "palette hides dev server commands on remote project")

        // 4b. Initial polling before asynchronous shell.pid creation, and stopping when no live local session remains.
        let emptyScanCalls = LockedBox(0)
        let nonEmptyScanCalls = LockedBox(0)
        let initMonitor = DevServerMonitor(
            pollInterval: 0.1,
            portScanner: { pids in
                if pids.isEmpty {
                    emptyScanCalls.update { $0 += 1 }
                    return []
                }
                nonEmptyScanCalls.update { $0 += 1 }
                return [SessionInfoModel.PortItem(port: 4321, pid: pids[0], processName: "init-dev")]
            },
            windowEligibility: { window in window != nil }
        )
        let initManager = TerminalManager(devServerMonitor: initMonitor)
        let initWindow = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 800, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        initWindow.isReleasedWhenClosed = false
        defer {
            initMonitor.stop()
            initManager.projects.forEach { $0.terminateAll() }
            initWindow.close()
        }
        guard let initProject = initManager.selectedProject else {
            check(false, "initManager created initial local project")
            exit(1)
        }
        check(
            DevServerMonitor.hasLiveLocalSession(in: initProject)
                && DevServerMonitor.liveLocalShellPids(in: initProject).isEmpty,
            "newly created unmounted local project has a live session without shell PID"
        )
        initManager.attach(to: initWindow)
        check(initMonitor.isPolling, "monitor polls immediately for still-starting local shell")
        drainMainRunLoop(0.25)
        check(emptyScanCalls.get() == 0, "monitor skips portScanner([]) while shell PID is initializing")
        check(initMonitor.ports.isEmpty, "ports stay empty while shell PID is initializing")

        mountSessions(of: initProject, in: initWindow)
        let initDetected = waitUntil(timeout: 5.0) {
            initMonitor.ports.map(\.port) == [4321]
        }
        check(initDetected, "monitor detects ports automatically after shell PID appears without manual reconcile")
        check(nonEmptyScanCalls.get() > 0 && emptyScanCalls.get() == 0, "portScanner received only non-empty shell PID lists")

        // Switching to an empty local project stops polling and clears ports immediately.
        let emptyProject = Project(
            fallbackName: "Empty",
            manager: initManager,
            location: .local,
            createInitialSession: false
        )
        initManager.projects.append(emptyProject)
        initManager.selectedProjectID = emptyProject.id
        check(!DevServerMonitor.hasLiveLocalSession(in: emptyProject), "empty local project has no live local session")
        check(!initMonitor.isPolling, "monitor stops polling for empty local project")
        check(initMonitor.ports.isEmpty, "monitor clears ports for empty local project")

        // Terminating all sessions in a polled local project stops polling and clears ports.
        initManager.selectedProjectID = initProject.id
        let initRestored = waitUntil(timeout: 5.0) {
            initMonitor.ports.map(\.port) == [4321]
        }
        check(initRestored, "monitor resumes port detection on live local project")
        initProject.terminateAll()
        let stoppedAfterExit = waitUntil(timeout: 5.0) {
            !initMonitor.isPolling && initMonitor.ports.isEmpty
        }
        check(!DevServerMonitor.hasLiveLocalSession(in: initProject), "terminated project has no live local session")
        check(stoppedAfterExit, "monitor stops polling and clears ports after all local sessions exit")

        // 5. Stale async completion guard across project switch.
        let scanStarted = DispatchSemaphore(value: 0)
        let releaseScan = DispatchSemaphore(value: 0)
        let scanCount = LockedBox(0)
        let staleEligible = LockedBox(false)
        let staleMonitor = DevServerMonitor(
            pollInterval: 10.0,
            portScanner: { _ in
                let current = scanCount.update { value -> Int in
                    value += 1
                    return value
                }
                if current == 1 {
                    scanStarted.signal()
                    releaseScan.wait()
                    return [SessionInfoModel.PortItem(port: 4123, pid: 111, processName: "stale-node")]
                }
                return []
            },
            windowEligibility: { _ in staleEligible.get() }
        )
        let staleManager = TerminalManager(devServerMonitor: staleMonitor)
        defer {
            staleMonitor.stop()
            staleManager.projects.forEach { $0.terminateAll() }
        }
        guard let staleA = staleManager.selectedProject else {
            check(false, "staleManager initial project exists")
            exit(1)
        }
        let staleB = staleManager.newProject()
        mountSessions(of: staleA, in: window)
        mountSessions(of: staleB, in: window)
        staleManager.selectedProjectID = staleA.id
        _ = waitUntil(timeout: 5.0) { !DevServerMonitor.liveLocalShellPids(in: staleA).isEmpty }
        _ = waitUntil(timeout: 5.0) { !DevServerMonitor.liveLocalShellPids(in: staleB).isEmpty }
        staleEligible.set(true)
        staleMonitor.attach(to: window)
        check(scanStarted.wait(timeout: .now() + 5.0) == .success, "stale scan started on project A")
        staleManager.selectedProjectID = staleB.id
        check(staleMonitor.ports.isEmpty, "switching to project B clears ports immediately")
        releaseScan.signal()
        drainMainRunLoop(0.15)
        check(staleMonitor.ports.isEmpty, "stale completion from project A is dropped after switch to project B")
        staleMonitor.stop()

        // 6. MainHeaderNSView pill rendering, narrow-width collapse, menu structure, and command gates.
        let onePort = [SessionInfoModel.PortItem(port: 3000, pid: 4001, processName: "node")]
        let twoPorts = [
            SessionInfoModel.PortItem(port: 3000, pid: 4001, processName: "node"),
            SessionInfoModel.PortItem(port: 5173, pid: 4002, processName: "vite"),
        ]
        let stubPorts = LockedBox(onePort)
        let uiMonitor = DevServerMonitor(
            pollInterval: 10.0,
            portScanner: { _ in stubPorts.get() },
            windowEligibility: { window in window != nil }
        )
        let uiManager = TerminalManager(devServerMonitor: uiMonitor)
        let uiWindow = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 900, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        uiWindow.isReleasedWhenClosed = false
        defer {
            uiMonitor.stop()
            uiManager.projects.forEach { $0.terminateAll() }
            uiWindow.close()
        }
        guard let uiProject = uiManager.selectedProject else {
            check(false, "uiManager initial project exists")
            exit(1)
        }
        mountSessions(of: uiProject, in: uiWindow)
        check(waitUntil(timeout: 5.0) { !DevServerMonitor.liveLocalShellPids(in: uiProject).isEmpty }, "uiProject spawned live shell PID")
        uiManager.attach(to: uiWindow)
        check(waitUntil(timeout: 5.0) { uiMonitor.ports == onePort }, "uiMonitor populated single port")

        let dragCoordinator = TabSplitDragCoordinator()
        let header = MainHeaderNSView(manager: uiManager, tabDrag: dragCoordinator, presentsWindowOverlay: false)
        header.frame = NSRect(x: 0, y: 0, width: 900, height: MainHeaderNSView.height)
        header.refresh()
        header.layoutSubtreeIfNeeded()

        check(!header.devServerButton.isHidden, "devServerButton visible at normal width with 1 port")
        check(header.devServerButton.title == ":3000", "single-port pill title is ':3000', got '\(header.devServerButton.title)'")
        check(
            header.devServerButton.toolTip?.contains("3000") == true && header.devServerButton.toolTip?.contains("node") == true,
            "tooltip lists port and process")
        check(header.devServerButton.accessibilityLabel()?.contains("3000") == true, "VoiceOver label lists port")

        // Verify button doesn't overlap sibling chrome buttons.
        let visibleButtons = header.subviews.compactMap { view -> NSView? in
            guard view is NSButton, !view.isHidden else { return nil }
            return view
        }
        for i in 0 ..< visibleButtons.count {
            for j in (i + 1) ..< visibleButtons.count {
                check(!visibleButtons[i].frame.intersects(visibleButtons[j].frame), "header buttons \(i) and \(j) do not overlap")
            }
        }

        // Single-port menu structure & no trailing ellipsis.
        let singleMenu = header.buildDevServerMenu()
        check(singleMenu.items.count == 6, "single-port menu has header, separator, and 4 actions (got \(singleMenu.items.count))")
        if singleMenu.items.count == 6 {
            check(
                !singleMenu.items[0].isEnabled && singleMenu.items[0].title == "localhost:3000 · node",
                "single-port header item matches format")
            check(singleMenu.items[1].isSeparatorItem, "single-port menu separator")
            let actionTitles = singleMenu.items[2 ... 5].map(\.title)
            check(
                actionTitles == [
                    "Preview in Browser Pane",
                    "Preview in Browser Tab",
                    "Open in Default Browser",
                    "Copy URL",
                ],
                "single-port actions match expected labels: \(actionTitles)"
            )
            check(actionTitles.allSatisfy { !$0.hasSuffix("…") && !$0.hasSuffix("...") }, "no trailing ellipsis on action titles")
            check(singleMenu.items[2 ... 5].allSatisfy(\.isEnabled), "all single-port actions enabled by default")

            // Copy URL actually writes http://localhost:3000 to pasteboard.
            let copyItem = singleMenu.items[5]
            _ = copyItem.target?.perform(copyItem.action, with: copyItem)
            check(pasteboard.string(forType: .string) == "http://localhost:3000", "Copy URL copies http://localhost:3000")
        }

        // Command disable gates on menu items.
        AppSettings.shared.setCommandEnabled(false, for: .newBrowserPane)
        let paneDisabledMenu = header.buildDevServerMenu()
        check(
            paneDisabledMenu.items.count == 6 && !paneDisabledMenu.items[2].isEnabled && paneDisabledMenu.items[3].isEnabled,
            "disabling newBrowserPane disables only Pane item")
        AppSettings.shared.setCommandEnabled(true, for: .newBrowserPane)

        AppSettings.shared.setCommandEnabled(false, for: .newBrowserTab)
        let tabDisabledMenu = header.buildDevServerMenu()
        check(
            tabDisabledMenu.items.count == 6 && tabDisabledMenu.items[2].isEnabled && !tabDisabledMenu.items[3].isEnabled,
            "disabling newBrowserTab disables only Tab item")
        AppSettings.shared.setCommandEnabled(true, for: .newBrowserTab)

        AppSettings.shared.setCommandEnabled(false, for: .openInDefaultBrowser)
        let defaultDisabledMenu = header.buildDevServerMenu()
        check(
            defaultDisabledMenu.items.count == 6 && !defaultDisabledMenu.items[4].isEnabled,
            "disabling openInDefaultBrowser disables Default Browser item")
        AppSettings.shared.setCommandEnabled(true, for: .openInDefaultBrowser)

        AppSettings.shared.setCommandEnabled(false, for: .copyURL)
        let copyDisabledMenu = header.buildDevServerMenu()
        check(copyDisabledMenu.items.count == 6 && !copyDisabledMenu.items[5].isEnabled, "disabling copyURL disables Copy URL item")
        AppSettings.shared.setCommandEnabled(true, for: .copyURL)

        // Two-port pill and submenu structure.
        stubPorts.set(twoPorts)
        uiMonitor.refresh()
        check(waitUntil(timeout: 5.0) { uiMonitor.ports == twoPorts }, "uiMonitor updated to two ports")
        header.refresh()
        header.layoutSubtreeIfNeeded()
        check(header.devServerButton.title == "2 ports", "multi-port pill title is '2 ports', got '\(header.devServerButton.title)'")
        check(
            header.devServerButton.toolTip?.contains("3000") == true
                && header.devServerButton.toolTip?.contains("5173") == true
                && header.devServerButton.toolTip?.contains("vite") == true,
            "multi-port tooltip lists all ports and process names"
        )
        let multiMenu = header.buildDevServerMenu()
        check(multiMenu.items.count == 2, "multi-port menu has 2 top-level server entries")
        if multiMenu.items.count == 2 {
            check(multiMenu.items[0].title == "localhost:3000 · node", "first server title")
            check(multiMenu.items[1].title == "localhost:5173 · vite", "second server title")
            check(multiMenu.items[0].submenu?.items.count == 4, "first server submenu has 4 actions")
            check(multiMenu.items[1].submenu?.items.count == 4, "second server submenu has 4 actions")
        }

        // Narrow-width graceful collapse and widening restore.
        header.frame = NSRect(x: 0, y: 0, width: 240, height: MainHeaderNSView.height)
        header.layoutSubtreeIfNeeded()
        check(header.devServerButton.isHidden && header.devServerButton.frame == .zero, "collapses cleanly at narrow width 240")
        header.frame = NSRect(x: 0, y: 0, width: 900, height: MainHeaderNSView.height)
        header.layoutSubtreeIfNeeded()
        check(!header.devServerButton.isHidden && header.devServerButton.frame.width > 0, "reappears cleanly after widening to 900")

        // 7. Command palette commands & openDevServerPreview gates.
        let paletteItems = PaletteCommand.devServerCommands(for: uiManager)
        check(paletteItems.count == 4, "palette exposes pane + tab actions for 2 detected ports (got \(paletteItems.count))")
        check(paletteItems.allSatisfy { $0.appCommand == .devServerPreview }, "palette items map to .devServerPreview")
        check(paletteItems.contains { $0.title.contains("localhost:3000") && $0.title.contains("Pane") }, "palette includes 3000 pane")
        check(paletteItems.contains { $0.title.contains("localhost:5173") && $0.title.contains("Tab") }, "palette includes 5173 tab")

        AppSettings.shared.setCommandEnabled(false, for: .devServerPreview)
        header.refresh()
        check(header.devServerButton.isHidden, "header hides pill when dev-server-preview is disabled")
        check(PaletteCommand.devServerCommands(for: uiManager).isEmpty, "palette hides commands when dev-server-preview is disabled")
        check(
            uiManager.openDevServerPreview(url: URL(string: "http://localhost:3000/")!, asTab: true) == nil,
            "openDevServerPreview blocked when disabled")
        AppSettings.shared.setCommandEnabled(true, for: .devServerPreview)
        drainMainRunLoop(0.06)
        _ = waitUntil(timeout: 5.0) { uiMonitor.ports == twoPorts }

        check(
            uiManager.openDevServerPreview(url: URL(string: "http://example.com:3000/")!, asTab: true) == nil,
            "rejects non-loopback preview URL")

        AppSettings.shared.setCommandEnabled(false, for: .newBrowserPane)
        check(
            uiManager.openDevServerPreview(url: URL(string: "http://localhost:3000/")!, asTab: false) == nil,
            "pane preview respects .newBrowserPane gate")
        AppSettings.shared.setCommandEnabled(true, for: .newBrowserPane)

        AppSettings.shared.setCommandEnabled(false, for: .newBrowserTab)
        check(
            uiManager.openDevServerPreview(url: URL(string: "http://localhost:3000/")!, asTab: true) == nil,
            "tab preview respects .newBrowserTab gate")
        AppSettings.shared.setCommandEnabled(true, for: .newBrowserTab)

        let openedPane = uiManager.openDevServerPreview(url: URL(string: "http://localhost:3000/")!, asTab: false)
        check(openedPane != nil, "openDevServerPreview(asTab: false) opens browser pane")
        let openedTab = uiManager.openDevServerPreview(url: URL(string: "http://localhost:5173/")!, asTab: true)
        check(openedTab != nil, "openDevServerPreview(asTab: true) opens browser tab")

        // 8. AppMenuController View -> Browser registration.
        AppMenuController.shared.install()
        if let mainMenu = NSApp.mainMenu,
            let browserMenu = AppMenuController.submenu(.browser, in: mainMenu)
        {
            let previewMenuItem = browserMenu.items.first { $0.identifier?.rawValue == AppCommand.devServerPreview.rawValue }
            check(previewMenuItem != nil, "View -> Browser contains dev-server-preview menu item")
            check(previewMenuItem?.title == "Preview Dev Server", "menu item title matches")
        } else {
            check(false, "View -> Browser submenu exists")
        }

        // 9. Live AppLocalization.didChange refresh & plural rules (en, zh-Hans, fr, ru, ar).
        AppLocalization.apply(.simplifiedChinese)
        drainMainRunLoop(0.1)
        check(header.devServerButton.title == "2 个端口", "live zh-Hans header pill refresh, got '\(header.devServerButton.title)'")
        let zhMenu = header.buildDevServerMenu()
        check(zhMenu.items[0].submenu?.items[0].title == "在浏览器窗格中预览", "live zh-Hans menu item refresh")

        AppLocalization.apply(.russian)
        drainMainRunLoop(0.05)
        let ru1 = String(localized: "\(1) ports")
        let ru2 = String(localized: "\(2) ports")
        let ru5 = String(localized: "\(5) ports")
        let ru21 = String(localized: "\(21) ports")
        check(
            ru1 == "1 порт" && ru2 == "2 порта" && ru5 == "5 портов" && ru21 == "21 порт",
            "Russian plural forms: \(ru1), \(ru2), \(ru5), \(ru21)")

        AppLocalization.apply(.arabic)
        drainMainRunLoop(0.05)
        let ar0 = String(localized: "\(0) ports")
        let ar1 = String(localized: "\(1) ports")
        let ar2 = String(localized: "\(2) ports")
        let ar3 = String(localized: "\(3) ports")
        let ar11 = String(localized: "\(11) ports")
        check(
            !ar0.isEmpty && ar0 != ar3 && ar1 != ar2 && ar2 != ar3 && ar3 != ar11,
            "Arabic plural forms distinct: \(ar0) | \(ar1) | \(ar2) | \(ar3) | \(ar11)"
        )

        AppLocalization.apply(.french)
        drainMainRunLoop(0.05)
        check(String(localized: "\(1) ports") == "1 port" && String(localized: "\(2) ports") == "2 ports", "French plural forms")

        AppLocalization.apply(.english)
        drainMainRunLoop(0.1)
        check(header.devServerButton.title == "2 ports", "live switch back to English refreshes header pill")

        // Closing the window stops polling and clears ports.
        NotificationCenter.default.post(name: NSWindow.willCloseNotification, object: uiWindow)
        drainMainRunLoop(0.05)
        check(!uiMonitor.isPolling && uiMonitor.ports.isEmpty, "window close stops polling and clears ports")

        print("Dev server quick preview tests: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
