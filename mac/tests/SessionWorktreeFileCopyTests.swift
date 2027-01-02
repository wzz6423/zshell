import AppKit
import Darwin
import Foundation
@testable import zshell

@main
struct SessionWorktreeFileCopyTests {
    @MainActor private static var checks = 0

    @MainActor private static func check(_ passed: Bool, _ name: String) throws {
        checks += 1
        print("\(passed ? "PASS" : "FAIL") \(name)")
        if !passed { throw SessionWorktreeError(message: name) }
    }

    @MainActor private static func rejects(_ name: String, _ operation: () throws -> Void) throws {
        do { try operation() } catch { try check(true, name); return }
        try check(false, name)
    }

    private static func git(_ directory: URL, _ args: String...) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = Array(args)
        process.currentDirectoryURL = directory
        let output = Pipe()
        let errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let error = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw SessionWorktreeError(message: String(decoding: error, as: UTF8.self))
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines)
    }

    private static func initRepo(at repo: URL) throws {
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        _ = try git(repo, "init", "-q", "--initial-branch=main")
        _ = try git(repo, "config", "user.name", "Copy Fixture")
        _ = try git(repo, "config", "user.email", "fixture@example.invalid")
        _ = try git(repo, "config", "commit.gpgsign", "false")
        _ = try git(repo, "config", "core.hooksPath", "/dev/null")
    }

    private static func makeSparseFile(at url: URL, size: Int64) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = Darwin.open(url.path, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        guard fd >= 0 else { throw SessionWorktreeError(message: "open failed") }
        defer { Darwin.close(fd) }
        guard Darwin.ftruncate(fd, off_t(size)) == 0 else { throw SessionWorktreeError(message: "ftruncate failed") }
    }

    @MainActor private static func checkTOMLParsing(repo: URL) async throws {
        try check(SessionWorktreeSetup.parse("") == .absent, "empty TOML is absent")
        try check(SessionWorktreeSetup.parse("# comment only\n   \n") == .absent, "comments-only TOML is absent")
        try check(SessionWorktreeSetup.parse("copy_files = []\n") == .absent, "empty copy_files alone is absent")
        try check(
            SessionWorktreeSetup.parse("\u{FEFF}setup = \"echo hi\"\n")
                == .configured(.init(setupCommand: "echo hi", copyFiles: [])),
            "setup-only with BOM stays backward compatible")
        try check(
            SessionWorktreeSetup.parse("setup = \"echo hi\" # inline comment\n")
                == .configured(.init(setupCommand: "echo hi", copyFiles: [])),
            "setup-only allows inline comment")
        try check(
            SessionWorktreeSetup.parse("setup = \"echo hi\"\ncopy_files = []\n")
                == .configured(.init(setupCommand: "echo hi", copyFiles: [])),
            "setup with empty copy_files preserves setup")
        try check(
            SessionWorktreeSetup.parse("copy_files = [\".env.local\", \"mac/Config/Local.xcconfig\"]\n")
                == .configured(.init(setupCommand: nil, copyFiles: [".env.local", "mac/Config/Local.xcconfig"])),
            "copy_files-only single-line array parses")
        let multiline = """
            # worktree config
            setup = "npm install"
            copy_files = [
              ".env.local", # local env
              ".npmrc",
            ]
            """
        try check(
            SessionWorktreeSetup.parse(multiline)
                == .configured(.init(setupCommand: "npm install", copyFiles: [".env.local", ".npmrc"])),
            "setup and multiline copy_files with trailing comma and comments parse")

        let thirtyTwo = (1 ... 32).map { "\"f\($0)\"" }.joined(separator: ", ")
        try check(
            SessionWorktreeSetup.parse("copy_files = [\(thirtyTwo)]\n").copyFiles.count == 32,
            "exactly 32 copy_files entries are allowed")
        let thirtyThree = (1 ... 33).map { "\"f\($0)\"" }.joined(separator: ", ")
        try check(
            SessionWorktreeSetup.parse("copy_files = [\(thirtyThree)]\n") == .invalid,
            "33 copy_files entries are rejected")

        let tooLong = String(repeating: "a", count: SessionWorktreeFileCopy.maximumPathBytes + 1)
        let invalids: [(String, String)] = [
            ("unknown key", "other = \"x\"\n"),
            ("duplicate setup", "setup = \"a\"\nsetup = \"b\"\n"),
            ("duplicate copy_files", "copy_files = [\"a\"]\ncopy_files = [\"b\"]\n"),
            ("table header", "[worktree]\nsetup = \"a\"\n"),
            ("setup non-string", "setup = true\n"),
            ("setup empty", "setup = \"   \"\n"),
            ("setup legacy escape", "setup = \"echo \\x\"\n"),
            ("setup NUL escape", "setup = \"echo \\u0000\"\n"),
            ("copy_files non-array", "copy_files = \".env.local\"\n"),
            ("copy_files int entry", "copy_files = [123]\n"),
            ("copy_files bool entry", "copy_files = [true]\n"),
            ("copy_files single-quoted entry", "copy_files = ['.env.local']\n"),
            ("copy_files nested array", "copy_files = [[\"a\"]]\n"),
            ("copy_files inline table", "copy_files = [{ a = \"b\" }]\n"),
            ("copy_files empty entry", "copy_files = [\"\"]\n"),
            ("copy_files whitespace entry", "copy_files = [\"   \"]\n"),
            ("copy_files control char", "copy_files = [\"bad\\npath\"]\n"),
            ("copy_files missing comma", "copy_files = [\"a\" \"b\"]\n"),
            ("copy_files leading comma", "copy_files = [,\"a\"]\n"),
            ("copy_files double comma", "copy_files = [\"a\",, \"b\"]\n"),
            ("copy_files unclosed", "copy_files = [\"a\"\n"),
            ("copy_files trailing junk", "copy_files = [\"a\"] extra\n"),
            ("copy_files path too long", "copy_files = [\"\(tooLong)\"]\n"),
        ]
        for (name, text) in invalids {
            try check(SessionWorktreeSetup.parse(text) == .invalid, "TOML rejects \(name)")
        }

        // Verify committed blob read ignores working-copy edits.
        let toml = repo.appendingPathComponent(".zshell/worktree.toml")
        try FileManager.default.createDirectory(at: toml.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("copy_files = [\".env.local\"]\n".utf8).write(to: toml)
        _ = try git(repo, "add", "--", ".zshell/worktree.toml")
        _ = try git(repo, "commit", "-qm", "add copy_files")
        try Data("setup = \"should not load\"\n".utf8).write(to: toml)
        let service = SessionWorktreeService()
        let repository = try await service.repository(at: repo.path)
        let creation = try await service.prepareCreation(in: repository, branch: "toml-check")
        let loaded = await SessionWorktreeSetup.configuration(for: creation.target, using: service.runner)
        try check(
            loaded == .configured(.init(setupCommand: nil, copyFiles: [".env.local"])),
            "configuration reads committed .zshell/worktree.toml blob instead of uncommitted edits")
        _ = try git(repo, "checkout", "--", ".zshell/worktree.toml")
    }

    @MainActor private static func checkPathValidation() throws {
        for valid in [".env.local", "mac/Config/Local.xcconfig", "dir/sub/my config.json", ".npmrc"] {
            if case .success(let normalized) = SessionWorktreeFileCopy.validateRelativePath(valid) {
                try check(normalized == valid, "accepts valid relative path \(valid)")
            } else {
                try check(false, "accepts valid relative path \(valid)")
            }
        }
        let rejected: [(String, String, SessionWorktreeFileCopy.ValidationError)] = [
            ("empty", "", .emptyPath),
            ("whitespace", "   ", .emptyPath),
            ("too long", String(repeating: "x", count: SessionWorktreeFileCopy.maximumPathBytes + 1), .tooLong),
            ("NUL", "a\0b", .controlCharacter),
            ("LF", "a\nb", .controlCharacter),
            ("TAB", "a\tb", .controlCharacter),
            ("DEL", "a\u{7F}b", .controlCharacter),
            ("absolute", "/etc/passwd", .absolutePath),
            ("trailing slash", "dir/", .trailingSlash),
            ("empty segment", "a//b", .invalidSegment),
            ("dot", ".", .invalidSegment),
            ("leading dot slash", "./.env.local", .invalidSegment),
            ("interior dot", "a/./b", .invalidSegment),
            ("dotdot", "..", .invalidSegment),
            ("leading traversal", "../secret", .invalidSegment),
            ("interior traversal", "a/../b", .invalidSegment),
            ("git dir", ".git", .gitMetadata),
            ("git nested", ".git/config", .gitMetadata),
            ("git submodule nested", "sub/.git/config", .gitMetadata),
            ("git uppercase", ".GIT/HEAD", .gitMetadata),
        ]
        for (name, path, expected) in rejected {
            if case .failure(let error) = SessionWorktreeFileCopy.validateRelativePath(path) {
                try check(error == expected, "rejects \(name) path with \(expected)")
            } else {
                try check(false, "rejects \(name) path")
            }
        }
    }

    @MainActor private static func checkPlanAndExecute(root: URL) async throws {
        let repo = root.appendingPathComponent("copy-repo")
        let outside = root.appendingPathComponent("outside")
        try initRepo(at: repo)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("SECRET=outside\n".utf8).write(to: outside.appendingPathComponent("secret.env"))
        try Data(".env.local\nmac/Config/Local.xcconfig\nsecret-link\nlinked-dir/\n".utf8)
            .write(to: repo.appendingPathComponent(".gitignore"))
        try Data("TRACKED_ORIGINAL\n".utf8).write(to: repo.appendingPathComponent("tracked.txt"))
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("linked-dst"), withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(
            atPath: repo.appendingPathComponent("dst-link").path,
            withDestinationPath: outside.path)
        try FileManager.default.createSymbolicLink(
            atPath: repo.appendingPathComponent("dst-file-link").path,
            withDestinationPath: outside.appendingPathComponent("secret.env").path)
        _ = try git(repo, "add", ".")
        _ = try git(repo, "commit", "-qm", "base")

        let envURL = repo.appendingPathComponent(".env.local")
        try Data("FOO=bar\n".utf8).write(to: envURL)
        try check(Darwin.chmod(envURL.path, 0o600) == 0, "fixture sets 0600 on .env.local")
        let xcconfigURL = repo.appendingPathComponent("mac/Config/Local.xcconfig")
        try FileManager.default.createDirectory(at: xcconfigURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("DEVELOPMENT_TEAM = ABCDE12345\n".utf8).write(to: xcconfigURL)
        try FileManager.default.createSymbolicLink(
            atPath: repo.appendingPathComponent("secret-link").path,
            withDestinationPath: outside.appendingPathComponent("secret.env").path)
        try FileManager.default.createSymbolicLink(
            atPath: repo.appendingPathComponent("linked-dir").path,
            withDestinationPath: outside.path)
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("folder-entry"), withIntermediateDirectories: false)
        let fifoPath = repo.appendingPathComponent("pipe.env").path
        try check(Darwin.mkfifo(fifoPath, 0o600) == 0, "fixture creates FIFO")
        let oversized = repo.appendingPathComponent("too-big.env")
        try makeSparseFile(at: oversized, size: SessionWorktreeFileCopy.maximumFileBytes + 1)

        let planPaths = [
            ".env.local",
            "mac/Config/Local.xcconfig",
            "missing.env",
            "../outside/secret.env",
            "/etc/passwd",
            "secret-link",
            "linked-dir/secret.env",
            "folder-entry",
            "pipe.env",
            "too-big.env",
            "tracked.txt",
            "dst-link/escaped.env",
            "dst-file-link",
        ]
        try Data("ESCAPED=source\n".utf8).write(to: outside.appendingPathComponent("escaped.env"))
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("dst-link-src"), withIntermediateDirectories: true)

        let plan = SessionWorktreeFileCopy.plan(rawPaths: planPaths, in: repo.path)
        try check(plan.files.count == planPaths.count, "plan preserves every configured entry")
        let byPath = Dictionary(uniqueKeysWithValues: plan.files.map { ($0.relativePath, $0.status) })
        try check(byPath[".env.local"] == .ready(byteCount: 8), "plan reports ready size for .env.local")
        try check(byPath["missing.env"] == .missing, "plan reports missing source file")
        if case .rejected = byPath["../outside/secret.env"] {
            try check(true, "plan rejects traversal")
        } else {
            try check(false, "plan rejects traversal")
        }
        if case .rejected = byPath["secret-link"] {
            try check(true, "plan rejects symlink leaf")
        } else {
            try check(false, "plan rejects symlink leaf")
        }
        if case .rejected = byPath["linked-dir/secret.env"] {
            try check(true, "plan rejects symlink parent")
        } else {
            try check(false, "plan rejects symlink parent")
        }
        if case .rejected = byPath["folder-entry"] {
            try check(true, "plan rejects directory")
        } else {
            try check(false, "plan rejects directory")
        }
        if case .rejected = byPath["pipe.env"] {
            try check(true, "plan rejects FIFO without blocking")
        } else {
            try check(false, "plan rejects FIFO without blocking")
        }
        if case .rejected = byPath["too-big.env"] {
            try check(true, "plan rejects >10 MiB file")
        } else {
            try check(false, "plan rejects >10 MiB file")
        }

        let service = SessionWorktreeService()
        let repository = try await service.repository(at: repo.path)
        let creation = try await service.prepareCreation(in: repository, branch: "copy-exec")
        let worktree = try await service.create(in: repo.path, branch: "copy-exec", at: creation.target.path)
        let destIdentity = try await service.validateSetupCheckout(worktree, target: creation.target)

        let approval = SessionWorktreeFileCopy.Approval(
            target: creation.target,
            sourceRepositoryRoot: plan.repositoryRoot,
            sourceRootIdentity: plan.sourceRootIdentity!,
            paths: planPaths)

        let report = try SessionWorktreeFileCopy.execute(approval, into: worktree, destinationIdentity: destIdentity)
        let outcomes = Dictionary(uniqueKeysWithValues: report.results.map { ($0.relativePath, $0.outcome) })
        try check(outcomes[".env.local"] == .copied(byteCount: 8), "copies .env.local")
        var copiedStat = stat()
        let copiedEnvPath = URL(fileURLWithPath: worktree.path).appendingPathComponent(".env.local").path
        try check(
            Darwin.lstat(copiedEnvPath, &copiedStat) == 0 && (copiedStat.st_mode & 0o777) == 0o600,
            "preserves 0600 permissions on copied secret file")
        try check(
            try String(contentsOfFile: copiedEnvPath, encoding: .utf8) == "FOO=bar\n",
            "copied .env.local contents match")
        try check(
            try String(
                contentsOfFile: URL(fileURLWithPath: worktree.path).appendingPathComponent("mac/Config/Local.xcconfig").path,
                encoding: .utf8) == "DEVELOPMENT_TEAM = ABCDE12345\n",
            "creates nested destination parents and copies Local.xcconfig")
        try check(outcomes["missing.env"] == .skippedMissing, "missing source skips gracefully")
        try check(outcomes["tracked.txt"] == .skippedExisting, "tracked destination file is never overwritten")
        try check(
            try String(contentsOfFile: URL(fileURLWithPath: worktree.path).appendingPathComponent("tracked.txt").path, encoding: .utf8)
                == "TRACKED_ORIGINAL\n",
            "tracked file retains original contents")
        for key in [
            "../outside/secret.env", "/etc/passwd", "secret-link", "linked-dir/secret.env", "folder-entry", "pipe.env", "too-big.env",
        ] {
            if case .skippedRejected = outcomes[key] {
                try check(true, "execute skips rejected path \(key)")
            } else {
                try check(false, "execute skips rejected path \(key): got \(String(describing: outcomes[key]))")
            }
        }
        if case .skippedRejected = outcomes["dst-file-link"] {
            try check(true, "execute refuses overwriting destination symlink")
        } else {
            try check(false, "execute refuses overwriting destination symlink")
        }
        try check(
            !FileManager.default.fileExists(atPath: outside.appendingPathComponent("escaped.env.copy").path),
            "no file escaped outside worktree")

        // Destination symlink parent and leaf escape checks using real regular source files.
        let escapeRepo = root.appendingPathComponent("escape-repo")
        try initRepo(at: escapeRepo)
        try Data("safe\n".utf8).write(to: escapeRepo.appendingPathComponent("base.txt"))
        try FileManager.default.createSymbolicLink(
            atPath: escapeRepo.appendingPathComponent("escape-parent").path,
            withDestinationPath: outside.path)
        try FileManager.default.createSymbolicLink(
            atPath: escapeRepo.appendingPathComponent("escape-leaf").path,
            withDestinationPath: outside.appendingPathComponent("secret.env").path)
        _ = try git(escapeRepo, "add", ".")
        _ = try git(escapeRepo, "commit", "-qm", "escape base")
        let escapeRepoInfo = try await service.repository(at: escapeRepo.path)
        let escapeCreation = try await service.prepareCreation(in: escapeRepoInfo, branch: "escape-check")
        let escapeWorktree = try await service.create(in: escapeRepo.path, branch: "escape-check", at: escapeCreation.target.path)
        let escapeDestID = try await service.validateSetupCheckout(escapeWorktree, target: escapeCreation.target)
        // Replace symlinks in source with real regular files while destination keeps its tracked symlinks.
        try FileManager.default.removeItem(at: escapeRepo.appendingPathComponent("escape-parent"))
        try FileManager.default.createDirectory(at: escapeRepo.appendingPathComponent("escape-parent"), withIntermediateDirectories: false)
        try Data("PWNED\n".utf8).write(to: escapeRepo.appendingPathComponent("escape-parent/pwn.env"))
        try FileManager.default.removeItem(at: escapeRepo.appendingPathComponent("escape-leaf"))
        try Data("LEAF_PWNED\n".utf8).write(to: escapeRepo.appendingPathComponent("escape-leaf"))
        let escapeApproval = SessionWorktreeFileCopy.Approval(
            target: escapeCreation.target,
            sourceRepositoryRoot: escapeRepoInfo.root,
            sourceRootIdentity: SessionWorktreeService.fileIdentity(escapeRepoInfo.root)!,
            paths: ["escape-parent/pwn.env", "escape-leaf"])
        let escapeReport = try SessionWorktreeFileCopy.execute(
            escapeApproval, into: escapeWorktree, destinationIdentity: escapeDestID)
        let escapeOutcomes = Dictionary(uniqueKeysWithValues: escapeReport.results.map { ($0.relativePath, $0.outcome) })
        if case .skippedRejected = escapeOutcomes["escape-parent/pwn.env"] {
            try check(true, "execute refuses writing through destination parent symlink")
        } else {
            try check(false, "execute refuses writing through destination parent symlink")
        }
        if case .skippedRejected = escapeOutcomes["escape-leaf"] {
            try check(true, "execute refuses overwriting destination leaf symlink")
        } else {
            try check(false, "execute refuses overwriting destination leaf symlink")
        }
        try check(
            try String(contentsOf: outside.appendingPathComponent("secret.env"), encoding: .utf8) == "SECRET=outside\n",
            "destination leaf symlink target untouched")
        try check(!FileManager.default.fileExists(atPath: outside.appendingPathComponent("pwn.env").path), "outside directory untouched")

        // FileIdentity mismatch checks (destination, commonGit, source).
        try rejects("destination FileIdentity mismatch refuses copying") {
            let wrong = SessionWorktree.FileIdentity(device: destIdentity.device, inode: destIdentity.inode &+ 999)
            _ = try SessionWorktreeFileCopy.execute(approval, into: worktree, destinationIdentity: wrong)
        }
        try rejects("commonGitIdentity mismatch refuses copying") {
            let wrongTarget = SessionWorktreeService.Creation.Target(
                repositoryRoot: creation.target.repositoryRoot,
                commonGitDirectory: creation.target.commonGitDirectory,
                commonGitIdentity: .init(device: 0, inode: 1),
                path: creation.target.path,
                branch: creation.target.branch,
                head: creation.target.head)
            let wrongApproval = SessionWorktreeFileCopy.Approval(
                target: wrongTarget,
                sourceRepositoryRoot: plan.repositoryRoot,
                sourceRootIdentity: plan.sourceRootIdentity!,
                paths: [".env.local"])
            _ = try SessionWorktreeFileCopy.execute(wrongApproval, into: worktree, destinationIdentity: destIdentity)
        }
        try rejects("sourceRootIdentity mismatch refuses copying") {
            let wrongApproval = SessionWorktreeFileCopy.Approval(
                target: creation.target,
                sourceRepositoryRoot: plan.repositoryRoot,
                sourceRootIdentity: .init(device: 0, inode: 1),
                paths: [".env.local"])
            _ = try SessionWorktreeFileCopy.execute(wrongApproval, into: worktree, destinationIdentity: destIdentity)
        }

        // Total size limit (50 MiB): six 9 MiB sparse files -> 5 copied (45 MiB), 6th rejected.
        let totalRepo = root.appendingPathComponent("total-repo")
        try initRepo(at: totalRepo)
        try Data("base\n".utf8).write(to: totalRepo.appendingPathComponent("README.md"))
        _ = try git(totalRepo, "add", ".")
        _ = try git(totalRepo, "commit", "-qm", "base")
        var totalNames: [String] = []
        for idx in 1 ... 6 {
            let name = "chunk-\(idx).env"
            try makeSparseFile(at: totalRepo.appendingPathComponent(name), size: 9 * 1024 * 1024)
            totalNames.append(name)
        }
        let totalInfo = try await service.repository(at: totalRepo.path)
        let totalCreation = try await service.prepareCreation(in: totalInfo, branch: "total-limit")
        let totalWT = try await service.create(in: totalRepo.path, branch: "total-limit", at: totalCreation.target.path)
        let totalDestID = try await service.validateSetupCheckout(totalWT, target: totalCreation.target)
        let totalPlan = SessionWorktreeFileCopy.plan(rawPaths: totalNames, in: totalInfo.root)
        try check(totalPlan.copyablePaths.count == 5, "plan caps total ready bytes at 50 MiB")
        let totalReport = try SessionWorktreeFileCopy.execute(
            .init(
                target: totalCreation.target, sourceRepositoryRoot: totalInfo.root,
                sourceRootIdentity: SessionWorktreeService.fileIdentity(totalInfo.root)!, paths: totalNames),
            into: totalWT, destinationIdentity: totalDestID)
        try check(
            totalReport.copiedCount == 5 && totalReport.skippedCount == 1
                && !FileManager.default.fileExists(atPath: URL(fileURLWithPath: totalWT.path).appendingPathComponent("chunk-6.env").path),
            "execute enforces 50 MiB total limit and leaves no partial file")

        // File count limit (>32): 34 files -> 32 copied, 2 rejected.
        var manyNames: [String] = []
        for idx in 1 ... 34 {
            let name = "many-\(idx).env"
            try Data("v=\(idx)\n".utf8).write(to: totalRepo.appendingPathComponent(name))
            manyNames.append(name)
        }
        let countCreation = try await service.prepareCreation(in: totalInfo, branch: "count-limit")
        let countWT = try await service.create(in: totalRepo.path, branch: "count-limit", at: countCreation.target.path)
        let countDestID = try await service.validateSetupCheckout(countWT, target: countCreation.target)
        let countReport = try SessionWorktreeFileCopy.execute(
            .init(
                target: countCreation.target, sourceRepositoryRoot: totalInfo.root,
                sourceRootIdentity: SessionWorktreeService.fileIdentity(totalInfo.root)!, paths: manyNames),
            into: countWT, destinationIdentity: countDestID)
        try check(countReport.copiedCount == 32 && countReport.skippedCount == 2, "execute enforces 32-file limit")
    }

    @MainActor private static func checkDetection(root: URL) async throws {
        let repo = root.appendingPathComponent("detect-repo")
        try initRepo(at: repo)
        let ignore = """
            .env
            .env.local
            .env.*.local
            .env.example
            .npmrc
            .dev.vars
            mac/Config/Local.xcconfig
            node_modules/
            .build/
            target/
            DerivedData/
            big.xcconfig
            symlink.env
            """
        try Data(ignore.utf8).write(to: repo.appendingPathComponent(".gitignore"))
        _ = try git(repo, "add", ".gitignore")
        _ = try git(repo, "commit", "-qm", "gitignore")
        for rel in [
            ".env", ".env.local", ".env.production.local", ".env.example", ".npmrc",
            ".dev.vars", "mac/Config/Local.xcconfig",
            "node_modules/.env.local", ".build/.env.local", "target/.env.local", "DerivedData/.env.local",
        ] {
            let url = repo.appendingPathComponent(rel)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("k=v\n".utf8).write(to: url)
        }
        try makeSparseFile(at: repo.appendingPathComponent("big.xcconfig"), size: SessionWorktreeFileCopy.maximumFileBytes + 1)
        try FileManager.default.createSymbolicLink(
            atPath: repo.appendingPathComponent("symlink.env").path,
            withDestinationPath: repo.appendingPathComponent(".env").path)

        let detected = await SessionWorktreeFileCopy.detectLocalConfigFiles(in: repo.path, excluding: [".npmrc"])
        let names = Set(detected.map(\.relativePath))
        try check(
            names == [".env", ".env.local", ".env.production.local", ".dev.vars", "mac/Config/Local.xcconfig"],
            "detection finds local ignored configs, respects exclusions, skips caches/examples/symlinks/oversized (got \(names))")

        // Verify truncated NUL-delimited output drops incomplete trailing filename safely.
        let truncated = await SessionWorktreeFileCopy.detectLocalConfigFiles(in: repo.path) { _ in
            GitCommandDataResult(status: 0, stdout: Data(".env\0.env.loc".utf8), stderr: "", truncated: true)
        }
        try check(truncated.map(\.relativePath) == [".env"], "detection discards incomplete trailing entry on truncated output")
    }

    @MainActor private static func applyLanguage(_ language: AppLanguage) async {
        AppLocalization.apply(language)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    @MainActor private static func checkAppKitUIAndLocalization(repo: URL) async throws {
        defer { AppLocalization.apply(.english) }
        await applyLanguage(.english)
        let service = SessionWorktreeService()
        let repository = try await service.repository(at: repo.path)
        let detected = [
            SessionWorktreeFileCopy.PlannedFile(relativePath: ".env.local", status: .ready(byteCount: 120)),
            SessionWorktreeFileCopy.PlannedFile(relativePath: "mac/Config/Local.xcconfig", status: .ready(byteCount: 48)),
        ]
        let controller = NewWorktreeSessionController(repository: repository, detectedFiles: detected)
        try check(!controller.isDetectedSectionExpanded, "detected files disclosure starts collapsed")
        try check(controller.selectedDetectedPaths().isEmpty, "all detected files start unchecked")
        let collapsedHeight = controller.alert.accessoryView?.frame.height ?? 0
        controller.detectedToggle.state = .on
        controller.detectedToggle.sendAction(controller.detectedToggle.action, to: controller.detectedToggle.target)
        let expandedHeight = controller.alert.accessoryView?.frame.height ?? 0
        try check(
            controller.isDetectedSectionExpanded && expandedHeight >= collapsedHeight + 80,
            "toggling detected disclosure expands creation sheet accessory view (\(collapsedHeight) -> \(expandedHeight))")

        await applyLanguage(.simplifiedChinese)
        try check(
            controller.detectedToggle.accessibilityLabel()?.contains("2") == true
                && controller.detectedToggle.accessibilityLabel()?.contains("复制") == true,
            "creation sheet disclosure refreshes live to zh-Hans on AppLocalization.didChange (got \(controller.detectedToggle.accessibilityLabel() ?? "nil"))"
        )

        await applyLanguage(.english)
        let creation = try await service.prepareCreation(in: repository, branch: "ui-review")
        let mixedPlan = SessionWorktreeFileCopy.Plan(
            repositoryRoot: repository.root,
            sourceRootIdentity: SessionWorktreeService.fileIdentity(repository.root),
            files: [
                .init(relativePath: ".env.local", status: .ready(byteCount: 128)),
                .init(relativePath: "missing.env", status: .missing),
                .init(relativePath: "../secret", status: .rejected(reason: "Path traversal")),
            ])
        let bothReview = NewWorktreeSessionController.makeReviewController(
            for: creation.target,
            configuration: .configured(.init(setupCommand: "echo setup", copyFiles: [".env.local"])),
            copyPlan: mixedPlan)!
        try check(
            bothReview.alert.messageText == "Apply Worktree Setup?"
                && bothReview.alert.buttons[0].title == "Skip"
                && bothReview.alert.buttons[0].keyEquivalent == "\r"
                && bothReview.alert.buttons[1].title == "Copy and Run Setup"
                && bothReview.alert.buttons[1].keyEquivalent.isEmpty
                && bothReview.alert.buttons[2].title == "Cancel"
                && bothReview.alert.buttons[2].keyEquivalent == "\u{1b}",
            "combined review sheet shows explicit titles with Skip as Return")
        await applyLanguage(.simplifiedChinese)
        try check(
            bothReview.alert.messageText == "应用工作树配置？"
                && bothReview.alert.buttons[0].title == "跳过"
                && bothReview.alert.buttons[1].title == "复制并运行初始化",
            "combined review sheet refreshes live to zh-Hans")

        await applyLanguage(.english)
        let copyOnly = NewWorktreeSessionController.makeReviewController(
            for: creation.target,
            configuration: .configured(.init(setupCommand: nil, copyFiles: [".env.local"])),
            copyPlan: mixedPlan)!
        try check(
            copyOnly.alert.messageText == "Copy Local Files to Worktree?"
                && copyOnly.alert.buttons[1].title == "Copy Files"
                && copyOnly.alert.buttons[1].isEnabled,
            "copy-only review sheet enables Copy Files when ready files exist")
        let noReadyPlan = SessionWorktreeFileCopy.Plan(
            repositoryRoot: repository.root,
            sourceRootIdentity: SessionWorktreeService.fileIdentity(repository.root),
            files: [.init(relativePath: "missing.env", status: .missing)])
        let disabledCopy = NewWorktreeSessionController.makeReviewController(
            for: creation.target,
            configuration: .configured(.init(setupCommand: nil, copyFiles: ["missing.env"])),
            copyPlan: noReadyPlan)!
        try check(!disabledCopy.alert.buttons[1].isEnabled, "copy-only review disables Copy Files when zero files are ready")
        let invalidWithLocal = NewWorktreeSessionController.makeReviewController(
            for: creation.target, configuration: .invalid, copyPlan: mixedPlan)!
        try check(
            invalidWithLocal.alert.buttons[0].title == "Skip Copying"
                && invalidWithLocal.alert.buttons[1].title == "Copy Selected Files",
            "invalid TOML with user-selected files offers explicit Skip Copying and Copy Selected Files")
        let setupOnly = NewWorktreeSessionController.makeReviewController(
            for: creation.target,
            configuration: .configured(.init(setupCommand: "echo only-setup", copyFiles: [])),
            copyPlan: nil)!
        try check(
            setupOnly.alert.messageText == "Run Worktree Setup?"
                && setupOnly.alert.buttons[0].title == "Skip Setup"
                && setupOnly.alert.buttons[1].title == "Run Setup",
            "setup-only review sheet retains original titles and buttons")
    }

    @MainActor private static func checkEndToEnd(root: URL) async throws {
        let repo = root.appendingPathComponent("e2e-repo")
        try initRepo(at: repo)
        let setupCmd = "test -f .env.local && test -f mac/Config/Local.xcconfig && cat .env.local > proof.txt"
        let toml = repo.appendingPathComponent(".zshell/worktree.toml")
        try FileManager.default.createDirectory(at: toml.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(
            "setup = \"\(setupCmd)\"\ncopy_files = [\".env.local\", \"mac/Config/Local.xcconfig\", \"tracked.txt\", \"missing.env\"]\n".utf8
        ).write(to: toml)
        try Data("ORIGINAL_TRACKED\n".utf8).write(to: repo.appendingPathComponent("tracked.txt"))
        try Data(".env.local\nmac/Config/Local.xcconfig\nproof.txt\n".utf8).write(to: repo.appendingPathComponent(".gitignore"))
        _ = try git(repo, "add", ".")
        _ = try git(repo, "commit", "-qm", "e2e base")
        try Data("API_MODE=worktree\n".utf8).write(to: repo.appendingPathComponent(".env.local"))
        try FileManager.default.createDirectory(at: repo.appendingPathComponent("mac/Config"), withIntermediateDirectories: true)
        try Data("DEVELOPMENT_TEAM = TEST123456\n".utf8).write(to: repo.appendingPathComponent("mac/Config/Local.xcconfig"))

        let service = SessionWorktreeService()
        let repository = try await service.repository(at: repo.path)
        let creation = try await service.prepareCreation(in: repository, branch: "e2e-copy")
        let config = await SessionWorktreeSetup.configuration(for: creation.target, using: service.runner)
        let copyPlan = SessionWorktreeFileCopy.plan(rawPaths: config.copyFiles, in: creation.target.repositoryRoot)

        AppSettings.shared.terminalBackend = .libghostty
        AppSettings.shared.preserveTerminalSessions = false
        let manager = TerminalManager()
        guard let project = manager.selectedProject else { throw SessionWorktreeError(message: "Missing project") }
        project.customDirectory = repo.path

        var capturedReport: SessionWorktreeFileCopy.ExecutionReport?
        var hiddenWindows: [UUID: NSWindow] = [:]
        let mounting = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { _ in
            MainActor.assumeIsolated {
                for session in project.sessions where hiddenWindows[session.id] == nil {
                    let window = NSWindow(
                        contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
                        styleMask: [.titled], backing: .buffered, defer: false)
                    window.contentView = session.surface
                    session.surface.setSurfaceVisible(true)
                    hiddenWindows[session.id] = window
                }
            }
        }
        defer {
            mounting.invalidate()
            for session in project.sessions { session.terminate() }
            for window in hiddenWindows.values { window.contentView = nil }
        }
        let session = try await manager.newWorktreeSession(
            in: project, branch: "e2e-copy", sourceDirectory: repo.path,
            approvedSetup: .init(target: creation.target, command: config.setupCommand!),
            approvedCopy: .init(
                target: creation.target,
                sourceRepositoryRoot: copyPlan.repositoryRoot,
                sourceRootIdentity: copyPlan.sourceRootIdentity!,
                paths: config.copyFiles)
        ) { report in
            capturedReport = report
        }
        defer {
            session.terminate()
        }
        let proofURL = URL(fileURLWithPath: creation.target.path).appendingPathComponent("proof.txt")
        for _ in 0 ..< 50 where !FileManager.default.fileExists(atPath: proofURL.path) {
            try await Task.sleep(for: .milliseconds(100))
        }
        try check(
            try String(contentsOf: proofURL, encoding: .utf8) == "API_MODE=worktree\n",
            "approved files are copied before setup command runs in the new worktree")
        try check(
            try String(
                contentsOf: URL(fileURLWithPath: creation.target.path).appendingPathComponent("tracked.txt"),
                encoding: .utf8) == "ORIGINAL_TRACKED\n",
            "end-to-end copy never overwrites tracked file")
        try check(
            capturedReport?.copiedCount == 2 && capturedReport?.skippedCount == 2 && capturedReport?.failedCount == 0
                && capturedReport?.hasIssues == true,
            "end-to-end copy reports 2 copied and 2 skipped (existing + missing)")
        _ = try await manager.closeWorktreeSession(session, in: project, removeWorktree: false)
        _ = await session.waitUntilTerminated()
    }

    @MainActor static func main() async {
        setbuf(stdout, nil)
        QuickTerminalOffscreen.install()
        NSApplication.shared.setActivationPolicy(.prohibited)
        var status: Int32 = 0
        do {
            let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            let tomlRepo = root.appendingPathComponent("toml-repo")
            try initRepo(at: tomlRepo)
            try await checkTOMLParsing(repo: tomlRepo)
            try checkPathValidation()
            try await checkPlanAndExecute(root: root)
            try await checkDetection(root: root)
            try await checkAppKitUIAndLocalization(repo: tomlRepo)
            try await checkEndToEnd(root: root)
            print("SessionWorktreeFileCopyTests: \(checks) checks, 0 failures")
        } catch {
            fputs("ERROR: \(error)\n", stderr)
            status = 1
        }
        exit(status)
    }
}
