import Foundation

@main
struct TerminalFontZoomTests {
    static func main() {
        var zoom = TerminalFontZoom()
        precondition(zoom.size(basedOn: 13) == 13)
        zoom.change(by: 1, basedOn: 13)
        precondition(zoom.size(basedOn: 13) == 14)
        precondition(zoom.size(basedOn: 20) == 21)
        zoom.change(by: -1, basedOn: 20)
        precondition(zoom.size(basedOn: 20) == 20)
        zoom.change(by: 1, basedOn: 13.5)
        precondition(zoom.size(basedOn: 13.5) == 14.5)
        zoom.reset()
        precondition(zoom.size(basedOn: 20) == 20)
        for _ in 0 ..< 100 { zoom.change(by: 1, basedOn: 13) }
        precondition(zoom.size(basedOn: 13) == 72)
        zoom.change(by: -1, basedOn: 13)
        precondition(zoom.size(basedOn: 13) == 71)
        for _ in 0 ..< 100 { zoom.change(by: -1, basedOn: 13) }
        precondition(zoom.size(basedOn: 13) == 8)
        zoom.change(by: 1, basedOn: 13)
        precondition(zoom.size(basedOn: 13) == 9)
        precondition(TerminalFontZoom().size(basedOn: 13) == 13)
        print("PASS: temporary font zoom, current-base reset, fractional points, bounds and new-pane defaults")
    }
}
