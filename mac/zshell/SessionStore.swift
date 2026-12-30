//
//  SessionStore.swift
//  zshell
//

import Foundation

/// Snapshot of open projects and tabs, saved so a relaunch restores the
/// previous layout. Persistent terminal ids reconnect to live PTYs; terminals
/// without one resume a verified provider conversation or start a fresh shell,
/// optionally replaying saved history. File and diff panes reload from disk.
struct SessionSnapshot: Codable {
    enum SidebarItemSnapshot: Codable, Equatable {
        case project(Int)
        case group(UUID)
    }

    struct ProjectSnapshot: Codable {
        /// A single pane's content — the terminal, file, browser, or diff it
        /// holds. The original case shapes stay unchanged, so old saved tabs
        /// still decode; see `TabSnapshot`.
        enum PaneContentSnapshot: Codable {
            case session(workingDirectory: String)
            case file(path: String, editorState: EditorState?)
            case browser(url: String?)
            case diff(repoRoot: String, path: String, staged: Bool, untracked: Bool, origPath: String?)
            case commitDiff(
                repoRoot: String,
                path: String,
                commitHash: String,
                parentHash: String?,
                status: String,
                origPath: String?,
                untracked: Bool? = nil,
                stashReference: String? = nil
            )
        }

        struct PaneSnapshot: Codable {
            var content: PaneContentSnapshot
            var weight: Double
            /// Key into the sidecar terminal-history store for a session pane;
            /// nil for files, browsers, diffs, or when history restore is off.
            /// Optional so snapshots written before this feature still decode.
            var historyKey: String?
            var agentResume: AgentConversationIdentity?
            /// Stable identity of a terminal, absent in pre-persistence snapshots.
            var terminalID: UUID?
            var remoteSessionID: UUID?
            var worktree: SessionWorktree?
            var draftID: UUID?

            init(
                content: PaneContentSnapshot,
                weight: Double,
                historyKey: String? = nil,
                agentResume: AgentConversationIdentity? = nil,
                terminalID: UUID? = nil,
                remoteSessionID: UUID? = nil,
                worktree: SessionWorktree? = nil,
                draftID: UUID? = nil
            ) {
                self.content = content
                self.weight = weight
                self.historyKey = historyKey
                self.agentResume = agentResume
                self.terminalID = terminalID
                self.remoteSessionID = remoteSessionID
                self.worktree = worktree
                self.draftID = draftID
            }

            private enum CodingKeys: String, CodingKey {
                case content, weight, historyKey, agentResume, terminalID, remoteSessionID, worktree, draftID
            }

            init(from decoder: any Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                content = try container.decode(PaneContentSnapshot.self, forKey: .content)
                weight = try container.decode(Double.self, forKey: .weight)
                historyKey = try container.decodeIfPresent(String.self, forKey: .historyKey)
                terminalID = try container.decodeIfPresent(UUID.self, forKey: .terminalID)
                remoteSessionID = try container.decodeIfPresent(UUID.self, forKey: .remoteSessionID)
                worktree = try? container.decodeIfPresent(SessionWorktree.self, forKey: .worktree)
                draftID = try? container.decodeIfPresent(UUID.self, forKey: .draftID)
                // Unknown providers or a corrupt ID must not discard the layout.
                agentResume = try? container.decodeIfPresent(AgentConversationIdentity.self, forKey: .agentResume)
            }
        }

        struct ColumnSnapshot: Codable {
            var panes: [PaneSnapshot]
            var weight: Double
        }

        /// The persisted recursive pane tree. Fractions belong to individual
        /// splits, so a child can be divided on either axis without affecting
        /// its siblings.
        indirect enum LayoutSnapshot: Codable {
            case pane(PaneSnapshot)
            case split(
                axis: PaneSplitAxis,
                fraction: Double,
                first: LayoutSnapshot,
                second: LayoutSnapshot
            )
        }

        /// One tab's recursive layout plus the focused leaf's tree-order
        /// position. Decodes both the former column/row format and the original
        /// pre-split single-content format.
        struct TabSnapshot: Codable {
            var layout: LayoutSnapshot
            var focusedPaneIndex: Int
            /// User-assigned tab name; nil when the title is automatic.
            /// Optional so older snapshots still decode.
            var customName: String?
            /// Fixed tabs stay before regular tabs. Defaults to false when
            /// loading snapshots written before tab pinning was available.
            var isPinned: Bool
            var selectionCount = 0
            /// Opaque sRGB marker color. Stored as a string so unknown future
            /// values do not invalidate the containing session snapshot.
            var markerColorHex: String?
            var tabGroupID: UUID?
            /// Per-tab settings applied when this restored tab creates shells.
            /// Optional decoding preserves every older tab snapshot format.
            var launchSettingsOverride = TerminalLaunchSettingsOverride()
            /// Position of the terminal this non-terminal tab was opened
            /// from in the project's flattened session list. Optional so
            /// snapshots written before context persistence still decode.
            var contextSessionIndex: Int?

            init(
                layout: LayoutSnapshot,
                focusedPaneIndex: Int,
                customName: String? = nil,
                isPinned: Bool = false,
                selectionCount: Int = 0,
                markerColorHex: String? = nil,
                tabGroupID: UUID? = nil,
                launchSettingsOverride: TerminalLaunchSettingsOverride = .init(),
                contextSessionIndex: Int? = nil
            ) {
                self.layout = layout
                self.focusedPaneIndex = focusedPaneIndex
                self.customName = customName
                self.isPinned = isPinned
                self.selectionCount = selectionCount
                self.markerColorHex = markerColorHex
                self.tabGroupID = tabGroupID
                self.launchSettingsOverride = launchSettingsOverride
                self.contextSessionIndex = contextSessionIndex
            }

            enum CodingKeys: String, CodingKey {
                case layout, focusedPaneIndex, customName, isPinned, selectionCount, markerColorHex, tabGroupID
                case launchSettingsOverride
                case contextSessionIndex, columns, focusedColumn, focusedRow
            }

            init(from decoder: any Decoder) throws {
                if let container = try? decoder.container(keyedBy: CodingKeys.self),
                    container.contains(.layout)
                {
                    layout = try container.decode(LayoutSnapshot.self, forKey: .layout)
                    focusedPaneIndex =
                        (try? container.decode(Int.self, forKey: .focusedPaneIndex)) ?? 0
                    customName = try? container.decode(String.self, forKey: .customName)
                    isPinned = (try? container.decode(Bool.self, forKey: .isPinned)) ?? false
                    selectionCount = max(0, (try? container.decode(Int.self, forKey: .selectionCount)) ?? 0)
                    markerColorHex = try? container.decode(String.self, forKey: .markerColorHex)
                    tabGroupID = try? container.decode(UUID.self, forKey: .tabGroupID)
                    launchSettingsOverride =
                        (try? container.decode(
                            TerminalLaunchSettingsOverride.self,
                            forKey: .launchSettingsOverride
                        )) ?? .init()
                    contextSessionIndex = try? container.decode(
                        Int.self, forKey: .contextSessionIndex
                    )
                    return
                }
                if let container = try? decoder.container(keyedBy: CodingKeys.self),
                    let columns = try? container.decode(
                        [ColumnSnapshot].self, forKey: .columns
                    ), !columns.isEmpty
                {
                    let nonEmptyColumns = columns.filter { !$0.panes.isEmpty }
                    guard !nonEmptyColumns.isEmpty else {
                        throw DecodingError.dataCorruptedError(
                            forKey: .columns,
                            in: container,
                            debugDescription: "A pane layout must contain at least one pane"
                        )
                    }
                    let focusedColumn =
                        (try? container.decode(Int.self, forKey: .focusedColumn)) ?? 0
                    let focusedRow =
                        (try? container.decode(Int.self, forKey: .focusedRow)) ?? 0
                    layout = Self.layout(from: nonEmptyColumns)
                    let clampedColumn = min(max(0, focusedColumn), columns.count - 1)
                    focusedPaneIndex =
                        columns[..<clampedColumn]
                        .reduce(0) { $0 + $1.panes.count }
                        + min(
                            max(0, focusedRow),
                            max(0, columns[clampedColumn].panes.count - 1)
                        )
                    customName = try? container.decode(String.self, forKey: .customName)
                    isPinned = false
                    markerColorHex = try? container.decode(String.self, forKey: .markerColorHex)
                    tabGroupID = nil
                    launchSettingsOverride = .init()
                    contextSessionIndex = nil
                    return
                }
                // Legacy: the tab was a single content enum. Wrap it in a
                // one-pane layout.
                let content = try PaneContentSnapshot(from: decoder)
                layout = .pane(PaneSnapshot(content: content, weight: 1))
                focusedPaneIndex = 0
                customName = nil
                isPinned = false
                markerColorHex = nil
                tabGroupID = nil
                launchSettingsOverride = .init()
                contextSessionIndex = nil
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                try container.encode(layout, forKey: .layout)
                try container.encode(focusedPaneIndex, forKey: .focusedPaneIndex)
                try container.encodeIfPresent(customName, forKey: .customName)
                if isPinned {
                    try container.encode(true, forKey: .isPinned)
                }
                if selectionCount > 0 { try container.encode(selectionCount, forKey: .selectionCount) }
                try container.encodeIfPresent(markerColorHex, forKey: .markerColorHex)
                try container.encodeIfPresent(tabGroupID, forKey: .tabGroupID)
                if launchSettingsOverride != .init() {
                    try container.encode(
                        launchSettingsOverride, forKey: .launchSettingsOverride
                    )
                }
                try container.encodeIfPresent(
                    contextSessionIndex, forKey: .contextSessionIndex
                )
            }

            /// Converts the former row-of-columns layout to an equivalent
            /// recursive tree so existing saved sessions continue to restore.
            private static func layout(from columns: [ColumnSnapshot]) -> LayoutSnapshot {
                let columnLayouts = columns.map { column in
                    (
                        node: stack(
                            column.panes.map { (.pane($0), $0.weight) },
                            axis: .vertical
                        ),
                        weight: column.weight
                    )
                }
                return stack(
                    columnLayouts.map { ($0.node, $0.weight) },
                    axis: .horizontal
                )
            }

            /// Builds a binary tree that preserves an n-item weighted stack.
            private static func stack(
                _ nodes: [(LayoutSnapshot, Double)], axis: PaneSplitAxis
            ) -> LayoutSnapshot {
                precondition(!nodes.isEmpty)
                guard nodes.count > 1 else { return nodes[0].0 }
                let firstWeight = max(0, nodes[0].1)
                let remainingWeight = nodes.dropFirst().reduce(0) {
                    $0 + max(0, $1.1)
                }
                let total = firstWeight + remainingWeight
                let fraction =
                    total > 0
                    ? firstWeight / total
                    : 1 / Double(nodes.count)
                return .split(
                    axis: axis,
                    fraction: fraction,
                    first: nodes[0].0,
                    second: stack(Array(nodes.dropFirst()), axis: axis)
                )
            }
        }

        var customName: String?
        /// Fixed projects stay before regular projects. Older snapshots omit
        /// this field and decode as unpinned.
        var isPinned = false
        var selectionCount = 0
        var notificationsMuted = false
        /// Opaque sRGB marker color; optional for pre-color snapshots.
        var markerColorHex: String?
        /// User-pinned project directory; nil when the directory is
        /// automatic (the closest git repository, never persisted).
        /// Optional so older snapshots still decode.
        var customDirectory: String?
        var lastSessionDirectory: String?
        /// The sidebar project group this project belongs to; nil when
        /// ungrouped. Optional so snapshots written before grouping existed
        /// still decode.
        var groupID: UUID?
        var conversationHistoryProjectID: UUID?
        var tabGroups: [SessionTabGroup] = []
        /// Project values inherited by newly created terminals. Empty settings
        /// are omitted while decoding still accepts snapshots that lack them.
        var launchSettings = TerminalLaunchSettings()
        /// Local by default so snapshots written before remote projects existed
        /// continue to restore without custom decoding.
        var location: ProjectLocation?
        var tabs: [TabSnapshot]
        var selectedTabIndex: Int?

        enum CodingKeys: String, CodingKey {
            case customName, isPinned, selectionCount, notificationsMuted, markerColorHex, customDirectory, lastSessionDirectory, groupID,
                conversationHistoryProjectID,
                tabGroups, launchSettings,
                location, tabs, selectedTabIndex
        }

        init(
            customName: String?,
            isPinned: Bool = false,
            selectionCount: Int = 0,
            notificationsMuted: Bool = false,
            markerColorHex: String? = nil,
            customDirectory: String?,
            lastSessionDirectory: String? = nil,
            groupID: UUID? = nil,
            conversationHistoryProjectID: UUID? = nil,
            tabGroups: [SessionTabGroup] = [],
            launchSettings: TerminalLaunchSettings = .init(),
            location: ProjectLocation? = nil,
            tabs: [TabSnapshot],
            selectedTabIndex: Int?
        ) {
            self.customName = customName
            self.isPinned = isPinned
            self.selectionCount = selectionCount
            self.notificationsMuted = notificationsMuted
            self.markerColorHex = markerColorHex
            self.customDirectory = customDirectory
            self.lastSessionDirectory = lastSessionDirectory
            self.groupID = groupID
            self.conversationHistoryProjectID = conversationHistoryProjectID
            self.tabGroups = tabGroups
            self.launchSettings = launchSettings
            self.location = location
            self.tabs = tabs
            self.selectedTabIndex = selectedTabIndex
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            customName = try container.decodeIfPresent(String.self, forKey: .customName)
            isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
            selectionCount = max(0, (try? container.decode(Int.self, forKey: .selectionCount)) ?? 0)
            notificationsMuted = try container.decodeIfPresent(Bool.self, forKey: .notificationsMuted) ?? false
            markerColorHex = try container.decodeIfPresent(String.self, forKey: .markerColorHex)
            customDirectory = try container.decodeIfPresent(
                String.self, forKey: .customDirectory
            )
            lastSessionDirectory = try container.decodeIfPresent(String.self, forKey: .lastSessionDirectory)
            groupID = try container.decodeIfPresent(UUID.self, forKey: .groupID)
            conversationHistoryProjectID = try container.decodeIfPresent(UUID.self, forKey: .conversationHistoryProjectID)
            tabGroups = try container.decodeIfPresent([SessionTabGroup].self, forKey: .tabGroups) ?? []
            launchSettings =
                try container.decodeIfPresent(
                    TerminalLaunchSettings.self, forKey: .launchSettings
                ) ?? .init()
            location = try container.decodeIfPresent(
                ProjectLocation.self, forKey: .location
            )
            tabs = try container.decode([TabSnapshot].self, forKey: .tabs)
            selectedTabIndex = try container.decodeIfPresent(
                Int.self, forKey: .selectedTabIndex
            )
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(customName, forKey: .customName)
            if isPinned {
                try container.encode(true, forKey: .isPinned)
            }
            if selectionCount > 0 { try container.encode(selectionCount, forKey: .selectionCount) }
            if notificationsMuted { try container.encode(true, forKey: .notificationsMuted) }
            try container.encodeIfPresent(markerColorHex, forKey: .markerColorHex)
            try container.encodeIfPresent(customDirectory, forKey: .customDirectory)
            try container.encodeIfPresent(lastSessionDirectory, forKey: .lastSessionDirectory)
            try container.encodeIfPresent(groupID, forKey: .groupID)
            try container.encodeIfPresent(conversationHistoryProjectID, forKey: .conversationHistoryProjectID)
            if !tabGroups.isEmpty { try container.encode(tabGroups, forKey: .tabGroups) }
            if launchSettings != .init() {
                try container.encode(launchSettings, forKey: .launchSettings)
            }
            try container.encodeIfPresent(location, forKey: .location)
            try container.encode(tabs, forKey: .tabs)
            try container.encodeIfPresent(selectedTabIndex, forKey: .selectedTabIndex)
        }
    }

    var projects: [ProjectSnapshot]
    var selectedProjectIndex: Int?
    /// Top-level project/group rows in sidebar order. Project indexes refer to
    /// `projects`; nil preserves the pre-mixed-order layout during migration.
    var sidebarOrder: [SidebarItemSnapshot]? = nil
    /// Sidebar layout. Optional so snapshots written before these were
    /// captured still decode; nil leaves the window at its defaults.
    var isLeftSidebarVisible: Bool?
    var isRightPanelVisible: Bool?
    var rightPanelTab: RightPanel?
}

/// Persisted top level: one `SessionSnapshot` per open window, in
/// window-creation order.
private struct AppSnapshot: Codable {
    var windows: [SessionSnapshot]
}

enum SessionStore {
    private static let key = "sessionSnapshot"
    private static let quickTerminalKey = "quickTerminalWorkspace"

    static func saveQuickTerminalWorkspace(_ snapshot: SessionSnapshot.ProjectSnapshot.TabSnapshot?) {
        UserDefaults.standard.set(snapshot.flatMap { try? JSONEncoder().encode($0) }, forKey: quickTerminalKey)
    }

    static func loadQuickTerminalWorkspace() -> SessionSnapshot.ProjectSnapshot.TabSnapshot? {
        UserDefaults.standard.data(forKey: quickTerminalKey).flatMap {
            try? JSONDecoder().decode(SessionSnapshot.ProjectSnapshot.TabSnapshot.self, from: $0)
        }
    }

    static func save(_ windows: [SessionSnapshot]) {
        guard let data = try? JSONEncoder().encode(AppSnapshot(windows: windows)) else { return }
        UserDefaults.standard.set(data, forKey: key)
    }

    static func load() -> [SessionSnapshot] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        if let app = try? JSONDecoder().decode(AppSnapshot.self, from: data) {
            return app.windows
        }
        // Pre-multi-window format: the snapshot of a single window.
        if let single = try? JSONDecoder().decode(SessionSnapshot.self, from: data) {
            return [single]
        }
        return []
    }
}
