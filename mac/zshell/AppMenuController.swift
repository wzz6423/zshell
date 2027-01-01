import AppKit
import Combine

@MainActor
final class AppMenuController: NSObject, NSMenuDelegate {
    enum Menu: String {
        case application = "zshell-application-menu"
        case file = "zshell-file-menu"
        case edit = "zshell-edit-menu"
        case view = "zshell-view-menu"
        case terminal = "zshell-terminal-menu"
        case window = "zshell-window-menu"
        case help = "zshell-help-menu"
        case projects = "zshell-projects-menu"
        case tabs = "zshell-tabs-menu"
        case browser = "zshell-browser-menu"
        case agents = "zshell-agents-menu"
        case notifications = "zshell-notifications-menu"
        case bookmarkedCommands = "zshell-bookmarked-commands-menu"
    }

    static let shared = AppMenuController()
    var openWindow: (() -> Void)?
    private var titleUpdates: [() -> Void] = []
    private var shortcutUpdates: [() -> Void] = []
    private var mainMenu: NSMenu?
    private var projectsMenu: NSMenu?
    private var tabsMenu: NSMenu?
    private var projectItems: [UUID: AppCommandMenuItem] = [:]
    private var tabItems: [UUID: AppCommandMenuItem] = [:]
    private weak var focusedManager: TerminalManager?
    private var managerObservation: AnyCancellable?
    private var windowObservations: [NSObjectProtocol] = []
    private var dynamicRefreshScheduled = false
    private var updaterObservation: AnyCancellable?

    private var manager: TerminalManager? { TerminalManager.activeWindowManager }

    static func submenu(_ identifier: Menu, in menu: NSMenu) -> NSMenu? {
        for item in menu.items {
            if item.identifier?.rawValue == identifier.rawValue { return item.submenu }
            if let child = item.submenu, let found = submenu(identifier, in: child) { return found }
        }
        return nil
    }

    func install() {
        guard mainMenu == nil else { return }
        let menu = TerminalCommandNavigationMenu()
        mainMenu = menu
        let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Zshell"
        let application = addMenu(to: menu, identifier: .application, title: { appName })
        standard(
            application, title: { String(localized: "About \(appName)") }, action: #selector(NSApplication.orderFrontStandardAboutPanel(_:))
        )
        command(
            application, title: { String(localized: "Check for Updates") },
            enabled: {
                Updater.shared.canCheckForUpdates && !Updater.shared.isUpdating
            }
        ) { Updater.shared.checkForUpdates() }
        application.addItem(.separator())
        command(application, title: { String(localized: "Settings…") }, key: ",") { SettingsWindowController.shared.show() }
        let keepAwake = addMenu(to: application, title: { String(localized: "Keep computer awake") })
        for mode in KeepAwakeMode.allCases {
            let item = command(keepAwake, title: { mode.title }) { AppSettings.shared.keepAwakeMode = mode }
            titleUpdates.append {
                let state: NSControl.StateValue = AppSettings.shared.keepAwakeMode == mode ? .on : .off
                if item.state != state { item.state = state }
            }
        }
        let secureKeyboardEntry = SecureKeyboardEntryController.shared.menuItem()
        application.addItem(secureKeyboardEntry)
        titleUpdates.append { _ = SecureKeyboardEntryController.shared.validateMenuItem(secureKeyboardEntry) }
        application.addItem(.separator())
        command(application, title: { String(localized: "Export Settings…") }) { SettingsImportExport.exportSettings() }
        command(application, title: { String(localized: "Import Settings…") }) { SettingsImportExport.importSettings() }
        application.addItem(.separator())
        NSApp.servicesMenu = addMenu(to: application, title: { String(localized: "Services") })
        application.addItem(.separator())
        standard(application, title: { String(localized: "Hide \(appName)") }, action: #selector(NSApplication.hide(_:)), key: "h")
        standard(
            application, title: { String(localized: "Hide Others") }, action: #selector(NSApplication.hideOtherApplications(_:)), key: "h",
            modifiers: [.command, .option])
        standard(application, title: { String(localized: "Show All") }, action: #selector(NSApplication.unhideAllApplications(_:)))
        application.addItem(.separator())
        standard(application, title: { String(localized: "Quit \(appName)") }, action: #selector(NSApplication.terminate(_:)), key: "q")

        let file = addMenu(to: menu, identifier: .file, title: { String(localized: "File") })
        managed(file, .newProject) { $0.requestNewProject() }
        managed(file, .newSSHProject) { $0.promptForSSHProject() }
        managed(file, .newSession) { $0.newSession() }
        managed(
            file, .reopenClosedSession,
            enabled: { $0.canReopenClosedSession }
        ) { $0.reopenClosedSession() }
        command(
            file, .togglePromptQueue,
            enabled: { [weak self] in
                GlobalTerminalOverlay.shared.focusedPromptQueueSession != nil || self?.manager?.canTogglePromptQueue == true
            }
        ) { [weak self] in
            if let session = GlobalTerminalOverlay.shared.focusedPromptQueueSession {
                if AppSettings.shared.promptQueueEnabled {
                    session.promptQueue.togglePresentation()
                } else {
                    SettingsWindowController.shared.show(category: .terminal, section: String(localized: "Prompt Queue"))
                }
            } else {
                self?.manager?.togglePromptQueue()
            }
        }
        managed(file, .newBrowserTab) { $0.newBrowserTab() }
        managed(file, .newBrowserPane, enabled: { $0.selectedProject != nil }) { $0.newBrowserPane() }
        command(file, .newWindow) { [weak self] in self?.openWindow?() }
        command(file, .closePane, enabled: { NSApp.keyWindow != nil }) { [weak self] in
            // 面板关闭仅归主工作区，设置等独立窗口保留 AppKit 的标准关闭行为。
            if let manager = self?.manager, manager.selectedProject != nil,
                NSApp.keyWindow?.identifier?.rawValue.hasPrefix("main") == true
            {
                manager.closeSelectedTab()
            } else {
                NSApp.keyWindow?.performClose(nil)
            }
        }
        file.addItem(.separator())
        managed(file, .saveFile) { $0.saveSelectedFile() }
        managed(file, .recoverDrafts) { EditorDraftRecoveryController.shared.show(for: $0) }
        managed(file, .importFiles, enabled: { $0.canImportFiles }) { $0.importFiles() }

        let edit = addMenu(to: menu, identifier: .edit, title: { String(localized: "Edit") })
        standard(edit, title: { String(localized: "Undo") }, action: NSSelectorFromString("undo:"), key: "z")
        standard(
            edit, title: { String(localized: "Redo") }, action: NSSelectorFromString("redo:"), key: "z", modifiers: [.command, .shift])
        edit.addItem(.separator())
        standard(edit, title: { String(localized: "Cut") }, action: #selector(NSText.cut(_:)), key: "x")
        standard(edit, title: { String(localized: "Copy") }, action: #selector(NSText.copy(_:)), key: "c")
        standard(edit, title: { String(localized: "Paste") }, action: #selector(NSText.paste(_:)), key: "v")
        let pasteSelection = TerminalPasteSelectionController.shared.menuItem()
        edit.addItem(pasteSelection)
        titleUpdates.append { TerminalPasteSelectionController.shared.refresh(pasteSelection) }
        standard(edit, title: { String(localized: "Delete") }, action: #selector(NSText.delete(_:)))
        standard(edit, title: { String(localized: "Select All") }, action: #selector(NSText.selectAll(_:)), key: "a")
        standard(
            edit, title: { String(localized: "Show Terminal Context Menu") }, action: NSSelectorFromString("showTerminalContextMenu:"),
            key: "\u{f70d}", modifiers: .shift)
        let find = addMenu(to: edit, title: { String(localized: "Find") })
        managed(find, .find, enabled: { $0.canFind }) { $0.performFindAction(.show) }
        managed(
            find, .findAndReplace, enabled: { $0.canReplace }
        ) { $0.performFindAction(.replace) }
        managed(find, .findNext, enabled: { $0.canFind }) { $0.performFindAction(.next) }
        managed(find, .findPrevious, enabled: { $0.canFind }) { $0.performFindAction(.previous) }
        managed(find, .useSelectionForFind, enabled: { $0.canFind }) {
            $0.performFindAction(.useSelection)
        }
        managed(find, .goToLine, enabled: { $0.canGoToLine }) { $0.showGoToLine() }
        find.addItem(.separator())
        managed(find, .searchWorkspace) { $0.showWorkspaceSearch() }
        managed(find, .searchFileContents, enabled: { $0.selectedProject?.isRemote == false }) {
            $0.showFileContentSearch()
        }
        edit.addItem(.separator())
        managed(edit, .clearTerminal, enabled: { $0.canClearActiveTerminal }) { $0.clearActiveTerminal() }

        let view = addMenu(to: menu, identifier: .view, title: { String(localized: "View") })
        managed(view, .commandPalette) { $0.toggleCommandPalette() }
        managed(view, .quickLaunch) { $0.toggleQuickLaunch() }
        view.addItem(.separator())
        managed(view, .toggleLeftSidebar) { $0.toggleLeftSidebar() }
        managed(view, .toggleRightSidebar, enabled: { $0.selectedProject != nil }) { $0.toggleSidebar() }
        managed(view, .toggleFilesPanel, enabled: { $0.selectedProject != nil }) { $0.togglePanel(.files) }
        managed(view, .toggleGitPanel, enabled: { $0.selectedProject != nil }) { $0.togglePanel(.git) }
        managed(
            view, .toggleInfoPanel,
            enabled: { $0.selectedProject != nil }
        ) { $0.togglePanel(.info) }
        view.addItem(.separator())
        managed(
            view, .toggleMarkdownPreview,
            enabled: { $0.canToggleMarkdownPreview }
        ) { $0.toggleMarkdownPreview() }
        let diffWrap = command(view, .toggleDiffWrapLines) {
            AppSettings.shared.diffWrapLines.toggle()
        }
        titleUpdates.append { diffWrap.state = AppSettings.shared.diffWrapLines ? .on : .off }
        managed(view, .toggleFPSCounter) { $0.toggleFPSCounter() }
        view.addItem(.separator())
        let browser = addMenu(to: view, identifier: .browser, title: { String(localized: "Browser") })
        managed(browser, .focusBrowserAddressBar, enabled: { $0.hasSelectedBrowser }) {
            $0.focusBrowserAddressBar()
        }
        managed(browser, .navigateBrowser, enabled: { $0.canNavigateSelectedBrowser }) {
            $0.navigateSelectedBrowser()
        }
        managed(browser, .browserBack, enabled: { $0.canGoBackInSelectedBrowser }) {
            $0.goBackInSelectedBrowser()
        }
        managed(browser, .browserForward, enabled: { $0.canGoForwardInSelectedBrowser }) {
            $0.goForwardInSelectedBrowser()
        }
        managed(browser, .reloadBrowser, enabled: { $0.hasSelectedBrowser }) {
            $0.reloadSelectedBrowser()
        }
        managed(browser, .stopBrowserLoading, enabled: { $0.hasSelectedBrowser }) { $0.stopSelectedBrowser() }
        browser.addItem(.separator())
        let pickBrowserElement = managed(
            browser, .browserPickElementForAgentDraft,
            enabled: { $0.canPickBrowserElementForAgentDraft }
        ) {
            $0.toggleBrowserElementPickerForAgentDraft()
        }
        titleUpdates.append { [weak self] in
            let state: NSControl.StateValue = self?.manager?.isBrowserElementPickerActive == true ? .on : .off
            if pickBrowserElement.state != state { pickBrowserElement.state = state }
        }
        browser.addItem(.separator())
        managed(browser, .browserZoomIn, enabled: { $0.canZoomInSelectedBrowser }) {
            $0.zoomInSelectedBrowser()
        }
        managed(browser, .browserZoomOut, enabled: { $0.canZoomOutSelectedBrowser }) {
            $0.zoomOutSelectedBrowser()
        }
        managed(browser, .browserResetZoom, enabled: { $0.canResetZoomInSelectedBrowser }) {
            $0.resetZoomInSelectedBrowser()
        }
        managed(browser, .browserConsole, enabled: { $0.hasSelectedBrowser }) {
            $0.toggleSelectedBrowserConsole()
        }
        managed(browser, .browserViewport, enabled: { $0.hasSelectedBrowser }) {
            $0.toggleSelectedBrowserViewport()
        }
        browser.addItem(.separator())
        managed(browser, .devServerPreview, enabled: { $0.canPreviewDevServer }) {
            $0.openSelectedDevServerPreview()
        }
        managed(browser, .openInDefaultBrowser, enabled: { $0.hasSelectedBrowser }) {
            $0.openSelectedPageInDefaultBrowser()
        }
        view.addItem(.separator())
        var registeredPanelCommands = Set<AppCommand>([.importFiles])
        for (title, commands) in [
            ({ String(localized: "Files") }, AppKitFileTreePanel.commands),
            ({ String(localized: "Git") }, GitPanelNSView.commands),
            ({ String(localized: "Info") }, SessionInfoPanelView.commands),
        ] {
            let submenu = addMenu(to: view, title: title)
            for panelCommand in commands where registeredPanelCommands.insert(panelCommand).inserted {
                managed(submenu, panelCommand, enabled: { $0.canPerformPanelCommand(panelCommand) }) {
                    $0.performPanelCommand(panelCommand)
                }
            }
            if commands == AppKitFileTreePanel.commands {
                let toggleBlame = managed(
                    submenu, .editorToggleGitBlame,
                    enabled: { $0.canToggleEditorGitBlame }
                ) { $0.toggleEditorGitBlame() }
                titleUpdates.append { [weak self] in
                    let state: NSControl.StateValue = self?.manager?.isFocusedFileBlameEnabled == true ? .on : .off
                    if toggleBlame.state != state { toggleBlame.state = state }
                }
            }
        }
        view.addItem(.separator())
        standard(
            view,
            title: {
                NSApp.keyWindow?.styleMask.contains(.fullScreen) == true
                    ? String(localized: "Exit Full Screen") : String(localized: "Enter Full Screen")
            }, action: #selector(NSWindow.toggleFullScreen(_:)), key: "f", modifiers: [.command, .control])

        let terminal = addMenu(to: menu, identifier: .terminal, title: { String(localized: "Terminal") })
        for fontCommand in TerminalFontZoomController.commands {
            command(
                terminal, fontCommand,
                enabled: { TerminalFontZoomController.focusedSurface != nil }
            ) {
                guard let surface = TerminalFontZoomController.focusedSurface else { return }
                TerminalFontZoomController.perform(fontCommand, on: surface)
            }
        }
        terminal.addItem(.separator())
        for forward in [false, true] {
            let navigation = TerminalCommandNavigationController.shared.menuItem(forward: forward)
            terminal.addItem(navigation)
            titleUpdates.append { TerminalCommandNavigationController.shared.refresh(navigation) }
        }
        let copyLastOutput = TerminalCopyLastOutputController.shared.menuItem()
        terminal.addItem(copyLastOutput)
        titleUpdates.append { TerminalCopyLastOutputController.shared.refresh(copyLastOutput) }
        terminal.addItem(.separator())
        command(
            terminal, .copyMode,
            enabled: { TerminalCopyModeController.shared.canOpen(in: TerminalManager.activeWindowManager) }
        ) { TerminalCopyModeController.shared.open(in: TerminalManager.activeWindowManager) }
        let readOnly = TerminalReadOnlyController.shared.menuItem()
        terminal.addItem(readOnly)
        titleUpdates.append { readOnly.title = String(localized: "Read Only") }
        let broadcastInput = TerminalBroadcastController.shared.menuItem()
        terminal.addItem(broadcastInput)
        titleUpdates.append { TerminalBroadcastController.shared.refresh(broadcastInput) }
        let nextCommandNotification = TerminalNextCommandNotificationController.shared.menuItem()
        terminal.addItem(nextCommandNotification)
        titleUpdates.append { TerminalNextCommandNotificationController.shared.refresh(nextCommandNotification) }
        command(
            terminal, .saveTerminalOutput,
            enabled: {
                TerminalOutputExportController.shared.canSave()
            }
        ) { TerminalOutputExportController.shared.save() }
        command(
            terminal, .saveRedactedOutput,
            enabled: { TerminalSharingPreviewController.shared.canSave() }
        ) { TerminalSharingPreviewController.shared.save() }
        let bookmarks = addMenu(to: terminal, identifier: .bookmarkedCommands, title: { String(localized: "Bookmarked Commands") })
        bookmarks.delegate = TerminalCommandBookmarkController.shared
        terminal.addItem(.separator())
        _ = addMenu(to: terminal, identifier: .agents, title: { String(localized: "Agents") })
        managed(terminal, .agentContextDraft, enabled: { $0.selectedProject != nil }) {
            AgentContextDraftController.shared.show(in: $0)
        }
        _ = addMenu(to: terminal, identifier: .notifications, title: { String(localized: "Notifications") })

        let windows = addMenu(to: menu, identifier: .window, title: { String(localized: "Window") })
        NSApp.windowsMenu = windows
        let projects = addMenu(to: windows, identifier: .projects, title: { String(localized: "Projects") })
        projectsMenu = projects
        managed(projects, .nextProject) { $0.selectNextProject() }
        managed(projects, .previousProject) { $0.selectPreviousProject() }
        managed(projects, .closeProject, enabled: { $0.selectedProject != nil }) {
            if let project = $0.selectedProject { $0.close(project) }
        }
        projects.addItem(.separator())

        let tabs = addMenu(to: windows, identifier: .tabs, title: { String(localized: "Tabs") })
        tabsMenu = tabs
        managed(tabs, .splitRight, enabled: { $0.canSplit }) { $0.splitRight() }
        managed(tabs, .splitDown, enabled: { $0.canSplit }) {
            $0.splitDown()
        }
        managed(tabs, .splitLeft, enabled: { $0.canSplit }) { $0.splitLeft() }
        managed(tabs, .splitUp, enabled: { $0.canSplit }) { $0.splitUp() }
        tabs.addItem(.separator())
        managed(tabs, .focusPaneLeft) {
            $0.focusPaneLeft()
        }
        managed(tabs, .focusPaneRight) {
            $0.focusPaneRight()
        }
        managed(tabs, .focusPaneUp) { $0.focusPaneUp() }
        managed(tabs, .focusPaneDown) {
            $0.focusPaneDown()
        }
        managed(tabs, .focusPreviousPane) { $0.focusPreviousPane() }
        managed(tabs, .focusNextPane) { $0.focusNextPane() }
        command(
            tabs, .focusLastActivePane,
            enabled: { TerminalManager.lastActivePaneTarget?.canFocusLastActivePane ?? false }
        ) { TerminalManager.focusLastActivePane() }
        command(
            tabs, .flashFocusedPane,
            enabled: { TerminalManager.canFlashFocusedPane }
        ) { TerminalManager.flashFocusedPane() }
        let swap = addMenu(to: tabs, title: { String(localized: "Swap Pane") })
        command(
            swap, .swapPaneLeft, title: { String(localized: "Left") },
            enabled: { TerminalManager.paneCommandTarget?.canSwapPane(toward: .left) ?? false }
        ) {
            TerminalManager.swapPane(toward: .left)
        }
        command(
            swap, .swapPaneRight, title: { String(localized: "Right") },
            enabled: { TerminalManager.paneCommandTarget?.canSwapPane(toward: .right) ?? false }
        ) {
            TerminalManager.swapPane(toward: .right)
        }
        command(
            swap, .swapPaneUp, title: { String(localized: "Up") },
            enabled: { TerminalManager.paneCommandTarget?.canSwapPane(toward: .up) ?? false }
        ) {
            TerminalManager.swapPane(toward: .up)
        }
        command(
            swap, .swapPaneDown, title: { String(localized: "Down") },
            enabled: { TerminalManager.paneCommandTarget?.canSwapPane(toward: .down) ?? false }
        ) {
            TerminalManager.swapPane(toward: .down)
        }
        for forward in [true, false] {
            command(
                tabs, forward ? .rotatePanesForward : .rotatePanesBackward,
                enabled: { TerminalManager.paneCommandTarget?.hasMultiplePanes == true }
            ) { TerminalManager.rotatePanes(forward: forward) }
        }
        tabs.addItem(.separator())
        managed(
            tabs, .togglePaneZoom, enabled: { $0.hasSplitPanes }
        ) { $0.togglePaneZoom() }
        managed(
            tabs, .equalizePanes, enabled: { $0.hasSplitPanes }
        ) { $0.equalizePanes() }
        let resize = addMenu(to: tabs, title: { String(localized: "Resize Pane") })
        managed(
            resize, .resizePaneUp, title: { String(localized: "Up") }, enabled: { $0.hasSplitPanes }
        ) { $0.resizePaneUp() }
        managed(
            resize, .resizePaneDown, title: { String(localized: "Down") }, enabled: { $0.hasSplitPanes }
        ) { $0.resizePaneDown() }
        managed(
            resize, .resizePaneLeft, title: { String(localized: "Left") }, enabled: { $0.hasSplitPanes }
        ) { $0.resizePaneLeft() }
        managed(
            resize, .resizePaneRight, title: { String(localized: "Right") }, enabled: { $0.hasSplitPanes }
        ) { $0.resizePaneRight() }
        tabs.addItem(.separator())
        managed(tabs, .nextTab) { $0.selectNextTab() }
        managed(tabs, .previousTab) { $0.selectPreviousTab() }
        managed(tabs, .moveTabLeft, enabled: { $0.canMoveSelectedTab(by: -1) }) {
            $0.moveSelectedTab(by: -1)
        }
        managed(tabs, .moveTabRight, enabled: { $0.canMoveSelectedTab(by: 1) }) {
            $0.moveSelectedTab(by: 1)
        }
        tabs.addItem(.separator())

        windows.addItem(.separator())
        standard(windows, title: { String(localized: "Minimize") }, action: #selector(NSWindow.performMiniaturize(_:)), key: "m")
        standard(windows, title: { String(localized: "Zoom") }, action: #selector(NSWindow.performZoom(_:)))
        WindowAlwaysOnTopController.shared.fallbackWindowProvider = {
            guard let window = TerminalManager.activeWindowManager?.presentationWindow,
                window.isVisible
            else { return nil }
            return window
        }
        let keepOnTop = command(
            windows, .toggleWindowAlwaysOnTop,
            enabled: {
                let controller = WindowAlwaysOnTopController.shared
                return controller.canToggle(controller.targetWindow())
            }
        ) {
            WindowAlwaysOnTopController.shared.toggle()
        }
        let keepOnTopState: () -> NSControl.StateValue = {
            let controller = WindowAlwaysOnTopController.shared
            return controller.isFloating(controller.targetWindow()) ? .on : .off
        }
        keepOnTop.stateProvider = keepOnTopState
        titleUpdates.append {
            let state = keepOnTopState()
            if keepOnTop.state != state { keepOnTop.state = state }
        }
        windows.addItem(.separator())
        standard(windows, title: { String(localized: "Bring All to Front") }, action: #selector(NSApplication.arrangeInFront(_:)))
        let help = addMenu(to: menu, identifier: .help, title: { String(localized: "Help") })
        NSApp.helpMenu = help
        standard(help, title: { String(localized: "Help") }, action: #selector(NSApplication.showHelp(_:)), key: "?")

        // AppKit 保留菜单实例，工作区内容重算不会移除顶层菜单。
        NSApp.mainMenu = menu
        updaterObservation = Updater.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.refresh()
        }
        for name in [
            NSWindow.didBecomeKeyNotification, NSWindow.didBecomeMainNotification, NSWindow.didResignKeyNotification,
            NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification,
            WindowAlwaysOnTopController.didChangeNotification,
        ] {
            windowObservations.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                })
        }
        refresh()
    }

    func refresh() {
        titleUpdates.forEach { $0() }
        shortcutUpdates.forEach { $0() }
        refreshDynamicItems()
    }

    func menuNeedsUpdate(_ menu: NSMenu) { refresh() }

    private func refreshDynamicItems() {
        let manager = manager
        if focusedManager !== manager {
            focusedManager = manager
            managerObservation = manager?.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
                self?.scheduleDynamicRefresh()
            }
        }
        if let projectsMenu {
            let switchProjectEnabled = AppSettings.shared.isCommandEnabled(.switchProject)
            let projects = Array((manager?.visibleSidebarProjects ?? []).prefix(9))
            let ids = Set(projects.map(\.id))
            for id in projectItems.keys.filter({ !ids.contains($0) }) {
                if let item = projectItems.removeValue(forKey: id) { projectsMenu.removeItem(item) }
            }
            for (index, project) in projects.enumerated() {
                let id = project.id
                let item =
                    projectItems[id]
                    ?? AppCommandMenuItem(
                        title: project.name,
                        enabled: { [weak self] in
                            AppSettings.shared.isCommandEnabled(.switchProject)
                                && self?.manager?.visibleSidebarProjects.contains { $0.id == id } == true
                        }
                    ) { [weak self] in
                        guard let manager = self?.manager,
                            let index = manager.visibleSidebarProjects.firstIndex(where: { $0.id == id })
                        else { return }
                        manager.selectProject(index: index)
                    }
                projectItems[id] = item
                if item.title != project.name { item.title = project.name }
                let state: NSControl.StateValue = manager?.selectedProjectID == id ? .on : .off
                if item.state != state { item.state = state }
                item.apply(switchProjectEnabled ? CommandShortcut(character: Character("\(index + 1)"), modifiers: .command) : nil)
                place(item, in: projectsMenu, at: index + 4)
            }
        }
        if let tabsMenu {
            let switchTabEnabled = AppSettings.shared.isCommandEnabled(.switchTab)
            let tabs = Array((manager?.selectedProject?.tabsInStripOrder ?? []).prefix(9))
            let ids = Set(tabs.map(\.id))
            for id in tabItems.keys.filter({ !ids.contains($0) }) {
                if let item = tabItems.removeValue(forKey: id) { tabsMenu.removeItem(item) }
            }
            let start = tabsMenu.items.count - tabItems.count
            for (index, tab) in tabs.enumerated() {
                let id = tab.id
                let title = tab.displayTitle ?? String(localized: "Tab \(index + 1)")
                let item =
                    tabItems[id]
                    ?? AppCommandMenuItem(
                        title: title,
                        enabled: { [weak self] in
                            AppSettings.shared.isCommandEnabled(.switchTab)
                                && self?.manager?.selectedProject?.tabs.contains { $0.id == id } == true
                        }
                    ) { [weak self] in
                        guard let manager = self?.manager,
                            let index = manager.selectedProject?.tabsInStripOrder.firstIndex(where: { $0.id == id })
                        else { return }
                        manager.selectTab(index: index)
                    }
                tabItems[id] = item
                if item.title != title { item.title = title }
                let state: NSControl.StateValue = manager?.selectedProject?.selectedTabID == id ? .on : .off
                if item.state != state { item.state = state }
                item.apply(switchTabEnabled ? CommandShortcut(character: Character("\(index + 1)"), modifiers: .control) : nil)
                place(item, in: tabsMenu, at: start + index)
            }
        }
    }

    private func scheduleDynamicRefresh() {
        guard !dynamicRefreshScheduled else { return }
        dynamicRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.dynamicRefreshScheduled = false
            self?.refreshDynamicItems()
        }
    }

    private func place(_ item: NSMenuItem, in menu: NSMenu, at index: Int) {
        if item.menu === menu, menu.index(of: item) == index { return }
        item.menu?.removeItem(item)
        menu.insertItem(item, at: index)
    }

    private func addMenu(to parent: NSMenu, identifier: Menu? = nil, title: @escaping () -> String) -> NSMenu {
        let item = NSMenuItem(title: title(), action: nil, keyEquivalent: "")
        if let identifier { item.identifier = .init(identifier.rawValue) }
        let menu = NSMenu(title: item.title)
        menu.delegate = self
        item.submenu = menu
        parent.addItem(item)
        titleUpdates.append {
            let title = title()
            if item.title != title { item.title = title }
            if let menu = item.submenu, menu.title != title { menu.title = title }
        }
        return menu
    }

    private func standard(
        _ menu: NSMenu, title: @escaping () -> String, action: Selector,
        key: String = "", modifiers: NSEvent.ModifierFlags = .command
    ) {
        let item = NSMenuItem(title: title(), action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        menu.addItem(item)
        titleUpdates.append {
            let value = title(); if item.title != value { item.title = value }
        }
    }

    @discardableResult
    private func command(
        _ menu: NSMenu, _ appCommand: AppCommand, title: (() -> String)? = nil,
        enabled: @escaping () -> Bool = { true }, action: @escaping () -> Void
    ) -> AppCommandMenuItem {
        let item = command(menu, title: title ?? { appCommand.title }, enabled: enabled, action: action)
        item.appCommand = appCommand
        item.identifier = .init(appCommand.rawValue)
        shortcutUpdates.append { AppSettings.shared.applyCommandShortcut(to: item, for: appCommand) }
        return item
    }

    @discardableResult
    private func command(
        _ menu: NSMenu, title: @escaping () -> String, key: String = "",
        modifiers: NSEvent.ModifierFlags = .command,
        enabled: @escaping () -> Bool = { true }, action: @escaping () -> Void
    ) -> AppCommandMenuItem {
        let item = AppCommandMenuItem(title: title(), enabled: enabled, action: action)
        item.keyEquivalent = key
        item.keyEquivalentModifierMask = key.isEmpty ? [] : modifiers
        menu.addItem(item)
        titleUpdates.append {
            let value = title(); if item.title != value { item.title = value }
        }
        return item
    }

    @discardableResult
    private func managed(
        _ menu: NSMenu, _ appCommand: AppCommand,
        title: (() -> String)? = nil,
        enabled: @escaping (TerminalManager) -> Bool = { _ in true },
        action: @escaping (TerminalManager) -> Void
    ) -> AppCommandMenuItem {
        command(menu, appCommand, title: title, enabled: { [weak self] in self?.manager.map(enabled) ?? false }) { [weak self] in
            if let manager = self?.manager { action(manager) }
        }
    }

    @discardableResult
    private func managed(
        _ menu: NSMenu, title: @escaping () -> String, key: String = "",
        modifiers: NSEvent.ModifierFlags = .command,
        enabled: @escaping (TerminalManager) -> Bool = { _ in true },
        action: @escaping (TerminalManager) -> Void
    ) -> AppCommandMenuItem {
        command(
            menu, title: title, key: key, modifiers: modifiers,
            enabled: { [weak self] in
                self?.manager.map(enabled) ?? false
            }
        ) { [weak self] in if let manager = self?.manager { action(manager) } }
    }
}

/// 与项目已有的闭包菜单项相同，由 AppKit 在执行快捷键前验证当前工作区状态。
@MainActor
private final class AppCommandMenuItem: NSMenuItem, NSMenuItemValidation {
    var appCommand: AppCommand?
    var stateProvider: (() -> NSControl.StateValue)?
    private let onAction: () -> Void
    private let isAvailable: () -> Bool

    init(title: String, enabled: @escaping () -> Bool, action: @escaping () -> Void) {
        isAvailable = enabled
        onAction = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let stateProvider {
            let nextState = stateProvider()
            if menuItem.state != nextState { menuItem.state = nextState }
        }
        return (appCommand.map { AppSettings.shared.isCommandEnabled($0) } ?? true) && isAvailable()
    }
    @objc private func invoke() { if validateMenuItem(self) { onAction() } }
    func apply(_ shortcut: CommandShortcut?) {
        let key = shortcut.map { String($0.character) } ?? ""
        let modifiers = shortcut?.modifiers ?? []
        if keyEquivalent != key { keyEquivalent = key }
        if keyEquivalentModifierMask != modifiers { keyEquivalentModifierMask = modifiers }
    }
}
