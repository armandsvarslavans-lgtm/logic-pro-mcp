import Foundation

/// Logic's volume fader as the surface sees it: position 0...16383 against the dB Logic shows for it.
/// Measured on Logic 13.0.1 by moving the fader and reading the display. 0 dB is 12443, +6 dB (the top) 14845.
enum MCUFaderScale {
    static let points: [(position: Double, db: Double)] = [
        (65, -119), (130, -93.6), (194, -69.9), (260, -67.4), (327, -64.9), (647, -58.0), (982, -55.1), (1310, -51.6),
        (1630, -48.5), (1961, -45.6), (2285, -42.5), (2619, -39.4), (2943, -36.1), (3261, -34.0), (3600, -32.3),
        (3922, -30.4), (4258, -27.9), (4574, -25.6), (4902, -23.4), (5235, -20.5), (5556, -18.9), (5893, -17.5),
        (6208, -16.2), (6546, -14.7), (6868, -13.3), (7199, -11.9), (7518, -10.4), (7834, -9.6), (8178, -9.0),
        (8516, -8.4), (8795, -7.9), (9130, -7.3), (9467, -6.7), (9815, -6.1), (10105, -5.6), (10451, -5.0),
        (10809, -4.1), (11128, -3.3), (11447, -2.5), (11766, -1.7), (12124, -0.8), (12443, 0.0), (12765, 0.8),
        (13088, 1.6), (13411, 2.4), (13734, 3.2), (14057, 4.0), (14380, 4.8), (14729, 5.7), (14845, 6.0),
    ]

    /// Fader travel 0...1 for a level; anything below the lowest measured level is fully down (-inf).
    static func travel(db: Double) -> Double {
        guard db >= points[0].db else { return 0 }
        guard let upper = points.firstIndex(where: { $0.db >= db }) else { return points[points.count - 1].position / 16383 }
        guard upper > 0 else { return points[0].position / 16383 }
        let (a, b) = (points[upper - 1], points[upper])
        return (a.position + (b.position - a.position) * (db - a.db) / (b.db - a.db)) / 16383
    }

    static func db(travel: Double) -> Double {
        let position = travel * 16383
        guard position >= points[0].position else { return -.infinity }
        guard let upper = points.firstIndex(where: { $0.position >= position }) else { return points[points.count - 1].db }
        guard upper > 0 else { return points[0].db }
        let (a, b) = (points[upper - 1], points[upper])
        return a.db + (b.db - a.db) * (position - a.position) / (b.position - a.position)
    }
}

/// Bars and beats as Logic's position display counts them: a division is a sixteenth of 240 ticks.
struct MCUMeter: Equatable, Sendable {
    static let ticksPerSixteenth = 240.0
    let beats: Int
    let unit: Int

    init?(beats: Int, unit: Int) {
        guard (1...99).contains(beats), [1, 2, 4, 8, 16].contains(unit) else { return nil }
        self.beats = beats
        self.unit = unit
    }

    /// "4/4", "6/8"
    init?(_ text: String) {
        let parts = text.split(separator: "/").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 2 else { return nil }
        self.init(beats: parts[0], unit: parts[1])
    }

    var ticksPerBeat: Double { 16 / Double(unit) * Self.ticksPerSixteenth }
    var ticksPerBar: Double { ticksPerBeat * Double(beats) }
    /// Seconds of one bar; Logic's tempo counts quarter notes.
    func barSeconds(tempo: Double) -> Double { ticksPerBar / (4 * Self.ticksPerSixteenth) * 60 / tempo }

    /// The surface's ten position digits ("BBB" bar, "BB" beat, "BB" division, "BBB" tick) as bars:
    /// 1.0 is the start of bar 1, 9.5 the middle of bar 9.
    func bars(timecode: String) -> Double? {
        let digits = Array(timecode.filter { $0 != "." })
        guard digits.count == 10 else { return nil }
        func number(_ range: Range<Int>) -> Double? { Double(String(digits[range]).trimmingCharacters(in: .whitespaces)) }
        guard let bar = number(0..<3), let beat = number(3..<5), let division = number(5..<7), let tick = number(7..<10) else { return nil }
        return bar + ((beat - 1) * ticksPerBeat + (division - 1) * Self.ticksPerSixteenth + tick - 1) / ticksPerBar
    }
}

/// What a fader should do: straight lines between points, the first value before them, the last after.
struct MCUAutomationCurve: Equatable, Sendable {
    struct Point: Equatable, Sendable {
        let bar: Double
        /// Fader travel 0...1.
        let travel: Double
    }

    let points: [Point]

    /// nil without points, or when two points share a position or run backwards.
    init?(_ points: [Point]) {
        guard !points.isEmpty, points.allSatisfy({ $0.bar >= 1 && (0...1).contains($0.travel) }),
              zip(points, points.dropFirst()).allSatisfy({ $0.bar < $1.bar }) else { return nil }
        self.points = points
    }

    var start: Double { points[0].bar }
    var end: Double { points[points.count - 1].bar }

    func travel(at bar: Double) -> Double {
        guard let upper = points.firstIndex(where: { $0.bar >= bar }) else { return points[points.count - 1].travel }
        guard upper > 0 else { return points[0].travel }
        let (a, b) = (points[upper - 1], points[upper])
        return a.travel + (b.travel - a.travel) * (bar - a.bar) / (b.bar - a.bar)
    }

    /// True when the levels read back at `checks()` are all the same although the curve moves, i.e. the
    /// song holds no automation and Logic just shows the fader where it was left.
    func missing(in read: [Double]) -> Bool {
        let wanted = checks().map(travel(at:))
        guard read.count > 1, let low = read.min(), let high = read.max(),
              let least = wanted.min(), let most = wanted.max() else { return false }
        return high - low < 0.005 && most - least > 0.05
    }

    /// Where to read the result back: every point, and whole bars between them, at most `limit` in all.
    func checks(limit: Int = 16) -> [Double] {
        let bars = stride(from: start.rounded(.up), through: end, by: 1).filter { bar in !points.contains { abs($0.bar - bar) < 1e-6 } }
        let room = max(limit - points.count, 0)
        let step = max(1, Int((Double(bars.count) / Double(max(room, 1))).rounded(.up)))
        let some = room == 0 ? [] : stride(from: 0, to: bars.count, by: step).map { bars[$0] }
        return (points.map(\.bar) + some).sorted()
    }

    /// "9:0.31;17:0.76", how the curve travels through the router's string parameters.
    var text: String { points.map { "\($0.bar):\($0.travel)" }.joined(separator: ";") }

    init?(text: String) {
        let parts = text.split(separator: ";").map { $0.split(separator: ":").compactMap { Double($0) } }
        guard parts.allSatisfy({ $0.count == 2 }) else { return nil }
        self.init(parts.map { Point(bar: $0[0], travel: $0[1]) })
    }
}
