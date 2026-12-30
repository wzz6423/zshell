//
//  AppKitSessionTabsView.swift
//  zshell
//

import AppKit
import Combine
import SwiftUI

/// The existing workspace mounts one native header; AppKit owns all of its
/// controls, scrolling, hit testing, editing, and tab/group presentation.
struct MainHeaderView: NSViewRepresentable {
    let manager: TerminalManager
    let tabSplitDrag: TabSplitDragCoordinator
    var tabSwitcher: TabSwitcherController?

    func makeNSView(context: Context) -> MainHeaderNSView {
        MainHeaderNSView(manager: manager, tabDrag: tabSplitDrag, tabSwitcher: tabSwitcher)
    }

    func updateNSView(_ view: MainHeaderNSView, context: Context) { view.refresh() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MainHeaderNSView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 500, height: MainHeaderNSView.height)
    }
}

final class MainHeaderNSView: NSView {
    static let height: CGFloat = 38

    private let manager: TerminalManager
    private let tabDrag: TabSplitDragCoordinator
    private weak var tabSwitcher: TabSwitcherController?
    private let strip = SessionTabsNSView(frame: .zero)
    private let windowDrag = WorkspaceWindowDragView()
    private let leftButton = WorkspaceChromeButton(symbol: "sidebar.left", label: AppCommand.toggleLeftSidebar.title)
    private let rightButton = WorkspaceChromeButton(symbol: "sidebar.right", label: AppCommand.toggleRightSidebar.title)
    private let zoomButton = WorkspaceChromeButton(
        symbol: "arrow.down.forward.and.arrow.up.backward", label: String(localized: "Exit Pane Zoom (⇧⌘↩)"))
    private let broadcastButton = WorkspaceChromeButton(
        symbol: "dot.radiowaves.left.and.right", label: String(localized: "Stop Broadcasting Input"))
    let devServerButton = DevServerPillButton()
    private let dropTarget = HeaderDropTargetView(frame: .zero)
    private var observations: [AnyCancellable] = []
    private var refreshScheduled = false
    private var showsDevServerButton = false
    private var activeDevServerPorts: [SessionInfoModel.PortItem] = []
    private let presentsWindowOverlay: Bool
    private weak var outgoingTab: TabFadeView?
    private weak var overlayHeader: MainHeaderNSView?
    private var overlayObservers: [NSObjectProtocol] = []
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.height) }

    init(
        manager: TerminalManager,
        tabDrag: TabSplitDragCoordinator,
        tabSwitcher: TabSwitcherController? = nil,
        presentsWindowOverlay: Bool = true
    ) {
        self.manager = manager
        self.tabDrag = tabDrag
        self.tabSwitcher = tabSwitcher
        self.presentsWindowOverlay = presentsWindowOverlay
        super.init(frame: .zero)
        addSubview(windowDrag)
        for view in [strip, leftButton, rightButton, zoomButton, broadcastButton, devServerButton] { addSubview(view) }
        addSubview(dropTarget)
        broadcastButton.identifier = .init("main-header-broadcast-button")
        devServerButton.identifier = .init("main-header-dev-server-button")
        devServerButton.isHidden = true
        leftButton.onAction = { [weak manager] in manager?.toggleLeftSidebar() }
        rightButton.onAction = { [weak manager] in manager?.toggleSidebar() }
        zoomButton.onAction = { [weak manager] in manager?.exitPaneZoom() }
        broadcastButton.onAction = { [weak manager] in
            guard let tab = manager?.selectedProject?.selectedTab, tab.isBroadcastInputEnabled else { return }
            tab.isBroadcastInputEnabled = false
        }
        devServerButton.onAction = { [weak self] in self?.showDevServerMenu() }
        strip.onWidthChange = { [weak self] in self?.needsLayout = true }
        if presentsWindowOverlay {
            // Published emits before the old panes move into the parking host and release their drawables.
            manager.$selectedProjectID.removeDuplicates()
                .map { [weak manager] id in
                    manager?.projects.first { $0.id == id }?.$activeTabID.eraseToAnyPublisher()
                        ?? Just<UUID?>(nil).eraseToAnyPublisher()
                }
                .switchToLatest()
                .removeDuplicates()
                .dropFirst()
                .sink { [weak self] id in self?.fadeOutgoingTab(switchingTo: id) }
                .store(in: &observations)
            // @Published emits on willSet; pass the incoming value so the sibling
            // overlay header yields visibility and hit testing synchronously.
            manager.$isCommandPaletteVisible
                .removeDuplicates()
                .sink { [weak self] isVisible in
                    self?.updateWindowOverlayVisibility(commandPaletteVisible: isVisible)
                }
                .store(in: &observations)
            tabSwitcher?.$isPresented
                .removeDuplicates()
                .sink { [weak self] isPresented in
                    self?.updateWindowOverlayVisibility(tabSwitcherPresented: isPresented)
                }
                .store(in: &observations)
        }
        for publisher in [
            manager.objectWillChange.eraseToAnyPublisher(),
            manager.devServerMonitor.$ports.map { _ in () }.eraseToAnyPublisher(),
            AppSettings.shared.objectWillChange.eraseToAnyPublisher(),
            Theme.changes.objectWillChange.eraseToAnyPublisher(),
            NotificationCenter.default.publisher(for: AppLocalization.didChange)
                .map { _ in () }.eraseToAnyPublisher(),
        ] {
            publisher.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.scheduleRefresh() }
                .store(in: &observations)
        }
        tabDrag.$projectDrag
            .combineLatest(tabDrag.$groupDrag)
            .combineLatest(tabDrag.$paneDrag)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateDropTarget() }
            .store(in: &observations)
        setAccessibilityElement(false)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        raiseHostAboveTerminal()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        raiseHostAboveTerminal()
        installWindowOverlay()
    }

    private func raiseHostAboveTerminal() {
        guard presentsWindowOverlay else { return }
        guard let host = superview, let parent = host.superview,
            parent.subviews.last !== host
        else { return }
        parent.addSubview(host, positioned: .above, relativeTo: nil)
    }

    private func installWindowOverlay() {
        guard presentsWindowOverlay,
            let window,
            let contentView = window.contentView,
            let container = contentView.superview,
            overlayHeader == nil
        else { return }

        let header = MainHeaderNSView(
            manager: manager,
            tabDrag: tabDrag,
            presentsWindowOverlay: false
        )
        header.windowDrag.dragWindow = window
        // NSHostingView skips manually added children during hit testing. Keep
        // the native header beside it, below system title-bar controls and any
        // active modal palette overlay.
        if let paletteOverlay = container.subviews.first(where: { $0 is AgentPaletteOverlayView }) {
            container.addSubview(header, positioned: .below, relativeTo: paletteOverlay)
        } else {
            container.addSubview(header, positioned: .above, relativeTo: contentView)
        }
        overlayHeader = header

        let names: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didEndLiveResizeNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
        ]
        for name in names {
            overlayObservers.append(
                NotificationCenter.default.addObserver(
                    forName: name, object: window, queue: .main
                ) { [weak self] _ in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            self?.syncWindowOverlay()
                        }
                    }
                })
        }
        overlayObservers.append(
            NotificationCenter.default.addObserver(
                forName: AgentPaletteController.presentationDidChange, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.syncWindowOverlay()
                }
            })
        syncWindowOverlay()
    }

    private func updateWindowOverlayVisibility(
        commandPaletteVisible: Bool? = nil,
        tabSwitcherPresented: Bool? = nil
    ) {
        guard presentsWindowOverlay, let header = overlayHeader else { return }
        let container = window?.contentView?.superview
        let agentPaletteVisible =
            container?.subviews.contains(where: { $0 is AgentPaletteOverlayView }) == true
        let paletteVisible =
            (commandPaletteVisible ?? manager.isCommandPaletteVisible)
            || agentPaletteVisible
            || (commandPaletteVisible == nil && manager.isWorkspacePaletteVisible)
        let switcherVisible = tabSwitcherPresented ?? (tabSwitcher?.isPresented == true)
        header.isHidden = paletteVisible || switcherVisible
    }

    private func syncWindowOverlay() {
        guard presentsWindowOverlay,
            let window,
            let header = overlayHeader,
            let host = superview,
            let contentView = window.contentView,
            let container = contentView.superview
        else { return }

        updateWindowOverlayVisibility()
        let frame = host.convert(host.bounds, to: container)
        guard frame.width > 0, frame.height > 0 else { return }
        let paletteOverlay = container.subviews.first { $0 is AgentPaletteOverlayView }
        if header.superview !== container {
            if let paletteOverlay {
                container.addSubview(header, positioned: .below, relativeTo: paletteOverlay)
            } else {
                container.addSubview(header, positioned: .above, relativeTo: contentView)
            }
        } else if let paletteOverlay,
            let headerIndex = container.subviews.firstIndex(of: header),
            let paletteIndex = container.subviews.firstIndex(of: paletteOverlay),
            headerIndex > paletteIndex
        {
            container.addSubview(header, positioned: .below, relativeTo: paletteOverlay)
        }
        header.frame = frame
    }

    private func removeWindowOverlay() {
        overlayObservers.forEach(NotificationCenter.default.removeObserver)
        overlayObservers.removeAll()
        overlayHeader?.removeFromSuperview()
        overlayHeader = nil
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { outgoingTab?.removeFromSuperview() }
        if presentsWindowOverlay, newWindow !== window { removeWindowOverlay() }
        super.viewWillMove(toWindow: newWindow)
    }

    private func fadeOutgoingTab(switchingTo id: UUID?) {
        outgoingTab?.removeFromSuperview()
        guard let id, let tab = manager.selectedProject?.selectedTab, tab.id != id,
            let window, window.isVisible, !window.inLiveResize, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            let viewport = manager.diffWorkspaceLayout.host, viewport.window === window,
            let content = window.contentView, let parent = content.superview
        else { return }

        let fade = TabFadeView(frame: viewport.convert(viewport.bounds, to: parent))
        parent.addSubview(fade, positioned: .above, relativeTo: content)
        outgoingTab = fade
        fade.show(tab.sessions)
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
        raiseHostAboveTerminal()
        let project = manager.selectedProject
        let scale = CGFloat(AppSettings.shared.interfaceScale)
        leftButton.isHidden = manager.isLeftSidebarVisible
        rightButton.isHidden = project == nil
        zoomButton.isHidden = project?.selectedTab?.isZoomed != true
        leftButton.configure(symbol: "sidebar.left", command: .toggleLeftSidebar, pointSize: 12 * scale)
        rightButton.configure(symbol: "sidebar.right", command: .toggleRightSidebar, pointSize: 12 * scale)
        let zoomTitle = String(localized: "Exit Pane Zoom (⇧⌘↩)").replacingOccurrences(of: " (⇧⌘↩)", with: "")
        let shortcut =
            AppSettings.shared.isCommandEnabled(.togglePaneZoom)
            ? AppSettings.shared.resolvedCommandShortcut(for: .togglePaneZoom)?.displayString : nil
        zoomButton.configure(
            symbol: "arrow.down.forward.and.arrow.up.backward", label: shortcut.map { "\(zoomTitle) (\($0))" } ?? zoomTitle,
            pointSize: 12 * scale)
        zoomButton.contentTintColor = Theme.accent
        let isBroadcasting = project?.selectedTab?.isBroadcastInputEnabled == true
        broadcastButton.isHidden = !isBroadcasting
        let stopBroadcastTitle = String(localized: "Stop Broadcasting Input")
        let broadcastShortcut =
            AppSettings.shared.isCommandEnabled(.broadcastInput)
            ? AppSettings.shared.resolvedCommandShortcut(for: .broadcastInput)?.displayString : nil
        let broadcastLabel = broadcastShortcut.map { "\(stopBroadcastTitle) (\($0))" } ?? stopBroadcastTitle
        broadcastButton.configure(
            symbol: "dot.radiowaves.left.and.right", label: broadcastLabel, pointSize: 12 * scale)
        broadcastButton.toolTip = broadcastLabel
        broadcastButton.contentTintColor = .systemOrange
        let devServerPorts = manager.devServerMonitor.ports
        let devServerEligible =
            project != nil
            && project?.isRemote == false
            && AppSettings.shared.isCommandEnabled(.devServerPreview)
            && !devServerPorts.isEmpty
        activeDevServerPorts = devServerEligible ? devServerPorts : []
        showsDevServerButton = devServerEligible
        if devServerEligible {
            devServerButton.configure(ports: devServerPorts, scale: scale)
        } else {
            devServerButton.isHidden = true
        }
        strip.configure(manager: manager, project: project, tabDrag: tabDrag)
        strip.isHidden = project == nil
        needsLayout = true
        needsDisplay = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            raiseHostAboveTerminal()
            syncWindowOverlay()
        }
    }

    override func layout() {
        super.layout()
        let scale = CGFloat(AppSettings.shared.interfaceScale)
        let buttonSide = min(bounds.height - 4, max(24, 24 * scale))
        let y = (bounds.height - buttonSide) / 2
        var left: CGFloat = manager.isLeftSidebarVisible ? 8 : 78
        if !leftButton.isHidden {
            leftButton.frame = NSRect(x: left, y: y, width: buttonSide, height: buttonSide)
            left += buttonSide + 6
        }
        var right = bounds.width - 8
        for button in [rightButton, zoomButton, broadcastButton] where !button.isHidden {
            right -= buttonSide
            button.frame = NSRect(x: right, y: y, width: buttonSide, height: buttonSide)
            right -= 6
        }
        if showsDevServerButton {
            // Preserve room for at least one tab and the add button at narrow widths.
            let minStripWidth = 120 * scale
            let maxPillWidth = max(0, right - left - minStripWidth - 6)
            let pillWidth = devServerButton.preferredWidth
            if pillWidth <= maxPillWidth {
                devServerButton.isHidden = false
                right -= pillWidth
                devServerButton.frame = NSRect(x: right, y: y, width: pillWidth, height: buttonSide)
                right -= 6
            } else {
                devServerButton.isHidden = true
                devServerButton.frame = .zero
            }
        } else {
            devServerButton.isHidden = true
            devServerButton.frame = .zero
        }
        let available = max(0, right - left)
        let stripWidth = min(strip.preferredWidth, available)
        strip.frame = NSRect(
            x: left,
            y: 2,
            width: stripWidth,
            height: max(0, bounds.height - 4)
        )
        windowDrag.frame = NSRect(x: 0, y: 0, width: bounds.width, height: bounds.height)
        dropTarget.frame = bounds
        let project = manager.selectedProject
        tabDrag.updateTabStripFrame(
            projectID: project?.id,
            screenFrame: project == nil ? nil : workspaceScreenRect(bounds),
            workspaceFrame: project == nil ? nil : workspaceGlobalRect(bounds)
        )
        updateDropTarget(animated: false)
        // Sidebar changes resize the SwiftUI host after refresh observes the
        // model, so the earlier sync can still carry its previous frame.
        syncWindowOverlay()
    }

    override func draw(_ dirtyRect: NSRect) {
        Theme.background.setFill()
        bounds.fill()
        Theme.divider.setFill()
        NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
    }

    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); refresh() }

    private func updateDropTarget(animated: Bool = true) {
        let isTarget =
            manager.selectedProject.map {
                tabDrag.projectDrag?.targetProjectID == $0.id
                    || tabDrag.groupDrag?.targetProjectID == $0.id
                    || (tabDrag.paneDrag?.targetsTabStrip == true
                        && tabDrag.paneDrag?.sourceProjectID == $0.id)
            } ?? false
        dropTarget.setActive(isTarget, animated: animated)
    }

    func buildDevServerMenu(for ports: [SessionInfoModel.PortItem]? = nil) -> NSMenu {
        DevServerPreviewMenu.makeMenu(for: ports ?? activeDevServerPorts, manager: manager)
    }

    private func showDevServerMenu() {
        guard showsDevServerButton, !activeDevServerPorts.isEmpty,
            AppSettings.shared.isCommandEnabled(.devServerPreview)
        else { return }
        let menu = buildDevServerMenu()
        guard !menu.items.isEmpty else { return }
        menu.popUp(
            positioning: nil,
            at: NSPoint(x: devServerButton.frame.minX, y: devServerButton.frame.maxY + 4),
            in: self
        )
    }

    deinit { removeWindowOverlay() }
}

final class DevServerPillButton: NSButton {
    var onAction: (() -> Void)?
    private(set) var preferredWidth: CGFloat = 0
    private var displayTitle = ""
    private var scale: CGFloat = 1
    private var isHovered = false
    private var iconImage: NSImage?
    private var configuredIconSize: CGFloat = 0
    private var configuredIconColor: NSColor?

    override var isFlipped: Bool { true }

    init() {
        super.init(frame: .zero)
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        action = #selector(invokeAction)
        setAccessibilityRole(.menuButton)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(ports: [SessionInfoModel.PortItem], scale: CGFloat) {
        self.scale = scale
        let titleText = DevServerPreviewMenu.pillTitle(for: ports)
        let description = DevServerPreviewMenu.accessibilityDescription(for: ports)
        displayTitle = titleText
        title = titleText
        toolTip = description
        setAccessibilityLabel(description)
        let iconSize = 10.5 * scale
        let iconColor = Theme.accent
        if configuredIconSize != iconSize || configuredIconColor != iconColor || iconImage == nil {
            let config = NSImage.SymbolConfiguration(pointSize: iconSize, weight: .medium)
                .applying(.init(paletteColors: [iconColor]))
            iconImage = NSImage(systemSymbolName: "network", accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
            configuredIconSize = iconSize
            configuredIconColor = iconColor
        }
        let font = NSFont.monospacedDigitSystemFont(ofSize: 11 * scale, weight: .medium)
        let textWidth = (titleText as NSString).size(withAttributes: [.font: font]).width
        let horizontalPadding = 7 * scale
        let iconSpacing = 4 * scale
        let iconWidth = ceil(iconImage?.size.width ?? iconSize)
        preferredWidth = ceil(horizontalPadding * 2 + iconWidth + iconSpacing + textWidth)
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: preferredWidth, height: max(20, 24 * scale))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(
            NSTrackingArea(
                rect: NSIntersectionRect(bounds, visibleRect),
                options: [.activeAlways, .mouseEnteredAndExited],
                owner: self
            ))
        synchronizeHoverWithMouse()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        synchronizeHoverWithMouse()
    }

    override func viewDidHide() {
        super.viewDidHide()
        setHovered(false)
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        synchronizeHoverWithMouse()
    }

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func synchronizeHoverWithMouse() {
        guard let window, !isHiddenOrHasHiddenAncestor else {
            setHovered(false)
            return
        }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHovered(NSIntersectionRect(bounds, visibleRect).contains(point))
    }

    private func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        needsDisplay = true
    }

    private var pillBounds: NSRect {
        bounds.insetBy(dx: 0.5, dy: 2)
    }

    override var focusRingMaskBounds: NSRect { pillBounds }

    override func drawFocusRingMask() {
        let rect = pillBounds
        guard !rect.isEmpty else { return }
        NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2).fill()
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = pillBounds
        guard rect.width > 0, rect.height > 0 else { return }
        let active = isHovered || isHighlighted
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        Theme.accent.withAlphaComponent(active ? 0.22 : 0.12).setFill()
        path.fill()
        Theme.accent.withAlphaComponent(active ? 0.48 : 0.28).setStroke()
        path.lineWidth = 1
        path.stroke()

        let horizontalPadding = 7 * scale
        let iconSpacing = 4 * scale
        var x = rect.minX + horizontalPadding
        if let iconImage {
            let iconSize = iconImage.size
            let iconRect = NSRect(
                x: x,
                y: rect.midY - iconSize.height / 2,
                width: iconSize.width,
                height: iconSize.height
            )
            iconImage.draw(in: iconRect)
            x += ceil(iconSize.width) + iconSpacing
        }

        let font = NSFont.monospacedDigitSystemFont(ofSize: 11 * scale, weight: .medium)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.labelColor,
        ]
        let textSize = (displayTitle as NSString).size(withAttributes: attributes)
        let textRect = NSRect(
            x: x,
            y: rect.midY - textSize.height / 2,
            width: max(0, rect.maxX - horizontalPadding - x),
            height: textSize.height
        )
        (displayTitle as NSString).draw(in: textRect, withAttributes: attributes)
    }

    @objc private func invokeAction() { onAction?() }
}

/// Keep only the outgoing images. The new tab owns input and its live surfaces immediately.
final class TabFadeView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func show(_ sessions: [TerminalSession]) {
        wantsLayer = true
        setAccessibilityElement(false)
        layer?.masksToBounds = true
        for session in sessions {
            let surface = session.surface
            guard surface.window === window, surface.superview is TerminalContainerView,
                !surface.isHiddenOrHasHiddenAncestor, let contents = surface.presentedFrame
            else { continue }
            let image = CALayer()
            image.contents = contents
            image.contentsScale = surface.layer?.contentsScale ?? 1
            image.frame = surface.convert(surface.bounds, to: self)
            layer?.addSublayer(image)
        }
        guard layer?.sublayers?.isEmpty == false else {
            removeFromSuperview()
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = SelectionMotion.fadeDuration
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            animator().alphaValue = 0
        } completionHandler: { [weak self] in
            self?.removeFromSuperview()
        }
    }
}

private final class SessionStripScrollView: NSScrollView {
    override func scrollWheel(with event: NSEvent) {
        let dominantDelta =
            abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY)
            ? event.scrollingDeltaX : event.scrollingDeltaY
        guard dominantDelta != 0 else { return }
        let maximum = max(0, (documentView?.bounds.width ?? 0) - contentSize.width)
        let delta = dominantDelta * (event.hasPreciseScrollingDeltas ? 1 : 12)
        contentView.scroll(to: NSPoint(x: min(max(0, contentView.bounds.minX - delta), maximum), y: 0))
        reflectScrolledClipView(contentView)
    }
}

private final class SessionStripDocumentView: NSView {
    weak var scrollView: SessionStripScrollView?

    override var isFlipped: Bool { true }

    // Tab hit testing makes a row the initial responder, so forward its wheel
    // event to the strip rather than relying on AppKit's responder traversal.
    override func scrollWheel(with event: NSEvent) { scrollView?.scrollWheel(with: event) }
}

private final class SessionStripOverlayScroller: NSView {
    var onScroll: ((CGFloat) -> Void)?
    var onDragEnded: (() -> Void)?
    private(set) var isDragging = false
    private var position: CGFloat = 0
    private var proportion: CGFloat = 1
    private var dragOffset: CGFloat = 0
    private var showsThumb = false
    private var isHovered = false
    private var hoverTrackingArea: NSTrackingArea?

    private var isActive: Bool { isDragging || isHovered }

    override var isFlipped: Bool { true }

    func update(position: CGFloat, viewportWidth: CGFloat, contentWidth: CGFloat, visible: Bool) {
        let hasOverflow = contentWidth > viewportWidth + 0.5
        if !hasOverflow { cancelDraggingIfNeeded() }
        if !isDragging { self.position = min(max(position, 0), 1) }
        proportion = min(max(viewportWidth / max(contentWidth, 1), 0), 1)
        showsThumb = hasOverflow && visible
        // Keep the grab area alive even if hover tracking has not caught up
        // with the mouse-down event; only the painted thumb fades out.
        isHidden = !hasOverflow
        needsDisplay = true
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
        cancelDraggingIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isHovered = false
            cancelDraggingIfNeeded()
        } else {
            synchronizeHoverWithMouse()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: interactiveRect,
            options: [.mouseEnteredAndExited, .activeInActiveApp],
            owner: self
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        synchronizeHoverWithMouse()
    }

    private func synchronizeHoverWithMouse() {
        let isInside: Bool
        if let window, NSApp.isActive, !isHiddenOrHasHiddenAncestor {
            let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
            isInside = bounds.intersection(visibleRect).intersection(interactiveRect).contains(point)
        } else {
            isInside = false
        }
        guard isHovered != isInside else { return }
        isHovered = isInside
        needsDisplay = true
    }

    override func mouseEntered(with event: NSEvent) {
        guard !isHovered else { return }
        isHovered = true
        needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        guard isHovered else { return }
        isHovered = false
        needsDisplay = true
    }

    private func cancelDraggingIfNeeded() {
        guard isDragging else { return }
        isDragging = false
        synchronizeHoverWithMouse()
        needsDisplay = true
        onDragEnded?()
    }

    // Keep hit testing and hover tracking fixed to the bottom scrollbar slot
    // so hovering never expands upward into the tab pills.
    private var interactiveRect: NSRect {
        let minY = max(bounds.minY, bounds.maxY - ThinScroller.activeThickness - 2)
        return NSRect(
            x: bounds.minX + 4,
            y: minY,
            width: max(0, bounds.width - 8),
            height: max(0, bounds.maxY - minY)
        )
    }

    private var trackRect: NSRect {
        let thickness = isActive ? ThinScroller.activeThickness : ThinScroller.restingThickness
        return NSRect(x: 4, y: max(0, bounds.maxY - thickness - 1), width: max(0, bounds.width - 8), height: thickness)
    }

    private var thumbRect: NSRect {
        let track = trackRect
        let length = min(track.width, max(20, track.width * proportion))
        let x = track.minX + (track.width - length) * position
        return NSRect(x: x, y: track.minY, width: length, height: track.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard showsThumb || isDragging else { return }
        ThinScroller.drawThumb(in: thumbRect, active: isActive)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let localPoint = convert(point, from: superview)
        guard !isHidden,
            bounds.contains(localPoint),
            interactiveRect.contains(localPoint)
        else { return nil }
        return self
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let thumb = thumbRect
        dragOffset =
            thumb.insetBy(dx: -4, dy: -5).contains(point)
            ? min(max(point.x - thumb.minX, 0), thumb.width)
            : thumb.width / 2
        isDragging = true
        moveThumb(to: point.x)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isDragging else { return }
        moveThumb(to: convert(event.locationInWindow, from: nil).x)
    }

    override func mouseUp(with event: NSEvent) {
        cancelDraggingIfNeeded()
        synchronizeHoverWithMouse()
    }

    private func moveThumb(to x: CGFloat) {
        let track = trackRect
        let travel = track.width - thumbRect.width
        guard travel > 0 else { return }
        position = min(max((x - dragOffset - track.minX) / travel, 0), 1)
        needsDisplay = true
        onScroll?(position)
    }
}

private final class HeaderDropTargetView: NSView {
    private var isActive = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        alphaValue = 0
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setActive(_ active: Bool, animated: Bool) {
        guard isActive != active else { return }
        isActive = active
        let shouldAnimate = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if active {
            isHidden = false
            needsDisplay = true
            if !shouldAnimate {
                alphaValue = 1
                return
            }
            alphaValue = 0
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                animator().alphaValue = 1
            }
        } else if shouldAnimate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                context.timingFunction = CAMediaTimingFunction(name: .easeIn)
                animator().alphaValue = 0
            } completionHandler: { [weak self] in
                guard let self, !self.isActive else { return }
                self.isHidden = true
            }
        } else {
            alphaValue = 0
            isHidden = true
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 2), xRadius: 7, yRadius: 7)
        Theme.accent.withAlphaComponent(0.10).setFill()
        path.fill()
        Theme.accent.withAlphaComponent(0.7).setStroke()
        path.lineWidth = 1
        path.stroke()
    }
}

final class SessionTabsNSView: NSView {
    private enum Item: Hashable { case tab(UUID), group(UUID) }
    private weak var manager: TerminalManager?
    private weak var project: Project?
    private weak var tabDrag: TabSplitDragCoordinator?
    private let scrollView = SessionStripScrollView()
    private let document = SessionStripDocumentView()
    private let selection = WorkspaceSelectionView(frame: .zero)
    private let overlayScroller = SessionStripOverlayScroller()
    private let addButton = WorkspaceChromeButton(symbol: "plus", label: AppCommand.newSession.title)
    private let worktreeMenuItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var rows: [Item: WorkspaceItemView] = [:]
    private var order: [Item] = []
    private var contentObservations: [UUID: AnyCancellable] = [:]
    private var scrollObservation: AnyCancellable?
    private var settingsObservation: AnyCancellable?
    private var pointerTrackingArea: NSTrackingArea?
    private var scrollWheelMonitor: Any?
    private var isPointerInsideStrip = false
    private var refreshScheduled = false
    private var contentWidth: CGFloat = 0
    private var lastViewportWidth: CGFloat = 0
    private var lastSelection: UUID?
    private var revealSelection = true
    private var draggedItem: Item?
    private var dropItem: Item?
    var onWidthChange: (() -> Void)?
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrollView.drawsBackground = false
        clipsToBounds = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.hasHorizontalScroller = false
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .none
        scrollView.verticalScrollElasticity = .none
        scrollView.contentView.postsBoundsChangedNotifications = true
        scrollView.documentView = document
        document.scrollView = scrollView
        document.addSubview(selection)
        for view in [scrollView, overlayScroller, addButton] { addSubview(view) }
        addButton.onAction = { [weak self] in
            guard AppSettings.shared.isCommandEnabled(.newSession) else { return }
            self?.project?.newSession()
        }
        let addMenu = NSMenu()
        addMenu.autoenablesItems = false
        worktreeMenuItem.target = self
        worktreeMenuItem.action = #selector(newSessionInWorktree)
        addMenu.addItem(worktreeMenuItem)
        addButton.menu = addMenu
        overlayScroller.onScroll = { [weak self] position in self?.scroll(to: position) }
        overlayScroller.onDragEnded = { [weak self] in self?.updateOverlayScroller() }
        scrollObservation = NotificationCenter.default.publisher(
            for: NSView.boundsDidChangeNotification, object: scrollView.contentView
        ).sink { [weak self] _ in self?.updateOverlayScroller() }
        settingsObservation = AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.scheduleRefresh() }
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installScrollWheelMonitor()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window { removeScrollWheelMonitor() }
        super.viewWillMove(toWindow: newWindow)
    }

    deinit { removeScrollWheelMonitor() }

    var preferredWidth: CGFloat { contentWidth + controlWidth + 4 }
    private var scale: CGFloat { CGFloat(AppSettings.shared.interfaceScale) }
    private var controlWidth: CGFloat { min(34, max(24, 24 * scale)) }
    // Keep an ungrouped release target reachable when the tab strip overflows.
    private var trailingDropWidth: CGFloat {
        guard let draggedItem,
            case .tab(let id) = draggedItem,
            project?.tabs.first(where: { $0.id == id })?.tabGroupID != nil
        else { return 0 }
        return 28 * scale
    }

    func configure(manager: TerminalManager, project: Project?, tabDrag: TabSplitDragCoordinator) {
        if self.project !== project {
            cancelDrag()
            rows.values.forEach { $0.removeFromSuperview() }
            rows = [:]
            order = []
            contentObservations = [:]
            lastSelection = nil
            scrollView.contentView.scroll(to: .zero)
        }
        self.manager = manager
        self.project = project
        self.tabDrag = tabDrag
        refresh()
    }

    private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refresh()
        }
    }

    private func refresh() {
        guard let project else { contentWidth = 0; return }
        let tabs = project.tabsInStripOrder
        let tabsByID = Dictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var items = tabs.filter { $0.tabGroupID == nil }.map { Item.tab($0.id) }
        for group in project.tabGroups {
            items.append(.group(group.id))
            if !group.isCollapsed {
                items += tabs.filter { $0.tabGroupID == group.id }.map { .tab($0.id) }
            }
        }
        let current = Set(items)
        for key in rows.keys where !current.contains(key) { rows.removeValue(forKey: key)?.removeFromSuperview() }
        if let draggedItem, !current.contains(draggedItem) { cancelDrag() }
        if order != items { revealSelection = true }
        order = items
        var width: CGFloat = 0
        for item in items {
            let row = rows[item] ?? WorkspaceItemView(frame: .zero)
            if rows[item] == nil { rows[item] = row; document.addSubview(row) }
            switch item {
            case .tab(let id):
                guard let tab = tabsByID[id] else { continue }
                configure(row, tab: tab, project: project)
            case .group(let id):
                guard let group = project.tabGroup(id: id) else { continue }
                configure(row, group: group, project: project)
            }
            row.onDrag = { [weak self] event in self?.updateDrag(item: item, event: event) }
            row.onDragEnded = { [weak self] event in self?.finishDrag(item: item, event: event) }
            row.onDragCancelled = { [weak self] in self?.cancelDrag() }
            row.onNavigate = { [weak self] key in self?.navigate(from: item, key: key) }
            row.onScrollWheel = { [weak self] event in self?.scrollWheel(with: event) }
            row.frame = NSRect(x: width, y: 0, width: row.preferredWidth, height: bounds.height)
            width += row.preferredWidth + 3
        }
        width = max(0, width - 3)
        if width != contentWidth { contentWidth = width; revealSelection = true; onWidthChange?() }
        if lastSelection != project.selectedTabID { lastSelection = project.selectedTabID; revealSelection = true }
        observeContent(in: project)
        addButton.configure(symbol: "plus", command: .newSession, pointSize: 11 * scale)
        addButton.isEnabled = AppSettings.shared.isCommandEnabled(.newSession)
        AppSettings.shared.configureCommandMenuItem(worktreeMenuItem, for: .newSessionInWorktree, available: !project.isRemote)
        addButton.toolTip = (addButton.toolTip ?? "") + "\n" + AppCommand.newSessionInWorktree.title
        needsLayout = true
    }

    private func configure(_ row: WorkspaceItemView, tab: PaneTab, project: Project) {
        let content = tab.focusedContent
        let image: NSImage?
        if let path = content?.fileIconPath {
            image = MaterialFileIcon.image(forPath: path, appearance: effectiveAppearance)
        } else if case .browser(let browser) = content, let favicon = browser.favicon {
            image = favicon
        } else {
            image = NSImage(systemSymbolName: content?.systemImage ?? "terminal", accessibilityDescription: nil)
        }
        let groupColor = project.tabGroup(id: tab.tabGroupID).map {
            $0.markerColor ?? .defaultColor
        }
        row.apply(
            title: tab.displayTitle ?? String(localized: "Tab"), icon: image,
            selected: tab.id == project.selectedTabID, grouped: tab.tabGroupID != nil,
            pinned: tab.isPinned, marker: groupColor ?? tab.markerColor,
            count: tab.allPanes.count > 1 ? tab.allPanes.count : nil,
            rollup: tab.agentRollup, dirty: content?.isDirty == true, scale: scale,
            tabStrip: true,
            action: AppSettings.shared.isCommandEnabled(.closePane)
                ? { [weak project, weak tab] in if let tab { project?.close(tab) } } : nil)
        row.toolTip = content?.fileIconPath ?? tab.displayTitle
        row.onSelect = { [weak project, weak tab] in if let tab { project?.selectedTabID = tab.id } }
        row.onRename = { [weak row, weak tab] in
            guard let tab else { return }
            row?.beginRename(value: tab.displayTitle ?? "") { [weak tab] name in
                tab?.customName = Project.normalizedCustomName(name)
            }
        }
        row.menuItems = { [weak self, weak tab] in
            guard let tab else { return [] }
            return self?.tabMenu(tab) ?? []
        }
    }

    private func configure(_ row: WorkspaceItemView, group: SessionTabGroup, project: Project) {
        row.apply(
            title: group.name, icon: nil,
            selected: project.selectedTab?.tabGroupID == group.id,
            group: true, collapsed: group.isCollapsed, grouped: true,
            marker: group.markerColor ?? .defaultColor, compactGroup: true, scale: scale,
            tabStrip: true)
        row.toolTip = String(localized: group.isCollapsed ? "Expand Group" : "Collapse Group")
        row.onSelect = { [weak project] in
            guard let current = project?.tabGroup(id: group.id) else { return }
            project?.setTabGroupCollapsed(!current.isCollapsed, id: group.id)
        }
        row.onRename = nil
        row.menuItems = { [weak self, weak row, weak project] in
            guard let project, let current = project.tabGroup(id: group.id) else { return [] }
            var items: [AppKitContextMenuItem] = [
                .action(title: String(localized: "New Session in Group"), enabled: AppSettings.shared.isCommandEnabled(.newSession)) {
                    project.newSession(inTabGroup: group.id)
                },
                .action(title: String(localized: current.isCollapsed ? "Expand Group" : "Collapse Group")) {
                    project.setTabGroupCollapsed(!current.isCollapsed, id: group.id)
                },
            ]
            items += [
                .separator,
                .action(title: String(localized: "Set Color Marker…")) { [weak project] in
                    guard let project, let latest = project.tabGroup(id: group.id) else { return }
                    ProjectTabColorPanelController.shared.present(
                        tabGroup: latest,
                        apply: { [weak project] color in
                            project?.setTabGroupColor(color, id: group.id)
                        },
                        hostWindow: row?.window
                    )
                },
            ]
            if current.markerColor != nil {
                items.append(
                    .action(title: String(localized: "Remove Color Marker")) {
                        project.setTabGroupColor(nil, id: group.id)
                    })
            }
            items += [
                .separator,
                .action(title: String(localized: "Remove Group")) { [weak self, weak project] in
                    project?.removeTabGroup(group.id)
                    self?.scheduleRefresh()
                },
            ]
            return items
        }
    }

    private func observeContent(in project: Project) {
        let contents = project.tabs.flatMap(\.allContents)
        let ids = Set(contents.map(\.id))
        for id in contentObservations.keys where !ids.contains(id) { contentObservations[id] = nil }
        for content in contents where contentObservations[content.id] == nil {
            let publisher: ObservableObjectPublisher
            switch content {
            case .session(let session): publisher = session.objectWillChange
            case .file(let file): publisher = file.objectWillChange
            case .browser(let browser): publisher = browser.objectWillChange
            case .diff(let diff): publisher = diff.objectWillChange
            }
            contentObservations[content.id] = publisher.receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.scheduleRefresh() }
        }
    }

    override func layout() {
        super.layout()
        let available = max(0, bounds.width - controlWidth - 4)
        scrollView.frame = NSRect(x: 0, y: 0, width: available, height: bounds.height)
        overlayScroller.frame = NSRect(x: 0, y: max(0, bounds.height - 10), width: available, height: 10)
        // Align the button's drawn hover/focus rect vertically with tab selection bounds.
        let addButtonInset = max(0, WorkspaceItemView.tabStripSelectionVerticalInset - WorkspaceChromeButton.highlightInset)
        let addButtonHeight = max(0, bounds.height - addButtonInset * 2)
        addButton.frame = NSRect(
            x: available + 4,
            y: (bounds.height - addButtonHeight) / 2,
            width: controlWidth,
            height: addButtonHeight
        )
        document.frame = NSRect(
            x: 0,
            y: 0,
            width: max(available, contentWidth + trailingDropWidth),
            height: bounds.height
        )
        updatePointerPresence()
        updateOverlayScroller()
        for row in rows.values { row.setFrameSize(NSSize(width: row.frame.width, height: bounds.height)) }
        if lastViewportWidth != available { lastViewportWidth = available; revealSelection = true }
        scroll(by: 0)
        if revealSelection && draggedItem == nil {
            revealSelection = false
            revealSelectedRow()
        }
        selection.follow(lastSelection.flatMap { rows[.tab($0)] }, animated: draggedItem == nil)
    }

    private func revealSelectedRow() {
        guard let project, let tab = project.selectedTab else { return }
        let item: Item =
            project.tabGroup(id: tab.tabGroupID)?.isCollapsed == true
            ? .group(tab.tabGroupID!) : .tab(tab.id)
        guard let row = rows[item] else { return }
        row.scrollToVisible(row.bounds.insetBy(dx: -3, dy: 0))
    }

    private func scroll(by delta: CGFloat) {
        let maximum = max(0, document.bounds.width - scrollView.contentSize.width)
        let x = min(max(0, scrollView.contentView.bounds.minX + delta), maximum)
        scrollView.contentView.scroll(to: NSPoint(x: x, y: 0))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        updateOverlayScroller()
    }

    private func scroll(to position: CGFloat) {
        let maximum = max(0, document.bounds.width - scrollView.contentSize.width)
        scroll(by: min(max(position, 0), 1) * maximum - scrollView.contentView.bounds.minX)
    }

    override func scrollWheel(with event: NSEvent) {
        isPointerInsideStrip = true
        scrollView.scrollWheel(with: event)
        updateOverlayScroller()
    }

    private func installScrollWheelMonitor() {
        guard scrollWheelMonitor == nil, window != nil else { return }
        scrollWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, self.handlesScrollWheel(event) else { return event }
            self.scrollWheel(with: event)
            return nil
        }
    }

    private func removeScrollWheelMonitor() {
        if let scrollWheelMonitor { NSEvent.removeMonitor(scrollWheelMonitor) }
        scrollWheelMonitor = nil
    }

    private func handlesScrollWheel(_ event: NSEvent) -> Bool {
        guard let window,
            event.window === window,
            let rootView = window.contentView?.superview
        else { return false }
        let point = rootView.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
        guard let hitView = rootView.hitTest(point) else { return false }
        return hitView === scrollView || hitView.isDescendant(of: scrollView)
            || hitView === overlayScroller || hitView.isDescendant(of: overlayScroller)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTrackingArea { removeTrackingArea(pointerTrackingArea) }
        let pointerTrackingArea = NSTrackingArea(
            rect: .zero,
            options: [.activeAlways, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self
        )
        addTrackingArea(pointerTrackingArea)
        self.pointerTrackingArea = pointerTrackingArea
    }

    override func mouseEntered(with event: NSEvent) { updatePointerPresence(at: event.locationInWindow) }
    override func mouseMoved(with event: NSEvent) { updatePointerPresence(at: event.locationInWindow) }

    override func mouseExited(with event: NSEvent) {
        isPointerInsideStrip = false
        updateOverlayScroller()
    }

    private func updatePointerPresence() {
        guard let window else { return }
        updatePointerPresence(at: window.mouseLocationOutsideOfEventStream)
    }

    private func updatePointerPresence(at locationInWindow: NSPoint) {
        isPointerInsideStrip = scrollView.frame.contains(convert(locationInWindow, from: nil))
        updateOverlayScroller()
    }

    private func updateOverlayScroller() {
        let viewportWidth = scrollView.contentSize.width
        let maximum = max(0, document.bounds.width - viewportWidth)
        let position = maximum > 0 ? scrollView.contentView.bounds.minX / maximum : 0
        overlayScroller.update(
            position: position,
            viewportWidth: viewportWidth,
            contentWidth: document.bounds.width,
            visible: isPointerInsideStrip || overlayScroller.isDragging
        )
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
            return frame.insetBy(dx: -5 * scale, dy: 0).contains(location)
        }
    }

    private func updateDrag(item: Item, event: NSEvent) {
        guard let project, let manager, let tabDrag else { return }
        if draggedItem != item {
            draggedItem = item
            needsLayout = true
        }
        dropItem = self.item(at: event, extendingGroupTargets: true)
        for (key, row) in rows { row.isDropTarget = key == dropItem && key != item }
        if case .tab(let id) = item {
            tabDrag.update(sourceTabID: id, location: workspaceGlobalPoint(event), in: project, manager: manager)
        }
        let point = convert(event.locationInWindow, from: nil)
        if scrollView.frame.contains(point) {
            if point.x < scrollView.frame.minX + 18 { scroll(by: -12) }
            if point.x > scrollView.frame.maxX - 18 { scroll(by: 12) }
        }
    }

    private func finishDrag(item: Item, event: NSEvent) {
        guard let project else { cancelDrag(); return }
        let target = self.item(at: event, extendingGroupTargets: true)
        switch (item, target) {
        case (.group(let source), .group(let destination)):
            project.moveTabGroup(source, to: destination)
        case (.tab(let source), .group(let destination)):
            project.moveTab(source, toGroup: destination)
        case (.tab(let source), .tab(let destination)):
            let sourceTab = project.tabs.first { $0.id == source }
            let destinationTab = project.tabs.first { $0.id == destination }
            if sourceTab?.isPinned != destinationTab?.isPinned,
                let groupID = destinationTab?.tabGroupID
            {
                project.moveTab(source, toGroup: groupID)
            } else {
                project.moveTab(source, to: destination)
            }
        case (.tab(let source), nil):
            if documentPoint(at: event) != nil {
                project.moveTab(source, toGroup: nil)
            } else {
                if let manager {
                    tabDrag?.update(sourceTabID: source, location: workspaceGlobalPoint(event), in: project, manager: manager)
                }
                tabDrag?.commit()
            }
        default: break
        }
        cancelDrag()
        refresh()
    }

    private func cancelDrag() {
        draggedItem = nil
        dropItem = nil
        tabDrag?.cancel()
        rows.values.forEach { $0.isDropTarget = false }
        needsLayout = true
        NSCursor.arrow.set()
    }

    private func navigate(from item: Item, key: UInt16) {
        guard let index = order.firstIndex(of: item), !order.isEmpty else { return }
        let offset = key == 123 || key == 126 ? -1 : 1
        let next = order[(index + offset + order.count) % order.count]
        guard let row = rows[next] else { return }
        row.scrollToVisible(row.bounds)
        window?.makeFirstResponder(row)
    }

    private func tabMenu(_ tab: PaneTab) -> [AppKitContextMenuItem] {
        guard let project, let manager else { return [] }
        var items: [AppKitContextMenuItem] = []
        if !project.isRemote, AppSettings.shared.isCommandEnabled(.newSessionInWorktree) {
            items += [
                .action(title: AppCommand.newSessionInWorktree.title) {
                    guard AppSettings.shared.isCommandEnabled(.newSessionInWorktree) else { return }
                    manager.promptForWorktreeSession(in: project)
                }, .separator,
            ]
        }
        items += [
            .action(title: String(localized: tab.isPinned ? "Unpin Tab" : "Pin Tab")) { project.setPinned(!tab.isPinned, for: tab) },
            .action(title: String(localized: "Rename…")) { [weak self] in self?.rows[.tab(tab.id)]?.onRename?() },
        ]
        if tab.customName != nil { items.append(.action(title: String(localized: "Use Automatic Title")) { tab.customName = nil }) }
        var groupItems: [AppKitContextMenuItem] = [
            .action(title: String(localized: "New Tab Group")) { [weak self] in
                project.createTabGroup(containing: tab)
                self?.refresh()
            }
        ]
        let otherGroups = project.tabGroups.filter { tab.tabGroupID != $0.id }
        if !otherGroups.isEmpty { groupItems.append(.separator) }
        groupItems += otherGroups.map { group in
            .action(title: group.name) { project.moveTab(tab.id, toGroup: group.id) }
        }
        if tab.tabGroupID != nil {
            groupItems.append(.separator)
            groupItems.append(.action(title: String(localized: "Remove from Group")) { project.moveTab(tab.id, toGroup: nil) })
        }
        items.append(.separator)
        if groupItems.count == 1 {
            items += groupItems
        } else {
            items.append(.submenu(title: String(localized: "Move to Group"), items: groupItems))
        }
        items.append(.separator)
        items.append(
            .action(title: String(localized: "Set Color Marker…")) {
                ProjectTabColorPanelController.shared.present(
                    tab: tab,
                    hostWindow: self.rows[.tab(tab.id)]?.window
                )
            })
        if tab.markerColor != nil { items.append(.action(title: String(localized: "Remove Color Marker")) { tab.markerColor = nil }) }
        if case .file(let file) = tab.focusedContent, !project.isRemote {
            items.append(
                .action(title: String(localized: "Reveal in Finder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: file.path)])
                })
            items.append(
                .action(title: String(localized: "Copy Absolute Path")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(file.path, forType: .string)
                })
        }
        if case .browser(let browser) = tab.focusedContent, !browser.urlString.isEmpty {
            if browser.shareURL != nil {
                items.append(.action(title: String(localized: "Open in Default Browser")) { browser.openInDefaultBrowser() })
            }
            items.append(
                .action(title: String(localized: "Copy Address")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(browser.urlString, forType: .string)
                })
        }
        if tab.diffs.isEmpty {
            let destinations = manager.tabMoveDestinations(for: tab.id, in: project.id).filter(\.isEnabled)
            var moveItems: [AppKitContextMenuItem] = [
                .action(title: String(localized: "New Ungrouped Project")) { [weak self] in
                    let result = manager.moveTabToNewProject(id: tab.id, from: project.id, in: nil)
                    if let failure = result.failure { self?.tabDrag?.presentMoveFailure(failure) }
                }
            ]
            if !destinations.isEmpty { moveItems.append(.separator) }
            moveItems += destinations.map { destination in
                let title = destination.windowTitle.map { "\(destination.title) — \($0)" } ?? destination.title
                return .action(title: title) { [weak self] in
                    let result = manager.moveTab(id: tab.id, from: project.id, to: destination.projectID, in: destination.managerID)
                    if let failure = result.failure { self?.tabDrag?.presentMoveFailure(failure) }
                }
            }
            items += [.separator, .submenu(title: String(localized: "Move Tab to Project"), items: moveItems), .separator]
        } else {
            items.append(.separator)
        }
        let canClose = AppSettings.shared.isCommandEnabled(.closePane)
        items.append(.action(title: String(localized: "Close"), enabled: canClose) { project.close(tab) })
        if project.tabs.count > 1 {
            items.append(.action(title: String(localized: "Close Others"), enabled: canClose) { project.closeOthers(tab) })
        }
        if project.tabsInStripOrder.last?.id != tab.id {
            items.append(.action(title: String(localized: "Close Tabs to the Right"), enabled: canClose) { project.closeToRight(of: tab) })
        }
        if project.hasFiles || project.hasDiffs {
            items.append(.separator)
            if project.hasFiles {
                items.append(.action(title: String(localized: "Close Files"), enabled: canClose) { project.closeFiles() })
            }
            if project.hasDiffs {
                items.append(.action(title: String(localized: "Close Diffs"), enabled: canClose) { project.closeDiffs() })
            }
        }
        if project.tabs.count > 1 {
            items += [.separator, .action(title: String(localized: "Close All"), enabled: canClose) { project.closeAll() }]
        }
        return items
    }

    @objc private func newSessionInWorktree() {
        guard AppSettings.shared.isCommandEnabled(.newSessionInWorktree) else { return }
        guard let project else { return }
        manager?.promptForWorktreeSession(in: project)
    }
}
