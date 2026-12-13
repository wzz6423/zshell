import AppKit
import Combine
import QuartzCore

/// The update action and its cancel button share the outline while a check or download is active.
final class SettingsUpdateControl: NSView {
    private static let stateTransitionDuration: TimeInterval = 0.28
    private let actionButton: UpdateCaptionButton
    private let cancelButton: UpdateCaptionButton
    private let fill = CAGradientLayer()
    private let fillMask = CAShapeLayer()
    private let border = CAShapeLayer()
    private let light = CAGradientLayer()
    private let lightMask = CAShapeLayer()
    private let progressFill = CAGradientLayer()
    private let sweep = CAGradientLayer()
    private let perimeter = CALayer()
    private let perimeterMask = CAShapeLayer()
    private let perimeterGradient = CAGradientLayer()
    private var activityBoundsSize = CGSize.zero
    private var windowVisibilityObservation: AnyCancellable?

    private var isBusy = false
    private var showsPersistentAura = false
    private var showsCancel = false
    private var progressValue: Double?
    private var pendingWave = false
    private var pendingCompletionRipple = false
    private var morphsOutline = false
    private var animatesProgressFill = false
    private var geometryTransitionStart: CFTimeInterval?
    private var cancelTransitionID = UUID()
    private var transitionID = UUID()
    private weak var discoveryBand: CAGradientLayer?
    private var completionRings: [CAShapeLayer] = []

    init(action: @escaping () -> Void, cancel: @escaping () -> Void) {
        actionButton = UpdateCaptionButton(action: action)
        cancelButton = UpdateCaptionButton(action: cancel)
        super.init(frame: .zero)

        wantsLayer = true
        clipsToBounds = false
        layer?.addSublayer(fill)
        layer?.addSublayer(border)
        fill.mask = fillMask
        light.mask = lightMask
        light.addSublayer(progressFill)
        light.addSublayer(sweep)
        perimeter.name = "update.perimeter"
        perimeter.mask = perimeterMask
        perimeter.addSublayer(perimeterGradient)
        light.addSublayer(perimeter)
        layer?.addSublayer(light)

        addSubview(actionButton)
        addSubview(cancelButton)
        cancelButton.isHidden = true
        cancelButton.title = String(localized: "Cancel")
        cancelButton.icon.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 12, weight: .bold))
        cancelButton.caption.isHidden = true
        cancelButton.setAccessibilityLabel(cancelButton.title)
        setContentHuggingPriority(.required, for: .horizontal)
        updateColors()
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshMotion),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var actionMenu: NSMenu? {
        get { actionButton.menu }
        set { actionButton.menu = newValue }
    }

    func present(
        title: String, subtitle: String?, symbol: String, progress: Double?, enabled: Bool,
        busy: Bool, cancellable: Bool, discoveryWave: Bool, completionRipple: Bool, persistentAura: Bool
    ) {
        let cancelChanged = showsCancel != cancellable
        let activityChanged = isBusy != busy
        let progressWasKnown = progressValue != nil
        let captionChanged = actionButton.title != title && (!progressWasKnown || progress == nil)
        let colorsChanged = actionButton.isEnabled != enabled || activityChanged
        if (cancelChanged || captionChanged), !bounds.isEmpty, window != nil {
            let start = CACurrentMediaTime()
            geometryTransitionStart = start
            if captionChanged { actionButton.transitionCaption(to: symbol, at: start) }
        }
        if cancelChanged { morphsOutline = true }
        isBusy = busy
        showsPersistentAura = persistentAura
        showsCancel = cancellable
        progressValue = progress.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        let shouldResetEffects = busy || cancelChanged || (actionButton.title != title && !completionRipple)
        if shouldResetEffects {
            stopDiscoveryWave()
            stopCompletionRipple()
            pendingWave = false
            pendingCompletionRipple = false
        }

        if discoveryWave {
            pendingWave = true
            DispatchQueue.main.async { [weak self] in self?.playPendingWave() }
        }
        if completionRipple {
            pendingCompletionRipple = true
            DispatchQueue.main.async { [weak self] in self?.playPendingCompletionRipple() }
        }
        let captionWidthChanged = actionButton.configure(title: title, subtitle: subtitle, symbol: symbol, progress: progressValue)
        actionButton.isEnabled = enabled
        if cancelChanged { updateCancelVisibility(cancellable) }
        let changesSize = cancelChanged || captionWidthChanged
        if changesSize {
            if captionWidthChanged, !captionChanged, !bounds.isEmpty, window != nil {
                geometryTransitionStart = CACurrentMediaTime()
            }
            invalidateIntrinsicContentSize()
            needsLayout = true
        }
        animatesProgressFill = progressValue != nil || progressWasKnown
        if progress != nil || progressWasKnown { needsLayout = true }
        if activityChanged { needsLayout = true }
        if colorsChanged { updateColors() }
        updateActivityAnimation()
        if shouldResetEffects { needsLayout = true }
    }

    func playPendingWave() {
        guard pendingWave, window?.isVisible == true, !bounds.isEmpty else { return }
        pendingWave = false
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        superview?.layoutSubtreeIfNeeded()

        stopDiscoveryWave()
        let height = bounds.height
        let width = max(bounds.width * 0.68, height * 1.4)
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let band = CAGradientLayer()
        discoveryBand = band
        band.frame = CGRect(x: -width, y: 0, width: width, height: height)
        band.startPoint = CGPoint(x: 0, y: 0.5)
        band.endPoint = CGPoint(x: 1, y: 0.5)
        band.colors = [
            NSColor.clear.cgColor,
            NSColor(srgbRed: 0.05, green: 0.49, blue: 0.90, alpha: 0.24).cgColor,
            NSColor(srgbRed: 0.17, green: 0.76, blue: 0.98, alpha: 0.46).cgColor,
            NSColor(srgbRed: 0.70, green: 0.90, blue: 1, alpha: 0.56).cgColor,
        ]
        band.locations = [0, 0.38, 0.58, 0.82]
        let crest = CGMutablePath()
        crest.move(to: .zero)
        crest.addLine(to: CGPoint(x: width * 0.62, y: 0))
        crest.addCurve(
            to: CGPoint(x: width * 0.84, y: height),
            control1: CGPoint(x: width * 0.40, y: height * 0.32),
            control2: CGPoint(x: width, y: height * 0.68))
        crest.addLine(to: CGPoint(x: 0, y: height))
        crest.closeSubpath()
        let waveMask = CAShapeLayer()
        waveMask.frame = band.bounds
        waveMask.path = crest
        band.mask = waveMask
        if rtl { band.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1)) }

        // The progress surface already tracks the changing outline and sits behind the live caption.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak band] in band?.removeFromSuperlayer() }
        light.addSublayer(band)
        band.add(sweepAnimation(width: width, duration: 0.96), forKey: "update.transition.wave")
        CATransaction.commit()
    }

    private func sweepAnimation(width: CGFloat, duration: CFTimeInterval) -> CABasicAnimation {
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let wave = CABasicAnimation(keyPath: "position.x")
        wave.fromValue = rtl ? bounds.width + width / 2 : -width / 2
        wave.toValue = rtl ? -width / 2 : bounds.width + width / 2
        wave.duration = duration
        wave.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        return wave
    }

    private func stopDiscoveryWave() {
        discoveryBand?.removeFromSuperlayer()
        discoveryBand = nil
    }

    func playPendingCompletionRipple() {
        guard pendingCompletionRipple, window?.isVisible == true, !bounds.isEmpty else { return }
        pendingCompletionRipple = false
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        superview?.layoutSubtreeIfNeeded()
        guard let layer else { return }

        stopCompletionRipple()
        let rings = [CAShapeLayer(), CAShapeLayer()]
        completionRings = rings
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (index, ring) in rings.enumerated() {
            ring.frame = bounds.insetBy(dx: -7, dy: -7)
            let start = ring.bounds.insetBy(dx: 7.6, dy: 7.6)
            let end = ring.bounds.insetBy(dx: 0.6, dy: 0.6)
            let startPath = CGPath(roundedRect: start, cornerWidth: start.height / 2, cornerHeight: start.height / 2, transform: nil)
            let endPath = CGPath(roundedRect: end, cornerWidth: end.height / 2, cornerHeight: end.height / 2, transform: nil)
            ring.path = endPath
            ring.fillColor = NSColor.clear.cgColor
            ring.strokeColor = NSColor.controlAccentColor.cgColor
            ring.lineWidth = 1.1
            ring.opacity = 0
            layer.addSublayer(ring)

            let expansion = CABasicAnimation(keyPath: "path")
            expansion.fromValue = startPath
            expansion.toValue = endPath
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.68
            fade.toValue = 0
            let animation = CAAnimationGroup()
            animation.animations = [expansion, fade]
            animation.duration = 0.56
            animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + Double(index) * 0.16
            animation.fillMode = .backwards
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(animation, forKey: "update.completion.ripple")
        }
        CATransaction.commit()
        let transitionID = self.transitionID
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self, self.transitionID == transitionID else { return }
            rings.forEach { $0.removeFromSuperlayer() }
            if self.completionRings.first === rings.first { self.completionRings.removeAll() }
        }
    }

    private func stopCompletionRipple() {
        transitionID = UUID()
        completionRings.forEach { $0.removeFromSuperlayer() }
        completionRings.removeAll()
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: actionButton.requiredWidth + (showsCancel ? 28 : 0), height: 28)
    }

    override func setFrameOrigin(_ newOrigin: NSPoint) {
        let start = layer?.presentation()?.frame ?? frame
        super.setFrameOrigin(newOrigin)
        animateFrameChange(on: self, from: start, to: frame)
    }

    override func setFrameSize(_ newSize: NSSize) {
        let start = layer?.presentation()?.frame ?? frame
        super.setFrameSize(newSize)
        animateFrameChange(on: self, from: start, to: frame)
    }

    override func layout() {
        super.layout()
        let surfaceSizeChanged = fill.frame.size != bounds.size
        let previousFillFrame = fill.presentation()?.frame ?? fill.frame
        let previousBorderFrame = border.presentation()?.frame ?? border.frame
        let previousLightFrame = light.presentation()?.frame ?? light.frame
        let previousOutline = border.presentation()?.path ?? border.path
        let endWidth = showsCancel ? bounds.height : 0
        let rightToLeft = userInterfaceLayoutDirection == .rightToLeft
        let actionWidth = max(0, bounds.width - endWidth)
        let actionFrame = NSRect(
            x: rightToLeft ? endWidth : 0,
            y: 0,
            width: actionWidth,
            height: bounds.height)
        let cancelFrame = NSRect(
            x: rightToLeft ? 0 : bounds.width - bounds.height,
            y: 0,
            width: bounds.height,
            height: bounds.height)
        let previousActionFrame = actionButton.layer?.presentation()?.frame ?? actionButton.frame
        let previousCancelFrame = cancelButton.layer?.presentation()?.frame ?? cancelButton.frame
        actionButton.frame = actionFrame
        cancelButton.frame = cancelFrame
        actionButton.layoutSubtreeIfNeeded()
        cancelButton.layoutSubtreeIfNeeded()

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = outline().cgPath
        fill.frame = bounds
        border.frame = bounds
        light.frame = bounds
        perimeter.frame = bounds
        perimeterMask.frame = bounds
        fillMask.path = path
        lightMask.path = path
        perimeterMask.path = path
        border.path = path
        let diameter = hypot(bounds.width, bounds.height)
        perimeterGradient.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        perimeterGradient.position = CGPoint(x: bounds.midX, y: bounds.midY)
        if (morphsOutline || surfaceSizeChanged),
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            let previousOutline, let geometryTransitionStart
        {
            let morph = CABasicAnimation(keyPath: "path")
            morph.fromValue = previousOutline
            morph.toValue = path
            let now = CACurrentMediaTime()
            morph.duration = max(0.001, Self.stateTransitionDuration - (now - geometryTransitionStart))
            morph.beginTime = border.convertTime(now, from: nil)
            morph.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            for shape in [fillMask, lightMask, perimeterMask, border] { shape.add(morph, forKey: "update.shape") }
        }
        morphsOutline = false
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            animateFrameChange(on: actionButton, from: previousActionFrame, to: actionFrame)
            animateFrameChange(on: cancelButton, from: previousCancelFrame, to: cancelFrame)
            animateLayerFrameChange(on: fill, from: previousFillFrame, to: bounds)
            animateLayerFrameChange(on: border, from: previousBorderFrame, to: bounds)
            animateLayerFrameChange(on: light, from: previousLightFrame, to: bounds)
        }

        let glowWidth = max(bounds.height * 2, 58)
        if activityBoundsSize != bounds.size {
            sweep.removeAnimation(forKey: "update.activity")
            activityBoundsSize = bounds.size
        }
        sweep.frame = CGRect(x: -glowWidth, y: -bounds.height * 0.33, width: glowWidth, height: bounds.height * 1.66)
        updateProgressFill(animated: animatesProgressFill)
        animatesProgressFill = false
        updateActivityAnimation()
        CATransaction.commit()
    }

    private func animateFrameChange(on view: NSView, from start: NSRect, to end: NSRect) {
        guard let layer = view.layer else { return }
        animateLayerFrameChange(on: layer, from: start, to: end)
    }

    private func animateLayerFrameChange(on layer: CALayer, from start: NSRect, to end: NSRect) {
        guard let geometryTransitionStart, CACurrentMediaTime() - geometryTransitionStart < Self.stateTransitionDuration,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            !start.isEmpty, !end.isEmpty, start != end
        else { return }
        let targetPosition = NSPoint(x: end.minX + end.width * layer.anchorPoint.x, y: end.minY + end.height * layer.anchorPoint.y)
        if let current = layer.animation(forKey: "update.state.geometry") as? CAAnimationGroup,
            let position = current.animations?.first as? CABasicAnimation,
            let size = current.animations?.last as? CABasicAnimation,
            (position.toValue as? NSValue)?.pointValue == targetPosition,
            (size.toValue as? NSValue)?.sizeValue == end.size
        {
            return
        }
        let position = CABasicAnimation(keyPath: "position")
        position.fromValue = NSValue(
            point: NSPoint(x: start.minX + start.width * layer.anchorPoint.x, y: start.minY + start.height * layer.anchorPoint.y))
        position.toValue = NSValue(point: targetPosition)
        let size = CABasicAnimation(keyPath: "bounds.size")
        size.fromValue = NSValue(size: start.size)
        size.toValue = NSValue(size: end.size)
        let animation = CAAnimationGroup()
        animation.animations = [position, size]
        let now = CACurrentMediaTime()
        animation.duration = Self.stateTransitionDuration - (now - geometryTransitionStart)
        animation.beginTime = layer.convertTime(now, from: nil)
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "update.state.geometry")
    }

    private func updateCancelVisibility(_ visible: Bool) {
        cancelButton.isEnabled = visible
        guard cancelButton.isHidden == visible || cancelButton.layer?.opacity != (visible ? 1 : 0) else { return }
        cancelTransitionID = UUID()
        let transitionID = cancelTransitionID
        guard window != nil, !bounds.isEmpty, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            let layer = cancelButton.layer
        else {
            cancelButton.isHidden = !visible
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            cancelButton.layer?.opacity = visible ? 1 : 0
            CATransaction.commit()
            return
        }
        let start = cancelButton.isHidden ? 0 : (layer.presentation()?.opacity ?? layer.opacity)
        cancelButton.isHidden = false
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = start
        animation.toValue = visible ? 1 : 0
        animation.duration = Self.stateTransitionDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.opacity = visible ? 1 : 0
        layer.add(animation, forKey: "update.state.opacity")
        CATransaction.commit()
        if !visible {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.stateTransitionDuration) { [weak self] in
                guard let self, self.cancelTransitionID == transitionID, !self.showsCancel else { return }
                self.cancelButton.isHidden = true
            }
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        windowVisibilityObservation = window?.publisher(for: \.isVisible).removeDuplicates()
            .sink { [weak self] _ in self?.updateActivityAnimation() }
        if window == nil {
            stopDiscoveryWave()
            stopCompletionRipple()
        }
        updateActivityAnimation()
        needsLayout = true
    }

    override func viewDidHide() {
        super.viewDidHide()
        updateActivityAnimation()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        updateActivityAnimation()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    @objc private func refreshMotion() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            stopDiscoveryWave()
            stopCompletionRipple()
        }
        updateActivityAnimation()
    }

    private func updateActivityAnimation() {
        let visible = window?.isVisible == true && !isHiddenOrHasHiddenAncestor && !bounds.isEmpty
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        perimeter.isHidden = !showsPersistentAura
        perimeter.opacity = 0.85
        if showsPersistentAura, visible, !reduceMotion {
            if perimeterGradient.animation(forKey: "update.perimeter.rotation") == nil {
                let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
                rotation.fromValue = 0
                rotation.toValue = (userInterfaceLayoutDirection == .rightToLeft ? -1 : 1) * Double.pi * 2
                rotation.duration = 4.8
                rotation.repeatCount = .infinity
                rotation.timingFunction = CAMediaTimingFunction(name: .linear)
                perimeterGradient.add(rotation, forKey: "update.perimeter.rotation")
            }
            if perimeter.animation(forKey: "update.perimeter.breathe") == nil {
                let breathe = CABasicAnimation(keyPath: "opacity")
                breathe.fromValue = 0.70
                breathe.toValue = 0.94
                breathe.duration = 1.65
                breathe.autoreverses = true
                breathe.repeatCount = .infinity
                breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                perimeter.add(breathe, forKey: "update.perimeter.breathe")
            }
        } else {
            perimeterGradient.removeAnimation(forKey: "update.perimeter.rotation")
            perimeter.removeAnimation(forKey: "update.perimeter.breathe")
        }
        guard isBusy, progressValue == nil, visible, !reduceMotion, sweep.bounds.width > 0
        else {
            sweep.removeAnimation(forKey: "update.activity")
            return
        }
        guard sweep.animation(forKey: "update.activity") == nil else { return }
        // A short check can finish before a full sweep. Start with the leading edge in view.
        let animation = sweepAnimation(width: sweep.bounds.width, duration: 1.12)
        animation.timeOffset = 0.28
        animation.repeatCount = .infinity
        sweep.add(animation, forKey: "update.activity")
    }

    private func updateColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let accent = NSColor(srgbRed: 0.04, green: 0.42, blue: 0.89, alpha: 1)
        let blue = dark ? NSColor(srgbRed: 0.37, green: 0.70, blue: 1, alpha: 1) : accent
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let inactive = !actionButton.isEnabled && !isBusy
        actionButton.caption.textColor = inactive ? .disabledControlTextColor : blue
        actionButton.icon.contentTintColor = .white
        actionButton.icon.layer?.backgroundColor = (inactive ? NSColor.disabledControlTextColor : accent).cgColor
        actionButton.icon.layer?.cornerRadius = 8
        cancelButton.icon.contentTintColor = dark ? .white : .black
        let top = NSColor(white: dark ? 0.22 : 1, alpha: 1)
        let lower = NSColor(white: dark ? 0.14 : 0.96, alpha: 1)
        fill.colors = [lower.cgColor, top.cgColor, lower.cgColor]
        fill.locations = [0, 0.77, 1]
        border.fillColor = NSColor.clear.cgColor
        border.lineWidth = 0.65
        border.strokeColor = (dark ? NSColor.white.withAlphaComponent(0.16) : NSColor.black.withAlphaComponent(0.13)).cgColor

        progressFill.startPoint = CGPoint(x: 0, y: 0.5)
        progressFill.endPoint = CGPoint(x: 1, y: 0.5)
        progressFill.colors = [
            NSColor.cyan.withAlphaComponent(dark ? 0.42 : 0.48).cgColor,
            NSColor.systemBlue.withAlphaComponent(dark ? 0.25 : 0.20).cgColor,
            NSColor.clear.cgColor,
        ]
        progressFill.locations = [0, 0.68, 1]

        sweep.type = .axial
        sweep.startPoint = CGPoint(x: 0, y: 0.5)
        sweep.endPoint = CGPoint(x: 1, y: 0.5)
        sweep.colors = [
            NSColor.clear.cgColor,
            NSColor(srgbRed: 0.10, green: 0.64, blue: 1, alpha: 0.48).cgColor,
            NSColor(srgbRed: 0.70, green: 0.88, blue: 1, alpha: 0.92).cgColor,
            NSColor(srgbRed: 0.10, green: 0.64, blue: 1, alpha: 0.48).cgColor,
            NSColor.clear.cgColor,
        ]
        sweep.locations = [0, 0.28, 0.50, 0.72, 1]

        perimeterGradient.type = .conic
        perimeterGradient.startPoint = CGPoint(x: 0.5, y: 0.5)
        perimeterGradient.endPoint = CGPoint(x: 0.5, y: 0)
        perimeterGradient.colors = [
            NSColor.cyan.withAlphaComponent(dark ? 0.85 : 0.72).cgColor,
            NSColor.systemBlue.withAlphaComponent(dark ? 0.42 : 0.34).cgColor,
            NSColor.white.withAlphaComponent(dark ? 0.68 : 0.82).cgColor,
            NSColor.cyan.withAlphaComponent(dark ? 0.78 : 0.64).cgColor,
            NSColor.systemBlue.withAlphaComponent(dark ? 0.36 : 0.28).cgColor,
            NSColor.cyan.withAlphaComponent(dark ? 0.85 : 0.72).cgColor,
        ]
        perimeterGradient.locations = [0, 0.24, 0.46, 0.62, 0.82, 1]
        perimeterMask.fillColor = NSColor.clear.cgColor
        perimeterMask.strokeColor = NSColor.white.cgColor
        perimeterMask.lineWidth = 1.8
        perimeterMask.shadowColor = NSColor.white.cgColor
        perimeterMask.shadowOpacity = dark ? 0.78 : 0.62
        perimeterMask.shadowRadius = 3.2
        perimeterMask.shadowOffset = .zero
        CATransaction.commit()
    }

    private func updateProgressFill(animated: Bool = false) {
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let actionWidth = max(0, bounds.width - (showsCancel ? bounds.height : 0))
        let width = actionWidth * CGFloat(progressValue ?? 0)
        let start = progressFill.presentation()?.frame ?? progressFill.frame
        let originX = rtl ? bounds.width - width : 0
        let frame = CGRect(x: originX, y: 0, width: width, height: bounds.height)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressFill.frame = frame
        progressFill.startPoint = CGPoint(x: rtl ? 1 : 0, y: 0.5)
        progressFill.endPoint = CGPoint(x: rtl ? 0 : 1, y: 0.5)
        if animated, !start.isEmpty, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let position = CABasicAnimation(keyPath: "position")
            position.fromValue = NSValue(point: NSPoint(x: start.midX, y: start.midY))
            position.toValue = NSValue(point: NSPoint(x: frame.midX, y: frame.midY))
            let size = CABasicAnimation(keyPath: "bounds.size")
            size.fromValue = NSValue(size: start.size)
            size.toValue = NSValue(size: frame.size)
            let animation = CAAnimationGroup()
            animation.animations = [position, size]
            animation.duration = Self.stateTransitionDuration
            animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            progressFill.add(animation, forKey: "update.progress.fill")
        }
        CATransaction.commit()
    }

    private func outline() -> NSBezierPath {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = rect.height / 2
        guard rect.width > rect.height * 2 else {
            return NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        }
        let neck = showsCancel ? rect.maxX - bounds.height : rect.maxX - radius
        let neckWidth = showsCancel ? radius : 0
        let lower = rect.minY
        let upper = rect.maxY
        let middle = rect.midY
        let path = NSBezierPath()
        path.move(to: CGPoint(x: rect.minX + radius, y: upper))
        path.line(to: CGPoint(x: neck - neckWidth, y: upper))
        path.curve(
            to: CGPoint(x: neck, y: upper - neckWidth * 0.36),
            controlPoint1: CGPoint(x: neck - neckWidth * 0.39, y: upper),
            controlPoint2: CGPoint(x: neck - neckWidth * 0.27, y: upper - neckWidth * 0.36))
        path.curve(
            to: CGPoint(x: rect.maxX - radius, y: upper),
            controlPoint1: CGPoint(x: neck + neckWidth * 0.22, y: upper - neckWidth * 0.36),
            controlPoint2: CGPoint(x: rect.maxX - radius - neckWidth * 0.62, y: upper))
        path.appendArc(
            withCenter: CGPoint(x: rect.maxX - radius, y: middle), radius: radius,
            startAngle: 90, endAngle: -90, clockwise: true)
        path.curve(
            to: CGPoint(x: neck, y: lower + neckWidth * 0.36),
            controlPoint1: CGPoint(x: rect.maxX - radius - neckWidth * 0.62, y: lower),
            controlPoint2: CGPoint(x: neck + neckWidth * 0.22, y: lower + neckWidth * 0.36))
        path.curve(
            to: CGPoint(x: neck - neckWidth, y: lower),
            controlPoint1: CGPoint(x: neck - neckWidth * 0.27, y: lower + neckWidth * 0.36),
            controlPoint2: CGPoint(x: neck - neckWidth * 0.39, y: lower))
        path.line(to: CGPoint(x: rect.minX + radius, y: lower))
        path.appendArc(
            withCenter: CGPoint(x: rect.minX + radius, y: middle), radius: radius,
            startAngle: -90, endAngle: 90, clockwise: true)
        path.close()
        if userInterfaceLayoutDirection == .rightToLeft {
            path.transform(using: AffineTransform(m11: -1, m12: 0, m21: 0, m22: 1, tX: bounds.width, tY: 0))
        }
        return path
    }
}

private final class UpdateCaptionButton: SettingsHoverButton {
    let icon = NSImageView()
    let caption = NSTextField(labelWithString: "")
    private let actionHandler: () -> Void
    private var symbolName = ""
    private var percentagePadding: CGFloat = 0

    init(action: @escaping () -> Void) {
        actionHandler = action
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        target = self
        self.action = #selector(invoke)
        setAccessibilityRole(.button)
        caption.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        caption.lineBreakMode = .byTruncatingTail
        caption.maximumNumberOfLines = 1
        caption.setAccessibilityElement(false)
        icon.setAccessibilityElement(false)
        icon.imageScaling = .scaleNone
        icon.wantsLayer = true
        addSubview(icon)
        addSubview(caption)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var requiredWidth: CGFloat {
        ceil(caption.cell?.cellSize.width ?? caption.intrinsicContentSize.width) + percentagePadding + 42
    }

    func configure(title: String, subtitle: String?, symbol: String, progress: Double?) -> Bool {
        let previousWidth = requiredWidth
        if self.title != title {
            self.title = title
            caption.stringValue = title
            setAccessibilityLabel(title)
        }
        if progress != nil {
            let digits = title.unicodeScalars.filter { CharacterSet.decimalDigits.contains($0) }.count
            let digitWidth = ("0" as NSString).size(withAttributes: [.font: caption.font!]).width
            percentagePadding = CGFloat(max(0, 3 - digits)) * digitWidth
        } else {
            percentagePadding = 0
        }
        if accessibilityHelp() != subtitle {
            setAccessibilityHelp(subtitle)
            toolTip = subtitle
        }
        if symbolName != symbol {
            symbolName = symbol
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .bold))
        }
        let widthChanged = previousWidth != requiredWidth
        if widthChanged { needsLayout = true }
        return widthChanged
    }

    override func layout() {
        super.layout()
        let centered = caption.isHidden
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let symbolSize = centered ? 11.0 : 16.0
        let symbolX = centered ? (bounds.width - symbolSize) / 2 : (rtl ? bounds.width - 10 - symbolSize : 10)
        icon.frame = NSRect(x: symbolX, y: (bounds.height - symbolSize) / 2, width: symbolSize, height: symbolSize)
        let textSize = caption.cell?.cellSize ?? caption.intrinsicContentSize
        let labelWidth = min(ceil(textSize.width), max(0, bounds.width - 42))
        let labelX = rtl ? icon.frame.minX - 6 - labelWidth : icon.frame.maxX + 6
        caption.frame = NSRect(x: labelX, y: (bounds.height - textSize.height) / 2, width: labelWidth, height: textSize.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isEnabled, isHovered || isHighlighted else { return }
        NSColor.controlAccentColor.withAlphaComponent(isHighlighted ? 0.15 : 0.07).setFill()
        drawFocusRingMask()
    }

    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill() }

    func transitionCaption(to symbol: String, at start: CFTimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        // Crossfading snapshots would overlap different titles while the capsule resizes.
        caption.wantsLayer = true
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        fade.duration = 0.18
        fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
        fade.beginTime = caption.layer?.convertTime(start, from: nil) ?? start
        caption.layer?.add(fade, forKey: "update.caption.transition")

        guard symbolName != symbol else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = 0.28
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        transition.beginTime = icon.layer?.convertTime(start, from: nil) ?? start
        icon.layer?.add(transition, forKey: "update.symbol.transition")
    }

    @objc private func invoke() {
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer = icon.layer {
            let press = CAKeyframeAnimation(keyPath: "transform.scale")
            press.values = [1, 0.78, 1.10, 1]
            press.duration = 0.32
            press.calculationMode = .cubic
            layer.add(press, forKey: "update.symbol.press")
        }
        actionHandler()
    }
}

/// Full-width destinations use a trailing external-link glyph, independent of the update controls.
final class SettingsFeedbackLink: SettingsHoverButton {
    private let destination: URL
    private let content: NSStackView
    private let arrow: NSImageView
    private let glassBackground: SettingsGlassBackground?
    private let isCompact: Bool

    init(title: String, symbol: String? = nil, brandIcon: String? = nil, url: URL, compact: Bool = false) {
        destination = url
        isCompact = compact
        if #available(macOS 26, *) {
            glassBackground = SettingsGlassBackground(cornerRadius: compact ? 14 : 8)
        } else {
            glassBackground = nil
        }
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(compact ? .required : .defaultLow, for: .horizontal)
        label.setAccessibilityElement(false)
        var contentViews: [NSView] = []
        if let brandIcon {
            contentViews.append(Self.imageView(symbol: nil, brandIcon: brandIcon, size: 13))
        }
        if let symbol {
            let mark = Self.imageView(symbol: symbol, brandIcon: nil, size: 13)
            if symbol == "star.fill" { mark.contentTintColor = .systemOrange }
            contentViews.append(mark)
        }
        contentViews.append(label)
        arrow = Self.imageView(symbol: "arrow.up.right", brandIcon: nil, size: 10)
        arrow.contentTintColor = .secondaryLabelColor
        content = NSStackView(views: contentViews)
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        target = self
        action = #selector(openDestination)
        setAccessibilityRole(.link)
        setAccessibilityLabel(title)
        setAccessibilityURL(url)
        toolTip = url.absoluteString
        content.spacing = 7
        content.alignment = .centerY
        content.translatesAutoresizingMaskIntoConstraints = false
        arrow.translatesAutoresizingMaskIntoConstraints = false
        if let glassBackground { addSubview(glassBackground) }
        addSubview(content)
        addSubview(arrow)
        let trailingGap =
            compact
            ? content.trailingAnchor.constraint(equalTo: arrow.leadingAnchor, constant: -8)
            : content.trailingAnchor.constraint(lessThanOrEqualTo: arrow.leadingAnchor, constant: -8)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: compact ? 28 : 34),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            trailingGap,
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            arrow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            arrow.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        if !compact {
            setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        guard isCompact else { return NSSize(width: NSView.noIntrinsicMetric, height: 34) }
        return NSSize(width: ceil(content.fittingSize.width + arrow.fittingSize.width) + 32, height: 28)
    }

    override func layout() {
        super.layout()
        glassBackground?.frame = bounds
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius: CGFloat = isCompact ? rect.height / 2 : 8
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let active = isEnabled && (isHovered || isHighlighted)
        if glassBackground != nil, !active { return }
        let tint = active ? NSColor.controlAccentColor : NSColor.labelColor
        tint.withAlphaComponent(isHighlighted ? 0.14 : active ? 0.08 : 0.04).setFill()
        path.fill()
        tint.withAlphaComponent(active ? 0.26 : 0.10).setStroke()
        path.lineWidth = 0.5
        path.stroke()
    }

    private static func imageView(symbol: String?, brandIcon: String?, size: CGFloat) -> NSImageView {
        let view = NSImageView()
        if let brandIcon,
            let url = Bundle.main.url(forResource: brandIcon, withExtension: "svg"),
            let image = NSImage(contentsOf: url)
        {
            image.size = NSSize(width: size, height: size)
            image.isTemplate = brandIcon == "github-mark"
            view.image = image
            view.contentTintColor = .labelColor
        } else if let symbol {
            view.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: size, weight: .semibold))
        }
        view.setAccessibilityElement(false)
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    @objc private func openDestination() { NSWorkspace.shared.open(destination) }
}
