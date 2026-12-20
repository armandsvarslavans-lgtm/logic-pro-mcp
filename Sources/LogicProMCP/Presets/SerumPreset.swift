import CryptoKit
import Foundation

/// A Serum 2 preset file (`.SerumPreset`) and the plug-in state made from it. Pure, so it can be tested.
///
/// Both use one container: "XferJson\0", the JSON header's length (UInt64, little endian), the JSON,
/// the unpacked size (UInt32), a UInt32 that is always 2, then a zstd frame holding one CBOR map. The
/// header's "hash" is the MD5 of the zstd frame. A preset's map holds everything that Serum's "Processor
/// State" and "Controller State" hold, except the key "component" that says which of the two it is, and
/// Serum ignores a state without it. `state(for:)` adds that key **without unpacking the frame**: a raw
/// zstd block in front opens a new map, adds the key and swallows the old map's two-byte header as a byte
/// string; the preset's own blocks follow unchanged; a last raw block closes the map.
struct SerumPreset: Equatable, Sendable {
    enum Component: String, Sendable { case processor, controller }

    enum Problem: Error, Equatable {
        case notAPreset
        case unsupported(String)

        var message: String {
            switch self {
            case .notAPreset: return "not a Serum 2 preset file"
            case .unsupported(let what): return "a Serum preset of an unknown form (\(what))"
            }
        }
    }

    let name: String
    let author: String
    let tags: [String]
    /// The header without "fileType", "tags" and "hash", as sorted JSON members are rebuilt from it.
    private let header: [String: HeaderValue]
    private let unpackedSize: Int
    private let blocks: Data

    private static let magic = Data("XferJson\0".utf8)
    private static let zstdMagic = Data([0x28, 0xB5, 0x2F, 0xFD])

    enum HeaderValue: Equatable, Sendable { case text(String), number(Double) }

    init(_ file: Data) throws(Problem) {
        let data = Data(file)   // indices from 0
        let parts = try Self.split(data)
        guard parts.json["fileType"] as? String == "SerumPreset", parts.json["product"] as? String == "Serum2" else { throw .notAPreset }
        name = parts.json["presetName"] as? String ?? ""
        author = parts.json["presetAuthor"] as? String ?? ""
        tags = parts.json["tags"] as? [String] ?? []
        var header: [String: HeaderValue] = [:]
        for (key, value) in parts.json where !["fileType", "tags", "hash"].contains(key) {
            if let text = value as? String { header[key] = .text(text) } else if let number = value as? Double { header[key] = .number(number) }
        }
        self.header = header
        unpackedSize = parts.size
        blocks = try Self.blocks(of: parts.frame, unpackedSize: parts.size)
    }

    /// The header JSON, unpacked size and zstd frame of a preset or a state.
    private static func split(_ data: Data) throws(Problem) -> (json: [String: Any], size: Int, frame: Data) {
        guard data.count > 25, data.prefix(9) == magic else { throw .notAPreset }
        let length = data.little(at: 9, bytes: 8)
        guard length > 0, length < data.count - 25,
              let json = (try? JSONSerialization.jsonObject(with: data.subdata(in: 17..<17 + length))) as? [String: Any] else { throw .notAPreset }
        let at = 17 + length
        guard data.little(at: at + 4, bytes: 4) == 2 else { throw .unsupported("packing \(data.little(at: at + 4, bytes: 4))") }
        return (json, data.little(at: at, bytes: 4), data.subdata(in: at + 8..<data.count))
    }

    /// The frame's blocks without its header, the last block no longer marked as the last.
    private static func blocks(of frame: Data, unpackedSize: Int) throws(Problem) -> Data {
        guard frame.count > 9, frame.prefix(4) == zstdMagic else { throw .unsupported("no zstd frame") }
        let descriptor = Int(frame[4])
        // Seen in all 847 presets here: single segment, no checksum, no dictionary.
        guard descriptor & 0b0010_0000 != 0, descriptor & 0b0000_1111 == 0 else { throw .unsupported("zstd frame \(descriptor)") }
        let sizeBytes = [1, 2, 4, 8][descriptor >> 6]
        let size = frame.little(at: 5, bytes: sizeBytes) + (sizeBytes == 2 ? 256 : 0)
        guard size == unpackedSize else { throw .unsupported("sizes disagree") }
        var result = frame.subdata(in: 5 + sizeBytes..<frame.count)
        var at = 0
        while true {
            guard at + 3 <= result.count else { throw .unsupported("cut-off zstd block") }
            let head = result.little(at: at, bytes: 3)
            let next = at + 3 + ((head >> 1) & 3 == 1 ? 1 : head >> 3)
            guard next <= result.count else { throw .unsupported("cut-off zstd block") }
            if head & 1 == 1 {
                guard next == result.count else { throw .unsupported("data after the last block") }
                result[at] &= 0xFE
                return result
            }
            at = next
        }
    }

    /// Serum's saved state for one half of the plug-in.
    func state(for component: Component) -> Data {
        // { "component": <component>, "_": h'<the old map's 2-byte header>', <the preset's own entries> }
        var opening = Data([0xBF])
        for text in ["component", component.rawValue, "_"] { opening.append(UInt8(0x60 + text.utf8.count)); opening.append(Data(text.utf8)) }
        opening.append(0x42)
        let size = opening.count + unpackedSize + 1
        var frame = Self.zstdMagic
        frame.append(0xA0)   // single segment, 4-byte size
        frame.appendLittle(size, bytes: 4)
        frame.appendLittle(opening.count << 3, bytes: 3)
        frame.append(opening)
        frame.append(blocks)
        frame.appendLittle(1 << 3 | 1, bytes: 3)
        frame.append(0xFF)

        var json: [String: Any] = header.mapValues { value -> Any in
            switch value {
            case .text(let text): return text
            case .number(let number): return number
            }
        }
        json["component"] = component.rawValue
        json["hash"] = Insecure.MD5.hash(data: frame).map { String(format: "%02x", $0) }.joined()
        let text = (try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        var state = Self.magic
        state.appendLittle(text.count, bytes: 8)
        state.append(text)
        state.appendLittle(size, bytes: 4)
        state.appendLittle(2, bytes: 4)
        state.append(frame)
        return state
    }

    /// The preset name a "Controller State" carries in its header.
    static func presetName(inState state: Data) -> String? {
        (try? split(Data(state)))?.json["presetName"] as? String
    }

    /// Serum 2's Audio Unit: type "aumu", subtype "Xf2X", maker "XFER".
    static let audioUnit = (type: 0x6175_6D75, subtype: 0x5866_3258, manufacturer: 0x5846_4552)

    /// The plug-in setting file (`.aupreset`, a property list) that Logic lists in the Setting menu.
    func audioUnitPreset(named name: String) throws -> Data {
        let list: [String: Any] = [
            "type": Self.audioUnit.type, "subtype": Self.audioUnit.subtype, "manufacturer": Self.audioUnit.manufacturer,
            "version": 0, "name": name,
            "Processor State": state(for: .processor), "Controller State": state(for: .controller),
        ]
        return try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
    }
}

private extension Data {
    func little(at offset: Int, bytes: Int) -> Int {
        guard offset >= 0, offset + bytes <= count else { return -1 }
        return (0..<bytes).reduce(0) { $0 | Int(self[startIndex + offset + $1]) << (8 * $1) }
    }

    mutating func appendLittle(_ value: Int, bytes: Int) {
        for i in 0..<bytes { append(UInt8(truncatingIfNeeded: value >> (8 * i))) }
    }
}
