import AppKit
import UniformTypeIdentifiers

nonisolated final class TerminalOutputExportJob: @unchecked Sendable {
    private let lock = NSLock()
    private var capture: TerminalHistorySerializer.LogCapture?
    private var text: String?
    private var cancelled = false

    init(_ capture: TerminalHistorySerializer.LogCapture) { self.capture = capture }
    init(text: String) { self.text = text }

    func cancel() -> TerminalHistorySerializer.LogCapture? {
        lock.lock(); defer { lock.unlock() }
        cancelled = true
        let capture = self.capture
        self.capture = nil
        text = nil
        return capture
    }

    func read() -> String? {
        lock.lock()
        let capture = self.capture
        self.capture = nil
        let text = self.text
        self.text = nil
        lock.unlock()
        return text ?? capture?.read()
    }

    func read(maxBytes: Int) throws -> String? {
        lock.lock()
        let capture = self.capture
        self.capture = nil
        let text = self.text
        self.text = nil
        lock.unlock()
        if let text {
            guard text.utf8.count <= maxBytes else { throw TerminalHistorySerializer.LogCapture.ReadFailure.tooLarge }
            return text
        }
        return try capture?.read(maxBytes: maxBytes)
    }

    func isCancelled() -> Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

@MainActor
final class TerminalOutputExportController: NSObject, NSMenuItemValidation {
    static let shared = TerminalOutputExportController()
    private let worker = DispatchQueue(label: "sh.zshell.terminal-output-export", qos: .userInitiated)
    private let makeSavePanel: @MainActor () -> NSSavePanel
    private struct Export {
        let panel: NSSavePanel
        let job: TerminalOutputExportJob
        let observations: [NSObjectProtocol]
        let completion: ((Bool) -> Void)?
    }
    nonisolated private enum Failure: Sendable { case read; case write(URL, String) }
    private var exports: [ObjectIdentifier: Export] = [:]

    init(makeSavePanel: @escaping @MainActor () -> NSSavePanel = { NSSavePanel() }) {
        self.makeSavePanel = makeSavePanel
        super.init()
    }

    isolated deinit { for id in Array(exports.keys) { cancel(id) } }

    func menuItem(for surface: any TerminalBackendSurface) -> NSMenuItem {
        let item = NSMenuItem(
            title: String(localized: "Save Terminal Output…"),
            action: #selector(saveTerminalOutput(_:)), keyEquivalent: "")
        item.identifier = .init("zshell-save-terminal-output")
        item.target = self
        item.representedObject = surface
        return item
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        guard let surface = menuItem.representedObject as? any TerminalBackendSurface else { return false }
        return AppSettings.shared.isCommandEnabled(.saveTerminalOutput) && canSave(from: surface)
    }

    func canSave() -> Bool { canSave(in: TerminalManager.activeWindowManager) }
    func save() { save(in: TerminalManager.activeWindowManager) }

    func canSave(in manager: TerminalManager?) -> Bool {
        AppSettings.shared.isCommandEnabled(.saveTerminalOutput) && (focusedSurface(in: manager).map(canSave(from:)) ?? false)
    }
    func save(in manager: TerminalManager?) {
        if let surface = focusedSurface(in: manager) { save(from: surface) }
    }

    func focusedSurface(in manager: TerminalManager?) -> (any TerminalBackendSurface)? {
        guard let window = NSApp.keyWindow else { return nil }
        if let manager, manager.presentationWindow === window {
            if case .session(let session)? = manager.selectedProject?.focusedContent { return session.surface }
            return nil
        }
        let responder = window.firstResponder
        var view =
            (responder as? NSTextView).flatMap { $0.isFieldEditor ? $0.delegate as? NSView : nil }
            ?? responder as? NSView
        while let current = view {
            if let surface = current as? any TerminalBackendSurface { return surface }
            if let container = current as? TerminalContainerView { return container.terminal as? any TerminalBackendSurface }
            view = current.superview
        }
        return nil
    }

    func canSave(from surface: any TerminalBackendSurface) -> Bool {
        guard let window = surface.window else { return false }
        return window.attachedSheet == nil && exports[ObjectIdentifier(window)] == nil
    }

    @objc private func saveTerminalOutput(_ sender: NSMenuItem) {
        if let surface = sender.representedObject as? any TerminalBackendSurface { save(from: surface) }
    }

    func save(from surface: any TerminalBackendSurface) {
        guard AppSettings.shared.isCommandEnabled(.saveTerminalOutput), canSave(from: surface), let host = surface.window else { return }
        // Bind the snapshot before presenting the panel; its completion must
        // never recapture a different pane or newer output.
        guard let capture = TerminalHistorySerializer.takeLogCapture(from: surface) else {
            present(.read, on: host)
            return
        }
        beginSave(job: TerminalOutputExportJob(capture), on: host)
    }

    func save(text: String, on host: NSWindow, completion: @escaping (Bool) -> Void) {
        guard host.attachedSheet == nil, exports[ObjectIdentifier(host)] == nil else { completion(false); return }
        beginSave(job: TerminalOutputExportJob(text: text), on: host, completion: completion)
    }

    func cancel(on host: NSWindow) { cancel(ObjectIdentifier(host)) }

    private func beginSave(job: TerminalOutputExportJob, on host: NSWindow, completion: ((Bool) -> Void)? = nil) {
        let panel = makeSavePanel()
        panel.title = String(localized: "Save Terminal Output…")
        panel.allowedContentTypes = [.plainText]
        panel.nameFieldStringValue = "terminal-output.txt"
        panel.canCreateDirectories = true
        let id = ObjectIdentifier(host)
        let observations = [NSWindow.willCloseNotification, NSApplication.willTerminateNotification].map { name in
            NotificationCenter.default.addObserver(
                forName: name, object: name == NSWindow.willCloseNotification ? host : nil,
                queue: .main
            ) { [weak self] _ in
                assumeMainActor { [weak self] in self?.cancel(id) }
            }
        }
        exports[id] = Export(panel: panel, job: job, observations: observations, completion: completion)
        panel.beginSheetModal(for: host) { [weak self, weak host] response in
            guard let self, self.exports[id]?.job === job else { return }
            panel.orderOut(nil)
            guard response == .OK, let url = panel.url else { self.cancel(id); return }
            self.worker.async { [weak self, weak host] in
                let text = job.read()
                var failure: Failure?
                if !job.isCancelled() {
                    if let text {
                        do { try text.write(to: url, atomically: true, encoding: .utf8) } catch {
                            failure = .write(url, error.localizedDescription)
                        }
                    } else {
                        failure = .read
                    }
                }
                let result = failure
                DispatchQueue.main.async { [weak self, weak host] in
                    guard let self, self.finish(id, job: job, succeeded: result == nil), !job.isCancelled(),
                        let failure = result, let host, host.isVisible
                    else { return }
                    self.present(failure, on: host)
                }
            }
        }
    }

    private func finish(_ id: ObjectIdentifier, job: TerminalOutputExportJob, succeeded: Bool) -> Bool {
        guard exports[id]?.job === job, let export = exports.removeValue(forKey: id) else { return false }
        export.observations.forEach(NotificationCenter.default.removeObserver)
        export.completion?(succeeded && !job.isCancelled())
        return true
    }

    private func cancel(_ id: ObjectIdentifier) {
        guard let export = exports.removeValue(forKey: id) else { return }
        export.observations.forEach(NotificationCenter.default.removeObserver)
        if let capture = export.job.cancel() { worker.async { capture.discard() } }
        export.panel.cancel(nil)
        export.completion?(false)
    }

    private func present(_ failure: Failure, on host: NSWindow) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.window.identifier = .init("terminal-output-export-error")
        alert.messageText = String(localized: "Couldn’t Save Terminal Output")
        switch failure {
        case .read: alert.informativeText = String(localized: "The terminal output could not be read.")
        case let .write(url, detail):
            alert.informativeText =
                String(
                    localized: "The terminal output could not be written to “\(url.path)”.",
                    comment: "The placeholder is the chosen terminal output file's local path.") + "\n\n" + detail
        }
        alert.addButton(withTitle: String(localized: "OK"))
        alert.beginSheetModal(for: host)
    }
}
