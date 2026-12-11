"""Exercise live settings-page transitions, including interrupted navigation."""

from pathlib import Path
import json
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]

FIXTURE = r'''
import AppKit
import Combine
import ObjectiveC
import QuartzCore

final class AppSettings: ObservableObject { static let shared = AppSettings() }
enum SettingsMetrics {
    static let paneInset: CGFloat = 26
    static let groupSpacing: CGFloat = 22
}
class SettingsGroup: NSView { var headerTitle: String? }
class SettingsRow: NSView {}
class SettingsSliderRow: NSView {}
class SettingsCustomRow: NSView {}
class SettingsButtonRow: NSView {}
class SettingsStackRow: NSView {}
enum SettingsCategory: String, CaseIterable {
    case general, shortcuts, appearance, permissions, terminal, editor, browser, automation, recommendations, updates
    var title: String { rawValue }
    func makePane() -> SettingsPaneViewController { FixturePane() }
}
struct SettingsSearchResult {
    let category: SettingsCategory
    let title: String
    let section: String?
    let rowIdentifier: String? = nil
}
final class FixturePane: SettingsPaneViewController {
    override func makeGroups() -> [NSView] {
        let row = SettingsGroup()
        row.heightAnchor.constraint(equalToConstant: 1200).isActive = true
        return [row]
    }
}

final class EdgeProbeDocument: NSView {
    override var isFlipped: Bool { true }
}

extension NSWorkspace {
    @objc func navigationProbeReduceMotion() -> Bool {
        ProcessInfo.processInfo.arguments.contains("--reduce-motion")
    }
}

@main struct NavigationProbe {
    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        method_exchangeImplementations(
            class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion))!,
            class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.navigationProbeReduceMotion))!
        )
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let edgeHost = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 220))
        edgeHost.wantsLayer = true
        edgeHost.layer!.backgroundColor = NSColor.white.cgColor
        let edgeScroll = SettingsScrollView(frame: NSRect(x: 0, y: 20, width: 240, height: 180))
        edgeScroll.drawsBackground = false
        edgeScroll.contentView.drawsBackground = false
        edgeScroll.hasVerticalScroller = true
        edgeScroll.autohidesScrollers = false
        edgeScroll.scrollerStyle = .overlay
        let edgeDocument = EdgeProbeDocument(frame: NSRect(x: 0, y: 0, width: 240, height: 1000))
        edgeDocument.wantsLayer = true
        edgeDocument.layer!.backgroundColor = NSColor.black.cgColor
        edgeScroll.documentView = edgeDocument
        edgeHost.addSubview(edgeScroll)
        let edgeWindow = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 240, height: 220),
            styleMask: [.borderless], backing: .buffered, defer: false)
        edgeWindow.contentView = edgeHost
        edgeWindow.orderFront(nil)
        edgeHost.layoutSubtreeIfNeeded()
        edgeScroll.tile()
        edgeWindow.displayIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        func edgePixels(offset: CGFloat) -> (top: CGFloat, center: CGFloat, bottom: CGFloat) {
            edgeScroll.contentView.scroll(to: NSPoint(x: 0, y: offset))
            edgeScroll.reflectScrolledClipView(edgeScroll.contentView)
            CATransaction.flush()
            let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 220, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)!
            let context = NSGraphicsContext(bitmapImageRep: bitmap)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            edgeHost.layer!.render(in: context.cgContext)
            NSGraphicsContext.restoreGraphicsState()
            func gray(_ row: Int) -> CGFloat {
                bitmap.colorAt(x: 120, y: row)!.usingColorSpace(.deviceRGB)!.redComponent
            }
            return (gray(21), gray(100), gray(199))
        }

        let topEdge = edgePixels(offset: 0)
        precondition(topEdge.top < 0.05 && topEdge.bottom > 0.90,
                     "The top endpoint must keep content visible and fade the physical bottom")
        let middleEdge = edgePixels(offset: 300)
        precondition(middleEdge.top > 0.90 && middleEdge.bottom > 0.90 && middleEdge.center < 0.05,
                     "The middle viewport must fade both physical edges and keep its center visible")
        let finalEdge = edgePixels(offset: edgeDocument.frame.maxY - edgeScroll.contentView.bounds.height)
        precondition(finalEdge.top > 0.90 && finalEdge.bottom < 0.05,
                     "The bottom endpoint must fade the physical top and keep its content visible")
        edgeWindow.orderOut(nil)

        let transitionLayer = CALayer()
        transitionLayer.bounds = NSRect(x: 0, y: 0, width: 500, height: 1200)
        transitionLayer.anchorPoint = .zero
        for direction: CGFloat in [1, -1] {
            for exiting in [false, true] {
                let animation = SettingsNavigationMotion.paneTransition(direction: direction, exiting: exiting, in: transitionLayer)
                let motions = animation.animations!.compactMap { $0 as? CASpringAnimation }
                precondition(Set(motions.compactMap(\.keyPath)) == [
                    "transform", "opacity", "filters.CIGaussianBlur.inputRadius",
                ], "Pages must match the reference's translation, scale, opacity, and blur")
                precondition(motions.allSatisfy { abs($0.perceptualDuration - 0.28) < 0.001 && $0.bounce == 0 },
                             "Page motion must use the 0.28-second smooth spring")
                let transform = motions.first { $0.keyPath == "transform" }!
                let from = (transform.fromValue as! NSValue).caTransform3DValue
                let to = (transform.toValue as! NSValue).caTransform3DValue
                precondition(abs(from.m41 - (exiting ? 0 : 26 * direction + 2.5)) < 0.001)
                precondition(abs(to.m41 - (exiting ? -10 * direction : 0)) < 0.001,
                             "Incoming and outgoing pages must use the reference's asymmetric travel")
                precondition(abs(from.m11 - (exiting ? 1 : 0.99)) < 0.001 && abs(to.m11 - 1) < 0.001)
                precondition(abs(from.m42 - (exiting ? 0 : 6)) < 0.001 && abs(to.m42) < 0.001,
                             "Pages must scale around their centers without changing AppKit's layer anchors")
                let blur = motions.first { $0.keyPath == "filters.CIGaussianBlur.inputRadius" }!
                precondition(abs((blur.fromValue as! NSNumber).doubleValue - (exiting ? 0 : 3.5)) < 0.001)
                precondition(abs((blur.toValue as! NSNumber).doubleValue - (exiting ? 2 : 0)) < 0.001)
            }
        }
        let controller = SettingsContentViewController()
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 500),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 700, height: 500))
        window.orderFront(nil)
        controller.show(.general)
        controller.view.layoutSubtreeIfNeeded()
        let first = controller.visiblePane!
        let scroll = first.view as! SettingsScrollView
        let document = scroll.documentView!
        let firstContent = first.transitionViews[1]
        let firstLayer = firstContent.layer!
        let firstTitleLayer = first.transitionViews[0].layer!
        let firstTitle = document.subviews.compactMap { $0 as? NSTextField }.first!
        let firstContentFrame = firstContent.frame
        precondition(!scroll.drawsBackground && !scroll.contentView.drawsBackground,
                     "The page must not animate an opaque scroll/clip background")
        precondition(controller.view is SettingsPaneViewportView,
                     "The viewport must retain a stationary background")

        scroll.contentView.scroll(to: NSPoint(x: 0, y: 280))
        scroll.reflectScrolledClipView(scroll.contentView)
        if !reduceMotion {
            controller.show(.appearance, animated: true, direction: 1)
            RunLoop.main.run(until: Date().addingTimeInterval(0.04))
            let returningState = SettingsNavigationMotion.paneState(of: firstLayer)
            let returningTitleState = SettingsNavigationMotion.paneState(of: firstTitleLayer)
            let returningTransform = firstLayer.presentation()!.transform
            let returningTitleTransform = firstTitleLayer.presentation()!.transform
            precondition(returningState.opacity > 0.05, "The return must interrupt a visible outgoing page")
            precondition(returningTitleState.opacity > 0.05, "The return must interrupt the outgoing title")
            controller.show(.general, animated: true, direction: -1)
            let returnMotion = firstLayer.animation(forKey: "settingsPaneEntry") as! CAAnimationGroup
            let returnSprings = returnMotion.animations!.compactMap { $0 as? CASpringAnimation }
            let returnTransform = returnSprings.first { $0.keyPath == "transform" }!
            let returnOpacity = returnSprings.first { $0.keyPath == "opacity" }!
            let returnTransformValue = (returnTransform.fromValue as! NSValue).caTransform3DValue
            let returnOpacityValue = (returnOpacity.fromValue as! NSNumber).floatValue
            precondition(abs(returningTransform.m41 - returnTransformValue.m41) < 2,
                         "Returning to an outgoing page must resume its visible position")
            precondition(abs(returningTransform.m11 - returnTransformValue.m11) < 0.001,
                         "Returning to an outgoing page must resume its visible scale")
            precondition(abs(returningState.opacity - returnOpacityValue) < 0.05,
                         "Returning to an outgoing page must resume its visible opacity")
            let returnBlur = returnSprings.first { $0.keyPath == "filters.CIGaussianBlur.inputRadius" }!
            precondition(abs(returningState.blurRadius - (returnBlur.fromValue as! NSNumber).doubleValue) < 0.1,
                         "Returning to an outgoing page must resume its visible blur")
            let returnTitleMotion = firstTitleLayer.animation(forKey: "settingsPaneEntry") as! CAAnimationGroup
            let titleTransform = returnTitleMotion.animations!.compactMap { $0 as? CASpringAnimation }
                .first { $0.keyPath == "transform" }!
            let titleOpacity = returnTitleMotion.animations!.compactMap { $0 as? CASpringAnimation }
                .first { $0.keyPath == "opacity" }!
            precondition(abs(returningTitleTransform.m41 - (titleTransform.fromValue as! NSValue).caTransform3DValue.m41) < 2)
            precondition(abs(returningTitleState.opacity - (titleOpacity.fromValue as! NSNumber).floatValue) < 0.05,
                         "Returning to an outgoing page must resume its title state")
            precondition(!firstTitle.isHidden && !first.isTransitioningOut,
                         "Returning during exit must keep the current title visible")
            RunLoop.main.run(until: Date().addingTimeInterval(SettingsNavigationMotion.paneSettlingDuration + 0.05))
        }
        controller.show(.appearance, animated: true, direction: 1)
        let incoming = controller.visiblePane!
        let incomingContent = incoming.transitionViews[1]
        let incomingLayer = incomingContent.layer!
        let incomingTitleLayer = incoming.transitionViews[0].layer!
        let incomingDocument = (incoming.view as! NSScrollView).documentView!
        let incomingTitle = incomingDocument.subviews.compactMap { $0 as? NSTextField }.first!
        precondition(incomingContent !== incomingDocument && !incomingTitle.isDescendant(of: incomingContent),
                     "The title and groups must have separate transition layers")
        precondition(!firstTitle.isHidden && !incomingTitle.isHidden && incomingTitle.stringValue == "appearance",
                     "Incoming and outgoing titles must remain visible during their transitions")
        precondition(first.isTransitioningOut == !reduceMotion && scroll.isTransitioningOut == !reduceMotion,
                     "Outgoing panes must disable scroll effects without hiding the title")
        precondition(firstContent.frame == firstContentFrame,
                     "Page motion must preserve the setting group layout")
        precondition(incoming.view.layer?.animation(forKey: "settingsPaneEntry") == nil,
                     "Scroll chrome must stay stationary")
        precondition((incomingLayer.animation(forKey: "settingsPaneEntry") != nil) == !reduceMotion,
                     "Page motion must respect Reduce Motion")
        precondition((incomingTitleLayer.animation(forKey: "settingsPaneEntry") != nil) == !reduceMotion,
                     "The title and setting groups must transition together")
        precondition(firstLayer.opacity == (reduceMotion ? 1 : 0),
                     "An exiting page must fade out or detach immediately with Reduce Motion")
        if !reduceMotion { RunLoop.main.run(until: Date().addingTimeInterval(0.10)) }
        let before = SettingsNavigationMotion.paneState(of: incomingLayer)
        let beforeTitle = SettingsNavigationMotion.paneState(of: incomingTitleLayer)
        let beforeTransform = (incomingLayer.presentation() ?? incomingLayer).transform
        let beforeTitleTransform = (incomingTitleLayer.presentation() ?? incomingTitleLayer).transform
        if !reduceMotion {
            precondition(before.scale > 0.99 && before.scale < 1 && before.blurRadius > 0.05 && before.blurRadius < 3.5,
                         "The native presentation layer must actually interpolate scale and blur")
            precondition(abs(before.scale - beforeTitle.scale) < 0.001 && abs(before.blurRadius - beforeTitle.blurRadius) < 0.1,
                         "The title and groups must share the same transition clock")
        }
        let clipLayer = (incoming.view as! NSScrollView).contentView.layer!
        precondition(clipLayer.filters?.isEmpty != false,
                     "Page navigation must leave long scrolled content sharp")
        controller.show(.terminal, animated: true, direction: 1)
        let finalDocument = (controller.visiblePane!.view as! NSScrollView).documentView!
        let finalTitle = finalDocument.subviews.compactMap { $0 as? NSTextField }.first!
        precondition(!incomingTitle.isHidden && !finalTitle.isHidden && finalTitle.stringValue == "terminal",
                     "Rapid navigation must retain both page titles through the transition")
        let exitOffset: CGFloat
        if reduceMotion {
            exitOffset = beforeTransform.m41
            precondition(controller.children.count == 1 && incoming.view.superview == nil && first.view.superview == nil,
                         "Reduce Motion must mount only the final page without retaining outgoing pages")
            precondition(incomingLayer.animationKeys()?.isEmpty != false && incomingLayer.opacity == 1,
                         "Reduce Motion must leave cached pages reset without transition animations")
        } else {
            let interrupted = incomingLayer.animation(forKey: "settingsPaneExit") as! CAAnimationGroup
            let transform = interrupted.animations!.compactMap { $0 as? CABasicAnimation }
                .first { $0.keyPath == "transform" }!
            let exitTransform = (transform.fromValue as! NSValue).caTransform3DValue
            exitOffset = exitTransform.m41
            precondition(abs(beforeTransform.m41 - exitOffset) < 3,
                         "Interrupted navigation must continue from the presented page position")
            precondition(abs(beforeTransform.m11 - exitTransform.m11) < 0.001,
                         "Interrupted navigation must continue from the presented page scale")
            let exitBlur = interrupted.animations!.compactMap { $0 as? CABasicAnimation }
                .first { $0.keyPath == "filters.CIGaussianBlur.inputRadius" }!
            precondition(abs(before.blurRadius - (exitBlur.fromValue as! NSNumber).doubleValue) < 0.1,
                         "Interrupted navigation must continue from the presented page blur")
            let titleExit = incomingTitleLayer.animation(forKey: "settingsPaneExit") as! CAAnimationGroup
            let titleExitTransform = titleExit.animations!.compactMap { $0 as? CABasicAnimation }
                .first { $0.keyPath == "transform" }!
            precondition(abs(beforeTitleTransform.m41 - (titleExitTransform.fromValue as! NSValue).caTransform3DValue.m41) < 3,
                         "The title exit must continue from its presented position")
            precondition(incomingLayer.opacity == 0,
                         "Exit completion must not briefly expose the cached page")
            RunLoop.main.run(until: Date().addingTimeInterval(0.29))
            precondition((incomingLayer.presentation()?.opacity ?? incomingLayer.opacity) < 0.01,
                         "An outgoing page must not flash back after the 0.28-second animation")
            RunLoop.main.run(until: Date().addingTimeInterval(SettingsNavigationMotion.paneSettlingDuration))
        }
        precondition(controller.children.count == 1, "Only the final page may remain mounted")
        precondition(!incoming.isTransitioningOut && !incomingTitle.isHidden,
                     "Detached cached panes must restore their title state")
        precondition(controller.visiblePane!.transitionViews.allSatisfy { $0.layer?.animationKeys()?.isEmpty != false })
        precondition(controller.visiblePane!.transitionViews.allSatisfy { $0.layer?.filters?.isEmpty != false },
                     "Settled title and content layers must not retain blur filters")
        precondition((incoming.view as! NSScrollView).contentView.layer!.filters?.isEmpty != false,
                     "Detached cached panes must not retain filters")
        precondition((controller.visiblePane!.view as! NSScrollView).contentView.layer!.filters?.isEmpty != false,
                     "The settled page must stay sharp")
        controller.show(.general, animated: true, direction: -1)
        precondition(controller.visiblePane === first && !firstTitle.isHidden && !first.isTransitioningOut,
                     "Returning to a cached pane must restore its title immediately")
        if !reduceMotion {
            RunLoop.main.run(until: Date().addingTimeInterval(SettingsNavigationMotion.paneSettlingDuration + 0.05))
        }
        let restored = controller.visiblePane!.view as! NSScrollView
        precondition(abs(restored.contentView.bounds.minY - 280) < 1, "Navigation must preserve each page's scroll offset")
        controller.showSearchPrompt(hasResults: true)
        precondition(controller.children.isEmpty, "Search must remove transitioning pages")
        controller.show(.shortcuts)
        precondition(controller.children.count == 1)
        let order = SettingsSidebarSection.allCases.flatMap(\.categories)
        precondition(SettingsNavigationMotion.direction(from: SettingsCategory.appearance, to: .shortcuts, order: order) == 1)
        precondition(SettingsNavigationMotion.direction(from: SettingsCategory.permissions, to: .terminal, order: order) == -1)
        let selection = SettingsSidebarSelectionView(frame: NSRect(x: 12, y: 25, width: 200, height: 38))
        controller.view.addSubview(selection)
        selection.displayIfNeeded()
        selection.setFrame(NSRect(x: 12, y: 105, width: 200, height: 38), animated: true)
        let finalFrame = NSRect(x: 12, y: 65, width: 200, height: 38)
        if reduceMotion {
            precondition(selection.layer!.animationKeys()?.isEmpty != false && selection.frame.minY == 105,
                         "Reduce Motion must set the final selection frame immediately")
            selection.setFrame(finalFrame, animated: true)
        } else {
            let selectionMotion = selection.layer!.animation(forKey: "settings.selection.frame") as! CAAnimationGroup
            let springs = selectionMotion.animations!.compactMap { $0 as? CASpringAnimation }
            precondition(springs.count == 2 && springs.allSatisfy {
                abs($0.perceptualDuration - 0.26) < 0.001 && abs($0.bounce - 0.23) < 0.001
            }, "Selection must use the shared snappy spring with extra bounce")
            let positionMotion = springs.first { $0.keyPath == "position" }!
            let position = (positionMotion.fromValue as! NSValue).pointValue
            let anchor = selection.layer!.anchorPoint
            precondition(abs(position.x - (12 + 200 * anchor.x)) < 0.1)
            precondition(abs(position.y - (25 + 38 * anchor.y)) < 0.1,
                         "Selection movement must use the layer anchor instead of assuming its center")
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            let selectionFrame = selection.layer!.presentation()!.frame
            precondition(abs(selectionFrame.minX - 12) < 0.1 && abs(selectionFrame.width - 200) < 0.1,
                         "Selection must retain the row's horizontal inset and width")
            selection.setFrame(finalFrame, animated: true)
            let interruptedSelection = selection.layer!.animation(forKey: "settings.selection.frame") as! CAAnimationGroup
            let interruptedPosition = interruptedSelection.animations!.compactMap { $0 as? CASpringAnimation }
                .first { $0.keyPath == "position" }!
            let continuedPosition = (interruptedPosition.fromValue as! NSValue).pointValue
            precondition(abs(continuedPosition.y - (selectionFrame.minY + selectionFrame.height * anchor.y)) < 3,
                         "Rapid selection changes must continue from the visible selection")
        }
        selection.setFrame(finalFrame, animated: false)
        precondition(selection.layer!.animationKeys()?.isEmpty != false && selection.frame == finalFrame,
                     "Immediate selection must cancel a spring even when the target frame is unchanged")
        let result: [String: Any] = [
            "interruptedOffset": Double(beforeTransform.m41), "exitOffset": Double(exitOffset),
            "restoredOffset": Double(restored.contentView.bounds.minY), "mountedPanes": controller.children.count,
            "reduceMotion": reduceMotion,
        ]
        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: result))
        window.orderOut(nil)
    }
}
'''


class SettingsNavigationMotionTests(unittest.TestCase):
    def test_interrupted_navigation_keeps_viewport_and_page_state(self):
        source = ROOT / "mac/zshell/Settings"
        controller = (source / "SettingsWindowController.swift").read_text()
        controller = controller[controller.index("private final class SettingsContentViewController:"):]
        controller = controller.replace("private final class SettingsContentViewController:", "final class SettingsContentViewController:", 1)
        sidebar = (source / "SettingsSidebar.swift").read_text()
        sidebar = sidebar[sidebar.index("private enum SettingsSidebarSection:"):sidebar.index("private final class SettingsSidebarDocumentView:")]
        sidebar = sidebar.replace("private enum SettingsSidebarSection:", "enum SettingsSidebarSection:", 1)
        selection = (source / "SettingsSidebar.swift").read_text()
        selection = selection[selection.index("private final class SettingsSidebarSelectionView:"):selection.index("/// A full-width category or search result.")]
        selection = selection.replace("private final class SettingsSidebarSelectionView:", "final class SettingsSidebarSelectionView:", 1)
        with tempfile.TemporaryDirectory(prefix="zshell-navigation-motion-") as directory:
            root = Path(directory)
            fixture = root / "Fixture.swift"
            fixture.write_text(FIXTURE + controller + sidebar + selection)
            binary = root / "navigation-probe"
            subprocess.run([
                "xcrun", "swiftc", "-parse-as-library", "-default-isolation", "MainActor",
                "-module-cache-path", str(root / "modules"),
                str(source / "SettingsNavigationMotion.swift"),
                str(source / "SettingsPaneViewController.swift"), str(fixture), "-o", str(binary),
            ], check=True, capture_output=True, text=True)
            for reduce_motion in [False, True]:
                with self.subTest(reduce_motion=reduce_motion):
                    arguments = [str(binary)] + (["--reduce-motion"] if reduce_motion else [])
                    process = subprocess.run(arguments, capture_output=True, text=True, timeout=15)
                    self.assertEqual(process.returncode, 0, process.stderr)
                    result = json.loads(process.stdout)
                    self.assertLess(abs(result["interruptedOffset"] - result["exitOffset"]), 3)
                    self.assertAlmostEqual(result["restoredOffset"], 280, delta=1)
                    self.assertEqual(result["mountedPanes"], 1)
                    self.assertEqual(result["reduceMotion"], reduce_motion)


if __name__ == "__main__":
    unittest.main()
