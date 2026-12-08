import AppKit

@MainActor
final class TerminalReadOnlyController: NSObject, NSMenuItemValidation {
    static let shared = TerminalReadOnlyController()
    static let didChange = Notification.Name("zshell.terminalReadOnlyDidChange")
    private static let menuIdentifier = NSUserInterfaceItemIdentifier("terminal-read-only")

    static var rejectionMessage: String {
        String(localized: "This terminal is read only. Unlock it before sending input.")
    }

    func menuItem(for surface: (any TerminalBackendSurface)? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "Read Only"), action: #selector(toggleReadOnly(_:)), keyEquivalent: "")
        item.identifier = Self.menuIdentifier
        item.target = self
        item.representedObject = surface
        item.isEnabled = validateMenuItem(item)
        return item
    }

    func refreshMenu(in menu: NSMenu) {
        guard let item = menu.items.first(where: { $0.identifier == Self.menuIdentifier && $0.target === self }) else { return }
        let available = validateMenuItem(item)
        if item.isEnabled != available { item.isEnabled = available }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let surface = surface(for: menuItem)
        if menuItem.representedObject == nil { AppSettings.shared.applyCommandShortcut(to: menuItem, for: .readOnly) }
        let state: NSControl.StateValue = surface?.isReadOnly == true ? .on : .off
        if menuItem.state != state { menuItem.state = state }
        return surface != nil && (surface?.isReadOnly == true || AppSettings.shared.isCommandEnabled(.readOnly))
    }

    @objc private func toggleReadOnly(_ sender: NSMenuItem) {
        guard validateMenuItem(sender), let surface = surface(for: sender) else { return }
        surface.isReadOnly.toggle()
        sender.state = surface.isReadOnly ? .on : .off
    }

    func surface(for item: NSMenuItem) -> (any TerminalBackendSurface)? {
        if let surface = item.representedObject as? any TerminalBackendSurface { return surface }
        guard let window = NSApp.keyWindow else { return nil }
        var view = window.firstResponder as? NSView
        if let editor = view as? NSTextView, editor.isFieldEditor, let field = editor.delegate as? NSView {
            view = field
        }
        while let current = view {
            if let surface = current as? any TerminalBackendSurface { return surface }
            if let container = current as? TerminalContainerView,
                let surface = container.terminal as? any TerminalBackendSurface, surface.window === window
            {
                return surface
            }
            view = current.superview
        }
        if let session = GlobalTerminalOverlay.shared.focusedPromptQueueSession, session.surface.window === window {
            return session.surface
        }
        if case .session(let session)? = TerminalManager.activeWindowManager?.selectedProject?.focusedContent,
            session.find.isPresented, session.surface.window === window
        {
            return session.surface
        }
        return nil
    }
}
