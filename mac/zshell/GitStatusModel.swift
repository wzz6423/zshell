//
//  GitStatusModel.swift
//  zshell
//

import Combine
import Darwin
import Dispatch
import Foundation

/// Loads repository state in response to explicit UI events and performs
/// source-control operations without blocking the UI.
@MainActor
final class GitStatusModel: nonisolated ObservableObject {
    /// Posted with the repository root path (`String`) whenever an external
    /// diff action mutates the index or worktree so sidebars refresh counts.
    nonisolated static let gitIndexDidChange = Notification.Name("zshell.gitIndexDidChange")

    nonisolated struct Entry: Identifiable, Equatable, Sendable {
        var id: String { path }
        /// Relative to the repository root, as porcelain v2 reports it.
        let path: String
        /// Index (staged) status letter, "." when clean, "?" for untracked.
        let staged: Character
        /// Worktree (unstaged) status letter.
        let unstaged: Character
        var isConflict = false
        /// Previous path for renames/copies (porcelain "2" entries).
        var origPath: String?
        /// Content identity for the staged layer (HEAD → index).
        var stagedReviewFingerprint: String?
        /// Content identity for the worktree layer (index → worktree).
        var worktreeReviewFingerprint: String?
        /// Canonical repo that produced this snapshot. Mutations reject stale
        /// rows after the active terminal moves to another repository.
        var repositoryRoot = ""

        func reviewSnapshot(staged: Bool) -> DiffReviewSnapshot? {
            let fingerprint =
                staged
                ? stagedReviewFingerprint
                : worktreeReviewFingerprint
            guard let fingerprint else { return nil }
            return DiffReviewSnapshot(
                key: DiffReviewKey(
                    repositoryRoot: repositoryRoot,
                    path: path,
                    layer: staged ? .staged : .worktree
                ),
                fingerprint: fingerprint
            )
        }

        var fileName: String { (path as NSString).lastPathComponent }
        var directory: String {
            let dir = (path as NSString).deletingLastPathComponent
            return dir.isEmpty ? "" : dir
        }
        /// Intent-to-add (`git add -N`) is represented as `.A`; restoring it
        /// from the empty index blob would truncate user content, so destructive
        /// handling treats it like an untracked file and uses the Trash.
        var isIntentToAdd: Bool { staged == "." && unstaged == "A" }
        var isUntracked: Bool { staged == "?" || isIntentToAdd }
        var isWorktreeRename: Bool { unstaged == "R" && origPath != nil }
        var isWorktreeCopy: Bool { unstaged == "C" && origPath != nil }

        // A file can sit in two sections at once (for example, "MM"). Rows in
        // the same lazy stack need distinct identities or SwiftUI drops one.
        var mergeRowID: String { "merge/" + path }
        var stagedRowID: String { "staged/" + path }
        var changedRowID: String { "changed/" + path }
    }

    /// Compact Explorer-style decoration for a path in the active repository.
    /// The file tree maps these semantic states to both a color and a visible
    /// status badge, so color is never the only indication.
    nonisolated enum FileDecoration: Equatable, Sendable {
        case modified
        case added
        case untracked
        case deleted
        case renamed
        case copied
        case conflict
        case ignored

        /// When a directory contains several changed files, bubble up the
        /// state that most needs attention.
        var directoryPriority: Int {
            switch self {
            case .conflict: 8
            case .deleted: 7
            case .modified: 6
            case .added: 5
            case .untracked: 4
            case .renamed: 3
            case .copied: 2
            case .ignored: 1
            }
        }
    }

    nonisolated struct RecentCommit: Identifiable, Equatable, Sendable {
        nonisolated struct FileChange: Identifiable, Equatable, Sendable {
            let status: Character
            let path: String
            let originalPath: String?

            var id: String {
                "\(status)\u{0}\(originalPath ?? "")\u{0}\(path)"
            }
            var fileName: String { (path as NSString).lastPathComponent }
            var directory: String {
                let dir = (path as NSString).deletingLastPathComponent
                return dir.isEmpty ? "" : dir
            }
        }

        var id: String { hash }
        let hash: String
        let shortHash: String
        let subject: String
        let author: String
        let date: Date
        let parentHash: String?
        let references: [String]
        let files: [FileChange]
        /// File records past the retained cap. Zero when every path is kept.
        let omittedFileCount: Int

        var relativeDate: String {
            date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        }
    }

    nonisolated struct Worktree: Identifiable, Equatable, Sendable {
        let path: String
        let headOID: String?
        let branch: String?
        let isBare: Bool
        let isCurrent: Bool

        var id: String { path }
    }

    nonisolated struct StashEntry: Identifiable, Equatable, Sendable {
        nonisolated struct FileChange: Identifiable, Equatable, Sendable {
            let status: Character
            let path: String
            let originalPath: String?
            let isUntracked: Bool

            var id: String {
                "\(isUntracked ? "u" : "t")\u{0}\(status)\u{0}\(originalPath ?? "")\u{0}\(path)"
            }
            var fileName: String { (path as NSString).lastPathComponent }
            var directory: String {
                let dir = (path as NSString).deletingLastPathComponent
                return dir.isEmpty ? "" : dir
            }
        }

        nonisolated struct LoadedFiles: Equatable, Sendable {
            let files: [FileChange]
            let omittedFileCount: Int
            let hasUntrackedFiles: Bool
        }

        nonisolated struct LoadError: Error, Sendable {
            let message: String
        }

        var id: String { oid }
        let index: Int
        let reference: String
        let oid: String
        let parentOID: String?
        let untrackedParentOID: String?
        let branch: String?
        let message: String
        let date: Date
        var files: [FileChange] = []
        /// File records past the retained cap. Zero when every path is kept.
        var omittedFileCount = 0
        var hasUntrackedFiles = false
        var isLoadingFiles = false
        var filesLoaded = false
        var filesError: String?
        /// Canonical repo that produced this snapshot. Mutations reject stale
        /// stashes after the active terminal moves to another repository.
        var repositoryRoot = ""

        var shortOID: String { String(oid.prefix(7)) }

        var relativeDate: String {
            date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
        }
    }

    nonisolated struct Operation: Identifiable, Equatable, Sendable {
        enum State: Equatable, Sendable {
            case running
            case succeeded
            case failed(exitCode: Int32)
        }

        let id: UUID
        let label: String
        var state: State
        var output: String
        let startedAt: Date
        var finishedAt: Date?

        var isRunning: Bool { state == .running }
        var isSuccess: Bool { state == .succeeded }

        var statusLabel: String {
            switch state {
            case .running:
                return String(localized: "\(label)…", comment: "A Git operation that is still running.")
            case .succeeded:
                return String(localized: "\(label) completed", comment: "A Git operation that completed successfully.")
            case .failed:
                return String(localized: "\(label) failed", comment: "A Git operation that failed.")
            }
        }
    }

    @Published private(set) var rootPath = ""
    /// Stable canonical repository root, used by the UI to key drafts. It is
    /// preserved while a cwd change is being resolved inside the same repo.
    @Published private(set) var repositoryIdentity = ""
    @Published private(set) var isRepo = false
    @Published private(set) var fileDecorations: [String: FileDecoration] = [:]
    private var directoryDecorations: [String: FileDecoration] = [:]
    /// Relative porcelain paths. Directory records retain their trailing slash
    /// so expanded descendants can inherit the ignored state.
    @Published private(set) var ignoredPaths: Set<String> = []
    @Published private(set) var branch: String?
    @Published private(set) var headOID: String?
    @Published private(set) var hasHead = true
    @Published private(set) var upstream: String?
    @Published private(set) var ahead = 0
    @Published private(set) var behind = 0
    @Published private(set) var hasUpstream = false
    @Published private(set) var lineAdditions = 0
    @Published private(set) var lineDeletions = 0
    @Published private(set) var mergeEntries: [Entry] = []
    @Published private(set) var stagedEntries: [Entry] = []
    @Published private(set) var changedEntries: [Entry] = []
    @Published private(set) var branches: [String] = []
    @Published private(set) var defaultBranch: String?
    @Published private(set) var worktrees: [Worktree] = []
    @Published private(set) var remotes: [String] = []
    @Published private(set) var recentCommits: [RecentCommit] = []
    @Published private(set) var hasMoreRecentCommits = false
    @Published private(set) var isLoadingMoreCommits = false
    @Published private(set) var repositoryOperation: String?
    @Published private(set) var stashes: [StashEntry] = []
    @Published private(set) var stashCount = 0
    private var cachedStashFilesByOID: [String: StashEntry.LoadedFiles] = [:]
    private var loadingStashOIDs: Set<String> = []
    @Published private(set) var isRefreshing = false
    /// True once a status load has completed for the current `rootPath`. The
    /// UI keeps showing resolved content during later event-driven refreshes
    /// instead of flashing a loading placeholder.
    @Published private(set) var hasResolvedStatus = false
    @Published private(set) var statusError: String?
    @Published private(set) var detailError: String?
    /// True while a user-initiated Git operation runs.
    @Published private(set) var isBusy = false
    @Published private(set) var operation: Operation?
    @Published var lastError: String?

    /// Branches checked out by a worktree are represented in the worktree
    /// section, so the branch list and picker do not repeat the same ref.
    var branchesWithoutWorktrees: [String] {
        let checkedOut = Set(worktrees.compactMap(\.branch))
        return branches.filter { !checkedOut.contains($0) }
    }

    /// Absolute repository root. Porcelain paths are relative to this path,
    /// not necessarily to the terminal's current working directory.
    private var topLevel = ""
    /// Invalidates async refreshes and operations after the terminal changes cwd.
    private var contextGeneration: UInt = 0
    /// Restores a previously resolved directory immediately when switching
    /// tabs. Without this, every return to a repository clears `isRepo` until
    /// the asynchronous Git refresh finishes, briefly removing the toolbar
    /// and resizing the terminal through the wrong height.
    private var cachedStatusByRoot: [String: StatusLoadResult] = [:]
    /// Invalidates an in-flight status refresh when a mutation begins, so its
    /// pre-operation snapshot cannot overwrite the post-operation state.
    private var statusRequestID: UInt = 0
    private var statusTask: Task<StatusLoadResult, Never>?
    private var statusWatchdog: Task<Void, Never>?
    private var stashFileTasks: [String: Task<Void, Never>] = [:]
    /// Coalesces an event that arrives while another refresh or mutation is
    /// running. Without polling, dropping that event could leave the snapshot
    /// stale indefinitely.
    private var refreshPending = false
    private static let recentCommitPageSize = 30
    /// One expanded commit must not allocate an AppKit row for every path.
    /// Later records are still read so the next commit header stays aligned.
    private nonisolated static let maximumRetainedCommitFiles = 200
    /// Bound parsed stash entries while keeping `stashCount` exact from reflogs.
    private nonisolated static let maximumStashEntries = 50
    private nonisolated static let maximumRetainedStashFiles = 200
    private var recentCommitLimit = recentCommitPageSize
    private var recentCommitLimitByRoot: [String: Int] = [:]
    /// Keeps a mutation globally exclusive even if the terminal changes cwd
    /// while its Git process is still running.
    private var runningOperationID: UUID?
    private var indexChangeObservation: AnyCancellable?

    init() {
        indexChangeObservation = NotificationCenter.default.publisher(for: Self.gitIndexDidChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] notification in
                guard let self, self.isRepo, self.remoteEndpoint == nil, !self.rootPath.isEmpty,
                    let changedRoot = notification.object as? String
                else { return }
                let changed = URL(fileURLWithPath: changedRoot).resolvingSymlinksInPath().path
                let currentRepo = URL(fileURLWithPath: self.repoRoot).resolvingSymlinksInPath().path
                let currentRoot = URL(fileURLWithPath: self.rootPath).resolvingSymlinksInPath().path
                guard changed == currentRepo || changed == currentRoot else { return }
                self.refresh()
            }
    }

    deinit {
        statusTask?.cancel()
        statusWatchdog?.cancel()
        stashFileTasks.values.forEach { $0.cancel() }
    }

    var totalChangeCount: Int {
        mergeEntries.count + stagedEntries.count + changedEntries.count
    }

    /// True while the first status load for the current directory is still in
    /// flight, so later event-driven refreshes do not replace resolved content
    /// with a loading state.
    var isResolvingInitialStatus: Bool {
        isRefreshing && !hasResolvedStatus
    }

    var repoRoot: String {
        topLevel.isEmpty ? rootPath : topLevel
    }

    func absolutePath(for entry: Entry) -> String {
        let base = entry.repositoryRoot.isEmpty ? repoRoot : entry.repositoryRoot
        return (base as NSString).appendingPathComponent(entry.path)
    }

    func isCurrent(_ entry: Entry) -> Bool {
        entry.repositoryRoot.isEmpty || entry.repositoryRoot == repoRoot
    }

    func isCurrent(_ stash: StashEntry) -> Bool {
        stash.repositoryRoot.isEmpty || stash.repositoryRoot == repoRoot
    }

    /// Returns a Git decoration only when `absolutePath` belongs to the
    /// currently resolved repository. Plain folders therefore keep the normal
    /// file-tree appearance, even when their names resemble ignored paths.
    func fileDecoration(for absolutePath: String, isDirectory: Bool) -> FileDecoration? {
        guard isRepo, !topLevel.isEmpty else { return nil }
        let repositoryPath = (topLevel as NSString).standardizingPath
        let itemPath = (absolutePath as NSString).standardizingPath
        let relativePath: String
        if itemPath == repositoryPath {
            relativePath = ""
        } else {
            let prefix = repositoryPath + "/"
            guard itemPath.unicodeScalars.starts(with: prefix.unicodeScalars) else { return nil }
            relativePath = String(itemPath.unicodeScalars.dropFirst(prefix.unicodeScalars.count))
        }

        if let decoration = fileDecorations[relativePath] {
            return decoration
        }
        if ignoredPaths.contains(relativePath) { return .ignored }
        var ancestor = relativePath
        while !ancestor.isEmpty {
            if ignoredPaths.contains(ancestor + "/") { return .ignored }
            guard let separator = ancestor.unicodeScalars.lastIndex(of: "/") else { break }
            ancestor.unicodeScalars.removeSubrange(separator...)
        }
        guard isDirectory, !relativePath.isEmpty else { return nil }
        return directoryDecorations[relativePath]
    }

    private nonisolated static func directoryDecorations(
        for files: [String: FileDecoration]
    ) -> [String: FileDecoration] {
        // Each snapshot shares one ancestor index across all visible rows;
        // scrolling must not scan every changed file for each directory.
        var directories: [String: FileDecoration] = [:]
        for (path, decoration) in files {
            var ancestor = path
            // POSIX separators are scalars even when adjacent Unicode text
            // combines with the slash into one Swift Character.
            while let separator = ancestor.unicodeScalars.lastIndex(of: "/") {
                ancestor.unicodeScalars.removeSubrange(separator...)
                if let current = directories[ancestor], current.directoryPriority >= decoration.directoryPriority {
                    // This stronger child already contributed to its ancestors.
                    break
                }
                directories[ancestor] = decoration
            }
        }
        return directories
    }

    // MARK: - Remote projects

    /// When set, repository state is read by running Git over SSH on the
    /// project's remote host. Mutating operations stay local-only and are
    /// rejected while this is set.
    private var remoteEndpoint: SSHEndpoint?
    private var remoteAuthentication: SSHAuthentication = .agent
    private var remoteCredentialID: UUID?

    /// Switches the model between the local and remote data sources. Called
    /// whenever the selected project changes; a no-op when unchanged.
    func configureRemote(
        _ endpoint: SSHEndpoint?,
        authentication: SSHAuthentication = .agent,
        credentialID: UUID? = nil
    ) {
        guard
            endpoint != remoteEndpoint
                || authentication != remoteAuthentication
                || credentialID != remoteCredentialID
        else { return }
        remoteEndpoint = endpoint
        remoteAuthentication = authentication
        remoteCredentialID = credentialID
        contextGeneration &+= 1
        hasResolvedStatus = false
        cachedStatusByRoot.removeAll()
        clearRepositoryState()
    }

    func sync(root: String) {
        if root != rootPath {
            contextGeneration &+= 1
            rootPath = root
            recentCommitLimit =
                recentCommitLimitByRoot[root]
                ?? Self.recentCommitPageSize
            hasResolvedStatus = false
            clearRepositoryState(preserveIdentity: true)
            if let cachedStatus = cachedStatusByRoot[root] {
                apply(cachedStatus)
                hasResolvedStatus = true
            }
        }
        refresh()
    }

    func refresh() {
        let root = rootPath
        let generation = contextGeneration
        let commitLimit = recentCommitLimit
        guard !root.isEmpty else { return }
        guard !isRefreshing, !isBusy else {
            refreshPending = true
            return
        }
        refreshPending = false
        statusRequestID &+= 1
        let requestID = statusRequestID
        isRefreshing = true

        // This is deliberately independent of the worker. Even filesystem
        // metadata calls can become uninterruptible on a disconnected volume;
        // the sidebar must still leave its initial loading state and offer a
        // retry while the stale worker winds down in the background. The
        // remote probe runs up to three sequential SSH commands, so its
        // budget is correspondingly wider.
        let watchdogSeconds: UInt64 = remoteEndpoint == nil ? 12 : 30
        statusWatchdog = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(watchdogSeconds)) } catch { return }
            guard let self,
                self.isRefreshing,
                self.contextGeneration == generation,
                self.statusRequestID == requestID,
                self.rootPath == root
            else { return }
            self.invalidateStatusRefresh()
            self.apply(.failed(String(localized: "Git did not respond in time.")))
            self.hasResolvedStatus = true
        }

        let endpoint = remoteEndpoint
        let authentication = remoteAuthentication
        let credentialID = remoteCredentialID
        let worker = Task.detached(priority: .utility) {
            if let endpoint {
                Self.runRemoteGitStatus(
                    endpoint: endpoint,
                    authentication: authentication,
                    credentialID: credentialID,
                    in: root,
                    recentCommitLimit: commitLimit
                )
            } else {
                Self.runGitStatus(in: root, recentCommitLimit: commitLimit)
            }
        }
        statusTask = worker
        Task { [weak self] in
            let result = await worker.value
            guard let self, self.contextGeneration == generation,
                self.statusRequestID == requestID,
                self.rootPath == root
            else { return }
            self.statusTask = nil
            self.statusWatchdog?.cancel()
            self.statusWatchdog = nil
            self.isRefreshing = false
            // A pagination request may have arrived while this older snapshot
            // was already running. Keep its loading state latched until the
            // queued refresh using the larger limit finishes.
            self.isLoadingMoreCommits = commitLimit < self.recentCommitLimit
            switch result {
            case .repository(var snapshot):
                if case .repository(let previous) = self.cachedStatusByRoot[root],
                    previous.topLevel == snapshot.topLevel
                {
                    snapshot.preserveUnavailableDetails(from: previous)
                }
                self.cachedStatusByRoot[root] = .repository(snapshot)
            case .notRepository:
                self.cachedStatusByRoot[root] = result
            case .failed:
                break
            }
            let refreshAgain = self.refreshPending
            self.refreshPending = false
            self.apply(result)
            self.hasResolvedStatus = true
            if refreshAgain { self.refresh() }
        }
    }

    @discardableResult
    func loadMoreCommits() -> Bool {
        guard isRepo, hasMoreRecentCommits,
            !isLoadingMoreCommits, !isBusy
        else { return false }
        recentCommitLimit += Self.recentCommitPageSize
        recentCommitLimitByRoot[rootPath] = recentCommitLimit
        isLoadingMoreCommits = true
        if isRefreshing {
            // The active worker captured the previous limit. Queue a second
            // refresh instead of dropping the request made as the section is
            // opened near the end of the viewport.
            refreshPending = true
        } else {
            refresh()
        }
        return true
    }

    func dismissOperation() {
        guard operation?.isRunning != true else { return }
        operation = nil
        lastError = nil
    }

    // MARK: - File operations

    func stage(_ entry: Entry) {
        guard validate(entry) else { return }
        let original = entry.unstaged == "R" ? entry.origPath.map { [$0] } ?? [] : []
        let paths = [entry.path] + original
        perform(
            label: String(localized: "Stage \(entry.fileName)"),
            commands: [["--literal-pathspecs", "add", "--"] + paths]
        )
    }

    func unstage(_ entry: Entry) {
        guard validate(entry) else { return }
        let original = entry.staged == "R" ? entry.origPath.map { [$0] } ?? [] : []
        let paths = [entry.path] + original
        let args =
            hasHead
            ? ["--literal-pathspecs", "restore", "--staged", "--"] + paths
            : ["--literal-pathspecs", "rm", "--cached", "-f", "--"] + paths
        perform(label: String(localized: "Unstage \(entry.fileName)"), commands: [args])
    }

    func stageAll() {
        perform(label: String(localized: "Stage all changes"), commands: [["add", "-A"]])
    }

    func unstageAll() {
        let args =
            hasHead
            ? ["restore", "--staged", "--", "."]
            : ["rm", "--cached", "-r", "-f", "--", "."]
        perform(label: String(localized: "Unstage all changes"), commands: [args])
    }

    /// Restores a tracked file from the index, or moves an untracked file to
    /// the Trash. The UI confirms before calling this.
    func discard(_ entry: Entry) {
        guard validate(entry) else { return }
        if entry.isIntentToAdd {
            perform(
                label: String(localized: "Remove intent-to-add for \(entry.fileName)"),
                commands: [
                    [
                        "--literal-pathspecs", "rm", "--cached", "-f", "--", entry.path,
                    ]
                ],
                completion: { [weak self] success in
                    guard success else { return }
                    self?.trash(
                        paths: [entry.path],
                        label: String(localized: "Move \(entry.fileName) to Trash"),
                        completedBefore: String(localized: "Removed the intent-to-add index entry.")
                    )
                }
            )
        } else if entry.isUntracked || entry.isWorktreeCopy {
            trash(
                paths: [entry.path],
                label: String(localized: "Move \(entry.fileName) to Trash")
            )
        } else if entry.isWorktreeRename, let original = entry.origPath {
            perform(
                label: String(localized: "Restore \((original as NSString).lastPathComponent)"),
                commands: [["--literal-pathspecs", "restore", "--worktree", "--", original]],
                completion: { [weak self] success in
                    guard success else { return }
                    self?.trash(
                        paths: [entry.path],
                        label: String(localized: "Move \(entry.fileName) to Trash"),
                        completedBefore: String(localized: "Restored \((original as NSString).lastPathComponent).")
                    )
                }
            )
        } else {
            perform(
                label: String(localized: "Discard changes in \(entry.fileName)"),
                commands: [["--literal-pathspecs", "restore", "--worktree", "--", entry.path]]
            )
        }
    }

    /// Discards every worktree change. Tracked files are restored and
    /// untracked files are moved to the Trash. The UI confirms first.
    func discardAllChanges() {
        discardChanges(changedEntries)
    }

    /// Discards only the confirmed snapshot. This prevents new files written
    /// by an agent while the dialog is open from joining a bulk destructive action.
    func discardChanges(_ entries: [Entry]) {
        guard !entries.isEmpty else { return }
        guard entries.allSatisfy(isCurrent) else {
            cancelStaleDiscard()
            return
        }
        let intentToAdd = entries.filter(\.isIntentToAdd)
        let moved = entries.filter { $0.isWorktreeRename || $0.isWorktreeCopy }
        let untracked = entries.filter(\.isUntracked).map(\.path) + moved.map(\.path)
        let renamedOriginals = moved.filter(\.isWorktreeRename).compactMap(\.origPath)
        let tracked =
            entries.filter {
                !$0.isUntracked && !$0.isWorktreeRename && !$0.isWorktreeCopy
            }.map(\.path) + renamedOriginals
        var commands: [[String]] = []
        if !tracked.isEmpty {
            commands.append(["--literal-pathspecs", "restore", "--worktree", "--"] + tracked)
        }
        if !intentToAdd.isEmpty {
            commands.append(
                ["--literal-pathspecs", "rm", "--cached", "-f", "--"]
                    + intentToAdd.map(\.path)
            )
        }
        guard !commands.isEmpty || !untracked.isEmpty else { return }

        if commands.isEmpty {
            trash(paths: untracked, label: String(localized: "Move untracked files to Trash"))
        } else {
            var completedSteps: [String] = []
            if !tracked.isEmpty {
                completedSteps.append(
                    String(localized: "Restored \(tracked.count) tracked paths.")
                )
            }
            if !intentToAdd.isEmpty {
                completedSteps.append(
                    String(localized: "Removed \(intentToAdd.count) intent-to-add index entries.")
                )
            }
            perform(
                label: String(localized: "Discard all changes"), commands: commands,
                completion: { [weak self] success in
                    guard success, !untracked.isEmpty else { return }
                    self?.trash(
                        paths: untracked,
                        label: String(localized: "Finish discarding all changes"),
                        completedBefore: completedSteps.joined(separator: "\n")
                    )
                })
        }
    }

    func cancelStaleDiscard() {
        failImmediately(String(localized: "Files changed while the confirmation was open. Review them and try again."))
    }

    // MARK: - Commit and remote operations

    /// Commits only the index unless `includeAll` explicitly requests `git add -A`.
    func commit(
        message: String,
        includeAll: Bool,
        amend: Bool = false,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            failImmediately(String(localized: "Enter a commit message"), completion: completion)
            return
        }
        guard includeAll || !stagedEntries.isEmpty || amend else {
            failImmediately(String(localized: "Stage changes before committing"), completion: completion)
            return
        }

        var commands: [[String]] = []
        if includeAll { commands.append(["add", "-A"]) }
        var commitArgs = ["commit"]
        if amend { commitArgs.append("--amend") }
        commitArgs += ["-m", trimmed]
        commands.append(commitArgs)
        let label =
            amend
            ? String(localized: "Amend commit")
            : (includeAll
                ? String(localized: "Stage all and commit")
                : String(localized: "Commit staged changes"))
        perform(label: label, commands: commands, completion: completion)
    }

    /// Compatibility for older call sites. The behavior remains explicit in
    /// the new panel, which uses the overload above.
    func commit(message: String) {
        commit(message: message, includeAll: stagedEntries.isEmpty)
    }

    func fetch() {
        guard !remotes.isEmpty else {
            failImmediately(String(localized: "No Git remote is configured"))
            return
        }
        perform(
            label: String(localized: "Fetch"),
            commands: [["fetch", "--all", "--prune"]],
            requiresStableHead: false
        )
    }

    func pull() {
        guard hasUpstream else {
            failImmediately(String(localized: "This branch has no upstream to pull from"))
            return
        }
        perform(
            label: String(localized: "Pull"),
            commands: [["pull", "--ff-only"]],
            requiresStableUpstream: true
        )
    }

    func push() {
        guard branch != "detached HEAD" || hasUpstream else {
            failImmediately(String(localized: "Create or switch to a branch before publishing detached HEAD"))
            return
        }
        if hasUpstream {
            perform(label: String(localized: "Push"), commands: [["push"]], requiresStableUpstream: true)
            return
        }
        guard let remote = unambiguousRemote else {
            failImmediately(
                remotes.isEmpty
                    ? String(localized: "Add a Git remote before publishing this branch")
                    : String(localized: "Choose which remote should receive this branch"))
            return
        }
        perform(label: String(localized: "Publish branch"), commands: [["push", "-u", remote, "HEAD"]])
    }

    func publish(to remote: String) {
        guard branch != "detached HEAD" else {
            failImmediately(String(localized: "Create or switch to a branch before publishing detached HEAD"))
            return
        }
        guard remotes.contains(remote) else {
            failImmediately(String(localized: "The selected Git remote is no longer available"))
            return
        }
        perform(
            label: String(localized: "Publish branch to \(remote)"),
            commands: [["push", "-u", remote, "HEAD"]]
        )
    }

    func syncChanges() {
        guard branch != "detached HEAD" || hasUpstream else {
            failImmediately(String(localized: "Create or switch to a branch before publishing detached HEAD"))
            return
        }
        if hasUpstream {
            perform(
                label: String(localized: "Sync changes"),
                commands: [["pull", "--ff-only"], ["push"]],
                requiresStableUpstream: true
            )
        } else {
            guard let remote = unambiguousRemote else {
                failImmediately(
                    remotes.isEmpty
                        ? String(localized: "Add a Git remote before publishing this branch")
                        : String(localized: "Choose which remote should receive this branch"))
                return
            }
            perform(label: String(localized: "Publish branch"), commands: [["push", "-u", remote, "HEAD"]])
        }
    }

    // MARK: - Branches, stash, and repository setup

    func switchBranch(to name: String, completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !name.isEmpty, name != branch else {
            completion?(name == branch)
            return
        }
        perform(
            label: String(localized: "Switch to \(name)"),
            commands: [["switch", name]],
            completion: completion
        )
    }

    func createBranch(named name: String, completion: (@MainActor (Bool) -> Void)? = nil) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            failImmediately(String(localized: "Enter a branch name"), completion: completion)
            return
        }
        perform(
            label: String(localized: "Create branch \(trimmed)"),
            commands: [["switch", "-c", trimmed]],
            completion: completion
        )
    }

    /// Accepts 7 to 64 ASCII hexadecimal digits so a commit identifier can
    /// never be parsed by Git as a flag or arbitrary revision expression.
    nonisolated static func isValidCommitHash(_ hash: String) -> Bool {
        guard (7 ... 64).contains(hash.count) else { return false }
        return hash.utf8.allSatisfy { byte in
            (48 ... 57).contains(byte) || (65 ... 70).contains(byte) || (97 ... 102).contains(byte)
        }
    }

    private nonisolated enum CommitParentLookup {
        case count(Int)
        case failure(String)
    }

    nonisolated private static func commitParentCount(for hash: String, in directory: String) -> CommitParentLookup {
        let lookup = runGit(["rev-list", "--parents", "-n", "1", hash], in: directory)
        guard lookup.status == 0 else {
            let detail = [lookup.stderr, lookup.stdout]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .first { !$0.isEmpty }
            return .failure(detail ?? String(localized: "Unable to inspect the selected commit."))
        }
        guard let line = lookup.stdout.split(whereSeparator: \.isNewline).first else {
            return .failure(String(localized: "Unable to inspect the selected commit."))
        }
        let tokens = line.split(separator: " ", omittingEmptySubsequences: true)
        guard let resolved = tokens.first, resolved.lowercased().hasPrefix(hash.lowercased()) else {
            return .failure(String(localized: "Unable to inspect the selected commit."))
        }
        return .count(tokens.count - 1)
    }

    func createBranch(
        named name: String,
        fromCommit hash: String,
        checkout: Bool = true,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard AppSettings.shared.isCommandEnabled(.gitCreateBranchFromCommit), !isBusy else {
            completion?(false)
            return
        }
        guard remoteEndpoint == nil else {
            failImmediately(
                String(localized: "Git actions on SSH projects aren’t supported yet."),
                completion: completion
            )
            return
        }
        guard Self.isValidCommitHash(hash) else {
            failImmediately(String(localized: "Invalid commit hash"), completion: completion)
            return
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            failImmediately(String(localized: "Enter a branch name"), completion: completion)
            return
        }
        guard !trimmed.hasPrefix("-") else {
            failImmediately(String(localized: "Enter a valid branch name"), completion: completion)
            return
        }
        perform(
            label: String(localized: "Create branch \(trimmed)"),
            commands: [checkout ? ["checkout", "-b", trimmed, hash] : ["branch", trimmed, hash]],
            requiresStableHead: checkout,
            precheck: { directory in
                let validation = Self.runGit(["check-ref-format", "--branch", trimmed], in: directory)
                guard validation.status != 0 else { return nil }
                let detail = [validation.stderr, validation.stdout]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                return detail ?? String(localized: "Enter a valid branch name")
            },
            completion: completion
        )
    }

    func cherryPickCommit(
        _ hash: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard AppSettings.shared.isCommandEnabled(.gitCherryPickCommit), !isBusy else {
            completion?(false)
            return
        }
        guard remoteEndpoint == nil else {
            failImmediately(
                String(localized: "Git actions on SSH projects aren’t supported yet."),
                completion: completion
            )
            return
        }
        guard Self.isValidCommitHash(hash) else {
            failImmediately(String(localized: "Invalid commit hash"), completion: completion)
            return
        }
        let shortHash = String(hash.prefix(7))
        perform(
            label: String(
                localized: "Cherry-pick \(shortHash)",
                comment: "Label for a cherry-pick Git operation. The placeholder is the short commit hash."
            ),
            commands: [["cherry-pick", hash]],
            precheck: { directory in
                switch Self.commitParentCount(for: hash, in: directory) {
                case .count(let parentCount) where parentCount > 1:
                    // Never guess `-m 1`; merge replay semantics depend on which parent is the mainline.
                    return String(
                        localized:
                            "Merge commits cannot be cherry-picked automatically. Cherry-pick from the terminal with an explicit mainline parent."
                    )
                case .count:
                    return nil
                case .failure(let message):
                    return message
                }
            },
            onFailure: { directory, _, _ in
                let check = Self.runGit(["rev-parse", "--verify", "-q", "CHERRY_PICK_HEAD"], in: directory)
                guard check.status == 0 else { return nil }
                return String(
                    localized:
                        "Cherry-pick paused due to conflicts. Resolve the conflicted files and continue, or run `git cherry-pick --abort` from the terminal."
                )
            },
            completion: completion
        )
    }

    func revertCommit(
        _ hash: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard AppSettings.shared.isCommandEnabled(.gitRevertCommit), !isBusy else {
            completion?(false)
            return
        }
        guard remoteEndpoint == nil else {
            failImmediately(
                String(localized: "Git actions on SSH projects aren’t supported yet."),
                completion: completion
            )
            return
        }
        guard Self.isValidCommitHash(hash) else {
            failImmediately(String(localized: "Invalid commit hash"), completion: completion)
            return
        }
        let shortHash = String(hash.prefix(7))
        perform(
            label: String(
                localized: "Revert \(shortHash)",
                comment: "Label for a revert Git operation. The placeholder is the short commit hash."
            ),
            commands: [["revert", "--no-edit", hash]],
            precheck: { directory in
                switch Self.commitParentCount(for: hash, in: directory) {
                case .count(let parentCount) where parentCount > 1:
                    // Never guess `-m 1`; merge revert semantics depend on which parent is the mainline.
                    return String(
                        localized:
                            "Merge commits cannot be reverted automatically. Revert from the terminal with an explicit mainline parent."
                    )
                case .count:
                    return nil
                case .failure(let message):
                    return message
                }
            },
            onFailure: { directory, _, _ in
                let check = Self.runGit(["rev-parse", "--verify", "-q", "REVERT_HEAD"], in: directory)
                guard check.status == 0 else { return nil }
                return String(
                    localized:
                        "Revert paused due to conflicts. Resolve the conflicted files and continue, or run `git revert --abort` from the terminal."
                )
            },
            completion: completion
        )
    }

    func createWorktree(
        at directory: String,
        forBranch branchName: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let directory = URL(fileURLWithPath: directory).standardizedFileURL.path
        let trimmedBranch = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !directory.isEmpty else {
            failImmediately(String(localized: "Choose a directory for the worktree"), completion: completion)
            return
        }
        guard branches.contains(trimmedBranch) else {
            failImmediately(String(localized: "The selected branch is no longer available"), completion: completion)
            return
        }
        guard !worktrees.contains(where: { $0.branch == trimmedBranch }) else {
            failImmediately(String(localized: "That branch is already checked out in a worktree"), completion: completion)
            return
        }
        perform(
            label: String(localized: "Create worktree"),
            commands: [],
            worktreeOperation: { root in
                let created = try await SessionWorktreeService().create(
                    in: root, branch: trimmedBranch, at: directory, requiresExistingBranch: true
                )
                return created.path
            },
            completion: completion
        )
    }

    func removeWorktree(
        _ worktree: Worktree,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !worktree.isCurrent else {
            failImmediately(String(localized: "The current worktree cannot be removed"), completion: completion)
            return
        }
        guard worktrees.contains(where: { $0.path == worktree.path }) else {
            failImmediately(String(localized: "The selected worktree is no longer available"), completion: completion)
            return
        }
        perform(
            label: String(localized: "Remove worktree"),
            commands: [],
            worktreeOperation: { root in
                let association = try await SessionWorktreeService().association(at: worktree.path, sourceDirectory: root)
                try await TerminalManager.removeWorktreeFromGitPanel(association)
                return worktree.path
            },
            completion: completion
        )
    }

    func deleteBranch(
        named name: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard branches.contains(trimmed) else {
            failImmediately(String(localized: "The selected branch is no longer available"), completion: completion)
            return
        }
        if let worktree = worktrees.first(where: { $0.branch == trimmed }), !worktree.isCurrent {
            failImmediately(String(localized: "A branch checked out in another worktree cannot be deleted"), completion: completion)
            return
        }
        // A stash only preserves the current checkout, so keep the target
        // branch's commits reachable even when it has unmerged work.
        let snapshotMessage = "Zshell snapshot before deleting branch \(trimmed)"
        let backupRef = "refs/zshell/deleted-branches/\(UUID().uuidString)/\(trimmed)"
        var commands = [
            ["update-ref", "--create-reflog", "-m", snapshotMessage, backupRef, "refs/heads/\(trimmed)"],
            ["stash", "push", "--include-untracked", "-m", snapshotMessage],
        ]
        if branch == trimmed {
            guard hasHead else {
                failImmediately(String(localized: "The current branch has no commit to preserve"), completion: completion)
                return
            }
            // Git refuses to delete the branch pointed at by HEAD. Detaching
            // keeps the checked-out files and lets the explicit delete finish.
            commands.append(["switch", "--detach", "HEAD"])
        }
        commands.append(["branch", "-D", trimmed])
        perform(
            label: String(localized: "Delete branch"),
            commands: commands,
            completion: completion
        )
    }

    func stash(
        message: String? = nil,
        includeUntracked: Bool = true,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard totalChangeCount > 0 else {
            failImmediately(String(localized: "There are no changes to stash"), completion: completion)
            return
        }
        if !includeUntracked,
            mergeEntries.isEmpty,
            stagedEntries.isEmpty,
            changedEntries.allSatisfy({ $0.staged == "?" })
        {
            failImmediately(String(localized: "There are no tracked changes to stash"), completion: completion)
            return
        }
        let trimmed = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var args = ["stash", "push"]
        if includeUntracked { args.append("--include-untracked") }
        if !trimmed.isEmpty { args += ["-m", trimmed] }
        perform(label: String(localized: "Stash changes"), commands: [args], completion: completion)
    }

    func stashPop(completion: (@MainActor (Bool) -> Void)? = nil) {
        if let latest = stashes.first {
            stashPop(latest, completion: completion)
            return
        }
        guard stashCount > 0 else {
            failImmediately(String(localized: "There are no stashes to pop"), completion: completion)
            return
        }
        perform(label: String(localized: "Pop stash"), commands: [["stash", "pop"]], completion: completion)
    }

    func stashApply(
        _ entry: StashEntry,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard validate(entry) else {
            completion?(false)
            return
        }
        perform(
            label: String(localized: "Apply \(entry.reference)"),
            commands: [["stash", "apply", entry.reference]],
            expectedStash: (entry.reference, entry.oid),
            completion: completion
        )
    }

    func stashPop(
        _ entry: StashEntry,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard validate(entry) else {
            completion?(false)
            return
        }
        perform(
            label: String(localized: "Pop \(entry.reference)"),
            commands: [["stash", "pop", entry.reference]],
            expectedStash: (entry.reference, entry.oid),
            completion: completion
        )
    }

    func stashDrop(
        _ entry: StashEntry,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard validate(entry) else {
            completion?(false)
            return
        }
        perform(
            label: String(localized: "Drop \(entry.reference)"),
            commands: [["stash", "drop", entry.reference]],
            requiresStableHead: false,
            expectedStash: (entry.reference, entry.oid),
            completion: completion
        )
    }

    func loadStashFiles(for entry: StashEntry) {
        loadStashFiles(for: entry) { oid, parentOID, untrackedParentOID, root in
            Self.loadStashFilesPayload(
                oid: oid,
                parentOID: parentOID,
                untrackedParentOID: untrackedParentOID,
                in: root
            )
        }
    }

    func loadStashFiles(
        for entry: StashEntry,
        loader:
            @escaping @Sendable (
                _ oid: String,
                _ parentOID: String?,
                _ untrackedParentOID: String?,
                _ root: String
            ) -> Result<StashEntry.LoadedFiles, StashEntry.LoadError>
    ) {
        guard remoteEndpoint == nil, isRepo, isCurrent(entry), !entry.oid.isEmpty else { return }
        if let cached = cachedStashFilesByOID[entry.oid] {
            applyLoadedStashFiles(cached, forOID: entry.oid)
            return
        }
        guard !loadingStashOIDs.contains(entry.oid) else { return }

        let oid = entry.oid
        let parentOID = entry.parentOID
        let untrackedParentOID = entry.untrackedParentOID
        let root = repoRoot
        let generation = contextGeneration
        guard !root.isEmpty else { return }

        loadingStashOIDs.insert(oid)
        updateStashes(withOID: oid) { stash in
            stash.isLoadingFiles = true
            stash.filesError = nil
        }

        let task = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                loader(oid, parentOID, untrackedParentOID, root)
            }
            let outcome = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            // Reject stale or cancelled completions before touching tracking sets
            // so an older request cannot clear a newer generation's active load.
            guard let self, !Task.isCancelled, self.contextGeneration == generation, self.repoRoot == root else { return }
            self.loadingStashOIDs.remove(oid)
            self.stashFileTasks.removeValue(forKey: oid)
            switch outcome {
            case .success(let loaded):
                self.cachedStashFilesByOID[oid] = loaded
                self.applyLoadedStashFiles(loaded, forOID: oid)
            case .failure(let error):
                self.updateStashes(withOID: oid) { stash in
                    stash.isLoadingFiles = false
                    stash.filesLoaded = false
                    stash.filesError = error.message
                }
            }
        }
        stashFileTasks[oid] = task
    }

    private func applyLoadedStashFiles(_ loaded: StashEntry.LoadedFiles, forOID oid: String) {
        updateStashes(withOID: oid) { stash in
            stash.files = loaded.files
            stash.omittedFileCount = loaded.omittedFileCount
            stash.hasUntrackedFiles = loaded.hasUntrackedFiles
            stash.isLoadingFiles = false
            stash.filesLoaded = true
            stash.filesError = nil
        }
    }

    private func updateStashes(withOID oid: String, mutate: (inout StashEntry) -> Void) {
        var updated = stashes
        var changed = false
        for index in updated.indices where updated[index].oid == oid {
            mutate(&updated[index])
            changed = true
        }
        if changed { stashes = updated }
    }

    func initializeRepository(completion: (@MainActor (Bool) -> Void)? = nil) {
        guard !rootPath.isEmpty else {
            failImmediately(String(localized: "Open a terminal directory first"), completion: completion)
            return
        }
        perform(
            label: String(localized: "Initialize repository"),
            commands: [["init"]],
            directory: rootPath,
            completion: completion
        )
    }

    // MARK: - Operation runner

    private var unambiguousRemote: String? {
        remotes.count == 1 ? remotes[0] : nil
    }

    private func validate(_ entry: Entry) -> Bool {
        guard isCurrent(entry) else {
            failImmediately(String(localized: "Repository changed; refresh and try the Git action again"))
            return false
        }
        return true
    }

    private func validate(_ stash: StashEntry) -> Bool {
        guard isCurrent(stash) else {
            failImmediately(String(localized: "Repository changed; refresh and try the Git action again"))
            return false
        }
        guard !stash.reference.isEmpty, !stash.reference.hasPrefix("-"), !stash.oid.isEmpty else {
            failImmediately(String(localized: "Stashes changed before this action could run. Review the updated stash list and try again."))
            return false
        }
        return true
    }

    private func perform(
        label: String,
        commands: [[String]],
        directory: String? = nil,
        requiresStableHead: Bool = true,
        requiresStableUpstream: Bool = false,
        expectedStash: (reference: String, oid: String)? = nil,
        precheck: (@Sendable (_ directory: String) -> String?)? = nil,
        onFailure: (@Sendable (_ directory: String, _ exitCode: Int32, _ output: String) -> String?)? = nil,
        worktreeOperation: (@Sendable (String) async throws -> String)? = nil,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard remoteEndpoint == nil else {
            failImmediately(
                String(localized: "Git actions on SSH projects aren’t supported yet."),
                completion: completion
            )
            return
        }
        if directory == nil && !isRepo {
            failImmediately(
                String(localized: "Repository changed; review the current directory and try the Git action again."),
                completion: completion
            )
            return
        }
        let dir = directory ?? repoRoot
        let generation = contextGeneration
        let validationRoot = rootPath
        let expectedRepositoryRoot = directory == nil && isRepo ? repoRoot : nil
        let expectedHeadOID = headOID
        let expectedBranch = branch
        let expectedUpstream = upstream
        guard !dir.isEmpty, !isBusy, !commands.isEmpty || worktreeOperation != nil else { return }

        let operationID = UUID()
        invalidateStatusRefresh()
        runningOperationID = operationID
        isBusy = true
        lastError = nil
        operation = Operation(
            id: operationID,
            label: label,
            state: .running,
            output: "",
            startedAt: Date(),
            finishedAt: nil
        )

        Task { [weak self] in
            let batch = await Task.detached(priority: .userInitiated) {
                var transcript: [String] = []
                var failureCode: Int32?
                var failureMessage: String?

                if let expectedRepositoryRoot {
                    guard Self.resolveRepositoryRoot(in: validationRoot) == expectedRepositoryRoot else {
                        let message = String(
                            localized: "Repository changed before the Git action could run. Review the current changes and try again.")
                        return CommandBatchResult(
                            output: message, failureCode: -1, failureMessage: message
                        )
                    }
                    if requiresStableHead {
                        let liveStatus = Self.runGit(
                            ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=no"],
                            in: expectedRepositoryRoot
                        )
                        let live =
                            liveStatus.status == 0
                            ? Self.parseStatus(liveStatus.stdout)
                            : nil
                        guard let live,
                            live.headOID == expectedHeadOID,
                            live.branch == expectedBranch,
                            !requiresStableUpstream || live.upstream == expectedUpstream
                        else {
                            let message =
                                requiresStableUpstream
                                ? String(
                                    localized:
                                        "Branch, HEAD, or upstream changed before the Git action could run. Review the current changes and try again."
                                )
                                : String(
                                    localized:
                                        "Branch or HEAD changed before the Git action could run. Review the current changes and try again.")
                            return CommandBatchResult(
                                output: message, failureCode: -1, failureMessage: message
                            )
                        }
                    }
                    if let expectedStash {
                        // Reflog indices shift whenever another stash is pushed, popped, or dropped.
                        // Verify the target ref still resolves to the inspected OID before mutating it.
                        let resolved = Self.runGit(
                            ["rev-parse", "--verify", "--quiet", "\(expectedStash.reference)^{commit}"],
                            in: expectedRepositoryRoot
                        )
                        let liveOID = Self.strippingTrailingLineEnding(resolved.stdout)
                        guard resolved.status == 0, liveOID == expectedStash.oid else {
                            let message = String(
                                localized:
                                    "Stashes changed before this action could run. Review the updated stash list and try again."
                            )
                            return CommandBatchResult(
                                output: message, failureCode: -1, failureMessage: message
                            )
                        }
                    }
                }

                if let precheck, let message = precheck(dir) {
                    return CommandBatchResult(
                        output: message, failureCode: -1, failureMessage: message
                    )
                }

                if let worktreeOperation {
                    do {
                        return CommandBatchResult(output: try await worktreeOperation(dir), failureCode: nil, failureMessage: nil)
                    } catch {
                        return CommandBatchResult(
                            output: error.localizedDescription, failureCode: -1, failureMessage: error.localizedDescription)
                    }
                }
                for args in commands {
                    transcript.append("$ git " + Self.displayCommand(args))
                    let run = Self.runGit(args, in: dir)
                    let text = [run.stdout, run.stderr]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "\n")
                    if !text.isEmpty { transcript.append(text) }
                    if run.status != 0 {
                        let fallback = String(localized: "Git command failed")
                        failureCode = run.status
                        if let custom = onFailure?(dir, run.status, text) {
                            transcript.append(custom)
                            failureMessage = custom
                        } else {
                            failureMessage = text.isEmpty ? fallback : text
                        }
                        break
                    }
                }
                return CommandBatchResult(
                    output: transcript.joined(separator: "\n"),
                    failureCode: failureCode,
                    failureMessage: failureMessage
                )
            }.value

            guard let self, self.runningOperationID == operationID else { return }
            self.runningOperationID = nil
            self.isBusy = false
            guard self.contextGeneration == generation,
                self.operation?.id == operationID
            else {
                // The command may have completed in the old repository, but
                // success-only follow-ups (for example moving a renamed file
                // to Trash) must never continue in the newly selected context.
                completion?(false)
                self.refresh()
                return
            }
            let finishedAt = Date()
            if let failureCode = batch.failureCode {
                self.lastError = batch.failureMessage
                self.operation = Operation(
                    id: operationID,
                    label: label,
                    state: .failed(exitCode: failureCode),
                    output: batch.output,
                    startedAt: self.operation?.startedAt ?? finishedAt,
                    finishedAt: finishedAt
                )
                completion?(false)
            } else {
                self.lastError = nil
                self.operation = Operation(
                    id: operationID,
                    label: label,
                    state: .succeeded,
                    output: batch.output.isEmpty
                        ? String(localized: "Completed successfully.")
                        : batch.output,
                    startedAt: self.operation?.startedAt ?? finishedAt,
                    finishedAt: finishedAt
                )
                completion?(true)
            }
            self.refresh()
        }
    }

    private func failImmediately(
        _ message: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !isBusy else {
            completion?(false)
            return
        }
        lastError = message
        operation = Operation(
            id: UUID(),
            label: String(localized: "Git action"),
            state: .failed(exitCode: -1),
            output: message,
            startedAt: Date(),
            finishedAt: Date()
        )
        completion?(false)
    }

    private func trash(paths: [String], label: String, completedBefore: String? = nil) {
        guard !paths.isEmpty, !isBusy else { return }
        guard remoteEndpoint == nil else {
            failImmediately(
                String(localized: "Git actions on SSH projects aren’t supported yet.")
            )
            return
        }
        let base = URL(fileURLWithPath: repoRoot, isDirectory: true)
        let expectedRepositoryRoot = repoRoot
        let expectedHeadOID = headOID
        let expectedBranch = branch
        let validationRoot = rootPath
        let generation = contextGeneration
        let operationID = UUID()
        invalidateStatusRefresh()
        runningOperationID = operationID
        isBusy = true
        lastError = nil
        operation = Operation(
            id: operationID, label: label, state: .running, output: "",
            startedAt: Date(), finishedAt: nil
        )

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                guard Self.resolveRepositoryRoot(in: validationRoot) == expectedRepositoryRoot else {
                    return TrashResult(
                        moved: [],
                        failure: String(
                            localized: "Repository changed before the file action could run. Review the current changes and try again.")
                    )
                }
                let liveStatus = Self.runGit(
                    ["status", "--porcelain=v2", "--branch", "-z", "--untracked-files=no"],
                    in: expectedRepositoryRoot
                )
                let live = liveStatus.status == 0 ? Self.parseStatus(liveStatus.stdout) : nil
                guard let live,
                    live.headOID == expectedHeadOID,
                    live.branch == expectedBranch
                else {
                    return TrashResult(
                        moved: [],
                        failure: String(
                            localized: "Branch or HEAD changed before the file action could run. Review the current changes and try again.")
                    )
                }
                var moved: [String] = []
                var failure: String?
                for path in paths {
                    do {
                        try FileManager.default.trashItem(
                            at: base.appendingPathComponent(path), resultingItemURL: nil
                        )
                        moved.append(path)
                    } catch {
                        failure = error.localizedDescription
                        break
                    }
                }
                return TrashResult(moved: moved, failure: failure)
            }.value

            guard let self, self.runningOperationID == operationID else { return }
            self.runningOperationID = nil
            self.isBusy = false
            guard self.contextGeneration == generation,
                self.operation?.id == operationID
            else {
                self.refresh()
                return
            }
            let finishedAt = Date()
            if let failure = result.failure {
                let completedResult = completedBefore.map { $0 + "\n" } ?? ""
                let partialResult =
                    result.moved.isEmpty
                    ? ""
                    : "\n\n" + String(localized: "Moved to Trash before the failure:") + "\n"
                        + result.moved.joined(separator: "\n")
                let output = completedResult + failure + partialResult
                self.lastError =
                    result.moved.isEmpty
                    ? completedResult + failure
                    : completedResult
                        + String(
                            localized: "\(failure) (\(result.moved.count) items were already moved to Trash.)"
                        )
                self.operation = Operation(
                    id: operationID, label: label, state: .failed(exitCode: -1),
                    output: output, startedAt: self.operation?.startedAt ?? finishedAt,
                    finishedAt: finishedAt
                )
            } else {
                let output = [
                    completedBefore,
                    String(localized: "Moved to Trash:") + "\n"
                        + result.moved.joined(separator: "\n"),
                ].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n")
                self.operation = Operation(
                    id: operationID, label: label, state: .succeeded,
                    output: output,
                    startedAt: self.operation?.startedAt ?? finishedAt,
                    finishedAt: finishedAt
                )
            }
            self.refresh()
        }
    }

    private nonisolated struct CommandBatchResult: Sendable {
        let output: String
        let failureCode: Int32?
        let failureMessage: String?
    }

    private nonisolated struct TrashResult: Sendable {
        let moved: [String]
        let failure: String?
    }

    private func invalidateStatusRefresh() {
        statusRequestID &+= 1
        // Rejecting a stale result alone still leaves every remaining Git
        // command running after a project switch or mutation starts.
        statusTask?.cancel()
        statusTask = nil
        statusWatchdog?.cancel()
        statusWatchdog = nil
        isRefreshing = false
        isLoadingMoreCommits = false
        refreshPending = false
    }

    private nonisolated static func displayCommand(_ args: [String]) -> String {
        let safeCharacters = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "_@%+=:,./-")
        )
        return args.map { arg in
            guard arg.isEmpty || arg.unicodeScalars.contains(where: { !safeCharacters.contains($0) }) else {
                return arg
            }
            return "'" + arg.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }

    // MARK: - Status

    private func clearRepositoryState(
        preserveIdentity: Bool = false,
        preserveFailedOperation: Bool = false
    ) {
        let failedOperation = preserveFailedOperation ? operation : nil
        let failedError = preserveFailedOperation ? lastError : nil
        topLevel = ""
        isRepo = false
        branch = nil
        headOID = nil
        hasHead = true
        upstream = nil
        ahead = 0
        behind = 0
        hasUpstream = false
        lineAdditions = 0
        lineDeletions = 0
        mergeEntries = []
        stagedEntries = []
        changedEntries = []
        directoryDecorations = [:]
        fileDecorations = [:]
        ignoredPaths = []
        branches = []
        defaultBranch = nil
        worktrees = []
        remotes = []
        recentCommits = []
        hasMoreRecentCommits = false
        isLoadingMoreCommits = false
        repositoryOperation = nil
        stashes = []
        stashCount = 0
        cachedStashFilesByOID.removeAll()
        loadingStashOIDs.removeAll()
        stashFileTasks.values.forEach { $0.cancel() }
        stashFileTasks.removeAll()
        invalidateStatusRefresh()
        isBusy = runningOperationID != nil
        operation = failedOperation
        lastError = failedError
        statusError = nil
        detailError = nil
        if !preserveIdentity { repositoryIdentity = "" }
    }

    private func apply(_ loadResult: StatusLoadResult) {
        switch loadResult {
        case .notRepository:
            // A refresh can finish after a user action starts. Do not let a
            // transient status failure erase the active operation/result.
            if isBusy { return }
            let preserveFailure: Bool
            if let operation, case .failed = operation.state {
                preserveFailure = true
            } else {
                preserveFailure = false
            }
            clearRepositoryState(preserveFailedOperation: preserveFailure)
            return
        case .failed(let message):
            if isBusy { return }
            let preserveFailure: Bool
            if let operation, case .failed = operation.state {
                preserveFailure = true
            } else {
                preserveFailure = false
            }
            clearRepositoryState(
                preserveIdentity: true,
                preserveFailedOperation: preserveFailure
            )
            statusError = message
            return
        case .repository(let result):
            statusError = nil
            applyRepository(result)
        }
    }

    private func applyRepository(_ result: StatusResult) {
        let sameRepository = topLevel == result.topLevel
        isRepo = true
        branch = result.branch
        headOID = result.headOID
        hasHead = result.hasHead
        upstream = result.upstream
        ahead = result.ahead
        behind = result.behind
        hasUpstream = result.upstream != nil
        lineAdditions = result.lineAdditions
        lineDeletions = result.lineDeletions
        topLevel = result.topLevel
        repositoryIdentity = result.topLevel
        if !sameRepository || result.loadedDetails.contains(.branches) { branches = result.branches }
        if !sameRepository || result.loadedDetails.contains(.defaultBranch) { defaultBranch = result.defaultBranch }
        if !sameRepository || result.loadedDetails.contains(.worktrees) { worktrees = result.worktrees }
        if !sameRepository || result.loadedDetails.contains(.remotes) { remotes = result.remotes }
        if !sameRepository || result.loadedDetails.contains(.history) {
            recentCommits = result.recentCommits
            hasMoreRecentCommits = result.hasMoreRecentCommits
        }
        if !sameRepository || result.loadedDetails.contains(.operation) { repositoryOperation = result.repositoryOperation }
        if !sameRepository {
            cachedStashFilesByOID.removeAll()
            loadingStashOIDs.removeAll()
        }
        if !sameRepository || result.loadedDetails.contains(.stash) {
            stashCount = result.stashCount
            let activeOIDs = Set(result.stashes.map(\.oid))
            cachedStashFilesByOID = cachedStashFilesByOID.filter { activeOIDs.contains($0.key) }
            stashes = result.stashes.map { stash in
                var stash = stash
                stash.repositoryRoot = result.topLevel
                if let cached = cachedStashFilesByOID[stash.oid] {
                    stash.files = cached.files
                    stash.omittedFileCount = cached.omittedFileCount
                    stash.hasUntrackedFiles = cached.hasUntrackedFiles
                    stash.filesLoaded = true
                } else if loadingStashOIDs.contains(stash.oid) {
                    stash.isLoadingFiles = true
                }
                return stash
            }
        }
        detailError = result.detailError

        let entries = result.entries.map { entry in
            var entry = entry
            entry.repositoryRoot = result.topLevel
            if let fingerprints = result.reviewFingerprints[entry.path] {
                entry.stagedReviewFingerprint = fingerprints.staged
                entry.worktreeReviewFingerprint = fingerprints.worktree
            }
            return entry
        }
        // parseStatus already guarantees entries are unique per path, but a
        // stray duplicate must degrade to a deterministic decoration instead of
        // trapping the whole app on duplicate keys.
        let decorations = Dictionary(
            entries.map { ($0.path, Self.fileDecoration(for: $0)) },
            uniquingKeysWith: { first, _ in first }
        )
        directoryDecorations = Self.directoryDecorations(for: decorations)
        fileDecorations = decorations
        ignoredPaths = result.ignoredPaths
        mergeEntries = entries.filter(\.isConflict)
        stagedEntries = entries.filter {
            !$0.isConflict && $0.staged != "." && $0.staged != "?"
        }
        changedEntries = entries.filter {
            !$0.isConflict && $0.unstaged != "."
        }
        DiffReviewStore.shared.replaceCurrentSnapshots(
            entries.flatMap { entry in
                [entry.reviewSnapshot(staged: true), entry.reviewSnapshot(staged: false)]
                    .compactMap { $0 }
            },
            repositoryRoot: result.topLevel
        )
    }

    nonisolated enum StatusLoadResult: Equatable, Sendable {
        case repository(StatusResult)
        case notRepository
        case failed(String)
    }

    nonisolated struct ReviewFingerprints: Equatable, Sendable {
        var staged: String?
        var worktree: String?
    }

    nonisolated struct StatusResult: Equatable, Sendable {
        enum Detail: Hashable, Sendable {
            case branches, defaultBranch, worktrees, remotes, history, operation, stash
        }

        var branch: String?
        var headOID: String?
        var hasHead = true
        var upstream: String?
        var ahead = 0
        var behind = 0
        var lineAdditions = 0
        var lineDeletions = 0
        var topLevel = ""
        var entries: [Entry] = []
        var reviewFingerprints: [String: ReviewFingerprints] = [:]
        var ignoredPaths: Set<String> = []
        var branches: [String] = []
        var defaultBranch: String?
        var worktrees: [Worktree] = []
        var remotes: [String] = []
        var recentCommits: [RecentCommit] = []
        var hasMoreRecentCommits = false
        var repositoryOperation: String?
        var stashes: [StashEntry] = []
        var stashCount = 0
        var loadedDetails: Set<Detail> = []
        var detailError: String?

        mutating func preserveUnavailableDetails(from previous: StatusResult) {
            guard topLevel == previous.topLevel else { return }
            for detail in previous.loadedDetails.subtracting(loadedDetails) {
                switch detail {
                case .branches: branches = previous.branches
                case .defaultBranch: defaultBranch = previous.defaultBranch
                case .worktrees: worktrees = previous.worktrees
                case .remotes: remotes = previous.remotes
                case .history:
                    recentCommits = previous.recentCommits
                    hasMoreRecentCommits = previous.hasMoreRecentCommits
                case .operation: repositoryOperation = previous.repositoryOperation
                case .stash:
                    stashes = previous.stashes
                    stashCount = previous.stashCount
                }
                loadedDetails.insert(detail)
            }
        }
    }

    /// Runs Git while draining stdout and stderr without blocking pipe readers.
    nonisolated static func runGit(
        _ args: [String], in dir: String, timeout: TimeInterval? = nil
    ) -> (status: Int32, stdout: String, stderr: String) {
        let result = GitCommandRunner.runData(args, in: dir, limit: .max, timeout: timeout)
        let output = String(decoding: result.stdout, as: UTF8.self)
        var errorOutput = result.stderr
        if result.status == -2 {
            let timeoutMessage = String(localized: "Git did not respond in time.")
            if !errorOutput.isEmpty, !errorOutput.hasSuffix("\n") {
                errorOutput += "\n"
            }
            errorOutput += timeoutMessage
        }
        return (result.status, output, errorOutput)
    }

    /// Runs Git over SSH for an SSH project. Three bounded commands replace
    /// the local probe: resolve the repository, read porcelain status, and
    /// total the pending diff. Details that would need more round trips
    /// (branches, worktrees, history) stay empty until a later slice.
    private nonisolated static func runRemoteGitStatus(
        endpoint: SSHEndpoint,
        authentication: SSHAuthentication,
        credentialID: UUID?,
        in root: String,
        recentCommitLimit: Int
    ) -> StatusLoadResult {
        let transport = OpenSSHTransport()
        do {
            let top = try transport.run(
                endpoint: endpoint,
                command: ["/usr/bin/git", "-C", root, "rev-parse", "--show-toplevel"],
                authentication: authentication,
                credentialID: credentialID
            )
            let resolvedRoot = strippingTrailingLineEnding(top.stdout)
            guard !resolvedRoot.isEmpty else {
                return .failed(String(localized: "Git returned an empty repository path."))
            }
            let status = try transport.run(
                endpoint: endpoint,
                command: [
                    "/usr/bin/git", "-C", resolvedRoot,
                    "status", "--porcelain=v2", "--branch", "-z", "--untracked-files=all",
                ],
                authentication: authentication,
                credentialID: credentialID
            )
            var result = parseStatus(status.stdout)
            result.topLevel = resolvedRoot
            let diff = try transport.run(
                endpoint: endpoint,
                command: [
                    "/usr/bin/git", "-C", resolvedRoot, "diff", "--numstat",
                    result.hasHead ? "HEAD" : "--cached", "--",
                ],
                authentication: authentication,
                credentialID: credentialID
            )
            if !diff.stdout.isEmpty {
                let totals = parseNumstat(diff.stdout)
                result.lineAdditions = totals.additions
                result.lineDeletions = totals.deletions
            }
            return .repository(result)
        } catch let error as OpenSSHTransport.TransportError {
            switch error {
            case .failed(let status, let output):
                let text = [output.stderr, output.stdout]
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .first { !$0.isEmpty }
                if status == 128,
                    let text,
                    text.localizedCaseInsensitiveContains("not a git repository")
                {
                    return .notRepository
                }
                return .failed(text ?? error.localizedDescription)
            case .timedOut:
                return .failed(error.localizedDescription)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Resolves the active repository and distinguishes a normal non-repo
    /// directory from an actual Git failure that the UI should surface.
    private nonisolated static func runGitStatus(
        in root: String,
        recentCommitLimit: Int,
        commandRunner: ([String], String, TimeInterval) -> (status: Int32, stdout: String, stderr: String) = {
            runGit($0, in: $1, timeout: $2)
        },
        reviewCommandRunner: ([String], String, TimeInterval) -> GitCommandDataResult = {
            GitCommandRunner.runData($0, in: $1, limit: .max, timeout: $2)
        }
    ) -> StatusLoadResult {
        // A filesystem, Git helper, or corrupt repository must not leave the
        // initial sidebar spinner running forever. Share one deadline across
        // the full snapshot instead of allowing every detail command its own
        // timeout.
        let deadline = Date().addingTimeInterval(10)
        let timeoutMessage = String(localized: "Git did not respond in time.")
        func statusGit(
            _ args: [String], in directory: String
        ) -> (status: Int32, stdout: String, stderr: String) {
            guard !Task.isCancelled else { return (-3, "", "") }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return (-2, "", timeoutMessage) }
            return commandRunner(args, directory, remaining)
        }
        func reviewGit(_ args: [String], _ directory: String) -> GitCommandDataResult {
            guard !Task.isCancelled else {
                return GitCommandDataResult(status: -3, stdout: Data(), stderr: "", truncated: false)
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else {
                return GitCommandDataResult(status: -2, stdout: Data(), stderr: timeoutMessage, truncated: false)
            }
            return reviewCommandRunner(args, directory, remaining)
        }

        let top = statusGit(["rev-parse", "--show-toplevel"], in: root)
        guard top.status == 0 else {
            let failure = gitFailureMessage(
                top,
                fallback: String(localized: "Unable to locate the Git repository.")
            )
            if top.status == 128,
                failure.localizedCaseInsensitiveContains("not a git repository"),
                !containsGitMetadata(atOrAbove: root)
            {
                return .notRepository
            }
            return .failed(failure)
        }
        let resolvedRoot = strippingTrailingLineEnding(top.stdout)
        guard !resolvedRoot.isEmpty else {
            return .failed(String(localized: "Git returned an empty repository path."))
        }
        let status = statusGit(
            [
                "status", "--porcelain=v2", "--branch", "-z",
                "--untracked-files=all", "--ignored=matching",
            ],
            in: resolvedRoot
        )
        guard status.status == 0, status.stdout.hasPrefix("# branch.") else {
            return .failed(
                gitFailureMessage(
                    status,
                    fallback: String(localized: "Unable to read Git status.")
                )
            )
        }
        var result = parseStatus(status.stdout)
        result.topLevel = resolvedRoot

        let diff = statusGit(
            result.hasHead
                ? ["diff", "--numstat", "HEAD", "--"]
                : ["diff", "--numstat", "--cached", "--"],
            in: resolvedRoot
        )
        if diff.status == 0 {
            let totals = parseNumstat(diff.stdout)
            result.lineAdditions = totals.additions
            result.lineDeletions = totals.deletions
        }
        // An unborn branch has no HEAD to compare against. Its cached diff is
        // the initial snapshot; add any edits made after staging as a second
        // layer so the toolbar still reflects all pending work.
        if !result.hasHead {
            let unstaged = statusGit(["diff", "--numstat", "--"], in: resolvedRoot)
            if unstaged.status == 0 {
                let totals = parseNumstat(unstaged.stdout)
                result.lineAdditions += totals.additions
                result.lineDeletions += totals.deletions
            }
        }
        // `git diff` intentionally omits untracked files. Count their text
        // lines as additions so the compact toolbar totals cover all pending
        // work reported by the porcelain snapshot.
        result.lineAdditions += untrackedLineAdditions(
            for: result.entries,
            in: resolvedRoot
        )

        let repoRoot = resolvedRoot
        func recordFailure(_ output: (status: Int32, stdout: String, stderr: String)) {
            if result.detailError == nil {
                result.detailError = gitFailureMessage(
                    output, fallback: String(localized: "Unable to read Git status.")
                )
            }
        }

        // Short refs gain a heads/ prefix when a tag shares the branch name.
        let refs = statusGit(
            ["for-each-ref", "--format=%(refname:strip=2)", "refs/heads/"], in: repoRoot
        )
        if refs.status == 0 {
            result.branches = refs.stdout.split(separator: "\n").map(String.init).sorted()
            result.loadedDetails.insert(.branches)
        } else {
            recordFailure(refs)
        }

        let worktreeRun = statusGit(["worktree", "list", "--porcelain", "-z"], in: repoRoot)
        if worktreeRun.status == 0 {
            result.worktrees = parseWorktrees(worktreeRun.stdout, currentRoot: repoRoot)
            result.loadedDetails.insert(.worktrees)
        } else {
            recordFailure(worktreeRun)
        }

        let remoteRun = statusGit(["remote"], in: repoRoot)
        if remoteRun.status == 0 {
            result.remotes = remoteRun.stdout.split(separator: "\n").map(String.init).sorted()
            result.loadedDetails.insert(.remotes)
        } else {
            recordFailure(remoteRun)
        }

        // A clone records its remote's default branch as a symbolic HEAD.
        // Prefer origin when more than one remote is present because that is
        // the repository the local branch list conventionally belongs to.
        if result.loadedDetails.contains(.branches), result.loadedDetails.contains(.remotes),
            let remote = result.remotes.contains("origin") ? "origin" : result.remotes.first
        {
            let remoteHead = statusGit(
                ["symbolic-ref", "--quiet", "refs/remotes/\(remote)/HEAD"],
                in: repoRoot
            )
            let prefix = "refs/remotes/\(remote)/"
            let ref = strippingTrailingLineEnding(remoteHead.stdout)
            if remoteHead.status == 0, ref.unicodeScalars.starts(with: prefix.unicodeScalars) {
                let branch = String(ref.unicodeScalars.dropFirst(prefix.unicodeScalars.count))
                if result.branches.contains(branch) {
                    result.defaultBranch = branch
                }
            }
            if remoteHead.status == 0 || remoteHead.status == 1 {
                result.loadedDetails.insert(.defaultBranch)
            } else {
                recordFailure(remoteHead)
            }
        } else if result.loadedDetails.contains(.remotes), result.remotes.isEmpty {
            result.loadedDetails.insert(.defaultBranch)
        }

        // NUL-delimited name-status records preserve every valid path while
        // supplying the nested file rows used by the native commit graph.
        let log =
            result.hasHead
            ? statusGit(
                [
                    "log", "-n", "\(recentCommitLimit + 1)", "--decorate=short", "--no-show-signature",
                    "--pretty=format:%H%x00%h%x00%s%x00%an%x00%ct%x00%P%x00%D%x00",
                    "--name-status", "-z",
                ], in: repoRoot) : (status: Int32(0), stdout: "", stderr: "")
        if log.status == 0 {
            let commits = parseRecentCommits(log.stdout)
            result.hasMoreRecentCommits = commits.count > recentCommitLimit
            result.recentCommits = Array(commits.prefix(recentCommitLimit))
            result.loadedDetails.insert(.history)
        } else {
            recordFailure(log)
        }

        let stash = statusGit(
            ["rev-list", "--walk-reflogs", "--count", "--ignore-missing", "refs/stash"], in: repoRoot
        )
        if stash.status == 0 {
            let count = Int(stash.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
            result.stashCount = count
            if count == 0 {
                result.stashes = []
                result.loadedDetails.insert(.stash)
            } else {
                // Skip spawning `git stash list` when no stashes exist; when present,
                // NUL-delimited records with an ASCII unit separator preserve messages
                // containing pipes, colons, quotes, or control characters.
                let stashList = statusGit(
                    [
                        "stash", "list", "-n", "\(Self.maximumStashEntries)",
                        "--no-show-signature", "--no-notes", "-z",
                        "--format=%H%x1f%gd%x1f%ct%x1f%P%x1f%gs",
                    ],
                    in: repoRoot
                )
                if stashList.status == 0 {
                    result.stashes = parseStashes(stashList.stdout)
                    result.loadedDetails.insert(.stash)
                } else {
                    recordFailure(stashList)
                }
            }
        } else {
            recordFailure(stash)
        }

        let gitDir = statusGit(["rev-parse", "--absolute-git-dir"], in: repoRoot)
        if gitDir.status == 0 {
            let path = strippingTrailingLineEnding(gitDir.stdout)
            result.repositoryOperation = detectRepositoryOperation(gitDirectory: path)
            result.loadedDetails.insert(.operation)
        } else {
            recordFailure(gitDir)
        }
        // Details must get their budget before review metadata; a costly diff
        // must not make valid branch/history data look like successful emptiness.
        result.reviewFingerprints = reviewFingerprints(
            for: result.entries, hasHead: result.hasHead, in: resolvedRoot,
            deadline: deadline, runGit: reviewGit
        )
        return .repository(result)
    }

    /// Hashes staged/worktree layers in batches rather than spawning one Git
    /// process per file. Untracked files are read directly under the same deadline.
    private nonisolated static func reviewFingerprints(
        for entries: [Entry],
        hasHead: Bool,
        in root: String,
        deadline: Date,
        runGit: DiffReviewFingerprint.GitRunner
    ) -> [String: ReviewFingerprints] {
        var fingerprints: [String: ReviewFingerprints] = [:]
        let stagedEntries = entries.filter {
            !$0.isConflict && $0.staged != "." && $0.staged != "?"
        }
        let worktreeEntries = entries.filter {
            !$0.isConflict && $0.unstaged != "."
        }

        func load(_ entries: [Entry], layer: DiffReviewLayer) {
            let tracked = entries.filter { !($0.isUntracked && layer == .worktree) }
            let paths = tracked.flatMap { entry in
                [entry.path]
                    + (layer == .staged || entry.isWorktreeRename || entry.isWorktreeCopy
                        ? entry.origPath.map { [$0] } ?? [] : [])
            }
            let patches = DiffReviewFingerprint.trackedPatches(
                for: paths, layer: layer, hasHead: hasHead, in: root, runGit: runGit
            )
            for entry in entries {
                guard !Task.isCancelled, Date() < deadline else { break }
                let digest: String?
                if layer == .worktree && entry.isUntracked {
                    digest = DiffReviewFingerprint.load(
                        path: entry.path, layer: layer, hasHead: hasHead,
                        untracked: true, in: root, runGit: runGit
                    )
                } else if let patches {
                    digest = DiffReviewFingerprint.fingerprint(
                        path: entry.path,
                        originalPath: layer == .staged || entry.isWorktreeRename || entry.isWorktreeCopy
                            ? entry.origPath : nil,
                        patches: patches
                    )
                } else {
                    digest = nil
                }
                guard let digest else { continue }
                var value = fingerprints[entry.path] ?? ReviewFingerprints()
                switch layer {
                case .staged: value.staged = digest
                case .worktree: value.worktree = digest
                }
                fingerprints[entry.path] = value
            }
        }

        load(stagedEntries, layer: .staged)
        load(worktreeEntries, layer: .worktree)
        return fingerprints
    }

    private nonisolated static func resolveRepositoryRoot(in root: String) -> String? {
        let top = runGit(["rev-parse", "--show-toplevel"], in: root)
        guard top.status == 0 else { return nil }
        let path = strippingTrailingLineEnding(top.stdout)
        return path.isEmpty ? nil : path
    }

    /// A malformed `.git` directory/file can produce the same rev-parse text
    /// as a plain folder. Preserve that as an actionable status error instead
    /// of offering to initialize a nested repository on top of broken metadata.
    private nonisolated static func containsGitMetadata(atOrAbove root: String) -> Bool {
        let fm = FileManager.default
        // Walk path strings, not URLs: `URL.deletingLastPathComponent()` keeps
        // appending ".." at the filesystem root, so a URL ascent never
        // reaches its fixed point and spins forever. The NSString walk
        // terminates at "/".
        var directory =
            URL(fileURLWithPath: root, isDirectory: true)
            .standardizedFileURL.path as NSString
        while true {
            if fm.fileExists(atPath: directory.appendingPathComponent(".git")) {
                return true
            }
            let parent = directory.deletingLastPathComponent as NSString
            if parent.isEqual(to: directory as String) { return false }
            directory = parent
        }
    }

    private nonisolated static func strippingTrailingLineEnding(_ value: String) -> String {
        var value = value
        if value.hasSuffix("\n") { value.removeLast() }
        if value.hasSuffix("\r") { value.removeLast() }
        return value
    }

    private nonisolated static func gitFailureMessage(
        _ run: (status: Int32, stdout: String, stderr: String), fallback: String
    ) -> String {
        let message = [run.stderr, run.stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return message ?? fallback
    }

    /// Parses NUL-delimited porcelain v2. Unlike Git's default quoted output,
    /// this preserves spaces, quotes, tabs, and newlines in file names.
    nonisolated static func parseStatus(_ output: String) -> StatusResult {
        let records = output.unicodeScalars.split(separator: "\0", omittingEmptySubsequences: true)
        var result = StatusResult()
        var index = 0
        // Porcelain v2 can report the same path twice: when a file was removed
        // from the index (`git rm --cached`, `git update-index --force-remove`)
        // but still exists in the worktree, git lists it as a staged deletion
        // ("1 D.") and again as untracked ("? "). Git's own v1 short format
        // shows only the deletion, and every consumer keys rows by path
        // (Entry.id == path), so the first record for a path wins.
        var parsedPaths: Set<String> = []
        func addEntry(_ entry: Entry) {
            guard parsedPaths.insert(entry.path).inserted else { return }
            result.entries.append(entry)
        }
        while index < records.count {
            let record = records[index]
            if record.starts(with: "# branch.oid ".unicodeScalars) {
                let oid = String(record.dropFirst("# branch.oid ".count))
                result.hasHead = oid != "(initial)"
                result.headOID = result.hasHead ? oid : nil
            } else if record.starts(with: "# branch.head ".unicodeScalars) {
                let name = String(record.dropFirst("# branch.head ".count))
                result.branch = name == "(detached)" ? "detached HEAD" : name
            } else if record.starts(with: "# branch.upstream ".unicodeScalars) {
                result.upstream = String(record.dropFirst("# branch.upstream ".count))
            } else if record.starts(with: "# branch.ab ".unicodeScalars) {
                let parts = record.dropFirst("# branch.ab ".count).split(separator: " ")
                for part in parts {
                    if part.first == "+" { result.ahead = Int(String(part.dropFirst())) ?? 0 }
                    if part.first == "-" { result.behind = Int(String(part.dropFirst())) ?? 0 }
                }
            } else if record.starts(with: "1 ".unicodeScalars) {
                let fields = record.split(separator: " ", maxSplits: 8)
                if fields.count == 9, fields[1].count == 2 {
                    let xy = Array(String(fields[1]))
                    addEntry(
                        Entry(path: String(fields[8]), staged: xy[0], unstaged: xy[1])
                    )
                }
            } else if record.starts(with: "2 ".unicodeScalars) {
                let fields = record.split(separator: " ", maxSplits: 9)
                if fields.count == 10, fields[1].count == 2, index + 1 < records.count {
                    let xy = Array(String(fields[1]))
                    // With -z, the destination is in this record and the
                    // original path is the following NUL-delimited token.
                    addEntry(
                        Entry(
                            path: String(fields[9]), staged: xy[0], unstaged: xy[1],
                            origPath: String(records[index + 1])
                        )
                    )
                    index += 1
                }
            } else if record.starts(with: "u ".unicodeScalars) {
                let fields = record.split(separator: " ", maxSplits: 10)
                if fields.count == 11, fields[1].count == 2 {
                    let xy = Array(String(fields[1]))
                    addEntry(
                        Entry(
                            path: String(fields[10]), staged: xy[0], unstaged: xy[1],
                            isConflict: true
                        )
                    )
                }
            } else if record.starts(with: "? ".unicodeScalars) {
                addEntry(
                    Entry(path: String(record.dropFirst(2)), staged: "?", unstaged: "?")
                )
            } else if record.starts(with: "! ".unicodeScalars) {
                result.ignoredPaths.insert(String(record.dropFirst(2)))
            }
            index += 1
        }
        return result
    }

    nonisolated static func parseWorktrees(
        _ output: String, currentRoot: String
    ) -> [Worktree] {
        let current = SessionWorktreeService.canonical(currentRoot)
        return SessionWorktreeService.parseWorktrees(output).map {
            Worktree(
                path: $0.path, headOID: $0.headOID, branch: $0.branch,
                isBare: $0.isBare, isCurrent: $0.path == current)
        }
    }

    /// Adds the numeric columns from `git diff --numstat`. Binary-file rows
    /// use `-` instead of a count and therefore contribute zero lines.
    nonisolated static func parseNumstat(_ output: String) -> (additions: Int, deletions: Int) {
        output.split(separator: "\n").reduce(into: (additions: 0, deletions: 0)) { total, row in
            let fields = row.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count >= 2 else { return }
            total.additions += Int(fields[0]) ?? 0
            total.deletions += Int(fields[1]) ?? 0
        }
    }

    /// Git's numstat output has no representation for untracked files. Mirror
    /// its new-text-file behavior without spawning one Git process per path.
    private nonisolated static func untrackedLineAdditions(
        for entries: [Entry], in root: String
    ) -> Int {
        let rootURL = URL(fileURLWithPath: root, isDirectory: true).standardizedFileURL
        let rootPrefix = rootURL.path.hasSuffix("/") ? rootURL.path : rootURL.path + "/"

        // Line totals are secondary metadata. Keep generated or accidentally
        // enormous untracked trees from delaying the repository itself.
        let maximumFiles = 2_048
        let maximumFileBytes = 8 * 1_024 * 1_024
        var remainingBytes = 32 * 1_024 * 1_024
        var visitedFiles = 0
        var total = 0
        for entry in entries where entry.staged == "?" {
            guard !Task.isCancelled, visitedFiles < maximumFiles, remainingBytes > 0 else { break }
            visitedFiles += 1
            let fileURL = rootURL.appendingPathComponent(entry.path).standardizedFileURL
            guard fileURL.path.unicodeScalars.starts(with: rootPrefix.unicodeScalars) else { continue }
            let count = textLineCount(
                at: fileURL,
                maximumBytes: min(maximumFileBytes, remainingBytes)
            )
            total += count.lines
            remainingBytes -= count.bytesRead
        }
        return total
    }

    /// Counts logical lines while using Git's usual NUL-byte binary heuristic.
    /// Symlink content is its destination path, which is one added line.
    private nonisolated static func textLineCount(
        at url: URL,
        maximumBytes: Int
    ) -> (lines: Int, bytesRead: Int) {
        guard !Task.isCancelled else { return (0, 0) }
        var entry = stat()
        guard lstat(url.path, &entry) == 0 else { return (0, 0) }
        if entry.st_mode & S_IFMT == S_IFLNK { return (1, 0) }
        guard entry.st_mode & S_IFMT == S_IFREG, entry.st_size <= maximumBytes else { return (0, 0) }
        guard entry.st_size > 0 else { return (0, 0) }
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return (0, 0) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var before = stat()
        guard fstat(descriptor, &before) == 0,
            before.st_mode & S_IFMT == S_IFREG,
            before.st_size > 0, before.st_size <= maximumBytes
        else { return (0, 0) }

        let fileSize = Int(before.st_size)
        let binaryProbeSize = 8_000
        var byteCount = 0
        var newlineCount = 0
        var lastByte: UInt8?
        do {
            while byteCount < fileSize {
                guard !Task.isCancelled else { return (0, byteCount) }
                let readSize = byteCount < binaryProbeSize ? binaryProbeSize - byteCount : 64 * 1_024
                guard let chunk = try handle.read(upToCount: min(readSize, fileSize - byteCount)),
                    !chunk.isEmpty
                else { return (0, byteCount) }
                let isBinary = byteCount < binaryProbeSize && chunk.contains(0)
                byteCount += chunk.count
                if isBinary { return (0, byteCount) }
                newlineCount += chunk.reduce(into: 0) { count, byte in
                    if byte == 0x0A { count += 1 }
                }
                lastByte = chunk.last
            }
        } catch {
            return (0, byteCount)
        }

        var after = stat()
        guard !Task.isCancelled, fstat(descriptor, &after) == 0,
            before.st_size == after.st_size,
            before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
            before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
            before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
            before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
        else { return (0, byteCount) }
        return (newlineCount + (lastByte == 0x0A ? 0 : 1), byteCount)
    }

    private static func fileDecoration(for entry: Entry) -> FileDecoration {
        let statuses = [entry.staged, entry.unstaged]
        if entry.isConflict || statuses.contains("U") { return .conflict }
        if statuses.contains("?") { return .untracked }
        if entry.staged == "A" { return .added }
        if statuses.contains("D") { return .deleted }
        if statuses.contains("R") { return .renamed }
        if statuses.contains("C") { return .copied }
        return .modified
    }

    nonisolated static func parseRecentCommits(_ output: String) -> [RecentCommit] {
        let chunks = output.split(separator: "\u{0}", omittingEmptySubsequences: false)
        var commits: [RecentCommit] = []
        var index = 0
        while index < chunks.count {
            // Git adds a NUL between commits. Consume the fixed header first
            // so empty parent/ref fields and controls in user text stay data.
            if chunks[index].isEmpty {
                index += 1
                continue
            }
            guard index + 7 < chunks.count,
                let timestamp = TimeInterval(chunks[index + 4])
            else { break }
            let fields = Array(chunks[index ..< index + 7])
            index += 7

            var files: [RecentCommit.FileChange] = []
            var omittedFileCount = 0
            while index < chunks.count, !chunks[index].isEmpty {
                // Only the first status has Git's header newline. Paths may
                // contain newlines or look like headers/statuses themselves.
                let token =
                    chunks[index].hasPrefix("\n")
                    ? chunks[index].dropFirst() : chunks[index]
                guard let status = token.first, "ACDMRTUXB".contains(status),
                    token.dropFirst().allSatisfy({ ("0" ... "9").contains($0) })
                else {
                    return commits
                }
                let pathCount = status == "R" || status == "C" ? 2 : 1
                guard index + pathCount + 1 < chunks.count,
                    !chunks[index + 1].isEmpty,
                    pathCount == 1 || !chunks[index + 2].isEmpty
                else { return commits }
                // Keep the row list bounded, but do not stop reading. The
                // omitted records stay real paths and are not replaced with a
                // placeholder; leaving them unread would shift the next commit.
                if files.count < Self.maximumRetainedCommitFiles {
                    files.append(
                        .init(
                            status: status,
                            path: String(chunks[index + pathCount]),
                            originalPath: pathCount == 2 ? String(chunks[index + 1]) : nil
                        ))
                } else {
                    omittedFileCount += 1
                }
                index += pathCount + 1
            }

            let parentHash = fields[5]
                .split(separator: " ")
                .first
                .map(String.init)
            let references = fields[6]
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            commits.append(
                RecentCommit(
                    hash: String(fields[0]), shortHash: String(fields[1]),
                    subject: String(fields[2]), author: String(fields[3]),
                    date: Date(timeIntervalSince1970: timestamp),
                    parentHash: parentHash,
                    references: references,
                    files: files,
                    omittedFileCount: omittedFileCount
                ))
        }
        return commits
    }

    nonisolated static func parseStashes(_ output: String) -> [StashEntry] {
        // Records are NUL-delimited (`git stash list -z`), or `\x1e`-delimited
        // if supplied by a fixture without NUL separators.
        let separator: Unicode.Scalar = output.unicodeScalars.contains("\0") ? "\0" : "\u{1e}"
        let records = output.unicodeScalars.split(separator: separator, omittingEmptySubsequences: true)
        var entries: [StashEntry] = []
        entries.reserveCapacity(records.count)
        for (position, rawRecord) in records.enumerated() {
            var record = String(rawRecord)
            if separator == "\u{1e}", record.hasPrefix("\n") {
                record.removeFirst()
            }
            let fields = record.unicodeScalars.split(separator: "\u{1f}", maxSplits: 4, omittingEmptySubsequences: false)
            guard fields.count == 5,
                let timestamp = TimeInterval(String(fields[2]))
            else { continue }
            let oid = String(fields[0])
            guard !oid.isEmpty else { continue }
            let rawReference = String(fields[1])
            let index = parseStashIndex(from: rawReference, fallback: position)
            let reference = rawReference.isEmpty ? "stash@{\(index)}" : rawReference
            let parents = String(fields[3]).split(separator: " ").map(String.init)
            let parentOID = parents.first
            let untrackedParentOID = parents.count >= 3 ? parents[2] : nil
            let (branch, message) = parseStashSubject(String(fields[4]), fallback: reference)
            entries.append(
                StashEntry(
                    index: index,
                    reference: reference,
                    oid: oid,
                    parentOID: parentOID,
                    untrackedParentOID: untrackedParentOID,
                    branch: branch,
                    message: message,
                    date: Date(timeIntervalSince1970: timestamp)
                )
            )
        }
        return entries
    }

    private nonisolated static func parseStashIndex(from reference: String, fallback: Int) -> Int {
        guard reference.hasPrefix("stash@{"), reference.hasSuffix("}") else { return fallback }
        let inner = reference.dropFirst("stash@{".count).dropLast()
        return Int(inner) ?? fallback
    }

    private nonisolated static func parseStashSubject(
        _ raw: String, fallback: String
    ) -> (branch: String?, message: String) {
        let trimmed = raw.trimmingCharacters(in: .newlines)
        guard !trimmed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return (nil, fallback)
        }
        for (prefix, isWIP) in [("WIP on ", true), ("On ", false)] {
            guard trimmed.hasPrefix(prefix) else { continue }
            let remainder = trimmed.dropFirst(prefix.count)
            guard let separator = remainder.range(of: ": ") else { break }
            let rawBranch = String(remainder[..<separator.lowerBound])
            let branch = rawBranch.isEmpty || rawBranch == "(no branch)" ? nil : rawBranch
            let detail = String(remainder[separator.upperBound...])
            if detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return (branch, trimmed)
            }
            return (branch, isWIP ? "WIP: " + detail : detail)
        }
        return (nil, trimmed)
    }

    nonisolated static func parseStashFiles(
        trackedOutput: String,
        untrackedOutput: String?,
        limit: Int = maximumRetainedStashFiles
    ) -> StashEntry.LoadedFiles {
        var files: [StashEntry.FileChange] = []
        var omittedFileCount = 0

        let trackedChunks = trackedOutput.unicodeScalars.split(separator: "\0", omittingEmptySubsequences: false)
        var index = 0
        while index < trackedChunks.count {
            let token = String(trackedChunks[index])
            if token.isEmpty {
                index += 1
                continue
            }
            guard let status = token.first, "ACDMRTUXB".contains(status),
                token.dropFirst().allSatisfy({ ("0" ... "9").contains($0) })
            else {
                break
            }
            let pathCount = status == "R" || status == "C" ? 2 : 1
            guard index + pathCount < trackedChunks.count,
                !trackedChunks[index + 1].isEmpty,
                pathCount == 1 || !trackedChunks[index + 2].isEmpty
            else { break }
            if files.count < limit {
                files.append(
                    StashEntry.FileChange(
                        status: status,
                        path: String(trackedChunks[index + pathCount]),
                        originalPath: pathCount == 2 ? String(trackedChunks[index + 1]) : nil,
                        isUntracked: false
                    )
                )
            } else {
                omittedFileCount += 1
            }
            index += pathCount + 1
        }

        var hasUntrackedFiles = false
        if let untrackedOutput, !untrackedOutput.isEmpty {
            let untrackedPaths = untrackedOutput.unicodeScalars.split(separator: "\0", omittingEmptySubsequences: true)
            hasUntrackedFiles = !untrackedPaths.isEmpty
            for path in untrackedPaths {
                if files.count < limit {
                    files.append(
                        StashEntry.FileChange(
                            status: "?",
                            path: String(path),
                            originalPath: nil,
                            isUntracked: true
                        )
                    )
                } else {
                    omittedFileCount += 1
                }
            }
        }

        return StashEntry.LoadedFiles(
            files: files,
            omittedFileCount: omittedFileCount,
            hasUntrackedFiles: hasUntrackedFiles
        )
    }

    private nonisolated static func loadStashFilesPayload(
        oid: String,
        parentOID: String?,
        untrackedParentOID: String?,
        in root: String
    ) -> Result<StashEntry.LoadedFiles, StashEntry.LoadError> {
        // Git's empty tree object lets root commits stored as stashes diff cleanly.
        let base = parentOID ?? "4b825dc642cb6eb9a060e54bf8d69288fbee4904"
        let trackedRun = runGit(
            ["diff", "--name-status", "-z", "--no-ext-diff", "--no-textconv", base, oid],
            in: root,
            timeout: 10
        )
        guard trackedRun.status == 0 else {
            return .failure(
                StashEntry.LoadError(
                    message: gitFailureMessage(
                        trackedRun,
                        fallback: String(localized: "Unable to read stash files.")
                    )
                )
            )
        }

        var untrackedOutput: String?
        if let untrackedParentOID {
            let untrackedRun = runGit(
                ["ls-tree", "-r", "-z", "--name-only", untrackedParentOID],
                in: root,
                timeout: 10
            )
            guard untrackedRun.status == 0 else {
                return .failure(
                    StashEntry.LoadError(
                        message: gitFailureMessage(
                            untrackedRun,
                            fallback: String(localized: "Unable to read stash files.")
                        )
                    )
                )
            }
            untrackedOutput = untrackedRun.stdout
        }

        return .success(
            parseStashFiles(
                trackedOutput: trackedRun.stdout,
                untrackedOutput: untrackedOutput
            )
        )
    }

    nonisolated static func detectRepositoryOperation(gitDirectory: String) -> String? {
        let fm = FileManager.default
        let git = URL(fileURLWithPath: gitDirectory, isDirectory: true)
        func exists(_ name: String) -> Bool {
            fm.fileExists(atPath: git.appendingPathComponent(name).path)
        }

        if exists("rebase-merge") || exists("rebase-apply") {
            return String(localized: "Rebase in progress")
        }
        if exists("MERGE_HEAD") {
            return String(localized: "Merge in progress")
        }
        if exists("CHERRY_PICK_HEAD") {
            return String(localized: "Cherry-pick in progress")
        }
        if exists("REVERT_HEAD") {
            return String(localized: "Revert in progress")
        }
        if exists("BISECT_LOG") {
            return String(localized: "Bisect in progress")
        }
        return nil
    }
}

extension GitStatusModel {
    nonisolated struct BranchSnapshot: Equatable, Sendable {
        let root: String
        let gitDirectory: String
        let commonGitDirectory: String
        let branch: String?
        let configuration: [String: [String]]

        var watchPaths: [String] {
            Array(
                Set([
                    gitDirectory, commonGitDirectory,
                    gitDirectory + "/HEAD", commonGitDirectory + "/config",
                ]))
        }
    }

    nonisolated enum BranchSnapshotResult: Sendable {
        case repository(BranchSnapshot)
        case notRepository
        case unavailable
    }

    /// Sidebar metadata needs the branch and remotes, not a diff/history scan
    /// for every project. Check HEAD again so a concurrent checkout cannot
    /// pair one branch with another branch's remote configuration.
    nonisolated static func branchSnapshot(
        in directory: String,
        commandRunner: @Sendable ([String], String) -> GitCommandDataResult = {
            GitCommandRunner.runData($0, in: $1, limit: 65_536, timeout: 3)
        }
    ) -> BranchSnapshotResult {
        func run(_ arguments: [String]) -> GitCommandResult {
            let result = commandRunner(arguments, directory)
            return GitCommandResult(
                status: result.truncated ? -4 : result.status,
                stdout: String(decoding: result.stdout, as: UTF8.self),
                stderr: result.stderr)
        }
        let root = run(["rev-parse", "--show-toplevel"])
        guard root.status == 0 else {
            if root.status == 128, root.stderr.contains("not a git repository"),
                !containsGitMetadata(atOrAbove: directory)
            {
                return .notRepository
            }
            return .unavailable
        }
        let paths = run(["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir"])
        let directories = paths.stdout.split(separator: "\n").map(String.init)
        guard paths.status == 0, directories.count == 2 else { return .unavailable }
        let head = run(["symbolic-ref", "--quiet", "HEAD"])
        guard head.status == 0 || head.status == 1 else { return .unavailable }
        let configuration = run([
            "config", "--null", "--get-regexp",
            "^(remote\\..*\\.(url|gh-resolved)|branch\\..*\\.(remote|pushremote|merge)|remote\\.pushdefault)$",
        ])
        guard configuration.status == 0 || configuration.status == 1 else { return .unavailable }
        let verifiedHead = run(["symbolic-ref", "--quiet", "HEAD"])
        guard head.status == verifiedHead.status, head.stdout == verifiedHead.stdout else { return .unavailable }
        let localPrefix = "refs/heads/"
        let reference = strippingTrailingLineEnding(head.stdout)
        guard head.status == 1 || reference.unicodeScalars.starts(with: localPrefix.unicodeScalars) else { return .unavailable }
        var values: [String: [String]] = [:]
        for record in configuration.stdout.split(separator: "\0") {
            guard let separator = record.firstIndex(of: "\n") else { continue }
            let key = String(record[..<separator])
            values[key, default: []].append(String(record[record.index(after: separator)...]))
        }
        return .repository(
            BranchSnapshot(
                root: strippingTrailingLineEnding(root.stdout),
                gitDirectory: directories[0], commonGitDirectory: directories[1],
                branch: head.status == 0 ? String(reference.unicodeScalars.dropFirst(localPrefix.unicodeScalars.count)) : nil,
                configuration: values
            ))
    }

}
