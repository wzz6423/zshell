import AppKit
import Combine

@MainActor
final class AgentContextDraftController: NSObject, NSWindowDelegate, NSTextViewDelegate, NSTextFieldDelegate {
    private enum DraftError: Equatable {
        case sourceUnavailable
        case draftLimit
        case copyFailed
        case targetInvalid
        case targetReadOnly
        case targetDisconnected
        case sendDisabled
        case sendFailed
        case submitFailed
        case draftChangedDuringConfirmation

        var message: String {
            switch self {
            case .sourceUnavailable:
                String(localized: "The source is unavailable or exceeds 256 KiB. Select a smaller range.")
            case .draftLimit:
                String(localized: "The draft can hold 256 KiB and 64 sources. Remove text before adding more.")
            case .copyFailed:
                String(localized: "The draft could not be copied.")
            case .targetInvalid:
                String(localized: "The selected agent exited, changed identity, or moved to another project. Choose an active agent.")
            case .targetReadOnly:
                String(localized: "The selected agent pane is read-only. Turn off Read Only to insert or send.")
            case .targetDisconnected:
                String(localized: "The remote session is not connected with input control. Reconnect or take control first.")
            case .sendDisabled:
                String(localized: "Direct sending is turned off in Settings.")
            case .sendFailed:
                String(localized: "Could not send the draft to the selected agent.")
            case .submitFailed:
                String(localized: "The draft was inserted, but submitting it failed.")
            case .draftChangedDuringConfirmation:
                String(localized: "The draft changed while waiting for confirmation. Review it and send again.")
            }
        }
    }

    private enum DirectSendValidation {
        case ready(context: ZshellAutomationRouter.PaneContext, session: TerminalSession, target: AgentContextDraftTarget)
        case blocked(DraftError)
    }

    static let shared = AgentContextDraftController()
    private(set) var panel: NSPanel?
    let editor = NSTextView()
    private let projectLabel = NSTextField(labelWithString: "")
    private let sourceLabel = NSTextField(wrappingLabelWithString: "")
    private let targetLabel = NSTextField(labelWithString: "")
    private let targetPicker = NSPopUpButton(frame: .zero, pullsDown: false)
    private let commentField = NSTextField()
    private let addNoteButton = NSButton()
    private let statusLabel = NSTextField(wrappingLabelWithString: "")
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let copyButton = NSButton()
    private let focusButton = NSButton()
    private let insertButton = NSButton()
    private let sendButton = NSButton()
    private let closeButton = NSButton()
    private weak var project: Project?
    private weak var manager: TerminalManager?
    private weak var previousWindow: NSWindow?
    private weak var previousResponder: NSResponder?
    private var targets: [AgentContextDraftTarget] = []
    private var observations: [AnyCancellable] = []
    private var localizationObservation: AnyCancellable?
    private var hostCloseObservation: AnyCancellable?
    private var readOnlyObservation: AnyCancellable?
    private var settingsObservation: AnyCancellable?
    private var reloadScheduled = false
    private var restoresFocus = true
    private var errorState: DraftError?
    private var externalError: String?
    private var sentAgentName: String?

    override init() {
        super.init()
        localizationObservation = NotificationCenter.default.publisher(for: AppLocalization.didChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.localize() }
        readOnlyObservation = NotificationCenter.default.publisher(for: TerminalReadOnlyController.didChange)
            .receive(on: DispatchQueue.main).sink { [weak self] _ in self?.scheduleReload() }
        settingsObservation = AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            guard let self else { return }
            if !AppSettings.shared.isCommandEnabled(.agentContextDraft) {
                self.close()
            } else {
                self.scheduleReload()
            }
        }
    }

    func show(for project: Project, manager: TerminalManager, error: String? = nil) {
        show(for: project, manager: manager, errorState: nil, externalError: error)
    }

    private func show(
        for project: Project,
        manager: TerminalManager,
        errorState: DraftError?,
        externalError: String?
    ) {
        guard AppSettings.shared.isCommandEnabled(.agentContextDraft), manager.projects.contains(where: { $0 === project }),
            let host = AppWindowPresentation.hostWindow(relativeTo: manager.presentationWindow)
        else { return }
        if panel == nil { configure() }
        guard let panel else { return }
        if self.project !== project || !panel.isVisible {
            if panel.isVisible { close(restoreFocus: false) }
            self.project = project
            self.manager = manager
            previousWindow = host
            previousResponder = host.firstResponder
            observations = [project.objectWillChange, manager.objectWillChange].map { publisher in
                publisher.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.scheduleReload() }
            }
            hostCloseObservation = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: host)
                .sink { [weak self] _ in self?.close(restoreFocus: false) }
        }
        self.errorState = errorState
        self.externalError = externalError
        if errorState != nil || externalError != nil { sentAgentName = nil }
        // The shared editor's undo stack cannot carry another project's text
        // into the newly bound draft. Appending also starts a new undo history.
        editor.undoManager?.removeAllActions()
        editor.string = project.agentContextDraft.text
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        localize()
        AppWindowPresentation.attach(panel, to: host, placement: .centered)
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(editor)
    }

    @discardableResult
    func append(
        _ text: String?,
        comment: String? = nil,
        source: AgentContextDraft.Source,
        for project: Project,
        manager: TerminalManager
    ) -> Bool {
        guard AppSettings.shared.isCommandEnabled(.agentContextDraft) else { return false }
        guard manager.projects.contains(where: { $0 === project }) else { return false }
        guard let text, !text.isEmpty else {
            show(for: project, manager: manager, errorState: .sourceUnavailable, externalError: nil)
            return false
        }
        let appended = project.agentContextDraft.append(text, comment: comment, source: source)
        if appended { sentAgentName = nil }
        show(for: project, manager: manager, errorState: appended ? nil : .draftLimit, externalError: nil)
        return appended
    }

    func promptForCommentAndAppend(
        _ text: String?,
        source: AgentContextDraft.Source,
        for project: Project,
        manager: TerminalManager,
        hostWindow: NSWindow? = nil,
        revalidate: (() -> Bool)? = nil,
        onAppended: (() -> Void)? = nil
    ) {
        guard AppSettings.shared.isCommandEnabled(.agentContextDraft),
            manager.projects.contains(where: { $0 === project })
        else { return }
        guard let text, !text.isEmpty else {
            _ = append(nil, source: source, for: project, manager: manager)
            return
        }
        guard let window = hostWindow ?? AppWindowPresentation.hostWindow(relativeTo: manager.presentationWindow),
            window.attachedSheet == nil
        else { return }
        let alert = NSAlert()
        alert.messageText = String(localized: "Add Selection with Comment")
        alert.informativeText = String(localized: "Add an optional review note above the selected excerpt.")
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 24))
        field.placeholderString = String(localized: "Optional review note")
        field.identifier = .init("draft-comment-input")
        alert.accessoryView = field
        let add = alert.addButton(withTitle: String(localized: "Add to Draft"))
        add.identifier = .init("draft-comment-confirm")
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.identifier = .init("draft-comment-cancel")
        cancel.keyEquivalent = "\u{1b}"
        alert.window.identifier = .init("draft-comment-sheet")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self, weak project, weak manager] response in
            guard response == .alertFirstButtonReturn,
                let self, let project, let manager,
                AppSettings.shared.isCommandEnabled(.agentContextDraft),
                manager.projects.contains(where: { $0 === project }),
                revalidate?() ?? true
            else { return }
            if self.append(text, comment: field.stringValue, source: source, for: project, manager: manager) {
                onAppended?()
            }
        }
    }

    func show(in manager: TerminalManager) {
        if let project = manager.selectedProject { show(for: project, manager: manager) }
    }

    func close(restoreFocus: Bool = true) {
        if let panel, let sheet = panel.attachedSheet {
            panel.endSheet(sheet, returnCode: .cancel)
        }
        restoresFocus = restoreFocus
        panel?.close()
        restoresFocus = true
    }

    func windowWillClose(_ notification: Notification) {
        if let panel {
            if let sheet = panel.attachedSheet {
                panel.endSheet(sheet, returnCode: .cancel)
            }
            AppWindowPresentation.hideChild(panel)
        }
        if restoresFocus, let window = previousWindow, let responder = previousResponder,
            let view = responder as? NSView, view.window === window, !view.isHiddenOrHasHiddenAncestor
        {
            window.makeFirstResponder(responder)
        }
        observations.removeAll()
        hostCloseObservation = nil
        project = nil
        manager = nil
        previousWindow = nil
        previousResponder = nil
        errorState = nil
        externalError = nil
        sentAgentName = nil
        commentField.stringValue = ""
        editor.undoManager?.removeAllActions()
        editor.string = ""
    }

    func textView(_ textView: NSTextView, shouldChangeTextIn affectedCharRange: NSRange, replacementString: String?) -> Bool {
        guard let replacementString else { return true }
        let text = (textView.string as NSString).replacingCharacters(in: affectedCharRange, with: replacementString)
        guard text.utf8.count <= AgentContextDraft.maximumBytes else {
            errorState = .draftLimit
            externalError = nil
            sentAgentName = nil
            updateActions()
            return false
        }
        return true
    }

    func textDidChange(_ notification: Notification) {
        guard let project else { return }
        _ = project.agentContextDraft.edit(editor.string)
        errorState = nil
        externalError = nil
        sentAgentName = nil
        updateSources()
        updateActions()
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            close()
            return true
        }
        return false
    }

    func controlTextDidChange(_ notification: Notification) {
        updateNoteButton()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if control === commentField, commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            close()
            return true
        }
        return false
    }

    @objc func addNote(_ sender: Any?) {
        guard let project else { return }
        let trimmed = commentField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let source = AgentContextDraft.Source(kind: .selection, title: String(localized: "Review Note"), command: nil)
        let appended = project.agentContextDraft.append("Comment: \(trimmed)", comment: nil, source: source)
        if appended {
            commentField.stringValue = ""
            editor.undoManager?.removeAllActions()
            editor.string = project.agentContextDraft.text
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            errorState = nil
            externalError = nil
            sentAgentName = nil
        } else {
            errorState = .draftLimit
            externalError = nil
            sentAgentName = nil
        }
        updateSources()
        updateActions()
    }

    @objc func copyDraft(_ sender: Any?) {
        guard let draft = project?.agentContextDraft else { return }
        let copied = draft.copy(to: .general)
        errorState = copied ? nil : .copyFailed
        externalError = nil
        if !copied { sentAgentName = nil }
        updateActions()
    }

    @objc func focusAgent(_ sender: Any?) {
        guard let project, let target = project.agentContextDraft.target,
            let context = target.context(in: project), let session = context.session,
            let window = context.manager.presentationWindow
        else {
            errorState = .targetInvalid
            externalError = nil
            sentAgentName = nil
            updateActions()
            return
        }
        close(restoreFocus: false)
        context.manager.revealSession(session)
        window.makeKeyAndOrderFront(nil)
        DispatchQueue.main.async {
            guard let current = target.context(in: project), current.session === session,
                current.manager.selectedProjectID == project.id,
                current.tab.focusedPaneID == current.pane.id, session.surface.window === window
            else { return }
            window.makeFirstResponder(session.surface)
        }
    }

    @objc func insertIntoAgent(_ sender: Any?) {
        guard let project else { return }
        switch directSendValidation(for: project) {
        case let .blocked(reason):
            errorState = reason
            externalError = nil
            sentAgentName = nil
            updateActions()
        case let .ready(context, session, target):
            let text = project.agentContextDraft.text
            guard session.surface.sendPaste(text) else {
                errorState = .sendFailed
                externalError = nil
                sentAgentName = nil
                updateActions()
                return
            }
            errorState = nil
            externalError = nil
            guard let window = context.manager.presentationWindow else {
                sentAgentName = nil
                updateActions()
                return
            }
            close(restoreFocus: false)
            context.manager.revealSession(session)
            window.makeKeyAndOrderFront(nil)
            DispatchQueue.main.async {
                guard let current = target.context(in: project), current.session === session,
                    current.manager.selectedProjectID == project.id,
                    current.tab.focusedPaneID == current.pane.id, session.surface.window === window
                else { return }
                window.makeFirstResponder(session.surface)
            }
        }
    }

    @objc func sendToAgent(_ sender: Any?) {
        guard let project else { return }
        switch directSendValidation(for: project) {
        case let .blocked(reason):
            errorState = reason
            externalError = nil
            sentAgentName = nil
            updateActions()
        case let .ready(_, _, target):
            let text = project.agentContextDraft.text
            let hasNewlines = text.unicodeScalars.contains { $0 == "\n" || $0 == "\r" }
            guard hasNewlines || target.isRemote else {
                performSend(text: text, target: target, in: project)
                return
            }
            guard let panel, panel.attachedSheet == nil else { return }
            let alert = NSAlert()
            alert.alertStyle = target.isRemote ? .warning : .informational
            alert.messageText = String(localized: "Send draft to \(target.agentName) in \(project.name)?")
            let lineCount = text.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "\n" || $0 == "\r" || $0 == "\r\n" }).count
            let byteCount = text.utf8.count
            var details: [String] = []
            if let host = target.remoteHostLabel {
                details.append(String(localized: "Target host: \(host)"))
            }
            details.append(String(localized: "Lines: \(lineCount) · Bytes: \(byteCount)"))
            details.append(String(localized: "The text will be pasted and submitted immediately."))
            alert.informativeText = details.joined(separator: "\n")
            let send = alert.addButton(withTitle: String(localized: "Send"))
            send.identifier = .init("draft-confirm-send")
            let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
            cancel.identifier = .init("draft-confirm-cancel")
            cancel.keyEquivalent = "\u{1b}"
            alert.window.identifier = .init("draft-send-confirmation")
            alert.beginSheetModal(for: panel) { [weak self, weak project] response in
                guard response == .alertFirstButtonReturn, let self, let project, self.project === project else { return }
                guard project.agentContextDraft.text == text else {
                    self.errorState = .draftChangedDuringConfirmation
                    self.externalError = nil
                    self.sentAgentName = nil
                    self.updateActions()
                    return
                }
                guard project.agentContextDraft.target == target else {
                    self.errorState = .targetInvalid
                    self.externalError = nil
                    self.sentAgentName = nil
                    self.updateActions()
                    return
                }
                self.performSend(text: text, target: target, in: project)
            }
        }
    }

    private func performSend(text: String, target: AgentContextDraftTarget, in project: Project) {
        guard project.agentContextDraft.target == target else {
            errorState = .targetInvalid
            externalError = nil
            sentAgentName = nil
            updateActions()
            return
        }
        switch directSendValidation(for: project) {
        case let .blocked(reason):
            errorState = reason
            externalError = nil
            sentAgentName = nil
        case let .ready(_, session, resolvedTarget):
            guard session.surface.sendPaste(text) else {
                errorState = .sendFailed
                externalError = nil
                sentAgentName = nil
                updateActions()
                return
            }
            guard session.surface.sendEnter() else {
                errorState = .submitFailed
                externalError = nil
                sentAgentName = nil
                updateActions()
                return
            }
            errorState = nil
            externalError = nil
            sentAgentName = resolvedTarget.agentName
        }
        updateActions()
    }

    private func directSendValidation(for project: Project) -> DirectSendValidation {
        guard AppSettings.shared.isCommandEnabled(.agentDraftSend) else { return .blocked(.sendDisabled) }
        let draft = project.agentContextDraft
        guard !draft.text.isEmpty else { return .blocked(.sourceUnavailable) }
        guard let target = draft.target, let context = target.context(in: project), let session = context.session else {
            return .blocked(.targetInvalid)
        }
        guard !session.hasExited, !session.isTerminating else { return .blocked(.targetInvalid) }
        guard !session.isReadOnly else { return .blocked(.targetReadOnly) }
        if let connection = session.remoteConnection {
            let status = session.remoteStatus ?? connection.status
            guard status.state == .connected,
                status.activeClientID == connection.clientID.uuidString.lowercased()
            else { return .blocked(.targetDisconnected) }
        }
        return .ready(context: context, session: session, target: target)
    }

    @objc private func targetChanged(_ sender: Any?) {
        guard let project else { return }
        project.agentContextDraft.target = targetPicker.selectedItem?.representedObject as? AgentContextDraftTarget
        errorState = nil
        externalError = nil
        sentAgentName = nil
        updateActions()
    }

    @objc private func dismiss(_ sender: Any?) { close() }

    private func scheduleReload() {
        guard panel?.isVisible == true, !reloadScheduled else { return }
        reloadScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.reloadScheduled = false
            self?.reload()
        }
    }

    func reload() {
        guard let project, let manager else { return }
        let candidates =
            manager.projects.contains(where: { $0 === project })
            ? ZshellAutomationRouter.projectContexts(project, manager: manager).compactMap(AgentContextDraftTarget.init) : []
        if project.agentContextDraft.target == nil { project.agentContextDraft.target = candidates.first }
        let selected = project.agentContextDraft.target
        targets = candidates
        targetPicker.removeAllItems()
        var menuTargets = candidates
        if let selected, !candidates.contains(selected) {
            menuTargets.insert(selected, at: 0)
        }
        for target in menuTargets {
            let item = NSMenuItem(title: target.name, action: nil, keyEquivalent: "")
            item.representedObject = target
            targetPicker.menu?.addItem(item)
        }
        if targetPicker.numberOfItems == 0 { targetPicker.addItem(withTitle: String(localized: "No active agents in this project")) }
        if let selected, let item = targetPicker.itemArray.first(where: { ($0.representedObject as? AgentContextDraftTarget) == selected })
        {
            targetPicker.select(item)
        }
        targetPicker.isEnabled = !candidates.isEmpty
        projectLabel.stringValue = project.name
        updateSources()
        updateActions()
    }

    private func updateSources() {
        guard let draft = project?.agentContextDraft else { return }
        sourceLabel.stringValue = draft.sources.suffix(4).map(\.label).joined(separator: "\n")
        sourceLabel.toolTip = draft.sources.map(\.label).joined(separator: "\n")
        sourceLabel.isHidden = draft.sources.isEmpty
    }

    private func updateNoteButton() {
        let hasNote = !commentField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        addNoteButton.isEnabled = project != nil && hasNote
    }

    private func updateActions() {
        guard let project else { return }
        let draft = project.agentContextDraft
        let context = draft.target?.context(in: project)
        let directAllowed: Bool = {
            if case .ready = directSendValidation(for: project) { return true }
            return false
        }()
        copyButton.isEnabled = !draft.text.isEmpty
        focusButton.isEnabled = context != nil
        insertButton.isEnabled = directAllowed
        sendButton.isEnabled = directAllowed
        updateNoteButton()
        if let sentAgentName {
            statusLabel.stringValue = String(localized: "Sent to \(sentAgentName)")
        } else if let session = context?.session, let status = session.agentStatus, let target = draft.target {
            let phase: String
            if session.isReadOnly {
                phase = String(localized: "Read Only")
            } else if let connection = session.remoteConnection {
                let remoteStatus = session.remoteStatus ?? connection.status
                if remoteStatus.state != .connected {
                    phase = remoteStatus.label
                } else if remoteStatus.activeClientID != connection.clientID.uuidString.lowercased() {
                    phase = String(localized: "Another client has input control.")
                } else {
                    phase = status.phase.statusDescription
                }
            } else {
                phase = status.phase.statusDescription
            }
            let guidance: String
            if !AppSettings.shared.isCommandEnabled(.agentDraftSend) {
                guidance = String(localized: "Copy the draft, then focus the agent to review its input and paste manually.")
            } else if target.isRemote {
                guidance = String(
                    localized: "Insert pastes without submitting. Send asks for confirmation before submitting to the remote agent.")
            } else {
                guidance = String(localized: "Insert pastes without submitting. Multiline drafts ask for confirmation before sending.")
            }
            statusLabel.stringValue = phase + "\n" + guidance
        } else if draft.target != nil {
            statusLabel.stringValue = DraftError.targetInvalid.message
        } else {
            statusLabel.stringValue = String(localized: "No active agents in this project")
        }
        let message = externalError ?? errorState?.message
        errorLabel.stringValue = message ?? ""
        errorLabel.isHidden = message == nil
    }

    private func localize() {
        panel?.title = String(localized: "Agent Context Draft")
        targetLabel.stringValue = String(localized: "Target Agent")
        commentField.placeholderString = String(localized: "Optional review note")
        addNoteButton.title = String(localized: "Add Note")
        copyButton.title = String(localized: "Copy Draft")
        focusButton.title = String(localized: "Focus Agent")
        insertButton.title = String(localized: "Insert into Agent")
        sendButton.title = String(localized: "Send to Agent")
        closeButton.title = String(localized: "Close")
        addNoteButton.toolTip = addNoteButton.title
        copyButton.toolTip = copyButton.title
        focusButton.toolTip = focusButton.title
        insertButton.toolTip = String(localized: "Paste the draft into the selected agent without submitting")
        sendButton.toolTip = String(localized: "Paste and submit the draft to the selected agent")
        editor.setAccessibilityLabel(String(localized: "Agent Context Draft"))
        targetPicker.setAccessibilityLabel(String(localized: "Target Agent"))
        commentField.setAccessibilityLabel(String(localized: "Optional review note"))
        reload()
    }

    private func configure() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.contentMinSize = NSSize(width: 600, height: 420)
        panel.identifier = .init("agent-context-draft")
        panel.delegate = self
        self.panel = panel
        guard let content = panel.contentView else { return }
        projectLabel.font = .systemFont(ofSize: 14, weight: .semibold)
        sourceLabel.font = .systemFont(ofSize: 11)
        sourceLabel.textColor = .secondaryLabelColor
        sourceLabel.maximumNumberOfLines = 4
        sourceLabel.lineBreakMode = .byTruncatingTail
        targetPicker.target = self
        targetPicker.action = #selector(targetChanged(_:))
        targetPicker.identifier = .init("draft-agent")
        commentField.identifier = .init("draft-comment")
        commentField.target = self
        commentField.action = #selector(addNote(_:))
        commentField.delegate = self
        commentField.bezelStyle = .roundedBezel
        editor.isRichText = false
        editor.allowsUndo = true
        editor.isAutomaticQuoteSubstitutionEnabled = false
        editor.isAutomaticDashSubstitutionEnabled = false
        editor.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.autoresizingMask = [.width]
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.textContainer?.widthTracksTextView = true
        editor.delegate = self
        editor.identifier = .init("draft-editor")
        let scroll = NSScrollView()
        scroll.documentView = editor
        scroll.useThinScrollers()
        scroll.borderType = .bezelBorder
        statusLabel.font = .systemFont(ofSize: 12)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.identifier = .init("draft-status")
        errorLabel.font = .systemFont(ofSize: 12)
        errorLabel.textColor = .systemRed
        errorLabel.identifier = .init("draft-error")
        for (button, action, identifier) in [
            (addNoteButton, #selector(addNote(_:)), "draft-add-note"),
            (copyButton, #selector(copyDraft(_:)), "draft-copy"),
            (focusButton, #selector(focusAgent(_:)), "draft-focus"),
            (insertButton, #selector(insertIntoAgent(_:)), "draft-insert"),
            (sendButton, #selector(sendToAgent(_:)), "draft-send"),
            (closeButton, #selector(dismiss(_:)), "draft-close"),
        ] {
            button.target = self
            button.action = action
            button.bezelStyle = .rounded
            button.identifier = .init(identifier)
        }
        closeButton.keyEquivalent = "\u{1b}"
        let targetRow = NSStackView(views: [targetLabel, targetPicker])
        targetRow.orientation = .horizontal
        targetRow.spacing = 8
        targetPicker.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let noteRow = NSStackView(views: [commentField, addNoteButton])
        noteRow.orientation = .horizontal
        noteRow.spacing = 8
        commentField.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let buttons = NSStackView(views: [closeButton, NSView(), copyButton, focusButton, insertButton, sendButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        for child in [projectLabel, sourceLabel, targetRow, noteRow, scroll, statusLabel, errorLabel, buttons] {
            child.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(child)
        }
        NSLayoutConstraint.activate([
            projectLabel.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            projectLabel.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            projectLabel.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            sourceLabel.leadingAnchor.constraint(equalTo: projectLabel.leadingAnchor),
            sourceLabel.trailingAnchor.constraint(equalTo: projectLabel.trailingAnchor),
            sourceLabel.topAnchor.constraint(equalTo: projectLabel.bottomAnchor, constant: 6),
            targetRow.leadingAnchor.constraint(equalTo: projectLabel.leadingAnchor),
            targetRow.trailingAnchor.constraint(equalTo: projectLabel.trailingAnchor),
            targetRow.topAnchor.constraint(equalTo: sourceLabel.bottomAnchor, constant: 12),
            noteRow.leadingAnchor.constraint(equalTo: projectLabel.leadingAnchor),
            noteRow.trailingAnchor.constraint(equalTo: projectLabel.trailingAnchor),
            noteRow.topAnchor.constraint(equalTo: targetRow.bottomAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: projectLabel.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: projectLabel.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: noteRow.bottomAnchor, constant: 10),
            scroll.bottomAnchor.constraint(equalTo: statusLabel.topAnchor, constant: -10),
            statusLabel.leadingAnchor.constraint(equalTo: projectLabel.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: projectLabel.trailingAnchor),
            statusLabel.bottomAnchor.constraint(equalTo: errorLabel.topAnchor, constant: -6),
            errorLabel.leadingAnchor.constraint(equalTo: projectLabel.leadingAnchor),
            errorLabel.trailingAnchor.constraint(equalTo: projectLabel.trailingAnchor),
            errorLabel.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -10),
            buttons.leadingAnchor.constraint(equalTo: projectLabel.leadingAnchor),
            buttons.trailingAnchor.constraint(equalTo: projectLabel.trailingAnchor),
            buttons.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -14),
        ])
    }
}
