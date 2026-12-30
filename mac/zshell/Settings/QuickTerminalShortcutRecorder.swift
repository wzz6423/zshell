//
//  QuickTerminalShortcutRecorder.swift
//  zshell
//

import AppKit
import Carbon.HIToolbox

/// Records the Quick Terminal's global hotkey: click to arm, then press the
/// chord. Recording suspends the live hotkey so the chord reaches this button
/// instead of summoning the overlay.
final class QuickTerminalShortcutRecorder: NSButton {
    var onShortcutChanged: ((QuickTerminalShortcut) -> Bool)?

    private var shortcut = AppSettings.defaultQuickTerminalShortcut
    private var isRecording = false
    private weak var observedWindow: NSWindow?
    private var isObservingAppResignActive = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        if #available(macOS 26, *) {
            bezelStyle = .glass
        } else {
            bezelStyle = .rounded
        }
        controlSize = .small
        font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        target = self
        action = #selector(startRecording)
        setAccessibilityLabel(String(localized: "Quick Terminal shortcut"))
        toolTip = String(localized: "Quick Terminal shortcut")
        updateTitle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        removeRecordingObservers()
        if isRecording {
            isRecording = false
            // NSView deinit is nonisolated; release synchronously on main when possible.
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    GlobalTerminalOverlay.shared.endHotkeyRecording()
                }
            } else {
                Task { @MainActor in
                    GlobalTerminalOverlay.shared.endHotkeyRecording()
                }
            }
        }
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        beginRecording()
        return true
    }

    override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        stopRecording()
        return true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow !== window {
            stopRecording()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    override func viewDidHide() {
        super.viewDidHide()
        stopRecording(resignFirstResponderIfNeeded: true)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isRecording else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else {
            super.keyDown(with: event)
            return
        }
        if event.keyCode == UInt16(kVK_Escape) {
            window?.makeFirstResponder(nil)
            return
        }
        guard let shortcut = QuickTerminalShortcut(event: event) else {
            NSSound.beep()
            return
        }
        guard onShortcutChanged?(shortcut) ?? true else {
            NSSound.beep()
            return
        }
        self.shortcut = shortcut
        window?.makeFirstResponder(nil)
    }

    func setShortcut(_ shortcut: QuickTerminalShortcut) {
        self.shortcut = shortcut
        guard !isRecording else { return }
        updateTitle()
    }

    @objc private func startRecording() {
        if window?.firstResponder === self {
            beginRecording()
        } else {
            window?.makeFirstResponder(self)
        }
    }

    private func beginRecording() {
        guard !isRecording else { return }
        isRecording = true
        title = String(localized: "Press shortcut")
        installRecordingObservers()
        GlobalTerminalOverlay.shared.beginHotkeyRecording()
    }

    private func installRecordingObservers() {
        removeRecordingObservers()
        let center = NotificationCenter.default
        if let window {
            observedWindow = window
            center.addObserver(
                self,
                selector: #selector(handleRecordingInterruption(_:)),
                name: NSWindow.didResignKeyNotification,
                object: window
            )
            center.addObserver(
                self,
                selector: #selector(handleRecordingInterruption(_:)),
                name: NSWindow.willCloseNotification,
                object: window
            )
        }
        center.addObserver(
            self,
            selector: #selector(handleRecordingInterruption(_:)),
            name: NSApplication.didResignActiveNotification,
            object: NSApp
        )
        isObservingAppResignActive = true
    }

    private func removeRecordingObservers() {
        let center = NotificationCenter.default
        if let observedWindow {
            center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: observedWindow)
            center.removeObserver(self, name: NSWindow.willCloseNotification, object: observedWindow)
            self.observedWindow = nil
        }
        // Track app-level observation independently so a released host window
        // cannot strand the NSApp observer on NotificationCenter.default.
        if isObservingAppResignActive {
            center.removeObserver(self, name: NSApplication.didResignActiveNotification, object: NSApp)
            isObservingAppResignActive = false
        }
    }

    @objc private func handleRecordingInterruption(_ notification: Notification) {
        stopRecording(resignFirstResponderIfNeeded: notification.name != NSWindow.willCloseNotification)
    }

    private func stopRecording(resignFirstResponderIfNeeded: Bool = false) {
        guard isRecording else { return }
        isRecording = false
        let owningWindow = observedWindow ?? window
        removeRecordingObservers()
        GlobalTerminalOverlay.shared.endHotkeyRecording()
        updateTitle()
        if resignFirstResponderIfNeeded, let owningWindow, owningWindow.firstResponder === self {
            owningWindow.makeFirstResponder(nil)
        }
    }

    private func updateTitle() {
        title = shortcut.displayString
    }
}
