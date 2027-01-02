//
//  AgentPalette.swift
//  zshell
//

import AppKit
import Combine
import FuzzyMatch

@MainActor
final class AgentPaletteController: NSObject {
    static let presentationDidChange = Notification.Name("AgentPaletteController.presentationDidChange")

    private struct Entry {
        let sessionID: UUID
        let alias: String
        let kind: ZshellAgentKind
        let recognitionID: String?
        let processIdentity: ZshellAgentProcessIdentity?
        let displayName: String
        let phase: ZshellAgentPhase
        let detail: String
        let summary: String
        let progress: Int?
        let attention: ZshellAgentAttention?
        let projectName: String
        let tabTitle: String
        let sessionTitle: String
        let directory: String
        let remoteHost: String?

        var searchText: String {
            [
                alias,
                displayName,
                kind.rawValue,
                phase.rawValue,
                phase.paletteDescription,
                detail,
                projectName,
                tabTitle,
                sessionTitle,
                directory,
                remoteHost ?? "local",
            ].joined(separator: " ")
        }
    }

    private struct Match {
        let entry: Entry
        let score: Double
        let order: Int
    }

    private enum ReplyFeedback: Equatable {
        case sent(alias: String)
        case inserted(alias: String)
        case readOnly
        case exited
        case disabled
        case remoteUnavailable
        case tooLarge
        case sendFailed(alias: String)
        case enterFailed

        var isError: Bool {
            switch self {
            case .sent, .inserted: false
            case .readOnly, .exited, .disabled, .remoteUnavailable, .tooLarge, .sendFailed, .enterFailed: true
            }
        }

        var isReadOnlyNotice: Bool {
            if case .readOnly = self { return true }
            return false
        }

        var localizedMessage: String {
            switch self {
            case .sent(let alias):
                String(localized: "Sent to \(alias)", comment: "Inline confirmation after sending a direct reply to an agent.")
            case .inserted(let alias):
                String(localized: "Inserted into \(alias)", comment: "Inline confirmation after inserting a reply without submitting.")
            case .readOnly:
                String(localized: "This session is read-only.")
            case .exited:
                String(localized: "Agent session is no longer running.")
            case .disabled:
                String(localized: "Direct reply is turned off in Settings.")
            case .remoteUnavailable:
                String(localized: "Remote session is unavailable.")
            case .tooLarge:
                String(localized: "Replies are limited to 32 KiB.")
            case .sendFailed(let alias):
                String(localized: "Could not send reply to \(alias).", comment: "Inline error when pasting a direct reply fails.")
            case .enterFailed:
                String(localized: "Inserted text, but could not submit Return.")
            }
        }
    }

    private static let fuzzyMatcher = FuzzyMatcher(config: .smithWaterman)
    static let maximumReplyBytes = 32 * 1024
    // Read the live viewport (both backends clamp to viewport rows without walking
    // scrollback) so agents whose output sits near the top of a tall pane still preview.
    private static let previewReadLines = 80
    private static let previewDisplayLines = 5
    private static let previewMaxColumns = 120
    private static let compactSize = NSSize(width: 560, height: 374)
    private static let expandedSize = NSSize(width: 580, height: 500)

    private weak var manager: TerminalManager?
    private weak var window: NSWindow?
    private weak var previousResponder: NSResponder?
    private var managerObservation: AnyCancellable?
    private var settingsObservation: AnyCancellable?
    private var localizationObservation: AnyCancellable?
    private var readOnlyObservation: AnyCancellable?
    private var refreshScheduled = false
    private var isUpdatingTableSelection = false
    private var entries: [Entry] = []
    private var filteredEntries: [Entry] = []
    private var lastSelectedRow = -1
    private var replyDrafts: [UUID: String] = [:]
    private var displayedReplySessionID: UUID?
    private var feedback: (sessionID: UUID, value: ReplyFeedback)?
    private var lastPreviewText = ""

    private let overlay = AgentPaletteOverlayView()
    private let panel = AgentPalettePanelView()
    private let searchField = AgentPaletteSearchField()
    private let tableView = NSTableView()
    private let scrollView = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private let replyDock = AgentPaletteReplyDockView()
    private var panelWidthConstraint: NSLayoutConstraint?
    private var panelHeightConstraint: NSLayoutConstraint?

    var isPresented: Bool { overlay.superview != nil }

    override init() {
        super.init()
        configureViews()
        applyLocalization()
        settingsObservation = AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                if !AppSettings.shared.isCommandEnabled(.agentPalette) {
                    self.dismiss(restoreFocus: true)
                } else if self.isPresented {
                    let wasHidden = self.replyDock.isHidden
                    self.updateReplyDock(refreshPreview: wasHidden)
                }
            }
        localizationObservation = NotificationCenter.default.publisher(for: AppLocalization.didChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.applyLocalization()
            }
        readOnlyObservation = NotificationCenter.default.publisher(for: TerminalReadOnlyController.didChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.isPresented else { return }
                self.updateReplyDock(refreshPreview: false)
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
        // Insert above the sibling header overlay and transient transition views
        // so the header cannot cover the palette or steal clicks, while staying
        // below the system title-bar controls.
        let anchor =
            container.subviews.last {
                $0 === contentView || $0 is MainHeaderNSView || $0 is TabFadeView
            } ?? contentView
        container.addSubview(overlay, positioned: .above, relativeTo: anchor)
        NSLayoutConstraint.activate([
            overlay.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            overlay.topAnchor.constraint(equalTo: contentView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
        overlay.onDismiss = { [weak self] in self?.dismiss(restoreFocus: true) }
        NotificationCenter.default.post(name: Self.presentationDidChange, object: window)

        managerObservation = manager.objectWillChange.sink { [weak self] _ in
            Task { @MainActor in self?.scheduleRefresh() }
        }
        searchField.stringValue = ""
        feedback = nil
        applyLocalization()
        rebuildEntries()
        applyFilter(preservingSelection: false, forcePreviewRefresh: true)
        overlay.layoutSubtreeIfNeeded()
        AppWindowPresentation.animateOpening(panel)
        window.makeFirstResponder(searchField)
    }

    func dismiss(restoreFocus: Bool) {
        guard isPresented else { return }
        managerObservation = nil
        overlay.removeFromSuperview()
        replyDrafts.removeAll()
        displayedReplySessionID = nil
        feedback = nil
        lastPreviewText = ""
        replyDock.clearTransientState()
        let window = self.window
        let responder = previousResponder
        let ownerManager = manager
        self.window = nil
        previousResponder = nil
        manager = nil
        NotificationCenter.default.post(name: Self.presentationDidChange, object: window)

        guard restoreFocus, let window, let responder else { return }
        DispatchQueue.main.async { [weak ownerManager] in
            guard ownerManager?.isWorkspacePaletteVisible == false else { return }
            if let current = window.firstResponder,
                current !== responder,
                TerminalManager.isStableWorkspaceResponder(current)
            {
                return
            }
            guard TerminalManager.canRestoreWorkspaceResponder(responder, in: window) else { return }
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
        let widthConstraint = panel.widthAnchor.constraint(equalToConstant: Self.compactSize.width)
        let heightConstraint = panel.heightAnchor.constraint(equalToConstant: Self.compactSize.height)
        panelWidthConstraint = widthConstraint
        panelHeightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            panel.centerXAnchor.constraint(equalTo: overlay.centerXAnchor),
            panel.topAnchor.constraint(equalTo: overlay.topAnchor, constant: 110),
            widthConstraint,
            heightConstraint,
        ])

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
        scrollView.useThinScrollers()
        scrollView.drawsBackground = false

        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.font = .systemFont(ofSize: 13)

        replyDock.replyTextView.delegate = self
        replyDock.replyTextView.onInsert = { [weak self] in self?.performReply(submit: false) }
        replyDock.replyTextView.onSend = { [weak self] in self?.performReply(submit: true) }
        replyDock.replyTextView.onEscape = { [weak self] in self?.handleReplyEscape() }
        replyDock.onJump = { [weak self] in self?.revealSelection() }
        replyDock.onInsert = { [weak self] in self?.performReply(submit: false) }
        replyDock.onSend = { [weak self] in self?.performReply(submit: true) }

        searchField.nextKeyView = replyDock.replyTextView
        replyDock.replyTextView.nextKeyView = replyDock.jumpButton
        replyDock.jumpButton.nextKeyView = replyDock.insertButton
        replyDock.insertButton.nextKeyView = replyDock.sendButton
        replyDock.sendButton.nextKeyView = searchField

        panel.install(
            searchField: searchField,
            scrollView: scrollView,
            emptyLabel: emptyLabel,
            replyDock: replyDock
        )
    }

    private func applyLocalization() {
        searchField.placeholderString = String(
            localized: "Search agents…",
            comment: "Placeholder in the running agent palette search field."
        )
        replyDock.applyLocalization()
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        updateEmptyState(query: query)
        if isPresented {
            rebuildEntries()
            applyFilter(preservingSelection: true, forcePreviewRefresh: false)
        }
    }

    private func scheduleRefresh() {
        guard isPresented, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isPresented else { return }
            self.refreshScheduled = false
            self.rebuildEntries()
            self.applyFilter(preservingSelection: true, forcePreviewRefresh: true)
        }
    }

    private func rebuildEntries() {
        guard let manager else { return }
        entries = manager.projects.flatMap { project in
            project.sessions.compactMap { session -> Entry? in
                guard !session.hasExited, let status = session.agentStatus else { return nil }
                let processIdentity =
                    session.remoteConnection == nil && session.remotePasteTarget == nil
                    ? status.processID.flatMap(ZshellAgentProcessIdentity.init(pid:))
                    : nil
                return Entry(
                    sessionID: session.id,
                    alias: status.alias,
                    kind: status.kind,
                    recognitionID: status.recognitionID,
                    processIdentity: processIdentity,
                    displayName: status.displayName,
                    phase: status.phase,
                    detail: status.detail,
                    summary: status.authority.displayName
                        + (status.authority == .report && !status.reason.isEmpty ? " · \(status.reason)" : ""),
                    progress: status.progress,
                    attention: status.attention,
                    projectName: project.name,
                    tabTitle: Self.tabTitle(for: session, in: project),
                    sessionTitle: session.title,
                    directory: Self.abbreviate(
                        session.foregroundDirectoryPath
                            ?? session.currentDirectoryPath),
                    remoteHost: Self.remoteHostLabel(for: session, in: project)
                )
            }
        }.sorted(by: Self.ranksBefore)
    }

    private func applyFilter(preservingSelection: Bool = false, forcePreviewRefresh: Bool = false) {
        syncDraftFromEditor()
        let previousSelectedID = displayedReplySessionID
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

        isUpdatingTableSelection = true
        tableView.reloadData()
        lastSelectedRow = tableView.selectedRow
        if let selectedID,
            let row = filteredEntries.firstIndex(where: { $0.sessionID == selectedID })
        {
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        } else if !filteredEntries.isEmpty {
            tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
        lastSelectedRow = tableView.selectedRow
        isUpdatingTableSelection = false
        updateEmptyState(query: query)
        scrollSelectionToVisible()

        let selectionChanged = selectedEntry?.sessionID != previousSelectedID
        updateReplyDock(refreshPreview: forcePreviewRefresh || selectionChanged)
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

    private static func tabTitle(for session: TerminalSession, in project: Project) -> String {
        if let tab = project.tabs.first(where: { $0.sessions.contains(where: { $0.id == session.id }) }),
            let title = tab.displayTitle, !title.isEmpty
        {
            return title
        }
        return session.title
    }

    private static func remoteHostLabel(for session: TerminalSession, in project: Project) -> String? {
        if let connection = session.remoteConnection {
            let name = connection.host.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? connection.host.address : name
        }
        if case let .ssh(endpoint, _, _) = session.remotePasteTarget {
            return endpoint.destination
        }
        switch project.location {
        case .local:
            return nil
        case let .shared(host, _):
            let name = host.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? host.address : name
        case let .ssh(endpoint, _, _, _):
            return endpoint.destination
        }
    }

    static func formattedPreviewLines(from raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        let normalized = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n").compactMap { line -> String? in
            let cleanedScalars = line.unicodeScalars.compactMap { scalar -> Unicode.Scalar? in
                if scalar == "\t" { return " " }
                if scalar.value < 0x20 || scalar.value == 0x7f { return nil }
                return scalar
            }
            var cleaned = String(String.UnicodeScalarView(cleanedScalars))
            while cleaned.last == " " { cleaned.removeLast() }
            guard !cleaned.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            if cleaned.count > previewMaxColumns {
                cleaned = String(cleaned.prefix(previewMaxColumns - 1)) + "…"
            }
            return cleaned
        }
        return lines.suffix(previewDisplayLines).joined(separator: "\n")
    }

    private var selectedEntry: Entry? {
        guard filteredEntries.indices.contains(tableView.selectedRow) else { return nil }
        return filteredEntries[tableView.selectedRow]
    }

    private func resolveLiveSession(for sessionID: UUID) -> (project: Project, session: TerminalSession)? {
        guard let manager else { return nil }
        for project in manager.projects {
            if let session = project.sessions.first(where: { $0.id == sessionID }) {
                return (project, session)
            }
        }
        return nil
    }

    private func isTargetAgentLive(_ session: TerminalSession, for entry: Entry) -> Bool {
        guard !session.hasExited, !session.isTerminating,
            let status = session.agentStatus,
            status.alias == entry.alias,
            status.kind == entry.kind,
            status.recognitionID == entry.recognitionID
        else { return false }
        // Synthetic command-authority fixtures omit processID; when a local
        // status is bound to a process, match the captured incarnation and
        // confirm it still owns the foreground TTY so exit, PID reuse, and
        // suspended or backgrounded agents are rejected.
        if session.remoteConnection == nil, session.remotePasteTarget == nil,
            let pid = status.processID
        {
            guard let process = entry.processIdentity,
                process.pid == pid,
                process.isAlive,
                session.surface.foregroundPid == pid,
                session.isAutomationAgentRunning(kind: status.kind)
            else { return false }
        }
        return true
    }

    private func isRemoteSessionUnavailable(_ session: TerminalSession) -> Bool {
        if let connection = session.remoteConnection {
            // Only .connected guarantees an active relay transport; .connecting
            // discards relay stdin while clearing the draft. Connected passive
            // clients remain allowed because sendCommand claims input control first.
            return (session.remoteStatus ?? connection.status).state != .connected
        }
        return session.remotePasteTarget == .unavailable
    }

    private func syncDraftFromEditor() {
        guard let sessionID = displayedReplySessionID else { return }
        let text = replyDock.replyTextView.string
        if text.isEmpty {
            replyDrafts.removeValue(forKey: sessionID)
        } else {
            replyDrafts[sessionID] = text
        }
    }

    private func setFeedback(_ value: ReplyFeedback?, for sessionID: UUID) {
        if let value {
            feedback = (sessionID: sessionID, value: value)
        } else if feedback?.sessionID == sessionID {
            feedback = nil
        }
        updateFeedbackDisplay()
    }

    private func updateReplyDock(refreshPreview: Bool) {
        let entry = selectedEntry
        let enabled = AppSettings.shared.isCommandEnabled(.agentDirectReply)
        let showsDock = enabled && entry != nil

        if !showsDock {
            syncDraftFromEditor()
            displayedReplySessionID = nil
        }

        panel.setReplyDockVisible(showsDock)
        let targetSize = showsDock ? Self.expandedSize : Self.compactSize
        if panelWidthConstraint?.constant != targetSize.width {
            panelWidthConstraint?.constant = targetSize.width
        }
        if panelHeightConstraint?.constant != targetSize.height {
            panelHeightConstraint?.constant = targetSize.height
        }

        if !showsDock, let window, isResponderInsideReplyDock(window.firstResponder) {
            window.makeFirstResponder(searchField)
        }

        guard let entry, showsDock else { return }

        let sessionChanged = displayedReplySessionID != entry.sessionID
        if sessionChanged {
            syncDraftFromEditor()
            displayedReplySessionID = entry.sessionID
            if feedback?.sessionID != entry.sessionID {
                feedback = nil
            }
            let draft = replyDrafts[entry.sessionID] ?? ""
            replyDock.setReplyText(draft)
        }

        if refreshPreview || sessionChanged {
            let live = resolveLiveSession(for: entry.sessionID)
            if let session = live?.session, !session.hasExited, !session.isTerminating {
                lastPreviewText = Self.formattedPreviewLines(
                    from: session.surface.readVisibleText(
                        maxLines: Self.previewReadLines,
                        maxColumns: Self.previewMaxColumns
                    )
                )
            } else {
                lastPreviewText = ""
            }
        }

        let live = resolveLiveSession(for: entry.sessionID)
        let liveSession = live?.session
        let isLive = liveSession.map { isTargetAgentLive($0, for: entry) } ?? false
        let isReadOnly = liveSession?.isReadOnly ?? false
        let isRemoteUnavailable = liveSession.map(isRemoteSessionUnavailable(_:)) ?? false
        let canWrite = isLive && !isReadOnly && !isRemoteUnavailable

        let scopeText: String
        if let host = entry.remoteHost {
            scopeText = String(
                localized: "\(entry.alias) · \(entry.projectName) · \(entry.tabTitle) · Remote (\(host))",
                comment: "Direct reply target scope header for a remote agent session."
            )
        } else {
            scopeText = String(
                localized: "\(entry.alias) · \(entry.projectName) · \(entry.tabTitle) · Local",
                comment: "Direct reply target scope header for a local agent session."
            )
        }

        replyDock.apply(
            scopeText: scopeText,
            phase: entry.phase,
            phaseTitle: entry.attention?.displayName ?? entry.phase.paletteShortTitle,
            phaseTooltip: entry.phase.paletteDescription + "\n" + entry.detail,
            detail: entry.detail,
            progress: entry.progress,
            isReadOnly: isReadOnly,
            previewText: lastPreviewText,
            canWrite: canWrite,
            maxBytes: Self.maximumReplyBytes
        )
        updateFeedbackDisplay()
    }

    private func updateFeedbackDisplay() {
        guard let entry = selectedEntry else {
            replyDock.setFeedback(nil)
            return
        }
        if let feedback, feedback.sessionID == entry.sessionID {
            replyDock.setFeedback(
                AgentPaletteReplyDockView.FeedbackState(
                    text: feedback.value.localizedMessage,
                    isError: feedback.value.isError,
                    isReadOnlyNotice: feedback.value.isReadOnlyNotice
                )
            )
            return
        }
        let liveSession = resolveLiveSession(for: entry.sessionID)?.session
        let isLive = liveSession.map { isTargetAgentLive($0, for: entry) } ?? false
        if !isLive {
            replyDock.setFeedback(
                .init(text: ReplyFeedback.exited.localizedMessage, isError: true, isReadOnlyNotice: false)
            )
        } else if let liveSession, isRemoteSessionUnavailable(liveSession) {
            replyDock.setFeedback(
                .init(text: ReplyFeedback.remoteUnavailable.localizedMessage, isError: true, isReadOnlyNotice: false)
            )
        } else if liveSession?.isReadOnly == true {
            replyDock.setFeedback(
                .init(text: ReplyFeedback.readOnly.localizedMessage, isError: false, isReadOnlyNotice: true)
            )
        } else {
            replyDock.setFeedback(nil)
        }
    }

    private func isResponderInsideReplyDock(_ responder: NSResponder?) -> Bool {
        var view = responder as? NSView
        while let current = view {
            if current === replyDock { return true }
            view = current.superview
        }
        return false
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
            rebuildEntries()
            applyFilter()
        }
    }

    private func performReply(submit: Bool) {
        guard let entry = selectedEntry else { return }
        guard AppSettings.shared.isCommandEnabled(.agentDirectReply) else {
            setFeedback(.disabled, for: entry.sessionID)
            updateReplyDock(refreshPreview: false)
            return
        }
        let text = replyDock.replyTextView.string
        guard text.utf8.count <= Self.maximumReplyBytes else {
            setFeedback(.tooLarge, for: entry.sessionID)
            return
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }

        guard let live = resolveLiveSession(for: entry.sessionID),
            isTargetAgentLive(live.session, for: entry)
        else {
            setFeedback(.exited, for: entry.sessionID)
            replyDock.setWriteEnabled(false)
            return
        }
        let session = live.session
        guard !isRemoteSessionUnavailable(session) else {
            setFeedback(.remoteUnavailable, for: entry.sessionID)
            replyDock.setWriteEnabled(false)
            return
        }
        guard !session.isReadOnly else {
            setFeedback(.readOnly, for: entry.sessionID)
            replyDock.setReadOnly(true)
            replyDock.setWriteEnabled(false)
            return
        }

        guard session.sendCommand(text, asPaste: true) else {
            setFeedback(.sendFailed(alias: entry.alias), for: entry.sessionID)
            return
        }

        replyDrafts.removeValue(forKey: entry.sessionID)
        replyDock.setReplyText("")

        if submit {
            guard session.sendEnter() else {
                setFeedback(.enterFailed, for: entry.sessionID)
                replyDock.updateActionButtons(canWrite: true, maxBytes: Self.maximumReplyBytes)
                return
            }
            setFeedback(.sent(alias: entry.alias), for: entry.sessionID)
        } else {
            setFeedback(.inserted(alias: entry.alias), for: entry.sessionID)
        }
        replyDock.updateActionButtons(canWrite: true, maxBytes: Self.maximumReplyBytes)
    }

    private func handleReplyEscape() {
        guard let window else {
            dismiss(restoreFocus: true)
            return
        }
        window.makeFirstResponder(searchField)
    }

    private func handleEscape() {
        if !searchField.stringValue.isEmpty {
            searchField.stringValue = ""
            applyFilter()
        } else {
            dismiss(restoreFocus: true)
        }
    }
}

extension AgentPaletteController: NSSearchFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        applyFilter()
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

extension AgentPaletteController: NSTextViewDelegate {
    func textView(
        _ textView: NSTextView,
        shouldChangeTextIn affectedCharRange: NSRange,
        replacementString: String?
    ) -> Bool {
        guard textView === replyDock.replyTextView, let replacementString, !textView.hasMarkedText() else {
            return true
        }
        let updated = (textView.string as NSString).replacingCharacters(
            in: affectedCharRange,
            with: replacementString
        )
        if updated.utf8.count > Self.maximumReplyBytes {
            if let sessionID = displayedReplySessionID {
                setFeedback(.tooLarge, for: sessionID)
            }
            return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView, textView === replyDock.replyTextView else {
            return
        }
        syncDraftFromEditor()
        replyDock.updatePlaceholderVisibility()
        if let entry = selectedEntry {
            if feedback?.sessionID == entry.sessionID {
                feedback = nil
            }
            let liveSession = resolveLiveSession(for: entry.sessionID)?.session
            let canWrite =
                liveSession.map {
                    isTargetAgentLive($0, for: entry)
                        && !$0.isReadOnly && !isRemoteSessionUnavailable($0)
                } ?? false
            replyDock.updateActionButtons(canWrite: canWrite, maxBytes: Self.maximumReplyBytes)
            updateFeedbackDisplay()
        }
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if textView === replyDock.replyTextView,
            commandSelector == #selector(NSResponder.cancelOperation(_:)),
            !textView.hasMarkedText()
        {
            handleReplyEscape()
            return true
        }
        return false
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

    private func updateSelectionAppearance(forRow row: Int, selected: Bool) {
        guard row >= 0, row < filteredEntries.count,
            let view = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? AgentPaletteRowView
        else { return }
        view.isPaletteSelected = selected
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let previousRow = lastSelectedRow
        let currentRow = tableView.selectedRow
        lastSelectedRow = currentRow
        guard !isUpdatingTableSelection, previousRow != currentRow else { return }
        syncDraftFromEditor()
        updateSelectionAppearance(forRow: previousRow, selected: false)
        updateSelectionAppearance(forRow: currentRow, selected: true)
        updateReplyDock(refreshPreview: true)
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

    var paletteShortTitle: String {
        switch self {
        case .created: return String(localized: "Starting")
        case .working: return String(localized: "Working")
        case .blocked: return String(localized: "Blocked")
        case .done: return String(localized: "Done")
        case .idle: return String(localized: "Idle")
        case .unknown: return String(localized: "Unknown")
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

private final class AgentPaletteReplyTextView: NSTextView {
    var onInsert: (() -> Void)?
    var onSend: (() -> Void)?
    var onEscape: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !hasMarkedText(), event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76 else {
            return super.performKeyEquivalent(with: event)
        }
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers.contains(.command), !modifiers.contains(.option), !modifiers.contains(.control) {
            onSend?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        guard !hasMarkedText() else {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == 53 {
            onEscape?()
            return
        }
        if event.keyCode == 36 || event.keyCode == 76 {
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if modifiers.contains(.command), !modifiers.contains(.option), !modifiers.contains(.control) {
                onSend?()
                return
            }
            if modifiers.contains(.option), !modifiers.contains(.command), !modifiers.contains(.control) {
                onInsert?()
                return
            }
        }
        super.keyDown(with: event)
    }
}

final class AgentPaletteOverlayView: NSView {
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
    private let dockSeparator = NSBox()
    private var compactBottomConstraint: NSLayoutConstraint?
    private var expandedBottomConstraint: NSLayoutConstraint?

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
        dockSeparator.boxType = .separator
        dockSeparator.translatesAutoresizingMaskIntoConstraints = false
        dockSeparator.isHidden = true
        addSubview(background)
        addSubview(separator)
        addSubview(dockSeparator)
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
        emptyLabel: NSTextField,
        replyDock: AgentPaletteReplyDockView
    ) {
        for view in [searchField, scrollView, emptyLabel, replyDock] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        replyDock.isHidden = true
        let compactBottom = scrollView.bottomAnchor.constraint(equalTo: bottomAnchor)
        let expandedBottom = scrollView.bottomAnchor.constraint(equalTo: dockSeparator.topAnchor)
        compactBottomConstraint = compactBottom
        expandedBottomConstraint = expandedBottom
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
            compactBottom,
            dockSeparator.leadingAnchor.constraint(equalTo: leadingAnchor),
            dockSeparator.trailingAnchor.constraint(equalTo: trailingAnchor),
            dockSeparator.bottomAnchor.constraint(equalTo: replyDock.topAnchor),
            replyDock.leadingAnchor.constraint(equalTo: leadingAnchor),
            replyDock.trailingAnchor.constraint(equalTo: trailingAnchor),
            replyDock.bottomAnchor.constraint(equalTo: bottomAnchor),
            emptyLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: centerYAnchor, constant: 22),
        ])
    }

    func setReplyDockVisible(_ visible: Bool) {
        dockSeparator.isHidden = !visible
        guard let compactBottomConstraint, let expandedBottomConstraint else { return }
        if visible {
            compactBottomConstraint.isActive = false
            expandedBottomConstraint.isActive = true
        } else {
            expandedBottomConstraint.isActive = false
            compactBottomConstraint.isActive = true
        }
        // Keep the dock hidden property synchronized after swapping constraints.
        subviews.compactMap { $0 as? AgentPaletteReplyDockView }.first?.isHidden = !visible
    }

    override func mouseDown(with event: NSEvent) {
        // Keep clicks inside the panel from falling through to the backdrop.
    }
}

private final class AgentPaletteReplyDockView: NSView {
    struct FeedbackState {
        let text: String
        let isError: Bool
        let isReadOnlyNotice: Bool
    }

    private let scopeLabel = NSTextField(labelWithString: "")
    private let badge = AgentStatusBadgeView(frame: .zero)
    private let phaseLabel = NSTextField(labelWithString: "")
    private let readOnlyPill = NSView()
    private let readOnlyIcon = NSImageView()
    private let readOnlyLabel = NSTextField(labelWithString: "")

    private let previewContainer = NSView()
    private let previewScrollView = NSScrollView()
    private let previewTextView = NSTextView()
    private let previewPlaceholderLabel = NSTextField(labelWithString: "")

    private let editorContainer = NSView()
    private let editorScrollView = NSScrollView()
    let replyTextView = AgentPaletteReplyTextView()
    private let replyPlaceholderLabel = NSTextField(labelWithString: "")

    private let feedbackIcon = NSImageView()
    private let feedbackLabel = NSTextField(labelWithString: "")
    let jumpButton = NSButton()
    let insertButton = NSButton()
    let sendButton = NSButton()

    private var currentFeedback: FeedbackState?
    private var lastCanWrite = false
    private var feedbackTextLeadingWithIcon: NSLayoutConstraint?
    private var feedbackTextLeadingWithoutIcon: NSLayoutConstraint?

    var onJump: (() -> Void)?
    var onInsert: (() -> Void)?
    var onSend: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityIdentifier("agent-palette-reply-dock")
        configure()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func configure() {
        scopeLabel.font = .systemFont(ofSize: 12, weight: .medium)
        scopeLabel.textColor = .labelColor
        scopeLabel.lineBreakMode = .byTruncatingMiddle
        scopeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        scopeLabel.setAccessibilityIdentifier("agent-palette-target-scope")

        phaseLabel.font = .systemFont(ofSize: 11, weight: .medium)
        phaseLabel.textColor = .secondaryLabelColor
        phaseLabel.setContentHuggingPriority(.required, for: .horizontal)
        phaseLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        phaseLabel.setAccessibilityIdentifier("agent-palette-phase-label")

        readOnlyPill.wantsLayer = true
        readOnlyPill.layer?.cornerRadius = 4
        readOnlyPill.layer?.cornerCurve = .continuous
        readOnlyPill.layer?.borderWidth = 1
        readOnlyPill.isHidden = true
        readOnlyPill.setAccessibilityIdentifier("agent-palette-readonly-badge")

        readOnlyIcon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
        readOnlyIcon.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        readOnlyIcon.contentTintColor = .secondaryLabelColor
        readOnlyLabel.font = .systemFont(ofSize: 10, weight: .semibold)
        readOnlyLabel.textColor = .secondaryLabelColor
        readOnlyLabel.setContentHuggingPriority(.required, for: .horizontal)
        for view in [readOnlyIcon, readOnlyLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            readOnlyPill.addSubview(view)
        }
        NSLayoutConstraint.activate([
            readOnlyIcon.leadingAnchor.constraint(equalTo: readOnlyPill.leadingAnchor, constant: 5),
            readOnlyIcon.centerYAnchor.constraint(equalTo: readOnlyPill.centerYAnchor),
            readOnlyIcon.widthAnchor.constraint(equalToConstant: 10),
            readOnlyIcon.heightAnchor.constraint(equalToConstant: 10),
            readOnlyLabel.leadingAnchor.constraint(equalTo: readOnlyIcon.trailingAnchor, constant: 3),
            readOnlyLabel.trailingAnchor.constraint(equalTo: readOnlyPill.trailingAnchor, constant: -5),
            readOnlyLabel.topAnchor.constraint(equalTo: readOnlyPill.topAnchor, constant: 2),
            readOnlyLabel.bottomAnchor.constraint(equalTo: readOnlyPill.bottomAnchor, constant: -2),
        ])

        previewContainer.wantsLayer = true
        previewContainer.layer?.cornerRadius = 6
        previewContainer.layer?.cornerCurve = .continuous
        previewContainer.layer?.borderWidth = 1

        previewTextView.isEditable = false
        previewTextView.isSelectable = true
        previewTextView.isRichText = false
        previewTextView.importsGraphics = false
        previewTextView.drawsBackground = false
        previewTextView.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        previewTextView.textColor = .labelColor
        previewTextView.textContainerInset = NSSize(width: 6, height: 5)
        previewTextView.textContainer?.lineFragmentPadding = 0
        previewTextView.isVerticallyResizable = true
        previewTextView.isHorizontallyResizable = false
        previewTextView.autoresizingMask = [.width]
        previewTextView.textContainer?.widthTracksTextView = true
        previewTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        previewTextView.setAccessibilityIdentifier("agent-palette-output-preview")

        previewScrollView.documentView = previewTextView
        previewScrollView.drawsBackground = false
        previewScrollView.borderType = .noBorder
        previewScrollView.hasVerticalScroller = true
        previewScrollView.useThinScrollers()

        previewPlaceholderLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        previewPlaceholderLabel.textColor = .tertiaryLabelColor
        previewPlaceholderLabel.isHidden = false

        for view in [previewScrollView, previewPlaceholderLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            previewContainer.addSubview(view)
        }
        NSLayoutConstraint.activate([
            previewScrollView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            previewScrollView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            previewScrollView.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            previewScrollView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor),
            previewPlaceholderLabel.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor, constant: 8),
            previewPlaceholderLabel.topAnchor.constraint(equalTo: previewContainer.topAnchor, constant: 6),
        ])

        editorContainer.wantsLayer = true
        editorContainer.layer?.cornerRadius = 6
        editorContainer.layer?.cornerCurve = .continuous
        editorContainer.layer?.borderWidth = 1

        replyTextView.isEditable = true
        replyTextView.isSelectable = true
        replyTextView.isRichText = false
        replyTextView.importsGraphics = false
        replyTextView.isAutomaticQuoteSubstitutionEnabled = false
        replyTextView.isAutomaticDashSubstitutionEnabled = false
        replyTextView.isAutomaticTextReplacementEnabled = false
        replyTextView.isAutomaticSpellingCorrectionEnabled = false
        replyTextView.drawsBackground = false
        replyTextView.font = .systemFont(ofSize: 12.5)
        replyTextView.textColor = .labelColor
        replyTextView.insertionPointColor = .labelColor
        replyTextView.textContainerInset = NSSize(width: 6, height: 6)
        replyTextView.textContainer?.lineFragmentPadding = 0
        replyTextView.isVerticallyResizable = true
        replyTextView.isHorizontallyResizable = false
        replyTextView.autoresizingMask = [.width]
        replyTextView.textContainer?.widthTracksTextView = true
        replyTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        replyTextView.setAccessibilityIdentifier("agent-palette-reply-input")

        editorScrollView.documentView = replyTextView
        editorScrollView.drawsBackground = false
        editorScrollView.borderType = .noBorder
        editorScrollView.hasVerticalScroller = true
        editorScrollView.useThinScrollers()

        replyPlaceholderLabel.font = .systemFont(ofSize: 12.5)
        replyPlaceholderLabel.textColor = .placeholderTextColor
        replyPlaceholderLabel.isSelectable = false

        for view in [editorScrollView, replyPlaceholderLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            editorContainer.addSubview(view)
        }
        NSLayoutConstraint.activate([
            editorScrollView.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor),
            editorScrollView.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor),
            editorScrollView.topAnchor.constraint(equalTo: editorContainer.topAnchor),
            editorScrollView.bottomAnchor.constraint(equalTo: editorContainer.bottomAnchor),
            replyPlaceholderLabel.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor, constant: 8),
            replyPlaceholderLabel.topAnchor.constraint(equalTo: editorContainer.topAnchor, constant: 6),
        ])

        feedbackIcon.isHidden = true
        feedbackIcon.symbolConfiguration = .init(pointSize: 11, weight: .medium)
        feedbackLabel.font = .systemFont(ofSize: 11)
        feedbackLabel.textColor = .secondaryLabelColor
        feedbackLabel.lineBreakMode = .byTruncatingTail
        feedbackLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        feedbackLabel.setAccessibilityIdentifier("agent-palette-feedback")

        jumpButton.bezelStyle = .rounded
        jumpButton.controlSize = .regular
        jumpButton.target = self
        jumpButton.action = #selector(handleJump)
        jumpButton.setAccessibilityIdentifier("agent-palette-jump-button")

        insertButton.bezelStyle = .rounded
        insertButton.controlSize = .regular
        insertButton.target = self
        insertButton.action = #selector(handleInsert)
        insertButton.setAccessibilityIdentifier("agent-palette-insert-button")

        sendButton.bezelStyle = .rounded
        sendButton.controlSize = .regular
        sendButton.bezelColor = .controlAccentColor
        sendButton.target = self
        sendButton.action = #selector(handleSend)
        sendButton.setAccessibilityIdentifier("agent-palette-send-button")

        let headerRow = NSStackView(views: [scopeLabel, NSView(), badge, phaseLabel, readOnlyPill])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.setCustomSpacing(4, after: badge)

        let feedbackContainer = NSView()
        for view in [feedbackIcon, feedbackLabel] {
            view.translatesAutoresizingMaskIntoConstraints = false
            feedbackContainer.addSubview(view)
        }
        let withIcon = feedbackLabel.leadingAnchor.constraint(equalTo: feedbackIcon.trailingAnchor, constant: 4)
        let withoutIcon = feedbackLabel.leadingAnchor.constraint(equalTo: feedbackContainer.leadingAnchor)
        feedbackTextLeadingWithIcon = withIcon
        feedbackTextLeadingWithoutIcon = withoutIcon
        NSLayoutConstraint.activate([
            feedbackIcon.leadingAnchor.constraint(equalTo: feedbackContainer.leadingAnchor),
            feedbackIcon.centerYAnchor.constraint(equalTo: feedbackContainer.centerYAnchor),
            feedbackIcon.widthAnchor.constraint(equalToConstant: 12),
            feedbackIcon.heightAnchor.constraint(equalToConstant: 12),
            withoutIcon,
            feedbackLabel.trailingAnchor.constraint(lessThanOrEqualTo: feedbackContainer.trailingAnchor),
            feedbackLabel.centerYAnchor.constraint(equalTo: feedbackContainer.centerYAnchor),
        ])

        let actionRow = NSStackView(views: [feedbackContainer, jumpButton, insertButton, sendButton])
        actionRow.orientation = .horizontal
        actionRow.alignment = .centerY
        actionRow.spacing = 8
        feedbackContainer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        for view in [headerRow, previewContainer, editorContainer, actionRow] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            headerRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            headerRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            headerRow.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            headerRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 18),

            previewContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            previewContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            previewContainer.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 6),
            previewContainer.heightAnchor.constraint(equalToConstant: 76),

            editorContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            editorContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            editorContainer.topAnchor.constraint(equalTo: previewContainer.bottomAnchor, constant: 8),
            editorContainer.heightAnchor.constraint(equalToConstant: 56),

            actionRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            actionRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            actionRow.topAnchor.constraint(equalTo: editorContainer.bottomAnchor, constant: 8),
            actionRow.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            actionRow.heightAnchor.constraint(equalToConstant: 26),
        ])

        applyLocalization()
        updateAppearanceColors()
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
            previewContainer.layer?.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.32).cgColor
            previewContainer.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.35).cgColor
            editorContainer.layer?.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.75).cgColor
            editorContainer.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            readOnlyPill.layer?.backgroundColor = NSColor.quaternaryLabelColor.withAlphaComponent(0.25).cgColor
            readOnlyPill.layer?.borderColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor
        }
    }

    func applyLocalization() {
        readOnlyLabel.stringValue = String(localized: "Read Only")
        previewPlaceholderLabel.stringValue = String(localized: "No recent output")
        previewTextView.setAccessibilityLabel(String(localized: "Recent output preview"))
        let replyPlaceholder = String(localized: "Reply to selected agent")
        replyPlaceholderLabel.stringValue = replyPlaceholder
        replyTextView.setAccessibilityLabel(replyPlaceholder)
        replyTextView.setAccessibilityPlaceholderValue(replyPlaceholder)

        jumpButton.title = String(localized: "Jump")
        jumpButton.toolTip = String(localized: "Jump to agent pane (↩)")
        insertButton.title = String(localized: "Insert")
        insertButton.toolTip = String(localized: "Insert reply without submitting (⌥↩)")
        sendButton.title = String(localized: "Send Reply")
        sendButton.toolTip = String(localized: "Insert reply and submit Return (⌘↩)")
        setFeedback(currentFeedback)
    }

    func apply(
        scopeText: String,
        phase: ZshellAgentPhase,
        phaseTitle: String,
        phaseTooltip: String,
        detail: String,
        progress: Int?,
        isReadOnly: Bool,
        previewText: String,
        canWrite: Bool,
        maxBytes: Int
    ) {
        scopeLabel.stringValue = scopeText
        scopeLabel.toolTip = scopeText
        badge.apply(phase: phase, count: 1, detail: detail, progress: progress)
        phaseLabel.stringValue = phaseTitle
        phaseLabel.toolTip = phaseTooltip
        setReadOnly(isReadOnly)

        if previewTextView.string != previewText {
            previewTextView.string = previewText
            if !previewText.isEmpty {
                previewTextView.scrollRangeToVisible(NSRange(location: previewText.utf16.count, length: 0))
            }
        }
        previewPlaceholderLabel.isHidden = !previewText.isEmpty

        lastCanWrite = canWrite
        updatePlaceholderVisibility()
        updateActionButtons(canWrite: canWrite, maxBytes: maxBytes)
    }

    func setReadOnly(_ isReadOnly: Bool) {
        readOnlyPill.isHidden = !isReadOnly
    }

    func setReplyText(_ text: String) {
        replyTextView.undoManager?.removeAllActions()
        if replyTextView.string != text {
            replyTextView.string = text
        }
        replyTextView.setSelectedRange(NSRange(location: replyTextView.string.utf16.count, length: 0))
        updatePlaceholderVisibility()
    }

    func clearTransientState() {
        currentFeedback = nil
        previewTextView.string = ""
        previewPlaceholderLabel.isHidden = false
        setReplyText("")
    }

    func updatePlaceholderVisibility() {
        replyPlaceholderLabel.isHidden = !replyTextView.string.isEmpty
    }

    func setWriteEnabled(_ canWrite: Bool) {
        lastCanWrite = canWrite
        updateActionButtons(canWrite: canWrite, maxBytes: AgentPaletteController.maximumReplyBytes)
    }

    func updateActionButtons(canWrite: Bool, maxBytes: Int) {
        lastCanWrite = canWrite
        let text = replyTextView.string
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let withinLimit = text.utf8.count <= maxBytes
        insertButton.isEnabled = canWrite && hasText && withinLimit
        sendButton.isEnabled = canWrite && hasText && withinLimit
        jumpButton.isEnabled = true
    }

    func setFeedback(_ state: FeedbackState?) {
        currentFeedback = state
        guard let state else {
            feedbackIcon.isHidden = true
            feedbackTextLeadingWithIcon?.isActive = false
            feedbackTextLeadingWithoutIcon?.isActive = true
            feedbackLabel.stringValue = String(localized: "⌥↩ Insert · ⌘↩ Send")
            feedbackLabel.textColor = .tertiaryLabelColor
            feedbackLabel.toolTip = nil
            return
        }

        let symbolName: String
        let tint: NSColor
        if state.isError {
            symbolName = "exclamationmark.triangle.fill"
            tint = .systemRed
        } else if state.isReadOnlyNotice {
            symbolName = "lock.fill"
            tint = .secondaryLabelColor
        } else {
            symbolName = "checkmark.circle.fill"
            tint = .systemGreen
        }
        feedbackIcon.image = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)
        feedbackIcon.contentTintColor = tint
        feedbackIcon.isHidden = false
        feedbackTextLeadingWithoutIcon?.isActive = false
        feedbackTextLeadingWithIcon?.isActive = true
        feedbackLabel.stringValue = state.text
        feedbackLabel.textColor = tint
        feedbackLabel.toolTip = state.text
    }

    @objc private func handleJump() { onJump?() }
    @objc private func handleInsert() { onInsert?() }
    @objc private func handleSend() { onSend?() }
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
