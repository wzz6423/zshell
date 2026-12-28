//
//  SettingsPaneKit.swift
//  zshell
//

import AppKit
import Combine
import QuartzCore

/// Shared geometry for the settings panes.
enum SettingsMetrics {
    static let paneInset: CGFloat = 26
    static let paneVerticalInset: CGFloat = 24
    static let groupSpacing: CGFloat = 22
    static let groupInset: CGFloat = 16
    static let groupCornerRadius: CGFloat = 14
    static let headerSpacing: CGFloat = 10
    static let rowVerticalInset: CGFloat = 12
    /// Smallest gap between a row's label column and its control.
    static let labelControlGap: CGFloat = 16
    /// Numeric readout beside a slider, wide enough for "100%".
    static let sliderValueWidth: CGFloat = 44
    static let rowTitleFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
    static let rowIconSize: CGFloat = 32
    static let rowSymbolSize: CGFloat = 15
    static let iconLabelGap: CGFloat = 10
    /// Sidebar row height and the width reserved for its symbol, so titles line
    /// up whatever glyph precedes them.
    static let sidebarRowHeight: CGFloat = 38
    static let sidebarSymbolWidth: CGFloat = 24
}

final class SettingsGlassBackground: NSView {
    private let material: NSView
    private let cornerRadius: CGFloat
    var tintColor: NSColor? {
        didSet { refreshAppearance() }
    }

    init(cornerRadius: CGFloat) {
        self.cornerRadius = cornerRadius
        if #available(macOS 26, *) {
            let glass = NSGlassEffectView()
            glass.style = .regular
            material = glass
        } else {
            let effect = NSVisualEffectView()
            effect.material = .popover
            effect.blendingMode = .withinWindow
            effect.state = .active
            material = effect
        }
        super.init(frame: .zero)
        setAccessibilityElement(false)
        wantsLayer = true
        layer?.cornerCurve = .continuous
        addSubview(material)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(refreshAppearance),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        refreshAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        material.frame = bounds
        layer?.cornerRadius = cornerRadius
        if #available(macOS 26, *), let glass = material as? NSGlassEffectView {
            glass.cornerRadius = cornerRadius
        } else {
            material.wantsLayer = true
            material.layer?.cornerRadius = cornerRadius
            material.layer?.masksToBounds = true
        }
    }

    @objc private func refreshAppearance() {
        let reduceTransparency = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        material.isHidden = reduceTransparency
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.backgroundColor = reduceTransparency ? NSColor.controlBackgroundColor.cgColor : nil
            if #available(macOS 26, *), let glass = material as? NSGlassEffectView {
                glass.tintColor = tintColor
            }
        }
        setGlassEffectInteraction(on: material, enabled: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        refreshAppearance()
    }
}

final class SettingsPopUpSurface: NSView {
    private let background = SettingsGlassBackground(cornerRadius: 12)
    private let popup: NSPopUpButton

    static func wrap(_ popup: NSPopUpButton) -> NSView {
        if #available(macOS 26, *) { return SettingsPopUpSurface(popup) }
        return popup
    }

    private init(_ popup: NSPopUpButton) {
        self.popup = popup
        super.init(frame: .zero)
        popup.isBordered = false
        popup.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        addSubview(popup)
        NSLayoutConstraint.activate([
            popup.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            popup.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            popup.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            popup.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : popup
    }

    override func layout() {
        super.layout()
        background.frame = bounds
    }
}

func setGlassEffectInteraction(on view: NSView, enabled: Bool) {
    guard #available(macOS 27, *), let glass = view as? NSGlassEffectView else { return }
    let setter = NSSelectorFromString("setEffectIsInteractive:")
    guard glass.responds(to: setter) else { return }
    glass.setValue(NSNumber(value: enabled), forKey: "effectIsInteractive")
}

enum SettingsRowSymbols {
    struct Icon {
        let name: String
        let category: SettingsCategory
    }

    private static var language: String?
    private static var localized: [String: Icon] = [:]

    static func icon(for title: String, control: NSView? = nil) -> Icon {
        let identifier = AppLocalization.current.identifier
        if language != identifier {
            localized = makeLocalizedSymbols()
            language = identifier
        }
        if let icon = localized[title] { return icon }
        let toolAction = String(localized: "Manage \(title)")
        if control?.accessibilityLabel() == toolAction
            || (control as? NSStackView)?.arrangedSubviews.contains(where: { $0.accessibilityLabel() == toolAction }) == true
        {
            return Icon(name: "shippingbox", category: .recommendations)
        }
        if control is NSProgressIndicator {
            return Icon(name: "shippingbox", category: .recommendations)
        }
        if control is NSSwitch { return Icon(name: "switch.2", category: .general) }
        if control is NSPopUpButton { return Icon(name: "list.bullet", category: .general) }
        if control is NSTextField { return Icon(name: "textformat", category: .general) }
        return Icon(name: "slider.horizontal.3", category: .general)
    }

    private static func makeLocalizedSymbols() -> [String: Icon] {
        let groups: [([String], String, SettingsCategory)] = [
            ([String(localized: "Language")], "globe", .general),
            ([String(localized: "Show Zshell in")], "menubar.rectangle", .general),
            ([String(localized: "Toolbar")], "macwindow", .general),
            ([String(localized: "Keep computer awake")], "moon.zzz", .general),
            ([String(localized: "Show pull request status")], "arrow.triangle.pull", .general),
            ([String(localized: "Use proxy for Git"), String(localized: "Proxy address")], "network", .general),
            ([String(localized: "Dock icon")], "app", .appearance),
            ([String(localized: "Dark theme")], "moon.fill", .appearance),
            ([String(localized: "Light theme")], "sun.max.fill", .appearance),
            ([String(localized: "Terminal theme only")], "terminal", .appearance),
            ([String(localized: "Minimum contrast")], "circle.lefthalf.filled", .appearance),
            (
                [
                    String(localized: "Latin family"), String(localized: "Size"), String(localized: "Font size"),
                    String(localized: "Sidebar font size"),
                ], "textformat.size", .appearance
            ),
            ([String(localized: "CJK fallback")], "character.book.closed", .appearance),
            ([String(localized: "Font ligatures"), String(localized: "OpenType features")], "textformat", .appearance),
            ([String(localized: "Thicken font strokes"), String(localized: "Stroke strength")], "bold", .appearance),
            ([String(localized: "Line height")], "arrow.up.and.down", .appearance),
            ([String(localized: "Cell width")], "arrow.left.and.right", .appearance),
            ([String(localized: "Cursor shape")], "cursorarrow", .appearance),
            ([String(localized: "Blink cursor")], "cursorarrow.rays", .appearance),
            (
                [
                    String(localized: "Opacity"), String(localized: "Terminal background opacity"),
                    String(localized: "Pane focus ring opacity"), String(localized: "Dimming intensity"),
                    String(localized: "Unfocused split dimming intensity"),
                ], "circle.dotted", .appearance
            ),
            ([String(localized: "Blur behind window")], "drop.halffull", .appearance),
            ([String(localized: "Padding color")], "rectangle.inset.filled", .appearance),
            ([String(localized: "Interface size")], "arrow.up.left.and.arrow.down.right", .appearance),
            ([String(localized: "Show focus ring on active pane")], "viewfinder", .appearance),
            ([String(localized: "Dim unfocused splits")], "rectangle.split.2x1", .appearance),
            ([String(localized: "Double-click empty space to create a session")], "plus.rectangle", .appearance),
            ([String(localized: "New session directory")], "folder.fill", .terminal),
            ([String(localized: "Startup"), String(localized: "Backend")], "terminal", .terminal),
            (
                [String(localized: "Keep sessions running after quitting"), String(localized: "Session behavior")],
                "arrow.clockwise", .terminal
            ),
            ([String(localized: "Apply terminal profiles automatically")], "person.text.rectangle", .terminal),
            ([String(localized: "Enable Quick Terminal")], "terminal", .terminal),
            ([String(localized: "Shortcut")], "keyboard", .terminal),
            ([String(localized: "Quick Terminal default size")], "arrow.up.left.and.arrow.down.right", .terminal),
            ([String(localized: "Quick Terminal default opacity")], "circle.dotted", .terminal),
            ([String(localized: "Mouse wheel")], "computermouse", .terminal),
            ([String(localized: "Trackpad")], "hand.draw", .terminal),
            (
                [
                    String(localized: "Shell completions"), String(localized: "Show terminal text hints"),
                    String(localized: "Vim command hints"),
                ], "text.bubble", .terminal
            ),
            (
                [String(localized: "Use Option as Alt/Meta"), String(localized: "Shift+Enter inserts a newline")],
                "keyboard", .terminal
            ),
            ([String(localized: "Copy on select")], "doc.on.doc", .terminal),
            ([String(localized: "Right-click action")], "computermouse", .terminal),
            ([String(localized: "Focus follows mouse")], "cursorarrow", .terminal),
            (
                [String(localized: "Upload copied files and images"), String(localized: "Upload dropped files")],
                "square.and.arrow.up", .terminal
            ),
            (
                [String(localized: "Record command history"), String(localized: "Restore session history on relaunch")],
                "clock.arrow.circlepath", .terminal
            ),
            ([String(localized: "Enable Prompt Queue")], "text.badge.plus", .terminal),
            ([String(localized: "Send queued prompts automatically")], "paperplane", .terminal),
            ([String(localized: "Long-running commands")], "timer", .terminal),
            ([String(localized: "Failed commands")], "exclamationmark.triangle", .terminal),
            ([String(localized: "Terminal bell")], "bell", .terminal),
            ([String(localized: "External editor")], "square.and.pencil", .editor),
            (
                [String(localized: "Wrap lines to editor width"), String(localized: "Wrap lines to diff width")],
                "arrow.turn.down.left", .editor
            ),
            ([String(localized: "Protect against save conflicts")], "checkmark.shield", .editor),
            ([String(localized: "Back up unsaved drafts")], "clock.arrow.circlepath", .editor),
            ([String(localized: "Allow remote file changes")], "network", .editor),
            ([String(localized: "Import by dragging into the file tree")], "square.and.arrow.down", .editor),
            (["EasyList", "EasyPrivacy", String(localized: "Block ads and trackers")], "hand.raised.fill", .browser),
            ([String(localized: "Enable browser access"), String(localized: "Listen on")], "network", .browser),
            ([String(localized: "HTTPS port")], "lock.shield", .browser),
            ([String(localized: "AI")], "point.3.connected.trianglepath.dotted", .automation),
            ([String(localized: "Use custom recognition rules")], "slider.horizontal.3", .automation),
            ([String(localized: "Infer agent state from the screen")], "text.viewfinder", .automation),
            ([String(localized: "Resume agent conversations")], "bubble.left.and.bubble.right", .automation),
            (
                [String(localized: "Notify when agents need attention"), String(localized: "Notify when agents finish")],
                "bell", .automation
            ),
            ([String(localized: "Automatically check for updates")], "arrow.clockwise", .updates),
            ([String(localized: "Automatically download updates")], "arrow.down.circle", .updates),
            ([String(localized: "Automatically install updates")], "shippingbox", .updates),
            (
                [
                    String(localized: "New Session"), String(localized: "New Project"), String(localized: "New Window"),
                    String(localized: "New Session in Worktree…"),
                ], "plus.rectangle", .shortcuts
            ),
            ([String(localized: "Close Pane")], "xmark.rectangle", .shortcuts),
            ([String(localized: "Command Palette…")], "command", .shortcuts),
            ([String(localized: "Toggle Left Sidebar"), String(localized: "Toggle Right Sidebar")], "sidebar.left", .shortcuts),
            ([String(localized: "Toggle Files Panel")], "folder", .shortcuts),
            ([String(localized: "Toggle Git Panel")], "arrow.triangle.branch", .shortcuts),
            ([String(localized: "Next Project"), String(localized: "Previous Project")], "arrow.left.arrow.right", .shortcuts),
            ([String(localized: "Clear Terminal")], "clear", .shortcuts),
            (["Homebrew"], "shippingbox", .recommendations),
        ]
        var result: [String: Icon] = [:]
        for (titles, symbol, category) in groups {
            for title in titles { result[title] = Icon(name: symbol, category: category) }
        }
        return result
    }
}

enum SettingsIconColors {
    static func color(for symbolName: String) -> NSColor {
        if let category = SettingsCategory.allCases.first(where: { $0.symbolName == symbolName }) {
            return category.iconColor
        }
        switch symbolName {
        case "app": return SettingsCategory.appearance.iconColor
        case "terminal": return SettingsCategory.terminal.iconColor
        case "macwindow": return SettingsCategory.general.iconColor
        case "menubar.rectangle", "hand.raised.fill": return SettingsCategory.general.iconColor
        case "link", "network": return SettingsCategory.browser.iconColor
        default: return SettingsCategory.general.iconColor
        }
    }
}

/// SF Symbols have optical alignment insets. A plain view keeps the colored
/// tile square instead of drawing around an image view's expanded frame.
final class SettingsIconView: NSView {
    private struct Glyph {
        let image: NSImage
        let stencil: CGImage?
        let visibleBounds: NSRect
    }

    private static var glyphs: [String: Glyph] = [:]
    private let color: NSColor
    private let symbolName: String
    private let glyph: Glyph?
    private weak var motionLayer: CALayer?

    init(symbolName: String, color: NSColor, size: CGFloat) {
        self.color = color
        self.symbolName = symbolName
        glyph = Self.glyph(named: symbolName)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: size),
            heightAnchor.constraint(equalTo: widthAnchor),
        ])
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        let radius = bounds.width / 4
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        if motionLayer == nil, let glyph, !glyph.visibleBounds.isEmpty {
            glyph.image.draw(in: imageFrame(for: glyph))
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { stopMotion() }
        super.setFrameSize(newSize)
    }

    func playMotion(delay: TimeInterval = 0) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion,
            window != nil, !isHiddenOrHasHiddenAncestor, !bounds.isEmpty,
            motionLayer == nil,
            let glyph, let stencil = glyph.stencil, !glyph.visibleBounds.isEmpty
        else { return }
        wantsLayer = true
        guard let layer else { return }
        let overlay = CALayer()
        let movingGlyph = CALayer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        CATransaction.setCompletionBlock { [weak self, weak overlay] in
            Task { @MainActor in
                guard let self, let overlay, self.motionLayer === overlay else { return }
                self.stopMotion()
            }
        }
        overlay.frame = bounds
        overlay.cornerRadius = bounds.width / 4
        overlay.masksToBounds = true
        movingGlyph.frame = imageFrame(for: glyph)
        movingGlyph.contents = stencil
        movingGlyph.contentsScale = window?.backingScaleFactor ?? 2
        layer.addSublayer(overlay)
        overlay.addSublayer(movingGlyph)
        motionLayer = overlay
        needsDisplay = true
        SettingsGlyphMotion.play(symbolName, on: movingGlyph, delay: delay)
        CATransaction.commit()
    }

    private func stopMotion() {
        guard let motionLayer else { return }
        motionLayer.removeFromSuperlayer()
        layer?.removeAnimation(forKey: "zshell.settings.icon.tile")
        self.motionLayer = nil
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil { stopMotion() }
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        stopMotion()
    }

    private func imageFrame(for glyph: Glyph) -> NSRect {
        NSRect(
            x: bounds.midX - glyph.visibleBounds.midX,
            y: bounds.midY - glyph.visibleBounds.midY,
            width: glyph.image.size.width,
            height: glyph.image.size.height
        )
    }

    private static func glyph(named name: String) -> Glyph? {
        if let glyph = glyphs[name] { return glyph }
        guard
            let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(
                    .init(pointSize: SettingsMetrics.rowSymbolSize, weight: .medium)
                        .applying(.init(paletteColors: [.white]))
                        .applying(.preferringMonochrome()))
        else { return nil }
        let stencil = image.cgImage(forProposedRect: nil, context: nil, hints: nil)
        let visible = stencil.map { visibleBounds(of: $0, size: image.size) } ?? NSRect(origin: .zero, size: image.size)
        let glyph = Glyph(image: image, stencil: stencil, visibleBounds: visible)
        glyphs[name] = glyph
        return glyph
    }

    private static func visibleBounds(of cgImage: CGImage, size: NSSize) -> NSRect {
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        var minX = bitmap.pixelsWide, minY = bitmap.pixelsHigh, maxX = -1, maxY = -1
        for y in 0 ..< bitmap.pixelsHigh {
            for x in 0 ..< bitmap.pixelsWide where (bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.5 {
                minX = min(minX, x); maxX = max(maxX, x)
                minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return .zero }
        let scaleX = size.width / CGFloat(bitmap.pixelsWide)
        let scaleY = size.height / CGFloat(bitmap.pixelsHigh)
        return NSRect(
            x: CGFloat(minX) * scaleX,
            y: CGFloat(bitmap.pixelsHigh - maxY - 1) * scaleY,
            width: CGFloat(maxX - minX + 1) * scaleX,
            height: CGFloat(maxY - minY + 1) * scaleY)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        stopMotion()
        needsDisplay = true
    }
}

@MainActor private enum SettingsGlyphMotion {
    private enum Behavior {
        case spin, gear, wiggle, lift, quarterTurn, pulse, write, horizontal, pop

        init(symbol: String) {
            switch symbol {
            case "arrow.clockwise", "arrow.triangle.2.circlepath", "arrow.3.trianglepath", "arrow.uturn.backward": self = .spin
            case "gearshape", "gearshape.fill": self = .gear
            case "bell", "bell.fill", "bell.badge.fill", "bell.slash.fill", "lock", "lock.shield",
                "line.3.horizontal.decrease.circle", "line.3.horizontal.decrease", "pawprint.fill",
                "wrench.and.screwdriver", "wrench.and.screwdriver.fill", "hammer", "puzzlepiece.extension",
                "hand.tap", "hand.draw.fill", "hand.raised.fill", "pin", "pin.fill", "pin.slash", "link",
                "paperclip", "trash", "trash.fill":
                self = .wiggle
            case "square.and.arrow.up", "arrow.up.circle", "arrow.down", "arrow.down.circle", "arrow.down.circle.fill",
                "arrow.down.square.fill", "square.and.arrow.down", "tray.and.arrow.down", "tray.full", "tray.full.fill",
                "doc.on.clipboard", "doc.on.doc", "clipboard", "clipboard.fill", "folder", "folder.fill",
                "folder.badge.plus", "paperplane", "paperplane.fill", "photo", "photo.stack.fill", "video", "video.fill",
                "film.fill", "shippingbox", "shippingbox.fill":
                self = .lift
            case "plus", "plus.circle", "square.grid.2x2", "sun.max.fill": self = .quarterTurn
            case "heart", "heart.fill", "waveform", "waveform.circle.fill", "waveform.path.ecg", "speaker.wave.2",
                "speaker.wave.2.fill", "mic.fill", "record.circle", "cpu", "network", "globe",
                "gauge.with.dots.needle.67percent", "chart.bar.fill", "chart.bar.xaxis", "chart.xyaxis.line", "power",
                "power.circle.fill":
                self = .pulse
            case "square.and.pencil", "note.text", "doc.text", "doc.text.fill", "doc.text.image", "doc.richtext",
                "doc.viewfinder", "text.alignleft", "envelope", "envelope.fill", "calendar", "calendar.badge.clock",
                "keyboard", "keyboard.badge.ellipsis", "terminal", "terminal.fill", "character.bubble":
                self = .write
            case "backward.fill", "forward.fill", "arrowshape.turn.up.left", "arrow.triangle.branch",
                "arrow.left.arrow.right.square", "chevron.left", "chevron.right", "slider.horizontal.3", "switch.2":
                self = .horizontal
            default: self = .pop
            }
        }

        var duration: TimeInterval {
            switch self {
            case .spin: 0.56
            case .gear: 0.52
            case .wiggle, .write: 0.54
            case .lift: 0.46
            case .quarterTurn, .horizontal: 0.44
            case .pulse: 0.58
            case .pop: 0.40
            }
        }

        func transform(at phase: Double, flipped: Bool) -> CATransform3D {
            guard phase > 0, phase < 1 else { return CATransform3DIdentity }
            let bell = sin(phase * .pi)
            let eased = 0.5 - 0.5 * cos(phase * .pi)
            var degrees = 0.0, offsetX = 0.0, offsetY = 0.0, scale = 1.0
            switch self {
            case .spin:
                degrees = eased * 360; scale += bell * 0.06
            case .gear:
                degrees = eased * 90; scale += bell * 0.05
            case .wiggle:
                degrees = sin(phase * .pi * 3) * 14 * bell; offsetY = -bell * 0.8; scale += bell * 0.06
            case .lift:
                degrees = sin(phase * .pi * 2) * 3.5; offsetY = -bell * 2.2; scale += bell * 0.08
            case .quarterTurn:
                degrees = eased * 90; scale += bell * 0.12
            case .pulse:
                let beat = phase < 0.5 ? sin(phase * .pi * 2) * 0.16 : sin((phase - 0.5) * .pi * 2) * 0.10
                scale += max(0, beat)
            case .write:
                degrees = -9 * bell; offsetX = sin(phase * .pi * 4) * 1.4 * bell
                offsetY = -abs(sin(phase * .pi * 2)) * 0.9 * bell; scale += bell * 0.05
            case .horizontal:
                offsetX = sin(phase * .pi * 2) * 2.2; scale += bell * 0.05
            case .pop:
                degrees = bell * 7; offsetY = -bell; scale += bell * 0.12
            }
            let sign = flipped ? 1.0 : -1.0
            var transform = CATransform3DMakeTranslation(offsetX, offsetY * sign, 0)
            transform = CATransform3DRotate(transform, degrees * sign * .pi / 180, 0, 0, 1)
            return CATransform3DScale(transform, scale, scale, 1)
        }
    }

    static func play(_ symbol: String, on glyph: CALayer, delay: TimeInterval) {
        let behavior = Behavior(symbol: symbol)
        let frames = Int(ceil(behavior.duration * 30))
        let animation = CAKeyframeAnimation(keyPath: "transform")
        animation.values = (0 ... frames).map {
            NSValue(caTransform3D: behavior.transform(at: Double($0) / Double(frames), flipped: glyph.isGeometryFlipped))
        }
        animation.beginTime = glyph.convertTime(CACurrentMediaTime() + delay, from: nil)
        animation.duration = behavior.duration
        animation.fillMode = .backwards
        glyph.add(animation, forKey: "zshell.settings.icon.glyph")
    }
}

// MARK: - Chrome

/// A hairline. Drawn rather than layer-filled so it re-resolves whenever the
/// effective appearance changes.
final class SettingsSeparatorView: NSView {
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: 1)
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setFill()
        let scale = window?.backingScaleFactor ?? 2
        NSRect(x: bounds.minX, y: floor(bounds.midY * scale) / scale, width: bounds.width, height: 1 / scale).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

/// One row inside a group: its vertical padding, and the hairline that separates
/// it from the row above. Both live here so hiding a conditional row takes its
/// separator with it.
private final class SettingsRowWrapper: NSView {
    let row: NSView
    private let separator = SettingsSeparatorView()
    private lazy var separatorHeight = separator.heightAnchor.constraint(equalToConstant: 1)
    private lazy var rowTop = row.topAnchor.constraint(equalTo: separator.bottomAnchor)
    private lazy var rowBottom = row.bottomAnchor.constraint(equalTo: bottomAnchor)
    private var hoverTrackingArea: NSTrackingArea?

    init(row: NSView) {
        self.row = row
        super.init(frame: .zero)

        separator.translatesAutoresizingMaskIntoConstraints = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(separator)
        addSubview(row)

        NSLayoutConstraint.activate([
            separator.topAnchor.constraint(equalTo: topAnchor),
            separator.leadingAnchor.constraint(
                equalTo: leadingAnchor, constant: SettingsMetrics.rowIconSize + SettingsMetrics.iconLabelGap + 4),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separatorHeight,
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            rowTop,
            rowBottom,
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func updateTrackingAreas() {
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let tracking = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(tracking)
        hoverTrackingArea = tracking
        super.updateTrackingAreas()
    }

    override func mouseEntered(with event: NSEvent) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
        layoutSubtreeIfNeeded()
        func animateIcons(in view: NSView) {
            guard !view.isHidden, !view.visibleRect.isEmpty, (view as? NSControl)?.isEnabled != false else { return }
            if let icon = view as? SettingsIconView {
                icon.playMotion()
                return
            }
            for child in view.subviews { animateIcons(in: child) }
        }
        animateIcons(in: row)
    }

    func setVisiblePosition(isFirst: Bool, isLast: Bool) {
        separator.isHidden = isFirst
        separatorHeight.constant = isFirst ? 0 : 1
        rowTop.constant = isFirst ? 0 : SettingsMetrics.rowVerticalInset
        rowBottom.constant = isLast ? 0 : -SettingsMetrics.rowVerticalInset
    }
}

/// Every child is pinned to the card's content width: a vertical stack's
/// `alignment = .width` otherwise leaves narrow groups hugging their content.
final class SettingsGroup: NSView {
    let headerTitle: String?
    private var headerLabel: NSTextField?
    private let rowStack = NSStackView()
    private var wrappers: [SettingsRowWrapper] = []
    private let continuesAbove: Bool
    private let continuesBelow: Bool

    init(header: String? = nil, rows: [NSView], continuesAbove: Bool = false, continuesBelow: Bool = false) {
        headerTitle = header
        self.continuesAbove = continuesAbove
        self.continuesBelow = continuesBelow
        super.init(frame: .zero)
        if continuesAbove || continuesBelow { clipsToBounds = true }

        rowStack.orientation = .vertical
        rowStack.alignment = .leading
        rowStack.spacing = 0
        rowStack.detachesHiddenViews = true
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        for row in rows {
            let wrapper = SettingsRowWrapper(row: row)
            wrappers.append(wrapper)
            rowStack.addArrangedSubview(wrapper)
            wrapper.widthAnchor.constraint(equalTo: rowStack.widthAnchor).isActive = true
        }

        addSubview(rowStack)
        var constraints: [NSLayoutConstraint] = [
            rowStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsMetrics.groupInset),
            rowStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -SettingsMetrics.groupInset),
            rowStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: continuesBelow ? 0 : -SettingsMetrics.groupInset),
        ]

        if let header {
            let label = NSTextField(wrappingLabelWithString: header)
            headerLabel = label
            label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
            label.maximumNumberOfLines = 0
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            constraints += [
                label.leadingAnchor.constraint(equalTo: rowStack.leadingAnchor),
                label.trailingAnchor.constraint(equalTo: rowStack.trailingAnchor),
                label.topAnchor.constraint(equalTo: topAnchor, constant: SettingsMetrics.groupInset),
                rowStack.topAnchor.constraint(
                    equalTo: label.bottomAnchor,
                    constant: SettingsMetrics.headerSpacing
                ),
            ]
        } else {
            constraints.append(rowStack.topAnchor.constraint(equalTo: topAnchor, constant: continuesAbove ? 0 : SettingsMetrics.groupInset))
        }

        NSLayoutConstraint.activate(constraints)
        updateVisibleRows()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func draw(_ dirtyRect: NSRect) {
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        NSColor.labelColor.withAlphaComponent(dark ? 0.045 : 0.025).setFill()
        // Table rows draw adjoining slices of one card, rounding only its outer corners.
        let radius = SettingsMetrics.groupCornerRadius
        var card = bounds
        if continuesAbove { card.size.height += radius }
        if continuesBelow {
            card.origin.y -= radius
            card.size.height += radius
        }
        NSBezierPath(roundedRect: card, xRadius: radius, yRadius: radius).fill()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func forEachScrollItem(_ visit: (NSView) -> Void) {
        if let headerLabel { visit(headerLabel) }
        for wrapper in wrappers where !wrapper.isHidden {
            // Scale controls around their own centers so they stay over their click targets.
            for child in wrapper.row.subviews {
                if let stack = child as? NSStackView {
                    stack.arrangedSubviews.forEach(visit)
                } else if child.subviews.contains(where: { $0 is SettingsIconView }) {
                    child.subviews.forEach(visit)
                } else {
                    visit(child)
                }
            }
        }
    }

    /// Shows or hides one row along with the separator above it.
    func setRowHidden(_ hidden: Bool, at index: Int) {
        guard wrappers.indices.contains(index), wrappers[index].isHidden != hidden else { return }
        wrappers[index].isHidden = hidden
        updateVisibleRows()
    }

    private func updateVisibleRows() {
        let visible = wrappers.filter { !$0.isHidden }
        isHidden = visible.isEmpty
        for (index, wrapper) in visible.enumerated() {
            wrapper.setVisiblePosition(isFirst: index == 0 && !continuesAbove, isLast: index == visible.count - 1 && !continuesBelow)
        }
    }
}
