//
//  RightSidebarView.swift
//  zshell
//

import AppKit
import SwiftUI

/// Right sidebar: hidden by default, toggled from the terminal's corner
/// button or ⇧⌘B. Files/Git switch via tabs along its top, otty-style.
struct RightSidebarView: View {
    @ObservedObject var manager: TerminalManager
    @ObservedObject var git: GitStatusModel
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var themeChanges = Theme.changes
    private var fileTree: FileTreeModel { manager.fileTree }
    @StateObject private var info = SessionInfoModel()
    @State private var applicationIsActive = NSApp.isActive
    /// Which rule produced the current panel root; drives the Files badge.
    @State private var rootSource = Project.PanelRootSource.shell
    @AppStorage("rightSidebarWidth") private var width: Double = 240

    private var sidebarWidthRange: ClosedRange<Double> {
        (180 * settings.interfaceScale) ... (500 * settings.interfaceScale)
    }

    private var defaultSidebarWidth: Double {
        240 * settings.interfaceScale
    }

    private var pollsSelectedPanel: Bool {
        manager.isPanelVisible
            && applicationIsActive
            && manager.panelTab != .git
    }

    /// Whether the selected project lives on a remote host; panels use it to
    /// hide repository-mutation and local-disk affordances.
    private var isProjectRemote: Bool {
        manager.selectedProject?.isRemote == true
    }

    /// Every terminal in the selected project can change the same repository.
    /// Watching only these counters avoids reacting to prompt/input lifecycle
    /// updates while still catching commands completed in an unfocused pane.
    private var commandCompletionSequences: [UUID: UInt64] {
        Dictionary(
            uniqueKeysWithValues:
                manager.selectedProject?.sessions.map {
                    ($0.id, $0.commandLifecycle.completionSequence)
                } ?? []
        )
    }

    /// Path of the file in the focused pane, so the tree can highlight it.
    /// Reactive: focus/selection is published up through the project to `manager`.
    private var openFilePath: String? {
        if case .file(let file)? = manager.selectedProject?.focusedContent {
            return file.path
        }
        return nil
    }

    private func updatePanel(_ host: RightPanelContainer) {
        let scale = CGFloat(settings.sidebarFontSize / AppSettings.defaultSidebarFontSize * settings.interfaceScale)
        host.updateTabs(manager: manager, scale: scale)
        switch manager.panelTab {
        case .files:
            let files: AppKitFileTreePanel = host.show {
                let panel = AppKitFileTreePanel()
                panel.configure(manager: manager, git: git)
                return panel
            }
            files.update(
                rootBadge: rootBadge, currentFilePath: openFilePath, fontScale: scale,
                openSearchResult: { openSearchResult($0) })
        case .info:
            host.show { SessionInfoPanelView() }.configure(
                model: info, session: manager.selectedSession, remoteProject: isProjectRemote ? manager.selectedProject : nil,
                editor: settings.externalEditor, showsVimHints: settings.vimCommandHints, fontScale: scale)
        case .git:
            configureGit(host.show { GitPanelNSView() }, scale: scale)
        }
    }

    private func configureGit(_ panel: GitPanelNSView, scale: CGFloat) {
        panel.configure(
            model: git, session: manager.selectedSession, isRemote: isProjectRemote, fontScale: scale,
            openFile: { manager.openFile($0) },
            openToSide: { manager.openFileToSide($0) },
            openDiff: { entry, staged in
                manager.openDiff(
                    repoRoot: git.repoRoot,
                    path: entry.path,
                    staged: staged,
                    untracked: entry.isUntracked,
                    origPath: entry.origPath
                )
            },
            openCommitDiff: { commit, file in
                manager.openCommitDiff(
                    repoRoot: git.repoRoot,
                    path: file.path,
                    commitHash: commit.hash,
                    parentHash: commit.parentHash,
                    status: file.status,
                    origPath: file.originalPath
                )
            },
            openStashDiff: { stash, file in
                manager.openStashDiff(
                    repoRoot: git.repoRoot,
                    path: file.path,
                    stashOID: stash.oid,
                    stashReference: stash.reference,
                    parentOID: stash.parentOID,
                    status: file.status,
                    untracked: file.isUntracked,
                    origPath: file.originalPath
                )
            },
            openWorktree: { manager.openWorktreeSession(at: $0) }
        )
    }

    var body: some View {
        HStack(spacing: 0) {
            if manager.isPanelVisible {
                RightSidebarDivider(backgroundColor: Theme.sidebar, dividerColor: Theme.divider)
                    .frame(width: 1)

                RightPanelContent(update: updatePanel)
                    .frame(width: width)
            }
        }
        .overlay(alignment: .leading) {
            if manager.isPanelVisible {
                SidebarResizeHandle(
                    edge: .leading,
                    width: $width,
                    range: sidebarWidthRange,
                    defaultWidth: defaultSidebarWidth,
                    fontSize: settings.sidebarFontSize
                )
            }
        }
        .onAppear { syncModels() }
        // Files and process information remain live while visible. Git is
        // event-driven: terminal/Git command completion and app activation
        // refresh it without a repeating main-run-loop source.
        .task(id: pollsSelectedPanel) {
            guard pollsSelectedPanel else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(2))
                } catch {
                    return
                }
                syncModels()
            }
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSApplication.didBecomeActiveNotification
            )
        ) { _ in
            applicationIsActive = true
            syncModels()
        }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSApplication.didResignActiveNotification
            )
        ) { _ in
            applicationIsActive = false
        }
        .onChange(of: commandCompletionSequences) {
            syncModels()
        }
        .onChange(of: manager.isPanelVisible) { syncModels() }
        .onChange(of: manager.panelTab) { syncModels() }
        .onChange(of: manager.selectedSession?.id) { syncModels() }
        // A `cd` in the terminal publishes the new cwd immediately (OSC 7 →
        // session.workingDirectory); resync at once so automatically rooted
        // panels follow the terminal without waiting for another event.
        .onChange(of: manager.selectedSession?.workingDirectory) { syncModels() }
        // Same for pinning/unpinning the project directory.
        .onChange(of: manager.selectedProject?.customDirectory) { syncModels() }
    }

    private func syncModels() {
        guard manager.isPanelVisible else {
            if manager.fileTree.rootPath.isEmpty == false { manager.syncFileTree() }
            return
        }
        guard let project = manager.selectedProject,
            let session = project.selectedSession
        else {
            fileTree.configureRemote(nil)
            fileTree.sync(root: "")
            // An empty project has no shell to describe; drop whatever the
            // previous selection left behind, so a remote host's PIDs never
            // show up as signalable local rows.
            info.sync(
                root: "", projectRoot: "", projectRootSource: .shell,
                shellName: "", shellPid: nil)
            return
        }
        guard !project.isRemote else {
            // Remote projects: the file tree runs `ls` over SSH against the
            // declared endpoint, rooted at the project's remote directory.
            // Git is driven solely by ContentView.syncGit, which already
            // configured the endpoint and remote root — syncing git here
            // with a local root would clobber that.
            if case .remote(let source) = project.fileSource {
                fileTree.configureRemote(
                    source.endpoint,
                    authentication: source.authentication,
                    credentialID: source.credentialID
                )
            } else {
                fileTree.configureRemote(nil)
            }
            fileTree.sync(root: project.remoteEndpoint == nil ? "" : project.remoteDirectory ?? "~")
            // A shared session's processes live on its host; a plain SSH
            // terminal only runs the local ssh client, so it has none to list.
            let remote = session.remoteConnection.map {
                SessionInfoModel.RemoteSource(host: $0.host, directory: $0.projectDirectory, sessionID: $0.sessionID)
            }
            info.sync(
                root: "", projectRoot: "",
                projectRootSource: .shell,
                shellName: "", shellPid: nil,
                remote: manager.panelTab == .info ? remote : nil
            )
            return
        }
        fileTree.configureRemote(nil)
        let cwd = session.currentDirectoryPath
        // Files and Git anchor to the project directory — pinned when the
        // user set one, else the repository the session is working in — so
        // they don't re-root as the terminal cds around a repo; Info
        // describes the shell itself, showing its live cwd next to that root.
        // An agent that moves to its own worktree changes only its own
        // process directory, so the foreground job's cwd is passed in too.
        let (root, source) = project.panelRoot(
            followingSessionAt: cwd, foregroundAt: session.foregroundDirectoryPath
        )
        if rootSource != source { rootSource = source }
        // The content search anchors to the same panel root as the tree; a
        // root change cancels a running grep and drops results that belong
        // to the old root.
        manager.fileContentSearch.sync(root: root)
        switch manager.panelTab {
        case .files:
            fileTree.sync(root: root)
        case .git:
            break
        case .info:
            info.sync(
                root: cwd, projectRoot: root, projectRootSource: source,
                shellName: session.shellName, shellPid: session.shellPid
            )
        }
    }

    /// Text badge for the Files header while the panels follow the foreground
    /// job instead of the shell — the agent's worktree in the common case, a
    /// plain "job" when it moved somewhere that isn't a linked worktree.
    /// The label and its spoken description travel together so neither is
    /// assembled from translated fragments.
    private var rootBadge: (text: String, description: String)? {
        guard case .foreground(let isWorktree) = rootSource else { return nil }
        if isWorktree {
            return (
                String(
                    localized: "worktree",
                    comment: "Files header badge: the panels follow a Git worktree the terminal’s foreground job moved to."
                ),
                String(localized: "Following the terminal job’s worktree")
            )
        }
        return (
            String(
                localized: "job",
                comment:
                    "Files header badge: the panels follow a directory the terminal’s foreground job moved to, outside any worktree of the shell’s repository."
            ),
            String(localized: "Following the terminal job’s directory")
        )
    }

    /// Opens a search hit through the same `Project.openFile` path the file
    /// tree uses, revealing the matched line: the grep line number maps to a
    /// caret offset off the main thread first. A hit whose line can't be
    /// mapped (unreadable or oversized file) still opens the file.
    private func openSearchResult(_ match: FileContentSearchModel.Match) {
        guard AppSettings.shared.isCommandEnabled(.searchFileContents),
            AppSettings.shared.isCommandEnabled(.openFile), let project = manager.selectedProject,
            !manager.fileContentSearch.rootPath.isEmpty
        else { return }
        let root = manager.fileContentSearch.rootPath
        let revision = manager.fileContentSearch.resultRevision
        let path = (root as NSString).appendingPathComponent(match.path)
        Task { @MainActor in
            guard AppSettings.shared.isCommandEnabled(.searchFileContents), AppSettings.shared.isCommandEnabled(.openFile),
                manager.fileContentSearch.resultRevision == revision
            else { return }
            let location = await FileContentSearchModel.lineStartLocation(
                line: match.line, filePath: path
            )
            guard AppSettings.shared.isCommandEnabled(.searchFileContents), AppSettings.shared.isCommandEnabled(.openFile),
                manager.fileContentSearch.resultRevision == revision, manager.selectedProject === project
            else { return }
            if let location {
                var state = EditorState()
                state.selectionLocation = location
                state.selectionLength = 0
                state.revealSelection = true
                project.openFile(path, editorState: state)
            } else {
                project.openFile(path)
            }
        }
    }
}

// MARK: - Shared panel chrome

private struct RightPanelContent: NSViewRepresentable {
    let update: (RightPanelContainer) -> Void

    func makeNSView(context: Context) -> RightPanelContainer { RightPanelContainer() }
    func updateNSView(_ view: RightPanelContainer, context: Context) { update(view) }
    static func dismantleNSView(_ view: RightPanelContainer, coordinator: ()) { view.clear() }
}

/// The panel host survives a selection change. Only its contents and selected tab blend.
final class RightPanelContainer: NSView {
    private static let tabs: [RightPanel] = [.info, .files, .git]
    private let buttons = tabs.map { _ in NSButton() }
    private weak var manager: TerminalManager?
    private var selection: RightPanel?
    private var scale: CGFloat = 0
    private var language = ""
    private var panel: NSView?
    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        for button in buttons {
            button.isBordered = false
            button.imagePosition = .imageLeading
            button.imageHugsTitle = true
            button.cell?.lineBreakMode = .byTruncatingTail
            button.wantsLayer = true
            button.layer?.cornerRadius = 6
            button.target = self
            button.action = #selector(selectTab(_:))
            addSubview(button)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func selectTab(_ sender: NSButton) {
        guard let index = buttons.firstIndex(of: sender), Self.tabs[index] != selection else { return }
        manager?.panelTab = Self.tabs[index]
    }

    func updateTabs(manager: TerminalManager, scale: CGFloat) {
        self.manager = manager
        let language = AppLocalization.current.identifier
        guard selection != manager.panelTab || self.scale != scale || self.language != language else {
            refreshAppearance()
            return
        }
        if selection != nil, selection != manager.panelTab, window?.isVisible == true,
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion, let layer
        {
            SelectionMotion.crossfade(layer)
        }
        self.language = language
        self.scale = scale
        selection = manager.panelTab
        let labels = [
            ("info.circle", String(localized: "Info"), String(localized: "Info (⇧⌘I)")),
            ("folder", String(localized: "Files"), String(localized: "Files (⇧⌘E)")),
            ("arrow.triangle.branch", String(localized: "Git"), String(localized: "Git (⇧⌘G)")),
        ]
        for (index, button) in buttons.enumerated() {
            let (symbol, title, help) = labels[index]
            let selected = Self.tabs[index] == selection
            let color = selected ? NSColor.labelColor : .secondaryLabelColor
            button.attributedTitle = NSAttributedString(
                string: title, attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 11 * scale)])
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 10 * scale, weight: .medium))
            button.contentTintColor = color
            button.toolTip = help
            button.setAccessibilityLabel(title)
            button.setAccessibilitySelected(selected)
        }
        refreshAppearance()
        needsLayout = true
    }

    private func refreshAppearance() {
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = Theme.sidebar.cgColor
            updateHighlight()
        }
    }

    private func updateHighlight() {
        for (index, button) in buttons.enumerated() {
            button.layer?.backgroundColor = Self.tabs[index] == selection ? NSColor.labelColor.withAlphaComponent(0.12).cgColor : nil
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // The hosting view can finish the first layout before attaching this panel.
        if window != nil { needsLayout = true }
    }

    override func layout() {
        super.layout()
        manager?.rightSidebarMotion.layout(self)
        let height = SidebarLayoutMetrics(fontScale: scale).lineHeight(designedFontSize: 11, minimum: 14) + 10
        let width = max(0, (bounds.width - 24) / CGFloat(buttons.count))
        for (index, button) in buttons.enumerated() {
            button.frame = NSRect(x: 8 + CGFloat(index) * (width + 4), y: 12, width: width, height: height)
        }
        panel?.frame = NSRect(x: 0, y: height + 16, width: bounds.width, height: max(0, bounds.height - height - 16))
    }

    func show<Panel: NSView>(_ makePanel: () -> Panel) -> Panel {
        if let current = panel as? Panel { return current }
        clear()
        let next = makePanel()
        addSubview(next)
        panel = next
        needsLayout = true
        return next
    }

    func clear() {
        (panel as? GitPanelNSView)?.detach()
        (panel as? SessionInfoPanelView)?.stopPolling()
        panel?.removeFromSuperview()
        panel = nil
    }
}

private struct RightSidebarDivider: NSViewRepresentable {
    let backgroundColor: NSColor
    let dividerColor: NSColor

    func makeNSView(context: Context) -> RightSidebarDividerNSView {
        RightSidebarDividerNSView(frame: .zero)
    }

    func updateNSView(_ view: RightSidebarDividerNSView, context: Context) {
        view.backgroundColor = backgroundColor
        view.dividerColor = dividerColor
        view.needsDisplay = true
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: RightSidebarDividerNSView,
        context: Context
    ) -> CGSize? {
        CGSize(width: 1, height: proposal.height ?? 0)
    }
}

private final class RightSidebarDividerNSView: NSView {
    var backgroundColor = Theme.sidebar
    var dividerColor = Theme.divider
    override var isOpaque: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        // 默认分隔色是半透明的，先铺侧栏底色，避免透明窗口在交界处露出桌面。
        backgroundColor.setFill()
        bounds.fill()
        dividerColor.setFill()
        bounds.fill(using: .sourceOver)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}
