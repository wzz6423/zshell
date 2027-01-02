//
//  EditorGitBlameController.swift
//  zshell
//

import AppKit
import Combine

/// Pure AppKit controller managing the slim, opt-in Git blame bar mounted
/// inside `FileViewerContainerView`. Never modifies `STTextView`'s gutter.
@MainActor
final class EditorGitBlameController {
    let barView = EditorGitBlameBarView()

    var onOpenCommitDiff: ((GitCommitDiffTarget) -> Void)?
    var onAddToAgentDraft: ((String, AgentContextDraft.Source) -> Void)?

    private let file: FileTab
    private var blame: GitFileBlame?
    private var loadError: GitFileBlameError?
    private var isLoading = false
    private var currentLine = 1
    private var loadedRevision: UInt?
    private var loadedPath: String?
    private var blameGeneration: UInt = 0
    private var blameTask: Task<Void, Never>?
    private var commitLookupTask: Task<Void, Never>?
    private var commitLookupGeneration: UInt = 0
    private var observations: [AnyCancellable] = []
    private var palette = EditorPalette.theme(dark: true)

    init(file: FileTab) {
        self.file = file
        self.currentLine = max(1, EditorLineLocation.lineNumber(at: file.editorState.selectionLocation ?? 0, in: file.text))

        barView.onOpenCommitDiff = { [weak self] in self?.openCurrentCommitDiff() }
        barView.onCopyCommitHash = { [weak self] in self?.copyCurrentCommitHash() }
        barView.onShowHistory = { [weak self] anchor in self?.showHistory(anchoredTo: anchor) }
        barView.onAddToAgentDraft = { [weak self] in self?.addCurrentBlameToAgentDraft() }
        barView.onClose = { [weak self] in self?.file.isBlameEnabled = false }

        // `@Published` emits in `willSet`; hop onto the next main-queue turn so
        // every handler reads committed `FileTab` state instead of stale values.
        observations = [
            file.$isBlameEnabled.removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] enabled in
                self?.handleBlameEnabledChanged(enabled)
            },
            file.$blameRevision.dropFirst().receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.handleRevisionInvalidated()
            },
            file.$isDirty.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.refreshBar()
            },
            file.$path.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.handleRevisionInvalidated()
            },
            file.$isClosed.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { [weak self] closed in
                if closed { self?.cancel() }
            },
            NotificationCenter.default.publisher(for: AppLocalization.didChange).sink { [weak self] _ in
                self?.refreshBar()
            },
        ]
        refreshBar()
    }

    isolated deinit {
        blameTask?.cancel()
        commitLookupTask?.cancel()
    }

    var isVisible: Bool {
        file.isBlameEnabled && !file.isRemote && !file.isClosed
    }

    var barHeight: CGFloat {
        isVisible ? EditorGitBlameBarView.height : 0
    }

    func update(palette: EditorPalette) {
        self.palette = palette
        barView.applyPalette(palette)
        refreshBar()
    }

    func updateCursorLine(_ line: Int) {
        let clamped = max(1, line)
        guard currentLine != clamped else { return }
        currentLine = clamped
        refreshBar()
    }

    func cancel() {
        blameGeneration &+= 1
        blameTask?.cancel()
        blameTask = nil
        commitLookupGeneration &+= 1
        commitLookupTask?.cancel()
        commitLookupTask = nil
        isLoading = false
    }

    private func handleBlameEnabledChanged(_ enabled: Bool) {
        guard enabled, !file.isRemote, !file.isClosed else {
            cancel()
            refreshBar()
            return
        }
        currentLine = max(1, EditorLineLocation.lineNumber(at: file.editorState.selectionLocation ?? 0, in: file.text))
        if loadedRevision != file.blameRevision || loadedPath != file.path || (blame == nil && loadError == nil) {
            reloadBlame()
        } else {
            refreshBar()
        }
    }

    private func handleRevisionInvalidated() {
        blame = nil
        loadError = nil
        loadedRevision = nil
        loadedPath = nil
        cancel()
        if file.isBlameEnabled, !file.isRemote, !file.isClosed {
            reloadBlame()
        } else {
            refreshBar()
        }
    }

    func reloadBlame() {
        guard file.isBlameEnabled, !file.isRemote, !file.isClosed else {
            cancel()
            refreshBar()
            return
        }
        blameTask?.cancel()
        blameGeneration &+= 1
        let generation = blameGeneration
        let targetPath = file.path
        let targetRevision = file.blameRevision
        isLoading = true
        loadError = nil
        blame = nil
        refreshBar()

        blameTask = Task { [weak self] in
            let result = await GitFileBlameLoader.loadBlame(for: targetPath)
            guard let self else { return }
            defer {
                if self.blameGeneration == generation {
                    self.blameTask = nil
                }
            }
            guard !Task.isCancelled,
                self.blameGeneration == generation,
                self.file.isBlameEnabled,
                !self.file.isClosed,
                self.file.path == targetPath,
                self.file.blameRevision == targetRevision
            else { return }

            self.isLoading = false
            self.loadedRevision = targetRevision
            self.loadedPath = targetPath
            switch result {
            case .success(let loaded):
                self.blame = loaded
                self.loadError = nil
            case .failure(let error):
                if error == .cancelled { return }
                self.blame = nil
                self.loadError = error
            }
            self.refreshBar()
        }
    }

    private var currentBlameLine: GitBlameLine? {
        blame?.line(currentLine)
    }

    private var committedLine: (blame: GitFileBlame, line: GitBlameLine)? {
        guard let blame, let line = blame.line(currentLine),
            !line.isUncommitted, GitStatusModel.isValidCommitHash(line.commitHash)
        else { return nil }
        return (blame, line)
    }

    private func refreshBar() {
        let visible = isVisible
        barView.isHidden = !visible
        guard visible else { return }

        let canAddDraft = AppSettings.shared.isCommandEnabled(.agentContextDraft) && committedLine != nil
        let canOpenCommitDiff = AppSettings.shared.isCommandEnabled(.openCommitDiff) && committedLine != nil
        let canCopyHash = AppSettings.shared.isCommandEnabled(.gitCopyCommitHash) && committedLine != nil
        let canShowHistory = AppSettings.shared.isCommandEnabled(.editorFileGitHistory) && !file.isRemote

        let state: EditorGitBlameBarView.DisplayState
        if isLoading {
            state = .loading
        } else if let loadError {
            state = .error(loadError.localizedDescription)
        } else if let line = currentBlameLine {
            state = .line(line, isDirty: file.isDirty)
        } else if blame != nil {
            state = .noLine(isDirty: file.isDirty)
        } else {
            state = .loading
        }

        barView.configure(
            state: state,
            canOpenCommitDiff: canOpenCommitDiff,
            canCopyHash: canCopyHash,
            canShowHistory: canShowHistory,
            canAddToAgentDraft: canAddDraft
        )
    }

    private func openCurrentCommitDiff() {
        guard AppSettings.shared.isCommandEnabled(.openCommitDiff),
            let active = committedLine
        else { return }
        commitLookupTask?.cancel()
        commitLookupGeneration &+= 1
        let generation = commitLookupGeneration
        let targetLine = active.line
        let targetBlame = active.blame

        commitLookupTask = Task { [weak self] in
            let target = await GitFileBlameLoader.resolveCommitDiffTarget(for: targetLine, in: targetBlame)
            guard let self else { return }
            defer {
                if self.commitLookupGeneration == generation {
                    self.commitLookupTask = nil
                }
            }
            guard let target,
                !Task.isCancelled,
                self.commitLookupGeneration == generation,
                !self.file.isClosed
            else { return }
            self.routeOpenCommitDiff(target)
        }
    }

    private func copyCurrentCommitHash() {
        guard AppSettings.shared.isCommandEnabled(.gitCopyCommitHash),
            let active = committedLine
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(active.line.commitHash, forType: .string)
    }

    private func showHistory(anchoredTo anchor: NSView) {
        guard AppSettings.shared.isCommandEnabled(.editorFileGitHistory), !file.isRemote, !file.isClosed else { return }
        FileGitHistoryPopoverController.present(
            forPath: file.path,
            relativeTo: anchor,
            onOpenCommitDiff: { [weak self] target in
                self?.routeOpenCommitDiff(target)
            }
        )
    }

    private func addCurrentBlameToAgentDraft() {
        guard AppSettings.shared.isCommandEnabled(.agentContextDraft),
            let active = committedLine
        else { return }
        let line = active.line
        let path = line.filename ?? active.blame.relativePath
        let date = line.relativeDate()
        let location = "\(String(reflecting: path)):\(line.lineNumber) (\(line.shortHash))"
        var metadataParts = [line.author]
        if !date.isEmpty { metadataParts.append(date) }
        var excerptLines = [location, metadataParts.joined(separator: " · ")]
        if !line.summary.isEmpty { excerptLines.append(line.summary) }
        let excerpt = excerptLines.joined(separator: "\n")
        let source = AgentContextDraft.Source(kind: .diff, title: location, command: nil)

        if let onAddToAgentDraft {
            onAddToAgentDraft(excerpt, source)
            return
        }
        guard let owner = TerminalManager.owner(of: file) else { return }
        AgentContextDraftController.shared.append(excerpt, source: source, for: owner.project, manager: owner.manager)
    }

    private func routeOpenCommitDiff(_ target: GitCommitDiffTarget) {
        if let onOpenCommitDiff {
            onOpenCommitDiff(target)
            return
        }
        guard AppSettings.shared.isCommandEnabled(.openCommitDiff),
            let owner = TerminalManager.owner(of: file)
        else { return }
        owner.manager.selectedProjectID = owner.project.id
        owner.project.openCommitDiff(
            repoRoot: target.repoRoot,
            path: target.path,
            commitHash: target.commitHash,
            parentHash: target.parentHash,
            status: target.status,
            origPath: target.origPath
        )
    }
}

/// Slim horizontal bar shown above the source editor content when Git blame is enabled.
/// Adapts cleanly at narrow pane widths by collapsing secondary actions into an overflow menu.
@MainActor
final class EditorGitBlameBarView: NSView {
    static let height: CGFloat = 24
    static let compactCollapseWidth: CGFloat = 340

    enum DisplayState: Equatable {
        case loading
        case error(String)
        case noLine(isDirty: Bool)
        case line(GitBlameLine, isDirty: Bool)
    }

    var onOpenCommitDiff: (() -> Void)?
    var onCopyCommitHash: (() -> Void)?
    var onShowHistory: ((NSView) -> Void)?
    var onAddToAgentDraft: (() -> Void)?
    var onClose: (() -> Void)?

    private let spinner = NSProgressIndicator()
    private let statusIcon = NSImageView()
    private let infoLabel = NSTextField(labelWithString: "")
    private let dirtyBadge = NSTextField(labelWithString: "")
    private let divider = NSView()

    private let openDiffButton = WorkspaceChromeButton(
        symbol: "doc.text.magnifyingglass",
        label: ""
    )
    private let copyHashButton = WorkspaceChromeButton(
        symbol: "doc.on.doc",
        label: ""
    )
    private let historyButton = WorkspaceChromeButton(
        symbol: "clock.arrow.circlepath",
        label: ""
    )
    private let draftButton = WorkspaceChromeButton(
        symbol: "text.badge.plus",
        label: ""
    )
    private let overflowButton = WorkspaceChromeButton(
        symbol: "ellipsis.circle",
        label: ""
    )
    private let closeButton = WorkspaceChromeButton(
        symbol: "xmark",
        label: ""
    )

    private var state: DisplayState = .loading
    private var canOpenCommitDiff = false
    private var canCopyHash = false
    private var canShowHistory = false
    private var canAddToAgentDraft = false
    private var palette = EditorPalette.theme(dark: true)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        isHidden = true
        setAccessibilityElement(false)

        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false

        statusIcon.imageScaling = .scaleProportionallyDown

        infoLabel.lineBreakMode = .byTruncatingTail
        infoLabel.maximumNumberOfLines = 1
        infoLabel.cell?.truncatesLastVisibleLine = true
        infoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        infoLabel.setAccessibilityIdentifier("git-blame-bar.info")

        dirtyBadge.font = .systemFont(ofSize: 9.5, weight: .medium)
        dirtyBadge.lineBreakMode = .byTruncatingTail
        dirtyBadge.maximumNumberOfLines = 1
        dirtyBadge.wantsLayer = true
        dirtyBadge.layer?.cornerRadius = 3
        dirtyBadge.isHidden = true
        dirtyBadge.setAccessibilityIdentifier("git-blame-bar.dirty")

        divider.wantsLayer = true

        openDiffButton.setAccessibilityIdentifier("git-blame-bar.open-diff")
        copyHashButton.setAccessibilityIdentifier("git-blame-bar.copy-hash")
        historyButton.setAccessibilityIdentifier("git-blame-bar.history")
        draftButton.setAccessibilityIdentifier("git-blame-bar.agent-draft")
        overflowButton.setAccessibilityIdentifier("git-blame-bar.overflow")
        closeButton.setAccessibilityIdentifier("git-blame-bar.close")

        openDiffButton.onAction = { [weak self] in self?.onOpenCommitDiff?() }
        copyHashButton.onAction = { [weak self] in self?.onCopyCommitHash?() }
        historyButton.onAction = { [weak self] in
            guard let self else { return }
            self.onShowHistory?(self.historyButton)
        }
        draftButton.onAction = { [weak self] in self?.onAddToAgentDraft?() }
        overflowButton.onAction = { [weak self] in self?.showOverflowMenu() }
        closeButton.onAction = { [weak self] in self?.onClose?() }

        for view in [
            spinner, statusIcon, infoLabel, dirtyBadge,
            openDiffButton, copyHashButton, historyButton, draftButton, overflowButton, closeButton,
            divider,
        ] as [NSView] {
            addSubview(view)
        }

        updateAppearanceColors()
        localizeButtons()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func applyPalette(_ palette: EditorPalette) {
        self.palette = palette
        updateAppearanceColors()
        applyState()
    }

    func configure(
        state: DisplayState,
        canOpenCommitDiff: Bool,
        canCopyHash: Bool,
        canShowHistory: Bool,
        canAddToAgentDraft: Bool
    ) {
        self.state = state
        self.canOpenCommitDiff = canOpenCommitDiff
        self.canCopyHash = canCopyHash
        self.canShowHistory = canShowHistory
        self.canAddToAgentDraft = canAddToAgentDraft
        localizeButtons()
        applyState()
        needsLayout = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let side: CGFloat = 20
        let buttonY = (h - side) / 2
        let inset: CGFloat = 10
        let gap: CGFloat = 2
        let isNarrow = bounds.width < Self.compactCollapseWidth

        divider.frame = NSRect(x: 0, y: 0, width: bounds.width, height: 1)

        var trailing = bounds.width - inset

        // Close button is always visible.
        closeButton.isHidden = false
        closeButton.frame = NSRect(x: trailing - side, y: buttonY, width: side, height: side)
        trailing = closeButton.frame.minX - gap

        if isNarrow {
            openDiffButton.isHidden = true
            copyHashButton.isHidden = true
            draftButton.isHidden = true
            historyButton.isHidden = !canShowHistory
            if !historyButton.isHidden {
                historyButton.frame = NSRect(x: trailing - side, y: buttonY, width: side, height: side)
                trailing = historyButton.frame.minX - gap
            }
            let hasOverflow = canOpenCommitDiff || canCopyHash || canAddToAgentDraft
            overflowButton.isHidden = !hasOverflow
            if hasOverflow {
                overflowButton.frame = NSRect(x: trailing - side, y: buttonY, width: side, height: side)
                trailing = overflowButton.frame.minX - 6
            } else {
                trailing -= 4
            }
        } else {
            overflowButton.isHidden = true
            historyButton.isHidden = !canShowHistory
            draftButton.isHidden = !canAddToAgentDraft
            copyHashButton.isHidden = false
            openDiffButton.isHidden = false
            copyHashButton.isEnabled = canCopyHash
            openDiffButton.isEnabled = canOpenCommitDiff
            historyButton.isEnabled = canShowHistory
            draftButton.isEnabled = canAddToAgentDraft

            let orderedButtons = [historyButton, draftButton, copyHashButton, openDiffButton].filter { !$0.isHidden }
            for button in orderedButtons {
                button.frame = NSRect(x: trailing - side, y: buttonY, width: side, height: side)
                trailing = button.frame.minX - gap
            }
            trailing -= 4
        }

        var leading = inset
        if !spinner.isHidden {
            spinner.frame = NSRect(x: leading, y: (h - 12) / 2, width: 12, height: 12)
            leading = spinner.frame.maxX + 6
        } else if !statusIcon.isHidden {
            statusIcon.frame = NSRect(x: leading, y: (h - 12) / 2, width: 12, height: 12)
            leading = statusIcon.frame.maxX + 6
        }

        if !dirtyBadge.isHidden && !isNarrow {
            let badgeSize = dirtyBadge.intrinsicContentSize
            let badgeWidth = min(max(0, trailing - leading - 60), badgeSize.width + 8)
            if badgeWidth > 24 {
                let badgeHeight = min(15, badgeSize.height + 2)
                dirtyBadge.frame = NSRect(
                    x: trailing - badgeWidth,
                    y: (h - badgeHeight) / 2,
                    width: badgeWidth,
                    height: badgeHeight
                )
                trailing = dirtyBadge.frame.minX - 6
            } else {
                dirtyBadge.frame = .zero
            }
        } else {
            dirtyBadge.frame = .zero
        }

        let labelHeight = min(h, max(14, infoLabel.intrinsicContentSize.height))
        infoLabel.frame = NSRect(
            x: leading,
            y: (h - labelHeight) / 2,
            width: max(0, trailing - leading),
            height: labelHeight
        )
    }

    private func localizeButtons() {
        openDiffButton.configure(symbol: "doc.text.magnifyingglass", label: String(localized: "Open Commit Diff"), pointSize: 10.5)
        copyHashButton.configure(symbol: "doc.on.doc", label: String(localized: "Copy Commit Hash"), pointSize: 10.5)
        historyButton.configure(symbol: "clock.arrow.circlepath", label: String(localized: "File Git History"), pointSize: 10.5)
        draftButton.configure(symbol: "text.badge.plus", label: String(localized: "Add to Agent Draft"), pointSize: 10.5)
        overflowButton.configure(symbol: "ellipsis.circle", label: String(localized: "Options"), pointSize: 10.5)
        closeButton.configure(symbol: "xmark", label: String(localized: "Close"), pointSize: 10)
        dirtyBadge.stringValue = " " + String(localized: "Unsaved edits") + " "
        dirtyBadge.setAccessibilityLabel(String(localized: "Unsaved edits"))
    }

    private func applyState() {
        let warning = NSColor(red: 0.82, green: 0.60, blue: 0.13, alpha: 1)
        let locale = AppLocalization.current.locale

        switch state {
        case .loading:
            spinner.isHidden = false
            spinner.startAnimation(nil)
            statusIcon.isHidden = true
            dirtyBadge.isHidden = true
            let text = String(localized: "Loading Git blame")
            infoLabel.attributedStringValue = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            )
            infoLabel.toolTip = text
            infoLabel.setAccessibilityLabel(text)

        case .error(let message):
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            statusIcon.isHidden = false
            statusIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
            statusIcon.contentTintColor = warning
            dirtyBadge.isHidden = true
            infoLabel.attributedStringValue = NSAttributedString(
                string: message,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: warning,
                ]
            )
            infoLabel.toolTip = message
            infoLabel.setAccessibilityLabel(message)

        case .noLine(let isDirty):
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            statusIcon.isHidden = false
            statusIcon.image = NSImage(systemSymbolName: "person.text.rectangle", accessibilityDescription: nil)
            statusIcon.contentTintColor = .secondaryLabelColor
            dirtyBadge.isHidden = !isDirty
            let text = String(localized: "No Git blame for this line")
            infoLabel.attributedStringValue = NSAttributedString(
                string: text,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            )
            infoLabel.toolTip = isDirty ? "\(text) · \(String(localized: "Unsaved edits"))" : text
            infoLabel.setAccessibilityLabel(infoLabel.toolTip)

        case .line(let line, let isDirty):
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            statusIcon.isHidden = false
            statusIcon.image = NSImage(
                systemSymbolName: line.isUncommitted ? "pencil.line" : "clock.arrow.trianglehead.counterclockwise.rotate.90",
                accessibilityDescription: nil
            )
            statusIcon.contentTintColor = line.isUncommitted ? warning : .secondaryLabelColor
            dirtyBadge.isHidden = !isDirty

            let attributed = NSMutableAttributedString()
            if line.isUncommitted {
                let uncommitted = String(localized: "Not Committed Yet")
                attributed.append(
                    NSAttributedString(
                        string: uncommitted,
                        attributes: [
                            .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                            .foregroundColor: warning,
                        ]
                    )
                )
                infoLabel.toolTip = isDirty ? "\(uncommitted) · \(String(localized: "Unsaved edits"))" : uncommitted
            } else {
                let date = line.relativeDate(locale: locale)
                attributed.append(
                    NSAttributedString(
                        string: line.shortHash,
                        attributes: [
                            .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
                            .foregroundColor: NSColor.labelColor,
                        ]
                    )
                )
                var meta: [String] = []
                if !line.author.isEmpty { meta.append(line.author) }
                if !date.isEmpty { meta.append(date) }
                if !meta.isEmpty {
                    attributed.append(
                        NSAttributedString(
                            string: "  " + meta.joined(separator: " · "),
                            attributes: [
                                .font: NSFont.systemFont(ofSize: 11),
                                .foregroundColor: NSColor.secondaryLabelColor,
                            ]
                        )
                    )
                }
                if !line.summary.isEmpty {
                    attributed.append(
                        NSAttributedString(
                            string: "  " + line.summary,
                            attributes: [
                                .font: NSFont.systemFont(ofSize: 11),
                                .foregroundColor: NSColor.tertiaryLabelColor,
                            ]
                        )
                    )
                }
                var tooltipParts = ["\(line.shortHash) · \(line.author)"]
                if !date.isEmpty { tooltipParts.append(date) }
                if !line.summary.isEmpty { tooltipParts.append(line.summary) }
                if isDirty { tooltipParts.append(String(localized: "Unsaved edits")) }
                infoLabel.toolTip = tooltipParts.joined(separator: " · ")
            }
            infoLabel.attributedStringValue = attributed
            infoLabel.setAccessibilityLabel(infoLabel.toolTip)
        }
    }

    private func updateAppearanceColors() {
        let warning = NSColor(red: 0.82, green: 0.60, blue: 0.13, alpha: 1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = NSColor.labelColor.withAlphaComponent(0.035).cgColor
            divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.45).cgColor
            dirtyBadge.textColor = warning
            dirtyBadge.layer?.backgroundColor = warning.withAlphaComponent(0.14).cgColor
        }
    }

    private func showOverflowMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if canOpenCommitDiff {
            let item = menu.addItem(
                withTitle: String(localized: "Open Commit Diff"),
                action: #selector(overflowOpenDiff),
                keyEquivalent: ""
            )
            item.target = self
        }
        if canCopyHash {
            let item = menu.addItem(
                withTitle: String(localized: "Copy Commit Hash"),
                action: #selector(overflowCopyHash),
                keyEquivalent: ""
            )
            item.target = self
        }
        if canAddToAgentDraft {
            let item = menu.addItem(
                withTitle: String(localized: "Add to Agent Draft"),
                action: #selector(overflowAddDraft),
                keyEquivalent: ""
            )
            item.target = self
        }
        guard !menu.items.isEmpty else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: overflowButton.bounds.height + 2), in: overflowButton)
    }

    @objc private func overflowOpenDiff() { onOpenCommitDiff?() }
    @objc private func overflowCopyHash() { onCopyCommitHash?() }
    @objc private func overflowAddDraft() { onAddToAgentDraft?() }
}

// MARK: - File Git History Popover

/// Pure AppKit popover displaying rename-aware `git log --follow` history for a local file.
@MainActor
final class FileGitHistoryPopoverController: NSObject, NSPopoverDelegate {
    private static var activeController: FileGitHistoryPopoverController?

    let popover = NSPopover()
    let viewController: FileGitHistoryViewController

    private init(filePath: String, onOpenCommitDiff: @escaping (GitCommitDiffTarget) -> Void) {
        viewController = FileGitHistoryViewController(filePath: filePath)
        super.init()
        popover.behavior = .transient
        popover.animates = true
        popover.contentViewController = viewController
        popover.contentSize = NSSize(width: 420, height: 380)
        popover.delegate = self

        viewController.onOpenCommitDiff = { [weak self] target in
            self?.popover.performClose(nil)
            onOpenCommitDiff(target)
        }
    }

    static func present(
        forPath filePath: String,
        relativeTo positioningView: NSView,
        positioningRect: NSRect = .zero,
        preferredEdge: NSRectEdge = .minY,
        onOpenCommitDiff: @escaping (GitCommitDiffTarget) -> Void
    ) {
        activeController?.popover.performClose(nil)
        let controller = FileGitHistoryPopoverController(filePath: filePath, onOpenCommitDiff: onOpenCommitDiff)
        activeController = controller
        let rect = positioningRect.isEmpty ? positioningView.bounds : positioningRect
        controller.popover.show(relativeTo: rect, of: positioningView, preferredEdge: preferredEdge)
        controller.viewController.load()
    }

    static func dismissActive() {
        activeController?.popover.performClose(nil)
    }

    func popoverDidClose(_ notification: Notification) {
        viewController.cancel()
        if Self.activeController === self {
            Self.activeController = nil
        }
    }
}

@MainActor
final class FileGitHistoryViewController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate {
    let filePath: String
    var onOpenCommitDiff: ((GitCommitDiffTarget) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "")
    private let subtitleLabel = NSTextField(labelWithString: "")
    private let refreshButton = WorkspaceChromeButton(symbol: "arrow.clockwise", label: "")
    let searchField = NSSearchField()
    private let divider = NSView()
    private let scrollView = NSScrollView()
    let tableView = FileGitHistoryTableView()
    private let stateView = NSView()
    private let spinner = NSProgressIndicator()
    private let stateIcon = NSImageView()
    private let stateLabel = NSTextField(wrappingLabelWithString: "")
    private let retryButton = NSButton(title: "", target: nil, action: nil)

    private var repoRoot = ""
    private var relativePath = ""
    private var allCommits: [GitFileCommit] = []
    private(set) var filteredCommits: [GitFileCommit] = []
    private var isLoading = false
    private var loadError: GitFileBlameError?
    private var loadGeneration: UInt = 0
    private var loadTask: Task<Void, Never>?
    private var localizationObserver: NSObjectProtocol?

    init(filePath: String) {
        self.filePath = filePath
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    isolated deinit {
        loadTask?.cancel()
        if let localizationObserver {
            NotificationCenter.default.removeObserver(localizationObserver)
        }
    }

    override func loadView() {
        let root = FlippedHistoryContainerView(frame: NSRect(x: 0, y: 0, width: 420, height: 380))
        view = root

        titleLabel.font = .systemFont(ofSize: 12.5, weight: .semibold)
        titleLabel.lineBreakMode = .byTruncatingTail

        subtitleLabel.font = .systemFont(ofSize: 10.5)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingHead
        subtitleLabel.stringValue = (filePath as NSString).lastPathComponent
        subtitleLabel.toolTip = filePath

        refreshButton.onAction = { [weak self] in self?.load() }
        refreshButton.setAccessibilityIdentifier("file-git-history.refresh")

        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.controlSize = .small
        searchField.font = .systemFont(ofSize: 11.5)
        searchField.setAccessibilityIdentifier("file-git-history.search")

        divider.wantsLayer = true
        divider.layer?.backgroundColor = NSColor.separatorColor.withAlphaComponent(0.4).cgColor

        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = 46
        tableView.intercellSpacing = NSSize(width: 0, height: 1)
        tableView.backgroundColor = .clear
        tableView.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tableView.allowsMultipleSelection = false
        tableView.allowsEmptySelection = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(openClickedRow)
        tableView.onReturnKey = { [weak self] in self?.openSelectedCommitDiff() }
        tableView.menuForRow = { [weak self] row in self?.contextMenu(for: row) }
        tableView.setAccessibilityIdentifier("file-git-history.table")

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("commit"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)

        scrollView.documentView = tableView
        scrollView.useThinScrollers()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false

        stateIcon.imageScaling = .scaleProportionallyDown
        stateIcon.contentTintColor = .secondaryLabelColor

        stateLabel.font = .systemFont(ofSize: 11.5)
        stateLabel.textColor = .secondaryLabelColor
        stateLabel.alignment = .center
        stateLabel.maximumNumberOfLines = 4
        stateLabel.setAccessibilityIdentifier("file-git-history.state-label")

        retryButton.bezelStyle = .rounded
        retryButton.controlSize = .small
        retryButton.target = self
        retryButton.action = #selector(retryTapped)
        retryButton.setAccessibilityIdentifier("file-git-history.retry")

        for child in [spinner, stateIcon, stateLabel, retryButton] as [NSView] {
            stateView.addSubview(child)
        }
        for child in [titleLabel, subtitleLabel, refreshButton, searchField, divider, scrollView, stateView] as [NSView] {
            root.addSubview(child)
        }

        root.onLayout = { [weak self] in self?.layoutSubviews() }
        localizationObserver = NotificationCenter.default.addObserver(
            forName: AppLocalization.didChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshLocalization()
                self?.tableView.reloadData()
                self?.updateStateDisplay()
            }
        }
        refreshLocalization()
        updateStateDisplay()
        layoutSubviews()
    }

    private func layoutSubviews() {
        let bounds = view.bounds
        let inset: CGFloat = 12
        let width = max(0, bounds.width - inset * 2)

        refreshButton.frame = NSRect(x: bounds.width - inset - 22, y: 12, width: 22, height: 22)
        titleLabel.frame = NSRect(x: inset, y: 10, width: max(0, width - 28), height: 16)
        subtitleLabel.frame = NSRect(x: inset, y: 27, width: max(0, width - 28), height: 14)

        searchField.frame = NSRect(x: inset, y: 48, width: width, height: 24)
        divider.frame = NSRect(x: 0, y: 80, width: bounds.width, height: 1)

        let bodyFrame = NSRect(x: 0, y: 81, width: bounds.width, height: max(0, bounds.height - 81))
        scrollView.frame = bodyFrame
        tableView.sizeLastColumnToFit()
        stateView.frame = bodyFrame

        let centerX = bodyFrame.width / 2
        let centerY = bodyFrame.height / 2
        spinner.frame = NSRect(x: centerX - 8, y: centerY - 26, width: 16, height: 16)
        stateIcon.frame = NSRect(x: centerX - 10, y: centerY - 28, width: 20, height: 20)
        let textWidth = min(320, max(120, bodyFrame.width - 32))
        let textHeight = stateLabel.sizeThatFits(NSSize(width: textWidth, height: 120)).height
        stateLabel.frame = NSRect(x: (bodyFrame.width - textWidth) / 2, y: centerY - 2, width: textWidth, height: textHeight)
        let retrySize = retryButton.intrinsicContentSize
        retryButton.frame = NSRect(
            x: (bodyFrame.width - retrySize.width) / 2,
            y: stateLabel.frame.maxY + 10,
            width: retrySize.width,
            height: retrySize.height
        )
    }

    private func refreshLocalization() {
        titleLabel.stringValue = String(localized: "File Git History")
        refreshButton.configure(symbol: "arrow.clockwise", label: String(localized: "Refresh"), pointSize: 11)
        let searchPlaceholder = String(localized: "Search")
        searchField.placeholderString = searchPlaceholder
        searchField.setAccessibilityLabel(searchPlaceholder)
        retryButton.title = String(localized: "Retry")
        tableView.setAccessibilityLabel(String(localized: "File Git History"))
    }

    func load() {
        loadTask?.cancel()
        loadGeneration &+= 1
        let generation = loadGeneration
        let targetPath = filePath
        isLoading = true
        loadError = nil
        updateStateDisplay()

        loadTask = Task { [weak self] in
            let result = await GitFileBlameLoader.loadHistory(for: targetPath)
            guard let self else { return }
            defer {
                if self.loadGeneration == generation {
                    self.loadTask = nil
                }
            }
            guard !Task.isCancelled, self.loadGeneration == generation else { return }
            self.isLoading = false
            switch result {
            case .success(let loaded):
                self.repoRoot = loaded.repoRoot
                self.relativePath = loaded.relativePath
                self.allCommits = loaded.commits
                self.loadError = nil
                self.subtitleLabel.stringValue = loaded.relativePath
                self.subtitleLabel.toolTip = loaded.relativePath
                self.applyFilter()
            case .failure(let error):
                if error == .cancelled { return }
                self.allCommits = []
                self.filteredCommits = []
                self.loadError = error
                self.tableView.reloadData()
                self.updateStateDisplay()
            }
        }
    }

    func cancel() {
        loadGeneration &+= 1
        loadTask?.cancel()
        loadTask = nil
        isLoading = false
    }

    func applyFilter() {
        let query = searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if query.isEmpty {
            filteredCommits = allCommits
        } else {
            filteredCommits = allCommits.filter { commit in
                commit.subject.lowercased().contains(query)
                    || commit.author.lowercased().contains(query)
                    || commit.hash.lowercased().contains(query)
                    || commit.shortHash.lowercased().contains(query)
                    || commit.path.lowercased().contains(query)
                    || (commit.originalPath?.lowercased().contains(query) == true)
            }
        }
        tableView.reloadData()
        updateStateDisplay()
    }

    private func updateStateDisplay() {
        if isLoading {
            scrollView.isHidden = true
            stateView.isHidden = false
            spinner.isHidden = false
            spinner.startAnimation(nil)
            stateIcon.isHidden = true
            retryButton.isHidden = true
            stateLabel.stringValue = String(localized: "Loading commit history")
        } else if let loadError {
            scrollView.isHidden = true
            stateView.isHidden = false
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            stateIcon.isHidden = false
            stateIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
            stateLabel.stringValue = loadError.localizedDescription
            retryButton.isHidden = loadError == .untrackedFile || loadError == .notInRepository || loadError == .remoteFile
        } else if filteredCommits.isEmpty {
            scrollView.isHidden = true
            stateView.isHidden = false
            spinner.stopAnimation(nil)
            spinner.isHidden = true
            stateIcon.isHidden = false
            stateIcon.image = NSImage(systemSymbolName: "clock", accessibilityDescription: nil)
            retryButton.isHidden = true
            let hasQuery = !searchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            stateLabel.stringValue =
                hasQuery
                ? String(localized: "No matching commits")
                : String(localized: "No commits found")
        } else {
            spinner.stopAnimation(nil)
            stateView.isHidden = true
            scrollView.isHidden = false
        }
        view.needsLayout = true
    }

    @objc private func retryTapped() {
        load()
    }

    func controlTextDidChange(_ obj: Notification) {
        applyFilter()
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        filteredCommits.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filteredCommits.indices.contains(row) else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("FileGitHistoryCell")
        let cell =
            tableView.makeView(withIdentifier: identifier, owner: nil) as? FileGitHistoryRowView
            ?? FileGitHistoryRowView()
        cell.identifier = identifier
        cell.configure(commit: filteredCommits[row], currentRelativePath: relativePath)
        return cell
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        filteredCommits.indices.contains(row)
    }

    @objc private func openClickedRow() {
        let row = tableView.clickedRow
        guard filteredCommits.indices.contains(row) else { return }
        openCommitDiff(at: row)
    }

    @discardableResult
    func openSelectedCommitDiff() -> Bool {
        let row = tableView.selectedRow
        guard filteredCommits.indices.contains(row) else { return false }
        return openCommitDiff(at: row)
    }

    @discardableResult
    private func openCommitDiff(at row: Int) -> Bool {
        guard AppSettings.shared.isCommandEnabled(.openCommitDiff),
            filteredCommits.indices.contains(row),
            let target = GitFileBlameLoader.commitDiffTarget(for: filteredCommits[row], repoRoot: repoRoot)
        else { return false }
        onOpenCommitDiff?(target)
        return true
    }

    private func contextMenu(for row: Int) -> NSMenu? {
        guard filteredCommits.indices.contains(row) else { return nil }
        let commit = filteredCommits[row]
        let menu = NSMenu()
        menu.autoenablesItems = false

        let openItem = menu.addItem(
            withTitle: String(localized: "Open Commit Diff"),
            action: #selector(menuOpenCommitDiff(_:)),
            keyEquivalent: ""
        )
        openItem.target = self
        openItem.representedObject = commit
        openItem.isEnabled = AppSettings.shared.isCommandEnabled(.openCommitDiff)

        let copyHashItem = menu.addItem(
            withTitle: String(localized: "Copy Commit Hash"),
            action: #selector(menuCopyHash(_:)),
            keyEquivalent: ""
        )
        copyHashItem.target = self
        copyHashItem.representedObject = commit
        copyHashItem.isEnabled = AppSettings.shared.isCommandEnabled(.gitCopyCommitHash)

        let copyMessageItem = menu.addItem(
            withTitle: String(localized: "Copy Commit Message"),
            action: #selector(menuCopyMessage(_:)),
            keyEquivalent: ""
        )
        copyMessageItem.target = self
        copyMessageItem.representedObject = commit
        copyMessageItem.isEnabled = AppSettings.shared.isCommandEnabled(.gitCopyCommitMessage)

        return menu
    }

    @objc private func menuOpenCommitDiff(_ sender: NSMenuItem) {
        guard AppSettings.shared.isCommandEnabled(.openCommitDiff),
            let commit = sender.representedObject as? GitFileCommit,
            let target = GitFileBlameLoader.commitDiffTarget(for: commit, repoRoot: repoRoot)
        else { return }
        onOpenCommitDiff?(target)
    }

    @objc private func menuCopyHash(_ sender: NSMenuItem) {
        guard AppSettings.shared.isCommandEnabled(.gitCopyCommitHash),
            let commit = sender.representedObject as? GitFileCommit
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(commit.hash, forType: .string)
    }

    @objc private func menuCopyMessage(_ sender: NSMenuItem) {
        guard AppSettings.shared.isCommandEnabled(.gitCopyCommitMessage),
            let commit = sender.representedObject as? GitFileCommit
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(commit.subject, forType: .string)
    }
}

private final class FlippedHistoryContainerView: NSView {
    var onLayout: (() -> Void)?
    override var isFlipped: Bool { true }
    override func layout() {
        super.layout()
        onLayout?()
    }
}

final class FileGitHistoryTableView: NSTableView {
    var menuForRow: ((Int) -> NSMenu?)?
    var onReturnKey: (() -> Void)?

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        return menuForRow?(row)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 76 {
            onReturnKey?()
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class FileGitHistoryRowView: NSView {
    private let subjectLabel = NSTextField(labelWithString: "")
    private let hashLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let metaLabel = NSTextField(labelWithString: "")

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        subjectLabel.font = .systemFont(ofSize: 11.5, weight: .medium)
        subjectLabel.lineBreakMode = .byTruncatingTail
        subjectLabel.maximumNumberOfLines = 1

        hashLabel.font = .monospacedSystemFont(ofSize: 10, weight: .regular)
        hashLabel.textColor = .secondaryLabelColor
        hashLabel.maximumNumberOfLines = 1

        statusLabel.font = .monospacedSystemFont(ofSize: 9.5, weight: .semibold)
        statusLabel.alignment = .center
        statusLabel.maximumNumberOfLines = 1

        metaLabel.font = .systemFont(ofSize: 10.5)
        metaLabel.textColor = .secondaryLabelColor
        metaLabel.lineBreakMode = .byTruncatingMiddle
        metaLabel.maximumNumberOfLines = 1

        for view in [subjectLabel, hashLabel, statusLabel, metaLabel] {
            addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(commit: GitFileCommit, currentRelativePath: String) {
        let locale = AppLocalization.current.locale
        subjectLabel.stringValue = commit.subject.isEmpty ? commit.shortHash : commit.subject
        hashLabel.stringValue = commit.shortHash
        statusLabel.stringValue = String(commit.status)
        statusLabel.textColor = Self.statusColor(for: commit.status)

        var metaParts: [String] = []
        if !commit.author.isEmpty { metaParts.append(commit.author) }
        metaParts.append(commit.relativeDate(locale: locale))
        if let original = commit.originalPath, original != commit.path {
            metaParts.append("\(original) → \(commit.path)")
        } else if commit.path != currentRelativePath {
            metaParts.append(commit.path)
        }
        metaLabel.stringValue = metaParts.joined(separator: " · ")

        let statusName = Self.statusName(for: commit.status)
        toolTip = "\(commit.shortHash) · \(statusName) · \(metaLabel.stringValue)\n\(commit.subject)"
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(subjectLabel.stringValue), \(commit.shortHash), \(statusName), \(metaLabel.stringValue)")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let inset: CGFloat = 12
        let hashWidth = max(48, hashLabel.intrinsicContentSize.width + 2)
        let statusWidth: CGFloat = 16
        let trailingSpace = hashWidth + statusWidth + 10
        subjectLabel.frame = NSRect(
            x: inset,
            y: 6,
            width: max(0, bounds.width - inset * 2 - trailingSpace),
            height: 16
        )
        statusLabel.frame = NSRect(
            x: bounds.width - inset - hashWidth - statusWidth - 4,
            y: 7,
            width: statusWidth,
            height: 14
        )
        hashLabel.frame = NSRect(
            x: bounds.width - inset - hashWidth,
            y: 7,
            width: hashWidth,
            height: 14
        )
        metaLabel.frame = NSRect(
            x: inset,
            y: 25,
            width: max(0, bounds.width - inset * 2),
            height: 14
        )
    }

    private static func statusColor(for status: Character) -> NSColor {
        switch status {
        case "A": NSColor(calibratedRed: 0.25, green: 0.73, blue: 0.31, alpha: 1)
        case "D": NSColor(calibratedRed: 1, green: 0.48, blue: 0.45, alpha: 1)
        case "R", "C": NSColor(calibratedRed: 0.35, green: 0.65, blue: 1, alpha: 1)
        default: NSColor(calibratedRed: 0.82, green: 0.60, blue: 0.13, alpha: 1)
        }
    }

    private static func statusName(for status: Character) -> String {
        switch status {
        case "A": String(localized: "Added")
        case "D": String(localized: "Deleted")
        case "R": String(localized: "Renamed")
        case "C": String(localized: "Copied")
        default: String(localized: "Modified")
        }
    }
}
