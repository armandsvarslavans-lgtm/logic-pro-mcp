import AVFoundation
import Foundation

/// The Serum 2 presets on this Mac, found by name, folder, author and tags.
actor SerumLibrary {
    static let shared = SerumLibrary()

    struct Entry: Equatable, Sendable {
        let path: String
        /// File name without its extension: what Serum's browser and Logic's Setting menu show.
        let name: String
        /// Folder below the library's root, e.g. "Factory/Bass/Reese".
        let folder: String
        let author: String
        let tags: [String]

        /// Every word of `query` must be in the name, folder, author or a tag.
        func matches(_ query: String) -> Bool {
            let text = ([name, folder, author] + tags).joined(separator: " ").lowercased()
            return query.lowercased().split(separator: " ").allSatisfy { text.contains($0) }
        }
    }

    static let roots = ["/Library", NSHomeDirectory() + "/Library"].map { $0 + "/Audio/Presets/Xfer Records/Serum 2 Presets/Presets" }

    private var entries: [Entry]?

    func all(refresh: Bool = false) -> [Entry] {
        if let entries, !refresh { return entries }
        var found: [Entry] = []
        for root in Self.roots {
            let base = URL(fileURLWithPath: root)
            guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
            while let url = walker.nextObject() as? URL {
                guard url.pathExtension == "SerumPreset", let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                      let preset = try? SerumPreset(data) else { continue }
                let folder = url.deletingLastPathComponent().path.dropFirst(base.path.count).drop { $0 == "/" }
                found.append(Entry(path: url.path, name: url.deletingPathExtension().lastPathComponent, folder: String(folder), author: preset.author, tags: preset.tags))
            }
        }
        found.sort { ($0.folder, $0.name) < ($1.folder, $1.name) }
        entries = found
        return found
    }

    /// The one preset with this name (case aside), or why there is not exactly one.
    static func pick(_ name: String, in entries: [Entry]) -> Validation<Entry?> {
        let exact = entries.filter { $0.name.compare(name, options: .caseInsensitive) == .orderedSame }
        if exact.count > 1 { return .failure("\(exact.count) presets are called '\(name)'; give path instead: " + exact.map(\.path).joined(separator: ", ")) }
        return .success(exact.first)
    }

    /// Write `preset` as a plug-in setting where Logic looks for Serum 2's, without replacing a different
    /// file of the same name. Returns the name Logic's Setting menu will show.
    static func install(_ preset: SerumPreset, name: String, folder: String,
                        into directory: String = NSHomeDirectory() + "/Library/Audio/Presets/Xfer Records/Serum 2") throws -> String {
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        let last = folder.split(separator: "/").last.map(String.init) ?? "Serum"
        for candidate in [name, "\(name) (\(last))"] + (2...99).map({ "\(name) \($0)" }) {
            let data = try preset.audioUnitPreset(named: candidate)
            let path = "\(directory)/\(candidate).aupreset"
            if let existing = FileManager.default.contents(atPath: path) {
                if existing == data { return candidate }
                continue
            }
            try data.write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            return candidate
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

/// Asks Serum 2 itself, in its own process outside Logic, whether it takes a converted preset: Serum
/// silently keeps its "Init" sound when it does not, while Logic would show the preset's name anyway.
enum SerumCheck {
    enum Outcome: Equatable, Sendable { case accepted, refused(String), unavailable(String) }

    static func run(_ preset: SerumPreset) async -> Outcome {
        let description = AudioComponentDescription(
            componentType: OSType(SerumPreset.audioUnit.type), componentSubType: OSType(SerumPreset.audioUnit.subtype),
            componentManufacturer: OSType(SerumPreset.audioUnit.manufacturer), componentFlags: 0, componentFlagsMask: 0)
        guard let unit = try? await AVAudioUnit.instantiate(with: description, options: .loadOutOfProcess),
              let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2) else { return .unavailable("Serum 2 did not start outside Logic") }
        // Serum applies a state only while it renders.
        let engine = AVAudioEngine()
        engine.attach(unit)
        engine.connect(unit, to: engine.mainMixerNode, format: format)
        do {
            try engine.enableManualRenderingMode(.offline, format: format, maximumFrameCount: 512)
            try engine.start()
        } catch { return .unavailable("no offline audio: \(error.localizedDescription)") }
        defer { engine.stop() }
        func render() {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: engine.manualRenderingFormat, frameCapacity: 512) else { return }
            for _ in 0..<20 { _ = try? engine.renderOffline(512, to: buffer) }
        }
        render()
        guard var state = classInfo(unit.audioUnit) else { return .unavailable("Serum 2 gave no state") }
        state["Processor State"] = preset.state(for: .processor)
        state["Controller State"] = preset.state(for: .controller)
        state["data"] = nil
        var list: CFPropertyList = state as CFDictionary
        let status = AudioUnitSetProperty(unit.audioUnit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &list, UInt32(MemoryLayout<CFPropertyList>.size))
        guard status == noErr else { return .refused("error \(status)") }
        var shown: String?
        for _ in 0..<20 {
            render()
            try? await Task.sleep(for: .milliseconds(150))
            shown = (classInfo(unit.audioUnit)?["Controller State"] as? Data).flatMap(SerumPreset.presetName(inState:))
            if shown == preset.name { return .accepted }
        }
        return .refused("it still shows '\(shown ?? "nothing")'")
    }

    private static func classInfo(_ unit: AudioUnit) -> [String: Any]? {
        var value: Unmanaged<CFPropertyList>?
        var size = UInt32(MemoryLayout<Unmanaged<CFPropertyList>?>.size)
        guard AudioUnitGetProperty(unit, kAudioUnitProperty_ClassInfo, kAudioUnitScope_Global, 0, &value, &size) == noErr else { return nil }
        return value?.takeRetainedValue() as? [String: Any]
    }
}
