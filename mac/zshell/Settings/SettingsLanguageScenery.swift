import AppKit
import QuartzCore

final class SettingsLanguageScenery: NSView {
    private final class DisplayLinkProxy: NSObject {
        private weak var owner: SettingsLanguageScenery?

        init(owner: SettingsLanguageScenery) {
            self.owner = owner
        }

        @objc func redraw(_ link: CADisplayLink) {
            guard let owner else {
                link.invalidate()
                return
            }
            owner.redraw()
        }
    }

    private static let duration = 3.2
    private static var lastArtwork: [AppLanguage: URL] = [:]
    private let language: AppLanguage
    private let image: NSImage
    private let started = CACurrentMediaTime()
    private var link: CADisplayLink?

    static func nextArtwork(for language: AppLanguage) -> URL? {
        let directory = "SettingsArtwork/LanguageLandmarks/\(language.rawValue)"
        let images = Bundle.main.urls(forResourcesWithExtension: "webp", subdirectory: directory) ?? []
        let next = images.filter { $0 != lastArtwork[language] }.randomElement() ?? images.first
        lastArtwork[language] = next
        return next
    }

    static func play(language: AppLanguage, in group: NSView, viewport: NSView) {
        group.subviews.compactMap { $0 as? SettingsLanguageScenery }.forEach { $0.removeFromSuperview() }
        guard let url = nextArtwork(for: language), let image = NSImage(contentsOf: url), image.isValid else { return }
        let scenery = SettingsLanguageScenery(frame: group.bounds, language: language, image: image)
        group.addSubview(scenery, positioned: .below, relativeTo: nil)
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduced {
            morph(viewport)
            let proxy = DisplayLinkProxy(owner: scenery)
            let link = scenery.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.redraw(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            scenery.link = link
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + (reduced ? 1.4 : duration)) { [weak scenery] in
            scenery?.removeFromSuperview()
        }
    }

    private static func morph(_ view: NSView) {
        guard let blur = CIFilter(name: "CIGaussianBlur"), let layer = view.layer else { return }
        view.layerUsesCoreImageFilters = true
        blur.name = "languageBlur"
        blur.setValue(0, forKey: kCIInputRadiusKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.filters = [blur]
        let group = CAAnimationGroup()
        group.duration = 0.37
        group.animations = [("filters.languageBlur.inputRadius", 0.0, 2.6), ("opacity", 1.0, 0.72), ("transform.scale", 1.0, 0.994)].map {
            path, rest, peak in
            let animation = CAKeyframeAnimation(keyPath: path)
            animation.values = [rest, peak, rest]
            animation.keyTimes = [0, 0.35, 1]
            animation.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeOut), count: 2)
            animation.duration = group.duration
            return animation
        }
        CATransaction.setCompletionBlock { [weak view] in
            view?.layer?.filters = nil
            view?.layerUsesCoreImageFilters = false
        }
        layer.add(group, forKey: "settings.language.morph")
        CATransaction.commit()
    }

    private init(frame: NSRect, language: AppLanguage, image: NSImage) {
        self.language = language
        self.image = image
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
        wantsLayer = true
        layer?.cornerRadius = SettingsMetrics.groupCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        let mask = CAGradientLayer()
        mask.frame = bounds
        mask.startPoint = CGPoint(x: language == .arabic ? 1 : 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1 - mask.startPoint.x, y: 0.5)
        mask.locations = [0.14, 0.34, 0.56, 0.90, 1]
        mask.colors = [0, 0.45, 1, 1, 0.94].map { NSColor.white.withAlphaComponent($0).cgColor }
        layer?.mask = mask
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        stop()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer?.mask?.frame = bounds
        CATransaction.commit()
    }

    override func removeFromSuperview() {
        stop()
        super.removeFromSuperview()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            stop()
        }
    }

    private func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func redraw() {
        guard window?.isVisible == true, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            stop()
            removeFromSuperview()
            return
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, !bounds.isEmpty else { return }
        let reduced = link == nil
        let elapsed = reduced ? Self.duration / 2 : CACurrentMediaTime() - started
        let phase = min(elapsed / Self.duration, 1)
        let fade = min(1, max(0, min(elapsed / 0.26, (Self.duration - elapsed) / 0.72)))
        let remaining = pow(1 - min(1, max(0, (elapsed - 0.10) / 0.48)), 3)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let (sky, accent) = palette(dark: dark)
        let width = bounds.width
        let height = bounds.height
        if language == .arabic {
            context.translateBy(x: width, y: 0)
            context.scaleBy(x: -1, y: 1)
        }
        context.setAlpha(fade * fade * (3 - 2 * fade))
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        let center = CGPoint(x: width * 0.72, y: height * 0.55)
        NSGradient(colors: [sky.withAlphaComponent(dark ? 0.16 : 0.24), sky.withAlphaComponent(0.05), .clear])?
            .draw(fromCenter: center, radius: 0, toCenter: center, radius: max(width * 0.45, height * 1.1), options: [])
        let horizon: NSColor = dark ? .white : .black
        NSGradient(colors: [.clear, horizon.withAlphaComponent(dark ? 0.35 : 0.25), horizon.withAlphaComponent(0.08)])?
            .draw(in: NSRect(x: width * 0.22, y: 0, width: width * 0.78, height: 0.8), angle: 0)
        let aspect = image.size.width / image.size.height
        let imageWidth = min(width * 0.72, height * 0.96 * aspect) * (1 - remaining * 0.035)
        let rect = NSRect(
            x: width - imageWidth + (phase - 0.5) * 6, y: -remaining * min(height * 0.28, 28),
            width: imageWidth, height: imageWidth / aspect)
        image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: dark ? 0.90 : 0.96)
        drawAccents(phase: phase, color: accent)
        context.endTransparencyLayer()
    }

    private func drawAccents(phase: CGFloat, color: NSColor) {
        let base = bounds.width * 0.62
        let height = min(bounds.height * 0.8, 96)
        let horizon = bounds.height * 0.08
        func dot(_ centerX: CGFloat, _ centerY: CGFloat, _ radius: CGFloat, _ alpha: CGFloat, stretch: CGFloat = 0) {
            color.withAlphaComponent(alpha).setFill()
            NSBezierPath(
                ovalIn: NSRect(
                    x: centerX - radius, y: centerY - radius - stretch,
                    width: radius * 2, height: (radius + stretch) * 2)
            ).fill()
        }
        switch language {
        case .simplifiedChinese, .traditionalChinese, .thai, .vietnamese:
            for index in 0 ..< 4 {
                let seed = CGFloat(index)
                let centerX = base + height * (seed * 0.4 - 0.35) + sin(phase * .pi * 2 + seed) * 6
                let centerY = horizon + height * (0.24 + fmod(phase * 0.65 + seed * 0.27, 0.72))
                dot(centerX, centerY, 3, 0.84, stretch: 1)
                dot(centerX, centerY, 7, 0.18, stretch: 1)
            }
        case .japanese, .korean, .russian:
            let snow = language == .russian
            for index in 0 ..< (snow ? 8 : 6) {
                let seed = CGFloat(index)
                let centerX = base + height * (1.9 * fmod(seed * 0.23 + phase * 0.32, 1) - (snow ? 0.5 : 0.45))
                let centerY = horizon + height * (0.18 + fmod(0.9 - phase * 0.45 + seed * 0.19, 0.78))
                dot(centerX, centerY, snow ? 1.9 : 2.1, snow ? 0.85 : 0.82)
            }
        case .english, .spanish:
            let birds = NSBezierPath()
            for index in 0 ..< 3 {
                let left = base + height * (phase - 0.5) * 0.9 + CGFloat(index) * 14
                let bottom = horizon + height * 0.8 - CGFloat(index % 2) * 5
                birds.move(to: NSPoint(x: left - 4, y: bottom))
                birds.curve(
                    to: NSPoint(x: left + 4, y: bottom), controlPoint1: NSPoint(x: left - 2, y: bottom + 4),
                    controlPoint2: NSPoint(x: left + 2, y: bottom + 4))
            }
            color.withAlphaComponent(0.58).setStroke()
            birds.lineWidth = 1.2
            birds.stroke()
        default:
            let center = bounds.width * ([AppLanguage.french, .arabic, .indonesian].contains(language) ? 0.82 : 0.78)
            for index in 0 ..< 5 {
                let seed = CGFloat(index)
                let pulse = 0.35 + 0.65 * abs(sin(phase * .pi * 3 + seed * 1.2))
                dot(
                    center + sin(seed * 1.8) * height * 0.55, horizon + height * (0.35 + CGFloat(index % 3) * 0.22),
                    2 + pulse * 1.5, 0.75 * pulse)
            }
        }
    }

    private func palette(dark: Bool) -> (NSColor, NSColor) {
        func rgb(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
            NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
        }
        func both(_ color: NSColor) -> (NSColor, NSColor) { (color, color) }
        switch language {
        case .simplifiedChinese: return (rgb(0.96, 0.74, 0.52), rgb(0.90, 0.34, 0.24))
        case .traditionalChinese: return (rgb(0.96, 0.80, 0.58), rgb(0.95, 0.68, 0.24))
        case .thai: return (rgb(0.98, 0.84, 0.56), rgb(0.96, 0.72, 0.24))
        case .vietnamese: return (rgb(0.78, 0.92, 0.88), rgb(0.88, 0.46, 0.28))
        case .japanese: return both(rgb(0.96, 0.72, 0.76))
        case .korean: return both(rgb(0.94, 0.78, 0.82))
        case .russian: return (rgb(0.82, 0.88, 0.98), dark ? NSColor(white: 0.92, alpha: 1) : .white)
        case .english, .system: return (rgb(0.72, 0.82, 0.96), dark ? rgb(0.52, 0.56, 0.64) : rgb(0.34, 0.38, 0.45))
        case .spanish: return (rgb(0.98, 0.80, 0.62), dark ? rgb(0.72, 0.54, 0.40) : rgb(0.58, 0.40, 0.28))
        case .french: return (rgb(0.88, 0.74, 0.84), rgb(0.94, 0.78, 0.42))
        case .arabic: return (rgb(0.96, 0.82, 0.58), rgb(0.96, 0.82, 0.44))
        case .indonesian: return (rgb(0.90, 0.84, 0.68), rgb(0.88, 0.62, 0.30))
        case .turkish: return both(rgb(0.95, 0.76, 0.56))
        case .german: return both(rgb(0.92, 0.82, 0.64))
        case .brazilianPortuguese: return both(rgb(0.72, 0.90, 0.86))
        case .italian: return both(rgb(0.96, 0.84, 0.66))
        case .dutch: return both(rgb(0.78, 0.88, 0.96))
        }
    }
}
