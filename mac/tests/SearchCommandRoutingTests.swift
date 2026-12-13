import Foundation

@MainActor
final class FindTarget {
    var actions: [FindAction] = []
    var find: FindTarget { self }
    func perform(_ action: FindAction) { actions.append(action) }
    func performFindAction(_ action: FindAction) { perform(action) }
}

@MainActor
enum Content {
    case session(FindTarget), file(FindTarget), browser(FindTarget), diff
}

struct EditorState {
    var selectionLocation: Int?
    var selectionLength = 0
    var revealSelection = false
}

@MainActor
final class Project {
    var focusedContent: Content?
    var opened: [(path: String, state: EditorState?)] = []
    func openFile(_ path: String, editorState: EditorState? = nil) { opened.append((path, editorState)) }
}

@MainActor
final class FileContentSearchModel {
    struct Match { let path: String; let line: Int }
    var rootPath = "/fixture"
    var resultRevision = 0
    static var pendingRead: CheckedContinuation<Int?, Never>?

    static func lineStartLocation(line: Int, filePath: String) async -> Int? {
        await withCheckedContinuation { pendingRead = $0 }
    }
}

@MainActor
final class TerminalManager {
    var selectedProject: Project?
    let fileContentSearch = FileContentSearchModel()
}

@main
@MainActor
struct SearchCommandRoutingTests {
    static func main() async throws {
        let manager = TerminalManager()
        let project = Project()
        manager.selectedProject = project
        let commands: [(FindAction, AppCommand)] = [
            (.show, .find), (.replace, .findAndReplace), (.next, .findNext),
            (.previous, .findPrevious), (.useSelection, .useSelectionForFind),
        ]
        for kind in 0 ..< 3 {
            for (action, command) in commands {
                let target = FindTarget()
                project.focusedContent = kind == 0 ? .session(target) : kind == 1 ? .file(target) : .browser(target)
                manager.performFindAction(action)
                precondition(target.actions.count == 1)
                AppSettings.shared.setCommandEnabled(false, for: command)
                manager.performFindAction(action)
                precondition(target.actions.count == 1)
                manager.performFindAction(.hide)
                precondition(target.actions.last == .hide)
                AppSettings.shared.setCommandEnabled(true, for: command)
                manager.performFindAction(action)
                precondition(target.actions.count == 3)
            }
        }
        print("PASS all five Find commands guard terminal, file, and browser routing; hide remains available")

        let routing = RightSidebarRouting(manager)
        let match = FileContentSearchModel.Match(path: "result.txt", line: 2)
        for command in [AppCommand.searchFileContents, .openFile] {
            AppSettings.shared.setCommandEnabled(false, for: command)
            routing.open(match)
            await settle()
            precondition(FileContentSearchModel.pendingRead == nil && project.opened.isEmpty)
            AppSettings.shared.setCommandEnabled(true, for: command)
            routing.open(match)
            await waitForRead()
            AppSettings.shared.setCommandEnabled(false, for: command)
            FileContentSearchModel.pendingRead?.resume(returning: 42)
            FileContentSearchModel.pendingRead = nil
            await settle()
            precondition(project.opened.isEmpty)
            AppSettings.shared.setCommandEnabled(true, for: command)
        }
        print("PASS disabled search and Open File guard both sides of the suspended file read")
        routing.open(match)
        await waitForRead()
        AppSettings.shared.setCommandEnabled(false, for: .searchFileContents)
        manager.fileContentSearch.resultRevision += 1
        AppSettings.shared.setCommandEnabled(true, for: .searchFileContents)
        FileContentSearchModel.pendingRead?.resume(returning: 42)
        FileContentSearchModel.pendingRead = nil
        await settle()
        precondition(project.opened.isEmpty)
        print("PASS disable and enable cannot revive an earlier result-open task")
        for location in [Int?(42), nil] {
            routing.open(match)
            await waitForRead()
            FileContentSearchModel.pendingRead?.resume(returning: location)
            FileContentSearchModel.pendingRead = nil
            await settle()
            precondition(project.opened.last?.path == "/fixture/result.txt")
            precondition(project.opened.last?.state?.selectionLocation == location)
        }
        precondition(project.opened.count == 2)
        print("PASS enabled routing keeps line reveals and unreadable-file fallback")
    }

    private static func waitForRead() async {
        for _ in 0 ..< 1_000 {
            if FileContentSearchModel.pendingRead != nil { return }
            await Task.yield()
        }
        preconditionFailure("The production routing did not start its file read")
    }

    private static func settle() async {
        try? await Task.sleep(for: .milliseconds(10))
    }
}
