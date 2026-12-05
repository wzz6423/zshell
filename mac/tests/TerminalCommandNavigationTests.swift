import Foundation

private enum NavigationFailure: Error { case failed(String) }

@main
struct TerminalCommandNavigationTests {
    static func main() throws {
        let surfaceID = UUID()
        let records = (1 ... 4).map { blockID in
            TerminalCommandRecord(
                id: UUID(), command: "command \(blockID)", startedAt: .distantPast,
                outputLocation: .init(surfaceID: surfaceID, blockID: UInt64(blockID)))
        }
        var rows: [UInt64: UInt64] = [1: 10, 2: 20, 3: 30, 4: 40]
        var navigation = TerminalCommandNavigation()
        func target(forward: Bool = false, top: UInt64 = 30, bottom: Bool = false, input: [TerminalCommandRecord]? = nil)
            -> TerminalCommandRecord?
        {
            navigation.target(in: input ?? records, forward: forward, viewportTopRow: top, atLiveBottom: bottom) {
                $0.surfaceID == surfaceID ? rows[$0.blockID] : nil
            }
        }
        try check(target(bottom: true)?.id == records[3].id, "live bottom starts at the most recent command, including short commands")
        try check(target(forward: true, bottom: true) == nil, "next is unavailable at live bottom before navigation")
        try check(target()?.id == records[1].id, "previous starts before the current viewport top")
        try check(target(forward: true)?.id == records[3].id, "next starts after the current viewport top")
        try check(target(top: 0) == nil, "previous is unavailable above the first command")
        navigation.didReveal(records[3])
        try check(target(bottom: true)?.id == records[2].id, "clamped viewport still advances to the preceding record")
        try check(target(forward: true, bottom: true) == nil, "newest command has no following record")
        navigation.didReveal(records[2])
        try check(target(forward: true, bottom: true)?.id == records[3].id, "navigation can reverse direction within one viewport")
        rows = [1: 3, 2: 6, 3: 9, 4: 12]
        try check(target()?.id == records[1].id, "reflow resolves the selected identity against fresh rows")
        rows.removeValue(forKey: 2)
        try check(target()?.id == records[0].id, "navigation skips records whose output has expired")
        navigation.didReveal(records[0])
        try check(target(top: 0) == nil, "oldest selected command has no predecessor")
        navigation.reset()
        try check(target(forward: true, top: 7)?.id == records[2].id, "external navigation resets the anchor to the current viewport")
        navigation.didReveal(records[2])
        var replacement = records
        replacement[2].outputLocation = .init(surfaceID: UUID(), blockID: 3)
        try check(target(top: 7, input: replacement)?.id == records[0].id, "a replacement surface never inherits an old navigation anchor")
        navigation.didReveal(records[2])
        replacement = records
        replacement[2] = .init(id: UUID(), command: "reused block", startedAt: .distantPast, outputLocation: records[2].outputLocation)
        try check(
            target(top: 7, input: replacement)?.id == records[0].id, "a reused native block ID does not inherit the previous execution")
        try check(target(input: []) == nil, "clearing records disables navigation")
        print("Command navigation: 15 checks passed")
    }

    private static func check(_ value: @autoclosure () -> Bool, _ message: String) throws {
        guard value() else { throw NavigationFailure.failed(message) }
        print("PASS \(message)")
    }
}
