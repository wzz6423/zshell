import AppKit
import Foundation
@testable import zshell

@main
struct GitPullRequestCreationTests {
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

    @discardableResult
    static func mustGit(_ args: [String], in repo: URL) -> String {
        let result = GitCommandRunner.runData(args, in: repo.path)
        precondition(result.status == 0, "git \(args.joined(separator: " ")) failed: \(result.stderr)")
        return String(decoding: result.stdout, as: UTF8.self)
    }

    static func writeText(_ text: String, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url, options: .atomic)
    }

    private final class SendableBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Value
        init(_ value: Value) { self.value = value }
        func get() -> Value { lock.withLock { value } }
        func update(_ mutate: (inout Value) -> Void) { lock.withLock { mutate(&value) } }
    }

    static func initRepoWithBareRemote(at root: URL, name: String, branch: String = "main") throws -> (repo: URL, bare: URL) {
        let bare = root.appendingPathComponent("\(name).git")
        let repo = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        mustGit(["init", "--bare", "-b", branch], in: bare)
        mustGit(["init", "-b", branch], in: repo)
        mustGit(["config", "user.name", "Test User"], in: repo)
        mustGit(["config", "user.email", "test@example.com"], in: repo)
        mustGit(["remote", "add", "origin", "https://github.com/example/\(name).git"], in: repo)
        // Route pushes to the disposable bare repo while keeping a GitHub fetch URL
        // so ProjectPullRequestContext resolves example/<name> authentically.
        mustGit(["remote", "set-url", "--push", "origin", bare.path], in: repo)
        try writeText("base\n", to: repo.appendingPathComponent("README.md"))
        mustGit(["add", "README.md"], in: repo)
        mustGit(["commit", "-m", "initial commit"], in: repo)
        mustGit(["push", "-u", "origin", branch], in: repo)
        mustGit(["symbolic-ref", "HEAD", "refs/heads/\(branch)"], in: bare)
        mustGit(["remote", "set-head", "origin", branch], in: repo)
        return (repo, bare)
    }

    static func makeFakeGH(at root: URL, name: String, script: String) throws -> URL {
        let binDir = root.appendingPathComponent("bin-\(name)")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let gh = binDir.appendingPathComponent("gh")
        try writeText("#!/bin/sh\n" + script + "\n", to: gh)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gh.path)
        return binDir
    }

    static func testEnv(binDir: URL?) -> [String: String] {
        var env: [String: String] = [
            "PATH": (binDir.map { "\($0.path):" } ?? "") + "/usr/bin:/bin",
            "GH_REPO": "wrong/override",
            "ZSHELL_CLI_TOKEN": "secret",
        ]
        if let proxy = GitProxy.address {
            env["HTTPS_PROXY"] = proxy
        }
        return GitProxy.processEnvironment(inheriting: env)
    }

    @MainActor static func testCommandMetadata() {
        check(AppCommand.gitCreatePullRequest.rawValue == "git-create-pull-request", "command raw value matches spec")
        check(AppCommand.gitCreatePullRequest.category == .git, "command belongs to .git category")
        check(AppCommand.gitCreatePullRequest.defaultShortcut == nil, "command ships with nil default shortcut")
        check(
            !AppCommand.gitCreatePullRequest.title.hasSuffix("…") && !AppCommand.gitCreatePullRequest.title.hasSuffix("..."),
            "command title has no ellipsis"
        )
        check(GitPanelNSView.commands.contains(.gitCreatePullRequest), "command registered in GitPanelNSView.commands")
    }

    @MainActor static func testDraftPreparationSingleAndMultiCommit(root: URL) throws {
        let (repo, _) = try initRepoWithBareRemote(at: root, name: "draft-repo")
        let bin = try makeFakeGH(at: root, name: "auth-ok", script: "exit 0")

        // Single commit branch with body and uncommitted change.
        mustGit(["checkout", "-b", "feat/single-commit"], in: repo)
        try writeText("one\n", to: repo.appendingPathComponent("one.txt"))
        mustGit(["add", "one.txt"], in: repo)
        mustGit(["commit", "-m", "Add single feature", "-m", "Detailed commit body\nwith newline."], in: repo)
        try writeText("dirty\n", to: repo.appendingPathComponent("dirty.txt"))

        let singleResult = GitPullRequestCreation.prepare(
            in: repo.path,
            environment: testEnv(binDir: bin),
            locate: { env in ProcessRunner.resolveExecutable("gh", environment: env) }
        )
        guard case .success(let single) = singleResult else {
            check(false, "prepare succeeds for single-commit branch: \(singleResult)")
            return
        }
        check(single.baseBranch == "main", "base branch detected from origin/HEAD")
        check(single.title == "Add single feature", "single commit uses commit subject as title")
        check(single.body == "Detailed commit body\nwith newline.", "single commit uses commit body")
        check(single.commits.count == 1, "single commit detected")
        check(!single.hasUpstream, "new branch has no upstream")
        check(single.needsPush, "branch without upstream needs push")
        check(single.hasUncommittedChanges && single.uncommittedChangeCount == 1, "uncommitted file detected")
        check(single.cliStatus == .ready, "authenticated gh reports ready")
        check(single.targetRepository.nameWithOwner == "example/draft-repo", "target repository resolved")
        check(single.headRemote == "origin", "head remote resolved as origin")

        // Multi-commit branch.
        try writeText("two\n", to: repo.appendingPathComponent("two.txt"))
        mustGit(["add", "two.txt"], in: repo)
        mustGit(["commit", "-m", "Add second part"], in: repo)

        let multiResult = GitPullRequestCreation.prepare(
            in: repo.path,
            environment: testEnv(binDir: bin),
            locate: { env in ProcessRunner.resolveExecutable("gh", environment: env) }
        )
        guard case .success(let multi) = multiResult else {
            check(false, "prepare succeeds for multi-commit branch: \(multiResult)")
            return
        }
        check(multi.title == "Single commit", "multi-commit branch humanizes branch name: \(multi.title)")
        check(multi.commits.count == 2, "two commits ahead detected")
        check(multi.body == "- Add single feature\n- Add second part", "multi-commit body lists commits oldest-first: \(multi.body)")
    }

    @MainActor static func testGuards(root: URL) throws {
        let (repo, _) = try initRepoWithBareRemote(at: root, name: "guards-repo")
        let bin = try makeFakeGH(at: root, name: "guards-ok", script: "exit 0")

        // Remote repository guard.
        if case .failure(.remoteRepository) = GitPullRequestCreation.prepare(
            in: repo.path, isRemote: true, environment: testEnv(binDir: bin))
        {
            check(true, "remote repo rejected")
        } else {
            check(false, "remote repo must return .remoteRepository")
        }

        // Disabled command guard.
        if case .failure(.commandDisabled) = GitPullRequestCreation.prepare(
            in: repo.path, commandEnabled: false, environment: testEnv(binDir: bin)
        ) {
            check(true, "disabled command rejected")
        } else {
            check(false, "disabled command must return .commandDisabled")
        }

        // Detached HEAD guard.
        mustGit(["checkout", "--detach", "HEAD"], in: repo)
        if case .failure(.detachedHEAD) = GitPullRequestCreation.prepare(in: repo.path, environment: testEnv(binDir: bin)) {
            check(true, "detached HEAD rejected")
        } else {
            check(false, "detached HEAD must return .detachedHEAD")
        }

        // Same branch guard (head == base in same repo).
        mustGit(["checkout", "main"], in: repo)
        guard case .success(let mainDraft) = GitPullRequestCreation.prepare(in: repo.path, environment: testEnv(binDir: bin)) else {
            check(false, "prepare succeeds on main to inspect validation")
            return
        }
        let sameBranchReq = GitPullRequestCreationRequest(
            context: mainDraft.context,
            targetRepository: mainDraft.targetRepository,
            headRemote: mainDraft.headRemote,
            baseBranch: "main",
            title: "Invalid PR",
            body: "",
            isDraft: false,
            pushBranch: false,
            needsPush: false,
            isRemote: false,
            commandEnabled: true
        )
        if case .sameBranch("main") = GitPullRequestCreation.validate(sameBranchReq) {
            check(true, "head == base rejected in same repo")
        } else {
            check(false, "head == base must return .sameBranch")
        }

        // Title and body bounds + control chars.
        let longTitle = String(repeating: "a", count: 257)
        check(!GitPullRequestCreation.isValidTitle(""), "empty title rejected")
        check(!GitPullRequestCreation.isValidTitle("   "), "whitespace title rejected")
        check(!GitPullRequestCreation.isValidTitle("bad\ntitle"), "newline in title rejected")
        check(!GitPullRequestCreation.isValidTitle(longTitle), "oversized title rejected")
        check(GitPullRequestCreation.isValidTitle(String(repeating: "a", count: 256)), "256-char title allowed")
        check(!GitPullRequestCreation.isValidBody("hello\0world"), "NUL in body rejected")
        check(!GitPullRequestCreation.isValidBody(String(repeating: "x", count: 65_537)), "oversized body rejected")
        check(GitPullRequestCreation.isValidBody(String(repeating: "x", count: 65_536)), "64KB body allowed")

        // Missing gh CLI.
        let missing = GitPullRequestCreation.prepare(
            in: repo.path,
            environment: testEnv(binDir: nil),
            locate: { _ in nil }
        )
        if case .success(let draft) = missing {
            check(draft.cliStatus == .missingCLI, "prepare reports missing gh CLI")
        } else {
            check(false, "prepare should return draft with missingCLI status")
        }

        // Unauthenticated gh CLI — execute refuses to push!
        let featureRepo = try initRepoWithBareRemote(at: root, name: "unauth-repo")
        mustGit(["checkout", "-b", "feat/unauth"], in: featureRepo.repo)
        try writeText("x\n", to: featureRepo.repo.appendingPathComponent("x.txt"))
        mustGit(["add", "x.txt"], in: featureRepo.repo)
        mustGit(["commit", "-m", "unauth change"], in: featureRepo.repo)
        let unauthBin = try makeFakeGH(at: root, name: "unauth", script: "exit 1")
        guard
            case .success(let unauthDraft) = GitPullRequestCreation.prepare(
                in: featureRepo.repo.path,
                environment: testEnv(binDir: unauthBin),
                locate: { env in ProcessRunner.resolveExecutable("gh", environment: env) }
            )
        else {
            check(false, "prepare succeeds with unauthenticated gh")
            return
        }
        check(unauthDraft.cliStatus == .notSignedIn, "unauthenticated gh reports .notSignedIn")
        let unauthExec = GitPullRequestCreation.execute(
            GitPullRequestCreationRequest(
                context: unauthDraft.context,
                targetRepository: unauthDraft.targetRepository,
                headRemote: unauthDraft.headRemote,
                baseBranch: "main",
                title: "Should not push",
                body: "",
                isDraft: false,
                pushBranch: true,
                needsPush: true,
                isRemote: false,
                commandEnabled: true
            ),
            environment: testEnv(binDir: unauthBin),
            locate: { env in ProcessRunner.resolveExecutable("gh", environment: env) }
        )
        if case .failure(.notSignedIn) = unauthExec {
            check(true, "execute returns .notSignedIn before pushing")
        } else {
            check(false, "execute should return .notSignedIn, got \(unauthExec)")
        }
        let remoteBranches = mustGit(["branch", "--list"], in: featureRepo.bare)
        check(!remoteBranches.contains("feat/unauth"), "unauthenticated execute did not push branch")

        // Non-GitHub remote rejected.
        let nonGH = root.appendingPathComponent("non-gh")
        try FileManager.default.createDirectory(at: nonGH, withIntermediateDirectories: true)
        mustGit(["init", "-b", "main"], in: nonGH)
        mustGit(["config", "user.name", "Test"], in: nonGH)
        mustGit(["config", "user.email", "test@example.com"], in: nonGH)
        mustGit(["remote", "add", "origin", "https://gitlab.example.com/team/repo.git"], in: nonGH)
        if case .failure(.missingRemote) = GitPullRequestCreation.prepare(in: nonGH.path, environment: testEnv(binDir: bin)) {
            check(true, "non-GitHub remote rejected")
        } else {
            check(false, "non-GitHub remote must return .missingRemote")
        }

        // URL parser rejects bogus hosts/repos.
        let targetRepo = GitHubRepository("example/guards-repo")!
        check(
            GitPullRequestCreation.parsePullRequestURL(
                from: "https://github.com/example/guards-repo/pull/42\n", repository: targetRepo)?.number == 42,
            "valid PR URL parsed"
        )
        check(
            GitPullRequestCreation.parsePullRequestURL(
                from: "https://github.com/other/repo/pull/42\n", repository: targetRepo) == nil,
            "wrong repo PR URL rejected"
        )
        check(
            GitPullRequestCreation.parsePullRequestURL(
                from: "https://github.com.evil.test/example/guards-repo/pull/42\n", repository: targetRepo) == nil,
            "spoofed host PR URL rejected"
        )
    }

    @MainActor static func testPushAndCreateHappyPathAndSpecialChars(root: URL) throws {
        let (repo, bare) = try initRepoWithBareRemote(at: root, name: "happy-repo")
        mustGit(["checkout", "-b", "feat/safe-body"], in: repo)
        try writeText("hello\n", to: repo.appendingPathComponent("hello.txt"))
        mustGit(["add", "hello.txt"], in: repo)
        mustGit(["commit", "-m", "Add safe PR body"], in: repo)
        // Leave an uncommitted file to confirm we never commit or stash it.
        let dirtyURL = repo.appendingPathComponent("notes.tmp")
        try writeText("keep me untouched\n", to: dirtyURL)

        let argsLog = root.appendingPathComponent("gh-args.log")
        let bodyLog = root.appendingPathComponent("gh-body.log")
        let envLog = root.appendingPathComponent("gh-env.log")
        let script = """
            if [ "$1" = "auth" ]; then
              exit 0
            fi
            printf '%s\\n' "$@" > "\(argsLog.path)"
            cat > "\(bodyLog.path)"
            printf 'GH_REPO=%s\\nGH_HOST=%s\\nHTTPS_PROXY=%s\\n' "${GH_REPO:-unset}" "${GH_HOST:-unset}" "${HTTPS_PROXY:-unset}" > "\(envLog.path)"
            printf 'https://github.com/example/happy-repo/pull/77\\n'
            """
        let bin = try makeFakeGH(at: root, name: "happy", script: script)
        GitProxy.update(enabled: true, address: "http://127.0.0.1:7897")
        defer { GitProxy.update(enabled: false, address: GitProxy.defaultAddress) }

        guard
            case .success(let draft) = GitPullRequestCreation.prepare(
                in: repo.path,
                environment: testEnv(binDir: bin),
                locate: { env in ProcessRunner.resolveExecutable("gh", environment: env) }
            )
        else {
            check(false, "prepare succeeds on happy-repo")
            return
        }

        let trickyTitle = #"Add "quotes" & $(whoami) `tick`"#
        let trickyBody = "## Summary\n- Line with \"quotes\" and 'single'\n- Shell $(rm -rf /) `echo hi`\n- Line 2\n"
        let stepsBox = SendableBox<[GitPullRequestCreationStep]>([])
        let execResult = GitPullRequestCreation.execute(
            GitPullRequestCreationRequest(
                context: draft.context,
                targetRepository: draft.targetRepository,
                headRemote: draft.headRemote,
                baseBranch: "main",
                title: trickyTitle,
                body: trickyBody,
                isDraft: true,
                pushBranch: true,
                needsPush: draft.needsPush,
                isRemote: false,
                commandEnabled: true
            ),
            environment: testEnv(binDir: bin),
            locate: { env in ProcessRunner.resolveExecutable("gh", environment: env) },
            onStep: { step in stepsBox.update { $0.append(step) } }
        )
        guard case .success(let created) = execResult else {
            check(false, "execute succeeds on happy-repo: \(execResult)")
            return
        }
        let steps = stepsBox.get()
        check(created.url.absoluteString == "https://github.com/example/happy-repo/pull/77", "returned PR URL matches")
        check(created.number == 77, "returned PR number matches")
        check(created.pushed, "execute reports push occurred")
        check(steps == [.checkingCLI, .pushingBranch, .creatingPullRequest], "steps emitted in order: \(steps)")

        let bareBranches = mustGit(["branch", "--list"], in: bare)
        check(bareBranches.contains("feat/safe-body"), "git push -u pushed branch to bare remote")
        let recordedArgs = try String(contentsOf: argsLog, encoding: .utf8).split(separator: "\n").map(String.init)
        check(recordedArgs.contains("--draft"), "--draft flag passed")
        check(recordedArgs.contains("--body-file") && recordedArgs.contains("-"), "--body-file - passed")
        check(recordedArgs.contains(trickyTitle), "title passed directly without shell interpretation")
        check(recordedArgs.contains("example/happy-repo"), "--repo passed")
        check(recordedArgs.contains("main") && recordedArgs.contains("feat/safe-body"), "--base and --head passed")

        let recordedBody = try String(contentsOf: bodyLog, encoding: .utf8)
        check(recordedBody == trickyBody, "body streamed verbatim over stdin")

        let recordedEnv = try String(contentsOf: envLog, encoding: .utf8)
        check(recordedEnv.contains("GH_REPO=unset"), "GH_REPO stripped from gh env")
        check(recordedEnv.contains("GH_HOST=github.com"), "GH_HOST pinned to github.com")
        check(recordedEnv.contains("HTTPS_PROXY=http://127.0.0.1:7897"), "GitProxy forwarded to gh")

        // Confirm uncommitted file was never committed or stashed.
        let status = mustGit(["status", "--porcelain"], in: repo)
        check(status.contains("notes.tmp"), "uncommitted file left untouched")
        check(try String(contentsOf: dirtyURL, encoding: .utf8) == "keep me untouched\n", "dirty file contents intact")
        check(mustGit(["stash", "list"], in: repo).isEmpty, "no stash created")

        // Failure case never claims success.
        let failBin = try makeFakeGH(
            at: root, name: "fail",
            script: """
                if [ "$1" = "auth" ]; then exit 0; fi
                echo "pull request already exists" >&2
                exit 1
                """
        )
        let failResult = GitPullRequestCreation.execute(
            GitPullRequestCreationRequest(
                context: draft.context,
                targetRepository: draft.targetRepository,
                headRemote: draft.headRemote,
                baseBranch: "main",
                title: "Retry",
                body: trickyBody,
                isDraft: false,
                pushBranch: false,
                needsPush: false,
                isRemote: false,
                commandEnabled: true
            ),
            environment: testEnv(binDir: failBin),
            locate: { env in ProcessRunner.resolveExecutable("gh", environment: env) }
        )
        if case .failure(.createFailed(let detail)) = failResult {
            check(detail.contains("pull request already exists"), "gh failure stderr surfaced")
        } else {
            check(false, "gh failure must return .createFailed, got \(failResult)")
        }

        // Cancelled execution never calls push or gh.
        let cancelResult = GitPullRequestCreation.execute(
            GitPullRequestCreationRequest(
                context: draft.context,
                targetRepository: draft.targetRepository,
                headRemote: draft.headRemote,
                baseBranch: "main",
                title: "Cancelled",
                body: "",
                isDraft: false,
                pushBranch: true,
                needsPush: true,
                isRemote: false,
                commandEnabled: true
            ),
            environment: testEnv(binDir: bin),
            locate: { env in ProcessRunner.resolveExecutable("gh", environment: env) },
            isCancelled: { true }
        )
        if case .failure(.cancelled) = cancelResult {
            check(true, "cancellation returns .cancelled")
        } else {
            check(false, "cancelled execute must return .cancelled, got \(cancelResult)")
        }
    }

    @MainActor static func testAppKitSheetAndLocalization(root: URL) throws {
        let savedLanguage = AppLanguage.saved
        defer { AppLocalization.apply(savedLanguage) }
        AppLocalization.apply(.english)

        let context = ProjectPullRequestContext(
            root: root.path,
            gitDirectory: root.appendingPathComponent(".git").path,
            localBranch: "feat/sheet-test",
            headBranch: "feat/sheet-test",
            headRepository: GitHubRepository("example/sheet-repo")!,
            baseRepository: nil
        )
        let draft = GitPullRequestDraft(
            context: context,
            targetRepository: context.headRepository,
            headRemote: "origin",
            baseBranch: "main",
            availableBaseBranches: ["main", "develop"],
            commits: [
                GitPullRequestDraft.CommitSummary(hash: "abc", subject: "Implement sheet", body: "Body text")
            ],
            title: "Implement sheet",
            body: "Body text",
            hasUpstream: false,
            unpushedCommitCount: 1,
            uncommittedChangeCount: 2,
            cliStatus: .ready
        )

        let host = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 640, height: 540),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        host.identifier = NSUserInterfaceItemIdentifier("main-create-pr-test")
        host.isReleasedWhenClosed = false
        host.orderFront(nil)
        defer { host.close() }

        let capturedRequestBox = SendableBox<GitPullRequestCreationRequest?>(nil)
        var createdCount = 0
        var openedURL: URL?
        let controller = CreatePullRequestSheetController(
            repositoryRoot: root.path,
            prepareHandler: { _, base in
                if let base, base != draft.baseBranch {
                    return .success(
                        GitPullRequestDraft(
                            context: draft.context,
                            targetRepository: draft.targetRepository,
                            headRemote: draft.headRemote,
                            baseBranch: base,
                            availableBaseBranches: draft.availableBaseBranches,
                            commits: draft.commits,
                            title: "Auto title for \(base)",
                            body: "Auto body for \(base)",
                            hasUpstream: draft.hasUpstream,
                            unpushedCommitCount: draft.unpushedCommitCount,
                            uncommittedChangeCount: draft.uncommittedChangeCount,
                            cliStatus: draft.cliStatus
                        ))
                }
                return .success(draft)
            },
            executeHandler: { request, onStep in
                capturedRequestBox.update { $0 = request }
                onStep(.checkingCLI)
                onStep(.creatingPullRequest)
                return .success(
                    GitPullRequestCreationResult(
                        url: URL(string: "https://github.com/example/sheet-repo/pull/99")!,
                        number: 99,
                        pushed: request.pushBranch
                    ))
            },
            openURL: { openedURL = $0 },
            commandEnabled: { true }
        )
        controller.onCreated = { _ in createdCount += 1 }
        controller.present(on: host)

        let sheet = controller.window!
        pump(until: { host.attachedSheet === sheet }, "sheet presented on host window")
        let content = sheet.contentView!
        func findButton(_ title: String) -> NSButton? {
            descendants(content).compactMap { $0 as? NSButton }.first { $0.title == title }
        }
        func findLabel(containing substring: String) -> NSTextField? {
            descendants(content).compactMap { $0 as? NSTextField }.first {
                !$0.isEditable && $0.stringValue.contains(substring)
            }
        }
        pump(
            until: { findLabel(containing: "example/sheet-repo · feat/sheet-test → main") != nil },
            "header renders repo and branch comparison")

        check(findLabel(containing: "2 uncommitted changes") != nil, "uncommitted changes notice displayed")
        let pushCheckbox = findButton("Push branch to origin")!
        check(pushCheckbox.state == .off, "Push branch checkbox defaults to explicit opt-in off")
        let draftCheckbox = findButton("Create as draft")!
        let openCheckbox = findButton("Open in browser after creating")!
        check(openCheckbox.state == .on, "Open in browser defaults to on")
        let titleField = descendants(content).compactMap { $0 as? NSTextField }.first { $0.isEditable }!
        let bodyView = descendants(content).compactMap { $0 as? NSTextView }.first!
        check(titleField.stringValue == "Implement sheet", "draft title populated")
        check(bodyView.string == "Body text", "draft body populated")

        // Editing title protects it when changing base branch.
        titleField.stringValue = "Custom user title"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: titleField))
        let basePopup = descendants(content).compactMap { $0 as? NSPopUpButton }.first!
        basePopup.selectItem(withTitle: "develop")
        NSApp.sendAction(basePopup.action!, to: basePopup.target, from: basePopup)
        pump(
            until: { findLabel(containing: "feat/sheet-test → develop") != nil && bodyView.string == "Auto body for develop" },
            "base branch change refreshes comparison and unedited body"
        )
        check(titleField.stringValue == "Custom user title", "edited title preserved across base switch")

        // Invalid empty title disables Create button.
        let createButton = findButton("Create Pull Request")!
        check(createButton.isEnabled, "create button enabled for valid draft")
        titleField.stringValue = "   "
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: titleField))
        check(!createButton.isEnabled, "create button disabled for blank title")
        titleField.stringValue = "Custom user title"
        controller.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: titleField))
        check(createButton.isEnabled, "create button re-enabled for valid title")

        // Live localization switch (en -> zh-Hans -> en).
        AppLocalization.apply(.simplifiedChinese)
        pump(until: { findButton("创建拉取请求") != nil }, "live localization switches Create Pull Request to zh-Hans")
        check(findButton("创建为草稿") != nil, "Draft checkbox localized to zh-Hans")
        check(findButton("推送分支到 origin") != nil, "Push checkbox localized to zh-Hans")
        check(findLabel(containing: "2 个未提交的更改") != nil, "uncommitted notice localized to zh-Hans")
        AppLocalization.apply(.english)
        pump(until: { findButton("Create Pull Request") != nil }, "live localization restores English")

        // Toggle draft and push, then submit.
        draftCheckbox.state = .on
        NSApp.sendAction(draftCheckbox.action!, to: draftCheckbox.target, from: draftCheckbox)
        check(findButton("Create Draft Pull Request") != nil, "draft mode updates submit button title")
        pushCheckbox.state = .on
        NSApp.sendAction(pushCheckbox.action!, to: pushCheckbox.target, from: pushCheckbox)
        findButton("Create Draft Pull Request")!.performClick(nil)
        pump(until: { createdCount == 1 && host.attachedSheet == nil }, "submit completes, triggers onCreated, closes sheet")
        let capturedRequest = capturedRequestBox.get()
        check(capturedRequest?.baseBranch == "develop", "selected base submitted")
        check(capturedRequest?.title == "Custom user title", "edited title submitted")
        check(capturedRequest?.isDraft == true, "draft flag submitted")
        check(capturedRequest?.pushBranch == true, "push opt-in submitted")
        check(openedURL?.absoluteString == "https://github.com/example/sheet-repo/pull/99", "browser URL opened on success")

        // Failure preserves draft and shows dismissible error.
        let failController = CreatePullRequestSheetController(
            repositoryRoot: root.path,
            prepareHandler: { _, _ in .success(draft) },
            executeHandler: { _, _ in .failure(.createFailed("network error")) },
            openURL: { _ in check(false, "failed creation must never open browser") },
            commandEnabled: { true }
        )
        failController.present(on: host)
        pump(until: { host.attachedSheet === failController.window }, "failure sheet presented")
        let failContent = failController.window!.contentView!
        let failCreate = descendants(failContent).compactMap { $0 as? NSButton }.first { $0.title == "Create Pull Request" }!
        pump(until: { failCreate.isEnabled }, "failure sheet loaded draft")
        let failTitle = descendants(failContent).compactMap { $0 as? NSTextField }.first { $0.isEditable }!
        failTitle.stringValue = "Keep this draft"
        failController.controlTextDidChange(Notification(name: NSControl.textDidChangeNotification, object: failTitle))
        failCreate.performClick(nil)
        pump(
            until: {
                descendants(failContent).compactMap { $0 as? NSTextField }.contains { $0.stringValue.contains("network error") }
            },
            "failure displays inline error banner"
        )
        check(failTitle.stringValue == "Keep this draft", "failure preserves user draft")
        check(host.attachedSheet === failController.window, "failure leaves sheet open")
        failController.cancelAndDismiss()
        pump(until: { host.attachedSheet == nil }, "cancel dismisses sheet cleanly")
    }

    @MainActor static func testPRBarCreateActionAndNarrowLayout() {
        let savedLanguage = AppLanguage.saved
        defer { AppLocalization.apply(savedLanguage) }
        AppLocalization.apply(.english)

        let bar = GitPullRequestBarView(frame: NSRect(x: 0, y: 0, width: 260, height: 23))
        var created = 0
        bar.onCreatePullRequest = { created += 1 }
        bar.update(directory: "/tmp/fixture", fontScale: 1)
        // Drive the bar's internal state? The real model probes /tmp/fixture (not a repo -> .hidden).
        // Verify initial narrow-safe layout and menu item registration without mutating private state.
        let hasCreateMenuItem =
            bar.menu?.items.contains {
                ($0.representedObject as? AppCommand) == .gitCreatePullRequest
            } == true
        check(hasCreateMenuItem, "PR bar context menu includes Create Pull Request")
        check(bar.createButton.accessibilityRole() == .button, "PR bar create button exposes button role")
        bar.frame = NSRect(x: 0, y: 0, width: 162, height: 23)
        bar.layoutSubtreeIfNeeded()
        check(bar.createButton.frame.maxX <= bar.bounds.width, "PR bar create button stays within narrow sidebar bounds")
        check(created == 0, "create callback does not fire without user action")
    }

    @MainActor static func main() throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        testCommandMetadata()
        try testDraftPreparationSingleAndMultiCommit(root: root)
        try testGuards(root: root)
        try testPushAndCreateHappyPathAndSpecialChars(root: root)
        try testAppKitSheetAndLocalization(root: root)
        testPRBarCreateActionAndNarrowLayout()
        print("Git pull request creation tests: \(checks - failures) passed, \(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
