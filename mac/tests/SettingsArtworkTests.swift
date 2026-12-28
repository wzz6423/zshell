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
    override class func canInit(with request: URLRequest) -> Bool { request.url?.lastPathComponent == "CHANGELOG.md" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        let versions = ["v99.0.0"] + (1 ... 8).map { "1.0.\($0)" }
        let text = versions.map { "## [\($0)]\n- Release \($0)\n- Another note\n" }.joined()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8))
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
        for language in AppLanguage.allCases where language != .system {
            let first = SettingsLanguageScenery.nextArtwork(for: language)
            let second = SettingsLanguageScenery.nextArtwork(for: language)
            check(first != nil && second != nil && first != second, "missing or repeated \(language) landmark")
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
            check((layer?.animation(forKey: "settings.language.morph") == nil) == reduced, "text motion")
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
        let canvas = all(MTKView.self).first
        if MTLCreateSystemDefaultDevice() != nil {
            check(canvas != nil && header.hasRenderer && canvas?.isPaused == true, "Metal pipeline and offscreen pause")
        }
        let next = all(SettingsActionButton.self).first { $0.title == "Next" }!
        next.performClick(nil)
        wait(0.3)
        check(all(SettingsReleaseHeader.self).first === header, "paging must preserve the banner")
        check(all(NSTextField.self).contains { $0.stringValue.contains("Release 1.0.8") }, "second page")
        updater.performUpdateAction()
        wait(0.25)
        check(updater.phase == .downloading && all(SettingsReleaseHeader.self).first === header, "download progress")
        window.orderOut(nil)
        wait(0.2)
        updater.cancelUpdate()
        wait(0.15)
        check(all(SettingsReleaseHeader.self).isEmpty, "clear banner when update goes away")
        runSceneryRegressions(reduced: reduced, wait: wait, check: check)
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
