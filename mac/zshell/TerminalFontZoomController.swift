import AppKit

@MainActor
enum TerminalFontZoomController {
    static let commands: [AppCommand] = [.increaseTerminalFontSize, .decreaseTerminalFontSize, .resetTerminalFontSize]

    static var focusedSurface: (any TerminalBackendSurface)? {
        guard NSApp.modalWindow == nil, let window = NSApp.keyWindow, window.attachedSheet == nil,
            let surface = window.firstResponder as? any TerminalBackendSurface,
            surface.window === window,
            !surface.commandRouting.blocksCommands
        else { return nil }
        return surface
    }

    static func perform(_ command: AppCommand, on surface: any TerminalBackendSurface) {
        guard AppSettings.shared.isCommandEnabled(command), !surface.commandRouting.blocksCommands else { return }
        let previous = surface.fontZoom
        switch command {
        case .increaseTerminalFontSize:
            surface.fontZoom.change(by: 1, basedOn: surface.profileAppearance.effectiveFontSize)
        case .decreaseTerminalFontSize:
            surface.fontZoom.change(by: -1, basedOn: surface.profileAppearance.effectiveFontSize)
        case .resetTerminalFontSize:
            surface.fontZoom.reset()
        default: return
        }
        if surface.fontZoom != previous { surface.applyAppearance() }
    }
}
