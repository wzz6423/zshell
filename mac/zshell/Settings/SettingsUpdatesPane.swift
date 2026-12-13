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
    private var changelogTask: Task<Void, Never>?
    private var changelogLoaded = false
    private var releases: [UpdateChangelogRelease] = []
    private var currentPage = 0
    private var lastAvailableVersion: String?
    private var lastReleaseNotes: String?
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

    private var displayReleases: [UpdateChangelogRelease] {
        var result = releases
        guard let version = updater.availableUpdateVersion,
            !result.contains(where: { Self.normalizedVersion($0.version) == Self.normalizedVersion(version) })
        else { return result }
        let notes =
            updater.releaseNotes?.components(separatedBy: .newlines)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .filter({ !$0.isEmpty }) ?? []
        result.insert(
            UpdateChangelogRelease(
                version: Self.normalizedVersion(version),
                notes: notes.isEmpty ? [String(localized: "Release notes are not available yet.")] : notes
            ),
            at: 0
        )
        return result
    }

    private var pageCount: Int {
        max(1, (displayReleases.count + Self.releasesPerPage - 1) / Self.releasesPerPage)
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
        if versionChanged || notesChanged { renderTimeline(animatedVersion: versionChanged ? newVersion : nil) }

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
        renderTimeline(animatedVersion: updater.availableUpdateVersion, animateAll: true)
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
        if let first = timeline.arrangedSubviews.first {
            first.scrollToVisible(NSRect(x: 0, y: max(0, first.bounds.maxY - 24), width: 1, height: 24))
        }
    }

    private func renderTimeline(animatedVersion: String? = nil, animateAll: Bool = false) {
        let releases = displayReleases
        let count = releases.count
        currentPage = min(currentPage, max(0, (count - 1) / Self.releasesPerPage))
        let start = currentPage * Self.releasesPerPage
        let end = min(start + Self.releasesPerPage, count)
        let visible = start < end ? Array(releases[start ..< end]) : []

        for view in timeline.arrangedSubviews {
            timeline.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        for (offset, release) in visible.enumerated() {
            let isAvailable =
                updater.availableUpdateVersion.map {
                    Self.normalizedVersion($0) == Self.normalizedVersion(release.version)
                } ?? false
            let node = SettingsReleaseNodeView(
                release: release,
                isAvailable: isAvailable,
                isFirst: offset == 0,
                isLast: offset == visible.count - 1
            )
            timeline.addArrangedSubview(node)
            node.widthAnchor.constraint(equalTo: timeline.widthAnchor).isActive = true
            let isNew =
                animatedVersion.map {
                    Self.normalizedVersion($0) == Self.normalizedVersion(release.version)
                } ?? false
            if isNew || animateAll { node.animateEntrance(delay: Double(offset) * 0.045) }
        }
        releaseNotesGroup.setRowHidden(visible.isEmpty, at: 2)
        releaseNotesGroup.setRowHidden(count <= Self.releasesPerPage, at: 3)
        previousPageButton.isEnabled = currentPage > 0
        nextPageButton.isEnabled = currentPage + 1 < pageCount
        pageLabel.stringValue = "\(currentPage + 1) / \(pageCount)"
        playPendingCompletionWave()
    }

    private func playPendingCompletionWave() {
        guard let version = pendingCompletionWave, view.window?.isVisible == true,
            let node = timeline.arrangedSubviews.compactMap({ $0 as? SettingsReleaseNodeView }).first(where: {
                Self.normalizedVersion($0.version) == Self.normalizedVersion(version)
            })
        else { return }
        pendingCompletionWave = nil
        view.layoutSubtreeIfNeeded()
        node.animateDownloadCompletion()
    }

    private static func normalizedVersion(_ version: String) -> String {
        version.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "v" || $0 == "V" }).description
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
    private let isAvailable: Bool
    private let isFirst: Bool
    private let isLast: Bool

    init(release: UpdateChangelogRelease, isAvailable: Bool, isFirst: Bool, isLast: Bool) {
        version = release.version
        self.isAvailable = isAvailable
        self.isFirst = isFirst
        self.isLast = isLast
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "Version \(release.version)"))
        setAccessibilityValue(release.notes.joined(separator: "\n"))

        let title = NSTextField(labelWithString: "v\(release.version)")
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        title.textColor = isAvailable ? .controlAccentColor : .labelColor
        details.orientation = .vertical
        details.alignment = .leading
        details.spacing = 8
        details.addArrangedSubview(title)

        if !release.notes.isEmpty {
            let notes = SettingsReleaseNotesView(notes: release.notes)
            details.addArrangedSubview(notes)
            notes.widthAnchor.constraint(equalTo: details.widthAnchor).isActive = true
        }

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
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -14),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var dotCenter: NSPoint {
        gutter.convert(NSPoint(x: gutter.bounds.midX, y: gutter.bounds.maxY - 7), to: self)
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
        let center = dotCenter
        if !isFirst || !isLast {
            NSColor.separatorColor.setStroke()
            let line = NSBezierPath()
            line.lineWidth = 1
            line.move(to: NSPoint(x: center.x, y: isLast ? center.y : bounds.minY))
            line.line(to: NSPoint(x: center.x, y: isFirst ? center.y : bounds.maxY))
            line.stroke()
        }
        (isAvailable ? NSColor.controlAccentColor : NSColor.secondaryLabelColor).setFill()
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
        let move = CABasicAnimation(keyPath: "transform.translation.y")
        move.fromValue = -8
        move.toValue = 0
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

@MainActor
final class UpdateCompletionNoticeController {
    static let shared = UpdateCompletionNoticeController()

    private var panel: NSPanel?

    func show() {
        DispatchQueue.main.async { [weak self] in self?.present() }
    }

    private func present() {
        if let panel { dismiss(panel) }
        let host = NSApp.keyWindow ?? NSApp.mainWindow
        guard let screen = host?.screen ?? NSScreen.main else { return }
        let panel = makePanel()
        self.panel = panel
        let screenFrame = screen.visibleFrame
        let anchor = host?.frame ?? screenFrame
        let origin = NSPoint(
            x: max(screenFrame.minX + 12, min(anchor.maxX, screenFrame.maxX) - panel.frame.width - 16),
            y: max(screenFrame.minY + 12, min(anchor.maxY - (host == nil ? 16 : 44), screenFrame.maxY - 12) - panel.frame.height)
        )
        let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        panel.alphaValue = animate ? 0 : 1
        panel.setFrameOrigin(NSPoint(x: origin.x, y: origin.y + (animate ? 8 : 0)))
        host?.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        if animate {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                panel.animator().alphaValue = 1
                panel.animator().setFrameOrigin(origin)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self, weak panel] in
            guard let self, let panel, self.panel === panel else { return }
            if NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                self.dismiss(panel)
            } else {
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.18
                    panel.animator().alphaValue = 0
                } completionHandler: {
                    Task { @MainActor in self.dismiss(panel) }
                }
            }
        }
    }

    private func dismiss(_ panel: NSPanel) {
        guard self.panel === panel else { return }
        panel.parent?.removeChildWindow(panel)
        panel.close()
        self.panel = nil
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 88),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = true
        panel.becomesKeyOnlyIfNeeded = true
        panel.collectionBehavior = [.transient, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear

        let material = NSVisualEffectView()
        material.material = .hudWindow
        material.blendingMode = .behindWindow
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 10
        material.layer?.masksToBounds = true

        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: "checkmark.seal.fill", accessibilityDescription: nil)
        icon.contentTintColor = .systemGreen
        icon.setAccessibilityElement(false)
        let title = NSTextField(labelWithString: String(localized: "Update Installed"))
        title.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        let message = NSTextField(wrappingLabelWithString: String(localized: "Release notes are available in Feedback & Updates."))
        message.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        message.textColor = .secondaryLabelColor
        message.maximumNumberOfLines = 2
        let text = NSStackView(views: [title, message])
        text.orientation = .vertical
        text.alignment = .leading
        text.spacing = 3
        text.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let button = SettingsActionButton(title: String(localized: "View Updates")) { [weak self] in
            if let self, let panel = self.panel { self.dismiss(panel) }
            SettingsWindowController.shared.show(category: .updates)
        }
        let row = NSStackView(views: [icon, text, button])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 12
        row.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(row)
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 20),
            icon.heightAnchor.constraint(equalTo: icon.widthAnchor),
            row.leadingAnchor.constraint(equalTo: material.leadingAnchor, constant: 14),
            row.trailingAnchor.constraint(equalTo: material.trailingAnchor, constant: -14),
            row.centerYAnchor.constraint(equalTo: material.centerYAnchor),
        ])
        panel.contentView = material
        return panel
    }
}
