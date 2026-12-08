import AppKit
import Combine

/// 原位更新 AppKit 菜单，保留动作与快捷键；项目和标签页名称直接显示原值。
@MainActor
final class AppMenuLocalization: NSObject {
    static let shared = AppMenuLocalization()
    private var refreshScheduled = false
    private var shortcutObservation: AnyCancellable?
    private weak var applicationDelegate: ZshellApplicationDelegate?

    func start(applicationDelegate: ZshellApplicationDelegate) {
        self.applicationDelegate = applicationDelegate
        let settings = AppSettings.shared
        shortcutObservation = Publishers.MergeMany([
            settings.$commandShortcuts.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$unboundCommandShortcuts.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$disabledCommands.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$terminalTextHints.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$promptQueueEnabled.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$commandPaletteEnabled.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$quickTerminalEnabled.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
            settings.$quickTerminalShortcut.removeDuplicates().map { _ in () }.eraseToAnyPublisher(),
        ]).receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        for name in [AppLocalization.didChange, NSMenu.didBeginTrackingNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(refresh), name: name, object: nil)
        }
        for name in [NSMenu.didAddItemNotification, NSMenu.didChangeItemNotification, NSMenu.didRemoveItemNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(scheduleRefresh), name: name, object: nil)
        }
        refresh()
    }

    @objc private func scheduleRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refresh()
        }
    }

    @objc private func refresh() {
        AppMenuController.shared.refresh()
        applicationDelegate?.restoreTerminalMenus()
        guard let menu = NSApp.mainMenu else { return }
        AgentConversationHistoryController.shared.installMenu(in: menu)
        TerminalNotificationCenterController.shared.installMenu(in: menu)
        BrowserProfileImportController.shared.installMenu(in: menu)
        WorkspaceTemplateController.shared.installMenu(in: menu)
        TerminalCommandHistoryController.shared.installMenu(in: menu)
        TerminalHintMenu.shared.install(in: menu)
        refreshActions(in: menu)
    }

    private func refreshActions(in menu: NSMenu) {
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Zshell"
        for item in menu.items {
            if let submenu = item.submenu, submenu === NSApp.servicesMenu { item.title = String(localized: "Services") }
            if let action = item.action {
                let title: String?
                switch NSStringFromSelector(action) {
                case "newSessionInWorktree":
                    title = AppCommand.newSessionInWorktree.title
                    AppSettings.shared.applyCommandShortcut(to: item, for: .newSessionInWorktree)
                case "orderFrontStandardAboutPanel:": title = String(localized: "About \(appName)")
                case "hide:": title = String(localized: "Hide \(appName)")
                case "hideOtherApplications:": title = String(localized: "Hide Others")
                case "unhideAllApplications:": title = String(localized: "Show All")
                case "terminate:": title = String(localized: "Quit \(appName)")
                case "quitAndEndAllSessions": title = String(localized: "Quit and End All Sessions")
                case "undo:": title = String(localized: "Undo")
                case "redo:": title = String(localized: "Redo")
                case "cut:": title = String(localized: "Cut")
                case "copy:": title = String(localized: "Copy")
                case "paste:": title = String(localized: "Paste")
                case "pasteAsPlainText:": title = String(localized: "Paste and Match Style")
                case "delete:": title = String(localized: "Delete")
                case "selectAll:": title = String(localized: "Select All")
                case "showTerminalContextMenu:": title = String(localized: "Show Terminal Context Menu")
                case "performMiniaturize:": title = String(localized: "Minimize")
                case "performZoom:": title = String(localized: "Zoom")
                case "arrangeInFront:": title = String(localized: "Bring All to Front")
                case "toggleFullScreen:":
                    title =
                        NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
                        ? String(localized: "Exit Full Screen") : String(localized: "Enter Full Screen")
                case "editProjectTerminalEnvironment": title = String(localized: "Project Terminal Environment…")
                case "editTabTerminalEnvironment": title = String(localized: "Tab Terminal Environment…")
                case "toggleQuickTerminal":
                    title = String(localized: "Quick Terminal")
                    let hidden = !AppSettings.shared.quickTerminalEnabled
                    if item.isHidden != hidden { item.isHidden = hidden }
                case "searchTerminalLogs": title = String(localized: "Search Terminal Logs")
                default: title = nil
                }
                if let title, item.title != title { item.title = title }
            }
            if let submenu = item.submenu { refreshActions(in: submenu) }
        }
    }
}
