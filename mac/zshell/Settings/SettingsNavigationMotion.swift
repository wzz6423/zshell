//
//  SettingsNavigationMotion.swift
//  zshell
//

import AppKit
import QuartzCore

enum SettingsNavigationMotion {
    static let selectionDuration: TimeInterval = 0.42
    static let paneDuration: TimeInterval = 0.38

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
    private weak var selectionBlur: SettingsBlurView?
    private var selectionViewport = NSRect.zero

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

    func emphasize(_ row: NSView) {
        endEmphasis()
        let visible = contentView.frame
        guard !visible.isEmpty, !row.visibleRect.isEmpty else { return }

        let blur = SettingsBlurView()
        blur.frame = visible
        addSubview(blur, positioned: .above, relativeTo: contentView)
        let sharp = row.convert(row.bounds, to: blur).insetBy(dx: -6, dy: -4).intersection(blur.bounds)
        guard !sharp.isEmpty else {
            blur.removeFromSuperview()
            return
        }
        let size = blur.bounds.size
        blur.maskImage = NSImage(size: size, flipped: false) { bounds in
            let mask = NSBezierPath(rect: bounds)
            mask.appendRoundedRect(sharp, xRadius: 10, yRadius: 10)
            mask.windingRule = .evenOdd
            NSColor.black.setFill()
            mask.fill()
            return true
        }
        selectionBlur = blur
        selectionViewport = contentView.bounds

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak blur] in blur?.removeFromSuperview() }
        blur.layer?.opacity = 0
        blur.layer?.add(
            SettingsNavigationMotion.keyframes(
                "opacity", values: [0, 0.92, 0.82, 0], times: [0, 0.24, 0.54, 1],
                duration: SettingsNavigationMotion.selectionDuration
            ),
            forKey: "selectionDefocus"
        )
        CATransaction.commit()
    }

    func endEmphasis() {
        selectionBlur?.removeFromSuperview()
        selectionBlur = nil
    }

    private func updateEffects() {
        let clip = contentView.bounds
        if let selectionBlur, clip != selectionViewport || contentView.frame != selectionBlur.frame {
            endEmphasis()
        }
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
