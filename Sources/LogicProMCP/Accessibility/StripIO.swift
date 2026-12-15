import CoreGraphics
import Foundation

/// Pure helpers for choosing a mixer strip's input or output from Logic's slot menus.
/// Kept free of Accessibility calls so the matching rules can be unit tested.
enum StripIO {
    enum Slot: Equatable {
        case input
        case output
    }

    /// What is known about one button inside a channel strip.
    struct Candidate: Equatable {
        let y: CGFloat
        let description: String?
        let text: String?
    }

    static let noInput = "No Input"

    /// The menu item Logic shows for `target`. A bare number or range ("4", "1-2") means an input.
    static func inputTarget(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "none" || trimmed.lowercased() == "no input" { return noInput }
        if !trimmed.isEmpty, trimmed.allSatisfy({ $0.isNumber || $0 == "-" }) { return "Input \(trimmed)" }
        return trimmed
    }

    /// Text reduced to what identifies a slot choice. Logic shortens "Input 10" to
    /// "In 10" on narrow strips, so "input" is read as "in" and case, spaces and
    /// punctuation other than a range dash are ignored.
    static func squash(_ text: String) -> String {
        var reduced = String(text.lowercased().filter { $0.isLetter || $0.isNumber || $0 == "-" })
        if reduced.hasPrefix("input") { reduced = "in" + reduced.dropFirst(5) }
        return reduced
    }

    static func matches(slotText: String?, target: String) -> Bool {
        guard let slotText, !slotText.isEmpty else { return false }
        return squash(slotText) == squash(target)
    }

    /// The slot a button obviously belongs to, from its description or its text.
    static func classify(_ candidate: Candidate) -> Slot? {
        let description = (candidate.description ?? "").lowercased()
        if description.contains("input") { return .input }
        if description.contains("output") { return .output }
        let text = squash(candidate.text ?? "")
        if text == "noinput" { return .input }
        if text.hasPrefix("in"), text.dropFirst(2).first?.isNumber == true { return .input }
        if text.hasPrefix("out") || text.hasPrefix("stereoout") { return .output }
        return nil
    }

    /// "Bus 3" can sit in either slot, so it is only used when nothing is labelled.
    private static func isBus(_ candidate: Candidate) -> Bool {
        squash(candidate.text ?? "").hasPrefix("bus")
    }

    /// Index of the candidate that is the strip's `slot` button, or nil.
    /// Never guesses among unrelated buttons such as Setting, Group or Read.
    static func pick(_ slot: Slot, among candidates: [Candidate]) -> Int? {
        let ordered = candidates.indices.sorted { candidates[$0].y < candidates[$1].y }
        if let labelled = ordered.first(where: { classify(candidates[$0]) == slot }) { return labelled }
        let buses = ordered.filter { classify(candidates[$0]) == nil && isBus(candidates[$0]) }
        let otherLabelled = ordered.first { classify(candidates[$0]) != nil }
        switch slot {
        case .input:
            // The input slot sits above the output slot.
            guard let bus = buses.first else { return nil }
            if let other = otherLabelled, candidates[other].y < candidates[bus].y { return nil }
            return bus
        case .output:
            guard let bus = buses.last else { return nil }
            if let other = otherLabelled, candidates[other].y > candidates[bus].y { return nil }
            return bus
        }
    }
}
