//
//  SidebarMotion.swift
//  zshell
//

import AppKit
import QuartzCore

/// The terminal adopts its final grid once. Only the sidebar moves during the transition.
final class SidebarMotion {
    enum Edge { case left, right }

    static let key = "sidebar.slide"
    private let edge: Edge
    private weak var sidebar: NSView?
    private(set) weak var outgoing: NSView?
    private var entrance: CGFloat?

    init(edge: Edge) { self.edge = edge }

    // Visibility changes remove the native view. Take its last image before teardown
    // so file watchers, Git observations and session polling can stop immediately.
    func prepare(showing: Bool, in window: NSWindow?) {
        let current = showing ? outgoing : sidebar
        let progress = hiddenFraction(of: current) ?? (showing ? 1 : 0)
        outgoing?.removeFromSuperview()
        outgoing = nil
        entrance = nil
        guard let window, window.isVisible, !window.inLiveResize, !window.isMiniaturized,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        else { return }
        if showing {
            entrance = progress
            sidebar?.needsLayout = true
            return
        }
        guard let sidebar, sidebar.window === window, !sidebar.isHiddenOrHasHiddenAncestor,
            let content = window.contentView, let parent = content.superview,
            let image = sidebar.paneSnapshot()
        else { return }
        let snapshot = SidebarImageView(frame: sidebar.convert(sidebar.bounds, to: parent))
        snapshot.setAccessibilityElement(false)
        snapshot.wantsLayer = true
        snapshot.layer?.backgroundColor = Theme.sidebar.cgColor
        snapshot.image = image
        parent.addSubview(snapshot, positioned: .above, relativeTo: content)
        outgoing = snapshot
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak snapshot] in snapshot?.removeFromSuperview() }
        slide(snapshot, from: progress, to: 1)
        CATransaction.commit()
    }

    func layout(_ view: NSView) {
        guard !view.bounds.isEmpty, view.window != nil else { return }
        sidebar = view
        guard let entrance else { return }
        self.entrance = nil
        slide(view, from: entrance, to: 0)
    }

    private func hiddenFraction(of view: NSView?) -> CGFloat? {
        guard let view, view.bounds.width > 0, let layer = view.layer,
            layer.animation(forKey: Self.key) != nil, let current = layer.presentation()
        else { return nil }
        return min(1, abs(current.transform.m41) / view.bounds.width)
    }

    private func slide(_ view: NSView, from start: CGFloat, to end: CGFloat) {
        view.wantsLayer = true
        let distance = edge == .left ? -view.bounds.width : view.bounds.width
        let shift = CABasicAnimation(keyPath: "transform.translation.x")
        shift.fromValue = start * distance
        shift.toValue = end * distance
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1 - start
        fade.toValue = 1 - end
        let group = CAAnimationGroup()
        group.animations = [shift, fade]
        group.duration = SelectionMotion.fadeDuration * max(0.35, abs(start - end))
        group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        if end == 1 {
            group.fillMode = .forwards
            group.isRemovedOnCompletion = false
        }
        view.layer?.add(group, forKey: Self.key)
    }
}

private final class SidebarImageView: NSImageView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
