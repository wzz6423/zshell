import AppKit
import SwiftUI
@testable import zshell

private final class ReplyPaletteApplication: NSApplication {
    weak var fixture: NSWindow?
    override var isActive: Bool { true }
    override var keyWindow: NSWindow? { fixture }
}

@main
@MainActor
struct AgentPaletteDirectReplyTests {
    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        let home = URL(fileURLWithPath: CommandLine.arguments[2]).standardizedFileURL
        precondition(FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path == home.path)
        QuickTerminalOffscreen.install()
        let app = ReplyPaletteApplication.shared as! ReplyPaletteApplication
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
            MainActor.assumeIsolated {
                run(app, home: home)
                exit(0)
            }
        }
        app.run()
    }

    private static func run(_ app: ReplyPaletteApplication, home: URL) {
        let backend = TerminalBackend(rawValue: CommandLine.arguments[1])!
        let settings = AppSettings.shared
        settings.language = .english
        AppLocalization.apply(.english)
        settings.terminalBackend = backend
        settings.focusFollowsMouse = false
        settings.preserveTerminalSessions = false
        settings.terminalStartupProgram = "/bin/cat"
        settings.setCommandEnabled(true, for: .agentPalette)
        settings.setCommandEnabled(true, for: .agentDirectReply)

        let manager = TerminalManager()
        precondition(manager.projects.count == 1 && manager.selectedProject?.tabs.count == 1)
        let window = NSWindow(
            contentRect: NSRect(x: -100000, y: -100000, width: 1100, height: 760),
            styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        app.fixture = window
        manager.attach(to: window)
        window.contentView = NSHostingView(
            rootView: ContentView(manager: manager).environment(\.locale, AppLocalization.current.locale))
        window.orderFront(nil)
        defer {
            TerminalManager.prepareForApplicationQuit(endAll: true)
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown", timeout: 0.5)
            window.orderOut(nil)
        }

        let localLog = home.appendingPathComponent("local-input.log")
        let remoteLog = home.appendingPathComponent("remote-input.log")
        let localReady = home.appendingPathComponent("local-ready")
        let remoteReady = home.appendingPathComponent("remote-ready")
        try! Data().write(to: localLog)
        try! Data().write(to: remoteLog)

        let captureScript = #"""
            stty -echo -icanon raw min 1 time 0 2>/dev/null || true
            printf '%s\r\n\r\n%s\r\n%s\r\n%s\r\n%s\r\n   \r\n' "$1" "$2" "$3" "$4" "$5"
            touch "$6"
            exec /bin/cat >> "$7"
            """#

        let localProject = manager.selectedProject!
        localProject.customName = "LocalProj"
        let initialSession = localProject.selectedSession!
        let localSession = localProject.newSession(
            commandArguments: [
                "/bin/sh", "-c", captureScript, "_",
                "L1: boot complete",
                "L2: running suite",
                "L3: 42 passed",
                "L4: waiting on choice",
                "L5: Deploy now?",
                localReady.path,
                localLog.path,
            ],
            usesConfiguredStartupCommand: false,
            usesConfiguredInitializationCommand: false
        )!
        localProject.closePane(.session(initialSession))
        localProject.selectedTab?.customName = "BuildTab"

        let endpoint = try! SSHEndpoint(host: "devbox.example")
        let remoteProject = Project(
            fallbackName: "RemoteProj",
            manager: manager,
            location: .ssh(endpoint: endpoint, remoteDirectory: "/srv/app"),
            createInitialSession: false
        )
        remoteProject.customName = "RemoteProj"
        manager.projects.append(remoteProject)
        let remoteSession = TerminalSession(
            commandArguments: [
                "/bin/sh", "-c", captureScript, "_",
                "R1: remote up",
                "R2: ssh connected",
                "R3: diff clean",
                "R4: need confirm",
                "R5: Restart service?",
                remoteReady.path,
                remoteLog.path,
            ],
            remotePasteTarget: .ssh(endpoint: endpoint, authentication: .agent, credentialID: nil),
            usesConfiguredStartupCommand: false,
            usesConfiguredInitializationCommand: false
        )
        let remoteTab = PaneTab(content: .session(remoteSession))
        remoteTab.customName = "DeployTab"
        remoteProject.adoptTransferredTab(remoteTab, manager: manager)

        for session in [localSession, remoteSession] {
            AgentAutomationMonitor.shared.unregister(session)
        }

        let ready = waitUntil(8) {
            FileManager.default.fileExists(atPath: localReady.path)
                && FileManager.default.fileExists(atPath: remoteReady.path)
                && (localSession.surface.readVisibleText(maxLines: 80, maxColumns: 120) ?? "").contains("L5: Deploy now?")
                && (remoteSession.surface.readVisibleText(maxLines: 80, maxColumns: 120) ?? "").contains("R5: Restart service?")
        }
        precondition(
            ready,
            "Fixtures did not become ready (localReady=\(FileManager.default.fileExists(atPath: localReady.path)), remoteReady=\(FileManager.default.fileExists(atPath: remoteReady.path)), local=\(String(describing: localSession.surface.readVisibleText(maxLines: 80, maxColumns: 120))), remote=\(String(describing: remoteSession.surface.readVisibleText(maxLines: 80, maxColumns: 120))))"
        )

        localSession.updateAutomationAgentStatus(
            alias: "LocalAgent", kind: .codex, phase: .blocked,
            authority: .command, reason: "Confirm deploy", processID: nil, unseen: false)
        remoteSession.updateAutomationAgentStatus(
            alias: "RemoteAgent", kind: .claude, phase: .done,
            authority: .command, reason: "Ready to restart", processID: nil, unseen: true)
        settle()

        func allViews(_ root: NSView) -> [NSView] { [root] + root.subviews.flatMap(allViews) }
        func findView<T: NSView>(_ id: String, as type: T.Type = T.self) -> T? {
            allViews(window.contentView!.superview!).compactMap { $0 as? T }.first {
                $0.accessibilityIdentifier() == id
            }
        }
        func keyEvent(keyCode: UInt16, modifiers: NSEvent.ModifierFlags, characters: String) -> NSEvent {
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: characters, charactersIgnoringModifiers: characters,
                isARepeat: false, keyCode: keyCode)!
        }
        func readLog(_ url: URL) -> String {
            let data = (try? Data(contentsOf: url)) ?? Data()
            return String(decoding: data, as: UTF8.self)
                .replacingOccurrences(of: "\u{1b}[200~", with: "")
                .replacingOccurrences(of: "\u{1b}[201~", with: "")
        }

        // Open Agent Palette with direct reply enabled.
        manager.toggleAgentPalette()
        settle()
        guard let dock = findView("agent-palette-reply-dock", as: NSView.self),
            let scopeLabel = findView("agent-palette-target-scope", as: NSTextField.self),
            let phaseLabel = findView("agent-palette-phase-label", as: NSTextField.self),
            let readOnlyBadge = findView("agent-palette-readonly-badge", as: NSView.self),
            let preview = findView("agent-palette-output-preview", as: NSTextView.self),
            let replyInput = findView("agent-palette-reply-input", as: NSTextView.self),
            let feedback = findView("agent-palette-feedback", as: NSTextField.self),
            let jumpButton = findView("agent-palette-jump-button", as: NSButton.self),
            let insertButton = findView("agent-palette-insert-button", as: NSButton.self),
            let sendButton = findView("agent-palette-send-button", as: NSButton.self)
        else {
            fatalError("Direct reply dock controls were not mounted")
        }
        let panel = dock.superview!
        let table = allViews(panel).compactMap { $0 as? NSTableView }.first!
        let searchField = allViews(panel).compactMap { $0 as? NSSearchField }.first!
        panel.layoutSubtreeIfNeeded()
        precondition(!dock.isHidden, "Reply dock should be visible when agentDirectReply is enabled")
        precondition(
            abs(panel.frame.width - 580) < 1 && abs(panel.frame.height - 500) < 1,
            "Expected expanded panel 580x500, got \(panel.frame.size)")
        precondition(table.selectedRow == 0, "Blocked LocalAgent should sort first")

        // Verify local target scope, phase badge, non-editable preview, and blank-line stripping.
        precondition(
            scopeLabel.stringValue == "LocalAgent · LocalProj · BuildTab · Local",
            "Unexpected local scope header: \(scopeLabel.stringValue)")
        precondition(phaseLabel.stringValue == "Blocked", "Unexpected local phase label: \(phaseLabel.stringValue)")
        precondition(readOnlyBadge.isHidden, "Writable session should not display Read Only badge")
        precondition(!preview.isEditable, "Output preview must be non-editable")
        precondition(
            preview.string.contains("L5: Deploy now?")
                && !preview.string.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces).isEmpty }),
            "Unexpected preview content: \(repr(preview.string))")
        precondition(!insertButton.isEnabled && !sendButton.isEnabled, "Buttons should start disabled with empty reply")

        // Verify per-session draft preservation across row switches.
        precondition(window.makeFirstResponder(replyInput))
        replyInput.insertText("local draft one", replacementRange: NSRange(location: 0, length: 0))
        settle()
        precondition(insertButton.isEnabled && sendButton.isEnabled, "Buttons should enable once reply has text")

        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        settle()
        precondition(
            scopeLabel.stringValue == "RemoteAgent · RemoteProj · DeployTab · Remote (devbox.example)",
            "Unexpected remote scope header: \(scopeLabel.stringValue)")
        precondition(phaseLabel.stringValue == "Done", "Unexpected remote phase label: \(phaseLabel.stringValue)")
        precondition(preview.string.contains("R5: Restart service?"), "Remote preview missing expected output: \(preview.string)")
        precondition(replyInput.string.isEmpty, "Switching to remote agent leaked local draft")
        replyInput.insertText("remote draft", replacementRange: NSRange(location: 0, length: 0))
        settle()

        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        settle()
        precondition(replyInput.string == "local draft one", "Switching back lost local draft: \(replyInput.string)")

        // Escape in reply editor returns focus to searchField without dismissing palette or losing draft.
        precondition(window.makeFirstResponder(replyInput))
        replyInput.keyDown(with: keyEvent(keyCode: 53, modifiers: [], characters: "\u{1b}"))
        settle()
        precondition(manager.isWorkspacePaletteVisible, "Escape in reply editor dismissed the palette")
        precondition(searchField.currentEditor() === window.firstResponder, "Escape in reply editor did not return focus to search field")
        precondition(replyInput.string == "local draft one", "Escape in reply editor cleared the draft")

        // Insert (⌥↩) writes WITHOUT newline/Return.
        precondition(window.makeFirstResponder(replyInput))
        replyInput.keyDown(with: keyEvent(keyCode: 36, modifiers: [.option], characters: "\r"))
        let inserted = waitUntil(4) { readLog(localLog).contains("local draft one") }
        precondition(inserted, "Insert did not deliver reply text (got \(repr(readLog(localLog))))")
        let afterInsert = readLog(localLog)
        precondition(
            !afterInsert.contains("\r") && !afterInsert.contains("\n"),
            "Insert unexpectedly submitted Return: \(repr(afterInsert))")
        precondition(replyInput.string.isEmpty, "Insert should clear the delivered draft")
        precondition(feedback.stringValue == "Inserted into LocalAgent", "Unexpected insert feedback: \(feedback.stringValue)")
        precondition(manager.isWorkspacePaletteVisible, "Insert must keep the palette open")

        // Send Reply (⌘↩) writes text AND submits Return, clears draft, shows confirmation, keeps palette open.
        replyInput.insertText("proceed now", replacementRange: NSRange(location: 0, length: 0))
        settle()
        replyInput.keyDown(with: keyEvent(keyCode: 36, modifiers: [.command], characters: "\r"))
        let sentLocal = waitUntil(4) { readLog(localLog).contains("proceed now\r") }
        precondition(sentLocal, "Send Reply did not submit text + CR (got \(repr(readLog(localLog))))")
        precondition(replyInput.string.isEmpty, "Send Reply did not clear draft")
        precondition(feedback.stringValue == "Sent to LocalAgent", "Unexpected send feedback: \(feedback.stringValue)")
        precondition(manager.isWorkspacePaletteVisible, "Send Reply must keep the palette open")

        // Remote-tagged session Send Reply via button click works identically and preserves remote draft.
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        settle()
        precondition(replyInput.string == "remote draft", "Remote draft was lost: \(replyInput.string)")
        sendButton.performClick(nil)
        let sentRemote = waitUntil(4) { readLog(remoteLog).contains("remote draft\r") }
        precondition(sentRemote, "Remote Send Reply did not submit text + CR (got \(repr(readLog(remoteLog))))")
        precondition(feedback.stringValue == "Sent to RemoteAgent", "Unexpected remote feedback: \(feedback.stringValue)")
        precondition(manager.isWorkspacePaletteVisible, "Remote Send Reply must keep the palette open")

        // Live AppLocalization.didChange refreshes buttons, placeholders, badges, and scope header.
        AppLocalization.apply(.simplifiedChinese)
        settle()
        precondition(jumpButton.title == "跳转", "Jump button did not localize: \(jumpButton.title)")
        precondition(insertButton.title == "插入", "Insert button did not localize: \(insertButton.title)")
        precondition(sendButton.title == "发送回复", "Send Reply button did not localize: \(sendButton.title)")
        precondition(
            scopeLabel.stringValue == "RemoteAgent · RemoteProj · DeployTab · 远程（devbox.example）",
            "Remote scope header did not localize: \(scopeLabel.stringValue)")
        precondition(phaseLabel.stringValue == "已完成", "Phase badge did not localize: \(phaseLabel.stringValue)")
        precondition(feedback.stringValue == "已发送给 RemoteAgent", "Visible feedback did not localize: \(feedback.stringValue)")
        precondition(
            replyInput.accessibilityPlaceholderValue() == "回复所选 Agent",
            "Reply placeholder did not localize: \(String(describing: replyInput.accessibilityPlaceholderValue()))")
        AppLocalization.apply(.english)
        settle()
        precondition(sendButton.title == "Send Reply", "Send Reply did not restore English")

        // Read-only refusal.
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        settle()
        replyInput.insertText("should block ro", replacementRange: NSRange(location: 0, length: 0))
        settle()
        let beforeRO = readLog(localLog)
        localSession.surface.isReadOnly = true
        settle()
        precondition(!readOnlyBadge.isHidden, "Read Only badge should be visible when session is read-only")
        precondition(!insertButton.isEnabled && !sendButton.isEnabled, "Buttons must be disabled when session is read-only")
        replyInput.keyDown(with: keyEvent(keyCode: 36, modifiers: [.command], characters: "\r"))
        settle()
        precondition(feedback.stringValue == "This session is read-only.", "Unexpected read-only error: \(feedback.stringValue)")
        precondition(readLog(localLog) == beforeRO, "Read-only session accepted direct reply input")
        localSession.surface.isReadOnly = false
        settle()
        precondition(readOnlyBadge.isHidden && sendButton.isEnabled, "Clearing read-only did not re-enable Send Reply")

        // Exited / missing session refusal must not retarget another session.
        let beforeExitLocal = readLog(localLog)
        let beforeExitRemote = readLog(remoteLog)
        localSession.hasExited = true
        replyInput.keyDown(with: keyEvent(keyCode: 36, modifiers: [.command], characters: "\r"))
        precondition(
            feedback.stringValue == "Agent session is no longer running.",
            "Expected exited-session error, got \(feedback.stringValue)")
        settle()
        precondition(readLog(localLog) == beforeExitLocal, "Exited session received reply bytes")
        precondition(readLog(remoteLog) == beforeExitRemote, "Exited session silently retargeted another session")
        localSession.hasExited = false
        settle()

        // Exited foreground recognized agent (`codex`) inside a live shell (simulating monitor lag
        // where agentStatus remains non-nil after the parent shell reclaims the foreground TTY).
        manager.toggleAgentPalette()
        settle()
        let codexLink = home.appendingPathComponent("tmp/codex")
        try? FileManager.default.removeItem(at: codexLink)
        try! FileManager.default.createSymbolicLink(atPath: codexLink.path, withDestinationPath: "/bin/cat")
        let codexReady = home.appendingPathComponent("codex-ready")
        let codexLog = home.appendingPathComponent("codex-input.log")
        let codexFallbackLog = home.appendingPathComponent("codex-fallback.log")
        try! Data().write(to: codexLog)
        try! Data().write(to: codexFallbackLog)
        let codexScript = #"""
            stty -echo -icanon raw min 1 time 0 2>/dev/null || true
            printf 'FG1: codex starting\r\nFG2: ready for reply\r\n'
            touch "$2"
            "$1" >> "$3"
            exec /bin/cat >> "$4"
            """#
        let codexSession = localProject.newSession(
            commandArguments: [
                "/bin/zsh", "-f", "-i", "-c", codexScript, "_",
                codexLink.path, codexReady.path, codexLog.path, codexFallbackLog.path,
            ],
            usesConfiguredStartupCommand: false,
            usesConfiguredInitializationCommand: false
        )!
        AgentAutomationMonitor.shared.unregister(codexSession)
        precondition(
            waitUntil(8) {
                FileManager.default.fileExists(atPath: codexReady.path)
                    && codexSession.isAutomationAgentRunning(kind: .codex)
                    && (codexSession.surface.foregroundPid ?? 0) > 1
            },
            "Foreground codex fixture did not become active (ready=\(FileManager.default.fileExists(atPath: codexReady.path)), fg=\(String(describing: codexSession.surface.foregroundPid)), running=\(codexSession.isAutomationAgentRunning(kind: .codex)))"
        )
        let codexPID = codexSession.surface.foregroundPid!
        codexSession.updateAutomationAgentStatus(
            alias: "CodexLive", kind: .codex, phase: .blocked,
            authority: .command, reason: "Confirm deploy", processID: codexPID, unseen: false)

        manager.toggleAgentPalette()
        settle()
        func selectRow(matching prefix: String) {
            for row in 0 ..< table.numberOfRows {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                settle()
                if scopeLabel.stringValue.hasPrefix(prefix) { return }
            }
            fatalError("Could not find agent row matching \(prefix)")
        }
        selectRow(matching: "CodexLive ·")
        precondition(window.makeFirstResponder(replyInput))
        replyInput.insertText("stale codex draft", replacementRange: NSRange(location: 0, length: 0))
        settle()
        precondition(insertButton.isEnabled && sendButton.isEnabled, "Live foreground codex PID should enable reply buttons")
        let beforeCodexExit = readLog(codexLog)
        let beforeCodexFallback = readLog(codexFallbackLog)
        precondition(kill(codexPID, SIGTERM) == 0, "Could not terminate foreground codex PID \(codexPID)")
        precondition(
            waitUntil(4) {
                ZshellAgentProcessIdentity(pid: codexPID) == nil
                    && codexSession.surface.foregroundPid != codexPID
            },
            "Foreground codex PID \(codexPID) stayed active after SIGTERM")
        precondition(!codexSession.hasExited && codexSession.agentStatus != nil, "Shell should remain live with stale agentStatus")
        replyInput.keyDown(with: keyEvent(keyCode: 36, modifiers: [.command], characters: "\r"))
        precondition(
            feedback.stringValue == "Agent session is no longer running.",
            "Expected exited-agent error for terminated codex PID, got \(feedback.stringValue)")
        precondition(!insertButton.isEnabled && !sendButton.isEnabled, "Terminated codex PID should disable reply buttons")
        precondition(replyInput.string == "stale codex draft", "Terminated codex rejection cleared the draft: \(replyInput.string)")
        settle()
        precondition(readLog(codexLog) == beforeCodexExit, "Terminated codex received reply bytes")
        precondition(readLog(codexFallbackLog) == beforeCodexFallback, "Parent shell received reply bytes after codex exit")

        // Alive codex process that does not own the session's foreground TTY (e.g. backgrounded)
        // must also be rejected without clearing the draft.
        manager.toggleAgentPalette()
        settle()
        let bgCodex = Process()
        let bgInput = Pipe()
        bgCodex.executableURL = codexLink
        bgCodex.standardInput = bgInput
        bgCodex.standardOutput = FileHandle.nullDevice
        try! bgCodex.run()
        defer {
            try? bgInput.fileHandleForWriting.close()
            if bgCodex.isRunning {
                bgCodex.terminate()
                bgCodex.waitUntilExit()
            }
        }
        let bgPID = bgCodex.processIdentifier
        precondition(waitUntil(2) { ZshellAgentProcessIdentity(pid: bgPID)?.isAlive == true }, "Background codex did not start")
        localSession.updateAutomationAgentStatus(
            alias: "LocalAgent", kind: .codex, phase: .blocked,
            authority: .command, reason: "Backgrounded", processID: bgPID, unseen: false)
        manager.toggleAgentPalette()
        settle()
        selectRow(matching: "LocalAgent ·")
        precondition(
            feedback.stringValue == "Agent session is no longer running.",
            "Expected exited-agent error for non-foreground codex PID, got \(feedback.stringValue)")
        precondition(!insertButton.isEnabled && !sendButton.isEnabled, "Non-foreground codex PID must disable reply buttons")
        precondition(window.makeFirstResponder(replyInput))
        replyInput.insertText("backgrounded draft", replacementRange: NSRange(location: 0, length: 0))
        settle()
        precondition(
            !insertButton.isEnabled && !sendButton.isEnabled,
            "Non-foreground codex PID must keep reply buttons disabled with draft text")
        let beforeBG = readLog(localLog)
        replyInput.keyDown(with: keyEvent(keyCode: 36, modifiers: [.command], characters: "\r"))
        precondition(
            feedback.stringValue == "Agent session is no longer running.",
            "Expected exited-agent error on Send for non-foreground codex PID, got \(feedback.stringValue)")
        precondition(replyInput.string == "backgrounded draft", "Non-foreground codex rejection cleared draft: \(replyInput.string)")
        settle()
        precondition(readLog(localLog) == beforeBG, "Non-foreground codex session received reply bytes")
        try? bgInput.fileHandleForWriting.close()
        bgCodex.terminate()
        bgCodex.waitUntilExit()

        // Swapped recognitionID inside the same session must reject without clearing the draft.
        manager.toggleAgentPalette()
        settle()
        localSession.updateAutomationAgentStatus(
            alias: "LocalAgent", kind: .codex, phase: .blocked,
            authority: .command, reason: "Confirm deploy", processID: nil, unseen: false,
            recognitionID: "rule-a")
        manager.toggleAgentPalette()
        settle()
        selectRow(matching: "LocalAgent ·")
        precondition(window.makeFirstResponder(replyInput))
        replyInput.insertText("swapped id draft", replacementRange: NSRange(location: 0, length: 0))
        settle()
        precondition(sendButton.isEnabled, "Matching recognitionID should enable Send Reply")
        let beforeSwap = readLog(localLog)
        localSession.updateAutomationAgentStatus(
            alias: "LocalAgent", kind: .codex, phase: .blocked,
            authority: .command, reason: "Confirm deploy", processID: nil, unseen: false,
            recognitionID: "rule-b")
        replyInput.keyDown(with: keyEvent(keyCode: 36, modifiers: [.command], characters: "\r"))
        precondition(
            feedback.stringValue == "Agent session is no longer running.",
            "Expected exited-agent error for swapped recognitionID, got \(feedback.stringValue)")
        precondition(!insertButton.isEnabled && !sendButton.isEnabled, "Swapped recognitionID should disable reply buttons")
        precondition(replyInput.string == "swapped id draft", "Swapped recognitionID rejection cleared draft: \(replyInput.string)")
        settle()
        precondition(readLog(localLog) == beforeSwap, "Swapped recognitionID agent received reply bytes")
        localSession.updateAutomationAgentStatus(
            alias: "LocalAgent", kind: .codex, phase: .blocked,
            authority: .command, reason: "Confirm deploy", processID: nil, unseen: false,
            recognitionID: nil)
        codexSession.clearAutomationAgentStatus()
        localProject.closePane(.session(codexSession))

        // Remote .unavailable and .connecting refusal must disable buttons, preserve draft, and write zero bytes.
        manager.toggleAgentPalette()
        settle()
        let unavailableLog = home.appendingPathComponent("unavailable-input.log")
        let connectingLog = home.appendingPathComponent("connecting-input.log")
        let unavailableReady = home.appendingPathComponent("unavailable-ready")
        let connectingReady = home.appendingPathComponent("connecting-ready")
        try! Data().write(to: unavailableLog)
        try! Data().write(to: connectingLog)

        let previousProjectID = manager.selectedProjectID
        manager.selectedProjectID = remoteProject.id

        let unavailableSession = TerminalSession(
            commandArguments: [
                "/bin/sh", "-c", captureScript, "_",
                "U1: remote", "U2: stale", "U3: host", "U4: gone", "U5: Retry?",
                unavailableReady.path, unavailableLog.path,
            ],
            remotePasteTarget: .unavailable,
            usesConfiguredStartupCommand: false,
            usesConfiguredInitializationCommand: false
        )
        let unavailableTab = PaneTab(content: .session(unavailableSession))
        unavailableTab.customName = "UnavailableTab"
        remoteProject.adoptTransferredTab(unavailableTab, manager: manager)
        AgentAutomationMonitor.shared.unregister(unavailableSession)
        // libghostty spawns each surface's shell only after TerminalHostView attaches
        // the selected tab to a window, so wait for each tab while it is active.
        precondition(
            waitUntil(8) { FileManager.default.fileExists(atPath: unavailableReady.path) },
            "Unavailable remote fixture did not become ready")

        let connectingConnection = try! RemoteSessionConnection(
            host: try! RemoteHost(name: "connecting-box", address: "fixture.invalid"),
            directory: home.path,
            sessionID: UUID(),
            createIfMissing: false,
            command: nil,
            launchSettings: .init()
        )
        let connectingSession = TerminalSession(
            initialDirectory: home.path,
            commandArguments: [
                "/bin/sh", "-c", captureScript, "_",
                "C1: relay", "C2: starting", "C3: ssh", "C4: pending", "C5: Continue?",
                connectingReady.path, connectingLog.path,
            ],
            allowsPersistence: false,
            remoteConnection: connectingConnection,
            usesConfiguredStartupCommand: false,
            usesConfiguredInitializationCommand: false
        )
        let connectingTab = PaneTab(content: .session(connectingSession))
        connectingTab.customName = "ConnectingTab"
        remoteProject.adoptTransferredTab(connectingTab, manager: manager)
        precondition(
            waitUntil(8) { FileManager.default.fileExists(atPath: connectingReady.path) },
            "Connecting remote fixture did not become ready")

        manager.selectedProjectID = previousProjectID
        settle()
        unavailableSession.updateAutomationAgentStatus(
            alias: "UnavailableAgent", kind: .claude, phase: .blocked,
            authority: .command, reason: "Remote host unavailable", processID: nil, unseen: false)
        connectingSession.updateAutomationAgentStatus(
            alias: "ConnectingAgent", kind: .codex, phase: .blocked,
            authority: .command, reason: "Relay connecting", processID: nil, unseen: false)
        precondition(
            (connectingSession.remoteStatus ?? connectingConnection.status).state == .connecting,
            "Expected connecting relay state, got \((connectingSession.remoteStatus ?? connectingConnection.status).state)")

        manager.toggleAgentPalette()
        settle()
        func selectAgent(named prefix: String) {
            for row in 0 ..< table.numberOfRows {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                settle()
                if scopeLabel.stringValue.hasPrefix(prefix) { return }
            }
            fatalError("Could not find agent row matching \(prefix)")
        }

        for (agentAlias, draft, logURL) in [
            ("UnavailableAgent", "unavailable draft", unavailableLog),
            ("ConnectingAgent", "connecting draft", connectingLog),
        ] {
            selectAgent(named: "\(agentAlias) ·")
            precondition(
                feedback.stringValue == "Remote session is unavailable.",
                "Expected remote unavailable feedback for \(agentAlias), got \(feedback.stringValue)")
            precondition(!insertButton.isEnabled && !sendButton.isEnabled, "\(agentAlias) buttons must start disabled")
            precondition(window.makeFirstResponder(replyInput))
            replyInput.insertText(draft, replacementRange: NSRange(location: 0, length: 0))
            settle()
            precondition(replyInput.string == draft, "Typing draft into \(agentAlias) failed")
            precondition(
                !insertButton.isEnabled && !sendButton.isEnabled,
                "\(agentAlias) buttons must remain disabled with draft text")
            precondition(
                feedback.stringValue == "Remote session is unavailable.",
                "Expected remote unavailable feedback after typing for \(agentAlias), got \(feedback.stringValue)")
            replyInput.keyDown(with: keyEvent(keyCode: 36, modifiers: [.command], characters: "\r"))
            precondition(
                feedback.stringValue == "Remote session is unavailable.",
                "Expected remote unavailable feedback after Send for \(agentAlias), got \(feedback.stringValue)")
            precondition(replyInput.string == draft, "\(agentAlias) rejection cleared draft: \(replyInput.string)")
            settle()
            precondition(readLog(logURL).isEmpty, "\(agentAlias) received reply bytes: \(repr(readLog(logURL)))")
        }

        // Disabling .agentDirectReply hides the dock and shrinks panel back to compact 560x374.
        settings.setCommandEnabled(false, for: .agentDirectReply)
        settle()
        panel.layoutSubtreeIfNeeded()
        precondition(dock.isHidden, "Reply dock must hide when agentDirectReply is disabled")
        precondition(
            abs(panel.frame.width - 560) < 1 && abs(panel.frame.height - 374) < 1,
            "Expected compact panel 560x374 when disabled, got \(panel.frame.size)")
        settings.setCommandEnabled(true, for: .agentDirectReply)
        settle()
        panel.layoutSubtreeIfNeeded()
        precondition(!dock.isHidden && abs(panel.frame.width - 580) < 1 && abs(panel.frame.height - 500) < 1)

        // Closing palette clears drafts so reopening starts clean.
        manager.toggleAgentPalette()
        settle()
        manager.toggleAgentPalette()
        settle()
        precondition(replyInput.string.isEmpty, "Reopening palette retained old draft")

        print(
            "PASS \(backend.rawValue): preview, local+remote scope, drafts, escape, insert, send, localization, read-only, exited/dead-pid/recognitionID guards, remote unavailable+connecting guards, setting toggle"
        )
    }

    private static func repr(_ text: String) -> String {
        String(reflecting: text)
    }

    private static func settle() {
        let end = Date().addingTimeInterval(0.2)
        while Date() < end {
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    private static func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() >= deadline { return false }
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        return true
    }
}
