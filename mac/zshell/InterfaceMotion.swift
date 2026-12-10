import AppKit
import QuartzCore

@MainActor enum InterfaceMotion {
    static let pageDuration: TimeInterval = 0.28
    static let selectionDuration: TimeInterval = 0.26
    static let symbolDuration: TimeInterval = 0.36
    static let fadeKey = "zshell.interface.fade"
    static let selectionKey = "zshell.interface.selection"
    static let symbolKey = "zshell.interface.symbol"

    static var isEnabled: Bool {
        AppSettings.shared.interfaceAnimations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    static func stop(in view: NSView) {
        if let layer = view.layer {
            stop(in: layer)
        } else {
            for subview in view.subviews { stop(in: subview) }
        }
    }

    private static func stop(in layer: CALayer) {
        for key in [fadeKey, selectionKey, symbolKey] { layer.removeAnimation(forKey: key) }
        for sublayer in layer.sublayers ?? [] { stop(in: sublayer) }
    }

    static func fade(_ view: NSView) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        layer.removeAnimation(forKey: fadeKey)
        guard isEnabled else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = pageDuration
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(transition, forKey: fadeKey)
    }

    static func move(_ view: NSView, to frame: NSRect, animated: Bool) {
        view.wantsLayer = true
        let position = view.layer?.presentation()?.position ?? view.layer?.position
        let bounds = view.layer?.presentation()?.bounds ?? view.layer?.bounds
        view.layer?.removeAnimation(forKey: selectionKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.frame = frame
        CATransaction.commit()
        guard animated, isEnabled, let layer = view.layer, let position, let bounds else { return }
        let translation = CABasicAnimation(keyPath: "position")
        translation.fromValue = NSValue(point: position)
        translation.toValue = NSValue(point: layer.position)
        let resize = CABasicAnimation(keyPath: "bounds")
        resize.fromValue = NSValue(rect: bounds)
        resize.toValue = NSValue(rect: layer.bounds)
        let animation = CAAnimationGroup()
        animation.animations = [translation, resize]
        animation.duration = selectionDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: selectionKey)
    }
}
