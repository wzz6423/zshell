import AppKit
import ObjectiveC.runtime

@MainActor
protocol TerminalBackendSurface: NSView {
    var events: AnyObject? { get }
    var commandRouting: TerminalCommandRouting { get }
    var hasEffectiveTerminalFocus: Bool { get }
    var isReadOnly: Bool { get }
    var inputGeneration: UInt64 { get }
    var hasSelection: Bool { get }
    func readSelectedText(maxBytes: Int) -> String?
    @discardableResult func sendPaste(_ text: String) -> Bool
}

extension TerminalBackendSurface {
    func readSelectedText() -> String? { readSelectedText(maxBytes: 262_144) }
}

@MainActor final class TerminalCommandRouting { var blocksCommands = false }
enum RemotePasteTarget: Equatable { case unavailable }

enum AppCommand { case pasteSelection }
@MainActor final class AppSettings {
    static let shared = AppSettings()
    var enabled = true
    var confirmUnsafePaste = false
    func isCommandEnabled(_ command: AppCommand) -> Bool { enabled }
    func configureCommandMenuItem(_ item: NSMenuItem, for command: AppCommand, available: Bool) {
        item.title = "Paste Selection"
        item.isHidden = !enabled
        item.isEnabled = enabled && available
    }
}

@MainActor final class RemoteSessionConnection {
    enum State { case connected, detached }
    struct Status { var state: State = .connected }
    var status = Status()
    var isActiveClient = true
    var pasteGeneration: UInt64 = 0
}

@MainActor final class TerminalSession {
    let id = UUID()
    let surface: any TerminalBackendSurface
    var hasExited = false
    var isTerminating = false
    var hostManagerID: ObjectIdentifier?
    var remoteConnection: RemoteSessionConnection?
    var remotePasteTarget: RemotePasteTarget?
    var requests: [TerminalClipboardRequest] = []
    init(_ surface: any TerminalBackendSurface) { self.surface = surface }
    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardRequest) { requests.append(request) }
}

@MainActor private final class SelectionSurface: NSView, TerminalBackendSurface {
    override var acceptsFirstResponder: Bool { true }
    var events: AnyObject?
    let commandRouting = TerminalCommandRouting()
    var hasEffectiveTerminalFocus: Bool { window === NSApp.keyWindow && window?.firstResponder === self }
    var isReadOnly = false
    var inputGeneration: UInt64 = 0
    var hasSelection = true
    var selected: String? = "selected 你好 café"
    var reads = 0
    var pastes: [String] = []
    func readSelectedText(maxBytes: Int) -> String? {
        reads += 1
        return selected.flatMap { $0.utf8.count <= maxBytes ? $0 : nil }
    }
    func sendPaste(_ text: String) -> Bool { pastes.append(text); return true }
}

@MainActor private final class SelectionApplication: NSApplication {
    var fixtureWindow: NSWindow?
    override var keyWindow: NSWindow? { fixtureWindow }
}

@main @MainActor struct TerminalPasteSelectionTests {
    static func main() {
        let app = SelectionApplication.shared as! SelectionApplication
        app.setActivationPolicy(.prohibited)
        let board = NSPasteboard.withUniqueName()
        let method = class_getClassMethod(NSPasteboard.self, NSSelectorFromString("generalPasteboard"))!
        let replacement: @convention(block) (AnyObject) -> NSPasteboard = { _ in board }
        let replacementIMP = imp_implementationWithBlock(replacement)
        let originalIMP = method_setImplementation(method, replacementIMP)
        defer {
            method_setImplementation(method, originalIMP)
            imp_removeBlock(replacementIMP)
            board.releaseGlobally()
        }
        board.setString("UNRELATED_CLIPBOARD", forType: .string)
        let revision = board.changeCount
        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 100, height: 100), styleMask: [], backing: .buffered, defer: false)
        let host = NSView(frame: window.contentView!.bounds)
        window.contentView = host
        let surface = SelectionSurface()
        host.addSubview(surface)
        let session = TerminalSession(surface)
        surface.events = session
        app.fixtureWindow = window
        precondition(window.makeFirstResponder(surface))
        let controller = TerminalPasteSelectionController.shared
        let item = controller.menuItem()
        let contextual = controller.menuItem(for: surface)
        func invoke(_ target: NSMenuItem = item) { (target.target as! NSObject).perform(target.action!, with: target) }
        func pump() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        func rejected() {
            let count = surface.pastes.count
            precondition(!controller.validateMenuItem(item))
            invoke()
            precondition(surface.pastes.count == count)
        }
        for _ in 0 ..< 1_000 { controller.refresh(item); precondition(item.isEnabled) }
        precondition(surface.reads == 0 && item.keyEquivalent.isEmpty)
        invoke()
        precondition(surface.pastes == ["selected 你好 café"] && session.requests.isEmpty)
        print("PASS cheap validation and single-line selection paste use no clipboard input")
        for missing in [nil, "", String(repeating: "大", count: 100_000)] as [String?] {
            surface.selected = missing
            let count = surface.pastes.count
            invoke()
            precondition(surface.pastes.count == count && session.requests.isEmpty)
        }
        surface.selected = "line one\nline two"
        precondition(!AppSettings.shared.confirmUnsafePaste)
        invoke()
        precondition(surface.pastes.last == "line one\nline two" && surface.pastes.count == 2 && session.requests.isEmpty)
        print("PASS multiline selection pastes directly when confirmUnsafePaste is off")
        AppSettings.shared.confirmUnsafePaste = true
        surface.selected = "line one\nline two"
        invoke()
        let accepted = session.requests.removeLast()
        precondition(accepted.kind == .unsafePaste && accepted.contents == surface.selected)
        surface.selected = "replacement selection"
        accepted.approve()
        accepted.approve()
        pump()
        precondition(surface.pastes.last == "line one\nline two" && surface.pastes.count == 3)
        print("PASS multiline confirmation captures original text and resolves exactly once")
        surface.selected = "original\nselection"
        invoke()
        let edited = session.requests.removeLast()
        edited.approve(with: "edited selection")
        pump()
        precondition(surface.pastes.last == "edited selection" && surface.pastes.count == 4)
        surface.selected = "empty\nselection"
        invoke()
        let emptied = session.requests.removeLast()
        emptied.approve(with: "")
        pump()
        precondition(surface.pastes.count == 4)
        print("PASS edited confirmation approval sends edited text and ignores empty text")
        surface.selected = "cancel\rsecond"
        invoke()
        let denied = session.requests.removeLast()
        denied.deny()
        pump()
        precondition(surface.pastes.count == 4)
        for safe in ["selected 你好 café", "Л201~"] {
            precondition(!TerminalClipboardRequest.requiresUnsafePasteConfirmation(for: safe))
        }
        for unsafe in ["\n\u{0301}", "\r\u{0301}", "\u{1b}[27;9;13~", "\u{9b}201~"] {
            precondition(TerminalClipboardRequest.requiresUnsafePasteConfirmation(for: unsafe))
            surface.selected = unsafe
            invoke()
            let request = session.requests.removeLast()
            precondition(request.kind == .unsafePaste && request.contents == unsafe)
            request.deny()
            pump()
            precondition(surface.pastes.count == 4)
        }
        print("PASS scalar-level unsafe-paste checks gate combining-mark newlines, ESC, and C1 CSI")
        surface.hasSelection = false; rejected(); surface.hasSelection = true
        AppSettings.shared.enabled = false; rejected(); AppSettings.shared.enabled = true
        surface.isReadOnly = true; rejected(); surface.isReadOnly = false
        surface.commandRouting.blocksCommands = true; rejected(); surface.commandRouting.blocksCommands = false
        session.hasExited = true; rejected(); session.hasExited = false
        session.isTerminating = true; rejected(); session.isTerminating = false
        let editor = NSTextView()
        host.addSubview(editor)
        window.makeFirstResponder(editor); rejected()
        precondition(!controller.validateMenuItem(contextual))
        invoke(contextual)
        window.makeFirstResponder(surface)
        app.fixtureWindow = nil; rejected(); app.fixtureWindow = window
        print("PASS no selection, read-only, blocked commands, lifecycle and nonterminal focus refuse input")
        let other = SelectionSurface()
        host.addSubview(other)
        let otherSession = TerminalSession(other)
        other.events = otherSession
        window.makeFirstResponder(other)
        invoke(contextual)
        precondition(other.pastes.isEmpty && surface.pastes.count == 4)
        window.makeFirstResponder(surface)
        for mutation in ["input", "exit", "terminate", "focus", "events", "manager", "remote", "disabled"] {
            surface.selected = "pending\ntext"
            invoke()
            let request = session.requests.removeLast()
            switch mutation {
            case "input": surface.inputGeneration += 1
            case "exit": session.hasExited = true
            case "terminate": session.isTerminating = true
            case "focus": window.makeFirstResponder(other)
            case "events": surface.events = otherSession
            case "manager": session.hostManagerID = ObjectIdentifier(otherSession)
            case "remote": session.remotePasteTarget = .unavailable
            case "disabled": AppSettings.shared.enabled = false
            default: preconditionFailure()
            }
            request.approve(); pump()
            precondition(surface.pastes.count == 4 && other.pastes.isEmpty, mutation)
            session.hasExited = false
            session.isTerminating = false
            session.hostManagerID = nil
            session.remotePasteTarget = nil
            AppSettings.shared.enabled = true
            surface.events = session
            window.makeFirstResponder(surface)
        }
        let connection = RemoteSessionConnection()
        session.remoteConnection = connection
        connection.isActiveClient = false; rejected(); connection.isActiveClient = true
        connection.status.state = .detached; rejected(); connection.status.state = .connected
        invoke()
        let remoteRequest = session.requests.removeLast()
        connection.pasteGeneration += 1
        remoteRequest.approve(); pump()
        precondition(surface.pastes.count == 4)
        precondition(board.changeCount == revision && board.string(forType: .string) == "UNRELATED_CLIPBOARD")
        print("PASS stale context and approved lifecycle/control generations never paste into a different target")
        print("PASS clipboard contents and revision remain unchanged for every action")
    }
}
