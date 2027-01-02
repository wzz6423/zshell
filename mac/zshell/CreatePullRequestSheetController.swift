//
//  CreatePullRequestSheetController.swift
//  zshell
//

import AppKit
import Combine

@MainActor
final class CreatePullRequestSheetController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate, NSTextViewDelegate {
    typealias PrepareHandler =
        @Sendable (String, String?) async -> Result<GitPullRequestDraft, GitPullRequestCreationError>
    typealias ExecuteHandler =
        @Sendable (
            GitPullRequestCreationRequest,
            @escaping @Sendable (GitPullRequestCreationStep) -> Void
        ) async -> Result<GitPullRequestCreationResult, GitPullRequestCreationError>

    let repositoryRoot: String
    var onCreated: ((GitPullRequestCreationResult) -> Void)?
    var onRepositoryDidChange: (() -> Void)?
    var onDismiss: (() -> Void)?

    private let prepareHandler: PrepareHandler
    private let executeHandler: ExecuteHandler
    private let openURL: (URL) -> Void
    private let commandEnabled: @MainActor () -> Bool

    private var draft: GitPullRequestDraft?
    private var isLoading = false
    private var isSubmitting = false
    private var isDismissed = false
    private var didPushDuringSubmit = false
    private var hasEditedTitle = false
    private var hasEditedBody = false
    private var activeStep: GitPullRequestCreationStep?
    private var errorMessage: String?
    private var prepareError: GitPullRequestCreationError?
    private var generation: UInt = 0
    private var activeTask: Task<Void, Never>?
    private var observations: [AnyCancellable] = []

    private let headingLabel = NSTextField(labelWithString: "")
    private let comparisonLabel = NSTextField(labelWithString: "")
    private let noticeBox = NSView()
    private let noticeIcon = NSImageView()
    private let noticeLabel = NSTextField(wrappingLabelWithString: "")
    private let noCommitsLabel = NSTextField(wrappingLabelWithString: "")
    private let baseLabel = NSTextField(labelWithString: "")
    private let basePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    private let titleLabel = NSTextField(labelWithString: "")
    private let titleField = NSTextField(string: "")
    private let bodyLabel = NSTextField(labelWithString: "")
    private let bodyScroll = NSScrollView()
    private let bodyView = NSTextView()
    private let draftCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let pushCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let pushHintLabel = NSTextField(wrappingLabelWithString: "")
    private let openCheckbox = NSButton(checkboxWithTitle: "", target: nil, action: nil)
    private let progressRow = NSStackView()
    private let spinner = NSProgressIndicator()
    private let statusLabel = NSTextField(labelWithString: "")
    private let errorBanner = NSView()
    private let errorIcon = NSImageView()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let dismissErrorButton = NSButton(title: "", target: nil, action: nil)
    private let commitCountLabel = NSTextField(labelWithString: "")
    private let cancelButton = NSButton(title: "", target: nil, action: nil)
    private let createButton = NSButton(title: "", target: nil, action: nil)

    init(
        repositoryRoot: String,
        prepareHandler: @escaping PrepareHandler = { root, base in
            await GitPullRequestCreation.prepareAsync(in: root, selectedBaseBranch: base)
        },
        executeHandler: @escaping ExecuteHandler = { request, onStep in
            await GitPullRequestCreation.executeAsync(request, onStep: onStep)
        },
        openURL: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
        commandEnabled: (@MainActor () -> Bool)? = nil
    ) {
        self.repositoryRoot = repositoryRoot
        self.prepareHandler = prepareHandler
        self.executeHandler = executeHandler
        self.openURL = openURL
        self.commandEnabled = commandEnabled ?? { AppSettings.shared.isCommandEnabled(.gitCreatePullRequest) }

        let sheet = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 500),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        sheet.minSize = NSSize(width: 420, height: 420)
        sheet.isReleasedWhenClosed = false
        super.init(window: sheet)
        sheet.delegate = self
        buildInterface()
        observations = [
            NotificationCenter.default.publisher(for: AppLocalization.didChange)
                .sink { [weak self] _ in self?.localize() }
        ]
        localize()
        refreshControls()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func present(on host: NSWindow) {
        guard let window, !isDismissed else { return }
        AppWindowPresentation.presentSheet(window, on: host)
        window.initialFirstResponder = titleField
        loadDraft(baseBranch: nil)
    }

    func loadDraft(baseBranch: String?) {
        guard !isDismissed, !isSubmitting else { return }
        activeTask?.cancel()
        generation &+= 1
        let currentGeneration = generation
        isLoading = true
        prepareError = nil
        errorMessage = nil
        refreshControls()

        let root = repositoryRoot
        let prepare = prepareHandler
        activeTask = Task { [weak self] in
            let result = await prepare(root, baseBranch)
            guard let self, !self.isDismissed, self.generation == currentGeneration else { return }
            self.activeTask = nil
            self.isLoading = false
            switch result {
            case .success(let loaded):
                self.applyDraft(loaded)
            case .failure(let error):
                self.prepareError = error
                self.errorMessage = error.errorDescription
            }
            self.refreshControls()
            if self.draft != nil, self.titleField.isEnabled, self.window?.firstResponder !== self.bodyView {
                self.window?.makeFirstResponder(self.titleField)
            }
        }
    }

    func cancelAndDismiss() {
        guard !isDismissed else { return }
        isDismissed = true
        generation &+= 1
        activeTask?.cancel()
        activeTask = nil
        let dismissedWindow = window
        dismissedWindow?.delegate = nil
        if let parent = dismissedWindow?.sheetParent {
            parent.endSheet(dismissedWindow!, returnCode: .cancel)
        } else {
            dismissedWindow?.close()
        }
        onDismiss?()
    }

    // MARK: - Interface

    private func buildInterface() {
        guard let window else { return }
        let content = NSView()
        window.contentView = content

        headingLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        headingLabel.lineBreakMode = .byTruncatingTail

        comparisonLabel.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        comparisonLabel.textColor = .secondaryLabelColor
        comparisonLabel.lineBreakMode = .byTruncatingMiddle
        comparisonLabel.isSelectable = true

        noticeBox.wantsLayer = true
        noticeBox.layer?.cornerRadius = 6
        noticeBox.layer?.backgroundColor = NSColor.systemOrange.withAlphaComponent(0.12).cgColor
        noticeBox.layer?.borderColor = NSColor.systemOrange.withAlphaComponent(0.3).cgColor
        noticeBox.layer?.borderWidth = 1
        noticeIcon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        noticeIcon.contentTintColor = .systemOrange
        noticeLabel.font = .systemFont(ofSize: 11)
        noticeLabel.textColor = .labelColor
        noticeLabel.maximumNumberOfLines = 0
        let noticeStack = NSStackView(views: [noticeIcon, noticeLabel])
        noticeStack.orientation = .horizontal
        noticeStack.alignment = .top
        noticeStack.spacing = 6
        noticeStack.translatesAutoresizingMaskIntoConstraints = false
        noticeIcon.translatesAutoresizingMaskIntoConstraints = false
        noticeBox.addSubview(noticeStack)
        NSLayoutConstraint.activate([
            noticeIcon.widthAnchor.constraint(equalToConstant: 14),
            noticeIcon.heightAnchor.constraint(equalToConstant: 14),
            noticeStack.topAnchor.constraint(equalTo: noticeBox.topAnchor, constant: 8),
            noticeStack.bottomAnchor.constraint(equalTo: noticeBox.bottomAnchor, constant: -8),
            noticeStack.leadingAnchor.constraint(equalTo: noticeBox.leadingAnchor, constant: 10),
            noticeStack.trailingAnchor.constraint(equalTo: noticeBox.trailingAnchor, constant: -10),
        ])

        noCommitsLabel.font = .systemFont(ofSize: 11)
        noCommitsLabel.textColor = .secondaryLabelColor
        noCommitsLabel.maximumNumberOfLines = 0

        baseLabel.font = .systemFont(ofSize: 12, weight: .medium)
        basePopup.target = self
        basePopup.action = #selector(baseBranchChanged)
        basePopup.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let baseRow = NSStackView(views: [baseLabel, basePopup, NSView()])
        baseRow.orientation = .horizontal
        baseRow.alignment = .centerY
        baseRow.spacing = 8

        titleLabel.font = .systemFont(ofSize: 12, weight: .medium)
        titleField.font = .systemFont(ofSize: 12)
        titleField.delegate = self
        titleField.usesSingleLineMode = true
        titleField.lineBreakMode = .byTruncatingTail

        bodyLabel.font = .systemFont(ofSize: 12, weight: .medium)
        bodyView.isRichText = false
        bodyView.isAutomaticQuoteSubstitutionEnabled = false
        bodyView.isAutomaticDashSubstitutionEnabled = false
        bodyView.isAutomaticTextReplacementEnabled = false
        bodyView.font = .systemFont(ofSize: 12)
        bodyView.delegate = self
        bodyView.isHorizontallyResizable = false
        bodyView.isVerticallyResizable = true
        bodyView.autoresizingMask = [.width]
        bodyView.textContainer?.widthTracksTextView = true
        bodyView.textContainerInset = NSSize(width: 8, height: 8)
        bodyView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        bodyScroll.useThinScrollers()
        bodyScroll.borderType = .bezelBorder
        bodyScroll.documentView = bodyView

        draftCheckbox.target = self
        draftCheckbox.action = #selector(optionChanged)
        // Explicit opt-in: never push a branch unless the user checks this box.
        pushCheckbox.state = .off
        pushCheckbox.target = self
        pushCheckbox.action = #selector(optionChanged)
        pushHintLabel.font = .systemFont(ofSize: 11)
        pushHintLabel.textColor = .secondaryLabelColor
        pushHintLabel.maximumNumberOfLines = 0
        openCheckbox.state = .on
        openCheckbox.target = self
        openCheckbox.action = #selector(optionChanged)

        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        progressRow.orientation = .horizontal
        progressRow.alignment = .centerY
        progressRow.spacing = 6
        progressRow.addArrangedSubview(spinner)
        progressRow.addArrangedSubview(statusLabel)

        errorBanner.wantsLayer = true
        errorBanner.layer?.cornerRadius = 6
        errorBanner.layer?.backgroundColor = NSColor.systemRed.withAlphaComponent(0.1).cgColor
        errorBanner.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.3).cgColor
        errorBanner.layer?.borderWidth = 1
        errorIcon.image = NSImage(systemSymbolName: "exclamationmark.circle", accessibilityDescription: nil)
        errorIcon.contentTintColor = .systemRed
        errorLabel.font = .systemFont(ofSize: 11)
        errorLabel.textColor = .labelColor
        errorLabel.maximumNumberOfLines = 0
        errorLabel.isSelectable = true
        dismissErrorButton.bezelStyle = .rounded
        dismissErrorButton.controlSize = .small
        dismissErrorButton.target = self
        dismissErrorButton.action = #selector(dismissError)
        dismissErrorButton.setContentHuggingPriority(.required, for: .horizontal)
        let errorStack = NSStackView(views: [errorIcon, errorLabel, dismissErrorButton])
        errorStack.orientation = .horizontal
        errorStack.alignment = .centerY
        errorStack.spacing = 6
        errorStack.translatesAutoresizingMaskIntoConstraints = false
        errorIcon.translatesAutoresizingMaskIntoConstraints = false
        errorBanner.addSubview(errorStack)
        NSLayoutConstraint.activate([
            errorIcon.widthAnchor.constraint(equalToConstant: 14),
            errorIcon.heightAnchor.constraint(equalToConstant: 14),
            errorStack.topAnchor.constraint(equalTo: errorBanner.topAnchor, constant: 8),
            errorStack.bottomAnchor.constraint(equalTo: errorBanner.bottomAnchor, constant: -8),
            errorStack.leadingAnchor.constraint(equalTo: errorBanner.leadingAnchor, constant: 10),
            errorStack.trailingAnchor.constraint(equalTo: errorBanner.trailingAnchor, constant: -10),
        ])

        commitCountLabel.font = .systemFont(ofSize: 11)
        commitCountLabel.textColor = .secondaryLabelColor
        cancelButton.bezelStyle = .rounded
        cancelButton.keyEquivalent = "\u{1b}"
        cancelButton.target = self
        cancelButton.action = #selector(cancelClicked)
        createButton.bezelStyle = .rounded
        createButton.keyEquivalent = ""
        createButton.target = self
        createButton.action = #selector(createClicked)
        let footer = NSStackView(views: [commitCountLabel, NSView(), cancelButton, createButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 8

        let stack = NSStackView(views: [
            headingLabel,
            comparisonLabel,
            noticeBox,
            noCommitsLabel,
            baseRow,
            titleLabel,
            titleField,
            bodyLabel,
            bodyScroll,
            draftCheckbox,
            pushCheckbox,
            pushHintLabel,
            openCheckbox,
            progressRow,
            errorBanner,
            footer,
        ])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)

        stack.setCustomSpacing(2, after: headingLabel)
        stack.setCustomSpacing(4, after: titleLabel)
        stack.setCustomSpacing(4, after: bodyLabel)
        stack.setCustomSpacing(4, after: pushCheckbox)
        stack.setCustomSpacing(12, after: bodyScroll)
        stack.setCustomSpacing(12, after: errorBanner)

        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            bodyScroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 120),
        ])
        for fullWidth in [
            headingLabel, comparisonLabel, noticeBox, noCommitsLabel, baseRow,
            titleField, bodyScroll, pushHintLabel, errorBanner, footer,
        ] {
            fullWidth.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        bodyScroll.setContentHuggingPriority(.defaultLow, for: .vertical)
        bodyScroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    private func applyDraft(_ loaded: GitPullRequestDraft) {
        draft = loaded
        basePopup.removeAllItems()
        basePopup.addItems(withTitles: loaded.availableBaseBranches)
        if let index = loaded.availableBaseBranches.firstIndex(of: loaded.baseBranch) {
            basePopup.selectItem(at: index)
        }
        if !hasEditedTitle {
            titleField.stringValue = loaded.title
        }
        if !hasEditedBody {
            bodyView.string = loaded.body
        }
        switch loaded.cliStatus {
        case .ready:
            prepareError = nil
            errorMessage = nil
        case .missingCLI:
            prepareError = .missingCLI
            errorMessage = GitPullRequestCreationError.missingCLI.errorDescription
        case .notSignedIn:
            prepareError = .notSignedIn
            errorMessage = GitPullRequestCreationError.notSignedIn.errorDescription
        }
        localize()
    }

    private func localize() {
        window?.title = String(localized: "Create Pull Request")
        headingLabel.stringValue = String(localized: "Create Pull Request")
        baseLabel.stringValue = String(localized: "Base branch")
        basePopup.setAccessibilityLabel(String(localized: "Base branch"))
        titleLabel.stringValue = String(localized: "Title")
        titleField.placeholderString = String(localized: "Pull request title")
        titleField.setAccessibilityLabel(String(localized: "Title"))
        bodyLabel.stringValue = String(localized: "Pull request description")
        bodyView.setAccessibilityLabel(String(localized: "Pull request description"))
        draftCheckbox.title = String(localized: "Create as draft")
        openCheckbox.title = String(localized: "Open in browser after creating")
        dismissErrorButton.title = String(localized: "Dismiss")
        cancelButton.title = String(localized: "Cancel")

        if let draft {
            let selectedBase = basePopup.titleOfSelectedItem ?? draft.baseBranch
            let comparison =
                draft.isCrossRepository
                ? "\(draft.headArgument) → \(draft.targetRepository.nameWithOwner):\(selectedBase)"
                : "\(draft.context.headBranch) → \(selectedBase)"
            comparisonLabel.stringValue = "\(draft.targetRepository.nameWithOwner) · \(comparison)"
            noticeLabel.stringValue = String(
                localized: "\(draft.uncommittedChangeCount) uncommitted changes will not be included in this pull request.",
                comment: "Shown in Create Pull Request when the working tree has uncommitted changes."
            )
            noCommitsLabel.stringValue = String(localized: "No commits are ahead of the selected base branch.")
            pushCheckbox.title = String(
                localized: "Push branch to \(draft.headRemote)",
                comment: "Checkbox opting in to git push -u before creating a pull request. The placeholder is the remote name."
            )
            if !draft.hasUpstream {
                pushHintLabel.stringValue = String(
                    localized: "This branch has no upstream yet. Check the box above to push it before creating the pull request.")
            } else if draft.unpushedCommitCount > 0 {
                pushHintLabel.stringValue = String(
                    localized: "This branch has \(draft.unpushedCommitCount) unpushed commits.",
                    comment: "Hint beneath the Push branch checkbox. The placeholder is the unpushed commit count."
                )
            } else {
                pushHintLabel.stringValue = ""
            }
            commitCountLabel.stringValue = String(
                localized: "\(draft.commits.count) commits ahead",
                comment: "Commit count summary in Create Pull Request footer."
            )
        } else {
            comparisonLabel.stringValue = repositoryRoot
            noticeLabel.stringValue = ""
            noCommitsLabel.stringValue = ""
            pushCheckbox.title = String(localized: "Push branch")
            pushHintLabel.stringValue = ""
            commitCountLabel.stringValue = ""
        }

        if let prepareError {
            errorMessage = prepareError.errorDescription
        }
        createButton.title =
            draftCheckbox.state == .on
            ? String(localized: "Create Draft Pull Request")
            : String(localized: "Create Pull Request")
        updateProgressLabel()
        refreshControls()
    }

    private func updateProgressLabel() {
        if isLoading {
            statusLabel.stringValue = String(localized: "Loading branch details")
        } else if let activeStep {
            switch activeStep {
            case .checkingCLI:
                statusLabel.stringValue = String(localized: "Checking GitHub CLI")
            case .pushingBranch:
                statusLabel.stringValue = String(localized: "Pushing branch")
            case .creatingPullRequest:
                statusLabel.stringValue = String(localized: "Creating pull request")
            }
        } else {
            statusLabel.stringValue = ""
        }
    }

    private func refreshControls() {
        let hasDraft = draft != nil
        let showBusy = isLoading || isSubmitting
        let cliReady = draft?.cliStatus == .ready
        let needsPush = draft?.needsPush == true

        noticeBox.isHidden = draft?.hasUncommittedChanges != true
        noCommitsLabel.isHidden = isLoading || draft == nil || (draft?.commits.isEmpty == false)
        pushCheckbox.isHidden = !needsPush
        pushHintLabel.isHidden = !needsPush || pushHintLabel.stringValue.isEmpty

        progressRow.isHidden = !showBusy
        if showBusy {
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
        }
        updateProgressLabel()

        let hasError = errorMessage != nil && !errorMessage!.isEmpty
        errorBanner.isHidden = !hasError
        errorLabel.stringValue = errorMessage ?? ""
        dismissErrorButton.isEnabled = !isSubmitting

        let editable = hasDraft && !isSubmitting
        basePopup.isEnabled = editable && !isLoading && (draft?.availableBaseBranches.count ?? 0) > 0
        titleField.isEnabled = editable
        bodyView.isEditable = editable
        draftCheckbox.isEnabled = editable
        pushCheckbox.isEnabled = editable && needsPush
        openCheckbox.isEnabled = editable
        cancelButton.isEnabled = true

        createButton.isEnabled = canSubmit && cliReady
    }

    private var canSubmit: Bool {
        guard let draft, !isLoading, !isSubmitting, commandEnabled() else { return false }
        let selectedBase = basePopup.titleOfSelectedItem ?? draft.baseBranch
        let request = GitPullRequestCreationRequest(
            context: draft.context,
            targetRepository: draft.targetRepository,
            headRemote: draft.headRemote,
            baseBranch: selectedBase,
            title: titleField.stringValue,
            body: bodyView.string,
            isDraft: draftCheckbox.state == .on,
            pushBranch: pushCheckbox.state == .on,
            needsPush: draft.needsPush,
            isRemote: false,
            commandEnabled: true
        )
        return GitPullRequestCreation.validate(request) == nil
    }

    // MARK: - Actions

    @objc private func baseBranchChanged() {
        guard let selected = basePopup.titleOfSelectedItem, !isSubmitting else { return }
        localize()
        loadDraft(baseBranch: selected)
    }

    @objc private func optionChanged() {
        localize()
    }

    @objc private func dismissError() {
        errorMessage = nil
        prepareError = nil
        refreshControls()
    }

    @objc private func cancelClicked() {
        cancelAndDismiss()
    }

    @objc private func createClicked() {
        guard let draft, !isLoading, !isSubmitting, !isDismissed else { return }
        let selectedBase = basePopup.titleOfSelectedItem ?? draft.baseBranch
        let request = GitPullRequestCreationRequest(
            context: draft.context,
            targetRepository: draft.targetRepository,
            headRemote: draft.headRemote,
            baseBranch: selectedBase,
            title: titleField.stringValue,
            body: bodyView.string,
            isDraft: draftCheckbox.state == .on,
            pushBranch: pushCheckbox.state == .on && draft.needsPush,
            needsPush: draft.needsPush,
            isRemote: false,
            commandEnabled: commandEnabled()
        )
        if let validationError = GitPullRequestCreation.validate(request) {
            errorMessage = validationError.errorDescription
            refreshControls()
            return
        }
        guard draft.cliStatus == .ready else {
            errorMessage =
                draft.cliStatus == .missingCLI
                ? GitPullRequestCreationError.missingCLI.errorDescription
                : GitPullRequestCreationError.notSignedIn.errorDescription
            refreshControls()
            return
        }

        generation &+= 1
        let currentGeneration = generation
        isSubmitting = true
        didPushDuringSubmit = false
        activeStep = .checkingCLI
        errorMessage = nil
        prepareError = nil
        refreshControls()

        let shouldOpenInBrowser = openCheckbox.state == .on
        let execute = executeHandler
        let onStep: @Sendable (GitPullRequestCreationStep) -> Void = { [weak self] step in
            guard let self else { return }
            Task { @MainActor in
                guard !self.isDismissed, self.generation == currentGeneration else { return }
                self.activeStep = step
                if step == .creatingPullRequest && request.pushBranch {
                    self.didPushDuringSubmit = true
                }
                self.updateProgressLabel()
            }
        }
        activeTask = Task { [weak self] in
            let result = await execute(request, onStep)
            guard let self, !self.isDismissed, self.generation == currentGeneration else { return }
            self.activeTask = nil
            self.isSubmitting = false
            self.activeStep = nil
            switch result {
            case .success(let created):
                self.isDismissed = true
                let dismissedWindow = self.window
                dismissedWindow?.delegate = nil
                if let parent = dismissedWindow?.sheetParent {
                    parent.endSheet(dismissedWindow!, returnCode: .OK)
                } else {
                    dismissedWindow?.close()
                }
                self.onCreated?(created)
                if shouldOpenInBrowser && self.commandEnabled() {
                    self.openURL(created.url)
                }
                self.onDismiss?()
            case .failure(let error):
                if error == .cancelled {
                    self.cancelAndDismiss()
                    return
                }
                // Preserve the user's draft on failure so they can retry without retyping.
                if self.didPushDuringSubmit {
                    self.onRepositoryDidChange?()
                }
                self.errorMessage = error.errorDescription
                self.refreshControls()
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSTextField === titleField {
            hasEditedTitle = true
            refreshControls()
        }
    }

    func textDidChange(_ notification: Notification) {
        if notification.object as? NSTextView === bodyView {
            hasEditedBody = true
            refreshControls()
        }
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        cancelAndDismiss()
        return false
    }
}
