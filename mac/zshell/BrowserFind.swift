import AppKit
import Combine
import WebKit

@MainActor
final class BrowserFind: NSObject, NSSearchFieldDelegate {
    let bar = BrowserFindBar()
    private weak var webView: WKWebView?
    private weak var host: BrowserWebViewContainer?
    private var observations: [AnyCancellable] = []
    private var revision: UInt = 0
    private(set) var isPresented = false
    private(set) var matchFound: Bool?

    var hasFieldFocus: Bool {
        guard isPresented, let responder = bar.window?.firstResponder else { return false }
        return responder === bar.field || responder === bar.field.currentEditor()
    }

    private static let actions: [(FindAction, AppCommand)] = [
        (.show, .find), (.next, .findNext), (.previous, .findPrevious),
        (.useSelection, .useSelectionForFind), (.replace, .findAndReplace),
    ]

    init(webView: WKWebView) {
        self.webView = webView
        super.init()
        bar.controller = self
        bar.field.delegate = self
        observations = [
            AppSettings.shared.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.refresh() },
            NotificationCenter.default.publisher(for: AppLocalization.didChange).sink { [weak self] _ in self?.refresh() },
        ]
        refresh()
    }

    func attach(to host: BrowserWebViewContainer) {
        if self.host !== host { dismiss(restoringFocus: false) }
        self.host = host
    }

    func detach(from host: BrowserWebViewContainer) {
        guard self.host === host else { return }
        dismiss(restoringFocus: false)
        self.host = nil
    }

    func focusPane() {
        guard let webView = webView as? BrowserWebView,
            host?.window != nil, host?.isHiddenOrHasHiddenAncestor == false
        else { return }
        webView.onFocused?()
    }

    func perform(_ action: FindAction) {
        if action == .hide { dismiss(); return }
        guard host?.isFindTarget == true else { return }
        if let command = Self.actions.first(where: { $0.0 == action })?.1,
            !AppSettings.shared.isCommandEnabled(command)
        {
            return
        }
        switch action {
        case .show:
            // Reissuing the same WebKit search would advance to the next match.
            if isPresented { refocus(); return }
            present()
        case .next, .previous:
            guard AppSettings.shared.isCommandEnabled(.find) else { return }
            if !isPresented { present(backwards: action == .previous); return }
            search(backwards: action == .previous)
        case .useSelection:
            guard AppSettings.shared.isCommandEnabled(.find), let webView else { return }
            revision &+= 1
            let expectedRevision = revision
            webView.evaluateJavaScript("window.getSelection().toString().slice(0, 4096)", in: nil, in: .defaultClient) {
                [weak self, weak webView] result in
                guard let self, self.revision == expectedRevision, self.webView === webView,
                    self.host?.isFindTarget == true,
                    AppSettings.shared.isCommandEnabled(.find),
                    AppSettings.shared.isCommandEnabled(.useSelectionForFind),
                    case .success(let value) = result, let selection = value as? String, !selection.isEmpty
                else { return }
                self.bar.field.stringValue = selection
                self.present()
            }
        case .replace, .hide: break
        }
    }

    func handleKeyEquivalent(_ event: NSEvent) -> Bool {
        guard host?.isFindTarget == true else { return false }
        let settings = AppSettings.shared
        if let action = Self.actions.first(where: { settings.matches(event, command: $0.1) })?.0 {
            perform(action)
            return true
        }
        // WebKit's default shortcuts must not bypass the app's disabled or remapped commands.
        return Self.actions.contains { $0.1.defaultShortcut?.matches(event) == true }
    }

    private func refocus() {
        guard matchFound == true, let webView, let responder = webView.window?.firstResponder as? NSView,
            responder.isDescendant(of: webView)
        else { bar.field.selectText(nil); return }

        // WebKit clears the selection it uses for Find Next/Previous when it resigns first responder.
        // Queue both sides of the focus change in the same isolated world, ahead of any subsequent find.
        webView.evaluateJavaScript(
            """
            globalThis.zshellFindRange = getSelection()?.type === 'Range' ? getSelection().getRangeAt(0).cloneRange() : null;
            """, in: nil, in: .defaultClient, completionHandler: nil)
        bar.field.selectText(nil)
        webView.evaluateJavaScript(
            """
            if (globalThis.zshellFindRange && getSelection()?.rangeCount === 0) {
                getSelection().addRange(globalThis.zshellFindRange);
            }
            delete globalThis.zshellFindRange;
            """, in: nil, in: .defaultClient, completionHandler: nil)
    }

    private func present(backwards: Bool = false) {
        guard let host, host.isFindTarget else { return }
        revision &+= 1
        isPresented = true
        host.showFindBar(bar, visible: true)
        host.layoutSubtreeIfNeeded()
        host.window?.makeFirstResponder(bar.field)
        bar.field.selectText(nil)
        if !bar.field.stringValue.isEmpty { search(backwards: backwards) }
    }

    func dismiss(restoringFocus: Bool = true) {
        revision &+= 1
        let restore = restoringFocus && isPresented && host?.isFindTarget == true
        isPresented = false
        matchFound = nil
        host?.showFindBar(bar, visible: false)
        webView?.find("", configuration: WKFindConfiguration(), completionHandler: { _ in })
        if restore, let webView { webView.window?.makeFirstResponder(webView) }
    }

    func controlTextDidChange(_ notification: Notification) {
        search()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.cancelOperation(_:)):
            dismiss()
        case #selector(NSResponder.insertNewline(_:)):
            perform(NSApp.currentEvent?.modifierFlags.contains(.shift) == true ? .previous : .next)
        default: return false
        }
        return true
    }

    private func search(backwards: Bool = false) {
        guard isPresented, host?.isFindTarget == true, AppSettings.shared.isCommandEnabled(.find), let webView else { return }
        revision &+= 1
        let expectedRevision = revision
        let query = bar.field.stringValue
        matchFound = nil
        refresh()
        let configuration = WKFindConfiguration()
        configuration.backwards = backwards
        configuration.wraps = true
        webView.find(query, configuration: configuration) { [weak self, weak webView] result in
            guard let self, self.revision == expectedRevision, self.webView === webView,
                self.isPresented, self.host?.isFindTarget == true
            else { return }
            self.matchFound = query.isEmpty ? nil : result.matchFound
            self.refresh()
        }
    }

    private func refresh() {
        if isPresented && !AppSettings.shared.isCommandEnabled(.find) { dismiss(restoringFocus: true) }
        bar.refresh(matchFound: matchFound)
    }
}

@MainActor
final class BrowserFindBar: NSView {
    weak var controller: BrowserFind?
    let field = BrowserFindField()
    private let status = NSTextField(labelWithString: "")
    private let previous = BrowserFindButton()
    private let next = BrowserFindButton()
    private let close = BrowserFindButton()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        field.isBordered = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 12)
        field.sendsSearchStringImmediately = true
        status.font = .systemFont(ofSize: 10)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        for (button, symbol, action) in [
            (previous, "chevron.up", #selector(previousMatch)),
            (next, "chevron.down", #selector(nextMatch)),
            (close, "xmark", #selector(closeBar)),
        ] {
            button.cell = CenteredIconButtonCell(textCell: "")
            button.isBordered = false
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            button.imagePosition = .imageOnly
            button.target = self
            button.action = action
        }
        for view in [field, status, previous, next, close] { addSubview(view) }
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refresh(matchFound: Bool?) {
        field.controller = controller
        field.placeholderString = String(localized: "Find")
        field.setAccessibilityLabel(String(localized: "Find"))
        status.stringValue = matchFound == false ? String(localized: "No matches") : ""
        for (button, label) in [
            (previous, String(localized: "Previous match")), (next, String(localized: "Next match")),
            (close, String(localized: "Close find bar")),
        ] {
            button.toolTip = label
            button.setAccessibilityLabel(label)
            button.controller = controller
        }
        previous.isEnabled = !field.stringValue.isEmpty && AppSettings.shared.isCommandEnabled(.findPrevious)
        next.isEnabled = !field.stringValue.isEmpty && AppSettings.shared.isCommandEnabled(.findNext)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let buttonWidth: CGFloat = 22
        close.frame = NSRect(x: max(0, bounds.width - 28), y: 5, width: buttonWidth, height: 24)
        next.frame = close.frame.offsetBy(dx: -buttonWidth, dy: 0)
        previous.frame = next.frame.offsetBy(dx: -buttonWidth, dy: 0)
        let statusWidth: CGFloat = status.stringValue.isEmpty || bounds.width < 280 ? 0 : min(status.intrinsicContentSize.width, 90)
        status.frame = NSRect(x: previous.frame.minX - statusWidth - 5, y: 10, width: statusWidth, height: 16)
        field.frame = NSRect(x: 8, y: 7, width: max(0, status.frame.minX - 14), height: 22)
    }

    @objc private func previousMatch() { controller?.perform(.previous) }
    @objc private func nextMatch() { controller?.perform(.next) }
    @objc private func closeBar() { controller?.dismiss() }
}

@MainActor
final class BrowserFindField: NSSearchField {
    weak var controller: BrowserFind?
    override func mouseDown(with event: NSEvent) {
        controller?.focusPane()
        super.mouseDown(with: event)
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        controller?.handleKeyEquivalent(event) == true || super.performKeyEquivalent(with: event)
    }
}

@MainActor
private final class BrowserFindButton: NSButton {
    weak var controller: BrowserFind?
    override func mouseDown(with event: NSEvent) {
        controller?.focusPane()
        super.mouseDown(with: event)
    }
    override func accessibilityPerformPress() -> Bool {
        controller?.focusPane()
        return super.accessibilityPerformPress()
    }
}
