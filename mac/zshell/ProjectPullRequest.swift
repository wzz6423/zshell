import Combine
import Darwin
import Foundation

nonisolated struct GitHubRepository: Hashable, Sendable {
    let nameWithOwner: String

    init?(_ nameWithOwner: String) {
        let parts = nameWithOwner.split(separator: "/", omittingEmptySubsequences: false)
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && $0.count <= 100 }),
            parts.allSatisfy({ $0.unicodeScalars.allSatisfy(allowed.contains) }),
            !parts.contains("."), !parts.contains("..")
        else { return nil }
        self.nameWithOwner = nameWithOwner.lowercased()
    }

    static func remote(_ value: String) -> GitHubRepository? {
        guard value.count <= 4_096, !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let path: String
        if let components = URLComponents(string: value),
            let scheme = components.scheme, ["https", "http", "ssh", "git"].contains(scheme),
            let host = components.host?.lowercased(), ["github.com", "ssh.github.com"].contains(host),
            components.query == nil, components.fragment == nil
        {
            path = components.path
        } else if let colon = value.firstIndex(of: ":") {
            let host = value[..<colon].split(separator: "@").last?.lowercased()
            guard host == "github.com" else { return nil }
            path = String(value[value.index(after: colon)...])
        } else {
            return nil
        }
        var name = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if name.hasSuffix(".git") { name.removeLast(4) }
        return GitHubRepository(name)
    }
}

nonisolated struct ProjectPullRequest: Equatable, Sendable {
    enum Status: String, Sendable {
        case open = "OPEN", draft = "DRAFT", merged = "MERGED", closed = "CLOSED"

        var label: String {
            switch self {
            case .open: String(localized: "Open PR")
            case .draft: String(localized: "Draft PR")
            case .merged: String(localized: "Merged PR")
            case .closed: String(localized: "Closed PR")
            }
        }
    }

    let number: Int
    let status: Status
    let url: URL
    let headOID: String?
    let checks: ProjectPullRequestChecks

    init(number: Int, status: Status, url: URL, headOID: String? = nil, checks: ProjectPullRequestChecks = .unavailable) {
        self.number = number
        self.status = status
        self.url = url
        self.headOID = headOID
        self.checks = checks
    }

    var checksURL: URL { url.appendingPathComponent("checks") }
}

nonisolated struct ProjectPullRequestCheck: Equatable, Sendable {
    enum Status: Int, Sendable {
        case failed, pending, cancelled, unknown, passed, neutral, skipped

        var label: String {
            switch self {
            case .failed: String(localized: "Failed")
            case .pending: String(localized: "Pending")
            case .cancelled: String(localized: "Cancelled")
            case .unknown: String(localized: "Unknown")
            case .passed: String(localized: "Passed")
            case .neutral: String(localized: "Neutral")
            case .skipped: String(localized: "Skipped")
            }
        }
    }

    let name: String
    let status: Status
    let url: URL?
}

nonisolated enum ProjectPullRequestChecks: Equatable, Sendable {
    case unavailable, loaded([ProjectPullRequestCheck])

    var status: ProjectPullRequestCheck.Status? {
        guard case .loaded(let checks) = self else { return nil }
        return checks.first?.status
    }
}

nonisolated enum ProjectPullRequestState: Equatable, Sendable {
    enum Failure: Equatable, Sendable {
        case missingCLI, notSignedIn, unavailable, ambiguousRemote

        var message: String {
            switch self {
            case .missingCLI: String(localized: "Install GitHub CLI (gh).")
            case .notSignedIn: String(localized: "Sign in with gh auth login.")
            case .unavailable: String(localized: "Check your connection and refresh.")
            case .ambiguousRemote: String(localized: "Set the branch upstream or a default GitHub remote.")
            }
        }
    }

    case hidden, loading, none
    case pullRequest(ProjectPullRequest)
    case failed(Failure)

    var label: String {
        switch self {
        case .hidden: ""
        case .loading: String(localized: "Checking PR…")
        case .none: String(localized: "No PR")
        case .pullRequest(let pr): "#\(pr.number) · \(pr.status.label)"
        case .failed: String(localized: "PR unavailable")
        }
    }

    var help: String {
        switch self {
        case .failed(let failure): failure.message
        default: label
        }
    }
}

nonisolated struct ProjectPullRequestContext: Hashable, Sendable {
    let root: String
    let gitDirectory: String
    let localBranch: String
    let headBranch: String
    let headRepository: GitHubRepository
    let baseRepository: GitHubRepository?

    enum Resolution: Sendable {
        case context(ProjectPullRequestContext), hidden, ambiguous
    }

    static func headRemoteName(from config: [String: [String]], branch: String) -> String? {
        func value(_ key: String) -> String? { config[key]?.last }
        let names = config.keys.filter { $0.hasPrefix("remote.") && $0.hasSuffix(".url") }
            .map { String($0.dropFirst(7).dropLast(4)) }.sorted()
        guard !names.isEmpty else { return nil }
        func repository(_ remote: String) -> GitHubRepository? {
            config["remote.\(remote).url"]?.first.flatMap(GitHubRepository.remote)
        }
        let tracking = value("branch.\(branch).remote")
        let push = value("branch.\(branch).pushremote") ?? value("remote.pushdefault")
        if let selected = push ?? tracking, selected != "." {
            return selected
        } else if names.contains("origin") {
            return "origin"
        } else if names.count == 1 {
            return names[0]
        } else if Set(names.compactMap(repository)).count == 1,
            names.allSatisfy({ repository($0) != nil })
        {
            return names[0]
        } else {
            return nil
        }
    }

    static func resolve(_ snapshot: GitStatusModel.BranchSnapshot) -> Resolution {
        guard let branch = snapshot.branch, !branch.isEmpty else { return .hidden }
        let config = snapshot.configuration
        func value(_ key: String) -> String? { config[key]?.last }
        let names = config.keys.filter { $0.hasPrefix("remote.") && $0.hasSuffix(".url") }
            .map { String($0.dropFirst(7).dropLast(4)) }.sorted()
        guard !names.isEmpty else { return .hidden }
        func repository(_ remote: String) -> GitHubRepository? {
            config["remote.\(remote).url"]?.first.flatMap(GitHubRepository.remote)
        }
        let tracking = value("branch.\(branch).remote")
        let push = value("branch.\(branch).pushremote") ?? value("remote.pushdefault")
        let resolved = names.filter { value("remote.\($0).gh-resolved") == "base" }
        guard resolved.count <= 1 else { return .ambiguous }
        guard let headRemote = headRemoteName(from: config, branch: branch) else { return .ambiguous }
        guard let headRepository = repository(headRemote) else { return .hidden }
        let base: GitHubRepository?
        if let name = resolved.first {
            guard let selected = repository(name) else { return .hidden }
            base = selected
        } else {
            base = names.contains("upstream") ? repository("upstream") : nil
        }
        let merge = value("branch.\(branch).merge")
        let headBranch =
            push == nil && headRemote == tracking && merge?.hasPrefix("refs/heads/") == true
            ? String(merge!.dropFirst("refs/heads/".count)) : branch
        return .context(
            ProjectPullRequestContext(
                root: snapshot.root, gitDirectory: snapshot.gitDirectory,
                localBranch: branch, headBranch: headBranch, headRepository: headRepository, baseRepository: base))
    }
}

nonisolated enum GitHubPullRequestWorker {
    typealias Command = @Sendable (URL, [String], TimeInterval, [String: String]) throws -> BoundedProcessResult
    static let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "sh.zshell.pull-requests"
        queue.qualityOfService = .utility
        queue.maxConcurrentOperationCount = 2
        return queue
    }()

    static func lookup(_ context: ProjectPullRequestContext) async -> ProjectPullRequestState {
        await withCheckedContinuation { continuation in
            queue.addOperation { continuation.resume(returning: query(context)) }
        }
    }

    static func query(
        _ context: ProjectPullRequestContext,
        environment: [String: String] = GitProxy.processEnvironment(inheriting: ProcessInfo.processInfo.environment),
        locate: @Sendable ([String: String]) -> URL? = { ProcessRunner.resolveExecutable("gh", environment: $0) },
        command: Command = {
            try BoundedProcessRunner.run(
                executableURL: $0, arguments: $1, timeout: $2,
                outputLimit: 262_144, environment: $3)
        }
    ) -> ProjectPullRequestState {
        let environment = processEnvironment(environment)
        guard let executable = locate(environment) else { return .failed(.missingCLI) }
        let deadline = Date().addingTimeInterval(12)
        func run(_ arguments: [String]) throws -> Data {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { throw QueryFailure.unavailable }
            let result = try command(executable, arguments, remaining, environment)
            guard !result.timedOut, !result.output.wasTruncated else { throw QueryFailure.unavailable }
            if result.terminationStatus == 4 { throw QueryFailure.notSignedIn }
            guard result.terminationStatus == 0 else { throw QueryFailure.unavailable }
            return Data(result.output.stdout.utf8)
        }
        return query(context, run: run)
    }

    static func processEnvironment(_ inherited: [String: String]) -> [String: String] {
        var environment = inherited
        let path = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }.map(String.init)
        environment["PATH"] = (path + ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]).joined(separator: ":")
        for key in ["GH_DEBUG", "GH_REPO", "ZSHELL_CLI_STATE", "ZSHELL_CLI_TOKEN"] { environment.removeValue(forKey: key) }
        environment["GH_HOST"] = "github.com"
        environment["GH_PROMPT_DISABLED"] = "1"
        environment["GH_NO_UPDATE_NOTIFIER"] = "1"
        environment["GH_NO_EXTENSION_UPDATE_NOTIFIER"] = "1"
        environment["GH_PAGER"] = "/bin/cat"
        return environment
    }

    private static func query(_ context: ProjectPullRequestContext, run: ([String]) throws -> Data) -> ProjectPullRequestState {
        func load(_ repository: GitHubRepository) throws -> RepositoryResponse.Repository {
            let parts = repository.nameWithOwner.split(separator: "/")
            let data = try run([
                "api", "graphql", "--hostname", "github.com",
                "-f", "query=" + queryText, "-f", "owner=" + parts[0], "-f", "name=" + parts[1],
                "-f", "branch=" + context.headBranch,
            ])
            guard let response = try? JSONDecoder().decode(RepositoryResponse.self, from: data),
                response.errors?.isEmpty != false, let repository = response.data?.repository
            else {
                throw QueryFailure.unavailable
            }
            return repository
        }
        func filtered(_ repository: GitHubRepository, state: String) throws -> RepositoryResponse.Repository.PullRequest? {
            let owner = context.headRepository.nameWithOwner.split(separator: "/")[0]
            var selected: RepositoryResponse.Repository.PullRequest?
            for page in 1 ... 10 {
                let data = try run([
                    "api", "repos/\(repository.nameWithOwner)/pulls", "--hostname", "github.com",
                    "--method", "GET", "-f", "head=\(owner):\(context.headBranch)", "-f", "state=" + state,
                    "-f", "sort=updated", "-f", "direction=desc", "-F", "per_page=50", "-F", "page=\(page)",
                    "--jq", filteredFields,
                ])
                guard let nodes = try? JSONDecoder().decode([RepositoryResponse.Repository.PullRequest].self, from: data) else {
                    throw QueryFailure.unavailable
                }
                for node in nodes where node.matches(context, in: repository) {
                    if selected == nil || node.updatedAt > selected!.updatedAt
                        || (node.updatedAt == selected!.updatedAt && node.number > selected!.number)
                    {
                        selected = node
                    }
                }
                if nodes.count < 50 { return selected }
                if let selected, let last = nodes.last, last.updatedAt < selected.updatedAt { return selected }
            }
            throw QueryFailure.unavailable
        }
        func matches(_ response: RepositoryResponse.Repository, in repository: GitHubRepository) throws -> [RepositoryResponse.Repository
            .PullRequest]
        {
            guard response.pullRequests.pageInfo.hasNextPage else { return response.matches(context, in: repository) }
            // REST filters the head owner before paging, so popular branches
            // do not require scanning every unrelated fork in the repository.
            if let open = try filtered(repository, state: "open") { return [open] }
            return try filtered(repository, state: "closed").map { [$0] } ?? []
        }
        do {
            let base = context.baseRepository ?? context.headRepository
            let response = try load(base)
            var candidates = try matches(response, in: base).map { Candidate(request: $0, base: base) }
            if base != context.headRepository {
                candidates += try matches(load(context.headRepository), in: context.headRepository)
                    .map { Candidate(request: $0, base: context.headRepository) }
            } else if context.baseRepository == nil, let parent = response.parent,
                let parentRepository = GitHubRepository(parent.nameWithOwner), parentRepository != base
            {
                candidates += try matches(load(parentRepository), in: parentRepository)
                    .map { Candidate(request: $0, base: parentRepository) }
            }
            let selected = candidates.sorted {
                let lhs = $0.request, rhs = $1.request
                let lhsOpen = lhs.state == "OPEN", rhsOpen = rhs.state == "OPEN"
                if lhsOpen != rhsOpen { return lhsOpen }
                if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                return lhs.number > rhs.number
            }.first
            guard let selected, let status = ProjectPullRequest.Status(rawValue: selected.request.state),
                let url = URL(string: selected.request.url)
            else { return .none }
            return .pullRequest(
                ProjectPullRequest(
                    number: selected.request.number, status: status == .open && selected.request.isDraft ? .draft : status,
                    url: url, headOID: selected.request.headRefOid, checks: loadChecks(selected, context: context, run: run)))
        } catch QueryFailure.notSignedIn { return .failed(.notSignedIn) } catch { return .failed(.unavailable) }
    }

    private static func loadChecks(
        _ selected: Candidate, context: ProjectPullRequestContext, run: ([String]) throws -> Data
    ) -> ProjectPullRequestChecks {
        let request = selected.request
        guard let head = request.headRefOid, head.utf8.count == 40,
            head.utf8.allSatisfy({ (48 ... 57).contains($0) || (97 ... 102).contains($0) })
        else { return .unavailable }
        let parts = selected.base.nameWithOwner.split(separator: "/")
        var checks: [ProjectPullRequestCheck] = []
        var cursor: String?
        var seenCursors: Set<String> = []
        for _ in 0 ..< 5 {
            var arguments = [
                "api", "graphql", "--hostname", "github.com",
                "-f", "query=" + checksQuery, "-f", "owner=" + parts[0], "-f", "name=" + parts[1],
                "-F", "number=\(request.number)",
            ]
            if let cursor { arguments += ["-f", "cursor=" + cursor] }
            guard let data = try? run(arguments), let response = try? JSONDecoder().decode(ChecksResponse.self, from: data),
                response.errors?.isEmpty != false, let current = response.data?.repository?.pullRequest,
                current.number == request.number, current.url == request.url,
                current.headRefName == request.headRefName, current.headRefOid == head,
                current.headRepository.flatMap({ GitHubRepository($0.nameWithOwner) }) == context.headRepository,
                let commits = current.commits.nodes, commits.count == 1, let commit = commits.first?.commit, commit.oid == head
            else { return .unavailable }
            guard let connection = commit.statusCheckRollup?.contexts else {
                return cursor == nil ? .loaded([]) : .unavailable
            }
            checks += connection.nodes.map {
                $0.check(url: validatedCheckURL($0.permalink ?? $0.targetUrl, for: selected, head: context.headRepository))
            }
            if !connection.pageInfo.hasNextPage {
                return .loaded(checks.sorted { $0.status.rawValue < $1.status.rawValue })
            }
            guard let next = connection.pageInfo.endCursor, !next.isEmpty, next.utf8.count <= 1_024,
                seenCursors.insert(next).inserted
            else { return .unavailable }
            cursor = next
        }
        return .unavailable
    }

    private static func validatedCheckURL(_ raw: String?, for selected: Candidate, head: GitHubRepository) -> URL? {
        guard let raw, raw.utf8.count <= 2_048, let url = URLComponents(string: raw),
            url.scheme == "https", url.host?.lowercased() == "github.com", url.user == nil,
            url.password == nil, url.port == nil, url.fragment == nil
        else { return nil }
        let path = url.percentEncodedPath.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        guard path.count >= 4, let repository = GitHubRepository(path.prefix(2).joined(separator: "/")),
            repository == selected.base || repository == head
        else { return nil }
        func numericID(_ value: Substring) -> Bool {
            !value.isEmpty && value.utf8.allSatisfy { (48 ... 57).contains($0) }
        }
        // GitHub's own run permalink avoids navigating to an external provider.
        switch Array(path.dropFirst(2)) {
        case let parts where parts.starts(with: ["actions", "runs"]):
            guard url.query == nil, parts.count == 3 || parts.count == 5, numericID(parts[2]),
                parts.count == 3 || (parts[3] == "job" && numericID(parts[4]))
            else { return nil }
        case let parts where parts.count == 2 && parts[0] == "runs":
            guard url.query == nil, numericID(parts[1]) else { return nil }
        case ["pull", Substring(String(selected.request.number)), "checks"] where repository == selected.base:
            guard let items = url.queryItems, items.count == 1, items[0].name == "check_run_id",
                let value = items[0].value, numericID(Substring(value))
            else { return nil }
        default:
            return nil
        }
        return url.url
    }

    private enum QueryFailure: Error { case notSignedIn, unavailable }
    private struct Candidate {
        let request: RepositoryResponse.Repository.PullRequest
        let base: GitHubRepository
    }
    private static let queryText = """
        query($owner:String!,$name:String!,$branch:String!){repository(owner:$owner,name:$name){
        parent{nameWithOwner} pullRequests(headRefName:$branch,states:[OPEN,MERGED,CLOSED],first:50,
        orderBy:{field:UPDATED_AT,direction:DESC}){pageInfo{hasNextPage} nodes{number url state isDraft
        headRefName headRefOid headRepository{nameWithOwner} updatedAt}}}}
        """
    private static let filteredFields = """
        [.[] | {number,url:.html_url,state:(if .state == "open" then "OPEN" elif .merged_at != null then "MERGED" else "CLOSED" end),
        isDraft:(.draft // false),headRefName:.head.ref,headRefOid:.head.sha,
        headRepository:(if .head.repo then {nameWithOwner:.head.repo.full_name} else null end),updatedAt:.updated_at}]
        """
    private static let checksQuery = """
        query($owner:String!,$name:String!,$number:Int!,$cursor:String){repository(owner:$owner,name:$name){
          pullRequest(number:$number){number url headRefName headRefOid headRepository{nameWithOwner}
            commits(last:1){nodes{commit{oid statusCheckRollup{contexts(first:100,after:$cursor){
              pageInfo{hasNextPage endCursor}
              nodes{
                ... on CheckRun{name status conclusion permalink checkSuite{workflowRun{workflow{name}}}}
                ... on StatusContext{context state targetUrl}
              }
            }}}}}
          }
        }}
        """

    private struct ChecksResponse: Decodable {
        struct Node: Decodable {
            struct Suite: Decodable {
                struct Run: Decodable { let workflow: Workflow }
                struct Workflow: Decodable { let name: String }
                let workflowRun: Run?
            }
            let name: String?
            let status: String?
            let conclusion: String?
            let permalink: String?
            let checkSuite: Suite?
            let context: String?
            let state: String?
            let targetUrl: String?

            func check(url: URL?) -> ProjectPullRequestCheck {
                let result: ProjectPullRequestCheck.Status
                switch status == "COMPLETED" ? conclusion : (status ?? state) {
                case "SUCCESS": result = .passed
                case "FAILURE", "ERROR", "TIMED_OUT", "ACTION_REQUIRED", "STALE", "STARTUP_FAILURE": result = .failed
                case "QUEUED", "IN_PROGRESS", "PENDING", "WAITING", "REQUESTED", "EXPECTED": result = .pending
                case "CANCELLED": result = .cancelled
                case "SKIPPED": result = .skipped
                case "NEUTRAL": result = .neutral
                default: result = .unknown
                }
                let names = [checkSuite?.workflowRun?.workflow.name, name ?? context].compactMap { $0 }
                let title = names.joined(separator: " / ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
                return ProjectPullRequestCheck(name: title, status: result, url: url)
            }
        }
        struct Connection: Decodable {
            struct PageInfo: Decodable { let hasNextPage: Bool; let endCursor: String? }
            let pageInfo: PageInfo
            let nodes: [Node]
        }
        struct Commit: Decodable {
            struct Rollup: Decodable { let contexts: Connection }
            enum CodingKeys: String, CodingKey { case oid, statusCheckRollup }
            let oid: String
            let statusCheckRollup: Rollup?

            init(from decoder: Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                oid = try values.decode(String.self, forKey: .oid)
                statusCheckRollup = try values.decode(Rollup?.self, forKey: .statusCheckRollup)
            }
        }
        struct PullRequest: Decodable {
            struct Commits: Decodable {
                struct Node: Decodable { let commit: Commit }
                let nodes: [Node]?
            }
            let number: Int
            let url: String
            let headRefName: String
            let headRefOid: String
            let headRepository: RepositoryResponse.Repository.Reference?
            let commits: Commits
        }
        struct Repository: Decodable { let pullRequest: PullRequest? }
        struct Payload: Decodable { let repository: Repository? }
        let data: Payload?
        let errors: [RepositoryResponse.Failure]?
    }

    private struct RepositoryResponse: Decodable {
        struct Repository: Decodable {
            struct Reference: Decodable { let nameWithOwner: String }
            struct PullRequest: Decodable {
                let number: Int
                let url: String
                let state: String
                let isDraft: Bool
                let headRefName: String
                let headRefOid: String?
                let headRepository: Reference?
                let updatedAt: String

                func matches(_ context: ProjectPullRequestContext, in base: GitHubRepository) -> Bool {
                    number > 0 && headRefName == context.headBranch
                        && headRepository.flatMap { GitHubRepository($0.nameWithOwner) } == context.headRepository
                        && ProjectPullRequest.Status(rawValue: state) != nil
                        && url.lowercased() == "https://github.com/\(base.nameWithOwner)/pull/\(number)"
                }
            }
            struct Connection: Decodable {
                struct PageInfo: Decodable { let hasNextPage: Bool }
                let nodes: [PullRequest]
                let pageInfo: PageInfo
            }
            let parent: Reference?
            let pullRequests: Connection

            func matches(_ context: ProjectPullRequestContext, in base: GitHubRepository) -> [PullRequest] {
                // A same-named branch in another fork is not this project's PR.
                pullRequests.nodes.filter { $0.matches(context, in: base) }
            }
        }
        struct Payload: Decodable { let repository: Repository? }
        struct Failure: Decodable { let message: String }
        let data: Payload?
        let errors: [Failure]?
    }
}

actor ProjectPullRequestCache {
    static let shared = ProjectPullRequestCache()
    typealias Lookup = @Sendable (ProjectPullRequestContext) async -> ProjectPullRequestState
    private struct Entry {
        let state: ProjectPullRequestState
        let expires: Date
        var used: Date
    }
    private struct Pending {
        let id: UUID
        let task: Task<ProjectPullRequestState, Never>
        let forced: Bool
    }
    private let lookup: Lookup
    private let now: @Sendable () -> Date
    private let capacity: Int
    private var entries: [ProjectPullRequestContext: Entry] = [:]
    private var pending: [ProjectPullRequestContext: Pending] = [:]

    init(
        capacity: Int = 64, now: @escaping @Sendable () -> Date = { Date() },
        lookup: @escaping Lookup = { await GitHubPullRequestWorker.lookup($0) }
    ) {
        self.capacity = max(1, capacity)
        self.now = now
        self.lookup = lookup
    }

    func invalidate(_ context: ProjectPullRequestContext) {
        entries[context] = nil
    }

    func value(for context: ProjectPullRequestContext, force: Bool = false) async -> ProjectPullRequestState {
        let date = now()
        if force { entries[context] = nil }
        if var cached = entries[context], cached.expires > date {
            cached.used = date
            entries[context] = cached
            return cached.state
        }
        let request: Pending
        let previous = pending[context]
        if let existing = previous, !force || existing.forced {
            request = existing
        } else {
            guard previous != nil || pending.count < 16 else { return .failed(.unavailable) }
            let lookup = lookup
            // A manual refresh supersedes the background result without running two queries for this branch at once.
            request = Pending(
                id: UUID(),
                task: Task {
                    if let previous { _ = await previous.task.value }
                    return await lookup(context)
                }, forced: force)
            pending[context] = request
        }
        let state = await request.task.value
        guard pending[context]?.id == request.id else {
            if pending[context] != nil {
                return await value(for: context)
            }
            return entries[context]?.state ?? state
        }
        pending[context] = nil
        let lifetime: TimeInterval =
            switch state {
            case .failed: 15
            case .pullRequest(let pr) where pr.checks == .unavailable: 15
            default: 60
            }
        entries[context] = Entry(state: state, expires: now().addingTimeInterval(lifetime), used: now())
        while entries.count > capacity, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries[oldest] = nil
        }
        return state
    }
}

@MainActor
final class ProjectPullRequestModel: ObservableObject {
    @Published private(set) var state: ProjectPullRequestState = .hidden
    private let cache: ProjectPullRequestCache
    private let probe: @Sendable (String) -> GitStatusModel.BranchSnapshotResult
    private let queue = DispatchQueue(label: "sh.zshell.pr-branch", qos: .utility)
    private var directory: String?
    private var snapshot: GitStatusModel.BranchSnapshot?
    private var sources: [DispatchSourceFileSystemObject] = []
    private var scheduledProbe: DispatchWorkItem?
    private var generation: UInt = 0
    private var lookupVersion: UInt = 0
    private var lastProbe = Date.distantPast
    private var lastLookup = Date.distantPast
    private var isProbing = false
    private var refreshPending = false
    private var forceLookupPending = false

    var context: ProjectPullRequestContext? {
        guard let snapshot, case .context(let context) = ProjectPullRequestContext.resolve(snapshot) else { return nil }
        return context
    }

    init(
        cache: ProjectPullRequestCache = .shared,
        probe: @escaping @Sendable (String) -> GitStatusModel.BranchSnapshotResult = { GitStatusModel.branchSnapshot(in: $0) }
    ) {
        self.cache = cache
        self.probe = probe
    }

    isolated deinit {
        scheduledProbe?.cancel()
        sources.forEach { $0.cancel() }
    }

    func sync(directory: String?, force: Bool = false) {
        if self.directory != directory {
            generation &+= 1
            self.directory = directory
            snapshot = nil
            state = .hidden
            lastProbe = .distantPast
            lastLookup = .distantPast
            refreshPending = false
            forceLookupPending = false
            scheduledProbe?.cancel()
            scheduledProbe = nil
            sources.forEach { $0.cancel() }
            sources.removeAll()
        }
        guard let directory else { return }
        forceLookupPending = forceLookupPending || force
        guard !isProbing else { refreshPending = true; return }
        guard force || Date().timeIntervalSince(lastProbe) >= 2 else { return }
        scheduledProbe?.cancel()
        scheduledProbe = nil
        refreshPending = false
        isProbing = true
        lastProbe = Date()
        let generation = generation, probe = probe
        queue.async { [weak self] in
            let result = probe(directory)
            Task { @MainActor [weak self] in self?.received(result, generation: generation) }
        }
    }

    func refresh() { sync(directory: directory, force: true) }

    func detach() { sync(directory: nil) }

    func open(_ opener: @escaping (URL) -> Void) {
        guard case .pullRequest(let pr) = state else { return }
        open(pr.url, for: pr, using: opener)
    }

    func openCheck(_ url: URL, for pr: ProjectPullRequest, using opener: @escaping (URL) -> Void) {
        if url != pr.checksURL {
            guard case .loaded(let checks) = pr.checks, checks.contains(where: { $0.url == url }) else { return }
        }
        open(url, for: pr, using: opener)
    }

    private func open(_ url: URL, for pr: ProjectPullRequest, using opener: @escaping (URL) -> Void) {
        guard state == .pullRequest(pr), let expected = snapshot, let directory else { return }
        let generation = generation, probe = probe
        queue.async { [weak self] in
            let result = probe(directory)
            Task { @MainActor [weak self] in
                guard let self, self.generation == generation else { return }
                guard case .repository(let current) = result, current == expected else { self.invalidate(); return }
                guard case .pullRequest(let active) = self.state, active.number == pr.number,
                    active.url == pr.url, active.status == pr.status,
                    url == pr.url || (active.headOID == pr.headOID && active.checks == pr.checks)
                else { return }
                opener(url)
            }
        }
    }

    private func invalidate() {
        generation &+= 1
        state = .hidden
        lastProbe = .distantPast
        lastLookup = .distantPast
        sync(directory: directory)
    }

    private func scheduleProbe() {
        guard directory != nil else { return }
        guard !isProbing else { refreshPending = true; return }
        guard scheduledProbe == nil else { return }
        // Directory events include index locks and other writes unrelated to
        // PR identity. Bound probes without postponing them during a busy build.
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.scheduledProbe = nil
                self.sync(directory: self.directory)
            }
        }
        scheduledProbe = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.1, 2 - Date().timeIntervalSince(lastProbe)), execute: work)
    }

    private func received(_ result: GitStatusModel.BranchSnapshotResult, generation: UInt) {
        isProbing = false
        guard self.generation == generation else { sync(directory: directory); return }
        switch result {
        case .notRepository:
            state = .hidden
            snapshot = nil
        case .unavailable:
            state = .failed(.unavailable)
            snapshot = nil
        case .repository(let current):
            let changed = current != snapshot
            if changed {
                self.generation &+= 1
                snapshot = current
                state = .hidden
            }
            // Git replaces HEAD and config atomically, even when their contents
            // stay the same; reopen the paths instead of watching old inodes.
            watch(current.watchPaths)
            switch ProjectPullRequestContext.resolve(current) {
            case .hidden: state = .hidden
            case .ambiguous: state = .failed(.ambiguousRemote)
            case .context(let context):
                if changed || forceLookupPending || Date().timeIntervalSince(lastLookup) >= 60 {
                    lookup(context, snapshot: current, force: forceLookupPending)
                }
            }
        }
        forceLookupPending = false
        if refreshPending { refreshPending = false; scheduleProbe() }
    }

    private func lookup(_ context: ProjectPullRequestContext, snapshot: GitStatusModel.BranchSnapshot, force: Bool) {
        lastLookup = Date()
        lookupVersion &+= 1
        if force || state == .hidden { state = .loading }
        let generation = generation, version = lookupVersion, cache = cache, probe = probe, queue = queue
        Task { [weak self] in
            let result = await cache.value(for: context, force: force)
            let verified = await withCheckedContinuation { continuation in
                queue.async { continuation.resume(returning: probe(context.root)) }
            }
            guard let self, self.generation == generation, self.lookupVersion == version else { return }
            guard case .repository(let current) = verified, current == snapshot else { self.invalidate(); return }
            self.state = result
        }
    }

    private func watch(_ paths: [String]) {
        sources.forEach { $0.cancel() }
        sources.removeAll()
        for path in paths {
            let descriptor = Darwin.open(path, O_EVTONLY | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: descriptor,
                eventMask: [.write, .delete, .rename, .revoke], queue: .main)
            source.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.scheduleProbe() } }
            source.setCancelHandler { Darwin.close(descriptor) }
            sources.append(source)
            source.resume()
        }
    }
}
