import AppKit
import ApplicationServices
import Foundation

// MARK: - A plug-in's Setting menu (logic_mixer load_preset / presets)

extension AccessibilityChannel {
    /// Open the plug-in window of a Mixer slot and pick `setting` from its Setting menu, or with
    /// `list: "true"` only list the menu. The menu is in the Accessibility tree (a child of the plug-in
    /// window), unlike the slot's plug-in menu. Logic shows the loaded setting's name in the same control.
    func pluginSetting(params: [String: String]) async -> ChannelResult {
        guard let index = params["track"].flatMap(Int.init), index >= 0 else { return .error("Missing or invalid 'track' parameter") }
        guard let target = PluginSlots.Target(params["slot"] ?? "instrument") else { return .error("slot must be \"instrument\" or an insert slot number 1-15") }
        let listing = params["list"] == "true"
        let wanted = params["setting"] ?? ""
        guard listing || !wanted.isEmpty else { return .error("Missing 'setting' parameter") }

        let mixerOpened = await Self.showMixer(true, rows: AXLogicProElements.allTrackHeaders().count)
        let result = await pluginSetting(index: index, target: target, wanted: listing ? nil : wanted, shownAs: params["shown_as"], closeWindow: params["close_window"] != "false")
        if mixerOpened { _ = await Self.showMixer(false, rows: 0) }
        return result
    }

    /// The plug-in name a slot shows (cut to 10 characters), "" when the slot is empty.
    func slotPlugin(params: [String: String]) async -> ChannelResult {
        guard let index = params["track"].flatMap(Int.init), let target = PluginSlots.Target(params["slot"] ?? "instrument") else { return .error("Missing or invalid 'track' or 'slot'") }
        let mixerOpened = await Self.showMixer(true, rows: AXLogicProElements.allTrackHeaders().count)
        defer { if mixerOpened { Task { _ = await Self.showMixer(false, rows: 0) } } }
        switch Self.slot(index: index, target: target) {
        case .success(let slot): return .success(slot.plugin ?? "")
        case .failure(let message): return .error(message)
        }
    }

    private struct Slot {
        let trackName: String
        let element: AXUIElement
        let plugin: String?
    }

    private static func trackName(_ index: Int) -> String? {
        let headers = AXLogicProElements.allTrackHeaders()
        return headers.indices.contains(index) ? AXValueExtractors.extractTrackName(from: headers[index]) : nil
    }

    private static func slot(index: Int, target: PluginSlots.Target) -> Validation<Slot> {
        guard let window = AXLogicProElements.mainWindow(), let mixer = AXLogicProElements.getMixerArea(in: window),
              let rail = AXLogicProElements.getTrackHeaders(in: window) else {
            return .failure("Cannot reach Logic's Mixer; show it (press X in Logic) and try again")
        }
        let strips = AXHelpers.getChildren(mixer)
        guard let binding = MixerStripTarget.track(
            index: index, trackNames: AXHelpers.getChildren(rail).map(AXValueExtractors.extractTrackName),
            stripNames: strips.map(AXLogicProElements.stripName)
        ), let strip = binding.resolve(in: strips, name: AXLogicProElements.stripName) else {
            return .failure("Cannot match track \(index) to a unique mixer strip. Check logic://tracks (track names must be unique).")
        }
        let children = AXHelpers.getChildren(strip)
        let layout = PluginSlots.Layout(children.map(slotElement))
        switch layout.locate(target) {
        case .success(let i): return .success(Slot(trackName: binding.name, element: children[i], plugin: layout.plugin(at: i)))
        case .failure(let problem): return .failure("Track \(index) '\(binding.name)': \(problem.message)")
        }
    }

    /// The open plug-in window that shows `plugin` for the track: titled with the track's name, the plug-in's
    /// full name in a text at the bottom.
    private static func pluginWindow(track: String, plugin: String) -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot() else { return nil }
        let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
        return windows.first { window in
            guard AXHelpers.getTitle(window) == track, !AXLogicProElements.isMainWindow(window), settingControl(window) != nil else { return false }
            return AXHelpers.getChildren(window).contains {
                guard AXHelpers.getRole($0) == kAXStaticTextRole, let text: String = AXHelpers.getAttribute($0, kAXValueAttribute) else { return false }
                return PluginSlots.shows(plugin, plugin: text)
            }
        }
    }

    /// The Setting menu's button: the leftmost pop-up button. Plug-ins with a side chain have a second one,
    /// "Side Chain", further right and earlier among the window's children.
    private static func settingControl(_ window: AXUIElement) -> AXUIElement? {
        AXHelpers.getChildren(window).filter { AXHelpers.getRole($0) == kAXPopUpButtonRole }
            .min { (AXHelpers.frame($0)?.minX ?? .infinity) < (AXHelpers.frame($1)?.minX ?? .infinity) }
    }

    private static func settingName(_ window: AXUIElement) -> String? {
        settingControl(window).flatMap { AXHelpers.getAttribute($0, kAXValueAttribute) }
    }

    private func pluginSetting(index: Int, target: PluginSlots.Target, wanted: String?, shownAs: String?, closeWindow: Bool) async -> ChannelResult {
        let slot: Slot
        switch Self.slot(index: index, target: target) {
        case .success(let found): slot = found
        case .failure(let message): return .error(message)
        }
        let who = "Track \(index) '\(slot.trackName)'"
        guard let plugin = slot.plugin else { return .error("\(who): the \(target.label) is empty; load a plug-in first (load_plugin)") }
        guard await ProcessUtils.ensureLogicFrontmost() else { return .error("Could not bring Logic Pro to the front") }

        // "open" toggles the window, so press it only when the window is not there.
        var opened = false
        if Self.pluginWindow(track: slot.trackName, plugin: plugin) == nil {
            guard let button = AXHelpers.findChild(of: slot.element, description: "open"), AXHelpers.performAction(button, kAXPressAction) else {
                return .error("\(who): could not open \(plugin)'s window")
            }
            opened = true
        }
        var found: AXUIElement?
        for _ in 0..<50 {
            found = Self.pluginWindow(track: slot.trackName, plugin: plugin)
            if found != nil { break }
            try? await Task.sleep(for: .milliseconds(200))
        }
        guard let window = found, let control = Self.settingControl(window) else { return .error("\(who): \(plugin)'s window did not open within 10 s") }
        defer {
            if opened, closeWindow, let close: AXUIElement = AXHelpers.getAttribute(window, kAXCloseButtonAttribute) { _ = AXHelpers.performAction(close, kAXPressAction) }
        }
        let before = Self.settingName(window) ?? "?"

        // The press does not return until the menu closes, so let it time out; the menu shows either way.
        AXUIElementSetMessagingTimeout(control, 0.5)
        _ = AXUIElementPerformAction(control, kAXPressAction as CFString)
        AXUIElementSetMessagingTimeout(control, 0)
        var menu: AXUIElement?
        for _ in 0..<20 {
            menu = AXHelpers.findChild(of: window, role: kAXMenuRole) ?? AXHelpers.findChild(of: control, role: kAXMenuRole)
            if menu != nil { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let menu else { return .error("\(who): \(plugin)'s Setting menu did not open") }
        guard let items = Self.settingItems(menu) else {
            _ = AXHelpers.performAction(menu, kAXCancelAction)
            return .error("\(who): the menu that opened in \(plugin)'s window is not its Setting menu; nothing was picked")
        }
        guard let wanted else {
            _ = AXHelpers.performAction(menu, kAXCancelAction)
            let names = items.map(\.path)
            return .success((["\(who): \(plugin) shows '\(before)'; its Setting menu has \(names.count) settings"] + names).joined(separator: "\n"))
        }
        let matches = items.filter { $0.path.compare(wanted, options: .caseInsensitive) == .orderedSame || $0.title.compare(wanted, options: .caseInsensitive) == .orderedSame }
        guard matches.count == 1, let item = matches.first else {
            _ = AXHelpers.performAction(menu, kAXCancelAction)
            if matches.count > 1 { return .error("\(who): '\(wanted)' is in \(plugin)'s Setting menu more than once; give one of: " + matches.map(\.path).joined(separator: ", ")) }
            let near = items.filter { $0.path.localizedCaseInsensitiveContains(wanted) }.prefix(10).map(\.path)
            return .error("\(who): \(plugin)'s Setting menu has no '\(wanted)'" + (near.isEmpty ? "" : "; similar: " + near.joined(separator: ", ")))
        }
        let enabled: Bool = AXHelpers.getAttribute(item.element, kAXEnabledAttribute) ?? true
        guard enabled else {
            _ = AXHelpers.performAction(menu, kAXCancelAction)
            return .error("\(who): Logic has '\(item.title)' greyed out; close any open dialog in Logic and try again")
        }
        AXUIElementSetMessagingTimeout(item.element, 2)
        _ = AXUIElementPerformAction(item.element, kAXPressAction as CFString)

        // Serum reports the name stored inside the preset, which can differ from the menu's (the file's).
        let expected = [item.title, shownAs].compactMap { $0 }
        var shown = before
        for _ in 0..<50 {
            try? await Task.sleep(for: .milliseconds(200))
            shown = Self.settingName(window) ?? shown
            if expected.contains(shown) { break }
        }
        guard expected.contains(shown) else { return .error("\(who): picked '\(item.title)', but \(plugin) still shows '\(shown)'") }
        var renamed = ""
        if let now = Self.trackName(index), now != slot.trackName { renamed = " Logic renamed the track to '\(now)'." }
        return .success("\(who): \(plugin) now shows the setting '\(shown)' (was '\(before)').\(renamed)")
    }

    /// The menu's settings with their submenu path. Logic's own commands come first ("Load…" to "Delete"),
    /// then the settings; nil for a menu without those commands, which is some other menu.
    private static func settingItems(_ menu: AXUIElement) -> [(title: String, path: String, element: AXUIElement)]? {
        func walk(_ menu: AXUIElement, _ prefix: String, _ depth: Int) -> [(title: String, path: String, element: AXUIElement)] {
            AXHelpers.getChildren(menu).flatMap { item -> [(title: String, path: String, element: AXUIElement)] in
                guard let title = AXHelpers.getTitle(item), !title.isEmpty else { return [] }
                if let submenu = AXHelpers.findChild(of: item, role: kAXMenuRole) { return depth == 0 ? [] : walk(submenu, prefix + title + "/", depth - 1) }
                return [(title, prefix + title, item)]
            }
        }
        let all = walk(menu, "", 4)
        guard all.contains(where: { $0.path.hasPrefix("Load") }), let last = all.firstIndex(where: { $0.path == "Delete" }) else { return nil }
        return Array(all[(last + 1)...])
    }
}
