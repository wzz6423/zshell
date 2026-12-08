import AppKit

@MainActor
final class TerminalCopyLastOutputController: NSObject, NSMenuItemValidation {
    static let shared = TerminalCopyLastOutputController()

    func menuItem() -> NSMenuItem {
        let item = NSMenuItem(title: String(localized: "Copy Last Command Output"), action: #selector(copyOutput(_:)), keyEquivalent: "")
        item.identifier = .init("terminal-copy-last-command-output")
        item.target = self
        refresh(item)
        return item
    }

    func refresh(_ item: NSMenuItem) {
        AppSettings.shared.configureCommandMenuItem(item, for: .copyLastCommandOutput, available: validateMenuItem(item))
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool { target() != nil }

    private func target() -> (any TerminalBackendSurface, TerminalCommandOutputLocation)? {
        guard AppSettings.shared.isCommandEnabled(.copyLastCommandOutput),
            NSApp.modalWindow == nil, let window = NSApp.keyWindow, window.attachedSheet == nil,
            let surface = window.firstResponder as? any TerminalBackendSurface,
            surface.window === window,
            let session = surface.events as? TerminalSession, session.surface === surface,
            !session.hasExited, !session.isTerminating, !surface.commandRouting.blocksCommands,
            let record = surface.commandRecords.last(where: { $0.finishedAt != nil }),
            let location = record.outputLocation,
            let region = surface.commandRegion(at: location), region.outputStart < region.outputEnd
        else { return nil }
        // Resolve only this completed record; missing output must never select an older command.
        return (surface, location)
    }

    @objc private func copyOutput(_ sender: NSMenuItem) {
        guard let (surface, location) = target(),
            let text = surface.commandText(at: location, part: .output), !text.isEmpty
        else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
