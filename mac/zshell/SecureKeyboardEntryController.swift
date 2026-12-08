import AppKit
import Carbon

@MainActor
final class SecureKeyboardEntryController: NSObject, NSMenuItemValidation {
    static let shared = SecureKeyboardEntryController()

    struct Events {
        var enable: () -> OSStatus
        var disable: () -> OSStatus

        static let system = Events(enable: { EnableSecureEventInput() }, disable: { DisableSecureEventInput() })
    }

    private(set) var isRequested = false
    private(set) var isActive = false
    private(set) var lastError: OSStatus?
    private let events: Events
    private let hasTerminalFocus: () -> Bool
    private var isRunning = false
    private var observations: [NSObjectProtocol] = []
    private var releaseRetry: Timer?

    init(events: Events? = nil, hasTerminalFocus: (() -> Bool)? = nil) {
        self.events = events ?? .system
        self.hasTerminalFocus = hasTerminalFocus ?? Self.terminalHasFocus
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        for name in [
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
        ] {
            observations.append(
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                })
        }
        refresh()
    }

    func stop() {
        isRunning = false
        isRequested = false
        observations.forEach(NotificationCenter.default.removeObserver)
        observations.removeAll()
        refresh()
    }

    func menuItem() -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "Secure Keyboard Entry"), action: #selector(toggle(_:)), keyEquivalent: "")
        item.identifier = .init("secure-keyboard-entry")
        item.target = self
        _ = validateMenuItem(item)
        return item
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.title = String(localized: "Secure Keyboard Entry")
        AppSettings.shared.applyCommandShortcut(to: menuItem, for: .secureKeyboardEntry)
        menuItem.state = isActive ? .on : (isRequested && lastError == nil ? .mixed : .off)
        menuItem.toolTip = statusDescription
        return isRequested || isActive || AppSettings.shared.isCommandEnabled(.secureKeyboardEntry)
    }

    var statusDescription: String {
        if let lastError {
            return isActive
                ? String(localized: "Could not disable Secure Keyboard Entry (error \(lastError)).")
                : String(localized: "Could not enable Secure Keyboard Entry (error \(lastError)).")
        }
        if isRequested, !isActive {
            return String(localized: "Secure Keyboard Entry is paused until a terminal has keyboard focus.")
        }
        return String(
            localized: "Protect terminal keyboard input from other apps. This can affect keyboard utilities and accessibility software.")
    }

    @objc private func toggle(_ sender: NSMenuItem) {
        guard validateMenuItem(sender) else { return }
        setRequested(AppSettings.shared.isCommandEnabled(.secureKeyboardEntry) && !isActive && (!isRequested || lastError != nil))
        _ = validateMenuItem(sender)
        if lastError != nil {
            let alert = NSAlert()
            alert.messageText = String(localized: "Secure Keyboard Entry")
            alert.informativeText = statusDescription
            alert.runModal()
        }
    }

    func setRequested(_ requested: Bool) {
        guard !requested || AppSettings.shared.isCommandEnabled(.secureKeyboardEntry) else { return }
        isRequested = requested
        refresh()
    }

    func terminalDidBecomeFocused() {
        // AppKit commits firstResponder after becomeFirstResponder returns.
        DispatchQueue.main.async { [weak self] in self?.refresh() }
    }

    func terminalDidResignFocus(_ surface: NSView) {
        guard let window = surface.window, window === NSApp.keyWindow, window.firstResponder === surface else { return }
        reconcile(shouldProtect: false)
    }

    func refresh() {
        reconcile(shouldProtect: isRunning && isRequested && hasTerminalFocus())
    }

    private func reconcile(shouldProtect: Bool) {
        guard shouldProtect != isActive else {
            lastError = nil
            releaseRetry?.invalidate()
            releaseRetry = nil
            return
        }
        let result = shouldProtect ? events.enable() : events.disable()
        lastError = result == noErr ? nil : result
        if result == noErr { isActive = shouldProtect }
        releaseRetry?.invalidate()
        releaseRetry = nil
        if result != noErr {
            NSLog("zshell: secure keyboard entry %@ failed: %d", shouldProtect ? "enable" : "disable", result)
            if !shouldProtect {
                // Keep ownership after a failed release so another enable
                // cannot unbalance Carbon's process-wide reference count.
                let timer = Timer(timeInterval: 1, repeats: false) { [weak self] _ in
                    MainActor.assumeIsolated { self?.refresh() }
                }
                RunLoop.main.add(timer, forMode: .common)
                releaseRetry = timer
            }
        }
    }

    static func terminalHasFocus() -> Bool {
        guard let window = NSApp.keyWindow, window.isKeyWindow,
            NSApp.isActive || window.styleMask.contains(.nonactivatingPanel),
            let surface = window.firstResponder as? any TerminalBackendSurface,
            surface.window === window, !surface.isHiddenOrHasHiddenAncestor
        else { return false }
        return surface.hasEffectiveTerminalFocus
    }

    isolated deinit {
        observations.forEach(NotificationCenter.default.removeObserver)
        releaseRetry?.invalidate()
        if isActive { _ = events.disable() }
    }
}
