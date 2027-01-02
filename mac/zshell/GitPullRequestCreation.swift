//
//  GitPullRequestCreation.swift
//  zshell
//

import Foundation

nonisolated enum GitPullRequestCLIStatus: Equatable, Sendable {
    case ready
    case missingCLI
    case notSignedIn
}

nonisolated enum GitPullRequestCreationStep: Equatable, Sendable {
    case checkingCLI
    case pushingBranch
    case creatingPullRequest
}

nonisolated enum GitPullRequestCreationError: LocalizedError, Equatable, Sendable {
    case remoteRepository
    case commandDisabled
    case notRepository
    case detachedHEAD
    case missingRemote
    case ambiguousRemote
    case missingCLI
    case notSignedIn
    case sameBranch(String)
    case invalidBaseBranch
    case invalidTitle
    case invalidBody
    case missingUpstreamRemote
    case pushFailed(String)
    case createFailed(String)
    case cancelled
    case contextChanged
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .remoteRepository:
            String(localized: "Pull requests can only be created for local repositories.")
        case .commandDisabled:
            String(localized: "Creating pull requests is disabled in Settings.")
        case .notRepository:
            String(localized: "The selected folder is not a Git repository.")
        case .detachedHEAD:
            String(localized: "Switch to a branch before creating a pull request.")
        case .missingRemote:
            String(localized: "Add a GitHub remote before creating a pull request.")
        case .ambiguousRemote:
            ProjectPullRequestState.Failure.ambiguousRemote.message
        case .missingCLI:
            ProjectPullRequestState.Failure.missingCLI.message
        case .notSignedIn:
            ProjectPullRequestState.Failure.notSignedIn.message
        case .sameBranch(let branch):
            String(
                localized: "Choose a base branch different from \(branch).",
                comment: "Shown when creating a pull request with matching head and base branches in the same repository."
            )
        case .invalidBaseBranch:
            String(localized: "Choose a valid base branch.")
        case .invalidTitle:
            String(localized: "Enter a pull request title of at most 256 characters.")
        case .invalidBody:
            String(localized: "Enter a pull request description of at most 64 KB.")
        case .missingUpstreamRemote:
            String(localized: "No remote is configured for pushing this branch.")
        case .pushFailed(let detail):
            detail.isEmpty
                ? String(localized: "Failed to push the current branch.")
                : String(
                    localized: "Failed to push branch: \(detail)",
                    comment: "Shown when pushing before creating a pull request fails. The placeholder is Git output."
                )
        case .createFailed(let detail):
            detail.isEmpty
                ? String(localized: "Failed to create pull request.")
                : String(
                    localized: "Failed to create pull request: \(detail)",
                    comment: "Shown when gh pr create fails. The placeholder is GitHub CLI output."
                )
        case .cancelled:
            String(localized: "Pull request creation was cancelled.")
        case .contextChanged:
            String(localized: "The branch or remote changed. Close this sheet and try again.")
        case .invalidResponse:
            String(localized: "GitHub CLI did not return a valid pull request URL.")
        }
    }
}

nonisolated struct GitPullRequestDraft: Equatable, Sendable {
    struct CommitSummary: Equatable, Sendable {
        let hash: String
        let subject: String
        let body: String
    }

    let context: ProjectPullRequestContext
    let targetRepository: GitHubRepository
    let headRemote: String
    let baseBranch: String
    let availableBaseBranches: [String]
    let commits: [CommitSummary]
    let title: String
    let body: String
    let hasUpstream: Bool
    let unpushedCommitCount: Int
    let uncommittedChangeCount: Int
    let cliStatus: GitPullRequestCLIStatus

    var needsPush: Bool { !hasUpstream || unpushedCommitCount > 0 }
    var hasUncommittedChanges: Bool { uncommittedChangeCount > 0 }
    var isCrossRepository: Bool { context.headRepository != targetRepository }

    var headArgument: String {
        guard isCrossRepository else { return context.headBranch }
        let owner = context.headRepository.nameWithOwner.split(separator: "/")[0]
        return "\(owner):\(context.headBranch)"
    }

    var comparisonLabel: String {
        isCrossRepository
            ? "\(headArgument) → \(targetRepository.nameWithOwner):\(baseBranch)"
            : "\(context.headBranch) → \(baseBranch)"
    }
}

nonisolated struct GitPullRequestCreationRequest: Equatable, Sendable {
    let context: ProjectPullRequestContext
    let targetRepository: GitHubRepository
    let headRemote: String
    let baseBranch: String
    let title: String
    let body: String
    let isDraft: Bool
    let pushBranch: Bool
    let needsPush: Bool
    let isRemote: Bool
    let commandEnabled: Bool
}

nonisolated struct GitPullRequestCreationResult: Equatable, Sendable {
    let url: URL
    let number: Int?
    let pushed: Bool
}

nonisolated enum GitPullRequestCreation {
    static let maxTitleLength = 256
    static let maxTitleUTF8Bytes = 1_024
    static let maxBodyBytes = 65_536
    static let maxCommitEntries = 100
    static let commandTimeout: TimeInterval = 30
    static let authTimeout: TimeInterval = 12
    static let outputLimit = 262_144

    typealias GitRunner = @Sendable ([String], String) -> GitCommandDataResult
    typealias Probe = @Sendable (String) -> GitStatusModel.BranchSnapshotResult
    typealias LocateCLI = @Sendable ([String: String]) -> URL?
    typealias CLICommand = @Sendable (URL, [String], TimeInterval, [String: String], Data?) throws -> BoundedProcessResult

    private static let defaultGitRunner: GitRunner = { args, directory in
        GitCommandRunner.runData(args, in: directory, limit: outputLimit, timeout: commandTimeout)
    }

    private static let defaultProbe: Probe = { directory in
        GitStatusModel.branchSnapshot(in: directory)
    }

    private static let defaultLocate: LocateCLI = { environment in
        ProcessRunner.resolveExecutable("gh", environment: environment)
    }

    private static let defaultCLICommand: CLICommand = { executable, arguments, timeout, environment, input in
        try BoundedProcessRunner.run(
            executableURL: executable,
            arguments: arguments,
            timeout: timeout,
            outputLimit: outputLimit,
            environment: environment,
            standardInput: input
        )
    }

    static func prepareAsync(
        in directory: String,
        selectedBaseBranch: String? = nil,
        isRemote: Bool = false,
        commandEnabled: Bool = true
    ) async -> Result<GitPullRequestDraft, GitPullRequestCreationError> {
        await withCheckedContinuation { continuation in
            GitHubPullRequestWorker.queue.addOperation {
                continuation.resume(
                    returning: prepare(
                        in: directory,
                        selectedBaseBranch: selectedBaseBranch,
                        isRemote: isRemote,
                        commandEnabled: commandEnabled
                    ))
            }
        }
    }

    static func prepare(
        in directory: String,
        selectedBaseBranch: String? = nil,
        isRemote: Bool = false,
        commandEnabled: Bool = true,
        environment: [String: String] = GitProxy.processEnvironment(inheriting: ProcessInfo.processInfo.environment),
        probe: Probe = defaultProbe,
        gitRunner: GitRunner = defaultGitRunner,
        locate: LocateCLI = defaultLocate,
        cliCommand: CLICommand = defaultCLICommand
    ) -> Result<GitPullRequestDraft, GitPullRequestCreationError> {
        guard !isRemote else { return .failure(.remoteRepository) }
        guard commandEnabled else { return .failure(.commandDisabled) }

        let snapshot: GitStatusModel.BranchSnapshot
        switch probe(directory) {
        case .notRepository:
            return .failure(.notRepository)
        case .unavailable:
            return .failure(.contextChanged)
        case .repository(let resolved):
            snapshot = resolved
        }

        guard let localBranch = snapshot.branch, !localBranch.isEmpty else {
            return .failure(.detachedHEAD)
        }

        let context: ProjectPullRequestContext
        switch ProjectPullRequestContext.resolve(snapshot) {
        case .hidden:
            return .failure(.missingRemote)
        case .ambiguous:
            return .failure(.ambiguousRemote)
        case .context(let resolved):
            context = resolved
        }

        guard let headRemote = ProjectPullRequestContext.headRemoteName(from: snapshot.configuration, branch: localBranch),
            isValidRemoteName(headRemote)
        else {
            return .failure(.missingUpstreamRemote)
        }

        let targetRepository = context.baseRepository ?? context.headRepository
        let baseRemote = baseRemoteName(from: snapshot.configuration, headRemote: headRemote, baseRepository: context.baseRepository)
        let detected = detectBaseBranches(
            in: snapshot.root,
            headBranch: context.headBranch,
            sameRepository: context.headRepository == targetRepository,
            baseRemote: baseRemote,
            gitRunner: gitRunner
        )

        let baseBranch: String
        if let selectedBaseBranch, isValidBranchName(selectedBaseBranch) {
            baseBranch = selectedBaseBranch
        } else {
            baseBranch = detected.defaultBranch
        }

        var availableBranches = detected.candidates
        if !availableBranches.contains(baseBranch), isValidBranchName(baseBranch) {
            availableBranches.append(baseBranch)
            availableBranches.sort()
        }

        let baseRef = resolveBaseReference(baseBranch: baseBranch, baseRemote: baseRemote, in: snapshot.root, gitRunner: gitRunner)
        let commits = baseRef.map { loadCommits(from: $0, in: snapshot.root, gitRunner: gitRunner) } ?? []
        let (title, body) = draftTitleAndBody(branch: context.headBranch, commits: commits)
        let (hasUpstream, unpushedCount) = upstreamState(
            baseRef: baseRef, fallbackCommitCount: commits.count, in: snapshot.root, gitRunner: gitRunner
        )
        let uncommittedCount = uncommittedChangeCount(in: snapshot.root, gitRunner: gitRunner)
        let cliStatus = checkCLIStatus(environment: environment, locate: locate, command: cliCommand)

        return .success(
            GitPullRequestDraft(
                context: context,
                targetRepository: targetRepository,
                headRemote: headRemote,
                baseBranch: baseBranch,
                availableBaseBranches: availableBranches,
                commits: commits,
                title: title,
                body: body,
                hasUpstream: hasUpstream,
                unpushedCommitCount: unpushedCount,
                uncommittedChangeCount: uncommittedCount,
                cliStatus: cliStatus
            ))
    }

    static func executeAsync(
        _ request: GitPullRequestCreationRequest,
        onStep: (@Sendable (GitPullRequestCreationStep) -> Void)? = nil
    ) async -> Result<GitPullRequestCreationResult, GitPullRequestCreationError> {
        let state = TaskCancellationState()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                GitHubPullRequestWorker.queue.addOperation {
                    continuation.resume(
                        returning: execute(
                            request,
                            isCancelled: { state.isCancelled },
                            onStep: onStep
                        ))
                }
            }
        } onCancel: {
            state.cancel()
        }
    }

    static func execute(
        _ request: GitPullRequestCreationRequest,
        environment: [String: String] = GitProxy.processEnvironment(inheriting: ProcessInfo.processInfo.environment),
        probe: Probe = defaultProbe,
        gitRunner: GitRunner = defaultGitRunner,
        locate: LocateCLI = defaultLocate,
        cliCommand: CLICommand = defaultCLICommand,
        isCancelled: @Sendable () -> Bool = { Task.isCancelled },
        onStep: (@Sendable (GitPullRequestCreationStep) -> Void)? = nil
    ) -> Result<GitPullRequestCreationResult, GitPullRequestCreationError> {
        if let error = validate(request) { return .failure(error) }
        if isCancelled() { return .failure(.cancelled) }

        guard verifyContext(request.context, probe: probe) else {
            return .failure(.contextChanged)
        }

        // Check CLI installation and authentication before pushing so we never
        // mutate a remote just to learn gh is unavailable or signed out.
        onStep?(.checkingCLI)
        let cliEnvironment = GitHubPullRequestWorker.processEnvironment(environment)
        guard let executable = locate(cliEnvironment) else {
            return .failure(.missingCLI)
        }
        switch verifyAuthenticated(executable: executable, environment: cliEnvironment, command: cliCommand) {
        case .ready:
            break
        case .missingCLI:
            return .failure(.missingCLI)
        case .notSignedIn:
            return .failure(.notSignedIn)
        }

        if isCancelled() { return .failure(.cancelled) }

        var pushed = false
        if request.pushBranch && request.needsPush {
            guard isValidRemoteName(request.headRemote) else {
                return .failure(.missingUpstreamRemote)
            }
            guard verifyContext(request.context, probe: probe) else {
                return .failure(.contextChanged)
            }
            onStep?(.pushingBranch)
            let refspec = "refs/heads/\(request.context.localBranch):refs/heads/\(request.context.headBranch)"
            let pushResult = gitRunner(["push", "-u", "--", request.headRemote, refspec], request.context.root)
            if isCancelled() || pushResult.status == -3 {
                return .failure(.cancelled)
            }
            guard pushResult.status == 0 else {
                let detail = sanitizedOutput(
                    pushResult.stderr.isEmpty ? String(decoding: pushResult.stdout, as: UTF8.self) : pushResult.stderr)
                return .failure(.pushFailed(detail))
            }
            pushed = true
        }

        if isCancelled() { return .failure(.cancelled) }
        guard verifyContext(request.context, probe: probe) else {
            return .failure(.contextChanged)
        }

        onStep?(.creatingPullRequest)
        let trimmedTitle = request.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let headArgument: String
        if request.context.headRepository == request.targetRepository {
            headArgument = request.context.headBranch
        } else {
            let owner = request.context.headRepository.nameWithOwner.split(separator: "/")[0]
            headArgument = "\(owner):\(request.context.headBranch)"
        }
        var arguments = [
            "pr", "create",
            "--repo", request.targetRepository.nameWithOwner,
            "--base", request.baseBranch,
            "--head", headArgument,
            "--title", trimmedTitle,
            "--body-file", "-",
        ]
        if request.isDraft {
            arguments.append("--draft")
        }

        // Feed the PR body over stdin with `--body-file -` so arbitrary quotes,
        // newlines, and Markdown never touch a shell or leave stray temp files.
        let bodyData = Data(request.body.utf8)
        let result: BoundedProcessResult
        do {
            result = try cliCommand(executable, arguments, commandTimeout, cliEnvironment, bodyData)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch {
            return .failure(.createFailed(sanitizedOutput(error.localizedDescription)))
        }

        if isCancelled() { return .failure(.cancelled) }
        if result.timedOut {
            return .failure(.createFailed(String(localized: "GitHub CLI timed out.")))
        }
        if result.terminationStatus == 4 {
            return .failure(.notSignedIn)
        }
        guard result.terminationStatus == 0 else {
            let detail = sanitizedOutput(result.output.stderr.isEmpty ? result.output.stdout : result.output.stderr)
            return .failure(.createFailed(detail))
        }
        guard !result.output.wasTruncated,
            let parsed = parsePullRequestURL(from: result.output.stdout, repository: request.targetRepository)
        else {
            return .failure(.invalidResponse)
        }
        return .success(GitPullRequestCreationResult(url: parsed.url, number: parsed.number, pushed: pushed))
    }

    static func validate(_ request: GitPullRequestCreationRequest) -> GitPullRequestCreationError? {
        guard !request.isRemote else { return .remoteRepository }
        guard request.commandEnabled else { return .commandDisabled }
        guard !request.context.localBranch.isEmpty, isValidBranchName(request.context.headBranch) else {
            return .detachedHEAD
        }
        guard isValidBranchName(request.baseBranch) else {
            return .invalidBaseBranch
        }
        // A fork may legitimately open a PR from owner:main into upstream:main;
        // only same-repository head == base is impossible on GitHub.
        if request.context.headRepository == request.targetRepository,
            request.baseBranch == request.context.headBranch
        {
            return .sameBranch(request.context.headBranch)
        }
        guard isValidTitle(request.title) else {
            return .invalidTitle
        }
        guard isValidBody(request.body) else {
            return .invalidBody
        }
        return nil
    }

    static func isValidTitle(_ title: String) -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
            trimmed.count <= maxTitleLength,
            trimmed.utf8.count <= maxTitleUTF8Bytes,
            !trimmed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { return false }
        return true
    }

    static func isValidBody(_ body: String) -> Bool {
        body.utf8.count <= maxBodyBytes && !body.utf8.contains(0)
    }

    static func isValidBranchName(_ branch: String) -> Bool {
        guard !branch.isEmpty,
            branch.utf8.count <= 255,
            !branch.hasPrefix("-"),
            !branch.hasPrefix("/"),
            !branch.hasSuffix("/"),
            !branch.hasSuffix("."),
            !branch.hasSuffix(".lock"),
            branch != "HEAD",
            !branch.contains(".."),
            !branch.contains("@{"),
            !branch.contains("//"),
            !branch.contains("\\"),
            !branch.contains(where: \.isWhitespace),
            !branch.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
            !branch.contains(where: { ["~", "^", ":", "?", "*", "["].contains($0) })
        else { return false }
        return true
    }

    static func isValidRemoteName(_ remote: String) -> Bool {
        !remote.isEmpty
            && remote.utf8.count <= 255
            && !remote.hasPrefix("-")
            && !remote.contains(where: \.isWhitespace)
            && !remote.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }

    static func parsePullRequestURL(from output: String, repository: GitHubRepository) -> (url: URL, number: Int)? {
        let lines = output.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let candidate = lines.last,
            candidate.utf8.count <= 2_048,
            let components = URLComponents(string: candidate),
            components.scheme == "https",
            components.host?.lowercased() == "github.com",
            components.user == nil,
            components.password == nil,
            components.port == nil,
            components.query == nil,
            components.fragment == nil,
            let url = components.url
        else { return nil }
        let parts = components.path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 4,
            parts[2] == "pull",
            let parsedRepo = GitHubRepository("\(parts[0])/\(parts[1])"),
            parsedRepo == repository,
            let number = Int(parts[3]), number > 0
        else { return nil }
        return (url, number)
    }

    static func draftTitleAndBody(branch: String, commits: [GitPullRequestDraft.CommitSummary]) -> (title: String, body: String) {
        if commits.count == 1 {
            let commit = commits[0]
            let title = sanitizeTitle(commit.subject, fallback: humanizeBranchName(branch))
            let body = clampBody(commit.body.trimmingCharacters(in: .whitespacesAndNewlines))
            return (title, body)
        }
        let title = sanitizeTitle(humanizeBranchName(branch), fallback: commits.first?.subject ?? branch)
        guard !commits.isEmpty else { return (title, "") }
        let bullets = commits.reversed().compactMap { commit -> String? in
            let subject = commit.subject.trimmingCharacters(in: .whitespacesAndNewlines)
            return subject.isEmpty ? nil : "- \(subject)"
        }
        let body = clampBody(bullets.joined(separator: "\n"))
        return (title, body)
    }

    static func humanizeBranchName(_ branch: String) -> String {
        var name = branch
        for prefix in [
            "feat/", "feature/", "fix/", "bugfix/", "hotfix/", "chore/", "docs/", "refactor/", "perf/", "test/", "ci/", "build/",
        ] {
            if name.lowercased().hasPrefix(prefix), name.count > prefix.count {
                name = String(name.dropFirst(prefix.count))
                break
            }
        }
        let words = name.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "/", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
        guard !words.isEmpty else { return branch }
        var sentence = words.joined(separator: " ")
        if let first = sentence.first {
            sentence.replaceSubrange(sentence.startIndex ... sentence.startIndex, with: first.uppercased())
        }
        return sentence
    }

    private static func sanitizeTitle(_ raw: String, fallback: String) -> String {
        func clean(_ value: String) -> String {
            let stripped = String(value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
                .trimmingCharacters(in: .whitespacesAndNewlines)
            var bounded = String(stripped.prefix(maxTitleLength))
            while bounded.utf8.count > maxTitleUTF8Bytes {
                bounded.removeLast()
            }
            return bounded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let primary = clean(raw)
        if !primary.isEmpty { return primary }
        return clean(fallback)
    }

    private static func clampBody(_ raw: String) -> String {
        let stripped = raw.replacingOccurrences(of: "\0", with: "")
        guard stripped.utf8.count > maxBodyBytes else { return stripped }
        var result = stripped
        while result.utf8.count > maxBodyBytes {
            result.removeLast()
        }
        return result
    }

    private static func sanitizedOutput(_ raw: String) -> String {
        let cleaned = raw.replacingOccurrences(of: "\0", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > 400 else { return cleaned }
        return String(cleaned.prefix(400))
    }

    private static func verifyContext(_ expected: ProjectPullRequestContext, probe: Probe) -> Bool {
        guard case .repository(let currentSnapshot) = probe(expected.root),
            case .context(let currentContext) = ProjectPullRequestContext.resolve(currentSnapshot)
        else { return false }
        return currentContext == expected
    }

    private static func checkCLIStatus(
        environment: [String: String],
        locate: LocateCLI,
        command: CLICommand
    ) -> GitPullRequestCLIStatus {
        let cliEnvironment = GitHubPullRequestWorker.processEnvironment(environment)
        guard let executable = locate(cliEnvironment) else { return .missingCLI }
        return verifyAuthenticated(executable: executable, environment: cliEnvironment, command: command)
    }

    private static func verifyAuthenticated(
        executable: URL,
        environment: [String: String],
        command: CLICommand
    ) -> GitPullRequestCLIStatus {
        do {
            let result = try command(executable, ["auth", "status", "--hostname", "github.com"], authTimeout, environment, nil)
            if result.timedOut { return .notSignedIn }
            return result.terminationStatus == 0 ? .ready : .notSignedIn
        } catch {
            return .notSignedIn
        }
    }

    private static func baseRemoteName(
        from configuration: [String: [String]],
        headRemote: String,
        baseRepository: GitHubRepository?
    ) -> String {
        let names = configuration.keys
            .filter { $0.hasPrefix("remote.") && $0.hasSuffix(".url") }
            .map { String($0.dropFirst(7).dropLast(4)) }
            .sorted()
        guard let baseRepository else { return headRemote }
        if let resolved = names.first(where: { configuration["remote.\($0).gh-resolved"]?.last == "base" }) {
            return resolved
        }
        if names.contains("upstream"),
            configuration["remote.upstream.url"]?.first.flatMap(GitHubRepository.remote) == baseRepository
        {
            return "upstream"
        }
        if let matching = names.first(where: {
            configuration["remote.\($0).url"]?.first.flatMap(GitHubRepository.remote) == baseRepository
        }) {
            return matching
        }
        return headRemote
    }

    private static func detectBaseBranches(
        in root: String,
        headBranch: String,
        sameRepository: Bool,
        baseRemote: String,
        gitRunner: GitRunner
    ) -> (defaultBranch: String, candidates: [String]) {
        var symbolicDefault: String?
        if isValidRemoteName(baseRemote) {
            let ref = "refs/remotes/\(baseRemote)/HEAD"
            let result = gitRunner(["symbolic-ref", "--quiet", ref], root)
            if result.status == 0 {
                let target = String(decoding: result.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                let prefix = "refs/remotes/\(baseRemote)/"
                if target.hasPrefix(prefix) {
                    let branch = String(target.dropFirst(prefix.count))
                    if isValidBranchName(branch) { symbolicDefault = branch }
                }
            }
        }

        var branches = Set<String>()
        let localResult = gitRunner(["for-each-ref", "--format=%(refname:short)", "refs/heads"], root)
        if localResult.status == 0 {
            for line in String(decoding: localResult.stdout, as: UTF8.self).split(whereSeparator: \.isNewline) {
                let name = String(line)
                if isValidBranchName(name) { branches.insert(name) }
            }
        }

        if isValidRemoteName(baseRemote) {
            let remotePrefix = "refs/remotes/\(baseRemote)/"
            let remoteResult = gitRunner(["for-each-ref", "--format=%(refname)", remotePrefix], root)
            if remoteResult.status == 0 {
                for line in String(decoding: remoteResult.stdout, as: UTF8.self).split(whereSeparator: \.isNewline) {
                    let full = String(line)
                    guard full.hasPrefix(remotePrefix) else { continue }
                    let name = String(full.dropFirst(remotePrefix.count))
                    if name != "HEAD", isValidBranchName(name) { branches.insert(name) }
                }
            }
        }

        let sorted = branches.sorted()
        let allowed = sameRepository ? sorted.filter { $0 != headBranch } : sorted
        let chosen: String
        if let symbolicDefault, (!sameRepository || symbolicDefault != headBranch) {
            chosen = symbolicDefault
        } else if let common = ["main", "master", "develop", "trunk"].first(where: { allowed.contains($0) }) {
            chosen = common
        } else if let first = allowed.first {
            chosen = first
        } else if let symbolicDefault {
            chosen = symbolicDefault
        } else {
            chosen = sorted.first ?? "main"
        }

        var orderedCandidates = allowed
        if orderedCandidates.isEmpty {
            orderedCandidates = sorted.isEmpty ? [chosen] : sorted
        }
        return (chosen, orderedCandidates)
    }

    private static func resolveBaseReference(baseBranch: String, baseRemote: String, in root: String, gitRunner: GitRunner) -> String? {
        if isValidRemoteName(baseRemote) {
            let remoteRef = "refs/remotes/\(baseRemote)/\(baseBranch)"
            if gitRunner(["show-ref", "--verify", "--quiet", remoteRef], root).status == 0 {
                return remoteRef
            }
        }
        let localRef = "refs/heads/\(baseBranch)"
        if gitRunner(["show-ref", "--verify", "--quiet", localRef], root).status == 0 {
            return localRef
        }
        return nil
    }

    private static func loadCommits(
        from baseRef: String,
        in root: String,
        gitRunner: GitRunner
    ) -> [GitPullRequestDraft.CommitSummary] {
        let result = gitRunner(
            [
                "log", "--no-show-signature", "-n", String(maxCommitEntries),
                "--pretty=format:%H%x1f%s%x1f%b%x1e",
                "\(baseRef)..HEAD",
            ],
            root
        )
        guard result.status == 0 else { return [] }
        let raw = String(decoding: result.stdout, as: UTF8.self)
        var commits: [GitPullRequestDraft.CommitSummary] = []
        for record in raw.split(separator: "\u{1e}") {
            let trimmedRecord = record.trimmingCharacters(in: CharacterSet.newlines)
            guard !trimmedRecord.isEmpty else { continue }
            let fields = trimmedRecord.split(separator: "\u{1f}", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count >= 2 else { continue }
            let hash = String(fields[0]).trimmingCharacters(in: .whitespacesAndNewlines)
            let subject = String(fields[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let body = fields.count > 2 ? String(fields[2]).trimmingCharacters(in: .whitespacesAndNewlines) : ""
            commits.append(GitPullRequestDraft.CommitSummary(hash: hash, subject: subject, body: body))
        }
        return commits
    }

    private static func upstreamState(
        baseRef: String?,
        fallbackCommitCount: Int,
        in root: String,
        gitRunner: GitRunner
    ) -> (hasUpstream: Bool, unpushedCount: Int) {
        let upstream = gitRunner(["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"], root)
        if upstream.status == 0,
            !String(decoding: upstream.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            let countResult = gitRunner(["rev-list", "--count", "@{upstream}..HEAD"], root)
            let count =
                countResult.status == 0
                ? Int(String(decoding: countResult.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
                : 0
            return (true, max(0, count))
        }
        if let baseRef {
            let countResult = gitRunner(["rev-list", "--count", "\(baseRef)..HEAD"], root)
            if countResult.status == 0,
                let count = Int(String(decoding: countResult.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
            {
                return (false, max(0, count))
            }
        }
        return (false, max(0, fallbackCommitCount))
    }

    private static func uncommittedChangeCount(in root: String, gitRunner: GitRunner) -> Int {
        let result = gitRunner(["status", "--porcelain=v1", "-z", "--untracked-files=normal"], root)
        guard result.status == 0 else { return 0 }
        let entries = result.stdout.split(separator: 0x00, omittingEmptySubsequences: true)
        var count = 0
        var index = 0
        while index < entries.count {
            let record = entries[index]
            count += 1
            // Porcelain -z emits an extra source path field for renames and copies.
            if record.count >= 2 {
                let first = record[record.startIndex]
                let second = record[record.index(after: record.startIndex)]
                if first == UInt8(ascii: "R") || first == UInt8(ascii: "C")
                    || second == UInt8(ascii: "R") || second == UInt8(ascii: "C")
                {
                    index += 1
                }
            }
            index += 1
        }
        return count
    }

    private final class TaskCancellationState: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }
}
