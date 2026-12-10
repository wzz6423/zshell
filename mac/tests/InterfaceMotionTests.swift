import AppKit
import Combine
import QuartzCore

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
        }
        AppSettings.shared.interfaceAnimations = false
        InterfaceMotion.fade(root)
        InterfaceMotion.move(selection, to: target, animated: true)
        precondition(selection.frame == target)
        precondition(root.layer?.animation(forKey: InterfaceMotion.fadeKey) == nil)
        precondition(selection.layer?.animation(forKey: InterfaceMotion.selectionKey) == nil)
        AppSettings.shared.interfaceAnimations = true
        InterfaceMotion.fade(root)
        let unrelated = CABasicAnimation(keyPath: "opacity")
        unrelated.duration = 10
        root.layer?.add(unrelated, forKey: "unrelated")
        InterfaceMotion.stop(in: root)
        for key in [InterfaceMotion.fadeKey, InterfaceMotion.selectionKey, InterfaceMotion.symbolKey] {
            precondition(root.layer?.animation(forKey: key) == nil)
            precondition(selection.layer?.animation(forKey: key) == nil)
        }
        precondition(root.layer?.animation(forKey: "unrelated") != nil)
        verifySymbolBounds()
        verifySidebar()
        print("Interface motion: immediate state, bounded presentation frames, one-shot symbols and disabled cleanup passed")
    }

    @MainActor static func descendants(_ view: NSView) -> [NSView] {
        [view] + view.subviews.flatMap(descendants)
    }

    @MainActor static func layers(in layer: CALayer) -> [CALayer] {
        [layer] + (layer.sublayers ?? []).flatMap { layers(in: $0) }
    }

    @MainActor static func verifySymbolBounds() {
        let names = SettingsCategory.allCases.map(\.symbolName) + ["terminal", "slider.horizontal.3"]
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: CGFloat(names.count) * 44, height: 112),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let content = window.contentView!
        content.wantsLayer = true
        let icons = [CGFloat(24), 32].enumerated().flatMap { row, size in
            names.enumerated().map { column, name in
                let icon = SettingsIconView(symbolName: name, color: SettingsIconColors.color(for: name), size: size)
                content.addSubview(icon)
                NSLayoutConstraint.activate([
                    icon.centerXAnchor.constraint(equalTo: content.leadingAnchor, constant: CGFloat(column * 44 + 22)),
                    icon.centerYAnchor.constraint(equalTo: content.bottomAnchor, constant: CGFloat(row * 48 + 32)),
                ])
                return icon
            }
        }
        window.orderFront(nil)
        content.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let playback = content.layer!
        playback.speed = 0
        playback.timeOffset = 10
        for icon in icons { icon.playMotion() }
        guard InterfaceMotion.isEnabled else {
            precondition(layers(in: playback).allSatisfy { $0.animation(forKey: InterfaceMotion.symbolKey) == nil })
            print("Symbol playback disabled by system Reduce Motion")
            return
        }
        let overlays = icons.map { icon in
            let tile = icon.layer!
            let overlay = tile.sublayers!.first { $0.animation(forKey: InterfaceMotion.symbolKey) != nil }!
            let animation = overlay.animation(forKey: InterfaceMotion.symbolKey)!
            precondition(animation.repeatCount == 0 && animation.isRemovedOnCompletion)
            precondition(animation.duration == InterfaceMotion.symbolDuration)
            for mask in (overlay.sublayers ?? []).compactMap(\.mask) {
                precondition(mask.contentsScale == window.backingScaleFactor, "The glyph mask uses the display's backing scale")
                precondition(mask.contents != nil, "AppKit supplies the scale-aware glyph contents")
            }
            icon.playMotion()
            precondition(tile.sublayers?.count == 1 && tile.sublayers?.first === overlay, "Re-entry leaves the current feedback intact")
            return overlay
        }
        CATransaction.flush()
        for progress in [0.25, 0.5, 0.65] {
            playback.timeOffset = 10 + InterfaceMotion.symbolDuration * progress
            CATransaction.flush()
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
            for (icon, overlay) in zip(icons, overlays) {
                let tile = icon.layer!.presentation()!
                let visible = overlay.presentation()!
                precondition(CATransform3DIsIdentity(tile.transform) && tile.frame == icon.layer!.frame)
                precondition(CATransform3DIsIdentity(visible.transform) && tile.bounds.contains(visible.frame))
                precondition(visible.masksToBounds && visible.cornerRadius == icon.bounds.width / 4)
                precondition(visible.opacity > 0.5, "Check while the overlay is visibly animating")
            }
        }
        let resized = icons[0]
        resized.setFrameSize(NSSize(width: 26, height: 26))
        precondition(overlays[0].superlayer == nil, "A size change discards feedback with the old geometry")
        icons[1].removeFromSuperview()
        precondition(overlays[1].superlayer == nil, "Detached icons discard feedback")
        icons[2].viewDidChangeBackingProperties()
        precondition(overlays[2].superlayer == nil, "Backing-scale changes discard the previous mask")
        icons[3].appearance = NSAppearance(
            named: icons[3].effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .aqua ? .darkAqua : .aqua)
        precondition(overlays[3].superlayer == nil, "Appearance changes discard the previous tint")
        playback.speed = 1
        playback.timeOffset = 0
        RunLoop.current.run(until: Date(timeIntervalSinceNow: InterfaceMotion.symbolDuration + 0.1))
        precondition(overlays.allSatisfy { $0.superlayer == nil }, "Finished feedback leaves no overlay layers")
        let active = icons[4]
        active.playMotion()
        CATransaction.flush()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.05))
        precondition(active.layer!.sublayers?.first?.presentation()?.opacity ?? 0 > 0)
        AppSettings.shared.interfaceAnimations = false
        InterfaceMotion.stop(in: content)
        CATransaction.flush()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.03))
        precondition(active.layer!.sublayers?.isEmpty ?? true, "Disabling visible feedback removes its overlay")
        AppSettings.shared.interfaceAnimations = true
        active.playMotion()
        precondition(active.layer!.sublayers?.count == 1, "Feedback can play again after being disabled")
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
                layers(in: icon.layer!).contains { $0.animation(forKey: InterfaceMotion.symbolKey) != nil },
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
                $0.layer.map { layer in
                    layers(in: layer).allSatisfy {
                        $0.animation(forKey: InterfaceMotion.selectionKey) == nil
                            && $0.animation(forKey: InterfaceMotion.symbolKey) == nil
                    }
                } ?? true
            })
        precondition(descendants(sidebar.view).compactMap { $0 as? SettingsIconView }.allSatisfy { $0.layer?.sublayers?.isEmpty ?? true })
        sidebar.select(.editor)
        precondition(background.frame == editor.convert(editor.bounds, to: document))
        precondition(background.layer?.animation(forKey: InterfaceMotion.selectionKey) == nil)
        let editorIcon = descendants(editor).compactMap { $0 as? SettingsIconView }.first!
        editorIcon.playMotion()
        precondition(editorIcon.layer?.sublayers?.isEmpty ?? true)
        window.close()
    }
}
