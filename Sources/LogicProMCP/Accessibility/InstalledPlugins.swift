import AVFoundation
import Foundation

/// The Audio Units macOS knows about, by kind: what Logic can load (its own and third-party ones).
enum InstalledPlugins {
    static func types(for kind: String) -> [OSType]? {
        switch kind {
        case "instrument": return [kAudioUnitType_MusicDevice]
        case "effect": return [kAudioUnitType_Effect, kAudioUnitType_MusicEffect]
        case "midi_effect": return [kAudioUnitType_MIDIProcessor]
        case "all": return [kAudioUnitType_MusicDevice, kAudioUnitType_Effect, kAudioUnitType_MusicEffect, kAudioUnitType_MIDIProcessor]
        default: return nil
        }
    }

    /// "Maker: Name" lines, sorted; nil for an unknown kind.
    static func list(kind: String, matching query: String?) -> String? {
        guard let types = types(for: kind) else { return nil }
        var names = Set<String>()
        for type in types {
            let description = AudioComponentDescription(componentType: type, componentSubType: 0, componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
            for component in AVAudioUnitComponentManager.shared().components(matching: description) {
                names.insert("\(component.manufacturerName): \(component.name)")
            }
        }
        var lines = names.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        if let query, !query.isEmpty { lines = lines.filter { $0.localizedCaseInsensitiveContains(query) } }
        let head = "\(lines.count) \(kind == "all" ? "plug-ins" : kind + "s")" + (query.map { " matching '\($0)'" } ?? "")
            + ". load_plugin takes the name after the maker, e.g. \"Serum 2\"."
        return ([head] + lines).joined(separator: "\n")
    }
}
