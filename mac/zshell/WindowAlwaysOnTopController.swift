//
//  WindowAlwaysOnTopController.swift
//  zshell
//

import AppKit

/// Tracks per-window floating (`NSWindow.Level.floating`) state for Zshell main
/// workspace windows. Coordinates attached child panels so they stay above a
/// pinned window, suspends floating level across native macOS full-screen
/// transitions, and cleans up entries immediately when a window closes.
@MainActor
final class WindowAlwaysOnTopController {
    static let shared = WindowAlwaysOnTopController()
    static let didChangeNotification = Notification.Name("WindowAlwaysOnTopControllerDidChange")

    private final class WindowState {
        weak var window: NSWindow?
        var isPinned: Bool
        var isFullScreenSuspended: Bool

        init(window: NSWindow, isPinned: Bool = false, isFullScreenSuspended: Bool = false) {
            self.window = window
            self.isPinned = isPinned
            self.isFullScreenSuspended = isFullScreenSuspended
        }
    }

    var fallbackWindowProvider: (@MainActor () -> NSWindow?)?

    private let notificationCenter: NotificationCenter
    private let isCommandEnabled: @MainActor () -> Bool
    private var states: [ObjectIdentifier: WindowState] = [:]
    private var observers: [NSObjectProtocol] = []

    init(
        notificationCenter: NotificationCenter = .default,
        isCommandEnabled: (@MainActor () -> Bool)? = nil,
        fallbackWindowProvider: (@MainActor () -> NSWindow?)? = nil
    ) {
        self.notificationCenter = notificationCenter
        self.isCommandEnabled = isCommandEnabled ?? { AppSettings.shared.isCommandEnabled(.toggleWindowAlwaysOnTop) }
        self.fallbackWindowProvider = fallbackWindowProvider
        start()
    }

    isolated deinit {
        stop()
    }

    func start() {
        guard observers.isEmpty else { return }
        observers = [
            notificationCenter.addObserver(
                forName: NSWindow.willEnterFullScreenNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let window = notification.object as? NSWindow else { return }
                MainActor.assumeIsolated { self?.handleWillEnterFullScreen(window) }
            },
            notificationCenter.addObserver(
                forName: NSWindow.didEnterFullScreenNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let window = notification.object as? NSWindow else { return }
                MainActor.assumeIsolated { self?.handleDidEnterFullScreen(window) }
            },
            notificationCenter.addObserver(
                forName: NSWindow.didExitFullScreenNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let window = notification.object as? NSWindow else { return }
                MainActor.assumeIsolated { self?.handleDidExitFullScreen(window) }
            },
            notificationCenter.addObserver(
                forName: NSWindow.willCloseNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                guard let window = notification.object as? NSWindow else { return }
                MainActor.assumeIsolated { self?.handleWillClose(window) }
            },
        ]
    }

    func stop() {
        for observer in observers {
            notificationCenter.removeObserver(observer)
        }
        observers.removeAll()
    }

    var trackedWindowCount: Int {
        pruneDeallocatedEntries()
        return states.count
    }

    static func isMainWorkspaceWindow(_ window: NSWindow) -> Bool {
        guard window.parent == nil, window.sheetParent == nil else { return false }
        return window.identifier?.rawValue.hasPrefix("main") == true
    }

    /// Resolves the eligible main workspace window for `window`, walking up
    /// attached non-sheet child panels while rejecting Settings, Quick Terminal,
    /// untagged windows, and modal sheets.
    static func eligibleHost(for window: NSWindow) -> NSWindow? {
        var current: NSWindow? = window
        var visited = Set<ObjectIdentifier>()
        while let candidate = current, visited.insert(ObjectIdentifier(candidate)).inserted {
            if candidate.sheetParent != nil { return nil }
            if isMainWorkspaceWindow(candidate) { return candidate }
            current = candidate.parent
        }
        return nil
    }

    func targetWindow(preferred: NSWindow? = nil) -> NSWindow? {
        if let preferred {
            return Self.eligibleHost(for: preferred)
        }
        return targetWindow(keyWindow: NSApp?.keyWindow, mainWindow: NSApp?.mainWindow)
    }

    func targetWindow(keyWindow: NSWindow?, mainWindow: NSWindow?) -> NSWindow? {
        if let keyWindow {
            return Self.eligibleHost(for: keyWindow)
        }
        if let mainWindow {
            return Self.eligibleHost(for: mainWindow)
        }
        if let fallback = fallbackWindowProvider?() {
            return Self.eligibleHost(for: fallback)
        }
        return nil
    }

    func isInFullScreen(_ window: NSWindow) -> Bool {
        pruneDeallocatedEntries()
        if window.styleMask.contains(.fullScreen) { return true }
        return state(for: window)?.isFullScreenSuspended == true
    }

    /// Logical pinned state remembered across native full-screen transitions.
    func isPinned(_ window: NSWindow?) -> Bool {
        pruneDeallocatedEntries()
        guard let window, let host = Self.eligibleHost(for: window) else { return false }
        return state(for: host)?.isPinned == true
    }

    /// True only while the window is actively kept at `.floating` level.
    func isFloating(_ window: NSWindow?) -> Bool {
        pruneDeallocatedEntries()
        guard let window, let host = Self.eligibleHost(for: window) else { return false }
        guard let state = state(for: host), state.isPinned else { return false }
        return !host.styleMask.contains(.fullScreen) && !state.isFullScreenSuspended
    }

    func canToggle(_ window: NSWindow?) -> Bool {
        guard isCommandEnabled() else { return false }
        guard let window, let host = Self.eligibleHost(for: window) else { return false }
        guard !host.isMiniaturized, host.attachedSheet == nil, !isInFullScreen(host) else { return false }
        return true
    }

    @discardableResult
    func toggle(_ window: NSWindow? = nil) -> Bool {
        guard let target = targetWindow(preferred: window), canToggle(target) else { return false }
        return setAlwaysOnTop(!isPinned(target), for: target)
    }

    @discardableResult
    func setAlwaysOnTop(_ enabled: Bool, for window: NSWindow) -> Bool {
        pruneDeallocatedEntries()
        guard isCommandEnabled() else { return false }
        guard let host = Self.eligibleHost(for: window) else { return false }
        guard !host.isMiniaturized, host.attachedSheet == nil, !isInFullScreen(host) else { return false }

        let id = ObjectIdentifier(host)
        if enabled {
            let state = ensureState(for: host)
            state.isPinned = true
        } else if let existing = state(for: host) {
            existing.isPinned = false
            if !existing.isFullScreenSuspended {
                states.removeValue(forKey: id)
            }
        }
        applyLevel(for: host)
        notifyChanged(for: host)
        return true
    }

    func handleFullScreenEntryFailed(for window: NSWindow) {
        pruneDeallocatedEntries()
        guard Self.isMainWorkspaceWindow(window) else { return }
        let id = ObjectIdentifier(window)
        guard let state = state(for: window), state.isFullScreenSuspended else { return }
        state.isFullScreenSuspended = false
        if !state.isPinned {
            states.removeValue(forKey: id)
        }
        applyLevel(for: window)
        notifyChanged(for: window)
    }

    private func handleWillEnterFullScreen(_ window: NSWindow) {
        pruneDeallocatedEntries()
        guard Self.isMainWorkspaceWindow(window) else { return }
        let state = ensureState(for: window)
        let changed = !state.isFullScreenSuspended || window.level != .normal
        state.isFullScreenSuspended = true
        applyLevel(for: window)
        if changed { notifyChanged(for: window) }
    }

    private func handleDidEnterFullScreen(_ window: NSWindow) {
        pruneDeallocatedEntries()
        guard Self.isMainWorkspaceWindow(window) else { return }
        let state = ensureState(for: window)
        let changed = !state.isFullScreenSuspended || window.level != .normal
        state.isFullScreenSuspended = true
        applyLevel(for: window)
        if changed { notifyChanged(for: window) }
    }

    private func handleDidExitFullScreen(_ window: NSWindow) {
        pruneDeallocatedEntries()
        guard Self.isMainWorkspaceWindow(window) else { return }
        let id = ObjectIdentifier(window)
        guard let state = state(for: window) else {
            notifyChanged(for: window)
            return
        }
        state.isFullScreenSuspended = false
        if !state.isPinned {
            states.removeValue(forKey: id)
        }
        applyLevel(for: window)
        notifyChanged(for: window)
    }

    private func handleWillClose(_ window: NSWindow) {
        pruneDeallocatedEntries()
        let id = ObjectIdentifier(window)
        guard let removed = states.removeValue(forKey: id) else { return }
        if removed.window === window, window.level == .floating {
            AppWindowPresentation.applyWindowLevel(.normal, to: window)
        }
        notifyChanged(for: window)
    }

    private func applyLevel(for window: NSWindow) {
        let desiredLevel: NSWindow.Level = isFloating(window) ? .floating : .normal
        AppWindowPresentation.applyWindowLevel(desiredLevel, to: window)
    }

    private func state(for window: NSWindow) -> WindowState? {
        let id = ObjectIdentifier(window)
        guard let existing = states[id] else { return nil }
        if existing.window !== window {
            states.removeValue(forKey: id)
            return nil
        }
        return existing
    }

    private func ensureState(for window: NSWindow) -> WindowState {
        if let existing = state(for: window) {
            return existing
        }
        let created = WindowState(window: window)
        states[ObjectIdentifier(window)] = created
        return created
    }

    private func pruneDeallocatedEntries() {
        states = states.filter { $0.value.window != nil }
    }

    private func notifyChanged(for window: NSWindow) {
        notificationCenter.post(name: Self.didChangeNotification, object: window)
    }
}
