import AppKit
import Foundation

extension TerminalManager {
    private enum WorktreeLifecycle {
        static var removingPaths = Set<String>()
        static var closingSessions = Set<UUID>()
        static var creatingProjects = Set<UUID>()
    }

    static func isRemovingWorktree(containing directory: String) -> Bool {
        WorktreeLifecycle.removingPaths.contains { SessionWorktreeService.contains(directory, in: $0) }
    }

    static func worktreeIsInUse(_ path: String, excluding sessionID: UUID? = nil) -> Bool {
        worktreeIsInUse(path, excludingSessionIDs: Set(sessionID.map { [$0] } ?? []), excludingPendingSessionID: sessionID)
    }

    private static func worktreeIsInUse(
        _ path: String, excludingSessionIDs: Set<UUID>, excludingPendingSessionID: UUID? = nil
    ) -> Bool {
        let sessions =
            automationManagers.flatMap(\.projects).flatMap(\.sessions)
            + GlobalTerminalOverlay.shared.allSessions
        return sessions.contains { session in
            guard !excludingSessionIDs.contains(session.id) else { return false }
            return session.worktree?.path == path
                || SessionWorktreeService.contains(session.currentDirectoryPath, in: path)
                || session.foregroundDirectoryPath.map { SessionWorktreeService.contains($0, in: path) } == true
        } || GlobalTerminalOverlay.shared.pendingSessionsUseWorktree(path, excluding: excludingPendingSessionID)
    }

    static func removeWorktreeFromGitPanel(_ worktree: SessionWorktree) async throws {
        guard WorktreeLifecycle.removingPaths.insert(worktree.path).inserted else {
            throw SessionWorktreeError(message: String(localized: "The worktree is being removed. Try again after cleanup finishes."))
        }
        defer { WorktreeLifecycle.removingPaths.remove(worktree.path) }
        try await SessionWorktreeService().remove(worktree, requireMerged: false) {
            await MainActor.run { worktreeIsInUse(worktree.path) }
        }
    }

    func worktreeSourceDirectory(for project: Project) -> String {
        project.selectedSession?.foregroundDirectoryPath
            ?? project.selectedSession?.currentDirectoryPath
            ?? project.customDirectory
            ?? FileManager.default.homeDirectoryForCurrentUser.path
    }

    func promptForWorktreeSession(in project: Project? = nil) {
        guard let project = project ?? selectedProject, !project.isRemote else { NSSound.beep(); return }
        Task { @MainActor in
            await NewWorktreeSessionController.present(manager: self, project: project)
        }
    }

    func newWorktreeSession(
        in project: Project, branch: String, directory: String? = nil,
        sourceDirectory: String? = nil, base: SessionWorktreeService.Base = .repositoryDefault,
        expectedHead: String? = nil, commandArguments: [String]? = nil,
        environmentPath: String? = nil, focus: Bool = true,
        approvedSetup: SessionWorktreeSetup.Approval? = nil,
        approvedCopy: SessionWorktreeFileCopy.Approval? = nil,
        onCopyReport: (@MainActor (SessionWorktreeFileCopy.ExecutionReport) -> Void)? = nil
    ) async throws -> TerminalSession {
        guard projects.contains(where: { $0 === project }), !project.isRemote else {
            throw SessionWorktreeError(message: String(localized: "Choose an open local project for the worktree session."))
        }
        if let approvedSetup, let approvedCopy, approvedSetup.target != approvedCopy.target {
            throw SessionWorktreeError(
                message: String(localized: "The worktree target changed. Review the copy list and try again."))
        }
        let approvedTarget = approvedSetup?.target ?? approvedCopy?.target
        guard WorktreeLifecycle.creatingProjects.insert(project.id).inserted else {
            throw SessionWorktreeError(message: String(localized: "A worktree session is already being created in this project."))
        }
        defer { WorktreeLifecycle.creatingProjects.remove(project.id) }
        let service = SessionWorktreeService()
        let worktree = try await service.create(
            in: sourceDirectory ?? worktreeSourceDirectory(for: project), branch: branch,
            at: directory, base: base, expectedHead: expectedHead, approvedSetupTarget: approvedTarget
        )
        var session: TerminalSession?
        var didCopyFiles = false
        do {
            let setupLaunch: SessionWorktreeSetup.Launch?
            if let approvedTarget {
                let identity = try await service.validateSetupCheckout(worktree, target: approvedTarget)
                if let approvedCopy {
                    // Copy approved local ignored files before starting setup or the shell
                    // so setup scripts and the initial prompt see them immediately.
                    let report = try await Task.detached(priority: .userInitiated) {
                        try SessionWorktreeFileCopy.execute(approvedCopy, into: worktree, destinationIdentity: identity)
                    }.value
                    didCopyFiles = report.copiedCount > 0
                    onCopyReport?(report)
                }
                if let approvedSetup {
                    setupLaunch = .init(approval: approvedSetup, worktree: worktree, directoryIdentity: identity)
                } else {
                    setupLaunch = nil
                }
            } else {
                setupLaunch = nil
            }
            guard projects.contains(where: { $0 === project }) else {
                throw SessionWorktreeError(message: String(localized: "The project closed before the worktree session could start."))
            }
            session = project.newSession(
                directory: worktree.path, commandArguments: commandArguments,
                environmentPath: environmentPath, tabTitle: branch, worktree: worktree,
                worktreeSetup: setupLaunch, focus: focus)
            guard let session else {
                throw SessionWorktreeError(message: String(localized: "The worktree is being removed. Try again after cleanup finishes."))
            }
            if focus { selectedProjectID = project.id }
            guard await session.waitUntilStarted(), projects.contains(where: { $0 === project }),
                project.sessions.contains(where: { $0.id == session.id })
            else {
                throw SessionWorktreeError(message: String(localized: "The terminal could not start in the worktree."))
            }
            return session
        } catch {
            // A launched setup or copied local files may already have modified the
            // checkout, even if the shell fails to report ready.
            if didCopyFiles || (approvedSetup != nil && session != nil) {
                throw SessionWorktreeError(
                    message: String(localized: "\(error.localizedDescription) The worktree was kept at \(worktree.path)."))
            }
            let reserved = WorktreeLifecycle.removingPaths.insert(worktree.path).inserted
            defer { if reserved { WorktreeLifecycle.removingPaths.remove(worktree.path) } }
            var stopped = true
            if let session {
                project.closeContent(.session(session), confirmWorktree: false, recordClosedSession: false)
                stopped = await session.waitUntilTerminated()
            }
            var removed = false
            if reserved, stopped {
                removed = await service.rollback(worktree) {
                    await MainActor.run { Self.worktreeIsInUse(worktree.path) }
                }
            }
            if !removed {
                throw SessionWorktreeError(
                    message: String(localized: "\(error.localizedDescription) The worktree was kept at \(worktree.path)."))
            }
            throw error
        }
    }

    func openWorktreeSession(at path: String) {
        guard let project = selectedProject, !project.isRemote else { NSSound.beep(); return }
        Task { @MainActor in
            do {
                let association = try await SessionWorktreeService().association(at: path, sourceDirectory: path)
                guard projects.contains(where: { $0 === project }) else { return }
                project.newSession(directory: association.path, worktree: association)
            } catch {
                // The primary checkout has no removable association but remains
                // an ordinary terminal target in the existing Git panel.
                if FileManager.default.fileExists(atPath: path) {
                    project.newSession(directory: path)
                } else {
                    await showWorktreeError(error, in: presentationWindow)
                }
            }
        }
    }

    /// Whole-project closes collect these choices before ending any session.
    /// Nil means cancellation; true requests removal of the worktree.
    func confirmCloseWorktreeSession(
        _ session: TerminalSession, in project: Project, closingSessions: [TerminalSession] = []
    ) async -> Bool? {
        guard WorktreeLifecycle.closingSessions.insert(session.id).inserted else { return nil }
        defer { WorktreeLifecycle.closingSessions.remove(session.id) }
        let related = closingSessions.filter { $0.worktree?.path == session.worktree?.path }
        let excluded = related.last === session ? Set(related.map(\.id)) : []
        return await worktreeCloseChoice(session, in: project, excludingSessionIDs: excluded)
    }

    private func worktreeCloseChoice(
        _ session: TerminalSession, in project: Project, excludingSessionIDs: Set<UUID> = []
    ) async -> Bool? {
        guard AppSettings.shared.confirmWorktreeOnClose, let worktree = session.worktree else { return false }
        var refusal: String?
        do { refusal = try await SessionWorktreeService().inspect(worktree).refusal } catch { refusal = error.localizedDescription }
        let excluded = excludingSessionIDs.intersection(Set(project.sessions.map(\.id))).union([session.id])
        if Self.worktreeIsInUse(worktree.path, excludingSessionIDs: excluded) {
            refusal = String(localized: "Other open sessions still use this worktree. Close them before removing it.")
        }
        guard projects.contains(where: { $0 === project }), project.sessions.contains(where: { $0.id == session.id }),
            let host = AppWindowPresentation.hostWindow(relativeTo: presentationWindow),
            host.attachedSheet == nil
        else { return nil }
        let alert = NSAlert()
        alert.messageText = String(localized: "Close Session in Worktree?")
        let detail = String(localized: "\(worktree.path)\nThe Git branch will be kept.")
        alert.informativeText = refusal.map { detail + "\n\n" + $0 } ?? detail
        alert.addButton(withTitle: String(localized: "Keep Worktree"))
        let remove = alert.addButton(withTitle: String(localized: "Remove Worktree"))
        remove.isEnabled = refusal == nil
        let cancel = alert.addButton(withTitle: String(localized: "Cancel"))
        cancel.keyEquivalent = "\u{1b}"
        let response = await alert.beginSheetModal(for: host)
        guard response == .alertFirstButtonReturn || response == .alertSecondButtonReturn,
            project.sessions.contains(where: { $0.id == session.id })
        else { return nil }
        return response == .alertSecondButtonReturn
    }

    func closeApprovedWorktreeSessions(
        _ choices: [(session: TerminalSession, removeWorktree: Bool)], in project: Project
    ) async throws {
        for choice in choices where project.sessions.contains(where: { $0 === choice.session }) {
            let related = choices.filter { $0.session.worktree?.path == choice.session.worktree?.path }
            let last = related.last { item in project.sessions.contains { $0 === item.session } }
            let remove = last?.session === choice.session && related.last?.removeWorktree == true
            if remove {
                // Earlier sessions must finish releasing the checkout before its last user removes it.
                for previous in related where previous.session !== choice.session {
                    guard !Self.automationManagers.flatMap(\.projects).flatMap(\.sessions).contains(where: { $0 === previous.session })
                    else {
                        throw SessionWorktreeError(
                            message: String(localized: "Other open sessions still use this worktree. Close them before removing it."))
                    }
                    guard await previous.session.waitUntilTerminated() else {
                        throw SessionWorktreeError(message: String(localized: "The session is still stopping. Its worktree was kept."))
                    }
                }
            }
            _ = try await closeWorktreeSession(choice.session, in: project, removeWorktree: remove)
        }
    }

    @discardableResult
    func requestCloseWorktreeSession(_ session: TerminalSession, in project: Project) async -> Bool {
        guard !UnsavedChangesConfirmation.isPending,
            WorktreeLifecycle.closingSessions.insert(session.id).inserted
        else { return false }
        defer { WorktreeLifecycle.closingSessions.remove(session.id) }
        guard let removeWorktree = await worktreeCloseChoice(session, in: project) else { return false }
        do {
            _ = try await closeWorktreeSession(session, in: project, removeWorktree: removeWorktree)
            return true
        } catch {
            await showWorktreeError(error, in: presentationWindow)
            return !project.sessions.contains(where: { $0.id == session.id })
        }
    }

    @discardableResult
    func closeWorktreeSession(_ session: TerminalSession, in project: Project, removeWorktree: Bool) async throws -> Bool {
        guard projects.contains(where: { $0 === project }), project.sessions.contains(where: { $0.id == session.id }) else {
            throw SessionWorktreeError(message: String(localized: "The selected session is no longer available."))
        }
        guard removeWorktree else {
            project.closeContent(.session(session), confirmWorktree: false)
            return false
        }
        guard let worktree = session.worktree else {
            throw SessionWorktreeError(message: String(localized: "This session has no associated worktree."))
        }
        guard WorktreeLifecycle.removingPaths.insert(worktree.path).inserted else {
            throw SessionWorktreeError(message: String(localized: "The worktree is being removed. Try again after cleanup finishes."))
        }
        defer { WorktreeLifecycle.removingPaths.remove(worktree.path) }
        let service = SessionWorktreeService()
        let inspection = try await service.inspect(worktree)
        if let refusal = inspection.refusal { throw SessionWorktreeError(message: refusal) }
        guard !Self.worktreeIsInUse(worktree.path, excluding: session.id) else {
            throw SessionWorktreeError(
                message: String(localized: "Other open sessions still use this worktree. Close them before removing it."))
        }
        project.closeContent(.session(session), confirmWorktree: false)
        guard await session.waitUntilTerminated() else {
            throw SessionWorktreeError(message: String(localized: "The session is still stopping. Its worktree was kept."))
        }
        do {
            try await service.remove(worktree, expected: inspection) {
                await MainActor.run { Self.worktreeIsInUse(worktree.path) }
            }
            return true
        } catch {
            throw SessionWorktreeError(
                message: String(localized: "The session closed, but its worktree was kept. \(error.localizedDescription)"))
        }
    }

    func showWorktreeError(_ error: Error, in window: NSWindow?) async {
        guard let host = AppWindowPresentation.hostWindow(relativeTo: window) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Worktree Session")
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: String(localized: "OK"))
        _ = await alert.beginSheetModal(for: host)
    }

    func showWorktreeCopyNotice(_ report: SessionWorktreeFileCopy.ExecutionReport, in window: NSWindow?) async {
        guard report.hasIssues, let summary = report.summaryMessage(),
            let host = AppWindowPresentation.hostWindow(relativeTo: window),
            host.isVisible, host.attachedSheet == nil
        else { return }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "Some local files were not copied")
        alert.informativeText = String(localized: "The worktree session is ready. Check the skipped or failed paths below.")
        let scroll = NSTextView.scrollableTextView()
        scroll.useThinScrollers()
        scroll.frame = NSRect(x: 0, y: 0, width: 460, height: 120)
        scroll.borderType = .bezelBorder
        if let text = scroll.documentView as? NSTextView {
            text.isEditable = false
            text.isRichText = false
            text.baseWritingDirection = .leftToRight
            text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
            text.string = summary
            text.setAccessibilityLabel(String(localized: "Worktree File Copy Preview"))
            text.setAccessibilityIdentifier("worktreeCopyReport")
        }
        alert.accessoryView = scroll
        alert.addButton(withTitle: String(localized: "OK"))
        _ = await alert.beginSheetModal(for: host)
    }
}
