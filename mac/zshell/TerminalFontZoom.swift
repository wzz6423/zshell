import Foundation

struct TerminalFontZoom: Equatable {
    private(set) var adjustment = 0.0

    static let range: ClosedRange<Double> = 8 ... 72

    func size(basedOn baseSize: Double) -> Double {
        min(max(baseSize + adjustment, Self.range.lowerBound), Self.range.upperBound)
    }

    mutating func change(by points: Double, basedOn baseSize: Double) {
        let next = min(max(size(basedOn: baseSize) + points, Self.range.lowerBound), Self.range.upperBound)
        adjustment = next - baseSize
    }

    mutating func reset() {
        adjustment = 0
    }
}
