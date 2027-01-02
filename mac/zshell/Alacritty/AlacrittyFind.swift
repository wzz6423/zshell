//
//  AlacrittyFind.swift
//  zshell
//

import Foundation

/// Drives find-in-terminal for the Alacritty backend.
///
/// The bridge collects every match up front and moves the selection, so this
/// only has to keep the bar's counts in step: `TerminalFind` learns the total
/// and the selected index through `TerminalBackendEvents`, exactly as it does
/// from Ghostty's asynchronous reports.
final class AlacrittyFind {
    private var total = 0
    private(set) var isActive = false

    func begin(
        needle: String,
        handle: OpaquePointer?,
        events: (any TerminalBackendEvents)?
    ) {
        guard let handle else { return }
        guard !needle.isEmpty else {
            end(handle: handle)
            events?.terminalDidUpdateFindTotal(nil)
            events?.terminalDidUpdateFindSelected(nil)
            return
        }

        isActive = true
        total = needle.withCString { zshell_alacritty_find(handle, $0) }
        events?.terminalDidUpdateFindTotal(total)
        // Nothing is selected until the bar asks to step, matching how Ghostty
        // reports a fresh needle — TerminalFind then reveals the first match.
        events?.terminalDidUpdateFindSelected(nil)
    }

    func step(
        forward: Bool,
        handle: OpaquePointer?,
        events: (any TerminalBackendEvents)?
    ) {
        guard let handle, isActive else { return }
        let index = zshell_alacritty_find_step(handle, forward)
        let updatedTotal = zshell_alacritty_find_count(handle)
        // Report selection before total so observers never see a stale index
        // past a shrunk total and auto-reveal will not double-step after clear.
        events?.terminalDidUpdateFindSelected(index >= 0 ? Int(index) : nil)
        if updatedTotal != total {
            total = updatedTotal
            events?.terminalDidUpdateFindTotal(updatedTotal)
        }
    }

    func clearCounts() {
        total = 0
    }

    func end(handle: OpaquePointer?) {
        total = 0
        isActive = false
        guard let handle else { return }
        zshell_alacritty_find_end(handle)
    }
}
