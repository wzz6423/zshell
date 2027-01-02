//
//  AppSettings.swift
//  zshell
//

import AppKit
import Combine
import Foundation

/// Whether the toolbar follows project context, always shows, or stays hidden.
enum ToolbarVisibility: String, CaseIterable, Identifiable {
    case auto
    case always
    case hide

    var id: String { rawValue }
}

enum TerminalPaddingColor: String, CaseIterable {
    case background
    case extend
    case always

    var title: String {
        switch self {
        case .background: String(localized: "Theme background")
        case .extend: String(localized: "Automatic extension")
        case .always: String(localized: "Always extend")
        }
    }

    var ghosttyValue: String { self == .always ? "extend-always" : rawValue }
}

/// The icon shown for the running app in the Dock and app switcher.
enum ApplicationIcon: String, CaseIterable, Identifiable {
    case defaultIcon = "default"
    case light
    case dark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .defaultIcon:
            String(localized: "Default", comment: "Use the app's bundled icon.")
        case .light:
            String(localized: "Light", comment: "Light application icon.")
        case .dark:
            String(localized: "Dark", comment: "Dark application icon.")
        }
    }

    /// Name of the bundled `.icns` resource for this choice. `nil` restores
    /// the icon compiled for this build configuration.
    var resourceName: String? {
        switch self {
        case .defaultIcon: nil
        case .light: "AppIconLight"
        case .dark: "AppIconDark"
        }
    }

    /// Compensates for the light card reading larger than the dark default
    /// against Dock glass while retaining the system's icon geometry.
    private var dockVisualScale: CGFloat {
        switch self {
        case .light: 0.9
        case .defaultIcon, .dark: 1
        }
    }

    /// Loads an icon resource whether Xcode copied it at the bundle root or
    /// preserved the source `Icons` directory in the resource bundle.
    func bundledImage() -> NSImage? {
        guard let resourceName else { return nil }
        guard let image = Self.image(named: resourceName) else { return nil }
        if let compiledIconSize = Self.compiledIconSize {
            image.size = compiledIconSize
        }
        guard #available(macOS 26.0, *) else { return image }

        // macOS insets bundled app icons into an 824-point shape on a
        // 1024-point canvas. Runtime overrides bypass that normalization.
        let contentScale = CGFloat(824.0 / 1024.0) * dockVisualScale
        return NSImage(size: image.size, flipped: false) { rect in
            let inset = (1 - contentScale) / 2
            let content = rect.insetBy(dx: rect.width * inset, dy: rect.height * inset)
            image.draw(in: content, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }

    private static var compiledIconSize: NSSize? {
        #if DEBUG
            image(named: "AppIconDebug")?.size
        #else
            image(named: "AppIcon")?.size
        #endif
    }

    private static func image(named resourceName: String) -> NSImage? {
        let urls = [
            Bundle.main.url(forResource: resourceName, withExtension: "icns"),
            Bundle.main.url(
                forResource: resourceName,
                withExtension: "icns",
                subdirectory: "Icons"
            ),
        ]
        return urls.compactMap { $0 }.compactMap(NSImage.init(contentsOf:)).first
    }
}

/// User-configurable settings, persisted to `$HOME/.config/zshell/config.toml`.
/// Views observe this directly; `TerminalManager` re-themes live sessions on
/// any change.
@MainActor
final class AppSettings: nonisolated ObservableObject {
    static let shared = AppSettings()

    /// Development (Debug) builds store their config under `~/.config/zshell-dev`
    /// instead of `~/.config/zshell`, so running a dev build alongside an
    /// installed production build doesn't clobber its settings. This mirrors
    /// the separate `sh.zshell.dev` bundle identifier that keeps the two apps'
    /// `UserDefaults` (session snapshot, sidebar widths, Sparkle) apart.
    static let configURL: URL = {
        #if DEBUG
            let directory = "zshell-dev"
        #else
            let directory = "zshell"
        #endif
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/\(directory)/config.toml")
    }()

    static let defaultFontSize: Double = 13
    static let fontSizeRange: ClosedRange<Double> = 8 ... 32
    static let defaultFontThickenStrength = 255
    static let fontThickenStrengthRange: ClosedRange<Double> = 0 ... 255
    static let defaultTerminalLineHeight: Double = 1
    static let terminalLineHeightRange: ClosedRange<Double> = 0.75 ... 2
    static let defaultTerminalScrollMultiplier = TerminalScrollSettings.defaultMultiplier
    static let terminalScrollMultiplierRange = TerminalScrollSettings.multiplierRange
    static let defaultTerminalCellWidth: Double = 1
    static let terminalCellWidthRange: ClosedRange<Double> = 0.75 ... 2

    private static func validTerminalCellWidth(_ value: Double) -> Double {
        guard value.isFinite, terminalCellWidthRange.contains(value) else {
            return defaultTerminalCellWidth
        }
        // Ghostty applies whole percentages; persist the same spacing on both backends.
        return (value * 100).rounded() / 100
    }
    static let defaultSidebarFontSize: Double = 14
    static let sidebarFontSizeRange: ClosedRange<Double> = 9 ... 24
    static let defaultInterfaceScale: Double = 1
    static let interfaceScaleRange: ClosedRange<Double> = 0.9 ... 1.5
    static let defaultToolbarVisibility: ToolbarVisibility = .hide
    static let defaultTerminalBackgroundOpacity: Double = 1
    static let terminalBackgroundOpacityRange: ClosedRange<Double> = 0.2 ... 1
    static let defaultTerminalBackgroundBlur = false
    static let defaultTerminalPaddingColor: TerminalPaddingColor = .extend
    static let defaultQuickTerminalSize: Double = 0.75
    static let quickTerminalSizeRange: ClosedRange<Double> = 0.35 ... 0.95
    static let defaultQuickTerminalOpacity: Double = 0.5
    static let quickTerminalOpacityRange: ClosedRange<Double> = 0.05 ... 1
    static let defaultQuickTerminalShortcut = QuickTerminalShortcut.defaultValue
    static let defaultPaneFocusRingOpacity: Double = 0.85
    static let paneFocusRingOpacityRange: ClosedRange<Double> = 0.05 ... 1
    static let defaultDimUnfocusedSplits = false
    static let defaultUnfocusedSplitDimOpacity: Double = 0.25
    static let unfocusedSplitDimOpacityRange: ClosedRange<Double> = 0.05 ... 0.55

    private let configMonitor = SettingsConfigMonitor(url: AppSettings.configURL)
    private var isApplyingConfig = false
    private var configTerminationObserver: NSObjectProtocol?

    /// The minimum runtimes, in seconds, that Settings offers for
    /// `terminal.notify-finish-seconds`. A hand-edited config value outside
    /// this set reads as off — the alternative is a popup displaying a number
    /// the pane's shell integration would not have been built with.
    static let notifyFinishSecondChoices = [0, 5, 10, 30, 60]

    @Published var language: AppLanguage {
        didSet {
            guard language != oldValue else { return }
            language.persist()
            AppLocalization.apply(language)
        }
    }

    /// Icon shown for the running app; `defaultIcon` restores the icon compiled
    /// for this build configuration.
    @Published var applicationIcon: ApplicationIcon {
        didSet {
            guard applicationIcon != oldValue else { return }
            guard !isApplyingConfig else { return }
            applyApplicationIcon()
            save()
        }
    }

    /// Light/dark appearance override; `system` follows macOS.
    @Published var theme: AppTheme {
        didSet {
            guard theme != oldValue else { return }
            guard !isApplyingConfig else { return }
            applyAppearance()
            save()
        }
    }

    /// Color theme names, one per appearance. `Theme` keeps the resolved
    /// definitions (Zshell built-ins plus the Ghostty catalog).
    @Published var themeDark: String {
        didSet {
            guard themeDark != oldValue else { return }
            guard !isApplyingConfig else { return }
            reloadThemeSelection()
            save()
        }
    }

    @Published var themeLight: String {
        didSet {
            guard themeLight != oldValue else { return }
            guard !isApplyingConfig else { return }
            reloadThemeSelection()
            save()
        }
    }

    /// Keep the selected palettes on terminal surfaces while the rest of the
    /// app uses Zshell's built-in light and dark palettes.
    @Published var terminalThemeOnly: Bool {
        didSet {
            guard terminalThemeOnly != oldValue else { return }
            guard !isApplyingConfig else { return }
            reloadThemeSelection()
            save()
        }
    }

    @Published var terminalMinimumContrast: Double {
        didSet {
            let value = TerminalContrast.validatedMinimumRatio(terminalMinimumContrast)
            if terminalMinimumContrast != value { terminalMinimumContrast = value }
            save()
        }
    }

    /// Terminal font family name; empty string means the bundled default
    /// (JetBrains Mono).
    @Published var fontFamily: String {
        didSet { save() }
    }

    @Published var fontFeatures: String {
        didSet { if fontFeatures != oldValue { save() } }
    }

    @Published var fontLigatures: Bool {
        didSet { if fontLigatures != oldValue { save() } }
    }

    /// Ordered CJK fallback family for terminal glyphs the primary face lacks.
    /// Empty string leaves fallback selection to each backend and macOS.
    @Published var fontFallbackFamily: String {
        didSet { save() }
    }

    @Published var fontSize: Double {
        didSet { save() }
    }

    /// Base text size for both sidebars. Each panel preserves its relative
    /// hierarchy for section labels, content, metadata, and controls.
    @Published var sidebarFontSize: Double {
        didSet { save() }
    }

    @Published var sidebarDoubleClickNewSession: Bool {
        didSet { save() }
    }

    @Published var sortProjectsByUsage: Bool {
        didSet { save() }
    }

    @Published var sortTabsByUsage: Bool {
        didSet { save() }
    }

    /// Scale applied to application chrome while terminal and editor content
    /// keep their separately configured font size.
    @Published var interfaceScale: Double {
        didSet { save() }
    }

    /// `auto` shows the toolbar only for Git projects; `always` keeps its Git
    /// panel entry point visible in every project; `hide` suppresses it.
    @Published var toolbarVisibility: ToolbarVisibility {
        didSet { save() }
    }

    @Published var applicationPresence: ApplicationPresence {
        didSet { save() }
    }

    @Published var keepAwakeMode: KeepAwakeMode {
        didSet { save() }
    }

    /// Render terminal glyphs with slightly heavier strokes, like classic
    /// macOS font smoothing. Each backend maps this to its own rasterizer.
    /// Persisted as `terminal.font-thicken`; off by default so Zshell's text
    /// matches a stock Ghostty install.
    @Published var fontThicken: Bool {
        didSet { save() }
    }

    /// Backend-specific thickening intensity normalized to Ghostty's 0...255
    /// range. It is ignored while `fontThicken` is off.
    @Published var fontThickenStrength: Int {
        didSet { save() }
    }

    /// Terminal cell height multiplier. One uses each font's native metrics.
    @Published var terminalLineHeight: Double {
        didSet { save() }
    }

    /// Terminal column spacing multiplier; glyph sizes and Unicode widths stay unchanged.
    @Published var terminalCellWidth: Double {
        didSet {
            let value = Self.validTerminalCellWidth(terminalCellWidth)
            if terminalCellWidth != value {
                terminalCellWidth = value
            }
            save()
        }
    }

    @Published var mouseScrollMultiplier: Double {
        didSet {
            let normalized = TerminalScrollSettings.validMultiplier(mouseScrollMultiplier)
            if mouseScrollMultiplier != normalized {
                mouseScrollMultiplier = normalized
                return
            }
            save()
        }
    }

    @Published var trackpadScrollMultiplier: Double {
        didSet {
            let normalized = TerminalScrollSettings.validMultiplier(trackpadScrollMultiplier)
            if trackpadScrollMultiplier != normalized {
                trackpadScrollMultiplier = normalized
                return
            }
            save()
        }
    }

    @Published var cursorShape: TerminalCursorShape {
        didSet { save() }
    }

    @Published var cursorBlinking: Bool {
        didSet { save() }
    }

    /// Send Option-key chords to terminal programs as Alt/Meta instead of
    /// letting the active macOS input source produce text. Off by default so
    /// layouts such as Polish Pro can type their Option-composed characters.
    @Published var macosOptionAsAlt: Bool {
        didSet { save() }
    }

    /// Whether a terminal bell may make sound or request visual attention.
    /// Accessibility announcements remain semantic output, not an alert style.
    @Published var terminalBell: Bool {
        didSet { save() }
    }

    @Published var vimCommandHints: Bool {
        didSet { save() }
    }

    @Published var shellCompletions: Bool {
        didSet { save() }
    }

    @Published var commandHistoryEnabled: Bool {
        didSet { save() }
    }

    @Published private(set) var terminalOutputTriggers: TerminalOutputTriggerConfiguration {
        didSet {
            TerminalOutputTriggers.shared.replaceRules(terminalOutputTriggers)
            save()
        }
    }

    @Published var terminalTextHints: Bool {
        didSet { save() }
    }

    @Published var promptQueueEnabled: Bool {
        didSet { save() }
    }

    @Published var promptQueueAutoDispatch: Bool {
        didSet { save() }
    }

    /// Send Shift-Return as LF so coding agents can insert a line without
    /// changing plain Return's submit behavior.
    @Published var shiftEnterNewline: Bool {
        didSet { save() }
    }

    @Published var fileTreeDragImport: Bool {
        didSet { save() }
    }

    @Published var remoteFileWritesEnabled: Bool {
        didSet { save() }
    }

    /// Soft-wrap file editor lines to the viewport width. Off by default so
    /// long lines scroll horizontally.
    @Published var wrapLines: Bool {
        didSet { save() }
    }

    @Published var diffWrapLines: Bool {
        didSet { save() }
    }

    @Published var protectEditorSaves: Bool {
        didSet { save() }
    }

    @Published var recoverEditorDrafts: Bool {
        didSet { save() }
    }

    @Published var externalEditor: ExternalEditor {
        didSet { save() }
    }

    /// Restore each terminal's previous scrollback (as static, styled text)
    /// when the app relaunches, above the freshly started shell. Captured
    /// output is written to disk while enabled.
    @Published var restoreTerminalHistory: Bool {
        didSet { save() }
    }

    @Published var preserveTerminalSessions: Bool {
        didSet { save() }
    }

    @Published var confirmTerminalClose: Bool {
        didSet { save() }
    }

    @Published var confirmWorktreeOnClose: Bool {
        didSet { save() }
    }

    /// Ask before pasting multiline or escape-sequence text so users can
    /// inspect and edit it first. Disabled by default.
    @Published var confirmUnsafePaste: Bool {
        didSet { save() }
    }

    /// Copy terminal text to the clipboard after a pointer selection ends.
    /// Enabled by default to preserve Zshell's existing selection behavior.
    @Published var copyOnSelect: Bool {
        didSet { save() }
    }

    @Published var remotePasteUpload: Bool {
        didSet { save() }
    }

    @Published var remoteDropUpload: Bool {
        didSet { save() }
    }

    @Published var terminalRightClickAction: TerminalRightClickAction {
        didSet { save() }
    }

    @Published var focusFollowsMouse: Bool {
        didSet { save() }
    }

    /// Alpha of each main workspace window. With blur, the same value blends
    /// the terminal's theme background over the native behind-window material.
    @Published var terminalBackgroundOpacity: Double {
        didSet { save() }
    }

    @Published var terminalBackgroundBlur: Bool {
        didSet { save() }
    }

    @Published var terminalPaddingColor: TerminalPaddingColor {
        didSet { save() }
    }

    var effectiveTerminalBackgroundOpacity: Double {
        NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
            ? Self.defaultTerminalBackgroundOpacity
            : terminalBackgroundOpacity
    }

    var isTerminalBackgroundTranslucent: Bool {
        effectiveTerminalBackgroundOpacity < Self.defaultTerminalBackgroundOpacity
    }

    var isTerminalBackgroundBlurActive: Bool {
        isTerminalBackgroundTranslucent && terminalBackgroundBlur
    }

    /// Minimum runtime, in seconds, a command must reach before its pane's zsh
    /// shell integration asks Zshell to post a completion notification. Zero
    /// disables it. Persisted as `terminal.notify-finish-seconds`; the shell
    /// integration shim is written when a pane is created, so changes reach
    /// terminals opened afterwards.
    @Published var notifyFinishSeconds: Int {
        didSet { save() }
    }

    /// Notify when a command exits with a failure, regardless of runtime.
    /// Persisted as `terminal.notify-on-error`; shares the shim plumbing and
    /// the new-terminals-only caveat with ``notifyFinishSeconds``.
    @Published var notifyOnError: Bool {
        didSet { save() }
    }

    @Published var quickTerminalEnabled: Bool {
        didSet {
            guard quickTerminalEnabled != oldValue, !isApplyingConfig else { return }
            GlobalTerminalOverlay.shared.reloadHotkey()
            save()
        }
    }

    /// Initial area and translucency for the global quick terminal. Per-use
    /// adjustments stay with the overlay rather than changing these defaults.
    @Published var quickTerminalSize: Double {
        didSet { save() }
    }

    @Published var quickTerminalOpacity: Double {
        didSet { save() }
    }

    @Published var quickTerminalShortcut: QuickTerminalShortcut {
        didSet { save() }
    }

    @Published var quickTerminalMode: QuickTerminalMode {
        didSet { save() }
    }

    @Published var commandPaletteEnabled: Bool {
        didSet { save() }
    }

    /// Remapped menu shortcuts for the core commands in ``AppCommand``. Only
    /// bindings that differ from the command's default are stored, so the
    /// dictionary doubles as the "not at defaults" signal; menus read the
    /// effective binding through ``commandShortcut(for:)``.
    @Published var commandShortcuts: [AppCommand: CommandShortcut] {
        didSet { if commandShortcuts != oldValue { save() } }
    }

    @Published private(set) var unboundCommandShortcuts: Set<AppCommand> {
        didSet { if unboundCommandShortcuts != oldValue { save() } }
    }

    @Published private(set) var disabledCommands: Set<AppCommand> {
        didSet { if disabledCommands != oldValue { save() } }
    }

    /// Keep the active pane visible in split and zoomed layouts without changing
    /// any terminal surface's own focus or rendering behavior.
    @Published var showPaneFocusRing: Bool {
        didSet { save() }
    }

    @Published var paneFocusRingOpacity: Double {
        didSet { save() }
    }

    /// Dim inactive panes in split layouts so the active pane stands out
    /// without altering any terminal backend's Metal render path.
    @Published var dimUnfocusedSplits: Bool {
        didSet { save() }
    }

    @Published var unfocusedSplitDimOpacity: Double {
        didSet {
            let value = Self.validUnfocusedSplitDimOpacity(unfocusedSplitDimOpacity)
            if unfocusedSplitDimOpacity != value {
                unfocusedSplitDimOpacity = value
                return
            }
            save()
        }
    }

    /// Link Zshell's shared coordination skill plus the native lifecycle
    /// integrations whose provider APIs provide semantic turn events. Other
    /// agents retain process recognition without inferred progress state.
    @Published private(set) var aiEnabled: Bool {
        didSet { save() }
    }

    @Published var resumeAgentConversations: Bool {
        didSet { save() }
    }

    @Published var customAgentRecognitionRules: Bool {
        didSet {
            save()
            if customAgentRecognitionRules != oldValue { AgentAutomationMonitor.shared.recognitionSettingsChanged() }
        }
    }

    @Published var agentScreenInference: Bool {
        didSet {
            save()
            if agentScreenInference != oldValue { AgentAutomationMonitor.shared.recognitionSettingsChanged(invalidateAliases: false) }
        }
    }

    @Published var notifyOnAgentAttention: Bool {
        didSet { save() }
    }

    @Published var notifyOnAgentCompletion: Bool {
        didSet { save() }
    }

    /// Which emulator drives terminal panes. Only ever holds a backend this
    /// build ships a surface for — see `TerminalBackend` — and a session binds
    /// its backend at creation, so a change here reaches terminals opened
    /// afterwards rather than live ones.
    @Published var terminalBackend: TerminalBackend {
        didSet { save() }
    }

    @Published private(set) var terminalTerm: String {
        didSet { save() }
    }

    @Published private(set) var terminalTermIsInvalid = false

    /// Full executable path and argument text used by terminals opened after a
    /// settings change. An empty program keeps the account login shell.
    @Published var terminalStartupProgram: String {
        didSet { save() }
    }

    @Published var terminalStartupArguments: String {
        didSet { save() }
    }

    @Published var newSessionDirectoryPolicy: NewSessionDirectoryPolicy {
        didSet { save() }
    }

    @Published var newSessionCustomDirectory: String {
        didSet { save() }
    }

    @Published var browserContentBlocking: Bool {
        didSet { save() }
    }

    @Published var browserFilterLists: String {
        didSet { save() }
    }

    @Published var browserAccessEnabled: Bool {
        didSet { save() }
    }

    @Published var browserAccessInterface: String {
        didSet { save() }
    }

    @Published var browserAccessPort: Int {
        didSet { save() }
    }

    /// Proxy for Git and GitHub CLI traffic. Terminals opened afterwards pass
    /// it to Git only; already running shells keep their environment.
    @Published var gitProxyEnabled: Bool {
        didSet { applyGitProxy(); save() }
    }

    @Published var gitProxyAddress: String {
        didSet { applyGitProxy(); save() }
    }

    @Published var showPullRequestStatus: Bool {
        didSet { save() }
    }

    @Published var automaticallyApplyTerminalProfiles: Bool {
        didSet { save() }
    }

    @Published var terminalProfiles: [TerminalProfile] {
        didSet { save() }
    }

    private init() {
        let savedLanguage = AppLanguage.saved
        language = savedLanguage

        let existing = TOML.parse(at: Self.configURL)
        let toml = existing ?? Self.legacyDefaults()
        applicationIcon =
            ApplicationIcon(
                rawValue: toml["app-icon"]?.string ?? ""
            ) ?? .defaultIcon
        applicationPresence =
            ApplicationPresence(
                rawValue: toml["app-presence"]?.string ?? ""
            ) ?? .dockOnly
        keepAwakeMode = KeepAwakeMode(persisted: toml["keep-awake"]?.string)
        theme = toml["theme"]?.string.flatMap(AppTheme.init(rawValue:)) ?? .system
        themeDark = Self.knownTheme(
            toml["theme-dark"]?.string,
            dark: true,
            fallback: Theme.defaultDarkThemeName
        )
        themeLight = Self.knownTheme(
            toml["theme-light"]?.string,
            dark: false,
            fallback: Theme.defaultLightThemeName
        )
        terminalThemeOnly = toml["terminal.theme-only"]?.bool ?? false
        terminalMinimumContrast = TerminalContrast.validatedMinimumRatio(
            toml["terminal.minimum-contrast"]?.double ?? TerminalContrast.defaultMinimumRatio
        )
        fontFamily = toml["font-family"]?.string ?? ""
        let features = toml["terminal.font-features"]?.string ?? ""
        fontFeatures = TerminalFontFeatures.parse(features) != nil ? features : ""
        fontLigatures = toml["terminal.font-ligatures"]?.bool ?? true
        fontFallbackFamily = toml["terminal.font-fallback-family"]?.string ?? ""
        let size = toml["font-size"]?.double ?? Self.defaultFontSize
        fontSize = Self.fontSizeRange.contains(size) ? size : Self.defaultFontSize
        let sidebarSize =
            toml["sidebar.font-size"]?.double
            ?? Self.defaultSidebarFontSize
        sidebarFontSize =
            Self.sidebarFontSizeRange.contains(sidebarSize)
            ? sidebarSize
            : Self.defaultSidebarFontSize
        sidebarDoubleClickNewSession = toml["sidebar.double-click-new-session"]?.bool ?? true
        sortProjectsByUsage = toml["workspace.sort-projects-by-usage"]?.bool ?? false
        sortTabsByUsage = toml["workspace.sort-tabs-by-usage"]?.bool ?? false
        let interfaceScale =
            toml["interface.scale"]?.double
            ?? Self.defaultInterfaceScale
        self.interfaceScale =
            Self.interfaceScaleRange.contains(interfaceScale)
            ? interfaceScale
            : Self.defaultInterfaceScale
        toolbarVisibility =
            ToolbarVisibility(
                rawValue: toml["toolbar.visibility"]?.string ?? ""
            ) ?? Self.defaultToolbarVisibility
        fontThicken =
            toml["terminal.font-thicken"]?.bool
            ?? toml["font-thicken"]?.bool
            ?? false
        let thickenStrength =
            toml["terminal.font-thicken-strength"]?.double
            ?? Double(Self.defaultFontThickenStrength)
        fontThickenStrength =
            Self.fontThickenStrengthRange.contains(thickenStrength)
            ? Int(thickenStrength.rounded())
            : Self.defaultFontThickenStrength
        let lineHeight =
            toml["terminal.line-height"]?.double
            ?? Self.defaultTerminalLineHeight
        terminalLineHeight =
            Self.terminalLineHeightRange.contains(lineHeight)
            ? lineHeight
            : Self.defaultTerminalLineHeight
        mouseScrollMultiplier = TerminalScrollSettings.validMultiplier(toml["terminal.mouse-scroll-multiplier"]?.double)
        trackpadScrollMultiplier = TerminalScrollSettings.validMultiplier(toml["terminal.trackpad-scroll-multiplier"]?.double)
        terminalCellWidth = Self.validTerminalCellWidth(
            toml["terminal.cell-width"]?.double ?? Self.defaultTerminalCellWidth
        )
        cursorShape =
            TerminalCursorShape(
                rawValue: toml["terminal.cursor-shape"]?.string ?? ""
            ) ?? .bar
        cursorBlinking = toml["terminal.cursor-blinking"]?.bool ?? true
        macosOptionAsAlt = toml["terminal.macos-option-as-alt"]?.bool ?? false
        // Older configs omitted these preferences when disabled, so only a
        // new config adopts their enabled defaults.
        vimCommandHints = toml["terminal.vim-command-hints"]?.bool ?? (existing == nil)
        shellCompletions = toml["terminal.shell-completions"]?.bool ?? true
        commandHistoryEnabled = toml["terminal.command-history"]?.bool ?? true
        terminalOutputTriggers = .init(toml)
        terminalTextHints = toml["terminal.text-hints"]?.bool ?? true
        promptQueueEnabled = toml["terminal.prompt-queue-enabled"]?.bool ?? true
        promptQueueAutoDispatch = toml["terminal.prompt-queue-auto-dispatch"]?.bool ?? false
        terminalBell = toml["terminal.bell"]?.bool ?? true
        shiftEnterNewline = toml["terminal.shift-enter-newline"]?.bool ?? true
        wrapLines = toml["editor.wrap-lines"]?.bool ?? true
        diffWrapLines = toml["editor.diff-wrap-lines"]?.bool ?? true
        fileTreeDragImport = toml["files.drag-import"]?.bool ?? true
        remoteFileWritesEnabled = toml["files.remote-write-enabled"]?.bool ?? true
        protectEditorSaves = toml["editor.protect-saves"]?.bool ?? true
        recoverEditorDrafts = toml["editor.recover-drafts"]?.bool ?? true
        externalEditor = ExternalEditor.persisted(
            toml["editor.external-editor"]?.string
        )
        restoreTerminalHistory = toml["terminal.restore-history"]?.bool ?? (existing == nil)
        preserveTerminalSessions = toml["terminal.preserve-sessions"]?.bool ?? false
        confirmTerminalClose = toml["terminal.confirm-close"]?.bool ?? false
        confirmWorktreeOnClose = toml["terminal.confirm-worktree-on-close"]?.bool ?? false
        confirmUnsafePaste = toml["terminal.confirm-unsafe-paste"]?.bool ?? false
        copyOnSelect = toml["terminal.copy-on-select"]?.bool ?? true
        remotePasteUpload = toml["terminal.remote-paste-upload"]?.bool ?? true
        remoteDropUpload = toml["terminal.remote-drop-upload"]?.bool ?? true
        terminalRightClickAction = TerminalRightClickAction(rawValue: toml["terminal.right-click-action"]?.string ?? "") ?? .contextMenu
        focusFollowsMouse = toml["terminal.focus-follows-mouse"]?.bool ?? false
        let terminalBackgroundOpacity =
            toml["terminal.background-opacity"]?.double
            ?? Self.defaultTerminalBackgroundOpacity
        self.terminalBackgroundOpacity =
            Self.terminalBackgroundOpacityRange.contains(
                terminalBackgroundOpacity
            ) ? terminalBackgroundOpacity : Self.defaultTerminalBackgroundOpacity
        terminalBackgroundBlur =
            toml["terminal.background-blur"]?.bool
            ?? Self.defaultTerminalBackgroundBlur
        terminalPaddingColor =
            toml["terminal.padding-color"]?.string
            .flatMap(TerminalPaddingColor.init(rawValue:)) ?? Self.defaultTerminalPaddingColor
        let notifySeconds = toml["terminal.notify-finish-seconds"]?.double ?? 0
        let notifyChoice = Self.notifyFinishChoice(notifySeconds)
        notifyFinishSeconds =
            Self.notifyFinishSecondChoices.contains(notifyChoice)
            ? notifyChoice : 0
        notifyOnError = toml["terminal.notify-on-error"]?.bool ?? (existing == nil)
        quickTerminalEnabled = toml["quick-terminal.enabled"]?.bool ?? true
        let quickTerminalSize =
            toml["quick-terminal.size"]?.double
            ?? Self.defaultQuickTerminalSize
        self.quickTerminalSize =
            Self.quickTerminalSizeRange.contains(quickTerminalSize)
            ? quickTerminalSize
            : Self.defaultQuickTerminalSize
        let quickTerminalOpacity =
            toml["quick-terminal.opacity"]?.double
            ?? Self.defaultQuickTerminalOpacity
        self.quickTerminalOpacity =
            Self.quickTerminalOpacityRange.contains(quickTerminalOpacity)
            ? quickTerminalOpacity
            : Self.defaultQuickTerminalOpacity
        quickTerminalShortcut =
            QuickTerminalShortcut(
                persistedValue: toml["quick-terminal.shortcut"]?.string
            ) ?? Self.defaultQuickTerminalShortcut
        quickTerminalMode = QuickTerminalMode(rawValue: toml["quick-terminal.mode"]?.string ?? "") ?? .reuse
        commandPaletteEnabled = toml["command-palette.enabled"]?.bool ?? true
        commandShortcuts = Self.parseCommandShortcuts(toml)
        unboundCommandShortcuts = Self.parseUnboundCommandShortcuts(toml)
        disabledCommands = Self.parseDisabledCommands(toml)
        showPaneFocusRing = toml["panes.show-focus-ring"]?.bool ?? true
        let paneFocusRingOpacity =
            toml["panes.focus-ring-opacity"]?.double
            ?? Self.defaultPaneFocusRingOpacity
        self.paneFocusRingOpacity =
            Self.paneFocusRingOpacityRange.contains(
                paneFocusRingOpacity
            ) ? paneFocusRingOpacity : Self.defaultPaneFocusRingOpacity
        dimUnfocusedSplits =
            toml["panes.dim-unfocused-splits"]?.bool ?? Self.defaultDimUnfocusedSplits
        unfocusedSplitDimOpacity = Self.validUnfocusedSplitDimOpacity(
            toml["panes.unfocused-split-dim-opacity"]?.double
        )
        aiEnabled = toml["ai.enabled"]?.bool ?? true
        resumeAgentConversations = toml["ai.resume-conversations"]?.bool ?? true
        customAgentRecognitionRules = toml["ai.custom-recognition-rules"]?.bool ?? true
        agentScreenInference = toml["ai.screen-inference"]?.bool ?? true
        notifyOnAgentAttention = toml["ai.notify-on-attention"]?.bool ?? true
        notifyOnAgentCompletion = toml["ai.notify-on-completion"]?.bool ?? true
        terminalBackend = TerminalBackend(persisted: toml["terminal.backend"]?.string)
        let term = toml["terminal.term"]?.string
        terminalTerm =
            term.flatMap { TerminalLaunchSettings.isValidTermName($0) ? $0 : nil }
            ?? TerminalLaunchSettings.defaultTerm
        terminalTermIsInvalid =
            toml["terminal.term"] != nil
            && !TerminalLaunchSettings.isValidTermName(term ?? "")
        terminalStartupProgram = toml["terminal.startup-program"]?.string ?? ""
        terminalStartupArguments = toml["terminal.startup-arguments"]?.string ?? ""
        newSessionDirectoryPolicy = NewSessionDirectoryPolicy(persisted: toml["terminal.new-session-directory"]?.string)
        newSessionCustomDirectory = toml["terminal.custom-directory"]?.string ?? ""
        browserContentBlocking = toml["browser.content-blocking"]?.bool ?? true
        browserFilterLists = toml["browser.filter-lists"]?.string ?? BrowserFilterSource.defaults
        browserAccessEnabled = toml["browser-access.enabled"]?.bool ?? false
        browserAccessInterface = toml["browser-access.interface"]?.string ?? "loopback"
        let accessPort = toml["browser-access.port"]?.double ?? 7443
        browserAccessPort = (1024 ... 65_535).contains(accessPort) && accessPort.rounded() == accessPort ? Int(accessPort) : 7443
        gitProxyEnabled = toml["git.proxy-enabled"]?.bool ?? GitProxy.defaultEnabled
        gitProxyAddress = toml["git.proxy"]?.string ?? GitProxy.defaultAddress
        showPullRequestStatus = toml["git.pull-request-status"]?.bool ?? true
        automaticallyApplyTerminalProfiles = toml["terminal.auto-profiles"]?.bool ?? true
        terminalProfiles = TerminalProfile.read(toml)
        TerminalOutputTriggers.shared.replaceRules(terminalOutputTriggers)
        applyGitProxy()
        applyAppearance()
        applyApplicationIcon()
        reloadThemeSelection()
        if existing == nil { save() }
        configMonitor.start { [weak self] text, revision in
            let parsed = TOML.parseStrictly(text: text)
            guard parsed.malformed == nil else { return }
            Task { @MainActor [weak self] in
                guard let self, self.configMonitor.isCurrent(revision) else { return }
                self.applyConfig(parsed.values)
            }
        }
        configTerminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [configMonitor] _ in
            configMonitor.flush()
        }
    }

    static func paneFocusRingOpacityMatchesDefault(_ value: Double) -> Bool {
        Int((value * 100).rounded())
            == Int((defaultPaneFocusRingOpacity * 100).rounded())
    }

    static func validUnfocusedSplitDimOpacity(_ value: Double?) -> Double {
        guard let value, value.isFinite, unfocusedSplitDimOpacityRange.contains(value) else {
            return defaultUnfocusedSplitDimOpacity
        }
        return value
    }

    static func unfocusedSplitDimOpacityMatchesDefault(_ value: Double) -> Bool {
        value.isFinite
            && Int((value * 100).rounded())
                == Int((defaultUnfocusedSplitDimOpacity * 100).rounded())
    }

    private static func notifyFinishChoice(_ seconds: Double) -> Int {
        guard seconds.isFinite, seconds >= 0, seconds < 61 else { return 0 }
        let choice = Int(seconds)
        return notifyFinishSecondChoices.contains(choice) ? choice : 0
    }

    /// Pushes the current names into `Theme`, which resolves and caches the
    /// definitions. Called from `init` because `didSet` doesn't run there.
    private func reloadThemeSelection() {
        Theme.reloadSelection(
            light: themeLight,
            dark: themeDark,
            terminalOnly: terminalThemeOnly
        )
    }

    /// A saved shared-theme name, or `fallback` when it is absent or no longer
    /// part of the cross-backend catalog, so Settings never shows an empty
    /// selection after upgrading from the larger Ghostty-only list.
    private static func knownTheme(
        _ name: String?, dark: Bool, fallback: String
    ) -> String {
        guard let name, Theme.isCommonTheme(named: name, dark: dark) else {
            return fallback
        }
        return name
    }

    /// Overrides the app-wide appearance so every window — and the terminal
    /// theme, which reads `NSApp.effectiveAppearance` — follows the choice.
    /// Called from `init` because `didSet` doesn't run during initialization.
    func applyAppearance() {
        NSApp?.appearance = theme.nsAppearance
    }

    /// Applies only to the running process. Assigning nil restores the app
    /// icon compiled for this build, preserving the separate Debug identity.
    func applyApplicationIcon() {
        guard let application = NSApp else { return }
        guard let resourceName = applicationIcon.resourceName else {
            application.applicationIconImage = nil
            return
        }
        guard let image = applicationIcon.bundledImage() else {
            NSLog("zshell: missing application icon resource \(resourceName).icns")
            return
        }
        application.applicationIconImage = image
    }

    func resetFont() {
        fontFamily = ""
        fontFeatures = ""
        fontLigatures = true
        fontFallbackFamily = ""
        fontSize = Self.defaultFontSize
        sidebarFontSize = Self.defaultSidebarFontSize
        interfaceScale = Self.defaultInterfaceScale
        fontThicken = false
        fontThickenStrength = Self.defaultFontThickenStrength
        terminalLineHeight = Self.defaultTerminalLineHeight
        terminalCellWidth = Self.defaultTerminalCellWidth
    }

    /// Whether every setting ``resetToDefaults()`` touches already holds its
    /// default, so Settings can disable the reset button.
    var isAtDefaults: Bool {
        applicationIcon == .defaultIcon
            && applicationPresence == .dockOnly
            && keepAwakeMode == .off
            && fontFamily.isEmpty
            && fontFeatures.isEmpty
            && fontLigatures
            && fontFallbackFamily.isEmpty
            && fontSize == Self.defaultFontSize
            && sidebarFontSize == Self.defaultSidebarFontSize
            && sidebarDoubleClickNewSession
            && !sortProjectsByUsage
            && !sortTabsByUsage
            && interfaceScale == Self.defaultInterfaceScale
            && !fontThicken
            && fontThickenStrength == Self.defaultFontThickenStrength
            && terminalLineHeight == Self.defaultTerminalLineHeight
            && mouseScrollMultiplier == Self.defaultTerminalScrollMultiplier
            && trackpadScrollMultiplier == Self.defaultTerminalScrollMultiplier
            && terminalCellWidth == Self.defaultTerminalCellWidth
            && language == .system
            && theme == .system
            && themeDark == Theme.defaultDarkThemeName
            && themeLight == Theme.defaultLightThemeName
            && !terminalThemeOnly
            && terminalMinimumContrast == TerminalContrast.defaultMinimumRatio
            && toolbarVisibility == Self.defaultToolbarVisibility
            && cursorShape == .bar
            && cursorBlinking
            && !macosOptionAsAlt
            && terminalBell
            && vimCommandHints
            && shellCompletions
            && commandHistoryEnabled
            && terminalOutputTriggers == .init()
            && terminalTextHints
            && promptQueueEnabled
            && !promptQueueAutoDispatch
            && shiftEnterNewline
            && wrapLines
            && diffWrapLines
            && fileTreeDragImport
            && remoteFileWritesEnabled
            && protectEditorSaves
            && recoverEditorDrafts
            && externalEditor == .systemDefault
            && restoreTerminalHistory
            && !preserveTerminalSessions
            && !confirmTerminalClose
            && !confirmWorktreeOnClose
            && !confirmUnsafePaste
            && copyOnSelect
            && remotePasteUpload
            && remoteDropUpload
            && terminalRightClickAction == .contextMenu
            && !focusFollowsMouse
            && terminalBackgroundOpacity == Self.defaultTerminalBackgroundOpacity
            && terminalBackgroundBlur == Self.defaultTerminalBackgroundBlur
            && terminalPaddingColor == Self.defaultTerminalPaddingColor
            && notifyFinishSeconds == 0
            && notifyOnError
            && quickTerminalEnabled
            && quickTerminalSize == Self.defaultQuickTerminalSize
            && quickTerminalOpacity == Self.defaultQuickTerminalOpacity
            && quickTerminalShortcut == Self.defaultQuickTerminalShortcut
            && quickTerminalMode == .reuse
            && commandPaletteEnabled
            && commandShortcuts.isEmpty
            && unboundCommandShortcuts.isEmpty
            && disabledCommands.isEmpty
            && showPaneFocusRing
            && Self.paneFocusRingOpacityMatchesDefault(paneFocusRingOpacity)
            && dimUnfocusedSplits == Self.defaultDimUnfocusedSplits
            && Self.unfocusedSplitDimOpacityMatchesDefault(unfocusedSplitDimOpacity)
            && aiEnabled
            && resumeAgentConversations
            && customAgentRecognitionRules
            && agentScreenInference
            && notifyOnAgentAttention
            && notifyOnAgentCompletion
            && terminalBackend == .fallback
            && terminalTerm == TerminalLaunchSettings.defaultTerm
            && !terminalTermIsInvalid
            && terminalStartupProgram.isEmpty
            && terminalStartupArguments.isEmpty
            && newSessionDirectoryPolicy == .current
            && newSessionCustomDirectory.isEmpty
            && browserContentBlocking
            && browserFilterLists == BrowserFilterSource.defaults
            && !browserAccessEnabled && browserAccessInterface == "loopback" && browserAccessPort == 7443
            && gitProxyEnabled == GitProxy.defaultEnabled
            && gitProxyAddress == GitProxy.defaultAddress
            && showPullRequestStatus
            && automaticallyApplyTerminalProfiles
            && terminalProfiles.isEmpty
    }

    func resetToDefaults() {
        let oldIcon = applicationIcon
        let oldTheme = theme
        let oldThemeDark = themeDark
        let oldThemeLight = themeLight
        let oldTerminalThemeOnly = terminalThemeOnly
        applyDefaultValues()
        if applicationIcon != oldIcon { applyApplicationIcon() }
        if theme != oldTheme { applyAppearance() }
        if themeDark != oldThemeDark || themeLight != oldThemeLight
            || terminalThemeOnly != oldTerminalThemeOnly
        {
            reloadThemeSelection()
        }
        GlobalTerminalOverlay.shared.reloadHotkey()
        save()
    }

    private func applyDefaultValues() {
        // Suppress per-property saves while resetting so we serialize and persist once.
        isApplyingConfig = true
        defer { isApplyingConfig = false }
        applicationIcon = .defaultIcon
        applicationPresence = .dockOnly
        keepAwakeMode = .off
        resetFont()
        sidebarDoubleClickNewSession = true
        sortProjectsByUsage = false
        sortTabsByUsage = false
        language = .system
        theme = .system
        themeDark = Theme.defaultDarkThemeName
        themeLight = Theme.defaultLightThemeName
        terminalThemeOnly = false
        terminalMinimumContrast = TerminalContrast.defaultMinimumRatio
        toolbarVisibility = Self.defaultToolbarVisibility
        cursorShape = .bar
        cursorBlinking = true
        macosOptionAsAlt = false
        mouseScrollMultiplier = Self.defaultTerminalScrollMultiplier
        trackpadScrollMultiplier = Self.defaultTerminalScrollMultiplier
        terminalBell = true
        vimCommandHints = true
        shellCompletions = true
        commandHistoryEnabled = true
        assign(\.terminalOutputTriggers, .init())
        terminalTextHints = true
        promptQueueEnabled = true
        promptQueueAutoDispatch = false
        shiftEnterNewline = true
        wrapLines = true
        diffWrapLines = true
        fileTreeDragImport = true
        remoteFileWritesEnabled = true
        protectEditorSaves = true
        recoverEditorDrafts = true
        externalEditor = .systemDefault
        restoreTerminalHistory = true
        preserveTerminalSessions = false
        confirmTerminalClose = false
        confirmWorktreeOnClose = false
        confirmUnsafePaste = false
        copyOnSelect = true
        remotePasteUpload = true
        remoteDropUpload = true
        terminalRightClickAction = .contextMenu
        focusFollowsMouse = false
        terminalBackgroundOpacity = Self.defaultTerminalBackgroundOpacity
        terminalBackgroundBlur = Self.defaultTerminalBackgroundBlur
        terminalPaddingColor = Self.defaultTerminalPaddingColor
        notifyFinishSeconds = 0
        notifyOnError = true
        quickTerminalEnabled = true
        quickTerminalSize = Self.defaultQuickTerminalSize
        quickTerminalOpacity = Self.defaultQuickTerminalOpacity
        quickTerminalShortcut = Self.defaultQuickTerminalShortcut
        quickTerminalMode = .reuse
        commandPaletteEnabled = true
        resetCommandShortcuts()
        disabledCommands = []
        showPaneFocusRing = true
        paneFocusRingOpacity = Self.defaultPaneFocusRingOpacity
        dimUnfocusedSplits = Self.defaultDimUnfocusedSplits
        unfocusedSplitDimOpacity = Self.defaultUnfocusedSplitDimOpacity
        if !aiEnabled {
            do {
                try setAIEnabled(true)
            } catch {
                NSLog("zshell: failed to enable AI support: \(error)")
            }
        }
        terminalBackend = .fallback
        setTerminalTerm(TerminalLaunchSettings.defaultTerm)
        terminalStartupProgram = ""
        terminalStartupArguments = ""
        newSessionDirectoryPolicy = .current
        newSessionCustomDirectory = ""
        terminalProfiles = []
        browserContentBlocking = true
        browserFilterLists = BrowserFilterSource.defaults
        browserAccessEnabled = false
        browserAccessInterface = "loopback"
        browserAccessPort = 7443
        gitProxyEnabled = GitProxy.defaultEnabled
        gitProxyAddress = GitProxy.defaultAddress
        resumeAgentConversations = true
        customAgentRecognitionRules = true
        agentScreenInference = true
        notifyOnAgentAttention = true
        notifyOnAgentCompletion = true
        showPullRequestStatus = true
        automaticallyApplyTerminalProfiles = true
    }

    /// The effective shortcut for a command: its recorded binding, or the
    /// shipped default when the user hasn't remapped it.
    func commandShortcut(for command: AppCommand) -> CommandShortcut {
        resolvedCommandShortcut(for: command) ?? .unbound
    }

    func resolvedCommandShortcut(for command: AppCommand) -> CommandShortcut? {
        guard !unboundCommandShortcuts.contains(command) else { return nil }
        return commandShortcuts[command] ?? command.defaultShortcut
    }

    func matches(_ event: NSEvent, command: AppCommand) -> Bool {
        isCommandEnabled(command) && resolvedCommandShortcut(for: command)?.matches(event) == true
    }

    func applyCommandShortcut(to item: NSMenuItem, for command: AppCommand) {
        let shortcut = isCommandEnabled(command) ? resolvedCommandShortcut(for: command) : nil
        let key = shortcut.map { String($0.character) } ?? ""
        let modifiers = shortcut?.modifiers ?? []
        if item.keyEquivalent != key { item.keyEquivalent = key }
        if item.keyEquivalentModifierMask != modifiers { item.keyEquivalentModifierMask = modifiers }
    }

    func configureCommandMenuItem(_ item: NSMenuItem, for command: AppCommand, available: Bool = true) {
        if item.title != command.title { item.title = command.title }
        applyCommandShortcut(to: item, for: command)
        let enabled = available && isCommandEnabled(command)
        if item.isEnabled != enabled { item.isEnabled = enabled }
    }

    func isCommandEnabled(_ command: AppCommand) -> Bool {
        switch command {
        case .commandPalette: commandPaletteEnabled
        case .togglePromptQueue: promptQueueEnabled
        case .terminalTextHints: terminalTextHints
        case .terminalOutputTriggers: terminalOutputTriggers.enabled
        case .copyTerminalHint, .openTerminalHint: terminalTextHints && !disabledCommands.contains(command)
        default: !disabledCommands.contains(command)
        }
    }

    func setCommandEnabled(_ enabled: Bool, for command: AppCommand) {
        switch command {
        case .commandPalette: if commandPaletteEnabled != enabled { commandPaletteEnabled = enabled }
        case .togglePromptQueue: if promptQueueEnabled != enabled { promptQueueEnabled = enabled }
        case .terminalTextHints: if terminalTextHints != enabled { terminalTextHints = enabled }
        case .terminalOutputTriggers: setTerminalOutputTriggersEnabled(enabled)
        default:
            if enabled { disabledCommands.remove(command) } else { disabledCommands.insert(command) }
        }
    }

    func setTerminalOutputTriggersEnabled(_ enabled: Bool) {
        guard terminalOutputTriggers.enabled != enabled else { return }
        terminalOutputTriggers = terminalOutputTriggers.withEnabled(enabled)
    }

    /// Why a recorded shortcut can't be applied. A chord bound to another core
    /// command is refused, and so is one matching the Quick Terminal's global
    /// hotkey — that hotkey is registered system-wide and would swallow the
    /// menu chord before Zshell ever saw it.
    enum CommandShortcutConflict: Equatable {
        case command(AppCommand)
        case quickTerminal
        case reserved(String)
        case invalid
    }

    /// Applies a recorded shortcut to a command, returning the conflict when
    /// the chord is already taken (the caller keeps the old binding).
    /// Restoring a command's default simply removes its override.
    @discardableResult
    func setCommandShortcut(
        _ shortcut: CommandShortcut?, for command: AppCommand
    ) -> CommandShortcutConflict? {
        guard command.supportsShortcut else { return shortcut == nil ? nil : .invalid }
        if shortcut == command.defaultShortcut {
            return restoreDefaultCommandShortcut(for: command)
        }
        if let shortcut, let conflict = commandShortcutConflict(shortcut, excluding: command) { return conflict }
        if let shortcut {
            unboundCommandShortcuts.remove(command)
            if shortcut == command.defaultShortcut {
                commandShortcuts[command] = nil
            } else {
                commandShortcuts[command] = shortcut
            }
        } else {
            commandShortcuts[command] = nil
            if command.defaultShortcut != nil { unboundCommandShortcuts.insert(command) }
        }
        return nil
    }

    func commandShortcutConflict(_ shortcut: CommandShortcut, excluding command: AppCommand? = nil) -> CommandShortcutConflict? {
        guard shortcut.isValid else { return .invalid }
        // Reserve the global chord even while Quick Terminal is disabled so
        // re-enabling it cannot swallow a core command's shortcut.
        if let keyCode = shortcut.ansiKeyCode,
            keyCode == quickTerminalShortcut.keyCode,
            shortcut.carbonModifiers == quickTerminalShortcut.modifiers
        {
            return .quickTerminal
        }
        if let other = AppCommand.allCases.first(where: {
            $0 != command && resolvedCommandShortcut(for: $0) == shortcut
        }) {
            return .command(other)
        }
        if ("123456789".contains(shortcut.character)), shortcut.modifiers == .command { return .command(.switchProject) }
        if ("123456789".contains(shortcut.character)), shortcut.modifiers == .control { return .command(.switchTab) }
        if let reserved = Self.reservedCommandShortcuts.first(where: { $0.shortcut == shortcut }) {
            return .reserved(reserved.title)
        }
        return nil
    }

    func quickTerminalShortcutConflict(_ shortcut: QuickTerminalShortcut) -> CommandShortcutConflict? {
        if let command = AppCommand.allCases.first(where: {
            guard let binding = resolvedCommandShortcut(for: $0) else { return false }
            return binding.ansiKeyCode.map(UInt32.init) == shortcut.keyCode && binding.carbonModifiers == shortcut.modifiers
        }) {
            return .command(command)
        }
        if let reserved = Self.reservedCommandShortcuts.first(where: {
            $0.shortcut.ansiKeyCode.map(UInt32.init) == shortcut.keyCode && $0.shortcut.carbonModifiers == shortcut.modifiers
        }) {
            return .reserved(reserved.title)
        }
        for character in "123456789" where QuickTerminalShortcut.keyCode(for: character) == shortcut.keyCode {
            if shortcut.modifiers == CommandShortcut(character: character, modifiers: .command).carbonModifiers {
                return .command(.switchProject)
            }
            if shortcut.modifiers == CommandShortcut(character: character, modifiers: .control).carbonModifiers {
                return .command(.switchTab)
            }
        }
        return nil
    }

    private static var reservedCommandShortcuts: [(shortcut: CommandShortcut, title: String)] {
        [
            (.init(character: ",", modifiers: .command), String(localized: "Settings…")),
            (
                .init(character: "q", modifiers: .command),
                String(localized: "Quit \(Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Zshell")")
            ),
            (.init(character: "h", modifiers: .command), String(localized: "Hide")),
            (.init(character: "h", modifiers: [.command, .option]), String(localized: "Hide Others")),
            (.init(character: "m", modifiers: .command), String(localized: "Minimize")),
            (.init(character: "z", modifiers: .command), String(localized: "Undo")),
            (.init(character: "z", modifiers: [.command, .shift]), String(localized: "Redo")),
            (.init(character: "x", modifiers: .command), String(localized: "Cut")),
            (.init(character: "c", modifiers: .command), String(localized: "Copy")),
            (.init(character: "v", modifiers: .command), String(localized: "Paste")),
            (.init(character: "a", modifiers: .command), String(localized: "Select All")),
            (.init(character: "f", modifiers: [.command, .control]), String(localized: "Enter Full Screen")),
            (.init(character: "?", modifiers: .command), String(localized: "Help")),
            (.init(character: "\u{f70d}", modifiers: .shift), String(localized: "Show Terminal Context Menu")),
        ]
    }

    @discardableResult
    func restoreDefaultCommandShortcut(for command: AppCommand) -> CommandShortcutConflict? {
        if let shortcut = command.defaultShortcut, let conflict = commandShortcutConflict(shortcut, excluding: command) {
            switch conflict {
            case .reserved: break
            default: return conflict
            }
        }
        commandShortcuts[command] = nil
        unboundCommandShortcuts.remove(command)
        return nil
    }

    /// Clears every override, restoring all menu shortcuts to their shipped
    /// bindings.
    func resetCommandShortcuts() {
        commandShortcuts = [:]
        unboundCommandShortcuts = []
    }

    /// Overrides from the `shortcuts.<command>` keys; unrecognized commands or
    /// values (a hand-edited config) fall back to the shipped default.
    private static func parseCommandShortcuts(
        _ toml: [String: TOML.Value]
    ) -> [AppCommand: CommandShortcut] {
        var result: [AppCommand: CommandShortcut] = [:]
        for (key, value) in toml {
            guard key.hasPrefix("shortcuts.") else { continue }
            guard let command = AppCommand.identified(by: String(key.dropFirst("shortcuts.".count))), command.supportsShortcut,
                let shortcut = CommandShortcut(persistedValue: value.string), shortcut != command.defaultShortcut
            else { continue }
            result[command] = shortcut
        }
        let unbound = parseUnboundCommandShortcuts(toml)
        let quick = QuickTerminalShortcut(persistedValue: toml["quick-terminal.shortcut"]?.string) ?? defaultQuickTerminalShortcut
        var changed = true
        while changed {
            changed = false
            for command in AppCommand.allCases.sorted(by: { $0.rawValue < $1.rawValue }) {
                guard let shortcut = result[command] else { continue }
                let reserved =
                    reservedCommandShortcuts.contains { $0.shortcut == shortcut }
                    || ("123456789".contains(shortcut.character) && [NSEvent.ModifierFlags.command, .control].contains(shortcut.modifiers))
                    || (shortcut.ansiKeyCode.map(UInt32.init) == quick.keyCode && shortcut.carbonModifiers == quick.modifiers)
                let conflict = AppCommand.allCases.contains { other in
                    guard other != command, !unbound.contains(other),
                        (result[other] ?? other.defaultShortcut) == shortcut
                    else { return false }
                    return result[other] == nil || other.rawValue < command.rawValue
                }
                if reserved || conflict {
                    result[command] = nil
                    changed = true
                }
            }
        }
        return result
    }

    private static func parseUnboundCommandShortcuts(_ toml: [String: TOML.Value]) -> Set<AppCommand> {
        Set(
            toml.compactMap { key, value in
                guard key.hasPrefix("shortcuts."), value.bool == false,
                    let command = AppCommand.identified(by: String(key.dropFirst("shortcuts.".count))), command.defaultShortcut != nil
                else { return nil }
                return command
            })
    }

    private static func parseDisabledCommands(_ toml: [String: TOML.Value]) -> Set<AppCommand> {
        Set(
            toml.compactMap { key, value in
                guard key.hasPrefix("commands."), value.bool == false,
                    let command = AppCommand.identified(by: String(key.dropFirst("commands.".count))),
                    ![.commandPalette, .togglePromptQueue, .terminalTextHints, .terminalOutputTriggers].contains(command)
                else { return nil }
                return command
            })
    }

    /// Import and external edits use existing-file defaults. Language remains in
    /// UserDefaults, outside config.toml. Import persists once; a file reload
    /// never writes back while an editor may still be changing the file.
    func applyImported(_ toml: [String: TOML.Value]) {
        applyConfig(toml, defaultAIEnabled: aiEnabled)
        save()
    }

    @discardableResult
    func setTerminalTerm(_ term: String) -> Bool {
        guard TerminalLaunchSettings.isValidTermName(term) else {
            assign(\.terminalTermIsInvalid, true)
            return false
        }
        let needsSave = terminalTermIsInvalid && terminalTerm == term
        assign(\.terminalTermIsInvalid, false)
        assign(\.terminalTerm, term)
        if needsSave { save() }
        return true
    }

    private func assign<Value: Equatable>(
        _ keyPath: ReferenceWritableKeyPath<AppSettings, Value>, _ value: Value
    ) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    private func applyConfig(_ toml: [String: TOML.Value], defaultAIEnabled: Bool = true) {
        let oldIcon = applicationIcon
        let oldTheme = theme
        let oldThemeDark = themeDark
        let oldThemeLight = themeLight
        let oldTerminalThemeOnly = terminalThemeOnly
        let oldShortcut = quickTerminalShortcut
        let oldQuickTerminalEnabled = quickTerminalEnabled
        isApplyingConfig = true
        defer { isApplyingConfig = false }

        assign(
            \.applicationIcon,
            ApplicationIcon(
                rawValue: toml["app-icon"]?.string ?? ""
            ) ?? .defaultIcon)
        assign(
            \.applicationPresence,
            ApplicationPresence(
                rawValue: toml["app-presence"]?.string ?? ""
            ) ?? .dockOnly)
        assign(\.keepAwakeMode, KeepAwakeMode(persisted: toml["keep-awake"]?.string))
        assign(\.theme, toml["theme"]?.string.flatMap(AppTheme.init(rawValue:)) ?? .system)
        assign(
            \.themeDark,
            Self.knownTheme(
                toml["theme-dark"]?.string,
                dark: true,
                fallback: Theme.defaultDarkThemeName
            ))
        assign(
            \.themeLight,
            Self.knownTheme(
                toml["theme-light"]?.string,
                dark: false,
                fallback: Theme.defaultLightThemeName
            ))
        assign(\.terminalThemeOnly, toml["terminal.theme-only"]?.bool ?? false)
        assign(
            \.terminalMinimumContrast,
            TerminalContrast.validatedMinimumRatio(
                toml["terminal.minimum-contrast"]?.double ?? TerminalContrast.defaultMinimumRatio
            ))
        assign(\.fontFamily, toml["font-family"]?.string ?? "")
        let features = toml["terminal.font-features"]?.string ?? ""
        assign(\.fontFeatures, TerminalFontFeatures.parse(features) != nil ? features : "")
        assign(\.fontLigatures, toml["terminal.font-ligatures"]?.bool ?? true)
        assign(\.fontFallbackFamily, toml["terminal.font-fallback-family"]?.string ?? "")
        let size = toml["font-size"]?.double ?? Self.defaultFontSize
        assign(\.fontSize, Self.fontSizeRange.contains(size) ? size : Self.defaultFontSize)
        let sidebarSize =
            toml["sidebar.font-size"]?.double
            ?? Self.defaultSidebarFontSize
        assign(
            \.sidebarFontSize,
            Self.sidebarFontSizeRange.contains(sidebarSize)
                ? sidebarSize
                : Self.defaultSidebarFontSize)
        assign(\.sidebarDoubleClickNewSession, toml["sidebar.double-click-new-session"]?.bool ?? true)
        assign(\.sortProjectsByUsage, toml["workspace.sort-projects-by-usage"]?.bool ?? false)
        assign(\.sortTabsByUsage, toml["workspace.sort-tabs-by-usage"]?.bool ?? false)
        let scale = toml["interface.scale"]?.double ?? Self.defaultInterfaceScale
        assign(
            \.interfaceScale,
            Self.interfaceScaleRange.contains(scale)
                ? scale : Self.defaultInterfaceScale)
        assign(
            \.toolbarVisibility,
            ToolbarVisibility(
                rawValue: toml["toolbar.visibility"]?.string ?? ""
            ) ?? Self.defaultToolbarVisibility)
        assign(
            \.fontThicken,
            toml["terminal.font-thicken"]?.bool
                ?? toml["font-thicken"]?.bool
                ?? false)
        let thickenStrength =
            toml["terminal.font-thicken-strength"]?.double
            ?? Double(Self.defaultFontThickenStrength)
        assign(
            \.fontThickenStrength,
            Self.fontThickenStrengthRange.contains(thickenStrength)
                ? Int(thickenStrength.rounded()) : Self.defaultFontThickenStrength)
        let lineHeight = toml["terminal.line-height"]?.double ?? Self.defaultTerminalLineHeight
        assign(
            \.terminalLineHeight,
            Self.terminalLineHeightRange.contains(lineHeight)
                ? lineHeight : Self.defaultTerminalLineHeight)
        assign(\.mouseScrollMultiplier, TerminalScrollSettings.validMultiplier(toml["terminal.mouse-scroll-multiplier"]?.double))
        assign(\.trackpadScrollMultiplier, TerminalScrollSettings.validMultiplier(toml["terminal.trackpad-scroll-multiplier"]?.double))
        assign(
            \.terminalCellWidth,
            Self.validTerminalCellWidth(
                toml["terminal.cell-width"]?.double ?? Self.defaultTerminalCellWidth
            ))
        let cursorShape =
            TerminalCursorShape(
                rawValue: toml["terminal.cursor-shape"]?.string ?? ""
            ) ?? .bar
        assign(\.cursorShape, cursorShape)
        assign(\.cursorBlinking, toml["terminal.cursor-blinking"]?.bool ?? true)
        assign(\.macosOptionAsAlt, toml["terminal.macos-option-as-alt"]?.bool ?? false)
        assign(\.terminalBell, toml["terminal.bell"]?.bool ?? true)
        assign(\.vimCommandHints, toml["terminal.vim-command-hints"]?.bool ?? false)
        assign(\.shellCompletions, toml["terminal.shell-completions"]?.bool ?? true)
        assign(\.commandHistoryEnabled, toml["terminal.command-history"]?.bool ?? true)
        assign(\.terminalOutputTriggers, .init(toml))
        assign(\.terminalTextHints, toml["terminal.text-hints"]?.bool ?? true)
        assign(\.promptQueueEnabled, toml["terminal.prompt-queue-enabled"]?.bool ?? true)
        assign(\.promptQueueAutoDispatch, toml["terminal.prompt-queue-auto-dispatch"]?.bool ?? false)
        assign(\.shiftEnterNewline, toml["terminal.shift-enter-newline"]?.bool ?? true)
        assign(\.wrapLines, toml["editor.wrap-lines"]?.bool ?? true)
        assign(\.diffWrapLines, toml["editor.diff-wrap-lines"]?.bool ?? true)
        assign(\.fileTreeDragImport, toml["files.drag-import"]?.bool ?? true)
        assign(\.remoteFileWritesEnabled, toml["files.remote-write-enabled"]?.bool ?? true)
        assign(\.protectEditorSaves, toml["editor.protect-saves"]?.bool ?? true)
        assign(\.recoverEditorDrafts, toml["editor.recover-drafts"]?.bool ?? true)
        assign(\.externalEditor, ExternalEditor.persisted(toml["editor.external-editor"]?.string))
        assign(\.restoreTerminalHistory, toml["terminal.restore-history"]?.bool ?? false)
        assign(\.preserveTerminalSessions, toml["terminal.preserve-sessions"]?.bool ?? false)
        assign(\.confirmTerminalClose, toml["terminal.confirm-close"]?.bool ?? false)
        assign(\.confirmWorktreeOnClose, toml["terminal.confirm-worktree-on-close"]?.bool ?? false)
        assign(\.confirmUnsafePaste, toml["terminal.confirm-unsafe-paste"]?.bool ?? false)
        assign(\.copyOnSelect, toml["terminal.copy-on-select"]?.bool ?? true)
        assign(\.remotePasteUpload, toml["terminal.remote-paste-upload"]?.bool ?? true)
        assign(\.remoteDropUpload, toml["terminal.remote-drop-upload"]?.bool ?? true)
        assign(
            \.terminalRightClickAction,
            TerminalRightClickAction(rawValue: toml["terminal.right-click-action"]?.string ?? "") ?? .contextMenu)
        assign(\.focusFollowsMouse, toml["terminal.focus-follows-mouse"]?.bool ?? false)
        let opacity =
            toml["terminal.background-opacity"]?.double
            ?? Self.defaultTerminalBackgroundOpacity
        assign(
            \.terminalBackgroundOpacity,
            Self.terminalBackgroundOpacityRange.contains(opacity)
                ? opacity : Self.defaultTerminalBackgroundOpacity)
        assign(
            \.terminalBackgroundBlur,
            toml["terminal.background-blur"]?.bool
                ?? Self.defaultTerminalBackgroundBlur)
        assign(
            \.terminalPaddingColor,
            toml["terminal.padding-color"]?.string
                .flatMap(TerminalPaddingColor.init(rawValue:)) ?? Self.defaultTerminalPaddingColor)
        let notifySeconds = toml["terminal.notify-finish-seconds"]?.double ?? 0
        assign(\.notifyFinishSeconds, Self.notifyFinishChoice(notifySeconds))
        assign(\.notifyOnError, toml["terminal.notify-on-error"]?.bool ?? false)
        assign(\.quickTerminalEnabled, toml["quick-terminal.enabled"]?.bool ?? true)
        let quickTerminalSize =
            toml["quick-terminal.size"]?.double
            ?? Self.defaultQuickTerminalSize
        assign(
            \.quickTerminalSize,
            Self.quickTerminalSizeRange.contains(quickTerminalSize)
                ? quickTerminalSize
                : Self.defaultQuickTerminalSize)
        let quickTerminalOpacity =
            toml["quick-terminal.opacity"]?.double
            ?? Self.defaultQuickTerminalOpacity
        assign(
            \.quickTerminalOpacity,
            Self.quickTerminalOpacityRange.contains(quickTerminalOpacity)
                ? quickTerminalOpacity
                : Self.defaultQuickTerminalOpacity)
        assign(
            \.quickTerminalShortcut,
            QuickTerminalShortcut(
                persistedValue: toml["quick-terminal.shortcut"]?.string
            ) ?? Self.defaultQuickTerminalShortcut)
        assign(
            \.quickTerminalMode,
            QuickTerminalMode(
                rawValue: toml["quick-terminal.mode"]?.string ?? ""
            ) ?? .reuse)
        assign(\.commandPaletteEnabled, toml["command-palette.enabled"]?.bool ?? true)
        assign(\.commandShortcuts, Self.parseCommandShortcuts(toml))
        assign(\.unboundCommandShortcuts, Self.parseUnboundCommandShortcuts(toml))
        assign(\.disabledCommands, Self.parseDisabledCommands(toml))
        assign(\.showPaneFocusRing, toml["panes.show-focus-ring"]?.bool ?? true)
        let focusOpacity =
            toml["panes.focus-ring-opacity"]?.double
            ?? Self.defaultPaneFocusRingOpacity
        assign(
            \.paneFocusRingOpacity,
            Self.paneFocusRingOpacityRange.contains(focusOpacity)
                ? focusOpacity : Self.defaultPaneFocusRingOpacity)
        assign(\.dimUnfocusedSplits, toml["panes.dim-unfocused-splits"]?.bool ?? Self.defaultDimUnfocusedSplits)
        assign(
            \.unfocusedSplitDimOpacity,
            Self.validUnfocusedSplitDimOpacity(toml["panes.unfocused-split-dim-opacity"]?.double))
        let enabled = toml["ai.enabled"]?.bool ?? defaultAIEnabled
        if enabled != aiEnabled {
            do {
                try setAIEnabled(enabled)
            } catch {
                // Match resetToDefaults: the install steps are best effort,
                // and the rest of the imported settings still apply.
                NSLog("zshell: failed to apply AI support setting: \(error)")
            }
        }
        assign(\.resumeAgentConversations, toml["ai.resume-conversations"]?.bool ?? true)
        assign(\.customAgentRecognitionRules, toml["ai.custom-recognition-rules"]?.bool ?? true)
        assign(\.agentScreenInference, toml["ai.screen-inference"]?.bool ?? true)
        assign(\.notifyOnAgentAttention, toml["ai.notify-on-attention"]?.bool ?? true)
        assign(\.notifyOnAgentCompletion, toml["ai.notify-on-completion"]?.bool ?? true)
        assign(\.terminalBackend, TerminalBackend(persisted: toml["terminal.backend"]?.string))
        setTerminalTerm(
            toml["terminal.term"] == nil
                ? TerminalLaunchSettings.defaultTerm : toml["terminal.term"]?.string ?? "")
        assign(\.terminalStartupProgram, toml["terminal.startup-program"]?.string ?? "")
        assign(\.terminalStartupArguments, toml["terminal.startup-arguments"]?.string ?? "")
        assign(\.newSessionDirectoryPolicy, NewSessionDirectoryPolicy(persisted: toml["terminal.new-session-directory"]?.string))
        assign(\.newSessionCustomDirectory, toml["terminal.custom-directory"]?.string ?? "")
        assign(\.browserContentBlocking, toml["browser.content-blocking"]?.bool ?? true)
        assign(\.browserFilterLists, toml["browser.filter-lists"]?.string ?? BrowserFilterSource.defaults)
        assign(\.browserAccessEnabled, toml["browser-access.enabled"]?.bool ?? false)
        assign(\.browserAccessInterface, toml["browser-access.interface"]?.string ?? "loopback")
        let accessPort = toml["browser-access.port"]?.double ?? 7443
        assign(\.browserAccessPort, (1024 ... 65_535).contains(accessPort) && accessPort.rounded() == accessPort ? Int(accessPort) : 7443)
        assign(\.gitProxyEnabled, toml["git.proxy-enabled"]?.bool ?? GitProxy.defaultEnabled)
        assign(\.gitProxyAddress, toml["git.proxy"]?.string ?? GitProxy.defaultAddress)
        assign(\.showPullRequestStatus, toml["git.pull-request-status"]?.bool ?? true)
        assign(\.automaticallyApplyTerminalProfiles, toml["terminal.auto-profiles"]?.bool ?? true)
        assign(\.terminalProfiles, TerminalProfile.read(toml))

        if applicationIcon != oldIcon { applyApplicationIcon() }
        if theme != oldTheme { applyAppearance() }
        if themeDark != oldThemeDark || themeLight != oldThemeLight
            || terminalThemeOnly != oldTerminalThemeOnly
        {
            reloadThemeSelection()
        }
        if quickTerminalShortcut != oldShortcut || quickTerminalEnabled != oldQuickTerminalEnabled {
            GlobalTerminalOverlay.shared.reloadHotkey()
        }
    }

    /// Persist the setting only after every requested destination operation
    /// returns successfully.
    func setAIEnabled(_ enabled: Bool) throws {
        if enabled {
            try ZshellAgentIntegrations.preflightInstallAvailable()
            try ZshellAgentLifecycleHooks.preflightInstallAvailable()
            _ = try ZshellAutomationSkill.install(
                destinations: ZshellAutomationSkill.Destination.allCases,
                force: false
            )
            try ZshellAgentIntegrations.installAvailable()
            try ZshellAgentLifecycleHooks.installAvailable()
        } else {
            try ZshellAgentIntegrations.preflightUninstallManaged()
            try ZshellAgentLifecycleHooks.preflightUninstallManaged()
            _ = try ZshellAutomationSkill.uninstall(
                destinations: ZshellAutomationSkill.Destination.allCases,
                force: false
            )
            try ZshellAgentIntegrations.uninstallManaged()
            try ZshellAgentLifecycleHooks.uninstallManaged()
        }
        aiEnabled = enabled
    }

    /// App updates normally preserve the bundle path targeted by the links.
    /// Reconcile at launch as well so moving the app or changing Debug build
    /// products repairs only installations the user explicitly enabled.
    func reconcileAIEnabled() {
        guard aiEnabled else { return }
        do {
            _ = try ZshellAutomationSkill.install(
                destinations: ZshellAutomationSkill.Destination.allCases,
                force: false
            )
        } catch {
            NSLog("zshell: failed to refresh AI automation skill: \(error)")
        }
        // A local skill edit must not prevent independent provider session hooks.
        do {
            try ZshellAgentIntegrations.installAvailable()
            try ZshellAgentLifecycleHooks.installAvailable()
        } catch {
            NSLog("zshell: failed to refresh AI support: \(error)")
        }
    }

    private func applyGitProxy() {
        GitProxy.update(enabled: gitProxyEnabled, address: gitProxyAddress)
    }

    var configSaveCount: UInt64 { configMonitor.saveCount }

    private func save() {
        guard !isApplyingConfig else { return }
        configMonitor.save(serializedConfig())
    }

    func backUpConfig() {
        configMonitor.backUp()
    }

    /// The config.toml representation of the current settings, from the same
    /// writer that persists `config.toml`, so an exported file is byte for
    /// byte what the app would have saved. Preferences whose defaults changed
    /// are always emitted so older files retain their meaning; other values
    /// are omitted when they match their default.
    func serializedConfig() -> String {
        var lines: [String] = []
        // Top-level like `theme`: the icon covers the whole app.
        if applicationIcon != .defaultIcon {
            lines.append("app-icon = \(TOML.quote(applicationIcon.rawValue))")
        }
        if applicationPresence != .dockOnly {
            lines.append("app-presence = \(TOML.quote(applicationPresence.rawValue))")
        }
        if keepAwakeMode != .off {
            lines.append("keep-awake = \(TOML.quote(keepAwakeMode.rawValue))")
        }
        if theme != .system {
            lines.append("theme = \(TOML.quote(theme.rawValue))")
        }
        if themeDark != Theme.defaultDarkThemeName {
            lines.append("theme-dark = \(TOML.quote(themeDark))")
        }
        if themeLight != Theme.defaultLightThemeName {
            lines.append("theme-light = \(TOML.quote(themeLight))")
        }
        if terminalThemeOnly {
            lines.append("terminal.theme-only = true")
        }
        if terminalMinimumContrast != TerminalContrast.defaultMinimumRatio {
            lines.append("terminal.minimum-contrast = \(TOML.number(terminalMinimumContrast))")
        }
        if !fontFamily.isEmpty {
            lines.append("font-family = \(TOML.quote(fontFamily))")
        }
        if !fontFeatures.isEmpty {
            lines.append("terminal.font-features = \(TOML.quote(fontFeatures))")
        }
        if !fontLigatures {
            lines.append("terminal.font-ligatures = false")
        }
        if !fontFallbackFamily.isEmpty {
            lines.append("terminal.font-fallback-family = \(TOML.quote(fontFallbackFamily))")
        }
        lines.append("font-size = \(TOML.number(fontSize))")
        if sidebarFontSize != Self.defaultSidebarFontSize {
            lines.append("sidebar.font-size = \(TOML.number(sidebarFontSize))")
        }
        if !sidebarDoubleClickNewSession { lines.append("sidebar.double-click-new-session = false") }
        if sortProjectsByUsage { lines.append("workspace.sort-projects-by-usage = true") }
        if sortTabsByUsage { lines.append("workspace.sort-tabs-by-usage = true") }
        if interfaceScale != Self.defaultInterfaceScale {
            lines.append("interface.scale = \(TOML.number(interfaceScale))")
        }
        if toolbarVisibility != Self.defaultToolbarVisibility {
            lines.append("toolbar.visibility = \(TOML.quote(toolbarVisibility.rawValue))")
        }
        if fontThicken {
            lines.append("terminal.font-thicken = true")
        }
        if fontThickenStrength != Self.defaultFontThickenStrength {
            lines.append("terminal.font-thicken-strength = \(fontThickenStrength)")
        }
        if terminalLineHeight != Self.defaultTerminalLineHeight {
            lines.append("terminal.line-height = \(TOML.number(terminalLineHeight))")
        }
        if mouseScrollMultiplier != Self.defaultTerminalScrollMultiplier {
            lines.append("terminal.mouse-scroll-multiplier = \(TOML.number(mouseScrollMultiplier))")
        }
        if trackpadScrollMultiplier != Self.defaultTerminalScrollMultiplier {
            lines.append("terminal.trackpad-scroll-multiplier = \(TOML.number(trackpadScrollMultiplier))")
        }
        if terminalCellWidth != Self.defaultTerminalCellWidth {
            lines.append("terminal.cell-width = \(TOML.number(terminalCellWidth))")
        }
        if cursorShape != .bar {
            lines.append("terminal.cursor-shape = \(TOML.quote(cursorShape.rawValue))")
        }
        if !cursorBlinking {
            lines.append("terminal.cursor-blinking = false")
        }
        if macosOptionAsAlt {
            lines.append("terminal.macos-option-as-alt = true")
        }
        if !terminalBell {
            lines.append("terminal.bell = false")
        }
        lines.append("terminal.vim-command-hints = \(vimCommandHints)")
        lines.append("terminal.shell-completions = \(shellCompletions)")
        if !commandHistoryEnabled { lines.append("terminal.command-history = false") }
        if !terminalTextHints { lines.append("terminal.text-hints = false") }
        lines.append("terminal.prompt-queue-enabled = \(promptQueueEnabled)")
        lines.append("terminal.prompt-queue-auto-dispatch = \(promptQueueAutoDispatch)")
        if !automaticallyApplyTerminalProfiles { lines.append("terminal.auto-profiles = false") }
        if !shiftEnterNewline {
            lines.append("terminal.shift-enter-newline = false")
        }
        if !wrapLines {
            lines.append("editor.wrap-lines = false")
        }
        lines.append("editor.diff-wrap-lines = \(diffWrapLines)")
        lines.append("files.drag-import = \(fileTreeDragImport)")
        lines.append("files.remote-write-enabled = \(remoteFileWritesEnabled)")
        if !protectEditorSaves {
            lines.append("editor.protect-saves = false")
        }
        if !recoverEditorDrafts {
            lines.append("editor.recover-drafts = false")
        }
        if externalEditor != .systemDefault {
            lines.append("editor.external-editor = \(TOML.quote(externalEditor.rawValue))")
        }
        lines.append("terminal.restore-history = \(restoreTerminalHistory)")
        if preserveTerminalSessions {
            lines.append("terminal.preserve-sessions = true")
        }
        if confirmTerminalClose { lines.append("terminal.confirm-close = true") }
        if confirmWorktreeOnClose {
            lines.append("terminal.confirm-worktree-on-close = true")
        }
        if confirmUnsafePaste {
            lines.append("terminal.confirm-unsafe-paste = true")
        }
        if !copyOnSelect {
            lines.append("terminal.copy-on-select = false")
        }
        if !remotePasteUpload { lines.append("terminal.remote-paste-upload = false") }
        if !remoteDropUpload { lines.append("terminal.remote-drop-upload = false") }
        if terminalRightClickAction != .contextMenu {
            lines.append("terminal.right-click-action = \(TOML.quote(terminalRightClickAction.rawValue))")
        }
        if focusFollowsMouse {
            lines.append("terminal.focus-follows-mouse = true")
        }
        if terminalBackgroundOpacity != Self.defaultTerminalBackgroundOpacity {
            lines.append(
                "terminal.background-opacity = \(TOML.number(terminalBackgroundOpacity))"
            )
        }
        if terminalBackgroundBlur != Self.defaultTerminalBackgroundBlur {
            lines.append("terminal.background-blur = true")
        }
        if terminalPaddingColor != Self.defaultTerminalPaddingColor {
            lines.append("terminal.padding-color = \(TOML.quote(terminalPaddingColor.rawValue))")
        }
        if notifyFinishSeconds > 0 {
            lines.append("terminal.notify-finish-seconds = \(TOML.number(Double(notifyFinishSeconds)))")
        }
        lines.append("terminal.notify-on-error = \(notifyOnError)")
        lines.append(contentsOf: terminalOutputTriggers.configLines)
        if !quickTerminalEnabled { lines.append("quick-terminal.enabled = false") }
        if quickTerminalSize != Self.defaultQuickTerminalSize {
            lines.append("quick-terminal.size = \(TOML.number(quickTerminalSize))")
        }
        if quickTerminalOpacity != Self.defaultQuickTerminalOpacity {
            lines.append("quick-terminal.opacity = \(TOML.number(quickTerminalOpacity))")
        }
        if quickTerminalShortcut != Self.defaultQuickTerminalShortcut {
            lines.append("quick-terminal.shortcut = \(TOML.quote(quickTerminalShortcut.persistedValue))")
        }
        if quickTerminalMode != .reuse {
            lines.append("quick-terminal.mode = \(TOML.quote(quickTerminalMode.rawValue))")
        }
        if !commandPaletteEnabled { lines.append("command-palette.enabled = false") }
        for command in AppCommand.allCases.sorted(by: { $0.rawValue < $1.rawValue }) {
            if let shortcut = commandShortcuts[command] {
                lines.append("shortcuts.\(command.rawValue) = \(TOML.quote(shortcut.persistedValue))")
            } else if unboundCommandShortcuts.contains(command) {
                lines.append("shortcuts.\(command.rawValue) = false")
            }
            if disabledCommands.contains(command) { lines.append("commands.\(command.rawValue) = false") }
        }
        if !showPaneFocusRing {
            lines.append("panes.show-focus-ring = false")
        }
        if !Self.paneFocusRingOpacityMatchesDefault(paneFocusRingOpacity) {
            lines.append("panes.focus-ring-opacity = \(TOML.number(paneFocusRingOpacity))")
        }
        if dimUnfocusedSplits != Self.defaultDimUnfocusedSplits {
            lines.append("panes.dim-unfocused-splits = true")
        }
        if !Self.unfocusedSplitDimOpacityMatchesDefault(unfocusedSplitDimOpacity) {
            lines.append("panes.unfocused-split-dim-opacity = \(TOML.number(unfocusedSplitDimOpacity))")
        }
        if !aiEnabled {
            lines.append("ai.enabled = false")
        }
        if !resumeAgentConversations {
            lines.append("ai.resume-conversations = false")
        }
        if !notifyOnAgentAttention { lines.append("ai.notify-on-attention = false") }
        if !customAgentRecognitionRules { lines.append("ai.custom-recognition-rules = false") }
        if !agentScreenInference { lines.append("ai.screen-inference = false") }
        if !notifyOnAgentCompletion { lines.append("ai.notify-on-completion = false") }
        if terminalBackend != .fallback {
            lines.append("terminal.backend = \(TOML.quote(terminalBackend.rawValue))")
        }
        if terminalTerm != TerminalLaunchSettings.defaultTerm {
            lines.append("terminal.term = \(TOML.quote(terminalTerm))")
        }
        if !terminalStartupProgram.isEmpty {
            lines.append("terminal.startup-program = \(TOML.quote(terminalStartupProgram))")
        }
        if !terminalStartupArguments.isEmpty {
            lines.append("terminal.startup-arguments = \(TOML.quote(terminalStartupArguments))")
        }
        if newSessionDirectoryPolicy != .current {
            lines.append("terminal.new-session-directory = \(TOML.quote(newSessionDirectoryPolicy.rawValue))")
        }
        if !newSessionCustomDirectory.isEmpty {
            lines.append("terminal.custom-directory = \(TOML.quote(newSessionCustomDirectory))")
        }
        if !browserContentBlocking {
            lines.append("browser.content-blocking = false")
        }
        if browserFilterLists != BrowserFilterSource.defaults {
            lines.append("browser.filter-lists = \(TOML.quote(browserFilterLists))")
        }
        if browserAccessEnabled { lines.append("browser-access.enabled = true") }
        if browserAccessInterface != "loopback" {
            lines.append("browser-access.interface = \(TOML.quote(browserAccessInterface))")
        }
        if browserAccessPort != 7443 { lines.append("browser-access.port = \(browserAccessPort)") }
        if gitProxyEnabled != GitProxy.defaultEnabled {
            lines.append("git.proxy-enabled = \(gitProxyEnabled)")
        }
        if gitProxyAddress != GitProxy.defaultAddress {
            lines.append("git.proxy = \(TOML.quote(gitProxyAddress))")
        }
        if !showPullRequestStatus { lines.append("git.pull-request-status = false") }
        lines.append(contentsOf: TerminalProfile.configLines(terminalProfiles))
        return lines.joined(separator: "\n") + "\n"
    }

    /// Settings from releases that stored config in UserDefaults.
    private static func legacyDefaults() -> [String: TOML.Value] {
        var toml: [String: TOML.Value] = [:]
        let defaults = UserDefaults.standard
        if let family = defaults.string(forKey: "terminalFontFamily") {
            toml["font-family"] = .string(family)
        }
        if defaults.object(forKey: "terminalFontSize") != nil {
            toml["font-size"] = .number(defaults.double(forKey: "terminalFontSize"))
        }
        return toml
    }
}

/// Minimal TOML support covering what the config file uses: flat and dotted
/// keys (`font-size = 15`, `terminal.restore-history = true`), string/number/
/// bool values, and `#` comments. `[table]` headers are also accepted and
/// flattened to `table.key`, matching the dotted form.
nonisolated enum TOML {
    enum Value: Equatable, Sendable {
        case string(String)
        case number(Double)
        case bool(Bool)

        var string: String? {
            if case .string(let s) = self { return s }
            return nil
        }

        var double: Double? {
            if case .number(let n) = self { return n }
            return nil
        }

        var bool: Bool? {
            if case .bool(let b) = self { return b }
            return nil
        }
    }

    /// A line the reader could not turn into a key/value pair.
    struct MalformedLine: Sendable {
        /// 1-based position of the line in the file.
        let number: Int
        /// The line as written, for surfacing in an error message.
        let text: String
    }

    static func parse(at url: URL) -> [String: Value]? {
        read(at: url, reportingMalformed: false)?.values
    }

    /// Parses like `parse(at:)` but, instead of silently skipping a line that
    /// yields no key or no value, reports the first such line. The lenient
    /// reader keeps a hand-edited config from ever blocking launch; importing
    /// a file is explicit, so a mistake there should be surfaced rather than
    /// quietly dropped. Values are only meaningful when `malformed` is nil.
    static func parseStrictly(
        at url: URL
    ) -> (values: [String: Value], malformed: MalformedLine?)? {
        read(at: url, reportingMalformed: true)
    }

    static func parseStrictly(
        text: String, allowsLegacyEscapes: Bool = true
    ) -> (values: [String: Value], malformed: MalformedLine?) {
        read(text: text, reportingMalformed: true, allowsLegacyEscapes: allowsLegacyEscapes)
    }

    /// Both entry points share one grammar so import validation accepts
    /// exactly what the launch-time reader accepts. Empty lines are kept in
    /// the split so line numbers stay true to the file.
    private static func read(
        at url: URL, reportingMalformed: Bool
    ) -> (values: [String: Value], malformed: MalformedLine?)? {
        guard let text = try? SettingsConfigFile.read(at: url) else {
            return nil
        }
        return read(text: text, reportingMalformed: reportingMalformed)
    }

    private static func read(
        text: String, reportingMalformed: Bool, allowsLegacyEscapes: Bool = true
    ) -> (values: [String: Value], malformed: MalformedLine?) {
        var table = ""
        var result: [String: Value] = [:]
        let contents = text.first == "\u{FEFF}" ? text.dropFirst() : text[...]
        // Swift treats CRLF as one Character, so a split on LF alone misses it.
        let lines = contents.split(omittingEmptySubsequences: false) {
            $0 == "\n" || $0 == "\r\n" || $0 == "\r"
        }
        for (index, rawLine) in lines.enumerated() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            if line.hasPrefix("[") {
                let end = line.unicodeScalars.firstIndex(of: "#") ?? line.endIndex
                let header = line[..<end].trimmingCharacters(in: .whitespaces)
                if header.hasSuffix("]") {
                    table = header.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
                    if !table.isEmpty, !table.contains("["), !table.contains("]") { continue }
                }
                if reportingMalformed {
                    return (result, MalformedLine(number: index + 1, text: line))
                }
                continue
            }
            guard let eq = line.firstIndex(of: "=") else {
                if reportingMalformed {
                    return (result, MalformedLine(number: index + 1, text: line))
                }
                continue
            }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            let rawValue = line[line.index(after: eq)...]
                .trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty,
                let value = parseValue(rawValue, strictly: reportingMalformed, allowsLegacyEscapes: allowsLegacyEscapes)
            else {
                if reportingMalformed {
                    return (result, MalformedLine(number: index + 1, text: line))
                }
                continue
            }
            result[table.isEmpty ? key : "\(table).\(key)"] = value
        }
        return (result, nil)
    }

    private static func parseValue(_ raw: String, strictly: Bool, allowsLegacyEscapes: Bool) -> Value? {
        if raw.hasPrefix("\"") {
            var out = ""
            var escaped = false
            for index in raw.indices.dropFirst() {
                let ch = raw[index]
                if escaped {
                    switch ch {
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "\\", "\"": out.append(ch)
                    default:
                        guard allowsLegacyEscapes else { return nil }
                        out.append(ch)
                    }
                    escaped = false
                } else if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    let trailing = raw[raw.index(after: index)...]
                        .trimmingCharacters(in: .whitespaces)
                    guard !strictly || trailing.isEmpty || trailing.hasPrefix("#") else {
                        return nil
                    }
                    return .string(out)
                } else {
                    out.append(ch)
                }
            }
            return nil
        }
        // Unquoted: strip a trailing comment, then try bool/number.
        // `omittingEmptySubsequences: false` keeps index 0 alive for an empty
        // value ("key =") — with it omitted, the subscript below crashed on
        // such a line, taking the launch-time reader down with it.
        let bare = raw.split(
            separator: "#", maxSplits: 1, omittingEmptySubsequences: false
        )[0]
        .trimmingCharacters(in: .whitespaces)
        switch bare {
        case "true": return .bool(true)
        case "false": return .bool(false)
        default:
            guard let number = Double(bare), number.isFinite else { return nil }
            return .number(number)
        }
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\"", "\\": out.append("\\\(ch)")
            case "\r\n": out.append("\\r\\n")
            case "\r": out.append("\\r")
            case "\n": out.append("\\n")
            case "\t": out.append("\\t")
            default: out.append(ch)
            }
        }
        return out + "\""
    }

    static func number(_ n: Double) -> String {
        n == n.rounded() && abs(n) < 1e15
            ? String(Int(n)) : String(n)
    }
}
