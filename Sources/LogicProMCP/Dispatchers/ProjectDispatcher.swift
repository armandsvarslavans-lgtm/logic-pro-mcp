import Foundation
import MCP

struct ProjectDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "new":
            let result = await router.route(operation: "project.new")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "open":
            let path: String
            switch InputValidation.logicProjectPath(params, mustExist: true) {
            case .success(let validatedPath):
                path = validatedPath
            case .failure(let message):
                return CallTool.Result(content: [.text(message)], isError: true)
            }
            let result = await router.route(
                operation: "project.open",
                params: ["path": path]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "open_midi":
            return await openMIDI(params: params, router: router)

        case "save":
            let result = await router.route(operation: "project.save")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "save_as":
            let path: String
            switch InputValidation.logicProjectPath(params, mustExist: false) {
            case .success(let validatedPath):
                path = validatedPath
            case .failure(let message):
                return CallTool.Result(content: [.text(message)], isError: true)
            }
            let result = await router.route(
                operation: "project.save_as",
                params: ["path": path]
            )
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "close":
            let result = await router.route(operation: "project.close")
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "launch":
            if ProcessUtils.isLogicProRunning {
                return CallTool.Result(content: [.text("Logic Pro is already running")], isError: false)
            }
            let scripts = ServerConfig.logicProBundleIDs.map {
                "tell application id \"\($0)\" to activate"
            } + ["tell application \"\(ServerConfig.logicProProcessName)\" to activate"]

            for script in scripts where (try? runAppleScript(script)) == true {
                return CallTool.Result(content: [.text("Logic Pro launched")], isError: false)
            }

            if ProcessUtils.isLogicProRunning {
                return CallTool.Result(content: [.text("Logic Pro launched")], isError: false)
            }
            return CallTool.Result(content: [.text("Failed to launch Logic Pro")], isError: true)

        case "quit":
            if !ProcessUtils.isLogicProRunning {
                return CallTool.Result(content: [.text("Logic Pro is not running")], isError: false)
            }
            do {
                if try runAppleScript("tell \(ProcessUtils.logicProAppleScriptTarget) to quit") {
                    return CallTool.Result(content: [.text("Logic Pro quit")], isError: false)
                }
                return CallTool.Result(content: [.text("Failed to quit Logic Pro")], isError: true)
            } catch {
                return CallTool.Result(content: [.text("Failed to quit Logic Pro: \(error)")], isError: true)
            }

        default:
            return CallTool.Result(
                content: [.text("Unknown project command: \(command). Available: new, open, open_midi, save, save_as, close, launch, quit")],
                isError: true
            )
        }
    }

    /// Opens a MIDI file in Logic as a new project: an existing file ({path}) or one
    /// written here from {tempo, time_signature, tracks}. Logic closes the open project
    /// first and asks to save it if it has changes.
    private static func openMIDI(params: [String: Value], router: ChannelRouter) async -> CallTool.Result {
        func failure(_ message: String) -> CallTool.Result {
            CallTool.Result(content: [.text(message)], isError: true)
        }
        var routed: [String: String] = [:]
        if let raw = params["path"]?.stringValue {
            guard params["tracks"] == nil else { return failure("Give either path (an existing .mid) or tracks, not both") }
            let path = (raw as NSString).expandingTildeInPath
            guard ["mid", "midi"].contains(URL(fileURLWithPath: path).pathExtension.lowercased()) else {
                return failure("path must point to a .mid file")
            }
            guard FileManager.default.fileExists(atPath: path) else { return failure("path does not exist: \(path)") }
            routed["path"] = path
        } else {
            let song: MIDIFileSong
            switch MIDIFile.song(from: params) {
            case .success(let parsed): song = parsed
            case .failure(let message): return failure(message)
            }
            let url: URL
            if let raw = params["file"]?.stringValue {
                url = URL(fileURLWithPath: (raw as NSString).expandingTildeInPath)
                guard url.pathExtension.lowercased() == "mid" else { return failure("file must end in .mid") }
                var isDirectory = ObjCBool(false)
                guard FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path, isDirectory: &isDirectory),
                      isDirectory.boolValue else {
                    return failure("file's folder does not exist: \(url.deletingLastPathComponent().path)")
                }
            } else {
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent("LogicProMCP-MIDI", isDirectory: true)
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
                url = folder.appendingPathComponent("song-\(stamp).mid")
            }
            do {
                try MIDIFile.encode(song).write(to: url)
            } catch {
                return failure("Could not write \(url.path): \(error.localizedDescription)")
            }
            routed["path"] = url.path
            routed["tempo"] = String(song.tempo)
            if params["rename"]?.boolValue != false,
               let names = try? JSONEncoder().encode(song.tracks.map(\.name)) {
                routed["names"] = String(data: names, encoding: .utf8)
            }
        }
        let result = await router.route(operation: "project.open_midi", params: routed)
        return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)
    }

    private static func runAppleScript(_ script: String) throws -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", script]
        try process.run()
        let deadline = Date().addingTimeInterval(ServerConfig.appleScriptTimeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        guard !process.isRunning else {
            process.terminate()
            throw NSError(
                domain: "LogicProMCP.AppleScript",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "AppleScript timed out"]
            )
        }
        return process.terminationStatus == 0
    }
}
