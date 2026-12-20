import Foundation
import MCP

struct MixerDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "set_volume":
            let track: Int
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            let level: [String: String]
            switch levelParams(params) {
            case .success(let parsed): level = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "mixer.set_volume",
                params: level.merging(["track": String(track)]) { $1 }
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_pan":
            let track: Int
            let value: Double
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.double(params, keys: ["value", "pan"], range: -1...1, label: "value") {
            case .success(let parsed): value = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "mixer.set_pan",
                params: ["track": String(track), "value": String(value)]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_master_volume":
            let level: [String: String]
            switch levelParams(params) {
            case .success(let parsed): level = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(operation: "mixer.set_master_volume", params: level)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_input":
            let track: Int
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            let target: String
            if let number = params["input"]?.intValue {
                guard (1...256).contains(number) else { return error("input must be between 1 and 256") }
                target = "Input \(number)"
            } else if let text = params["input"]?.stringValue, !text.isEmpty {
                target = StripIO.inputTarget(text)
            } else {
                return error("input is required: a number such as 4, a range such as \"1-2\", or \"none\"")
            }
            let result = await router.route(
                operation: "mixer.set_input",
                params: ["track": String(track), "target": target]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "set_output":
            let track: Int
            let output: String
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.string(params, keys: ["output", "name"], maxLength: 255, label: "output") {
            case .success(let parsed): output = parsed
            case .failure(let message): return error(message)
            }
            let result = await router.route(
                operation: "mixer.set_output",
                params: ["track": String(track), "target": output]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "load_plugin":
            let track: Int
            let name: String
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.string(params, keys: ["name", "plugin"], maxLength: 100, label: "name") {
            case .success(let parsed): name = parsed
            case .failure(let message): return error(message)
            }
            var slot = "instrument"
            if let n = params["slot"]?.intValue { slot = String(n) } else if let text = params["slot"]?.stringValue { slot = text }
            guard PluginSlots.Target(slot) != nil else { return error("slot must be \"instrument\" or an insert slot number 1-15") }
            var routed = ["track": String(track), "name": name, "slot": slot]
            if params["close_window"]?.boolValue == false { routed["close_window"] = "false" }
            let result = await router.route(operation: "mixer.load_plugin", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "load_preset":
            return await loadPreset(params, router: router)

        case "presets":
            return await presets(params, router: router)

        case "plugins":
            let kind = params["kind"]?.stringValue ?? "instrument"
            guard let list = InstalledPlugins.list(kind: kind, matching: params["query"]?.stringValue) else {
                return error("kind must be \"instrument\", \"effect\", \"midi_effect\" or \"all\"")
            }
            return CallTool.Result(content: [.text(list)], isError: false)

        default:
            return CallTool.Result(
                content: [.text("Unknown mixer command: \(command). Available: set_volume, set_pan, set_master_volume, set_input, set_output, load_plugin, plugins, load_preset, presets")],
                isError: true
            )
        }
    }

    /// track and slot as the Accessibility channel takes them.
    private static func slotParams(_ params: [String: Value]) -> Validation<[String: String]> {
        let track: Int
        switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
        case .success(let parsed): track = parsed
        case .failure(let message): return .failure(message)
        }
        let slot = params["slot"]?.intValue.map(String.init) ?? params["slot"]?.stringValue ?? "instrument"
        guard PluginSlots.Target(slot) != nil else { return .failure("slot must be \"instrument\" or an insert slot number 1-15") }
        return .success(["track": String(track), "slot": slot])
    }

    /// Serum 2 presets are converted to a plug-in setting first; any other name is picked from the
    /// plug-in's own Setting menu.
    private static func loadPreset(_ params: [String: Value], router: ChannelRouter) async -> CallTool.Result {
        var routed: [String: String]
        switch slotParams(params) {
        case .success(let parsed): routed = parsed
        case .failure(let message): return error(message)
        }
        let path = params["path"]?.stringValue
        var name = params["name"]?.stringValue ?? params["preset"]?.stringValue ?? ""
        guard path != nil || !name.isEmpty else { return error("Give name (the preset's name) or path (a .SerumPreset file)") }
        guard name.count <= 255 else { return error("name is too long") }

        let plugin = await router.route(operation: "mixer.slot_plugin", params: routed)
        guard plugin.isSuccess else { return error(plugin.message) }
        var notes: [String] = []
        if plugin.message == "Serum 2" {
            var entry: SerumLibrary.Entry?
            if let path {
                let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
                entry = .init(path: url.path, name: url.deletingPathExtension().lastPathComponent, folder: url.deletingLastPathComponent().lastPathComponent, author: "", tags: [])
            } else {
                switch SerumLibrary.pick(name, in: await SerumLibrary.shared.all(refresh: params["refresh"]?.boolValue ?? false)) {
                case .success(let found): entry = found
                case .failure(let message): return error(message)
                }
            }
            if let entry {
                guard let data = FileManager.default.contents(atPath: entry.path) else { return error("Cannot read \(entry.path)") }
                let preset: SerumPreset
                do { preset = try SerumPreset(data) } catch { return Self.error("\(entry.path) is \(error.message)") }
                switch await SerumCheck.run(preset) {
                case .accepted: notes.append("Serum 2 accepted the converted preset in a test outside Logic.")
                case .refused(let why): return error("Serum 2 does not take the converted preset '\(entry.name)' (\(why)); nothing was changed in Logic")
                case .unavailable(let why): notes.append("Not tested outside Logic (\(why)); check that Serum's own window shows the preset.")
                }
                routed["shown_as"] = preset.name
                do { name = try SerumLibrary.install(preset, name: entry.name, folder: entry.folder) } catch { return Self.error("Could not save the setting for Logic: \(error.localizedDescription)") }
            }
        } else if path != nil {
            return error("path works for Serum 2 presets only; this slot holds '\(plugin.message.isEmpty ? "nothing" : plugin.message)'")
        }
        routed["setting"] = name
        if params["close_window"]?.boolValue == false { routed["close_window"] = "false" }
        let result = await router.route(operation: "mixer.plugin_setting", params: routed)
        if !result.isSuccess, notes.isEmpty, plugin.message == "Serum 2" {
            let near = await SerumLibrary.shared.all().filter { $0.matches(name) }.prefix(10).map(\.name)
            notes.append("No Serum 2 preset is called '\(name)' either" + (near.isEmpty ? "; find one with presets {query}." : "; similar: \(near.joined(separator: ", ")).") )
            return error(([result.message] + notes).joined(separator: ". "))
        }
        return CallTool.Result(content: [.text(([result.message] + (result.isSuccess ? notes : [])).joined(separator: " "))], isError: !result.isSuccess)
    }

    /// Serum 2's preset library, or with `track` the Setting menu of the plug-in in that slot.
    private static func presets(_ params: [String: Value], router: ChannelRouter) async -> CallTool.Result {
        let query = params["query"]?.stringValue ?? ""
        let limit = min(max(params["limit"]?.intValue ?? 50, 1), 500)
        if params["track"] != nil || params["index"] != nil {
            var routed: [String: String]
            switch slotParams(params) {
            case .success(let parsed): routed = parsed
            case .failure(let message): return error(message)
            }
            routed["list"] = "true"
            let result = await router.route(operation: "mixer.plugin_setting", params: routed)
            guard result.isSuccess else { return error(result.message) }
            var lines = result.message.components(separatedBy: "\n")
            let head = lines.removeFirst()
            let words = query.lowercased().split(separator: " ")
            let kept = lines.filter { line in words.allSatisfy { line.lowercased().contains($0) } }
            return CallTool.Result(content: [.text(([head + (query.isEmpty ? "" : ", \(kept.count) match '\(query)'")] + kept.prefix(limit)).joined(separator: "\n"))], isError: false)
        }
        let found = await SerumLibrary.shared.all(refresh: params["refresh"]?.boolValue ?? false).filter { $0.matches(query) }
        let lines = found.prefix(limit).map { "\($0.folder)/\($0.name) [\($0.tags.joined(separator: ", "))]\($0.author.isEmpty ? "" : " by \($0.author)")" }
        return CallTool.Result(content: [.text((["\(found.count) Serum 2 presets\(query.isEmpty ? "" : " match '\(query)'"), \(lines.count) shown. load_preset takes the name after the last /."] + lines).joined(separator: "\n"))], isError: false)
    }

    /// Logic's fader tops out at +6 dB; below about -144 dB it reads -inf.
    static let decibelRange: ClosedRange<Double> = -144...6

    /// A volume as `db` (Logic's own dB readout) or `value` (0-1 of the fader's travel).
    private static func levelParams(_ params: [String: Value]) -> Validation<[String: String]> {
        if params["db"] != nil {
            switch InputValidation.double(params, keys: ["db"], range: decibelRange, label: "db") {
            case .success(let db): return .success(["db": String(db)])
            case .failure(let message): return .failure(message)
            }
        }
        switch InputValidation.double(params, keys: ["value", "volume"], range: 0...1, label: "value") {
        case .success(let value): return .success(["value": String(value)])
        case .failure(let message): return .failure(message)
        }
    }

    private static func error(_ message: String) -> CallTool.Result {
        CallTool.Result(content: [.text(message)], isError: true)
    }
}
