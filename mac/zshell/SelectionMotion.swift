//
//  SelectionMotion.swift
//  zshell
//

import AppKit
import QuartzCore

enum SelectionMotion {
    static let key = "selection.frame"
    private static let selectionDuration: TimeInterval = 0.26
    private static let selectionBounce: CGFloat = 0.15 + 0.08

    // Fading the incoming layer keeps the active pane as the sole input target.
    static func reveal(_ layer: CALayer) {
        let key = "workspace.content.reveal"
        let fade = CABasicAnimation(keyPath: "opacity")
        let current = layer.animation(forKey: key) == nil ? nil : layer.presentation()?.opacity
        fade.fromValue = current ?? layer.opacity * 0.55
        fade.toValue = layer.opacity
        fade.duration = 0.18
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer.add(fade, forKey: key)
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
