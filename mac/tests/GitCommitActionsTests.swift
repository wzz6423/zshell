import AppKit
import Foundation
@testable import zshell

@main @MainActor
struct GitCommitActionsTests {
    private static var checks = 0

    private static func check(_ condition: Bool, _ name: String) {
        checks += 1
        print("\(condition ? "PASS" : "FAIL") \(name)")
        precondition(condition, name)
    }

    private static func wait(_ name: String, timeout: TimeInterval = 15, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        check(condition(), name)
    }

    private static func git(_ repo: URL, _ args: String...) -> String {
        let result = GitStatusModel.runGit(args, in: repo.path)
        precondition(result.status == 0, "git \(args.joined(separator: " ")) failed: \(result.stderr)")
        return result.stdout.trimmingCharacters(in: .newlines)
    }

    private static func write(_ repo: URL, _ path: String, _ text: String) {
        let url = repo.appendingPathComponent(path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! text.write(to: url, atomically: true, encoding: .utf8)
    }

    private static func read(_ repo: URL, _ path: String) -> String {
        try! String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
    }

    private static func repository(_ root: URL, _ name: String, branch: String = "main") -> URL {
        let repo = root.appendingPathComponent(name)
        try! FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = git(repo, "init", "-q", "--initial-branch=\(branch)")
        _ = git(repo, "config", "user.name", "Commit Actions Fixture")
        _ = git(repo, "config", "user.email", "actions@example.invalid")
        _ = git(repo, "config", "commit.gpgsign", "false")
        _ = git(repo, "config", "core.hooksPath", "/dev/null")
        write(repo, "file.txt", "line 1\n")
        _ = git(repo, "add", ".")
        _ = git(repo, "commit", "-qm", "initial commit")
        return repo
    }

    private static func model(for repo: URL) -> GitStatusModel {
        let model = GitStatusModel()
        model.sync(root: repo.path)
        wait("repository status loads for \(repo.lastPathComponent)") {
            model.hasResolvedStatus && !model.isRefreshing && model.isRepo
        }
        return model
    }

    private static func refresh(_ model: GitStatusModel) {
        model.refresh()
        wait("repository status refreshes") { !model.isRefreshing }
    }

    private static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    private static func pump(_ view: NSView, iterations: Int = 4) {
        for _ in 0 ..< iterations {
            view.layoutSubtreeIfNeeded()
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    private static func testHashValidator() {
        check(GitStatusModel.isValidCommitHash("abcdef0"), "accepts 7-char lowercase hex hash")
        check(GitStatusModel.isValidCommitHash("ABCDEF0123456789"), "accepts uppercase hex hash")
        check(GitStatusModel.isValidCommitHash(String(repeating: "a", count: 40)), "accepts 40-char SHA-1")
        check(GitStatusModel.isValidCommitHash(String(repeating: "9", count: 64)), "accepts 64-char SHA-256")
        for invalid in [
            "", "abc123", String(repeating: "a", count: 65),
            "-flag", "--no-commit", "--abort", "HEAD", "abcdefg", "abcdef0\n", "abcdef0 ",
        ] {
            check(!GitStatusModel.isValidCommitHash(invalid), "rejects invalid hash '\(invalid)'")
        }
    }

    private static func testCreateBranchFromCommit(_ root: URL) {
        let repo = repository(root, "create-branch")
        let initialHash = git(repo, "rev-parse", "HEAD")
        write(repo, "file.txt", "line 2\n")
        _ = git(repo, "add", ".")
        _ = git(repo, "commit", "-qm", "second commit")
        let secondHash = git(repo, "rev-parse", "HEAD")

        let model = model(for: repo)

        // Reject option injection / invalid hashes.
        var badHashResult: Bool?
        model.createBranch(named: "safe-branch", fromCommit: "--orphan") { badHashResult = $0 }
        wait("invalid commit hash rejected") { badHashResult != nil && !model.isBusy }
        check(
            badHashResult == false && model.lastError == String(localized: "Invalid commit hash"), "createBranch rejects option-like hash")

        // Reject invalid branch names.
        for badName in ["", "   ", "-bad", "bad..name", "has space", "HEAD"] {
            var result: Bool?
            model.createBranch(named: badName, fromCommit: initialHash, checkout: false) { result = $0 }
            wait("invalid branch name '\(badName)' rejected") { result != nil && !model.isBusy && !model.isRefreshing }
            check(result == false && model.lastError != nil, "createBranch rejects invalid name '\(badName)'")
        }

        // Reject duplicate branch name.
        var dupResult: Bool?
        model.createBranch(named: "main", fromCommit: initialHash, checkout: false) { dupResult = $0 }
        wait("duplicate branch rejected") { dupResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            dupResult == false && (model.lastError?.localizedCaseInsensitiveContains("already exists") == true),
            "createBranch surfaces duplicate branch error")

        // Create branch without checkout on dirty worktree succeeds without switching HEAD.
        write(repo, "file.txt", "dirty local edit\n")
        refresh(model)
        var noCheckoutResult: Bool?
        model.createBranch(named: "no-checkout", fromCommit: initialHash, checkout: false) { noCheckoutResult = $0 }
        wait("createBranch(checkout: false) finishes") { noCheckoutResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            noCheckoutResult == true
                && model.branch == "main"
                && model.branches.contains("no-checkout")
                && git(repo, "rev-parse", "no-checkout") == initialHash
                && read(repo, "file.txt") == "dirty local edit\n",
            "createBranch(checkout: false) creates ref at historical commit without disturbing HEAD or dirty files"
        )

        // Dirty worktree blocks checkout: true when historical commit differs.
        var dirtyCheckoutResult: Bool?
        model.createBranch(named: "dirty-blocked", fromCommit: initialHash, checkout: true) { dirtyCheckoutResult = $0 }
        wait("dirty checkout refused") { dirtyCheckoutResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            dirtyCheckoutResult == false && model.branch == "main" && !model.branches.contains("dirty-blocked"),
            "createBranch(checkout: true) refuses dirty worktree overwrite"
        )

        // Clean worktree allows checkout: true.
        _ = git(repo, "checkout", "--", "file.txt")
        refresh(model)
        var checkoutResult: Bool?
        model.createBranch(named: "from-initial", fromCommit: initialHash, checkout: true) { checkoutResult = $0 }
        wait("createBranch(checkout: true) finishes") { checkoutResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            checkoutResult == true
                && model.branch == "from-initial"
                && model.headOID == initialHash
                && model.branches.contains("from-initial")
                && read(repo, "file.txt") == "line 1\n",
            "createBranch(checkout: true) switches to new branch at historical commit"
        )
        check(git(repo, "rev-parse", "main") == secondHash, "original branch remains at second commit")

        // Disabled command guard.
        AppSettings.shared.setCommandEnabled(false, for: .gitCreateBranchFromCommit)
        var disabledResult: Bool?
        model.createBranch(named: "blocked-by-setting", fromCommit: initialHash, checkout: false) { disabledResult = $0 }
        check(disabledResult == false && !model.branches.contains("blocked-by-setting"), "disabled createBranch command is blocked")
        AppSettings.shared.setCommandEnabled(true, for: .gitCreateBranchFromCommit)
    }

    private static func testCherryPickAndRevert(_ root: URL) {
        let repo = repository(root, "cherry-pick-revert")
        let baseHash = git(repo, "rev-parse", "HEAD")

        // Create a side branch with a clean commit and a conflicting commit.
        _ = git(repo, "switch", "-q", "-c", "side")
        write(repo, "side-only.txt", "from side\n")
        _ = git(repo, "add", ".")
        _ = git(repo, "commit", "-qm", "add side file")
        let cleanSideHash = git(repo, "rev-parse", "HEAD")

        write(repo, "file.txt", "side edit\n")
        _ = git(repo, "add", ".")
        _ = git(repo, "commit", "-qm", "side conflicting edit")
        let conflictSideHash = git(repo, "rev-parse", "HEAD")

        // Create a merge commit on another branch.
        _ = git(repo, "switch", "-q", "main")
        write(repo, "main-only.txt", "from main\n")
        _ = git(repo, "add", ".")
        _ = git(repo, "commit", "-qm", "main commit")

        _ = git(repo, "switch", "-q", "-c", "merge-branch", baseHash)
        write(repo, "merge-a.txt", "a\n")
        _ = git(repo, "add", ".")
        _ = git(repo, "commit", "-qm", "branch a")
        _ = git(repo, "merge", "-q", "--no-ff", "main", "-m", "merge main")
        let mergeHash = git(repo, "rev-parse", "HEAD")

        // Return to main and make a conflicting edit to file.txt.
        _ = git(repo, "switch", "-q", "main")
        write(repo, "file.txt", "main edit\n")
        _ = git(repo, "add", ".")
        _ = git(repo, "commit", "-qm", "main conflicting edit")
        let mainBeforeActions = git(repo, "rev-parse", "HEAD")

        let model = model(for: repo)

        // Reject option injection hashes.
        var badPick: Bool?
        model.cherryPickCommit("--no-commit") { badPick = $0 }
        check(badPick == false && model.lastError == String(localized: "Invalid commit hash"), "cherryPickCommit rejects flag injection")
        var badRevert: Bool?
        model.revertCommit("--abort") { badRevert = $0 }
        check(badRevert == false && model.lastError == String(localized: "Invalid commit hash"), "revertCommit rejects flag injection")

        // Refuse merge commits cleanly without guessing `-m 1`.
        var mergePick: Bool?
        model.cherryPickCommit(mergeHash) { mergePick = $0 }
        wait("merge cherry-pick refused") { mergePick != nil && !model.isBusy && !model.isRefreshing }
        let expectedMergePickError = String(
            localized:
                "Merge commits cannot be cherry-picked automatically. Cherry-pick from the terminal with an explicit mainline parent."
        )
        check(
            mergePick == false
                && model.headOID == mainBeforeActions
                && model.lastError == expectedMergePickError,
            "cherryPickCommit refuses merge commits cleanly (got: \(model.lastError ?? "nil"))"
        )

        var mergeRevert: Bool?
        model.revertCommit(mergeHash) { mergeRevert = $0 }
        wait("merge revert refused") { mergeRevert != nil && !model.isBusy && !model.isRefreshing }
        let expectedMergeRevertError = String(
            localized:
                "Merge commits cannot be reverted automatically. Revert from the terminal with an explicit mainline parent."
        )
        check(
            mergeRevert == false
                && model.headOID == mainBeforeActions
                && model.lastError == expectedMergeRevertError,
            "revertCommit refuses merge commits cleanly (got: \(model.lastError ?? "nil"))"
        )

        // Clean cherry-pick succeeds and refreshes status/history.
        var pickResult: Bool?
        model.cherryPickCommit(cleanSideHash) { pickResult = $0 }
        wait("clean cherry-pick completes") { pickResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            pickResult == true
                && FileManager.default.fileExists(atPath: repo.appendingPathComponent("side-only.txt").path)
                && model.recentCommits.first?.subject == "add side file",
            "cherryPickCommit applies commit cleanly and refreshes history"
        )
        let pickedHash = git(repo, "rev-parse", "HEAD")

        // Clean revert removes the cherry-picked file and creates a revert commit.
        var revertResult: Bool?
        model.revertCommit(pickedHash) { revertResult = $0 }
        wait("clean revert completes") { revertResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            revertResult == true
                && !FileManager.default.fileExists(atPath: repo.appendingPathComponent("side-only.txt").path)
                && (model.recentCommits.first?.subject.hasPrefix("Revert ") == true),
            "revertCommit creates revert commit cleanly and refreshes history"
        )

        // Cherry-pick conflict leaves CHERRY_PICK_HEAD, refreshes state, and shows actionable error.
        var pickConflict: Bool?
        model.cherryPickCommit(conflictSideHash) { pickConflict = $0 }
        wait("cherry-pick conflict finishes refresh") { pickConflict != nil && !model.isBusy && !model.isRefreshing }
        let cherryPickHead = GitStatusModel.runGit(["rev-parse", "--verify", "-q", "CHERRY_PICK_HEAD"], in: repo.path)
        check(
            pickConflict == false
                && cherryPickHead.status == 0
                && (model.lastError?.contains("git cherry-pick --abort") == true)
                && model.repositoryOperation == String(localized: "Cherry-pick in progress")
                && !model.mergeEntries.isEmpty,
            "cherryPickCommit conflict detects CHERRY_PICK_HEAD, surfaces abort guidance, and refreshes conflicts"
        )
        _ = git(repo, "cherry-pick", "--abort")
        refresh(model)

        // Revert conflict leaves REVERT_HEAD, refreshes state, and shows actionable error.
        // Modify file.txt again so reverting mainBeforeActions conflicts.
        write(repo, "file.txt", "later conflicting edit\n")
        _ = git(repo, "add", ".")
        _ = git(repo, "commit", "-qm", "later edit")
        refresh(model)

        var revertConflict: Bool?
        model.revertCommit(mainBeforeActions) { revertConflict = $0 }
        wait("revert conflict finishes refresh") { revertConflict != nil && !model.isBusy && !model.isRefreshing }
        let revertHead = GitStatusModel.runGit(["rev-parse", "--verify", "-q", "REVERT_HEAD"], in: repo.path)
        check(
            revertConflict == false
                && revertHead.status == 0
                && (model.lastError?.contains("git revert --abort") == true)
                && model.repositoryOperation == String(localized: "Revert in progress")
                && !model.mergeEntries.isEmpty,
            "revertCommit conflict detects REVERT_HEAD, surfaces abort guidance, and refreshes conflicts"
        )
        _ = git(repo, "revert", "--abort")
        refresh(model)

        // Disabled command guards for cherry-pick and revert.
        AppSettings.shared.setCommandEnabled(false, for: .gitCherryPickCommit)
        var disabledPick: Bool?
        model.cherryPickCommit(cleanSideHash) { disabledPick = $0 }
        check(disabledPick == false, "disabled cherryPickCommit command is blocked")
        AppSettings.shared.setCommandEnabled(true, for: .gitCherryPickCommit)

        AppSettings.shared.setCommandEnabled(false, for: .gitRevertCommit)
        var disabledRevert: Bool?
        model.revertCommit(pickedHash) { disabledRevert = $0 }
        check(disabledRevert == false, "disabled revertCommit command is blocked")
        AppSettings.shared.setCommandEnabled(true, for: .gitRevertCommit)

        // Repository switch while an action is in flight must not leak errors into the new repo.
        let otherRepo = repository(root, "other-repo")
        let otherTopLevel = git(otherRepo, "rev-parse", "--show-toplevel")
        let switchedHead = git(otherRepo, "rev-parse", "HEAD")
        var switchedOutcome: Bool?
        model.cherryPickCommit(mergeHash) { switchedOutcome = $0 }
        model.sync(root: otherRepo.path)
        wait("switched repo loads without leaked error") {
            model.hasResolvedStatus && !model.isBusy && !model.isRefreshing && model.repoRoot == otherTopLevel
        }
        check(
            switchedOutcome != true
                && model.lastError == nil
                && model.headOID == switchedHead,
            "repository switch during commit action prevents leaking stale errors or state"
        )
    }

    private static func testAppKitMenuSheetsAndCommands(_ root: URL) {
        let repo = repository(root, "appkit-ui")
        let firstHash = git(repo, "rev-parse", "HEAD")
        write(repo, "file.txt", "second ui change\n")
        _ = git(repo, "add", ".")
        _ = git(repo, "commit", "-qm", "second ui commit")
        let secondHash = git(repo, "rev-parse", "HEAD")

        let model = model(for: repo)
        let panel = GitPanelNSView(frame: NSRect(x: 0, y: 0, width: 280, height: 700))
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 280, height: 700),
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-git-commit-actions-test")
        window.contentView = panel
        window.orderFront(nil)
        defer {
            panel.detach()
            window.close()
        }

        func configure(remote: Bool = false) {
            panel.configure(
                model: model,
                session: nil,
                isRemote: remote,
                fontScale: 1,
                openFile: { _ in },
                openToSide: { _ in },
                openDiff: { _, _ in },
                openCommitDiff: { _, _ in },
                openStashDiff: { _, _ in },
                openWorktree: { _ in }
            )
            pump(panel)
        }
        configure()

        let history = descendants(panel).compactMap { $0 as? RecentCommitsNSView }.first!
        check(history.layer != nil || history.wantsLayer, "RecentCommitsNSView preserves wantsLayer = true")
        let row = history.subviews.first { String(describing: type(of: $0)).contains("CommitGraphRowView") }!
        let dummyEvent = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        )!
        let contextMenu = row.menu(for: dummyEvent)!
        let titles = contextMenu.items.compactMap { $0.isSeparatorItem ? "---" : $0.title }
        check(
            titles == [
                String(localized: "Copy Commit Hash"),
                String(localized: "Copy Commit Message"),
                "---",
                String(localized: "Create Branch from Commit"),
                String(localized: "Cherry-Pick Commit"),
                String(localized: "Revert Commit"),
            ],
            "CommitGraphRowView context menu lists expected commit actions in order without ellipses"
        )
        check(
            contextMenu.items.allSatisfy { $0.isSeparatorItem || (!$0.title.hasSuffix("…") && !$0.title.hasSuffix("...")) },
            "new commit menu labels have no trailing ellipsis"
        )
        check(
            contextMenu.items[3].isEnabled && contextMenu.items[4].isEnabled && contextMenu.items[5].isEnabled,
            "commit actions enabled for local idle repository"
        )

        // Command enablement via TerminalManager & Command Palette.
        let manager = TerminalManager()
        manager.attach(to: window)
        manager.panelTab = .git
        check(
            GitPanelNSView.canPerformCommand(.gitCreateBranchFromCommit, for: manager)
                && GitPanelNSView.canPerformCommand(.gitCherryPickCommit, for: manager)
                && GitPanelNSView.canPerformCommand(.gitRevertCommit, for: manager),
            "GitPanelNSView enables all 3 commit actions after right-click selection"
        )
        let paletteIDs = Set(PaletteCommand.gitCommitCommands(for: manager).map(\.id))
        check(
            paletteIDs == [
                AppCommand.gitCreateBranchFromCommit.rawValue,
                AppCommand.gitCherryPickCommit.rawValue,
                AppCommand.gitRevertCommit.rawValue,
            ],
            "Command Palette exposes all 3 commit actions for selected commit"
        )

        // Disabled command setting disables both menu item and global routing.
        AppSettings.shared.setCommandEnabled(false, for: .gitRevertCommit)
        let disabledMenu = row.menu(for: dummyEvent)!
        check(
            !disabledMenu.items[5].isEnabled && !GitPanelNSView.canPerformCommand(.gitRevertCommit, for: manager),
            "disabled gitRevertCommit disables context menu item and command routing"
        )
        AppSettings.shared.setCommandEnabled(true, for: .gitRevertCommit)

        // Remote & busy gating on standalone RecentCommitsNSView.
        history.configure(
            commits: model.recentCommits, expandedCommitIDs: [], fontScale: 1,
            hasMoreCommits: false, isLoadingMore: false, isRemote: false, isBusy: true
        )
        let busyRow = history.subviews.first { String(describing: type(of: $0)).contains("CommitGraphRowView") }!
        let busyMenu = busyRow.menu(for: dummyEvent)!
        check(
            !busyMenu.items[3].isEnabled && !busyMenu.items[4].isEnabled && !busyMenu.items[5].isEnabled
                && !history.canPerformCommand(.gitCherryPickCommit),
            "isBusy disables commit action menu items and commands"
        )
        history.configure(
            commits: model.recentCommits, expandedCommitIDs: [], fontScale: 1,
            hasMoreCommits: false, isLoadingMore: false, isRemote: true, isBusy: false
        )
        let remoteRow = history.subviews.first { String(describing: type(of: $0)).contains("CommitGraphRowView") }!
        let remoteMenu = remoteRow.menu(for: dummyEvent)!
        check(
            !remoteMenu.items[3].isEnabled && !remoteMenu.items[4].isEnabled && !remoteMenu.items[5].isEnabled
                && !history.canPerformCommand(.gitCreateBranchFromCommit),
            "isRemote disables commit action menu items and commands"
        )

        // Restore live local panel state and test native sheets.
        configure()
        let firstCommitRow = history.subviews.filter {
            String(describing: type(of: $0)).contains("CommitGraphRowView")
        }[1]
        let histMenu = firstCommitRow.menu(for: dummyEvent)!

        // Create Branch from Commit sheet via context menu on initial commit.
        NSApp.sendAction(histMenu.items[3].action!, to: histMenu.items[3].target, from: histMenu.items[3])
        wait("Create Branch from Commit sheet appears") { window.attachedSheet != nil }
        let createSheet = window.attachedSheet!
        let checkbox = descendants(createSheet.contentView!).compactMap { $0 as? NSButton }.first {
            $0.title == String(localized: "Switch to new branch")
        }!
        let createButton = descendants(createSheet.contentView!).compactMap { $0 as? NSButton }.first {
            $0.title == String(localized: "Create Branch")
        }!
        let createText = descendants(createSheet.contentView!).compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
        check(
            checkbox.state == .on && !createButton.isEnabled && createText.contains(String(firstHash.prefix(7)))
                && createText.contains("initial commit"),
            "Create Branch sheet defaults checkbox on, disables button when empty, and shows commit hash and subject"
        )
        window.endSheet(createSheet, returnCode: .alertSecondButtonReturn)
        wait("Create Branch cancel dismisses sheet") { window.attachedSheet == nil }
        check(model.branch == "main" && !model.branches.contains("ui-branch"), "cancelling Create Branch preserves branch")

        NSApp.sendAction(histMenu.items[3].action!, to: histMenu.items[3].target, from: histMenu.items[3])
        wait("Create Branch sheet reopens") { window.attachedSheet != nil }
        let reopenSheet = window.attachedSheet!
        let reopenField = descendants(reopenSheet.contentView!).compactMap { $0 as? NSTextField }.first { $0.isEditable }!
        let reopenCreate = descendants(reopenSheet.contentView!).compactMap { $0 as? NSButton }.first {
            $0.title == String(localized: "Create Branch")
        }!
        reopenField.stringValue = "ui-branch"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: reopenField)
        pump(panel)
        check(reopenCreate.isEnabled, "Create Branch button enables once branch name is entered")
        reopenCreate.performClick(nil)
        wait("Create Branch sheet switches to new branch") {
            model.branch == "ui-branch" && !model.isBusy && !model.isRefreshing
        }
        check(model.headOID == firstHash, "Create Branch sheet created branch at the selected historical commit")

        // Switch back to main so secondHash is in history, then revert it through the confirmation sheet.
        model.switchBranch(to: "main")
        wait("switched back to main") { model.branch == "main" && model.headOID == secondHash && !model.isBusy && !model.isRefreshing }
        pump(panel)
        let currentTopRow = history.subviews.first { String(describing: type(of: $0)).contains("CommitGraphRowView") }!
        let revertMenu = currentTopRow.menu(for: dummyEvent)!
        let revertHash = model.headOID!
        NSApp.sendAction(revertMenu.items[5].action!, to: revertMenu.items[5].target, from: revertMenu.items[5])
        wait("Revert confirmation sheet appears") { window.attachedSheet != nil }
        let revertSheetText = descendants(window.attachedSheet!.contentView!)
            .compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
        check(
            revertSheetText.contains(String(revertHash.prefix(7)))
                && revertSheetText.contains("second ui commit")
                && revertSheetText.contains("main"),
            "Revert confirmation names short hash, subject, and target branch"
        )
        let revertButton = descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first {
            $0.title == String(localized: "Revert")
        }!
        revertButton.performClick(nil)
        wait("confirmed Revert completes") {
            model.headOID != revertHash && !model.isBusy && !model.isRefreshing
        }
        check(read(repo, "file.txt") == "line 1\n", "confirmed Revert undoes commit changes")

        // Cherry-Pick secondHash back onto main through the confirmation sheet (cancel check + confirm).
        pump(panel)
        let secondRow = history.subviews.filter {
            String(describing: type(of: $0)).contains("CommitGraphRowView")
        }[1]
        let pickMenu = secondRow.menu(for: dummyEvent)!
        let headBeforePick = model.headOID!
        NSApp.sendAction(pickMenu.items[4].action!, to: pickMenu.items[4].target, from: pickMenu.items[4])
        wait("Cherry-Pick confirmation sheet appears") { window.attachedSheet != nil }
        let pickSheetText = descendants(window.attachedSheet!.contentView!)
            .compactMap { ($0 as? NSTextField)?.stringValue }.joined(separator: "\n")
        check(
            pickSheetText.contains(String(secondHash.prefix(7)))
                && pickSheetText.contains("second ui commit")
                && pickSheetText.contains("main"),
            "Cherry-Pick confirmation names short hash, subject, and target branch"
        )
        window.endSheet(window.attachedSheet!, returnCode: .alertSecondButtonReturn)
        wait("Cherry-Pick cancel dismisses sheet") { window.attachedSheet == nil }
        check(model.headOID == headBeforePick, "cancelling Cherry-Pick preserves HEAD")

        NSApp.sendAction(pickMenu.items[4].action!, to: pickMenu.items[4].target, from: pickMenu.items[4])
        wait("Cherry-Pick sheet reopens") { window.attachedSheet != nil }
        let pickButton = descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first {
            $0.title == String(localized: "Cherry-Pick")
        }!
        pickButton.performClick(nil)
        wait("confirmed Cherry-Pick completes") {
            model.headOID != headBeforePick && !model.isBusy && !model.isRefreshing
        }
        check(read(repo, "file.txt") == "second ui change\n", "confirmed Cherry-Pick applies commit changes")
    }

    static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        AppSettings.shared.showPullRequestStatus = false
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        testHashValidator()
        testCreateBranchFromCommit(root)
        testCherryPickAndRevert(root)
        testAppKitMenuSheetsAndCommands(root)
        print("Git commit actions: \(checks) passed, 0 failed")
    }
}
