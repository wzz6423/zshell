//
//  FileContentSearchView.swift
//  zshell
//

import AppKit
import Combine
import SwiftUI

/// The Files panel's content-search surface, replacing the file tree while a
/// search is active: a search row (query, close), a compact option bar (case,
/// whole-word, regex, file filter toggle, stop), collapsible include/exclude
/// glob fields, the match count over the anchored root, and streamed results.
struct FileContentSearchPanelView: NSViewRepresentable {
    let model: FileContentSearchModel
    let fontScale: CGFloat
    let openResult: (FileContentSearchModel.Match) -> Void

    func makeNSView(context: Context) -> FileContentSearchPanel {
        let panel = FileContentSearchPanel()
        panel.configure(model: model, fontScale: fontScale, openResult: openResult)
        return panel
    }

    func updateNSView(_ panel: FileContentSearchPanel, context: Context) {
        panel.update(fontScale: fontScale, openResult: openResult)
    }
}

/// AppKit search surface driven by `FileContentSearchModel`. The panel
/// subscribes to the model itself, so streaming updates never re-render the
/// owning SwiftUI tree — the ~200 ms flush cadence lands directly here.
@MainActor
final class FileContentSearchPanel: NSView {
    private let searchField = NSTextField(string: "")
    private let caseButton = NSButton(title: "Aa", target: nil, action: nil)
    private let wholeWordButton = NSButton(title: "ab", target: nil, action: nil)
    private let regexButton = NSButton(title: ".*", target: nil, action: nil)
    private let filtersButton = NSButton(title: "", target: nil, action: nil)
    private let stopButton = NSButton(title: "", target: nil, action: nil)
    private let closeButton = NSButton(title: "", target: nil, action: nil)
    private let includeField = NSTextField(string: "")
    private let excludeField = NSTextField(string: "")
    private let filtersStack = NSStackView()
    private let statusLabel = NSTextField(labelWithString: "")
    private let rootLabel = NSTextField(labelWithString: "")
    private lazy var tableView = FileSearchResultTableView(
        onOpen: { [weak self] in
            self?.openSelected()
        },
        onCancel: { [weak self] in
            self?.closeRequested()
        })
    private let scrollView = SidebarListScrollView()

    private var model: FileContentSearchModel?
    private var openResult: ((FileContentSearchModel.Match) -> Void)?
    private var modelObserver: AnyCancellable?
    private var localizationObserver: AnyCancellable?
    private var fontScale: CGFloat = 1
    private var isFiltersExpanded = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setUpViews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func setUpViews() {
        let searchField = self.searchField
        searchField.bezelStyle = .roundedBezel
        searchField.usesSingleLineMode = true
        searchField.cell?.isScrollable = true
        searchField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        searchField.delegate = self

        // Recessed push-on/push-off buttons read as pressed when active,
        // matching compact editor search toggles while staying native AppKit.
        for (button, action) in [
            (caseButton, #selector(caseToggled)),
            (wholeWordButton, #selector(wholeWordToggled)),
            (regexButton, #selector(regexToggled)),
        ] {
            button.setButtonType(.pushOnPushOff)
            button.bezelStyle = .recessed
            button.controlSize = .small
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
            button.target = self
            button.action = action
        }

        let filtersButton = self.filtersButton
        filtersButton.cell = CenteredIconButtonCell(textCell: "")
        filtersButton.setButtonType(.momentaryPushIn)
        filtersButton.imagePosition = .imageOnly
        filtersButton.imageScaling = .scaleProportionallyDown
        filtersButton.isBordered = false
        filtersButton.target = self
        filtersButton.action = #selector(filtersToggled)

        let stopImage = NSImage(systemSymbolName: "stop.fill", accessibilityDescription: nil)
        let stopButton = self.stopButton
        stopButton.cell = CenteredIconButtonCell(textCell: "")
        stopButton.imagePosition = .imageOnly
        stopButton.imageScaling = .scaleProportionallyDown
        stopButton.image = stopImage
        stopButton.isBordered = false
        stopButton.contentTintColor = .secondaryLabelColor
        stopButton.target = self
        stopButton.action = #selector(stopClicked)
        stopButton.isHidden = true

        let closeButton = self.closeButton
        closeButton.cell = CenteredIconButtonCell(textCell: "")
        closeButton.imagePosition = .imageOnly
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: nil)
        closeButton.isBordered = false
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeClicked)

        for field in [includeField, excludeField] {
            field.bezelStyle = .roundedBezel
            field.usesSingleLineMode = true
            field.cell?.isScrollable = true
            field.lineBreakMode = .byTruncatingTail
            field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            field.delegate = self
        }

        let toggleGroup = NSStackView(views: [caseButton, wholeWordButton, regexButton])
        toggleGroup.orientation = .horizontal
        toggleGroup.spacing = 4
        toggleGroup.alignment = .centerY

        let actionGroup = NSStackView(views: [filtersButton, stopButton])
        actionGroup.orientation = .horizontal
        actionGroup.spacing = 4
        actionGroup.alignment = .centerY
        // The stop button only exists while a search runs; detaching keeps
        // it from reserving space when hidden.
        actionGroup.detachesHiddenViews = true

        // Keeping toggles and actions on a dedicated row preserves a usable
        // search field down to the minimum supported sidebar width (~180pt).
        let optionsRow = NSView()
        for view in [toggleGroup, actionGroup] {
            view.translatesAutoresizingMaskIntoConstraints = false
            optionsRow.addSubview(view)
        }
        NSLayoutConstraint.activate([
            toggleGroup.leadingAnchor.constraint(equalTo: optionsRow.leadingAnchor),
            toggleGroup.topAnchor.constraint(greaterThanOrEqualTo: optionsRow.topAnchor),
            toggleGroup.bottomAnchor.constraint(lessThanOrEqualTo: optionsRow.bottomAnchor),
            toggleGroup.centerYAnchor.constraint(equalTo: optionsRow.centerYAnchor),

            actionGroup.trailingAnchor.constraint(equalTo: optionsRow.trailingAnchor),
            actionGroup.leadingAnchor.constraint(greaterThanOrEqualTo: toggleGroup.trailingAnchor, constant: 6),
            actionGroup.topAnchor.constraint(greaterThanOrEqualTo: optionsRow.topAnchor),
            actionGroup.bottomAnchor.constraint(lessThanOrEqualTo: optionsRow.bottomAnchor),
            actionGroup.centerYAnchor.constraint(equalTo: optionsRow.centerYAnchor),

            filtersButton.widthAnchor.constraint(equalToConstant: 18),
            filtersButton.heightAnchor.constraint(equalToConstant: 18),
            stopButton.widthAnchor.constraint(equalToConstant: 18),
            stopButton.heightAnchor.constraint(equalToConstant: 18),
            closeButton.widthAnchor.constraint(equalToConstant: 18),
            closeButton.heightAnchor.constraint(equalToConstant: 18),
        ])

        filtersStack.orientation = .vertical
        filtersStack.spacing = 4
        filtersStack.alignment = .width
        filtersStack.addArrangedSubview(includeField)
        filtersStack.addArrangedSubview(excludeField)
        filtersStack.isHidden = true

        let controlsStack = NSStackView(views: [optionsRow, filtersStack])
        controlsStack.orientation = .vertical
        controlsStack.spacing = 5
        controlsStack.alignment = .width
        controlsStack.detachesHiddenViews = true

        let statusLabel = self.statusLabel
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let rootLabel = self.rootLabel
        rootLabel.textColor = .secondaryLabelColor
        rootLabel.lineBreakMode = .byTruncatingHead
        rootLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        // The tree's SwiftUI background shows through the results area.
        let scrollView = self.scrollView
        scrollView.useThinScrollers()
        scrollView.drawsBackground = false
        scrollView.documentView = tableView
        scrollView.applyMotion = { [weak self] motion in
            guard let self else { return }
            motion.applyRows(in: tableView)
        }
        tableView.dataSource = self
        tableView.delegate = self
        // A single click on a row opens the hit, the same way the file tree
        // opens a file; arrow-key selection stays non-committal.
        tableView.target = self
        tableView.action = #selector(rowClicked)

        for view in [searchField, closeButton, controlsStack, statusLabel, rootLabel, scrollView] {
            addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: closeButton.leadingAnchor, constant: -6),

            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            closeButton.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),

            controlsStack.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 5),
            controlsStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            controlsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),

            statusLabel.topAnchor.constraint(equalTo: controlsStack.bottomAnchor, constant: 7),
            statusLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            statusLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            rootLabel.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 1),
            rootLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            rootLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            scrollView.topAnchor.constraint(equalTo: rootLabel.bottomAnchor, constant: 5),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        applyFonts()
        refreshLanguage()
        updateFiltersButton()
        localizationObserver = NotificationCenter.default.publisher(for: AppLocalization.didChange)
            .sink { [weak self] _ in
                self?.refreshLanguage()
            }
    }

    func configure(
        model: FileContentSearchModel,
        fontScale: CGFloat,
        openResult: @escaping (FileContentSearchModel.Match) -> Void
    ) {
        self.model = model
        self.fontScale = fontScale
        self.openResult = openResult
        modelObserver = model.objectWillChange.sink { [weak self] _ in
            // The sink runs inside the model's willSet, before the published
            // values actually change; read them on the next pass.
            DispatchQueue.main.async { self?.syncFromModel() }
        }
        searchField.stringValue = model.query
        includeField.stringValue = model.includeGlobs
        excludeField.stringValue = model.excludeGlobs
        // Reveal saved filters on remount so active globs are never silently hidden.
        isFiltersExpanded = model.hasActiveFileFilters
        filtersStack.isHidden = !isFiltersExpanded
        applyFonts()
        refreshLanguage()
        syncFromModel()
        // Only a fresh activation focuses the field — a panel that remounts
        // because its tab came back into view must not steal focus.
        if model.consumeFocusRequest() {
            DispatchQueue.main.async {
                guard AppSettings.shared.isCommandEnabled(.searchFileContents), model.isActive else { return }
                self.window?.makeFirstResponder(self.searchField)
            }
        }
    }

    func update(
        fontScale: CGFloat,
        openResult: @escaping (FileContentSearchModel.Match) -> Void
    ) {
        self.openResult = openResult
        refreshLanguage()
        guard fontScale != self.fontScale else { return }
        self.fontScale = fontScale
        applyFonts()
        tableView.reloadData()
    }

    override func layout() {
        super.layout()
        // Keep the single results column as wide as the panel.
        tableView.sizeLastColumnToFit()
        scrollView.scheduleMotion()
    }

    override func cancelOperation(_ sender: Any?) {
        closeRequested()
    }

    private func refreshLanguage() {
        refreshScope()
        for (button, title) in [
            (caseButton, String(localized: "Match Case")),
            (wholeWordButton, String(localized: "Match Whole Word")),
            (regexButton, String(localized: "Use Regular Expression")),
            (filtersButton, String(localized: "Filter Files")),
            (stopButton, String(localized: "Stop Search")),
            (closeButton, String(localized: "Close Search")),
        ] {
            button.toolTip = title
            button.setAccessibilityLabel(title)
        }
        let includeTitle = String(localized: "Files to include (e.g. *.swift, *.ts)")
        includeField.placeholderString = includeTitle
        includeField.toolTip = includeTitle
        includeField.setAccessibilityLabel(includeTitle)
        let excludeTitle = String(localized: "Files to exclude (e.g. *.lock, dist/)")
        excludeField.placeholderString = excludeTitle
        excludeField.toolTip = excludeTitle
        excludeField.setAccessibilityLabel(excludeTitle)
        if let model { statusLabel.stringValue = statusText(for: model) }
    }

    // MARK: - Model sync

    private func refreshScope() {
        guard let model else { return }
        searchField.placeholderString =
            model.folderPath == nil ? String(localized: "Search File Contents") : String(localized: "Find in Folder")
        searchField.setAccessibilityLabel(searchField.placeholderString)
        rootLabel.stringValue = model.searchPath
        rootLabel.toolTip = model.searchPath
        rootLabel.isHidden = model.searchPath.isEmpty
    }

    private func updateFiltersButton() {
        let active = model?.hasActiveFileFilters ?? false
        let symbolName =
            active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
        filtersButton.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        filtersButton.contentTintColor = active ? Theme.accent : (isFiltersExpanded ? .labelColor : .secondaryLabelColor)
        filtersButton.setAccessibilityExpanded(isFiltersExpanded)
    }

    private func syncFromModel() {
        guard let model else { return }
        if searchField.stringValue != model.query {
            searchField.stringValue = model.query
        }
        if includeField.stringValue != model.includeGlobs {
            includeField.stringValue = model.includeGlobs
        }
        if excludeField.stringValue != model.excludeGlobs {
            excludeField.stringValue = model.excludeGlobs
        }
        statusLabel.stringValue = statusText(for: model)
        refreshScope()
        stopButton.isHidden = !model.isRunning
        caseButton.state = model.isCaseSensitive ? .on : .off
        wholeWordButton.state = model.isWholeWord ? .on : .off
        regexButton.state = model.isRegularExpression ? .on : .off
        updateFiltersButton()
        tableView.reloadData()
        scrollView.scheduleMotion()
    }

    private func statusText(for model: FileContentSearchModel) -> String {
        // Verbatim process output, not localized content.
        if let failure = model.failureMessage { return failure }
        if model.isTruncated {
            return String(
                localized: "Results are truncated — showing the first \(model.matches.count) matches",
                comment: "File-content search status. The placeholder is the number of matches shown."
            )
        }
        if model.isRunning {
            return String(localized: "Searching…", comment: "File-content search status.")
        }
        if model.wasStopped {
            return String(
                localized: "Stopped — \(model.matches.count) matches",
                comment: "File-content search status after pressing stop. The placeholder is the number of matches found so far."
            )
        }
        if model.matches.isEmpty {
            return model.query.trimmingCharacters(in: .whitespaces).isEmpty
                ? ""
                : String(localized: "No matches", comment: "File-content search status.")
        }
        return String(
            localized: "\(model.matches.count) matches",
            comment: "File-content search status. The placeholder is the number of matched lines."
        )
    }

    private func applyFonts() {
        let toggleFont = NSFont.systemFont(ofSize: 9.5 * fontScale, weight: .medium)
        searchField.font = .systemFont(ofSize: 11.5 * fontScale)
        includeField.font = .systemFont(ofSize: 10.5 * fontScale)
        excludeField.font = .systemFont(ofSize: 10.5 * fontScale)
        caseButton.font = toggleFont
        regexButton.font = toggleFont
        wholeWordButton.font = toggleFont
        wholeWordButton.attributedTitle = NSAttributedString(
            string: "ab",
            attributes: [
                .font: toggleFont,
                .underlineStyle: NSUnderlineStyle.single.rawValue,
            ]
        )
        statusLabel.font = .systemFont(ofSize: 10.5 * fontScale, weight: .medium)
        rootLabel.font = .systemFont(ofSize: 9.5 * fontScale)
        // Two-line rows: the file:line header above the matched content.
        tableView.rowHeight = 28 * fontScale + 4
    }

    // MARK: - Actions

    @objc private func caseToggled() {
        guard AppSettings.shared.isCommandEnabled(.searchFileContents) else { return }
        model?.isCaseSensitive = caseButton.state == .on
    }

    @objc private func wholeWordToggled() {
        guard AppSettings.shared.isCommandEnabled(.searchFileContents) else { return }
        model?.isWholeWord = wholeWordButton.state == .on
    }

    @objc private func regexToggled() {
        guard AppSettings.shared.isCommandEnabled(.searchFileContents) else { return }
        model?.isRegularExpression = regexButton.state == .on
    }

    @objc private func filtersToggled() {
        guard AppSettings.shared.isCommandEnabled(.searchFileContents) else { return }
        isFiltersExpanded.toggle()
        filtersStack.isHidden = !isFiltersExpanded
        updateFiltersButton()
        if isFiltersExpanded {
            window?.makeFirstResponder(includeField)
        }
        needsLayout = true
    }

    @objc private func stopClicked() {
        model?.stop()
    }

    @objc private func closeClicked() {
        closeRequested()
    }

    @objc private func rowClicked() {
        openSelected()
    }

    /// Hops one runloop tick: the SwiftUI tree that owns this panel is torn
    /// down synchronously on deactivate, and removing the view under a live
    /// event handler (an Escape in the field, a click on the close button)
    /// would deallocate the first responder mid-event.
    private func closeRequested() {
        DispatchQueue.main.async { [weak self] in
            self?.model?.deactivate()
        }
    }

    private func openSelected() {
        guard AppSettings.shared.isCommandEnabled(.searchFileContents), let model,
            tableView.selectedRow >= 0,
            model.matches.indices.contains(tableView.selectedRow)
        else { return }
        openResult?(model.matches[tableView.selectedRow])
    }
}

extension FileContentSearchPanel: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        // Persist query and glob filters as they are typed so leaving and
        // re-entering the search row keeps them.
        guard let field = notification.object as? NSTextField else { return }
        if field === searchField {
            model?.query = searchField.stringValue
        } else if field === includeField {
            model?.includeGlobs = includeField.stringValue
            updateFiltersButton()
        } else if field === excludeField {
            model?.excludeGlobs = excludeField.stringValue
            updateFiltersButton()
        }
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            model?.run()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            closeRequested()
            return true
        default:
            return false
        }
    }
}

/// Results table whose Return opens the selected row and Escape restores the
/// file tree; a single click opens via the table's action.
private final class FileSearchResultTableView: NSTableView {
    let onOpen: () -> Void
    let onCancel: () -> Void

    init(onOpen: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.onOpen = onOpen
        self.onCancel = onCancel
        super.init(frame: .zero)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("match"))
        addTableColumn(column)
        headerView = nil
        rowHeight = 32
        selectionHighlightStyle = .regular
        backgroundColor = .clear
        style = .plain
        allowsMultipleSelection = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 76: // return / keypad enter
            onOpen()
        case 53: // escape
            onCancel()
        default:
            super.keyDown(with: event)
        }
    }
}

extension FileContentSearchPanel: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        model?.matches.count ?? 0
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard let model, model.matches.indices.contains(row) else { return nil }
        let match = model.matches[row]
        let identifier = NSUserInterfaceItemIdentifier("matchCell")
        let cell: FileSearchResultCell
        if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? FileSearchResultCell {
            cell = reused
        } else {
            cell = FileSearchResultCell(identifier: identifier)
        }
        cell.configure(
            path: match.path,
            line: match.line,
            content: match.content,
            fontScale: fontScale
        )
        return cell
    }
}

/// One search hit: "relative/path:line" over the matched line content.
private final class FileSearchResultCell: NSTableCellView {
    private let pathLabel = NSTextField(labelWithString: "")
    private let contentLabel = NSTextField(labelWithString: "")

    init(identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
        for label in [pathLabel, contentLabel] {
            label.translatesAutoresizingMaskIntoConstraints = false
            label.cell?.truncatesLastVisibleLine = true
            addSubview(label)
        }
        NSLayoutConstraint.activate([
            pathLabel.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            pathLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            pathLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),

            contentLabel.topAnchor.constraint(equalTo: pathLabel.bottomAnchor, constant: 1),
            contentLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            contentLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
        ])
        updateColors(for: backgroundStyle)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(path: String, line: Int, content: String, fontScale: CGFloat) {
        // Both fields are user content — file paths and file text — and are
        // never localized.
        pathLabel.stringValue = path + ":" + String(line)
        contentLabel.stringValue = content
        pathLabel.font = .systemFont(ofSize: 9.5 * fontScale)
        contentLabel.font = .systemFont(ofSize: 11 * fontScale)
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors(for: backgroundStyle) }
    }

    private func updateColors(for backgroundStyle: NSView.BackgroundStyle) {
        let selected = backgroundStyle == .emphasized || backgroundStyle == .raised
        pathLabel.textColor = selected ? .alternateSelectedControlTextColor : .secondaryLabelColor
        contentLabel.textColor = selected ? .alternateSelectedControlTextColor : .labelColor
    }
}
