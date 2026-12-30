import AppKit
import Combine
import Foundation

@MainActor final class TerminalSession: ObservableObject {
    nonisolated let id = UUID()
    let title: String
    var isBroadcastWritable = true

    init(_ title: String) { self.title = title }
}

enum AppCommand: String { case broadcastInput }
@MainActor final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    @Published var disabledCommands: Set<AppCommand> = []
    func isCommandEnabled(_ command: AppCommand) -> Bool { !disabledCommands.contains(command) }
}
enum TerminalReadOnlyController { static let didChange = Notification.Name("fixture.readOnlyDidChange") }
enum TerminalBroadcastController { static let eligibilityDidChange = Notification.Name("fixture.broadcastEligibilityDidChange") }

@MainActor final class FileTab: ObservableObject {
    nonisolated let id = UUID()
    let name = "file.txt"
    @Published var path = "/fixture/file.txt"
    @Published var isDirty = false
    var text = ""
    var saveError: String?
    let isRemote = false
    let draftID = UUID()
    func save() -> Bool { true }
    func saveAndWait() async -> Bool { true }
    func discardDraftBackup() {}
}

@MainActor final class BrowserTab {
    nonisolated let id = UUID()
    let title = "Browser"
}

@MainActor final class DiffTab {
    nonisolated let id = UUID()
    let title = "Diff"
    let path = "/fixture/diff.txt"
    let isDirty = false
    let unsavedText: String? = nil
    let saveError: String? = nil
    let draftID = UUID()
    func save() -> Bool { true }
    func discardDraftBackup() {}
}

struct ProjectTabMarkerColor {}
struct TerminalLaunchSettingsOverride: Equatable { var initializationCommand = "" }

@MainActor final class ZshellAutomationEventHub {
    static let shared = ZshellAutomationEventHub()
    var depth = 0
    func beginTopologyChange() { depth += 1 }
    func endTopologyChange() { depth -= 1 }
    func topologyChanged() {}
}

@MainActor final class Project: ObservableObject {
    var tabs: [PaneTab] = []
    var selectedTabID: UUID?
    var sessionObservations: [UUID: AnyCancellable] = [:]
    var tabObservations: [UUID: AnyCancellable] = [:]
    var selectedTab: PaneTab? { tabs.first { $0.id == selectedTabID } }
    var focusedContent: PaneContent? { selectedTab?.focusedContent }
    var sessions: [TerminalSession] { tabs.flatMap(\.sessions) }

    func add(_ tab: PaneTab) {
        register(tab)
        tabs.append(tab)
        for session in tab.sessions {
            sessionObservations[session.id] = session.objectWillChange.sink { _ in }
        }
        selectedTabID = tab.id
    }
}

@main struct PaneExtractionContextTests {
    @MainActor static func main() {
        var checks = 0
        var failures = 0
        func check(_ condition: Bool, _ name: String) {
            checks += 1
            print("\(condition ? "PASS" : "FAIL") \(name)")
            if !condition { failures += 1 }
        }
        func fixture() -> (Project, TerminalSession, TerminalSession, PaneTab) {
            let project = Project()
            let unrelated = TerminalSession("project-A")
            let working = TerminalSession("project-B")
            project.add(PaneTab(content: .session(unrelated)))
            let source = PaneTab(content: .session(working))
            source.split(Pane(content: .file(FileTab())), toward: .right)
            project.add(source)
            return (project, unrelated, working, source)
        }

        for hasExistingContext in [false, true] {
            let (project, unrelated, working, source) = fixture()
            if hasExistingContext { source.contextSession = unrelated }
            source.isPinned = true
            source.tabGroupID = UUID()
            source.launchSettingsOverride.initializationCommand = "fixture"
            source.isZoomed = true
            let originalPanes = source.allPanes
            let terminalPane = originalPanes[0]
            let filePane = originalPanes[1]
            if hasExistingContext { source.focusedPaneID = terminalPane.id }
            check(project.selectedSession === working, "editor follows its own terminal before extraction (context=\(hasExistingContext))")
            let detached = project.extractPaneAsAdjacentTab(terminalPane.id, from: source.id)!
            check(detached.sessions.first === working, "extraction preserves the terminal object")
            check(detached.allPanes[0].id == terminalPane.id && source.allPanes[0].id == filePane.id, "extraction preserves both pane IDs")
            check(source.focusedPaneID == filePane.id && !source.isZoomed, "source keeps valid focus and leaves zoom")
            check(
                detached.isPinned && detached.tabGroupID == source.tabGroupID
                    && detached.launchSettingsOverride == source.launchSettingsOverride, "extracted tab retains its settings")
            check(project.selectedTabID == detached.id && project.tabs[2] === detached, "extracted tab is selected beside the source")
            project.selectedTabID = source.id
            check(
                source.contextSession === working,
                "last extracted terminal replaces missing or unrelated context (context=\(hasExistingContext))")
            check(project.selectedSession === working, "original editor still follows project-B (context=\(hasExistingContext))")

            let destination = Project()
            project.sessionObservations[working.id] = nil
            project.tabs.removeAll { $0 === detached }
            destination.add(detached)
            check(project.selectedSession === unrelated, "context moved to another project is ignored")
        }

        for hasExistingContext in [false, true] {
            let (project, unrelated, working, source) = fixture()
            let sibling = TerminalSession("project-C")
            source.split(Pane(content: .session(sibling)), toward: .bottom)
            project.sessionObservations[sibling.id] = sibling.objectWillChange.sink { _ in }
            if hasExistingContext { source.contextSession = unrelated }
            let terminalPaneID = source.paneID(forContent: working.id)!
            _ = project.extractPaneAsAdjacentTab(terminalPaneID, from: source.id)
            project.selectedTabID = source.id
            check(
                hasExistingContext ? source.contextSession === unrelated : source.contextSession == nil,
                "extracting one of several terminals preserves existing context (context=\(hasExistingContext))")
            check(project.selectedSession === sibling && source.sessions.count == 1, "remaining terminal takes precedence")
        }

        do {
            let (project, unrelated, working, source) = fixture()
            source.contextSession = unrelated
            let filePane = source.allPanes[1]
            let detached = project.extractPaneAsAdjacentTab(filePane.id, from: source.id)!
            check(
                source.sessions.first === working && source.contextSession === unrelated,
                "file extraction leaves source terminal and context unchanged")
            check(
                detached.contextSession === unrelated && project.selectedSession === unrelated,
                "file extraction preserves its existing context")
            check(detached.allPanes[0].content.id == filePane.content.id, "file extraction preserves the file object")
        }

        do {
            let (project, _, working, source) = fixture()
            let filePane = source.allPanes[1]
            let detached = project.extractPaneAsAdjacentTab(filePane.id, from: source.id)!
            check(
                detached.contextSession === working && project.selectedSession === working,
                "file extraction without context uses source terminal")
        }

        do {
            let project = Project()
            let working = TerminalSession("project-B")
            let source = PaneTab(content: .file(FileTab()))
            source.contextSession = working
            source.split(Pane(content: .file(FileTab())), toward: .right)
            project.add(PaneTab(content: .session(working)))
            project.add(source)
            let detached = project.extractPaneAsAdjacentTab(source.focusedPaneID, from: source.id)!
            check(source.contextSession === working && detached.contextSession === working, "file-only split preserves both contexts")
        }

        do {
            let (project, unrelated, _, source) = fixture()
            source.contextSession = unrelated
            let originalPanes = source.allPanes.map(\.id)
            let originalSelection = project.selectedTabID
            check(project.extractPaneAsAdjacentTab(UUID(), from: source.id) == nil, "unknown pane is rejected")
            check(project.extractPaneAsAdjacentTab(source.focusedPaneID, from: UUID()) == nil, "unknown tab is rejected")
            let single = project.tabs[0]
            check(project.extractPaneAsAdjacentTab(single.focusedPaneID, from: single.id) == nil, "single pane extraction is rejected")
            check(
                source.allPanes.map(\.id) == originalPanes && project.selectedTabID == originalSelection
                    && source.contextSession === unrelated && project.tabs.count == 2,
                "invalid extraction leaves layout, selection and context intact")
            source.split(Pane(content: .diff(DiffTab())), toward: .bottom)
            let diffPaneID = source.focusedPaneID
            check(project.extractPaneAsAdjacentTab(diffPaneID, from: source.id) == nil, "diff extraction is rejected")
            check(source.allPanes.count == 3 && source.contextSession === unrelated, "rejected diff leaves context unchanged")
        }

        do {
            let (project, _, working, source) = fixture()
            let detached = project.extractPaneAsAdjacentTab(source.allPanes[0].id, from: source.id)!
            var changes = 0
            let observation = project.objectWillChange.sink { changes += 1 }
            detached.customName = "Renamed"
            check(changes == 1 && project.tabObservations[source.id] != nil, "both tabs retain production change forwarding")
            withExtendedLifetime(observation) {}
            check(project.sessions.contains { $0 === working }, "context still refers to a live project terminal")
        }

        var retainedEditor: PaneTab?
        weak var releasedSession: TerminalSession?
        do {
            let (project, _, working, source) = fixture()
            retainedEditor = source
            releasedSession = working
            _ = project.extractPaneAsAdjacentTab(source.allPanes[0].id, from: source.id)
            project.tabs.removeAll { $0 !== source }
            project.sessionObservations[working.id] = nil
        }
        check(releasedSession == nil && retainedEditor?.contextSession == nil, "editor context does not retain a closed terminal")

        check(ZshellAutomationEventHub.shared.depth == 0, "every extraction balances topology notifications")
        print("PANE_EXTRACTION_CONTEXT checks=\(checks) failures=\(failures)")
        if failures > 0 { exit(1) }
    }
}
