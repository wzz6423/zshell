import AppKit
import SwiftUI

@main
struct CommandPaletteAppearanceTests {
    @MainActor
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.appearance = AppTheme.light.nsAppearance
        let frame = NSRect(x: -100_000, y: -100_000, width: 600, height: 500)
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.colorSpace = .sRGB
        let host = NSHostingView(rootView: CommandPaletteView(manager: TerminalManager()).environment(\.locale, Locale(identifier: "en")))
        window.contentView = host
        window.setContentSize(frame.size)
        defer { window.close() }

        let light = "iTerm2 Solarized Light"
        let dark = "iTerm2 Solarized Dark"
        let defaults = (light: Theme.defaultLightThemeName, dark: Theme.defaultDarkThemeName)
        let cases: [(String, String, String, Bool, [AppTheme])] = [
            ("default", defaults.light, defaults.dark, false, [.light, .dark]),
            ("solarized", light, dark, false, [.dark, .light]),
            ("terminal-only", light, dark, true, [.light, .dark]),
        ]
        var failures = 0
        func check(_ condition: Bool, _ message: String) {
            if !condition {
                print("FAIL \(message)")
                failures += 1
            }
        }

        for (scenario, lightTheme, darkTheme, terminalOnly, appearances) in cases {
            Theme.reloadSelection(light: lightTheme, dark: darkTheme, terminalOnly: terminalOnly)
            for appearance in appearances {
                let isDark = appearance == .dark
                let context = "\(scenario) \(appearance.rawValue)"
                app.appearance = appearance.nsAppearance
                host.layoutSubtreeIfNeeded()
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
                host.layoutSubtreeIfNeeded()
                let capture = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
                host.cacheDisplay(in: host.bounds, to: capture)
                let bitmap = capture.converting(to: .sRGB, renderingIntent: .relativeColorimetric)!
                if CommandLine.arguments.count == 2 {
                    let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
                    try bitmap.representation(using: .png, properties: [:])!.write(
                        to: folder.appendingPathComponent("\(scenario)-\(appearance.rawValue).png"))
                }

                let terminalName = isDark ? darkTheme : lightTheme
                let expectedName = terminalOnly ? (isDark ? defaults.dark : defaults.light) : terminalName
                let expected = Theme.definition(named: expectedName)!.backgroundNSColor
                let background = color(in: bitmap, x: 300, y: 289)
                let selection = color(in: bitmap, x: 300, y: 197)
                check(matches(background, expected), "\(context): panel background \(background) does not match \(expectedName)")
                check(!matches(selection, background), "\(context): selected row has no distinct background")
                check(Theme.terminal(dark: isDark).name == terminalName, "\(context): terminal palette changed")

                let regions: [(String, NSRect, NSColor)] = [
                    ("search prompt", NSRect(x: 58, y: 119, width: 270, height: 25), background),
                    ("section header", NSRect(x: 35, y: 164, width: 115, height: 15), background),
                    ("selected title", NSRect(x: 58, y: 186, width: 170, height: 20), selection),
                    ("selected shortcut", NSRect(x: 520, y: 186, width: 45, height: 20), selection),
                    ("unselected title", NSRect(x: 58, y: 278, width: 170, height: 20), background),
                    ("unselected shortcut", NSRect(x: 520, y: 278, width: 45, height: 20), background),
                ]
                let ratios = regions.map { label, region, backdrop in
                    let ratio = textContrast(in: bitmap, region: region, background: backdrop)
                    check(ratio >= 4.5, "\(context): \(label) \(String(format: "%.2f", ratio)):1 < 4.5:1")
                    return "\(label)=\(String(format: "%.2f", ratio))"
                }
                print("\(context): \(ratios.joined(separator: ", "))")
            }
        }

        func editableField(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            return view.subviews.lazy.compactMap(editableField(in:)).first
        }
        let search = editableField(in: host)!
        let placeholder = search.placeholderAttributedString?.string ?? search.placeholderString
        check(placeholder == "Search commands, files, and sessions…", "search keeps its native placeholder")
        check(window.makeFirstResponder(search), "search remains focusable")
        let editor = search.currentEditor() as! NSTextView
        let query = "nonexistent fixture command"
        editor.insertText(query, replacementRange: NSRange(location: 0, length: 0))
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.08))
        check(search.stringValue == query, "the native field accepts a search query")
        let capture = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: capture)
        let bitmap = capture.converting(to: .sRGB, renderingIntent: .relativeColorimetric)!
        let inputBackground = color(in: bitmap, x: 450, y: 132)
        let inputContrast = textContrast(in: bitmap, region: NSRect(x: 58, y: 119, width: 270, height: 25), background: inputBackground)
        check(inputContrast >= 4.5, "typed query draws with contrast >= 4.5:1")
        let background = color(in: bitmap, x: 450, y: 185)
        let ratio = textContrast(in: bitmap, region: NSRect(x: 252, y: 168, width: 96, height: 26), background: background)
        check(ratio >= 4.5, "the empty-state hint draws with contrast >= 4.5:1 after filtering")
        check(!window.isVisible && !app.isActive, "the render must not activate the app or display the window")
        exit(failures == 0 ? 0 : 1)
    }

    private static func color(in bitmap: NSBitmapImageRep, x: Int, y: Int) -> NSColor {
        bitmap.colorAt(x: x * bitmap.pixelsWide / 600, y: y * bitmap.pixelsHigh / 500)!
    }

    private static func matches(_ first: NSColor, _ second: NSColor) -> Bool {
        abs(first.redComponent - second.redComponent) < 0.01
            && abs(first.greenComponent - second.greenComponent) < 0.01
            && abs(first.blueComponent - second.blueComponent) < 0.01
            && first.alphaComponent > 0.99
    }

    private static func textContrast(in bitmap: NSBitmapImageRep, region: NSRect, background: NSColor) -> Double {
        let backgroundLuminance = luminance(background)
        let ratios = (Int(region.minY) ..< Int(region.maxY)).flatMap { y in
            (Int(region.minX) ..< Int(region.maxX)).map { x in
                let pixel = luminance(color(in: bitmap, x: x, y: y))
                return (max(pixel, backgroundLuminance) + 0.05) / (min(pixel, backgroundLuminance) + 0.05)
            }
        }
        return ratios.sorted(by: >)[3]
    }

    private static func luminance(_ color: NSColor) -> Double {
        func linear(_ channel: CGFloat) -> Double {
            channel <= 0.04045 ? Double(channel / 12.92) : pow(Double((channel + 0.055) / 1.055), 2.4)
        }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent) + 0.0722 * linear(color.blueComponent)
    }
}

final class TerminalManager: ObservableObject {
    static var paneCommandTarget: PaneTab? { nil }
    static var canFlashFocusedPane: Bool { false }
    static var isBroadcastInputEnabled: Bool { false }
    static var canToggleBroadcastInput: Bool { false }
    static func swapPane(toward direction: PaneDirection) {}
    static func rotatePanes(forward: Bool) {}
    static func flashFocusedPane() {}
    static func toggleBroadcastInput() {}
    var isFPSCounterVisible: Bool { false }
    var selectedProject: Project? { nil }
    var projects: [Project] { [] }
    var visibleSidebarProjects: [Project] { [] }
    var selectedProjectID: UUID?
    var presentationWindow: NSWindow? { nil }
    func canMoveSelectedTab(by offset: Int) -> Bool { false }
    func moveSelectedTab(by offset: Int) {}
    func newSession() {}
    func newBrowserTab() {}
    func newBrowserPane() {}
    func clearActiveTerminal() {}
    func togglePromptQueue() {}
    func splitRight() {}
    func splitLeft() {}
    func splitDown() {}
    func splitUp() {}
    func focusPaneLeft() {}
    func focusPaneRight() {}
    func focusPaneUp() {}
    func focusPaneDown() {}
    func focusPreviousPane() {}
    func focusNextPane() {}
    func togglePaneZoom() {}
    func equalizePanes() {}
    func resizePaneUp() {}
    func resizePaneDown() {}
    func resizePaneLeft() {}
    func resizePaneRight() {}
    func newProject() {}
    func requestNewProject() {}
    func promptForSSHProject() {}
    func closeSelectedTab() {}
    func saveSelectedFile() {}
    func toggleLeftSidebar() {}
    func toggleSidebar() {}
    enum Panel { case files, git, info }
    func togglePanel(_ panel: Panel) {}
    func showFileContentSearch() {}
    func toggleMarkdownPreview() {}
    func toggleFPSCounter() {}
    func selectNextTab() {}
    func selectPreviousTab() {}
    func selectNextProject() {}
    func selectPreviousProject() {}
    func close(_ project: Project) {}
    func revealSession(_ session: TerminalSession) {}
    func revealAgentSession(id: UUID) {}
    func toggleAgentPalette() {}
    func openFile(_ path: String, inProject: UUID) {}
    func dismissCommandPalette() {}
    func restoreFocusAfterCommandPalette() {}
}

enum PaneDirection { case left, right, up, down }
struct PaneTab {
    let hasMultiplePanes = false
    func canSwapPane(toward direction: PaneDirection) -> Bool { false }
}

enum PaneContent { case session(TerminalSession) }

extension PaletteCommand {
    static func editorLineNavigationCommands(for manager: TerminalManager) -> [PaletteCommand] { [] }
    static func editorGitBlameCommands(for manager: TerminalManager) -> [PaletteCommand] { [] }
    static func browserElementPickerCommands(for manager: TerminalManager) -> [PaletteCommand] { [] }
    static func browserZoomAndConsoleCommands(for manager: TerminalManager) -> [PaletteCommand] { [] }
    static func devServerCommands(for manager: TerminalManager) -> [PaletteCommand] { [] }
    static func gitStashCommands(for manager: TerminalManager) -> [PaletteCommand] { [] }
    static func gitCommitCommands(for manager: TerminalManager) -> [PaletteCommand] { [] }
    static func gitHunkCommands(for manager: TerminalManager) -> [PaletteCommand] { [] }
    static func gitPullRequestCommands(for manager: TerminalManager) -> [PaletteCommand] { [] }
}

enum TerminalFontZoomController {
    static let commands: [AppCommand] = []
    static func perform(_ command: AppCommand, on surface: TerminalSurface) {}
}

final class TerminalSurface: NSView {
    struct Routing { let blocksCommands = false }
    let commandRouting = Routing()
}

struct Project {
    let id: UUID
    let name: String
    let isRemote: Bool
    let sessions: [TerminalSession]
    let selectedSession: TerminalSession?
    var focusedContent: PaneContent? { nil }
    let customDirectory: String?
    func panelRoot(followingSessionAt: String?, foregroundAt: String?) -> (root: String?, unused: Bool) { (nil, false) }
}

struct TerminalSession {
    let id: UUID
    let title: String
    let workingDirectory: String?
    let currentDirectoryPath: String?
    let foregroundDirectoryPath: String?
    let surface = TerminalSurface()
    let hasExited = false
    var agentStatus: AgentStatus? { nil }
}

struct AgentStatus {
    enum Phase: String {
        case blocked
        var attentionPriority: Int { 1 }
        var paletteDescription: String { rawValue }
    }
    let phase: Phase
    let alias: String
    let displayName: String
}

enum AppCommand: String {
    case agentPalette = "agent-palette"
    case newSession = "new-session"
    case clearTerminal = "clear-terminal"
    case newProject = "new-project"
    case closePane = "close-pane"
    case toggleLeftSidebar = "toggle-left-sidebar"
    case toggleRightSidebar = "toggle-right-sidebar"
    case toggleFilesPanel = "toggle-files-panel"
    case toggleGitPanel = "toggle-git-panel"
    case nextProject = "next-project"
    case previousProject = "previous-project"
    case switchProject = "switch-project"
    case rotatePanesForward = "rotate-panes-forward"
    case rotatePanesBackward = "rotate-panes-backward"
    case toggleWindowAlwaysOnTop = "toggle-window-always-on-top"
    case flashFocusedPane = "flash-focused-pane"
    case broadcastInput = "broadcast-input"
    case devServerPreview = "dev-server-preview"

    var title: String { rawValue }

    static func identified(by identifier: String) -> AppCommand? {
        switch identifier {
        case "close-tab": .closePane
        case "toggle-sidebar": .toggleRightSidebar
        case "toggle-files": .toggleFilesPanel
        case "toggle-git": .toggleGitPanel
        case "prev-project": .previousProject
        default: AppCommand(rawValue: identifier)
        }
    }
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    struct Shortcut { let displayString: String }
    func commandShortcut(for command: AppCommand) -> Shortcut {
        Shortcut(displayString: command == .newSession ? "⌘T" : "⌘K")
    }
    func resolvedCommandShortcut(for command: AppCommand) -> Shortcut? {
        commandShortcut(for: command)
    }
    func isCommandEnabled(_ command: AppCommand) -> Bool { true }
}

struct MarkdownViewPreferences {
    static let shared = Self()
    let showsSource = false
}

struct TerminalCopyModeController {
    static let shared = Self()
    func canOpen(in manager: TerminalManager) -> Bool { false }
    func open(in manager: TerminalManager) {}
}

struct SettingsWindowController {
    static let shared = Self()
    func show() {}
}

struct WindowAlwaysOnTopController {
    static let shared = Self()
    func canToggle(_ window: NSWindow) -> Bool { false }
    func isFloating(_ window: NSWindow) -> Bool { false }
    func toggle(_ window: NSWindow) {}
}

struct MaterialFileIconView: View {
    let path: String
    let size: CGFloat
    let opacity: Double
    var body: some View { Color.clear }
}
