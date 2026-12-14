//
//  AppKitProjectSidebarView.swift
//  zshell
//

import AppKit
import Combine
import SwiftUI

struct ProjectSidebarRepresentable: NSViewRepresentable {
    let manager: TerminalManager
    let tabDrag: TabSplitDragCoordinator
    let bottomBarHeight: CGFloat

    func makeNSView(context: Context) -> ProjectSidebarNSView {
        ProjectSidebarNSView(manager: manager, tabDrag: tabDrag, bottomBarHeight: bottomBarHeight)
    }

    func updateNSView(_ view: ProjectSidebarNSView, context: Context) {
        view.bottomBarHeight = bottomBarHeight
        view.refresh()
    }

    static func dismantleNSView(_ view: ProjectSidebarNSView, coordinator: ()) { view.detach() }
}

private final class ProjectSidebarDocumentView: NSView {
    var onDoubleClick: ((NSEvent) -> Void)?
    var onContextMenu: ((NSEvent) -> Void)?
    override var isFlipped: Bool { true }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { rightMouseDown(with: event) } else if event.clickCount == 2 { onDoubleClick?(event) }
    }

    override func rightMouseDown(with event: NSEvent) { onContextMenu?(event) }
}

private final class ProjectSidebarOutlineView: NSView {
    var footerHeight: CGFloat = 0
    var drawsOuterEdge = false
    var dropFrame: NSRect?
    var workspaceDropFrame: NSRect?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        Theme.divider.setFill()
        NSRect(x: 0, y: bounds.height - footerHeight, width: bounds.width, height: 1).fill()
        if drawsOuterEdge { NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill() }
        if let dropFrame {
            let path = NSBezierPath(roundedRect: dropFrame.insetBy(dx: 4, dy: 4), xRadius: 6, yRadius: 6)
            Theme.accent.setStroke()
            path.lineWidth = 2
            path.setLineDash([5, 4], count: 2, phase: 0)
            path.stroke()
        }
        if let workspaceDropFrame {
            let path = NSBezierPath(
                roundedRect: workspaceDropFrame.insetBy(dx: 4, dy: 4),
                xRadius: 6,
                yRadius: 6
            )
            Theme.accent.withAlphaComponent(0.18).setFill()
            path.fill()
            Theme.accent.setStroke()
            path.lineWidth = 1.5
            path.stroke()
        }
    }
}

private final class ProjectSidebarScroller: NSScroller {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()
        drawKnob()
    }

    override func drawKnob() {
        let knob = rect(for: .knob)
        guard !knob.isEmpty else { return }
        let thickness: CGFloat = 1
        let rect = NSRect(
            x: knob.midX - thickness / 2,
            y: knob.minY,
            width: thickness,
            height: knob.height
        )
        NSColor.labelColor.withAlphaComponent(0.28).setFill()
        NSBezierPath(roundedRect: rect, xRadius: thickness / 2, yRadius: thickness / 2).fill()
    }
}

final class ProjectSidebarNSView: NSView {
    private typealias Item = ProjectSidebarItem
    private let manager: TerminalManager
    private let tabDrag: TabSplitDragCoordinator
    private let groupStore = ProjectGroupStore.shared
    private let material = NSVisualEffectView()
    private let outline = ProjectSidebarOutlineView()
    private let windowDrag = WorkspaceWindowDragView()
    private let scrollView = NSScrollView()
    private let document = ProjectSidebarDocumentView()
    private let selection = WorkspaceSelectionView(frame: .zero)
    private let edgeMotion = ScrollEdgeMotion(fadesRows: true)
    private let sidebarButton = WorkspaceChromeButton(symbol: "sidebar.left", label: AppCommand.toggleLeftSidebar.title)
    private let searchButton = WorkspaceChromeButton(symbol: "magnifyingglass", label: String(localized: "Search Projects and Tabs"))
    private var searchPopover: NSPopover?
    private let updateButton = WorkspaceChromeButton(symbol: "arrow.down.circle", label: String(localized: "Update Available")) {
        Updater.shared.showAvailableUpdate()
    }
    private var updateNotice: NSButton?
    private let fpsLabel = NSTextField(labelWithString: "")
    private let fpsCounter = FPSCounter()
    private let menuPresenter = AppKitContextMenuMonitorView()
    private var footerButtons: [WorkspaceChromeButton] = []
    private var rows: [Item: WorkspaceItemView] = [:]
    private var closingRows: [Item: (view: WorkspaceItemView, id: UUID)] = [:]
    private var animateRowLayout = false
    private var order: [Item] = []
    private var observations: [AnyCancellable] = []
    private var refreshScheduled = false
    private var lastSelection: UUID?
    private var revealSelection = true
    private var draggedItem: Item?
    private var dropItem: Item?
    private var isUngroupedWorkspaceDropTarget = false
    private var isUngroupedFooterDropTarget = false
    private var isFolderDropTarget = false {
        didSet { outline.dropFrame = isFolderDropTarget ? scrollView.frame : nil; outline.needsDisplay = true }
    }
    var bottomBarHeight: CGFloat { didSet { if oldValue != bottomBarHeight { needsLayout = true } } }
    override var isFlipped: Bool { true }
    private var scale: CGFloat { CGFloat(AppSettings.shared.interfaceScale) }
    private var metrics: SidebarLayoutMetrics { SidebarLayoutMetrics(fontSize: AppSettings.shared.sidebarFontSize) }
    private var fontScale: CGFloat { metrics.fontScale * scale }
    private var groupMemberIndent: CGFloat { 18 * scale }

    init(manager: TerminalManager, tabDrag: TabSplitDragCoordinator, bottomBarHeight: CGFloat) {
        self.manager = manager
        self.tabDrag = tabDrag
        self.bottomBarHeight = bottomBarHeight
        super.init(frame: .zero)
        material.material = .sidebar
        material.blendingMode = .behindWindow
        material.state = .followsWindowActiveState
        material.setAccessibilityElement(false)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.scrollerStyle = .overlay
        scrollView.verticalScroller = ProjectSidebarScroller()
        scrollView.documentView = document
        document.addSubview(selection)
        scrollView.contentView.postsBoundsChangedNotifications = true
        document.onDoubleClick = { [weak self] event in
            guard let self, AppSettings.shared.sidebarDoubleClickNewSession,
                self.isBlankSpace(at: event)
            else { return }
            self.manager.newSession()
        }
        document.onContextMenu = { [weak self] event in
            guard let self, self.isBlankSpace(at: event) else { return }
            self.menuPresenter.popUp(
                items: self.sidebarMenu(),
                at: self.document.convert(event.locationInWindow, from: nil), in: self.document)
        }
        fpsLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        fpsLabel.textColor = .secondaryLabelColor
        fpsLabel.isHidden = true
        addSubview(material)
        for view in [windowDrag, scrollView, fpsLabel, searchButton, sidebarButton] { addSubview(view) }
        sidebarButton.onAction = { [weak manager] in manager?.toggleLeftSidebar() }
        searchButton.onAction = { [weak self] in self?.toggleWorkspaceSearch() }
        footerButtons = [
            WorkspaceChromeButton(symbol: "plus", label: AppCommand.newProject.title) { [weak manager] in manager?.requestNewProject() },
            WorkspaceChromeButton(symbol: "folder.badge.plus", label: String(localized: "New Group")) { [weak self] in
                self?.showNewGroupMenu()
            },
            WorkspaceChromeButton(symbol: "network", label: String(localized: "Remote Connections")) { [weak self] in self?.showRemoteMenu()
            },
            WorkspaceChromeButton(symbol: "bolt", label: String(localized: "Quick Launch (⌘O)")) { [weak manager] in
                manager?.toggleQuickLaunch()
            },
            WorkspaceChromeButton(symbol: "clock.arrow.circlepath", label: String(localized: "Agent Conversation History")) {
                [weak manager] in
                manager?.showConversationHistory()
            },
            WorkspaceChromeButton(symbol: "exclamationmark.bubble", label: String(localized: "Send Feedback")) {
                NSWorkspace.shared.open(URL(string: "https://github.com/wzz6423/zshell/issues/new")!)
            },
            WorkspaceChromeButton(symbol: "gearshape", label: String(localized: "Settings (⌘,)")) {
                SettingsWindowController.shared.show()
            },
        ]
        footerButtons.forEach(addSubview)
        addSubview(updateButton)
        addSubview(outline)
        outline.setAccessibilityElement(false)
        for publisher in [
            manager.objectWillChange.eraseToAnyPublisher(),
            Updater.shared.objectWillChange.eraseToAnyPublisher(),
            groupStore.objectWillChange.eraseToAnyPublisher(),
            AppSettings.shared.objectWillChange.eraseToAnyPublisher(),
            Theme.changes.objectWillChange.eraseToAnyPublisher(),
        ] {
            publisher.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.scheduleRefresh() }
                .store(in: &observations)
        }
        tabDrag.$sidebarDropHighlight.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.updateDropHighlights() }
            .store(in: &observations)
        NotificationCenter.default.publisher(for: NSView.boundsDidChangeNotification, object: scrollView.contentView)
            .sink { [weak self] _ in self?.updateVisibleRows() }.store(in: &observations)
        fpsCounter.$fps.sink { [weak self] fps in self?.fpsLabel.stringValue = "\(fps) fps" }.store(in: &observations)
        registerForDraggedTypes([.fileURL])
        setAccessibilityElement(false)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func toggleWorkspaceSearch() {
        guard searchButton.window != nil else { return }
        if let searchPopover, searchPopover.isShown {
            searchPopover.close()
            return
        }
        showWorkspaceSearch()
    }

    private func showWorkspaceSearch() {
        guard AppSettings.shared.isCommandEnabled(.searchWorkspace), searchButton.window != nil else { return }
        // AppKit keeps isShown true during dismissal, after the search window has disappeared.
        if let searchPopover, searchPopover.isShown, searchPopover.contentViewController?.view.window?.isVisible == true {
            (searchPopover.contentViewController as? WorkspaceSearchViewController)?.focusSearch()
            return
        }
        let popover = NSPopover()
        let controller = WorkspaceSearchViewController(manager: manager, popover: popover)
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.contentViewController = controller
        popover.delegate = controller
        searchPopover = popover
        controller.refresh()
        popover.show(relativeTo: .zero, of: searchButton, preferredEdge: searchButton.isFlipped ? .maxY : .minY)
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refresh()
        }
    }

    func refresh() {
        let items = manager.sidebarRows()
        let projects = Dictionary(uniqueKeysWithValues: manager.projects.map { ($0.id, $0) })
        if order != items {
            let valid = Set(items)
            let disclosureChanged = groupStore.groups.contains { group in
                guard let previous = rows[.group(group.id)]?.groupCollapsed else { return false }
                return previous != group.isCollapsed
            }
            if !disclosureChanged { revealSelection = true }
            animateRowLayout =
                (disclosureChanged || items.count > order.count) && draggedItem == nil && window?.isVisible == true
                && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            for key in rows.keys where !valid.contains(key) {
                guard let row = rows.removeValue(forKey: key) else { continue }
                if animateRowLayout, row.frame.intersects(document.visibleRect) {
                    closeGroupRow(row, for: key)
                } else {
                    row.removeFromSuperview()
                }
            }
        }
        order = items
        let shortcuts = Dictionary(
            uniqueKeysWithValues: items.lazy.compactMap(\.projectID).prefix(9).enumerated().map {
                ($0.element, "⌘\($0.offset + 1)")
            })
        for item in items {
            let row = rows[item] ?? closingRows.removeValue(forKey: item)?.view ?? WorkspaceItemView(frame: .zero)
            if rows[item] == nil {
                rows[item] = row
                if row.superview == nil {
                    document.addSubview(row)
                    if animateRowLayout { row.alphaValue = 0 }
                }
                row.setAccessibilityElement(true)
            }
            switch item {
            case .project(let id):
                guard let project = projects[id] else { continue }
                configure(row, project: project, shortcut: shortcuts[id])
            case .group(let id):
                guard let group = groupStore.group(id: id) else { continue }
                configure(row, group: group)
            }
            row.onDrag = { [weak self] event in self?.updateDrag(item: item, event: event) }
            row.onDragEnded = { [weak self] event in self?.finishDrag(item: item, event: event) }
            row.onDragCancelled = { [weak self] in self?.cancelDrag() }
            row.onNavigate = { [weak self] key in self?.navigate(from: item, key: key) }
        }
        if lastSelection != manager.selectedProjectID { lastSelection = manager.selectedProjectID; revealSelection = true }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        material.isHidden = !Theme.isDefault(dark: dark)
        outline.drawsOuterEdge = material.isHidden
        outline.needsDisplay = true
        sidebarButton.configure(symbol: "sidebar.left", command: .toggleLeftSidebar, pointSize: 12 * scale)
        searchButton.configure(symbol: "magnifyingglass", label: String(localized: "Search Projects and Tabs"), pointSize: 12 * scale)
        searchButton.isEnabled = AppSettings.shared.isCommandEnabled(.searchWorkspace)
        if !searchButton.isEnabled { searchPopover?.close() }
        if let searchPopover, searchPopover.isShown {
            (searchPopover.contentViewController as? WorkspaceSearchViewController)?.refresh()
        }
        if manager.workspaceSearchRequested, window != nil, !isHiddenOrHasHiddenAncestor {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil, !self.isHiddenOrHasHiddenAncestor,
                    self.manager.consumeWorkspaceSearchRequest()
                else { return }
                self.window?.contentView?.layoutSubtreeIfNeeded()
                self.showWorkspaceSearch()
            }
        }
        footerButtons[0].configure(symbol: "plus", command: .newProject, pointSize: 12 * scale)
        footerButtons[0].isEnabled = AppSettings.shared.isCommandEnabled(.newProject)
        let footerItems = [
            ("folder.badge.plus", String(localized: "New Group")),
            ("network", String(localized: "Remote Connections")),
            ("bolt", String(localized: "Quick Launch (⌘O)")),
            ("clock.arrow.circlepath", String(localized: "Agent Conversation History")),
            ("exclamationmark.bubble", String(localized: "Send Feedback")),
            ("gearshape", String(localized: "Settings (⌘,)")),
        ]
        for (button, item) in zip(footerButtons.dropFirst(), footerItems) {
            button.configure(symbol: item.0, label: item.1, pointSize: 12 * scale)
        }
        updateButton.isHidden = Updater.shared.availableUpdateVersion == nil
        let updateLabel =
            Updater.shared.availableUpdateVersion.map { String(localized: "Update available: \($0)") }
            ?? String(localized: "Update Available")
        updateButton.toolTip = updateLabel
        updateButton.setAccessibilityLabel(updateLabel)
        updateButton.image = NSImage(named: "UpdateAvailable")?.copy() as? NSImage
        updateButton.image?.size = NSSize(width: 16 * scale, height: 16 * scale)
        if manager.isFPSCounterVisible, window != nil { fpsCounter.start() } else { fpsCounter.stop() }
        updateDropHighlights()
        needsLayout = true
        needsDisplay = true
    }

    private func closeGroupRow(_ row: WorkspaceItemView, for item: Item) {
        // Keep the view available for a reversal, but exclude it from input and drop targets immediately.
        let id = UUID()
        closingRows[item] = (row, id)
        row.setAccessibilityElement(false)
        row.wantsLayer = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.14
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            row.animator().alphaValue = 0
            row.animator().setFrameOrigin(NSPoint(x: row.frame.minX, y: row.frame.minY - 10))
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.closingRows[item]?.id == id else { return }
                self.closingRows.removeValue(forKey: item)?.view.removeFromSuperview()
            }
        }
    }

    private func configure(_ row: WorkspaceItemView, project: Project, shortcut: String?) {
        let subtitle: String?
        if project.sharedHost != nil {
            subtitle = project.selectedSession?.remoteStatus?.label ?? String(localized: "Connecting…")
        } else if project.sessions.count > 1 {
            subtitle = String(localized: "\(project.sessions.count) sessions")
        } else {
            subtitle = project.selectedSession?.directoryLabel
        }
        let groupColor = groupStore.group(id: project.groupID).map {
            $0.markerColor ?? .defaultColor
        }
        let title = project.sharedHost.map { "\(project.name) — \($0.name)" } ?? project.name
        row.apply(
            title: title, subtitle: subtitle,
            icon: NSImage(
                systemSymbolName: project.notificationsMuted ? "bell.slash" : (project.isRemote ? "network" : "folder"),
                accessibilityDescription: nil),
            selected: project.id == manager.selectedProjectID, pinned: project.isPinned,
            marker: groupColor ?? project.markerColor, rollup: project.agentRollup, sidebar: true,
            indent: project.groupID == nil ? 0 : groupMemberIndent, scale: fontScale, shortcut: shortcut,
            actionLabel: String(localized: "Close Project"),
            action: { [weak manager, weak project] in
                if let project { manager?.close(project) }
            })
        let notificationState = project.notificationsMuted ? String(localized: "Notifications Muted") : nil
        row.toolTip = [project.name, project.customDirectory ?? subtitle, notificationState].compactMap { $0 }.joined(separator: "\n")
        if let notificationState {
            row.setAccessibilityValue(
                [row.accessibilityValue() as? String, notificationState].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
        }
        row.onSelect = { [weak manager, weak project] in if let project { manager?.selectedProjectID = project.id } }
        row.onRename = { [weak row, weak project] in
            guard let project else { return }
            row?.beginRename(value: project.name) { [weak project] name in project?.customName = Project.normalizedCustomName(name) }
        }
        row.menuItems = { [weak self, weak row, weak project] in
            guard let self, let project else { return [] }
            return self.projectMenu(project, row: row)
        }
    }

    private func sidebarMenu() -> [AppKitContextMenuItem] {
        [
            .action(title: AppCommand.newSession.title) { [weak manager] in manager?.newSession() },
            .separator,
            .action(title: String(localized: "Sidebar Settings…")) {
                SettingsWindowController.shared.show(category: .appearance)
            },
        ]
    }

    private func isBlankSpace(at event: NSEvent) -> Bool {
        let point = document.convert(event.locationInWindow, from: nil)
        guard document.visibleRect.contains(point), document.bounds.contains(point),
            draggedItem == nil, !isFolderDropTarget,
            tabDrag.drag == nil, tabDrag.paneDrag == nil,
            tabDrag.projectDrag == nil, tabDrag.groupDrag == nil
        else { return false }
        return !rows.contains { item, row in
            let frame = if case .group = item { row.frame.insetBy(dx: -8, dy: -4) } else { row.frame }
            return frame.contains(point)
        }
    }

    private func configure(_ row: WorkspaceItemView, group: ProjectGroup) {
        let count = manager.projects.filter { $0.groupID == group.id }.count
        row.apply(
            title: group.name, icon: nil,
            selected: manager.selectedProject?.groupID == group.id, group: true, collapsed: group.isCollapsed,
            marker: group.markerColor ?? .defaultColor, count: count, sidebar: true,
            fillsGroupRow: true, scale: fontScale, groupControlScale: scale)
        row.toolTip = [group.name, group.folderPath].compactMap { $0 }.joined(separator: "\n")
        row.onSelect = { [weak groupStore] in
            guard var current = groupStore?.group(id: group.id) else { return }
            current.isCollapsed.toggle()
            groupStore?.update(current)
        }
        row.onRename = { [weak row, weak groupStore] in
            guard let current = groupStore?.group(id: group.id) else { return }
            row?.beginRename(value: current.name) { [weak groupStore] name in
                guard let name = Project.normalizedCustomName(name),
                    var current = groupStore?.group(id: group.id)
                else { return }
                current.name = name
                groupStore?.update(current)
            }
        }
        row.menuItems = { [weak self, weak row] in
            guard let self, let current = self.groupStore.group(id: group.id) else { return [] }
            var items: [AppKitContextMenuItem] = [
                .action(title: String(localized: "New Project in Group"), enabled: AppSettings.shared.isCommandEnabled(.newProject)) {
                    self.manager.requestNewProject(in: current)
                },
                .action(title: String(localized: "Rename…")) { row?.onRename?() },
                .action(title: String(localized: current.isCollapsed ? "Expand Group" : "Collapse Group")) { row?.onSelect?() },
            ]
            if current.folderPath != nil {
                items.append(.action(title: String(localized: "Change Folder…")) { [weak self] in self?.changeFolder(group: current) })
            }
            items += [
                .separator,
                .action(title: String(localized: "Set Color Marker…")) {
                    guard let latest = self.groupStore.group(id: group.id) else { return }
                    // The shared color panel can outlive a hidden sidebar.
                    ProjectTabColorPanelController.shared.present(
                        group: latest,
                        apply: { [weak groupStore = self.groupStore] color in
                            guard let groupStore, var updated = groupStore.group(id: group.id) else { return }
                            updated.markerColor = color
                            groupStore.update(updated)
                        },
                        hostWindow: row?.window
                    )
                },
            ]
            if current.markerColor != nil {
                items.append(
                    .action(title: String(localized: "Remove Color Marker")) { [weak self] in
                        guard let self, var updated = self.groupStore.group(id: group.id) else { return }
                        updated.markerColor = nil
                        self.groupStore.update(updated)
                    })
            }
            items += [.separator, .action(title: String(localized: "Remove Group")) { self.manager.deleteProjectGroup(current) }]
            return items
        }
    }

    override func layout() {
        super.layout()
        manager.leftSidebarMotion.layout(self)
        material.frame = bounds
        outline.frame = bounds
        outline.footerHeight = bottomBarHeight
        outline.needsDisplay = true
        let headerHeight: CGFloat = 38
        let buttonSize = min(34, max(24, 24 * scale))
        sidebarButton.frame = NSRect(
            x: bounds.width - buttonSize - 8, y: (headerHeight - buttonSize) / 2, width: buttonSize, height: buttonSize)
        searchButton.frame = NSRect(
            x: sidebarButton.frame.minX - buttonSize - 4, y: sidebarButton.frame.minY, width: buttonSize, height: buttonSize)
        windowDrag.frame = NSRect(x: 0, y: 0, width: searchButton.frame.minX, height: headerHeight)
        fpsLabel.isHidden = !manager.isFPSCounterVisible || bounds.width < 250
        fpsLabel.frame = NSRect(x: searchButton.frame.minX - 55, y: 12, width: 52, height: 16)
        let footerY = max(headerHeight, bounds.height - bottomBarHeight)
        var listBottom = footerY
        if let updateNotice {
            let height = ceil(30 * scale)
            updateNotice.frame = NSRect(x: 8, y: footerY - height - 6, width: max(0, bounds.width - 16), height: height)
            listBottom = updateNotice.frame.minY - 4
        }
        scrollView.frame = NSRect(x: 0, y: headerHeight, width: bounds.width, height: max(0, listBottom - headerHeight))
        let buttonCount = footerButtons.count + (updateButton.isHidden ? 0 : 1)
        let side = min(max(24, 26 * scale), max(0, (bounds.width - 16) / CGFloat(buttonCount)))
        for (index, button) in footerButtons.enumerated() {
            let remaining = footerButtons.count - index
            let x = remaining > 2 ? 8 + CGFloat(index) * side : bounds.width - 8 - CGFloat(remaining) * side
            button.frame = NSRect(x: x, y: footerY + (bottomBarHeight - side) / 2, width: side, height: side)
        }
        updateButton.frame = NSRect(
            x: bounds.width - 8 - 3 * side,
            y: footerY + (bottomBarHeight - side) / 2, width: side, height: side)
        var y: CGFloat = 7
        let rowWidth = max(0, scrollView.contentSize.width - 16)
        for item in order {
            guard let row = rows[item] else { continue }
            let height: CGFloat
            let width: CGFloat
            let x: CGFloat
            switch item {
            case .project:
                height = max(38, ceil(31 * fontScale + 8))
                width = rowWidth
                x = 8
            case .group:
                height = min(30, max(26, ceil(14 * fontScale + 6)))
                width = rowWidth
                x = 8
                y += 5
            }
            let frame = NSRect(x: x, y: y, width: width, height: height)
            if animateRowLayout, row.frame != frame || row.alphaValue == 0,
                frame.intersects(document.visibleRect) || row.frame.intersects(document.visibleRect)
                    || (row.frame.isEmpty && item.projectID == manager.selectedProjectID)
            {
                SelectionMotion.positionGroupRow(row, at: frame)
            } else {
                if row.frame != frame { row.frame = frame }
                if row.alphaValue != 1 { row.alphaValue = 1 }
            }
            y += height + 3
        }
        document.frame = NSRect(x: 0, y: 0, width: scrollView.contentSize.width, height: max(scrollView.contentSize.height, y + 6))
        if revealSelection && draggedItem == nil {
            revealSelection = false
            if let id = manager.selectedProjectID, let row = rows[.project(id)] { row.scrollToVisible(row.bounds) }
        }
        selection.follow(lastSelection.flatMap { rows[.project($0)] }, animated: draggedItem == nil, groupLayout: animateRowLayout)
        animateRowLayout = false
        updateVisibleRows()
    }

    override func draw(_ dirtyRect: NSRect) {
        if material.isHidden { Theme.sidebar.setFill(); bounds.fill() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { detach(); return }
        refresh()
        guard Updater.shared.hasPendingUpdateNotice else { return }
        NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification, object: window)
            .map { _ in () }.prepend(())
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .first { [weak self] in self?.window?.isKeyWindow == true }
            .sink { [weak self] in self?.showUpdateNotice() }.store(in: &observations)
    }

    private func showUpdateNotice() {
        guard manager.isLeftSidebarVisible, Updater.shared.consumeUpdateNotice() else { return }
        let notice = SettingsActionButton(title: String(localized: "Update Installed")) { [weak self] in
            self?.dismissUpdateNotice()
            Updater.shared.showAvailableUpdate()
        }
        notice.font = .systemFont(ofSize: 12 * scale, weight: .medium)
        notice.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(paletteColors: [.white, .systemGreen]))
        notice.imagePosition = .imageLeading
        notice.imageHugsTitle = true
        notice.lineBreakMode = .byTruncatingTail
        notice.toolTip = notice.title + "\n" + String(localized: "View Updates")
        notice.setAccessibilityLabel(notice.title)
        notice.setAccessibilityHelp(String(localized: "Release notes are available in Feedback & Updates."))
        updateNotice = notice
        addSubview(notice)
        needsLayout = true
        announce(notice.title)
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
            guard let self, let notice = self.updateNotice else { return }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                self.dismissUpdateNotice()
                return
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = SelectionMotion.fadeDuration
                notice.animator().alphaValue = 0
            } completionHandler: { [weak self] in
                MainActor.assumeIsolated { self?.dismissUpdateNotice() }
            }
        }
    }

    private func dismissUpdateNotice() {
        guard let updateNotice else { return }
        updateNotice.removeFromSuperview()
        self.updateNotice = nil
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }

    func detach() {
        dismissUpdateNotice()
        searchPopover?.close()
        searchPopover = nil
        fpsCounter.stop()
        draggedItem = nil
        dropItem = nil
        isUngroupedWorkspaceDropTarget = false
        isUngroupedFooterDropTarget = false
        outline.workspaceDropFrame = nil
        tabDrag.cancelProjectDrag()
        tabDrag.updateSidebarFrames(projects: [:], groups: [:], ungrouped: nil)
    }

    private func updateVisibleRows() {
        guard window != nil else { return }
        let viewport = document.visibleRect
        let dropArea = viewport.insetBy(dx: 0, dy: -4)
        var visibleRows: [WorkspaceItemView] = []
        var projects: [UUID: CGRect] = [:], groups: [UUID: CGRect] = [:]
        for (item, row) in rows where row.frame.intersects(dropArea) {
            visibleRows.append(row)
            switch item {
            case .project(let id):
                let visible = row.bounds.intersection(row.convert(viewport, from: document))
                guard !visible.isEmpty else { continue }
                projects[id] = row.workspaceGlobalRect(visible)
            case .group(let id):
                let dropTarget = NSRect(
                    x: 0,
                    y: row.frame.minY - 4,
                    width: document.bounds.width,
                    height: row.frame.height + 8
                ).intersection(viewport)
                guard !dropTarget.isEmpty else { continue }
                groups[id] = document.workspaceGlobalRect(dropTarget)
            }
        }
        edgeMotion.update(in: scrollView, enabled: draggedItem == nil) { motion in
            motion.apply(selection, as: .sidebar)
            for row in visibleRows where !row.isRenaming { motion.apply(row, as: .sidebar) }
        }
        let newProjectButton = footerButtons[0]
        tabDrag.updateSidebarFrames(
            projects: projects, groups: groups,
            ungrouped: scrollView.workspaceGlobalRect(scrollView.bounds),
            ungroupedFooter: newProjectButton.workspaceGlobalRect(newProjectButton.bounds))
    }

    private func updateDropHighlights() {
        let tabDrop = tabDrag.sidebarDropHighlight
        for (item, row) in rows {
            let targeted: Bool
            switch (item, tabDrop) {
            case (.project(let id), .project(let target)): targeted = id == target
            case (.group(let id), .group(let target)): targeted = id == target
            default: targeted = false
            }
            row.isDropTarget = targeted || (item == dropItem && item != draggedItem)
        }
        let tabDropsOnWorkspace = tabDrop == .ungroupedWorkspace
        let tabDropsOnFooter = tabDrop == .ungroupedFooter
        outline.workspaceDropFrame =
            isUngroupedWorkspaceDropTarget || tabDropsOnWorkspace
            ? scrollView.frame
            : nil
        outline.needsDisplay = true
        footerButtons[0].highlight(isUngroupedFooterDropTarget || tabDropsOnFooter)
    }

    private func documentPoint(at event: NSEvent) -> NSPoint? {
        let point = convert(event.locationInWindow, from: nil)
        guard scrollView.frame.contains(point) else { return nil }
        return document.convert(point, from: self)
    }

    private func item(at event: NSEvent, extendingGroupTargets: Bool = false) -> Item? {
        guard let location = documentPoint(at: event) else { return nil }
        if let item = order.first(where: { rows[$0]?.frame.contains(location) == true }) {
            return item
        }
        guard extendingGroupTargets else { return nil }
        return order.first { item in
            guard case .group = item, let frame = rows[item]?.frame else { return false }
            return NSRect(
                x: 0,
                y: frame.minY - 4,
                width: document.bounds.width,
                height: frame.height + 8
            ).contains(location)
        }
    }

    private func updateDrag(item: Item, event: NSEvent) {
        let starting = draggedItem == nil
        draggedItem = item
        if starting { updateVisibleRows() }
        let candidate = self.item(at: event, extendingGroupTargets: true)
        if case .group = item {
            dropItem = candidate.flatMap(topLevelItem(containing:))
        } else {
            dropItem = candidate
        }
        let point = convert(event.locationInWindow, from: nil)
        isUngroupedWorkspaceDropTarget = false
        isUngroupedFooterDropTarget = false
        if case .project(let id) = item {
            isUngroupedWorkspaceDropTarget = dropItem == nil && scrollView.frame.contains(point)
            isUngroupedFooterDropTarget = footerButtons[0].frame.contains(point)
            tabDrag.updateProjectDrag(
                sourceProjectID: id,
                screenLocation: NSEvent.mouseLocation,
                manager: manager
            )
        } else if case .group(let id) = item {
            tabDrag.updateGroupDrag(
                sourceGroupID: id,
                screenLocation: NSEvent.mouseLocation,
                manager: manager
            )
        }
        updateDropHighlights()
        if scrollView.frame.contains(point) {
            var y = scrollView.contentView.bounds.minY
            if point.y < scrollView.frame.minY + 20 { y -= 12 }
            if point.y > scrollView.frame.maxY - 20 { y += 12 }
            let maximum = max(0, document.bounds.height - scrollView.contentSize.height)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(0, y), maximum)))
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }

    private func finishDrag(item: Item, event: NSEvent) {
        let target = self.item(at: event, extendingGroupTargets: true)
        if case .project(let id) = item,
            let project = manager.projects.first(where: { $0.id == id })
        {
            var handled = false
            switch target {
            case .group(let groupID):
                manager.moveProject(project, to: groupStore.group(id: groupID))
                handled = true
            case .project(let targetID):
                if targetID != id, let destination = manager.projects.first(where: { $0.id == targetID }) {
                    manager.moveProject(project, to: groupStore.group(id: destination.groupID))
                    if destination.groupID == nil {
                        manager.moveSidebarItem(.project(id), to: .project(targetID))
                    }
                    manager.moveProject(id, to: targetID)
                }
                handled = true
            case nil:
                let point = convert(event.locationInWindow, from: nil)
                if scrollView.frame.contains(point) || footerButtons[0].frame.contains(point) {
                    manager.moveProject(project, to: nil)
                    manager.moveSidebarItem(.project(id), to: nil)
                    handled = true
                }
            }
            if !handled {
                tabDrag.updateProjectDrag(
                    sourceProjectID: id,
                    screenLocation: NSEvent.mouseLocation,
                    manager: manager
                )
                tabDrag.commitProjectDrag()
            }
        } else if case .group(let groupID) = item {
            let point = convert(event.locationInWindow, from: nil)
            if let target = target.flatMap(topLevelItem(containing:)) {
                manager.moveSidebarItem(item, to: target)
            } else if scrollView.frame.contains(point) {
                manager.moveSidebarItem(item, to: nil)
            } else {
                tabDrag.updateGroupDrag(
                    sourceGroupID: groupID,
                    screenLocation: NSEvent.mouseLocation,
                    manager: manager
                )
                tabDrag.commitGroupDrag()
            }
        }
        cancelDrag()
    }

    private func topLevelItem(containing item: Item) -> Item? {
        switch item {
        case .group:
            return item
        case .project(let id):
            guard let project = manager.projects.first(where: { $0.id == id }) else { return nil }
            guard let groupID = project.groupID, groupStore.group(id: groupID) != nil else { return item }
            return .group(groupID)
        }
    }

    private func cancelDrag() {
        draggedItem = nil
        updateVisibleRows()
        dropItem = nil
        isUngroupedWorkspaceDropTarget = false
        isUngroupedFooterDropTarget = false
        outline.workspaceDropFrame = nil
        tabDrag.cancelProjectDrag()
        updateDropHighlights()
        NSCursor.arrow.set()
    }

    private func navigate(from item: Item, key: UInt16) {
        if case .group(let id) = item, key == 123 || key == 124,
            var group = groupStore.group(id: id)
        {
            group.isCollapsed = key == 123
            groupStore.update(group)
            return
        }
        guard let index = order.firstIndex(of: item), !order.isEmpty else { return }
        let offset = key == 123 || key == 126 ? -1 : 1
        if let row = rows[order[(index + offset + order.count) % order.count]] {
            row.scrollToVisible(row.bounds)
            window?.makeFirstResponder(row)
        }
    }

    private func newGroupMenuItems() -> [AppKitContextMenuItem] {
        [
            .action(title: String(localized: "Plain Group")) { [weak self] in self?.createGroup(kind: .plain) },
            .action(title: String(localized: "Folder Group…")) { [weak self] in
                self?.pickFolder { [weak self] path in if let path { self?.createGroup(kind: .folder(path: path)) } }
            },
        ]
    }

    private func showNewGroupMenu() {
        let button = footerButtons[1]
        menuPresenter.popUp(items: newGroupMenuItems(), at: NSPoint(x: 0, y: 0), in: button)
    }

    private func showRemoteMenu() {
        menuPresenter.popUp(
            items: [
                .action(title: String(localized: "Remote Hosts…")) { [weak manager] in manager?.promptForRemoteHosts() },
                .action(title: String(localized: "New SSH Project"), enabled: AppSettings.shared.isCommandEnabled(.newSSHProject)) {
                    [weak manager] in manager?.promptForSSHProject()
                },
            ], at: NSPoint(x: 0, y: 0), in: footerButtons[2])
    }

    private func createGroup(kind: ProjectGroup.Kind) {
        let name: String
        if case .plain = kind {
            name = groupStore.nextPlainGroupName()
        } else {
            name = ProjectGroup.defaultName(for: kind)
        }
        let group = ProjectGroup(name: name, kind: kind)
        groupStore.add(group)
        refresh()
        layoutSubtreeIfNeeded()
        if let row = rows[.group(group.id)] {
            row.scrollToVisible(row.bounds)
            DispatchQueue.main.async { [weak row] in row?.onRename?() }
        }
    }

    private func changeFolder(group: ProjectGroup) {
        pickFolder(initial: group.folderPath) { [weak self] path in
            guard let self, let path, var current = self.groupStore.group(id: group.id) else { return }
            let oldDefault = ProjectGroup.defaultName(for: current.kind)
            current.kind = .folder(path: path)
            if current.name == oldDefault { current.name = ProjectGroup.defaultName(for: current.kind) }
            self.groupStore.update(current)
        }
    }

    private func projectMenu(_ project: Project, row: WorkspaceItemView?) -> [AppKitContextMenuItem] {
        var groups: [AppKitContextMenuItem] = groupStore.groups.filter { project.groupID != $0.id }.map { group in
            .action(title: group.name) { [weak manager] in manager?.moveProject(project, to: group) }
        }
        if project.groupID != nil {
            if !groups.isEmpty { groups.append(.separator) }
            groups.append(
                .action(title: String(localized: "Remove from Group")) { [weak manager] in manager?.moveProject(project, to: nil) })
        }
        var items: [AppKitContextMenuItem] = [
            .action(title: String(localized: project.isPinned ? "Unpin Project" : "Pin Project")) { [weak manager] in
                manager?.setPinned(!project.isPinned, for: project)
            },
            .action(title: String(localized: "Rename…")) { [weak row] in row?.onRename?() },
            .action(title: project.notificationsMuted ? String(localized: "Unmute Notifications") : String(localized: "Mute Notifications"))
            {
                [weak project] in project?.notificationsMuted.toggle()
            },
        ]
        if project.sharedHost != nil {
            items += [
                .separator,
                .action(title: String(localized: "Reconnect Remote Host")) {
                    project.sessions.forEach { $0.remoteConnection?.reconnect() }
                },
                .action(title: String(localized: "Remote Hosts…")) { [weak manager] in manager?.promptForRemoteHosts() },
            ]
            if let session = project.selectedSession, !session.hasExited, let connection = session.remoteConnection {
                items += [
                    .action(title: String(localized: "Take Terminal Control")) { connection.takeControl() },
                    .action(title: String(localized: "Detach Remote Session")) { connection.detach() },
                    .action(title: String(localized: "End Remote Session…")) { [weak row] in
                        RemoteHostsController.endSession(session, relativeTo: row?.window)
                    },
                ]
            }
        }
        if project.customName != nil { items.append(.action(title: String(localized: "Use Automatic Title")) { project.customName = nil }) }
        if !groups.isEmpty { items += [.separator, .submenu(title: String(localized: "Move to Group"), items: groups)] }
        items.append(.separator)
        items.append(
            .action(title: String(localized: "Set Color Marker…")) {
                ProjectTabColorPanelController.shared.present(project: project, hostWindow: row?.window)
            })
        if project.markerColor != nil {
            items.append(.action(title: String(localized: "Remove Color Marker")) { project.markerColor = nil })
        }
        if !project.isRemote {
            items += [
                .separator,
                .action(title: String(localized: "Set Project Directory…")) { [weak self] in
                    self?.pickFolder(initial: project.customDirectory ?? project.selectedSession?.currentDirectoryPath) { path in
                        if let path { project.customDirectory = path }
                    }
                },
            ]
            if project.customDirectory != nil {
                items.append(.action(title: String(localized: "Use Automatic Directory")) { project.customDirectory = nil })
            }
        }
        items += [.separator, .action(title: String(localized: "Close Project")) { [weak manager] in manager?.close(project) }]
        items.append(.submenu(title: String(localized: "Project Sidebar"), items: sidebarMenu()))
        return items
    }

    private func pickFolder(initial: String? = nil, completion: @escaping (String?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Choose")
        if let initial { panel.directoryURL = URL(fileURLWithPath: initial, isDirectory: true) }
        guard let host = AppWindowPresentation.hostWindow(relativeTo: window) else {
            completion(nil)
            return
        }
        panel.beginSheetModal(for: host) { response in
            completion(response == .OK ? panel.url?.path : nil)
        }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { updateFolderDrop(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { updateFolderDrop(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { isFolderDropTarget = false; needsDisplay = true }
    override func draggingEnded(_ sender: NSDraggingInfo) { isFolderDropTarget = false; needsDisplay = true }

    private func updateFolderDrop(_ sender: NSDraggingInfo) -> NSDragOperation {
        let inside = scrollView.frame.contains(convert(sender.draggingLocation, from: nil))
        isFolderDropTarget = inside && !ZshellApplicationDelegate.directories(from: sender.draggingPasteboard).isEmpty
        needsDisplay = true
        return isFolderDropTarget ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        isFolderDropTarget = false
        needsDisplay = true
        let directories = ZshellApplicationDelegate.directories(from: sender.draggingPasteboard)
        guard !directories.isEmpty else {
            NSSound.beep()
            announce(String(localized: "Only folders can be added as projects."))
            return false
        }
        let count = manager.openOrFocusDirectories(directories)
        announce(
            count == 0
                ? String(localized: "Project already open. Focused it in the sidebar.") : String(localized: "Added folder as a project."))
        return true
    }

    private func announce(_ message: String) {
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [.announcement: message, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
    }
}
