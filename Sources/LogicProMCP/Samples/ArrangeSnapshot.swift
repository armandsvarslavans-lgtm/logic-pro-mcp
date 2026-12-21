import Foundation

/// What Logic's Tracks area shows, read through Accessibility: each track's lane with its regions
/// (name, left edge and width in screen points) and the playhead's position in the same coordinates.
/// Logic 13: "Tracks contents" > AXLayoutArea "Track 2 “Name”" > AXLayoutItem "<region name>";
/// the ruler's AXValueIndicator "Playhead thumb" is centered on the playhead.
struct ArrangeSnapshot: Codable, Equatable, Sendable {
    struct Region: Codable, Equatable, Sendable {
        var name: String
        var x: Double
        var width: Double
        var end: Double { x + width }
    }

    struct Lane: Codable, Equatable, Sendable {
        /// 0-based, top to bottom.
        var index: Int
        var name: String
        var regions: [Region]
    }

    var tempo: Double?
    /// Center of the playhead thumb, in the same coordinates as the regions.
    var playheadX: Double?
    var lanes: [Lane]

    /// "Track 2 “Hats”" -> (1, "Hats"). A muted track reads "Track 2 “Hats”, mute".
    static func lane(fromDescription text: String) -> (index: Int, name: String)? {
        guard text.hasPrefix("Track ") else { return nil }
        let rest = text.dropFirst(6)
        let digits = rest.prefix(while: \.isNumber)
        guard let number = Int(digits), number > 0 else { return nil }
        var name = rest.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("“"), let close = name.lastIndex(of: "”"), close > name.startIndex {
            name = String(name[name.index(after: name.startIndex)..<close])
        }
        return (number - 1, name)
    }

    /// The first region that was not in `before` (same lane name, region name and position).
    func newRegion(since before: ArrangeSnapshot) -> (lane: Lane, region: Region)? {
        var old: [String: Int] = [:]
        for lane in before.lanes { for r in lane.regions { old[Self.key(lane, r), default: 0] += 1 } }
        for lane in lanes {
            for r in lane.regions {
                let k = Self.key(lane, r)
                if let n = old[k], n > 0 { old[k] = n - 1 } else { return (lane, r) }
            }
        }
        return nil
    }

    private static func key(_ lane: Lane, _ region: Region) -> String {
        "\(lane.name)|\(region.name)|\(Int(region.x.rounded()))|\(Int(region.width.rounded()))"
    }

    func lane(named name: String, near index: Int) -> Lane? {
        lanes.filter { $0.name == name }.min { abs($0.index - index) < abs($1.index - index) }
    }
}

/// Turns screen positions into bars, from two points in one snapshot: a region known to start at
/// `anchorBar` and the playhead parked at another bar.
struct BarScale: Equatable, Sendable {
    var anchorX: Double
    var anchorBar: Double
    var pointsPerBar: Double

    init?(regionX: Double, regionBar: Double, playheadX: Double, playheadBar: Double) {
        guard playheadBar != regionBar else { return nil }
        let ppb = (playheadX - regionX) / (playheadBar - regionBar)
        guard ppb > 0.5 else { return nil }
        anchorX = regionX
        anchorBar = regionBar
        pointsPerBar = ppb
    }

    func bar(at x: Double) -> Double { anchorBar + (x - anchorX) / pointsPerBar }
    func bars(width: Double) -> Double { width / pointsPerBar }

    /// Rounded to a 16th of a bar, which is as fine as a screen read can tell.
    static func tidy(_ value: Double) -> Double { (value * 16).rounded() / 16 }
}
