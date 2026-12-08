import AppKit

enum AppLocalization { static let didChange = Notification.Name("test-localization") }

nonisolated enum TerminalHistorySerializer {
    final class LogCapture: @unchecked Sendable {
        enum ReadFailure: Error { case tooLarge }
        func read(maxBytes: Int) throws -> String { "COPY_MODE_SNAPSHOT" }
    }
    @MainActor static func takeLogCapture(from surface: any TerminalBackendSurface) -> LogCapture? { LogCapture() }
}

@MainActor
final class TerminalOutputExportController {
    static let shared = TerminalOutputExportController()
    func focusedSurface(in manager: TerminalManager?) -> (any TerminalBackendSurface)? {
        NSApp.keyWindow?.firstResponder as? any TerminalBackendSurface
    }
}

@MainActor
final class TerminalContainerView: NSView { var terminal: NSView? }

@MainActor
final class TerminalManager {
    static var activeWindowManager: TerminalManager?
    var presentationWindow: NSWindow?
    var selectedProject: Project?
    var selectedProjectID: UUID?
}

@MainActor
final class Project {
    let id = UUID()
    var focusedContent: PaneContent?
    var selectedTabID: UUID?
}

@MainActor
enum PaneContent { case session(TerminalSession) }

@MainActor
final class PaneTab {
    let id = UUID()
    var focusedPaneID: UUID?
}

@MainActor
final class PaneNode { let id = UUID() }

@MainActor
final class GlobalTerminalOverlay {
    static let shared = GlobalTerminalOverlay()
    var focusedPromptQueueSession: TerminalSession?
    var workspace: PaneTab?
    func notificationPane(for id: UUID) -> (session: TerminalSession, tab: PaneTab, pane: PaneNode)? { nil }
    func canRevealNotification(sessionID: UUID) -> Bool { false }
    func revealNotification(sessionID: UUID) -> Bool { false }
}

@MainActor
enum ZshellAutomationRouter {
    struct Context {
        let session: TerminalSession
        let manager: TerminalManager
        let project: Project
        let tab: PaneTab
        let pane: PaneNode
    }
    static func context(forSession id: UUID) -> Context? { nil }
}

@MainActor
struct TerminalCommandHistoryEntry {
    init(record: TerminalCommandRecord, terminalID: UUID) {}
}

@MainActor
enum TerminalCommandHistoryActions {
    static func focusOrigin(_ entry: TerminalCommandHistoryEntry) -> Bool { false }
    static func canInsert(_ entry: TerminalCommandHistoryEntry) -> Bool { false }
    static func insert(_ entry: TerminalCommandHistoryEntry) -> Bool { false }
}

@MainActor
enum AppMenuController {
    enum Menu: String {
        case terminal = "zshell-terminal-menu"
        case bookmarkedCommands = "zshell-bookmarked-commands-menu"
    }
    static func submenu(_ identifier: Menu, in menu: NSMenu) -> NSMenu? {
        for item in menu.items {
            if item.identifier?.rawValue == identifier.rawValue { return item.submenu }
            if let child = item.submenu, let found = submenu(identifier, in: child) { return found }
        }
        return nil
    }
}
