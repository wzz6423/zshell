//
//  SettingsSidebar.swift
//  zshell
//

import AppKit
import Combine
import CoreImage
import QuartzCore

/// Categories and setting search share native buttons so keyboard and
/// accessibility activation follow the same path as a click.
final class SettingsSidebarViewController: NSViewController, NSSearchFieldDelegate {
    private static let rowInset: CGFloat = 12

    var onSelect: ((SettingsCategory) -> Void)?
    var onSelectResult: ((SettingsSearchResult) -> Void)?
    var onSearchResultsChanged: (([SettingsSearchResult]) -> Void)?

    private let searchField = NSSearchField()
    private let scroll = SettingsScrollView(frame: .zero)
    private let categoryStack = NSStackView()
    private let resultStack = NSStackView()
    private let noResultsLabel = NSTextField(wrappingLabelWithString: "")
    private let selectionBackground = SettingsSidebarSelectionView()
    private let rows = SettingsSidebarSection.allCases.flatMap { section in
        section.categories.map { SettingsSidebarRow(category: $0) }
    }
    private var headers: [SettingsSidebarSection: NSTextField] = [:]
    private var resultRows: [SettingsSidebarRow] = []
    private var selected: SettingsCategory?
    private var selectedResult: String?
    private(set) var searchResults: [SettingsSearchResult] = []
    private var observations: Set<AnyCancellable> = []
    private var focusResetWorkItem: DispatchWorkItem?
    private var selectionFocusID: UUID?

    var isSearching: Bool {
        !searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    override func loadView() {
        let container = NSVisualEffectView()
        container.material = .sidebar
        container.blendingMode = .behindWindow
        container.state = .followsWindowActiveState

        searchField.controlSize = .regular
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.delegate = self

        categoryStack.orientation = .vertical
        categoryStack.alignment = .leading
        categoryStack.spacing = 16
        for section in SettingsSidebarSection.allCases {
            let header = NSTextField(labelWithString: section.title)
            header.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            header.textColor = .secondaryLabelColor
            header.lineBreakMode = .byTruncatingTail
            headers[section] = header

            let groupRows = rows.filter { section.categories.contains($0.category) }
            let group = NSStackView(views: [header] + groupRows)
            group.orientation = .vertical
            group.alignment = .leading
            group.spacing = 2
            group.setCustomSpacing(5, after: header)
            categoryStack.addArrangedSubview(group)
            group.widthAnchor.constraint(equalTo: categoryStack.widthAnchor).isActive = true
            header.leadingAnchor.constraint(equalTo: group.leadingAnchor, constant: 8).isActive = true
            header.trailingAnchor.constraint(lessThanOrEqualTo: group.trailingAnchor, constant: -8).isActive = true
            for row in groupRows {
                row.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
                row.onActivate = { [weak self] in self?.onSelect?(row.category) }
                row.onMove = { [weak self, weak row] offset in
                    guard let row else { return }
                    self?.move(from: row, by: offset)
                }
            }
        }

        resultStack.orientation = .vertical
        resultStack.alignment = .leading
        resultStack.spacing = 2
        resultStack.isHidden = true

        noResultsLabel.font = .systemFont(ofSize: NSFont.systemFontSize)
        noResultsLabel.textColor = .secondaryLabelColor
        noResultsLabel.alignment = .center
        noResultsLabel.isHidden = true

        let stack = NSStackView(views: [categoryStack, resultStack, noResultsLabel])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 0
        stack.detachesHiddenViews = true
        let document = SettingsSidebarDocumentView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(selectionBackground)
        document.addSubview(stack)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false

        for subview in [searchField, scroll] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            searchField.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.rowInset),
            searchField.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Self.rowInset),
            searchField.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 12),
            searchField.heightAnchor.constraint(equalToConstant: 28),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 16),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: Self.rowInset),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -Self.rowInset),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -12),
            categoryStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
            resultStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
            noResultsLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        view = container
        refreshLanguage()
        Publishers.Merge4(
            AppSettings.shared.objectWillChange,
            Updater.shared.objectWillChange,
            NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification)
                .map { _ in () },
            SettingsVisibility.recommendationsDidChange
        )
        .merge(
            with: NotificationCenter.default.publisher(for: NSColor.systemColorsDidChangeNotification)
                .map { _ in () }
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            guard let self else { return }
            for row in self.rows + self.resultRows { row.needsDisplay = true }
            if self.isSearching { self.updateSearchResults(onlyIfChanged: true) }
        }
        .store(in: &observations)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updateEmphasis()
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowKeyStateChanged(_:)),
                name: name,
                object: view.window
            )
        }
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        // Removing every observer also unregisters the search field's delegate.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: view.window)
        }
        focusResetWorkItem?.cancel()
        focusResetWorkItem = nil
        selectionFocusID = nil
        for row in rows + resultRows { row.setFocusDepth(0, animated: false) }
    }

    func refreshLanguage() {
        searchField.placeholderString = String(localized: "Search Settings")
        searchField.setAccessibilityLabel(String(localized: "Search Settings"))
        noResultsLabel.stringValue = String(localized: "No Settings Found")
        for (section, label) in headers { label.stringValue = section.title }
        rows.forEach { $0.refreshLanguage() }
        updateSearchResults()
    }

    func select(_ category: SettingsCategory, animated: Bool) {
        selected = category
        selectedResult = nil
        updateSelection(animated: animated)
    }

    func select(_ result: SettingsSearchResult, animated: Bool) {
        selected = result.category
        selectedResult = resultID(result)
        updateSelection(animated: animated)
    }

    func clearSearch() {
        guard !searchField.stringValue.isEmpty else { return }
        searchField.stringValue = ""
        selectedResult = nil
        updateSearchResults()
    }

    func focusSearch() {
        view.window?.makeFirstResponder(searchField)
    }

    func controlTextDidChange(_ notification: Notification) {
        updateSearchResults()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.moveDown(_:)) {
            guard let first = isSearching ? resultRows.first : rows.first else { return true }
            view.window?.makeFirstResponder(first)
            first.scrollToVisible(first.bounds)
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)), isSearching {
            clearSearch()
            return true
        }
        return false
    }

    private func updateSearchResults(onlyIfChanged: Bool = false) {
        let results = isSearching ? SettingsSearchIndex.results(for: searchField.stringValue) : []
        guard !onlyIfChanged || results != searchResults else { return }
        searchResults = results
        for row in resultRows {
            resultStack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        resultRows = searchResults.map { result in
            let row = SettingsSidebarRow(result: result)
            row.onActivate = { [weak self] in self?.onSelectResult?(result) }
            row.onMove = { [weak self, weak row] offset in
                guard let row else { return }
                self?.move(from: row, by: offset)
            }
            resultStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: resultStack.widthAnchor).isActive = true
            return row
        }
        if !searchResults.contains(where: { resultID($0) == selectedResult }) {
            selectedResult = nil
        }
        categoryStack.isHidden = isSearching
        resultStack.isHidden = !isSearching || searchResults.isEmpty
        noResultsLabel.isHidden = !isSearching || !searchResults.isEmpty
        updateSelection()
        updateEmphasis()
        onSearchResultsChanged?(searchResults)
    }

    private func updateSelection(animated: Bool = false) {
        for row in rows { row.isSelectedRow = row.category == selected }
        for (row, result) in zip(resultRows, searchResults) {
            row.isSelectedRow = resultID(result) == selectedResult
        }
        let activeRows = isSearching ? resultRows : rows
        let focusedRow = activeRows.first { $0.isSelectedRow }
        guard animated, let focusedRow, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            resetSelectionFocus(to: focusedRow, animated: false)
            return
        }

        focusResetWorkItem?.cancel()
        selectionFocusID = UUID()
        updateFocus(on: focusedRow, rows: activeRows, animated: true)
        updateSelectionBackground(for: focusedRow, raised: true, animated: true)
        let focusID = selectionFocusID
        let reset = DispatchWorkItem { [weak self, weak focusedRow] in
            guard let self, self.selectionFocusID == focusID else { return }
            self.selectionFocusID = nil
            for row in self.rows + self.resultRows { row.setFocusDepth(0, animated: true) }
            if let focusedRow { self.updateSelectionBackground(for: focusedRow, raised: false, animated: true) }
        }
        focusResetWorkItem = reset
        DispatchQueue.main.asyncAfter(deadline: .now() + SettingsNavigationMotion.sidebarFocusDuration, execute: reset)
    }

    private func resetSelectionFocus(to row: SettingsSidebarRow?, animated: Bool) {
        focusResetWorkItem?.cancel()
        focusResetWorkItem = nil
        selectionFocusID = nil
        for candidate in rows + resultRows { candidate.setFocusDepth(0, animated: animated) }
        if let row {
            updateSelectionBackground(for: row, raised: false, animated: animated)
        } else {
            selectionBackground.isHidden = true
        }
    }

    private func updateFocus(on focusedRow: SettingsSidebarRow, rows: [SettingsSidebarRow], animated: Bool) {
        guard let center = rows.firstIndex(where: { $0 === focusedRow }) else { return }
        for (index, row) in rows.enumerated() {
            row.setFocusDepth(SettingsNavigationMotion.focusDepth(distance: abs(index - center)), animated: animated)
        }
    }

    private func updateSelectionBackground(for row: SettingsSidebarRow, raised: Bool, animated: Bool) {
        view.layoutSubtreeIfNeeded()
        guard let document = scroll.documentView else { return }
        var frame = row.convert(row.bounds, to: document)
        if raised {
            frame.origin.x = document.bounds.minX
            frame.size.width = document.bounds.width
        }
        selectionBackground.setFrame(frame, animated: animated)
    }

    private func move(from row: SettingsSidebarRow, by offset: Int) {
        let visibleRows = isSearching ? resultRows : rows
        guard let index = visibleRows.firstIndex(where: { $0 === row }) else { return }
        let next = index + offset
        guard visibleRows.indices.contains(next) else {
            if next < 0 { focusSearch() }
            return
        }
        let nextRow = visibleRows[next]
        view.window?.makeFirstResponder(nextRow)
        nextRow.scrollToVisible(nextRow.bounds)
        nextRow.performClick(nil)
    }

    private func resultID(_ result: SettingsSearchResult) -> String {
        [result.category.rawValue, result.section ?? "", result.rowIdentifier ?? result.title].joined(separator: "\u{1f}")
    }

    @objc private func windowKeyStateChanged(_ notification: Notification) {
        updateEmphasis()
    }

    private func updateEmphasis() {
        let emphasized = view.window?.isKeyWindow ?? false
        for row in rows + resultRows { row.isEmphasized = emphasized }
    }
}

private enum SettingsSidebarSection: CaseIterable {
    case basics, workspace, tools, permissions, other, about

    var title: String {
        switch self {
        case .basics: String(localized: "Basics")
        case .workspace: String(localized: "Workspace")
        case .tools: String(localized: "AI & Tools")
        case .permissions: String(localized: "Permissions")
        case .other: String(localized: "Other")
        case .about: String(localized: "About")
        }
    }

    var categories: [SettingsCategory] {
        switch self {
        case .basics: [.general, .appearance, .shortcuts]
        case .workspace: [.terminal, .editor, .browser]
        case .tools: [.automation]
        case .permissions: [.permissions]
        case .other: [.recommendations]
        case .about: [.updates]
        }
    }
}

private final class SettingsSidebarDocumentView: NSView {
    override var isFlipped: Bool { true }
}

private final class SettingsSidebarSelectionView: NSView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setFrame(_ frame: NSRect, animated: Bool) {
        isHidden = false
        guard frame != self.frame else { return }
        let current = layer?.presentation()?.frame ?? self.frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.frame = frame
        CATransaction.commit()
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            let layer, !current.isEmpty
        else {
            layer?.removeAnimation(forKey: "settings.selection.frame")
            return
        }

        let position = CABasicAnimation(keyPath: "position")
        position.fromValue = NSValue(point: NSPoint(x: current.midX, y: current.midY))
        position.toValue = NSValue(point: NSPoint(x: frame.midX, y: frame.midY))
        let size = CABasicAnimation(keyPath: "bounds.size")
        size.fromValue = NSValue(size: current.size)
        size.toValue = NSValue(size: frame.size)
        let animation = CAAnimationGroup()
        animation.animations = [position, size]
        animation.duration = SettingsNavigationMotion.selectionDuration
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "settings.selection.frame")
    }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let path = NSBezierPath(roundedRect: rect, xRadius: 8, yRadius: 8)
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        NSColor.controlAccentColor.withAlphaComponent(dark ? 0.15 : 0.09).setFill()
        path.fill()
        NSColor.controlAccentColor.withAlphaComponent(dark ? 0.24 : 0.17).setStroke()
        path.lineWidth = 0.6
        path.stroke()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// A full-width category or search result. Category colors stay recognizable
/// while selection emphasis follows the window's key state.
private final class SettingsSidebarRow: NSButton {
    let category: SettingsCategory
    var onActivate: (() -> Void)?
    var onMove: ((Int) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?
    private var focusDepth: CGFloat = 0

    var isSelectedRow = false {
        didSet {
            guard isSelectedRow != oldValue else { return }
            needsDisplay = true
            updateTint()
            setAccessibilityValue(isSelectedRow)
        }
    }

    var isEmphasized = false {
        didSet {
            guard isEmphasized != oldValue else { return }
            needsDisplay = true
            updateTint()
        }
    }

    private let iconView: SettingsIconView
    private let titleLabel: NSTextField
    private let subtitleLabel: NSTextField?

    init(category: SettingsCategory, result: SettingsSearchResult? = nil) {
        self.category = category
        iconView = SettingsIconView(
            symbolName: category.symbolName,
            color: category.iconColor,
            size: SettingsMetrics.sidebarSymbolWidth
        )
        titleLabel = NSTextField(labelWithString: result?.title ?? category.title)
        subtitleLabel = result.map {
            NSTextField(labelWithString: [category.title, $0.section].compactMap { $0 }.joined(separator: " · "))
        }
        super.init(frame: .zero)

        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(titleLabel.stringValue)
        setAccessibilityValue(false)
        if let subtitleLabel { setAccessibilityHelp(subtitleLabel.stringValue) }
        target = self
        action = #selector(invoke)

        titleLabel.font = SettingsMetrics.rowTitleFont
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setAccessibilityElement(false)
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if let subtitleLabel {
            subtitleLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            subtitleLabel.lineBreakMode = .byTruncatingTail
            subtitleLabel.setAccessibilityElement(false)
            subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        let labels = NSStackView(views: [titleLabel] + (subtitleLabel.map { [$0] } ?? []))
        labels.orientation = .vertical
        labels.alignment = .leading
        labels.spacing = 2
        titleLabel.widthAnchor.constraint(equalTo: labels.widthAnchor).isActive = true
        subtitleLabel?.widthAnchor.constraint(equalTo: labels.widthAnchor).isActive = true

        for subview in [iconView, labels] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            addSubview(subview)
        }
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: subtitleLabel == nil ? SettingsMetrics.sidebarRowHeight : 48),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor, constant: SettingsMetrics.rowIconBaselineOffset),
            labels.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        updateTint()
    }

    convenience init(result: SettingsSearchResult) {
        self.init(category: result.category, result: result)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var acceptsFirstResponder: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds }

    override func updateTrackingAreas() {
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let tracking = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
        hoverTrackingArea = tracking
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        iconView.playMotion()
    }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
    }

    override func keyDown(with event: NSEvent) {
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            if event.keyCode == 125 { onMove?(1); return }
            if event.keyCode == 126 { onMove?(-1); return }
            if event.keyCode == 36 { performClick(nil); return }
        }
        super.keyDown(with: event)
    }

    func refreshLanguage() {
        guard subtitleLabel == nil else { return }
        titleLabel.stringValue = category.title
        setAccessibilityLabel(category.title)
    }

    func setFocusDepth(_ depth: CGFloat, animated: Bool) {
        let depth = min(1, max(0, depth))
        guard abs(depth - focusDepth) > 0.001 else { return }
        focusDepth = depth
        if depth > 0 {
            wantsLayer = true
            if let blur = CIFilter(name: "CIGaussianBlur") {
                blur.setValue(depth * 1.6, forKey: kCIInputRadiusKey as String)
                layer?.filters = [blur]
            }
            let alpha = Float(1 - depth * 0.46)
            if animated {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = layer?.presentation()?.opacity ?? layer?.opacity ?? 1
                fade.toValue = alpha
                fade.duration = 0.18
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer?.opacity = alpha
                layer?.add(fade, forKey: "settings.focus.depth")
            } else {
                layer?.opacity = alpha
            }
        } else {
            layer?.filters = nil
            layer?.removeAnimation(forKey: "settings.focus.depth")
            if animated, let layer {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = layer.presentation()?.opacity ?? layer.opacity
                fade.toValue = 1
                fade.duration = 0.36
                fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                layer.opacity = 1
                layer.add(fade, forKey: "settings.focus.depth")
                DispatchQueue.main.asyncAfter(deadline: .now() + fade.duration + 0.02) { [weak self, weak layer] in
                    guard let self, self.focusDepth == 0 else { return }
                    layer?.removeAnimation(forKey: "settings.focus.depth")
                    self.wantsLayer = false
                }
            } else {
                layer?.opacity = 1
                wantsLayer = false
            }
        }
    }

    @objc private func invoke() {
        onActivate?()
    }

    private func updateTint() {
        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: isSelectedRow ? .semibold : .regular)
        titleLabel.textColor = isSelectedRow && isEmphasized ? .controlAccentColor : .labelColor
        subtitleLabel?.textColor = .secondaryLabelColor
    }
}
