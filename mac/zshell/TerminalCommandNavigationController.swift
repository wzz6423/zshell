import AppKit

@MainActor
final class TerminalCommandNavigationController: NSObject, NSMenuItemValidation {
    static let shared = TerminalCommandNavigationController()

    func menuItem(forward: Bool) -> NSMenuItem {
        let item = NSMenuItem(
            title: forward ? String(localized: "Next Command Output") : String(localized: "Previous Command Output"),
            action: forward ? #selector(nextCommand(_:)) : #selector(previousCommand(_:)),
            keyEquivalent: "")
        item.identifier = .init(forward ? "terminal-next-command-output" : "terminal-previous-command-output")
        item.target = self
        refresh(item)
        return item
    }

    func refresh(_ item: NSMenuItem) {
        AppSettings.shared.configureCommandMenuItem(
            item, for: isForward(item) ? .nextCommandOutput : .previousCommandOutput, available: validateMenuItem(item))
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        canNavigate(forward: isForward(menuItem))
    }

    func canNavigate(forward: Bool) -> Bool {
        guard AppSettings.shared.isCommandEnabled(forward ? .nextCommandOutput : .previousCommandOutput),
            let session = session()
        else { return false }
        return target(in: session, forward: forward) != nil
    }

    private func isForward(_ item: NSMenuItem) -> Bool { item.action == #selector(nextCommand(_:)) }

    private func session() -> TerminalSession? {
        guard let surface = NSApp.keyWindow?.firstResponder as? any TerminalBackendSurface,
            let session = surface.events as? TerminalSession, session.surface === surface,
            !session.hasExited, !session.isTerminating, !surface.commandRouting.blocksCommands
        else { return nil }
        return session
    }

    private func target(in session: TerminalSession, forward: Bool) -> TerminalCommandRecord? {
        guard let position = session.commandScrollPosition else { return nil }
        return session.commandNavigation.target(
            in: session.surface.commandRecords, forward: forward,
            viewportTopRow: position.topRow,
            atLiveBottom: position.topRow >= position.totalRows - min(position.totalRows, position.viewportRows)
        ) { session.surface.commandRegion(at: $0)?.outputStart.row }
    }

    private func navigate(_ item: NSMenuItem, forward: Bool) {
        guard AppSettings.shared.isCommandEnabled(forward ? .nextCommandOutput : .previousCommandOutput),
            let session = session(), let record = target(in: session, forward: forward),
            let location = record.outputLocation, session.surface.revealCommand(at: location)
        else { return }
        // Several short commands can clamp to the same viewport. Keep their
        // identities, not buffer rows that become stale after reflow.
        session.commandNavigation.didReveal(record)
    }

    @objc private func previousCommand(_ item: NSMenuItem) { navigate(item, forward: false) }
    @objc private func nextCommand(_ item: NSMenuItem) { navigate(item, forward: true) }
}

@MainActor
final class TerminalCommandNavigationMenu: NSMenu {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown {
            for (command, forward) in [(AppCommand.previousCommandOutput, false), (.nextCommandOutput, true)] {
                if AppSettings.shared.resolvedCommandShortcut(for: command)?.matches(event) == true,
                    !TerminalCommandNavigationController.shared.canNavigate(forward: forward)
                {
                    // AppKit consumes disabled menu equivalents before text views can extend their selection.
                    return false
                }
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
