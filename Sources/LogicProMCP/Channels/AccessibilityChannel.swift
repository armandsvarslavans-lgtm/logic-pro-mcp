import ApplicationServices
import CoreGraphics
import Foundation

/// Channel that reads and mutates Logic Pro state via the macOS Accessibility API.
/// Primary channel for state queries (transport, tracks, mixer) and UI mutations
/// (clicking mute/solo buttons, reading fader values, etc.)
actor AccessibilityChannel: Channel {
    let id: ChannelID = .accessibility

    func start() async throws {
        // Verify AX trust. If not trusted, the process needs to be added to
        // System Preferences > Privacy & Security > Accessibility.
        let trusted = PermissionChecker.checkAccessibility()
        guard trusted else {
            throw AccessibilityError.notTrusted
        }
        guard ProcessUtils.isLogicProRunning else {
            Log.warn("Logic Pro not running at AX channel start", subsystem: "ax")
            return
        }
        Log.info("Accessibility channel started", subsystem: "ax")
    }

    func stop() async {
        Log.info("Accessibility channel stopped", subsystem: "ax")
    }

    func execute(operation: String, params: [String: String]) async -> ChannelResult {
        guard ProcessUtils.isLogicProRunning else {
            return .error("Logic Pro is not running")
        }

        switch operation {
        // MARK: - Transport reads
        case "transport.get_meter":
            // "4/4 150": the control bar's time signature and tempo at the playhead.
            guard let window = AXLogicProElements.mainWindow(), let meter = AXLogicProElements.timeSignature(in: window) else {
                return .error("Cannot read the time signature from Logic's control bar")
            }
            let tempo = AXLogicProElements.findTempoSlider(in: window).flatMap(AXSteppedSlider.rawValue)
            return .success(meter + (tempo.map { " \($0)" } ?? ""))
        case "transport.get_state":
            return getTransportState()

        // MARK: - Transport mutations
        case "transport.toggle_cycle":
            return toggleTransportButton(named: "Cycle")
        case "transport.toggle_metronome":
            return toggleTransportButton(named: "Metronome")
        case "transport.set_tempo":
            return setTempo(params: params)
        case "transport.play":
            return setTransport(button: "Play", what: "Playback")
        case "transport.record":
            return setTransport(button: "Record", what: "Recording")
        case "transport.stop":
            return setTransport(button: "Stop", what: "Playback")

        // MARK: - Track reads
        case "track.get_tracks":
            return getTracks()
        case "track.get_selected":
            return getSelectedTrack()

        // MARK: - Track mutations
        case "track.select":
            return await selectTrack(params: params)
        case "track.select_for_paste":
            return await selectTrackForPaste(params: params)
        case "track.set_mute":
            return await setTrackToggle(params: params, button: "Mute", stateKey: "muted")
        case "track.set_solo":
            return await setTrackToggle(params: params, button: "Solo", stateKey: "soloed")
        case "track.set_arm":
            return await setTrackToggle(params: params, button: "Record", stateKey: "armed")
        case "track.set_arm_many":
            return await setArmMany(params: params)
        case "track.rename":
            return await renameTrack(params: params)
        case "track.set_color":
            return await setTrackColor(params: params)
        case "track.create_stack":
            return await createTrackStack(params: params)
        case "track.flatten_stack":
            return await flattenTrackStack(params: params)
        case "track.get_stack_kind":
            return await getStackKind(params: params)
        case "track.close_stacks":
            return await closeStacks()

        // MARK: - Mixer reads
        case "mixer.get_state":
            return getMixerState()
        case "mixer.get_channel_strip":
            return getChannelStrip(params: params)

        // MARK: - Mixer mutations
        case "mixer.set_volume":
            return setMixerValue(params: params, target: .volume)
        case "mixer.set_pan":
            return setMixerValue(params: params, target: .pan)
        case "mixer.set_master_volume":
            return setMasterVolume(params: params)
        case "mixer.set_send":
            return .error("Send adjustment not yet implemented via AX")
        case "mixer.set_input":
            return await setStripIO(params: params, slot: .input)
        case "mixer.set_output":
            return await setStripIO(params: params, slot: .output)
        case "mixer.load_plugin":
            return await loadPlugin(params: params)
        case "mixer.plugin_setting":
            return await pluginSetting(params: params)
        case "mixer.slot_plugin":
            return await slotPlugin(params: params)
        case "mixer.toggle_eq":
            return .error("EQ toggle not yet implemented via AX")
        case "mixer.reset_strip":
            return .error("Strip reset not yet implemented via AX")

        // MARK: - Navigation
        case "nav.menu":
            return await pressMenuPath(params: params)
        case "system.ax_dump":
            return dumpAX(params: params)
        case "nav.get_markers":
            return .error("Marker reading not yet implemented via AX")
        case "nav.rename_marker":
            return .error("Marker renaming not yet implemented via AX")

        // MARK: - Project
        case "project.get_info":
            return getProjectInfo()
        case "project.open_midi":
            return await openMIDIFile(params: params)

        // MARK: - Regions
        case "region.snapshot":
            return Self.arrangeSnapshot()
        case "window.focus_tracks":
            return await Self.focusTracksPane()
        case "region.get_regions":
            return regionMap()
        case "region.select":
            return await setRegionSelection(params: params)
        case "window.dialog":
            return await Self.dialog(params: params)
        case "region.split_notes":
            return await Self.answerSplitNotes(params: params)
        case "region.quantize":
            return await Self.quantizeRegions(params: params)
        case "region.bounce_sheet":
            return await Self.bounceSheet(params: params)
        case "region.loop", "region.set_name", "region.move", "region.resize":
            return .error("Region operations not yet implemented via AX")

        // MARK: - Plugins
        case "plugin.list", "plugin.insert", "plugin.bypass", "plugin.remove":
            return .error("Plugin operations not yet implemented via AX")

        // MARK: - Automation
        case "automation.get_mode":
            return .error("Automation mode reading not yet implemented via AX")
        case "automation.set_mode":
            return .error("Automation mode setting not yet implemented via AX")

        default:
            return .error("Unsupported AX operation: \(operation)")
        }
    }

    func healthCheck() async -> ChannelHealth {
        guard PermissionChecker.checkAccessibility() else {
            return .unavailable("Accessibility not trusted — add this process in System Preferences")
        }
        guard ProcessUtils.isLogicProRunning else {
            return .unavailable("Logic Pro is not running")
        }
        // Quick smoke test: can we reach the app root?
        guard AXLogicProElements.appRoot() != nil else {
            return .unavailable("Cannot access Logic Pro AX element")
        }
        return .healthy(detail: "AX connected to Logic Pro")
    }

    // MARK: - Transport

    private func getTransportState() -> ChannelResult {
        guard let transport = AXLogicProElements.getTransportBar() else {
            return .error("Cannot locate transport bar")
        }
        let state = AXValueExtractors.extractTransportState(from: transport)
        return encodeResult(state)
    }

    private func setTransport(button name: String, what: String) -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow(),
              !AXLogicProElements.transportContainers(in: window).isEmpty else {
            return .error("Cannot locate Logic's transport bar")
        }
        let stopping = name == "Stop"
        let outcome = TransportSwitch.set(
            !stopping,
            read: {
                guard AXLogicProElements.isMainWindow(window) else { return nil }
                if !stopping { return AXLogicProElements.transportToggleIsOn(name, in: window) }
                return TransportSwitch.active(
                    play: AXLogicProElements.transportToggleIsOn("Play", in: window),
                    record: AXLogicProElements.transportToggleIsOn("Record", in: window)
                )
            },
            press: {
                let button = stopping
                    ? AXLogicProElements.findStopButton(in: window)
                    : AXLogicProElements.findTransportButton(named: name, window: window)
                guard let button, AXLogicProElements.isMainWindow(window) else { return false }
                return AXLogicProElements.pressTransportButton(button)
            }
        )
        guard AXLogicProElements.isMainWindow(window) else {
            return .terminalError("Logic's main window changed. Check the transport before retrying.")
        }
        return TransportSwitch.result(outcome, what: what, target: !stopping)
    }

    private func toggleTransportButton(named name: String) -> ChannelResult {
        guard let button = AXLogicProElements.findTransportButton(named: name) else {
            return .error("Cannot find transport button: \(name)")
        }
        guard AXHelpers.performAction(button, kAXPressAction) else {
            return .error("Failed to press transport button: \(name)")
        }
        return .success("{\"toggled\":\"\(name)\"}")
    }

    private func setTempo(params: [String: String]) -> ChannelResult {
        guard let target = TempoStepper.target(from: params) else {
            return .error("Missing or invalid 'bpm' parameter")
        }
        guard let window = AXLogicProElements.mainWindow() else {
            return .error("Cannot locate Logic's project window")
        }
        if let slider = AXLogicProElements.findTempoSlider(in: window) {
            let control = AXSteppedSlider.control(
                find: { AXLogicProElements.findTempoSlider(in: window) },
                range: AXSteppedSlider.range(of: slider) ?? 5...990
            )
            return TempoStepper.result(TempoStepper.drive(to: target, control: control), target: target)
        }
        // Older Logic: an editable tempo text field.
        guard AXLogicProElements.isMainWindow(window),
              let transport = AXLogicProElements.transportContainers(in: window).first else {
            return .error("Cannot locate Logic's transport bar")
        }
        let texts = AXHelpers.findAllDescendants(of: transport, role: kAXTextFieldRole, maxDepth: 4)
        for field in texts {
            let desc = AXHelpers.getDescription(field)?.lowercased() ?? ""
            guard desc.contains("tempo") || desc.contains("bpm") else { continue }
            let text = TempoStepper.format(target)
            AXHelpers.setAttribute(field, kAXValueAttribute, text as CFTypeRef)
            AXHelpers.performAction(field, kAXConfirmAction)
            Thread.sleep(forTimeInterval: ServerConfig.verifyAfterWriteDelay)
            let raw = AXHelpers.getValue(field)
            let shown = (raw as? NSNumber)?.doubleValue
                ?? (raw as? String).flatMap { Double($0.trimmingCharacters(in: .whitespaces)) }
            if let shown, abs(shown - target) <= TempoStepper.policy.tolerance {
                return .success("Tempo set to \(text) BPM (read back from Logic)")
            }
            let seen = shown.map { "\(TempoStepper.format($0)) BPM" } ?? "nothing readable"
            return .error("Wrote \(text) BPM to Logic's tempo field, but it shows \(seen)")
        }
        return .error("Cannot locate Logic's tempo control")
    }

    // MARK: - Tracks

    private func getTracks() -> ChannelResult {
        let headers = AXLogicProElements.allTrackHeaders()
        if headers.isEmpty {
            return .error("No track headers found — is a project open?")
        }
        let tracks = headers.enumerated().map { index, header in
            AXValueExtractors.extractTrackState(from: header, index: index)
        }
        return encodeResult(tracks)
    }

    private func getSelectedTrack() -> ChannelResult {
        let headers = AXLogicProElements.allTrackHeaders()
        for (index, header) in headers.enumerated() {
            if AXValueExtractors.isTrackSelected(header) {
                let track = AXValueExtractors.extractTrackState(from: header, index: index)
                return encodeResult(track)
            }
        }
        return .error("No track is currently selected")
    }

    private func selectTrack(params: [String: String]) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        if let failure = await selectTracks([index]) {
            return .error(failure)
        }
        return .success("{\"selected\":\(index)}")
    }

    /// Select one track, showing the Mixer for it when Logic wants that, and hiding it again.
    private func selectTrackForPaste(params: [String: String]) async -> ChannelResult {
        guard let index = params["index"].flatMap(Int.init) else { return .error("Missing 'index'") }
        if Self.selectedRows() == [index] { return .success("Track \(index) is selected") }
        let opened = await Self.showMixer(true, rows: AXLogicProElements.allTrackHeaders().count)
        let failure = await selectTracks([index])
        if opened { _ = await Self.showMixer(false, rows: 0) }
        return failure.map { .error($0) } ?? .success("Selected track \(index)")
    }

    // MARK: - Selection, color, stacks

    /// Select exactly `indices` and read the selection back. Returns nil on
    /// success, otherwise why Logic did not take it. Color and stack commands
    /// act on the selection, so they must never run on an unconfirmed one.
    private func selectTracks(_ indices: [Int]) async -> String? {
        if let app = AXLogicProElements.appRoot() {
            let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
            if windows.contains(where: { AXHelpers.getAttribute($0, kAXModalAttribute) == true }) {
                return "Logic is showing a dialog (for example \"Number of MIDI ports changed\" after this server starts). Close it in Logic, then try again."
            }
        }
        guard let rail = AXLogicProElements.getTrackHeaders() else {
            return "Cannot locate the track list. Is a project open?"
        }
        let headers = AXHelpers.getChildren(rail)
        if let missing = indices.first(where: { !headers.indices.contains($0) }) {
            return "Track at index \(missing) not found (\(headers.count) tracks)"
        }
        let wanted = Set(indices)
        // Logic 13 ignores selection written to the track list but takes it from the Mixer.
        if let (mixer, strips) = Self.alignedMixerStrips(headers) {
            AXHelpers.setAttribute(mixer, kAXSelectedChildrenAttribute, indices.map { strips[$0] } as CFArray)
            if await selectionSettles(headers, wanted) { return nil }
        }
        AXHelpers.setAttribute(rail, kAXSelectedChildrenAttribute, indices.map { headers[$0] } as CFArray)
        if await selectionSettles(headers, wanted) { return nil }
        for (row, header) in headers.enumerated() {
            AXHelpers.setAttribute(header, kAXSelectedAttribute, NSNumber(value: wanted.contains(row)))
        }
        if await selectionSettles(headers, wanted) { return nil }
        // Server 0.1.0 selected a track by pressing its header, which some older Logic versions accept.
        if indices.count == 1 {
            AXHelpers.performAction(headers[indices[0]], kAXPressAction)
            if await selectionSettles(headers, wanted) { return nil }
        }
        return "Logic did not accept the track selection \(indices), so nothing was changed. "
            + "Show the Mixer in the main window (press X in Logic) and try again, or select the "
            + "tracks in Logic yourself and repeat the call with use_selection: true."
    }

    /// The Mixer and its strips, only when the strips line up with the tracks
    /// row for row, so a strip index always names the same track.
    private static func alignedMixerStrips(_ headers: [AXUIElement]) -> (AXUIElement, [AXUIElement])? {
        guard let mixer = AXLogicProElements.getMixerArea() else { return nil }
        let strips = AXHelpers.getChildren(mixer)
        let headerNames = headers.map(AXValueExtractors.extractTrackName)
        // A strip's AXDescription sometimes shows other text (measured: "140 1 4"),
        // but its name field's value is always the track name.
        let stripNames = strips.prefix(headers.count).map { AXLogicProElements.stripName($0) ?? "" }
        let stackRows = Set(headers.indices.filter { AXValueExtractors.isStackHeader(headers[$0]) })
        guard SessionOrganizer.mixerMatchesTracks(stripNames: Array(stripNames), trackNames: headerNames, stackRows: stackRows) else {
            return nil
        }
        return (mixer, strips)
    }

    private func selectionSettles(_ headers: [AXUIElement], _ wanted: Set<Int>) async -> Bool {
        for _ in 0..<8 {
            let matches = headers.indices.allSatisfy {
                AXValueExtractors.isRowSelected(headers[$0]) == wanted.contains($0)
            }
            if matches { return true }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { return false }
        }
        return false
    }

    private static func selectedRows() -> [Int] {
        let headers = AXLogicProElements.allTrackHeaders()
        return headers.indices.filter { AXValueExtractors.isRowSelected(headers[$0]) }
    }

    private static func indexList(_ raw: String?) -> [Int]? {
        let parsed = raw?.split(separator: ",").compactMap { Int($0) } ?? []
        return parsed.isEmpty ? nil : parsed
    }

    /// Select the tracks named by `indices`, or confirm the user's own
    /// selection when `use_selection` is set. Returns the rows acted on.
    private func resolveTargets(_ params: [String: String]) async -> Result<[Int], AXFailure> {
        if let indices = Self.indexList(params["indices"]) {
            if let failure = await selectTracks(indices) { return .failure(AXFailure(failure)) }
            return .success(indices)
        }
        guard params["use_selection"] == "true" else {
            return .failure(AXFailure("Missing 'indices' (or use_selection: true)"))
        }
        let rows = Self.selectedRows()
        return rows.isEmpty ? .failure(AXFailure("No tracks are selected in Logic")) : .success(rows)
    }

    /// Logic greys out Track menu commands while it is in the background.
    private func pressMenu(_ path: [String]) async -> String? {
        let label = path.joined(separator: " > ")
        guard await ProcessUtils.ensureLogicFrontmost() else {
            return "Could not bring Logic Pro to the front; it disables \(label) in the background"
        }
        guard let item = AXLogicProElements.menuItem(path: path) else {
            return "Cannot find the menu item \(label)"
        }
        if let enabled: Bool = AXHelpers.getAttribute(item, kAXEnabledAttribute), !enabled {
            return "\(label) is disabled in Logic right now"
        }
        guard AXHelpers.performAction(item, kAXPressAction) else {
            return "Failed to press \(label)"
        }
        return nil
    }

    /// Wait for a control in a dialog, sheet or palette Logic just opened.
    /// Searches sheets on the main window and every other window, never the
    /// main window's whole tree, which is large and holds unrelated matches.
    private func waitForDialogControl(role: String?, label: String) async -> AXUIElement? {
        for _ in 0..<20 {
            guard let app = AXLogicProElements.appRoot() else { return nil }
            let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
            let main = AXLogicProElements.mainWindow()
            let roots = windows.flatMap { window -> [AXUIElement] in
                guard let main, CFEqual(window, main) else { return [window] }
                return AXHelpers.getChildren(window).filter { AXHelpers.getRole($0) == kAXSheetRole }
            }
            for root in roots {
                if let hit = AXHelpers.findDescendant(of: root, role: role, title: label, maxDepth: 8)
                    ?? AXHelpers.findDescendant(of: root, role: role, description: label, maxDepth: 8) {
                    return hit
                }
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return nil }
        }
        return nil
    }

    /// Close a dialog this channel opened so it does not block Logic.
    private func cancelDialog() async {
        if let cancel = await waitForDialogControl(role: kAXButtonRole, label: "Cancel") {
            AXHelpers.performAction(cancel, kAXPressAction)
        }
    }

    private static func stackRows() -> [SessionOrganizer.StackRow] {
        AXLogicProElements.allTrackHeaders().enumerated().compactMap { row, header in
            guard AXValueExtractors.isStackHeader(header) else { return nil }
            return SessionOrganizer.StackRow(index: row, name: AXValueExtractors.extractTrackState(from: header, index: row).name)
        }
    }

    private static func stackCount() -> Int { stackRows().count }

    private func waitForStackCount(_ isDone: (Int) -> Bool) async -> Bool {
        for _ in 0..<60 {
            if isDone(Self.stackCount()) { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    private func setTrackColor(params: [String: String]) async -> ChannelResult {
        guard let colorStr = params["color"], let color = Int(colorStr), color >= 1 else {
            return .error("Missing or invalid 'color' parameter")
        }
        let rows: [Int]
        switch await resolveTargets(params) {
        case .success(let resolved): rows = resolved
        case .failure(let failure): return .error(failure.message)
        }
        let wasOpen = Self.colorPalette() != nil
        if !wasOpen, let failure = await pressMenu(["Track", "Assign Track Color…"]) {
            // Older Logic versions open the same palette from View > Show Colors.
            guard await pressMenu(["View", "Show Colors"]) == nil else { return .error(failure) }
        }
        var palette: AXUIElement?
        for _ in 0..<20 where palette == nil {
            palette = Self.colorPalette()
            if palette == nil {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return .error("Cancelled") }
            }
        }
        guard let palette else {
            return .error("Logic's color palette did not open")
        }
        if !wasOpen {
            // A newly opened palette is still moving into place.
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return .error("Cancelled") }
        }
        let cells = AXHelpers.findAllDescendants(of: palette, maxDepth: 4)
            .filter { AXHelpers.getChildren($0).isEmpty && Self.actions($0).contains(kAXPressAction) }
        let swatches = SessionOrganizer.paletteSwatches(cells.compactMap { cell -> (AXUIElement, CGPoint)? in
            guard let value: AXValue = AXHelpers.getAttribute(cell, kAXPositionAttribute) else { return nil }
            var origin = CGPoint.zero
            return AXValueGetValue(value, .cgPoint, &origin) ? (cell, origin) : nil
        })
        guard swatches.indices.contains(color - 1) else {
            return .error("Logic's palette has \(swatches.count) colors; choose 1-\(swatches.count)")
        }
        let (swatch, center) = swatches[color - 1]
        guard await ProcessUtils.ensureLogicFrontmost() else {
            return .error("Could not bring Logic Pro to the front to use the color palette")
        }
        // Logic 13's swatches report success to AXPress and do nothing, so a real click follows.
        AXHelpers.performAction(swatch, kAXPressAction)
        if await Self.undoBecomes("Undo Change Track Color", tries: 6) {
            return .unverified("{\"tracks\":\(rows),\"color\":\(color)}")
        }
        guard Self.click(at: center) else {
            return .error("Could not post a mouse click")
        }
        if await Self.undoBecomes("Undo Change Track Color", tries: 40) {
            // Logic does not expose track color to Accessibility; the undo entry is the readback.
            return .unverified("{\"tracks\":\(rows),\"color\":\(color)}")
        }
        return .error("Clicked Color \(color) but Logic recorded no change. If the tracks already have that color, nothing needed to change.")
    }

    private static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        AXUIElementCopyActionNames(element, &names)
        return (names as? [String]) ?? []
    }

    private static func undoBecomes(_ title: String, tries: Int) async -> Bool {
        for _ in 0..<tries {
            if undoTitle() == title { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    private static func colorPalette() -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot() else { return nil }
        let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
        return windows.first {
            AXHelpers.getTitle($0) == "Color" && AXHelpers.getAttribute($0, kAXSubroleAttribute) == kAXFloatingWindowSubrole
        }
    }

    private static func undoTitle() -> String? {
        guard let bar = AXLogicProElements.getMenuBar(),
              let edit = AXHelpers.getChildren(bar).first(where: { AXHelpers.getTitle($0) == "Edit" }),
              let menu = AXHelpers.getChildren(edit).first,
              let first = AXHelpers.getChildren(menu).first else { return nil }
        return AXHelpers.getTitle(first)
    }

    /// A real left click, then the pointer goes back where it was.
    private static func click(at point: CGPoint) -> Bool {
        let source = CGEventSource(stateID: .hidSystemState)
        let saved = CGEvent(source: nil)?.location
        // Move the pointer first and let it rest: Logic uses the hovered row to decide which track a click acts on.
        if let move = CGEvent(mouseEventSource: source, mouseType: .mouseMoved,
                              mouseCursorPosition: point, mouseButton: .left) {
            move.post(tap: .cghidEventTap)
            usleep(150_000)
        }
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                      mouseCursorPosition: point, mouseButton: .left) else { return false }
            // A click Logic treats like a real one carries a click count; without it only the clicked row reacts.
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
            usleep(40_000)
        }
        if let saved { CGWarpMouseCursorPosition(saved) }
        return true
    }

    private func createTrackStack(params: [String: String]) async -> ChannelResult {
        let kindLabel = params["kind"] == "summing" ? "Summing stack" : "Folder stack"
        let rows: [Int]
        switch await resolveTargets(params) {
        case .success(let resolved): rows = resolved
        case .failure(let failure): return .error(failure.message)
        }
        let stacksBefore = Self.stackRows()
        if let failure = await pressMenu(["Track", "Create Track Stack…"]) {
            return .error(failure)
        }
        // Logic 13 labels the choice "Folder stack"; earlier versions use "Folder Stack".
        var kind = await waitForDialogControl(role: kAXRadioButtonRole, label: kindLabel)
        if kind == nil {
            kind = await waitForDialogControl(role: kAXRadioButtonRole, label: kindLabel.capitalized)
        }
        guard let kind, AXHelpers.performAction(kind, kAXPressAction) else {
            await cancelDialog()
            return .error("The Create Track Stack dialog did not offer '\(kindLabel)'")
        }
        guard let create = await waitForDialogControl(role: kAXButtonRole, label: "Create"),
              AXHelpers.performAction(create, kAXPressAction) else {
            await cancelDialog()
            return .error("Could not press Create in the Create Track Stack dialog")
        }
        guard await waitForStackCount({ $0 > stacksBefore.count }) else {
            return .error("Logic did not create the track stack")
        }
        guard let stackIndex = SessionOrganizer.newStackRow(before: stacksBefore, after: Self.stackRows(), expected: rows.min()) else {
            return .error("Logic created a track stack but its row could not be found, so it was not named")
        }
        if let name = params["name"], !name.isEmpty {
            let renamed = await renameTrack(params: ["index": String(stackIndex), "name": name])
            guard renamed.isSuccess else {
                return .error("Created the stack at track \(stackIndex) but could not name it: \(renamed.message)")
            }
        }
        return encodeResult(StackResult(stackIndex: stackIndex, kind: kindLabel, tracks: rows, name: params["name"]))
    }

    /// A summing stack has its own audio channel strip, with a pan control; a
    /// folder stack's strip has only level controls (measured on Logic 13). Menu
    /// state was not a usable signal: it depended on the selection route.
    private func getStackKind(params: [String: String]) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        let headers = AXLogicProElements.allTrackHeaders()
        guard headers.indices.contains(index), AXValueExtractors.isStackHeader(headers[index]) else {
            return .error("Track \(index) is not a track stack")
        }
        guard let (_, strips) = Self.alignedMixerStrips(headers) else {
            return .error("Show the Mixer in the main window (press X in Logic) so the stack type can be read")
        }
        let hasPan = AXHelpers.getChildren(strips[index]).contains { AXHelpers.getDescription($0) == AXLogicProElements.StripControl.pan }
        return .success("{\"index\":\(index),\"kind\":\"\(hasPan ? "summing" : "folder")\"}")
    }

    /// Close every open stack, so each stack's tracks show up as a gap in
    /// Logic's track numbers. The arrow ignores AXPress (measured on Logic 13),
    /// so this clicks it.
    private func closeStacks() async -> ChannelResult {
        var closed = 0
        for _ in 0..<100 {
            let open = AXLogicProElements.allTrackHeaders()
                .compactMap(AXValueExtractors.stackArrow)
                .first { (AXHelpers.getValue($0) as? NSNumber)?.intValue == 1 }
            guard let arrow = open else { return .success("{\"closed\":\(closed)}") }
            guard await ProcessUtils.ensureLogicFrontmost() else {
                return .error("Could not bring Logic Pro to the front to close a track stack")
            }
            // Some Logic versions close a stack on AXPress; Logic 13 needs a real click.
            AXHelpers.performAction(arrow, kAXPressAction)
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return .error("Cancelled") }
            if (AXHelpers.getValue(arrow) as? NSNumber)?.intValue == 1 {
                guard let frame = AXHelpers.frame(arrow), Self.click(at: CGPoint(x: frame.midX, y: frame.midY)) else {
                    return .error("Could not click a track stack's arrow")
                }
            }
            var shut = false
            for _ in 0..<20 where !shut {
                shut = (AXHelpers.getValue(arrow) as? NSNumber)?.intValue == 0
                if !shut {
                    do { try await Task.sleep(for: .milliseconds(50)) } catch { return .error("Cancelled") }
                }
            }
            guard shut else { return .error("Clicked a track stack's arrow but the stack stayed open") }
            closed += 1
        }
        return .error("Could not close all track stacks")
    }

    private func flattenTrackStack(params: [String: String]) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        guard let header = AXLogicProElements.findTrackHeader(at: index) else {
            return .error("Track at index \(index) not found")
        }
        guard AXValueExtractors.isStackHeader(header) else {
            return .error("Track \(index) is not a track stack")
        }
        if let failure = await selectTracks([index]) {
            return .error(failure)
        }
        let stacksBefore = Self.stackCount()
        if let failure = await pressMenu(["Track", "Flatten Stack"]) {
            return .error(failure)
        }
        guard await waitForStackCount({ $0 < stacksBefore }) else {
            return .error("Logic did not flatten the stack at track \(index)")
        }
        return .success("{\"flattened\":\(index)}")
    }

    private func setTrackToggle(
        params: [String: String], button buttonName: String, stateKey: String
    ) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        guard let desired = params[stateKey].flatMap(Bool.init) else {
            return .error("Missing or invalid '\(stateKey)' parameter")
        }
        let finder: (Int) -> AXUIElement? = switch buttonName {
        case "Mute": AXLogicProElements.findTrackMuteButton
        case "Solo": AXLogicProElements.findTrackSoloButton
        case "Record": AXLogicProElements.findTrackArmButton
        default: { _ in nil }
        }
        guard let button = finder(index) else {
            return .error("Track \(index) has no \(buttonName) button. Logic hides it on some track types, and when the track header is too narrow to show it.")
        }
        // Only a value that is clearly on or off counts; anything else means "can't read it".
        let state = { () -> Bool? in
            AXValueExtractors.toggleState(AXHelpers.getValue(button))
        }
        // The button flips on each press, so press only when it isn't already in the requested state.
        guard let current = state() else {
            return .error("Cannot read \(buttonName) state on track \(index); not toggling blind")
        }
        let reply = { (changed: Bool) in
            ChannelResult.success("{\"track\":\(index),\"\(stateKey)\":\(desired),\"changed\":\(changed)}")
        }
        if current == desired { return reply(false) }
        guard await ProcessUtils.ensureLogicFrontmost() else {
            return .error("Could not bring Logic Pro to the front to press \(buttonName)")
        }
        // Logic 13 accepts AXPress on these buttons and ignores it, so a real click follows.
        AXHelpers.performAction(button, kAXPressAction)
        if await Self.waitForToggle(state, toBe: desired) { return reply(true) }
        // Click only when the button is still readable and still wrong, the call wasn't
        // cancelled, and nothing (a dialog, another app) covers the spot we would click.
        switch state() {
        case desired: return reply(true)
        case nil: return .error("Pressed \(buttonName) on track \(index); its state is now unknown")
        default: break
        }
        guard !Task.isCancelled else {
            return .error("Cancelled; \(buttonName) on track \(index) is still \(desired ? "off" : "on")")
        }
        guard let frame = AXHelpers.frame(button) else {
            return .error("Cannot locate \(buttonName) on track \(index) to click it")
        }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        guard Self.isOnTop(button, at: point) else {
            return .error("Something is covering \(buttonName) on track \(index); close it and try again")
        }
        guard Self.click(at: point) else {
            return .error("Could not click \(buttonName) on track \(index)")
        }
        if await Self.waitForToggle(state, toBe: desired) { return reply(true) }
        return .error("Clicked \(buttonName) on track \(index) but could not confirm it is \(desired ? "on" : "off"); read logic://tracks to check")
    }

    /// True when the element under `point` is `element` or one of its children.
    private static func isOnTop(_ element: AXUIElement, at point: CGPoint) -> Bool {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(
            AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit
        ) == .success else { return false }
        var current = hit
        for _ in 0..<6 {
            guard let node = current else { return false }
            if CFEqual(node, element) { return true }
            current = AXHelpers.getAttribute(node, kAXParentAttribute)
        }
        return false
    }

    private static func waitForToggle(_ state: () -> Bool?, toBe desired: Bool) async -> Bool {
        for _ in 0..<20 {
            if state() == desired { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    /// Logic 13's track name field is read-only to Accessibility, so this uses
    /// Track > Rename Track, types into the field it opens, and reads the name back.
    private func renameTrack(params: [String: String]) async -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr),
              let name = params["name"], !name.isEmpty else {
            return .error("Missing 'index' or 'name' parameter")
        }
        if let failure = await selectTracks([index]) {
            return .error(failure)
        }
        var field: AXUIElement?
        if await pressMenu(["Track", "Rename Track"]) != nil {
            // Older Logic versions without Track > Rename Track let the name field be typed into.
            field = AXLogicProElements.findTrackNameField(trackIndex: index)
            field.map { AXHelpers.performAction($0, kAXPressAction) }
        }
        for _ in 0..<20 where field == nil {
            if let app = AXLogicProElements.appRoot(),
               let focused: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute),
               AXHelpers.getRole(focused) == kAXTextFieldRole {
                field = focused
            } else {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return .error("Cancelled") }
            }
        }
        guard let field else {
            return .error("Logic did not open a name field for track \(index)")
        }
        guard AXHelpers.setAttribute(field, kAXValueAttribute, name as CFTypeRef) else {
            return .error("Logic did not accept the new name for track \(index)")
        }
        AXHelpers.performAction(field, kAXConfirmAction)
        for _ in 0..<20 {
            if let header = AXLogicProElements.findTrackHeader(at: index),
               AXValueExtractors.extractTrackState(from: header, index: index).name == name {
                return encodeResult(["track": String(index), "name": name])
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { break }
        }
        return .error("Renamed track \(index) but Logic does not show the name '\(name)'")
    }

    // MARK: - Mixer

    private enum MixerTarget {
        case volume
        case pan
    }

    private func getMixerState() -> ChannelResult {
        guard let mixer = AXLogicProElements.getMixerArea() else {
            return .error("Cannot locate mixer — is it visible?")
        }
        let strips = AXHelpers.getChildren(mixer)
        let channelStrips = strips.enumerated().map { index, strip in
            Self.channelStripState(for: strip, index: index)
        }
        return encodeResult(channelStrips)
    }

    private func getChannelStrip(params: [String: String]) -> ChannelResult {
        guard let indexStr = params["index"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'index' parameter")
        }
        guard let mixer = AXLogicProElements.getMixerArea() else {
            return .error("Cannot locate mixer — is it visible?")
        }
        let strips = AXHelpers.getChildren(mixer)
        guard index >= 0 && index < strips.count else {
            return .error("Channel strip index \(index) out of range")
        }
        return encodeResult(Self.channelStripState(for: strips[index], index: index))
    }

    /// Read one channel strip. Shared by mixer.get_state and
    /// mixer.get_channel_strip so both resolve controls the same way.
    private static func channelStripState(for strip: AXUIElement, index: Int) -> ChannelStripState {
        let fader = AXLogicProElements.stripControl(
            strip, role: kAXSliderRole, description: AXLogicProElements.StripControl.volume
        )
        let panKnob = AXLogicProElements.stripControl(
            strip, role: kAXSliderRole, description: AXLogicProElements.StripControl.pan
        )
        let eqButton = AXLogicProElements.stripControl(
            strip, role: kAXButtonRole, description: AXLogicProElements.StripControl.eq
        )
        // Report in the units logic_mixer writes: volume 0-1 of the fader's travel
        // (plus Logic's dB readout), pan -1 (left) to 1 (right).
        let faderRange = fader.flatMap(AXSteppedSlider.range) ?? 0...233
        return ChannelStripState(
            trackIndex: index,
            name: AXHelpers.getDescription(strip),
            volume: fader.flatMap(AXSteppedSlider.rawValue).map {
                MixerScale.normalizedFader(position: $0, range: faderRange)
            } ?? 0.0,
            volumeDb: fader.flatMap { MixerScale.decibels(from: AXSteppedSlider.valueDescription($0)) }
                .map(MixerScale.formatDecibels),
            pan: panKnob.flatMap(AXSteppedSlider.rawValue).map { MixerScale.normalizedPan(position: $0) } ?? 0.0,
            eqEnabled: eqButton.flatMap { AXHelpers.getAttribute($0, kAXValueAttribute) } == "on"
        )
    }

    private static let mixerClosedMessage =
        "Logic's Mixer is not open. Open it (press X in Logic) so its faders can be read and set."

    private func setMixerValue(params: [String: String], target: MixerTarget) -> ChannelResult {
        guard let indexStr = params["track"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'track' parameter")
        }
        guard let window = AXLogicProElements.mainWindow(),
              let mixer = AXLogicProElements.getMixerArea(in: window) else { return .error(Self.mixerClosedMessage) }
        guard let rail = AXLogicProElements.getTrackHeaders(in: window) else {
            return .error("Cannot locate Logic's track list")
        }
        let headers = AXHelpers.getChildren(rail)
        guard let binding = MixerStripTarget.track(
            index: index, trackNames: headers.map(AXValueExtractors.extractTrackName),
            stripNames: AXHelpers.getChildren(mixer).map(AXLogicProElements.stripName)
        ) else {
            return .error("Cannot match track \(index) to a unique mixer strip. Check logic://tracks and the Mixer in Tracks view.")
        }
        let header = headers[index]
        let name = "'\(binding.name)' (track \(index))"
        let description = target == .volume
            ? AXLogicProElements.StripControl.volume
            : AXLogicProElements.StripControl.pan
        let find = { () -> AXUIElement? in
            guard AXLogicProElements.isMainWindow(window) else { return nil }
            let rows = AXHelpers.getChildren(rail)
            guard rows.indices.contains(index), CFEqual(header, rows[index]),
                  AXValueExtractors.extractTrackName(from: header) == binding.name,
                  let strip = binding.resolve(in: AXHelpers.getChildren(mixer), name: AXLogicProElements.stripName)
            else { return nil }
            return AXLogicProElements.stripControl(strip, role: kAXSliderRole, description: description)
        }
        switch target {
        case .volume:
            return setFader(find: find, name: name, params: params)
        case .pan:
            guard let valueStr = params["value"], let value = Double(valueStr) else {
                return .error("Missing or invalid 'value' parameter")
            }
            guard let knob = find() else { return .error("\(name) has no pan control") }
            let position = MixerScale.panPosition(normalized: value)
            let control = AXSteppedSlider.control(
                find: find, range: AXSteppedSlider.range(of: knob) ?? MixerScale.panLeft...MixerScale.panRight
            )
            let outcome = SteppedControl.drive(to: position, control: control, policy: MixerScale.positionPolicy)
            return Self.mixerResult(outcome, what: "pan", name: name, target: position, format: {
                "\(Int($0)) (\(String(format: "%.2f", MixerScale.normalizedPan(position: $0))))"
            })
        }
    }

    private func setMasterVolume(params: [String: String]) -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow(),
              let mixer = AXLogicProElements.getMixerArea(in: window) else { return .error(Self.mixerClosedMessage) }
        let descriptions = AXHelpers.getChildren(mixer).map(AXHelpers.getDescription)
        guard let binding = MixerStripTarget.master(descriptions: descriptions) else {
            return .error("Cannot identify a unique Master or Stereo Out strip in the Mixer")
        }
        let find = { () -> AXUIElement? in
            guard AXLogicProElements.isMainWindow(window),
                  let strip = binding.resolve(in: AXHelpers.getChildren(mixer), name: AXHelpers.getDescription)
            else { return nil }
            return AXLogicProElements.stripControl(
                strip, role: kAXSliderRole, description: AXLogicProElements.StripControl.volume
            )
        }
        return setFader(find: find, name: binding.name, params: params)
    }

    /// Move a volume fader to `db` (Logic's own dB readout) or `value` (0-1 of its
    /// travel), stepping it and confirming each step by reading Logic back.
    private func setFader(
        find: @escaping () -> AXUIElement?, name: String, params: [String: String]
    ) -> ChannelResult {
        guard let fader = find() else { return .error("\(name) has no volume fader") }
        let positions = AXSteppedSlider.range(of: fader) ?? 0...233
        let summary = { (expected: Double) -> String? in
            guard let slider = find(), let position = AXSteppedSlider.rawValue(slider) else { return nil }
            let db = MixerScale.decibels(from: AXSteppedSlider.valueDescription(slider))
            guard (params["db"] == nil ? position : db) == expected else { return nil }
            let normalized = MixerScale.normalizedFader(position: position, range: positions)
            return "\(db.map(MixerScale.formatDecibels) ?? "? dB") (fader \(Int(position)) of "
                + "\(Int(positions.upperBound)), value \(String(format: "%.2f", normalized)))"
        }
        if let dbStr = params["db"] {
            guard let db = Double(dbStr), db.isFinite else { return .error("Invalid 'db' parameter") }
            let control = AXSteppedSlider.control(find: find, range: -Double.infinity...6) {
                MixerScale.decibels(from: AXSteppedSlider.valueDescription($0))
            }
            let outcome = SteppedControl.drive(to: db, control: control, policy: MixerScale.decibelPolicy)
            return Self.mixerResult(
                outcome, what: "volume", name: name, target: db, format: MixerScale.formatDecibels, shown: summary
            )
        }
        guard let valueStr = params["value"], let value = Double(valueStr) else {
            return .error("Missing 'value' (0.0-1.0) or 'db' parameter")
        }
        let position = MixerScale.faderPosition(normalized: value, range: positions)
        let control = AXSteppedSlider.control(find: find, range: positions)
        let outcome = SteppedControl.drive(to: position, control: control, policy: MixerScale.positionPolicy)
        return Self.mixerResult(
            outcome, what: "volume", name: name, target: position, format: { "fader \(Int($0))" }, shown: summary
        )
    }

    /// Success only when Logic's readback agrees; the message says what Logic shows.
    static func mixerResult(
        _ outcome: SteppedControl.Outcome, what: String, name: String, target: Double,
        format: (Double) -> String, shown: ((Double) -> String?)? = nil
    ) -> ChannelResult {
        switch outcome {
        case .reached(let value), .closest(let value):
            let level: String
            if let shown {
                guard let confirmed = shown(value) else {
                    return .error("Could not confirm the final \(what) of \(name). Check Logic before retrying.")
                }
                level = confirmed
            } else {
                level = format(value)
            }
            let detail = if case .closest = outcome { ", the nearest step to \(format(target))" } else { "" }
            return .success("Set \(what) of \(name) to \(level)\(detail) (read back from Logic)")
        case .failed(let failure):
            return .error(SteppedControl.message(
                for: failure, target: target, what: "\(what) on \(name)", format: format
            ))
        }
    }

    // MARK: - Project

    private func getProjectInfo() -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow() else {
            return .error("Cannot locate Logic Pro main window")
        }
        let title = AXHelpers.getTitle(window) ?? "Unknown"
        var info = ProjectInfo()
        info.name = title
        info.lastUpdated = Date()
        return encodeResult(info)
    }

    // MARK: - JSON encoding

    private func encodeResult<T: Encodable>(_ value: T) -> ChannelResult {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        do {
            let data = try encoder.encode(value)
            guard let json = String(data: data, encoding: .utf8) else {
                return .error("Failed to encode result to UTF-8")
            }
            return .success(json)
        } catch {
            return .error("JSON encoding failed: \(error.localizedDescription)")
        }
    }
}

private struct StackResult: Encodable {
    let stackIndex: Int
    let kind: String
    let tracks: [Int]
    let name: String?
}

private struct AXFailure: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

// MARK: - Errors

enum AccessibilityError: Error, CustomStringConvertible {
    case notTrusted

    var description: String {
        switch self {
        case .notTrusted:
            return "Process is not trusted for Accessibility. Add it in System Preferences > Privacy & Security > Accessibility."
        }
    }
}

// MARK: - Arm many tracks, strip input/output, menu commands, AX dump

extension AccessibilityChannel {
    /// Record-arm (or disarm) several tracks at once. Logic leaves only one
    /// track armed when each is armed on its own, but a click on the R button
    /// of a selected track applies to the whole selection, so select, click once, read back.
    func setArmMany(params: [String: String]) async -> ChannelResult {
        guard let desired = params["armed"].flatMap(Bool.init) else {
            return .error("Missing or invalid 'enabled' parameter")
        }
        let rows: [Int]
        switch await resolveTargets(params) {
        case .success(let resolved): rows = resolved
        case .failure(let failure): return .error(failure.message)
        }
        let state = { (row: Int) -> Bool? in
            AXLogicProElements.findTrackArmButton(trackIndex: row)
                .flatMap { AXValueExtractors.toggleState(AXHelpers.getValue($0)) }
        }
        let wrong = { rows.filter { state($0) != desired } }
        let reply = { (changed: Bool) in
            ChannelResult.success("{\"tracks\":\(rows),\"armed\":\(desired),\"changed\":\(changed)}")
        }
        if wrong().isEmpty { return reply(false) }
        guard await ProcessUtils.ensureLogicFrontmost() else {
            return .error("Could not bring Logic Pro to the front to arm tracks")
        }
        guard let row = wrong().first(where: { state($0) != nil }),
              var button = AXLogicProElements.findTrackArmButton(trackIndex: row) else {
            return .error("Cannot read or locate the Record buttons of tracks \(rows)")
        }
        // A track scrolled out of view has its button under the toolbar; bring it into view first.
        AXHelpers.performAction(button, "AXScrollToVisible")
        do { try await Task.sleep(for: .milliseconds(250)) } catch { return .error("Cancelled") }
        guard let fresh = AXLogicProElements.findTrackArmButton(trackIndex: row),
              let frame = AXHelpers.frame(fresh) else {
            return .error("Cannot read or locate the Record buttons of tracks \(rows)")
        }
        button = fresh
        let point = CGPoint(x: frame.midX, y: frame.midY)
        guard Self.isOnTop(button, at: point) else {
            return .error("Something is covering the Record button of track \(row); close it and try again")
        }
        guard Self.click(at: point) else { return .error("Could not click the Record button of track \(row)") }
        for _ in 0..<30 where !wrong().isEmpty {
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return .error("Cancelled") }
        }
        let remaining = wrong()
        if remaining.isEmpty { return reply(true) }
        return .error("Clicked Record on track \(row) but tracks \(remaining) are still \(desired ? "not armed" : "armed"); read logic://tracks to check")
    }

    // MARK: Strip input / output

    /// Choose the input or output of a mixer strip from its slot menu, then read the slot back.
    func setStripIO(params: [String: String], slot: StripIO.Slot) async -> ChannelResult {
        let label = slot == .input ? "input" : "output"
        guard let indexStr = params["track"], let index = Int(indexStr) else {
            return .error("Missing or invalid 'track' parameter")
        }
        guard let target = params["target"], !target.isEmpty else {
            return .error("Missing \(label) to choose")
        }
        guard let window = AXLogicProElements.mainWindow(),
              let mixer = AXLogicProElements.getMixerArea(in: window) else { return .error(Self.mixerClosedMessage) }
        guard let rail = AXLogicProElements.getTrackHeaders(in: window) else {
            return .error("Cannot locate Logic's track list")
        }
        let headers = AXHelpers.getChildren(rail)
        guard let binding = MixerStripTarget.track(
            index: index, trackNames: headers.map(AXValueExtractors.extractTrackName),
            stripNames: AXHelpers.getChildren(mixer).map(AXLogicProElements.stripName)
        ) else {
            return .error("Cannot match track \(index) to a unique mixer strip. Check logic://tracks and the Mixer in Tracks view.")
        }
        let name = "'\(binding.name)' (track \(index))"
        // Logic applies a slot change to every selected track, so only the target may be selected.
        if Self.selectedRows() != [index] {
            if let failure = await selectTracks([index]) { return .error(failure) }
        }
        let slotButton = { () -> AXUIElement? in
            guard AXLogicProElements.isMainWindow(window),
                  let strip = binding.resolve(in: AXHelpers.getChildren(mixer), name: AXLogicProElements.stripName)
            else { return nil }
            return Self.stripSlotButton(in: strip, slot: slot)
        }
        guard let button = slotButton() else {
            let seen = Self.stripButtonSummary(binding: binding, mixer: mixer)
            return .error("Cannot find the \(label) slot of \(name). Buttons seen in the strip: \(seen). Run logic_system ax_dump for this track and report the output.")
        }
        let reading = { () -> String? in slotButton().flatMap(Self.slotText) }
        let done = { (changed: Bool) in
            ChannelResult.success("{\"track\":\(index),\"\(label)\":\"\(reading() ?? target)\",\"changed\":\(changed)}")
        }
        if StripIO.matches(slotText: reading(), target: target) { return done(false) }
        guard await ProcessUtils.ensureLogicFrontmost() else {
            return .error("Could not bring Logic Pro to the front to change the \(label)")
        }
        guard await Self.openSlotMenu(button) else {
            return .error("Logic did not open the \(label) menu of \(name)")
        }
        var found = Self.findMenuItem(titled: target, in: Self.openMenus(of: button))
        // The choice may sit one level down, in a submenu such as Input or Bus.
        for parentTitle in ["Input", "Output", "Bus", "Mono", "Stereo"] where found == nil {
            guard let parent = Self.findMenuItem(titled: parentTitle, in: Self.openMenus(of: button)) else { continue }
            AXHelpers.performAction(parent, kAXPressAction)
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return .error("Cancelled") }
            found = Self.findMenuItem(titled: target, in: Self.openMenus(of: button))
        }
        guard let item = found else {
            let offered = Self.menuTitles(in: Self.openMenus(of: button))
            Self.closeMenus(of: button)
            return .error("The \(label) menu of \(name) has no \"\(target)\". It offers: \(offered)")
        }
        AXHelpers.performAction(item, kAXPressAction)
        if await Self.waitForText(reading, matching: target) { return done(true) }
        // Some Logic menus ignore AXPress, so click the item if it is still showing and on top.
        if let frame = AXHelpers.frame(item) {
            let point = CGPoint(x: frame.midX, y: frame.midY)
            if Self.isOnTop(item, at: point), Self.click(at: point), await Self.waitForText(reading, matching: target) {
                return done(true)
            }
        }
        Self.closeMenus(of: button)
        return .error("Chose \"\(target)\" for the \(label) of \(name) but Logic shows \"\(reading() ?? "unknown")\"")
    }

    private static func slotText(_ element: AXUIElement) -> String? {
        if let title = AXHelpers.getTitle(element), !title.isEmpty { return title }
        if let value = AXHelpers.getValue(element) as? String, !value.isEmpty { return value }
        // Logic 13 shows the slot's choice ("Input 1", "Stereo Out") as the button's description.
        if let description = AXHelpers.getDescription(element), !description.isEmpty { return description }
        return nil
    }

    private static let slotButtonRoles: Set<String> = [kAXButtonRole, kAXPopUpButtonRole, kAXMenuButtonRole]

    private static func stripButtons(in strip: AXUIElement) -> [(element: AXUIElement, candidate: StripIO.Candidate)] {
        AXHelpers.findAllDescendants(of: strip, maxDepth: 6).compactMap { element in
            guard let role = AXHelpers.getRole(element), slotButtonRoles.contains(role),
                  let frame = AXHelpers.frame(element) else { return nil }
            let text = slotText(element)
            let description = AXHelpers.getDescription(element)
            guard text != nil || description != nil else { return nil }
            return (element, StripIO.Candidate(y: frame.minY, description: description, text: text))
        }
    }

    private static func stripSlotButton(in strip: AXUIElement, slot: StripIO.Slot) -> AXUIElement? {
        let buttons = stripButtons(in: strip)
        guard let pick = StripIO.pick(slot, among: buttons.map(\.candidate)) else { return nil }
        return buttons[pick].element
    }

    private static func stripButtonSummary(binding: MixerStripTarget, mixer: AXUIElement) -> String {
        guard let strip = binding.resolve(in: AXHelpers.getChildren(mixer), name: AXLogicProElements.stripName) else {
            return "none"
        }
        let shown = stripButtons(in: strip).map { "\"\($0.candidate.text ?? "")\"/\($0.candidate.description ?? "")" }
        return shown.isEmpty ? "none" : shown.joined(separator: ", ")
    }

    /// Open a slot's popup menu: AXPress first, then a real click when Logic ignores it.
    private static func openSlotMenu(_ button: AXUIElement) async -> Bool {
        AXHelpers.performAction(button, kAXPressAction)
        if await waitForMenu(button) { return true }
        guard let frame = AXHelpers.frame(button) else { return false }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        guard isOnTop(button, at: point), click(at: point) else { return false }
        return await waitForMenu(button)
    }

    private static func waitForMenu(_ button: AXUIElement) async -> Bool {
        for _ in 0..<20 {
            if !openMenus(of: button).isEmpty { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    /// Popup menus that are open now: children of the button, or menus Logic shows in its windows.
    /// The menu bar's own menus are never included because they are not under a window.
    private static func openMenus(of button: AXUIElement) -> [AXUIElement] {
        var menus = AXHelpers.getChildren(button).filter { AXHelpers.getRole($0) == kAXMenuRole }
        if let app = AXLogicProElements.appRoot() {
            menus += AXHelpers.getChildren(app).filter { AXHelpers.getRole($0) == kAXMenuRole }
            let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
            for window in windows {
                menus += AXHelpers.findAllDescendants(of: window, role: kAXMenuRole, maxDepth: 4)
            }
        }
        return menus.filter { !AXHelpers.getChildren($0).isEmpty }
    }

    private static func findMenuItem(titled title: String, in menus: [AXUIElement]) -> AXUIElement? {
        for menu in menus {
            if let hit = AXHelpers.findDescendant(of: menu, role: kAXMenuItemRole, title: title, maxDepth: 6) {
                return hit
            }
        }
        return nil
    }

    private static func menuTitles(in menus: [AXUIElement]) -> String {
        let titles = menus.flatMap { AXHelpers.findAllDescendants(of: $0, role: kAXMenuItemRole, maxDepth: 6) }
            .compactMap { AXHelpers.getTitle($0) }.filter { !$0.isEmpty }
        return titles.isEmpty ? "nothing readable" : titles.prefix(40).joined(separator: ", ")
    }

    private static func closeMenus(of button: AXUIElement) {
        for menu in openMenus(of: button) { AXHelpers.performAction(menu, kAXCancelAction) }
    }

    private static func waitForText(_ reading: () -> String?, matching target: String) async -> Bool {
        for _ in 0..<20 {
            if StripIO.matches(slotText: reading(), target: target) { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return false
    }

    // MARK: Menu bar command

    /// Press any menu bar item by its path. Logic's own check decides what is enabled;
    /// the result is "pressed", not a confirmed change, because menu items differ too much to read back.
    func pressMenuPath(params: [String: String]) async -> ChannelResult {
        guard let raw = params["path"], let data = raw.data(using: .utf8),
              let path = try? JSONDecoder().decode([String].self, from: data), path.count >= 1 else {
            return .error("Missing 'path': the menu titles from the menu bar down, e.g. [\"Track\", \"New Audio Track\"]")
        }
        if params["list"] == "true" {
            let listing = AXLogicProElements.menuListing(path: path == [""] ? [] : path)
            guard listing.found.count == path.filter({ !$0.isEmpty }).count else {
                return .error("No menu \(path.joined(separator: " > ")); found \(listing.found), which offers: \(listing.titles.joined(separator: " | "))")
            }
            return .success(listing.titles.joined(separator: " | "))
        }
        if let last = path.last, last.lowercased().hasPrefix("quit") {
            return .error("Quitting Logic is not offered here; use logic_project quit")
        }
        if let failure = await pressMenu(path) {
            let listing = AXLogicProElements.menuListing(path: path)
            if listing.found.count < path.count {
                let place = listing.found.isEmpty ? "the menu bar" : listing.found.joined(separator: " > ")
                return .error("\(failure). \(place) offers: \(listing.titles.joined(separator: " | "))")
            }
            return .error(failure)
        }
        return .success("{\"pressed\":\(raw)}")
    }

    // MARK: Accessibility tree dump

    /// A readable dump of part of Logic's Accessibility tree, so a missing control can be
    /// found from a tool call instead of a guess: part "strip" or "header" for one track, or "window".
    func dumpAX(params: [String: String]) -> ChannelResult {
        let depth = min(max(Int(params["depth"] ?? "") ?? 5, 1), 9)
        let part = params["part"] ?? "strip"
        let root: AXUIElement?
        switch part {
        case "window":
            root = AXLogicProElements.mainWindow()
        case "strip", "header":
            guard let indexStr = params["track"], let index = Int(indexStr) else {
                return .error("part \(part) needs 'track'")
            }
            if part == "header" {
                root = AXLogicProElements.findTrackHeader(at: index)
            } else {
                let strips = AXLogicProElements.getMixerArea().map(AXHelpers.getChildren) ?? []
                root = strips.indices.contains(index) ? strips[index] : nil
            }
        default:
            return .error("part must be strip, header or window")
        }
        guard let root else { return .error("Nothing found for part \(part); for strip, open the Mixer (press X)") }
        var lines: [String] = []
        Self.dump(root, depth: depth, indent: 0, into: &lines)
        let capped = lines.count > 400
        return .success((capped ? Array(lines.prefix(400)) + ["... cut at 400 lines; lower depth"] : lines).joined(separator: "\n"))
    }

    private static func dump(_ element: AXUIElement, depth: Int, indent: Int, into lines: inout [String]) {
        guard depth > 0, lines.count <= 400 else { return }
        let frame = AXHelpers.frame(element).map { "[\(Int($0.minX)),\(Int($0.minY)) \(Int($0.width))x\(Int($0.height))]" } ?? ""
        let value = (AXHelpers.getValue(element) as? String) ?? ""
        let actionList = actions(element).joined(separator: ",")
        lines.append(String(repeating: "  ", count: indent)
            + "\(AXHelpers.getRole(element) ?? "?") title=\"\(AXHelpers.getTitle(element) ?? "")\""
            + " desc=\"\(AXHelpers.getDescription(element) ?? "")\" value=\"\(value)\" \(frame) {\(actionList)}")
        for child in AXHelpers.getChildren(element) {
            dump(child, depth: depth - 1, indent: indent + 1, into: &lines)
        }
    }
}

// MARK: - Open a MIDI file as a new project

private struct OpenedMIDIResult: Encodable {
    struct Track: Encodable {
        let index: Int
        let name: String
        /// The patch Logic chose from the file's program number, before any rename.
        let instrument: String
    }
    let file: String
    let project: String
    let tempo: Double
    let tracks: [Track]
    let warnings: [String]
}

extension AccessibilityChannel {
    /// Hands the file to Logic the way a double-click in Finder does (no open panel), waits
    /// for the new project's window and tracks, names the tracks after the file's parts,
    /// and reads back what Logic made of it.
    func openMIDIFile(params: [String: String]) async -> ChannelResult {
        guard let path = params["path"] else { return .error("Missing 'path'") }
        let before = AXLogicProElements.mainWindow()
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-b", ServerConfig.logicProBundleID, path]
        do {
            try open.run()
            open.waitUntilExit()
        } catch {
            return .error("Could not hand \(path) to Logic: \(error.localizedDescription)")
        }
        guard open.terminationStatus == 0 else { return .error("macOS could not open \(path) in Logic") }

        // A new project brings a new main window. Logic first closes the open project
        // and, when it has changes, waits for the person to answer its save prompt.
        var count = 0
        var steady = 0
        for _ in 0..<200 {
            do { try await Task.sleep(for: .milliseconds(100)) } catch { return .error("Cancelled") }
            guard let window = AXLogicProElements.mainWindow(), before.map({ !CFEqual($0, window) }) ?? true else { continue }
            let now = AXLogicProElements.allTrackHeaders().count
            steady = (now > 0 && now == count) ? steady + 1 : 0
            count = now
            if steady >= 5 { break }
        }
        guard steady >= 5 else {
            return .terminalError("""
                Logic has not opened \(path) within 20 s. It closes the open project first: if it is \
                asking whether to save that project, the person at the Mac has to answer, and the MIDI \
                file opens after that. Read logic://tracks to check.
                """)
        }

        var warnings: [String] = []
        let headers = AXLogicProElements.allTrackHeaders()
        let instruments = headers.enumerated().map { AXValueExtractors.extractTrackState(from: $1, index: $0).name }
        var names: [String] = []
        if let raw = params["names"], let data = raw.data(using: .utf8) {
            names = (try? JSONDecoder().decode([String].self, from: data)) ?? []
        }
        if !names.isEmpty {
            if names.count == headers.count {
                // Logic 13 takes track selection only from the Mixer, so show it while renaming.
                let mixerShown = await Self.showMixer(true, rows: headers.count)
                for (index, name) in names.enumerated() where instruments[index] != name {
                    let renamed = await renameTrack(params: ["index": String(index), "name": name])
                    if !renamed.isSuccess { warnings.append("Track \(index) keeps the name '\(instruments[index])': \(renamed.message)") }
                }
                if mixerShown { _ = await Self.showMixer(false, rows: 0) }
            } else {
                warnings.append("The file has \(names.count) parts but Logic made \(headers.count) tracks, so tracks were not renamed")
            }
        }

        let tracks = AXLogicProElements.allTrackHeaders().enumerated().map { index, header in
            OpenedMIDIResult.Track(index: index,
                                   name: AXValueExtractors.extractTrackState(from: header, index: index).name,
                                   instrument: instruments.indices.contains(index) ? instruments[index] : "")
        }
        let tempo = AXLogicProElements.mainWindow().flatMap(AXLogicProElements.findTempoSlider)
            .flatMap(AXSteppedSlider.rawValue) ?? 0
        if let wanted = params["tempo"].flatMap(Double.init), abs(wanted - tempo) > 0.01 {
            warnings.append("Logic shows \(tempo) BPM, not the file's \(wanted)")
        }
        let project = AXLogicProElements.mainWindow().flatMap(AXHelpers.getTitle) ?? ""
        return encodeResult(OpenedMIDIResult(file: path, project: project, tempo: tempo, tracks: tracks, warnings: warnings))
    }

    /// Show or hide the Mixer with the control bar's Mixer button. Returns true only when
    /// this call changed it (so the caller puts it back), after the Mixer has `rows` strips.
    /// The button reports no on/off value (Logic 13), so the Mixer pane's presence tells;
    /// the visible button has only a description, its hidden twin a title, so match the description.
    static func showMixer(_ shown: Bool, rows: Int) async -> Bool {
        guard (AXLogicProElements.getMixerArea() != nil) != shown else { return false }
        // Logic can drop the press right after a menu or plug-in window closed (and the Mixer then stayed
        // open), so what counts is the Mixer itself, with a second press if the first did nothing.
        for _ in 0..<2 {
            guard let window = AXLogicProElements.mainWindow(),
                  let toolbar = AXHelpers.findChild(of: window, role: kAXToolbarRole),
                  let toggle = AXHelpers.findDescendant(of: toolbar, role: kAXCheckBoxRole, description: "Mixer", maxDepth: 3) else {
                return false
            }
            _ = AXHelpers.performAction(toggle, kAXPressAction)
            for _ in 0..<40 {
                let strips = AXLogicProElements.getMixerArea().map(AXHelpers.getChildren)
                if shown ? (strips?.count ?? 0) >= rows : strips == nil { return true }
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return true }
            }
            if (AXLogicProElements.getMixerArea() != nil) == shown { return true }
        }
        return false
    }
}

// MARK: - Tracks area read-back (logic_samples place)

extension AccessibilityChannel {
    /// Give the Tracks pane the keyboard focus. Edit > Paste goes to the focused window and pane: a
    /// plug-in window swallows it, and with the Mixer pane focused (after any click there) it is disabled.
    static func focusTracksPane() async -> ChannelResult {
        guard let app = AXLogicProElements.appRoot(), let window = AXLogicProElements.mainWindow() else {
            return .error("No Logic Pro project window")
        }
        guard let contents = AXHelpers.findDescendant(of: window, role: kAXGroupRole, description: "Tracks contents", maxDepth: 9) else {
            return .error("Cannot find the Tracks area (\"Tracks contents\") in Logic's window")
        }
        // "Tracks contents" and the elements around it, up to the pane's group "Tracks".
        func pane(of element: AXUIElement) -> [AXUIElement]? {
            var chain = [element]
            while let last = chain.last, chain.count < 12 {
                if AXHelpers.getRole(last) == kAXGroupRole, AXHelpers.getDescription(last) == "Tracks" { return chain }
                guard let parent: AXUIElement = AXHelpers.getAttribute(last, kAXParentAttribute) else { return nil }
                chain.append(parent)
            }
            return nil
        }
        func focused() -> Bool {
            guard let front: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedWindowAttribute), CFEqual(front, window),
                  let element: AXUIElement = AXHelpers.getAttribute(app, kAXFocusedUIElementAttribute) else { return false }
            return pane(of: element) != nil
        }
        if focused() { return .success("The Tracks area has the focus") }
        _ = AXHelpers.performAction(window, kAXRaiseAction)
        _ = AXHelpers.setAttribute(window, kAXMainAttribute, kCFBooleanTrue)
        for element in pane(of: contents) ?? [contents] {
            guard AXHelpers.setAttribute(element, kAXFocusedAttribute, kCFBooleanTrue) else { continue }
            for _ in 0..<10 {
                if focused() { return .success("Moved the focus to the Tracks area") }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        return .error("Could not move Logic's focus to the Tracks area; click an empty spot there and try again")
    }

    /// Lanes, regions, playhead and tempo as JSON (`ArrangeSnapshot`).
    static func arrangeSnapshot() -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow() else { return .error("No Logic Pro project window") }
        guard let contents = AXHelpers.findDescendant(of: window, role: kAXGroupRole, description: "Tracks contents", maxDepth: 9)
        else { return .error("Cannot find the Tracks area (\"Tracks contents\") in Logic's window") }

        var lanes: [ArrangeSnapshot.Lane] = []
        let headers = trackHeaderRows(in: window)
        for area in AXHelpers.getChildren(contents) where AXHelpers.getRole(area) == "AXLayoutArea" {
            guard let parsed = laneIdentity(area, headers: headers) else { continue }
            let regions = AXHelpers.getChildren(area).compactMap { item -> ArrangeSnapshot.Region? in
                guard AXHelpers.getRole(item) == "AXLayoutItem", let frame = AXHelpers.frame(item) else { return nil }
                return .init(name: AXHelpers.getDescription(item) ?? "", x: frame.minX, width: frame.width)
            }
            lanes.append(.init(index: parsed.index, name: parsed.name, regions: regions.sorted { $0.x < $1.x }))
        }

        var playhead: Double?
        if let ruler = AXHelpers.findDescendant(of: window, role: "AXLayoutArea", description: "Tracks time ruler", maxDepth: 9),
           let thumb = AXHelpers.findChild(of: ruler, description: "Playhead thumb"),
           let frame = AXHelpers.frame(thumb) {
            playhead = frame.midX
        }
        let tempo = AXLogicProElements.findTempoSlider(in: window).flatMap(AXSteppedSlider.rawValue)
        let snapshot = ArrangeSnapshot(tempo: tempo, playheadX: playhead, lanes: lanes)
        guard let data = try? JSONEncoder().encode(snapshot), let text = String(data: data, encoding: .utf8) else {
            return .error("Could not encode the Tracks area")
        }
        return .success(text)
    }
}
