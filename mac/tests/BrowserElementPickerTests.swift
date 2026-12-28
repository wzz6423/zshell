import AppKit
import WebKit
@testable import zshell

@main
struct BrowserElementPickerTests {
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
        guard completed else { fputs("FAIL: Browser element picker tests timed out.\n", stderr); exit(1) }
        print("PASS: \(checks) browser element picker, selection draft, and Web Inspector checks")
    }

    @MainActor private static func verify() async throws {
        try verifyFormattingAndBounds()
        try verifyDraftSourceLabelsAndLocalization()

        let settings = AppSettings.shared
        settings.preserveTerminalSessions = false
        settings.language = .english
        AppLocalization.apply(.english)

        let manager = TerminalManager()
        defer {
            AgentContextDraftController.shared.close(restoreFocus: false)
            manager.projects.forEach { $0.terminateAll() }
            AppLocalization.apply(.english)
        }
        guard let project = manager.selectedProject else { throw failure("Missing project") }
        let blankBrowser = project.newBrowserTab(initialFocus: .none)
        guard let tab = project.selectedTab, let pane = tab.focusedPane else { throw failure("Missing browser pane") }

        // 1. WebKit Web Inspector enabled by default on newly created BrowserTab webViews.
        try check(
            blankBrowser.webView.configuration.preferences.value(forKey: "developerExtrasEnabled") as? Bool == true,
            "developerExtrasEnabled is enabled on BrowserTab webView")
        try check(blankBrowser.webView.isInspectable, "isInspectable is enabled on BrowserTab webView")

        let host = BrowserWebViewContainer(frame: NSRect(x: 0, y: 0, width: 640, height: 420))
        host.manager = manager
        host.mount(blankBrowser.webView)
        blankBrowser.webView.onFocused = { tab.focusPane(pane.id) }

        let window = NSWindow(
            contentRect: QuickTerminalOffscreen.frame(host.frame),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("main-browser-picker-fixture")
        window.isReleasedWhenClosed = false
        window.contentView = host
        manager.attach(to: window)
        window.orderFront(nil)
        defer {
            AgentContextDraftController.shared.close(restoreFocus: false)
            blankBrowser.close()
            host.releaseWebView(blankBrowser.webView)
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()

        // 2. Blank page cannot activate picker or show picker in context menu / palette.
        try check(
            AppCommand.browserPickElementForAgentDraft.category == .browser
                && AppCommand.browserPickElementForAgentDraft.defaultShortcut == nil
                && AppCommand.browserPickElementForAgentDraft.title == "Pick Element for Agent Draft"
                && !AppCommand.browserPickElementForAgentDraft.title.hasSuffix("…"),
            "AppCommand metadata and title follow conventions with no shortcut collisions")
        try check(!manager.canPickBrowserElementForAgentDraft, "Blank browser disables element picker")
        try check(
            PaletteCommand.browserElementPickerCommands(for: manager).isEmpty,
            "Blank browser omits element picker from Command Palette")

        let blankMenu = NSMenu()
        let rightClickEvent = NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        blankBrowser.webView.willOpenMenu(blankMenu, with: rightClickEvent)
        try check(
            !blankMenu.items.contains { $0.identifier == BrowserWebView.pickElementForAgentDraftIdentifier },
            "Blank browser context menu omits element picker")

        // 3. Load real local HTML and verify live picker hover, click interception, extraction & cleanup.
        let html = """
            <!doctype html>
            <html>
            <head>
              <title>Zshell Picker Fixture</title>
              <style>
                body { margin: 0; padding: 24px; font-family: -apple-system, sans-serif; }
                #save-btn {
                  display: inline-flex;
                  align-items: center;
                  gap: 6px;
                  width: 120px;
                  height: 36px;
                  padding: 8px 16px;
                  border: 1px solid rgb(31, 111, 235);
                  border-radius: 6px;
                  background-color: rgb(31, 111, 235);
                  color: rgb(255, 255, 255);
                  font-size: 14px;
                  font-weight: 600;
                  box-sizing: border-box;
                }
              </style>
            </head>
            <body>
              <p id="copy-text">Selected browser context 中文😀 line</p>
              <button id="save-btn" class="primary action" type="submit" role="button" aria-label="Save changes" name="save">
                Save changes<script>window.__inlineNoise = 1;</script><style>.x{color:red}</style>
              </button>
              <script>
                window.__clicked = 0;
                window.__mousedown = 0;
                const btn = document.getElementById("save-btn");
                btn.addEventListener("mousedown", () => { window.__mousedown += 1; });
                btn.addEventListener("click", () => { window.__clicked += 1; });
              </script>
            </body>
            </html>
            """
        blankBrowser.webView.loadHTMLString(html, baseURL: URL(string: "https://fixture.test/settings"))
        try await wait { blankBrowser.webView.url?.path == "/settings" && !blankBrowser.webView.isLoading }

        try check(manager.canPickBrowserElementForAgentDraft, "Loaded browser enables element picker")
        let palette = PaletteCommand.browserElementPickerCommands(for: manager)
        try check(
            palette.count == 1 && palette[0].appCommand == .browserPickElementForAgentDraft,
            "Loaded browser exposes element picker in Command Palette")

        // Verify View -> Browser menu contains Pick Element for Agent Draft.
        AppMenuController.shared.install()
        AppMenuController.shared.refresh()
        guard let mainMenu = NSApp.mainMenu,
            let browserMenu = AppMenuController.submenu(.browser, in: mainMenu),
            let pickMenuItem = browserMenu.items.first(where: {
                $0.identifier?.rawValue == AppCommand.browserPickElementForAgentDraft.rawValue
            })
        else { throw failure("Pick Element for Agent Draft missing from View -> Browser menu") }
        try check(
            pickMenuItem.title == AppCommand.browserPickElementForAgentDraft.title && pickMenuItem.keyEquivalent.isEmpty,
            "View -> Browser menu installs Pick Element for Agent Draft unbound by default")

        let picker = blankBrowser.webView.elementPicker
        let clipboardBefore = NSPasteboard.general.changeCount

        manager.toggleBrowserElementPickerForAgentDraft()
        try check(picker.isActive && picker.bar.superview === host, "Activating picker mounts AppKit banner")
        try await wait { await hasOverlay(in: blankBrowser.webView) }

        // Verify zero page global pollution in WKContentWorld.page.
        let pageGlobalType = try await blankBrowser.webView.evaluateJavaScript("typeof window.__zshellElementPicker") as? String
        try check(pageGlobalType == "undefined", "Picker script stays isolated in WKContentWorld.defaultClient")

        // Verify AppKit banner layout at wide, medium, and narrow pane widths and stacking with Find bar.
        for width in [CGFloat(640), 240, 160] {
            host.setFrameSize(NSSize(width: width, height: 420))
            host.layoutSubtreeIfNeeded()
            picker.bar.layoutSubtreeIfNeeded()
            try check(
                picker.bar.pill.frame.maxX <= picker.bar.bounds.width
                    && picker.bar.cancelButton.frame.maxX <= picker.bar.pill.bounds.width
                    && picker.bar.label.frame.maxX <= picker.bar.cancelButton.frame.minX,
                "Picker banner layout stays non-overlapping at width \(Int(width))")
        }
        host.setFrameSize(NSSize(width: 640, height: 420))
        host.layoutSubtreeIfNeeded()

        blankBrowser.performFindAction(.show)
        host.layoutSubtreeIfNeeded()
        try check(
            blankBrowser.webView.pageFind.bar.superview === host
                && picker.bar.superview === host
                && picker.bar.frame.minY == blankBrowser.webView.pageFind.bar.frame.maxY,
            "Picker banner stacks cleanly below Find bar")
        blankBrowser.performFindAction(.hide)
        host.layoutSubtreeIfNeeded()

        // Verify live localization refresh of open banner.
        AppLocalization.apply(.simplifiedChinese)
        try await Task.sleep(for: .milliseconds(50))
        try check(
            picker.bar.label.stringValue == "点击页面元素以添加到 Agent 草稿" && picker.bar.cancelButton.title == "取消",
            "Picker banner refreshes localized labels on AppLocalization.didChange")
        AppLocalization.apply(.english)
        try await Task.sleep(for: .milliseconds(50))
        try check(
            picker.bar.label.stringValue == "Click an element to add to Agent Draft" && picker.bar.cancelButton.title == "Cancel",
            "Picker banner restores English labels")

        // Hover and click the button inside the real WKWebView.
        _ = try await blankBrowser.webView.evaluateJavaScript(
            """
            (() => {
              const btn = document.getElementById("save-btn");
              const r = btn.getBoundingClientRect();
              const x = r.left + r.width / 2;
              const y = r.top + r.height / 2;
              btn.dispatchEvent(new MouseEvent("mousemove", { bubbles: true, cancelable: true, clientX: x, clientY: y }));
              btn.dispatchEvent(new MouseEvent("mousedown", { bubbles: true, cancelable: true, button: 0, clientX: x, clientY: y }));
              btn.dispatchEvent(new MouseEvent("mouseup", { bubbles: true, cancelable: true, button: 0, clientX: x, clientY: y }));
              btn.dispatchEvent(new MouseEvent("click", { bubbles: true, cancelable: true, button: 0, clientX: x, clientY: y }));
            })()
            """)
        try await wait { !picker.isActive && !project.agentContextDraft.text.isEmpty }
        try await wait { !(await hasOverlay(in: blankBrowser.webView)) }

        let clickedCount = try await blankBrowser.webView.evaluateJavaScript("window.__clicked") as? Int ?? -1
        let mousedownCount = try await blankBrowser.webView.evaluateJavaScript("window.__mousedown") as? Int ?? -1
        try check(clickedCount == 0 && mousedownCount == 0, "Picker click intercepted without triggering page click/mousedown handlers")
        try check(picker.bar.superview == nil, "Picker banner removed after element pick")
        try check(NSPasteboard.general.changeCount == clipboardBefore, "Picking an element leaves clipboard untouched")

        let draftText = project.agentContextDraft.text
        try check(draftText.contains("### Browser Element"), "Draft contains Browser Element heading")
        try check(draftText.contains("Zshell Picker Fixture — https://fixture.test/settings"), "Draft includes page title and URL")
        try check(draftText.contains("`#save-btn`"), "Draft includes unique CSS selector")
        try check(draftText.contains("aria-label: `Save changes`"), "Draft includes ARIA label")
        try check(draftText.contains("width=120, height=36"), "Draft includes element bounding box")
        try check(draftText.contains("background-color: rgb(31, 111, 235)"), "Draft includes computed background color")
        try check(draftText.contains("Save changes"), "Draft includes visible element text")
        try check(!draftText.contains("__inlineNoise") && !draftText.contains(".x{color:red}"), "HTML snippet strips script/style noise")
        try check(
            project.agentContextDraft.sources.count == 1
                && project.agentContextDraft.sources[0].kind == .browserElement
                && project.agentContextDraft.sources[0].label.hasPrefix("Browser Element · #save-btn"),
            "Draft records .browserElement source")
        AgentContextDraftController.shared.close(restoreFocus: false)

        // 4. Re-activate and cancel via JS Escape keydown -> overlay completely removed.
        manager.toggleBrowserElementPickerForAgentDraft()
        try await wait {
            guard picker.isActive else { return false }
            return await hasOverlay(in: blankBrowser.webView)
        }
        _ = try await blankBrowser.webView.evaluateJavaScript(
            "window.dispatchEvent(new KeyboardEvent('keydown', { key: 'Escape', bubbles: true, cancelable: true }))"
        )
        try await wait {
            guard !picker.isActive && picker.bar.superview == nil else { return false }
            return !(await hasOverlay(in: blankBrowser.webView))
        }

        // 5. Re-activate and cancel via AppKit Escape key event -> overlay completely removed.
        manager.toggleBrowserElementPickerForAgentDraft()
        try await wait {
            guard picker.isActive else { return false }
            return await hasOverlay(in: blankBrowser.webView)
        }
        let escapeEvent = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
            isARepeat: false, keyCode: 53)!
        try check(picker.handleKeyEquivalent(escapeEvent), "AppKit Escape cancels active picker")
        try await wait {
            guard !picker.isActive && picker.bar.superview == nil else { return false }
            return !(await hasOverlay(in: blankBrowser.webView))
        }

        // 6. Custom shortcut toggles picker; disabling command dismisses active picker.
        let customShortcut = CommandShortcut(character: "k", modifiers: [.command, .shift, .option])
        try check(
            settings.setCommandShortcut(customShortcut, for: .browserPickElementForAgentDraft) == nil, "Custom picker shortcut accepted")
        defer { _ = settings.setCommandShortcut(nil, for: .browserPickElementForAgentDraft) }
        let customEvent = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.command, .shift, .option],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "k", charactersIgnoringModifiers: "k", isARepeat: false, keyCode: 40)!
        try check(picker.handleKeyEquivalent(customEvent) && picker.isActive, "Custom shortcut activates picker")
        settings.setCommandEnabled(false, for: .browserPickElementForAgentDraft)
        try await wait { !picker.isActive && picker.bar.superview == nil }
        try check(!manager.canPickBrowserElementForAgentDraft, "Disabled picker command disables availability")
        settings.setCommandEnabled(true, for: .browserPickElementForAgentDraft)
        settings.setCommandEnabled(false, for: .agentContextDraft)
        try check(!manager.canPickBrowserElementForAgentDraft, "Disabling Agent Context Draft disables element picker")
        settings.setCommandEnabled(true, for: .agentContextDraft)

        // 7. Browser text selection context menu -> Add Selection to Agent Draft + stale invalidation.
        _ = try await blankBrowser.webView.evaluateJavaScript(
            """
            (() => {
              const p = document.getElementById("copy-text");
              const range = document.createRange();
              range.selectNodeContents(p);
              const sel = window.getSelection();
              sel.removeAllRanges();
              sel.addRange(range);
              p.dispatchEvent(new MouseEvent("contextmenu", { bubbles: true, cancelable: true }));
            })()
            """)
        try await wait { blankBrowser.webView.contextMenuSelection != nil }

        let contextMenu = NSMenu()
        blankBrowser.webView.willOpenMenu(contextMenu, with: rightClickEvent)
        guard
            let addSelectionItem = contextMenu.items.first(where: {
                $0.identifier == BrowserWebView.addSelectionToAgentDraftIdentifier
            })
        else { throw failure("Add Selection to Agent Draft missing from browser context menu") }
        let pickContextItem = contextMenu.items.first(where: {
            $0.identifier == BrowserWebView.pickElementForAgentDraftIdentifier
        })
        try check(pickContextItem != nil && pickContextItem?.isEnabled == true, "Context menu includes Pick Element for Agent Draft")
        try check(
            addSelectionItem.isEnabled && addSelectionItem.title == "Add Selection to Agent Draft",
            "Context menu enables Add Selection to Agent Draft when text is selected")
        try check(
            NSApp.sendAction(addSelectionItem.action!, to: addSelectionItem.target, from: addSelectionItem),
            "Add Selection to Agent Draft dispatches cleanly")
        try check(
            project.agentContextDraft.sources.count == 2
                && project.agentContextDraft.sources[1].kind == .browserSelection
                && project.agentContextDraft.text.contains("### Browser Selection")
                && project.agentContextDraft.text.contains("Selected browser context 中文😀 line"),
            "Browser selection appends formatted entry with .browserSelection source")
        AgentContextDraftController.shared.close(restoreFocus: false)

        // Keep a stale selection menu item, navigate, and confirm both navigation dismisses picker and stale item is rejected.
        let staleMenu = NSMenu()
        blankBrowser.webView.willOpenMenu(staleMenu, with: rightClickEvent)
        let staleSelectionItem = staleMenu.items.first { $0.identifier == BrowserWebView.addSelectionToAgentDraftIdentifier }!
        let draftBeforeNav = project.agentContextDraft.text

        manager.toggleBrowserElementPickerForAgentDraft()
        try await wait { picker.isActive }
        blankBrowser.webView.loadHTMLString("<p>Next Page</p>", baseURL: URL(string: "https://fixture.test/next"))
        try await wait { blankBrowser.webView.url?.path == "/next" && !blankBrowser.webView.isLoading && !picker.isActive }
        try check(picker.bar.superview == nil, "Navigation dismisses active element picker")
        try check(
            (staleSelectionItem.target as? any NSMenuItemValidation)?.validateMenuItem(staleSelectionItem) == false,
            "Navigation invalidates stale browser selection menu item")
        _ = NSApp.sendAction(staleSelectionItem.action!, to: staleSelectionItem.target, from: staleSelectionItem)
        try check(project.agentContextDraft.text == draftBeforeNav, "Stale browser selection menu item does not mutate draft")

        // 8. Detach and close cleanly dismiss active picker.
        manager.toggleBrowserElementPickerForAgentDraft()
        try await wait { picker.isActive }
        host.releaseWebView(blankBrowser.webView)
        try check(!picker.isActive && picker.bar.superview == nil, "Detaching container dismisses active picker")

        host.mount(blankBrowser.webView)
        manager.toggleBrowserElementPickerForAgentDraft()
        try await wait { picker.isActive }
        blankBrowser.close()
        try check(!picker.isActive && picker.bar.superview == nil, "Closing BrowserTab dismisses active picker")

        try check(QuickTerminalOffscreen.isSafe(), "Browser element picker test kept windows offscreen without activating app")
    }

    @MainActor private static func verifyFormattingAndBounds() throws {
        // Malformed payloads rejected.
        try check(
            BrowserPickedElement(messageBody: "not-a-dict", pageTitle: nil, pageURL: nil) == nil,
            "Rejects non-dictionary payload")
        try check(
            BrowserPickedElement(messageBody: ["tag": "div", "selector": ""], pageTitle: nil, pageURL: nil) == nil,
            "Rejects empty selector payload")
        try check(
            BrowserPickedElement(
                messageBody: ["tag": "div", "selector": "div", "rect": ["x": 0, "y": 0, "width": -5, "height": 10]],
                pageTitle: nil, pageURL: nil) == nil,
            "Rejects negative bounding box dimensions")

        // Remote localhost URL normalization, style noise filtering, and text/HTML bounding.
        let longText = String(repeating: "A", count: 800)
        let longHTML = "<div>" + String(repeating: "<span>```fence```</span>", count: 90) + "</div>"
        let payload: [String: Any] = [
            "pageTitle": "Dashboard\nInjected",
            "selector": "a#docs-link.nav-item",
            "tag": "A",
            "id": "docs-link",
            "classes": ["nav-item", "active"],
            "role": "link",
            "ariaLabel": "Open docs",
            "href": "http://zshell-remote.localhost:3000/docs",
            "rect": ["x": 12.4, "y": 24.6, "width": 140.2, "height": 32.1],
            "styles": [
                "display": "flex",
                "position": "static",
                "font-size": "14px",
                "font-weight": "400",
                "color": "rgb(15, 23, 42)",
                "background-color": "rgba(0, 0, 0, 0)",
                "padding": "0px",
                "margin": "0px",
                "border": "0px none rgb(0, 0, 0)",
                "border-radius": "0px",
                "gap": "8px",
                "flex-direction": "row",
                "grid-template-columns": "none",
            ],
            "text": longText,
            "html": longHTML,
        ]
        let routedURL = URL(string: "http://zshell-remote.localhost:3000/app")!
        guard
            let element = BrowserPickedElement(
                messageBody: payload,
                pageTitle: "Dashboard\nInjected",
                pageURL: routedURL,
                displayURL: BrowserRemoteRouting.displayURL
            )
        else { throw failure("Valid element payload failed to parse") }

        try check(element.pageURL == "http://localhost:3000/app", "Page URL normalizes SSH remote alias to localhost")
        try check(element.href == "http://localhost:3000/docs", "Element href normalizes SSH remote alias to localhost")
        try check(element.pageTitle == "Dashboard Injected", "Inline sanitizer collapses newlines in titles")
        try check(element.textExcerpt?.count == BrowserPickedElement.maximumTextCharacters, "Visible text excerpt is bounded to 500 chars")
        try check(element.htmlSnippet?.count == BrowserPickedElement.maximumHTMLCharacters, "HTML snippet is bounded to 1200 chars")
        let styleNames = Set(element.styles.map(\.name))
        try check(
            styleNames == Set(["display", "font-size", "color", "gap", "flex-direction"]),
            "Computed styles omit default/noise values")

        let markdown = element.formattedMarkdown()
        try check(markdown.utf8.count <= BrowserPickedElement.maximumFormattedBytes, "Formatted element Markdown stays bounded")
        try check(markdown.utf8.count < AgentContextDraft.maximumBytes, "Formatted element Markdown is well under draft cap")
        try check(markdown.contains("````html"), "HTML code fence expands when HTML contains triple backticks")
        try check(
            markdown.contains("http://localhost:3000/app") && !markdown.contains("zshell-remote.localhost"),
            "Formatted Markdown never leaks remote proxy alias hostnames")

        // Selection formatter bounds & normalization.
        let selectionResult = BrowserSelectionDraftFormatter.format(
            selection: "Hello selection",
            pageTitle: "Local App",
            pageURL: routedURL,
            displayURL: BrowserRemoteRouting.displayURL
        )
        try check(
            selectionResult.text == "### Browser Selection\n- Page: Local App — http://localhost:3000/app\n\nHello selection"
                && selectionResult.source.kind == .browserSelection
                && selectionResult.source.title == "Local App"
                && selectionResult.source.command == "http://localhost:3000/app",
            "Browser selection formatter normalizes remote URL and preserves text")

        let oversized = BrowserSelectionDraftFormatter.format(
            selection: String(repeating: "x", count: AgentContextDraft.maximumBytes),
            pageTitle: "Local App",
            pageURL: routedURL,
            displayURL: BrowserRemoteRouting.displayURL
        )
        try check(oversized.text == nil, "Oversized browser selection returns nil without silent truncation")
    }

    @MainActor private static func verifyDraftSourceLabelsAndLocalization() throws {
        let draft = AgentContextDraft()
        let elementSource = AgentContextDraft.Source(kind: .browserElement, title: "#submit", command: "http://localhost:3000")
        let selectionSource = AgentContextDraft.Source(kind: .browserSelection, title: "Docs", command: "https://example.com")

        AppLocalization.apply(.english)
        try check(elementSource.label == "Browser Element · #submit · http://localhost:3000", "English .browserElement source label")
        try check(selectionSource.label == "Browser Selection · Docs · https://example.com", "English .browserSelection source label")

        AppLocalization.apply(.simplifiedChinese)
        try check(elementSource.label == "浏览器元素 · #submit · http://localhost:3000", "Chinese .browserElement source label")
        try check(selectionSource.label == "浏览器选区 · Docs · https://example.com", "Chinese .browserSelection source label")
        AppLocalization.apply(.english)

        try check(draft.append("Element block", source: elementSource), "Appends browser element block to draft")
        try check(draft.append("Selection block", source: selectionSource), "Appends browser selection block to draft")
        try check(draft.sources.count == 2 && draft.text == "Element block\n\nSelection block", "Draft stores both browser sources")
    }

    @MainActor private static func hasOverlay(in webView: WKWebView) async -> Bool {
        let value = try? await webView.evaluateJavaScript(
            "document.querySelector('[data-zshell-element-picker]') !== null",
            in: nil,
            contentWorld: .defaultClient
        )
        return value as? Bool == true
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw failure(message) }
        checks += 1
        print("PASS: \(message)")
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "BrowserElementPickerTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    @MainActor private static func wait(line: Int = #line, _ condition: () async -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !(await condition()) {
            guard Date() < deadline else { throw failure("Timed out waiting for browser picker state at line \(line)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}
