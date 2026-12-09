import AppKit
import Combine

final class WorkspaceSearchViewController: NSViewController, NSPopoverDelegate, NSSearchFieldDelegate, NSTableViewDataSource,
    NSTableViewDelegate
{
    private struct Destination: Equatable {
        let projectID: UUID
        let tabID: UUID?
    }

    private struct Result: Equatable {
        let destination: Destination
        let title: String
        let detail: String
        let symbol: String
    }

    private let manager: TerminalManager
    private weak var popover: NSPopover?
    private let searchField = NSSearchField()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let emptyLabel = NSTextField(labelWithString: "")
    private var entries: [Result] = []
    private var results: [Result] = []
    private var settingsObservation: AnyCancellable?

    init(manager: TerminalManager, popover: NSPopover) {
        self.manager = manager
        self.popover = popover
        super.init(nibName: nil, bundle: nil)
        settingsObservation = AppSettings.shared.$disabledCommands
            .map { $0.contains(.searchWorkspace) }.removeDuplicates()
            .sink { [weak self] disabled in
                if disabled { self?.popover?.close() }
            }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 84))
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(updateQuery)
        searchField.sendsSearchStringImmediately = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(openClickedResult)
        table.headerView = nil
        table.style = .plain
        table.rowHeight = 36
        table.intercellSpacing = .zero
        table.backgroundColor = .clear
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("workspace-result"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.lineBreakMode = .byTruncatingTail

        for child in [searchField, scroll, emptyLabel] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            searchField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            searchField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 6),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 6),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -6),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
            emptyLabel.leadingAnchor.constraint(equalTo: searchField.leadingAnchor),
            emptyLabel.trailingAnchor.constraint(equalTo: searchField.trailingAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
        ])
    }

    func refresh() {
        guard AppSettings.shared.isCommandEnabled(.searchWorkspace) else { popover?.close(); return }
        let label = String(localized: "Search Projects and Tabs")
        searchField.placeholderString = label
        searchField.setAccessibilityLabel(label)
        var updated: [Result] = []
        for project in manager.sidebarOrderedProjects {
            let name = project.sharedHost.map { "\(project.name) — \($0.name)" } ?? project.name
            updated.append(
                Result(
                    destination: Destination(projectID: project.id, tabID: nil),
                    title: name, detail: project.customDirectory ?? project.selectedSession?.directoryLabel ?? "",
                    symbol: project.isRemote ? "network" : "folder"))
            for tab in project.tabsInStripOrder {
                updated.append(
                    Result(
                        destination: Destination(projectID: project.id, tabID: tab.id),
                        title: tab.displayTitle ?? String(localized: "Tab"), detail: name,
                        symbol: tab.focusedContent?.systemImage ?? "terminal"))
            }
        }
        let selected = results.indices.contains(table.selectedRow) ? results[table.selectedRow].destination : nil
        entries = updated
        filter(selecting: selected)
    }

    func popoverDidShow(_ notification: Notification) {
        focusSearch()
    }

    func focusSearch() {
        guard AppSettings.shared.isCommandEnabled(.searchWorkspace) else { popover?.close(); return }
        view.window?.makeFirstResponder(searchField)
    }

    @objc private func updateQuery() { filter() }

    private func filter(selecting destination: Destination? = nil) {
        guard AppSettings.shared.isCommandEnabled(.searchWorkspace) else { popover?.close(); return }
        let terms = searchField.stringValue.split(whereSeparator: \.isWhitespace).map(String.init)
        let filtered =
            terms.isEmpty
            ? entries
            : entries.filter { entry in
                terms.allSatisfy { entry.title.localizedStandardContains($0) || entry.detail.localizedStandardContains($0) }
            }
        let emptyMessage = terms.isEmpty ? String(localized: "No open projects") : String(localized: "No matches")
        if filtered.isEmpty { emptyLabel.stringValue = emptyMessage }
        scroll.isHidden = filtered.isEmpty
        emptyLabel.isHidden = !filtered.isEmpty
        if filtered != results || (destination == nil && !filtered.isEmpty) {
            results = filtered
            table.reloadData()
            if !results.isEmpty {
                let index = results.firstIndex { $0.destination == destination } ?? 0
                selectRow(index)
            }
        }
        let size = NSSize(width: 340, height: 48 + CGFloat(min(max(1, results.count), 6)) * table.rowHeight)
        if popover?.contentSize != size { popover?.contentSize = size }
    }

    private func selectRow(_ index: Int) {
        guard results.indices.contains(index) else { return }
        table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
        table.scrollRowToVisible(index)
    }

    @objc private func openClickedResult() { openResult(at: table.clickedRow) }

    private func openResult(at index: Int) {
        guard AppSettings.shared.isCommandEnabled(.searchWorkspace), results.indices.contains(index) else { return }
        let destination = results[index].destination
        guard let project = manager.projects.first(where: { $0.id == destination.projectID }),
            destination.tabID.map({ id in project.tabs.contains { $0.id == id } }) != false
        else {
            refresh()
            return
        }
        popover?.close()
        manager.selectedProjectID = project.id
        if let tabID = destination.tabID { project.selectedTabID = tabID }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
        guard !textView.hasMarkedText() else { return false }
        switch command {
        case #selector(NSResponder.moveUp(_:)):
            selectRow(max(0, table.selectedRow - 1))
        case #selector(NSResponder.moveDown(_:)):
            selectRow(min(results.count - 1, table.selectedRow + 1))
        case #selector(NSResponder.insertNewline(_:)):
            openResult(at: table.selectedRow)
        case #selector(NSResponder.cancelOperation(_:)):
            popover?.close()
        default:
            return false
        }
        return true
    }

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let result = results[row]
        let identifier = NSUserInterfaceItemIdentifier("workspace-search-cell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? WorkspaceSearchCell ?? WorkspaceSearchCell(frame: .zero)
        cell.identifier = identifier
        cell.textField?.stringValue = result.title
        cell.detail.stringValue = result.detail
        cell.detail.isHidden = result.detail.isEmpty
        cell.imageView?.image = NSImage(systemSymbolName: result.symbol, accessibilityDescription: nil)
        return cell
    }
}

private final class WorkspaceSearchCell: NSTableCellView {
    let detail = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let title = NSTextField(labelWithString: "")
        let icon = NSImageView()
        icon.contentTintColor = .secondaryLabelColor
        detail.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        detail.textColor = .secondaryLabelColor
        for label in [title, detail] { label.lineBreakMode = .byTruncatingTail }
        let labels = NSStackView(views: [title, detail])
        labels.orientation = .vertical
        labels.distribution = .fill
        labels.alignment = .leading
        labels.spacing = 1
        for child in [icon, labels] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 16),
            icon.heightAnchor.constraint(equalToConstant: 16),
            labels.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 8),
            labels.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            labels.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textField = title
        imageView = icon
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
