import AppKit

/// A close request owns the prompts until every affected workspace is approved.
/// Discard approvals cover exact buffers so an edit in another window is asked
/// about again before any sessions or projects are destroyed.
@MainActor
final class UnsavedChangesConfirmation {
    private static weak var active: UnsavedChangesConfirmation?
    static var isPending: Bool { active != nil }
    private var discardedText: [UUID: String] = [:]
    private var discardedContents: [UUID: PaneContent] = [:]
    private weak var terminalCloseSheet: NSWindow?

    static func cancelTerminalClose(in window: NSWindow) {
        guard let sheet = active?.terminalCloseSheet, sheet.sheetParent === window else { return }
        window.endSheet(sheet, returnCode: .cancel)
    }

    func commitDiscards() {
        for (id, content) in discardedContents where content.unsavedText == discardedText[id] {
            content.discardDraftBackup()
        }
    }

    init?() {
        guard Self.active == nil else { return nil }
        Self.active = self
    }

    func requiresConfirmation(_ content: PaneContent) -> Bool {
        guard let text = content.unsavedText else { return false }
        return discardedText[content.id] != text
    }

    func confirmTerminalClose(_ sessions: [TerminalSession], in window: NSWindow?) async -> Bool {
        guard let first = sessions.first, let window, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil else {
            return false
        }
        let alert = NSAlert()
        alert.alertStyle = .warning
        let title = String(first.title.prefix(80))
        alert.messageText =
            sessions.count == 1
            ? String(localized: "Close terminal \(title)?", comment: "The placeholder is the terminal pane title.")
            : String(localized: "Close these terminal panes? (\(sessions.count))", comment: "The number is the count of terminal panes.")
        alert.informativeText = String(localized: "Closing ends local tasks and disconnects SSH. Shared remote sessions keep running.")
        let close = alert.addButton(withTitle: String(localized: "Close"))
        close.hasDestructiveAction = true
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        alert.window.defaultButtonCell = nil
        close.keyEquivalent = ""
        cancel.keyEquivalent = "\u{1b}"
        terminalCloseSheet = alert.window
        defer { terminalCloseSheet = nil }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn && window.isVisible
            && AppSettings.shared.isCommandEnabled(.closePane)
    }

    func confirm(_ content: PaneContent, in window: NSWindow?) async -> Bool {
        guard let text = content.unsavedText, requiresConfirmation(content) else { return true }
        guard let host = AppWindowPresentation.hostWindow(relativeTo: window),
            window == nil || host === window,
            host.attachedSheet == nil
        else { return false }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "Do you want to save the changes you made to \(content.title)?",
            comment: "Unsaved file or diff confirmation. The placeholder is a file name."
        )
        alert.informativeText = String(localized: "Your changes will be lost if you don't save them.")
        alert.addButton(withTitle: String(localized: "Save"))
        let dontSave = alert.addButton(withTitle: String(localized: "Don’t Save"))
        dontSave.keyEquivalent = "d"
        dontSave.keyEquivalentModifierMask = .command
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"

        switch await alert.beginSheetModal(for: host) {
        case .alertFirstButtonReturn:
            return await content.saveAndWait() && content.saveError == nil && !content.isDirty
        case .alertSecondButtonReturn:
            discardedText[content.id] = text
            discardedContents[content.id] = content
            return true
        default:
            return false
        }
    }
}
