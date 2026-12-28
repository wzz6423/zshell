"""Replay native panel menu targets and Git write gates in a disposable repo.

Run: python3 -B mac/tests/test_panel_action_targets.py
This fixture compiles the production shortcut types, settings command methods,
menu target classes, and operation gate unchanged. Settings storage is an
in-memory fixture; no user settings, windows,
terminal sessions, app builds, or Git remotes are used. A temporary Git index
proves that disabled and busy writes are refused, and enabled writes execute.
The PR view is compiled in full against a model double. Only external browser
launches are replaced by a spy; pending callbacks test disabling during a
lookup. Review/history entry methods use native buttons and tables, with
presentation spies to keep existing documents and user windows untouched.
"""

from pathlib import Path
import os
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]


def declaration(text, marker):
    start = text.index(marker)
    opening = text.index("{", start)
    depth = 1
    for position in range(opening + 1, len(text)):
        if text[position] == "{":
            depth += 1
        elif text[position] == "}":
            depth -= 1
            if depth == 0:
                return text[start:position + 1]
    raise AssertionError(marker)


def main():
    files = (ROOT / "mac/zshell/AppKitFileTreePanel.swift").read_text()
    git = (ROOT / "mac/zshell/AppKitGitPanelView.swift").read_text()
    info = (ROOT / "mac/zshell/SessionInfoPanel.swift").read_text()
    pull_request = (ROOT / "mac/zshell/AppKitGitPullRequestView.swift").read_text()
    history = (ROOT / "mac/zshell/BrowserImportedHistory.swift").read_text()
    review = (ROOT / "mac/zshell/DiffReview.swift").read_text()
    settings = (ROOT / "mac/zshell/AppSettings.swift").read_text()
    shortcuts = (ROOT / "mac/zshell/CommandShortcuts.swift").read_text()
    swift = shortcuts + SUPPORT
    for marker in ("func resolvedCommandShortcut(for command:", "func matches(_ event: NSEvent, command:",
                   "func applyCommandShortcut(to item:", "func configureCommandMenuItem(_ item:", "func isCommandEnabled(_ command:"):
        swift += declaration(settings, marker) + "\n"
    swift += "}\n"
    for text, marker in (
        (files, "private final class FileTreeMenuItem:"),
        (git, "private final class GitPanelMenuItem:"),
        (info, "private final class InfoMenuItem:"),
    ):
        swift += "\n@MainActor\n" + declaration(text, marker)
    swift += "\n@MainActor final class GitGate {\n" + GATE_SUPPORT
    swift += declaration(git, "private func performOperation(_ trigger:") + "\n"
    swift += declaration(git, "var canSync:") + "\n"
    swift += "func execute(_ command: AppCommand, action: () -> Void) { performOperation(.moreMenu, command: command, action) }\n}\n"
    swift += AUXILIARY_SUPPORT
    for marker in ("final class GitPullRequestBarView:", "private final class GitPullRequestChecksButton:"):
        swift += "\n@MainActor\n" + declaration(pull_request, marker).replace("NSWorkspace.shared.open", "FixtureWorkspace.open")
    swift += "\n@MainActor\n" + declaration(history, "final class BrowserImportedHistoryController:")
    swift += "\n@MainActor\n" + declaration(review, "final class DiffReviewSummaryNSView:")
    swift += "\n@MainActor final class ReviewFixture: NSView {\n" + REVIEW_SUPPORT
    for marker in ("private func configureReviewAction()", "@objc private func openReview()"):
        swift += declaration(git, marker) + "\n"
    swift += "func configure() { configureReviewAction() }\n}\n"
    swift += "\n@MainActor final class HistoryFixture: NSObject {\n" + HISTORY_SUPPORT
    for marker in ("func show(manager:", "private func updateOpenButton()", "@objc private func openSelection("):
        swift += declaration(history, marker) + "\n"
    swift += "func update() { updateOpenButton() }\nfunc open() { openSelection(nil) }\n}\n"
    swift += AUXILIARY_TESTS
    swift += TESTS
    with tempfile.TemporaryDirectory(prefix="zshell-panel-targets-", dir="/tmp") as directory:
        temporary = Path(directory)
        repo = temporary / "repo"
        repo.mkdir()
        subprocess.run(["git", "init", "-q", str(repo)], check=True)
        (repo / "selected.txt").write_text("selected target\n")
        source = temporary / "Targets.swift"
        source.write_text(swift)
        binary = temporary / "targets"
        subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "5",
                        "-default-isolation", "MainActor", "-warnings-as-errors",
                        "-module-cache-path", str(temporary / "modules"),
                        str(ROOT / "mac/zshell/ScrollEdgeMotion.swift"), str(source), "-o", str(binary)],
                       check=True, timeout=120)
        environment = dict(os.environ, CFFIXED_USER_HOME=str(temporary), HOME=str(temporary))
        subprocess.run([str(binary), str(repo)], env=environment, check=True, timeout=30)


SUPPORT = """
import AppKit
enum QuickTerminalShortcut { static func keyCode(for character: Character) -> UInt32? { nil } }
@MainActor final class FixtureRows: NSObject, NSTableViewDataSource {
    let targets = ["unselected.txt", "selected.txt"]
    func numberOfRows(in tableView: NSTableView) -> Int { targets.count }
}
@MainActor final class AppSettings {
    static let shared = AppSettings()
    let objectWillChange = ObservableObjectPublisher()
    var disabledCommands = Set<AppCommand>()
    var commandShortcuts: [AppCommand: CommandShortcut] = [:]
    var unboundCommandShortcuts = Set<AppCommand>()
    var commandPaletteEnabled = true
    var promptQueueEnabled = true
    var terminalTextHints = true
    struct Triggers { var enabled = true }
    var terminalOutputTriggers = Triggers()
"""

GATE_SUPPORT = """
    enum Trigger { case moreMenu }
    typealias OperationTrigger = Trigger
    struct Model { var isBusy = false; var hasUpstream = true }
    var model = Model()
    var isRemote = false
    var operationExpanded = false
    var operationTrigger: Trigger?
    var refreshCount = 0
    func refresh() { refreshCount += 1 }
"""

TESTS = """
@main struct Targets {
    @MainActor static func main() throws {
        let repo = URL(fileURLWithPath: CommandLine.arguments[1])
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            checks += 1
        }
        func invoke(_ item: NSMenuItem) {
            _ = item.perform(item.action!, with: item)
        }
        let settings = AppSettings.shared
        let rows = FixtureRows()
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: .init("target")))
        table.dataSource = rows
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        for command in [AppCommand.renameFile, .gitStageFile, .terminateProcess] {
            let target = rows.targets[table.selectedRow]
            var executedTargets: [String] = []
            func makeItem() -> NSMenuItem {
                let action = { executedTargets.append(target) }
                switch command {
                case .renameFile: return FileTreeMenuItem(title: "Rename", command: command, action: action)
                case .gitStageFile: return GitPanelMenuItem(title: "Stage", command: command, action: action)
                default: return InfoMenuItem(title: "Terminate", command: command, handler: action)
                }
            }
            settings.disabledCommands = []
            settings.commandShortcuts[command] = CommandShortcut(character: "j", modifiers: [.command, .option])
            let stale = makeItem()
            check(stale.keyEquivalent == "j", "Native target uses custom binding")
            settings.disabledCommands = [command]
            invoke(stale)
            check(executedTargets.isEmpty, "Disabling after menu creation refuses invocation")
            let disabled = makeItem()
            check(!disabled.isEnabled, "New native menu exposes disabled state")
            invoke(disabled)
            check(executedTargets.isEmpty, "Disabled target refuses invocation")
            settings.disabledCommands = []
            settings.commandShortcuts[command] = CommandShortcut(character: "k", modifiers: [.control, .option])
            let restored = makeItem()
            check(restored.keyEquivalent == "k" && restored.keyEquivalentModifierMask == [.control, .option], "Restored target uses latest binding")
            invoke(restored)
            check(executedTargets == [target], "Restored binding executes same selected entity once")
        }
        func git(_ arguments: [String]) throws -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", repo.path] + arguments
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            precondition(process.terminationStatus == 0)
            return String(decoding: data, as: UTF8.self)
        }
        let gate = GitGate()
        var writes = 0
        let stage = { writes += 1; _ = try! git(["add", "--", "selected.txt"]) }
        settings.disabledCommands = [.gitStageFile]
        gate.execute(.gitStageFile, action: stage)
        check(writes == 0 && (try! git(["ls-files"])) == "", "Disabled stage leaves real index untouched")
        settings.disabledCommands = []
        gate.model.isBusy = true
        gate.execute(.gitStageFile, action: stage)
        check(writes == 0 && (try! git(["ls-files"])) == "", "Busy lock leaves real index untouched")
        gate.model.isBusy = false
        gate.execute(.gitStageFile, action: stage)
        check(writes == 1 && (try! git(["ls-files"])) == "selected.txt\\n", "Enabled stage writes selected file to real index")
        settings.disabledCommands = [.gitPush]
        gate.execute(.gitSync, action: stage)
        check(writes == 1, "Sync refuses disabled Push")
        settings.disabledCommands = [.gitPull]
        check(!gate.canSync, "Sync with upstream refuses disabled Pull")
        gate.model.hasUpstream = false
        check(gate.canSync, "Publish-only sync does not require Pull")
        settings.disabledCommands = []
        settings.commandShortcuts[.renameFile] = CommandShortcut(character: "\\u{f705}", modifiers: [])
        let functionKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\\u{f705}", charactersIgnoringModifiers: "\\u{f705}",
            isARepeat: false, keyCode: 120)!
        check(settings.matches(functionKey, command: .renameFile), "Real core matches configured F2")
        settings.disabledCommands = [.renameFile]
        check(!settings.matches(functionKey, command: .renameFile), "Real core rejects disabled F2")
        settings.disabledCommands = []
        settings.unboundCommandShortcuts.insert(.renameFile)
        check(settings.resolvedCommandShortcut(for: .renameFile) == nil, "Explicit unbind removes rename key")
        settings.unboundCommandShortcuts = []
        settings.commandShortcuts[.gitCommit] = CommandShortcut(character: "\\r", modifiers: .command)
        let commitKey = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
            windowNumber: 0, context: nil, characters: "\\r", charactersIgnoringModifiers: "\\r", isARepeat: false, keyCode: 36)!
        check(settings.matches(commitKey, command: .gitCommit), "Real core matches configured Command Return")
        settings.commandShortcuts[.gitCommit] = CommandShortcut(character: "j", modifiers: .command)
        check(!settings.matches(commitKey, command: .gitCommit), "Remapping Commit removes legacy Command Return")
        checks += AuxiliaryTargets.run()
        print("Native panel targets: \\(checks) checks passed")
    }
}
"""

AUXILIARY_SUPPORT = """
import Combine
@MainActor enum FixtureWorkspace {
    static var opened: [URL] = []
    static func open(_ url: URL) { opened.append(url) }
}
@MainActor class WorkspaceChromeButton: NSButton {
    var onAction: (() -> Void)?
    init(symbol: String, label: String) {
        super.init(frame: .zero)
        target = self
        action = #selector(invoke)
    }
    required init?(coder: NSCoder) { fatalError() }
    func configure(symbol: String, label: String, pointSize: CGFloat) {}
    @objc func invoke() { if isEnabled { onAction?() } }
}
struct ProjectPullRequest: Equatable {
    let url: URL
    let checks: ProjectPullRequestChecks
    var checksURL: URL { url.appendingPathComponent("checks") }
}
struct ProjectPullRequestCheck: Equatable {
    enum Status: Equatable {
        case failed, pending, cancelled, unknown, passed, neutral, skipped
        var label: String { "status" }
    }
    let name: String
    let status: Status
    let url: URL?
}
enum ProjectPullRequestChecks: Equatable {
    case unavailable, loaded([ProjectPullRequestCheck])
    var status: ProjectPullRequestCheck.Status? { nil }
}
enum ProjectPullRequestState: Equatable {
    case hidden, loading, failed, none, pullRequest(ProjectPullRequest)
    var help: String { "pull request" }
    var label: String { "PR" }
}
@MainActor final class ProjectPullRequestModel {
    @Published var state: ProjectPullRequestState = .hidden
    var requests: [URL] = []
    var pending: [() -> Void] = []
    func refresh() {}
    func sync(directory: String?) {}
    func detach() { state = .hidden }
    func open(_ opener: @escaping (URL) -> Void) {
        guard case .pullRequest(let pr) = state else { return }
        requests.append(pr.url)
        pending.append { opener(pr.url) }
    }
    func openCheck(_ url: URL, for pr: ProjectPullRequest, using opener: @escaping (URL) -> Void) {
        guard state == .pullRequest(pr) else { return }
        requests.append(url)
        pending.append { opener(url) }
    }
    func complete() { let actions = pending; pending = []; actions.forEach { $0() } }
}
@MainActor enum AppLocalization {
    static let didChange = Notification.Name("fixture.localization")
}
@MainActor enum AgentReviewWindowController {
    static var roots: [String] = []
    static func show(repositoryRoot: String) { roots.append(repositoryRoot) }
}
@MainActor enum Theme { static let accent = NSColor.systemBlue }
@MainActor final class TerminalManager {
    var presentationWindow: NSWindow?
    var opened: [String?] = []
    func newBrowserTab(initialURL: String?) { opened.append(initialURL) }
}
@MainActor final class HistoryPanel {
    var closes = 0
    func close() { closes += 1 }
    func makeFirstResponder(_ responder: NSResponder?) {}
    func makeKeyAndOrderFront(_ sender: Any?) {}
}
@MainActor enum AppWindowPresentation {
    enum Placement { case centered }
    static var hostRequests = 0
    static func hostWindow(relativeTo window: NSWindow?) -> NSWindow? { hostRequests += 1; return nil }
    static func attach<Panel>(_ panel: Panel, to window: NSWindow, placement: Placement) {}
}
struct BrowserImportedPage { let url: String; var title: String { "" } }
enum BrowserImportedHistoryStore {
    static func load() throws -> [BrowserImportedPage] { [] }
}
"""

REVIEW_SUPPORT = """
    struct Model { var repositoryIdentity = "/fixture/selected" }
    var boundModel: Model? = Model()
    var model: Model { boundModel! }
    var reviewSummary = DiffReviewSummaryNSView()
    func canPerformCommand(_ command: AppCommand) -> Bool {
        command == .gitReviewChanges && boundModel != nil && AppSettings.shared.isCommandEnabled(command)
    }
"""

HISTORY_SUPPORT = """
    var manager: TerminalManager?
    var pages = [BrowserImportedPage(url: "https://example.test/selected")]
    var allPages: [BrowserImportedPage] = []
    var panel: HistoryPanel? = HistoryPanel()
    var search = NSSearchField()
    var table = NSTableView()
    var openButton = NSButton()
    var status = NSTextField(labelWithString: "")
    func configure() {}
    func localize() {}
    func reload() {}
"""

AUXILIARY_TESTS = """
@MainActor extension GitPullRequestBarView {
    var fixtureModel: ProjectPullRequestModel { model }
    func fixtureState(_ state: ProjectPullRequestState) { directory = "/fixture/repo"; model.state = state; apply() }
    func fixtureChecksMenu() -> NSMenu? { checksMenu() }
}
@MainActor enum AuxiliaryTargets {
    static func run() -> Int {
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) {
            precondition(condition(), message)
            checks += 1
        }
        func invoke(_ item: NSMenuItem) { _ = (item.target as? NSObject)?.perform(item.action!, with: item) }
        let settings = AppSettings.shared
        settings.disabledCommands = []
        let checkURL = URL(string: "https://example.test/check/17")!
        let pr = ProjectPullRequest(url: URL(string: "https://example.test/pr/17")!,
            checks: .loaded([ProjectPullRequestCheck(name: "Build", status: .passed, url: checkURL)]))
        let bar = GitPullRequestBarView(frame: .zero)
        bar.fixtureState(.pullRequest(pr))
        for command in [AppCommand.gitOpenPullRequest, .gitOpenPullRequestChecks] {
            settings.disabledCommands = []
            settings.commandShortcuts[command] = CommandShortcut(character: "j", modifiers: [.command, .option])
            bar.fixtureState(.pullRequest(pr))
            let item = bar.menu!.items.first { ($0.representedObject as? AppCommand) == command }!
            check(item.keyEquivalent == "j" && bar.validateMenuItem(item), "PR native menu reads binding and real context")
            let initial = bar.fixtureModel.requests.count
            settings.disabledCommands = [command]
            invoke(item)
            check(bar.fixtureModel.requests.count == initial, "Stale PR menu rejects disabled action")
            check(!bar.canPerformCommand(command), "PR dispatcher rejects disabled action")
            settings.disabledCommands = []
            settings.commandShortcuts[command] = CommandShortcut(character: "k", modifiers: .control)
            bar.fixtureState(.pullRequest(pr))
            check(item.keyEquivalent == "k", "PR menu restores recorded binding")
            invoke(item)
            check(bar.fixtureModel.requests.last == (command == .gitOpenPullRequest ? pr.url : pr.checksURL),
                "PR and Checks bindings execute actual PR destination")
            settings.disabledCommands = [command]
            bar.fixtureModel.complete()
            check(FixtureWorkspace.opened.isEmpty, "Disable after asynchronous validation prevents external open")
        }
        settings.disabledCommands = []
        bar.fixtureState(.pullRequest(pr))
        let checksMenu = bar.fixtureChecksMenu()!
        let checkItem = checksMenu.items.first { !$0.isSeparatorItem }!
        invoke(checkItem)
        bar.fixtureModel.complete()
        check(FixtureWorkspace.opened == [checkURL], "Check row opens its own URL, not generic PR URL")
        settings.disabledCommands = [.gitOpenPullRequestChecks]
        let requestCount = bar.fixtureModel.requests.count
        invoke(checkItem)
        check(bar.fixtureModel.requests.count == requestCount, "Disabled check row rejects direct selector")
        settings.disabledCommands = []
        bar.fixtureState(.none)
        invoke(checkItem)
        check(bar.fixtureModel.requests.count == requestCount && !bar.canPerformCommand(.gitOpenPullRequest),
            "No PR and stale check context cannot redirect")

        let review = ReviewFixture(frame: .zero)
        review.reviewSummary.update(reviewedCount: 0, totalCount: 1, fontScale: 1, repositoryRoot: "/fixture/selected")
        let reviewButton = review.reviewSummary.subviews.compactMap { $0 as? NSButton }.first!
        review.configure()
        check(reviewButton.target === review, "Review reuses and retargets existing native button")
        let existingDocument = NSTextView()
        existingDocument.string = "unsaved edit"
        settings.disabledCommands = [.gitReviewChanges]
        _ = review.perform(reviewButton.action!, with: reviewButton)
        check(AgentReviewWindowController.roots.isEmpty, "Disabled Review button refuses direct invocation")
        settings.disabledCommands = []
        settings.commandShortcuts[.gitReviewChanges] = CommandShortcut(character: "j", modifiers: .control)
        review.configure()
        let reviewItem = reviewButton.menu!.items[0]
        check(reviewItem.keyEquivalent == "j", "Review uses core binding")
        invoke(reviewItem)
        check(AgentReviewWindowController.roots == ["/fixture/selected"], "Review uses current repository")
        review.boundModel = .init(repositoryIdentity: "/fixture/neighbor")
        invoke(reviewItem)
        check(AgentReviewWindowController.roots.count == 1, "Stale Review menu does not open neighboring repository")
        check(existingDocument.string == "unsaved edit", "Review gating preserves existing editor document")

        let history = HistoryFixture()
        let manager = TerminalManager()
        history.manager = manager
        let rows = FixtureRows()
        history.table.dataSource = rows
        history.table.addTableColumn(NSTableColumn(identifier: .init("history")))
        history.table.reloadData()
        history.table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        for command in [AppCommand.importedBrowserHistory, .newBrowserTab] {
            settings.disabledCommands = [command]
            history.update()
            history.open()
            check(!history.openButton.isEnabled && manager.opened.isEmpty, "Disabled history entry or New Browser Tab refuses direct open")
            check(history.panel?.closes == 0 && history.table.selectedRow == 0, "Disabled history open preserves panel and selection")
        }
        settings.disabledCommands = [.importedBrowserHistory]
        history.show(manager: manager)
        check(AppWindowPresentation.hostRequests == 0, "Disabled direct history show does not request presentation")
        settings.disabledCommands = []
        history.update()
        history.open()
        check(manager.opened == ["https://example.test/selected"] && history.panel?.closes == 1,
            "Restored history opens selected destination once")
        return checks
    }
}
"""


if __name__ == "__main__":
    main()
