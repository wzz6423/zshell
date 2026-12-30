//
//  ScrollEdgeMotion.swift
//  zshell
//

import AppKit
import QuartzCore

/// Only the layers at the two edges change. Keep layout, scrolling and hit testing in document coordinates.
final class ScrollEdgeMotion {
    protocol Container: AnyObject {
        func applyScrollMotion(_ motion: ScrollEdgeMotion)
        func didResetScrollMotion()
    }

    private final class WeakContainer {
        weak var value: Container?
        init(value: Container) { self.value = value }
    }

    enum Item {
        case content, title, sidebar, section
    }

    private var scaled: [CALayer: ReferenceWritableKeyPath<CALayer, CATransform3D>] = [:]
    private var activeContainers: [ObjectIdentifier: WeakContainer] = [:]
    private(set) var needsDeferredUpdate = false
    private weak var document: NSView?
    private var viewport = NSRect.zero
    private let fadesRows: Bool

    init(fadesRows: Bool = false) {
        self.fadesRows = fadesRows
    }

    func register(_ container: Container) {
        activeContainers[ObjectIdentifier(container)] = WeakContainer(value: container)
    }

    func update(in scroll: NSScrollView, enabled: Bool = true, items: (ScrollEdgeMotion) -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let previous = scaled
        let previousContainers = activeContainers
        scaled = [:]
        activeContainers = [:]
        needsDeferredUpdate = false
        if enabled, let document = scroll.documentView, !scroll.contentView.bounds.isEmpty,
            document.frame.height + scroll.contentInsets.top + scroll.contentInsets.bottom > scroll.contentView.bounds.height,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        {
            self.document = document
            viewport = document.convert(scroll.contentView.bounds, from: scroll.contentView)
            items(self)
        }
        for (layer, transform) in previous where scaled[layer] == nil {
            layer[keyPath: transform] = CATransform3DIdentity
            if fadesRows { layer.opacity = 1 }
        }
        for (id, container) in previousContainers where activeContainers[id] == nil {
            container.value?.didResetScrollMotion()
        }
    }

    func intersectsEdge(_ view: NSView) -> Bool {
        guard !view.isHidden, let document else { return false }
        let frame = view.convert(view.bounds, to: document)
        return viewport.intersects(frame) && (frame.minY < viewport.minY + 76 || frame.maxY > viewport.maxY - 76)
    }

    func applyRows(in table: NSTableView) {
        guard let document, !table.isHiddenOrHasHiddenAncestor else { return }
        // Git tables are sections of a much taller document. Never realize cells just to animate them.
        let visible = table.convert(viewport, from: document)
        let depth = min(68, visible.height / 2)
        for y in [visible.minY, visible.maxY - depth] {
            let strip = NSRect(x: visible.minX, y: y, width: visible.width, height: depth).intersection(table.bounds)
            guard !strip.isEmpty else { continue }
            let rows = table.rows(in: strip)
            guard rows.location != NSNotFound else { continue }
            for row in rows.location ..< NSMaxRange(rows) {
                if let rowView = table.rowView(atRow: row, makeIfNecessary: false) {
                    apply(rowView, as: .sidebar)
                } else {
                    needsDeferredUpdate = true
                }
            }
        }
    }

    // Search results and release notes can contain hundreds of rows, in document order.
    func applyRows<Row: NSView>(_ rows: [Row], as item: Item, includingAdjacentRows: Bool = false) {
        guard let document else { return }
        var first = rows.startIndex
        var end = rows.endIndex
        while first < end {
            let mid = (first + end) / 2
            let row = rows[mid]
            if row.convert(row.bounds, to: document).maxY <= viewport.minY {
                first = mid + 1
            } else {
                end = mid
            }
        }
        if includingAdjacentRows, first > rows.startIndex { first -= 1 }
        for row in rows[first...] {
            let belowViewport = row.convert(row.bounds, to: document).minY >= viewport.maxY
            if belowViewport, !includingAdjacentRows { break }
            apply(row, as: item, includingOffscreen: includingAdjacentRows)
            if belowViewport { break }
        }
    }

    func apply(_ view: NSView, as item: Item = .content, includingOffscreen: Bool = false) {
        guard !view.isHidden, let document else { return }
        if let container = view as? Container {
            if intersectsEdge(view) {
                register(container)
                container.applyScrollMotion(self)
            }
            return
        }
        let frame = view.superview === document ? view.frame : view.convert(view.bounds, to: document)
        // Long editors and previews can span both edges at once.
        guard includingOffscreen || viewport.intersects(frame), frame.height > 0, frame.height < viewport.height / 2 else { return }
        let sidebar = item == .sidebar || item == .section
        let top: CGFloat = sidebar ? (viewport.minY > 0.5 ? 64 : 0) : (item == .title ? 24 : 76)
        let bottom: CGFloat = sidebar ? 68 : 76
        let margin: CGFloat = item == .title ? 32 : 24
        let scale: CGFloat
        let progress: CGFloat
        if top > 0, frame.minY < viewport.minY + top {
            let distance = fadesRows ? min(1, viewport.minY / margin) : 1
            progress = min(1, (viewport.minY + top - frame.minY) / (top + margin)) * distance
            scale = 1 - 0.10 * progress * progress
        } else if frame.maxY > viewport.maxY - bottom {
            let distance = fadesRows ? min(1, (document.bounds.maxY - viewport.maxY) / margin) : 1
            guard distance > 0 else { return }
            progress = min(1, (frame.maxY - viewport.maxY + bottom) / (bottom + margin)) * distance
            scale = 1 + 0.04 * progress * progress
        } else {
            return
        }
        if !view.wantsLayer { view.wantsLayer = true }
        guard let layer = view.layer else { return }
        let anchor: CGFloat = item == .title || item == .section ? 0 : 0.5
        var transform = CATransform3DMakeScale(scale, scale, 1)
        transform.m41 = (1 - scale) * view.bounds.width * (anchor - layer.anchorPoint.x)
        transform.m42 = (1 - scale) * view.bounds.height * (0.5 - layer.anchorPoint.y)
        // NSTableView resets cell transforms during layout. Scale the row's contents without changing its geometry.
        let key = view is NSTableRowView ? \CALayer.sublayerTransform : \CALayer.transform
        if !CATransform3DEqualToTransform(layer[keyPath: key], transform) { layer[keyPath: key] = transform }
        if fadesRows { layer.opacity = Float(1 - 0.42 * progress * progress) }
        scaled[layer] = key
    }
}

extension ScrollEdgeMotion.Container {
    func didResetScrollMotion() {}
}

extension NSScrollView {
    /// Configures this scroll view to use the shared midpoint scrollbar on
    /// every enabled axis, defaulting to overlay layout so no gutter is reserved.
    func useThinScrollers(horizontal: Bool = false, style: NSScroller.Style? = .overlay) {
        if let style { scrollerStyle = style }
        autohidesScrollers = true
        hasVerticalScroller = true
        hasHorizontalScroller = horizontal
        if !(verticalScroller is ThinScroller) {
            verticalScroller = ThinScroller()
        }
        if horizontal, !(horizontalScroller is ThinScroller) {
            horizontalScroller = ThinScroller()
        }
        reflectScrolledClipView(contentView)
    }
}

/// Overlay-compatible `NSScroller` shared across Zshell, tuned to the visual
/// midpoint between the previous 1pt sidebar thumb (0.28 alpha) and the native
/// macOS overlay scroller's 6pt resting thumb (~0.50 alpha).
final class ThinScroller: NSScroller {
    static let restingThickness: CGFloat = 3.5
    static let thickness: CGFloat = restingThickness
    static let activeThickness: CGFloat = 5.0
    static let restingAlpha: CGFloat = 0.39
    static let activeAlpha: CGFloat = 0.52
    static let edgeInset: CGFloat = 3
    static let minThumbLength: CGFloat = 24
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    private var hoverTrackingArea: NSTrackingArea?
    private var isPointerInside = false
    private var isDraggingThumb = false

    private var isActive: Bool { isPointerInside || isDraggingThumb }

    static func thumbColor(active: Bool) -> NSColor {
        NSColor.labelColor.withAlphaComponent(active ? activeAlpha : restingAlpha)
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // Never clear `trackingAreas` wholesale: NSScroller keeps its own
        // internal tracking areas for overlay fade and rollover behavior.
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        synchronizeHoverWithMouse()
    }

    override func mouseEntered(with event: NSEvent) {
        // Forward NSScroller's internal tracking areas without mutating our hover state.
        if let trackingArea = event.trackingArea, trackingArea !== hoverTrackingArea {
            super.mouseEntered(with: event)
            return
        }
        guard !isPointerInside else { return }
        isPointerInside = true
        if !isHiddenOrHasHiddenAncestor && alphaValue > 0.01 {
            needsDisplay = true
        }
    }

    override func mouseExited(with event: NSEvent) {
        if let trackingArea = event.trackingArea, trackingArea !== hoverTrackingArea {
            super.mouseExited(with: event)
            return
        }
        guard isPointerInside else { return }
        isPointerInside = false
        if !isHiddenOrHasHiddenAncestor && alphaValue > 0.01 {
            needsDisplay = true
        }
    }

    override func mouseDown(with event: NSEvent) {
        isDraggingThumb = true
        needsDisplay = true
        // AppKit tracks the drag synchronously until mouse-up.
        super.mouseDown(with: event)
        isDraggingThumb = false
        synchronizeHoverWithMouse()
        needsDisplay = true
    }

    override func viewDidHide() {
        super.viewDidHide()
        isPointerInside = false
        isDraggingThumb = false
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            isPointerInside = false
            isDraggingThumb = false
        } else {
            synchronizeHoverWithMouse()
        }
    }

    private func synchronizeHoverWithMouse() {
        guard let window, NSApp.isActive, !isHiddenOrHasHiddenAncestor else {
            if isPointerInside {
                isPointerInside = false
                needsDisplay = true
            }
            return
        }
        let inside = bounds.intersection(visibleRect).contains(
            convert(window.mouseLocationOutsideOfEventStream, from: nil)
        )
        if isPointerInside != inside {
            isPointerInside = inside
            needsDisplay = true
        }
    }

    var thinKnobRect: NSRect {
        let knob = rect(for: .knob)
        let isHorizontal = bounds.width > bounds.height
        let targetThickness = isActive ? Self.activeThickness : Self.restingThickness
        // Clamp to AppKit's knob layer dimension so small/mini controls never clip the pill.
        let maxThickness = isHorizontal ? knob.height : knob.width
        let thickness = maxThickness > 0 ? min(targetThickness, maxThickness) : targetThickness
        if isHorizontal {
            let y =
                knob.height > 0
                ? (isFlipped ? knob.maxY - thickness : knob.minY)
                : (isFlipped ? bounds.maxY - Self.edgeInset - thickness : Self.edgeInset)
            return NSRect(x: knob.minX, y: y, width: knob.width, height: thickness)
        }
        let x = knob.width > 0 ? knob.maxX - thickness : bounds.maxX - Self.edgeInset - thickness
        return NSRect(x: x, y: knob.minY, width: thickness, height: knob.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        // Legacy non-layer drawing calls `draw(_:)` directly; paint only the thumb.
        drawKnob()
    }

    override func drawKnob() {
        guard !rect(for: .knob).isEmpty else { return }
        Self.drawThumb(in: thinKnobRect, active: isActive)
    }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {
        // Intentionally empty: keep the floating overlay thumb free of a track background.
    }

    static func drawThumb(in rect: NSRect, active: Bool = false) {
        guard !rect.isEmpty else { return }
        let radius = min(rect.width, rect.height) / 2
        thumbColor(active: active).setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
    }

    static func installInSubtree(of root: NSView) {
        if let scrollView = root as? NSScrollView,
            scrollView.hasVerticalScroller || scrollView.hasHorizontalScroller
        {
            scrollView.useThinScrollers(horizontal: scrollView.hasHorizontalScroller, style: .overlay)
        }
        for subview in root.subviews {
            installInSubtree(of: subview)
        }
    }
}

final class SidebarListScrollView: NSScrollView {
    private let motion = ScrollEdgeMotion(fadesRows: true)
    private var pending = false
    var applyMotion: ((ScrollEdgeMotion) -> Void)?

    // Keep row transforms and history rail geometry locked to the same frame
    // and transaction as clip-view scrolling; concurrent responsive scrolling
    // can shift pre-rendered overdraw ahead of main-thread ScrollEdgeMotion updates.
    override class var isCompatibleWithResponsiveScrolling: Bool { false }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        if clipView === contentView { updateMotion() }
    }

    override func layout() {
        super.layout()
        scheduleMotion()
    }

    func updateMotion(scheduleIfDeferred: Bool = true) {
        guard let applyMotion else { return }
        motion.update(in: self, enabled: window != nil && !isHiddenOrHasHiddenAncestor, items: applyMotion)
        if scheduleIfDeferred, motion.needsDeferredUpdate { scheduleMotion() }
    }

    // Wait for AppKit to finish recycling table cells and laying out expanded commits.
    func scheduleMotion() {
        guard !pending, applyMotion != nil else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { pending = false }
            documentView?.layoutSubtreeIfNeeded()
            updateMotion(scheduleIfDeferred: false)
        }
    }
}
