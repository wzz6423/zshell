//
//  SettingsNavigationMotion.swift
//  zshell
//

import AppKit
import QuartzCore

enum SettingsNavigationMotion {
    static let selectionDuration: TimeInterval = 0.26
    static let selectionBounce: CGFloat = 0.15 + 0.08
    static let paneDuration: TimeInterval = 0.28
    static let paneSettlingDuration = CASpringAnimation(perceptualDuration: paneDuration, bounce: 0).settlingDuration

    static func animateSelection(_ layer: CALayer, from current: NSRect, to frame: NSRect) {
        let position = CASpringAnimation(
            perceptualDuration: selectionDuration,
            bounce: selectionBounce
        )
        position.keyPath = "position"
        position.fromValue = NSValue(
            point: NSPoint(
                x: current.minX + current.width * layer.anchorPoint.x,
                y: current.minY + current.height * layer.anchorPoint.y
            ))
        position.toValue = NSValue(
            point: NSPoint(
                x: frame.minX + frame.width * layer.anchorPoint.x,
                y: frame.minY + frame.height * layer.anchorPoint.y
            ))
        position.duration = position.settlingDuration
        let size = CASpringAnimation(
            perceptualDuration: selectionDuration,
            bounce: selectionBounce
        )
        size.keyPath = "bounds.size"
        size.fromValue = NSValue(size: current.size)
        size.toValue = NSValue(size: frame.size)
        size.duration = position.duration
        let animation = CAAnimationGroup()
        animation.animations = [position, size]
        animation.duration = position.duration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        layer.add(animation, forKey: "settings.selection.frame")
    }

    struct PaneState {
        let opacity: Float

        static let identity = PaneState(opacity: 1)
    }

    static func paneState(of layer: CALayer) -> PaneState {
        let visible = layer.presentation() ?? layer
        return PaneState(opacity: visible.opacity)
    }

    @discardableResult
    static func interruptPaneTransition(_ layer: CALayer) -> PaneState {
        let state = paneState(of: layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "settingsPaneEntry")
        layer.removeAnimation(forKey: "settingsPaneExit")
        layer.transform = CATransform3DIdentity
        layer.opacity = state.opacity
        layer.filters = nil
        CATransaction.commit()
        return state
    }

    static func resetPaneTransition(_ layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "settingsPaneEntry")
        layer.removeAnimation(forKey: "settingsPaneExit")
        layer.transform = CATransform3DIdentity
        layer.opacity = 1
        layer.filters = nil
        CATransaction.commit()
    }

    static func animatePane(
        _ layer: CALayer, exiting: Bool, beginTime: CFTimeInterval, from state: PaneState? = nil
    ) {
        let start = state ?? (exiting ? interruptPaneTransition(layer) : nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = exiting ? 0 : 1
        layer.filters = nil
        let animation = paneTransition(exiting: exiting, from: start)
        animation.beginTime = layer.convertTime(beginTime, from: nil)
        layer.add(animation, forKey: exiting ? "settingsPaneExit" : "settingsPaneEntry")
        CATransaction.commit()
    }

    static func paneTransition(
        exiting: Bool, from state: PaneState? = nil
    ) -> CAAnimationGroup {
        let start = state ?? (exiting ? .identity : PaneState(opacity: 0))
        let end = exiting ? PaneState(opacity: 0) : .identity
        let animation = CAAnimationGroup()
        animation.duration = paneSettlingDuration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        let opacity = CASpringAnimation(perceptualDuration: paneDuration, bounce: 0)
        opacity.keyPath = "opacity"
        opacity.fromValue = start.opacity
        opacity.toValue = end.opacity
        opacity.duration = paneSettlingDuration
        animation.animations = [opacity]
        animation.fillMode = .backwards
        return animation
    }
}

class SettingsHoverButton: NSButton {
    private var hoverTrackingArea: NSTrackingArea?
    private(set) var isHovered = false {
        didSet {
            if oldValue != isHovered { needsDisplay = true }
        }
    }

    // Wrapping labels otherwise start text selection instead of tracking the button.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, frame.contains(point), super.hitTest(point) != nil else { return nil }
        return self
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        // For unclipped views, visibleRect can include neighboring buttons.
        let rect = bounds.intersection(visibleRect)
        if hoverTrackingArea?.rect != rect {
            if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
            hoverTrackingArea = nil
            if !rect.isEmpty {
                let area = NSTrackingArea(rect: rect, options: [.mouseEnteredAndExited, .activeInKeyWindow], owner: self)
                addTrackingArea(area)
                hoverTrackingArea = area
            }
        }
        isHovered =
            window.map {
                $0.isKeyWindow && !isHiddenOrHasHiddenAncestor && rect.contains(convert($0.mouseLocationOutsideOfEventStream, from: nil))
            } ?? false
    }

    override func viewDidHide() {
        super.viewDidHide()
        isHovered = false
    }

    override func mouseEntered(with event: NSEvent) { isHovered = true }
    override func mouseExited(with event: NSEvent) { isHovered = false }
}

final class SettingsPaneViewportView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        dirtyRect.fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

final class SettingsScrollView: NSScrollView {
    private static let edgeDepth: CGFloat = 42
    private let edgeMask = CAGradientLayer()
    var isTransitioningOut = false {
        didSet {
            verticalScroller?.alphaValue = isTransitioningOut ? 0 : 1
            updateEffects()
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        contentView.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func tile() {
        super.tile()
        updateEffects()
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        if clipView === contentView { updateEffects() }
    }

    private func updateEffects() {
        let clip = contentView.bounds
        guard let viewport = contentView.layer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        guard !isTransitioningOut, let documentView, !clip.isEmpty,
            documentView.frame.height + contentInsets.top + contentInsets.bottom > clip.height
        else {
            viewport.mask = nil
            return
        }
        let before = clip.minY - documentView.frame.minY + contentInsets.top
        let after = documentView.frame.maxY - clip.maxY + contentInsets.bottom
        let topDistance = documentView.isFlipped ? before : after
        let bottomDistance = documentView.isFlipped ? after : before
        guard topDistance > 0 || bottomDistance > 0 else {
            viewport.mask = nil
            return
        }
        let topAlpha = 1 - min(1, max(0, topDistance) / 20)
        let bottomAlpha = 1 - min(1, max(0, bottomDistance) / 20)
        let depth = min(Self.edgeDepth, clip.height / 2) / clip.height
        edgeMask.colors = [
            NSColor.black.withAlphaComponent(topAlpha).cgColor,
            NSColor.black.cgColor,
            NSColor.black.cgColor,
            NSColor.black.withAlphaComponent(bottomAlpha).cgColor,
        ]
        edgeMask.locations = [0, NSNumber(value: depth), NSNumber(value: 1 - depth), 1]
        edgeMask.startPoint = NSPoint(x: 0, y: contentView.isFlipped ? 0 : 1)
        edgeMask.endPoint = NSPoint(x: 0, y: contentView.isFlipped ? 1 : 0)
        edgeMask.frame = viewport.bounds
        viewport.mask = edgeMask
    }
}
