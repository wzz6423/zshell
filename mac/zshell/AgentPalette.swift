//
//  AgentPalette.swift
//  zshell
//

import AppKit
import Combine
import FuzzyMatch

@MainActor
final class AgentPaletteController: NSObject {
    private struct Entry {
        let sessionID: UUID
        let alias: String
        let kind: ZshellAgentKind
        let displayName: String
        let phase: ZshellAgentPhase
        let detail: String
        let summary: String
        let progress: Int?
        let attention: ZshellAgentAttention?
        let projectName: String
        let sessionTitle: String
        let directory: String

        var searchText: String {
            [
                alias,
                displayName,
                kind.rawValue,
                phase.rawValue,
                phase.paletteDescription,
                detail,
                projectName,
                sessionTitle,
                directory,
            ].joined(separator: " ")
        }
    }

    private struct Match {
        let entry: Entry
        let score: Double
        let order: Int
    }

    private static let fuzzyMatcher = FuzzyMatcher(config: .smithWaterman)

    private weak var manager: TerminalManager?
    private weak var window: NSWindow?
    private weak var previousResponder: NSResponder?
    private var managerObservation: AnyCancellable?
    private var settingsObservation: AnyCancellable?
    private var refreshScheduled = false
    private var entries: [Entry] = []
    private var filteredEntries: [Entry] = []

    private let overlay = AgentPaletteOverlayView()
    private let panel = AgentPalettePanelView()
    private let searchField = AgentPaletteSearchField()
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")

    var isPresented: Bool { overlay.superview != nil }

    override init() {
        super.init()
        configureViews()
        settingsObservation = AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                if !AppSettings.shared.isCommandEnabled(.agentPalette) { self?.dismiss(restoreFocus: true) }
            }
    }

    func present(
        for manager: TerminalManager,
        in window: NSWindow,
        restoring responder: NSResponder? = nil
    ) {
        if isPresented {
            dismiss(restoreFocus: true)
            return
        }
        guard AppSettings.shared.isCommandEnabled(.agentPalette) else { return }
        guard let contentView = window.contentView, let container = contentView.superview else { return }

        self.manager = manager
        self.window = window
        if let responder {
            previousResponder = responder
        } else if let responder = window.firstResponder,
            TerminalManager.isStableWorkspaceResponder(responder)
        {
            previousResponder = responder
        }

        overlay.translatesAutoresizingMaskIntoConstraints = false
        // NSHostingView replaces its managed layers during a workspace refresh.
        container.addSubview(overlay, positioned: .above, relativeTo: contentView)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: contentView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
        overlay.onDismiss = { [weak self] in self?.dismiss(restoreFocus: true) }

        managerObservation = manager.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.scheduleRefresh() }
        }
        searchField.stringValue = ""
        refresh()
        overlay.layoutSubtreeIfNeeded()
        AppWindowPresentation.animateOpening(panel)
        window.makeFirstResponder(searchField)
    }

    func dismiss(restoreFocus: Bool) {
        guard isPresented else { return }
        managerObservation = nil
        overlay.removeFromSuperview()
        let window = self.window
        let responder = previousResponder
        self.window = nil
        previousResponder = nil
        manager = nil

        guard restoreFocus, let window, let responder else { return }
        DispatchQueue.main.async {
            if let current = window.firstResponder,
                current !== responder,
                TerminalManager.isStableWorkspaceResponder(current)
            {
                return
            }
            window.makeFirstResponder(responder)
        }
    }

    func dismissForHandoff() -> NSResponder? {
        let responder = previousResponder
        dismiss(restoreFocus: false)
        return responder
    }

    private func configureViews() {
        overlay.addSubview(panel)
        panel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            panel.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 110),
            panel.widthAnchor.constraint(equalToConstant: 560),
            panel.heightAnchor.constraint(equalToConstant: 374),
        ])

        searchField.placeholderString = String(
            localized: "Search agents…",
            comment: "Placeholder in the running agent palette search field."
        )
        searchField.font = .systemFont(ofSize: 15)
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.onMove = { [weak self] delta in self?.moveSelection(delta) }
        searchField.onConfirm = { [weak self] in self?.revealSelection() }
        searchField.onEscape = { [weak self] in self?.handleEscape() }

        tableView.headerView = nil
        tableView.rowHeight = 56
        tableView.intercellSpacing = NSSize(width: 0, height: 0)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .none
        tableView.allowsEmptySelection = true
        tableView.delegate = self
        tableView.dataSource = self
        tableView.target = self
        tableView.action = #selector(revealClickedRow)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("agent"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false

        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 13)

        panel.install(searchField: searchField, scrollView: scrollView, emptyLabel: emptyLabel)
    }

    private func scheduleRefresh() {
        guard isPresented, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.refreshScheduled = false
            self.refresh(preservingSelection: true)
        }
    }

    private func refresh(preservingSelection: Bool = false) {
        guard let manager else { return }
        entries = manager.projects.flatMap { project in
            project.sessions.compactMap { session -> Entry? in
                guard !session.hasExited, let status = session.agentStatus else { return nil }
                return Entry(
                    sessionID: session.id,
                    alias: status.alias,
                    kind: status.kind,
                    displayName: status.displayName,
                    phase: status.phase,
                    detail: status.detail,
                    summary: status.authority.displayName
                        + (status.authority == .report && !status.reason.isEmpty ? " · \(status.reason)" : ""),
                    progress: status.progress,
                    attention: status.attention,
                    projectName: project.name,
                    sessionTitle: session.title,
                    directory: Self.abbreviate(
                        session.foregroundDirectoryPath
                            ?? session.currentDirectoryPath)
                )
            }
        }.sorted(by: Self.ranksBefore)

        let selectedID = preservingSelection ? selectedEntry?.sessionID : nil
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if query.isEmpty {
            filteredEntries = entries
        } else {
            let fuzzyQuery = Self.fuzzyMatcher.prepare(query)
            var buffer = Self.fuzzyMatcher.makeBuffer()
            var matches: [Match] = []
            for (order, entry) in entries.enumerated() {
                var candidate = entry.searchText
                guard
                    let score = candidate.withUTF8({ bytes in
                        Self.fuzzyMatcher.score(
                            utf8: bytes,
                            against: fuzzyQuery,
                            buffer: &buffer
                        )?.score
                    })
                else { continue }
                matches.append(Match(entry: entry, score: score, order: order))
            }
            matches.sort {
                let left = $0.entry.phase.attentionPriority
                let right = $1.entry.phase.attentionPriority
                if left != right { return left > right }
                if $0.score != $1.score { return $0.score > $1.score }
                return $0.order < $1.order
            }
            filteredEntries = matches.map(\.entry)
        }

        tableView.reloadData()
        if let selectedID,
            let row = filteredEntries.firstIndex(where: { $0.sessionID == selectedID })
        {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else if !filteredEntries.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
        updateEmptyState(query: query)
        scrollSelectionToVisible()
    }

    private static func ranksBefore(_ lhs: Entry, _ rhs: Entry) -> Bool {
        let leftPriority = lhs.phase.palettePriority
        let rightPriority = rhs.phase.palettePriority
        if leftPriority != rightPriority { return leftPriority > rightPriority }
        let projectOrder = lhs.projectName.localizedStandardCompare(rhs.projectName)
        if projectOrder != .orderedSame { return projectOrder == .orderedAscending }
        return lhs.alias.localizedStandardCompare(rhs.alias) == .orderedAscending
    }

    private static func abbreviate(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + String(path.dropFirst(home.count)) }
        return path
    }

    private var selectedEntry: Entry? {
        guard filteredEntries.indices.contains(tableView.selectedRow) else { return nil }
        return filteredEntries[tableView.selectedRow]
    }

    private func updateEmptyState(query: String) {
        let isEmpty = filteredEntries.isEmpty
        scrollView.isHidden = isEmpty
        emptyLabel.isHidden = !isEmpty
        emptyLabel.stringValue =
            query.isEmpty
            ? String(localized: "No running agents")
            : String(localized: "No agents match “\(query)”")
    }

    private func moveSelection(_ delta: Int) {
        guard !filteredEntries.isEmpty else { return }
        let current = max(0, tableView.selectedRow)
        let next = min(max(current + delta, 0), filteredEntries.count - 1)
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        scrollSelectionToVisible()
    }

    private func scrollSelectionToVisible() {
        guard tableView.selectedRow >= 0 else { return }
        tableView.scrollRowToVisible(tableView.selectedRow)
    }

    @objc private func revealClickedRow() {
        guard tableView.clickedRow >= 0, tableView.clickedRow == tableView.selectedRow else { return }
        revealSelection()
    }

    private func revealSelection() {
        guard let manager, let entry = selectedEntry else { return }
        if manager.revealAgentSession(id: entry.sessionID) {
            dismiss(restoreFocus: false)
        } else {
            refresh()
        }
    }

    private func handleEscape() {
        if !searchField.stringValue.isEmpty {
            searchField.stringValue = ""
            refresh()
        } else {
            dismiss(restoreFocus: true)
        }
    }
}

extension AgentPaletteController: NSSearchFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        refresh()
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy selector: Selector
    ) -> Bool {
        switch NSStringFromSelector(selector) {
        case "moveDown:":
            moveSelection(1)
            return true
        case "moveUp:":
            moveSelection(-1)
            return true
        case "insertNewline:", "insertLineBreak:":
            revealSelection()
            return true
        case "cancelOperation:":
            handleEscape()
            return true
        default:
            return false
        }
    }
}

extension AgentPaletteController: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredEntries.count
    }

    func tableView(
        _ tableView: NSTableView,
        viewFor tableColumn: NSTableColumn?,
        row: Int
    ) -> NSView? {
        guard filteredEntries.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("agent-row")
        let view =
            tableView.makeView(withIdentifier: identifier, owner: self)
            as? AgentPaletteRowView ?? AgentPaletteRowView()
        view.identifier = identifier
        let entry = filteredEntries[row]
        view.isPaletteSelected = row == tableView.selectedRow
        view.apply(
            alias: entry.alias,
            kind: entry.displayName,
            phase: entry.phase,
            detail: entry.detail,
            summary: entry.summary,
            progress: entry.progress,
            attention: entry.attention,
            project: entry.projectName,
            sessionTitle: entry.sessionTitle,
            directory: entry.directory
        )
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        tableView.reloadData(forRowIndexes: IndexSet(integersIn: 0 ..< filteredEntries.count), columnIndexes: IndexSet(integer: 0))
    }
}

extension TerminalManager {
    @discardableResult
    func revealAgentSession(id: UUID) -> Bool {
        guard AppSettings.shared.isCommandEnabled(.agentPalette),
            let session = projects.lazy.flatMap(\.sessions).first(where: { $0.id == id }),
            !session.hasExited, session.agentStatus != nil
        else { return false }
        revealSession(session)
        session.markAutomationAgentSeen()
        presentationWindow?.makeKeyAndOrderFront(nil)
        func focusSurface(_ attempt: Int = 0) {
            DispatchQueue.main.async { [weak self, weak session] in
                guard let self, let session, selectedSession === session, !isCommandPaletteVisible else { return }
                if let window = session.surface.window {
                    window.makeFirstResponder(session.surface)
                } else if attempt < 4 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.01) {
                        focusSurface(attempt + 1)
                    }
                }
            }
        }
        focusSurface()
        return true
    }
}

extension ZshellAgentPhase {
    var attentionPriority: Int {
        self == .blocked || self == .done ? palettePriority : 0
    }

    var palettePriority: Int {
        switch self {
        case .blocked: return 6
        case .done: return 5
        case .working: return 4
        case .created: return 3
        case .unknown: return 2
        case .idle: return 1
        }
    }

    var paletteDescription: String {
        switch self {
        case .created: return String(localized: "Agent starting")
        case .working: return String(localized: "Agent working")
        case .blocked: return String(localized: "Agent needs attention")
        case .done: return String(localized: "Agent finished")
        case .idle: return String(localized: "Agent idle")
        case .unknown: return String(localized: "Agent state unknown")
        }
    }
}

private final class AgentPaletteSearchField: NSSearchField {
    var onMove: ((Int) -> Void)?
    var onConfirm: (() -> Void)?
    var onEscape: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 125: onMove?(1)
        case 126: onMove?(-1)
        case 36, 76: onConfirm?()
        case 53: onEscape?()
        default: super.keyDown(with: event)
        }
    }
}

private final class AgentPaletteOverlayView: NSView {
    var onDismiss: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.withAlphaComponent(0.15).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func mouseDown(with event: NSEvent) {
        onDismiss?()
    }
}

private final class AgentPalettePanelView: NSView {
    private let background = NSVisualEffectView()
    private let separator = NSBox()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        layer?.borderWidth = 1
        updateAppearanceColors()
        background.material = .hudWindow
        background.blendingMode = .withinWindow
        background.state = .active
        background.translatesAutoresizingMaskIntoConstraints = false
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        addSubview(separator)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor),
            background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor),
            background.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
        }
    }

    func install(
        searchField: NSSearchField,
        scrollView: NSScrollView,
        emptyLabel: NSTextField
    ) {
        for view in [searchField, scrollView, emptyLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            searchField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            searchField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            searchField.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            searchField.heightAnchor.constraint(equalToConstant: 30),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.topAnchor.constraint(equalTo: topAnchor, constant: 43),
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: separator.bottomAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 22),
        ])
    }

    override func mouseDown(with event: NSEvent) {
        // Keep clicks inside the panel from falling through to the backdrop.
    }
}

private final class AgentPaletteRowView: NSTableCellView {
    private let badge = AgentStatusBadgeView(frame: .zero)
    private let titleLabel = NSTextField(labelWithString: "")
    private let phaseLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")

    var isPaletteSelected = false {
        didSet { updateSelectionAppearance() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous

        titleLabel.font = .systemFont(ofSize: 13, weight: .medium)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 11)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        phaseLabel.font = .systemFont(ofSize: 11, weight: .medium)
        phaseLabel.textColor = .secondaryLabelColor
        phaseLabel.alignment = .right

        for view in [badge, titleLabel, phaseLabel, subtitleLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 13),
            badge.centerYAnchor.constraint(equalTo: centerYAnchor),
            titleLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 9),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 9),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: phaseLabel.leadingAnchor, constant: -8),
            phaseLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            phaseLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            phaseLabel.widthAnchor.constraint(greaterThanOrEqualToConstant: 92),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -13),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 3),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func apply(
        alias: String,
        kind: String,
        phase: ZshellAgentPhase,
        detail: String,
        summary: String,
        progress: Int?,
        attention: ZshellAgentAttention?,
        project: String,
        sessionTitle: String,
        directory: String
    ) {
        badge.apply(phase: phase, count: 1, detail: detail, progress: progress)
        titleLabel.stringValue = alias == kind ? kind : "\(alias) · \(kind)"
        phaseLabel.stringValue = attention?.displayName ?? phase.paletteDescription
        let context = sessionTitle == project ? project : "\(project) · \(sessionTitle)"
        subtitleLabel.stringValue = "\(context) · \(summary)"
        toolTip = "\(directory)\n\(detail)"
        setAccessibilityLabel("\(titleLabel.stringValue), \(phaseLabel.stringValue), \(subtitleLabel.stringValue), \(detail)")
        updateSelectionAppearance()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelectionAppearance()
    }

    private func updateSelectionAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor =
                isPaletteSelected
                ? NSColor.selectedContentBackgroundColor.withAlphaComponent(0.22).cgColor
                : NSColor.clear.cgColor
        }
        setAccessibilitySelected(isPaletteSelected)
    }
}
