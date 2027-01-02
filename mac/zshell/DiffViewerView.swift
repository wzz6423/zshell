//
//  DiffViewerView.swift
//  zshell
//

import AppKit
import Combine
import Foundation
import PierreDiffsSwift
import SwiftUI
import UniformTypeIdentifiers

/// Mutable pipe storage shared by the two dedicated readers in
/// `DiffTab.runGitData`. Each instance is written by exactly one reader.
private nonisolated final class DiffPipeData: @unchecked Sendable {
    var value = Data()
}

/// Lightweight UI state that should follow Zshell across launches without
/// becoming a user-facing TOML setting.
@MainActor
private final class DiffViewPreferences: ObservableObject {
    static let shared = DiffViewPreferences()

    private static let layoutKey = "diffView.layout"
    private static let modeKey = "diffView.mode"

    @Published var diffStyle: DiffStyle {
        didSet {
            UserDefaults.standard.set(diffStyle.rawValue, forKey: Self.layoutKey)
        }
    }

    @Published var prefersEditing: Bool {
        didSet {
            UserDefaults.standard.set(
                prefersEditing ? "edit" : "review",
                forKey: Self.modeKey
            )
        }
    }

    private init() {
        let defaults = UserDefaults.standard
        if let rawValue = defaults.string(forKey: Self.layoutKey),
            let style = DiffStyle(rawValue: rawValue)
        {
            diffStyle = style
        } else {
            diffStyle = .unified
        }
        prefersEditing = defaults.string(forKey: Self.modeKey) == "edit"
    }
}

/// Observable inputs for a diff tab's web view. Owned by `DiffTab` and also
/// retained by the tab's long-lived hosting view. Its edit callbacks capture
/// the owning `DiffTab` weakly so that view retention cannot leak the tab.
@MainActor
final class DiffWebModel: nonisolated ObservableObject {
    @Published var oldContent = ""
    @Published var newContent = ""
    @Published var fileName = ""
    @Published var fileID = ""
    @Published var canEdit = false
    @Published var annotations: [DiffAnnotation] = []
    @Published var oldFileName: String?
    var overflowMode: OverflowMode { AppSettings.shared.diffWrapLines ? .wrap : .scroll }
    var onFileEditChange: ((String, String) -> Void)?
    var onFileEditComplete: ((String, String) -> Void)?
    var onEditorStateChange: ((String, PierreEditorState) -> Void)?
    var restoredEditorState: PierreEditorState?
    var onAnnotationClick: ((String) -> Void)?
    /// The WKWebView renders blank until its JS bundle has drawn the diff;
    /// a skeleton covers it until the bridge reports ready.
    @Published var isReady = false
    @Published var changeNavigationAvailable = false
    @Published var reviewSelectionAvailable = false
    /// Explicit appearance follows the retained AppKit host when it is reparented.
    @Published private(set) var usesDarkAppearance = false

    func updateAppearance(_ appearance: NSAppearance) {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        guard usesDarkAppearance != isDark else { return }
        usesDarkAppearance = isDark
    }
}

/// A git diff opened as a tab from the git panel. Loads both sides of the
/// change (via `git show` / the worktree) so they survive tab switches;
/// reloads when the view reappears.
@MainActor
final class DiffTab: nonisolated ObservableObject, nonisolated Identifiable {
    static let pullRequestReviewDidChange = Notification.Name("zshell.pullRequestReviewDidChange")
    static let gitIndexDidChange = GitStatusModel.gitIndexDidChange
    nonisolated struct TreeComparison: Sendable {
        let before: String
        let after: String
    }
    nonisolated let id = UUID()

    /// Absolute repository root the diff runs in.
    let repoRoot: String
    /// Repo-relative path, as porcelain reports it.
    let path: String
    /// Diffs HEAD → index instead of index → worktree.
    let staged: Bool
    var untracked: Bool
    /// Historical commit shown by this tab. Nil keeps the existing
    /// index/worktree behavior.
    let commitHash: String?
    /// First parent and name-status metadata used to describe a historical
    /// comparison in the tab strip.
    let commitParentHash: String?
    let commitStatus: Character?
    /// Reflog label (for example `stash@{0}`) when displaying a stashed file.
    let stashReference: String?
    let treeComparison: TreeComparison?
    /// Previous path when the change is a rename/copy; the "before" side
    /// reads from here so renames diff old file → new file like VS Code.
    var origPath: String?

    @Published private(set) var error: String?
    @Published private(set) var isLoading = true
    @Published private(set) var isUnmerged = false
    @Published private(set) var isEditable = false
    @Published private(set) var isDirty = false
    @Published private(set) var reviewSnapshot: DiffReviewSnapshot?
    @Published var saveError: String?
    @Published private(set) var imageComparison: ImageComparison?
    @Published private(set) var hunks: [GitDiffHunk] = []
    @Published var selectedHunkIndex = 0
    @Published private(set) var isApplyingHunk = false
    @Published var hunkActionError: String?

    let web = DiffWebModel()
    let pullRequest = ProjectPullRequestModel()
    let pullRequestWeb = DiffWebModel()
    @Published private(set) var showsPullRequestComments = false
    @Published private(set) var pullRequestReviewState: ProjectPullRequestReviewState = .idle
    @Published private(set) var pullRequestWebHostView: NSView?
    private var pullRequestObservation: AnyCancellable?
    private var reviewActionObservation: AnyCancellable?
    private var pullRequestIdentity: ProjectPullRequestReviewIdentity?
    private var pullRequestGeneration: UInt = 0
    private var pullRequestReviewController: ProjectPullRequestReviewController?

    /// Image bytes remain in their original Git representation until AppKit
    /// decodes them on the main actor. Git loading stays detached, while image
    /// decoding gets the same thread-affinity as the preview view.
    nonisolated struct ImageComparison: Equatable, Sendable {
        let beforeData: Data?
        let afterData: Data?
    }

    /// The web view lives on the tab (not in the SwiftUI view) so switching
    /// tabs re-parents the same rendered view instead of booting a fresh
    /// WKWebView — same pattern as `TerminalSession.terminalView`.
    ///
    /// It starts nil so project selection can commit its skeleton before the
    /// selected diff creates WebKit's AppKit hierarchy on the main actor.
    @Published private(set) var webHostView: NSView?

    private nonisolated static let maxBytes = 5 << 20
    private var savedNewContent = ""
    private(set) var saveBaseline: FileSaveSnapshot?
    /// Live text emitted by Pierre's editor. Kept out of `DiffWebModel` while
    /// editing so a keystroke does not rebuild the CodeView item that owns the
    /// editor, selection, and undo stack.
    private var editedNewContent = ""
    var unsavedText: String? { isDirty ? editedNewContent : nil }
    private var reloadGeneration: UInt = 0
    private var hunkReloadGeneration: UInt = 0
    private var hunkSet: GitFileHunkSet?
    private var isSaving = false
    private(set) var draftID: UUID
    private var editorState: PierreEditorState?
    private var recoveryGeneration: UInt = 0
    private var isRestoringDraft = false
    private var discardedDraftText: String?

    init(
        repoRoot: String,
        path: String,
        staged: Bool,
        untracked: Bool,
        origPath: String?,
        commitHash: String? = nil,
        commitParentHash: String? = nil,
        commitStatus: Character? = nil,
        stashReference: String? = nil,
        treeComparison: TreeComparison? = nil,
        draftID: UUID = UUID(),
        recoveringDraft: Bool = false
    ) {
        self.draftID = draftID
        self.repoRoot = repoRoot
        self.path = path
        self.staged = staged
        self.untracked = untracked
        self.origPath = origPath
        self.commitHash = commitHash
        self.commitParentHash = commitParentHash
        self.commitStatus = commitStatus
        self.stashReference = stashReference
        self.treeComparison = treeComparison
        web.fileName = name
        web.fileID = path
        web.onFileEditChange = { [weak self] fileID, contents in
            self?.updateEditedContent(fileID: fileID, contents: contents)
        }
        web.onFileEditComplete = { [weak self] fileID, contents in
            self?.completeEditing(fileID: fileID, contents: contents)
        }
        web.onEditorStateChange = { [weak self] fileID, state in
            guard let self, self.web.fileID == fileID else { return }
            self.editorState = state
            if self.isDirty { EditorDraftStore.shared.schedule(self.draftID) }
        }
        pullRequestObservation = pullRequest.$state.removeDuplicates().sink { [weak self] _ in
            DispatchQueue.main.async { self?.pullRequestChanged() }
        }
        reviewActionObservation = NotificationCenter.default.publisher(for: Self.pullRequestReviewDidChange)
            .sink { [weak self] notification in
                guard let self, let url = notification.object as? String,
                    self.currentPullRequestIdentity?.url == url
                else { return }
                self.pullRequestReviewController?.discussionDidChange()
                if self.showsPullRequestComments || self.pullRequestReviewController?.window?.isVisible == true {
                    self.showPullRequestComments(force: true, preserveVisibility: true)
                } else {
                    self.pullRequestGeneration &+= 1
                    self.pullRequestReviewState = .idle
                }
            }
        pullRequestWeb.onAnnotationClick = { [weak self] id in
            guard let self, case .ready(let file) = self.pullRequestReviewState,
                file.identity == self.currentPullRequestIdentity,
                let thread = file.threads.first(where: { $0.comments.nodes.contains { $0.id == id } })
            else { return }
            self.showPullRequestReview(threadID: thread.id)
        }
        self.draftID = EditorDraftStore.shared.register(draftID, owner: id) { [weak self] in self?.draftSnapshot() }
        if recoveringDraft, AppSettings.shared.recoverEditorDrafts, !staged,
            commitHash == nil, treeComparison == nil
        {
            recoverDraft(id: draftID)
        } else {
            reload()
        }
    }

    var name: String {
        (path as NSString).lastPathComponent
    }

    isolated deinit { EditorDraftStore.shared.unregister(draftID, owner: id) }

    var title: String {
        if let stashReference {
            return "\(name) (\(stashReference))"
        }
        if let commitHash {
            let after = "\(name) (\(commitHash.prefix(7)))"
            guard let commitParentHash else { return after }
            let beforeName = ((origPath ?? path) as NSString).lastPathComponent
            let before = "\(beforeName) (\(commitParentHash.prefix(7)))"
            switch commitStatus {
            case "A": return after
            case "D": return before
            default: return "\(before) ↔ \(after)"
            }
        }
        return staged
            ? String(localized: "\(name) (Staged)", comment: "Tab title for the staged diff of a file.")
            : name
    }

    func reload(force: Bool = false, discarding draft: String? = nil, clearHunkError: Bool = true) {
        guard !isRestoringDraft else { return }
        // Keep the editor's document and undo history stable until the user
        // leaves edit mode, and never replace an unsaved buffer from disk.
        guard force || !isEditing, !isDirty || editedNewContent.matchesEditorText(draft) else { return }
        reloadGeneration &+= 1
        let generation = reloadGeneration
        (webHostView as? DiffWebHostingView)?.clearReviewSelection()
        isLoading = true
        error = nil
        if clearHunkError { hunkActionError = nil }
        hunkSet = nil
        reviewSnapshot = nil
        imageComparison = nil
        let root = repoRoot
        let path = path
        let oldPath = origPath ?? path
        let staged = staged
        let untracked = untracked
        let commitHash = commitHash
        let stashReference = stashReference
        let treeComparison = treeComparison

        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                var failureVar: String?
                var baseline: FileSaveSnapshot?
                var oldPath = oldPath
                var untracked = untracked
                if commitHash == nil, treeComparison == nil, oldPath != path || (!staged && untracked) {
                    // An untracked tab can outlive `git add`. Only retained
                    // renames and copies need a repository-wide source search.
                    let paths = oldPath == path ? [path] : []
                    let status = GitStatusModel.runGit(
                        ["--literal-pathspecs", "status", "--porcelain=v2", "-z", "--untracked-files=all", "--"] + paths,
                        in: root)
                    if status.status == 0 {
                        let entry = GitStatusModel.parseStatus(status.stdout).entries.first { $0.path == path }
                        if staged {
                            oldPath = entry.flatMap { $0.staged == "R" || $0.staged == "C" ? $0.origPath : nil } ?? path
                        } else {
                            oldPath = entry.flatMap { $0.isWorktreeRename || $0.isWorktreeCopy ? $0.origPath : nil } ?? path
                            // A staged deletion has no index blob even when the
                            // parser deduplicates its accompanying untracked record.
                            untracked = entry.map { $0.isUntracked || ($0.staged == "D" && !$0.isConflict) } ?? false
                        }
                    } else {
                        failureVar = String(localized: "Could not read file")
                    }
                }
                let unmerged =
                    commitHash == nil && treeComparison == nil && !staged
                    && Self.isUnmerged(path: path, in: root)
                let old: GitContent
                let new: GitContent
                if let treeComparison {
                    old = Self.gitContent("\(treeComparison.before):\(oldPath)", in: root)
                    new = Self.gitContent("\(treeComparison.after):\(path)", in: root)
                } else if let commitHash {
                    if untracked {
                        // Untracked files saved with `git stash push --include-untracked` live in
                        // the stash commit's third parent (`^3`), which has no base tree.
                        old = .missing
                        new = Self.gitContent("\(commitHash)^3:\(path)", in: root)
                    } else {
                        old = Self.gitContent("\(commitHash)^:\(oldPath)", in: root)
                        new = Self.gitContent("\(commitHash):\(path)", in: root)
                    }
                } else if staged {
                    old = Self.gitContent("HEAD:\(oldPath)", in: root)
                    // An explicit stage keeps Git from parsing a leading `0:` through `3:` as a stage selector.
                    new = Self.gitContent(":0:\(path)", in: root)
                } else {
                    if untracked {
                        old = .missing
                    } else if unmerged {
                        // An unmerged index has no stage-0 `:path`. Prefer our
                        // side, then the merge base, so conflict rows show a
                        // meaningful before-side instead of the whole file as new.
                        old = Self.firstGitContent(
                            [
                                ":0:\(oldPath)", ":2:\(oldPath)", ":1:\(oldPath)", "HEAD:\(oldPath)",
                            ], in: root)
                    } else {
                        // Tracked files removed from the index (`git rm --cached`)
                        // must not fall back to HEAD and look modified; detect
                        // missing-index/existing-worktree without spawning `git status`.
                        old = Self.gitContent(":0:\(oldPath)", in: root)
                    }
                    new = Self.readWorktreeContent(root: root, path: path, baseline: &baseline, error: &failureVar)
                    if !untracked, !unmerged, oldPath == path, case .missing = old {
                        switch new {
                        case .missing:
                            break
                        case .content, .binary, .tooLarge:
                            untracked = true
                        }
                    }
                }
                let editable =
                    commitHash == nil && treeComparison == nil && !staged
                    && Self.isEditableWorktreeFile(root: root, path: path)
                let loadedHunkSet: GitFileHunkSet?
                if commitHash == nil && treeComparison == nil && stashReference == nil
                    && !untracked && !unmerged && oldPath == path && failureVar == nil
                    && old.isTextOrMissing && new.isTextOrMissing,
                    case .success(let fileSet) = GitHunkPatch.loadHunks(path: path, staged: staged, in: root)
                {
                    loadedHunkSet = fileSet
                } else {
                    loadedHunkSet = nil
                }
                let reviewKey = DiffReviewKey(
                    repositoryRoot: root,
                    path: path,
                    layer: staged ? .staged : .worktree
                )
                let fingerprint: String?
                if commitHash == nil && treeComparison == nil && failureVar == nil,
                    let before = old.reviewBytes, let after = new.reviewBytes
                {
                    let head = GitStatusModel.runGit(["rev-parse", "--verify", "HEAD"], in: root)
                    fingerprint = DiffReviewFingerprint.matchingContents(
                        path: path, originalPath: oldPath, layer: staged ? .staged : .worktree,
                        hasHead: head.status == 0, untracked: untracked,
                        before: before, after: after, in: root)
                } else {
                    fingerprint = nil
                }
                return (
                    old: old,
                    new: new,
                    oldPath: oldPath,
                    reviewKey: reviewKey,
                    fingerprint: fingerprint,
                    failure: failureVar,
                    unmerged: unmerged,
                    untracked: untracked,
                    editable: editable,
                    baseline: baseline,
                    hunkSet: loadedHunkSet
                )
            }.value
            guard let self, self.reloadGeneration == generation else { return }
            let comparison = Self.imageComparison(
                from: result.old,
                beforePath: result.oldPath,
                and: result.new,
                afterPath: path
            )
            var failure = result.failure
            let old: String
            let new: String
            if comparison == nil {
                old = Self.textContent(from: result.old, error: &failure)
                new = Self.textContent(from: result.new, error: &failure)
            } else {
                old = ""
                new = ""
            }
            if let draft {
                guard self.editedNewContent.matchesEditorText(draft) else {
                    self.isLoading = false
                    return
                }
                guard failure == nil, comparison == nil, result.editable else {
                    self.isLoading = false
                    self.saveError = failure ?? String(localized: "Could not read file")
                    return
                }
                // Old editor completion messages must not re-install the discarded draft.
                self.web.fileID = "\(self.path)#reload-\(generation)"
            }
            // A reader may have selected lines in the still-mounted old snapshot during the load.
            (self.webHostView as? DiffWebHostingView)?.clearReviewSelection()
            self.isLoading = false
            self.error = failure
            self.isUnmerged = result.unmerged
            self.untracked = result.untracked
            self.imageComparison = failure == nil ? comparison : nil
            if failure == nil, comparison == nil, !result.untracked, let fileSet = result.hunkSet {
                self.hunkSet = fileSet
                self.hunks = fileSet.hunks
                self.selectedHunkIndex =
                    fileSet.hunks.isEmpty ? 0 : min(max(0, self.selectedHunkIndex), fileSet.hunks.count - 1)
            } else {
                self.hunkSet = nil
                self.hunks = []
                self.selectedHunkIndex = 0
            }
            self.isEditable = result.editable && failure == nil && comparison == nil
            self.web.canEdit = self.isEditable
            self.web.oldFileName = result.oldPath == path ? nil : result.oldPath
            self.web.oldContent = old
            self.web.newContent = new
            self.savedNewContent = new
            self.saveBaseline = result.baseline
            self.editedNewContent = new
            self.isDirty = false
            if draft != nil { self.discardDraftBackup() }
            self.saveError = nil
            let hasChanges = comparison.map { $0.beforeData != $0.afterData } ?? self.hasTextChanges
            if self.commitHash == nil, self.treeComparison == nil, result.failure == nil,
                failure == nil, hasChanges, let fingerprint = result.fingerprint
            {
                let snapshot = DiffReviewSnapshot(
                    key: result.reviewKey,
                    fingerprint: fingerprint
                )
                if DiffReviewStore.shared.register(snapshot) {
                    self.reviewSnapshot = snapshot
                } else {
                    self.reviewSnapshot = nil
                }
            } else {
                self.reviewSnapshot = nil
                if self.commitHash == nil && self.treeComparison == nil {
                    DiffReviewStore.shared.invalidate(result.reviewKey)
                }
            }
        }
    }

    // Git distinguishes canonically equivalent text, while Swift String equality folds it.
    var hasTextChanges: Bool { !(web.oldContent as NSString).isEqual(to: web.newContent) }

    var selectedHunk: GitDiffHunk? {
        hunks.indices.contains(selectedHunkIndex) ? hunks[selectedHunkIndex] : nil
    }

    var canUseHunkActions: Bool {
        commitHash == nil
            && treeComparison == nil
            && stashReference == nil
            && !untracked
            && !isUnmerged
            && web.oldFileName == nil
            && !showsPullRequestComments
            && imageComparison == nil
            && error == nil
            && !isLoading
            && !isEditing
            && !isDirty
            && hunkSet != nil
            && !hunks.isEmpty
            && hunks.indices.contains(selectedHunkIndex)
    }

    var canStageSelectedHunk: Bool {
        canUseHunkActions && !staged && !isApplyingHunk
            && AppSettings.shared.isCommandEnabled(.gitStageHunk)
    }

    var canUnstageSelectedHunk: Bool {
        canUseHunkActions && staged && !isApplyingHunk
            && AppSettings.shared.isCommandEnabled(.gitUnstageHunk)
    }

    var canDiscardSelectedHunk: Bool {
        canUseHunkActions && !staged && !isApplyingHunk
            && AppSettings.shared.isCommandEnabled(.gitDiscardHunk)
    }

    func selectHunk(at index: Int) {
        guard hunks.indices.contains(index) else { return }
        selectedHunkIndex = index
    }

    func stageSelectedHunk() {
        applySelectedHunk(action: .stage, command: .gitStageHunk, expectedHunkID: nil)
    }

    func unstageSelectedHunk() {
        applySelectedHunk(action: .unstage, command: .gitUnstageHunk, expectedHunkID: nil)
    }

    func discardSelectedHunk(expectedHunkID: String? = nil) {
        applySelectedHunk(action: .discard, command: .gitDiscardHunk, expectedHunkID: expectedHunkID)
    }

    private enum GitHunkAction: Sendable {
        case stage
        case unstage
        case discard
    }

    private func applySelectedHunk(
        action: GitHunkAction, command: AppCommand, expectedHunkID: String?
    ) {
        guard AppSettings.shared.isCommandEnabled(command) else { return }
        guard !isApplyingHunk, canUseHunkActions, let targetHunk = selectedHunk else { return }
        if action == .unstage {
            guard staged else { return }
        } else {
            guard !staged else { return }
        }
        if let expectedHunkID, targetHunk.id != expectedHunkID {
            hunkActionError = String(
                localized: "The hunk changed before the action ran. Refresh and try again.",
                comment: "Shown when a hunk changes before a queued or confirmed action executes."
            )
            return
        }

        let root = repoRoot
        let filePath = path
        let isStaged = staged
        isApplyingHunk = true
        hunkActionError = nil

        Task { [weak self] in
            let outcome = await Task.detached(priority: .userInitiated) { () -> Result<Void, GitHunkError> in
                // Re-read the live diff so stale worktree, index, or HEAD edits
                // are caught even when `git apply` only checks one side.
                let liveSet: GitFileHunkSet
                switch GitHunkPatch.loadHunks(path: filePath, staged: isStaged, in: root) {
                case .success(let loaded):
                    liveSet = loaded
                case .failure(let error):
                    return .failure(error)
                }
                guard let liveIndex = liveSet.hunks.firstIndex(where: { $0.id == targetHunk.id }) else {
                    return .failure(
                        .staleHunk(
                            String(
                                localized: "The hunk changed before the action ran. Refresh and try again.",
                                comment: "Shown when a hunk changes before a queued or confirmed action executes."
                            )))
                }
                switch action {
                case .stage:
                    return GitHunkPatch.stageHunk(from: liveSet, at: liveIndex, in: root)
                case .unstage:
                    return GitHunkPatch.unstageHunk(from: liveSet, at: liveIndex, in: root)
                case .discard:
                    return GitHunkPatch.discardHunk(from: liveSet, at: liveIndex, in: root)
                }
            }.value

            guard let self else { return }
            self.isApplyingHunk = false
            switch outcome {
            case .success:
                NotificationCenter.default.post(name: Self.gitIndexDidChange, object: root)
                self.reload()
            case .failure(let error):
                self.hunkActionError = error.localizedDescription
            }
        }
    }

    private func reloadHunksOnly() {
        guard commitHash == nil, treeComparison == nil, stashReference == nil,
            !untracked, !isUnmerged, web.oldFileName == nil, imageComparison == nil, error == nil
        else { return }
        hunkReloadGeneration &+= 1
        let generation = hunkReloadGeneration
        let expectedReload = reloadGeneration
        let root = repoRoot
        let filePath = path
        let isStaged = staged
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) {
                GitHunkPatch.loadHunks(path: filePath, staged: isStaged, in: root)
            }.value
            guard let self, self.hunkReloadGeneration == generation,
                self.reloadGeneration == expectedReload, !self.isDirty
            else { return }
            if case .success(let fileSet) = loaded {
                self.hunkSet = fileSet
                self.hunks = fileSet.hunks
                self.selectedHunkIndex =
                    fileSet.hunks.isEmpty ? 0 : min(max(0, self.selectedHunkIndex), fileSet.hunks.count - 1)
            } else {
                self.hunkSet = nil
                self.hunks = []
                self.selectedHunkIndex = 0
            }
        }
    }

    /// Refreshes a live diff when navigation brings it back on screen.
    /// Historical blobs are immutable and already loaded by `init`; rerunning
    /// four Git processes and republishing both files on every project switch
    /// only makes WebKit render the same diff again. An initial live load also
    /// stays in flight rather than being duplicated by the view's first mount.
    func refreshWhenSelected() {
        if commitHash == nil, treeComparison == nil { pullRequest.sync(directory: repoRoot) }
        guard commitHash == nil, treeComparison == nil, !isLoading else { return }
        reload()
    }

    /// WebKit views are main-actor objects, but their creation does not need to
    /// be part of the project-selection transaction. Yielding lets SwiftUI
    /// display the existing skeleton first and avoids materializing every
    /// hidden diff in a project at once.
    func materializeWebHostView() async {
        guard webHostView == nil else { return }
        await Task.yield()
        guard !Task.isCancelled, webHostView == nil else { return }
        web.updateAppearance(NSApp.effectiveAppearance)
        webHostView = DiffWebHostingView(model: web)
    }

    var canShowPullRequestComments: Bool {
        commitHash == nil && treeComparison == nil && currentPullRequestIdentity != nil
    }

    var currentPullRequestIdentity: ProjectPullRequestReviewIdentity? {
        if case .pullRequest(let pr) = pullRequest.state, let context = pullRequest.context {
            return ProjectPullRequestReviewIdentity(pr, context: context)
        }
        if case .loading = pullRequest.state, let identity = pullRequestIdentity,
            pullRequest.context == identity.context
        {
            return identity
        }
        return nil
    }

    private func pullRequestChanged() {
        let identity = currentPullRequestIdentity
        guard identity != pullRequestIdentity else { return }
        pullRequestIdentity = identity
        pullRequestGeneration &+= 1
        if showsPullRequestComments { pullRequestReviewState = .failed(.changed) }
    }

    func showPullRequestComments(force: Bool = false, preserveVisibility: Bool = false) {
        pullRequestChanged()
        guard canShowPullRequestComments, let identity = currentPullRequestIdentity else { return }
        if !preserveVisibility {
            (webHostView as? DiffWebHostingView)?.clearReviewSelection()
            showsPullRequestComments = true
        }
        pullRequestGeneration &+= 1
        let generation = pullRequestGeneration
        pullRequestReviewState = .loading
        let path = path, root = repoRoot
        Task { [weak self] in
            let result = await ProjectPullRequestReviewCache.shared.value(for: identity, path: path, force: force)
            let verified = await Task.detached(priority: .utility) { GitStatusModel.branchSnapshot(in: root) }.value
            guard let self, self.pullRequestGeneration == generation, self.currentPullRequestIdentity == identity else { return }
            guard case .repository(let snapshot) = verified,
                case .context(let current) = ProjectPullRequestContext.resolve(snapshot), current == identity.context
            else {
                self.pullRequestReviewState = .failed(.changed)
                self.pullRequest.refresh()
                return
            }
            self.pullRequestReviewState = result
            if case .ready(let file) = result {
                if self.pullRequestWeb.fileID != file.path || self.pullRequestWeb.annotations != file.annotations
                    || !(self.pullRequestWeb.oldContent as NSString).isEqual(to: file.oldContents)
                    || !(self.pullRequestWeb.newContent as NSString).isEqual(to: file.newContents)
                {
                    self.pullRequestWeb.isReady = false
                }
                self.pullRequestWeb.fileID = file.path
                self.pullRequestWeb.fileName = file.path
                self.pullRequestWeb.oldFileName = file.oldPath == file.path ? nil : file.oldPath
                self.pullRequestWeb.oldContent = file.oldContents
                self.pullRequestWeb.newContent = file.newContents
                self.pullRequestWeb.annotations = file.annotations
                self.pullRequestWeb.updateAppearance(NSApp.effectiveAppearance)
                if self.pullRequestWebHostView == nil {
                    self.pullRequestWebHostView = DiffWebHostingView(model: self.pullRequestWeb)
                }
            }
        }
    }

    func hidePullRequestComments() {
        pullRequestGeneration &+= 1
        showsPullRequestComments = false
    }

    func showPullRequestReview(threadID: String? = nil) {
        guard case .ready(let file) = pullRequestReviewState,
            file.identity == currentPullRequestIdentity
        else { return }
        if let controller = pullRequestReviewController {
            controller.select(file: file, threadID: threadID)
        } else {
            pullRequestReviewController = ProjectPullRequestReviewController(diff: self, file: file, threadID: threadID)
        }
        pullRequestReviewController?.present(from: pullRequestWebHostView?.window)
    }

    /// Accepts the updated side emitted by Pierre's editor. The web view owns
    /// the live document; this mirrored value drives dirty state and saving.
    func updateEditedContent(fileID: String, contents: String) {
        guard isEditable, fileID == web.fileID else { return }
        let changed = !editedNewContent.matchesEditorText(contents)
        editedNewContent = contents
        isDirty = !contents.matchesEditorText(savedNewContent)
        if changed, isDirty || isLoading {
            // A reload already in flight must not win after the first edit.
            reloadGeneration &+= 1
            isLoading = false
        }
        if isDirty { EditorDraftStore.shared.schedule(draftID) } else { EditorDraftStore.shared.remove(draftID) }
    }

    /// Once Pierre has torn down its editor, publish the final buffer so the
    /// read-only diff renders the text the user just reviewed and edited.
    func completeEditing(fileID: String, contents: String) {
        updateEditedContent(fileID: fileID, contents: contents)
        guard isEditable, fileID == web.fileID else { return }
        web.newContent = contents
    }

    fileprivate func draftSource(
        for selection: PierreMultiDiffNSView.ReviewSelection
    ) -> (text: String?, source: AgentContextDraft.Source)? {
        guard selection.fileId == web.fileID, selection.startLine > 0, selection.endLine >= selection.startLine else { return nil }
        let isOld = selection.side == .deletions
        let filePath = isOld ? web.oldFileName ?? path : path
        let version: String
        if let comparison = treeComparison {
            version = isOld ? comparison.before : comparison.after
        } else if let commitHash {
            if untracked {
                version = isOld ? "empty" : "\(commitHash)^3"
            } else {
                version = isOld ? commitParentHash ?? "\(commitHash)^" : commitHash
            }
        } else if staged {
            version = isOld ? "HEAD" : "index"
        } else {
            version = isOld ? "index" : "worktree"
        }
        let lines =
            selection.startLine == selection.endLine
            ? "\(selection.startLine)" : "\(selection.startLine)-\(selection.endLine)"
        let location = "\(String(reflecting: filePath)):\(lines) (\(isOld ? "left" : "right"), \(version))"
        let excerpt: String? = selection.text.flatMap { text in
            guard text.utf8.count + location.utf8.count + 1 <= AgentContextDraft.maximumBytes else { return nil }
            return "\(location)\n\(text)"
        }
        return (excerpt, .init(kind: .diff, title: location, command: nil))
    }

    func setDiffStyle(_ style: DiffStyle) {
        DiffViewPreferences.shared.diffStyle = style
        if isDirty { EditorDraftStore.shared.schedule(draftID) }
    }

    var diffStyle: DiffStyle { DiffViewPreferences.shared.diffStyle }

    func setEditing(_ isEditing: Bool) {
        guard isEditable else { return }
        DiffViewPreferences.shared.prefersEditing = isEditing
        if isDirty { EditorDraftStore.shared.schedule(draftID) }
    }

    private var isEditing: Bool {
        isEditable && DiffViewPreferences.shared.prefersEditing
    }

    @discardableResult
    func save(resolveConflict: ((FileSaveCoordinator.Conflict, String) -> FileSaveConflictController.Choice)? = nil) -> Bool {
        guard isEditable, isDirty else { return !isDirty }
        guard !isSaving else { return false }
        isSaving = true
        defer { isSaving = false }
        reloadGeneration &+= 1
        isLoading = false
        let fileURL = URL(fileURLWithPath: repoRoot, isDirectory: true)
            .appendingPathComponent(path)
        let draft = editedNewContent
        do {
            switch try FileSaveConflictController.save(
                text: draft, path: fileURL.path, baseline: saveBaseline,
                protectionEnabled: AppSettings.shared.protectEditorSaves,
                in: webHostView?.window, resolveConflict: resolveConflict
            ) {
            case .saved(let snapshot):
                saveBaseline = snapshot
                savedNewContent = draft
                isDirty = !editedNewContent.matchesEditorText(draft)
                if isDirty { EditorDraftStore.shared.schedule(draftID) } else { EditorDraftStore.shared.remove(draftID) }
                saveError = nil
                if !isDirty { reloadHunksOnly() }
                return !isDirty
            case .reload:
                reload(force: true, discarding: draft)
            case .cancelled:
                saveError = String(localized: "The file changed on disk. Your draft was kept.")
            }
        } catch {
            saveError = error.localizedDescription
        }
        return false
    }

    func restoreDraft(_ draft: String, baseline: FileSaveSnapshot) {
        guard commitHash == nil, treeComparison == nil, !staged, baseline.text != nil else { return }
        recoveryGeneration &+= 1
        isRestoringDraft = false
        discardedDraftText = nil
        reloadGeneration &+= 1
        web.fileID = "\(path)#draft-\(reloadGeneration)"
        saveBaseline = baseline
        savedNewContent = baseline.text ?? ""
        editedNewContent = draft
        isDirty = true
        isEditable = true
        isLoading = false
        error = nil
        saveError = nil
        imageComparison = nil
        web.canEdit = true
        web.newContent = draft
        EditorDraftStore.shared.schedule(draftID)
    }

    func draftSnapshot() -> EditorDraftRecord? {
        guard isEditable, isDirty, !editedNewContent.matchesEditorText(discardedDraftText), let saveBaseline,
            commitHash == nil, treeComparison == nil, !staged
        else { return nil }
        return EditorDraftRecord(
            id: draftID,
            source: .diff(repoRoot: repoRoot, path: path, untracked: untracked, originalPath: origPath),
            text: editedNewContent, baseline: saveBaseline,
            diffState: .init(
                oldText: web.oldContent, style: diffStyle.rawValue,
                editing: isEditing, editor: editorState))
    }

    func restoreDraft(_ record: EditorDraftRecord) {
        guard record.isValid, case .diff(let root, let path, _, _) = record.source,
            root == repoRoot, path == self.path, let state = record.diffState
        else { return }
        if let style = DiffStyle(rawValue: state.style) { DiffViewPreferences.shared.diffStyle = style }
        DiffViewPreferences.shared.prefersEditing = state.editing
        web.oldContent = state.oldText
        editorState = state.editor
        web.restoredEditorState = state.editor
        restoreDraft(record.text, baseline: record.baseline)
    }

    func discardDraftBackup() {
        discardedDraftText = unsavedText
        EditorDraftStore.shared.remove(draftID)
    }

    private func recoverDraft(id: UUID) {
        isRestoringDraft = true
        recoveryGeneration &+= 1
        let generation = recoveryGeneration
        Task { [weak self] in
            let record = try? await EditorDraftStore.shared.archive.load(id)
            guard let self, self.recoveryGeneration == generation, !self.isDirty else { return }
            self.isRestoringDraft = false
            guard AppSettings.shared.recoverEditorDrafts else { self.reload(); return }
            if let record, case .diff(let root, let path, _, _) = record.source,
                root == self.repoRoot, path == self.path
            {
                self.restoreDraft(record)
            } else {
                self.reload()
            }
        }
    }

    private nonisolated enum GitContent {
        case missing
        case content(String, Data)
        case binary(Data)
        case tooLarge

        var reviewBytes: Data?? {
            switch self {
            case .missing: .some(nil)
            case .content(_, let data): .some(data)
            case .binary(let data): .some(data)
            case .tooLarge: nil
            }
        }

        var isTextOrMissing: Bool {
            switch self {
            case .missing, .content: true
            case .binary, .tooLarge: false
            }
        }
    }

    /// Image decoding belongs on the main actor with the AppKit views that use
    /// it. The detached Git read retains raw bytes only until this decision.
    private static func imageComparison(
        from old: GitContent,
        beforePath: String,
        and new: GitContent,
        afterPath: String
    ) -> ImageComparison? {
        let beforeData: Data?
        switch old {
        case .missing:
            beforeData = nil
        case .binary(let data):
            beforeData = data
        case .content, .tooLarge:
            return nil
        }

        let afterData: Data?
        switch new {
        case .missing:
            afterData = nil
        case .binary(let data):
            afterData = data
        case .content, .tooLarge:
            return nil
        }

        guard beforeData != nil || afterData != nil else { return nil }
        let isKnownImage = Self.isImagePath(beforePath) || Self.isImagePath(afterPath)
        let hasDecodableImage = [beforeData, afterData].contains { data in
            data.flatMap(NSImage.init(data:)) != nil
        }
        guard isKnownImage || hasDecodableImage else { return nil }
        return ImageComparison(beforeData: beforeData, afterData: afterData)
    }

    private nonisolated static func isImagePath(_ path: String) -> Bool {
        let pathExtension = URL(fileURLWithPath: path).pathExtension
        guard !pathExtension.isEmpty,
            let type = UTType(filenameExtension: pathExtension)
        else { return false }
        return type.conforms(to: .image)
    }

    private static func textContent(from content: GitContent, error: inout String?) -> String {
        switch content {
        case .missing:
            return ""
        case .content(let content, _):
            return content
        case .binary:
            if error == nil {
                error = String(localized: "Binary file")
            }
            return ""
        case .tooLarge:
            if error == nil {
                error = String(localized: "File is too large to diff")
            }
            return ""
        }
    }

    private nonisolated static func firstGitContent(
        _ specs: [String], in root: String
    ) -> GitContent {
        for spec in specs {
            let content = gitContent(spec, in: root)
            if case .missing = content { continue }
            return content
        }
        return .missing
    }

    private nonisolated static func gitContent(_ spec: String, in root: String) -> GitContent {
        let size = GitStatusModel.runGit(["cat-file", "-s", spec], in: root)
        guard size.status == 0 else { return .missing }
        let byteCount = Int(size.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        guard byteCount <= maxBytes else { return .tooLarge }
        let run = runGitData(["cat-file", "blob", spec], in: root)
        guard run.status == 0 else { return .missing }
        guard run.stdout.count <= maxBytes else { return .tooLarge }
        guard !run.stdout.contains(0),
            let content = String(data: run.stdout, encoding: .utf8)
        else {
            return .binary(run.stdout)
        }
        return .content(content, run.stdout)
    }

    /// GitStatusModel's general runner intentionally exposes decoded text.
    /// Diff blobs need their original bytes so invalid UTF-8 and embedded NULs
    /// cannot be mistaken for an empty text file.
    private nonisolated static func runGitData(
        _ args: [String], in root: String
    ) -> (status: Int32, stdout: Data, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: root, isDirectory: true)
        process.environment = GitCommandRunner.processEnvironment()

        let stdout = Pipe()
        let stderr = Pipe()
        process.standardOutput = stdout
        process.standardError = stderr
        process.standardInput = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return (-1, Data(), error.localizedDescription)
        }

        let outData = DiffPipeData()
        let errData = DiffPipeData()
        let captureLimit = maxBytes + 1
        let readers = DispatchGroup()
        // Pipe EOF is part of this synchronous Git operation. Matching the
        // caller avoids a user-initiated diff load waiting on utility readers.
        let readerQualityOfService = Thread.current.qualityOfService
        readers.enter()
        let stdoutReader = Thread {
            // Drain the pipe so Git cannot deadlock, but retain at most one
            // byte beyond the limit. The index may change between cat-file's
            // size check and this read while an agent is working.
            while true {
                let chunk: Data
                do {
                    guard let next = try stdout.fileHandleForReading.read(upToCount: 64 * 1024),
                        !next.isEmpty
                    else { break }
                    chunk = next
                } catch {
                    break
                }
                let remaining = captureLimit - outData.value.count
                if remaining > 0 {
                    outData.value.append(chunk.prefix(remaining))
                }
            }
            readers.leave()
        }
        stdoutReader.qualityOfService = readerQualityOfService
        stdoutReader.start()
        readers.enter()
        let stderrReader = Thread {
            errData.value = stderr.fileHandleForReading.readDataToEndOfFile()
            readers.leave()
        }
        stderrReader.qualityOfService = readerQualityOfService
        stderrReader.start()
        process.waitUntilExit()
        readers.wait()
        return (
            process.terminationStatus,
            outData.value,
            String(data: errData.value, encoding: .utf8) ?? ""
        )
    }

    private nonisolated static func isUnmerged(path: String, in root: String) -> Bool {
        let run = GitStatusModel.runGit(
            ["--literal-pathspecs", "ls-files", "--unmerged", "--", path], in: root
        )
        return run.status == 0 && !run.stdout.isEmpty
    }

    /// Editing is limited to regular worktree files. In particular, writing a
    /// symlink atomically would replace the link itself with a regular file.
    private nonisolated static func isEditableWorktreeFile(root: String, path: String) -> Bool {
        let url = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(path)
        guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil,
            let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            (attributes[.type] as? FileAttributeType) == .typeRegular
        else { return false }
        return true
    }

    private nonisolated static func readWorktreeContent(
        root: String, path: String, baseline: inout FileSaveSnapshot?, error: inout String?
    ) -> GitContent {
        let url = URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent(path)
        let fm = FileManager.default
        if let destination = try? fm.destinationOfSymbolicLink(atPath: url.path) {
            guard destination.utf8.count <= maxBytes else {
                return .tooLarge
            }
            return .content(destination, Data(destination.utf8))
        }
        do {
            let snapshot = try FileSaveCoordinator.read(path: url.path)
            baseline = snapshot
            if snapshot.isMissing { return .missing }
            guard snapshot.isRegular else {
                throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
            }
            guard let data = snapshot.data else { return .tooLarge }
            guard !data.contains(0),
                let text = String(data: data, encoding: .utf8)
            else {
                return .binary(data)
            }
            return .content(text, data)
        } catch let readError as CocoaError
            where readError.code == .fileNoSuchFile || readError.code == .fileReadNoSuchFile
        {
            // Deleted from the worktree: an empty "after" side is the diff.
            return .missing
        } catch let fileError {
            error = String(
                localized: "Unable to read file: \(fileError.localizedDescription)",
                comment: "Diff error followed by a system-provided error description."
            )
            return .missing
        }
    }
}

/// Font handling for the diff web view, so a diff reads at the same family and
/// size as the terminal and the editor.
///
/// A family the user picked in Settings is installed system-wide and the web
/// view resolves it by name. zshell's bundled JetBrains Mono is different:
/// `TerminalFont.registerBundledFonts` registers it for this process only, and
/// the diff renders in a separate WebKit content process that cannot see it —
/// so its faces travel to the web view as embedded font data. Reading and
/// encoding them happens once for the whole app.
private enum DiffFont {
    static func renderOptions(family: String, size: Double) -> PierreDiffRenderOptions {
        let usesBundled = family.isEmpty || family == TerminalFont.bundledFamily
        return PierreDiffRenderOptions(
            font: .bundled(
                familyName: usesBundled ? TerminalFont.bundledFamily : family,
                faces: usesBundled ? bundledFaces : [],
                sizePoints: size
            )
        )
    }

    /// All four faces travel, rather than letting the browser synthesize bold
    /// and italic: synthetic faces in a monospace grid do not stay aligned
    /// with the real one.
    private static let bundledFaces: [PierreDiffFontFace] = {
        let variants = [
            ("JetBrainsMono-Regular", "400", "normal"),
            ("JetBrainsMono-Bold", "700", "normal"),
            ("JetBrainsMono-Italic", "400", "italic"),
            ("JetBrainsMono-BoldItalic", "700", "italic"),
        ]
        return variants.compactMap { resource, weight, style in
            PierreDiffFontFace.load(
                family: TerminalFont.bundledFamily,
                resource: resource,
                extension: "ttf",
                weight: weight,
                style: style
            )
        }
    }()
}

/// The tab retains this AppKit host across navigation. Both ordinary changes
/// and PR comments use the worker-backed, virtualized multi-file pipeline.
private final class DiffWebHostingView: NSView {
    private let model: DiffWebModel
    private let renderer = PierreMultiDiffNSView()
    private(set) var reviewSelectionRevision = 0
    private var observations: [AnyCancellable] = []
    private var updateScheduled = false

    init(model: DiffWebModel) {
        self.model = model
        super.init(frame: .zero)
        renderer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(renderer)
        NSLayoutConstraint.activate([
            renderer.leadingAnchor.constraint(equalTo: leadingAnchor),
            renderer.trailingAnchor.constraint(equalTo: trailingAnchor),
            renderer.topAnchor.constraint(equalTo: topAnchor),
            renderer.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        renderer.onFileEditChange = { [weak model] in model?.onFileEditChange?($0, $1) }
        renderer.onFileEditComplete = { [weak model] in model?.onFileEditComplete?($0, $1) }
        renderer.onEditorStateChange = { [weak model] in model?.onEditorStateChange?($0, $1) }
        renderer.onAnnotationClick = { [weak model] in model?.onAnnotationClick?($0) }
        renderer.onReady = { [weak model] in model?.isReady = true }
        renderer.onChangeNavigationAvailable = { [weak model] in model?.changeNavigationAvailable = $0 }
        renderer.onReviewSelectionAvailable = { [weak model] available in
            guard let model, model.reviewSelectionAvailable != available else { return }
            model.reviewSelectionAvailable = available
        }
        observations = [
            model.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() },
            AppSettings.shared.$fontFamily.removeDuplicates().sink { [weak self] _ in self?.scheduleUpdate() },
            AppSettings.shared.$fontSize.removeDuplicates().sink { [weak self] _ in self?.scheduleUpdate() },
            AppSettings.shared.$diffWrapLines.removeDuplicates().sink { [weak self] _ in self?.scheduleUpdate() },
            DiffViewPreferences.shared.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() },
        ]
        updateRenderer()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    var canNavigateChanges: Bool { model.isReady && model.changeNavigationAvailable }

    func navigateChange(forward: Bool) { renderer.navigateChange(forward: forward) }

    func clearReviewSelection() {
        reviewSelectionRevision &+= 1
        if model.reviewSelectionAvailable { model.reviewSelectionAvailable = false }
        renderer.clearReviewSelection()
    }

    func captureReviewSelection(_ completion: @escaping (PierreMultiDiffNSView.ReviewSelection?) -> Void) {
        renderer.captureReviewSelection(maxBytes: AgentContextDraft.maximumBytes, completion: completion)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        model.updateAppearance(effectiveAppearance)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        model.updateAppearance(effectiveAppearance)
    }

    private func scheduleUpdate() {
        guard !updateScheduled else { return }
        updateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.updateScheduled = false
            self.updateRenderer()
        }
    }

    private func updateRenderer() {
        let preferences = DiffViewPreferences.shared, settings = AppSettings.shared
        renderer.update(
            files: [
                PierreDiffFile(
                    id: model.fileID, name: model.fileName,
                    oldName: model.oldFileName, oldContents: model.oldContent, newContents: model.newContent,
                    isEditable: model.canEdit && preferences.prefersEditing, annotations: model.annotations)
            ],
            diffStyle: preferences.diffStyle, overflowMode: model.overflowMode,
            renderOptions: DiffFont.renderOptions(family: settings.fontFamily, size: settings.fontSize),
            usesDarkAppearance: model.usesDarkAppearance)
        if let state = model.restoredEditorState {
            model.restoredEditorState = nil
            renderer.restoreEditorState(state, fileID: model.fileID)
        }
    }
}

/// AppKit owns the binary image comparison so each side gets the same zooming
/// and viewport behavior as Files previews.
private struct DiffImageComparisonHostView: NSViewRepresentable {
    let comparison: DiffTab.ImageComparison

    func makeNSView(context: Context) -> DiffImageComparisonNSView {
        let view = DiffImageComparisonNSView()
        view.update(comparison: comparison)
        return view
    }

    func updateNSView(_ view: DiffImageComparisonNSView, context: Context) {
        view.update(comparison: comparison)
    }
}

@MainActor
final class DiffImageComparisonNSView: NSView {
    private let before = DiffImageComparisonSideView(
        title: String(localized: "Before", comment: "The previous version in an image diff.")
    )
    private let after = DiffImageComparisonSideView(
        title: String(localized: "After", comment: "The new version in an image diff.")
    )
    private let divider = NSView()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        for view in [before, divider, after] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        divider.wantsLayer = true

        NSLayoutConstraint.activate([
            before.leadingAnchor.constraint(equalTo: leadingAnchor),
            before.topAnchor.constraint(equalTo: topAnchor),
            before.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.leadingAnchor.constraint(equalTo: before.trailingAnchor),
            divider.topAnchor.constraint(equalTo: topAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.widthAnchor.constraint(equalToConstant: 1),
            after.leadingAnchor.constraint(equalTo: divider.trailingAnchor),
            after.trailingAnchor.constraint(equalTo: trailingAnchor),
            after.topAnchor.constraint(equalTo: topAnchor),
            after.bottomAnchor.constraint(equalTo: bottomAnchor),
            before.widthAnchor.constraint(equalTo: after.widthAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(comparison: DiffTab.ImageComparison) {
        before.update(imageData: comparison.beforeData)
        after.update(imageData: comparison.afterData)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            divider.layer?.backgroundColor = Theme.divider.cgColor
        }
    }
}

@MainActor
private final class DiffImageComparisonSideView: NSView {
    private let titleLabel: NSTextField
    private let divider = NSView()
    private var content: NSView?
    private var imageData: Data?

    init(title: String) {
        titleLabel = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        wantsLayer = true

        titleLabel.font = .systemFont(ofSize: 11, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.lineBreakMode = .byTruncatingTail
        divider.wantsLayer = true
        for view in [titleLabel, divider] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 7),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(imageData: Data?) {
        guard self.imageData != imageData || content == nil else { return }
        self.imageData = imageData
        content?.removeFromSuperview()

        let replacement: NSView
        if let imageData, let image = NSImage(data: imageData) {
            replacement = ImagePreviewView(image: image, backgroundColor: Theme.background)
            replacement.setAccessibilityLabel(titleLabel.stringValue)
        } else {
            replacement = placeholder(
                text: String(localized: imageData == nil ? "No image" : "Image unavailable")
            )
        }
        replacement.translatesAutoresizingMaskIntoConstraints = false
        addSubview(replacement)
        NSLayoutConstraint.activate([
            replacement.leadingAnchor.constraint(equalTo: leadingAnchor),
            replacement.trailingAnchor.constraint(equalTo: trailingAnchor),
            replacement.topAnchor.constraint(equalTo: divider.bottomAnchor),
            replacement.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        content = replacement
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
    }

    private func placeholder(text: String) -> NSView {
        let container = NSView()
        let icon = NSImageView()
        let label = NSTextField(labelWithString: text)
        icon.image = NSImage(systemSymbolName: "photo", accessibilityDescription: nil)
        icon.contentTintColor = .tertiaryLabelColor
        label.font = .systemFont(ofSize: 11)
        label.textColor = .tertiaryLabelColor
        label.alignment = .center
        let stack = NSStackView(views: [icon, label])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 12),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -12),
        ])
        container.setAccessibilityElement(true)
        container.setAccessibilityLabel("\(titleLabel.stringValue): \(text)")
        return container
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            divider.layer?.backgroundColor = Theme.divider.cgColor
        }
    }
}

struct DiffViewerView: NSViewRepresentable {
    let diff: DiffTab
    let isSelected: Bool

    init(diff: DiffTab, isSelected: Bool = true) {
        self.diff = diff
        self.isSelected = isSelected
    }

    func makeNSView(context: Context) -> DiffViewerNSView { DiffViewerNSView(diff: diff) }
    func updateNSView(_ view: DiffViewerNSView, context: Context) { view.setSelected(isSelected) }
}

@MainActor
final class DiffViewerNSView: NSView {
    private let diff: DiffTab
    private weak var manager: TerminalManager?
    private weak var owningProject: Project?
    private var isAddingSelection = false
    private let controls = DiffControlsNSView()
    private let conflict = NSTextField(labelWithString: "")
    private let saveError = NSTextField(labelWithString: "")
    private let hunkErrorBanner = DiffHunkErrorBannerNSView()
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let content = NSView()
    private let placeholder = NSTextField(wrappingLabelWithString: "")
    private let skeleton = DiffSkeletonNSView()
    private var imageView: DiffImageComparisonNSView?
    private var shownContent: NSView?
    private var observations: [AnyCancellable] = []
    private var selected = false
    private var scheduled = false
    private var materializing = false

    init(diff: DiffTab, manager: TerminalManager? = nil) {
        self.diff = diff
        self.manager = manager
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        for view in [controls, conflict, saveError, hunkErrorBanner, notice, content] { addSubview(view) }
        conflict.font = .systemFont(ofSize: 11, weight: .medium)
        conflict.textColor = .systemOrange
        saveError.font = .systemFont(ofSize: 11)
        saveError.textColor = .systemOrange
        hunkErrorBanner.isHidden = true
        hunkErrorBanner.onDismiss = { [weak diff] in diff?.hunkActionError = nil }
        notice.font = .systemFont(ofSize: 11)
        notice.textColor = .secondaryLabelColor
        placeholder.font = .systemFont(ofSize: 11)
        placeholder.textColor = .tertiaryLabelColor
        placeholder.alignment = .center
        observations = [
            diff.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() },
            diff.web.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() },
            diff.pullRequest.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() },
            diff.pullRequestWeb.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() },
            DiffViewPreferences.shared.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() },
            DiffReviewStore.shared.objectWillChange.sink { [weak self] _ in self?.scheduleUpdate() },
            AppSettings.shared.$diffWrapLines.removeDuplicates().sink { [weak self] _ in self?.scheduleUpdate() },
            NotificationCenter.default.publisher(for: AppLocalization.didChange)
                .sink { [weak self] _ in self?.scheduleUpdate() },
            Timer.publish(every: 60, on: .main, in: .common).autoconnect().sink { [weak self] _ in
                guard let self, self.selected, self.window != nil,
                    self.diff.commitHash == nil, self.diff.treeComparison == nil
                else { return }
                self.diff.pullRequest.sync(directory: self.diff.repoRoot)
            },
        ]
        updateContent()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func setSelected(_ selected: Bool, project: Project? = nil) {
        guard self.selected != selected || owningProject !== project else { return }
        (diff.webHostView as? DiffWebHostingView)?.clearReviewSelection()
        self.selected = selected
        owningProject = project
        if selected { diff.refreshWhenSelected() }
        updateContent()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { (diff.webHostView as? DiffWebHostingView)?.clearReviewSelection() }
        scheduleUpdate()
    }

    override func layout() {
        super.layout()
        var top: CGFloat = 0
        for banner in [conflict, saveError, hunkErrorBanner, notice] where !banner.isHidden {
            let height: CGFloat
            if banner === notice {
                height = max(28, notice.sizeThatFits(NSSize(width: max(0, bounds.width - 20), height: 200)).height + 12)
            } else if banner === hunkErrorBanner {
                height = hunkErrorBanner.preferredHeight(forWidth: bounds.width)
            } else {
                height = 28
            }
            if banner === hunkErrorBanner {
                banner.frame = NSRect(x: 0, y: top, width: bounds.width, height: height)
            } else {
                banner.frame = NSRect(x: 10, y: top + 6, width: max(0, bounds.width - 20), height: height - 12)
            }
            top += height
        }
        controls.frame = NSRect(x: 0, y: top, width: bounds.width, height: DiffViewerLayout.controlsHeight)
        top += DiffViewerLayout.controlsHeight
        content.frame = NSRect(x: 0, y: top, width: bounds.width, height: max(0, bounds.height - top))
        if shownContent === placeholder {
            let size = placeholder.sizeThatFits(NSSize(width: max(0, content.bounds.width - 48), height: 300))
            placeholder.frame = NSRect(
                x: 24, y: (content.bounds.height - size.height) / 2,
                width: max(0, content.bounds.width - 48), height: size.height)
        } else {
            shownContent?.frame = content.bounds
        }
        skeleton.frame = content.bounds
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateColors()
    }

    private func scheduleUpdate() {
        guard !scheduled else { return }
        scheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduled = false
            self.updateContent()
        }
    }

    private func updateContent() {
        let prMode = diff.showsPullRequestComments
        let snapshot = prMode ? nil : diff.reviewSnapshot
        controls.update(
            diffStyle: diff.diffStyle,
            wrapsLines: AppSettings.shared.diffWrapLines,
            isEditing: diff.isEditable && DiffViewPreferences.shared.prefersEditing,
            canEdit: diff.isEditable && !prMode,
            showsLayout: prMode || diff.imageComparison == nil,
            reviewAvailable: snapshot != nil,
            reviewed: snapshot.map(DiffReviewStore.shared.isReviewed) ?? false,
            commentsAvailable: diff.canShowPullRequestComments,
            showsComments: prMode,
            reviewActionsAvailable: prMode && { if case .ready = diff.pullRequestReviewState { true } else { false } }(),
            hunks: diff.hunks,
            selectedHunkIndex: diff.selectedHunkIndex,
            staged: diff.staged,
            hunksAvailable: diff.canUseHunkActions,
            isApplyingHunk: diff.isApplyingHunk,
            canStageHunk: AppSettings.shared.isCommandEnabled(.gitStageHunk),
            canUnstageHunk: AppSettings.shared.isCommandEnabled(.gitUnstageHunk),
            canDiscardHunk: AppSettings.shared.isCommandEnabled(.gitDiscardHunk),
            onDiffStyleChange: { [weak diff] in diff?.setDiffStyle($0) },
            onWrapLinesChange: { AppSettings.shared.diffWrapLines = $0 },
            onEditingChange: { [weak diff] in diff?.setEditing($0) },
            onNavigateChange: { [weak self] forward in self?.navigateChange(forward: forward) },
            onAddSelection: { [weak self] in self?.addSelectionToDraft(promptsForComment: false) },
            onAddSelectionWithComment: { [weak self] in self?.addSelectionToDraft(promptsForComment: true) },
            onReviewChange: { reviewed in
                guard let snapshot else { return }
                DiffReviewStore.shared.setReviewed(reviewed, for: snapshot)
            },
            onComments: { [weak diff] in
                guard let diff else { return }
                if diff.showsPullRequestComments { diff.hidePullRequestComments() } else { diff.showPullRequestComments() }
            },
            onRefreshComments: { [weak diff] in diff?.showPullRequestComments(force: true) },
            onPullRequestReview: { [weak diff] in diff?.showPullRequestReview() },
            onSelectHunk: { [weak diff] in diff?.selectHunk(at: $0) },
            onStageHunk: { [weak diff] in diff?.stageSelectedHunk() },
            onUnstageHunk: { [weak diff] in diff?.unstageSelectedHunk() },
            onDiscardHunk: { [weak self] in self?.requestDiscardSelectedHunk() })
        conflict.isHidden = prMode || !diff.isUnmerged
        conflict.stringValue = String(localized: "Unresolved merge conflict")
        saveError.isHidden = diff.saveError == nil
        saveError.stringValue =
            diff.saveError.map {
                String(localized: "Could not save: \($0)", comment: "Diff save error with system details.")
            } ?? ""
        hunkErrorBanner.update(message: prMode ? nil : diff.hunkActionError)
        notice.isHidden = true
        if prMode {
            switch diff.pullRequestReviewState {
            case .idle, .loading:
                showPlaceholder(String(localized: "Loading PR comments…"))
            case .failed(let failure):
                showPlaceholder(failure.message)
            case .ready(let file):
                guard file.identity == diff.currentPullRequestIdentity else {
                    showPlaceholder(ProjectPullRequestReviewState.Failure.changed.message)
                    break
                }
                let annotations = file.annotations
                if diff.pullRequestWeb.annotations != annotations { diff.pullRequestWeb.annotations = annotations }
                var messages = ["#\(file.identity.number)"]
                if file.outdatedThreadCount > 0 { messages.append(String(localized: "Outdated comments are hidden.")) }
                if file.annotations.isEmpty { messages.append(String(localized: "No PR comments for this file")) }
                notice.stringValue = messages.joined(separator: " · ")
                notice.isHidden = false
                if let host = diff.pullRequestWebHostView {
                    show(host, ready: diff.pullRequestWeb.isReady)
                } else {
                    show(skeleton, ready: true)
                }
            }
        } else if let error = diff.error {
            showPlaceholder(error)
        } else if let comparison = diff.imageComparison {
            if imageView == nil { imageView = DiffImageComparisonNSView() }
            imageView?.update(comparison: comparison)
            show(imageView!, ready: true)
        } else if !diff.hasTextChanges {
            if diff.isLoading {
                show(skeleton, ready: true)
            } else {
                showPlaceholder(diff.isUnmerged ? String(localized: "Conflict is still unresolved") : String(localized: "No changes"))
            }
        } else if let host = diff.webHostView {
            show(host, ready: diff.web.isReady)
        } else {
            show(skeleton, ready: true)
            if selected, !materializing {
                materializing = true
                Task { [weak self] in
                    guard let self else { return }
                    await self.diff.materializeWebHostView()
                    self.materializing = false
                    self.updateContent()
                }
            }
        }
        controls.setChangeNavigationEnabled(navigationHost != nil)
        updateDraftAction()
        updateColors()
        needsLayout = true
    }

    private var navigationHost: DiffWebHostingView? {
        guard let host = shownContent as? DiffWebHostingView, host.canNavigateChanges else { return nil }
        if diff.showsPullRequestComments {
            guard host === diff.pullRequestWebHostView, case .ready(let file) = diff.pullRequestReviewState,
                file.identity == diff.currentPullRequestIdentity
            else { return nil }
            return host
        }
        guard host === diff.webHostView, !diff.isLoading, diff.error == nil, diff.imageComparison == nil,
            !(diff.isEditable && DiffViewPreferences.shared.prefersEditing)
        else { return nil }
        return host
    }

    private func navigateChange(forward: Bool) {
        navigationHost?.navigateChange(forward: forward)
    }

    private var draftProject: Project? {
        guard selected, !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty,
            let window, window.isVisible, !window.isMiniaturized, let manager, window === manager.presentationWindow,
            let project = owningProject, !project.isRemote, project === manager.selectedProject, let tab = project.selectedTab,
            tab.allPanes.contains(where: { pane in
                guard !tab.isZoomed || pane.id == tab.focusedPaneID, case .diff(let displayed) = pane.content else { return false }
                return displayed === diff
            })
        else { return nil }
        return project
    }

    private var draftHost: DiffWebHostingView? {
        guard !diff.showsPullRequestComments, !diff.isUnmerged, !diff.isDirty else { return nil }
        return navigationHost
    }

    private func updateDraftAction() {
        let available = draftHost != nil && draftProject != nil
        controls.setDraftAction(available: available, enabled: available && diff.web.reviewSelectionAvailable && !isAddingSelection)
    }

    private func addSelectionToDraft(promptsForComment: Bool) {
        guard !isAddingSelection, diff.web.reviewSelectionAvailable,
            let manager, let project = draftProject, let host = draftHost
        else { return }
        let revision = host.reviewSelectionRevision
        isAddingSelection = true
        updateDraftAction()
        host.captureReviewSelection { [weak self, weak project, weak host] selection in
            guard let self else { return }
            defer {
                self.isAddingSelection = false
                self.updateDraftAction()
            }
            guard let project, self.draftProject === project, let host, self.draftHost === host,
                host.reviewSelectionRevision == revision,
                let selection, let source = self.diff.draftSource(for: selection)
            else { return }
            if promptsForComment {
                AgentContextDraftController.shared.promptForCommentAndAppend(
                    source.text, source: source.source, for: project, manager: manager,
                    hostWindow: self.window,
                    revalidate: { [weak self, weak project, weak host] in
                        guard let self, let project, let host else { return false }
                        return self.draftProject === project && self.draftHost === host
                            && host.reviewSelectionRevision == revision
                    },
                    onAppended: { [weak host] in host?.clearReviewSelection() })
            } else if AgentContextDraftController.shared.append(
                source.text, source: source.source, for: project, manager: manager)
            {
                host.clearReviewSelection()
            }
        }
    }

    private func showPlaceholder(_ text: String) {
        placeholder.stringValue = text
        show(placeholder, ready: true)
    }

    private func show(_ view: NSView, ready: Bool) {
        if shownContent !== view {
            shownContent?.removeFromSuperview()
            shownContent = view
            view.autoresizingMask = [.width, .height]
            content.addSubview(view)
        }
        if ready || view === skeleton { if view !== skeleton { skeleton.removeFromSuperview() } } else { content.addSubview(skeleton) }
    }

    func requestDiscardSelectedHunk() {
        guard diff.canDiscardSelectedHunk, let hunk = diff.selectedHunk else { return }
        guard let hostWindow = AppWindowPresentation.hostWindow(relativeTo: window) else { return }
        let fileName = diff.name
        let summary = hunk.summary
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(
            localized: "Discard hunk \(summary) in \(fileName)?",
            comment: "Discard hunk confirmation title. Placeholders are the line range summary and file name."
        )
        alert.informativeText = String(
            localized: "This restores the index lines for this hunk and keeps other changes in the file.",
            comment: "Explains the scope of discarding a single Git diff hunk."
        )
        alert.addButton(withTitle: String(localized: "Discard Hunk"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        alert.buttons.first?.hasDestructiveAction = true
        alert.beginSheetModal(for: hostWindow) { [weak diff] response in
            guard response == .alertFirstButtonReturn else { return }
            diff?.discardSelectedHunk(expectedHunkID: hunk.id)
        }
    }

    private func updateColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = Theme.background.cgColor }
    }
}

private final class DiffHunkErrorBannerNSView: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private let dismissButton = WorkspaceChromeButton(symbol: "xmark", label: "")
    var onDismiss: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.font = .systemFont(ofSize: 11)
        label.textColor = .systemOrange
        dismissButton.onAction = { [weak self] in self?.onDismiss?() }
        for view in [label, dismissButton] as [NSView] {
            addSubview(view)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override var isFlipped: Bool { true }

    func update(message: String?) {
        isHidden = message == nil
        label.stringValue = message ?? ""
        dismissButton.configure(symbol: "xmark", label: String(localized: "Dismiss Error"))
        needsLayout = true
    }

    func preferredHeight(forWidth width: CGFloat) -> CGFloat {
        let textWidth = max(40, width - 48)
        let measured = label.sizeThatFits(NSSize(width: textWidth, height: 160)).height
        return max(28, ceil(measured) + 12)
    }

    override func layout() {
        super.layout()
        let buttonSize: CGFloat = 20
        dismissButton.frame = NSRect(
            x: max(10, bounds.width - buttonSize - 8),
            y: max(4, (bounds.height - buttonSize) / 2),
            width: buttonSize, height: buttonSize
        )
        let textWidth = max(0, dismissButton.frame.minX - 16)
        let textHeight = label.sizeThatFits(NSSize(width: textWidth, height: 160)).height
        label.frame = NSRect(
            x: 10, y: max(4, (bounds.height - textHeight) / 2),
            width: textWidth, height: textHeight
        )
    }
}

private final class DiffSkeletonNSView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        Theme.background.setFill()
        dirtyRect.fill()
        NSColor.labelColor.withAlphaComponent(0.05).setFill()
        let widths: [CGFloat] = [0.42, 0.62, 0.30, 0.55, 0.38, 0.50, 0.24, 0.16]
        for row in 0 ..< 24 {
            let y = CGFloat(row) * 18 + 16
            NSBezierPath(
                roundedRect: NSRect(
                    x: row % 8 == 0 ? 16 : 34, y: y,
                    width: bounds.width * widths[row % 8] * 0.55, height: 9), xRadius: 3, yRadius: 3
            ).fill()
        }
    }
}

private enum DiffViewerLayout {
    static let controlsHeight: CGFloat = 37
}

private final class DiffControlsNSView: NSView {
    private let reviewButton = DiffReviewButton()
    private let commentsButton = NSButton(title: "", target: nil, action: nil)
    private let refreshButton = WorkspaceChromeButton(symbol: "arrow.clockwise", label: "")
    private let pullRequestReviewButton = WorkspaceChromeButton(symbol: "checkmark.bubble", label: "")
    private let hunkPopUp = NSPopUpButton(frame: .zero, pullsDown: false)
    private let stageHunkButton = NSButton(title: "", target: nil, action: nil)
    private let unstageHunkButton = NSButton(title: "", target: nil, action: nil)
    private let discardHunkButton = NSButton(title: "", target: nil, action: nil)
    private let previousChangeButton = WorkspaceChromeButton(symbol: "chevron.up", label: "")
    private let nextChangeButton = WorkspaceChromeButton(symbol: "chevron.down", label: "")
    private let wrapLinesButton = WorkspaceChromeButton(symbol: "arrow.turn.down.left", label: "")
    private let addSelectionButton = WorkspaceChromeButton(symbol: "text.badge.plus", label: "")
    private let addCommentButton = WorkspaceChromeButton(symbol: "text.bubble", label: "")
    private let optionsButton = WorkspaceChromeButton(symbol: "ellipsis", label: "")
    private let leadingControls = NSStackView()
    private let trailingControls = NSStackView()
    private let modeControl = NSSegmentedControl(
        labels: [
            String(localized: "Review", comment: "Read-only mode for a diff."),
            String(localized: "Edit", comment: "Editable mode for a diff."),
        ],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let layoutControl = NSSegmentedControl(
        labels: [
            String(localized: "Unified", comment: "A single-column diff layout."),
            String(localized: "Split", comment: "A side-by-side diff layout."),
        ],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    private let divider = NSView()
    private var onDiffStyleChange: ((DiffStyle) -> Void)?
    private var onWrapLinesChange: ((Bool) -> Void)?
    private var onEditingChange: ((Bool) -> Void)?
    private var onNavigateChange: ((Bool) -> Void)?
    private var onAddSelection: (() -> Void)?
    private var onAddSelectionWithComment: (() -> Void)?
    private var showsDraftAction = false
    private var onReviewChange: ((Bool) -> Void)?
    private var onComments: (() -> Void)?
    private var onRefreshComments: (() -> Void)?
    private var onPullRequestReview: (() -> Void)?
    private var onSelectHunk: ((Int) -> Void)?
    private var onStageHunk: (() -> Void)?
    private var onUnstageHunk: (() -> Void)?
    private var onDiscardHunk: (() -> Void)?
    private var reviewTitle = ""
    private var commentsTitle = ""
    private var stageHunkTitle = ""
    private var unstageHunkTitle = ""
    private var discardHunkTitle = ""
    private var hunkItemTitles: [String] = []
    private var showsHunkControls = false
    private var isHunkStaged = false
    private var canStageHunk = false
    private var canUnstageHunk = false
    private var canDiscardHunk = false
    private var isApplyingHunk = false
    private var selectedHunkIndex = 0
    private var hunkPopUpMaxWidthConstraint: NSLayoutConstraint?
    private var canEdit = false
    private var showsLayout = true

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        leadingControls.orientation = .horizontal
        leadingControls.alignment = .centerY
        leadingControls.spacing = 8
        leadingControls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(leadingControls)
        for button in [
            reviewButton, commentsButton, refreshButton, pullRequestReviewButton,
            hunkPopUp, stageHunkButton, unstageHunkButton, discardHunkButton,
        ] { leadingControls.addArrangedSubview(button) }
        reviewButton.onToggle = { [weak self] in self?.onReviewChange?($0) }
        commentsButton.bezelStyle = .accessoryBarAction
        commentsButton.controlSize = .small
        commentsButton.imagePosition = .imageLeading
        commentsButton.target = self
        commentsButton.action = #selector(commentsClicked)
        refreshButton.onAction = { [weak self] in self?.onRefreshComments?() }
        pullRequestReviewButton.onAction = { [weak self] in self?.onPullRequestReview?() }
        hunkPopUp.controlSize = .small
        hunkPopUp.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        hunkPopUp.lineBreakMode = .byTruncatingMiddle
        hunkPopUp.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        hunkPopUp.target = self
        hunkPopUp.action = #selector(hunkSelected)
        hunkPopUp.isHidden = true
        for (button, action) in [
            (stageHunkButton, #selector(stageHunkClicked)),
            (unstageHunkButton, #selector(unstageHunkClicked)),
            (discardHunkButton, #selector(discardHunkClicked)),
        ] {
            button.bezelStyle = .accessoryBarAction
            button.controlSize = .small
            button.imagePosition = .imageLeading
            button.target = self
            button.action = action
            button.isHidden = true
        }
        let maxHunkWidth = hunkPopUp.widthAnchor.constraint(lessThanOrEqualToConstant: 190)
        maxHunkWidth.isActive = true
        hunkPopUpMaxWidthConstraint = maxHunkWidth

        trailingControls.orientation = .horizontal
        trailingControls.alignment = .centerY
        trailingControls.spacing = 8
        trailingControls.translatesAutoresizingMaskIntoConstraints = false
        addSubview(trailingControls)
        for control in [modeControl, layoutControl] {
            control.controlSize = .small
            trailingControls.addArrangedSubview(control)
        }
        trailingControls.addArrangedSubview(optionsButton)
        trailingControls.addArrangedSubview(previousChangeButton)
        trailingControls.addArrangedSubview(nextChangeButton)
        trailingControls.addArrangedSubview(wrapLinesButton)
        trailingControls.addArrangedSubview(addSelectionButton)
        trailingControls.addArrangedSubview(addCommentButton)
        addSelectionButton.isHidden = true
        addCommentButton.isHidden = true
        addSelectionButton.onAction = { [weak self] in self?.onAddSelection?() }
        addCommentButton.onAction = { [weak self] in self?.onAddSelectionWithComment?() }
        previousChangeButton.onAction = { [weak self] in self?.onNavigateChange?(false) }
        nextChangeButton.onAction = { [weak self] in self?.onNavigateChange?(true) }
        optionsButton.isHidden = true
        optionsButton.onAction = { [weak self] in self?.showOptions() }
        wrapLinesButton.setButtonType(.pushOnPushOff)
        wrapLinesButton.onAction = { [weak self] in
            guard let self else { return }
            self.onWrapLinesChange?(self.wrapLinesButton.state == .on)
        }
        modeControl.target = self
        modeControl.action = #selector(modeChanged)
        modeControl.setAccessibilityLabel(String(localized: "Diff Mode"))
        layoutControl.target = self
        layoutControl.action = #selector(layoutChanged)
        layoutControl.setAccessibilityLabel(String(localized: "Diff Layout"))

        divider.wantsLayer = true
        divider.translatesAutoresizingMaskIntoConstraints = false
        addSubview(divider)

        NSLayoutConstraint.activate([
            leadingControls.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            leadingControls.centerYAnchor.constraint(equalTo: centerYAnchor),
            leadingControls.trailingAnchor.constraint(lessThanOrEqualTo: trailingControls.leadingAnchor, constant: -8),
            refreshButton.widthAnchor.constraint(equalToConstant: 24),
            refreshButton.heightAnchor.constraint(equalToConstant: 24),
            pullRequestReviewButton.widthAnchor.constraint(equalToConstant: 24),
            pullRequestReviewButton.heightAnchor.constraint(equalToConstant: 24),
            previousChangeButton.widthAnchor.constraint(equalToConstant: 24),
            previousChangeButton.heightAnchor.constraint(equalToConstant: 24),
            nextChangeButton.widthAnchor.constraint(equalToConstant: 24),
            nextChangeButton.heightAnchor.constraint(equalToConstant: 24),
            wrapLinesButton.widthAnchor.constraint(equalToConstant: 24),
            wrapLinesButton.heightAnchor.constraint(equalToConstant: 24),
            addSelectionButton.widthAnchor.constraint(equalToConstant: 24),
            addSelectionButton.heightAnchor.constraint(equalToConstant: 24),
            addCommentButton.widthAnchor.constraint(equalToConstant: 24),
            addCommentButton.heightAnchor.constraint(equalToConstant: 24),
            optionsButton.widthAnchor.constraint(equalToConstant: 24),
            optionsButton.heightAnchor.constraint(equalToConstant: 24),
            trailingControls.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            trailingControls.centerYAnchor.constraint(equalTo: centerYAnchor),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            divider.bottomAnchor.constraint(equalTo: bottomAnchor),
            divider.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func update(
        diffStyle: DiffStyle,
        wrapsLines: Bool,
        isEditing: Bool,
        canEdit: Bool,
        showsLayout: Bool,
        reviewAvailable: Bool,
        reviewed: Bool,
        commentsAvailable: Bool,
        showsComments: Bool,
        reviewActionsAvailable: Bool,
        hunks: [GitDiffHunk],
        selectedHunkIndex: Int,
        staged: Bool,
        hunksAvailable: Bool,
        isApplyingHunk: Bool,
        canStageHunk: Bool,
        canUnstageHunk: Bool,
        canDiscardHunk: Bool,
        onDiffStyleChange: @escaping (DiffStyle) -> Void,
        onWrapLinesChange: @escaping (Bool) -> Void,
        onEditingChange: @escaping (Bool) -> Void,
        onNavigateChange: @escaping (Bool) -> Void,
        onAddSelection: @escaping () -> Void,
        onAddSelectionWithComment: @escaping () -> Void,
        onReviewChange: @escaping (Bool) -> Void,
        onComments: @escaping () -> Void,
        onRefreshComments: @escaping () -> Void,
        onPullRequestReview: @escaping () -> Void,
        onSelectHunk: @escaping (Int) -> Void,
        onStageHunk: @escaping () -> Void,
        onUnstageHunk: @escaping () -> Void,
        onDiscardHunk: @escaping () -> Void
    ) {
        self.canEdit = canEdit
        self.showsLayout = showsLayout
        self.onDiffStyleChange = onDiffStyleChange
        self.onWrapLinesChange = onWrapLinesChange
        self.onEditingChange = onEditingChange
        self.onNavigateChange = onNavigateChange
        self.onAddSelection = onAddSelection
        self.onAddSelectionWithComment = onAddSelectionWithComment
        self.onReviewChange = onReviewChange
        self.onComments = onComments
        self.onRefreshComments = onRefreshComments
        self.onPullRequestReview = onPullRequestReview
        self.onSelectHunk = onSelectHunk
        self.onStageHunk = onStageHunk
        self.onUnstageHunk = onUnstageHunk
        self.onDiscardHunk = onDiscardHunk
        updateAppearanceColors()
        reviewButton.update(reviewed: reviewed, available: reviewAvailable)
        reviewTitle = reviewButton.title
        reviewButton.isHidden = showsComments || !reviewAvailable
        commentsButton.isHidden = !commentsAvailable && !showsComments
        commentsTitle = showsComments ? String(localized: "Back to Changes") : String(localized: "PR Comments")
        commentsButton.title = commentsTitle
        commentsButton.image = NSImage(systemSymbolName: showsComments ? "chevron.left" : "text.bubble", accessibilityDescription: nil)
        commentsButton.setAccessibilityLabel(commentsButton.title)
        commentsButton.toolTip = commentsButton.title
        refreshButton.isHidden = !showsComments || !commentsAvailable
        refreshButton.configure(symbol: "arrow.clockwise", label: String(localized: "Refresh PR Comments"))
        pullRequestReviewButton.isHidden = !showsComments
        pullRequestReviewButton.isEnabled = reviewActionsAvailable
        pullRequestReviewButton.configure(symbol: "checkmark.bubble", label: String(localized: "Review Pull Request…"))

        self.isHunkStaged = staged
        self.canStageHunk = canStageHunk
        self.canUnstageHunk = canUnstageHunk
        self.canDiscardHunk = canDiscardHunk
        self.isApplyingHunk = isApplyingHunk
        self.selectedHunkIndex = selectedHunkIndex
        let hasActionEnabled = staged ? canUnstageHunk : (canStageHunk || canDiscardHunk)
        showsHunkControls = hunksAvailable && !showsComments && !hunks.isEmpty && hasActionEnabled
        let titles = hunks.enumerated().map { index, hunk in
            String(
                localized: "Hunk \(index + 1)/\(hunks.count) · \(hunk.summary)",
                comment: "Diff hunk selector label. Placeholders are 1-based hunk number, total hunks, and line range summary."
            )
        }
        if hunkItemTitles != titles {
            hunkItemTitles = titles
            hunkPopUp.removeAllItems()
            hunkPopUp.addItems(withTitles: titles)
        }
        if hunkPopUp.numberOfItems > 0 {
            let clamped = min(max(0, selectedHunkIndex), hunkPopUp.numberOfItems - 1)
            if hunkPopUp.indexOfSelectedItem != clamped { hunkPopUp.selectItem(at: clamped) }
        }
        hunkPopUp.setAccessibilityLabel(String(localized: "Select Hunk"))
        hunkPopUp.toolTip = String(localized: "Select Hunk")
        hunkPopUp.isHidden = !showsHunkControls
        hunkPopUp.isEnabled = showsHunkControls && !isApplyingHunk

        stageHunkTitle = String(localized: "Stage Hunk")
        unstageHunkTitle = String(localized: "Unstage Hunk")
        discardHunkTitle = String(localized: "Discard Hunk")
        stageHunkButton.title = stageHunkTitle
        stageHunkButton.image = NSImage(systemSymbolName: "plus.circle", accessibilityDescription: stageHunkTitle)
        stageHunkButton.setAccessibilityLabel(stageHunkTitle)
        stageHunkButton.toolTip = stageHunkTitle
        stageHunkButton.isHidden = !showsHunkControls || staged || !canStageHunk
        stageHunkButton.isEnabled = showsHunkControls && !isApplyingHunk

        unstageHunkButton.title = unstageHunkTitle
        unstageHunkButton.image = NSImage(systemSymbolName: "minus.circle", accessibilityDescription: unstageHunkTitle)
        unstageHunkButton.setAccessibilityLabel(unstageHunkTitle)
        unstageHunkButton.toolTip = unstageHunkTitle
        unstageHunkButton.isHidden = !showsHunkControls || !staged || !canUnstageHunk
        unstageHunkButton.isEnabled = showsHunkControls && !isApplyingHunk

        discardHunkButton.title = discardHunkTitle
        discardHunkButton.image = NSImage(systemSymbolName: "arrow.uturn.backward", accessibilityDescription: discardHunkTitle)
        discardHunkButton.setAccessibilityLabel(discardHunkTitle)
        discardHunkButton.toolTip = discardHunkTitle
        discardHunkButton.isHidden = !showsHunkControls || staged || !canDiscardHunk
        discardHunkButton.isEnabled = showsHunkControls && !isApplyingHunk

        modeControl.setLabel(String(localized: "Review", comment: "Read-only mode for a diff."), forSegment: 0)
        modeControl.setLabel(String(localized: "Edit", comment: "Editable mode for a diff."), forSegment: 1)
        modeControl.setAccessibilityLabel(String(localized: "Diff Mode"))
        layoutControl.setLabel(String(localized: "Unified", comment: "A single-column diff layout."), forSegment: 0)
        layoutControl.setLabel(String(localized: "Split", comment: "A side-by-side diff layout."), forSegment: 1)
        layoutControl.setAccessibilityLabel(String(localized: "Diff Layout"))
        layoutControl.selectedSegment = diffStyle == .split ? 1 : 0
        modeControl.isHidden = !canEdit
        layoutControl.isHidden = !showsLayout
        previousChangeButton.isHidden = !showsLayout
        nextChangeButton.isHidden = !showsLayout
        previousChangeButton.configure(
            symbol: "chevron.up", label: String(localized: "Previous Change", comment: "Jump to the previous change in a Git diff."))
        nextChangeButton.configure(
            symbol: "chevron.down", label: String(localized: "Next Change", comment: "Jump to the next change in a Git diff."))
        wrapLinesButton.isHidden = !showsLayout
        wrapLinesButton.configure(symbol: "arrow.turn.down.left", label: String(localized: "Wrap lines to diff width"))
        wrapLinesButton.state = wrapsLines ? .on : .off
        wrapLinesButton.contentTintColor = wrapsLines ? .controlAccentColor : .secondaryLabelColor
        wrapLinesButton.setAccessibilityValue(wrapsLines ? 1 : 0)
        addSelectionButton.configure(symbol: "text.badge.plus", label: String(localized: "Add Selection to Agent Draft"))
        addCommentButton.configure(symbol: "text.bubble", label: String(localized: "Add Selection with Comment"))
        addCommentButton.identifier = .init("diff-add-selection-comment")
        optionsButton.configure(symbol: "ellipsis", label: String(localized: "Diff Options"))
        modeControl.setEnabled(canEdit, forSegment: 1)
        modeControl.selectedSegment = canEdit && isEditing ? 1 : 0
        needsLayout = true
    }

    func setChangeNavigationEnabled(_ enabled: Bool) {
        previousChangeButton.isEnabled = enabled
        nextChangeButton.isEnabled = enabled
    }

    func setDraftAction(available: Bool, enabled: Bool) {
        if showsDraftAction != available {
            showsDraftAction = available
            needsLayout = true
        }
        addSelectionButton.isEnabled = enabled
        addCommentButton.isEnabled = enabled
    }

    override func layout() {
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        func width(_ title: String, hidden: Bool) -> CGFloat {
            hidden ? 0 : (title as NSString).size(withAttributes: [.font: font]).width + 32
        }
        let segments: [(NSSegmentedControl, [String], [String])] = [
            (modeControl, [String(localized: "Review"), String(localized: "Edit")], ["eye", "pencil"]),
            (layoutControl, [String(localized: "Unified"), String(localized: "Split")], ["rectangle", "rectangle.split.2x1"]),
        ]
        let fixedTrailingWidth: CGFloat = (showsLayout ? 96 : 0) + (showsDraftAction ? 64 : 0)
        let trailingWidth =
            segments.reduce(CGFloat(0)) { total, entry in
                let available = entry.0 === modeControl ? canEdit : showsLayout
                return total + (available ? entry.1.reduce(CGFloat(0)) { $0 + width($1, hidden: false) } + 8 : 0)
            } + fixedTrailingWidth
        let hunkFullWidth: CGFloat =
            showsHunkControls
            ? 170 + width(stageHunkTitle, hidden: stageHunkButton.isHidden)
                + width(unstageHunkTitle, hidden: unstageHunkButton.isHidden)
                + width(discardHunkTitle, hidden: discardHunkButton.isHidden)
            : 0
        let expandedWidth =
            width(reviewTitle, hidden: reviewButton.isHidden)
            + width(commentsTitle, hidden: commentsButton.isHidden)
            + (refreshButton.isHidden ? 0 : 32) + (pullRequestReviewButton.isHidden ? 0 : 32)
            + hunkFullWidth + trailingWidth + 36
        let compact = bounds.width < expandedWidth
        let review = compact ? "" : reviewTitle, comments = compact ? "" : commentsTitle
        if reviewButton.title != review { reviewButton.title = review }
        if commentsButton.title != comments { commentsButton.title = comments }
        let stageLabel = compact ? "" : stageHunkTitle
        let unstageLabel = compact ? "" : unstageHunkTitle
        let discardLabel = compact ? "" : discardHunkTitle
        if stageHunkButton.title != stageLabel { stageHunkButton.title = stageLabel }
        if unstageHunkButton.title != unstageLabel { unstageHunkButton.title = unstageLabel }
        if discardHunkButton.title != discardLabel { discardHunkButton.title = discardLabel }
        hunkPopUpMaxWidthConstraint?.constant = compact ? 140 : 190
        let compactHunkWidth: CGFloat =
            showsHunkControls
            ? 148 + (stageHunkButton.isHidden ? 0 : 32) + (unstageHunkButton.isHidden ? 0 : 32)
                + (discardHunkButton.isHidden ? 0 : 32)
            : 0
        let compactLeadingWidth: CGFloat =
            (reviewButton.isHidden ? 0 : 32) + (commentsButton.isHidden ? 0 : 32)
            + (refreshButton.isHidden ? 0 : 32) + (pullRequestReviewButton.isHidden ? 0 : 32)
            + compactHunkWidth
        let compactSegments = bounds.width < compactLeadingWidth + trailingWidth + 36
        for (control, titles, symbols) in segments {
            for index in titles.indices {
                let title = compactSegments ? "" : titles[index]
                if control.label(forSegment: index) != title { control.setLabel(title, forSegment: index) }
                control.setImage(
                    compactSegments ? NSImage(systemSymbolName: symbols[index], accessibilityDescription: titles[index]) : nil,
                    forSegment: index)
                control.setWidth(compactSegments ? 24 : 0, forSegment: index)
                control.setToolTip(titles[index], forSegment: index)
            }
        }
        let minimumWidth =
            compactLeadingWidth + (canEdit ? 68 : 0) + (showsLayout ? 68 : 0)
            + fixedTrailingWidth + 36
        let usesMenu = bounds.width < minimumWidth
        leadingControls.isHidden = usesMenu
        modeControl.isHidden = !canEdit || usesMenu
        layoutControl.isHidden = !showsLayout || usesMenu
        optionsButton.isHidden = !usesMenu
        addSelectionButton.isHidden = !showsDraftAction || usesMenu
        addCommentButton.isHidden = !showsDraftAction || usesMenu
        super.layout()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateAppearanceColors()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearanceColors()
        modeControl.needsDisplay = true
        layoutControl.needsDisplay = true
    }

    private func updateAppearanceColors() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.background.cgColor
            divider.layer?.backgroundColor = Theme.divider.cgColor
        }
    }

    @objc private func modeChanged() {
        onEditingChange?(modeControl.selectedSegment == 1)
    }

    @objc private func layoutChanged() {
        onDiffStyleChange?(layoutControl.selectedSegment == 1 ? .split : .unified)
    }

    @objc private func commentsClicked() { onComments?() }

    @objc private func hunkSelected() {
        let index = hunkPopUp.indexOfSelectedItem
        guard index >= 0 else { return }
        onSelectHunk?(index)
    }

    @objc private func stageHunkClicked() { onStageHunk?() }
    @objc private func unstageHunkClicked() { onUnstageHunk?() }
    @objc private func discardHunkClicked() { onDiscardHunk?() }

    private func showOptions() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func item(_ title: String, tag: Int, checked: Bool = false, enabled: Bool = true) {
            let item = NSMenuItem(title: title, action: #selector(optionSelected(_:)), keyEquivalent: "")
            item.target = self
            item.tag = tag
            item.state = checked ? .on : .off
            item.isEnabled = enabled
            menu.addItem(item)
        }
        if !reviewButton.isHidden {
            item(reviewTitle, tag: 0, checked: reviewButton.accessibilityValue() as? String == String(localized: "Reviewed"))
        }
        if !commentsButton.isHidden { item(commentsTitle, tag: 1) }
        if !refreshButton.isHidden { item(String(localized: "Refresh PR Comments"), tag: 2) }
        if !pullRequestReviewButton.isHidden {
            item(String(localized: "Review Pull Request…"), tag: 3, enabled: pullRequestReviewButton.isEnabled)
        }
        if showsHunkControls {
            if !menu.items.isEmpty { menu.addItem(.separator()) }
            let selectorItem = NSMenuItem(title: String(localized: "Select Hunk"), action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            for (index, title) in hunkItemTitles.enumerated() {
                let entry = NSMenuItem(title: title, action: #selector(optionSelected(_:)), keyEquivalent: "")
                entry.target = self
                entry.tag = 100 + index
                entry.state = index == selectedHunkIndex ? .on : .off
                entry.isEnabled = !isApplyingHunk
                submenu.addItem(entry)
            }
            selectorItem.submenu = submenu
            menu.addItem(selectorItem)
            if !isHunkStaged && canStageHunk {
                item(stageHunkTitle, tag: 9, enabled: !isApplyingHunk)
            }
            if isHunkStaged && canUnstageHunk {
                item(unstageHunkTitle, tag: 10, enabled: !isApplyingHunk)
            }
            if !isHunkStaged && canDiscardHunk {
                item(discardHunkTitle, tag: 11, enabled: !isApplyingHunk)
            }
        }
        if showsDraftAction {
            item(String(localized: "Add Selection to Agent Draft"), tag: 8, enabled: addSelectionButton.isEnabled)
            item(String(localized: "Add Selection with Comment"), tag: 12, enabled: addCommentButton.isEnabled)
        }
        if !menu.items.isEmpty && (canEdit || showsLayout) { menu.addItem(.separator()) }
        if canEdit {
            item(String(localized: "Review"), tag: 4, checked: modeControl.selectedSegment == 0)
            item(String(localized: "Edit"), tag: 5, checked: modeControl.selectedSegment == 1)
        }
        if showsLayout {
            item(String(localized: "Unified"), tag: 6, checked: layoutControl.selectedSegment == 0)
            item(String(localized: "Split"), tag: 7, checked: layoutControl.selectedSegment == 1)
        }
        menu.popUp(positioning: nil, at: .zero, in: optionsButton)
    }

    @objc private func optionSelected(_ item: NSMenuItem) {
        switch item.tag {
        case 0: reviewButton.performClick(nil)
        case 1: onComments?()
        case 2: onRefreshComments?()
        case 3: onPullRequestReview?()
        case 4, 5: onEditingChange?(item.tag == 5)
        case 6, 7: onDiffStyleChange?(item.tag == 7 ? .split : .unified)
        case 8: onAddSelection?()
        case 9: onStageHunk?()
        case 10: onUnstageHunk?()
        case 11: onDiscardHunk?()
        case 12: onAddSelectionWithComment?()
        case 100...: onSelectHunk?(item.tag - 100)
        default: break
        }
    }
}
