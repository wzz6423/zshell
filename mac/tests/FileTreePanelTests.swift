import AppKit
@testable import zshell

@MainActor
private final class FileTreeHoverFixtureWindow: NSWindow {
    var pointer = NSPoint(x: -100, y: -100)
    var fixtureKey = false
    override var mouseLocationOutsideOfEventStream: NSPoint { pointer }
    override var isKeyWindow: Bool { fixtureKey }
}

@MainActor
private final class FileTreeDragFixture: NSObject, NSDraggingInfo {
    let draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggingLocation = NSPoint.zero
    var draggedImageLocation = NSPoint.zero
    nonisolated var draggedImage: NSImage? { nil }
    let draggingPasteboard: NSPasteboard
    var draggingSource: Any?
    var draggingSequenceNumber = 1
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    init(url: URL, window: NSWindow) {
        draggingDestinationWindow = window
        draggingPasteboard = NSPasteboard(name: .init("zshell-file-tree-test-" + UUID().uuidString))
        super.init()
        draggingPasteboard.writeObjects([url as NSURL])
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}
    nonisolated override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func resetSpringLoading() {}
    func enumerateDraggingItems(
        options: NSDraggingItemEnumerationOptions, for view: NSView?, classes: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}
}

@MainActor
private final class FileTreePanelProbe {
    private var manager: TerminalManager!
    private var panel: AppKitFileTreePanel!
    private var window: NSWindow!
    private var table: NSTableView!
    private var checks = 0
    private let fixture = URL(fileURLWithPath: CommandLine.arguments[2])

    func start() throws {
        setbuf(stdout, nil)
        check(TerminalManager.activeWindowManager != nil, "Initial workspace exists")
        manager = TerminalManager()
        let target = fixture.appendingPathComponent("target")
        let fm = FileManager.default
        try fm.createDirectory(at: target.appendingPathComponent("folder"), withIntermediateDirectories: true)
        try Data("child".utf8).write(to: target.appendingPathComponent("folder/child.txt"))
        let longName = "very-long-中文-file-name-" + String(repeating: "abc", count: 55) + ".txt"
        try Data("long".utf8).write(to: target.appendingPathComponent(longName))
        let ordinary = target.appendingPathComponent("ordinary.txt")
        try Data("original".utf8).write(to: ordinary)
        manager.selectedProject?.customDirectory = target.path
        manager.syncFileTree()
        wait("Initial local rows") { self.manager.fileTree.items.count == 3 }

        let git = GitStatusModel()
        panel = AppKitFileTreePanel(frame: NSRect(x: 0, y: 0, width: 200, height: 500))
        panel.configure(manager: manager, git: git)
        panel.update(rootBadge: nil, currentFilePath: nil, fontScale: 1, openSearchResult: { _ in })
        window = FileTreeHoverFixtureWindow(contentRect: panel.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = panel
        manager.attach(to: window)
        window.orderFront(nil)
        settle()
        table = descendants(panel).compactMap { $0 as? NSTableView }.first
        check(table != nil && table.numberOfRows == 3, "NSTableView contains local rows")
        check(QuickTerminalOffscreen.isSafe(), "Offscreen and focus isolation")
        func rowGeometry(_ name: String) -> (cell: NSRect, disclosure: NSRect, icon: NSRect, label: NSRect) {
            guard let cell = table.view(atColumn: 0, row: row(name), makeIfNecessary: true),
                let label = cell.subviews.compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == name })
            else { fail("File row geometry: \(name)") }
            cell.layoutSubtreeIfNeeded()
            let images = cell.subviews.compactMap { $0 as? NSImageView }
            check(images.count == 2, "Disclosure and file icon slots exist: \(name)")
            return (
                cell.convert(cell.bounds, to: panel), images[0].convert(images[0].bounds, to: panel),
                images[1].convert(images[1].bounds, to: panel), label.convert(label.bounds, to: panel)
            )
        }
        let rootDirectory = rowGeometry("folder")
        let rootFile = rowGeometry("ordinary.txt")
        check(manager.fileTree.items[row("folder")].depth == 0, "Root directory uses zero indentation depth")
        check((8 ... 12).contains(rootDirectory.disclosure.minX), "Root disclosure stays within 8–12pt of panel edge")
        check(abs(rootDirectory.cell.minX - 6) < 0.5, "Selection row has only the explicit scroll inset")
        check(
            abs(rootDirectory.icon.minX - rootFile.icon.minX) < 0.5
                && abs(rootDirectory.label.minX - rootFile.label.minX) < 0.5, "Root file and directory columns align")
        print(
            "File tree geometry: row=\(rootDirectory.cell.minX)pt disclosure=\(rootDirectory.disclosure.minX)pt icon=\(rootDirectory.icon.minX)pt name=\(rootDirectory.label.minX)pt"
        )
        let importButton = descendants(panel).compactMap { $0 as? NSButton }.first {
            $0.accessibilityLabel() == "Import Files…"
        }
        check(importButton?.isEnabled == true && importButton?.isHidden == false, "Import toolbar enabled")
        guard let header = importButton?.superview,
            let title = header.subviews.compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == manager.fileTree.rootName }),
            let path = header.subviews.compactMap({ $0 as? NSTextField }).first(where: { $0.stringValue == manager.fileTree.rootSubtitle })
        else { fail("File header labels") }
        let toolbar = header.subviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }
        func checkHeader(wrapped: Bool, _ context: String) {
            let titleFrame = title.convert(title.bounds, to: panel)
            let pathFrame = path.convert(path.bounds, to: panel)
            let frames = toolbar.map { $0.convert($0.bounds, to: panel) }
            check(pathFrame.maxY <= titleFrame.minY, "Path appears above directory name: \(context)")
            check(
                frames.allSatisfy {
                    $0.minX >= 0 && $0.maxX <= panel.bounds.width
                        && $0.maxY <= header.frame.maxY
                }, "Toolbar stays within header: \(context)")
            check(frames.allSatisfy { abs($0.midY - frames[0].midY) < 0.5 }, "Toolbar icons align: \(context)")
            let icons = toolbar.map { button in
                button.convert(button.cell!.imageRect(forBounds: button.bounds), to: panel)
            }
            let iconSizes = icons.map { max($0.width, $0.height) }
            check(
                zip(icons, frames).allSatisfy { $1.contains($0) }
                    && iconSizes.allSatisfy { abs($0 - iconSizes[0]) < 0.01 },
                "Toolbar images share a visible size and fit their controls: \(context)")
            if wrapped {
                check(frames.allSatisfy { $0.minY > titleFrame.maxY }, "Toolbar wraps below both labels: \(context)")
            } else {
                check(frames.allSatisfy { abs($0.midY - titleFrame.midY) < 0.5 }, "Toolbar aligns with directory name: \(context)")
                check(
                    frames.allSatisfy { $0.minX >= max(titleFrame.maxX, pathFrame.maxX) },
                    "Inline toolbar does not overlap labels: \(context)")
            }
        }
        checkHeader(wrapped: true, "200px long path")
        for scale: CGFloat in [1, 1.5] {
            window.setContentSize(NSSize(width: 420, height: 500))
            panel.update(
                rootBadge: ("worktree", "Following a worktree"), currentFilePath: nil,
                fontScale: scale, openSearchResult: { _ in })
            path.stringValue = "/fixture/target"
            panel.layoutSubtreeIfNeeded()
            checkHeader(wrapped: false, "420px scale \(scale)")
            window.setContentSize(NSSize(width: 180, height: 500))
            path.stringValue = "/fixture/long-repository-name"
            panel.needsLayout = true
            panel.layoutSubtreeIfNeeded()
            checkHeader(wrapped: true, "180px scale \(scale)")
        }
        window.setContentSize(NSSize(width: 200, height: 500))
        panel.update(rootBadge: nil, currentFilePath: nil, fontScale: 1, openSearchResult: { _ in })
        settle()
        check(AppSettings.shared.fileTreeDragImport, "Drag import defaults to enabled")
        for language in [AppLanguage.english, .german, .arabic, .simplifiedChinese] {
            AppLocalization.apply(language)
            panel.update(rootBadge: nil, currentFilePath: nil, fontScale: 1.5, openSearchResult: { _ in })
            settle()
            let buttons = descendants(panel).compactMap { $0 as? NSButton }.filter { !$0.isHiddenOrHasHiddenAncestor }
            check(
                buttons.allSatisfy {
                    $0.frame.width > 0 && $0.frame.minX >= 0
                        && $0.frame.maxX <= ($0.superview?.bounds.width ?? 0)
                }, "200px localized toolbar fits: \(language)")
            let row = self.row(longName)
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { fail("Long-name row") }
            cell.layoutSubtreeIfNeeded()
            let labels = descendants(cell).compactMap { $0 as? NSTextField }.filter { !$0.isHidden }
            check(
                labels.contains { $0.stringValue == longName && $0.frame.width > 0 && $0.lineBreakMode == .byTruncatingTail },
                "Long filename remains accessible and truncates: \(language)")
            check(cell.accessibilityLabel()?.contains(longName) == true, "Full filename in accessibility label")
        }
        AppLocalization.apply(.english)
        panel.update(rootBadge: nil, currentFilePath: nil, fontScale: 1, openSearchResult: { _ in })
        settle()

        let folderRow = row("folder")
        table.selectRowIndexes(IndexSet(integer: folderRow), byExtendingSelection: false)
        key(124)
        wait("Right arrow expands folder") { self.manager.fileTree.items.contains { $0.name == "child.txt" } }
        let child = rowGeometry("child.txt")
        let expandedDirectory = rowGeometry("folder")
        check(
            abs(child.icon.minX - expandedDirectory.icon.minX - 12) < 0.5
                && abs(child.label.minX - expandedDirectory.label.minX - 12) < 0.5, "Child icon and name keep 12pt indentation")
        check(manager.fileTreeImportDirectory == target.appendingPathComponent("folder").path, "Directory selection sets import target")
        key(124)
        check(manager.fileTree.items[table.selectedRow].name == "child.txt", "Right arrow selects first child")
        key(123)
        check(manager.fileTree.items[table.selectedRow].name == "folder", "Left arrow selects parent")
        key(123)
        wait("Left arrow collapses folder") { !self.manager.fileTree.items.contains { $0.name == "child.txt" } }
        let folderCell = table.view(atColumn: 0, row: row("folder"), makeIfNecessary: true)!
        check(folderCell.accessibilityPerformPress(), "Accessibility press is handled")
        wait("Accessibility press expands folder") { self.manager.fileTree.items.contains { $0.name == "child.txt" } }

        try checkRelativePaths(in: target)

        table.selectRowIndexes(IndexSet(integer: row("ordinary.txt")), byExtendingSelection: false)
        manager.performPanelCommand(.renameFile)
        let rename = editField()
        check(
            abs(rename.convert(rename.bounds, to: panel).minX - rootFile.label.minX) < 0.5,
            "Rename field aligns with the file name column")
        type("cancelled.txt", into: rename)
        _ = panel.control(rename, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        settle()
        check(
            fm.fileExists(atPath: ordinary.path) && !fm.fileExists(atPath: target.appendingPathComponent("cancelled.txt").path),
            "Escape cancels rename")
        check(descendants(table).compactMap { $0 as? NSTextField }.allSatisfy { !$0.isEditable }, "Cancelled editor is removed")

        manager.performPanelCommand(.renameFile)
        let committedRename = editField()
        type("renamed.txt", into: committedRename)
        _ = panel.control(committedRename, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        wait("Enter commits rename") { self.manager.fileTree.items.contains { $0.name == "renamed.txt" } }
        check(
            fm.fileExists(atPath: target.appendingPathComponent("renamed.txt").path) && !fm.fileExists(atPath: ordinary.path),
            "Rename moved production file")

        manager.fileTree.beginNewFile(in: target.path)
        let cancelledDraft = editField()
        type("cancelled-draft.txt", into: cancelledDraft)
        _ = panel.control(cancelledDraft, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        settle()
        check(
            manager.fileTree.draft == nil && !fm.fileExists(atPath: target.appendingPathComponent("cancelled-draft.txt").path),
            "Escape cancels draft")

        manager.fileTree.beginNewFile(in: target.path)
        let draft = editField()
        type("created.txt", into: draft)
        try Data("refresh".utf8).write(to: target.appendingPathComponent("background-refresh.txt"))
        manager.fileTree.sync(root: target.path)
        wait("Background refresh adds row during edit") { self.manager.fileTree.items.contains { $0.name == "background-refresh.txt" } }
        let restoredDraft = editField()
        check(restoredDraft.stringValue == "created.txt", "Background listing preserves input")
        _ = panel.control(restoredDraft, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
        wait("Enter commits file draft") { self.manager.fileTree.items.contains { $0.name == "created.txt" } }
        check(fm.fileExists(atPath: target.appendingPathComponent("created.txt").path), "Draft creates production file")
        manager.fileContentSearch.activate()
        wait("Search replaces tree") { self.descendants(self.panel).contains { $0 is FileContentSearchPanel } }
        manager.fileContentSearch.deactivate()
        wait("Tree returns after search") { !self.descendants(self.panel).contains { $0 is FileContentSearchPanel } }
        check(table.numberOfRows == manager.fileTree.items.count, "Search round trip preserves rows")

        let other = TerminalManager()
        let otherRoot = fixture.appendingPathComponent("other-target")
        try fm.createDirectory(at: otherRoot, withIntermediateDirectories: false)
        other.selectedProject?.customDirectory = otherRoot.path
        other.syncFileTree()
        check(manager.fileTree !== other.fileTree, "Each manager owns a separate model")
        check(manager.fileTree.rootPath == target.path && other.fileTree.rootPath == otherRoot.path, "Independent workspace roots")

        let source = fixture.appendingPathComponent("drop-source.txt")
        try Data("dropped".utf8).write(to: source)
        let drag = FileTreeDragFixture(url: source, window: window)
        let settingsPane = SettingsEditorPane()
        _ = settingsPane.view
        guard
            let dragSwitch = descendants(settingsPane.view).compactMap({ $0 as? NSSwitch }).first(where: {
                $0.accessibilityLabel() == "Import by dragging into the file tree"
            })
        else { fail("Production drag import settings switch missing") }
        func setDragImport(_ enabled: Bool) {
            dragSwitch.state = enabled ? .on : .off
            check(dragSwitch.sendAction(dragSwitch.action!, to: dragSwitch.target), "Production settings switch action routes")
            settle()
            check(AppSettings.shared.fileTreeDragImport == enabled, "Production switch updates import setting")
        }
        func validate(_ row: Int) -> NSDragOperation {
            panel.tableView(table, validateDrop: drag, proposedRow: row, proposedDropOperation: .on)
        }
        check(validate(row("folder")) == .copy, "Default setting accepts Finder drop")
        setDragImport(false)
        check(validate(row("folder")) == [], "Disabled setting rejects Finder drop")
        setDragImport(true)
        check(validate(row("folder")) == .copy, "Enabled setting accepts folder drop")
        setDragImport(false)
        check(
            !panel.tableView(table, acceptDrop: drag, row: row("folder"), dropOperation: .on),
            "Disabling setting after drag validation rejects the drop")
        check(!fm.fileExists(atPath: target.appendingPathComponent("folder/drop-source.txt").path), "Disabled drop leaves no copy")
        let otherPanel = AppKitFileTreePanel(frame: panel.frame)
        otherPanel.configure(manager: other, git: GitStatusModel())
        let otherTable = descendants(otherPanel).compactMap { $0 as? NSTableView }.first!
        check(
            otherPanel.tableView(otherTable, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on) == [],
            "Disabled preference gates a second workspace panel")
        setDragImport(true)
        check(
            otherPanel.tableView(otherTable, validateDrop: drag, proposedRow: -1, proposedDropOperation: .on) == .copy,
            "Enabled preference reaches a second workspace panel")
        drag.draggingSource = table
        check(validate(row("folder")) == [], "Self-origin drop is rejected")
        drag.draggingSource = nil
        manager.fileTree.beginNewFile(in: target.path)
        settle()
        check(validate(row("folder")) == [], "Active draft rejects drop")
        manager.fileTree.cancelDraft()
        settle()
        check(validate(row("folder")) == .copy, "Folder drop becomes available after draft cancellation")
        check(panel.tableView(table, acceptDrop: drag, row: row("folder"), dropOperation: .on), "Folder drop enters controller")
        wait("Folder import finishes") { !FileTreeImportController.shared.isImporting }
        check(
            try String(contentsOf: target.appendingPathComponent("folder/drop-source.txt"), encoding: .utf8) == "dropped",
            "Folder drop copied into selected folder")
        check(
            fm.fileExists(atPath: source.path) && !fm.fileExists(atPath: otherRoot.appendingPathComponent("drop-source.txt").path),
            "Source and other workspace are preserved")
        check(validate(-1) == .copy, "Empty area drop is accepted")
        check(panel.tableView(table, acceptDrop: drag, row: -1, dropOperation: .on), "Empty area drop enters controller")
        wait("Root import finishes") { !FileTreeImportController.shared.isImporting }
        check(fm.fileExists(atPath: target.appendingPathComponent("drop-source.txt").path), "Empty area drop targets root")

        try checkHover(in: target)

        manager.fileTree.sync(root: "")
        settle()
        check(importButton?.isEnabled == false && validate(-1) == [], "Empty model disables import and drop")
        manager.fileTree.configureRemote(try SSHEndpoint(host: "127.0.0.1", port: 1))
        settle()
        check(importButton?.isHidden == true && validate(-1) == [], "Remote tree hides import and rejects drop")
        manager.fileTree.configureRemote(nil)
        manager.syncFileTree()
        settle()
        check(QuickTerminalOffscreen.isSafe(), "Final offscreen and focus isolation")
        drag.draggingPasteboard.releaseGlobally()
        print("PASS \(CommandLine.arguments[1]): \(checks) production file-tree AppKit, keyboard, accessibility and drop checks")
        cleanup()
        exit(0)
    }

    private func checkRelativePaths(in root: URL) throws {
        let pasteboard = NSPasteboard.general
        let previous = (pasteboard.pasteboardItems ?? []).map { item in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) { copy.setData(data, forType: type) }
            }
            return copy
        }
        let settings = AppSettings.shared
        let oldShortcut = settings.commandShortcuts[.copyRelativePath]
        defer {
            pasteboard.clearContents()
            pasteboard.writeObjects(previous)
            settings.commandShortcuts[.copyRelativePath] = oldShortcut
            settings.setCommandEnabled(true, for: .copyRelativePath)
        }
        func resetClipboard() {
            pasteboard.clearContents()
            pasteboard.setString("relative-path-sentinel", forType: .string)
        }
        func menu(_ name: String?) -> NSMenu {
            let point =
                name.map { table.convert(NSPoint(x: 40, y: table.rect(ofRow: row($0)).midY), to: nil) }
                ?? table.convert(NSPoint(x: 40, y: table.bounds.maxY + 50), to: nil)
            let event = NSEvent.mouseEvent(
                with: .rightMouseDown, location: point, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
            return table.menu(for: event)!
        }
        func copyItem(_ name: String) -> NSMenuItem {
            guard let item = menu(name).items.first(where: { $0.title == "Copy Relative Path" }) else {
                fail("Relative path menu missing: \(name)")
            }
            return item
        }
        func invoke(_ item: NSMenuItem) {
            check(NSApp.sendAction(item.action!, to: item.target, from: item), "Relative path menu action dispatches")
        }
        for (name, relative) in [("folder", "folder"), ("child.txt", "folder/child.txt"), ("ordinary.txt", "ordinary.txt")] {
            let item = copyItem(name)
            check(item.isEnabled, "Relative path menu enabled: \(name)")
            resetClipboard()
            invoke(item)
            check(pasteboard.string(forType: .string) == relative, "Menu copies tree-relative path: \(relative)")
        }
        let unicode = root.appendingPathComponent("folder/空 格 'file'.txt")
        try Data().write(to: unicode)
        manager.fileTree.sync(root: root.path)
        wait("Unicode relative-path file appears") { self.manager.fileTree.items.contains { $0.path == unicode.path } }
        invoke(copyItem(unicode.lastPathComponent))
        check(pasteboard.string(forType: .string) == "folder/空 格 'file'.txt", "Menu preserves Unicode, spaces and quotes")

        let staleItem = copyItem("ordinary.txt")
        settings.setCommandEnabled(false, for: .copyRelativePath)
        resetClipboard()
        invoke(staleItem)
        check(pasteboard.string(forType: .string) == "relative-path-sentinel", "Disabling a command rejects an open menu")
        check(!AppKitFileTreePanel.canPerformCommand(.copyRelativePath, for: manager), "Disabled command rejects panel routing")
        check(copyItem("ordinary.txt").isEnabled == false, "Disabled command disables a new context menu")
        settings.setCommandEnabled(true, for: .copyRelativePath)

        table.selectRowIndexes(IndexSet(integer: row("child.txt")), byExtendingSelection: false)
        check(AppKitFileTreePanel.canPerformCommand(.copyRelativePath, for: manager), "Selected child enables panel routing")
        resetClipboard()
        manager.performPanelCommand(.copyRelativePath)
        check(pasteboard.string(forType: .string) == "folder/child.txt", "Manager routes the existing relative-path command")
        let shortcut = CommandShortcut(character: "y", modifiers: [.command, .option, .control])
        check(settings.setCommandShortcut(shortcut, for: .copyRelativePath) == nil, "Relative path accepts a custom shortcut")
        resetClipboard()
        table.keyDown(
            with: NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [.command, .option, .control], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "y", charactersIgnoringModifiers: "y",
                isARepeat: false, keyCode: 16)!)
        check(pasteboard.string(forType: .string) == "folder/child.txt", "Remapped shortcut copies the selected child's relative path")
        check(copyItem("child.txt").keyEquivalent == "y", "Context menu reflects the custom shortcut")
        check(menu(nil).items.allSatisfy { $0.title != "Copy Relative Path" }, "Empty tree space has no relative-path command")

        manager.fileTree.beginNewFile(in: root.path)
        settle()
        check(!AppKitFileTreePanel.canPerformCommand(.copyRelativePath, for: manager), "Inline drafts disable relative-path routing")
        check(menu("").items.allSatisfy { $0.title != "Copy Relative Path" }, "Draft rows have no relative-path command")
        manager.fileTree.cancelDraft()
        settle()

        let removed = copyItem(unicode.lastPathComponent)
        try FileManager.default.removeItem(at: unicode)
        manager.fileTree.sync(root: root.path)
        wait("Removed copy target leaves tree") { !self.manager.fileTree.items.contains { $0.path == unicode.path } }
        resetClipboard()
        invoke(removed)
        check(pasteboard.string(forType: .string) == "relative-path-sentinel", "An open menu cannot copy a removed row")

        let rootMenu = copyItem("ordinary.txt")
        manager.fileTree.sync(root: root.path + "-other")
        manager.fileTree.sync(root: root.path)
        wait("Original root returns") { self.manager.fileTree.items.contains { $0.name == "ordinary.txt" } }
        resetClipboard()
        invoke(rootMenu)
        check(pasteboard.string(forType: .string) == "relative-path-sentinel", "A root round trip invalidates an old context menu")

        let remoteMenu = copyItem("ordinary.txt")
        manager.fileTree.configureRemote(try SSHEndpoint(host: "127.0.0.1", port: 1))
        manager.fileTree.configureRemote(nil)
        manager.fileTree.sync(root: root.path)
        wait("Local rows return after endpoint switch") { self.manager.fileTree.items.contains { $0.name == "ordinary.txt" } }
        resetClipboard()
        invoke(remoteMenu)
        check(pasteboard.string(forType: .string) == "relative-path-sentinel", "An endpoint round trip invalidates an old context menu")

        let projectMenu = copyItem("ordinary.txt")
        let originalProject = manager.selectedProject!
        let otherProject = Project(fallbackName: "Same-root copy fixture", manager: manager, createInitialSession: false)
        otherProject.customDirectory = root.path
        manager.projects.append(otherProject)
        manager.selectedProjectID = otherProject.id
        manager.fileTree.sync(root: root.path)
        resetClipboard()
        invoke(projectMenu)
        check(pasteboard.string(forType: .string) == "relative-path-sentinel", "A different project at the same root rejects an old menu")
        manager.selectedProjectID = originalProject.id
        manager.projects.removeAll { $0 === otherProject }
        settle()

        if CommandLine.arguments.count > 3 {
            let endpoint = try SSHEndpoint(host: "127.0.0.1", port: Int(CommandLine.arguments[3]))
            manager.fileTree.configureRemote(endpoint)
            manager.fileTree.sync(root: root.path)
            wait("SSH root listing arrives") {
                !self.manager.fileTree.isRemoteLoading && self.manager.fileTree.items.contains { $0.name == "ordinary.txt" }
            }
            invoke(copyItem("ordinary.txt"))
            check(pasteboard.string(forType: .string) == "ordinary.txt", "SSH root file copies relative path")
            table.selectRowIndexes(IndexSet(integer: row("folder")), byExtendingSelection: false)
            key(124)
            wait("SSH child listing arrives") {
                !self.manager.fileTree.isRemoteLoading && self.manager.fileTree.items.contains { $0.name == "child.txt" }
            }
            invoke(copyItem("child.txt"))
            check(pasteboard.string(forType: .string) == "folder/child.txt", "SSH child menu copies relative path")
            resetClipboard()
            manager.performPanelCommand(.copyRelativePath)
            check(pasteboard.string(forType: .string) == "folder/child.txt", "SSH child supports the existing command route")
            manager.fileTree.configureRemote(nil)
            manager.fileTree.sync(root: root.path)
            wait("Local rows return after SSH fixture") {
                !self.manager.fileTree.isRemote && self.manager.fileTree.items.contains { $0.name == "ordinary.txt" }
            }
        }
        table.selectRowIndexes(IndexSet(integer: row("ordinary.txt")), byExtendingSelection: false)
    }

    private func checkHover(in root: URL) throws {
        for index in 0 ..< 60 {
            try Data().write(to: root.appendingPathComponent(String(format: "hover-%02d.txt", index)))
        }
        manager.fileTree.sync(root: root.path)
        wait("Hover fixture files become table rows") { self.manager.fileTree.items.contains { $0.name == "hover-59.txt" } }
        guard let window = window as? FileTreeHoverFixtureWindow,
            let scroll = table.enclosingScrollView
        else { fail("Hover fixture window and scroll view") }
        window.setContentSize(NSSize(width: 320, height: 230))
        settle()
        let initial = row("hover-02.txt")
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            window.fixtureKey = true
            window.pointer = NSPoint(x: -100, y: -100)
            table.deselectAll(nil)
            panel.update(rootBadge: nil, currentFilePath: nil, fontScale: 1, openSearchResult: { _ in })
            func scrollTo(_ index: Int) {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rect(ofRow: index).minY))
                scroll.reflectScrolledClipView(scroll.contentView)
                settle()
            }
            func cell(_ index: Int) -> NSView {
                guard let view = table.view(atColumn: 0, row: index, makeIfNecessary: true) else { fail("Hover row \(index)") }
                view.layoutSubtreeIfNeeded()
                return view
            }
            scrollTo(initial - 2)
            let old = cell(initial)
            window.pointer = old.convert(NSPoint(x: 80, y: old.bounds.midY), to: nil)
            let enter = NSEvent.enterExitEvent(
                with: .mouseEntered, location: window.pointer,
                modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, trackingNumber: 0, userData: nil)!
            old.mouseEntered(with: enter)
            check(backgroundAlpha(old) > 0, "Production file row paints hover: \(appearance)")
            scrollTo(initial)
            let pointerRow = initial + 2
            let next = cell(pointerRow)
            check(backgroundAlpha(old) == 0, "Bounds notification clears the old hover without mouse exit")
            check(backgroundAlpha(next) > 0, "Bounds notification paints only the stationary pointer row")
            let visible = table.rows(in: table.visibleRect)
            for index in visible.location ..< NSMaxRange(visible) {
                check((backgroundAlpha(cell(index)) > 0) == (index == pointerRow), "No stale hover in visible production row \(index)")
            }
            check(table.selectedRow == -1, "Scrolling hover leaves production table unselected")
            window.fixtureKey = false
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            check(backgroundAlpha(next) == 0, "Window resignation clears hover through the production observer")
            window.fixtureKey = true
            NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
            check(backgroundAlpha(next) > 0, "Window activation restores stationary pointer hover")
            table.selectRowIndexes(IndexSet(integer: initial + 1), byExtendingSelection: false)
            let selected = cell(initial + 1)
            panel.update(
                rootBadge: nil, currentFilePath: manager.fileTree.items[initial + 3].path,
                fontScale: 1, openSearchResult: { _ in })
            let current = cell(initial + 3)
            window.fixtureKey = false
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            check(backgroundAlpha(next) == 0, "Focus loss still clears a separate hover row")
            check(backgroundAlpha(selected) > 0.07, "Selected production file stays highlighted after focus loss")
            check(backgroundAlpha(current) > 0.07, "Current production file stays highlighted after focus loss")
            window.fixtureKey = true
            table.deselectAll(nil)
            panel.update(rootBadge: nil, currentFilePath: nil, fontScale: 1, openSearchResult: { _ in })
            panel.isHidden = true
            check(backgroundAlpha(next) == 0, "Hiding production panel clears hover")
            panel.isHidden = false
            next.updateTrackingAreas()
            check(backgroundAlpha(next) > 0, "Unhiding production panel restores pointer hover")
            scrollTo(initial + 20)
            check(backgroundAlpha(next) == 0, "Scrolling production row outside viewport clears hover")
        }
        window.fixtureKey = false
        window.pointer = NSPoint(x: -100, y: -100)
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        check(QuickTerminalOffscreen.isSafe(), "Hover replay remains offscreen and leaves desktop focus untouched")
    }

    private func backgroundAlpha(_ view: NSView) -> CGFloat {
        let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(view.bounds.width), pixelsHigh: Int(view.bounds.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.cgContext.clear(view.bounds)
        view.effectiveAppearance.performAsCurrentDrawingAppearance { view.draw(view.bounds) }
        context.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        return bitmap.colorAt(x: Int(view.bounds.width) - 28, y: Int(view.bounds.height) / 2)!.alphaComponent
    }

    private func descendants(_ view: NSView) -> [NSView] { view.subviews + view.subviews.flatMap(descendants) }
    private func row(_ name: String) -> Int {
        guard let row = manager.fileTree.items.firstIndex(where: { $0.name == name }) else { fail("Missing row: \(name)") }
        return row
    }
    private func editField() -> NSTextField {
        settle()
        guard let field = descendants(table).compactMap({ $0 as? NSTextField }).first(where: \.isEditable) else {
            fail(
                "Inline editor missing after \(checks) checks: rename=\(manager.fileTree.renamingPath ?? "nil") draft=\(String(describing: manager.fileTree.draft)) selected=\(table.selectedRow)"
            )
        }
        return field
    }
    private func type(_ text: String, into field: NSTextField) {
        guard let editor = field.currentEditor() as? NSTextView else { fail("Field editor missing") }
        editor.string = text
        editor.didChangeText()
    }
    private func key(_ code: UInt16) {
        table.keyDown(
            with: NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, characters: "",
                charactersIgnoringModifiers: "", isARepeat: false, keyCode: code)!)
        settle()
    }
    private func settle() {
        let deadline = Date().addingTimeInterval(0.12)
        while Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
        panel?.layoutSubtreeIfNeeded()
    }
    private func wait(_ message: String, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        check(condition(), message)
        settle()
    }
    private func check(_ value: Bool, _ message: String) {
        if !value { fail(message) }
        checks += 1
    }
    private func cleanup() {
        FileTreeImportController.shared.cancel()
        window?.close()
        TerminalManager.prepareForApplicationQuit(endAll: true)
        _ = try? PTYMuxCommandLine.exchange(method: "shutdown", timeout: 0.5)
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: NSApp)
    }
    func fail(_ message: String) -> Never {
        fputs("FAIL \(message)\n", stderr)
        cleanup()
        exit(1)
    }
}

@main
struct FileTreePanelTests {
    @MainActor static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        precondition(
            FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
                == URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL.path)
        QuickTerminalOffscreen.install()
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        AppLocalization.apply(.english)
        let probe = FileTreePanelProbe()
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: false) { _ in
            MainActor.assumeIsolated {
                do { try probe.start() } catch { probe.fail(error.localizedDescription) }
            }
        }
        zshellApp.main()
    }
}
