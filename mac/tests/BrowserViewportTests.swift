import AppKit
import WebKit
@testable import zshell

@main
struct BrowserViewportTests {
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
        guard completed else { fputs("FAIL: Browser viewport tests timed out.\n", stderr); exit(1) }
        print("PASS: \(checks) browser responsive viewport, framing, popover, localization, and automation checks")
    }

    @MainActor private static func verify() async throws {
        let settings = AppSettings.shared
        settings.preserveTerminalSessions = false
        settings.terminalBackend = .alacritty
        settings.language = .english
        AppLocalization.apply(.english)

        let manager = TerminalManager()
        let secondManager = TerminalManager()
        defer {
            manager.projects.forEach { $0.terminateAll() }
            secondManager.projects.forEach { $0.terminateAll() }
            settings.setCommandEnabled(true, for: .browserViewport)
            AppLocalization.apply(.english)
        }
        guard let project = manager.selectedProject, let callerID = project.sessions.first?.id,
            let outsideProject = secondManager.selectedProject
        else { throw failure("Missing project fixtures") }

        try verifyModelAndMetadata()

        // Host intentionally smaller than tablet/laptop/desktop to exercise centered scrollable framing.
        let browser = project.newBrowserTab(initialFocus: .none)
        guard let tab = project.selectedTab, let pane = tab.focusedPane else { throw failure("Missing browser pane") }
        let host = BrowserWebViewContainer(frame: NSRect(x: 0, y: 0, width: 320, height: 300))
        host.manager = manager
        host.mount(browser.webView)
        browser.webView.onFocused = { tab.focusPane(pane.id) }

        let window = NSWindow(
            contentRect: QuickTerminalOffscreen.frame(host.frame),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("main-browser-viewport-fixture")
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer {
            browser.close()
            host.releaseWebView(browser.webView)
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        // Load responsive test page reporting innerWidth, innerHeight, and active CSS @media bucket.
        let html = """
            <!doctype html>
            <html>
            <head>
              <style>
                #probe::after { content: "desktop"; }
                @media (max-width: 1300px) { #probe::after { content: "laptop"; } }
                @media (max-width: 1024px) { #probe::after { content: "tablet"; } }
                @media (max-width: 480px) { #probe::after { content: "mobile"; } }
                #orient::after { content: "portrait"; }
                @media (orientation: landscape) { #orient::after { content: "landscape"; } }
              </style>
            </head>
            <body>
              <div id="probe"></div>
              <div id="orient"></div>
              <script>
                window.__metrics = () => ({
                  w: window.innerWidth,
                  h: window.innerHeight,
                  media: getComputedStyle(document.querySelector('#probe'), '::after').content.replace(/"/g, ''),
                  orient: getComputedStyle(document.querySelector('#orient'), '::after').content.replace(/"/g, '')
                });
              </script>
            </body>
            </html>
            """
        browser.webView.loadHTMLString(html, baseURL: URL(string: "https://viewport.fixture.test/index"))
        try await wait { browser.webView.url?.path == "/index" && !browser.webView.isLoading }

        try await verifyWebKitPresetsAndRotation(browser: browser, host: host, window: window)
        try await verifyToolbarAndPopover(browser: browser, manager: manager, window: window, settings: settings)
        try await verifyPersistenceAcrossReloadAndRebind(browser: browser, host: host)
        try await verifyAutomationRouter(
            browser: browser,
            callerID: callerID,
            firstManager: manager,
            outsideProject: outsideProject,
            settings: settings
        )
        try verifyCLIArgumentParser()
    }

    @MainActor
    private static func verifyModelAndMetadata() throws {
        // AppCommand metadata.
        try check(AppCommand.browserViewport.category == .browser, "browserViewport in .browser category")
        try check(AppCommand.browserViewport.defaultShortcut == nil, "browserViewport has nil defaultShortcut")
        try check(
            !AppCommand.browserViewport.title.hasSuffix("…") && !AppCommand.browserViewport.title.hasSuffix("..."),
            "browserViewport title has no trailing ellipsis")

        // Bounds validation and clamping.
        try check(BrowserViewportPreset.validatedCustom(width: 240, height: 240) != nil, "Min custom size accepted")
        try check(BrowserViewportPreset.validatedCustom(width: 3_840, height: 2_160) != nil, "Max custom size accepted")
        try check(BrowserViewportPreset.validatedCustom(width: 239, height: 600) == nil, "Width 239 rejected")
        try check(BrowserViewportPreset.validatedCustom(width: 3_841, height: 600) == nil, "Width 3841 rejected")
        try check(BrowserViewportPreset.validatedCustom(width: 600, height: 239) == nil, "Height 239 rejected")
        try check(BrowserViewportPreset.validatedCustom(width: 600, height: 2_161) == nil, "Height 2161 rejected")
        try check(BrowserViewportPreset.parseCustom(widthText: "500.5", heightText: "700") == nil, "Decimal width rejected")
        try check(BrowserViewportPreset.parseCustom(widthText: "-390", heightText: "844") == nil, "Negative width rejected")
        try check(
            BrowserViewportPreset.parseCustom(widthText: " 420 ", heightText: " 780 ") == .custom(width: 420, height: 780),
            "Valid custom parsed")

        let clamped = BrowserViewportState(preset: .custom(width: 50, height: 99_999), isLandscape: false)
        try check(
            clamped.effectiveDimensions?.width == 240 && clamped.effectiveDimensions?.height == 2_160, "Direct init clamps custom size")

        // Serialization round-trips and rejections.
        for state in [
            BrowserViewportState.responsive,
            BrowserViewportState(preset: .mobile, isLandscape: false),
            BrowserViewportState(preset: .mobile, isLandscape: true),
            BrowserViewportState(preset: .tablet, isLandscape: false),
            BrowserViewportState(preset: .laptop, isLandscape: true),
            BrowserViewportState(preset: .desktop, isLandscape: false),
            BrowserViewportState(preset: .custom(width: 640, height: 480), isLandscape: true),
        ] {
            let decoded = BrowserViewportState.deserialize(state.serialized)
            try check(decoded == state, "Round-trip serialization for \(state.serialized)")
        }
        try check(BrowserViewportState.deserialize("responsive:landscape") == nil, "responsive:landscape rejected")
        try check(BrowserViewportState.deserialize("custom:100x500") == nil, "Out-of-range serialized custom rejected")
        try check(BrowserViewportState.deserialize("bogus") == nil, "Unknown serialized preset rejected")
        try check(BrowserViewportPreset.parse(presetName: "custom") == nil, "Named parse rejects bare 'custom'")

        // Responsive ignores landscape and rotation.
        let responsiveLandscape = BrowserViewportState(preset: .responsive, isLandscape: true)
        try check(!responsiveLandscape.isLandscape && responsiveLandscape.effectiveSize == nil, "Responsive clears isLandscape")
        try check(responsiveLandscape.rotated() == .responsive, "Rotating responsive stays responsive")
    }

    @MainActor
    private static func verifyWebKitPresetsAndRotation(
        browser: BrowserTab,
        host: BrowserWebViewContainer,
        window: NSWindow
    ) async throws {
        // Initially responsive fills container bounds with zero scroll view wrapper.
        try check(!host.isFixedViewportActive, "Responsive mode has no scroll canvas")
        try check(browser.webView.superview === host, "Responsive mode keeps webView directly in host")
        try check(browser.webView.hostContainer === host, "hostContainer points to host")
        host.layoutSubtreeIfNeeded()
        try check(browser.webView.bounds.size == host.bounds.size, "Responsive mode fills host bounds")

        // Check all 4 fixed presets inside smaller 320x300 host container.
        let cases: [(BrowserViewportPreset, Int, Int, String, String)] = [
            (.mobile, 390, 844, "mobile", "portrait"),
            (.tablet, 768, 1_024, "tablet", "portrait"),
            (.laptop, 1_280, 800, "laptop", "landscape"),
            (.desktop, 1_440, 900, "desktop", "landscape"),
        ]
        for (preset, expectedW, expectedH, expectedMedia, expectedOrient) in cases {
            browser.setViewport(preset, landscape: false)
            try await Task.sleep(for: .milliseconds(60))
            host.layoutSubtreeIfNeeded()
            try check(host.isFixedViewportActive, "Scroll canvas active for \(preset.name)")
            try check(browser.webView.hostContainer === host, "hostContainer preserved in fixed mode for \(preset.name)")
            try check(
                browser.webView.frame.size == CGSize(width: expectedW, height: expectedH),
                "\(preset.name) webView frame is \(expectedW)x\(expectedH)")
            guard let scrollView = browser.webView.enclosingScrollView,
                let canvas = scrollView.documentView
            else { throw failure("Missing enclosing scroll view for \(preset.name)") }
            try check(
                canvas.frame.width >= CGFloat(expectedW) && canvas.frame.height >= CGFloat(expectedH),
                "Scrollable canvas covers \(preset.name) frame inside narrow host")

            let metrics = try await readMetrics(in: browser.webView)
            try check(metrics.w == expectedW && metrics.h == expectedH, "\(preset.name) innerWidth/innerHeight = \(metrics.w)x\(metrics.h)")
            try check(metrics.media == expectedMedia, "\(preset.name) CSS @media = \(metrics.media) (expected \(expectedMedia))")
            try check(metrics.orient == expectedOrient, "\(preset.name) orientation = \(metrics.orient) (expected \(expectedOrient))")
        }

        // Rotate mobile portrait -> landscape swaps W/H and updates WebKit metrics.
        browser.setViewport(.mobile, landscape: false)
        try await Task.sleep(for: .milliseconds(40))
        browser.rotateViewport()
        try await Task.sleep(for: .milliseconds(60))
        let rotatedMetrics = try await readMetrics(in: browser.webView)
        try check(rotatedMetrics.w == 844 && rotatedMetrics.h == 390, "Rotated mobile innerWidth/innerHeight = 844x390")
        try check(rotatedMetrics.orient == "landscape", "Rotated mobile CSS orientation = landscape")

        // Wide host centers fixed viewport frame horizontally.
        host.setFrameSize(NSSize(width: 1_200, height: 600))
        host.layoutSubtreeIfNeeded()
        let expectedOriginX = floor((1_200 - 844) / 2.0)
        try check(browser.webView.frame.origin.x == expectedOriginX, "Fixed viewport centered horizontally in wide host")

        // Zoom + fixed viewport keeps native WKWebView frame dimensions unchanged.
        browser.zoomIn()
        browser.zoomIn()
        try check(browser.webView.frame.size == CGSize(width: 844, height: 390), "Zoom preserves fixed WKWebView frame size")
        try check(abs(browser.webView.pageZoom - 1.25) < 0.001, "Zoom applies cleanly alongside fixed viewport")
        browser.resetZoom()

        // Reset restores responsive mode filling full host bounds.
        host.setFrameSize(NSSize(width: 320, height: 300))
        browser.resetViewport()
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()
        try check(!host.isFixedViewportActive, "Reset removes scroll canvas")
        try check(browser.webView.superview === host, "Reset reparents webView directly in host")
        try check(browser.webView.bounds.size == host.bounds.size, "Reset fills host bounds")
        let resetMetrics = try await readMetrics(in: browser.webView)
        try check(resetMetrics.w == 320 && resetMetrics.h == 300, "Reset innerWidth/innerHeight matches host 320x300")
        _ = window
    }

    @MainActor
    private static func verifyToolbarAndPopover(
        browser: BrowserTab,
        manager: TerminalManager,
        window: NSWindow,
        settings: AppSettings
    ) async throws {
        // Verify View -> Browser menu contains Responsive Viewport.
        AppMenuController.shared.install()
        AppMenuController.shared.refresh()
        guard let mainMenu = NSApp.mainMenu,
            let browserMenu = AppMenuController.submenu(.browser, in: mainMenu),
            let menuItem = browserMenu.items.first(where: { $0.identifier?.rawValue == AppCommand.browserViewport.rawValue })
        else { throw failure("Missing View -> Browser -> Responsive Viewport menu item") }
        try check(
            menuItem.title == "Responsive Viewport" && menuItem.keyEquivalent.isEmpty, "Menu item title and empty default shortcut verified"
        )

        let paletteIDs = Set(PaletteCommand.browserZoomAndConsoleCommands(for: manager).map(\.id))
        try check(paletteIDs.contains(AppCommand.browserViewport.rawValue), "Command palette exposes browserViewport")

        // Toolbar pill displays icon in responsive mode and dimensions when fixed.
        let toolbar = BrowserToolbarControlsNSView(frame: NSRect(x: 0, y: 0, width: 280, height: 32))
        toolbar.update(browser: browser, manager: manager, onFocused: {})
        try check(toolbar.viewportButton.title.isEmpty, "Responsive mode pill is icon-only")

        let popover = BrowserViewportPopoverController(browser: browser)
        _ = popover.view
        try check(!popover.rotateButton.isEnabled, "Rotate disabled in responsive mode")
        try check(!popover.resetButton.isEnabled, "Reset disabled in responsive mode")

        // Select Mobile via preset row button.
        popover.presetButtons[.mobile]?.performClick(nil)
        try await Task.sleep(for: .milliseconds(30))
        toolbar.refresh()
        try check(toolbar.viewportButton.title.contains("390×844"), "Toolbar pill shows 390×844 in Mobile mode")
        try check(popover.rotateButton.isEnabled && popover.resetButton.isEnabled, "Rotate and Reset enabled in fixed mode")

        // Rotate via popover button.
        popover.rotateButton.performClick(nil)
        try await Task.sleep(for: .milliseconds(30))
        toolbar.refresh()
        try check(toolbar.viewportButton.title.contains("844×390"), "Rotate updates pill to 844×390")

        // Custom validation rejects out-of-range dimensions and accepts valid ones.
        popover.widthField.stringValue = "100"
        popover.heightField.stringValue = "600"
        try check(!popover.applyCustomSize(), "Out-of-range custom size rejected by popover")
        try check(!popover.validationLabel.isHidden, "Validation feedback shown for invalid custom size")

        popover.widthField.stringValue = "1024"
        popover.heightField.stringValue = "640"
        try check(popover.applyCustomSize(), "Valid custom size accepted by popover")
        try check(popover.validationLabel.isHidden, "Validation feedback hidden after valid apply")
        try check(browser.viewportState == BrowserViewportState(preset: .custom(width: 1_024, height: 640)), "Custom state applied")

        // Live AppLocalization.didChange refresh.
        AppLocalization.apply(.simplifiedChinese)
        NotificationCenter.default.post(name: AppLocalization.didChange, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        try check(popover.rotateButton.title == "旋转", "Rotate button localized to zh-Hans")
        try check(popover.resetButton.title == "重置为响应式", "Reset button localized to zh-Hans")
        try check(popover.applyButton.title == "应用", "Apply button localized to zh-Hans")
        try check(popover.validationLabel.stringValue.contains("240–3840"), "Validation text localized to zh-Hans")
        AppLocalization.apply(.english)
        NotificationCenter.default.post(name: AppLocalization.didChange, object: nil)
        try await Task.sleep(for: .milliseconds(30))
        try check(popover.rotateButton.title == "Rotate", "Rotate button restored to en")
        try check(popover.resetButton.title == "Reset to Responsive", "Reset button restored to en")

        // Disabled command gate blocks UI mutations and disables button.
        settings.setCommandEnabled(false, for: .browserViewport)
        try await Task.sleep(for: .milliseconds(20))
        toolbar.refresh()
        try check(!toolbar.viewportButton.isEnabled, "Toolbar viewport button disabled when command disabled")
        browser.setViewport(.desktop)
        try check(browser.viewportState.preset == .custom(width: 1_024, height: 640), "Disabled gate blocks setViewport")
        settings.setCommandEnabled(true, for: .browserViewport)
        try await Task.sleep(for: .milliseconds(30))
        try check(popover.resetButton.isEnabled, "Reset button re-enabled after enabling command")

        popover.resetButton.performClick(nil)
        try await Task.sleep(for: .milliseconds(30))
        try check(browser.viewportState == .responsive, "Reset button returns to responsive")
        toolbar.tearDown()
        _ = window
    }

    @MainActor
    private static func verifyPersistenceAcrossReloadAndRebind(
        browser: BrowserTab,
        host: BrowserWebViewContainer
    ) async throws {
        browser.setViewport(.tablet, landscape: true)
        try await Task.sleep(for: .milliseconds(40))
        let expected = browser.viewportState
        try check(expected.serialized == "tablet:landscape", "Serialized state matches tablet:landscape")

        // Reload preserves viewport.
        browser.webView.loadHTMLString("<title>Reloaded</title><p>ok</p>", baseURL: URL(string: "https://viewport.fixture.test/reloaded"))
        try await wait { browser.webView.url?.path == "/reloaded" && !browser.webView.isLoading }
        try check(browser.viewportState == expected, "Viewport state preserved across reload")

        // Data-store recreation preserves viewport state on both BrowserTab and recreated WKWebView.
        let originalWebView = browser.webView
        let remoteID = UUID()
        let endpoint = try SSHEndpoint(host: "example.invalid")
        let routing = BrowserRemoteRouting(location: .ssh(endpoint: endpoint, remoteDirectory: "/tmp"), storageID: remoteID)
        browser.bind(projectID: remoteID, routing: routing)
        host.mount(browser.webView)
        try await Task.sleep(for: .milliseconds(40))
        host.layoutSubtreeIfNeeded()
        try check(browser.webView !== originalWebView, "bind recreated WKWebView")
        try check(browser.viewportState == expected, "BrowserTab preserved viewportState across rebind")
        try check(browser.webView.frame.size == CGSize(width: 1_024, height: 768), "Recreated WKWebView preserved landscape tablet frame")

        // Restoring serialized state works cleanly.
        browser.restoreViewportState(from: "custom:500x700:landscape")
        try check(
            browser.viewportState.effectiveDimensions?.width == 700 && browser.viewportState.effectiveDimensions?.height == 500,
            "restoreViewportState restores serialized custom state")
        browser.resetViewport()
    }

    @MainActor
    private static func verifyAutomationRouter(
        browser: BrowserTab,
        callerID: UUID,
        firstManager: TerminalManager,
        outsideProject: Project,
        settings: AppSettings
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
                    method: "browser.viewport",
                    token: "fixture-only",
                    terminalID: callerID.uuidString,
                    params: merged
                ),
                callerTerminalID: callerID
            )
        }

        // Cross-project and cross-window targets rejected.
        for foreign in [foreignProjectBrowser, foreignWindowBrowser] {
            let response = await send(foreign)
            try check(!response.ok && response.error?.code == "browser_not_found", "Cross-project/window viewport rejected")
        }

        // Disabled command gate rejected.
        settings.setCommandEnabled(false, for: .browserViewport)
        let disabledResponse = await send(browser)
        try check(!disabledResponse.ok && disabledResponse.error?.code == "command_disabled", "Disabled browserViewport blocks RPC")
        settings.setCommandEnabled(true, for: .browserViewport)

        // Read-only query returns current state without mutating.
        let initial = await send(browser)
        try check(
            initial.ok && initial.result?.objectValue?["preset"]?.stringValue == "responsive",
            "Read-only query returns responsive")

        // Invalid and conflicting parameters rejected.
        for badParams: [String: ZshellJSONValue] in [
            ["reset": .bool(true), "preset": .string("mobile")],
            ["reset": .bool(true), "width": .number(500), "height": .number(500)],
            ["reset": .bool(true), "rotate": .bool(true)],
            ["width": .number(500)],
            ["height": .number(500)],
            ["preset": .string("mobile"), "width": .number(500), "height": .number(500)],
            ["preset": .string("responsive"), "rotate": .bool(true)],
            ["preset": .string("ultrawide")],
            ["width": .number(239), "height": .number(600)],
            ["width": .number(3_841), "height": .number(600)],
            ["width": .number(600), "height": .number(239)],
            ["width": .number(600), "height": .number(2_161)],
            ["rotate": .bool(true)], // Cannot rotate responsive.
        ] {
            let response = await send(browser, params: badParams)
            try check(!response.ok && response.error?.code == "invalid_params", "Rejected invalid params: \(badParams)")
        }

        // Valid preset, rotate, custom, and reset transitions.
        let mobile = await send(browser, params: ["preset": .string("mobile")])
        try check(
            mobile.ok && mobile.result?.objectValue?["width"]?.intValue == 390
                && mobile.result?.objectValue?["height"]?.intValue == 844,
            "RPC sets mobile 390x844")

        let rotated = await send(browser, params: ["rotate": .bool(true)])
        try check(
            rotated.ok && rotated.result?.objectValue?["width"]?.intValue == 844
                && rotated.result?.objectValue?["height"]?.intValue == 390
                && rotated.result?.objectValue?["is_landscape"]?.boolValue == true,
            "RPC rotates mobile to 844x390")

        let custom = await send(browser, params: ["width": .number(960), "height": .number(640)])
        try check(
            custom.ok && custom.result?.objectValue?["preset"]?.stringValue == "custom"
                && custom.result?.objectValue?["width"]?.intValue == 960
                && custom.result?.objectValue?["height"]?.intValue == 640,
            "RPC sets custom 960x640")

        let reset = await send(browser, params: ["reset": .bool(true)])
        try check(
            reset.ok && reset.result?.objectValue?["mode"]?.stringValue == "responsive"
                && reset.result?.objectValue?["is_landscape"]?.boolValue == false,
            "RPC resets to responsive")
    }

    @MainActor
    private static func verifyCLIArgumentParser() throws {
        // Help output includes viewport documentation.
        let executable = ProcessInfo.processInfo.environment["ZSHELL_TEST_EXECUTABLE"] ?? ""
        if !executable.isEmpty {
            let help = try runCLI(executable, args: ["+browser", "--help"])
            try check(help.status == 0 && help.stdout.contains("zshell +browser viewport"), "+browser --help lists viewport")

            for badArgs in [
                ["+browser", "viewport", "--reset", "--preset", "mobile"],
                ["+browser", "viewport", "--reset", "--rotate"],
                ["+browser", "viewport", "--width", "500"],
                ["+browser", "viewport", "--height", "500"],
                ["+browser", "viewport", "--preset", "mobile", "--width", "500", "--height", "500"],
                ["+browser", "viewport", "--preset", "responsive", "--rotate"],
                ["+browser", "viewport", "--preset", "custom"],
                ["+browser", "viewport", "--width", "200", "--height", "500"],
                ["+browser", "viewport", "--width", "500", "--height", "3000"],
            ] {
                let result = try runCLI(executable, args: badArgs)
                try check(result.status != 0, "CLI rejects invalid args: \(badArgs.joined(separator: " "))")
            }
        }
    }

    private static func runCLI(_ executable: String, args: [String]) throws -> (status: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        try process.run()
        process.waitUntilExit()
        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }

    @MainActor
    private static func readMetrics(in webView: WKWebView) async throws -> (w: Int, h: Int, media: String, orient: String) {
        let raw = try await webView.evaluateJavaScript("window.__metrics()")
        guard let dict = raw as? [String: Any],
            let w = (dict["w"] as? NSNumber)?.intValue,
            let h = (dict["h"] as? NSNumber)?.intValue,
            let media = dict["media"] as? String,
            let orient = dict["orient"] as? String
        else { throw failure("Invalid metrics payload: \(String(describing: raw))") }
        return (w, h, media, orient)
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        checks += 1
        if !condition { throw failure(message) }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "BrowserViewportTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    @MainActor private static func wait(line: Int = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(6)
        while !condition() {
            guard Date() < deadline else { throw failure("Timed out waiting for browser viewport state at line \(line)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
