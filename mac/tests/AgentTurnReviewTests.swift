import Foundation
import Darwin

@main
struct AgentTurnReviewTests {
    @MainActor
    static func main() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("zshell-turn-review-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let repository = temporary.appendingPathComponent("repository")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
        let root = repository.path
        func git(_ arguments: [String]) throws -> Data {
            try AgentReviewGit.command(arguments, in: root)
        }
        func write(_ path: String, _ value: String) throws {
            try Data(value.utf8).write(to: repository.appendingPathComponent(path))
        }
        func read(_ path: String) throws -> Data {
            try Data(contentsOf: repository.appendingPathComponent(path))
        }
        func check(_ value: Bool, _ message: String = "") { precondition(value, message) }
        func expectFailure(_ body: () throws -> Void) throws {
            do { try body() } catch { return }
            fatalError("An unsafe operation was accepted")
        }
        _ = try git(["init", "-q", "-b", "main"])
        _ = try git(["config", "user.name", "Review Tests"])
        _ = try git(["config", "user.email", "review@example.invalid"])
        let original = (1 ... 80).map { "line \($0)\n" }.joined()
        try write("tracked.txt", original)
        try write("deleted.txt", "restore this\n")
        try write("no-newline.txt", "old")
        try write("crlf.txt", "old\r\nother\r\n")
        try write(".gitignore", "ignored.txt\n")
        try Data([0, 1, 2]).write(to: repository.appendingPathComponent("binary.bin"))
        _ = try git(["add", "."])
        _ = try git(["commit", "-qm", "fixture"])
        let staged = original.replacingOccurrences(of: "line 4\n", with: "user staged\n")
        try write("tracked.txt", staged)
        _ = try git(["add", "tracked.txt"])
        let baselineText = staged.replacingOccurrences(of: "line 5\n", with: "user unstaged\n")
        try write("tracked.txt", baselineText)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o640], ofItemAtPath: repository.appendingPathComponent("tracked.txt").path)
        let attribute = Data("preserve review metadata".utf8)
        precondition(
            attribute.withUnsafeBytes {
                setxattr(
                    repository.appendingPathComponent("tracked.txt").path, "com.zshell.review-test", $0.baseAddress, attribute.count, 0, 0)
            } == 0)
        try write("existing untracked.txt", "user draft\n")
        try write("ignored.txt", "must stay ignored\n")
        let index = try read(".git/index")
        let before = try AgentReviewGit.capture(in: root)
        check(try read(".git/index") == index)
        let changedText = baselineText.replacingOccurrences(of: "line 20\n", with: "agent first\n")
            .replacingOccurrences(of: "line 60\n", with: "agent second\n")
        try write("tracked.txt", changedText)
        try write("new\n路径.txt", "new content\n")
        try write("existing untracked.txt", "user draft\nagent added\n")
        try write("no-newline.txt", "new")
        try write("crlf.txt", "new\r\nother\r\n")
        try FileManager.default.removeItem(at: repository.appendingPathComponent("deleted.txt"))
        try Data([0, 3, 4]).write(to: repository.appendingPathComponent("binary.bin"))
        try Data(repeating: 65, count: AgentReviewGit.maxFileBytes + 1)
            .write(to: repository.appendingPathComponent("large.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: repository.appendingPathComponent("link.txt").path, withDestinationPath: "/etc/hosts")
        let after = try AgentReviewGit.capture(in: root)
        check(try read(".git/index") == index)
        let files = try AgentReviewGit.files(from: before, to: after)
        precondition(!files.contains { $0.path == "ignored.txt" })
        precondition(files.first { $0.path == "large.txt" }?.excluded == true)
        precondition(files.first { $0.path == "link.txt" }?.excluded == true)
        let file = files.first { $0.path == "tracked.txt" }!
        let contents = try AgentReviewGit.contents(for: file, before: before, after: after)
        precondition(contents.before == Data(baselineText.utf8))
        precondition(contents.hunks.count == 2)
        let first = contents.hunks[0]
        let second = contents.hunks[1]
        _ = try git(["add", "tracked.txt"])
        let changedIndex = try read(".git/index")
        try expectFailure {
            try AgentReviewGit.revert(file: file, contents: contents, hunk: first, revertedIDs: [], before: before, after: after)
        }
        check(try read("tracked.txt") == Data(changedText.utf8))
        check(try read(".git/index") == changedIndex)
        try index.write(to: repository.appendingPathComponent(".git/index"))
        try AgentReviewGit.revert(file: file, contents: contents, hunk: first, revertedIDs: [], before: before, after: after)
        let partial = try read("tracked.txt")
        precondition(String(decoding: partial, as: UTF8.self).contains("agent second"))
        precondition(!String(decoding: partial, as: UTF8.self).contains("agent first"))
        try write("tracked.txt", String(decoding: partial, as: UTF8.self) + "later user edit\n")
        let later = try read("tracked.txt")
        try expectFailure {
            try AgentReviewGit.revert(file: file, contents: contents, hunk: second, revertedIDs: [first.id], before: before, after: after)
        }
        check(try read("tracked.txt") == later)
        try partial.write(to: repository.appendingPathComponent("tracked.txt"))
        try AgentReviewGit.revert(file: file, contents: contents, hunk: second, revertedIDs: [first.id], before: before, after: after)
        check(try read("tracked.txt") == Data(baselineText.utf8))
        check(try AgentReviewGit.readFile(root: root, path: "tracked.txt")?.permissions == 0o640)
        var savedAttribute = Data(count: attribute.count)
        let attributeCount = savedAttribute.withUnsafeMutableBytes {
            getxattr(repository.appendingPathComponent("tracked.txt").path, "com.zshell.review-test", $0.baseAddress, attribute.count, 0, 0)
        }
        precondition(attributeCount == attribute.count && savedAttribute == attribute)
        check(try read(".git/index") == index)

        for path in ["new\n路径.txt", "deleted.txt", "no-newline.txt", "crlf.txt", "existing untracked.txt"] {
            let entry = files.first { $0.path == path }!
            let data = try AgentReviewGit.contents(for: entry, before: before, after: after)
            precondition(data.hunks.count == 1, path)
            try AgentReviewGit.revert(file: entry, contents: data, hunk: data.hunks[0], revertedIDs: [], before: before, after: after)
            check(try AgentReviewGit.readFile(root: root, path: path)?.data == data.before, path)
        }
        let binary = files.first { $0.path == "binary.bin" }!
        let binaryContents = try AgentReviewGit.contents(for: binary, before: before, after: after)
        precondition(binaryContents.hunks.isEmpty)
        try expectFailure {
            try AgentReviewGit.revert(file: binary, contents: binaryContents, hunk: first, revertedIDs: [], before: before, after: after)
        }
        try expectFailure { _ = try AgentReviewGit.readFile(root: root, path: "../outside") }

        _ = try git(["switch", "-qc", "feature"])
        try write("committed.txt", "branch commit\n")
        _ = try git(["add", "committed.txt"])
        _ = try git(["commit", "-qm", "branch"])
        let branchSnapshot = try AgentReviewGit.capture(in: root)
        let uncommittedBase = try AgentReviewGit.comparisonBase(in: root, branch: false)
        let branchBase = try AgentReviewGit.comparisonBase(in: root, branch: true, reference: "refs/heads/main")
        let uncommittedFiles = try AgentReviewGit.files(from: uncommittedBase, to: branchSnapshot)
        let branchFiles = try AgentReviewGit.files(from: branchBase, to: branchSnapshot)
        precondition(!uncommittedFiles.contains { $0.path == "committed.txt" })
        precondition(branchFiles.contains { $0.path == "committed.txt" })
        precondition(branchFiles.contains { $0.path == "existing untracked.txt" })
        try expectFailure {
            try AgentReviewGit.revert(file: file, contents: contents, hunk: first, revertedIDs: [], before: before, after: after)
        }

        let store = AgentTurnReviewStore.shared
        try FileManager.default.removeItem(at: repository.appendingPathComponent("large.txt"))
        try FileManager.default.removeItem(at: repository.appendingPathComponent("link.txt"))
        try await checkTurnHistory(repository: repository, original: original)
        let firstSession = UUID()
        let firstID = await store.begin(sessionID: firstSession, alias: "first", directory: root)
        precondition(firstID != nil && store.isActiveTurn(firstID!, for: firstSession))
        try write("tracked.txt", baselineText.replacingOccurrences(of: "line 20\n", with: "store change\n"))
        await store.finish(sessionID: firstSession)
        precondition(!store.isActiveTurn(firstID!, for: firstSession))
        var turn = store.records(in: root).first { $0.sessionID == firstSession }!
        precondition(!turn.isActive && turn.before != nil && turn.after != nil)
        let storeFile = try AgentReviewGit.files(from: turn.before!, to: turn.after!).first { $0.path == "tracked.txt" }!
        let storeContents = try AgentReviewGit.contents(for: storeFile, before: turn.before!, after: turn.after!)
        let storeHunk = storeContents.hunks[0]
        let indexBeforeKeep = try read(".git/index")
        let beforeKeep = try read("tracked.txt")
        try store.keep(turn: turn, file: storeFile, hunk: storeHunk)
        check(try read("tracked.txt") == beforeKeep)
        check(try read(".git/index") == indexBeforeKeep)
        let secondSession = UUID()
        await store.begin(sessionID: secondSession, alias: "second", directory: root)
        do {
            try await store.revert(turn: turn, file: storeFile, contents: storeContents, hunk: storeHunk)
            fatalError("An active agent did not block revert")
        } catch AgentReviewError.active {}
        await store.finish(sessionID: secondSession)
        store.activeAgentCheck = { _ in true }
        do {
            try await store.revert(turn: turn, file: storeFile, contents: storeContents, hunk: storeHunk)
            fatalError("An agent without a review record did not block revert")
        } catch AgentReviewError.active {}
        store.activeAgentCheck = nil
        try await store.revert(turn: turn, file: storeFile, contents: storeContents, hunk: storeHunk)
        turn = store.records(in: root).first { $0.sessionID == firstSession }!
        precondition(turn.reverted.contains(AgentTurnReviewStore.decisionKey(file: storeFile, hunk: storeHunk)))
        check(try read(".git/index") == indexBeforeKeep)

        await store.begin(sessionID: firstSession, alias: "first", directory: root)
        await store.begin(sessionID: secondSession, alias: "second", directory: root)
        try write("tracked.txt", baselineText + "concurrent\n")
        await store.finish(sessionID: secondSession)
        await store.finish(sessionID: firstSession)
        turn = store.records(in: root).first { $0.sessionID == secondSession }!
        precondition(turn.overlapped)
        let concurrentFile = try AgentReviewGit.files(from: turn.before!, to: turn.after!).first { $0.path == "tracked.txt" }!
        let concurrentContents = try AgentReviewGit.contents(for: concurrentFile, before: turn.before!, after: turn.after!)
        do {
            try await store.revert(turn: turn, file: concurrentFile, contents: concurrentContents, hunk: concurrentContents.hunks[0])
            fatalError("An overlapping turn allowed revert")
        } catch AgentReviewError.overlapping {}

        await store.begin(sessionID: firstSession, alias: "first", directory: root)
        let pending = Task { await store.begin(sessionID: secondSession, alias: "second", directory: root) }
        while store.records(in: root).first?.sessionID != secondSession { await Task.yield() }
        store.abort(sessionID: secondSession)
        _ = await pending.value
        await store.finish(sessionID: firstSession)
        precondition(store.records(in: root).first(where: { $0.sessionID == firstSession })?.overlapped == true)
        let guardedFirst = await store.begin(sessionID: firstSession, alias: "first", directory: root, event: .guardedPrompt)
        precondition(guardedFirst != nil && store.isActiveTurn(guardedFirst!, for: firstSession))
        let guardedSecond = await store.begin(sessionID: firstSession, alias: "first", directory: root, event: .guardedPrompt)
        precondition(guardedSecond != nil && guardedSecond != guardedFirst)
        store.abort(sessionID: firstSession, turnID: guardedFirst!)
        precondition(store.isActiveTurn(guardedSecond!, for: firstSession))
        store.abort(sessionID: firstSession, turnID: guardedSecond!)
        turn = store.records(in: root).first { $0.sessionID == firstSession }!
        precondition(!turn.isActive && turn.failure != nil)

        let folder = repository.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try write("folder/file.txt", "before\n")
        let safeBefore = try AgentReviewGit.capture(in: root)
        try write("folder/file.txt", "after\n")
        let safeAfter = try AgentReviewGit.capture(in: root)
        let safeFile = try AgentReviewGit.files(from: safeBefore, to: safeAfter).first { $0.path == "folder/file.txt" }!
        let safeContents = try AgentReviewGit.contents(for: safeFile, before: safeBefore, after: safeAfter)
        let outside = temporary.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        try Data("outside must stay\n".utf8).write(to: outside.appendingPathComponent("file.txt"))
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
        try expectFailure {
            try AgentReviewGit.revert(
                file: safeFile, contents: safeContents, hunk: safeContents.hunks[0], revertedIDs: [], before: safeBefore, after: safeAfter)
        }
        check(try Data(contentsOf: outside.appendingPathComponent("file.txt")) == Data("outside must stay\n".utf8))

        let unborn = temporary.appendingPathComponent("unborn")
        try FileManager.default.createDirectory(at: unborn, withIntermediateDirectories: false)
        _ = try AgentReviewGit.command(["init", "-q"], in: unborn.path)
        let empty = try AgentReviewGit.capture(in: unborn.path)
        try Data("new unborn\n".utf8).write(to: unborn.appendingPathComponent("new.txt"))
        let populated = try AgentReviewGit.capture(in: unborn.path)
        let unbornFile = try AgentReviewGit.files(from: empty, to: populated)[0]
        let unbornContents = try AgentReviewGit.contents(for: unbornFile, before: empty, after: populated)
        try AgentReviewGit.revert(
            file: unbornFile, contents: unbornContents, hunk: unbornContents.hunks[0], revertedIDs: [], before: empty, after: populated)
        precondition(!FileManager.default.fileExists(atPath: unborn.appendingPathComponent("new.txt").path))
        precondition(!FileManager.default.fileExists(atPath: unborn.appendingPathComponent(".git/index").path))
        for index in 0 ... AgentReviewGit.maxPaths {
            try Data().write(to: unborn.appendingPathComponent("path-\(index)"))
        }
        try expectFailure { _ = try AgentReviewGit.capture(in: unborn.path) }
        precondition(!FileManager.default.fileExists(atPath: unborn.appendingPathComponent(".git/index").path))
        // Verify EOF newline, bare CR, leading combining mark, and deadline regressions.
        try checkReviewRegressions(parent: temporary)
        print(
            "Agent turn review: snapshot/index isolation, temporal scopes, hunk reversal, CRLF/EOF, bare CR, combining marks, deadlines, untracked/deleted/binary/oversize/symlink, stale HEAD/content, Keep, active and concurrent turn guards passed"
        )
    }

    @MainActor
    static func checkReviewRegressions(parent: URL) throws {
        let repository = parent.appendingPathComponent("regressions")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: repository) }
        let root = repository.resolvingSymlinksInPath().path
        _ = try AgentReviewGit.command(["init", "-q", "-b", "main"], in: root)
        _ = try AgentReviewGit.command(["config", "user.name", "Review Tests"], in: root)
        _ = try AgentReviewGit.command(["config", "user.email", "review@example.invalid"], in: root)
        func write(_ path: String, _ value: String) throws {
            try Data(value.utf8).write(to: repository.appendingPathComponent(path))
        }
        func read(_ path: String) throws -> Data {
            try Data(contentsOf: repository.appendingPathComponent(path))
        }
        func checkContents(_ path: String, _ expected: String) throws {
            let actual = try read(path)
            precondition(actual == Data(expected.utf8), path)
        }

        // Turn 1 adds an EOF newline; Turn 2 appends a line. Reverting Turn 1
        // must throw conflict instead of fusing Turn 1 and Turn 2 onto one line.
        try write("eof-newline.txt", "first")
        let eofBefore = try AgentReviewGit.capture(in: root)
        try write("eof-newline.txt", "first\n")
        let eofAfter = try AgentReviewGit.capture(in: root)
        try write("eof-newline.txt", "first\nsecond\n")
        do {
            try AgentReviewGit.revertTurn(before: eofBefore, after: eofAfter, reverted: [])
            fatalError("Reverting an added EOF newline fused subsequent lines")
        } catch AgentReviewError.conflict {}
        try checkContents("eof-newline.txt", "first\nsecond\n")

        // Files ending with bare CR without LF must parse and revert cleanly in
        // both single-hunk and full-turn modes.
        try write("bare-cr.txt", "old\r")
        let crBefore = try AgentReviewGit.capture(in: root)
        try write("bare-cr.txt", "new\r")
        let crAfter = try AgentReviewGit.capture(in: root)
        let crFile = try AgentReviewGit.files(from: crBefore, to: crAfter).first { $0.path == "bare-cr.txt" }!
        let crContents = try AgentReviewGit.contents(for: crFile, before: crBefore, after: crAfter)
        precondition(crContents.hunks.count == 1)
        try AgentReviewGit.revert(
            file: crFile, contents: crContents, hunk: crContents.hunks[0],
            revertedIDs: [], before: crBefore, after: crAfter
        )
        try checkContents("bare-cr.txt", "old\r")
        try write("bare-cr.txt", "new\r")
        try AgentReviewGit.revertTurn(before: crBefore, after: crAfter, reverted: [])
        try checkContents("bare-cr.txt", "old\r")

        // Lines beginning with a combining mark must not merge with the diff prefix.
        try write("combining.txt", "\u{0301}before\n")
        let combBefore = try AgentReviewGit.capture(in: root)
        try write("combining.txt", "\u{0301}after\n")
        let combAfter = try AgentReviewGit.capture(in: root)
        let combFile = try AgentReviewGit.files(from: combBefore, to: combAfter).first { $0.path == "combining.txt" }!
        let combContents = try AgentReviewGit.contents(for: combFile, before: combBefore, after: combAfter)
        precondition(combContents.hunks.count == 1)
        try AgentReviewGit.revert(
            file: combFile, contents: combContents, hunk: combContents.hunks[0],
            revertedIDs: [], before: combBefore, after: combAfter
        )
        try checkContents("combining.txt", "\u{0301}before\n")
        try write("combining.txt", "\u{0301}after\n")
        try AgentReviewGit.revertTurn(before: combBefore, after: combAfter, reverted: [])
        try checkContents("combining.txt", "\u{0301}before\n")

        // Expired and short deadlines must abort slow Git subprocesses with .limit.
        do {
            _ = try AgentReviewGit.capture(in: root, deadline: Date().addingTimeInterval(-1))
            fatalError("Expired deadline did not throw limit")
        } catch AgentReviewError.limit {}
        let slowRepo = parent.appendingPathComponent("slow-deadline")
        try FileManager.default.createDirectory(at: slowRepo, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: slowRepo) }
        _ = try AgentReviewGit.command(["init", "-q", "-b", "main"], in: slowRepo.path)
        _ = try AgentReviewGit.command(["config", "user.name", "Review Tests"], in: slowRepo.path)
        _ = try AgentReviewGit.command(["config", "user.email", "review@example.invalid"], in: slowRepo.path)
        try Data("*.slow filter=slow\n".utf8).write(to: slowRepo.appendingPathComponent(".gitattributes"))
        try Data("one\n".utf8).write(to: slowRepo.appendingPathComponent("a.slow"))
        _ = try AgentReviewGit.command(["add", ".gitattributes", "a.slow"], in: slowRepo.path)
        _ = try AgentReviewGit.command(["commit", "-qm", "slow"], in: slowRepo.path)
        _ = try AgentReviewGit.command(["config", "filter.slow.clean", "sleep 2"], in: slowRepo.path)
        try Data("two\n".utf8).write(to: slowRepo.appendingPathComponent("a.slow"))
        let started = Date()
        do {
            _ = try AgentReviewGit.capture(in: slowRepo.path, deadline: Date().addingTimeInterval(0.05))
            fatalError("Slow capture exceeded deadline without throwing limit")
        } catch AgentReviewError.limit {
            precondition(Date().timeIntervalSince(started) < 1.2, "Git command did not honor 50ms deadline")
        }
        let commandStarted = Date()
        do {
            _ = try AgentReviewGit.command(
                ["-c", "alias.slow=!sleep 2", "slow"], in: slowRepo.path,
                deadline: Date().addingTimeInterval(0.05)
            )
            fatalError("Slow command exceeded deadline without throwing limit")
        } catch AgentReviewError.limit {
            precondition(Date().timeIntervalSince(commandStarted) < 1.2, "AgentReviewGit.command did not honor 50ms deadline")
        }
    }

    @MainActor
    static func checkTurnHistory(repository: URL, original: String) async throws {
        let store = AgentTurnReviewStore()
        let session = UUID()
        let root = repository.resolvingSymlinksInPath().path
        func write(_ path: String, _ value: String) throws {
            try Data(value.utf8).write(to: repository.appendingPathComponent(path))
        }
        func expect(_ path: String, _ value: String?) throws {
            let live = try AgentReviewGit.readFile(root: root, path: path)
            precondition(live?.data == value.map { Data($0.utf8) }, path)
        }
        func begin() async { await store.begin(sessionID: session, alias: "fixture", directory: root) }
        func finish() async -> AgentReviewTurn {
            await store.finish(sessionID: session)
            return store.records(in: root)[0]
        }
        func reject(_ turn: AgentReviewTurn) async throws {
            do { try await store.revert(turn: turn) } catch { return }
            fatalError("Unsafe turn revert accepted")
        }
        let staged = original + "user staged\n"
        let draft = staged + "user draft\n"
        let firstEdit = draft.replacingOccurrences(of: "line 20\n", with: "agent one\n")
        let fullEdit = firstEdit.replacingOccurrences(of: "line 60\n", with: "agent two\n")
        let index = repository.appendingPathComponent(".git/index")
        try write("history.txt", staged)
        _ = try AgentReviewGit.command(["add", "history.txt"], in: root)
        let originalIndex = try Data(contentsOf: index)
        try write("history.txt", draft)
        try write("gone.txt", "removed\r\nwithout newline")
        await store.begin(sessionID: session, alias: "fixture", directory: root, event: .guardedPrompt)
        try write("history.txt", fullEdit)
        await store.begin(sessionID: session, alias: "fixture", directory: root, event: .nativePrompt)
        await begin()
        try write("a-new.txt", "first\n")
        try write("empty.txt", "")
        try FileManager.default.removeItem(at: repository.appendingPathComponent("gone.txt"))
        let first = await finish()
        let entries = try AgentReviewGit.files(from: first.before!, to: first.after!)
        let file = entries.first { $0.path == "history.txt" }!
        let contents = try AgentReviewGit.contents(for: file, before: first.before!, after: first.after!)
        precondition(contents.hunks.count == 2)
        try await store.revert(turn: first, file: file, contents: contents, hunk: contents.hunks[0])
        try store.keep(turn: first, file: file, hunk: contents.hunks[1])
        let partial = draft.replacingOccurrences(of: "line 60\n", with: "agent two\n")
        await begin()
        try await reject(first)
        try write("history.txt", "later\n" + partial)
        try write("later.txt", "second\n")
        let second = await finish()
        let records = store.records(in: root)
        precondition(records.map(\.id) == [second.id, first.id] && second.kept.isEmpty && records[1].kept.count == 1)
        let live = "later\n" + partial + "user after\n"
        try write("history.txt", live + contents.hunks[1].after.joined())
        try await reject(first)
        try expect("a-new.txt", "first\n")
        try write("history.txt", live.replacingOccurrences(of: "agent two", with: "later conflict"))
        try await reject(first)
        try expect("a-new.txt", "first\n")
        try write("history.txt", live)
        try write("gone.txt", "recreated")
        try await reject(first)
        try expect("gone.txt", "recreated")
        try FileManager.default.removeItem(at: repository.appendingPathComponent("gone.txt"))
        let locked = repository.appendingPathComponent("history.txt").path
        precondition(chflags(locked, UInt32(UF_IMMUTABLE)) == 0)
        do {
            defer { precondition(chflags(locked, 0) == 0) }
            try await reject(first)
        }
        try expect("a-new.txt", "first\n")
        try expect("gone.txt", nil)
        try expect("empty.txt", "")
        try expect("history.txt", live)
        try await store.revert(turn: first)
        try expect("history.txt", "later\n" + draft + "user after\n")
        try expect("a-new.txt", nil)
        try expect("empty.txt", nil)
        try expect("gone.txt", "removed\r\nwithout newline")
        try expect("later.txt", "second\n")
        let finalIndex = try Data(contentsOf: index)
        precondition(finalIndex == originalIndex)
        try await reject(first)
        precondition(store.records(in: root)[1].revertedTurn && !store.records(in: root)[0].revertedTurn)
        _ = try AgentReviewGit.command(["add", "history.txt"], in: root)
        try await reject(second)
        try expect("later.txt", "second\n")
        await begin()
        try write("history.txt", "staged during turn\n")
        _ = try AgentReviewGit.command(["add", "history.txt"], in: root)
        let stagedTurn = await finish()
        try await reject(stagedTurn)
        try expect("history.txt", "staged during turn\n")
        let conflictRepository = repository.deletingLastPathComponent().appendingPathComponent("unmerged")
        try FileManager.default.createDirectory(at: conflictRepository, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: conflictRepository) }
        _ = try AgentReviewGit.command(["init", "-q", "-b", "main"], in: conflictRepository.path)
        _ = try AgentReviewGit.command(["config", "user.name", "Review Tests"], in: conflictRepository.path)
        _ = try AgentReviewGit.command(["config", "user.email", "review@example.invalid"], in: conflictRepository.path)
        try Data("base\n".utf8).write(to: conflictRepository.appendingPathComponent("base.txt"))
        try Data("conflict base\n".utf8).write(to: conflictRepository.appendingPathComponent("conflict.txt"))
        _ = try AgentReviewGit.command(["add", "."], in: conflictRepository.path)
        _ = try AgentReviewGit.command(["commit", "-qm", "base"], in: conflictRepository.path)
        _ = try AgentReviewGit.command(["branch", "other"], in: conflictRepository.path)
        try Data("main\n".utf8).write(to: conflictRepository.appendingPathComponent("conflict.txt"))
        _ = try AgentReviewGit.command(["commit", "-qam", "main"], in: conflictRepository.path)
        _ = try AgentReviewGit.command(["switch", "other"], in: conflictRepository.path)
        try Data("other\n".utf8).write(to: conflictRepository.appendingPathComponent("conflict.txt"))
        _ = try AgentReviewGit.command(["commit", "-qam", "other"], in: conflictRepository.path)
        _ = try AgentReviewGit.command(["switch", "main"], in: conflictRepository.path)
        _ = try? AgentReviewGit.command(["merge", "other"], in: conflictRepository.path)
        let conflictRoot = conflictRepository.path
        let viewableConflict = try AgentReviewGit.capture(in: conflictRoot)
        precondition(viewableConflict.staged["conflict.txt"]?.hasSuffix(" U") == true)
        let conflictFile = conflictRepository.appendingPathComponent("conflict.txt")
        let originalConflict = try Data(contentsOf: conflictFile)
        try Data("edit during merge\n".utf8).write(to: conflictFile)
        let editedConflict = try AgentReviewGit.capture(in: conflictRoot)
        do {
            try AgentReviewGit.revertTurn(before: viewableConflict, after: editedConflict, reverted: [])
            fatalError("A conflicted target allowed turn revert")
        } catch AgentReviewError.conflict {}
        try originalConflict.write(to: conflictFile)
        try Data("agent\n".utf8).write(to: conflictRepository.appendingPathComponent("base.txt"))
        let changedBesideConflict = try AgentReviewGit.capture(in: conflictRoot)
        let inspected = try AgentReviewGit.files(from: viewableConflict, to: changedBesideConflict)
        precondition(inspected.contains { $0.path == "base.txt" })
        try AgentReviewGit.revertTurn(before: viewableConflict, after: changedBesideConflict, reverted: [])
        let restoredBase = try Data(contentsOf: conflictRepository.appendingPathComponent("base.txt"))
        let retainedConflict = try Data(contentsOf: conflictRepository.appendingPathComponent("conflict.txt"))
        precondition(restoredBase == Data("base\n".utf8))
        precondition(String(decoding: retainedConflict, as: UTF8.self).contains("<<<<<<<"))
        // Staging a draft and then restoring HEAD on disk hides it from 'git diff HEAD'.
        let baseFile = conflictRepository.appendingPathComponent("base.txt")
        try Data("staged draft\n".utf8).write(to: baseFile)
        _ = try AgentReviewGit.command(["add", "base.txt"], in: conflictRoot)
        try restoredBase.write(to: baseFile)
        let stagedOnly = try AgentReviewGit.capture(in: conflictRoot)
        try Data("other agent\n".utf8).write(to: baseFile)
        let otherAgent = try AgentReviewGit.capture(in: conflictRoot)
        try AgentReviewGit.revertTurn(before: stagedOnly, after: otherAgent, reverted: [])
        let restoredDisk = try Data(contentsOf: baseFile)
        let preservedStage = try AgentReviewGit.command(["show", ":base.txt"], in: conflictRoot)
        precondition(restoredDisk == restoredBase && preservedStage == Data("staged draft\n".utf8))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: root)
        precondition(!leftovers.contains { $0.hasPrefix(".zshell-review-") })
    }
}
