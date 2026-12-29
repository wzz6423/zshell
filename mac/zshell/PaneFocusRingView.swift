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
    private(set) var isBroadcasting = false
    private(set) var showsBroadcastBadge = false
    private(set) var showsFocusedRing: Bool
    private(set) var focusedOpacity: Double
    private(set) var dimsUnfocusedSplits: Bool
    private(set) var unfocusedDimOpacity: Double
    let cornerRadius: CGFloat
    let drawsInactiveBorder: Bool
    let focusedLineWidth: CGFloat
    private let broadcastBadge = PaneBroadcastBadgeView(frame: .zero)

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
        broadcastBadge.isHidden = true
        addSubview(broadcastBadge)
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
        broadcastBadge.isHidden = !(split && showsBroadcastBadge)
        needsLayout = true
        needsDisplay = true
    }

    func setBroadcasting(_ broadcasting: Bool, showsBadge: Bool = false) {
        let badgeVisible = broadcasting && showsBadge
        guard isBroadcasting != broadcasting || showsBroadcastBadge != badgeVisible else { return }
        isBroadcasting = broadcasting
        showsBroadcastBadge = badgeVisible
        broadcastBadge.isHidden = !(isSplitLayout && badgeVisible)
        if badgeVisible { broadcastBadge.refresh() }
        needsLayout = true
        needsDisplay = true
    }

    var isBroadcastBadgeVisible: Bool {
        !broadcastBadge.isHidden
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
                self?.broadcastBadge.refresh()
                self?.needsDisplay = true
            }
            .store(in: &observations)
        NotificationCenter.default.publisher(for: AppLocalization.didChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.broadcastBadge.refresh()
                self?.needsLayout = true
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
        let badgeSize = broadcastBadge.intrinsicContentSize
        let inset: CGFloat = 8
        let width = min(badgeSize.width, max(0, bounds.width - inset * 2))
        let height = min(badgeSize.height, max(0, bounds.height - inset * 2))
        // PaneFocusRingView uses AppKit's default bottom-left origin, so top-right sits at maxY.
        broadcastBadge.frame = NSRect(
            x: max(inset, bounds.width - width - inset),
            y: max(inset, bounds.height - height - inset),
            width: width,
            height: height
        )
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
        let drawsAccent = isBroadcasting || (isFocused && showsFocusedRing)
        let lineWidth: CGFloat =
            isBroadcasting
            ? max(focusedLineWidth, 1.5)
            : (drawsAccent ? focusedLineWidth : (drawsInactiveBorder ? 1 : 0))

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
        let strokeColor: NSColor
        if isBroadcasting {
            strokeColor = NSColor.systemOrange.withAlphaComponent(isFocused ? 0.95 : 0.72)
        } else if drawsAccent {
            strokeColor = Theme.accent.withAlphaComponent(focusedOpacity)
        } else {
            strokeColor = NSColor.labelColor.withAlphaComponent(0.06)
        }
        strokeColor.setStroke()
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshFlashColors()
        broadcastBadge.refresh()
        needsDisplay = true
    }
}

/// Non-interactive pill shown in Quick Terminal panes (which lack pane header bars).
@MainActor
private final class PaneBroadcastBadgeView: NSView {
    private let iconView = NSImageView()
    private let label = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = .init("terminal-broadcast-badge")
        wantsLayer = true
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setAccessibilityElement(false)
        label.font = .systemFont(ofSize: 10.5, weight: .semibold)
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.isSelectable = false
        label.setAccessibilityElement(false)
        addSubview(iconView)
        addSubview(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        refresh()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override var intrinsicContentSize: NSSize {
        let labelSize = label.intrinsicContentSize
        return NSSize(width: ceil(8 + 12 + 4 + labelSize.width + 8), height: 20)
    }

    func refresh() {
        let title = String(localized: "Broadcast")
        label.stringValue = title
        label.sizeToFit()
        iconView.image = NSImage(systemSymbolName: "dot.radiowaves.left.and.right", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 9.5, weight: .semibold))
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let foreground = isDark ? NSColor.systemOrange : NSColor(srgbRed: 0.72, green: 0.36, blue: 0.0, alpha: 1.0)
        iconView.contentTintColor = foreground
        label.textColor = foreground
        setAccessibilityLabel(String(localized: "Broadcasting input to all panes"))
        setAccessibilityValue(title)
        needsLayout = true
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        iconView.frame = NSRect(x: 8, y: (bounds.height - 12) / 2, width: 12, height: 12)
        let labelHeight = ceil(label.intrinsicContentSize.height)
        label.frame = NSRect(
            x: 24,
            y: (bounds.height - labelHeight) / 2,
            width: max(0, bounds.width - 32),
            height: labelHeight
        )
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bounds.width > 0, bounds.height > 0 else { return }
        let radius = bounds.height / 2
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
        Theme.background.withAlphaComponent(0.92).setFill()
        path.fill()
        NSColor.systemOrange.withAlphaComponent(0.16).setFill()
        path.fill()
        NSColor.systemOrange.withAlphaComponent(0.8).setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refresh()
    }
}

struct PaneFocusRing: NSViewRepresentable {
    let isFocused: Bool
    var isBroadcasting = false

    func makeNSView(context: Context) -> NSView {
        let view = PaneFocusRingView(isFocused: isFocused)
        view.setBroadcasting(isBroadcasting, showsBadge: false)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        guard let ring = view as? PaneFocusRingView else { return }
        ring.setFocused(isFocused)
        ring.setBroadcasting(isBroadcasting, showsBadge: false)
    }
}
