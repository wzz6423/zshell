import AppKit
import ObjectiveC.runtime

@MainActor
protocol TerminalBackendSurface: NSView {
    var events: AnyObject? { get }
    var commandRouting: TerminalCommandRouting { get }
    var commandRecords: [TerminalCommandRecord] { get }
    var isReadOnly: Bool { get set }
    func commandRegion(at location: TerminalCommandOutputLocation) -> TerminalCommandRegion?
    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart) -> String?
    @discardableResult func revealCommand(at location: TerminalCommandOutputLocation) -> Bool
    @discardableResult func selectCommand(at location: TerminalCommandOutputLocation) -> Bool
}

@MainActor
final class TerminalCommandRouting { var blocksCommands = false }

@MainActor
final class TerminalSession {
    struct FindFixture { var isPresented = false }
    let id = UUID()
    let surface: any TerminalBackendSurface
    var hasExited = false
    var isTerminating = false
    var commandBookmarks = TerminalCommandBookmarks()
    var find = FindFixture()
    var commandNavigation = TerminalCommandNavigation()
    var commandScrollPosition: (topRow: UInt64, totalRows: UInt64, viewportRows: UInt64)? = (2, 20, 5)
    init(_ surface: any TerminalBackendSurface) { self.surface = surface }
}

@MainActor
private final class CopySurface: NSView, TerminalBackendSurface {
    override var acceptsFirstResponder: Bool { true }
    var events: AnyObject?
    var isReadOnly = false
    var selectedText = "SELECTION_SENTINEL"
    let commandRouting = TerminalCommandRouting()
    var commandRecords: [TerminalCommandRecord] = []
    var regions: [TerminalCommandOutputLocation: TerminalCommandRegion] = [:]
    var texts: [TerminalCommandOutputLocation: String] = [:]
    var extractions: [TerminalCommandOutputLocation] = []
    var reveals: [TerminalCommandOutputLocation] = []
    var selections: [TerminalCommandOutputLocation] = []
    func selectCommand(at location: TerminalCommandOutputLocation) -> Bool {
        selections.append(location)
        return regions[location] != nil
    }
    func revealCommand(at location: TerminalCommandOutputLocation) -> Bool {
        reveals.append(location)
        return regions[location] != nil
    }
    func commandRegion(at location: TerminalCommandOutputLocation) -> TerminalCommandRegion? { regions[location] }
    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart) -> String? {
        extractions.append(location)
        return texts[location]
    }
}

@MainActor
private final class CopyApplication: NSApplication {
    var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? { fixtureWindow }
}

@MainActor
private final class CopyWindow: NSWindow { override var isVisible: Bool { true } }

@main
@MainActor
struct TerminalCopyLastOutputTests {
    static func main() {
        let app = CopyApplication.shared as! CopyApplication
        app.setActivationPolicy(.prohibited)
        let board = NSPasteboard(name: .init("sh.zshell.copy-model-test.\(UUID().uuidString)"))
        let method = class_getClassMethod(NSPasteboard.self, NSSelectorFromString("generalPasteboard"))!
        let replacement: @convention(block) (AnyObject) -> NSPasteboard = { _ in board }
        let replacementIMP = imp_implementationWithBlock(replacement)
        let originalIMP = method_setImplementation(method, replacementIMP)
        defer {
            method_setImplementation(method, originalIMP)
            imp_removeBlock(replacementIMP)
            board.releaseGlobally()
        }
        let window = CopyWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 100, height: 100), styleMask: [], backing: .buffered, defer: false)
        let surface = CopySurface()
        let session = TerminalSession(surface)
        surface.events = session
        window.contentView = surface
        app.fixtureWindow = window
        precondition(window.makeFirstResponder(surface))
        let controller = TerminalCopyLastOutputController.shared
        let item = controller.menuItem()
        let surfaceID = UUID()
        let older = TerminalCommandOutputLocation(surfaceID: surfaceID, blockID: 1)
        let latest = TerminalCommandOutputLocation(surfaceID: surfaceID, blockID: 2)
        let region = TerminalCommandRegion(
            promptStart: .init(row: 0, column: 0), inputStart: .init(row: 0, column: 1),
            outputStart: .init(row: 1, column: 0), outputEnd: .init(row: 2, column: 0))
        func record(_ location: TerminalCommandOutputLocation?, finished: Bool = true) -> TerminalCommandRecord {
            .init(id: UUID(), command: "fixture", startedAt: Date(), finishedAt: finished ? Date() : nil, outputLocation: location)
        }
        func invokeUnchanged() {
            board.clearContents()
            board.setString("MODEL_SENTINEL", forType: .string)
            let revision = board.changeCount
            (item.target as! NSObject).perform(item.action!, with: item)
            precondition(board.changeCount == revision && board.string(forType: .string) == "MODEL_SENTINEL")
        }
        surface.regions = [older: region, latest: region]
        surface.texts = [older: "older output", latest: String(repeating: "大输出\n", count: 100_000)]
        surface.commandRecords = [record(older), record(latest), record(nil, finished: false)]
        for _ in 0 ..< 1_000 { controller.refresh(item); precondition(item.isEnabled) }
        precondition(surface.extractions.isEmpty, "menu refresh must not allocate full command output")
        print("PASS 1000 production menu refreshes perform zero text extractions")
        (item.target as! NSObject).perform(item.action!, with: item)
        precondition(surface.extractions == [latest] && board.string(forType: .string) == surface.texts[latest])
        print("PASS execution extracts only the newest completed record once")
        surface.commandRecords = [record(older), record(nil)]
        precondition(!controller.validateMenuItem(item))
        invokeUnchanged()
        surface.commandRecords = [record(older), record(latest)]
        surface.regions.removeValue(forKey: latest)
        precondition(!controller.validateMenuItem(item))
        invokeUnchanged()
        print("PASS missing latest location or region never falls back to a retained older result")
        surface.regions[latest] = region
        surface.texts.removeValue(forKey: latest)
        precondition(controller.validateMenuItem(item))
        invokeUnchanged()
        surface.texts[latest] = ""
        invokeUnchanged()
        print("PASS unavailable or empty extraction preserves pasteboard contents and revision")
        let settings = AppSettings.shared
        let binding = CommandShortcut(character: "j", modifiers: [.command, .control])
        settings.commandShortcuts[.copyLastCommandOutput] = binding
        controller.refresh(item)
        precondition(item.keyEquivalent == "j" && item.keyEquivalentModifierMask == binding.modifiers)
        settings.disabledCommands.insert(.copyLastCommandOutput)
        controller.refresh(item)
        precondition(!item.isEnabled && item.keyEquivalent.isEmpty)
        invokeUnchanged()
        settings.disabledCommands.remove(.copyLastCommandOutput)
        settings.unboundCommandShortcuts.insert(.copyLastCommandOutput)
        controller.refresh(item)
        precondition(item.isEnabled && item.keyEquivalent.isEmpty)
        settings.unboundCommandShortcuts.remove(.copyLastCommandOutput)
        controller.refresh(item)
        precondition(item.keyEquivalent == "j")
        print("PASS remapping, disabling and unbinding refresh the production copy menu without changing the clipboard")

        let navigation = TerminalCommandNavigationController.shared
        let previous = navigation.menuItem(forward: false)
        let navigationMenu = TerminalCommandNavigationMenu()
        navigationMenu.addItem(previous)
        let navigationBinding = CommandShortcut(character: "u", modifiers: [.control, .option])
        settings.commandShortcuts[.previousCommandOutput] = navigationBinding
        navigation.refresh(previous)
        precondition(previous.keyEquivalent == "u" && previous.keyEquivalentModifierMask == navigationBinding.modifiers)
        precondition(navigation.canNavigate(forward: false))
        let key = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: navigationBinding.modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "u", charactersIgnoringModifiers: "u",
            isARepeat: false, keyCode: 32)!
        precondition(navigationMenu.performKeyEquivalent(with: key) && surface.reveals == [latest])
        settings.disabledCommands.insert(.previousCommandOutput)
        navigation.refresh(previous)
        precondition(previous.keyEquivalent.isEmpty && !previous.isEnabled && !navigationMenu.performKeyEquivalent(with: key))
        (previous.target as! NSObject).perform(previous.action!, with: previous)
        precondition(surface.reveals == [latest])
        settings.disabledCommands.remove(.previousCommandOutput)
        settings.unboundCommandShortcuts.insert(.previousCommandOutput)
        navigation.refresh(previous)
        precondition(previous.keyEquivalent.isEmpty && !navigationMenu.performKeyEquivalent(with: key))
        settings.unboundCommandShortcuts.remove(.previousCommandOutput)
        session.commandScrollPosition = nil
        navigation.refresh(previous)
        precondition(!previous.isEnabled && !navigationMenu.performKeyEquivalent(with: key))
        print("PASS command navigation uses active records and yields remapped keys when disabled, unbound or unavailable")

        let manager = TerminalManager()
        manager.presentationWindow = window
        let project = Project()
        project.focusedContent = .session(session)
        manager.selectedProject = project
        TerminalManager.activeWindowManager = manager
        let mainMenu = NSMenu()
        let terminalMenu = NSMenu()
        let terminalItem = NSMenuItem()
        terminalItem.identifier = .init(AppMenuController.Menu.terminal.rawValue)
        terminalItem.submenu = terminalMenu
        mainMenu.addItem(terminalItem)
        let bookmarksMenu = NSMenu()
        let bookmarksItem = NSMenuItem()
        bookmarksItem.identifier = .init(AppMenuController.Menu.bookmarkedCommands.rawValue)
        bookmarksItem.submenu = bookmarksMenu
        terminalMenu.addItem(bookmarksItem)
        let bookmarks = TerminalCommandBookmarkController.shared
        let bookmarkBinding = CommandShortcut(character: "k", modifiers: [.control, .option])
        let listBinding = CommandShortcut(character: "j", modifiers: [.control, .option])
        settings.commandShortcuts[.bookmarkCommand] = bookmarkBinding
        settings.commandShortcuts[.bookmarkedCommands] = listBinding
        for _ in 0 ..< 5 { bookmarks.installMenu(in: mainMenu) }
        precondition(terminalMenu.items.count == 3 && bookmarksItem.submenu === bookmarksMenu)
        let bookmarkItem = terminalMenu.items.first(where: { $0.identifier?.rawValue == "zshell-bookmark-current-command" })!
        let listItem = terminalMenu.items.first(where: { $0.identifier?.rawValue == "zshell-show-command-bookmarks" })!
        precondition(bookmarkItem.keyEquivalent == "k" && listItem.keyEquivalent == "j")
        precondition(listItem.isHidden && listItem.allowsKeyEquivalentWhenHidden)
        let bookmarkKey = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: bookmarkBinding.modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "k", charactersIgnoringModifiers: "k",
            isARepeat: false, keyCode: 40)!
        precondition(mainMenu.performKeyEquivalent(with: bookmarkKey))
        precondition(session.commandBookmarks.entries == [TerminalCommandBookmark(record: surface.commandRecords.last!)!])

        let popupMethod = class_getInstanceMethod(NSMenu.self, #selector(NSMenu.popUp(positioning:at:in:)))!
        var openedMenu: NSMenu?
        let popup: @convention(block) (NSMenu, NSMenuItem?, NSPoint, NSView?) -> Bool = { menu, _, _, target in
            precondition(target === surface)
            openedMenu = menu
            return true
        }
        let popupIMP = imp_implementationWithBlock(popup)
        let originalPopupIMP = method_setImplementation(popupMethod, popupIMP)
        defer {
            method_setImplementation(popupMethod, originalPopupIMP)
            imp_removeBlock(popupIMP)
        }
        let listKey = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: listBinding.modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "j", charactersIgnoringModifiers: "j",
            isARepeat: false, keyCode: 38)!
        precondition(mainMenu.performKeyEquivalent(with: listKey))
        precondition(
            openedMenu?.items.first?.identifier?.rawValue == "zshell-command-bookmark-" + surface.commandRecords.last!.id.uuidString)
        let retainedBookmarks = session.commandBookmarks.entries
        settings.disabledCommands.formUnion([.bookmarkCommand, .bookmarkedCommands])
        bookmarks.installMenu(in: mainMenu)
        precondition(bookmarkItem.keyEquivalent.isEmpty && listItem.keyEquivalent.isEmpty && bookmarksItem.isHidden)
        precondition(!mainMenu.performKeyEquivalent(with: listKey) && !mainMenu.performKeyEquivalent(with: bookmarkKey))
        precondition(session.commandBookmarks.entries == retainedBookmarks)
        settings.disabledCommands.subtract([.bookmarkCommand, .bookmarkedCommands])
        settings.unboundCommandShortcuts.insert(.bookmarkedCommands)
        bookmarks.installMenu(in: mainMenu)
        precondition(listItem.keyEquivalent.isEmpty && !mainMenu.performKeyEquivalent(with: listKey))
        precondition(session.commandBookmarks.entries == retainedBookmarks)
        print("PASS bookmark shortcuts execute active-record and list actions; disabled and unbound keys preserve bookmarks")

        settings.commandShortcuts[.commandBlock] = CommandShortcut(character: "b", modifiers: [.control, .option])
        TerminalContextMenu.installCommandBlockShortcut(in: mainMenu)
        let blockKey = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [.control, .option], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "b", charactersIgnoringModifiers: "b",
            isARepeat: false, keyCode: 11)!
        openedMenu = nil
        let beforePreview = surface.extractions.count
        precondition(mainMenu.performKeyEquivalent(with: blockKey) && openedMenu?.items.count == 4)
        precondition(surface.extractions.count == beforePreview)
        let blockCopy = openedMenu!.items.first(where: { $0.identifier?.rawValue == "zshell-copy-command-output" })!
        surface.texts[latest] = "BOUND_OUTPUT"
        _ = (blockCopy.target as! NSObject).perform(blockCopy.action!, with: blockCopy)
        precondition(board.string(forType: .string) == "BOUND_OUTPUT" && surface.extractions.last == latest)
        let revisionBeforeDisabledBlock = board.changeCount
        settings.disabledCommands.insert(.commandBlock)
        TerminalContextMenu.installCommandBlockShortcut(in: mainMenu)
        openedMenu = nil
        precondition(!mainMenu.performKeyEquivalent(with: blockKey) && openedMenu == nil)
        _ = (blockCopy.target as! NSObject).perform(blockCopy.action!, with: blockCopy)
        precondition(board.changeCount == revisionBeforeDisabledBlock)
        print("PASS command-block shortcut opens actual record actions and retained actions honor disabling")

        let readOnly = TerminalReadOnlyController.shared
        let readOnlyItem = readOnly.menuItem()
        terminalMenu.addItem(readOnlyItem)
        settings.commandShortcuts[.readOnly] = CommandShortcut(character: "l", modifiers: [.control, .option])
        readOnly.refreshMenu(in: terminalMenu)
        precondition(readOnlyItem.keyEquivalent == "l")
        _ = readOnly.perform(readOnlyItem.action!, with: readOnlyItem)
        precondition(surface.isReadOnly)
        settings.disabledCommands.insert(.readOnly)
        readOnly.refreshMenu(in: terminalMenu)
        precondition(surface.isReadOnly && readOnlyItem.isEnabled && readOnlyItem.keyEquivalent.isEmpty)
        _ = readOnly.perform(readOnlyItem.action!, with: readOnlyItem)
        precondition(!surface.isReadOnly)
        _ = readOnly.perform(readOnlyItem.action!, with: readOnlyItem)
        precondition(!surface.isReadOnly)
        print("PASS read-only shortcut refresh preserves existing locks and leaves explicit unlock available")

        let copyMode = TerminalCopyModeController.shared
        let clipboardRevision = board.changeCount
        precondition(copyMode.canOpen(in: manager))
        copyMode.open(from: surface)
        precondition(TerminalCopyModeController.isPresented(in: window))
        settings.disabledCommands.insert(.copyMode)
        let closeDeadline = Date().addingTimeInterval(2)
        while TerminalCopyModeController.isPresented(in: window), Date() < closeDeadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        precondition(window.firstResponder === surface && !TerminalCopyModeController.isPresented(in: window))
        precondition(surface.selectedText == "SELECTION_SENTINEL" && board.changeCount == clipboardRevision)
        precondition(!copyMode.canOpen(in: manager))
        copyMode.open(from: surface)
        precondition(!TerminalCopyModeController.isPresented(in: window))
        print("PASS disabling Copy Mode closes the actual AppKit overlay and preserves terminal selection and pasteboard")
        app.fixtureWindow = nil
        precondition(!controller.validateMenuItem(item))
        invokeUnchanged()
        print("PASS no key window cannot copy retained terminal output")
        print("Copy last output retained-model regression passed")
    }
}
