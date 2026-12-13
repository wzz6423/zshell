import Foundation

@main
struct EditorLineLocationTests {
    static func main() {
        let fixtures: [(String, [Int])] = [
            ("", [0]),
            ("single line", [0]),
            ("alpha\nbeta", [0, 6]),
            ("alpha\r\nbeta\r\n", [0, 7, 13]),
            ("\n\n", [0, 1, 2]),
            ("alpha\rbeta\u{2028}gamma\u{2029}", [0, 6, 17]),
            ("a\u{85}b\nc", [0, 4]),
            ("a\u{c}b\u{2028}c\u{85}", [0, 6]),
            ("a\u{2028}\u{2028}", [0, 3]),
            ("a\u{c}", [0, 2]),
            ("a\u{b}", [0]),
            ("😀中文\ne\u{301} 👩🏽‍💻\nend", [0, 5, 16]),
        ]
        var checks = 0
        for (text, starts) in fixtures {
            for (index, start) in starts.enumerated() {
                precondition(EditorLineLocation.location(for: String(index + 1), in: text) == start, text.debugDescription)
                precondition(EditorLineLocation.lineNumber(at: start, in: text) == index + 1, text.debugDescription)
                checks += 2
            }
            precondition(EditorLineLocation.location(for: String(starts.count + 1), in: text) == nil)
            checks += 1
        }
        for input in ["", " ", "0", "-1", "+1", "1.0", "1:2", "1 2", "１", "١", "999999999999999999999999999999999"] {
            precondition(EditorLineLocation.location(for: input, in: "a\nb\n") == nil)
            checks += 1
        }
        precondition(EditorLineLocation.location(for: " 002\n", in: "a\nb") == 2)
        precondition(EditorLineLocation.lineNumber(at: -10, in: "a\nb") == 1)
        precondition(EditorLineLocation.lineNumber(at: 100, in: "a\nb\n") == 3)
        precondition(EditorLineLocation.lineNumber(at: 2, in: "a\r\nb") == 1)
        precondition(EditorLineLocation.lineNumber(at: 11, in: "alpha\rbeta\u{2028}gamma\u{2029}") == 2)
        checks += 5
        let before = "first\nsecond"
        let edited = "inserted\n" + before
        precondition(EditorLineLocation.location(for: "2", in: before) == 6)
        precondition(EditorLineLocation.location(for: "2", in: edited) == 9)
        checks += 2
        print("PASS: \(checks) editor line checks cover empty and trailing lines, CRLF, Unicode, invalid input and updated text")
    }
}
