import Foundation

/// A place in the song as Logic counts it: bar, beat, division (sixteenth) and tick, all from 1.
struct SongPosition: Codable, Equatable, Comparable, Hashable, Sendable {
    var bar: Int
    var beat = 1
    var division = 1
    var tick = 1

    private var parts: [Int] { [bar, beat, division, tick] }

    static func < (a: SongPosition, b: SongPosition) -> Bool { a.parts.lexicographicallyPrecedes(b.parts) }

    /// "105", "105.3" or "105.3.1.120", as typed in Logic's Go To Position.
    init?(_ text: String) {
        let pieces = text.trimmingCharacters(in: .whitespaces).split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard (1...4).contains(pieces.count), !pieces.contains(nil) else { return nil }
        let n = pieces.compactMap { $0 } + [1, 1, 1]
        guard (1...9_999).contains(n[0]), (1...99).contains(n[1]), (1...99).contains(n[2]), (1...9_999).contains(n[3]) else { return nil }
        self.init(bar: n[0], beat: n[1], division: n[2], tick: n[3])
    }

    init(bar: Int, beat: Int = 1, division: Int = 1, tick: Int = 1) {
        self.bar = bar
        self.beat = beat
        self.division = division
        self.tick = tick
    }

    /// Logic's spoken form: "66 bars 2 beats 4 divisions 151 ticks"; parts that are 1 are left out.
    init?(spoken text: String) {
        func part(_ unit: String) -> Int? {
            guard let range = text.range(of: #"\d+ "# + unit + #"s?\b"#, options: .regularExpression) else { return nil }
            return Int(text[range].prefix(while: \.isNumber))
        }
        guard let bar = part("bar") else { return nil }
        self.init(bar: bar, beat: part("beat") ?? 1, division: part("division") ?? 1, tick: part("tick") ?? 1)
    }

    /// Short form: "105", "105.3", "47.1.3.236".
    var text: String {
        var p = parts
        while p.count > 1, p.last == 1 { p.removeLast() }
        return p.map(String.init).joined(separator: ".")
    }

    var full: String { parts.map(String.init).joined(separator: ".") }
}

/// The regions in Logic's Tracks area. Logic 13 says where each one is in its Accessibility help text:
/// "Region starts at 47 bars and ends at 51 bars , Audio region. …", exact to the tick at any zoom.
struct RegionMap: Codable, Equatable, Sendable {
    struct Region: Codable, Equatable, Hashable, Sendable {
        var name: String
        var start: SongPosition
        var end: SongPosition
        /// "audio", "midi", "folder" or "other".
        var kind: String
        var selected: Bool
        var muted = false
    }

    struct Track: Codable, Equatable, Sendable {
        /// 0-based row, as in logic://tracks. (Logic's own number also counts tracks inside closed stacks.)
        var index: Int
        var name: String
        /// In the order of Logic's elements, which `Pick.item` counts.
        var regions: [Region]
    }

    /// One region: track row and place in that track's `regions`.
    struct Pick: Codable, Equatable, Hashable, Sendable {
        var track: Int
        var item: Int
    }

    var tracks: [Track]

    static func region(name: String, help: String, selected: Bool) -> Region? {
        guard help.hasPrefix("Region starts at "), let split = help.range(of: " and ends at ") else { return nil }
        let rest = help[split.upperBound...]
        let ending = rest.prefix { $0 != "," }
        guard let start = SongPosition(spoken: String(help[..<split.lowerBound])),
              let end = SongPosition(spoken: String(ending)) else { return nil }
        let kind = ["Audio": "audio", "MIDI": "midi", "Folder": "folder"].first { rest.contains(", \($0.key) region") }?.value ?? "other"
        // Logic's description of a muted region ends in "muted" ("Piano, muted"; "muted" for one without a name).
        let muted = name == "muted" || name.hasSuffix(", muted")
        let plain = name == "muted" ? "" : (muted ? String(name.dropLast(7)) : name)
        return Region(name: plain, start: start, end: end, kind: kind, selected: selected, muted: muted)
    }

    subscript(_ pick: Pick) -> Region? {
        guard let track = tracks.first(where: { $0.index == pick.track }), track.regions.indices.contains(pick.item) else { return nil }
        return track.regions[pick.item]
    }

    var selected: Set<Pick> { picks { $0.selected } }

    func picks(tracks wanted: [Int]? = nil, where test: (Region) -> Bool) -> Set<Pick> {
        var found = Set<Pick>()
        for track in tracks where wanted?.contains(track.index) ?? true {
            for (item, region) in track.regions.enumerated() where test(region) { found.insert(Pick(track: track.index, item: item)) }
        }
        return found
    }

    /// Which regions a command is about.
    struct Target: Equatable, Sendable {
        enum Which: Equatable, Sendable {
            /// The region on each track that this position falls in.
            case at([SongPosition])
            /// Regions that start in this span (the end not included).
            case span(SongPosition, SongPosition)
            case name(String)
            case all
        }
        var tracks: [Int]
        /// Leave out folder regions (the one a closed track stack shows): Logic does not let them be selected here.
        var skipFolders = false
        var which: Which
    }

    func picks(for target: Target) -> Set<Pick> {
        picks(tracks: target.tracks) { region in
            if target.skipFolders, region.kind == "folder" { return false }
            switch target.which {
            case .at(let positions): return positions.contains { region.start <= $0 && $0 < region.end }
            case .span(let from, let to): return from <= region.start && region.start < to
            case .name(let name): return region.name.compare(name, options: .caseInsensitive) == .orderedSame
            case .all: return true
            }
        }
    }

    struct Entry: Hashable, Sendable {
        var track: Int
        var trackName: String
        var name: String
        var start: SongPosition
        var end: SongPosition
        var muted: Bool
    }

    /// Regions that are in one map and not in the other (a region that was muted counts as both). Tracks are told apart by name and by how many of
    /// that name come before, since rows shift when a track is added.
    func changes(to after: RegionMap) -> (removed: [Entry], added: [Entry]) {
        func count(_ map: RegionMap) -> [(key: String, entry: Entry)] {
            var seen: [String: Int] = [:]
            return map.tracks.flatMap { track -> [(String, Entry)] in
                seen[track.name, default: 0] += 1
                let id = "\(track.name)#\(seen[track.name]!)"
                return track.regions.map { r in
                    ("\(id)|\(r.name)|\(r.start.full)|\(r.end.full)|\(r.muted)",
                     Entry(track: track.index, trackName: track.name, name: r.name, start: r.start, end: r.end, muted: r.muted))
                }
            }
        }
        func minus(_ a: [(key: String, entry: Entry)], _ b: [(key: String, entry: Entry)]) -> [Entry] {
            var left = Dictionary(b.map { ($0.key, 1) }, uniquingKeysWith: +)
            return a.compactMap { item in
                if let n = left[item.key], n > 0 { left[item.key] = n - 1; return nil }
                return item.entry
            }
        }
        let a = count(self), b = count(after)
        return (minus(a, b), minus(b, a))
    }
}

/// Names for the region inspector's Quantize menu: "1/16" is "1/16 Note", "1/8T" is "1/8 Triplet (1/12)".
enum QuantizeValue {
    static func item(_ wanted: String, in titles: [String]) -> String? {
        let text = wanted.trimmingCharacters(in: .whitespaces)
        func same(_ a: String, _ b: String) -> Bool { a.compare(b, options: .caseInsensitive) == .orderedSame }
        if let hit = titles.first(where: { same($0, text) }) { return hit }
        if let hit = titles.first(where: { same($0, text + " Note") }) { return hit }
        var base = text
        if base.lowercased().hasSuffix("t"), base.dropLast().last?.isNumber == true { base = String(base.dropLast()) + " Triplet" }
        return titles.first { title in title.range(of: " (").map { same(String(title[..<$0.lowerBound]), base) } ?? false }
    }
}
