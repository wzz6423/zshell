import AppKit
import Carbon.HIToolbox
import Foundation
@testable import zshell

@main
struct SettingsRecorderAndConfigTests {
    nonisolated final class WriteRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []

        func append(_ text: String) {
            lock.lock()
            entries.append(text)
            lock.unlock()
        }

        var values: [String] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }
    }

    nonisolated static func check(_ condition: Bool, _ message: String) {
        guard condition else { fatalError(message) }
    }

    nonisolated static func wait(_ condition: () -> Bool, _ message: String) {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        check(condition(), message)
    }

    struct RecorderFixture {
        let name: String
        let view: NSButton
        let expectedTitle: String
        let callbackCount: () -> Int
    }

    @MainActor static func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -5000, y: -5000, width: 320, height: 120),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        return window
    }

    @MainActor static func makeCommandRecorder() -> RecorderFixture {
        let recorder = CommandShortcutRecorder(frame: NSRect(x: 16, y: 16, width: 140, height: 28))
        let shortcut = CommandShortcut(character: "k", modifiers: [.command, .shift])
        recorder.setShortcut(shortcut)
        var changes = 0
        recorder.onShortcutChanged = { _ in
            changes += 1
            return true
        }
        return RecorderFixture(
            name: "CommandShortcutRecorder",
            view: recorder,
            expectedTitle: shortcut.displayString,
            callbackCount: { changes }
        )
    }

    @MainActor static func makeQuickTerminalRecorder() -> RecorderFixture {
        let recorder = QuickTerminalShortcutRecorder(frame: NSRect(x: 16, y: 56, width: 140, height: 28))
        let shortcut = QuickTerminalShortcut(keyCode: UInt32(kVK_ANSI_J), modifiers: UInt32(cmdKey | shiftKey))
        recorder.setShortcut(shortcut)
        var changes = 0
        recorder.onShortcutChanged = { _ in
            changes += 1
            return true
        }
        return RecorderFixture(
            name: "QuickTerminalShortcutRecorder",
            view: recorder,
            expectedTitle: shortcut.displayString,
            callbackCount: { changes }
        )
    }

    @MainActor static func keyEvent(in window: NSWindow, character: String, keyCode: Int, modifiers: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: modifiers,
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: character,
            charactersIgnoringModifiers: character,
            isARepeat: false,
            keyCode: UInt16(keyCode)
        )!
    }

    @MainActor static func assertDisarmed(_ fixture: RecorderFixture, _ reason: String, baselineRefreshes: UInt64) {
        let overlay = GlobalTerminalOverlay.shared
        check(fixture.view.title == fixture.expectedTitle, "\(fixture.name) restores title on \(reason)")
        check(!overlay.isRecordingHotkey, "\(fixture.name) clears hotkey suppression on \(reason)")
        check(overlay.hotkeyRecordingCount == 0, "\(fixture.name) balances recording count on \(reason)")
        check(
            overlay.hotkeyRegistrationRefreshCount == baselineRefreshes + 1,
            "\(fixture.name) refreshes hotkey registration once on \(reason)"
        )
    }

    @MainActor static func testRecorderLifecycle(_ makeFixture: () -> RecorderFixture) {
        let overlay = GlobalTerminalOverlay.shared
        let recordingPrompt = String(localized: "Press shortcut")

        // 1. Window resigns key.
        do {
            let window = makeWindow()
            let fixture = makeFixture()
            window.contentView?.addSubview(fixture.view)
            let baselineRefreshes = overlay.hotkeyRegistrationRefreshCount
            check(window.makeFirstResponder(fixture.view), "\(fixture.name) enters first responder for resign-key")
            check(
                fixture.view.title == recordingPrompt && overlay.isRecordingHotkey && overlay.hotkeyRecordingCount == 1,
                "\(fixture.name) arms on becomeFirstResponder")
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            assertDisarmed(fixture, "didResignKeyNotification", baselineRefreshes: baselineRefreshes)
            check(window.firstResponder !== fixture.view, "\(fixture.name) resigns first responder on didResignKeyNotification")
            fixture.view.keyDown(with: keyEvent(in: window, character: "p", keyCode: kVK_ANSI_P, modifiers: [.command]))
            check(fixture.callbackCount() == 0, "\(fixture.name) ignores keyDown after didResignKeyNotification")
            // Duplicate resign notifications must not decrement below zero or re-refresh.
            NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
            check(
                overlay.hotkeyRegistrationRefreshCount == baselineRefreshes + 1 && overlay.hotkeyRecordingCount == 0,
                "\(fixture.name) stop is idempotent")
            // Clicking again re-arms cleanly.
            fixture.view.sendAction(fixture.view.action, to: fixture.view.target)
            check(
                fixture.view.title == recordingPrompt && overlay.hotkeyRecordingCount == 1,
                "\(fixture.name) re-arms after didResignKeyNotification")
            _ = window.makeFirstResponder(nil)
            assertDisarmed(fixture, "makeFirstResponder(nil)", baselineRefreshes: baselineRefreshes + 1)
            window.close()
        }

        // 2. Window closes with isReleasedWhenClosed = false.
        do {
            let window = makeWindow()
            let fixture = makeFixture()
            window.contentView?.addSubview(fixture.view)
            let baselineRefreshes = overlay.hotkeyRegistrationRefreshCount
            check(window.makeFirstResponder(fixture.view), "\(fixture.name) arms before window.close()")
            check(
                fixture.view.title == recordingPrompt && overlay.hotkeyRecordingCount == 1,
                "\(fixture.name) is armed before window.close()")
            window.close()
            assertDisarmed(fixture, "window.close()", baselineRefreshes: baselineRefreshes)
            fixture.view.keyDown(with: keyEvent(in: window, character: "p", keyCode: kVK_ANSI_P, modifiers: [.command]))
            check(fixture.callbackCount() == 0, "\(fixture.name) ignores keyDown after window.close()")
            _ = fixture.view.resignFirstResponder()
            check(
                overlay.hotkeyRecordingCount == 0 && overlay.hotkeyRegistrationRefreshCount == baselineRefreshes + 1,
                "\(fixture.name) resign after close is balanced")
            // Re-opening a reused window where AppKit kept firstResponder must re-arm when clicked.
            window.orderBack(nil)
            fixture.view.sendAction(fixture.view.action, to: fixture.view.target)
            check(
                fixture.view.title == recordingPrompt && overlay.hotkeyRecordingCount == 1,
                "\(fixture.name) re-arms when clicked after window.close()")
            window.close()
            assertDisarmed(fixture, "second window.close()", baselineRefreshes: baselineRefreshes + 1)
        }

        // 3. View detached via removeFromSuperview (category switch / row reuse).
        do {
            let window = makeWindow()
            let fixture = makeFixture()
            window.contentView?.addSubview(fixture.view)
            let baselineRefreshes = overlay.hotkeyRegistrationRefreshCount
            check(window.makeFirstResponder(fixture.view), "\(fixture.name) arms before removeFromSuperview")
            check(overlay.hotkeyRecordingCount == 1, "\(fixture.name) suppresses before removeFromSuperview")
            fixture.view.removeFromSuperview()
            assertDisarmed(fixture, "removeFromSuperview()", baselineRefreshes: baselineRefreshes)
            window.close()
        }

        // 4. App resigns active.
        do {
            let window = makeWindow()
            let fixture = makeFixture()
            window.contentView?.addSubview(fixture.view)
            let baselineRefreshes = overlay.hotkeyRegistrationRefreshCount
            check(window.makeFirstResponder(fixture.view), "\(fixture.name) arms before didResignActive")
            NotificationCenter.default.post(name: NSApplication.didResignActiveNotification, object: NSApp)
            assertDisarmed(fixture, "didResignActiveNotification", baselineRefreshes: baselineRefreshes)
            check(window.firstResponder !== fixture.view, "\(fixture.name) resigns first responder on didResignActive")
            fixture.view.keyDown(with: keyEvent(in: window, character: "p", keyCode: kVK_ANSI_P, modifiers: [.command]))
            check(fixture.callbackCount() == 0, "\(fixture.name) ignores keyDown after didResignActive")
            window.close()
        }

        // 5. View hidden via viewDidHide().
        do {
            let window = makeWindow()
            let fixture = makeFixture()
            window.contentView?.addSubview(fixture.view)
            let baselineRefreshes = overlay.hotkeyRegistrationRefreshCount
            check(window.makeFirstResponder(fixture.view), "\(fixture.name) arms before hiding")
            fixture.view.isHidden = true
            assertDisarmed(fixture, "viewDidHide()", baselineRefreshes: baselineRefreshes)
            check(window.firstResponder !== fixture.view, "\(fixture.name) resigns first responder on hide")
            window.close()
        }

        // 6. Escape cancels recording cleanly.
        do {
            let window = makeWindow()
            let fixture = makeFixture()
            window.contentView?.addSubview(fixture.view)
            let baselineRefreshes = overlay.hotkeyRegistrationRefreshCount
            check(window.makeFirstResponder(fixture.view), "\(fixture.name) arms before Escape")
            fixture.view.keyDown(with: keyEvent(in: window, character: "\u{1b}", keyCode: kVK_Escape, modifiers: []))
            assertDisarmed(fixture, "Escape", baselineRefreshes: baselineRefreshes)
            window.close()
        }

        // 7. Deinit while recording balances GlobalTerminalOverlay suppression.
        do {
            let baselineRefreshes = overlay.hotkeyRegistrationRefreshCount
            var fixtureName = ""
            autoreleasepool {
                let fixture = makeFixture()
                fixtureName = fixture.name
                check(fixture.view.becomeFirstResponder(), "\(fixture.name) becomes responder standalone")
                check(
                    fixture.view.title == recordingPrompt && overlay.hotkeyRecordingCount == 1,
                    "\(fixture.name) arms before deinit")
            }
            check(
                !overlay.isRecordingHotkey && overlay.hotkeyRecordingCount == 0,
                "\(fixtureName) deinit clears suppression")
            check(
                overlay.hotkeyRegistrationRefreshCount == baselineRefreshes + 1,
                "\(fixtureName) deinit refreshes hotkey registration once")
        }
    }

    @MainActor static func testDirectRecorderSwitching() {
        let overlay = GlobalTerminalOverlay.shared
        let recordingPrompt = String(localized: "Press shortcut")

        // Real AppKit transition from CommandShortcutRecorder to QuickTerminalShortcutRecorder.
        let window = makeWindow()
        let command = makeCommandRecorder()
        let quick = makeQuickTerminalRecorder()
        window.contentView?.addSubview(command.view)
        window.contentView?.addSubview(quick.view)
        let baselineRefreshes = overlay.hotkeyRegistrationRefreshCount
        check(window.makeFirstResponder(command.view), "command recorder enters focus")
        check(command.view.title == recordingPrompt && overlay.hotkeyRecordingCount == 1, "command recorder armed")
        check(window.makeFirstResponder(quick.view), "switch directly to quick recorder")
        check(command.view.title == command.expectedTitle, "command recorder title restored on switch")
        check(quick.view.title == recordingPrompt, "quick recorder armed on switch")
        check(overlay.isRecordingHotkey && overlay.hotkeyRecordingCount == 1, "suppression remains active after switch")
        check(window.makeFirstResponder(nil), "end quick recorder focus")
        assertDisarmed(quick, "ending switched quick recorder", baselineRefreshes: baselineRefreshes + 1)
        window.close()

        // Overlapping order: B becomes responder before A resigns.
        let overlappingBaseline = overlay.hotkeyRegistrationRefreshCount
        check(command.view.becomeFirstResponder(), "A arms")
        check(overlay.hotkeyRecordingCount == 1, "count is 1 after A arms")
        check(quick.view.becomeFirstResponder(), "B arms before A resigns")
        check(overlay.hotkeyRecordingCount == 2, "count is 2 while both armed")
        check(command.view.resignFirstResponder(), "A resigns while B stays armed")
        check(
            overlay.isRecordingHotkey && overlay.hotkeyRecordingCount == 1,
            "suppression stays active until B stops")
        check(
            overlay.hotkeyRegistrationRefreshCount == overlappingBaseline,
            "hotkey does not re-register while B is still recording")
        check(quick.view.resignFirstResponder(), "B resigns")
        check(
            !overlay.isRecordingHotkey && overlay.hotkeyRecordingCount == 0,
            "suppression clears when last recorder stops")
        check(
            overlay.hotkeyRegistrationRefreshCount == overlappingBaseline + 1,
            "hotkey re-registers once when last recorder stops")

        // Guarded underflow check.
        overlay.endHotkeyRecording()
        check(
            overlay.hotkeyRecordingCount == 0 && overlay.hotkeyRegistrationRefreshCount == overlappingBaseline + 1,
            "extra endHotkeyRecording does not underflow or refresh")
    }

    @MainActor static func testConfigMonitorCoalescing(in root: URL) throws {
        // Deterministic gate test: hold v0 in flight while enqueuing v1..v79.
        let gatedURL = root.appendingPathComponent("gated-config.toml")
        let enteredFirst = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let gatedWrites = WriteRecorder()
        let gatedMonitor = SettingsConfigMonitor(url: gatedURL) { text, url in
            gatedWrites.append(text)
            if text == "v0" {
                enteredFirst.signal()
                releaseFirst.wait()
            }
            try SettingsConfigFile.write(text, at: url)
        }
        gatedMonitor.save("v0")
        check(enteredFirst.wait(timeout: .now() + 5) == .success, "first gated write entered")
        for index in 1 ..< 80 {
            gatedMonitor.save("v\(index)")
        }
        releaseFirst.signal()
        gatedMonitor.flush()
        check(try SettingsConfigFile.read(at: gatedURL) == "v79", "gated burst persists final revision")
        check(gatedMonitor.saveCount == 80, "gated burst records 80 saves")
        check(gatedWrites.values == ["v0", "v79"], "superseded writes skipped: \(gatedWrites.values)")
        check(gatedMonitor.writeCount == 2, "gated writeCount equals 2, got \(gatedMonitor.writeCount)")

        // Unblocked rapid burst test.
        let burstURL = root.appendingPathComponent("burst-config.toml")
        let burstWrites = WriteRecorder()
        let burstMonitor = SettingsConfigMonitor(url: burstURL) { text, url in
            burstWrites.append(text)
            try SettingsConfigFile.write(text, at: url)
        }
        for index in 0 ..< 80 {
            burstMonitor.save("v\(index)")
        }
        burstMonitor.flush()
        check(try SettingsConfigFile.read(at: burstURL) == "v79", "unblocked burst persists final revision")
        check(burstMonitor.saveCount == 80, "unblocked burst records 80 saves")
        check(burstMonitor.writeCount <= 2, "unblocked burst coalesced writes: \(burstMonitor.writeCount)")
        check(burstWrites.values.last == "v79", "last disk write matches latest revision")
    }

    @MainActor static func testResetToDefaultsSingleSave(in home: URL) throws {
        let resolvedHome = home.resolvingSymlinksInPath()
        let actualHome = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        check(actualHome == resolvedHome, "HOME must stay isolated: \(actualHome.path) != \(resolvedHome.path)")
        let configURL = home.appendingPathComponent(".config/zshell-dev/config.toml")
        try FileManager.default.createDirectory(at: configURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try """
        app-icon = "dark"
        theme = "dark"
        terminal.theme-only = true
        font-size = 18
        terminal.cursor-shape = "block"
        quick-terminal.enabled = false
        workspace.sort-projects-by-usage = true
        """.write(to: configURL, atomically: true, encoding: .utf8)

        let settings = AppSettings.shared
        wait({ settings.fontSize == 18 && !settings.quickTerminalEnabled }, "initial isolated config load")
        check(!settings.isAtDefaults, "seeded settings start away from defaults")
        let savesBefore = settings.configSaveCount
        settings.resetToDefaults()
        let saveDelta = settings.configSaveCount - savesBefore
        check(saveDelta == 1, "resetToDefaults must invoke save() once, got \(saveDelta)")
        check(settings.isAtDefaults, "resetToDefaults restores defaults")
        check(
            settings.quickTerminalEnabled && settings.cursorShape == .bar && settings.theme == .system,
            "resetToDefaults clears seeded overrides")
        NotificationCenter.default.post(name: NSApplication.willTerminateNotification, object: nil)
        let persisted = try SettingsConfigFile.read(at: configURL)
        check(persisted == settings.serializedConfig(), "flushed config matches reset settings")
    }

    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        testRecorderLifecycle(makeCommandRecorder)
        testRecorderLifecycle(makeQuickTerminalRecorder)
        testDirectRecorderSwitching()
        try testConfigMonitorCoalescing(in: root)
        try testResetToDefaultsSingleSave(in: root)
        print("SettingsRecorderAndConfig: recorder lifecycle, switching, coalescing, and single-save reset passed")
    }
}
