import AppKit
import MetalKit
import ObjectiveC
@testable import zshell

extension NSWorkspace {
    @objc func artworkReduceMotion() -> Bool { CommandLine.arguments[1] == "reduced" }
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
        print("Settings artwork: \(CommandLine.arguments[1]) passed")
    }
}
