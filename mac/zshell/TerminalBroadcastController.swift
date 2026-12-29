import AppKit

@MainActor
final class TerminalBroadcastController: NSObject, NSMenuItemValidation {
    static let shared = TerminalBroadcastController()
    static let eligibilityDidChange = Notification.Name("zshell.terminalBroadcastEligibilityDidChange")
    private static let menuIdentifier = NSUserInterfaceItemIdentifier(AppCommand.broadcastInput.rawValue)

    private var isDispatching = false

    func activeTab() -> PaneTab? {
        TerminalManager.paneCommandTarget
    }

    func tab(containing surface: any TerminalBackendSurface) -> PaneTab? {
        if let quickTab = GlobalTerminalOverlay.shared.workspace,
            quickTab.sessions.contains(where: { $0.surface === surface })
        {
            return quickTab
        }
        for manager in TerminalManager.automationManagers {
            for project in manager.projects {
                for tab in project.tabs where tab.sessions.contains(where: { $0.surface === surface }) {
                    return tab
                }
            }
        }
        return nil
    }

    func canToggle(_ tab: PaneTab?) -> Bool {
        guard let tab else { return false }
        return tab.isBroadcastInputEnabled
            || (AppSettings.shared.isCommandEnabled(.broadcastInput) && tab.canEnableBroadcastInput)
    }

    @discardableResult
    func toggle(_ tab: PaneTab? = nil) -> Bool {
        guard let target = tab ?? activeTab(), canToggle(target) else { return false }
        target.isBroadcastInputEnabled.toggle()
        return true
    }

    func isBroadcasting(from source: any TerminalBackendSurface) -> Bool {
        !targets(from: source).isEmpty
    }

    func broadcastKeyDown(_ event: NSEvent, from source: any TerminalBackendSurface) {
        let destinations = targets(from: source)
        guard !destinations.isEmpty else { return }
        isDispatching = true
        defer { isDispatching = false }
        for destination in destinations {
            destination.receiveBroadcastKeyDown(event)
        }
    }

    func broadcastText(_ text: String, from source: any TerminalBackendSurface) {
        guard !text.isEmpty else { return }
        let destinations = targets(from: source)
        guard !destinations.isEmpty else { return }
        isDispatching = true
        defer { isDispatching = false }
        for destination in destinations {
            destination.receiveBroadcastText(text)
        }
    }

    func broadcastPaste(_ text: String, from source: any TerminalBackendSurface) {
        guard !text.isEmpty else { return }
        let destinations = targets(from: source)
        guard !destinations.isEmpty else { return }
        isDispatching = true
        defer { isDispatching = false }
        for destination in destinations {
            destination.receiveBroadcastPaste(text)
        }
    }

    func menuItem(for surface: (any TerminalBackendSurface)? = nil) -> NSMenuItem {
        let item = NSMenuItem(
            title: AppCommand.broadcastInput.title,
            action: #selector(toggleBroadcastInput(_:)),
            keyEquivalent: ""
        )
        item.identifier = Self.menuIdentifier
        item.target = self
        item.representedObject = surface
        refresh(item)
        return item
    }

    func contextMenuItem(for surface: any TerminalBackendSurface) -> NSMenuItem? {
        guard let tab = tab(containing: surface),
            AppSettings.shared.isCommandEnabled(.broadcastInput) || tab.isBroadcastInputEnabled
        else { return nil }
        return menuItem(for: surface)
    }

    func refresh(_ menuItem: NSMenuItem) {
        let title = AppCommand.broadcastInput.title
        if menuItem.title != title { menuItem.title = title }
        let available = validateMenuItem(menuItem)
        if menuItem.isEnabled != available { menuItem.isEnabled = available }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        let title = AppCommand.broadcastInput.title
        if menuItem.title != title { menuItem.title = title }
        if menuItem.representedObject == nil {
            AppSettings.shared.applyCommandShortcut(to: menuItem, for: .broadcastInput)
        }
        let targetTab = targetTab(for: menuItem)
        let state: NSControl.StateValue = targetTab?.isBroadcastInputEnabled == true ? .on : .off
        if menuItem.state != state { menuItem.state = state }
        return canToggle(targetTab)
    }

    @objc private func toggleBroadcastInput(_ sender: NSMenuItem) {
        guard validateMenuItem(sender), let tab = targetTab(for: sender) else { return }
        _ = toggle(tab)
    }

    private func targetTab(for item: NSMenuItem) -> PaneTab? {
        if let surface = item.representedObject as? any TerminalBackendSurface {
            return tab(containing: surface)
        }
        return activeTab()
    }

    private func targets(from source: any TerminalBackendSurface) -> [any TerminalBackendSurface] {
        guard !isDispatching,
            AppSettings.shared.isCommandEnabled(.broadcastInput),
            !source.isReadOnly,
            !source.hintMode.isPresented,
            !TerminalHintMode.isPresented(in: source.window),
            !TerminalCopyModeController.isPresented(in: source.window),
            let sourceSession = source.events as? TerminalSession,
            sourceSession.isBroadcastWritable,
            let tab = tab(containing: source)
        else { return [] }
        tab.reconcileBroadcastInputState()
        guard tab.isBroadcastInputEnabled, !tab.isZoomed else { return [] }
        return tab.broadcastTargetSessions
            .filter { $0.surface !== source && $0.isBroadcastWritable }
            .map(\.surface)
    }
}
