import Foundation

struct TerminalCommandNavigation {
    private struct Selection {
        let id: UUID
        let location: TerminalCommandOutputLocation
    }

    private var selection: Selection?

    mutating func reset() { selection = nil }

    mutating func didReveal(_ record: TerminalCommandRecord) {
        selection = record.outputLocation.map { Selection(id: record.id, location: $0) }
    }

    func target(
        in records: [TerminalCommandRecord], forward: Bool, viewportTopRow: UInt64, atLiveBottom: Bool,
        outputRow: (TerminalCommandOutputLocation) -> UInt64?
    ) -> TerminalCommandRecord? {
        let anchor = selection.flatMap { selection in
            records.firstIndex { $0.id == selection.id && $0.outputLocation == selection.location }
        }
        if let anchor, let location = records[anchor].outputLocation, outputRow(location) != nil {
            for index in stride(from: anchor + (forward ? 1 : -1), to: forward ? records.count : -1, by: forward ? 1 : -1) {
                if records[index].outputLocation.flatMap(outputRow) != nil { return records[index] }
            }
            return nil
        }
        if atLiveBottom, forward { return nil }
        for index in stride(from: forward ? 0 : records.count - 1, to: forward ? records.count : -1, by: forward ? 1 : -1) {
            guard let row = records[index].outputLocation.flatMap(outputRow) else { continue }
            if atLiveBottom || (forward ? row > viewportTopRow : row < viewportTopRow) { return records[index] }
        }
        return nil
    }
}
