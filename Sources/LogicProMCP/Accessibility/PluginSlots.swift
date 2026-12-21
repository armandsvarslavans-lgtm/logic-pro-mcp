import CoreGraphics
import Foundation

/// Where a Mixer strip's plug-in slots are, from its elements (Logic 13). Pure, so it can be tested.
/// A slot is a button that offers "Open plug-in menu…" (an empty slot) or a group named after the
/// plug-in (e.g. "Splice Bri", cut to 10 characters) holding bypass / open / list buttons.
/// The MIDI plug-in slot sits above the instrument slot; audio insert slots run below it, top first.
/// Logic keeps an emptied slot in its place (an empty button between filled ones), so insert numbers
/// count those gaps, as Logic's own slot numbers do. The last empty slot is the next free one.
enum PluginSlots {
    struct Element: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            /// A plug-in slot; `plugin` is the name it shows, nil when empty.
            case slot(plugin: String?)
            /// An empty audio insert slot (button "audio plug-in"): never the instrument slot.
            case emptyInsert
            case midiSlot
            case other
        }
        var kind: Kind
        /// Top edge, screen points (larger is lower).
        var y: Double
    }

    enum Target: Equatable, Sendable {
        case instrument
        case insert(Int)   // 1-based

        init?(_ text: String) {
            if text.lowercased() == "instrument" { self = .instrument; return }
            guard let n = Int(text), (1...15).contains(n) else { return nil }
            self = .insert(n)
        }

        var label: String {
            switch self {
            case .instrument: return "instrument slot"
            case .insert(let n): return "insert slot \(n)"
            }
        }
    }

    /// A strip's slots, as read from its elements.
    struct Layout: Equatable, Sendable {
        let elements: [Element]

        init(_ elements: [Element]) { self.elements = elements }

        /// The index (in `elements`) of the instrument slot: the first slot below the MIDI plug-in slot.
        /// nil on strips without a MIDI slot (audio tracks), or when that first slot is an audio insert.
        var instrument: Int? {
            guard let midi = elements.first(where: { $0.kind == .midiSlot }),
                  let first = slotIndices.filter({ elements[$0].y > midi.y }).min(by: { elements[$0].y < elements[$1].y }),
                  elements[first].kind != .emptyInsert else { return nil }
            return first
        }

        /// Audio insert slots, top first: every slot below the instrument slot (or every slot when there is none).
        var inserts: [Int] {
            let instrument = instrument
            let floor = instrument.map { elements[$0].y } ?? -Double.infinity
            return slotIndices.filter { $0 != instrument && elements[$0].y > floor }.sorted { elements[$0].y < elements[$1].y }
        }

        func plugin(at index: Int) -> String? {
            guard elements.indices.contains(index), case .slot(let plugin) = elements[index].kind else { return nil }
            return plugin
        }

        /// What each slot shows: "instrument" and "insert N", with nil for empty.
        var plugins: [String: String?] {
            var result: [String: String?] = [:]
            if let i = instrument { result[Target.instrument.label] = .some(plugin(at: i)) }
            for (n, i) in inserts.enumerated() { result[Target.insert(n + 1).label] = .some(plugin(at: i)) }
            return result
        }

        func locate(_ target: Target) -> Result<Int, SlotError> {
            switch target {
            case .instrument:
                guard let i = instrument else { return .failure(.noInstrumentSlot) }
                return .success(i)
            case .insert(let n):
                let slots = inserts
                guard slots.indices.contains(n - 1) else { return .failure(.noInsert(n, available: slots.count)) }
                return .success(slots[n - 1])
            }
        }

        /// "insert slot 2: 'Pro-Q 4' (was empty)" for every slot that differs, in slot order.
        func changes(to after: Layout) -> [String] {
            let old = plugins, new = after.plugins
            let order = [Target.instrument.label] + (1...15).map { Target.insert($0).label }
            return order.compactMap { key in
                let a = old[key] ?? nil, b = new[key] ?? nil
                guard a != b, old[key] != nil || b != nil else { return nil }
                return "\(key): '\(b ?? "empty")' (was \(a.map { "'\($0)'" } ?? "empty"))"
            }
        }

        private var slotIndices: [Int] {
            elements.indices.filter {
                switch elements[$0].kind {
                case .slot, .emptyInsert: return true
                case .midiSlot, .other: return false
                }
            }
        }
    }

    enum SlotError: Error, Equatable {
        case noInstrumentSlot
        case noInsert(Int, available: Int)

        var message: String {
            switch self {
            case .noInstrumentSlot: return "This track has no instrument slot (only software instrument tracks do)"
            case .noInsert(let n, let available):
                return "Insert slot \(n) is not shown; this strip shows \(available) (up to the first empty slot after the filled ones)"
            }
        }
    }

    /// How many characters of a plug-in's name a Mixer slot shows (Logic 13).
    static let shownLength = 10

    /// Logic shows a plug-in's name cut to 10 characters ("Splice Bri" for "Splice Bridge"): true when
    /// the shown name is the wanted one, or a cut-short start of it. A shorter name that is only a start
    /// ("Serum" for "Serum 2") is another plug-in.
    static func shows(_ shown: String?, plugin wanted: String) -> Bool {
        guard let shown else { return false }
        let a = shown.lowercased().trimmingCharacters(in: .whitespaces)
        let b = wanted.lowercased().trimmingCharacters(in: .whitespaces)
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        let aa = a.hasSuffix("…") ? String(a.dropLast()) : a
        return (aa.count >= shownLength - 1 || a.hasSuffix("…")) && b.hasPrefix(aa) && aa.count < b.count
    }

    /// Logic's plug-in menu is a window of its own (layer 101) and not in the Accessibility tree. After a
    /// search it holds the search field and one 22-point row per result (Logic 13, measured: 65 points
    /// tall with one result, 87 with two). Where to click the first result, from the menu's frame
    /// (y down from the top of the main screen); nil when the menu shows no result.
    static func firstResult(menu: CGRect) -> CGPoint? {
        guard resultRows(menuHeight: menu.height) >= 1 else { return nil }
        return CGPoint(x: menu.minX + min(60, menu.width / 3), y: menu.minY + 48)
    }

    static func resultRows(menuHeight: Double) -> Int {
        max(0, Int(((menuHeight - 43) / 22).rounded()))
    }

    /// A search result that has channel formats ("Compressor ▸ Stereo / Dual Mono") opens a second menu beside
    /// it when the pointer rests on it, and a click on the result itself then loads nothing: pick the format.
    /// 5 points of padding and 22-point rows (measured: 54 points tall with two rows); the first is the
    /// format that fits the strip.
    static func firstFormat(submenu: CGRect) -> CGPoint {
        CGPoint(x: submenu.midX, y: submenu.minY + 16)
    }

    /// The format menu among Logic's open menus: the one that is not the plug-in menu itself.
    static func submenu(of menu: CGRect, among open: [CGRect]) -> CGRect? {
        open.first { $0 != menu && $0.minY >= menu.minY - 30 && ($0.maxX <= menu.minX + 30 || $0.minX >= menu.maxX - 30) }
    }

    /// A filled slot's menu, before any search: search field, the current plug-in, then "No Plug-in"
    /// (measured 82 points below the menu's top).
    static func noPlugin(menu: CGRect) -> CGPoint {
        CGPoint(x: menu.minX + min(60, menu.width / 3), y: menu.minY + 82)
    }

    /// Logic's menu layer (CGWindowLevel of pop-up menus).
    static let menuLayer = 101
}
