//
//  SettingsBackendPicker.swift
//  zshell
//

import AppKit
import QuartzCore

/// Keeps every available engine visible, following the same selection model as
/// the Appearance cards while leaving room for capability differences.
final class SettingsBackendPicker: SettingsCardPicker {
    private let options: [BackendOptionCard]
    private let glow = CAGradientLayer()

    init(onChange: @escaping (TerminalBackend) -> Void) {
        options = TerminalBackend.selectable.map { backend in
            BackendOptionCard(backend: backend) { onChange(backend) }
        }

        super.init(cards: options, spacing: 6)
        glow.type = .radial
        glow.startPoint = CGPoint(x: 0.18, y: 0.78)
        glow.endPoint = CGPoint(x: 1, y: -0.24)
        glow.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        glow.cornerCurve = .continuous
        glow.borderWidth = 1
        selectionBackground.layer?.addSublayer(glow)
        refreshGlow()
        widthAnchor.constraint(lessThanOrEqualToConstant: 310).isActive = true
    }

    override func layout() {
        super.layout()
        glow.frame = selectionBackground.bounds
        glow.cornerRadius = selectionBackground.layer?.cornerRadius ?? 0
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshGlow()
    }

    private func refreshGlow() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let blue = NSColor.systemBlue
            glow.colors = [
                blue.withAlphaComponent(dark ? 0.38 : 0.23).cgColor,
                blue.withAlphaComponent(dark ? 0.12 : 0.06).cgColor,
            ]
            glow.borderColor = blue.withAlphaComponent(dark ? 0.8 : 0.65).cgColor
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func select(_ backend: TerminalBackend) {
        selectCard(options.first { $0.backend == backend })
    }
}

private final class BackendOptionCard: SettingsCardButton {
    let backend: TerminalBackend

    init(backend: TerminalBackend, action: @escaping () -> Void) {
        self.backend = backend

        let icon = NSImageView(image: NSImage(named: backend.settingsIconName) ?? NSImage())
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: SettingsMetrics.rowIconSize),
            icon.heightAnchor.constraint(equalToConstant: SettingsMetrics.rowIconSize),
        ])

        let name = NSTextField(labelWithString: backend.displayName)
        name.font = SettingsMetrics.rowTitleFont

        let header = NSStackView(views: [icon, name])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        let highlights = NSStackView(views: backend.settingsHighlights.map { BackendHighlightView(highlight: $0) })
        highlights.orientation = .vertical
        highlights.alignment = .leading
        highlights.spacing = 3
        highlights.edgeInsets = NSEdgeInsets(top: 2, left: 0, bottom: 0, right: 0)

        let content = NSStackView(views: [header, highlights])
        content.orientation = .vertical
        content.alignment = .leading
        content.spacing = 4

        super.init(
            content: content,
            insets: NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8),
            unselectedBorder: NSColor.labelColor.withAlphaComponent(0.12),
            accessibilityLabel: backend.displayName,
            action: action
        )
    }
}

/// One capability line: a status glyph and what it describes.
private final class BackendHighlightView: NSView {
    init(highlight: TerminalBackendHighlight) {
        super.init(frame: .zero)

        let configuration = NSImage.SymbolConfiguration(
            pointSize: NSFont.smallSystemFontSize,
            weight: .regular
        )
        let symbol = highlight.isPositive ? "checkmark.circle.fill" : "exclamationmark.circle.fill"
        let icon = NSImageView(
            image: NSImage(
                systemSymbolName: symbol,
                accessibilityDescription: nil
            )?.withSymbolConfiguration(configuration) ?? NSImage())
        icon.contentTintColor = highlight.isPositive ? .systemGreen : .systemOrange

        let label = NSTextField(labelWithString: highlight.title)
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        label.maximumNumberOfLines = 1
        label.lineBreakMode = .byTruncatingTail

        let stack = NSStackView(views: [icon, label])
        stack.orientation = .horizontal
        stack.alignment = .firstBaseline
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        let availability =
            highlight.isPositive
            ? String(localized: "Available", comment: "Accessibility description for a supported terminal feature.")
            : String(localized: "Unavailable", comment: "Accessibility description for an unsupported terminal feature.")
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityLabel(
            String(
                localized: "\(availability): \(highlight.title)",
                comment: "Accessibility label for a terminal feature and whether it is available."
            ))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}
