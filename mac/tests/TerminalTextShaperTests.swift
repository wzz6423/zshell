import AppKit
import CoreText

private struct Grid {
    var cells: [ZshellCell]
    var text: [UInt8] = []
    var columns: Int
    var rows: Int
    var exposesText = true
    var cursorColumn: Int = -1

    init(columns: Int, rows: Int = 1) {
        self.columns = columns
        self.rows = rows
        var cell = ZshellCell()
        cell.ch = 97
        cells = Array(repeating: cell, count: columns * rows)
    }

    mutating func setCluster(_ cluster: String, at index: Int) {
        cells[index].ch = cluster.unicodeScalars.first!.value
        cells[index].text_offset = UInt32(text.count)
        cells[index].text_len = UInt16(cluster.utf8.count)
        text += cluster.utf8
    }

    func snapshot<T>(_ body: (ZshellSnapshot) -> T) -> T {
        cells.withUnsafeBufferPointer { cells in
            text.withUnsafeBufferPointer { text in
                var snapshot = ZshellSnapshot()
                snapshot.columns = columns
                snapshot.rows = rows
                snapshot.cells = cells.baseAddress
                snapshot.text = exposesText ? text.baseAddress : nil
                snapshot.text_len = text.count
                snapshot.cursor_line = 0
                snapshot.cursor_column = cursorColumn
                return body(snapshot)
            }
        }
    }
}

private func metrics(size: CGFloat = 13, width: CGFloat = 1, ligatures: Bool = true) -> AlacrittyMetrics {
    AlacrittyMetrics(
        family: "Menlo", fallbackFamily: "", size: size,
        fontThicken: false, fontThickenStrength: 255, lineHeight: 1,
        cellWidth: width, fontFeatures: .init(ligatures: ligatures))
}

private func glyphs(_ grid: Grid, _ shaper: TerminalTextShaper, _ metrics: AlacrittyMetrics) -> [TerminalTextShaper.Glyph] {
    shaper.reset(metrics: metrics, rowCount: grid.rows)
    return grid.snapshot { snapshot in
        (0 ..< grid.rows).flatMap { shaper.glyphs(row: $0, snapshot: snapshot, metrics: metrics) }
    }
}

private func matchesFresh(_ grid: Grid, _ shaper: TerminalTextShaper, _ metrics: AlacrittyMetrics) {
    let actual = glyphs(grid, shaper, metrics)
    let expected = glyphs(grid, TerminalTextShaper(), metrics)
    precondition(actual.count == expected.count, "cached glyph count differs from fresh shaping")
    precondition(
        zip(actual, expected).allSatisfy { actual, expected in
            actual.glyph == expected.glyph && actual.position == expected.position
                && actual.columns == expected.columns && CFEqual(actual.font, expected.font)
        }, "cached glyphs differ from fresh shaping")
}

private func checkCache(_ grid: Grid, _ shaper: TerminalTextShaper, _ metrics: AlacrittyMetrics, hit: Bool, _ label: String) {
    let before = shaper.shapedRunCount
    matchesFresh(grid, shaper, metrics)
    precondition((shaper.shapedRunCount == before) == hit, label)
    print("PASS: \(label)")
}

private func cacheSemantics() {
    let m = metrics()
    let shaper = TerminalTextShaper()
    var grid = Grid(columns: 12, rows: 2)
    grid.setCluster("e\u{301}", at: 1)
    grid.setCluster("👩🏽‍💻", at: 4)
    grid.cells[4].flags = UInt16(ZSHELL_CELL_WIDE)
    grid.cells[5].flags = UInt16(ZSHELL_CELL_WIDE_SPACER)
    checkCache(grid, shaper, m, hit: false, "initial rows are shaped")
    checkCache(grid, shaper, m, hit: true, "unchanged rows reuse glyphs")

    grid.cells[0].fg = 0x123456
    grid.cells[0].bg = 0xabcdef
    grid.cells[0].flags = UInt16(
        ZSHELL_CELL_SELECTED | ZSHELL_CELL_INVERSE | ZSHELL_CELL_DIM | ZSHELL_CELL_UNDERLINE
            | ZSHELL_CELL_STRIKEOUT | ZSHELL_CELL_WRAPPED | ZSHELL_CELL_EXPLICIT_BACKGROUND
            | ZSHELL_CELL_SEMANTIC_PROMPT)
    grid.cursorColumn = 1
    checkCache(grid, shaper, m, hit: true, "colors, selection, decorations and cursor reuse glyphs")

    grid.setCluster("e\u{301}", at: 1)
    grid.setCluster("👩🏽‍💻", at: 4)
    checkCache(grid, shaper, m, hit: true, "equal cluster bytes at new offsets reuse glyphs")
    let accent = Int(grid.cells[1].text_offset) + Int(grid.cells[1].text_len) - 1
    grid.text[accent] = 0x80
    checkCache(grid, shaper, m, hit: false, "changed same-length cluster bytes invalidate glyphs")
    grid.setCluster("e\u{301}\u{302}", at: 1)
    checkCache(grid, shaper, m, hit: false, "changed cluster length invalidates glyphs")
    grid.cells[0].ch = 98
    checkCache(grid, shaper, m, hit: false, "changed scalar invalidates glyphs")

    for flag in [ZSHELL_CELL_BOLD, ZSHELL_CELL_ITALIC, ZSHELL_CELL_HIDDEN, ZSHELL_CELL_WIDE, ZSHELL_CELL_WIDE_SPACER] {
        grid.cells[2].flags ^= UInt16(flag)
        checkCache(grid, shaper, m, hit: false, "shaping flag \(flag) invalidates glyphs")
    }

    grid.cells[1].text_offset = UInt32(grid.text.count + 1)
    checkCache(grid, shaper, m, hit: false, "out-of-range cluster offset falls back to its scalar")
    grid.cells[1].text_offset = UInt32(grid.text.count)
    checkCache(grid, shaper, m, hit: true, "another invalid range reuses the scalar fallback")
    grid.cells[1].text_offset = 0
    grid.cells[1].text_len = UInt16(grid.text.count + 1)
    checkCache(grid, shaper, m, hit: true, "out-of-range cluster length reuses the scalar fallback")
    grid.cells[1].text_len = 0
    checkCache(grid, shaper, m, hit: true, "empty cluster reuses the scalar fallback")
    grid.exposesText = false
    checkCache(grid, shaper, m, hit: false, "missing text buffer invalidates cached emoji bytes")
    checkCache(grid, shaper, m, hit: true, "missing text buffer reuses scalar fallbacks")
    grid.exposesText = true
    checkCache(grid, shaper, m, hit: false, "restored text buffer invalidates scalar fallbacks")

    grid.columns -= 1
    checkCache(grid, shaper, m, hit: false, "changed columns invalidate rows")
    grid.rows = 1
    checkCache(grid, shaper, m, hit: false, "changed row count resets the cache")
    checkCache(grid, shaper, metrics(size: 17), hit: false, "changed font resets the cache")
    checkCache(grid, shaper, metrics(size: 17, width: 1.5), hit: false, "changed cell width resets the cache")
    checkCache(grid, shaper, metrics(size: 17, width: 1.5, ligatures: false), hit: false, "changed features reset the cache")
}

private func benchmark() {
    let m = metrics()
    for clusters in [false, true] {
        var grid = Grid(columns: 240)
        if clusters {
            for column in 0 ..< grid.columns { grid.setCluster("e\u{301}", at: column) }
        }
        let shaper = TerminalTextShaper()
        _ = glyphs(grid, shaper, m)
        let count = shaper.shapedRunCount
        let iterations = 5_000
        var timings: [Double] = []
        var checksum = 0
        grid.snapshot { snapshot in
            for _ in 0 ..< 5 {
                let start = ContinuousClock.now
                for _ in 0 ..< iterations {
                    checksum += shaper.glyphs(row: 0, snapshot: snapshot, metrics: m).count
                }
                let duration = start.duration(to: .now).components
                timings.append(Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15)
            }
        }
        precondition(shaper.shapedRunCount == count && checksum > 0, "benchmark must use cached glyphs")
        timings.sort()
        print(
            "BENCH: \(clusters ? "combining" : "ASCII") 240 columns, \(iterations) cache hits, median \(String(format: "%.3f", timings[2])) ms"
        )
    }
}

@main
private struct TerminalTextShaperTests {
    static func main() {
        cacheSemantics()
        if CommandLine.arguments.contains("--benchmark") { benchmark() }
    }
}
