import AppKit
import Combine

@MainActor final class AppSettings: ObservableObject {
    static let shared = AppSettings()
    @Published var interfaceAnimations = true
}

@MainActor final class Updater: ObservableObject {
    static let shared = Updater()
}

@MainActor enum SettingsVisibility {
    static let recommendationsDidChange = PassthroughSubject<Void, Never>()
}

struct SettingsSearchResult: Equatable {
    let category: SettingsCategory
    let title: String
    let section: String?
    let rowIdentifier: String?
}

enum SettingsSearchIndex {
    static func results(for query: String) -> [SettingsSearchResult] { [] }
}

@main struct InterfaceMotionTests {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 320, height: 240))
        root.wantsLayer = true
        let selection = NSView(frame: NSRect(x: 12, y: 20, width: 180, height: 36))
        selection.wantsLayer = true
        root.addSubview(selection)
        let target = NSRect(x: 12, y: 140, width: 180, height: 48)
        InterfaceMotion.move(selection, to: target, animated: true)
        precondition(selection.frame == target, "Selection commits its target before playback completes")
        if InterfaceMotion.isEnabled {
            precondition(selection.layer?.animation(forKey: InterfaceMotion.selectionKey) != nil)
            let next = NSRect(x: 12, y: 70, width: 180, height: 36)
            InterfaceMotion.move(selection, to: next, animated: true)
            precondition(selection.frame == next)
            precondition(selection.layer?.animationKeys()?.count == 1, "Rapid moves replace the old animation")
            InterfaceMotion.fade(root)
            InterfaceMotion.fade(root)
            precondition(root.layer?.animationKeys()?.count == 1, "Rapid fades replace the old animation")
            for symbol in ["gearshape", "globe", "switch.2", "terminal", "app"] {
                InterfaceMotion.animateSymbol(selection.layer!, named: symbol)
                let animation = selection.layer!.animation(forKey: InterfaceMotion.symbolKey)!
                precondition(animation.repeatCount == 0 && animation.isRemovedOnCompletion)
                precondition(animation.duration == InterfaceMotion.symbolDuration)
            }
        }
        AppSettings.shared.interfaceAnimations = false
        InterfaceMotion.fade(root)
        InterfaceMotion.move(selection, to: target, animated: true)
        InterfaceMotion.animateSymbol(selection.layer!, named: "gearshape")
        precondition(selection.frame == target)
        precondition(root.layer?.animation(forKey: InterfaceMotion.fadeKey) == nil)
        precondition(selection.layer?.animation(forKey: InterfaceMotion.selectionKey) == nil)
        precondition(selection.layer?.animation(forKey: InterfaceMotion.symbolKey) == nil)
        AppSettings.shared.interfaceAnimations = true
        InterfaceMotion.fade(root)
        InterfaceMotion.animateSymbol(selection.layer!, named: "gearshape")
        let unrelated = CABasicAnimation(keyPath: "opacity")
        unrelated.duration = 10
        root.layer?.add(unrelated, forKey: "unrelated")
        InterfaceMotion.stop(in: root)
        for key in [InterfaceMotion.fadeKey, InterfaceMotion.selectionKey, InterfaceMotion.symbolKey] {
            precondition(root.layer?.animation(forKey: key) == nil)
            precondition(selection.layer?.animation(forKey: key) == nil)
        }
        precondition(root.layer?.animation(forKey: "unrelated") != nil)
        verifySidebar()
        print("Interface motion: immediate state, interruption, one-shot symbols and disabled cleanup passed")
    }

    @MainActor static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    @MainActor static func verifySidebar() {
        let sidebar = SettingsSidebarViewController()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 240, height: 640),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = sidebar
        sidebar.view.layoutSubtreeIfNeeded()
        sidebar.select(.general)
        let buttons = descendants(sidebar.view).compactMap { $0 as? NSButton }
        let general = buttons.first { $0.accessibilityLabel() == SettingsCategory.general.title }!
        let editor = buttons.first { $0.accessibilityLabel() == SettingsCategory.editor.title }!
        let document = descendants(sidebar.view).compactMap { $0 as? NSScrollView }.first!.documentView!
        let background = document.subviews.first { !($0 is NSStackView) }!
        precondition(!background.isHidden)
        precondition(background.frame == general.convert(general.bounds, to: document))
        sidebar.select(.editor)
        precondition(background.frame == editor.convert(editor.bounds, to: document))
        if InterfaceMotion.isEnabled {
            precondition(
                background.layer?.animation(forKey: InterfaceMotion.selectionKey) != nil,
                "The shared selection background moves when the category changes")
            let icon = descendants(editor).compactMap { $0 as? SettingsIconView }.first!
            precondition(
                descendants(icon).contains { $0.layer?.animation(forKey: InterfaceMotion.symbolKey) != nil },
                "Selecting a category plays its glyph once")
        }
        sidebar.select(.terminal)
        sidebar.select(.appearance)
        sidebar.select(.general)
        precondition(background.frame == general.convert(general.bounds, to: document))
        AppSettings.shared.interfaceAnimations = false
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(
            descendants(sidebar.view).allSatisfy {
                $0.layer?.animation(forKey: InterfaceMotion.selectionKey) == nil
                    && $0.layer?.animation(forKey: InterfaceMotion.symbolKey) == nil
            })
        sidebar.select(.editor)
        precondition(background.frame == editor.convert(editor.bounds, to: document))
        precondition(background.layer?.animation(forKey: InterfaceMotion.selectionKey) == nil)
        window.close()
    }
}
