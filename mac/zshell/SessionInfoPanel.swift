import AppKit
import Combine

@MainActor
final class SessionInfoPanelView: NSView, NSSearchFieldDelegate {
    private let scroll = SidebarListScrollView()
    private let content = InfoDocumentStack()
    private let information = NSStackView()
    private let hints = NSStackView()
    private let hintRows = NSStackView()
    private let hintSearch = NSSearchField()
    private let hintMode = NSTextField(labelWithString: "")
    private var hintHeading: NSButton!
    private weak var session: TerminalSession?
    private var timer: Timer?
    private var showsVimHints = false
    private var fontScale: CGFloat = 1
    private var accentColor: NSColor?
    private var mode: VimMode?
    private var foregroundPid: pid_t?
    private var collapsed: Set<String> = []
    private var processOrder = ProcessOrder.original
    private var renderInformation: (() -> Void)?
    private var informationSignature = ""
    private var settingsObservation: AnyCancellable?
    private static let panels = NSHashTable<SessionInfoPanelView>.weakObjects()
    private weak var model: SessionInfoModel?
    private var selectedTarget: String?
    private var rowActions: [String: [AppCommand: () -> Void]] = [:]

    static let commands: [AppCommand] = [
        .sessionInfoRefresh, .sessionInfoPortOpen, .copyURL, .terminateProcess, .forceKillProcess,
        .copyProcessID, .copyExecutablePath, .copyPath, .revealInFinder, .openFileInExternalEditor,
    ]

    static func performCommand(_ command: AppCommand, for manager: TerminalManager) -> Bool {
        guard canPerformCommand(command, for: manager),
            let panel = panels.allObjects.first(where: { $0.window != nil && $0.window === manager.presentationWindow })
        else { return false }
        return panel.performCommand(command)
    }

    static func canPerformCommand(_ command: AppCommand, for manager: TerminalManager) -> Bool {
        guard AppSettings.shared.isCommandEnabled(command),
            let panel = panels.allObjects.first(where: { $0.window != nil && $0.window === manager.presentationWindow }),
            panel.model != nil
        else { return false }
        if command == .sessionInfoRefresh { return true }
        guard let target = panel.selectedTarget, panel.rowActions[target]?[command] != nil, panel.targetIsCurrent(target) else {
            return false
        }
        if command == .terminateProcess || command == .forceKillProcess { return panel.model?.remoteSource == nil }
        return true
    }

    @discardableResult
    private func performCommand(_ command: AppCommand) -> Bool {
        guard AppSettings.shared.isCommandEnabled(command) else { return false }
        if command == .sessionInfoRefresh { model?.refresh(); return model != nil }
        var responder = window?.firstResponder as? NSView
        while let view = responder, view !== self {
            if let row = view as? InfoActionRow { selectedTarget = row.targetID; break }
            responder = view.superview
        }
        guard let selectedTarget, targetIsCurrent(selectedTarget), let action = rowActions[selectedTarget]?[command] else { return false }
        action()
        return true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard !isHiddenOrHasHiddenAncestor,
            let responder = window?.firstResponder as? NSView, responder.isDescendant(of: self)
        else { return super.performKeyEquivalent(with: event) }
        for command in Self.commands where AppSettings.shared.matches(event, command: command) {
            if performCommand(command) { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        Self.panels.add(self)
        settingsObservation = AppSettings.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { [weak self] in self?.renderInformation?() }
        }
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        for stack in [content, information, hints, hintRows] {
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 6
            stack.translatesAutoresizingMaskIntoConstraints = false
        }
        content.edgeInsets = NSEdgeInsets(top: 8, left: 12, bottom: 12, right: 12)
        scroll.documentView = content
        content.addArrangedSubview(information)
        content.addArrangedSubview(hints)
        scroll.applyMotion = { [weak self] motion in
            guard let self else { return }
            for view in information.arrangedSubviews { motion.apply(view, as: .sidebar) }
            for view in hints.arrangedSubviews where view !== hintRows { motion.apply(view, as: .sidebar) }
            motion.applyRows(hintRows.arrangedSubviews, as: .sidebar)
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
            content.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
            content.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            information.widthAnchor.constraint(equalTo: content.widthAnchor, constant: -24),
            hints.widthAnchor.constraint(equalTo: information.widthAnchor),
        ])
        hints.isHidden = true
        hintHeading = button(
            String(localized: "VIM COMMANDS"), symbol: "chevron.down",
            help: String(localized: "VIM COMMANDS")
        ) { [weak self] in
            guard let self else { return }
            if self.collapsed.contains("vim") { self.collapsed.remove("vim") } else { self.collapsed.insert("vim") }
            self.rebuildHints()
        }
        NotificationCenter.default.addObserver(
            self, selector: #selector(refreshLanguage), name: AppLocalization.didChange, object: nil
        )
        hintSearch.placeholderString = String(localized: "Search Vim commands")
        hintSearch.setAccessibilityLabel(String(localized: "Search Vim commands"))
        hintSearch.sendsSearchStringImmediately = true
        hintSearch.delegate = self
        for view in [hintHeading!, hintMode, hintSearch, hintRows] { add(view, to: hints) }
        for name in [
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
        ] {
            NotificationCenter.default.addObserver(self, selector: #selector(updatePolling), name: name, object: nil)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        timer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updatePolling()
    }

    func configure(
        model: SessionInfoModel, session: TerminalSession?, remoteProject: Project?,
        editor: ExternalEditor, showsVimHints: Bool, fontScale: CGFloat
    ) {
        let changedSession = self.session?.id != session?.id
        let changedStyle = self.fontScale != fontScale || accentColor != Theme.accent
        self.session = session
        self.model = model
        self.fontScale = fontScale
        accentColor = Theme.accent
        self.showsVimHints = showsVimHints
        if changedSession {
            selectedTarget = nil
            hintSearch.stringValue = ""
            foregroundPid = nil
            setMode(nil)
            scroll.contentView.scroll(to: .zero)
        }
        // Process samples change every two seconds. Mode polling updates only
        // the hint rows, preserving the directory and process controls.
        let signature =
            "\(model.rootPath)|\(model.projectRootPath)|\(model.projectRootSource)|\(model.shellPid)|\(model.shellName)|\(model.processes)|\(model.ports)|\(String(describing: model.remoteSource))|\(model.remoteError ?? "")|\(fontScale)|\(editor)|\(remoteProject?.id.uuidString ?? "")|\(String(describing: remoteProject?.remoteConnectionState))|\(effectiveAppearance.name)"
        renderInformation = { [weak self, weak model, weak remoteProject] in
            guard let self, let model else { return }
            self.rebuildInformation(model: model, remoteProject: remoteProject, editor: editor)
        }
        if signature != informationSignature {
            informationSignature = signature
            renderInformation?()
        }
        if changedStyle { rebuildHints() }
        if !showsVimHints { setMode(nil) }
        updatePolling()
    }

    @objc private func refreshLanguage() {
        hintHeading.title = String(localized: "VIM COMMANDS")
        hintHeading.toolTip = hintHeading.title
        hintHeading.setAccessibilityLabel(hintHeading.title)
        hintSearch.placeholderString = String(localized: "Search Vim commands")
        hintSearch.setAccessibilityLabel(hintSearch.placeholderString)
        renderInformation?()
        rebuildHints()
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    @objc private func updatePolling() {
        guard showsVimHints, window?.isKeyWindow == true, NSApp.isActive,
            !isHiddenOrHasHiddenAncestor
        else {
            stopPolling()
            return
        }
        pollMode()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollMode() }
        }
        timer?.tolerance = 0.1
    }

    private func pollMode() {
        guard let session, !session.hasExited, session.terminalIsAtLiveBottom,
            let foreground = session.surface.foregroundPid
        else {
            setMode(nil)
            return
        }
        let launchPID = session.shellPid
        let pid = VimModeDetection.inspectionPID(
            foregroundPID: foreground, launchPID: launchPID,
            launchProcessGroup: launchPID.map { getpgid($0) }
        )
        guard let path = processExecutablePath(pid: pid) else {
            setMode(nil)
            return
        }
        if foregroundPid != pid {
            foregroundPid = pid
            setMode(nil)
        }
        let executable = (path as NSString).lastPathComponent.lowercased()
        // Remote Vim without a filename opens a welcome screen whose identity
        // is in the center. Once recognized, only its status rows are needed.
        let sampleLines = mode == nil && VimModeDetection.transports.contains(executable) ? 120 : 8
        guard VimModeDetection.canInspect(executable: executable),
            let text = session.surface.readVisibleText(maxLines: sampleLines, maxColumns: 512)
        else {
            setMode(nil)
            return
        }
        setMode(
            VimModeDetection.detect(
                executable: executable, title: session.title,
                text: text, previouslyDetected: mode != nil))
    }

    private func setMode(_ next: VimMode?) {
        guard next != mode else { return }
        mode = next
        rebuildHints()
    }

    private func rebuildHints() {
        clear(hintRows)
        hints.isHidden = mode == nil
        guard let mode else { return }
        let isCollapsed = collapsed.contains("vim")
        hintHeading.font = .systemFont(ofSize: 9.5 * fontScale, weight: .medium)
        hintHeading.contentTintColor = .secondaryLabelColor
        hintHeading.image = NSImage(systemSymbolName: isCollapsed ? "chevron.right" : "chevron.down", accessibilityDescription: nil)
        hintHeading.setAccessibilityValue(String(localized: isCollapsed ? "Collapsed" : "Expanded"))
        hintMode.stringValue = String(localized: "\(mode.title) commands first")
        hintMode.font = .systemFont(ofSize: 11 * fontScale, weight: .semibold)
        hintMode.textColor = Theme.accent
        hintMode.lineBreakMode = .byTruncatingTail
        hintSearch.font = .systemFont(ofSize: 11 * fontScale)
        for view in [hintMode, hintSearch, hintRows] { view.isHidden = isCollapsed }
        guard !isCollapsed else { return }
        renderHintRows()
    }

    func controlTextDidChange(_ notification: Notification) {
        renderHintRows()
    }

    private func renderHintRows() {
        clear(hintRows)
        guard let mode else { return }
        let entries = VimCommandCatalog.ordered(for: mode, query: hintSearch.stringValue)
        if entries.isEmpty {
            add(label(String(localized: "No matching Vim commands"), size: 11, color: .secondaryLabelColor), to: hintRows)
        }
        for entry in entries {
            let row = NSStackView()
            row.orientation = .vertical
            row.alignment = .leading
            row.spacing = 2
            let keys = label(entry.command.keys, size: 11, weight: .medium)
            keys.font = .monospacedSystemFont(ofSize: 11 * fontScale, weight: .medium)
            add(keys, to: row)
            add(label(entry.command.explanation, size: 10, color: .secondaryLabelColor), to: row)
            add(label(entry.modeDescription, size: 9, color: .secondaryLabelColor), to: row)
            add(row, to: hintRows)
        }
    }

    private func rebuildInformation(model: SessionInfoModel, remoteProject: Project?, editor: ExternalEditor) {
        rowActions.removeAll(keepingCapacity: true)
        clear(information)
        if let remoteProject {
            let remote = RemoteProjectInfoNSView()
            remote.configure(project: remoteProject)
            add(remote, to: information)
            if model.remoteSource != nil { processSection(model: model) }
            return
        }
        let header = NSStackView()
        header.orientation = .horizontal
        let title = label(
            model.shellName.isEmpty ? String(localized: "Session") : model.shellName,
            size: 12, weight: .semibold)
        header.addArrangedSubview(title)
        header.addArrangedSubview(NSView())
        let refresh = button("", symbol: "arrow.clockwise", help: String(localized: "Refresh"), command: .sessionInfoRefresh) {
            [weak model] in
            model?.refresh()
        }
        header.addArrangedSubview(refresh)
        add(header, to: information)
        if model.shellPid > 0 { add(label("pid \(model.shellPid)", size: 10, color: .secondaryLabelColor), to: information) }
        if model.rootPath != model.projectRootPath {
            section("cwd", title: String(localized: "CURRENT DIRECTORY"), in: information) {
                directory(model.rootPath, editor: editor)
            }
        }
        if !model.projectRootPath.isEmpty {
            let title: String =
                switch model.projectRootSource {
                case .pinned: String(localized: "PROJECT DIRECTORY")
                case .shell: String(localized: "PROJECT DIRECTORY (AUTO)")
                case .foreground(let isWorktree):
                    isWorktree
                        ? String(localized: "PROJECT DIRECTORY (WORKTREE)")
                        : String(localized: "PROJECT DIRECTORY (JOB)")
                }
            section(
                "root", title: title, in: information,
                help: String(
                    localized:
                        "Files and Git anchor to this directory. When automatic, it follows the closest Git repository containing the shell’s current directory, or the one the terminal’s foreground job moved to — a coding agent that switched to its own worktree. A directory set manually from the project’s context menu is always used as-is."
                )
            ) {
                directory(model.projectRootPath, editor: editor)
            }
        }
        processSection(model: model)
        section("ports", title: String(localized: "PORTS"), count: model.ports.count, in: information) {
            if model.ports.isEmpty {
                add(label(String(localized: "No listening ports"), size: 11, color: .secondaryLabelColor), to: information)
            }
            for port in model.ports {
                let urlString = "http://localhost:\(port.port)"
                let target = "port:\(port.id)"
                let actions: [(String, AppCommand, () -> Void)] = [
                    (
                        String(localized: "Open in Browser"), .sessionInfoPortOpen,
                        { if let url = port.url { NSWorkspace.shared.open(url) } }
                    ),
                    (String(localized: "Copy URL"), .copyURL, { Self.copy(urlString) }),
                    (String(localized: "Kill Process (\(port.processName))"), .terminateProcess, { [weak model] in model?.kill(port.pid) }),
                ]
                let guarded = register(actions, target: target, model: model)
                let row = InfoActionRow()
                row.targetID = target
                row.onSelect = { [weak self] in self?.selectedTarget = target }
                let open = button(
                    "\(port.port)  \(port.processName)", symbol: "network",
                    help: String(localized: "Open \(urlString)"), command: .sessionInfoPortOpen,
                    action: guarded[.sessionInfoPortOpen] ?? {})
                row.addArrangedSubview(open)
                row.menu = menu(actions, handlers: guarded)
                open.menu = row.menu
                add(row, to: information)
            }
        }
    }

    enum ProcessOrder: Int, CaseIterable {
        case original, cpu, memory, name

        var title: String {
            switch self {
            case .original: String(localized: "Default")
            case .cpu: String(localized: "CPU Usage")
            case .memory: String(localized: "Memory")
            case .name: String(localized: "Name")
            }
        }

        nonisolated static func formattedCPUPercent(_ value: Double) -> Int {
            // Clamp before converting so NaN, infinities, negatives, or huge
            // values from malformed sources cannot trap at runtime.
            Int(min(SessionInfoModel.normalizedCPU(value), Double(Int.max / 2)))
        }

        func ordered(_ processes: [SessionInfoModel.ProcessItem]) -> [SessionInfoModel.ProcessItem] {
            guard self != .original else { return processes }
            return processes.sorted { first, second in
                switch self {
                case .cpu:
                    // Normalize before comparing so NaN/Infinity never break
                    // strict weak ordering inside `sorted(by:)`.
                    let firstCPU = SessionInfoModel.normalizedCPU(first.cpu)
                    let secondCPU = SessionInfoModel.normalizedCPU(second.cpu)
                    if firstCPU != secondCPU { return firstCPU > secondCPU }
                case .memory where first.memoryKB != second.memoryKB: return first.memoryKB > second.memoryKB
                case .name:
                    let order = first.name.localizedStandardCompare(second.name)
                    if order != .orderedSame { return order == .orderedAscending }
                default: break
                }
                return first.pid < second.pid
            }
        }
    }

    private func processOrderPicker() -> NSPopUpButton {
        let picker = NSPopUpButton(frame: .zero, pullsDown: false)
        picker.controlSize = .mini
        picker.font = .systemFont(ofSize: 10 * fontScale)
        picker.lineBreakMode = .byTruncatingTail
        picker.addItems(withTitles: ProcessOrder.allCases.map(\.title))
        picker.selectItem(at: processOrder.rawValue)
        picker.toolTip = String(localized: "Sort Processes")
        picker.setAccessibilityLabel(picker.toolTip)
        picker.target = self
        picker.action = #selector(changeProcessOrder)
        return picker
    }

    @objc private func changeProcessOrder(_ sender: NSPopUpButton) {
        guard let order = ProcessOrder(rawValue: sender.indexOfSelectedItem), order != processOrder else { return }
        processOrder = order
        renderInformation?()
    }

    /// Remote rows come from the host's `zshell-server` and are read-only:
    /// signalling a pid on another machine needs its own trust decision.
    /// Read-only follows the rows' source, not the selected project, so a
    /// stale remote sample can never be signalled as local PIDs.
    private func processSection(model: SessionInfoModel) {
        let isRemote = model.remoteSource != nil
        section(
            "processes", title: String(localized: "PROCESSES"), count: model.processes.count, in: information,
            accessory: processOrderPicker()
        ) {
            if let error = model.remoteError, isRemote {
                add(label(error, size: 11, color: .secondaryLabelColor), to: information)
            } else if model.processes.isEmpty {
                add(label(String(localized: "No running processes"), size: 11, color: .secondaryLabelColor), to: information)
            }
            for process in processOrder.ordered(model.processes) {
                let row = InfoActionRow()
                let target = "process:\(process.pid):\(process.executable)"
                row.targetID = target
                row.onSelect = { [weak self] in self?.selectedTarget = target }
                row.setAccessibilityLabel("\(process.name), pid \(process.pid)")
                row.addArrangedSubview(label("●", size: 8, color: .systemGreen))
                let name = label("\(process.name)  \(process.pid)", size: 11)
                name.maximumNumberOfLines = 1
                name.lineBreakMode = .byTruncatingTail
                name.toolTip = process.executable
                row.addArrangedSubview(name)
                row.addArrangedSubview(NSView())
                let usage = label(
                    "\(ProcessOrder.formattedCPUPercent(process.cpu))% · \(process.memoryLabel)",
                    size: 10, color: .secondaryLabelColor)
                usage.maximumNumberOfLines = 1
                row.addArrangedSubview(usage)
                let copies: [(String, AppCommand, () -> Void)] = [
                    (String(localized: "Copy PID"), .copyProcessID, { Self.copy(String(process.pid)) }),
                    (String(localized: "Copy Executable Path"), .copyExecutablePath, { Self.copy(process.executable) }),
                ]
                guard !isRemote else {
                    row.menu = menu(copies, handlers: register(copies, target: target, model: model))
                    add(row, to: information)
                    continue
                }
                let actions: [(String, AppCommand, () -> Void)] =
                    [
                        (String(localized: "Terminate"), .terminateProcess, { [weak model] in model?.kill(process.pid) }),
                        (String(localized: "Force Kill"), .forceKillProcess, { [weak model] in model?.kill(process.pid, force: true) }),
                    ] + copies
                let guarded = register(actions, target: target, model: model)
                row.menu = menu(actions, handlers: guarded)
                row.actionButton = button(
                    "", symbol: "xmark", help: String(localized: "Terminate Process"), command: .terminateProcess,
                    action: guarded[.terminateProcess] ?? {})
                add(row, to: information)
            }
        }
    }

    private func directory(_ path: String, editor: ExternalEditor) {
        let target = "directory:\(path)"
        let value = label(path, size: 11, color: .secondaryLabelColor)
        value.isSelectable = true
        value.maximumNumberOfLines = 2
        value.lineBreakMode = .byTruncatingHead
        value.toolTip = path
        let url = URL(fileURLWithPath: path)
        let entries: [(String, AppCommand, () -> Void)] = [
            (String(localized: "Copy Path"), .copyPath, { Self.copy(path) }),
            (String(localized: "Open in Finder"), .revealInFinder, { NSWorkspace.shared.activateFileViewerSelecting([url]) }),
            (editor.openTitle, .openFileInExternalEditor, { if editor.isAvailable { editor.open(url) } }),
        ]
        let guarded = model.map { register(entries, target: target, model: $0) } ?? [:]
        value.menu = menu(Array(entries.prefix(1)), handlers: guarded)
        add(value, to: information)
        let actions = InfoActionRow()
        actions.targetID = target
        actions.onSelect = { [weak self] in self?.selectedTarget = target }
        actions.distribution = .fillEqually
        actions.spacing = 4
        actions.addArrangedSubview(
            button(
                "Finder", symbol: "arrow.up.forward.app", help: String(localized: "Open in Finder"), command: .revealInFinder,
                action: guarded[.revealInFinder] ?? {}))
        let openEditor = button(
            editor.title, symbol: "chevron.left.forwardslash.chevron.right",
            help: String(localized: "Open in \(editor.title)"), command: .openFileInExternalEditor,
            action: guarded[.openFileInExternalEditor] ?? {})
        openEditor.isEnabled = editor.isAvailable && AppSettings.shared.isCommandEnabled(.openFileInExternalEditor)
        actions.addArrangedSubview(openEditor)
        actions.addArrangedSubview(
            button(
                String(localized: "Copy"), symbol: "doc.on.doc", help: String(localized: "Copy Path"), command: .copyPath,
                action: guarded[.copyPath] ?? {}))
        add(actions, to: information)
    }

    private func section(
        _ id: String, title: String, count: Int = 0, in stack: NSStackView,
        help: String? = nil, accessory: NSView? = nil, body: () -> Void
    ) {
        let heading = button(
            count > 0 ? "\(title)  \(count)" : title,
            symbol: collapsed.contains(id) ? "chevron.right" : "chevron.down",
            help: help ?? title
        ) { [weak self] in
            guard let self else { return }
            if self.collapsed.contains(id) { self.collapsed.remove(id) } else { self.collapsed.insert(id) }
            if id == "vim" { self.rebuildHints() } else { self.renderInformation?() }
        }
        heading.font = .systemFont(ofSize: 9.5 * fontScale, weight: .medium)
        heading.contentTintColor = .secondaryLabelColor
        heading.setAccessibilityValue(String(localized: collapsed.contains(id) ? "Collapsed" : "Expanded"))
        if let accessory {
            let header = NSStackView(views: [heading, accessory])
            header.spacing = 4
            heading.setContentHuggingPriority(.defaultLow, for: .horizontal)
            accessory.widthAnchor.constraint(lessThanOrEqualTo: header.widthAnchor, multiplier: 0.5).isActive = true
            add(header, to: stack)
        } else {
            add(heading, to: stack)
        }
        if !collapsed.contains(id) { body() }
    }

    private func label(
        _ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
        color: NSColor = .labelColor
    ) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .systemFont(ofSize: size * fontScale, weight: weight)
        field.textColor = color
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return field
    }

    private func button(_ title: String, symbol: String, help: String, command: AppCommand? = nil, action: @escaping () -> Void) -> NSButton
    {
        let button = SettingsActionButton(title: title) {
            guard command.map({ AppSettings.shared.isCommandEnabled($0) }) != false else { return }
            action()
        }
        button.isEnabled = command.map { AppSettings.shared.isCommandEnabled($0) } != false
        if title.isEmpty {
            let target = button.target
            let action = button.action
            button.cell = CenteredIconButtonCell(textCell: "")
            button.target = target
            button.action = action
        }
        button.isBordered = false
        button.alignment = .left
        button.lineBreakMode = .byTruncatingTail
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 10 * fontScale, weight: .regular))
        button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        button.font = .systemFont(ofSize: 10 * fontScale)
        button.toolTip = help
        button.setAccessibilityLabel(title.isEmpty ? help : title)
        button.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return button
    }

    private func add(_ view: NSView, to stack: NSStackView) {
        view.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
    }

    private func clear(_ stack: NSStackView) {
        for view in stack.arrangedSubviews {
            stack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
    }

    private func register(_ actions: [(String, AppCommand, () -> Void)], target: String, model: SessionInfoModel) -> [AppCommand: () ->
        Void]
    {
        let source = model.remoteSource
        let shellPID = model.shellPid
        var handlers: [AppCommand: () -> Void] = [:]
        for (_, command, action) in actions {
            handlers[command] = { [weak self, weak model] in
                guard let self, let model, self.model === model, model.remoteSource == source, model.shellPid == shellPID,
                    AppSettings.shared.isCommandEnabled(command), self.targetIsCurrent(target)
                else { return }
                if command == .terminateProcess || command == .forceKillProcess {
                    guard source == nil, self.rowActions[target] != nil else { return }
                }
                self.selectedTarget = target
                action()
            }
        }
        rowActions[target] = handlers
        return handlers
    }

    private func targetIsCurrent(_ target: String) -> Bool {
        guard let model else { return false }
        return model.processes.contains { target == "process:\($0.pid):\($0.executable)" }
            || model.ports.contains { target == "port:\($0.id)" }
            || target == "directory:\(model.rootPath)" || target == "directory:\(model.projectRootPath)"
    }

    private func menu(_ actions: [(String, AppCommand, () -> Void)], handlers: [AppCommand: () -> Void]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for (title, command, _) in actions {
            if let handler = handlers[command] { menu.addItem(InfoMenuItem(title: title, command: command, handler: handler)) }
        }
        return menu
    }

    private static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

private final class InfoMenuItem: NSMenuItem {
    private let handler: () -> Void
    private let command: AppCommand
    init(title: String, command: AppCommand, handler: @escaping () -> Void) {
        self.handler = handler
        self.command = command
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
        AppSettings.shared.applyCommandShortcut(to: self, for: command)
        isEnabled = AppSettings.shared.isCommandEnabled(command)
    }
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    @objc private func invoke() {
        guard isEnabled, AppSettings.shared.isCommandEnabled(command) else { return }
        handler()
    }
}

private final class InfoActionRow: NSStackView {
    var targetID: String?
    var onSelect: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func mouseDown(with event: NSEvent) {
        onSelect?()
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }
    override func menu(for event: NSEvent) -> NSMenu? {
        onSelect?()
        return super.menu(for: event)
    }
    var actionButton: NSButton? {
        didSet {
            oldValue?.removeFromSuperview()
            if let actionButton {
                addArrangedSubview(actionButton)
                actionButton.alphaValue = 0
            }
        }
    }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(
            NSTrackingArea(
                rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { actionButton?.alphaValue = 1 }
    override func mouseExited(with event: NSEvent) { actionButton?.alphaValue = 0 }
}

private final class InfoDocumentStack: NSStackView {
    override var isFlipped: Bool { true }
}
