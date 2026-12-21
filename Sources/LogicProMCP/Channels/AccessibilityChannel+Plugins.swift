import AppKit
import ApplicationServices
import Foundation

// MARK: - Loading a plug-in by name into a Mixer slot (logic_mixer load_plugin)

extension AccessibilityChannel {
    /// Logic opens a slot's plug-in menu only for a real click, and that menu is not in the
    /// Accessibility tree (it is a window of its own, whose frame the window list gives). So: click the
    /// slot, type the name into the menu's search field, click the first result, then read every slot
    /// of the strip back. `name: "none"` picks "No Plug-in" instead. Logic must be in front.
    func loadPlugin(params: [String: String]) async -> ChannelResult {
        guard let indexText = params["track"], let index = Int(indexText), index >= 0 else {
            return .error("Missing or invalid 'track' parameter")
        }
        guard let name = params["name"]?.trimmingCharacters(in: .whitespacesAndNewlines), (1...100).contains(name.count),
              name.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
            return .error("name must be the plug-in's name as Logic lists it, e.g. \"Serum 2\" (1-100 characters), or \"none\"")
        }
        guard let target = PluginSlots.Target(params["slot"] ?? "instrument") else {
            return .error("slot must be \"instrument\" or an insert slot number 1-15")
        }

        let headerCount = AXLogicProElements.allTrackHeaders().count
        let mixerOpened = await Self.showMixer(true, rows: headerCount)
        let result = await loadPlugin(index: index, name: name, target: target, closeWindow: params["close_window"] != "false")
        if mixerOpened { _ = await Self.showMixer(false, rows: 0) }
        return result
    }

    private func loadPlugin(index: Int, name: String, target: PluginSlots.Target, closeWindow: Bool) async -> ChannelResult {
        guard let window = AXLogicProElements.mainWindow(),
              let mixer = AXLogicProElements.getMixerArea(in: window),
              let rail = AXLogicProElements.getTrackHeaders(in: window) else {
            return .error("Cannot reach Logic's Mixer; show it (press X in Logic) and try again")
        }
        let headers = AXHelpers.getChildren(rail)
        guard let binding = MixerStripTarget.track(
            index: index, trackNames: headers.map(AXValueExtractors.extractTrackName),
            stripNames: AXHelpers.getChildren(mixer).map(AXLogicProElements.stripName)
        ) else {
            return .error("Cannot match track \(index) to a unique mixer strip. Check logic://tracks (track names must be unique).")
        }
        let strip = { binding.resolve(in: AXHelpers.getChildren(mixer), name: AXLogicProElements.stripName) }
        let count = AXHelpers.getChildren(mixer).count
        // Logic names a track without a name of its own after its instrument or setting, so after the change
        // the strip may have a new name: take the one in the same place, if the strip count is unchanged.
        let stripAfter = { () -> AXUIElement? in
            let strips = AXHelpers.getChildren(mixer)
            return strips.count == count && strips.indices.contains(index) ? strips[index] : nil
        }
        let readSlots = { () -> PluginSlots.Layout? in strip().map { PluginSlots.Layout(AXHelpers.getChildren($0).map(Self.slotElement)) } }

        let label = target.label
        let who = "Track \(index) '\(binding.name)'"
        guard let stripElement = strip(), let layout = readSlots() else {
            return .error("The Mixer strip for track \(index) changed while reading it")
        }
        let slotIndex: Int
        switch layout.locate(target) {
        case .success(let i): slotIndex = i
        case .failure(let problem): return .error("\(who): \(problem.message)")
        }
        let removing = name.lowercased() == "none"
        let before = layout.plugin(at: slotIndex)
        if removing ? before == nil : PluginSlots.shows(before, plugin: name) {
            return .success("\(who): the \(label) already shows '\(before ?? "nothing")'")
        }

        // The control to click: an empty slot is itself the button; a filled one opens its menu from "list".
        let children = AXHelpers.getChildren(stripElement)
        guard children.indices.contains(slotIndex) else { return .error("The Mixer strip for track \(index) changed while reading it") }
        let slot = children[slotIndex]
        let button = AXHelpers.findChild(of: slot, description: "list") ?? slot
        guard let frame = AXHelpers.frame(button) else { return .error("The \(label) has no position on screen") }
        let center = CGPoint(x: frame.midX, y: frame.midY)

        guard await ProcessUtils.ensureLogicFrontmost() else {
            return .error("Could not bring Logic Pro to the front; the plug-in menu opens only for a click in Logic")
        }
        guard let app = AXLogicProElements.appRoot(), Self.elementAt(center, in: app).map({ CFEqual($0, button) || CFEqual($0, slot) }) == true else {
            return .error("Something covers the \(label) of track \(index) (a plug-in window?), or it is scrolled out of view; close or scroll and try again")
        }
        SyntheticInput.click(at: center)
        guard await Self.waitForMenu() else {
            return .error("Logic's plug-in menu did not open for the \(label) of track \(index)")
        }
        var results = 0
        if removing {
            guard Self.logicIsFrontmost(), let menu = Self.pluginMenuFrame() else {
                return .error("Logic's plug-in menu closed before 'No Plug-in' could be picked; the \(label) is unchanged")
            }
            SyntheticInput.click(at: PluginSlots.noPlugin(menu: menu))
        } else {
            // Type only into Logic: if another app came to the front the menu closed, and the keys would go there.
            guard Self.logicIsFrontmost() else { return .error("Logic lost the front before the search could be typed; nothing was typed") }
            SyntheticInput.type(name)
            try? await Task.sleep(for: .milliseconds(700))
            guard Self.logicIsFrontmost(), let menu = Self.pluginMenuFrame() else {
                return .error("Logic's plug-in menu closed before a result could be picked; the \(label) is unchanged")
            }
            guard let pick = PluginSlots.firstResult(menu: menu) else {
                SyntheticInput.key(53)
                return .error("Logic's plug-in menu found nothing for '\(name)'. logic_mixer plugins lists the installed names.")
            }
            results = PluginSlots.resultRows(menuHeight: menu.height)
            // Rest on the result first: nearly every plug-in has a format menu, and that is what to click.
            SyntheticInput.move(to: pick)
            var format: CGRect?
            for _ in 0..<16 where format == nil {
                try? await Task.sleep(for: .milliseconds(50))
                format = PluginSlots.submenu(of: menu, among: Self.menuFrames())
            }
            guard Self.logicIsFrontmost() else {
                return .error("Logic lost the front before a result could be picked; the \(label) is unchanged")
            }
            SyntheticInput.click(at: format.map(PluginSlots.firstFormat) ?? pick)
        }

        // Read back. A plug-in can take seconds to load.
        var after = layout
        for _ in 0..<60 {
            try? await Task.sleep(for: .milliseconds(200))
            guard let changed = stripAfter() else { continue }
            after = PluginSlots.Layout(AXHelpers.getChildren(changed).map(Self.slotElement))
            if after.plugins != layout.plugins { break }
        }
        if Self.pluginMenuFrame() != nil, Self.logicIsFrontmost() { SyntheticInput.key(53) }   // Escape a menu left open

        let changes = layout.changes(to: after)
        let ok: Bool
        switch after.locate(target) {
        case .success(let i):
            let now = after.plugin(at: i)
            ok = removing ? now == nil : PluginSlots.shows(now, plugin: name)
        case .failure:
            ok = removing   // Logic drops empty slots at the end of the strip
        }
        let changed = changes.isEmpty ? "nothing changed on the strip" : "the strip changed: " + changes.joined(separator: "; ")
        guard ok else {
            return .error("\(who): the \(label) does not show '\(removing ? "nothing" : name)'; \(changed)."
                + (changes.isEmpty ? "" : " Edit > Undo puts it back."))
        }
        var closed = ""
        let nameNow = stripAfter().flatMap(AXLogicProElements.stripName) ?? binding.name
        if nameNow != binding.name { closed = " Logic renamed the track to '\(nameNow)'." }
        if !removing, closeWindow {
            // A plug-in's window can open a few seconds after the slot shows its name (Avenger's does).
            for _ in 0..<15 {
                if Self.closePluginWindow(named: nameNow) { closed += " Closed the plug-in window Logic opened."; break }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        let others = results > 1 ? " Logic's search listed \(results) results; the first was picked." : ""
        return .success("\(who): \(changed).\(closed)\(others)")
    }

    /// One strip element, as `PluginSlots` sees it.
    static func slotElement(_ element: AXUIElement) -> PluginSlots.Element {
        let frame = AXHelpers.frame(element)
        let y = frame?.minY ?? 0
        let description = AXHelpers.getDescription(element)
        let role = AXHelpers.getRole(element)
        if role == kAXButtonRole, description == "MIDI plug-in" { return .init(kind: .midiSlot, y: y) }
        // An empty instrument slot is a plain button that does not offer the "Open plug-in menu" action.
        if role == kAXButtonRole, description == "Instrument" { return .init(kind: .slot(plugin: nil), y: y) }
        // Logic puts 1-point "insert bar" buttons between filled slots, with the same menu action.
        if role == kAXButtonRole, description != "insert bar", (frame?.height ?? 0) >= 5, offersPluginMenu(element) {
            return .init(kind: .emptyInsert, y: y)
        }
        if role == kAXGroupRole,
           let list = AXHelpers.findChild(of: element, description: "list"), offersPluginMenu(list),
           AXHelpers.findChild(of: element, description: "bypass") != nil {
            return .init(kind: .slot(plugin: description), y: y)
        }
        return .init(kind: .other, y: y)
    }

    private static func offersPluginMenu(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        guard AXUIElementCopyActionNames(element, &names) == .success, let actions = names as? [String] else { return false }
        return actions.contains { $0.contains("Open plug-in menu") }
    }

    private static func elementAt(_ point: CGPoint, in app: AXUIElement) -> AXUIElement? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success else { return nil }
        return hit
    }

    private static func logicIsFrontmost() -> Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.logic10"
    }

    /// The frame of Logic's open pop-up menu (a layer-101 window of Logic's), in the same coordinates as
    /// Accessibility frames; nil when none is open.
    static func pluginMenuFrame() -> CGRect? { menuFrames().first }

    /// Every open menu of Logic's, front first (a submenu comes before the menu it belongs to).
    static func menuFrames() -> [CGRect] {
        guard let logic = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.logic10").first,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        return list.compactMap { info in
            guard (info[kCGWindowOwnerPID as String] as? Int32) == logic.processIdentifier,
                  (info[kCGWindowLayer as String] as? Int) == PluginSlots.menuLayer,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return nil }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)
        }
    }

    private static func waitForMenu() async -> Bool {
        for _ in 0..<20 {
            if pluginMenuFrame() != nil { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Logic titles a plug-in window with the track's name; press its close button.
    private static func closePluginWindow(named title: String) -> Bool {
        guard let app = AXLogicProElements.appRoot() else { return false }
        let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
        var closed = false
        for window in windows where AXHelpers.getTitle(window) == title && !AXLogicProElements.isMainWindow(window) {
            if let close: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute) {
                closed = AXHelpers.performAction(close, kAXPressAction) || closed
            }
        }
        return closed
    }
}

/// Real mouse clicks and typing, for the few Logic controls that ignore Accessibility actions.
enum SyntheticInput {
    static func move(to point: CGPoint) {
        CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
                mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
    }

    static func click(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        move(to: point)
        usleep(200_000)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(60_000)
        }
    }

    static func type(_ text: String) {
        let source = CGEventSource(stateID: .hidSystemState)
        for unit in text.utf16 {
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: down)
                var character = unit
                event?.keyboardSetUnicodeString(stringLength: 1, unicodeString: &character)
                event?.post(tap: .cghidEventTap)
                usleep(15_000)
            }
        }
    }

    static func key(_ code: CGKeyCode) {
        let source = CGEventSource(stateID: .hidSystemState)
        for down in [true, false] {
            CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)?.post(tap: .cghidEventTap)
            usleep(20_000)
        }
    }
}
