import Foundation

/// What a sample's file and folder names say about it. Pure: no file access, so it can be tested.
/// Splice packs name files like `SS_AV_120_hook_kassaro_Gbmin.wav` or
/// `CLFHH_one_shot_bass_electric_extra_15_C.wav`, inside folders like `Loops/Drum_Loops`.
struct SampleTags: Equatable, Sendable {
    enum Kind: String, Sendable { case loop, oneShot = "one_shot", unknown }

    var kind: Kind = .unknown
    var bpm: Int?
    var key: MusicalKey?
    var instrument: String?
}

struct MusicalKey: Equatable, Hashable, Sendable {
    enum Mode: String, Sendable { case major, minor }
    /// 0 = C ... 11 = B.
    var pitchClass: Int
    /// nil when the name gives only the note ("C").
    var mode: Mode?

    static let sharpNames = ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"]
    static let flatNames = ["C", "Db", "D", "Eb", "E", "F", "Gb", "G", "Ab", "A", "Bb", "B"]

    var name: String {
        let note = (mode == .minor ? Self.sharpNames : Self.flatNames)[pitchClass]
        switch mode {
        case .major: return "\(note) major"
        case .minor: return "\(note) minor"
        case nil: return note
        }
    }

    /// The major key with the same notes (A minor -> C major); a key without a mode is taken as major.
    var relativeMajorPitchClass: Int {
        mode == .minor ? (pitchClass + 3) % 12 : pitchClass
    }

    /// "C", "Cmaj", "C major", "Am", "A minor", "D#m", "Dbmin", "F#_min" (as one string).
    static func parse(_ text: String) -> MusicalKey? {
        let parts = SampleTags.tokens(of: text)
        guard let first = parts.first else { return nil }
        if parts.count == 1 { return SampleTags.keyToken(first, next: nil).map(\.key) }
        if parts.count == 2, let hit = SampleTags.keyToken(first, next: parts[1]), hit.usedNext { return hit.key }
        return nil
    }
}

extension SampleTags {
    static func parse(path: String) -> SampleTags {
        let url = URL(fileURLWithPath: path)
        let fileTokens = tokens(of: url.deletingPathExtension().lastPathComponent)
        // Folders nearest the file first, up to the pack's own folder (Splice: .../sounds/packs/<Pack>/...).
        // Keys are read from the file name only, so a pack title like "Side B" is not taken as a key.
        var dirs = Array(url.deletingLastPathComponent().pathComponents.reversed())
        if let packs = dirs.firstIndex(of: "packs") { dirs = Array(dirs[..<packs]) }
        let folders = dirs.prefix(5).map { tokens(of: $0) }

        var tags = SampleTags()
        tags.bpm = bpm(in: fileTokens, explicitOnly: false)
            ?? folders.lazy.compactMap { bpm(in: $0, explicitOnly: true) }.first
        tags.key = key(in: fileTokens)
        tags.kind = kind(in: [fileTokens] + folders)
        if tags.kind == .unknown, tags.bpm != nil { tags.kind = .loop }
        tags.instrument = instrument(in: [fileTokens] + folders)
        return tags
    }

    /// Splits a name into words on `_`, spaces, `-`, `.`, brackets, `&` and commas. `#` stays (D#m).
    static func tokens(of name: String) -> [String] {
        name.split(whereSeparator: { "_ -.,()[]&+".contains($0) }).map(String.init)
    }

    // MARK: Tempo

    static let tempoRange = 55...200

    /// "120", "120bpm", "bpm120", "Bpm85", "120BPM"; with `explicitOnly`, only forms that say bpm.
    static func bpm(in tokens: [String], explicitOnly: Bool) -> Int? {
        var plain: Int?
        for (i, token) in tokens.enumerated() {
            let lower = token.lowercased()
            if lower.hasSuffix("bpm"), let n = Int(lower.dropLast(3)), tempoRange.contains(n) { return n }
            if lower.hasPrefix("bpm"), let n = Int(lower.dropFirst(3)), tempoRange.contains(n) { return n }
            if lower.allSatisfy(\.isNumber), let n = Int(lower), tempoRange.contains(n) {
                if i + 1 < tokens.count, tokens[i + 1].lowercased() == "bpm" { return n }
                // Two or three digits only: "01" and "0120" are take numbers.
                if plain == nil, lower.first != "0", (2...3).contains(lower.count) { plain = n }
            }
        }
        return explicitOnly ? nil : plain
    }

    // MARK: Key

    static func keyToken(_ token: String, next: String?) -> (key: MusicalKey, usedNext: Bool)? {
        var chars = Substring(token)
        guard let letter = chars.first, let base = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11][String(letter)]
        else { return nil }
        chars = chars.dropFirst()
        var pc = base
        if chars.first == "#" || chars.first == "♯" { pc += 1; chars = chars.dropFirst() }
        else if chars.first == "b" || chars.first == "♭" {
            // "b" is a flat only when what follows is a mode or nothing: "Bb", "Ebmin", but not "Beta".
            let rest = chars.dropFirst()
            if rest.isEmpty || modeWord(String(rest)) != nil { pc -= 1; chars = rest }
        } else if chars.lowercased().hasPrefix("sharp") { pc += 1; chars = chars.dropFirst(5) }
        else if chars.lowercased().hasPrefix("flat") { pc -= 1; chars = chars.dropFirst(4) }

        let key: (MusicalKey.Mode?) -> MusicalKey = { MusicalKey(pitchClass: (pc + 12) % 12, mode: $0) }
        if chars.isEmpty {
            if let next, let mode = modeWord(next) { return (key(mode), true) }
            return (key(nil), false)
        }
        if let mode = modeWord(String(chars)) { return (key(mode), false) }
        return nil
    }

    /// "m", "min", "minor", "maj", "major", "M" (capital M only after a note, as in "CM").
    static func modeWord(_ word: String) -> MusicalKey.Mode? {
        if word == "M" { return .major }
        switch word.lowercased() {
        case "m", "min", "minor", "mi": return .minor
        case "maj", "major", "ma": return .major
        default: return nil
        }
    }

    /// The last key-like word in the file name: packs put the key near the end, codes like "SS" at the start.
    static func key(in raw: [String]) -> MusicalKey? {
        // "F_sharp_minor" -> "F#", "minor".
        var tokens: [String] = []
        for token in raw {
            if let last = tokens.last, last.count == 1, "CDEFGAB".contains(last) {
                switch token.lowercased() {
                case "sharp": tokens[tokens.count - 1] = last + "#"; continue
                case "flat": tokens[tokens.count - 1] = last + "b"; continue
                default: break
                }
            }
            tokens.append(token)
        }
        var found: MusicalKey?
        for (i, token) in tokens.enumerated() {
            // A single capital letter at the very start is a pack code (e.g. "E_..."), not a key.
            if i == 0, token.count == 1, tokens.count > 1 { continue }
            if let hit = keyToken(token, next: i + 1 < tokens.count ? tokens[i + 1] : nil) { found = hit.key }
        }
        return found
    }

    // MARK: Loop or one-shot

    static func kind(in groups: [[String]]) -> Kind {
        for group in groups {
            let lower = group.map { $0.lowercased() }
            let joined = lower.joined(separator: " ")
            if joined.contains("one shot") || lower.contains(where: { $0.hasPrefix("oneshot") || $0 == "hit" || $0 == "hits" || $0 == "shots" || $0 == "shot" }) {
                return .oneShot
            }
            if lower.contains(where: { $0.hasPrefix("loop") }) { return .loop }
        }
        return .unknown
    }

    // MARK: Instrument

    /// Category names and the words that mean them. Order matters: "drum" is last among drums so a
    /// "kick" inside "Drum_Loops" is still a kick.
    static let instruments: [(name: String, words: [String])] = [
        ("kick", ["kick", "kicks", "kck", "bd"]),
        ("snare", ["snare", "snares", "snr", "rim", "rimshot"]),
        ("clap", ["clap", "claps", "snap", "snaps"]),
        ("hihat", ["hat", "hats", "hihat", "hihats", "hh", "ohh", "chh", "openhat"]),
        ("cymbal", ["cymbal", "cymbals", "crash", "ride", "crashes"]),
        ("tom", ["tom", "toms"]),
        ("percussion", ["perc", "percs", "percussion", "shaker", "shakers", "tambo", "tambourine", "conga",
                        "congas", "bongo", "bongos", "djembe", "maraca", "cowbell", "top", "tops", "clave", "prc"]),
        ("fill", ["fill", "fills"]),
        ("drums", ["drum", "drums", "beat", "beats", "break", "breaks", "groove"]),
        ("bass", ["bass", "808", "808s", "sub", "reese"]),
        ("vocal", ["vocal", "vocals", "vox", "voice", "voices", "hook", "choir", "adlib", "adlibs", "chant"]),
        ("guitar", ["guitar", "guitars", "gtr"]),
        ("keys", ["keys", "piano", "rhodes", "organ", "epiano", "wurli", "ep"]),
        ("strings", ["strings", "string", "violin", "cello", "viola", "orchestral"]),
        ("brass", ["brass", "horn", "horns", "sax", "trumpet", "trombone"]),
        ("pad", ["pad", "pads"]),
        ("pluck", ["pluck", "plucks", "mallet", "mallets", "bell", "bells", "kalimba", "marimba"]),
        ("lead", ["lead", "leads"]),
        ("arp", ["arp", "arps", "arpeggio"]),
        ("chords", ["chord", "chords", "stab", "stabs"]),
        ("synth", ["synth", "synths"]),
        ("fx", ["fx", "sfx", "riser", "risers", "downlifter", "uplifter", "impact", "impacts", "sweep",
                "sweeps", "noise", "whoosh", "reverse", "transition"]),
        ("texture", ["texture", "textures", "ambience", "ambient", "atmos", "atmosphere", "foley", "drone"]),
        ("melodic", ["melody", "melodic", "music", "instrument", "instruments"]),
    ]

    static func instrument(in groups: [[String]]) -> String? {
        for group in groups {
            let lower = Set(group.map { $0.lowercased() })
            if let hit = instruments.first(where: { !lower.isDisjoint(with: $0.words) }) { return hit.name }
        }
        return nil
    }

    /// Unpitched categories: their samples have no key and suit any song key.
    static let unpitched: Set<String> = ["kick", "snare", "clap", "hihat", "cymbal", "tom", "percussion", "fill", "drums", "fx"]
}
