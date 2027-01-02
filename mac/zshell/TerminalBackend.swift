//
//  TerminalBackend.swift
//  zshell
//

import AppKit

/// Which terminal emulator draws and drives Zshell's panes.
///
/// Both backends implement Zshell's own surface vocabulary, keeping emulator
/// details out of sessions, panes, history, and find UI.
enum TerminalBackend: String, CaseIterable, Identifiable, Sendable {
    /// Ghostty's Metal-backed surface, embedded via `Vendor/libghostty-spm`.
    case libghostty

    /// Alacritty's emulator core, the `alacritty_terminal` crate, reached
    /// through the Rust bridge in `Vendor/alacritty-bridge`. The crate ships
    /// no renderer — Alacritty's own is OpenGL welded to winit — so the grid
    /// is drawn by `AlacrittyTerminalView` with Metal and a CoreText glyph
    /// atlas.
    case alacritty

    /// The backend Zshell uses when the config names none, or names one this
    /// build cannot create.
    static let fallback = TerminalBackend.libghostty

    var id: String { rawValue }

    /// Zshell's real surface identity, distinct from `TERM_PROGRAM`, which is a
    /// compatibility hint for terminal protocols.
    var environmentName: String {
        switch self {
        case .libghostty: "ghostty"
        case .alacritty: "alacritty"
        }
    }

    var displayName: String {
        switch self {
        case .libghostty: "Ghostty"
        case .alacritty: "Alacritty"
        }
    }

    var settingsIconName: String {
        switch self {
        case .libghostty: "TerminalBackendGhostty"
        case .alacritty: "TerminalBackendAlacritty"
        }
    }

    /// Whether ``makeSurface(launch:)`` returns a surface. Settings offers only
    /// available backends and ``init(persisted:)`` refuses the rest, so a
    /// hand-edited config can never leave a window full of dead panes.
    var isAvailable: Bool {
        switch self {
        case .libghostty, .alacritty: true
        }
    }

    /// The backends there is actually a choice between. Settings shows its
    /// Backend row only once this holds more than one — a picker offering a
    /// selection that cannot take effect would misreport what Zshell will do.
    static var selectable: [TerminalBackend] {
        allCases.filter(\.isAvailable)
    }

    /// Scannable strengths and limitations shown below the backend name.
    var settingsHighlights: [TerminalBackendHighlight] {
        switch self {
        case .libghostty:
            [
                .init(title: String(localized: "Excellent performance"), isPositive: true),
                .init(title: String(localized: "GPU-accelerated"), isPositive: true),
                .init(title: String(localized: "Higher memory footprint"), isPositive: false),
                .init(title: String(localized: "Image rendering"), isPositive: true),
            ]
        case .alacritty:
            [
                .init(title: String(localized: "Excellent performance"), isPositive: true),
                .init(title: String(localized: "GPU-accelerated"), isPositive: true),
                .init(title: String(localized: "Lower memory footprint"), isPositive: true),
                .init(title: String(localized: "Image rendering"), isPositive: true),
            ]
        }
    }

    /// What the shell reports as `TERM_PROGRAM`, and the version beside it.
    /// Tools treat this as a capability identity. Both surfaces advertise the
    /// Ghostty protocols Zshell implements, including OSC 777 notifications and
    /// OSC 9;4 progress reports.
    var termProgram: (name: String, version: String) {
        switch self {
        case .libghostty: ("ghostty", "1.3.2-dev")
        case .alacritty: ("ghostty", "1.3.2-dev")
        }
    }

    /// Reads a persisted name, falling back for anything unknown or for a
    /// backend this build cannot create.
    init(persisted name: String?) {
        guard let name,
            let backend = TerminalBackend(rawValue: name),
            backend.isAvailable
        else {
            self = .fallback
            return
        }
        self = backend
    }

    /// Builds this backend's surface, or nil when this build has none for it.
    @MainActor
    func makeSurface(launch: TerminalLaunch) -> (any TerminalBackendSurface)? {
        switch self {
        case .libghostty:
            return ZshellTerminalView(launch: launch)
        case .alacritty:
            return AlacrittyTerminalView(launch: launch)
        }
    }
}

struct TerminalBackendHighlight: Identifiable, Sendable {
    let title: String
    let isPositive: Bool

    var id: String { title }
}

/// Everything a backend needs to start one pane's shell. Zshell resolves the
/// login shell, the PID/replay shim, and the environment once, up front; how a
/// backend spawns a PTY from there is its own business.
struct TerminalLaunch {
    /// Program to exec, and the arguments after argv[0] — for backends that
    /// spawn the PTY themselves.
    let program: String
    let arguments: [String]
    /// The same launch as one command line, for backends configured with a
    /// shell string rather than an argv.
    let commandLine: String
    /// The interactive shell reached by the launch shim, when this pane starts
    /// one. Backends use this for shell-specific capabilities that cannot infer
    /// the final process from the shim's `/bin/sh -c` command line.
    let interactiveShell: String?
    let workingDirectory: String
    let environment: [String: String]
    var foregroundProcessProvider: (() -> pid_t?)? = nil
    /// A remote relay's local process directory cannot describe the remote shell.
    var reportsLocalWorkingDirectory = true

    /// Zshell enables prompt-local selection edits only for zsh. Other shells
    /// keep ordinary terminal text-selection semantics.
    var usesZsh: Bool {
        guard let interactiveShell else { return false }
        return (interactiveShell as NSString).lastPathComponent == "zsh"
    }
}

/// What Zshell needs from a terminal surface, in Zshell's vocabulary rather than
/// any one emulator's.
///
/// A surface is an `NSView` because panes reparent the same instance as splits
/// and tabs change (see `TerminalHostView`) — that is what keeps PTY state,
/// selection, and scrollback alive across layout changes. Everything the
/// terminal reports back travels the other way, through
/// ``TerminalBackendEvents``.
@MainActor
protocol TerminalBackendSurface: NSView {
    /// The session listening to this surface. Implementations hold it weakly:
    /// the session owns the surface, not the reverse.
    var events: (any TerminalBackendEvents)? { get set }

    /// Fired whenever direct interaction makes this pane the active one.
    var onBecomeFirstResponder: (() -> Void)? { get set }

    /// Target for the pane-split items in the surface's context menu.
    var splitTarget: SplitMenuTarget { get }

    /// Per-pane command routing, retained when the surface is reparented.
    var commandRouting: TerminalCommandRouting { get }

    /// Input admission belongs to this surface, including when it is reparented.
    var isReadOnly: Bool { get set }
    var inputGeneration: UInt64 { get }

    var hintMode: TerminalHintMode { get }

    /// True only while Zshell is active, its window is key, and this exact
    /// surface owns the first responder.
    var hasEffectiveTerminalFocus: Bool { get }

    /// PID of the surface's foreground process group leader, when known.
    var foregroundPid: pid_t? { get }

    /// Whether anything is selected in the grid.
    var hasSelection: Bool { get }
    func readSelectedText(maxBytes: Int) -> String?

    var commandRecords: [TerminalCommandRecord] { get }
    var commandOutputColumns: Int? { get }
    func commandRegion(at location: TerminalCommandOutputLocation) -> TerminalCommandRegion?
    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart) -> String?
    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart, maxBytes: Int) -> String?
    @discardableResult func revealCommand(at location: TerminalCommandOutputLocation) -> Bool
    @discardableResult func selectCommand(at location: TerminalCommandOutputLocation) -> Bool
    func commandLocation(for event: NSEvent?) -> TerminalCommandOutputLocation?

    /// Whether this pane draws. Parked panes stay attached so PTY events keep
    /// draining, but should release renderer memory while nothing composites
    /// them.
    var isSurfaceVisible: Bool { get }
    func setSurfaceVisible(_ visible: Bool)

    /// An occluded window can sleep while the pane stays mounted and drains its PTY.
    func setRenderingAsleep(_ asleep: Bool)

    /// The last submitted image, without forcing a draw or reading pixels back from the GPU.
    var presentedFrame: Any? { get }

    /// Re-reads `AppSettings` and `Theme`. Called whenever a live pane needs
    /// to pick up a new font, color theme, or input setting in place.
    func applyAppearance()

    /// Stored per surface; applying it never changes another pane's defaults.
    var profileAppearance: TerminalProfileAppearance { get set }

    var fontZoom: TerminalFontZoom { get set }

    /// Adjusts only the terminal background's alpha. Main-window panes use the
    /// shared terminal setting; the quick terminal overrides it per surface.
    func setBackgroundOpacity(_ opacity: CGFloat)

    /// Releases the emulator and its child process bookkeeping. The view
    /// itself outlives this call so teardown never pulls a pane out from
    /// under the layout mid-frame.
    func detach()

    @discardableResult func sendText(_ text: String) -> Bool

    /// Let each backend apply its existing bracketed-paste encoding once.
    @discardableResult func sendPaste(_ text: String) -> Bool

    /// Receives synchronized input from a sibling pane without re-broadcasting.
    func receiveBroadcastKeyDown(_ event: NSEvent)
    func receiveBroadcastText(_ text: String)
    func receiveBroadcastPaste(_ text: String)

    /// Submits the current terminal input as a Return key rather than pasted text.
    @discardableResult func sendEnter() -> Bool

    /// The private ZLE submit key acknowledges a queued line independently
    /// of ordinary Return presses and readiness redraws.
    @discardableResult func sendPromptQueueEnter() -> Bool

    /// Sends line-oriented wheel input to the foreground terminal application.
    /// Returns false when the current terminal mode would consume scrolling as
    /// host scrollback instead. Automation uses this only to page a settled
    /// full-screen agent transcript and restores the application to the bottom.
    func sendApplicationScroll(lines: Int) -> Bool

    /// Plain UTF-8 text for the current viewport. Implementations keep this
    /// bounded and avoid walking full scrollback; use an in-memory snapshot
    /// when the backend exposes one and a bounded screen export otherwise.
    func readVisibleText(maxLines: Int, maxColumns: Int) -> String?

    /// An owned copy of the visible grid, including the emulator's Unicode
    /// cell layout. Never includes scrollback outside the current viewport.
    func readVisibleSnapshot() -> TerminalViewportSnapshot?

    /// Clears the screen and scrollback, then repaints the shell's prompt at
    /// the top.
    func clearScreen()

    /// Scrolls the viewport to `fraction` of the way through the scrollback,
    /// 0 at the oldest row and 1 at the live prompt. This is the whole of what
    /// the overlay scrollbar's drag needs, so row arithmetic stays with the
    /// backend that knows its own buffer.
    func scroll(toFraction fraction: Double)

    /// Starts or replaces the find for `needle`. The backend highlights the
    /// matches itself and counts them back through ``TerminalBackendEvents``.
    ///
    /// Named for Zshell's UI (⌘F, `TerminalFind`) rather than for any backend's
    /// own spelling of "search".
    func beginFind(_ needle: String)

    /// Ends the active find and clears its highlights.
    func endFind()

    /// Moves the selection to the next or previous match.
    func stepFind(forward: Bool)

    /// Starts a find for whatever is selected in the grid, resolving the
    /// needle backend-side so Zshell never has to read it out and re-escape it.
    func findSelection()

    /// A possible buffer change, used to coalesce log captures independently
    /// of query edits. This includes parked panes whose PTY keeps draining.
    var logContentRevision: UInt64 { get }

    /// Lightweight revision and viewport geometry key used to skip redundant
    /// visible-grid snapshots during idle hint refreshes. Nil disables caching.
    func visibleSnapshotKey() -> TerminalViewportSnapshotKey?

    /// Native find indices need not follow the exported buffer's order.
    var findMatchesNewestFirst: Bool { get }

    /// Backends with an indexed reveal can select directly. Nil asks
    /// TerminalFind to navigate the backend's asynchronous native search.
    func revealLogMatch(needle: String, occurrence: Int, total: Int) -> Bool?

    /// A suffix of whole logical VT lines for history restore. Backends that
    /// cannot export a suffix use the validated full-screen file instead.
    func historyTail(maxLines: Int) -> (text: String, truncated: Bool)?

    /// Writes the screen and scrollback to a temporary file as a VT stream and
    /// returns its path, for `TerminalHistorySerializer`.
    ///
    /// The file must be the only entry in a fresh subdirectory of the process
    /// temporary directory: Zshell validates that before reading, and deletes
    /// both the file and its directory afterwards.
    func exportScreenFile() -> String?

    /// Same contract as ``exportScreenFile()``, for the scrollback above the
    /// viewport alone. Nil when there is none — which is also how Zshell tells a
    /// scrolled shell from a full-screen TUI.
    func exportScrollbackFile() -> String?
}

extension TerminalBackendSurface {
    var presentedFrame: Any? { layer?.presentation()?.contents ?? layer?.contents }

    func readSelectedText(maxBytes: Int) -> String? { nil }
    func readSelectedText() -> String? { readSelectedText(maxBytes: 262_144) }
    var commandOutputColumns: Int? { nil }

    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart, maxBytes: Int) -> String? {
        guard maxBytes > 0, let text = commandText(at: location, part: part), text.utf8.count <= maxBytes else { return nil }
        return text
    }
    func historyTail(maxLines: Int) -> (text: String, truncated: Bool)? { nil }
    var logContentRevision: UInt64 { 0 }
    func visibleSnapshotKey() -> TerminalViewportSnapshotKey? { nil }
    var findMatchesNewestFirst: Bool { false }
    func revealLogMatch(needle: String, occurrence: Int, total: Int) -> Bool? { nil }
    func receiveBroadcastKeyDown(_ event: NSEvent) {}
    func receiveBroadcastText(_ text: String) {}
    func receiveBroadcastPaste(_ text: String) {}
}

/// Sends command chords to the focused terminal before AppKit can resolve
/// them against the application's menus. Normal input still uses keyDown so
/// input methods and each backend's terminal key encoding remain in charge.
@MainActor
final class TerminalCommandRouting: NSObject {
    private(set) var blocksCommands = false
    private static var eventMonitor: Any?

    func contextMenuItem() -> NSMenuItem {
        let item = NSMenuItem(
            title: String(localized: "Block Zshell Commands"),
            action: #selector(toggleBlocking(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.state = blocksCommands ? .on : .off
        return item
    }

    static func isBlockingCommands(in window: NSWindow?) -> Bool {
        let surface = window?.firstResponder as? any TerminalBackendSurface
        return surface?.commandRouting.blocksCommands == true
    }

    @objc private func toggleBlocking(_ sender: NSMenuItem) {
        blocksCommands.toggle()
        sender.state = blocksCommands ? .on : .off
        if blocksCommands { Self.installEventMonitor() }
        GlobalTerminalOverlay.shared.refreshHotkeyRegistration()
    }

    private static func installEventMonitor() {
        guard eventMonitor == nil else { return }
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
            assumeMainActor {
                // AppKit can route an event to a background window, and
                // windowless key equivalents target the application's key
                // window. Honor that destination just as its menus would.
                let window = event.window ?? NSApp.keyWindow
                guard !event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                    let surface = window?.firstResponder as? any TerminalBackendSurface,
                    surface.commandRouting.blocksCommands
                else { return event }

                // Copy, paste, and selecting terminal text remain editing
                // operations even while workspace commands are blocked.
                let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
                var action: Selector?
                if flags == .command {
                    action =
                        switch event.charactersIgnoringModifiers?.lowercased() {
                        case "c": #selector(NSText.copy(_:))
                        case "v": #selector(NSText.paste(_:))
                        case "a": #selector(NSText.selectAll(_:))
                        default: nil
                        }
                }
                if let action {
                    if event.type == .keyDown {
                        NSApp.sendAction(action, to: surface, from: nil)
                    }
                } else if event.type == .keyUp {
                    surface.keyUp(with: event)
                } else {
                    surface.keyDown(with: event)
                }
                return nil
            }
        }
    }
}

/// What a terminal surface reports back to the session that owns it. Each
/// backend translates its own callbacks into these, so `TerminalSession` never
/// names an emulator's types.
@MainActor
protocol TerminalBackendEvents: AnyObject {
    /// Private editing bytes are safe only while the foreground shell's ZLE
    /// has installed their widgets; a process named zsh alone is not enough.
    var terminalPromptSelectionIsReady: Bool { get }
    var terminalPromptQueueIsReady: Bool { get }

    func terminalDidChangeTitle(_ title: String)
    func terminalDidChangeWorkingDirectory(_ path: String)
    func terminalDidChangeCellSize(_ size: CGSize)
    func terminalDidRingBell()
    func terminalDidReportShellIntegration(_ event: TerminalShellIntegrationEvent)
    func terminalDidReceiveInput()
    func terminalDidUpdateCommandRecords(_ records: [TerminalCommandRecord])

    /// The child process is gone, or is about to be. `processAlive` is false
    /// when the backend has already reaped it.
    func terminalDidClose(processAlive: Bool)
    func terminalPresentationDidChange()
    func terminalDidResignFocus()
    func terminalDidCancelAgentInterrupt()
    func terminalReadOnlyDidChange()
    func terminalWillSendKey(_ event: NSEvent)

    func terminalDidRequestDesktopNotification(title: String, body: String)
    func terminalDidRequestOpenURL(_ url: String)
    func terminalLinkTarget(for value: String) -> TerminalLinkTarget?
    func terminalDidScroll(_ position: TerminalScrollPosition)
    /// Explicit scrolling, find, and reveal actions supersede sequential command navigation.
    func terminalWillChangeViewport()
    func terminalDidRequestClipboardConfirmation(_ request: TerminalClipboardRequest)
    /// User-initiated paste only; programmatic clipboard reads must never
    /// upload files. The callback keeps the backend's prompt editing behavior.
    func terminalHandleUserPaste(_ pasteboard: NSPasteboard, paste: @escaping (String) -> Void) -> Bool
    var terminalAllowsFileDrop: Bool { get }
    var terminalFileUploadMenuItem: NSMenuItem? { get }
    /// Consume remote drops even when upload is disabled, so the backend cannot
    /// insert an unusable local path into the remote prompt.
    func terminalHandleFileDrop(_ urls: [URL], paste: @escaping (String) -> Void) -> Bool

    /// The backend started a find of its own accord — Zshell's ⌘E path resolves
    /// the needle from the grid selection, so the bar learns it from here.
    func terminalDidBeginFind(needle: String)
    func terminalDidEndFind()
    func terminalDidUpdateFindTotal(_ total: Int?)
    func terminalDidUpdateFindSelected(_ selected: Int?)
}

extension TerminalBackendEvents {
    func terminalPresentationDidChange() {}
    func terminalWillChangeViewport() {}
    func terminalDidReceiveInput() {}
    func terminalDidUpdateCommandRecords(_ records: [TerminalCommandRecord]) {}
    func terminalDidResignFocus() {}
    func terminalDidCancelAgentInterrupt() {}
    func terminalReadOnlyDidChange() {}
    func terminalWillSendKey(_ event: NSEvent) {}
    func terminalHandleUserPaste(_ pasteboard: NSPasteboard, paste: @escaping (String) -> Void) -> Bool { false }
    var terminalAllowsFileDrop: Bool { true }
    var terminalFileUploadMenuItem: NSMenuItem? { nil }
    func terminalHandleFileDrop(_ urls: [URL], paste: @escaping (String) -> Void) -> Bool { false }
}

/// A Command-clickable terminal value after the owning session has resolved
/// it against the pane's live local working directory.
enum TerminalLinkTarget {
    case url(URL)
    case file(URL)
}

/// Backend-neutral OSC 133 command lifecycle reports. Alacritty extracts all
/// four semantic markers at the PTY boundary; libghostty currently exposes
/// the completed command with its measured duration.
enum TerminalShellIntegrationEvent: Equatable, Sendable {
    case promptStart
    case commandStart
    case commandExecuting
    case commandFinished(exitCode: Int?, durationNanos: UInt64?)
}

/// Semantic state retained per terminal session for command navigation,
/// completion notifications, duration display, and other future features.
struct TerminalCommandLifecycle: Equatable, Sendable {
    enum Phase: Equatable, Sendable {
        case idle
        case prompt
        case input
        case executing
    }

    var phase: Phase = .idle
    var lastExitCode: Int?
    var lastDurationNanos: UInt64?
    /// Monotonic signal for consumers that need to react to every completed
    /// command, including consecutive commands with identical result metadata.
    var completionSequence: UInt64 = 0
}

/// Revision and viewport geometry identifying a surface's visible grid state.
struct TerminalViewportSnapshotKey: Equatable, Sendable {
    let contentRevision: UInt64
    let scrollRevision: UInt64
    let textRevision: UInt64
    let boundsSize: CGSize
    let backingScale: CGFloat
    let gridColumns: Int
    let gridRows: Int
    let cellSize: CGSize
    let scrollPosition: TerminalScrollPosition?
}

/// Where the viewport sits within a surface's total content. Kept as raw row
/// counts rather than a fraction so the overlay scrollbar can both draw itself
/// and map a drag back onto a row.
struct TerminalScrollPosition: Equatable, Sendable {
    /// Rows of content, viewport plus scrollback.
    let totalRows: UInt64
    /// Rows visible in the viewport.
    let viewportRows: UInt64
    /// The content row currently at the top of the viewport.
    let topRow: UInt64

    /// False when everything fits, so there is nothing to scroll.
    var isScrollable: Bool {
        totalRows > viewportRows && viewportRows > 0
    }

    /// Visible fraction of the content, 0…1 — the scrollbar knob's length.
    var proportion: Double {
        totalRows > 0 ? Double(viewportRows) / Double(totalRows) : 1
    }

    /// The knob's travel, 0 at the top of the scrollback and 1 at the live
    /// prompt. Pinned to the bottom when there is nothing to scroll.
    var position: Double {
        guard isScrollable else { return 1 }
        return Double(topRow) / Double(totalRows - viewportRows)
    }

    /// The top row a scrollbar drag to `fraction` of its travel lands on.
    func row(atDragFraction fraction: Double) -> UInt64 {
        let available = totalRows > viewportRows ? totalRows - viewportRows : 0
        return UInt64((Double(available) * fraction).rounded())
    }
}

/// A backend asking Zshell to confirm clipboard access before it proceeds.
/// Exactly one of ``approve()`` and ``deny()`` must be called.
@MainActor
final class TerminalClipboardRequest {
    enum Kind: Sendable {
        /// Paste protection flagged the pending paste as unsafe.
        case unsafePaste
        /// A terminal program asked to read the clipboard (OSC 52). Never
        /// resolve this one without asking: any program whose output reaches
        /// the terminal, including a remote SSH host, would otherwise be able
        /// to exfiltrate the macOS clipboard through the PTY.
        case programRead
    }

    let kind: Kind
    /// The text under decision: what would be pasted for ``Kind/unsafePaste``,
    /// or what the program would receive for ``Kind/programRead``.
    let contents: String

    private var resolve: (@MainActor (String?) -> Void)?

    init(kind: Kind, contents: String, resolveText: @escaping @MainActor (String?) -> Void) {
        self.kind = kind
        self.contents = contents
        resolve = resolveText
    }

    convenience init(kind: Kind, contents: String, resolve: @escaping @MainActor (Bool) -> Void) {
        self.init(kind: kind, contents: contents) { approvedText in
            resolve(approvedText != nil)
        }
    }

    /// Flags newlines and raw escape/C1 CSI introducers at the scalar level so
    /// single-line escape payloads and combining-mark sequences cannot bypass
    /// unsafe-paste confirmation.
    nonisolated static func requiresUnsafePasteConfirmation(for text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            scalar == "\n" || scalar == "\r" || scalar == "\u{1b}" || scalar == "\u{9b}"
        }
    }

    func approve() { finish(text: contents) }

    /// Approves an ``Kind/unsafePaste`` request with edited text. Program
    /// clipboard reads ignore custom text and always return the original
    /// clipboard contents when approved.
    func approve(with text: String) {
        finish(text: kind == .unsafePaste ? text : contents)
    }

    func deny() { finish(text: nil) }

    private func finish(text: String?) {
        let resolve = resolve
        self.resolve = nil
        resolve?(text)
    }
}
