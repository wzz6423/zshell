"""Exercise Zisla-style draggable Liquid Glass lens math, shader pixels, and AppKit drag interaction."""

import json
from pathlib import Path
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]

HARNESS = r'''
import AppKit
import Metal
import ObjectiveC
import QuartzCore
import simd

extension NSWorkspace {
    static var themeDragProbeReduceMotionFlag = false
    static var themeDragProbeReduceTransparencyFlag = false

    @objc func themeDragProbeReduceMotion() -> Bool {
        Self.themeDragProbeReduceMotionFlag
    }

    @objc func themeDragProbeReduceTransparency() -> Bool {
        Self.themeDragProbeReduceTransparencyFlag
    }
}

private final class HoverProbePanel: NSPanel {
    var mockIsKeyWindow = false
    var mockMouseLocation: NSPoint = .zero

    override var isKeyWindow: Bool { mockIsKeyWindow }
    override var mouseLocationOutsideOfEventStream: NSPoint { mockMouseLocation }
}

extension NSView {
    static var themeDragProbeFailBitmapCapture = false

    @objc func themeDragProbeBitmapImageRep(in rect: NSRect) -> NSBitmapImageRep? {
        if Self.themeDragProbeFailBitmapCapture { return nil }
        return themeDragProbeBitmapImageRep(in: rect)
    }
}

extension NotificationCenter {
    static var trackedPickerID: ObjectIdentifier?
    static var didResignActiveAddCount = 0
    static var didResignActiveRemoveCount = 0

    @objc func themeDragProbeAddObserver(
        _ observer: Any,
        selector aSelector: Selector,
        name aName: NSNotification.Name?,
        object anObject: Any?
    ) {
        if let target = Self.trackedPickerID,
            let picker = observer as? SettingsCardPicker,
            ObjectIdentifier(picker) == target,
            aName == NSApplication.didResignActiveNotification
        {
            Self.didResignActiveAddCount += 1
        }
        themeDragProbeAddObserver(observer, selector: aSelector, name: aName, object: anObject)
    }

    @objc func themeDragProbeRemoveObserver(
        _ observer: Any,
        name aName: NSNotification.Name?,
        object anObject: Any?
    ) {
        if let target = Self.trackedPickerID,
            let picker = observer as? SettingsCardPicker,
            ObjectIdentifier(picker) == target,
            aName == NSApplication.didResignActiveNotification
        {
            Self.didResignActiveRemoveCount += 1
        }
        themeDragProbeRemoveObserver(observer, name: aName, object: anObject)
    }
}

// Minimal stubs matching Theme.swift so the real SettingsThemePicker compiles without GhosttyTheme.
enum AppTheme: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }
    var title: String {
        switch self {
        case .system: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

enum ApplicationIcon: String, CaseIterable, Identifiable {
    case defaultIcon
    case light
    case dark

    var id: String { rawValue }
    var title: String {
        switch self {
        case .defaultIcon: "Default"
        case .light: "Light"
        case .dark: "Dark"
        }
    }

    func bundledImage() -> NSImage? {
        let size = NSSize(width: 56, height: 56)
        let image = NSImage(size: size)
        image.lockFocus()
        let fill: NSColor = self == .light ? .white : .black
        fill.setFill()
        NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 12, yRadius: 12).fill()
        NSColor.systemBlue.setFill()
        NSBezierPath(ovalIn: NSRect(x: 16, y: 16, width: 24, height: 24)).fill()
        image.unlockFocus()
        return image
    }
}

enum Theme {
    struct Palette {
        let foregroundNSColor: NSColor
        let cursorNSColor: NSColor
        let backgroundNSColor: NSColor
        func surfaceNSColor(elevation: Double) -> NSColor {
            backgroundNSColor.blended(withFraction: elevation, of: foregroundNSColor) ?? backgroundNSColor
        }
    }

    static func terminal(dark: Bool) -> Palette {
        if dark {
            return Palette(
                foregroundNSColor: NSColor(srgbRed: 0.90, green: 0.92, blue: 0.95, alpha: 1),
                cursorNSColor: NSColor(srgbRed: 0.35, green: 0.65, blue: 1.0, alpha: 1),
                backgroundNSColor: NSColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1)
            )
        }
        return Palette(
            foregroundNSColor: NSColor(srgbRed: 0.12, green: 0.14, blue: 0.17, alpha: 1),
            cursorNSColor: NSColor(srgbRed: 0.05, green: 0.42, blue: 0.92, alpha: 1),
            backgroundNSColor: NSColor(srgbRed: 0.99, green: 0.99, blue: 1.0, alpha: 1)
        )
    }

    static func sidebarFill(dark: Bool) -> NSColor {
        dark
            ? NSColor(srgbRed: 0.14, green: 0.15, blue: 0.17, alpha: 1)
            : NSColor(srgbRed: 0.93, green: 0.94, blue: 0.96, alpha: 1)
    }

    static func application(dark: Bool) -> Palette { terminal(dark: dark) }
}

@main
struct ThemePickerDragProbe {
    @MainActor static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    @MainActor static func wait(_ seconds: Double) {
        let end = Date(timeIntervalSinceNow: seconds)
        while Date() < end {
            RunLoop.main.run(until: min(end, Date(timeIntervalSinceNow: 0.005)))
        }
    }

    @MainActor static func sendMouse(
        _ panel: NSPanel,
        in view: NSView,
        type: NSEvent.EventType,
        point: NSPoint
    ) {
        let location = view.convert(point, to: nil)
        let event = NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: panel.windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: type == .leftMouseUp ? 0 : 1
        )!
        panel.sendEvent(event)
    }

    @MainActor static func runGeometryAndOpticsTests() {
        let ltrFrames = [
            CGRect(x: 3, y: 3, width: 40, height: 28),
            CGRect(x: 45, y: 3, width: 64, height: 28),
            CGRect(x: 111, y: 3, width: 88, height: 28),
        ]
        precondition(SettingsDraggableGlassGeometry.targetIndex(forLocationX: -12, frames: ltrFrames) == 0)
        precondition(SettingsDraggableGlassGeometry.targetIndex(forLocationX: 43, frames: ltrFrames) == 0)
        precondition(SettingsDraggableGlassGeometry.targetIndex(forLocationX: 46, frames: ltrFrames) == 1)
        precondition(SettingsDraggableGlassGeometry.targetIndex(forLocationX: 111, frames: ltrFrames) == 2)
        precondition(SettingsDraggableGlassGeometry.targetIndex(forLocationX: 250, frames: ltrFrames) == 2)
        precondition(SettingsDraggableGlassGeometry.targetIndex(forLocationX: 10, frames: []) == nil)

        let rtlFrames = [
            CGRect(x: 159, y: 3, width: 40, height: 28),
            CGRect(x: 93, y: 3, width: 64, height: 28),
            CGRect(x: 3, y: 3, width: 88, height: 28),
        ]
        precondition(SettingsDraggableGlassGeometry.targetIndex(forLocationX: 10, frames: rtlFrames) == 2)
        precondition(SettingsDraggableGlassGeometry.targetIndex(forLocationX: 120, frames: rtlFrames) == 1)
        precondition(SettingsDraggableGlassGeometry.targetIndex(forLocationX: 190, frames: rtlFrames) == 0)

        precondition(SettingsDraggableGlassGeometry.fallbackIndex(forLocationX: 0, totalWidth: 240, optionCount: 3) == 0)
        precondition(SettingsDraggableGlassGeometry.fallbackIndex(forLocationX: 119, totalWidth: 240, optionCount: 3) == 1)
        precondition(SettingsDraggableGlassGeometry.fallbackIndex(forLocationX: 240, totalWidth: 240, optionCount: 3) == 2)
        precondition(SettingsDraggableGlassGeometry.fallbackIndex(forLocationX: 0, totalWidth: 240, optionCount: 3, isRightToLeft: true) == 2)
        precondition(SettingsDraggableGlassGeometry.fallbackIndex(forLocationX: 240, totalWidth: 240, optionCount: 3, isRightToLeft: true) == 0)
        precondition(SettingsDraggableGlassGeometry.fallbackIndex(forLocationX: 10, totalWidth: 0, optionCount: 3) == nil)
        precondition(SettingsDraggableGlassGeometry.fallbackIndex(forLocationX: 10, totalWidth: 240, optionCount: 0) == nil)

        let selected = CGRect(x: 40, y: 3, width: 60, height: 28)
        precondition(SettingsDraggableGlassGeometry.grabOffset(startX: 70, selectedFrame: selected) == 0)
        precondition(SettingsDraggableGlassGeometry.grabOffset(startX: 55, selectedFrame: selected) == -15)
        precondition(SettingsDraggableGlassGeometry.grabOffset(startX: 98, selectedFrame: selected) == 28)
        precondition(SettingsDraggableGlassGeometry.grabOffset(startX: 15, selectedFrame: selected) == 0)
        precondition(SettingsDraggableGlassGeometry.grabOffset(startX: 130, selectedFrame: selected) == 0)

        var previous: CGFloat = 0
        for step in [1, 4, 10, 25, 100, 500] {
            let delta = CGFloat(step)
            let positive = SettingsDraggableGlassGeometry.rubberBand(delta, limit: 8)
            let negative = SettingsDraggableGlassGeometry.rubberBand(-delta, limit: 8)
            precondition(positive > previous && positive < 8)
            precondition(abs(positive + negative) < 0.0001)
            previous = positive
        }
        precondition(SettingsDraggableGlassGeometry.rubberBand(0, limit: 8) == 0)
        precondition(SettingsDraggableGlassGeometry.rubberBand(20, limit: 0) == 0)

        let morphFrames = [
            CGRect(x: 0, y: 0, width: 40, height: 28),
            CGRect(x: 42, y: 0, width: 80, height: 28),
            CGRect(x: 124, y: 0, width: 60, height: 28),
        ]
        precondition(SettingsDraggableGlassGeometry.interpolatedLens(forCenterX: 50, frames: []) == nil)
        let first = SettingsDraggableGlassGeometry.interpolatedLens(forCenterX: 20, frames: morphFrames)!
        precondition(first == .init(centerX: 20, width: 40))
        let mid = SettingsDraggableGlassGeometry.interpolatedLens(forCenterX: 51, frames: morphFrames)!
        precondition(mid.centerX == 51 && abs(mid.width - 60) < 0.001)
        let overscrollLeft = SettingsDraggableGlassGeometry.interpolatedLens(forCenterX: -200, frames: morphFrames, rubberBandLimit: 8)!
        precondition(overscrollLeft.centerX < 20 && overscrollLeft.centerX > 12 && overscrollLeft.width == 40)
        let overscrollRight = SettingsDraggableGlassGeometry.interpolatedLens(forCenterX: 400, frames: morphFrames, rubberBandLimit: 8)!
        precondition(overscrollRight.centerX > 154 && overscrollRight.centerX < 162 && overscrollRight.width == 60)
        let single = SettingsDraggableGlassGeometry.interpolatedLens(forCenterX: 80, frames: [morphFrames[0]], rubberBandLimit: 8)!
        precondition(single.centerX > 20 && single.centerX < 28 && single.width == 40)

        let rtlMorph = [morphFrames[2], morphFrames[1], morphFrames[0]]
        let rtlMid = SettingsDraggableGlassGeometry.interpolatedLens(forCenterX: 51, frames: rtlMorph)!
        precondition(rtlMid.centerX == 51 && abs(rtlMid.width - 60) < 0.001)

        precondition(SettingsDraggableGlassGeometry.velocityStretch(deltaX: 20, reduceMotion: true) == CGSize(width: 1, height: 1))
        precondition(SettingsDraggableGlassGeometry.velocityStretch(deltaX: 0, reduceMotion: false) == CGSize(width: 1, height: 1))
        let mild = SettingsDraggableGlassGeometry.velocityStretch(deltaX: 12, reduceMotion: false, maxStretch: 0.06)
        precondition(abs(mild.width - 1.03) < 0.0001 && abs(mild.width * mild.height * mild.height - 1) < 0.0001)
        let capped = SettingsDraggableGlassGeometry.velocityStretch(deltaX: 200, reduceMotion: false, maxStretch: 0.06)
        precondition(abs(capped.width - 1.06) < 0.0001 && capped.height < 1)

        let resting = SettingsDraggableGlassOpticalParameters.parameters(for: CGSize(width: 90, height: 38), cornerRadius: nil, lift: 0)
        precondition(resting.bend == 0 && resting.split == 0 && resting.zoom == 1 && resting.radius == 19)
        let pill = SettingsDraggableGlassOpticalParameters.parameters(for: CGSize(width: 90, height: 38), cornerRadius: nil, lift: 1)
        precondition(pill.depth > 10 && pill.depth <= 18 && pill.bend > 8 && pill.split > 0.5 && abs(pill.zoom - 1.06) < 0.0001)
        let card = SettingsDraggableGlassOpticalParameters.parameters(for: CGSize(width: 180, height: 110), cornerRadius: 15, lift: 1)
        precondition(card.radius == 15 && card.depth == 18 && abs(card.zoom - 1.03) < 0.0001)
        let maxOffset = SettingsDraggableGlassOpticalParameters.maximumSampleOffset(for: CGSize(width: 196, height: 136), cornerRadius: 15, lift: 1)
        precondition(abs(maxOffset.width - 29.17) < 0.1 && abs(maxOffset.height - 28.3) < 0.1)

        // Analytical spring stability and convergence across underdamped, critical, and overdamped ratios.
        for damping in [CGFloat(0.76), 1.0, 1.35] {
            var spring = SettingsDraggableGlassSpring(value: 0)
            for _ in 0..<240 {
                spring.step(to: 100, response: 0.22, dampingFraction: damping, dt: 1.0 / 60.0)
                precondition(spring.value.isFinite && spring.velocity.isFinite)
            }
            precondition(spring.isSettled(at: 100, valueTolerance: 0.05, velocityTolerance: 0.5))
        }
    }

    @MainActor static func runShaderPixelTests() {
        guard let renderer = SettingsDraggableGlassLensRenderer.shared else {
            preconditionFailure("Metal draggable glass lens renderer must compile and initialize")
        }
        // Create a 300x180 synthetic snapshot (BGRA8 premultiplied, top-down):
        // white fill in middle with dark horizontal lines and a high-contrast vertical stripe near the left bevel.
        let width = 300
        let height = 180
        var src = [UInt8](repeating: 0, count: width * height * 4)
        func setPixel(_ x: Int, _ y: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) {
            let i = (y * width + x) * 4
            src[i] = b
            src[i + 1] = g
            src[i + 2] = r
            src[i + 3] = a
        }
        // Light preview card box spanning x: 50...250, y: 30...150.
        for y in 30..<150 {
            for x in 50..<250 {
                setPixel(x, y, r: 255, g: 255, b: 255)
            }
        }
        // Top half accent marker (red) vs bottom half (blue), kept inside the flat
        // optical center (>18pt bevel depth) to verify orientation isn't flipped.
        for y in 52..<60 {
            for x in 140..<160 { setPixel(x, y, r: 255, g: 0, b: 0) }
        }
        for y in 120..<128 {
            for x in 140..<160 { setPixel(x, y, r: 0, g: 0, b: 255) }
        }
        // Dark horizontal lines in center for contrast check.
        for lineY in [70, 82, 94] {
            for y in lineY..<(lineY + 4) {
                for x in 110..<190 { setPixel(x, y, r: 60, g: 60, b: 60) }
            }
        }
        // Crisp black vertical edge near the left curved bevel (x = 58...62) to trigger RGB dispersion.
        for y in 40..<140 {
            for x in 58..<62 { setPixel(x, y, r: 10, g: 10, b: 10) }
        }

        let texture = src.withUnsafeBytes {
            renderer.makeTexture(bgraPixels: $0.baseAddress!, width: width, height: height, bytesPerRow: width * 4)!
        }
        let expectedStorageMode: MTLStorageMode = renderer.device.supportsFamily(.apple1) ? .shared : .managed
        precondition(
            texture.storageMode == expectedStorageMode,
            "makeTexture storageMode must match device family (expected \(expectedStorageMode.rawValue), got \(texture.storageMode.rawValue))"
        )
        let lensSize = CGSize(width: 200, height: 120)
        let params = SettingsDraggableGlassOpticalParameters.parameters(for: lensSize, cornerRadius: 19, lift: 1.0)
        let uniforms = SettingsDraggableGlassLensRenderer.Uniforms(
            snapshotOrigin: SIMD2<Float>(0, 0),
            snapshotSize: SIMD2<Float>(Float(width), Float(height)),
            lensRect: SIMD4<Float>(150, 90, Float(lensSize.width), Float(lensSize.height)),
            backdropAndDark: SIMD4<Float>(0.95, 0.95, 0.95, 0),
            opticsA: SIMD4<Float>(1, Float(params.radius), Float(params.depth), Float(params.bend)),
            opticsB: SIMD4<Float>(Float(params.split), Float(params.zoom), 1.0, 0)
        )
        let output = renderer.renderOffscreen(snapshot: texture, uniforms: uniforms, width: width, height: height)!
        func pixel(_ x: Int, _ y: Int) -> (r: Double, g: Double, b: Double, a: Double) {
            let i = (y * width + x) * 4
            return (
                r: Double(output[i + 2]) / 255.0,
                g: Double(output[i + 1]) / 255.0,
                b: Double(output[i]) / 255.0,
                a: Double(output[i + 3]) / 255.0
            )
        }

        // 1. Opaque light fill preserved inside lens interior.
        var whiteCount = 0
        var total = 0
        for y in 102..<116 {
            for x in 130..<170 {
                let p = pixel(x, y)
                if p.r > 0.9 && p.g > 0.9 && p.b > 0.9 { whiteCount += 1 }
                total += 1
            }
        }
        precondition(Double(whiteCount) / Double(total) > 0.95, "Lens must preserve opaque white preview fill")

        // 2. Dark detail lines preserve contrast against white fill.
        var minLum = 1.0
        var maxLum = 0.0
        for y in 66..<102 {
            for x in 130..<170 {
                let p = pixel(x, y)
                let lum = (p.r + p.g + p.b) / 3.0
                minLum = min(minLum, lum)
                maxLum = max(maxLum, lum)
            }
        }
        precondition(maxLum - minLum > 0.2, "Lens must preserve dark detail line contrast")

        // 3. Orientation check: top marker stays red, bottom marker stays blue.
        let topMarker = pixel(150, 56)
        let bottomMarker = pixel(150, 124)
        precondition(topMarker.r > topMarker.b + 0.3, "Snapshot top edge must stay at top (got \(topMarker))")
        precondition(bottomMarker.b > bottomMarker.r + 0.3, "Snapshot bottom edge must stay at bottom (got \(bottomMarker))")

        // 4. Chromatic RGB dispersion near the left curved bevel.
        var maxDispersion = 0.0
        for y in 60..<120 {
            for x in 50..<72 {
                let p = pixel(x, y)
                maxDispersion = max(maxDispersion, abs(p.r - p.b))
            }
        }
        precondition(maxDispersion > 0.03, "Bevel must produce chromatic RGB dispersion (max=\(maxDispersion))")

        // 5. Drop shadow immediately below lens bottom edge (y = 150 -> shadow extends past 150).
        let shadowPixel = pixel(150, 155)
        precondition(shadowPixel.a > 0.005, "Floating drop shadow must render below the lifted lens (got \(shadowPixel))")

        // 6. Far outside lens + shadow must stay completely transparent.
        let corner = pixel(4, 4)
        precondition(corner.a == 0, "Overlay corners must remain completely transparent (got \(corner))")
    }

    @MainActor static func makePanel(width: CGFloat = 580, height: CGFloat = 150) -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 40, y: 100, width: width, height: height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.hasShadow = false
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        return panel
    }

    @MainActor static func runAppKitDragTests(reduceMotion: Bool, reduceTransparency: Bool) {
        // Test 1: Dragging previews without committing until mouseUp (LTR).
        var selectedTheme: AppTheme = .system
        var changes: [AppTheme] = []
        let picker = SettingsThemePicker { theme in
            changes.append(theme)
            selectedTheme = theme
        }
        picker.select(.system)
        let panel = makePanel()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 580, height: 150))
        picker.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(picker)
        NSLayoutConstraint.activate([
            picker.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 40),
            picker.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -40),
            picker.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        panel.contentView = container
        panel.orderBack(nil)
        container.layoutSubtreeIfNeeded()
        picker.layoutSubtreeIfNeeded()
        CATransaction.flush()

        let cards = descendants(picker).compactMap { $0 as? SettingsCardButton }
        precondition(cards.count == 3, "SettingsThemePicker must have 3 cards")
        precondition(picker.subviews.first is SettingsGlassBackground, "Selection glass must stay first subview")
        precondition(cards.allSatisfy { $0.accessibilityRole() == .radioButton })
        precondition(cards[0].accessibilityValue() as? Bool == true)

        let card0Center = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)
        let card1Center = NSPoint(x: cards[1].frame.midX, y: cards[1].frame.midY)
        let card2Center = NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY)

        // Start drag on card 0, move to card 2.
        sendMouse(panel, in: picker, type: .leftMouseDown, point: card0Center)
        wait(0.05)
        precondition(picker.isDraggingSelection)
        precondition(picker.isChromaticLensVisible == !reduceTransparency,
                     "Chromatic lens visibility must honor Reduce Transparency")
        if !reduceTransparency {
            precondition(picker.selectionBackground.alphaValue < 1 || !reduceMotion)
        }
        sendMouse(panel, in: picker, type: .leftMouseDragged, point: card1Center)
        wait(0.05)
        sendMouse(panel, in: picker, type: .leftMouseDragged, point: card2Center)
        wait(0.06)
        precondition(changes.isEmpty && selectedTheme == .system,
                     "Dragging must preview without committing until mouseUp")
        precondition(picker.activeLensFrame.midX > cards[0].frame.midX,
                     "Lens must track toward the dragged pointer")

        // Release on card 2 commits and triggers appearance change cleanly.
        sendMouse(panel, in: picker, type: .leftMouseUp, point: card2Center)
        picker.select(selectedTheme)
        panel.appearance = NSAppearance(named: .darkAqua)
        wait(0.55)
        precondition(changes == [.dark], "Releasing on Dark must commit once (got \(changes))")
        precondition(!picker.isDraggingSelection && !picker.isChromaticLensVisible && !picker.hasActiveDisplayLink,
                     "Lens and display link must settle cleanly after release")
        precondition(picker.selectionBackground.alphaValue == 1)
        precondition(abs(picker.selectionBackground.frame.midX - cards[2].frame.midX) < 1,
                     "Resting highlight must land on the committed card")
        precondition(!panel.isKeyWindow)

        // Test 2: Direct click (no drag) commits on mouseUp.
        sendMouse(panel, in: picker, type: .leftMouseDown, point: card1Center)
        wait(0.03)
        sendMouse(panel, in: picker, type: .leftMouseUp, point: card1Center)
        picker.select(selectedTheme)
        wait(0.55)
        precondition(changes == [.dark, .light], "Direct click must commit Light on mouseUp")

        // Test 3: Drag away and back to original card fires zero change callbacks.
        sendMouse(panel, in: picker, type: .leftMouseDown, point: card1Center)
        wait(0.03)
        sendMouse(panel, in: picker, type: .leftMouseDragged, point: card0Center)
        wait(0.04)
        sendMouse(panel, in: picker, type: .leftMouseDragged, point: card1Center)
        wait(0.04)
        sendMouse(panel, in: picker, type: .leftMouseUp, point: card1Center)
        wait(0.55)
        precondition(changes.count == 2, "Returning to the starting card must not emit a change")

        // Test 4: Keyboard accessibility performClick still works.
        cards[0].performClick(nil)
        picker.select(selectedTheme)
        precondition(selectedTheme == .system && cards[0].accessibilityValue() as? Bool == true)

        // Test 5: Drag cancelled by hiding picker cleans up displayLink and lens overlay.
        sendMouse(panel, in: picker, type: .leftMouseDown, point: card0Center)
        wait(0.04)
        sendMouse(panel, in: picker, type: .leftMouseDragged, point: card2Center)
        wait(0.04)
        picker.isHidden = true
        precondition(!picker.isDraggingSelection && !picker.isChromaticLensVisible && !picker.hasActiveDisplayLink,
                     "Hiding picker mid-drag must cancel and release resources")
        precondition(picker.selectionBackground.alphaValue == 1)
        picker.isHidden = false

        // Test 6: Drag cancelled by removing from window cleans up displayLink and lens overlay.
        sendMouse(panel, in: picker, type: .leftMouseDown, point: card0Center)
        wait(0.04)
        picker.removeFromSuperview()
        precondition(!picker.isDraggingSelection && !picker.isChromaticLensVisible && !picker.hasActiveDisplayLink,
                     "Detaching picker mid-drag must cancel and release resources")
        panel.contentView = nil
        panel.close()

        // Test 7: Rejected selection settles back onto the actual selected card.
        let rejectingPicker = SettingsThemePicker { _ in }
        rejectingPicker.select(.system)
        let rejectPanel = makePanel()
        let rejectContainer = NSView(frame: NSRect(x: 0, y: 0, width: 580, height: 150))
        rejectingPicker.translatesAutoresizingMaskIntoConstraints = false
        rejectContainer.addSubview(rejectingPicker)
        NSLayoutConstraint.activate([
            rejectingPicker.leadingAnchor.constraint(equalTo: rejectContainer.leadingAnchor, constant: 40),
            rejectingPicker.trailingAnchor.constraint(equalTo: rejectContainer.trailingAnchor, constant: -40),
            rejectingPicker.centerYAnchor.constraint(equalTo: rejectContainer.centerYAnchor),
        ])
        rejectPanel.contentView = rejectContainer
        rejectPanel.orderBack(nil)
        rejectContainer.layoutSubtreeIfNeeded()
        rejectingPicker.layoutSubtreeIfNeeded()
        let rejectCards = descendants(rejectingPicker).compactMap { $0 as? SettingsCardButton }
        sendMouse(rejectPanel, in: rejectingPicker, type: .leftMouseDown, point: NSPoint(x: rejectCards[0].frame.midX, y: rejectCards[0].frame.midY))
        wait(0.03)
        sendMouse(rejectPanel, in: rejectingPicker, type: .leftMouseDragged, point: NSPoint(x: rejectCards[2].frame.midX, y: rejectCards[2].frame.midY))
        wait(0.03)
        sendMouse(rejectPanel, in: rejectingPicker, type: .leftMouseUp, point: NSPoint(x: rejectCards[2].frame.midX, y: rejectCards[2].frame.midY))
        wait(0.55)
        precondition(abs(rejectingPicker.selectionBackground.frame.midX - rejectCards[0].frame.midX) < 1,
                     "Rejected commit must settle back onto the unchanged selection")
        rejectPanel.contentView = nil
        rejectPanel.close()

        // Test 8: Disabled card ignores pointer input while enabled cards remain draggable/clickable.
        var disabledSelection = 0
        let disabledCards = (0..<3).map { index in
            SettingsCardButton(
                content: NSTextField(labelWithString: "Option \(index)"),
                insets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8),
                unselectedBorder: nil,
                accessibilityLabel: "Option \(index)"
            ) { disabledSelection = index }
        }
        disabledCards[2].isEnabled = false
        let disabledPicker = SettingsCardPicker(cards: disabledCards, spacing: 10, draggableGlass: true)
        disabledPicker.selectCard(disabledCards[0])
        let disabledPanel = makePanel(width: 420, height: 100)
        disabledPanel.contentView = disabledPicker
        disabledPanel.orderBack(nil)
        disabledPicker.layoutSubtreeIfNeeded()
        let hitDisabled = disabledPicker.hitTest(NSPoint(x: disabledCards[2].frame.midX, y: disabledCards[2].frame.midY))
        precondition(hitDisabled == nil, "Disabled card must not accept pointer hit testing")
        sendMouse(disabledPanel, in: disabledPicker, type: .leftMouseDown, point: NSPoint(x: disabledCards[2].frame.midX, y: disabledCards[2].frame.midY))
        sendMouse(disabledPanel, in: disabledPicker, type: .leftMouseUp, point: NSPoint(x: disabledCards[2].frame.midX, y: disabledCards[2].frame.midY))
        precondition(disabledSelection == 0, "Disabled card must ignore selection")
        sendMouse(disabledPanel, in: disabledPicker, type: .leftMouseDown, point: NSPoint(x: disabledCards[1].frame.midX, y: disabledCards[1].frame.midY))
        sendMouse(disabledPanel, in: disabledPicker, type: .leftMouseUp, point: NSPoint(x: disabledCards[1].frame.midX, y: disabledCards[1].frame.midY))
        disabledPicker.selectCard(disabledCards[disabledSelection])
        wait(0.55)
        precondition(disabledSelection == 1, "Enabled card must remain selectable")
        disabledPanel.contentView = nil
        disabledPanel.close()

        // Test 9: RTL drag direction resolves option frames in visual space.
        var rtlSelection = 0
        let rtlCards = (0..<3).map { index in
            SettingsCardButton(
                content: NSTextField(labelWithString: "RTL \(index)"),
                insets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8),
                unselectedBorder: nil,
                accessibilityLabel: "RTL \(index)"
            ) { rtlSelection = index }
        }
        let rtlPicker = SettingsCardPicker(cards: rtlCards, spacing: 10, draggableGlass: true)
        rtlPicker.userInterfaceLayoutDirection = .rightToLeft
        rtlPicker.selectCard(rtlCards[0])
        let rtlPanel = makePanel(width: 420, height: 100)
        rtlPanel.contentView = rtlPicker
        rtlPanel.orderBack(nil)
        rtlPicker.layoutSubtreeIfNeeded()
        sendMouse(rtlPanel, in: rtlPicker, type: .leftMouseDown, point: NSPoint(x: rtlCards[0].frame.midX, y: rtlCards[0].frame.midY))
        wait(0.03)
        sendMouse(rtlPanel, in: rtlPicker, type: .leftMouseDragged, point: NSPoint(x: rtlCards[2].frame.midX, y: rtlCards[2].frame.midY))
        wait(0.04)
        sendMouse(rtlPanel, in: rtlPicker, type: .leftMouseUp, point: NSPoint(x: rtlCards[2].frame.midX, y: rtlCards[2].frame.midY))
        rtlPicker.selectCard(rtlCards[rtlSelection])
        wait(0.55)
        precondition(rtlSelection == 2, "RTL drag must commit the card under the pointer")
        rtlPanel.contentView = nil
        rtlPanel.close()

        // Test 10: No retain cycle from CADisplayLink after dragging.
        weak var weakPicker: SettingsThemePicker?
        autoreleasepool {
            let tempPicker = SettingsThemePicker { _ in }
            weakPicker = tempPicker
            tempPicker.select(.system)
            let tempPanel = makePanel()
            tempPanel.contentView = tempPicker
            tempPanel.orderBack(nil)
            tempPicker.layoutSubtreeIfNeeded()
            let tempCards = descendants(tempPicker).compactMap { $0 as? SettingsCardButton }
            sendMouse(tempPanel, in: tempPicker, type: .leftMouseDown, point: NSPoint(x: tempCards[0].frame.midX, y: tempCards[0].frame.midY))
            wait(0.04)
            sendMouse(tempPanel, in: tempPicker, type: .leftMouseDragged, point: NSPoint(x: tempCards[1].frame.midX, y: tempCards[1].frame.midY))
            wait(0.04)
            tempPanel.contentView = nil
            tempPanel.close()
        }
        wait(0.05)
        precondition(weakPicker == nil, "Picker must deallocate after drag (no CADisplayLink retain cycle)")
    }

    @MainActor static func runApplicationIconPickerTests(reduceMotion: Bool, reduceTransparency: Bool) {
        var selectedIcon: ApplicationIcon = .defaultIcon
        var changes: [ApplicationIcon] = []
        let iconPicker = SettingsApplicationIconPicker { icon in
            changes.append(icon)
            selectedIcon = icon
        }
        iconPicker.select(.defaultIcon)

        let panel = makePanel(width: 420, height: 140)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 420, height: 140))
        iconPicker.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(iconPicker)
        NSLayoutConstraint.activate([
            iconPicker.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            iconPicker.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        panel.contentView = container
        panel.orderBack(nil)
        container.layoutSubtreeIfNeeded()
        iconPicker.layoutSubtreeIfNeeded()
        CATransaction.flush()

        let cards = descendants(iconPicker).compactMap { $0 as? SettingsCardButton }
        precondition(cards.count == 3, "SettingsApplicationIconPicker must have 3 cards")
        precondition(iconPicker.subviews.first is SettingsGlassBackground, "Selection glass must stay first subview")
        precondition(cards.allSatisfy { $0.accessibilityRole() == .radioButton })
        precondition(cards[0].accessibilityValue() as? Bool == true)
        precondition(cards.allSatisfy { $0.frame.width > 0 })

        func cardLabel(_ card: SettingsCardButton) -> NSTextField {
            descendants(card).compactMap { $0 as? NSTextField }.first!
        }

        let card0Center = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)
        let card1Center = NSPoint(x: cards[1].frame.midX, y: cards[1].frame.midY)
        let card2Center = NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY)

        // Drag Default -> Light -> Dark: preview only until mouseUp.
        sendMouse(panel, in: iconPicker, type: .leftMouseDown, point: card0Center)
        wait(0.05)
        precondition(iconPicker.isDraggingSelection)
        precondition(iconPicker.isChromaticLensVisible == !reduceTransparency,
                     "Icon picker chromatic lens visibility must honor Reduce Transparency")
        sendMouse(panel, in: iconPicker, type: .leftMouseDragged, point: card1Center)
        wait(0.05)
        sendMouse(panel, in: iconPicker, type: .leftMouseDragged, point: card2Center)
        wait(0.06)
        precondition(changes.isEmpty && selectedIcon == .defaultIcon,
                     "Dragging dock icon picker must preview without committing until mouseUp")
        precondition(iconPicker.activeLensFrame.midX > cards[0].frame.midX,
                     "Icon picker lens must track toward the dragged pointer")

        // Release on Dark commits, updates label colors, and settles cleanly.
        sendMouse(panel, in: iconPicker, type: .leftMouseUp, point: card2Center)
        iconPicker.select(selectedIcon)
        wait(0.55)
        precondition(changes == [.dark], "Releasing on Dark icon must commit once (got \(changes))")
        precondition(cardLabel(cards[0]).textColor == .secondaryLabelColor)
        precondition(cardLabel(cards[2]).textColor == .labelColor)
        precondition(!iconPicker.isDraggingSelection && !iconPicker.isChromaticLensVisible && !iconPicker.hasActiveDisplayLink,
                     "Icon picker lens and display link must settle cleanly after release")
        precondition(iconPicker.selectionBackground.alphaValue == 1)
        precondition(abs(iconPicker.selectionBackground.frame.midX - cards[2].frame.midX) < 1,
                     "Icon picker resting highlight must land on the committed card")

        // Direct click commits Light.
        sendMouse(panel, in: iconPicker, type: .leftMouseDown, point: card1Center)
        wait(0.03)
        sendMouse(panel, in: iconPicker, type: .leftMouseUp, point: card1Center)
        iconPicker.select(selectedIcon)
        wait(0.55)
        precondition(changes == [.dark, .light], "Direct click on Light icon must commit on mouseUp")

        // Drag away and back emits no change.
        sendMouse(panel, in: iconPicker, type: .leftMouseDown, point: card1Center)
        wait(0.03)
        sendMouse(panel, in: iconPicker, type: .leftMouseDragged, point: card0Center)
        wait(0.04)
        sendMouse(panel, in: iconPicker, type: .leftMouseDragged, point: card1Center)
        wait(0.04)
        sendMouse(panel, in: iconPicker, type: .leftMouseUp, point: card1Center)
        wait(0.55)
        precondition(changes.count == 2, "Returning to the starting dock icon card must not emit a change")

        panel.contentView = nil
        panel.close()

        // Embedded inside a real SettingsRow (matching SettingsAppearancePane).
        var rowSelected: ApplicationIcon = .defaultIcon
        let rowPicker = SettingsApplicationIconPicker { icon in
            rowSelected = icon
        }
        rowPicker.select(.defaultIcon)
        let row = SettingsRow(title: "Dock icon", control: rowPicker, symbolName: "app")
        let rowPanel = makePanel(width: 560, height: 140)
        let rowHost = NSView(frame: NSRect(x: 0, y: 0, width: 560, height: 140))
        row.translatesAutoresizingMaskIntoConstraints = false
        rowHost.addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: rowHost.leadingAnchor, constant: 16),
            row.trailingAnchor.constraint(equalTo: rowHost.trailingAnchor, constant: -16),
            row.centerYAnchor.constraint(equalTo: rowHost.centerYAnchor),
        ])
        rowPanel.contentView = rowHost
        rowPanel.orderBack(nil)
        rowHost.layoutSubtreeIfNeeded()
        row.layoutSubtreeIfNeeded()
        rowPicker.layoutSubtreeIfNeeded()
        CATransaction.flush()

        let rowCards = descendants(rowPicker).compactMap { $0 as? SettingsCardButton }
        let rowFramesBefore = rowCards.map(\.frame)
        let hitPoint = rowPicker.convert(NSPoint(x: rowCards[0].frame.midX, y: rowCards[0].frame.midY), to: rowHost)
        precondition(rowHost.hitTest(hitPoint) === rowPicker, "SettingsRow must route pointer events directly to icon picker")
        sendMouse(rowPanel, in: rowPicker, type: .leftMouseDown, point: NSPoint(x: rowCards[0].frame.midX, y: rowCards[0].frame.midY))
        wait(0.04)
        sendMouse(rowPanel, in: rowPicker, type: .leftMouseDragged, point: NSPoint(x: rowCards[2].frame.midX, y: rowCards[2].frame.midY))
        wait(0.05)
        precondition(rowSelected == .defaultIcon, "Dragging icon picker inside SettingsRow must not commit early")
        sendMouse(rowPanel, in: rowPicker, type: .leftMouseUp, point: NSPoint(x: rowCards[2].frame.midX, y: rowCards[2].frame.midY))
        rowPicker.select(rowSelected)
        wait(0.55)
        precondition(rowSelected == .dark, "Releasing icon picker inside SettingsRow must commit Dark")
        precondition(rowCards.map(\.frame) == rowFramesBefore, "Dragging inside SettingsRow must not drift card layout")
        precondition(abs(rowPicker.selectionBackground.frame.midX - rowCards[2].frame.midX) < 1)
        rowPanel.contentView = nil
        rowPanel.close()
    }

    @MainActor static func makeThemePickerHost(
        panel: NSPanel? = nil,
        picker: SettingsThemePicker
    ) -> (NSPanel, [SettingsCardButton]) {
        let hostPanel = panel ?? makePanel()
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 580, height: 150))
        picker.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(picker)
        NSLayoutConstraint.activate([
            picker.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 40),
            picker.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -40),
            picker.centerYAnchor.constraint(equalTo: container.centerYAnchor),
        ])
        hostPanel.contentView = container
        hostPanel.orderBack(nil)
        container.layoutSubtreeIfNeeded()
        picker.layoutSubtreeIfNeeded()
        CATransaction.flush()
        let cards = descendants(picker).compactMap { $0 as? SettingsCardButton }
        precondition(cards.count == 3, "SettingsThemePicker must have 3 cards")
        return (hostPanel, cards)
    }

    @MainActor static func runLifecycleAndSyncRegressionTests(reduceMotion: Bool, reduceTransparency: Bool) {
        func expectedLayerX(for card: SettingsCardButton, in picker: SettingsCardPicker) -> CGFloat {
            let anchorX = picker.selectionBackground.layer?.anchorPoint.x ?? 0
            return card.frame.minX + 1 + (card.frame.width - 2) * anchorX
        }

        // Regression 1A: Async onChange in frosted drag keeps optimistic target on mouseUp
        // without animating backward, and adopts the async selectCard cleanly.
        if reduceTransparency {
            var asyncPicker: SettingsThemePicker!
            asyncPicker = SettingsThemePicker { theme in
                DispatchQueue.main.async {
                    asyncPicker.select(theme)
                }
            }
            asyncPicker.select(.system)
            let (panel, cards) = makeThemePickerHost(picker: asyncPicker)
            let c0 = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)
            let c1 = NSPoint(x: cards[1].frame.midX, y: cards[1].frame.midY)
            let c2 = NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY)

            sendMouse(panel, in: asyncPicker, type: .leftMouseDown, point: c0)
            wait(0.03)
            sendMouse(panel, in: asyncPicker, type: .leftMouseDragged, point: c1)
            wait(0.03)
            // Regression 3A: Unrelated no-op select(.system) during frosted drag must not cancel it.
            asyncPicker.select(.system)
            precondition(asyncPicker.isDraggingSelection, "No-op select must not cancel an active frosted drag")
            sendMouse(panel, in: asyncPicker, type: .leftMouseDragged, point: c2)
            wait(0.03)
            sendMouse(panel, in: asyncPicker, type: .leftMouseUp, point: c2)

            // Assert immediately before draining main queue.
            precondition(!asyncPicker.selectionBackground.isHidden, "Frosted release must keep selection visible")
            precondition(abs(asyncPicker.selectionBackground.frame.midX - cards[2].frame.midX) < 1,
                         "Frosted release must optimistically target card 2 instead of snapping back to card 0")
            if !reduceMotion, let group = asyncPicker.selectionBackground.layer?.animation(forKey: SelectionMotion.key) as? CAAnimationGroup,
               let position = group.animations?.first(where: { ($0 as? CABasicAnimation)?.keyPath == "position" }) as? CABasicAnimation,
               let toPoint = (position.toValue as? NSValue)?.pointValue
            {
                let targetX = expectedLayerX(for: cards[2], in: asyncPicker)
                precondition(abs(toPoint.x - targetX) < 1,
                             "Frosted release animation must target card 2 (\(targetX)), got \(toPoint.x)")
            }
            wait(0.40)
            precondition(abs(asyncPicker.selectionBackground.frame.midX - cards[2].frame.midX) < 1,
                         "Async select must settle cleanly on card 2")
            precondition(cards[2].accessibilityValue() as? Bool == true)

            // Regression 1B: Rejected async action in frosted drag falls back to card 0.
            let rejectFrosted = SettingsThemePicker { _ in }
            rejectFrosted.select(.system)
            let (rejectPanel, rejectCards) = makeThemePickerHost(picker: rejectFrosted)
            sendMouse(rejectPanel, in: rejectFrosted, type: .leftMouseDown, point: NSPoint(x: rejectCards[0].frame.midX, y: rejectCards[0].frame.midY))
            wait(0.03)
            sendMouse(rejectPanel, in: rejectFrosted, type: .leftMouseDragged, point: NSPoint(x: rejectCards[2].frame.midX, y: rejectCards[2].frame.midY))
            wait(0.03)
            sendMouse(rejectPanel, in: rejectFrosted, type: .leftMouseUp, point: NSPoint(x: rejectCards[2].frame.midX, y: rejectCards[2].frame.midY))
            precondition(abs(rejectFrosted.selectionBackground.frame.midX - rejectCards[2].frame.midX) < 1,
                         "Optimistic frosted pin must target card 2 before rejection check")
            wait(0.40)
            precondition(abs(rejectFrosted.selectionBackground.frame.midX - rejectCards[0].frame.midX) < 1,
                         "Rejected frosted release must fall back to card 0")
            rejectPanel.contentView = nil
            rejectPanel.close()

            // Regression 1C: selectedCard == nil drag cancel and rejecting release leave selectionBackground hidden.
            let nilPicker = SettingsThemePicker { _ in }
            let (nilPanel, nilCards) = makeThemePickerHost(picker: nilPicker)
            precondition(nilPicker.selectionBackground.isHidden)
            sendMouse(nilPanel, in: nilPicker, type: .leftMouseDown, point: NSPoint(x: nilCards[0].frame.midX, y: nilCards[0].frame.midY))
            wait(0.03)
            precondition(!nilPicker.selectionBackground.isHidden, "Frosted drag shows glass pill while pressing")
            nilPicker.isHidden = true
            precondition(nilPicker.selectionBackground.isHidden, "Cancelling nil-selection frosted drag must hide selectionBackground")
            nilPicker.isHidden = false
            sendMouse(nilPanel, in: nilPicker, type: .leftMouseDown, point: NSPoint(x: nilCards[0].frame.midX, y: nilCards[0].frame.midY))
            wait(0.03)
            sendMouse(nilPanel, in: nilPicker, type: .leftMouseUp, point: NSPoint(x: nilCards[0].frame.midX, y: nilCards[0].frame.midY))
            wait(0.10)
            precondition(nilPicker.selectionBackground.isHidden, "Rejected release with nil selection must hide selectionBackground")
            nilPanel.contentView = nil
            nilPanel.close()

            panel.contentView = nil
            panel.close()
        }

        // Regression 1D: Reduce Motion chromatic async release avoids a 1-frame old-card flash.
        if reduceMotion && !reduceTransparency {
            var asyncChromatic: SettingsThemePicker!
            asyncChromatic = SettingsThemePicker { theme in
                DispatchQueue.main.async {
                    asyncChromatic.select(theme)
                }
            }
            asyncChromatic.select(.system)
            let (panel, cards) = makeThemePickerHost(picker: asyncChromatic)
            sendMouse(panel, in: asyncChromatic, type: .leftMouseDown, point: NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY))
            sendMouse(panel, in: asyncChromatic, type: .leftMouseDragged, point: NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY))
            sendMouse(panel, in: asyncChromatic, type: .leftMouseUp, point: NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY))
            precondition(!asyncChromatic.isChromaticLensVisible)
            precondition(asyncChromatic.selectionBackground.alphaValue == 1)
            precondition(abs(asyncChromatic.selectionBackground.frame.midX - cards[2].frame.midX) < 1,
                         "Reduce Motion chromatic async release must not flash the old card before async select")
            wait(0.10)
            precondition(abs(asyncChromatic.selectionBackground.frame.midX - cards[2].frame.midX) < 1)
            precondition(cards[2].accessibilityValue() as? Bool == true)

            let rejectChromatic = SettingsThemePicker { _ in }
            rejectChromatic.select(.system)
            let (rejectPanel, rejectCards) = makeThemePickerHost(picker: rejectChromatic)
            sendMouse(rejectPanel, in: rejectChromatic, type: .leftMouseDown, point: NSPoint(x: rejectCards[0].frame.midX, y: rejectCards[0].frame.midY))
            sendMouse(rejectPanel, in: rejectChromatic, type: .leftMouseDragged, point: NSPoint(x: rejectCards[2].frame.midX, y: rejectCards[2].frame.midY))
            sendMouse(rejectPanel, in: rejectChromatic, type: .leftMouseUp, point: NSPoint(x: rejectCards[2].frame.midX, y: rejectCards[2].frame.midY))
            wait(0.10)
            precondition(abs(rejectChromatic.selectionBackground.frame.midX - rejectCards[0].frame.midX) < 1,
                         "Rejected Reduce Motion chromatic release must revert to card 0")
            rejectPanel.contentView = nil
            rejectPanel.close()

            panel.contentView = nil
            panel.close()
        }

        // Regression 2: Dynamic Reduce Transparency toggle (with and without notification).
        if !reduceMotion && !reduceTransparency {
            defer { NSWorkspace.themeDragProbeReduceTransparencyFlag = reduceTransparency }

            let picker = SettingsThemePicker { _ in }
            picker.select(.system)
            let (panel, cards) = makeThemePickerHost(picker: picker)
            let c0 = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)
            let c2 = NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY)

            // Toggle ON during chromatic settle with notification.
            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.04)
            sendMouse(panel, in: picker, type: .leftMouseDragged, point: c2)
            wait(0.04)
            sendMouse(panel, in: picker, type: .leftMouseUp, point: c2)
            precondition(picker.isChromaticLensVisible)
            NSWorkspace.themeDragProbeReduceTransparencyFlag = true
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil
            )
            precondition(!picker.isChromaticLensVisible && !picker.hasActiveDisplayLink,
                         "Enabling Reduce Transparency during chromatic settle must hide lens and stop display link")
            NSWorkspace.themeDragProbeReduceTransparencyFlag = false
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil
            )

            // Toggle ON mid-drag while pressing with notification -> clean frosted transition.
            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.04)
            precondition(picker.isChromaticLensVisible && picker.isDraggingSelection)
            NSWorkspace.themeDragProbeReduceTransparencyFlag = true
            NSWorkspace.shared.notificationCenter.post(
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
                object: nil
            )
            precondition(!picker.isChromaticLensVisible && picker.isDraggingSelection,
                         "Enabling Reduce Transparency mid-drag must swap cleanly to frosted drag")
            sendMouse(panel, in: picker, type: .leftMouseUp, point: c0)
            precondition(!picker.isChromaticLensVisible && !picker.hasActiveDisplayLink)
            NSWorkspace.themeDragProbeReduceTransparencyFlag = false

            // Re-press fallback without posting notification during chromatic settle.
            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.04)
            sendMouse(panel, in: picker, type: .leftMouseDragged, point: c2)
            wait(0.04)
            sendMouse(panel, in: picker, type: .leftMouseUp, point: c2)
            precondition(picker.isChromaticLensVisible)
            NSWorkspace.themeDragProbeReduceTransparencyFlag = true
            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            precondition(!picker.isChromaticLensVisible,
                         "Re-pressing after silent Reduce Transparency toggle must clear stale chromatic lens")
            sendMouse(panel, in: picker, type: .leftMouseUp, point: c0)
            precondition(!picker.isChromaticLensVisible && !picker.hasActiveDisplayLink,
                         "Release after silent Reduce Transparency fallback must leave lens hidden and display link stopped")

            panel.contentView = nil
            panel.close()
        }

        // Regression 3B: External select(.light) during chromatic settle redirects lens onto card 1.
        if !reduceMotion && !reduceTransparency {
            let picker = SettingsThemePicker { _ in }
            picker.select(.system)
            let (panel, cards) = makeThemePickerHost(picker: picker)
            let c0 = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)
            let c2 = NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY)

            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.04)
            sendMouse(panel, in: picker, type: .leftMouseDragged, point: c2)
            wait(0.18)
            sendMouse(panel, in: picker, type: .leftMouseUp, point: c2)
            picker.select(.light)
            wait(0.16)
            precondition(picker.isChromaticLensVisible, "Lens should still be settling mid-redirect")
            precondition(abs(picker.activeLensFrame.midX - cards[1].frame.midX) < abs(picker.activeLensFrame.midX - cards[2].frame.midX),
                         "External select(.light) during chromatic settle must redirect lens toward card 1 (midX=\(picker.activeLensFrame.midX), c1=\(cards[1].frame.midX), c2=\(cards[2].frame.midX))")
            wait(0.50)
            precondition(!picker.isChromaticLensVisible && !picker.hasActiveDisplayLink)
            panel.contentView = nil
            panel.close()
        }

        // Regression 4: Hover synchronization keeps card 0 unscaled during chromatic settle
        // and clears stale hover after settle finishes.
        if !reduceMotion && !reduceTransparency {
            var selectedTheme: AppTheme = .system
            let picker = SettingsThemePicker { selectedTheme = $0 }
            picker.select(.system)
            let hoverPanel = HoverProbePanel(
                contentRect: NSRect(x: 40, y: 100, width: 580, height: 150),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            hoverPanel.isReleasedWhenClosed = false
            hoverPanel.hasShadow = false
            hoverPanel.alphaValue = 0
            hoverPanel.ignoresMouseEvents = true
            hoverPanel.mockIsKeyWindow = true

            let (_, cards) = makeThemePickerHost(panel: hoverPanel, picker: picker)
            let c0 = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)
            let c2 = NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY)

            hoverPanel.mockMouseLocation = picker.convert(c0, to: nil)
            cards[0].updateTrackingAreas()
            precondition(cards[0].isHovered, "Card 0 should start hovered")

            sendMouse(hoverPanel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.04)
            hoverPanel.mockMouseLocation = picker.convert(c2, to: nil)
            sendMouse(hoverPanel, in: picker, type: .leftMouseDragged, point: c2)
            wait(0.04)
            sendMouse(hoverPanel, in: picker, type: .leftMouseUp, point: c2)
            picker.select(selectedTheme)
            wait(0.04)

            let card0ContentLayer = cards[0].subviews.first?.layer
            let settleScale = (card0ContentLayer?.presentation() ?? card0ContentLayer)?.transform.m11 ?? 1
            precondition(picker.isChromaticLensVisible, "Chromatic lens should still be settling")
            precondition(abs(settleScale - 1) < 0.001,
                         "Card 0 must stay unscaled while chromatic lens settles (got \(settleScale))")
            wait(0.55)
            precondition(!picker.isChromaticLensVisible)
            precondition(!cards[0].isHovered, "Card 0 hover state must clear after chromatic settle")
            precondition(cards[2].isHovered, "Card 2 should reflect the pointer location after settle")
            hoverPanel.contentView = nil
            hoverPanel.close()
        }

        // Regression 5: Stationary hold stops the display link and mouseDragged restarts it.
        if !reduceMotion {
            let picker = SettingsThemePicker { _ in }
            picker.select(.system)
            let (panel, cards) = makeThemePickerHost(picker: picker)
            let c0 = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)
            let c1 = NSPoint(x: cards[1].frame.midX, y: cards[1].frame.midY)

            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.55)
            precondition(picker.isDraggingSelection && !picker.hasActiveDisplayLink,
                         "Stationary hold after mouseDown must stop CADisplayLink")
            sendMouse(panel, in: picker, type: .leftMouseDragged, point: c1)
            precondition(picker.hasActiveDisplayLink,
                         "mouseDragged must restart CADisplayLink after stationary hold")
            wait(0.55)
            precondition(picker.isDraggingSelection && !picker.hasActiveDisplayLink,
                         "Stationary hold after mouseDragged must stop CADisplayLink")
            sendMouse(panel, in: picker, type: .leftMouseUp, point: c1)
            wait(0.55)
            precondition(!picker.hasActiveDisplayLink)
            panel.contentView = nil
            panel.close()
        }

        // Regression 6: Appearance change + select(.dark) + refreshPreviews() coalesce into 1 capture.
        if !reduceTransparency {
            let picker = SettingsThemePicker { _ in }
            picker.select(.system)
            let (panel, cards) = makeThemePickerHost(picker: picker)
            let c0 = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)
            let c2 = NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY)

            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.04)
            sendMouse(panel, in: picker, type: .leftMouseDragged, point: c2)
            wait(0.04)
            precondition(picker.isChromaticLensVisible)

            let before = picker.lensSnapshotCaptureCount
            let nextAppearance: NSAppearance.Name =
                picker.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? .aqua : .darkAqua
            picker.appearance = NSAppearance(named: nextAppearance)
            picker.select(.dark)
            picker.refreshPreviews()
            precondition(picker.lensSnapshotCaptureCount == before,
                         "Refresh bursts must defer instead of capturing synchronously")
            wait(0.06)
            let delta = picker.lensSnapshotCaptureCount - before
            precondition(delta == 1,
                         "Appearance change + select + refreshPreviews must coalesce into 1 capture (got \(delta))")

            sendMouse(panel, in: picker, type: .leftMouseUp, point: c2)
            wait(0.55)
            panel.contentView = nil
            panel.close()
        }

        // Regression 6B: willMiniaturize and didResignActive cancel an active drag cleanly.
        if !reduceMotion && !reduceTransparency {
            let picker = SettingsThemePicker { _ in }
            picker.select(.system)
            let (panel, cards) = makeThemePickerHost(picker: picker)
            let c0 = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)

            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.03)
            precondition(picker.isDraggingSelection && picker.isChromaticLensVisible)
            NotificationCenter.default.post(name: NSWindow.willMiniaturizeNotification, object: panel)
            precondition(!picker.isDraggingSelection && !picker.isChromaticLensVisible && !picker.hasActiveDisplayLink,
                         "willMiniaturizeNotification must cancel an active drag")

            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.03)
            precondition(picker.isDraggingSelection && picker.isChromaticLensVisible)
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            precondition(!picker.isDraggingSelection && !picker.isChromaticLensVisible && !picker.hasActiveDisplayLink,
                         "didResignActiveNotification must cancel an active drag")

            panel.contentView = nil
            panel.close()
        }

        // Regression 6C: NSApplication.didResignActiveNotification is removed even if
        // the hosting window deallocates while the picker is still retained.
        if !reduceMotion && !reduceTransparency {
            let addOrig = class_getInstanceMethod(
                NotificationCenter.self,
                #selector(NotificationCenter.addObserver(_:selector:name:object:))
            )!
            let addProbe = class_getInstanceMethod(
                NotificationCenter.self,
                #selector(NotificationCenter.themeDragProbeAddObserver(_:selector:name:object:))
            )!
            let removeOrig = class_getInstanceMethod(
                NotificationCenter.self,
                #selector(NotificationCenter.removeObserver(_:name:object:))
            )!
            let removeProbe = class_getInstanceMethod(
                NotificationCenter.self,
                #selector(NotificationCenter.themeDragProbeRemoveObserver(_:name:object:))
            )!
            method_exchangeImplementations(addOrig, addProbe)
            method_exchangeImplementations(removeOrig, removeProbe)
            defer {
                NotificationCenter.trackedPickerID = nil
                method_exchangeImplementations(addOrig, addProbe)
                method_exchangeImplementations(removeOrig, removeProbe)
            }

            NotificationCenter.didResignActiveAddCount = 0
            NotificationCenter.didResignActiveRemoveCount = 0
            weak var weakPanel: NSPanel?
            weak var weakPicker: SettingsThemePicker?

            autoreleasepool {
                var retainedPicker: SettingsThemePicker? = SettingsThemePicker { _ in }
                weakPicker = retainedPicker
                NotificationCenter.trackedPickerID = ObjectIdentifier(retainedPicker!)
                autoreleasepool {
                    let panel = makePanel()
                    weakPanel = panel
                    panel.contentView = retainedPicker
                    panel.orderBack(nil)
                    retainedPicker?.layoutSubtreeIfNeeded()
                    precondition(NotificationCenter.didResignActiveAddCount == 1,
                                 "Hosting picker in window must register didResignActive observer")
                    panel.close()
                }
                wait(0.02)
                precondition(weakPanel == nil, "Host panel must deallocate after closing")
                precondition(weakPicker != nil, "Picker remains retained after host panel deallocation")
                // Posting while picker is still retained and windowless must remain harmless.
                NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
                retainedPicker = nil
            }
            wait(0.02)
            precondition(weakPicker == nil, "Picker must deallocate cleanly after host window release")
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            precondition(
                NotificationCenter.didResignActiveRemoveCount == NotificationCenter.didResignActiveAddCount,
                "didResignActive observer must be removed even after host window deallocates (added=\(NotificationCenter.didResignActiveAddCount), removed=\(NotificationCenter.didResignActiveRemoveCount))"
            )
        }

        // Regression 7A: Mid-press snapshot capture failure falls back cleanly to frosted drag
        // instead of dropping both chromatic and frosted feedback.
        if !reduceTransparency {
            let origBitmap = class_getInstanceMethod(
                NSView.self,
                #selector(NSView.bitmapImageRepForCachingDisplay(in:))
            )!
            let probeBitmap = class_getInstanceMethod(
                NSView.self,
                #selector(NSView.themeDragProbeBitmapImageRep(in:))
            )!
            method_exchangeImplementations(origBitmap, probeBitmap)
            defer {
                NSView.themeDragProbeFailBitmapCapture = false
                method_exchangeImplementations(origBitmap, probeBitmap)
            }

            var committedTheme: AppTheme?
            let picker = SettingsThemePicker { committedTheme = $0 }
            picker.select(.system)
            let (panel, cards) = makeThemePickerHost(picker: picker)
            let c0 = NSPoint(x: cards[0].frame.midX, y: cards[0].frame.midY)
            let c2 = NSPoint(x: cards[2].frame.midX, y: cards[2].frame.midY)

            sendMouse(panel, in: picker, type: .leftMouseDown, point: c0)
            wait(0.04)
            precondition(picker.isDraggingSelection && picker.isChromaticLensVisible)

            NSView.themeDragProbeFailBitmapCapture = true
            picker.refreshDraggableLensSnapshotIfNeeded()
            wait(0.06)
            precondition(picker.isDraggingSelection, "Mid-press capture failure must keep the press active")
            precondition(!picker.isChromaticLensVisible, "Mid-press capture failure must hide the chromatic lens")
            precondition(!picker.selectionBackground.isHidden && picker.selectionBackground.alphaValue == 1,
                         "Mid-press capture failure must reveal the frosted fallback pill")

            NSView.themeDragProbeFailBitmapCapture = false
            sendMouse(panel, in: picker, type: .leftMouseDragged, point: c2)
            wait(0.04)
            sendMouse(panel, in: picker, type: .leftMouseUp, point: c2)
            wait(0.40)
            precondition(committedTheme == .dark,
                         "Releasing after mid-press capture fallback must commit Dark (got \(String(describing: committedTheme)))")
            precondition(!picker.isDraggingSelection && !picker.isChromaticLensVisible && !picker.hasActiveDisplayLink)

            panel.contentView = nil
            panel.close()
        }

        // Regression 7B: Resizing during a stationary press after CADisplayLink stops
        // restarts the display link against the post-layout card frames.
        if !reduceMotion {
            let picker = SettingsThemePicker { _ in }
            picker.select(.system)
            let (panel, cards) = makeThemePickerHost(picker: picker)
            let c1 = NSPoint(x: cards[1].frame.midX, y: cards[1].frame.midY)
            let oldCard1MidX = cards[1].frame.midX

            sendMouse(panel, in: picker, type: .leftMouseDown, point: c1)
            wait(0.55)
            precondition(picker.isDraggingSelection && !picker.hasActiveDisplayLink,
                         "Stationary hold on card 1 must stop CADisplayLink before resize")
            precondition(abs(picker.activeLensFrame.midX - oldCard1MidX) < 1.5)

            panel.setContentSize(NSSize(width: 700, height: 150))
            panel.contentView?.needsLayout = true
            picker.needsLayout = true
            wait(0.55)
            let newCard1MidX = cards[1].frame.midX
            precondition(abs(newCard1MidX - oldCard1MidX) > 20,
                         "Resizing host panel must shift card 1 frame (old=\(oldCard1MidX), new=\(newCard1MidX))")
            precondition(abs(picker.activeLensFrame.midX - newCard1MidX) < 1.5,
                         "Lens must realign to resized card 1 frame after stationary hold (lens=\(picker.activeLensFrame.midX), card=\(newCard1MidX))")

            sendMouse(panel, in: picker, type: .leftMouseUp, point: NSPoint(x: newCard1MidX, y: cards[1].frame.midY))
            wait(0.55)
            precondition(!picker.hasActiveDisplayLink)
            panel.contentView = nil
            panel.close()
        }
    }

    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSWorkspace.themeDragProbeReduceMotionFlag = ProcessInfo.processInfo.arguments.contains("--reduce-motion")
        NSWorkspace.themeDragProbeReduceTransparencyFlag = ProcessInfo.processInfo.arguments.contains("--reduce-transparency")
        method_exchangeImplementations(
            class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceMotion))!,
            class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.themeDragProbeReduceMotion))!
        )
        method_exchangeImplementations(
            class_getInstanceMethod(NSWorkspace.self, #selector(getter: NSWorkspace.accessibilityDisplayShouldReduceTransparency))!,
            class_getInstanceMethod(NSWorkspace.self, #selector(NSWorkspace.themeDragProbeReduceTransparency))!
        )
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency

        runGeometryAndOpticsTests()
        runShaderPixelTests()
        runAppKitDragTests(reduceMotion: reduceMotion, reduceTransparency: reduceTransparency)
        runApplicationIconPickerTests(reduceMotion: reduceMotion, reduceTransparency: reduceTransparency)
        runLifecycleAndSyncRegressionTests(reduceMotion: reduceMotion, reduceTransparency: reduceTransparency)

        FileHandle.standardOutput.write(try JSONSerialization.data(withJSONObject: [
            "ok": true,
            "reduceMotion": reduceMotion,
            "reduceTransparency": reduceTransparency,
            "shaderAvailable": SettingsDraggableGlassLensRenderer.isAvailable,
        ]))
    }
}
'''


class SettingsThemePickerDragTests(unittest.TestCase):
    def test_draggable_glass_lens_geometry_shader_and_interaction(self):
        lens_source = (ROOT / "mac/zshell/Settings/SettingsDraggableGlassLens.swift").read_text()
        self.assertNotIn("descriptor.storageMode = .shared", lens_source)
        self.assertIn("private var textureStorageMode: MTLStorageMode", lens_source)
        self.assertEqual(lens_source.count("descriptor.storageMode = textureStorageMode"), 2)
        self.assertIn("blit.synchronize(resource: target)", lens_source)

        with tempfile.TemporaryDirectory(prefix="zshell-theme-drag-test-") as temporary:
            root = Path(temporary)
            source = ROOT / "mac/zshell"
            theme_picker_src = (source / "Settings/SettingsThemePicker.swift").read_text().replace("import GhosttyTheme\n", "")
            theme_picker = root / "SettingsThemePicker.swift"
            theme_picker.write_text(theme_picker_src)

            category = (source / "Settings/SettingsWindowController.swift").read_text()
            category = category[category.index("enum SettingsCategory:"):category.index("    func makePane()")] + "}\n"

            harness = root / "Probe.swift"
            harness.write_text(HARNESS.replace("import simd\n", "import simd\n" + category, 1))

            binary = root / "probe"
            subprocess.run(
                [
                    "xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
                    "-default-isolation", "MainActor",
                    "-module-cache-path", str(root / "Modules"),
                    str(source / "AppLocalization.swift"),
                    str(source / "ScrollEdgeMotion.swift"),
                    str(source / "SelectionMotion.swift"),
                    str(source / "Settings/SettingsNavigationMotion.swift"),
                    str(source / "Settings/SettingsDraggableGlassLens.swift"),
                    str(source / "Settings/SettingsCardButton.swift"),
                    str(source / "Settings/SettingsPaneKit.swift"),
                    str(source / "Settings/SettingsRows.swift"),
                    str(source / "Settings/SettingsApplicationIconPicker.swift"),
                    str(theme_picker),
                    str(harness),
                    "-o", str(binary),
                ],
                check=True,
                capture_output=True,
                text=True,
            )

            for flags, expect_motion, expect_transparency in [
                ([], False, False),
                (["--reduce-motion"], True, False),
                (["--reduce-transparency"], False, True),
            ]:
                with self.subTest(flags=flags):
                    result = json.loads(subprocess.check_output([str(binary), *flags], text=True, timeout=30))
                    self.assertTrue(result["ok"], result)
                    self.assertEqual(result["reduceMotion"], expect_motion, result)
                    self.assertEqual(result["reduceTransparency"], expect_transparency, result)
                    self.assertTrue(result["shaderAvailable"], result)


if __name__ == "__main__":
    unittest.main()
