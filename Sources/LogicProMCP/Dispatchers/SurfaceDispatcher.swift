import Foundation
import MCP

/// logic_surface: drive Logic Pro as a Mackie Control surface.
struct SurfaceDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "status":
            return await route("surface.status", [:], router)

        case "press":
            switch InputValidation.string(params, keys: ["button"], maxLength: 40, label: "button") {
            case .success(let button): return await route("surface.press", ["button": button.lowercased()], router)
            case .failure(let message): return error(message)
            }

        case "strip":
            let strip: Int
            switch InputValidation.int(params, keys: ["strip"], range: 1...8, label: "strip") {
            case .success(let parsed): strip = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.string(params, keys: ["kind", "button"], maxLength: 10, label: "kind") {
            case .success(let kind): return await route("surface.strip", ["strip": String(strip), "kind": kind.lowercased()], router)
            case .failure(let message): return error(message)
            }

        case "vpot":
            let strip: Int
            let ticks: Int
            switch InputValidation.int(params, keys: ["strip"], range: 1...8, label: "strip") {
            case .success(let parsed): strip = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.int(params, keys: ["ticks"], range: -63...63, label: "ticks") {
            case .success(let parsed): ticks = parsed
            case .failure(let message): return error(message)
            }
            guard ticks != 0 else { return error("ticks must not be 0") }
            return await route("surface.vpot", ["strip": String(strip), "ticks": String(ticks)], router)

        case "set_vpot":
            let strip: Int
            let value: Double
            switch InputValidation.int(params, keys: ["strip"], range: 1...8, label: "strip") {
            case .success(let parsed): strip = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.double(params, keys: ["value"], range: -1_000_000...1_000_000, label: "value") {
            case .success(let parsed): value = parsed
            case .failure(let message): return error(message)
            }
            return await route("surface.set_vpot", ["strip": String(strip), "value": String(value)], router)

        case "fader":
            let strip: Int
            let value: Double
            switch InputValidation.int(params, keys: ["strip"], range: 1...9, label: "strip") {
            case .success(let parsed): strip = parsed
            case .failure(let message): return error(message)
            }
            switch InputValidation.double(params, keys: ["value"], range: 0...1, label: "value") {
            case .success(let parsed): value = parsed
            case .failure(let message): return error(message)
            }
            return await route("surface.fader", ["strip": String(strip), "value": String(value)], router)

        case "arm", "mute", "solo", "select":
            let kind = command == "arm" ? "rec" : command
            let indices: [Int]
            switch InputValidation.intList(params, keys: ["indices", "track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): indices = parsed
            case .failure(let message): return error(message)
            }
            let enabled = params["enabled"]?.boolValue ?? true
            let names = await trackNames(router: router, cache: cache)
            var replies: [String] = []
            for track in indices {
                let result = await router.route(operation: "surface.track_button", params: [
                    "track": String(track), "kind": kind, "enabled": String(enabled), "names": names,
                ])
                guard result.isSuccess else {
                    let done = replies.isEmpty ? "" : " Done before it: \(replies.joined(separator: ", "))"
                    return error(result.message + done)
                }
                replies.append(result.message)
            }
            return CallTool.Result(content: [.text("[\(replies.joined(separator: ","))]")], isError: false)

        case "pan", "volume":
            let track: Int
            let value: Double
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): track = parsed
            case .failure(let message): return error(message)
            }
            let range: ClosedRange<Double> = command == "pan" ? -64...63 : 0...1
            switch InputValidation.double(params, keys: ["value"], range: range, label: "value") {
            case .success(let parsed): value = parsed
            case .failure(let message): return error(message)
            }
            let names = await trackNames(router: router, cache: cache)
            return await route("surface.\(command)", ["track": String(track), "value": String(value), "names": names], router)

        case "plugins", "insert_plugin", "params", "set_param":
            var routed: [String: String] = [:]
            switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
            case .success(let parsed): routed["track"] = String(parsed)
            case .failure(let message): return error(message)
            }
            if command != "plugins" {
                switch InputValidation.int(params, keys: ["slot"], range: 1...8, label: "slot") {
                case .success(let parsed): routed["slot"] = String(parsed)
                case .failure(let message): return error(message)
                }
            }
            if command == "params", params["page"] != nil {
                switch InputValidation.int(params, keys: ["page"], range: 1...64, label: "page") {
                case .success(let parsed): routed["page"] = String(parsed)
                case .failure(let message): return error(message)
                }
            }
            if command == "insert_plugin" {
                switch InputValidation.string(params, keys: ["name", "plugin"], maxLength: 100, label: "name") {
                case .success(let parsed): routed["name"] = parsed
                case .failure(let message): return error(message)
                }
            }
            if command == "set_param" {
                switch InputValidation.string(params, keys: ["param", "parameter"], maxLength: 100, label: "param") {
                case .success(let parsed): routed["param"] = parsed
                case .failure(let message): return error(message)
                }
                if let number = params["value"]?.doubleValue ?? params["value"]?.intValue.map(Double.init) {
                    routed["value"] = String(number)
                } else if let text = params["value"]?.stringValue, !text.isEmpty, text.count <= 100 {
                    routed["value"] = text
                } else {
                    return error("value is required: a number such as -18, or a word Logic shows such as \"On\"")
                }
            }
            routed["names"] = await trackNames(router: router, cache: cache)
            return await route("surface.\(command)", routed, router)

        case "automate":
            return await automate(params, router: router, cache: cache)

        default:
            return error("Unknown surface command: \(command). Available: status, press, strip, vpot, set_vpot, fader, arm, mute, solo, select, pan, volume, plugins, insert_plugin, params, set_param, automate")
        }
    }

    private static func automate(_ params: [String: Value], router: ChannelRouter, cache: StateCache) async -> CallTool.Result {
        let track: Int
        switch InputValidation.int(params, keys: ["track", "index"], range: 0...999_999, label: "track") {
        case .success(let parsed): track = parsed
        case .failure(let message): return error(message)
        }
        let kind = params["param"]?.stringValue?.lowercased() ?? "volume"
        guard ["volume", "pan"].contains(kind) else { return error("param must be \"volume\" or \"pan\"") }
        let after = params["after"]?.stringValue?.lowercased() ?? "hold"
        guard ["hold", "return"].contains(after) else { return error("after must be \"hold\" (the last value stays) or \"return\" (the earlier values come back)") }

        let reading = await router.route(operation: "transport.get_meter")
        guard reading.isSuccess else { return error(reading.message) }
        let parts = reading.message.split(separator: " ")
        guard let meter = parts.first.flatMap({ MCUMeter(String($0)) }) else { return error("Cannot work with the time signature \(reading.message)") }
        let tempo = parts.dropFirst().first.flatMap { Double($0) }

        let curve: MCUAutomationCurve
        switch automationCurve(params["points"]?.arrayValue ?? [], kind: kind, meter: meter) {
        case .success(let parsed): curve = parsed
        case .failure(let message): return error(message)
        }
        let seconds = (curve.end - curve.start) * meter.barSeconds(tempo: tempo ?? 120)
        guard seconds <= 300 else { return error("The move lasts \(Int(seconds)) s and is recorded in real time; the limit is 300 s, so split it") }
        var routed = [
            "track": String(track), "param": kind, "points": curve.text, "meter": "\(meter.beats)/\(meter.unit)", "after": after,
            "names": await trackNames(router: router, cache: cache),
        ]
        if let tempo { routed["tempo"] = String(tempo) }
        return await route("surface.automate", routed, router)
    }

    /// points: [{bar, beat?, db}] for volume, [{bar, beat?, value}] for pan.
    static func automationCurve(_ list: [Value], kind: String, meter: MCUMeter) -> Validation<MCUAutomationCurve> {
        let example = kind == "pan" ? "{bar: 9, value: -30}" : "{bar: 9, db: -12}"
        guard !list.isEmpty, list.count <= 64 else { return .failure("points must be a list of 1 to 64 points such as \(example)") }
        func number(_ value: Value?) -> Double? { value?.doubleValue ?? value?.intValue.map(Double.init) }
        var points: [MCUAutomationCurve.Point] = []
        for item in list {
            let point = item.objectValue ?? [:]
            guard let bar = number(point["bar"]), (1...999).contains(bar) else { return .failure("Every point needs a bar from 1 to 999, such as \(example)") }
            let beat = number(point["beat"]) ?? 1
            guard beat >= 1, beat < Double(meter.beats + 1) else { return .failure("beat must be from 1 up to the end of beat \(meter.beats)") }
            let travel: Double
            if kind == "pan" {
                guard let pan = number(point["value"] ?? point["pan"]), (-64...63).contains(pan) else { return .failure("Every pan point needs a value from -64 (left) to 63 (right)") }
                travel = (pan + 64) / 127
            } else if point["db"]?.stringValue?.lowercased().hasPrefix("-inf") == true {
                travel = 0
            } else {
                guard let db = number(point["db"]), db <= 6 else { return .failure("Every volume point needs db: a level up to 6, or \"-inf\"") }
                travel = MCUFaderScale.travel(db: db)
            }
            points.append(.init(bar: bar + (beat - 1) / Double(meter.beats), travel: travel))
        }
        guard let curve = MCUAutomationCurve(points) else { return .failure("Give the points in order, each later than the one before") }
        return .success(curve)
    }

    /// Track names, newest from Logic, one per line, for matching the surface's display.
    private static func trackNames(router: ChannelRouter, cache: StateCache) async -> String {
        if case .success(let tracks) = await TrackDispatcher.refreshTracks(router: router, cache: cache) {
            return tracks.map(\.name).joined(separator: "\n")
        }
        return await cache.getTracks().map(\.name).joined(separator: "\n")
    }

    private static func route(_ operation: String, _ params: [String: String], _ router: ChannelRouter) async -> CallTool.Result {
        let result = await router.route(operation: operation, params: params)
        return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)
    }

    private static func error(_ message: String) -> CallTool.Result {
        CallTool.Result(content: [.text(message)], isError: true)
    }
}
