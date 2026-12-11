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
    private let sweep = CAGradientLayer()
    private var activityBoundsSize = CGSize.zero

    private var isBusy = false
    private var showsStatus = false
    private var showsCancel = false
    private var pendingWave = false
    private var morphsOutline = false

    init(action: @escaping () -> Void, cancel: @escaping () -> Void) {
        actionButton = UpdateCaptionButton(action: action)
        cancelButton = UpdateCaptionButton(action: cancel)
        super.init(frame: .zero)

        wantsLayer = true
        layer?.addSublayer(fill)
        layer?.addSublayer(border)
        fill.mask = fillMask
        light.mask = lightMask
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
        busy: Bool, cancellable: Bool, wave: Bool
    ) {
        let statusChanged = showsStatus != (subtitle != nil)
        let cancelChanged = showsCancel != cancellable
        let activityChanged = isBusy != busy
        let colorsChanged = statusChanged || actionButton.isEnabled != enabled || activityChanged
        if cancelChanged { morphsOutline = true }
        isBusy = busy
        showsStatus = subtitle != nil
        showsCancel = cancellable

        if wave {
            pendingWave = true
            actionButton.transitionCaption()
            DispatchQueue.main.async { [weak self] in self?.playPendingWave() }
        }
        let captionWidthChanged = actionButton.configure(title: title, subtitle: subtitle, symbol: symbol, progress: progress)
        actionButton.isEnabled = enabled
        if cancelButton.isHidden == cancellable {
            cancelButton.isHidden = !cancellable
            if cancellable { cancelButton.revealCancel() }
        }
        let changesSize = statusChanged || cancelChanged || captionWidthChanged
        if changesSize { invalidateIntrinsicContentSize() }
        if colorsChanged { updateColors() }
        updateActivityAnimation()
        if changesSize { needsLayout = true }
    }

    func playPendingWave() {
        guard pendingWave, window?.isVisible == true, !bounds.isEmpty else { return }
        pendingWave = false
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        superview?.layoutSubtreeIfNeeded()

        let width = max(bounds.width * 0.67, 32)
        let viewport = UpdateWaveViewport(frame: bounds)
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
        CATransaction.setCompletionBlock {
            Task { @MainActor in viewport.removeFromSuperview() }
        }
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
        let pop = CASpringAnimation(keyPath: "transform.scale")
        pop.fromValue = 0.91
        pop.toValue = 1
        pop.stiffness = 290
        pop.damping = 19
        pop.duration = pop.settlingDuration
        layer?.add(pop, forKey: "update.transition.scale")
        CATransaction.commit()
    }

    override var intrinsicContentSize: NSSize {
        let height = showsStatus ? 36.0 : 32.0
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
        updateActivityAnimation()
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateActivityAnimation()
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func updateActivityAnimation() {
        guard isBusy, window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            !bounds.isEmpty, sweep.bounds.width > 0
        else {
            sweep.removeAnimation(forKey: "update.activity")
            return
        }
        guard sweep.animation(forKey: "update.activity") == nil else { return }
        let animation = CABasicAnimation(keyPath: "position.x")
        animation.fromValue = -sweep.bounds.width * 0.12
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
        let foreground = showsStatus ? NSColor.white : blue
        let enabled = actionButton.isEnabled || isBusy
        actionButton.caption.textColor = foreground.withAlphaComponent(enabled ? 1 : 0.48)
        actionButton.subtitle.textColor = NSColor.white.withAlphaComponent(0.65)
        actionButton.icon.contentTintColor = foreground.withAlphaComponent(enabled ? 1 : 0.48)
        actionButton.setProgressColor(NSColor.controlAccentColor)
        cancelButton.icon.contentTintColor = showsStatus || dark ? .white : .black
        light.opacity = isBusy ? 1 : 0

        let darkSurface = showsStatus || dark
        let top = NSColor(white: darkSurface ? 0.18 : 1, alpha: 1)
        let lower = NSColor(white: darkSurface ? 0.112 : 0.958, alpha: 1)
        fill.colors = [lower.cgColor, top.cgColor, lower.cgColor]
        fill.locations = [0, 0.77, 1]
        border.fillColor = NSColor.clear.cgColor
        border.lineWidth = 0.8
        border.strokeColor = (darkSurface ? NSColor.white.withAlphaComponent(0.19) : NSColor.black.withAlphaComponent(0.15)).cgColor

        sweep.type = .radial
        sweep.startPoint = CGPoint(x: 0.42, y: 0.50)
        sweep.endPoint = CGPoint(x: 1, y: 1)
        sweep.colors = [
            NSColor(srgbRed: 0.10, green: 0.64, blue: 1, alpha: 0.72).cgColor,
            NSColor(srgbRed: 0.27, green: 0.76, blue: 1, alpha: 0.36).cgColor,
            NSColor.clear.cgColor,
        ]
        sweep.locations = [0, 0.56, 1]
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
    private static let statusSymbolSize: CGFloat = 20

    let icon = NSImageView()
    let caption = NSTextField(labelWithString: "")
    let subtitle = NSTextField(labelWithString: "")
    private let progressTrack = CAShapeLayer()
    private let progressRing = CAShapeLayer()
    private let actionHandler: () -> Void
    private var symbolName = ""
    private var showsSubtitle = false
    private var progressValue: Double?

    private lazy var labels: NSStackView = {
        let stack = NSStackView(views: [caption, subtitle])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 1
        return stack
    }()

    init(action: @escaping () -> Void) {
        actionHandler = action
        super.init(frame: .zero)
        isBordered = false
        wantsLayer = true
        target = self
        self.action = #selector(invoke)
        setAccessibilityRole(.button)
        caption.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        subtitle.font = .systemFont(ofSize: 10, weight: .medium)
        for label in [caption, subtitle] {
            label.lineBreakMode = .byTruncatingTail
            label.setAccessibilityElement(false)
        }
        icon.setAccessibilityElement(false)
        icon.imageScaling = .scaleNone
        icon.wantsLayer = true
        progressTrack.fillColor = NSColor.clear.cgColor
        progressTrack.lineWidth = 1.25
        progressTrack.isHidden = true
        progressRing.fillColor = NSColor.clear.cgColor
        progressRing.strokeEnd = 0
        progressRing.lineWidth = 1.25
        progressRing.lineCap = .round
        progressRing.isHidden = true
        progressRing.setAffineTransform(CGAffineTransform(rotationAngle: -.pi / 2))
        addSubview(icon)
        addSubview(labels)
        layer?.addSublayer(progressTrack)
        layer?.addSublayer(progressRing)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var requiredWidth: CGFloat {
        let textWidth = max(caption.intrinsicContentSize.width, subtitle.isHidden ? 0 : subtitle.intrinsicContentSize.width)
        return ceil(textWidth) + (subtitle.isHidden ? 48 : 55)
    }

    func configure(title: String, subtitle: String?, symbol: String, progress: Double?) -> Bool {
        let previousWidth = requiredWidth
        if self.title != title {
            self.title = title
            caption.stringValue = title
            setAccessibilityLabel(title)
        }
        if self.subtitle.stringValue != (subtitle ?? "") {
            self.subtitle.stringValue = subtitle ?? ""
            setAccessibilityHelp(subtitle)
        }
        let hasSubtitle = subtitle != nil
        if showsSubtitle != hasSubtitle || symbolName != symbol {
            showsSubtitle = hasSubtitle
            symbolName = symbol
            self.subtitle.isHidden = !showsSubtitle
            icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: showsSubtitle ? 11 : 17, weight: .semibold))
            icon.layer?.backgroundColor = NSColor.white.withAlphaComponent(showsSubtitle ? 0.14 : 0).cgColor
            icon.layer?.cornerRadius = showsSubtitle ? Self.statusSymbolSize / 2 : 0
        }
        let clampedProgress = progress.flatMap { $0.isFinite ? min(max($0, 0), 1) : nil }
        if progressValue != clampedProgress {
            let previousProgress = progressRing.presentation()?.strokeEnd ?? progressRing.strokeEnd
            let hadProgress = progressValue != nil
            progressValue = clampedProgress
            progressTrack.isHidden = clampedProgress == nil
            progressRing.isHidden = clampedProgress == nil
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            progressRing.strokeEnd = CGFloat(clampedProgress ?? 0)
            CATransaction.commit()
            if let clampedProgress, hadProgress, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let animation = CABasicAnimation(keyPath: "strokeEnd")
                animation.fromValue = previousProgress
                animation.toValue = clampedProgress
                animation.duration = 0.16
                animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
                progressRing.add(animation, forKey: "update.progress")
            } else {
                progressRing.removeAnimation(forKey: "update.progress")
            }
        }
        let widthChanged = previousWidth != requiredWidth
        if widthChanged { needsLayout = true }
        return widthChanged
    }

    func setProgressColor(_ color: NSColor) {
        progressRing.strokeColor = color.cgColor
        progressTrack.strokeColor = color.withAlphaComponent(0.26).cgColor
    }

    override func layout() {
        super.layout()
        let centered = caption.isHidden
        let rtl = userInterfaceLayoutDirection == .rightToLeft
        let symbolSize = centered ? 14.0 : (subtitle.isHidden ? 17.0 : Self.statusSymbolSize)
        let symbolX = centered ? (bounds.width - symbolSize) / 2 : (rtl ? bounds.width - 12 - symbolSize : 12)
        icon.frame = NSRect(x: symbolX, y: (bounds.height - symbolSize) / 2, width: symbolSize, height: symbolSize)
        updateProgressRingPath()
        let fitting = labels.fittingSize
        let labelWidth = min(fitting.width, max(0, bounds.width - symbolSize - 33))
        let labelX = rtl ? icon.frame.minX - 7 - labelWidth : icon.frame.maxX + 7
        labels.frame = NSRect(x: labelX, y: (bounds.height - fitting.height) / 2, width: labelWidth, height: fitting.height)
    }

    private func updateProgressRingPath() {
        let frame = icon.frame.insetBy(dx: -3, dy: -3)
        guard progressRing.frame != frame else { return }
        progressTrack.frame = frame
        progressRing.frame = frame
        let bounds = progressRing.bounds.insetBy(dx: progressRing.lineWidth / 2, dy: progressRing.lineWidth / 2)
        let path = CGPath(ellipseIn: bounds, transform: nil)
        progressTrack.path = path
        progressRing.path = path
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
        labels.wantsLayer = true
        labels.layer?.add(transition, forKey: "update.caption.transition")
        icon.wantsLayer = true
        icon.layer?.add(transition, forKey: "update.symbol.transition")
    }

    @objc private func invoke() { actionHandler() }
}

/// Full-width destinations use a trailing external-link glyph, independent of the update controls.
final class SettingsFeedbackLink: NSButton {
    private let destination: URL
    private let content: NSStackView

    init(title: String, symbol: String, url: URL) {
        destination = url
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setAccessibilityElement(false)
        let mark = Self.imageView(symbol, size: 13)
        let arrow = Self.imageView("arrow.up.right", size: 10)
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

    private static func imageView(_ name: String, size: CGFloat) -> NSImageView {
        let view = NSImageView()
        view.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: size, weight: .semibold))
        view.setAccessibilityElement(false)
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    @objc private func openDestination() { NSWorkspace.shared.open(destination) }
}
