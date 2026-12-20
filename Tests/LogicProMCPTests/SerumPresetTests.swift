import CryptoKit
import Foundation
import XCTest
@testable import LogicProMCP

/// No Serum file is stored here: a tiny preset of the same form is built, its zstd frame made of raw blocks.
final class SerumPresetTests: XCTestCase {
    /// A map with a 2-byte header, as Serum's presets have (24-255 entries): k0: 0 ... k29: 29 as text keys.
    static let map: [UInt8] = [0xB8, 30] + (0..<30).flatMap { n -> [UInt8] in
        let key = Array("k\(n)".utf8)
        return [UInt8(0x60 + key.count)] + key + (n < 24 ? [UInt8(n)] : [0x18, UInt8(n)])
    }

    static func little(_ value: Int, _ bytes: Int) -> [UInt8] { (0..<bytes).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) } }

    static func file(json: String? = nil, descriptor: UInt8 = 0xA0, flag: Int = 2) -> Data {
        let half = map.count / 2
        var frame: [UInt8] = [0x28, 0xB5, 0x2F, 0xFD, descriptor] + little(map.count, 4)
        frame += little(half << 3, 3) + map[..<half] + little((map.count - half) << 3 | 1, 3) + map[half...]
        let text = Array((json ?? #"{"fileType":"SerumPreset","hash":"x","presetAuthor":"Me","presetName":"BA - Test","product":"Serum2","tags":["Mono"],"url":"https://x/","version":4.0}"#).utf8)
        return Data(Array("XferJson".utf8) + [0] + little(text.count, 8) + text + little(map.count, 4) + little(flag, 4) + frame)
    }

    /// The header JSON and unpacked contents of a state whose blocks are all raw.
    private func unpack(_ state: Data) throws -> (json: [String: Any], size: Int, contents: [UInt8], frame: [UInt8]) {
        let bytes = [UInt8](state)
        let length = Int(bytes[9]) | Int(bytes[10]) << 8
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(bytes[17..<17 + length])) as? [String: Any])
        var at = 17 + length
        let size = Int(bytes[at]) | Int(bytes[at + 1]) << 8
        let frame = Array(bytes[(at + 8)...])
        XCTAssertEqual(Array(frame[..<5]), [0x28, 0xB5, 0x2F, 0xFD, 0xA0])
        XCTAssertEqual(Int(frame[5]) | Int(frame[6]) << 8, size)
        at = 9
        var contents: [UInt8] = []
        var last = false
        while !last {
            let head = Int(frame[at]) | Int(frame[at + 1]) << 8 | Int(frame[at + 2]) << 16
            last = head & 1 == 1
            contents += frame[(at + 3)..<(at + 3 + (head >> 3))]
            at += 3 + (head >> 3)
        }
        XCTAssertEqual(at, frame.count)
        return (json, size, contents, frame)
    }

    func testReadsNameAuthorAndTags() throws {
        let preset = try SerumPreset(Self.file())
        XCTAssertEqual(preset.name, "BA - Test")
        XCTAssertEqual(preset.author, "Me")
        XCTAssertEqual(preset.tags, ["Mono"])
    }

    func testStateIsThePresetWithTheComponentAdded() throws {
        let preset = try SerumPreset(Self.file())
        for component in [SerumPreset.Component.processor, .controller] {
            let state = try unpack(preset.state(for: component))
            let name = Array(component.rawValue.utf8)
            let opening: [UInt8] = [0xBF, 0x69] + Array("component".utf8) + [UInt8(0x60 + name.count)] + name + [0x61, 0x5F, 0x42]
            XCTAssertEqual(state.contents, opening + Self.map + [0xFF])
            XCTAssertEqual(state.size, state.contents.count)
            XCTAssertEqual(state.json["component"] as? String, component.rawValue)
            XCTAssertEqual(state.json["presetName"] as? String, "BA - Test")
            XCTAssertNil(state.json["fileType"])
            let hash = Insecure.MD5.hash(data: Data(state.frame)).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(state.json["hash"] as? String, hash)
        }
        XCTAssertEqual(SerumPreset.presetName(inState: preset.state(for: .controller)), "BA - Test")
    }

    func testRefusesOtherFiles() {
        func problem(_ data: Data) -> SerumPreset.Problem? { do { _ = try SerumPreset(data); return nil } catch { return error } }
        XCTAssertEqual(problem(Data()), .notAPreset)
        XCTAssertEqual(problem(Data("XferJson but not really, just text of some length".utf8)), .notAPreset)
        XCTAssertEqual(problem(Self.file(json: #"{"fileType":"SerumPreset","product":"Serum2FX"}"#)), .notAPreset, "Serum 2 FX is another plug-in")
        XCTAssertEqual(problem(Self.file(flag: 3)), .unsupported("packing 3"))
        XCTAssertEqual(problem(Self.file(descriptor: 0xA4)), .unsupported("zstd frame 164"), "a checksum would no longer fit")
        XCTAssertEqual(problem(Self.file().dropLast(3)), .unsupported("cut-off zstd block"))
    }

    func testSettingFileIsForSerum2() throws {
        let data = try SerumPreset(Self.file()).audioUnitPreset(named: "Mine")
        let list = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        XCTAssertEqual(list["name"] as? String, "Mine")
        XCTAssertEqual(list["subtype"] as? Int, 1_483_092_568)
        XCTAssertNotNil(list["Processor State"] as? Data)
        XCTAssertNil(list["data"])
    }

    func testPickAndMatch() {
        func entry(_ name: String, _ folder: String) -> SerumLibrary.Entry { .init(path: "/\(folder)/\(name)", name: name, folder: folder, author: "Splice", tags: ["Mono"]) }
        let all = [entry("BA - One", "Factory/Bass"), entry("BA - Two", "Factory/Bass"), entry("BA - Two", "Packs/X")]
        XCTAssertTrue(all[0].matches("bass mono one"))
        XCTAssertFalse(all[0].matches("bass poly"))
        if case .success(let found) = SerumLibrary.pick("ba - one", in: all) { XCTAssertEqual(found, all[0]) } else { XCTFail("one match") }
        if case .success(let found) = SerumLibrary.pick("None", in: all) { XCTAssertNil(found) } else { XCTFail("no match is not an error") }
        if case .success = SerumLibrary.pick("BA - Two", in: all) { XCTFail("two presets of one name need a path") }
    }
}
