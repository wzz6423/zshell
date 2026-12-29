import AppKit
import Foundation

extension GitPanelNSView {
    fileprivate func validateCopyPath() -> Bool { canPerformCommand(.copyRelativePath) }
    fileprivate func executeCopyPath() -> Bool { performCommand(.copyRelativePath) }
    fileprivate func validateCommand(_ command: AppCommand) -> Bool { canPerformCommand(command) }
    fileprivate func executeCommand(_ command: AppCommand) -> Bool { performCommand(command) }
}

@main @MainActor
struct GitHistoryCopyPathTests {
    private static var checks = 0
    private static var failures = 0

    private static func check(_ condition: Bool, _ label: String) {
        checks += 1
        if !condition {
            failures += 1
            print("FAIL \(label)")
        }
    }

    private static func wait(_ label: String, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(15)
        while !condition(), Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        precondition(condition(), label)
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    static func main() throws {
        exit(try run() ? 0 : 1)
    }

    private static func run() throws -> Bool {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let pasteboard = NSPasteboard.general
        let savedItems = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        defer {
            pasteboard.clearContents()
            let items = savedItems.map { values in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            }
            pasteboard.writeObjects(items)
        }
        let model = GitStatusModel()
        model.sync(root: CommandLine.arguments[1])
        wait("Clean repository loads") { model.hasResolvedStatus && !model.isRefreshing && model.isRepo }
        check(model.totalChangeCount == 0, "Fixture has history and no changes")
        let panel = GitPanelNSView(frame: NSRect(x: 0, y: 0, width: 360, height: 800))
        let window = NSWindow(
            contentRect: panel.bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = panel
        defer {
            panel.detach()
            window.contentView = nil
            window.close()
        }
        var openedCommitDiff: (GitStatusModel.RecentCommit, GitStatusModel.RecentCommit.FileChange)?
        func configure(remote: Bool = false) {
            panel.configure(
                model: model, session: nil, isRemote: remote, fontScale: 1,
                openFile: { _ in }, openToSide: { _ in }, openDiff: { _, _ in },
                openCommitDiff: { commit, file in openedCommitDiff = (commit, file) },
                openWorktree: { _ in })
            panel.layoutSubtreeIfNeeded()
        }
        configure()
        let history = descendants(panel).compactMap { $0 as? RecentCommitsNSView }.first!
        let commit = model.recentCommits.first!
        func focusFile() {
            history.configure(
                commits: [commit], expandedCommitIDs: [commit.id], fontScale: 1,
                hasMoreCommits: false, isLoadingMore: false)
            let file = history.subviews.last!
            check(file.accessibilityPerformPress(), "Select production history file row")
            check(window.makeFirstResponder(file), "Focus production history file row")
        }
        func verifyCopy(_ enabled: Bool, _ label: String, path: String = CommandLine.arguments[3]) {
            pasteboard.clearContents()
            pasteboard.setString("unchanged sentinel", forType: .string)
            check(panel.validateCopyPath() == enabled, "\(label): validation")
            check(panel.executeCopyPath() == enabled, "\(label): execution")
            check(
                pasteboard.string(forType: .string) == (enabled ? path : "unchanged sentinel"),
                "\(label): exact clipboard path or no clipboard write")
        }
        focusFile()
        verifyCopy(true, "History selection without changes")
        check(history.subviews.first!.accessibilityPerformPress(), "Select commit without a file")
        check(window.makeFirstResponder(history.subviews.first!), "Focus commit without a file")
        verifyCopy(false, "Commit selection without a history file")
        let changedPath = "working.txt"
        try "working change\n".write(
            to: URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(changedPath),
            atomically: true, encoding: .utf8)
        model.refresh()
        wait("Changed file loads") { !model.isRefreshing && model.totalChangeCount == 1 }
        configure()
        focusFile()
        verifyCopy(true, "History selection with unselected changes")
        let table = descendants(panel).compactMap { $0 as? NSTableView }.first {
            $0.tableColumns.first?.identifier.rawValue == "change" && $0.numberOfRows == 1
        }!
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        check(window.makeFirstResponder(table), "Focus selected change")
        verifyCopy(true, "Ordinary changes keep their copy route", path: changedPath)
        focusFile()
        verifyCopy(true, "Focused history takes priority over selected changes")
        table.deselectAll(nil)
        model.initializeRepository()
        check(model.isBusy, "Real Git operation enters busy state synchronously")
        verifyCopy(true, "Busy repository allows read-only history copy")
        wait("Operation finishes") { !model.isBusy && !model.isRefreshing }
        configure()
        focusFile()
        AppSettings.shared.setCommandEnabled(false, for: .copyRelativePath)
        verifyCopy(false, "Disabled settings reject history copy")
        AppSettings.shared.setCommandEnabled(true, for: .copyRelativePath)
        configure(remote: true)
        focusFile()
        verifyCopy(false, "Remote panel rejects history copy")
        configure()
        let commitA = GitStatusModel.RecentCommit(
            hash: String(repeating: "a", count: 40),
            shortHash: "aaaaaaa",
            subject: "Commit A subject",
            author: "Fixture A",
            date: Date(timeIntervalSince1970: 1_700_000_100),
            parentHash: nil,
            references: [],
            files: [.init(status: "M", path: "dirA/fileA.txt", originalPath: nil)],
            omittedFileCount: 0
        )
        let commitB = GitStatusModel.RecentCommit(
            hash: String(repeating: "b", count: 40),
            shortHash: "bbbbbbb",
            subject: "Commit B subject",
            author: "Fixture B",
            date: Date(timeIntervalSince1970: 1_700_000_000),
            parentHash: commitA.hash,
            references: [],
            files: [.init(status: "M", path: "dirB/fileB.txt", originalPath: nil)],
            omittedFileCount: 0
        )
        history.configure(
            commits: [commitA, commitB],
            expandedCommitIDs: [commitA.id, commitB.id],
            fontScale: 1,
            hasMoreCommits: false,
            isLoadingMore: false
        )
        check(history.subviews.count == 4, "Two expanded commits render two headers and two file rows")
        check(history.subviews[3].accessibilityPerformPress(), "Select commit B file row so selectedCommitID is B")
        openedCommitDiff = nil
        check(window.makeFirstResponder(history.subviews[1]), "Focus commit A file row while commit B stays selected")
        check(panel.validateCommand(.openCommitDiff), "Focused commit A file row enables openCommitDiff")
        check(panel.executeCommand(.openCommitDiff), "Focused commit A file row executes openCommitDiff")
        check(
            openedCommitDiff?.0.id == commitA.id && openedCommitDiff?.1.path == "dirA/fileA.txt",
            "openCommitDiff resolves commit A instead of selectedCommitID B")
        verifyCopy(true, "Focused commit A file row copies commit A path", path: "dirA/fileA.txt")
        pasteboard.clearContents()
        pasteboard.setString("unchanged sentinel", forType: .string)
        check(panel.validateCommand(.gitCopyCommitHash), "Focused commit A file row enables gitCopyCommitHash")
        check(panel.executeCommand(.gitCopyCommitHash), "Focused commit A file row executes gitCopyCommitHash")
        check(pasteboard.string(forType: .string) == commitA.hash, "gitCopyCommitHash copies commit A hash")
        pasteboard.clearContents()
        pasteboard.setString("unchanged sentinel", forType: .string)
        check(panel.validateCommand(.gitCopyCommitMessage), "Focused commit A file row enables gitCopyCommitMessage")
        check(panel.executeCommand(.gitCopyCommitMessage), "Focused commit A file row executes gitCopyCommitMessage")
        check(pasteboard.string(forType: .string) == commitA.subject, "gitCopyCommitMessage copies commit A subject")

        history.configure(
            commits: [], expandedCommitIDs: [], fontScale: 1,
            hasMoreCommits: false, isLoadingMore: false)
        window.makeFirstResponder(nil)
        verifyCopy(false, "No history selection and no changes")
        model.sync(root: CommandLine.arguments[2])
        wait("Non-repository loads") { model.hasResolvedStatus && !model.isRefreshing && !model.isRepo }
        configure()
        verifyCopy(false, "Non-repository has no copy target")
        print("Git history copy routing: \(checks) checks, \(failures) failed")
        return failures == 0
    }
}
