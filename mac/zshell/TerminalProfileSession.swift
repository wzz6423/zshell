import AppKit

nonisolated enum TerminalProfileSelection: Equatable {
    case automatic
    case original
    case profile(UUID)
}

extension TerminalSession {
    var terminalProfileContext: TerminalProfileContext {
        if let connection = remoteConnection {
            guard remoteStatus?.state == .connected else { return .init() }
            var context = remoteStatus?.profileContext ?? .init()
            // Older servers have no process metadata. Only the configured
            // connection target is known; relay PIDs describe this Mac.
            switch try? connection.host.endpoint() {
            case .ssh(let endpoint):
                context.hostAlias = endpoint.host
                if context.host == nil { context.host = endpoint.host }
                if context.user == nil { context.user = endpoint.user }
            case .tailscale(let host, _):
                context.hostAlias = host
                if context.host == nil { context.host = host }
            case nil:
                break
            }
            return context
        }
        if case .ssh(let endpoint, _, _) = remotePasteTarget {
            return .init(host: endpoint.host, user: endpoint.user)
        }
        if remotePasteTarget == .unavailable { return .init() }
        let pid = surface.foregroundPid ?? shellPid
        return .init(
            host: ProcessInfo.processInfo.hostName,
            user: pid.flatMap(processEffectiveUser(pid:)),
            directory: pid.flatMap(processWorkingDirectory(pid:)) ?? currentDirectoryPath,
            program: pid.flatMap(processExecutablePath(pid:)),
            hostAlias: "localhost"
        )
    }
}

@MainActor
final class TerminalProfileMenuTarget: NSObject, NSMenuItemValidation {
    private static let settingsMenuTarget = TerminalProfileMenuTarget()
    weak var session: TerminalSession?

    static func installMenu(in mainMenu: NSMenu) {
        guard let terminal = AppMenuController.submenu(.terminal, in: mainMenu) else { return }
        let identifier = NSUserInterfaceItemIdentifier("zshell-manage-terminal-profiles")
        let item =
            terminal.items.first(where: { $0.identifier == identifier })
            ?? NSMenuItem(title: String(localized: "Manage Terminal Profiles…"), action: #selector(manageProfiles), keyEquivalent: "")
        if item.identifier != identifier { item.identifier = identifier }
        if item.target !== settingsMenuTarget { item.target = settingsMenuTarget }
        AppSettings.shared.configureCommandMenuItem(item, for: .terminalProfiles, available: settingsMenuTarget.validateMenuItem(item))
        let hidden = !AppSettings.shared.isCommandEnabled(.terminalProfiles)
        if item.isHidden != hidden { item.isHidden = hidden }
        if item.menu == nil { terminal.addItem(item) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard AppSettings.shared.isCommandEnabled(.terminalProfiles) else { return false }
        return self !== Self.settingsMenuTarget || AppWindowPresentation.hostWindow() != nil
    }

    func menuItem() -> NSMenuItem {
        let profiles = AppSettings.shared.terminalProfiles
        if profiles.isEmpty {
            return item(String(localized: "Manage Terminal Profiles…"), #selector(manageProfiles))
        }
        let parent = NSMenuItem(title: String(localized: "Terminal Profiles"), action: nil, keyEquivalent: "")
        let menu = NSMenu(title: parent.title)
        menu.autoenablesItems = false
        let automatic = item(String(localized: "Automatic"), #selector(selectAutomatic))
        automatic.state = session?.terminalProfileSelection == .automatic ? .on : .off
        menu.addItem(automatic)
        let original = item(String(localized: "Original Settings"), #selector(selectOriginal))
        original.state = session?.terminalProfileSelection == .original ? .on : .off
        menu.addItem(original)
        menu.addItem(.separator())
        for profile in profiles {
            let entry = item(profile.name, #selector(selectProfile(_:)))
            entry.representedObject = profile.id.uuidString
            entry.state = session?.activeTerminalProfileID == profile.id ? .on : .off
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(item(String(localized: "Manage Terminal Profiles…"), #selector(manageProfiles)))
        parent.submenu = menu
        return parent
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        item.isEnabled = validateMenuItem(item)
        return item
    }

    @objc private func selectAutomatic() {
        guard AppSettings.shared.isCommandEnabled(.terminalProfiles) else { return }
        session?.selectTerminalProfile(.automatic)
    }
    @objc private func selectOriginal() {
        guard AppSettings.shared.isCommandEnabled(.terminalProfiles) else { return }
        session?.selectTerminalProfile(.original)
    }
    @objc private func selectProfile(_ sender: NSMenuItem) {
        guard AppSettings.shared.isCommandEnabled(.terminalProfiles),
            let raw = sender.representedObject as? String, let id = UUID(uuidString: raw)
        else { return }
        session?.selectTerminalProfile(.profile(id))
    }
    @objc private func manageProfiles() {
        guard AppSettings.shared.isCommandEnabled(.terminalProfiles) else { return }
        TerminalProfileEditor.show(relativeTo: session?.surface.window ?? NSApp.keyWindow)
    }
}
