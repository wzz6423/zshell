import AppKit
import SwiftUI
import WebKit
@testable import zshell

@MainActor
private struct BrowserFindFocusFixture: View {
    let manager: TerminalManager
    let browser: BrowserTab
    @ObservedObject var tab: PaneTab
    let paneID: UUID

    var body: some View {
        BrowserView(
            manager: manager, browser: browser, isFocused: tab.focusedPaneID == paneID,
            onFocused: { tab.focusPane(paneID) }, onNewBrowserTab: { _ in }, onNewBrowserPane: { _ in }
        )
    }
}

@main
struct BrowserFindTests {
    @MainActor static func main() {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        QuickTerminalOffscreen.install()
        var completed = false
        var caught: Error?
        Task { @MainActor in
            do { try await verify() } catch { caught = error }
            completed = true
        }
        let deadline = Date().addingTimeInterval(50)
        while !completed && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        if let caught { fputs("\(caught)\n", stderr); exit(1) }
        guard completed else { fputs("Browser find tests timed out.\n", stderr); exit(1) }
        print("PASS WebKit page find, navigation, no matches, focus, split targets, shortcuts, cancellation and narrow layout")
    }

    @MainActor private static func verify() async throws {
        let settings = AppSettings.shared
        settings.preserveTerminalSessions = false
        let manager = TerminalManager()
        defer { manager.projects.forEach { $0.terminateAll() } }
        guard let project = manager.selectedProject else { throw failure("Missing project") }
        let browser = project.newBrowserTab(initialFocus: .none)
        guard let tab = project.selectedTab, let pane = tab.focusedPane else { throw failure("Missing browser pane") }
        let host = BrowserWebViewContainer(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        host.manager = manager
        host.mount(browser.webView)
        browser.webView.onFocused = { tab.focusPane(pane.id) }
        let window = NSWindow(contentRect: host.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer {
            browser.close()
            host.releaseWebView(browser.webView)
            window.contentView = nil
            window.close()
        }
        host.layoutSubtreeIfNeeded()
        let html = """
            <!doctype html><style>body{margin:0}p{position:absolute;height:40px}</style>
            <p id="first" style="top:20px">ZshellNeedle</p>
            <p id="second" style="top:1200px">ZshellNeedle</p>
            <p id="third" style="top:2400px">ZshellNeedle</p>
            <div style="height:3000px"></div>
            """
        browser.webView.loadHTMLString(html, baseURL: URL(string: "https://fixture.test/"))
        try await wait { browser.webView.url != nil && !browser.webView.isLoading }
        let find = browser.webView.pageFind
        try check(manager.canFind && !manager.canReplace, "Find menu availability")
        manager.performFindAction(.show)
        try check(find.isPresented && find.bar.superview === host, "Find command did not mount the AppKit bar")
        find.bar.field.stringValue = "ZshellNeedle"
        find.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: find.bar.field))
        try await wait { find.matchFound == true }
        let firstPosition = try await scroll(browser)
        manager.performFindAction(.next)
        try await wait { find.matchFound == true }
        let secondPosition = try await scroll(browser)
        try check(secondPosition > firstPosition + 500, "Find Next did not advance to the next visible result")
        find.bar.field.currentEditor()?.selectedRange = NSRange(location: 0, length: 0)
        manager.performFindAction(.show)
        try await wait { find.matchFound == true }
        try check(
            find.bar.field.currentEditor()?.selectedRange == NSRange(location: 0, length: find.bar.field.stringValue.utf16.count),
            "Repeating Find did not select the query")
        try check(abs(try await scroll(browser) - secondPosition) < 5, "Repeating Find moved the current match")
        manager.performFindAction(.previous)
        try await wait { find.matchFound == true }
        try check(try await scroll(browser) < secondPosition - 500, "Find Previous did not return to the earlier result")

        find.bar.field.stringValue = "MissingNeedle"
        find.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: find.bar.field))
        manager.performFindAction(.show)
        try await wait { find.matchFound == false }
        find.bar.field.stringValue = "ZshellNeedle"
        find.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: find.bar.field))
        find.dismiss(restoringFocus: false)
        try await Task.sleep(for: .milliseconds(150))
        try check(!find.isPresented && find.matchFound == nil && find.bar.superview == nil, "A stale find revived the dismissed bar")
        manager.performFindAction(.next)
        try await wait { find.matchFound == true }
        try check(find.isPresented, "Find Next did not resume a hidden find")
        let resumedPosition = try await scroll(browser)
        find.dismiss(restoringFocus: false)
        manager.performFindAction(.previous)
        try await wait { find.matchFound == true }
        let previousPosition = try await scroll(browser)
        try check(previousPosition != resumedPosition, "Hidden Find Previous did not navigate")
        manager.performFindAction(.next)
        try await wait { find.matchFound == true }
        try check(abs(try await scroll(browser) - resumedPosition) < 5, "Hidden Find Previous used the forward direction")
        manager.performFindAction(.replace)
        try check(find.bar.subviews.compactMap { $0 as? NSSearchField }.count == 1, "Browser created a replacement field")

        let settingsShortcut = settings.commandShortcut(for: .find)
        settings.commandShortcuts[.find] = CommandShortcut(character: "f", modifiers: [.command, .shift, .option])
        defer { settings.commandShortcuts[.find] = settingsShortcut == AppCommand.find.defaultShortcut ? nil : settingsShortcut }
        find.dismiss(restoringFocus: false)
        try check(find.handleKeyEquivalent(key("f", flags: [.command])), "Default Find shortcut was not consumed after remapping")
        try check(!find.isPresented, "Remapped Find kept its old binding")
        try check(find.handleKeyEquivalent(key("f", flags: [.command, .shift, .option])), "Custom Find shortcut was not accepted")
        try check(find.isPresented, "Custom Find shortcut did not open the bar")
        settings.setCommandEnabled(false, for: .find)
        try await wait { !find.isPresented }
        manager.performFindAction(.show)
        try check(!find.isPresented, "Disabled Find command opened the bar")
        settings.setCommandEnabled(true, for: .find)
        manager.performFindAction(.show)
        let editor = NSTextView()
        try check(
            find.control(find.bar.field, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))),
            "Escape was not handled")
        try check(!find.isPresented, "Escape left the bar open")
        try check(
            window.firstResponder === browser.webView || (window.firstResponder as? NSView)?.isDescendant(of: browser.webView) == true,
            "Escape did not restore page focus")

        manager.performFindAction(.show)
        guard let other = project.newBrowserPane(initialFocus: .none), let otherPane = tab.focusedPane else {
            throw failure("Could not create browser split")
        }
        try check(!host.isFindTarget, "Unfocused browser remained a valid target")
        find.focusPane()
        try check(host.isFindTarget && tab.focusedPaneID == pane.id, "Find bar did not focus its own browser split")
        _ = other
        host.releaseWebView(browser.webView)
        let browserHost = NSHostingView(rootView: BrowserFindFocusFixture(manager: manager, browser: browser, tab: tab, paneID: pane.id))
        browserHost.frame = host.bounds
        window.contentView = browserHost
        try await Task.sleep(for: .milliseconds(150))
        manager.performFindAction(.show)
        tab.focusPane(otherPane.id)
        try await Task.sleep(for: .milliseconds(100))
        find.focusPane()
        window.makeFirstResponder(find.bar.field)
        try await Task.sleep(for: .milliseconds(180))
        try check(find.hasFieldFocus, "SwiftUI deferred focus stole the find field after switching splits")

        browser.webView.loadHTMLString(html, baseURL: URL(string: "https://fixture.test/refocus"))
        try await wait { browser.webView.url?.path == "/refocus" && !browser.webView.isLoading }
        manager.performFindAction(.show)
        try await wait { find.matchFound == true }
        manager.performFindAction(.next)
        try await wait { find.matchFound == true }
        let middle = try await scroll(browser)
        try check(abs(middle - secondPosition) < 100, "Expected the middle match before moving focus, got \(middle)")
        browser.requestAddressFocus()
        try await wait { (window.firstResponder as? NSTextView)?.string == browser.urlString }
        try check(find.isPresented && !find.hasFieldFocus, "Address field did not take focus from Find")
        manager.performFindAction(.show)
        try await wait { find.matchFound == true }
        try check(find.hasFieldFocus, "Find did not reclaim focus from the address field")
        let afterAddress = try await scroll(browser)
        try check(abs(afterAddress - middle) < 5, "Find after address focus moved from \(middle) to \(afterAddress)")

        for action in [FindAction.next, .previous] {
            try check(window.makeFirstResponder(browser.webView) && !find.hasFieldFocus, "Page did not take focus from Find")
            manager.performFindAction(.show)
            try await wait { find.hasFieldFocus && find.matchFound == true }
            try check(abs(try await scroll(browser) - middle) < 5, "Find after page focus moved the current match")
            manager.performFindAction(action)
            try await wait { find.matchFound == true }
            let position = try await scroll(browser)
            try check(
                action == .next ? position > middle + 500 : position < middle - 500,
                "After refocusing Find, \(action) went from \(middle) to \(position)")
            manager.performFindAction(action == .next ? .previous : .next)
            try await wait { find.matchFound == true }
        }

        browser.webView.superview.map { parent in
            if let mounted = parent as? BrowserWebViewContainer { mounted.releaseWebView(browser.webView) }
        }
        window.contentView = host
        host.mount(browser.webView)
        manager.performFindAction(.show)
        tab.focusPane(otherPane.id)
        find.perform(.useSelection)
        try check(tab.focusedPaneID == otherPane.id, "Background selection find changed focus")
        tab.focusPane(pane.id)
        _ = try await browser.webView.evaluateJavaScript(
            "(() => { const range = document.createRange(); range.selectNodeContents(document.getElementById('first')); const selection = getSelection(); selection.removeAllRanges(); selection.addRange(range); })()"
        )
        find.perform(.useSelection)
        try await wait { find.bar.field.stringValue == "ZshellNeedle" && find.matchFound == true }
        find.perform(.useSelection)
        find.dismiss(restoringFocus: false)
        try await Task.sleep(for: .milliseconds(100))
        try check(!find.isPresented, "A stale selection callback reopened a dismissed bar")

        manager.performFindAction(.show)
        host.setFrameSize(NSSize(width: 160, height: 400))
        host.layoutSubtreeIfNeeded()
        find.bar.layoutSubtreeIfNeeded()
        try check(find.bar.field.frame.width > 20 && find.bar.field.frame.maxX < 94, "Narrow find bar overlaps navigation buttons")
        browser.webView.loadHTMLString("<p>Replacement page</p>", baseURL: URL(string: "https://fixture.test/next"))
        try await wait { !find.isPresented }
        manager.performFindAction(.show)
        host.releaseWebView(browser.webView)
        try check(!find.isPresented && find.bar.superview == nil, "Unmount retained the find bar")
        try check(QuickTerminalOffscreen.isSafe(), "Browser find test stole application focus")
    }

    @MainActor private static func scroll(_ browser: BrowserTab) async throws -> Double {
        try await Task.sleep(for: .milliseconds(100))
        return try await browser.webView.evaluateJavaScript("window.scrollY") as? Double ?? -1
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw failure(message) }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "BrowserFindTests", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    @MainActor private static func wait(line: Int = #line, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(6)
        while !condition() {
            guard Date() < deadline else { throw failure("Timed out waiting for browser find state at \(line)") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @MainActor private static func key(_ text: String, flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
            windowNumber: 0, context: nil, characters: text, charactersIgnoringModifiers: text,
            isARepeat: false, keyCode: 3)!
    }
}
