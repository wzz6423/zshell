"""Verify unified midpoint scrollbars across AppKit, terminal, tab strip, and diff CSS.

Run: python3 -B mac/tests/test_unified_scrollbars.py
The offscreen fixture never sends input to the user's desktop.
"""

from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
ZSHELL_DIR = ROOT / "mac/zshell"
DIFF_TEMPLATE = ROOT / "mac/Vendor/PierreDiffsSwift/Sources/PierreDiffsSwift/WebView/DiffHTMLTemplate.swift"


def check_source_coverage():
    failures = []
    checks = 0

    def check(condition, message):
        nonlocal checks
        checks += 1
        print(f"{'PASS' if condition else 'FAIL'} {message}")
        if not condition:
            failures.append(message)

    # Every file instantiating NSScrollView( or NSTextView.scrollableTextView()
    # must opt into ThinScroller (via useThinScrollers or ThinScroller).
    excluded = {"AppKitSessionTabsView.swift"}
    for path in sorted(ZSHELL_DIR.rglob("*.swift")):
        rel = path.relative_to(ZSHELL_DIR).as_posix()
        text = path.read_text()
        if rel in excluded:
            check(
                "ThinScroller.activeThickness" in text and "ThinScroller.restingThickness" in text,
                f"{rel} styles SessionStripOverlayScroller with ThinScroller midpoint metrics",
            )
            continue
        if "NSScrollView(" in text or "NSTextView.scrollableTextView()" in text:
            uses_shared = any(
                token in text
                for token in (
                    "useThinScrollers(",
                    "ThinScroller.installInSubtree(",
                )
            )
            check(uses_shared, f"{rel} installs ThinScroller for its scroll view(s)")

    command_palette = (ZSHELL_DIR / "CommandPaletteView.swift").read_text()
    check(
        "scrollView.useThinScrollers(" in command_palette,
        "CommandPaletteView installs ThinScroller on its SwiftUI ScrollView",
    )
    content_view = (ZSHELL_DIR / "ContentView.swift").read_text()
    check(
        "ThinScroller.installInSubtree(of: hostingController.view)" in content_view,
        "ContentView installs ThinScroller in the branch picker popover",
    )

    css = DIFF_TEMPLATE.read_text()
    for snippet in (
        "width: 10px;",
        "height: 10px;",
        "border-left-width: 3.5px;",
        "border-top-width: 3.5px;",
        "border-left-width: 2px;",
        "border-top-width: 2px;",
        "rgba(0, 0, 0, 0.33)",
        "rgba(0, 0, 0, 0.44)",
        "rgba(255, 255, 255, 0.33)",
        "rgba(255, 255, 255, 0.44)",
    ):
        check(snippet in css, f"DiffHTMLTemplate.swift includes {snippet}")

    return checks, failures


FIXTURE = r'''
import AppKit

private final class TrackingAreaEvent: NSEvent {
    private let base: NSEvent
    private let mockTrackingArea: NSTrackingArea?

    init(wrapping base: NSEvent, trackingArea: NSTrackingArea?) {
        self.base = base
        self.mockTrackingArea = trackingArea
        super.init()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var type: NSEvent.EventType { base.type }
    override var locationInWindow: NSPoint { base.locationInWindow }
    override var modifierFlags: NSEvent.ModifierFlags { base.modifierFlags }
    override var timestamp: TimeInterval { base.timestamp }
    override var windowNumber: Int { base.windowNumber }
    override var eventNumber: Int { base.eventNumber }
    override var trackingNumber: Int { base.trackingNumber }
    override var userData: UnsafeMutableRawPointer? { base.userData }
    override var trackingArea: NSTrackingArea? { mockTrackingArea }
}

@main
struct UnifiedScrollbarProbe {
    @MainActor
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var checks = 0
        var failures = 0

        func check(_ condition: Bool, _ label: String) {
            checks += 1
            print("\(condition ? "PASS" : "FAIL") \(label)")
            if !condition { failures += 1 }
        }

        // 1. Metrics match exact midpoint between 1pt@0.28 and 6pt@0.50.
        check(ThinScroller.restingThickness == 3.5, "resting thickness is 3.5pt")
        check(ThinScroller.thickness == 3.5, "thickness alias matches restingThickness")
        check(ThinScroller.activeThickness == 5.0, "active thickness is 5.0pt")
        check(abs(ThinScroller.restingAlpha - 0.39) < 0.001, "resting alpha is 0.39")
        check(abs(ThinScroller.activeAlpha - 0.52) < 0.001, "active alpha is 0.52")
        check(ThinScroller.isCompatibleWithOverlayScrollers, "ThinScroller is overlay-compatible")

        // 2. useThinScrollers defaults to overlay and keeps explicit legacy callers intact.
        let win = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 200, height: 200),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        host.wantsLayer = true
        win.contentView = host

        let sv = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        sv.drawsBackground = false
        sv.useThinScrollers(horizontal: true)
        sv.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        host.addSubview(sv)
        win.orderFront(nil)
        host.layoutSubtreeIfNeeded()

        check(sv.scrollerStyle == .overlay, "useThinScrollers defaults to overlay scrollerStyle")
        check(sv.contentView.frame.width == sv.bounds.width, "overlay vertical scroller reserves no gutter")
        check(sv.contentView.frame.height == sv.bounds.height, "overlay horizontal scroller reserves no gutter")
        let vsc = sv.verticalScroller as! ThinScroller
        let hsc = sv.horizontalScroller as! ThinScroller
        sv.useThinScrollers(horizontal: true)
        check(sv.verticalScroller === vsc && sv.horizontalScroller === hsc, "useThinScrollers is idempotent")

        let legacyScroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 120))
        legacyScroll.useThinScrollers(horizontal: true, style: .legacy)
        legacyScroll.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 600))
        legacyScroll.layoutSubtreeIfNeeded()
        check(legacyScroll.scrollerStyle == .legacy, "explicit style: .legacy is preserved")
        check((legacyScroll.verticalScroller as? ThinScroller)?.thinKnobRect.width == 3.5, "legacy vertical thumb is 3.5pt")
        check((legacyScroll.horizontalScroller as? ThinScroller)?.thinKnobRect.height == 3.5, "legacy horizontal thumb is 3.5pt")

        func render(_ view: NSView) -> NSBitmapImageRep {
            let w = max(1, Int(view.bounds.width))
            let h = max(1, Int(view.bounds.height))
            let bmp = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            let ctx = NSGraphicsContext(bitmapImageRep: bmp)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            view.layer!.render(in: ctx.cgContext)
            NSGraphicsContext.restoreGraphicsState()
            return bmp
        }

        func paintedBounds(
            in bmp: NSBitmapImageRep, bg: CGFloat, xs: Range<Int>, ys: Range<Int>
        ) -> (cols: [Int], rows: [Int], maxDelta: CGFloat) {
            var cols = Set<Int>()
            var rows = Set<Int>()
            var maxDelta: CGFloat = 0
            for y in ys {
                for x in xs {
                    let c = bmp.colorAt(x: x, y: y)!.usingColorSpace(.deviceRGB)!
                    let delta = abs(c.redComponent - bg)
                    if delta > 0.04 {
                        cols.insert(x)
                        rows.insert(y)
                        maxDelta = max(maxDelta, delta)
                    }
                }
            }
            return (cols.sorted(), rows.sorted(), maxDelta)
        }

        for (label, appearanceName, bgColor, bgValue) in [
            ("light", NSAppearance.Name.aqua, NSColor.white, CGFloat(1.0)),
            ("dark", NSAppearance.Name.darkAqua, NSColor.black, CGFloat(0.0)),
        ] {
            win.appearance = NSAppearance(named: appearanceName)
            host.layer?.backgroundColor = bgColor.cgColor
            sv.flashScrollers()
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))

            let restingBmp = render(host)
            let vRest = paintedBounds(in: restingBmp, bg: bgValue, xs: 180..<200, ys: 140..<190)
            check(
                vRest.cols.count == 3 || vRest.cols.count == 4,
                "\(label) vertical resting width is ~3.5pt (got \(vRest.cols))"
            )
            check(
                vRest.cols.last == 196,
                "\(label) vertical thumb is inset 3pt from trailing edge (got \(vRest.cols))"
            )
            let vTrack = paintedBounds(in: restingBmp, bg: bgValue, xs: 180..<200, ys: 20..<60)
            check(vTrack.cols.isEmpty, "\(label) vertical track draws no slot background")

            let hRest = paintedBounds(in: restingBmp, bg: bgValue, xs: 10..<60, ys: 180..<200)
            check(
                hRest.rows.count == 3 || hRest.rows.count == 4,
                "\(label) horizontal resting height is ~3.5pt (got \(hRest.rows))"
            )
            check(
                hRest.rows.last == 196,
                "\(label) horizontal thumb is inset 3pt from bottom edge (got \(hRest.rows))"
            )
            let hTrack = paintedBounds(in: restingBmp, bg: bgValue, xs: 120..<170, ys: 180..<200)
            check(hTrack.rows.isEmpty, "\(label) horizontal track draws no slot background")

            let hEnter = NSEvent.enterExitEvent(
                with: .mouseEntered, location: NSPoint(x: 30, y: 8), modifierFlags: [],
                timestamp: 0, windowNumber: win.windowNumber, context: nil,
                eventNumber: 10, trackingNumber: 0, userData: nil
            )!
            hsc.mouseEntered(with: hEnter)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let hHoverBmp = render(host)
            let hHover = paintedBounds(in: hHoverBmp, bg: bgValue, xs: 10..<60, ys: 180..<200)
            check(hHover.rows.count == 5, "\(label) horizontal hover widens to 5pt (got \(hHover.rows))")
            let hExit = NSEvent.enterExitEvent(
                with: .mouseExited, location: NSPoint(x: 30, y: 80), modifierFlags: [],
                timestamp: 0, windowNumber: win.windowNumber, context: nil,
                eventNumber: 11, trackingNumber: 0, userData: nil
            )!
            hsc.mouseExited(with: hExit)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))

            let enter = NSEvent.enterExitEvent(
                with: .mouseEntered, location: NSPoint(x: 192, y: 50), modifierFlags: [],
                timestamp: 0, windowNumber: win.windowNumber, context: nil,
                eventNumber: 1, trackingNumber: 0, userData: nil
            )!
            vsc.mouseEntered(with: enter)
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let hoverBmp = render(host)
            let vHover = paintedBounds(in: hoverBmp, bg: bgValue, xs: 180..<200, ys: 140..<190)
            check(vHover.cols.count == 5, "\(label) vertical hover widens to 5pt (got \(vHover.cols))")
            check(
                vHover.maxDelta > vRest.maxDelta,
                "\(label) hover thumb has higher contrast than resting (\(vHover.maxDelta) > \(vRest.maxDelta))"
            )

            let exitEvent = NSEvent.enterExitEvent(
                with: .mouseExited, location: NSPoint(x: 100, y: 50), modifierFlags: [],
                timestamp: 0, windowNumber: win.windowNumber, context: nil,
                eventNumber: 2, trackingNumber: 0, userData: nil
            )!
            vsc.mouseExited(with: exitEvent)
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
            let afterExitBmp = render(host)
            let vExit = paintedBounds(in: afterExitBmp, bg: bgValue, xs: 180..<200, ys: 140..<190)
            check(
                vExit.cols.count == 3 || vExit.cols.count == 4,
                "\(label) mouseExited restores resting width (got \(vExit.cols))"
            )

            if label == "dark" {
                // Foreign NSTrackingArea events must not overwrite ThinScroller hover state.
                sv.flashScrollers()
                vsc.updateTrackingAreas()
                let foreignArea = NSTrackingArea(
                    rect: NSRect(x: 0, y: 0, width: 4, height: 10),
                    options: [.mouseEnteredAndExited, .activeInActiveApp],
                    owner: vsc
                )
                vsc.addTrackingArea(foreignArea)
                let hoverArea = vsc.trackingAreas.last {
                    $0 !== foreignArea
                        && $0.options.contains(.inVisibleRect)
                        && $0.options.contains(.activeInActiveApp)
                        && $0.owner === vsc
                }
                check(
                    hoverArea != nil,
                    "ThinScroller registers its own hover tracking area (areas=\(vsc.trackingAreas))"
                )

                vsc.mouseEntered(with: TrackingAreaEvent(wrapping: enter, trackingArea: foreignArea))
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                let afterForeignEnter = paintedBounds(in: render(host), bg: bgValue, xs: 180..<200, ys: 140..<190)
                check(
                    afterForeignEnter.cols.count == 3 || afterForeignEnter.cols.count == 4,
                    "foreign tracking area mouseEntered does not activate ThinScroller (got \(afterForeignEnter.cols))"
                )

                vsc.mouseEntered(with: enter)
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                let afterSyntheticEnter = paintedBounds(in: render(host), bg: bgValue, xs: 180..<200, ys: 140..<190)
                check(
                    afterSyntheticEnter.cols.count == 5,
                    "synthetic mouseEntered with nil trackingArea still activates ThinScroller (got \(afterSyntheticEnter.cols))"
                )

                vsc.mouseExited(with: TrackingAreaEvent(wrapping: exitEvent, trackingArea: foreignArea))
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                let afterForeignExit = paintedBounds(in: render(host), bg: bgValue, xs: 180..<200, ys: 140..<190)
                check(
                    afterForeignExit.cols.count == 5,
                    "foreign tracking area mouseExited does not clear ThinScroller hover (got \(afterForeignExit.cols))"
                )

                if let hoverArea {
                    vsc.mouseExited(with: TrackingAreaEvent(wrapping: exitEvent, trackingArea: hoverArea))
                } else {
                    vsc.mouseExited(with: exitEvent)
                }
                RunLoop.main.run(until: Date().addingTimeInterval(0.1))
                let afterOwnExit = paintedBounds(in: render(host), bg: bgValue, xs: 180..<200, ys: 140..<190)
                check(
                    afterOwnExit.cols.count == 3 || afterOwnExit.cols.count == 4,
                    "hover tracking area mouseExited clears ThinScroller hover (got \(afterOwnExit.cols))"
                )
                vsc.removeTrackingArea(foreignArea)

                // Hidden/faded non-layer scroller skips needsDisplay on hover mutations.
                host.addSubview(legacyScroll)
                legacyScroll.layoutSubtreeIfNeeded()
                let legacyVsc = legacyScroll.verticalScroller as! ThinScroller
                legacyVsc.isHidden = false
                legacyVsc.alphaValue = 1
                legacyVsc.displayIfNeeded()
                legacyVsc.needsDisplay = false
                legacyVsc.mouseEntered(with: enter)
                check(legacyVsc.needsDisplay, "visible ThinScroller marks needsDisplay on mouseEntered")
                legacyVsc.mouseExited(with: exitEvent)
                legacyVsc.displayIfNeeded()
                legacyVsc.alphaValue = 0
                legacyVsc.displayIfNeeded()
                legacyVsc.needsDisplay = false
                legacyVsc.mouseEntered(with: enter)
                check(!legacyVsc.needsDisplay, "faded-out ThinScroller skips needsDisplay on mouseEntered")
                legacyVsc.displayIfNeeded()
                legacyVsc.needsDisplay = false
                legacyVsc.mouseExited(with: exitEvent)
                check(!legacyVsc.needsDisplay, "faded-out ThinScroller skips needsDisplay on mouseExited")
                legacyVsc.alphaValue = 1
                legacyScroll.removeFromSuperview()

                RunLoop.main.run(until: Date().addingTimeInterval(1.8))
                let knobOpacity = vsc.layer?.sublayers?.last?.opacity ?? -1
                check(knobOpacity == 0, "overlay knob layer fades back to opacity 0 (got \(knobOpacity))")
            }
        }

        // 3. Legacy mode retains ThinScroller and draws without a track background.
        sv.scrollerStyle = .legacy
        sv.tile()
        check(sv.verticalScroller is ThinScroller, "legacy mode keeps ThinScroller")
        check(sv.horizontalScroller is ThinScroller, "legacy mode keeps horizontal ThinScroller")
        let legacyBmp = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(vsc.bounds.width), pixelsHigh: Int(vsc.bounds.height),
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        )!
        let legacyCtx = NSGraphicsContext(bitmapImageRep: legacyBmp)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = legacyCtx
        legacyCtx.cgContext.clear(vsc.bounds)
        vsc.draw(vsc.bounds)
        legacyCtx.flushGraphics()
        NSGraphicsContext.restoreGraphicsState()
        var legacyCols = Set<Int>()
        for y in 0..<Int(vsc.bounds.height) {
            for x in 0..<Int(vsc.bounds.width) {
                if legacyBmp.colorAt(x: x, y: y)!.alphaComponent > 0.05 {
                    legacyCols.insert(x)
                }
            }
        }
        check(
            legacyCols.count == 3 || legacyCols.count == 4,
            "legacy draw paints balanced ~3.5pt pill without track (got \(legacyCols.sorted()))"
        )

        // 4. OverlayScrollbarView renders 3.5pt resting / 5.0pt active thumb using ThinScroller metrics.
        let overlay = OverlayScrollbarView(frame: NSRect(x: 0, y: 0, width: 14, height: 100))
        overlay.update(position: 0, proportion: 0.5, active: true)
        func overlayColumns() -> Int {
            let bmp = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 14, pixelsHigh: 100,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            let baseCtx = NSGraphicsContext(bitmapImageRep: bmp)!
            let ctx = NSGraphicsContext(cgContext: baseCtx.cgContext, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.cgContext.clear(overlay.bounds)
            overlay.draw(overlay.bounds)
            ctx.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            return (0..<100).map { y in
                (0..<14).filter { bmp.colorAt(x: $0, y: y)!.alphaComponent > 0.05 }.count
            }.max() ?? 0
        }
        let ovRest = overlayColumns()
        check(ovRest == 3 || ovRest == 4, "OverlayScrollbarView resting width is ~3.5pt (got \(ovRest))")
        overlay.mouseEntered(with: NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: win.windowNumber, context: nil,
            eventNumber: 3, trackingNumber: 0, userData: nil
        )!)
        let ovHover = overlayColumns()
        check(ovHover == 5, "OverlayScrollbarView hover width is 5pt (got \(ovHover))")

        // 4b. OverlayScrollbarView lifecycle: detach, hide, frame move, and drag cancellation.
        func overlayBitmap(of view: OverlayScrollbarView) -> NSBitmapImageRep {
            let bmp = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 14, pixelsHigh: 100,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            let baseCtx = NSGraphicsContext(bitmapImageRep: bmp)!
            let ctx = NSGraphicsContext(cgContext: baseCtx.cgContext, flipped: true)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.cgContext.clear(view.bounds)
            // Align flipped view drawing with top-left bitmap row indices.
            ctx.cgContext.translateBy(x: 0, y: view.bounds.height)
            ctx.cgContext.scaleBy(x: 1, y: -1)
            view.draw(view.bounds)
            ctx.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            return bmp
        }
        func overlayWidth(of view: OverlayScrollbarView) -> Int {
            let bmp = overlayBitmap(of: view)
            return (0..<100).map { y in
                (0..<14).filter { bmp.colorAt(x: $0, y: y)!.alphaComponent > 0.05 }.count
            }.max() ?? 0
        }
        func overlayCenterY(of view: OverlayScrollbarView) -> CGFloat {
            let bmp = overlayBitmap(of: view)
            let rows = (0..<100).filter { y in
                (0..<14).contains { bmp.colorAt(x: $0, y: y)!.alphaComponent > 0.05 }
            }
            guard !rows.isEmpty else { return -1 }
            return CGFloat(rows.reduce(0, +)) / CGFloat(rows.count)
        }
        func ovEnterEvent(_ number: Int) -> NSEvent {
            NSEvent.enterExitEvent(
                with: .mouseEntered, location: .zero, modifierFlags: [],
                timestamp: 0, windowNumber: win.windowNumber, context: nil,
                eventNumber: number, trackingNumber: 0, userData: nil
            )!
        }
        func ovMouseDown(in view: OverlayScrollbarView, y: CGFloat) -> NSEvent {
            let location = view.convert(NSPoint(x: 7, y: y), to: nil)
            return NSEvent.mouseEvent(
                with: .leftMouseDown, location: location, modifierFlags: [],
                timestamp: 0, windowNumber: win.windowNumber, context: nil,
                eventNumber: 0, clickCount: 1, pressure: 1
            )!
        }

        let lifecycleOverlay = OverlayScrollbarView(frame: NSRect(x: 0, y: 0, width: 14, height: 100))
        host.addSubview(lifecycleOverlay)
        lifecycleOverlay.update(position: 0.0, proportion: 0.5, active: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        lifecycleOverlay.mouseEntered(with: ovEnterEvent(20))
        check(overlayWidth(of: lifecycleOverlay) == 5, "lifecycle overlay enters hover width 5pt")
        lifecycleOverlay.removeFromSuperview()
        let widthAfterDetach = overlayWidth(of: lifecycleOverlay)
        check(
            widthAfterDetach == 3 || widthAfterDetach == 4,
            "removeFromSuperview resets OverlayScrollbarView hovering (got \(widthAfterDetach))"
        )
        RunLoop.main.run(until: Date().addingTimeInterval(1.9))
        check(
            lifecycleOverlay.alphaValue == 0,
            "removeFromSuperview lets OverlayScrollbarView fade out (got alpha \(lifecycleOverlay.alphaValue))"
        )

        host.addSubview(lifecycleOverlay)
        // Change position so update(...) triggers reveal() after fadeOut().
        lifecycleOverlay.update(position: 0.1, proportion: 0.5, active: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        lifecycleOverlay.mouseEntered(with: ovEnterEvent(21))
        check(overlayWidth(of: lifecycleOverlay) == 5, "reattached overlay enters hover width 5pt")
        lifecycleOverlay.frame = NSRect(x: 80, y: 60, width: 14, height: 100)
        lifecycleOverlay.updateTrackingAreas()
        let widthAfterMove = overlayWidth(of: lifecycleOverlay)
        check(
            widthAfterMove == 3 || widthAfterMove == 4,
            "frame move + updateTrackingAreas resets OverlayScrollbarView hovering (got \(widthAfterMove))"
        )

        lifecycleOverlay.frame = NSRect(x: 0, y: 0, width: 14, height: 100)
        lifecycleOverlay.mouseEntered(with: ovEnterEvent(22))
        lifecycleOverlay.isHidden = true
        let widthAfterHide = overlayWidth(of: lifecycleOverlay)
        check(
            widthAfterHide == 3 || widthAfterHide == 4,
            "hiding resets OverlayScrollbarView hovering (got \(widthAfterHide))"
        )
        lifecycleOverlay.isHidden = false

        lifecycleOverlay.update(position: 0.0, proportion: 0.5, active: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        lifecycleOverlay.mouseDown(with: ovMouseDown(in: lifecycleOverlay, y: 20))
        check(overlayCenterY(of: lifecycleOverlay) < 40, "overlay starts drag near top")
        lifecycleOverlay.update(position: 0.0, proportion: 0.5, active: false)
        lifecycleOverlay.update(position: 0.7, proportion: 0.5, active: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let centerAfterInactive = overlayCenterY(of: lifecycleOverlay)
        check(
            centerAfterInactive > 50,
            "active: false resets dragging so update(position: 0.7) moves thumb (got centerY \(centerAfterInactive))"
        )

        lifecycleOverlay.update(position: 0.0, proportion: 0.5, active: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        lifecycleOverlay.mouseDown(with: ovMouseDown(in: lifecycleOverlay, y: 20))
        lifecycleOverlay.removeFromSuperview()
        lifecycleOverlay.update(position: 0.7, proportion: 0.5, active: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let centerAfterDetachDrag = overlayCenterY(of: lifecycleOverlay)
        check(
            centerAfterDetachDrag > 50,
            "detach resets dragging so update(position: 0.7) moves thumb (got centerY \(centerAfterDetachDrag))"
        )

        // 5. SessionStripOverlayScroller renders 3.5pt resting / 5.0pt active thumb using ThinScroller metrics.
        let tabScroller = SessionStripOverlayScroller(frame: NSRect(x: 0, y: 0, width: 200, height: 10))
        tabScroller.update(position: 0, viewportWidth: 100, contentWidth: 300, visible: true)
        func tabScrollerRows() -> Int {
            let bmp = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 200, pixelsHigh: 10,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            )!
            let ctx = NSGraphicsContext(bitmapImageRep: bmp)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            ctx.cgContext.clear(tabScroller.bounds)
            tabScroller.draw(tabScroller.bounds)
            ctx.flushGraphics()
            NSGraphicsContext.restoreGraphicsState()
            return (0..<10).filter { bmp.colorAt(x: 30, y: $0)!.alphaComponent > 0.05 }.count
        }
        let tabRest = tabScrollerRows()
        check(tabRest == 3 || tabRest == 4, "SessionStripOverlayScroller resting height is ~3.5pt (got \(tabRest))")
        tabScroller.mouseEntered(with: NSEvent.enterExitEvent(
            with: .mouseEntered, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: win.windowNumber, context: nil,
            eventNumber: 4, trackingNumber: 0, userData: nil
        )!)
        let tabHover = tabScrollerRows()
        check(tabHover == 5, "SessionStripOverlayScroller hover height is 5pt (got \(tabHover))")

        print("Unified scrollbar runtime checks: \(checks - failures) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
'''


def main():
    source_checks, source_failures = check_source_coverage()
    tabs = (ZSHELL_DIR / "AppKitSessionTabsView.swift").read_text()
    start = tabs.index("private final class SessionStripOverlayScroller:")
    end = tabs.index("private final class HeaderDropTargetView:")
    tab_scroller = tabs[start:end].replace(
        "private final class SessionStripOverlayScroller:",
        "final class SessionStripOverlayScroller:",
        1,
    )

    with tempfile.TemporaryDirectory(prefix="zshell-unified-scrollbars-") as directory:
        temp = Path(directory)
        helper = temp / "UnifiedScrollbarProbe.swift"
        helper.write_text(tab_scroller + "\n" + FIXTURE)
        binary = temp / "unified-scrollbar-tests"
        subprocess.run(
            [
                "xcrun",
                "swiftc",
                "-parse-as-library",
                "-swift-version",
                "5",
                "-default-isolation",
                "MainActor",
                "-module-cache-path",
                str(temp / "ModuleCache"),
                str(ZSHELL_DIR / "ScrollEdgeMotion.swift"),
                str(ZSHELL_DIR / "OverlayScrollbarView.swift"),
                str(helper),
                "-o",
                str(binary),
            ],
            cwd=ROOT,
            check=True,
        )
        subprocess.run([str(binary)], cwd=ROOT, check=True, timeout=30)

    print(f"Unified scrollbar source checks: {source_checks - len(source_failures)} passed, {len(source_failures)} failed")
    if source_failures:
        raise SystemExit(1)


if __name__ == "__main__":
    main()
