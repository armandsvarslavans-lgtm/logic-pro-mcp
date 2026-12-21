import Foundation

/// Controls Logic Pro as a Mackie Control surface. Logic answers every change on the same
/// port (display text, LEDs, fader positions), so each command here reads its result back
/// from Logic itself, works with Logic in the background and needs no clicks.
actor MackieChannel: Channel {
    nonisolated let id: ChannelID = .mackie
    let surface: MCUSurface

    init(surface: MCUSurface = MCUSurface()) {
        self.surface = surface
    }

    static let notConnected = """
        Logic is not connected to the \(MCUSurface.portName) port. In Logic Pro choose \
        Control Surfaces > Setup, then New > Install, add Mackie Designs > Mackie Control, and set \
        its Output Port and Input Port to \(MCUSurface.portName). Then run logic_surface status.
        """

    /// The Claude app can run two copies of this server at once. Only one may own the surface
    /// port, or Logic sees two ports and installs a second Mackie Control. So the port is opened
    /// on first use, by the copy that is actually being used, under a lock both copies share.
    private var lockDescriptor: Int32 = -1
    private static let lockPath = FileManager.default.temporaryDirectory
        .appendingPathComponent("LogicProMCP-mackie.lock").path

    /// The page of plug-in parameters on the display, and how many there are (Logic's "Page 2/6").
    private var pageShown = 1
    private var pageCount = 1

    func start() async throws {}

    /// Open the surface port if this process may own it. Returns an error message otherwise.
    private func ensureStarted() async -> String? {
        if await surface.isRunning { return nil }
        if lockDescriptor < 0 {
            let descriptor = open(Self.lockPath, O_CREAT | O_RDWR, 0o600)
            guard descriptor >= 0 else { return "Cannot create the lock file \(Self.lockPath)" }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
                close(descriptor)
                return """
                    Another copy of the Logic Pro server (pid in \(Self.lockPath)) already owns the \
                    \(MCUSurface.portName) port. Use logic_surface from the session that started it, or quit it.
                    """
            }
            ftruncate(descriptor, 0)
            let pid = "\(getpid())\n"
            _ = pid.withCString { write(descriptor, $0, strlen($0)) }
            lockDescriptor = descriptor  // held until this process exits
        }
        do {
            try await surface.start()
        } catch {
            return "Could not open the \(MCUSurface.portName) MIDI port: \(error)"
        }
        // Logic notices the new port, asks what it is and reconnects its Mackie Control for it.
        // Then it sends the display, the lights and the fader positions; commands that look at those need
        // them all (a light not yet sent reads as off). One of Stop and Play is always lit.
        if await surface.waitFor(.seconds(4), { $0.connected }) {
            _ = await surface.waitFor(.seconds(3)) { state in ["stop", "play"].contains { state.isLit(MCU.buttons[$0]!) } }
            // For the first 0.8 s Logic sends lights and faders at once but holds back changes to the
            // display: after a bank the strips would still carry the names of other tracks.
            try? await Task.sleep(for: .milliseconds(1200))
        }
        return nil
    }

    func stop() async {
        await surface.stop()
    }

    func healthCheck() async -> ChannelHealth {
        guard await surface.isRunning else {
            return .healthy(detail: "Port \(MCUSurface.portName) opens on the first logic_surface command")
        }
        let connected = await surface.state.connected
        return .healthy(detail: connected
            ? "Logic is connected as a Mackie Control on \(MCUSurface.portName)"
            : "Port \(MCUSurface.portName) is open; Logic has not connected yet")
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        if let failure = await ensureStarted() { return .error(failure) }
        if operation == "surface.status" { return .success(await statusJSON()) }
        guard await surface.state.connected else { return .error(Self.notConnected) }

        switch operation {
        case "surface.press":
            guard let name = params["button"], let note = MCU.buttons[name] else {
                return .error("Unknown button. Buttons: \(MCU.buttons.keys.sorted().joined(separator: ", "))")
            }
            return await pressAndReport(note)

        case "surface.strip":
            guard let strip = Self.strip(params), let kind = params["kind"].flatMap(MCU.StripButton.init(rawValue:)) else {
                return .error("strip needs strip (1-8) and kind (rec, solo, mute, select, vpot)")
            }
            return await pressAndReport(kind.note(strip: strip))

        case "surface.vpot":
            guard let strip = Self.strip(params), let ticks = params["ticks"].flatMap(Int.init), ticks != 0 else {
                return .error("vpot needs strip (1-8) and ticks (non-zero, + is clockwise)")
            }
            let before = await surface.state.row(1)
            await surface.turn(strip: strip, ticks: ticks)
            _ = await surface.waitForRow(1, changedFrom: before)
            return .success(await stripJSON(strip))

        case "surface.set_vpot":
            guard let strip = Self.strip(params), let target = params["value"].flatMap(Double.init) else {
                return .error("set_vpot needs strip (1-8) and value")
            }
            return await setVPot(strip: strip, target: target, label: "strip \(strip + 1)")

        case "surface.fader":
            guard let strip = params["strip"].flatMap(Int.init).map({ $0 - 1 }), (0...8).contains(strip),
                  let value = params["value"].flatMap(Double.init), (0...1).contains(value) else {
                return .error("fader needs strip (1-8, or 9 for master) and value (0.0-1.0 of the fader's travel)")
            }
            return await moveFader(strip: strip, value: value, label: "strip \(strip + 1)")

        case "surface.track_button":
            guard let track = params["track"].flatMap(Int.init),
                  let kind = params["kind"].flatMap(MCU.StripButton.init(rawValue:)), kind != .vpot,
                  let enabled = params["enabled"].flatMap(Bool.init) else {
                return .error("track_button needs track, kind (rec, solo, mute, select) and enabled")
            }
            switch await reveal(track: track, names: Self.names(params)) {
            case .failed(let message): return .error(message)
            case .strip(let strip): return await setButton(kind.note(strip: strip), on: enabled, track: track)
            }

        case "surface.pan":
            guard let track = params["track"].flatMap(Int.init), let value = params["value"].flatMap(Double.init) else {
                return .error("pan needs track and value (-64 to 63)")
            }
            switch await reveal(track: track, names: Self.names(params)) {
            case .failed(let message): return .error(message)
            case .strip(let strip): return await setVPot(strip: strip, target: value, label: "track \(track)")
            }

        case "surface.volume":
            guard let track = params["track"].flatMap(Int.init),
                  let value = params["value"].flatMap(Double.init), (0...1).contains(value) else {
                return .error("volume needs track and value (0.0-1.0 of the fader's travel)")
            }
            switch await reveal(track: track, names: Self.names(params)) {
            case .failed(let message): return .error(message)
            case .strip(let strip): return await moveFader(strip: strip, value: value, label: "track \(track)")
            }

        case "surface.plugins":
            guard let track = params["track"].flatMap(Int.init) else { return .error("plugins needs track") }
            if case .failed(let message) = await openSlots(track: track, names: Self.names(params)) { return .error(message) }
            let state = await surface.state
            let slots = (0..<MCU.stripCount).map { state.cell(row: 1, strip: $0) }
            return .success(Self.json([
                "track": track,
                "slots": slots.enumerated().map { entry -> [String: Any] in
                    ["slot": entry.offset + 1, "plugin": entry.element == "--" ? "" : entry.element]
                },
            ]))

        case "surface.insert_plugin":
            guard let track = params["track"].flatMap(Int.init), let slot = params["slot"].flatMap(Int.init),
                  (1...MCU.stripCount).contains(slot), let name = params["name"], !name.isEmpty else {
                return .error("insert_plugin needs track, slot (1-8) and name")
            }
            return await insertPlugin(track: track, slot: slot, name: name, names: Self.names(params))

        case "surface.params":
            guard let track = params["track"].flatMap(Int.init), let slot = params["slot"].flatMap(Int.init),
                  (1...MCU.stripCount).contains(slot) else {
                return .error("params needs track and slot (1-8)")
            }
            if case .failed(let message) = await openParams(track: track, slot: slot, names: Self.names(params)) {
                return .error(message)
            }
            let wanted = params["page"].flatMap(Int.init) ?? 1
            guard (1...pageCount).contains(wanted) else {
                return .error("The plug-in in slot \(slot) of track \(track) has \(pageCount) page(s) of parameters")
            }
            while pageShown < wanted {
                let before = pageShown
                guard let now = await turnPage("right"), now.page > before else {
                    return .error("Logic stayed on page \(before) of the plug-in's parameters")
                }
            }
            let page = Self.paramPage(await surface.state)
            return .success(Self.json([
                "track": track, "slot": slot, "page": pageShown, "pages": pageCount,
                "params": page.map { entry -> [String: Any] in
                    ["strip": entry.strip + 1, "name": entry.name, "value": entry.value]
                },
            ]))

        case "surface.set_param":
            guard let track = params["track"].flatMap(Int.init), let slot = params["slot"].flatMap(Int.init),
                  (1...MCU.stripCount).contains(slot), let parameter = params["param"], !parameter.isEmpty,
                  let value = params["value"], !value.isEmpty else {
                return .error("set_param needs track, slot (1-8), param and value")
            }
            return await setParam(track: track, slot: slot, parameter: parameter, value: value, names: Self.names(params))

        case "surface.automate":
            return await automate(params: params)

        default:
            return .error("Mackie Control does not handle \(operation)")
        }
    }

    // MARK: Plug-ins

    /// Show `track`'s eight insert slots on the eight strips: select the track, then Logic's
    /// plug-in assignment in channel-strip view (display "PL.", cells "Ins1Pl"...).
    private func openSlots(track: Int, names: [String]) async -> Lookup {
        switch await reveal(track: track, names: names) {
        case .failed(let message):
            return .failed(message)
        case .strip(let strip):
            let select = MCU.StripButton.select.note(strip: strip)
            if !(await surface.state.isLit(select)) {
                await surface.press(select)
                _ = await surface.waitFor(.milliseconds(800)) { $0.isLit(select) }
            }
        }
        guard let plugin = MCU.buttons["plugin"] else { return .failed("No plug-in button") }
        @Sendable func showsSlots(_ state: MCUSurfaceState) -> Bool {
            state.assignment.hasPrefix("PL") && state.cell(row: 0, strip: 0).hasPrefix("Ins")
        }
        for _ in 0..<4 {
            let state = await surface.state
            if showsSlots(state) { return .strip(0) }
            await surface.press(plugin)
            // Pressing again too early would go past the slot view.
            _ = await surface.waitFor(.milliseconds(800), { showsSlots($0) })
            _ = await surface.waitForDisplay(after: await surface.state.lcdRevision, timeout: .milliseconds(150))
        }
        let state = await surface.state
        return .failed("Logic did not show the insert slots of track \(track); the display reads \"\(state.row(0))\"")
    }

    /// Open the plug-in in `slot` of `track` for editing: push its V-Pot in the slot view.
    private func openParams(track: Int, slot: Int, names: [String]) async -> Lookup {
        if case .failed(let message) = await openSlots(track: track, names: names) { return .failed(message) }
        let strip = slot - 1
        let state = await surface.state
        let plugin = state.cell(row: 1, strip: strip)
        guard !plugin.isEmpty, plugin != "--" else {
            return .failed("Slot \(slot) of track \(track) is empty")
        }
        await surface.press(MCU.StripButton.vpot.note(strip: strip))
        // Logic may write the values well before the names, so the slot view's "Ins1Pl" can still stand there
        // after the display has changed and gone quiet. (Its message Insert 1 "Channel EQ (s/s)" starts with
        // "Ins" too and passes by itself.) Wait for the names themselves.
        guard await surface.waitFor(.seconds(5), { !$0.row(0).hasPrefix("Ins") }) else {
            return .failed("Logic did not open \(plugin) in slot \(slot) for editing")
        }
        // Logic comes back to the page last shown, so go to the first one.
        await waitOutNotice()
        pageShown = 1
        pageCount = 1
        for _ in 0..<64 {
            guard let now = await turnPage("left") else { break }
            pageCount = now.pages
            if now.page <= 1 { break }
        }
        return .strip(strip)
    }

    /// Parameters on the current page: each starts at a strip that shows a value, and its name
    /// may run over into the following cells ("Frequen" + "cy").
    private static func paramPage(_ state: MCUSurfaceState) -> [(strip: Int, name: String, value: String)] {
        let valued = (0..<MCU.stripCount).filter { !state.cell(row: 1, strip: $0).isEmpty }
        return valued.enumerated().map { index, strip in
            let next = index + 1 < valued.count ? valued[index + 1] : MCU.stripCount
            return (strip: strip,
                    name: state.span(row: 0, from: strip, cells: next - strip),
                    value: state.span(row: 1, from: strip, cells: next - strip))
        }
    }

    private func insertPlugin(track: Int, slot: Int, name: String, names: [String]) async -> ChannelResult {
        if case .failed(let message) = await openSlots(track: track, names: names) { return .error(message) }
        let strip = slot - 1
        let current = await surface.state.cell(row: 1, strip: strip)
        guard current.isEmpty || current == "--" else {
            return .error("Slot \(slot) of track \(track) already holds \(current); choose an empty slot")
        }
        var offered: [String] = []
        var quiet = 0   // turns in a row that changed nothing: Logic drops some, the list end drops all
        var repeats = 0
        for _ in 0..<1500 {
            let before = await surface.state
            await surface.turn(strip: strip, ticks: 1)
            guard await surface.waitForRow(1, changedFrom: before.row(1), timeout: .milliseconds(700)),
                  let shown = MCU.browsedPlugin(from: before.row(1), to: await surface.state.row(1), strip: strip),
                  !shown.name.isEmpty else {
                quiet += 1
                if quiet >= 4 { break }
                continue
            }
            quiet = 0
            if shown.name == "--" { break }  // back at the start of the list
            repeats = shown.label == offered.last ? repeats + 1 : 0
            if repeats >= 4 { break }
            if repeats == 0 { offered.append(shown.label) }
            if shown.matches(name) {
                let pushed = await surface.state.lcdRevision
                await surface.press(MCU.StripButton.vpot.note(strip: strip))
                _ = await surface.waitForDisplay(after: pushed)
                // Pushing can open the new plug-in's parameters at once; read the slot in the slot view.
                if case .failed(let message) = await openSlots(track: track, names: names) { return .error(message) }
                let now = await surface.state.cell(row: 1, strip: strip)
                guard !now.isEmpty, now != "--" else {
                    return .error("Chose \(shown.label) for slot \(slot) of track \(track), but the slot still shows \"\(now)\"")
                }
                return .success(Self.json(["track": track, "slot": slot, "plugin": shown.label, "shown": now]))
            }
        }
        // Leave the slot empty again: the list starts at "--".
        for _ in 0..<20 {
            if await surface.state.cell(row: 1, strip: strip) == "--" { break }
            let before = await surface.state.row(1)
            await surface.turn(strip: strip, ticks: -63)
            _ = await surface.waitForRow(1, changedFrom: before, timeout: .milliseconds(500))
        }
        // The list runs to hundreds of names: show only those that share a word with the one asked for.
        let words = name.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 3 }
        let near = offered.filter { item in words.contains { item.lowercased().contains($0) } }
        return .error("Logic's plug-in list (\(offered.count) names) has nothing named \(name)."
            + (near.isEmpty ? "" : " Similar: \(near.prefix(20).joined(separator: ", "))"))
    }

    private func setParam(track: Int, slot: Int, parameter: String, value: String, names: [String]) async -> ChannelResult {
        if case .failed(let message) = await openParams(track: track, slot: slot, names: names) { return .error(message) }
        var seen: [String] = []
        for _ in 0..<64 {
            let page = Self.paramPage(await surface.state)
            seen.append(contentsOf: page.map(\.name).filter { !seen.contains($0) })
            switch MCU.matchName(parameter, among: page.map(\.name)) {
            case .ambiguous(let names):
                return .error("\(parameter) could be any of \(names.joined(separator: ", ")) on this plug-in; give the name as shown")
            case .none:
                break
            case .found(let index):
                let match = page[index]
                let label = "\(match.name) (track \(track), slot \(slot))"
                if let number = MCU.number(in: value), MCU.number(in: match.value) != nil {
                    return await setVPot(strip: match.strip, target: number, label: label)
                }
                return await setVPotText(strip: match.strip, target: value, label: label)
            }
            let before = pageShown
            guard let next = await turnPage("right"), next.page > before else { break }
        }
        return .error("The plug-in in slot \(slot) of track \(track) has no parameter named \(parameter). Parameters seen: \(seen.joined(separator: ", "))")
    }

    /// Change the page of parameters: the cursor buttons left and right do it (up and down go to the next
    /// insert slot, channel_right and bank_right do nothing useful here). Logic answers with "Page 2/6"
    /// over the names, also when there is no further page; wait for it, then for the names to come back.
    private func turnPage(_ button: String) async -> (page: Int, pages: Int)? {
        guard let note = MCU.buttons[button] else { return nil }
        let revision = await surface.state.lcdRevision
        await surface.press(note)
        guard await surface.waitFor(.milliseconds(1200), { $0.lcdRevision != revision && MCU.page(in: $0.row(0)) != nil }) else { return nil }
        _ = await surface.waitForDisplay(after: revision)
        guard let shown = MCU.page(in: await surface.state.row(0)) else { return nil }
        pageShown = shown.page
        await waitOutNotice()
        return shown
    }

    private func waitOutNotice() async {
        _ = await surface.waitFor(.seconds(5)) { !MCU.hasNotice($0.row(0)) }
        _ = await surface.waitForDisplay(after: await surface.state.lcdRevision, timeout: .milliseconds(120))
    }

    /// For parameters shown as words (On/Off, a mode name): turn until the cell reads `target`.
    private func setVPotText(strip: Int, target: String, label: String) async -> ChannelResult {
        var seen: [String] = []
        for direction in [1, -1] {
            for _ in 0..<120 {
                let cell = await surface.state.span(row: 1, from: strip, cells: 2)
                if MCU.sameName(cell, target) {
                    return .success(Self.json(["target": label, "value": cell, "exact": true]))
                }
                if !seen.contains(cell) { seen.append(cell) }
                let before = await surface.state.row(1)
                await surface.turn(strip: strip, ticks: direction)
                guard await surface.waitForRow(1, changedFrom: before, timeout: .milliseconds(500)),
                      await surface.state.span(row: 1, from: strip, cells: 2) != cell else { break }
            }
        }
        return .error("\(label) never showed \"\(target)\". It showed: \(seen.joined(separator: ", "))")
    }

    // MARK: Parameters

    private static func strip(_ params: [String: String]) -> Int? {
        guard let strip = params["strip"].flatMap(Int.init), (1...MCU.stripCount).contains(strip) else { return nil }
        return strip - 1
    }

    static func names(_ params: [String: String]) -> [String] {
        (params["names"] ?? "").components(separatedBy: "\n")
    }

    // MARK: Actions

    private func pressAndReport(_ note: UInt8) async -> ChannelResult {
        let before = await surface.state.revision
        await surface.press(note)
        _ = await surface.waitFor(.milliseconds(400)) { $0.revision != before }
        try? await Task.sleep(for: .milliseconds(150))  // let Logic finish redrawing the display
        let state = await surface.state
        return .success(Self.json([
            "button": MCU.name(ofNote: note),
            "lit": state.isLit(note),
            "top": (0..<MCU.stripCount).map { state.cell(row: 0, strip: $0) },
            "bottom": (0..<MCU.stripCount).map { state.cell(row: 1, strip: $0) },
            "assignment": state.assignment,
        ]))
    }

    private func setButton(_ note: UInt8, on enabled: Bool, track: Int) async -> ChannelResult {
        let reply = { (changed: Bool) in
            ChannelResult.success(Self.json(["track": track, "button": MCU.name(ofNote: note), "on": enabled, "changed": changed]))
        }
        if await surface.state.isLit(note) == enabled { return reply(false) }
        await surface.press(note)
        // Turning off waits out the blink hold, since Logic blinks the REC light of an armed track.
        if await surface.waitFor(.milliseconds(2500), { $0.isLit(note) == enabled }) { return reply(true) }
        return .error("Pressed \(MCU.name(ofNote: note)) for track \(track) but Logic's light shows it \(enabled ? "off" : "on")")
    }

    private func moveFader(strip: Int, value: Double, label: String) async -> ChannelResult {
        let before = await surface.state.faderRevision
        await surface.moveFader(strip: strip, to: value)
        let answered = await surface.waitFor(.milliseconds(600)) { $0.faderRevision != before }
        try? await Task.sleep(for: .milliseconds(100))
        let reading = await surface.state.fader(strip)
        guard answered else {
            return .unverified(Self.json(["target": label, "value": value, "note": "Logic sent no fader position back"]))
        }
        return .success(Self.json(["target": label, "value": (reading * 1000).rounded() / 1000]))
    }

    /// Turn a V-Pot until the value under it on Logic's display equals `target`. Works for any
    /// parameter the bottom row shows as a number: pan, sends, plug-in parameters.
    private func setVPot(strip: Int, target: Double, label: String) async -> ChannelResult {
        var perTick: Double?
        var closest: (value: Double, distance: Double)?
        var lastDirection = 0
        var reversals = 0
        var stuck = 0
        for _ in 0..<80 {
            let cell = await surface.state.cell(row: 1, strip: strip)
            guard let current = MCU.number(in: cell) else {
                return .error("\(label) shows \"\(cell)\" under its V-Pot, which is not a number")
            }
            let distance = abs(target - current)
            if closest == nil || distance < closest!.distance { closest = (current, distance) }
            if distance < 1e-9 {
                return .success(Self.json(["target": label, "value": current, "shown": cell, "exact": true]))
            }
            let direction = target > current ? 1 : -1
            if lastDirection != 0, direction != lastDirection { reversals += 1 }
            if reversals >= 3 || stuck >= 3 { break }
            lastDirection = direction
            var ticks = direction
            if let perTick, perTick > 0 {
                ticks = direction * min(max(Int((distance / perTick).rounded(.down)), 1), 15)
            }
            let before = await surface.state.row(1)
            await surface.turn(strip: strip, ticks: ticks)
            _ = await surface.waitForRow(1, changedFrom: before, timeout: .milliseconds(500))
            let after = await surface.state.cell(row: 1, strip: strip)
            if let moved = MCU.number(in: after), moved != current {
                perTick = abs(moved - current) / Double(abs(ticks))
                stuck = 0
            } else {
                stuck += 1
            }
        }
        // The search ends on whichever side of the target it last stepped to; go back to the closest value seen.
        for _ in 0..<6 {
            guard let closest, let current = MCU.number(in: await surface.state.cell(row: 1, strip: strip)),
                  abs(target - current) > closest.distance + 1e-9 else { break }
            let before = await surface.state.row(1)
            await surface.turn(strip: strip, ticks: closest.value > current ? 1 : -1)
            _ = await surface.waitForRow(1, changedFrom: before, timeout: .milliseconds(500))
        }
        let shown = await surface.state.cell(row: 1, strip: strip)
        guard let value = MCU.number(in: shown) else {
            return .error("\(label) shows \"\(shown)\" under its V-Pot, which is not a number")
        }
        return .success(Self.json([
            "target": label, "value": value, "shown": shown, "exact": false,
            "note": "Logic's steps do not land exactly on \(target); this is the closest it showed",
        ]))
    }

    enum Lookup {
        case strip(Int)
        case failed(String)
    }

    /// Bank Logic's surface until `track` is on one of the eight strips. Which tracks are shown
    /// is read from the names on the display, so it holds however Logic clamps the last bank.
    func reveal(track: Int, names: [String]) async -> Lookup {
        guard names.indices.contains(track) else {
            return .failed("Track \(track) does not exist; Logic has \(names.count) tracks")
        }
        // Pan mode keeps the track names on the top row of the display.
        if let pan = MCU.buttons["pan"], !(await surface.state.isLit(pan)) {
            let before = await surface.state.lcdRevision
            await surface.press(pan)
            _ = await surface.waitForDisplay(after: before)
        }
        for _ in 0..<(names.count + 4) {
            var state = await surface.state
            var shown = (0..<MCU.stripCount).map { state.cell(row: 0, strip: $0) }
            var found = MCU.bankOffset(stripNames: shown, trackNames: names)
            // Logic covers names with a message for a moment ("Pan/Surround parameter: Pan");
            // wait for it to restore them.
            var waited = 0
            while found == nil, waited < 30 {
                try? await Task.sleep(for: .milliseconds(150))
                waited += 1
                state = await surface.state
                shown = (0..<MCU.stripCount).map { state.cell(row: 0, strip: $0) }
                found = MCU.bankOffset(stripNames: shown, trackNames: names)
            }
            if found == nil { found = MCU.bankOffset(stripNames: shown, trackNames: names, allowing: 1) }
            guard let offset = found else {
                return .failed("Cannot tell which tracks the surface shows. Its names read \(shown); Logic's tracks are \(names)")
            }
            if (offset..<offset + MCU.stripCount).contains(track) { return .strip(track - offset) }
            let button: String
            if track >= offset + MCU.stripCount {
                button = track - offset >= 2 * MCU.stripCount - 1 ? "bank_right" : "channel_right"
            } else {
                button = offset - track >= MCU.stripCount ? "bank_left" : "channel_left"
            }
            guard let note = MCU.buttons[button] else { break }
            let shownRow = state.row(0)
            await surface.press(note)
            // Lights and faders move at once, the names may come later: wait for the names themselves.
            _ = await surface.waitForRow(0, changedFrom: shownRow, timeout: .seconds(2))
            let after = await surface.state
            let moved = (0..<MCU.stripCount).map { after.cell(row: 0, strip: $0) }
            if moved == shown {
                return .failed("""
                    Logic did not move the surface to track \(track); the strips still show \(shown). \
                    This happens when Control Surfaces > Setup has several Mackie Controls side by side: \
                    Logic spreads the tracks across all of them and this one (port \(MCUSurface.portName)) \
                    only gets the first eight. Remove the other Mackie Controls so this is the only one.
                    """)
            }
        }
        return .failed("Could not bring track \(track) onto the surface's strips")
    }

    // MARK: Reports

    private func stripJSON(_ strip: Int) async -> String {
        let state = await surface.state
        let ring = MCU.ring(state.rings[strip])
        return Self.json([
            "strip": strip + 1,
            "name": state.cell(row: 0, strip: strip),
            "value": state.cell(row: 1, strip: strip),
            "ring": ring.position,
        ])
    }

    private func statusJSON() async -> String {
        let state = await surface.state
        let strips: [[String: Any]] = (0..<MCU.stripCount).map { strip in
            [
                "strip": strip + 1,
                "top": state.cell(row: 0, strip: strip),
                "bottom": state.cell(row: 1, strip: strip),
                "rec": state.isLit(MCU.StripButton.rec.note(strip: strip)),
                "solo": state.isLit(MCU.StripButton.solo.note(strip: strip)),
                "mute": state.isLit(MCU.StripButton.mute.note(strip: strip)),
                "select": state.isLit(MCU.StripButton.select.note(strip: strip)),
                "fader": (state.fader(strip) * 1000).rounded() / 1000,
                "ring": MCU.ring(state.rings[strip]).position,
            ]
        }
        return Self.json([
            "port": MCUSurface.portName,
            "connected": state.connected,
            "help": state.connected ? "" : Self.notConnected,
            "top_row": state.row(0),
            "bottom_row": state.row(1),
            "strips": strips,
            "master_fader": (state.fader(8) * 1000).rounded() / 1000,
            "lit": state.litButtons,
            "assignment": state.assignment,
            "timecode": state.timecode,
        ])
    }

    static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
