//
//  AppKitGitPullRequestView.swift
//  zshell
//

import AppKit
import Combine
import SwiftUI

/// The current branch's pull request in the local Git panel. Clicking opens
/// it; a failed or empty lookup retries instead.
final class GitPullRequestBarView: NSView, NSMenuItemValidation {
    var onHeightChanged: (() -> Void)?
    var onCreatePullRequest: (() -> Void)?
    let button = WorkspaceChromeButton(symbol: "arrow.triangle.pull", label: "")
    let checksButton: WorkspaceChromeButton = GitPullRequestChecksButton(symbol: "checkmark.circle", label: "")
    let createButton = WorkspaceChromeButton(symbol: "plus", label: "")
    private struct CheckDestination {
        let pr: ProjectPullRequest
        let url: URL
    }
    private let model = ProjectPullRequestModel()
    private var observations: [AnyCancellable] = []
    private var fontScale: CGFloat = 1
    private var directory: String?
    private var checksFullWidth: CGFloat = 0
    private var createFullWidth: CGFloat = 0

    var hasExistingPullRequest: Bool {
        if case .pullRequest = model.state { return true }
        return false
    }

    var canCreatePullRequest: Bool {
        canPerformCommand(.gitCreatePullRequest)
    }

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        button.imagePosition = .imageLeading
        button.alignment = .left
        button.lineBreakMode = .byTruncatingTail
        addSubview(button)
        checksButton.alignment = .left
        checksButton.setAccessibilityElement(true)
        checksButton.setAccessibilityRole(.button)
        checksButton.onAction = { [weak self] in self?.showChecks() }
        addSubview(checksButton)
        createButton.alignment = .left
        createButton.setAccessibilityElement(true)
        createButton.setAccessibilityRole(.button)
        createButton.onAction = { [weak self] in self?.createPullRequest() }
        addSubview(createButton)
        let refresh = NSMenuItem(
            title: String(localized: "Refresh Pull Request Status"),
            action: #selector(refreshStatus), keyEquivalent: "")
        refresh.target = self
        AppSettings.shared.configureCommandMenuItem(refresh, for: .gitRefresh)
        menu = NSMenu()
        for (command, action) in [
            (AppCommand.gitOpenPullRequest, #selector(openPullRequest)),
            (.gitOpenPullRequestChecks, #selector(openChecks)),
            (.gitCreatePullRequest, #selector(createPullRequest)),
        ] {
            let item = NSMenuItem(title: command.title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = command
            menu?.addItem(item)
        }
        menu?.addItem(.separator())
        menu?.addItem(refresh)
        button.menu = menu
        checksButton.menu = menu
        createButton.menu = menu
        observations = [
            model.$state.removeDuplicates().sink { [weak self] _ in
                // `@Published` fires before the stored value changes.
                DispatchQueue.main.async { self?.apply() }
            },
            AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.apply() },
            NotificationCenter.default.publisher(for: AppLocalization.didChange)
                .sink { [weak self] _ in self?.apply() },
            // An idle Git panel does not poll, so a PR merged or closed
            // remotely would otherwise keep its old status; the model only
            // queries GitHub again once its last lookup is a minute old.
            Timer.publish(every: 60, on: .main, in: .common).autoconnect()
                .sink { [weak self] _ in
                    guard let self, self.window != nil, self.directory != nil else { return }
                    self.model.sync(directory: self.directory)
                },
        ]
        apply()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(directory: String?, fontScale: CGFloat) {
        if self.fontScale != fontScale {
            self.fontScale = fontScale
            apply()
        }
        self.directory = directory
        model.sync(directory: directory)
    }

    func detach() {
        directory = nil
        model.detach()
    }

    @objc func refreshStatus() {
        guard AppSettings.shared.isCommandEnabled(.gitRefresh) else { return }
        model.refresh()
    }

    func didCreatePullRequest() {
        guard directory != nil else { return }
        model.refresh()
    }

    func canPerformCommand(_ command: AppCommand) -> Bool {
        guard AppSettings.shared.isCommandEnabled(command), directory != nil else { return false }
        switch command {
        case .gitOpenPullRequest, .gitOpenPullRequestChecks:
            guard case .pullRequest = model.state else { return false }
            return true
        case .gitCreatePullRequest:
            guard case .none = model.state else { return false }
            return true
        default:
            return false
        }
    }

    @discardableResult
    func performCommand(_ command: AppCommand) -> Bool {
        guard canPerformCommand(command) else { return false }
        switch command {
        case .gitOpenPullRequest: openPullRequest()
        case .gitOpenPullRequestChecks: openChecks()
        case .gitCreatePullRequest: createPullRequest()
        default: return false
        }
        return true
    }

    @objc private func createPullRequest() {
        guard canPerformCommand(.gitCreatePullRequest) else { return }
        onCreatePullRequest?()
    }

    @objc private func openPullRequest() {
        guard canPerformCommand(.gitOpenPullRequest) else { return }
        model.open { url in
            guard AppSettings.shared.isCommandEnabled(.gitOpenPullRequest) else { return }
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openChecks() {
        guard canPerformCommand(.gitOpenPullRequestChecks), case .pullRequest(let pr) = model.state else { return }
        openCheckDestination(CheckDestination(pr: pr, url: pr.checksURL))
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(refreshStatus) { return AppSettings.shared.isCommandEnabled(.gitRefresh) }
        if let command = item.representedObject as? AppCommand { return canPerformCommand(command) }
        if let destination = item.representedObject as? CheckDestination {
            return canPerformCommand(.gitOpenPullRequestChecks) && model.state == .pullRequest(destination.pr)
        }
        return false
    }

    private func checksMenu() -> NSMenu? {
        guard canPerformCommand(.gitOpenPullRequestChecks), case .pullRequest(let pr) = model.state else { return nil }
        let menu = NSMenu()
        func addItem(_ title: String, url: URL, status: ProjectPullRequestCheck.Status? = nil) {
            let item = NSMenuItem(title: title, action: #selector(openCheck(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = CheckDestination(pr: pr, url: url)
            if let status { item.image = NSImage(systemSymbolName: checkSymbol(status), accessibilityDescription: nil) }
            menu.addItem(item)
        }
        if case .loaded(let checks) = pr.checks, !checks.isEmpty {
            for check in checks {
                let name = check.name.isEmpty ? String(localized: "Unknown check") : String(check.name.prefix(120))
                addItem(String(localized: "\(name) — \(check.status.label)"), url: check.url ?? pr.checksURL, status: check.status)
            }
            menu.addItem(.separator())
        }
        addItem(String(localized: "Open Checks on GitHub"), url: pr.checksURL)
        return menu
    }

    private func showChecks() {
        guard let menu = checksMenu() else { return }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: checksButton.bounds.minY), in: checksButton)
    }

    @objc private func openCheck(_ item: NSMenuItem) {
        guard let destination = item.representedObject as? CheckDestination else { return }
        openCheckDestination(destination)
    }

    private func openCheckDestination(_ destination: CheckDestination) {
        guard canPerformCommand(.gitOpenPullRequestChecks), model.state == .pullRequest(destination.pr) else { return }
        model.openCheck(destination.url, for: destination.pr) { url in
            guard AppSettings.shared.isCommandEnabled(.gitOpenPullRequestChecks) else { return }
            NSWorkspace.shared.open(url)
        }
    }

    private func checkSymbol(_ status: ProjectPullRequestCheck.Status) -> String {
        switch status {
        case .failed: "xmark.circle"
        case .pending: "clock"
        case .cancelled: "stop.circle"
        case .unknown: "questionmark.circle"
        case .passed: "checkmark.circle"
        case .neutral: "minus.circle"
        case .skipped: "forward.end"
        }
    }

    private func configureChecks(_ checks: ProjectPullRequestChecks) {
        let symbol: String
        let title: String
        if let status = checks.status {
            symbol = checkSymbol(status)
            title = String(
                localized: "Checks: \(status.label)", comment: "Pull request check summary. The placeholder is the overall status.")
        } else if checks == .unavailable {
            symbol = "exclamationmark.circle"
            title = String(localized: "Checks unavailable")
        } else {
            symbol = "list.bullet"
            title = String(localized: "No checks")
        }
        checksButton.configure(symbol: symbol, label: title, pointSize: 9.5 * fontScale)
        checksButton.font = button.font
        checksButton.imagePosition = .imageLeading
        checksButton.title = title
        checksFullWidth = ceil(checksButton.intrinsicContentSize.width)
    }

    private func apply() {
        let state = model.state
        button.configure(symbol: "arrow.triangle.pull", label: state.help, pointSize: 9.5 * fontScale)
        button.font = .systemFont(ofSize: 9.5 * fontScale)
        button.title = state.label
        for item in menu?.items ?? [] where !item.isSeparatorItem {
            if let command = item.representedObject as? AppCommand {
                AppSettings.shared.configureCommandMenuItem(item, for: command, available: canPerformCommand(command))
            } else {
                AppSettings.shared.applyCommandShortcut(to: item, for: .gitRefresh)
                item.title = String(localized: "Refresh Pull Request Status")
                item.isEnabled = AppSettings.shared.isCommandEnabled(.gitRefresh)
            }
        }
        checksButton.isHidden = true
        createButton.isHidden = true
        switch state {
        case .pullRequest(let pr):
            button.onAction = { [weak self] in self?.openPullRequest() }
            configureChecks(pr.checks)
            checksButton.isEnabled = canPerformCommand(.gitOpenPullRequestChecks)
            checksButton.isHidden = false
        case .none:
            if AppSettings.shared.isCommandEnabled(.gitRefresh) {
                button.onAction = { [weak self] in self?.refreshStatus() }
            } else {
                button.onAction = nil
            }
            if onCreatePullRequest != nil {
                let createTitle = String(localized: "Create Pull Request")
                createButton.configure(symbol: "plus", label: createTitle, pointSize: 9.5 * fontScale)
                createButton.font = button.font
                createButton.imagePosition = .imageLeading
                createButton.title = createTitle
                createFullWidth = ceil(createButton.intrinsicContentSize.width)
                createButton.isEnabled = canPerformCommand(.gitCreatePullRequest)
                createButton.isHidden = false
            }
        case .failed:
            if AppSettings.shared.isCommandEnabled(.gitRefresh) {
                button.onAction = { [weak self] in self?.refreshStatus() }
            } else {
                button.onAction = nil
            }
        case .hidden, .loading:
            button.onAction = nil
        }
        button.isEnabled = button.onAction != nil
        if case .pullRequest = state { button.isEnabled = canPerformCommand(.gitOpenPullRequest) }
        isHidden = state == .hidden
        invalidateIntrinsicContentSize()
        needsLayout = true
        onHeightChanged?()
    }

    override var intrinsicContentSize: NSSize {
        // Includes the gap the tracking strip above leaves before the next section.
        NSSize(width: NSView.noIntrinsicMetric, height: model.state == .hidden ? 0 : ceil(17 * max(1, fontScale)) + 6)
    }

    override func layout() {
        super.layout()
        let available = max(0, bounds.width - 24), height = max(0, bounds.height - 6)
        let preferred = ceil(button.intrinsicContentSize.width)
        let gap: CGFloat = 5
        let trailingButton: WorkspaceChromeButton? =
            !checksButton.isHidden ? checksButton : (!createButton.isHidden ? createButton : nil)
        let trailingFullWidth = !checksButton.isHidden ? checksFullWidth : createFullWidth
        var trailingWidth: CGFloat = 0
        if let trailingButton {
            let showTitle = preferred + gap + trailingFullWidth <= available
            if showTitle && trailingButton.imagePosition != .imageLeading {
                trailingButton.imagePosition = .imageLeading
            } else if !showTitle && trailingButton.imagePosition != .imageOnly {
                trailingButton.imagePosition = .imageOnly
            }
            trailingWidth = min(showTitle ? trailingFullWidth : height + 4, max(0, available - gap))
        }
        let width = min(preferred, max(0, available - (trailingWidth > 0 ? trailingWidth + gap : 0)))
        button.frame = NSRect(x: 12, y: 0, width: width, height: height)
        trailingButton?.frame = NSRect(x: button.frame.maxX + gap, y: 0, width: trailingWidth, height: height)
    }
}

private final class GitPullRequestChecksButton: WorkspaceChromeButton {
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36 || event.keyCode == 49 {
            _ = accessibilityPerformPress()
        } else {
            super.keyDown(with: event)
        }
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled, !isHiddenOrHasHiddenAncestor, let onAction else { return false }
        onAction()
        return true
    }
}

struct GitPullRequestBar: NSViewRepresentable {
    let directory: String
    let fontScale: CGFloat

    func makeNSView(context: Context) -> GitPullRequestBarView { GitPullRequestBarView() }

    func updateNSView(_ view: GitPullRequestBarView, context: Context) {
        view.update(directory: directory.isEmpty ? nil : directory, fontScale: fontScale)
    }

    static func dismantleNSView(_ view: GitPullRequestBarView, coordinator: ()) { view.detach() }
}
