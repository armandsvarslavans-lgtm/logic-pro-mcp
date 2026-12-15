import Foundation

/// Controls Logic Pro as a Mackie Control surface. Logic answers every change on the same
/// port (display text, LEDs, fader positions), so each command here reads its result back
/// from Logic itself, works with Logic in the background and needs no clicks.
actor MackieChannel: Channel {
    nonisolated let id: ChannelID = .mackie
    private let surface: MCUSurface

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
        _ = await surface.waitFor(.seconds(4)) { $0.connected }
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
            let before = await surface.state.lcdRevision
            await surface.turn(strip: strip, ticks: ticks)
            _ = await surface.waitForDisplay(after: before)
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

        default:
            return .error("Mackie Control does not handle \(operation)")
        }
    }

    // MARK: Parameters

    private static func strip(_ params: [String: String]) -> Int? {
        guard let strip = params["strip"].flatMap(Int.init), (1...MCU.stripCount).contains(strip) else { return nil }
        return strip - 1
    }

    private static func names(_ params: [String: String]) -> [String] {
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
            let before = await surface.state.lcdRevision
            await surface.turn(strip: strip, ticks: ticks)
            _ = await surface.waitForDisplay(after: before, timeout: .milliseconds(400))
            let after = await surface.state.cell(row: 1, strip: strip)
            if let moved = MCU.number(in: after), moved != current {
                perTick = abs(moved - current) / Double(abs(ticks))
                stuck = 0
            } else {
                stuck += 1
            }
        }
        let shown = await surface.state.cell(row: 1, strip: strip)
        return .success(Self.json([
            "target": label, "value": closest?.value ?? 0, "shown": shown, "exact": false,
            "note": "Logic's steps do not land exactly on \(target); this is the closest it showed",
        ]))
    }

    private enum Lookup {
        case strip(Int)
        case failed(String)
    }

    /// Bank Logic's surface until `track` is on one of the eight strips. Which tracks are shown
    /// is read from the names on the display, so it holds however Logic clamps the last bank.
    private func reveal(track: Int, names: [String]) async -> Lookup {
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
            if found == nil {
                // A name may be covered by a parameter name for a moment; wait for Logic to restore it.
                _ = await surface.waitForDisplay(after: state.lcdRevision, timeout: .milliseconds(2500))
                state = await surface.state
                shown = (0..<MCU.stripCount).map { state.cell(row: 0, strip: $0) }
                found = MCU.bankOffset(stripNames: shown, trackNames: names)
                    ?? MCU.bankOffset(stripNames: shown, trackNames: names, allowing: 1)
            }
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
            await surface.press(note)
            _ = await surface.waitForDisplay(after: state.lcdRevision)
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

    private static func json(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text
    }
}
