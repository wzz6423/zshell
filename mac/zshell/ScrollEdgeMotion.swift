//
//  ScrollEdgeMotion.swift
//  zshell
//

import AppKit
import QuartzCore

/// Only the layers at the two edges change. Keep layout, scrolling and hit testing in document coordinates.
final class ScrollEdgeMotion {
    protocol Container {
        func applyScrollMotion(_ motion: ScrollEdgeMotion)
    }

    enum Item {
        case content, title, sidebar, section
    }

    private var scaled: [CALayer: ReferenceWritableKeyPath<CALayer, CATransform3D>] = [:]
    private weak var document: NSView?
    private var viewport = NSRect.zero
    private let fadesRows: Bool

    init(fadesRows: Bool = false) {
        self.fadesRows = fadesRows
    }

    func update(in scroll: NSScrollView, enabled: Bool = true, items: (ScrollEdgeMotion) -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let previous = scaled
        scaled = [:]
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
            if intersectsEdge(view) { container.applyScrollMotion(self) }
            return
        }
        let frame = view.superview === document ? view.frame : view.convert(view.bounds, to: document)
        // Long editors and previews can span both edges at once.
        guard includingOffscreen || viewport.intersects(frame), frame.height < viewport.height / 2 else { return }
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
        transform.m41 = (1 - scale) * layer.bounds.width * (anchor - layer.anchorPoint.x)
        transform.m42 = (1 - scale) * layer.bounds.height * (0.5 - layer.anchorPoint.y)
        // NSTableView resets cell transforms during layout. Scale the row's contents without changing its geometry.
        let key = view is NSTableRowView ? \CALayer.sublayerTransform : \CALayer.transform
        if !CATransform3DEqualToTransform(layer[keyPath: key], transform) { layer[keyPath: key] = transform }
        if fadesRows { layer.opacity = Float(1 - 0.42 * progress * progress) }
        scaled[layer] = key
    }
}

extension NSScrollView {
    func useThinScrollers(horizontal: Bool = false, style: NSScroller.Style? = nil) {
        if let style { scrollerStyle = style }
        autohidesScrollers = true
        hasVerticalScroller = true
        hasHorizontalScroller = horizontal
        verticalScroller = ThinScroller()
        if horizontal { horizontalScroller = ThinScroller() }
        reflectScrolledClipView(contentView)
    }
}

final class ThinScroller: NSScroller {
    static let thickness: CGFloat = 3
    override class var isCompatibleWithOverlayScrollers: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        controlSize = .mini
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var thinKnobRect: NSRect {
        var knob = rect(for: .knob)
        if bounds.height > bounds.width {
            knob.origin.x = floor((knob.width > 0 ? knob.midX : bounds.midX) - Self.thickness / 2)
            knob.size.width = Self.thickness
        } else {
            knob.origin.y = floor((knob.height > 0 ? knob.midY : bounds.midY) - Self.thickness / 2)
            knob.size.height = Self.thickness
        }
        return knob
    }

    override func drawKnob() { Self.drawThumb(in: thinKnobRect) }

    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}

    static func drawThumb(in rect: NSRect) {
        NSColor.secondaryLabelColor.setFill()
        NSBezierPath(roundedRect: rect, xRadius: thickness / 2, yRadius: thickness / 2).fill()
    }
}

final class SidebarListScrollView: NSScrollView {
    private let motion = ScrollEdgeMotion(fadesRows: true)
    private var pending = false
    var applyMotion: ((ScrollEdgeMotion) -> Void)?

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        if clipView === contentView { scheduleMotion() }
    }

    override func layout() {
        super.layout()
        scheduleMotion()
    }

    // Wait for AppKit to finish recycling table cells and laying out expanded commits.
    func scheduleMotion() {
        guard !pending, applyMotion != nil else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            defer { pending = false }
            guard let applyMotion else { return }
            documentView?.layoutSubtreeIfNeeded()
            motion.update(in: self, enabled: window != nil && !isHiddenOrHasHiddenAncestor, items: applyMotion)
        }
    }
}
