import Foundation

nonisolated struct TerminalOutputTriggerConfiguration: Equatable {
    static let slots = 1 ... 8
    private static let prefix = "terminal.output-triggers"
    let enabled: Bool
    private let entries: [String: String]

    init(_ toml: [String: TOML.Value] = [:]) {
        enabled = toml["\(Self.prefix).enabled"]?.bool ?? false
        var entries: [String: String] = [:]
        for slot in Self.slots {
            for field in ["pattern", "label"] {
                let key = "\(Self.prefix).\(slot).\(field)"
                entries[key] = toml[key]?.string
            }
        }
        self.entries = entries
    }

    var configLines: [String] {
        let settings = enabled ? ["\(Self.prefix).enabled = true"] : []
        return settings + entries.sorted(by: { $0.key < $1.key }).map { "\($0.key) = \(TOML.quote($0.value))" }
    }

    var activeEntries: [(pattern: String, label: String)] {
        guard enabled else { return [] }
        return Self.slots.compactMap { slot in
            let key = "\(Self.prefix).\(slot)"
            guard let pattern = entries["\(key).pattern"], !pattern.isEmpty, pattern.utf8.count <= 256,
                let label = entries["\(key).label"], label.utf8.count <= 120
            else { return nil }
            return (pattern, label)
        }
    }

    func withEnabled(_ enabled: Bool) -> Self {
        var values = entries.mapValues { TOML.Value.string($0) }
        values["\(Self.prefix).enabled"] = .bool(enabled)
        return Self(values)
    }
}
