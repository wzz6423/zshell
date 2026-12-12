//
//  SelectionMotion.swift
//  zshell
//

import AppKit
import QuartzCore

enum SelectionMotion {
    static let key = "selection.frame"
    static let fadeDuration: TimeInterval = 0.18
    private static let selectionDuration: TimeInterval = 0.26
    private static let selectionBounce: CGFloat = 0.15 + 0.08

    static func crossfade(_ layer: CALayer) {
        let fade = CATransition()
        fade.type = .fade
        fade.duration = fadeDuration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(fade, forKey: kCATransition)
    }

    @MainActor
    static func positionGroupRow(_ view: NSView, at frame: NSRect) {
        view.wantsLayer = true
        if view.frame.isEmpty { view.frame = frame.offsetBy(dx: 0, dy: -10) }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.20
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            view.animator().frame = frame
            view.animator().alphaValue = 1
        }
    }

    static func move(_ layer: CALayer, from current: NSRect, to frame: NSRect) {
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
        layer.add(animation, forKey: key)
    }
}
