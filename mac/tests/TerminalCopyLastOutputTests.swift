import AppKit
import ObjectiveC.runtime

@MainActor
protocol TerminalBackendSurface: NSView {
    var events: AnyObject? { get }
    var commandRouting: TerminalCommandRouting { get }
    var commandRecords: [TerminalCommandRecord] { get }
    func commandRegion(at location: TerminalCommandOutputLocation) -> TerminalCommandRegion?
    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart) -> String?
    func revealCommand(at location: TerminalCommandOutputLocation) -> Bool
}

@MainActor
final class TerminalCommandRouting { var blocksCommands = false }

@MainActor
final class TerminalSession {
    let surface: any TerminalBackendSurface
    var hasExited = false
    var isTerminating = false
    var commandNavigation = TerminalCommandNavigation()
    var commandScrollPosition: (topRow: UInt64, totalRows: UInt64, viewportRows: UInt64)? = (2, 20, 5)
    init(_ surface: any TerminalBackendSurface) { self.surface = surface }
}

@MainActor
private final class CopySurface: NSView, TerminalBackendSurface {
    override var acceptsFirstResponder: Bool { true }
    var events: AnyObject?
    let commandRouting = TerminalCommandRouting()
    var commandRecords: [TerminalCommandRecord] = []
    var regions: [TerminalCommandOutputLocation: TerminalCommandRegion] = [:]
    var texts: [TerminalCommandOutputLocation: String] = [:]
    var extractions: [TerminalCommandOutputLocation] = []
    var reveals: [TerminalCommandOutputLocation] = []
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
        let window = NSWindow(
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
        (previous.target as! NSObject).perform(previous.action!, with: previous)
        precondition(surface.reveals == [latest])
        settings.disabledCommands.insert(.previousCommandOutput)
        navigation.refresh(previous)
        let key = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: navigationBinding.modifiers, timestamp: 0,
            windowNumber: window.windowNumber, context: nil, characters: "u", charactersIgnoringModifiers: "u",
            isARepeat: false, keyCode: 32)!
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
        app.fixtureWindow = nil
        precondition(!controller.validateMenuItem(item))
        invokeUnchanged()
        print("PASS no key window cannot copy retained terminal output")
        print("Copy last output retained-model regression passed")
    }
}
