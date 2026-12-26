//
//  SettingsCardButton.swift
//  zshell
//

import AppKit
import QuartzCore

/// A single glass surface travels underneath the whole row so it never obscures a neighboring preview.
/// When `draggableGlass` is enabled, pressing and dragging lifts a chromatic optical glass lens
/// modeled after Zisla's `DraggableGlassSelector` and commits only on release.
class SettingsCardPicker: NSView {
    private static let dragThreshold: CGFloat = 3
    private static let lensHorizontalExpansion: CGFloat = 16
    private static let lensVerticalExpansion: CGFloat = 10
    private static let frostedHorizontalExpansion: CGFloat = 6
    private static let frostedVerticalExpansion: CGFloat = 4
    private static let lensCornerRadius: CGFloat = SettingsCardButton.corner + 3
    private static let geometryResponse: CGFloat = 0.18
    private static let geometryDamping: CGFloat = 0.84
    private static let pressLiftResponse: CGFloat = 0.26
    private static let pressLiftDamping: CGFloat = 0.76
    private static let releaseLiftResponse: CGFloat = 0.28
    private static let releaseLiftDamping: CGFloat = 0.78
    private static let crossfadeThreshold: CGFloat = 0.20

    private final class DisplayLinkProxy: NSObject {
        weak var owner: SettingsCardPicker?

        init(owner: SettingsCardPicker) {
            self.owner = owner
        }

        @objc func step(_ link: CADisplayLink) {
            guard let owner else {
                link.invalidate()
                return
            }
            owner.stepLensAnimation(link)
        }
    }

    let selectionBackground = SettingsGlassBackground(cornerRadius: SettingsCardButton.corner)
    private let cards: [SettingsCardButton]
    private let stack: NSStackView
    private let draggableGlass: Bool
    private let lensOverlay: SettingsDraggableGlassLensView?
    private var selectedCard: SettingsCardButton?
    private var selectionConstraints: [NSLayoutConstraint] = []

    private var isPressing = false
    private var hasDragged = false
    private var startX: CGFloat = 0
    private var previousDragX: CGFloat = 0
    private var grabOffset: CGFloat = 0
    private var dragCenterX: CGFloat?
    private var pendingDragDeltaX: CGFloat = 0
    private var dragHighlightedIndex: Int?
    private var settlingTargetCard: SettingsCardButton?
    private var pendingSelectionTargetCard: SettingsCardButton?
    private var frostedDragActive = false
    private var activeLensUsesChromatic = false
    private var suppressesSelectionMoveAnimation = false
    private var snapshotNeedsRefresh = false
    private var snapshotRefreshScheduled = false
    private var deferredLayoutCheckScheduled = false
    private var isCapturingSnapshot = false
    private var lastDisplayLinkTimestamp: CFTimeInterval?
    private var displayLink: CADisplayLink?
    private weak var observedWindow: NSWindow?
    private var isObservingAppResignActive = false

    private var lensCenterX = SettingsDraggableGlassSpring(value: 0)
    private var lensCenterY = SettingsDraggableGlassSpring(value: 0)
    private var lensWidth = SettingsDraggableGlassSpring(value: 0)
    private var lensHeight = SettingsDraggableGlassSpring(value: 0)
    private var lensLift = SettingsDraggableGlassSpring(value: 0)

    var isDraggingSelection: Bool { isPressing }
    var isChromaticLensVisible: Bool { lensOverlay.map { !$0.isHidden } ?? false }
    var hasActiveDisplayLink: Bool { displayLink != nil }
    var lensSnapshotCaptureCount: Int { lensOverlay?.snapshotCaptureCount ?? 0 }
    var activeLensFrame: NSRect {
        NSRect(
            x: lensCenterX.value - lensWidth.value / 2,
            y: lensCenterY.value - lensHeight.value / 2,
            width: lensWidth.value,
            height: lensHeight.value
        )
    }

    init(
        cards: [SettingsCardButton],
        spacing: CGFloat,
        distribution: NSStackView.Distribution = .fillEqually,
        draggableGlass: Bool = false
    ) {
        self.cards = cards
        self.draggableGlass = draggableGlass
        stack = NSStackView(views: cards)
        lensOverlay = draggableGlass ? SettingsDraggableGlassLensView(frame: .zero) : nil
        super.init(frame: .zero)

        if draggableGlass {
            wantsLayer = true
            clipsToBounds = false
            layer?.masksToBounds = false
        }

        selectionBackground.isHidden = true
        selectionBackground.translatesAutoresizingMaskIntoConstraints = false
        addSubview(selectionBackground)

        stack.orientation = .horizontal
        stack.alignment = .top
        stack.spacing = spacing
        stack.distribution = distribution
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        if let lensOverlay {
            addSubview(lensOverlay)
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshMotion),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        stopDisplayLink()
        removeWindowObservers()
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    private var usesChromaticLens: Bool {
        draggableGlass
            && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            && SettingsDraggableGlassLensRenderer.isAvailable
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        draggableGlass
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard draggableGlass else { return super.hitTest(point) }
        guard !isHidden, alphaValue > 0.001, cards.contains(where: \.isEnabled) else { return nil }
        let local = superview.map { convert(point, from: $0) } ?? point
        guard bounds.contains(local) else { return nil }
        if let card = cards.first(where: { $0.frame.contains(local) }), !card.isEnabled {
            return nil
        }
        return self
    }

    override func layout() {
        super.layout()
        if let lensOverlay {
            lensOverlay.frame = bounds.insetBy(
                dx: -SettingsDraggableGlassLensView.bleedX,
                dy: -SettingsDraggableGlassLensView.bleedY
            )
            if !lensOverlay.isHidden {
                if lensOverlay.capturedSourceSize != stack.bounds.size {
                    refreshDraggableLensSnapshotIfNeeded()
                } else {
                    lensOverlay.updateSnapshotOrigin(from: stack)
                }
            }
        }
        if isPressing, !deferredLayoutCheckScheduled {
            deferredLayoutCheckScheduled = true
            // AppKit lays out top-down, so child card frames inside `stack` are still stale
            // until this layout pass finishes; re-check once the pass settles.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.deferredLayoutCheckScheduled = false
                guard self.isPressing else { return }
                if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    self.pendingDragDeltaX = 0
                    self.snapToTarget(stretch: CGSize(width: 1, height: 1), lift: 1)
                    if self.activeLensUsesChromatic, self.isChromaticLensVisible {
                        if !self.consumePendingSnapshotRefresh() { return }
                        self.renderChromaticLens()
                    } else if self.frostedDragActive {
                        self.selectionBackground.frame = self.activeLensFrame
                    }
                    return
                }
                guard self.displayLink == nil,
                    let target = self.targetLensFrame(
                        stretch: CGSize(width: 1, height: 1),
                        usesChromatic: self.activeLensUsesChromatic
                    ),
                    !self.springsAreSettled(at: target, lift: 1)
                else { return }
                self.startDisplayLink()
            }
        }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        removeWindowObservers()
        if newWindow !== window {
            cancelDrag()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        removeWindowObservers()
        guard draggableGlass, let window else { return }
        observedWindow = window
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleWindowCancelDrag),
            name: NSWindow.didResignKeyNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(handleWindowCancelDrag),
            name: NSWindow.willCloseNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(handleWindowCancelDrag),
            name: NSWindow.willMiniaturizeNotification,
            object: window
        )
        center.addObserver(
            self,
            selector: #selector(handleWindowCancelDrag),
            name: NSApplication.didResignActiveNotification,
            object: NSApp
        )
        isObservingAppResignActive = true
    }

    @objc private func handleWindowCancelDrag() {
        cancelDrag()
    }

    override func viewDidHide() {
        super.viewDidHide()
        cancelDrag()
    }

    func selectCard(_ card: SettingsCardButton?) {
        // Ignore no-op syncs before touching drag state so unrelated settings updates
        // never abort an active frosted drag.
        guard card !== selectedCard else { return }
        if let card, card === pendingSelectionTargetCard {
            // Adopt the optimistically pinned (and possibly animating) background from
            // frosted or Reduce Motion chromatic release without snapping or re-animating.
            pendingSelectionTargetCard = nil
            selectedCard?.isSelectedCard = false
            selectedCard = card
            card.isSelectedCard = true
            selectionBackground.isHidden = false
            if isChromaticLensVisible {
                if !isPressing {
                    settlingTargetCard = card
                    if displayLink == nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                        startDisplayLink()
                    }
                }
                refreshDraggableLensSnapshotIfNeeded()
            }
            return
        }
        pendingSelectionTargetCard = nil
        if frostedDragActive { cancelDrag() }
        let layer = selectionBackground.layer
        let current = layer?.presentation()?.frame ?? selectionBackground.frame
        layer?.removeAnimation(forKey: SelectionMotion.key)
        let animated =
            selectedCard != nil
            && window?.isVisible == true
            && !isHiddenOrHasHiddenAncestor
            && !suppressesSelectionMoveAnimation
            && !isChromaticLensVisible
        NSLayoutConstraint.deactivate(selectionConstraints)
        selectionConstraints.removeAll()
        selectedCard?.isSelectedCard = false
        selectedCard = card
        selectionBackground.isHidden = card == nil
        guard let card else {
            if isChromaticLensVisible { cancelDrag() }
            return
        }
        card.isSelectedCard = true
        pinSelectionBackground(to: card)
        if isChromaticLensVisible {
            if !isPressing {
                settlingTargetCard = card
                if displayLink == nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                    startDisplayLink()
                }
            }
            refreshDraggableLensSnapshotIfNeeded()
        }
        guard animated, let layer, !current.isEmpty, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        layoutSubtreeIfNeeded()
        SelectionMotion.move(layer, from: current, to: selectionBackground.frame)
    }

    func refreshDraggableLensSnapshotIfNeeded() {
        guard let lensOverlay, !lensOverlay.isHidden, !isCapturingSnapshot else { return }
        snapshotNeedsRefresh = true
        // When a display link is active, its next tick consumes the dirty flag once.
        // Otherwise coalesce bursts (appearance change + selectCard + refreshPreviews)
        // onto a single main-queue capture and render pass.
        guard displayLink == nil, !snapshotRefreshScheduled else { return }
        snapshotRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.snapshotRefreshScheduled = false
            guard self.snapshotNeedsRefresh, self.isChromaticLensVisible, self.displayLink == nil else { return }
            guard self.consumePendingSnapshotRefresh() else { return }
            self.renderChromaticLens()
        }
    }

    @discardableResult
    private func consumePendingSnapshotRefresh() -> Bool {
        guard snapshotNeedsRefresh, let lensOverlay, !lensOverlay.isHidden else { return true }
        isCapturingSnapshot = true
        defer { isCapturingSnapshot = false }
        layoutSubtreeIfNeeded()
        snapshotNeedsRefresh = false
        let hadSuppression = cards.first?.suppressesInteraction ?? false
        setCardsSuppressInteraction(true)
        let captured = lensOverlay.captureSnapshot(of: stack, appearance: effectiveAppearance)
        if !hadSuppression && !isPressing && !isChromaticLensVisible {
            setCardsSuppressInteraction(false)
        }
        guard captured else {
            if isPressing {
                fallbackToFrostedDragOrCancel()
            } else {
                finishChromaticLens()
            }
            return false
        }
        return true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        selectionBackground.tintColor = dark ? NSColor.white.withAlphaComponent(0.08) : nil
        if frostedDragActive {
            applyFrostedDragStyle(active: true)
        }
        if isChromaticLensVisible {
            refreshDraggableLensSnapshotIfNeeded()
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard draggableGlass else {
            super.mouseDown(with: event)
            return
        }
        layoutSubtreeIfNeeded()
        let local = convert(event.locationInWindow, from: nil)
        guard let pressedIndex = resolvedEnabledCardIndex(forLocationX: local.x) else { return }

        startX = local.x
        previousDragX = local.x
        pendingDragDeltaX = 0
        hasDragged = false
        dragCenterX = nil
        dragHighlightedIndex = pressedIndex
        grabOffset = SettingsDraggableGlassGeometry.grabOffset(
            startX: local.x,
            selectedFrame: cards[pressedIndex].frame
        )
        isPressing = true
        settlingTargetCard = nil
        pendingSelectionTargetCard = nil

        let wasAnimating = displayLink != nil || isChromaticLensVisible || frostedDragActive
        let initialFrame: NSRect
        if wasAnimating, lensWidth.value > 1, lensHeight.value > 1 {
            initialFrame = activeLensFrame
        } else {
            let presentation = selectionBackground.layer?.presentation()?.frame ?? selectionBackground.frame
            if !selectionBackground.isHidden, !presentation.isEmpty {
                initialFrame = presentation
            } else {
                let seedCard = selectedCard ?? cards[pressedIndex]
                initialFrame = seedCard.frame.insetBy(dx: 1, dy: 1)
            }
        }
        if !wasAnimating {
            lensCenterX.snap(to: initialFrame.midX)
            lensCenterY.snap(to: initialFrame.midY)
            lensWidth.snap(to: initialFrame.width)
            lensHeight.snap(to: initialFrame.height)
            lensLift.snap(to: 0)
        }

        let useChromatic = usesChromaticLens
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        activeLensUsesChromatic = useChromatic

        if useChromatic, let lensOverlay {
            setCardsSuppressInteraction(true)
            let captured = lensOverlay.captureSnapshot(of: stack, appearance: effectiveAppearance)
            if captured {
                snapshotNeedsRefresh = false
                lensOverlay.isHidden = false
                if reduceMotion {
                    snapToTarget(stretch: CGSize(width: 1, height: 1), lift: 1)
                    selectionBackground.alphaValue = 0
                    renderChromaticLens()
                    stopDisplayLink()
                } else {
                    startDisplayLink()
                }
                return
            }
            // Fall back to frosted drag if snapshot capture fails and drop any stale texture.
            lensOverlay.clearSnapshot()
            snapshotNeedsRefresh = false
            setCardsSuppressInteraction(false)
            activeLensUsesChromatic = false
        }

        enterFrostedDrag(pressedIndex: pressedIndex, seedFrame: initialFrame, reduceMotion: reduceMotion)
    }

    override func mouseDragged(with event: NSEvent) {
        guard draggableGlass, isPressing else {
            super.mouseDragged(with: event)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        if !hasDragged, abs(local.x - startX) >= Self.dragThreshold {
            hasDragged = true
        }
        if hasDragged {
            let centerX = local.x - grabOffset
            dragCenterX = centerX
            pendingDragDeltaX += local.x - previousDragX
            previousDragX = local.x
            dragHighlightedIndex = resolvedEnabledCardIndex(forLocationX: centerX)
        } else {
            previousDragX = local.x
            dragHighlightedIndex = resolvedEnabledCardIndex(forLocationX: local.x)
        }

        if frostedDragActive {
            setFrostedPressedCard(dragHighlightedIndex)
        }

        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            pendingDragDeltaX = 0
            snapToTarget(stretch: CGSize(width: 1, height: 1), lift: 1)
            if activeLensUsesChromatic {
                if !consumePendingSnapshotRefresh() { return }
                renderChromaticLens()
            } else if frostedDragActive {
                selectionBackground.frame = activeLensFrame
            }
        } else if displayLink == nil {
            startDisplayLink()
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard draggableGlass, isPressing else {
            super.mouseUp(with: event)
            return
        }
        let local = convert(event.locationInWindow, from: nil)
        let targetX = hasDragged ? (local.x - grabOffset) : local.x
        let targetCard = resolvedEnabledCardIndex(forLocationX: targetX).map { cards[$0] }
        let previousSelected = selectedCard
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let wasChromatic = activeLensUsesChromatic && isChromaticLensVisible

        isPressing = false
        hasDragged = false
        dragCenterX = nil
        pendingDragDeltaX = 0
        dragHighlightedIndex = nil
        setFrostedPressedCard(nil)

        if wasChromatic {
            settlingTargetCard = targetCard ?? previousSelected
            if reduceMotion {
                if let targetCard, targetCard !== previousSelected {
                    // Pin optimistically before hiding the lens so an async selectCard cannot flash the old card.
                    pinPendingSelection(to: targetCard, releaseFrame: nil, animate: false)
                    suppressesSelectionMoveAnimation = true
                    targetCard.triggerAction()
                    suppressesSelectionMoveAnimation = false
                    schedulePendingSelectionRevertCheck(targetCard: targetCard, previousSelected: previousSelected)
                } else {
                    pendingSelectionTargetCard = nil
                    selectionBackground.isHidden = (selectedCard == nil)
                }
                finishChromaticLens()
            } else {
                if let targetCard, targetCard !== previousSelected {
                    suppressesSelectionMoveAnimation = true
                    targetCard.triggerAction()
                    suppressesSelectionMoveAnimation = false
                    // Redirect settling back to the actual selection if the action rejected the change.
                    DispatchQueue.main.async { [weak self] in
                        guard let self, !self.isPressing, self.isChromaticLensVisible else { return }
                        if self.selectedCard === previousSelected {
                            self.settlingTargetCard = self.selectedCard
                            if self.displayLink == nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                                self.startDisplayLink()
                            }
                        }
                    }
                }
                if displayLink == nil {
                    startDisplayLink()
                }
            }
            return
        }

        if frostedDragActive {
            let releaseFrame = selectionBackground.frame
            stopDisplayLink()
            frostedDragActive = false
            applyFrostedDragStyle(active: false)
            selectionBackground.translatesAutoresizingMaskIntoConstraints = false
            setCardsSuppressInteraction(false)
            if let targetCard, targetCard !== previousSelected {
                // Pin optimistically and animate toward the release target so an async selectCard
                // adopts this frame and animation instead of snapping back to the old selection.
                pinPendingSelection(to: targetCard, releaseFrame: releaseFrame, animate: !reduceMotion)
                suppressesSelectionMoveAnimation = true
                targetCard.triggerAction()
                suppressesSelectionMoveAnimation = false
                schedulePendingSelectionRevertCheck(targetCard: targetCard, previousSelected: previousSelected)
            } else {
                pendingSelectionTargetCard = nil
                if let selectedCard {
                    pinSelectionBackground(to: selectedCard)
                    selectionBackground.isHidden = false
                    layoutSubtreeIfNeeded()
                    if !reduceMotion, let layer = selectionBackground.layer, !releaseFrame.isEmpty {
                        layer.removeAnimation(forKey: SelectionMotion.key)
                        SelectionMotion.move(layer, from: releaseFrame, to: selectionBackground.frame)
                    }
                } else {
                    NSLayoutConstraint.deactivate(selectionConstraints)
                    selectionConstraints.removeAll()
                    selectionBackground.isHidden = true
                }
            }
        } else {
            setCardsSuppressInteraction(false)
            if let targetCard, targetCard !== previousSelected {
                targetCard.triggerAction()
            }
        }
    }

    private func pinPendingSelection(to targetCard: SettingsCardButton, releaseFrame: NSRect?, animate: Bool) {
        pendingSelectionTargetCard = targetCard
        selectionBackground.layer?.removeAnimation(forKey: SelectionMotion.key)
        selectionBackground.translatesAutoresizingMaskIntoConstraints = false
        pinSelectionBackground(to: targetCard)
        selectionBackground.isHidden = false
        layoutSubtreeIfNeeded()
        if animate, let releaseFrame, let layer = selectionBackground.layer, !releaseFrame.isEmpty {
            SelectionMotion.move(layer, from: releaseFrame, to: selectionBackground.frame)
        }
    }

    private func schedulePendingSelectionRevertCheck(
        targetCard: SettingsCardButton,
        previousSelected: SettingsCardButton?
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self,
                self.pendingSelectionTargetCard === targetCard,
                !self.isPressing,
                !self.frostedDragActive,
                !self.isChromaticLensVisible
            else { return }
            self.pendingSelectionTargetCard = nil
            guard self.selectedCard === previousSelected else { return }
            let layer = self.selectionBackground.layer
            let current = layer?.presentation()?.frame ?? self.selectionBackground.frame
            layer?.removeAnimation(forKey: SelectionMotion.key)
            NSLayoutConstraint.deactivate(self.selectionConstraints)
            self.selectionConstraints.removeAll()
            guard let selectedCard = self.selectedCard else {
                self.selectionBackground.isHidden = true
                return
            }
            self.selectionBackground.isHidden = false
            self.pinSelectionBackground(to: selectedCard)
            self.layoutSubtreeIfNeeded()
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer, !current.isEmpty {
                SelectionMotion.move(layer, from: current, to: self.selectionBackground.frame)
            }
        }
    }

    @objc private func refreshMotion() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency {
            if isChromaticLensVisible || activeLensUsesChromatic {
                fallbackToFrostedDragOrCancel()
            } else if frostedDragActive {
                applyFrostedDragStyle(active: true)
            }
        }
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            selectionBackground.layer?.removeAnimation(forKey: SelectionMotion.key)
            if isPressing {
                stopDisplayLink()
                pendingDragDeltaX = 0
                snapToTarget(stretch: CGSize(width: 1, height: 1), lift: 1)
                if activeLensUsesChromatic, isChromaticLensVisible {
                    if !consumePendingSnapshotRefresh() { return }
                    renderChromaticLens()
                } else if frostedDragActive {
                    selectionBackground.frame = activeLensFrame
                }
            } else if isChromaticLensVisible || frostedDragActive {
                cancelDrag()
            }
        }
    }

    private func fallbackToFrostedDragOrCancel() {
        if isPressing,
            let pressedIndex = dragHighlightedIndex ?? resolvedEnabledCardIndex(forLocationX: previousDragX)
        {
            enterFrostedDrag(
                pressedIndex: pressedIndex,
                seedFrame: activeLensFrame,
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )
        } else {
            cancelDrag()
        }
    }

    private func enterFrostedDrag(pressedIndex: Int, seedFrame: NSRect, reduceMotion: Bool) {
        lensOverlay?.clearSnapshot()
        snapshotNeedsRefresh = false
        activeLensUsesChromatic = false
        setCardsSuppressInteraction(false)
        frostedDragActive = true
        selectionBackground.layer?.removeAnimation(forKey: SelectionMotion.key)
        NSLayoutConstraint.deactivate(selectionConstraints)
        selectionConstraints.removeAll()
        selectionBackground.translatesAutoresizingMaskIntoConstraints = true
        selectionBackground.isHidden = false
        selectionBackground.alphaValue = 1
        selectionBackground.frame = seedFrame
        applyFrostedDragStyle(active: true)
        setFrostedPressedCard(pressedIndex)

        if reduceMotion {
            snapToTarget(stretch: CGSize(width: 1, height: 1), lift: 1)
            selectionBackground.frame = activeLensFrame
            stopDisplayLink()
        } else {
            startDisplayLink()
        }
    }

    private func applyFrostedDragStyle(active: Bool) {
        guard let layer = selectionBackground.layer else { return }
        if active {
            let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            effectiveAppearance.performAsCurrentDrawingAppearance {
                if reduceTransparency {
                    layer.borderWidth = 1.25
                    layer.borderColor = NSColor.controlAccentColor.withAlphaComponent(0.65).cgColor
                } else {
                    layer.borderWidth = 0.9
                    layer.borderColor = NSColor.labelColor.withAlphaComponent(0.18).cgColor
                }
            }
            layer.shadowColor = NSColor.black.cgColor
            layer.shadowOpacity = dark ? 0.26 : 0.10
            layer.shadowRadius = 7
            layer.shadowOffset = CGSize(width: 0, height: -3)
        } else {
            layer.borderWidth = 0
            layer.borderColor = nil
            layer.shadowOpacity = 0
            layer.shadowRadius = 0
            layer.shadowOffset = .zero
        }
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        lastDisplayLinkTimestamp = nil
        let proxy = DisplayLinkProxy(owner: self)
        let link = displayLink(target: proxy, selector: #selector(DisplayLinkProxy.step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        lastDisplayLinkTimestamp = nil
    }

    private func stepLensAnimation(_ link: CADisplayLink) {
        let now = link.timestamp
        let dt = lastDisplayLinkTimestamp.map { now - $0 } ?? (1.0 / 60.0)
        lastDisplayLinkTimestamp = now

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let deltaX = pendingDragDeltaX
        pendingDragDeltaX = 0
        let stretch =
            isPressing
            ? SettingsDraggableGlassGeometry.velocityStretch(deltaX: deltaX, reduceMotion: reduceMotion)
            : CGSize(width: 1, height: 1)

        guard let target = targetLensFrame(stretch: stretch, usesChromatic: activeLensUsesChromatic) else {
            cancelDrag()
            return
        }
        let targetLift: CGFloat = isPressing ? 1 : 0
        let liftResponse = isPressing ? Self.pressLiftResponse : Self.releaseLiftResponse
        let liftDamping = isPressing ? Self.pressLiftDamping : Self.releaseLiftDamping

        lensCenterX.step(to: target.midX, response: Self.geometryResponse, dampingFraction: Self.geometryDamping, dt: dt)
        lensCenterY.step(to: target.midY, response: Self.geometryResponse, dampingFraction: Self.geometryDamping, dt: dt)
        lensWidth.step(to: target.width, response: Self.geometryResponse, dampingFraction: Self.geometryDamping, dt: dt)
        lensHeight.step(to: target.height, response: Self.geometryResponse, dampingFraction: Self.geometryDamping, dt: dt)
        lensLift.step(to: targetLift, response: liftResponse, dampingFraction: liftDamping, dt: dt)

        if activeLensUsesChromatic {
            let clampedLift = min(max(lensLift.value, 0), 1)
            let lensOpacity = min(max(clampedLift / Self.crossfadeThreshold, 0), 1)
            selectionBackground.alphaValue = 1 - lensOpacity
            if isPressing && deltaX == 0 && springsAreSettled(at: target, lift: 1) {
                snapToTarget(stretch: CGSize(width: 1, height: 1), lift: 1)
                selectionBackground.alphaValue = 0
                if !consumePendingSnapshotRefresh() { return }
                renderChromaticLens()
                stopDisplayLink()
                return
            }
            if !consumePendingSnapshotRefresh() { return }
            renderChromaticLens()

            if !isPressing && lensLift.value <= 0.002 && springsAreSettled(at: target, lift: 0) {
                finishChromaticLens()
            }
        } else if frostedDragActive {
            if isPressing && deltaX == 0 && springsAreSettled(at: target, lift: 1) {
                snapToTarget(stretch: CGSize(width: 1, height: 1), lift: 1)
                selectionBackground.frame = activeLensFrame
                stopDisplayLink()
                return
            }
            selectionBackground.frame = activeLensFrame
        } else {
            stopDisplayLink()
        }
    }

    private func springsAreSettled(at target: NSRect, lift targetLift: CGFloat) -> Bool {
        lensLift.isSettled(at: targetLift, valueTolerance: 0.002, velocityTolerance: 0.05)
            && lensCenterX.isSettled(at: target.midX, valueTolerance: 0.25, velocityTolerance: 2)
            && lensCenterY.isSettled(at: target.midY, valueTolerance: 0.25, velocityTolerance: 2)
            && lensWidth.isSettled(at: target.width, valueTolerance: 0.25, velocityTolerance: 2)
            && lensHeight.isSettled(at: target.height, valueTolerance: 0.25, velocityTolerance: 2)
    }

    private func snapToTarget(stretch: CGSize, lift: CGFloat) {
        guard let target = targetLensFrame(stretch: stretch, usesChromatic: activeLensUsesChromatic) else { return }
        lensCenterX.snap(to: target.midX)
        lensCenterY.snap(to: target.midY)
        lensWidth.snap(to: target.width)
        lensHeight.snap(to: target.height)
        lensLift.snap(to: lift)
    }

    private func targetLensFrame(stretch: CGSize, usesChromatic: Bool) -> NSRect? {
        guard !cards.isEmpty else { return nil }
        let fallbackCard = selectedCard ?? cards[0]
        if isPressing {
            let activeCard = dragHighlightedIndex.flatMap { cards.indices.contains($0) ? cards[$0] : nil } ?? fallbackCard
            let desiredCenter = dragCenterX ?? activeCard.frame.midX
            let frames = cards.map(\.frame)
            let interpolated = SettingsDraggableGlassGeometry.interpolatedLens(
                forCenterX: desiredCenter,
                frames: frames
            )
            let expandX = usesChromatic ? Self.lensHorizontalExpansion : Self.frostedHorizontalExpansion
            let expandY = usesChromatic ? Self.lensVerticalExpansion : Self.frostedVerticalExpansion
            let width = ((interpolated?.width ?? activeCard.frame.width) + expandX) * stretch.width
            let height = (activeCard.frame.height + expandY) * stretch.height
            let centerX = interpolated?.centerX ?? activeCard.frame.midX
            return NSRect(
                x: centerX - width / 2,
                y: activeCard.frame.midY - height / 2,
                width: width,
                height: height
            )
        }
        let targetCard = settlingTargetCard ?? fallbackCard
        return targetCard.frame.insetBy(dx: 1, dy: 1)
    }

    private func renderChromaticLens() {
        guard let lensOverlay, !lensOverlay.isHidden else { return }
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        lensOverlay.render(
            lensRectInPicker: activeLensFrame,
            cornerRadius: Self.lensCornerRadius,
            lift: min(max(lensLift.value, 0), 1),
            darkMode: dark
        )
    }

    private func finishChromaticLens() {
        stopDisplayLink()
        snapshotNeedsRefresh = false
        lensOverlay?.clearSnapshot()
        selectionBackground.alphaValue = 1
        if pendingSelectionTargetCard == nil {
            selectionBackground.isHidden = (selectedCard == nil)
        }
        settlingTargetCard = nil
        activeLensUsesChromatic = false
        lensLift.snap(to: 0)
        setCardsSuppressInteraction(false)
    }

    private func cancelDrag() {
        let hadPendingSelection = pendingSelectionTargetCard != nil
        let wasActive =
            isPressing || frostedDragActive || isChromaticLensVisible || displayLink != nil || hadPendingSelection
        guard wasActive else { return }
        stopDisplayLink()
        isPressing = false
        hasDragged = false
        dragCenterX = nil
        pendingDragDeltaX = 0
        dragHighlightedIndex = nil
        settlingTargetCard = nil
        pendingSelectionTargetCard = nil
        activeLensUsesChromatic = false
        snapshotNeedsRefresh = false
        lensLift.snap(to: 0)
        lensOverlay?.clearSnapshot()
        setFrostedPressedCard(nil)
        setCardsSuppressInteraction(false)
        if frostedDragActive || hadPendingSelection {
            frostedDragActive = false
            applyFrostedDragStyle(active: false)
            selectionBackground.layer?.removeAnimation(forKey: SelectionMotion.key)
            selectionBackground.translatesAutoresizingMaskIntoConstraints = false
            if let selectedCard {
                pinSelectionBackground(to: selectedCard)
            } else {
                NSLayoutConstraint.deactivate(selectionConstraints)
                selectionConstraints.removeAll()
            }
        }
        selectionBackground.alphaValue = 1
        selectionBackground.isHidden = (selectedCard == nil)
    }

    private func pinSelectionBackground(to card: SettingsCardButton) {
        NSLayoutConstraint.deactivate(selectionConstraints)
        selectionConstraints = [
            selectionBackground.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 1),
            selectionBackground.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -1),
            selectionBackground.topAnchor.constraint(equalTo: card.topAnchor, constant: 1),
            selectionBackground.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -1),
        ]
        NSLayoutConstraint.activate(selectionConstraints)
    }

    private func resolvedEnabledCardIndex(forLocationX x: CGFloat) -> Int? {
        let frames = cards.map(\.frame)
        let hasMeasuredFrames = frames.allSatisfy { $0.width > 0 && $0.height > 0 }
        let index: Int?
        if hasMeasuredFrames {
            index = SettingsDraggableGlassGeometry.targetIndex(forLocationX: x, frames: frames)
        } else {
            index = SettingsDraggableGlassGeometry.fallbackIndex(
                forLocationX: x,
                totalWidth: bounds.width,
                optionCount: cards.count,
                isRightToLeft: userInterfaceLayoutDirection == .rightToLeft
            )
        }
        guard let index, cards.indices.contains(index), cards[index].isEnabled else { return nil }
        return index
    }

    private func setCardsSuppressInteraction(_ suppress: Bool) {
        for card in cards {
            // Resynchronize hover before lifting suppression so suppressesInteraction.didSet
            // animates toward the current pointer location instead of a pre-drag hover state.
            if !suppress {
                card.synchronizeHover()
            }
            card.suppressesInteraction = suppress
        }
    }

    private func setFrostedPressedCard(_ activeIndex: Int?) {
        for (index, card) in cards.enumerated() {
            card.isFrostedPressed = activeIndex == index
        }
    }

    private func removeWindowObservers() {
        let center = NotificationCenter.default
        if let observedWindow {
            center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: observedWindow)
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: observedWindow)
            center.removeObserver(self, name: NSWindow.willMiniaturizeNotification, object: observedWindow)
            self.observedWindow = nil
        }
        // Remove app-level observation independently so a deallocated host window
        // cannot strand the NSApp observer on NotificationCenter.default.
        if isObservingAppResignActive {
            center.removeObserver(self, name: NSApplication.didResignActiveNotification, object: NSApp)
            isObservingAppResignActive = false
        }
    }
}

/// Only the interior scales, leaving the hit target and keyboard focus ring stationary.
class SettingsCardButton: SettingsHoverButton {
    fileprivate static let corner: CGFloat = 16

    private let unselectedBorderColor: NSColor?
    private let handler: () -> Void
    private let content: NSView

    override var isEnabled: Bool {
        didSet {
            needsDisplay = true
            refreshInteraction()
        }
    }

    /// Whether this card is the chosen one. Named apart from `NSButton.state`,
    /// which stays untouched: the cell never draws.
    fileprivate(set) var isSelectedCard = false {
        didSet {
            guard isSelectedCard != oldValue else { return }
            needsDisplay = true
            didChangeSelection()
            setAccessibilityValue(isSelectedCard)
        }
    }

    /// Suppresses hover and press visual feedback while the draggable glass lens
    /// captures a clean snapshot or covers the row.
    fileprivate var suppressesInteraction = false {
        didSet {
            guard suppressesInteraction != oldValue else { return }
            needsDisplay = true
            refreshInteraction(animated: !suppressesInteraction)
        }
    }

    /// Scales the active card slightly during frosted fallback drags (when the
    /// chromatic Metal lens is disabled under Reduce Transparency).
    fileprivate var isFrostedPressed = false {
        didSet {
            guard isFrostedPressed != oldValue else { return }
            refreshInteraction()
        }
    }

    /// - Parameters:
    ///   - content: The card's interior, pinned inside `insets`.
    ///   - unselectedBorder: Hairline drawn while unselected, or nil for none.
    init(
        content: NSView,
        insets: NSEdgeInsets,
        unselectedBorder: NSColor?,
        accessibilityLabel: String,
        action: @escaping () -> Void
    ) {
        unselectedBorderColor = unselectedBorder
        handler = action
        self.content = content
        super.init(frame: .zero)

        title = ""
        isBordered = false
        wantsLayer = true
        clipsToBounds = false
        setButtonType(.momentaryChange)
        target = self
        self.action = #selector(invoke)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(accessibilityLabel)
        setAccessibilityValue(false)

        content.translatesAutoresizingMaskIntoConstraints = false
        content.wantsLayer = true
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
            content.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            content.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
        ])
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshMotion),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Hook for cards whose content restyles itself with the selection.
    func didChangeSelection() {}

    override func synchronizeHover() {
        let wasHovered = isHovered
        super.synchronizeHover()
        if isHovered != wasHovered {
            refreshInteraction()
        }
    }

    fileprivate func triggerAction() {
        handler()
    }

    override func draw(_ dirtyRect: NSRect) {
        refreshInteraction()
        // No super call: NSButtonCell would paint a bezel over the card.
        let path = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 1, dy: 1),
            xRadius: Self.corner,
            yRadius: Self.corner
        )
        if isEnabled, !suppressesInteraction, isHovered || isHighlighted {
            NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.08 : 0.035).setFill()
            path.fill()
        }
        if !isSelectedCard, let unselectedBorderColor {
            unselectedBorderColor.setStroke()
            path.lineWidth = 0.5
            path.stroke()
        }
    }

    override func layout() {
        super.layout()
        refreshInteraction(animated: false)
    }

    override func highlight(_ flag: Bool) {
        super.highlight(flag)
        needsDisplay = true
        refreshInteraction()
    }

    @objc private func refreshMotion() {
        refreshInteraction(animated: false)
    }

    private func refreshInteraction(animated: Bool = true) {
        guard let layer = content.layer else { return }
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let pressed = cell?.isHighlighted == true
        let scale: CGFloat
        if !isEnabled || reduceMotion {
            scale = 1
        } else if isFrostedPressed {
            scale = 1.02
        } else if suppressesInteraction {
            scale = 1
        } else {
            scale = pressed ? 0.97 : isHovered ? 1.015 : 1
        }
        var target = CATransform3DMakeScale(scale, scale, 1)
        target.m41 = (1 - scale) * layer.bounds.width * (0.5 - layer.anchorPoint.x)
        target.m42 = (1 - scale) * layer.bounds.height * (0.5 - layer.anchorPoint.y)
        guard !CATransform3DEqualToTransform(layer.transform, target) else {
            if reduceMotion { layer.removeAnimation(forKey: "settings.card.press") }
            return
        }
        let current = layer.presentation()?.transform ?? layer.transform
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = target
        CATransaction.commit()
        guard animated, !reduceMotion, window?.isVisible == true else {
            layer.removeAnimation(forKey: "settings.card.press")
            return
        }
        let spring = CASpringAnimation(perceptualDuration: pressed ? 0.14 : 0.18, bounce: 0.15)
        spring.keyPath = "transform"
        spring.fromValue = NSValue(caTransform3D: current)
        spring.toValue = NSValue(caTransform3D: target)
        spring.duration = spring.settlingDuration
        layer.add(spring, forKey: "settings.card.press")
    }

    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        NSBezierPath(
            roundedRect: bounds,
            xRadius: Self.corner,
            yRadius: Self.corner
        ).fill()
    }

    @objc private func invoke() {
        handler()
    }
}
