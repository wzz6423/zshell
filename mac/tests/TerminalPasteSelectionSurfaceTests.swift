import AppKit
import ObjectiveC.runtime
@testable import GhosttyTerminal
@testable import zshell

@MainActor private final class PasteSelectionApplication: NSApplication {
    static let fixtureKeyMarker: Int64 = 0x5A53_5041_5354
    weak var fixtureWindow: NSWindow?
    var fixtureKeyEvents = 0
    override var keyWindow: NSWindow? {
        ProcessInfo.processInfo.environment["ZSHELL_TEST_COMMAND_BLOCK_GUI"] == "1" ? super.keyWindow : fixtureWindow ?? super.keyWindow
    }

    override func sendEvent(_ event: NSEvent) {
        if [.keyDown, .keyUp, .flagsChanged].contains(event.type) {
            guard event.cgEvent?.getIntegerValueField(.eventSourceUserData) == Self.fixtureKeyMarker else { return }
            fixtureKeyEvents += 1
        }
        super.sendEvent(event)
    }
}

@MainActor private final class PasteSelectionWindow: NSWindow {
    override var isKeyWindow: Bool {
        ProcessInfo.processInfo.environment["ZSHELL_TEST_COMMAND_BLOCK_GUI"] == "1" ? super.isKeyWindow : NSApp.keyWindow === self
    }
}

@main @MainActor struct TerminalPasteSelectionSurfaceTests {
    private static var checks = 0
    private static var gui: Bool { ProcessInfo.processInfo.environment["ZSHELL_TEST_COMMAND_BLOCK_GUI"] == "1" }
    private static let board = NSPasteboard.withUniqueName()

    static func main() {
        let app = PasteSelectionApplication.shared
        app.setActivationPolicy(gui ? .regular : .prohibited)
        app.finishLaunching()
        Timer.scheduledTimer(withTimeInterval: 0, repeats: false) { _ in
            MainActor.assumeIsolated {
                do { try run(); exit(0) } catch {
                    fputs("Paste Selection surface failed: \(error)\n", stderr)
                    exit(1)
                }
            }
        }
        app.run()
    }

    private static func run() throws {
        setbuf(stdout, nil)
        let home = FileManager.default.homeDirectoryForCurrentUser
        guard home.path.contains("zshell-command-block-tests-") else { throw failure("disposable HOME required") }
        let previousApplication = NSWorkspace.shared.frontmostApplication
        if !gui { QuickTerminalOffscreen.install() }
        defer { if gui { previousApplication?.activate(options: []) } }
        let method = class_getClassMethod(NSPasteboard.self, NSSelectorFromString("generalPasteboard"))!
        let replacement: @convention(block) (AnyObject) -> NSPasteboard = { _ in board }
        let replacementIMP = imp_implementationWithBlock(replacement)
        let originalIMP = method_setImplementation(method, replacementIMP)
        defer {
            method_setImplementation(method, originalIMP)
            imp_removeBlock(replacementIMP)
            board.releaseGlobally()
        }
        board.setString("PASTE_SELECTION_CLIPBOARD_SENTINEL", forType: .string)
        let clipboardRevision = board.changeCount
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let draft = root.appendingPathComponent("draft.txt")
        try """
        HISTFILE=/dev/null
        unsetopt SHARE_HISTORY INC_APPEND_HISTORY INC_APPEND_HISTORY_TIME APPEND_HISTORY
        bindkey -e
        PROMPT='SELECTION_READY> '
        RPROMPT=''
        PS2=''
        _selection_dump() { builtin print -rn -- "$BUFFER" >| \(quote(draft.path)); }
        zle -N _selection_dump
        bindkey '^T' _selection_dump
        _selection_reset() { BUFFER=''; CURSOR=0; }
        zle -N _selection_reset
        bindkey '^R' _selection_reset
        """.write(to: home.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let settings = AppSettings.shared
        settings.language = .english
        settings.terminalBackend = CommandLine.arguments[2] == "ghostty" ? .libghostty : .alacritty
        settings.restoreTerminalHistory = false
        settings.preserveTerminalSessions = false
        settings.resumeAgentConversations = false
        settings.commandHistoryEnabled = false
        settings.copyOnSelect = false
        settings.notifyOnError = false
        settings.terminalStartupProgram = ""
        AppMenuController.shared.install()
        guard let edit = AppMenuController.submenu(.edit, in: NSApp.mainMenu!),
            let item = edit.items.first(where: { $0.identifier?.rawValue == "terminal-paste-selection" })
        else { throw failure("Edit menu action missing") }
        try check(item.keyEquivalent.isEmpty, "menu action does not claim an existing shortcut")
        let manager = TerminalManager()
        manager.projects.forEach { manager.close($0) }
        let project = Project(fallbackName: "Selection fixture", manager: manager, createInitialSession: false)
        project.customDirectory = root.path
        manager.projects.append(project)
        manager.selectedProjectID = project.id
        let window = PasteSelectionWindow(
            contentRect: NSRect(x: 100, y: 100, width: 900, height: 480), styleMask: [.titled, .resizable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        manager.attach(to: window)
        guard let session = project.newSession(directory: root.path) else { throw failure("shell missing") }
        let surface = session.surface
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 900, height: 480))
        window.contentView = host
        surface.frame = host.bounds
        host.addSubview(surface)
        window.makeKeyAndOrderFront(nil)
        surface.setSurfaceVisible(true)
        if let ghostty = surface as? ZshellTerminalView, !gui { ghostty.core.onMouseShapeChange = { _ in } }
        try focus(surface, in: window)
        if gui { try check(NSApp.isActive && window.isKeyWindow, "GUI acceptance uses real application activation and key window") }
        defer {
            GlobalTerminalOverlay.shared.stop()
            settings.quickTerminalEnabled = false
            manager.windowClosed()
            window.contentView = nil
            window.close()
            (NSApp as! PasteSelectionApplication).fixtureWindow = nil
        }
        do {
            try wait("real zsh prompt is ready", timeout: 30) { session.terminalPromptQueueIsReady }
        } catch {
            let visibleText = surface.readVisibleText(maxLines: 24, maxColumns: 200) ?? "<unavailable>"
            let ghosttyControllerReady = (surface as? ZshellTerminalView)?.controller != nil
            throw failure(
                "real zsh prompt is ready; backend=\(settings.terminalBackend.rawValue), pid=\(String(describing: surface.foregroundPid)), exited=\(session.hasExited), controller=\(String(describing: ghosttyControllerReady)), mounted=\(surface.window != nil), windowVisible=\(surface.window?.isVisible ?? false), frame=\(surface.frame), hidden=\(surface.isHidden), promptSelectionReady=\(session.terminalPromptSelectionIsReady), promptQueueReady=\(session.terminalPromptQueueIsReady), lifecycle=\(session.commandLifecycle), commands=\(session.commandRecords.count), visible=\(visibleText)"
            )
        }
        let controller = TerminalPasteSelectionController.shared
        try check(!controller.validateMenuItem(item), "no terminal selection disables the action")
        func select(_ text: String, terminated: Bool = false, historical: Bool = true) throws {
            control("\u{12}", in: surface)
            try wait("prompt is ready for output fixture") { session.terminalPromptQueueIsReady }
            let previous = Set(surface.commandRecords.map(\.id))
            session.sendCommand("printf '%s\(terminated ? "\\n" : "")' \(quote(text))", asPaste: true)
            session.sendEnter()
            try wait("fixture output completes") {
                session.terminalPromptQueueIsReady && surface.commandRecords.contains { !previous.contains($0.id) && $0.finishedAt != nil }
                    && (settings.terminalBackend != .alacritty || session.commandLifecycle.phase == .input)
            }
            guard let location = surface.commandRecords.last?.outputLocation else { throw failure("output location missing") }
            var promptLocation: TerminalCommandOutputLocation?
            if historical {
                let completed = Set(surface.commandRecords.map(\.id))
                session.sendCommand("printf '\\n%.0s' {1..60}", asPaste: true)
                session.sendEnter()
                try wait("output fixture moves into scrollback before selection") {
                    session.terminalPromptQueueIsReady
                        && surface.commandRecords.contains { !completed.contains($0.id) && $0.finishedAt != nil }
                        && (settings.terminalBackend != .alacritty || session.commandLifecycle.phase == .input)
                }
                promptLocation = surface.commandRecords.last?.outputLocation
            }
            if historical, let selectedRegion = surface.commandRegion(at: location),
                let promptLocation, let promptRegion = surface.commandRegion(at: promptLocation)
            {
                let outputEnd = selectedRegion.outputEnd
                let promptStart = promptRegion.promptStart
                try check(
                    outputEnd.row < promptStart.row || outputEnd.row == promptStart.row && outputEnd.column <= promptStart.column,
                    "selection fixture stays before the current command input row")
            } else if historical {
                throw failure("selection fixture is missing command regions")
            }
            try check(surface.selectCommand(at: location), "native surface selects the output block")
            try wait("native selection matches Unicode fixture") { surface.readSelectedText() == text }
            try focus(surface, in: window)
        }
        func invoke(_ target: NSMenuItem = item) throws {
            try check(NSApp.sendAction(target.action!, to: target.target, from: target), "AppKit dispatches the menu action")
        }
        func invokeFocused(
            _ target: NSMenuItem = item, surface targetSurface: any TerminalBackendSurface, window targetWindow: NSWindow
        ) throws {
            try focus(targetSurface, in: targetWindow)
            try invoke(target)
        }
        func press(_ shortcut: CommandShortcut) throws {
            guard let keyCode = shortcut.ansiKeyCode else { throw failure("shortcut key code missing") }
            let app = NSApp as! PasteSelectionApplication
            let events = app.fixtureKeyEvents
            if gui {
                let responder = window.firstResponder
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                try wait("posted shortcut preserves its original responder in the active window") {
                    NSApp.isActive && NSApp.keyWindow === window && window.isKeyWindow && window.firstResponder === responder
                }
            }
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                guard
                    let event = NSEvent.keyEvent(
                        with: type, location: .zero, modifierFlags: shortcut.modifiers,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: String(shortcut.character), charactersIgnoringModifiers: String(shortcut.character),
                        isARepeat: false, keyCode: keyCode), let native = event.cgEvent
                else { throw failure("could not create Paste Selection shortcut event") }
                native.setIntegerValueField(.eventSourceUserData, value: PasteSelectionApplication.fixtureKeyMarker)
                NSApp.postEvent(NSEvent(cgEvent: native)!, atStart: false)
            }
            pump(0.2)
            try check(app.fixtureKeyEvents == events + 2, "posted key down and key up reach NSApplication.sendEvent")
        }
        func buffer(_ expected: String) throws {
            try focus(surface, in: window)
            try? FileManager.default.removeItem(at: draft)
            control("\u{14}", in: surface)
            do {
                try wait("zsh buffer equals the selection without automatic Return") {
                    (try? String(contentsOf: draft, encoding: .utf8)) == expected
                }
            } catch {
                let actual = try? String(contentsOf: draft, encoding: .utf8)
                let visibleText = surface.readVisibleText(maxLines: 24, maxColumns: 200) ?? "<unavailable>"
                throw failure(
                    "zsh buffer equals the selection without automatic Return; actual=\(String(describing: actual)), expected=\(String(reflecting: expected)), readiness=\(session.terminalPromptQueueIsReady), lifecycle=\(session.commandLifecycle), focus=\(focusState(surface, in: window)), visible=\(visibleText)"
                )
            }
            try focus(surface, in: window)
        }
        func focusState(_ candidate: any TerminalBackendSurface, in candidateWindow: NSWindow) -> String {
            let responder = candidateWindow.firstResponder.map { String(reflecting: type(of: $0)) } ?? "nil"
            return "active=\(NSApp.isActive), appKey=\(NSApp.keyWindow === candidateWindow), windowKey=\(candidateWindow.isKeyWindow), "
                + "responder=\(responder), responderIsSurface=\(candidateWindow.firstResponder === candidate), "
                + "mounted=\(candidate.window === candidateWindow), effectiveFocus=\(candidate.hasEffectiveTerminalFocus), "
                + "selection=\(candidate.hasSelection), selectedText=\(String(describing: candidate.readSelectedText())), "
                + "enabled=\(settings.isCommandEnabled(.pasteSelection)), readOnly=\(candidate.isReadOnly), "
                + "blocked=\(candidate.commandRouting.blocksCommands), modal=\(String(describing: NSApp.modalWindow)), "
                + "sheet=\(String(describing: candidateWindow.attachedSheet))"
        }
        func decide(_ approve: Bool) throws {
            try wait("existing unsafe-paste sheet appears") { window.attachedSheet != nil }
            let sheet = window.attachedSheet!
            try check(findButton(approve ? "Paste" : "Cancel", in: sheet.contentView!) != nil, "existing confirmation buttons are used")
            findButton(approve ? "Paste" : "Cancel", in: sheet.contentView!)!.performClick(nil)
            try wait("unsafe-paste sheet closes") { window.attachedSheet == nil }
            if !gui { window.makeFirstResponder(surface) }
            pump(0.15)
        }
        try select("echo '你好 café'")
        let selected = surface.readSelectedText()
        try focus(surface, in: window)
        let selectionMenuEnabled = controller.validateMenuItem(item)
        try check(
            selectionMenuEnabled,
            "selected text enables the Edit menu action; controller=\(selectionMenuEnabled), \(focusState(surface, in: window))")
        try invokeFocused(surface: surface, window: window)
        try buffer(selected!)
        do {
            try wait("pasting leaves the grid selection intact") { surface.readSelectedText() == selected }
        } catch {
            throw failure(
                "pasting leaves the grid selection intact; hasSelection=\(surface.hasSelection), selectedText=\(String(describing: surface.readSelectedText())), expected=\(String(describing: selected))"
            )
        }
        try check(board.changeCount == clipboardRevision, "single-line paste leaves clipboard revision unchanged")
        try select("NATIVE_REDRAW_SELECTION", terminated: true, historical: false)
        let redrawSelection = surface.readSelectedText()!
        surface.sendPaste(redrawSelection)
        try buffer(redrawSelection)
        let nativeRedrawSelection = surface.readSelectedText()
        try select("NATIVE_REDRAW_SELECTION", terminated: true, historical: false)
        let menuRedrawBefore = surface.readSelectedText()
        try invokeFocused(surface: surface, window: window)
        let menuRedrawAfterDispatch = surface.readSelectedText()
        try buffer(redrawSelection)
        let menuRedrawAfterEcho = surface.readSelectedText()
        try check(
            menuRedrawAfterEcho == nativeRedrawSelection,
            "prompt input echo keeps the native paste selection behavior; native=\(String(describing: nativeRedrawSelection)), before=\(String(describing: menuRedrawBefore)), afterDispatch=\(String(describing: menuRedrawAfterDispatch)), afterEcho=\(String(describing: menuRedrawAfterEcho)), generation=\(surface.inputGeneration), lifecycle=\(session.commandLifecycle), focus=\(focusState(surface, in: window))"
        )
        control("\u{12}", in: surface)
        try buffer("")
        try select("HISTORICAL_SELECTION")
        let historicalSelection = surface.readSelectedText()!
        try invokeFocused(surface: surface, window: window)
        try buffer(historicalSelection)
        try check(surface.readSelectedText() == historicalSelection, "pasting preserves the original scrollback selection")
        try select("echo 'first'\necho 'second'")
        try check(!settings.confirmUnsafePaste, "unsafe-paste confirmation defaults to off")
        try invokeFocused(surface: surface, window: window)
        try buffer("echo 'first'\necho 'second'")
        try check(window.attachedSheet == nil, "multiline selection pastes directly when confirmation is off")
        control("\u{12}", in: surface)
        try buffer("")
        settings.confirmUnsafePaste = true
        defer { settings.confirmUnsafePaste = false }
        try select("echo 'first'\necho 'second'")
        try invokeFocused(surface: surface, window: window)
        try decide(false)
        try buffer("")
        try invokeFocused(surface: surface, window: window)
        try decide(true)
        try buffer("echo 'first'\necho 'second'")
        control("\u{12}", in: surface)
        try buffer("")
        try select("echo 'orig'\necho 'two'")
        try invokeFocused(surface: surface, window: window)
        try wait("editable unsafe-paste sheet opens") { window.attachedSheet != nil }
        guard let editSheet = window.attachedSheet,
            let pasteEditor = findTextView("unsafe-paste-editor", in: editSheet.contentView!)
        else { throw failure("unsafe-paste editor missing") }
        try check(pasteEditor.isEditable && pasteEditor.string == "echo 'orig'\necho 'two'", "editor loads original multiline selection")
        pasteEditor.string = "echo 'edited'"
        pasteEditor.didChangeText()
        findButton("Paste", in: editSheet.contentView!)!.performClick(nil)
        try wait("edited unsafe-paste sheet closes") { window.attachedSheet == nil }
        if !gui { window.makeFirstResponder(surface) }
        pump(0.15)
        try buffer("echo 'edited'")
        try select("echo 'disabled pending'\necho 'approval'")
        try invokeFocused(surface: surface, window: window)
        try wait("Paste Selection confirmation opens before disabling") { window.attachedSheet != nil }
        settings.setCommandEnabled(false, for: .pasteSelection)
        controller.refresh(item)
        try check(!item.isEnabled, "feature switch disables Paste Selection during confirmation")
        try decide(true)
        settings.setCommandEnabled(true, for: .pasteSelection)
        controller.refresh(item)
        try buffer("")
        control("\u{12}", in: surface)
        let context = TerminalContextMenu.make(for: surface, linkTarget: nil)
        guard let contextual = context.items.first(where: { $0.identifier?.rawValue == "terminal-paste-selection" }) else {
            throw failure("context menu action missing")
        }
        surface.isReadOnly = true
        try focus(surface, in: window)
        try check(!controller.validateMenuItem(item) && !controller.validateMenuItem(contextual), "read-only disables both menus")
        try invokeFocused(surface: surface, window: window)
        surface.isReadOnly = false
        let blocked = surface.commandRouting.contextMenuItem()
        NSApp.sendAction(blocked.action!, to: blocked.target, from: blocked)
        try focus(surface, in: window)
        try check(!controller.validateMenuItem(item), "Block Zshell Commands disables selection paste")
        try invokeFocused(surface: surface, window: window)
        NSApp.sendAction(blocked.action!, to: blocked.target, from: blocked)
        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 60))
        host.addSubview(editor)
        try focus(editor, in: window)
        try check(
            !controller.validateMenuItem(item) && !controller.validateMenuItem(contextual), "editor focus cannot paste a retained selection"
        )
        try invoke(contextual)
        let rightClick = NSEvent.mouseEvent(
            with: .rightMouseDown, location: surface.convert(NSPoint(x: 20, y: 20), to: nil), modifierFlags: .shift,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        guard let clickedMenu = surface.menu(for: rightClick),
            let clickedItem = clickedMenu.items.first(where: { $0.identifier?.rawValue == "terminal-paste-selection" })
        else { throw failure("unfocused terminal right-click menu missing") }
        try check(
            window.firstResponder === surface && controller.validateMenuItem(clickedItem),
            "right-click focuses the clicked surface before validating Paste Selection")
        try select("echo 'right click cancel'\necho 'selection'")
        try focus(surface, in: window)
        try invokeFocused(clickedItem, surface: surface, window: window)
        try decide(false)
        try focus(surface, in: window)
        try select("echo 'focus change'\necho 'selection'")
        try invokeFocused(surface: surface, window: window)
        try wait("pending paste opens its original sheet") { window.attachedSheet != nil }
        surface.isReadOnly = true
        surface.isReadOnly = false
        try wait("locking dismisses the pending unsafe paste") { window.attachedSheet == nil }
        pump(0.1)
        try focus(surface, in: window)
        try select("echo 'read only reset'\necho 'selection'")
        try invokeFocused(surface: surface, window: window)
        try wait("lifecycle fixture opens confirmation") { window.attachedSheet != nil }
        session.hasExited = true
        try decide(true)
        session.hasExited = false
        try focus(surface, in: window)
        try buffer("")
        let translations = [
            "en": "Paste Selection", "zh-Hans": "粘贴选区", "zh-Hant": "貼上選取範圍", "ja": "選択範囲をペースト",
            "ko": "선택 영역 붙여넣기", "fr": "Coller la sélection", "de": "Auswahl einsetzen", "es": "Pegar selección",
            "pt-BR": "Colar seleção", "it": "Incolla selezione", "nl": "Selectie plakken", "ru": "Вставить выделение",
            "ar": "لصق التحديد", "th": "วางส่วนที่เลือก", "id": "Tempel Pilihan", "vi": "Dán vùng chọn", "tr": "Seçimi Yapıştır",
        ]
        for language in AppLanguage.allCases where language != .system {
            AppLocalization.apply(language)
            AppMenuController.shared.menuNeedsUpdate(edit)
            let translated = controller.menuItem(for: surface)
            try check(
                item.title == translations[language.rawValue] && translated.title == item.title,
                "\(language.rawValue) compiled menus use translated labels")
        }
        AppLocalization.apply(.english)
        let shortcut = CommandShortcut(character: "y", modifiers: [.command, .option, .shift])
        try check(
            AppCommand.pasteSelection.category == .terminal && AppCommand.pasteSelection.supportsShortcut,
            "Paste Selection registers in the native terminal feature settings")
        try check(settings.setCommandShortcut(shortcut, for: .pasteSelection) == nil, "Paste Selection accepts a custom shortcut")
        controller.refresh(item)
        try check(
            item.keyEquivalent == "y" && item.keyEquivalentModifierMask == shortcut.modifiers, "Edit menu follows the configured shortcut")
        settings.setCommandEnabled(false, for: .pasteSelection)
        controller.refresh(item)
        try check(
            !item.isEnabled && item.keyEquivalent.isEmpty && !controller.validateMenuItem(contextual),
            "feature switch disables retained actions and removes active shortcut")
        let disabledMenu = TerminalContextMenu.make(for: surface, linkTarget: nil)
        try check(
            !disabledMenu.items.contains { $0.identifier?.rawValue == "terminal-paste-selection" },
            "feature switch removes Paste Selection from terminal context menus")
        try invokeFocused(item, surface: surface, window: window)
        settings.setCommandEnabled(true, for: .pasteSelection)
        controller.refresh(item)
        try check(
            item.isEnabled && item.keyEquivalent == shortcut.character.lowercased()
                && item.keyEquivalentModifierMask == shortcut.modifiers,
            "reenabling restores the configured Paste Selection shortcut")
        try check(settings.setCommandShortcut(nil, for: .pasteSelection) == nil, "custom shortcut can be cleared")
        controller.refresh(item)
        try check(item.keyEquivalent.isEmpty && item.keyEquivalentModifierMask.isEmpty, "clearing the shortcut removes its menu binding")
        try buffer("")
        let previous = Set(surface.commandRecords.map(\.id))
        session.sendCommand("printf '%270000s' '' | tr ' ' x", asPaste: true)
        session.sendEnter()
        try wait("oversized output finishes") {
            session.terminalPromptQueueIsReady && surface.commandRecords.contains { !previous.contains($0.id) && $0.finishedAt != nil }
        }
        try check(
            surface.selectCommand(at: surface.commandRecords.last!.outputLocation!), "native backend selects the entire oversized output")
        try check(
            surface.readSelectedText(maxBytes: 300_000)?.utf8.count == 270_000 && surface.readSelectedText() == nil,
            "default 256 KiB selection limit rejects the complete oversized selection instead of truncating it")
        try invokeFocused(surface: surface, window: window)
        try buffer("")
        try check(window.attachedSheet == nil, "oversized selection produces no confirmation or partial command")
        try select("CUSTOM_SHORTCUT_SELECTION")
        let customShortcutSelection = surface.readSelectedText()!
        try check(settings.setCommandShortcut(shortcut, for: .pasteSelection) == nil, "Paste Selection shortcut can be set for dispatch")
        AppMenuController.shared.refresh()
        try press(shortcut)
        try buffer(customShortcutSelection)
        let remapped = CommandShortcut(character: "j", modifiers: [.command, .option, .shift])
        try check(settings.setCommandShortcut(remapped, for: .pasteSelection) == nil, "Paste Selection shortcut can be remapped")
        AppMenuController.shared.refresh()
        control("\u{12}", in: surface)
        try buffer("")
        try press(shortcut)
        try buffer("")
        try press(remapped)
        try buffer(customShortcutSelection)
        settings.setCommandEnabled(false, for: .pasteSelection)
        AppMenuController.shared.refresh()
        control("\u{12}", in: surface)
        try buffer("")
        try press(remapped)
        try buffer("")
        settings.setCommandEnabled(true, for: .pasteSelection)
        AppMenuController.shared.refresh()
        try press(remapped)
        try buffer(customShortcutSelection)
        try check(settings.setCommandShortcut(nil, for: .pasteSelection) == nil, "dispatched shortcut can be cleared")
        AppMenuController.shared.refresh()
        control("\u{12}", in: surface)
        try buffer("")
        try press(remapped)
        try buffer("")
        if !gui {
            try check(
                !NSApp.isActive && NSWorkspace.shared.frontmostApplication?.processIdentifier != getpid(),
                "offscreen production surfaces never take system focus")
            try check(board.changeCount == clipboardRevision, "offscreen actions preserve clipboard revision")
            print("Paste Selection \(CommandLine.arguments[2]): \(checks) offscreen checks passed; Quick Terminal requires --gui")
            return
        }
        settings.quickTerminalEnabled = true
        settings.quickTerminalMode = .reuse
        let overlay = GlobalTerminalOverlay.shared
        overlay.toggle()
        try wait("Quick Terminal mounts a native terminal") { overlay.workspace?.sessions.first?.surface.window != nil }
        let quick = overlay.workspace!.sessions.first!
        let panel = quick.surface.window!
        try focus(quick.surface, in: panel)
        try wait("Quick Terminal shell is ready") { quick.terminalPromptQueueIsReady }
        quick.sendCommand("printf QUICK_SELECTION", asPaste: true)
        quick.sendEnter()
        try wait("Quick Terminal output completes") {
            quick.terminalPromptQueueIsReady && quick.surface.commandRecords.last?.finishedAt != nil
        }
        try focus(quick.surface, in: panel)
        try check(
            quick.surface.selectCommand(at: quick.surface.commandRecords.last!.outputLocation!), "Quick Terminal selects its own output")
        let quickSelectionAvailable = controller.validateMenuItem(item)
        try check(
            quickSelectionAvailable,
            "Quick Terminal uses its own focused selection; controller=\(quickSelectionAvailable), \(focusState(quick.surface, in: panel))"
        )
        try invokeFocused(surface: quick.surface, window: panel)
        try wait("Quick Terminal receives selected input") {
            quick.surface.readVisibleText(maxLines: 100, maxColumns: 1_000)?.contains("SELECTION_READY> QUICK_SELECTION") == true
        }
        try? FileManager.default.removeItem(at: draft)
        control("\u{14}", in: quick.surface)
        try wait("Quick Terminal pastes without submitting the selected command") {
            (try? String(contentsOf: draft, encoding: .utf8)) == "QUICK_SELECTION"
        }
        try check(
            board.changeCount == clipboardRevision && board.string(forType: .string) == "PASTE_SELECTION_CLIPBOARD_SENTINEL",
            "all actions preserve clipboard contents and revision")
        print("Paste Selection \(CommandLine.arguments[2]): \(checks) checks passed")
    }

    private static func findButton(_ title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title { return button }
        for child in view.subviews { if let button = findButton(title, in: child) { return button } }
        return nil
    }

    private static func findTextView(_ identifier: String, in view: NSView) -> NSTextView? {
        if let textView = view as? NSTextView, textView.identifier?.rawValue == identifier { return textView }
        for child in view.subviews { if let textView = findTextView(identifier, in: child) { return textView } }
        return nil
    }

    private static func control(_ text: String, in surface: any TerminalBackendSurface) {
        if let ghostty = surface as? ZshellTerminalView {
            ghostty.performBindingAction("text:" + text.utf8.map { String(format: "\\x%02x", $0) }.joined())
        } else {
            surface.sendText(text)
        }
    }

    private static func focus(_ responder: NSResponder, in window: NSWindow) throws {
        if !gui {
            (NSApp as! PasteSelectionApplication).fixtureWindow = window
        }
        let deadline = Date().addingTimeInterval(10)
        var accepted = false
        var processActivationAccepted = false
        while Date() < deadline {
            if gui {
                if !window.styleMask.contains(.nonactivatingPanel) { NSApp.activate(ignoringOtherApps: true) }
                processActivationAccepted = NSRunningApplication.current.activate(options: [
                    .activateAllWindows, .activateIgnoringOtherApps,
                ])
                window.makeKeyAndOrderFront(nil)
            }
            accepted = window.makeFirstResponder(responder) || window.firstResponder === responder
            let appWindowIsKey =
                !gui
                || NSApp.keyWindow === window && window.isKeyWindow
                    && (window.styleMask.contains(.nonactivatingPanel) || NSApp.isActive)
            if appWindowIsKey, window.firstResponder === responder, window.isKeyWindow {
                try check(true, "fixture owns the original window and responder")
                return
            }
            pump(0.05)
        }
        let frontmost = NSWorkspace.shared.frontmostApplication
        let frontmostPID = frontmost?.processIdentifier
        throw failure(
            "focus: active=\(NSApp.isActive), key=\(NSApp.keyWindow === window), isKey=\(window.isKeyWindow), visible=\(window.isVisible), miniaturized=\(window.isMiniaturized), frontmost=\(frontmost?.bundleIdentifier ?? "nil"), frontmostName=\(frontmost?.localizedName ?? "nil"), frontmostPID=\(String(describing: frontmostPID)), appBundle=\(Bundle.main.bundleIdentifier ?? "nil"), appPID=\(getpid()), activationAccepted=\(processActivationAccepted), accepted=\(accepted), responder=\(window.firstResponder === responder), actual=\(String(describing: window.firstResponder))"
        )
    }

    private static func check(_ value: Bool, _ message: String) throws {
        guard value else { throw failure(message) }
        checks += 1
        print("PASS \(message)")
    }

    private static func wait(_ message: String, timeout: TimeInterval = 10, _ condition: () -> Bool) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline { pump(0.02) }
        try check(condition(), message)
    }

    private static func pump(_ duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            while let event = NSApp.nextEvent(matching: .any, until: Date(), inMode: .default, dequeue: true) { NSApp.sendEvent(event) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.005))
        }
    }

    private static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
    private static func failure(_ message: String) -> NSError {
        NSError(domain: "PasteSelectionSurface", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
