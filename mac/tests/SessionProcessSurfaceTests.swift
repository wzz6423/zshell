import AppKit
import Darwin
@testable import zshell

@MainActor private final class ProcessTestWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

@MainActor private func pumpProcesses(_ duration: TimeInterval) {
    let deadline = Date().addingTimeInterval(duration)
    while Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
}

@main struct SessionProcessSurfaceTests {
    @MainActor static func main() {
        if RemoteSessionRelay.shouldRun { RemoteSessionRelay.run() }
        do { try run() } catch { fputs("Session process surface failed: \(error)\n", stderr); exit(1) }
    }

    @MainActor private static func run() throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        let arguments = CommandLine.arguments
        let backend = arguments[1]
        let executable = arguments[2]
        AppSettings.shared.terminalBackend = backend == "ghostty" ? .libghostty : .alacritty
        AppSettings.shared.terminalStartupProgram = ""
        AppSettings.shared.preserveTerminalSessions = false
        AppSettings.shared.restoreTerminalHistory = false
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var windows: [NSWindow] = []
        var terminals: [TerminalSession] = []
        var remoteCleanup: (() -> Void)?
        var checks = 0

        func check(_ condition: @autoclosure () -> Bool, _ label: String) throws {
            guard condition() else { throw NSError(domain: "SessionProcessSurface", code: 2, userInfo: [NSLocalizedDescriptionKey: label]) }
            checks += 1
            print("PASS \(backend) processes: \(label)")
        }
        func wait(_ label: String, timeout: TimeInterval = 15, _ condition: () -> Bool) throws {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline {
                if condition() { return }
                pumpProcesses(0.05)
            }
            throw NSError(domain: "SessionProcessSurface", code: 1, userInfo: [NSLocalizedDescriptionKey: label])
        }
        func mount(_ session: TerminalSession) {
            let surface = session.surface
            surface.frame = NSRect(x: 0, y: 0, width: 760, height: 420)
            let window = ProcessTestWindow(contentRect: surface.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = surface
            window.makeFirstResponder(surface)
            surface.setSurfaceVisible(true)
            windows.append(window)
            terminals.append(session)
        }
        func panel(_ model: SessionInfoModel, session: TerminalSession, remoteProject: Project?) -> SessionInfoPanelView {
            let view = SessionInfoPanelView(frame: NSRect(x: 0, y: 0, width: 260, height: 640))
            let window = ProcessTestWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView?.addSubview(view)
            windows.append(window)
            view.configure(
                model: model, session: session, remoteProject: remoteProject,
                editor: .systemDefault, showsVimHints: false, fontScale: 1)
            view.layoutSubtreeIfNeeded()
            return view
        }
        func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
        func row(in view: NSView, for process: SessionInfoModel.ProcessItem) -> NSView? {
            descendants(view).first { $0.accessibilityLabel() == "\(process.name), pid \(process.pid)" }
        }
        func texts(in view: NSView) -> [String] {
            descendants(view).compactMap { ($0 as? NSTextField)?.stringValue }
        }
        func sleeper(_ model: SessionInfoModel) -> SessionInfoModel.ProcessItem? {
            model.processes.first { $0.name == "sleep" }
        }
        typealias Order = SessionInfoPanelView.ProcessOrder
        func sortPicker(_ view: NSView) -> NSPopUpButton? {
            descendants(view).compactMap { $0 as? NSPopUpButton }.first { $0.accessibilityLabel() == String(localized: "Sort Processes") }
        }
        func selectOrder(_ order: Order, in view: NSView, model: SessionInfoModel) throws {
            guard let picker = sortPicker(view) else { throw NSError(domain: "Missing process sort picker", code: 1) }
            let original = model.processes
            picker.selectItem(withTitle: order.title)
            try check(picker.sendAction(picker.action, to: picker.target), "select \(order) order")
            view.layoutSubtreeIfNeeded()
            try check(sortPicker(view)?.titleOfSelectedItem == order.title, "the picker shows the active order")
            let rows = order.ordered(original).compactMap { row(in: view, for: $0) }
            let stack = rows.first?.superview as? NSStackView
            try check(
                rows.count == original.count && stack?.arrangedSubviews.filter { rows.contains($0) } == rows,
                "rows follow \(order) order")
            try check(original == model.processes, "sorting leaves the original sample unchanged")
        }

        defer {
            terminals.forEach { $0.terminate() }
            pumpProcesses(0.3)
            remoteCleanup?()
            windows.forEach { $0.contentView = nil }
        }

        let sample: [SessionInfoModel.ProcessItem] = [
            .init(pid: 30, name: "worker10", executable: "/worker10", cpu: 0.9, memoryKB: 900),
            .init(pid: 10, name: "worker2", executable: "/worker2", cpu: 0.8, memoryKB: 1024),
            .init(pid: 20, name: "worker10", executable: "/worker10", cpu: 0.9, memoryKB: 900),
            .init(pid: 40, name: "alpha", executable: "/alpha", cpu: 125, memoryKB: 901),
        ]
        try check(Order.original.ordered(sample) == sample, "default order preserves the source sample")
        try check(Order.cpu.ordered(sample).map(\.pid) == [40, 20, 30, 10], "CPU uses fractions and breaks ties by PID")
        try check(Order.memory.ordered(sample).map(\.pid) == [10, 40, 20, 30], "memory uses numeric resident size")
        try check(Order.name.ordered(sample).map(\.pid) == [40, 10, 20, 30], "natural name order breaks ties by PID")
        let malformedCPU: [SessionInfoModel.ProcessItem] = [
            .init(pid: 50, name: "nan", executable: "/nan", cpu: .nan, memoryKB: 100),
            .init(pid: 30, name: "inf", executable: "/inf", cpu: .infinity, memoryKB: 100),
            .init(pid: 40, name: "neginf", executable: "/neginf", cpu: -.infinity, memoryKB: 100),
            .init(pid: 20, name: "neg", executable: "/neg", cpu: -5, memoryKB: 100),
            .init(pid: 10, name: "ok", executable: "/ok", cpu: 2.5, memoryKB: 100),
        ]
        try check(
            Order.cpu.ordered(malformedCPU).map(\.pid) == [10, 20, 30, 40, 50],
            "CPU sort normalizes non-finite and negative values below positive usage")
        try check(
            malformedCPU.map { Order.formattedCPUPercent($0.cpu) } == [0, 0, 0, 0, 2]
                && Order.formattedCPUPercent(1e30) == Int(Double(Int.max / 2)),
            "CPU label formatting avoids traps for non-finite and oversized values")

        let local = TerminalSession(initialDirectory: home, commandArguments: ["/bin/sh", "-i"])
        mount(local)
        try wait("local terminal did not launch") { local.shellPid != nil }
        local.sendCommand("sleep 45 & cat\r")
        let localModel = SessionInfoModel()
        try wait("local sleep did not appear under the shell") {
            localModel.sync(
                root: home, projectRoot: home, projectRootSource: .shell,
                shellName: "sh", shellPid: local.shellPid)
            return sleeper(localModel) != nil && localModel.processes.contains { $0.name == "cat" }
        }
        try check(localModel.remoteSource == nil && localModel.remoteError == nil, "a local pane samples its own shell")
        let localPanel = panel(localModel, session: local, remoteProject: nil)
        let localRow = row(in: localPanel, for: sleeper(localModel)!)
        try check(localRow != nil, "the local sleep row is rendered")
        try check(
            localRow?.menu?.items.map(\.title).contains(String(localized: "Terminate")) == true,
            "local rows keep their Terminate action")
        try check(sortPicker(localPanel)?.titleOfSelectedItem == Order.original.title, "the original ordering is the default")
        try selectOrder(.cpu, in: localPanel, model: localModel)
        try selectOrder(.memory, in: localPanel, model: localModel)
        localPanel.setFrameSize(NSSize(width: 180, height: 640))
        localPanel.configure(
            model: localModel, session: local, remoteProject: nil, editor: .systemDefault, showsVimHints: false, fontScale: 1.1)
        localPanel.layoutSubtreeIfNeeded()
        let narrowPicker = sortPicker(localPanel)
        try check(narrowPicker?.titleOfSelectedItem == Order.memory.title, "a panel refresh keeps the active sort order")
        try check(
            narrowPicker.map { picker in
                let frame = picker.convert(picker.bounds, to: localPanel)
                return localPanel.bounds.width == 180 && frame.width > 30 && localPanel.bounds.contains(frame)
            } == true, "the sort control fits the minimum sidebar width")
        try selectOrder(.name, in: localPanel, model: localModel)
        guard let menu = localRow?.menu, let terminate = menu.items.firstIndex(where: { $0.title == String(localized: "Terminate") }) else {
            throw NSError(domain: "Missing local process action", code: 1)
        }
        menu.performActionForItem(at: terminate)
        try wait("the menu no longer targets its original process") { sleeper(localModel) == nil }
        localPanel.configure(
            model: localModel, session: local, remoteProject: nil, editor: .systemDefault, showsVimHints: false, fontScale: 1.1)
        try check(
            sortPicker(localPanel)?.titleOfSelectedItem == Order.name.title && localModel.processes.contains { $0.name == "cat" },
            "the original menu targets only its own PID after reordering and the next sample keeps the selection")
        try selectOrder(.original, in: localPanel, model: localModel)

        let manager = TerminalManager()
        let unreachable = try RemoteHost(name: "Unreachable", address: "tailscale://127.0.0.1:1")
        let unreachableProject = manager.sharedProject(host: unreachable, directory: "/srv/project")
        let unreachableModel = SessionInfoModel()
        unreachableModel.sync(
            root: "", projectRoot: "", projectRootSource: .shell, shellName: "", shellPid: nil,
            remote: .init(host: unreachable, directory: "/srv/project", sessionID: UUID()))
        try wait("an unreachable host did not report an error") { unreachableModel.remoteError != nil }
        try check(unreachableModel.processes.isEmpty, "an unreachable host lists no processes")
        let errorPanel = panel(unreachableModel, session: local, remoteProject: unreachableProject)
        try check(texts(in: errorPanel).contains(unreachableModel.remoteError!), "the remote error is shown in the panel")

        guard arguments.count > 5 else {
            print("PASS \(backend) processes: \(checks) checks (remote host not configured)")
            return
        }
        let host = try RemoteHost(name: "Process SSH fixture", address: arguments[3], serverPath: arguments[5])
        let directory = arguments[4]
        let project = manager.sharedProject(host: host, directory: directory)
        let id = UUID()
        remoteCleanup = { try? RemoteHostClient.terminate(host: host, directory: directory, sessionID: id) }
        let connection = try RemoteSessionConnection(
            host: host, directory: directory, sessionID: id,
            createIfMissing: true, command: ["/bin/sh", "-i"], launchSettings: TerminalLaunchSettings())
        let remote = TerminalSession(
            initialDirectory: home,
            commandArguments: [executable, RemoteSessionRelay.argument, connection.configurationURL.path],
            remoteConnection: connection)
        mount(remote)
        try wait("remote terminal did not connect", timeout: 30) { remote.remoteStatus?.state == .connected }
        remote.sendCommand("sleep 45\r")
        let remoteModel = SessionInfoModel()
        let source = SessionInfoModel.RemoteSource(host: host, directory: directory, sessionID: id)
        try wait("remote sleep did not appear", timeout: 30) {
            remoteModel.sync(root: "", projectRoot: "", projectRootSource: .shell, shellName: "", shellPid: nil, remote: source)
            return sleeper(remoteModel) != nil
        }
        let remoteSleep = sleeper(remoteModel)!
        try check(remoteModel.remoteError == nil && remoteSleep.pid > 1, "the host reports the session's sleep")
        try check(remoteModel.processes.allSatisfy { $0.pid != local.shellPid }, "remote rows never include local pids")
        let remotePanel = panel(remoteModel, session: remote, remoteProject: project)
        try selectOrder(.memory, in: remotePanel, model: remoteModel)
        let remoteRow = row(in: remotePanel, for: remoteSleep)
        let titles = remoteRow?.menu?.items.map(\.title) ?? []
        try check(remoteRow != nil, "the remote sleep row is rendered under the remote project")
        try check(
            titles == [String(localized: "Copy PID"), String(localized: "Copy Executable Path")],
            "remote rows are read-only")
        let sampled = Date()
        remoteModel.sync(root: "", projectRoot: "", projectRootSource: .shell, shellName: "", shellPid: nil, remote: source)
        try check(Date().timeIntervalSince(sampled) < 0.5, "the sidebar tick does not block on the host")
        print("PASS \(backend) processes: \(checks) checks")
    }
}
