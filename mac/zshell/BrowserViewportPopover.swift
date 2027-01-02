//
//  BrowserViewportPopover.swift
//  zshell
//

import AppKit
import Combine

/// Pure AppKit popover for switching a browser pane between responsive mode and fixed device viewports.
@MainActor
final class BrowserViewportPopoverController: NSViewController, NSPopoverDelegate, NSTextFieldDelegate {
    let popover = NSPopover()
    weak var browser: BrowserTab?
    var onFocusRequested: (() -> Void)?

    private(set) var presetButtons: [BrowserViewportPreset: BrowserViewportPresetRowButton] = [:]
    let widthField = NSTextField()
    let heightField = NSTextField()
    let applyButton = NSButton(title: "", target: nil, action: nil)
    let validationLabel = NSTextField(labelWithString: "")
    let rotateButton = NSButton(title: "", target: nil, action: nil)
    let resetButton = NSButton(title: "", target: nil, action: nil)

    private let titleLabel = NSTextField(labelWithString: "")
    private let currentSizeLabel = NSTextField(labelWithString: "")
    private let customLabel = NSTextField(labelWithString: "")
    private let separatorLabel = NSTextField(labelWithString: "×")
    private let headerDivider = NSBox()
    private let customDivider = NSBox()
    private let footerDivider = NSBox()

    private var observations: [AnyCancellable] = []
    private var showingValidationError = false

    var isShown: Bool { popover.isShown }

    init(browser: BrowserTab) {
        self.browser = browser
        super.init(nibName: nil, bundle: nil)
        popover.contentViewController = self
        popover.behavior = .transient
        popover.contentSize = NSSize(width: 296, height: 320)
        popover.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Match BrowserConsolePopoverController (PR #519) so AppKit never notifies a deallocating actor-isolated controller.
    isolated deinit {
        popover.delegate = nil
    }

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 296, height: 320))
        root.wantsLayer = true
        view = root

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.textColor = .labelColor
        titleLabel.lineBreakMode = .byTruncatingTail

        currentSizeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        currentSizeLabel.textColor = .secondaryLabelColor
        currentSizeLabel.alignment = .right
        currentSizeLabel.setContentHuggingPriority(.required, for: .horizontal)

        let header = NSStackView(views: [titleLabel, NSView(), currentSizeLabel])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 8

        for divider in [headerDivider, customDivider, footerDivider] {
            divider.boxType = .separator
        }

        let presetStack = NSStackView()
        presetStack.orientation = .vertical
        presetStack.alignment = .leading
        presetStack.spacing = 3
        for preset in BrowserViewportPreset.standardPresets {
            let button = BrowserViewportPresetRowButton(preset: preset)
            button.target = self
            button.action = #selector(presetButtonClicked(_:))
            presetButtons[preset] = button
            presetStack.addArrangedSubview(button)
            button.widthAnchor.constraint(equalTo: presetStack.widthAnchor).isActive = true
        }

        customLabel.font = .systemFont(ofSize: 11, weight: .medium)
        customLabel.textColor = .secondaryLabelColor

        for field in [widthField, heightField] {
            field.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
            field.alignment = .center
            field.isBordered = true
            field.isBezeled = true
            field.bezelStyle = .roundedBezel
            field.controlSize = .small
            field.usesSingleLineMode = true
            field.delegate = self
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 72).isActive = true
        }

        separatorLabel.font = .systemFont(ofSize: 12, weight: .medium)
        separatorLabel.textColor = .tertiaryLabelColor
        separatorLabel.setContentHuggingPriority(.required, for: .horizontal)

        applyButton.bezelStyle = .rounded
        applyButton.controlSize = .small
        applyButton.target = self
        applyButton.action = #selector(applyCustomClicked(_:))
        applyButton.setContentHuggingPriority(.required, for: .horizontal)

        let customRow = NSStackView(views: [widthField, separatorLabel, heightField, NSView(), applyButton])
        customRow.orientation = .horizontal
        customRow.alignment = .centerY
        customRow.spacing = 6

        validationLabel.font = .systemFont(ofSize: 10.5, weight: .regular)
        validationLabel.textColor = .systemRed
        validationLabel.lineBreakMode = .byWordWrapping
        validationLabel.maximumNumberOfLines = 2
        validationLabel.isHidden = true

        let customSection = NSStackView(views: [customLabel, customRow, validationLabel])
        customSection.orientation = .vertical
        customSection.alignment = .leading
        customSection.spacing = 6
        customRow.widthAnchor.constraint(equalTo: customSection.widthAnchor).isActive = true
        validationLabel.widthAnchor.constraint(equalTo: customSection.widthAnchor).isActive = true

        rotateButton.bezelStyle = .rounded
        rotateButton.controlSize = .small
        rotateButton.image = NSImage(systemSymbolName: "rotate.right", accessibilityDescription: nil)
        rotateButton.imagePosition = .imageLeading
        rotateButton.target = self
        rotateButton.action = #selector(rotateClicked(_:))

        resetButton.bezelStyle = .rounded
        resetButton.controlSize = .small
        resetButton.target = self
        resetButton.action = #selector(resetClicked(_:))

        let footer = NSStackView(views: [rotateButton, NSView(), resetButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        let contentStack = NSStackView(views: [
            header,
            headerDivider,
            presetStack,
            customDivider,
            customSection,
            footerDivider,
            footer,
        ])
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 9
        contentStack.edgeInsets = NSEdgeInsets(top: 12, left: 12, bottom: 12, right: 12)
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(contentStack)

        NSLayoutConstraint.activate([
            contentStack.topAnchor.constraint(equalTo: root.topAnchor),
            contentStack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            contentStack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            contentStack.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            header.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -24),
            headerDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -24),
            presetStack.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -24),
            customDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -24),
            customSection.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -24),
            footerDivider.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -24),
            footer.widthAnchor.constraint(equalTo: contentStack.widthAnchor, constant: -24),
        ])

        bindObservations()
        refreshLocalization()
        syncUI(populateCustomFields: true)
        updatePopoverSize()
    }

    func toggle(relativeTo positioningRect: NSRect, of positioningView: NSView, preferredEdge: NSRectEdge = .minY) {
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        guard AppSettings.shared.isCommandEnabled(.browserViewport), positioningView.window != nil else { return }
        _ = view
        refreshLocalization()
        showingValidationError = false
        syncUI(populateCustomFields: true)
        updatePopoverSize()
        popover.show(relativeTo: positioningRect, of: positioningView, preferredEdge: preferredEdge)
    }

    func dismiss() {
        if popover.isShown {
            popover.performClose(nil)
        }
    }

    @discardableResult
    func applyCustomSize() -> Bool {
        guard AppSettings.shared.isCommandEnabled(.browserViewport), let browser else { return false }
        guard let preset = BrowserViewportPreset.parseCustom(widthText: widthField.stringValue, heightText: heightField.stringValue) else {
            showingValidationError = true
            updateValidationLabel()
            updatePopoverSize()
            return false
        }
        showingValidationError = false
        browser.setViewport(preset, landscape: false)
        syncUI(populateCustomFields: true)
        updatePopoverSize()
        return true
    }

    func refreshLocalization() {
        titleLabel.stringValue = AppCommand.browserViewport.title
        customLabel.stringValue = String(localized: "Custom Size")
        widthField.placeholderString = String(localized: "Width")
        widthField.setAccessibilityLabel(String(localized: "Viewport width"))
        heightField.placeholderString = String(localized: "Height")
        heightField.setAccessibilityLabel(String(localized: "Viewport height"))
        applyButton.title = String(localized: "Apply")
        rotateButton.title = String(localized: "Rotate")
        rotateButton.toolTip = rotateButton.title
        resetButton.title = String(localized: "Reset to Responsive")
        resetButton.toolTip = resetButton.title
        for preset in BrowserViewportPreset.standardPresets {
            presetButtons[preset]?.refreshLocalization()
        }
        updateValidationLabel()
        syncUI(populateCustomFields: false)
    }

    func popoverWillShow(_ notification: Notification) {
        refreshLocalization()
        showingValidationError = false
        syncUI(populateCustomFields: true)
        updatePopoverSize()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            onFocusRequested?()
            applyCustomSize()
            return true
        }
        return false
    }

    func controlTextDidChange(_ obj: Notification) {
        if showingValidationError {
            showingValidationError = false
            updateValidationLabel()
            updatePopoverSize()
        }
    }

    private func bindObservations() {
        observations.removeAll()
        if let browser {
            browser.$viewportState.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.showingValidationError = false
                self?.syncUI(populateCustomFields: true)
                self?.updatePopoverSize()
            }.store(in: &observations)
        }
        AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            if !AppSettings.shared.isCommandEnabled(.browserViewport) {
                self.dismiss()
            }
            self.syncUI(populateCustomFields: false)
        }.store(in: &observations)
        NotificationCenter.default.publisher(for: AppLocalization.didChange).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refreshLocalization()
            self?.updatePopoverSize()
        }.store(in: &observations)
    }

    private func syncUI(populateCustomFields: Bool) {
        let state = browser?.viewportState ?? .responsive
        let enabled = AppSettings.shared.isCommandEnabled(.browserViewport)

        currentSizeLabel.stringValue = state.dimensionLabel ?? BrowserViewportPreset.responsive.title

        for preset in BrowserViewportPreset.standardPresets {
            guard let button = presetButtons[preset] else { continue }
            button.isEnabled = enabled
            button.isSelectedPreset = state.preset == preset
            button.setDimensionOverride(
                state.preset == preset && state.isFixed ? state.dimensionLabel : nil
            )
        }

        if populateCustomFields, !showingValidationError {
            if let dimensions = state.effectiveDimensions {
                widthField.stringValue = String(dimensions.width)
                heightField.stringValue = String(dimensions.height)
            } else {
                widthField.stringValue = ""
                heightField.stringValue = ""
            }
        }

        widthField.isEnabled = enabled
        heightField.isEnabled = enabled
        applyButton.isEnabled = enabled
        rotateButton.isEnabled = enabled && state.isFixed
        resetButton.isEnabled = enabled && state.isFixed
        updateValidationLabel()
    }

    private func updateValidationLabel() {
        validationLabel.stringValue = String(localized: "Enter width 240–3840 and height 240–2160")
        validationLabel.isHidden = !showingValidationError
    }

    private func updatePopoverSize() {
        view.layoutSubtreeIfNeeded()
        let fitting = view.fittingSize
        let width = max(296, ceil(fitting.width))
        let height = max(240, ceil(fitting.height))
        popover.contentSize = NSSize(width: width, height: height)
    }

    @objc private func presetButtonClicked(_ sender: BrowserViewportPresetRowButton) {
        onFocusRequested?()
        showingValidationError = false
        browser?.setViewport(sender.preset, landscape: false)
    }

    @objc private func applyCustomClicked(_ sender: NSButton) {
        onFocusRequested?()
        applyCustomSize()
    }

    @objc private func rotateClicked(_ sender: NSButton) {
        onFocusRequested?()
        browser?.rotateViewport()
    }

    @objc private func resetClicked(_ sender: NSButton) {
        onFocusRequested?()
        showingValidationError = false
        browser?.resetViewport()
    }
}

/// Full-width preset selector row displaying SF Symbol, localized name, dimensions, and checkmark state.
@MainActor
final class BrowserViewportPresetRowButton: NSButton {
    let preset: BrowserViewportPreset
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")
    private let checkView = NSImageView()
    private var dimensionOverride: String?

    var isSelectedPreset: Bool = false {
        didSet { updateAppearance() }
    }

    init(preset: BrowserViewportPreset) {
        self.preset = preset
        super.init(frame: NSRect(x: 0, y: 0, width: 260, height: 28))
        title = ""
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 6
        setButtonType(.momentaryChange)
        translatesAutoresizingMaskIntoConstraints = false

        iconView.image = NSImage(systemSymbolName: preset.symbolName, accessibilityDescription: nil)
        iconView.symbolConfiguration = .init(pointSize: 12, weight: .medium)
        iconView.imageScaling = .scaleProportionallyDown

        nameLabel.font = .systemFont(ofSize: 12, weight: .medium)
        nameLabel.lineBreakMode = .byTruncatingTail

        detailLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        detailLabel.alignment = .right
        detailLabel.setContentHuggingPriority(.required, for: .horizontal)

        checkView.image = NSImage(systemSymbolName: "checkmark", accessibilityDescription: nil)
        checkView.symbolConfiguration = .init(pointSize: 10.5, weight: .semibold)
        checkView.imageScaling = .scaleProportionallyDown
        checkView.isHidden = true

        for subview in [iconView, nameLabel, detailLabel, checkView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 28),

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 16),
            iconView.heightAnchor.constraint(equalToConstant: 16),

            nameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            detailLabel.leadingAnchor.constraint(greaterThanOrEqualTo: nameLabel.trailingAnchor, constant: 8),
            detailLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            checkView.leadingAnchor.constraint(equalTo: detailLabel.trailingAnchor, constant: 6),
            checkView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            checkView.centerYAnchor.constraint(equalTo: centerYAnchor),
            checkView.widthAnchor.constraint(equalToConstant: 12),
            checkView.heightAnchor.constraint(equalToConstant: 12),
        ])

        refreshLocalization()
        updateAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        bounds.contains(convert(point, from: superview)) ? self : nil
    }

    override func updateLayer() {
        super.updateLayer()
        updateAppearance()
    }

    func setDimensionOverride(_ value: String?) {
        dimensionOverride = value
        refreshLocalization()
    }

    func refreshLocalization() {
        let name = preset.title
        let detail: String
        if let dimensionOverride {
            detail = dimensionOverride
        } else if let base = preset.baseDimensions {
            detail = "\(base.width)×\(base.height)"
        } else {
            detail = String(localized: "Fills pane")
        }
        nameLabel.stringValue = name
        detailLabel.stringValue = detail
        setAccessibilityLabel("\(name), \(detail)")
    }

    private func updateAppearance() {
        if isSelectedPreset {
            effectiveAppearance.performAsCurrentDrawingAppearance {
                layer?.backgroundColor = Theme.accent.withAlphaComponent(0.14).cgColor
            }
            iconView.contentTintColor = Theme.accent
            nameLabel.textColor = .labelColor
            detailLabel.textColor = .secondaryLabelColor
            checkView.contentTintColor = Theme.accent
            checkView.isHidden = false
            setAccessibilityValue(String(localized: "Selected"))
        } else {
            layer?.backgroundColor = NSColor.clear.cgColor
            iconView.contentTintColor = .secondaryLabelColor
            nameLabel.textColor = .labelColor
            detailLabel.textColor = .tertiaryLabelColor
            checkView.isHidden = true
            setAccessibilityValue(nil)
        }
    }
}
