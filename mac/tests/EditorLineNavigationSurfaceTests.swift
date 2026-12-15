import AppKit
import STTextView
@testable import zshell

@main
@MainActor
struct EditorLineNavigationSurfaceTests {
    private static var checks = 0

    static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        QuickTerminalOffscreen.install()
        var completed = false
        var failure: Error?
        Task { @MainActor in
            do { try await run() } catch { failure = error }
            completed = true
        }
        let deadline = Date().addingTimeInterval(50)
        while !completed && Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
        if let failure { fputs("FAIL: \(failure)\n", stderr); exit(1) }
        guard completed else { fputs("FAIL: Editor line navigation timed out\n", stderr); exit(1) }
        print("PASS: \(checks) production editor line navigation surface checks")
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw NSError(domain: message, code: 1) }
        checks += 1
        print("PASS: \(message)")
    }

    private static func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private static func run() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let path = root.appendingPathComponent("Sources/fixture.txt")
        try FileManager.default.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        let baseline = "😀中文\r\nsecond\r\nthird\r\n"
        try baseline.write(to: path, atomically: true, encoding: .utf8)
        SessionStore.save([])
        let manager = TerminalManager()
        manager.projects.forEach { $0.terminateAll() }
        let project = Project(fallbackName: "Editor", manager: manager, createInitialSession: false)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        let file = FileTab(path: path.path)
        defer { project.terminateAll(); file.close() }
        for _ in 0 ..< 200 {
            if case .text = file.content { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .text = file.content else { throw NSError(domain: "File failed to load", code: 1) }
        let tab = PaneTab(content: .file(file))
        project.append(tab)
        let editor = SourceEditorController(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: true, isFocused: false, onFocused: {}, onSplit: { _ in })
        guard let textView = editor.scrollView.documentView as? STTextView else {
            throw NSError(domain: "Editor has no STTextView", code: 1)
        }
        let window = NSWindow(
            contentRect: QuickTerminalOffscreen.frame(NSRect(x: 0, y: 0, width: 700, height: 460)),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-editor-line-test")
        window.contentView = editor.scrollView
        manager.attach(to: window)
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        try await settle()
        try check(manager.canGoToLine, "Mounted source editor exposes Go to Line")
        try check(
            AppCommand.goToLine.defaultShortcut == CommandShortcut(character: "g", modifiers: .control), "Default shortcut uses Control-G")
        let palette = PaletteCommand.editorLineNavigationCommands(for: manager)
        try check(palette.count == 1 && palette[0].appCommand == .goToLine, "Command palette routes the file navigation command")
        let customShortcut = CommandShortcut(character: "l", modifiers: [.control, .option])
        try check(AppSettings.shared.setCommandShortcut(customShortcut, for: .goToLine) == nil, "Go to Line accepts a custom shortcut")
        let configured = palette[0].configured(using: AppSettings.shared)
        try check(configured?.shortcut == customShortcut.displayString, "The palette displays the custom navigation shortcut")
        AppSettings.shared.restoreDefaultCommandShortcut(for: .goToLine)
        AppMenuController.shared.install()
        func menuItem(in menu: NSMenu) -> NSMenuItem? {
            for item in menu.items {
                if item.title == AppCommand.goToLine.title { return item }
                if let submenu = item.submenu, let found = menuItem(in: submenu) { return found }
            }
            return nil
        }
        guard let menu = NSApp.mainMenu, let lineMenuItem = menuItem(in: menu) else {
            throw NSError(domain: "Go to Line is missing from the application menu", code: 1)
        }
        try check(
            lineMenuItem.keyEquivalent == "g" && lineMenuItem.keyEquivalentModifierMask == .control,
            "The native menu installs Control-G")

        func sheet() throws -> NSWindow {
            guard let sheet = window.attachedSheet else { throw NSError(domain: "Missing Go to Line sheet", code: 1) }
            return sheet
        }
        func lineField() throws -> NSTextField {
            guard let content = try sheet().contentView,
                let field = descendants(content).first(where: { $0.identifier?.rawValue == "editor-line-number" }) as? NSTextField
            else { throw NSError(domain: "Missing line field", code: 1) }
            return field
        }
        func enter(_ value: String) async throws {
            guard let content = try sheet().contentView,
                let go = descendants(content).compactMap({ $0 as? NSButton }).first(where: { $0.title == AppCommand.goToLine.title })
            else { throw NSError(domain: "Missing Go to Line button", code: 1) }
            try lineField().stringValue = value
            go.performClick(nil)
            try await settle()
        }
        func cancel() async throws {
            let panel = try sheet()
            guard let content = panel.contentView,
                let button = descendants(content).compactMap({ $0 as? NSButton }).first(where: { $0.keyEquivalent == "\u{1b}" })
            else { throw NSError(domain: "Missing cancel button", code: 1) }
            button.performClick(nil)
            try await settle()
        }
        func key(_ character: String, code: UInt16) async throws {
            let panel = try sheet()
            guard
                let event = NSEvent.keyEvent(
                    with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: panel.windowNumber, context: nil, characters: character, charactersIgnoringModifiers: character,
                    isARepeat: false, keyCode: code)
            else { throw NSError(domain: "Could not create sheet keyboard event", code: 1) }
            if !panel.performKeyEquivalent(with: event) {
                guard let responder = panel.firstResponder as? NSTextView else {
                    throw NSError(domain: "Navigation field has no native field editor", code: 1)
                }
                responder.keyDown(with: event)
            }
            try await settle()
        }

        textView.textSelection = NSRange(location: 2, length: 2)
        guard
            let menuEvent = NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .control, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "g", charactersIgnoringModifiers: "g",
                isARepeat: false, keyCode: 5)
        else { throw NSError(domain: "Could not create menu shortcut event", code: 1) }
        try check(menu.performKeyEquivalent(with: menuEvent), "Native Control-G opens Go to Line")
        try await settle()
        try await enter("9999")
        try check(
            window.attachedSheet != nil && textView.textSelection == NSRange(location: 2, length: 2),
            "Invalid input preserves selection and keeps sheet open")
        let error = try sheet().contentView.flatMap { descendants($0).first(where: { $0.identifier?.rawValue == "editor-line-error" }) }
        try check(error?.isHidden == false, "Invalid line shows an inline validation message")
        AppLocalization.apply(.simplifiedChinese)
        try await settle()
        let localizedSheet = try sheet()
        let localizedViews = descendants(localizedSheet.contentView!)
        let localizedField = localizedViews.first(where: { $0.identifier?.rawValue == "editor-line-number" }) as? NSTextField
        let localizedError = localizedViews.first(where: { $0.identifier?.rawValue == "editor-line-error" }) as? NSTextField
        try check(
            localizedField?.placeholderString == "行号" && localizedError?.stringValue == "请输入从 1 开始的有效行号。"
                && localizedViews.compactMap { $0 as? NSButton }.contains { $0.title == "跳转到行" },
            "Open navigation sheet refreshes its labels and validation when the app language changes")
        AppLocalization.apply(.english)
        try await settle()
        try await cancel()
        try check(
            window.attachedSheet == nil && textView.textSelection == NSRange(location: 2, length: 2),
            "Cancel closes the sheet without moving selection")

        manager.showGoToLine()
        try await settle()
        try lineField().stringValue = "3"
        try await key("\r", code: 36)
        try check(
            textView.textSelection == NSRange(location: 14, length: 0), "CRLF and Unicode line positions use the editor's UTF-16 offsets")
        let diskText = try String(contentsOf: path, encoding: .utf8)
        try check(!file.isDirty && diskText == baseline, "Navigation leaves file contents and dirty state unchanged")
        manager.showGoToLine()
        try await settle()
        try await key("\u{1b}", code: 53)
        try check(
            window.attachedSheet == nil && textView.textSelection == NSRange(location: 14, length: 0),
            "Escape cancels navigation without moving the caret")
        window.makeFirstResponder(textView)
        manager.toggleCommandPalette()
        manager.dismissCommandPalette()
        palette[0].action()
        manager.restoreFocusAfterCommandPalette()
        try await settle()
        try check(window.attachedSheet != nil, "A palette handoff retains the mounted source editor target")
        try await cancel()
        textView.textSelection = NSRange(location: 0, length: 0)
        textView.insertText("unsaved\n")
        try check(file.isDirty, "Production editor keeps an unsaved inserted line")
        manager.showGoToLine()
        try await settle()
        try await enter("2")
        try check(textView.textSelection == NSRange(location: 8, length: 0), "Line navigation reads the current unsaved buffer")
        manager.showGoToLine()
        try await settle()
        try await enter("5")
        try check(textView.textSelection == NSRange(location: file.text.utf16.count, length: 0), "Trailing empty line remains navigable")
        textView.textSelection = NSRange(location: 0, length: file.text.utf16.count)
        textView.insertText("")
        manager.showGoToLine()
        try await settle()
        try await enter("1")
        try check(
            window.attachedSheet == nil && textView.textSelection == NSRange(location: 0, length: 0),
            "An empty document retains its first navigable line")

        guard let gutter = textView.gutterView else { throw NSError(domain: "Missing editor gutter", code: 1) }
        for (text, number, offset) in [
            ("alpha\rbeta\u{2028}gamma\u{2029}", 3, 17),
            ("a\u{85}b\nc", 2, 4),
            ("a\u{c}", 2, 2), ("a\u{85}", 2, 2), ("a\u{2028}", 2, 2),
        ] {
            let marker = STGutterMarker(lineNumber: number)
            gutter.addMarker(marker)
            defer { gutter.removeMarker(lineNumber: number) }
            textView.insertText(text)
            textView.textSelection = NSRange(location: 0, length: 0)
            try await settle()
            let expected = NSRange(location: offset, length: 0)
            let caret = window.convertFromScreen(textView.firstRect(forCharacterRange: expected, actualRange: nil))
            let label = marker.view.convert(marker.view.bounds, to: nil)
            try check(
                marker.view.window === window && (caret.minY ... caret.maxY).contains(label.midY),
                "Gutter line \(number) aligns with UTF-16 offset \(offset) in \(text.debugDescription)")
            manager.showGoToLine()
            try await settle()
            try await enter(String(number))
            try check(
                window.attachedSheet == nil && textView.textSelection == expected,
                "Go to Line reaches gutter line \(number) in \(text.debugDescription)")
            manager.showGoToLine()
            try await settle()
            try check(try lineField().stringValue == String(number), "The sheet prefills the gutter number in \(text.debugDescription)")
            try await cancel()
            textView.textSelection = NSRange(location: 0, length: text.utf16.count)
        }
        textView.insertText("unsaved\n" + baseline)

        textView.isEditable = false
        manager.showGoToLine()
        try await settle()
        try await enter("1")
        try check(textView.textSelection == NSRange(location: 0, length: 0), "Read-only source permits caret navigation")
        textView.isEditable = true
        AppSettings.shared.setCommandEnabled(false, for: .goToLine)
        try check(
            !manager.canGoToLine && PaletteCommand.editorLineNavigationCommands(for: manager).isEmpty,
            "Disabled command removes menu availability and palette entry")
        manager.showGoToLine()
        try check(window.attachedSheet == nil, "Disabled command cannot present a navigation sheet")
        AppSettings.shared.setCommandEnabled(true, for: .goToLine)
        manager.showGoToLine()
        try await settle()
        AppSettings.shared.setCommandEnabled(false, for: .goToLine)
        try await enter("3")
        try check(
            window.attachedSheet == nil && textView.textSelection == NSRange(location: 0, length: 0),
            "Disabling during entry cancels the pending navigation")
        AppSettings.shared.setCommandEnabled(true, for: .goToLine)

        manager.showGoToLine()
        try await settle()
        let sourcePaneID = tab.focusedPaneID
        let splitPane = Pane(content: .file(file))
        tab.split(splitPane, toward: .right)
        try await enter("3")
        try check(
            window.attachedSheet == nil && textView.textSelection == NSRange(location: 0, length: 0),
            "Changing split-pane focus invalidates the original editor target")
        tab.removePane(splitPane.id)
        tab.focusedPaneID = sourcePaneID

        manager.showGoToLine()
        try await settle()
        let other = Project(fallbackName: "Other", manager: manager, createInitialSession: false)
        manager.projects.append(other)
        manager.selectedProjectID = other.id
        try await enter("3")
        try check(
            window.attachedSheet == nil && textView.textSelection == NSRange(location: 0, length: 0),
            "Changing projects invalidates the captured editor target")
        try check(!manager.canGoToLine, "Project without a file has no line navigation")
        palette[0].action()
        try check(window.attachedSheet == nil, "A stale palette command cannot open against the new project")
        manager.selectedProjectID = project.id
        file.editorView = nil
        try check(!manager.canGoToLine, "Unmounted or loading editor has no navigation entry")
        file.editorView = editor.scrollView
        manager.showGoToLine()
        try await settle()
        let otherTab = PaneTab(content: .file(file))
        project.append(otherTab)
        try await enter("3")
        try check(
            window.attachedSheet == nil && textView.textSelection == NSRange(location: 0, length: 0),
            "Changing tabs invalidates the original target even for the same file")
        project.selectedTabID = tab.id
        let markdownPath = root.appendingPathComponent("fixture.md")
        try "# Heading\nBody\n".write(to: markdownPath, atomically: true, encoding: .utf8)
        let markdownFile = FileTab(path: markdownPath.path)
        defer { markdownFile.close() }
        for _ in 0 ..< 200 {
            if case .text = markdownFile.content { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let markdownTab = PaneTab(content: .file(markdownFile))
        project.append(markdownTab)
        let viewer = FileViewerContainerView(file: markdownFile)
        viewer.frame = editor.scrollView.frame
        window.contentView = viewer
        func showMarkdown(source: Bool) {
            viewer.update(
                font: .monospacedSystemFont(ofSize: 13, weight: .regular), palette: .theme(dark: false),
                wrapLines: true, isFocused: false, showsSource: source, onFocused: {}, onSplit: { _ in })
        }
        showMarkdown(source: false)
        try await settle()
        try check(!manager.canGoToLine, "Rendered Markdown has no source line navigation entry")
        showMarkdown(source: true)
        try await settle()
        try check(manager.canGoToLine, "Switching Markdown to source enables Go to Line")
        manager.showGoToLine()
        try await settle()
        let previousSelection = markdownFile.editorState.selectionLocation
        showMarkdown(source: false)
        try await enter("2")
        try check(
            window.attachedSheet == nil && markdownFile.editorState.selectionLocation == previousSelection,
            "A Markdown preview switch invalidates the pending source target")
        project.selectedTabID = tab.id
        window.contentView = editor.scrollView
        editor.scrollView.isHidden = true
        try check(!manager.canGoToLine, "Hidden source editor has no navigation entry")
        editor.scrollView.isHidden = false
        try verifyDraftSelection(in: textView, window: window, manager: manager, project: project, other: other, root: root)
        let saved = try String(contentsOf: path, encoding: .utf8)
        try check(saved == baseline && file.isDirty, "Capturing editor text leaves the saved file and its dirty state unchanged")
        let safelyOffscreen = QuickTerminalOffscreen.isSafe() && !NSApp.isActive
        if !safelyOffscreen {
            print(
                "OFFSCREEN: active=\(NSApp.isActive) frontmost=\(NSWorkspace.shared.frontmostApplication?.processIdentifier ?? -1) pid=\(getpid())"
            )
            for window in NSApp.windows where window.isVisible {
                print(
                    "OFFSCREEN: \(type(of: window)) \(window.identifier?.rawValue ?? "") frame=\(window.frame) ignoresMouse=\(window.ignoresMouseEvents) key=\(window.isKeyWindow) main=\(window.isMainWindow)"
                )
            }
            let windows =
                CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
            for record in windows where (record[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == getpid() {
                print("OFFSCREEN: \(record)")
            }
        }
        try check(safelyOffscreen, "All native test windows remain offscreen without activating the app")
    }

    private static func verifyDraftSelection(
        in editor: STTextView, window: NSWindow, manager: TerminalManager, project: Project, other: Project, root: URL
    ) throws {
        let controller = AgentContextDraftController.shared
        let draft = project.agentContextDraft
        let clipboard = NSPasteboard.general.changeCount
        guard case .file(let file) = project.focusedContent else { throw NSError(domain: "Missing source pane", code: 1) }
        project.customDirectory = root.path
        let event = NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        func menuItem() -> NSMenuItem? {
            let menu = editor.menu(for: event)
            menu?.update()
            return menu?.items.first { $0.identifier?.rawValue == "zshell-draft-selection" }
        }
        func invoke(_ item: NSMenuItem?) throws {
            guard let item, let action = item.action, item.isEnabled, NSApp.sendAction(action, to: item.target, from: item) else {
                throw NSError(domain: "Missing editor draft menu action", code: 1)
            }
        }
        let selection = NSRange(location: 8, length: 14)
        editor.textSelection = NSRange(location: 0, length: 0)
        try check(menuItem() == nil, "An insertion point cannot add an excerpt")
        let caret = editor.textLayoutManager.textSelections
        editor.textSelection = selection
        editor.textLayoutManager.textSelections += caret
        try check(menuItem() == nil, "Multiple selections cannot silently add a partial excerpt")
        editor.textSelection = selection
        let remote = Project(
            fallbackName: "Remote", manager: manager,
            location: .ssh(endpoint: try SSHEndpoint(host: "fixture.invalid"), remoteDirectory: root.path), createInitialSession: false)
        remote.customDirectory = root.path
        remote.append(PaneTab(content: .file(file)))
        manager.projects.append(remote)
        manager.selectedProjectID = remote.id
        try check(menuItem() == nil, "A remote project cannot capture a local editor with the same root")
        manager.selectedProjectID = project.id
        manager.projects.removeAll { $0 === remote }
        editor.isEditable = false
        AppSettings.shared.setCommandEnabled(false, for: .goToLine)
        try invoke(menuItem())
        AppSettings.shared.setCommandEnabled(true, for: .goToLine)
        editor.isEditable = true
        let expected = "\"Sources/fixture.txt\":2-3\n😀中文\r\nsecond\r\n"
        try check(
            controller.panel?.isVisible == true && controller.editor.string.matchesEditorText(expected)
                && draft.text.matchesEditorText(expected) && draft.sources.first?.title == "\"Sources/fixture.txt\":2-3",
            "The draft includes the relative path, unsaved line numbers, Unicode and the selected CRLF endings")
        controller.close()

        editor.textSelection = NSRange(location: 1, length: 4)
        try invoke(menuItem())
        let combined = expected + "\n\n\"Sources/fixture.txt\":1\nnsav"
        try check(draft.text == combined && draft.sources.count == 2, "An unsaved partial line appends without adjacent text")
        controller.close()

        let stale = menuItem()
        AppSettings.shared.setCommandEnabled(false, for: .agentContextDraft)
        try check(menuItem() == nil && manager.canGoToLine, "Disabling drafts preserves Go to Line")
        try invoke(stale)
        AppSettings.shared.setCommandEnabled(true, for: .agentContextDraft)
        manager.selectedProjectID = other.id
        try invoke(stale)
        manager.selectedProjectID = project.id
        project.customDirectory = root.appendingPathComponent("Sources").path
        try invoke(stale)
        project.customDirectory = root.appendingPathComponent("tmp").path
        try check(menuItem() == nil, "An editor outside the project cannot add a selection")
        project.customDirectory = root.path
        let originalPath = file.path
        file.updatePath(root.appendingPathComponent("renamed.txt").path)
        try invoke(stale)
        file.updatePath(originalPath)
        let originalEditor = file.editorView
        file.editorView = nil
        try invoke(stale)
        file.editorView = originalEditor
        editor.textSelection = selection
        try invoke(stale)
        editor.textSelection = NSRange(location: 1, length: 4)
        editor.insertText("EDIT")
        editor.textSelection = NSRange(location: 1, length: 4)
        try invoke(stale)
        try check(
            controller.panel?.isVisible == false && draft.text == combined && other.agentContextDraft.text.isEmpty,
            "Stale actions reject changed commands, projects, roots, paths, editors, selections and same-length text edits")

        let overLimit = String(repeating: "😀", count: AgentContextDraft.maximumBytes / 4)
        editor.textSelection = NSRange(location: 0, length: editor.textContentManager.length)
        editor.insertText(overLimit)
        editor.textSelection = NSRange(location: 0, length: overLimit.utf16.count)
        try invoke(menuItem())
        try check(
            controller.panel?.isVisible == true && draft.text == combined && draft.sources.count == 2,
            "The UTF-8 limit includes the path header and preserves earlier sources without truncation")
        controller.close()
        try check(NSPasteboard.general.changeCount == clipboard, "Draft capture does not write to the clipboard")
    }
}
