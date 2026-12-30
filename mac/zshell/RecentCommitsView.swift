//
//  RecentCommitsView.swift
//  zshell
//

import AppKit
import SwiftUI

/// A compact native commit graph embedded in the legacy Git panel. The
/// history rows stay AppKit-owned so expanding a large commit does not create
/// a SwiftUI view tree for every changed path.
struct RecentCommitsView: NSViewRepresentable {
    @Binding private var expandedCommitIDs: Set<String>
    @ObservedObject private var themeChanges = Theme.changes

    let commits: [GitStatusModel.RecentCommit]
    let fontScale: CGFloat
    let hasMoreCommits: Bool
    let isLoadingMore: Bool
    let loadMore: () -> Bool
    let openDiff:
        (
            _ commit: GitStatusModel.RecentCommit,
            _ file: GitStatusModel.RecentCommit.FileChange
        ) -> Void

    init(
        commits: [GitStatusModel.RecentCommit],
        expandedCommitIDs: Binding<Set<String>>,
        fontScale: CGFloat,
        hasMoreCommits: Bool,
        isLoadingMore: Bool,
        loadMore: @escaping () -> Bool,
        openDiff:
            @escaping (
                _ commit: GitStatusModel.RecentCommit,
                _ file: GitStatusModel.RecentCommit.FileChange
            ) -> Void
    ) {
        self.commits = commits
        _expandedCommitIDs = expandedCommitIDs
        self.fontScale = fontScale
        self.hasMoreCommits = hasMoreCommits
        self.isLoadingMore = isLoadingMore
        self.loadMore = loadMore
        self.openDiff = openDiff
    }

    func makeNSView(context: Context) -> RecentCommitsNSView {
        RecentCommitsNSView()
    }

    func updateNSView(_ view: RecentCommitsNSView, context: Context) {
        _ = themeChanges
        view.onToggleCommit = { id in
            if expandedCommitIDs.contains(id) {
                expandedCommitIDs.remove(id)
            } else {
                expandedCommitIDs.insert(id)
            }
        }
        view.onOpenDiff = openDiff
        view.onLoadMore = loadMore
        view.configure(
            commits: commits,
            expandedCommitIDs: expandedCommitIDs,
            fontScale: fontScale,
            hasMoreCommits: hasMoreCommits,
            isLoadingMore: isLoadingMore
        )
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: RecentCommitsNSView,
        context: Context
    ) -> CGSize? {
        CGSize(width: proposal.width ?? 240, height: nsView.requiredHeight)
    }
}

@MainActor
final class RecentCommitsNSView: NSView, ScrollEdgeMotion.Container {
    private struct Snapshot: Equatable {
        let commits: [GitStatusModel.RecentCommit]
        let expandedCommitIDs: Set<String>
        let fontScale: CGFloat
        let hasMoreCommits: Bool
        let isLoadingMore: Bool
        let isRemote: Bool
        let isBusy: Bool
    }

    var onToggleCommit: ((String) -> Void)?
    var onLoadMore: (() -> Bool)?
    var onCreateBranch: ((GitStatusModel.RecentCommit) -> Void)?
    var onCherryPick: ((GitStatusModel.RecentCommit) -> Void)?
    var onRevert: ((GitStatusModel.RecentCommit) -> Void)?
    var onOpenDiff:
        (
            (
                GitStatusModel.RecentCommit,
                GitStatusModel.RecentCommit.FileChange
            ) -> Void
        )?
    private var snapshot: Snapshot?
    private var selectedCommitID: String?
    private var selectedFilePath: String?

    func resetSelection() {
        selectedCommitID = nil
        selectedFilePath = nil
    }

    @discardableResult
    func performCommand(_ command: AppCommand) -> Bool {
        guard canPerformCommand(command), let snapshot else { return false }
        let focused = window?.firstResponder
        let commit =
            (focused as? CommitGraphRowView)?.commit
            ?? (focused as? CommitFileRowView)?.commit
            ?? snapshot.commits.first { $0.id == selectedCommitID }
        guard let commit, snapshot.commits.contains(where: { $0.id == commit.id }) else { return false }
        switch command {
        case .gitCopyCommitHash: copyToPasteboard(commit.hash)
        case .gitCopyCommitMessage: copyToPasteboard(commit.subject)
        case .gitCreateBranchFromCommit: onCreateBranch?(commit)
        case .gitCherryPickCommit: onCherryPick?(commit)
        case .gitRevertCommit: onRevert?(commit)
        case .openCommitDiff, .copyRelativePath:
            let path = (focused as? CommitFileRowView)?.change?.path ?? selectedFilePath
            guard let file = commit.files.first(where: { $0.path == path }) else { return false }
            if command == .openCommitDiff { onOpenDiff?(commit, file) } else { copyToPasteboard(file.path) }
        default: return false
        }
        return true
    }

    func canPerformCommand(_ command: AppCommand) -> Bool {
        guard AppSettings.shared.isCommandEnabled(command), let snapshot else { return false }
        let focused = window?.firstResponder
        let commit =
            (focused as? CommitGraphRowView)?.commit
            ?? (focused as? CommitFileRowView)?.commit
            ?? snapshot.commits.first { $0.id == selectedCommitID }
        guard let commit, snapshot.commits.contains(where: { $0.id == commit.id }) else { return false }
        switch command {
        case .gitCopyCommitHash, .gitCopyCommitMessage: return true
        case .gitCreateBranchFromCommit, .gitCherryPickCommit, .gitRevertCommit:
            return !snapshot.isRemote && !snapshot.isBusy && GitStatusModel.isValidCommitHash(commit.hash)
        case .openCommitDiff, .copyRelativePath:
            return commit.files.contains(where: { $0.path == ((focused as? CommitFileRowView)?.change?.path ?? selectedFilePath) })
        default: return false
        }
    }
    private var language: String?
    private var orderedRows: [NSView] = []
    private weak var observedClipView: NSClipView?
    private var autoLoadRequestPending = false
    private(set) var requiredHeight: CGFloat = 0

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // Promote the container before child rows enable their layers; otherwise
        // AppKit's deferred ancestor layer build invokes _updateLayerGeometryFromView
        // and resets newly assigned row layer.transform values back to identity.
        wantsLayer = true
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
    }

    // Rail drawing depends on live scroll-edge row transforms and must stay
    // synchronized with clip-view scrolling instead of sliding overdraw tiles.
    override class var isCompatibleWithResponsiveScrolling: Bool { false }

    override var isFlipped: Bool { true }

    func applyScrollMotion(_ motion: ScrollEdgeMotion) {
        motion.register(self)
        motion.applyRows(orderedRows, as: .sidebar, includingAdjacentRows: true)
        needsDisplay = true
    }

    func didResetScrollMotion() {
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: requiredHeight)
    }

    func configure(
        commits: [GitStatusModel.RecentCommit],
        expandedCommitIDs: Set<String>,
        fontScale: CGFloat,
        hasMoreCommits: Bool,
        isLoadingMore: Bool,
        isRemote: Bool = false,
        isBusy: Bool = false
    ) {
        let next = Snapshot(
            commits: commits,
            expandedCommitIDs: expandedCommitIDs,
            fontScale: fontScale,
            hasMoreCommits: hasMoreCommits,
            isLoadingMore: isLoadingMore,
            isRemote: isRemote,
            isBusy: isBusy
        )
        let language = AppLocalization.current.identifier
        guard snapshot != next || self.language != language else {
            needsDisplay = true
            orderedRows.forEach { $0.needsDisplay = true }
            evaluateAutoLoadIfNeeded()
            return
        }
        if let selectedCommitID, !next.commits.contains(where: { $0.id == selectedCommitID }) {
            self.selectedCommitID = nil
            selectedFilePath = nil
        }
        if snapshot?.commits.count != next.commits.count
            || snapshot?.isLoadingMore != next.isLoadingMore
            || !next.hasMoreCommits
        {
            autoLoadRequestPending = false
        }
        self.language = language
        snapshot = next
        rebuildRows(using: next)
    }

    private func rebuildRows(using snapshot: Snapshot) {
        orderedRows.forEach { $0.removeFromSuperview() }
        orderedRows.removeAll(keepingCapacity: true)

        let metrics = CommitGraphMetrics(fontScale: snapshot.fontScale)
        for (commitIndex, commit) in snapshot.commits.enumerated() {
            let isExpanded = snapshot.expandedCommitIDs.contains(commit.id)
            let isLastCommit = commitIndex == snapshot.commits.count - 1
            let row = CommitGraphRowView(
                commit: commit,
                isFirst: commitIndex == 0,
                continuesBelow: isExpanded || !isLastCommit,
                isExpanded: isExpanded,
                metrics: metrics
            )
            row.isMutationAllowed = { [weak self] in
                guard let current = self?.snapshot else { return false }
                return !current.isRemote && !current.isBusy
            }
            row.onSelect = { [weak self] id in
                self?.selectedCommitID = id
                self?.selectedFilePath = nil
            }
            row.onToggle = { [weak self] id in
                self?.selectedCommitID = id
                self?.selectedFilePath = nil
                self?.onToggleCommit?(id)
            }
            row.onCreateBranch = { [weak self] commit in
                self?.selectedCommitID = commit.id
                self?.selectedFilePath = nil
                self?.onCreateBranch?(commit)
            }
            row.onCherryPick = { [weak self] commit in
                self?.selectedCommitID = commit.id
                self?.selectedFilePath = nil
                self?.onCherryPick?(commit)
            }
            row.onRevert = { [weak self] commit in
                self?.selectedCommitID = commit.id
                self?.selectedFilePath = nil
                self?.onRevert?(commit)
            }
            addArrangedRow(row)

            guard isExpanded else { continue }
            let omittedFileCount = commit.omittedFileCount
            if commit.files.isEmpty && omittedFileCount == 0 {
                addArrangedRow(
                    CommitFileRowView(
                        commit: commit,
                        change: nil,
                        continuesBelow: !isLastCommit,
                        metrics: metrics,
                        onOpen: nil
                    ))
            } else {
                for (fileIndex, file) in commit.files.enumerated() {
                    let hasAnotherRow = fileIndex < commit.files.count - 1 || omittedFileCount > 0
                    addArrangedRow(
                        CommitFileRowView(
                            commit: commit,
                            change: file,
                            continuesBelow: hasAnotherRow || !isLastCommit,
                            metrics: metrics,
                            onOpen: { [weak self] in
                                self?.selectedCommitID = commit.id
                                self?.selectedFilePath = file.path
                                guard AppSettings.shared.isCommandEnabled(.openCommitDiff) else { return }
                                self?.onOpenDiff?(commit, file)
                            }
                        ))
                }
                if omittedFileCount > 0 {
                    // One static sentence for the unread tail. It is not a path,
                    // so it must not highlight, focus, or open a diff.
                    addArrangedRow(
                        CommitFileRowView(
                            commit: commit,
                            change: nil,
                            continuesBelow: !isLastCommit,
                            metrics: metrics,
                            onOpen: nil,
                            summary: String(
                                localized: "\(omittedFileCount) more files are not shown.",
                                comment:
                                    "Shown under an expanded commit when some changed paths are not listed. The placeholder is the number of omitted files."
                            )
                        ))
                }
            }
        }
        requiredHeight = orderedRows.reduce(0) { $0 + $1.intrinsicContentSize.height }
        invalidateIntrinsicContentSize()
        needsLayout = true
        DispatchQueue.main.async { [weak self] in
            self?.updateScrollObservation()
            self?.evaluateAutoLoadIfNeeded()
        }
    }

    private func addArrangedRow(_ row: NSView) {
        addSubview(row)
        orderedRows.append(row)
    }

    override func layout() {
        super.layout()
        var y: CGFloat = 0
        for row in orderedRows {
            let height = row.intrinsicContentSize.height
            row.frame = NSRect(x: 0, y: y, width: bounds.width, height: height)
            y += height
        }
        updateScrollObservation()
        evaluateAutoLoadIfNeeded()
        (enclosingScrollView as? SidebarListScrollView)?.updateMotion()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        var first = orderedRows.startIndex
        var end = orderedRows.endIndex
        while first < end {
            let middle = (first + end) / 2
            if orderedRows[middle].frame.maxY <= dirtyRect.minY { first = middle + 1 } else { end = middle }
        }
        for index in max(0, first - 1) ..< orderedRows.count {
            let row = orderedRows[index]
            if row.frame.minY - row.frame.height >= dirtyRect.maxY { break }
            let scale = row.layer?.transform.m11 ?? 1
            func connection(at x: CGFloat, above: Bool, nested: Bool = false) -> NSPoint {
                let adjacent = index + (above ? -1 : 1)
                let edge = above ? row.frame.minY : row.frame.maxY
                var point = NSPoint(
                    x: row.frame.midX + (x - row.bounds.midX) * scale,
                    y: row.frame.midY + (edge - row.frame.midY) * scale)
                if orderedRows.indices.contains(adjacent), !nested || orderedRows[adjacent] is CommitFileRowView {
                    let neighbor = orderedRows[adjacent]
                    let neighborScale = neighbor.layer?.transform.m11 ?? 1
                    let neighborEdge = above ? neighbor.frame.maxY : neighbor.frame.minY
                    point.x = (point.x + neighbor.frame.midX + (x - neighbor.bounds.midX) * neighborScale) / 2
                    point.y = (point.y + neighbor.frame.midY + (neighborEdge - neighbor.frame.midY) * neighborScale) / 2
                }
                return NSPoint(
                    x: row.bounds.midX + (point.x - row.frame.midX) / scale,
                    y: row.bounds.midY + (point.y - row.frame.midY) / scale)
            }
            NSGraphicsContext.saveGraphicsState()
            let translation = NSAffineTransform()
            translation.translateX(by: row.frame.midX, yBy: row.frame.midY)
            translation.scale(by: scale)
            translation.translateX(by: -row.bounds.midX, yBy: -row.bounds.midY)
            translation.concat()
            if let commit = row as? CommitGraphRowView {
                commit.drawGraph(
                    above: connection(at: commit.metrics.graphX, above: true),
                    below: connection(at: commit.metrics.graphX, above: false))
            }
            if let file = row as? CommitFileRowView {
                file.drawRails(
                    above: connection(at: file.metrics.graphX, above: true),
                    below: connection(at: file.metrics.graphX, above: false),
                    nestedAbove: connection(at: file.metrics.nestedRailX, above: true, nested: true),
                    nestedBelow: connection(at: file.metrics.nestedRailX, above: false, nested: true))
            }
            NSGraphicsContext.restoreGraphicsState()
        }
    }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        DispatchQueue.main.async { [weak self] in
            self?.updateScrollObservation()
            self?.evaluateAutoLoadIfNeeded()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateScrollObservation()
        evaluateAutoLoadIfNeeded()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        orderedRows.forEach { $0.needsDisplay = true }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// The history view lives inside the Git panel's existing SwiftUI scroll
    /// view. Observe its native clip view so reaching the last couple of rows
    /// requests another page without adding a SwiftUI sentinel or button.
    private func updateScrollObservation() {
        let clipView = enclosingScrollView?.contentView
        guard observedClipView !== clipView else { return }
        if let observedClipView {
            NotificationCenter.default.removeObserver(
                self,
                name: NSView.boundsDidChangeNotification,
                object: observedClipView
            )
        }
        observedClipView = clipView
        guard let clipView else { return }
        clipView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(scrollBoundsDidChange),
            name: NSView.boundsDidChangeNotification,
            object: clipView
        )
    }

    @objc private func scrollBoundsDidChange() {
        needsDisplay = true
        evaluateAutoLoadIfNeeded()
    }

    private func evaluateAutoLoadIfNeeded() {
        guard AppSettings.shared.isCommandEnabled(.gitLoadMoreCommits), window != nil, !isHiddenOrHasHiddenAncestor,
            let snapshot,
            snapshot.hasMoreCommits,
            !snapshot.isLoadingMore,
            !autoLoadRequestPending,
            requiredHeight > 0,
            let clipView = observedClipView ?? enclosingScrollView?.contentView
        else { return }
        let visibleRect = convert(clipView.bounds, from: clipView)
        let preloadDistance = max(44, clipView.bounds.height * 0.25)
        guard visibleRect.minY < requiredHeight,
            visibleRect.maxY >= requiredHeight - preloadDistance
        else { return }
        // Only latch requests the model accepted. A temporary rejection (for
        // example while a Git mutation is finishing) must remain retryable on
        // the next SwiftUI update or scroll/layout event.
        autoLoadRequestPending = onLoadMore?() == true
    }
}

@MainActor
private struct CommitGraphMetrics {
    let scale: CGFloat
    let growthScale: CGFloat
    let commitHeight: CGFloat
    let fileHeight: CGFloat
    let subjectFont: NSFont
    let metadataFont: NSFont
    let fileFont: NSFont
    let pathFont: NSFont
    let statusFont: NSFont

    init(fontScale: CGFloat) {
        let layout = SidebarLayoutMetrics(fontScale: fontScale)
        scale = layout.fontScale
        growthScale = layout.growthScale
        commitHeight = max(22, (26 * layout.growthScale).rounded(.up))
        fileHeight = max(20, (23 * layout.growthScale).rounded(.up))
        subjectFont = .systemFont(ofSize: 11.5 * layout.fontScale, weight: .regular)
        metadataFont = .systemFont(ofSize: 9.5 * layout.fontScale, weight: .medium)
        fileFont = .systemFont(ofSize: 11 * layout.fontScale, weight: .regular)
        pathFont = .systemFont(ofSize: 9.5 * layout.fontScale, weight: .regular)
        statusFont = .monospacedSystemFont(
            ofSize: 9.5 * layout.fontScale,
            weight: .semibold
        )
    }

    var graphX: CGFloat { 14 * growthScale }
    var contentX: CGFloat { 27 * growthScale }
    var nestedRailX: CGFloat { 35 * growthScale }
    var fileIconX: CGFloat { 45 * growthScale }
    var fileIconSize: CGFloat { 12 * growthScale }
    var fileContentX: CGFloat { fileIconX + fileIconSize + 4 * growthScale }
    var statusWidth: CGFloat { 18 * growthScale }
    var trailingInset: CGFloat { 6 * growthScale }
    var referenceHorizontalPadding: CGFloat { 7 * growthScale }
    var maximumReferenceWidth: CGFloat { 104 * growthScale }
}

@MainActor
private final class CommitGraphRowView: NSView {
    let commit: GitStatusModel.RecentCommit
    let isFirst: Bool
    let continuesBelow: Bool
    let isExpanded: Bool
    let metrics: CommitGraphMetrics
    var isMutationAllowed: (() -> Bool)?
    var onSelect: ((String) -> Void)?
    var onToggle: ((String) -> Void)?
    var onCreateBranch: ((GitStatusModel.RecentCommit) -> Void)?
    var onCherryPick: ((GitStatusModel.RecentCommit) -> Void)?
    var onRevert: ((GitStatusModel.RecentCommit) -> Void)?

    private var trackingAreaReference: NSTrackingArea?
    private var isHovered = false

    init(
        commit: GitStatusModel.RecentCommit,
        isFirst: Bool,
        continuesBelow: Bool,
        isExpanded: Bool,
        metrics: CommitGraphMetrics
    ) {
        self.commit = commit
        self.isFirst = isFirst
        self.continuesBelow = continuesBelow
        self.isExpanded = isExpanded
        self.metrics = metrics
        super.init(frame: .zero)
        focusRingType = .default
        toolTip =
            (["\(commit.shortHash) · \(commit.author) · \(commit.relativeDate)"]
            + commit.references).joined(separator: "\n")
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        let accessibilityLabel = String(
            localized: "\(commit.subject), \(commit.shortHash), by \(commit.author), \(commit.relativeDate)",
            comment: "Commit summary, short hash, author, and relative date for accessibility."
        )
        setAccessibilityLabel(([accessibilityLabel] + commit.references).joined(separator: ", "))
        setAccessibilityHelp(String(localized: "Shows files changed in this commit"))
        setAccessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: metrics.commitHeight)
    }
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 2, dy: 1) }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 4, yRadius: 4).fill()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingAreaReference { removeTrackingArea(trackingAreaReference) }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaReference = area
        synchronizeHoverWithMouse()
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        onToggle?(commit.id)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 {
            onToggle?(commit.id)
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        onToggle?(commit.id)
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        window?.makeFirstResponder(self)
        onSelect?(commit.id)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let copyHashItem = menu.addItem(withTitle: String(localized: "Copy Commit Hash"), action: #selector(copyHash), keyEquivalent: "")
        let copyMessageItem = menu.addItem(
            withTitle: String(localized: "Copy Commit Message"), action: #selector(copyMessage), keyEquivalent: "")
        menu.addItem(.separator())
        let createBranchItem = menu.addItem(
            withTitle: String(localized: "Create Branch from Commit"),
            action: #selector(createBranchFromCommit),
            keyEquivalent: ""
        )
        let cherryPickItem = menu.addItem(
            withTitle: String(localized: "Cherry-Pick Commit"),
            action: #selector(cherryPickCommit),
            keyEquivalent: ""
        )
        let revertItem = menu.addItem(
            withTitle: String(localized: "Revert Commit"),
            action: #selector(revertCommit),
            keyEquivalent: ""
        )
        for item in [copyHashItem, copyMessageItem, createBranchItem, cherryPickItem, revertItem] {
            item.target = self
        }
        AppSettings.shared.configureCommandMenuItem(copyHashItem, for: .gitCopyCommitHash)
        AppSettings.shared.configureCommandMenuItem(copyMessageItem, for: .gitCopyCommitMessage)
        let mutationAllowed = (isMutationAllowed?() ?? false) && GitStatusModel.isValidCommitHash(commit.hash)
        for (item, command) in [
            (createBranchItem, AppCommand.gitCreateBranchFromCommit),
            (cherryPickItem, AppCommand.gitCherryPickCommit),
            (revertItem, AppCommand.gitRevertCommit),
        ] {
            AppSettings.shared.configureCommandMenuItem(item, for: command)
            item.isEnabled = item.isEnabled && mutationAllowed
        }
        return menu
    }

    @objc private func copyHash() {
        guard AppSettings.shared.isCommandEnabled(.gitCopyCommitHash) else { return }
        copyToPasteboard(commit.hash)
    }
    @objc private func copyMessage() {
        guard AppSettings.shared.isCommandEnabled(.gitCopyCommitMessage) else { return }
        copyToPasteboard(commit.subject)
    }
    @objc private func createBranchFromCommit() {
        guard AppSettings.shared.isCommandEnabled(.gitCreateBranchFromCommit),
            isMutationAllowed?() == true,
            GitStatusModel.isValidCommitHash(commit.hash)
        else { return }
        onCreateBranch?(commit)
    }
    @objc private func cherryPickCommit() {
        guard AppSettings.shared.isCommandEnabled(.gitCherryPickCommit),
            isMutationAllowed?() == true,
            GitStatusModel.isValidCommitHash(commit.hash)
        else { return }
        onCherryPick?(commit)
    }
    @objc private func revertCommit() {
        guard AppSettings.shared.isCommandEnabled(.gitRevertCommit),
            isMutationAllowed?() == true,
            GitStatusModel.isValidCommitHash(commit.hash)
        else { return }
        onRevert?(commit)
    }

    private func synchronizeHoverWithMouse() {
        guard let window else {
            setHovered(false)
            return
        }
        setHovered(bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }

    private func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isExpanded {
            Theme.accent.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 0), xRadius: 4, yRadius: 4).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.04).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 0), xRadius: 4, yRadius: 4).fill()
        }

        drawSummary()
    }

    func drawGraph(above: NSPoint, below: NSPoint) {
        let centerY = bounds.midY
        let center = NSPoint(x: metrics.graphX, y: centerY)
        let line = NSBezierPath()
        line.lineWidth = 1.5
        line.lineCapStyle = .round
        line.lineJoinStyle = .round
        line.move(to: isFirst ? center : above)
        line.line(to: center)
        if continuesBelow { line.line(to: below) }
        Theme.accent.withAlphaComponent(0.72).setStroke()
        line.stroke()

        Theme.accent.setFill()
        let radius: CGFloat = isExpanded ? 5 : 4
        NSBezierPath(
            ovalIn: NSRect(
                x: metrics.graphX - radius,
                y: centerY - radius,
                width: radius * 2,
                height: radius * 2
            )
        ).fill()
    }

    private func drawSummary() {
        let reference = primaryReference
        let badgeWidth = reference.map(referenceBadgeWidth) ?? 0
        if let reference {
            drawReferenceBadge(reference, width: badgeWidth)
        }

        let summary = NSMutableAttributedString(
            string: commit.subject,
            attributes: [
                .font: metrics.subjectFont,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]
        )
        summary.append(
            NSAttributedString(
                string: "  " + commit.author.uppercased(),
                attributes: [
                    .font: metrics.metadataFont,
                    .foregroundColor: NSColor.tertiaryLabelColor,
                ]
            ))
        let height = ceil(max(metrics.subjectFont.pointSize, metrics.metadataFont.pointSize) * 1.45)
        summary.draw(
            with: NSRect(
                x: metrics.contentX,
                y: (bounds.height - height) / 2,
                width: max(
                    0,
                    bounds.width - metrics.contentX - badgeWidth - metrics.trailingInset
                ),
                height: height
            ),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            context: nil
        )
    }

    private var primaryReference: String? {
        commit.references.first { $0.hasPrefix("tag: ") } ?? commit.references.first {
            $0.contains("/") && !$0.hasPrefix("HEAD -> ") && !$0.contains("/HEAD")
        }
            ?? commit.references.first.map {
                $0.hasPrefix("HEAD -> ") ? String($0.dropFirst("HEAD -> ".count)) : $0
            }
    }

    private func referenceBadgeWidth(_ reference: String) -> CGFloat {
        min(
            metrics.maximumReferenceWidth,
            ceil(
                (reference as NSString)
                    .size(withAttributes: [.font: metrics.metadataFont])
                    .width
            ) + metrics.referenceHorizontalPadding * 2
        )
    }

    private func drawReferenceBadge(_ reference: String, width: CGFloat) {
        let height = max(16 * metrics.growthScale, ceil(metrics.metadataFont.pointSize + 6))
        let rect = NSRect(
            x: bounds.width - width - 4 * metrics.growthScale,
            y: (bounds.height - height) / 2,
            width: width,
            height: height
        )
        Theme.accent.setFill()
        NSBezierPath(roundedRect: rect, xRadius: height / 2, yRadius: height / 2).fill()
        (reference as NSString).draw(
            with: rect.insetBy(
                dx: metrics.referenceHorizontalPadding,
                dy: (height - metrics.metadataFont.pointSize * 1.35) / 2
            ),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [
                .font: metrics.metadataFont,
                .foregroundColor: NSColor.white,
            ],
            context: nil
        )
    }
}

@MainActor
private final class CommitFileRowView: NSView {
    let commit: GitStatusModel.RecentCommit
    let change: GitStatusModel.RecentCommit.FileChange?
    let continuesBelow: Bool
    let metrics: CommitGraphMetrics
    let onOpen: (() -> Void)?
    /// Localized sentence for paths kept out of the row list. Not a file.
    let summary: String?
    private var trackingAreaReference: NSTrackingArea?
    private var isHovered = false
    private var opensDiff: Bool { change != nil && summary == nil && AppSettings.shared.isCommandEnabled(.openCommitDiff) }

    init(
        commit: GitStatusModel.RecentCommit,
        change: GitStatusModel.RecentCommit.FileChange?,
        continuesBelow: Bool,
        metrics: CommitGraphMetrics,
        onOpen: (() -> Void)?,
        summary: String? = nil
    ) {
        self.commit = commit
        self.change = change
        self.continuesBelow = continuesBelow
        self.metrics = metrics
        self.onOpen = onOpen
        self.summary = summary
        super.init(frame: .zero)
        if let summary {
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityLabel(summary)
        } else if let change {
            toolTip = change.path
            setAccessibilityElement(true)
            setAccessibilityRole(.button)
            setAccessibilityLabel("\(change.fileName), \(statusName(for: change.status)), \(change.path)")
            setAccessibilityHelp(String(localized: "Opens changes"))
        } else {
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityLabel(String(localized: "No changed files"))
        }
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { opensDiff }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: metrics.fileHeight)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaReference {
            removeTrackingArea(existing)
            trackingAreaReference = nil
        }
        // The omitted-file sentence is not a control, so it does not highlight.
        guard summary == nil else { return }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaReference = area
        synchronizeHoverWithMouse()
    }

    override func mouseEntered(with event: NSEvent) {
        setHovered(true)
    }

    override func mouseExited(with event: NSEvent) {
        setHovered(false)
    }

    override func mouseDown(with event: NSEvent) {
        guard opensDiff else { return }
        window?.makeFirstResponder(self)
        onOpen?()
    }

    override func keyDown(with event: NSEvent) {
        if opensDiff, event.keyCode == 36 || event.keyCode == 49 {
            onOpen?()
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard opensDiff else { return false }
        onOpen?()
        return true
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard change != nil, summary == nil else { return nil }
        let menu = NSMenu()
        let item = menu.addItem(
            withTitle: String(localized: "Copy Relative Path"),
            action: #selector(copyPath),
            keyEquivalent: ""
        )
        item.target = self
        menu.autoenablesItems = false
        AppSettings.shared.configureCommandMenuItem(item, for: .copyRelativePath)
        return menu
    }

    @objc private func copyPath() {
        guard AppSettings.shared.isCommandEnabled(.copyRelativePath) else { return }
        if let change { copyToPasteboard(change.path) }
    }

    private func synchronizeHoverWithMouse() {
        guard let window else {
            setHovered(false)
            return
        }
        setHovered(bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }

    private func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isHovered {
            NSColor.labelColor.withAlphaComponent(0.055).setFill()
            NSBezierPath(
                roundedRect: NSRect(
                    x: metrics.nestedRailX + 5,
                    y: 1,
                    width: max(0, bounds.width - metrics.nestedRailX - 7),
                    height: max(0, bounds.height - 2)
                ),
                xRadius: 4,
                yRadius: 4
            ).fill()
        }
        if let summary {
            drawSummary(summary)
            return
        }
        guard let change else {
            drawEmptyState()
            return
        }
        drawFile(change)
    }

    func drawRails(above: NSPoint, below: NSPoint, nestedAbove: NSPoint, nestedBelow: NSPoint) {
        let center = NSPoint(x: metrics.graphX, y: bounds.midY)
        let graph = NSBezierPath()
        graph.lineWidth = 1.5
        graph.lineCapStyle = .round
        graph.lineJoinStyle = .round
        graph.move(to: above)
        graph.line(to: center)
        if continuesBelow { graph.line(to: below) }
        Theme.accent.withAlphaComponent(0.72).setStroke()
        graph.stroke()

        let nested = NSBezierPath()
        nested.lineWidth = 1
        nested.lineCapStyle = .round
        nested.lineJoinStyle = .round
        nested.move(to: nestedAbove)
        nested.line(to: NSPoint(x: metrics.nestedRailX, y: bounds.midY))
        nested.line(to: nestedBelow)
        NSColor.labelColor.withAlphaComponent(0.18).setStroke()
        nested.stroke()
    }

    private func drawFile(_ change: GitStatusModel.RecentCommit.FileChange) {
        let symbolRect = NSRect(
            x: metrics.fileIconX,
            y: (bounds.height - metrics.fileIconSize) / 2,
            width: metrics.fileIconSize,
            height: metrics.fileIconSize
        )
        MaterialFileIcon.image(forPath: change.path, appearance: effectiveAppearance).draw(
            in: symbolRect,
            from: .zero,
            operation: .sourceOver,
            fraction: change.status == "D" ? 0.6 : 1
        )

        let text = NSMutableAttributedString(
            string: change.fileName,
            attributes: [
                .font: metrics.fileFont,
                .foregroundColor: NSColor.labelColor,
                .strikethroughStyle: change.status == "D" ? NSUnderlineStyle.single.rawValue : 0,
            ]
        )
        if !change.directory.isEmpty {
            text.append(
                NSAttributedString(
                    string: "  " + change.directory,
                    attributes: [
                        .font: metrics.pathFont,
                        .foregroundColor: NSColor.tertiaryLabelColor,
                    ]
                ))
        }
        let height = ceil(max(metrics.fileFont.pointSize, metrics.pathFont.pointSize) * 1.45)
        text.draw(
            with: NSRect(
                x: metrics.fileContentX,
                y: (bounds.height - height) / 2,
                width: max(
                    0,
                    bounds.width
                        - metrics.fileContentX
                        - metrics.statusWidth
                        - metrics.trailingInset
                ),
                height: height
            ),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            context: nil
        )

        (String(change.status) as NSString).draw(
            with: NSRect(
                x: bounds.width - metrics.statusWidth - 3 * metrics.growthScale,
                y: (bounds.height - height) / 2,
                width: metrics.statusWidth,
                height: height
            ),
            options: [.usesLineFragmentOrigin],
            attributes: [
                .font: metrics.statusFont,
                .foregroundColor: statusColor(for: change.status),
            ],
            context: nil
        )
    }

    private func drawEmptyState() {
        let text = String(localized: "No changed files") as NSString
        let height = ceil(metrics.pathFont.pointSize * 1.45)
        text.draw(
            in: NSRect(
                x: metrics.fileContentX,
                y: (bounds.height - height) / 2,
                width: max(0, bounds.width - metrics.fileContentX - metrics.trailingInset),
                height: height
            ),
            withAttributes: [
                .font: metrics.pathFont,
                .foregroundColor: NSColor.tertiaryLabelColor,
            ]
        )
    }

    private func drawSummary(_ summary: String) {
        let text = summary as NSString
        let height = ceil(metrics.pathFont.pointSize * 1.45)
        text.draw(
            with: NSRect(
                x: metrics.fileContentX,
                y: (bounds.height - height) / 2,
                width: max(0, bounds.width - metrics.fileContentX - metrics.trailingInset),
                height: height
            ),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [
                .font: metrics.pathFont,
                .foregroundColor: NSColor.tertiaryLabelColor,
            ],
            context: nil
        )
    }
}

@MainActor
private func copyToPasteboard(_ text: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
}

private func statusName(for status: Character) -> String {
    switch status {
    case "M": String(localized: "Modified")
    case "A": String(localized: "Added")
    case "D": String(localized: "Deleted")
    case "R": String(localized: "Renamed")
    case "C": String(localized: "Copied")
    case "U": String(localized: "Conflict")
    default: String(localized: "Changed")
    }
}

private func statusColor(for status: Character) -> NSColor {
    switch status {
    case "M": NSColor(srgbRed: 0.82, green: 0.60, blue: 0.13, alpha: 1)
    case "A": NSColor(srgbRed: 0.25, green: 0.73, blue: 0.31, alpha: 1)
    case "D": NSColor(srgbRed: 1.0, green: 0.48, blue: 0.45, alpha: 1)
    case "R", "C": NSColor(srgbRed: 0.35, green: 0.65, blue: 1.0, alpha: 1)
    case "U": NSColor(srgbRed: 0.74, green: 0.55, blue: 1.0, alpha: 1)
    default: .secondaryLabelColor
    }
}
