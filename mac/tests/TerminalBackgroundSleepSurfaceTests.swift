import AppKit
import Darwin
import IOSurface
@testable import GhosttyTerminal
@testable import zshell

private struct SleepFailure: Error, CustomStringConvertible {
    let description: String
}

@MainActor
private final class SleepWindow: NSWindow {
    var uncovered = true
    var focused = false
    var minimized = false
    override var occlusionState: NSWindow.OcclusionState { uncovered ? [.visible] : [] }
    override var isKeyWindow: Bool { focused }
    override var isMiniaturized: Bool { minimized }
}

@main
@MainActor
struct TerminalBackgroundSleepSurfaceTests {
    static func main() {
        if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
        if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
        if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
        QuickTerminalOffscreen.install()
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        Timer.scheduledTimer(withTimeInterval: 0.01, repeats: false) { _ in
            MainActor.assumeIsolated {
                do {
                    try run()
                    exit(0)
                } catch {
                    fputs("FAIL: \(error)\n", stderr)
                    exit(1)
                }
            }
        }
        app.run()
    }

    private static func pump(_ duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.005))
        }
    }

    private static func check(_ condition: Bool, _ label: String) throws {
        guard condition else { throw SleepFailure(description: label) }
    }

    private static func wait(_ label: String, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            guard Date() < deadline else { throw SleepFailure(description: "Timed out: \(label)") }
            pump(0.01)
        }
    }

    private static func run() throws {
        setbuf(stdout, nil)
        let backend = TerminalBackend(rawValue: CommandLine.arguments[1])!
        let settings = AppSettings.shared
        settings.applyImported([:])
        settings.terminalBackend = backend
        settings.browserAccessEnabled = false
        try settings.setAIEnabled(false)
        for persistent in [false, true] {
            settings.preserveTerminalSessions = persistent
            try exercise(backend, persistent: persistent)
        }
    }

    private static func exercise(_ backend: TerminalBackend, persistent: Bool) throws {
        // Replies are generated only after the shell reads the input. A PTY echo
        // of the request must never satisfy an output check.
        let script = #"""
            set -m
            /bin/stty -echo
            echo SLEEP_READY
            while IFS= read -r request; do
                if [ "$request" = job ]; then /bin/sh -c 'echo CHILD_READY; read -r line'; fi
                echo "DRAINED_$request"
            done
            """#
        let session = TerminalSession(initialDirectory: NSHomeDirectory(), commandArguments: ["/bin/sh", "-c", script])
        let window = SleepWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            session.terminate()
            pump(0.4)
            window.close()
        }
        let view = session.surface
        window.contentView = view
        window.orderFront(nil)
        view.setSurfaceVisible(true)

        func contains(_ marker: String) -> Bool {
            view.readVisibleText(maxLines: 40, maxColumns: 160)?.contains(marker) == true
        }

        func sleepNow() throws {
            guard let timer = session.backgroundSleepTimer else { throw SleepFailure(description: "Missing sleep timer") }
            try check((290 ... 301).contains(timer.fireDate.timeIntervalSinceNow), "Sleep delay must be five minutes")
            timer.fireDate = Date()
            try wait("sleep timer fires") { session.isBackgroundSleeping }
            try check(session.backgroundSleepTimer == nil, "Sleeping pane still has a timer")
        }

        func setUncovered(_ value: Bool) {
            window.uncovered = value
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window)
            pump(0.05)
        }

        try wait("ready shell") { session.shellPid != nil && contains("SLEEP_READY") }
        guard let shell = session.shellPid.flatMap(ZshellAgentProcessIdentity.init(pid:)) else {
            throw SleepFailure(description: "Shell exited before its identity could be verified")
        }
        try check((session.persistentSessionID != nil) == persistent, "Wrong PTY mode")
        try check(session.backgroundSleepTimer == nil, "An unfocused but visible pane must keep rendering")
        view.setSurfaceVisible(false)
        let first = session.backgroundSleepTimer
        view.setSurfaceVisible(false)
        try check(first != nil && first === session.backgroundSleepTimer, "Repeated parking reset the deadline")
        view.setSurfaceVisible(true)
        try check(first?.isValid == false && session.backgroundSleepTimer == nil, "Early return must cancel sleep")
        view.setSurfaceVisible(false)
        try sleepNow()
        try check(session.sendCommand("parked\r"), "Parked PTY rejected input")
        try wait("output while parked") { contains("DRAINED_parked") }
        try check(session.isBackgroundSleeping && shell.isAlive, "Output woke or restarted a parked shell")
        view.setSurfaceVisible(true)
        try check(!session.isBackgroundSleeping && contains("DRAINED_parked"), "Remount lost output")
        if backend == .alacritty { try check(view.presentedFrame != nil, "Missing retained frame after remount") }
        setUncovered(false)
        try sleepNow()
        if let ghostty = view as? ZshellTerminalView {
            try check(ghostty.rendererTargetsCompacted, "Occluded Ghostty renderer still active")
            pump(0.1)
        }
        guard let frame = view.presentedFrame as? IOSurface else {
            throw SleepFailure(description: "Missing retained frame while sleeping")
        }
        try check(session.sendCommand("job\r"), "Sleeping PTY rejected foreground job")
        try wait("foreground job") { contains("CHILD_READY") }
        if persistent {
            try check(view.foregroundPid != nil && view.foregroundPid != shell.pid, "Stale shell PID during a foreground job")
        }
        try check(session.sendCommand("finish\r"), "Child input failed")
        try wait("job returns to shell") { contains("DRAINED_job") }
        try check(session.isBackgroundSleeping, "PTY activity resumed rendering")
        if persistent {
            try check(view.foregroundPid == shell.pid, "Stale foreground PID after the job exited")
        }
        pump(0.1)
        try check(view.presentedFrame as? IOSurface === frame, "Sleeping renderer replaced its frame")
        setUncovered(true)
        try check(!session.isBackgroundSleeping && contains("DRAINED_job"), "Uncovering the pane lost output")
        if let ghostty = view as? ZshellTerminalView {
            try check(!ghostty.rendererTargetsCompacted, "Ghostty renderer did not resume")
        } else {
            try wait("unfocused pane presents output on wake") {
                guard let refreshed = view.presentedFrame as? IOSurface else { return false }
                return refreshed !== frame
            }
        }
        setUncovered(false)
        try sleepNow()
        window.focused = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        try wait("key-window wake") { !session.isBackgroundSleeping }
        try check(shell.isAlive && session.shellPid == shell.pid, "Wake replaced the shell")
        window.focused = false
        setUncovered(true)
        window.minimized = true
        NotificationCenter.default.post(name: NSWindow.didMiniaturizeNotification, object: window)
        try wait("minimizing schedules sleep") { session.backgroundSleepTimer != nil }
        try sleepNow()
        window.minimized = false
        NotificationCenter.default.post(name: NSWindow.didDeminiaturizeNotification, object: window)
        try wait("restoring the window wakes the pane") { !session.isBackgroundSleeping }
        try check(QuickTerminalOffscreen.isSafe(), "Fixture took user focus")
        if persistent { try verifyPollRate(session.id) }
        view.setSurfaceVisible(false)
        let pending = session.backgroundSleepTimer
        session.terminate()
        try check(pending?.isValid == false && session.backgroundSleepTimer == nil, "Close left a pending sleep timer")
        try wait("process exit") { !shell.isAlive }
        print(
            "PASS \(backend.rawValue) persistent=\(persistent): parking, PTY output, foreground jobs, occlusion, focus, minimize and close")
    }

    private static func verifyPollRate(_ id: UUID) throws {
        guard let monitor = PersistentPTY.reconnect(id: id) else { throw SleepFailure(description: "No persistent PTY") }
        monitor.startMonitoring()
        defer { monitor.stopMonitoring() }
        // Only a successful daemon poll can refresh this handle's cached directory.
        func observedRefreshes() -> Int {
            monitor.workingDirectory = ""
            var refreshes = 0
            let deadline = Date().addingTimeInterval(1.25)
            while Date() < deadline {
                pump(0.02)
                if !monitor.workingDirectory.isEmpty {
                    refreshes += 1
                    monitor.workingDirectory = ""
                }
            }
            return refreshes
        }
        let awake = observedRefreshes()
        monitor.setBackgroundSleeping(true)
        pump(0.25)
        let asleep = observedRefreshes()
        monitor.setBackgroundSleeping(false)
        let resumed = observedRefreshes()
        try check(awake >= 2 && asleep == 0 && resumed >= 2, "Unexpected refresh rate: \(awake)/\(asleep)/\(resumed)")
        print("PASS daemon refreshes per 1.25 s: awake=\(awake) asleep=\(asleep) resumed=\(resumed)")
    }
}
