import AppKit
import STTextView
import UserNotifications
@testable import zshell

private enum DirectSendFailure: Error { case failed(String) }

@MainActor
private final class DirectSendNotificationDelivery: TerminalNotificationDelivery {
    func configure(delegate: any UNUserNotificationCenterDelegate) {}
    func settings(_ completion: @escaping @Sendable (TerminalNotificationAuthorization) -> Void) {
        completion(.init(status: .denied))
    }
    func authorize(_ completion: @escaping @Sendable (Bool) -> Void) { preconditionFailure("system authorization forbidden") }
    func deliver(_ record: TerminalNotificationRecord) { preconditionFailure("system delivery forbidden") }
    func remove(ids: [UUID]) {}
}

@main
@MainActor
struct AgentContextDraftDirectSendTests {
    private static var checks = 0
    private static var backend = ""

    static func main() {
        do { try run() } catch { fputs("Agent draft direct send tests failed: \(error)\n", stderr); exit(1) }
    }

    private static func run() throws {
        setbuf(stdout, nil)
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        TerminalNotificationService.shared = TerminalNotificationService(delivery: DirectSendNotificationDelivery())
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        backend = CommandLine.arguments[2]
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard home.path.contains("zshell-agent-draft-direct-send-") else {
            throw DirectSendFailure.failed("disposable HOME required")
        }
        try """
        HISTFILE=/dev/null
        unsetopt SHARE_HISTORY INC_APPEND_HISTORY INC_APPEND_HISTORY_TIME APPEND_HISTORY
        bindkey -e
        PROMPT='DIRECT_READY> '
        RPROMPT=''
        PS2=''
        """.write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)

        let settings = AppSettings.shared
        settings.language = .english
        try check(settings.aiEnabled, "fixture enables AI for remote agent status acceptance")
        settings.terminalBackend = backend == "ghostty" ? .libghostty : .alacritty
        settings.terminalStartupProgram = ""
        settings.restoreTerminalHistory = false
        settings.preserveTerminalSessions = false
        settings.resumeAgentConversations = false
        settings.commandHistoryEnabled = false
        settings.promptQueueAutoDispatch = false
        settings.copyOnSelect = false
        settings.notifyOnError = false
        settings.setCommandEnabled(true, for: .agentContextDraft)
        settings.setCommandEnabled(true, for: .agentDraftSend)

        try testDraftModel()

        let manager = TerminalManager()
        manager.projects.forEach { manager.close($0) }
        let project = Project(fallbackName: "Draft Direct", manager: manager, createInitialSession: false)
        project.customName = "Draft Direct"
        project.customDirectory = root.path
        manager.projects.append(project)
        manager.selectedProjectID = project.id

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 520),
            styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window.identifier = .init("main-agent-draft-direct-send")
        window.isReleasedWhenClosed = false
        manager.attach(to: window)

        let fixture = root.appendingPathComponent("claude.py")
        try agentFixture.write(to: fixture, atomically: true, encoding: .utf8)
        let localCapture = root.appendingPathComponent("local-input.json")
        let remoteCapture = root.appendingPathComponent("remote-input.json")
        let sshCapture = root.appendingPathComponent("ssh-input.json")
        let unavailableCapture = root.appendingPathComponent("unavailable-input.json")

        guard let localSession = project.newSession(directory: root.path) else {
            throw DirectSendFailure.failed("local shell missing")
        }
        mount(localSession, window: window)
        try wait("local shell ready") { localSession.terminalPromptQueueIsReady }
        localSession.sendCommand("/usr/bin/python3 " + quote(fixture.path) + " " + quote(localCapture.path), asPaste: true)
        localSession.sendEnter()
        try wait("local claude fixture recognized") {
            localSession.isAutomationAgentRunning(kind: .claude)
                && localSession.agentStatus?.recognitionID != nil
                && FileManager.default.fileExists(atPath: localCapture.path)
        }

        let remoteHost = try RemoteHost(name: "build-box", address: "fixture.invalid")
        let remoteConnection = try RemoteSessionConnection(
            host: remoteHost, directory: root.path, sessionID: UUID(), createIfMissing: false,
            command: nil, launchSettings: .init())
        let remoteSession = TerminalSession(
            initialDirectory: root.path,
            commandArguments: ["/usr/bin/python3", fixture.path, remoteCapture.path],
            allowsPersistence: false,
            remoteConnection: remoteConnection)
        project.append(PaneTab(content: .session(remoteSession)))
        mount(remoteSession, window: window)
        try wait("remote fixture ready") { FileManager.default.fileExists(atPath: remoteCapture.path) }

        func writeRemoteStatus(
            state: RemoteRelayStatus.State,
            activeClientID: String?,
            generation: UInt64,
            message: String = "Remote ready"
        ) throws {
            let record = RemoteAgentStatus.Record(
                id: "native", state: "idle", app: "codex", message: message,
                title: "Codex", kind: "status", progress: nil, updatedAt: 1)
            let status = RemoteRelayStatus(
                state: state,
                activeClientID: activeClientID,
                agentStatus: RemoteAgentStatus(
                    phase: "idle", app: "codex", message: message, attention: nil,
                    progress: nil, records: [record], generation: generation))
            try RemoteSessionConnection.writeStatus(status, to: remoteConnection.statusURL)
        }

        let activeClientID = remoteConnection.clientID.uuidString.lowercased()
        try writeRemoteStatus(state: .connected, activeClientID: activeClientID, generation: 1)
        try wait("remote agent status accepted") {
            remoteSession.remoteStatus?.state == .connected && remoteSession.agentStatus?.kind == .codex
        }

        let sshEndpoint = try SSHEndpoint(host: "prod.invalid", user: "dev")
        let sshSession = TerminalSession(
            initialDirectory: root.path,
            commandArguments: ["/usr/bin/python3", fixture.path, sshCapture.path],
            allowsPersistence: false,
            remotePasteTarget: .ssh(endpoint: sshEndpoint, authentication: .agent, credentialID: nil))
        project.append(PaneTab(content: .session(sshSession)))
        mount(sshSession, window: window)
        try wait("ssh fixture ready") {
            FileManager.default.fileExists(atPath: sshCapture.path) && sshSession.agentStatus?.recognitionID != nil
        }

        let unavailableSession = TerminalSession(
            initialDirectory: root.path,
            commandArguments: ["/usr/bin/python3", fixture.path, unavailableCapture.path],
            allowsPersistence: false,
            remotePasteTarget: .unavailable)
        project.append(PaneTab(content: .session(unavailableSession)))
        unavailableSession.updateAutomationAgentStatus(
            alias: "broken", kind: .claude, phase: .idle, authority: .report,
            reason: "Unavailable", processID: nil, unseen: false)

        let controller = AgentContextDraftController.shared
        defer {
            controller.close(restoreFocus: false)
            settings.language = .english
            settings.setCommandEnabled(true, for: .agentContextDraft)
            settings.setCommandEnabled(true, for: .agentDraftSend)
            AppLocalization.apply(.english)
            remoteConnection.stopMonitoring()
            manager.windowClosed()
            pump(0.2)
            window.contentView = nil
            window.close()
        }

        func view(_ identifier: String, in rootView: NSView?) -> NSView? {
            descendants(rootView).first { $0.identifier?.rawValue == identifier }
        }
        func button(_ identifier: String, in rootView: NSView? = nil) throws -> NSButton {
            guard let button = view(identifier, in: rootView ?? controller.panel?.contentView) as? NSButton else {
                throw DirectSendFailure.failed("button missing: \(identifier)")
            }
            return button
        }
        func field(_ identifier: String, in rootView: NSView? = nil) throws -> NSTextField {
            guard let field = view(identifier, in: rootView ?? controller.panel?.contentView) as? NSTextField else {
                throw DirectSendFailure.failed("field missing: \(identifier)")
            }
            return field
        }
        func picker() throws -> NSPopUpButton {
            guard let popup = view("draft-agent", in: controller.panel?.contentView) as? NSPopUpButton else {
                throw DirectSendFailure.failed("agent picker missing")
            }
            return popup
        }
        func capturedBytes(_ url: URL) throws -> Data {
            struct Payload: Decodable { let bytes: [UInt8] }
            let payload = try JSONDecoder().decode(Payload.self, from: Data(contentsOf: url))
            return Data(payload.bytes)
        }
        func selectTarget(_ target: AgentContextDraftTarget) throws {
            let popup = try picker()
            guard let item = popup.itemArray.first(where: { ($0.representedObject as? AgentContextDraftTarget) == target }) else {
                throw DirectSendFailure.failed("target missing from picker: \(target.name)")
            }
            popup.select(item)
            _ = NSApp.sendAction(popup.action!, to: popup.target, from: popup)
            pump(0.03)
        }

        guard let localContext = ZshellAutomationRouter.context(forSession: localSession.id),
            let remoteContext = ZshellAutomationRouter.context(forSession: remoteSession.id),
            let sshContext = ZshellAutomationRouter.context(forSession: sshSession.id),
            let unavailableContext = ZshellAutomationRouter.context(forSession: unavailableSession.id),
            let localTarget = AgentContextDraftTarget(context: localContext),
            let remoteTarget = AgentContextDraftTarget(context: remoteContext),
            let sshTarget = AgentContextDraftTarget(context: sshContext)
        else {
            throw DirectSendFailure.failed("expected local, remote, and ssh targets")
        }

        try check(AgentContextDraftTarget(context: unavailableContext) == nil, "unavailable remote paste target excluded")
        try check(
            !localTarget.isRemote && localTarget.remoteHostLabel == nil && localTarget.name.hasSuffix(" · Local"),
            "local target labeled unmistakably as Local")
        try check(
            remoteTarget.isRemote && remoteTarget.remoteHostLabel == "build-box"
                && remoteTarget.name.hasSuffix(" · Remote (build-box)"),
            "shared remote target labeled unmistakably with host")
        try check(
            sshTarget.isRemote && sshTarget.remoteHostLabel == "dev@prod.invalid"
                && sshTarget.name.hasSuffix(" · Remote (dev@prod.invalid)"),
            "ssh remote target labeled unmistakably with destination")

        // Verify Editor context menu includes "Add Selection with Comment" alongside existing item.
        let editorURL = root.appendingPathComponent("note.swift")
        try "let value = 42\n".write(to: editorURL, atomically: true, encoding: .utf8)
        let file = FileTab(path: editorURL.path)
        defer { file.close() }
        try wait("editor file loaded") {
            if case .text = file.content { return true }
            return false
        }
        let fileTab = PaneTab(content: .file(file))
        project.append(fileTab)
        project.selectedTabID = fileTab.id
        let editorController = SourceEditorController(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: true, isFocused: false, onFocused: {}, onSplit: { _ in })
        guard let textView = editorController.scrollView.documentView as? STTextView else {
            throw DirectSendFailure.failed("editor has no STTextView")
        }
        file.editorView = editorController.scrollView
        window.contentView = editorController.scrollView
        editorController.scrollView.frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(textView)
        pump(0.1)
        textView.textSelection = NSRange(location: 0, length: 9)
        let rightClick = NSEvent.mouseEvent(
            with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        let menu = textView.menu(for: rightClick)
        menu?.update()
        try check(
            menu?.items.contains { $0.identifier?.rawValue == "zshell-draft-selection" } == true
                && menu?.items.contains {
                    $0.identifier?.rawValue == "zshell-draft-selection-comment"
                        && $0.title == "Add Selection with Comment"
                } == true,
            "editor context menu exposes Add Selection with Comment without ellipsis")

        // Verify promptForCommentAndAppend sheet and revalidate guard.
        mount(localSession, window: window)
        let diffSource = AgentContextDraft.Source(kind: .diff, title: "\"a.swift\":1-2", command: nil)
        controller.promptForCommentAndAppend(
            "\"a.swift\":1-2\nlet x = 1", source: diffSource, for: project, manager: manager,
            hostWindow: window, revalidate: { false })
        try wait("comment sheet attached on window") { window.attachedSheet != nil }
        let staleSheet = window.attachedSheet!
        try check(
            try button("draft-comment-confirm", in: staleSheet.contentView).title == "Add to Draft"
                && button("draft-comment-cancel", in: staleSheet.contentView).title == "Cancel",
            "comment sheet buttons have no trailing ellipsis")
        try field("draft-comment-input", in: staleSheet.contentView).stringValue = "Ignored stale comment"
        try button("draft-comment-confirm", in: staleSheet.contentView).performClick(nil)
        pump(0.1)
        try check(project.agentContextDraft.text.isEmpty, "comment sheet revalidate rejection leaves draft unchanged")

        controller.promptForCommentAndAppend(
            "\"a.swift\":1-2\nlet x = 1", source: diffSource, for: project, manager: manager,
            hostWindow: window, revalidate: { true })
        try wait("second comment sheet attached") { window.attachedSheet != nil }
        let commentSheet = window.attachedSheet!
        try field("draft-comment-input", in: commentSheet.contentView).stringValue = "  Check nullability  "
        try button("draft-comment-confirm", in: commentSheet.contentView).performClick(nil)
        try wait("draft panel opened with commented diff excerpt") {
            controller.panel?.isVisible == true
                && project.agentContextDraft.text == "Comment: Check nullability\n\n\"a.swift\":1-2\nlet x = 1"
        }
        try check(
            project.agentContextDraft.sources.count == 1 && project.agentContextDraft.sources[0].kind == .diff,
            "diff comment source preserved")

        // Verify picker lists local, shared remote, and SSH targets.
        let targets = try picker().itemArray.compactMap { $0.representedObject as? AgentContextDraftTarget }
        try check(
            targets.contains(localTarget) && targets.contains(remoteTarget) && targets.contains(sshTarget),
            "target picker discovers local and remote agents")

        // Inline review note UI.
        let noteField = try field("draft-comment")
        let addNote = try button("draft-add-note")
        try check(!addNote.isEnabled && addNote.title == "Add Note", "empty review note disables Add Note")
        noteField.stringValue = "   "
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: noteField))
        try check(!addNote.isEnabled, "whitespace-only review note keeps Add Note disabled")
        noteField.stringValue = "Check edge cases"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: noteField))
        try check(addNote.isEnabled, "non-empty review note enables Add Note")
        addNote.performClick(nil)
        try check(
            project.agentContextDraft.text == "Comment: Check nullability\n\n\"a.swift\":1-2\nlet x = 1\n\nComment: Check edge cases"
                && noteField.stringValue.isEmpty
                && controller.editor.string == project.agentContextDraft.text
                && project.agentContextDraft.sources.last?.label.contains("Review Note") == true,
            "inline Add Note appends trimmed comment and clears note field")

        // Guard checks: disabled .agentDraftSend & read-only.
        try selectTarget(localTarget)
        settings.setCommandEnabled(false, for: .agentDraftSend)
        controller.reload()
        try check(
            try button("draft-insert").isEnabled == false && button("draft-send").isEnabled == false,
            "disabled agent-draft-send disables Insert and Send buttons")
        let localBefore = try capturedBytes(localCapture)
        controller.insertIntoAgent(nil)
        controller.sendToAgent(nil)
        pump(0.1)
        try check(
            try capturedBytes(localCapture) == localBefore
                && field("draft-error").stringValue == "Direct sending is turned off in Settings.",
            "disabled agent-draft-send rejects direct invocations without writing bytes")
        settings.setCommandEnabled(true, for: .agentDraftSend)
        controller.reload()

        localSession.surface.isReadOnly = true
        controller.reload()
        try check(
            try button("draft-insert").isEnabled == false && button("draft-send").isEnabled == false,
            "read-only target disables Insert and Send")
        controller.insertIntoAgent(nil)
        controller.sendToAgent(nil)
        pump(0.1)
        try check(
            try capturedBytes(localCapture) == localBefore
                && field("draft-error").stringValue == "The selected agent pane is read-only. Turn off Read Only to insert or send.",
            "read-only target rejects direct invocations without writing bytes")
        localSession.surface.isReadOnly = false
        controller.reload()

        // Insert into Agent (local multiline) pastes WITHOUT Enter and focuses pane.
        func expectedPaste(_ text: String) -> Data {
            Data(text.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r").utf8)
        }
        let multilineDraft = "Line 1 中文😀\nLine 2"
        controller.editor.string = multilineDraft
        controller.textDidChange(Notification(name: NSText.didChangeNotification))
        try check(try button("draft-insert").isEnabled && button("draft-send").isEnabled, "writable local target enables Insert and Send")
        try button("draft-insert").performClick(nil)
        try wait("local insert pasted draft bytes") {
            ((try? capturedBytes(localCapture))?.count ?? 0) > localBefore.count
        }
        pump(0.15)
        let localAfterInsert = try capturedBytes(localCapture)
        let insertedDelta = Data(localAfterInsert.dropFirst(localBefore.count))
        try check(
            insertedDelta == expectedPaste(multilineDraft)
                && controller.panel?.isVisible == false
                && project.agentContextDraft.text == multilineDraft,
            "Insert into Agent pastes exact multiline draft without Enter and retains draft (got: \(Array(insertedDelta)))")

        // Send to Agent (local single-line) sends immediately with Enter and shows inline status.
        controller.show(for: project, manager: manager)
        try selectTarget(localTarget)
        let singleLine = "Run focused tests"
        controller.editor.string = singleLine
        controller.textDidChange(Notification(name: NSText.didChangeNotification))
        let beforeSingleSend = try capturedBytes(localCapture)
        try button("draft-send").performClick(nil)
        try check(controller.panel?.attachedSheet == nil, "single-line local send skips confirmation sheet")
        try wait("local single-line send delivered text and Enter") {
            let delta = (try? capturedBytes(localCapture)).map { Data($0.dropFirst(beforeSingleSend.count)) } ?? Data()
            return delta.count >= singleLine.utf8.count + 1
        }
        let singleDelta = Data((try capturedBytes(localCapture)).dropFirst(beforeSingleSend.count))
        try check(
            singleDelta == expectedPaste(singleLine) + Data([0x0d])
                && (try field("draft-status").stringValue) == "Sent to \(localTarget.agentName)",
            "single-line local send pastes + submits Enter and shows inline status")

        // AppLocalization.didChange refreshes ALL labels, target suffix, placeholder, and feedback.
        AppLocalization.apply(.simplifiedChinese)
        pump(0.1)
        try check(
            try field("draft-status").stringValue == "已发送给 \(localTarget.agentName)"
                && button("draft-add-note").title == "添加备注"
                && button("draft-insert").title == "插入到 Agent"
                && button("draft-send").title == "发送到 Agent"
                && field("draft-comment").placeholderString == "可选评审备注"
                && picker().itemArray.contains(where: { $0.title.hasSuffix(" · 本地") })
                && picker().itemArray.contains(where: { $0.title.hasSuffix(" · 远程（build-box）") }),
            "AppLocalization.didChange refreshes labels, placeholders, target suffixes, and sent status")
        AppLocalization.apply(.english)
        pump(0.1)
        try check(
            try button("draft-insert").title == "Insert into Agent"
                && button("draft-send").title == "Send to Agent"
                && field("draft-comment").placeholderString == "Optional review note"
                && descendants(controller.panel?.contentView).compactMap({ $0 as? NSTextField }).contains {
                    $0.stringValue == "Target Agent"
                },
            "switching back to English refreshes Target Agent label and controls")

        // Multiline local Send to Agent requires confirmation sheet.
        controller.editor.string = multilineDraft
        controller.textDidChange(Notification(name: NSText.didChangeNotification))
        let beforeMultiSend = try capturedBytes(localCapture)
        try button("draft-send").performClick(nil)
        try wait("multiline confirmation sheet shown") { controller.panel?.attachedSheet != nil }
        let cancelSheet = controller.panel!.attachedSheet!
        try check(
            cancelSheet.identifier?.rawValue == "draft-send-confirmation"
                && (try button("draft-confirm-send", in: cancelSheet.contentView).title == "Send")
                && (try button("draft-confirm-cancel", in: cancelSheet.contentView).title == "Cancel")
                && descendants(cancelSheet.contentView).compactMap({ $0 as? NSTextField }).contains {
                    $0.stringValue.contains("Lines: 2 · Bytes: \(multilineDraft.utf8.count)")
                },
            "multiline confirmation displays line/byte counts and Send/Cancel without ellipsis")
        try button("draft-confirm-cancel", in: cancelSheet.contentView).performClick(nil)
        pump(0.1)
        try check(try capturedBytes(localCapture) == beforeMultiSend, "cancelling confirmation leaves target untouched")

        try button("draft-send").performClick(nil)
        try wait("multiline confirmation reopened for confirm") { controller.panel?.attachedSheet != nil }
        let confirmSheet = controller.panel!.attachedSheet!
        try button("draft-confirm-send", in: confirmSheet.contentView).performClick(nil)
        try wait("confirmed multiline send delivered") {
            let delta = (try? capturedBytes(localCapture)).map { Data($0.dropFirst(beforeMultiSend.count)) } ?? Data()
            return delta.count >= multilineDraft.utf8.count + 1
        }
        let multiDelta = Data((try capturedBytes(localCapture)).dropFirst(beforeMultiSend.count))
        try check(
            multiDelta == expectedPaste(multilineDraft) + Data([0x0d])
                && (try field("draft-status").stringValue) == "Sent to \(localTarget.agentName)",
            "confirming multiline send pastes + submits Enter")

        // Remote shared agent checks: Insert, confirmation on single-line Send, post-sheet re-validation, passive/detached/exited.
        try selectTarget(remoteTarget)
        let remoteBefore = try capturedBytes(remoteCapture)
        let remoteSingle = "Check remote status"
        controller.editor.string = remoteSingle
        controller.textDidChange(Notification(name: NSText.didChangeNotification))
        try check(
            try button("draft-insert").isEnabled && button("draft-send").isEnabled, "connected active remote target enables Insert and Send"
        )

        try button("draft-insert").performClick(nil)
        try wait("remote insert delivered bytes") {
            ((try? capturedBytes(remoteCapture))?.count ?? 0) > remoteBefore.count
        }
        pump(0.15)
        let remoteInsertDelta = Data((try capturedBytes(remoteCapture)).dropFirst(remoteBefore.count))
        try check(
            remoteInsertDelta == expectedPaste(remoteSingle) && !remoteInsertDelta.contains(0x0d), "remote Insert pastes without Enter")

        controller.show(for: project, manager: manager)
        try selectTarget(remoteTarget)
        let beforeRemoteConfirm = try capturedBytes(remoteCapture)

        // Post-sheet re-validation: read-only flipped while sheet open.
        try button("draft-send").performClick(nil)
        try wait("remote single-line confirmation sheet shown") { controller.panel?.attachedSheet != nil }
        let remoteRoSheet = controller.panel!.attachedSheet!
        try check(
            descendants(remoteRoSheet.contentView).compactMap({ $0 as? NSTextField }).contains {
                $0.stringValue.contains("Target host: build-box")
            },
            "remote confirmation displays target host")
        remoteSession.surface.isReadOnly = true
        try button("draft-confirm-send", in: remoteRoSheet.contentView).performClick(nil)
        pump(0.1)
        try check(
            try capturedBytes(remoteCapture) == beforeRemoteConfirm
                && field("draft-error").stringValue == "The selected agent pane is read-only. Turn off Read Only to insert or send.",
            "read-only change while confirmation sheet is open refuses send")
        remoteSession.surface.isReadOnly = false
        controller.reload()

        // Post-sheet re-validation: .agentDraftSend disabled while sheet open.
        try button("draft-send").performClick(nil)
        try wait("remote sheet for disabled setting") { controller.panel?.attachedSheet != nil }
        let remoteDisabledSheet = controller.panel!.attachedSheet!
        settings.setCommandEnabled(false, for: .agentDraftSend)
        try button("draft-confirm-send", in: remoteDisabledSheet.contentView).performClick(nil)
        pump(0.1)
        try check(
            try capturedBytes(remoteCapture) == beforeRemoteConfirm
                && field("draft-error").stringValue == "Direct sending is turned off in Settings.",
            "disabling agent-draft-send while sheet is open refuses send")
        settings.setCommandEnabled(true, for: .agentDraftSend)
        controller.reload()

        // Post-sheet re-validation: draft edited while sheet open.
        try button("draft-send").performClick(nil)
        try wait("remote sheet for draft change") { controller.panel?.attachedSheet != nil }
        let remoteChangedSheet = controller.panel!.attachedSheet!
        _ = project.agentContextDraft.edit("Mutated draft")
        try button("draft-confirm-send", in: remoteChangedSheet.contentView).performClick(nil)
        pump(0.1)
        try check(
            try capturedBytes(remoteCapture) == beforeRemoteConfirm
                && field("draft-error").stringValue == "The draft changed while waiting for confirmation. Review it and send again.",
            "draft change while sheet is open refuses stale send")

        // Post-sheet re-validation: happy path remote Send.
        controller.editor.string = remoteSingle
        controller.textDidChange(Notification(name: NSText.didChangeNotification))
        try button("draft-send").performClick(nil)
        try wait("remote sheet for confirmed send") { controller.panel?.attachedSheet != nil }
        try button("draft-confirm-send", in: controller.panel!.attachedSheet!.contentView).performClick(nil)
        try wait("remote confirmed send delivered") {
            let delta = (try? capturedBytes(remoteCapture)).map { Data($0.dropFirst(beforeRemoteConfirm.count)) } ?? Data()
            return delta.count >= remoteSingle.utf8.count + 1
        }
        let remoteSendDelta = Data((try capturedBytes(remoteCapture)).dropFirst(beforeRemoteConfirm.count))
        try check(
            remoteSendDelta == expectedPaste(remoteSingle) + Data([0x0d])
                && (try field("draft-status").stringValue) == "Sent to \(remoteTarget.agentName)",
            "confirmed remote send pastes + submits Enter and updates inline status")

        // Passive remote client (another activeClientID) blocks Insert/Send.
        try writeRemoteStatus(state: .connected, activeClientID: UUID().uuidString.lowercased(), generation: 2)
        try wait("remote passive state observed") {
            remoteSession.remoteStatus?.activeClientID != activeClientID
        }
        controller.reload()
        try check(
            try button("draft-focus").isEnabled && !button("draft-insert").isEnabled && !button("draft-send").isEnabled,
            "passive remote client keeps Focus enabled but disables Insert and Send")

        // Detached remote session blocks Insert/Send.
        try writeRemoteStatus(state: .detached, activeClientID: activeClientID, generation: 3)
        try wait("remote detached state observed") { remoteSession.remoteStatus?.state == .detached }
        controller.reload()
        try check(
            try !button("draft-insert").isEnabled && !button("draft-send").isEnabled,
            "detached remote session disables Insert and Send")

        // Exited remote session invalidates target completely.
        try writeRemoteStatus(state: .exited, activeClientID: activeClientID, generation: 4)
        try wait("remote exited state observed") { remoteSession.remoteStatus?.state == .exited }
        controller.reload()
        try check(
            remoteTarget.context(in: project) == nil
                && (try !button("draft-focus").isEnabled && !button("draft-insert").isEnabled && !button("draft-send").isEnabled),
            "exited remote session invalidates target and disables Focus, Insert, and Send")

        // Host label mutation invalidates remote target identity.
        let renamedHost = try RemoteHost(id: remoteHost.id, name: "renamed-box", address: "fixture.invalid")
        try writeRemoteStatus(state: .connected, activeClientID: activeClientID, generation: 5)
        try remoteConnection.update(host: renamedHost)
        try check(remoteTarget.context(in: project) == nil, "remote host rename invalidates original remote target identity")

        // Local exited target disables Insert/Send.
        try selectTarget(localTarget)
        mount(localSession, window: window)
        if let ghostty = localSession.surface as? ZshellTerminalView {
            ghostty.performBindingAction("text:\\x03")
        } else {
            localSession.sendCommand("\u{03}")
        }
        try wait("local agent exits") { localTarget.process?.isAlive == false }
        controller.reload()
        try check(
            try !button("draft-focus").isEnabled && !button("draft-insert").isEnabled && !button("draft-send").isEnabled,
            "exited local target disables Focus, Insert, and Send")

        try testEditorDraftCommentAcrossWindows(root: root)

        print("Agent draft direct send \(backend): \(checks) checks passed")
    }

    private static func testEditorDraftCommentAcrossWindows(root: URL) throws {
        let controller = AgentContextDraftController.shared
        controller.close(restoreFocus: false)

        let manager1 = TerminalManager()
        manager1.projects.forEach { manager1.close($0) }
        let project1 = Project(fallbackName: "Draft Window 1", manager: manager1, createInitialSession: false)
        project1.customName = "Draft Window 1"
        project1.customDirectory = root.path
        manager1.projects.append(project1)
        manager1.selectedProjectID = project1.id

        let window1 = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 720, height: 420),
            styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        window1.identifier = .init("editor-draft-window-1")
        window1.isReleasedWhenClosed = false
        manager1.attach(to: window1)

        var manager2: TerminalManager?
        var window2: NSWindow?
        func closeManager2() {
            guard let secondManager = manager2 else { return }
            secondManager.windowClosed()
            window2?.contentView = nil
            window2?.close()
            manager2 = nil
            window2 = nil
        }

        let fileURL = root.appendingPathComponent("multi-window.swift")
        try "let value = 42\n".write(to: fileURL, atomically: true, encoding: .utf8)
        let file = FileTab(path: fileURL.path)
        defer {
            controller.close(restoreFocus: false)
            closeManager2()
            file.close()
            manager1.windowClosed()
            pump(0.05)
            window1.contentView = nil
            window1.close()
        }
        try wait("multi-window editor file loaded") {
            if case .text = file.content { return true }
            return false
        }

        let fileTab = PaneTab(content: .file(file))
        project1.append(fileTab)
        project1.selectedTabID = fileTab.id
        let editorController = SourceEditorController(
            file: file, font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            palette: .theme(dark: false), wrapLines: true, isFocused: false, onFocused: {}, onSplit: { _ in })
        guard let textView = editorController.scrollView.documentView as? FocusReportingTextView else {
            throw DirectSendFailure.failed("multi-window editor has no FocusReportingTextView")
        }
        file.editorView = editorController.scrollView
        window1.contentView = editorController.scrollView
        editorController.scrollView.frame = NSRect(origin: .zero, size: window1.contentLayoutRect.size)
        window1.makeKeyAndOrderFront(nil)
        window1.makeFirstResponder(textView)
        pump(0.1)

        func openCommentSheet() throws -> NSWindow {
            window1.makeKeyAndOrderFront(nil)
            window1.makeFirstResponder(textView)
            pump(0.05)
            try check(TerminalManager.activeWindowManager === manager1, "window1 resolves as active before opening comment sheet")
            let rightClick = NSEvent.mouseEvent(
                with: .rightMouseDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window1.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            let menu = textView.menu(for: rightClick)
            menu?.update()
            guard let item = menu?.items.first(where: { $0.identifier?.rawValue == "zshell-draft-selection-comment" }),
                let action = item.action
            else {
                throw DirectSendFailure.failed("zshell-draft-selection-comment menu item missing on window1")
            }
            _ = NSApp.sendAction(action, to: item.target, from: item)
            try wait("editor comment sheet attached on window1") { window1.attachedSheet != nil }
            return window1.attachedSheet!
        }

        func confirmSheet(_ sheet: NSWindow, note: String) throws {
            guard
                let input = descendants(sheet.contentView).first(where: { $0.identifier?.rawValue == "draft-comment-input" })
                    as? NSTextField,
                let confirm = descendants(sheet.contentView).first(where: { $0.identifier?.rawValue == "draft-comment-confirm" })
                    as? NSButton
            else {
                throw DirectSendFailure.failed("comment sheet controls missing on window1")
            }
            input.stringValue = note
            confirm.performClick(nil)
        }

        // Keep selection valid when another registered window becomes active while the sheet is open.
        textView.textSelection = NSRange(location: 0, length: 9)
        let activeSwitchSheet = try openCommentSheet()
        let secondManager = TerminalManager()
        secondManager.projects.forEach { secondManager.close($0) }
        let secondWindow = NSWindow(
            contentRect: NSRect(x: 40, y: 40, width: 640, height: 360),
            styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
        secondWindow.identifier = .init("editor-draft-window-2")
        secondWindow.isReleasedWhenClosed = false
        secondManager.attach(to: secondWindow)
        manager2 = secondManager
        window2 = secondWindow
        secondWindow.makeKeyAndOrderFront(nil)
        pump(0.05)
        try check(TerminalManager.activeWindowManager === secondManager, "window2 resolves as active while window1 sheet is open")

        let note = "Keep selection across windows"
        let expected = "Comment: \(note)\n\n\"multi-window.swift\":1\nlet value"
        try confirmSheet(activeSwitchSheet, note: note)
        try wait("window1 draft updated after window2 became active") {
            window1.attachedSheet == nil && project1.agentContextDraft.text.contains(expected)
        }
        try check(
            project1.agentContextDraft.sources.last?.kind == .selection,
            "multi-window editor comment preserves selection source kind")

        // Close window2 so window1 is active again for stale-state rejection checks.
        closeManager2()
        let savedDraft = project1.agentContextDraft.text

        // Changed selection must still be rejected.
        let selectionSheet = try openCommentSheet()
        textView.textSelection = NSRange(location: 4, length: 5)
        try confirmSheet(selectionSheet, note: "Changed selection")
        pump(0.1)
        try check(project1.agentContextDraft.text == savedDraft, "changed editor selection rejects draft comment confirmation")

        // Stale snapshot revision must still be rejected.
        textView.textSelection = NSRange(location: 0, length: 9)
        let revisionSheet = try openCommentSheet()
        textView.setTextSnapshot(textView.textSnapshot)
        try confirmSheet(revisionSheet, note: "Stale revision")
        pump(0.1)
        try check(project1.agentContextDraft.text == savedDraft, "stale editor snapshot revision rejects draft comment confirmation")

        // Hidden host window must still be rejected.
        let hiddenSheet = try openCommentSheet()
        window1.orderOut(nil)
        pump(0.05)
        try confirmSheet(hiddenSheet, note: "Hidden window")
        pump(0.1)
        try check(project1.agentContextDraft.text == savedDraft, "hidden host window rejects draft comment confirmation")

        // Removed project must still be rejected.
        let removedProjectSheet = try openCommentSheet()
        manager1.projects.removeAll { $0 === project1 }
        try confirmSheet(removedProjectSheet, note: "Removed project")
        pump(0.1)
        try check(project1.agentContextDraft.text == savedDraft, "removed project rejects draft comment confirmation")
    }

    private static func testDraftModel() throws {
        let draft = AgentContextDraft()
        let consoleSource = AgentContextDraft.Source(kind: .browserConsole, title: "Console", command: "https://localhost:3000")
        try check(consoleSource.label.hasPrefix("Browser Console · Console"), "browserConsole source kind preserved")
        try check(draft.append("let a = 1", comment: "  Check overflow  ", source: consoleSource), "append with comment")
        try check(draft.text == "Comment: Check overflow\n\nlet a = 1", "comment prefixed cleanly above excerpt")
        try check(draft.append("let b = 2", comment: "   \n\t ", source: consoleSource), "append with whitespace comment")
        try check(draft.text == "Comment: Check overflow\n\nlet a = 1\n\nlet b = 2", "whitespace comment omitted")
        try check(!draft.append("", comment: "Orphan comment", source: consoleSource), "empty text rejected even with comment")
        let nearLimit = String(repeating: "x", count: AgentContextDraft.maximumBytes - 10)
        let bounded = AgentContextDraft()
        try check(
            !bounded.append(nearLimit, comment: "1234567890", source: consoleSource) && bounded.text.isEmpty,
            "comment overhead enforces 256 KiB limit without truncation")
        let countLimit = AgentContextDraft()
        for _ in 0 ..< AgentContextDraft.maximumSources {
            _ = countLimit.append("x", comment: "n", source: consoleSource)
        }
        try check(
            !countLimit.append("y", comment: "n", source: consoleSource) && countLimit.sources.count == AgentContextDraft.maximumSources,
            "comment appends enforce 64-source limit")
    }

    private static func descendants(_ root: NSView?) -> [NSView] {
        guard let root else { return [] }
        return root.subviews.flatMap { [$0] + descendants($0) }
    }
    private static func mount(_ session: TerminalSession, window: NSWindow) {
        window.contentView = session.surface
        session.surface.frame = NSRect(origin: .zero, size: window.contentLayoutRect.size)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(session.surface)
        session.surface.setSurfaceVisible(true)
        pump(0.05)
    }
    private static func pump(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        while Date() < until { _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005)) }
    }
    private static func wait(_ label: String, until predicate: () -> Bool) throws {
        let until = Date().addingTimeInterval(8)
        while !predicate(), Date() < until { pump(0.01) }
        try check(predicate(), label)
    }
    private static func check(_ condition: Bool, _ label: String) throws {
        guard condition else { throw DirectSendFailure.failed("\(backend): \(label)") }
        checks += 1
        print("PASS: \(backend) \(label)")
    }
    private static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    private static let agentFixture = """
        import json, os, select, signal, sys, tty
        from pathlib import Path
        signal.signal(signal.SIGTTOU, signal.SIG_IGN)
        if os.getpid() != os.getpgrp(): os.setpgid(0, 0)
        os.tcsetpgrp(0, os.getpgrp())
        tty.setraw(0)
        output = Path(sys.argv[1])
        received = bytearray()
        def save(): output.write_text(json.dumps({'bytes': list(received)}))
        save()
        sys.stdout.write('CLAUDE_FIXTURE_READY\\r\\n'); sys.stdout.flush()
        while True:
            if not select.select([0], [], [], 0.05)[0]: continue
            data = os.read(0, 4096)
            if not data or b'\\x03' in data: break
            received.extend(data)
            save()
            sys.stdout.write('INPUT_RECEIVED\\r\\n'); sys.stdout.flush()
        """
}
