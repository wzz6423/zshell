//
//  ZshellTerminalView+Ghostty.swift
//  zshell
//

import AppKit
import Combine
import GhosttyTerminal
import GhosttyTheme

/// The libghostty half of Zshell's terminal backend: starting the emulator,
/// rendering Zshell's settings into Ghostty's config, and translating Ghostty's
/// delegate callbacks into ``TerminalBackendEvents``.
///
/// Nothing above `ZshellTerminalView` names a Ghostty type, so a second backend
/// only has to satisfy ``TerminalBackendSurface`` — it does not have to
/// re-implement any of this.
extension ZshellTerminalView {
    // MARK: - Lifecycle

    func start(launch: TerminalLaunch) {
        foregroundProcessProvider = launch.foregroundProcessProvider
        reportsLocalWorkingDirectory = launch.reportsLocalWorkingDirectory
        launchCommand = launch.commandLine
        launchTerm =
            launch.environment["TERM"].flatMap {
                TerminalLaunchSettings.isValidTermName($0) ? $0 : nil
            } ?? TerminalLaunchSettings.defaultTerm
        launchShellIntegration =
            launch.foregroundProcessProvider == nil && !launch.usesZsh
                && launch.interactiveShell.map({ ($0 as NSString).lastPathComponent != "bash" }) == true
            ? Self.shellIntegration(for: launch.interactiveShell) : "none"
        supportsInputSelection = launch.usesZsh
        let controller = TerminalController(
            configSource: .none,
            theme: ghosttyTheme(),
            terminalConfiguration: terminalConfiguration(command: launch.commandLine)
        )
        ghosttyController = controller
        controller.onBufferMayChange = { [weak self] in self?.invalidateLogContents() }
        delegate = self
        configuration = TerminalSurfaceOptions(
            backend: .exec,
            workingDirectory: launch.workingDirectory,
            envVars: launch.environment
        )
        self.controller = controller
        applyAppearance()
        scrollSettingsObservation = Publishers.CombineLatest3(
            AppSettings.shared.$mouseScrollMultiplier.removeDuplicates(),
            AppSettings.shared.$trackpadScrollMultiplier.removeDuplicates(),
            AppSettings.shared.$confirmUnsafePaste.removeDuplicates()
        )
        .dropFirst()
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.applyAppearance() }
    }

    func syncPasteProtectionConfigurationIfNeeded() {
        guard appliedConfirmUnsafePaste != AppSettings.shared.confirmUnsafePaste else { return }
        applyAppearance()
    }

    /// Reconfigures libghostty in place when appearance, font, or terminal
    /// input settings change. Ghostty also uses these values for OSC 10/11
    /// queries, so reported defaults always match the visible theme.
    func applyAppearance() {
        guard let ghosttyController else { return }
        invalidatePaddingGeometry()
        _ = ghosttyController.setTerminalConfiguration(
            terminalConfiguration(command: launchCommand)
        )
        _ = ghosttyController.setTheme(ghosttyTheme())
        let isDark =
            NSApp.effectiveAppearance.bestMatch(
                from: [.darkAqua, .aqua]
            ) == .darkAqua
        ghosttyController.setColorScheme(isDark ? .dark : .light)
        didRender()
    }

    /// Releases the surface. The view itself stays in the layout so teardown
    /// never pulls a pane out from under SwiftUI mid-frame.
    func detach() {
        invalidateLogContents()
        cachedViewportText = nil
        resetPaddingBackground()
        ghosttyController?.onBufferMayChange = nil
        hintMode.dismiss(restoringFocus: false)
        foregroundProcessProvider = nil
        stopSelectionAutoscroll()
        scrollSettingsObservation = nil
        controller = nil
        ghosttyController = nil
    }

    // MARK: - Configuration

    func updateCursorClickToMove() {
        let enabled = foregroundPid.map { ZshellAgentKind.recognizeBuiltin(processID: $0) != .claude } ?? true
        guard enabled != nativeCursorClickToMove else { return }
        // Shell prompt marks can survive inside a TUI. Let the AI editor own
        // movement there, or Ghostty's mouse-up emits a second set of arrows.
        nativeCursorClickToMove = enabled
        _ = ghosttyController?.setTerminalConfiguration(terminalConfiguration(command: launchCommand))
    }

    private func terminalConfiguration(command: String) -> TerminalConfiguration {
        let settings = AppSettings.shared
        let family =
            profileAppearance.effectiveFontFamily.isEmpty
            ? TerminalFont.bundledFamily : profileAppearance.effectiveFontFamily
        return TerminalConfiguration { builder in
            builder.withCustom("font-family", "")
            builder.withFontFamily(family)
            if !settings.fontFallbackFamily.isEmpty,
                settings.fontFallbackFamily != family
            {
                builder.withFontFamily(settings.fontFallbackFamily)
            }
            // Keep Zshell's bundled icon font last in the explicit fallback
            // chain. The leading reset prevents the wrapper base config from
            // contributing an implicit family before the user's ordered list.
            builder.withCustom("font-family", "Symbols Nerd Font Mono")
            builder.withFontSize(Float(fontZoom.size(basedOn: profileAppearance.effectiveFontSize)))
            builder.withCustom("font-feature", "")
            for feature in TerminalFontFeatures(settings.fontFeatures, ligatures: settings.fontLigatures).features {
                builder.withCustom("font-feature", feature.ghosttyValue)
            }
            // Always set explicitly: the wrapper's ConfigSource.none base
            // config injects the package default `font-thicken = true`, and
            // only a later entry in the rendered config overrides it.
            builder.withFontThicken(settings.fontThicken)
            builder.withFontThickenStrength(settings.fontThickenStrength)
            let lineHeightAdjustment = Int(
                ((settings.terminalLineHeight - 1) * 100).rounded()
            )
            builder.withCustom("adjust-cell-height", "\(lineHeightAdjustment)%")
            let cellWidthAdjustment = Int(((settings.terminalCellWidth - 1) * 100).rounded())
            builder.withCustom("adjust-cell-width", "\(cellWidthAdjustment)%")
            let trackpadScroll = TerminalScrollSettings.validMultiplier(settings.trackpadScrollMultiplier)
            let mouseScroll =
                TerminalScrollSettings.validMultiplier(settings.mouseScrollMultiplier)
                * TerminalScrollSettings.ghosttyWheelMultiplier
            builder.withCustom("mouse-scroll-multiplier", "precision:\(TOML.number(trackpadScroll)),discrete:\(TOML.number(mouseScroll))")
            builder.withCursorStyle(profileAppearance.effectiveCursorShape.ghosttyValue)
            if profileAppearance.effectiveCursorShape == .bar {
                let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
                builder.withCustom("adjust-cursor-thickness", String(Int(scale)))
            }
            builder.withCursorStyleBlink(profileAppearance.effectiveCursorBlinking)
            // Zshell's insets around the grid live inside ghostty as
            // window-padding so its color follows the selected extension
            // policy while text keeps at least 10pt at the sides and 8pt at
            // the top/bottom. Balance splits sub-cell
            // remainder across both edges instead of leaving a reserved strip
            // below the final row. Git context is cached per terminal root so
            // tab selection no longer resizes through an intermediate toolbar
            // state and makes that balanced origin move twice.
            builder.withWindowPaddingX(10)
            builder.withWindowPaddingY(8)
            builder.withCustom("window-padding-balance", "true")
            builder.withCustom("window-padding-color", settings.terminalPaddingColor.ghosttyValue)
            // Zshell owns the app-level command map. Leaving Ghostty's defaults
            // installed makes its performKeyEquivalent intercept shortcuts
            // such as Cmd-T, Cmd-N, Cmd-D, Cmd-K, and project/tab navigation
            // before SwiftUI's command menu can handle them.
            builder.withCustom("keybind", "clear")
            // Reinstall only terminal-local editing and scrolling bindings.
            // These preserve the native macOS shell experience without
            // reclaiming any shortcut owned by Zshell's command menus.
            for keybind in [
                "alt+left=esc:b",
                "alt+right=esc:f",
                "super+left=text:\\x01",
                "super+right=text:\\x05",
                "super+backspace=text:\\x15",
                "super+home=scroll_to_top",
                "super+end=scroll_to_bottom",
                "super+page_up=scroll_page_up",
                "super+page_down=scroll_page_down",
            ] {
                builder.withCustom("keybind", keybind)
            }
            if settings.shiftEnterNewline {
                builder.withCustom("keybind", "shift+enter=text:\\x0a")
                builder.withCustom("keybind", "shift+numpad_enter=text:\\x0a")
            }
            builder.withCustom("command", "shell:\(command)")
            // Ghostty can synthesize TERM after surface environment entries.
            // Freeze its config to this launch, including renderer reattaches.
            builder.withCustom("term", launchTerm)
            if !reportsLocalWorkingDirectory {
                // A remote job may already have exited before we attach. Its
                // status belongs to the session, not Ghostty's launch warning.
                builder.withCustom("abnormal-command-exit-runtime", "0")
            }
            // The launch command is a `/bin/sh -c` shim, so `detect` would
            // miss the final login shell and never emit its OSC 133 prompts.
            // Prompt markers distinguish the editable command line from
            // terminal output, so clicks can move the shell cursor without
            // stealing mouse events from full-screen terminal programs.
            builder.withCustom("shell-integration", launchShellIntegration)
            let nativeClick = !isReadOnly && nativeCursorClickToMove && !usesPersistentPromptEditing
            builder.withCustom("cursor-click-to-move", nativeClick ? "true" : "false")
            // Disable reporting in place so native hover and selection never
            // generate TUI mouse input while the surface is locked.
            builder.withCustom("mouse-reporting", isReadOnly ? "false" : "true")
            // Zshell applies this after mouseUp so the app setting remains the
            // single source of truth instead of Ghostty copying first.
            builder.withCustom("copy-on-select", "false")
            // The previous backend retained 500 rows. Ghostty budgets bytes
            // instead, so use a small per-surface cap with enough room for at
            // least that many normally sized rows while keeping synchronous
            // history exports bounded.
            builder.withCustom("scrollback-limit", "4194304")
            // Keep macOS text composition available by default so input
            // sources such as Polish Pro can produce Option-key characters.
            // Users who rely on terminal Meta bindings can opt back in.
            builder.withCustom(
                "macos-option-as-alt",
                settings.macosOptionAsAlt ? "true" : "false"
            )
            builder.withCustom("scrollbar", "never")
            builder.withCustom("minimum-contrast", TOML.number(settings.terminalMinimumContrast))
            builder.withBackgroundOpacity(backgroundOpacity)
            // Terminal-program clipboard access via OSC 52, matching the
            // Ghostty app defaults: reads prompt the user per request
            // (TerminalSession presents the confirmation sheet) and writes
            // are allowed so OSC 52 copy from remote tmux/vim works. Never
            // `allow` reads without a prompt — that lets any program whose
            // output reaches the terminal, including a remote SSH host,
            // silently exfiltrate the macOS clipboard through the PTY.
            // Paste protection follows `settings.confirmUnsafePaste` (default
            // off). Set all three explicitly so the wrapper's base config
            // can never drift them.
            let confirmUnsafePaste = settings.confirmUnsafePaste
            appliedConfirmUnsafePaste = confirmUnsafePaste
            builder.withCustom("clipboard-read", "ask")
            builder.withCustom("clipboard-write", "allow")
            builder.withCustom("clipboard-paste-protection", confirmUnsafePaste ? "true" : "false")
        }
    }

    /// Ghostty can only inject known shell integrations. A direct command has
    /// no interactive prompt, so it deliberately keeps injection disabled.
    private static func shellIntegration(for shellPath: String?) -> String {
        guard let shellPath else { return "none" }
        switch (shellPath as NSString).lastPathComponent {
        case "bash", "elvish", "fish", "nushell", "zsh":
            return (shellPath as NSString).lastPathComponent
        default:
            return "none"
        }
    }

    private func ghosttyTheme() -> GhosttyTerminal.TerminalTheme {
        GhosttyTerminal.TerminalTheme(
            light: profileAppearance.theme(dark: false).toTerminalConfiguration(),
            dark: profileAppearance.theme(dark: true).toTerminalConfiguration()
        )
    }
}

// MARK: - libghostty surface callbacks

extension ZshellTerminalView: TerminalSurfaceTitleDelegate {
    func terminalDidChangeTitle(_ title: String) {
        events?.terminalDidChangeTitle(title)
    }
}

extension ZshellTerminalView: TerminalSurfacePwdDelegate {
    func terminalDidChangeWorkingDirectory(_ path: String) {
        stopDirectoryPollingForOSC()
        events?.terminalDidChangeWorkingDirectory(path)
    }
}

extension ZshellTerminalView: TerminalSurfaceGridResizeDelegate {
    func terminalDidResize(_ size: TerminalGridMetrics) {
        events?.terminalWillChangeViewport()
        invalidateLogContents()
        invalidatePaddingGeometry()
        inputContext?.invalidateCharacterCoordinates()
        hintMode.refreshSnapshot()
        let scale =
            window?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? 2
        guard scale > 0 else { return }
        events?.terminalDidChangeCellSize(
            CGSize(
                width: CGFloat(size.cellWidthPixels) / scale,
                height: CGFloat(size.cellHeightPixels) / scale
            ))
    }
}

extension ZshellTerminalView: TerminalSurfaceBackgroundColorDelegate {
    func terminalDidChangeBackgroundColor(red: UInt8, green: UInt8, blue: UInt8) {
        // OSC 111 pins the current default as an override in this engine.
        // Keep its reported color even when it currently matches the theme.
        reportedBackgroundColor = NSColor(
            srgbRed: CGFloat(red) / 255, green: CGFloat(green) / 255,
            blue: CGFloat(blue) / 255, alpha: 1)
        didRender()
    }
}

extension ZshellTerminalView: TerminalSurfaceBellDelegate {
    func terminalDidRingBell() {
        events?.terminalDidRingBell()
    }
}

extension ZshellTerminalView: TerminalSurfaceCloseDelegate {
    func terminalDidClose(processAlive: Bool) {
        events?.terminalDidClose(processAlive: processAlive)
    }
}

extension ZshellTerminalView: TerminalSurfaceDesktopNotificationDelegate {
    func terminalDidRequestDesktopNotification(title: String, body: String) {
        events?.terminalDidRequestDesktopNotification(title: title, body: body)
    }
}

extension ZshellTerminalView: TerminalSurfaceProgressReportDelegate {
    /// OSC 9;4 draws this surface's own progress bar, so it never has to
    /// travel out to the session and back.
    func terminalDidReportProgress(state: TerminalProgressState, percent: Int?) {
        applyProgressReport(state: state, percent: percent)
    }
}

extension ZshellTerminalView: TerminalSurfaceCommandFinishedDelegate {
    func terminalDidFinishCommand(exitCode: Int?, durationNanos: UInt64) {
        resetPromptInputStart()
        refreshCommandRecords()
        events?.terminalDidReportShellIntegration(
            .commandFinished(exitCode: exitCode, durationNanos: durationNanos)
        )
    }
}

extension ZshellTerminalView: TerminalSurfaceLifecycleDelegate {
    func terminalDidAttachSurface(_ surface: TerminalSurface) {
        surface.onInput = { [weak self] in self?.events?.terminalDidReceiveInput() }
    }

    func terminalDidDetachSurface() {}
}

extension ZshellTerminalView: TerminalSurfaceOpenURLDelegate {
    func terminalDidRequestOpenURL(_ url: String, kind: TerminalOpenURLKind) {
        // A history export borrows this callback as its synchronous return
        // channel for a file path; that one is not a URL to open.
        if consumeHistoryExportURL(url, kind: kind) { return }
        events?.terminalDidRequestOpenURL(url)
    }
}

extension ZshellTerminalView: TerminalSurfaceHoverLinkDelegate {
    func terminalDidUpdateHoverLink(_ url: String?) {
        hoveredLink = url
    }
}

extension ZshellTerminalView: TerminalSurfaceScrollbarDelegate {
    func terminalDidUpdateScrollbar(_ scrollbar: TerminalScrollbar) {
        let position = TerminalScrollPosition(
            totalRows: scrollbar.total,
            viewportRows: scrollbar.len,
            topRow: scrollbar.offset
        )
        lastScroll = position
        recordPromptInputStart()
        events?.terminalDidScroll(position)
    }
}

extension ZshellTerminalView: TerminalSurfaceSearchDelegate {
    func terminalDidStartSearch(needle: String) {
        events?.terminalDidBeginFind(needle: needle)
        guard isAwaitingSelectionNeedle else { return }
        isAwaitingSelectionNeedle = false
        guard !needle.isEmpty else { return }
        // Ghostty's `search_selection` reports `start_search(needle)` with
        // unknown counts (`-1`) instead of starting the search itself. Defer
        // so `search(_:)` does not re-enter Ghostty from its action callback.
        let generation = searchSelectionGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.searchSelectionGeneration == generation else { return }
            self.search(needle)
        }
    }

    func terminalDidEndSearch() {
        events?.terminalDidEndFind()
    }

    func terminalDidUpdateSearchTotal(_ total: Int?) {
        events?.terminalDidUpdateFindTotal(total)
    }

    func terminalDidUpdateSearchSelected(_ selected: Int?) {
        events?.terminalDidUpdateFindSelected(selected)
    }
}

extension ZshellTerminalView: TerminalSurfaceClipboardConfirmationDelegate {
    func terminalDidRequestClipboardConfirmation(
        _ request: TerminalClipboardConfirmationRequest
    ) {
        let kind: TerminalClipboardRequest.Kind
        switch request.kind {
        case .unsafePaste: kind = .unsafePaste
        case .osc52Read: kind = .programRead
        }
        let generation = inputGeneration
        if kind == .unsafePaste {
            guard !isReadOnly else { request.deny(); return }
            guard AppSettings.shared.confirmUnsafePaste else { request.approve(); return }
        }
        events?.terminalDidRequestClipboardConfirmation(
            TerminalClipboardRequest(kind: kind, contents: request.contents) { [weak self] approvedText in
                if let approvedText, let self,
                    kind != .unsafePaste || !self.isReadOnly && self.inputGeneration == generation
                {
                    if kind == .unsafePaste {
                        if approvedText.isEmpty { request.deny() } else { request.approve(with: approvedText) }
                    } else {
                        request.approve()
                    }
                } else {
                    request.deny()
                }
            }
        )
    }
}

extension ZshellTerminalView: TerminalSurfaceCommandRecordsDelegate {
    func terminalCommandRecordsDidChange() { refreshCommandRecords() }

    func refreshCommandRecords() {
        let revision = semanticCommandRevision
        guard revision != lastCommandRevision, let data = semanticCommandRecords() else { return }
        lastCommandRevision = revision
        if commandRecordState.update(data) {
            events?.terminalDidUpdateCommandRecords(commandRecordState.records)
        }
    }

    var commandRecords: [TerminalCommandRecord] { commandRecordState.records }
    var commandOutputColumns: Int? { viewportGridMetrics.map { Int($0.columns) } }

    func commandRegion(at location: TerminalCommandOutputLocation) -> TerminalCommandRegion? {
        guard commandRecordState.owns(location), let region = semanticCommandRegion(id: location.blockID) else { return nil }
        return .init(
            promptStart: .init(row: region.prompt.row, column: region.prompt.column),
            inputStart: .init(row: region.input.row, column: region.input.column),
            outputStart: .init(row: region.output.row, column: region.output.column),
            outputEnd: .init(row: region.end.row, column: region.end.column))
    }

    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart) -> String? {
        guard commandRecordState.owns(location) else { return nil }
        return semanticCommandText(id: location.blockID, part: part.nativeValue)
    }

    func commandText(at location: TerminalCommandOutputLocation, part: TerminalCommandTextPart, maxBytes: Int) -> String? {
        guard commandRecordState.owns(location) else { return nil }
        return semanticCommandText(id: location.blockID, part: part.nativeValue, maxBytes: maxBytes)
    }

    @discardableResult
    func revealCommand(at location: TerminalCommandOutputLocation) -> Bool {
        events?.terminalWillChangeViewport()
        return commandRecordState.owns(location) && revealSemanticCommand(id: location.blockID, select: false)
    }

    @discardableResult
    func selectCommand(at location: TerminalCommandOutputLocation) -> Bool {
        events?.terminalWillChangeViewport()
        return commandRecordState.owns(location) && revealSemanticCommand(id: location.blockID, select: true)
    }

    func commandLocation(for event: NSEvent?) -> TerminalCommandOutputLocation? {
        if let event, let id = semanticCommandID(at: event) {
            return .init(surfaceID: commandRecordState.surfaceID, blockID: id)
        }
        return event == nil ? commandRecords.last?.outputLocation : nil
    }
}
