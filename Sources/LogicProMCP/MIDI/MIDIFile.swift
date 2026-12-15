import Foundation
import MCP

/// A song as Standard MIDI File data: what `logic_project open_midi` writes and Logic opens.
/// Times are in beats (quarter notes) from the start of bar 1.
struct MIDIFileSong: Equatable {
    var tempo: Double = 120
    var numerator: Int = 4
    var denominator: Int = 4
    var tracks: [MIDIFileTrack] = []
}

struct MIDIFileTrack: Equatable {
    var name: String
    /// 0-15; 9 is the General MIDI drum channel, which Logic opens as a drum kit.
    var channel: Int
    /// General MIDI program 0-127. Logic picks an instrument patch from it
    /// (seen on Logic 13: 0 Studio Grand, 33 Simple Foundation bass).
    var program: Int?
    var notes: [MIDIFileNote]
}

struct MIDIFileNote: Equatable {
    var pitch: Int
    var start: Double
    var length: Double
    var velocity: Int = 100
}

enum MIDIFile {
    static let ticksPerQuarter = 480
    static let drumChannel = 9

    // MARK: Encoding

    /// Format 1: a conductor track with tempo and meter, then one track per part.
    static func encode(_ song: MIDIFileSong) -> Data {
        var bytes: [UInt8] = Array("MThd".utf8) + be32(6) + be16(1)
            + be16(song.tracks.count + 1) + be16(ticksPerQuarter)
        let microsPerQuarter = Int((60_000_000 / song.tempo).rounded())
        bytes += chunk([
            (0, [0xFF, 0x51, 0x03] + Array(be32(microsPerQuarter).suffix(3))),
            (0, [0xFF, 0x58, 0x04, UInt8(song.numerator), UInt8(log2(song.denominator)), 24, 8]),
        ])
        for track in song.tracks {
            bytes += chunk(events(of: track))
        }
        return Data(bytes)
    }

    /// The track's events in file order: note-offs before note-ons at the same tick,
    /// so a note repeated right after itself is not cut short.
    static func events(of track: MIDIFileTrack) -> [(tick: Int, data: [UInt8])] {
        let channel = UInt8(track.channel & 0x0F)
        var head: [(tick: Int, data: [UInt8])] = [(0, [0xFF, 0x03] + vlq(Array(track.name.utf8).count) + Array(track.name.utf8))]
        if let program = track.program {
            head.append((0, [0xC0 | channel, UInt8(program)]))
        }
        var notes: [(tick: Int, order: Int, data: [UInt8])] = []
        for note in track.notes {
            let on = tick(note.start)
            let off = max(on + 1, tick(note.start + note.length))
            notes.append((on, 1, [0x90 | channel, UInt8(note.pitch), UInt8(note.velocity)]))
            notes.append((off, 0, [0x80 | channel, UInt8(note.pitch), 0]))
        }
        notes.sort { ($0.tick, $0.order) < ($1.tick, $1.order) }
        return head + notes.map { ($0.tick, $0.data) }
    }

    static func tick(_ beats: Double) -> Int { Int((beats * Double(ticksPerQuarter)).rounded()) }

    /// Variable-length quantity: 7 bits per byte, high bit set on all but the last.
    static func vlq(_ value: Int) -> [UInt8] {
        var value = max(0, value)
        var out: [UInt8] = [UInt8(value & 0x7F)]
        value >>= 7
        while value > 0 {
            out.insert(UInt8(value & 0x7F) | 0x80, at: 0)
            value >>= 7
        }
        return out
    }

    private static func chunk(_ events: [(tick: Int, data: [UInt8])]) -> [UInt8] {
        var body: [UInt8] = []
        var last = 0
        for event in events {
            body += vlq(event.tick - last) + event.data
            last = event.tick
        }
        body += [0x00, 0xFF, 0x2F, 0x00]
        return Array("MTrk".utf8) + be32(body.count) + body
    }

    private static func be32(_ value: Int) -> [UInt8] { (0..<4).reversed().map { UInt8((value >> ($0 * 8)) & 0xFF) } }
    private static func be16(_ value: Int) -> [UInt8] { [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)] }
    private static func log2(_ value: Int) -> Int { value.trailingZeroBitCount }

    // MARK: Note names

    /// "C3", "F#2", "Bb4" in Logic's naming, where middle C (60) is C3.
    static func pitch(named name: String) -> Int? {
        let letters: [Character: Int] = ["C": 0, "D": 2, "E": 4, "F": 5, "G": 7, "A": 9, "B": 11]
        var rest = Substring(name.trimmingCharacters(in: .whitespaces))
        guard let first = rest.first.map({ Character($0.uppercased()) }), var semitone = letters[first] else { return nil }
        rest = rest.dropFirst()
        while let accidental = rest.first, "#b♯♭".contains(accidental) {
            semitone += (accidental == "#" || accidental == "♯") ? 1 : -1
            rest = rest.dropFirst()
        }
        guard let octave = Int(rest) else { return nil }
        let value = (octave + 2) * 12 + semitone
        return (0...127).contains(value) ? value : nil
    }

    // MARK: Parsing tool params

    static let maxTracks = 64
    static let maxNotes = 50_000

    /// Reads {tempo, time_signature, tracks: [{name, program, drums, channel, notes}]}.
    /// A note is [pitch, start, length, velocity?] or {pitch, start, length, velocity};
    /// pitch is 0-127 or a name such as "C3" (middle C); start and length are in beats.
    static func song(from params: [String: Value]) -> Validation<MIDIFileSong> {
        var song = MIDIFileSong()
        if let tempo = params["tempo"] {
            guard let value = number(tempo), (20...999).contains(value) else {
                return .failure("tempo must be a number of BPM between 20 and 999")
            }
            song.tempo = value
        }
        if let meter = params["time_signature"] {
            let parts = (meter.stringValue ?? "").split(separator: "/").compactMap { Int($0) }
            guard parts.count == 2, (1...32).contains(parts[0]), [1, 2, 4, 8, 16, 32].contains(parts[1]) else {
                return .failure("time_signature must look like \"4/4\" or \"6/8\"")
            }
            song.numerator = parts[0]
            song.denominator = parts[1]
        }
        guard let rawTracks = params["tracks"]?.arrayValue, !rawTracks.isEmpty else {
            return .failure("tracks is required: [{name, program?, drums?, notes: [[pitch, start, length, velocity?], ...]}]")
        }
        guard rawTracks.count <= maxTracks else { return .failure("At most \(maxTracks) tracks") }
        var melodicChannels = (0..<16).filter { $0 != drumChannel }.makeIterator()
        var total = 0
        for (index, raw) in rawTracks.enumerated() {
            guard let fields = raw.objectValue else { return .failure("tracks[\(index)] must be an object") }
            let label = "tracks[\(index)]"
            let name = fields["name"]?.stringValue ?? "Track \(index + 1)"
            guard !name.isEmpty, name.utf8.count <= 64 else { return .failure("\(label).name must be 1-64 bytes") }
            var program: Int?
            if let raw = fields["program"] {
                guard let value = raw.intValue, (0...127).contains(value) else {
                    return .failure("\(label).program must be a General MIDI program 0-127")
                }
                program = value
            }
            let channel: Int
            if let raw = fields["channel"] {
                guard let value = raw.intValue, (1...16).contains(value) else {
                    return .failure("\(label).channel must be 1-16")
                }
                channel = value - 1
            } else if fields["drums"]?.boolValue == true {
                channel = drumChannel
            } else {
                channel = melodicChannels.next() ?? 0
            }
            guard let rawNotes = fields["notes"]?.arrayValue, !rawNotes.isEmpty else {
                return .failure("\(label).notes must list at least one note; Logic makes no track for an empty one")
            }
            total += rawNotes.count
            guard total <= maxNotes else { return .failure("At most \(maxNotes) notes in all") }
            var notes: [MIDIFileNote] = []
            notes.reserveCapacity(rawNotes.count)
            for (noteIndex, rawNote) in rawNotes.enumerated() {
                switch note(from: rawNote) {
                case .success(let note): notes.append(note)
                case .failure(let message): return .failure("\(label).notes[\(noteIndex)]: \(message)")
                }
            }
            song.tracks.append(MIDIFileTrack(name: name, channel: channel, program: program, notes: notes))
        }
        return .success(song)
    }

    static func note(from raw: Value) -> Validation<MIDIFileNote> {
        let pitchValue, startValue, lengthValue, velocityValue: Value?
        if let list = raw.arrayValue {
            guard (3...4).contains(list.count) else { return .failure("use [pitch, start, length, velocity?]") }
            pitchValue = list[0]; startValue = list[1]; lengthValue = list[2]
            // Value takes a nil literal as .null, so spell out "absent".
            velocityValue = list.count == 4 ? list[3] : Optional<Value>.none
        } else if let fields = raw.objectValue {
            pitchValue = fields["pitch"]; startValue = fields["start"]; lengthValue = fields["length"]
            velocityValue = fields["velocity"]
        } else {
            return .failure("use [pitch, start, length, velocity?]")
        }
        guard let pitchValue, let pitch = pitchValue.intValue ?? pitchValue.stringValue.flatMap(pitch(named:)),
              (0...127).contains(pitch) else {
            return .failure("pitch must be 0-127 or a note name such as \"C3\" (middle C)")
        }
        guard let start = startValue.flatMap(number), (0...100_000).contains(start) else {
            return .failure("start must be 0-100000 beats")
        }
        guard let length = lengthValue.flatMap(number), length > 0, length <= 10_000 else {
            return .failure("length must be more than 0 and at most 10000 beats")
        }
        var velocity = 100
        if let velocityValue, !velocityValue.isNull {
            guard let value = velocityValue.intValue, (1...127).contains(value) else {
                return .failure("velocity must be 1-127")
            }
            velocity = value
        }
        return .success(MIDIFileNote(pitch: pitch, start: start, length: length, velocity: velocity))
    }

    private static func number(_ value: Value) -> Double? {
        value.doubleValue ?? value.intValue.map(Double.init)
    }
}
