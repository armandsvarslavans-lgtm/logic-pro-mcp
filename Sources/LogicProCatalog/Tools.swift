import MCP

public enum ServerInfo {
    public static let name = "logic-pro-mcp"
    public static let version = "0.2.3"
}

/// The 11 tools the server lists. Kept free of macOS frameworks so the Linux listing build shares them.
public enum LogicProTools {
    public static let all: [Tool] = [
        transport, organize, tracks, mixer, midi, edit, navigate, project, samples, surface, system,
    ]

    private static func schema(commands: [String], params: String) -> Value {
        [
            "type": "object",
            "properties": [
                "command": [
                    "type": "string",
                    "enum": .array(commands.map { .string($0) }),
                    "description": "The action to run.",
                ],
                "params": [
                    "type": "object",
                    "description": .string(params),
                ],
            ],
            "required": ["command"],
        ]
    }

    public static let transport = Tool(
        name: "logic_transport",
        title: "Logic Pro transport",
        description: """
            Start, stop and move the playhead in the open Logic Pro project: play, stop, record, \
            pause, rewind, fast_forward, toggle_cycle, toggle_metronome, toggle_count_in, \
            set_tempo, goto_position. record starts recording on armed tracks. \
            To read the current state without changing it, read the logic://transport/state resource. \
            Needs Logic Pro running on the same Mac.
            """,
        inputSchema: schema(
            commands: [
                "play", "stop", "record", "pause", "rewind", "fast_forward", "toggle_cycle",
                "toggle_metronome", "toggle_count_in", "set_tempo", "goto_position",
            ],
            params: """
                set_tempo: {tempo: 20-999 BPM}. goto_position: {bar: 1+} or {time: "HH:MM:SS:FF"}. \
                Other commands take no params.
                """
        ),
        annotations: .init(destructiveHint: false, openWorldHint: false)
    )

    public static let organize = Tool(
        name: "logic_organize",
        title: "Organize a Logic Pro session",
        description: """
            Clean up every track in the open Logic Pro project in one call: tidy names (drops .wav, \
            underscores and " copy"), color each track by instrument group, and put each group of 2+ \
            tracks into a named track stack. Groups: vocals, drums, bass, guitars, keys, orchestral, \
            synths, fx, other ("other" is colored but never stacked). Use this for a whole session; \
            use logic_tracks for one track or a hand-picked set. Run with dry_run first on a new \
            session: it returns the plan and changes nothing. Then call again with dry_run: false. \
            Returns a text report of every rename, color and stack. Closes any open stacks first, \
            brings Logic to the front and clicks in it while it runs. If a rename, color or stack \
            step fails, it stops and reports what it already changed.
            """,
        inputSchema: [
            "type": "object",
            "properties": [
                "params": [
                    "type": "object",
                    "description": "All optional.",
                    "properties": [
                        "dry_run": ["type": "boolean", "description": "Return the plan without touching Logic. Default false."],
                        "rename": ["type": "boolean", "description": "Tidy track names. Default true."],
                        "color": ["type": "boolean", "description": "Color tracks by group. Default true."],
                        "stack": ["type": "boolean", "description": "Stack groups of 2+ tracks. Default true."],
                        "stack_kind": [
                            "type": "string", "enum": ["folder", "summing"],
                            "description": "folder (default) only groups tracks; summing also routes them to one bus.",
                        ],
                        "names": [
                            "type": "object", "additionalProperties": ["type": "string"],
                            "description": "Exact names for some tracks, keyed by 0-based track index: {\"3\": \"Kick In\"}.",
                        ],
                        "categories": [
                            "type": "object", "additionalProperties": ["type": "string"],
                            "description": "Fix a track's group, keyed by 0-based track index: {\"7\": \"fx\"}.",
                        ],
                        "colors": [
                            "type": "object", "additionalProperties": ["type": "integer"],
                            "description": "Palette swatch (1-96) per group: {\"drums\": 2}.",
                        ],
                    ],
                ],
            ],
        ],
        annotations: .init(destructiveHint: false, openWorldHint: false)
    )

    public static let tracks = Tool(
        name: "logic_tracks",
        title: "Logic Pro tracks",
        description: """
            Change single tracks or a chosen set of tracks in the open Logic Pro project: select, \
            create (audio, instrument, drummer), delete, duplicate, rename, mute, solo, \
            arm, set_color, and track stacks (create_stack, flatten_stack, stack_add, stack_remove). \
            Track indexes are 0-based, top to bottom; read logic://tracks first to get them. To clean \
            up a whole session at once, use logic_organize instead. delete removes the track and its \
            regions. flatten_stack, stack_add and stack_remove refuse summing stacks, because \
            ungrouping one deletes its channel strip and plug-ins. Color and stack commands bring \
            Logic to the front.
            """,
        inputSchema: schema(
            commands: [
                "select", "create_audio", "create_instrument", "create_drummer", "delete", "duplicate", "rename", "mute", "solo", "arm", "set_color", "create_stack",
                "flatten_stack", "stack_add", "stack_remove",
            ],
            params: """
                select: {index} or {name}. rename: {index, name}. mute/solo/arm: {index, enabled}; arm also \
                takes {indices: [Int], enabled} or {use_selection: true, enabled} to arm several tracks at once \
                (armed one at a time, Logic keeps only the last), and checks that every one is set. \
                delete/duplicate: {index}. set_color: {indices: [Int], color: 1-96} (Logic's palette, \
                4 rows of 24, top-left is 1). create_stack: {indices: [Int], kind: "folder"|"summing", \
                name?}. flatten_stack: {index} of the stack's main track. stack_add/stack_remove: \
                {stack, indices}. set_color and create_stack accept {use_selection: true} instead of \
                indices. create_* take no params.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let mixer = Tool(
        name: "logic_mixer",
        title: "Logic Pro mixer",
        description: """
            Set channel strip levels and routing in the open Logic Pro project: set_volume, set_pan, \
            set_master_volume, set_input, set_output, load_plugin, plugins, load_preset, presets. load_plugin puts an instrument \
            (e.g. "Serum 2") or effect into a strip's slot by name; plugins lists the installed Audio Units. Track indexes are 0-based, as in logic://tracks, and change when \
            tracks are added, removed or stacked, so re-read them before retrying. Values are \
            absolute, not relative. To read current levels and plug-ins, read the logic://mixer \
            resource.
            """,
        inputSchema: schema(
            commands: ["set_volume", "set_pan", "set_master_volume", "set_input", "set_output", "load_plugin", "plugins", "load_preset", "presets"],
            params: """
                set_volume: {track, db: -144 to 6} (Logic's dB readout) or {track, value: 0.0-1.0 of \
                the fader's travel; 0.74 is 0 dB}. set_pan: {track, value: -1.0 left to 1.0 right}. \
                set_master_volume: {db} or {value}. set_input: {track, input: 4 | "1-2" | "none"} picks \
                the strip's input slot. set_output: {track, output: "Stereo Out"} picks the output slot \
                by the name Logic shows in its menu. Needs Logic's Mixer open (press X). Each write is \
                read back from Logic; the result says the level or slot Logic shows. load_plugin: {track, \
                name: "Serum 2", slot?: "instrument" (default) | insert number 1-15, close_window?: true}: \
                clicks the slot, searches Logic's plug-in menu for the name and picks the first result, \
                then reads the slot back (opens the Mixer for it and brings Logic to the front; the mouse \
                moves). plugins: {kind?: "instrument" (default) | "effect" | "midi_effect" | "all", query?}. \
                load_preset: {track, name: "BA - Sewer Bros", slot?, path?: a .SerumPreset file}: for Serum 2 \
                converts the preset, checks that Serum accepts it, and loads it; for other plug-ins picks name \
                from the plug-in's Setting menu. Logic may rename a default-named track after it. presets: \
                {query?: words in name, folder, tag or author, limit?: 50} lists Serum 2's presets; with {track, \
                slot?, query?} the Setting menu of the plug-in in that slot.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let midi = Tool(
        name: "logic_midi",
        title: "Send MIDI to Logic Pro",
        description: """
            Send MIDI into Logic Pro through the server's virtual MIDI port: notes, chords, CC, \
            program change, pitch bend, aftertouch, SysEx, and MMC transport (mmc_play, mmc_stop, \
            mmc_record, mmc_locate). Logic plays or records it on the selected or record-armed \
            track. Use logic_transport for normal transport control; MMC is for setups that follow \
            MIDI Machine Control. To list ports, read logic://midi/ports.
            """,
        inputSchema: schema(
            commands: [
                "send_note", "send_chord", "send_cc", "send_program_change", "send_pitch_bend",
                "send_aftertouch", "send_sysex", "create_virtual_port", "mmc_play", "mmc_stop",
                "mmc_record", "mmc_locate",
            ],
            params: """
                channel is 1-16 (default 1); other values are 0-127. send_note: {note, velocity, \
                channel, duration_ms: 0-10000}. send_chord: {notes: [Int], velocity, channel, \
                duration_ms}. send_cc: {controller, value, channel}. send_program_change: {program, \
                channel}. send_pitch_bend: {value: -8192 to 8191, channel}. send_aftertouch: {value, \
                channel}. send_sysex: {bytes: [Int]} or {data: "F0 ... F7"}. create_virtual_port: \
                {name}. mmc_locate: {time: "HH:MM:SS:FF"}.
                """
        ),
        annotations: .init(destructiveHint: false, openWorldHint: false)
    )

    public static let edit = Tool(
        name: "logic_edit",
        title: "Logic Pro editing",
        description: """
            Edit regions in the open Logic Pro project's Tracks area: regions lists them with exact \
            positions, select picks them, and split, trim, move, copy, delete, cut, join, quantize and \
            bounce_in_place change them; undo and redo name what they took back. Name the regions by \
            track and position, or leave that out to act on what is selected in Logic. Every change is \
            checked against Logic: the answer lists the regions that are gone and new, or says that \
            nothing changed. Changes bring Logic to the front and move the playhead. paste puts Logic's \
            clipboard at the playhead; duplicate puts one more copy of the regions right after them.
            """,
        inputSchema: schema(
            commands: [
                "regions", "select", "split", "trim", "move", "copy", "delete", "join", "quantize",
                "bounce_in_place", "undo", "redo", "cut", "paste", "select_all", "duplicate",
            ],
            params: """
                Which regions: {track: 0-based row as in logic://tracks, or tracks: [Int] | "all"} plus one \
                of at: position or list (the region each falls in), bars: [from, to] (regions starting in \
                that span), name: region name, all: true. Leave track out to use Logic's current selection. \
                Positions are bars (105) or "bar.beat.division.tick" ("105.3"). regions: {} lists every \
                track's count, {track, ...} its regions. select: which, or {none: true}. split: {track, at} \
                splits there (no params: at the playhead), notes?: "split" (default)|"shorten"|"keep" for MIDI \
                notes that sound across it. trim: which (one region) and start and/or end, \
                inside the region. move: which and to: position. copy: which and to: position or list; \
                without to it fills Logic's clipboard. quantize: which and value: "1/16" (default), "1/8T", \
                "1/16 Swing C", "off"; MIDI regions, or audio with Flex on. bounce_in_place: which and \
                source: "mute" (default)|"leave"|"delete", destination: "new" (default)|"same", bounce_name, \
                bypass_effects: true. delete, cut, join, duplicate: which. undo, redo: {steps: 1-30}.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let navigate = Tool(
        name: "logic_navigate",
        title: "Logic Pro views and markers",
        description: """
            Change what the open Logic Pro project shows: toggle_view shows or hides the mixer, \
            piano roll, score, step editor, library, inspector or automation; zoom_to_fit fits the \
            whole project in the window; create_marker adds a marker at the playhead; menu presses \
            any menu bar item by its path. To move the playhead, use logic_transport goto_position.
            """,
        inputSchema: schema(
            commands: ["toggle_view", "zoom_to_fit", "create_marker", "menu"],
            params: """
                toggle_view: {view: "mixer"|"piano_roll"|"score"|"step_editor"|"library"|"inspector"|\
                "automation"}. create_marker: {name} (default "Marker"). menu: {path: ["Track", "New \
                Audio Track"]}, the menu titles from the menu bar down; the result says it was pressed, \
                not that anything changed, so check the outcome. Add list: true to get the item titles \
                under path instead (path [] lists the menu bar) without pressing anything. zoom_to_fit takes no params.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let project = Tool(
        name: "logic_project",
        title: "Logic Pro projects",
        description: """
            Open, save and close Logic Pro projects and start or quit Logic: new, open, open_midi, \
            save, save_as, close, launch, quit. open and save_as take a path to a .logicx project. \
            open_midi writes notes to a MIDI file (or takes an existing .mid) and opens it as a new \
            project with one instrument track per part, chosen by General MIDI program; it reads back \
            the tracks and tempo. Logic closes the open project for it, asking to save it if changed. \
            close, quit and open_midi can leave Logic's save prompt open for the person at the Mac to \
            answer. To read the project name, sample rate and time signature, read logic://project/info.
            """,
        inputSchema: schema(
            commands: ["new", "open", "open_midi", "save", "save_as", "close", "launch", "quit"],
            params: """
                open: {path} to an existing .logicx project. save_as: {path} ending in .logicx in an \
                existing folder. open_midi: {path} to a .mid, or {tempo?: BPM (default 120), \
                time_signature?: "4/4", tracks: [{name, program?: 0-127 General MIDI, drums?: true for \
                the GM drum kit, channel?: 1-16, notes: [[pitch, start, length, velocity?], ...]}], \
                file?: where to keep the .mid, rename?: false keeps Logic's patch names}; pitch is \
                0-127 or a name like "C3" (middle C, 60), start and length are beats (quarter notes) \
                from bar 1. Other commands take no params.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let samples = Tool(
        name: "logic_samples",
        title: "Samples (Splice) into Logic Pro",
        description: """
            Find loops and one-shots in a sample folder (by default ~/Splice/sounds, the sounds the \
            Splice app has downloaded) and put them into the open Logic Pro project: index, search, \
            place. Tempo, key, loop or one-shot and instrument come from the file and folder names \
            (Splice style, e.g. "SS_AV_120_hook_kassaro_Gbmin.wav"), lengths from the files. place \
            pastes a file at a bar on a new audio track (the person's clipboard is put back after), \
            repeats it at more bars, and reads each region back from Logic's Tracks area. It does not download from Splice: that spends the person's credits.
            """,
        inputSchema: schema(
            commands: ["index", "search", "place"],
            params: """
                index: {folder?, refresh?: true} reads every file and returns counts. search: {query?: \
                words that must all be in the path, kind?: "loop"|"one_shot", instrument?: kick, snare, \
                clap, hihat, cymbal, tom, percussion, fill, drums, bass, vocal, guitar, keys, strings, \
                brass, pad, pluck, lead, arp, chords, synth, fx, texture, melodic; bpm?: the project tempo \
                (loops within tolerance?: 2 BPM, or at half/double tempo unless half_double: false), \
                key?: "C", "Am", "F# minor" (key_match?: "relative" (default, same notes) | "exact"; \
                unpitched sounds like drums always pass, include_unkeyed?: true keeps other samples with \
                no key), limit?: 20 (max 200), folder?}. place: {path, bar?: 1, or bars?: [1, 9, \
                17] to repeat it}: Logic puts a pasted file on a new audio track named after the file; \
                the region is then copied to the other bars on that track. Returns the track and each \
                region's bar and length as read from Logic. The first audio in an empty project can \
                change the project tempo to the file's (Smart Tempo); the result says so.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let surface = Tool(
        name: "logic_surface",
        title: "Logic Pro as a Mackie Control surface",
        description: """
            Control Logic Pro the way a Mackie Control hardware surface does, over the server's own \
            MIDI port "LogicProMCP Mackie". Logic answers every change on that port, so results are \
            read back from Logic itself, without clicks and with Logic in the background. Needs a \
            one-time setup in Logic (Control Surfaces > Setup: add a Mackie Control on that port); \
            status says whether Logic is connected. arm, mute, solo, select, pan and volume take \
            0-based track indexes and bank the surface to the track by itself. The lower-level \
            commands work like hands on the surface: status shows the two display rows (top: names, \
            bottom: values of what the V-Pots control), press pushes a named button such as "plugin", \
            "send", "eq", "pan", "bank_right", strip pushes a strip's rec/solo/mute/select/vpot button, \
            vpot turns a knob, set_vpot turns it until the value under it reads a number, fader moves \
            a fader. For plug-ins use plugins, insert_plugin, params and set_param, which find the \
            track, slot and parameter by themselves and read each value back from Logic's display. \
            automate records volume or pan automation on a track (fades, dips, pan moves) and checks it.
            """,
        inputSchema: schema(
            commands: [
                "status", "press", "strip", "vpot", "set_vpot", "fader",
                "arm", "mute", "solo", "select", "pan", "volume",
                "plugins", "insert_plugin", "params", "set_param", "automate",
            ],
            params: """
                status: {}. press: {button: name, e.g. "plugin", "pan", "send", "eq", "instrument", \
                "track", "bank_left", "bank_right", "channel_left", "channel_right", "flip", \
                "name_value", "play", "stop", "record", "save", "undo", "f1"-"f8"}. strip: {strip: 1-8, \
                kind: "rec"|"solo"|"mute"|"select"|"vpot"}. vpot: {strip: 1-8, ticks: -63..63, + is \
                clockwise}. set_vpot: {strip: 1-8, value: the number to reach on the bottom row}. fader: \
                {strip: 1-8 or 9 for master, value: 0.0-1.0 of the fader's travel}. arm/mute/solo/select: \
                {indices: [Int] or track: Int, enabled: Bool (default true)}. pan: {track, value: -64 \
                to 63}. volume: {track, value: 0.0-1.0 of the fader's travel}. plugins: {track} lists \
                its 8 insert slots. insert_plugin: {track, slot: 1-8, name: as in Logic's plug-in list, \
                e.g. "Compressor", "Channel EQ"} into an empty slot. params: {track, slot, page?: 1} lists one page \
                of the plug-in's parameters and says how many pages there are; set_param finds the page itself. set_param: {track, slot, param: name as Logic \
                shows it, e.g. "Threshold", value: number in the parameter's own unit (dB, Hz, ms), or a \
                word it shows such as "On"}; turns until Logic's display reads the value. automate: {track, \
                param: "volume" (default)|"pan", points: [{bar: 9, beat?: 1, db: -20 or "-inf"}, {bar: 17, db: 0}] \
                (pan: value -64 to 63 instead of db), after?: "hold" (default: the last value stays)|"return" \
                (the earlier level comes back)}: straight lines between points, recorded in real time, so Logic \
                plays the section aloud; levels before the first point stay as they were, and automation \
                already there is replaced between the points. Edit > Undo takes it back.
                """
        ),
        annotations: .init(destructiveHint: true, openWorldHint: false)
    )

    public static let system = Tool(
        name: "logic_system",
        title: "Server health and help",
        description: """
            Check that the Logic Pro server can reach Logic, and get help: health (which control \
            channels work, cache age, whether Logic is running), permissions (macOS Accessibility \
            and Automation status), refresh_cache (marks the server active so its background reads of Logic speed up; it does not wait for a read), ax_dump (a text dump of part \
            of Logic's Accessibility tree, for finding a control a command cannot reach), help (full param \
            docs for one tool). Call health or permissions first when other tools fail. Changes \
            nothing in Logic.
            """,
        inputSchema: schema(
            commands: ["health", "permissions", "refresh_cache", "ax_dump", "help"],
            params: """
                ax_dump: {part: "strip"|"header"|"window", track?: Int, depth?: 1-9 (default 5)}; strip \
                needs the Mixer open. help: {category: "organize"|"transport"|"tracks"|"mixer"|"midi"|"edit"|"navigate"|\
                "project"|"system"}; leave it out for an overview. Other commands take no params.
                """
        ),
        annotations: .init(readOnlyHint: true, openWorldHint: false)
    )
}
