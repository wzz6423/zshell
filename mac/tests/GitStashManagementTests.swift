import AppKit
import Foundation
@testable import zshell

@main @MainActor
struct GitStashManagementTests {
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
        _ = git(repo, "config", "user.name", "Stash Fixture")
        _ = git(repo, "config", "user.email", "stash@example.invalid")
        _ = git(repo, "config", "commit.gpgsign", "false")
        _ = git(repo, "config", "core.hooksPath", "/dev/null")
        write(repo, "tracked.txt", "base\n")
        write(repo, "to-delete.txt", "gone soon\n")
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

    private static func testParsingAndSpecialCharacters(_ root: URL) {
        let repo = repository(root, "parsing", branch: "feat/贮藏-branch")
        write(repo, "tracked.txt", "first edit\n")
        let trickyMessage = "pipe | colon : quote \" unit \u{1f} record \u{1e} end"
        _ = git(repo, "stash", "push", "-q", "-m", trickyMessage)

        write(repo, "tracked.txt", "second edit\n")
        _ = git(repo, "stash", "push", "-q")

        // Detached HEAD stash verifies `(no branch)` resolves to `branch == nil`.
        _ = git(repo, "switch", "-q", "--detach", "HEAD")
        write(repo, "tracked.txt", "detached edit\n")
        _ = git(repo, "stash", "push", "-q", "-m", "detached note")

        let model = model(for: repo)
        check(model.stashCount == 3 && model.stashes.count == 3, "parses all three stashes with accurate count")

        let detached = model.stashes[0]
        check(
            detached.index == 0 && detached.reference == "stash@{0}"
                && detached.branch == nil && detached.message == "detached note",
            "detached HEAD stash parses nil branch and custom message"
        )

        let wip = model.stashes[1]
        check(
            wip.index == 1 && wip.reference == "stash@{1}"
                && wip.branch == "feat/贮藏-branch" && wip.message.hasPrefix("WIP: "),
            "default WIP stash extracts Unicode branch name and WIP summary"
        )

        let special = model.stashes[2]
        check(
            special.index == 2 && special.reference == "stash@{2}"
                && special.branch == "feat/贮藏-branch" && special.message == trickyMessage,
            "custom message with pipes, colons, quotes, and control separators parses verbatim"
        )

        // Direct unit check on `\x1e`-delimited synthetic fixtures as well.
        let synthetic =
            "1111111111111111111111111111111111111111\u{1f}stash@{0}\u{1f}1700000000\u{1f}aaaa bbbb cccc\u{1f}raw stored stash\u{1e}\n"
        let parsed = GitStatusModel.parseStashes(synthetic)
        check(
            parsed.count == 1 && parsed[0].branch == nil && parsed[0].message == "raw stored stash"
                && parsed[0].parentOID == "aaaa" && parsed[0].untrackedParentOID == "cccc",
            "synthetic parser handles raw stash store messages and 3-parent OIDs"
        )
    }

    private static func testCreationFilesAndDiffs(_ root: URL) {
        let repo = repository(root, "creation-and-diffs")
        let model = model(for: repo)

        // Only untracked file present + includeUntracked == false should refuse cleanly.
        write(repo, "only-untracked.txt", "untracked content\n")
        refresh(model)
        var trackedOnlyResult: Bool?
        model.stash(message: "should not run", includeUntracked: false) { trackedOnlyResult = $0 }
        wait("untracked-only tracked stash is refused") { trackedOnlyResult != nil && !model.isBusy }
        check(trackedOnlyResult == false && model.stashCount == 0, "tracked-only stash rejects untracked-only working tree")

        // Stash with includeUntracked == true and custom message (tracked edit + deletion + new staged + untracked).
        write(repo, "tracked.txt", "modified in stash\n")
        try! FileManager.default.removeItem(at: repo.appendingPathComponent("to-delete.txt"))
        write(repo, "added.txt", "added staged\n")
        _ = git(repo, "add", "added.txt")
        write(repo, "dir/untracked note.txt", "hello from ^3\nsecond line\n")
        refresh(model)

        var createNamedResult: Bool?
        model.stash(message: "feature checkpoint", includeUntracked: true) { createNamedResult = $0 }
        wait("named stash creation finishes") { createNamedResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            createNamedResult == true && model.stashCount == 1 && model.totalChangeCount == 0, "named stash with untracked files succeeds")

        let namedStash = model.stashes[0]
        check(namedStash.message == "feature checkpoint" && namedStash.branch == "main", "named stash preserves message and branch")
        check(!namedStash.filesLoaded && namedStash.files.isEmpty, "stash files stay lazy until expanded")

        model.loadStashFiles(for: namedStash)
        wait("lazy stash file load completes") {
            model.stashes.first?.filesLoaded == true && model.stashes.first?.isLoadingFiles == false
        }

        let loaded = model.stashes[0]
        check(loaded.hasUntrackedFiles, "loaded stash reports untracked files from ^3")
        let byPath = Dictionary(uniqueKeysWithValues: loaded.files.map { ($0.path, $0) })
        check(byPath["tracked.txt"]?.status == "M" && byPath["tracked.txt"]?.isUntracked == false, "tracked modification is listed")
        check(byPath["to-delete.txt"]?.status == "D" && byPath["to-delete.txt"]?.isUntracked == false, "tracked deletion is listed")
        check(byPath["added.txt"]?.status == "A" && byPath["added.txt"]?.isUntracked == false, "staged addition is listed")
        check(
            byPath["dir/untracked note.txt"]?.status == "?" && byPath["dir/untracked note.txt"]?.isUntracked == true,
            "nested untracked file from stash^3 is listed"
        )
        check(
            byPath["only-untracked.txt"]?.status == "?" && byPath["only-untracked.txt"]?.isUntracked == true,
            "root untracked file from stash^3 is listed"
        )

        // Verify DiffTab renders both tracked (oid^1 -> oid) and untracked (empty -> oid^3) stash diffs.
        let trackedFile = byPath["tracked.txt"]!
        let trackedDiff = DiffTab(
            repoRoot: repo.path,
            path: trackedFile.path,
            staged: false,
            untracked: trackedFile.isUntracked,
            origPath: trackedFile.originalPath,
            commitHash: loaded.oid,
            commitParentHash: loaded.parentOID,
            commitStatus: trackedFile.status,
            stashReference: loaded.reference
        )
        wait("tracked stash diff loads") { !trackedDiff.isLoading }
        check(
            trackedDiff.web.oldContent == "base\n" && trackedDiff.web.newContent == "modified in stash\n"
                && !trackedDiff.isEditable && trackedDiff.title == "tracked.txt (stash@{0})",
            "tracked stash diff compares base commit against stashed worktree"
        )

        let untrackedFile = byPath["dir/untracked note.txt"]!
        let untrackedDiff = DiffTab(
            repoRoot: repo.path,
            path: untrackedFile.path,
            staged: false,
            untracked: untrackedFile.isUntracked,
            origPath: nil,
            commitHash: loaded.oid,
            commitParentHash: nil,
            commitStatus: untrackedFile.status,
            stashReference: loaded.reference
        )
        wait("untracked stash^3 diff loads") { !untrackedDiff.isLoading }
        check(
            untrackedDiff.web.oldContent.isEmpty && untrackedDiff.web.newContent == "hello from ^3\nsecond line\n"
                && !untrackedDiff.isEditable && untrackedDiff.title == "untracked note.txt (stash@{0})",
            "untracked stash diff compares empty base against stash^3 blob"
        )

        let deletedFile = byPath["to-delete.txt"]!
        let deletedDiff = DiffTab(
            repoRoot: repo.path,
            path: deletedFile.path,
            staged: false,
            untracked: false,
            origPath: nil,
            commitHash: loaded.oid,
            commitParentHash: loaded.parentOID,
            commitStatus: deletedFile.status,
            stashReference: loaded.reference
        )
        wait("deleted stash diff loads") { !deletedDiff.isLoading }
        check(
            deletedDiff.web.oldContent == "gone soon\n" && deletedDiff.web.newContent.isEmpty,
            "deleted stash diff shows original content on left and empty on right"
        )

        // Create a second stash with nil/blank message and includeUntracked == false; untracked file stays in worktree.
        write(repo, "tracked.txt", "second tracked change\n")
        write(repo, "leave-me.txt", "stay in worktree\n")
        refresh(model)
        var trackedOnlyStash: Bool?
        model.stash(message: "   ", includeUntracked: false) { trackedOnlyStash = $0 }
        wait("tracked-only blank-message stash completes") { trackedOnlyStash != nil && !model.isBusy && !model.isRefreshing }
        check(
            trackedOnlyStash == true && model.stashCount == 2
                && FileManager.default.fileExists(atPath: repo.appendingPathComponent("leave-me.txt").path),
            "includeUntracked=false stashes tracked edits while leaving untracked files untouched"
        )
        check(model.stashes[0].message.hasPrefix("WIP: "), "blank message falls back to Git default WIP summary")
        // Verify cached files for the shifted first stash survived moving from stash@{0} to stash@{1}!
        check(
            model.stashes[1].oid == loaded.oid && model.stashes[1].filesLoaded && model.stashes[1].files == loaded.files,
            "cached stash files stay intact when reflog index shifts from stash@{0} to stash@{1}"
        )
    }

    private static func testTargetedOperationsAndStaleOIDRejection(_ root: URL) {
        let repo = repository(root, "targeted-and-stale")
        write(repo, "tracked.txt", "older stash body\n")
        _ = git(repo, "stash", "push", "-q", "-m", "older stash")
        write(repo, "tracked.txt", "newer stash body\n")
        _ = git(repo, "stash", "push", "-q", "-m", "newer stash")

        let model = model(for: repo)
        check(model.stashes.count == 2 && model.stashes[1].reference == "stash@{1}", "fixture has two stashes")
        let older = model.stashes[1]
        let newer = model.stashes[0]

        // Apply non-zero index stash@{1}: working tree gets older body, both stashes remain.
        var applyResult: Bool?
        model.stashApply(older) { applyResult = $0 }
        wait("apply stash@{1} finishes") { applyResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            applyResult == true && read(repo, "tracked.txt") == "older stash body\n" && model.stashCount == 2,
            "applying stash@{1} restores its exact changes without removing either stash"
        )
        _ = git(repo, "checkout", "--", "tracked.txt")
        refresh(model)

        // Push a third stash behind the model's back so `newer` (which claims `stash@{0}`) is now stale!
        write(repo, "tracked.txt", "surprise external stash\n")
        _ = git(repo, "stash", "push", "-q", "-m", "external push")
        let externalOID = git(repo, "rev-parse", "stash@{0}")
        check(externalOID != newer.oid, "external push shifted stash@{0} to a different OID")

        // Stale apply MUST fail cleanly, leave working tree clean, leave all 3 stashes intact, and trigger refresh!
        var staleApply: Bool?
        model.stashApply(newer) { staleApply = $0 }
        wait("stale apply fails and refreshes") { staleApply != nil && !model.isBusy && !model.isRefreshing }
        check(
            staleApply == false && read(repo, "tracked.txt") == "base\n"
                && model.stashCount == 3 && model.stashes[0].oid == externalOID
                && model.lastError != nil,
            "stale OID rejects apply, preserves working tree, and refreshes shifted stash list"
        )

        // Take a fresh snapshot of stash@{0} (external), then push another externally and test stale drop + stale pop!
        let snapshotZero = model.stashes[0]
        write(repo, "tracked.txt", "fourth external stash\n")
        _ = git(repo, "stash", "push", "-q", "-m", "fourth push")
        let fourthOID = git(repo, "rev-parse", "stash@{0}")

        var staleDrop: Bool?
        model.stashDrop(snapshotZero) { staleDrop = $0 }
        wait("stale drop fails and refreshes") { staleDrop != nil && !model.isBusy && !model.isRefreshing }
        check(
            staleDrop == false && model.stashCount == 4 && model.stashes[0].oid == fourthOID,
            "stale OID refuses to drop the shifted stash@{0} and refreshes"
        )

        // Pop non-zero index stash@{2} (which is now `newer`, after two external pushes).
        let targetPop = model.stashes.first { $0.oid == newer.oid }!
        check(targetPop.reference == "stash@{2}", "newer stash shifted cleanly to stash@{2}")
        var popResult: Bool?
        model.stashPop(targetPop) { popResult = $0 }
        wait("pop stash@{2} finishes") { popResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            popResult == true && read(repo, "tracked.txt") == "newer stash body\n"
                && model.stashCount == 3 && !model.stashes.contains(where: { $0.oid == newer.oid }),
            "popping specific non-zero stash@{2} applies its changes and removes only that stash"
        )
        _ = git(repo, "checkout", "--", "tracked.txt")
        refresh(model)

        // Drop non-zero index stash@{1} without modifying working tree.
        let targetDrop = model.stashes[1]
        var dropResult: Bool?
        model.stashDrop(targetDrop) { dropResult = $0 }
        wait("drop stash@{1} finishes") { dropResult != nil && !model.isBusy && !model.isRefreshing }
        check(
            dropResult == true && read(repo, "tracked.txt") == "base\n"
                && model.stashCount == 2 && !model.stashes.contains(where: { $0.oid == targetDrop.oid }),
            "dropping specific non-zero stash@{1} removes only that entry and leaves working tree untouched"
        )
    }

    private static func testAppKitPanelUIAndDialogs(_ root: URL) {
        let repo = repository(root, "appkit-panel")
        write(repo, "tracked.txt", "ui modified\n")
        write(repo, "ui-untracked.txt", "ui untracked\n")
        _ = git(repo, "stash", "push", "-q", "-u", "-m", "UI visible stash")

        let model = model(for: repo)
        let panel = GitPanelNSView(frame: NSRect(x: 0, y: 0, width: 260, height: 700))
        let window = NSWindow(
            contentRect: NSRect(x: -4000, y: -4000, width: 260, height: 700),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.identifier = NSUserInterfaceItemIdentifier("main-git-stash-test")
        window.contentView = panel
        window.orderFront(nil)
        defer {
            panel.detach()
            window.close()
        }

        var openedDiffs: [(GitStatusModel.StashEntry, GitStatusModel.StashEntry.FileChange)] = []
        func configure(scale: CGFloat = 1, remote: Bool = false) {
            panel.configure(
                model: model, session: nil, isRemote: remote, fontScale: scale,
                openFile: { _ in }, openToSide: { _ in }, openDiff: { _, _ in },
                openCommitDiff: { _, _ in },
                openStashDiff: { stash, file in openedDiffs.append((stash, file)) },
                openWorktree: { _ in })
            pump(panel)
        }
        configure()

        let stashesHeader = descendants(panel).compactMap { $0 as? GitPanelSectionHeaderView }.first { header in
            !header.isHidden && descendants(header).compactMap { $0 as? NSButton }.contains { $0.title == String(localized: "STASHES") }
        }
        check(stashesHeader != nil, "STASHES section header is visible when stashes exist")

        let stashesView = descendants(panel).compactMap { $0 as? GitStashesNSView }.first!
        check(!stashesView.isHidden && stashesView.requiredHeight > 0, "GitStashesNSView renders stash rows")

        // Expand the stash row and verify lazy file rows + diff opening.
        let rowToggle = descendants(stashesView).compactMap { $0 as? NSButton }.first {
            $0.accessibilityIdentifier() == "stashRow"
        }!
        rowToggle.performClick(nil)
        wait("expanding stash row loads its files") {
            model.stashes.first?.filesLoaded == true && !model.stashes[0].isLoadingFiles
        }
        pump(panel)

        let fileRows = descendants(stashesView).filter { $0.accessibilityIdentifier() == "stashFileRow" }
        check(fileRows.count == 2, "expanded stash renders tracked and untracked file rows")
        check(fileRows[0].accessibilityPerformPress(), "activating a stash file row opens its diff")
        check(openedDiffs.count == 1 && openedDiffs[0].0.oid == model.stashes[0].oid, "openStashDiff receives stash and file")

        // Context menu exposes Apply, Pop, Drop, Copy Stash Reference.
        let contextMenu = rowToggle.menu!
        let titles = contextMenu.items.map(\.title)
        check(
            titles.contains(String(localized: "Apply Stash"))
                && titles.contains(String(localized: "Pop Stash"))
                && titles.contains(String(localized: "Drop Stash"))
                && titles.contains(String(localized: "Copy Stash Reference")),
            "stash context menu offers Apply, Pop, Drop, and Copy Stash Reference"
        )

        // Copy Stash Reference writes stash@{0} to pasteboard.
        let pasteboard = NSPasteboard.general
        let savedItems = (pasteboard.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type, $0) } }
        }
        defer {
            pasteboard.clearContents()
            let restored = savedItems.map { values -> NSPasteboardItem in
                let item = NSPasteboardItem()
                for (type, data) in values { item.setData(data, forType: type) }
                return item
            }
            pasteboard.writeObjects(restored)
        }
        pasteboard.clearContents()
        let copyRefItem = contextMenu.items.first { $0.title == String(localized: "Copy Stash Reference") }!
        NSApp.sendAction(copyRefItem.action!, to: copyRefItem.target, from: copyRefItem)
        check(pasteboard.string(forType: .string) == "stash@{0}", "Copy Stash Reference copies exact reflog selector")

        // Collapse and re-expand section header.
        let sectionToggle = descendants(stashesHeader!).compactMap { $0 as? NSButton }.first {
            $0.title == String(localized: "STASHES")
        }!
        sectionToggle.performClick(nil)
        pump(panel)
        check(stashesView.isHidden, "clicking STASHES header collapses the section")
        sectionToggle.performClick(nil)
        pump(panel)
        check(!stashesView.isHidden, "clicking STASHES header again expands the section")

        // Narrow width & font scale layout audit.
        for scale in [0.9, 1.0, 1.5, 2.0, 24.0 / 14.0 * 1.5] {
            for width in [162.0, 180.0, 240.0, 500.0] {
                window.setContentSize(NSSize(width: width, height: 700))
                configure(scale: scale)
                let countLabel = stashesHeader!.subviews.compactMap { $0 as? NSTextField }.first!
                check(stashesHeader!.bounds.contains(countLabel.frame), "stash count fits at \(scale), \(width)")
                for row in stashesView.subviews {
                    check(row.frame.width <= stashesView.bounds.width + 0.5, "stash row fits at \(scale), \(width)")
                    for button in descendants(row).compactMap({ $0 as? NSButton }) where !button.isHidden {
                        check(row.bounds.contains(button.frame), "stash button stays in row bounds at \(scale), \(width)")
                    }
                }
            }
        }
        window.setContentSize(NSSize(width: 260, height: 700))
        configure()

        // Remote repos hide stashes section.
        configure(remote: true)
        check(stashesView.isHidden, "remote Git panel hides stashes section")
        configure(remote: false)

        // Command disablement guard + Command Palette wiring.
        let manager = TerminalManager()
        manager.attach(to: window)
        manager.panelTab = .git
        check(GitPanelNSView.canPerformCommand(.gitStashApply, for: manager), "gitStashApply enabled when stash exists")
        check(GitPanelNSView.canPerformCommand(.gitStashPop, for: manager), "gitStashPop enabled when stash exists")
        check(GitPanelNSView.canPerformCommand(.gitStashDrop, for: manager), "gitStashDrop enabled when stash exists")
        let paletteIDs = Set(PaletteCommand.gitStashCommands(for: manager).map(\.id))
        check(
            paletteIDs.contains(AppCommand.gitStashApply.rawValue)
                && paletteIDs.contains(AppCommand.gitStashPop.rawValue)
                && paletteIDs.contains(AppCommand.gitStashDrop.rawValue),
            "Command Palette exposes available Git stash commands"
        )
        AppSettings.shared.setCommandEnabled(false, for: .gitStashDrop)
        check(!GitPanelNSView.canPerformCommand(.gitStashDrop, for: manager), "disabled gitStashDrop command is blocked")
        AppSettings.shared.setCommandEnabled(true, for: .gitStashDrop)

        // Drop Stash MUST prompt for confirmation; cancelling keeps stash, confirming drops it.
        let dropItem = contextMenu.items.first { $0.title == String(localized: "Drop Stash") }!
        NSApp.sendAction(dropItem.action!, to: dropItem.target, from: dropItem)
        wait("Drop Stash opens confirmation sheet") { window.attachedSheet != nil }
        let sheetText = descendants(window.attachedSheet!.contentView!)
            .compactMap { ($0 as? NSTextField)?.stringValue }
            .joined(separator: "\n")
        check(
            sheetText.contains("stash@{0}") && sheetText.contains("UI visible stash"),
            "Drop Stash confirmation names the stash ref and message"
        )
        window.endSheet(window.attachedSheet!, returnCode: .alertSecondButtonReturn)
        wait("cancelling Drop Stash dismisses sheet") { window.attachedSheet == nil }
        check(model.stashCount == 1, "cancelling Drop Stash preserves the stash")

        NSApp.sendAction(dropItem.action!, to: dropItem.target, from: dropItem)
        wait("Drop Stash sheet reopens") { window.attachedSheet != nil }
        let confirmDrop = descendants(window.attachedSheet!.contentView!).compactMap { $0 as? NSButton }.first {
            $0.title == String(localized: "Drop Stash")
        }!
        confirmDrop.performClick(nil)
        wait("confirmed Drop Stash removes stash and hides section") {
            model.stashCount == 0 && !model.isBusy && !model.isRefreshing
        }
        pump(panel)
        check(stashesView.isHidden, "STASHES section hides once the last stash is dropped")

        // Stash Changes sheet: optional message + Include untracked files (default checked), instant Return works.
        write(repo, "tracked.txt", "sheet stash change\n")
        write(repo, "sheet-untracked.txt", "sheet untracked\n")
        refresh(model)
        pump(panel)
        check(GitPanelNSView.performCommand(.gitStash, for: manager), "gitStash command opens Stash Changes sheet")
        wait("Stash Changes sheet appears") { window.attachedSheet != nil }
        let stashSheet = window.attachedSheet!
        let messageField = descendants(stashSheet.contentView!).compactMap { $0 as? NSTextField }.first { $0.isEditable }!
        let untrackedCheckbox = descendants(stashSheet.contentView!).compactMap { $0 as? NSButton }.first {
            $0.title == String(localized: "Include untracked files")
        }!
        check(untrackedCheckbox.state == .on, "Include untracked files defaults to checked")
        messageField.stringValue = "from native sheet"
        let acceptStash = descendants(stashSheet.contentView!).compactMap { $0 as? NSButton }.first {
            $0.title == String(localized: "Stash Changes")
        }!
        check(
            acceptStash.isEnabled && (acceptStash.keyEquivalent == "\r" || stashSheet.defaultButtonCell === acceptStash.cell),
            "Stash Changes primary button is Return-enabled immediately"
        )
        acceptStash.performClick(nil)
        wait("Stash Changes sheet creates named stash with untracked files") {
            model.stashCount == 1 && !model.isBusy && !model.isRefreshing && model.totalChangeCount == 0
        }
        check(
            model.stashes[0].message == "from native sheet"
                && !FileManager.default.fileExists(atPath: repo.appendingPathComponent("sheet-untracked.txt").path),
            "Stash Changes sheet creates the named stash and includes untracked files"
        )
    }

    private final class AtomicFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false

        func set() {
            lock.withLock { value = true }
        }

        func get() -> Bool {
            lock.withLock { value }
        }
    }

    private static func testLoadStashFilesCancellationAndGenerationGuard(_ root: URL) {
        let repoA = repository(root, "stash-cancel-a")
        let repoB = repository(root, "stash-cancel-b")
        write(repoA, "tracked.txt", "stash edit\n")
        _ = git(repoA, "stash", "push", "-q", "-m", "cancel target")

        let model = model(for: repoA)
        let stash = model.stashes[0]

        let firstStarted = AtomicFlag()
        let firstRelease = DispatchSemaphore(value: 0)
        let firstFinished = AtomicFlag()
        let firstSawCancellation = AtomicFlag()
        model.loadStashFiles(for: stash) { _, _, _, _ in
            firstStarted.set()
            let deadline = Date().addingTimeInterval(5)
            while !Task.isCancelled, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.005)
            }
            if Task.isCancelled { firstSawCancellation.set() }
            _ = firstRelease.wait(timeout: .now() + 5)
            firstFinished.set()
            return .success(
                .init(
                    files: [.init(status: "M", path: "stale.txt", originalPath: nil, isUntracked: false)],
                    omittedFileCount: 0,
                    hasUntrackedFiles: false
                ))
        }
        wait("first stash file load enters worker") { firstStarted.get() }
        check(model.stashes[0].isLoadingFiles, "first stash file load marks entry loading")

        model.sync(root: repoB.path)
        wait("switching to repoB resolves") {
            model.hasResolvedStatus && !model.isRefreshing && model.rootPath == repoB.path
        }
        wait("repo switch cancels detached stash file worker") {
            firstSawCancellation.get()
        }

        model.sync(root: repoA.path)
        wait("switching back to repoA resolves") {
            model.hasResolvedStatus && !model.isRefreshing && model.rootPath == repoA.path && model.stashes.count == 1
        }
        let reloadedStash = model.stashes[0]
        check(reloadedStash.oid == stash.oid, "returning to repoA exposes the same stash OID in a new generation")

        let secondStarted = AtomicFlag()
        let secondRelease = DispatchSemaphore(value: 0)
        model.loadStashFiles(for: reloadedStash) { _, _, _, _ in
            secondStarted.set()
            _ = secondRelease.wait(timeout: .now() + 5)
            return .success(
                .init(
                    files: [.init(status: "M", path: "fresh.txt", originalPath: nil, isUntracked: false)],
                    omittedFileCount: 0,
                    hasUntrackedFiles: false
                ))
        }
        wait("second stash file load enters worker") { secondStarted.get() }
        check(model.stashes[0].isLoadingFiles, "second stash file load marks entry loading")

        firstRelease.signal()
        wait("stale stash worker finishes") { firstFinished.get() }
        for _ in 0 ..< 10 {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        check(model.stashes[0].isLoadingFiles, "stale completion does not clear newer generation loading flag")
        check(!model.stashes[0].filesLoaded && model.stashes[0].files.isEmpty, "stale completion does not apply stale files")

        let duplicateInvoked = AtomicFlag()
        model.loadStashFiles(for: reloadedStash) { _, _, _, _ in
            duplicateInvoked.set()
            return .failure(.init(message: "should not run"))
        }
        for _ in 0 ..< 5 {
            _ = RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        check(!duplicateInvoked.get(), "stale completion leaves newer generation OID in loadingStashOIDs")

        secondRelease.signal()
        wait("newer generation stash file load completes") {
            model.stashes[0].filesLoaded && !model.stashes[0].isLoadingFiles
        }
        check(model.stashes[0].files.map(\.path) == ["fresh.txt"], "newer generation result wins")
    }

    private static func testSnapshotRestoreAndDeduplication(_ root: URL) {
        let repo = repository(root, "snapshot-restore")
        write(repo, "tracked.txt", "stashed tracked\n")
        write(repo, "untracked-restore.txt", "restored from ^3\n")
        _ = git(repo, "stash", "push", "-q", "-u", "-m", "restore stash")
        let model = model(for: repo)
        let stash = model.stashes[0]
        model.loadStashFiles(for: stash)
        wait("stash files loaded for snapshot restore") {
            model.stashes.first?.filesLoaded == true && model.stashes.first?.isLoadingFiles == false
        }
        let loaded = model.stashes[0]
        let trackedFile = loaded.files.first { $0.path == "tracked.txt" }!
        let untrackedFile = loaded.files.first { $0.path == "untracked-restore.txt" }!

        let manager = TerminalManager()
        defer {
            manager.projects.forEach { $0.terminateAll() }
            manager.windowClosed()
        }
        let project = Project(fallbackName: "StashRestore", manager: manager, createInitialSession: false)
        manager.projects = [project]
        manager.selectedProjectID = project.id

        // Open both tracked and untracked stash diffs via openStashDiff and round-trip via SessionSnapshot.
        project.openStashDiff(
            repoRoot: repo.path,
            path: trackedFile.path,
            stashOID: loaded.oid,
            stashReference: loaded.reference,
            parentOID: loaded.parentOID,
            status: trackedFile.status,
            untracked: false,
            origPath: trackedFile.originalPath
        )
        project.openStashDiff(
            repoRoot: repo.path,
            path: untrackedFile.path,
            stashOID: loaded.oid,
            stashReference: loaded.reference,
            parentOID: nil,
            status: untrackedFile.status,
            untracked: true,
            origPath: nil
        )
        check(project.tabs.count == 2, "opened tracked and untracked stash diff tabs")

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for (originalContent, expectedOld, expectedNew, expectedTitle, expectedUntracked) in [
            (project.tabs[0].allPanes[0].content, "base\n", "stashed tracked\n", "tracked.txt (stash@{0})", false),
            (
                project.tabs[1].allPanes[0].content, "", "restored from ^3\n",
                "untracked-restore.txt (stash@{0})", true
            ),
        ] {
            let encoded = try! encoder.encode(TerminalManager.contentSnapshot(originalContent))
            let decoded = try! decoder.decode(SessionSnapshot.ProjectSnapshot.PaneContentSnapshot.self, from: encoded)
            let restored = project.makeContent(from: decoded, launchSettings: TerminalLaunchSettings())
            guard case .diff(let restoredDiff) = restored else {
                check(false, "restored stash snapshot produced non-diff content")
                return
            }
            wait("restored stash diff loads for \(expectedTitle)") { !restoredDiff.isLoading }
            check(
                restoredDiff.untracked == expectedUntracked
                    && restoredDiff.stashReference == loaded.reference
                    && restoredDiff.title == expectedTitle
                    && restoredDiff.web.oldContent == expectedOld
                    && restoredDiff.web.newContent == expectedNew,
                "stash diff snapshot round-trips metadata, title, and contents for \(expectedTitle)"
            )
            // Replace tab with restored content and verify openStashDiff deduplicates against it.
            let targetTab = expectedUntracked ? project.tabs[1] : project.tabs[0]
            targetTab.layout = .pane(Pane(content: restored))
            let tabCountBefore = project.tabs.count
            project.openStashDiff(
                repoRoot: repo.path,
                path: restoredDiff.path,
                stashOID: loaded.oid,
                stashReference: loaded.reference,
                parentOID: expectedUntracked ? nil : loaded.parentOID,
                status: expectedUntracked ? untrackedFile.status : trackedFile.status,
                untracked: expectedUntracked,
                origPath: nil
            )
            check(
                project.tabs.count == tabCountBefore && project.selectedTabID == targetTab.id,
                "openStashDiff deduplicates against restored tab for \(expectedTitle)"
            )
        }

        // Legacy commitDiff snapshots without untracked or stashReference must decode cleanly.
        let legacyJSON = """
            {"commitDiff":{"repoRoot":"\(repo.path)","path":"tracked.txt","commitHash":"\(loaded.oid)","parentHash":"\(loaded.parentOID ?? "")","status":"M","origPath":null}}
            """.data(using: .utf8)!
        let legacyDecoded = try! decoder.decode(SessionSnapshot.ProjectSnapshot.PaneContentSnapshot.self, from: legacyJSON)
        guard
            case .commitDiff(_, _, _, _, _, _, let legacyUntracked, let legacyStashRef) = legacyDecoded
        else {
            check(false, "legacy commitDiff snapshot failed to decode")
            return
        }
        check(
            legacyUntracked == nil && legacyStashRef == nil,
            "legacy commitDiff snapshot decodes missing optional stash fields as nil"
        )
        let legacyContent = project.makeContent(from: legacyDecoded, launchSettings: TerminalLaunchSettings())
        guard case .diff(let legacyDiff) = legacyContent else {
            check(false, "legacy commitDiff snapshot produced non-diff content")
            return
        }
        check(
            !legacyDiff.untracked && legacyDiff.stashReference == nil,
            "legacy commitDiff restores with untracked=false and stashReference=nil"
        )
    }

    static func main() {
        setbuf(stdout, nil)
        NSApplication.shared.setActivationPolicy(.prohibited)
        AppSettings.shared.showPullRequestStatus = false
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        testParsingAndSpecialCharacters(root)
        testCreationFilesAndDiffs(root)
        testSnapshotRestoreAndDeduplication(root)
        testTargetedOperationsAndStaleOIDRejection(root)
        testLoadStashFilesCancellationAndGenerationGuard(root)
        testAppKitPanelUIAndDialogs(root)
        print("Git stash management: \(checks) passed, 0 failed")
    }
}
