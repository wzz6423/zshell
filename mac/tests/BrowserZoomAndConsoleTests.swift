import AppKit
import WebKit
@testable import zshell

@main
struct BrowserZoomAndConsoleTests {
    private static var checks = 0

    @MainActor static func main() {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        QuickTerminalOffscreen.install()
        var completed = false
        var caught: Error?
        Task { @MainActor in
            do { try await verify() } catch { caught = error }
            completed = true
        }
        let deadline = Date().addingTimeInterval(55)
        while !completed && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        if let caught { fputs("FAIL: \(caught)\n", stderr); exit(1) }
        guard completed else { fputs("FAIL: Browser zoom and console tests timed out.\n", stderr); exit(1) }
        print("PASS: \(checks) browser zoom, console capture, popover, toolbar, and automation checks")
    }

    @MainActor private static func verify() async throws {
        let settings = AppSettings.shared
        settings.preserveTerminalSessions = false
        settings.terminalBackend = .alacritty
        settings.language = .english
        AppLocalization.apply(.english)

        let manager = TerminalManager()
        let secondManager = TerminalManager()
        let testPasteboard = NSPasteboard(name: NSPasteboard.Name("sh.zshell.browser-console-test.\(UUID().uuidString)"))
        defer {
            testPasteboard.releaseGlobally()
            AgentContextDraftController.shared.close(restoreFocus: false)
            manager.projects.forEach { $0.terminateAll() }
            secondManager.projects.forEach { $0.terminateAll() }
            AppLocalization.apply(.english)
        }
        guard let project = manager.selectedProject, let callerID = project.sessions.first?.id,
            let outsideProject = secondManager.selectedProject
        else { throw failure("Missing project fixtures") }

        // 1. AppCommand metadata: browser category, nil defaultShortcut, no trailing ellipsis.
        let newCommands: [(AppCommand, String)] = [
            (.browserZoomIn, "Zoom In"),
            (.browserZoomOut, "Zoom Out"),
            (.browserResetZoom, "Actual Size"),
            (.browserConsole, "Browser Console"),
        ]
        for (command, expectedTitle) in newCommands {
            try check(command.category == .browser, "\(command.rawValue) has .browser category")
            try check(command.defaultShortcut == nil, "\(command.rawValue) has nil defaultShortcut")
            try check(command.title == expectedTitle, "\(command.rawValue) title matches '\(expectedTitle)'")
            try check(!command.title.hasSuffix("…") && !command.title.hasSuffix("..."), "\(command.rawValue) has no trailing ellipsis")
        }

        // 2. Mount BrowserTab in real offscreen window.
        let browser = project.newBrowserTab(initialFocus: .none)
        guard let tab = project.selectedTab, let pane = tab.focusedPane else { throw failure("Missing browser pane") }
        let host = BrowserWebViewContainer(frame: NSRect(x: 0, y: 0, width: 720, height: 460))
        host.manager = manager
        host.mount(browser.webView)
        browser.webView.onFocused = { tab.focusPane(pane.id) }

        let window = NSWindow(
            contentRect: QuickTerminalOffscreen.frame(host.frame),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("main-browser-zoom-console-fixture")
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        try check(window.makeFirstResponder(browser.webView), "BrowserWebView becomes first responder")
        defer {
            AgentContextDraftController.shared.close(restoreFocus: false)
            browser.close()
            host.releaseWebView(browser.webView)
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        try await verifyPageZoom(browser: browser, manager: manager, window: window, settings: settings)
        try await verifyConsoleCapture(browser: browser, window: window)
        try await verifyToolbarAndPopover(
            browser: browser, manager: manager, project: project, pasteboard: testPasteboard, settings: settings)
        try await verifyAutomationRouter(
            browser: browser,
            callerID: callerID,
            firstManager: manager,
            outsideProject: outsideProject
        )
        try verifyTruncationAndPayloadValidation()
        try await verifyZoomAndConsoleAcrossDataStoreRebind()
    }

    @MainActor
    private static func verifyZoomAndConsoleAcrossDataStoreRebind() async throws {
        let browser = BrowserTab(initialFocus: .none)
        defer { browser.close() }
        browser.zoomIn()
        browser.zoomIn()
        browser.zoomIn()
        let expectedZoom = browser.pageZoom
        let originalWebView = browser.webView

        let remoteID = UUID()
        let endpoint = try SSHEndpoint(host: "example.invalid")
        let routing = BrowserRemoteRouting(location: .ssh(endpoint: endpoint, remoteDirectory: "/tmp"), storageID: remoteID)
        browser.bind(projectID: remoteID, routing: routing)
        try check(browser.webView !== originalWebView, "bind recreated WKWebView for new data store")
        try check(abs(browser.pageZoom - expectedZoom) < 0.001, "BrowserTab preserved pageZoom across rebind")
        try check(abs(browser.webView.pageZoom - expectedZoom) < 0.001, "Recreated WKWebView preserved pageZoom across rebind")

        browser.webView.loadHTMLString(
            "<title>Rebound</title><script>console.warn('rebound-warning');</script>",
            baseURL: URL(string: "https://console.fixture.test/rebound")
        )
        try await wait { browser.consoleLog.entries.contains { $0.message.contains("rebound-warning") } }
        try check(browser.consoleLog.warningCount == 1, "Console capture re-registered cleanly after WKWebView recreation")
    }

    @MainActor
    private static func verifyPageZoom(
        browser: BrowserTab,
        manager: TerminalManager,
        window: NSWindow,
        settings: AppSettings
    ) async throws {
        let expectedSteps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1.0, 1.1, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
        try check(BrowserTab.zoomSteps == expectedSteps, "Zoom steps match standard sequence")
        try check(abs(browser.pageZoom - 1.0) < 0.001 && !browser.isZoomed, "Initial page zoom is 1.0")
        try check(browser.canZoomIn && browser.canZoomOut, "Both zoom in and out enabled at 1.0")
        try check(!manager.canResetZoomInSelectedBrowser, "Actual Size disabled at 1.0")

        // Walk up to max and verify clamping.
        for step in expectedSteps where step > 1.0 {
            browser.zoomIn()
            try check(abs(browser.pageZoom - step) < 0.001, "Zoom in reached \(step)")
            try check(abs(browser.webView.pageZoom - step) < 0.001, "WKWebView.pageZoom synced to \(step)")
        }
        try check(!browser.canZoomIn, "canZoomIn is false at 3.0")
        browser.zoomIn()
        try check(abs(browser.pageZoom - 3.0) < 0.001, "Zoom in clamps at 3.0")
        try check(browser.isZoomed && manager.canResetZoomInSelectedBrowser, "Actual Size enabled when zoomed")

        // Reset and walk down to min.
        browser.resetZoom()
        try check(abs(browser.pageZoom - 1.0) < 0.001 && !browser.isZoomed, "Reset returns to 1.0")
        for step in expectedSteps.reversed() where step < 1.0 {
            browser.zoomOut()
            try check(abs(browser.pageZoom - step) < 0.001, "Zoom out reached \(step)")
            try check(abs(browser.webView.pageZoom - step) < 0.001, "WKWebView.pageZoom synced to \(step)")
        }
        try check(!browser.canZoomOut, "canZoomOut is false at 0.5")
        browser.zoomOut()
        try check(abs(browser.pageZoom - 0.5) < 0.001, "Zoom out clamps at 0.5")

        // Verify View -> Browser menu contains all 4 new commands.
        AppMenuController.shared.install()
        AppMenuController.shared.refresh()
        guard let mainMenu = NSApp.mainMenu,
            let browserMenu = AppMenuController.submenu(.browser, in: mainMenu)
        else { throw failure("Missing View -> Browser menu") }
        for cmd in [AppCommand.browserZoomIn, .browserZoomOut, .browserResetZoom, .browserConsole] {
            guard let item = browserMenu.items.first(where: { $0.identifier?.rawValue == cmd.rawValue }) else {
                throw failure("Missing menu item for \(cmd.rawValue)")
            }
            try check(
                item.title == cmd.title && item.keyEquivalent.isEmpty,
                "Menu item \(cmd.rawValue) has expected title and no default shortcut")
        }

        // Verify Command Palette exposes zoom/console commands.
        let paletteIDs = Set(PaletteCommand.browserZoomAndConsoleCommands(for: manager).map(\.id))
        try check(
            paletteIDs.contains(AppCommand.browserZoomIn.rawValue)
                && paletteIDs.contains(AppCommand.browserResetZoom.rawValue)
                && paletteIDs.contains(AppCommand.browserConsole.rawValue),
            "Command Palette exposes zoom and console commands")

        // Verify natural browser keyboard equivalents when unbound and enabled.
        browser.resetZoom()
        try check(window.makeFirstResponder(browser.webView), "Focus browser before keyboard zoom")
        try check(browser.webView.performKeyEquivalent(with: key("=", flags: [.command], keyCode: 24)), "Cmd+= handled")
        try check(abs(browser.pageZoom - 1.1) < 0.001, "Cmd+= zooms in to 1.1")
        try check(
            browser.webView.performKeyEquivalent(with: key("+", charsIgnoringModifiers: "=", flags: [.command, .shift], keyCode: 24)),
            "Cmd+Shift+= (Cmd++) handled")
        try check(abs(browser.pageZoom - 1.25) < 0.001, "Cmd++ zooms in to 1.25")
        try check(browser.webView.performKeyEquivalent(with: key("+", flags: [.command], keyCode: 24)), "Direct Cmd++ handled")
        try check(abs(browser.pageZoom - 1.5) < 0.001, "Direct Cmd++ zooms in to 1.5")
        try check(browser.webView.performKeyEquivalent(with: key("-", flags: [.command], keyCode: 27)), "Cmd+- handled")
        try check(abs(browser.pageZoom - 1.25) < 0.001, "Cmd+- zooms out to 1.25")
        try check(browser.webView.performKeyEquivalent(with: key("0", flags: [.command], keyCode: 29)), "Cmd+0 handled")
        try check(abs(browser.pageZoom - 1.0) < 0.001, "Cmd+0 resets zoom to 1.0")

        // Custom shortcut overrides the default fallback.
        let customZoomIn = CommandShortcut(character: "=", modifiers: [.command, .option])
        try check(settings.setCommandShortcut(customZoomIn, for: .browserZoomIn) == nil, "Custom zoom-in shortcut accepted")
        defer { _ = settings.setCommandShortcut(nil, for: .browserZoomIn) }
        _ = browser.webView.performKeyEquivalent(with: key("=", flags: [.command], keyCode: 24))
        try check(abs(browser.pageZoom - 1.0) < 0.001, "Default Cmd+= ignored when custom shortcut is configured")
        try check(
            browser.webView.performKeyEquivalent(with: key("=", flags: [.command, .option], keyCode: 24)), "Custom zoom-in shortcut handled"
        )
        try check(abs(browser.pageZoom - 1.1) < 0.001, "Custom zoom-in shortcut zoomed to 1.1")
        _ = settings.setCommandShortcut(nil, for: .browserZoomIn)

        // Disabled gate blocks keyboard shortcut and manager action.
        settings.setCommandEnabled(false, for: .browserZoomIn)
        defer { settings.setCommandEnabled(true, for: .browserZoomIn) }
        _ = browser.webView.performKeyEquivalent(with: key("=", flags: [.command], keyCode: 24))
        manager.zoomInSelectedBrowser()
        try check(abs(browser.pageZoom - 1.1) < 0.001, "Disabled browserZoomIn blocks both shortcut and manager")
        settings.setCommandEnabled(true, for: .browserZoomIn)

        browser.resetZoom()
    }

    @MainActor
    private static func verifyConsoleCapture(browser: BrowserTab, window: NSWindow) async throws {
        let html = """
            <!doctype html>
            <html>
            <head><title>Console Fixture</title></head>
            <body>
              <p>Hello console</p>
              <script>
                window.__consoleReturnOk = false;
                const origThisCheck = {
                  tag: "ok",
                  run() {
                    console.log("log-msg", 42);
                    console.info("info-msg");
                    console.warn("warn-msg");
                    console.error("error-msg");
                    console.debug("debug-msg");
                    const cyc = { name: "cycle" };
                    cyc.self = cyc;
                    console.log(cyc);
                    window.__consoleReturnOk = true;
                  }
                };
                origThisCheck.run();
                setTimeout(() => { throw new Error("runtime-boom"); }, 10);
                setTimeout(() => { Promise.reject(new Error("rejected-boom")); }, 20);
              </script>
            </body>
            </html>
            """
        browser.webView.loadHTMLString(html, baseURL: URL(string: "https://console.fixture.test/app"))
        try await wait {
            browser.webView.url?.path == "/app"
                && !browser.webView.isLoading
                && browser.consoleLog.entries.contains { $0.message.contains("runtime-boom") }
                && browser.consoleLog.entries.contains { $0.message.contains("rejected-boom") }
        }

        let entries = browser.consoleLog.entries
        try check(entries.contains { $0.level == .log && $0.message.contains("log-msg 42") }, "Captured console.log")
        try check(entries.contains { $0.level == .info && $0.message.contains("info-msg") }, "Captured console.info")
        try check(entries.contains { $0.level == .warn && $0.message.contains("warn-msg") }, "Captured console.warn")
        try check(entries.contains { $0.level == .error && $0.message.contains("error-msg") }, "Captured console.error")
        try check(entries.contains { $0.level == .debug && $0.message.contains("debug-msg") }, "Captured console.debug")
        try check(entries.contains { $0.message.contains("[Circular]") }, "Circular object safely serialized as [Circular]")
        try check(
            entries.contains { $0.level == .error && $0.message.contains("Error: runtime-boom") },
            "Runtime throw Error captured with message")
        try check(
            entries.contains {
                $0.level == .error && $0.message.contains("Unhandled promise rejection") && $0.message.contains("rejected-boom")
            },
            "Unhandled promise rejection captured")
        try check(browser.consoleLog.errorCount >= 3, "errorCount tracks console.error + throw + rejection")
        try check(browser.consoleLog.warningCount == 1, "warningCount tracks console.warn")

        // Double-injection guard: evaluating the capture script again keeps a single wrapper.
        let countBefore = browser.consoleLog.entries.count
        _ = try await browser.webView.evaluateJavaScript(BrowserConsoleLog.captureScript)
        _ = try await browser.webView.evaluateJavaScript("console.log('single-capture')")
        try await wait { browser.consoleLog.entries.count >= countBefore + 1 }
        try await Task.sleep(for: .milliseconds(80))
        let singleHits = browser.consoleLog.entries.filter { $0.message == "single-capture" }.count
        try check(singleHits == 1, "Capture script guards against double-installation (hits=\(singleHits))")

        // Context menu exposes Browser Console and Add Console Errors to Agent Draft when errors exist.
        let menu = NSMenu()
        let event = NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        browser.webView.willOpenMenu(menu, with: event)
        try check(menu.items.contains { $0.identifier == BrowserWebView.openConsoleIdentifier }, "Context menu includes Browser Console")
        try check(
            menu.items.contains { $0.identifier == BrowserWebView.addConsoleErrorsToAgentDraftIdentifier },
            "Context menu includes Add Console Errors to Agent Draft when errors exist")

        // Navigation auto-clears console log.
        browser.webView.loadHTMLString("<title>Clean Page</title><p>ok</p>", baseURL: URL(string: "https://console.fixture.test/clean"))
        try await wait { browser.webView.url?.path == "/clean" && !browser.webView.isLoading }
        try check(browser.consoleLog.entries.isEmpty && browser.consoleLog.errorCount == 0, "Top-level navigation clears console log")
    }

    @MainActor
    private static func verifyToolbarAndPopover(
        browser: BrowserTab,
        manager: TerminalManager,
        project: Project,
        pasteboard: NSPasteboard,
        settings: AppSettings
    ) async throws {
        let log = browser.consoleLog
        log.clear()
        log.append(level: .log, message: "hello info", source: "https://console.fixture.test/app.js", line: 10, column: 2)
        log.append(level: .warn, message: "deprecated call", source: "https://console.fixture.test/app.js", line: 12, column: 4)
        log.append(level: .error, message: "boom failure", source: "https://console.fixture.test/app.js", line: 14, column: 6)

        // Toolbar AppKit controls: zoom pill and console error badge.
        let toolbar = BrowserToolbarControlsNSView(frame: NSRect(x: 0, y: 0, width: 220, height: 32))
        toolbar.update(browser: browser, manager: manager, onFocused: {})
        try check(toolbar.zoomButton.isHidden, "Zoom pill hidden at 100%")
        try check(toolbar.consoleButton.title.contains("1"), "Console button displays error count badge")
        try check(toolbar.consoleButton.image != nil, "Console button displays distinct icon alongside count")

        browser.zoomIn()
        browser.zoomIn()
        toolbar.refresh()
        try check(!toolbar.zoomButton.isHidden && toolbar.zoomButton.title.contains("125%"), "Zoom pill shows 125%")
        toolbar.zoomButton.performClick(nil)
        try check(abs(browser.pageZoom - 1.0) < 0.001, "Clicking zoom pill resets zoom to 100%")
        toolbar.tearDown()

        // Popover AppKit controller: filtering, Copy, Add to Agent Draft, Clear, localization refresh.
        let popoverController = BrowserConsolePopoverController(browser: browser, manager: manager)
        popoverController.pasteboard = pasteboard
        _ = popoverController.view

        try check(popoverController.visibleEntriesCount == 3, "All filter shows 3 entries")
        popoverController.setFilter(.warnings)
        try check(popoverController.visibleEntriesCount == 1, "Warnings filter shows 1 entry")
        popoverController.setFilter(.errors)
        try check(popoverController.visibleEntriesCount == 1, "Errors filter shows 1 entry")

        // Displayed URL transformation in Markdown formatting.
        let remoteMarkdown = log.formattedMarkdown(
            filter: .errors,
            pageURL: URL(string: "http://127.0.0.1:59999/dashboard"),
            pageTitle: "Remote App",
            displayURL: { url in
                url.port == 59999 ? URL(string: "http://localhost:3000\(url.path)")! : url
            }
        )
        try check(remoteMarkdown.contains("http://localhost:3000/dashboard"), "Markdown uses displayed URL")
        try check(!remoteMarkdown.contains("59999"), "Markdown omits internal forwarding port")

        // Copy filtered entries to isolated test pasteboard.
        try check(popoverController.copyFiltered(), "Copy button writes filtered Markdown")
        let copied = pasteboard.string(forType: .string) ?? ""
        try check(copied.contains("boom failure") && !copied.contains("deprecated call"), "Copy respects active Errors filter")

        // Add to Agent Draft respects disabled gate and appends when enabled.
        project.agentContextDraft.edit("")
        settings.setCommandEnabled(false, for: .agentContextDraft)
        try check(!popoverController.addFilteredToAgentDraft(), "Add to Agent Draft blocked when command disabled")
        settings.setCommandEnabled(true, for: .agentContextDraft)
        try check(popoverController.addFilteredToAgentDraft(), "Add to Agent Draft succeeds when enabled")
        try check(project.agentContextDraft.text.contains("boom failure"), "Draft contains console error message")
        try check(project.agentContextDraft.sources.last?.kind == .browserConsole, "Draft source kind is .browserConsole")

        // AppLocalization.didChange refreshes popover controls immediately without reloading a closed table.
        let reloadsBeforeLocalization = popoverController.tableReloadCount
        AppLocalization.apply(.simplifiedChinese)
        NotificationCenter.default.post(name: AppLocalization.didChange, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        try check(popoverController.copyButton.title == "复制", "Copy button localized to zh-Hans")
        try check(popoverController.clearButton.title == "清空", "Clear button localized to zh-Hans")
        try check(popoverController.addToDraftButton.title == "添加到 Agent 草稿", "Add to Agent Draft localized to zh-Hans")
        try check(popoverController.filterControl.label(forSegment: 2) == "错误", "Errors segment localized to zh-Hans")
        AppLocalization.apply(.english)
        NotificationCenter.default.post(name: AppLocalization.didChange, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        try check(popoverController.copyButton.title == "Copy", "Copy button restored to en")
        try check(
            popoverController.tableReloadCount == reloadsBeforeLocalization,
            "Closed popover skips table reloads on localization changes")

        // Clear resets log and displays empty state.
        popoverController.setFilter(.all)
        popoverController.clearLog()
        try check(log.entries.isEmpty && popoverController.visibleEntriesCount == 0, "Clear empties console log and table")
        try check(popoverController.emptyStateLabel.stringValue == "No console messages", "Empty state label displayed after Clear")

        // Offscreen console bursts must not reload or measure heights while the popover is closed.
        try check(!popoverController.isShown, "Popover starts closed for offscreen reload checks")
        let reloadsBeforeBurst = popoverController.tableReloadCount
        let measurementsBeforeBurst = popoverController.rowHeightMeasurementCount
        for index in 0 ..< BrowserConsoleLog.maximumEntries {
            log.append(
                level: index.isMultiple(of: 3) ? .error : .log,
                message: "burst line 1 (#\(index))\nburst line 2 with wrapping details\nburst line 3"
            )
        }
        try await Task.sleep(for: .milliseconds(30))
        await drainMainQueue()
        try check(
            popoverController.tableReloadCount == reloadsBeforeBurst,
            "Closed popover skips table reloads across 200 incoming multiline entries")
        try check(
            popoverController.rowHeightMeasurementCount == measurementsBeforeBurst,
            "Closed popover skips row height measurements across 200 incoming multiline entries")

        // Reopening syncs all buffered entries.
        popoverController.popoverWillShow(Notification(name: NSPopover.willShowNotification, object: popoverController.popover))
        try check(popoverController.visibleEntriesCount == 200, "popoverWillShow syncs all 200 buffered entries")

        // Row height caching avoids re-measuring unchanged rows and invalidates on column width changes.
        guard let contentColumn = popoverController.tableView.tableColumns.first else {
            throw failure("Missing browser console content column")
        }
        contentColumn.width = 440
        let measurementsBeforeInitialPass = popoverController.rowHeightMeasurementCount
        for row in 0 ..< popoverController.visibleEntriesCount {
            _ = popoverController.tableView(popoverController.tableView, heightOfRow: row)
        }
        let initialMeasurements = popoverController.rowHeightMeasurementCount - measurementsBeforeInitialPass
        try check(initialMeasurements == 200, "Initial height pass measures all 200 rows (got \(initialMeasurements))")

        log.append(level: .warn, message: "incremental multiline entry\nsecond line for measurement")
        popoverController.reloadData()
        try check(popoverController.visibleEntriesCount == 200, "Ring buffer remains capped at 200 after incremental append")
        let measurementsBeforeIncrementalPass = popoverController.rowHeightMeasurementCount
        for row in 0 ..< popoverController.visibleEntriesCount {
            _ = popoverController.tableView(popoverController.tableView, heightOfRow: row)
        }
        let incrementalMeasurements = popoverController.rowHeightMeasurementCount - measurementsBeforeIncrementalPass
        try check(
            incrementalMeasurements <= 1,
            "Appending 1 entry measures at most 1 new row (got \(incrementalMeasurements))")

        contentColumn.width = 240
        let measurementsBeforeWidthChange = popoverController.rowHeightMeasurementCount
        for row in 0 ..< popoverController.visibleEntriesCount {
            _ = popoverController.tableView(popoverController.tableView, heightOfRow: row)
        }
        let widthChangeMeasurements = popoverController.rowHeightMeasurementCount - measurementsBeforeWidthChange
        try check(
            widthChangeMeasurements == 200,
            "Changing column width invalidates row height cache (got \(widthChangeMeasurements))")

        // Showing the popover resumes coalesced live reloads, and closing stops them again.
        if let anchorView = browser.webView.hostContainer, anchorView.window != nil {
            popoverController.popover.animates = false
            defer {
                popoverController.dismiss()
                popoverController.popover.animates = true
            }
            popoverController.popover.show(relativeTo: NSRect(x: 0, y: 0, width: 10, height: 10), of: anchorView, preferredEdge: .minY)
            try await wait { popoverController.isShown }
            let reloadsWhileShown = popoverController.tableReloadCount
            log.append(level: .error, message: "live while open")
            try await wait { popoverController.tableReloadCount > reloadsWhileShown }
            popoverController.dismiss()
            try await wait { !popoverController.isShown }
            let reloadsAfterClose = popoverController.tableReloadCount
            log.append(level: .error, message: "quiet after close")
            try await Task.sleep(for: .milliseconds(30))
            await drainMainQueue()
            try check(
                popoverController.tableReloadCount == reloadsAfterClose,
                "Closing popover stops subsequent background reloads")
        }
    }

    @MainActor
    private static func verifyAutomationRouter(
        browser: BrowserTab,
        callerID: UUID,
        firstManager: TerminalManager,
        outsideProject: Project
    ) async throws {
        let foreignProjectBrowser = firstManager.newProject().newBrowserTab(initialFocus: .none, focus: false)
        let foreignWindowBrowser = outsideProject.newBrowserTab(initialFocus: .none, focus: false)

        func send(_ target: BrowserTab, params: [String: ZshellJSONValue] = [:]) async -> ZshellAutomationResponse {
            var merged = params
            merged["browser_id"] = .string(target.id.uuidString)
            return await ZshellAutomationRouter.route(
                ZshellAutomationRequest(
                    version: 1,
                    id: UUID().uuidString,
                    method: "browser.console",
                    token: "fixture-only",
                    terminalID: callerID.uuidString,
                    params: merged
                ),
                callerTerminalID: callerID
            )
        }

        // Cross-project and cross-window targets must be rejected.
        for foreign in [foreignProjectBrowser, foreignWindowBrowser] {
            let response = await send(foreign)
            try check(!response.ok && response.error?.code == "browser_not_found", "Cross-project/window console read rejected")
        }

        // Invalid parameters rejected cleanly.
        for badParams: [String: ZshellJSONValue] in [
            ["level": .string("fatal")],
            ["limit": .number(0)],
            ["limit": .number(201)],
            ["clear": .string("yes")],
        ] {
            let response = await send(browser, params: badParams)
            try check(!response.ok && response.error?.code == "invalid_params", "Invalid params rejected: \(badParams)")
        }

        let log = browser.consoleLog
        log.clear()
        log.append(level: .log, message: "entry-1")
        log.append(level: .warn, message: "entry-2")
        log.append(level: .error, message: "entry-3")
        log.append(level: .error, message: "entry-4")

        // Level filter + limit returns newest matching entries in chronological order.
        let filtered = await send(browser, params: ["level": .string("error"), "limit": .number(1)])
        guard filtered.ok, let obj = filtered.result?.objectValue,
            let rows = obj["entries"]?.arrayValue
        else { throw failure("Expected ok response for filtered console query") }
        try check(rows.count == 1, "limit=1 returns 1 entry")
        try check(rows[0].objectValue?["message"]?.stringValue == "entry-4", "limit=1 returns newest matching error")
        try check(obj["error_count"]?.intValue == 2, "error_count reports total buffer errors")
        try check(obj["warning_count"]?.intValue == 1, "warning_count reports total buffer warnings")

        // clear: true returns snapshot and clears afterwards.
        let cleared = await send(browser, params: ["clear": .bool(true)])
        try check(cleared.ok && cleared.result?.objectValue?["entries"]?.arrayValue?.count == 4, "clear=true returns prior entries")
        try check(log.entries.isEmpty, "clear=true empties the console buffer afterwards")

        // Protocol frame size guard with 200 heavily-escaped entries.
        log.clear()
        let quoteChunk = String(repeating: "\"\\", count: 1_000)
        for _ in 0 ..< 200 {
            log.append(level: .error, message: quoteChunk)
        }
        let oversized = await send(browser, params: ["limit": .number(200)])
        try check(oversized.ok, "200 heavily-escaped entries stay within local protocol limit")
    }

    @MainActor
    private static func verifyTruncationAndPayloadValidation() throws {
        let log = BrowserConsoleLog()

        // Valid UTF-8 truncation with multi-byte CJK and emoji characters.
        let emojiPayload = String(repeating: "中😀", count: 800)
        log.append(level: .log, message: emojiPayload, source: String(repeating: "漢", count: 300))
        guard let first = log.entries.last else { throw failure("Missing truncated entry") }
        try check(first.message.utf8.count <= BrowserConsoleLog.maximumMessageBytes, "Message capped at 2,048 UTF-8 bytes")
        try check(first.message.hasSuffix("..."), "Truncated message ends with '...'")
        try check((first.source?.utf8.count ?? 0) <= BrowserConsoleLog.maximumSourceBytes, "Source capped at 512 UTF-8 bytes")

        // Strict payload validation rejects invalid types/levels.
        let beforeCount = log.entries.count
        log.ingest(messageBody: ["level": "critical", "message": "bad"])
        log.ingest(messageBody: ["level": "error", "message": 12345])
        log.ingest(messageBody: "not-a-dictionary")
        try check(log.entries.count == beforeCount, "Invalid payloads rejected strictly")

        log.ingest(messageBody: ["level": "warn", "message": "line-check", "line": true, "column": -5])
        try check(log.entries.last?.line == nil && log.entries.last?.column == nil, "Boolean/negative line & column ignored")

        // Ring buffer caps at 200 entries and decrements evicted error/warning counts.
        log.clear()
        log.append(level: .error, message: "evicted-error")
        log.append(level: .warn, message: "evicted-warn")
        for index in 0 ..< 200 {
            log.append(level: .log, message: "item-\(index)")
        }
        try check(log.entries.count == 200, "Ring buffer capped at 200 entries")
        try check(log.droppedCount == 2, "droppedCount records evicted entries")
        try check(log.errorCount == 0 && log.warningCount == 0, "errorCount and warningCount stay accurate after eviction")
        try check(log.entries.first?.message == "item-0", "Oldest entries evicted first")
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        checks += 1
        if !condition { throw failure(message) }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "BrowserZoomAndConsoleTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    @MainActor private static func drainMainQueue() async {
        // Two hops flush Combine receive(on: .main) and any follow-up DispatchQueue.main.async reload.
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }
    }

    @MainActor private static func wait(line: Int = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(6)
        while !condition() {
            guard Date() < deadline else { throw failure("Timed out waiting for browser zoom/console state at line \(line)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor private static func key(
        _ characters: String,
        charsIgnoringModifiers: String? = nil,
        flags: NSEvent.ModifierFlags,
        keyCode: UInt16
    ) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            characters: characters,
            charactersIgnoringModifiers: charsIgnoringModifiers ?? characters,
            isARepeat: false,
            keyCode: keyCode
        )!
    }
}
