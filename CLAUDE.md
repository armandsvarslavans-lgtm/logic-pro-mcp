# CLAUDE.md — working notes for this fork

Fork of `koltyj/logic-pro-mcp` (MCP server that controls Logic Pro on macOS), owned by
Armands (`armandsvarslavans-lgtm/logic-pro-mcp`). Goal: do as much as possible in Logic
**through the MCP server**, with every change read back from Logic, not by screen control.

## Machine
- Mac with Logic Pro 13.0.1, Swift 6.3.3 from the Command Line Tools (no full Xcode, so
  **`swift test` cannot run: XCTest is missing**). Build with `swift build -c release`.
- Audio interface Scarlett 18i20 USB, 44.1 kHz.
- Installed binary: `/usr/local/bin/LogicProMCP` (installed with sudo by `Scripts/install.sh`).
  Claude's desktop app starts the server itself.

## Rebuild routine (what has worked)
1. `cd ~/logic-pro-mcp && git pull && ./Scripts/install.sh` (asks for the sudo password).
   The script builds for the Mac's own arch when xcbuild is missing and re-signs the binary
   with `codesign --force --sign - --identifier com.koltyj.logic-pro-mcp`.
2. System Settings > Privacy & Security > Accessibility: remove `LogicProMCP`, add it again
   (an ad-hoc signature changes every build and macOS ignores the old grant; a
   `linker-signed` binary is ignored entirely, which is why the script re-signs).
3. Restart the client that runs the server (Claude desktop: Cmd+Q and reopen).
- Idea not yet done: sign with a self-signed code-signing certificate so the
  Accessibility grant survives rebuilds.
- The Claude desktop app runs **two copies** of the server at once (one for itself, one for a
  linked cloud session); `pgrep -fl LogicProMCP` shows both.

## Channels
Accessibility (AX), AppleScript, CGEvent, CoreMIDI, OSC, and **MackieControl** (added here).
- The upstream OSC channel sends invented addresses (`/track/N/volume`) that Logic does not
  understand; do not rely on it.
- AX works but needs Logic in front for clicks, and multi-track actions depend on selection.

## What this fork added
- `mixer set_input` / `set_output` (AX; slot text is the button's AXDescription in Logic 13,
  e.g. "Input 1", "Stereo Out"; narrow strips show "In 10"). A slot change applies to every
  selected track, so the code selects only the target first.
- `tracks arm` with `indices` / `use_selection` (AX click with click count; Logic arms the
  whole selection only for a real-looking click).
- `navigate menu` (path, `list: true`), `system ax_dump` (part strip/header/window).
- **`logic_surface`**: the server pretends to be a Mackie Control on its own CoreMIDI port
  pair **"LogicProMCP Mackie"** (`Sources/LogicProMCP/MackieControl/`, `Channels/MackieChannel.swift`,
  `Dispatchers/SurfaceDispatcher.swift`). Logic sends display text, LEDs and fader positions
  back, so results are read from Logic itself with Logic in the background.
  Commands: status, press, strip, vpot, set_vpot, fader, arm, mute, solo, select, pan, volume,
  plugins, insert_plugin, params, set_param, automate (see "Automation" below).

- **`logic_samples`**: index/search Splice's downloaded sounds by tempo, key and instrument; `place`
  pastes one at bars on a new track and reads every region back (see "Samples (Splice)" below).
- **`logic_mixer load_plugin` / `plugins`**: puts any installed instrument or effect (Serum 2, Avenger,
  FabFilter, Waves...) into a strip's instrument or insert slot by name, or removes one (`name: "none"`);
  `plugins` lists installed Audio Units from macOS's component list. See "Plug-ins by name" below.

- **`logic_mixer load_preset` / `presets`**: searches the Serum 2 preset library and loads a preset, or picks
  a setting from any plug-in's Setting menu in Logic. See "Presets" below.

- **`logic_project open_midi`**: writes notes to a Standard MIDI File (`MIDI/MIDIFile.swift`, pure,
  tests in `MIDIFileTests.swift`) or takes an existing `.mid`, hands it to Logic with
  `open -b com.apple.logic10` and reads back the tracks, the patch Logic chose and the tempo
  (`openMIDIFile` at the end of `AccessibilityChannel.swift`); renames tracks to the part names.

## MIDI files in Logic: facts learned (15 Dec 2026)
- File > Import > MIDI File… opens a panel that runs **in a separate macOS process**
  (open/save panel service), not in Logic: computer use may not act on it, so the server does not drive it.
- Opening a `.mid` (Finder double-click / `open`) makes it the project: Logic **closes the open project
  first** and, if it has changes, asks to save it (the person answers). An unchanged project closes silently.
- Logic picks instruments by General MIDI program: 0 "Studio Grand", 33 "Simple Foundation" (bass),
  channel 10 the "SoCal" drum kit. Track headers show the patch name; regions get the MIDI track name.
  Tempo and meter come from the file's conductor track (no tempo event = 120 BPM).
- Tempo readback: the transport's Tempo **slider** (`findTempoSlider`, AXValue = BPM). The older
  `extractTransportState` finds nothing on Logic 13 and returns its default 120.
- Track selection (and so rename) needs the Mixer shown. The control bar's Mixer toggle is
  AXToolbar > AXGroup > AXCheckBox with **empty title, description "Mixer"**; a hidden zero-size twin
  carries the title "Mixer". The toggles have no AXValue; the window-level AXGroup "Mixer" exists
  only while the Mixer is shown.

## Audio in, stems, MIDI into an open project: facts learned (15 Dec 2026)
- `open -b com.apple.logic10 song.wav` opens the audio as a NEW project (one audio track, region at
  bar 1, tempo stays 120). New projects autosave to `~/Music/Logic/Untitled.logicx`.
- **Stem Splitter** is only in the Tracks area's local **Functions** menu (not the menu bar); that
  AXMenuButton cannot be opened in the background, so it took full-screen control. Dialog: Vocals,
  Drums (switch "Individual Kit Pieces": Kick, Snare, Hi-Hat, Toms, Cymbals, Other), Bass, Guitar,
  Piano, Other; Apply. A 2:20 song took ~20 s. Stems land in the project's `Media/Audio Files` as
  `<name>_<Stem>.aif`, full length and sample-aligned with the source.
- Edit > Convert > **To MIDI Region** exists in Logic 13 (audio to MIDI), not yet tried.
- Dragging a `.mid` from Finder into the Tracks area of an open project: Logic asks "Also import
  tempo information?" (No / Import Tempo / Cancel), makes one instrument track per part with GM-chosen
  patches, but places the regions **after the last existing region** (bar 89 here), not at the drop
  point. Fix with logic_transport goto_position bar 1, then menu Edit > Move > To Playhead (the new
  regions stay selected after the import).
- Multi-display: Finder's Window > "Move to <display>" puts a window beside Logic for a drag.

## Samples (Splice) into a project: facts learned (20 Dec 2026)
- **`logic_samples`** (`Samples/`, `Dispatchers/SamplesDispatcher.swift`): index/search read
  `~/Splice/sounds/packs/<Pack>/...` (3,655 files here, indexed in ~1.4 s). Splice keeps no local
  metadata database; tempo, key, loop/one-shot and instrument come from file and folder names.
  Nothing is downloaded from Splice (that spends credits).
- **Edit > Paste with a file URL on the pasteboard** (what Finder's Copy puts there) puts the audio at
  the playhead on a **new audio track named after the file**, every time, whatever track is selected.
  The new region stays selected: Edit > Copy, move the playhead, Edit > Paste puts a copy on **that
  same track** (and moves the playhead to the copy's end). `place` does exactly this and restores the
  person's clipboard.
- The first audio in an empty project makes Logic (Smart Tempo) **change the project tempo to the
  file's** (120 to 150). Later loops follow the project tempo: a 16-bar 140 BPM pad came in as 16 bars
  at 150. One-shots keep their length.
- Tracks area in Accessibility: group "Tracks contents" > AXLayoutArea "Track 2 “Name”" (1-based) >
  AXLayoutItem per region (description = region name, frame = position and length). Ruler: AXLayoutArea
  "Tracks time ruler" > AXValueIndicator "Playhead thumb", centered on the playhead. `place` turns
  points into bars from one snapshot: the first region (at its bar) and the playhead parked a bar later.
- Edit > Paste goes to the focused window **and pane**: a plug-in window swallows it, and after any click in
  the Mixer (`load_plugin` makes some) it is disabled. `place` sets AXFocused on the Tracks area first and
  checks that the focus moved (`focusTracksPane`). Raising the window alone was not enough. Verified with the
  Mixer focused and Serum 2's window on top. A slot's "open" button **toggles** the plug-in window.
- Track > Delete Track asks "Delete Track and Regions?" in a **separate small window** (Cancel /
  Delete), not a sheet: a click meant for it at window coordinates landed on the Tracks area instead.
- `logic_tracks mute` reported "Something is covering Mute" and background AXPress on the header's Mute
  did not take, while Logic was in the background; not solved.
- The Track menu has "Convert Regions to New Sampler Track…": the likely way to make a one-shot playable
  from MIDI (not yet tried; one-shots are placed as audio regions so far).
- Running the installed `/usr/local/bin/LogicProMCP` from Claude's own shell (stdio, JSON-RPC) works with
  Accessibility, so a new build can be tested before Claude is restarted. After `install.sh`, check the
  install took: `strings /usr/local/bin/LogicProMCP | grep -c <new tool name>` (one run did not replace it).

## Plug-ins by name in Mixer slots: facts learned (20 Dec 2026)
- Code: `Accessibility/PluginSlots.swift` (pure, tests in `PluginSlotsTests.swift`),
  `Channels/AccessibilityChannel+Plugins.swift`, `Accessibility/InstalledPlugins.swift`.
- Strip elements (Mixer shown): "MIDI plug-in" button, then the instrument slot, then inserts top to bottom.
  A filled slot is an AXGroup whose description is the plug-in name **cut to 10 characters** ("Splice Bri",
  "VPS Avenge"), children bypass / open / list. An empty slot is an AXButton "audio plug-in". Between filled
  slots Logic puts 1-point **"insert bar"** buttons with the same "Open plug-in menu" action: not slots
  (counting them as slots made a repeat run insert a second plug-in). An emptied slot between filled ones
  stays as a gap (numbers count it); empty slots at the end are dropped.
- The slot menu opens **only for a real click** (CGEvent); AXPress is accepted and does nothing. The open
  menu is **not in the Accessibility tree**, but it is a Logic window at **layer 101** in
  `CGWindowListCopyWindowInfo`, so its frame is readable. Typing goes into its Search field; after a search
  the menu is 43 points + 22 per result, first result centered 48 points below its top. A filled slot's
  menu, unsearched: Search, current plug-in, "No Plug-in" (82 points below the top), Recent, categories.
  Arrow keys and Return do not pick a search result; a click does. Clicking a result with a submenu (formats)
  closes the menu and loads **nothing** (Channel EQ, Compressor): resting the pointer on it opens a second layer-101
  window (Stereo / Dual Mono) after 0.2-0.3 s, and its first row has to be clicked.
- If another app comes to the front, Logic closes the menu and typed keys go to that app (once "Pro-Q 4"
  went to Claude's window): `load_plugin` checks Logic is frontmost right before typing.
- Logic opens the plug-in's window on load, sometimes seconds later (Avenger); `load_plugin` waits up to
  3 s and closes it. `screencapture` from a scratch binary triggered a Screen Recording prompt: avoid.
- An **empty instrument slot** is an AXButton "Instrument" **without** the "Open plug-in menu" action; before it
  was recognised, loading into an empty slot used the insert below and gave "Serum 2 FX" (fixed, tested live).
- Logic renames a track that has no name of its own after its setting, and back ("Inst 1") when the instrument
  is removed. After a change find the strip by its place, not its name.
- Verified: Serum 2 and VPS Avenger 2 in Inst 1's instrument slot, FabFilter Pro-Q 4 in an insert, and
  removal; every result compared all slots before and after.

## Presets: facts learned (20 Dec 2026)
- Code: `Presets/SerumPreset.swift` (pure converter, tests in `SerumPresetTests.swift`), `Presets/SerumLibrary.swift`
  (search, install, `SerumCheck`), `Channels/AccessibilityChannel+Settings.swift` (Setting menu).
- Serum 2 presets: `/Library/Audio/Presets/Xfer Records/Serum 2 Presets/Presets` (847 here). The header is plain
  JSON (name, author, tags). Format and the conversion without a zstd library: see the comment on `SerumPreset`.
  A preset holds the same data as Serum's "Processor State" + "Controller State"; only the key "component" is
  missing, and **Serum silently stays on Init without it**. 845 of 847 convert; the other two are Serum 2 FX's.
  81 loaded in Serum outside Logic: every name right, all made sound, 99% of stored values equal (the rest:
  defaults Serum leaves out, values it rescales from older versions).
- Logic lists `~/Library/Audio/Presets/<Maker>/<Plug-in>/*.aupreset` in the Setting menu at once, also with the
  window open. `load_preset` writes there (never over a different file) and leaves the file.
- The Setting menu opens with AXPress (which returns -25204 while the menu is up) and **is** in the Accessibility
  tree, as an AXMenu child of the plug-in window. It is the **leftmost** AXPopUpButton; plug-ins with a side chain
  have a second one, "Side Chain". Its items are greyed out while any dialog is open in Logic.
- The control then shows the name stored inside the Serum preset, which differs from the file name in 40 presets.
- **Serum 2 and Pro-Q 4 run outside Logic** (AVAudioUnit, out of process): Serum applies a state only while
  rendering, and plays notes there; a possible way to compare presets with a recording (not built).
- FabFilter keeps presets in its own `.ffp` files (`~/Documents/FabFilter/Presets`), not in Logic's menu. Logic's
  own plug-ins have theirs in the menu (Channel EQ: 114).
- Go To Position: the digits used to be typed after a fixed 100 ms, sometimes before the dialog was up; it then
  stayed open and blocked the menus. The channel now waits for the dialog and for it to close.

## Automation: facts learned (20 Dec 2026)
- `logic_surface automate` (`Channels/MackieChannel+Automation.swift`, pure parts in `MackieControl/MCUAutomation.swift`,
  tests in `MCUAutomationTests.swift`): volume or pan, recorded in real time while Logic plays, in the background.
- The surface's read/write/touch/latch buttons set the **selected** track's mode (LED answers). Latch writes until
  the stop and its last value stays; Touch falls back to the old values when the fader is let go. In Read, with Logic
  stopped, the fader shows what the automation says at the playhead: that is the readback.
- **The mode buttons can stay on another track.** After the surface banks, the first Select press moves Logic's
  selection but not the track the mode buttons act on; waiting, or pressing the same Select again, does not help, and
  neither does a Select on a track that is already selected. The mode lights then show the *other* track's mode, so
  `automate` believed Latch was on and recorded nothing (the fader just stayed where the move ended). Selecting another
  strip first, then the wanted one, works (`MCU.selectionDetour`). The plug-in view ("PL.") follows the selection
  correctly. Found 20 Dec 2026 by logging each Mixer strip's "Read/Latch, automation enabled" group while it ran.
- `automate` with nothing recorded now says so and puts the fader back (`MCUAutomationCurve.missing`).
- **For about 0.8 s after connecting, Logic sends lights and faders at once but holds back the display.** A bank in that
  time left the old names on the strips, and a command then acted on another track (a move meant for Lead Hook was
  recorded on the crash track and reported as fine). The channel now waits 1.2 s after connecting, waits for the name
  row itself to change after a bank, and `automate` compares the strip's name once more before it records.
- Logic's position digits can be many seconds old when Play is pressed; only those that change after it count.
- Banking is slow (several seconds a step) where a name does not match its abbreviation (`GH_Clap…` shows as `Loo125`):
  `reveal` then waits out its 4.5 s for a message that is not there. Not fixed.
- A held fader that does not move writes nothing. Moves reach the song about 15 ms late, so they are sent early.
- **Flip** puts the V-Pot parameter (pan) on the faders, absolute: pan = travel x 127 - 64. Likely also usable for
  sends and plug-in parameters (not tried).
- Position display: bar 3 digits, beat 2, division (1/16) 2, tick 3; about 30 updates a second, digits one by one.
  LED 0x72 = bars/beats, 0x71 = SMPTE. Time signature and tempo are read from the control bar (`transport.get_meter`).
- **Jog wheel** (CC 0x3C, 0x01 / 0x41) moves the playhead exactly one bar (to the next line from inside a bar), with
  Logic in the background. With **scrub** lit a step is 30 ticks; bigger values move one to two times as far as they
  say. Stop while stopped jumps to bar 1.
- After connecting, Logic needs about half a second to send lights and faders; read too early, every light is off.
- Deleting a track's automation leaves its fader where the automation last had it (set the level again). With the
  automation view shown, the Tracks area's Accessibility tree is different and regions are not found in it.
- Mix > Show Automation toggles the view; its title does not change. Mix > Delete Automation > "... on Selected Tracks".
- Testing a build that uses the surface needs the port: the server copy that first used `logic_surface` holds it.

## Region editing: facts learned (20 Dec 2026)
- `logic_edit` (`Dispatchers/EditDispatcher.swift`, `Channels/AccessibilityChannel+Regions.swift`, pure part
  `Regions/RegionMap.swift`, tests in `RegionMapTests.swift`). Every change: select exactly the regions, bring Logic to
  the front, focus the Tracks area, use the Edit menu, compare all regions before and after.
- A region's **AXHelp** gives its position to the tick ("Region starts at 47 bars 2 beats  and ends at 51 bars , Audio
  region. ..."; parts equal to 1 are left out, MIDI regions have chord names in between). A muted region's description ends
  in ", muted"; a muted track's lane reads "Track 2 “Hats”, mute". **AXSelected** can be set, in the background and for
  several regions. 351 regions read in about 0.04 s. Tracks inside a closed stack are not in the tree, so Logic's track
  number is not the row index.
- The **Edit menu belongs to the focused pane** and is a short generic list while Logic is in the background. With the
  Mixer focused, Delete means channel strips. With a dialog open, Undo acts on something else (it took back a plug-in
  preset), so every command refuses while a dialog is up. "Undo X" titles lag up to 2 s: read until they hold still.
- Edit > Paste goes to the **selected track**; selecting a track also selects its regions.
- A closed stack's **folder region** cannot be selected or deselected through Accessibility, only with Edit > Select.
  Copying and pasting a whole song left a second folder entry in the tree after Undo; it went away after Deselect All.
  No command touches folder regions. Edit > Repeat > Once is what `duplicate` uses.
- Splitting a MIDI region under a sounding note asks "Notes Crossing Split Point" (a small modal window: Keep, Shorten,
  Split, OK, Cancel); split answers it (`notes`, default "split").
- Region quantize is in the inspector: AXButton "Quantize, 1/16 Note" in the Region part; AXPress opens an AXMenu that
  **is** in the tree. The menu also accepts a value for audio with Flex off; whether that moves anything was not checked.
- Bounce Regions in Place opens an AXSheet on the main window. Undo takes back the track, but its audio file stays in
  `Media/Audio Files` (Join's too).
- Edit > Undo History... lists every step with its time in a readable table.

## Quantize, lanes, MIDI paste: facts learned (22 Dec 2026, project serfojam0812)
- **Tracks contents can be broken in Accessibility**: AXChildren of the "Tracks contents" group failed (-25200) while
  `AXUIElementGetAttributeValueCount` said 35 and single children read fine (6 lanes of an open folder stack failed).
  And from there down every lane's *description* named the track six rows below, while its frame and regions belonged
  to the header row at the same height. Fixed: `AXHelpers.getChildren` falls back to one-by-one, and lanes are named by
  the header row with the same frame (`laneIdentity`, used by logic_edit and the samples snapshot).
- Region inspector (Logic 13): **Q-Algorithm** Classic / **Smart Quantize** (MIDI only), Quantize values incl. mixed
  grids ("1/16 & 1/16 Triplet"), Q-Swing, and under the second "More" Q-Strength/Q-Range/Q-AntiFlam/Q-Velocity/Q-Length
  (AXIncrementor, AXIncrement/AXDecrement work). Audio: Track inspector "Flex Mode" (AXMenu in the tree: Flex Time -
  Polyphonic etc.) turns Flex on and ticks the regions' Flex box; then Quantize appears for audio.
- Logic's own instruments (Drum Kit Designer) are not in macOS's AU list; the slot menu finds them, with a Stereo /
  Multi-Output submenu. `load_plugin` refuses when track names repeat (two "Brit and Clean").
- **Edit > Paste of a .mid file URL** imports it ("Also import tempo information?" No / Import Tempo / Cancel) onto the
  track **under the mouse pointer**, not the selected one, and with Drag mode "No Overlap" it **deletes the regions it
  covers** there (Drum Synth Kit lost 7; Undo brought them back). Park the pointer over an empty track first.
- Rename needs the track selected (a header click); the Event List (Window > Open Event List) is an AXTable with
  position, pitch number and length per note, but only rows drawn on screen carry text.
- The selected track's channel strip in the inspector has the "volume fader" AXSlider (AXIncrement/AXDecrement) and the
  level in the AXTitle of "volume fader level" ("volume fader level, -12,0 dB"), usable without the Mixer.

## Mackie surface: facts learned on the real Logic (keep these)
- In plug-in edit, cursor **left/right** change the parameter page (Logic shows "Page 2/6" over the names for a moment);
  **up/down** go to the next insert slot; channel_right does nothing. Channel EQ has 6 pages.
- When a plug-in opens, the display can change and go quiet while the slot view's names ("Ins1Pl") still stand: wait for
  the names to go, not for any change. Logic reopens the page last shown, and may leave a plug-in window open.
- While a slot's V-Pot is turned, Logic writes the list name from that slot's cell on, so the first slot's label stays in
  front of it ("Cha EQ Compressor (s/s)").
- Setup: Logic > Control Surfaces > Setup, one Mackie Control with Output and Input Port
  "LogicProMCP Mackie". **Only one Mackie Control**: several side by side form one wide
  surface, Logic then will not bank this one and tracks past 8 are unreachable.
- The port is opened on the first logic_surface command, under a lock file
  (`$TMPDIR/LogicProMCP-mackie.lock`) so only one server copy owns it; the server only
  answers Logic's device query (no announcement), and Logic reconnects its existing unit.
- Handshake: Logic sends device query `F0 00 00 66 14 00 F7`; reply `01`+serial+challenge;
  Logic replies `02`; confirm with `03`. Display SysEx `12`, offset 0-55 top, 56-111 bottom.
- Logic **writes the display in pieces, often the other row first**: wait for the row you
  read to change (`MCUSurface.waitForRow`), not for any write.
- Logic **blinks an armed track's REC LED** by sending on/off itself; treat on-off-on as lit
  (`MCUSurfaceState.blinking`). A single recent "on" is not blinking (banking resends LEDs).
- Top row = 7-char abbreviated track names (KickIn, KicOut, SnrBot, FloTom); the last bank
  also shows "St Out" and "Master". Turning a V-Pot briefly writes the parameter name over the
  strip ("Pan"), and mode changes write a message over several cells
  ("Pan/Surround parameter: Pan"); bank matching waits these out.
- Pan mode: bottom row shows pan -64..+63, set exactly with set_vpot.
- Plug-ins: press "plugin" once = all tracks, one insert slot each (assignment "P1");
  press again = the **selected** track's 8 insert slots on the 8 strips (assignment "PL.",
  top cells "Ins1Pl".."Ins8Pl"). Turning an empty slot's V-Pot scrolls Logic's plug-in list
  (internal order, not alphabetical, mono "(m/m)" and stereo "(m/s)" entries; starts at "--"),
  pushing the V-Pot inserts. Pushing a filled slot opens its parameters: names on the top row
  may run over two cells ("Frequen"+"cy"), values on the bottom row of the strip that turns it.
  ParEQ test: Gain +3.0 dB and Frequency 200 Hz set exactly.
- Parameter names are Logic's own short forms, per plug-in (Compressor page 1: CirTyp, Thrs,
  Ratio, Attack, Rel, AutRel, MakeUp, AutGai). `MCU.matchName` accepts the full name when the
  short one is its letters in order from the first letter; if two fit it refuses and lists them.
- Logic's list order seen so far: Parametric EQ, Low Pass, High Pass, Low Shelving EQ, High
  Shelving EQ, Chorus, Flanger, Tape Delay, Echo, ... Fuzz-Wah, "Envelop…" (name cut off), DeEsser, Pitch
  Shifter, Ensemble, AutoFilter, Bitcrusher, Distortion, Overdrive, EnVerb ... (Compressor is
  further on; Expander/Microphaser/Phaser/SilverVerb also appear).

## Open items
1. Without the Accessibility grant (every install drops it) the server reads no track names, and `logic_surface`
   commands with a track then say "Track 15 does not exist; Logic has 1 tracks". Misleading, not fixed: check
   `logic_system permissions` first. Plug-in edit itself was run in Logic 21 Dec 2026: 17 of 17 opens in two slots worked
   (about 11 s each), and `set_param` reported what the knob showed. Frequency steps are not a fixed grid: LoCutF 80 landed
   on 81.5 from below and 78.0 from above.
2. To test a surface build without installing it: restart Claude and run the scratch build **before** any installed
   `logic_surface` command, which would take the port.
3. Fader scale: measured 20 Dec 2026 (`MCUFaderScale`; 0 dB = 0.7595 of travel, +6 dB = 0.906). `volume` still takes travel.
4. `open_midi` works end to end on Logic 13 (15 Dec 2026, build `a0d8217`): 4 tracks renamed Keys/Bass/
   Flute/Drums, patches Studio Grand / Simple Foundation / Mellotron Flute (program 73) / SoCal, tempo 100,
   Mixer hidden again, no warnings; checked on screen. Open question: Logic labelled the bass region
   "Bass (+12)" (region transpose +12 added on import, program 33); not yet checked by ear whether the
   bass then sounds an octave above the written notes.
5. Drum test project (saved 15 Dec 2026 as `~/Music/Logic/claude test.logicx`): 160 BPM, 10 audio tracks
   Kick In, Kick Out, Snare Top, Snare Bottom, Hi-Hat, Tom 1, Tom 2, Floor Tom, OH L (pan -64),
   OH R (pan +63), inputs 1-10, all armed. A Parametric EQ (+3 dB at 200 Hz) sits on Snare
   Top slot 1 and a Compressor (Threshold -18 dB) on Kick In slot 1 from testing; ask before removing.

## Working rules
- Verify every change against Logic (surface readback, AX, or a screenshot) before calling it
  done; earlier upstream code reported success without changing anything.
- Keep pure logic in `MCUProtocol.swift` and give it tests, even though tests cannot run here
  without Xcode.
- The user writes in Latvian or English; answer in the language of the message.
