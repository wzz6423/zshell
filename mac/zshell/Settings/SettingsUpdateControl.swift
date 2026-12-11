import AppKit
import QuartzCore

/// The update action and its cancel button share the outline while a check or download is active.
final class SettingsUpdateControl: NSView {
    private let actionButton: UpdateCaptionButton
    private let cancelButton: UpdateCaptionButton
    private let fill = CAGradientLayer()
    private let fillMask = CAShapeLayer()
    private let border = CAShapeLayer()
    private let light = CAGradientLayer()
    private let lightMask = CAShapeLayer()
    private let progressFill = CAGradientLayer()
    private let sweep = CAGradientLayer()
    private var activityBoundsSize = CGSize.zero

    private var isBusy = false
    private var showsCancel = false
    private var progressValue: Double?
    private var pendingWave = false
    private var pendingCompletionRipple = false
    private var morphsOutline = false
    private weak var waveViewport: NSView?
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
        light.opacity = 0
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
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var actionMenu: NSMenu? {
        get { actionButton.menu }
        set { actionButton.menu = newValue }
    }

    func present(
        title: String, subtitle: String?, symbol: String, progress: Double?, enabled: Bool,
        busy: Bool, cancellable: Bool, discoveryWave: Bool, completionRipple: Bool
    ) {
        let cancelChanged = showsCancel != cancellable
        let activityChanged = isBusy != busy
        let colorsChanged = actionButton.isEnabled != enabled || activityChanged
        if cancelChanged { morphsOutline = true }
        isBusy = busy
        showsCancel = cancellable
        progressValue = progress.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        if busy { pendingWave = false }

        if discoveryWave {
            pendingWave = true
            actionButton.transitionCaption()
            DispatchQueue.main.async { [weak self] in self?.playPendingWave() }
        }
        if completionRipple {
            pendingCompletionRipple = true
            actionButton.transitionCaption()
            DispatchQueue.main.async { [weak self] in self?.playPendingCompletionRipple() }
        }
        let captionWidthChanged = actionButton.configure(title: title, subtitle: subtitle, symbol: symbol)
        actionButton.isEnabled = enabled
        if cancelButton.isHidden == cancellable {
            cancelButton.isHidden = !cancellable
            if cancellable { cancelButton.revealCancel() }
        }
        let changesSize = cancelChanged || captionWidthChanged
        if changesSize { invalidateIntrinsicContentSize() }
        if colorsChanged { updateColors() }
        updateProgressFill()
        updateActivityAnimation()
        if changesSize { needsLayout = true }
    }

    func playPendingWave() {
        guard pendingWave, window?.isVisible == true, !bounds.isEmpty else { return }
        pendingWave = false
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        superview?.layoutSubtreeIfNeeded()

        let width = max(bounds.width * 0.67, 32)
        waveViewport?.removeFromSuperview()
        let viewport = UpdateWaveViewport(frame: bounds)
        waveViewport = viewport
        viewport.wantsLayer = true
        let blur = SettingsBlurView()
        blur.material = .popover
        blur.frame = CGRect(x: -width, y: 0, width: width, height: bounds.height)
        blur.maskImage = NSImage(size: blur.bounds.size, flipped: false) { rect in
            NSGradient(colors: [.clear, .black.withAlphaComponent(0.82), .clear])?.draw(in: rect, angle: 0)
            return true
        }
        let band = CAGradientLayer()
        band.frame = blur.bounds
        band.startPoint = CGPoint(x: 0, y: 0.63)
        band.endPoint = CGPoint(x: 1, y: 0.36)
        band.colors = [
            NSColor.clear.cgColor,
            NSColor(srgbRed: 0.05, green: 0.49, blue: 0.90, alpha: 0.50).cgColor,
            NSColor(srgbRed: 0.70, green: 0.86, blue: 1, alpha: 0.80).cgColor,
            NSColor(srgbRed: 0.17, green: 0.66, blue: 0.95, alpha: 0.52).cgColor,
            NSColor.clear.cgColor,
        ]
        band.locations = [0, 0.25, 0.51, 0.68, 1]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        addSubview(viewport)
        viewport.addSubview(blur)
        blur.layer?.addSublayer(band)
        let mask = CAShapeLayer()
        // The mask shares the animation's stationary capsule outline.
        mask.path = outline().cgPath
        viewport.layer?.mask = mask

        let sweep = CABasicAnimation(keyPath: "position.x")
        sweep.fromValue = -width / 2
        sweep.toValue = bounds.width + width / 2
        sweep.duration = 0.87
        sweep.timingFunction = CAMediaTimingFunction(controlPoints: 0.28, 0.0, 0.34, 1)
        blur.layer?.add(sweep, forKey: "update.transition.wave")
        CATransaction.commit()
        DispatchQueue.main.asyncAfter(deadline: .now() + sweep.duration + 0.05) { [weak viewport] in
            viewport?.removeFromSuperview()
        }
    }

    func playPendingCompletionRipple() {
        guard pendingCompletionRipple, window?.isVisible == true, !bounds.isEmpty else { return }
        pendingCompletionRipple = false
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        superview?.layoutSubtreeIfNeeded()
        guard let layer else { return }

        completionRings.forEach { $0.removeFromSuperlayer() }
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
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            rings.forEach { $0.removeFromSuperlayer() }
            if self?.completionRings.first === rings.first { self?.completionRings.removeAll() }
        }
    }

    override var intrinsicContentSize: NSSize {
        let height = 28.0
        let width = actionButton.requiredWidth + (showsCancel ? height : 0)
        return NSSize(width: width, height: height)
    }

    override func layout() {
        super.layout()
        let previousWidth = fill.frame.width
        let previousOutline = border.presentation()?.path ?? border.path
        let endWidth = showsCancel ? bounds.height : 0
        let rightToLeft = userInterfaceLayoutDirection == .rightToLeft
        actionButton.frame = NSRect(x: rightToLeft ? endWidth : 0, y: 0, width: max(0, bounds.width - endWidth), height: bounds.height)
        cancelButton.frame = NSRect(x: rightToLeft ? 0 : actionButton.frame.maxX, y: 0, width: endWidth, height: bounds.height)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let path = outline().cgPath
        fill.frame = bounds
        border.frame = bounds
        light.frame = bounds
        fillMask.path = path
        lightMask.path = path
        border.path = path
        if morphsOutline, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let previousOutline {
            var transform = CGAffineTransform(translationX: rightToLeft ? 0 : bounds.width - previousWidth, y: 0)
            let morph = CABasicAnimation(keyPath: "path")
            morph.fromValue = previousOutline.copy(using: &transform)
            morph.toValue = path
            morph.duration = 0.24
            morph.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            for shape in [fillMask, lightMask, border] { shape.add(morph, forKey: "update.shape") }
        }
        morphsOutline = false

        let glowWidth = max(bounds.height * 2, 58)
        if activityBoundsSize != bounds.size {
            sweep.removeAnimation(forKey: "update.activity")
            activityBoundsSize = bounds.size
        }
        sweep.frame = CGRect(x: -glowWidth, y: -bounds.height * 0.33, width: glowWidth, height: bounds.height * 1.66)
        light.opacity = isBusy ? 1 : 0
        updateProgressFill()
        updateActivityAnimation()
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            waveViewport?.removeFromSuperview()
            completionRings.forEach { $0.removeFromSuperlayer() }
            completionRings.removeAll()
        }
        updateActivityAnimation()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateActivityAnimation() {
        guard isBusy, progressValue == nil, window != nil, !isHiddenOrHasHiddenAncestor,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            !bounds.isEmpty, sweep.bounds.width > 0
        else {
            sweep.removeAnimation(forKey: "update.activity")
            return
        }
        guard sweep.animation(forKey: "update.activity") == nil else { return }
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = -sweep.bounds.width / 2
        animation.toValue = bounds.width + sweep.bounds.width / 2
        animation.duration = 1.28
        animation.repeatCount = .infinity
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        sweep.add(animation, forKey: "update.activity")
    }

    private func updateColors() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let accent = NSColor(srgbRed: 0.04, green: 0.42, blue: 0.89, alpha: 1)
        let blue = dark ? NSColor(srgbRed: 0.37, green: 0.70, blue: 1, alpha: 1) : accent
        let foreground = blue
        let enabled = actionButton.isEnabled || isBusy
        actionButton.caption.textColor = foreground.withAlphaComponent(enabled ? 1 : 0.48)
        actionButton.icon.contentTintColor = .white
        actionButton.icon.layer?.backgroundColor = accent.cgColor
        actionButton.icon.layer?.cornerRadius = 8
        cancelButton.icon.contentTintColor = dark ? .white : .black
        light.opacity = isBusy ? 1 : 0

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
    }

    private func updateProgressFill() {
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let actionWidth = max(0, bounds.width - (showsCancel ? bounds.height : 0))
        let width = actionWidth * CGFloat(progressValue ?? 0)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        progressFill.frame = CGRect(x: rtl ? bounds.width - width : 0, y: 0, width: width, height: bounds.height)
        progressFill.startPoint = CGPoint(x: rtl ? 1 : 0, y: 0.5)
        progressFill.endPoint = CGPoint(x: rtl ? 0 : 1, y: 0.5)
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

private final class UpdateWaveViewport: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class UpdateCaptionButton: NSButton {
    let icon = NSImageView()
    let caption = NSTextField(labelWithString: "")
    private let actionHandler: () -> Void
    private var symbolName = ""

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
        ceil(caption.cell?.cellSize.width ?? caption.intrinsicContentSize.width) + 42
    }

    func configure(title: String, subtitle: String?, symbol: String) -> Bool {
        let previousWidth = requiredWidth
        if self.title != title {
            self.title = title
            caption.stringValue = title
            setAccessibilityLabel(title)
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

    override func draw(_ dirtyRect: NSRect) {}
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill() }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    func revealCancel() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let reveal = CASpringAnimation(keyPath: "transform.scale")
        reveal.fromValue = 0.15
        reveal.toValue = 1
        reveal.stiffness = 260
        reveal.damping = 17
        reveal.duration = reveal.settlingDuration
        layer?.add(reveal, forKey: "update.cancel.reveal")
    }

    func transitionCaption() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        let transition = CATransition()
        transition.type = .fade
        transition.duration = 0.38
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        caption.wantsLayer = true
        caption.layer?.add(transition, forKey: "update.caption.transition")
        icon.wantsLayer = true
        icon.layer?.add(transition, forKey: "update.symbol.transition")
    }

    @objc private func invoke() { actionHandler() }
}

/// Full-width destinations use a trailing external-link glyph, independent of the update controls.
final class SettingsFeedbackLink: NSButton {
    private let destination: URL
    private let content: NSStackView

    init(title: String, symbol: String? = nil, brandIcon: String? = nil, url: URL) {
        destination = url
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setAccessibilityElement(false)
        let mark = Self.imageView(symbol: symbol, brandIcon: brandIcon, size: 13)
        let arrow = Self.imageView(symbol: "arrow.up.right", brandIcon: nil, size: 10)
        arrow.contentTintColor = .secondaryLabelColor
        content = NSStackView(views: [mark, label])
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        target = self
        action = #selector(openDestination)
        setAccessibilityRole(.link)
        setAccessibilityLabel(title)
        setAccessibilityURL(url)
        toolTip = url.absoluteString
        content.spacing = 9
        content.alignment = .centerY
        content.translatesAutoresizingMaskIntoConstraints = false
        arrow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        addSubview(arrow)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 34),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(lessThanOrEqualTo: arrow.leadingAnchor, constant: -8),
            content.centerYAnchor.constraint(equalTo: centerYAnchor),
            arrow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            arrow.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.12 : 0.055).setFill()
        path.fill()
        NSColor.separatorColor.withAlphaComponent(0.23).setStroke()
        path.lineWidth = 0.7
        path.stroke()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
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
