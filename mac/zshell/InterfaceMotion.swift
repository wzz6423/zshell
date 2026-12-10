import AppKit
import QuartzCore

@MainActor enum InterfaceMotion {
    static let pageDuration: TimeInterval = 0.28
    static let selectionDuration: TimeInterval = 0.26
    static let symbolDuration: TimeInterval = 0.54
    static let fadeKey = "zshell.interface.fade"
    static let selectionKey = "zshell.interface.selection"
    static let symbolKey = "zshell.interface.symbol"

    static var isEnabled: Bool {
        AppSettings.shared.interfaceAnimations && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    static func stop(in view: NSView) {
        for key in [fadeKey, selectionKey, symbolKey] { view.layer?.removeAnimation(forKey: key) }
        for subview in view.subviews { stop(in: subview) }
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

    static func animateSymbol(_ layer: CALayer, named name: String) {
        layer.removeAnimation(forKey: symbolKey)
        guard isEnabled else { return }
        let animation = CAKeyframeAnimation(keyPath: "transform")
        let transforms: [CATransform3D]
        switch name {
        case "gearshape", "gearshape.fill", "arrow.clockwise", "arrow.triangle.2.circlepath":
            transforms = [0, .pi / 6, .pi / 3, .pi / 2].map { CATransform3DMakeRotation($0, 0, 0, 1) }
        case "globe", "network", "cpu", "heart", "heart.fill", "waveform", "sparkles":
            transforms = [1, 1.16, 1, 1.10, 1].map { CATransform3DMakeScale($0, $0, 1) }
        case "slider.horizontal.3", "switch.2", "arrow.triangle.branch", "chevron.left", "chevron.right":
            transforms = [0, 2.2, -2.2, 0].map { CATransform3DMakeTranslation($0, 0, 0) }
        case "terminal", "terminal.fill", "keyboard", "curlybraces", "doc.text", "square.and.pencil":
            transforms = [
                CATransform3DIdentity,
                CATransform3DTranslate(CATransform3DMakeRotation(-.pi / 20, 0, 0, 1), 1.4, 0.9, 0),
                CATransform3DTranslate(CATransform3DMakeRotation(-.pi / 30, 0, 0, 1), -1.4, 0, 0),
                CATransform3DIdentity,
            ]
        default:
            transforms = [
                CATransform3DIdentity,
                CATransform3DScale(CATransform3DMakeRotation(.pi / 24, 0, 0, 1), 1.12, 1.12, 1),
                CATransform3DMakeRotation(-.pi / 36, 0, 0, 1),
                CATransform3DIdentity,
            ]
        }
        animation.values = transforms.map { NSValue(caTransform3D: $0) }
        animation.duration = symbolDuration
        animation.calculationMode = .cubic
        layer.add(animation, forKey: symbolKey)
    }
}
