import AppKit

@MainActor
final class TerminalHintMenu: NSObject, NSMenuItemValidation {
    static let shared = TerminalHintMenu()
    private var shortcutMonitor: Any?

    func install(in mainMenu: NSMenu) {
        TerminalCommandBookmarkController.shared.installMenu(in: mainMenu)
        QuickCommandMenuTarget.installMenu(in: mainMenu)
        TerminalProfileMenuTarget.installMenu(in: mainMenu)
        TerminalContextMenu.installCommandBlockShortcut(in: mainMenu)
        dismissDisabledHints()
        guard let menu = AppMenuController.submenu(.terminal, in: mainMenu) else { return }
        TerminalReadOnlyController.shared.refreshMenu(in: menu)
        let updated = items(for: nil)
        for item in menu.items
        where ["zshell-copy-terminal-hint", "zshell-open-terminal-hint"].contains(item.identifier?.rawValue ?? "")
            && !updated.contains(where: { $0.identifier == item.identifier })
        {
            menu.removeItem(item)
        }
        for item in updated {
            if let existing = menu.items.first(where: { $0.identifier == item.identifier }) {
                if existing.title != item.title { existing.title = item.title }
                if existing.keyEquivalent != item.keyEquivalent { existing.keyEquivalent = item.keyEquivalent }
                if existing.keyEquivalentModifierMask != item.keyEquivalentModifierMask {
                    existing.keyEquivalentModifierMask = item.keyEquivalentModifierMask
                }
            } else {
                menu.addItem(item)
            }
        }
        installShortcutMonitor()
    }

    private func dismissDisabledHints() {
        guard !AppSettings.shared.isCommandEnabled(.copyTerminalHint) || !AppSettings.shared.isCommandEnabled(.openTerminalHint) else {
            return
        }
        for window in NSApp.windows where TerminalHintMode.isPresented(in: window) {
            var view = window.firstResponder as? NSView
            while let current = view {
                if let surface = current as? any TerminalBackendSurface {
                    let mode = surface.hintMode
                    if mode.isPresented,
                        !AppSettings.shared.isCommandEnabled(mode.action == .copy ? .copyTerminalHint : .openTerminalHint)
                    {
                        mode.dismiss()
                    }
                    break
                }
                view = current.superview
            }
        }
    }

    func items(for surface: (any TerminalBackendSurface)?) -> [NSMenuItem] {
        guard AppSettings.shared.terminalTextHints else { return [] }
        let copy = NSMenuItem(
            title: String(localized: "Copy Terminal Hint…"), action: #selector(copyHint(_:)), keyEquivalent: "")
        copy.identifier = .init("zshell-copy-terminal-hint")
        let open = NSMenuItem(
            title: String(localized: "Open Terminal Hint…"), action: #selector(openHint(_:)), keyEquivalent: "")
        open.identifier = .init("zshell-open-terminal-hint")
        return [(copy, AppCommand.copyTerminalHint), (open, AppCommand.openTerminalHint)].compactMap { item, command in
            guard AppSettings.shared.isCommandEnabled(command) else { return nil }
            if surface == nil { AppSettings.shared.applyCommandShortcut(to: item, for: command) }
            item.target = self
            // Context menus belong to the clicked pane, even if the menu's
            // tracking temporarily moves keyboard focus elsewhere.
            item.representedObject = surface
            return item
        }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        AppSettings.shared.terminalTextHints
            && AppSettings.shared.isCommandEnabled(menuItem.action == #selector(copyHint(_:)) ? .copyTerminalHint : .openTerminalHint)
            && surface(for: menuItem) != nil
    }
    @objc private func copyHint(_ sender: NSMenuItem) {
        guard validateMenuItem(sender) else { return }
        surface(for: sender)?.hintMode.present(action: .copy)
    }
    @objc private func openHint(_ sender: NSMenuItem) {
        guard validateMenuItem(sender) else { return }
        surface(for: sender)?.hintMode.present(action: .open)
    }

    private func surface(for item: NSMenuItem) -> (any TerminalBackendSurface)? {
        if let surface = item.representedObject as? any TerminalBackendSurface { return surface }
        return NSApp.keyWindow?.firstResponder as? any TerminalBackendSurface
    }

    private func installShortcutMonitor() {
        guard shortcutMonitor == nil else { return }
        // AppKit's Hide Others owns Cmd-Option-H before menu equivalents.
        // Resolve hint chords only while the terminal accepts workspace commands.
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            assumeMainActor {
                guard AppSettings.shared.terminalTextHints,
                    let command = [AppCommand.copyTerminalHint, .openTerminalHint].first(where: {
                        AppSettings.shared.matches(event, command: $0)
                    }),
                    let surface = (event.window ?? NSApp.keyWindow)?.firstResponder as? any TerminalBackendSurface,
                    !surface.commandRouting.blocksCommands
                else { return event }
                surface.hintMode.present(action: command == .copyTerminalHint ? .copy : .open, triggeredBy: event)
                return surface.hintMode.isPresented ? nil : event
            }
        }
    }
}
