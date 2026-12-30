//
//  AppKitGitStashesView.swift
//  zshell
//

import AppKit

enum GitStashRowOperation: Equatable {
    case apply
    case pop
    case drop
}

@MainActor
final class GitStashesNSView: NSView, ScrollEdgeMotion.Container {
    private struct Snapshot: Equatable {
        let stashes: [GitStatusModel.StashEntry]
        let totalCount: Int
        let expandedStashIDs: Set<String>
        let fontScale: CGFloat
        let isBusy: Bool
        let loadingStashOID: String?
        let loadingOperation: GitStashRowOperation?
    }

    var onToggleStash: ((GitStatusModel.StashEntry) -> Void)?
    var onRetryLoadFiles: ((GitStatusModel.StashEntry) -> Void)?
    var onApplyStash: ((GitStatusModel.StashEntry) -> Void)?
    var onPopStash: ((GitStatusModel.StashEntry) -> Void)?
    var onDropStash: ((GitStatusModel.StashEntry) -> Void)?
    var onOpenDiff: ((GitStatusModel.StashEntry, GitStatusModel.StashEntry.FileChange) -> Void)?

    private var snapshot: Snapshot?
    private var language: String?
    private var orderedRows: [NSView] = []
    private var selectedStashOID: String?
    private var selectedFileID: String?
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

    override var isFlipped: Bool { true }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: requiredHeight)
    }

    var selectedStash: GitStatusModel.StashEntry? {
        guard let snapshot else { return nil }
        if let focused = window?.firstResponder as? NSView {
            if let row = enclosingRow(GitStashRowView.self, for: focused),
                let match = snapshot.stashes.first(where: { $0.oid == row.stash.oid })
            {
                return match
            }
            if let fileRow = enclosingRow(GitStashFileRowView.self, for: focused),
                let match = snapshot.stashes.first(where: { $0.oid == fileRow.stash.oid })
            {
                return match
            }
        }
        guard let selectedStashOID else { return nil }
        return snapshot.stashes.first { $0.oid == selectedStashOID }
    }

    var selectedFile: (GitStatusModel.StashEntry, GitStatusModel.StashEntry.FileChange)? {
        guard let snapshot else { return nil }
        if let focused = window?.firstResponder as? NSView,
            let fileRow = enclosingRow(GitStashFileRowView.self, for: focused),
            let stash = snapshot.stashes.first(where: { $0.oid == fileRow.stash.oid }),
            let file = stash.files.first(where: { $0.id == fileRow.change.id })
        {
            return (stash, file)
        }
        guard let selectedStashOID, let selectedFileID,
            let stash = snapshot.stashes.first(where: { $0.oid == selectedStashOID }),
            let file = stash.files.first(where: { $0.id == selectedFileID })
        else { return nil }
        return (stash, file)
    }

    func resetSelection() {
        selectedStashOID = nil
        selectedFileID = nil
    }

    func applyScrollMotion(_ motion: ScrollEdgeMotion) {
        motion.applyRows(orderedRows, as: .sidebar, includingAdjacentRows: true)
        needsDisplay = true
    }

    func canPerformCommand(_ command: AppCommand, isBusy: Bool) -> Bool {
        guard AppSettings.shared.isCommandEnabled(command) else { return false }
        switch command {
        case .gitCopyStashReference:
            return selectedStash != nil
        case .openStashDiff, .copyRelativePath:
            return selectedFile != nil
        case .gitStashApply, .gitStashPop, .gitStashDrop:
            return !isBusy && selectedStash != nil
        default:
            return false
        }
    }

    @discardableResult
    func performCommand(_ command: AppCommand, isBusy: Bool) -> Bool {
        guard canPerformCommand(command, isBusy: isBusy) else { return false }
        switch command {
        case .gitCopyStashReference:
            guard let stash = selectedStash else { return false }
            copyToPasteboard(stash.reference)
        case .openStashDiff:
            guard let (stash, file) = selectedFile else { return false }
            onOpenDiff?(stash, file)
        case .copyRelativePath:
            guard let (_, file) = selectedFile else { return false }
            copyToPasteboard(file.path)
        case .gitStashApply:
            guard let stash = selectedStash else { return false }
            onApplyStash?(stash)
        case .gitStashPop:
            guard let stash = selectedStash else { return false }
            onPopStash?(stash)
        case .gitStashDrop:
            guard let stash = selectedStash else { return false }
            onDropStash?(stash)
        default:
            return false
        }
        return true
    }

    func configure(
        stashes: [GitStatusModel.StashEntry],
        totalCount: Int,
        expandedStashIDs: Set<String>,
        fontScale: CGFloat,
        isBusy: Bool,
        loadingStashOID: String? = nil,
        loadingOperation: GitStashRowOperation? = nil
    ) {
        let next = Snapshot(
            stashes: stashes,
            totalCount: totalCount,
            expandedStashIDs: expandedStashIDs,
            fontScale: fontScale,
            isBusy: isBusy,
            loadingStashOID: loadingStashOID,
            loadingOperation: loadingOperation
        )
        let currentLanguage = AppLocalization.current.identifier
        guard snapshot != next || language != currentLanguage else {
            needsDisplay = true
            orderedRows.forEach { $0.needsDisplay = true }
            return
        }
        language = currentLanguage
        snapshot = next
        if let selectedStashOID, !stashes.contains(where: { $0.oid == selectedStashOID }) {
            self.selectedStashOID = nil
            selectedFileID = nil
        }
        rebuildRows(using: next)
    }

    override func layout() {
        super.layout()
        var y: CGFloat = 0
        for row in orderedRows {
            let height = row.intrinsicContentSize.height
            row.frame = NSRect(x: 0, y: y, width: bounds.width, height: height)
            y += height
        }
        (enclosingScrollView as? SidebarListScrollView)?.scheduleMotion()
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
        orderedRows.forEach { $0.needsDisplay = true }
    }

    private func rebuildRows(using snapshot: Snapshot) {
        orderedRows.forEach { $0.removeFromSuperview() }
        orderedRows.removeAll(keepingCapacity: true)

        let metrics = StashRowMetrics(fontScale: snapshot.fontScale)
        for stash in snapshot.stashes {
            let isExpanded = snapshot.expandedStashIDs.contains(stash.id)
            let isSelected = selectedStashOID == stash.oid && selectedFileID == nil
            let loadingOp = snapshot.loadingStashOID == stash.oid ? snapshot.loadingOperation : nil
            let row = GitStashRowView(
                stash: stash,
                isExpanded: isExpanded,
                isSelected: isSelected,
                isBusy: snapshot.isBusy,
                loadingOperation: loadingOp,
                metrics: metrics
            )
            row.onToggle = { [weak self] in
                self?.selectedStashOID = stash.oid
                self?.selectedFileID = nil
                self?.onToggleStash?(stash)
            }
            row.onApply = { [weak self] in
                self?.selectedStashOID = stash.oid
                self?.selectedFileID = nil
                self?.onApplyStash?(stash)
            }
            row.onPop = { [weak self] in
                self?.selectedStashOID = stash.oid
                self?.selectedFileID = nil
                self?.onPopStash?(stash)
            }
            row.onDrop = { [weak self] in
                self?.selectedStashOID = stash.oid
                self?.selectedFileID = nil
                self?.onDropStash?(stash)
            }
            addArrangedRow(row)

            guard isExpanded else { continue }
            if stash.isLoadingFiles {
                addArrangedRow(
                    GitStashStatusRowView(
                        text: String(localized: "Loading stash files"),
                        nested: true,
                        isLoading: true,
                        isError: false,
                        metrics: metrics,
                        onActivate: nil
                    )
                )
            } else if let error = stash.filesError {
                addArrangedRow(
                    GitStashStatusRowView(
                        text: error,
                        nested: true,
                        isLoading: false,
                        isError: true,
                        metrics: metrics,
                        onActivate: { [weak self] in
                            self?.selectedStashOID = stash.oid
                            self?.selectedFileID = nil
                            self?.onRetryLoadFiles?(stash)
                        }
                    )
                )
            } else if stash.filesLoaded && stash.files.isEmpty && stash.omittedFileCount == 0 {
                addArrangedRow(
                    GitStashStatusRowView(
                        text: String(localized: "No changed files"),
                        nested: true,
                        isLoading: false,
                        isError: false,
                        metrics: metrics,
                        onActivate: nil
                    )
                )
            } else {
                for file in stash.files {
                    let fileSelected = selectedStashOID == stash.oid && selectedFileID == file.id
                    let fileRow = GitStashFileRowView(
                        stash: stash,
                        change: file,
                        isSelected: fileSelected,
                        metrics: metrics
                    )
                    fileRow.onOpen = { [weak self] in
                        self?.selectedStashOID = stash.oid
                        self?.selectedFileID = file.id
                        guard AppSettings.shared.isCommandEnabled(.openStashDiff) else { return }
                        self?.onOpenDiff?(stash, file)
                    }
                    addArrangedRow(fileRow)
                }
                if stash.omittedFileCount > 0 {
                    addArrangedRow(
                        GitStashStatusRowView(
                            text: String(
                                localized: "\(stash.omittedFileCount) more files are not shown.",
                                comment:
                                    "Shown under an expanded stash when some changed paths are not listed. The placeholder is the number of omitted files."
                            ),
                            nested: true,
                            isLoading: false,
                            isError: false,
                            metrics: metrics,
                            onActivate: nil
                        )
                    )
                }
            }
        }

        if snapshot.totalCount > snapshot.stashes.count {
            addArrangedRow(
                GitStashStatusRowView(
                    text: String(
                        localized: "Showing \(snapshot.stashes.count) of \(snapshot.totalCount) stashes",
                        comment:
                            "Shown below the stash list when older stashes exceed the displayed limit. The placeholders are the displayed and total stash counts."
                    ),
                    nested: false,
                    isLoading: false,
                    isError: false,
                    metrics: metrics,
                    onActivate: nil
                )
            )
        }

        requiredHeight = orderedRows.reduce(0) { $0 + $1.intrinsicContentSize.height }
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    private func addArrangedRow(_ row: NSView) {
        addSubview(row)
        orderedRows.append(row)
    }

    private func enclosingRow<Row: NSView>(_ type: Row.Type, for view: NSView) -> Row? {
        var current: NSView? = view
        while let candidate = current, candidate !== self {
            if let row = candidate as? Row { return row }
            current = candidate.superview
        }
        return nil
    }
}

@MainActor
private struct StashRowMetrics {
    let layout: SidebarLayoutMetrics
    let scale: CGFloat
    let growthScale: CGFloat
    let titleHeight: CGFloat
    let metaHeight: CGFloat
    let stashHeight: CGFloat
    let fileHeight: CGFloat
    let messageFont: NSFont
    let metadataFont: NSFont
    let fileFont: NSFont
    let pathFont: NSFont
    let statusFont: NSFont

    init(fontScale: CGFloat) {
        let layout = SidebarLayoutMetrics(fontScale: fontScale)
        self.layout = layout
        scale = layout.fontScale
        growthScale = layout.growthScale
        titleHeight = layout.lineHeight(designedFontSize: 11.5, weight: .medium, minimum: 15)
        metaHeight = layout.lineHeight(designedFontSize: 9.5, minimum: 12)
        stashHeight = titleHeight + metaHeight + 9
        fileHeight = max(20, (23 * layout.growthScale).rounded(.up))
        messageFont = .systemFont(ofSize: 11.5 * layout.fontScale, weight: .medium)
        metadataFont = .systemFont(ofSize: 9.5 * layout.fontScale, weight: .regular)
        fileFont = .systemFont(ofSize: 11 * layout.fontScale, weight: .regular)
        pathFont = .systemFont(ofSize: 9.5 * layout.fontScale, weight: .regular)
        statusFont = .monospacedSystemFont(ofSize: 9.5 * layout.fontScale, weight: .semibold)
    }

    var leadingInset: CGFloat { 8 }
    var trailingInset: CGFloat { 8 }
    var chevronSize: CGFloat { layout.iconSize(10) }
    var contentX: CGFloat { leadingInset + chevronSize + 6 }
    var nestedRailX: CGFloat { leadingInset + chevronSize / 2 }
    var fileIconX: CGFloat { contentX + 2 }
    var fileIconSize: CGFloat { layout.iconSize(12) }
    var fileContentX: CGFloat { fileIconX + fileIconSize + 5 }
    var statusWidth: CGFloat { layout.iconSize(15) }
    var actionSlot: CGFloat { layout.slotSize(18) }
}

@MainActor
private final class GitStashToggleButton: NSButton {
    var onToggle: (() -> Void)?
    var onExpandState: ((Bool) -> Void)?

    override var isFlipped: Bool { true }
    override var focusRingMaskBounds: NSRect { bounds.insetBy(dx: 1, dy: 1) }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        title = ""
        isBordered = false
        setButtonType(.momentaryChange)
        focusRingType = .default
        target = self
        action = #selector(invoke)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func drawFocusRingMask() {
        NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 4, yRadius: 4).fill()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 36, 49:
            onToggle?()
        case 123:
            onExpandState?(false)
        case 124:
            onExpandState?(true)
        default:
            super.keyDown(with: event)
        }
    }

    @objc private func invoke() { onToggle?() }
}

@MainActor
private final class GitStashRowView: NSView {
    let stash: GitStatusModel.StashEntry
    let isExpanded: Bool
    let isSelected: Bool
    let isBusy: Bool
    let loadingOperation: GitStashRowOperation?
    let metrics: StashRowMetrics

    var onToggle: (() -> Void)?
    var onApply: (() -> Void)?
    var onPop: (() -> Void)?
    var onDrop: (() -> Void)?

    private let toggleButton = GitStashToggleButton()
    private let chevronView = NSImageView()
    private let messageLabel = NSTextField(labelWithString: "")
    private let metadataLabel = NSTextField(labelWithString: "")
    private let applyButton = GitPanelButton()
    private let popButton = GitPanelButton()
    private let dropButton = GitPanelButton()
    private var trackingAreaReference: NSTrackingArea?
    private var isHovered = false

    private var showsQuickActions: Bool {
        isHovered || isExpanded || isSelected || loadingOperation != nil
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: metrics.stashHeight)
    }

    init(
        stash: GitStatusModel.StashEntry,
        isExpanded: Bool,
        isSelected: Bool,
        isBusy: Bool,
        loadingOperation: GitStashRowOperation?,
        metrics: StashRowMetrics
    ) {
        self.stash = stash
        self.isExpanded = isExpanded
        self.isSelected = isSelected
        self.isBusy = isBusy
        self.loadingOperation = loadingOperation
        self.metrics = metrics
        super.init(frame: .zero)

        chevronView.image = NSImage(
            systemSymbolName: isExpanded ? "chevron.down" : "chevron.right",
            accessibilityDescription: nil
        )?.withSymbolConfiguration(.init(pointSize: 8 * metrics.scale, weight: .semibold))
        chevronView.contentTintColor = isExpanded ? Theme.accent : .secondaryLabelColor
        chevronView.setAccessibilityElement(false)

        messageLabel.stringValue = stash.message
        messageLabel.font = metrics.messageFont
        messageLabel.textColor = .labelColor
        messageLabel.maximumNumberOfLines = 1
        messageLabel.lineBreakMode = .byTruncatingTail
        messageLabel.setAccessibilityElement(false)

        var metadataParts = [stash.reference]
        if let branch = stash.branch { metadataParts.append(branch) }
        metadataParts.append(stash.relativeDate)
        metadataLabel.stringValue = metadataParts.joined(separator: " · ")
        metadataLabel.font = metrics.metadataFont
        metadataLabel.textColor = .secondaryLabelColor
        metadataLabel.maximumNumberOfLines = 1
        metadataLabel.lineBreakMode = .byTruncatingMiddle
        metadataLabel.setAccessibilityElement(false)

        for view in [chevronView, messageLabel, metadataLabel] as [NSView] {
            toggleButton.addSubview(view)
        }
        toggleButton.onToggle = { [weak self] in self?.onToggle?() }
        toggleButton.onExpandState = { [weak self] expand in
            guard let self, self.isExpanded != expand else { return }
            self.onToggle?()
        }

        let tipHeader = ([stash.reference, stash.shortOID, stash.branch, stash.relativeDate].compactMap { $0 })
            .joined(separator: " · ")
        toggleButton.toolTip = "\(tipHeader)\n\(stash.message)"
        toggleButton.setAccessibilityIdentifier("stashRow")
        toggleButton.setAccessibilityLabel(
            ([stash.message, stash.reference, stash.branch, stash.relativeDate].compactMap { $0 })
                .joined(separator: ", ")
        )
        toggleButton.setAccessibilityHelp(String(localized: "Shows files changed in this stash"))
        toggleButton.setAccessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed"))

        applyButton.configure(
            symbol: "tray.and.arrow.up",
            help: String(localized: "Apply Stash"),
            scale: metrics.scale,
            enabled: !isBusy && AppSettings.shared.isCommandEnabled(.gitStashApply),
            loading: loadingOperation == .apply
        )
        applyButton.onAction = { [weak self] in self?.onApply?() }

        popButton.configure(
            symbol: "arrow.uturn.up",
            help: String(localized: "Pop Stash"),
            scale: metrics.scale,
            enabled: !isBusy && AppSettings.shared.isCommandEnabled(.gitStashPop),
            loading: loadingOperation == .pop
        )
        popButton.onAction = { [weak self] in self?.onPop?() }

        dropButton.configure(
            symbol: "trash",
            help: String(localized: "Drop Stash"),
            scale: metrics.scale,
            enabled: !isBusy && AppSettings.shared.isCommandEnabled(.gitStashDrop),
            loading: loadingOperation == .drop
        )
        dropButton.onAction = { [weak self] in self?.onDrop?() }

        let contextMenu = makeContextMenu()
        self.menu = contextMenu
        toggleButton.menu = contextMenu

        for view in [toggleButton, applyButton, popButton, dropButton] as [NSView] {
            addSubview(view)
        }
        setAccessibilityElement(false)
        updateQuickActionVisibility()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(
            GitPanelMenuItem(
                title: String(localized: "Apply Stash"),
                command: .gitStashApply,
                enabled: !isBusy
            ) { [weak self] in self?.onApply?() }
        )
        menu.addItem(
            GitPanelMenuItem(
                title: String(localized: "Pop Stash"),
                command: .gitStashPop,
                enabled: !isBusy
            ) { [weak self] in self?.onPop?() }
        )
        menu.addItem(
            GitPanelMenuItem(
                title: String(localized: "Drop Stash"),
                command: .gitStashDrop,
                enabled: !isBusy
            ) { [weak self] in self?.onDrop?() }
        )
        menu.addItem(.separator())
        let reference = stash.reference
        menu.addItem(
            GitPanelMenuItem(
                title: String(localized: "Copy Stash Reference"),
                command: .gitCopyStashReference
            ) { copyToPasteboard(reference) }
        )
        return menu
    }

    private func updateQuickActionVisibility() {
        let show = showsQuickActions
        applyButton.isHidden = !show
        popButton.isHidden = !show
        dropButton.isHidden = !show
    }

    override func layout() {
        super.layout()
        updateQuickActionVisibility()

        let slot = metrics.actionSlot
        var trailing = bounds.width - metrics.trailingInset
        if showsQuickActions {
            let buttonY = max(0, (bounds.height - slot) / 2)
            for button in [dropButton, popButton, applyButton] {
                button.frame = NSRect(x: max(metrics.contentX, trailing - slot), y: buttonY, width: slot, height: slot)
                trailing = button.frame.minX - 2
            }
            trailing -= 2
        }

        let toggleWidth = max(0, trailing)
        toggleButton.frame = NSRect(x: 0, y: 0, width: toggleWidth, height: bounds.height)

        let top: CGFloat = 4
        let chevronY = top + (metrics.titleHeight - metrics.chevronSize) / 2
        chevronView.frame = NSRect(
            x: metrics.leadingInset,
            y: chevronY,
            width: metrics.chevronSize,
            height: metrics.chevronSize
        )
        let titleWidth = max(0, toggleWidth - metrics.contentX)
        messageLabel.frame = NSRect(x: metrics.contentX, y: top, width: titleWidth, height: metrics.titleHeight)
        let metaWidth = max(0, bounds.width - metrics.trailingInset - metrics.contentX)
        metadataLabel.frame = NSRect(
            x: metrics.contentX,
            y: top + metrics.titleHeight + 1,
            width: min(titleWidth, metaWidth),
            height: metrics.metaHeight
        )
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

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

    private func synchronizeHoverWithMouse() {
        guard let window, !isHiddenOrHasHiddenAncestor else {
            setHovered(false)
            return
        }
        setHovered(bounds.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)))
    }

    private func setHovered(_ hovered: Bool) {
        guard isHovered != hovered else { return }
        isHovered = hovered
        needsLayout = true
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isExpanded {
            Theme.accent.withAlphaComponent(0.08).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 4, yRadius: 4).fill()
        } else if isSelected {
            NSColor.labelColor.withAlphaComponent(0.09).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 4, yRadius: 4).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.045).setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 4, yRadius: 4).fill()
        }
    }
}

@MainActor
private final class GitStashFileRowView: NSView {
    let stash: GitStatusModel.StashEntry
    let change: GitStatusModel.StashEntry.FileChange
    let isSelected: Bool
    let metrics: StashRowMetrics
    var onOpen: (() -> Void)?

    private var trackingAreaReference: NSTrackingArea?
    private var isHovered = false
    private var opensDiff: Bool { AppSettings.shared.isCommandEnabled(.openStashDiff) }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { opensDiff }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: metrics.fileHeight)
    }
    override var focusRingMaskBounds: NSRect {
        NSRect(
            x: metrics.nestedRailX + 5,
            y: 1,
            width: max(0, bounds.width - metrics.nestedRailX - 7),
            height: max(0, bounds.height - 2)
        )
    }

    init(
        stash: GitStatusModel.StashEntry,
        change: GitStatusModel.StashEntry.FileChange,
        isSelected: Bool,
        metrics: StashRowMetrics
    ) {
        self.stash = stash
        self.change = change
        self.isSelected = isSelected
        self.metrics = metrics
        super.init(frame: .zero)
        focusRingType = .default
        toolTip = change.originalPath.map { "\($0) → \(change.path)" } ?? change.path
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityIdentifier("stashFileRow")
        setAccessibilityLabel("\(change.fileName), \(stashStatusName(for: change.status)), \(change.path)")
        setAccessibilityHelp(String(localized: "Opens changes"))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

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

    override func mouseEntered(with event: NSEvent) { setHovered(true) }
    override func mouseExited(with event: NSEvent) { setHovered(false) }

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
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.addItem(
            GitPanelMenuItem(
                title: String(localized: "Open Stash Diff"),
                command: .openStashDiff
            ) { [weak self] in self?.onOpen?() }
        )
        let path = change.path
        menu.addItem(
            GitPanelMenuItem(
                title: String(localized: "Copy Relative Path"),
                command: .copyRelativePath
            ) { copyToPasteboard(path) }
        )
        return menu
    }

    private func synchronizeHoverWithMouse() {
        guard let window, !isHiddenOrHasHiddenAncestor else {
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
        let rail = NSBezierPath()
        rail.lineWidth = 1
        rail.move(to: NSPoint(x: metrics.nestedRailX, y: 0))
        rail.line(to: NSPoint(x: metrics.nestedRailX, y: bounds.height))
        NSColor.labelColor.withAlphaComponent(0.16).setStroke()
        rail.stroke()

        if isSelected {
            NSColor.labelColor.withAlphaComponent(0.09).setFill()
            NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 4, yRadius: 4).fill()
        } else if isHovered {
            NSColor.labelColor.withAlphaComponent(0.055).setFill()
            NSBezierPath(roundedRect: focusRingMaskBounds, xRadius: 4, yRadius: 4).fill()
        }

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
                )
            )
        }
        let height = ceil(max(metrics.fileFont.pointSize, metrics.pathFont.pointSize) * 1.45)
        text.draw(
            with: NSRect(
                x: metrics.fileContentX,
                y: (bounds.height - height) / 2,
                width: max(
                    0,
                    bounds.width - metrics.fileContentX - metrics.statusWidth - metrics.trailingInset - 4
                ),
                height: height
            ),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            context: nil
        )

        (String(change.status) as NSString).draw(
            with: NSRect(
                x: bounds.width - metrics.statusWidth - metrics.trailingInset,
                y: (bounds.height - height) / 2,
                width: metrics.statusWidth,
                height: height
            ),
            options: [.usesLineFragmentOrigin],
            attributes: [
                .font: metrics.statusFont,
                .foregroundColor: stashStatusColor(for: change.status),
            ],
            context: nil
        )
    }
}

@MainActor
private final class GitStashStatusRowView: NSView {
    private let text: String
    private let nested: Bool
    private let isError: Bool
    private let metrics: StashRowMetrics
    private let onActivate: (() -> Void)?
    private let spinner = NSProgressIndicator()
    private let showsSpinner: Bool

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: metrics.fileHeight)
    }

    init(
        text: String,
        nested: Bool,
        isLoading: Bool,
        isError: Bool,
        metrics: StashRowMetrics,
        onActivate: (() -> Void)?
    ) {
        self.text = text
        self.nested = nested
        self.isError = isError
        self.metrics = metrics
        self.onActivate = onActivate
        self.showsSpinner = isLoading
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityElement(false)
        addSubview(spinner)
        if isLoading { spinner.startAnimation(nil) }
        setAccessibilityElement(true)
        setAccessibilityRole(onActivate == nil ? .staticText : .button)
        setAccessibilityLabel(text)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        guard showsSpinner else { return }
        let size = min(12, bounds.height - 4)
        let x = nested ? metrics.fileIconX : metrics.leadingInset
        spinner.frame = NSRect(x: x, y: (bounds.height - size) / 2, width: size, height: size)
    }

    override func mouseDown(with event: NSEvent) {
        onActivate?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let onActivate else { return false }
        onActivate()
        return true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if nested {
            let rail = NSBezierPath()
            rail.lineWidth = 1
            rail.move(to: NSPoint(x: metrics.nestedRailX, y: 0))
            rail.line(to: NSPoint(x: metrics.nestedRailX, y: bounds.height))
            NSColor.labelColor.withAlphaComponent(0.16).setStroke()
            rail.stroke()
        }
        let x: CGFloat = nested ? metrics.fileContentX : metrics.leadingInset + (showsSpinner ? 16 : 0)
        let height = ceil(metrics.pathFont.pointSize * 1.45)
        (text as NSString).draw(
            with: NSRect(
                x: x,
                y: (bounds.height - height) / 2,
                width: max(0, bounds.width - x - metrics.trailingInset),
                height: height
            ),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [
                .font: metrics.pathFont,
                .foregroundColor: isError ? NSColor.systemRed : NSColor.tertiaryLabelColor,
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

private func stashStatusName(for status: Character) -> String {
    switch status {
    case "M": String(localized: "Modified")
    case "A": String(localized: "Added")
    case "?": String(localized: "Untracked")
    case "D": String(localized: "Deleted")
    case "R": String(localized: "Renamed")
    case "C": String(localized: "Copied")
    case "U": String(localized: "Conflict")
    default: String(localized: "Changed")
    }
}

private func stashStatusColor(for status: Character) -> NSColor {
    switch status {
    case "M": NSColor(srgbRed: 0.82, green: 0.60, blue: 0.13, alpha: 1)
    case "A", "?": NSColor(srgbRed: 0.25, green: 0.73, blue: 0.31, alpha: 1)
    case "D": NSColor(srgbRed: 1.0, green: 0.48, blue: 0.45, alpha: 1)
    case "R", "C": NSColor(srgbRed: 0.35, green: 0.65, blue: 1.0, alpha: 1)
    case "U": NSColor(srgbRed: 0.74, green: 0.55, blue: 1.0, alpha: 1)
    default: .secondaryLabelColor
    }
}
