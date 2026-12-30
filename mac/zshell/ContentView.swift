//
//  ContentView.swift
//  zshell
//

import Combine
import SwiftUI

/// A sidebar destination for a live tab drag. Dropping on an existing project
/// transfers the tab into it; dropping on a group header or the ungrouped
/// sidebar area pulls the tab out into a new project.
enum TabSidebarDropTarget: Equatable {
    case project(UUID)
    case newProject(groupID: UUID?)
}

/// The sidebar only needs to redraw when the visible destination changes.
/// Pointer movement inside the same destination stays private to the drag.
enum TabSidebarDropHighlight: Equatable {
    case project(UUID)
    case group(UUID)
    case ungroupedWorkspace
    case ungroupedFooter
}

/// Coordinates a direct tab-strip drag across the mounted pane layout and the
/// project sidebar. A reference object keeps the latest global pointer location
/// and destination frames available synchronously when mouse-up arrives.
@MainActor
final class TabSplitDragCoordinator: ObservableObject {
    struct Drag {
        let sourceTabID: UUID
        let sourceProjectID: UUID
        let location: CGPoint
        let targetTabID: UUID?
        let targetPaneID: UUID?
        let edge: PaneDropEdge?
        let sidebarTarget: TabSidebarDropTarget?
        let sidebarHighlight: TabSidebarDropHighlight?
        let title: String
        let systemImage: String
        let fileIconPath: String?
        let paneCount: Int
    }

    struct ProjectDrag: Equatable {
        let sourceProjectID: UUID
        let targetProjectID: UUID?
    }

    struct GroupDrag: Equatable {
        let sourceGroupID: UUID
        let targetProjectID: UUID?
    }

    struct PaneDrag {
        let sourcePaneID: UUID
        let sourceTabID: UUID
        let sourceProjectID: UUID
        let location: CGPoint
        let targetsTabStrip: Bool
        let sidebarTarget: TabSidebarDropTarget?
        let sidebarHighlight: TabSidebarDropHighlight?

        var hasExternalTarget: Bool {
            targetsTabStrip || sidebarTarget != nil
        }
    }

    @Published private(set) var drag: Drag?
    @Published private(set) var paneDrag: PaneDrag?
    @Published private(set) var projectDrag: ProjectDrag?
    @Published private(set) var groupDrag: GroupDrag?
    @Published private(set) var sidebarDropHighlight: TabSidebarDropHighlight?

    private weak var project: Project?
    private weak var manager: TerminalManager?
    private weak var projectDragManager: TerminalManager?
    private var projectDragSourceProjectID: UUID?
    private var groupDragSourceGroupID: UUID?
    private var projectDragScreenLocation: CGPoint?
    private var renderedTabID: UUID?
    private var paneFrames: [UUID: CGRect] = [:]
    private var sidebarProjectFrames: [UUID: CGRect] = [:]
    private var sidebarGroupFrames: [UUID: CGRect] = [:]
    private var sidebarUngroupedFrame: CGRect?
    private var sidebarUngroupedFooterFrame: CGRect?
    private var tabStripProjectID: UUID?
    private var tabStripScreenFrame: CGRect?
    private var tabStripWorkspaceFrame: CGRect?

    func update(
        sourceTabID: UUID,
        location: CGPoint,
        in project: Project,
        manager: TerminalManager
    ) {
        if paneDrag != nil { cancelPaneDrag() }
        self.project = project
        self.manager = manager
        if projectDragSourceProjectID != nil { cancelProjectDrag() }
        let resolved = resolvedDrag(
            sourceTabID: sourceTabID,
            location: location,
            in: project
        )
        drag = resolved
        updateSidebarDropHighlight(resolved.sidebarHighlight)
    }

    /// Sidebar geometry is reported independently from the tab strip. Re-resolve
    /// an active drag whenever grouping, collapse, scrolling, or resizing moves
    /// one of the destinations under a stationary pointer.
    func updateSidebarFrames(
        projects: [UUID: CGRect],
        groups: [UUID: CGRect],
        ungrouped: CGRect?,
        ungroupedFooter: CGRect? = nil
    ) {
        let changed =
            sidebarProjectFrames != projects
            || sidebarGroupFrames != groups
            || sidebarUngroupedFrame != ungrouped
            || sidebarUngroupedFooterFrame != ungroupedFooter
        sidebarProjectFrames = projects
        sidebarGroupFrames = groups
        sidebarUngroupedFrame = ungrouped
        sidebarUngroupedFooterFrame = ungroupedFooter
        guard changed, let project else { return }
        if let drag {
            let resolved = resolvedDrag(
                sourceTabID: drag.sourceTabID,
                location: drag.location,
                in: project
            )
            self.drag = resolved
            updateSidebarDropHighlight(resolved.sidebarHighlight)
        } else if let paneDrag {
            let resolved = resolvedPaneDrag(
                sourcePaneID: paneDrag.sourcePaneID,
                sourceTabID: paneDrag.sourceTabID,
                location: paneDrag.location,
                in: project
            )
            self.paneDrag = resolved
            updateSidebarDropHighlight(resolved.sidebarHighlight)
        }
    }

    func updatePaneDrag(
        sourcePaneID: UUID,
        sourceTabID: UUID,
        location: CGPoint,
        in project: Project,
        manager: TerminalManager
    ) {
        if drag != nil { drag = nil }
        if projectDragSourceProjectID != nil { cancelProjectDrag() }
        self.project = project
        self.manager = manager
        let resolved = resolvedPaneDrag(
            sourcePaneID: sourcePaneID,
            sourceTabID: sourceTabID,
            location: location,
            in: project
        )
        paneDrag = resolved
        updateSidebarDropHighlight(resolved.sidebarHighlight)
    }

    func updateProjectDrag(
        sourceProjectID: UUID,
        screenLocation: CGPoint,
        manager: TerminalManager
    ) {
        if groupDragSourceGroupID != nil { cancelGroupDrag() }
        let beginsNewDrag =
            projectDragSourceProjectID != sourceProjectID
            || projectDragManager !== manager
        if beginsNewDrag {
            if drag != nil { drag = nil }
            if paneDrag != nil { cancelPaneDrag() }
            project = nil
            self.manager = nil
        }
        projectDragManager = manager
        projectDragSourceProjectID = sourceProjectID
        projectDragScreenLocation = screenLocation
        publishProjectDrag()
    }

    func updateGroupDrag(
        sourceGroupID: UUID,
        screenLocation: CGPoint,
        manager: TerminalManager
    ) {
        if projectDragSourceProjectID != nil { clearProjectDrag() }
        let beginsNewDrag =
            groupDragSourceGroupID != sourceGroupID
            || projectDragManager !== manager
        if beginsNewDrag {
            if drag != nil { drag = nil }
            if paneDrag != nil { cancelPaneDrag() }
            project = nil
            self.manager = nil
        }
        projectDragManager = manager
        groupDragSourceGroupID = sourceGroupID
        projectDragScreenLocation = screenLocation
        publishGroupDrag()
    }

    func updateTabStripFrame(
        projectID: UUID?,
        screenFrame: CGRect?,
        workspaceFrame: CGRect? = nil
    ) {
        let changed =
            tabStripProjectID != projectID
            || tabStripScreenFrame != screenFrame
            || tabStripWorkspaceFrame != workspaceFrame
        tabStripProjectID = projectID
        tabStripScreenFrame = screenFrame
        tabStripWorkspaceFrame = workspaceFrame
        guard changed else { return }
        if projectDragSourceProjectID != nil, projectDragScreenLocation != nil {
            publishProjectDrag()
        }
        if groupDragSourceGroupID != nil, projectDragScreenLocation != nil {
            publishGroupDrag()
        }
        if let paneDrag, let project {
            let resolved = resolvedPaneDrag(
                sourcePaneID: paneDrag.sourcePaneID,
                sourceTabID: paneDrag.sourceTabID,
                location: paneDrag.location,
                in: project
            )
            self.paneDrag = resolved
            updateSidebarDropHighlight(resolved.sidebarHighlight)
        }
    }

    /// Pane frames are reported by the currently mounted layout, including a
    /// single full-bleed pane. Re-resolve an active drag because a resize or
    /// newly created split can change the quadrant under a stationary cursor.
    func updatePaneFrames(_ frames: [UUID: CGRect], for tabID: UUID) {
        let changed = renderedTabID != tabID || paneFrames != frames
        renderedTabID = tabID
        paneFrames = frames
        guard changed, let drag, let project else { return }
        self.drag = resolvedDrag(
            sourceTabID: drag.sourceTabID,
            location: drag.location,
            in: project
        )
    }

    func clearPaneFrames(for tabID: UUID) {
        guard renderedTabID == tabID else { return }
        renderedTabID = nil
        paneFrames = [:]
    }

    func commit() {
        guard let drag, let project, let manager else {
            cancel()
            return
        }
        // Resolve once more at release so the operation uses the same frames
        // as the final preview even if the last move and mouse-up are adjacent.
        let resolved = resolvedDrag(
            sourceTabID: drag.sourceTabID,
            location: drag.location,
            in: project
        )
        let result: TerminalManager.TabMoveResult?
        switch resolved.sidebarTarget {
        case .project(let destinationProjectID):
            result = manager.moveTab(
                id: resolved.sourceTabID,
                from: resolved.sourceProjectID,
                to: destinationProjectID,
                in: ObjectIdentifier(manager)
            )
        case .newProject(let groupID):
            result = manager.moveTabToNewProject(
                id: resolved.sourceTabID,
                from: resolved.sourceProjectID,
                in: ProjectGroupStore.shared.group(id: groupID)
            )
        case nil:
            result = nil
            if let targetTabID = resolved.targetTabID,
                let targetPaneID = resolved.targetPaneID,
                let edge = resolved.edge
            {
                project.moveTab(
                    resolved.sourceTabID,
                    into: targetTabID,
                    toward: edge,
                    beside: targetPaneID
                )
            }
        }
        if let failure = result?.failure {
            presentMoveFailure(failure)
        }
        cancel()
    }

    /// Commits a pane only when it is over an external destination. Returning
    /// false lets PaneLayoutView preserve its existing in-tab rearrangement.
    @discardableResult
    func commitPaneDrag() -> Bool {
        guard let paneDrag, let project, let manager else {
            cancelPaneDrag()
            return false
        }
        let resolved = resolvedPaneDrag(
            sourcePaneID: paneDrag.sourcePaneID,
            sourceTabID: paneDrag.sourceTabID,
            location: paneDrag.location,
            in: project
        )
        guard resolved.hasExternalTarget else {
            cancelPaneDrag()
            return false
        }

        if case .project(let destinationProjectID) = resolved.sidebarTarget,
            let failure = paneMoveFailure(
                resolved,
                to: destinationProjectID,
                from: project,
                manager: manager
            )
        {
            presentMoveFailure(failure)
            cancelPaneDrag()
            return true
        }

        guard
            let detached = project.extractPaneAsAdjacentTab(
                resolved.sourcePaneID,
                from: resolved.sourceTabID
            )
        else {
            cancelPaneDrag()
            return true
        }

        let result: TerminalManager.TabMoveResult?
        switch resolved.sidebarTarget {
        case .project(let destinationProjectID):
            result = manager.moveTab(
                id: detached.id,
                from: resolved.sourceProjectID,
                to: destinationProjectID,
                in: ObjectIdentifier(manager)
            )
        case .newProject(let groupID):
            result = manager.moveTabToNewProject(
                id: detached.id,
                from: resolved.sourceProjectID,
                in: ProjectGroupStore.shared.group(id: groupID)
            )
        case nil:
            result = nil
        }
        if let failure = result?.failure {
            presentMoveFailure(failure)
        }
        cancelPaneDrag()
        return true
    }

    func commitProjectDrag() {
        guard let sourceProjectID = projectDragSourceProjectID,
            let screenLocation = projectDragScreenLocation,
            let manager = projectDragManager
        else {
            cancelProjectDrag()
            return
        }
        let resolved = resolvedProjectDrag(
            sourceProjectID: sourceProjectID,
            screenLocation: screenLocation
        )
        guard let destinationProjectID = resolved.targetProjectID else {
            cancelProjectDrag()
            return
        }
        let result = manager.moveProjectTabs(
            from: resolved.sourceProjectID,
            to: destinationProjectID
        )
        if let failure = result.failure {
            presentProjectMoveFailure(failure)
        }
        cancelProjectDrag()
    }

    func commitGroupDrag() {
        guard let sourceGroupID = groupDragSourceGroupID,
            let screenLocation = projectDragScreenLocation,
            let manager = projectDragManager
        else {
            cancelGroupDrag()
            return
        }
        let resolved = resolvedGroupDrag(
            sourceGroupID: sourceGroupID,
            screenLocation: screenLocation,
            manager: manager
        )
        guard let destinationProjectID = resolved.targetProjectID else {
            cancelGroupDrag()
            return
        }
        let result = manager.moveGroupTabs(
            from: resolved.sourceGroupID,
            to: destinationProjectID
        )
        if let failure = result.failure {
            presentProjectMoveFailure(failure)
        }
        cancelGroupDrag()
    }

    func cancel() {
        if drag != nil { drag = nil }
        if paneDrag != nil { paneDrag = nil }
        project = nil
        manager = nil
        updateSidebarDropHighlight(nil)
        cancelProjectDrag()
    }

    func cancelPaneDrag() {
        guard paneDrag != nil else { return }
        paneDrag = nil
        project = nil
        manager = nil
        updateSidebarDropHighlight(nil)
    }

    func cancelProjectDrag() {
        clearProjectDrag()
        cancelGroupDrag()
    }

    func cancelGroupDrag() {
        if groupDrag != nil { groupDrag = nil }
        groupDragSourceGroupID = nil
        if projectDragSourceProjectID == nil {
            projectDragManager = nil
            projectDragScreenLocation = nil
        }
    }

    private func clearProjectDrag() {
        if projectDrag != nil { projectDrag = nil }
        projectDragSourceProjectID = nil
        if groupDragSourceGroupID == nil {
            projectDragManager = nil
            projectDragScreenLocation = nil
        }
    }

    private func resolvedDrag(
        sourceTabID: UUID,
        location: CGPoint,
        in project: Project
    ) -> Drag {
        let source = project.tabs.first { $0.id == sourceTabID }
        let sourceContent = source?.focusedContent
        let targetTabID = project.selectedTabID

        var targetPaneID: UUID?
        var edge: PaneDropEdge?
        if let source,
            !source.allContents.contains(where: \.isDiff),
            targetTabID != sourceTabID,
            renderedTabID == targetTabID,
            let targetTab = project.selectedTab,
            source.isPinned == targetTab.isPinned,
            let hit = paneFrames.first(where: { $0.value.contains(location) }),
            let targetPane = targetTab.allPanes.first(where: { $0.id == hit.key }),
            !targetPane.content.isDiff
        {
            targetPaneID = hit.key
            edge = dropEdge(at: location, in: hit.value)
        }

        let sidebarDrop = resolvedSidebarDrop(
            at: location,
            excluding: project.id
        )

        return Drag(
            sourceTabID: sourceTabID,
            sourceProjectID: project.id,
            location: location,
            targetTabID: sidebarDrop.target == nil && targetPaneID != nil ? targetTabID : nil,
            targetPaneID: sidebarDrop.target == nil ? targetPaneID : nil,
            edge: sidebarDrop.target == nil ? edge : nil,
            sidebarTarget: sidebarDrop.target,
            sidebarHighlight: sidebarDrop.highlight,
            title: source?.displayTitle ?? sourceContent?.title ?? String(localized: "Tab"),
            systemImage: sourceContent?.systemImage ?? "terminal",
            fileIconPath: sourceContent?.fileIconPath,
            paneCount: source?.allPanes.count ?? 1
        )
    }

    private func resolvedProjectDrag(
        sourceProjectID: UUID,
        screenLocation: CGPoint
    ) -> ProjectDrag {
        let targetProjectID: UUID?
        if let tabStripProjectID, let tabStripScreenFrame,
            tabStripScreenFrame.contains(screenLocation), tabStripProjectID != sourceProjectID
        {
            targetProjectID = tabStripProjectID
        } else {
            targetProjectID = nil
        }
        return ProjectDrag(
            sourceProjectID: sourceProjectID,
            targetProjectID: targetProjectID
        )
    }

    private func resolvedGroupDrag(
        sourceGroupID: UUID,
        screenLocation: CGPoint,
        manager: TerminalManager
    ) -> GroupDrag {
        let targetProjectID: UUID?
        if let tabStripProjectID, let tabStripScreenFrame,
            tabStripScreenFrame.contains(screenLocation),
            let target = manager.projects.first(where: { $0.id == tabStripProjectID }),
            target.groupID != sourceGroupID,
            ProjectGroupStore.shared.group(id: sourceGroupID) != nil
        {
            targetProjectID = target.id
        } else {
            targetProjectID = nil
        }
        return GroupDrag(
            sourceGroupID: sourceGroupID,
            targetProjectID: targetProjectID
        )
    }

    private func resolvedPaneDrag(
        sourcePaneID: UUID,
        sourceTabID: UUID,
        location: CGPoint,
        in project: Project
    ) -> PaneDrag {
        let sourceTab = project.tabs.first { $0.id == sourceTabID }
        let canDetach =
            sourceTab?.hasMultiplePanes == true
            && sourceTab?.allPanes.first(where: { $0.id == sourcePaneID })?.content.isDiff == false
        let sidebarDrop:
            (
                target: TabSidebarDropTarget?,
                highlight: TabSidebarDropHighlight?
            ) =
                canDetach
                ? resolvedSidebarDrop(at: location, excluding: project.id)
                : (nil, nil)
        let targetsTabStrip =
            canDetach
            && sidebarDrop.target == nil
            && tabStripProjectID == project.id
            && tabStripWorkspaceFrame?.contains(location) == true
        return PaneDrag(
            sourcePaneID: sourcePaneID,
            sourceTabID: sourceTabID,
            sourceProjectID: project.id,
            location: location,
            targetsTabStrip: targetsTabStrip,
            sidebarTarget: sidebarDrop.target,
            sidebarHighlight: sidebarDrop.highlight
        )
    }

    /// Validate before extracting the pane so a rejected cross-project move
    /// leaves the source split exactly as it was.
    private func paneMoveFailure(
        _ drag: PaneDrag,
        to destinationProjectID: UUID,
        from source: Project,
        manager: TerminalManager
    ) -> TerminalManager.TabMoveFailure? {
        guard let destination = manager.projects.first(where: { $0.id == destinationProjectID }),
            let sourceTab = source.tabs.first(where: { $0.id == drag.sourceTabID }),
            let sourcePane = sourceTab.allPanes.first(where: { $0.id == drag.sourcePaneID })
        else { return .unavailable }
        guard source.location == destination.location else { return .incompatibleLocation }
        guard !sourcePane.content.isDiff else { return .containsDiff }
        guard case .session(let session) = sourcePane.content,
            let alias = session.agentStatus?.alias
        else { return nil }
        let aliases = Set(destination.sessions.compactMap { $0.agentStatus?.alias })
        return aliases.contains(alias) ? .agentAliasConflict(alias) : nil
    }

    private func resolvedSidebarDrop(
        at location: CGPoint,
        excluding sourceProjectID: UUID
    ) -> (target: TabSidebarDropTarget?, highlight: TabSidebarDropHighlight?) {
        if let destination = sidebarProjectFrames.first(where: {
            $0.key != sourceProjectID && $0.value.contains(location)
        })?.key {
            return (.project(destination), .project(destination))
        }
        if let groupID = sidebarGroupFrames.first(where: {
            $0.value.contains(location)
        })?.key {
            return (.newProject(groupID: groupID), .group(groupID))
        }
        if sidebarUngroupedFooterFrame?.contains(location) == true {
            return (.newProject(groupID: nil), .ungroupedFooter)
        }
        if sidebarUngroupedFrame?.contains(location) == true {
            return (.newProject(groupID: nil), .ungroupedWorkspace)
        }
        return (nil, nil)
    }

    private func updateSidebarDropHighlight(_ highlight: TabSidebarDropHighlight?) {
        guard sidebarDropHighlight != highlight else { return }
        sidebarDropHighlight = highlight
    }

    private func publishProjectDrag() {
        guard let sourceProjectID = projectDragSourceProjectID,
            let screenLocation = projectDragScreenLocation
        else { return }
        let resolved = resolvedProjectDrag(
            sourceProjectID: sourceProjectID,
            screenLocation: screenLocation
        )
        let next = resolved.targetProjectID == nil ? nil : resolved
        guard projectDrag != next else { return }
        projectDrag = next
    }

    private func publishGroupDrag() {
        guard let sourceGroupID = groupDragSourceGroupID,
            let screenLocation = projectDragScreenLocation,
            let manager = projectDragManager
        else { return }
        let resolved = resolvedGroupDrag(
            sourceGroupID: sourceGroupID,
            screenLocation: screenLocation,
            manager: manager
        )
        let next = resolved.targetProjectID == nil ? nil : resolved
        guard groupDrag != next else { return }
        groupDrag = next
    }

    func presentMoveFailure(_ failure: TerminalManager.TabMoveFailure) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Couldn’t Move Tab")
        alert.informativeText = failure.message
        alert.addButton(withTitle: String(localized: "OK"))
        guard let window = AppWindowPresentation.hostWindow() else { return }
        alert.beginSheetModal(for: window)
    }

    private func presentProjectMoveFailure(_ failure: TerminalManager.ProjectMoveFailure) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Couldn’t Move Project")
        alert.informativeText = failure.message
        alert.addButton(withTitle: String(localized: "OK"))
        guard let window = AppWindowPresentation.hostWindow() else { return }
        alert.beginSheetModal(for: window)
    }

    private func dropEdge(at location: CGPoint, in frame: CGRect) -> PaneDropEdge {
        let dx = (location.x - frame.midX) / max(frame.width, 1)
        let dy = (location.y - frame.midY) / max(frame.height, 1)
        if abs(dx) > abs(dy) {
            return dx < 0 ? .left : .right
        }
        return dy < 0 ? .top : .bottom
    }
}

enum BottomToolbarLayout {
    static let idealHeight: CGFloat = 32

    static func height(
        for session: TerminalSession?,
        interfaceScale: CGFloat = 1
    ) -> CGFloat {
        let scaledIdealHeight = idealHeight * interfaceScale
        guard session?.backend == .libghostty,
            let cellHeight = session?.terminalCellSize?.height,
            cellHeight.isFinite, cellHeight > 0
        else {
            return scaledIdealHeight
        }
        let rowCount = max(1, (scaledIdealHeight / cellHeight).rounded())
        return rowCount * cellHeight
    }
}

struct ContentView: View {
    @ObservedObject var manager: TerminalManager
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var themeChanges = Theme.changes
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var tabSwitcher = TabSwitcherController()
    @StateObject private var git = GitStatusModel()
    @State private var tabSplitDrag = TabSplitDragCoordinator()

    /// Every terminal in the selected project can change the same repository.
    /// Watching command completion keeps the toolbar current without polling.
    private var commandCompletionSequences: [UUID: UInt64] {
        Dictionary(
            uniqueKeysWithValues:
                manager.selectedProject?.sessions.map {
                    ($0.id, $0.commandLifecycle.completionSequence)
                } ?? []
        )
    }

    private var bottomToolbarHeight: CGFloat {
        BottomToolbarLayout.height(
            for: manager.selectedSession,
            interfaceScale: CGFloat(settings.interfaceScale)
        )
    }

    private var mainHeader: some View {
        MainHeaderView(manager: manager, tabSplitDrag: tabSplitDrag, tabSwitcher: tabSwitcher)
            .frame(maxWidth: .infinity)
            .frame(height: MainHeaderNSView.height)
            .zIndex(1)
    }

    var body: some View {
        HStack(spacing: 0) {
            if manager.isLeftSidebarVisible {
                SidebarView(
                    manager: manager,
                    tabDrag: tabSplitDrag,
                    bottomBarHeight: bottomToolbarHeight
                )
            }

            VStack(spacing: 0) {
                mainHeader

                ZStack {
                    // Diff panes stay mounted after their project has been
                    // visited: removing a project's stack pulls every
                    // NSHostingView out of the window at once, making project
                    // switching block while WebKit tears down and reattaches
                    // the rendered diffs. Unvisited restored projects remain
                    // lazy; inactive stacks sit beneath the active opaque pane.
                    DiffWorkspaceView(manager: manager)
                    Group {
                        if let project = manager.selectedProject,
                            let tab = project.selectedTab
                        {
                            PaneLayoutView(
                                manager: manager,
                                project: project,
                                tab: tab,
                                tabSplitDrag: tabSplitDrag,
                                onSplit: { manager.split(toward: $0) },
                                onNewBrowserTab: {
                                    manager.newBrowserTab(initialURL: $0)
                                },
                                onNewBrowserPane: {
                                    manager.newBrowserPane(initialURL: $0)
                                },
                                onNewFileTab: {
                                    manager.openFileInNewPinnedTab($0)
                                },
                                onNewFilePane: {
                                    manager.openFileToSide($0)
                                }
                            )
                        } else {
                            emptyState
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    // Opaque so the pane gaps hide unselected diffs behind,
                    // except while a diff tab or window material is up.
                    .background(paneLayerIsOpaque ? AnyShapeStyle(Color(nsColor: Theme.background)) : AnyShapeStyle(Color.clear))
                    .zIndex(2)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if manager.selectedProject != nil
                    && settings.toolbarVisibility != .hide
                    && (git.isRepo || settings.toolbarVisibility == .always)
                {
                    BottomToolbarView(
                        model: git,
                        height: bottomToolbarHeight,
                        toggleGitPanel: { manager.togglePanel(.git) },
                        hideToolbar: { settings.toolbarVisibility = .hide }
                    )
                }
            }
            .background(
                settings.isTerminalBackgroundBlurActive
                    ? Color.clear
                    : Color(nsColor: Theme.background)
            )

            // Dropping the hidden sidebar also drops its expanded file tree
            // and process snapshot. Git stays window-owned because the toolbar
            // remains visible while this panel is closed.
            if manager.isPanelVisible {
                RightSidebarView(manager: manager, git: git)
            }
        }
        .ignoresSafeArea()
        .overlay(alignment: .topLeading) {
            TerminalParkingView(
                sessions: parkedTerminalSessions,
                manager: manager
            )
            .frame(width: 1, height: 1)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .overlay {
            if manager.isCommandPaletteVisible {
                CommandPaletteView(manager: manager)
            }
        }
        .overlay {
            if tabSwitcher.isPresented, let project = manager.selectedProject {
                TabSwitcherOverlay(project: project, controller: tabSwitcher)
                    .zIndex(10)
            }
        }
        .background {
            TabSwitcherEventMonitor(manager: manager, controller: tabSwitcher)
                .frame(width: 0, height: 0)
        }
        .background(
            WindowChromeAccessor(
                showsFrostedBackground: settings.isTerminalBackgroundBlurActive
            ) {
                manager.attach(to: $0)
            }
        )
        .onAppear { syncGit() }
        .onReceive(
            NotificationCenter.default.publisher(
                for: NSApplication.didBecomeActiveNotification
            )
        ) { _ in
            syncGit()
        }
        .onChange(of: commandCompletionSequences) { syncGit() }
        .onChange(of: manager.selectedProjectID) {
            tabSplitDrag.cancel()
            syncGit()
        }
        .onChange(of: manager.selectedSession?.id) { syncGit() }
        .onChange(of: manager.selectedSession?.workingDirectory) { syncGit() }
        .onChange(of: manager.selectedSession?.foregroundDirectoryPath) { syncGit() }
        .onChange(of: manager.selectedProject?.customDirectory) { syncGit() }
        .onChange(of: colorScheme) {
            manager.refreshAppearance()
        }
    }

    /// Sessions in the visible tab are owned by `TerminalHostView`; every
    /// other session — including hidden siblings of a zoomed pane — stays
    /// window-attached in the invisible parking host.
    private var parkedTerminalSessions: [TerminalSession] {
        let visibleIDs: Set<UUID>
        if let tab = manager.selectedProject?.selectedTab {
            if tab.isZoomed && tab.hasMultiplePanes, let pane = tab.focusedPane {
                if case .session(let session) = pane.content {
                    visibleIDs = [session.id]
                } else {
                    visibleIDs = []
                }
            } else {
                visibleIDs = Set(tab.sessions.map(\.id))
            }
        } else {
            visibleIDs = []
        }
        return manager.projects
            .flatMap(\.sessions)
            .filter { !visibleIDs.contains($0.id) }
    }

    /// Pane gaps expose the material when it is active, and otherwise only for
    /// a diff tab that needs the stack behind this layer to remain visible.
    private var paneLayerIsOpaque: Bool {
        guard let tab = manager.selectedProject?.selectedTab else { return true }
        return tab.diffs.isEmpty && !settings.isTerminalBackgroundBlurActive
    }

    private func syncGit() {
        guard let project = manager.selectedProject,
            let session = project.selectedSession
        else {
            git.configureRemote(nil)
            git.sync(root: "")
            return
        }
        if project.isRemote {
            if case .remote(let source) = project.fileSource {
                git.configureRemote(
                    source.endpoint,
                    authentication: source.authentication,
                    credentialID: source.credentialID
                )
            } else {
                git.configureRemote(nil)
            }
            git.sync(root: project.remoteEndpoint == nil ? "" : project.remoteDirectory ?? "~")
            return
        }
        git.configureRemote(nil)
        let root = project.panelRoot(
            followingSessionAt: session.currentDirectoryPath,
            foregroundAt: session.foregroundDirectoryPath
        ).root
        git.sync(root: root)
    }

    @ViewBuilder
    private var emptyState: some View {
        if manager.selectedProject == nil {
            emptyStatePrompt(
                title: "No open projects",
                buttonTitle: "New Project  ⌘N",
                action: { manager.newProject() }
            )
        } else {
            // A project whose tabs were all closed stays open; offer to reopen
            // a session rather than showing the no-projects prompt.
            emptyStatePrompt(
                title: "No open sessions",
                buttonTitle: "New Session  ⌘T",
                action: { manager.newSession() }
            )
        }
    }

    private func emptyStatePrompt(
        title: LocalizedStringKey,
        buttonTitle: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 12) {
            Image(systemName: "terminal")
                .font(.system(size: 36, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title)
                .foregroundStyle(.secondary)
            Button(buttonTitle, action: action)
        }
    }
}

/// Project context for the active workspace. It stays deliberately compact so
/// terminal content remains the center of gravity below the tab strip.
private struct BottomToolbarView: View {
    @ObservedObject var model: GitStatusModel
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var themeChanges = Theme.changes
    let height: CGFloat
    let toggleGitPanel: () -> Void
    let hideToolbar: () -> Void

    private var scale: CGFloat { CGFloat(settings.interfaceScale) }

    @State private var isShowingBranches = false
    @State private var branchFilter = ""
    @State private var branchSearchFocusRequest: UInt = 0
    @State private var branchScrollRequest: UInt = 0
    @State private var isBranchButtonHovered = false
    @State private var isChangesButtonHovered = false
    @State private var isNoRepositoryButtonHovered = false
    @State private var hoveredBranch: String?

    private var filteredBranches: [String] {
        let query = branchFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        var branches =
            query.isEmpty
            ? model.branches
            : model.branches.filter {
                $0.localizedCaseInsensitiveContains(query)
            }
        if let current = model.branch,
            let index = branches.firstIndex(of: current), index != branches.startIndex
        {
            branches.remove(at: index)
            branches.insert(current, at: branches.startIndex)
        }
        return branches
    }

    private var changesAccessibilityValue: String {
        guard model.totalChangeCount > 0 else { return String(localized: "Clean") }
        return String(localized: "+\(model.lineAdditions), −\(model.lineDeletions)")
    }

    var body: some View {
        HStack(spacing: 9) {
            if model.isRepo {
                branchButton
                changesButton
            } else {
                noRepositoryButton
            }

            Spacer(minLength: 0)
        }
        .font(.system(size: 11 * scale))
        .padding(.horizontal, 10)
        .frame(height: height)
        .contentShape(Rectangle())
        .background {
            ToolbarContextMenuMonitor(hideToolbar: hideToolbar)
        }
        .background(Color(nsColor: Theme.background))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color(nsColor: Theme.divider))
                .frame(height: 1)
        }
    }

    private var noRepositoryButton: some View {
        Button(action: toggleGitPanel) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.secondary)
                Text("No Git Repository")
            }
            .padding(.horizontal, 6)
            .frame(height: 24 * scale)
            .background {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(
                        isNoRepositoryButtonHovered
                            ? Color.primary.opacity(0.08)
                            : Color.clear
                    )
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isNoRepositoryButtonHovered = $0 }
    }

    private var branchButton: some View {
        Button {
            toggleBranchPicker()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.branch")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Color(nsColor: Theme.accent))
                Text(verbatim: model.branch ?? "detached HEAD")
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .padding(.horizontal, 6)
            .frame(height: 24 * scale)
            .background {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(isBranchButtonHovered ? Color.primary.opacity(0.08) : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isBranchButtonHovered = $0 }
        .background {
            BranchPopoverPresenter(
                isPresented: $isShowingBranches,
                preferredEdge: .maxY,
                onPresent: {
                    guard isShowingBranches else { return }
                    branchSearchFocusRequest &+= 1
                    branchScrollRequest &+= 1
                },
                onDismiss: {
                    hoveredBranch = nil
                }
            ) {
                branchPicker
            }
        }
        .disabled(model.isBusy)
        .help("Switch Branch")
        .accessibilityLabel(
            String(localized: "Current branch, \(model.branch ?? String(localized: "detached HEAD"))")
        )
    }

    private var changesButton: some View {
        Button(action: toggleGitPanel) {
            HStack(spacing: 8) {
                if model.totalChangeCount == 0 {
                    Circle()
                        .fill(Color(red: 0.25, green: 0.73, blue: 0.31))
                        .frame(width: 6, height: 6)
                    Text("Clean")
                } else {
                    Text(verbatim: "+\(model.lineAdditions)")
                        .foregroundStyle(Color(red: 0.25, green: 0.73, blue: 0.31))
                        .monospacedDigit()
                    Text(verbatim: "−\(model.lineDeletions)")
                        .foregroundStyle(Color(red: 1.0, green: 0.48, blue: 0.45))
                        .monospacedDigit()
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 24 * scale)
            .background {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(isChangesButtonHovered ? Color.primary.opacity(0.08) : .clear)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isChangesButtonHovered = $0 }
        .help("Open Changes")
        .accessibilityLabel("Open Changes")
        .accessibilityValue(changesAccessibilityValue)
    }

    private var branchPicker: some View {
        VStack(spacing: 0) {
            BranchSearchField(
                text: $branchFilter,
                focusRequest: branchSearchFocusRequest
            ) {
                if filteredBranches.count == 1,
                    let branch = filteredBranches.first,
                    branch != model.branch
                {
                    selectBranch(branch)
                }
            }
            .frame(height: 22)
            .padding(8)

            Divider()

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        if filteredBranches.isEmpty {
                            Text("No matches")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 24)
                        } else {
                            ForEach(filteredBranches, id: \.self) { branch in
                                let isHovered = hoveredBranch == branch
                                Button {
                                    selectBranch(branch)
                                } label: {
                                    HStack(spacing: 7) {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 9, weight: .semibold))
                                            .opacity(branch == model.branch ? 1 : 0)
                                        Text(verbatim: branch)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Spacer(minLength: 0)
                                        if branch == model.defaultBranch {
                                            Text(
                                                "default",
                                                comment: "Badge for the repository's default branch."
                                            )
                                            .font(.system(size: 9, weight: .medium))
                                            .foregroundStyle(
                                                isHovered
                                                    ? Color.white.opacity(0.85)
                                                    : Color(nsColor: .secondaryLabelColor)
                                            )
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1)
                                            .background(
                                                Capsule().fill(
                                                    isHovered
                                                        ? Color.white.opacity(0.18)
                                                        : Color.primary.opacity(0.07)
                                                )
                                            )
                                            .fixedSize()
                                        }
                                    }
                                    .foregroundStyle(isHovered ? Color.white : Color.primary)
                                    .padding(.horizontal, 9)
                                    .frame(height: 26)
                                    .background {
                                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            .fill(
                                                isHovered
                                                    ? Color(nsColor: .selectedContentBackgroundColor)
                                                    : Color.clear
                                            )
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .onHover { isHovered in
                                    if isHovered {
                                        hoveredBranch = branch
                                    } else if hoveredBranch == branch {
                                        hoveredBranch = nil
                                    }
                                }
                                .disabled(branch == model.branch || model.isBusy)
                                .id(branch)
                            }
                        }
                    }
                    .padding(5)
                }
                .onChange(of: branchScrollRequest) {
                    guard let branch = model.branch else { return }
                    DispatchQueue.main.async {
                        proxy.scrollTo(branch, anchor: .top)
                    }
                }
            }
        }
        .font(.system(size: 11))
        .frame(width: 260, height: 250)
        .background {
            VisualEffectView(material: .popover)
                .ignoresSafeArea()
        }
    }

    private func toggleBranchPicker() {
        if !isShowingBranches { branchFilter = "" }
        isShowingBranches.toggle()
    }

    private func selectBranch(_ branch: String) {
        isShowingBranches = false
        model.switchBranch(to: branch)
    }
}

/// NSSearchField supplies the standard macOS bezel, magnifier, clear button,
/// focus ring, and vibrancy-aware colors inside the native popover.
private struct BranchSearchField: NSViewRepresentable {
    @Binding var text: String
    let focusRequest: UInt
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.delegate = context.coordinator
        field.controlSize = .small
        field.font = .systemFont(ofSize: 11)
        field.placeholderString = String(localized: "Filter branches")
        field.setAccessibilityLabel(String(localized: "Filter branches"))
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text {
            field.stringValue = text
            field.currentEditor()?.string = text
        }
        guard context.coordinator.handledFocusRequest != focusRequest else { return }
        context.coordinator.handledFocusRequest = focusRequest
        context.coordinator.focus(field)
    }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var parent: BranchSearchField
        var handledFocusRequest: UInt?

        init(parent: BranchSearchField) {
            self.parent = parent
            handledFocusRequest = parent.focusRequest == 0 ? 0 : nil
        }

        func focus(_ field: NSSearchField, attemptsRemaining: Int = 6) {
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field else { return }
                if let window = field.window, window.makeFirstResponder(field) { return }
                guard attemptsRemaining > 1 else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                    self.focus(field, attemptsRemaining: attemptsRemaining - 1)
                }
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSSearchField else { return }
            parent.text = field.stringValue
        }

        func control(
            _ control: NSControl,
            textView: NSTextView,
            doCommandBy commandSelector: Selector
        ) -> Bool {
            guard commandSelector == #selector(NSResponder.insertNewline(_:)) else {
                return false
            }
            parent.text = textView.string
            parent.onSubmit()
            return true
        }
    }
}

/// SwiftUI anchors a context menu to this full-width toolbar view. A local
/// AppKit monitor retains the same hit area while presenting from the actual
/// right-click event, so the menu appears at the pointer instead.
private struct ToolbarContextMenuMonitor: NSViewRepresentable {
    let hideToolbar: () -> Void

    func makeNSView(context: Context) -> ToolbarContextMenuMonitorView {
        let view = ToolbarContextMenuMonitorView()
        view.hideToolbar = hideToolbar
        return view
    }

    func updateNSView(_ nsView: ToolbarContextMenuMonitorView, context: Context) {
        nsView.hideToolbar = hideToolbar
    }

    static func dismantleNSView(
        _ nsView: ToolbarContextMenuMonitorView,
        coordinator: ()
    ) {
        nsView.detach()
    }
}

@MainActor
private final class ToolbarContextMenuMonitorView: NSView {
    var hideToolbar: () -> Void = {}
    private var eventMonitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        detach()
        guard let window else { return }

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .rightMouseDown) {
            [weak self, weak window] event in
            let input = ToolbarContextMenuEvent(event)
            let output: ToolbarContextMenuEvent = MainActor.assumeIsolated {
                guard let self,
                    let window,
                    let event = input.value,
                    event.window === window,
                    self.bounds.contains(self.convert(event.locationInWindow, from: nil))
                else { return input }

                let menu = NSMenu()
                let hideItem = NSMenuItem(
                    title: String(localized: "Hide"),
                    action: #selector(self.hideToolbarFromMenu),
                    keyEquivalent: ""
                )
                hideItem.target = self
                menu.addItem(hideItem)
                menu.update()
                var screenPoint = window.convertPoint(toScreen: event.locationInWindow)
                // The toolbar sits at the screen's lower edge. Position the
                // menu upward so its bottom edge, rather than its top edge,
                // meets the pointer without AppKit relocating the whole menu.
                screenPoint.y += menu.size.height
                _ = menu.popUp(positioning: nil, at: screenPoint, in: nil)
                return ToolbarContextMenuEvent(nil)
            }
            return output.value
        }
    }

    @objc private func hideToolbarFromMenu() {
        hideToolbar()
    }

    func detach() {
        guard let eventMonitor else { return }
        NSEvent.removeMonitor(eventMonitor)
        self.eventMonitor = nil
    }

    deinit {
        if let eventMonitor {
            NSEvent.removeMonitor(eventMonitor)
        }
    }
}

/// Local event monitors run synchronously on AppKit's main event thread.
private struct ToolbarContextMenuEvent: @unchecked Sendable {
    let value: NSEvent?

    init(_ value: NSEvent?) {
        self.value = value
    }
}

/// A single AppKit-owned popover avoids SwiftUI's re-entrant presentation path:
/// rapid binding changes reconcile against `isShown`, and generation checks
/// prevent a stale close callback from dismissing a newer presentation.
private struct BranchPopoverPresenter<PopoverContent: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    let preferredEdge: NSRectEdge
    let onPresent: () -> Void
    let onDismiss: () -> Void
    let content: () -> PopoverContent

    init(
        isPresented: Binding<Bool>,
        preferredEdge: NSRectEdge,
        onPresent: @escaping () -> Void,
        onDismiss: @escaping () -> Void,
        @ViewBuilder content: @escaping () -> PopoverContent
    ) {
        _isPresented = isPresented
        self.preferredEdge = preferredEdge
        self.onPresent = onPresent
        self.onDismiss = onDismiss
        self.content = content
    }

    final class Coordinator: NSObject, NSPopoverDelegate {
        var parent: BranchPopoverPresenter
        let popover: NSPopover
        let hostingController: NSHostingController<PopoverContent>
        private var presentationGeneration: UInt = 0

        init(parent: BranchPopoverPresenter) {
            self.parent = parent
            popover = NSPopover()
            hostingController = NSHostingController(rootView: parent.content())
            super.init()
            popover.behavior = .transient
            popover.delegate = self
            popover.contentViewController = hostingController
        }

        func reconcile(parent: BranchPopoverPresenter, anchor: NSView) {
            self.parent = parent
            hostingController.rootView = parent.content()

            if parent.isPresented {
                guard !popover.isShown, anchor.window != nil else { return }
                popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                presentationGeneration &+= 1
                hostingController.view.layoutSubtreeIfNeeded()
                ThinScroller.installInSubtree(of: hostingController.view)
                let fittingSize = hostingController.view.fittingSize
                if fittingSize.width > 0, fittingSize.height > 0 {
                    popover.contentSize = fittingSize
                }
                popover.show(
                    relativeTo: anchor.bounds,
                    of: anchor,
                    preferredEdge: parent.preferredEdge
                )
            } else if popover.isShown {
                popover.close()
            }
        }

        func popoverDidShow(_ notification: Notification) {
            let generation = presentationGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self,
                    self.presentationGeneration == generation,
                    self.popover.isShown,
                    self.parent.isPresented
                else { return }
                ThinScroller.installInSubtree(of: self.hostingController.view)
                self.parent.onPresent()
            }
        }

        func popoverWillClose(_ notification: Notification) {
            popover.animates = false
        }

        func popoverDidClose(_ notification: Notification) {
            let generation = presentationGeneration
            DispatchQueue.main.async { [weak self] in
                guard let self,
                    self.presentationGeneration == generation,
                    !self.popover.isShown
                else { return }
                self.parent.onDismiss()
                if self.parent.isPresented {
                    self.parent.isPresented = false
                }
            }
        }

        func dismantle() {
            popover.delegate = nil
            popover.animates = false
            popover.close()
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.reconcile(parent: self, anchor: nsView)
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.dismantle()
    }
}
