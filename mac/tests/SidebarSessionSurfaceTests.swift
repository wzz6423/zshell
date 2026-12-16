import AppKit
import SwiftUI
import Darwin
import ObjectiveC.runtime
@testable import zshell

@MainActor private func pump(_ duration: TimeInterval) {
    let deadline = Date().addingTimeInterval(duration)
    while Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
}
@MainActor private func descendants<T: NSView>(_ root: NSView, as type: T.Type) -> [T] {
    (root as? T).map { [$0] } ?? root.subviews.flatMap { descendants($0, as: type) }
}
extension NSApplication {
    @objc(sidebarProbe_activate) fileprivate func sidebarProbe_activate() {}
}
@MainActor private final class PaneCloseAlertResponder {
    private var responses: [NSApplication.ModalResponse]
    private var seen = Set<ObjectIdentifier>()
    private var retainedWindows: [NSWindow] = []
    private var timer: Timer?
    private(set) var prompts = 0
    private(set) var failure: String?
    init(_ responses: [NSApplication.ModalResponse]) {
        self.responses = responses
        timer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.respond() }
        }
        if let timer { RunLoop.main.add(timer, forMode: .modalPanel) }
    }
    private func respond() {
        if let modal = NSApp.modalWindow, seen.insert(ObjectIdentifier(modal)).inserted {
            retainedWindows.append(modal)
            prompts += 1
            if responses.isEmpty { failure = "Unexpected save conflict" }
            NSApp.stopModal(withCode: responses.isEmpty ? .alertFirstButtonReturn : responses.removeFirst())
            return
        }
        for host in NSApp.windows {
            guard let sheet = host.attachedSheet, seen.insert(ObjectIdentifier(sheet)).inserted else { continue }
            retainedWindows.append(sheet)
            prompts += 1
            if responses.isEmpty { failure = "Unexpected close sheet" }
            host.endSheet(sheet, returnCode: responses.isEmpty ? .alertThirdButtonReturn : responses.removeFirst())
        }
    }
    func finish() throws {
        timer?.invalidate(); timer = nil
        guard failure == nil, responses.isEmpty else {
            throw NSError(
                domain: "pane close responses", code: 4,
                userInfo: [NSLocalizedDescriptionKey: failure ?? "Missing close prompt"])
        }
    }
    func stop() { timer?.invalidate(); timer = nil }
}

@main struct SidebarSessionSurfaceTests {
    @MainActor static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        setbuf(stdout, nil)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        QuickTerminalOffscreen.install()
        let original = class_getInstanceMethod(NSApplication.self, NSSelectorFromString("activate"))!
        let replacement = class_getInstanceMethod(NSApplication.self, NSSelectorFromString("sidebarProbe_activate"))!
        method_exchangeImplementations(original, replacement)
        let launched = NotificationCenter.default.addObserver(
            forName: NSApplication.didFinishLaunchingNotification, object: app, queue: .main
        ) { _ in
            Task { @MainActor in
                do { try await run(); exit(0) } catch { fputs("Pane-close production probe failed: \(error)\n", stderr); exit(1) }
            }
        }
        app.run()
        NotificationCenter.default.removeObserver(launched)
    }
    @MainActor static func run() async throws {
        let backend = CommandLine.arguments[1]
        let settings = AppSettings.shared
        settings.terminalBackend = backend == "ghostty" ? .libghostty : .alacritty
        settings.language = .english
        settings.notifyOnAgentAttention = false
        settings.notifyOnAgentCompletion = false
        settings.terminalStartupProgram = "/bin/sleep 240"
        settings.preserveTerminalSessions = false
        settings.restoreTerminalHistory = false
        settings.resumeAgentConversations = false
        settings.quickTerminalEnabled = false
        settings.sidebarDoubleClickNewSession = true
        let root = FileManager.default.homeDirectoryForCurrentUser
        let repository = root.appendingPathComponent("repository")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: true)
        for args in [
            ["init", "-q", "-b", "pane-fixture"], ["config", "user.name", "Pane Fixture"],
            ["config", "user.email", "fixture@example.invalid"], ["config", "commit.gpgsign", "false"],
            ["config", "core.hooksPath", "/dev/null"], ["commit", "--allow-empty", "-qm", "base"],
        ] {
            let process = Process(); process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = args; process.currentDirectoryURL = repository
            try process.run(); process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw NSError(domain: "Git fixture", code: 1) }
        }
        let manager = TerminalManager()
        manager.projects.forEach { manager.close($0) }
        let project = manager.newProject()
        project.customName = "Pane fixture"
        project.customDirectory = repository.path
        project.sessions.forEach { project.closeContent(.session($0)) }
        let window = NSWindow(
            contentRect: NSRect(x: -100000, y: -100000, width: 1250, height: 760),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.identifier = NSUserInterfaceItemIdentifier("main-pane-close-fixture")
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ContentView(manager: manager))
        window.contentView = host
        manager.attach(to: window)
        QuickTerminalOffscreen.prepare(window)
        window.orderFront(nil)
        var allSessions: [TerminalSession] = []
        var responders: [PaneCloseAlertResponder] = []
        defer {
            responders.forEach { $0.stop() }
            allSessions.forEach { $0.terminate() }
            manager.projects.forEach { $0.terminateAll() }
            manager.windowClosed()
            window.contentView = nil
            window.close()
            _ = try? PTYMuxCommandLine.exchange(method: "terminateAll")
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown")
        }
        var checks = 0
        func check(_ condition: Bool, _ label: String) throws {
            guard condition else { throw NSError(domain: "pane-close", code: 2, userInfo: [NSLocalizedDescriptionKey: label]) }
            checks += 1; print("PASS \(backend): \(label)")
        }
        func wait(_ label: String, _ condition: () -> Bool) async throws {
            for _ in 0 ..< 600 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw NSError(domain: "wait", code: 3, userInfo: [NSLocalizedDescriptionKey: label])
        }
        func layout() async throws {
            host.frame = NSRect(x: 0, y: 0, width: 1250, height: 760)
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(100))
            host.layoutSubtreeIfNeeded()
        }
        func session() async throws -> TerminalSession {
            guard
                let session = project.newSession(
                    directory: repository.path,
                    commandArguments: ["/bin/sleep", "240"], usesConfiguredStartupCommand: false,
                    usesConfiguredInitializationCommand: false)
            else { throw NSError(domain: "session", code: 1) }
            allSessions.append(session)
            try await wait("real PTY starts") { session.shellPid.map { Darwin.kill($0, 0) == 0 } == true }
            return session
        }
        func header(_ title: String) throws -> PaneHeaderNSView {
            guard
                let header = descendants(host, as: PaneHeaderNSView.self).first(where: {
                    descendants($0, as: NSTextField.self).contains { $0.stringValue == title }
                })
            else { throw NSError(domain: "pane header \(title)", code: 1) }
            return header
        }
        let settingsPane = SettingsTerminalPane()
        let terminalLabel = String(localized: "Ask before closing terminal panes")
        guard
            let terminalSwitch = descendants(settingsPane.view, as: NSSwitch.self).first(where: { $0.accessibilityLabel() == terminalLabel }
            )
        else { throw NSError(domain: "terminal settings switch", code: 1) }
        try check(terminalSwitch.state == .off && !settings.confirmTerminalClose, "terminal close confirmation defaults to off")
        terminalSwitch.state = .on
        try check(
            NSApp.sendAction(terminalSwitch.action!, to: terminalSwitch.target, from: terminalSwitch) && settings.confirmTerminalClose,
            "native settings switch enables terminal close confirmation")
        let worktreeLabel = String(localized: "Ask about worktrees when closing tabs")
        guard
            let worktreeSwitch = descendants(settingsPane.view, as: NSSwitch.self).first(where: {
                $0.accessibilityLabel() == worktreeLabel
            })
        else { throw NSError(domain: "worktree settings switch", code: 1) }
        try check(worktreeSwitch.state == .off && !settings.confirmWorktreeOnClose, "worktree close confirmation defaults to off")
        worktreeSwitch.state = .on
        try check(
            NSApp.sendAction(worktreeSwitch.action!, to: worktreeSwitch.target, from: worktreeSwitch)
                && settings.confirmWorktreeOnClose,
            "native settings switch enables worktree close confirmation")
        settings.confirmWorktreeOnClose = false
        settingsPane.syncFromSettings()
        try check(worktreeSwitch.state == .off, "native settings switch reflects external changes")
        settings.preserveTerminalSessions = true
        let muxSessions = try ["first", "second", "exit"].map { title in
            guard
                let session = project.newSession(
                    directory: repository.path, commandArguments: ["/bin/sh", "-i"], tabTitle: title)
            else { throw NSError(domain: "persistent session", code: 1) }
            allSessions.append(session)
            return session
        }
        try await layout()
        try await wait("persistent test shells and relays start") {
            muxSessions.allSatisfy { $0.persistentSessionID == $0.id && $0.shellPid.map { Darwin.kill($0, 0) == 0 } == true }
        }
        let survivorTabs = Array(project.tabs.prefix(2)).map(\.id)
        do {
            let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            let originalTab = project.selectedTabID
            let originalWidth = manager.diffWorkspaceLayout.host?.frame.width
            func slides(_ view: NSView?, towardLeft: Bool) -> Bool {
                guard let group = view?.layer?.animation(forKey: SidebarMotion.key) as? CAAnimationGroup else { return reduced }
                guard let shift = group.animations?.first as? CABasicAnimation,
                    let from = shift.fromValue as? NSNumber, let to = shift.toValue as? NSNumber
                else { return false }
                return !reduced && shift.keyPath == "transform.translation.x" && (to.doubleValue < from.doubleValue) == towardLeft
            }
            manager.panelTab = .info
            manager.toggleSidebar()
            try await wait("right sidebar mounts") { !descendants(host, as: RightPanelContainer.self).isEmpty }
            guard let sidebar = descendants(host, as: RightPanelContainer.self).first,
                let files = sidebar.subviews.compactMap({ $0 as? NSButton }).first(where: { $0.title == String(localized: "Files") }),
                let parent = host.superview, let viewport = manager.diffWorkspaceLayout.host
            else { throw NSError(domain: "workspace motion hosts", code: 1) }
            try check(slides(sidebar, towardLeft: true), "right sidebar enters from the right")
            func fades() -> [TabFadeView] { parent.subviews.compactMap { $0 as? TabFadeView } }
            try await wait("initial transition settles") { fades().isEmpty && muxSessions[2].surface.presentedFrame != nil }
            try check(NSApp.sendAction(files.action!, to: files.target, from: files), "Files tab accepts a native click")
            try await wait("Files replaces Info") { sidebar.subviews.contains { $0 is AppKitFileTreePanel } }
            let transition = sidebar.layer?.animation(forKey: kCATransition) as? CATransition
            try check(
                (transition?.type == .fade) == !reduced && fades().isEmpty
                    && project.selectedTabID == originalTab && host.layer?.animation(forKey: kCATransition) == nil,
                "switching the right panel animates only its own layer")
            try await wait("right panel settles") { sidebar.layer?.animation(forKey: kCATransition) == nil }
            project.selectedTabID = survivorTabs[0]
            let fade = fades().first
            try check(
                reduced
                    ? fade == nil
                    : fade?.frame == viewport.convert(viewport.bounds, to: parent)
                        && fade?.layer?.sublayers?.first?.contents != nil && fade?.layer?.animation(forKey: "opacity") != nil
                        && fade?.hitTest(.zero) == nil,
                "a terminal switch fades the outgoing frame without capturing input")
            try await wait("new tab mounts") { muxSessions[0].surface.superview is TerminalContainerView }
            try check(
                sidebar.layer?.animation(forKey: kCATransition) == nil && host.layer?.animation(forKey: kCATransition) == nil,
                "terminal switches leave the sidebar and window layers alone")
            project.selectedTabID = originalTab
            try check(fades().count <= 1 && fade?.superview == nil, "switching again discards the previous overlay")
            try await wait("terminal fade releases the outgoing frame") { fades().isEmpty }
            manager.togglePanel(.files)
            let rightExit = manager.rightSidebarMotion.outgoing
            try check(
                slides(rightExit, towardLeft: false) && rightExit?.hitTest(.zero) == nil,
                "right sidebar slides out without intercepting input")
            try await wait("right sidebar releases its image") { rightExit?.superview == nil && viewport.frame.width == originalWidth }
            manager.toggleLeftSidebar()
            let leftExit = manager.leftSidebarMotion.outgoing
            try check(slides(leftExit, towardLeft: true), "left sidebar exits toward the left")
            try await wait("project list detaches") { descendants(host, as: ProjectSidebarNSView.self).isEmpty }
            try await Task.sleep(for: .milliseconds(50))
            manager.toggleLeftSidebar()
            try await wait("project list mounts") { !descendants(host, as: ProjectSidebarNSView.self).isEmpty }
            let left = descendants(host, as: ProjectSidebarNSView.self).first
            try check(
                slides(left, towardLeft: false) && leftExit?.superview == nil,
                "reopening the left sidebar interrupts its exit")
            try await wait("sidebars settle") {
                left?.layer?.animation(forKey: SidebarMotion.key) == nil && viewport.frame.width == originalWidth
            }
            try check(
                project.selectedTabID == originalTab && muxSessions[2].surface.superview is TerminalContainerView && fades().isEmpty,
                "sidebar changes preserve the active terminal without triggering a tab fade")
        }
        let exiting = muxSessions[2]
        // Keep the Ghostty relay alive past its abnormal startup exit window.
        guard exiting.surface.sendText("/bin/sleep 1; exit"), exiting.surface.sendEnter() else {
            throw NSError(domain: "send exit to persistent shell", code: 1)
        }
        try await wait("explicit Shell exit closes its tab") { project.tabs.count == 2 }
        try check(Set(project.tabs.map(\.id)) == Set(survivorTabs), "Shell exit closes only its own tab")
        try check(window.attachedSheet == nil && !UnsavedChangesConfirmation.isPending, "natural shell exit skips terminal confirmation")
        settings.confirmTerminalClose = false
        settingsPane.syncFromSettings()
        try check(terminalSwitch.state == .off, "terminal switch reflects external changes")
        let selectedBeforeMuxLoss = project.selectedTabID
        guard ProcessInfo.processInfo.environment["ZSHELL_PTY_MUX_DIRECTORY"] == root.appendingPathComponent("mux").path,
            let shellPID = muxSessions[0].shellPid,
            let daemonPID = ZshellAgentProcessIdentity.parent(of: shellPID),
            let daemon = ZshellAgentProcessIdentity(pid: daemonPID),
            muxSessions.prefix(2).allSatisfy({ $0.shellPid.flatMap(ZshellAgentProcessIdentity.parent(of:)) == daemon.pid }),
            Darwin.kill(daemon.pid, SIGKILL) == 0
        else { throw NSError(domain: "isolated PTY daemon", code: 1) }
        try await wait("the isolated daemon and its PTYs stop") {
            !daemon.isAlive && muxSessions.prefix(2).allSatisfy(\.hasExited)
        }
        try check(
            Set(project.tabs.map(\.id)) == Set(survivorTabs) && project.selectedTabID == selectedBeforeMuxLoss,
            "losing the PTY daemon keeps both disconnected tabs and selection")
        project.customName = "Saved after PTY loss"
        try await wait("workspace is saved after PTY loss") {
            SessionStore.load().first?.projects.first?.customName == project.customName
        }
        guard let savedProject = SessionStore.load().first?.projects.first else {
            throw NSError(domain: "saved project", code: 1)
        }
        try check(
            savedProject.tabs.map(\.customName) == ["first", "second"] && savedProject.selectedTabIndex == 1,
            "persisted workspace retains both disconnected tabs and selection")
        project.customName = "Pane fixture"
        for session in muxSessions.prefix(2) { session.prepareForApplicationQuit(preserve: true) }
        project.closeAll()
        let recovered = Project(fallbackName: "Recovery fixture", manager: manager, createInitialSession: false)
        defer { recovered.terminateAll() }
        for snapshot in savedProject.tabs { recovered.restoreTab(from: snapshot) }
        allSessions.append(contentsOf: recovered.sessions)
        let savedDirectory = repository.resolvingSymlinksInPath().path
        try check(
            recovered.sessions.count == 2
                && recovered.sessions.allSatisfy {
                    URL(fileURLWithPath: $0.currentDirectoryPath).resolvingSymlinksInPath().path == savedDirectory
                        && $0.shellPid.map { Darwin.kill($0, 0) == 0 } == true
                        && PersistentPTY.reconnect(id: $0.id)?.launchDirectoryURL != nil
                },
            "restoring both tabs starts fresh shells with launch state in their saved directories")
        recovered.terminateAll()
        for session in recovered.sessions { _ = await session.waitUntilTerminated() }
        settings.preserveTerminalSessions = false
        let first = try await session()
        let tab = project.selectedTab!
        first.title = "FIRST"
        project.splitRight()
        let second = project.selectedSession!
        allSessions.append(second)
        try await wait("second PTY starts") { second.shellPid.map { Darwin.kill($0, 0) == 0 } == true }
        second.title = "SECOND"
        try await layout()
        try check(
            backend == "ghostty" ? first.surface is ZshellTerminalView : first.surface is AlacrittyTerminalView,
            "fixture uses requested production terminal backend")
        let firstID = ObjectIdentifier(first.surface), secondID = ObjectIdentifier(second.surface)
        let firstPaneID = tab.paneID(forContent: first.id)!
        let secondPaneID = tab.paneID(forContent: second.id)!
        try check(tab.focusPane(firstPaneID), "existing pane identity can be focused")
        tab.isZoomed = true
        try check(tab.focusPane(firstPaneID) && tab.isZoomed, "reselecting focused pane preserves zoom")
        try check(tab.focusPane(secondPaneID) && !tab.isZoomed, "focusing sibling reveals full layout")
        try check(!tab.focusPane(UUID()), "unknown focus identity does not mutate selection")
        try await layout()
        let firstHeader = try header("FIRST")
        for title in ["FIRST", "SECOND"] {
            let nativeHeader = try header(title)
            nativeHeader.layoutSubtreeIfNeeded()
            let label = descendants(nativeHeader, as: NSTextField.self).first { $0.stringValue == title }!
            let drawing = label.cell!.drawingRect(forBounds: label.bounds)
            let textWidth = (title as NSString).size(withAttributes: [.font: label.font!]).width
            try check(
                label.frame.width > 100 && drawing.width >= textWidth + 2,
                "short \(title) header receives available space without truncation")
        }
        try check(
            firstHeader.closeButton.frame.size == NSSize(width: 24, height: 24)
                && !firstHeader.closeButton.isHidden, "unfocused pane exposes a permanent 24-point native close button")
        try check(
            firstHeader.closeButton.accessibilityLabel() == AppCommand.closePane.title,
            "native close button keeps localized Close Pane accessibility label")
        for width: CGFloat in [360, 160, 80, 32, 360] {
            firstHeader.frame.size.width = width; firstHeader.layoutSubtreeIfNeeded()
            try check(
                !firstHeader.closeButton.isHidden && firstHeader.closeButton.frame.maxX <= width
                    && firstHeader.closeButton.frame.size == NSSize(width: 24, height: 24),
                "close stays reachable at pane width \(width)")
        }
        try await layout()
        try check(
            ObjectIdentifier(first.surface) == firstID && ObjectIdentifier(second.surface) == secondID,
            "header refresh and focus changes preserve terminal surfaces")
        settings.confirmTerminalClose = true
        manager.closeSelectedTab()
        manager.closeSelectedTab()
        try await wait("close pane sheet appears") { window.attachedSheet != nil }
        let closeSheet = window.attachedSheet!
        let buttons = descendants(closeSheet.contentView!, as: NSButton.self)
        try check(
            buttons.contains {
                $0.title == String(localized: "Close") && $0.keyEquivalent != "\r" && $0.hasDestructiveAction
                    && $0.cell !== closeSheet.defaultButtonCell
            },
            "Return does not select the destructive close action")
        let escape = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: closeSheet.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        try check(closeSheet.performKeyEquivalent(with: escape), "Escape cancels the terminal sheet")
        try await wait("duplicate close requests share a single prompt") {
            !UnsavedChangesConfirmation.isPending && window.attachedSheet == nil
        }
        try check(tab.sessions.count == 2 && !first.hasExited && !second.hasExited, "cancel retains both split jobs")
        let closeSplit = PaneCloseAlertResponder([.alertFirstButtonReturn]); responders.append(closeSplit)
        try header("FIRST").closeButton.performClick(nil)
        try await wait("unfocused pane closes") { !project.sessions.contains { $0.id == first.id } }
        try closeSplit.finish()
        settings.confirmTerminalClose = false
        try check(
            tab.focusedContent?.id == second.id && !second.hasExited
                && second.shellPid.map { Darwin.kill($0, 0) == 0 } == true,
            "closing unfocused pane leaves focused sibling and its job alive")
        project.splitRight()
        let third = project.selectedSession!; allSessions.append(third)
        try await wait("third PTY starts") { third.shellPid.map { Darwin.kill($0, 0) == 0 } == true }
        tab.isZoomed = true
        try await layout()
        // A shell can publish its own title between PTY creation and the zoom layout.
        try check(
            tab.focusedContent?.id == third.id && descendants(host, as: PaneHeaderNSView.self).count == 1,
            "zoom mounts only its pane header")
        try header(third.title).closeButton.performClick(nil)
        try await wait("zoomed pane closes") { !project.sessions.contains { $0.id == third.id } }
        try check(
            tab.allPanes.count == 1 && tab.focusedContent?.id == second.id && !tab.isZoomed && !second.hasExited,
            "zoom close restores surviving pane without ending its shell")
        settings.confirmTerminalClose = true
        let keepSession = try await session()
        let keepTab = project.selectedTab!
        let closing = try await session()
        let cancelBatch = PaneCloseAlertResponder([.alertSecondButtonReturn]); responders.append(cancelBatch)
        project.closeOthers(keepTab)
        try await wait("batch cancellation completes") { cancelBatch.prompts == 1 && !UnsavedChangesConfirmation.isPending }
        try cancelBatch.finish()
        try check(
            project.sessions.count == 3 && project.selectedSession === closing && !second.hasExited && !closing.hasExited,
            "canceling Close Others keeps selection and both target terminals")
        let confirmBatch = PaneCloseAlertResponder([.alertFirstButtonReturn]); responders.append(confirmBatch)
        project.closeOthers(keepTab)
        try await wait("Close Others completes") { project.tabs.count == 1 && !UnsavedChangesConfirmation.isPending }
        try confirmBatch.finish()
        try check(project.selectedTab === keepTab && !keepSession.hasExited, "one batch confirmation keeps the requested tab")
        project.closeFocusedPane()
        try await wait("closing session awaits approval") { window.attachedSheet != nil }
        project.closeContent(.session(keepSession), confirmWorktree: false, recordClosedSession: false)
        let replacement = try await session()
        window.endSheet(window.attachedSheet!, returnCode: .alertFirstButtonReturn)
        try await wait("stale terminal response completes") { !UnsavedChangesConfirmation.isPending }
        try check(project.selectedSession === replacement && !replacement.hasExited, "late approval cannot close a replacement terminal")
        let closeLast = PaneCloseAlertResponder([.alertFirstButtonReturn]); responders.append(closeLast)
        project.closeFocusedPane()
        try await wait("last terminal closes") { project.tabs.isEmpty }
        try closeLast.finish()
        settings.confirmTerminalClose = false
        try check(
            manager.projects.contains { $0 === project } && project.selectedTabID == nil,
            "closing last terminal keeps its empty project")
        try await layout()
        let sidebar = descendants(host, as: ProjectSidebarNSView.self).first!
        let scroll = descendants(sidebar, as: NSScrollView.self).first!
        let document = scroll.documentView!
        sidebar.refresh(); sidebar.layoutSubtreeIfNeeded()
        let rows = descendants(sidebar, as: WorkspaceItemView.self)
        try check(
            rows.count == 1 && rows[0].titleLabel.stringValue == "Pane fixture",
            "sidebar renders only the main-based project list")
        func mouse(_ point: NSPoint, _ count: Int) -> NSEvent {
            NSEvent.mouseEvent(
                with: .leftMouseDown, location: document.convert(point, to: nil),
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: count, pressure: 1)!
        }
        let blank = NSPoint(x: 20, y: min(document.visibleRect.maxY - 10, document.bounds.maxY - 10))
        document.mouseDown(with: mouse(blank, 1))
        try check(project.tabs.isEmpty, "single blank click creates no session")
        document.mouseDown(with: mouse(blank, 2)); try await layout()
        try check(project.tabs.count == 1, "blank double click creates exactly one session in selected project")
        allSessions += project.sessions
        settings.sidebarDoubleClickNewSession = false
        document.mouseDown(with: mouse(blank, 2)); try await layout()
        try check(project.tabs.count == 1, "disabled gesture creates no session")
        settings.sidebarDoubleClickNewSession = true
        let rowFrame = rows[0].frame
        document.mouseDown(with: mouse(NSPoint(x: rowFrame.midX, y: rowFrame.midY), 2))
        try check(project.tabs.count == 1, "project row double click is excluded from blank gesture")
        guard let menus = rows[0].menuItems?(), case .submenu(_, _, let entries) = menus.last! else {
            throw NSError(domain: "sidebar menu", code: 1)
        }
        try check(
            entries.contains {
                if case .action(let title, _, _) = $0 { return title == AppCommand.newSession.title }; return false
            },
            "project context menu provides a non-status-bar new-session entry")
        project.closeAll(); try await layout()
        let survivor = try await session(); survivor.title = "SURVIVOR"
        let survivorTab = project.selectedTab!
        func loadedFile(_ name: String) async throws -> FileTab {
            let url = repository.appendingPathComponent(name)
            try "before".write(to: url, atomically: true, encoding: .utf8)
            let file = FileTab(path: url.path)
            try await wait("file load") {
                if case .text = file.content { return true }; return false
            }
            file.text = "file draft"; file.refreshDirtyState()
            return file
        }
        let file = try await loadedFile("draft.txt")
        survivorTab.split(Pane(content: .file(file)), toward: .right)
        _ = survivorTab.focusPane(survivorTab.paneID(forContent: survivor.id)!)
        try await layout()
        settings.confirmTerminalClose = true
        let mixed = PaneCloseAlertResponder([.alertFirstButtonReturn, .alertThirdButtonReturn]); responders.append(mixed)
        project.close(survivorTab)
        try await wait("mixed tab cancellation completes") { mixed.prompts == 2 && !UnsavedChangesConfirmation.isPending }
        try mixed.finish()
        try check(file.isDirty && survivorTab.allPanes.count == 2 && !survivor.hasExited, "canceling Save also keeps the approved shell")
        let fileResponder = PaneCloseAlertResponder([.alertThirdButtonReturn]); responders.append(fileResponder)
        try header(file.name).closeButton.performClick(nil)
        try await wait("file cancel completes") { fileResponder.prompts == 1 && !UnsavedChangesConfirmation.isPending }
        try fileResponder.finish()
        try check(
            file.isDirty && file.text == "file draft" && survivorTab.allPanes.count == 2
                && survivorTab.focusedContent?.id == survivor.id && !survivor.hasExited,
            "canceling unfocused dirty file close retains draft, focus, pane and running task")
        try "external file".write(to: URL(fileURLWithPath: file.path), atomically: true, encoding: .utf8)
        let fileConflict = PaneCloseAlertResponder([.alertFirstButtonReturn, .alertFirstButtonReturn]); responders.append(fileConflict)
        try header(file.name).closeButton.performClick(nil)
        try await wait("file conflict cancels") { fileConflict.prompts == 2 && !UnsavedChangesConfirmation.isPending }
        try fileConflict.finish()
        try check(
            file.isDirty && file.text == "file draft" && survivorTab.paneID(forContent: file.id) != nil
                && (try String(contentsOfFile: file.path, encoding: .utf8)) == "external file",
            "Save then Keep Draft preserves dirty file pane and external disk text")
        let fileDiscard = PaneCloseAlertResponder([.alertSecondButtonReturn]); responders.append(fileDiscard)
        try header(file.name).closeButton.performClick(nil)
        try await wait("file discard closes") { survivorTab.paneID(forContent: file.id) == nil }
        try fileDiscard.finish()
        let diffURL = repository.appendingPathComponent("diff.txt")
        try "before".write(to: diffURL, atomically: true, encoding: .utf8)
        let diff = DiffTab(repoRoot: repository.path, path: "diff.txt", staged: false, untracked: true, origPath: nil)
        try await wait("editable Diff loads") { !diff.isLoading }
        try check(diff.isEditable, "probe loads real editable unstaged Diff")
        diff.updateEditedContent(fileID: diff.path, contents: "diff draft")
        survivorTab.split(Pane(content: .diff(diff)), toward: .right)
        survivorTab.isZoomed = true
        try await layout()
        let diffCancel = PaneCloseAlertResponder([.alertThirdButtonReturn]); responders.append(diffCancel)
        try header(diff.title).closeButton.performClick(nil)
        try await wait("Diff cancel completes") { diffCancel.prompts == 1 && !UnsavedChangesConfirmation.isPending }
        try diffCancel.finish()
        try check(
            diff.unsavedText == "diff draft" && diff.isDirty && survivorTab.isZoomed
                && survivorTab.paneID(forContent: diff.id) != nil && !survivor.hasExited,
            "canceling zoomed editable Diff keeps draft, zoom and terminal task")
        try "external diff".write(to: diffURL, atomically: true, encoding: .utf8)
        let diffConflict = PaneCloseAlertResponder([.alertFirstButtonReturn, .alertFirstButtonReturn]); responders.append(diffConflict)
        try header(diff.title).closeButton.performClick(nil)
        try await wait("Diff conflict cancels") { diffConflict.prompts == 2 && !UnsavedChangesConfirmation.isPending }
        try diffConflict.finish()
        try check(
            diff.isDirty && diff.unsavedText == "diff draft" && survivorTab.isZoomed
                && (try String(contentsOf: diffURL, encoding: .utf8)) == "external diff",
            "Save then Keep Draft preserves zoomed Diff and external disk text")
        let diffDiscard = PaneCloseAlertResponder([.alertSecondButtonReturn]); responders.append(diffDiscard)
        try header(diff.title).closeButton.performClick(nil)
        try await wait("Diff discard closes") { survivorTab.paneID(forContent: diff.id) == nil }
        try diffDiscard.finish()
        try check(
            !survivor.hasExited && survivorTab.allPanes.count == 1 && !survivorTab.isZoomed,
            "closing Diff leaves original terminal alive and clears zoom")
        settings.confirmTerminalClose = false
        project.closeAll()
        for kind in ["file", "diff"] {
            let content: PaneContent
            if kind == "file" {
                content = .file(try await loadedFile("last.txt"))
            } else {
                try "before".write(to: repository.appendingPathComponent("last-diff.txt"), atomically: true, encoding: .utf8)
                let lastDiff = DiffTab(repoRoot: repository.path, path: "last-diff.txt", staged: false, untracked: true, origPath: nil)
                try await wait("last Diff loads") { !lastDiff.isLoading }
                lastDiff.updateEditedContent(fileID: lastDiff.path, contents: "last diff draft")
                content = .diff(lastDiff)
            }
            let lastTab = project.register(PaneTab(content: content)); project.tabs.append(lastTab); project.selectedTabID = lastTab.id
            try await layout()
            let draft = content.unsavedText
            let cancel = PaneCloseAlertResponder([.alertThirdButtonReturn]); responders.append(cancel)
            project.closeFocusedPane()
            try await wait("last \(kind) cancels") { cancel.prompts == 1 && !UnsavedChangesConfirmation.isPending }
            try cancel.finish()
            try check(
                project.tabs.count == 1 && content.unsavedText == draft && content.isDirty,
                "canceling last \(kind) close retains tab and draft")
            let save = PaneCloseAlertResponder([.alertFirstButtonReturn]); responders.append(save)
            project.closeFocusedPane()
            try await wait("last \(kind) saves and closes") { project.tabs.isEmpty }
            try save.finish()
            try check(manager.projects.contains { $0 === project }, "saving last \(kind) closes tab but preserves project")
        }
        let worktreeURL = root.appendingPathComponent("worktree")
        let git = Process(); git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        git.arguments = ["worktree", "add", "-q", "-b", "close-worktree", worktreeURL.path]
        git.currentDirectoryURL = repository; try git.run(); git.waitUntilExit()
        guard git.terminationStatus == 0 else { throw NSError(domain: "worktree", code: 1) }
        settings.confirmWorktreeOnClose = true
        settings.confirmTerminalClose = true
        let association = try await SessionWorktreeService().association(at: worktreeURL.path, sourceDirectory: repository.path)
        let baseSession = try await session(); baseSession.title = "BASE"
        let worktreeSession = project.newSession(
            directory: worktreeURL.path, commandArguments: ["/bin/sleep", "240"],
            worktree: association, usesConfiguredStartupCommand: false, usesConfiguredInitializationCommand: false)!
        allSessions.append(worktreeSession); worktreeSession.title = "WORKTREE"
        let worktreeTab = project.selectedTab!
        project.splitRight()
        let worktreeSibling = project.selectedSession!; allSessions.append(worktreeSibling); worktreeSibling.title = "NEIGHBOR"
        try await wait("worktree PTYs start") {
            [worktreeSession, worktreeSibling].allSatisfy { $0.shellPid.map { Darwin.kill($0, 0) == 0 } == true }
        }
        try await layout()
        let cancelWorktree = PaneCloseAlertResponder([.alertThirdButtonReturn]); responders.append(cancelWorktree)
        try header("WORKTREE").closeButton.performClick(nil)
        try await wait("worktree cancel completes") { cancelWorktree.prompts == 1 && window.attachedSheet == nil }
        try await Task.sleep(for: .milliseconds(100)); try cancelWorktree.finish()
        try check(
            worktreeTab.paneID(forContent: worktreeSession.id) != nil && !worktreeSession.hasExited
                && !worktreeSibling.hasExited && FileManager.default.fileExists(atPath: worktreeURL.path),
            "worktree Cancel preserves selected session, neighboring task and checkout")
        let keepWorktree = PaneCloseAlertResponder([.alertFirstButtonReturn]); responders.append(keepWorktree)
        try header("WORKTREE").closeButton.performClick(nil)
        try await wait("worktree keep closes session") { worktreeTab.paneID(forContent: worktreeSession.id) == nil }
        try keepWorktree.finish()
        try check(
            FileManager.default.fileExists(atPath: worktreeURL.path) && !worktreeSibling.hasExited,
            "Keep Worktree closes only target pane and preserves checkout")

        settings.confirmWorktreeOnClose = false
        settings.confirmTerminalClose = false
        let silentWorktreeURL = root.appendingPathComponent("silent-worktree")
        let silentGit = Process(); silentGit.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        silentGit.arguments = ["worktree", "add", "-q", "-b", "silent-close-worktree", silentWorktreeURL.path]
        silentGit.currentDirectoryURL = repository; try silentGit.run(); silentGit.waitUntilExit()
        guard silentGit.terminationStatus == 0 else { throw NSError(domain: "silent worktree", code: 1) }
        let silentAssociation = try await SessionWorktreeService().association(
            at: silentWorktreeURL.path, sourceDirectory: repository.path)
        let silentSession = project.newSession(
            directory: silentWorktreeURL.path, commandArguments: ["/bin/sleep", "240"],
            worktree: silentAssociation, usesConfiguredStartupCommand: false, usesConfiguredInitializationCommand: false)!
        allSessions.append(silentSession)
        let silentTab = project.selectedTab!
        try await wait("silent worktree PTY starts") { silentSession.shellPid.map { Darwin.kill($0, 0) == 0 } == true }
        let silentClose = PaneCloseAlertResponder([]); responders.append(silentClose)
        project.close(silentTab)
        try await wait("disabled confirmation closes the whole worktree tab") { !project.tabs.contains { $0 === silentTab } }
        try check(await silentSession.waitUntilTerminated(), "disabled confirmation closes the tab session")
        try silentClose.finish()
        try check(
            FileManager.default.fileExists(atPath: silentWorktreeURL.path),
            "disabled confirmation keeps the worktree without prompting")
        for action in ["pane", "batch", "project"] {
            let closingSession = project.newSession(
                directory: silentWorktreeURL.path, commandArguments: ["/bin/sleep", "240"],
                worktree: silentAssociation, usesConfiguredStartupCommand: false, usesConfiguredInitializationCommand: false)!
            allSessions.append(closingSession)
            try await wait("\(action) worktree PTY starts") { closingSession.shellPid.map { Darwin.kill($0, 0) == 0 } == true }
            let noPrompt = PaneCloseAlertResponder([]); responders.append(noPrompt)
            switch action {
            case "pane": project.closeFocusedPane()
            case "batch": project.closeAll()
            default: manager.close(project)
            }
            try await wait("\(action) closes without worktree confirmation") {
                !project.sessions.contains { $0 === closingSession } && !UnsavedChangesConfirmation.isPending
            }
            try check(await closingSession.waitUntilTerminated(), "\(action) close ends the session with confirmation off")
            try noPrompt.finish()
            try check(FileManager.default.fileExists(atPath: silentWorktreeURL.path), "\(action) close preserves the worktree")
        }
        try await wait("closed project leaves the sidebar") { descendants(sidebar, as: WorkspaceItemView.self).isEmpty }
        manager.requestNewProject()
        guard let created = manager.selectedProject, created !== project else { throw NSError(domain: "new project", code: 1) }
        allSessions += created.sessions
        try await wait("new project row mounts") { !descendants(sidebar, as: WorkspaceItemView.self).isEmpty }
        let added = descendants(sidebar, as: WorkspaceItemView.self).first!
        try check(
            (added.layer?.animation(forKey: "opacity") != nil) == !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            "new project appears with the sidebar row animation")
        try await wait("new project row settles") { added.layer?.animation(forKey: "opacity") == nil && added.alphaValue == 1 }
        settings.quickTerminalEnabled = true
        settings.quickTerminalMode = .reuse
        settings.confirmTerminalClose = true
        let overlay = GlobalTerminalOverlay.shared
        defer { overlay.stop() }
        overlay.toggle()
        overlay.split(toward: .right)
        try await wait("quick split mounts") { overlay.workspace?.sessions.last?.surface.window != nil }
        guard let quickTab = overlay.workspace, let firstQuick = quickTab.sessions.first, let secondQuick = quickTab.sessions.last,
            firstQuick !== secondQuick, let quickWindow = secondQuick.surface.window
        else { throw NSError(domain: "quick terminal split", code: 1) }
        allSessions += quickTab.sessions
        try await wait("quick split starts") { quickTab.sessions.allSatisfy { $0.shellPid != nil } }
        overlay.closeFocusedPane()
        try await wait("quick close sheet appears") { quickWindow.attachedSheet != nil }
        overlay.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification, object: quickWindow))
        try await Task.sleep(for: .milliseconds(100))
        try check(quickWindow.isVisible && quickWindow.attachedSheet != nil, "the quick close sheet keeps the unpinned panel visible")
        quickWindow.endSheet(quickWindow.attachedSheet!, returnCode: .alertSecondButtonReturn)
        try await wait("quick close cancellation completes") { !UnsavedChangesConfirmation.isPending }
        try check(quickTab.sessions.count == 2 && !secondQuick.hasExited, "Cancel preserves Quick Terminal jobs")
        overlay.closeFocusedPane()
        try await wait("second quick close sheet appears") { quickWindow.attachedSheet != nil }
        quickTab.focusedPaneID = quickTab.paneID(forContent: firstQuick.id)!
        quickWindow.endSheet(quickWindow.attachedSheet!, returnCode: .alertFirstButtonReturn)
        try await wait("quick close ends its original session") { quickTab.sessions.count == 1 }
        try check(quickTab.sessions.first === firstQuick && !firstQuick.hasExited, "a focus change cannot redirect quick close")
        overlay.closeFocusedPane()
        try await wait("last quick close sheet appears") { quickWindow.attachedSheet != nil }
        overlay.toggle()
        try await wait("hiding cancels an outstanding quick close") {
            quickWindow.attachedSheet == nil && !UnsavedChangesConfirmation.isPending
        }
        try check(!quickWindow.isVisible && !firstQuick.hasExited, "hiding Quick Terminal preserves the reusable shell")
        overlay.toggle()
        try check(quickWindow.isVisible && quickTab.sessions.first === firstQuick, "showing Quick Terminal restores the same shell")
        overlay.toggle()
        try check(
            !quickWindow.isVisible && !UnsavedChangesConfirmation.isPending && !firstQuick.hasExited, "normal hiding skips confirmation")
        manager.projects.forEach { $0.terminateAll() }
        for session in allSessions { _ = await session.waitUntilTerminated() }
        try check(QuickTerminalOffscreen.isSafe(), "production probes stayed offscreen and never activated")
        print("PANE_CLOSE \(backend) \(checks) passed")
    }
}
