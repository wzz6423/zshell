import AppKit
import Darwin
import Foundation

nonisolated final class DiffReviewWriteBarrier: @unchecked Sendable {
    static let shared = DiffReviewWriteBarrier()
    static let beforeRead = DiffReviewWriteBarrier()
    static let afterFingerprint = DiffReviewWriteBarrier()
    private let condition = NSCondition()
    private var enabled = false
    private var reached = false
    private var finished = false
    private var failure: Error?

    func start(_ write: @escaping @Sendable () throws -> Void) {
        condition.lock()
        enabled = true
        reached = false
        finished = false
        failure = nil
        condition.unlock()
        Thread { [self] in
            condition.lock()
            let deadline = Date().addingTimeInterval(10)
            while !reached {
                precondition(condition.wait(until: deadline), "Diff loader did not reach the content-read boundary")
            }
            condition.unlock()
            let result = Result { try write() }
            condition.lock()
            if case .failure(let error) = result { failure = error }
            finished = true
            condition.broadcast()
            condition.unlock()
        }.start()
    }

    func pauseAfterRead() {
        condition.lock()
        defer { condition.unlock() }
        guard enabled else { return }
        reached = true
        condition.broadcast()
        let deadline = Date().addingTimeInterval(10)
        while !finished {
            precondition(condition.wait(until: deadline), "Concurrent writer did not complete")
        }
        if let failure { preconditionFailure("Concurrent writer failed: \(failure)") }
        enabled = false
    }
}

@main struct DiffReviewSnapshotTests {
    @MainActor private static var failures = 0
    @MainActor private static var checks = 0

    @MainActor private static func check(_ passed: Bool, _ name: String) {
        checks += 1
        print("\(passed ? "PASS" : "FAIL") \(name)")
        if !passed { failures += 1 }
    }

    private nonisolated static func git(_ arguments: [String], in root: String) throws {
        let result = GitCommandRunner.runData(arguments, in: root)
        guard result.status == 0 else {
            throw NSError(
                domain: "DiffReviewSnapshotTests", code: Int(result.status),
                userInfo: [NSLocalizedDescriptionKey: result.stderr])
        }
    }

    @MainActor private static func load(_ tab: DiffTab) async throws {
        tab.reload()
        for _ in 0 ..< 1000 {
            if !tab.isLoading { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(
            domain: "DiffReviewSnapshotTests", code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Diff load did not finish"])
    }

    private nonisolated static func write(_ content: String, to path: URL, symbolicLink: Bool) throws {
        if symbolicLink {
            var statBuffer = stat()
            if lstat(path.path, &statBuffer) == 0 { try FileManager.default.removeItem(at: path) }
            try FileManager.default.createSymbolicLink(atPath: path.path, withDestinationPath: content)
        } else {
            try Data(content.utf8).write(to: path, options: .atomic)
        }
    }

    @MainActor private static func run(
        root: URL, staged: Bool, untracked: Bool, concurrent: Bool, roundTrip: Bool = false,
        symbolicLink: Bool = false, indexOnly: Bool = false, thirdWrite: Bool = false
    ) async throws {
        let layer = untracked ? "untracked" : staged ? "staged" : "worktree"
        let name =
            "\(layer)-\(roundTrip ? "restored" : concurrent ? "concurrent" : "stable")\(symbolicLink ? "-symlink" : "")\(indexOnly ? "-index" : "")\(thirdWrite ? "-third-write" : "")"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let path = directory.appendingPathComponent("file.txt")
        try git(["init", "-q", "--initial-branch=main"], in: directory.path)
        try git(
            ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "--allow-empty", "-qm", "fixture"],
            in: directory.path)
        let before = "base content\n"
        // Canonically equivalent strings still identify different Git bytes.
        let visible = symbolicLink ? "visible target" : "visible caf\u{00E9}\n"
        let later = indexOnly ? "changed index base\n" : symbolicLink ? "changed target" : "visible cafe\u{0301}\n"
        if !untracked {
            try write(before, to: path, symbolicLink: symbolicLink)
            try git(["add", "--", "file.txt"], in: directory.path)
            try git(["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "base"], in: directory.path)
        }
        try write(visible, to: path, symbolicLink: symbolicLink)
        if staged { try git(["add", "--", "file.txt"], in: directory.path) }
        let captured =
            thirdWrite
            ? DiffReviewFingerprint.load(
                path: "file.txt", layer: .staged, hasHead: true, untracked: false, in: directory.path,
                runGit: { GitCommandRunner.runData($0, in: $1, limit: .max) }) : nil
        let tab = DiffTab(root: directory.path, staged: staged, untracked: untracked)
        if roundTrip {
            DiffReviewWriteBarrier.beforeRead.start {
                try write(later, to: path, symbolicLink: symbolicLink)
                if staged || indexOnly { try git(["add", "--", "file.txt"], in: directory.path) }
                if indexOnly { try write(visible, to: path, symbolicLink: false) }
            }
        }
        if concurrent {
            DiffReviewWriteBarrier.shared.start {
                if indexOnly {
                    try git(["reset", "-q", "HEAD", "--", "file.txt"], in: directory.path)
                } else {
                    try write(roundTrip ? visible : later, to: path, symbolicLink: symbolicLink)
                    if staged { try git(["add", "--", "file.txt"], in: directory.path) }
                }
            }
        }
        if thirdWrite {
            DiffReviewWriteBarrier.afterFingerprint.start {
                try write(later, to: path, symbolicLink: false)
                try git(["add", "--", "file.txt"], in: directory.path)
            }
        }
        try await load(tab)
        check(tab.error == nil && tab.web.oldContent == (untracked ? "" : indexOnly ? later : before), "\(name): correct before side")
        check(
            tab.web.newContent.utf8.elementsEqual((roundTrip && !indexOnly ? later : visible).utf8),
            "\(name): retains the displayed content from before the writer")
        let current = DiffReviewFingerprint.load(
            path: "file.txt", layer: staged ? .staged : .worktree, hasHead: true,
            untracked: untracked, in: directory.path,
            runGit: { GitCommandRunner.runData($0, in: $1, limit: .max) })
        check(current != nil, "\(name): live file has a review fingerprint")
        if concurrent {
            let stored =
                try symbolicLink
                ? FileManager.default.destinationOfSymbolicLink(atPath: path.path)
                : String(contentsOf: path, encoding: .utf8)
            check(stored.utf8.elementsEqual((roundTrip && !thirdWrite ? visible : later).utf8), "\(name): concurrent bytes reached disk")
            if let snapshot = tab.reviewSnapshot { DiffReviewStore.shared.setReviewed(true, for: snapshot) }
            let unseen = DiffReviewSnapshot(
                key: .init(repositoryRoot: directory.path, path: "file.txt", layer: staged ? .staged : .worktree),
                fingerprint: captured ?? current!)
            check(tab.reviewSnapshot == nil, "\(name): stale displayed bytes cannot receive a newer review fingerprint")
            check(!DiffReviewStore.shared.isReviewed(unseen), "\(name): unseen changes remain unreviewed")
            try await load(tab)
            check(
                tab.web.newContent.utf8.elementsEqual((roundTrip && !thirdWrite ? visible : later).utf8),
                "\(name): the next reload displays the writer's content")
        }
        guard let snapshot = tab.reviewSnapshot else {
            check(false, "\(name): stable content has a review snapshot")
            return
        }
        check(snapshot.fingerprint == current, "\(name): stable displayed content matches the review fingerprint")
        DiffReviewStore.shared.setReviewed(true, for: snapshot)
        check(DiffReviewStore.shared.isReviewed(snapshot), "\(name): stable content can be marked reviewed")
    }

    @MainActor private static func imageData(_ rgb: (UInt8, UInt8, UInt8)) -> Data {
        let image = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 1, pixelsHigh: 1, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        image.bitmapData![0] = rgb.0
        image.bitmapData![1] = rgb.1
        image.bitmapData![2] = rgb.2
        image.bitmapData![3] = 255
        return image.representation(using: .png, properties: [:])!
    }

    @MainActor private static func runContentKinds(root: URL) async throws {
        let cases: [(String, Data?)] = [
            ("image", imageData((255, 0, 0))),
            ("binary", Data([0, 1, 2, 3])),
            ("oversized", Data(repeating: 97, count: (5 << 20) + 1)),
            ("directory", nil),
        ]
        for (name, data) in cases {
            let directory = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try git(["init", "-q", "--initial-branch=main"], in: directory.path)
            let path = directory.appendingPathComponent("file.txt")
            if let data {
                try data.write(to: path)
            } else {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            }
            let tab = DiffTab(root: directory.path, staged: false, untracked: true)
            try await load(tab)
            if name == "image" {
                check(tab.error == nil, "image: decoded binary has no error")
                check(tab.imageComparison?.afterData == data, "image: displayed bytes match the loaded image")
                check(tab.reviewSnapshot != nil, "image: stable image remains reviewable")
            } else {
                check(tab.error != nil, "\(name): unreadable content reports an error")
                check(tab.reviewSnapshot == nil, "\(name): unreadable content is not reviewable")
                check(!tab.web.canEdit, "\(name): unreadable content cannot be edited")
            }
        }
    }

    @MainActor private static func runConcurrentImages(root: URL) async throws {
        for (staged, untracked) in [(false, false), (true, false), (false, true)] {
            let name = "image-\(untracked ? "untracked" : staged ? "staged" : "worktree")-concurrent"
            let directory = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try git(["init", "-q", "--initial-branch=main"], in: directory.path)
            let path = directory.appendingPathComponent("file.txt")
            if !untracked {
                try imageData((255, 0, 0)).write(to: path)
                try git(["add", "--", "file.txt"], in: directory.path)
                try git(
                    ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "base"], in: directory.path)
            }
            let visible = imageData((0, 0, 255))
            let later = imageData((0, 255, 0))
            check(visible != later, "\(name): fixture images contain different bytes")
            try visible.write(to: path)
            if staged { try git(["add", "--", "file.txt"], in: directory.path) }
            let tab = DiffTab(root: directory.path, staged: staged, untracked: untracked)
            DiffReviewWriteBarrier.shared.start {
                try later.write(to: path, options: .atomic)
                if staged { try git(["add", "--", "file.txt"], in: directory.path) }
            }
            try await load(tab)
            check(tab.error == nil && tab.imageComparison?.afterData == visible, "\(name): displays the captured image")
            check(tab.reviewSnapshot == nil, "\(name): unseen image bytes remain unreviewed")
            try await load(tab)
            let current = DiffReviewFingerprint.load(
                path: "file.txt", layer: staged ? .staged : .worktree, hasHead: !untracked,
                untracked: untracked, in: directory.path, runGit: { GitCommandRunner.runData($0, in: $1, limit: .max) })
            check(tab.imageComparison?.afterData == later, "\(name): reload displays the writer's image")
            check(
                tab.reviewSnapshot != nil && tab.reviewSnapshot?.fingerprint == current, "\(name): stable image has the current fingerprint"
            )
        }
    }

    @MainActor private static func runMoves(root: URL) async throws {
        for copy in [false, true] {
            for staged in [false, true] {
                for concurrent in [false, true] {
                    let name = "\(copy ? "copy" : "rename")-\(staged ? "staged" : "worktree")-\(concurrent ? "concurrent" : "stable")"
                    let directory = root.appendingPathComponent(name)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    try git(["init", "-q", "--initial-branch=main"], in: directory.path)
                    try git(["config", "status.renames", "copies"], in: directory.path)
                    let original = directory.appendingPathComponent("source.txt")
                    let path = directory.appendingPathComponent("file.txt")
                    let before = (0 ..< 20).map { "line \($0)\n" }.joined()
                    try Data(before.utf8).write(to: original)
                    try git(["add", "--", "source.txt"], in: directory.path)
                    try git(
                        ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "base"], in: directory.path
                    )
                    let visible = before + "destination change\n"
                    let later = before + "unseen change\n"
                    try Data(visible.utf8).write(to: path)
                    if copy {
                        try Data((before + "source change\n").utf8).write(to: original)
                    } else {
                        try FileManager.default.removeItem(at: original)
                    }
                    try git(
                        staged ? ["add", "--", "source.txt", "file.txt"] : ["add", "-N", "--", "file.txt"], in: directory.path)
                    let status = GitStatusModel.runGit(["status", "--porcelain=v2", "-z"], in: directory.path)
                    let expected = staged ? (copy ? "2 C." : "2 R.") : (copy ? "2 .C" : "2 .R")
                    check(status.status == 0 && status.stdout.contains(expected), "\(name): real Git status identifies the original path")
                    let tab = DiffTab(root: directory.path, staged: staged, untracked: false, originalPath: "source.txt")
                    if concurrent {
                        DiffReviewWriteBarrier.shared.start {
                            try Data(later.utf8).write(to: path, options: .atomic)
                            if staged { try git(["add", "--", "file.txt"], in: directory.path) }
                        }
                    }
                    try await load(tab)
                    check(
                        tab.error == nil && tab.web.oldContent == before && tab.web.newContent == visible,
                        "\(name): displays the source and destination bytes")
                    if concurrent {
                        check(tab.reviewSnapshot == nil, "\(name): changed destination cannot borrow the visible diff's review")
                        try await load(tab)
                    }
                    let current = DiffReviewFingerprint.load(
                        path: "file.txt", originalPath: "source.txt", layer: staged ? .staged : .worktree,
                        hasHead: true, untracked: false, in: directory.path,
                        runGit: { GitCommandRunner.runData($0, in: $1, limit: .max) })
                    check(
                        tab.reviewSnapshot != nil && tab.reviewSnapshot?.fingerprint == current,
                        "\(name): stable content shares the Git panel fingerprint")
                }
            }
        }
    }

    @MainActor private static func runGitSemantics(root: URL, format: String, staged: Bool) async throws {
        for kind in ["new", "empty-new", "delete", "mode", "crlf", "filter", "symlink", "binary", "bom", "normalization"] {
            let name = "\(format)-\(staged ? "staged" : "worktree")-\(kind)"
            let directory = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try git(["init", "-q", "--object-format=\(format)", "--initial-branch=main"], in: directory.path)
            try git(["config", "core.filemode", "true"], in: directory.path)
            let path = directory.appendingPathComponent("file.txt")
            let isNew = kind == "new" || kind == "empty-new"
            let base = kind == "normalization" ? "caf\u{00E9}\n" : "base\n"
            let before: Data? = isNew ? nil : Data((kind == "filter" ? "BASE\n" : base).utf8)
            if let before {
                if kind == "symlink" {
                    try write("base\n", to: path, symbolicLink: true)
                } else {
                    try before.write(to: path)
                }
                try git(["add", "--", "file.txt"], in: directory.path)
                try git(
                    ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "base"], in: directory.path)
            }
            if kind == "crlf" {
                try Data("*.txt text eol=crlf\n".utf8).write(to: directory.appendingPathComponent(".gitattributes"))
            } else if kind == "filter" {
                try Data("*.txt filter=fixture\n".utf8).write(to: directory.appendingPathComponent(".gitattributes"))
                try git(["config", "filter.fixture.clean", "tr '[:lower:]' '[:upper:]'"], in: directory.path)
            }
            let after: Data?
            switch kind {
            case "delete":
                try FileManager.default.removeItem(at: path)
                after = nil
            case "mode":
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
                after = before
            case "empty-new": after = Data()
            case "crlf": after = Data("changed\r\n".utf8)
            case "filter": after = Data("changed\n".utf8)
            case "binary": after = Data([0, 1, 2, 3])
            case "bom": after = Data([0xEF, 0xBB, 0xBF]) + Data("changed\n".utf8)
            case "normalization": after = Data("cafe\u{0301}\n".utf8)
            default: after = Data("changed\n".utf8)
            }
            if let after, kind != "mode" {
                if kind == "symlink" { try write("changed\n", to: path, symbolicLink: true) } else { try after.write(to: path) }
            }
            if staged { try git(["add", "--", "file.txt"], in: directory.path) }
            let untracked = isNew && !staged
            let tab = DiffTab(root: directory.path, staged: staged, untracked: untracked)
            try await load(tab)
            let displayedAfter =
                staged && kind == "crlf"
                ? Data("changed\n".utf8)
                : staged && kind == "filter" ? Data("CHANGED\n".utf8) : after
            let current = DiffReviewFingerprint.load(
                path: "file.txt", layer: staged ? .staged : .worktree, hasHead: !isNew,
                untracked: untracked, in: directory.path,
                runGit: { GitCommandRunner.runData($0, in: $1, limit: .max) })
            check(current != nil, "\(name): Git panel retains a fingerprint")
            if kind == "normalization" {
                check(
                    tab.error == nil && Data(tab.web.oldContent.utf8) == before && Data(tab.web.newContent.utf8) == after,
                    "\(name): displays the original NFC and NFD bytes")
            }
            let reviewable = !["mode", "empty-new", "binary"].contains(kind)
            check((tab.reviewSnapshot != nil) == reviewable, "\(name): retains the content review behavior")
            if reviewable { check(tab.reviewSnapshot?.fingerprint == current, "\(name): diff and Git panel agree") }
            #if CAPTURED_CONTENT_REVIEW
                let matched = DiffReviewFingerprint.matchingContents(
                    path: "file.txt", originalPath: nil, layer: staged ? .staged : .worktree,
                    hasHead: !isNew, untracked: untracked, before: before, after: displayedAfter, in: directory.path)
                check(matched == current, "\(name): captured bytes bind to the existing patch identity")
                let mismatch = DiffReviewFingerprint.matchingContents(
                    path: "file.txt", originalPath: nil, layer: staged ? .staged : .worktree,
                    hasHead: !isNew, untracked: untracked, before: before, after: Data("unseen change\n".utf8), in: directory.path)
                check(mismatch == nil, "\(name): unrelated bytes cannot bind to the patch")
            #endif
        }
    }

    @MainActor private static func runSubmoduleDiffConfigs(root: URL) throws {
        for scenario in ["dirty-worktree", "advanced-commit"] {
            let base = root.appendingPathComponent("submodule-\(scenario)")
            let origin = base.appendingPathComponent("sub-origin")
            let repo = base.appendingPathComponent("repo")
            try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            try git(["init", "-q", "--initial-branch=main"], in: origin.path)
            try Data("one\n".utf8).write(to: origin.appendingPathComponent("s1.txt"))
            try Data("one\n".utf8).write(to: origin.appendingPathComponent("s2.txt"))
            try git(["add", "--", "s1.txt", "s2.txt"], in: origin.path)
            try git(
                ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "s1"],
                in: origin.path)

            try git(["init", "-q", "--initial-branch=main"], in: repo.path)
            try Data("a1\n".utf8).write(to: repo.appendingPathComponent("a.txt"))
            try git(["add", "--", "a.txt"], in: repo.path)
            try git(
                ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "r1"],
                in: repo.path)
            try git(
                [
                    "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                    "-c", "protocol.file.allow=always", "submodule", "add", "-q", origin.path, "sub",
                ],
                in: repo.path)
            try git(
                ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "add sub"],
                in: repo.path)

            let sub = repo.appendingPathComponent("sub")
            try Data("dirty1\n".utf8).write(to: sub.appendingPathComponent("s1.txt"))
            try Data("dirty2\n".utf8).write(to: sub.appendingPathComponent("s2.txt"))
            if scenario == "advanced-commit" {
                try git(["add", "--", "s1.txt", "s2.txt"], in: sub.path)
                try git(
                    ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "s2"],
                    in: sub.path)
            }
            try Data("a2\n".utf8).write(to: repo.appendingPathComponent("a.txt"))

            let runner: DiffReviewFingerprint.GitRunner = { GitCommandRunner.runData($0, in: $1, limit: .max) }
            try git(["config", "diff.submodule", "short"], in: repo.path)
            let baseline = DiffReviewFingerprint.trackedPatches(
                for: ["a.txt", "sub"], layer: .worktree, hasHead: true, in: repo.path, runGit: runner)
            check(baseline != nil, "submodule-\(scenario)-short: baseline trackedPatches succeeds")

            for mode in ["log", "diff"] {
                try git(["config", "diff.submodule", mode], in: repo.path)
                let patches = DiffReviewFingerprint.trackedPatches(
                    for: ["a.txt", "sub"], layer: .worktree, hasHead: true, in: repo.path, runGit: runner)
                check(
                    patches != nil && Set(patches!.keys) == ["a.txt", "sub"],
                    "submodule-\(scenario)-\(mode): parses both submodule and sibling file")
                guard let patches, let baseline else { continue }
                check(patches["a.txt"] == baseline["a.txt"], "submodule-\(scenario)-\(mode): sibling patch matches short baseline")
                check(patches["sub"] == baseline["sub"], "submodule-\(scenario)-\(mode): submodule patch stays in short format")
                let subText = String(decoding: patches["sub"] ?? Data(), as: UTF8.self)
                check(
                    subText.hasPrefix("diff --git a/sub b/sub\n") && subText.contains("Subproject commit "),
                    "submodule-\(scenario)-\(mode): submodule patch emits one header with Subproject commit")
            }
        }
    }

    @MainActor private static func runTypechanges(root: URL) throws {
        let runner: DiffReviewFingerprint.GitRunner = { GitCommandRunner.runData($0, in: $1, limit: .max) }
        for staged in [false, true] {
            let mode = staged ? "staged" : "worktree"
            let directory = root.appendingPathComponent("typechange-\(mode)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try git(["init", "-q", "--initial-branch=main"], in: directory.path)
            let fileToLink = directory.appendingPathComponent("file-to-link.txt")
            let linkToFile = directory.appendingPathComponent("link-to-file.txt")
            let modified = directory.appendingPathComponent("modified.txt")
            let deleted = directory.appendingPathComponent("deleted.txt")
            let added = directory.appendingPathComponent("added.txt")
            try write("original file\n", to: fileToLink, symbolicLink: false)
            try write("original target", to: linkToFile, symbolicLink: true)
            try write("before mod\n", to: modified, symbolicLink: false)
            try write("to delete\n", to: deleted, symbolicLink: false)
            try git(["add", "--", "."], in: directory.path)
            try git(
                ["-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "base"],
                in: directory.path)

            try write("target-one", to: fileToLink, symbolicLink: true)
            try FileManager.default.removeItem(at: linkToFile)
            try write("now regular\n", to: linkToFile, symbolicLink: false)
            try write("after mod\n", to: modified, symbolicLink: false)
            try FileManager.default.removeItem(at: deleted)
            try write("added line\n", to: added, symbolicLink: false)
            if staged {
                try git(["add", "-A"], in: directory.path)
            } else {
                try git(["add", "-N", "--", "added.txt"], in: directory.path)
            }

            let paths = ["added.txt", "deleted.txt", "file-to-link.txt", "link-to-file.txt", "modified.txt"]
            let layer: DiffReviewLayer = staged ? .staged : .worktree
            let patches = DiffReviewFingerprint.trackedPatches(
                for: paths, layer: layer, hasHead: true, in: directory.path, runGit: runner)
            check(
                patches != nil && paths.allSatisfy { patches?[$0] != nil },
                "typechange-\(mode): mixed M/A/D/T batch returns non-nil patches for every path")

            let beforeLinkFingerprint = DiffReviewFingerprint.load(
                path: "file-to-link.txt", layer: layer, hasHead: true, untracked: false,
                in: directory.path, runGit: runner)
            let linkToFileFingerprint = DiffReviewFingerprint.load(
                path: "link-to-file.txt", layer: layer, hasHead: true, untracked: false,
                in: directory.path, runGit: runner)
            check(
                beforeLinkFingerprint != nil && linkToFileFingerprint != nil,
                "typechange-\(mode): both typechange directions produce fingerprints")

            #if CAPTURED_CONTENT_REVIEW
                let matchedFileToLink = DiffReviewFingerprint.matchingContents(
                    path: "file-to-link.txt", originalPath: nil, layer: layer,
                    hasHead: true, untracked: false,
                    before: Data("original file\n".utf8), after: Data("target-one".utf8),
                    in: directory.path)
                let matchedLinkToFile = DiffReviewFingerprint.matchingContents(
                    path: "link-to-file.txt", originalPath: nil, layer: layer,
                    hasHead: true, untracked: false,
                    before: Data("original target".utf8), after: Data("now regular\n".utf8),
                    in: directory.path)
                let matchedModified = DiffReviewFingerprint.matchingContents(
                    path: "modified.txt", originalPath: nil, layer: layer,
                    hasHead: true, untracked: false,
                    before: Data("before mod\n".utf8), after: Data("after mod\n".utf8),
                    in: directory.path)
                let mismatchedTarget = DiffReviewFingerprint.matchingContents(
                    path: "file-to-link.txt", originalPath: nil, layer: layer,
                    hasHead: true, untracked: false,
                    before: Data("original file\n".utf8), after: Data("wrong-target".utf8),
                    in: directory.path)
                check(
                    matchedFileToLink == beforeLinkFingerprint && matchedLinkToFile == linkToFileFingerprint
                        && matchedModified != nil && mismatchedTarget == nil,
                    "typechange-\(mode): matchingContents binds creation OIDs and rejects mismatched targets")
            #endif

            try write("target-two", to: fileToLink, symbolicLink: true)
            if staged { try git(["add", "--", "file-to-link.txt"], in: directory.path) }
            let afterLinkFingerprint = DiffReviewFingerprint.load(
                path: "file-to-link.txt", layer: layer, hasHead: true, untracked: false,
                in: directory.path, runGit: runner)
            check(
                afterLinkFingerprint != nil && afterLinkFingerprint != beforeLinkFingerprint,
                "typechange-\(mode): changing symlink target changes fingerprint")
        }
    }

    @MainActor static func main() async {
        setbuf(stdout, nil)
        do {
            let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            for (staged, untracked) in [(false, false), (true, false), (false, true)] {
                for concurrent in [false, true] {
                    try await run(root: root, staged: staged, untracked: untracked, concurrent: concurrent)
                }
            }
            try await run(root: root, staged: false, untracked: false, concurrent: true, roundTrip: true)
            try await run(root: root, staged: true, untracked: false, concurrent: true, roundTrip: true)
            try await run(root: root, staged: false, untracked: true, concurrent: true, roundTrip: true)
            try await run(root: root, staged: true, untracked: false, concurrent: true, roundTrip: true, thirdWrite: true)
            try await run(root: root, staged: false, untracked: false, concurrent: true, roundTrip: true, indexOnly: true)
            for untracked in [false, true] {
                try await run(root: root, staged: false, untracked: untracked, concurrent: false, symbolicLink: true)
                try await run(root: root, staged: false, untracked: untracked, concurrent: true, roundTrip: true, symbolicLink: true)
            }
            try await runContentKinds(root: root)
            try await runConcurrentImages(root: root)
            try await runMoves(root: root)
            for format in ["sha1", "sha256"] {
                for staged in [false, true] { try await runGitSemantics(root: root, format: format, staged: staged) }
            }
            try runSubmoduleDiffConfigs(root: root)
            try runTypechanges(root: root)
        } catch {
            print("FAIL fixture: \(error)")
            failures += 1
        }
        print("Diff review snapshots: \(checks) checks, \(failures) failures")
        exit(failures == 0 ? 0 : 1)
    }
}
