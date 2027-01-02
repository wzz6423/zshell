import AppKit

@MainActor
final class TerminalPasteSelectionController: NSObject, NSMenuItemValidation {
    static let shared = TerminalPasteSelectionController()

    @MainActor private final class SurfaceTarget {
        weak var surface: (any TerminalBackendSurface)?
        let sessionID: UUID?
        init(_ surface: any TerminalBackendSurface) {
            self.surface = surface
            sessionID = (surface.events as? TerminalSession)?.id
        }
    }

    func menuItem(for surface: (any TerminalBackendSurface)? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: "", action: #selector(pasteSelection(_:)), keyEquivalent: "")
        item.identifier = .init("terminal-paste-selection")
        item.target = self
        item.representedObject = surface.map(SurfaceTarget.init)
        refresh(item)
        return item
    }

    func refresh(_ item: NSMenuItem) {
        AppSettings.shared.configureCommandMenuItem(item, for: .pasteSelection, available: validateMenuItem(item))
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        session(for: menuItem)?.surface.hasSelection == true
    }

    private func session(for item: NSMenuItem) -> TerminalSession? {
        guard AppSettings.shared.isCommandEnabled(.pasteSelection),
            NSApp.modalWindow == nil, let window = NSApp.keyWindow, window.attachedSheet == nil
        else { return nil }
        let surface: (any TerminalBackendSurface)?
        if let target = item.representedObject as? SurfaceTarget {
            surface = target.surface
            guard (surface?.events as? TerminalSession)?.id == target.sessionID else { return nil }
        } else {
            surface = window.firstResponder as? any TerminalBackendSurface
        }
        guard let surface, surface.window === window, surface.hasEffectiveTerminalFocus,
            let session = surface.events as? TerminalSession, session.surface === surface,
            !session.hasExited, !session.isTerminating, !surface.isReadOnly, !surface.commandRouting.blocksCommands,
            session.remoteConnection == nil
                || session.remoteConnection?.status.state == .connected && session.remoteConnection?.isActiveClient == true
        else { return nil }
        return session
    }

    @objc private func pasteSelection(_ sender: NSMenuItem) {
        guard let session = session(for: sender), session.surface.hasSelection,
            let text = session.surface.readSelectedText(), !text.isEmpty,
            let window = session.surface.window
        else { return }
        let surface = session.surface
        let inputGeneration = surface.inputGeneration
        let managerID = session.hostManagerID
        let connection = session.remoteConnection
        let remoteGeneration = connection?.pasteGeneration
        let target = session.remotePasteTarget
        let paste = { @MainActor @Sendable [weak session, weak surface, weak window] (payload: String) in
            guard !payload.isEmpty, let session, let surface, let window,
                AppSettings.shared.isCommandEnabled(.pasteSelection),
                NSApp.modalWindow == nil, NSApp.keyWindow === window, window.attachedSheet == nil,
                surface.window === window, surface.hasEffectiveTerminalFocus,
                session.surface === surface, surface.events === session,
                !session.hasExited, !session.isTerminating, !surface.isReadOnly, !surface.commandRouting.blocksCommands,
                surface.inputGeneration == inputGeneration, session.hostManagerID == managerID,
                session.remoteConnection === connection, session.remotePasteTarget == target,
                connection?.pasteGeneration == remoteGeneration,
                connection == nil || connection?.status.state == .connected && connection?.isActiveClient == true
            else { return }
            surface.sendPaste(payload)
        }
        if AppSettings.shared.confirmUnsafePaste, TerminalClipboardRequest.requiresUnsafePasteConfirmation(for: text) {
            session.terminalDidRequestClipboardConfirmation(
                TerminalClipboardRequest(kind: .unsafePaste, contents: text) { approvedText in
                    // AppKit restores the original responder after the sheet's completion.
                    if let approvedText, !approvedText.isEmpty {
                        DispatchQueue.main.async { paste(approvedText) }
                    }
                })
        } else {
            paste(text)
        }
    }
}
