import AppKit
import Combine

@MainActor
final class NewWorktreeSessionController: NSObject, NSComboBoxDelegate {
    private static let contentWidth: CGFloat = 510
    private static let detectedListMaxHeight: CGFloat = 132

    let alert = NSAlert()
    let branchField = NSComboBox()
    let basePicker = NSPopUpButton()
    let directoryField = NSTextField()
    private let chooseButton = NSButton()
    private let branchLabel = NSTextField(labelWithString: "")
    private let baseLabel = NSTextField(labelWithString: "")
    private let directoryLabel = NSTextField(labelWithString: "")
    private let helpLabel = NSTextField(wrappingLabelWithString: "")
    private let detectedSection = NSStackView()
    let detectedToggle = NSButton()
    private let detectedTitleButton = NSButton()
    private let detectedCaptionLabel = NSTextField(wrappingLabelWithString: "")
    private let detectedScroll = NSScrollView()
    private let detectedListStack = NSStackView()
    private var detectedCheckboxes: [(path: String, button: NSButton)] = []
    private let contentStack = NSStackView()
    private var contentHeightConstraint: NSLayoutConstraint?
    private let repository: SessionWorktreeService.Repository
    private let detectedFiles: [SessionWorktreeFileCopy.PlannedFile]
    private var usesSuggestedDirectory = true
    private var languageObservation: AnyCancellable?

    init(repository: SessionWorktreeService.Repository, detectedFiles: [SessionWorktreeFileCopy.PlannedFile] = []) {
        self.repository = repository
        self.detectedFiles = detectedFiles
        super.init()
        branchField.addItems(
            withObjectValues: repository.branches.filter { branch in
                !repository.worktrees.contains(where: { $0.branch == branch })
            })
        branchField.completes = true
        branchField.delegate = self
        branchField.setAccessibilityIdentifier("worktreeSessionBranch")
        basePicker.setAccessibilityIdentifier("worktreeSessionBase")
        directoryField.setAccessibilityIdentifier("worktreeSessionDirectory")
        directoryField.delegate = self
        directoryField.stringValue = SessionWorktreeService.defaultPath(repositoryRoot: repository.root, branch: "")
        chooseButton.bezelStyle = .rounded
        chooseButton.target = self
        chooseButton.action = #selector(chooseDirectory)
        let pathRow = NSStackView(views: [directoryField, chooseButton])
        pathRow.orientation = .horizontal
        pathRow.spacing = 8
        directoryField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let grid = NSGridView(views: [[branchLabel, branchField], [baseLabel, basePicker], [directoryLabel, pathRow]])
        grid.rowSpacing = 12
        grid.columnSpacing = 12
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).xPlacement = .fill
        grid.rowAlignment = .firstBaseline

        var rootViews: [NSView] = [grid, helpLabel]
        if !detectedFiles.isEmpty {
            configureDetectedSection()
            rootViews.append(detectedSection)
        }
        contentStack.setViews(rootViews, in: .top)
        contentStack.orientation = .vertical
        contentStack.alignment = .leading
        contentStack.spacing = 12
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        grid.translatesAutoresizingMaskIntoConstraints = false
        helpLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            contentStack.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            grid.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            helpLabel.widthAnchor.constraint(equalTo: contentStack.widthAnchor),
            branchField.widthAnchor.constraint(greaterThanOrEqualToConstant: 280),
        ])
        let heightConstraint = contentStack.heightAnchor.constraint(equalToConstant: 152)
        heightConstraint.priority = .defaultHigh
        heightConstraint.isActive = true
        contentHeightConstraint = heightConstraint
        alert.accessoryView = contentStack
        alert.addButton(withTitle: "")
        alert.addButton(withTitle: "")
        refreshLanguage()
        updateContentSize()
        languageObservation = NotificationCenter.default.publisher(for: AppLocalization.didChange)
            .sink { [weak self] _ in self?.refreshLanguage() }
    }

    private func configureDetectedSection() {
        detectedToggle.bezelStyle = .disclosure
        detectedToggle.setButtonType(.pushOnPushOff)
        detectedToggle.title = ""
        detectedToggle.state = .off
        detectedToggle.target = self
        detectedToggle.action = #selector(toggleDetectedFiles)
        detectedToggle.setAccessibilityIdentifier("worktreeDetectedFilesToggle")

        detectedTitleButton.isBordered = false
        detectedTitleButton.alignment = .left
        detectedTitleButton.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        detectedTitleButton.target = self
        detectedTitleButton.action = #selector(toggleDetectedFilesFromLabel)

        let header = NSStackView(views: [detectedToggle, detectedTitleButton])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 6

        detectedListStack.orientation = .vertical
        detectedListStack.alignment = .leading
        detectedListStack.spacing = 4
        detectedListStack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
        for file in detectedFiles {
            let formattedSize: String
            if case .ready(let byteCount) = file.status {
                formattedSize = ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
            } else {
                formattedSize = ""
            }
            let title = formattedSize.isEmpty ? file.relativePath : "\(file.relativePath) (\(formattedSize))"
            let checkbox = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            checkbox.state = .off
            checkbox.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            checkbox.lineBreakMode = .byTruncatingMiddle
            checkbox.setAccessibilityIdentifier("worktreeDetectedFile:\(file.relativePath)")
            detectedListStack.addArrangedSubview(checkbox)
            detectedCheckboxes.append((file.relativePath, checkbox))
        }

        let flipped = WorktreeFlippedClipView()
        flipped.documentView = detectedListStack
        detectedScroll.contentView = flipped
        detectedScroll.hasVerticalScroller = true
        detectedScroll.autohidesScrollers = true
        detectedScroll.borderType = .bezelBorder
        detectedScroll.useThinScrollers()
        detectedScroll.setAccessibilityIdentifier("worktreeDetectedFilesList")
        detectedListStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            detectedScroll.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            detectedListStack.widthAnchor.constraint(equalTo: flipped.widthAnchor),
        ])
        detectedScroll.heightAnchor.constraint(equalToConstant: detectedListHeight()).isActive = true

        detectedCaptionLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detectedCaptionLabel.textColor = .secondaryLabelColor

        detectedSection.setViews([header, detectedCaptionLabel, detectedScroll], in: .top)
        detectedSection.orientation = .vertical
        detectedSection.alignment = .leading
        detectedSection.spacing = 6
        detectedSection.translatesAutoresizingMaskIntoConstraints = false
        detectedCaptionLabel.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            detectedSection.widthAnchor.constraint(equalToConstant: Self.contentWidth),
            detectedCaptionLabel.widthAnchor.constraint(equalTo: detectedSection.widthAnchor),
        ])
        detectedCaptionLabel.isHidden = true
        detectedScroll.isHidden = true
    }

    private func detectedListHeight() -> CGFloat {
        min(Self.detectedListMaxHeight, max(36, CGFloat(detectedFiles.count) * 22 + 12))
    }

    func selectedDetectedPaths() -> [String] {
        detectedCheckboxes.compactMap { $0.button.state == .on ? $0.path : nil }
    }

    var isDetectedSectionExpanded: Bool {
        detectedToggle.state == .on
    }

    @objc private func toggleDetectedFilesFromLabel() {
        detectedToggle.state = detectedToggle.state == .on ? .off : .on
        toggleDetectedFiles()
    }

    @objc private func toggleDetectedFiles() {
        let expanded = detectedToggle.state == .on
        detectedCaptionLabel.isHidden = !expanded
        detectedScroll.isHidden = !expanded
        updateContentSize()
        alert.layout()
    }

    private func updateContentSize() {
        let previousActive = contentHeightConstraint?.isActive ?? false
        contentHeightConstraint?.isActive = false
        contentStack.layoutSubtreeIfNeeded()
        let fitted = contentStack.fittingSize
        let height = max(152, ceil(fitted.height))
        contentHeightConstraint?.constant = height
        contentHeightConstraint?.isActive = previousActive
        contentStack.setFrameSize(NSSize(width: Self.contentWidth, height: height))
    }

    static func present(manager: TerminalManager, project: Project) async {
        guard let host = AppWindowPresentation.hostWindow(relativeTo: manager.presentationWindow), host.attachedSheet == nil else {
            NSSound.beep()
            return
        }
        let source = manager.worktreeSourceDirectory(for: project)
        do {
            let service = SessionWorktreeService()
            let repository = try await service.repository(at: source)
            let detected = await SessionWorktreeFileCopy.detectLocalConfigFiles(in: repository.root)
            guard host.isVisible, host.attachedSheet == nil, manager.projects.contains(where: { $0 === project }) else { return }
            let controller = NewWorktreeSessionController(repository: repository, detectedFiles: detected)
            controller.alert.window.initialFirstResponder = controller.branchField
            let response = await controller.alert.beginSheetModal(for: host)
            guard response == .alertFirstButtonReturn, host.isVisible else { return }
            let base: SessionWorktreeService.Base =
                controller.basePicker.indexOfSelectedItem == 1
                ? .currentHead : .repositoryDefault
            let branch = controller.branchField.stringValue
            let directory = controller.directoryField.stringValue
            let selectedLocalFiles = controller.selectedDetectedPaths()
            let creation = try await service.prepareCreation(in: repository, branch: branch, at: directory, base: base)
            let configuration = await SessionWorktreeSetup.configuration(for: creation.target, using: service.runner)
            let combinedPaths = SessionWorktreeFileCopy.normalizedUniquePaths(configuration.copyFiles + selectedLocalFiles)
            let copyPlan =
                combinedPaths.isEmpty
                ? nil : SessionWorktreeFileCopy.plan(rawPaths: combinedPaths, in: creation.target.repositoryRoot)
            guard host.isVisible, host.attachedSheet == nil, manager.projects.contains(where: { $0 === project }) else { return }
            var setupApproval: SessionWorktreeSetup.Approval?
            var copyApproval: SessionWorktreeFileCopy.Approval?
            if let review = makeReviewController(for: creation.target, configuration: configuration, copyPlan: copyPlan) {
                let choice = await review.alert.beginSheetModal(for: host)
                if choice == .alertSecondButtonReturn {
                    if let command = configuration.setupCommand {
                        setupApproval = .init(target: creation.target, command: command)
                    }
                    if let copyPlan, !copyPlan.copyablePaths.isEmpty, let sourceIdentity = copyPlan.sourceRootIdentity {
                        copyApproval = .init(
                            target: creation.target,
                            sourceRepositoryRoot: copyPlan.repositoryRoot,
                            sourceRootIdentity: sourceIdentity,
                            paths: copyPlan.copyablePaths)
                    }
                } else if choice != .alertFirstButtonReturn {
                    return
                }
            }
            guard host.isVisible else { return }
            var copyReport: SessionWorktreeFileCopy.ExecutionReport?
            _ = try await manager.newWorktreeSession(
                in: project, branch: branch, directory: directory,
                sourceDirectory: source, base: base, expectedHead: repository.head,
                approvedSetup: setupApproval, approvedCopy: copyApproval
            ) { report in
                copyReport = report
            }
            if let copyReport, copyReport.hasIssues {
                await manager.showWorktreeCopyNotice(copyReport, in: host)
            }
        } catch {
            guard host.isVisible, host.attachedSheet == nil else { return }
            await manager.showWorktreeError(error, in: host)
        }
    }

    static func setupAlert(
        for target: SessionWorktreeService.Creation.Target,
        configuration: SessionWorktreeSetup.Configuration,
        copyPlan: SessionWorktreeFileCopy.Plan? = nil
    ) -> NSAlert? {
        makeReviewController(for: target, configuration: configuration, copyPlan: copyPlan)?.alert
    }

    static func makeReviewController(
        for target: SessionWorktreeService.Creation.Target,
        configuration: SessionWorktreeSetup.Configuration,
        copyPlan: SessionWorktreeFileCopy.Plan? = nil
    ) -> ReviewController? {
        let nonEmptyPlan = copyPlan.flatMap { $0.isEmpty ? nil : $0 }
        switch configuration {
        case .absent:
            guard nonEmptyPlan != nil else { return nil }
        case .invalid, .configured:
            break
        }
        return ReviewController(target: target, configuration: configuration, copyPlan: nonEmptyPlan)
    }

    private func refreshLanguage() {
        alert.messageText = String(localized: "New Session in Worktree…")
        alert.informativeText = String(localized: "Create an isolated checkout and open its own terminal session.")
        alert.buttons[0].title = String(localized: "Create Session")
        alert.buttons[1].title = String(localized: "Cancel")
        alert.buttons[1].keyEquivalent = "\u{1b}"
        branchLabel.stringValue = String(localized: "Branch")
        branchField.placeholderString = String(localized: "New or existing local branch")
        branchField.setAccessibilityLabel(branchLabel.stringValue)
        baseLabel.stringValue = String(localized: "Baseline")
        let selected = max(0, basePicker.indexOfSelectedItem)
        basePicker.removeAllItems()
        if let reference = repository.defaultReference {
            basePicker.addItem(
                withTitle: String(localized: "Default Branch (\(reference.replacingOccurrences(of: "refs/heads/", with: "")))"))
        } else {
            basePicker.addItem(withTitle: String(localized: "Default Branch Unavailable"))
            basePicker.item(at: 0)?.isEnabled = false
        }
        basePicker.addItem(withTitle: String(localized: "Current HEAD"))
        basePicker.selectItem(at: repository.defaultReference == nil ? 1 : selected)
        basePicker.setAccessibilityLabel(baseLabel.stringValue)
        directoryLabel.stringValue = String(localized: "Worktree Directory")
        directoryField.setAccessibilityLabel(directoryLabel.stringValue)
        chooseButton.title = String(localized: "Choose…")
        chooseButton.setAccessibilityLabel(String(localized: "Choose Worktree Directory"))
        if !detectedFiles.isEmpty {
            let toggleTitle = String(localized: "Copy Local Ignored Files (\(detectedFiles.count))")
            detectedTitleButton.title = toggleTitle
            detectedToggle.setAccessibilityLabel(toggleTitle)
            detectedTitleButton.setAccessibilityLabel(toggleTitle)
            detectedCaptionLabel.stringValue = String(
                localized: "Detected local ignored files. Nothing is copied unless selected and confirmed.")
            detectedScroll.setAccessibilityLabel(String(localized: "Worktree File Copy Preview"))
        }
        updateBranchState()
        updateContentSize()
    }

    func controlTextDidChange(_ notification: Notification) {
        if notification.object as? NSControl === directoryField { usesSuggestedDirectory = false }
        updateBranchState()
    }

    func comboBoxSelectionDidChange(_ notification: Notification) { updateBranchState() }

    private func updateBranchState() {
        let branch = branchField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if usesSuggestedDirectory {
            directoryField.stringValue = SessionWorktreeService.defaultPath(repositoryRoot: repository.root, branch: branch)
        }
        basePicker.isEnabled = !repository.branches.contains(branch)
        helpLabel.stringValue =
            basePicker.isEnabled
            ? String(localized: "New branches start from the selected baseline. Choose a directory that does not exist yet.")
            : String(localized: "Existing branches keep their current commit. Choose a directory that does not exist yet.")
        alert.buttons[0].isEnabled = !branch.isEmpty
    }

    @objc private func chooseDirectory() {
        let panel = NSSavePanel()
        panel.title = String(localized: "Choose Worktree Directory")
        panel.prompt = String(localized: "Choose")
        panel.canCreateDirectories = true
        let current = URL(fileURLWithPath: directoryField.stringValue, isDirectory: true)
        panel.directoryURL =
            FileManager.default.fileExists(atPath: current.deletingLastPathComponent().path)
            ? current.deletingLastPathComponent() : URL(fileURLWithPath: repository.root).deletingLastPathComponent()
        panel.nameFieldStringValue = current.lastPathComponent
        panel.beginSheetModal(for: alert.window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.usesSuggestedDirectory = false
            self?.directoryField.stringValue = url.path
        }
    }

    @MainActor
    final class ReviewController {
        let alert = NSAlert()
        private let target: SessionWorktreeService.Creation.Target
        private let configuration: SessionWorktreeSetup.Configuration
        private let copyPlan: SessionWorktreeFileCopy.Plan?
        private var copySectionLabel: NSTextField?
        private var copyScroll: NSScrollView?
        private var copyStatusLabels: [(status: SessionWorktreeFileCopy.PlannedFile.Status, label: NSTextField)] = []
        private var setupSectionLabel: NSTextField?
        private var setupTextView: NSTextView?
        private var languageObservation: AnyCancellable?

        init(
            target: SessionWorktreeService.Creation.Target,
            configuration: SessionWorktreeSetup.Configuration,
            copyPlan: SessionWorktreeFileCopy.Plan?
        ) {
            self.target = target
            self.configuration = configuration
            self.copyPlan = copyPlan

            let isInvalid: Bool
            if case .invalid = configuration { isInvalid = true } else { isInvalid = false }
            let setupCommand = configuration.setupCommand
            let hasCopyPlan = copyPlan != nil

            if isInvalid {
                alert.alertStyle = .warning
            }
            alert.addButton(withTitle: "")
            if hasCopyPlan || setupCommand != nil {
                let applyButton = alert.addButton(withTitle: "")
                applyButton.keyEquivalent = ""
                applyButton.setAccessibilityIdentifier(
                    hasCopyPlan ? "applyWorktreeActions" : "runWorktreeSetup")
            }
            let cancel = alert.addButton(withTitle: "")
            cancel.keyEquivalent = "\u{1b}"
            alert.buttons[0].keyEquivalent = "\r"

            if let copyPlan {
                let stack = NSStackView()
                stack.orientation = .vertical
                stack.alignment = .leading
                stack.spacing = 10
                stack.translatesAutoresizingMaskIntoConstraints = false

                let targetLabel = NSTextField(labelWithString: "\(target.path)\n\(target.branch)")
                targetLabel.isSelectable = true
                targetLabel.maximumNumberOfLines = 0
                targetLabel.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
                targetLabel.textColor = .secondaryLabelColor
                targetLabel.baseWritingDirection = .leftToRight
                targetLabel.lineBreakMode = .byTruncatingMiddle
                targetLabel.translatesAutoresizingMaskIntoConstraints = false
                stack.addArrangedSubview(targetLabel)

                let filesHeader = NSTextField(labelWithString: "")
                filesHeader.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
                self.copySectionLabel = filesHeader
                stack.addArrangedSubview(filesHeader)

                let listStack = NSStackView()
                listStack.orientation = .vertical
                listStack.alignment = .leading
                listStack.spacing = 6
                listStack.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 8)
                listStack.translatesAutoresizingMaskIntoConstraints = false

                for file in copyPlan.files {
                    let row = NSStackView()
                    row.orientation = .horizontal
                    row.alignment = .firstBaseline
                    row.spacing = 8
                    row.translatesAutoresizingMaskIntoConstraints = false

                    let pathField = NSTextField(labelWithString: file.relativePath)
                    pathField.isSelectable = true
                    pathField.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
                    pathField.lineBreakMode = .byTruncatingMiddle
                    pathField.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                    pathField.baseWritingDirection = .leftToRight

                    let statusField = NSTextField(wrappingLabelWithString: "")
                    statusField.alignment = .right
                    statusField.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
                    statusField.setContentHuggingPriority(.required, for: .horizontal)
                    statusField.setContentCompressionResistancePriority(.required, for: .horizontal)
                    switch file.status {
                    case .ready:
                        statusField.textColor = .secondaryLabelColor
                    case .missing:
                        statusField.textColor = .secondaryLabelColor
                    case .rejected:
                        statusField.textColor = .systemOrange
                    }
                    copyStatusLabels.append((file.status, statusField))

                    row.addArrangedSubview(pathField)
                    row.addArrangedSubview(statusField)
                    listStack.addArrangedSubview(row)
                    row.widthAnchor.constraint(equalTo: listStack.widthAnchor, constant: -16).isActive = true
                }

                let flipped = WorktreeFlippedClipView()
                flipped.documentView = listStack
                let scroll = NSScrollView()
                scroll.contentView = flipped
                scroll.hasVerticalScroller = true
                scroll.autohidesScrollers = true
                scroll.borderType = .bezelBorder
                scroll.useThinScrollers()
                scroll.setAccessibilityIdentifier("worktreeCopyPreview")
                let listHeight = min(156, max(48, CGFloat(copyPlan.files.count) * 24 + 16))
                scroll.translatesAutoresizingMaskIntoConstraints = false
                NSLayoutConstraint.activate([
                    scroll.widthAnchor.constraint(equalToConstant: NewWorktreeSessionController.contentWidth),
                    scroll.heightAnchor.constraint(equalToConstant: listHeight),
                    listStack.widthAnchor.constraint(equalTo: flipped.widthAnchor),
                ])
                self.copyScroll = scroll
                stack.addArrangedSubview(scroll)

                var totalHeight = listHeight + 76
                if let setupCommand {
                    let commandHeader = NSTextField(labelWithString: "")
                    commandHeader.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
                    self.setupSectionLabel = commandHeader
                    stack.addArrangedSubview(commandHeader)

                    let commandScroll = NSTextView.scrollableTextView()
                    commandScroll.useThinScrollers()
                    commandScroll.borderType = .bezelBorder
                    commandScroll.translatesAutoresizingMaskIntoConstraints = false
                    if let text = commandScroll.documentView as? NSTextView {
                        text.isEditable = false
                        text.isRichText = false
                        text.baseWritingDirection = .leftToRight
                        text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
                        text.string = setupCommand
                        text.setAccessibilityIdentifier("worktreeSetupPreview")
                        self.setupTextView = text
                    }
                    NSLayoutConstraint.activate([
                        commandScroll.widthAnchor.constraint(equalToConstant: NewWorktreeSessionController.contentWidth),
                        commandScroll.heightAnchor.constraint(equalToConstant: 112),
                    ])
                    stack.addArrangedSubview(commandScroll)
                    totalHeight += 142
                }

                targetLabel.widthAnchor.constraint(equalToConstant: NewWorktreeSessionController.contentWidth).isActive = true
                stack.frame = NSRect(x: 0, y: 0, width: NewWorktreeSessionController.contentWidth, height: totalHeight)
                alert.accessoryView = stack
            } else if let setupCommand {
                let scroll = NSTextView.scrollableTextView()
                scroll.useThinScrollers()
                scroll.frame = NSRect(x: 0, y: 0, width: 480, height: 140)
                scroll.borderType = .bezelBorder
                if let text = scroll.documentView as? NSTextView {
                    text.isEditable = false
                    text.isRichText = false
                    text.baseWritingDirection = .leftToRight
                    text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
                    text.string = "\(target.path)\n\(target.branch)\n\n\(setupCommand)"
                    text.setAccessibilityIdentifier("worktreeSetupPreview")
                    self.setupTextView = text
                }
                alert.accessoryView = scroll
            }

            refreshLanguage()
            languageObservation = NotificationCenter.default.publisher(for: AppLocalization.didChange)
                .sink { [weak self] _ in self?.refreshLanguage() }
        }

        private func refreshLanguage() {
            let isInvalid: Bool
            if case .invalid = configuration { isInvalid = true } else { isInvalid = false }
            let setupCommand = configuration.setupCommand
            let hasReadyFiles = copyPlan?.copyablePaths.isEmpty == false

            if isInvalid {
                alert.messageText = String(localized: "Invalid Worktree Setup")
                alert.informativeText = String(
                    localized:
                        "The selected commit’s .zshell/worktree.toml must contain a valid setup command, a copy_files string array (up to 32 files), or both."
                )
                if copyPlan != nil {
                    alert.buttons[0].title = String(localized: "Skip Copying")
                    alert.buttons[1].title = String(localized: "Copy Selected Files")
                    alert.buttons[1].isEnabled = hasReadyFiles
                    alert.buttons[2].title = String(localized: "Cancel")
                } else {
                    alert.buttons[0].title = String(localized: "Create Session")
                    alert.buttons[1].title = String(localized: "Cancel")
                }
            } else if copyPlan != nil, setupCommand != nil {
                alert.messageText = String(localized: "Apply Worktree Setup?")
                alert.informativeText = String(
                    localized: "Review the worktree directory, branch, files to copy, and setup command before continuing.")
                alert.buttons[0].title = String(localized: "Skip")
                alert.buttons[1].title =
                    hasReadyFiles ? String(localized: "Copy and Run Setup") : String(localized: "Run Setup")
                alert.buttons[1].isEnabled = true
                alert.buttons[2].title = String(localized: "Cancel")
            } else if copyPlan != nil {
                alert.messageText = String(localized: "Copy Local Files to Worktree?")
                alert.informativeText = String(
                    localized: "Review the worktree directory, branch, and local files before copying.")
                alert.buttons[0].title = String(localized: "Skip")
                alert.buttons[1].title = String(localized: "Copy Files")
                alert.buttons[1].isEnabled = hasReadyFiles
                alert.buttons[2].title = String(localized: "Cancel")
            } else {
                alert.messageText = String(localized: "Run Worktree Setup?")
                alert.informativeText = String(
                    localized: "Review the worktree directory, branch, and command before running setup.")
                alert.buttons[0].title = String(localized: "Skip Setup")
                alert.buttons[1].title = String(localized: "Run Setup")
                alert.buttons[1].isEnabled = true
                alert.buttons[2].title = String(localized: "Cancel")
            }

            copySectionLabel?.stringValue = String(localized: "Files to Copy")
            copyScroll?.setAccessibilityLabel(String(localized: "Worktree File Copy Preview"))
            setupSectionLabel?.stringValue = String(localized: "Setup Command")
            setupTextView?.setAccessibilityLabel(String(localized: "Worktree Setup Preview"))
            for item in copyStatusLabels {
                switch item.status {
                case .ready(let byteCount):
                    let size = ByteCountFormatter.string(fromByteCount: byteCount, countStyle: .file)
                    item.label.stringValue = String(localized: "Ready · \(size)")
                case .missing:
                    item.label.stringValue = String(localized: "Missing (will skip)")
                case .rejected(let reason):
                    item.label.stringValue = String(localized: "Rejected: \(reason)")
                }
            }
        }
    }
}

/// Anchors scrollable checklist content to the top edge inside `NSScrollView`.
private final class WorktreeFlippedClipView: NSClipView {
    override var isFlipped: Bool { true }
}
