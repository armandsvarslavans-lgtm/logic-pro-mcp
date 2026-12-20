import AppKit
import Foundation
import MCP

/// logic_samples: find sounds in a sample folder (Splice's by default) and put them into the open project.
struct SamplesDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "index": return await index(params: params)
        case "search": return await search(params: params)
        case "place": return await place(params: params, router: router)
        default:
            return fail("Unknown samples command: \(command). Available: index, search, place")
        }
    }

    static func fail(_ text: String) -> CallTool.Result { CallTool.Result(content: [.text(text)], isError: true) }

    static func folder(_ params: [String: Value]) -> Validation<String> {
        let raw = params["folder"]?.stringValue ?? SampleLibrary.defaultFolder
        let path = (raw as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return .failure("No sample folder at \(path). Pass folder: the folder that holds the samples (Splice: ~/Splice/sounds).")
        }
        return .success(path)
    }

    // MARK: index

    static func index(params: [String: Value]) async -> CallTool.Result {
        let path: String
        switch folder(params) { case .success(let p): path = p; case .failure(let m): return fail(m) }
        let entries = await SampleLibrary.shared.entries(folder: path, refresh: params["refresh"]?.boolValue ?? true)
        var kinds: [String: Int] = [:], instruments: [String: Int] = [:]
        var tempo = 0, keyed = 0, unreadable = 0
        var packs = Set<String>()
        for e in entries {
            kinds[e.tags.kind.rawValue, default: 0] += 1
            instruments[e.tags.instrument ?? "other", default: 0] += 1
            if e.tags.bpm != nil { tempo += 1 }
            if e.tags.key != nil { keyed += 1 }
            if e.seconds == nil { unreadable += 1 }
            if let p = e.pack { packs.insert(p) }
        }
        let summary: [String: Any] = [
            "folder": path, "samples": entries.count, "packs": packs.count,
            "kinds": kinds, "instruments": instruments,
            "with_tempo": tempo, "with_key": keyed, "unreadable": unreadable,
        ]
        return CallTool.Result(content: [.text(json(summary))], isError: false)
    }

    // MARK: search

    static func query(from params: [String: Value]) -> Validation<SampleQuery> {
        var q = SampleQuery()
        if let text = params["query"]?.stringValue {
            q.words = SampleTags.tokens(of: text).filter { !$0.isEmpty }
        }
        if let kind = params["kind"]?.stringValue {
            guard let k = SampleTags.Kind(rawValue: kind == "oneshot" ? "one_shot" : kind), k != .unknown else {
                return .failure("kind must be \"loop\" or \"one_shot\"")
            }
            q.kind = k
        }
        if let instrument = params["instrument"]?.stringValue?.lowercased() {
            guard SampleTags.instruments.contains(where: { $0.name == instrument }) else {
                return .failure("instrument must be one of: " + SampleTags.instruments.map(\.name).joined(separator: ", "))
            }
            q.instrument = instrument
        }
        if let bpm = params["bpm"]?.intValue ?? params["bpm"]?.doubleValue.map({ Int($0.rounded()) }) {
            guard (20...999).contains(bpm) else { return .failure("bpm must be 20-999") }
            q.bpm = bpm
        }
        if let tol = params["tolerance"]?.intValue {
            guard (0...20).contains(tol) else { return .failure("tolerance must be 0-20 BPM") }
            q.tolerance = tol
        }
        if let hd = params["half_double"]?.boolValue { q.halfDouble = hd }
        if let keyText = params["key"]?.stringValue {
            guard let key = MusicalKey.parse(keyText) else {
                return .failure("key must look like \"C\", \"C major\", \"Am\", \"F# minor\" or \"Ebmin\"")
            }
            q.key = key
        }
        if let match = params["key_match"]?.stringValue {
            guard let m = SampleQuery.KeyMatch(rawValue: match) else { return .failure("key_match must be \"exact\" or \"relative\"") }
            q.keyMatch = m
        }
        if let unkeyed = params["include_unkeyed"]?.boolValue { q.includeUnkeyed = unkeyed }
        return .success(q)
    }

    static func search(params: [String: Value]) async -> CallTool.Result {
        let path: String
        switch folder(params) { case .success(let p): path = p; case .failure(let m): return fail(m) }
        let q: SampleQuery
        switch query(from: params) { case .success(let v): q = v; case .failure(let m): return fail(m) }
        let limit = min(max(params["limit"]?.intValue ?? 20, 1), 200)
        let entries = await SampleLibrary.shared.entries(folder: path)
        let all = entries.filter(q.matches)
        let hits = q.search(all, limit: limit)
        let rows: [[String: Any]] = hits.map { e in
            var row: [String: Any] = ["path": e.path, "name": e.name, "kind": e.tags.kind.rawValue]
            if let p = e.pack { row["pack"] = p }
            if let i = e.tags.instrument { row["instrument"] = i }
            if let b = e.tags.bpm {
                row["bpm"] = b
                if q.bpm != nil, e.tags.kind != .oneShot, let r = q.tempoRatio(of: b) {
                    row["plays_as"] = r == 1 ? "same tempo" : (r == 2 ? "half time (loop is at half the tempo)" : "double time")
                }
            }
            if let k = e.tags.key { row["key"] = k.name }
            if let s = e.seconds { row["seconds"] = (s * 1000).rounded() / 1000 }
            if let bars = e.bars { row["bars"] = (bars * 100).rounded() / 100 }
            return row
        }
        let out: [String: Any] = ["matches": all.count, "shown": rows.count, "samples": rows]
        return CallTool.Result(content: [.text(json(out))], isError: false)
    }

    // MARK: place

    /// Pastes the file at the first bar (Logic makes a new audio track for a pasted file), then copies
    /// that region and pastes it at each further bar on the same track. Every region is read back from
    /// Logic's Tracks area: its lane, start bar and length.
    static func place(params: [String: Value], router: ChannelRouter) async -> CallTool.Result {
        guard let raw = params["path"]?.stringValue else { return fail("place needs path: a sample file from search") }
        let path = (raw as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: path),
              SampleLibrary.audioExtensions.contains((path as NSString).pathExtension.lowercased()) else {
            return fail("No audio file at \(path) (wav, aif, aiff, mp3, m4a, flac or caf)")
        }
        var bars: [Int] = []
        if let list = params["bars"]?.arrayValue {
            bars = list.compactMap { $0.intValue ?? $0.doubleValue.map { Int($0) } }
            guard bars.count == list.count else { return fail("bars must be whole bar numbers, e.g. [1, 9, 17]") }
        } else {
            switch InputValidation.int(params, keys: ["bar"], default: 1, range: 1...9_999, label: "bar") {
            case .success(let v): bars = [v]
            case .failure(let m): return fail(m)
            }
        }
        guard !bars.isEmpty, bars.count <= 64, bars.allSatisfy({ (1...9_999).contains($0) }),
              bars == bars.sorted(), Set(bars).count == bars.count else {
            return fail("bars must be 1-64 different bar numbers (1-9999), in order")
        }

        let clipboard = ClipboardBackup()
        defer { clipboard.restore() }
        var warnings: [String] = []

        // 1. The file, at the first bar: a new track.
        guard await goto(bars[0], router: router) else { return fail("Could not move the playhead to bar \(bars[0])") }
        guard let before = await snapshot(router: router) else { return fail(snapshotError) }
        // A plug-in window or the Mixer pane would take the paste; give the Tracks area the focus.
        let focus = await router.route(operation: "window.focus_tracks")
        guard focus.isSuccess else { return fail(focus.message) }
        clipboard.putFile(path)
        guard await menu(["Edit", "Paste"], router: router) else { return fail("Logic did not take Edit > Paste") }
        guard let (afterFile, first) = await waitForNewRegion(since: before, router: router) else {
            return fail("Pasted \((path as NSString).lastPathComponent) but no new region appeared in the Tracks area")
        }
        var lane = first.lane
        if let playhead = afterFile.playheadX, abs(first.region.x - playhead) > 3 {
            warnings.append("The first region does not start at the playhead (bar \(bars[0]))")
        }
        if let t0 = before.tempo, let t1 = afterFile.tempo, abs(t0 - t1) > 0.01 {
            warnings.append("Logic changed the project tempo from \(fmt(t0)) to \(fmt(t1)) BPM (Smart Tempo takes a file's tempo when it is the first audio in the project)")
        }

        // 2. The same region at the other bars, on that track.
        for bar in bars.dropFirst() {
            guard await menu(["Edit", "Copy"], router: router) else { warnings.append("Edit > Copy failed before bar \(bar)"); break }
            guard await goto(bar, router: router) else { warnings.append("Could not move the playhead to bar \(bar)"); break }
            guard let ready = await snapshot(router: router) else { warnings.append(snapshotError); break }
            guard await menu(["Edit", "Paste"], router: router) else { warnings.append("Edit > Paste failed at bar \(bar)"); break }
            guard let (_, hit) = await waitForNewRegion(since: ready, router: router) else {
                warnings.append("No region appeared at bar \(bar)"); break
            }
            if hit.lane.name != lane.name { warnings.append("The copy for bar \(bar) went to track \(hit.lane.index + 1) “\(hit.lane.name)”") }
        }

        // 3. Read everything back with a bar scale: the first region starts at bars[0]; park the playhead one bar later.
        guard await goto(bars[0] + 1, router: router), let final = await snapshot(router: router),
              let finalLane = final.lane(named: lane.name, near: lane.index) else {
            return fail("Placed the sample but could not read the track back")
        }
        lane = finalLane
        let firstName = first.region.name
        guard let anchor = lane.regions.first(where: { $0.name == firstName }) ?? lane.regions.first,
              let playhead = final.playheadX,
              let scale = BarScale(regionX: anchor.x, regionBar: Double(bars[0]), playheadX: playhead, playheadBar: Double(bars[0] + 1))
        else { return fail("Placed the sample but could not work out bar positions from Logic's ruler") }
        _ = await goto(bars[0], router: router)

        if scale.pointsPerBar < 8 { warnings.append("Logic is zoomed far out (\(fmt(scale.pointsPerBar)) points per bar), so bar positions are rough") }
        let regions: [[String: Any]] = lane.regions.map { r in
            ["name": r.name, "bar": BarScale.tidy(scale.bar(at: r.x)), "length_bars": BarScale.tidy(scale.bars(width: r.width))]
        }
        let placedBars = Set(lane.regions.map { Int(scale.bar(at: $0.x).rounded()) })
        for bar in bars where !placedBars.contains(bar) { warnings.append("No region starts at bar \(bar) on the track") }

        var out: [String: Any] = [
            "track": ["index": lane.index, "name": lane.name],
            "regions": regions,
            "file": path,
        ]
        if let tempo = final.tempo { out["project_tempo"] = (tempo * 100).rounded() / 100 }
        if !warnings.isEmpty { out["warnings"] = warnings }
        return CallTool.Result(content: [.text(json(out))], isError: false)
    }

    static let snapshotError = "Could not read Logic's Tracks area"

    static func fmt(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(format: "%.2f", v) }

    static func goto(_ bar: Int, router: ChannelRouter) async -> Bool {
        let start = await snapshot(router: router)?.playheadX
        guard await router.route(operation: "transport.goto_position", params: ["position": "\(bar).1.1.1"]).isSuccess else { return false }
        // Wait for the thumb to move and stop (it may already be there).
        var last = start
        var still = 0
        for i in 0..<20 {
            try? await Task.sleep(for: .milliseconds(100))
            let x = await snapshot(router: router)?.playheadX
            if x == last { still += 1 } else { still = 0; last = x }
            if (x != start && still >= 1) || (i >= 5 && still >= 3) { return true }
        }
        return true
    }

    static func snapshot(router: ChannelRouter) async -> ArrangeSnapshot? {
        let result = await router.route(operation: "region.snapshot")
        guard result.isSuccess, let data = result.message.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(ArrangeSnapshot.self, from: data)
    }

    static func menu(_ path: [String], router: ChannelRouter) async -> Bool {
        guard let data = try? JSONEncoder().encode(path), let encoded = String(data: data, encoding: .utf8) else { return false }
        return await router.route(operation: "nav.menu", params: ["path": encoded, "list": "false"]).isSuccess
    }

    static func waitForNewRegion(
        since before: ArrangeSnapshot, router: ChannelRouter
    ) async -> (ArrangeSnapshot, (lane: ArrangeSnapshot.Lane, region: ArrangeSnapshot.Region))? {
        for _ in 0..<30 {
            try? await Task.sleep(for: .milliseconds(200))
            if let now = await snapshot(router: router), let hit = now.newRegion(since: before) { return (now, hit) }
        }
        return nil
    }

    static func json(_ object: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}

/// Keeps the person's clipboard: saved when made, put back by restore().
final class ClipboardBackup {
    private let saved: [[NSPasteboard.PasteboardType: Data]]

    init() {
        saved = (NSPasteboard.general.pasteboardItems ?? []).map { item in
            var types: [NSPasteboard.PasteboardType: Data] = [:]
            for type in item.types { if let data = item.data(forType: type) { types[type] = data } }
            return types
        }
    }

    /// The file as Finder's Copy puts it: a file URL.
    func putFile(_ path: String) {
        let board = NSPasteboard.general
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: path) as NSURL])
    }

    func restore() {
        let board = NSPasteboard.general
        board.clearContents()
        let items = saved.map { types -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in types { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { board.writeObjects(items) }
    }
}
