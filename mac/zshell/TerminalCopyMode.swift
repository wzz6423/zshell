import AppKit
import Carbon.HIToolbox
import Combine

@MainActor
final class TerminalCopyModeController: NSObject, NSMenuItemValidation {
    static let shared = TerminalCopyModeController()
    nonisolated private static let maximumBytes = 2 * 1024 * 1024

    private let worker = DispatchQueue(label: "sh.zshell.terminal-copy-mode", qos: .userInitiated)
    private let maximumBytes: Int
    private var overlay: TerminalCopyModeView?
    private var isReading = false
    private var escapeMonitor: Any?
    private var settingsObservation: AnyCancellable?

    init(maximumBytes: Int = TerminalCopyModeController.maximumBytes) {
        self.maximumBytes = maximumBytes
        super.init()
        settingsObservation = AppSettings.shared.$disabledCommands.removeDuplicates().receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard !AppSettings.shared.isCommandEnabled(.copyMode) else { return }
                self?.close(restoringFocus: true)
            }
    }

    isolated deinit {
        close(restoringFocus: false)
        stopSuppressingEscape()
    }

    static func isPresented(in window: NSWindow?) -> Bool {
        window?.firstResponder is TerminalCopyModeTextView
    }

    func menuItem(for surface: any TerminalBackendSurface) -> NSMenuItem {
        let item = NSMenuItem(
            title: String(localized: "Copy Mode"), action: #selector(toggleFromMenu(_:)), keyEquivalent: "")
        item.identifier = .init("zshell-terminal-copy-mode")
        item.target = self
        item.representedObject = surface
        return item
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let surface = menuItem.representedObject as? any TerminalBackendSurface else { return false }
        if Self.isPresented(in: surface.window) { return true }
        return AppSettings.shared.isCommandEnabled(.copyMode) && canOpen(from: surface)
    }

    @objc private func toggleFromMenu(_ sender: NSMenuItem) {
        guard let surface = sender.representedObject as? any TerminalBackendSurface else { return }
        if Self.isPresented(in: surface.window) {
            close(restoringFocus: true)
        } else if AppSettings.shared.isCommandEnabled(.copyMode) {
            open(from: surface)
        }
    }

    func canOpen(in manager: TerminalManager?) -> Bool {
        focusedSurface(in: manager).map(canOpen(from:)) ?? false
    }

    func open(in manager: TerminalManager?) {
        if let surface = focusedSurface(in: manager) { open(from: surface) }
    }

    private func focusedSurface(in manager: TerminalManager?) -> (any TerminalBackendSurface)? {
        TerminalOutputExportController.shared.focusedSurface(in: manager)
    }

    private func canOpen(from surface: any TerminalBackendSurface) -> Bool {
        guard AppSettings.shared.isCommandEnabled(.copyMode),
            !isReading, overlay == nil, let window = surface.window, NSApp.keyWindow === window
        else { return false }
        return window.isVisible && window.attachedSheet == nil && !surface.isHiddenOrHasHiddenAncestor
    }

    func open(from surface: any TerminalBackendSurface) {
        guard AppSettings.shared.isCommandEnabled(.copyMode), canOpen(from: surface), let host = surface.window else { return }
        let manager = TerminalManager.activeWindowManager.flatMap { $0.presentationWindow === host ? $0 : nil }
        let selectedSurface = manager.flatMap { focusedSurface(in: $0) }
        let view = TerminalCopyModeView(frame: surface.bounds)
        view.source = surface
        view.host = host
        view.hasOrigin = { [weak surface, weak host, weak manager, weak selectedSurface] in
            guard let surface, let host, surface.window === host, host.isVisible, !surface.isHiddenOrHasHiddenAncestor
            else { return false }
            // A pane switch can update the workspace before its responder or
            // view hierarchy catches up. Keep the capture tied to that selection.
            if let manager {
                if case .session(let session)? = manager.selectedProject?.focusedContent {
                    return session.surface === selectedSurface
                }
                return selectedSurface == nil
            }
            return true
        }
        view.cancel = { [weak self, weak view] escape in
            guard let self, let view, overlay === view else { return }
            if escape { suppressEscape() }
            close(restoringFocus: true)
        }
        view.invalidate = { [weak self, weak view] in
            guard let self, let view, overlay === view else { return }
            close(restoringFocus: false)
        }
        overlay = view
        surface.inputContext?.discardMarkedText()
        surface.addSubview(view, positioned: .above, relativeTo: nil)
        guard host.makeFirstResponder(view.editor), host.firstResponder === view.editor else {
            close(restoringFocus: false)
            return
        }
        for name in [NSWindow.didResignKeyNotification, NSWindow.willCloseNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(hostLostFocus(_:)), name: name, object: host)
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(localize), name: AppLocalization.didChange, object: nil)
        guard let capture = TerminalHistorySerializer.takeLogCapture(from: surface) else {
            view.show(.unreadable)
            return
        }

        isReading = true
        let limit = maximumBytes
        worker.async { [weak self, weak view] in
            let result = Self.read(capture, limit: limit)
            DispatchQueue.main.async { [weak self, weak view] in
                guard let self else { return }
                isReading = false
                guard let view, overlay === view else { return }
                guard view.ownsFocus else {
                    close(restoringFocus: false)
                    return
                }
                view.show(result)
            }
        }
    }

    fileprivate nonisolated enum Snapshot: Sendable {
        case loading, empty, tooLarge, unreadable
        case text(String, caret: Int)
    }

    private nonisolated static func read(_ capture: TerminalHistorySerializer.LogCapture, limit: Int) -> Snapshot {
        do {
            let text = try capture.read(maxBytes: limit)
            guard let last = text.lastIndex(where: { !$0.isWhitespace }) else { return .empty }
            return .text(text, caret: text[...last].utf16.count)
        } catch TerminalHistorySerializer.LogCapture.ReadFailure.tooLarge {
            return .tooLarge
        } catch {
            return .unreadable
        }
    }

    @objc private func hostLostFocus(_ notification: Notification) {
        stopSuppressingEscape()
        close(restoringFocus: notification.name == NSWindow.didResignKeyNotification)
    }

    @objc private func localize() { overlay?.localize() }

    private func close(restoringFocus: Bool) {
        guard let view = overlay else { return }
        overlay = nil
        NotificationCenter.default.removeObserver(self)
        if let host = view.host, host.firstResponder === view.editor {
            host.makeFirstResponder(restoringFocus && view.hasOrigin?() == true ? view.source : nil)
        }
        view.removeFromSuperview()
    }

    private func suppressEscape() {
        stopSuppressingEscape()
        // After Escape restores the terminal responder, repeats and the
        // matching key-up still belong to Copy Mode.
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self, event.keyCode == UInt16(kVK_Escape) else { return event }
            if event.type == .keyUp {
                stopSuppressingEscape()
                return nil
            }
            if event.isARepeat { return nil }
            stopSuppressingEscape()
            return event
        }
    }

    private func stopSuppressingEscape() {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
        escapeMonitor = nil
    }
}

@MainActor
private final class TerminalCopyModeView: NSView {
    let editor: TerminalCopyModeTextView
    weak var source: (any TerminalBackendSurface)?
    weak var host: NSWindow?
    var hasOrigin: (() -> Bool)?
    var cancel: ((Bool) -> Void)?
    var invalidate: (() -> Void)?
    var ownsFocus: Bool {
        host?.firstResponder === editor && NSApp.keyWindow === host && host?.attachedSheet == nil && hasOrigin?() == true
    }

    private let status = NSTextField(labelWithString: "")
    private let closeButton = NSButton()
    private var snapshot: TerminalCopyModeController.Snapshot = .loading

    override init(frame: NSRect) {
        editor = TerminalCopyModeTextView(usingTextLayoutManager: false)
        super.init(frame: frame)
        autoresizingMask = [.width, .height]
        identifier = .init("terminal-copy-mode")

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.frame = scroll.contentView.bounds
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.textContainer?.containerSize = NSSize(width: scroll.contentSize.width, height: CGFloat.greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.textContainerInset = NSSize(width: 8, height: 8)
        editor.layoutManager?.allowsNonContiguousLayout = true
        editor.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        editor.isEditable = false
        editor.isRichText = false
        editor.isAutomaticLinkDetectionEnabled = false
        editor.onCancel = { [weak self] in self?.cancel?(true) }
        editor.onFocusLost = { [weak self] in self?.invalidate?() }
        editor.canCopy = { [weak self] in self?.ownsFocus == true }
        scroll.documentView = editor

        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        status.textColor = .secondaryLabelColor
        status.lineBreakMode = .byTruncatingTail
        status.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        closeButton.bezelStyle = .rounded
        closeButton.controlSize = .small
        closeButton.refusesFirstResponder = true
        closeButton.target = self
        closeButton.action = #selector(closeFromButton)
        let footer = NSStackView(views: [status, closeButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        scroll.translatesAutoresizingMaskIntoConstraints = false
        footer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        addSubview(footer)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -4),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            footer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        localize()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window !== host {
            DispatchQueue.main.async { [weak self] in
                guard let self, window !== host else { return }
                invalidate?()
            }
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }

    @objc private func closeFromButton() { cancel?(false) }

    func show(_ snapshot: TerminalCopyModeController.Snapshot) {
        self.snapshot = snapshot
        if case let .text(text, caret) = snapshot {
            layoutSubtreeIfNeeded()
            editor.string = text
            let range = NSRange(location: caret, length: 0)
            editor.setSelectedRange(range)
            editor.scrollRangeToVisible(range)
        }
        localize()
    }

    func localize() {
        editor.setAccessibilityLabel(String(localized: "Copy Mode"))
        closeButton.title = String(localized: "Close")
        switch snapshot {
        case .loading: status.stringValue = String(localized: "Loading…")
        case .empty: status.stringValue = String(localized: "There is no terminal output to copy.")
        case .tooLarge: status.stringValue = String(localized: "The terminal output is too large for Copy Mode.")
        case .unreadable: status.stringValue = String(localized: "The terminal output could not be read.")
        case .text: status.stringValue = String(localized: "Arrow keys move. Shift selects. ⌘C copies. Esc closes.")
        }
    }
}

@MainActor
final class TerminalCopyModeTextView: NSTextView {
    var onCancel: (() -> Void)?
    var onFocusLost: (() -> Void)?
    var canCopy: (() -> Bool)?

    override var shouldDrawInsertionPoint: Bool {
        window?.firstResponder === self && selectedRange().length == 0
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == UInt16(kVK_Escape) { cancelOperation(nil) } else { interpretKeyEvents([event]) }
    }

    override func keyUp(with event: NSEvent) {}
    override func flagsChanged(with event: NSEvent) {}
    override func insertText(_ insertString: Any, replacementRange: NSRange) {}
    override func paste(_ sender: Any?) {}
    override func cancelOperation(_ sender: Any?) { onCancel?() }

    override func doCommand(by selector: Selector) {
        // Keep AppKit's navigation bindings while blocking input commands
        // that could end editing or move focus back to the live terminal.
        guard responds(to: selector) else { return }
        let action = NSStringFromSelector(selector)
        if action.hasPrefix("move") || action.hasPrefix("scroll")
            || selector == #selector(pageUp(_:)) || selector == #selector(pageDown(_:))
            || selector == #selector(copy(_:)) || selector == #selector(selectAll(_:))
        {
            super.doCommand(by: selector)
        }
    }

    override func moveUp(_ sender: Any?) { moveVertically(up: true) }
    override func moveDown(_ sender: Any?) { moveVertically(up: false) }

    private func moveVertically(up: Bool) {
        // Read-only NSTextView scrolls on bare Up/Down. Its selection
        // commands still resolve the neighboring visual row, including wraps.
        let current = selectedRange()
        if current.length > 0 {
            setSelectedRange(NSRange(location: up ? current.location : NSMaxRange(current), length: 0))
        }
        if up {
            super.moveUpAndModifySelection(nil)
        } else {
            super.moveDownAndModifySelection(nil)
        }
        let moved = selectedRange()
        let caret = NSRange(location: up ? moved.location : NSMaxRange(moved), length: 0)
        setSelectedRange(caret)
        scrollRangeToVisible(caret)
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        DispatchQueue.main.async { [weak self] in
            guard let self, window?.firstResponder !== self else { return }
            onFocusLost?()
        }
        return true
    }

    override func copy(_ sender: Any?) {
        let selection = selectedRange()
        guard canCopy?() == true, selection.length > 0 else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString((string as NSString).substring(with: selection), forType: .string)
    }
}
