//
//  SettingsNavigationMotion.swift
//  zshell
//

import AppKit
import CoreImage
import QuartzCore

enum SettingsNavigationMotion {
    static let selectionDuration: TimeInterval = 0.26
    static let selectionBounce: CGFloat = 0.15 + 0.08
    static let paneDuration: TimeInterval = 0.28
    static let paneSettlingDuration = CASpringAnimation(perceptualDuration: paneDuration, bounce: 0).settlingDuration
    private static let blurKeyPath = "filters.CIGaussianBlur.inputRadius"

    struct PaneState {
        let offsetX: CGFloat
        let scale: CGFloat
        let opacity: Float
        let blurRadius: CGFloat

        static let identity = PaneState(offsetX: 0, scale: 1, opacity: 1, blurRadius: 0)

        func transform(in layer: CALayer) -> CATransform3D {
            var transform = CATransform3DMakeScale(scale, scale, 1)
            transform.m41 = offsetX + (1 - scale) * layer.bounds.width * (0.5 - layer.anchorPoint.x)
            transform.m42 = (1 - scale) * layer.bounds.height * (0.5 - layer.anchorPoint.y)
            return transform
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
        let scale = CGFloat(visible.transform.m11)
        return PaneState(
            offsetX: CGFloat(visible.transform.m41) - (1 - scale) * layer.bounds.width * (0.5 - layer.anchorPoint.x),
            scale: scale,
            opacity: visible.opacity,
            blurRadius: (visible.value(forKeyPath: blurKeyPath) as? NSNumber)?.doubleValue ?? 0
        )
    }

    @discardableResult
    static func interruptPaneTransition(_ layer: CALayer) -> PaneState {
        let state = paneState(of: layer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.removeAnimation(forKey: "settingsPaneEntry")
        layer.removeAnimation(forKey: "settingsPaneExit")
        layer.transform = state.transform(in: layer)
        layer.opacity = state.opacity
        setBlur(state.blurRadius, on: layer)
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
        _ layer: CALayer, direction: CGFloat, exiting: Bool, beginTime: CFTimeInterval, from state: PaneState? = nil
    ) {
        let start = state ?? (exiting ? interruptPaneTransition(layer) : nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let end = exiting ? PaneState(offsetX: direction >= 0 ? -10 : 10, scale: 1, opacity: 0, blurRadius: 2) : .identity
        layer.transform = end.transform(in: layer)
        layer.opacity = exiting ? 0 : 1
        setBlur(end.blurRadius, on: layer)
        let animation = paneTransition(direction: direction, exiting: exiting, in: layer, from: start)
        animation.beginTime = layer.convertTime(beginTime, from: nil)
        layer.add(animation, forKey: exiting ? "settingsPaneExit" : "settingsPaneEntry")
        CATransaction.commit()
    }

    static func paneTransition(
        direction: CGFloat, exiting: Bool, in layer: CALayer, from state: PaneState? = nil
    ) -> CAAnimationGroup {
        let direction = direction >= 0 ? 1.0 : -1.0
        let start = state ?? (exiting ? .identity : PaneState(offsetX: 26 * direction, scale: 0.99, opacity: 0, blurRadius: 3.5))
        let end = exiting ? PaneState(offsetX: -10 * direction, scale: 1, opacity: 0, blurRadius: 2) : .identity
        let animation = CAAnimationGroup()
        animation.duration = paneSettlingDuration
        animation.timingFunction = CAMediaTimingFunction(name: .linear)
        let transform = CASpringAnimation(perceptualDuration: paneDuration, bounce: 0)
        transform.keyPath = "transform"
        transform.fromValue = NSValue(caTransform3D: start.transform(in: layer))
        transform.toValue = NSValue(caTransform3D: end.transform(in: layer))
        transform.duration = paneSettlingDuration
        let opacity = CASpringAnimation(perceptualDuration: paneDuration, bounce: 0)
        opacity.keyPath = "opacity"
        opacity.fromValue = start.opacity
        opacity.toValue = end.opacity
        opacity.duration = paneSettlingDuration
        let blur = CASpringAnimation(perceptualDuration: paneDuration, bounce: 0)
        blur.keyPath = blurKeyPath
        blur.fromValue = start.blurRadius
        blur.toValue = end.blurRadius
        blur.duration = paneSettlingDuration
        animation.animations = [transform, opacity, blur]
        animation.fillMode = .backwards
        return animation
    }

    private static func setBlur(_ radius: CGFloat, on layer: CALayer) {
        let blur =
            (layer.filters as? [CIFilter])?.first { $0.name == "CIGaussianBlur" }
            ?? CIFilter(name: "CIGaussianBlur")!
        blur.name = "CIGaussianBlur"
        blur.setValue(radius, forKey: kCIInputRadiusKey)
        layer.filters = [blur]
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
