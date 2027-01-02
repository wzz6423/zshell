import AppKit
import Foundation
@testable import zshell

@main
struct GitFileBlameTests {
    @MainActor static var checks = 0
    @MainActor static var failures = 0

    @MainActor static func check(_ condition: Bool, _ message: String) {
        checks += 1
        if !condition {
            failures += 1
            fputs("FAIL: \(message)\n", stderr)
        }
    }

    @MainActor static func pump(until condition: () -> Bool, timeout: TimeInterval = 6, _ message: String) {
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

    @discardableResult
    static func mustGit(
        _ args: [String], in repo: URL, environment: [String: String] = [:]
    ) -> Data {
        let result = GitCommandRunner.runData(args, in: repo.path, environment: environment)
        precondition(result.status == 0, "git \(args.joined(separator: " ")) failed: \(result.stderr)")
        return result.stdout
    }

    static func initRepo(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        mustGit(["init", "-b", "main"], in: url)
        mustGit(["config", "user.name", "Alice Example"], in: url)
        mustGit(["config", "user.email", "alice@example.com"], in: url)
        mustGit(["config", "core.autocrlf", "false"], in: url)
    }

    static func writeText(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    static func waitForBlame(_ filePath: String) -> Result<GitFileBlame, GitFileBlameError> {
        var outcome: Result<GitFileBlame, GitFileBlameError>?
        Task {
            outcome = await GitFileBlameLoader.loadBlame(for: filePath)
        }
        let deadline = Date().addingTimeInterval(10)
        while outcome == nil, Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return outcome ?? .failure(.commandFailed("blame timed out"))
    }

    static func waitForHistory(_ filePath: String) -> Result<GitFileHistoryResult, GitFileBlameError> {
        var outcome: Result<GitFileHistoryResult, GitFileBlameError>?
        Task {
            outcome = await GitFileBlameLoader.loadHistory(for: filePath)
        }
        let deadline = Date().addingTimeInterval(10)
        while outcome == nil, Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return outcome ?? .failure(.commandFailed("history timed out"))
    }

    static func waitForDiffTarget(
        line: GitBlameLine, in blame: GitFileBlame
    ) -> GitCommitDiffTarget? {
        var outcome: GitCommitDiffTarget??
        Task {
            outcome = await GitFileBlameLoader.resolveCommitDiffTarget(for: line, in: blame)
        }
        let deadline = Date().addingTimeInterval(10)
        while outcome == nil, Date() < deadline {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.01))
        }
        return outcome ?? nil
    }

    @MainActor static func testMultiCommitBlameAndRepeatedOIDs(root: URL) throws {
        let repo = root.appendingPathComponent("multi-commit")
        try initRepo(at: repo)
        let file = repo.appendingPathComponent("sample.txt")

        try writeText("line 1\nline 2\nline 3\nline 4\n", to: file)
        mustGit(["add", "sample.txt"], in: repo)
        mustGit(
            ["commit", "-m", "initial commit"],
            in: repo,
            environment: [
                "GIT_AUTHOR_NAME": "Alice",
                "GIT_AUTHOR_EMAIL": "alice@example.com",
                "GIT_AUTHOR_DATE": "1700000000 +0000",
                "GIT_COMMITTER_DATE": "1700000000 +0000",
            ]
        )
        let commit1 = String(decoding: mustGit(["rev-parse", "HEAD"], in: repo), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Edit only line 2 so commit 1 repeats non-consecutively on lines 3 and 4
        // (causing git blame --porcelain to omit repeated headers for commit 1).
        try writeText("line 1\nline 2 from bob\nline 3\nline 4\n", to: file)
        mustGit(
            ["commit", "-am", "update middle line"],
            in: repo,
            environment: [
                "GIT_AUTHOR_NAME": "Bob",
                "GIT_AUTHOR_EMAIL": "bob@example.com",
                "GIT_AUTHOR_DATE": "1700003600 +0000",
                "GIT_COMMITTER_DATE": "1700003600 +0000",
            ]
        )
        let commit2 = String(decoding: mustGit(["rev-parse", "HEAD"], in: repo), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard case .success(let blame) = waitForBlame(file.path) else {
            check(false, "loadBlame succeeds on multi-commit repo")
            return
        }
        check(blame.relativePath == "sample.txt", "relativePath matches sample.txt")
        check(blame.lines.count == 4, "blame maps all 4 lines (got \(blame.lines.count))")
        if let l1 = blame.line(1), let l2 = blame.line(2), let l3 = blame.line(3), let l4 = blame.line(4) {
            check(l1.commitHash == commit1 && l1.author == "Alice" && l1.summary == "initial commit", "line 1 attributed to Alice")
            check(l1.authorTime == Date(timeIntervalSince1970: 1_700_000_000), "line 1 author-time parsed")
            check(l2.commitHash == commit2 && l2.author == "Bob" && l2.summary == "update middle line", "line 2 attributed to Bob")
            check(
                l3.commitHash == commit1 && l3.author == "Alice" && l3.summary == "initial commit", "line 3 reuses cached commit 1 header")
            check(
                l4.commitHash == commit1 && l4.author == "Alice" && l4.summary == "initial commit", "line 4 reuses cached commit 1 header")
        } else {
            check(false, "all 4 blame lines present")
        }

        // SHA-256 uncommitted OID recognition.
        let sha256Zero = String(repeating: "0", count: 64)
        let sha256Payload = Data("\(sha256Zero) 1 1 1\nauthor Not Committed Yet\nfilename a.txt\n\thello\n".utf8)
        let parsedSHA256 = GitFileBlameLoader.parsePorcelain(sha256Payload, repoRoot: repo.path, relativePath: "a.txt")
        check(parsedSHA256.line(1)?.isUncommitted == true, "64-zero SHA-256 OID recognized as uncommitted")
        check(parsedSHA256.line(1)?.shortHash.isEmpty == true, "uncommitted SHA-256 line has empty shortHash")

        // Uncommitted line from working-tree edit.
        try writeText("line 1\nline 2 from bob\nline 3 local edit\nline 4\n", to: file)
        guard case .success(let dirtyBlame) = waitForBlame(file.path) else {
            check(false, "loadBlame succeeds with unstaged working-tree edits")
            return
        }
        check(dirtyBlame.line(3)?.isUncommitted == true, "modified worktree line attributed to uncommitted OID")
        check(dirtyBlame.line(3)?.shortHash.isEmpty == true, "uncommitted line shortHash is empty")
        check(dirtyBlame.line(1)?.commitHash == commit1, "unchanged line 1 still points at commit 1")
    }

    @MainActor static func testRenameAwareHistoryAndDiffResolution(root: URL) throws {
        let repo = root.appendingPathComponent("rename-history")
        try initRepo(at: repo)
        let oldFile = repo.appendingPathComponent("old-name.txt")
        let newFile = repo.appendingPathComponent("nested/new-name.txt")

        try writeText("alpha\nbeta\n", to: oldFile)
        mustGit(["add", "old-name.txt"], in: repo)
        mustGit(["commit", "-m", "add old file"], in: repo)
        let addHash = String(decoding: mustGit(["rev-parse", "HEAD"], in: repo), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        try FileManager.default.createDirectory(at: newFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        mustGit(["mv", "old-name.txt", "nested/new-name.txt"], in: repo)
        mustGit(["commit", "-m", "rename into nested directory"], in: repo)
        let renameHash = String(decoding: mustGit(["rev-parse", "HEAD"], in: repo), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        try writeText("alpha\nbeta\ngamma\n", to: newFile)
        mustGit(["commit", "-am", "append gamma"], in: repo)
        let editHash = String(decoding: mustGit(["rev-parse", "HEAD"], in: repo), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard case .success(let history) = waitForHistory(newFile.path) else {
            check(false, "loadHistory succeeds across rename")
            return
        }
        check(history.relativePath == "nested/new-name.txt", "history reports canonical relativePath")
        check(history.commits.count == 3, "git log --follow returns all 3 commits across rename (got \(history.commits.count))")
        if history.commits.count == 3 {
            let newest = history.commits[0]
            let renamed = history.commits[1]
            let initial = history.commits[2]
            check(newest.hash == editHash && newest.status == "M" && newest.path == "nested/new-name.txt", "newest commit tracks new path")
            check(
                renamed.hash == renameHash && renamed.status == "R"
                    && renamed.originalPath == "old-name.txt" && renamed.path == "nested/new-name.txt",
                "rename commit preserves old and new paths"
            )
            check(
                initial.hash == addHash && initial.status == "A" && initial.path == "old-name.txt" && initial.parentHash == nil,
                "initial commit preserves pre-rename path and nil parent"
            )

            // Verify DiffTab loads the historical commit diff cleanly across the rename.
            if let renameTarget = GitFileBlameLoader.commitDiffTarget(for: renamed, repoRoot: history.repoRoot) {
                let diff = DiffTab(
                    repoRoot: renameTarget.repoRoot,
                    path: renameTarget.path,
                    staged: false,
                    untracked: false,
                    origPath: renameTarget.origPath,
                    commitHash: renameTarget.commitHash,
                    commitParentHash: renameTarget.parentHash,
                    commitStatus: renameTarget.status
                )
                pump(until: { !diff.isLoading }, "rename commit DiffTab finished loading")
                check(diff.error == nil, "rename commit DiffTab loaded without error (\(diff.error ?? "ok"))")
            } else {
                check(false, "commitDiffTarget produced target for rename commit")
            }

            // Blame line 1 originated in addHash under old-name.txt.
            if case .success(let blame) = waitForBlame(newFile.path), let line1 = blame.line(1) {
                check(line1.commitHash == addHash, "line 1 blames original pre-rename commit")
                check(line1.filename == "old-name.txt", "blame preserves pre-rename filename for commit diff")
                if let target = waitForDiffTarget(line: line1, in: blame) {
                    check(
                        target.path == "old-name.txt" && target.parentHash == nil && target.status == "A",
                        "resolved diff target uses pre-rename path and root status")
                } else {
                    check(false, "resolveCommitDiffTarget succeeded for pre-rename line")
                }
            } else {
                check(false, "blame succeeded on renamed file")
            }
        }
    }

    @MainActor static func testNonUTF8Decoding(root: URL) throws {
        let repo = root.appendingPathComponent("non-utf8")
        try initRepo(at: repo)
        let file = repo.appendingPathComponent("latin.txt")
        try writeText("hello\n", to: file)
        mustGit(["add", "latin.txt"], in: repo)

        // Write invalid UTF-8 bytes (0xE9 0x20 0xFF) into commit message file and author.
        let messageURL = root.appendingPathComponent("non-utf8-msg.bin")
        try Data([0x43, 0x61, 0x66, 0xE9, 0x20, 0x66, 0x69, 0x78, 0x0A]).write(to: messageURL)
        mustGit(["-c", "i18n.commitEncoding=ISO-8859-1", "commit", "--no-verify", "-F", messageURL.path], in: repo)

        // Verify direct lossy decoding for raw non-UTF-8 porcelain and log payloads.
        let badBytes = Data([0x4A, 0x6F, 0x73, 0xE9, 0xFF])
        let decoded = GitFileBlameLoader.decodeLossyUTF8(badBytes)
        check(decoded.contains("\u{FFFD}"), "lossy UTF-8 replaces invalid bytes with U+FFFD")

        let commitOID = String(repeating: "a", count: 40)
        var rawPorcelain = Data("\(commitOID) 1 1 1\nauthor ".utf8)
        rawPorcelain.append(Data([0x4A, 0x6F, 0x73, 0xE9]))
        rawPorcelain.append(Data("\nauthor-time 1700000000\nsummary ".utf8))
        rawPorcelain.append(Data([0x46, 0x69, 0x78, 0x20, 0xFF]))
        rawPorcelain.append(Data("\nfilename latin.txt\n\thello\n".utf8))
        let parsedBlame = GitFileBlameLoader.parsePorcelain(rawPorcelain, repoRoot: repo.path, relativePath: "latin.txt")
        check(parsedBlame.line(1)?.author.contains("\u{FFFD}") == true, "porcelain parser lossily decodes non-UTF-8 author")
        check(parsedBlame.line(1)?.summary.contains("\u{FFFD}") == true, "porcelain parser lossily decodes non-UTF-8 summary")

        var rawLog = Data([0x1E])
        rawLog.append(Data("\(commitOID)\0\0".utf8))
        rawLog.append(Data([0x4A, 0x6F, 0x73, 0xE9]))
        rawLog.append(Data("\0a@b.c\01700000000\0".utf8))
        rawLog.append(Data([0x42, 0x61, 0x64, 0xFF]))
        rawLog.append(Data("\0\nA\0latin.txt\0".utf8))
        let parsedLog = GitFileBlameLoader.parseHistoryLog(rawLog, currentPath: "latin.txt")
        check(parsedLog.count == 1, "history parser retains commit with non-UTF-8 metadata")
        check(parsedLog.first?.author.contains("\u{FFFD}") == true, "history parser lossily decodes non-UTF-8 author")
        check(parsedLog.first?.subject.contains("\u{FFFD}") == true, "history parser lossily decodes non-UTF-8 subject")
    }

    @MainActor static func testRefusalsAndCancellation(root: URL) throws {
        let repo = root.appendingPathComponent("refusals")
        try initRepo(at: repo)
        let tracked = repo.appendingPathComponent("tracked.txt")
        let untracked = repo.appendingPathComponent("untracked.txt")
        try writeText("tracked\n", to: tracked)
        try writeText("untracked\n", to: untracked)
        mustGit(["add", "tracked.txt"], in: repo)
        mustGit(["commit", "-m", "initial"], in: repo)

        if case .failure(.untrackedFile) = waitForBlame(untracked.path) {
            check(true, "loadBlame rejects untracked file")
        } else {
            check(false, "loadBlame should reject untracked file")
        }
        if case .failure(.untrackedFile) = waitForHistory(untracked.path) {
            check(true, "loadHistory rejects untracked file")
        } else {
            check(false, "loadHistory should reject untracked file")
        }

        let outside = root.appendingPathComponent("outside.txt")
        try writeText("outside\n", to: outside)
        if case .failure(.notInRepository) = waitForBlame(outside.path) {
            check(true, "loadBlame rejects file outside Git repo")
        } else {
            check(false, "loadBlame should reject file outside Git repo")
        }
        if case .failure(.notInRepository) = waitForHistory(outside.path) {
            check(true, "loadHistory rejects file outside Git repo")
        } else {
            check(false, "loadHistory should reject file outside Git repo")
        }
        if case .failure(.notInRepository) = waitForBlame(repo.path) {
            check(true, "loadBlame rejects directory path")
        } else {
            check(false, "loadBlame should reject directory path")
        }
        check(GitFileBlameLoader.hasGitRepositoryAncestor(for: tracked.path), "hasGitRepositoryAncestor detects repo")
        check(!GitFileBlameLoader.hasGitRepositoryAncestor(for: outside.path), "hasGitRepositoryAncestor rejects non-repo")

        // Pre-cancelled task exits immediately with .cancelled.
        var cancelledBlame: Result<GitFileBlame, GitFileBlameError>?
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            cancelledBlame = await GitFileBlameLoader.loadBlame(for: tracked.path)
        }
        pump(until: { cancelledBlame != nil }, "cancelled blame task completed")
        task.cancel()
        if case .failure(.cancelled) = cancelledBlame {
            check(true, "cancelled blame task returns .cancelled")
        } else {
            check(false, "cancelled blame task should return .cancelled (got \(String(describing: cancelledBlame)))")
        }
    }

    @MainActor static func testAppKitBlameBarAndHistoryPopover(root: URL) throws {
        let savedLanguage = AppLanguage.saved
        defer {
            AppLocalization.apply(savedLanguage)
            AppSettings.shared.setCommandEnabled(true, for: .editorToggleGitBlame)
            AppSettings.shared.setCommandEnabled(true, for: .editorFileGitHistory)
            AppSettings.shared.setCommandEnabled(true, for: .agentContextDraft)
            AppSettings.shared.setCommandEnabled(true, for: .openCommitDiff)
            AppSettings.shared.setCommandEnabled(true, for: .gitCopyCommitHash)
        }
        AppLocalization.apply(.english)

        // Command metadata checks.
        for cmd in [AppCommand.editorToggleGitBlame, .editorFileGitHistory] {
            check(cmd.defaultShortcut == nil, "\(cmd.rawValue) defaultShortcut is nil")
            check(cmd.category == .files, "\(cmd.rawValue) is in .files category")
            check(!cmd.title.hasSuffix("…") && !cmd.title.hasSuffix("..."), "\(cmd.rawValue) has no trailing ellipsis")
        }

        let repo = root.appendingPathComponent("ui-blame")
        try initRepo(at: repo)
        let original = repo.appendingPathComponent("orig.txt")
        let renamed = repo.appendingPathComponent("renamed.txt")
        try writeText("first line\nsecond line\n", to: original)
        mustGit(["add", "orig.txt"], in: repo)
        mustGit(
            ["commit", "-m", "initial ui commit"],
            in: repo,
            environment: ["GIT_AUTHOR_NAME": "Carol", "GIT_AUTHOR_EMAIL": "carol@example.com"]
        )
        let initialHash = String(decoding: mustGit(["rev-parse", "HEAD"], in: repo), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        mustGit(["mv", "orig.txt", "renamed.txt"], in: repo)
        mustGit(
            ["commit", "-m", "rename for ui history"],
            in: repo,
            environment: ["GIT_AUTHOR_NAME": "Dave", "GIT_AUTHOR_EMAIL": "dave@example.com"]
        )
        let renameHash = String(decoding: mustGit(["rev-parse", "HEAD"], in: repo), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let file = FileTab(path: renamed.path)
        pump(
            until: {
                if case .text = file.content { return true }; return false
            }, "FileTab loaded renamed.txt")
        let container = FileViewerContainerView(file: file)
        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 760, height: 420),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = container
        container.update(
            font: .monospacedSystemFont(ofSize: 12, weight: .regular),
            palette: .theme(dark: false),
            wrapLines: true,
            isFocused: false,
            showsSource: true,
            onFocused: {},
            onSplit: { _ in }
        )
        window.orderFront(nil)
        defer {
            file.close()
            window.close()
        }

        // Hidden by default when blame is off.
        check(!container.blameController.isVisible && container.blameController.barView.isHidden, "blame bar hidden by default")

        // Route callbacks to verify commit diff and Agent Draft integration.
        var openedTarget: GitCommitDiffTarget?
        var draftCapture: (String, AgentContextDraft.Source)?
        container.blameController.onOpenCommitDiff = { openedTarget = $0 }
        container.blameController.onAddToAgentDraft = { draftCapture = ($0, $1) }

        func findControl(_ id: String) -> NSView? {
            descendants(container.blameController.barView).first { $0.accessibilityIdentifier() == id }
        }
        let infoLabel = findControl("git-blame-bar.info") as! NSTextField
        let dirtyBadge = findControl("git-blame-bar.dirty") as! NSTextField
        let openDiffBtn = findControl("git-blame-bar.open-diff") as! NSButton
        let copyHashBtn = findControl("git-blame-bar.copy-hash") as! NSButton
        let historyBtn = findControl("git-blame-bar.history") as! NSButton
        let draftBtn = findControl("git-blame-bar.agent-draft") as! NSButton
        let overflowBtn = findControl("git-blame-bar.overflow") as! NSButton
        let closeBtn = findControl("git-blame-bar.close") as! NSButton

        // Enable blame and wait for porcelain load.
        file.isBlameEnabled = true
        pump(
            until: {
                container.layoutSubtreeIfNeeded()
                return !container.blameController.barView.isHidden
                    && infoLabel.stringValue.contains(String(initialHash.prefix(7)))
            },
            "blame bar loads and displays line 1 short hash"
        )
        check(infoLabel.stringValue.contains("Carol"), "blame bar shows author Carol")
        check(infoLabel.stringValue.contains("initial ui commit"), "blame bar shows commit summary")
        check(dirtyBadge.isHidden, "dirty badge hidden when buffer matches disk")

        // Copy Commit Hash button.
        copyHashBtn.performClick(nil)
        check(NSPasteboard.general.string(forType: .string) == initialHash, "Copy Commit Hash writes full hash to pasteboard")

        // Add to Agent Draft button.
        draftBtn.performClick(nil)
        check(draftCapture != nil && draftCapture!.0.contains(String(initialHash.prefix(7))), "Add to Agent Draft appends blame excerpt")

        // Open Commit Diff button.
        openDiffBtn.performClick(nil)
        pump(until: { openedTarget != nil }, "Open Commit Diff button routes commit target")
        check(
            openedTarget?.commitHash == initialHash && openedTarget?.path == "orig.txt", "Open Commit Diff uses pre-rename path from blame")

        // Dirty buffer indicator.
        file.text += "unsaved edit\n"
        file.refreshDirtyState()
        pump(until: { !dirtyBadge.isHidden }, "dirty buffer shows Unsaved edits indicator")
        file.text = "first line\nsecond line\n"
        file.refreshDirtyState()
        pump(until: { dirtyBadge.isHidden }, "reverting edits hides Unsaved edits indicator")

        // Narrow pane collapses secondary actions into overflow button.
        window.setContentSize(NSSize(width: 220, height: 420))
        pumpBrief()
        container.layoutSubtreeIfNeeded()
        check(
            !overflowBtn.isHidden && openDiffBtn.isHidden && copyHashBtn.isHidden && draftBtn.isHidden && !closeBtn.isHidden,
            "narrow width collapses secondary controls into overflow menu"
        )
        window.setContentSize(NSSize(width: 760, height: 420))
        pumpBrief()
        container.layoutSubtreeIfNeeded()
        check(overflowBtn.isHidden && !openDiffBtn.isHidden && !historyBtn.isHidden, "wide width restores all blame buttons")

        // Live localization refresh (zh-Hans -> en).
        file.text += "dirty for l10n\n"
        file.refreshDirtyState()
        AppLocalization.apply(.simplifiedChinese)
        pump(
            until: {
                container.layoutSubtreeIfNeeded()
                return dirtyBadge.stringValue.contains("未保存的修改")
            },
            "AppLocalization.didChange refreshes blame bar dirty badge to Simplified Chinese"
        )
        AppLocalization.apply(.english)
        pump(until: { dirtyBadge.stringValue.contains("Unsaved edits") }, "AppLocalization.didChange restores English blame badge")

        // Rename invalidates blameRevision and reloads.
        let beforeRenameRev = file.blameRevision
        let movedPath = repo.appendingPathComponent("moved.txt")
        mustGit(["mv", "renamed.txt", "moved.txt"], in: repo)
        mustGit(
            ["commit", "-m", "move for rename reload"],
            in: repo,
            environment: ["GIT_AUTHOR_NAME": "Eve", "GIT_AUTHOR_EMAIL": "eve@example.com"]
        )
        file.updatePath(movedPath.path)
        check(file.blameRevision != beforeRenameRev, "updatePath bumps blameRevision")
        pump(
            until: {
                infoLabel.stringValue.contains(String(initialHash.prefix(7)))
            },
            "blame reloads cleanly after file rename"
        )

        // Close button disables blame.
        closeBtn.performClick(nil)
        pump(until: { !file.isBlameEnabled && container.blameController.barView.isHidden }, "Close button hides blame bar")

        // FileGitHistoryViewController tests: load, search filter, open commit diff, l10n.
        let historyVC = FileGitHistoryViewController(filePath: movedPath.path)
        var historyTarget: GitCommitDiffTarget?
        historyVC.onOpenCommitDiff = { historyTarget = $0 }
        historyVC.loadView()
        historyVC.view.frame = NSRect(x: 0, y: 0, width: 420, height: 380)
        historyVC.view.layoutSubtreeIfNeeded()
        historyVC.load()
        pump(until: { historyVC.filteredCommits.count == 3 }, "history popover loads all 3 commits across 2 renames")

        historyVC.searchField.stringValue = "Dave"
        historyVC.applyFilter()
        check(historyVC.filteredCommits.count == 1 && historyVC.filteredCommits[0].hash == renameHash, "search filters by author")

        historyVC.searchField.stringValue = "nonexistent-needle"
        historyVC.applyFilter()
        check(historyVC.filteredCommits.isEmpty, "non-matching search shows empty state")
        let stateLabel =
            descendants(historyVC.view).first { $0.accessibilityIdentifier() == "file-git-history.state-label" } as! NSTextField
        check(stateLabel.stringValue == "No matching commits", "empty search label reads No matching commits")

        historyVC.searchField.stringValue = "orig.txt"
        historyVC.applyFilter()
        check(historyVC.filteredCommits.count == 2, "search matches original path across renames")
        historyVC.tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        check(historyVC.openSelectedCommitDiff(), "openSelectedCommitDiff triggers callback")
        check(
            historyTarget?.commitHash == renameHash && historyTarget?.origPath == "orig.txt", "history commit diff target preserves rename")

        AppLocalization.apply(.simplifiedChinese)
        pump(
            until: { historyVC.searchField.placeholderString == "搜索" },
            "history popover refreshes localization on AppLocalization.didChange"
        )
        AppLocalization.apply(.english)
        pumpBrief()
        historyVC.cancel()

        // Remote FileTab refuses blame cleanly.
        let remoteFile = FileTab(path: "/srv/app/main.swift", source: .unavailableRemote)
        remoteFile.isBlameEnabled = true
        let remoteBlame = EditorGitBlameController(file: remoteFile)
        check(!remoteBlame.isVisible, "blame controller stays hidden for remote files")
        remoteFile.close()
        remoteBlame.cancel()
    }

    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try testMultiCommitBlameAndRepeatedOIDs(root: root)
        try testRenameAwareHistoryAndDiffResolution(root: root)
        try testNonUTF8Decoding(root: root)
        try testRefusalsAndCancellation(root: root)
        try testAppKitBlameBarAndHistoryPopover(root: root)
        print("Git file blame tests: \(checks - failures) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
