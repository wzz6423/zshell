//
//  SettingsNavigationMotion.swift
//  zshell
//

import AppKit
import QuartzCore

enum SettingsNavigationMotion {
    static let selectionDuration: TimeInterval = 0.26
    static let selectionLensDuration: TimeInterval = 0.42
    static let paneDuration: TimeInterval = 0.28
    static let sidebarFocusDuration: TimeInterval = 0.64
    static let maximumFocusDistance = 4

    static func focusDepth(distance: Int) -> CGFloat {
        min(1, CGFloat(max(0, distance)) / CGFloat(maximumFocusDistance))
    }

    static func paneTransition(direction: CGFloat, exiting: Bool) -> CAAnimationGroup {
        let direction = direction >= 0 ? 1.0 : -1.0
        let animation = CAAnimationGroup()
        animation.duration = paneDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        let offset = CABasicAnimation(keyPath: "transform.translation.x")
        offset.fromValue = exiting ? 0 : 26 * direction
        offset.toValue = exiting ? -10 * direction : 0
        let opacity = CABasicAnimation(keyPath: "opacity")
        opacity.fromValue = exiting ? 1 : 0
        opacity.toValue = exiting ? 0 : 1
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = exiting ? 1 : 0.99
        scale.toValue = 1
        animation.animations = [offset, opacity, scale]
        animation.fillMode = .both
        return animation
    }

    static func keyframes(
        _ keyPath: String,
        values: [Any],
        times: [NSNumber],
        duration: TimeInterval
    ) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: keyPath)
        animation.values = values
        animation.keyTimes = times
        animation.duration = duration
        animation.timingFunctions = Array(
            repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: times.count - 1
        )
        return animation
    }
}

/// Samples the content behind an effect without taking focus or pointer events.
final class SettingsBlurView: NSVisualEffectView {
    init() {
        super.init(frame: .zero)
        material = .titlebar
        blendingMode = .withinWindow
        state = .active
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// The two masks stay in the viewport as the document passes beneath them.
final class SettingsScrollView: NSScrollView {
    private static let edgeDepth: CGFloat = 42
    private let topBlur = SettingsBlurView()
    private let bottomBlur = SettingsBlurView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        for (blur, top) in [(topBlur, true), (bottomBlur, false)] {
            blur.maskImage = NSImage(size: NSSize(width: 1, height: Self.edgeDepth), flipped: false) { rect in
                NSGradient(starting: .clear, ending: .black)?.draw(in: rect, angle: top ? 90 : -90)
                return true
            }
            blur.isHidden = true
            addSubview(blur, positioned: .above, relativeTo: contentView)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func tile() {
        super.tile()
        let viewport = contentView.frame
        let depth = min(Self.edgeDepth, viewport.height / 2)
        let topDepth = min(Self.edgeDepth + contentInsets.top, viewport.height / 2)
        let topY = isFlipped ? viewport.minY : viewport.maxY - topDepth
        let bottomY = isFlipped ? viewport.maxY - depth : viewport.minY
        topBlur.frame = NSRect(x: viewport.minX, y: topY, width: viewport.width, height: topDepth)
        bottomBlur.frame = NSRect(x: viewport.minX, y: bottomY, width: viewport.width, height: depth)
        updateEffects()
    }

    override func reflectScrolledClipView(_ clipView: NSClipView) {
        super.reflectScrolledClipView(clipView)
        if clipView === contentView { updateEffects() }
    }

    private func updateEffects() {
        let clip = contentView.bounds
        guard let documentView, !clip.isEmpty else {
            topBlur.isHidden = true
            bottomBlur.isHidden = true
            return
        }
        let topDistance = clip.minY - documentView.frame.minY + contentInsets.top
        let bottomDistance = documentView.frame.maxY - clip.maxY + contentInsets.bottom
        for (blur, distance) in [(topBlur, topDistance), (bottomBlur, bottomDistance)] {
            blur.isHidden = distance <= 0
            if distance > 0 { blur.alphaValue = min(1, distance / 20) }
        }
    }
}
