"""Replay native panel menu targets and Git write gates in a disposable repo.

Run: python3 -B mac/tests/test_panel_action_targets.py
This fixture compiles the production menu target classes and operation gate
unchanged. AppSettings is a small in-memory double; no user settings, windows,
terminal sessions, app builds, or Git remotes are used. A temporary Git index
proves that disabled and busy writes are refused, and enabled writes execute.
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
    swift = SUPPORT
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
                        "-module-cache-path", str(temporary / "modules"), str(source), "-o", str(binary)],
                       check=True, timeout=120)
        environment = dict(os.environ, CFFIXED_USER_HOME=str(temporary), HOME=str(temporary))
        subprocess.run([str(binary), str(repo)], env=environment, check=True, timeout=30)


SUPPORT = """
import AppKit
enum AppCommand { case renameFile, gitStageFile, terminateProcess, gitSync, gitPull, gitPush }
struct CommandShortcut { let character: Character; let modifiers: NSEvent.ModifierFlags }
@MainActor final class AppSettings {
    static let shared = AppSettings()
    var disabled = Set<AppCommand>()
    var bindings: [AppCommand: CommandShortcut] = [:]
    func isCommandEnabled(_ command: AppCommand) -> Bool { !disabled.contains(command) }
    func applyCommandShortcut(to item: NSMenuItem, for command: AppCommand) {
        let binding = isCommandEnabled(command) ? bindings[command] : nil
        item.keyEquivalent = binding.map { String($0.character) } ?? ""
        item.keyEquivalentModifierMask = binding?.modifiers ?? []
    }
}
@MainActor final class FixtureRows: NSObject, NSTableViewDataSource {
    let targets = ["unselected.txt", "selected.txt"]
    func numberOfRows(in tableView: NSTableView) -> Int { targets.count }
}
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
            settings.disabled = []
            settings.bindings[command] = CommandShortcut(character: "j", modifiers: [.command, .option])
            let stale = makeItem()
            check(stale.keyEquivalent == "j", "Native target uses custom binding")
            settings.disabled = [command]
            invoke(stale)
            check(executedTargets.isEmpty, "Disabling after menu creation refuses invocation")
            let disabled = makeItem()
            check(!disabled.isEnabled, "New native menu exposes disabled state")
            invoke(disabled)
            check(executedTargets.isEmpty, "Disabled target refuses invocation")
            settings.disabled = []
            settings.bindings[command] = CommandShortcut(character: "k", modifiers: [.control, .option])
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
        settings.disabled = [.gitStageFile]
        gate.execute(.gitStageFile, action: stage)
        check(writes == 0 && (try! git(["ls-files"])) == "", "Disabled stage leaves real index untouched")
        settings.disabled = []
        gate.model.isBusy = true
        gate.execute(.gitStageFile, action: stage)
        check(writes == 0 && (try! git(["ls-files"])) == "", "Busy lock leaves real index untouched")
        gate.model.isBusy = false
        gate.execute(.gitStageFile, action: stage)
        check(writes == 1 && (try! git(["ls-files"])) == "selected.txt\\n", "Enabled stage writes selected file to real index")
        settings.disabled = [.gitPush]
        gate.execute(.gitSync, action: stage)
        check(writes == 1, "Sync refuses disabled Push")
        settings.disabled = [.gitPull]
        check(!gate.canSync, "Sync with upstream refuses disabled Pull")
        gate.model.hasUpstream = false
        check(gate.canSync, "Publish-only sync does not require Pull")
        print("Native panel targets: \\(checks) checks passed")
    }
}
"""


if __name__ == "__main__":
    main()
