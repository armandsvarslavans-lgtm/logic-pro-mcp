import Foundation
import MCP

struct NavigateDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "create_marker":
            let name = params["name"]?.stringValue ?? "Marker"
            let result = await router.route(
                operation: "nav.create_marker",
                params: ["name": name]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "zoom_to_fit":
            let result = await router.route(operation: "nav.zoom_to_fit")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "toggle_view":
            let view = params["view"]?.stringValue ?? "mixer"
            let operation: String
            switch view {
            case "mixer": operation = "view.toggle_mixer"
            case "piano_roll": operation = "view.toggle_piano_roll"
            case "score": operation = "view.toggle_score_editor"
            case "step_editor": operation = "view.toggle_step_editor"
            case "library": operation = "view.toggle_library"
            case "inspector": operation = "view.toggle_inspector"
            case "automation": operation = "automation.toggle_view"
            default:
                return CallTool.Result(
                    content: [.text("Unknown view: \(view). Available: mixer, piano_roll, score, step_editor, library, inspector, automation")],
                    isError: true
                )
            }
            let result = await router.route(operation: operation)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "menu":
            let listing = params["list"]?.boolValue == true
            var given: [String]? = params["path"]?.arrayValue?.compactMap(\.stringValue)
            // Listing with no path (or an empty one) means the menu bar itself.
            if listing, given?.isEmpty ?? (params["path"] == nil) { given = [""] }
            guard let items = given, !items.isEmpty,
                  items == [""] || items.count == params["path"]?.arrayValue?.count,
                  items == [""] || items.allSatisfy({ !$0.isEmpty && $0.count <= 255 }), items.count <= 8,
                  let data = try? JSONEncoder().encode(items), let encoded = String(data: data, encoding: .utf8) else {
                return CallTool.Result(
                    content: [.text("menu needs path: the menu titles from the menu bar down, e.g. [\"Track\", \"New Audio Track\"]")],
                    isError: true
                )
            }
            let result = await router.route(operation: "nav.menu", params: ["path": encoded, "list": String(listing)])
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        default:
            return CallTool.Result(
                content: [.text("Unknown navigate command: \(command). Available: toggle_view, zoom_to_fit, create_marker, menu")],
                isError: true
            )
        }
    }
}
