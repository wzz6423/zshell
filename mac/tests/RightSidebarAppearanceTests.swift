import AppKit

final class TerminalManager {
    var panelTab: RightPanel = .git
    let rightSidebarMotion = SidebarMotion()
}

enum RightPanel: Equatable {
    case info, files, git
}

struct SidebarLayoutMetrics {
    init(fontScale: CGFloat) {}
    func lineHeight(designedFontSize: CGFloat, minimum: CGFloat) -> CGFloat { minimum }
}

enum AppLocalization {
    static let current = Locale(identifier: "en")
}

enum SelectionMotion {
    static func crossfade(_ layer: CALayer) {}
}

final class SidebarMotion {
    func layout(_ view: NSView) {}
}

final class GitPanelNSView: NSView {
    func detach() {}
}

final class SessionInfoPanelView: NSView {
    func stopPolling() {}
}

enum Theme {
    static var sidebar: NSColor {
        NSColor(name: nil) { appearance in
            if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
                NSColor(srgbRed: 1 / 255, green: 4 / 255, blue: 9 / 255, alpha: 1)
            } else {
                NSColor(srgbRed: 246 / 255, green: 248 / 255, blue: 250 / 255, alpha: 1)
            }
        }
    }
}

@main struct RightSidebarAppearanceTests {
    @MainActor static func main() {
        NSApplication.shared.setActivationPolicy(.prohibited)
        var failures = 0
        var checks = 0

        for name in [NSAppearance.Name.darkAqua, .aqua] {
            let window = NSWindow(
                contentRect: NSRect(x: -100_000, y: -100_000, width: 240, height: 400),
                styleMask: [.borderless], backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: name)

            let panel = RightPanelContainer(frame: NSRect(x: 0, y: 0, width: 240, height: 400))
            window.contentView = panel
            let manager = TerminalManager()
            let opposite = name == .darkAqua ? NSAppearance.Name.aqua : .darkAqua
            NSAppearance(named: opposite)!.performAsCurrentDrawingAppearance {
                panel.updateTabs(manager: manager, scale: 1)
            }
            checkAppearance(panel, selection: 2, context: "initial \(name.rawValue)")

            NSAppearance(named: opposite)!.performAsCurrentDrawingAppearance {
                panel.updateTabs(manager: manager, scale: 1)
            }
            checkAppearance(panel, selection: 2, context: "repeated update \(name.rawValue)")

            manager.panelTab = .files
            NSAppearance(named: opposite)!.performAsCurrentDrawingAppearance {
                panel.updateTabs(manager: manager, scale: 1)
            }
            checkAppearance(panel, selection: 1, context: "tab change \(name.rawValue)")

            NSAppearance(named: name)!.performAsCurrentDrawingAppearance {
                window.appearance = NSAppearance(named: opposite)
                panel.viewDidChangeEffectiveAppearance()
            }
            checkAppearance(panel, selection: 1, context: "appearance change \(opposite.rawValue)")

            window.contentView = nil
            window.appearance = NSAppearance(named: name)
            NSAppearance(named: opposite)!.performAsCurrentDrawingAppearance {
                window.contentView = panel
            }
            checkAppearance(panel, selection: 1, context: "reattachment \(name.rawValue)")

            window.contentView = nil
            window.close()
        }

        if failures == 0 {
            print("Right sidebar appearance: \(checks) passed, 0 failed")
        } else {
            fputs("Right sidebar appearance: \(failures) failed\n", stderr)
            exit(1)
        }

        func checkAppearance(_ panel: RightPanelContainer, selection: Int, context: String) {
            checks += 1
            guard let backgroundColor = panel.layer?.backgroundColor,
                let background = NSColor(cgColor: backgroundColor)?.usingColorSpace(.sRGB)
            else {
                fail("\(context): panel background is missing")
                return
            }
            let dark = panel.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let expected =
                dark
                ? NSColor(srgbRed: 1 / 255, green: 4 / 255, blue: 9 / 255, alpha: 1)
                : NSColor(srgbRed: 246 / 255, green: 248 / 255, blue: 250 / 255, alpha: 1)
            guard matches(background, expected, alpha: 1) else {
                fail("\(context): background \(rgb(background)) does not match \(rgb(expected))")
                return
            }

            let buttons = panel.subviews.compactMap { $0 as? NSButton }
            guard let selectedColor = buttons[selection].layer?.backgroundColor,
                let selected = NSColor(cgColor: selectedColor)?.usingColorSpace(.sRGB)
            else {
                fail("\(context): selected tab background is missing")
                return
            }
            var highlight = NSColor.clear
            panel.effectiveAppearance.performAsCurrentDrawingAppearance {
                highlight = NSColor.labelColor.withAlphaComponent(0.12).usingColorSpace(.sRGB)!
            }
            guard matches(selected, highlight, alpha: 0.12) else {
                fail("\(context): selected tab highlight uses the wrong appearance")
                return
            }
            print("PASS \(context)")
        }

        func fail(_ message: String) {
            print("FAIL \(message)")
            failures += 1
        }
    }

    private static func matches(_ color: NSColor, _ expected: NSColor, alpha: CGFloat) -> Bool {
        abs(color.redComponent - expected.redComponent) < 0.01
            && abs(color.greenComponent - expected.greenComponent) < 0.01
            && abs(color.blueComponent - expected.blueComponent) < 0.01
            && abs(color.alphaComponent - alpha) < 0.01
    }

    private static func rgb(_ color: NSColor) -> String {
        String(format: "%.2f, %.2f, %.2f, %.2f", color.redComponent, color.greenComponent, color.blueComponent, color.alphaComponent)
    }
}
