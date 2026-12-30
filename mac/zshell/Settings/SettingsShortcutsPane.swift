//
//  SettingsShortcutsPane.swift
//  zshell
//

import AppKit

final class SettingsShortcutsPane: SettingsPaneViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let table = NSTableView()
    private let commands = AppCommand.Category.allCases.flatMap { category in
        AppCommand.allCases.filter { $0.category == category }
    }
    private var cells: [Int: (view: NSTableCellView, width: NSLayoutConstraint)] = [:]
    private var recorders: [AppCommand: CommandShortcutRecorder] = [:]
    private var switches: [AppCommand: SettingsSwitch] = [:]
    private var rows: [AppCommand: SettingsRow] = [:]
    private var clearButtons: [AppCommand: SettingsActionButton] = [:]
    private var restoreButtons: [AppCommand: SettingsActionButton] = [:]

    private lazy var resetRow = SettingsButtonRow(
        title: String(localized: "Restore Default Shortcuts")
    ) { [weak self] in
        self?.settings.resetCommandShortcuts()
        self?.rows.forEach { command, row in row.setDescription(command.usageDescription ?? "") }
    }

    override var transitionViews: [NSView] { [table] }

    override func applyScrollMotion(_ motion: ScrollEdgeMotion) {
        table.enumerateAvailableRowViews { [self] row, index in
            guard motion.intersectsEdge(row), let content = cells[index]?.view.subviews.first else { return }
            motion.apply(content, as: index == 0 ? .title : .content)
        }
    }

    override func loadView() {
        let scroll = makeScrollView()
        table.headerView = nil
        table.style = .plain
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.intercellSpacing = .zero
        table.rowHeight = SettingsMetrics.rowIconSize + 2 * SettingsMetrics.rowVerticalInset + 1
        table.usesAutomaticRowHeights = true
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        let column = NSTableColumn(identifier: .init("command"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.delegate = self
        table.dataSource = self
        scroll.documentView = table
        view = scroll
    }

    func numberOfRows(in tableView: NSTableView) -> Int { commands.count + 2 }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row index: Int) -> NSView? {
        let width = tableColumn?.width ?? tableView.bounds.width
        if let cell = cells[index] {
            cell.width.constant = width
            cell.view.needsLayout = true
            return cell.view
        }
        let content: NSView
        let top: CGFloat
        let bottom: CGFloat
        if index == 0 {
            content = categoryTitle
            top = SettingsMetrics.paneVerticalInset
            bottom = SettingsMetrics.groupSpacing
        } else if index > commands.count {
            content = resetRow
            top = 0
            bottom = SettingsMetrics.paneVerticalInset
        } else {
            let command = commands[index - 1]
            let first = index == 1 || commands[index - 2].category != command.category
            let last = index == commands.count || commands[index].category != command.category
            content = SettingsGroup(
                header: first ? command.category.title : nil, rows: [makeRow(command)],
                continuesAbove: !first, continuesBelow: !last)
            top = 0
            bottom = last ? SettingsMetrics.groupSpacing : 0
        }
        let cell = NSTableCellView()
        content.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(content)
        // AppKit measures a detached cell at its minimum width unless it has a
        // preferred width. That would put the controls on a second line.
        let preferredWidth = cell.widthAnchor.constraint(equalToConstant: width)
        preferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            preferredWidth,
            content.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: SettingsMetrics.paneInset),
            content.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -SettingsMetrics.paneInset),
            content.topAnchor.constraint(equalTo: cell.topAnchor, constant: top),
            content.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -bottom),
        ])
        cells[index] = (cell, preferredWidth)
        return cell
    }

    @discardableResult
    private func syncMountedRowHeights() -> Bool {
        if let width = table.tableColumns.first?.width, width > 0 {
            for cell in cells.values where cell.view.superview != nil && cell.width.constant != width {
                cell.width.constant = width
                cell.view.needsLayout = true
            }
        }
        table.layoutSubtreeIfNeeded()
        let visibleRows = table.rows(in: table.visibleRect)
        guard visibleRows.length > 0 else { return false }
        var grown = IndexSet()
        var shrank = false
        for index in visibleRows.location ..< visibleRows.upperBound {
            guard let cell = cells[index],
                cell.view.superview != nil,
                table.view(atColumn: 0, row: index, makeIfNecessary: false) === cell.view
            else { continue }
            cell.view.layoutSubtreeIfNeeded()
            let delta = cell.view.fittingSize.height - table.rect(ofRow: index).height
            if delta > 0.5 {
                grown.insert(index)
            } else if delta < -0.5 {
                shrank = true
            }
        }
        if shrank {
            // AppKit keeps cached automatic row heights when rows shrink back to inline layout.
            table.reloadData()
            table.layoutSubtreeIfNeeded()
            return true
        }
        if !grown.isEmpty {
            table.noteHeightOfRows(withIndexesChanged: grown)
            table.layoutSubtreeIfNeeded()
            return true
        }
        return false
    }

    func tableViewColumnDidResize(_ notification: Notification) {
        guard let width = table.tableColumns.first?.width, width > 0, !cells.isEmpty else { return }
        for cell in cells.values where cell.view.superview != nil && cell.width.constant != width {
            cell.width.constant = width
            cell.view.needsLayout = true
        }
        // A row can switch back to one line during layout, after the table cached its height.
        DispatchQueue.main.async { [weak self] in
            guard let self, table.tableColumns.first?.width == width else { return }
            syncMountedRowHeights()
        }
    }

    override func revealSearchResult(_ title: String, in section: String? = nil, identifier: String? = nil) -> Bool {
        let index: Int
        if let commandIndex = commands.firstIndex(where: {
            if let identifier { return $0.rawValue == identifier }
            return $0.title == title && (section == nil || $0.category.title == section)
        }) {
            index = commandIndex + 1
        } else if identifier == nil, title == resetRow.button.title {
            index = commands.count + 1
        } else {
            return false
        }
        view.superview?.layoutSubtreeIfNeeded()
        // SettingsRow.layout() can toggle inline/compact orientation during layout,
        // shifting automatic row heights and moving the target row out of the viewport
        // after scrollRowToVisible(_:) ran against stale rects.
        for _ in 0 ..< 4 {
            _ = syncMountedRowHeights()
            table.scrollRowToVisible(index)
            let heightsChanged = syncMountedRowHeights()
            if table.visibleRect.isEmpty { break }
            if !heightsChanged,
                table.view(atColumn: 0, row: index, makeIfNecessary: false) != nil,
                table.visibleRect.contains(table.rect(ofRow: index))
            {
                break
            }
        }
        return true
    }

    private func makeRow(_ command: AppCommand) -> SettingsRow {
        let toggle = SettingsSwitch { AppSettings.shared.setCommandEnabled($0, for: command) }
        toggle.setAccessibilityLabel(command.title)
        switches[command] = toggle

        let recorder = CommandShortcutRecorder(frame: .zero)
        recorder.setAccessibilityLabel(command.title)
        recorder.onShortcutChanged = { [weak self] shortcut in
            self?.apply(shortcut, to: command) ?? false
        }
        recorders[command] = recorder

        let clear = SettingsActionButton(title: "") { [weak self] in
            _ = self?.settings.setCommandShortcut(nil, for: command)
            self?.rows[command]?.setDescription(command.usageDescription ?? "")
        }
        clear.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: String(localized: "Clear Shortcut"))
        clear.toolTip = String(localized: "Clear Shortcut")
        clearButtons[command] = clear

        let restore = SettingsActionButton(title: String(localized: "Reset")) { [weak self] in
            if let conflict = self?.settings.restoreDefaultCommandShortcut(for: command) {
                self?.rows[command]?.setDescription(Self.conflictDescription(for: conflict))
                return
            }
            self?.rows[command]?.setDescription(command.usageDescription ?? "")
        }
        restore.toolTip = String(localized: "Restore Default Shortcuts")
        restoreButtons[command] = restore

        let controls = NSStackView(views: command.supportsShortcut ? [toggle, recorder, clear, restore] : [toggle])
        controls.orientation = .horizontal
        controls.spacing = 6
        let row = SettingsRow(title: command.title, description: command.usageDescription ?? "", control: controls)
        row.identifier = .init(command.rawValue)
        rows[command] = row
        sync(command)
        return row
    }

    override func syncFromSettings() {
        for command in rows.keys { sync(command) }
        resetRow.button.isEnabled = !settings.commandShortcuts.isEmpty || !settings.unboundCommandShortcuts.isEmpty
    }

    private func sync(_ command: AppCommand) {
        switches[command]?.isOn = settings.isCommandEnabled(command)
        let shortcut = settings.resolvedCommandShortcut(for: command)
        recorders[command]?.setShortcut(shortcut)
        clearButtons[command]?.isEnabled = shortcut != nil
        restoreButtons[command]?.isEnabled =
            settings.commandShortcuts[command] != nil
            || settings.unboundCommandShortcuts.contains(command)
    }

    private func apply(_ shortcut: CommandShortcut, to command: AppCommand) -> Bool {
        guard let conflict = settings.setCommandShortcut(shortcut, for: command) else {
            rows[command]?.setDescription(command.usageDescription ?? "")
            return true
        }
        rows[command]?.setDescription(Self.conflictDescription(for: conflict))
        return false
    }

    static func conflictDescription(
        for conflict: AppSettings.CommandShortcutConflict
    ) -> String {
        switch conflict {
        case .command(let command):
            String(
                localized: "Already used by “\(command.title)”",
                comment: "A recorded shortcut is taken by another command. The placeholder is that command's name."
            )
        case .quickTerminal:
            String(localized: "Already used by the Quick Terminal")
        case .reserved(let title):
            String(
                localized: "Already used by “\(title)”",
                comment: "A recorded shortcut is taken by another command. The placeholder is that command's name.")
        case .invalid: String(localized: "Press shortcut")
        }
    }
}
