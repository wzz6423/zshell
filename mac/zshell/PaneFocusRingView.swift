//
//  PaneFocusRingView.swift
//  zshell
//

import AppKit
import Combine
import QuartzCore
import SwiftUI

/// Native pane chrome kept outside either terminal backend's render path.
/// Draws the active focus ring, optional unfocused split dimming scrim, and
/// transient focused-pane flash overlay without intercepting pointer input.
@MainActor
final class PaneFocusRingView: NSView {
    static let flashFocusedPaneNotification = Notification.Name("zshell.paneFocusRing.flashFocusedPane")
    static let flashAnimationKey = "zshell.paneFocusRing.flashOpacity"
    static let flashDuration: CFTimeInterval = 0.45
    static let reducedMotionFlashDuration: TimeInterval = 0.35

    private(set) var isFocused: Bool
    private(set) var isSplitLayout: Bool
    private(set) var showsFocusedRing: Bool
    private(set) var focusedOpacity: Double
    private(set) var dimsUnfocusedSplits: Bool
    private(set) var unfocusedDimOpacity: Double
    let cornerRadius: CGFloat
    let drawsInactiveBorder: Bool
    let focusedLineWidth: CGFloat

    /// Defaults to macOS Reduce Motion; tests may override to exercise both
    /// animated and static highlight paths deterministically.
    var reduceMotionProvider: () -> Bool = {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    private var observations: Set<AnyCancellable> = []
    private var flashNotificationObserver: AnyCancellable?
    private var flashLayer: CALayer?
    private var flashCleanupWorkItem: DispatchWorkItem?
    private var flashGeneration: UInt64 = 0

    override var isOpaque: Bool { false }

    var shouldDimUnfocusedPane: Bool {
        isSplitLayout && !isFocused && dimsUnfocusedSplits
    }

    var effectiveDimOpacity: CGFloat {
        shouldDimUnfocusedPane
            ? CGFloat(AppSettings.validUnfocusedSplitDimOpacity(unfocusedDimOpacity))
            : 0
    }

    var isFlashing: Bool {
        flashLayer != nil
    }

    var activeFlashLayer: CALayer? {
        flashLayer
    }

    static func postFlash(in window: NSWindow) {
        NotificationCenter.default.post(name: flashFocusedPaneNotification, object: window)
    }

    init(
        isFocused: Bool,
        cornerRadius: CGFloat = 6,
        drawsInactiveBorder: Bool = true,
        focusedLineWidth: CGFloat = 1.5,
        isSplitLayout: Bool = true
    ) {
        self.isFocused = isFocused
        self.cornerRadius = cornerRadius
        self.drawsInactiveBorder = drawsInactiveBorder
        self.focusedLineWidth = focusedLineWidth
        self.isSplitLayout = isSplitLayout
        showsFocusedRing = AppSettings.shared.showPaneFocusRing
        focusedOpacity = AppSettings.shared.paneFocusRingOpacity
        dimsUnfocusedSplits = AppSettings.shared.dimUnfocusedSplits
        unfocusedDimOpacity = AppSettings.shared.unfocusedSplitDimOpacity
        super.init(frame: .zero)
        // Layer-backing keeps the overlay composited above sibling Metal surfaces
        // in pure AppKit split containers and hosts Core Animation flash pulses.
        wantsLayer = true
        setAccessibilityElement(false)
        observeAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    func setFocused(_ focused: Bool) {
        guard isFocused != focused else { return }
        isFocused = focused
        if !focused { cancelFlash() }
        needsDisplay = true
    }

    func setSplitLayout(_ split: Bool) {
        guard isSplitLayout != split else { return }
        isSplitLayout = split
        if !split { cancelFlash() }
        needsDisplay = true
    }

    func triggerFlash() {
        cancelFlash()
        guard isFocused, isSplitLayout, window != nil, !isHiddenOrHasHiddenAncestor,
            bounds.width > 0, bounds.height > 0
        else { return }
        wantsLayer = true
        guard let hostLayer = layer else { return }

        flashGeneration &+= 1
        let generation = flashGeneration
        let reduceMotion = reduceMotionProvider()

        let overlay = CALayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.frame = bounds
        overlay.cornerRadius = cornerRadius
        overlay.cornerCurve = .continuous
        overlay.borderWidth = 2.5
        applyFlashColors(to: overlay, reduceMotion: reduceMotion)
        overlay.opacity = reduceMotion ? 1 : 0
        hostLayer.addSublayer(overlay)
        flashLayer = overlay
        CATransaction.commit()

        if !reduceMotion {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = Float(1)
            fade.toValue = Float(0)
            fade.duration = Self.flashDuration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            overlay.add(fade, forKey: Self.flashAnimationKey)
        }

        let duration = reduceMotion ? Self.reducedMotionFlashDuration : Self.flashDuration
        let cleanup = DispatchWorkItem { [weak self] in
            guard let self, self.flashGeneration == generation else { return }
            self.cancelFlash()
        }
        flashCleanupWorkItem = cleanup
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: cleanup)
    }

    func cancelFlash() {
        flashGeneration &+= 1
        flashCleanupWorkItem?.cancel()
        flashCleanupWorkItem = nil
        guard let flashLayer else { return }
        flashLayer.removeAllAnimations()
        flashLayer.removeFromSuperlayer()
        self.flashLayer = nil
    }

    private func observeAppearance() {
        AppSettings.shared.$showPaneFocusRing
            .combineLatest(
                AppSettings.shared.$paneFocusRingOpacity,
                AppSettings.shared.$dimUnfocusedSplits,
                AppSettings.shared.$unfocusedSplitDimOpacity
            )
            .dropFirst()
            .sink { [weak self] showsFocusedRing, focusedOpacity, dimsUnfocusedSplits, unfocusedDimOpacity in
                guard let self else { return }
                self.showsFocusedRing = showsFocusedRing
                self.focusedOpacity = focusedOpacity
                self.dimsUnfocusedSplits = dimsUnfocusedSplits
                self.unfocusedDimOpacity = unfocusedDimOpacity
                self.needsDisplay = true
            }
            .store(in: &observations)
        Theme.changes.objectWillChange
            .sink { [weak self] _ in
                self?.refreshFlashColors()
                self?.needsDisplay = true
            }
            .store(in: &observations)
    }

    private func applyFlashColors(to overlay: CALayer, reduceMotion: Bool) {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let accent = Theme.accent
            overlay.borderColor = accent.withAlphaComponent(reduceMotion ? 0.9 : 0.95).cgColor
            overlay.backgroundColor = accent.withAlphaComponent(reduceMotion ? 0.12 : 0.16).cgColor
        }
    }

    private func refreshFlashColors() {
        guard let flashLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        applyFlashColors(to: flashLayer, reduceMotion: reduceMotionProvider())
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        if let flashLayer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            flashLayer.frame = bounds
            CATransaction.commit()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        cancelFlash()
        flashNotificationObserver = nil
        guard let window else { return }
        flashNotificationObserver = NotificationCenter.default
            .publisher(for: Self.flashFocusedPaneNotification, object: window)
            .sink { [weak self] _ in
                self?.triggerFlash()
            }
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isSplitLayout else { return }
        let drawsAccent = isFocused && showsFocusedRing
        let lineWidth: CGFloat = drawsAccent ? focusedLineWidth : (drawsInactiveBorder ? 1 : 0)

        if shouldDimUnfocusedPane {
            let scrimRect = bounds.insetBy(dx: lineWidth, dy: lineWidth)
            if scrimRect.width > 0, scrimRect.height > 0 {
                let scrimRadius = cornerRadius > 0 ? max(0, cornerRadius - lineWidth / 2) : 0
                let scrimPath =
                    scrimRadius > 0
                    ? NSBezierPath(roundedRect: scrimRect, xRadius: scrimRadius, yRadius: scrimRadius)
                    : NSBezierPath(rect: scrimRect)
                Theme.background.withAlphaComponent(effectiveDimOpacity).setFill()
                scrimPath.fill()
            }
        }

        guard drawsAccent || drawsInactiveBorder else { return }
        let strokeRect = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
        guard strokeRect.width > 0, strokeRect.height > 0 else { return }
        let path =
            cornerRadius > 0
            ? NSBezierPath(roundedRect: strokeRect, xRadius: cornerRadius, yRadius: cornerRadius)
            : NSBezierPath(rect: strokeRect)
        path.lineWidth = lineWidth
        (drawsAccent
            ? Theme.accent.withAlphaComponent(focusedOpacity)
            : NSColor.labelColor.withAlphaComponent(0.06)).setStroke()
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshFlashColors()
        needsDisplay = true
    }
}

struct PaneFocusRing: NSViewRepresentable {
    let isFocused: Bool

    func makeNSView(context: Context) -> NSView {
        PaneFocusRingView(isFocused: isFocused)
    }

    func updateNSView(_ view: NSView, context: Context) {
        (view as? PaneFocusRingView)?.setFocused(isFocused)
    }
}
