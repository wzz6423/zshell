//
//  SettingsCardButton.swift
//  zshell
//

import AppKit
import QuartzCore

/// A single glass surface travels underneath the whole row so it never obscures a neighboring preview.
class SettingsCardPicker: NSView {
    private let selectionBackground = SettingsGlassBackground(cornerRadius: SettingsCardButton.corner)
    private var selectedCard: SettingsCardButton?
    private var selectionConstraints: [NSLayoutConstraint] = []

    init(cards: [SettingsCardButton], spacing: CGFloat, distribution: NSStackView.Distribution = .fillEqually) {
        super.init(frame: .zero)
        selectionBackground.isHidden = true
        selectionBackground.translatesAutoresizingMaskIntoConstraints = false
        addSubview(selectionBackground)
        let stack = NSStackView(views: cards)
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
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshMotion),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func selectCard(_ card: SettingsCardButton?) {
        guard card !== selectedCard else { return }
        let layer = selectionBackground.layer
        let current = layer?.presentation()?.frame ?? selectionBackground.frame
        layer?.removeAnimation(forKey: "settings.selection.frame")
        let animated = selectedCard != nil && window?.isVisible == true && !isHiddenOrHasHiddenAncestor
        NSLayoutConstraint.deactivate(selectionConstraints)
        selectionConstraints.removeAll()
        selectedCard?.isSelectedCard = false
        selectedCard = card
        selectionBackground.isHidden = card == nil
        guard let card else { return }
        card.isSelectedCard = true
        selectionConstraints = [
            selectionBackground.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 1),
            selectionBackground.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -1),
            selectionBackground.topAnchor.constraint(equalTo: card.topAnchor, constant: 1),
            selectionBackground.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -1),
        ]
        NSLayoutConstraint.activate(selectionConstraints)
        guard animated, let layer, !current.isEmpty, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        layoutSubtreeIfNeeded()
        SettingsNavigationMotion.animateSelection(layer, from: current, to: selectionBackground.frame)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        selectionBackground.tintColor = dark ? NSColor.white.withAlphaComponent(0.08) : nil
    }

    @objc private func refreshMotion() {
        if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            selectionBackground.layer?.removeAnimation(forKey: "settings.selection.frame")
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

    override func draw(_ dirtyRect: NSRect) {
        refreshInteraction()
        // No super call: NSButtonCell would paint a bezel over the card.
        let path = NSBezierPath(
            roundedRect: bounds.insetBy(dx: 1, dy: 1),
            xRadius: Self.corner,
            yRadius: Self.corner
        )
        if isEnabled, isHovered || isHighlighted {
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
        let scale: CGFloat = !isEnabled || reduceMotion ? 1 : pressed ? 0.97 : isHovered ? 1.015 : 1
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
