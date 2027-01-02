import AppKit
import MetalKit
import ObjectiveC
@testable import zshell

extension NSWorkspace {
    static var artworkReduceMotionOverride: Bool?
    static var artworkIncreaseContrastOverride: Bool?
    static var originalIncreaseContrastIMP: (@convention(c) (AnyObject, Selector) -> Bool)?

    @objc func artworkReduceMotion() -> Bool {
        Self.artworkReduceMotionOverride ?? (CommandLine.arguments[1] == "reduced")
    }

    @objc func artworkIncreaseContrast() -> Bool {
        if let override = Self.artworkIncreaseContrastOverride { return override }
        return Self.originalIncreaseContrastIMP?(
            self, #selector(getter: NSWorkspace.accessibilityDisplayShouldIncreaseContrast)) ?? false
    }
}

extension NSApplication {
    static var artworkIsActiveOverride: Bool?
    static var originalIsActiveIMP: (@convention(c) (AnyObject, Selector) -> Bool)?

    @objc func artworkIsActive() -> Bool {
        if let override = Self.artworkIsActiveOverride { return override }
        return Self.originalIsActiveIMP?(self, #selector(getter: NSApplication.isActive)) ?? false
    }
}

extension SettingsReleaseHeader {
    static var artworkDrawCount = 0
    static var originalDrawIMP: (@convention(c) (AnyObject, Selector, MTKView) -> Void)?

    @objc func artworkDraw(in view: MTKView) {
        Self.artworkDrawCount += 1
        Self.originalDrawIMP?(self, #selector(MTKViewDelegate.draw(in:)), view)
    }
}

private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class ReleaseHeaderTestWindow: NSWindow {
    var mockKeyWindow = true
    var mockOcclusionState: NSWindow.OcclusionState = [.visible]

    override var isKeyWindow: Bool { mockKeyWindow }
    override var occlusionState: NSWindow.OcclusionState { mockOcclusionState }
}

private nonisolated final class ChangelogFixture: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool {
        let name = request.url?.lastPathComponent
        return name == "CHANGELOG.md" || name == "ReleaseIntervals.json"
    }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let payload: Data
        if request.url?.lastPathComponent == "ReleaseIntervals.json" {
            let history = (1 ... 8).map { "1.0.\($0)" }
            let longContributors = (1 ... 12).map { String(format: "contributor%02d", $0) }
            let intervals: [[String: Any]] = (0 ..< (history.count - 1)).map { index in
                let from = history[index + 1]
                let to = history[index]
                if index == 0 {
                    return ["from": from, "to": to, "commits": 42, "days": 9, "contributors": longContributors]
                }
                if index == 1 {
                    return ["from": from, "to": to, "commits": 1, "days": 1, "contributors": ["alice"]]
                }
                return ["from": from, "to": to, "commits": 10 + index, "days": index + 2, "contributors": ["wzz6423"]]
            }
            payload = try! JSONSerialization.data(withJSONObject: ["intervals": intervals])
        } else {
            let versions = ["v99.0.0"] + (1 ... 8).map { "1.0.\($0)" }
            let text = versions.map { "## [\($0)]\n- Release \($0)\n- Another note\n" }.joined()
            payload = Data(text.utf8)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
struct SettingsArtworkTests {
    static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.regular)
        method_exchangeImplementations(
            class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion))!,
            class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.artworkReduceMotion))!)
        if let method = class_getInstanceMethod(
            NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldIncreaseContrast)),
            let replacement = class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.artworkIncreaseContrast))
        {
            NSWorkspace.originalIncreaseContrastIMP = unsafeBitCast(
                method_getImplementation(method), to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            method_setImplementation(method, method_getImplementation(replacement))
        }
        if let method = class_getInstanceMethod(NSApplication.self, #selector(getter: NSApplication.isActive)),
            let replacement = class_getInstanceMethod(NSApplication.self, #selector(NSApplication.artworkIsActive))
        {
            NSApplication.originalIsActiveIMP = unsafeBitCast(
                method_getImplementation(method), to: (@convention(c) (AnyObject, Selector) -> Bool).self)
            method_setImplementation(method, method_getImplementation(replacement))
        }
        if let method = class_getInstanceMethod(SettingsReleaseHeader.self, #selector(MTKViewDelegate.draw(in:))),
            let replacement = class_getInstanceMethod(SettingsReleaseHeader.self, #selector(SettingsReleaseHeader.artworkDraw(in:)))
        {
            SettingsReleaseHeader.originalDrawIMP = unsafeBitCast(
                method_getImplementation(method), to: (@convention(c) (AnyObject, Selector, MTKView) -> Void).self)
            method_setImplementation(method, method_getImplementation(replacement))
        }
        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        _ = URLProtocol.registerClass(ChangelogFixture.self)
        let controller = SettingsWindowController.shared
        let window = controller.window!
        let root = window.contentView!
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        func all<View: NSView>(_ type: View.Type) -> [View] { views(root).compactMap { $0 as? View } }
        func wait(_ duration: TimeInterval) { RunLoop.main.run(until: Date(timeIntervalSinceNow: duration)) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            guard condition() else {
                FileHandle.standardError.write(Data("FAILED: \(message)\n".utf8))
                exit(1)
            }
        }
        var totalLandmarks = 0
        for language in AppLanguage.allCases where language != .system {
            let urls = SettingsLanguageScenery.artworkURLs(for: language)
            totalLandmarks += urls.count
            check(urls.count >= 23, "expected at least 23 landmarks for \(language), got \(urls.count)")
            for url in urls {
                let decoded = NSImage(contentsOf: url)
                check(
                    decoded != nil && decoded!.isValid && decoded!.size.width > 100 && decoded!.size.height > 100,
                    "invalid landmark \(language.rawValue)/\(url.lastPathComponent)"
                )
            }
            let first = SettingsLanguageScenery.nextArtwork(for: language)
            let second = SettingsLanguageScenery.nextArtwork(for: language)
            check(first != nil && second != nil && first != second, "missing or repeated \(language) landmark")
            let firstTransit = SettingsLanguageScenery.nextTransit(for: language)
            let secondTransit = SettingsLanguageScenery.nextTransit(for: language)
            check(
                firstTransit != nil && secondTransit != nil && firstTransit!.id != secondTransit!.id
                    && firstTransit!.cgImage != nil && secondTransit!.cgImage != nil,
                "missing or repeated \(language) transit artwork"
            )
        }
        check(totalLandmarks == 391, "expected 391 bundled landmarks, got \(totalLandmarks)")
        let transitURLs = Bundle.main.urls(forResourcesWithExtension: "webp", subdirectory: "SettingsArtwork/LanguageTransit") ?? []
        check(transitURLs.count == 12, "expected 12 bundled transit sprites, got \(transitURLs.count)")
        for url in transitURLs {
            let image = NSImage(contentsOf: url)
            let cgImage = image?.cgImage(forProposedRect: nil, context: nil, hints: nil)
            check(image?.isValid == true && cgImage != nil, "invalid transit sprite \(url.lastPathComponent)")
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 120))
        scroll.useThinScrollers(horizontal: true, style: .legacy)
        scroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 700, height: 900))
        scroll.layoutSubtreeIfNeeded()
        check((scroll.verticalScroller as? ThinScroller)?.thinKnobRect.width == ThinScroller.restingThickness, "vertical thumb")
        check((scroll.horizontalScroller as? ThinScroller)?.thinKnobRect.height == ThinScroller.restingThickness, "horizontal thumb")
        check(
            scroll.verticalScroller!.frame.width > ThinScroller.restingThickness
                && scroll.horizontalScroller!.frame.height > ThinScroller.restingThickness,
            "native drag targets"
        )

        controller.show(category: .general)
        wait(0.3)
        for language in [AppLanguage.japanese, .arabic, .english] {
            let menu = all(SettingsPopUpButton<AppLanguage>.self).first!
            menu.select(language)
            menu.sendAction(menu.action, to: menu.target)
            wait(0.1)
            check(AppLocalization.current.identifier == language.rawValue, "live localization")
            check(all(SettingsLanguageScenery.self).count == 1, "one scenery after rebuilding the pane")
            let scenery = all(SettingsLanguageScenery.self)[0]
            check(!scenery.bounds.isEmpty && scenery.hitTest(.zero) == nil, "decorative scenery")
            let layer = scenery.enclosingScrollView?.contentView.layer
            check(
                (layer?.animation(forKey: SettingsLanguageScenery.morphAnimationKey) == nil) == reduced,
                "text motion"
            )
            let heading = all(NSTextField.self).first { $0.font?.pointSize == 23 }
            check(heading != nil, "settings category heading present")
            check(
                (heading?.layer?.animation(forKey: SettingsLanguageScenery.headingMorphAnimationKey) == nil) == reduced,
                "heading motion"
            )
        }
        wait(reduced ? 1.5 : 3.4)
        check(all(SettingsLanguageScenery.self).isEmpty, "expired scenery")
        let updater = Updater.shared
        updater.checkForUpdates()
        wait(1.5)
        check(updater.phase == .available && all(SettingsReleaseHeader.self).count == 1, "available release")
        let header = all(SettingsReleaseHeader.self)[0]
        header.scrollToVisible(header.bounds)
        wait(0.25)
        check(header.bounds.height == 132 && !header.visibleRect.isEmpty, "visible banner")
        check(all(NSTextField.self).filter { $0.stringValue.contains("Release v99.0.0") }.count == 1, "single featured release")
        check(
            SettingsReleaseIntervalFormatter.summary(
                for: UpdateReleaseInterval(from: "1.0.2", to: "1.0.1", commits: 1, days: 1, contributors: ["alice"]))
                == "1 commit, 1 day, 1 contributor (@alice)",
            "singular release interval formatting"
        )
        let pluralFormatted = SettingsReleaseIntervalFormatter.formatted(
            for: UpdateReleaseInterval(from: "1.0.3", to: "1.0.2", commits: 5, days: 3, contributors: ["wzz6423", "alice"]))
        check(
            pluralFormatted.text == "5 commits, 3 days, 2 contributors (@wzz6423, @alice)",
            "plural release interval formatting"
        )
        check(
            pluralFormatted.links.map(\.login) == ["wzz6423", "alice"]
                && pluralFormatted.links.map(\.url.absoluteString) == [
                    "https://github.com/wzz6423",
                    "https://github.com/alice",
                ]
                && pluralFormatted.links.allSatisfy {
                    (pluralFormatted.text as NSString).substring(with: $0.range) == "@\($0.login)"
                },
            "contributor link ranges and GitHub profile URLs match formatted text"
        )
        let emptyFormatted = SettingsReleaseIntervalFormatter.formatted(
            for: UpdateReleaseInterval(from: "1.0.4", to: "1.0.3", commits: 4, days: 2, contributors: []))
        check(
            emptyFormatted.text == "4 commits, 2 days" && emptyFormatted.links.isEmpty,
            "empty contributor release interval formatting"
        )
        func intervalLabels() -> [SettingsReleaseIntervalCaptionView] {
            all(SettingsReleaseIntervalCaptionView.self)
        }
        for _ in 0 ..< 20 where intervalLabels().count < 4 { wait(0.05) }
        let pageOneIntervals = intervalLabels()
        check(pageOneIntervals.count == 4, "page 1 renders 4 intervals between 5 history nodes, got \(pageOneIntervals.count)")
        let singleInterval = pageOneIntervals.first { $0.text == "1 commit, 1 day, 1 contributor (@alice)" }
        check(singleInterval != nil, "page 1 includes singular interval label")
        let longInterval = pageOneIntervals.first { $0.text.contains("@contributor12") }
        check(longInterval != nil, "page 1 includes long 12-contributor interval label")
        root.layoutSubtreeIfNeeded()
        if let longInterval {
            let probe = NSTextField(labelWithString: "Ag")
            probe.font = .monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            let singleLineHeight = ceil(probe.intrinsicContentSize.height)
            check(
                longInterval.frame.height > singleLineHeight * 1.5,
                "long contributor list wraps onto multiple lines (\(longInterval.frame.height) vs \(singleLineHeight))"
            )
            if let container = longInterval.superview {
                check(
                    longInterval.frame.maxX <= container.bounds.maxX + 0.5,
                    "wrapped interval label stays within container bounds"
                )
            }
        }
        var openedURLs: [URL] = []
        let previousOpenURLHandler = SettingsReleaseIntervalCaptionView.openURLHandler
        SettingsReleaseIntervalCaptionView.openURLHandler = { openedURLs.append($0) }
        defer { SettingsReleaseIntervalCaptionView.openURLHandler = previousOpenURLHandler }
        func click(_ caption: SettingsReleaseIntervalCaptionView, at localPoint: NSPoint) {
            let windowPoint = caption.convert(localPoint, to: nil)
            let down = NSEvent.mouseEvent(
                with: .leftMouseDown, location: windowPoint, modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            let up = NSEvent.mouseEvent(
                with: .leftMouseUp, location: windowPoint, modifierFlags: [], timestamp: 0.01,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 0)!
            caption.mouseDown(with: down)
            caption.mouseUp(with: up)
        }
        if let singleInterval, let aliceLink = singleInterval.links.first {
            let rects = singleInterval.linkRects(for: aliceLink)
            check(!rects.isEmpty, "alice link exposes hit rect")
            if let firstRect = rects.first {
                click(singleInterval, at: NSPoint(x: firstRect.midX, y: firstRect.midY))
                check(
                    openedURLs == [URL(string: "https://github.com/alice")!],
                    "clicking @alice opens https://github.com/alice, got \(openedURLs)"
                )
            }
            openedURLs.removeAll()
            click(singleInterval, at: NSPoint(x: 4, y: 4))
            check(openedURLs.isEmpty, "clicking non-link text does not open a URL")
            let emptyPoint = NSPoint(x: max(0, singleInterval.bounds.maxX - 2), y: max(0, singleInterval.bounds.maxY - 2))
            check(singleInterval.linkIndex(at: emptyPoint) == nil, "empty trailing area has no link hit")
        }
        if let longInterval, let lastLink = longInterval.links.last {
            let rects = longInterval.linkRects(for: lastLink)
            check(!rects.isEmpty, "wrapped @contributor12 link exposes hit rect")
            if let firstRect = rects.first {
                openedURLs.removeAll()
                click(longInterval, at: NSPoint(x: firstRect.midX, y: firstRect.midY))
                check(
                    openedURLs == [URL(string: "https://github.com/contributor12")!],
                    "clicking wrapped @contributor12 opens https://github.com/contributor12, got \(openedURLs)"
                )
            }
        }
        let canvas = all(MTKView.self).first
        if MTLCreateSystemDefaultDevice() != nil {
            check(canvas != nil && header.hasRenderer && canvas?.isPaused == true, "Metal pipeline and offscreen pause")
        }
        let next = all(SettingsActionButton.self).first { $0.title == "Next" }!
        next.performClick(nil)
        wait(0.3)
        check(all(SettingsReleaseHeader.self).first === header, "paging must preserve the banner")
        check(all(NSTextField.self).contains { $0.stringValue.contains("Release 1.0.8") }, "second page")
        let pageTwoIntervals = intervalLabels()
        check(pageTwoIntervals.count == 2, "page 2 renders 2 intervals between 3 history nodes, got \(pageTwoIntervals.count)")
        updater.performUpdateAction()
        wait(0.25)
        check(updater.phase == .downloading && all(SettingsReleaseHeader.self).first === header, "download progress")
        window.orderOut(nil)
        wait(0.2)
        updater.cancelUpdate()
        wait(0.15)
        check(all(SettingsReleaseHeader.self).isEmpty, "clear banner when update goes away")
        runSceneryRegressions(reduced: reduced, wait: wait, check: check)
        runLanguageMotionModelAndPixelTests(check: check)
        if MTLCreateSystemDefaultDevice() != nil {
            runReleaseHeaderRegressions(wait: wait, check: check)
        }
        print("Settings artwork: \(CommandLine.arguments[1]) passed")
    }

    private static func runSceneryRegressions(
        reduced: Bool,
        wait: (TimeInterval) -> Void,
        check: (@autoclosure () -> Bool, String) -> Void
    ) {
        let group = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
        let viewport = NSView(frame: group.bounds)
        SettingsLanguageScenery.play(language: .japanese, in: group, viewport: viewport)
        let scenery = group.subviews.compactMap { $0 as? SettingsLanguageScenery }.first
        check(scenery != nil, "scenery created for resize test")
        if let scenery {
            check(scenery.layer?.mask?.frame == scenery.bounds, "initial scenery mask frame matches bounds")
            group.frame = NSRect(x: 0, y: 0, width: 540, height: 160)
            group.layoutSubtreeIfNeeded()
            scenery.layoutSubtreeIfNeeded()
            check(scenery.bounds.size == CGSize(width: 540, height: 160), "scenery resizes with group")
            check(scenery.layer?.mask?.frame == scenery.bounds, "scenery mask frame tracks resized bounds")
            scenery.removeFromSuperview()
        }

        if !reduced {
            weak var weakScenery: SettingsLanguageScenery?
            autoreleasepool {
                let detachedGroup = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 100))
                let detachedViewport = NSView(frame: detachedGroup.bounds)
                SettingsLanguageScenery.play(language: .japanese, in: detachedGroup, viewport: detachedViewport)
                weakScenery = detachedGroup.subviews.compactMap { $0 as? SettingsLanguageScenery }.first
                check(weakScenery != nil, "detached scenery created")
            }
            wait(0.1)
            check(weakScenery == nil, "scenery on window == nil view must deallocate without CADisplayLink retain cycle")
        }
    }

    private static func runLanguageMotionModelAndPixelTests(
        check: (@autoclosure () -> Bool, String) -> Void
    ) {
        // 1. Timeline bounds, stagger, hero, and Reduce Motion.
        let duration = SettingsLanguageScenery.Timeline.totalDuration
        for elapsed in [-Double.greatestFiniteMagnitude, -1, duration, duration + 5, 100, .nan, .infinity, -.infinity] {
            let frame = SettingsLanguageScenery.Timeline.frame(at: elapsed)
            check(frame.opacity == 0, "out-of-range elapsed \(elapsed) must hide scenery")
            check((0 ... 1).contains(frame.backdropProgress), "backdropProgress bounded")
            check((0 ... 1).contains(frame.landmarkProgress), "landmarkProgress bounded")
            check((0 ... 1).contains(frame.motionPhase), "motionPhase bounded")
        }
        let early = SettingsLanguageScenery.Timeline.frame(at: 0.08)
        check(early.backdropProgress > 0 && early.landmarkProgress == 0, "landmark rises after backdrop")
        let hero = SettingsLanguageScenery.Timeline.frame(at: SettingsLanguageScenery.Timeline.heroElapsed)
        check(hero.opacity == 1 && hero.backdropProgress == 1 && hero.landmarkProgress == 1, "hero frame settled")
        let reducedFrame = SettingsLanguageScenery.Timeline.frame(at: 0.05, reduceMotion: true)
        check(reducedFrame.opacity == 1 && reducedFrame.backdropProgress == 1 && reducedFrame.landmarkProgress == 1, "reduced frame static")

        // 2. GravityFocus curves and RTL mirroring.
        check(SettingsLanguageScenery.GravityFocus.state(intensity: 0) == .identity, "gravity focus 0")
        check(SettingsLanguageScenery.GravityFocus.state(intensity: -1) == .identity, "gravity focus -1")
        check(SettingsLanguageScenery.GravityFocus.state(intensity: .nan) == .identity, "gravity focus nan")
        check(SettingsLanguageScenery.GravityFocus.state(intensity: 1, reduceMotion: true) == .identity, "gravity focus reduced")
        let ltrFocus = SettingsLanguageScenery.GravityFocus.state(intensity: 1, isRightToLeft: false)
        let rtlFocus = SettingsLanguageScenery.GravityFocus.state(intensity: 1, isRightToLeft: true)
        check(ltrFocus.blurRadius > 0 && ltrFocus.blurRadius <= 1.2, "gravity focus blur range")
        check(ltrFocus.opacity < 1 && ltrFocus.opacity > 0.7, "gravity focus opacity range")
        check(ltrFocus.scale < 1 && ltrFocus.scale > 0.99, "gravity focus scale range")
        check(ltrFocus.offsetX > 0 && rtlFocus.offsetX == -ltrFocus.offsetX, "gravity focus RTL offsetX")
        check(ltrFocus.offsetY > 0 && rtlFocus.offsetY == ltrFocus.offsetY, "gravity focus offsetY")
        check(SettingsLanguageScenery.GravityFocus.state(intensity: 5) == ltrFocus, "gravity focus clamping")

        // 3. Perforated stamp geometry, tilt damping, and sheen sweep.
        check(
            SettingsLanguageScenery.StampGeometry.perforatedStampPath(in: CGRect(x: 0, y: 0, width: 10, height: 10)).isEmpty,
            "tiny stamp empty")
        check(
            SettingsLanguageScenery.StampGeometry.perforatedStampPath(in: CGRect(x: CGFloat.nan, y: 0, width: 120, height: 80)).isEmpty,
            "nan stamp empty")
        let stampRect = CGRect(x: 0, y: 0, width: 120, height: 80)
        let stampPath = SettingsLanguageScenery.StampGeometry.perforatedStampPath(in: stampRect)
        check(!stampPath.isEmpty, "stamp path non-empty")
        check(!stampPath.contains(CGPoint(x: 2.6, y: 0.2), using: .evenOdd), "stamp border notch carved")
        check(stampPath.contains(CGPoint(x: stampRect.midX, y: stampRect.midY), using: .evenOdd), "stamp interior solid")
        let entryTilt = SettingsLanguageScenery.StampGeometry.stampTiltRadians(at: 0)
        let settledTilt = SettingsLanguageScenery.StampGeometry.stampTiltRadians(at: 1.5)
        check(abs(entryTilt - SettingsLanguageScenery.StampGeometry.entryTiltRadians) < 0.001, "stamp entry tilt")
        check(abs(settledTilt - SettingsLanguageScenery.StampGeometry.restingTiltRadians) < 0.002, "stamp settled tilt")
        check(
            SettingsLanguageScenery.StampGeometry.stampTiltRadians(at: 0, reduceMotion: true)
                == SettingsLanguageScenery.StampGeometry.restingTiltRadians,
            "stamp tilt reduced"
        )
        check(SettingsLanguageScenery.StampGeometry.sheenProgress(at: 0.1) == 0, "sheen starts at 0")
        let midSheen = SettingsLanguageScenery.StampGeometry.sheenProgress(at: 1.4)
        check(midSheen > 0.4 && midSheen < 0.6, "sheen mid sweep")
        check(SettingsLanguageScenery.StampGeometry.sheenProgress(at: 2.8) == 1, "sheen ends at 1")
        check(SettingsLanguageScenery.StampGeometry.sheenProgress(at: 0.1, reduceMotion: true) == 0.5, "sheen reduced start")
        check(SettingsLanguageScenery.StampGeometry.sheenProgress(at: 2.8, reduceMotion: true) == 0.5, "sheen reduced end")

        // 4. Transit fitting and physics (ground anchoring vs airborne paths).
        let card = CGSize(width: 420, height: 110)
        let trainSize = SettingsLanguageScenery.TransitMotion.fittedSize(
            imageSize: CGSize(width: 640, height: 87), in: card, kind: .rail)
        check(trainSize.width <= 150 && trainSize.height > 15, "bullet train fit caps")
        let balloonSize = SettingsLanguageScenery.TransitMotion.fittedSize(
            imageSize: CGSize(width: 303, height: 480), in: card, kind: .balloon)
        check(balloonSize.height >= 45 && balloonSize.width <= 52, "balloon fit caps")
        check(SettingsLanguageScenery.TransitMotion.fittedSize(imageSize: .zero, in: card, kind: .road) == .zero, "zero image fit")
        check(
            SettingsLanguageScenery.TransitMotion.fittedSize(
                imageSize: CGSize(width: CGFloat.nan, height: 100), in: card, kind: .sea) == .zero,
            "nan image fit"
        )
        let railEarly = SettingsLanguageScenery.TransitMotion.sample(in: card, elapsed: 0.4, kind: .rail, drawSize: trainSize)
        let railMid = SettingsLanguageScenery.TransitMotion.sample(in: card, elapsed: 1.6, kind: .rail, drawSize: trainSize)
        let railFrozen = SettingsLanguageScenery.TransitMotion.sample(
            in: card, elapsed: 0.4, kind: .rail, drawSize: trainSize, reduceMotion: true)
        check(railEarly.center.y == railMid.center.y && railEarly.rotationRadians == 0 && railMid.rotationRadians == 0, "rail level track")
        check(abs((railEarly.center.y + trainSize.height / 2) - card.height) <= 1.5, "rail grounded")
        check(abs((railFrozen.center.y + trainSize.height / 2) - card.height) <= 1.5, "rail grounded reduced")
        let roadSize = SettingsLanguageScenery.TransitMotion.fittedSize(imageSize: CGSize(width: 300, height: 180), in: card, kind: .road)
        let roadMid = SettingsLanguageScenery.TransitMotion.sample(in: card, elapsed: 1.2, kind: .road, drawSize: roadSize)
        let roadFrozen = SettingsLanguageScenery.TransitMotion.sample(
            in: card, elapsed: 1.2, kind: .road, drawSize: roadSize, reduceMotion: true)
        check(abs((roadMid.center.y + roadSize.height / 2) - card.height) <= 1.5, "road grounded")
        check(abs((roadFrozen.center.y + roadSize.height / 2) - card.height) <= 1.5, "road grounded reduced")
        let planeEarly = SettingsLanguageScenery.TransitMotion.sample(in: card, elapsed: 0.25, kind: .airplane)
        let planeMid = SettingsLanguageScenery.TransitMotion.sample(in: card, elapsed: 1.6, kind: .airplane)
        let planeLate = SettingsLanguageScenery.TransitMotion.sample(in: card, elapsed: 2.95, kind: .airplane)
        check(planeMid.center.y < planeEarly.center.y && planeMid.center.y < card.height * 0.5, "airplane airborne arc")
        check(planeEarly.rotationRadians < 0 && planeLate.rotationRadians > 0, "airplane pitch climb/descent")
        let seaSize = SettingsLanguageScenery.TransitMotion.fittedSize(imageSize: CGSize(width: 400, height: 200), in: card, kind: .sea)
        let seaA = SettingsLanguageScenery.TransitMotion.sample(in: card, elapsed: 0.5, kind: .sea, drawSize: seaSize)
        let seaB = SettingsLanguageScenery.TransitMotion.sample(in: card, elapsed: 1.1, kind: .sea, drawSize: seaSize)
        let seaFrozen = SettingsLanguageScenery.TransitMotion.sample(
            in: card, elapsed: 0.5, kind: .sea, drawSize: seaSize, reduceMotion: true)
        check(abs(seaA.rotationRadians) <= 0.06 && seaA.center.y != seaB.center.y, "sea swell")
        check(abs((seaFrozen.center.y + seaSize.height / 2) - card.height) <= 1.5, "sea waterline reduced")
        let balloonSample = SettingsLanguageScenery.TransitMotion.sample(in: card, elapsed: 0.8, kind: .balloon, drawSize: balloonSize)
        check(abs(balloonSample.rotationRadians) <= 0.06 && balloonSample.center.y < card.height * 0.5, "balloon airborne upright")

        // 5. Pixel rendering, orientation, transit motion, and real CAGradientLayer RTL mask.
        let width = 420
        let height = 110
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

        func makeSolidImage(width: Int, height: Int, color: NSColor) -> NSImage {
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(color.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return NSImage(cgImage: ctx.makeImage()!, size: NSSize(width: width, height: height))
        }

        func makeTopBottomImage(width: Int, height: Int, top: NSColor, bottom: NSColor) -> NSImage {
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            // CGContext origin is bottom-left.
            ctx.setFillColor(bottom.cgColor)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))
            ctx.setFillColor(top.cgColor)
            ctx.fill(CGRect(x: 0, y: height / 2, width: width, height: height - height / 2))
            return NSImage(cgImage: ctx.makeImage()!, size: NSSize(width: width, height: height))
        }

        func renderPixels(
            _ scenery: SettingsLanguageScenery,
            elapsed: TimeInterval,
            dark: Bool,
            reduceMotion: Bool = false
        ) -> Data {
            let ctx = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            let bg = dark ? CGColor(srgbRed: 0.12, green: 0.12, blue: 0.12, alpha: 1) : CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
            ctx.setFillColor(bg)
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.translateBy(x: 0, y: CGFloat(height))
            ctx.scaleBy(x: 1, y: -1)
            scenery.drawScene(in: ctx, size: CGSize(width: width, height: height), elapsed: elapsed, dark: dark, reduceMotion: reduceMotion)
            let data = ctx.data!.assumingMemoryBound(to: UInt8.self)
            return Data(bytes: data, count: width * height * 4)
        }

        func maxDiff(_ first: Data, _ second: Data) -> Int {
            zip(first, second).map { abs(Int($0) - Int($1)) }.max() ?? 0
        }

        let sampleURL = SettingsLanguageScenery.artworkURLs(for: .simplifiedChinese)[0]
        let sampleImage = NSImage(contentsOf: sampleURL)!
        let sampleTransit = SettingsLanguageScenery.nextTransit(for: .simplifiedChinese)!
        let baseScenery = SettingsLanguageScenery(
            frame: NSRect(x: 0, y: 0, width: width, height: height),
            language: .simplifiedChinese, image: sampleImage, transit: nil)
        let transitScenery = SettingsLanguageScenery(
            frame: NSRect(x: 0, y: 0, width: width, height: height),
            language: .simplifiedChinese, image: sampleImage, transit: sampleTransit)

        for dark in [false, true] {
            let rising = renderPixels(baseScenery, elapsed: 0.25, dark: dark)
            let settled = renderPixels(baseScenery, elapsed: 1.45, dark: dark)
            let drifting = renderPixels(baseScenery, elapsed: 2.4, dark: dark)
            check(maxDiff(rising, settled) > 12, "scenery rises visibly (dark=\(dark))")
            check(maxDiff(settled, drifting) > 6, "scenery keeps ambient motion (dark=\(dark))")
            let frozenA = renderPixels(baseScenery, elapsed: 0.25, dark: dark, reduceMotion: true)
            let frozenB = renderPixels(baseScenery, elapsed: 2.4, dark: dark, reduceMotion: true)
            check(maxDiff(frozenA, frozenB) <= 1, "Reduce Motion freezes scenery (dark=\(dark))")
        }

        let withoutTransit = renderPixels(baseScenery, elapsed: 1.2, dark: true)
        let withTransit = renderPixels(transitScenery, elapsed: 1.2, dark: true)
        check(maxDiff(withoutTransit, withTransit) > 20, "transit renders visibly")
        let transitEarly = renderPixels(transitScenery, elapsed: 0.45, dark: true)
        let transitLate = renderPixels(transitScenery, elapsed: 2.4, dark: true)
        check(maxDiff(transitEarly, transitLate) > 20, "transit glides horizontally")
        let transitFrozenA = renderPixels(transitScenery, elapsed: 0.45, dark: true, reduceMotion: true)
        let transitFrozenB = renderPixels(transitScenery, elapsed: 2.4, dark: true, reduceMotion: true)
        check(maxDiff(transitFrozenA, transitFrozenB) <= 1, "Reduce Motion freezes transit")

        let arabicBase = SettingsLanguageScenery(
            frame: NSRect(x: 0, y: 0, width: width, height: height),
            language: .arabic, image: sampleImage, transit: sampleTransit)
        let ltrTransit = renderPixels(transitScenery, elapsed: 1.1, dark: true)
        let rtlTransit = renderPixels(arabicBase, elapsed: 1.1, dark: true)
        check(maxDiff(ltrTransit, rtlTransit) > 20, "RTL mirrors scenery and transit")

        // Upright orientation test: red top, blue bottom must stay red on top and blue on bottom.
        let redTopBlueBottom = makeTopBottomImage(
            width: 200, height: 100,
            top: NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1),
            bottom: NSColor(srgbRed: 0, green: 0, blue: 1, alpha: 1))
        let orientationScenery = SettingsLanguageScenery(
            frame: NSRect(x: 0, y: 0, width: width, height: height),
            language: .english, image: redTopBlueBottom, transit: nil)
        let orientationCtx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        orientationCtx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        orientationCtx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        orientationCtx.translateBy(x: 0, y: CGFloat(height))
        orientationCtx.scaleBy(x: 1, y: -1)
        orientationScenery.drawScene(
            in: orientationCtx, size: CGSize(width: width, height: height),
            elapsed: SettingsLanguageScenery.Timeline.heroElapsed, dark: false, reduceMotion: true)
        let orientationBitmap = NSBitmapImageRep(cgImage: orientationCtx.makeImage()!)
        let topSample = orientationBitmap.colorAt(x: 360, y: 25)!.usingColorSpace(.sRGB)!
        let bottomSample = orientationBitmap.colorAt(x: 360, y: 90)!.usingColorSpace(.sRGB)!
        check(topSample.redComponent > topSample.blueComponent + 0.5, "landmark top half remains red (got \(topSample))")
        check(bottomSample.blueComponent > bottomSample.redComponent + 0.5, "landmark bottom half remains blue (got \(bottomSample))")

        // Real CAGradientLayer mask + RTL test: blue landmark must appear on physical left while physical right stays clean white.
        let solidBlue = makeSolidImage(width: 400, height: 100, color: NSColor.systemBlue)
        let maskWindow = NSWindow(
            contentRect: NSRect(x: -2000, y: -2000, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        maskWindow.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        host.wantsLayer = true
        host.layer?.backgroundColor = CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)
        let rtlMaskScenery = SettingsLanguageScenery(
            frame: host.bounds, language: .arabic, image: solidBlue, transit: nil)
        host.addSubview(rtlMaskScenery)
        maskWindow.contentView = host
        maskWindow.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        CATransaction.flush()
        let maskCtx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        maskCtx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
        maskCtx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        host.layer?.render(in: maskCtx)
        let maskBitmap = NSBitmapImageRep(cgImage: maskCtx.makeImage()!)
        var leftNonWhite = 0
        for y in 50 ..< 100 {
            for x in 4 ..< 48 {
                let c = maskBitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
                if c.redComponent < 0.90 || c.greenComponent < 0.90 || c.blueComponent < 0.90 {
                    leftNonWhite += 1
                }
            }
        }
        var rightNonWhite = 0
        for y in 50 ..< 100 {
            for x in 372 ..< 416 {
                let c = maskBitmap.colorAt(x: x, y: y)!.usingColorSpace(.sRGB)!
                if c.redComponent < 0.95 || c.greenComponent < 0.95 || c.blueComponent < 0.95 {
                    rightNonWhite += 1
                }
            }
        }
        maskWindow.contentView = nil
        maskWindow.close()
        check(leftNonWhite > 500, "RTL mask reveals landmark on physical left (got \(leftNonWhite) non-white pixels)")
        check(rightNonWhite == 0, "RTL mask keeps physical right edge clean white (got \(rightNonWhite) non-white pixels)")
    }

    private static func runReleaseHeaderRegressions(
        wait: (TimeInterval) -> Void,
        check: (@autoclosure () -> Bool, String) -> Void
    ) {
        defer {
            NSWorkspace.artworkReduceMotionOverride = nil
            NSWorkspace.artworkIncreaseContrastOverride = nil
            NSApplication.artworkIsActiveOverride = nil
        }

        func findCanvas(in view: NSView) -> MTKView? {
            view.subviews.compactMap { $0 as? MTKView }.first
        }

        func waitForCanvas(in header: SettingsReleaseHeader) -> MTKView {
            let deadline = Date(timeIntervalSinceNow: 5)
            while Date() < deadline {
                if header.hasRenderer, let canvas = findCanvas(in: header) {
                    return canvas
                }
                wait(0.02)
            }
            check(false, "release header renderer timed out")
            fatalError("unreachable")
        }

        NSWorkspace.artworkReduceMotionOverride = false
        NSWorkspace.artworkIncreaseContrastOverride = false
        NSApplication.artworkIsActiveOverride = true

        // 1. Sibling collapse/expand pulling banner in/out of viewport updates canvas.isPaused without scrolling clip.
        let window = ReleaseHeaderTestWindow(
            contentRect: NSRect(x: 40, y: 120, width: 420, height: 200),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 200))
        scroll.hasVerticalScroller = true
        let document = FlippedDocumentView(frame: NSRect(x: 0, y: 0, width: 420, height: 732))
        document.translatesAutoresizingMaskIntoConstraints = false
        let spacerTop = NSView()
        spacerTop.translatesAutoresizingMaskIntoConstraints = false
        let header = SettingsReleaseHeader(title: "v9.9.9")
        header.translatesAutoresizingMaskIntoConstraints = false
        let spacerBottom = NSView()
        spacerBottom.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(spacerTop)
        document.addSubview(header)
        document.addSubview(spacerBottom)
        scroll.documentView = document
        let spacerTopHeight = spacerTop.heightAnchor.constraint(equalToConstant: 400)
        NSLayoutConstraint.activate([
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            spacerTop.topAnchor.constraint(equalTo: document.topAnchor),
            spacerTop.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            spacerTop.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            spacerTopHeight,
            header.topAnchor.constraint(equalTo: spacerTop.bottomAnchor),
            header.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            spacerBottom.topAnchor.constraint(equalTo: header.bottomAnchor),
            spacerBottom.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            spacerBottom.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            spacerBottom.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            spacerBottom.heightAnchor.constraint(equalToConstant: 200),
        ])
        window.contentView = scroll
        window.orderBack(nil)
        scroll.layoutSubtreeIfNeeded()
        let canvas = waitForCanvas(in: header)
        wait(0.1)
        let clipOriginBefore = scroll.contentView.bounds.origin
        check(
            header.visibleRect.intersection(header.bounds).isEmpty && canvas.isPaused,
            "offscreen banner starts paused (doc=\(document.frame) clip=\(scroll.contentView.bounds) header=\(header.frame) vis=\(header.visibleRect) paused=\(canvas.isPaused))"
        )

        spacerTopHeight.constant = 0
        document.layoutSubtreeIfNeeded()
        scroll.layoutSubtreeIfNeeded()
        wait(0.1)
        check(scroll.contentView.bounds.origin == clipOriginBefore, "sibling collapse must not scroll clip")
        check(
            !header.visibleRect.intersection(header.bounds).isEmpty && !canvas.isPaused,
            "sibling collapse pulling banner into viewport resumes canvas (doc=\(document.frame) clip=\(scroll.contentView.bounds) header=\(header.frame) vis=\(header.visibleRect) paused=\(canvas.isPaused))"
        )

        spacerTopHeight.constant = 400
        document.layoutSubtreeIfNeeded()
        scroll.layoutSubtreeIfNeeded()
        wait(0.1)
        check(scroll.contentView.bounds.origin == clipOriginBefore, "sibling expand must not scroll clip")
        check(
            header.visibleRect.intersection(header.bounds).isEmpty && canvas.isPaused,
            "sibling expand pushing banner out of viewport pauses canvas (doc=\(document.frame) clip=\(scroll.contentView.bounds) header=\(header.frame) vis=\(header.visibleRect) paused=\(canvas.isPaused))"
        )

        // Self-heal if an offscreen MTKView invokes draw(in:) directly.
        canvas.isPaused = false
        header.draw(in: canvas)
        check(canvas.isPaused, "draw(in:) on offscreen banner must self-heal and pause canvas")

        spacerTopHeight.constant = 0
        document.layoutSubtreeIfNeeded()
        scroll.layoutSubtreeIfNeeded()
        wait(0.1)
        check(!canvas.isPaused, "visible active banner animates before Reduce Motion check")

        // 2. Reduce Motion static frame signature caching avoids re-running shader on scroll and avoids double-draw on resize.
        SettingsReleaseHeader.artworkDrawCount = 0
        NSWorkspace.artworkReduceMotionOverride = true
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
        let drawsRightAfterPost = SettingsReleaseHeader.artworkDrawCount
        check(drawsRightAfterPost == 1, "entering Reduce Motion synchronously renders one static frame (got \(drawsRightAfterPost))")
        wait(0.1)
        check(canvas.isPaused, "Reduce Motion pauses canvas")
        // Snapshot after draining any in-flight display tick queued before pausing.
        let drawsAfterReduce = SettingsReleaseHeader.artworkDrawCount

        for step in 1 ... 20 {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(step)))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        wait(0.05)
        check(
            SettingsReleaseHeader.artworkDrawCount == drawsAfterReduce,
            "scrolling 20 steps under Reduce Motion must not redraw (before=\(drawsAfterReduce), after=\(SettingsReleaseHeader.artworkDrawCount))"
        )

        let nextAppearance: NSAppearance.Name =
            header.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .aqua : .darkAqua
        header.appearance = NSAppearance(named: nextAppearance)
        wait(0.05)
        check(
            SettingsReleaseHeader.artworkDrawCount == drawsAfterReduce + 1,
            "appearance change under Reduce Motion redraws once (got \(SettingsReleaseHeader.artworkDrawCount - drawsAfterReduce))"
        )

        NSWorkspace.artworkIncreaseContrastOverride = true
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
        wait(0.05)
        check(
            SettingsReleaseHeader.artworkDrawCount == drawsAfterReduce + 2,
            "contrast change under Reduce Motion redraws once (got \(SettingsReleaseHeader.artworkDrawCount - drawsAfterReduce))"
        )

        window.setContentSize(NSSize(width: 520, height: 200))
        scroll.layoutSubtreeIfNeeded()
        wait(0.1)
        check(
            SettingsReleaseHeader.artworkDrawCount == drawsAfterReduce + 3,
            "resize under Reduce Motion redraws once without double-drawing (got \(SettingsReleaseHeader.artworkDrawCount - drawsAfterReduce))"
        )

        // 3. Key-window / app-active pause and resume, plus initial static frame on an unfocused window.
        NSWorkspace.artworkReduceMotionOverride = false
        NSWorkspace.artworkIncreaseContrastOverride = false
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
        wait(0.05)
        check(!canvas.isPaused, "restoring normal motion resumes active key window")

        window.mockKeyWindow = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        wait(0.05)
        check(canvas.isPaused, "window resignKey pauses banner canvas")

        window.mockKeyWindow = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        wait(0.05)
        check(!canvas.isPaused, "window becomeKey resumes banner canvas")

        NSApplication.artworkIsActiveOverride = false
        NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        wait(0.05)
        check(canvas.isPaused, "app resignActive pauses banner canvas")

        NSApplication.artworkIsActiveOverride = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        wait(0.05)
        check(!canvas.isPaused, "app becomeActive resumes banner canvas")

        window.contentView = nil
        window.close()

        SettingsReleaseHeader.artworkDrawCount = 0
        let unfocusedWindow = ReleaseHeaderTestWindow(
            contentRect: NSRect(x: 40, y: 120, width: 420, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        unfocusedWindow.isReleasedWhenClosed = false
        unfocusedWindow.mockKeyWindow = false
        let unfocusedHeader = SettingsReleaseHeader(title: "v8.8.8")
        unfocusedWindow.contentView = unfocusedHeader
        unfocusedWindow.orderBack(nil)
        unfocusedHeader.layoutSubtreeIfNeeded()
        let unfocusedCanvas = waitForCanvas(in: unfocusedHeader)
        wait(0.1)
        check(unfocusedCanvas.isPaused, "unfocused banner starts paused")
        check(SettingsReleaseHeader.artworkDrawCount >= 1, "unfocused banner renders at least one initial static frame")
        unfocusedWindow.contentView = nil
        unfocusedWindow.close()
    }
}
