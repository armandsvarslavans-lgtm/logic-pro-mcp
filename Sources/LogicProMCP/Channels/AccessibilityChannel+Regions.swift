import ApplicationServices
import Foundation

// MARK: - Regions in the Tracks area (logic_edit)

extension AccessibilityChannel {
    private static func regionLanes() -> [(name: String, items: [AXUIElement])]? {
        guard let window = AXLogicProElements.mainWindow(),
              let contents = AXHelpers.findDescendant(of: window, role: kAXGroupRole, description: "Tracks contents", maxDepth: 9)
        else { return nil }
        let headers = trackHeaderRows(in: window)
        return AXHelpers.getChildren(contents).compactMap { area in
            guard AXHelpers.getRole(area) == "AXLayoutArea", let name = laneIdentity(area, headers: headers)?.name else { return nil }
            return (name, AXHelpers.getChildren(area).filter { AXHelpers.getRole($0) == "AXLayoutItem" })
        }
    }

    /// The track header rows with their frames, 0-based Logic track numbers and names.
    static func trackHeaderRows(in window: AXUIElement) -> [(frame: CGRect, index: Int, name: String)] {
        guard let area = AXLogicProElements.getTrackHeaders(in: window) else { return [] }
        return AXHelpers.getChildren(area).compactMap { row in
            guard let frame = AXHelpers.frame(row),
                  let parsed = ArrangeSnapshot.lane(fromDescription: AXHelpers.getDescription(row) ?? "") else { return nil }
            return (frame, parsed.index, parsed.name)
        }
    }

    /// Which track a lane of the Tracks area belongs to. Logic can give a lane the description of another track
    /// (seen 22 Dec 2026: from an open folder stack down, every lane carried the name of the track six rows below
    /// it, while its frame and its regions belonged to the row at that height). The header rows' frames stay right,
    /// so a lane is named by the header at its height; its own description is used only when no header lines up.
    static func laneIdentity(_ area: AXUIElement, headers: [(frame: CGRect, index: Int, name: String)]) -> (index: Int, name: String)? {
        if let lane = AXHelpers.frame(area),
           let row = headers.first(where: { abs($0.frame.minY - lane.minY) < 2 && abs($0.frame.maxY - lane.maxY) < 2 }) {
            return (row.index, row.name)
        }
        return ArrangeSnapshot.lane(fromDescription: AXHelpers.getDescription(area) ?? "")
    }

    static func readRegions() -> RegionMap? {
        guard let lanes = regionLanes() else { return nil }
        return RegionMap(tracks: lanes.enumerated().map { index, lane in
            .init(index: index, name: lane.name, regions: lane.items.map { item in
                let name = AXHelpers.getDescription(item) ?? ""
                let selected: Bool = AXHelpers.getAttribute(item, kAXSelectedAttribute) ?? false
                return RegionMap.region(name: name, help: AXHelpers.getAttribute(item, kAXHelpAttribute) ?? "", selected: selected)
                    ?? .init(name: name, start: .init(bar: 0), end: .init(bar: 0), kind: "unreadable", selected: selected)
            })
        })
    }

    func regionMap() -> ChannelResult {
        guard let map = Self.readRegions() else {
            return .error("Cannot read the Tracks area of Logic's window; is a project open, with automation view off?")
        }
        guard let data = try? JSONEncoder().encode(map), let text = String(data: data, encoding: .utf8) else {
            return .error("Could not encode the regions")
        }
        return .success(text)
    }

    /// Select exactly the given regions (Logic takes AXSelected on a region, also in the background) and check it.
    func setRegionSelection(params: [String: String]) async -> ChannelResult {
        guard let raw = params["picks"]?.data(using: .utf8),
              let picks = try? JSONDecoder().decode(Set<RegionMap.Pick>.self, from: raw) else { return .error("Missing picks") }
        guard let lanes = Self.regionLanes() else { return .error("Cannot read the Tracks area of Logic's window") }
        for pass in [false, true] {   // first off, then on
            for (track, lane) in lanes.enumerated() {
                for (item, element) in lane.items.enumerated() where picks.contains(.init(track: track, item: item)) == pass {
                    let now: Bool = AXHelpers.getAttribute(element, kAXSelectedAttribute) ?? false
                    if now != pass { AXHelpers.setAttribute(element, kAXSelectedAttribute, pass ? kCFBooleanTrue : kCFBooleanFalse) }
                }
            }
        }
        for _ in 0..<20 {
            if Self.readRegions()?.selected == picks { return .success("Selected \(picks.count) region(s)") }
            try? await Task.sleep(for: .milliseconds(50))
        }
        let now = Self.readRegions()
        let refused = picks.subtracting(now?.selected ?? []).compactMap { pick in now?[pick].map { "“\($0.name)” on track \(pick.track)" } }
        let extra = (now?.selected ?? []).subtracting(picks).compactMap { pick in now?[pick].map { "“\($0.name)” on track \(pick.track)" } }
        return .error("Logic did not select exactly the \(picks.count) region(s) asked for"
            + (refused.isEmpty ? "" : "; it left out \(refused.sorted().prefix(5).joined(separator: ", ")). The folder region of a track stack cannot be selected this way")
            + (extra.isEmpty ? "" : "; also still selected: \(extra.sorted().prefix(5).joined(separator: ", "))"))
    }

    // MARK: Dialogs

    /// A dialog that blocks Logic: a modal window, or a sheet on the project window.
    private static func openDialog() -> AXUIElement? {
        guard let app = AXLogicProElements.appRoot() else { return nil }
        let windows: [AXUIElement] = AXHelpers.getAttribute(app, kAXWindowsAttribute) ?? []
        if let modal = windows.first(where: { AXHelpers.getAttribute($0, kAXModalAttribute) == true }) { return modal }
        return windows.lazy.flatMap(AXHelpers.getChildren).first { AXHelpers.getRole($0) == kAXSheetRole }
    }

    /// What the open dialog says ("" when there is none); `cancel` also presses its Cancel button.
    static func dialog(params: [String: String]) async -> ChannelResult {
        guard let dialog = openDialog() else { return .success("") }
        let controls = AXHelpers.getChildren(dialog)
        let words = controls.filter { AXHelpers.getRole($0) == kAXStaticTextRole }.compactMap { AXHelpers.getValue($0) as? String }
        var text = ([AXHelpers.getTitle(dialog) ?? ""] + words).filter { !$0.isEmpty }.joined(separator: ": ")
        if text.isEmpty { text = "a dialog" }
        if params["cancel"] == "true" {
            guard let cancel = controls.first(where: { AXHelpers.getTitle($0) == "Cancel" }) else { return .success("\(text) (still open: it has no Cancel button)") }
            _ = AXHelpers.performAction(cancel, kAXPressAction)
            for _ in 0..<40 where openDialog() != nil { try? await Task.sleep(for: .milliseconds(50)) }
            return .success("\(text) (\(openDialog() == nil ? "cancelled" : "still open"))")
        }
        return .success(text)
    }

    /// Splitting a MIDI region where notes sound on, Logic asks: Keep, Shorten or Split them. Answers with
    /// `notes` if the question comes within a second; does nothing otherwise.
    static func answerSplitNotes(params: [String: String]) async -> ChannelResult {
        let answer = ["keep": "Keep", "shorten": "Shorten", "split": "Split"][params["notes"] ?? ""] ?? "Split"
        for _ in 0..<20 {
            if let dialog = openDialog(), AXHelpers.getTitle(dialog) == "Notes Crossing Split Point" {
                let controls = AXHelpers.getChildren(dialog)
                guard let choice = controls.first(where: { AXHelpers.getRole($0) == kAXRadioButtonRole && AXHelpers.getTitle($0) == answer }),
                      let ok = controls.first(where: { AXHelpers.getTitle($0) == "OK" }) else { return .error("Logic's question about crossing notes looks different from what this server knows") }
                _ = AXHelpers.performAction(choice, kAXPressAction)
                for _ in 0..<20 where (AXHelpers.getValue(choice) as? NSNumber)?.boolValue != true { try? await Task.sleep(for: .milliseconds(50)) }
                guard (AXHelpers.getValue(choice) as? NSNumber)?.boolValue == true else { return .error("Could not choose \(answer) for the crossing notes") }
                _ = AXHelpers.performAction(ok, kAXPressAction)
                for _ in 0..<40 {
                    if openDialog() == nil { return .success("Crossing notes: \(answer)") }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return .error("Answered \(answer), but Logic's question is still open")
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .success("")
    }

    // MARK: Quantize

    /// Set Quantize in the Region inspector for the selected regions, and read it back there.
    static func quantizeRegions(params: [String: String]) async -> ChannelResult {
        guard let value = params["value"], !value.isEmpty else { return .error("Missing value") }
        guard let window = AXLogicProElements.mainWindow() else { return .error("No Logic Pro project window") }
        let opened = await Self.showInspector(true, in: window)
        let result = await Self.setQuantize(value, window: window)
        if opened { _ = await Self.showInspector(false, in: window) }
        return result
    }

    private static func setQuantize(_ value: String, window: AXUIElement) async -> ChannelResult {
        var opened: [AXUIElement] = []   // inspector sections opened here, closed again at the end
        defer { for section in opened.reversed() { _ = AXHelpers.performAction(section, kAXPressAction) } }
        for title in ["Region", "Quantize"] {
            for _ in 0..<20 {
                if let section = Self.inspectorButton(window, where: { $0 == title || $0.hasPrefix(title + ", ") }, hasState: true) {
                    if (AXHelpers.getValue(section) as? String) == "Collapsed" {
                        _ = AXHelpers.performAction(section, kAXPressAction)
                        opened.append(section)
                    }
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        func button() -> AXUIElement? { Self.inspectorButton(window, where: { $0.hasPrefix("Quantize, ") }, hasState: false) }
        func shown() -> String? { button().flatMap(AXHelpers.getDescription).map { String($0.dropFirst("Quantize, ".count)) } }
        var control: AXUIElement?
        for _ in 0..<20 where control == nil {
            control = button()
            if control == nil { try? await Task.sleep(for: .milliseconds(50)) }
        }
        guard let control else {
            return .error("The Region inspector shows no Quantize for the selected regions (audio needs Flex turned on for its track)")
        }
        let before = shown() ?? "?"
        _ = AXHelpers.performAction(control, kAXPressAction)   // can return an error while the menu is up
        var menu: AXUIElement?
        for _ in 0..<30 where menu == nil {
            try? await Task.sleep(for: .milliseconds(50))
            menu = Self.inspector(window).flatMap { AXHelpers.findDescendant(of: $0, role: kAXMenuRole, maxDepth: 10) }
        }
        guard let menu else {
            return .error("Logic did not open the Quantize menu (it shows \"\(before)\"; audio regions need Flex turned on for their track)")
        }
        let items = AXHelpers.getChildren(menu)
        let titles = items.map { AXHelpers.getTitle($0) ?? "" }
        guard let title = QuantizeValue.item(value, in: titles), let index = titles.firstIndex(of: title) else {
            _ = AXHelpers.performAction(menu, kAXCancelAction)
            return .error("No quantize value \(value). Logic offers: \(titles.filter { !$0.isEmpty && !$0.contains("Groove") }.joined(separator: ", "))")
        }
        _ = AXHelpers.performAction(items[index], kAXPressAction)
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(50))
            if let now = shown(), now == title || title.hasPrefix(now) {
                return .success("Quantize is \(title) (was \(before))")
            }
        }
        return .error("Picked \(title), but the Region inspector shows \(shown() ?? "nothing")")
    }

    private static func inspector(_ window: AXUIElement) -> AXUIElement? {
        AXHelpers.findChild(of: window, role: kAXGroupRole, description: "Inspector")
    }

    /// A button of the Region part of the inspector, which ends where the Track part begins.
    private static func inspectorButton(_ window: AXUIElement, where test: (String) -> Bool, hasState: Bool) -> AXUIElement? {
        guard let inspector = inspector(window),
              let area = AXHelpers.findDescendant(of: inspector, role: kAXScrollAreaRole, maxDepth: 6) else { return nil }
        for element in AXHelpers.getChildren(area) {
            let name = AXHelpers.getDescription(element) ?? ""
            if name.hasPrefix("Track, ") { return nil }
            for candidate in [element] + (AXHelpers.getRole(element) == kAXGroupRole ? AXHelpers.getChildren(element) : []) {
                guard AXHelpers.getRole(candidate) == kAXButtonRole, test(AXHelpers.getDescription(candidate) ?? "") else { continue }
                let state = AXHelpers.getValue(candidate) as? String
                if (state == "Collapsed" || state == "Expanded") == hasState { return candidate }
            }
        }
        return nil
    }

    /// Returns true only when this call changed it.
    private static func showInspector(_ shown: Bool, in window: AXUIElement) async -> Bool {
        guard (inspector(window) != nil) != shown,
              let toolbar = AXHelpers.findChild(of: window, role: kAXToolbarRole),
              let toggle = AXHelpers.findDescendant(of: toolbar, role: kAXCheckBoxRole, description: "Inspector", maxDepth: 3) else { return false }
        _ = AXHelpers.performAction(toggle, kAXPressAction)
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(50))
            if (inspector(window) != nil) == shown { return true }
        }
        return false
    }

    // MARK: Bounce in place

    private static func bounceSheet() -> AXUIElement? {
        guard let window = AXLogicProElements.mainWindow() else { return nil }
        return AXHelpers.getChildren(window).first { sheet in
            AXHelpers.getRole(sheet) == kAXSheetRole
                && AXHelpers.getChildren(sheet).contains { (AXHelpers.getValue($0) as? String) == "Bounce Regions in Place" }
        }
    }

    /// Fill in the "Bounce Regions in Place" sheet, which the menu item has just opened, and press OK.
    /// Every choice is read back first; if one does not take, the sheet is cancelled.
    static func bounceSheet(params: [String: String]) async -> ChannelResult {
        var sheet: AXUIElement?
        for _ in 0..<60 where sheet == nil {
            sheet = Self.bounceSheet()
            if sheet == nil { try? await Task.sleep(for: .milliseconds(50)) }
        }
        guard let sheet else { return .error("Logic did not open the Bounce Regions in Place sheet") }
        let controls = AXHelpers.getChildren(sheet)
        func cancel(_ message: String) -> ChannelResult {
            if let button = controls.first(where: { AXHelpers.getTitle($0) == "Cancel" }) { _ = AXHelpers.performAction(button, kAXPressAction) }
            return .error("\(message); the sheet was cancelled and nothing was bounced")
        }
        func isOn(_ element: AXUIElement) -> Bool { (AXHelpers.getValue(element) as? NSNumber)?.boolValue ?? false }
        func set(_ title: String, role: String, to on: Bool) async -> Bool {
            guard let control = controls.first(where: { AXHelpers.getRole($0) == role && AXHelpers.getTitle($0) == title }) else { return false }
            if isOn(control) == on { return true }
            _ = AXHelpers.performAction(control, kAXPressAction)
            for _ in 0..<20 {
                if isOn(control) == on { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return false
        }
        let source = ["mute": "Mute", "leave": "Leave", "delete": "Delete"][params["source"] ?? ""] ?? "Mute"
        guard await set(source, role: kAXRadioButtonRole, to: true) else { return cancel("Could not set Source to \(source)") }
        let destination = params["destination"] == "same" ? "Selected Track" : "New Track"
        guard await set(destination, role: kAXRadioButtonRole, to: true) else { return cancel("Could not set Destination to \(destination)") }
        let bypass = params["bypass_effects"] == "true"
        guard await set("Bypass Effect Plug-ins", role: kAXCheckBoxRole, to: bypass) else { return cancel("Could not set Bypass Effect Plug-ins") }
        guard let field = controls.first(where: { AXHelpers.getRole($0) == kAXTextFieldRole }) else { return cancel("The sheet has no name field") }
        if let name = params["name"], !name.isEmpty {
            AXHelpers.setAttribute(field, kAXValueAttribute, name as CFString)
            guard (AXHelpers.getValue(field) as? String) == name else { return cancel("Could not set the name to \(name)") }
        }
        let name = (AXHelpers.getValue(field) as? String) ?? ""
        guard let ok = controls.first(where: { AXHelpers.getTitle($0) == "OK" }) else { return cancel("The sheet has no OK button") }
        _ = AXHelpers.performAction(ok, kAXPressAction)
        for _ in 0..<60 {
            if Self.bounceSheet() == nil { return .success(name) }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return .error("Pressed OK, but the Bounce Regions in Place sheet is still open")
    }
}
