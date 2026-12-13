import AppKit
import WebKit
import PierreDiffsSwift
@testable import zshell

@main @MainActor
struct DiffWrapSurfaceTests {
    static func pump(_ duration: TimeInterval = 0.02) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    static func wait(_ message: @autoclosure () -> String, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(15)
        while !condition() && Date() < deadline { pump() }
        precondition(condition(), message())
    }

    static func descendants(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(descendants) }

    static func evaluate(_ web: WKWebView, _ script: String) -> Any? {
        var finished = false
        var result: Any?
        var failure: Error?
        // Offscreen WebKit throttles animation frames; flush the real virtualizer.
        web.evaluateJavaScript("window.__INSTANCE?.render(true);" + script) { value, error in
            result = value
            failure = error
            finished = true
        }
        wait("WebKit script did not finish") { finished }
        precondition(failure == nil, "WebKit script failed: \(String(describing: failure))")
        return result
    }

    static func webView(in view: NSView?) -> WKWebView {
        guard let view, let web = descendants(view).compactMap({ $0 as? WKWebView }).first else {
            fatalError("Diff host has no WebView")
        }
        return web
    }

    static func wrapButton(in view: NSView) -> NSButton {
        guard
            let button = descendants(view).compactMap({ $0 as? NSButton }).first(where: {
                $0.accessibilityLabel() == String(localized: "Wrap lines to diff width")
            })
        else { fatalError("Native diff toolbar has no wrapping button") }
        precondition(button.image != nil, "Diff wrap button has no visible symbol")
        precondition(
            !button.isHiddenOrHasHiddenAncestor && !button.visibleRect.isEmpty,
            "Diff wrap button is not visible in the pane")
        return button
    }

    static func navigationButton(in view: NSView, forward: Bool) -> NSButton {
        let label = forward ? String(localized: "Next Change") : String(localized: "Previous Change")
        guard let button = descendants(view).compactMap({ $0 as? NSButton }).first(where: { $0.accessibilityLabel() == label })
        else { fatalError("Native diff toolbar is missing \(label)") }
        precondition(button.image != nil && button.toolTip == label && !button.isHiddenOrHasHiddenAncestor)
        return button
    }

    static func selectedChange(_ web: WKWebView) -> String? {
        evaluate(
            web,
            """
            (() => {
              const range = window.__INSTANCE?.getSelectedLines()?.range
              return range ? range.side + ':' + range.start : null
            })()
            """) as? String
    }

    static func jump(_ button: NSButton, in web: WKWebView, to expected: String, showing text: String) {
        precondition(button.isEnabled)
        button.performClick(nil)
        wait(
            "Change jump did not reach \(expected): selection \(selectedChange(web) ?? "none"), scroll \(evaluate(web, "window.__INSTANCE.getScrollTop()") ?? "none")"
        ) {
            selectedChange(web) == expected
                && evaluate(
                    web,
                    """
                    (() => {
                      const viewport = document.getElementById('diff-container').getBoundingClientRect()
                      return [...document.querySelectorAll('diffs-container')].some(node =>
                        [...node.shadowRoot.querySelectorAll('[data-line][data-selected-line]')].some(row => {
                          if (row.textContent.trim() !== '\(text)') return false
                          const rect = row.getBoundingClientRect()
                          return rect.top >= viewport.top - 1 && rect.top < viewport.bottom
                        }))
                    })()
                    """) as? Bool == true
        }
    }

    static func verifyNormalizationReload(_ root: String) {
        let path = URL(fileURLWithPath: root).appendingPathComponent("Normalization.txt")
        let status = GitStatusModel()
        func writeAndRefresh(_ text: String) -> DiffReviewSnapshot {
            try! Data(text.utf8).write(to: path)
            // The Git panel owns the current fingerprint. A tab reload cannot replace it.
            status.sync(root: root)
            wait("Git status did not refresh") { status.hasResolvedStatus && !status.isRefreshing }
            guard let snapshot = status.changedEntries.first(where: { $0.path == path.lastPathComponent })?.reviewSnapshot(staged: false)
            else { fatalError("Git did not report the normalization-only change") }
            return snapshot
        }
        let initial = "cafe\u{0301} \u{F9B8}\n"
        let before = writeAndRefresh(initial)
        let diff = DiffTab(repoRoot: before.key.repositoryRoot, path: before.key.path, staged: false, untracked: false, origPath: nil)
        let (window, _) = mount(diff)
        defer { window.close(); diff.pullRequest.detach() }
        let web = webView(in: diff.webHostView)
        func verify(_ expected: String, snapshot: DiffReviewSnapshot) {
            wait("Normalization-only diff did not finish loading") { !diff.isLoading }
            precondition(diff.reviewSnapshot == snapshot, "Diff snapshot disagrees with Git status")
            wait("Normalization-only diff did not reach the mounted renderer") {
                guard web.window === window,
                    let text = evaluate(web, "window.__INSTANCE?.getItem('Normalization.txt')?.fileDiff.additionLines[0]") as? String
                else { return false }
                return text.utf8.elementsEqual(expected.utf8)
            }
        }
        verify(initial, snapshot: before)
        // This normalization also preserves the UTF-16 length and low byte.
        let normalized = "cafe\u{0301} \u{96B8}\n"
        let after = writeAndRefresh(normalized)
        precondition(before != after, "Git did not update the normalization-only fingerprint")
        diff.reload()
        verify(normalized, snapshot: after)
        print("Normalization-only diff and retained WebKit reload passed")
    }

    static func verifyChangeNavigation(_ root: String) {
        let diff = DiffTab(repoRoot: root, path: "Navigation.swift", staged: false, untracked: false, origPath: nil)
        let (window, view) = mount(diff, width: 180)
        defer { window.close(); diff.pullRequest.detach() }
        let web = webView(in: diff.webHostView)
        let previous = navigationButton(in: view, forward: false), next = navigationButton(in: view, forward: true)
        wait("Text diff did not enable change navigation") { previous.isEnabled && next.isEnabled }
        for layout in [DiffStyle.unified, .split] {
            diff.setDiffStyle(layout)
            pump(0.1)
            _ = evaluate(web, "document.getElementById('diff-container').scrollTop = 0")
            pump(0.1)
            previous.performClick(nil)
            pump()
            precondition((evaluate(web, "window.__INSTANCE.getScrollTop()") as? Double) == 0, "Previous wrapped at the first change")
            jump(next, in: web, to: "deletions:1", showing: "// navigation old 1")
            precondition(!diff.web.reviewSelectionAvailable, "Programmatic change navigation enabled draft capture")
            jump(next, in: web, to: "deletions:21", showing: "// navigation old 21")
            // Move away from the last jump into its block without using the toolbar.
            _ = evaluate(web, "document.getElementById('diff-container').scrollTop += 170")
            pump(0.1)
            jump(previous, in: web, to: "deletions:21", showing: "// navigation old 21")
            jump(next, in: web, to: "deletions:400", showing: "// navigation old 400")
            jump(next, in: web, to: "additions:799", showing: "// navigation added")
            jump(next, in: web, to: "deletions:1550", showing: "// navigation old 1550")
            let bottomScroll = evaluate(web, "window.__INSTANCE.getScrollTop()") as? Double
            jump(next, in: web, to: "deletions:1600", showing: "// navigation old 1600")
            precondition(
                evaluate(web, "window.__INSTANCE.getScrollTop()") as? Double == bottomScroll,
                "The last two changes did not exercise a shared clamped scroll position")
            next.performClick(nil)
            pump()
            precondition(selectedChange(web) == "deletions:1600", "Next wrapped at the final change")
            jump(previous, in: web, to: "deletions:1550", showing: "// navigation old 1550")
        }

        let path = URL(fileURLWithPath: root).appendingPathComponent("Navigation.swift")
        let original = diff.web.oldContent
        try! original.write(to: path, atomically: true, encoding: .utf8)
        diff.reload()
        wait("The empty diff kept navigation enabled") {
            !diff.isLoading && !previous.isEnabled && !next.isEnabled && !diff.web.changeNavigationAvailable
        }
        let updated = original.replacingOccurrences(of: "// navigation old 700\n", with: "// replaced on reload\n")
        try! updated.write(to: path, atomically: true, encoding: .utf8)
        diff.reload()
        wait("The reloaded diff did not re-enable navigation") { !diff.isLoading && previous.isEnabled && next.isEnabled }
        _ = evaluate(web, "document.getElementById('diff-container').scrollTop = 0")
        pump(0.1)
        jump(next, in: web, to: "deletions:700", showing: "// navigation old 700")

        let binary = DiffTab(repoRoot: root, path: "Navigation.bin", staged: false, untracked: true, origPath: nil)
        let binaryView = DiffViewerNSView(diff: binary)
        binaryView.setSelected(true)
        wait("Binary diff did not load") { !binary.isLoading && binary.error != nil }
        precondition(
            !navigationButton(in: binaryView, forward: false).isEnabled && !navigationButton(in: binaryView, forward: true).isEnabled)
        binary.pullRequest.detach()
        print("Native diff change navigation: unified/split, manual scrolling, deletions/additions, boundaries, reload, and binary passed")
    }

    static func selectLines(_ web: WKWebView, from first: Int, _ firstSide: String, through last: Int, _ lastSide: String) {
        let script = """
            (dispatch => {
              const shadow = document.querySelector('diffs-container')?.shadowRoot;
              if (!shadow) return false;
              function gutter(line, side) {
                return [...shadow.querySelectorAll('[data-column-number="' + line + '"]')].find(node => {
                  const type = node.dataset.lineType;
                  const old = type === 'change-deletion' ||
                    (type !== 'change-addition' && node.closest('[data-deletions]'));
                  return (old ? 'left' : 'right') === side;
                });
              }
              const start = gutter(\(first), '\(firstSide)');
              const end = gutter(\(last), '\(lastSide)');
              if (!start || !end) return false;
              if (dispatch) {
                function pointer(type, row) {
                  const rect = row.getBoundingClientRect();
                  row.dispatchEvent(new PointerEvent(type, {
                    bubbles: true, composed: true, cancelable: true,
                    pointerId: 10, pointerType: 'mouse', button: 0, buttons: type === 'pointerup' ? 0 : 1,
                    clientX: rect.left + rect.width / 2, clientY: rect.top + rect.height / 2
                  }));
                }
                pointer('pointerdown', start);
                if (start !== end) pointer('pointermove', end);
                pointer('pointerup', end);
              }
              return true;
            })
            """
        wait("Diff gutter did not show \(firstSide) \(first) through \(lastSide) \(last)") {
            evaluate(web, script + "(false)") as? Bool == true
        }
        precondition(evaluate(web, script + "(true)") as? Bool == true, "Diff gutter changed before selecting")
        pump()
    }

    static func verifyAgentDraft(_ root: String) {
        let manager = TerminalManager()
        manager.projects.forEach { manager.close($0) }
        let project = manager.newProject()
        let other = manager.newProject()
        manager.selectedProjectID = project.id
        let terminal = project.sessions.first!
        let commandIDs = terminal.commandRecords.map(\.id)

        let path = "Sources/Draft.swift"
        project.openDiff(repoRoot: root, path: path, staged: false, untracked: false, origPath: nil)
        let diff = project.selectedTab!.diffs.first!
        diff.setEditing(false)
        diff.setDiffStyle(.split)
        AppSettings.shared.diffWrapLines = false

        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 850, height: 540),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = .init("main-diff-draft-fixture")
        manager.attach(to: window)
        let rootView = NSView()
        window.contentView = rootView
        let workspace = DiffWorkspaceNSView(manager: manager)
        rootView.addSubview(workspace)
        workspace.frame = rootView.bounds
        workspace.autoresizingMask = [.width, .height]
        func mountAnchor(_ diff: DiffTab) -> DiffPaneAnchorNSView {
            let anchor = DiffPaneAnchorNSView(diffID: diff.id, layout: manager.diffWorkspaceLayout)
            rootView.addSubview(anchor, positioned: .below, relativeTo: workspace)
            anchor.frame = rootView.bounds
            anchor.autoresizingMask = [.width, .height]
            return anchor
        }
        let anchor = mountAnchor(diff)
        window.orderFront(nil)
        let controller = AgentContextDraftController.shared
        let clipboardCount = NSPasteboard.general.changeCount
        defer {
            controller.close(restoreFocus: false)
            manager.windowClosed()
            window.contentView = nil
            window.close()
            diff.pullRequest.detach()
        }
        wait("Workspace diff did not mount") {
            rootView.layoutSubtreeIfNeeded()
            return !diff.isLoading && diff.web.isReady && diff.webHostView?.window === window
        }
        let view = descendants(workspace).compactMap { $0 as? DiffViewerNSView }.first!
        let web = webView(in: diff.webHostView)
        let addLabel = String(localized: "Add Selection to Agent Draft")
        func button(_ label: String, in pane: DiffViewerNSView = view) -> NSButton {
            descendants(pane).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == label }!
        }
        let add = button(addLabel)
        let draft = project.agentContextDraft
        func expectDraft(_ expected: String, sources: Int) {
            wait("Agent draft did not open with the expected code and source count") {
                draft.text.utf8.elementsEqual(expected.utf8) && draft.sources.count == sources
                    && controller.editor.string.utf8.elementsEqual(expected.utf8) && controller.panel?.isVisible == true
            }
            precondition(NSPasteboard.general.changeCount == clipboardCount && other.agentContextDraft.text.isEmpty)
            precondition(terminal.commandRecords.map(\.id) == commandIDs, "Adding diff context dispatched a terminal command")
        }

        wait("Review toolbar did not present a disabled Agent Draft action") {
            rootView.layoutSubtreeIfNeeded()
            return add.image != nil && !add.isHiddenOrHasHiddenAncestor && !add.isEnabled
        }

        selectLines(web, from: 2, "left", through: 3, "right")
        precondition(!add.isEnabled && draft.text.isEmpty, "Mixed sides were offered as a single source")
        selectLines(web, from: 3, "left", through: 2, "left")
        wait("Reverse old-side selection did not enable capture") { add.isEnabled }
        add.performClick(nil)
        let old = "\"Sources/Draft.swift\":2-3 (left, index)\nlet indexOne = 2\r\nlet indexTwo = 3\r\n"
        expectDraft(old, sources: 1)
        let edited = "Review this input handling\n\n" + old
        controller.editor.string = edited
        controller.textDidChange(Notification(name: NSText.didChangeNotification))
        controller.close()

        selectLines(web, from: 2, "right", through: 3, "right")
        wait("Right-side selection did not enable capture") { add.isEnabled }
        window.setContentSize(NSSize(width: 180, height: 540))
        wait("Narrow toolbar did not use Diff Options") {
            rootView.layoutSubtreeIfNeeded()
            return add.isHiddenOrHasHiddenAncestor && !button(String(localized: "Diff Options")).isHiddenOrHasHiddenAncestor
        }
        let options = button(String(localized: "Diff Options"))
        let action = NSMenuItem(title: addLabel, action: nil, keyEquivalent: "")
        action.tag = 8
        options.superview!.superview!.perform(NSSelectorFromString("optionSelected:"), with: action)
        let new = "\"Sources/Draft.swift\":2-3 (right, worktree)\nlet worktreeOne = 2\t// 中文😀  \r\nlet worktreeTwo = 3\r\n"
        expectDraft(edited + "\n\n" + new, sources: 2)
        controller.close()
        let final = draft.text
        window.setContentSize(NSSize(width: 850, height: 540))

        selectLines(web, from: 5, "right", through: 5, "right")
        wait("Oversized source did not present the native action") { add.isEnabled }
        add.performClick(nil)
        expectDraft(final, sources: 2)
        precondition(
            descendants(controller.panel!.contentView!).compactMap { $0 as? NSTextField }.contains {
                !$0.isHidden && $0.stringValue == String(localized: "The source is unavailable or exceeds 256 KiB. Select a smaller range.")
            }, "Oversized UTF-8 source was not reported")
        controller.close()

        diff.setDiffStyle(.unified)
        wait("Unified diff did not clear the old selection") {
            evaluate(web, "window.__INSTANCE?.options.diffStyle") as? String == "unified" && !add.isEnabled
        }
        selectLines(web, from: 1, "right", through: 2, "right")
        precondition(!add.isEnabled, "Unified selection was mislabeled despite crossing deletion rows")
        selectLines(web, from: 2, "right", through: 2, "right")
        wait("Unified one-line selection did not enable capture") { add.isEnabled }
        diff.reload()
        wait("Reload did not clear the draft action") { !diff.isLoading && !add.isEnabled && !diff.web.reviewSelectionAvailable }
        add.performClick(nil)
        precondition(draft.text == final && controller.panel?.isVisible == false)

        selectLines(web, from: 3, "right", through: 3, "right")
        wait("Selection did not enable capture before entering PR Comments") { add.isEnabled && diff.canShowPullRequestComments }
        diff.showPullRequestComments()
        wait("PR Comments retained the local draft action") { add.isHiddenOrHasHiddenAncestor && !add.isEnabled }
        diff.hidePullRequestComments()
        wait("Leaving PR Comments restored a stale selection") {
            !add.isHiddenOrHasHiddenAncestor && !add.isEnabled && !diff.web.reviewSelectionAvailable
        }

        selectLines(web, from: 3, "right", through: 3, "right")
        wait("Selection did not enable capture before switching projects") { add.isEnabled }
        add.performClick(nil)
        manager.selectedProjectID = other.id
        wait("Hidden pane kept a pending draft request") { view.isHidden && !add.isEnabled }
        precondition(draft.text == final && other.agentContextDraft.text.isEmpty && controller.panel?.isVisible == false)
        manager.selectedProjectID = project.id
        wait("Project switch restored a stale selection") { !view.isHidden && !diff.isLoading && !add.isEnabled }

        diff.setEditing(true)
        wait("Edit mode exposed the draft action") {
            add.isHiddenOrHasHiddenAncestor && evaluate(web, "window.__INSTANCE?.getEditor('Sources/Draft.swift') != null") as? Bool == true
        }
        diff.setEditing(false)
        wait("Review mode did not return to the workspace") { !add.isHiddenOrHasHiddenAncestor }

        project.openDiff(repoRoot: root, path: path, staged: true, untracked: false, origPath: nil)
        let staged = project.selectedTab!.diffs.first!
        let stagedAnchor = mountAnchor(staged)
        defer { stagedAnchor.removeFromSuperview(); anchor.removeFromSuperview(); staged.pullRequest.detach() }
        wait("Staged diff did not mount") {
            rootView.layoutSubtreeIfNeeded()
            return !staged.isLoading && staged.web.isReady && staged.webHostView?.window === window
        }
        let stagedWeb = webView(in: staged.webHostView)
        let stagedView = descendants(workspace).compactMap { $0 as? DiffViewerNSView }.first { !$0.isHidden }!
        let stagedAdd = button(addLabel, in: stagedView)
        selectLines(stagedWeb, from: 2, "left", through: 2, "left")
        wait("Staged line did not enable capture") { stagedAdd.isEnabled }
        stagedAdd.performClick(nil)
        expectDraft(final + "\n\n\"Sources/Draft.swift\":2 (left, HEAD)\nlet baseOne = 2\r\n", sources: 3)
        print(
            "Native diff draft: project routing, programmatic jumps, mixed sides, exact CRLF/Unicode, limits, reload, PR mode, edit mode, staged HEAD, and clipboard passed"
        )
    }

    static func wrapping(_ web: WKWebView, _ wraps: Bool) -> Bool {
        let modes =
            evaluate(
                web,
                "Array.from(document.querySelectorAll('diffs-container')).flatMap(node => Array.from(node.shadowRoot?.querySelectorAll('[data-overflow]') || [])).map(node => node.dataset.overflow)"
            ) as? [String] ?? []
        return !modes.isEmpty && modes.allSatisfy { $0 == (wraps ? "wrap" : "scroll") }
    }

    static func lineGeometry(_ web: WKWebView) -> [String: Double] {
        evaluate(
            web,
            """
            (() => {
              const line = Array.from(document.querySelectorAll('diffs-container')).flatMap(node =>
                Array.from(node.shadowRoot?.querySelectorAll('[data-line]') || [])).find(node => node.textContent.includes('long_token_'));
              if (!line) return {};
              return {height:line.getBoundingClientRect().height, width:line.clientWidth, scrollWidth:line.scrollWidth};
            })()
            """) as? [String: Double] ?? [:]
    }

    static func mount(_ diff: DiffTab, width: CGFloat = 640) -> (NSWindow, DiffViewerNSView) {
        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: width, height: 560),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let view = DiffViewerNSView(diff: diff)
        window.contentView = view
        view.setSelected(true)
        window.orderFront(nil)
        wait("Diff did not load") { !diff.isLoading && diff.web.isReady && diff.webHostView != nil }
        return (window, view)
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let settings = AppSettings.shared
        settings.diffWrapLines = false
        settings.fontSize = 12
        let root = CommandLine.arguments[1]
        AppLocalization.apply(.english)
        verifyAgentDraft(root)
        let ordinary = DiffTab(repoRoot: root, path: "Review.swift", staged: false, untracked: false, origPath: nil)
        let (window, view) = mount(ordinary)
        let web = webView(in: ordinary.webHostView)
        ordinary.setEditing(false)
        ordinary.setDiffStyle(.unified)
        var windows = [window]
        var tabs = [ordinary]
        defer {
            tabs.forEach { $0.pullRequest.detach() }
            windows.forEach {
                $0.orderOut(nil); $0.contentView = nil; $0.close()
            }
            NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: app)
        }
        wait("Default diff did not use horizontal scrolling") { wrapping(web, false) }
        let scrolling = lineGeometry(web)
        precondition(scrolling["height"] != nil, "Long line fixture did not render")
        let snapshot = ordinary.reviewSnapshot
        let saveBaseline = ordinary.saveBaseline
        precondition(saveBaseline != nil, "Worktree diff has no protected save baseline")
        if let snapshot { DiffReviewStore.shared.setReviewed(true, for: snapshot) }
        let host = ordinary.webHostView
        let button = wrapButton(in: view)
        button.performClick(nil)
        wait("Toolbar did not wrap long lines") { settings.diffWrapLines && wrapping(web, true) }
        let wrapped = lineGeometry(web)
        precondition((wrapped["height"] ?? 0) > (scrolling["height"] ?? 0) * 2, "Long Unicode/tab line did not visually wrap")
        precondition((wrapped["scrollWidth"] ?? 0) <= (wrapped["width"] ?? 0) + 1, "Wrapped line still overflows horizontally")
        precondition(button.state == .on && ordinary.webHostView === host, "Wrap toggle recreated the host or lost its state")
        precondition(ordinary.saveBaseline == saveBaseline, "Wrapping changed the protected save baseline")
        precondition(
            ordinary.reviewSnapshot == snapshot && snapshot.map(DiffReviewStore.shared.isReviewed) == true,
            "A display option invalidated exact-change review status")
        wait("Toolbar did not persist its setting") { TOML.parse(at: AppSettings.configURL)?["editor.diff-wrap-lines"]?.bool == true }

        let history = DiffTab(
            repoRoot: root, path: "Review.swift", staged: false, untracked: false,
            origPath: "Before.swift", commitHash: CommandLine.arguments[2])
        let (historyWindow, historyView) = mount(history)
        windows.append(historyWindow)
        tabs.append(history)
        let historyWeb = webView(in: history.webHostView)
        wait("New historical diff ignored the global setting") { wrapping(historyWeb, true) }
        precondition(!history.isEditable, "Historical diff became editable")

        let editorPane = SettingsEditorPane()
        editorPane.setCategory(.editor)
        let settingsWindow = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 500, height: 440),
            styleMask: [.borderless], backing: .buffered, defer: false)
        settingsWindow.isReleasedWhenClosed = false
        settingsWindow.contentViewController = editorPane
        settingsWindow.orderFront(nil)
        windows.append(settingsWindow)
        pump(0.1)
        let settingsSwitch = descendants(editorPane.view).compactMap { $0 as? NSSwitch }.first {
            $0.accessibilityLabel() == String(localized: "Wrap lines to diff width")
        }!
        let protectSavesSwitch = descendants(editorPane.view).compactMap { $0 as? NSSwitch }.first {
            $0.accessibilityLabel() == String(localized: "Protect against save conflicts")
        }!
        precondition(protectSavesSwitch.state == .on, "Editor lost its default save conflict protection")
        wait("Editor settings did not synchronize with the toolbar") { settingsSwitch.state == .on }
        settingsSwitch.performClick(nil)
        wait("Editor settings did not update both open diffs") {
            !settings.diffWrapLines && wrapping(web, false) && wrapping(historyWeb, false)
        }
        ordinary.setDiffStyle(.split)
        button.performClick(nil)
        wait("Split diff did not wrap") { wrapping(web, true) }
        precondition((lineGeometry(web)["height"] ?? 0) > (wrapped["height"] ?? 0), "Split-column width did not affect wrapping")

        ordinary.setEditing(true)
        wait("Diff editor did not attach") { evaluate(web, "window.__INSTANCE?.getEditor('Review.swift') != null") as? Bool == true }
        let initial = ordinary.web.newContent
        _ = evaluate(
            web,
            """
            window.wrapEditor = window.__INSTANCE.getEditor('Review.swift');
            window.wrapEditor.applyEdits([{range:{start:{line:0,character:0},end:{line:0,character:0}},newText:'// Unsaved wrapping draft\\n'}]);
            window.wrapEditor.setSelections([{start:{line:0,character:3},end:{line:0,character:9}}]);
            window.wrapSelection = JSON.stringify(window.wrapEditor.getState().selections);
            document.getElementById('diff-container').scrollTop = 55;
            """)
        wait("Editor did not publish unsaved content") {
            ordinary.isDirty && ordinary.unsavedText?.hasPrefix("// Unsaved wrapping draft") == true
        }
        let draft = ordinary.unsavedText
        let scroll = evaluate(web, "document.getElementById('diff-container').scrollTop") as? Double ?? 0
        settings.diffWrapLines = false
        wait("Editable diff did not switch to scrolling") { wrapping(web, false) }
        settings.diffWrapLines = true
        wait("Editable diff did not switch back to wrapping") { wrapping(web, true) }
        precondition(
            evaluate(
                web,
                "window.__INSTANCE.getEditor('Review.swift') === window.wrapEditor && JSON.stringify(window.wrapEditor.getState().selections) === window.wrapSelection && window.wrapEditor.canUndo"
            ) as? Bool == true,
            "Wrapping lost editor identity, selection, or undo history")
        precondition(
            ordinary.isDirty && ordinary.unsavedText == draft && ordinary.web.newContent == initial,
            "Wrapping replaced or saved the edit draft")
        precondition(
            abs((evaluate(web, "document.getElementById('diff-container').scrollTop") as? Double ?? 0) - scroll) < 2,
            "Wrapping moved an unaffected scroll anchor")

        for backend in TerminalBackend.allCases {
            settings.terminalBackend = backend
            settings.diffWrapLines = false
            wait("Diff rendering depended on a terminal backend") { wrapping(web, false) && wrapping(historyWeb, false) }
            settings.diffWrapLines = true
            wait("Diff wrapping did not apply with \(backend.rawValue)") { wrapping(web, true) && wrapping(historyWeb, true) }
        }

        wait("PR comments entry did not appear") { ordinary.canShowPullRequestComments }
        ordinary.showPullRequestComments()
        wait("PR comments diff did not load") {
            if case .ready = ordinary.pullRequestReviewState { return ordinary.pullRequestWeb.isReady }; return false
        }
        let commentsWeb = webView(in: ordinary.pullRequestWebHostView)
        wait("PR comments ignored wrapping") { wrapping(commentsWeb, true) }
        let commentsHost = ordinary.pullRequestWebHostView
        let reviewState = ordinary.pullRequestReviewState
        let commentNext = navigationButton(in: view, forward: true)
        wait("PR comments did not enable change navigation") { commentNext.isEnabled }
        let localSelection = selectedChange(web)
        jump(
            commentNext, in: commentsWeb, to: "deletions:10",
            showing: "let line10 = 10 // " + String(repeating: "tab\t中文🙂👩‍💻long_token_", count: 30))
        precondition(selectedChange(web) == localSelection, "PR navigation changed the hidden local diff selection")
        precondition(
            evaluate(commentsWeb, "window.__INSTANCE?.getEditor('Review.swift') == null") as? Bool == true,
            "PR comments became editable")
        wrapButton(in: view).performClick(nil)
        wait("PR toolbar did not synchronize all renderers") {
            wrapping(web, false) && wrapping(commentsWeb, false) && wrapping(historyWeb, false)
        }
        precondition(
            ordinary.pullRequestWebHostView === commentsHost && ordinary.pullRequestReviewState == reviewState
                && ordinary.unsavedText == draft, "PR wrapping replaced review data, host, or local draft")
        for width in [180.0, 240, 320] {
            window.setContentSize(NSSize(width: width, height: 560))
            for _ in 0 ..< 3 { view.layoutSubtreeIfNeeded(); pump() }
            precondition(!wrapButton(in: view).isHiddenOrHasHiddenAncestor, "Narrow PR toolbar lost its wrap button")
            let visible = descendants(view).compactMap { $0 as? NSControl }.filter { !$0.isHiddenOrHasHiddenAncestor && $0.frame.width > 0 }
            precondition(visible.allSatisfy { view.convert($0.bounds, from: $0).maxX <= width + 1 }, "PR toolbar escaped its pane")
        }
        ordinary.hidePullRequestComments()
        ordinary.setEditing(false)
        wait("Read-only diff did not show the final draft") { ordinary.web.newContent == draft }
        let external = "// Externally changed while the wrapped draft was open\n"
        let path = URL(fileURLWithPath: root).appendingPathComponent("Review.swift")
        try! external.write(to: path, atomically: true, encoding: .utf8)
        var conflicts = 0
        precondition(
            !ordinary.save { conflict, contents in
                conflicts += 1
                precondition(
                    conflict.current.text == external && contents == draft,
                    "Wrapped diff compared the wrong disk version or draft")
                return .keepDraft
            }, "Wrapped diff overwrote an external change without approval")
        precondition(
            conflicts == 1 && ordinary.unsavedText == draft && ordinary.saveBaseline == saveBaseline,
            "Save conflict handling lost the wrapped draft or its baseline")
        protectSavesSwitch.performClick(nil)
        precondition(!settings.protectEditorSaves && ordinary.save(), "Editor save protection gate did not apply to the wrapped diff")
        precondition(try! String(contentsOf: path, encoding: .utf8) == draft, "Unchecked save did not write the reviewed draft")
        protectSavesSwitch.performClick(nil)
        precondition(settings.protectEditorSaves, "Editor save protection gate did not re-enable")

        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            let localizedPane = SettingsEditorPane()
            localizedPane.setCategory(.editor)
            settingsWindow.contentViewController = localizedPane
            for _ in 0 ..< 3 { localizedPane.view.layoutSubtreeIfNeeded(); pump() }
            let localizedSwitch = descendants(localizedPane.view).compactMap { $0 as? NSSwitch }.first {
                $0.accessibilityLabel() == String(localized: "Wrap lines to diff width")
            }!
            var row: NSView? = localizedSwitch
            while !(row is SettingsRow) { row = row?.superview }
            let icon = descendants(row!).compactMap { $0 as? SettingsIconView }.first!
            precondition(icon.frame.size == NSSize(width: 32, height: 32), "Diff setting icon is not square")
            let bitmap = icon.bitmapImageRepForCachingDisplay(in: icon.bounds)!
            icon.cacheDisplay(in: icon.bounds, to: bitmap)
            let hasGlyph = (0 ..< bitmap.pixelsHigh).contains { y in
                (0 ..< bitmap.pixelsWide).contains { x in
                    let color = bitmap.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
                    return min(color.redComponent, color.greenComponent, color.blueComponent) > 0.85
                }
            }
            precondition(hasGlyph, "Diff setting icon has no visible symbol")
            let search = SettingsSearchIndex.results(for: "editor.diff-wrap-lines")
            precondition(
                search.count == 1 && search.first?.title == String(localized: "Wrap lines to diff width"),
                "Diff setting did not appear in localized search")
            for width in [180.0, 240, 320, 480, 820, 240, 820] {
                ordinary.setEditing(true)
                window.setContentSize(NSSize(width: width, height: 560))
                for _ in 0 ..< 3 { view.layoutSubtreeIfNeeded(); pump() }
                let visible = descendants(view).compactMap { $0 as? NSControl }.filter {
                    !$0.isHiddenOrHasHiddenAncestor && $0.frame.width > 0
                }
                let frames = visible.map { view.convert($0.bounds, from: $0) }
                precondition(
                    frames.allSatisfy { $0.minX >= -1 && $0.maxX <= width + 1 },
                    "Toolbar escaped pane bounds: \(language.rawValue) \(width) \(frames)")
                for index in frames.indices {
                    for other in frames.indices where index < other {
                        precondition(!frames[index].intersects(frames[other]), "Toolbar controls overlap: \(language.rawValue) \(width)")
                    }
                }
                let localizedButton = wrapButton(in: view)
                precondition(
                    !navigationButton(in: view, forward: false).isEnabled && !navigationButton(in: view, forward: true).isEnabled,
                    "Edit mode left change navigation enabled")
                // SF Symbol controls add optical insets outside the layout rectangle.
                precondition(
                    localizedButton.alignmentRect(forFrame: localizedButton.frame).size == NSSize(width: 24, height: 24),
                    "Wrap entry lost its square layout bounds: \(language.rawValue), \(width), \(localizedButton.frame)")
                let options = descendants(view).compactMap { $0 as? NSButton }.first {
                    $0.accessibilityLabel() == String(localized: "Diff Options")
                }!
                if width == 180 {
                    precondition(!options.isHiddenOrHasHiddenAncestor, "Narrow pane has no native overflow menu")
                    let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
                    item.tag = 7
                    options.superview!.superview!.perform(NSSelectorFromString("optionSelected:"), with: item)
                    precondition(ordinary.diffStyle == .split, "Overflow menu failed to apply split layout")
                }
            }
        }
        ordinary.setEditing(false)
        AppLocalization.apply(.english)
        verifyNormalizationReload(root)
        verifyChangeNavigation(root)
        if let directory = ProcessInfo.processInfo.environment["ZSHELL_DIFF_WRAP_GUI_DIRECTORY"] {
            let pane = SettingsEditorPane()
            pane.setCategory(.editor)
            settingsWindow.contentViewController = pane
            window.setContentSize(NSSize(width: 640, height: 560))
            historyWindow.setContentSize(NSSize(width: 640, height: 560))
            window.setFrameOrigin(NSPoint(x: 90, y: 170))
            historyWindow.setFrameOrigin(NSPoint(x: 750, y: 170))
            settingsWindow.setFrameOrigin(NSPoint(x: 90, y: 20))
            settings.diffWrapLines = true
            window.title = "Diff Wrapping"
            historyWindow.title = "Historical Diff Wrapping"
            settingsWindow.title = "Editor Settings"
            let ready = URL(fileURLWithPath: directory).appendingPathComponent("ready")
            try! String(ProcessInfo.processInfo.processIdentifier).write(to: ready, atomically: true, encoding: .utf8)
            while !FileManager.default.fileExists(atPath: URL(fileURLWithPath: directory).appendingPathComponent("done").path) { pump(0.1) }
        }
        withExtendedLifetime(historyView) {}
        print(
            "Native diff wrapping: toolbar/settings synchronization, Unicode/tab line geometry, unified/split/edit/history/PR, draft/selection/undo/review preservation, config persistence, and 17-language narrow layout passed"
        )
    }
}
