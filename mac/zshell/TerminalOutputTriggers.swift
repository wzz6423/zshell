import Foundation

nonisolated struct TerminalOutputTriggerRule: Sendable {
    let expression: NSRegularExpression
    let label: String

    static func firstMatch(in output: String, rules: [Self], deadline: UInt64) -> String? {
        guard !output.isEmpty else { return nil }
        let range = NSRange(output.startIndex..., in: output)
        for rule in rules {
            guard !Task.isCancelled, DispatchTime.now().uptimeNanoseconds < deadline else { return nil }
            var matched = false
            rule.expression.enumerateMatches(in: output, options: [.reportProgress], range: range) { result, _, stop in
                if Task.isCancelled || DispatchTime.now().uptimeNanoseconds >= deadline {
                    stop.pointee = true
                } else if result != nil {
                    matched = true
                    stop.pointee = true
                }
            }
            if matched { return rule.label }
        }
        return nil
    }
}

@MainActor
final class TerminalOutputTriggers {
    static let shared = TerminalOutputTriggers()
    private static let maximumJobs = 4
    private static let maximumCells: UInt64 = 16_384
    private static let maximumBytes = 8_192
    nonisolated private static let deadlineNanos: UInt64 = 20_000_000
    private var rules: [TerminalOutputTriggerRule] = []
    private struct Job {
        let sessionID: UUID
        let task: Task<Void, Never>
    }
    private var jobs: [UUID: Job] = [:]

    func replaceRules(_ configuration: TerminalOutputTriggerConfiguration) {
        for job in jobs.values { job.task.cancel() }
        rules = configuration.activeEntries.compactMap { entry in
            guard let label = AgentConversationHistoryRecord.normalizedText(entry.label, maximumBytes: 120),
                let expression = try? NSRegularExpression(pattern: entry.pattern, options: [.anchorsMatchLines])
            else { return nil }
            return .init(expression: expression, label: label)
        }
    }

    func cancel(for sessionID: UUID) {
        for job in jobs.values where job.sessionID == sessionID { job.task.cancel() }
    }

    func observe(_ records: [TerminalCommandRecord], previous: [TerminalCommandRecord], in session: TerminalSession) {
        let capacity = Self.maximumJobs - jobs.count
        guard !rules.isEmpty, capacity > 0,
            let columns = session.surface.commandOutputColumns, columns > 0, UInt64(columns) <= Self.maximumCells
        else { return }
        let previousCompletions = Set(previous.lazy.filter { $0.finishedAt != nil }.map(\.id))
        let completed = records.lazy.filter {
            $0.finishedAt != nil && $0.outputLocation != nil && !previousCompletions.contains($0.id)
        }
        for record in completed.prefix(capacity) {
            guard let location = record.outputLocation, let region = session.surface.commandRegion(at: location),
                Self.isBounded(region, columns: UInt64(columns)),
                let output = session.surface.commandText(at: location, part: .output, maxBytes: Self.maximumBytes),
                !output.isEmpty
            else { continue }
            let id = record.id
            let task = Task.detached(priority: .utility) { [rules, weak self, weak session] in
                let label = TerminalOutputTriggerRule.firstMatch(
                    in: output, rules: rules, deadline: DispatchTime.now().uptimeNanoseconds + Self.deadlineNanos)
                await self?.finish(id, in: session, label: label)
            }
            jobs[id] = Job(sessionID: session.id, task: task)
        }
    }

    private static func isBounded(_ region: TerminalCommandRegion, columns: UInt64) -> Bool {
        let start = region.outputStart
        let end = region.outputEnd
        guard end > start, end.row - start.row <= maximumCells,
            start.column <= columns, end.column <= columns
        else { return false }
        // Both engines extract the region before applying their byte limit.
        let rows = end.row - start.row
        let cells = rows * columns + UInt64(end.column) - UInt64(start.column)
        return cells <= maximumCells
    }

    private func finish(_ id: UUID, in session: TerminalSession?, label: String?) {
        guard let job = jobs.removeValue(forKey: id), !job.task.isCancelled, let label, let session,
            !session.hasExited, !session.isTerminating
        else { return }
        TerminalNotificationService.shared.postOutputTrigger(label: label, session: session, commandID: id)
    }
}
