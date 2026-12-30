"""Exercise pane bounds and full-bleed native terminal surfaces during layout changes.

Run: python3 mac/tests/test_pane_bounds.py [--source-ref <git-ref>]
The offscreen fixture never sends input to the user's desktop.
"""
import argparse
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
SOURCE = "mac/zshell/PaneLayoutView.swift"

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--source-ref", help="Run the same regression against an earlier revision")
args = parser.parse_args()


def read_source(path):
    return (subprocess.check_output(["git", "show", f"{args.source_ref}:{path}"], cwd=ROOT, text=True)
            if args.source_ref else (ROOT / path).read_text())


source = read_source(SOURCE)
terminal_source = read_source("mac/zshell/TerminalHostView.swift")
queue_source = read_source("mac/zshell/PromptQueueBarView.swift")


def section(start, end):
    return source[source.index(start):source.index(end)]


legacy_header = "private struct PaneHeaderView:" in source
pane_view = section("private struct PaneView:",
                    "/// Compact chrome for a pane" if legacy_header else "/// Mounts a session's find bar")
content_start = pane_view.index("    @ViewBuilder\n    private var content:")
content_end = pane_view.index("    @ViewBuilder\n    private var dropHighlight:")
pane_view = (pane_view[:content_start]
             + "    private var content: some View { SurfaceFixture(id: pane.id) }\n\n"
             + pane_view[content_end:])
header = (section("private struct PaneHeaderView:", "/// Mounts a session's find bar")
          if legacy_header else read_source("mac/zshell/AppKitPaneHeaderView.swift"))
reporter_start = source.index("private struct PaneFramePreferenceKey:")
reporter = source[reporter_start:source.index("\n}\n", reporter_start) + len("\n}\n")]
terminal_container = terminal_source[terminal_source.index("final class TerminalContainerView:"):]
queue_metrics = queue_source[queue_source.index("    private enum Metrics {"):queue_source.index("    private var queue:")]
queue_build = queue_source[queue_source.index("    private func buildView() {"):queue_source.index("    // MARK: - State")]

fixture = r'''
enum FixtureState { static var showsQueue = false }
final class ThemeChanges: ObservableObject {}
enum Theme {
    static let changes = ThemeChanges()
    static let background = NSColor.white
    static let accent = NSColor.blue
}
final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    let isTerminalBackgroundBlurActive = false
    let focusFollowsMouse = false
    func commandShortcut(for command: AppCommand) -> CommandShortcut { CommandShortcut() }
    func isCommandEnabled(_ command: AppCommand) -> Bool { true }
    func resolvedCommandShortcut(for command: AppCommand) -> CommandShortcut? { CommandShortcut() }
}
enum TerminalCommandRouting { static func isBlockingCommands(in window: NSWindow) -> Bool { false } }
final class TerminalManager {}
final class Project {
    func closeContent(_ content: PaneContent) {}
    func closePane(_ content: PaneContent) {}
}
final class PaneTab: ObservableObject {
    @Published var focusedPaneID = UUID()
    func focusPane(_ id: UUID) { focusedPaneID = id }
    func isBroadcastParticipant(content: PaneContent) -> Bool { false }
}
final class TerminalSession: ObservableObject {
    let title = "wzz@MacBook-Pro:~/a-very-long-project-path"
    let agentRollup: ZshellAgentRollup? = nil
    let nextCommandNotification: Bool? = nil
}
enum TerminalCopyModeController {
    static func isPresented(in window: NSWindow?) -> Bool { false }
}
final class FileTab: ObservableObject {
    let name = "long-file-name.swift"
    let path = "/fixture/long-file-name.swift"
    let isDirty = true
}
final class BrowserTab: ObservableObject {
    let title = "Fixture browser"
    let urlString = "about:blank"
    let favicon: NSImage? = nil
}
final class DiffTab: ObservableObject {
    let title = "Fixture diff"
    let path = "/fixture/file.swift"
}
enum PaneContent {
    case session(TerminalSession), file(FileTab), browser(BrowserTab), diff(DiffTab)
}
extension PaneContent {
    var id: UUID { UUID() }
    var title: String { "Fixture" }
    var systemImage: String { "terminal" }
    var fileIconPath: String? { nil }
    var isDirty: Bool { false }
    var isDiff: Bool { if case .diff = self { return true }; return false }
}
struct Pane: Identifiable {
    let id = UUID()
    let content: PaneContent
}
enum PaneDropEdge { case left, right, top, bottom }
struct ZshellAgentRollup {
    let phase = AgentPhase()
    let count = 1
    let detail = ""
    let progress: Int? = nil
}
struct AgentPhase { let statusDescription = "Ready" }
final class AgentStatusBadgeView: NSView {
    override var intrinsicContentSize: NSSize { NSSize(width: 13, height: 15) }
    func apply(phase: AgentPhase, count: Int, detail: String, progress: Int?) {}
}
enum AppCommand {
    case closePane, splitRight, splitLeft, splitUp, splitDown, newBrowserTab, newBrowserPane
    var title: String { "Close Pane" }
}
struct CommandShortcut { let displayString = "⌘W" }
final class WorkspaceChromeButton: NSButton {
    var onAction: (() -> Void)?
    init(symbol: String, label: String) { super.init(frame: .zero) }
    required init?(coder: NSCoder) { fatalError() }
    func configure(symbol: String, label: String, pointSize: CGFloat = 12) {}
}
enum MaterialFileIcon {
    static func image(forPath path: String, appearance: NSAppearance) -> NSImage? { nil }
}
extension NSView {
    func workspaceGlobalPoint(_ event: NSEvent) -> NSPoint { .zero }
}
struct AgentStatusBadgeRepresentable: View {
    let rollup: ZshellAgentRollup
    var body: some View { Color.blue.frame(width: 14, height: 14) }
}
struct BrowserFaviconView: View {
    let browser: BrowserTab
    let size: CGFloat
    var body: some View { Color.blue.frame(width: size, height: size) }
}
struct MaterialFileIconView: View {
    let path: String
    let size: CGFloat
    var opacity: Double = 1
    var body: some View { Color.blue.frame(width: size, height: size) }
}
struct PaneFocusRing: View {
    let isFocused: Bool
    var isBroadcasting = false
    var body: some View { Rectangle().stroke(Color.blue) }
}
enum TooltipEdge { case below }
enum TooltipAlignment { case trailing }
extension View {
    func tooltip(_ text: LocalizedStringKey, edge: TooltipEdge, alignment: TooltipAlignment) -> some View { self }
}
protocol TerminalBackendSurface: NSView { var isReadOnly: Bool { get set }; func setSurfaceVisible(_ visible: Bool) }
enum TerminalReadOnlyController { static let didChange = Notification.Name("read-only-test") }
enum AppLocalization { static let didChange = Notification.Name("localization-test") }
enum OverlayScrollbarView { static let stripWidth: CGFloat = 10 }
final class SurfaceView: NSView, TerminalBackendSurface {
    var isReadOnly = false
    let id: UUID
    override var isFlipped: Bool { true }
    init(id: UUID) {
        self.id = id
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor.red.cgColor
    }
    required init?(coder: NSCoder) { fatalError() }
    func setSurfaceVisible(_ visible: Bool) {}
}
final class PromptQueueBarView: NSView, NSTextFieldDelegate {
    __QUEUE_METRICS__
    private lazy var heightConstraint = heightAnchor.constraint(equalToConstant: 0)
    private lazy var listHeightConstraint = listScroll.heightAnchor.constraint(equalToConstant: 0)
    private let inputField = NSTextField(string: "")
    private let addButton = NSButton(title: "", target: nil, action: nil)
    private let closeButton = NSButton(title: "", target: nil, action: nil)
    private let countLabel = NSTextField(labelWithString: "")
    private let listScroll = NSScrollView()
    private let listStack = NSStackView()
    private let inputRow = NSStackView(views: [])
    private let contentStack = NSStackView()
    override var isFlipped: Bool { true }
    init() {
        super.init(frame: .zero)
        buildView()
        isHidden = !FixtureState.showsQueue
        heightConstraint.constant = FixtureState.showsQueue ? Metrics.padding * 2 + Metrics.inputRowHeight : 0
    }
    required init?(coder: NSCoder) { fatalError() }
    func setPaneVisible(_ visible: Bool) {}
    @objc private func addToQueue() {}
    @objc private func closeClicked() {}
    __QUEUE_BUILD__
}
struct SurfaceFixture: NSViewRepresentable {
    let id: UUID
    func makeNSView(context: Context) -> NSView {
        let container = TerminalContainerView()
        container.focusOnAppear = false
        container.mount(SurfaceView(id: id), scrollbar: NSView(), queueBar: PromptQueueBarView())
        return container
    }
    func updateNSView(_ view: NSView, context: Context) {}
}
func descendants(_ root: NSView) -> [NSView] {
    [root] + root.subviews.flatMap(descendants)
}
struct LayoutFixture: View {
    let panes: [Pane]
    let width: CGFloat
    let height: CGFloat
    var showSplitChrome = true
    let tab = PaneTab()
    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(panes.enumerated()), id: \.element.id) { index, pane in
                PaneView(manager: TerminalManager(), project: Project(), tab: tab, pane: pane,
                         showSplitChrome: showSplitChrome, allowsMove: true, isMoveSource: false,
                         dropEdge: nil, onMove: { _ in }, onMoveEnded: {}, onSplit: { _ in },
                         onNewBrowserTab: { _ in }, onNewBrowserPane: { _ in },
                         onNewFileTab: { _ in }, onNewFilePane: { _ in })
                    .frame(width: width, height: height)
                    .offset(x: CGFloat(index) * (width + 10), y: 0)
            }
        }
        .frame(width: CGFloat(panes.count) * (width + 10), height: height, alignment: .topLeading)
    }
}
@main
struct PaneBoundsRegression {
    static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var checks = 0
        var failures = 0
        func check(_ value: Bool, _ name: String) {
            checks += 1
            print("\(value ? "PASS" : "FAIL") \(name)")
            if !value { failures += 1 }
        }
        func checkSurfaceEdges(_ surface: SurfaceView) {
            let container = surface.superview!
            let frame = surface.convert(surface.bounds, to: container)
            let bar = container.subviews.compactMap { $0 as? PromptQueueBarView }.first
            check(abs(frame.minX - container.bounds.minX) < 0.01,
                  "terminal left edge is full bleed: inset=\(frame.minX - container.bounds.minX)")
            check(abs(frame.maxX - container.bounds.maxX) < 0.01,
                  "terminal right edge is full bleed: inset=\(container.bounds.maxX - frame.maxX)")
            check(abs(frame.maxY - container.bounds.maxY) < 0.01,
                  "terminal top edge is full bleed: inset=\(container.bounds.maxY - frame.maxY)")
            let bottom = bar?.frame.maxY ?? container.bounds.minY
            check(abs(frame.minY - bottom) < 0.01,
                  "terminal meets queue or bottom without a gap or overlap: inset=\(frame.minY - bottom)")
        }
        for (width, height, showsQueue, showSplitChrome): (CGFloat, CGFloat, Bool, Bool) in [
            (360, 240, false, true), (160, 240, false, true),
            (80, 240, false, true), (32, 240, false, true),
            (360, 90, true, true), (160, 90, true, true),
            (80, 90, true, true), (32, 90, true, true),
            (806, 674, false, false), (1045, 674, false, false), (806, 674, true, false),
        ] {
            FixtureState.showsQueue = showsQueue
            let panes = (0..<(showSplitChrome ? 4 : 1)).map { _ in Pane(content: .session(TerminalSession())) }
            let hosting = NSHostingView(rootView: LayoutFixture(
                panes: panes, width: width, height: height, showSplitChrome: showSplitChrome
            ))
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1600, height: 360),
                                  styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            let root = NSView(frame: NSRect(x: 0, y: 0, width: 1600, height: 360))
            window.contentView = root
            hosting.frame = NSRect(x: 80, y: 40, width: CGFloat(panes.count) * (width + 10), height: height)
            root.addSubview(hosting)
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
            hosting.layoutSubtreeIfNeeded()
            let surfaces = descendants(hosting).compactMap { $0 as? SurfaceView }
            check(surfaces.count == panes.count, "all panes mount at width \(width), queue open=\(showsQueue)")
            for (index, pane) in panes.enumerated() {
                guard let surface = surfaces.first(where: { $0.id == pane.id }) else { continue }
                checkSurfaceEdges(surface)
                let frame = surface.convert(surface.bounds, to: hosting)
                let expectedMinX = CGFloat(index) * (width + 10)
                check(frame.minX >= expectedMinX - 0.5 && frame.maxX <= expectedMinX + width + 0.5,
                      "pane \(index) stays in allocated width \(width): x=\(frame.minX), width=\(frame.width)")
                check(frame.minY >= -0.5 && frame.maxY <= height + 0.5,
                      "pane \(index) stays in allocated height \(height)")
                let bar = surface.superview!.subviews.compactMap { $0 as? PromptQueueBarView }.first!
                let barFrame = bar.convert(bar.bounds, to: hosting)
                check(barFrame.minX >= expectedMinX - 0.5 && barFrame.maxX <= expectedMinX + width + 0.5,
                      "queue bar stays inside pane \(index)")
                check(bar.layer?.masksToBounds == true, "narrow queue content remains clipped inside its bar")
                if width == 360 {
                    let stack = bar.subviews.compactMap { $0 as? NSStackView }.first!
                    check(abs(stack.frame.maxX - (bar.bounds.width - 10)) < 0.5,
                          "queue controls fill the available width when it fits")
                }
            }
            if width == 360 || !showSplitChrome {
                // Reuse the same live surfaces while width changes, as it does
                // on every divider-drag update; static initial layout is not enough.
                for resizedWidth: CGFloat in [240, 160, 80, 32, 80, 160, width] {
                    hosting.rootView = LayoutFixture(
                        panes: panes, width: resizedWidth, height: height, showSplitChrome: showSplitChrome
                    )
                    hosting.setFrameSize(NSSize(width: CGFloat(panes.count) * (resizedWidth + 10), height: height))
                    hosting.layoutSubtreeIfNeeded()
                    RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.04))
                    hosting.layoutSubtreeIfNeeded()
                    let resized = descendants(hosting).compactMap { $0 as? SurfaceView }
                    check(Set(resized.map(ObjectIdentifier.init)) == Set(surfaces.map(ObjectIdentifier.init)),
                          "resizing to \(resizedWidth) preserves live terminal surfaces")
                    for (index, pane) in panes.enumerated() {
                        guard let surface = resized.first(where: { $0.id == pane.id }) else { continue }
                        checkSurfaceEdges(surface)
                        let frame = surface.convert(surface.bounds, to: hosting)
                        let expectedMinX = CGFloat(index) * (resizedWidth + 10)
                        check(frame.minX >= expectedMinX - 0.5 && frame.maxX <= expectedMinX + resizedWidth + 0.5,
                              "resize to \(resizedWidth) keeps pane \(index) aligned with its allocated edges")
                    }
                }
            }
            window.close()
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 806, height: 674),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let container = TerminalContainerView()
        container.focusOnAppear = false
        window.contentView = container
        let surface = SurfaceView(id: UUID())
        let scrollbar = NSView()
        container.mount(surface, scrollbar: scrollbar)
        for width: CGFloat in [806, 1045, 80, 806] {
            window.setContentSize(NSSize(width: width, height: 674))
            container.layoutSubtreeIfNeeded()
            checkSurfaceEdges(surface)
            check(abs(scrollbar.frame.maxX - container.bounds.maxX) < 0.01,
                  "scrollbar remains pinned to trailing edge without a queue bar")
        }
        window.close()
        print("Pane bounds regression: \(checks - failures) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
'''
fixture = fixture.replace("__QUEUE_METRICS__", queue_metrics).replace("__QUEUE_BUILD__", queue_build)
if legacy_header:
    fixture = fixture.replace("manager: TerminalManager(), project: Project(), tab:", "manager: TerminalManager(), tab:")
else:
    start = fixture.index("struct AgentStatusBadgeRepresentable:")
    end = fixture.index("struct PaneFocusRing:", start)
    fixture = fixture[:start] + fixture[end:]

with tempfile.TemporaryDirectory(prefix="zshell-pane-bounds-tests-") as directory:
    helper = Path(directory) / "PaneBoundsRegression.swift"
    helper.write_text("import AppKit\nimport SwiftUI\nimport Combine\n" + fixture + pane_view + header + reporter + terminal_container)
    executable = Path(directory) / "pane-bounds-tests"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", str(ROOT / "mac/zshell/ScrollEdgeMotion.swift"),
                    str(helper), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
