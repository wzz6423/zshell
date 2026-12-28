//
//  FinderService.swift
//  zshell
//

import AppKit

/// Provides Zshell's Finder service. The advertised menu item lives in
/// Info.plist; AppKit forwards matching service requests to this object.
@MainActor
final class ZshellApplicationDelegate: NSObject, NSApplicationDelegate, NSMenuItemValidation {
    private var workspaceWindows: [ZshellWorkspaceWindowController] = []
    private var isTerminationPending = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        SSHAgentEnvironment.shared.warmUp()
        AppSettings.shared.applyAppearance()
        AppSettings.shared.applyApplicationIcon()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        WindowScreenConstraint.shared.start()
        WindowAlwaysOnTopController.shared.start()
        AppMenuController.shared.install()
        KeepAwakeController.shared.start()
        SecureKeyboardEntryController.shared.start()
        BrowserAccessController.shared.start()
        EditorDraftStore.shared.archive.startExpiryCleanup()
        let open: () -> Void = { [weak self] in self?.openWorkspaceWindow() }
        AppMenuController.shared.openWindow = open
        TerminalManager.registerWindowOpener(open)
        restoreTerminalMenus()
        AppMenuLocalization.shared.start(applicationDelegate: self)
        GlobalTerminalOverlay.shared.start()
        ApplicationPresenceController.shared.start()
        openWorkspaceWindow()
        TerminalManager.openRestoredWindows(open)
    }

    private func openWorkspaceWindow() {
        let names = Set(workspaceWindows.compactMap { $0.window?.identifier?.rawValue })
        let number = (1...).first { !names.contains("main-AppWindow-\($0)") }!
        let controller = ZshellWorkspaceWindowController(number: number)
        workspaceWindows.append(controller)
        controller.onClose = { [weak self, weak controller] in
            self?.workspaceWindows.removeAll { $0 === controller }
        }
        controller.showWindow(nil)
        controller.window?.makeKeyAndOrderFront(nil)
        AppMenuController.shared.refresh()
    }

    func restoreTerminalMenus() {
        installTerminalEnvironmentMenu()
        refreshTerminalEnvironmentShortcuts()
        installEndAllSessionsMenu()
        if let menu = NSApp.mainMenu,
            let search = AppMenuController.submenu(.terminal, in: menu)?.items.first(where: { $0.action == #selector(searchTerminalLogs) })
        {
            AppSettings.shared.configureCommandMenuItem(
                search, for: .searchTerminalLogs, available: TerminalManager.activeWindowManager != nil)
        }
    }

    private func refreshTerminalEnvironmentShortcuts() {
        guard let mainMenu = NSApp.mainMenu, let menu = AppMenuController.submenu(.terminal, in: mainMenu) else { return }
        for item in menu.items {
            let command: AppCommand
            switch item.action {
            case #selector(editProjectTerminalEnvironment): command = .projectTerminalEnvironment
            case #selector(editTabTerminalEnvironment): command = .tabTerminalEnvironment
            default: continue
            }
            AppSettings.shared.applyCommandShortcut(to: item, for: command)
            let enabled = validateMenuItem(item)
            if item.isEnabled != enabled { item.isEnabled = enabled }
        }
    }

    private func installTerminalEnvironmentMenu() {
        guard let mainMenu = NSApp.mainMenu,
            let submenu = AppMenuController.submenu(.terminal, in: mainMenu),
            !submenu.items.contains(where: { $0.action == #selector(toggleQuickTerminal) })
        else { return }
        let worktree = NSMenuItem(
            title: AppCommand.newSessionInWorktree.title,
            action: #selector(newSessionInWorktree), keyEquivalent: "t")
        worktree.keyEquivalentModifierMask = [.command, .option]
        let quickTerminal = NSMenuItem(
            title: String(localized: "Quick Terminal"),
            action: #selector(toggleQuickTerminal),
            keyEquivalent: ""
        )
        let search = NSMenuItem(
            title: AppCommand.searchTerminalLogs.title,
            action: #selector(searchTerminalLogs), keyEquivalent: "")
        let projectEnvironment = NSMenuItem(
            title: String(localized: "Project Terminal Environment…"),
            action: #selector(editProjectTerminalEnvironment),
            keyEquivalent: ""
        )
        let tabEnvironment = NSMenuItem(
            title: String(localized: "Tab Terminal Environment…"),
            action: #selector(editTabTerminalEnvironment),
            keyEquivalent: ""
        )
        let items: [NSMenuItem] = [worktree, .separator(), quickTerminal, search, .separator(), projectEnvironment, tabEnvironment]
        for (index, item) in items.enumerated() {
            if item.action != nil { item.target = self }
            submenu.insertItem(item, at: index)
        }
    }

    private func installEndAllSessionsMenu() {
        guard let menu = NSApp.mainMenu?.items.first?.submenu,
            !menu.items.contains(where: { $0.action == #selector(quitAndEndAllSessions) })
        else { return }
        let item = NSMenuItem(
            title: String(localized: "Quit and End All Sessions"),
            action: #selector(quitAndEndAllSessions), keyEquivalent: ""
        )
        item.target = self
        let index = menu.items.firstIndex { $0.action == #selector(NSApplication.terminate(_:)) } ?? menu.items.count
        menu.insertItem(item, at: index)
    }

    @objc private func quitAndEndAllSessions() {
        TerminalManager.requestApplicationQuit(endAll: true)
    }

    @objc private func toggleQuickTerminal() {
        GlobalTerminalOverlay.shared.toggle()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminationPending else { return .terminateLater }
        isTerminationPending = true
        Task { @MainActor in
            guard await TerminalManager.confirmApplicationQuit() else {
                isTerminationPending = false
                sender.reply(toApplicationShouldTerminate: false)
                return
            }
            ApplicationPresenceController.shared.prepareForTermination()
            KeepAwakeController.shared.stop()
            SecureKeyboardEntryController.shared.stop()
            BrowserAccessController.shared.stop()
            TerminalManager.prepareForApplicationQuit()
            SSHAgentEnvironment.shared.cleanup()
            await LocalRemoteSharing.shared.stop()?.value
            await TerminalNotificationService.shared.history.flush()
            // AppKit can otherwise exit before the PTY grace-period tasks
            // force-stop background jobs that ignored the initial hangup.
            await TerminalManager.waitForApplicationQuitTeardown()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        TerminalManager.showWorkspace()
        return false
    }

    @objc private func editProjectTerminalEnvironment() {
        guard AppSettings.shared.isCommandEnabled(.projectTerminalEnvironment) else { return }
        guard let project = TerminalManager.activeWindowManager?.selectedProject else {
            NSSound.beep()
            return
        }
        TerminalEnvironmentEditorController.show(project: project)
    }

    @objc private func searchTerminalLogs() {
        guard AppSettings.shared.isCommandEnabled(.searchTerminalLogs), let manager = TerminalManager.activeWindowManager else { return }
        WorkspaceLogSearchController.shared.show(for: manager)
    }

    @objc private func newSessionInWorktree() {
        TerminalManager.activeWindowManager?.promptForWorktreeSession()
    }

    @objc private func editTabTerminalEnvironment() {
        guard AppSettings.shared.isCommandEnabled(.tabTerminalEnvironment) else { return }
        guard let project = TerminalManager.activeWindowManager?.selectedProject,
            let tab = project.selectedTab
        else {
            NSSound.beep()
            return
        }
        TerminalEnvironmentEditorController.show(project: project, tab: tab)
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(newSessionInWorktree):
            TerminalManager.activeWindowManager?.selectedProject?.isRemote == false
        case #selector(editProjectTerminalEnvironment):
            AppSettings.shared.isCommandEnabled(.projectTerminalEnvironment)
                && TerminalManager.activeWindowManager?.selectedProject != nil
        case #selector(searchTerminalLogs):
            AppSettings.shared.isCommandEnabled(.searchTerminalLogs) && TerminalManager.activeWindowManager != nil
        case #selector(editTabTerminalEnvironment):
            AppSettings.shared.isCommandEnabled(.tabTerminalEnvironment)
                && TerminalManager.activeWindowManager?.selectedProject?.selectedTab != nil
        default:
            true
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        KeepAwakeController.shared.stop()
        SecureKeyboardEntryController.shared.stop()
        WindowScreenConstraint.shared.stop()
        WindowAlwaysOnTopController.shared.stop()
        ApplicationPresenceController.shared.stop()
        GlobalTerminalOverlay.shared.stop()
    }

    /// Opens every directory Finder placed on the service pasteboard as a
    /// project in the active Zshell window.
    @objc func openInZshell(
        _ pasteboard: NSPasteboard,
        userData: String?,
        error: AutoreleasingUnsafeMutablePointer<NSString?>
    ) {
        let directories = Self.directories(from: pasteboard)
        guard !directories.isEmpty else {
            error.pointee = String(localized: "Select one or more folders to open in Zshell.") as NSString
            return
        }

        NSApp.activate()
        TerminalManager.openDirectories(directories)
    }

    static func directories(from pasteboard: NSPasteboard) -> [String] {
        let filenamesType = NSPasteboard.PasteboardType("NSFilenamesPboardType")
        var candidates = pasteboard.propertyList(forType: filenamesType) as? [String] ?? []

        if candidates.isEmpty,
            let urls = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL]
        {
            candidates = urls.map(\.path)
        }

        if candidates.isEmpty, let text = pasteboard.string(forType: .string) {
            candidates = text.split(whereSeparator: \.isNewline).map(String.init)
        }

        var seen = Set<String>()
        return candidates.compactMap { candidate in
            guard let directory = normalizedDirectory(candidate),
                seen.insert(directory).inserted
            else { return nil }
            return directory
        }
    }

    static func normalizedDirectory(_ candidate: String) -> String? {
        let path: String
        if let url = URL(string: candidate), url.isFileURL {
            path = url.path
        } else {
            path = (candidate as NSString).expandingTildeInPath
        }

        let standardized = URL(
            fileURLWithPath: path,
            isDirectory: true
        ).standardizedFileURL.path
        var isDirectory: ObjCBool = false
        guard
            FileManager.default.fileExists(
                atPath: standardized,
                isDirectory: &isDirectory
            ), isDirectory.boolValue
        else { return nil }
        return standardized
    }
}
