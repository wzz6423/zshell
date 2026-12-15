import AppKit
import STTextView

@MainActor
final class EditorCommandTarget {
    private weak var manager: TerminalManager?
    private weak var project: Project?
    private weak var tab: PaneTab?
    private weak var file: FileTab?
    private weak var textView: STTextView?
    private weak var window: NSWindow?
    private let paneID: UUID
    private let command: AppCommand

    init?(manager: TerminalManager, command: AppCommand) {
        guard NSApp.modalWindow == nil, AppSettings.shared.isCommandEnabled(command),
            let project = manager.selectedProject, let tab = project.selectedTab,
            let pane = tab.focusedPane, case .file(let file) = pane.content,
            case .text = file.content, let textView = file.textView,
            let window = textView.window, !textView.isHiddenOrHasHiddenAncestor,
            manager.presentationWindow === window, window.isVisible, !window.isMiniaturized, window.attachedSheet == nil
        else { return nil }
        self.manager = manager
        self.project = project
        self.tab = tab
        self.file = file
        self.textView = textView
        self.window = window
        paneID = pane.id
        self.command = command
    }

    var current: (manager: TerminalManager, project: Project, file: FileTab, textView: STTextView, window: NSWindow)? {
        guard AppSettings.shared.isCommandEnabled(command), let manager, let project,
            let tab, let file, let textView, let window,
            manager.selectedProject === project, project.selectedTab === tab,
            tab.focusedPaneID == paneID, case .file(let focusedFile)? = tab.focusedContent,
            focusedFile === file, file.textView === textView, textView.window === window,
            manager.presentationWindow === window, window.isVisible, !window.isMiniaturized,
            !textView.isHiddenOrHasHiddenAncestor, case .text = file.content
        else { return nil }
        return (manager, project, file, textView, window)
    }
}

@MainActor
private final class EditorLineNavigationController: NSObject, NSTextFieldDelegate {
    private static var controllers: [ObjectIdentifier: EditorLineNavigationController] = [:]
    private let target: EditorCommandTarget
    private let alert = NSAlert()
    private let field = NSTextField()
    private let errorLabel = NSTextField(wrappingLabelWithString: "")
    private let hostID: ObjectIdentifier

    private init(target: EditorCommandTarget, host: NSWindow) {
        self.target = target
        hostID = ObjectIdentifier(host)
        super.init()
        alert.informativeText = target.current?.file.displayPath ?? ""
        let go = alert.addButton(withTitle: String(localized: "Go to Line"))
        go.keyEquivalent = "\r"
        go.target = self
        go.action = #selector(goToLine)
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 70))
        field.frame = NSRect(x: 0, y: 42, width: 300, height: 24)
        field.identifier = NSUserInterfaceItemIdentifier("editor-line-number")
        field.delegate = self
        if let current = target.current {
            field.stringValue = String(
                EditorLineLocation.lineNumber(at: current.file.editorState.selectionLocation ?? 0, in: current.file.text))
        }
        errorLabel.frame = NSRect(x: 0, y: 0, width: 300, height: 36)
        errorLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        errorLabel.textColor = .systemRed
        errorLabel.maximumNumberOfLines = 2
        errorLabel.isHidden = true
        errorLabel.identifier = NSUserInterfaceItemIdentifier("editor-line-error")
        accessory.addSubview(field)
        accessory.addSubview(errorLabel)
        alert.accessoryView = accessory
        alert.window.identifier = NSUserInterfaceItemIdentifier("editor-go-to-line")
        alert.window.initialFirstResponder = field
        NotificationCenter.default.addObserver(self, selector: #selector(localize), name: AppLocalization.didChange, object: nil)
        localize()
    }

    @objc private func localize() {
        alert.messageText = String(localized: "Go to Line")
        alert.buttons[0].title = String(localized: "Go to Line")
        alert.buttons[1].title = String(localized: "Cancel")
        field.placeholderString = String(localized: "Line Number")
        field.setAccessibilityLabel(String(localized: "Line Number"))
        errorLabel.stringValue = String(localized: "Enter an existing line number starting at 1.")
    }

    static func present(target: EditorCommandTarget) {
        guard let current = target.current, current.window.attachedSheet == nil else { return }
        let controller = EditorLineNavigationController(target: target, host: current.window)
        controllers[controller.hostID] = controller
        controller.alert.beginSheetModal(for: current.window) { [weak controller] _ in
            guard let controller else { return }
            controller.alert.window.orderOut(nil)
            controllers.removeValue(forKey: controller.hostID)
            if let current = controller.target.current {
                current.window.makeFirstResponder(current.textView)
            }
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        errorLabel.isHidden = true
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.insertNewline(_:)):
            goToLine()
        case #selector(NSResponder.cancelOperation(_:)):
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
        default: return false
        }
        return true
    }

    @objc private func goToLine() {
        guard let current = target.current else {
            alert.window.sheetParent?.endSheet(alert.window, returnCode: .cancel)
            return
        }
        guard alert.window.sheetParent === current.window else { return }
        guard let location = EditorLineLocation.location(for: field.stringValue, in: current.file.text) else {
            errorLabel.isHidden = false
            alert.window.makeFirstResponder(field)
            field.selectText(nil)
            return
        }
        current.file.revealSelection(at: location)
        current.window.endSheet(alert.window, returnCode: .OK)
    }
}

extension TerminalManager {
    var canGoToLine: Bool { EditorCommandTarget(manager: self, command: .goToLine) != nil }

    func showGoToLine() {
        guard let target = EditorCommandTarget(manager: self, command: .goToLine) else { return }
        EditorLineNavigationController.present(target: target)
    }
}

extension PaletteCommand {
    @MainActor
    static func editorLineNavigationCommands(for manager: TerminalManager) -> [PaletteCommand] {
        guard let target = EditorCommandTarget(manager: manager, command: .goToLine) else { return [] }
        return [
            PaletteCommand(
                id: AppCommand.goToLine.rawValue, verbatimTitle: AppCommand.goToLine.title,
                systemImage: "text.line.first.and.arrowtriangle.forward"
            ) {
                EditorLineNavigationController.present(target: target)
            }
        ]
    }
}
