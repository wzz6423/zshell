import Foundation

nonisolated enum WorkspaceLogSearchIndex {
    struct Match: Sendable {
        let occurrence: Int
        let snippet: String
    }

    struct Result: Sendable {
        let matches: [Match]
        let total: Int
        let cancelled: Bool
    }

    /// Ghostty compares ASCII case-insensitively while leaving UTF-8 bytes
    /// intact. Keeping byte offsets also preserves composed and combining text.
    static func search(
        text: String, query: String, limit: Int, isCancelled: () -> Bool = { false }
    ) -> Result {
        let needle = Data(query.utf8.map(foldASCII))
        guard !needle.isEmpty, limit >= 0 else {
            return Result(matches: [], total: 0, cancelled: false)
        }
        var text = text
        return text.withUTF8 { original in
            // Bound work between cancellation checks even when the buffer has no matches,
            // and keep only one sliding window of folded bytes instead of copying the whole buffer.
            let blockSize = max(64 * 1024, needle.count)
            var window = Data()
            var windowStart = 0
            var windowLength = 0
            var cursor = 0
            var total = 0
            var matches: [Match] = []
            while cursor < original.count {
                if isCancelled() { return Result(matches: [], total: 0, cancelled: true) }
                guard cursor + needle.count <= original.count else { break }
                let windowEnd = windowStart + windowLength
                if cursor + needle.count > windowEnd {
                    if window.isEmpty {
                        window = Data(count: min(original.count, blockSize + needle.count - 1))
                    }
                    let keepStart = cursor - windowStart
                    let keepCount = max(0, windowEnd - cursor)
                    let sourceStart = cursor + keepCount
                    let copyEnd = min(original.count, sourceStart + blockSize)
                    window.withUnsafeMutableBytes { raw in
                        guard let destination = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                        if keepCount > 0, keepStart > 0 {
                            memmove(destination, destination.advanced(by: keepStart), keepCount)
                        }
                        var destinationIndex = keepCount
                        for sourceIndex in sourceStart ..< copyEnd {
                            destination[destinationIndex] = foldASCII(original[sourceIndex])
                            destinationIndex += 1
                        }
                    }
                    windowStart = cursor
                    windowLength = copyEnd - cursor
                }
                let localStart = cursor - windowStart
                guard let localRange = window.range(of: needle, in: localStart ..< windowLength) else {
                    let windowEndAfter = windowStart + windowLength
                    guard windowEndAfter < original.count else { break }
                    // The next match can start in the suffix that needs bytes from the next block.
                    cursor = windowEndAfter - needle.count + 1
                    continue
                }
                let range = (windowStart + localRange.lowerBound) ..< (windowStart + localRange.upperBound)
                if matches.count < limit {
                    matches.append(Match(occurrence: total, snippet: snippet(original, range: range)))
                }
                total += 1
                cursor = range.upperBound
            }
            return Result(matches: matches, total: total, cancelled: false)
        }
    }

    private static func foldASCII(_ byte: UInt8) -> UInt8 {
        (65 ... 90).contains(byte) ? byte + 32 : byte
    }

    private static func snippet(_ bytes: UnsafeBufferPointer<UInt8>, range: Range<Int>) -> String {
        var lower = range.lowerBound
        var upper = range.upperBound
        while lower > 0, range.lowerBound - lower < 100, bytes[lower - 1] != 10 { lower -= 1 }
        while upper < bytes.count, upper - range.upperBound < 100, bytes[upper] != 10 { upper += 1 }
        while lower > 0, lower < bytes.count, bytes[lower] & 0xc0 == 0x80 { lower -= 1 }
        while upper < bytes.count, bytes[upper] & 0xc0 == 0x80 { upper += 1 }
        return String(decoding: bytes[lower ..< upper], as: UTF8.self)
    }
}
