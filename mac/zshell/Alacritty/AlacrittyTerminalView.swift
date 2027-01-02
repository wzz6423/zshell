//
//  AlacrittyTerminalView.swift
//  zshell
//

import AppKit
import Darwin
import GhosttyTerminal
import GhosttyTheme
import IOSurface
import Metal
import QuartzCore

/// Zshell's Alacritty backend: a `TerminalBackendSurface` rendered with Metal
/// from a CoreText glyph atlas on top of the `alacritty_terminal` crate.
///
/// The crate is emulation only — it has no renderer — so everything visible
/// here is Zshell's: cell layout, glyph drawing, the cursor, selection, and the
/// key encodings in `AlacrittyKeyMap`. State lives in Rust behind the handle;
/// this view snapshots the visible grid each time it draws.
final class AlacrittyTerminalView: NSView, TerminalBackendSurface, NSUserInterfaceValidations {
    weak var events: (any TerminalBackendEvents)? {
        didSet { flushPendingEvents(); refreshCommandRecords() }
    }
    var onBecomeFirstResponder: (() -> Void)?
    let splitTarget = SplitMenuTarget()
    let commandRouting = TerminalCommandRouting()
    lazy var hintMode = TerminalHintMode(surface: self)
    private(set) var inputGeneration: UInt64 = 0
    var isReadOnly = false {
        didSet {
            guard isReadOnly != oldValue else { return }
            inputGeneration &+= 1
            events?.terminalReadOnlyDidChange()
            if isReadOnly {
                aiInputEditor.cancel()
                unmarkText()
                inputSelectionAnchor = nil
                inputSelectionMouseEvent = nil
                pendingPromptSelectionActivation = false
                pendingPromptCaret = nil
                activePromptSelection = nil
                reportingMouseButton = false
                reportingRightMouseButton = false
                stopSelectionAutoscroll()
            }
            NotificationCenter.default.post(name: TerminalReadOnlyController.didChange, object: self)
        }
    }

    /// Matches the window padding Zshell's Ghostty panes use, so a pane looks
    /// the same whichever backend drew it.
    private static let padding = CGPoint(x: 10, y: 8)
    private static let scrollbackLines = 10_000
    /// Keep an unfocused pane's Metal renderer warm while output streams, then
    /// drop its atlas and row buffers once idle.
    private static let unfocusedRendererIdleInterval: TimeInterval = 1.5
    /// A prompt longer than this is not what click-to-position is for: one
    /// cursor key per character would cost more than the click saves.
    private static let maxPromptCursorSteps = 4096

    private struct GridGeometry: Equatable {
        let columns: Int
        let rows: Int
        let cellWidth: UInt16
        let cellHeight: UInt16
    }

    private var commandRecordState = TerminalCommandRecords()
    private var lastCommandRevision: UInt64?
    private var handle: OpaquePointer?
    private var foregroundProcessProvider: (() -> pid_t?)?
    private var reportsLocalWorkingDirectory = true
    private let token = AlacrittyRegistry.shared.nextToken()
    private var metrics: AlacrittyMetrics
    private var backgroundOpacity: CGFloat = 1
    var profileAppearance = TerminalProfileAppearance()
    var fontZoom = TerminalFontZoom()
    private var gridGeometry = GridGeometry(
        columns: 0, rows: 0, cellWidth: 0, cellHeight: 0
    )
    private var markedText = ""
    private(set) var isSurfaceVisible = false
    private var renderingAsleep = false
    /// Covers Metal while a parked surface is moving back into a real pane.
    /// The cover lives above the drawable so the GPU can acquire and present
    /// the first correctly-sized frame before the terminal becomes visible.
    private let presentationCoverLayer = CALayer()
    private var isAwaitingVisibleFrame = true
    private var presentationGeneration: UInt64 = 0
    private var lastPresentedSize: CGSize?
    private var lastPresentedScale: CGFloat?
    /// The last drawable's storage can be shown by an ordinary CALayer while
    /// Zshell is inactive. Retaining one frame is much cheaper than keeping the
    /// CAMetalLayer and its full triple-sized drawable pool alive.
    private var lastPresentedSurface: IOSurface?
    var presentedFrame: Any? { lastPresentedSurface }
    private var pendingEvents: [(kind: UInt32, payload: Data)] = []
    private var trackingArea: NSTrackingArea?
    private var modifierMonitor: Any?
    private var isPointerInside = false
    private var isCommandPressed = false
    /// The pane's base pointer: iBeam until a program asks for another shape
    /// with OSC 22, matching the `.text` default of Zshell's Ghostty panes.
    private var mouseShapeCursor: NSCursor = .iBeam
    private var reportingMouseButton = false
    private var reportingRightMouseButton = false
    private var isContextualLeftClick = false
    private var lastReportedFocus: Bool?
    private var cursorTimer: Timer?
    private var cursorBlinking = false
    private var cursorVisible = true
    private let progressBar = ZshellTerminalProgressBarView(frame: .zero)

    private var wheelScrollX = TerminalScrollAccumulator()
    private var wheelScrollY = TerminalScrollAccumulator()
    private var trackpadScrollX = TerminalScrollAccumulator()
    private var trackpadScrollY = TerminalScrollAccumulator()
    private var selectionAnchor: (line: Int, column: Int)?
    private var selectionWasDragged = false
    private var supportsInputSelection = false
    private var inputSelectionAnchor: PromptCaret?
    private var inputSelectionMouseEvent: NSEvent?
    private var suppressPointerEventsUntilMouseDown = false
    private var pendingPromptSelectionActivation = false
    /// PTY input is asynchronous. Keep the destination of a queued click
    /// move so a drag release does not measure from the emulator's stale
    /// cursor and enqueue a second, overshooting move.
    private var pendingPromptCaret: PromptCaret?
    /// Scrollback-absolute row where the editable area of the current prompt
    /// begins, so scrolling cannot move it. Rows above it are command output.
    private var promptInputRow: UInt64?
    private var activePromptSelection: (start: PromptCaret, end: PromptCaret)?
    private var isShellInputActive = false
    private lazy var aiInputEditor = TerminalAIInputEditor(
        readSnapshot: { [weak self] in self?.aiInputContext()?.snapshot },
        sendControl: { [weak self] in self?.write(Array($0.utf8)) },
        clearHighlight: { [weak self] in
            guard let self, let handle = self.handle else { return }
            zshell_alacritty_selection_clear(handle)
            self.scheduleRender(force: true)
        }
    )
    private var selectionAutoscrollTimer: Timer?
    private let findState = AlacrittyFind()
    private(set) var logContentRevision: UInt64 = 0
    private var hoveredURL: URLHit?

    func visibleSnapshotKey() -> TerminalViewportSnapshotKey? {
        guard let handle, gridGeometry.columns > 0, gridGeometry.rows > 0 else { return nil }
        let scroll = zshell_alacritty_scroll_metrics(handle)
        let position = TerminalScrollPosition(
            totalRows: UInt64(scroll.history_lines + scroll.screen_lines),
            viewportRows: UInt64(scroll.screen_lines),
            topRow: UInt64(max(0, scroll.history_lines - scroll.display_offset))
        )
        return TerminalViewportSnapshotKey(
            contentRevision: logContentRevision,
            scrollRevision: 0,
            textRevision: 0,
            boundsSize: bounds.size,
            backingScale: window?.backingScaleFactor ?? 1,
            gridColumns: gridGeometry.columns,
            gridRows: gridGeometry.rows,
            cellSize: CGSize(width: metrics.cellWidth, height: metrics.cellHeight),
            scrollPosition: position
        )
    }

    private struct URLHit: Equatable {
        let value: String
        let startLine: Int
        let startColumn: Int
        let endLine: Int
        let endColumn: Int
    }

    /// A boundary between grid cells: where a click landed, where a drag
    /// started, or where zsh's cursor is. Kept in cell coordinates so a drag's
    /// selection can be re-issued after being used to measure a distance.
    private struct PromptCaret {
        let line: Int
        let column: Int
        let rightHalf: Bool

        init(_ point: (line: Int, column: Int, rightHalf: Bool)) {
            line = point.line
            column = point.column
            rightHalf = point.rightHalf
        }

        /// Cells to the caret's left on its row. A click on a cell's right half
        /// belongs after that cell, which is why this is not the column.
        var x: CGFloat { CGFloat(column) + (rightHalf ? 1 : 0) }
    }

    /// Process metadata is a fallback until a shell reports OSC 7. It keeps
    /// ordinary local shells useful without integration; once OSC arrives it
    /// wins, since only the shell can report an SSH session's remote path.
    private var directoryTimer: Timer?
    private var lastReportedDirectory: String?
    private var usesOSCWorkingDirectory = false

    /// Shared across every pane: one device and one shader library is enough,
    /// and a per-pane device would duplicate the glyph atlas too.
    private static let sharedDevice = MTLCreateSystemDefaultDevice()

    private static func currentMetrics(
        _ appearance: TerminalProfileAppearance = .init(), fontZoom: TerminalFontZoom = .init()
    ) -> AlacrittyMetrics {
        let settings = AppSettings.shared
        return AlacrittyMetrics(
            family: appearance.effectiveFontFamily,
            fallbackFamily: settings.fontFallbackFamily,
            size: CGFloat(fontZoom.size(basedOn: appearance.effectiveFontSize)),
            fontThicken: settings.fontThicken,
            fontThickenStrength: settings.fontThickenStrength,
            lineHeight: CGFloat(settings.terminalLineHeight),
            cellWidth: CGFloat(settings.terminalCellWidth),
            fontFeatures: TerminalFontFeatures(settings.fontFeatures, ligatures: settings.fontLigatures)
        )
    }

    private let metalDevice = AlacrittyTerminalView.sharedDevice
    private var renderScheduled = false
    private var frozenFrameTimer: Timer?
    private var rendererReleaseTimer: Timer?
    private var lastFrozenFrame: CFTimeInterval = 0
    /// IME callbacks change only transient Metal instances, not emulator rows.
    private var preeditChanged = false
    /// The blink timer toggled the cursor. The next frame must present, but
    /// the grid itself did not change.
    private var cursorBlinkNeedsFrame = false
    /// Forces the next frame regardless of emulator damage. Set for changes
    /// the emulator knows nothing about — a resize, a new theme or font, a
    /// selection drag, focus — since those move pixels without touching a cell.
    private var needsUnconditionalRedraw = true
    private var metalRenderer: TerminalMetalRenderer?
    var metalRendererInstanceID: ObjectIdentifier? { metalRenderer.map(ObjectIdentifier.init) }
    private var minimumContrast = AppSettings.shared.terminalMinimumContrast
    private var kittyPlacements: [AlacrittyKittyPlacement] = []
    private var kittyImageData: [AlacrittyKittyImageKey: Data] = [:]

    override init(frame frameRect: NSRect) {
        metrics = Self.currentMetrics()
        super.init(frame: frameRect)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        registerForDraggedTypes([.fileURL])
        addSubview(progressBar)
        AlacrittyRegistry.shared.register(self, for: token)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationWillResignActive(_:)),
            name: NSApplication.willResignActiveNotification,
            object: nil
        )
        for name in [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
            NSWindow.didChangeOcclusionStateNotification,
        ] {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(effectiveFocusChanged(_:)),
                name: name,
                object: nil
            )
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    convenience init(launch: TerminalLaunch) {
        self.init(frame: NSRect(x: 0, y: 0, width: 800, height: 600))
        start(launch: launch)
    }

    deinit {
        frozenFrameTimer?.invalidate()
        rendererReleaseTimer?.invalidate()
        metalRenderer = nil
        directoryTimer?.invalidate()
        cursorTimer?.invalidate()
        selectionAutoscrollTimer?.invalidate()
        if let modifierMonitor {
            NSEvent.removeMonitor(modifierMonitor)
        }
        NotificationCenter.default.removeObserver(self)
        AlacrittyRegistry.shared.unregister(token)
        if let handle { zshell_alacritty_free(handle) }
    }

    // MARK: - Lifecycle

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func start(launch: TerminalLaunch) {
        foregroundProcessProvider = launch.foregroundProcessProvider
        reportsLocalWorkingDirectory = launch.reportsLocalWorkingDirectory
        supportsInputSelection = launch.usesZsh
        let geometry = gridGeometry(for: bounds.size)
        gridGeometry = geometry
        var theme = AlacrittyTheme.current(profileAppearance)

        handle = launch.withCConfig(
            columns: UInt16(geometry.columns),
            rows: UInt16(geometry.rows),
            cellWidth: geometry.cellWidth,
            cellHeight: geometry.cellHeight,
            scrollbackLines: Self.scrollbackLines,
            cursorShape: AppSettings.shared.cursorShape.alacrittyValue,
            cursorBlinking: AppSettings.shared.cursorBlinking
        ) { config in
            withUnsafePointer(to: &theme) { themePointer in
                zshell_alacritty_new(
                    config,
                    themePointer,
                    alacrittyEventCallback,
                    UnsafeMutableRawPointer(bitPattern: UInt(token))
                )
            }
        }

        if handle == nil {
            NSLog("zshell: failed to start the Alacritty backend for \(launch.program)")
            return
        }
    }

    /// Directory polling and cursor blinking are useful only for the pane the
    /// user can currently interact with. Leaving them running for parked tabs
    /// or while another app is active prevents the terminal heap and Metal
    /// drawable pages from becoming cold enough for macOS to reclaim.
    private func updateActiveTimers() {
        updateDirectoryPolling()
        updateCursorTimer()
    }

    private var shouldKeepMetalLayerActive: Bool {
        isSurfaceVisible && !renderingAsleep && window?.isKeyWindow == true
    }

    private func updateBackingLayerActivity(forceFrame: Bool = false) {
        if shouldKeepMetalLayerActive {
            cancelFrozenFrame()
            cancelRendererRelease()
            let needsMetalLayer = !(layer is CAMetalLayer)
            guard needsMetalLayer || forceFrame else { return }
            if needsMetalLayer {
                lastPresentedSurface = nil
                replaceBackingLayer(with: makeBackingLayer())
            }
            isAwaitingVisibleFrame = true
            setPresentationCoverVisible(true)
            needsUnconditionalRedraw = true
            if !renderFrame(waitUntilCompleted: true) {
                scheduleRender(force: true)
            }
        } else {
            freezeVisibleFrame()
        }
    }

    /// Keep the last submitted terminal image visible behind other apps and
    /// Zshell windows, but release the CAMetalLayer drawable pool and renderer.
    /// A CAMetal drawable is IOSurface-backed, and CALayer can display that
    /// same surface directly without copying it through the CPU.
    private func freezeVisibleFrame(
        cursorHasFocus: Bool? = nil,
        retainRenderer: Bool = false
    ) {
        guard isSurfaceVisible, layer is CAMetalLayer else { return }
        cancelFrozenFrame()
        lastFrozenFrame = CACurrentMediaTime()
        let cursorWasVisible = !cursorBlinking || cursorVisible
        // The last active frame may be the hidden half of a cursor blink.
        // Present the steady inactive cursor before retaining that drawable.
        cursorTimer?.invalidate()
        cursorTimer = nil
        cursorVisible = true
        needsUnconditionalRedraw = true
        let renderedInactive = renderFrame(
            waitUntilCompleted: true,
            cursorHasFocus: cursorHasFocus
        )
        cursorTimer?.invalidate()
        cursorTimer = nil
        cursorVisible = true

        presentationCoverLayer.removeFromSuperlayer()
        let frozenLayer = CALayer()
        frozenLayer.isOpaque = false
        // The retained drawable already contains the translucent theme clear.
        frozenLayer.backgroundColor = lastPresentedSurface == nil ? terminalBackgroundColor : nil
        frozenLayer.contents = lastPresentedSurface
        frozenLayer.contentsScale =
            lastPresentedScale
            ?? window?.backingScaleFactor
            ?? 2
        frozenLayer.contentsGravity = .topLeft
        frozenLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        if !renderedInactive, !cursorWasVisible {
            addInactiveCursorOverlay(to: frozenLayer)
        }
        if retainRenderer, metalRenderer != nil {
            scheduleRendererRelease()
        } else {
            releaseMetalRenderer()
        }
        replaceBackingLayer(with: frozenLayer)
    }

    /// Re-renders the retained image while Zshell or its terminal window is not
    /// focused. A normal scheduled frame cannot update this state because the
    /// inactive terminal is backed by a plain `CALayer`, not a `CAMetalLayer`.
    ///
    /// The Metal layer exists only long enough to produce the new retained
    /// frame, so a background script can remain visibly live without restoring
    /// the idle drawable pool between output events. The renderer itself stays
    /// warm briefly so streaming output avoids rebuilding the glyph atlas.
    private func refreshFrozenFrame() {
        guard !renderingAsleep else { return }
        guard isSurfaceVisible, !(layer is CAMetalLayer) else {
            scheduleRender(force: true)
            return
        }
        replaceBackingLayer(with: makeBackingLayer())
        freezeVisibleFrame(cursorHasFocus: false, retainRenderer: true)
    }

    private func cancelFrozenFrame() {
        frozenFrameTimer?.invalidate()
        frozenFrameTimer = nil
    }

    private func releaseMetalRenderer() {
        cancelRendererRelease()
        metalRenderer = nil
    }

    private func cancelRendererRelease() {
        rendererReleaseTimer?.invalidate()
        rendererReleaseTimer = nil
    }

    private func scheduleRendererRelease() {
        let deadline = Date().addingTimeInterval(Self.unfocusedRendererIdleInterval)
        if let timer = rendererReleaseTimer, timer.isValid {
            timer.fireDate = deadline
            return
        }
        let timer = Timer(fire: deadline, interval: 0, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.rendererReleaseTimer = nil
                guard !(self.layer is CAMetalLayer) else { return }
                self.metalRenderer = nil
            }
        }
        rendererReleaseTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Rebuilding a frozen frame creates a Metal renderer and waits for the GPU.
    /// Keep the first output immediate and coalesce bursts without postponing the last frame.
    private func scheduleOutputFrame() {
        guard frozenFrameTimer == nil else { return }
        let delay = lastFrozenFrame + 0.05 - CACurrentMediaTime()
        guard !(layer is CAMetalLayer), delay > 0 else {
            scheduleRender()
            return
        }
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.frozenFrameTimer = nil
                self.scheduleRender()
            }
        }
        frozenFrameTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// AppKit can revoke CAMetalLayer drawables before focus-loss callbacks
    /// finish. If the retained frame caught the hidden blink phase, draw the
    /// steady cursor as ordinary layers over that frozen IOSurface.
    private func addInactiveCursorOverlay(to frozenLayer: CALayer) {
        guard let handle else { return }
        var snapshot = ZshellSnapshot()
        zshell_alacritty_snapshot(handle, &snapshot)
        guard snapshot.cursor_line >= 0, snapshot.cursor_column >= 0 else { return }

        let cell = CGRect(
            x: Self.padding.x + CGFloat(snapshot.cursor_column) * metrics.cellWidth,
            y: bounds.maxY - Self.padding.y
                - CGFloat(snapshot.cursor_line + 1) * metrics.cellHeight,
            width: metrics.cellWidth,
            height: metrics.cellHeight
        )
        let frames: [CGRect] =
            switch snapshot.cursor_shape {
            case 1:
                [CGRect(x: 0, y: 0, width: cell.width, height: 2)]
            case 2:
                [CGRect(x: 0, y: 0, width: 2, height: cell.height)]
            default:
                [
                    CGRect(x: 0, y: 0, width: cell.width, height: 1),
                    CGRect(x: 0, y: cell.height - 1, width: cell.width, height: 1),
                    CGRect(x: 0, y: 0, width: 1, height: cell.height),
                    CGRect(x: cell.width - 1, y: 0, width: 1, height: cell.height),
                ]
            }

        let overlay = CALayer()
        overlay.frame = cell
        overlay.contentsScale = frozenLayer.contentsScale
        let color = AlacrittyRenderer.color(snapshot.cursor_color)
        for frame in frames {
            let segment = CALayer()
            segment.frame = frame
            segment.backgroundColor = color
            segment.contentsScale = frozenLayer.contentsScale
            overlay.addSublayer(segment)
        }
        frozenLayer.addSublayer(overlay)
    }

    private func updateDirectoryPolling() {
        let shouldPoll =
            reportsLocalWorkingDirectory && !usesOSCWorkingDirectory && shouldKeepMetalLayerActive
        guard shouldPoll else {
            directoryTimer?.invalidate()
            directoryTimer = nil
            return
        }
        // A parked or inactive pane may have changed directories since its
        // last poll. Catch it up before waiting for the first timer tick.
        reportWorkingDirectory()
        guard directoryTimer == nil else { return }
        directoryTimer = Timer.scheduledTimer(
            withTimeInterval: 1, repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportWorkingDirectory() }
        }
    }

    private func reportWorkingDirectory() {
        guard reportsLocalWorkingDirectory, !usesOSCWorkingDirectory, let handle else { return }
        // The foreground job's directory, falling back to the shell's — a
        // long-running command should not blank the label.
        let pid = foregroundProcessProvider?() ?? zshell_alacritty_foreground_pid(handle)
        guard
            let path = processWorkingDirectory(pid: pid)
                ?? processWorkingDirectory(pid: zshell_alacritty_child_pid(handle))
        else { return }
        guard path != lastReportedDirectory else { return }
        lastReportedDirectory = path
        events?.terminalDidChangeWorkingDirectory(path)
    }

    func detach() {
        cancelFrozenFrame()
        releaseMetalRenderer()
        logContentRevision &+= 1
        hintMode.dismiss(restoringFocus: false)
        foregroundProcessProvider = nil
        directoryTimer?.invalidate()
        directoryTimer = nil
        cursorTimer?.invalidate()
        cursorTimer = nil
        stopSelectionAutoscroll()
        isPointerInside = false
        isCommandPressed = false
        stopModifierMonitor()
        updateHoveredURL(nil)
        guard let handle else { return }
        self.handle = nil
        zshell_alacritty_free(handle)
    }

    func setRenderingAsleep(_ asleep: Bool) {
        let changed = asleep != renderingAsleep
        renderingAsleep = asleep
        if asleep {
            cancelFrozenFrame()
            releaseMetalRenderer()
        }
        if !asleep, isSurfaceVisible, !shouldKeepMetalLayerActive {
            refreshFrozenFrame()
        } else {
            updateBackingLayerActivity()
        }
        if changed, !asleep, isSurfaceVisible {
            reportScroll()
        }
        updateActiveTimers()
    }

    func setSurfaceVisible(_ visible: Bool) {
        if !visible { hintMode.dismiss(restoringFocus: false) }
        // The flag stops wakeups from scheduling frames nothing will
        // composite; parking also drops renderer-owned GPU allocations below.
        let changed = visible != isSurfaceVisible
        defer { events?.terminalPresentationDidChange() }
        guard changed else {
            if visible { updateFocusReport() }
            return
        }
        isSurfaceVisible = visible
        presentationGeneration &+= 1
        if visible {
            updateBackingLayerActivity(forceFrame: true)
            updateActiveTimers()
            updateFocusReport()
            reportScroll()
        } else {
            cancelFrozenFrame()
            events?.terminalDidResignFocus()
            stopSelectionAutoscroll()
            isPointerInside = false
            stopModifierMonitor()
            updateHoveredURL(nil)
            // Drop the glyph atlas and row/instance buffers while parked,
            // matching Ghostty's occluded-surface GPU memory behavior.
            releaseMetalRenderer()
            // CAMetalLayer retains its current display drawable even after
            // `device` becomes nil. Replace the layer entirely so Core
            // Animation releases that drawable and its pool. A 1800×1600
            // BGRA drawable is ~11.5 MiB, so one per parked tab dominates
            // multi-tab memory.
            presentationCoverLayer.removeFromSuperlayer()
            let parkedLayer = CALayer()
            parkedLayer.isOpaque = false
            parkedLayer.backgroundColor = terminalBackgroundColor
            parkedLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
            replaceBackingLayer(with: parkedLayer)
            lastPresentedSize = nil
            lastPresentedScale = nil
            lastPresentedSurface = nil
            isAwaitingVisibleFrame = true
            cursorTimer?.invalidate()
            cursorTimer = nil
            cursorBlinking = false
            cursorVisible = true
            directoryTimer?.invalidate()
            directoryTimer = nil
        }
    }

    func applyAppearance() {
        let oldCellSize = CGSize(width: metrics.cellWidth, height: metrics.cellHeight)
        metrics = Self.currentMetrics(profileAppearance, fontZoom: fontZoom)
        minimumContrast = AppSettings.shared.terminalMinimumContrast
        metalRenderer?.setMinimumContrast(minimumContrast)
        presentationCoverLayer.backgroundColor = terminalBackgroundColor
        var theme = AlacrittyTheme.current(profileAppearance)
        if let handle {
            withUnsafePointer(to: &theme) { zshell_alacritty_set_theme(handle, $0) }
            zshell_alacritty_set_cursor_style(
                handle,
                profileAppearance.effectiveCursorShape.alacrittyValue,
                profileAppearance.effectiveCursorBlinking
            )
        }
        // A new cell size means a different column count.
        synchronizeGridSize()
        let cellSize = CGSize(width: metrics.cellWidth, height: metrics.cellHeight)
        if cellSize != oldCellSize {
            hoveredURL = nil
            inputContext?.invalidateCharacterCoordinates()
            events?.terminalDidChangeCellSize(cellSize)
            hintMode.refreshSnapshot()
        }
        refreshFrozenFrame()
    }

    func setBackgroundOpacity(_ opacity: CGFloat) {
        backgroundOpacity = min(max(opacity, 0), 1)
        presentationCoverLayer.backgroundColor = terminalBackgroundColor
        needsUnconditionalRedraw = true
        if layer is CAMetalLayer {
            scheduleRender(force: true)
        } else {
            refreshFrozenFrame()
        }
    }

    var foregroundPid: pid_t? {
        if let foregroundProcessProvider { return foregroundProcessProvider() }
        guard let handle else { return nil }
        let pid = zshell_alacritty_foreground_pid(handle)
        return pid > 0 ? pid : nil
    }

    // MARK: - Geometry

    override func layout() {
        super.layout()
        let height: CGFloat = 2
        progressBar.frame = CGRect(
            x: 0, y: bounds.height - height,
            width: bounds.width, height: height
        )
        if hasMarkedText() {
            inputContext?.invalidateCharacterCoordinates()
        }
    }

    private func gridGeometry(for size: CGSize) -> GridGeometry {
        let usableWidth = size.width - Self.padding.x * 2
        let usableHeight = size.height - Self.padding.y * 2
        return GridGeometry(
            columns: max(1, Int(usableWidth / metrics.cellWidth)),
            rows: max(1, Int(usableHeight / metrics.cellHeight)),
            cellWidth: UInt16(metrics.cellWidth.rounded()),
            cellHeight: UInt16(metrics.cellHeight.rounded())
        )
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != frame.size
        if changed, isSurfaceVisible, isAwaitingVisibleFrame {
            // Invalidate a startup-sized frame that completed while Auto
            // Layout was still moving this surface out of parking.
            presentationGeneration &+= 1
            setPresentationCoverVisible(true)
        }
        super.setFrameSize(newSize)
        synchronizeGridSize()
        // Padding remainder changes even when the number of rows/columns does
        // not, so a sub-cell resize still needs one host-side frame.
        if changed {
            inputContext?.invalidateCharacterCoordinates()
            scheduleRender(force: true)
        }
    }

    /// Pushes the current geometry down to the emulator, which resizes the
    /// grid and sends SIGWINCH. No-op when nothing changed, so a layout pass
    /// does not disturb a running TUI.
    private func synchronizeGridSize() {
        guard let handle else { return }
        let geometry = gridGeometry(for: bounds.size)
        guard geometry != gridGeometry else { return }
        events?.terminalWillChangeViewport()
        gridGeometry = geometry
        logContentRevision &+= 1
        zshell_alacritty_resize(
            handle,
            UInt16(geometry.columns), UInt16(geometry.rows),
            geometry.cellWidth, geometry.cellHeight
        )
        scheduleRender(force: true)
        reportScroll()
    }

    override var isFlipped: Bool { false }

    override var isOpaque: Bool { false }

    // MARK: - Drawing

    /// Metal draws into a `CAMetalLayer` rather than the view's context, so
    /// this view has no `draw(_:)`. `needsDisplay` still drives redraws —
    /// AppKit coalesces it per run-loop turn, which is exactly the batching a
    /// burst of PTY output wants.
    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = metalDevice
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = false
        // Terminal frames are cheap enough to keep up with the display link;
        // a third full-window drawable only adds one pane-sized IOSurface
        // (~15 MiB on a large Retina window) without improving throughput.
        layer.maximumDrawableCount = 2
        // Core Animation's default `.resize` gravity can stretch a startup-
        // sized drawable across the real pane for a few frames on first
        // attachment, making restored text flash at a much larger size. Keep
        // any previous drawable pixel-accurate while the correct frame arrives.
        layer.contentsGravity = .topLeft
        layer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        layer.needsDisplayOnBoundsChange = true
        presentationCoverLayer.backgroundColor = terminalBackgroundColor
        presentationCoverLayer.frame = layer.bounds
        presentationCoverLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        presentationCoverLayer.isHidden = false
        layer.addSublayer(presentationCoverLayer)
        return layer
    }

    private func replaceBackingLayer(with newLayer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        newLayer.frame = bounds
        layer = newLayer
        CATransaction.commit()
    }

    /// Coalesces a burst of PTY wakeups into one frame per run-loop turn.
    ///
    /// AppKit's layer-display cycle is not used: it expects to draw into the
    /// layer's backing store, which a `CAMetalLayer` does not have, so a
    /// Metal view drives its own redraws. This is what `needsDisplay` did on
    /// the CoreText path.
    private func scheduleRender(force: Bool = false) {
        if force { needsUnconditionalRedraw = true }
        guard !renderScheduled, isSurfaceVisible, !renderingAsleep else { return }
        renderScheduled = true
        RunLoop.main.perform(inModes: [.common]) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.renderScheduled = false
                guard self.isSurfaceVisible, !self.renderingAsleep else { return }
                if self.layer is CAMetalLayer {
                    self.renderFrame()
                } else {
                    self.refreshFrozenFrame()
                }
            }
        }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        // A move between displays changes the backing scale, which invalidates
        // every rasterized glyph.
        guard let scale = window?.backingScaleFactor else { return }
        (self.layer as? CAMetalLayer)?.contentsScale = scale
        inputContext?.invalidateCharacterCoordinates()
        scheduleRender(force: true)
    }

    @discardableResult
    private func renderFrame(
        waitUntilCompleted: Bool = false,
        cursorHasFocus: Bool? = nil
    ) -> Bool {
        guard let handle, let metalLayer = layer as? CAMetalLayer else { return false }
        // Full-screen TUIs use DEC mode 2026 to replace a frame atomically.
        // A host cursor tick must not expose the cleared intermediate grid.
        if !waitUntilCompleted, zshell_alacritty_synchronized_update(handle) {
            return true
        }
        revalidateURLHoverForRender()
        if metalRenderer == nil, let metalDevice {
            metalRenderer = TerminalMetalRenderer(device: metalDevice)
            metalRenderer?.setMinimumContrast(minimumContrast)
        }
        guard let renderer = metalRenderer else {
            NSLog("zshell: no Metal device; the Alacritty backend cannot draw")
            return false
        }

        if let activePromptSelection {
            updateSelection(
                from: activePromptSelection.start,
                to: activePromptSelection.end,
                handle: handle
            )
            needsUnconditionalRedraw = true
        }

        // A wakeup means bytes arrived, not that the grid moved. Ask the
        // emulator whether anything actually changed before paying for a
        // snapshot and a full instance rebuild — a heartbeat or a cursor
        // query would otherwise cost a whole frame.
        var damage = ZshellDamage()
        zshell_alacritty_take_damage(handle, &damage)

        // nil rebuilds every row: full emulator damage, or a host change the
        // emulator never saw (resize, theme, selection, focus). A cursor blink
        // or preedit still presents with an empty row list. The block cursor's
        // row is added after its visibility rewrite, below.
        let partialRows: [Int]?
        if damage.kind == ZSHELL_DAMAGE_PARTIAL, let rows = damage.rows {
            partialRows = (0 ..< damage.rows_len).map { Int(rows[$0]) }
        } else {
            partialRows = nil
        }
        let decision = terminalFrameRowDecision(
            needsUnconditionalRedraw: needsUnconditionalRedraw,
            damageKind: damage.kind,
            partialRows: partialRows,
            presentWithoutDamage: preeditChanged || cursorBlinkNeedsFrame
        )
        guard decision.presents else {
            AlacrittyRenderStats.shared.skipped()
            return true
        }
        var dirtyRows = decision.dirtyRows
        // A successful submission consumes the host-only invalidation. Keep it
        // pending if drawable acquisition or command encoding fails so the next
        // scheduled frame can still present the latest composition state.
        let consumesUnconditionalRedraw = needsUnconditionalRedraw
        let consumesPreeditChange = preeditChanged
        let consumesCursorBlink = cursorBlinkNeedsFrame
        let renderStart = CFAbsoluteTimeGetCurrent()
        defer { AlacrittyRenderStats.shared.frame(seconds: CFAbsoluteTimeGetCurrent() - renderStart) }

        let scale = window?.backingScaleFactor ?? 2
        metalLayer.device = metalDevice
        metalLayer.contentsScale = scale
        let size = bounds.size
        guard size.width > 0, size.height > 0 else {
            needsUnconditionalRedraw = true
            return false
        }
        metalLayer.drawableSize = CGSize(
            width: size.width * scale, height: size.height * scale
        )
        guard let drawable = metalLayer.nextDrawable() else {
            needsUnconditionalRedraw = true
            return false
        }
        // Keep the IOSurface before render schedules this drawable for
        // presentation. Accessing drawable.texture afterward is invalid.
        let drawableSurface = drawable.texture.iosurface

        var snapshot = ZshellSnapshot()
        zshell_alacritty_snapshot(handle, &snapshot)
        applyHoveredURLUnderline(to: &snapshot)
        updateKittyGraphics(handle: handle)
        // Capture the anchor before cursor blink and focus styling rewrite the
        // snapshot; marked text is independent of whether the cursor is drawn.
        let preedit: TerminalMarkedText? =
            !markedText.isEmpty && snapshot.cursor_line >= 0 && snapshot.cursor_column >= 0
            ? TerminalMarkedText(
                text: markedText,
                line: Int(snapshot.cursor_line),
                column: Int(snapshot.cursor_column)
            )
            : nil
        // Captured before blink visibility clears the cursor. Rebuilding the
        // row first would see the block cursor and store the background color
        // again on the hide frame.
        let blinkCursorRow = Int(snapshot.cursor_line)
        let blinkCursorShape = Int(snapshot.cursor_shape)
        updateCursorBlinking(snapshot.cursor_blinking)
        if preedit != nil {
            snapshot.cursor_line = -1
            snapshot.cursor_column = -1
        } else if cursorBlinking, !cursorVisible {
            snapshot.cursor_line = -1
            snapshot.cursor_column = -1
        } else if !(cursorHasFocus ?? hasEffectiveTerminalFocus),
            snapshot.cursor_shape == 0
        {
            snapshot.cursor_shape = 3
        }
        dirtyRows = terminalCursorBlinkDirtyRows(
            dirtyRows: dirtyRows,
            cursorBlinkOnly: (cursorBlinkNeedsFrame && preedit == nil) || preeditChanged,
            cursorShape: blinkCursorShape,
            cursorRow: blinkCursorRow
        )
        let generation = presentationGeneration
        let presentationToken = token
        let tracksPresentedGeometry =
            !waitUntilCompleted
            && (isAwaitingVisibleFrame
                || lastPresentedSize != size
                || lastPresentedScale != scale)
        let onPresented: (@Sendable () -> Void)?
        if tracksPresentedGeometry {
            onPresented = {
                DispatchQueue.main.async {
                    AlacrittyRegistry.shared.view(for: presentationToken)?.didPresentFrame(
                        generation: generation,
                        size: size,
                        scale: scale
                    )
                }
            }
        } else {
            onPresented = nil
        }
        let rendererID = ObjectIdentifier(renderer)
        let onBufferAvailable: @Sendable () -> Void = {
            DispatchQueue.main.async {
                guard let view = AlacrittyRegistry.shared.view(for: presentationToken),
                    view.presentationGeneration == generation,
                    view.layer is CAMetalLayer,
                    view.needsUnconditionalRedraw,
                    let currentRenderer = view.metalRenderer,
                    ObjectIdentifier(currentRenderer) == rendererID
                else { return }
                view.scheduleRender()
            }
        }
        let submitted = renderer.render(
            snapshot: snapshot,
            markedText: preedit,
            kittyPlacements: kittyPlacements,
            metrics: metrics,
            padding: Self.padding,
            scale: scale,
            backgroundOpacity: backgroundOpacity,
            paddingColor: AppSettings.shared.terminalPaddingColor,
            dirtyRows: dirtyRows,
            in: drawable,
            viewportSize: size,
            onPresented: onPresented,
            onBufferAvailable: onBufferAvailable,
            waitUntilCompleted: waitUntilCompleted
        )
        if submitted {
            if consumesUnconditionalRedraw {
                needsUnconditionalRedraw = false
            }
            if consumesPreeditChange {
                preeditChanged = false
            }
            if consumesCursorBlink {
                cursorBlinkNeedsFrame = false
            }
            lastPresentedSurface = drawableSurface
        } else {
            needsUnconditionalRedraw = true
        }
        if submitted, waitUntilCompleted {
            lastPresentedSize = size
            lastPresentedScale = scale
            isAwaitingVisibleFrame = false
            setPresentationCoverVisible(false)
        }
        AlacrittyRenderStats.shared.rebuilt(
            rows: dirtyRows?.count ?? snapshot.rows
        )
        return submitted
    }

    private var terminalBackgroundColor: CGColor {
        let isDark =
            effectiveAppearance.bestMatch(
                from: [.darkAqua, .aqua]
            ) == .darkAqua
        return profileAppearance.theme(dark: isDark).backgroundNSColor
            .withAlphaComponent(backgroundOpacity)
            .cgColor
    }

    /// Snapshot cells are rebuilt by the bridge for every frame, so adding the
    /// transient hover underline here cannot leak into terminal state.
    private func applyHoveredURLUnderline(to snapshot: inout ZshellSnapshot) {
        guard let hoveredURL,
            snapshot.columns > 0,
            snapshot.rows > 0,
            let cells = snapshot.cells
        else { return }

        let mutableCells = UnsafeMutablePointer(mutating: cells)
        let firstRow = max(hoveredURL.startLine, 0)
        let lastRow = min(hoveredURL.endLine, snapshot.rows - 1)
        guard firstRow <= lastRow else { return }

        for row in firstRow ... lastRow {
            let firstColumn = row == hoveredURL.startLine ? hoveredURL.startColumn : 0
            let lastColumn =
                row == hoveredURL.endLine
                ? hoveredURL.endColumn : snapshot.columns - 1
            let clampedFirst = max(firstColumn, 0)
            let clampedLast = min(lastColumn, snapshot.columns - 1)
            guard clampedFirst <= clampedLast else { continue }

            for column in clampedFirst ... clampedLast {
                mutableCells[row * snapshot.columns + column].flags |= UInt16(
                    ZSHELL_CELL_UNDERLINE
                )
            }
        }
    }

    private func updateKittyGraphics(handle: OpaquePointer) {
        var snapshot = ZshellKittySnapshot()
        zshell_alacritty_kitty_snapshot(handle, &snapshot)
        guard snapshot.placements_len > 0, let placements = snapshot.placements else {
            kittyPlacements = []
            kittyImageData = [:]
            return
        }

        let buffer = UnsafeBufferPointer(
            start: placements,
            count: Int(snapshot.placements_len)
        )
        var activeImageKeys = Set<AlacrittyKittyImageKey>()
        kittyPlacements = buffer.compactMap { placement in
            let key = AlacrittyKittyImageKey(
                imageID: placement.image_id,
                generation: placement.image_generation
            )
            activeImageKeys.insert(key)
            let png: Data
            if let cached = kittyImageData[key] {
                png = cached
            } else if placement.png_len > 0, let bytes = placement.png {
                png = Data(bytes: bytes, count: Int(placement.png_len))
                kittyImageData[key] = png
            } else {
                return nil
            }
            return AlacrittyKittyPlacement(placement, png: png)
        }
        kittyImageData = kittyImageData.filter { activeImageKeys.contains($0.key) }
    }

    private func didPresentFrame(
        generation: UInt64,
        size: CGSize,
        scale: CGFloat
    ) {
        guard generation == presentationGeneration else { return }
        lastPresentedSize = size
        lastPresentedScale = scale
        guard isAwaitingVisibleFrame else { return }
        let currentScale = window?.backingScaleFactor ?? 2
        guard isSurfaceVisible,
            bounds.size == size,
            currentScale == scale
        else {
            // Geometry changed after this command buffer was submitted. Its
            // drawable stays behind the cover; render another at the new size.
            if isSurfaceVisible { scheduleRender(force: true) }
            return
        }
        isAwaitingVisibleFrame = false
        setPresentationCoverVisible(false)
    }

    private func setPresentationCoverVisible(_ visible: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        presentationCoverLayer.isHidden = !visible
        CATransaction.commit()
    }

    /// IME candidate-window anchor derived from the emulator's logical input
    /// cursor, independent of whether the terminal cursor itself is drawn.
    private func imeCaretRect(snapshot: ZshellSnapshot) -> NSRect? {
        guard snapshot.ime_cursor_line >= 0,
            snapshot.ime_cursor_column >= 0
        else { return nil }
        return NSRect(
            x: Self.padding.x + CGFloat(snapshot.ime_cursor_column) * metrics.cellWidth,
            y: bounds.maxY - Self.padding.y
                - CGFloat(snapshot.ime_cursor_line + 1) * metrics.cellHeight,
            width: metrics.cellWidth,
            height: metrics.cellHeight
        )
    }

    private func updateCursorBlinking(_ blinking: Bool) {
        if blinking != cursorBlinking {
            cursorBlinking = blinking
            cursorVisible = true
        }
        updateCursorTimer()
    }

    private func updateCursorTimer() {
        let shouldBlink =
            cursorBlinking && !renderingAsleep && isSurfaceVisible && hasEffectiveTerminalFocus
        guard shouldBlink else {
            cursorTimer?.invalidate()
            cursorTimer = nil
            cursorVisible = true
            return
        }
        guard cursorTimer == nil else { return }
        cursorTimer = Timer.scheduledTimer(
            withTimeInterval: 0.5, repeats: true
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.cursorBlinking else { return }
                self.cursorVisible.toggle()
                // The grid is unchanged. Ask for a frame that appends the
                // cursor from cursorVisible and reuses every cached row.
                self.cursorBlinkNeedsFrame = true
                self.scheduleRender(force: false)
            }
        }
    }

    private func resetCursorBlink() {
        guard cursorBlinking else { return }
        cursorTimer?.invalidate()
        cursorTimer = nil
        cursorVisible = true
        updateCursorTimer()
        scheduleRender(force: true)
    }

    /// Feeds Zshell's overlay scrollbar.
    ///
    /// Deliberately not called from `draw(_:)`: the session republishes into
    /// SwiftUI from here, and mutating view state inside a draw pass makes
    /// AppKit abandon it part-way, leaving stale rows on screen.
    private func reportScroll() {
        guard let handle else { return }
        let scroll = zshell_alacritty_scroll_metrics(handle)
        // `display_offset` counts up from the prompt, the scrollbar down from the oldest row.
        let position = TerminalScrollPosition(
            totalRows: UInt64(scroll.history_lines + scroll.screen_lines), viewportRows: UInt64(scroll.screen_lines),
            topRow: UInt64(max(0, scroll.history_lines - scroll.display_offset))
        )
        events?.terminalDidScroll(position)
    }

    // MARK: - Events from the PTY thread

    /// Always called on the main thread; `alacrittyEventCallback` bounces.
    private func refreshCommandRecords() {
        guard let handle else { return }
        let revision = zshell_alacritty_command_revision(handle)
        guard revision != lastCommandRevision, let text = zshell_alacritty_command_records(handle) else { return }
        defer { zshell_alacritty_string_free(text) }
        lastCommandRevision = revision
        if commandRecordState.update(Data(String(cString: text).utf8)) {
            events?.terminalDidUpdateCommandRecords(commandRecordState.records)
        }
    }

    var commandRecords: [TerminalCommandRecord] { commandRecordState.records }
    var commandOutputColumns: Int? { gridGeometry.columns }

    func commandRegion(at location: TerminalCommandOutputLocation) -> TerminalCommandRegion? {
        guard commandRecordState.owns(location), let handle else { return nil }
        var region = ZshellCommandRegion()
        guard zshell_alacritty_command_region(handle, location.blockID, &region) else { return nil }
        return .init(
            promptStart: .init(row: region.prompt.row, column: region.prompt.column),
            inputStart: .init(row: region.input.row, column: region.input.column),
            outputStart: .init(row: region.output.row, column: region.output.column),
            outputEnd: .init(row: region.end.row, column: region.end.column))
    }

    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart) -> String? {
        guard commandRecordState.owns(location), let handle,
            let text = zshell_alacritty_command_text(handle, location.blockID, part.nativeValue)
        else { return nil }
        defer { zshell_alacritty_string_free(text) }
        return String(cString: text)
    }

    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart, maxBytes: Int) -> String? {
        guard maxBytes > 0, maxBytes < .max, commandRecordState.owns(location), let handle,
            let text = zshell_alacritty_command_text(handle, location.blockID, part.nativeValue)
        else { return nil }
        defer { zshell_alacritty_string_free(text) }
        let count = strnlen(text, maxBytes + 1)
        guard count <= maxBytes else { return nil }
        return String(decoding: UnsafeRawBufferPointer(start: text, count: count), as: UTF8.self)
    }

    @discardableResult
    func revealCommand(at location: TerminalCommandOutputLocation) -> Bool {
        events?.terminalWillChangeViewport()
        guard commandRecordState.owns(location), let handle,
            zshell_alacritty_command_reveal(handle, location.blockID, false)
        else { return false }
        scheduleRender(force: true)
        reportScroll()
        return true
    }

    @discardableResult
    func selectCommand(at location: TerminalCommandOutputLocation) -> Bool {
        events?.terminalWillChangeViewport()
        guard commandRecordState.owns(location), let handle,
            zshell_alacritty_command_reveal(handle, location.blockID, true)
        else { return false }
        scheduleRender(force: true)
        reportScroll()
        return true
    }

    func commandLocation(for event: NSEvent?) -> TerminalCommandOutputLocation? {
        guard let event else { return commandRecords.last?.outputLocation }
        guard let handle else { return nil }
        let point = gridPoint(for: event)
        let id = zshell_alacritty_command_at(handle, Int32(clamping: point.line), UInt32(clamping: point.column))
        return id == 0 ? nil : .init(surfaceID: commandRecordState.surfaceID, blockID: id)
    }

    func handleEvent(kind: UInt32, payload: Data) {
        if events == nil,
            kind == ZSHELL_EVENT_TITLE
                || kind == ZSHELL_EVENT_BELL
                || kind == ZSHELL_EVENT_EXIT
                || kind == ZSHELL_EVENT_CLIPBOARD_LOAD
                || kind == ZSHELL_EVENT_WORKING_DIRECTORY
                || kind == ZSHELL_EVENT_NOTIFICATION
                || kind == ZSHELL_EVENT_SHELL_PROMPT_START
                || kind == ZSHELL_EVENT_SHELL_COMMAND_START
                || kind == ZSHELL_EVENT_SHELL_COMMAND_EXECUTING
                || kind == ZSHELL_EVENT_SHELL_COMMAND_FINISHED
                || kind == ZSHELL_EVENT_COMMAND_RECORDS
        {
            if pendingEvents.count < 64 {
                pendingEvents.append((kind, payload))
            }
            return
        }

        switch kind {
        case ZSHELL_EVENT_COMMAND_RECORDS:
            refreshCommandRecords()
        case ZSHELL_EVENT_WAKEUP:
            logContentRevision &+= 1
            refreshCommandRecords()
            updateFocusReport()
            if isPointerInside, isCommandPressed {
                refreshURLHover(modifierFlags: NSEvent.modifierFlags)
            }
            // Output must not restart the host cursor timer. Animated TUIs can
            // wake the PTY many times per second even while the user is idle.
            // Output can move the logical input cursor while an IME keeps the
            // candidate window open without sending another key event.
            if hasMarkedText() {
                inputContext?.invalidateCharacterCoordinates()
            }
            if isSurfaceVisible, !renderingAsleep {
                scheduleOutputFrame()
                reportScroll()
            }
        case ZSHELL_EVENT_TITLE:
            let title = String(decoding: payload, as: UTF8.self)
            if !title.isEmpty { events?.terminalDidChangeTitle(title) }
        case ZSHELL_EVENT_BELL:
            events?.terminalDidRingBell()
        case ZSHELL_EVENT_EXIT:
            if let handle { zshell_alacritty_mark_exited(handle) }
            events?.terminalDidClose(processAlive: false)
        case ZSHELL_EVENT_CLIPBOARD_STORE:
            // OSC 52 copy. Reads are refused in the bridge, so this is the
            // only clipboard traffic a program can generate.
            let text = String(decoding: payload, as: UTF8.self)
            guard !text.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        case ZSHELL_EVENT_CLIPBOARD_LOAD:
            guard payload.count == MemoryLayout<UInt64>.size else { return }
            var requestID: UInt64 = 0
            _ = withUnsafeMutableBytes(of: &requestID) { bytes in
                payload.copyBytes(to: bytes)
            }
            requestID = UInt64(littleEndian: requestID)
            let contents = Self.pasteboardString(from: .general) ?? ""
            events?.terminalDidRequestClipboardConfirmation(
                TerminalClipboardRequest(kind: .programRead, contents: contents) {
                    [weak self] approved in
                    self?.resolveClipboard(
                        requestID: requestID,
                        contents: contents,
                        approved: approved
                    )
                }
            )
        case ZSHELL_EVENT_WORKING_DIRECTORY:
            let path = String(decoding: payload, as: UTF8.self)
            guard !path.isEmpty else { return }
            usesOSCWorkingDirectory = true
            directoryTimer?.invalidate()
            directoryTimer = nil
            guard path != lastReportedDirectory else { return }
            lastReportedDirectory = path
            events?.terminalDidChangeWorkingDirectory(path)
        case ZSHELL_EVENT_PROGRESS:
            guard payload.count == 3,
                let state = Self.progressState(rawValue: payload[0])
            else { return }
            let percent = payload[2] == 0 ? nil : Int(payload[1])
            progressBar.applyReport(state: state, percent: percent)
        case ZSHELL_EVENT_NOTIFICATION:
            let fields = payload.split(separator: 0, maxSplits: 1, omittingEmptySubsequences: false)
            guard fields.count == 2 else { return }
            let title = String(decoding: fields[0], as: UTF8.self)
            let body = String(decoding: fields[1], as: UTF8.self)
            guard !title.isEmpty || !body.isEmpty else { return }
            events?.terminalDidRequestDesktopNotification(title: title, body: body)
        case ZSHELL_EVENT_SHELL_PROMPT_START:
            isShellInputActive = false
            pendingPromptCaret = nil
            promptInputRow = nil
            activePromptSelection = nil
            if let handle { zshell_alacritty_selection_clear(handle) }
            events?.terminalDidReportShellIntegration(.promptStart)
        case ZSHELL_EVENT_SHELL_COMMAND_START:
            isShellInputActive = true
            pendingPromptCaret = nil
            recordPromptInputRow()
            activePromptSelection = nil
            if let handle { zshell_alacritty_selection_clear(handle) }
            events?.terminalDidReportShellIntegration(.commandStart)
        case ZSHELL_EVENT_SHELL_COMMAND_EXECUTING:
            isShellInputActive = false
            events?.terminalDidReportShellIntegration(.commandExecuting)
        case ZSHELL_EVENT_SHELL_COMMAND_FINISHED:
            isShellInputActive = false
            guard payload.count == MemoryLayout<Int32>.size else { return }
            var rawExitCode: Int32 = -1
            _ = withUnsafeMutableBytes(of: &rawExitCode) { bytes in
                payload.copyBytes(to: bytes)
            }
            let exitCode = Int32(littleEndian: rawExitCode)
            events?.terminalDidReportShellIntegration(
                .commandFinished(
                    exitCode: exitCode < 0 ? nil : Int(exitCode),
                    durationNanos: nil
                )
            )
        case ZSHELL_EVENT_MOUSE_SHAPE:
            let name = String(decoding: payload, as: UTF8.self)
            guard let cursor = Self.cursor(mouseShape: name), cursor !== mouseShapeCursor
            else { return }
            mouseShapeCursor = cursor
            // The pointer is usually already over the pane when a program
            // changes shape, so apply it now rather than on the next move —
            // unless a cmd-hovered link is showing the pointing hand.
            if isPointerInside, hoveredURL == nil {
                cursor.set()
            }
        default:
            break
        }
    }

    private static func progressState(rawValue: UInt8) -> TerminalProgressState? {
        switch rawValue {
        case 0: .remove
        case 1: .set
        case 2: .error
        case 3: .indeterminate
        case 4: .pause
        default: nil
        }
    }

    /// Closest AppKit cursor for an OSC 22 pointer-shape name — the same CSS
    /// cursor keywords and fallbacks as Zshell's Ghostty panes, where macOS has
    /// no public cursor for a handful of shapes (help, progress/wait, the
    /// diagonal resizes). Unknown names are nil so they leave the pointer
    /// alone instead of quietly becoming an arrow.
    private static func cursor(mouseShape name: String) -> NSCursor? {
        switch name {
        case "text": .iBeam
        case "vertical-text": .iBeamCursorForVerticalLayout
        case "pointer": .pointingHand
        case "context-menu": .contextualMenu
        case "cell", "crosshair": .crosshair
        case "alias": .dragLink
        case "copy": .dragCopy
        case "no-drop", "not-allowed": .operationNotAllowed
        case "grab", "all-scroll": .openHand
        case "grabbing", "move": .closedHand
        case "col-resize", "e-resize", "w-resize", "ew-resize": .resizeLeftRight
        case "row-resize", "n-resize", "s-resize", "ns-resize": .resizeUpDown
        case "default", "help", "progress", "wait",
            "ne-resize", "nw-resize", "se-resize", "sw-resize",
            "nesw-resize", "nwse-resize", "zoom-in", "zoom-out":
            .arrow
        default: nil
        }
    }

    private func flushPendingEvents() {
        guard events != nil, !pendingEvents.isEmpty else { return }
        let queued = pendingEvents
        pendingEvents.removeAll(keepingCapacity: true)
        for event in queued {
            handleEvent(kind: event.kind, payload: event.payload)
        }
    }

    private func resolveClipboard(
        requestID: UInt64, contents: String, approved: Bool
    ) {
        guard let handle else { return }
        let bytes = Array(contents.utf8)
        bytes.withUnsafeBufferPointer { pointer in
            zshell_alacritty_resolve_clipboard(
                handle, requestID, pointer.baseAddress, pointer.count, approved
            )
        }
    }

    // MARK: - TerminalBackendSurface

    @discardableResult
    func sendText(_ text: String) -> Bool {
        write(Array(text.utf8))
    }

    @discardableResult
    func sendPaste(_ text: String) -> Bool {
        write(AlacrittyKeyMap.paste(text, mode: terminalMode))
    }

    func receiveBroadcastKeyDown(_ event: NSEvent) {
        guard !isReadOnly,
            let bytes = AlacrittyKeyMap.bytes(
                for: event,
                mode: terminalMode,
                optionAsAlt: AppSettings.shared.macosOptionAsAlt,
                shiftEnterNewline: AppSettings.shared.shiftEnterNewline
            )
        else { return }
        _ = write(bytes)
    }

    func receiveBroadcastText(_ text: String) {
        guard !isReadOnly, !text.isEmpty else { return }
        if sendText(text) { scheduleRender(force: true) }
    }

    func receiveBroadcastPaste(_ text: String) {
        guard !isReadOnly, !text.isEmpty else { return }
        if sendPaste(text) { scheduleRender(force: true) }
    }

    @discardableResult
    func sendEnter() -> Bool {
        write([0x0d])
    }

    @discardableResult
    func sendPromptQueueEnter() -> Bool {
        write(Array("\u{1b}[27;9;13~".utf8))
    }

    func sendApplicationScroll(lines: Int) -> Bool {
        guard !isReadOnly, lines != 0 else { return false }
        let mode = terminalMode
        if mode.contains(.mouseReporting) {
            let code = lines > 0 ? 64 : 65
            let column = max(gridGeometry.columns / 2, 0)
            let row = max(gridGeometry.rows / 2, 0)
            for _ in 0 ..< min(abs(lines), 50) {
                sendMouse(
                    code: code,
                    column: column,
                    row: row,
                    modifiers: 0,
                    released: false
                )
            }
            return true
        }
        if mode.contains(.alternateScreen), mode.contains(.alternateScroll) {
            let sequence = AlacrittyKeyMap.cursor(up: lines > 0, mode: mode)
            for _ in 0 ..< min(abs(lines), 50) { writeControl(sequence) }
            return true
        }
        return false
    }

    func clearScreen() {
        logContentRevision &+= 1
        guard let handle else { return }
        zshell_alacritty_clear(handle)
        if findState.isActive {
            findState.clearCounts()
            events?.terminalDidUpdateFindTotal(0)
            events?.terminalDidUpdateFindSelected(nil)
        }
        refreshCommandRecords()
        // Ask the foreground shell to repaint its prompt at the top.
        write([0x0c])
        scheduleRender(force: true)
    }

    func scroll(toFraction fraction: Double) {
        events?.terminalWillChangeViewport()
        guard let handle else { return }
        let history = zshell_alacritty_scroll_metrics(handle).history_lines
        // The scrollbar runs oldest-to-newest; display offset runs the other way.
        let fromTop = Int((Double(history) * fraction).rounded())
        zshell_alacritty_scroll_to_offset(handle, history - min(fromTop, history))
        scheduleRender(force: true)
        reportScroll()
    }

    var hasSelection: Bool {
        guard let handle else { return false }
        return zshell_alacritty_has_selection(handle)
    }

    var hasEffectiveTerminalFocus: Bool {
        window?.isKeyWindow == true && window?.firstResponder === self
    }

    // MARK: - Find

    func beginFind(_ needle: String) {
        events?.terminalWillChangeViewport()
        findState.begin(needle: needle, handle: handle, events: events)
        scheduleRender(force: true)
    }

    func endFind() {
        findState.end(handle: handle)
        scheduleRender(force: true)
    }

    func stepFind(forward: Bool) {
        events?.terminalWillChangeViewport()
        findState.step(forward: forward, handle: handle, events: events)
        scheduleRender(force: true)
        reportScroll()
    }

    func findSelection() {
        guard let handle, zshell_alacritty_has_selection(handle),
            let needle = selectedText()
        else { return }
        events?.terminalDidBeginFind(needle: needle)
        beginFind(needle)
    }

    func revealLogMatch(needle: String, occurrence: Int, total: Int) -> Bool? {
        events?.terminalWillChangeViewport()
        guard let handle else { return false }
        let revealed = needle.withCString {
            zshell_alacritty_reveal_log_match(handle, $0, occurrence, total)
        }
        if revealed { scheduleRender(force: true); reportScroll() }
        return revealed
    }

    func historyTail(maxLines: Int) -> (text: String, truncated: Bool)? {
        var truncated = false
        guard maxLines > 0, let handle,
            let text = zshell_alacritty_history_tail(handle, maxLines, &truncated)
        else { return nil }
        defer { zshell_alacritty_string_free(text) }
        return (String(cString: text), truncated)
    }

    func exportScreenFile() -> String? {
        exportFile(scrollbackOnly: false)
    }

    func exportScrollbackFile() -> String? {
        exportFile(scrollbackOnly: true)
    }

    /// Reads only the already-materialized viewport snapshot. This is bounded
    /// by rows × columns and avoids serializing the 10,000-line scrollback for
    /// status observation or a CLI read.
    func readVisibleText(maxLines: Int, maxColumns: Int) -> String? {
        guard let handle else { return nil }
        var snapshot = ZshellSnapshot()
        zshell_alacritty_snapshot(handle, &snapshot)
        guard snapshot.columns > 0, snapshot.rows > 0,
            let cells = snapshot.cells
        else { return "" }

        let boundedRows = min(snapshot.rows, max(maxLines, 1))
        let boundedColumns = min(snapshot.columns, max(maxColumns, 1))
        let firstRow = snapshot.rows - boundedRows
        var lines: [String] = []
        lines.reserveCapacity(boundedRows)
        for row in firstRow ..< snapshot.rows {
            var line = viewportRowText(row, columns: boundedColumns, snapshot: snapshot, cells: cells)
            while line.last == " " || line.last == "\t" { line.removeLast() }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    func readVisibleSnapshot() -> TerminalViewportSnapshot? {
        guard let handle else { return nil }
        var snapshot = ZshellSnapshot()
        zshell_alacritty_snapshot(handle, &snapshot)
        guard snapshot.columns > 0, snapshot.rows > 0,
            snapshot.columns <= TerminalViewportSnapshot.maximumCells / snapshot.rows,
            let cells = snapshot.cells
        else { return nil }
        var rows: [TerminalViewportRow] = []
        for row in 0 ..< snapshot.rows {
            var copied: [TerminalViewportCell] = []
            for column in 0 ..< snapshot.columns {
                let cell = cells[row * snapshot.columns + column]
                if cell.flags & UInt16(ZSHELL_CELL_WIDE_SPACER) != 0 { continue }
                let width = cell.flags & UInt16(ZSHELL_CELL_WIDE) != 0 ? 2 : 1
                let text = viewportRowText(
                    row, columns: column + 1, snapshot: snapshot,
                    cells: cells, firstColumn: column)
                copied.append(.init(text: text, column: column, width: width))
            }
            let wraps = cells[(row + 1) * snapshot.columns - 1].flags & UInt16(ZSHELL_CELL_WRAPPED) != 0
            rows.append(TerminalViewportRow(cells: copied, wraps: wraps))
        }
        return TerminalViewportSnapshot(
            rows: rows, columns: snapshot.columns, origin: Self.padding,
            cellSize: CGSize(width: metrics.cellWidth, height: metrics.cellHeight))
    }

    private func viewportRowText(
        _ row: Int, columns: Int, snapshot: ZshellSnapshot, cells: UnsafePointer<ZshellCell>, firstColumn: Int = 0
    ) -> String {
        var line = ""
        line.reserveCapacity(columns)
        for column in firstColumn ..< columns {
            let cell = cells[row * snapshot.columns + column]
            if cell.flags & UInt16(ZSHELL_CELL_WIDE_SPACER) != 0 { continue }
            if cell.flags & UInt16(ZSHELL_CELL_HIDDEN) != 0 {
                line.append(" ")
                continue
            }
            if cell.text_len > 0, let text = snapshot.text {
                let offset = Int(cell.text_offset)
                let length = Int(cell.text_len)
                guard offset + length <= snapshot.text_len else { continue }
                line += String(
                    decoding: UnsafeBufferPointer(start: text.advanced(by: offset), count: length),
                    as: UTF8.self
                )
            } else if let scalar = UnicodeScalar(cell.ch) {
                line.unicodeScalars.append(scalar)
            }
        }
        return line
    }

    /// Writes the bridge's styled VT stream to its own directory under the
    /// temporary directory, which is the contract `TerminalHistorySerializer`
    /// validates before it reads.
    private func exportFile(scrollbackOnly: Bool) -> String? {
        guard let handle else { return nil }
        var needed = zshell_alacritty_buffer_text(handle, scrollbackOnly, nil, 0)
        guard needed > 0 else { return nil }
        var buffer: [UInt8] = []
        var written = 0
        // The PTY may grow the grid between the size query and the copy.
        for _ in 0 ..< 3 {
            buffer = [UInt8](repeating: 0, count: needed)
            written = buffer.withUnsafeMutableBufferPointer { pointer in
                zshell_alacritty_buffer_text(handle, scrollbackOnly, pointer.baseAddress, needed)
            }
            guard written > 0 else { return nil }
            if written <= buffer.count { break }
            needed = written
        }
        guard written <= buffer.count else { return nil }

        let manager = FileManager.default
        let directory = manager.temporaryDirectory
            .appendingPathComponent("zshell-export-\(UUID().uuidString)", isDirectory: true)
        do {
            try manager.createDirectory(
                at: directory, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
            let file = directory.appendingPathComponent("screen.vt")
            try Data(buffer[..<written]).write(to: file, options: .atomic)
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            return file.path
        } catch {
            try? manager.removeItem(at: directory)
            return nil
        }
    }

    // MARK: - Input

    @discardableResult
    private func write(_ bytes: [UInt8]) -> Bool {
        guard !isReadOnly, let handle else { return false }
        guard !bytes.isEmpty else { return true }
        events?.terminalDidReceiveInput()
        bytes.withUnsafeBufferPointer { pointer in
            zshell_alacritty_write(handle, pointer.baseAddress, pointer.count)
        }
        // Rust snaps display_offset to the live prompt on write; keep host
        // scroll state in sync even while the surface is parked.
        reportScroll()
        resetCursorBlink()
        return true
    }

    private func activatePendingPromptSelection(for event: NSEvent? = nil) {
        guard pendingPromptSelectionActivation else { return }
        if let event, event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
            event.charactersIgnoringModifiers?.lowercased() == "c"
        {
            return
        }
        if let event,
            !event.modifierFlags.intersection([.command, .control, .option]).isEmpty
                || [115, 116, 119, 121, 123, 124, 125, 126].contains(Int(event.keyCode))
        {
            pendingPromptSelectionActivation = false
            if events?.terminalPromptSelectionIsReady == true { sendText("\u{1b}[27;2;27~") }
            return
        }
        pendingPromptSelectionActivation = false
        if events?.terminalPromptSelectionIsReady == true { sendText("\u{1e}") }
    }

    private func writeControl(_ bytes: [UInt8]) {
        guard let handle, !bytes.isEmpty else { return }
        bytes.withUnsafeBufferPointer { pointer in
            zshell_alacritty_write_control(handle, pointer.baseAddress, pointer.count)
        }
    }

    private var terminalMode: AlacrittyTerminalMode {
        guard let handle else { return [] }
        return AlacrittyTerminalMode(rawValue: zshell_alacritty_mode(handle))
    }

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            SecureKeyboardEntryController.shared.terminalDidBecomeFocused()
            onBecomeFirstResponder?()
            GlobalTerminalOverlay.shared.scheduleHotkeyRegistrationRefresh()
            updateActiveTimers()
            scheduleRender(force: true)
            updateFocusReport()
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            SecureKeyboardEntryController.shared.terminalDidResignFocus(self)
            events?.terminalDidResignFocus()
            if inputSelectionMouseEvent != nil {
                suppressPointerEventsUntilMouseDown = true
                selectionAnchor = nil
                selectionWasDragged = false
                inputSelectionAnchor = nil
                inputSelectionMouseEvent = nil
            }
            aiInputEditor.cancel()
            pendingPromptSelectionActivation = false
            stopSelectionAutoscroll()
            GlobalTerminalOverlay.shared.scheduleHotkeyRegistrationRefresh()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.updateActiveTimers()
                self.updateFocusReport()
                if self.isSurfaceVisible {
                    self.scheduleRender(force: true)
                }
            }
        }
        return resigned
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        stopSelectionAutoscroll()
        if newWindow == nil, let window, window.firstResponder === self {
            window.makeFirstResponder(nil)
        }
        super.viewWillMove(toWindow: newWindow)
        DispatchQueue.main.async { [weak self] in
            self?.events?.terminalPresentationDidChange()
            self?.updateBackingLayerActivity()
            self?.updateActiveTimers()
            self?.updateFocusReport()
        }
    }

    @objc private func applicationWillResignActive(_ notification: Notification) {
        stopSelectionAutoscroll()
        isCommandPressed = false
        updateHoveredURL(nil)
        // Once the app is inactive, CAMetalLayer may stop vending drawables.
        // Capture the steady inactive cursor while the active drawable pool is
        // still available, then keep that IOSurface behind the other app.
        freezeVisibleFrame(cursorHasFocus: false)
    }

    @objc private func effectiveFocusChanged(_ notification: Notification) {
        if let source = notification.object as? NSWindow, source !== window { return }
        if notification.name == NSWindow.didResignKeyNotification,
            let notificationWindow = notification.object as? NSWindow, notificationWindow === window
        {
            events?.terminalDidResignFocus()
        }
        GlobalTerminalOverlay.shared.scheduleHotkeyRegistrationRefresh()
        // App/window notifications can arrive before AppKit's active and key
        // flags have settled. Render from the final focus state next turn.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.events?.terminalPresentationDidChange()
            self.updateActiveTimers()
            self.updateFocusReport()
            self.updateBackingLayerActivity()
            self.refreshURLHover(modifierFlags: NSEvent.modifierFlags)
            if self.shouldKeepMetalLayerActive {
                self.scheduleRender(force: true)
            }
        }
    }

    private func updateFocusReport() {
        let mode = terminalMode
        guard mode.contains(.focusReporting) else {
            lastReportedFocus = nil
            return
        }
        let focused = hasEffectiveTerminalFocus
        guard focused != lastReportedFocus else { return }
        lastReportedFocus = focused
        writeControl(Array((focused ? "\u{1b}[I" : "\u{1b}[O").utf8))
    }

    override func keyDown(with event: NSEvent) {
        events?.terminalWillChangeViewport()
        if hintMode.consumesKeyDown(event) { return }
        if !isReadOnly {
            events?.terminalDidCancelAgentInterrupt()
            finalizePointerSelectionBeforeInput()
            if !hasMarkedText(),
                aiInputEditor.handleKeyDown(event, replay: { [weak self] in self?.keyDown(with: event) })
            {
                return
            }
            activatePendingPromptSelection(for: event)
        }
        pendingPromptCaret = nil
        clearActivePromptSelection()
        if event.modifierFlags.contains(.command), let handle {
            switch Int(event.keyCode) {
            case 115: // Command-Home
                let history = zshell_alacritty_scroll_metrics(handle).history_lines
                zshell_alacritty_scroll_to_offset(handle, history)
                scheduleRender(force: true)
                reportScroll()
                return
            case 119: // Command-End
                zshell_alacritty_scroll_to_offset(handle, 0)
                scheduleRender(force: true)
                reportScroll()
                return
            case 116, 121: // Command-Page Up / Page Down
                let delta = Int32(max(gridGeometry.rows, 1)) * (event.keyCode == 116 ? 1 : -1)
                zshell_alacritty_scroll(handle, delta)
                scheduleRender(force: true)
                reportScroll()
                return
            default:
                break
            }
        }

        guard !isReadOnly else { return }
        // While an IME is composing, every key belongs to the input context —
        // including arrows, Enter, and Escape that select or cancel.
        if hasMarkedText() {
            _ = inputContext?.handleEvent(event)
            return
        }

        events?.terminalWillSendKey(event)
        // Ctrl / enabled Option-as-Alt / special keys encode as terminal
        // sequences. Text returns nil from the key map so macOS input sources
        // can compose before committed Unicode reaches `insertText`.
        if let bytes = AlacrittyKeyMap.bytes(
            for: event,
            mode: terminalMode,
            optionAsAlt: AppSettings.shared.macosOptionAsAlt,
            shiftEnterNewline: AppSettings.shared.shiftEnterNewline
        ) {
            if write(bytes) {
                TerminalBroadcastController.shared.broadcastKeyDown(event, from: self)
            }
            return
        }

        // First key of a composition, committed Unicode from an input source,
        // or a shortcut Zshell's menus own.
        if inputContext?.handleEvent(event) == true {
            return
        }
        interpretKeyEvents([event])
    }

    override func keyUp(with event: NSEvent) {
        if hintMode.handleKeyUp(event) { return }
        guard !isReadOnly else { return }
        super.keyUp(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        isContextualLeftClick = event.modifierFlags.contains(.control)
        if isContextualLeftClick {
            focusForInteraction()
            TerminalContextMenu.show(for: self, event: event, linkTarget: linkTarget(for: event))
            return
        }
        aiInputEditor.beginPointer(at: nil, in: nil)
        stopSelectionAutoscroll()
        focusForInteraction()
        clearActivePromptSelection()
        // Cleared up front: the URL and mouse-reporting paths below return
        // without starting a selection, and a stale anchor would let the next
        // mouse-up move the cursor for a click that never selected anything.
        inputSelectionAnchor = nil
        inputSelectionMouseEvent = nil
        suppressPointerEventsUntilMouseDown = false
        pendingPromptSelectionActivation = false
        guard let handle else { return }
        if event.modifierFlags.contains(.command),
            let hit = url(at: gridPoint(for: event))
        {
            events?.terminalDidRequestOpenURL(hit.value)
            return
        }
        let aiContext =
            event.clickCount == 1 && event.modifierFlags.intersection([.command, .option, .control]).isEmpty
            ? aiInputContext(for: event) : nil
        if shouldReportMouse(event), aiContext?.caret == nil {
            reportingMouseButton = true
            sendMouse(code: 0, event: event, released: false)
            return
        }
        let point = gridPoint(for: event)
        aiInputEditor.beginPointer(at: aiContext?.caret, in: aiContext?.snapshot)
        let kind: UInt32 =
            switch event.clickCount {
            case 2: 1 // word
            case 3: 2 // line
            default: 0
            }
        selectionWasDragged = false
        inputSelectionAnchor = promptSelectionAnchor(for: point, clickCount: event.clickCount)
        if inputSelectionAnchor != nil || aiContext?.caret != nil { inputSelectionMouseEvent = event }
        if inputSelectionAnchor != nil, moveCursorToClick(point) {
            // Establish the ZLE mark before the visual selection starts. The
            // visual selection remains owned by Alacritty and is restored after
            // the endpoint is positioned on mouse-up.
            sendText("\u{1f}")
        }
        selectionAnchor = (point.line, point.column)
        zshell_alacritty_selection_start(
            handle, Int32(point.line), point.column, kind, point.rightHalf
        )
        scheduleRender(force: true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard !isContextualLeftClick else { return }
        guard !suppressPointerEventsUntilMouseDown else { return }
        if reportingMouseButton {
            if terminalMode.contains(.mouseDrag) || terminalMode.contains(.mouseMotion) {
                sendMouse(code: 32, event: event, released: false)
            }
            return
        }
        guard let handle, selectionAnchor != nil else { return }
        selectionWasDragged = true
        let location = convert(event.locationInWindow, from: nil)
        updateSelection(at: location, handle: handle)
        if inputSelectionMouseEvent != nil { inputSelectionMouseEvent = event }
        scheduleRender(force: true)
        updateSelectionAutoscroll(at: location)
    }

    override func mouseUp(with event: NSEvent) {
        if isContextualLeftClick {
            isContextualLeftClick = false
            return
        }
        guard !suppressPointerEventsUntilMouseDown else { return }
        finishPointerSelection(with: event, copyOnSelect: true)
    }

    private func finishPointerSelection(with event: NSEvent, copyOnSelect: Bool) {
        stopSelectionAutoscroll()
        if reportingMouseButton {
            reportingMouseButton = false
            sendMouse(code: 0, event: event, released: true)
            return
        }
        let dragged = selectionWasDragged
        let endpoint = gridPoint(for: event)
        let aiContext = aiInputContext(for: event, clampingDrag: dragged)
        aiInputEditor.endPointer(at: aiContext?.caret, in: aiContext?.snapshot, dragged: dragged)
        if let inputSelectionAnchor, selectionWasDragged {
            if moveCursorToClick(endpoint, restoring: inputSelectionAnchor) {
                activePromptSelection = (inputSelectionAnchor, PromptCaret(endpoint))
                sendText("\u{1e}")
                pendingPromptSelectionActivation = true
            }
        } else if inputSelectionAnchor != nil, selectionAnchor != nil, !selectionWasDragged,
            events?.terminalPromptSelectionIsReady == true
        {
            moveCursorToClick(endpoint)
            writeControl(Array("\u{1b}[27;2;27~".utf8))
        }
        selectionAnchor = nil
        selectionWasDragged = false
        inputSelectionAnchor = nil
        inputSelectionMouseEvent = nil
        if copyOnSelect, dragged, AppSettings.shared.copyOnSelect {
            copy(nil)
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let trackingArea = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(trackingArea)
        self.trackingArea = trackingArea
    }

    override func mouseEntered(with event: NSEvent) {
        isPointerInside = true
        startModifierMonitor()
        updateURLHover(
            at: convert(event.locationInWindow, from: nil),
            modifierFlags: event.modifierFlags
        )
    }

    override func mouseMoved(with event: NSEvent) {
        isPointerInside = true
        startModifierMonitor()
        updateURLHover(
            at: convert(event.locationInWindow, from: nil),
            modifierFlags: event.modifierFlags
        )
        if terminalMode.contains(.mouseMotion), shouldReportMouse(event) {
            sendMouse(code: 35, event: event, released: false)
        }
    }

    override func mouseExited(with event: NSEvent) {
        isPointerInside = false
        isCommandPressed = false
        stopModifierMonitor()
        updateHoveredURL(nil)
        // SwiftUI chrome does not necessarily install a cursor rect, so clear
        // the terminal's explicitly-set text cursor when leaving the surface.
        NSCursor.arrow.set()
    }

    private func startModifierMonitor() {
        guard modifierMonitor == nil else { return }
        modifierMonitor = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged) {
            [weak self] event in
            MainActor.assumeIsolated {
                self?.refreshURLHover(modifierFlags: event.modifierFlags)
            }
            return event
        }
    }

    private func stopModifierMonitor() {
        guard let modifierMonitor else { return }
        NSEvent.removeMonitor(modifierMonitor)
        self.modifierMonitor = nil
    }

    private func refreshURLHover(modifierFlags: NSEvent.ModifierFlags) {
        guard let window, window.isKeyWindow, isSurfaceVisible else {
            isCommandPressed = false
            updateHoveredURL(nil)
            return
        }
        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        isPointerInside = bounds.contains(local)
        guard isPointerInside else {
            isCommandPressed = false
            stopModifierMonitor()
            updateHoveredURL(nil)
            return
        }
        startModifierMonitor()
        updateURLHover(at: local, modifierFlags: modifierFlags)
    }

    private func updateURLHover(
        at localPoint: NSPoint,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        isCommandPressed = modifierFlags.contains(.command)
        guard isCommandPressed else {
            updateHoveredURL(nil)
            mouseShapeCursor.set()
            return
        }

        let hit = url(at: gridPoint(at: localPoint))
        updateHoveredURL(hit)
        (hit == nil ? mouseShapeCursor : NSCursor.pointingHand).set()
    }

    private func updateHoveredURL(_ hit: URLHit?) {
        guard hit != hoveredURL else { return }
        hoveredURL = hit
        scheduleRender(force: true)
    }

    /// Output, scrollback, and resizes can move text without moving the
    /// pointer. Revalidate before a frame so a cached underline never remains
    /// attached to cells that are no longer the hovered URL.
    private func revalidateURLHoverForRender() {
        guard isPointerInside,
            isCommandPressed,
            NSApp.isActive,
            let window,
            window.isKeyWindow
        else {
            if hoveredURL != nil {
                hoveredURL = nil
                needsUnconditionalRedraw = true
            }
            return
        }

        let local = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        guard bounds.contains(local) else {
            isPointerInside = false
            isCommandPressed = false
            if hoveredURL != nil {
                hoveredURL = nil
                needsUnconditionalRedraw = true
            }
            return
        }

        let hit = url(at: gridPoint(at: local))
        if hit != hoveredURL {
            hoveredURL = hit
            needsUnconditionalRedraw = true
        }
        (hit == nil ? mouseShapeCursor : NSCursor.pointingHand).set()
    }

    override func scrollWheel(with event: NSEvent) {
        events?.terminalWillChangeViewport()
        guard let handle else { return }
        let mode = terminalMode
        let applicationScroll =
            !isReadOnly
            && (mode.contains(.mouseReporting)
                || (mode.contains(.alternateScreen) && mode.contains(.alternateScroll)))
        let limit =
            applicationScroll
            ? TerminalScrollSettings.maximumApplicationLines
            : TerminalScrollSettings.maximumScrollbackLines
        let precise = event.hasPreciseScrollingDeltas
        let settings = AppSettings.shared
        let multiplier = precise ? settings.trackpadScrollMultiplier : settings.mouseScrollMultiplier
        let deltaY = precise ? event.scrollingDeltaY / metrics.cellHeight : event.scrollingDeltaY
        let deltaX = precise ? event.scrollingDeltaX / metrics.cellWidth : event.scrollingDeltaX
        let lines: Int
        let columns: Int
        if precise {
            lines = trackpadScrollY.consume(deltaY, multiplier: multiplier, limit: limit)
            columns = trackpadScrollX.consume(deltaX, multiplier: multiplier, limit: limit)
        } else {
            lines = wheelScrollY.consume(deltaY, multiplier: multiplier, limit: limit)
            columns = wheelScrollX.consume(deltaX, multiplier: multiplier, limit: limit)
        }

        if !isReadOnly, mode.contains(.mouseReporting) {
            for _ in 0 ..< abs(lines) {
                sendMouse(code: lines > 0 ? 64 : 65, event: event, released: false)
            }
            for _ in 0 ..< abs(columns) {
                sendMouse(code: columns > 0 ? 66 : 67, event: event, released: false)
            }
            return
        }
        guard lines != 0 else { return }
        if !isReadOnly, mode.contains(.alternateScreen), mode.contains(.alternateScroll) {
            let sequence = AlacrittyKeyMap.cursor(up: lines > 0, mode: mode)
            for _ in 0 ..< abs(lines) {
                writeControl(sequence)
            }
            return
        }

        zshell_alacritty_scroll(handle, Int32(lines))
        scheduleRender(force: true)
        reportScroll()
    }

    private func updateSelectionAutoscroll(at location: NSPoint) {
        guard selectionAutoscrollDelta(at: location) != 0 else {
            stopSelectionAutoscroll()
            return
        }
        guard selectionAutoscrollTimer == nil else { return }

        // Common modes keep the timer firing while AppKit tracks a mouse drag.
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.autoscrollSelection() }
        }
        RunLoop.main.add(timer, forMode: .common)
        selectionAutoscrollTimer = timer
    }

    private func selectionAutoscrollDelta(at location: NSPoint) -> Int32 {
        switch TerminalSelectionAutoscrollDirection(locationY: location.y, bounds: bounds) {
        case .towardTop: 1
        case .towardBottom: -1
        case nil: 0
        }
    }

    private func autoscrollSelection() {
        guard let handle,
            selectionAnchor != nil,
            selectionWasDragged,
            !reportingMouseButton,
            isSurfaceVisible,
            let window,
            window.isKeyWindow,
            window.firstResponder === self
        else {
            stopSelectionAutoscroll()
            return
        }
        let location = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        let delta = selectionAutoscrollDelta(at: location)
        guard delta != 0 else {
            stopSelectionAutoscroll()
            return
        }
        zshell_alacritty_scroll(handle, delta)
        events?.terminalWillChangeViewport()
        updateSelection(at: location, handle: handle)
        scheduleRender(force: true)
        reportScroll()
    }

    private func stopSelectionAutoscroll() {
        selectionAutoscrollTimer?.invalidate()
        selectionAutoscrollTimer = nil
    }

    private func updateSelection(at location: NSPoint, handle: OpaquePointer) {
        let point = gridPoint(at: location)
        zshell_alacritty_selection_update(
            handle, Int32(point.line), point.column, point.rightHalf
        )
    }

    private func gridPoint(for event: NSEvent) -> (line: Int, column: Int, rightHalf: Bool) {
        gridPoint(at: convert(event.locationInWindow, from: nil))
    }

    private func gridPoint(at local: NSPoint) -> (line: Int, column: Int, rightHalf: Bool) {
        let x = local.x - Self.padding.x
        // The view is unflipped, so row 0 is at the top of the content box.
        let y = bounds.maxY - Self.padding.y - local.y
        let exactColumn = x / metrics.cellWidth
        let column = min(max(Int(exactColumn.rounded(.down)), 0), max(gridGeometry.columns - 1, 0))
        let line = min(max(Int((y / metrics.cellHeight).rounded(.down)), 0), max(gridGeometry.rows - 1, 0))
        return (line, column, exactColumn - CGFloat(column) > 0.5)
    }

    /// A click in the active primary-screen prompt is equivalent to the needed
    /// horizontal cursor keys. Deferring this to mouse-up keeps drag, double,
    /// and triple click selection untouched, while a mouse-reporting TUI still
    /// receives its original button protocol.
    ///
    /// Only `forward-char`/`backward-char` are sent, one per buffer character
    /// between the cursor and the click. Absolute keys cannot do this job:
    /// `beginning-of-line` goes to the start of the whole buffer rather than the
    /// clicked row, and `up-line-or-history` recalls history once it runs out of
    /// buffer lines. ZLE clamps both horizontal keys at the ends of the buffer,
    /// so a click beside the edited text lands on the nearest end of it.
    /// `drag`, when given, is the selection this borrowed the grid from.
    @discardableResult
    private func moveCursorToClick(
        _ point: (line: Int, column: Int, rightHalf: Bool),
        restoring drag: PromptCaret? = nil
    ) -> Bool {
        guard canMoveCursorToClick(point), let handle else { return false }

        var snapshot = ZshellSnapshot()
        zshell_alacritty_snapshot(handle, &snapshot)
        let cursor =
            pendingPromptCaret
            ?? PromptCaret(
                (line: snapshot.cursor_line, column: snapshot.cursor_column, rightHalf: false)
            )
        let caret = PromptCaret(point)
        let distance = promptDistance(from: cursor, to: caret, handle: handle, restoring: drag)
        // Landing short would erase the wrong characters, so refuse the click
        // rather than walk a buffer this long one key at a time.
        guard distance <= Self.maxPromptCursorSteps else { return false }
        guard distance > 0 else {
            pendingPromptCaret = caret
            scheduleRender(force: true)
            return true
        }

        let forward = (caret.line, caret.x) > (cursor.line, cursor.x)
        let key = AlacrittyKeyMap.horizontalCursor(right: forward, mode: terminalMode)
        write(Array(repeating: key, count: distance).flatMap { $0 })
        pendingPromptCaret = caret
        scheduleRender(force: true)
        return true
    }

    private func clearActivePromptSelection() {
        guard activePromptSelection != nil else { return }
        activePromptSelection = nil
        if let handle { zshell_alacritty_selection_clear(handle) }
        scheduleRender(force: true)
    }

    /// Buffer characters between two carets, measured by selecting the span and
    /// reading it back. Only the emulator knows which row ends are soft wraps,
    /// which carry no buffer character at all, and which are the newlines
    /// `_zshell_insert_newline` inserted, which cost one cursor key each.
    ///
    /// The grid selection is the instrument, so it is put back on the way out:
    /// a prompt drag stays highlighted, and stays what ⌘C copies.
    private func promptDistance(
        from cursor: PromptCaret,
        to caret: PromptCaret,
        handle: OpaquePointer,
        restoring drag: PromptCaret?
    ) -> Int {
        defer {
            if let drag {
                updateSelection(from: drag, to: caret, handle: handle)
            } else {
                zshell_alacritty_selection_clear(handle)
            }
        }
        let start = (cursor.line, cursor.x) < (caret.line, caret.x) ? cursor : caret
        let end = (cursor.line, cursor.x) < (caret.line, caret.x) ? caret : cursor
        if end.line > start.line, end.column == 0, !end.rightHalf {
            let firstCell = PromptCaret((line: end.line, column: 0, rightHalf: true))
            updateSelection(from: end, to: firstCell, handle: handle)
            let suffix = selectedText() ?? ""
            updateSelection(from: start, to: firstCell, handle: handle)
            let span = selectedText() ?? ""
            guard span.hasSuffix(suffix) else { return Self.maxPromptCursorSteps + 1 }
            return span.dropLast(suffix.count).unicodeScalars.filter { $0.value != 0x0d }.count
        }
        updateSelection(from: cursor, to: caret, handle: handle)
        return selectedText()?.unicodeScalars.reduce(into: 0) { count, scalar in
            if scalar.value != 0x0D { count += 1 }
        } ?? 0
    }

    private func updateSelection(from: PromptCaret, to: PromptCaret, handle: OpaquePointer) {
        zshell_alacritty_selection_start(
            handle, Int32(from.line), from.column, 0, from.rightHalf
        )
        zshell_alacritty_selection_update(
            handle, Int32(to.line), to.column, to.rightHalf
        )
    }

    private func canMoveCursorToClick(
        _ point: (line: Int, column: Int, rightHalf: Bool)
    ) -> Bool {
        let mode = terminalMode
        // Cursor keys are only a cursor move while zsh's line editor is the one
        // reading them. Anything else — a pager, a TUI, a command reading
        // stdin — would receive them as its own input.
        guard !isReadOnly, let handle,
            supportsInputSelection,
            events?.terminalPromptSelectionIsReady == true,
            isShellInputActive,
            !mode.contains(.mouseReporting),
            !mode.contains(.alternateScreen),
            isZshForegroundProcess
        else { return false }

        var snapshot = ZshellSnapshot()
        zshell_alacritty_snapshot(handle, &snapshot)
        guard snapshot.display_offset == 0,
            snapshot.cursor_line >= 0,
            snapshot.cursor_column >= 0,
            point.line >= 0, point.line < gridGeometry.rows
        else { return false }
        // Earlier command output is not part of the edited buffer: measuring a
        // distance through it counts characters ZLE never had, so the cursor
        // keys would clamp at the buffer edge and mark a region over text the
        // user cannot see selected.
        guard let promptInputRow,
            Self.viewportTopRow(snapshot) + UInt64(point.line) >= promptInputRow
        else { return false }
        return true
    }

    /// Absolute index of the row shown at the top of the viewport. Viewport
    /// rows shift as output scrolls; absolute rows do not.
    private static func viewportTopRow(_ snapshot: ZshellSnapshot) -> UInt64 {
        let total = UInt64(snapshot.total_lines)
        let viewport = UInt64(snapshot.screen_lines)
        guard total > viewport else { return 0 }
        return (total - viewport) - min(UInt64(snapshot.display_offset), total - viewport)
    }

    /// The shell reports its input start (OSC 133;B) with the cursor already on
    /// the row the user edits, which pins the top of the prompt block.
    private func recordPromptInputRow() {
        promptInputRow = nil
        guard let handle else { return }
        var snapshot = ZshellSnapshot()
        zshell_alacritty_snapshot(handle, &snapshot)
        guard snapshot.cursor_line >= 0 else { return }
        promptInputRow = Self.viewportTopRow(snapshot) + UInt64(snapshot.cursor_line)
    }

    private func promptSelectionAnchor(
        for point: (line: Int, column: Int, rightHalf: Bool),
        clickCount: Int
    ) -> PromptCaret? {
        guard clickCount == 1, canMoveCursorToClick(point) else { return nil }
        return PromptCaret(point)
    }

    private var isZshForegroundProcess: Bool {
        guard let foregroundPid else { return false }
        var name = [CChar](repeating: 0, count: 256)
        guard proc_name(foregroundPid, &name, UInt32(name.count)) > 0 else {
            return false
        }
        return String(cString: name) == "zsh"
    }

    private func aiInputContext(for event: NSEvent? = nil, clampingDrag: Bool = false) -> (
        snapshot: TerminalAIInputSnapshot, caret: TerminalAIInputCaret?
    )? {
        // VTE buffers synchronized redraws, so the committed input grid still
        // accepts gestures while the next frame is pending.
        guard !isReadOnly, let handle, !hasMarkedText(),
            hasEffectiveTerminalFocus,
            let foregroundPid, ZshellAgentKind.recognizeBuiltin(processID: foregroundPid) == .claude
        else { return nil }
        var viewport = ZshellSnapshot()
        zshell_alacritty_snapshot(handle, &viewport)
        guard viewport.display_offset == 0, viewport.ime_cursor_line >= 0,
            viewport.ime_cursor_line < viewport.rows,
            viewport.ime_cursor_column >= 2, viewport.ime_cursor_column <= viewport.columns,
            let cells = viewport.cells
        else { return nil }
        let lines = (0 ..< viewport.rows).map {
            viewportRowText($0, columns: viewport.columns, snapshot: viewport, cells: cells)
        }
        let cursorPrefix = viewportRowText(
            viewport.ime_cursor_line, columns: viewport.ime_cursor_column,
            snapshot: viewport, cells: cells
        )
        guard
            let snapshot = TerminalAIInputSnapshot(
                processID: foregroundPid, columns: viewport.columns, lines: lines,
                cursorRow: viewport.ime_cursor_line, cursorPrefix: cursorPrefix
            )
        else { return nil }
        guard let event else { return (snapshot, nil) }
        let point = gridPoint(for: event)
        guard point.line >= 0, point.line < viewport.rows else { return (snapshot, nil) }
        let prefix = viewportRowText(
            point.line,
            columns: min(
                viewport.columns,
                max(
                    clampingDrag ? 2 : 0, point.column + (point.rightHalf ? 1 : 0)
                )),
            snapshot: viewport, cells: cells
        )
        return (snapshot, snapshot.caret(viewportRow: point.line, prefix: prefix))
    }

    private func finalizePointerSelectionBeforeInput() {
        guard selectionWasDragged, let event = inputSelectionMouseEvent else { return }
        // Keep a delayed drag or release from selecting the freshly edited text
        // or replacing the clipboard after a paste.
        suppressPointerEventsUntilMouseDown = true
        finishPointerSelection(with: event, copyOnSelect: false)
    }

    func readSelectedText(maxBytes: Int) -> String? { selectedText(maxBytes: maxBytes) }

    static func readSelectionText(
        maxBytes: Int = .max,
        read: (UnsafeMutablePointer<UInt8>?, Int) -> Int
    ) -> String? {
        guard maxBytes > 0 else { return nil }
        var needed = read(nil, 0)
        // Concurrent PTY output can change the selected span between the size
        // query and the copy. Retry with the newly reported length, capped by
        // maxBytes, and decode only the bytes actually written.
        for _ in 0 ..< 3 {
            guard needed > 0, needed <= maxBytes else { return nil }
            var bytes = [UInt8](repeating: 0, count: needed)
            let written = bytes.withUnsafeMutableBufferPointer { buffer in
                read(buffer.baseAddress, buffer.count)
            }
            guard written > 0 else { return nil }
            if written <= bytes.count {
                return String(decoding: bytes[..<written], as: UTF8.self)
            }
            needed = written
        }
        return nil
    }

    private func selectedText(maxBytes: Int = .max) -> String? {
        guard let handle else { return nil }
        return Self.readSelectionText(maxBytes: maxBytes) { buffer, capacity in
            zshell_alacritty_selection_text(handle, buffer, capacity)
        }
    }

    private func focusForInteraction() {
        if window?.firstResponder === self {
            onBecomeFirstResponder?()
        } else {
            window?.makeFirstResponder(self)
        }
    }

    private func shouldReportMouse(_ event: NSEvent) -> Bool {
        !isReadOnly && terminalMode.contains(.mouseReporting)
            && event.modifierFlags.intersection([.shift, .command]).isEmpty
    }

    private func sendMouse(code: Int, event: NSEvent, released: Bool) {
        let mode = terminalMode
        guard !isReadOnly, mode.contains(.mouseReporting) else { return }
        let point = gridPoint(for: event)
        let modifiers =
            (event.modifierFlags.contains(.shift) ? 4 : 0)
            + (event.modifierFlags.contains(.option) ? 8 : 0)
            + (event.modifierFlags.contains(.control) ? 16 : 0)
        sendMouse(
            code: code,
            column: point.column,
            row: point.line,
            modifiers: modifiers,
            released: released
        )
    }

    private func sendMouse(
        code: Int,
        column: Int,
        row: Int,
        modifiers: Int,
        released: Bool
    ) {
        let mode = terminalMode
        guard !isReadOnly, mode.contains(.mouseReporting) else { return }
        let x = column + 1
        let y = row + 1

        if mode.contains(.sgrMouse) {
            let suffix = released ? "m" : "M"
            writeControl(Array("\u{1b}[<\(code + modifiers);\(x);\(y)\(suffix)".utf8))
            return
        }

        let legacyCode = (released ? 3 : code) + modifiers + 32
        let legacyX = x + 32
        let legacyY = y + 32
        guard legacyCode <= 255, legacyX <= 255, legacyY <= 255 else { return }
        writeControl([
            0x1b, UInt8(ascii: "["), UInt8(ascii: "M"),
            UInt8(legacyCode), UInt8(legacyX), UInt8(legacyY),
        ])
    }

    private func url(
        at point: (line: Int, column: Int, rightHalf: Bool)
    ) -> URLHit? {
        guard let handle else { return nil }
        let needed = zshell_alacritty_url_at(
            handle, Int32(point.line), point.column, nil, nil, 0
        )
        guard needed > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: needed)
        var range = ZshellURLRange()
        let written = buffer.withUnsafeMutableBufferPointer { pointer in
            zshell_alacritty_url_at(
                handle, Int32(point.line), point.column,
                &range, pointer.baseAddress, pointer.count
            )
        }
        guard written > 0, written <= buffer.count else { return nil }
        return URLHit(
            value: String(decoding: buffer[..<written], as: UTF8.self),
            startLine: Int(range.start_line),
            startColumn: Int(range.start_column),
            endLine: Int(range.end_line),
            endColumn: Int(range.end_column)
        )
    }

    // MARK: - Editing commands

    @objc func copy(_ sender: Any?) {
        guard let text = selectedText() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc func paste(_ sender: Any?) {
        guard !isReadOnly else { return }
        finalizePointerSelectionBeforeInput()
        if aiInputEditor.deferWhileBusy({ [weak self] in self?.paste(sender) }) { return }
        if events?.terminalHandleUserPaste(
            NSPasteboard.general,
            paste: { [weak self] text in
                self?.pasteAIInput(text)
            }) == true
        {
            return
        }
        activatePendingPromptSelection()
        pendingPromptCaret = nil
        clearActivePromptSelection()
        let pasteboard = NSPasteboard.general
        guard let text = Self.pasteboardString(from: pasteboard) else {
            // Image-aware TUIs read the native pasteboard after Ctrl-V. The
            // renderer may not display their image protocol, but the paste
            // itself must still reach the app.
            if pasteboard.canReadObject(forClasses: [NSImage.self], options: nil) {
                write([0x16])
            }
            return
        }
        handlePasteText(text)
    }

    /// Flags newlines and raw escape/C1 CSI introducers at the scalar level so
    /// single-line escape payloads and combining-mark sequences cannot bypass
    /// unsafe-paste confirmation.
    static func requiresUnsafePasteConfirmation(for text: String) -> Bool {
        TerminalClipboardRequest.requiresUnsafePasteConfirmation(for: text)
    }

    func handlePasteText(_ text: String) {
        guard !isReadOnly else { return }
        let submitRisk = AppSettings.shared.confirmUnsafePaste && Self.requiresUnsafePasteConfirmation(for: text)
        guard submitRisk else {
            pasteAIInput(text)
            return
        }
        let generation = inputGeneration
        events?.terminalDidRequestClipboardConfirmation(
            TerminalClipboardRequest(kind: .unsafePaste, contents: text) {
                [weak self] approvedText in
                guard let approvedText, !approvedText.isEmpty, let self,
                    !self.isReadOnly, self.inputGeneration == generation
                else { return }
                // Erase at approval time: the prompt selection may have gone
                // stale while the sheet was up, and the helper is a no-op then.
                self.pasteAIInput(approvedText)
            }
        )
    }

    private func pasteAIInput(_ text: String) {
        guard !isReadOnly else { return }
        if !aiInputEditor.replaceSelection(then: { [weak self] in
            guard let self, self.write(AlacrittyKeyMap.paste(text, mode: self.terminalMode)) else { return }
            TerminalBroadcastController.shared.broadcastPaste(text, from: self)
        }) {
            if write(AlacrittyKeyMap.paste(text, mode: terminalMode)) {
                TerminalBroadcastController.shared.broadcastPaste(text, from: self)
            }
        }
    }

    override func selectAll(_ sender: Any?) {
        guard let handle else { return }
        zshell_alacritty_select_all(handle)
        scheduleRender(force: true)
    }

    func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(copy(_:)): hasSelection
        case #selector(paste(_:)):
            !isReadOnly
                && (Self.pasteboardString(from: .general) != nil
                    || NSPasteboard.general.canReadObject(
                        forClasses: [NSImage.self], options: nil
                    ))
        default: true
        }
    }

    // MARK: - Context menu

    /// Mouse-reporting applications own an unmodified right-click. Shift keeps
    /// Zshell's menu reachable for selection, and Command preserves its link and
    /// pane actions.
    override func rightMouseDown(with event: NSEvent) {
        focusForInteraction()
        if !commandRouting.blocksCommands, shouldReportMouse(event) {
            reportingRightMouseButton = true
            sendMouse(code: 2, event: event, released: false)
            return
        }
        reportingRightMouseButton = false
        TerminalContextMenu.handleRightClick(for: self, event: event, linkTarget: linkTarget(for: event))
    }

    override func rightMouseUp(with event: NSEvent) {
        guard reportingRightMouseButton else { return }
        reportingRightMouseButton = false
        sendMouse(code: 2, event: event, released: true)
    }

    override func rightMouseDragged(with event: NSEvent) {
        guard reportingRightMouseButton,
            terminalMode.contains(.mouseDrag) || terminalMode.contains(.mouseMotion)
        else { return }
        sendMouse(code: 34, event: event, released: false)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard
            event.type == .leftMouseDown && event.modifierFlags.contains(.control)
                || commandRouting.blocksCommands || !shouldReportMouse(event)
        else { return nil }
        focusForInteraction()
        return TerminalContextMenu.make(for: self, event: event, linkTarget: linkTarget(for: event))
    }

    @objc func showTerminalContextMenu(_ sender: Any?) {
        focusForInteraction()
        TerminalContextMenu.show(for: self)
    }

    private func linkTarget(for event: NSEvent) -> TerminalLinkTarget? {
        guard event.modifierFlags.contains(.command) else { return nil }
        guard let value = url(at: gridPoint(for: event))?.value else { return nil }
        return events?.terminalLinkTarget(for: value)
    }

    // MARK: - File drops

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        !isReadOnly && events?.terminalAllowsFileDrop != false && fileURLs(sender) != nil ? .copy : []
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        !isReadOnly && events?.terminalAllowsFileDrop != false && fileURLs(sender) != nil ? .copy : []
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard !isReadOnly, let urls = fileURLs(sender), !urls.isEmpty else { return false }
        focusForInteraction()
        if events?.terminalHandleFileDrop(
            urls,
            paste: { [weak self] text in
                guard let self else { return }
                let dropped = text + " "
                if self.sendPaste(dropped) {
                    TerminalBroadcastController.shared.broadcastPaste(dropped, from: self)
                }
            }) == true
        {
            return true
        }
        let text = urls.map { AlacrittyTerminalView.shellToken(for: $0.path) }
            .joined(separator: " ")
        // A drop is semantically a paste, not simulated typing. Image-aware
        // TUIs such as Grok only inspect dropped paths when bracketed paste
        // identifies the complete payload as one event.
        let dropped = text + " "
        if sendPaste(dropped) {
            TerminalBroadcastController.shared.broadcastPaste(dropped, from: self)
            return true
        }
        return false
    }

    private func fileURLs(_ sender: any NSDraggingInfo) -> [URL]? {
        sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]
        ) as? [URL]
    }

    static func shellToken(for path: String) -> String {
        let safe = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-/")
        if !path.isEmpty, path.allSatisfy({ safe.contains($0) }) {
            return path
        }
        return "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func pasteboardString(from pasteboard: NSPasteboard) -> String? {
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            return urls.map { shellToken(for: $0.path) }.joined(separator: " ")
        }
        return pasteboard.string(forType: .string)
    }

    override func isAccessibilityElement() -> Bool { isSurfaceVisible }

    override func isAccessibilityEnabled() -> Bool { isSurfaceVisible }

    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }

    override func accessibilityRoleDescription() -> String? {
        NSAccessibility.Role.description(for: self)
    }

    override func accessibilityLabel() -> String? {
        String(localized: "Terminal")
    }

    override func accessibilityHelp() -> String? {
        isReadOnly ? String(localized: "Read Only") : String(localized: "Type to enter terminal text.")
    }

    override func accessibilityValue() -> Any? { "" }

    override func accessibilityNumberOfCharacters() -> Int { 0 }

    override func accessibilitySelectedText() -> String? { "" }

    override func setAccessibilitySelectedText(_ text: String?) {
        insertAccessibilityText(text)
    }

    override func accessibilitySelectedTextRange() -> NSRange {
        NSRange(location: 0, length: 0)
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        NSRange(location: 0, length: 0)
    }

    override func isAccessibilityFocused() -> Bool {
        hasEffectiveTerminalFocus
    }

    override func setAccessibilityFocused(_ focused: Bool) {
        if !focused, window?.firstResponder === self {
            window?.makeFirstResponder(nil)
        } else if focused, isSurfaceVisible {
            window?.makeFirstResponder(self)
        }
    }

    override func isAccessibilitySelectorAllowed(_ selector: Selector) -> Bool {
        // AXValue replaces a document and must be readable after a write.
        // Advertising it on a terminal makes dictation retry, then paste again.
        if selector == #selector(setAccessibilityValue(_:)) { return false }
        if selector == #selector(setAccessibilitySelectedText(_:)) {
            // Keep the setter discoverable while Zshell is inactive, but never
            // advertise a parked or otherwise unfocused terminal as writable.
            return !isReadOnly && isSurfaceVisible && window?.firstResponder === self
        }
        return super.isAccessibilitySelectorAllowed(selector)
    }

    /// AXSelectedText inserts at the live caret without replacing a document.
    private func insertAccessibilityText(_ value: Any?) {
        guard !isReadOnly, isSurfaceVisible, hasEffectiveTerminalFocus else { return }
        let text = (value as? String) ?? (value as? NSAttributedString)?.string ?? ""
        guard !text.isEmpty else { return }
        finalizePointerSelectionBeforeInput()
        if aiInputEditor.deferWhileBusy({ [weak self] in self?.insertAccessibilityText(text) })
            || aiInputEditor.replaceSelection(then: { [weak self] in self?.sendText(text) })
        {
            return
        }
        activatePendingPromptSelection()
        sendText(text)
    }
}

// MARK: - Text input

/// Enough of `NSTextInputClient` for IME: composition is shown inline at the
/// cursor and only committed text reaches the PTY.
extension AlacrittyTerminalView: NSTextInputClient {
    func insertText(_ string: Any, replacementRange: NSRange) {
        guard !isReadOnly else { return }
        events?.terminalDidCancelAgentInterrupt()
        guard !hintMode.isPresented else { return }
        let text = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        if !text.isEmpty { finalizePointerSelectionBeforeInput() }
        if !text.isEmpty, aiInputEditor.isBusy || aiInputEditor.hasSelection {
            unmarkText()
            if aiInputEditor.deferWhileBusy({ [weak self] in self?.insertText(text, replacementRange: replacementRange) })
                || aiInputEditor.replaceSelection(then: { [weak self] in self?.insertText(text, replacementRange: replacementRange) })
            {
                return
            }
        }
        activatePendingPromptSelection()
        markedText = ""
        preeditChanged = true
        pendingPromptCaret = nil
        clearActivePromptSelection()
        guard !text.isEmpty else { return }
        if write(Array(text.utf8)) {
            TerminalBroadcastController.shared.broadcastText(text, from: self)
        }
        scheduleRender(force: true)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !isReadOnly else { return }
        events?.terminalDidCancelAgentInterrupt()
        finalizePointerSelectionBeforeInput()
        markedText = (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
        preeditChanged = true
        scheduleRender()
    }

    func unmarkText() {
        markedText = ""
        preeditChanged = true
        scheduleRender()
    }

    func selectedRange() -> NSRange {
        // Insertion point with no selection. `NSNotFound` makes some IMEs
        // refuse to begin composition against this client.
        NSRange(location: 0, length: 0)
    }

    func markedRange() -> NSRange {
        markedText.isEmpty
            ? NSRange(location: NSNotFound, length: 0)
            : NSRange(location: 0, length: markedText.utf16.count)
    }

    func hasMarkedText() -> Bool { !markedText.isEmpty }

    func attributedSubstring(
        forProposedRange range: NSRange, actualRange: NSRangePointer?
    ) -> NSAttributedString? { nil }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    /// Places the IME candidate window under the logical input cursor, even
    /// when a TUI has hidden the drawable terminal cursor.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let handle else { return .zero }
        var snapshot = ZshellSnapshot()
        zshell_alacritty_snapshot(handle, &snapshot)
        guard let local = imeCaretRect(snapshot: snapshot) else { return .zero }
        guard let window else { return local }
        return window.convertToScreen(convert(local, to: nil))
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    override func doCommand(by selector: Selector) {
        // Key encoding is handled in `keyDown`; anything reaching here would
        // otherwise beep.
    }
}

// MARK: - Callback plumbing

/// Delivers PTY-thread callbacks to the right view without ever dereferencing
/// a view pointer off the main thread.
///
/// The context handed to Rust is an integer token, not a pointer, so a surface
/// released while the PTY thread still holds a reference resolves to nothing
/// instead of a dangling object.
nonisolated final class AlacrittyRegistry: @unchecked Sendable {
    static let shared = AlacrittyRegistry()

    private let lock = NSLock()
    private var next: UInt64 = 1
    private var views: [UInt64: WeakView] = [:]
    private var pendingWakeups: Set<UInt64> = []

    private struct WeakView {
        weak var view: AlacrittyTerminalView?
    }

    func nextToken() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        let token = next
        next += 1
        return token
    }

    func register(_ view: AlacrittyTerminalView, for token: UInt64) {
        lock.lock()
        views[token] = WeakView(view: view)
        lock.unlock()
    }

    func unregister(_ token: UInt64) {
        lock.lock()
        views.removeValue(forKey: token)
        pendingWakeups.remove(token)
        lock.unlock()
    }

    func view(for token: UInt64) -> AlacrittyTerminalView? {
        lock.lock()
        defer { lock.unlock() }
        return views[token]?.view
    }

    /// Coalesces `ZSHELL_EVENT_WAKEUP` callbacks so sustained PTY output queues
    /// at most one pending main-thread delivery per registered handle.
    func enqueueWakeup(
        token: UInt64,
        dispatch: (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.main.async(execute: $0) }
    ) {
        lock.lock()
        let shouldDispatch = views[token]?.view != nil && pendingWakeups.insert(token).inserted
        lock.unlock()
        guard shouldDispatch else { return }
        dispatch { [weak self] in
            MainActor.assumeIsolated {
                self?.deliverWakeup(token: token)
            }
        }
    }

    private func takePendingWakeupView(token: UInt64) -> AlacrittyTerminalView? {
        lock.lock()
        defer { lock.unlock() }
        // Clear before handling so PTY output arriving during the drain
        // schedules a follow-up wakeup instead of being dropped.
        pendingWakeups.remove(token)
        return views[token]?.view
    }

    @MainActor
    private func deliverWakeup(token: UInt64) {
        takePendingWakeupView(token: token)?.handleEvent(kind: ZSHELL_EVENT_WAKEUP, payload: Data())
    }

    @MainActor
    fileprivate func deliver(token: UInt64, kind: UInt32, payload: Data) {
        view(for: token)?.handleEvent(kind: kind, payload: payload)
    }
}

/// Called on the PTY thread by the Rust bridge.
private nonisolated func alacrittyEventCallback(
    context: UnsafeMutableRawPointer?,
    kind: UInt32,
    data: UnsafePointer<UInt8>?,
    length: Int
) {
    let token = UInt64(UInt(bitPattern: context))
    guard token != 0 else { return }
    if kind == ZSHELL_EVENT_WAKEUP {
        AlacrittyRegistry.shared.enqueueWakeup(token: token)
        return
    }
    // Copied here: the buffer belongs to Rust and does not outlive this call.
    let payload = (data != nil && length > 0) ? Data(bytes: data!, count: length) : Data()
    DispatchQueue.main.async {
        AlacrittyRegistry.shared.deliver(token: token, kind: kind, payload: payload)
    }
}

// MARK: - Configuration bridging

extension TerminalLaunch {
    /// Builds a `ZshellConfig` whose C strings stay alive for the call. Cargo's
    /// side copies everything it needs before returning.
    func withCConfig<T>(
        columns: UInt16,
        rows: UInt16,
        cellWidth: UInt16,
        cellHeight: UInt16,
        scrollbackLines: Int,
        cursorShape: UInt8,
        cursorBlinking: Bool,
        _ body: (UnsafePointer<ZshellConfig>) -> T
    ) -> T {
        let programCopy = strdup(program)
        let directoryCopy = strdup(workingDirectory)
        let argumentCopies = arguments.map { strdup($0) }
        let environmentCopies = environment.map { strdup("\($0.key)=\($0.value)") }
        defer {
            free(programCopy)
            free(directoryCopy)
            argumentCopies.forEach { free($0) }
            environmentCopies.forEach { free($0) }
        }

        var argumentPointers = argumentCopies.map { UnsafePointer($0) }
        var environmentPointers = environmentCopies.map { UnsafePointer($0) }

        return argumentPointers.withUnsafeMutableBufferPointer { argv in
            environmentPointers.withUnsafeMutableBufferPointer { envp in
                var config = ZshellConfig(
                    shell: programCopy,
                    args: argv.baseAddress,
                    args_len: argv.count,
                    working_directory: directoryCopy,
                    env: envp.baseAddress,
                    env_len: envp.count,
                    columns: columns,
                    rows: rows,
                    cell_width: cellWidth,
                    cell_height: cellHeight,
                    scrollback_lines: scrollbackLines,
                    cursor_shape: cursorShape,
                    cursor_blinking: cursorBlinking
                )
                return withUnsafePointer(to: &config) { body($0) }
            }
        }
    }
}

// MARK: - Theme bridging

enum AlacrittyTheme {
    /// Zshell's active terminal theme in the flat form the bridge resolves
    /// colors against, so Alacritty panes match Ghostty panes exactly.
    static func current(_ appearance: TerminalProfileAppearance = .init()) -> ZshellTheme {
        let isDark = NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let definition = appearance.theme(dark: isDark)

        var theme = ZshellTheme()
        withUnsafeMutableBytes(of: &theme.palette) { raw in
            let palette = raw.bindMemory(to: UInt32.self)
            for index in 0 ..< 256 {
                palette[index] =
                    definition.palette[index].flatMap(packed(hex:))
                    ?? defaultPalette(index)
            }
        }
        theme.foreground = packed(color: definition.foregroundNSColor)
        theme.background = packed(color: definition.backgroundNSColor)
        theme.cursor = packed(color: definition.cursorNSColor)
        return theme
    }

    /// Palettes used to recognize and upgrade legacy history snapshots that
    /// baked theme RGB values onto default and ANSI cells. Active themes come
    /// first so ties prefer the user's current configuration.
    static func legacyHistoryPalettes() -> [TerminalHistorySerializer.LegacyThemePalette] {
        var palettes: [TerminalHistorySerializer.LegacyThemePalette] = []
        var seen = Set<TerminalHistorySerializer.LegacyThemePalette>()
        func append(_ palette: TerminalHistorySerializer.LegacyThemePalette) {
            if seen.insert(palette).inserted { palettes.append(palette) }
        }
        func append(_ definition: GhosttyThemeDefinition) {
            append(
                TerminalHistorySerializer.LegacyThemePalette(
                    foreground: packed(color: definition.foregroundNSColor),
                    background: packed(color: definition.backgroundNSColor),
                    ansi: (0 ..< 16).map {
                        definition.palette[$0].flatMap(packed(hex:)) ?? defaultPalette($0)
                    }
                )
            )
        }
        append(Theme.terminal(dark: true))
        append(Theme.terminal(dark: false))
        for profile in AppSettings.shared.terminalProfiles {
            if let name = profile.appearance.themeDark, let definition = Theme.definition(named: name) {
                append(definition)
            }
            if let name = profile.appearance.themeLight, let definition = Theme.definition(named: name) {
                append(definition)
            }
        }
        for definition in Theme.commonDarkThemes + Theme.commonLightThemes {
            append(definition)
        }
        // Headless PTYMux and remote daemon fallback themes.
        append(
            TerminalHistorySerializer.LegacyThemePalette(
                foreground: 0xeeeeee,
                background: 0x111111,
                ansi: (0 ..< 16).map(defaultPalette)
            )
        )
        append(
            TerminalHistorySerializer.LegacyThemePalette(
                foreground: 0xeeeeee,
                background: 0x111111,
                ansi: Array(repeating: 0, count: 16)
            )
        )
        append(
            TerminalHistorySerializer.LegacyThemePalette(
                foreground: 0xc5c8c6,
                background: 0x1d1f21,
                ansi: [
                    0x1d1f21, 0xcc6666, 0xb5bd68, 0xf0c674, 0x81a2be, 0xb294bb, 0x8abeb7, 0xc5c8c6,
                    0x666666, 0xd54e53, 0xb9ca4a, 0xe7c547, 0x7aa6da, 0xc397d8, 0x70c0b1, 0xeaeaea,
                ]
            )
        )
        return palettes
    }

    /// The xterm 256-color palette: 16 ANSI colors, a 6×6×6 cube, then a
    /// 24-step ramp. Only used where a theme leaves an index undefined.
    private nonisolated static func defaultPalette(_ index: Int) -> UInt32 {
        switch index {
        case 0 ..< 16:
            let base: [UInt32] = [
                0x000000, 0xcd0000, 0x00cd00, 0xcdcd00, 0x0000ee, 0xcd00cd, 0x00cdcd, 0xe5e5e5,
                0x7f7f7f, 0xff0000, 0x00ff00, 0xffff00, 0x5c5cff, 0xff00ff, 0x00ffff, 0xffffff,
            ]
            return base[index]
        case 16 ..< 232:
            let value = index - 16
            let steps: [UInt32] = [0, 95, 135, 175, 215, 255]
            let red = steps[(value / 36) % 6]
            let green = steps[(value / 6) % 6]
            let blue = steps[value % 6]
            return (red << 16) | (green << 8) | blue
        default:
            let level = UInt32(8 + (index - 232) * 10)
            return (level << 16) | (level << 8) | level
        }
    }

    private nonisolated static func packed(hex: String) -> UInt32? {
        var text = hex.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, let value = UInt32(text, radix: 16) else { return nil }
        return value
    }

    private static func packed(color: NSColor) -> UInt32 {
        let srgb = color.usingColorSpace(.sRGB) ?? color
        let red = UInt32((srgb.redComponent * 255).rounded())
        let green = UInt32((srgb.greenComponent * 255).rounded())
        let blue = UInt32((srgb.blueComponent * 255).rounded())
        return (red << 16) | (green << 8) | blue
    }
}
