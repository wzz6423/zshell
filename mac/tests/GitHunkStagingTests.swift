import AppKit
import Foundation
@testable import zshell

@main
struct GitHunkStagingTests {
    @MainActor static var checks = 0
    @MainActor static var failures = 0

    @MainActor static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            fputs("FAIL: \(message)\n", stderr)
        }
    }

    @MainActor static func pump(until condition: () -> Bool, timeout: TimeInterval = 5, _ message: String) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        check(condition(), message)
    }

    @MainActor static func pumpBrief(_ duration: TimeInterval = 0.08) {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: duration))
    }

    static func descendants(_ view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants($0) }
    }

    static func isSuccess(_ result: Result<Void, GitHunkError>) -> Bool {
        if case .success = result { return true }
        return false
    }

    static func runGit(_ args: [String], in repo: URL) -> GitCommandDataResult {
        let result = GitCommandRunner.runData(args, in: repo.path)
        return result
    }

    @discardableResult
    static func mustGit(_ args: [String], in repo: URL) -> Data {
        let result = runGit(args, in: repo)
        precondition(result.status == 0, "git \(args.joined(separator: " ")) failed: \(result.stderr)")
        return result.stdout
    }

    static func initRepo(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        mustGit(["init", "-b", "main"], in: url)
        mustGit(["config", "user.name", "Test User"], in: url)
        mustGit(["config", "user.email", "test@example.com"], in: url)
        mustGit(["config", "core.autocrlf", "false"], in: url)
    }

    static func writeData(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: .atomic)
    }

    static func writeText(_ text: String, to url: URL) throws {
        try writeData(Data(text.utf8), to: url)
    }

    static func readData(_ url: URL) throws -> Data {
        try Data(contentsOf: url)
    }

    static func makeMultiLineBase(count: Int = 25, eol: String = "\n", trailingEOL: Bool = true) -> String {
        let lines = (1 ... count).map { "line \($0)" }
        return lines.joined(separator: eol) + (trailingEOL ? eol : "")
    }

    @MainActor static func waitForLoad(_ diff: DiffTab) {
        pump(until: { !diff.isLoading }, "\(diff.path) finished loading")
    }

    @MainActor static func testMultiHunkLifecycle(root: URL) throws {
        let repo = root.appendingPathComponent("multi-hunk")
        try initRepo(at: repo)
        let file = repo.appendingPathComponent("multi.txt")
        let base = makeMultiLineBase()
        try writeText(base, to: file)
        mustGit(["add", "multi.txt"], in: repo)
        mustGit(["commit", "-m", "initial"], in: repo)

        let modified =
            base
            .replacingOccurrences(of: "line 2\n", with: "line 2 edited\n")
            .replacingOccurrences(of: "line 22\n", with: "line 22 edited\n")
        try writeText(modified, to: file)

        guard case .success(let fileSet) = GitHunkPatch.loadHunks(path: "multi.txt", staged: false, in: repo.path) else {
            check(false, "loadHunks succeeds on multi-hunk file")
            return
        }
        check(fileSet.hunks.count == 2, "multi-hunk file produces 2 hunks (got \(fileSet.hunks.count))")
        check(fileSet.hunks[0].id != fileSet.hunks[1].id, "each hunk has a unique stable id")
        check(fileSet.hunks[0].summary.hasPrefix("L"), "hunk summary uses L-range format: \(fileSet.hunks[0].summary)")
        check(GitHunkPatch.singleHunkPatch(from: fileSet, at: -1) == nil, "negative index returns nil patch")
        check(GitHunkPatch.singleHunkPatch(from: fileSet, at: 2) == nil, "out-of-range index returns nil patch")
        check(
            GitHunkPatch.singleHunkPatch(from: GitFileHunkSet(fileHeader: Data(), hunks: fileSet.hunks), at: 0) == nil,
            "empty file header returns nil patch"
        )
        check(GitHunkPatch.singleHunkPatch(from: fileSet, at: 0) != nil, "valid index builds single-hunk patch")

        // Stage hunk 0 only and confirm partial index vs worktree.
        let stageResult = GitHunkPatch.stageHunk(from: fileSet, at: 0, in: repo.path)
        check(isSuccess(stageResult), "stageHunk stages hunk 0")
        let indexAfterStage = String(decoding: mustGit(["show", ":multi.txt"], in: repo), as: UTF8.self)
        check(indexAfterStage.contains("line 2 edited\n"), "index contains staged hunk 0")
        check(!indexAfterStage.contains("line 22 edited\n"), "index omits unstaged hunk 1")
        let worktreeAfterStage = String(decoding: try readData(file), as: UTF8.self)
        check(worktreeAfterStage == modified, "worktree still retains both hunks")

        // Reload both sides.
        if case .success(let remainingUnstaged) = GitHunkPatch.loadHunks(path: "multi.txt", staged: false, in: repo.path),
            case .success(let currentStaged) = GitHunkPatch.loadHunks(path: "multi.txt", staged: true, in: repo.path)
        {
            check(remainingUnstaged.hunks.count == 1, "one unstaged hunk remains")
            check(currentStaged.hunks.count == 1, "one staged hunk exists")

            // Unstage hunk 0 back to worktree.
            let unstageResult = GitHunkPatch.unstageHunk(from: currentStaged, at: 0, in: repo.path)
            check(isSuccess(unstageResult), "unstageHunk restores hunk 0 out of index")
            let stagedDiff = mustGit(["diff", "--cached"], in: repo)
            check(stagedDiff.isEmpty, "index matches HEAD after unstaging")
            let worktreeAfterUnstage = String(decoding: try readData(file), as: UTF8.self)
            check(worktreeAfterUnstage == modified, "worktree preserves both hunks after unstaging")
        } else {
            check(false, "reloading staged and unstaged hunks succeeds")
        }

        // Discard hunk 0 only while keeping hunk 1 intact.
        if case .success(let freshSet) = GitHunkPatch.loadHunks(path: "multi.txt", staged: false, in: repo.path) {
            check(freshSet.hunks.count == 2, "fresh unstaged hunk set has 2 hunks before discard")
            let discardResult = GitHunkPatch.discardHunk(from: freshSet, at: 0, in: repo.path)
            check(isSuccess(discardResult), "discardHunk restores hunk 0")
            let afterDiscard = String(decoding: try readData(file), as: UTF8.self)
            check(!afterDiscard.contains("line 2 edited\n") && afterDiscard.contains("line 2\n"), "hunk 0 reverted in worktree")
            check(afterDiscard.contains("line 22 edited\n"), "hunk 1 preserved in worktree")
        } else {
            check(false, "reload before discard succeeds")
        }
    }

    @MainActor static func testStaleHunkRefusal(root: URL) throws {
        let repo = root.appendingPathComponent("stale-hunk")
        try initRepo(at: repo)
        let file = repo.appendingPathComponent("stale.txt")
        let base = makeMultiLineBase()
        try writeText(base, to: file)
        mustGit(["add", "stale.txt"], in: repo)
        mustGit(["commit", "-m", "initial"], in: repo)

        let modified =
            base
            .replacingOccurrences(of: "line 2\n", with: "line 2 v1\n")
            .replacingOccurrences(of: "line 22\n", with: "line 22 v1\n")
        try writeText(modified, to: file)

        guard case .success(let staleSet) = GitHunkPatch.loadHunks(path: "stale.txt", staged: false, in: repo.path) else {
            check(false, "initial stale fixture loads hunks")
            return
        }

        // DiffTab catches stale worktree edit even when index is unchanged.
        let tab = DiffTab(repoRoot: repo.path, path: "stale.txt", staged: false, untracked: false, origPath: nil)
        waitForLoad(tab)
        check(tab.hunks.count == 2, "DiffTab loads 2 hunks before external edit")
        let externallyEdited = modified.replacingOccurrences(of: "line 2 v1\n", with: "line 2 external\n")
        try writeText(externallyEdited, to: file)
        tab.stageSelectedHunk()
        pump(until: { !tab.isApplyingHunk }, "DiffTab finishes stale stage check")
        check(tab.hunkActionError != nil, "DiffTab refuses stale worktree hunk with error")
        let indexAfterDiffTabRefusal = String(decoding: mustGit(["show", ":stale.txt"], in: repo), as: UTF8.self)
        check(indexAfterDiffTabRefusal == base, "index remains uncorrupted after stale DiffTab stage refusal")

        // Direct discardHunk refuses stale worktree content.
        let staleDiscard = GitHunkPatch.discardHunk(from: staleSet, at: 0, in: repo.path)
        if case .failure(.staleHunk) = staleDiscard {
            check(true, "discardHunk rejects stale worktree hunk")
        } else {
            check(false, "discardHunk should return .staleHunk, got \(staleDiscard)")
        }

        // Direct stageHunk refuses stale index content.
        let indexDiverged = base.replacingOccurrences(of: "line 2\n", with: "line 2 index-change\n")
        try writeText(indexDiverged, to: file)
        mustGit(["add", "stale.txt"], in: repo)
        let staleStage = GitHunkPatch.stageHunk(from: staleSet, at: 0, in: repo.path)
        if case .failure(.staleHunk) = staleStage {
            check(true, "stageHunk rejects stale index hunk")
        } else {
            check(false, "stageHunk should return .staleHunk, got \(staleStage)")
        }

        // Direct unstageHunk refuses stale index content.
        let staleUnstage = GitHunkPatch.unstageHunk(from: staleSet, at: 0, in: repo.path)
        if case .failure(.staleHunk) = staleUnstage {
            check(true, "unstageHunk rejects stale index hunk")
        } else {
            check(false, "unstageHunk should return .staleHunk, got \(staleUnstage)")
        }
        let finalIndex = String(decoding: mustGit(["show", ":stale.txt"], in: repo), as: UTF8.self)
        check(finalIndex == indexDiverged, "index unchanged after stale stage/unstage attempts")
    }

    @MainActor static func testCRLFAndNoNewlineAtEOF(root: URL) throws {
        let repo = root.appendingPathComponent("crlf-noeol")
        try initRepo(at: repo)
        let file = repo.appendingPathComponent("crlf.txt")
        let base = makeMultiLineBase(count: 25, eol: "\r\n", trailingEOL: false)
        try writeData(Data(base.utf8), to: file)
        mustGit(["add", "crlf.txt"], in: repo)
        mustGit(["commit", "-m", "initial crlf"], in: repo)

        let modified =
            base
            .replacingOccurrences(of: "line 2\r\n", with: "line 2 crlf\r\n")
            .replacingOccurrences(of: "line 25", with: "line 25 noeol")
        try writeData(Data(modified.utf8), to: file)

        guard case .success(let fileSet) = GitHunkPatch.loadHunks(path: "crlf.txt", staged: false, in: repo.path) else {
            check(false, "loadHunks succeeds on CRLF + no-EOF-newline file")
            return
        }
        check(fileSet.hunks.count == 2, "CRLF file yields 2 hunks")
        let lastHunkLines = fileSet.hunks[1].lines
        check(
            lastHunkLines.contains(where: { $0.contains(0x0D) }),
            "raw CRLF bytes preserved in hunk lines"
        )
        check(
            lastHunkLines.contains(where: { String(decoding: $0, as: UTF8.self).hasPrefix("\\ No newline at end of file") }),
            "\\ No newline at end of file marker preserved"
        )

        check(isSuccess(GitHunkPatch.stageHunk(from: fileSet, at: 1, in: repo.path)), "stage last CRLF/no-EOF hunk")
        let stagedBytes = mustGit(["show", ":crlf.txt"], in: repo)
        let expectedStaged = base.replacingOccurrences(of: "line 25", with: "line 25 noeol")
        check(stagedBytes == Data(expectedStaged.utf8), "staged bytes preserve CRLF, no trailing newline, and omit hunk 0")

        if case .success(let stagedSet) = GitHunkPatch.loadHunks(path: "crlf.txt", staged: true, in: repo.path) {
            check(stagedSet.hunks.count == 1, "one staged CRLF hunk loaded")
            check(isSuccess(GitHunkPatch.unstageHunk(from: stagedSet, at: 0, in: repo.path)), "unstage CRLF/no-EOF hunk")
            let restoredBytes = mustGit(["show", ":crlf.txt"], in: repo)
            check(restoredBytes == Data(base.utf8), "unstaging restores exact HEAD CRLF/no-EOF bytes")
        } else {
            check(false, "staged CRLF hunk load succeeds")
        }
    }

    @MainActor static func testUnbornRepository(root: URL) throws {
        let repo = root.appendingPathComponent("unborn")
        try initRepo(at: repo)
        let file = repo.appendingPathComponent("unborn.txt")
        let initial = "alpha\nbeta\ngamma\n"
        try writeText(initial, to: file)
        mustGit(["add", "unborn.txt"], in: repo)

        // Modify worktree after initial staging with no HEAD commit.
        let edited = "alpha\nbeta changed\ngamma\n"
        try writeText(edited, to: file)

        guard case .success(let stagedSet) = GitHunkPatch.loadHunks(path: "unborn.txt", staged: true, in: repo.path) else {
            check(false, "loadHunks succeeds for staged file in unborn repo")
            return
        }
        check(stagedSet.hunks.count == 1, "unborn staged diff has 1 hunk")

        guard case .success(let unstagedSet) = GitHunkPatch.loadHunks(path: "unborn.txt", staged: false, in: repo.path) else {
            check(false, "loadHunks succeeds for unstaged file in unborn repo")
            return
        }
        check(unstagedSet.hunks.count == 1, "unborn unstaged diff has 1 hunk")
        check(isSuccess(GitHunkPatch.stageHunk(from: unstagedSet, at: 0, in: repo.path)), "stage hunk in unborn repo")
        let stagedContent = String(decoding: mustGit(["show", ":unborn.txt"], in: repo), as: UTF8.self)
        check(stagedContent == edited, "unborn index updated with unstaged hunk")

        if case .success(let refreshedStaged) = GitHunkPatch.loadHunks(path: "unborn.txt", staged: true, in: repo.path) {
            check(
                isSuccess(GitHunkPatch.unstageHunk(from: refreshedStaged, at: 0, in: repo.path)),
                "unstage hunk in unborn repo"
            )
            let lsFiles = mustGit(["ls-files", "--", "unborn.txt"], in: repo)
            check(lsFiles.isEmpty, "unstaging sole hunk of unborn added file removes index entry")
        } else {
            check(false, "reload staged unborn file succeeds")
        }
    }

    @MainActor static func testGuardsAndGitStatusRefresh(root: URL) throws {
        // Verify command metadata.
        for command in [AppCommand.gitStageHunk, .gitUnstageHunk, .gitDiscardHunk] {
            check(command.defaultShortcut == nil, "\(command.rawValue) defaultShortcut is nil")
            check(command.category == .git, "\(command.rawValue) is in .git category")
            check(!command.title.hasSuffix("…") && !command.title.hasSuffix("..."), "\(command.rawValue) title has no ellipsis")
        }

        let repo = root.appendingPathComponent("guards")
        try initRepo(at: repo)
        let file = repo.appendingPathComponent("guard.txt")
        let base = makeMultiLineBase()
        try writeText(base, to: file)
        mustGit(["add", "guard.txt"], in: repo)
        mustGit(["commit", "-m", "base"], in: repo)
        let headOID = String(decoding: mustGit(["rev-parse", "HEAD"], in: repo), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let modified =
            base
            .replacingOccurrences(of: "line 2\n", with: "line 2 mod\n")
            .replacingOccurrences(of: "line 22\n", with: "line 22 mod\n")
        try writeText(modified, to: file)

        // Historical commit diff has no hunk actions.
        let historyTab = DiffTab(
            repoRoot: repo.path, path: "guard.txt", staged: false, untracked: false, origPath: nil,
            commitHash: headOID
        )
        waitForLoad(historyTab)
        check(historyTab.hunks.isEmpty && !historyTab.canUseHunkActions, "historical commit diff disables hunk actions")

        // Untracked file diff has no hunk actions.
        let untrackedFile = repo.appendingPathComponent("new.txt")
        try writeText("hello\n", to: untrackedFile)
        let untrackedTab = DiffTab(repoRoot: repo.path, path: "new.txt", staged: false, untracked: true, origPath: nil)
        waitForLoad(untrackedTab)
        check(untrackedTab.hunks.isEmpty && !untrackedTab.canUseHunkActions, "untracked diff disables hunk actions")

        // Live unstaged tab refreshes GitStatusModel via gitIndexDidChange.
        let statusModel = GitStatusModel()
        statusModel.sync(root: repo.path)
        pump(until: { statusModel.hasResolvedStatus && statusModel.isRepo }, "GitStatusModel resolved guards repo")
        check(
            statusModel.stagedEntries.isEmpty && statusModel.changedEntries.contains { $0.path == "guard.txt" },
            "initial status sees guard.txt unstaged")

        let liveTab = DiffTab(repoRoot: repo.path, path: "guard.txt", staged: false, untracked: false, origPath: nil)
        waitForLoad(liveTab)
        check(liveTab.canUseHunkActions && liveTab.hunks.count == 2, "live tab enables hunk actions")

        // Dirty guard.
        liveTab.updateEditedContent(fileID: liveTab.web.fileID, contents: modified + "extra\n")
        check(liveTab.isDirty && !liveTab.canUseHunkActions && !liveTab.canStageSelectedHunk, "dirty diff disables hunk actions")
        liveTab.stageSelectedHunk()
        pumpBrief()
        check(liveTab.hunks.count == 2, "dirty stage attempt is ignored")
        liveTab.updateEditedContent(fileID: liveTab.web.fileID, contents: modified)
        check(!liveTab.isDirty && liveTab.canUseHunkActions, "reverting dirty buffer re-enables hunk actions")

        // Editing guard.
        liveTab.setEditing(true)
        check(!liveTab.canUseHunkActions, "edit mode disables hunk actions")
        liveTab.setEditing(false)
        check(liveTab.canUseHunkActions, "leaving edit mode re-enables hunk actions")

        // Disabled command guard + Command Palette / TerminalManager routing.
        AppSettings.shared.setCommandEnabled(false, for: .gitStageHunk)
        defer { AppSettings.shared.setCommandEnabled(true, for: .gitStageHunk) }
        check(!liveTab.canStageSelectedHunk && liveTab.canDiscardSelectedHunk, "disabling gitStageHunk leaves discard enabled")
        AppSettings.shared.setCommandEnabled(true, for: .gitStageHunk)

        let manager = TerminalManager()
        let project = Project(fallbackName: "hunk-test", manager: manager, createInitialSession: false)
        manager.projects = [project]
        manager.selectedProjectID = project.id
        project.openDiff(repoRoot: repo.path, path: "guard.txt", staged: false, untracked: false, origPath: nil)
        let routedDiff = project.selectedTab!.diffs.first!
        waitForLoad(routedDiff)
        manager.panelTab = .files // Hunk commands work even when Git sidebar is not active.
        let paletteIDs = Set(PaletteCommand.gitHunkCommands(for: manager).map(\.id))
        check(
            paletteIDs == [AppCommand.gitStageHunk.rawValue, AppCommand.gitDiscardHunk.rawValue],
            "Command Palette exposes Stage/Discard Hunk for focused unstaged diff regardless of active sidebar tab (got \(paletteIDs))"
        )
        AppSettings.shared.setCommandEnabled(false, for: .gitStageHunk)
        check(!manager.canPerformPanelCommand(.gitStageHunk), "TerminalManager honors disabled gitStageHunk")
        AppSettings.shared.setCommandEnabled(true, for: .gitStageHunk)
        manager.projects = []

        // expectedHunkID mismatch guard on discardSelectedHunk.
        liveTab.discardSelectedHunk(expectedHunkID: "mismatch-id")
        check(liveTab.hunkActionError != nil, "expectedHunkID mismatch reports error")
        check(String(decoding: try readData(file), as: UTF8.self) == modified, "mismatch discard leaves file untouched")

        // Stage via DiffTab and verify GitStatusModel refreshes staged counts automatically.
        liveTab.hunkActionError = nil
        liveTab.stageSelectedHunk()
        pump(
            until: {
                !liveTab.isApplyingHunk && !liveTab.isLoading
                    && statusModel.stagedEntries.contains { $0.path == "guard.txt" }
            },
            "DiffTab.stageSelectedHunk reloads diff and refreshes GitStatusModel via gitIndexDidChange"
        )
        check(liveTab.hunks.count == 1, "liveTab shows 1 remaining unstaged hunk after staging hunk 0")
        check(statusModel.stagedEntries.contains { $0.path == "guard.txt" }, "GitStatusModel lists guard.txt staged")
        check(statusModel.changedEntries.contains { $0.path == "guard.txt" }, "GitStatusModel still lists guard.txt unstaged")

        // Unmerged conflict guard.
        mustGit(["checkout", "--", "guard.txt"], in: repo)
        mustGit(["reset", "HEAD", "--", "guard.txt"], in: repo)
        mustGit(["checkout", "-b", "branch-b"], in: repo)
        try writeText(base.replacingOccurrences(of: "line 2\n", with: "line 2 from branch-b\n"), to: file)
        mustGit(["commit", "-am", "branch b"], in: repo)
        mustGit(["checkout", "main"], in: repo)
        try writeText(base.replacingOccurrences(of: "line 2\n", with: "line 2 from main\n"), to: file)
        mustGit(["commit", "-am", "main change"], in: repo)
        let mergeResult = runGit(["merge", "branch-b"], in: repo)
        check(mergeResult.status != 0, "created real merge conflict")
        let conflictTab = DiffTab(repoRoot: repo.path, path: "guard.txt", staged: false, untracked: false, origPath: nil)
        waitForLoad(conflictTab)
        check(
            conflictTab.isUnmerged && conflictTab.hunks.isEmpty && !conflictTab.canUseHunkActions, "unmerged conflict disables hunk actions"
        )
    }

    @MainActor static func testAppKitControlsAndDiscardSheet(root: URL) throws {
        let savedLanguage = AppLanguage.saved
        defer {
            AppLocalization.apply(savedLanguage)
            for cmd in [AppCommand.gitStageHunk, .gitUnstageHunk, .gitDiscardHunk] {
                AppSettings.shared.setCommandEnabled(true, for: cmd)
            }
        }
        AppLocalization.apply(.english)
        for cmd in [AppCommand.gitStageHunk, .gitUnstageHunk, .gitDiscardHunk] {
            AppSettings.shared.setCommandEnabled(true, for: cmd)
        }

        let repo = root.appendingPathComponent("ui-controls")
        try initRepo(at: repo)
        let file = repo.appendingPathComponent("sample.txt")
        let base = makeMultiLineBase()
        try writeText(base, to: file)
        mustGit(["add", "sample.txt"], in: repo)
        mustGit(["commit", "-m", "init"], in: repo)
        let modified =
            base
            .replacingOccurrences(of: "line 2\n", with: "line 2 ui\n")
            .replacingOccurrences(of: "line 22\n", with: "line 22 ui\n")
        try writeText(modified, to: file)

        let unstagedTab = DiffTab(repoRoot: repo.path, path: "sample.txt", staged: false, untracked: false, origPath: nil)
        waitForLoad(unstagedTab)

        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 1040, height: 540),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier("main-hunk-ui-test")
        window.isReleasedWhenClosed = false
        let viewer = DiffViewerNSView(diff: unstagedTab)
        window.contentView = viewer
        viewer.setSelected(true)
        window.orderFront(nil)
        defer {
            viewer.setSelected(false)
            window.close()
        }

        func findPopUp() -> NSPopUpButton? {
            descendants(viewer).compactMap { $0 as? NSPopUpButton }.first
        }
        func findButton(accessibilityLabel: String) -> NSButton? {
            descendants(viewer).compactMap { $0 as? NSButton }.first {
                $0.accessibilityLabel() == accessibilityLabel
            }
        }

        pump(
            until: {
                viewer.layoutSubtreeIfNeeded()
                return findPopUp()?.isHidden == false && findButton(accessibilityLabel: "Stage Hunk")?.isHidden == false
            },
            "unstaged DiffViewerNSView displays hunk selector and Stage Hunk button"
        )

        let popup = findPopUp()!
        let stageButton = findButton(accessibilityLabel: "Stage Hunk")!
        let discardButton = findButton(accessibilityLabel: "Discard Hunk")!
        let unstageButton = findButton(accessibilityLabel: "Unstage Hunk")!
        check(popup.numberOfItems == 2, "popup lists both hunks")
        check(popup.itemTitle(at: 0).hasPrefix("Hunk 1/2 · L"), "popup item 0 localized title: \(popup.itemTitle(at: 0))")
        check(!stageButton.isHidden && stageButton.isEnabled, "Stage Hunk visible and enabled on unstaged diff")
        check(!discardButton.isHidden && discardButton.isEnabled, "Discard Hunk visible and enabled on unstaged diff")
        check(unstageButton.isHidden, "Unstage Hunk hidden on unstaged diff")

        // Select second hunk through NSPopUpButton.
        popup.selectItem(at: 1)
        NSApp.sendAction(popup.action!, to: popup.target, from: popup)
        pumpBrief()
        check(unstagedTab.selectedHunkIndex == 1, "selecting popup item 1 updates selectedHunkIndex")

        // Verify compact width retains icon buttons with accessible titles.
        window.setContentSize(NSSize(width: 680, height: 540))
        pumpBrief()
        viewer.layoutSubtreeIfNeeded()
        check(
            findButton(accessibilityLabel: "Stage Hunk")?.isHiddenOrHasHiddenAncestor == false
                && findButton(accessibilityLabel: "Discard Hunk")?.isHiddenOrHasHiddenAncestor == false,
            "compact width keeps Stage Hunk and Discard Hunk accessible"
        )

        // Test narrow overflow menu route.
        window.setContentSize(NSSize(width: 180, height: 540))
        pump(
            until: {
                viewer.layoutSubtreeIfNeeded()
                return findButton(accessibilityLabel: "Diff Options")?.isHidden == false
            },
            "narrow width moves hunk controls into Diff Options menu"
        )
        let optionsButton = findButton(accessibilityLabel: "Diff Options")!
        let selectHunk0 = NSMenuItem(title: "Hunk 1", action: nil, keyEquivalent: "")
        selectHunk0.tag = 100
        optionsButton.superview!.superview!.perform(NSSelectorFromString("optionSelected:"), with: selectHunk0)
        pumpBrief()
        check(unstagedTab.selectedHunkIndex == 0, "overflow menu tag 100 selects hunk 0")
        window.setContentSize(NSSize(width: 1040, height: 540))
        pumpBrief()
        viewer.layoutSubtreeIfNeeded()

        // Test live AppLocalization.didChange refresh.
        AppLocalization.apply(.simplifiedChinese)
        pump(
            until: {
                viewer.layoutSubtreeIfNeeded()
                return findButton(accessibilityLabel: "暂存此段")?.title == "暂存此段"
            },
            "AppLocalization.didChange refreshes Stage Hunk label to Simplified Chinese"
        )
        check(findButton(accessibilityLabel: "丢弃此段")?.title == "丢弃此段", "Discard Hunk refreshed to 丢弃此段")
        check(popup.itemTitle(at: 0).hasPrefix("变更段 1/2 · L"), "popup refreshed to Simplified Chinese: \(popup.itemTitle(at: 0))")
        AppLocalization.apply(.english)
        pump(
            until: {
                viewer.layoutSubtreeIfNeeded()
                return findButton(accessibilityLabel: "Stage Hunk")?.title == "Stage Hunk"
            },
            "AppLocalization.didChange restores English labels"
        )

        // Test hunkActionError banner display & dismiss.
        unstagedTab.hunkActionError = "Fixture hunk error"
        pump(
            until: {
                viewer.layoutSubtreeIfNeeded()
                return findButton(accessibilityLabel: "Dismiss Error")?.isHiddenOrHasHiddenAncestor == false
            },
            "hunk error banner displays with dismiss button"
        )
        findButton(accessibilityLabel: "Dismiss Error")!.performClick(nil)
        pumpBrief()
        check(unstagedTab.hunkActionError == nil, "dismiss button clears hunkActionError")

        // Test native confirmation NSAlert sheet for Discard Hunk (cancel then confirm).
        discardButton.performClick(nil)
        pump(until: { window.attachedSheet != nil }, "Discard Hunk presents native NSAlert sheet")
        var sheet = window.attachedSheet!
        let sheetTexts = descendants(sheet.contentView!).compactMap { $0 as? NSTextField }.map(\.stringValue).joined(separator: " ")
        check(sheetTexts.contains("sample.txt"), "discard alert names file name")
        check(sheetTexts.contains(unstagedTab.selectedHunk!.summary), "discard alert names hunk range")
        let cancelBtn = descendants(sheet.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Cancel" }!
        cancelBtn.performClick(nil)
        pump(until: { window.attachedSheet == nil }, "cancelling discard sheet closes it")
        check(String(decoding: try readData(file), as: UTF8.self) == modified, "cancelling discard preserves file")

        discardButton.performClick(nil)
        pump(until: { window.attachedSheet != nil }, "second Discard Hunk presents sheet")
        sheet = window.attachedSheet!
        let confirmBtn = descendants(sheet.contentView!).compactMap { $0 as? NSButton }.first { $0.title == "Discard Hunk" }!
        confirmBtn.performClick(nil)
        pump(
            until: {
                window.attachedSheet == nil && !unstagedTab.isApplyingHunk && !unstagedTab.isLoading
                    && unstagedTab.hunks.count == 1
            },
            "confirming Discard Hunk discards only selected hunk"
        )
        let afterConfirm = String(decoding: try readData(file), as: UTF8.self)
        check(!afterConfirm.contains("line 2 ui\n") && afterConfirm.contains("line 22 ui\n"), "confirmed discard reverted hunk 0 only")

        // Wait for the scheduled AppKit toolbar refresh to re-enable Stage Hunk.
        pump(
            until: {
                viewer.layoutSubtreeIfNeeded()
                return !stageButton.isHidden && stageButton.isEnabled
            },
            "Stage Hunk button re-enabled after discard reload"
        )
        // Stage remaining hunk via Stage Hunk button, then verify staged DiffViewerNSView shows Unstage Hunk.
        stageButton.performClick(nil)
        pump(
            until: { !unstagedTab.isApplyingHunk && !unstagedTab.isLoading && unstagedTab.hunks.isEmpty },
            "Stage Hunk button stages final hunk (error: \(unstagedTab.hunkActionError ?? "none"), remaining: \(unstagedTab.hunks.count))"
        )
        let stagedTab = DiffTab(repoRoot: repo.path, path: "sample.txt", staged: true, untracked: false, origPath: nil)
        waitForLoad(stagedTab)
        let stagedWindow = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 1040, height: 540),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        stagedWindow.identifier = NSUserInterfaceItemIdentifier("main-hunk-staged-test")
        stagedWindow.isReleasedWhenClosed = false
        let stagedViewer = DiffViewerNSView(diff: stagedTab)
        stagedWindow.contentView = stagedViewer
        stagedViewer.setSelected(true)
        stagedWindow.orderFront(nil)
        defer {
            stagedViewer.setSelected(false)
            stagedWindow.close()
        }
        pump(
            until: {
                stagedViewer.layoutSubtreeIfNeeded()
                let btn = descendants(stagedViewer).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Unstage Hunk" }
                return btn != nil && !btn!.isHidden
            },
            "staged DiffViewerNSView shows Unstage Hunk"
        )
        let stagedUnstage = descendants(stagedViewer).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Unstage Hunk" }!
        let stagedStage = descendants(stagedViewer).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Stage Hunk" }!
        let stagedDiscard = descendants(stagedViewer).compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Discard Hunk" }!
        check(stagedStage.isHidden && stagedDiscard.isHidden, "Stage Hunk and Discard Hunk hidden on staged diff")
        check(!stagedUnstage.isHidden && stagedUnstage.isEnabled, "Unstage Hunk enabled on staged diff")
        AppLocalization.apply(.simplifiedChinese)
        pump(
            until: {
                stagedViewer.layoutSubtreeIfNeeded()
                return descendants(stagedViewer).compactMap { $0 as? NSButton }.contains {
                    $0.accessibilityLabel() == "取消暂存此段" && $0.title == "取消暂存此段"
                }
            },
            "staged Unstage Hunk updates on AppLocalization.didChange"
        )
        AppLocalization.apply(.english)
        pumpBrief()
    }

    @MainActor static func testTypechangeAndRenameSafetyAndUntrackedSync(root: URL) throws {
        // 1. Typechange: 120000 symlink replaced by a regular file (and direct 120000 mode header checks).
        let symlinkRepo = root.appendingPathComponent("typechange-symlink")
        try initRepo(at: symlinkRepo)
        let target = symlinkRepo.appendingPathComponent("target.txt")
        let link = symlinkRepo.appendingPathComponent("link")
        try writeText("target\n", to: target)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "target.txt")
        mustGit(["add", "target.txt", "link"], in: symlinkRepo)
        mustGit(["commit", "-m", "add symlink"], in: symlinkRepo)

        try FileManager.default.removeItem(at: link)
        let replacementText = makeMultiLineBase(count: 10)
        try writeText(replacementText, to: link)
        if case .success(let typechangeSet) = GitHunkPatch.loadHunks(path: "link", staged: false, in: symlinkRepo.path) {
            check(
                typechangeSet.hunks.isEmpty && typechangeSet.fileHeader.isEmpty,
                "typechange (120000 -> 100644) returns empty hunk set"
            )
        } else {
            check(false, "loadHunks succeeds with empty set on typechange")
        }
        let typechangeTab = DiffTab(repoRoot: symlinkRepo.path, path: "link", staged: false, untracked: false, origPath: nil)
        waitForLoad(typechangeTab)
        check(!typechangeTab.canUseHunkActions && typechangeTab.hunks.isEmpty, "typechange DiffTab disables hunk actions")
        let indexMode = String(decoding: mustGit(["ls-files", "-s", "--", "link"], in: symlinkRepo), as: UTF8.self)
        check(indexMode.hasPrefix("120000 "), "typechange index entry remains 120000")
        check(String(decoding: try readData(link), as: UTF8.self) == replacementText, "typechange worktree file remains intact")

        mustGit(["add", "link"], in: symlinkRepo)
        if case .success(let stagedTypechange) = GitHunkPatch.loadHunks(path: "link", staged: true, in: symlinkRepo.path) {
            check(
                stagedTypechange.hunks.isEmpty && stagedTypechange.fileHeader.isEmpty,
                "staged typechange (120000 -> 100644) returns empty hunk set"
            )
        } else {
            check(false, "loadHunks succeeds with empty set on staged typechange")
        }

        for modeHeader in ["old mode 120000", "new mode 120000", "deleted file mode 120000", "new file mode 120000"] {
            let synthetic = """
                diff --git a/link b/link
                \(modeHeader)
                --- a/link
                +++ b/link
                @@ -1 +1 @@
                -target.txt
                +other.txt

                """
            let parsed = GitHunkPatch.parsePatch(Data(synthetic.utf8))
            check(parsed.hunks.isEmpty && parsed.fileHeader.isEmpty, "parsePatch rejects \(modeHeader)")
        }

        // 2. Worktree rename (2 .R via mv + edit + git add -N).
        let worktreeRenameRepo = root.appendingPathComponent("worktree-rename")
        try initRepo(at: worktreeRenameRepo)
        let oldFile = worktreeRenameRepo.appendingPathComponent("old.txt")
        let newFile = worktreeRenameRepo.appendingPathComponent("new.txt")
        let base = makeMultiLineBase()
        try writeText(base, to: oldFile)
        mustGit(["add", "old.txt"], in: worktreeRenameRepo)
        mustGit(["commit", "-m", "base"], in: worktreeRenameRepo)

        try FileManager.default.moveItem(at: oldFile, to: newFile)
        let renamedText = base.replacingOccurrences(of: "line 2\n", with: "line 2 renamed\n")
        try writeText(renamedText, to: newFile)
        mustGit(["add", "-N", "--", "new.txt"], in: worktreeRenameRepo)
        let wtStatus = String(
            decoding: mustGit(["status", "--porcelain=v2", "-z", "--", "new.txt", "old.txt"], in: worktreeRenameRepo),
            as: UTF8.self
        )
        check(wtStatus.hasPrefix("2 .R "), "worktree rename fixture reports 2 .R (got \(wtStatus.prefix(8)))")
        if case .success(let wtRenameSet) = GitHunkPatch.loadHunks(path: "new.txt", staged: false, in: worktreeRenameRepo.path) {
            check(wtRenameSet.hunks.isEmpty, "worktree rename loadHunks returns empty hunks")
        } else {
            check(false, "worktree rename loadHunks succeeds with empty hunks")
        }
        let wtRenameTab = DiffTab(
            repoRoot: worktreeRenameRepo.path, path: "new.txt", staged: false, untracked: false, origPath: "old.txt"
        )
        waitForLoad(wtRenameTab)
        check(wtRenameTab.web.oldFileName == "old.txt", "worktree rename tab preserves oldFileName")
        check(!wtRenameTab.canUseHunkActions && wtRenameTab.hunks.isEmpty, "worktree rename DiffTab disables hunk actions")
        let newFileExists = FileManager.default.fileExists(atPath: newFile.path)
        let newFileText = newFileExists ? String(decoding: try readData(newFile), as: UTF8.self) : ""
        check(newFileExists && newFileText == renamedText, "worktree rename keeps new.txt intact on disk")

        // 3. Staged rename (2 R. via git mv + edit + git add).
        let stagedRenameRepo = root.appendingPathComponent("staged-rename")
        try initRepo(at: stagedRenameRepo)
        let stagedOld = stagedRenameRepo.appendingPathComponent("old.txt")
        let stagedNew = stagedRenameRepo.appendingPathComponent("new.txt")
        try writeText(base, to: stagedOld)
        mustGit(["add", "old.txt"], in: stagedRenameRepo)
        mustGit(["commit", "-m", "base"], in: stagedRenameRepo)

        mustGit(["mv", "old.txt", "new.txt"], in: stagedRenameRepo)
        try writeText(renamedText, to: stagedNew)
        mustGit(["add", "--", "new.txt"], in: stagedRenameRepo)
        let stagedStatus = String(
            decoding: mustGit(["status", "--porcelain=v2", "-z", "--", "new.txt", "old.txt"], in: stagedRenameRepo),
            as: UTF8.self
        )
        check(stagedStatus.hasPrefix("2 R. "), "staged rename fixture reports 2 R. (got \(stagedStatus.prefix(8)))")
        let stagedRenameTab = DiffTab(
            repoRoot: stagedRenameRepo.path, path: "new.txt", staged: true, untracked: false, origPath: "old.txt"
        )
        waitForLoad(stagedRenameTab)
        check(stagedRenameTab.web.oldFileName == "old.txt", "staged rename tab preserves oldFileName")
        check(!stagedRenameTab.canUseHunkActions && stagedRenameTab.hunks.isEmpty, "staged rename DiffTab disables hunk actions")

        // 4. Untracked -> tracked transition enables hunk actions after reload.
        let transitionRepo = root.appendingPathComponent("untracked-sync")
        try initRepo(at: transitionRepo)
        try writeText("seed\n", to: transitionRepo.appendingPathComponent("seed.txt"))
        mustGit(["add", "seed.txt"], in: transitionRepo)
        mustGit(["commit", "-m", "seed"], in: transitionRepo)

        let addedFile = transitionRepo.appendingPathComponent("transition.txt")
        try writeText(base, to: addedFile)
        let addedTab = DiffTab(
            repoRoot: transitionRepo.path, path: "transition.txt", staged: false, untracked: true, origPath: nil
        )
        waitForLoad(addedTab)
        check(addedTab.untracked && !addedTab.canUseHunkActions && addedTab.hunks.isEmpty, "untracked tab starts without hunk actions")

        mustGit(["add", "--", "transition.txt"], in: transitionRepo)
        let twoHunkEdit =
            base
            .replacingOccurrences(of: "line 2\n", with: "line 2 edited\n")
            .replacingOccurrences(of: "line 22\n", with: "line 22 edited\n")
        try writeText(twoHunkEdit, to: addedFile)
        addedTab.reload()
        waitForLoad(addedTab)
        check(
            !addedTab.untracked && addedTab.canUseHunkActions && addedTab.hunks.count == 2 && addedTab.canStageSelectedHunk,
            "untracked -> tracked reload clears untracked flag and enables 2-hunk staging"
        )

        // 5. Tracked -> untracked transition clears baseline and disables hunk actions.
        let trackedFile = transitionRepo.appendingPathComponent("tracked.txt")
        try writeText(base, to: trackedFile)
        mustGit(["add", "--", "tracked.txt"], in: transitionRepo)
        mustGit(["commit", "-m", "add tracked"], in: transitionRepo)
        let trackedTab = DiffTab(
            repoRoot: transitionRepo.path, path: "tracked.txt", staged: false, untracked: false, origPath: nil
        )
        waitForLoad(trackedTab)
        check(!trackedTab.untracked, "tracked tab starts with untracked == false")

        mustGit(["rm", "--cached", "--", "tracked.txt"], in: transitionRepo)
        trackedTab.reload()
        waitForLoad(trackedTab)
        check(
            trackedTab.untracked && trackedTab.web.oldContent == "" && !trackedTab.canUseHunkActions && trackedTab.hunks.isEmpty,
            "tracked -> untracked reload sets untracked, clears oldContent, and disables hunk actions"
        )

        // Deleted from both index and worktree remains non-untracked.
        let removedFile = transitionRepo.appendingPathComponent("removed.txt")
        try writeText(base, to: removedFile)
        mustGit(["add", "--", "removed.txt"], in: transitionRepo)
        mustGit(["commit", "-m", "add removed"], in: transitionRepo)
        let removedTab = DiffTab(
            repoRoot: transitionRepo.path, path: "removed.txt", staged: false, untracked: false, origPath: nil
        )
        waitForLoad(removedTab)
        mustGit(["rm", "-f", "--", "removed.txt"], in: transitionRepo)
        removedTab.reload()
        waitForLoad(removedTab)
        check(
            !removedTab.untracked && removedTab.web.oldContent == "" && removedTab.web.newContent == "",
            "fully removed file stays non-untracked")
    }

    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try testMultiHunkLifecycle(root: root)
        try testStaleHunkRefusal(root: root)
        try testCRLFAndNoNewlineAtEOF(root: root)
        try testUnbornRepository(root: root)
        try testGuardsAndGitStatusRefresh(root: root)
        try testTypechangeAndRenameSafetyAndUntrackedSync(root: root)
        try testAppKitControlsAndDiscardSheet(root: root)
        print("Git hunk staging tests: \(checks - failures) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
