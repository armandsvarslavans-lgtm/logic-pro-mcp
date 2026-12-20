import Foundation

// MARK: - Recording automation (logic_surface automate)

extension MackieChannel {
    private static let beatsLight: UInt8 = 0x72
    private static let modes = ["read", "write", "trim", "touch", "latch"]

    /// Record volume or pan moves on a track: Logic plays the section while the fader follows the curve by
    /// Logic's own position display, in Latch mode (the last value stays) or Touch (the old values return).
    /// Then the playhead goes to every point and Logic's fader is read back. Works with Logic in the background.
    func automate(params: [String: String]) async -> ChannelResult {
        guard let track = params["track"].flatMap(Int.init), let curve = params["points"].flatMap(MCUAutomationCurve.init(text:)),
              let meter = params["meter"].flatMap({ MCUMeter($0) }), let kind = params["param"], ["volume", "pan"].contains(kind) else {
            return .error("automate needs track, param (volume or pan), points and meter")
        }
        let tempo = params["tempo"].flatMap(Double.init)
        let returns = params["after"] == "return"

        // Remember how the surface and Logic stood, and put it back whatever happens.
        if await isOn("play") {
            await tap("stop")
            guard await surface.waitFor(.seconds(2), { !$0.isLit(MCU.buttons["play"]!) }) else { return .error("Logic is playing and did not stop") }
        }
        let cycle = await isOn("cycle")
        let smpte = !(await surface.state.isLit(Self.beatsLight))
        let flipped = await isOn("flip")
        if cycle { await tap("cycle") }
        if smpte { await tap("smpte_beats") }
        let playhead = await settledPosition(meter)
        let result = await automate(track: track, kind: kind, curve: curve, meter: meter, tempo: tempo, returns: returns, names: Self.names(params))
        if await isOn("scrub") { await scrub(false) }
        _ = await set("flip", flipped)
        if let playhead { _ = await locate(playhead.rounded(.down), meter) }
        if smpte { await tap("smpte_beats") }
        if cycle { await tap("cycle") }
        return result
    }

    private func automate(track: Int, kind: String, curve: MCUAutomationCurve, meter: MCUMeter, tempo: Double?, returns: Bool, names: [String]) async -> ChannelResult {
        guard await settledPosition(meter) != nil else {
            return .error("Logic's position display reads \"\(await surface.state.timecode)\", not bars and beats; nothing was changed")
        }
        let strip: Int
        switch await reveal(track: track, names: names) {
        case .failed(let message): return .error(message)
        case .strip(let found): strip = found
        }
        // Moving a fader moves every selected track's, and the mode buttons set the selected tracks'.
        // After a bank, Logic moves the selection on the first Select press but leaves the mode buttons on
        // the track before it; a Select on a track that is already selected does not move them either. So
        // select another strip first: the second change of selection takes the mode buttons along.
        let select = MCU.StripButton.select.note(strip: strip)
        let state = await surface.state
        let name = state.cell(row: 0, strip: strip)
        let lit = Set((0..<MCU.stripCount).filter { state.isLit(MCU.StripButton.select.note(strip: $0)) })
        if let detour = MCU.selectionDetour(to: strip, selected: lit) {
            let other = MCU.StripButton.select.note(strip: detour)
            await surface.press(other)
            guard await surface.waitFor(.seconds(2), { $0.isLit(other) && !$0.isLit(select) }) else {
                return .error("Logic did not follow the surface's Select buttons; nothing was recorded")
            }
            try? await Task.sleep(for: .milliseconds(200))
        }
        await surface.press(select)
        guard await surface.waitFor(.seconds(1), { state in
            state.isLit(select) && (0..<MCU.stripCount).allSatisfy { $0 == strip || !state.isLit(MCU.StripButton.select.note(strip: $0)) }
        }) else { return .error("Could not select only track \(track); nothing was recorded") }
        try? await Task.sleep(for: .milliseconds(200))
        let oldMode = await currentMode()
        guard await set("flip", kind == "pan") else { return .error("Logic did not put \(kind) on the faders; nothing was recorded") }

        let oldTravel = await surface.state.fader(strip)
        // Start up to a bar early, so playback runs steadily when the first point comes.
        let from = max(1, (curve.start - 0.5).rounded(.down))
        guard await locate(from, meter) else { return .error("Could not move the playhead to bar \(Int(from)); nothing was recorded") }
        // Recording on the wrong track would overwrite its automation: read the strip's name once more.
        guard await surface.waitFor(.seconds(3), { $0.cell(row: 0, strip: strip) == name && $0.isLit(select) }) else {
            return .error("The surface no longer shows track \(track) where it was, or Logic selected another track; nothing was recorded")
        }
        guard await setMode(returns ? "touch" : "latch") else {
            _ = await setMode(oldMode ?? "read")
            return .error("Logic did not switch track \(track) to \(returns ? "Touch" : "Latch"); nothing was recorded")
        }
        let problem = await ride(strip: strip, curve: curve, meter: meter, tempo: tempo, returns: returns, from: from)
        // Automation only plays in a reading mode, so leave the track in Read.
        let reading = await setMode("read")
        if let problem { return .error("\(problem) Part of the move may be recorded on track \(track); Edit > Undo in Logic takes it back.") }
        guard reading else { return .error("The move was recorded, but track \(track) did not go back to Read mode") }

        // Read back: with the playhead on a bar, Logic sets the fader to what the automation says there.
        var rows: [[String: Any]] = []
        var worst = 0.0
        var read: [Double] = []
        for bar in curve.checks() {
            guard await locate(bar, meter) else { return .error("The move was recorded, but the playhead did not go to bar \(Self.short(bar)) to check it") }
            try? await Task.sleep(for: .milliseconds(250))
            let wanted = curve.travel(at: bar), shown = await surface.state.fader(strip)
            worst = max(worst, abs(wanted - shown))
            read.append(shown)
            rows.append(["bar": Self.short(bar), "wanted": Self.value(wanted, kind), "logic": Self.value(shown, kind)])
        }
        var reply: [String: Any] = ["track": track, "param": kind, "checked": rows, "mode": "read", "after": returns ? "return" : "hold"]
        if let oldMode, oldMode != "read" { reply["note"] = "The track was in \(oldMode) mode before; it is in Read now so the automation plays" }
        if worst > 0.05, curve.missing(in: read) {
            // The moves only turned the fader; leave it where it was.
            await surface.moveFader(strip: strip, to: oldTravel)
            return .error("Nothing was recorded on track \(track): Logic's fader stays at \(Self.value(read[0], kind)) all along the curve. The fader is back at \(Self.value(oldTravel, kind)).")
        }
        guard worst <= 0.05 else { return .error("Recorded, but Logic's fader does not follow the curve closely: \(Self.json(reply)). Edit > Undo in Logic takes it back.") }
        return .success(Self.json(reply))
    }

    /// Play from the playhead and move the fader along the curve. Returns what went wrong, if anything.
    private func ride(strip: Int, curve: MCUAutomationCurve, meter: MCUMeter, tempo: Double?, returns: Bool, from: Double) async -> String? {
        let touch = MCU.faderTouchBase + UInt8(strip)
        var touched = false
        var sent: [UInt8] = []
        func move(_ travel: Double) async {
            // Logic rounds a position down to its own steps (12 to 56 wide): aim just above the step.
            let message = MCU.fader(strip: strip, value: travel > 0 ? travel + 6 / 16383 : 0)
            if !touched { await surface.send(MCU.press(touch)); touched = true }
            if message != sent { await surface.send(message); sent = message }
        }
        func finish(_ problem: String?) async -> String? {
            // Touch falls back to the old values once the fader is let go; Latch writes on until the stop.
            if returns, touched { await surface.send(MCU.release(touch)); try? await Task.sleep(for: .milliseconds(150)) }
            if await isOn("play") { await tap("stop") }
            let stopped = await surface.waitFor(.seconds(2)) { !$0.isLit(MCU.buttons["play"]!) }
            if !returns, touched { await surface.send(MCU.release(touch)) }
            try? await Task.sleep(for: .milliseconds(200))
            return problem ?? (stopped ? nil : "Logic did not stop playing.")
        }

        // From the very start of the song there is no run-up: put the fader there first, then let go, so
        // that touching it once Logic plays writes this level (an unmoved, held fader writes nothing).
        if curve.start <= from {
            await move(curve.points[0].travel)
            try? await Task.sleep(for: .milliseconds(100))
            await surface.send(MCU.release(touch))
            (touched, sent) = (false, [])
            try? await Task.sleep(for: .milliseconds(100))
        }
        // Only positions that come after Play count; the one standing there may be many seconds old.
        var seen = await surface.state.timecode
        await tap("play")
        guard await surface.waitFor(.seconds(2), { $0.isLit(MCU.buttons["play"]!) }) else { return await finish("Logic did not start playing.") }

        // Logic sends the position about 30 times a second; in between it is worked out from the tempo.
        let rate = tempo.map { 1 / meter.barSeconds(tempo: $0) } ?? 0
        var anchor = (bar: from, at: ContinuousClock.now)
        while true {
            if Task.isCancelled { return await finish("Cancelled.") }
            let state = await surface.state, now = ContinuousClock.now
            // Digits arrive one by one; take them once they have settled.
            if state.timecode != seen, now - state.digitsAt >= .milliseconds(3) {
                seen = state.timecode
                if let bar = meter.bars(timecode: seen) { anchor = (bar, state.digitsAt) }
            }
            let silence = Self.seconds(now - anchor.at)
            if silence > 2 { return await finish("Logic stopped sending its position at bar \(Self.short(anchor.bar)).") }
            if !state.isLit(MCU.buttons["play"]!) { return await finish("Playback stopped at bar \(Self.short(anchor.bar)), before the end of the move.") }
            // Moves reach the song about 15 ms late, so send them that much early; the first level 15 ms
            // more, so it stands on the first point and not just after it.
            let bar = anchor.bar + (min(silence, 0.1) + 0.015) * rate
            if bar >= curve.start - 0.015 * rate { await move(curve.travel(at: bar)) }
            if bar >= curve.end { break }
            try? await Task.sleep(for: .milliseconds(5))
        }
        await move(curve.points[curve.points.count - 1].travel)
        try? await Task.sleep(for: .milliseconds(60))
        return await finish(nil)
    }

    // MARK: Playhead

    /// The playhead in bars once Logic has finished writing its digits; nil when it shows time code.
    private func settledPosition(_ meter: MCUMeter) async -> Double? {
        _ = await surface.waitFor(.milliseconds(500)) { ContinuousClock.now - $0.digitsAt > .milliseconds(60) }
        return meter.bars(timecode: await surface.state.timecode)
    }

    /// Move the playhead with the jog wheel: one step is a bar (from inside a bar, to the next line). In
    /// scrub mode a step is 30 ticks, and a faster turn moves one to two times as many steps as it says.
    private func locate(_ bar: Double, _ meter: MCUMeter) async -> Bool {
        let whole = bar.rounded(.down)
        for _ in 0..<12 {
            guard let here = await settledPosition(meter) else { return false }
            if abs(here - whole) < 1e-6 { break }
            let steps = here > whole ? Int((here - whole).rounded(.up)) : Int(whole - here.rounded(.down))
            await jog(here > whole ? -steps : steps, meter)
        }
        guard let here = await settledPosition(meter), abs(here - whole) < 1e-6 else { return false }
        guard (bar - whole) * meter.ticksPerBar > 15 else { return true }
        guard await scrub(true) else { return false }
        var off = Double.infinity
        for _ in 0..<40 {
            guard let here = await settledPosition(meter) else { break }
            off = (bar - here) * meter.ticksPerBar
            let steps = Int((abs(off) / 30).rounded())
            if steps == 0 { break }
            let turn = UInt8(min(steps <= 4 ? steps : steps / 2, 63))
            let before = await surface.state.timecode
            await surface.send([0xB0, 0x3C, off < 0 ? 0x40 | turn : turn])
            _ = await surface.waitFor(.milliseconds(400)) { $0.timecode != before }
        }
        return await scrub(false) && abs(off) <= 16
    }

    private func jog(_ steps: Int, _ meter: MCUMeter) async {
        for _ in 0..<abs(steps) {
            let before = await surface.state.timecode
            await surface.send([0xB0, 0x3C, steps < 0 ? 0x41 : 0x01])
            guard await surface.waitFor(.milliseconds(400), { $0.timecode != before }) else { return }
            _ = await settledJog()
        }
    }

    private func settledJog() async -> Bool {
        await surface.waitFor(.milliseconds(100)) { ContinuousClock.now - $0.digitsAt > .milliseconds(8) }
    }

    /// The scrub button steps through more than two states; press until its light is as wanted.
    @discardableResult
    private func scrub(_ on: Bool) async -> Bool {
        for _ in 0..<3 {
            if await isOn("scrub") == on { return true }
            await tap("scrub")
            try? await Task.sleep(for: .milliseconds(200))
        }
        return await isOn("scrub") == on
    }

    // MARK: Buttons

    private func isOn(_ button: String) async -> Bool { await surface.state.isLit(MCU.buttons[button]!) }
    private func tap(_ button: String) async {
        await surface.press(MCU.buttons[button]!)
        try? await Task.sleep(for: .milliseconds(80))
    }

    private func set(_ button: String, _ on: Bool) async -> Bool {
        if await isOn(button) == on { return true }
        await tap(button)
        let done = await surface.waitFor(.seconds(1)) { $0.isLit(MCU.buttons[button]!) == on }
        try? await Task.sleep(for: .milliseconds(250))  // Logic then sends every fader's new position
        return done
    }

    private func currentMode() async -> String? {
        let state = await surface.state
        return Self.modes.first { state.isLit(MCU.buttons[$0]!) }
    }

    private func setMode(_ mode: String) async -> Bool {
        if await currentMode() != mode { await tap(mode) }
        return await surface.waitFor(.seconds(1)) { $0.isLit(MCU.buttons[mode]!) }
    }

    // MARK: Text

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func short(_ bar: Double) -> String { String(format: "%g", (bar * 1000).rounded() / 1000) }

    private static func value(_ travel: Double, _ kind: String) -> String {
        if kind == "pan" { return String(Int((travel * 127).rounded()) - 64) }
        let db = MCUFaderScale.db(travel: travel)
        return db == -.infinity ? "-inf dB" : String(format: "%.1f dB", db)
    }
}
