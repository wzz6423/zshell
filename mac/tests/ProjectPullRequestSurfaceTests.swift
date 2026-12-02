import AppKit
import ObjectiveC.runtime
@testable import zshell

@MainActor private enum OpenFixture {
    static var url: URL?
    static var menu: NSMenu?
    static func exchange() {
        let original = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("openURL:"))!
        let replacement = class_getInstanceMethod(NSWorkspace.self, NSSelectorFromString("prFixture_openURL:"))!
        method_exchangeImplementations(original, replacement)
        let originalMenu = class_getInstanceMethod(NSMenu.self, NSSelectorFromString("popUpMenuPositioningItem:atLocation:inView:"))!
        let replacementMenu = class_getInstanceMethod(NSMenu.self, NSSelectorFromString("prFixture_popUp:atLocation:inView:"))!
        method_exchangeImplementations(originalMenu, replacementMenu)
    }
}

extension NSMenu {
    @objc(prFixture_popUp:atLocation:inView:)
    func prFixture_popUp(_ item: NSMenuItem?, at point: NSPoint, in view: NSView?) -> Bool {
        MainActor.assumeIsolated { OpenFixture.menu = self }
        return true
    }
}

extension NSWorkspace {
    @objc(prFixture_openURL:) func prFixture_open(_ url: URL) -> Bool {
        MainActor.assumeIsolated { OpenFixture.url = url }
        return true
    }
}

@main @MainActor
struct ProjectPullRequestSurfaceTests {
    static func pump(_ duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
    }

    static func wait(_ message: String, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(15)
        while !condition() && Date() < deadline { pump(0.02) }
        precondition(condition(), message)
    }

    static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        QuickTerminalOffscreen.install()
        AppSettings.shared.terminalBackend = CommandLine.arguments[1] == "ghostty" ? .libghostty : .alacritty
        AppSettings.shared.preserveTerminalSessions = false
        AppSettings.shared.resumeAgentConversations = false
        OpenFixture.exchange()
        defer { OpenFixture.exchange() }

        let manager = TerminalManager()
        guard let project = manager.selectedProject, let session = project.selectedSession else {
            fatalError("missing project or terminal surface")
        }
        precondition(
            CommandLine.arguments[1] == "ghostty"
                ? session.surface is ZshellTerminalView : session.surface is AlacrittyTerminalView,
            "the requested terminal backend was not created")
        let checkoutPath = CommandLine.arguments[2]
        let window = NSWindow(
            contentRect: QuickTerminalOffscreen.frame(NSRect(x: 0, y: 0, width: 640, height: 400)),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 400))
        window.contentView = root
        let model = GitStatusModel()
        let panel = GitPanelNSView(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
        session.surface.frame = NSRect(x: 240, y: 0, width: 400, height: 400)
        root.addSubview(panel)
        root.addSubview(session.surface)
        panel.configure(
            model: model, session: session, isRemote: false, fontScale: 1,
            openFile: { _ in }, openToSide: { _ in }, openDiff: { _, _ in }, openCommitDiff: { _, _ in }, openWorktree: { _ in })
        model.sync(root: checkoutPath)
        session.surface.setSurfaceVisible(true)
        root.layoutSubtreeIfNeeded()
        var probes: [TerminalSession] = []
        defer {
            panel.detach()
            probes.forEach { $0.surface.setSurfaceVisible(false) }
            session.surface.setSurfaceVisible(false)
            manager.windowClosed()
            window.contentView = nil
            window.close()
            NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: app)
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown")
        }

        func bar() -> GitPullRequestBarView? {
            descendants(panel).compactMap { $0 as? GitPullRequestBarView }.first
        }
        let environment = ProcessInfo.processInfo.environment
        let proxyLog = URL(fileURLWithPath: environment["ZSHELL_PR_PROXY_FILE"]!)
        func proxiesSeenByGH() -> [String] {
            ((try? String(contentsOf: proxyLog, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        }
        func select(_ item: NSMenuItem) {
            precondition(item.isEnabled && app.sendAction(item.action!, to: item.target, from: item), "check action must be usable")
        }

        // Proxy off (the default): the PR lookup and a new terminal's Git see nothing.
        precondition(
            !AppSettings.shared.gitProxyEnabled && AppSettings.shared.gitProxyAddress == GitProxy.defaultAddress,
            "Git proxy must default to off with the default address prefilled")
        wait("first PR was not displayed") { bar()?.button.title.contains("#1") == true }
        precondition(proxiesSeenByGH().allSatisfy { $0 == "none" }, "PR lookup used a proxy while it was off")
        func terminalGitProxy(_ name: String) -> String {
            let output = URL(fileURLWithPath: environment["ZSHELL_PR_TERMINAL_DIRECTORY"]!).appendingPathComponent(name)
            let script = "printf '%s' \"$(git config --get http.proxy)\" > '\(output.path).tmp' && mv '\(output.path).tmp' '\(output.path)'"
            guard let probe = project.newSession(directory: checkoutPath, commandArguments: ["/bin/sh", "-c", script]) else {
                fatalError("could not open a terminal probe")
            }
            probes.append(probe)
            probe.surface.frame = session.surface.frame
            root.addSubview(probe.surface)
            probe.surface.setSurfaceVisible(true)
            wait("terminal \(name) did not run Git") { FileManager.default.fileExists(atPath: output.path) }
            return try! String(contentsOf: output, encoding: .utf8)
        }
        precondition(terminalGitProxy("off").isEmpty, "terminal Git saw a proxy while it was off")

        guard let item = bar() else { fatalError("Git panel PR bar missing") }
        root.layoutSubtreeIfNeeded()
        precondition(item.frame.height > 0 && item.bounds.contains(item.button.frame), "PR button exceeds the Git panel bar")
        precondition(item.button.isEnabled, "PR button is disabled")
        let checksButton = item.checksButton
        let expectedChecksTitle = String(localized: "Checks: \(String(localized: "Failed"))")
        precondition(checksButton.isEnabled && checksButton.title == expectedChecksTitle, "the checks summary must report failure")
        precondition(checksButton.accessibilityLabel() == expectedChecksTitle, "checks must expose the status to accessibility")
        precondition(window.makeFirstResponder(checksButton) && window.firstResponder === checksButton, "checks must take keyboard focus")
        let space = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49)!
        checksButton.keyDown(with: space)
        precondition(OpenFixture.menu != nil, "Space must open the checks list from keyboard focus")
        OpenFixture.menu = nil
        precondition(checksButton.accessibilityPerformPress(), "the checks list must open through its accessible button")
        guard let checkMenu = OpenFixture.menu, let failedCheck = checkMenu.items.first,
            failedCheck.title.contains("Swift / Build"), failedCheck.title.contains(String(localized: "Failed"))
        else { fatalError("the failed check must appear first with its name and status") }
        for (name, status) in [
            ("Tests", String(localized: "Pending")), ("Review", String(localized: "Neutral")), ("Lint", String(localized: "Skipped")),
        ] {
            precondition(checkMenu.items.contains { $0.title.contains(name) && $0.title.contains(status) }, "the menu must show \(name)")
        }
        select(failedCheck)
        wait("the failed check did not open its run") {
            OpenFixture.url?.absoluteString == "https://github.com/example/base/actions/runs/12/job/34"
        }
        guard let externalCheck = checkMenu.items.first(where: { $0.title.contains("Review") }) else {
            fatalError("missing external check")
        }
        select(externalCheck)
        wait("the external check did not use the selected PR's Checks page") {
            OpenFixture.url?.absoluteString == "https://github.com/example/base/pull/1/checks"
        }
        OpenFixture.url = nil
        panel.setFrameSize(NSSize(width: 100, height: 400))
        root.layoutSubtreeIfNeeded()
        precondition(
            checksButton.imagePosition == .imageOnly && checksButton.accessibilityLabel() == expectedChecksTitle
                && item.bounds.contains(checksButton.frame) && !item.button.frame.intersects(checksButton.frame),
            "the narrow layout must keep both actions available")
        panel.setFrameSize(NSSize(width: 240, height: 400))
        root.layoutSubtreeIfNeeded()
        let title = item.button.title, height = item.frame.height
        let intrinsicHeight = item.intrinsicContentSize.height
        let queryFile = URL(fileURLWithPath: environment["ZSHELL_PR_COUNT_FILE"]!)
        let noiseQueryCount = (try? Data(contentsOf: queryFile).count) ?? 0
        let lock = URL(fileURLWithPath: checkoutPath).appendingPathComponent(".git/index.lock")
        var heightChanges = 0
        let previousHeightChanged = item.onHeightChanged
        item.onHeightChanged = {
            heightChanges += 1; previousHeightChanged?()
        }
        func requireStablePRBar() {
            root.layoutSubtreeIfNeeded()
            precondition(
                !item.isHidden && item.button.title == title && item.button.isEnabled,
                "Git metadata events hid the PR or showed Checking PR")
            precondition(
                item.frame.height == height && item.intrinsicContentSize.height == intrinsicHeight,
                "Git metadata events changed the PR bar height")
            precondition(!checksButton.isHidden && checksButton.title == expectedChecksTitle, "unrelated Git activity changed the checks")
        }
        for _ in 0 ..< 25 {
            try! Data().write(to: lock)
            pump(0.05)
            requireStablePRBar()
            try! FileManager.default.removeItem(at: lock)
            pump(0.05)
            requireStablePRBar()
        }
        let settle = Date().addingTimeInterval(2.5)
        while Date() < settle { pump(0.02); requireStablePRBar() }
        item.onHeightChanged = previousHeightChanged
        precondition(heightChanges == 0, "unrelated Git events invalidated PR bar layout")
        precondition(
            ((try? Data(contentsOf: queryFile).count) ?? 0) == noiseQueryCount,
            "unrelated Git events repeated the GitHub lookup")
        let buttonPoint = NSPoint(x: item.button.frame.midX, y: item.button.frame.midY)
        precondition(item.hitTest(item.convert(buttonPoint, to: item.superview)) === item.button, "PR button is not hit-testable")
        if let path = environment["ZSHELL_PR_TEST_SCREENSHOT"] {
            panel.wantsLayer = true
            panel.effectiveAppearance.performAsCurrentDrawingAppearance {
                panel.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
            }
            if let image = panel.bitmapImageRepForCachingDisplay(in: panel.bounds) {
                panel.cacheDisplay(in: panel.bounds, to: image)
                try! image.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
            }
        }
        item.button.performClick(nil)
        wait("PR click did not open the expected URL") { OpenFixture.url?.absoluteString == "https://github.com/example/base/pull/1" }

        // Proxy on: both the lookup and Git in a newly opened terminal use it.
        AppSettings.shared.gitProxyEnabled = true
        OpenFixture.url = nil
        let checkout = Process()
        checkout.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        checkout.currentDirectoryURL = URL(fileURLWithPath: checkoutPath)
        checkout.arguments = ["checkout", "-qb", "feature/other"]
        try! checkout.run()
        checkout.waitUntilExit()
        precondition(checkout.terminationStatus == 0, "fixture checkout failed")
        select(failedCheck)
        item.button.performClick(nil)
        pump(0.3)
        precondition(OpenFixture.url == nil, "old PR opened after branch switch")
        wait("new branch PR was not displayed") { bar()?.button.title.contains("#2") == true }
        precondition(checksButton.title == String(localized: "No checks"), "a verified commit with no checks must have a distinct state")
        precondition(proxiesSeenByGH().last == GitProxy.defaultAddress, "PR lookup ignored the Git proxy")
        bar()?.button.performClick(nil)
        wait("new branch PR click did not open expected URL") {
            OpenFixture.url?.absoluteString == "https://github.com/example/base/pull/2"
        }
        precondition(terminalGitProxy("on") == GitProxy.defaultAddress, "terminal Git did not use the Git proxy")

        let refreshTitle = String(localized: "Refresh Pull Request Status")
        guard let refresh = item.menu?.items.first(where: { $0.title == refreshTitle }), refresh.isEnabled,
            item.button.menu === item.menu
        else { fatalError("refresh menu item missing") }
        let previousCount = (try? Data(contentsOf: queryFile).count) ?? 0
        let checksError = URL(fileURLWithPath: environment["ZSHELL_PR_CHECKS_ERROR_FILE"]!)
        try! Data().write(to: checksError)
        _ = refresh.target?.perform(refresh.action)
        wait("refresh did not issue another query") { ((try? Data(contentsOf: queryFile).count) ?? 0) > previousCount }
        wait("a checks error must keep the PR and show checks unavailable") {
            checksButton.title == String(localized: "Checks unavailable") && item.button.title.contains("#2")
        }
        OpenFixture.menu = nil
        checksButton.performClick(nil)
        guard let fallback = OpenFixture.menu?.items.first, fallback.title == String(localized: "Open Checks on GitHub")
        else { fatalError("the checks fallback is unavailable") }
        select(fallback)
        wait("the fallback must open the active PR Checks page") {
            OpenFixture.url?.absoluteString == "https://github.com/example/base/pull/2/checks"
        }

        AppSettings.shared.gitProxyEnabled = false
        precondition(terminalGitProxy("off-again").isEmpty, "terminal Git kept the proxy after it was turned off")
        let detached = GitPullRequestBarView()
        detached.update(directory: nil, fontScale: 1)
        pump(0.1)
        precondition(detached.intrinsicContentSize.height == 0 && detached.isHidden, "a folder without a PR context must take no space")
        precondition(QuickTerminalOffscreen.isSafe(), "the fixture must never take focus or appear on a display")
        print(
            "Git panel PR \(CommandLine.arguments[1]): offscreen native checks, narrow layout, keyboard, run/fallback links, stale clicks, PR navigation, refresh and Git proxy passed"
        )
    }
}
