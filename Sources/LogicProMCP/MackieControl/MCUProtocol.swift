import Foundation

/// The Mackie Control Universal protocol as Logic Pro speaks it to a "Mackie Control" surface.
/// Everything here is pure (bytes in, bytes or values out) so it can be unit tested without CoreMIDI.
///
/// Direction names follow the protocol: the "device" is this server pretending to be a surface,
/// the "host" is Logic Pro.
enum MCU {
    static let stripCount = 8
    static let lcdWidth = 56
    /// Model byte of a Mackie Control main unit. Logic also knows 0x10 (Logic Control).
    static let mackieControl: UInt8 = 0x14
    static let models: Set<UInt8> = [0x10, 0x14]
    static let serial: [UInt8] = Array("LPMCP01".utf8)

    // MARK: Buttons (note numbers, the same for presses and LEDs)

    enum StripButton: String, CaseIterable, Sendable {
        case rec, solo, mute, select, vpot

        var base: UInt8 {
            switch self {
            case .rec: 0x00
            case .solo: 0x08
            case .mute: 0x10
            case .select: 0x18
            case .vpot: 0x20
            }
        }

        func note(strip: Int) -> UInt8 { base + UInt8(clamping: strip) }
    }

    static let faderTouchBase: UInt8 = 0x68

    /// Buttons outside the eight strips, by the names the tool accepts.
    static let buttons: [String: UInt8] = [
        "track": 0x28, "send": 0x29, "pan": 0x2A, "plugin": 0x2B, "eq": 0x2C, "instrument": 0x2D,
        "bank_left": 0x2E, "bank_right": 0x2F, "channel_left": 0x30, "channel_right": 0x31,
        "flip": 0x32, "global": 0x33, "name_value": 0x34, "smpte_beats": 0x35,
        "f1": 0x36, "f2": 0x37, "f3": 0x38, "f4": 0x39, "f5": 0x3A, "f6": 0x3B, "f7": 0x3C, "f8": 0x3D,
        "midi_tracks": 0x3E, "inputs": 0x3F, "audio_tracks": 0x40, "audio_instruments": 0x41,
        "aux": 0x42, "busses": 0x43, "outputs": 0x44, "user": 0x45,
        "shift": 0x46, "option": 0x47, "control": 0x48, "command": 0x49,
        "read": 0x4A, "write": 0x4B, "trim": 0x4C, "touch": 0x4D, "latch": 0x4E, "group": 0x4F,
        "save": 0x50, "undo": 0x51, "cancel": 0x52, "enter": 0x53,
        "marker": 0x54, "nudge": 0x55, "cycle": 0x56, "drop": 0x57, "replace": 0x58, "click": 0x59,
        "solo_mode": 0x5A, "rewind": 0x5B, "fast_forward": 0x5C, "stop": 0x5D, "play": 0x5E, "record": 0x5F,
        "up": 0x60, "down": 0x61, "left": 0x62, "right": 0x63, "zoom": 0x64, "scrub": 0x65,
        "user_a": 0x66, "user_b": 0x67,
    ]

    static let buttonNames: [UInt8: String] = Dictionary(uniqueKeysWithValues: buttons.map { ($1, $0) })

    /// A readable name for any note the surface uses.
    static func name(ofNote note: UInt8) -> String {
        if let name = buttonNames[note] { return name }
        for kind in StripButton.allCases where (kind.base..<kind.base + 8).contains(note) {
            return "\(kind.rawValue)_\(Int(note - kind.base) + 1)"
        }
        if (faderTouchBase...faderTouchBase + 8).contains(note) {
            return "touch_\(Int(note - faderTouchBase) + 1)"
        }
        return String(format: "note_%02X", note)
    }

    // MARK: Device -> host messages

    static func press(_ note: UInt8) -> [UInt8] { [0x90, note & 0x7F, 0x7F] }
    static func release(_ note: UInt8) -> [UInt8] { [0x90, note & 0x7F, 0x00] }

    /// A V-Pot turn: positive ticks clockwise. Logic reads up to 63 ticks per message.
    static func vpot(strip: Int, ticks: Int) -> [UInt8] {
        let count = UInt8(min(abs(ticks), 63))
        return [0xB0, 0x10 + UInt8(clamping: strip) & 0x07, ticks < 0 ? 0x40 | count : count]
    }

    /// Fader position for strip 0-7, or 8 for the master fader. `value` 0...1 of the fader's travel.
    static func fader(strip: Int, value: Double) -> [UInt8] {
        let position = UInt16((min(max(value, 0), 1) * 16383).rounded())
        return [0xE0 | UInt8(clamping: strip) & 0x0F, UInt8(position & 0x7F), UInt8(position >> 7)]
    }

    /// The strip to select on the way to `strip`: the nearest one that is not selected yet, so that Logic
    /// sees two changes of selection. nil when every other strip is selected.
    static func selectionDetour(to strip: Int, selected: Set<Int>) -> Int? {
        (0..<stripCount).filter { $0 != strip && !selected.contains($0) }
            .min { (abs($0 - strip), $0) < (abs($1 - strip), $1) }
    }

    static func sysEx(model: UInt8, _ body: [UInt8]) -> [UInt8] {
        [0xF0, 0x00, 0x00, 0x66, model] + body + [0xF7]
    }

    /// "I am here": the answer to Logic's device query, also sent unasked at start.
    static func hostConnectionQuery(model: UInt8) -> [UInt8] {
        sysEx(model: model, [0x01] + serial + [0x01, 0x02, 0x03, 0x04])
    }

    static func connectionConfirmation(model: UInt8) -> [UInt8] {
        sysEx(model: model, [0x03] + serial)
    }

    static func versionReply(model: UInt8) -> [UInt8] {
        sysEx(model: model, [0x14] + Array("V1.02".utf8))
    }

    // MARK: Host -> device decoding

    /// Text of one 7-segment digit: low 6 bits are the character, bit 6 its dot.
    static func digit(_ value: UInt8) -> String {
        let code = value & 0x3F
        let scalar = code < 0x20 ? code + 0x40 : code
        let character = Character(UnicodeScalar(scalar))
        return value & 0x40 != 0 ? "\(character)." : String(character)
    }

    struct Ring: Equatable, Sendable {
        let position: Int   // 0 = dark, 1...11
        let mode: Int       // 0 dot, 1 boost/cut, 2 wrap, 3 spread
        let center: Bool
    }

    static func ring(_ value: UInt8) -> Ring {
        Ring(position: Int(value & 0x0F), mode: Int(value >> 4) & 0x03, center: value & 0x40 != 0)
    }

    /// The number a strip's display cell shows: "-64", " +12 ", "0,0dB", "1.20k", "C".
    static func number(in cell: String) -> Double? {
        let text = cell.trimmingCharacters(in: .whitespaces)
        if ["c", "<c>", "center", "centre"].contains(text.lowercased()) { return 0 }
        guard let match = text.range(of: #"[-+]?\d+(?:[.,]\d+)?\s*[kK]?"#, options: .regularExpression) else {
            return nil
        }
        var token = text[match].trimmingCharacters(in: .whitespaces)
        var scale = 1.0
        if token.last == "k" || token.last == "K" {
            scale = 1000
            token.removeLast()
        }
        guard let value = Double(token.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")) else {
            return nil
        }
        return value * scale
    }

    /// A name reduced to letters and digits, without a channel-format suffix: "Compressor (m/s)" -> "compressor".
    static func plainName(_ text: String) -> String {
        let head = text.split(separator: "(", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? text
        return head.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Does a name Logic shows mean the one asked for? Logic may cut long names short.
    static func sameName(_ shown: String, _ wanted: String) -> Bool {
        let a = plainName(shown)
        let b = plainName(wanted)
        guard !a.isEmpty, !b.isEmpty else { return false }
        return a == b || (a.count >= 5 && b.hasPrefix(a))
    }

    /// The text that changed between two versions of a display row, with the words around it:
    /// Logic writes a browsed plug-in's name across several cells, starting at the turned strip.
    static func changedText(from old: String, to new: String) -> String? {
        let a = Array(old)
        let b = Array(new)
        guard a.count == b.count, let first = b.indices.first(where: { a[$0] != b[$0] }) else { return nil }
        var start = first
        while start > 0, !(b[start - 1] == " " && (start == 1 || b[start - 2] == " ")) { start -= 1 }
        var end = first
        while end < b.count, !(b[end] == " " && (end + 1 == b.count || b[end + 1] == " ")) { end += 1 }
        return String(b[start..<end]).trimmingCharacters(in: .whitespaces)
    }

    /// A plug-in name as Logic's list shows it while a slot's V-Pot is turned.
    struct BrowsedPlugin: Equatable, Sendable {
        /// Without the channel format: "Compressor", "RCompressor (s)"; "--" is the empty start of the list.
        var name: String
        /// "s/s", "m/s"...; nil when the row ended before it, so the name may be cut short too.
        var format: String?

        var label: String { format.map { "\(name) (\($0))" } ?? name }

        /// Is this the plug-in asked for? A cut-off name matches by its start; a whole name must be whole,
        /// or "Ozone 11" would do for "Ozone 11 Exciter". Waves lists mono and stereo versions apart
        /// ("(m)", "(s)"): unless the name asked for says which, a mono one is no match on a stereo slot.
        func matches(_ wanted: String) -> Bool {
            let asked = BrowsedPlugin.parse(wanted).name
            func letters(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
            guard !letters(name).isEmpty, !letters(asked).isEmpty else { return false }
            if letters(name) == letters(asked) { return true }
            if format == nil { return letters(name).count >= 5 && letters(asked).hasPrefix(letters(name)) }
            if asked.contains("(") { return false }
            if name.hasSuffix("(m)"), format?.hasPrefix("s") == true { return false }
            return MCU.plainName(name) == MCU.plainName(asked)
        }

        /// Cut at the channel format: what follows belongs to the next slots' cells.
        static func parse(_ text: String) -> BrowsedPlugin {
            guard let range = text.range(of: #"\([a-z0-9.]+/[a-z0-9.]+\)"#, options: .regularExpression) else {
                return BrowsedPlugin(name: text.trimmingCharacters(in: .whitespaces), format: nil)
            }
            return BrowsedPlugin(name: text[..<range.lowerBound].trimmingCharacters(in: .whitespaces),
                                 format: String(text[range].dropFirst().dropLast()))
        }
    }

    /// What slot `strip` shows after a turn of its V-Pot. Logic writes the name from that strip's cell on, so
    /// the text starts there: the cells to its left hold the other slots' plug-ins ("Cha EQ Compressor (s/s)").
    static func browsedPlugin(from old: String, to new: String, strip: Int) -> BrowsedPlugin? {
        let a = Array(old), b = Array(new), start = strip * 7
        guard a.count == b.count, let first = b.indices.first(where: { a[$0] != b[$0] }) else { return nil }
        guard first >= start else { return changedText(from: old, to: new).map(BrowsedPlugin.parse) }
        var text = String(b[start...])
        if let gap = text.range(of: "  ") { text = String(text[..<gap.lowerBound]) }
        return BrowsedPlugin.parse(text)
    }

    /// "Page 2/6", which Logic writes over the parameter names for a moment after a page change.
    static func page(in row: String) -> (page: Int, pages: Int)? {
        guard let range = row.range(of: #"Page \d+/\d+"#, options: .regularExpression) else { return nil }
        let numbers = row[range].dropFirst(5).split(separator: "/").compactMap { Int($0) }
        return numbers.count == 2 ? (numbers[0], numbers[1]) : nil
    }

    /// Is a passing message ("Page 2/6", "Insert 1 "Channel EQ (s/s)"") standing over the names?
    static func hasNotice(_ row: String) -> Bool {
        row.range(of: #"Page \d+/\d+|Insert \d+ ""#, options: .regularExpression) != nil
    }

    /// Could `shown` be Logic's short form of the track name `name`? Logic squeezes names into
    /// a 7-character cell by dropping spaces and letters, so the shown characters must appear in
    /// the name in the same order, starting with its first character.
    static func abbreviates(_ shown: String, _ name: String) -> Bool {
        let short = Array(shown.lowercased().filter { !$0.isWhitespace })
        let long = Array(name.lowercased().filter { !$0.isWhitespace })
        guard let first = short.first, first == long.first else { return false }
        var matched = 0
        for character in long where matched < short.count && character == short[matched] {
            matched += 1
        }
        return matched == short.count
    }

    enum NameMatch: Equatable, Sendable {
        case found(Int)
        case ambiguous([String])
        case none
    }

    /// Which of the parameter names a plug-in page shows is the one asked for. Logic shortens
    /// names to fit the surface, and each plug-in may shorten them its own way ("Thrs" for
    /// Threshold, "CirTyp" for Circuit Type), so no table of short forms is kept. Tried in order,
    /// stopping at the first rule that matches anything:
    /// the same name; the shown name cut short (at least five letters); the shown name built from
    /// the wanted one's letters in order, starting with its first letter. When a rule matches
    /// more than one name, the answer is `ambiguous` with those names, rather than a guess.
    static func matchName(_ wanted: String, among shown: [String]) -> NameMatch {
        let target = plainName(wanted)
        guard !target.isEmpty else { return .none }
        let rules: [(String) -> Bool] = [
            { plainName($0) == target },
            { sameName($0, wanted) },
            { plainName($0).count >= 2 && abbreviates(plainName($0), target) },
        ]
        for rule in rules {
            let hits = shown.indices.filter { rule(shown[$0]) }
            if hits.count == 1 { return .found(hits[0]) }
            if hits.count > 1 { return .ambiguous(hits.map { shown[$0] }) }
        }
        return .none
    }

    /// Which track the first strip shows, worked out from the names on the top display row.
    /// Nil when no single offset fits every strip.
    /// `allowing` cells may show something else: while a V-Pot is turned, Logic briefly writes the
    /// parameter's name ("Pan") over that strip's track name.
    static func bankOffset(stripNames: [String], trackNames: [String], allowing misses: Int = 0) -> Int? {
        let shown = stripNames.map { $0.trimmingCharacters(in: .whitespaces) }
        guard !trackNames.isEmpty else { return nil }
        let fits = (0..<trackNames.count).filter { offset in
            var matched = 0
            var missed = 0
            for (strip, text) in shown.enumerated() {
                let index = offset + strip
                if index >= trackNames.count {
                    continue  // past the last track Logic shows other strips: Stereo Out, Master, buses
                } else if text.isEmpty {
                    missed += 1
                } else if abbreviates(text, trackNames[index]) {
                    matched += 1
                } else {
                    missed += 1
                }
            }
            return matched >= 1 && missed <= misses && matched > misses
        }
        return fits.count == 1 ? fits[0] : nil
    }
}

/// Splits a MIDI byte stream into whole messages, keeping SysEx that CoreMIDI delivers in pieces.
struct MIDIByteParser: Sendable {
    private var sysex: [UInt8]?
    private var running: UInt8?
    private var pending: [UInt8] = []

    mutating func feed(_ bytes: [UInt8]) -> [[UInt8]] {
        var messages: [[UInt8]] = []
        for byte in bytes {
            if byte >= 0xF8 { continue }  // clock and other real-time bytes
            if byte == 0xF0 {
                sysex = [byte]
                running = nil
                pending = []
                continue
            }
            if var open = sysex {
                if byte == 0xF7 {
                    open.append(byte)
                    messages.append(open)
                    sysex = nil
                    continue
                }
                if byte < 0x80 {
                    open.append(byte)
                    sysex = open
                    continue
                }
                sysex = nil  // a status byte ends an unterminated SysEx
            }
            if byte >= 0x80 {
                if byte >= 0xF0 {
                    running = nil
                    pending = []
                } else {
                    running = byte
                    pending = [byte]
                }
                continue
            }
            guard let status = running else { continue }
            if pending.isEmpty { pending = [status] }
            pending.append(byte)
            let length = (status & 0xF0 == 0xC0 || status & 0xF0 == 0xD0) ? 2 : 3
            if pending.count == length {
                messages.append(pending)
                pending = []
            }
        }
        return messages
    }
}

/// What Logic has told the surface so far: the display, the LEDs, fader positions and V-Pot rings.
struct MCUSurfaceState: Sendable {
    var model: UInt8 = MCU.mackieControl
    var connected = false
    var lcd = [UInt8](repeating: 0x20, count: MCU.lcdWidth * 2)
    var leds: [UInt8: UInt8] = [:]
    /// When each LED was last switched on. Logic blinks some LEDs (an armed track's REC) by
    /// switching them on and off itself, so a light seen on recently still counts as lit.
    var lastOn: [UInt8: ContinuousClock.Instant] = [:]
    var lastOff: [UInt8: ContinuousClock.Instant] = [:]
    /// LEDs seen switching on again shortly after going off, i.e. blinking.
    var blinking: [UInt8: ContinuousClock.Instant] = [:]
    static let blinkHold: Duration = .milliseconds(1200)
    var faders = [UInt16](repeating: 0, count: 9)
    var rings = [UInt8](repeating: 0, count: MCU.stripCount)
    /// Index 0 is CC 0x40, the rightmost timecode digit; 10 and 11 are the assignment display.
    var digits = [UInt8](repeating: 0x20, count: 12)
    /// When a position digit last changed: Logic writes them one by one.
    var digitsAt: ContinuousClock.Instant = .now
    /// Bumped on every display write, so a caller can wait for Logic to answer.
    var lcdRevision = 0
    var faderRevision = 0
    var revision = 0

    /// Apply one message from Logic. Returns a reply when the protocol asks for one.
    mutating func apply(_ message: [UInt8]) -> [UInt8]? {
        guard let status = message.first else { return nil }
        defer { revision &+= 1 }
        switch status & 0xF0 {
        case 0x90 where message.count == 3:
            setLED(message[1], message[2])
        case 0x80 where message.count == 3:
            setLED(message[1], 0)
        case 0xE0 where message.count == 3:
            let strip = Int(status & 0x0F)
            if faders.indices.contains(strip) {
                faders[strip] = UInt16(message[1]) | UInt16(message[2]) << 7
                faderRevision &+= 1
            }
        case 0xB0 where message.count == 3:
            let controller = message[1]
            if (0x30...0x37).contains(controller) {
                rings[Int(controller - 0x30)] = message[2]
            } else if (0x40...0x4B).contains(controller) {
                digits[Int(controller - 0x40)] = message[2]
                digitsAt = .now
            }
        case 0xF0:
            return applySysEx(message)
        default:
            break
        }
        return nil
    }

    private mutating func applySysEx(_ message: [UInt8]) -> [UInt8]? {
        guard message.count >= 7, message[1] == 0, message[2] == 0, message[3] == 0x66,
              MCU.models.contains(message[4]) else { return nil }
        let model = message[4]
        let body = Array(message[6..<(message.count - 1)])
        switch message[5] {
        case 0x00:  // device query
            self.model = model
            return MCU.hostConnectionQuery(model: model)
        case 0x02:  // host connection reply
            self.model = model
            connected = true
            return MCU.connectionConfirmation(model: model)
        case 0x0F:  // go offline
            connected = false
        case 0x12:  // display text
            guard let offset = body.first.map(Int.init) else { break }
            for (step, character) in body.dropFirst().enumerated() where offset + step < lcd.count {
                lcd[offset + step] = character
            }
            connected = true
            lcdRevision &+= 1
        case 0x13:  // version request
            return MCU.versionReply(model: model)
        default:
            break
        }
        return nil
    }

    // MARK: Reading

    /// One strip's 7-character cell: row 0 is the top line (names), row 1 the bottom (values).
    func cell(row: Int, strip: Int) -> String {
        let start = row * MCU.lcdWidth + strip * 7
        guard start >= 0, start + 7 <= lcd.count else { return "" }
        return Self.text(lcd[start..<start + 7]).trimmingCharacters(in: .whitespaces)
    }

    /// Text that starts at `strip` and may run on into the next `cells - 1` cells, up to a gap of two spaces.
    func span(row: Int, from strip: Int, cells: Int) -> String {
        let rowStart = row * MCU.lcdWidth
        let start = rowStart + strip * 7
        let end = min(rowStart + MCU.lcdWidth, start + max(cells, 1) * 7)
        guard start >= rowStart, start < end, end <= lcd.count else { return "" }
        let raw = Self.text(lcd[start..<end]).drop { $0 == " " }
        let cut = raw.range(of: "  ").map { raw[..<$0.lowerBound] } ?? raw[...]
        return cut.trimmingCharacters(in: .whitespaces)
    }

    func row(_ row: Int) -> String {
        let start = row * MCU.lcdWidth
        return Self.text(lcd[start..<start + MCU.lcdWidth])
    }

    private mutating func setLED(_ note: UInt8, _ velocity: UInt8, at now: ContinuousClock.Instant = .now) {
        if velocity > 0 {
            // On again soon after going off: Logic is blinking it (an armed track's REC light).
            if let off = lastOff[note], now - off < Self.blinkHold { blinking[note] = now }
            lastOn[note] = now
        } else if (leds[note] ?? 0) > 0 {
            lastOff[note] = now
        }
        leds[note] = velocity
    }

    /// On, or blinking: a blinking light is off half the time, which still means "on".
    func isLit(_ note: UInt8, now: ContinuousClock.Instant = .now) -> Bool {
        if (leds[note] ?? 0) > 0 { return true }
        guard let blink = blinking[note], let off = lastOff[note] else { return false }
        return now - blink < Self.blinkHold && now - off < Self.blinkHold
    }

    var litButtons: [String] {
        let now = ContinuousClock.now
        return leds.keys.filter { isLit($0, now: now) }.sorted().map(MCU.name(ofNote:))
    }

    var timecode: String { digits[0...9].reversed().map(MCU.digit).joined() }
    var assignment: String { MCU.digit(digits[11]) + MCU.digit(digits[10]) }

    /// Fader position 0...1 of its travel.
    func fader(_ strip: Int) -> Double {
        faders.indices.contains(strip) ? Double(faders[strip]) / 16383 : 0
    }

    private static func text(_ bytes: ArraySlice<UInt8>) -> String {
        String(bytes.map { (0x20...0x7E).contains($0) ? Character(UnicodeScalar($0)) : " " })
    }
}
