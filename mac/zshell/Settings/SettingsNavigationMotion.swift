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

    struct PaneState {
        let offsetX: CGFloat
        let opacity: Float

        static let identity = PaneState(offsetX: 0, opacity: 1)

        var transform: CATransform3D {
            CATransform3DMakeTranslation(offsetX, 0, 0)
        }
    }

    static func direction<Category: Equatable>(from current: Category, to target: Category, order: [Category]) -> CGFloat {
        guard let currentIndex = order.firstIndex(of: current), let targetIndex = order.firstIndex(of: target) else {
            return 1
        }
        return targetIndex >= currentIndex ? 1 : -1
    }

    static func paneState(of layer: CALayer) -> PaneState {
        let visible = layer.presentation() ?? layer
        return PaneState(
            offsetX: CGFloat(visible.transform.m41),
            opacity: visible.opacity
        )
    }

    @discardableResult
    static func interruptPaneTransition(_ layer: CALayer) -> PaneState {
        let state = paneState(of: layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "settingsPaneEntry")
        layer.removeAnimation(forKey: "settingsPaneExit")
        layer.transform = state.transform
        layer.opacity = state.opacity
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
        CATransaction.commit()
    }

    static func animatePane(
        _ layer: CALayer, direction: CGFloat, exiting: Bool, beginTime: CFTimeInterval, from state: PaneState? = nil
    ) {
        let start = state ?? (exiting ? interruptPaneTransition(layer) : nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DIdentity
        layer.opacity = exiting ? 0 : 1
        let animation = paneTransition(direction: direction, exiting: exiting, from: start)
        animation.beginTime = layer.convertTime(beginTime, from: nil)
        layer.add(animation, forKey: exiting ? "settingsPaneExit" : "settingsPaneEntry")
        CATransaction.commit()
    }

    static func paneTransition(direction: CGFloat, exiting: Bool, from state: PaneState? = nil) -> CAAnimationGroup {
        let direction = direction >= 0 ? 1.0 : -1.0
        let start = state ?? (exiting ? .identity : PaneState(offsetX: 14 * direction, opacity: 0))
        let end = exiting ? PaneState(offsetX: -14 * direction, opacity: 0) : .identity
        let animation = CAAnimationGroup()
        animation.duration = paneSettlingDuration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        let offset = CASpringAnimation(perceptualDuration: paneDuration, bounce: 0)
        offset.keyPath = "transform.translation.x"
        offset.fromValue = start.offsetX
        offset.toValue = end.offsetX
        offset.duration = paneSettlingDuration
        let opacity = CASpringAnimation(perceptualDuration: paneDuration, bounce: 0)
        opacity.keyPath = "opacity"
        opacity.fromValue = start.opacity
        opacity.toValue = end.opacity
        opacity.duration = paneSettlingDuration
        animation.animations = [offset, opacity]
        animation.fillMode = .backwards
        return animation
    }
}

final class SettingsPaneViewportView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlBackgroundColor.setFill()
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
