//
//  SettingsUpdatesPane.swift
//  zshell
//

import AppKit
import Combine
import QuartzCore

final class SettingsUpdatesPane: SettingsPaneViewController {
    private static let releasesPerPage = 5

    private let updater = Updater.shared
    private let automaticSwitch = SettingsSwitch { Updater.shared.automaticallyChecksForUpdates = $0 }
    private let automaticDownloadSwitch = SettingsSwitch { Updater.shared.automaticallyDownloadsUpdates = $0 }
    private let automaticInstallSwitch = SettingsSwitch { Updater.shared.automaticallyInstallsUpdates = $0 }
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let logStatusLabel = NSTextField(labelWithString: String(localized: "Loading Release Notes"))
    private let translationLabel = NSTextField(labelWithString: "")
    private let logSpinner = NSProgressIndicator()
    private let timeline = NSStackView()
    private var featured: SettingsReleaseNodeView?
    private var changelogTask: Task<Void, Never>?
    private var intervalsTask: Task<Void, Never>?
    private var changelogLoaded = false
    private var intervalsRefreshed = false
    private var releases: [UpdateChangelogRelease] = []
    private var intervalsByKey: [UpdateReleaseInterval.Key: UpdateReleaseInterval] = [:]
    private var currentPage = 0
    private var lastAvailableVersion: String?
    private var lastReleaseNotes: [String] = []
    private var lastPhase: UpdatePhase
    private var pendingCompletionWave: String?
    private lazy var starLink = SettingsFeedbackLink(
        title: String(localized: "Star on GitHub"), symbol: "star.fill", brandIcon: "github-mark",
        url: URL(string: "https://github.com/wzz6423/zshell")!, compact: true)

    override var headerAccessory: NSView? { starLink }

    private var previewHint: String? {
        #if DEBUG
            if !updater.isPreviewingUpdate { return "ZSHELL_DEBUG_UPDATE_PREVIEW=1" }
        #endif
        return nil
    }
    private lazy var updateControl = SettingsUpdateControl(
        action: { [weak self] in
            guard let self else { return }
            if let previewHint {
                statusLabel.stringValue = previewHint
                statusLabel.toolTip = "make update \(previewHint)"
                statusLabel.isHidden = false
            } else {
                updater.performUpdateAction()
            }
        },
        cancel: { [weak self] in self?.updater.cancelUpdate() })
    private lazy var updateMenu: NSMenu = {
        let menu = NSMenu()
        let skip = NSMenuItem(title: String(localized: "Skip This Version"), action: #selector(skipUpdate), keyEquivalent: "")
        skip.target = self
        menu.addItem(skip)
        return menu
    }()
    private lazy var versionLabel: NSTextField = {
        let version = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let label = NSTextField(labelWithString: "v\(version.flatMap { $0.isEmpty ? nil : $0 } ?? "unknown")")
        label.font = .systemFont(ofSize: SettingsMetrics.rowTitleFont.pointSize, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.setAccessibilityLabel(String(localized: "Version"))
        return label
    }()
    private lazy var versionRow: SettingsStackRow = {
        statusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.maximumNumberOfLines = 1
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let labels = NSStackView(views: [versionLabel, statusLabel])
        labels.orientation = .vertical
        labels.spacing = 3
        labels.alignment = .leading
        labels.detachesHiddenViews = true
        labels.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let icon = SettingsIconView(
            symbolName: "checkmark.seal.fill", color: SettingsCategory.updates.iconColor,
            size: SettingsMetrics.rowIconSize)
        let version = NSStackView(views: [icon, labels])
        version.spacing = SettingsMetrics.iconLabelGap
        version.alignment = .centerY
        return SettingsStackRow(views: [version, updateControl])
    }()
    private lazy var feedbackRow: SettingsCustomRow = {
        let feedback = SettingsFeedbackLink(
            title: String(localized: "Send Feedback"), symbol: "bubble.left",
            url: URL(string: "https://github.com/wzz6423/zshell/issues/new")!)
        let links = NSStackView(views: [
            SettingsFeedbackLink(
                title: "GitHub", brandIcon: "github-mark",
                url: URL(string: "https://github.com/wzz6423/zshell")!),
            SettingsFeedbackLink(
                title: "Gitee", brandIcon: "gitee",
                url: URL(string: "https://gitee.com/wzz6423/zshell")!),
        ])
        links.spacing = 8
        links.distribution = .fillEqually
        let stack = NSStackView(views: [feedback, links])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = links.spacing
        feedback.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        links.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        return SettingsCustomRow(stack)
    }()
    private lazy var automaticCheckRow = SettingsRow(
        title: String(localized: "Automatically check for updates"),
        control: automaticSwitch
    )
    private lazy var automaticDownloadRow = SettingsRow(
        title: String(localized: "Automatically download updates"),
        description: String(
            localized: "Downloads updates in the background. If automatic installation is off, updates install when you quit Zshell."),
        control: automaticDownloadSwitch
    )
    private lazy var automaticInstallRow = SettingsRow(
        title: String(localized: "Automatically install updates"),
        description: String(
            localized: "Installs downloaded updates and restarts Zshell automatically. Running terminal processes will stop."),
        control: automaticInstallSwitch
    )
    private lazy var updateGroup = SettingsGroup(
        header: String(localized: "Feedback & Updates"),
        rows: [feedbackRow, automaticCheckRow, automaticDownloadRow, automaticInstallRow, versionRow])
    private lazy var previousPageButton = SettingsActionButton(title: String(localized: "Previous")) { [weak self] in
        guard let self, self.currentPage > 0 else { return }
        self.currentPage -= 1
        self.showSelectedPage()
    }
    private lazy var nextPageButton = SettingsActionButton(title: String(localized: "Next")) { [weak self] in
        guard let self, self.currentPage + 1 < self.pageCount else { return }
        self.currentPage += 1
        self.showSelectedPage()
    }
    private lazy var pageLabel = NSTextField(labelWithString: "")
    private lazy var paginationRow = SettingsStackRow(centered: [previousPageButton, pageLabel, nextPageButton])
    private lazy var retryLogsButton = SettingsActionButton(title: String(localized: "Try Again")) { [weak self] in
        self?.loadReleaseNotes(retry: true)
    }
    private lazy var releaseNotesGroup = SettingsGroup(
        header: String(localized: "Release Notes"),
        rows: [
            SettingsStackRow(views: [logStatusLabel, logSpinner, retryLogsButton]),
            SettingsStackRow(views: [translationLabel]),
            SettingsCustomRow(timeline),
            paginationRow,
        ])

    private var history: [UpdateChangelogRelease] {
        guard let version = updater.availableUpdateVersion.map(UpdateChangelogParser.normalizedVersion) else { return releases }
        return releases.filter { UpdateChangelogParser.normalizedVersion($0.version) != version }
    }

    private var pageCount: Int {
        max(1, (history.count + Self.releasesPerPage - 1) / Self.releasesPerPage)
    }

    init() {
        lastPhase = Updater.shared.phase
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeGroups() -> [NSView] {
        timeline.orientation = .vertical
        timeline.alignment = .leading
        timeline.spacing = 0
        timeline.detachesHiddenViews = true
        logSpinner.style = .spinning
        logSpinner.controlSize = .small
        logStatusLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        logStatusLabel.textColor = .secondaryLabelColor
        translationLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        translationLabel.textColor = .secondaryLabelColor
        translationLabel.isHidden = true
        retryLogsButton.isHidden = true
        pageLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        pageLabel.textColor = .secondaryLabelColor
        for toggle in [automaticSwitch, automaticDownloadSwitch, automaticInstallSwitch] {
            toggle.setAccessibilityLabel(
                toggle === automaticSwitch
                    ? String(localized: "Automatically check for updates")
                    : toggle === automaticDownloadSwitch
                        ? String(localized: "Automatically download updates")
                        : String(localized: "Automatically install updates"))
        }
        return [updateGroup, releaseNotesGroup]
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        observe(
            updater.objectWillChange
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.syncFromUpdater() }
        )
        syncFromUpdater()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        loadReleaseNotes()
        refreshReleaseIntervals()
        playPendingCompletionWave()
        playPendingMotion()
    }

    func playPendingMotion() {
        updateControl.playPendingWave()
        updateControl.playPendingCompletionRipple()
    }

    override func viewWillDisappear() {
        changelogTask?.cancel()
        changelogTask = nil
        intervalsTask?.cancel()
        intervalsTask = nil
        logSpinner.stopAnimation(nil)
        super.viewWillDisappear()
    }

    private func syncFromUpdater() {
        let visibility = SettingsVisibility.current
        automaticSwitch.isOn = updater.automaticallyChecksForUpdates
        automaticDownloadSwitch.isOn = updater.automaticallyDownloadsUpdates
        updateGroup.setRowHidden(!visibility.automaticUpdateDownloads, at: 2)
        automaticInstallSwitch.isOn = updater.automaticallyInstallsUpdates
        updateGroup.setRowHidden(!visibility.automaticUpdateInstallation, at: 3)

        let phase = updater.phase
        let newVersion = updater.availableUpdateVersion
        let versionChanged = newVersion != lastAvailableVersion
        let notesChanged = updater.releaseNotes != lastReleaseNotes
        let detectedUpdate = phase == .available && (lastPhase != .available || versionChanged)
        let isBusy = [.checking, .downloading, .extracting, .installing].contains(phase)
        let wantsRestart = phase == .readyToInstall || (phase == .installing && updater.canPerformUpdateAction)
        let downloadCompleted = wantsRestart && lastPhase != .readyToInstall && lastPhase != .installing
        let title = wantsRestart ? String(localized: "Restart to Finish Update") : updater.updateActionTitle
        let buttonTitle: String
        let downloadProgress = phase == .downloading ? updater.downloadProgress : nil
        if let progress = downloadProgress {
            let format = FloatingPointFormatStyle<Double>.Percent(locale: AppLocalization.current.locale)
            let percentage = progress.formatted(format.precision(.fractionLength(0)))
            buttonTitle = String(localized: "\(title) — \(percentage)")
        } else {
            buttonTitle = title
        }
        let showsVersion = phase == .available || wantsRestart
        let subtitle = showsVersion ? newVersion.map { String(localized: "Version \($0)") } : previewHint
        let symbol = wantsRestart ? "checkmark" : "arrow.down"
        updateControl.present(
            title: buttonTitle, subtitle: subtitle, symbol: symbol,
            progress: downloadProgress,
            enabled: updater.canPerformUpdateAction || previewHint != nil, busy: isBusy,
            cancellable: isBusy && updater.canCancelUpdate,
            discoveryWave: detectedUpdate, completionRipple: downloadCompleted,
            persistentAura: phase == .idle || phase == .upToDate || wantsRestart)
        updateControl.actionMenu = updater.canSkipUpdate ? updateMenu : nil

        lastAvailableVersion = newVersion
        lastReleaseNotes = updater.releaseNotes

        statusLabel.textColor = phase == .failed ? .systemRed : .secondaryLabelColor
        switch phase {
        case .idle:
            if let lastCheck = updater.lastUpdateCheckDate {
                let format = Date.FormatStyle(date: .abbreviated, time: .shortened, locale: AppLocalization.current.locale)
                let timestamp = lastCheck.formatted(format)
                statusLabel.stringValue = String(localized: "Last checked \(timestamp)")
            } else {
                statusLabel.stringValue = String(localized: "Not checked yet")
            }
        case .available, .readyToInstall:
            statusLabel.stringValue = subtitle ?? ""
        case .upToDate:
            statusLabel.stringValue = String(localized: "Up to Date")
        case .failed:
            statusLabel.stringValue = updater.errorMessage ?? String(localized: "Update Failed")
        default:
            statusLabel.stringValue = ""
        }
        statusLabel.isHidden = statusLabel.stringValue.isEmpty
        statusLabel.toolTip = statusLabel.stringValue

        if versionChanged {
            pendingCompletionWave = nil
            if newVersion != nil { currentPage = 0 }
        }
        if versionChanged || notesChanged { renderTimeline() }

        if downloadCompleted {
            pendingCompletionWave = newVersion
            playPendingCompletionWave()
        }
        lastPhase = phase
    }

    @objc private func skipUpdate() {
        updater.skipUpdate()
    }

    private func loadReleaseNotes(retry: Bool = false) {
        guard !changelogLoaded, changelogTask == nil else { return }
        let languageIdentifier = AppLocalization.current.identifier
        logStatusLabel.stringValue = String(localized: "Loading Release Notes")
        logStatusLabel.textColor = .secondaryLabelColor
        logStatusLabel.isHidden = false
        retryLogsButton.isHidden = true
        logSpinner.isHidden = false
        logSpinner.startAnimation(nil)
        releaseNotesGroup.setRowHidden(true, at: 1)
        releaseNotesGroup.setRowHidden(false, at: 0)
        if retry { releases = [] }

        changelogTask = Task { [weak self] in
            do {
                let content = try await UpdateChangelogService.shared.load(languageIdentifier: languageIdentifier)
                guard !Task.isCancelled else { return }
                self?.finishLoadingReleaseNotes(content, languageIdentifier: languageIdentifier)
            } catch {
                guard !Task.isCancelled else { return }
                self?.failLoadingReleaseNotes()
            }
        }
    }

    private func finishLoadingReleaseNotes(_ content: UpdateChangelogContent, languageIdentifier: String) {
        changelogTask = nil
        changelogLoaded = true
        releases = content.releases
        applyIntervals(content.intervals)
        logSpinner.stopAnimation(nil)
        logSpinner.isHidden = true
        logStatusLabel.isHidden = true
        retryLogsButton.isHidden = true
        let isEnglish = languageIdentifier.lowercased().hasPrefix("en")
        translationLabel.isHidden = content.isTranslated || isEnglish
        if !translationLabel.isHidden {
            translationLabel.stringValue = String(localized: "Release notes are in English.")
        }
        releaseNotesGroup.setRowHidden(translationLabel.isHidden, at: 1)
        releaseNotesGroup.setRowHidden(true, at: 0)
        renderTimeline(animateAll: true)
    }

    private func refreshReleaseIntervals() {
        guard !intervalsRefreshed, intervalsTask == nil else { return }
        intervalsTask = Task { [weak self] in
            let loaded = await UpdateChangelogService.shared.refreshIntervals()
            guard !Task.isCancelled, let self else { return }
            self.intervalsTask = nil
            self.intervalsRefreshed = true
            if self.applyIntervals(loaded), self.changelogLoaded {
                self.renderTimeline(animateAll: false)
            }
        }
    }

    @discardableResult
    private func applyIntervals(_ intervals: [UpdateReleaseInterval]) -> Bool {
        var updated = intervalsByKey
        for interval in intervals {
            updated[interval.key] = interval
        }
        guard updated != intervalsByKey else { return false }
        intervalsByKey = updated
        return true
    }

    private func failLoadingReleaseNotes() {
        changelogTask = nil
        logSpinner.stopAnimation(nil)
        logSpinner.isHidden = true
        translationLabel.isHidden = true
        releaseNotesGroup.setRowHidden(true, at: 1)
        logStatusLabel.stringValue = String(localized: "Unable to Load Release Notes")
        logStatusLabel.textColor = .secondaryLabelColor
        logStatusLabel.isHidden = false
        retryLogsButton.isHidden = false
        releaseNotesGroup.setRowHidden(false, at: 0)
        renderTimeline()
    }

    private func showSelectedPage() {
        renderTimeline(animateAll: true)
        view.layoutSubtreeIfNeeded()
        if let first = timeline.arrangedSubviews.first(where: { $0 !== featured }) {
            first.scrollToVisible(NSRect(x: 0, y: max(0, first.bounds.maxY - 24), width: 1, height: 24))
        }
    }

    private func renderTimeline(animateAll: Bool = false) {
        let version = updater.availableUpdateVersion.map(UpdateChangelogParser.normalizedVersion)
        if featured?.version != version {
            featured?.removeFromSuperview()
            featured = nil
        }
        if let version {
            let notes = releases.first { UpdateChangelogParser.normalizedVersion($0.version) == version }?.notes ?? updater.releaseNotes
            let release = UpdateChangelogRelease(
                version: version, notes: notes.isEmpty ? [String(localized: "Release notes are not available yet.")] : notes)
            if let featured {
                featured.updateNotes(release.notes)
            } else {
                let card = SettingsReleaseNodeView(release: release, isAvailable: true, isFirst: true, isLast: true)
                featured = card
                timeline.insertArrangedSubview(card, at: 0)
                card.widthAnchor.constraint(equalTo: timeline.widthAnchor).isActive = true
                timeline.setCustomSpacing(14, after: card)
                card.animateEntrance(delay: 0)
            }
        }

        let history = history
        let count = history.count
        currentPage = min(currentPage, max(0, (count - 1) / Self.releasesPerPage))
        let start = currentPage * Self.releasesPerPage
        let end = min(start + Self.releasesPerPage, count)
        let visible = Array(history[start ..< end])

        for view in timeline.arrangedSubviews where view !== featured {
            timeline.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (offset, release) in visible.enumerated() {
            let nextInterval: UpdateReleaseInterval? =
                offset + 1 < visible.count
                ? intervalsByKey[UpdateReleaseInterval.Key(from: visible[offset + 1].version, to: release.version)]
                : nil
            let node = SettingsReleaseNodeView(
                release: release,
                isAvailable: false,
                isFirst: offset == 0,
                isLast: offset == visible.count - 1,
                hasFollowingInterval: nextInterval != nil
            )
            timeline.addArrangedSubview(node)
            node.widthAnchor.constraint(equalTo: timeline.widthAnchor).isActive = true
            if animateAll { node.animateEntrance(delay: Double(offset) * 0.045) }
            if let nextInterval {
                let intervalView = SettingsReleaseIntervalView(interval: nextInterval)
                timeline.addArrangedSubview(intervalView)
                intervalView.widthAnchor.constraint(equalTo: timeline.widthAnchor).isActive = true
                if animateAll { intervalView.animateEntrance(delay: (Double(offset) + 0.5) * 0.045) }
            }
        }
        releaseNotesGroup.setRowHidden(visible.isEmpty && featured == nil, at: 2)
        releaseNotesGroup.setRowHidden(count <= Self.releasesPerPage, at: 3)
        previousPageButton.isEnabled = currentPage > 0
        nextPageButton.isEnabled = currentPage + 1 < pageCount
        pageLabel.stringValue = "\(currentPage + 1) / \(pageCount)"
        playPendingCompletionWave()
    }

    private func playPendingCompletionWave() {
        guard let version = pendingCompletionWave, view.window?.isVisible == true,
            let node = featured, node.version == UpdateChangelogParser.normalizedVersion(version)
        else { return }
        pendingCompletionWave = nil
        view.layoutSubtreeIfNeeded()
        node.animateDownloadCompletion()
    }
}

enum SettingsReleaseIntervalFormatter {
    struct ContributorLink: Equatable {
        let login: String
        let range: NSRange
        let url: URL
    }

    struct FormattedSummary: Equatable {
        let text: String
        let links: [ContributorLink]
    }

    static func summary(for interval: UpdateReleaseInterval) -> String {
        formatted(for: interval).text
    }

    static func formatted(for interval: UpdateReleaseInterval) -> FormattedSummary {
        let commits = String(
            localized: "\(interval.commits) commits",
            comment: "Number of commits between two releases in the update timeline.")
        let days = String(
            localized: "\(interval.days) days",
            comment: "Number of days between two releases in the update timeline.")
        let base = String(localized: "\(commits), \(days)")
        guard !interval.contributors.isEmpty else {
            return FormattedSummary(text: base, links: [])
        }
        let handles = interval.contributors.map { "@\($0)" }.joined(separator: ", ")
        let contributors = String(
            localized: "\(interval.contributors.count) contributors (\(handles))",
            comment: "Number of contributors and comma-separated @GitHub usernames between two releases.")
        let text = String(localized: "\(base), \(contributors)")
        let nsText = text as NSString
        let handlesRange = nsText.range(of: handles, options: .backwards)
        guard handlesRange.location != NSNotFound else {
            return FormattedSummary(text: text, links: [])
        }
        var links: [ContributorLink] = []
        var cursor = handlesRange.location
        for login in interval.contributors {
            let token = "@\(login)"
            let tokenLength = (token as NSString).length
            let range = NSRange(location: cursor, length: tokenLength)
            cursor = NSMaxRange(range) + 2
            guard UpdateReleaseIntervalsParser.isValidGitHubLogin(login),
                NSMaxRange(range) <= nsText.length,
                nsText.substring(with: range) == token,
                let url = URL(string: "https://github.com/\(login)")
            else { continue }
            links.append(ContributorLink(login: login, range: range, url: url))
        }
        return FormattedSummary(text: text, links: links)
    }
}

/// Width-driven wrapping caption with clickable `@github_name` profile links.
final class SettingsReleaseIntervalCaptionView: NSView {
    private final class ContributorLinkAccessibilityElement: NSAccessibilityElement {
        private weak var owner: SettingsReleaseIntervalCaptionView?
        private let link: SettingsReleaseIntervalFormatter.ContributorLink

        init(owner: SettingsReleaseIntervalCaptionView, link: SettingsReleaseIntervalFormatter.ContributorLink) {
            self.owner = owner
            self.link = link
            super.init()
            setAccessibilityParent(owner)
            setAccessibilityRole(.link)
            setAccessibilityTitle("@\(link.login)")
            setAccessibilityURL(link.url)
        }

        override func accessibilityFrame() -> NSRect {
            guard let owner, let window = owner.window else { return .zero }
            let union = owner.linkRects(for: link).reduce(NSRect.null) { $0.union($1) }
            guard !union.isNull else { return .zero }
            return window.convertToScreen(owner.convert(union, to: nil))
        }

        override func accessibilityPerformPress() -> Bool {
            SettingsReleaseIntervalCaptionView.openURLHandler(link.url)
            return true
        }
    }

    static var openURLHandler: (URL) -> Void = { NSWorkspace.shared.open($0) }

    let text: String
    let links: [SettingsReleaseIntervalFormatter.ContributorLink]

    private let textStorage = NSTextStorage()
    private let layoutManager = NSLayoutManager()
    private let textContainer = NSTextContainer()
    private var hoverTrackingArea: NSTrackingArea?
    private var hoveredLinkIndex: Int?
    private var pressedLinkIndex: Int?
    private var measuredWidth: CGFloat = 0
    private var contentHeight: CGFloat = 0

    init(formatted: SettingsReleaseIntervalFormatter.FormattedSummary) {
        text = formatted.text
        links = formatted.links
        super.init(frame: .zero)
        textContainer.lineFragmentPadding = 0
        textContainer.lineBreakMode = .byWordWrapping
        textContainer.maximumNumberOfLines = 0
        textContainer.widthTracksTextView = false
        textContainer.heightTracksTextView = false
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)
        textStorage.setAttributedString(NSAttributedString(string: text))
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(text)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityDisplayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
        applyAttributes()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: contentHeight) }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil, hoveredLinkIndex != nil || pressedLinkIndex != nil {
            hoveredLinkIndex = nil
            pressedLinkIndex = nil
            applyAttributes()
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAttributes()
    }

    @objc private func accessibilityDisplayOptionsChanged() {
        applyAttributes()
    }

    private func applyAttributes() {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.alignment = .natural
        paragraph.baseWritingDirection = .natural
        let fullRange = NSRange(location: 0, length: textStorage.length)
        let increaseContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        textStorage.beginEditing()
        textStorage.setAttributes(
            [
                .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
                .underlineStyle: 0,
            ], range: fullRange)
        for (index, link) in links.enumerated() where NSMaxRange(link.range) <= textStorage.length {
            let underlined = hoveredLinkIndex == index || increaseContrast
            textStorage.addAttributes(
                [
                    .foregroundColor: NSColor.linkColor,
                    .underlineStyle: underlined ? NSUnderlineStyle.single.rawValue : 0,
                ], range: link.range)
        }
        textStorage.endEditing()
        needsDisplay = true
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.width != measuredWidth else { return }
        measuredWidth = bounds.width
        textContainer.containerSize = NSSize(width: measuredWidth, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let height = ceil(layoutManager.usedRect(for: textContainer).height)
        if contentHeight != height {
            contentHeight = height
            invalidateIntrinsicContentSize()
        }
        window?.invalidateCursorRects(for: self)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard bounds.width > 0 else { return }
        textContainer.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(for: textContainer)
        layoutManager.drawBackground(forGlyphRange: glyphRange, at: .zero)
        layoutManager.drawGlyphs(forGlyphRange: glyphRange, at: .zero)
    }

    func linkRects(for link: SettingsReleaseIntervalFormatter.ContributorLink) -> [NSRect] {
        guard bounds.width > 0, NSMaxRange(link.range) <= textStorage.length else { return [] }
        textContainer.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: textContainer)
        let glyphRange = layoutManager.glyphRange(forCharacterRange: link.range, actualCharacterRange: nil)
        var rects: [NSRect] = []
        layoutManager.enumerateEnclosingRects(
            forGlyphRange: glyphRange,
            withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
            in: textContainer
        ) { rect, _ in
            if !rect.isEmpty { rects.append(rect) }
        }
        return rects
    }

    func linkIndex(at point: NSPoint) -> Int? {
        guard bounds.contains(point) else { return nil }
        for (index, link) in links.enumerated() {
            if linkRects(for: link).contains(where: { $0.contains(point) }) {
                return index
            }
        }
        return nil
    }

    override func resetCursorRects() {
        discardCursorRects()
        for link in links {
            for rect in linkRects(for: link) {
                addCursorRect(rect, cursor: .pointingHand)
            }
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        let next = linkIndex(at: convert(event.locationInWindow, from: nil))
        if next != hoveredLinkIndex {
            hoveredLinkIndex = next
            applyAttributes()
        }
    }

    override func mouseExited(with event: NSEvent) {
        if hoveredLinkIndex != nil {
            hoveredLinkIndex = nil
            applyAttributes()
        }
    }

    override func mouseDown(with event: NSEvent) {
        let index = linkIndex(at: convert(event.locationInWindow, from: nil))
        pressedLinkIndex = index
        if index == nil {
            super.mouseDown(with: event)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard let pressed = pressedLinkIndex else {
            super.mouseUp(with: event)
            return
        }
        pressedLinkIndex = nil
        if linkIndex(at: convert(event.locationInWindow, from: nil)) == pressed {
            Self.openURLHandler(links[pressed].url)
        }
    }

    override func accessibilityChildren() -> [Any]? {
        links.map { ContributorLinkAccessibilityElement(owner: self, link: $0) }
    }
}

@MainActor
private final class SettingsReleaseIntervalView: NSView, ScrollEdgeMotion.Container {
    private let gutter = NSView()
    private let caption: SettingsReleaseIntervalCaptionView

    init(interval: UpdateReleaseInterval) {
        let formatted = SettingsReleaseIntervalFormatter.formatted(for: interval)
        caption = SettingsReleaseIntervalCaptionView(formatted: formatted)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(false)
        let row = NSStackView(views: [gutter, caption])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            gutter.widthAnchor.constraint(equalToConstant: 16),
            gutter.heightAnchor.constraint(equalTo: caption.heightAnchor),
            caption.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -28),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        super.layout()
        // Repaint the vertical rail whenever wrapping changes the view height.
        needsDisplay = true
    }

    func applyScrollMotion(_ motion: ScrollEdgeMotion) {
        motion.apply(caption)
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let railX = gutter.convert(NSPoint(x: gutter.bounds.midX, y: 0), to: self).x
        let tickY = gutter.convert(NSPoint(x: gutter.bounds.midX, y: gutter.bounds.maxY - 7), to: self).y
        let tickEndX = userInterfaceLayoutDirection == .rightToLeft ? railX - 5 : railX + 5
        NSColor.separatorColor.setStroke()
        let line = NSBezierPath()
        line.lineWidth = 1
        line.move(to: NSPoint(x: railX, y: bounds.minY))
        line.line(to: NSPoint(x: railX, y: bounds.maxY))
        line.move(to: NSPoint(x: railX, y: tickY))
        line.line(to: NSPoint(x: tickEndX, y: tickY))
        line.stroke()
    }

    func animateEntrance(delay: TimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        wantsLayer = true
        guard let layer else { return }
        let animation = CAAnimationGroup()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let move = CABasicAnimation(keyPath: "transform.translation.x")
        move.fromValue = userInterfaceLayoutDirection == .rightToLeft ? -12 : 12
        move.toValue = 0
        animation.animations = [fade, move]
        animation.duration = 0.28
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        animation.fillMode = .backwards
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "zshell.release.interval.reveal")
    }
}

/// Measure bullets only when the width changes, keeping Auto Layout work proportional to the release count.
private final class SettingsReleaseNotesView: NSView {
    private var measuredWidth: CGFloat = 0
    private var contentHeight: CGFloat = 0

    init(notes: [String]) {
        super.init(frame: .zero)
        for note in notes {
            let label = NSTextField(wrappingLabelWithString: "• \(note)")
            label.font = .systemFont(ofSize: NSFont.systemFontSize)
            addSubview(label)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: contentHeight) }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.width != measuredWidth else { return }
        measuredWidth = bounds.width
        let available = NSRect(x: 0, y: 0, width: measuredWidth, height: CGFloat.greatestFiniteMagnitude)
        var y: CGFloat = 0
        for case let label as NSTextField in subviews {
            if y > 0 { y += 6 }
            let height = ceil(label.cell?.cellSize(forBounds: available).height ?? label.intrinsicContentSize.height)
            label.frame = NSRect(x: 0, y: y, width: measuredWidth, height: height)
            y += height
        }
        if contentHeight != y {
            contentHeight = y
            invalidateIntrinsicContentSize()
        }
    }
}

@MainActor
private final class SettingsReleaseNodeView: NSView, ScrollEdgeMotion.Container {
    let version: String

    private let gutter = NSView()
    private let details = NSStackView()
    private var notes: [String] = []
    private let isAvailable: Bool
    private let isFirst: Bool
    private let isLast: Bool

    init(
        release: UpdateChangelogRelease, isAvailable: Bool, isFirst: Bool, isLast: Bool,
        hasFollowingInterval: Bool = false
    ) {
        version = release.version
        self.isAvailable = isAvailable
        self.isFirst = isFirst
        self.isLast = isLast
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Version \(release.version)"))
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 8

        if isAvailable {
            wantsLayer = true
            layer?.cornerRadius = SettingsMetrics.groupCornerRadius
            layer?.cornerCurve = .continuous
            layer?.masksToBounds = true
            let header = SettingsReleaseHeader(title: "v\(version)")
            header.translatesAutoresizingMaskIntoConstraints = false
            details.translatesAutoresizingMaskIntoConstraints = false
            addSubview(header)
            addSubview(details)
            NSLayoutConstraint.activate([
                header.topAnchor.constraint(equalTo: topAnchor),
                header.leadingAnchor.constraint(equalTo: leadingAnchor),
                header.trailingAnchor.constraint(equalTo: trailingAnchor),
                details.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 4),
                details.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
                details.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
                details.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            ])
            updateNotes(release.notes)
            return
        }

        let title = NSTextField(labelWithString: "v\(release.version)")
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        details.addArrangedSubview(title)
        updateNotes(release.notes)
        let row = NSStackView(views: [gutter, details])
        row.orientation = .horizontal
        row.alignment = .top
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            gutter.widthAnchor.constraint(equalToConstant: 16),
            gutter.heightAnchor.constraint(equalTo: details.heightAnchor),
            details.widthAnchor.constraint(equalTo: row.widthAnchor, constant: -28),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: hasFollowingInterval ? -10 : -14),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func updateNotes(_ notes: [String]) {
        guard self.notes != notes else { return }
        self.notes = notes
        setAccessibilityValue(notes.joined(separator: "\n"))
        if let previous = details.arrangedSubviews.last as? SettingsReleaseNotesView {
            details.removeArrangedSubview(previous)
            previous.removeFromSuperview()
        }
        let text = SettingsReleaseNotesView(notes: notes)
        details.addArrangedSubview(text)
        text.widthAnchor.constraint(equalTo: details.widthAnchor).isActive = true
    }

    private var dotCenter: NSPoint {
        if isAvailable { return NSPoint(x: details.frame.minX + 4, y: details.frame.maxY - 8) }
        return gutter.convert(NSPoint(x: gutter.bounds.midX, y: gutter.bounds.maxY - 7), to: self)
    }

    func applyScrollMotion(_ motion: ScrollEdgeMotion) {
        for item in details.arrangedSubviews {
            if let notes = item as? SettingsReleaseNotesView {
                motion.applyRows(notes.subviews, as: .content)
            } else {
                motion.apply(item)
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isAvailable {
            let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            NSColor.labelColor.withAlphaComponent(dark ? 0.055 : 0.028).setFill()
            bounds.fill()
            return
        }
        let center = dotCenter
        if !isFirst || !isLast {
            NSColor.separatorColor.setStroke()
            let line = NSBezierPath()
            line.lineWidth = 1
            line.move(to: NSPoint(x: center.x, y: isLast ? center.y : bounds.minY))
            line.line(to: NSPoint(x: center.x, y: isFirst ? center.y : bounds.maxY))
            line.stroke()
        }
        NSColor.secondaryLabelColor.setFill()
        NSBezierPath(ovalIn: NSRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8)).fill()
    }

    func animateEntrance(delay: TimeInterval) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        wantsLayer = true
        guard let layer else { return }
        let animation = CAAnimationGroup()
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue = 1
        let move = CABasicAnimation(keyPath: isAvailable ? "transform.scale" : "transform.translation.x")
        move.fromValue = isAvailable ? 0.94 : 12
        move.toValue = isAvailable ? 1 : 0
        animation.animations = [fade, move]
        animation.duration = 0.28
        animation.beginTime = layer.convertTime(CACurrentMediaTime(), from: nil) + delay
        animation.fillMode = .backwards
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        layer.add(animation, forKey: "zshell.release.node.reveal")
    }

    func animateDownloadCompletion() {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        wantsLayer = true
        guard let layer else { return }
        let center = dotCenter
        let rings = [CAShapeLayer(), CAShapeLayer()]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { rings.forEach { $0.removeFromSuperlayer() } }
        for (index, ring) in rings.enumerated() {
            ring.frame = NSRect(x: center.x - 6, y: center.y - 6, width: 12, height: 12)
            ring.path = CGPath(ellipseIn: ring.bounds.insetBy(dx: 0.8, dy: 0.8), transform: nil)
            ring.fillColor = NSColor.clear.cgColor
            ring.strokeColor = NSColor.controlAccentColor.cgColor
            ring.lineWidth = 1.2
            ring.opacity = 0
            layer.addSublayer(ring)

            let scale = CABasicAnimation(keyPath: "transform.scale")
            scale.fromValue = 0.8
            scale.toValue = 2.35
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.62
            fade.toValue = 0
            let animation = CAAnimationGroup()
            animation.animations = [scale, fade]
            animation.duration = 0.72
            animation.beginTime = ring.convertTime(CACurrentMediaTime(), from: nil) + Double(index) * 0.18
            animation.fillMode = .backwards
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            ring.add(animation, forKey: "zshell.release.node.download-wave")
        }
        CATransaction.commit()
    }
}
