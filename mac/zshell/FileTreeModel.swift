//
//  FileTreeModel.swift
//  zshell
//

import AppKit
import Combine
import Darwin
import Foundation

/// Flattened, lazily-expanded view of a directory tree.
@MainActor
final class FileTreeModel: nonisolated ObservableObject {
    nonisolated struct Item: Identifiable, Equatable, Sendable {
        var id: String { path }
        let name: String
        let path: String
        let isDirectory: Bool
        let depth: Int
        /// True for the transient inline "new file/folder" input row, which
        /// has no backing file yet.
        var isDraft = false
    }

    /// A pending inline "new file/folder": an input row shown inside
    /// `parentDir` until the user names it (Enter) or cancels (Escape/blur).
    nonisolated struct Draft: Equatable, Sendable {
        let parentDir: String
        let isDirectory: Bool
    }

    @Published private(set) var rootPath = ""
    @Published private(set) var items: [Item] = []
    private(set) var contextRevision = 0
    /// Path of the row currently being renamed inline, if any.
    @Published private(set) var renamingPath: String?
    /// The pending new-file/folder input row, if any.
    @Published private(set) var draft: Draft?
    private var expanded: Set<String> = []
    private var localListings: [String: LocalListing] = [:]
    private var localRefreshTask: Task<Void, Never>?
    private var localRefreshPending = false
    private var localGeneration = 0
    private var localRevision = 0
    private var localInvalidatedDirectories: Set<String> = []

    deinit { localRefreshTask?.cancel(); capabilityTask?.cancel() }

    var rootName: String {
        (rootPath as NSString).lastPathComponent
    }

    func isExpanded(_ item: Item) -> Bool {
        expanded.contains(item.path)
    }

    func relativePath(for item: Item) -> String? {
        guard !item.isDraft, items.contains(item) else { return nil }
        return Self.relativePath(for: item.path, under: rootPath)
    }

    static func relativePath(for path: String, under rootPath: String) -> String? {
        guard !rootPath.isEmpty else { return nil }
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard path.hasPrefix(prefix) else { return nil }
        let relative = String(path.dropFirst(prefix.count))
        guard !relative.isEmpty,
            relative.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else { return nil }
        return relative
    }

    // MARK: - Remote projects

    /// Remote paths never pass through local filesystem operations.
    private var remoteEndpoint: SSHEndpoint?
    private var remoteAuthentication: SSHAuthentication = .agent
    private var remoteCredentialID: UUID?
    /// Entries per remote directory, keyed by absolute remote path. Built
    /// lazily like the local tree expands directories.
    private var remoteListings: [String: [SSHEndpoint.DirectoryEntry]] = [:]
    private var remoteLastAttempt: [String: TimeInterval] = [:]
    /// A forced retry survives waiting for a free connection; syncs coalesce
    /// into one pending entry per visible directory.
    private var remotePending: [String: Bool] = [:]
    /// Old generations keep their connection slots until they finish, so
    /// switching projects cannot pile up SSH processes.
    private var remoteInFlight: [String: Int] = [:]
    private var remoteErrors: [String: String] = [:]
    private static let remoteRefreshInterval: TimeInterval = 5
    private static let remoteConcurrencyLimit = 2
    private let remoteListing: (@Sendable (SSHEndpoint, String) throws -> [SSHEndpoint.DirectoryEntry])?
    private let remoteCapabilitiesProbe: @Sendable (RemoteFileSource) throws -> RemoteFileCapabilities
    private let remoteNow: () -> TimeInterval
    /// Invalidates in-flight listings after the endpoint or root changes.
    private var remoteGeneration = 0
    @Published private(set) var remoteError: String?
    @Published private(set) var isRemoteLoading = false
    @Published private(set) var remoteCapabilities: RemoteFileCapabilities?
    @Published private(set) var remoteWriteError: String?
    @Published private(set) var isRemoteChanging = false
    private var remoteWritesEnabled = false
    private var capabilityTask: Task<Void, Never>?
    private var capabilityLastAttempt: TimeInterval?
    private var lastRemoteTrash: RemoteTrashEntry?

    init(
        remoteListing: (@Sendable (SSHEndpoint, String) throws -> [SSHEndpoint.DirectoryEntry])? = nil,
        remoteNow: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        remoteCapabilitiesProbe: @escaping @Sendable (RemoteFileSource) throws -> RemoteFileCapabilities = {
            try RemoteFileService().capabilities(source: $0)
        }
    ) {
        self.remoteListing = remoteListing
        self.remoteNow = remoteNow
        self.remoteCapabilitiesProbe = remoteCapabilitiesProbe
    }

    var isRemote: Bool { remoteEndpoint != nil }

    /// Panel header subtitle. Remote paths carry the endpoint so the header
    /// states which host the tree shows.
    var rootSubtitle: String {
        guard let endpoint = remoteEndpoint else { return rootPath }
        return endpoint.destination + ":" + rootPath
    }

    func configureRemote(_ endpoint: SSHEndpoint?, authentication: SSHAuthentication = .agent, credentialID: UUID? = nil) {
        guard endpoint != remoteEndpoint || authentication != remoteAuthentication || credentialID != remoteCredentialID else { return }
        contextRevision &+= 1
        invalidateLocalRefresh()
        remoteEndpoint = endpoint
        remoteAuthentication = authentication
        remoteCredentialID = credentialID
        invalidateRemoteWrites()
        remoteGeneration &+= 1
        remoteListings = [:]
        remoteLastAttempt = [:]
        remotePending = [:]
        remoteErrors = [:]
        remoteError = nil
        isRemoteLoading = false
        expanded = []
        renamingPath = nil
        draft = nil
        items = []
    }

    private var remoteSource: RemoteFileSource? {
        remoteEndpoint.map {
            RemoteFileSource(
                endpoint: $0, root: rootPath,
                authentication: remoteAuthentication, credentialID: remoteCredentialID)
        }
    }

    func refreshRemoteWriteCapabilities(enabled: Bool) {
        if remoteWritesEnabled != enabled {
            remoteWritesEnabled = enabled
            capabilityTask?.cancel()
            capabilityTask = nil
            remoteCapabilities = nil
            remoteWriteError = nil
            capabilityLastAttempt = nil
            if !enabled { cancelDraft(); cancelRename() }
        }
        guard enabled, let source = remoteSource, !source.root.isEmpty,
            remoteCapabilities == nil, capabilityTask == nil
        else { return }
        if let last = capabilityLastAttempt, remoteNow() - last < Self.remoteRefreshInterval { return }
        capabilityLastAttempt = remoteNow()
        let generation = remoteGeneration
        let probe = remoteCapabilitiesProbe
        capabilityTask = Task { [weak self] in
            let task = Task.detached(priority: .utility) {
                Result { try probe(source) }
            }
            let result = await withTaskCancellationHandler {
                await task.value
            } onCancel: {
                task.cancel()
            }
            guard let self, !Task.isCancelled, generation == self.remoteGeneration else { return }
            switch result {
            case .success(let capabilities):
                self.remoteCapabilities = capabilities
                self.remoteWriteError = nil
            case .failure(let error):
                self.remoteWriteError = error.localizedDescription
            }
            self.capabilityTask = nil
        }
    }

    private func invalidateRemoteWrites() {
        capabilityTask?.cancel()
        capabilityTask = nil
        remoteCapabilities = nil
        remoteWriteError = nil
        capabilityLastAttempt = nil
        lastRemoteTrash = nil
        isRemoteChanging = false
    }

    var canCreateRemote: Bool { remoteWritesEnabled && !isRemoteChanging && remoteCapabilities?.create == true }
    var canRenameRemote: Bool { remoteWritesEnabled && !isRemoteChanging && remoteCapabilities?.rename == true }
    var canTrashRemote: Bool { remoteWritesEnabled && !isRemoteChanging && remoteCapabilities?.trash == true }
    var canRestoreRemote: Bool { canTrashRemote && lastRemoteTrash != nil }

    private func remoteChange<Value: Sendable>(_ operation: @escaping @Sendable (RemoteFileSource) throws -> Value) async -> Value? {
        guard remoteWritesEnabled, !isRemoteChanging, let source = remoteSource else { return nil }
        let generation = remoteGeneration
        isRemoteChanging = true
        defer {
            if generation == remoteGeneration {
                isRemoteChanging = false
                remoteLastAttempt = [:]
                refreshRemoteListings(force: true)
            }
        }
        do {
            let value = try await Task.detached(priority: .userInitiated) { try operation(source) }.value
            guard generation == remoteGeneration else { return nil }
            return value
        } catch {
            guard generation == remoteGeneration else { return nil }
            presentError(String(localized: "The remote file operation could not be completed."), error.localizedDescription)
            return nil
        }
    }

    func commitRemoteDraft(name: String) async -> String? {
        guard canCreateRemote, let draft else { return nil }
        self.draft = nil
        rebuild()
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let path = await remoteChange {
            try RemoteFileService().create(source: $0, directory: draft.parentDir, name: name, isDirectory: draft.isDirectory)
        }
        return draft.isDirectory ? nil : path
    }

    func renameRemote(_ item: Item, to name: String) async -> String? {
        guard canRenameRemote, !item.isDraft, items.contains(where: { $0.path == item.path }) else { return nil }
        renamingPath = nil
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != item.name else { return nil }
        let path = await remoteChange { try RemoteFileService().rename(source: $0, path: item.path, name: name) }
        if let path { remapExpanded(from: item.path, to: path) }
        return path
    }

    func trashRemote(_ item: Item) async {
        guard canTrashRemote, !item.isDraft, items.contains(where: { $0.path == item.path }) else { return }
        if let entry = await remoteChange({ try RemoteFileService().trash(source: $0, path: item.path) }) {
            lastRemoteTrash = entry
            expanded.remove(item.path)
        }
    }

    func restoreRemoteTrash() async {
        guard canRestoreRemote, let entry = lastRemoteTrash else { return }
        if await remoteChange({ try RemoteFileService().restore(source: $0, entry: entry) }) != nil { lastRemoteTrash = nil }
    }

    /// Retries the root and failed visible directories without waiting for
    /// the next throttled refresh.
    func retryRemoteRoot() {
        capabilityTask?.cancel()
        capabilityTask = nil
        remoteCapabilities = nil
        remoteWriteError = nil
        capabilityLastAttempt = nil
        refreshRemoteListings(force: true)
    }

    private var visibleRemoteDirectories: Set<String> {
        guard remoteEndpoint != nil, !rootPath.isEmpty else { return [] }
        var directories: Set<String> = [rootPath]
        for item in items where item.isDirectory && item.depth < 31 && expanded.contains(item.path) {
            directories.insert(item.path)
        }
        return directories
    }

    private func refreshRemoteListings(force: Bool = false) {
        let now = remoteNow()
        for directory in visibleRemoteDirectories {
            guard remoteInFlight[directory] != remoteGeneration || remoteLastAttempt[directory] == nil else { continue }
            let forced = force && (directory == rootPath || remoteErrors[directory] != nil)
            if let last = remoteLastAttempt[directory], !forced, now - last < Self.remoteRefreshInterval {
                continue
            }
            remotePending[directory] = (remotePending[directory] ?? false) || forced
            if forced { remoteErrors.removeValue(forKey: directory) }
        }
        startRemoteListings()
    }

    private func startRemoteListings() {
        let visible = visibleRemoteDirectories
        remotePending = remotePending.filter { visible.contains($0.key) }
        remoteErrors = remoteErrors.filter { visible.contains($0.key) }
        if let endpoint = remoteEndpoint {
            while remoteInFlight.count < Self.remoteConcurrencyLimit {
                let directory = remotePending.keys.filter { remoteInFlight[$0] == nil }.min { a, b in
                    if remotePending[a] != remotePending[b] { return remotePending[a] == true }
                    let first = remoteLastAttempt[a] ?? -.infinity
                    let second = remoteLastAttempt[b] ?? -.infinity
                    if first != second { return first < second }
                    if (a == rootPath) != (b == rootPath) { return a == rootPath }
                    return a < b
                }
                guard let directory else { break }
                remotePending.removeValue(forKey: directory)
                remoteLastAttempt[directory] = remoteNow()
                let generation = remoteGeneration
                remoteInFlight[directory] = generation
                let remoteListing = remoteListing
                let authentication = remoteAuthentication
                let credentialID = remoteCredentialID
                Task.detached(priority: .userInitiated) { [weak self] in
                    let listing = Result {
                        if let remoteListing { return try remoteListing(endpoint, directory) }
                        return try OpenSSHTransport().listDirectory(
                            endpoint: endpoint, directory: directory,
                            authentication: authentication, credentialID: credentialID)
                    }
                    await MainActor.run { [weak self] in
                        self?.finishRemoteListing(directory, listing, generation: generation)
                    }
                }
            }
        }
        let loading =
            !remotePending.isEmpty
            || remoteInFlight.contains {
                $0.value == remoteGeneration && visible.contains($0.key)
            }
        if isRemoteLoading != loading { isRemoteLoading = loading }
        let error = remoteErrors[rootPath] ?? remoteErrors.keys.sorted().first.flatMap { remoteErrors[$0] }
        if remoteError != error { remoteError = error }
    }

    private func finishRemoteListing(
        _ directory: String,
        _ result: Result<[SSHEndpoint.DirectoryEntry], Error>,
        generation: Int
    ) {
        guard remoteInFlight[directory] == generation else { return }
        remoteInFlight.removeValue(forKey: directory)
        guard generation == remoteGeneration, remoteLastAttempt[directory] != nil,
            visibleRemoteDirectories.contains(directory)
        else {
            startRemoteListings()
            return
        }
        switch result {
        case .success(let entries):
            remoteErrors.removeValue(forKey: directory)
            invalidateRemovedRemoteDirectories(in: directory, entries: entries)
            remoteListings[directory] = entries.sorted { a, b in
                if a.isDirectory != b.isDirectory { return a.isDirectory }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
        case .failure(let error):
            remoteErrors[directory] = error.localizedDescription
        }
        rebuild()
        startRemoteListings()
    }

    private func invalidateRemovedRemoteDirectories(in directory: String, entries: [SSHEndpoint.DirectoryEntry]) {
        let previous = Set((remoteListings[directory] ?? []).filter(\.isDirectory).map(\.name))
        let removed = previous.subtracting(entries.filter(\.isDirectory).map(\.name))
        guard !removed.isEmpty else { return }
        let prefix = directory.hasSuffix("/") ? directory : directory + "/"
        func keep(_ path: String) -> Bool {
            guard path.hasPrefix(prefix),
                let child = path.dropFirst(prefix.count).split(separator: "/").first
            else { return true }
            return !removed.contains(String(child))
        }
        remoteListings = remoteListings.filter { keep($0.key) }
        // Clearing the attempt also rejects a removed directory's in-flight
        // result if a replacement appears at the same path before it finishes.
        remoteLastAttempt = remoteLastAttempt.filter { keep($0.key) }
        remotePending = remotePending.filter { keep($0.key) }
        remoteErrors = remoteErrors.filter { keep($0.key) }
    }

    /// Points the tree at `root` (collapsing everything if it moved) and
    /// re-reads visible directories. Cheap when nothing changed. Remote
    /// trees fetch their listings over SSH instead.
    func sync(root: String) {
        if root != rootPath {
            contextRevision &+= 1
            invalidateLocalRefresh()
            rootPath = root
            expanded = []
            // Any in-progress inline edit belonged to the old tree.
            renamingPath = nil
            draft = nil
            if !items.isEmpty { items = [] }
            if remoteEndpoint != nil {
                invalidateRemoteWrites()
                remoteGeneration &+= 1
                remoteListings = [:]
                remoteLastAttempt = [:]
                remotePending = [:]
                remoteErrors = [:]
                remoteError = nil
                isRemoteLoading = false
            }
        }
        guard remoteEndpoint == nil else {
            guard !rootPath.isEmpty else {
                items = []
                return
            }
            rebuild()
            refreshRemoteListings()
            return
        }
        refreshLocal()
    }

    func toggle(_ item: Item) {
        guard item.isDirectory else { return }
        if !expanded.insert(item.path).inserted {
            expanded.remove(item.path)
        }
        rebuild()
        if remoteEndpoint != nil {
            if expanded.contains(item.path) {
                refreshRemoteListings()
            } else {
                startRemoteListings()
            }
        }
    }

    func didImportFiles(in directory: String) {
        guard !isRemote else { return }
        expanded.insert(directory)
        localInvalidatedDirectories.insert(directory)
        rebuild()
    }

    /// Moves `item` to the Trash, then rebuilds so it drops out of the tree.
    func moveToTrash(_ item: Item) {
        guard !isRemote, !item.isDraft, items.contains(where: { $0.path == item.path }) else { return }
        do {
            try FileManager.default.trashItem(
                at: URL(fileURLWithPath: item.path), resultingItemURL: nil
            )
            expanded.remove(item.path)
            localInvalidatedDirectories.insert((item.path as NSString).deletingLastPathComponent)
        } catch {
            presentError(
                String(
                    localized: "Couldn’t move “\(item.name)” to the Trash.",
                    comment: "File operation error. The placeholder is a file or folder name."
                ),
                error.localizedDescription
            )
        }
        rebuild()
    }

    // MARK: - Rename

    func beginRename(_ item: Item) {
        guard (!isRemote || canRenameRemote), !item.isDraft, items.contains(where: { $0.path == item.path }) else { return }
        renamingPath = item.path
    }

    func cancelRename() {
        renamingPath = nil
    }

    /// Renames `item` in place. No-ops on an empty or unchanged name; shows an
    /// alert if the name collides or the filesystem move fails. Returns the new
    /// absolute path when the file actually moved, so callers can follow it
    /// (e.g. re-point open tabs).
    @discardableResult
    func rename(_ item: Item, to newName: String) -> String? {
        guard !isRemote, !item.isDraft, items.contains(where: { $0.path == item.path }) else { return nil }
        renamingPath = nil
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != item.name else { return nil }
        guard !trimmed.contains("/"), trimmed != ".", trimmed != ".." else {
            presentError(
                String(localized: "Couldn’t rename to “\(trimmed)”."),
                String(localized: "A name can’t contain “/” or be “.” or “..”.")
            )
            return nil
        }
        let dir = (item.path as NSString).deletingLastPathComponent
        let dest = (dir as NSString).appendingPathComponent(trimmed)
        let fm = FileManager.default
        // A case-only rename ("foo"→"Foo") maps to the same file on a
        // case-insensitive volume, so don't treat that as a collision.
        let caseOnlyChange = trimmed.lowercased() == item.name.lowercased()
        guard caseOnlyChange || !fm.fileExists(atPath: dest) else {
            presentError(
                String(localized: "Couldn’t rename to “\(trimmed)”."),
                String(localized: "An item named “\(trimmed)” already exists here.")
            )
            return nil
        }
        do {
            try fm.moveItem(atPath: item.path, toPath: dest)
            remapExpanded(from: item.path, to: dest)
            localInvalidatedDirectories.insert(dir)
        } catch {
            presentError(String(localized: "Couldn’t rename to “\(trimmed)”."), error.localizedDescription)
            return nil
        }
        rebuild()
        return dest
    }

    /// Keeps expansion state after a directory rename by rewriting the old
    /// path prefix (for the folder itself and any expanded descendants).
    private func remapExpanded(from oldPath: String, to newPath: String) {
        guard expanded.contains(where: { $0 == oldPath || $0.hasPrefix(oldPath + "/") })
        else { return }
        expanded = Set(
            expanded.map { path in
                if path == oldPath { return newPath }
                if path.hasPrefix(oldPath + "/") {
                    return newPath + String(path.dropFirst(oldPath.count))
                }
                return path
            })
    }

    // MARK: - Create (inline draft)

    /// Opens an inline input row for a new file inside `directory`.
    func beginNewFile(in directory: String) {
        startDraft(in: directory, isDirectory: false)
    }

    /// Opens an inline input row for a new folder inside `directory`.
    func beginNewFolder(in directory: String) {
        startDraft(in: directory, isDirectory: true)
    }

    private func startDraft(in directory: String, isDirectory: Bool) {
        guard (!isRemote || canCreateRemote), !rootPath.isEmpty,
            directory == rootPath || items.contains(where: { $0.path == directory && $0.isDirectory })
        else { return }
        renamingPath = nil
        draft = Draft(parentDir: directory, isDirectory: isDirectory)
        // Reveal the folder's contents so the input row is visible.
        expanded.insert(directory)
        if remoteEndpoint == nil { showDraftRow() }
        rebuild()
    }

    func cancelDraft() {
        guard draft != nil else { return }
        draft = nil
        if remoteEndpoint == nil { removeDraftRow() }
        rebuild()
    }

    /// Commits the pending draft, creating the file or folder. An empty name
    /// cancels (matching VS Code). Returns the new file's path — for files
    /// only — so the caller can open it.
    @discardableResult
    func commitDraft(name: String) -> String? {
        guard !isRemote, let draft else { return nil }
        self.draft = nil
        if remoteEndpoint == nil { removeDraftRow() }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { rebuild(); return nil }
        guard !trimmed.contains("/"), trimmed != ".", trimmed != ".." else {
            presentError(
                String(localized: "Couldn’t create “\(trimmed)”."),
                String(localized: "A name can’t contain “/” or be “.” or “..”.")
            )
            rebuild()
            return nil
        }
        let dest = (draft.parentDir as NSString).appendingPathComponent(trimmed)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: dest) else {
            presentError(
                String(localized: "Couldn’t create “\(trimmed)”."),
                String(localized: "An item named “\(trimmed)” already exists here.")
            )
            rebuild()
            return nil
        }
        var createdFile: String?
        if draft.isDirectory {
            do {
                try fm.createDirectory(atPath: dest, withIntermediateDirectories: false)
            } catch {
                presentError(String(localized: "Couldn’t create the folder."), error.localizedDescription)
            }
        } else {
            // The existence check misses dangling symlinks and can race with other writers.
            let descriptor = Darwin.open(dest, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
            if descriptor >= 0 {
                Darwin.close(descriptor)
                createdFile = dest
            } else if errno == EEXIST {
                presentError(
                    String(localized: "Couldn’t create “\(trimmed)”."),
                    String(localized: "An item named “\(trimmed)” already exists here.")
                )
            } else {
                presentError(
                    String(localized: "Couldn’t create the file."),
                    String(localized: "It could not be written to disk.")
                )
            }
        }
        localInvalidatedDirectories.insert(draft.parentDir)
        rebuild()
        return createdFile
    }

    private func presentError(_ messageText: String, _ informativeText: String) {
        let alert = NSAlert()
        alert.messageText = messageText
        alert.informativeText = informativeText
        alert.alertStyle = .warning
        guard let window = AppWindowPresentation.hostWindow() else { return }
        alert.beginSheetModal(for: window)
    }

    private func rebuild() {
        guard !rootPath.isEmpty else { return }
        guard remoteEndpoint != nil else {
            localRevision &+= 1
            localRefreshTask?.cancel()
            refreshLocal()
            return
        }
        var out: [Item] = []
        appendRemoteChildren(of: rootPath, depth: 0, into: &out)
        if out != items {
            items = out
        }
        if draft != nil { showDraftRow() }
    }

    /// Builds the visible rows from cached remote listings. A directory
    /// without a listing yet renders as an empty, expandable row; its
    /// contents arrive when its listing completes.
    private func appendRemoteChildren(of dir: String, depth: Int, into out: inout [Item]) {
        // Guard against runaway recursion through symlink cycles.
        guard depth < 32 else { return }
        guard let listing = remoteListings[dir] else { return }
        for entry in listing {
            let path = (dir as NSString).appendingPathComponent(entry.name)
            let item = Item(
                name: entry.name, path: path,
                isDirectory: entry.isDirectory, depth: depth
            )
            out.append(item)
            if item.isDirectory, expanded.contains(item.path) {
                appendRemoteChildren(of: item.path, depth: depth + 1, into: &out)
            }
        }
    }

    private func showDraftRow() {
        removeDraftRow()
        guard let draft else { return }
        let index: Int
        let depth: Int
        if draft.parentDir == rootPath {
            index = 0
            depth = 0
        } else if let parent = items.firstIndex(where: { $0.path == draft.parentDir }) {
            index = parent + 1
            depth = items[parent].depth + 1
        } else {
            return
        }
        items.insert(
            Item(
                name: "", path: draft.parentDir + "/\u{1}draft",
                isDirectory: draft.isDirectory, depth: depth, isDraft: true), at: index)
    }

    private func removeDraftRow() {
        if let index = items.firstIndex(where: \.isDraft) { items.remove(at: index) }
    }

    // MARK: - Local background refresh

    private func invalidateLocalRefresh() {
        localGeneration &+= 1
        localRefreshTask?.cancel()
        localRefreshPending = false
        localListings = [:]
        localInvalidatedDirectories = []
    }

    private func refreshLocal() {
        guard remoteEndpoint == nil, !rootPath.isEmpty else { return }
        guard localRefreshTask == nil else {
            localRefreshPending = true
            return
        }
        localRefreshPending = false
        let root = rootPath
        let generation = localGeneration
        let revision = localRevision
        let expanded = expanded
        let draft = draft
        let listings = localListings
        let invalidated = localInvalidatedDirectories
        let previousItems = items
        localRefreshTask = Task.detached(priority: .utility) { [weak self] in
            let result = Self.buildLocalTree(
                root: root, expanded: expanded, draft: draft,
                listings: listings, invalidated: invalidated,
                previousItems: previousItems)
            await MainActor.run { [weak self] in
                self?.finishLocalRefresh(result, root: root, generation: generation, revision: revision)
            }
        }
    }

    private func finishLocalRefresh(_ result: LocalTreeResult, root: String, generation: Int, revision: Int) {
        localRefreshTask = nil
        if generation == localGeneration, root == rootPath, remoteEndpoint == nil {
            localListings = result.listings
            if revision == localRevision, result.isComplete {
                localInvalidatedDirectories = []
                if let rows = result.items { items = rows }
            }
        }
        if localRefreshPending {
            localRefreshPending = false
            refreshLocal()
        }
    }

    private nonisolated struct LocalEntry: Sendable {
        let name: String
        let path: String
        var isDirectory: Bool
        let needsTypeCheck: Bool
    }

    private nonisolated struct DirectoryStamp: Equatable, Sendable {
        let device: dev_t
        let inode: ino_t
        let modifiedSeconds: time_t
        let modifiedNanoseconds: Int
        let changedSeconds: time_t
        let changedNanoseconds: Int

        init?(_ path: String) {
            var metadata = stat()
            guard stat(path, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR else { return nil }
            device = metadata.st_dev
            inode = metadata.st_ino
            modifiedSeconds = metadata.st_mtimespec.tv_sec
            modifiedNanoseconds = metadata.st_mtimespec.tv_nsec
            changedSeconds = metadata.st_ctimespec.tv_sec
            changedNanoseconds = metadata.st_ctimespec.tv_nsec
        }
    }

    private nonisolated struct LocalListing: Sendable {
        let stamp: DirectoryStamp?
        let children: [LocalEntry]
    }

    private nonisolated struct LocalTreeResult: Sendable {
        let listings: [String: LocalListing]
        let items: [Item]?
        let isComplete: Bool
    }

    private nonisolated static func buildLocalTree(
        root: String, expanded: Set<String>, draft: Draft?, listings: [String: LocalListing],
        invalidated: Set<String>, previousItems: [Item]
    ) -> LocalTreeResult {
        var nextListings: [String: LocalListing] = [:]
        var rows: [Item] = []
        let complete =
            appendLocalChildren(
                of: root, depth: 0, expanded: expanded, draft: draft,
                listings: listings, invalidated: invalidated,
                nextListings: &nextListings, into: &rows)
            && !Task.isCancelled
        return LocalTreeResult(
            listings: nextListings,
            items: complete && rows != previousItems ? rows : nil, isComplete: complete)
    }

    private nonisolated static func appendLocalChildren(
        of dir: String, depth: Int, expanded: Set<String>, draft: Draft?,
        listings: [String: LocalListing], invalidated: Set<String>,
        nextListings: inout [String: LocalListing], into out: inout [Item]
    ) -> Bool {
        // Guard against runaway recursion through symlink cycles.
        guard depth < 32 else { return true }
        guard !Task.isCancelled else { return false }
        // Show the inline new-file/folder input at the top of its folder.
        if let draft, draft.parentDir == dir {
            out.append(
                Item(
                    name: "", path: dir + "/\u{1}draft",
                    isDirectory: draft.isDirectory, depth: depth, isDraft: true
                )
            )
        }
        guard let listing = readLocalListing(dir, cached: invalidated.contains(dir) ? nil : listings[dir])
        else { return false }
        nextListings[dir] = listing
        for entry in listing.children {
            guard !Task.isCancelled else { return false }
            let child = Item(name: entry.name, path: entry.path, isDirectory: entry.isDirectory, depth: depth)
            out.append(child)
            if child.isDirectory, expanded.contains(child.path) {
                guard
                    appendLocalChildren(
                        of: child.path, depth: depth + 1, expanded: expanded, draft: draft,
                        listings: listings, invalidated: invalidated,
                        nextListings: &nextListings, into: &out)
                else { return false }
            }
        }
        return true
    }

    private nonisolated static func readLocalListing(_ dir: String, cached: LocalListing?) -> LocalListing? {
        guard !Task.isCancelled else { return nil }
        guard let stamp = DirectoryStamp(dir) else { return LocalListing(stamp: nil, children: []) }
        let fm = FileManager.default
        if let cached, cached.stamp == stamp {
            var children = cached.children
            var changed = false
            // A symlink's target can change type without changing its parent directory.
            for index in children.indices where children[index].needsTypeCheck {
                guard !Task.isCancelled else { return nil }
                var isDirectory: ObjCBool = false
                fm.fileExists(atPath: children[index].path, isDirectory: &isDirectory)
                if children[index].isDirectory != isDirectory.boolValue {
                    children[index].isDirectory = isDirectory.boolValue
                    changed = true
                }
            }
            if changed { sortLocalEntries(&children) }
            return LocalListing(stamp: DirectoryStamp(dir) == stamp ? stamp : nil, children: children)
        }
        guard let directory = opendir(dir) else { return LocalListing(stamp: nil, children: []) }
        defer { closedir(directory) }
        var children: [LocalEntry] = []
        while true {
            guard !Task.isCancelled else { return nil }
            errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { return LocalListing(stamp: nil, children: []) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                    fm.string(withFileSystemRepresentation: $0, length: Int(entry.pointee.d_namlen))
                }
            }
            guard name != ".", name != "..", name != ".git",
                !(name.hasPrefix(".zshell-import-") && UUID(uuidString: String(name.dropFirst(15))) != nil)
            else { continue }
            let path = (dir as NSString).appendingPathComponent(name)
            let type = Int32(entry.pointee.d_type)
            var isDirectory = type == DT_DIR
            if type == DT_LNK || type == DT_UNKNOWN {
                var isDir: ObjCBool = false
                fm.fileExists(atPath: path, isDirectory: &isDir)
                isDirectory = isDir.boolValue
            }
            children.append(
                LocalEntry(
                    name: name, path: path, isDirectory: isDirectory,
                    needsTypeCheck: type == DT_LNK || type == DT_UNKNOWN))
        }
        guard !Task.isCancelled else { return nil }
        sortLocalEntries(&children)
        // Never reuse a listing if the directory changed while it was being scanned.
        return LocalListing(stamp: DirectoryStamp(dir) == stamp ? stamp : nil, children: children)
    }

    private nonisolated static func sortLocalEntries(_ entries: inout [LocalEntry]) {
        entries.sort { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}
