import AppKit
import QuartzCore

final class SettingsLanguageScenery: NSView {
    struct Timeline {
        static let totalDuration: TimeInterval = 3.2
        static let reducedMotionDuration: TimeInterval = 1.4
        static let heroElapsed: TimeInterval = 1.45

        struct Frame: Equatable {
            let backdropProgress: Double
            let landmarkProgress: Double
            let motionPhase: Double
            let opacity: Double
        }

        static func frame(at elapsed: TimeInterval, reduceMotion: Bool = false) -> Frame {
            if reduceMotion {
                return Frame(backdropProgress: 1, landmarkProgress: 1, motionPhase: 0.5, opacity: 1)
            }
            guard elapsed.isFinite, elapsed >= 0, elapsed < totalDuration else {
                return Frame(backdropProgress: 0, landmarkProgress: 0, motionPhase: 0, opacity: 0)
            }
            let backdrop = easeOutCubic(elapsed / 0.45)
            let landmark = easeOutCubic((elapsed - 0.10) / 0.48)
            let motion = min(max(elapsed / totalDuration, 0), 1)
            let fadeIn = smoothstep(elapsed / 0.26)
            let fadeOut = smoothstep((totalDuration - elapsed) / 0.72)
            return Frame(
                backdropProgress: backdrop,
                landmarkProgress: landmark,
                motionPhase: motion,
                opacity: min(fadeIn, fadeOut)
            )
        }

        private static func easeOutCubic(_ raw: Double) -> Double {
            let t = min(max(raw, 0), 1)
            let inverse = 1 - t
            return 1 - inverse * inverse * inverse
        }

        fileprivate static func smoothstep(_ raw: Double) -> Double {
            let t = min(max(raw, 0), 1)
            return t * t * (3 - 2 * t)
        }
    }

    struct GravityFocus: Equatable {
        let blurRadius: CGFloat
        let opacity: Double
        let offsetX: CGFloat
        let offsetY: CGFloat
        let scale: CGFloat

        static let identity = GravityFocus(
            blurRadius: 0,
            opacity: 1,
            offsetX: 0,
            offsetY: 0,
            scale: 1
        )

        static func state(
            intensity rawIntensity: CGFloat,
            isRightToLeft: Bool = false,
            reduceMotion: Bool = false
        ) -> GravityFocus {
            guard !reduceMotion, rawIntensity.isFinite else { return .identity }
            let t = min(max(rawIntensity, 0), 1)
            guard t > 0 else { return .identity }
            let directionSign: CGFloat = isRightToLeft ? -1 : 1
            return GravityFocus(
                blurRadius: 1.1 * t,
                opacity: 1 - Double(t) * 0.24,
                offsetX: directionSign * 4.5 * t,
                offsetY: 3.0 * t,
                scale: 1 - t * 0.005
            )
        }
    }

    enum StampGeometry {
        static let restingTiltRadians: Double = -0.024
        static let entryTiltRadians: Double = -0.075

        /// Even-odd perforated postage-stamp outline with circular notches carved along all four edges.
        static func perforatedStampPath(
            in rect: CGRect,
            holeRadius: CGFloat = 2.6,
            pitch: CGFloat = 9.5
        ) -> CGPath {
            let path = CGMutablePath()
            let box = rect.standardized
            guard box.origin.x.isFinite, box.origin.y.isFinite,
                box.width.isFinite, box.height.isFinite,
                holeRadius.isFinite, pitch.isFinite,
                box.width >= 24, box.height >= 24,
                holeRadius > 0, pitch > holeRadius * 2
            else {
                return path
            }

            path.addRect(box)
            let outwardOffset = holeRadius * 0.25
            let horizontalCount = max(2, Int((box.width / pitch).rounded(.down)))
            let verticalCount = max(2, Int((box.height / pitch).rounded(.down)))
            let xStep = (box.width - holeRadius * 2) / CGFloat(horizontalCount)
            let yStep = (box.height - holeRadius * 2) / CGFloat(verticalCount)

            func addNotch(cx: CGFloat, cy: CGFloat) {
                path.addEllipse(
                    in: CGRect(
                        x: cx - holeRadius,
                        y: cy - holeRadius,
                        width: holeRadius * 2,
                        height: holeRadius * 2
                    ))
            }

            for index in 0 ... horizontalCount {
                let cx = box.minX + holeRadius + CGFloat(index) * xStep
                addNotch(cx: cx, cy: box.minY - outwardOffset)
                addNotch(cx: cx, cy: box.maxY + outwardOffset)
            }
            for index in 1 ..< verticalCount {
                let cy = box.minY + holeRadius + CGFloat(index) * yStep
                addNotch(cx: box.minX - outwardOffset, cy: cy)
                addNotch(cx: box.maxX + outwardOffset, cy: cy)
            }
            return path
        }

        static func stampTiltRadians(at elapsed: TimeInterval, reduceMotion: Bool = false) -> Double {
            if reduceMotion { return restingTiltRadians }
            guard elapsed.isFinite else { return restingTiltRadians }
            let t = min(max(elapsed / 0.72, 0), 1)
            let decay = exp(-5.0 * t) * cos(6.2 * t)
            return restingTiltRadians + (entryTiltRadians - restingTiltRadians) * decay
        }

        static func sheenProgress(at elapsed: TimeInterval, reduceMotion: Bool = false) -> Double {
            if reduceMotion { return 0.5 }
            guard elapsed.isFinite else { return 0 }
            return Timeline.smoothstep((elapsed - 0.30) / 2.20)
        }
    }

    enum TransitKind: Equatable {
        case airplane
        case balloon
        case rail
        case road
        case sea
    }

    struct TransitArtwork {
        let id: String
        let url: URL
        let image: NSImage
        let cgImage: CGImage?
        let kind: TransitKind
    }

    enum TransitMotion {
        struct Sample: Equatable {
            let center: CGPoint
            let rotationRadians: Double
            let opacity: Double
        }

        static func fittedSize(
            imageSize: CGSize,
            in containerSize: CGSize,
            kind: TransitKind
        ) -> CGSize {
            guard imageSize.width.isFinite, imageSize.height.isFinite,
                containerSize.width.isFinite, containerSize.height.isFinite,
                imageSize.width > 0, imageSize.height > 0,
                containerSize.width > 0, containerSize.height > 0
            else {
                return .zero
            }
            let aspect = imageSize.width / imageSize.height
            let (maxWidth, maxHeight): (CGFloat, CGFloat) =
                switch kind {
                case .airplane:
                    (min(containerSize.width * 0.30, 136), min(containerSize.height * 0.34, 42))
                case .balloon:
                    (min(containerSize.width * 0.16, 52), min(containerSize.height * 0.54, 62))
                case .rail:
                    (min(containerSize.width * 0.34, 168), min(containerSize.height * 0.36, 44))
                case .road:
                    (min(containerSize.width * 0.24, 96), min(containerSize.height * 0.38, 44))
                case .sea:
                    (min(containerSize.width * 0.30, 136), min(containerSize.height * 0.40, 46))
                }
            let drawWidth = min(maxWidth, maxHeight * aspect)
            let drawHeight = drawWidth / aspect
            return CGSize(width: drawWidth, height: drawHeight)
        }

        static func sample(
            in size: CGSize,
            elapsed: TimeInterval,
            duration: TimeInterval = Timeline.totalDuration,
            kind: TransitKind,
            drawSize: CGSize = .zero,
            reduceMotion: Bool = false
        ) -> Sample {
            guard size.width.isFinite, size.height.isFinite,
                size.width > 12, size.height > 12,
                duration.isFinite, duration > 0
            else {
                return Sample(center: .zero, rotationRadians: 0, opacity: 0)
            }
            let groundY: CGFloat =
                (drawSize.height.isFinite && drawSize.height > 0)
                ? (size.height - drawSize.height / 2)
                : (size.height * 0.80)
            if reduceMotion {
                let y: CGFloat =
                    switch kind {
                    case .airplane: size.height * 0.28
                    case .balloon: size.height * 0.36
                    case .rail, .road, .sea: groundY
                    }
                return Sample(
                    center: CGPoint(x: size.width * 0.44, y: y),
                    rotationRadians: 0,
                    opacity: 0.92
                )
            }
            guard elapsed.isFinite, elapsed >= 0, elapsed < duration else {
                return Sample(center: .zero, rotationRadians: 0, opacity: 0)
            }
            let raw = min(max(elapsed / duration, 0), 1)
            let eased = raw * raw * (3 - 2 * raw)
            let (x, baseY, offsetY, tilt): (CGFloat, CGFloat, CGFloat, Double) =
                switch kind {
                case .airplane:
                    (
                        size.width * CGFloat(0.08 + eased * 0.84),
                        size.height * 0.30,
                        -CGFloat(sin(raw * .pi)) * min(size.height * 0.16, 22),
                        -cos(raw * .pi) * 0.10
                    )
                case .balloon:
                    (
                        size.width * CGFloat(0.22 + eased * 0.58),
                        size.height * 0.36,
                        -CGFloat(sin(raw * .pi * 2.0)) * min(size.height * 0.08, 9),
                        sin(raw * .pi * 2.0) * 0.045
                    )
                case .rail:
                    (
                        size.width * CGFloat(0.08 + eased * 0.84),
                        groundY,
                        0,
                        0
                    )
                case .road:
                    (
                        size.width * CGFloat(0.08 + eased * 0.84),
                        groundY,
                        -abs(CGFloat(sin(raw * .pi * 6.0))) * 0.8,
                        sin(raw * .pi * 6.0) * 0.012
                    )
                case .sea:
                    (
                        size.width * CGFloat(0.08 + eased * 0.84),
                        groundY + (drawSize.height > 0 ? 1.0 : 0),
                        CGFloat(sin(raw * .pi * 3.0)) * 1.4,
                        cos(raw * .pi * 3.0) * 0.032
                    )
                }
            let fadeIn = Timeline.smoothstep(raw / 0.14)
            let fadeOut = Timeline.smoothstep((1.0 - raw) / 0.20)
            return Sample(
                center: CGPoint(x: x, y: baseY + offsetY),
                rotationRadians: tilt,
                opacity: min(fadeIn, fadeOut)
            )
        }
    }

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

    private final class CachedTransitImage: NSObject {
        let image: NSImage
        let cgImage: CGImage?

        init(image: NSImage, cgImage: CGImage?) {
            self.image = image
            self.cgImage = cgImage
        }
    }

    private struct SceneryPalette {
        let primary: CGColor
        let accent: CGColor
        let skyGlow: CGColor
        let horizon: CGColor
        let highlight: CGColor

        init(language: AppLanguage, dark: Bool) {
            horizon = dark ? rgba(1, 1, 1) : rgba(0, 0, 0)
            highlight = dark ? rgba(0.92, 0.92, 0.92) : rgba(1, 1, 1)
            switch language {
            case .japanese:
                primary = dark ? rgba(0.45, 0.56, 0.69) : rgba(0.36, 0.48, 0.62)
                accent = rgba(0.84, 0.32, 0.28)
                skyGlow = rgba(0.96, 0.72, 0.76)
            case .turkish:
                primary = dark ? rgba(0.48, 0.60, 0.72) : rgba(0.33, 0.45, 0.58)
                accent = rgba(0.88, 0.43, 0.28)
                skyGlow = rgba(0.95, 0.76, 0.56)
            case .english, .system:
                primary = dark ? rgba(0.52, 0.56, 0.64) : rgba(0.34, 0.38, 0.45)
                accent = rgba(0.95, 0.76, 0.18)
                skyGlow = rgba(0.72, 0.82, 0.96)
            case .simplifiedChinese:
                primary = dark ? rgba(0.42, 0.55, 0.78) : rgba(0.24, 0.38, 0.62)
                accent = rgba(0.90, 0.34, 0.24)
                skyGlow = rgba(0.96, 0.74, 0.52)
            case .traditionalChinese:
                primary = dark ? rgba(0.36, 0.64, 0.60) : rgba(0.22, 0.48, 0.46)
                accent = rgba(0.95, 0.68, 0.24)
                skyGlow = rgba(0.96, 0.80, 0.58)
            case .french:
                primary = dark ? rgba(0.58, 0.52, 0.62) : rgba(0.39, 0.35, 0.44)
                accent = rgba(0.94, 0.78, 0.42)
                skyGlow = rgba(0.88, 0.74, 0.84)
            case .korean:
                primary = dark ? rgba(0.46, 0.56, 0.70) : rgba(0.31, 0.42, 0.56)
                accent = rgba(0.92, 0.56, 0.64)
                skyGlow = rgba(0.94, 0.78, 0.82)
            case .german:
                primary = dark ? rgba(0.62, 0.56, 0.46) : rgba(0.44, 0.39, 0.32)
                accent = rgba(0.88, 0.66, 0.24)
                skyGlow = rgba(0.92, 0.82, 0.64)
            case .spanish:
                primary = dark ? rgba(0.72, 0.54, 0.40) : rgba(0.58, 0.40, 0.28)
                accent = rgba(0.90, 0.44, 0.26)
                skyGlow = rgba(0.98, 0.80, 0.62)
            case .brazilianPortuguese:
                primary = dark ? rgba(0.34, 0.58, 0.48) : rgba(0.24, 0.46, 0.38)
                accent = rgba(0.94, 0.74, 0.28)
                skyGlow = rgba(0.72, 0.90, 0.86)
            case .italian:
                primary = dark ? rgba(0.70, 0.58, 0.44) : rgba(0.58, 0.46, 0.34)
                accent = rgba(0.80, 0.36, 0.28)
                skyGlow = rgba(0.96, 0.84, 0.66)
            case .dutch:
                primary = dark ? rgba(0.44, 0.56, 0.64) : rgba(0.32, 0.44, 0.52)
                accent = rgba(0.90, 0.46, 0.22)
                skyGlow = rgba(0.78, 0.88, 0.96)
            case .russian:
                primary = dark ? rgba(0.66, 0.38, 0.36) : rgba(0.58, 0.28, 0.26)
                accent = rgba(0.92, 0.72, 0.28)
                skyGlow = rgba(0.82, 0.88, 0.98)
            case .arabic:
                primary = dark ? rgba(0.72, 0.58, 0.40) : rgba(0.56, 0.42, 0.26)
                accent = rgba(0.96, 0.82, 0.44)
                skyGlow = rgba(0.96, 0.82, 0.58)
            case .thai:
                primary = dark ? rgba(0.76, 0.62, 0.38) : rgba(0.62, 0.48, 0.24)
                accent = rgba(0.96, 0.72, 0.24)
                skyGlow = rgba(0.98, 0.84, 0.56)
            case .indonesian:
                primary = dark ? rgba(0.46, 0.48, 0.46) : rgba(0.34, 0.36, 0.34)
                accent = rgba(0.88, 0.62, 0.30)
                skyGlow = rgba(0.90, 0.84, 0.68)
            case .vietnamese:
                primary = dark ? rgba(0.34, 0.56, 0.52) : rgba(0.24, 0.46, 0.42)
                accent = rgba(0.88, 0.46, 0.28)
                skyGlow = rgba(0.78, 0.92, 0.88)
            }
        }
    }

    static let morphAnimationKey = "settings.language.morph"
    static let headingMorphAnimationKey = "settings.language.heading.morph"

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)
    private static let transitDirectory = "SettingsArtwork/LanguageTransit"
    private static var lastArtwork: [AppLanguage: URL] = [:]
    private static var lastTransit: [AppLanguage: String] = [:]
    private static let transitImageCache: NSCache<NSURL, CachedTransitImage> = {
        let cache = NSCache<NSURL, CachedTransitImage>()
        cache.countLimit = 32
        return cache
    }()

    private let language: AppLanguage
    private let image: NSImage
    private let landmarkCGImage: CGImage?
    private let transit: TransitArtwork?
    private let started = CACurrentMediaTime()
    private var link: CADisplayLink?

    private var isRightToLeft: Bool { language == .arabic }

    override var isFlipped: Bool { true }

    static func artworkURLs(for language: AppLanguage) -> [URL] {
        let resolved = resolvedLanguage(language)
        let directory = "SettingsArtwork/LanguageLandmarks/\(resolved.rawValue)"
        let images = Bundle.main.urls(forResourcesWithExtension: "webp", subdirectory: directory) ?? []
        return images.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
    }

    static func nextArtwork(for language: AppLanguage) -> URL? {
        let resolved = resolvedLanguage(language)
        let images = artworkURLs(for: resolved)
        let next = images.filter { $0 != lastArtwork[resolved] }.randomElement() ?? images.first
        lastArtwork[resolved] = next
        return next
    }

    static func transitKind(forSpriteID id: String) -> TransitKind {
        switch id.lowercased() {
        case "transit-airplane-classic", "transit-paper-plane-globe":
            .airplane
        case "transit-hot-air-balloon":
            .balloon
        case "transit-high-speed-train", "transit-steam-train", "transit-vintage-tram":
            .rail
        case "transit-ocean-ferry", "transit-sailboat-junk":
            .sea
        default:
            .road
        }
    }

    static func transitSpriteIDs(for language: AppLanguage) -> [String] {
        switch resolvedLanguage(language) {
        case .simplifiedChinese:
            ["transit-high-speed-train", "transit-airplane-classic", "transit-paper-plane-globe"]
        case .traditionalChinese:
            ["transit-vintage-tram", "transit-high-speed-train", "transit-ocean-ferry"]
        case .english, .system:
            ["transit-red-double-decker", "transit-airplane-classic", "transit-retro-car"]
        case .japanese:
            ["transit-high-speed-train", "transit-ocean-ferry", "transit-paper-plane-globe"]
        case .korean:
            ["transit-high-speed-train", "transit-airplane-classic", "transit-retro-car"]
        case .french:
            ["transit-high-speed-train", "transit-hot-air-balloon", "transit-retro-car"]
        case .german:
            ["transit-steam-train", "transit-high-speed-train", "transit-retro-car"]
        case .spanish:
            ["transit-vintage-tram", "transit-retro-car", "transit-sailboat-junk"]
        case .brazilianPortuguese:
            ["transit-airplane-classic", "transit-hot-air-balloon", "transit-sailboat-junk"]
        case .italian:
            ["transit-vespa-scooter", "transit-vintage-tram", "transit-sailboat-junk"]
        case .dutch:
            ["transit-vintage-tram", "transit-ocean-ferry", "transit-steam-train"]
        case .russian:
            ["transit-steam-train", "transit-airplane-classic", "transit-hot-air-balloon"]
        case .arabic:
            ["transit-airplane-classic", "transit-hot-air-balloon", "transit-sailboat-junk"]
        case .thai:
            ["transit-tuktuk-rickshaw", "transit-ocean-ferry", "transit-paper-plane-globe"]
        case .indonesian:
            ["transit-tuktuk-rickshaw", "transit-ocean-ferry", "transit-sailboat-junk"]
        case .vietnamese:
            ["transit-tuktuk-rickshaw", "transit-sailboat-junk", "transit-vespa-scooter"]
        case .turkish:
            ["transit-hot-air-balloon", "transit-vintage-tram", "transit-ocean-ferry"]
        }
    }

    static func nextTransit(for language: AppLanguage) -> TransitArtwork? {
        let resolved = resolvedLanguage(language)
        let available = transitSpriteIDs(for: resolved).compactMap { id in
            Bundle.main.url(forResource: id, withExtension: "webp", subdirectory: transitDirectory)
                .map { (id: id, url: $0) }
        }
        guard !available.isEmpty else { return nil }
        let pool = available.filter { $0.id != lastTransit[resolved] }
        let chosen = (pool.isEmpty ? available : pool).randomElement() ?? available[0]
        guard let cached = loadTransitImage(at: chosen.url) else { return nil }
        lastTransit[resolved] = chosen.id
        return TransitArtwork(
            id: chosen.id,
            url: chosen.url,
            image: cached.image,
            cgImage: cached.cgImage,
            kind: transitKind(forSpriteID: chosen.id)
        )
    }

    private static func resolvedLanguage(_ language: AppLanguage) -> AppLanguage {
        guard language == .system else { return language }
        return AppLanguage(rawValue: AppLocalization.current.identifier) ?? .english
    }

    private static func loadTransitImage(at url: URL) -> CachedTransitImage? {
        let key = url as NSURL
        if let cached = transitImageCache.object(forKey: key) {
            return cached
        }
        guard let image = NSImage(contentsOf: url),
            image.isValid, image.size.width > 0, image.size.height > 0
        else {
            return nil
        }
        let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let entry = CachedTransitImage(image: image, cgImage: cgImage)
        transitImageCache.setObject(entry, forKey: key)
        return entry
    }

    static func play(language: AppLanguage, in group: NSView, viewport: NSView, heading: NSView? = nil) {
        let resolved = resolvedLanguage(language)
        group.subviews.compactMap { $0 as? SettingsLanguageScenery }.forEach { $0.removeFromSuperview() }
        guard let url = nextArtwork(for: resolved), let image = NSImage(contentsOf: url), image.isValid else { return }
        let transit = nextTransit(for: resolved)
        let scenery = SettingsLanguageScenery(frame: group.bounds, language: resolved, image: image, transit: transit)
        group.addSubview(scenery, positioned: .below, relativeTo: nil)
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if !reduced {
            let isRTL = resolved == .arabic
            morph(
                viewport,
                isRightToLeft: isRTL,
                key: morphAnimationKey,
                rampDuration: 0.13,
                holdEnd: 0.165,
                settleDuration: 0.42
            )
            if let heading {
                // Match Zisla's staggered heading settle (starts 55ms earlier than body content).
                morph(
                    heading,
                    isRightToLeft: isRTL,
                    key: headingMorphAnimationKey,
                    rampDuration: 0.11,
                    holdEnd: 0.11,
                    settleDuration: 0.34
                )
            }
            let proxy = DisplayLinkProxy(owner: scenery)
            let link = scenery.displayLink(target: proxy, selector: #selector(DisplayLinkProxy.redraw(_:)))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
            link.add(to: .main, forMode: .common)
            scenery.link = link
        }
        let duration = reduced ? Timeline.reducedMotionDuration : Timeline.totalDuration
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak scenery] in
            scenery?.removeFromSuperview()
        }
    }

    private static func morph(
        _ view: NSView,
        isRightToLeft: Bool,
        key: String,
        rampDuration: TimeInterval,
        holdEnd: TimeInterval,
        settleDuration: TimeInterval
    ) {
        view.wantsLayer = true
        guard let blur = CIFilter(name: "CIGaussianBlur"), let layer = view.layer else { return }
        let peak = GravityFocus.state(intensity: 1, isRightToLeft: isRightToLeft, reduceMotion: false)
        let ySign: CGFloat = layer.isGeometryFlipped ? 1 : -1
        var delta = CATransform3DMakeScale(peak.scale, peak.scale, 1)
        delta.m41 = (1 - peak.scale) * layer.bounds.width * (0.5 - layer.anchorPoint.x) + peak.offsetX
        delta.m42 = (1 - peak.scale) * layer.bounds.height * (0.5 - layer.anchorPoint.y) + ySign * peak.offsetY
        let base = layer.transform
        let peakTransform = CATransform3DConcat(delta, base)

        let totalDuration = holdEnd + settleDuration
        let hasHold = holdEnd > rampDuration
        let keyTimes: [NSNumber] =
            hasHold
            ? [0, NSNumber(value: rampDuration / totalDuration), NSNumber(value: holdEnd / totalDuration), 1]
            : [0, NSNumber(value: rampDuration / totalDuration), 1]
        let timingFunctions: [CAMediaTimingFunction] =
            hasHold
            ? [
                CAMediaTimingFunction(name: .easeOut),
                CAMediaTimingFunction(name: .linear),
                CAMediaTimingFunction(name: .easeOut),
            ]
            : [
                CAMediaTimingFunction(name: .easeOut),
                CAMediaTimingFunction(name: .easeOut),
            ]

        func makeKeyframe<T>(_ keyPath: String, rest: T, peakValue: T) -> CAKeyframeAnimation {
            let animation = CAKeyframeAnimation(keyPath: keyPath)
            animation.values = hasHold ? [rest, peakValue, peakValue, rest] : [rest, peakValue, rest]
            animation.keyTimes = keyTimes
            animation.timingFunctions = timingFunctions
            animation.duration = totalDuration
            return animation
        }

        view.layerUsesCoreImageFilters = true
        blur.name = "languageBlur"
        blur.setValue(0, forKey: kCIInputRadiusKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.filters = [blur]
        let group = CAAnimationGroup()
        group.duration = totalDuration
        let transformAnimation = makeKeyframe(
            "transform",
            rest: NSValue(caTransform3D: base),
            peakValue: NSValue(caTransform3D: peakTransform)
        )
        transformAnimation.isAdditive = false
        group.animations = [
            makeKeyframe("filters.languageBlur.inputRadius", rest: 0.0, peakValue: Double(peak.blurRadius)),
            makeKeyframe("opacity", rest: 1.0, peakValue: peak.opacity),
            transformAnimation,
        ]
        CATransaction.setCompletionBlock { [weak view] in
            // Rapid back-to-back switches replace the animation under the same key;
            // only tear down the blur filter when no replacement animation is active.
            guard let view, view.layer?.animation(forKey: key) == nil else { return }
            view.layer?.filters = nil
            view.layerUsesCoreImageFilters = false
        }
        layer.add(group, forKey: key)
        CATransaction.commit()
    }

    init(frame: NSRect, language: AppLanguage, image: NSImage, transit: TransitArtwork? = nil) {
        let resolved = Self.resolvedLanguage(language)
        self.language = resolved
        self.image = image
        self.landmarkCGImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        self.transit = transit
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        setAccessibilityElement(false)
        wantsLayer = true
        layer?.cornerRadius = SettingsMetrics.groupCornerRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        let mask = CAGradientLayer()
        mask.frame = bounds
        mask.startPoint = CGPoint(x: resolved == .arabic ? 1 : 0, y: 0.5)
        mask.endPoint = CGPoint(x: 1 - mask.startPoint.x, y: 0.5)
        mask.locations = [0, 0.14, 0.34, 0.56, 0.90, 1]
        mask.colors = [0, 0, 0.45, 1, 1, 0.94].map { NSColor.white.withAlphaComponent($0).cgColor }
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
        let elapsed = CACurrentMediaTime() - started
        guard window?.isVisible == true,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            elapsed < Timeline.totalDuration
        else {
            stop()
            removeFromSuperview()
            return
        }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, !bounds.isEmpty else { return }
        let reduced = link == nil
        let elapsed = reduced ? Timeline.heroElapsed : CACurrentMediaTime() - started
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        drawScene(in: context, size: bounds.size, elapsed: elapsed, dark: dark, reduceMotion: reduced)
    }

    /// Renders the language switch scene in top-down coordinates (`y = 0` at top).
    func drawScene(
        in context: CGContext,
        size: CGSize,
        elapsed: TimeInterval,
        dark: Bool,
        reduceMotion: Bool
    ) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        let frame = Timeline.frame(at: elapsed, reduceMotion: reduceMotion)
        let palette = SceneryPalette(language: language, dark: dark)

        context.saveGState()
        if isRightToLeft {
            context.translateBy(x: size.width, y: 0)
            context.scaleBy(x: -1, y: 1)
        }

        if frame.opacity > 0.001 {
            context.saveGState()
            context.setAlpha(CGFloat(frame.opacity))
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            context.setAlpha(1)

            drawAtmosphere(in: context, size: size, palette: palette, dark: dark)
            drawPerforatedStampCard(
                in: context,
                size: size,
                elapsed: elapsed,
                frame: frame,
                palette: palette,
                dark: dark,
                reduceMotion: reduceMotion
            )
            drawIllustratedArtwork(in: context, size: size, frame: frame, dark: dark)
            drawAccents(in: context, size: size, phase: CGFloat(frame.motionPhase), palette: palette)

            context.endTransparencyLayer()
            context.restoreGState()
        }

        if let transit {
            drawTransitVehicle(
                transit,
                in: context,
                size: size,
                elapsed: elapsed,
                dark: dark,
                reduceMotion: reduceMotion
            )
        }

        context.restoreGState()
    }

    private func drawAtmosphere(
        in context: CGContext,
        size: CGSize,
        palette: SceneryPalette,
        dark: Bool
    ) {
        let glowCenter = CGPoint(x: size.width * 0.72, y: size.height * 0.45)
        let glowRadius = max(size.width * 0.45, size.height * 1.1)
        if let gradient = Self.makeGradient([
            (0, palette.skyGlow.copy(alpha: dark ? 0.16 : 0.24) ?? palette.skyGlow),
            (0.55, palette.skyGlow.copy(alpha: 0.05) ?? palette.skyGlow),
            (1, Self.rgba(0, 0, 0, 0)),
        ]) {
            context.drawRadialGradient(
                gradient,
                startCenter: glowCenter,
                startRadius: 0,
                endCenter: glowCenter,
                endRadius: glowRadius,
                options: []
            )
        }

        let horizonRect = CGRect(x: size.width * 0.22, y: size.height - 0.9, width: size.width * 0.78, height: 0.8)
        if let horizonGradient = Self.makeGradient([
            (0, Self.rgba(0, 0, 0, 0)),
            (0.5, palette.horizon.copy(alpha: dark ? 0.35 : 0.25) ?? palette.horizon),
            (1, palette.horizon.copy(alpha: 0.08) ?? palette.horizon),
        ]) {
            context.saveGState()
            context.clip(to: horizonRect)
            context.drawLinearGradient(
                horizonGradient,
                start: CGPoint(x: horizonRect.minX, y: horizonRect.midY),
                end: CGPoint(x: horizonRect.maxX, y: horizonRect.midY),
                options: []
            )
            context.restoreGState()
        }
    }

    private func drawPerforatedStampCard(
        in context: CGContext,
        size: CGSize,
        elapsed: TimeInterval,
        frame: Timeline.Frame,
        palette: SceneryPalette,
        dark: Bool,
        reduceMotion: Bool
    ) {
        let cardHeight = min(size.height * 0.84, 96)
        let cardWidth = min(max(cardHeight * 1.48, 92), size.width * 0.34)
        guard cardWidth >= 24, cardHeight >= 24 else { return }

        let rise = CGFloat(1 - frame.backdropProgress) * 14
        let tilt = StampGeometry.stampTiltRadians(at: elapsed, reduceMotion: reduceMotion)
        let sheen = CGFloat(StampGeometry.sheenProgress(at: elapsed, reduceMotion: reduceMotion))
        let center = CGPoint(
            x: size.width - cardWidth * 0.62 - 8,
            y: size.height - cardHeight * 0.50 - 6 + rise
        )
        let localRect = CGRect(
            x: -cardWidth / 2,
            y: -cardHeight / 2,
            width: cardWidth,
            height: cardHeight
        )
        let stampPath = StampGeometry.perforatedStampPath(in: localRect)
        guard !stampPath.isEmpty else { return }

        context.saveGState()
        context.setAlpha(dark ? 0.58 : 0.72)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setAlpha(1)
        context.translateBy(x: center.x, y: center.y)
        context.rotate(by: CGFloat(tilt))

        let paperFill = dark ? Self.rgba(0.14, 0.15, 0.18) : Self.rgba(0.96, 0.95, 0.91)
        context.addPath(stampPath)
        context.setFillColor(paperFill)
        context.fillPath(using: .evenOdd)

        context.saveGState()
        context.addPath(stampPath)
        context.clip(using: .evenOdd)

        // Clipping first turns a 1.2pt stroke into a crisp 0.6pt inner border that hugs each perforation.
        let borderInk = dark ? Self.rgba(1, 1, 1, 0.18) : Self.rgba(0, 0, 0, 0.14)
        context.addPath(stampPath)
        context.setStrokeColor(borderInk)
        context.setLineWidth(1.2)
        context.strokePath()

        let innerRect = localRect.insetBy(dx: 5.5, dy: 5.5)
        context.setStrokeColor(palette.primary.copy(alpha: dark ? 0.28 : 0.24) ?? palette.primary)
        context.setLineWidth(0.8)
        context.stroke(innerRect)

        // Geometric circular postmark and wavy cancellation lines (no text so RTL mirroring stays clean).
        let postmarkAlpha: CGFloat = dark ? 0.34 : 0.30
        let postmarkInk = palette.accent.copy(alpha: postmarkAlpha) ?? palette.accent
        let sealRadius = min(cardHeight * 0.17, 13)
        let sealCenter = CGPoint(x: innerRect.minX + sealRadius + 6, y: innerRect.minY + sealRadius + 5)
        context.setStrokeColor(postmarkInk)
        context.setLineWidth(0.9)
        context.strokeEllipse(
            in: CGRect(
                x: sealCenter.x - sealRadius,
                y: sealCenter.y - sealRadius,
                width: sealRadius * 2,
                height: sealRadius * 2
            ))
        context.setStrokeColor(palette.accent.copy(alpha: postmarkAlpha * 0.75) ?? palette.accent)
        context.setLineWidth(0.6)
        let innerSealRadius = sealRadius * 0.62
        context.strokeEllipse(
            in: CGRect(
                x: sealCenter.x - innerSealRadius,
                y: sealCenter.y - innerSealRadius,
                width: innerSealRadius * 2,
                height: innerSealRadius * 2
            ))
        context.setStrokeColor(palette.accent.copy(alpha: postmarkAlpha * 0.78) ?? palette.accent)
        context.setLineWidth(0.75)
        for wave in 0 ..< 3 {
            let y = sealCenter.y + CGFloat(wave - 1) * 4.2
            let startX = sealCenter.x + sealRadius + 2
            context.beginPath()
            context.move(to: CGPoint(x: startX, y: y))
            context.addCurve(
                to: CGPoint(x: startX + 26, y: y),
                control1: CGPoint(x: startX + 8.5, y: y - 2.6),
                control2: CGPoint(x: startX + 17.5, y: y + 2.6)
            )
            context.strokePath()
        }

        let sheenX = localRect.minX - localRect.width * 0.35 + localRect.width * 1.7 * sheen
        if let sheenGradient = Self.makeGradient([
            (0, Self.rgba(0, 0, 0, 0)),
            (0.5, Self.rgba(1, 1, 1, dark ? 0.14 : 0.42)),
            (1, Self.rgba(0, 0, 0, 0)),
        ]) {
            context.drawLinearGradient(
                sheenGradient,
                start: CGPoint(x: sheenX - 28, y: localRect.minY),
                end: CGPoint(x: sheenX + 28, y: localRect.maxY),
                options: []
            )
        }

        context.restoreGState()
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private func drawIllustratedArtwork(
        in context: CGContext,
        size: CGSize,
        frame: Timeline.Frame,
        dark: Bool
    ) {
        guard let landmarkCGImage,
            image.size.width.isFinite, image.size.height.isFinite,
            image.size.width > 0, image.size.height > 0
        else { return }
        let aspect = image.size.width / image.size.height
        let maxHeight = size.height * 0.96
        let maxWidth = size.width * 0.72
        let drawWidth = min(maxWidth, maxHeight * aspect)
        let drawHeight = drawWidth / aspect
        let scale = CGFloat(0.965 + frame.landmarkProgress * 0.035)
        let scaledWidth = drawWidth * scale
        let scaledHeight = drawHeight * scale
        let rise = CGFloat(1 - frame.landmarkProgress) * min(size.height * 0.28, 28)
        let drift = CGFloat(frame.motionPhase - 0.5) * 6.0
        let rect = CGRect(
            x: size.width - scaledWidth + drift,
            y: size.height - scaledHeight + rise,
            width: scaledWidth,
            height: scaledHeight
        )
        Self.drawFlippedCGImage(landmarkCGImage, in: rect, alpha: dark ? 0.90 : 0.96, context: context)
    }

    private func drawTransitVehicle(
        _ transit: TransitArtwork,
        in context: CGContext,
        size: CGSize,
        elapsed: TimeInterval,
        dark: Bool,
        reduceMotion: Bool
    ) {
        guard let cgImage = transit.cgImage else { return }
        let drawSize = TransitMotion.fittedSize(
            imageSize: transit.image.size,
            in: size,
            kind: transit.kind
        )
        guard drawSize.width > 0, drawSize.height > 0 else { return }
        let sample = TransitMotion.sample(
            in: size,
            elapsed: elapsed,
            duration: Timeline.totalDuration,
            kind: transit.kind,
            drawSize: drawSize,
            reduceMotion: reduceMotion
        )
        guard sample.opacity > 0.001 else { return }

        context.saveGState()
        context.translateBy(x: sample.center.x, y: sample.center.y)
        context.rotate(by: CGFloat(sample.rotationRadians))
        let localRect = CGRect(
            x: -drawSize.width / 2,
            y: -drawSize.height / 2,
            width: drawSize.width,
            height: drawSize.height
        )
        Self.drawFlippedCGImage(
            cgImage,
            in: localRect,
            alpha: CGFloat(sample.opacity) * (dark ? 0.90 : 0.96),
            context: context
        )
        context.restoreGState()
    }

    private func drawAccents(
        in context: CGContext,
        size: CGSize,
        phase: CGFloat,
        palette: SceneryPalette
    ) {
        let baseX = size.width * 0.62
        let h = min(size.height * 0.80, 96)
        let horizonY = size.height * 0.92

        func fillEllipse(centerX: CGFloat, centerY: CGFloat, radiusX: CGFloat, radiusY: CGFloat, color: CGColor, alpha: CGFloat) {
            context.setFillColor(color.copy(alpha: alpha) ?? color)
            context.fillEllipse(
                in: CGRect(
                    x: centerX - radiusX,
                    y: centerY - radiusY,
                    width: radiusX * 2,
                    height: radiusY * 2
                ))
        }

        switch language {
        case .simplifiedChinese, .traditionalChinese, .thai, .vietnamese:
            let originX = baseX - h * 0.55
            let spanX = h * 1.6
            for index in 0 ..< 4 {
                let seed = CGFloat(index)
                let lx = originX + spanX * (seed + 0.5) / 4 + sin(phase * .pi * 2 + seed) * 6
                let ly = horizonY - h * (0.24 + fmod(phase * 0.65 + seed * 0.27, 0.72))
                fillEllipse(centerX: lx, centerY: ly, radiusX: 3, radiusY: 4, color: palette.accent, alpha: 0.84)
                fillEllipse(centerX: lx, centerY: ly, radiusX: 7, radiusY: 8, color: palette.accent, alpha: 0.18)
            }
        case .japanese, .korean, .russian:
            let snow = language == .russian
            let originX = baseX - h * (snow ? 0.5 : 0.45)
            let spanX = h * 1.9
            let radius: CGFloat = snow ? 1.9 : 2.1
            let color = snow ? palette.highlight : palette.skyGlow
            let alpha: CGFloat = snow ? 0.85 : 0.82
            for index in 0 ..< (snow ? 8 : 6) {
                let seed = CGFloat(index)
                let px = originX + spanX * fmod(seed * 0.23 + phase * 0.32, 1)
                let py = horizonY - h * (0.18 + fmod(0.9 - phase * 0.45 + seed * 0.19, 0.78))
                fillEllipse(centerX: px, centerY: py, radiusX: radius, radiusY: radius, color: color, alpha: alpha)
            }
        case .english, .spanish:
            let startX = baseX - h * 0.45 + phase * h * 0.9
            let y = horizonY - h * 0.80
            context.setStrokeColor(palette.primary.copy(alpha: 0.58) ?? palette.primary)
            context.setLineWidth(1.2)
            for index in 0 ..< 3 {
                let bx = startX + CGFloat(index) * 14
                let by = y + CGFloat(index % 2) * 5
                context.beginPath()
                context.move(to: CGPoint(x: bx - 4, y: by))
                context.addQuadCurve(to: CGPoint(x: bx, y: by - 3), control: CGPoint(x: bx - 2, y: by - 4))
                context.addQuadCurve(to: CGPoint(x: bx + 4, y: by), control: CGPoint(x: bx + 2, y: by - 4))
                context.strokePath()
            }
        default:
            let useAccent = [AppLanguage.french, .arabic, .indonesian].contains(language)
            let centerX = size.width * (useAccent ? 0.82 : 0.78)
            let sparkleColor = useAccent ? palette.accent : palette.skyGlow
            for index in 0 ..< 5 {
                let seed = CGFloat(index)
                let sx = centerX + sin(seed * 1.8) * h * 0.55
                let sy = horizonY - h * (0.35 + CGFloat(index % 3) * 0.22)
                let pulse = 0.35 + 0.65 * abs(sin(phase * .pi * 3 + seed * 1.2))
                let radius = 2.0 + pulse * 1.5
                fillEllipse(centerX: sx, centerY: sy, radiusX: radius, radiusY: radius, color: sparkleColor, alpha: 0.75 * pulse)
            }
        }
    }

    private static func drawFlippedCGImage(
        _ cgImage: CGImage,
        in rect: CGRect,
        alpha: CGFloat,
        context: CGContext
    ) {
        // CGContext.draw(_:in:) treats +Y as image-up, so flip locally inside top-down coordinates.
        context.saveGState()
        context.setAlpha(alpha)
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(cgImage, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    private static func rgba(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }

    private static func makeGradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient? {
        guard let colorSpace else { return nil }
        let colors = stops.map(\.1) as CFArray
        var locations = stops.map(\.0)
        return CGGradient(colorsSpace: colorSpace, colors: colors, locations: &locations)
    }
}
