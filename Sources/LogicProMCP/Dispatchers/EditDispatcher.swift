import Foundation
import MCP

/// logic_edit: region editing. Each change selects exactly its regions, gives the Tracks area the focus (with
/// the Mixer focused, Edit > Delete means channel strips), uses Logic's own menu command, and then compares
/// every region of the project before and after, so a result says what changed.
struct EditDispatcher {
    static let commands = [
        "regions", "select", "split", "trim", "move", "copy", "delete", "join", "quantize", "bounce_in_place",
        "undo", "redo", "cut", "paste", "select_all", "duplicate",
    ]

    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "regions": return await regions(params, router)
        case "select": return await select(params, router)
        case "split": return await split(params, router)
        case "trim": return await trim(params, router)
        case "move": return await move(params, router)
        case "copy": return await copy(params, router)
        case "quantize": return await quantize(params, router)
        case "bounce_in_place": return await bounce(params, router)
        case "undo", "redo": return await undo(params, redo: command == "redo", router)

        case "delete":
            return await change("delete", params, router) { await menu(["Edit", "Delete"], router) }
        case "cut":
            return await change("cut", params, router) { await menu(["Edit", "Cut"], router) }
        case "join":
            return await change("join", params, router, atLeast: 2) { await menu(["Edit", "Bounce or Join", "Join"], router) }
        case "paste":
            return await change("paste", [:], router, atLeast: 0) { await menu(["Edit", "Paste"], router) }

        case "select_all":
            // Not Edit > Select > All: that also takes the folder regions of track stacks (see `folderProblem`).
            guard let map = await map(router) else { return fail(unreadable) }
            let picks = map.picks(for: .init(tracks: map.tracks.map(\.index), skipFolders: true, which: .all))
            if let failure = await setSelection(picks, router) { return fail(failure) }
            return ok(["selected": picks.count])
        case "duplicate":
            return await change("duplicate", params, router) { await menu(["Edit", "Repeat", "Once"], router) }

        default:
            return fail("Unknown edit command: \(command). Available: \(commands.joined(separator: ", "))")
        }
    }

    // MARK: Reading and selecting

    private static func regions(_ params: [String: Value], _ router: ChannelRouter) async -> CallTool.Result {
        guard let map = await map(router) else { return fail(unreadable) }
        switch target(params, trackCount: map.tracks.count, defaultAll: true) {
        case .failure(let message): return fail(message)
        case .success(nil):
            // No track named: one line per track, so a big song does not fill the answer.
            return ok(["tracks": map.tracks.map { track -> [String: Any] in
                var row: [String: Any] = ["track": track.index, "name": track.name, "regions": track.regions.count]
                if let from = track.regions.map(\.start).min(), let to = track.regions.map(\.end).max() {
                    row["from"] = from.text
                    row["to"] = to.text
                }
                return row
            }, "selected": describe(map.selected, in: map)])
        case .success(let target?):
            return ok(["regions": describe(map.picks(for: target), in: map, limit: 300)])
        }
    }

    private static func select(_ params: [String: Value], _ router: ChannelRouter) async -> CallTool.Result {
        guard let map = await map(router) else { return fail(unreadable) }
        var picks = Set<RegionMap.Pick>()
        if params["none"]?.boolValue != true {
            switch target(params, trackCount: map.tracks.count) {
            case .failure(let message): return fail(message)
            case .success(nil): return fail("select needs \(targetHelp), or none: true")
            case .success(let target?): picks = map.picks(for: target)
            }
            guard !picks.isEmpty else { return fail("No region matches. \(nearby(params, map))") }
        }
        if let failure = await setSelection(picks, router) { return fail(failure) }
        return ok(["selected": describe(picks, in: map)])
    }

    // MARK: Changes

    private static func splitAtPlayhead(_ notes: String, _ router: ChannelRouter) async -> String? {
        if let failure = await menu(["Edit", "Split", "Regions at Playhead"], router) { return failure }
        guard await map(router)?.tracks.contains(where: { $0.regions.contains { $0.selected && $0.kind == "midi" } }) == true else { return nil }
        let answer = await router.route(operation: "region.split_notes", params: ["notes": notes])
        return answer.isSuccess ? nil : answer.message
    }

    private static func split(_ params: [String: Value], _ router: ChannelRouter) async -> CallTool.Result {
        let notes = params["notes"]?.stringValue ?? "split"
        guard ["keep", "shorten", "split"].contains(notes) else { return fail("notes must be \"split\", \"shorten\" or \"keep\"") }
        guard params["track"] != nil || params["tracks"] != nil else {
            return await change("split", [:], router) { await splitAtPlayhead(notes, router) }
        }
        let points: [SongPosition]
        switch positions(params["at"], label: "at") {
        case .success(let list): points = list
        case .failure(let message): return fail("split: \(message)")
        }
        let start = await map(router)
        for point in points.sorted() {
            guard let map = await map(router) else { return fail(unreadable) }
            var one = params
            one["at"] = .string(point.full)
            let hit: Set<RegionMap.Pick>
            switch target(one, trackCount: map.tracks.count) {
            case .failure(let message): return fail("split: \(message)")
            case .success(nil): hit = []
            case .success(let target?): hit = map.picks(for: target)
            }
            guard !hit.isEmpty else { return fail("split: No region at \(point.text). \(nearby(params, map))") }
            // A region that starts right there is already split there.
            let picks = hit.filter { map[$0]!.start != point }
            guard !picks.isEmpty else { return fail("split: a region already starts at \(point.text); nothing to split there") }
            if let failure = await setSelection(picks, router) { return fail("split: \(failure)") }
            let result = await change("split", [:], router, verify: { changes in
                changes.added.filter { $0.start == point }.count == picks.count ? nil : "not every region was split at \(point.text)"
            }) {
                if let failure = await goto(point, router) { return failure }
                return await splitAtPlayhead(notes, router)
            }
            if result.isError == true || points.count == 1 { return result }
        }
        guard let start, let end = await map(router) else { return fail(unreadable) }
        return ok(report("split", start.changes(to: end)).merging(["undo_steps": points.count]) { $1 })
    }

    /// Cut a region shorter: split at the new edge and delete the part outside it.
    private static func trim(_ params: [String: Value], _ router: ChannelRouter) async -> CallTool.Result {
        var edges: [(point: SongPosition, keepRight: Bool)] = []
        for (key, keepRight) in [("start", true), ("end", false)] {
            guard let value = params[key] else { continue }
            guard let point = position(value) else { return fail("\(key) must be a position such as 105 or \"105.3\" (bar.beat)") }
            edges.append((point, keepRight))
        }
        guard !edges.isEmpty else { return fail("trim needs start and/or end: where the region should begin or end, e.g. {track: 3, at: 47, end: 51}") }
        guard let before = await map(router) else { return fail(unreadable) }
        let chosen: Set<RegionMap.Pick>
        switch target(params, trackCount: before.tracks.count) {
        case .failure(let message): return fail(message)
        case .success(nil): chosen = before.selected
        case .success(let target?): chosen = before.picks(for: target)
        }
        guard chosen.count == 1, let pick = chosen.first, let region = before[pick] else {
            return fail("trim works on one region; \(chosen.count) match. Name it with \(targetHelp)")
        }
        for edge in edges where !(region.start < edge.point && edge.point < region.end) {
            return fail("\(edge.point.text) is not inside the region (\(region.start.text) to \(region.end.text)); trim only makes a region shorter")
        }
        if edges.count == 2, edges[0].point >= edges[1].point { return fail("start must be before end") }
        var steps = 0
        for edge in edges {
            // A note cut by the new edge ends (or starts) there; for trim that is "split", the rest is deleted.
            let inside: [String: Value] = ["track": .int(pick.track), "at": .string(edge.point.full)]
            let cut = await split(inside, router)
            guard cut.isError != true else { return cut }
            steps += 1
            // What to delete: the part that starts where the region starts now, or the part from the new end.
            guard let now = await map(router), let track = now.tracks.first(where: { $0.index == pick.track }) else { return fail(unreadable) }
            let outside = now.picks(tracks: [track.index]) { r in
                edge.keepRight ? (r.end == edge.point && r.start == region.start) : (r.start == edge.point && r.end == region.end)
            }
            guard outside.count == 1 else { return fail("Split the region, but could not tell which part to remove; undo puts it back") }
            if let failure = await setSelection(outside, router) { return fail(failure) }
            let removed = await change("delete", [:], router) { await menu(["Edit", "Delete"], router) }
            guard removed.isError != true else { return removed }
            steps += 1
        }
        guard let after = await map(router) else { return fail(unreadable) }
        return ok(report("trim", before.changes(to: after)).merging(["undo_steps": steps]) { $1 })
    }

    private static func move(_ params: [String: Value], _ router: ChannelRouter) async -> CallTool.Result {
        guard let point = params["to"].flatMap(position) else { return fail("move needs to: a position such as 105 or \"105.3\" (bar.beat)") }
        return await change("move", params, router, verify: { changes in
            changes.added.contains { $0.start == point } ? nil : "no region starts at \(point.text) now"
        }, prepare: { picks, map in
            picks.compactMap { map[$0]?.start }.min() == point ? "it is already at \(point.text)" : nil
        }) {
            if let failure = await goto(point, router) { return failure }
            return await menu(["Edit", "Move", "To Playhead"], router)
        }
    }

    private static func copy(_ params: [String: Value], _ router: ChannelRouter) async -> CallTool.Result {
        guard params["to"] != nil else {
            // Plain Edit > Copy: the clipboard is the result, nothing in the project changes.
            guard let map = await Self.map(router) else { return fail(unreadable) }
            if params["track"] != nil || params["tracks"] != nil {
                let selected = await select(params, router)
                if selected.isError == true { return selected }
            } else if map.selected.isEmpty { return fail("No region is selected") }
            if let now = await Self.map(router), let problem = folderProblem(now.selected, now) { return fail("copy: \(problem)") }
            if let failure = await focusTracks(router) { return fail(failure) }
            if let failure = await menu(["Edit", "Copy"], router) { return fail(failure) }
            return ok(["copied": describe(await Self.map(router)?.selected ?? [], in: map)])
        }
        let points: [SongPosition]
        switch positions(params["to"], label: "to") {
        case .success(let list): points = list
        case .failure(let message): return fail("copy: \(message)")
        }
        guard let map = await Self.map(router) else { return fail(unreadable) }
        let picks: Set<RegionMap.Pick>
        switch target(params, trackCount: map.tracks.count) {
        case .failure(let message): return fail("copy: \(message)")
        case .success(nil): picks = map.selected
        case .success(let target?): picks = map.picks(for: target)
        }
        guard let row = picks.first?.track else { return fail("copy: No region matches. \(nearby(params, map))") }
        if let problem = folderProblem(picks, map) { return fail("copy: \(problem)") }
        guard picks.allSatisfy({ $0.track == row }) else { return fail("copy works on regions of one track at a time; nothing was changed") }
        // Logic pastes onto the selected track, so that has to be the region's own. Selecting a track also
        // selects all its regions, so the regions come after it.
        let chosen = await router.route(operation: "track.select_for_paste", params: ["index": String(row)])
        guard chosen.isSuccess else { return fail("copy: \(chosen.message)") }
        if let failure = await setSelection(picks, router) { return fail("copy: \(failure)") }

        let clipboard = ClipboardBackup()
        defer { clipboard.restore() }
        return await change("copy", [:], router, undoSteps: points.count, verify: { changes in
            if let stray = changes.added.first(where: { $0.track != row }) {
                return "a copy went to track \(stray.track) “\(stray.trackName)” instead of \(row)"
            }
            let missing = points.filter { point in !changes.added.contains { $0.start == point } }
            return missing.isEmpty ? nil : "no new region at \(missing.map(\.text).joined(separator: ", "))"
        }) {
            if let failure = await menu(["Edit", "Copy"], router) { return failure }
            for point in points {
                if let failure = await goto(point, router) { return failure }
                guard let before = await Self.map(router) else { return unreadable }
                if let failure = await menu(["Edit", "Paste"], router) { return failure }
                guard await waitForChange(since: before, router: router) != nil else { return "Nothing was pasted at \(point.text)" }
            }
            return nil
        }
    }

    private static func quantize(_ params: [String: Value], _ router: ChannelRouter) async -> CallTool.Result {
        let value = params["value"]?.stringValue ?? "1/16"
        guard value.count <= 60 else { return fail("value is too long") }
        let picks: Set<RegionMap.Pick>, map: RegionMap
        switch await prepareSelection(params, router) {
        case .failure(let message): return fail(message)
        case .success(let found): (picks, map) = found
        }
        let result = await router.route(operation: "region.quantize", params: ["value": value])
        guard result.isSuccess else { return fail(result.message) }
        return ok(["result": result.message, "regions": describe(picks, in: map)])
    }

    private static func bounce(_ params: [String: Value], _ router: ChannelRouter) async -> CallTool.Result {
        var options: [String: String] = [:]
        if let source = params["source"]?.stringValue {
            guard ["mute", "leave", "delete"].contains(source) else { return fail("source must be \"mute\", \"leave\" or \"delete\"") }
            options["source"] = source
        }
        if let destination = params["destination"]?.stringValue {
            guard ["new", "same"].contains(destination) else { return fail("destination must be \"new\" or \"same\" (track)") }
            options["destination"] = destination
        }
        if params["bypass_effects"]?.boolValue == true { options["bypass_effects"] = "true" }
        if let name = params["bounce_name"]?.stringValue {
            guard (1...100).contains(name.count), !name.contains("/") else { return fail("bounce_name must be 1-100 characters, without /") }
            options["name"] = name
        }
        // A bounce runs faster than real time, but a long region with heavy plug-ins can take minutes.
        return await change("bounce_in_place", params, router, wait: 180) {
            if let failure = await menu(["Edit", "Bounce or Join", "Bounce Regions in Place…"], router) { return failure }
            let sheet = await router.route(operation: "region.bounce_sheet", params: options)
            return sheet.isSuccess ? nil : sheet.message
        }
    }

    /// Edit > Undo, named in the menu ("Undo Split Regions"), which changes once Logic has done it.
    private static func undo(_ params: [String: Value], redo: Bool, _ router: ChannelRouter) async -> CallTool.Result {
        let steps: Int
        switch InputValidation.int(params, keys: ["steps"], default: 1, range: 1...30, label: "steps") {
        case .success(let value): steps = value
        case .failure(let message): return fail(message)
        }
        if let failure = await focusTracks(router) { return fail(failure) }
        let verb = redo ? "Redo" : "Undo", back = redo ? "Undo" : "Redo"
        var done: [String] = []
        for _ in 0..<steps {
            let titles = await settledEditTitles(router)
            guard let title = titles.first(where: { $0.hasPrefix(verb + " ") && $0 != "Undo History…" }) else {
                return done.isEmpty ? fail("Nothing to \(verb.lowercased())") : ok(["done": done, "note": "nothing more to \(verb.lowercased())"])
            }
            let what = String(title.dropFirst(verb.count + 1))
            let before = await map(router)
            if let failure = await menu(["Edit", title], router) { return fail(failure) }
            var confirmed = false
            for _ in 0..<40 where !confirmed {
                try? await Task.sleep(for: .milliseconds(100))
                let now = await editTitles(router)
                confirmed = now != titles && now.contains("\(back) \(what)")
            }
            if !confirmed, let before, let after = await map(router) {
                // Two steps with the same name in a row leave the titles as they were.
                let changes = before.changes(to: after)
                confirmed = !changes.added.isEmpty || !changes.removed.isEmpty
            }
            guard confirmed else {
                return fail("Pressed \(title), but Logic's menu does not confirm it" + (done.isEmpty ? "" : " (done before: \(done.joined(separator: ", ")))"))
            }
            done.append("\(verb) \(what)")
        }
        var out: [String: Any] = ["done": done]
        if let next = await settledEditTitles(router).first(where: { $0.hasPrefix(verb + " ") && $0 != "Undo History…" }) { out["next"] = next }
        return ok(out)
    }

    // MARK: The one way to change regions

    private typealias Changes = (removed: [RegionMap.Entry], added: [RegionMap.Entry])

    private static func prepareSelection(
        _ params: [String: Value], _ router: ChannelRouter, atLeast: Int = 1
    ) async -> Validation<(Set<RegionMap.Pick>, RegionMap)> {
        guard let map = await map(router) else { return .failure(unreadable) }
        let picks: Set<RegionMap.Pick>
        switch target(params, trackCount: map.tracks.count) {
        case .failure(let message): return .failure(message)
        case .success(nil):
            picks = map.selected
            guard picks.count >= atLeast else {
                return .failure("\(picks.count) region(s) selected, \(atLeast) needed. Select first, or pass \(targetHelp)")
            }
        case .success(let target?):
            picks = map.picks(for: target)
            guard !picks.isEmpty else { return .failure("No region matches. \(nearby(params, map))") }
            guard picks.count >= atLeast else { return .failure("Only \(picks.count) region matches, \(atLeast) needed") }
            if let failure = await setSelection(picks, router) { return .failure(failure) }
        }
        return .success((picks, map))
    }

    private static func change(
        _ command: String, _ params: [String: Value], _ router: ChannelRouter, atLeast: Int = 1,
        wait: Double = 4, undoSteps: Int = 1,
        verify: (Changes) -> String? = { _ in nil },
        prepare: (Set<RegionMap.Pick>, RegionMap) -> String? = { _, _ in nil },
        _ act: () async -> String?
    ) async -> CallTool.Result {
        let picks: Set<RegionMap.Pick>, before: RegionMap
        switch await prepareSelection(params, router, atLeast: atLeast) {
        case .failure(let message): return fail("\(command): \(message)")
        case .success(let found): (picks, before) = found
        }
        if let problem = folderProblem(picks, before) ?? prepare(picks, before) { return fail("\(command): \(problem); nothing was changed") }
        if let failure = await focusTracks(router) { return fail("\(command): \(failure)") }
        // The focus must not have cost the selection, which is what the command acts on.
        if atLeast > 0, await map(router)?.selected != picks { return fail("\(command): the selection changed before the command; nothing was done") }
        if let failure = await act() {
            let changes = await map(router).map { before.changes(to: $0) }
            let part = changes.map { !$0.added.isEmpty || !$0.removed.isEmpty } ?? false
            return fail("\(command): \(failure)" + (await cancelledDialog(router)) + (part ? ". Part of it was done; logic_edit undo takes it back" : ""))
        }
        guard let after = await waitForChange(since: before, router: router, seconds: wait) else {
            return fail("\(command): Logic took the command, but no region changed" + (await cancelledDialog(router)))
        }
        let changes = before.changes(to: after)
        if let problem = verify(changes) {
            return fail("\(command): \(problem). What changed: \(json(report(command, changes))). logic_edit undo takes it back")
        }
        return ok(report(command, changes).merging(["undo_steps": undoSteps]) { $1 })
    }

    /// A closed track stack shows one folder region that stands for everything inside it. Pasting a whole song
    /// left a second one behind that Logic's own Undo did not remove, so no change may touch one.
    private static func folderProblem(_ picks: Set<RegionMap.Pick>, _ map: RegionMap) -> String? {
        guard let folder = picks.first(where: { map[$0]?.kind == "folder" }) else { return nil }
        return "the selection includes the folder region of the track stack on track \(folder.track), which this server does not edit. Name the regions by track, or open the stack in Logic"
    }

    private static func cancelledDialog(_ router: ChannelRouter) async -> String {
        let dialog = await router.route(operation: "window.dialog", params: ["cancel": "true"])
        return dialog.isSuccess && !dialog.message.isEmpty ? ". Logic asked: \(dialog.message)" : ""
    }

    /// The regions once they differ from `before` and have stopped changing.
    private static func waitForChange(since before: RegionMap, router: ChannelRouter, seconds: Double = 4) async -> RegionMap? {
        var last: RegionMap?
        let deadline = ContinuousClock.now + .milliseconds(Int(seconds * 1000))
        while ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(150))
            guard let now = await map(router) else { continue }
            let changes = before.changes(to: now)
            if changes.added.isEmpty, changes.removed.isEmpty { continue }
            if let last, last.changes(to: now) == ([], []) { return now }
            last = now
        }
        return last
    }

    // MARK: Logic

    private static let unreadable = "Could not read the regions in Logic's Tracks area (is a project open, with automation view off?)"

    private static func map(_ router: ChannelRouter) async -> RegionMap? {
        let result = await router.route(operation: "region.get_regions")
        guard result.isSuccess, let data = result.message.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RegionMap.self, from: data)
    }

    private static func setSelection(_ picks: Set<RegionMap.Pick>, _ router: ChannelRouter) async -> String? {
        guard let data = try? JSONEncoder().encode(picks), let text = String(data: data, encoding: .utf8) else { return "Could not encode the selection" }
        // A track stack's folder region takes no change of selection through Accessibility, only through the menu.
        if let map = await map(router), map.selected.contains(where: { map[$0]?.kind == "folder" }) {
            if let failure = await focusTracks(router) { return failure }
            if let failure = await menu(["Edit", "Select", "Deselect All"], router) { return failure }
            try? await Task.sleep(for: .milliseconds(300))
        }
        let result = await router.route(operation: "region.select", params: ["picks": text])
        return result.isSuccess ? nil : result.message
    }

    private static func editTitles(_ router: ChannelRouter) async -> [String] {
        let result = await router.route(operation: "nav.menu", params: ["path": "[\"Edit\"]", "list": "true"])
        return result.isSuccess ? result.message.components(separatedBy: " | ") : []
    }

    /// Logic renames "Undo ..." up to a second or two after the change, so read it until it holds still.
    private static func settledEditTitles(_ router: ChannelRouter) async -> [String] {
        var last = await editTitles(router), same = 0
        for _ in 0..<20 where same < 3 {
            try? await Task.sleep(for: .milliseconds(200))
            let now = await editTitles(router)
            same = now == last ? same + 1 : 0
            last = now
        }
        return last
    }

    /// Give the Tracks area the focus, and see that the Edit menu is its own: other panes have Delete too.
    /// In the background Logic shows a short, general Edit menu, so Logic comes to the front first.
    private static func focusTracks(_ router: ChannelRouter) async -> String? {
        let dialog = await router.route(operation: "window.dialog")
        // With a dialog open, the same menu commands act somewhere else (Undo took back a plug-in preset).
        if dialog.isSuccess, !dialog.message.isEmpty { return "Logic is showing a dialog (\(dialog.message)); answer it in Logic first" }
        guard await ProcessUtils.ensureLogicFrontmost() else { return "Could not bring Logic Pro to the front" }
        let focus = await router.route(operation: "window.focus_tracks")
        guard focus.isSuccess else { return focus.message }
        for _ in 0..<30 {
            let titles = await editTitles(router)
            if titles.contains("Split"), titles.contains("Move") { return nil }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return "Logic's Edit menu is not the Tracks area's; click an empty spot there and try again"
    }

    private static func menu(_ path: [String], _ router: ChannelRouter) async -> String? {
        guard let data = try? JSONEncoder().encode(path), let text = String(data: data, encoding: .utf8) else { return "Could not encode the menu path" }
        let result = await router.route(operation: "nav.menu", params: ["path": text, "list": "false"])
        return result.isSuccess ? nil : result.message
    }

    private static func goto(_ point: SongPosition, _ router: ChannelRouter) async -> String? {
        let result = await router.route(operation: "transport.goto_position", params: ["position": point.full])
        guard result.isSuccess else { return result.message }
        try? await Task.sleep(for: .milliseconds(250))
        return nil
    }

    // MARK: Parameters and answers

    private static let targetHelp = "track (or tracks) and one of at, bars, name or all"

    static func position(_ value: Value) -> SongPosition? {
        if let bar = value.intValue { return SongPosition(String(bar)) }
        if let number = value.doubleValue { return SongPosition(number == number.rounded() ? String(Int(number)) : String(number)) }
        return value.stringValue.flatMap { SongPosition($0) }
    }

    static func positions(_ value: Value?, label: String) -> Validation<[SongPosition]> {
        guard let value else { return .failure("needs \(label): a position such as 105 or \"105.3\" (bar.beat)") }
        let items = value.arrayValue ?? [value]
        let points = items.compactMap(position)
        guard points.count == items.count, (1...64).contains(points.count), Set(points).count == points.count else {
            return .failure("\(label) must be 1-64 different positions such as 105 or \"105.3\" (bar.beat)")
        }
        return .success(points)
    }

    /// The regions the params name; nil when they name none (the current selection then).
    static func target(_ params: [String: Value], trackCount: Int, defaultAll: Bool = false) -> Validation<RegionMap.Target?> {
        let which = ["at", "bars", "name", "all"].filter { params[$0] != nil }
        let tracks: [Int]
        let everyTrack = params["tracks"]?.stringValue == "all"
        if everyTrack {
            tracks = Array(0..<trackCount)
        } else if params["track"] != nil || params["tracks"] != nil {
            switch InputValidation.intList(params, keys: ["track", "tracks"], range: 0...max(trackCount - 1, 0), label: "track") {
            case .success(let list): tracks = list
            case .failure(let message): return .failure("\(message) (the project shows \(trackCount) tracks, numbered from 0)")
            }
        } else {
            return which.isEmpty ? .success(nil) : .failure("Say which track: track: 3, tracks: [3, 4] or tracks: \"all\"")
        }
        guard which.count <= 1 else { return .failure("Give only one of at, bars, name and all") }
        switch which.first {
        case "at":
            switch positions(params["at"], label: "at") {
            case .success(let points): return .success(.init(tracks: tracks, skipFolders: everyTrack, which: .at(points)))
            case .failure(let message): return .failure(message)
            }
        case "bars":
            guard let list = params["bars"]?.arrayValue, list.count == 2, let from = position(list[0]), let to = position(list[1]), from < to else {
                return .failure("bars must be [from, to]: regions that start from the first bar up to, not including, the second")
            }
            return .success(.init(tracks: tracks, skipFolders: everyTrack, which: .span(from, to)))
        case "name":
            guard let name = params["name"]?.stringValue, !name.isEmpty else { return .failure("name must be a region's name") }
            return .success(.init(tracks: tracks, skipFolders: everyTrack, which: .name(name)))
        case "all":
            return params["all"]?.boolValue == true ? .success(.init(tracks: tracks, skipFolders: everyTrack, which: .all)) : .failure("all must be true")
        default:
            return defaultAll ? .success(.init(tracks: tracks, skipFolders: everyTrack, which: .all)) : .failure("Say which regions of the track: at, bars, name or all: true")
        }
    }

    private static func nearby(_ params: [String: Value], _ map: RegionMap) -> String {
        let indexes = (params["tracks"] ?? params["track"]).map { ($0.arrayValue ?? [$0]).compactMap(\.intValue) } ?? []
        return indexes.prefix(4).compactMap { index in
            map.tracks.first { $0.index == index }.map { track in
                let shown = track.regions.prefix(16).map { "\($0.start.text)-\($0.end.text)" }.joined(separator: ", ")
                return "Track \(index) “\(track.name)” has regions at: \(shown.isEmpty ? "none" : shown)\(track.regions.count > 16 ? ", ..." : "")"
            }
        }.joined(separator: ". ")
    }

    private static func describe(_ picks: Set<RegionMap.Pick>, in map: RegionMap, limit: Int = 40) -> [String: Any] {
        let sorted = picks.compactMap { pick in map[pick].map { (pick, $0) } }.sorted { ($0.0.track, $0.1.start) < ($1.0.track, $1.1.start) }
        var out: [String: Any] = ["count": picks.count, "list": sorted.prefix(limit).map { pick, r -> [String: Any] in
            let row: [String: Any] = ["track": pick.track, "name": r.name, "start": r.start.text, "end": r.end.text, "kind": r.kind]
            return r.muted ? row.merging(["muted": true]) { $1 } : row
        }]
        if sorted.count > limit { out["shown"] = limit }
        return out
    }

    private static func report(_ command: String, _ changes: Changes) -> [String: Any] {
        func rows(_ entries: [RegionMap.Entry]) -> [[String: Any]] {
            entries.prefix(40).map { r in
                let row: [String: Any] = ["track": r.track, "track_name": r.trackName, "name": r.name, "start": r.start.text, "end": r.end.text]
                return r.muted ? row.merging(["muted": true]) { $1 } : row
            }
        }
        var out: [String: Any] = ["command": command, "gone": rows(changes.removed), "new": rows(changes.added)]
        if changes.removed.count > 40 || changes.added.count > 40 {
            out["counts"] = ["gone": changes.removed.count, "new": changes.added.count]
        }
        return out
    }

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }

    private static func ok(_ object: [String: Any]) -> CallTool.Result {
        CallTool.Result(content: [.text(json(object))], isError: false)
    }

    private static func fail(_ text: String) -> CallTool.Result { CallTool.Result(content: [.text(text)], isError: true) }
}
