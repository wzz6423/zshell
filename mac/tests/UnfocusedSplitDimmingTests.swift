import AppKit
import Combine
import QuartzCore
import SwiftUI

#if ZSHELL_FULL_INTEGRATION
    import ObjectiveC.runtime
    @testable import zshell
#endif

@MainActor
private enum DimmingTestRunner {
    private static var passed = 0
    private static var failed = 0

    #if ZSHELL_FULL_INTEGRATION
        private static let activeBackend =
            CommandLine.arguments.dropFirst().first.flatMap(TerminalBackend.init(rawValue:)) ?? .libghostty

        private static func applyIntegrationSettings() {
            let settings = AppSettings.shared
            settings.resetToDefaults()
            settings.terminalBackend = activeBackend
            settings.preserveTerminalSessions = false
            settings.restoreTerminalHistory = false
            settings.resumeAgentConversations = false
            settings.terminalStartupProgram = "/bin/cat"
            settings.automaticallyApplyTerminalProfiles = false
            settings.quickTerminalEnabled = false
        }
    #endif

    static func check(_ condition: Bool, _ message: String) {
        if condition {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL: \(message)\n", stderr)
        }
    }

    static func pump(_ duration: TimeInterval) {
        RunLoop.main.run(until: Date(timeIntervalSinceNow: duration))
    }

    static func renderInteriorRGB(of view: NSView, appearance: NSAppearance.Name, backingColor: NSColor) -> (
        r: CGFloat, g: CGFloat, b: CGFloat
    ) {
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 120))
        host.wantsLayer = true
        host.layer?.backgroundColor = backingColor.cgColor

        let window = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 120, height: 120),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host

        view.removeFromSuperview()
        view.frame = host.bounds
        host.addSubview(view)
        host.layoutSubtreeIfNeeded()
        view.needsDisplay = true
        host.displayIfNeeded()

        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            window.close()
            preconditionFailure("Could not allocate bitmap representation")
        }
        host.cacheDisplay(in: host.bounds, to: rep)
        let sampleX = rep.pixelsWide / 2
        let sampleY = rep.pixelsHigh / 2
        guard let color = rep.colorAt(x: sampleX, y: sampleY)?.usingColorSpace(.sRGB) else {
            window.close()
            preconditionFailure("Could not sample rendered pixel")
        }
        view.removeFromSuperview()
        window.close()
        return (color.redComponent, color.greenComponent, color.blueComponent)
    }

    static func luminance(_ rgb: (r: CGFloat, g: CGFloat, b: CGFloat)) -> CGFloat {
        0.2126 * rgb.r + 0.7152 * rgb.g + 0.0722 * rgb.b
    }

    static func verifySettingsPersistenceAndValidation() {
        let settings = AppSettings.shared
        settings.resetToDefaults()

        check(settings.dimUnfocusedSplits == false, "dimUnfocusedSplits defaults to false")
        check(
            AppSettings.unfocusedSplitDimOpacityMatchesDefault(settings.unfocusedSplitDimOpacity)
                && abs(settings.unfocusedSplitDimOpacity - 0.25) < 0.0001,
            "unfocusedSplitDimOpacity defaults to 0.25")
        check(settings.isAtDefaults, "settings reports isAtDefaults after resetToDefaults")
        let defaultConfig = settings.serializedConfig()
        check(!defaultConfig.contains("panes.dim-unfocused-splits"), "default config omits panes.dim-unfocused-splits")
        check(!defaultConfig.contains("panes.unfocused-split-dim-opacity"), "default config omits panes.unfocused-split-dim-opacity")

        settings.dimUnfocusedSplits = true
        check(!settings.isAtDefaults, "enabling dimUnfocusedSplits marks settings non-default")
        let enabledConfig = settings.serializedConfig()
        check(enabledConfig.contains("panes.dim-unfocused-splits = true"), "serialized config persists panes.dim-unfocused-splits = true")
        check(!enabledConfig.contains("panes.unfocused-split-dim-opacity"), "default dimming intensity remains omitted")

        settings.unfocusedSplitDimOpacity = 0.4
        let customConfig = settings.serializedConfig()
        check(customConfig.contains("panes.unfocused-split-dim-opacity = 0.4"), "serialized config persists custom dimming opacity")

        // Disabling the toggle keeps the saved dimming intensity in config.toml.
        settings.dimUnfocusedSplits = false
        check(!settings.isAtDefaults, "custom dim opacity stays non-default when toggle is off")
        let disabledWithCustom = settings.serializedConfig()
        check(!disabledWithCustom.contains("panes.dim-unfocused-splits"), "disabling omits false toggle")
        check(
            disabledWithCustom.contains("panes.unfocused-split-dim-opacity = 0.4"),
            "disabling toggle preserves saved dim opacity")

        // Boundary values stay within 0.05...0.55.
        settings.unfocusedSplitDimOpacity = 0.05
        check(abs(settings.unfocusedSplitDimOpacity - 0.05) < 0.0001, "lower bound 0.05 is accepted")
        settings.unfocusedSplitDimOpacity = 0.55
        check(abs(settings.unfocusedSplitDimOpacity - 0.55) < 0.0001, "upper bound 0.55 is accepted")

        // Programmatic invalid / out-of-range / non-finite assignments fall back to default 0.25.
        for invalid in [0.0, 0.049, -0.25, 0.551, 1.0, Double.nan, Double.infinity, -Double.infinity] {
            settings.unfocusedSplitDimOpacity = 0.4
            settings.unfocusedSplitDimOpacity = invalid
            check(
                abs(settings.unfocusedSplitDimOpacity - AppSettings.defaultUnfocusedSplitDimOpacity) < 0.0001,
                "invalid programmatic dim opacity \(invalid) falls back to 0.25")
        }

        // TOML parsing & import: valid dotted keys.
        let validDotted = TOML.parseStrictly(text: "panes.dim-unfocused-splits = true\npanes.unfocused-split-dim-opacity = 0.35\n")
        check(validDotted.malformed == nil, "dotted panes keys parse cleanly")
        settings.applyImported(validDotted.values)
        check(settings.dimUnfocusedSplits == true, "applyImported reads panes.dim-unfocused-splits")
        check(abs(settings.unfocusedSplitDimOpacity - 0.35) < 0.0001, "applyImported reads panes.unfocused-split-dim-opacity")

        // TOML [panes] table syntax.
        let validTable = TOML.parseStrictly(text: "[panes]\ndim-unfocused-splits = true\nunfocused-split-dim-opacity = 0.5\n")
        check(validTable.malformed == nil, "[panes] table syntax parses cleanly")
        settings.applyImported(validTable.values)
        check(settings.dimUnfocusedSplits == true && abs(settings.unfocusedSplitDimOpacity - 0.5) < 0.0001, "[panes] table applies")

        // Hand-edited out-of-range and wrong-type values fall back safely to defaults.
        for badOpacity in ["-0.1", "0", "0.04", "0.56", "1.0", "\"0.3\"", "true"] {
            let parsed = TOML.parseStrictly(text: "panes.dim-unfocused-splits = true\npanes.unfocused-split-dim-opacity = \(badOpacity)\n")
            check(parsed.malformed == nil, "TOML parses well-formed value \(badOpacity)")
            settings.applyImported(parsed.values)
            check(
                abs(settings.unfocusedSplitDimOpacity - 0.25) < 0.0001,
                "out-of-range or mistyped TOML value \(badOpacity) falls back to 0.25")
        }
        let wrongToggle = TOML.parseStrictly(text: "panes.dim-unfocused-splits = \"yes\"\n")
        check(wrongToggle.malformed == nil, "mistyped bool string parses as TOML string")
        settings.applyImported(wrongToggle.values)
        check(settings.dimUnfocusedSplits == false, "mistyped dim toggle falls back to false")

        // Non-finite tokens (nan / inf) are rejected by strict parser and skipped cleanly by lenient disk parser.
        let strictNaN = TOML.parseStrictly(text: "panes.unfocused-split-dim-opacity = nan\n")
        check(strictNaN.malformed != nil, "strict TOML rejects nan")
        let strictInf = TOML.parseStrictly(text: "panes.unfocused-split-dim-opacity = inf\n")
        check(strictInf.malformed != nil, "strict TOML rejects inf")

        let tempConfig = FileManager.default.temporaryDirectory
            .appendingPathComponent("zshell-dim-nan-\(UUID().uuidString).toml")
        defer { try? FileManager.default.removeItem(at: tempConfig) }
        try! "panes.dim-unfocused-splits = true\npanes.unfocused-split-dim-opacity = nan\n".write(
            to: tempConfig, atomically: true, encoding: .utf8)
        let lenient = TOML.parse(at: tempConfig) ?? [:]
        settings.applyImported(lenient)
        check(settings.dimUnfocusedSplits == true, "lenient parse keeps valid sibling key")
        check(abs(settings.unfocusedSplitDimOpacity - 0.25) < 0.0001, "lenient parse falls back to 0.25 for nan")

        // Round-trip through serializedConfig() -> parseStrictly -> applyImported.
        settings.dimUnfocusedSplits = true
        settings.unfocusedSplitDimOpacity = 0.45
        let exported = settings.serializedConfig()
        settings.resetToDefaults()
        check(settings.dimUnfocusedSplits == false && abs(settings.unfocusedSplitDimOpacity - 0.25) < 0.0001, "reset restores defaults")
        let reimported = TOML.parseStrictly(text: exported)
        check(reimported.malformed == nil, "exported config parses strictly")
        settings.applyImported(reimported.values)
        check(
            settings.dimUnfocusedSplits == true && abs(settings.unfocusedSplitDimOpacity - 0.45) < 0.0001, "round-trip preserves settings")

        settings.resetToDefaults()
    }

    static func verifyPaneFocusRingViewDimmingAndAppearance() {
        let settings = AppSettings.shared
        settings.resetToDefaults()
        Theme.reloadSelection(light: Theme.defaultLightThemeName, dark: Theme.defaultDarkThemeName, terminalOnly: false)

        let focused = PaneFocusRingView(isFocused: true)
        let unfocused = PaneFocusRingView(isFocused: false)
        focused.frame = NSRect(x: 0, y: 0, width: 120, height: 120)
        unfocused.frame = NSRect(x: 0, y: 0, width: 120, height: 120)

        // Hit testing must always pass through to the underlying pane.
        for view in [focused, unfocused] {
            for pt in [NSPoint(x: 0, y: 0), NSPoint(x: 60, y: 60), NSPoint(x: 119, y: 119)] {
                check(view.hitTest(pt) == nil, "PaneFocusRingView hitTest returns nil at \(pt)")
            }
            check(!view.isAccessibilityElement(), "PaneFocusRingView is hidden from accessibility")
        }

        // Disabled by default: neither focused nor unfocused dims.
        check(!focused.shouldDimUnfocusedPane && focused.effectiveDimOpacity == 0, "focused never dims when disabled")
        check(!unfocused.shouldDimUnfocusedPane && unfocused.effectiveDimOpacity == 0, "unfocused does not dim when disabled")

        // Dark appearance baseline (bright white backing behind overlay).
        let darkBaseline = luminance(renderInteriorRGB(of: unfocused, appearance: .darkAqua, backingColor: .white))
        let lightBaseline = luminance(renderInteriorRGB(of: unfocused, appearance: .aqua, backingColor: .black))

        // Enable dimming -> updates immediately via Combine.
        settings.dimUnfocusedSplits = true
        settings.unfocusedSplitDimOpacity = 0.2
        check(!focused.shouldDimUnfocusedPane && focused.effectiveDimOpacity == 0, "focused pane is never dimmed even when enabled")
        check(unfocused.shouldDimUnfocusedPane && abs(unfocused.effectiveDimOpacity - 0.2) < 0.001, "unfocused pane dims immediately")

        // Focused pane pixels stay identical when dimming is toggled.
        let focusedDarkDimOn = luminance(renderInteriorRGB(of: focused, appearance: .darkAqua, backingColor: .white))
        settings.dimUnfocusedSplits = false
        let focusedDarkDimOff = luminance(renderInteriorRGB(of: focused, appearance: .darkAqua, backingColor: .white))
        check(abs(focusedDarkDimOn - focusedDarkDimOff) < 0.01, "focused pane interior pixels are untouched by dimming")

        // Dark appearance dimming: blends bright backing toward dark Theme.background.
        settings.dimUnfocusedSplits = true
        settings.unfocusedSplitDimOpacity = 0.2
        let darkDim20 = luminance(renderInteriorRGB(of: unfocused, appearance: .darkAqua, backingColor: .white))
        settings.unfocusedSplitDimOpacity = 0.5
        check(abs(unfocused.effectiveDimOpacity - 0.5) < 0.001, "unfocused opacity updates immediately to 0.5")
        let darkDim50 = luminance(renderInteriorRGB(of: unfocused, appearance: .darkAqua, backingColor: .white))
        check(
            darkDim20 < darkBaseline - 0.08 && darkDim50 < darkDim20 - 0.12,
            "dark theme dims smoothly and scales with intensity (base=\(darkBaseline), 20%=\(darkDim20), 50%=\(darkDim50))")

        // Light appearance dimming: blends dark backing smoothly toward light Theme.background.
        settings.unfocusedSplitDimOpacity = 0.2
        let lightDim20 = luminance(renderInteriorRGB(of: unfocused, appearance: .aqua, backingColor: .black))
        settings.unfocusedSplitDimOpacity = 0.5
        let lightDim50 = luminance(renderInteriorRGB(of: unfocused, appearance: .aqua, backingColor: .black))
        check(
            lightDim20 > lightBaseline + 0.08 && lightDim50 > lightDim20 + 0.12,
            "light theme dims smoothly toward light canvas and scales with intensity (base=\(lightBaseline), 20%=\(lightDim20), 50%=\(lightDim50))"
        )

        // Focusing the unfocused pane clears dimming immediately; single-pane layout never dims.
        unfocused.setFocused(true)
        check(!unfocused.shouldDimUnfocusedPane && unfocused.effectiveDimOpacity == 0, "focusing clears dimming")
        unfocused.setFocused(false)
        check(unfocused.shouldDimUnfocusedPane, "losing focus restores dimming")
        unfocused.setSplitLayout(false)
        check(!unfocused.shouldDimUnfocusedPane && unfocused.effectiveDimOpacity == 0, "single-pane layout never dims")

        settings.resetToDefaults()
    }

    static func verifyFlashFocusedPane() {
        let settings = AppSettings.shared
        settings.resetToDefaults()

        func makeWindow(focused: PaneFocusRingView, unfocused: PaneFocusRingView) -> NSWindow {
            let window = NSWindow(
                contentRect: NSRect(x: -100_000, y: -100_000, width: 400, height: 240),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let content = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 240))
            focused.frame = NSRect(x: 0, y: 0, width: 195, height: 240)
            unfocused.frame = NSRect(x: 205, y: 0, width: 195, height: 240)
            content.addSubview(focused)
            content.addSubview(unfocused)
            window.contentView = content
            return window
        }

        let aFocused = PaneFocusRingView(isFocused: true)
        let aUnfocused = PaneFocusRingView(isFocused: false)
        let bFocused = PaneFocusRingView(isFocused: true)
        let bUnfocused = PaneFocusRingView(isFocused: false)
        for view in [aFocused, aUnfocused, bFocused, bUnfocused] {
            view.reduceMotionProvider = { false }
        }
        let windowA = makeWindow(focused: aFocused, unfocused: aUnfocused)
        let windowB = makeWindow(focused: bFocused, unfocused: bUnfocused)
        defer {
            windowA.close()
            windowB.close()
        }

        // 1. Window scoping + normal Core Animation fade-out.
        PaneFocusRingView.postFlash(in: windowA)
        check(aFocused.isFlashing, "focused pane in target window flashes")
        check(!aUnfocused.isFlashing, "unfocused pane in target window does not flash")
        check(!bFocused.isFlashing && !bUnfocused.isFlashing, "panes in another window do not flash")
        check(aFocused.hitTest(NSPoint(x: 50, y: 50)) == nil, "hitTest stays nil while flashing")
        let normalAnimation = aFocused.activeFlashLayer?.animation(forKey: PaneFocusRingView.flashAnimationKey)
        check(normalAnimation is CABasicAnimation, "normal flash attaches CABasicAnimation")
        if let basic = normalAnimation as? CABasicAnimation {
            check(abs(basic.duration - PaneFocusRingView.flashDuration) < 0.01, "flash animation uses ~0.45s duration")
        }
        pump(PaneFocusRingView.flashDuration + 0.12)
        check(!aFocused.isFlashing && aFocused.activeFlashLayer == nil, "normal flash cleans up after duration")

        // 2. Reduce Motion shows a brief static accent highlight with zero animations.
        aFocused.reduceMotionProvider = { true }
        PaneFocusRingView.postFlash(in: windowA)
        check(aFocused.isFlashing, "Reduce Motion flash shows static highlight")
        check(aFocused.activeFlashLayer?.opacity == 1, "Reduce Motion flash layer stays static at full opacity")
        check(aFocused.activeFlashLayer?.animationKeys() == nil, "Reduce Motion flash attaches zero Core Animations")
        pump(PaneFocusRingView.reducedMotionFlashDuration + 0.12)
        check(!aFocused.isFlashing && aFocused.activeFlashLayer == nil, "Reduce Motion static highlight clears after ~0.35s")

        // 3. Re-triggering replaces the previous in-flight flash cleanly.
        aFocused.reduceMotionProvider = { false }
        PaneFocusRingView.postFlash(in: windowA)
        let firstLayer = aFocused.activeFlashLayer
        check(firstLayer != nil, "first flash creates overlay layer")
        PaneFocusRingView.postFlash(in: windowA)
        let secondLayer = aFocused.activeFlashLayer
        check(secondLayer != nil && secondLayer !== firstLayer, "second flash replaces previous layer")
        check(firstLayer?.superlayer == nil, "superseded flash layer is detached")

        // 4. Focus change cancels any in-flight flash immediately.
        aFocused.setFocused(false)
        check(!aFocused.isFlashing && aFocused.activeFlashLayer == nil, "losing focus cancels in-flight flash immediately")
        aFocused.setFocused(true)

        // 5. Detaching from window cancels any in-flight flash and stops observing.
        PaneFocusRingView.postFlash(in: windowA)
        check(aFocused.isFlashing, "flash starts before detach")
        let host = aFocused.superview!
        aFocused.removeFromSuperview()
        check(!aFocused.isFlashing && aFocused.activeFlashLayer == nil, "detaching from window cancels in-flight flash")
        PaneFocusRingView.postFlash(in: windowA)
        check(!aFocused.isFlashing, "detached view ignores window flash notifications")
        host.addSubview(aFocused)

        // 6. Single-pane layout does not flash.
        aFocused.setSplitLayout(false)
        PaneFocusRingView.postFlash(in: windowA)
        check(!aFocused.isFlashing, "single-pane overlay does not flash")
        aFocused.setSplitLayout(true)
        PaneFocusRingView.postFlash(in: windowA)
        check(aFocused.isFlashing, "re-attached split overlay flashes cleanly")
        aFocused.cancelFlash()
    }

    static func verifySettingsSearchAndCommandCatalog() {
        let settings = AppSettings.shared
        settings.resetToDefaults()
        AppLocalization.apply(.english)

        // SettingsSearch finds both settings when enabled and hides dependent slider when disabled.
        var visibility = SettingsVisibility.current
        visibility.dimUnfocusedSplits = false
        let toggleResults = SettingsSearchIndex.results(for: "panes.dim-unfocused-splits", visibility: visibility)
        check(
            toggleResults.contains { $0.category == .appearance && $0.title == "Dim unfocused splits" && $0.section == "Panes" },
            "SettingsSearch finds Dim unfocused splits by config key when off")
        let hiddenSlider = SettingsSearchIndex.results(for: "panes.unfocused-split-dim-opacity", visibility: visibility)
        check(hiddenSlider.isEmpty, "SettingsSearch hides Dimming intensity while Dim unfocused splits is off")

        visibility.dimUnfocusedSplits = true
        let visibleSlider = SettingsSearchIndex.results(for: "panes.unfocused-split-dim-opacity", visibility: visibility)
        check(
            visibleSlider.contains { $0.category == .appearance && $0.title == "Dimming intensity" && $0.section == "Panes" },
            "SettingsSearch finds Dimming intensity by config key when on")
        let flashResults = SettingsSearchIndex.results(for: "flash-focused-pane", visibility: visibility)
        check(
            flashResults.contains { $0.category == .shortcuts && $0.title == "Flash Focused Pane" && $0.section == "Panes" },
            "SettingsSearch finds Flash Focused Pane in Shortcuts > Panes")

        // AppCommand catalog & zero default shortcut conflicts.
        let flash = AppCommand.flashFocusedPane
        check(flash.rawValue == "flash-focused-pane", "flashFocusedPane rawValue is flash-focused-pane")
        check(flash.category == .panes, "flashFocusedPane category is .panes")
        check(flash.title == "Flash Focused Pane", "flashFocusedPane title is Flash Focused Pane")
        check(flash.supportsShortcut, "flashFocusedPane supports custom shortcuts")
        check(flash.defaultShortcut == nil, "flashFocusedPane has nil defaultShortcut")
        check(AppCommand.identified(by: "flash-focused-pane") == .flashFocusedPane, "identified resolves flash-focused-pane")

        var seenDefaults: [String: AppCommand] = [:]
        for command in AppCommand.allCases {
            guard let binding = command.defaultShortcut else { continue }
            let key = binding.persistedValue
            check(seenDefaults[key] == nil, "no default shortcut collision for \(command.rawValue) (\(binding.displayString))")
            seenDefaults[key] = command
        }

        // Verify ⌘⇧H stays owned by copyTerminalHint and conflicts cleanly if assigned to flashFocusedPane.
        let copyHintChord = CommandShortcut(character: "h", modifiers: [.command, .shift])
        check(AppCommand.copyTerminalHint.defaultShortcut == copyHintChord, "copyTerminalHint keeps ⌘⇧H")
        check(
            settings.setCommandShortcut(copyHintChord, for: .flashFocusedPane) == .command(.copyTerminalHint),
            "assigning ⌘⇧H to flashFocusedPane reports conflict with copyTerminalHint")

        // User can bind a non-conflicting shortcut, serialize it, and clear it.
        let customChord = CommandShortcut(character: "h", modifiers: [.control, .option])
        check(settings.setCommandShortcut(customChord, for: .flashFocusedPane) == nil, "non-conflicting shortcut binds cleanly")
        check(settings.resolvedCommandShortcut(for: .flashFocusedPane) == customChord, "resolved shortcut matches custom binding")
        check(
            settings.serializedConfig().contains("shortcuts.flash-focused-pane = \"\(customChord.persistedValue)\""),
            "custom flashFocusedPane shortcut serializes to config.toml")
        check(settings.setCommandShortcut(nil, for: .flashFocusedPane) == nil, "clearing flashFocusedPane shortcut succeeds")
        check(settings.resolvedCommandShortcut(for: .flashFocusedPane) == nil, "cleared flashFocusedPane returns nil")
        settings.resetToDefaults()
    }

    static func verifyQuickTerminalWorkspaceView() {
        let settings = AppSettings.shared
        #if ZSHELL_FULL_INTEGRATION
            applyIntegrationSettings()
            let s1 = TerminalSession(initialDirectory: NSTemporaryDirectory(), allowsPersistence: false)
            let s2 = TerminalSession(initialDirectory: NSTemporaryDirectory(), allowsPersistence: false)
        #else
            settings.resetToDefaults()
            let s1 = TerminalSession()
            let s2 = TerminalSession()
        #endif

        let p1 = Pane(content: .session(s1))
        let qtTab = PaneTab(layout: .pane(p1), focusedPaneID: p1.id)
        let qtView = QuickTerminalWorkspaceView(tab: qtTab, split: { _ in }, close: {})
        let qtWindow = NSWindow(
            contentRect: NSRect(x: -100_000, y: -100_000, width: 640, height: 360),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        qtWindow.isReleasedWhenClosed = false
        qtView.frame = NSRect(x: 0, y: 0, width: 640, height: 360)
        qtWindow.contentView = qtView
        qtView.layoutSubtreeIfNeeded()
        defer {
            #if ZSHELL_FULL_INTEGRATION
                s1.terminate()
                s2.terminate()
                let deadline = Date().addingTimeInterval(1.5)
                while (!s1.hasExited || !s2.hasExited) && Date() < deadline {
                    pump(0.05)
                }
                pump(0.1)
            #endif
            qtWindow.contentView = nil
            qtWindow.close()
        }

        settings.dimUnfocusedSplits = true
        settings.unfocusedSplitDimOpacity = 0.35
        pump(0.05)

        let singleOverlay = qtView.focusOverlay(for: p1.id)
        check(singleOverlay != nil, "Quick Terminal mounts focus overlay")
        check(singleOverlay?.isSplitLayout == false, "single-pane Quick Terminal overlay is not in split layout")
        check(singleOverlay?.shouldDimUnfocusedPane == false, "single-pane Quick Terminal is never dimmed")
        check(singleOverlay?.hitTest(NSPoint(x: 20, y: 20)) == nil, "Quick Terminal overlay passes through hitTest")

        func waitUntil(timeout: TimeInterval = 2.0, _ condition: () -> Bool) {
            let deadline = Date().addingTimeInterval(timeout)
            while !condition() && Date() < deadline {
                pump(0.05)
            }
        }

        func overlayState(_ overlay: PaneFocusRingView?) -> String {
            guard let overlay else { return "nil" }
            return
                "(isFocused=\(overlay.isFocused), isSplitLayout=\(overlay.isSplitLayout), shouldDimUnfocusedPane=\(overlay.shouldDimUnfocusedPane))"
        }

        // Split Quick Terminal into two panes.
        let p2 = Pane(content: .session(s2))
        qtTab.split(p2, toward: .right)
        waitUntil {
            guard let first = qtView.focusOverlay(for: p1.id), let second = qtView.focusOverlay(for: p2.id) else {
                return false
            }
            return first.isSplitLayout && !first.isFocused && first.shouldDimUnfocusedPane
                && second.isSplitLayout && second.isFocused && !second.shouldDimUnfocusedPane
        }
        qtView.layoutSubtreeIfNeeded()

        let o1 = qtView.focusOverlay(for: p1.id)
        let o2 = qtView.focusOverlay(for: p2.id)
        let splitDiag =
            "focusedPaneID=\(qtTab.focusedPaneID), p1=\(p1.id), p2=\(p2.id), o1=\(overlayState(o1)), o2=\(overlayState(o2))"
        check(o1 != nil && o2 != nil, "both Quick Terminal splits have overlays (\(splitDiag))")
        check(qtTab.focusedPaneID == p2.id, "newly split Quick Terminal pane receives focus (\(splitDiag))")
        check(
            o2?.isSplitLayout == true && o2?.isFocused == true && o2?.shouldDimUnfocusedPane == false,
            "focused Quick Terminal split is not dimmed (\(splitDiag))")
        check(
            o1?.isSplitLayout == true && o1?.isFocused == false && o1?.shouldDimUnfocusedPane == true
                && abs((o1?.effectiveDimOpacity ?? 0) - 0.35) < 0.001,
            "unfocused Quick Terminal split dims at configured opacity (\(splitDiag))")
        check(
            o1?.superview?.subviews.last === o1 && o2?.superview?.subviews.last === o2,
            "Quick Terminal overlays stay topmost in container")

        // Intensity updates immediately on Quick Terminal unfocused split.
        settings.unfocusedSplitDimOpacity = 0.5
        check(abs((o1?.effectiveDimOpacity ?? 0) - 0.5) < 0.001, "Quick Terminal unfocused split updates opacity immediately")

        // Flash focused pane in Quick Terminal targets only focused pane.
        o1?.reduceMotionProvider = { false }
        o2?.reduceMotionProvider = { false }
        qtView.flashFocusedPane()
        check(o2?.isFlashing == true && o1?.isFlashing == false, "Quick Terminal flash targets only the focused split")
        o2?.cancelFlash()

        // Switch focus to p1 -> dimming swaps once DispatchQueue.main delivers focusedPaneID.
        qtTab.focusPane(p1.id)
        waitUntil {
            o1?.shouldDimUnfocusedPane == false && o2?.shouldDimUnfocusedPane == true
        }
        let swapDiag =
            "focusedPaneID=\(qtTab.focusedPaneID), p1=\(p1.id), p2=\(p2.id), o1=\(overlayState(o1)), o2=\(overlayState(o2))"
        check(
            o1?.shouldDimUnfocusedPane == false && o2?.shouldDimUnfocusedPane == true,
            "focus switch swaps Quick Terminal dimming (\(swapDiag))")

        // Remove second pane -> back to single pane, dimming clears.
        _ = qtTab.removePane(p2.id)
        waitUntil {
            o1?.isSplitLayout == false && o1?.shouldDimUnfocusedPane == false
        }
        let collapseDiag =
            "focusedPaneID=\(qtTab.focusedPaneID), p1=\(p1.id), p2=\(p2.id), o1=\(overlayState(o1)), o2=\(overlayState(o2))"
        check(
            o1?.isSplitLayout == false && o1?.shouldDimUnfocusedPane == false,
            "collapsing Quick Terminal clears dimming (\(collapseDiag))")

        settings.resetToDefaults()
    }

    #if ZSHELL_FULL_INTEGRATION
        static func verifyFullAppIntegration() {
            let settings = AppSettings.shared
            applyIntegrationSettings()

            // 1. SettingsAppearancePane binds switch & slider and hides/shows row 3.
            let appearancePane = SettingsAppearancePane()
            let settingsWindow = NSWindow(
                contentRect: NSRect(x: -100_000, y: -100_000, width: 720, height: 640),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )
            settingsWindow.isReleasedWhenClosed = false
            settingsWindow.contentViewController = appearancePane
            appearancePane.view.layoutSubtreeIfNeeded()
            func descendants(_ root: NSView) -> [NSView] {
                [root] + root.subviews.flatMap(descendants)
            }
            let dimSlider = descendants(appearancePane.view)
                .compactMap { $0 as? NSSlider }
                .first { $0.accessibilityLabel() == String(localized: "Unfocused split dimming intensity") }
            check(dimSlider != nil, "SettingsAppearancePane mounts Unfocused split dimming intensity slider")
            check(dimSlider?.isHiddenOrHasHiddenAncestor == true, "dimming slider row starts hidden when toggle is off")
            settings.dimUnfocusedSplits = true
            pump(0.05)
            appearancePane.view.layoutSubtreeIfNeeded()
            check(dimSlider?.isHiddenOrHasHiddenAncestor == false, "dimming slider row becomes visible when toggle is on")
            dimSlider?.doubleValue = 0.45
            dimSlider?.sendAction(dimSlider?.action, to: dimSlider?.target)
            check(abs(settings.unfocusedSplitDimOpacity - 0.45) < 0.001, "dragging dimming slider updates AppSettings")
            settingsWindow.close()

            // 2. AppMenuController & CommandPalette integration for Flash Focused Pane.
            let app = IntegrationApp.shared as! IntegrationApp
            AppMenuController.shared.install()
            let manager = TerminalManager()
            let project = manager.selectedProject!
            project.newSession(commandArguments: ["/bin/cat"])
            let mainWindow = NSWindow(
                contentRect: NSRect(x: -100_000, y: -100_000, width: 1000, height: 640),
                styleMask: [.titled, .resizable],
                backing: .buffered,
                defer: false
            )
            mainWindow.isReleasedWhenClosed = false
            manager.attach(to: mainWindow)
            app.fixtureWindow = mainWindow
            mainWindow.contentView = NSHostingView(rootView: ContentView(manager: manager))
            mainWindow.orderFront(nil)
            pump(0.25)

            let tabsMenu = AppMenuController.submenu(.tabs, in: NSApp.mainMenu!)!
            let flashItem = tabsMenu.items.first { $0.identifier?.rawValue == AppCommand.flashFocusedPane.rawValue }
            check(flashItem != nil, "Window > Tabs contains Flash Focused Pane menu item")
            check(flashItem?.keyEquivalent.isEmpty == true, "Flash Focused Pane menu item has no default key equivalent")
            let singleValid = (flashItem?.target as? NSMenuItemValidation)?.validateMenuItem(flashItem!) ?? false
            check(!singleValid, "Flash Focused Pane menu item is disabled on single-pane tab")
            check(PaletteCommand.flashFocusedPaneCommands().isEmpty, "Command Palette omits Flash Focused Pane on single-pane tab")

            project.splitRight()
            let splitDeadline = Date().addingTimeInterval(5.0)
            var rings = descendants(mainWindow.contentView!).compactMap { $0 as? PaneFocusRingView }
            while rings.count != 2 && Date() < splitDeadline {
                pump(0.05)
                rings = descendants(mainWindow.contentView!).compactMap { $0 as? PaneFocusRingView }
            }
            let splitValid = (flashItem?.target as? NSMenuItemValidation)?.validateMenuItem(flashItem!) ?? false
            check(splitValid, "Flash Focused Pane menu item enables on split tab")
            let palette = PaletteCommand.flashFocusedPaneCommands()
            check(palette.map(\.id) == ["flash-focused-pane"], "Command Palette exposes Flash Focused Pane on split tab")

            check(rings.count == 2, "split tab mounts two PaneFocusRingViews")
            let focusedRing = rings.first { $0.isFocused }
            let unfocusedRing = rings.first { !$0.isFocused }
            check(focusedRing != nil && unfocusedRing != nil, "split tab has one focused and one unfocused ring")
            check(
                focusedRing?.shouldDimUnfocusedPane == false && unfocusedRing?.shouldDimUnfocusedPane == true,
                "main split tab dims only unfocused pane")

            TerminalManager.flashFocusedPane()
            check(
                focusedRing?.isFlashing == true && unfocusedRing?.isFlashing == false,
                "TerminalManager.flashFocusedPane flashes only active pane")
            focusedRing?.cancelFlash()

            settings.setCommandEnabled(false, for: .flashFocusedPane)
            let disabledValid = (flashItem?.target as? NSMenuItemValidation)?.validateMenuItem(flashItem!) ?? false
            check(!disabledValid, "disabling flashFocusedPane disables menu item")
            check(palette.compactMap { $0.configured(using: settings) }.isEmpty, "disabling flashFocusedPane hides palette item")
            settings.setCommandEnabled(true, for: .flashFocusedPane)

            TerminalManager.prepareForApplicationQuit(endAll: true)
            pump(0.4)
            _ = try? PTYMuxCommandLine.exchange(method: "shutdown", timeout: 0.5)
            app.fixtureWindow = nil
            mainWindow.contentView = nil
            mainWindow.orderOut(nil)
            mainWindow.close()
            settings.resetToDefaults()
        }
    #endif

    static func runAll() {
        verifySettingsPersistenceAndValidation()
        verifyPaneFocusRingViewDimmingAndAppearance()
        verifyQuickTerminalWorkspaceView()
        verifyFlashFocusedPane()
        verifySettingsSearchAndCommandCatalog()
        #if ZSHELL_FULL_INTEGRATION
            verifyFullAppIntegration()
        #endif
        print("UnfocusedSplitDimmingTests: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}

#if ZSHELL_FULL_INTEGRATION
    @MainActor
    private final class IntegrationApp: NSApplication {
        weak var fixtureWindow: NSWindow?
        override var keyWindow: NSWindow? { fixtureWindow }
        override var isActive: Bool { true }
    }

    extension NSWindow {
        @objc(dimTest_isKeyWindow) fileprivate func dimTest_isKeyWindow() -> Bool {
            NSApp.keyWindow === self
        }
    }
#endif

@main
@MainActor
struct UnfocusedSplitDimmingTestsMain {
    static func main() {
        #if ZSHELL_FULL_INTEGRATION
            if PTYMuxCommandLine.shouldRunChild { PTYMuxCommandLine.runChild() }
            if PTYMuxCommandLine.shouldRunRelay { PTYMuxRelay.run() }
            if PTYMuxCommandLine.shouldRunDaemon { PTYMuxCommandLine.runDaemon() }
            let app = IntegrationApp.shared as! IntegrationApp
            app.setActivationPolicy(.prohibited)
            app.finishLaunching()
            QuickTerminalOffscreen.install()
            method_exchangeImplementations(
                class_getInstanceMethod(NSWindow.self, #selector(getter: NSWindow.isKeyWindow))!,
                class_getInstanceMethod(NSWindow.self, #selector(NSWindow.dimTest_isKeyWindow))!)
            Timer.scheduledTimer(withTimeInterval: 0.05, repeats: false) { _ in
                MainActor.assumeIsolated {
                    DimmingTestRunner.runAll()
                }
            }
            app.run()
        #else
            NSApplication.shared.setActivationPolicy(.prohibited)
            DimmingTestRunner.runAll()
        #endif
    }
}
