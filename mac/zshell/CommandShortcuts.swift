//
//  CommandShortcuts.swift
//  zshell
//

import AppKit
import Carbon.HIToolbox

/// A recorded in-app command shortcut: the key character plus the modifier
/// flags it was pressed with. The character is normalized to lowercase so a
/// shifted letter (⇧⌘A types "A") matches the same chord as its unshifted
/// form, the way menu key equivalents are written.
struct CommandShortcut: Equatable {
    static let unbound = CommandShortcut(character: "\0", modifiers: [])
    /// Modifier-only chords are meaningless for menus, and shift alone just
    /// types text, so a recording needs command, option, or control.
    static let allowedModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift]
    static let requiredModifiers: NSEvent.ModifierFlags = [.command, .option, .control]

    let character: Character
    let modifiers: NSEvent.ModifierFlags

    init(character: Character, modifiers: NSEvent.ModifierFlags) {
        self.character = Self.normalized(character)
        self.modifiers = modifiers.intersection(Self.allowedModifiers)
    }

    init?(event: NSEvent) {
        var modifiers: NSEvent.ModifierFlags = []
        if event.modifierFlags.contains(.command) { modifiers.insert(.command) }
        if event.modifierFlags.contains(.option) { modifiers.insert(.option) }
        if event.modifierFlags.contains(.control) { modifiers.insert(.control) }
        if event.modifierFlags.contains(.shift) { modifiers.insert(.shift) }
        let eventCharacters = event.keyCode == UInt16(kVK_Tab) ? "\t" : event.charactersIgnoringModifiers
        guard
            let characters = eventCharacters,
            characters.count == 1,
            let character = characters.first,
            Self.isRecordable(character),
            Self.isValid(character: character, modifiers: modifiers)
        else { return nil }
        self.character = Self.normalized(character)
        self.modifiers = modifiers.intersection(Self.allowedModifiers)
    }

    /// Persists as `u<hex>:<modifiers>` — for example `u74:cmd` or
    /// `u67:cmd+shift` — so any recordable character survives the round trip
    /// through `config.toml` without string escaping.
    init?(persistedValue: String?) {
        guard let persistedValue else { return nil }
        let components = persistedValue.split(separator: ":", omittingEmptySubsequences: false)
        guard components.count == 2, components[0].hasPrefix("u"),
            let code = UInt32(components[0].dropFirst(), radix: 16),
            let scalar = Unicode.Scalar(code),
            Self.isRecordable(Character(String(scalar)))
        else { return nil }
        var modifiers: NSEvent.ModifierFlags = []
        for part in components[1].split(separator: "+") {
            switch part {
            case "cmd": modifiers.insert(.command)
            case "opt": modifiers.insert(.option)
            case "ctrl": modifiers.insert(.control)
            case "shift": modifiers.insert(.shift)
            default: return nil
            }
        }
        guard Self.isValid(character: Character(String(scalar)), modifiers: modifiers) else { return nil }
        self.character = Self.normalized(Character(String(scalar)))
        self.modifiers = modifiers.intersection(Self.allowedModifiers)
    }

    var persistedValue: String {
        let code = character.unicodeScalars.first?.value ?? 0
        var parts: [String] = []
        if modifiers.contains(.command) { parts.append("cmd") }
        if modifiers.contains(.option) { parts.append("opt") }
        if modifiers.contains(.control) { parts.append("ctrl") }
        if modifiers.contains(.shift) { parts.append("shift") }
        return "u\(String(code, radix: 16)):\(parts.joined(separator: "+"))"
    }

    var displayString: String {
        guard self != .unbound else { return "" }
        var result = ""
        if modifiers.contains(.control) { result += "⌃" }
        if modifiers.contains(.option) { result += "⌥" }
        if modifiers.contains(.shift) { result += "⇧" }
        if modifiers.contains(.command) { result += "⌘" }
        return result + Self.keyLabel(for: character)
    }

    func matches(_ event: NSEvent) -> Bool {
        event.type == .keyDown && CommandShortcut(event: event) == self
    }

    var isValid: Bool { Self.isRecordable(character) && Self.isValid(character: character, modifiers: modifiers) }

    /// This chord in the Carbon flag encoding `QuickTerminalShortcut` and the
    /// hotkey registration API use, so Settings can tell when a recording
    /// would shadow the Quick Terminal's global hotkey.
    var carbonModifiers: UInt32 {
        var result: UInt32 = 0
        if modifiers.contains(.command) { result |= UInt32(cmdKey) }
        if modifiers.contains(.option) { result |= UInt32(optionKey) }
        if modifiers.contains(.control) { result |= UInt32(controlKey) }
        if modifiers.contains(.shift) { result |= UInt32(shiftKey) }
        return result
    }

    /// ANSI key code for the characters the remappable defaults use. Key
    /// codes can't be derived for every character, so `nil` just means the
    /// Quick Terminal overlap check doesn't apply.
    var ansiKeyCode: UInt16? {
        let special: [Character: UInt16] = [
            "\r": 36, "\t": 48, " ": 49, "\u{7f}": 51, "\u{1b}": 53,
            "\u{f700}": 126, "\u{f701}": 125, "\u{f702}": 123, "\u{f703}": 124,
            "\u{f727}": 117, "\u{f729}": 115, "\u{f72b}": 119, "\u{f72c}": 116, "\u{f72d}": 121,
        ]
        if let code = special[character] { return code }
        if let scalar = character.unicodeScalars.first, (0xf704 ... 0xf717).contains(scalar.value) {
            let codes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
            return codes[Int(scalar.value - 0xf704)]
        }
        return QuickTerminalShortcut.keyCode(for: character).map(UInt16.init)
    }

    /// Menus can't carry bare whitespace, and function keys arrive as
    /// private-use characters SwiftUI can't display.
    private static func isRecordable(_ character: Character) -> Bool {
        guard
            character.unicodeScalars.count == 1,
            let scalar = character.unicodeScalars.first,
            scalar.value >= 0x20 && scalar.value < 0x7f
                || scalar.value >= 0xa0 && scalar.value < 0xd800
                || scalar.value >= 0xe000 && scalar.value < 0xf700
                || (0xf700 ... 0xf726).contains(scalar.value)
                || [0xf727, 0xf729, 0xf72b, 0xf72c, 0xf72d].contains(scalar.value)
                || [0x09, 0x0d, 0x1b, 0x7f].contains(scalar.value)
        else { return false }
        return true
    }

    private static func isValid(character: Character, modifiers: NSEvent.ModifierFlags) -> Bool {
        if !modifiers.intersection(requiredModifiers).isEmpty { return true }
        guard let scalar = character.unicodeScalars.first else { return false }
        return (0xf700 ... 0xf747).contains(scalar.value)
    }

    private static func keyLabel(for character: Character) -> String {
        switch character {
        case "\r": return "↩"
        case "\t": return "⇥"
        case " ": return "␣"
        case "\u{7f}": return "⌫"
        case "\u{1b}": return "⎋"
        case "\u{f700}": return "↑"
        case "\u{f701}": return "↓"
        case "\u{f702}": return "←"
        case "\u{f703}": return "→"
        case "\u{f727}": return "⌦"
        case "\u{f729}": return "↖"
        case "\u{f72b}": return "↘"
        case "\u{f72c}": return "⇞"
        case "\u{f72d}": return "⇟"
        default:
            if let scalar = character.unicodeScalars.first, (0xf704 ... 0xf726).contains(scalar.value) {
                return "F\(scalar.value - 0xf704 + 1)"
            }
            return character.uppercased()
        }
    }

    /// ASCII letters only; exotic uppercase forms can lowercase to multiple
    /// scalars, which a single-character key equivalent can't hold.
    private static func normalized(_ character: Character) -> Character {
        guard
            character.unicodeScalars.count == 1,
            let scalar = character.unicodeScalars.first,
            scalar.value >= UInt32(UInt8(ascii: "A")),
            scalar.value <= UInt32(UInt8(ascii: "Z"))
        else { return character }
        return Character(Unicode.Scalar(scalar.value + 0x20)!)
    }
}

/// The core commands whose menu shortcuts can be remapped in Settings. The
/// raw value is the stable `config.toml` key under `shortcuts`; the title
/// reuses each command's menu item string, so the catalog entries — and their
/// translations — stay the same one source of truth.
enum AppCommand: String, CaseIterable {
    case newSession = "new-session"
    case newSessionInWorktree = "new-session-in-worktree"
    case newProject = "new-project"
    case newWindow = "new-window"
    case toggleWindowAlwaysOnTop = "toggle-window-always-on-top"
    case closePane = "close-pane"
    case commandPalette = "command-palette"
    case toggleLeftSidebar = "toggle-left-sidebar"
    case toggleRightSidebar = "toggle-right-sidebar"
    case toggleFilesPanel = "toggle-files-panel"
    case toggleGitPanel = "toggle-git-panel"
    case nextProject = "next-project"
    case previousProject = "previous-project"
    case clearTerminal = "clear-terminal"
    case increaseTerminalFontSize = "increase-terminal-font-size"
    case decreaseTerminalFontSize = "decrease-terminal-font-size"
    case resetTerminalFontSize = "reset-terminal-font-size"
    case find = "find"
    case findAndReplace = "find-and-replace"
    case findNext = "find-next"
    case findPrevious = "find-previous"
    case useSelectionForFind = "use-selection-for-find"
    case goToLine = "go-to-line"
    case quickLaunch = "quick-launch"
    case agentPalette = "agent-palette"
    case agentDirectReply = "agent-direct-reply"
    case tabSwitcherForward = "tab-switcher-forward"
    case tabSwitcherBackward = "tab-switcher-backward"
    case searchWorkspace = "search-workspace"
    case searchTerminalLogs = "search-terminal-logs"
    case searchFileContents = "search-file-contents"
    case terminalCommandHistory = "terminal-command-history"
    case agentConversationHistory = "agent-conversation-history"
    case searchAgentConversations = "agent-conversation-history-search"
    case agentAttention = "agent-attention"
    case agentRecognitionRules = "agent-recognition-rules"
    case reopenClosedSession = "reopen-closed-session"
    case newSSHProject = "new-ssh-project"
    case newBrowserTab = "new-browser-tab"
    case newBrowserPane = "new-browser-pane"
    case devServerPreview = "dev-server-preview"
    case saveFile = "save-file"
    case recoverDrafts = "recover-drafts"
    case importFiles = "import-files"
    case toggleInfoPanel = "toggle-info-panel"
    case toggleMarkdownPreview = "toggle-markdown-preview"
    case toggleDiffWrapLines = "toggle-diff-wrap-lines"
    case editorToggleGitBlame = "editor-toggle-git-blame"
    case editorFileGitHistory = "editor-file-git-history"
    case toggleFPSCounter = "toggle-fps-counter"
    case focusBrowserAddressBar = "focus-browser-address-bar"
    case navigateBrowser = "navigate-browser"
    case browserBack = "browser-back"
    case browserForward = "browser-forward"
    case reloadBrowser = "reload-browser"
    case stopBrowserLoading = "stop-browser-loading"
    case openInDefaultBrowser = "open-in-default-browser"
    case browserPickElementForAgentDraft = "browser-pick-element-for-agent-draft"
    case browserZoomIn = "browser-zoom-in"
    case browserZoomOut = "browser-zoom-out"
    case browserResetZoom = "browser-reset-zoom"
    case browserConsole = "browser-console"
    case browserViewport = "browser-viewport"
    case splitRight = "split-right"
    case splitLeft = "split-left"
    case splitUp = "split-up"
    case splitDown = "split-down"
    case focusPaneLeft = "focus-pane-left"
    case focusPaneRight = "focus-pane-right"
    case focusPaneUp = "focus-pane-up"
    case focusPaneDown = "focus-pane-down"
    case focusPreviousPane = "focus-previous-pane"
    case focusNextPane = "focus-next-pane"
    case focusLastActivePane = "focus-last-active-pane"
    case swapPaneLeft = "swap-pane-left"
    case swapPaneRight = "swap-pane-right"
    case swapPaneUp = "swap-pane-up"
    case swapPaneDown = "swap-pane-down"
    case rotatePanesForward = "rotate-panes-forward"
    case rotatePanesBackward = "rotate-panes-backward"
    case resizePaneLeft = "resize-pane-left"
    case resizePaneRight = "resize-pane-right"
    case resizePaneUp = "resize-pane-up"
    case resizePaneDown = "resize-pane-down"
    case togglePaneZoom = "toggle-pane-zoom"
    case equalizePanes = "equalize-panes"
    case flashFocusedPane = "flash-focused-pane"
    case nextTab = "next-tab"
    case previousTab = "previous-tab"
    case moveTabLeft = "move-tab-left"
    case moveTabRight = "move-tab-right"
    case previousCommandOutput = "terminal-previous-command-output"
    case nextCommandOutput = "terminal-next-command-output"
    case copyLastCommandOutput = "terminal-copy-last-command-output"
    case copyMode = "terminal-copy-mode"
    case pasteSelection = "terminal-paste-selection"
    case readOnly = "terminal-read-only"
    case broadcastInput = "broadcast-input"
    case nextCommandNotification = "terminal-next-command-notification"
    case saveTerminalOutput = "save-terminal-output"
    case saveRedactedOutput = "save-redacted-output"
    case agentContextDraft = "agent-context-draft"
    case agentDraftSend = "agent-draft-send"
    case togglePromptQueue = "toggle-prompt-queue"
    case terminalTextHints = "terminal-text-hints"
    case terminalOutputTriggers = "terminal-output-triggers"
    case copyTerminalHint = "copy-terminal-hint"
    case openTerminalHint = "open-terminal-hint"
    case notificationHistory = "notification-history"
    case jumpToLatestNotification = "jump-to-latest-notification"
    case bookmarkedCommands = "bookmarked-commands"
    case bookmarkCommand = "bookmark-command"
    case terminalProfiles = "terminal-profiles"
    case workspaceTemplates = "workspace-template-manage"
    case saveWorkspaceTemplate = "workspace-template-save"
    case importBrowserData = "browser-profile-import"
    case importedBrowserHistory = "browser-imported-history"
    case closeProject = "close-project"
    case switchProject = "switch-project"
    case switchTab = "switch-tab"
    case newFile = "new-file"
    case newFolder = "new-folder"
    case renameFile = "rename-file"
    case trashFile = "trash-file"
    case openFile = "open-file"
    case openFileToSide = "open-file-to-side"
    case openFileInExternalEditor = "open-file-in-external-editor"
    case openFileInDefaultApp = "open-file-in-default-app"
    case revealInFinder = "reveal-in-finder"
    case copyPath = "copy-path"
    case copyRelativePath = "copy-relative-path"
    case changeTerminalDirectory = "change-terminal-directory"
    case insertFilePathInTerminal = "insert-file-path-in-terminal"
    case openDiff = "open-diff"
    case openCommitDiff = "open-commit-diff"
    case openStashDiff = "open-stash-diff"
    case openWorktree = "open-worktree"
    case gitRefresh = "git-refresh"
    case gitInitialize = "git-initialize"
    case gitFetch = "git-fetch"
    case gitPull = "git-pull"
    case gitPush = "git-push"
    case gitSync = "git-sync"
    case gitCommit = "git-commit"
    case gitAmend = "git-amend"
    case gitStageFile = "git-stage-file"
    case gitUnstageFile = "git-unstage-file"
    case gitDiscardFile = "git-discard-file"
    case gitStageHunk = "git-stage-hunk"
    case gitUnstageHunk = "git-unstage-hunk"
    case gitDiscardHunk = "git-discard-hunk"
    case gitStageAll = "git-stage-all"
    case gitUnstageAll = "git-unstage-all"
    case gitDiscardAll = "git-discard-all"
    case gitCreateBranch = "git-create-branch"
    case gitSwitchBranch = "git-switch-branch"
    case gitDeleteBranch = "git-delete-branch"
    case gitCreateWorktree = "git-create-worktree"
    case gitRemoveWorktree = "git-remove-worktree"
    case gitStash = "git-stash"
    case gitStashApply = "git-stash-apply"
    case gitStashPop = "git-stash-pop"
    case gitStashDrop = "git-stash-drop"
    case gitCopyStashReference = "git-copy-stash-reference"
    case gitCopyChangedPaths = "git-copy-changed-paths"
    case gitCopyCommitHash = "git-copy-commit-hash"
    case gitCopyCommitMessage = "git-copy-commit-message"
    case gitCreateBranchFromCommit = "git-create-branch-from-commit"
    case gitCherryPickCommit = "git-cherry-pick-commit"
    case gitRevertCommit = "git-revert-commit"
    case gitCopyRepositoryPath = "git-copy-repository-path"
    case gitRevealRepository = "git-reveal-repository"
    case gitOpenPullRequest = "git-open-pull-request"
    case gitOpenPullRequestChecks = "git-open-pull-request-checks"
    case gitCreatePullRequest = "git-create-pull-request"
    case gitReviewChanges = "git-review-changes"
    case gitMarkReviewed = "git-mark-reviewed"
    case gitLoadMoreCommits = "git-load-more-commits"
    case sessionInfoRefresh = "session-info-refresh"
    case sessionInfoPortOpen = "session-info-port-open"
    case copyURL = "copy-url"
    case terminateProcess = "terminate-process"
    case forceKillProcess = "force-kill-process"
    case copyProcessID = "copy-process-id"
    case copyExecutablePath = "copy-executable-path"
    case secureKeyboardEntry = "secure-keyboard-entry"
    case quickCommands = "quick-commands"
    case commandBlock = "command-block"
    case notificationUnread = "notification-unread"
    case projectTerminalEnvironment = "project-terminal-environment"
    case tabTerminalEnvironment = "tab-terminal-environment"

    enum Category: CaseIterable {
        case workspace, panes, tabs, terminal, files, git, info, browser, agents, search

        var title: String {
            switch self {
            case .workspace: String(localized: "Projects")
            case .panes: String(localized: "Panes")
            case .tabs: String(localized: "Tabs")
            case .terminal: String(localized: "Terminal")
            case .files: String(localized: "Files")
            case .git: String(localized: "Git")
            case .info: String(localized: "Info")
            case .browser: String(localized: "Browser")
            case .agents: String(localized: "Agents")
            case .search: String(localized: "Find")
            }
        }
    }

    var category: Category {
        switch self {
        case .newSession, .newSessionInWorktree, .newProject, .newWindow, .toggleWindowAlwaysOnTop, .newSSHProject, .reopenClosedSession,
            .nextProject, .previousProject, .toggleLeftSidebar, .toggleRightSidebar, .toggleFilesPanel, .toggleGitPanel,
            .toggleInfoPanel, .workspaceTemplates, .saveWorkspaceTemplate, .closeProject, .switchProject:
            .workspace
        case .closePane, .splitRight, .splitLeft, .splitUp, .splitDown, .focusPaneLeft, .focusPaneRight, .focusPaneUp,
            .focusPaneDown, .focusPreviousPane, .focusNextPane, .focusLastActivePane, .flashFocusedPane, .swapPaneLeft,
            .swapPaneRight, .swapPaneUp, .swapPaneDown, .rotatePanesForward, .rotatePanesBackward, .resizePaneLeft,
            .resizePaneRight, .resizePaneUp, .resizePaneDown, .togglePaneZoom, .equalizePanes:
            .panes
        case .nextTab, .previousTab, .moveTabLeft, .moveTabRight, .tabSwitcherForward, .tabSwitcherBackward, .switchTab: .tabs
        case .saveFile, .recoverDrafts, .importFiles, .goToLine, .toggleMarkdownPreview, .toggleDiffWrapLines,
            .editorToggleGitBlame, .editorFileGitHistory,
            .newFile, .newFolder, .renameFile, .trashFile, .openFile, .openFileToSide, .openFileInExternalEditor,
            .openFileInDefaultApp, .revealInFinder, .copyPath, .copyRelativePath, .changeTerminalDirectory,
            .insertFilePathInTerminal, .openDiff, .openCommitDiff, .openStashDiff, .openWorktree:
            .files
        case .gitRefresh, .gitInitialize, .gitFetch, .gitPull, .gitPush, .gitSync, .gitCommit, .gitAmend,
            .gitStageFile, .gitUnstageFile, .gitDiscardFile,
            .gitStageHunk, .gitUnstageHunk, .gitDiscardHunk,
            .gitStageAll, .gitUnstageAll, .gitDiscardAll,
            .gitCreateBranch, .gitSwitchBranch, .gitDeleteBranch, .gitCreateWorktree, .gitRemoveWorktree,
            .gitStash, .gitStashApply, .gitStashPop, .gitStashDrop, .gitCopyStashReference,
            .gitCopyChangedPaths, .gitCopyRepositoryPath, .gitRevealRepository,
            .gitCopyCommitHash, .gitCopyCommitMessage, .gitCreateBranchFromCommit, .gitCherryPickCommit,
            .gitRevertCommit, .gitOpenPullRequest, .gitOpenPullRequestChecks, .gitCreatePullRequest,
            .gitReviewChanges, .gitMarkReviewed, .gitLoadMoreCommits:
            .git
        case .sessionInfoRefresh, .sessionInfoPortOpen, .copyURL, .terminateProcess, .forceKillProcess,
            .copyProcessID, .copyExecutablePath:
            .info
        case .newBrowserTab, .newBrowserPane, .devServerPreview, .focusBrowserAddressBar, .reloadBrowser, .stopBrowserLoading,
            .navigateBrowser, .browserBack, .browserForward, .openInDefaultBrowser, .browserPickElementForAgentDraft,
            .browserZoomIn, .browserZoomOut, .browserResetZoom, .browserConsole, .browserViewport,
            .importBrowserData, .importedBrowserHistory:
            .browser
        case .agentPalette, .agentDirectReply, .agentConversationHistory, .searchAgentConversations, .agentAttention,
            .agentRecognitionRules, .agentContextDraft, .agentDraftSend:
            .agents
        case .find, .findAndReplace, .findNext, .findPrevious, .useSelectionForFind, .commandPalette, .quickLaunch,
            .searchWorkspace, .searchTerminalLogs, .searchFileContents:
            .search
        default: .terminal
        }
    }

    static func identified(by identifier: String) -> AppCommand? {
        switch identifier {
        case "close-tab": .closePane
        case "toggle-sidebar": .toggleRightSidebar
        case "toggle-files": .toggleFilesPanel
        case "toggle-git": .toggleGitPanel
        case "toggle-info": .toggleInfoPanel
        case "focus-prev-pane": .focusPreviousPane
        case "prev-tab": .previousTab
        case "prev-project": .previousProject
        case "zshell-copy-terminal-hint": .copyTerminalHint
        case "zshell-open-terminal-hint": .openTerminalHint
        default: AppCommand(rawValue: identifier)
        }
    }

    var title: String {
        switch self {
        case .newSession: String(localized: "New Session")
        case .newSessionInWorktree: String(localized: "New Session in Worktree…")
        case .newProject: String(localized: "New Project")
        case .newWindow: String(localized: "New Window")
        case .toggleWindowAlwaysOnTop: String(localized: "Keep Window on Top")
        case .closePane: String(localized: "Close Pane")
        case .commandPalette: String(localized: "Command Palette…")
        case .toggleLeftSidebar: String(localized: "Toggle Left Sidebar")
        case .toggleRightSidebar: String(localized: "Toggle Right Sidebar")
        case .toggleFilesPanel: String(localized: "Toggle Files Panel")
        case .toggleGitPanel: String(localized: "Toggle Git Panel")
        case .nextProject: String(localized: "Next Project")
        case .previousProject: String(localized: "Previous Project")
        case .clearTerminal: String(localized: "Clear Terminal")
        case .increaseTerminalFontSize: String(localized: "Increase Terminal Font Size")
        case .decreaseTerminalFontSize: String(localized: "Decrease Terminal Font Size")
        case .resetTerminalFontSize: String(localized: "Reset Terminal Font Size")
        case .find: String(localized: "Find…")
        case .findAndReplace: String(localized: "Find and Replace…")
        case .findNext: String(localized: "Find Next")
        case .findPrevious: String(localized: "Find Previous")
        case .useSelectionForFind: String(localized: "Use Selection for Find")
        case .goToLine: String(localized: "Go to Line")
        case .quickLaunch: String(localized: "Quick Launch…")
        case .agentPalette: String(localized: "Agents")
        case .agentDirectReply: String(localized: "Reply in Agent Palette")
        case .tabSwitcherForward: String(localized: "Switch Tabs Forward")
        case .tabSwitcherBackward: String(localized: "Switch Tabs Backward")
        case .searchWorkspace: String(localized: "Search")
        case .searchTerminalLogs: String(localized: "Search Terminal Logs")
        case .searchFileContents: String(localized: "Search File Contents")
        case .terminalCommandHistory: String(localized: "Command History…")
        case .agentConversationHistory: String(localized: "Agent Conversation History")
        case .searchAgentConversations: String(localized: "Search All Agent Conversations")
        case .agentAttention: String(localized: "Next Agent Needing Attention")
        case .agentRecognitionRules: String(localized: "Manage Agent Rules…")
        case .reopenClosedSession: String(localized: "Reopen Closed Session")
        case .newSSHProject: String(localized: "New SSH Project…")
        case .newBrowserTab: String(localized: "New Browser Tab")
        case .newBrowserPane: String(localized: "New Browser Pane")
        case .devServerPreview: String(localized: "Preview Dev Server")
        case .saveFile: String(localized: "Save")
        case .recoverDrafts: String(localized: "Recover Drafts…")
        case .importFiles: String(localized: "Import Files…")
        case .toggleInfoPanel: String(localized: "Toggle Info Panel")
        case .toggleMarkdownPreview: String(localized: "Toggle Markdown Preview")
        case .toggleDiffWrapLines: String(localized: "Wrap lines to diff width")
        case .editorToggleGitBlame: String(localized: "Toggle Git Blame")
        case .editorFileGitHistory: String(localized: "File Git History")
        case .toggleFPSCounter: String(localized: "Show FPS Counter")
        case .focusBrowserAddressBar: String(localized: "Focus Address Bar")
        case .navigateBrowser: String(localized: "Submit Browser Address")
        case .browserBack: String(localized: "Back")
        case .browserForward: String(localized: "Forward")
        case .reloadBrowser: String(localized: "Reload Page")
        case .stopBrowserLoading: String(localized: "Stop Loading")
        case .openInDefaultBrowser: String(localized: "Open in Default Browser")
        case .browserPickElementForAgentDraft: String(localized: "Pick Element for Agent Draft")
        case .browserZoomIn: String(localized: "Zoom In")
        case .browserZoomOut: String(localized: "Zoom Out")
        case .browserResetZoom: String(localized: "Actual Size")
        case .browserConsole: String(localized: "Browser Console")
        case .browserViewport: String(localized: "Responsive Viewport")
        case .splitRight: String(localized: "Split Right")
        case .splitLeft: String(localized: "Split Left")
        case .splitUp: String(localized: "Split Up")
        case .splitDown: String(localized: "Split Down")
        case .focusPaneLeft: String(localized: "Focus Pane Left")
        case .focusPaneRight: String(localized: "Focus Pane Right")
        case .focusPaneUp: String(localized: "Focus Pane Up")
        case .focusPaneDown: String(localized: "Focus Pane Down")
        case .focusPreviousPane: String(localized: "Focus Previous Pane")
        case .focusNextPane: String(localized: "Focus Next Pane")
        case .focusLastActivePane: String(localized: "Focus Last Active Pane")
        case .swapPaneLeft: String(localized: "Swap Pane Left")
        case .swapPaneRight: String(localized: "Swap Pane Right")
        case .swapPaneUp: String(localized: "Swap Pane Up")
        case .swapPaneDown: String(localized: "Swap Pane Down")
        case .rotatePanesForward: String(localized: "Rotate Panes Forward")
        case .rotatePanesBackward: String(localized: "Rotate Panes Backward")
        case .resizePaneLeft: String(localized: "Resize Pane Left")
        case .resizePaneRight: String(localized: "Resize Pane Right")
        case .resizePaneUp: String(localized: "Resize Pane Up")
        case .resizePaneDown: String(localized: "Resize Pane Down")
        case .togglePaneZoom: String(localized: "Toggle Pane Zoom")
        case .equalizePanes: String(localized: "Equalize Panes")
        case .flashFocusedPane: String(localized: "Flash Focused Pane")
        case .nextTab: String(localized: "Next Tab")
        case .previousTab: String(localized: "Previous Tab")
        case .moveTabLeft: String(localized: "Move Tab Left")
        case .moveTabRight: String(localized: "Move Tab Right")
        case .previousCommandOutput: String(localized: "Previous Command Output")
        case .nextCommandOutput: String(localized: "Next Command Output")
        case .copyLastCommandOutput: String(localized: "Copy Last Command Output")
        case .copyMode: String(localized: "Copy Mode")
        case .pasteSelection: String(localized: "Paste Selection")
        case .readOnly: String(localized: "Read Only")
        case .broadcastInput: String(localized: "Broadcast Input to All Panes")
        case .nextCommandNotification: String(localized: "Notify When Next Command Finishes")
        case .saveTerminalOutput: String(localized: "Save Terminal Output…")
        case .saveRedactedOutput: String(localized: "Save Redacted Output")
        case .agentContextDraft: String(localized: "Agent Context Draft")
        case .agentDraftSend: String(localized: "Send Agent Context Draft")
        case .togglePromptQueue: String(localized: "Toggle Prompt Queue")
        case .terminalTextHints: String(localized: "Show terminal text hints")
        case .terminalOutputTriggers: String(localized: "Terminal Output Triggers")
        case .copyTerminalHint: String(localized: "Copy Terminal Hint…")
        case .openTerminalHint: String(localized: "Open Terminal Hint…")
        case .notificationHistory: String(localized: "Notification History…")
        case .jumpToLatestNotification: String(localized: "Jump to Latest Unread Notification")
        case .bookmarkedCommands: String(localized: "Bookmarked Commands")
        case .bookmarkCommand: String(localized: "Bookmark Command")
        case .terminalProfiles: String(localized: "Manage Terminal Profiles…")
        case .workspaceTemplates: String(localized: "Workspace Templates…")
        case .saveWorkspaceTemplate: String(localized: "Save Project as Template")
        case .importBrowserData: String(localized: "Import Browser Data…")
        case .importedBrowserHistory: String(localized: "Imported Browser History")
        case .newFile: String(localized: "New File…")
        case .newFolder: String(localized: "New Folder…")
        case .renameFile: String(localized: "Rename")
        case .trashFile: String(localized: "Move to Trash")
        case .openFile: String(localized: "Open")
        case .openFileToSide: String(localized: "Open to the Side")
        case .openFileInExternalEditor: String(localized: "Open in External Editor")
        case .openFileInDefaultApp: String(localized: "Open in Default App")
        case .revealInFinder: String(localized: "Reveal in Finder")
        case .copyPath: String(localized: "Copy Path")
        case .copyRelativePath: String(localized: "Copy Relative Path")
        case .changeTerminalDirectory: String(localized: "cd Here")
        case .insertFilePathInTerminal: String(localized: "Insert Absolute Path in Terminal")
        case .openDiff: String(localized: "Open Changes")
        case .openCommitDiff: String(localized: "Open Commit Diff")
        case .openStashDiff: String(localized: "Open Stash Diff")
        case .openWorktree: String(localized: "Open Worktree in New Tab")
        case .gitRefresh: String(localized: "Refresh")
        case .gitInitialize: String(localized: "Initialize Repository")
        case .gitFetch: String(localized: "Fetch")
        case .gitPull: String(localized: "Pull")
        case .gitPush: String(localized: "Push")
        case .gitSync: String(localized: "Sync Changes")
        case .gitCommit: String(localized: "Commit Staged")
        case .gitAmend: String(localized: "Amend Last Commit")
        case .gitStageFile: String(localized: "Stage Changes")
        case .gitUnstageFile: String(localized: "Unstage Changes")
        case .gitDiscardFile: String(localized: "Discard Changes")
        case .gitStageHunk: String(localized: "Stage Hunk")
        case .gitUnstageHunk: String(localized: "Unstage Hunk")
        case .gitDiscardHunk: String(localized: "Discard Hunk")
        case .gitStageAll: String(localized: "Stage All Changes")
        case .gitUnstageAll: String(localized: "Unstage All Changes")
        case .gitDiscardAll: String(localized: "Discard All Changes")
        case .gitCreateBranch: String(localized: "Create New Branch")
        case .gitSwitchBranch: String(localized: "Switch Branch")
        case .gitDeleteBranch: String(localized: "Delete Branch")
        case .gitCreateWorktree: String(localized: "Create Worktree")
        case .gitRemoveWorktree: String(localized: "Remove Worktree")
        case .gitStash: String(localized: "Stash Changes")
        case .gitStashApply: String(localized: "Apply Stash")
        case .gitStashPop: String(localized: "Pop Stash")
        case .gitStashDrop: String(localized: "Drop Stash")
        case .gitCopyStashReference: String(localized: "Copy Stash Reference")
        case .gitCopyChangedPaths: String(localized: "Copy Changed Paths")
        case .gitCopyCommitHash: String(localized: "Copy Commit Hash")
        case .gitCopyCommitMessage: String(localized: "Copy Commit Message")
        case .gitCreateBranchFromCommit: String(localized: "Create Branch from Commit")
        case .gitCherryPickCommit: String(localized: "Cherry-Pick Commit")
        case .gitRevertCommit: String(localized: "Revert Commit")
        case .gitCopyRepositoryPath: String(localized: "Copy Repository Path")
        case .gitRevealRepository: String(localized: "Reveal Repository in Finder")
        case .gitOpenPullRequest: String(localized: "Open Pull Request")
        case .gitOpenPullRequestChecks: String(localized: "Open Checks on GitHub")
        case .gitCreatePullRequest: String(localized: "Create Pull Request")
        case .gitReviewChanges: String(localized: "Review Changes…")
        case .gitMarkReviewed: String(localized: "Mark Reviewed")
        case .gitLoadMoreCommits: String(localized: "Load More Commits")
        case .sessionInfoRefresh: String(localized: "Refresh")
        case .sessionInfoPortOpen: String(localized: "Open in Browser")
        case .copyURL: String(localized: "Copy URL")
        case .terminateProcess: String(localized: "Terminate Process")
        case .forceKillProcess: String(localized: "Force Kill")
        case .copyProcessID: String(localized: "Copy PID")
        case .copyExecutablePath: String(localized: "Copy Executable Path")
        case .secureKeyboardEntry: String(localized: "Secure Keyboard Entry")
        case .quickCommands: String(localized: "Manage Quick Commands…")
        case .commandBlock: String(localized: "Command Block")
        case .notificationUnread: String(localized: "Show Unread Notifications")
        case .projectTerminalEnvironment: String(localized: "Project Terminal Environment…")
        case .tabTerminalEnvironment: String(localized: "Tab Terminal Environment…")
        case .closeProject: String(localized: "Close Project")
        case .switchProject: String(localized: "Projects")
        case .switchTab: String(localized: "Tabs")
        }
    }

    /// The shortcut the menu ships with, which also serves as the value a
    /// restored binding returns to.
    var supportsShortcut: Bool {
        ![.agentDirectReply, .terminalTextHints, .terminalOutputTriggers, .switchProject, .switchTab].contains(self)
    }

    var usageDescription: String? {
        switch self {
        case .agentDirectReply:
            String(localized: "Show the output preview and reply composer for the selected local or remote agent inside the agent palette.")
        case .commandPalette:
            String(localized: "Search commands, files, and sessions. Use the shortcut below to open the command palette.")
        case .tabSwitcherForward, .tabSwitcherBackward:
            String(localized: "Hold the shortcut modifiers to preview tabs; release to switch.")
        case .searchTerminalLogs:
            String(localized: "Search the current terminal buffers.")
        case .switchProject:
            String(localized: "Use ⌘1–⌘9 to select projects.")
        case .switchTab:
            String(localized: "Use ⌃1–⌃9 to select tabs.")
        default: nil
        }
    }

    var defaultShortcut: CommandShortcut? {
        switch self {
        case .newSession: CommandShortcut(character: "t", modifiers: .command)
        case .newSessionInWorktree: CommandShortcut(character: "t", modifiers: [.command, .option])
        case .newProject: CommandShortcut(character: "n", modifiers: .command)
        case .newWindow: CommandShortcut(character: "n", modifiers: [.command, .shift])
        case .closePane: CommandShortcut(character: "w", modifiers: .command)
        case .commandPalette: CommandShortcut(character: "p", modifiers: .command)
        case .toggleLeftSidebar: CommandShortcut(character: "b", modifiers: .command)
        case .toggleRightSidebar: CommandShortcut(character: "b", modifiers: [.command, .shift])
        case .toggleFilesPanel: CommandShortcut(character: "e", modifiers: [.command, .shift])
        case .toggleGitPanel: CommandShortcut(character: "g", modifiers: [.command, .shift])
        case .nextProject: CommandShortcut(character: "]", modifiers: [.command, .option])
        case .previousProject: CommandShortcut(character: "[", modifiers: [.command, .option])
        case .clearTerminal: CommandShortcut(character: "k", modifiers: .command)
        case .increaseTerminalFontSize: CommandShortcut(character: "=", modifiers: .command)
        case .decreaseTerminalFontSize: CommandShortcut(character: "-", modifiers: .command)
        case .resetTerminalFontSize: CommandShortcut(character: "0", modifiers: .command)
        case .find: CommandShortcut(character: "f", modifiers: .command)
        case .findAndReplace: CommandShortcut(character: "f", modifiers: [.command, .option])
        case .findNext: CommandShortcut(character: "g", modifiers: .command)
        case .useSelectionForFind: CommandShortcut(character: "e", modifiers: .command)
        case .goToLine: CommandShortcut(character: "g", modifiers: .control)
        case .searchTerminalLogs: CommandShortcut(character: "f", modifiers: [.command, .shift])
        case .quickLaunch: CommandShortcut(character: "o", modifiers: .command)
        case .agentPalette: CommandShortcut(character: "a", modifiers: [.command, .option])
        case .agentAttention: CommandShortcut(character: "a", modifiers: [.command, .shift])
        case .tabSwitcherForward: CommandShortcut(character: "\t", modifiers: .control)
        case .tabSwitcherBackward: CommandShortcut(character: "\t", modifiers: [.control, .shift])
        case .reopenClosedSession: CommandShortcut(character: "t", modifiers: [.command, .shift])
        case .saveFile: CommandShortcut(character: "s", modifiers: .command)
        case .toggleInfoPanel: CommandShortcut(character: "i", modifiers: [.command, .shift])
        case .toggleMarkdownPreview: CommandShortcut(character: "v", modifiers: [.command, .shift])
        case .focusBrowserAddressBar: CommandShortcut(character: "l", modifiers: .command)
        case .reloadBrowser: CommandShortcut(character: "r", modifiers: .command)
        case .splitRight: CommandShortcut(character: "d", modifiers: .command)
        case .splitDown: CommandShortcut(character: "d", modifiers: [.command, .shift])
        case .focusPaneLeft: CommandShortcut(character: "\u{f702}", modifiers: [.command, .option])
        case .focusPaneRight: CommandShortcut(character: "\u{f703}", modifiers: [.command, .option])
        case .focusPaneUp: CommandShortcut(character: "\u{f700}", modifiers: [.command, .option])
        case .focusPaneDown: CommandShortcut(character: "\u{f701}", modifiers: [.command, .option])
        case .focusPreviousPane: CommandShortcut(character: "[", modifiers: .command)
        case .focusNextPane: CommandShortcut(character: "]", modifiers: .command)
        case .resizePaneLeft: CommandShortcut(character: "\u{f702}", modifiers: [.command, .control])
        case .resizePaneRight: CommandShortcut(character: "\u{f703}", modifiers: [.command, .control])
        case .resizePaneUp: CommandShortcut(character: "\u{f700}", modifiers: [.command, .control])
        case .resizePaneDown: CommandShortcut(character: "\u{f701}", modifiers: [.command, .control])
        case .togglePaneZoom: CommandShortcut(character: "\r", modifiers: [.command, .shift])
        case .equalizePanes: CommandShortcut(character: "=", modifiers: [.command, .control])
        case .nextTab: CommandShortcut(character: "]", modifiers: [.command, .shift])
        case .previousTab: CommandShortcut(character: "[", modifiers: [.command, .shift])
        case .previousCommandOutput: CommandShortcut(character: "\u{f700}", modifiers: [.command, .shift])
        case .nextCommandOutput: CommandShortcut(character: "\u{f701}", modifiers: [.command, .shift])
        case .togglePromptQueue: CommandShortcut(character: "m", modifiers: [.command, .shift])
        case .copyTerminalHint: CommandShortcut(character: "h", modifiers: [.command, .shift])
        case .openTerminalHint: CommandShortcut(character: "h", modifiers: [.command, .option])
        case .jumpToLatestNotification: CommandShortcut(character: "u", modifiers: [.command, .shift])
        case .gitCommit: CommandShortcut(character: "\r", modifiers: .command)
        default: nil
        }
    }

}
