import AppKit
import Darwin
import IOSurface
import Metal
import QuartzCore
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
        if backend == .alacritty {
            settings.preserveTerminalSessions = false
            try exerciseAlacrittyFrontendFixes()
        }
        settings.preserveTerminalSessions = false
        try exerciseContainerReuseAndResponderGuards(backend)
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

    private static func exerciseAlacrittyFrontendFixes() throws {
        try verifySelectionReadRetrySafety()
        try verifySelectionPaletteAndMetalRender()
        try verifyUnfocusedStreamingRendererLifecycle()
        try verifyParkedScrollStateAndResize()
    }

    private static func verifySelectionReadRetrySafety() throws {
        func simulate(
            _ responses: [String],
            maxBytes: Int = .max
        ) -> (value: String?, calls: Int) {
            var index = 0
            let value = AlacrittyTerminalView.readSelectionText(maxBytes: maxBytes) { buffer, capacity in
                let bytes = Array(responses[min(index, responses.count - 1)].utf8)
                index += 1
                guard let buffer, capacity >= bytes.count else { return bytes.count }
                bytes.withUnsafeBufferPointer { source in
                    if let base = source.baseAddress, !bytes.isEmpty {
                        buffer.update(from: base, count: bytes.count)
                    }
                }
                return bytes.count
            }
            return (value, index)
        }

        let grown = simulate(["hi", "hello 你好🚀"])
        try check(
            grown.value == "hello 你好🚀" && grown.calls == 3,
            "Selection retry must recover from UTF-8 growth: \(grown)")
        let shrunk = simulate(["hello world", "ok"])
        try check(
            shrunk.value == "ok" && shrunk.calls == 2,
            "Selection shrink must slice to written bytes without trailing NULs: \(shrunk)")
        let runaway = simulate(["a", "ab", "abc", "abcd", "abcde"])
        try check(
            runaway.value == nil && runaway.calls == 4,
            "Selection growing past 3 retries must return nil cleanly: \(runaway)")
        let capped = simulate(["hi", "hello world"], maxBytes: 5)
        try check(
            capped.value == nil && capped.calls == 2,
            "Selection growth exceeding maxBytes must return nil: \(capped)")
        let cleared = simulate(["hello", ""])
        try check(
            cleared.value == nil && cleared.calls == 2,
            "Cleared selection must return nil: \(cleared)")
        print("PASS alacritty: bounded selection retry handles growth, shrink, UTF-8, cap, and clear")
    }

    private static func verifySelectionPaletteAndMetalRender() throws {
        let device = MTLCreateSystemDefaultDevice()!
        let beforeCompilations = TerminalMetalRenderer.shaderCompilationCount
        let rendererA = TerminalMetalRenderer(device: device)!
        let rendererB = TerminalMetalRenderer(device: device)!
        let afterCompilations = TerminalMetalRenderer.shaderCompilationCount
        try check(
            afterCompilations == beforeCompilations || afterCompilations == beforeCompilations + 1,
            "Shader library compiled more than once for the same device")
        try check(
            TerminalMetalRenderer.shaderCompilationCount == afterCompilations,
            "Creating another renderer recompiled shaders")

        let cache = AlacrittyRenderer.ContrastCache()
        var samples: [ZshellCell] = []
        for flags: UInt16 in [
            0,
            UInt16(ZSHELL_CELL_SELECTED),
            UInt16(ZSHELL_CELL_SELECTED | ZSHELL_CELL_INVERSE),
            UInt16(ZSHELL_CELL_SELECTED | ZSHELL_CELL_DIM),
            UInt16(ZSHELL_CELL_SELECTED | ZSHELL_CELL_UNDERLINE | ZSHELL_CELL_STRIKEOUT),
            UInt16(ZSHELL_CELL_INVERSE),
            UInt16(ZSHELL_CELL_DIM),
        ] {
            var cell = ZshellCell()
            cell.ch = UInt32(UInt8(ascii: "X"))
            cell.fg = 0x223344
            cell.bg = 0x101820
            cell.flags = flags
            samples.append(cell)
        }
        for ratio in [1.0, 3.0, 7.0] {
            cache.setMinimumRatio(ratio)
            let palette = cache.selectionPalette()
            for cell in samples {
                try check(
                    cache.foreground(of: cell, default: 0x101820, selection: palette)
                        == AlacrittyRenderer.foreground(of: cell, default: 0x101820, minimumContrast: ratio),
                    "Cached selection foreground diverged at ratio \(ratio) flags \(cell.flags)"
                )
                try check(
                    AlacrittyRenderer.background(of: cell, default: 0x101820, selection: palette)
                        == AlacrittyRenderer.background(of: cell, default: 0x101820),
                    "Cached selection background diverged at ratio \(ratio) flags \(cell.flags)"
                )
            }
        }

        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = false
        layer.drawableSize = CGSize(width: 1600, height: 960)
        guard let drawable = layer.nextDrawable() else {
            throw SleepFailure(description: "Missing Metal drawable for 200x60 render")
        }
        let metrics = AlacrittyMetrics(
            family: "", fallbackFamily: "", size: 13, fontThicken: false,
            fontThickenStrength: 0, lineHeight: 1, cellWidth: 1
        )
        let columns = 200
        let rows = 60
        var cells = [ZshellCell](repeating: ZshellCell(), count: columns * rows)
        for index in cells.indices {
            cells[index].ch = UInt32(UInt8(ascii: "M"))
            cells[index].fg = 0x112233
            cells[index].bg = 0x050607
            cells[index].flags = UInt16(ZSHELL_CELL_SELECTED)
            if index % 40 == 0 {
                cells[index].flags |= UInt16(ZSHELL_CELL_UNDERLINE | ZSHELL_CELL_STRIKEOUT)
            }
        }
        var snapshot = ZshellSnapshot()
        snapshot.columns = columns
        snapshot.rows = rows
        snapshot.background = 0x050607
        snapshot.cursor_line = -1
        snapshot.cursor_column = -1
        let start = CFAbsoluteTimeGetCurrent()
        let rendered = cells.withUnsafeBufferPointer { buffer in
            snapshot.cells = buffer.baseAddress
            return rendererA.render(
                snapshot: snapshot, markedText: nil, kittyPlacements: [],
                metrics: metrics, padding: .zero, scale: 1, backgroundOpacity: 1,
                dirtyRows: nil, in: drawable, viewportSize: CGSize(width: 1600, height: 960),
                waitUntilCompleted: true
            )
        }
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000
        try check(rendered, "200x60 full-selected Metal render failed")
        _ = rendererB
        let expectedBG = AlacrittyRenderer.selectionColors().background
        var pixel = [UInt8](repeating: 0, count: 4)
        drawable.texture.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        let bgMatch =
            abs(Int(pixel[2]) - Int((expectedBG >> 16) & 0xff)) <= 1
            && abs(Int(pixel[1]) - Int((expectedBG >> 8) & 0xff)) <= 1
            && abs(Int(pixel[0]) - Int(expectedBG & 0xff)) <= 1
        try check(bgMatch, "Selected cell pixel \(pixel) did not match theme background \(String(format: "%06x", expectedBG))")
        print(
            String(
                format: "PASS alacritty: cached selection palette + 200x60 render (%.2f ms, compilations=%d)", elapsedMs,
                TerminalMetalRenderer.shaderCompilationCount))
    }

    private static func verifyUnfocusedStreamingRendererLifecycle() throws {
        let script = #"""
            /bin/stty -echo
            echo STREAM_READY
            i=1
            while [ $i -le 18 ]; do
                printf 'GROW_%02d_你好🚀_%s\n' "$i" "$(printf 'x%.0s' $(seq 1 "$i"))"
                sleep 0.045
                i=$((i+1))
            done
            echo STREAM_DONE
            read -r hold
            """#
        let session = TerminalSession(initialDirectory: NSHomeDirectory(), commandArguments: ["/bin/sh", "-c", script])
        let window = SleepWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            session.terminate()
            pump(0.3)
            window.close()
        }
        guard let view = session.surface as? AlacrittyTerminalView else {
            throw SleepFailure(description: "Expected AlacrittyTerminalView")
        }
        window.contentView = view
        window.orderFront(nil)
        view.setSurfaceVisible(true)
        try wait("stream ready") { view.readVisibleText(maxLines: 40, maxColumns: 160)?.contains("STREAM_READY") == true }

        let savedPasteboard = NSPasteboard.general.string(forType: .string)
        defer {
            if let savedPasteboard {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(savedPasteboard, forType: .string)
            }
        }
        let compilationsBefore = TerminalMetalRenderer.shaderCompilationCount
        var observedRendererIDs = Set<ObjectIdentifier>()
        var ticks = 0
        let deadline = Date().addingTimeInterval(0.95)
        while Date() < deadline {
            pump(0.03)
            if let id = view.metalRendererInstanceID {
                observedRendererIDs.insert(id)
                ticks += 1
            }
            view.selectAll(nil)
            view.copy(nil)
            view.findSelection()
        }
        view.endFind()
        try check(ticks >= 3, "Expected streaming unfocused frames to retain a renderer (ticks=\(ticks))")
        try check(
            observedRendererIDs.count == 1,
            "Unfocused streaming recreated metalRenderer instead of reusing it: \(observedRendererIDs.count)")
        try check(
            TerminalMetalRenderer.shaderCompilationCount == compilationsBefore,
            "Unfocused streaming recompiled Metal shaders")

        // Idle cooldown (~1.5s) releases VRAM cleanly.
        try wait("idle renderer cooldown") { view.metalRendererInstanceID == nil }

        // Parking and sleep release immediately without waiting for cooldown.
        view.setBackgroundOpacity(0.98)
        try check(view.metalRendererInstanceID != nil, "Expected refresh to allocate metalRenderer")
        view.setSurfaceVisible(false)
        try check(view.metalRendererInstanceID == nil, "Parking must immediately release metalRenderer")
        view.setSurfaceVisible(true)
        view.setBackgroundOpacity(0.99)
        try check(view.metalRendererInstanceID != nil, "Expected visible refresh to allocate metalRenderer")
        view.setRenderingAsleep(true)
        try check(view.metalRendererInstanceID == nil, "Sleep must immediately release metalRenderer")
        print(
            "PASS alacritty: unfocused streaming reused renderer (ticks=\(ticks)), concurrent copy/find stayed safe, idle/park/sleep released VRAM"
        )
    }

    private static func verifyParkedScrollStateAndResize() throws {
        let script = #"""
            /bin/stty -echo
            echo SCROLL_READY
            while IFS= read -r cmd; do
                if [ "$cmd" = flood ]; then
                    i=1
                    while [ $i -le 220 ]; do
                        echo "SCROLL_LINE_$i"
                        i=$((i+1))
                    done
                    echo FLOOD_DONE
                else
                    echo "ECHO_$cmd"
                fi
            done
            """#
        let session = TerminalSession(initialDirectory: NSHomeDirectory(), commandArguments: ["/bin/sh", "-c", script])
        let window = SleepWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 420),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer {
            session.terminate()
            pump(0.3)
            window.close()
        }
        guard let view = session.surface as? AlacrittyTerminalView else {
            throw SleepFailure(description: "Expected AlacrittyTerminalView")
        }
        window.contentView = view
        window.orderFront(nil)
        view.setSurfaceVisible(true)
        try wait("scroll ready") { view.readVisibleText(maxLines: 40, maxColumns: 160)?.contains("SCROLL_READY") == true }

        view.setSurfaceVisible(false)
        try check(session.sendCommand("flood\r"), "Parked flood command failed")
        try wait("parked flood output") {
            view.readVisibleText(maxLines: 40, maxColumns: 160)?.contains("FLOOD_DONE") == true
        }
        view.setSurfaceVisible(true)
        guard let afterWake = session.commandScrollPosition else {
            throw SleepFailure(description: "Missing commandScrollPosition after remount")
        }
        try check(
            afterWake.isScrollable && afterWake.totalRows >= 220,
            "Stale scroll state after wake: \(afterWake)")

        // Scroll up, park, and send input — Rust snaps to bottom and Swift must report it.
        view.scroll(toFraction: 0)
        try check(!session.terminalIsAtLiveBottom, "Expected scrolled-up pane not to be at live bottom")
        view.setSurfaceVisible(false)
        try check(view.sendText("ping\r"), "Parked write failed")
        try check(session.terminalIsAtLiveBottom, "Write on scrolled-up parked pane must report live bottom immediately")
        try wait("after-park ping") {
            view.readVisibleText(maxLines: 40, maxColumns: 160)?.contains("ECHO_ping") == true
        }
        view.setSurfaceVisible(true)

        let beforeRows = session.commandScrollPosition?.viewportRows ?? 0
        view.setFrameSize(NSSize(width: 800, height: 220))
        let afterRows = session.commandScrollPosition?.viewportRows ?? 0
        try check(
            afterRows > 0 && afterRows < beforeRows,
            "Resize did not immediately update viewportRows: \(beforeRows) -> \(afterRows)")
        print(
            "PASS alacritty: parked scroll state syncs on wake, write, and resize (total=\(afterWake.totalRows), rows=\(beforeRows)->\(afterRows))"
        )
    }

    private static func exerciseContainerReuseAndResponderGuards(_ backend: TerminalBackend) throws {
        let sessionA = TerminalSession(initialDirectory: NSHomeDirectory(), commandArguments: ["/bin/cat"])
        let sessionB = TerminalSession(initialDirectory: NSHomeDirectory(), commandArguments: ["/bin/cat"])
        let window = SleepWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let otherWindow = SleepWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled], backing: .buffered, defer: false)
        otherWindow.isReleasedWhenClosed = false
        defer {
            sessionA.terminate()
            sessionB.terminate()
            pump(0.3)
            window.close()
            otherWindow.close()
        }

        let root = NSView(frame: NSRect(x: 0, y: 0, width: 800, height: 500))
        window.contentView = root
        let container = TerminalContainerView(frame: root.bounds)
        root.addSubview(container)

        let queueBarA = PromptQueueBarView()
        let queueBarB = PromptQueueBarView()
        var staleLayoutFired = false
        queueBarA.onLayoutChange = { staleLayoutFired = true }
        let scrollbarA = NSView()
        let scrollbarB = NSView()

        // Mount session A, enable material chrome, then reuse the container for session B.
        container.mount(sessionA.surface, scrollbar: scrollbarA, queueBar: queueBarA)
        container.setMaterialActive(true)
        let material = container.subviews.compactMap { $0 as? NSVisualEffectView }.first
        let readOnlyButton = container.subviews.first { $0.identifier?.rawValue == "terminal-read-only-unlock" }
        try check(material != nil && readOnlyButton != nil, "Expected material background and read-only button chrome")

        container.mount(sessionB.surface, scrollbar: scrollbarB, queueBar: queueBarB)
        try check(sessionA.surface.superview == nil, "Reused container retained prior terminal surface")
        try check(scrollbarA.superview == nil, "Reused container retained prior scrollbar")
        try check(queueBarA.superview == nil, "Reused container retained prior queue bar")
        try check(queueBarA.onLayoutChange == nil, "Reused container kept prior queue bar layout callback")
        _ = staleLayoutFired
        try check(
            container.subviews.contains { $0 === material } && container.subviews.contains { $0 === readOnlyButton },
            "Reused container dropped permanent chrome")
        try check(
            container.subviews.last === readOnlyButton,
            "Reused container did not keep read-only button above mounted content")
        try check(
            container.subviews.first === material,
            "Reused container did not keep material background below mounted content")
        try check(
            container.subviews.contains { $0 === sessionB.surface }
                && container.subviews.contains { $0 === scrollbarB }
                && container.subviews.contains { $0 === queueBarB },
            "Reused container did not mount session B views")

        // Responder guards must allow live visible surfaces and reject parked, hidden, faded, or detached ones.
        try check(
            TerminalManager.canRestoreWorkspaceResponder(sessionB.surface, in: window),
            "Live visible terminal should be restorable")

        container.isHidden = true
        try check(
            !TerminalManager.canRestoreWorkspaceResponder(sessionB.surface, in: window),
            "Terminal under hidden ancestor must not be restorable")
        container.isHidden = false

        let alphaHost = NSView(frame: root.bounds)
        alphaHost.alphaValue = 0.005
        root.addSubview(alphaHost)
        container.removeFromSuperview()
        alphaHost.addSubview(container)
        try check(
            !TerminalManager.canRestoreWorkspaceResponder(sessionB.surface, in: window),
            "Terminal under near-zero-alpha ancestor must not be restorable")
        container.removeFromSuperview()
        root.addSubview(container)
        alphaHost.removeFromSuperview()

        sessionB.surface.alphaValue = 0
        try check(
            !TerminalManager.canRestoreWorkspaceResponder(sessionB.surface, in: window),
            "Zero-alpha terminal must not be restorable")
        sessionB.surface.alphaValue = 1

        try check(
            !TerminalManager.canRestoreWorkspaceResponder(sessionB.surface, in: otherWindow),
            "Terminal in another window must not be restorable")

        let parking = TerminalParkingContainerView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        root.addSubview(parking)
        parking.mount([sessionA])
        try check(
            sessionA.surface.superview === parking && sessionA.surface.window === window && !sessionA.surface.isSurfaceVisible,
            "Parking container did not keep session A attached and hidden")
        try check(
            !TerminalManager.canRestoreWorkspaceResponder(sessionA.surface, in: window),
            "Parked terminal must not be restorable")
        parking.alphaValue = 1
        try check(
            !TerminalManager.canRestoreWorkspaceResponder(sessionA.surface, in: window),
            "Parked terminal must not be restorable even if parking alpha is non-zero")
        parking.unmountAll()
        try check(
            !TerminalManager.canRestoreWorkspaceResponder(sessionA.surface, in: window),
            "Detached terminal must not be restorable")
        print("PASS \(backend.rawValue): container reuse preserves chrome, parking hides surface, responder guard rejects unsafe views")
    }
}
