import Foundation

nonisolated enum EditorLineLocation {
    static func location(for input: String, in text: String) -> Int? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.utf8.allSatisfy({ (48 ... 57).contains($0) }),
            let line = Int(value), line > 0
        else { return nil }
        let source = text as NSString
        var location = 0
        for _ in 1 ..< line {
            guard let next = nextLineStart(after: location, in: source) else { return nil }
            location = next
        }
        return location
    }

    static func lineNumber(at location: Int, in text: String) -> Int {
        let source = text as NSString
        let target = min(max(0, location), source.length)
        var offset = 0
        var line = 1
        while offset < target, let next = nextLineStart(after: offset, in: source), next <= target {
            offset = next
            line += 1
        }
        return line
    }

    private static func nextLineStart(after offset: Int, in source: NSString) -> Int? {
        guard offset < source.length else { return nil }
        var end = 0
        var contentsEnd = 0
        // STTextView numbers paragraphs, not soft breaks within a paragraph.
        source.getParagraphStart(nil, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: offset, length: 0))
        if contentsEnd < end { return end }

        // A final form feed, NEL or line separator creates a numbered extra fragment in TextKit.
        switch source.character(at: end - 1) {
        case 0x000C, 0x0085, 0x2028: return end
        default: return nil
        }
    }
}
