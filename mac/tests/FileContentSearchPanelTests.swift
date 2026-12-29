import AppKit
import Foundation
#if ZSHELL_BUILT_APP
    import Combine
    import STTextView
    import SwiftUI
    @testable import zshell
#endif

private final class SearchPanelFixtureWindow: NSWindow {
    // AppKit's click handling needs a key-window context, without activating a window.
    override var isKeyWindow: Bool { true }
}

@main
@MainActor
struct FileContentSearchPanelTests {
    static func main() throws {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        QuickTerminalOffscreen.install()
        let mode = CommandLine.arguments[1]
        let root = CommandLine.arguments[2]
        #if ZSHELL_BUILT_APP
            if mode == "workspace-settings" {
                try workspaceSettings(root: root)
                return
            }
            if mode == "sidebar" || mode == "folder-sidebar" {
                try sidebar(root: root, query: CommandLine.arguments[3], inFolder: mode == "folder-sidebar")
                return
            }
        #endif
        let model = FileContentSearchModel()
        model.sync(root: root)
        model.query = CommandLine.arguments[3]
        if mode == "remount" { try search(model) }
        if mode == "controls" { model.activate() }

        var opened: [FileContentSearchModel.Match] = []
        let panel = FileContentSearchPanel(frame: NSRect(x: 0, y: 0, width: 420, height: 500))
        panel.configure(model: model, fontScale: 1) { match in
            opened.append(match)
        }
        let window = SearchPanelFixtureWindow(
            contentRect: QuickTerminalOffscreen.frame(panel.frame),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = panel
        defer { window.contentView = nil; window.close() }
        guard let table = descendants(panel).compactMap({ $0 as? NSScrollView }).first?.documentView as? NSTableView else {
            throw failure("The production search panel has no result table")
        }
        if mode != "remount" { try search(model) }
        var result = snapshot(model, panel: panel, table: table)

        if mode == "refresh" {
            model.query = CommandLine.arguments[4]
            try search(model)
            result["replacement"] = snapshot(model, panel: panel, table: table)
            model.query = "no-such-search-panel-match"
            try search(model)
            result["empty"] = snapshot(model, panel: panel, table: table)
            model.query = CommandLine.arguments[3]
            try search(model)
            model.sync(root: (root as NSString).appendingPathComponent("empty"))
            try flushPanelUpdates()
            result["rerooted"] = snapshot(model, panel: panel, table: table)
        } else if mode == "folder" {
            let folder = (root as NSString).appendingPathComponent("nested")
            let other = (root as NSString).appendingPathComponent("empty")
            model.isCaseSensitive = true
            model.isWholeWord = true
            model.isRegularExpression = true
            model.includeGlobs = "*.txt"
            model.excludeGlobs = "*.tmp"
            model.activate(in: folder)
            try search(model)
            let revision = model.resultRevision
            model.sync(root: root)
            guard model.resultRevision == revision, model.searchPath == folder, model.rootPath == root else {
                throw failure("Periodic root sync reset the folder search")
            }
            result["folder"] = snapshot(model, panel: panel, table: table)
            model.run()
            model.activate(in: other)
            try waitForCallbacks()
            guard model.searchPath == other, !model.isRunning, model.resultRevision != revision else {
                throw failure("The previous search still owns the new folder")
            }
            result["changed"] = snapshot(model, panel: panel, table: table)
            try FileManager.default.removeItem(atPath: other)
            try FileManager.default.createSymbolicLink(atPath: other, withDestinationPath: folder)
            model.run()
            guard model.failureMessage != nil, !model.isRunning, model.matches.isEmpty else {
                throw failure("A folder replaced by a link was searched")
            }
            model.activate(in: folder)
            model.run()
            AppSettings.shared.setCommandEnabled(false, for: .searchFileContents)
            model.activate(in: folder)
            AppSettings.shared.setCommandEnabled(true, for: .searchFileContents)
            try waitForCallbacks()
            guard !model.isActive, model.searchPath == root, model.matches.isEmpty, !model.isRunning else {
                throw failure("Disabling search retained the folder scope or late results")
            }
            model.activate(in: folder)
            model.run()
            panel.cancelOperation(nil)
            try waitForCallbacks()
            guard !model.isActive, model.matches.isEmpty, model.searchPath == root else {
                throw failure("Closing search left the folder scope or late results")
            }
            model.toggle()
            try search(model)
            result["reopened"] = snapshot(model, panel: panel, table: table)
            model.activate(in: folder)
            model.run()
            model.sync(root: folder)
            try waitForCallbacks()
            guard model.folderPath == nil, model.matches.isEmpty, !model.isRunning, model.query == CommandLine.arguments[3],
                model.isCaseSensitive, model.isWholeWord, model.isRegularExpression,
                model.includeGlobs == "*.txt", model.excludeGlobs == "*.tmp", model.failureMessage == nil
            else { throw failure("A different project root retained folder results or dropped the search options") }
        } else if mode == "controls" {
            try exerciseControlsAndNarrowLayout(root: root, model: model, panel: panel, table: table, window: window)
            result["controls"] = snapshot(model, panel: panel, table: table)
            result["controlsPassed"] = true
            result["hasActiveFileFilters"] = model.hasActiveFileFilters
            result["isWholeWord"] = model.isWholeWord
            result["isRegularExpression"] = model.isRegularExpression
            result["includeGlobs"] = model.includeGlobs
            result["excludeGlobs"] = model.excludeGlobs
        } else if mode == "settings" || mode == "settings-running" {
            let saved = model.matches
            let query = model.query
            let caseSensitive = model.isCaseSensitive
            let revision = model.resultRevision
            model.activate()
            if mode == "settings-running" {
                model.run()
                result["startedRunning"] = model.isRunning
            }
            AppSettings.shared.setCommandEnabled(false, for: .searchFileContents)
            result["revisionInvalidated"] = model.resultRevision != revision
            model.activate()
            model.run()
            result["disabledInactive"] = !model.isActive
            result["disabledRunning"] = model.isRunning
            result["contextPreserved"] =
                model.rootPath == root && model.query == query
                && model.isCaseSensitive == caseSensitive && (mode != "settings" || model.matches == saved)
            try waitForCallbacks()
            result["disabled"] = snapshot(model, panel: panel, table: table)
            panel.cancelOperation(nil)
            try flushPanelUpdates()
            AppSettings.shared.setCommandEnabled(true, for: .searchFileContents)
            result["enabledAutoActivated"] = model.isActive
            model.activate()
            // Disable and enable without yielding: the old run must lose ownership.
            model.run()
            AppSettings.shared.setCommandEnabled(false, for: .searchFileContents)
            AppSettings.shared.setCommandEnabled(true, for: .searchFileContents)
            model.activate()
            try search(model)
            result["reenabled"] = snapshot(model, panel: panel, table: table)
        } else if mode == "actions" || mode == "editor" {
            table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            result["selectionOnlyOpenCount"] = opened.count
            pressReturn(table, window: window)
            result["returnOpenCount"] = opened.count
            table.deselectAll(nil)
            pressReturn(table, window: window)
            result["unselectedReturnOpenCount"] = opened.count
            if table.numberOfRows > 0 {
                click(row: 0, in: table, window: window)
            }
            result["clickedRow"] = table.selectedRow
            result["opened"] = opened.map(matchJSON)
            #if ZSHELL_BUILT_APP
                if mode == "editor" {
                    var editors: [[String: Any]] = []
                    for match in opened { editors.append(try openEditor(match, root: root)) }
                    result["editors"] = editors
                }
            #endif
        }
        result["offscreenSafe"] = QuickTerminalOffscreen.isSafe()
        result["windowVisible"] = window.isVisible
        print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
    }

    private static func exerciseControlsAndNarrowLayout(
        root: String, model: FileContentSearchModel, panel: FileContentSearchPanel,
        table: NSTableView, window: NSWindow
    ) throws {
        func buttons(in view: NSView) -> [NSButton] {
            descendants(view).compactMap { $0 as? NSButton }
        }
        func textFields(in view: NSView) -> [NSTextField] {
            descendants(view).compactMap { $0 as? NSTextField }.filter(\.isEditable)
        }
        func findButton(label: String, in view: NSView) throws -> NSButton {
            guard let button = buttons(in: view).first(where: { $0.accessibilityLabel() == label }) else {
                throw failure("Missing button with accessibility label: \(label)")
            }
            return button
        }
        func findField(label: String, in view: NSView) throws -> NSTextField {
            guard let field = textFields(in: view).first(where: { $0.accessibilityLabel() == label }) else {
                throw failure("Missing field with accessibility label: \(label)")
            }
            return field
        }
        func rectInPanel(_ view: NSView, of host: NSView) -> NSRect {
            view.convert(view.bounds, to: host)
        }
        func verifyNoOverlap(_ a: NSView, _ b: NSView, in host: NSView, label: String) throws {
            let ra = rectInPanel(a, of: host)
            let rb = rectInPanel(b, of: host)
            if ra.intersects(rb) {
                throw failure("Controls overlap (\(label)): \(ra) vs \(rb)")
            }
        }
        func verifyInside(_ view: NSView, in host: NSView, label: String) throws {
            let rect = rectInPanel(view, of: host)
            if rect.minX < -0.5 || rect.maxX > host.bounds.width + 0.5 || rect.width <= 0 || rect.height <= 0 {
                throw failure("Control out of bounds (\(label)) at width \(host.bounds.width): \(rect)")
            }
        }

        let caseButton = try findButton(label: String(localized: "Match Case"), in: panel)
        let wholeWordButton = try findButton(label: String(localized: "Match Whole Word"), in: panel)
        let regexButton = try findButton(label: String(localized: "Use Regular Expression"), in: panel)
        let filtersButton = try findButton(label: String(localized: "Filter Files"), in: panel)
        let closeButton = try findButton(label: String(localized: "Close Search"), in: panel)
        let searchField = try findField(label: String(localized: "Search File Contents"), in: panel)
        let includeField = try findField(label: String(localized: "Files to include (e.g. *.swift, *.ts)"), in: panel)
        let excludeField = try findField(label: String(localized: "Files to exclude (e.g. *.lock, dist/)"), in: panel)

        guard
            wholeWordButton.attributedTitle.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int
                == NSUnderlineStyle.single.rawValue
        else { throw failure("Match Whole Word button should underline 'ab'") }
        guard caseButton.state == .off, wholeWordButton.state == .off, regexButton.state == .off,
            includeField.isHiddenOrHasHiddenAncestor, excludeField.isHiddenOrHasHiddenAncestor,
            filtersButton.isAccessibilityExpanded() == false
        else { throw failure("Controls did not start in default collapsed/off state") }

        // Check narrow widths (220pt and minimum 180pt) both collapsed and expanded.
        for width in [CGFloat(220), CGFloat(180)] {
            panel.frame = NSRect(x: 0, y: 0, width: width, height: 500)
            window.setContentSize(panel.frame.size)
            panel.layoutSubtreeIfNeeded()
            for (name, view) in [
                ("searchField", searchField as NSView),
                ("closeButton", closeButton),
                ("caseButton", caseButton),
                ("wholeWordButton", wholeWordButton),
                ("regexButton", regexButton),
                ("filtersButton", filtersButton),
            ] {
                try verifyInside(view, in: panel, label: "\(name)@\(Int(width))")
            }
            guard searchField.bounds.width >= 120 else {
                throw failure("searchField too narrow at \(Int(width))pt: \(searchField.bounds.width)")
            }
            try verifyNoOverlap(searchField, closeButton, in: panel, label: "search/close@\(Int(width))")
            try verifyNoOverlap(caseButton, wholeWordButton, in: panel, label: "case/word@\(Int(width))")
            try verifyNoOverlap(wholeWordButton, regexButton, in: panel, label: "word/regex@\(Int(width))")
            try verifyNoOverlap(regexButton, filtersButton, in: panel, label: "regex/filters@\(Int(width))")
        }

        // Toggle option buttons via their target/action path.
        caseButton.state = .on
        caseButton.performClick(nil)
        wholeWordButton.performClick(nil)
        regexButton.performClick(nil)
        try flushPanelUpdates()
        // performClick flips pushOnPushOff buttons; caseButton started manually forced on -> toggled off.
        guard !model.isCaseSensitive, model.isWholeWord, model.isRegularExpression else {
            throw failure("Toggle buttons did not update model state")
        }
        caseButton.performClick(nil)
        try flushPanelUpdates()
        guard model.isCaseSensitive else { throw failure("Case button did not turn back on") }

        // Expand file filters and verify expanded layout at 220pt.
        filtersButton.performClick(nil)
        panel.frame = NSRect(x: 0, y: 0, width: 220, height: 500)
        window.setContentSize(panel.frame.size)
        panel.layoutSubtreeIfNeeded()
        guard !includeField.isHiddenOrHasHiddenAncestor, !excludeField.isHiddenOrHasHiddenAncestor,
            filtersButton.isAccessibilityExpanded() == true
        else { throw failure("Filter button did not expand include/exclude fields") }
        try verifyInside(includeField, in: panel, label: "includeField@220")
        try verifyInside(excludeField, in: panel, label: "excludeField@220")
        try verifyNoOverlap(caseButton, includeField, in: panel, label: "case/include@220")
        try verifyNoOverlap(includeField, excludeField, in: panel, label: "include/exclude@220")
        guard includeField.bounds.width >= 180, excludeField.bounds.width >= 180 else {
            throw failure("Filter fields did not span panel width at 220pt")
        }

        // Typing into filter fields syncs to the model and marks the filter button active.
        func resolvedRGBA(_ color: NSColor?, in view: NSView) -> [CGFloat]? {
            var components: [CGFloat]?
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                guard let srgb = color?.usingColorSpace(.sRGB) else { return }
                components = [srgb.redComponent, srgb.greenComponent, srgb.blueComponent, srgb.alphaComponent]
            }
            return components
        }
        func colorsMatch(_ lhs: NSColor?, _ rhs: NSColor, in view: NSView) -> Bool {
            guard let a = resolvedRGBA(lhs, in: view), let b = resolvedRGBA(rhs, in: view) else { return false }
            return zip(a, b).allSatisfy { abs($0 - $1) < 0.001 }
        }
        includeField.stringValue = "*.swift"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: includeField))
        excludeField.stringValue = "*.tmp, skip_dir/"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: excludeField))
        try flushPanelUpdates()
        guard model.includeGlobs == "*.swift", model.excludeGlobs == "*.tmp, skip_dir/",
            model.hasActiveFileFilters, colorsMatch(filtersButton.contentTintColor, Theme.accent, in: panel)
        else { throw failure("Typing in filter fields did not sync model or accent tint") }

        // Return inside includeField and excludeField runs the search.
        model.query = "Foo\\.bar|needle"
        try flushPanelUpdates()
        guard panel.control(includeField, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))) else {
            throw failure("Return in includeField was not handled")
        }
        try wait("includeField search did not complete") { !model.isRunning }
        try flushPanelUpdates()
        guard model.matches.count == 1, model.matches[0].path == "keep.swift" else {
            throw failure("Filtered search from includeField returned unexpected matches: \(model.matches)")
        }

        excludeField.stringValue = "skip_dir/"
        panel.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: excludeField))
        guard panel.control(excludeField, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:))) else {
            throw failure("Return in excludeField was not handled")
        }
        try wait("excludeField search did not complete") { !model.isRunning }
        try flushPanelUpdates()

        // Remounting while filters are active opens expanded and retains values.
        let remounted = FileContentSearchPanel(frame: NSRect(x: 0, y: 0, width: 240, height: 500))
        remounted.configure(model: model, fontScale: 1) { _ in }
        let remountInclude = try findField(label: String(localized: "Files to include (e.g. *.swift, *.ts)"), in: remounted)
        let remountExclude = try findField(label: String(localized: "Files to exclude (e.g. *.lock, dist/)"), in: remounted)
        guard !remountInclude.isHiddenOrHasHiddenAncestor, remountInclude.stringValue == "*.swift",
            remountExclude.stringValue == "skip_dir/"
        else { throw failure("Remounted panel did not restore active filter disclosure") }

        // Escape in a filter field deactivates the search while preserving options.
        model.activate()
        guard panel.control(includeField, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:))) else {
            throw failure("Escape in includeField was not handled")
        }
        try waitForCallbacks()
        guard !model.isActive, model.isCaseSensitive, model.isWholeWord, model.isRegularExpression,
            model.includeGlobs == "*.swift", model.excludeGlobs == "skip_dir/"
        else { throw failure("Escape from filter field did not deactivate while preserving options") }

        // Exercise live localization refresh on AppLocalization.didChange.
        #if ZSHELL_BUILT_APP
            AppLocalization.apply(.simplifiedChinese)
            try waitForCallbacks()
            let zhCase = try findButton(label: "区分大小写", in: panel)
            _ = try findButton(label: "全字匹配", in: panel)
            _ = try findButton(label: "使用正则表达式", in: panel)
            _ = try findButton(label: "筛选文件", in: panel)
            _ = try findField(label: "包含的文件（如 *.swift, *.ts）", in: panel)
            _ = try findField(label: "排除的文件（如 *.lock, dist/）", in: panel)
            guard zhCase.toolTip == "区分大小写" else {
                throw failure("AppLocalization.didChange did not refresh tooltip")
            }
            AppLocalization.apply(.english)
            try waitForCallbacks()
            _ = try findButton(label: "Match Whole Word", in: panel)
            AppLocalization.apply(.system)
            try waitForCallbacks()
        #else
            NotificationCenter.default.post(name: AppLocalization.didChange, object: nil)
            try flushPanelUpdates()
            _ = try findButton(label: "Match Whole Word", in: panel)
        #endif
    }

    private static func search(_ model: FileContentSearchModel) throws {
        model.run()
        try wait("grep did not complete") { !model.isRunning }
        try flushPanelUpdates()
    }

    private static func flushPanelUpdates() throws {
        // The observer enqueues its read during willSet, before the new value lands.
        var complete = false
        DispatchQueue.main.async { complete = true }
        try wait("panel update did not complete") { complete }
    }

    private static func waitForCallbacks() throws {
        var complete = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { complete = true }
        try wait("late search callbacks did not drain") { complete }
    }

    private static func wait(_ message: String, until complete: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(5)
        while !complete() {
            guard Date() < deadline else { throw failure(message) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
        }
    }

    private static func snapshot(
        _ model: FileContentSearchModel, panel: FileContentSearchPanel, table: NSTableView
    ) -> [String: Any] {
        panel.layoutSubtreeIfNeeded()
        let cells = (0 ..< table.numberOfRows).map { row -> [String] in
            guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) else { return [] }
            return descendants(cell).compactMap { $0 as? NSTextField }.map(\.stringValue)
        }
        return [
            "failed": model.failureMessage != nil,
            "matches": model.matches.map(matchJSON),
            "rows": table.numberOfRows,
            "cells": cells,
        ]
    }

    private static func matchJSON(_ match: FileContentSearchModel.Match) -> [String: Any] {
        ["path": match.path, "line": match.line, "content": match.content]
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    private static func pressReturn(_ table: NSTableView, window: NSWindow) {
        let event = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
        )!
        table.keyDown(with: event)
    }

    private static func click(row: Int, in table: NSTableView, window: NSWindow) {
        let rect = table.rect(ofRow: row)
        let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        func event(_ type: NSEvent.EventType) -> NSEvent {
            NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            )!
        }
        // NSTableView tracks until mouse-up; enqueue only in this test process.
        NSApp.postEvent(event(.leftMouseUp), atStart: false)
        table.mouseDown(with: event(.leftMouseDown))
    }

    private static func failure(_ message: String) -> NSError {
        NSError(
            domain: "FileContentSearchPanelTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey: message])
    }

    #if ZSHELL_BUILT_APP
        private static func workspaceSettings(root: String) throws {
            let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
            let expectedHome = URL(fileURLWithPath: root).appendingPathComponent("home").resolvingSymlinksInPath()
            guard home == expectedHome else { throw failure("The workspace fixture requires its disposable HOME") }
            SessionStore.save([
                SessionSnapshot(
                    projects: [.init(customName: "Search fixture", customDirectory: root, tabs: [], selectedTabIndex: nil)],
                    selectedProjectIndex: 0)
            ])
            let controller = ZshellWorkspaceWindowController(number: 991)
            guard let window = controller.window, let content = window.contentView,
                let project = controller.manager.selectedProject, project.sessions.isEmpty
            else { throw failure("The workspace fixture must restore without starting a terminal") }
            let manager = controller.manager
            QuickTerminalOffscreen.prepare(window)
            window.orderFront(nil)
            defer { window.close() }
            AppMenuController.shared.install()

            func menuItem(_ command: AppCommand) throws -> NSMenuItem {
                func items(_ menu: NSMenu) -> [NSMenuItem] {
                    menu.items.flatMap { item in [item] + (item.submenu.map(items) ?? []) }
                }
                guard let menu = NSApp.mainMenu,
                    let item = items(menu).first(where: { $0.identifier?.rawValue == command.rawValue })
                else { throw failure("The production menu has no \(command.rawValue) action") }
                return item
            }
            func invoke(_ item: NSMenuItem) throws {
                guard let action = item.action, NSApp.sendAction(action, to: item.target, from: item) else {
                    throw failure("The production menu action could not be dispatched")
                }
            }
            func searchField() -> NSSearchField? {
                NSApp.windows.filter(\.isVisible).compactMap(\.contentView).flatMap(descendants)
                    .compactMap { $0 as? NSSearchField }
                    .first { $0.placeholderString == String(localized: "Search Projects and Tabs") }
            }
            func event() throws -> NSEvent {
                guard let cgEvent = CGEvent(keyboardEventSource: nil, virtualKey: 38, keyDown: true) else {
                    throw failure("Could not create project search shortcut event")
                }
                cgEvent.flags = [.maskCommand, .maskShift]
                guard let event = NSEvent(cgEvent: cgEvent) else {
                    throw failure("Could not bridge project search shortcut event")
                }
                return event
            }
            manager.isLeftSidebarVisible = false
            try wait("The production sidebar did not hide") {
                content.layoutSubtreeIfNeeded()
                return !descendants(content).contains { $0 is ProjectSidebarNSView && !$0.isHiddenOrHasHiddenAncestor }
            }
            let workspaceItem = try menuItem(.searchWorkspace)
            try invoke(workspaceItem)
            try wait("The menu did not open project search from a hidden sidebar") {
                content.layoutSubtreeIfNeeded()
                return manager.isLeftSidebarVisible && searchField() != nil
            }
            // The first popover can finish closing after the remapped shortcut has already reopened search.
            var closedPopovers = 0
            let closeObserver = NotificationCenter.default.publisher(for: NSPopover.didCloseNotification)
                .filter { ($0.object as? NSPopover)?.contentViewController is WorkspaceSearchViewController }
                .sink { _ in closedPopovers += 1 }
            defer { closeObserver.cancel() }
            AppSettings.shared.setCommandEnabled(false, for: .searchWorkspace)
            AppMenuController.shared.refresh()
            try wait("Disabling project search did not close the popover") { searchField() == nil }
            try invoke(workspaceItem)
            try waitForCallbacks()
            guard searchField() == nil, !manager.workspaceSearchRequested,
                manager.projects.count == 1, manager.projects.first === project
            else {
                throw failure("Disabled project search reopened or changed the projects")
            }
            AppSettings.shared.setCommandEnabled(true, for: .searchWorkspace)
            let shortcut = CommandShortcut(character: "j", modifiers: [.command, .shift])
            guard AppSettings.shared.setCommandShortcut(shortcut, for: .searchWorkspace) == nil else {
                throw failure("The project search shortcut could not be recorded")
            }
            AppMenuController.shared.refresh()
            guard workspaceItem.keyEquivalent == String(shortcut.character), workspaceItem.keyEquivalentModifierMask == shortcut.modifiers,
                try NSApp.mainMenu?.performKeyEquivalent(with: event()) == true
            else { throw failure("The remapped project search shortcut did not dispatch") }
            try wait("The remapped shortcut did not open project search") {
                closedPopovers == 1 && searchField() != nil && !manager.workspaceSearchRequested
            }
            AppSettings.shared.setCommandEnabled(false, for: .searchWorkspace)
            try wait("The remapped search popover did not close") { closedPopovers == 2 && searchField() == nil }
            AppSettings.shared.setCommandEnabled(true, for: .searchWorkspace)
            guard AppSettings.shared.setCommandShortcut(nil, for: .searchWorkspace) == nil else {
                throw failure("The project search shortcut could not be unbound")
            }
            AppMenuController.shared.refresh()
            guard workspaceItem.keyEquivalent.isEmpty,
                try NSApp.mainMenu?.performKeyEquivalent(with: event()) == false,
                searchField() == nil
            else { throw failure("Unbinding left the old project shortcut active") }
            try invoke(workspaceItem)
            try wait("The unbound project menu did not remain usable") { searchField() != nil }
            AppSettings.shared.setCommandEnabled(false, for: .searchWorkspace)

            let fileItem = try menuItem(.searchFileContents)
            manager.isPanelVisible = false
            AppSettings.shared.setCommandEnabled(false, for: .searchFileContents)
            try invoke(fileItem)
            guard !manager.isPanelVisible, !manager.fileContentSearch.isActive else {
                throw failure("Disabled file search changed panel state")
            }
            AppSettings.shared.setCommandEnabled(true, for: .searchFileContents)
            try invoke(fileItem)
            guard manager.isPanelVisible, manager.panelTab == .files, manager.fileContentSearch.isActive else {
                throw failure("The file search menu did not activate the Files panel")
            }
            AppSettings.shared.setCommandEnabled(false, for: .searchFileContents)
            guard !manager.fileContentSearch.isActive, manager.projects.count == 1,
                manager.projects.first === project, project.sessions.isEmpty
            else {
                throw failure("Disabling file search did not preserve the workspace")
            }
            let result: [String: Any] = [
                "failed": false, "hiddenSidebarMenu": true, "workspaceRemapping": true,
                "workspaceUnbinding": true, "fileMenuGuards": true, "workspacePreserved": true,
                "offscreenSafe": QuickTerminalOffscreen.isSafe(), "windowVisible": window.isVisible,
            ]
            print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
        }

        /// Keep the production sidebar callback intact; inspect the FileTab it places in the project.
        private static func sidebar(root: String, query: String, inFolder: Bool) throws {
            let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
            let expectedHome = URL(fileURLWithPath: root).appendingPathComponent("home").resolvingSymlinksInPath()
            guard home == expectedHome else { throw failure("The sidebar fixture requires its disposable HOME") }
            // Restoring an empty project exercises file tabs without starting a PTY.
            SessionStore.save([
                SessionSnapshot(
                    projects: [
                        .init(
                            customName: "Search fixture", customDirectory: root, tabs: [], selectedTabIndex: nil
                        )
                    ], selectedProjectIndex: 0)
            ])
            let manager = TerminalManager()
            defer { manager.windowClosed() }
            guard let project = manager.selectedProject, project.sessions.isEmpty else {
                throw failure("The sidebar fixture must restore without starting a terminal")
            }
            manager.isPanelVisible = true
            manager.panelTab = .files
            let model = manager.fileContentSearch
            model.sync(root: root)
            model.query = query
            if !inFolder { model.activate() }
            let hosting = NSHostingView(rootView: RightSidebarView(manager: manager, git: GitStatusModel()))
            hosting.frame = NSRect(x: 0, y: 0, width: 420, height: 500)
            let window = SearchPanelFixtureWindow(
                contentRect: QuickTerminalOffscreen.frame(hosting.frame),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = hosting
            defer { window.contentView = nil; window.close() }
            if inFolder {
                try openFolderMenu(root: root, manager: manager, hosting: hosting, window: window)
            }
            try wait("The production sidebar did not mount its search panel") {
                hosting.layoutSubtreeIfNeeded()
                return descendants(hosting).contains { $0 is FileContentSearchPanel }
            }
            guard let panel = descendants(hosting).compactMap({ $0 as? FileContentSearchPanel }).first,
                let table = descendants(panel).compactMap({ $0 as? NSScrollView }).first?.documentView as? NSTableView
            else {
                throw failure("The production sidebar result table is missing")
            }
            if inFolder {
                let labels = panel.subviews.compactMap { $0 as? NSTextField }
                guard let path = model.folderPath,
                    labels.contains(where: { !$0.isHidden && $0.stringValue == path && $0.toolTip == path }),
                    let field = labels.first(where: { $0.isEditable }), field.stringValue == query,
                    field.accessibilityLabel() == String(localized: "Find in Folder"),
                    panel.control(field, textView: NSTextView(), doCommandBy: #selector(NSResponder.insertNewline(_:)))
                else { throw failure("Missing active folder label or search field") }
                try wait("Folder grep did not complete") { !model.isRunning }
                try flushPanelUpdates()
            } else {
                try search(model)
            }
            var result = snapshot(model, panel: panel, table: table)
            var editors: [[String: Any]] = []
            if table.numberOfRows > 1 {
                table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
                result["selectionOnlyOpenedFile"] = focusedFile(project) != nil
                pressReturn(table, window: window)
                try wait("Return did not open the selected result through the sidebar") {
                    focusedFile(project)?.editorState.selectionLocation == 18
                }
                let file = focusedFile(project)!
                try wait("The sidebar's selected file did not load") { file.reloadRevision > 0 }
                let viewer = FileViewerContainerView(file: file)
                let editorWindow = NSWindow(
                    contentRect: QuickTerminalOffscreen.frame(NSRect(x: 0, y: 0, width: 700, height: 500)),
                    styleMask: [.titled], backing: .buffered, defer: false)
                editorWindow.contentView = viewer
                defer { editorWindow.contentView = nil; editorWindow.close() }
                update(viewer)
                viewer.layoutSubtreeIfNeeded()
                editors.append(editorJSON(file, location: file.editorState.selectionLocation, line: 3, window: editorWindow))

                table.deselectAll(nil)
                click(row: 0, in: table, window: window)
                try wait("Click did not reveal the selected result through the sidebar") {
                    focusedFile(project)?.editorState.selectionLocation == 5
                }
                result["reusedFile"] = focusedFile(project) === file
                update(viewer)
                viewer.layoutSubtreeIfNeeded()
                editors.append(editorJSON(file, location: file.editorState.selectionLocation, line: 2, window: editorWindow))
                result["clickedRow"] = table.selectedRow
            }
            result["editors"] = editors
            result["projectFileTabs"] = project.tabs.count
            result["terminalSessions"] = project.sessions.count
            if inFolder {
                let other = Project(fallbackName: "Same root", manager: manager, createInitialSession: false)
                other.customDirectory = root
                manager.projects.append(other)
                model.run()
                manager.selectedProjectID = other.id
                model.sync(root: root)
                try waitForCallbacks()
                guard model.folderPath == nil, model.matches.isEmpty, !model.isRunning, model.query == query else {
                    throw failure("A project sharing the same root inherited a folder search")
                }
            }
            result["offscreenSafe"] = QuickTerminalOffscreen.isSafe()
            result["windowVisible"] = window.isVisible
            print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys]), as: UTF8.self))
        }

        private static func openFolderMenu(root: String, manager: TerminalManager, hosting: NSView, window: NSWindow) throws {
            try wait("The production Files panel did not mount") {
                hosting.layoutSubtreeIfNeeded()
                return descendants(hosting).contains { $0 is AppKitFileTreePanel }
            }
            let tree = manager.fileTree
            tree.sync(root: root)
            guard let files = descendants(hosting).compactMap({ $0 as? AppKitFileTreePanel }).first,
                let table = descendants(files).compactMap({ $0 as? NSTableView }).first
            else { throw failure("Missing file tree table") }
            try wait("The local tree did not load") {
                hosting.layoutSubtreeIfNeeded()
                return tree.items.contains { $0.name == "nested" } && table.numberOfRows == tree.items.count
            }
            func action(_ name: String?) throws -> NSMenuItem? {
                let y: CGFloat
                if let name {
                    guard let row = tree.items.firstIndex(where: { $0.name == name }) else { throw failure("Missing row: \(name)") }
                    y = table.rect(ofRow: row).midY
                } else {
                    y = table.bounds.maxY + 50
                }
                let event = NSEvent.mouseEvent(
                    with: .rightMouseDown, location: table.convert(NSPoint(x: 40, y: y), to: nil), modifierFlags: [],
                    timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
                return table.menu(for: event)?.item(withTitle: String(localized: "Find in Folder"))
            }
            guard try action(nil) == nil, try action("outside.txt") == nil, let stale = try action("nested"), stale.isEnabled else {
                throw failure("Find in Folder should appear only on real folders")
            }
            AppSettings.shared.setCommandEnabled(false, for: .searchFileContents)
            guard try action("nested")?.isEnabled == false, NSApp.sendAction(stale.action!, to: stale.target, from: stale),
                !manager.fileContentSearch.isActive
            else { throw failure("An open context menu bypassed the search setting") }
            AppSettings.shared.setCommandEnabled(true, for: .searchFileContents)
            let original = manager.selectedProjectID
            let remote = Project(
                fallbackName: "Remote", manager: manager,
                location: .ssh(endpoint: try SSHEndpoint(host: "localhost"), remoteDirectory: root),
                createInitialSession: false)
            manager.projects.append(remote)
            manager.selectedProjectID = remote.id
            guard try action("nested") == nil else { throw failure("SSH folder menu exposed a local search") }
            manager.selectedProjectID = original
            manager.projects.removeAll { $0 === remote }
            guard let item = try action("nested"), NSApp.sendAction(item.action!, to: item.target, from: item),
                manager.fileContentSearch.folderPath == (root as NSString).appendingPathComponent("nested")
            else { throw failure("Find in Folder did not activate the clicked folder") }
        }

        private static func focusedFile(_ project: Project) -> FileTab? {
            if case .file(let file)? = project.focusedContent { return file }
            return nil
        }

        private static func update(_ viewer: FileViewerContainerView) {
            viewer.update(
                font: .monospacedSystemFont(ofSize: 12, weight: .regular),
                palette: .theme(dark: true), wrapLines: false, isFocused: false,
                showsSource: true, onFocused: {}, onSplit: { _ in })
        }

        private static func editorJSON(_ file: FileTab, location: Int?, line: Int, window: NSWindow) -> [String: Any] {
            let editor = (file.editorView as? NSScrollView)?.documentView as? STTextView
            return [
                "path": file.path, "line": line,
                "location": location as Any? ?? NSNull(),
                "selection": editor?.textSelection.location as Any? ?? NSNull(),
                "selectionLength": editor?.textSelection.length as Any? ?? NSNull(),
                "hasEditor": editor != nil, "text": file.text, "windowVisible": window.isVisible,
            ]
        }

        private static func openEditor(_ match: FileContentSearchModel.Match, root: String) throws -> [String: Any] {
            let path = (root as NSString).appendingPathComponent(match.path)
            var location: Int?
            var resolved = false
            Task {
                location = await FileContentSearchModel.lineStartLocation(line: match.line, filePath: path)
                resolved = true
            }
            try wait("The selected line did not resolve") { resolved }
            let file = FileTab(path: path)
            if let location { file.revealSelection(at: location) }
            try wait("The selected file did not load") { file.reloadRevision > 0 }
            let viewer = FileViewerContainerView(file: file)
            update(viewer)
            let window = NSWindow(
                contentRect: QuickTerminalOffscreen.frame(NSRect(x: 0, y: 0, width: 700, height: 500)),
                styleMask: [.titled], backing: .buffered, defer: false)
            window.contentView = viewer
            defer { window.contentView = nil; window.close() }
            viewer.layoutSubtreeIfNeeded()
            return editorJSON(file, location: location, line: match.line, window: window)
        }
    #endif
}
