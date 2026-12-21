import Foundation
import MCP

struct SystemDispatcher {
    static func handle(
        command: String,
        params: [String: Value],
        router: ChannelRouter,
        cache: StateCache
    ) async -> CallTool.Result {
        switch command {
        case "health":
            let report = await router.healthReport()
            var entries: [[String: String]] = []
            for (id, health) in report.sorted(by: { $0.key.rawValue < $1.key.rawValue }) {
                entries.append([
                    "channel": id.rawValue,
                    "available": String(health.available),
                    "latency_ms": health.latencyMs.map { String(format: "%.1f", $0) } ?? "N/A",
                    "detail": health.detail,
                ])
            }
            let snap = await cache.snapshot()
            let cacheInfo: [String: String] = [
                "poll_mode": snap.pollMode,
                "transport_age_sec": String(format: "%.1f", snap.transportAge),
                "track_count": String(snap.trackCount),
                "project": snap.projectName,
            ]
            // Manual JSON since mixed types
            let channelsJSON = encodeJSON(entries)
            let cacheJSON = encodeJSON(cacheInfo)
            let json = """
                {
                  "logic_pro_running": \(ProcessUtils.isLogicProRunning),
                  "channels": \(channelsJSON),
                  "cache": \(cacheJSON)
                }
                """
            return CallTool.Result(content: [.text(json)], isError: false)

        case "permissions":
            let status = PermissionChecker.check()
            return CallTool.Result(content: [.text(status.summary)], isError: false)

        case "refresh_cache":
            await cache.recordToolAccess()
            return CallTool.Result(
                content: [.text("State refresh triggered. Cache will be updated on next poll cycle.")],
                isError: false
            )

        case "ax_dump":
            var routed: [String: String] = [:]
            if let part = params["part"]?.stringValue { routed["part"] = part }
            if let track = params["track"]?.intValue { routed["track"] = String(track) }
            if let depth = params["depth"]?.intValue { routed["depth"] = String(depth) }
            let result = await router.route(operation: "system.ax_dump", params: routed)
            return CallTool.Result(content: [.text(result.message)], isError: !result.isSuccess)

        case "help":
            let category = params["category"]?.stringValue ?? "all"
            let helpText = Self.helpText(for: category)
            return CallTool.Result(content: [.text(helpText)], isError: false)

        default:
            return CallTool.Result(
                content: [.text("Unknown system command: \(command). Available: health, permissions, refresh_cache, ax_dump, help")],
                isError: true
            )
        }
    }

    // MARK: - Help text

    private static func helpText(for category: String) -> String {
        switch category {
        case "transport":
            return """
                logic_transport commands:
                  play              -> {} — Start playback
                  stop              -> {} — Stop playback
                  record            -> {} — Start recording
                  pause             -> {} — Pause playback
                  rewind            -> {} — Rewind
                  fast_forward      -> {} — Fast forward
                  toggle_cycle      -> {} — Toggle cycle/loop mode
                  toggle_metronome  -> {} — Toggle metronome
                  toggle_count_in   -> {} — Toggle count-in
                  set_tempo         -> { tempo: Float } — Set BPM (20-999)
                  goto_position     -> { bar: Int } or { time: "HH:MM:SS:FF" }

                Read state via resource: logic://transport/state
                """

        case "tracks":
            return """
                logic_tracks commands:
                  select            -> { index: Int } or { name: String }
                  create_audio      -> {} — New audio track
                  create_instrument -> {} — New software instrument track
                  create_drummer    -> {} — New Drummer track
                  delete            -> { index: Int }
                  duplicate         -> { index: Int }
                  rename            -> { index: Int, name: String }
                  mute              -> { index: Int, enabled: Bool }
                  solo              -> { index: Int, enabled: Bool }
                  arm               -> { index: Int, enabled: Bool } or { indices: [Int], enabled: Bool } / { use_selection: true, enabled: Bool } to arm several tracks
                  set_color         -> { indices: [Int], color: Int } — 1-96, Logic's palette left to right, top row first
                  create_stack      -> { indices: [Int], kind: "folder"|"summing", name?: String }
                  flatten_stack     -> { index: Int } — Ungroup a stack
                  stack_add         -> { stack: Int, indices: [Int] } — Folder stacks only
                  stack_remove      -> { stack: Int, indices: [Int] } — Folder stacks only
                  set_color and create_stack take { use_selection: true } instead of indices.

                Clean up a whole session in one call: logic_organize (see help category "organize").
                Read state via resources: logic://tracks, logic://tracks/{index}
                (each track has color, isStack and number; a closed stack's tracks
                are the numbers it skips)
                """

        case "organize":
            return """
                logic_organize — rename, color and stack a whole session in one call.
                  Groups: vocals, drums, bass, guitars, keys, orchestral, synths, fx, other
                  dry_run     -> Bool (default false) — return the plan, change nothing
                  rename      -> Bool (default true) — tidy names (.wav, underscores, " copy")
                  color       -> Bool (default true) — one palette color per group
                  stack       -> Bool (default true) — stack groups of 2+ tracks
                  stack_kind  -> "folder"|"summing" (default "folder")
                  names       -> { "<index>": "New Name" }
                  categories  -> { "<index>": "<group>" }
                  colors      -> { "<group>": Int } (1-96, palette position)
                """

        case "mixer":
            return """
                logic_mixer commands:
                  set_volume        -> { track: Int, db: Float } (-144 to 6) or { track: Int, value: Float } (0.0-1.0)
                  set_pan           -> { track: Int, value: Float } (-1.0 to 1.0)
                  set_master_volume -> { db: Float } or { value: Float }
                  set_input         -> { track: Int, input: Int | "1-2" | "none" } — the strip's input slot
                  set_output        -> { track: Int, output: String } — the strip's output slot, by menu name

                Read state via resource: logic://mixer
                  load_plugin       -> { track: Int, name: "Serum 2", slot?: "instrument"|1-15, close_window?: true }
                                       — Click the slot, search Logic's plug-in menu for name, pick the first result, read the slot back
                  plugins           -> { kind?: "instrument"|"effect"|"midi_effect"|"all", query? } — Installed Audio Units
                  load_preset       -> { track: Int, name: String, slot?: "instrument"|1-15, path?: String } — Load a Serum 2 preset, or a setting from the plug-in's Setting menu
                  presets           -> { query?: String, limit?: 50 } — Serum 2 presets; with { track, slot? } the settings of the plug-in in that slot
                """

        case "midi":
            return """
                logic_midi commands:
                  send_note         -> { note: Int, velocity: Int, channel: Int, duration_ms: Int }
                  send_chord        -> { notes: [Int], velocity: Int, channel: Int, duration_ms: Int }
                  send_cc           -> { controller: Int, value: Int, channel: Int }
                  send_program_change -> { program: Int, channel: Int }
                  send_pitch_bend   -> { value: Int, channel: Int } (-8192 to 8191)
                  send_aftertouch   -> { value: Int, channel: Int }
                  send_sysex        -> { bytes: [Int] } or { data: String }
                  create_virtual_port -> { name: String }
                  mmc_play          -> {}
                  mmc_stop          -> {}
                  mmc_record        -> {}
                  mmc_locate        -> { time: "HH:MM:SS:FF" }

                Read ports via resource: logic://midi/ports
                """

        case "edit":
            return """
                logic_edit commands. Which regions: { track: Int or tracks: [Int] | "all" } plus one of
                at: position, bars: [from, to], name, all: true; without a track, Logic's selection.
                Positions: 105 or "105.3" (bar.beat.division.tick).
                  regions           -> which? — List regions with exact positions
                  select            -> which | { none: true }
                  split             -> { track, at: position or list } | {} at the playhead
                  trim              -> which (one region), { start?, end? } — Cut it shorter
                  move              -> which, { to: position }
                  copy              -> which, { to?: position or list }
                  delete, cut, join -> which
                  quantize          -> which, { value: "1/16", "1/8T", "1/16 Swing C", "off" }
                  bounce_in_place   -> which, { source?: mute|leave|delete, destination?: new|same, bounce_name?, bypass_effects? }
                  undo, redo        -> { steps?: 1-30 }
                  paste             -> {} — Logic's clipboard at the playhead
                  select_all        -> {}
                  duplicate         -> {} — Copy everything and paste it at the playhead
                """

        case "navigate":
            return """
                logic_navigate commands:
                  toggle_view       -> { view: String } (mixer, piano_roll, score,
                                       step_editor, library, inspector, automation)
                  zoom_to_fit       -> {}
                  create_marker     -> { name: String } — At the playhead
                  menu              -> { path: [String] } — Press a menu bar item, e.g. ["Track", "New Audio Track"]; reports "pressed", not a confirmed change; add list: true to see the titles under path
                """

        case "project":
            return """
                logic_project commands:
                  new               -> {} — Create new project
                  open              -> { path: String } — Open .logicx file
                  open_midi         -> { path: ".mid" } or { tempo?, time_signature?: "4/4", tracks: [{ name, program?: 0-127 (General MIDI), drums?: Bool, channel?: 1-16, notes: [[pitch, start, length, velocity?]] }], file?: ".mid path", rename?: Bool }
                                       — Opens the MIDI file as a NEW project (Logic closes the open one and may ask to save it). pitch 0-127 or "C3" (middle C = 60); start/length in beats from bar 1. Logic picks an instrument per track from program (drums: true = GM drum kit); tracks are renamed to the part names unless rename: false. Returns tracks, the patches Logic chose, and the tempo it shows.
                  save              -> {} — Save current project
                  save_as           -> { path: String } — Save to new path
                  close             -> {} — Close project
                  launch            -> {} — Launch Logic Pro
                  quit              -> {} — Quit Logic Pro

                Read project info via resource: logic://project/info
                """

        case "samples":
            return """
                logic_samples commands (sounds already on disk, Splice's ~/Splice/sounds by default):
                  index             -> { folder?, refresh?: Bool } — Read every sample: counts by kind, instrument, tempo, key
                  search            -> { query?, kind?: "loop"|"one_shot", instrument?, bpm?, tolerance?: 2, half_double?: true,
                                         key?: "C"|"Am"|"F# minor", key_match?: "relative"|"exact", include_unkeyed?, limit?: 20, folder? }
                                       — Tempo/key/kind/instrument come from Splice-style names; drums and fx pass any key.
                  place             -> { path, bar?: 1 | bars?: [1, 9, 17] } — Paste the file at the first bar (Logic makes a new
                                       audio track named after it), copy the region to the other bars, read every region back.
                Nothing is downloaded from Splice (that spends credits).
                """

        case "system":
            return """
                logic_system commands:
                  health            -> {} — Channel status + cache info
                  permissions       -> {} — macOS permission status
                  refresh_cache     -> {} — Force AX re-poll
                  ax_dump           -> { part: "strip"|"header"|"window", track?: Int, depth?: Int } — Text dump of Logic's Accessibility tree
                  help              -> { category: String } — Param docs per category

                Categories: organize, transport, tracks, mixer, midi, edit, navigate, project, samples, system

                Read health via resource: logic://system/health
                """

        default:
            return """
                Logic Pro MCP — 11 dispatcher tools + 7 resources

                Tools (actions):
                  logic_organize   — Rename, color and stack a whole session in one call
                  logic_transport  — Transport control (play, stop, record, tempo...)
                  logic_tracks     — Tracks (create, rename, color, stacks, mute, solo, arm...)
                  logic_mixer      — Mixer levels (volume, pan, master)
                  logic_midi       — MIDI operations (notes, CC, MMC...)
                  logic_edit       — Editing (undo, cut, quantize...)
                  logic_navigate   — Views, zoom and markers
                  logic_project    — Project lifecycle (open, save, close...)
                  logic_samples    — Find Splice loops/one-shots by tempo, key, instrument; paste them at a bar
                  logic_surface    — Logic as a Mackie Control surface (read-back faders, pan, arm, plug-ins, volume and pan automation)
                  logic_system     — Diagnostics + help

                Resources (reads — zero tool cost):
                  logic://transport/state  — Transport state
                  logic://tracks           — All tracks
                  logic://tracks/{index}   — Single track detail
                  logic://mixer            — Mixer state
                  logic://project/info     — Project info
                  logic://midi/ports       — MIDI ports
                  logic://system/health    — System health

                Use: logic_system(command: "help", params: {category: "transport"})
                for detailed command docs per category.
                """
        }
    }
}
