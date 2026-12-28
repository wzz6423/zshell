"""Exercise the workspace log scanner without starting the application."""
from pathlib import Path
import subprocess
import tempfile
import unittest

MAC = Path(__file__).resolve().parents[1]


class WorkspaceLogSearchIndexTests(unittest.TestCase):
    def test_unicode_duplicates_limits_and_cancellation(self):
        with tempfile.TemporaryDirectory(prefix="zshell-log-index-") as directory:
            source = Path(directory) / "Probe.swift"
            binary = Path(directory) / "probe"
            source.write_text(r'''
import Darwin
import Foundation

func referenceSearch(
    text: String, query: String, limit: Int, isCancelled: () -> Bool = { false }
) -> WorkspaceLogSearchIndex.Result {
    func fold(_ byte: UInt8) -> UInt8 { (65 ... 90).contains(byte) ? byte + 32 : byte }
    let needle = Data(query.utf8.map(fold))
    guard !needle.isEmpty, limit >= 0 else {
        return .init(matches: [], total: 0, cancelled: false)
    }
    var text = text
    return text.withUTF8 { original in
        let searchable = Data(original.map(fold))
        var cursor = 0
        var total = 0
        var matches: [WorkspaceLogSearchIndex.Match] = []
        while cursor < original.count {
            if isCancelled() { return .init(matches: [], total: 0, cancelled: true) }
            guard let range = searchable.range(of: needle, in: cursor ..< searchable.endIndex) else { break }
            if matches.count < limit {
                var lower = range.lowerBound
                var upper = range.upperBound
                while lower > 0, range.lowerBound - lower < 100, original[lower - 1] != 10 { lower -= 1 }
                while upper < original.count, upper - range.upperBound < 100, original[upper] != 10 { upper += 1 }
                while lower > 0, lower < original.count, original[lower] & 0xc0 == 0x80 { lower -= 1 }
                while upper < original.count, original[upper] & 0xc0 == 0x80 { upper += 1 }
                matches.append(.init(occurrence: total, snippet: String(decoding: original[lower ..< upper], as: UTF8.self)))
            }
            total += 1
            cursor = range.upperBound
        }
        return .init(matches: matches, total: total, cancelled: false)
    }
}

func assertEquivalent(_ text: String, _ query: String, _ limit: Int, _ label: String) {
    let expected = referenceSearch(text: text, query: query, limit: limit)
    let actual = WorkspaceLogSearchIndex.search(text: text, query: query, limit: limit)
    precondition(actual.cancelled == expected.cancelled, "\(label): cancelled mismatch")
    precondition(actual.total == expected.total, "\(label): total \(actual.total) != \(expected.total)")
    precondition(actual.matches.map(\.occurrence) == expected.matches.map(\.occurrence), "\(label): occurrences mismatch")
    precondition(actual.matches.map(\.snippet) == expected.matches.map(\.snippet), "\(label): snippets mismatch")
}

func currentMallocBytes() -> Int {
    var stats = malloc_statistics_t()
    malloc_zone_statistics(nil, &stats)
    return stats.size_in_use
}

@main struct Probe {
    static func main() {
        let result = WorkspaceLogSearchIndex.search(
            text: "first NEE DLE\n中文 needle Café e\u{301} needle\nneedle", query: "needle", limit: 2)
        precondition(result.total == 3 && result.matches.count == 2)
        precondition(result.matches.map(\.occurrence) == [0, 1])
        precondition(result.matches[0].snippet.contains("中文 needle Café e\u{301}"))
        let folded = WorkspaceLogSearchIndex.search(text: "aAaA", query: "AA", limit: 5)
        precondition(folded.total == 2 && folded.matches.map(\.occurrence) == [0, 1])
        let unicode = WorkspaceLogSearchIndex.search(text: "é e\u{301} é", query: "é", limit: 5)
        precondition(unicode.total == 2)
        let clipped = WorkspaceLogSearchIndex.search(text: String(repeating: "文", count: 80) + "hit", query: "hit", limit: 1)
        precondition(!clipped.matches[0].snippet.contains("\u{fffd}"))
        for text in ["needle", "n"] {
            let cancelled = WorkspaceLogSearchIndex.search(text: text, query: "needle", limit: 1, isCancelled: { true })
            precondition(cancelled.cancelled && cancelled.matches.isEmpty)
        }

        let block = 64 * 1024
        let prefix = String(repeating: "x", count: block - 1)
        let boundary = WorkspaceLogSearchIndex.search(
            text: prefix + "文HiT\nsecond 文hit", query: "文hit", limit: 2)
        precondition(boundary.total == 2 && boundary.matches.map(\.occurrence) == [0, 1])
        precondition(boundary.matches[0].snippet == String(repeating: "x", count: 100) + "文HiT")
        precondition(boundary.matches[1].snippet == "second 文hit")
        let overlap = WorkspaceLogSearchIndex.search(text: prefix + "aAaA", query: "AA", limit: 1)
        precondition(overlap.total == 2 && overlap.matches.count == 1)
        let longQuery = String(repeating: "a", count: block) + "b"
        let long = WorkspaceLogSearchIndex.search(text: prefix + longQuery + longQuery, query: longQuery, limit: 0)
        precondition(long.total == 2 && long.matches.isEmpty)

        // Equivalence across 64 KiB boundaries: 1-byte needle, exact-block & longer needles, multibyte UTF-8 context.
        let utf8Context = String(repeating: "文", count: 40) + "e\u{301}"
        let boundaryRich =
            String(repeating: "a", count: block - 60) + utf8Context + "HeLLo" + utf8Context
            + String(repeating: "b", count: block - 10) + "ABABA" + String(repeating: "b", count: 10)
            + "aBaBa" + "z" + utf8Context + "X" + utf8Context
        assertEquivalent(boundaryRich, "x", 10, "1-byte needle")
        assertEquivalent(boundaryRich, "a", 10, "1-byte repeated needle")
        assertEquivalent(boundaryRich, "hello", 10, "mixed-case across boundary with UTF-8 context")
        assertEquivalent(boundaryRich, "aba", 10, "overlapping candidate across boundary")
        let exactBlockNeedle = String(repeating: "b", count: block)
        assertEquivalent(
            String(repeating: "b", count: block - 1) + "c" + String(repeating: "b", count: block * 2 + 5),
            exactBlockNeedle, 10, "exact 64 KiB needle")
        let overBlockNeedle = String(repeating: "q", count: block + 17)
        assertEquivalent(
            String(repeating: "p", count: block - 3) + overBlockNeedle + "p" + overBlockNeedle,
            overBlockNeedle, 5, "over-block needle")

        let log = String(repeating: "INFO work done.\n", count: 65_536)
        for text in [log, log + "NEEDLE", "NEEDLE\n" + log] {
            var polls = 0
            let interrupted = WorkspaceLogSearchIndex.search(text: text, query: "needle", limit: 1) {
                polls += 1
                return polls >= 4
            }
            precondition(interrupted.cancelled && interrupted.matches.isEmpty && interrupted.total == 0,
                         "A long scan must observe cancellation even without another match")
        }

        // Large-input allocation bound: sample live malloc usage inside isCancelled so
        // temporary buffers (like a full 32 MiB folded copy) are measured directly.
        let chunk = "INFO ok line 0123456789abcdef\n"
        var large = String(repeating: chunk, count: (32 * 1024 * 1024) / chunk.utf8.count)
        large.append("NEEDLE")
        let beforeCancel = currentMallocBytes()
        var cancelLiveDelta = 0
        let cancelledLarge = WorkspaceLogSearchIndex.search(text: large, query: "needle", limit: 1) {
            cancelLiveDelta = max(cancelLiveDelta, currentMallocBytes() - beforeCancel)
            return true
        }
        precondition(cancelledLarge.cancelled && cancelledLarge.matches.isEmpty)
        precondition(cancelLiveDelta < 4 * 1024 * 1024,
                     "Cancelled 32 MiB search allocated \(cancelLiveDelta) extra bytes")

        let beforeScan = currentMallocBytes()
        var scanLiveDelta = 0
        let scanResult = WorkspaceLogSearchIndex.search(text: large, query: "needle", limit: 1) {
            scanLiveDelta = max(scanLiveDelta, currentMallocBytes() - beforeScan)
            return false
        }
        precondition(!scanResult.cancelled && scanResult.total == 1 && scanResult.matches.count == 1)
        precondition(scanLiveDelta < 4 * 1024 * 1024,
                     "32 MiB search allocated \(scanLiveDelta) extra bytes")
        print("large scan live delta: \(scanLiveDelta) bytes (cancel: \(cancelLiveDelta) bytes)")
    }
}
''')
            subprocess.run(["swiftc", "-O", "-parse-as-library", str(MAC / "zshell/WorkspaceLogSearchIndex.swift"),
                            str(source), "-o", str(binary)], check=True)
            subprocess.run([str(binary)], check=True, timeout=15)


if __name__ == "__main__":
    unittest.main(verbosity=2)
