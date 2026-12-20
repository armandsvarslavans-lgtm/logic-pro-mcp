import AVFoundation
import Foundation

/// One audio file in a sample folder (Splice: ~/Splice/sounds/packs/<Pack>/...).
struct SampleEntry: Equatable, Sendable {
    var path: String
    var pack: String?
    var tags: SampleTags
    /// Length in seconds, read from the file header; nil if the file could not be read.
    var seconds: Double?

    var name: String { (path as NSString).lastPathComponent }

    /// Length in 4/4 bars at the loop's own tempo, e.g. 4.0 for a 4-bar loop.
    var bars: Double? {
        guard let seconds, let bpm = tags.bpm else { return nil }
        return seconds * Double(bpm) / 240
    }

    /// The pack name: the folder under "packs", else the parent folder.
    static func pack(of path: String) -> String? {
        let parts = URL(fileURLWithPath: path).pathComponents
        if let i = parts.firstIndex(of: "packs"), i + 2 < parts.count { return parts[i + 1] }
        return parts.count > 1 ? parts[parts.count - 2] : nil
    }
}

/// What to look for. Pure, so the matching can be tested without files.
struct SampleQuery: Sendable {
    enum KeyMatch: String, Sendable { case exact, relative }

    /// Every word must appear in the path (pack, folders or file name), case ignored.
    var words: [String] = []
    var kind: SampleTags.Kind?
    var instrument: String?
    /// The project's tempo: loops must be within `tolerance` of it, or of half/double it with `halfDouble`.
    var bpm: Int?
    var tolerance = 2
    var halfDouble = true
    var key: MusicalKey?
    var keyMatch: KeyMatch = .relative
    /// Keep samples with no key when a key is asked for. Unpitched ones (drums, fx) are always kept.
    var includeUnkeyed = false

    /// How the loop's tempo relates to `bpm`: 1 same, 2 = the loop is at half tempo (plays as half-time),
    /// 0.5 = double. nil when it does not fit.
    func tempoRatio(of sampleBPM: Int) -> Double? {
        guard let bpm else { return 1 }
        var ratios: [Double] = [1]
        if halfDouble { ratios += [2, 0.5] }
        return ratios.first { abs(Double(sampleBPM) * $0 - Double(bpm)) <= Double(tolerance) }
    }

    func keyFits(_ sample: SampleEntry) -> Bool {
        guard let key else { return true }
        guard let sampleKey = sample.tags.key else {
            return includeUnkeyed || SampleTags.unpitched.contains(sample.tags.instrument ?? "")
        }
        switch keyMatch {
        case .exact:
            return sampleKey.pitchClass == key.pitchClass && (sampleKey.mode == nil || key.mode == nil || sampleKey.mode == key.mode)
        case .relative:
            if sampleKey.mode != nil, key.mode != nil {
                return sampleKey.relativeMajorPitchClass == key.relativeMajorPitchClass
            }
            // A bare note ("C") may be major or minor: each tonic must be one the other key allows.
            return Self.tonics(of: sampleKey).contains(key.pitchClass) && Self.tonics(of: key).contains(sampleKey.pitchClass)
        }
    }

    /// The tonics that share this key's notes: itself and its relative major or minor (both when unknown).
    static func tonics(of key: MusicalKey) -> Set<Int> {
        switch key.mode {
        case .major: return [key.pitchClass, (key.pitchClass + 9) % 12]
        case .minor: return [key.pitchClass, (key.pitchClass + 3) % 12]
        case nil: return [key.pitchClass, (key.pitchClass + 9) % 12, (key.pitchClass + 3) % 12]
        }
    }

    func matches(_ sample: SampleEntry) -> Bool {
        if let kind, sample.tags.kind != kind { return false }
        if let instrument, sample.tags.instrument != instrument { return false }
        if !words.isEmpty {
            let path = sample.path.lowercased()
            for word in words where !path.contains(word.lowercased()) { return false }
        }
        if bpm != nil, sample.tags.kind != .oneShot {
            guard let sampleBPM = sample.tags.bpm, tempoRatio(of: sampleBPM) != nil else { return false }
        }
        return keyFits(sample)
    }

    /// Lower is better: exact tempo, exact key, whole-bar loops first.
    func rank(_ sample: SampleEntry) -> Double {
        var score = 0.0
        if let bpm, let sampleBPM = sample.tags.bpm, let ratio = tempoRatio(of: sampleBPM) {
            score += abs(Double(sampleBPM) * ratio - Double(bpm)) + (ratio == 1 ? 0 : 1)
        }
        if let key, let sampleKey = sample.tags.key {
            score += sampleKey.pitchClass == key.pitchClass && sampleKey.mode == key.mode ? 0 : 1
        }
        if sample.tags.kind == .loop {
            if let bars = sample.bars { score += abs(bars - bars.rounded()) * 4 } else { score += 2 }
        }
        return score
    }

    func search(_ samples: [SampleEntry], limit: Int) -> [SampleEntry] {
        let ranked: [(sample: SampleEntry, score: Double)] = samples.filter(matches).map { ($0, rank($0)) }
        let sorted = ranked.sorted { a, b in
            a.score != b.score ? a.score < b.score : a.sample.path < b.sample.path
        }
        return sorted.prefix(limit).map { $0.sample }
    }
}

/// Indexes a sample folder once and keeps it in memory.
actor SampleLibrary {
    static let shared = SampleLibrary()
    static let audioExtensions: Set<String> = ["wav", "aif", "aiff", "mp3", "m4a", "flac", "caf"]
    static var defaultFolder: String { NSHomeDirectory() + "/Splice/sounds" }

    private var indexes: [String: [SampleEntry]] = [:]

    func entries(folder: String, refresh: Bool = false) -> [SampleEntry] {
        if !refresh, let cached = indexes[folder] { return cached }
        let built = Self.scan(folder: folder)
        indexes[folder] = built
        return built
    }

    static func scan(folder: String) -> [SampleEntry] {
        let root = URL(fileURLWithPath: folder)
        guard let walker = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]
        ) else { return [] }
        var found: [SampleEntry] = []
        for case let url as URL in walker where audioExtensions.contains(url.pathExtension.lowercased()) {
            let path = url.path
            found.append(SampleEntry(path: path, pack: SampleEntry.pack(of: path),
                                     tags: SampleTags.parse(path: path), seconds: duration(of: url)))
        }
        return found.sorted { $0.path < $1.path }
    }

    static func duration(of url: URL) -> Double? {
        guard let file = try? AVAudioFile(forReading: url) else { return nil }
        let rate = file.fileFormat.sampleRate
        return rate > 0 ? Double(file.length) / rate : nil
    }
}
