//
//  CommandShortcutRecorder.swift
//  zshell
//

import AppKit
import Carbon.HIToolbox

/// Records an in-app command shortcut: click to arm, then press the chord.
/// Escape cancels, an unusable chord beeps and keeps recording, and a chord
/// the settings layer refuses (a conflict) leaves the old binding in place.
final class CommandShortcutRecorder: NSButton {
    /// Called with the recorded chord; return `false` to reject it, which
    /// beeps and keeps the recorder armed.
    var onShortcutChanged: ((CommandShortcut) -> Bool)?

    private var shortcut: CommandShortcut?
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
        if event.keyCode == UInt16(kVK_Escape), event.modifierFlags.intersection(CommandShortcut.allowedModifiers).isEmpty {
            window?.makeFirstResponder(nil)
            return
        }
        // Building a chord presses the modifiers one key at a time; those
        // bare-modifier events are ignored rather than rejected so the
        // recording continues until a real key arrives.
        guard
            event.charactersIgnoringModifiers != nil,
            !event.charactersIgnoringModifiers!.isEmpty
        else { return }
        guard let shortcut = CommandShortcut(event: event) else {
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

    func setShortcut(_ shortcut: CommandShortcut?) {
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
        // A conflicting global chord must reach the recorder for validation.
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
        title = shortcut?.displayString ?? String(localized: "No Shortcut")
    }
}
