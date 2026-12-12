//
//  SettingsSidebar.swift
//  zshell
//

import AppKit
import Combine
import QuartzCore

/// Categories and setting search share native buttons so keyboard and
/// accessibility activation follow the same path as a click.
final class SettingsSidebarViewController: NSViewController, NSSearchFieldDelegate {
    private static let rowInset: CGFloat = 12

    var onSelect: ((SettingsCategory) -> Void)?
    var onSelectResult: ((SettingsSearchResult) -> Void)?
    var onSearchResultsChanged: (([SettingsSearchResult]) -> Void)?

    private let searchField = NSSearchField()
    private let searchBackground = SettingsGlassBackground(cornerRadius: 17)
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
    private var focusPulse = SettingsSidebarFocusPulse()
    private var isUpdatingSelection = false

    var isSearching: Bool {
        !searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    override func loadView() {
        let container = NSVisualEffectView()
        container.material = .sidebar
        container.blendingMode = .behindWindow
        container.state = .followsWindowActiveState

        searchField.cell = SettingsSearchFieldCell(textCell: "")
        searchField.controlSize = .regular
        searchField.isBezeled = true
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 13)
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.delegate = self

        categoryStack.orientation = .vertical
        categoryStack.alignment = .leading
        categoryStack.spacing = 20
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
            group.spacing = 5
            group.setCustomSpacing(7, after: header)
            categoryStack.addArrangedSubview(group)
            group.widthAnchor.constraint(equalTo: categoryStack.widthAnchor).isActive = true
            header.leadingAnchor.constraint(equalTo: group.leadingAnchor, constant: 10).isActive = true
            header.trailingAnchor.constraint(lessThanOrEqualTo: group.trailingAnchor, constant: -10).isActive = true
            for row in groupRows {
                row.widthAnchor.constraint(equalTo: group.widthAnchor).isActive = true
                let category = row.category
                row.onActivate = { [weak self] in self?.activate(category) }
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
        scroll.contentView.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scaleItems = { [weak self] motion in
            guard let self else { return }
            if isSearching {
                motion.applyRows(resultRows, as: .sidebar)
            } else {
                for header in headers.values { motion.apply(header, as: .section) }
                motion.applyRows(rows, as: .sidebar)
            }
            if !selectionBackground.isHidden { motion.apply(selectionBackground.surface, as: .sidebar) }
        }
        scroll.documentView = document
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentView.postsBoundsChangedNotifications = true
        focusPulse.observeScrollOffset(scroll.contentView.bounds.minY)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollBoundsChanged(_:)),
            name: NSView.boundsDidChangeNotification,
            object: scroll.contentView
        )

        searchBackground.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(searchBackground)
        for subview in [searchField, scroll] as [NSView] {
            subview.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(subview)
        }
        NSLayoutConstraint.activate([
            searchBackground.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.rowInset),
            searchBackground.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Self.rowInset),
            searchBackground.topAnchor.constraint(equalTo: container.safeAreaLayoutGuide.topAnchor, constant: 12),
            searchBackground.heightAnchor.constraint(equalToConstant: 34),
            searchField.leadingAnchor.constraint(equalTo: searchBackground.leadingAnchor, constant: 8),
            searchField.trailingAnchor.constraint(equalTo: searchBackground.trailingAnchor, constant: -8),
            searchField.centerYAnchor.constraint(equalTo: searchBackground.centerYAnchor),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: searchBackground.bottomAnchor, constant: 18),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
            document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor, constant: Self.rowInset),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor, constant: -Self.rowInset),
            stack.topAnchor.constraint(equalTo: document.topAnchor, constant: 4),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor, constant: -12),
            categoryStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
            resultStack.widthAnchor.constraint(equalTo: stack.widthAnchor),
            noResultsLabel.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        view = container
        refreshLanguage()
        Publishers.Merge4(
            AppSettings.shared.objectWillChange,
            Publishers.Merge3(
                Updater.shared.$automaticallyChecksForUpdates,
                Updater.shared.$allowsAutomaticUpdates,
                Updater.shared.$automaticallyDownloadsUpdates
            ).map { _ in () },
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
            self.selectionBackground.refreshMaterial()
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                self.focusPulse.reset()
                self.updateSelection()
            }
            if self.isSearching { self.updateSearchResults(onlyIfChanged: true) }
        }
        .store(in: &observations)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        updateEmphasis()
        revealSelection()
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowKeyStateChanged(_:)),
                name: name,
                object: view.window
            )
        }
    }

    override func viewDidLayout() {
        super.viewDidLayout()
        guard !isUpdatingSelection,
            let row = (isSearching ? resultRows : rows).first(where: { $0.isSelectedRow })
        else { return }
        // A resize can expose more rows without a scroll notification.
        if focusPulse.isRaised { updateFocus(animated: false) }
        updateSelectionBackground(for: row, animated: false, layout: false, onlyIfFrameChanged: true)
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        // Removing every observer also unregisters the search field's delegate.
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.removeObserver(self, name: name, object: view.window)
        }
        focusPulse.reset()
        updateSelection()
        selectionBackground.cancelAnimations()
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
        updateSelection(animated: animated && focusPulse.isRaised)
        if !focusPulse.isRaised { revealSelection() }
    }

    func select(_ result: SettingsSearchResult, animated: Bool) {
        selected = result.category
        selectedResult = resultID(result)
        updateSelection(animated: animated && focusPulse.isRaised)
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
        focusPulse.reset()
        searchResults = results
        for row in resultRows {
            resultStack.removeArrangedSubview(row)
            row.removeFromSuperview()
        }
        resultRows = searchResults.map { result in
            let row = SettingsSidebarRow(result: result)
            row.onActivate = { [weak self] in self?.activate(result) }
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
        if !isSearching { revealSelection() }
        updateEmphasis()
        onSearchResultsChanged?(searchResults)
    }

    private func revealSelection() {
        guard !isSearching, let row = rows.first(where: { $0.isSelectedRow }) else { return }
        row.scrollToVisible(row.bounds.insetBy(dx: 0, dy: -Self.rowInset))
    }

    private func updateSelection(animated: Bool = false) {
        for row in rows { row.isSelectedRow = row.category == selected }
        for (row, result) in zip(resultRows, searchResults) {
            row.isSelectedRow = resultID(result) == selectedResult
        }
        updateFocus(animated: animated)
        let activeRows = isSearching ? resultRows : rows
        guard let row = activeRows.first(where: { $0.isSelectedRow }) else {
            selectionBackground.isHidden = true
            selectionBackground.cancelAnimations()
            return
        }
        updateSelectionBackground(for: row, animated: animated)
    }

    private func updateSelectionBackground(
        for row: SettingsSidebarRow, animated: Bool, layout: Bool = true, onlyIfFrameChanged: Bool = false
    ) {
        isUpdatingSelection = true
        defer { isUpdatingSelection = false }
        if layout { view.layoutSubtreeIfNeeded() }
        guard let document = scroll.documentView else { return }
        var frame = row.convert(row.bounds, to: document)
        if focusPulse.isRaised {
            let visibleRect = scroll.contentView.convert(scroll.contentView.bounds, to: document)
            frame.origin.x = visibleRect.minX
            frame.size.width = visibleRect.width
        }
        guard !onlyIfFrameChanged || frame != selectionBackground.frame else { return }
        selectionBackground.setSelectionFrame(
            frame, raised: focusPulse.isRaised, glowColor: row.category.iconColor, animated: animated
        )
        scroll.updateScale()
    }

    private func activate(_ category: SettingsCategory) {
        focusPulse.select(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        onSelect?(category)
    }

    private func activate(_ result: SettingsSearchResult) {
        focusPulse.select(reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        onSelectResult?(result)
    }

    @objc private func scrollBoundsChanged(_ notification: Notification) {
        let wasRaised = focusPulse.isRaised
        focusPulse.observeScrollOffset(scroll.contentView.bounds.minY)
        if focusPulse.isRaised != wasRaised { updateSelection(animated: true) }
    }

    private func updateFocus(animated: Bool) {
        let searching = isSearching
        let activeRows = searching ? resultRows : rows
        let center = focusPulse.isRaised ? activeRows.firstIndex(where: { $0.isSelectedRow }) : nil
        for (index, row) in activeRows.enumerated() {
            let depth = center.map { min(1, CGFloat(abs(index - $0)) / 4) } ?? 0
            setFocus(row, radius: depth * 2.9, opacity: 1 - depth * 0.46, animated: animated)
        }
        for header in headers.values {
            setFocus(header, radius: center != nil && !searching ? 1.6 : 0, opacity: 0.56, animated: animated)
        }
        if searching {
            for row in rows { setFocus(row, radius: 0, opacity: 1, animated: false) }
        }
    }

    private func setFocus(_ view: NSView, radius: CGFloat, opacity: CGFloat, animated: Bool) {
        let key = "settings.sidebar.focus"
        let name = "settingsBlur"
        let previous = view.layer?.filters?.first as? CIFilter
        // Searching can produce hundreds of buttons. Keep the filter off the document and offscreen rows.
        guard radius > 0, view.bounds.intersects(view.visibleRect) else {
            guard previous?.name == name, let layer = view.layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.removeAnimation(forKey: key)
            layer.filters = nil
            layer.opacity = 1
            CATransaction.commit()
            return
        }
        guard previous?.value(forKey: kCIInputRadiusKey) as? CGFloat != radius else { return }
        view.wantsLayer = true
        view.layerUsesCoreImageFilters = true
        guard let layer = view.layer, let blur = CIFilter(name: "CIGaussianBlur") else { return }
        let current = layer.presentation() ?? layer
        let start = (current.filters?.first as? CIFilter)?.value(forKey: kCIInputRadiusKey) as? CGFloat ?? 0
        let alpha = current.opacity
        blur.name = name
        blur.setValue(radius, forKey: kCIInputRadiusKey)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.filters = [blur]
        layer.opacity = Float(opacity)
        layer.removeAnimation(forKey: key)
        if animated {
            let focus = CABasicAnimation(keyPath: "filters.\(name).inputRadius")
            focus.fromValue = start
            focus.toValue = radius
            focus.duration = 0.18
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = alpha
            fade.toValue = opacity
            fade.duration = focus.duration
            let group = CAAnimationGroup()
            group.animations = [focus, fade]
            group.duration = focus.duration
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(group, forKey: key)
        }
        CATransaction.commit()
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

private final class SettingsSearchFieldCell: NSSearchFieldCell {
    override init(textCell string: String) {
        super.init(textCell: string)
        isEditable = true
        isSelectable = true
        isScrollable = true
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
        drawInterior(withFrame: cellFrame, in: controlView)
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

private struct SettingsSidebarFocusPulse {
    private(set) var isRaised = false
    private var lastScrollOffset: CGFloat?

    mutating func select(reduceMotion: Bool) {
        isRaised = !reduceMotion
    }

    mutating func reset() {
        isRaised = false
    }

    mutating func observeScrollOffset(_ offset: CGFloat) {
        if let lastScrollOffset, abs(offset - lastScrollOffset) > 0.5 { isRaised = false }
        lastScrollOffset = offset
    }
}

private final class SettingsSidebarSelectionView: NSView {
    let surface = NSView()
    private let material: NSView
    private let glow = CAGradientLayer()
    private let outline = CAShapeLayer()
    private let trailingFade = CAGradientLayer()
    private var isRaised = false
    private var glowColor: NSColor = .systemGray

    override init(frame: NSRect) {
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            glass.cornerRadius = 8
            material = glass
        } else {
            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.blendingMode = .withinWindow
            effect.state = .active
            material = effect
        }
        super.init(frame: frame)
        wantsLayer = true
        surface.wantsLayer = true
        material.wantsLayer = true
        surface.addSubview(material)
        addSubview(surface)
        surface.layer?.addSublayer(glow)
        surface.layer?.mask = outline
        surface.layer?.masksToBounds = true
        outline.mask = trailingFade
        glow.type = .radial
        glow.locations = [0, NSNumber(value: 2.0 / 88), NSNumber(value: 45.0 / 88), 1]
        trailingFade.startPoint = NSPoint(x: 0, y: 0.5)
        trailingFade.endPoint = NSPoint(x: 1, y: 0.5)
        trailingFade.locations = [0, 0.72, 1]
        setAccessibilityElement(false)
        refreshMaterial()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setSelectionFrame(_ frame: NSRect, raised: Bool, glowColor: NSColor, animated: Bool) {
        let previousPath = outline.presentation()?.path ?? outline.path
        let previousFade = trailingFade.presentation()?.colors ?? trailingFade.colors
        let shapeChanged = isRaised != raised || bounds.size != frame.size
        isRaised = raised
        self.glowColor = glowColor
        refreshMaterial()
        setFrame(frame, animated: animated)
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, shapeChanged, let previousPath else {
            if !animated || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                outline.removeAllAnimations()
                trailingFade.removeAllAnimations()
            }
            return
        }
        let shape = CASpringAnimation(perceptualDuration: raised ? 0.32 : 0.56, bounce: 0)
        shape.keyPath = "path"
        shape.fromValue = previousPath
        shape.toValue = outline.path
        shape.duration = shape.settlingDuration
        outline.add(shape, forKey: "settings.selection.outline")
        let fade = CABasicAnimation(keyPath: "colors")
        fade.fromValue = previousFade
        fade.toValue = trailingFade.colors
        fade.duration = shape.duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        trailingFade.add(fade, forKey: "settings.selection.fade")
    }

    func setFrame(_ frame: NSRect, animated: Bool) {
        let animated = animated && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        isHidden = false
        let current = layer?.presentation()?.frame ?? self.frame
        let frameChanged = frame != self.frame
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.frame = frame
        layoutSurface()
        CATransaction.commit()
        guard frameChanged || !animated else { return }
        guard animated, let layer, !current.isEmpty
        else {
            layer?.removeAnimation(forKey: SelectionMotion.key)
            return
        }

        SelectionMotion.move(layer, from: current, to: frame)
    }

    func cancelAnimations() {
        layer?.removeAnimation(forKey: SelectionMotion.key)
        outline.removeAllAnimations()
        trailingFade.removeAllAnimations()
    }

    func refreshMaterial() {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        material.isHidden = reduceTransparency
        effectiveAppearance.performAsCurrentDrawingAppearance {
            surface.layer?.backgroundColor = reduceTransparency ? NSColor.controlBackgroundColor.cgColor : nil
            let center = glowColor.withAlphaComponent(dark ? 0.28 : 0.20).cgColor
            glow.colors = [center, center, glowColor.withAlphaComponent(dark ? 0.10 : 0.06).cgColor, NSColor.clear.cgColor]
        }
        if #available(macOS 27, *), let glass = material as? NSGlassEffectView {
            glass.effectIsInteractive = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        }
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layoutSurface()
        CATransaction.commit()
    }

    private func layoutSurface() {
        surface.frame = bounds
        material.frame = surface.bounds
        outline.frame = surface.bounds
        trailingFade.frame = surface.bounds
        glow.frame = surface.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        glow.startPoint = NSPoint(x: 0.14, y: 0.5)
        glow.endPoint = NSPoint(x: 0.14 + 88 / bounds.width, y: 0.5 + 88 / surface.bounds.height)
        let radius: CGFloat = isRaised ? 9 : 8
        if #available(macOS 26, *), let glass = material as? NSGlassEffectView { glass.cornerRadius = radius }
        let opening: CGFloat = isRaised ? 1 : 0
        let end = radius - opening * 42
        let curveWidth = min(radius + opening * 32, max(radius, bounds.width * 0.36))
        let left = bounds.minX, right = bounds.maxX
        let top = bounds.minY, bottom = bounds.maxY
        let path = CGMutablePath()
        path.move(to: NSPoint(x: right, y: top + end))
        path.addQuadCurve(to: NSPoint(x: right - curveWidth, y: top), control: NSPoint(x: right, y: top))
        path.addLine(to: NSPoint(x: left + radius, y: top))
        path.addQuadCurve(to: NSPoint(x: left, y: top + radius), control: NSPoint(x: left, y: top))
        path.addLine(to: NSPoint(x: left, y: bottom - radius))
        path.addQuadCurve(to: NSPoint(x: left + radius, y: bottom), control: NSPoint(x: left, y: bottom))
        path.addLine(to: NSPoint(x: right - curveWidth, y: bottom))
        path.addQuadCurve(to: NSPoint(x: right, y: bottom - end), control: NSPoint(x: right, y: bottom))
        path.closeSubpath()
        outline.path = path
        trailingFade.colors = [NSColor.black.cgColor, NSColor.black.cgColor, NSColor.black.withAlphaComponent(isRaised ? 0 : 1).cgColor]
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshMaterial()
    }
}

/// A full-width category or search result. Category colors stay recognizable
/// while selection emphasis follows the window's key state.
private final class SettingsSidebarRow: SettingsHoverButton {
    let category: SettingsCategory
    var onActivate: (() -> Void)?
    var onMove: ((Int) -> Void)?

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
        titleLabel = NSTextField(wrappingLabelWithString: result?.title ?? category.title)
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
        titleLabel.isSelectable = false
        titleLabel.maximumNumberOfLines = 2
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
            heightAnchor.constraint(greaterThanOrEqualToConstant: subtitleLabel == nil ? SettingsMetrics.sidebarRowHeight : 48),
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            iconView.centerYAnchor.constraint(equalTo: labels.centerYAnchor),
            labels.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 10),
            labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
            labels.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 6),
            labels.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -6),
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

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        iconView.playMotion()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isEnabled, !isSelectedRow, isHovered || isHighlighted else { return }
        NSColor.labelColor.withAlphaComponent(isHighlighted ? 0.08 : 0.035).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 8, yRadius: 8).fill()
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

    @objc private func invoke() {
        iconView.playMotion()
        onActivate?()
    }

    private func updateTint() {
        titleLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        titleLabel.textColor = isSelectedRow ? .controlAccentColor : .labelColor
        subtitleLabel?.textColor = .secondaryLabelColor
    }
}
