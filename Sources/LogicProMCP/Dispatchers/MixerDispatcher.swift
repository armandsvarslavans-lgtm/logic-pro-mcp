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

        case "plugins":
            let kind = params["kind"]?.stringValue ?? "instrument"
            guard let list = InstalledPlugins.list(kind: kind, matching: params["query"]?.stringValue) else {
                return error("kind must be \"instrument\", \"effect\", \"midi_effect\" or \"all\"")
            }
            return CallTool.Result(content: [.text(list)], isError: false)

        default:
            return CallTool.Result(
                content: [.text("Unknown mixer command: \(command). Available: set_volume, set_pan, set_master_volume, set_input, set_output, load_plugin, plugins")],
                isError: true
            )
        }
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
