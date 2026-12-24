# Changelog

All notable changes to Nano Cortex Editor for Mac. Versions follow [Semantic Versioning](https://semver.org).
The release workflow copies the section of a version into its GitHub Release notes and into the update alert.

## [1.4.0] - December 2026

Your presets can now live on your computer: export and import single presets, back up the whole pedal, keep a library of
presets offline, and restore a backup in full or in part. **If you use Claude Desktop with the `.mcpb` bundle of 1.3.0 or
1.3.1, replace it with `nano-cortex-1.4.0.mcpb`** (see AI assistants below).

### Added

- **Export and import a preset:** **Export Preset…** (⇧⌘E) saves the current preset as a `.nano-preset.json` file.
  **Import Preset…** (⌘O) checks a file completely before anything is sent, then applies it as **unsaved live edits**. It
  stops if the pedal changes presets or disconnects, warns about a missing capture or cab, and reads the result back to
  report any difference.
- **Back up the pedal:** **File → Back Up Pedal…** (⇧⌘B) reads all 64 presets and the footswitch and slot assignments into
  one file. The guitar output (Outputs 1L/2R) is muted while it steps through your presets and is set back afterwards. If a
  backup is interrupted, a banner offers to put the mute back.
- **Library tab** (⌘2; Cortex Cloud is now ⌘3): keep as many presets as you like on your computer and browse them without
  a pedal, with folders, tags, favorites, notes, search and filters, and a preview of the whole signal chain. Drag files in
  to import them. **Send to Pedal** applies a preset as unsaved live edits. The folder is `Documents/Nano Cortex Library`,
  shared with the Electron edition.
- **Restore a backup:** **File → Restore from Backup…** restores the whole pedal or only the presets you select. You first see
  what would change, and nothing is written until you confirm. The output is muted meanwhile, every preset is read back and
  compared, and a restore that was interrupted can be resumed. Capture and cab slots and expression assignments are
  restored only if you turn that on.
- **An open file format, version 1.0,** the same in both editions. Files made with test builds (`1.0-draft.1`) still open,
  and files of a later 1.x version open with a warning.
- **What the files don't hold:** captures and IRs are named, not copied. Exporting from the pedal and backing it up never
  save a capture file, an IR WAV or your pedal's serial number. Values that the pedal doesn't report (an effect that is
  switched off, the level and filters of some cabs) are marked as unread, and importing or restoring never overwrites the
  pedal's own cab level and filters with a guess.
- **AI assistants** can export, check and import presets and search and add to your library: 37 tools instead of 30.
  Importing still needs your click in the editor, and it only makes unsaved live edits.

### Changed

- **AI assistants, Claude Desktop bundle:** the editor and the assistant's helper now speak version 2 of their protocol, so
  the `.mcpb` bundles of 1.3.x no longer connect. Install `nano-cortex-1.4.0.mcpb` from the release page in their place.
  Entries made with **Add to Claude Desktop…** or **Add to ChatGPT…** use the helper inside the app: just restart the
  assistant after updating. Update both editions if you use both.

### Fixed

- **Presets on footswitch IIA or IIB load again:** firmware 2.3.0 refused the way the editor asked for them, so clicking such
  a preset did nothing.
- **A refused preset change is called that:** the editor says that the pedal refused the preset and which one it is still on.
  When that leaves unsaved edits, a backup, a restore or a slot usage scan stops instead of trying again over them.
- **A deleted preset counts as empty right away:** firmware 2.3.0 keeps the names of the old capture and cab in its list for a
  while, and the editor took such a preset for one in use.
- **Exact effect values:** the editor keeps the pedal's own number until you change a value, so files hold exactly what the pedal
  has. Worked out from the rounded value on screen, a switch such as an Analog Delay's Sync Note could move.

## [1.3.1] - December 2026

This release is about trust: the editor says that something is done only once the pedal has confirmed it, and a change
stays with the preset you made it for. There are no new features, and updating changes nothing on your pedal.

### Fixed

- **A possible crash of the pedal:** the editor no longer asks for the values of an effect that is switched off. Such a
  question has crashed a pedal. It could happen right after a preset change or after switching an effect off.
- **Changes stay with their preset:** when you press a footswitch on the pedal while a knob, switch, effect, capture, cab
  or tempo change is still on its way, the change is dropped instead of landing on the new preset. Until the new preset
  has been read, the controls wait. Opening a value field and leaving it without typing sends nothing.
- **Save** first waits until everything on screen has reached the pedal. **Save and switch**, **Save and assign** and
  **Save and reorder** go on only after the pedal has confirmed the save. Otherwise your sound stays, and the editor
  says why.
- **Save as, Rename, Delete, moving presets and footswitch assignments** are reported as done only when the pedal confirms
  them for the right preset. When it refuses, doesn't answer or the connection is lost, the editor says so and doesn't
  send it again by itself. A late answer to a first try no longer counts for a second one.
- **Save as right after connecting:** pressed on the keyboard while the editor still said "Syncing…", it could overwrite
  preset 2 without a warning.
- **After moving a preset**, a quick Save or Save as could overwrite the wrong preset. The editor now waits for the pedal's
  own list, and for the number of the loaded preset, before it uses them. When the list can't be read, it offers **Try again**.
- **Empty presets:** only presets that the pedal itself lists as empty are offered as free. A preset of yours that is
  called "Empty", or whose name can't be read, could be overwritten by **Save as** without a warning.
- **Preset names** no longer disappear or move up a row when an answer from the pedal is incomplete.
- **Connecting again:** nothing is changed on the pedal until its presets and its current sound have been read, so changes
  you made on the pedal meanwhile are safe. When the first reading fails, the editor says why and offers **Try again**
  instead of showing "Syncing…" for ever.
- **Tempo:** a tempo is no longer lost or set back around a preset change, a move, a delete or a footswitch assignment, and
  the metronome's slider no longer changes the tempo of the next preset. While a preset loads, the tempo shows "…".
- **Turned on the pedal right after the editor:** a knob or switch you move on the pedal just after the same change in the
  editor is no longer overlooked when you save.
- **Gate:** an amount outside the range the editor knows is shown as the pedal's own value, for example "raw 82". Before,
  the knob kept the last preset's percentage.
- **Cab level and filters** show "?" when the pedal doesn't report them, instead of the last cab's values. Click the "?"
  to type a value.
- **Slot usage:** a slot is called free only after a complete scan.
- **AI assistants** wait until a preset has been read, are told when a change did not arrive or could not be confirmed,
  and get no made-up numbers for values the pedal doesn't report.

## [1.3.0] - 2026-11-24

### Added

- **AI assistants** (Settings → Advanced → AI assistants, off by default). Claude Code, Claude Desktop, Codex, the ChatGPT
  desktop app, Cursor, VS Code and other MCP assistants on this computer can read the pedal and build tones as live
  edits: the current preset, captures and cabs in your slots and library, every effect with its ranges. Save, Save as,
  Rename, slot loads, the cab mic, footswitches and sending a Cortex Cloud capture still need your click in the
  editor's own dialog. Volume can only be raised in small steps, and preset switches with unsaved edits are refused.
  The assistant can also search Cortex Cloud with your signed-in Cloud tab and start a Live Preview. Setup lines with
  Copy buttons for each assistant, **Add to Claude Desktop…**, install links for Cursor and VS Code, and a
  `nano-cortex-1.3.0.mcpb` bundle for Claude Desktop on the release page. The editor must be open; the assistant
  never starts it. Manual: "AI assistants".
- Effects start quiet when an assistant builds a tone: when it picks an effect model or switches an effect on, that
  effect's level controls in dB (Output, Level, Volume and similar) start at 0 dB at most, and a value it sets itself
  is raised in steps from there. A model had come back with a stored +12 dB output.
- The assistants' guidance now says to build a new tone in an empty preset, never on your own preset, to start quiet
  (capture volume about −10 dB, a moderate amp level) and to ask before making it louder.
- Tested on a Nano Cortex (firmware 2.3.0) with an assistant building three tones (a clean, an 80s crunch and an
  ambient lead). Preset switches with unsaved edits and loudness jumps above +2 on the amp level were refused as
  intended. Works in the ChatGPT desktop app in a Work chat and in Codex; the plain Chat tab of the ChatGPT app can't
  use local tools yet (an OpenAI bug).

### Fixed

- Effect values measured against the official app on NanOS 2.3.0 (five knob positions each): Envelope Filter Freq
  (20 Hz–10 kHz) and Level (−60 to +12 dB), Graphic 9 HPF (20–500 Hz), Circular Delay Low Pass and Mod Rate, Dual
  Reverse Delay Low Pass (up to 20 kHz), Room Pre Delay, Mind Hall Pre Delay (up to 200 ms) and Decay (a percentage, not seconds) and Shimmer Decay
  (two decimals). Only the numbers change: a knob position sounds as before.

## [1.2.4] - 2026-11-18

### Added
- NanOS 2.3.0: the five new effects. Poly Octaver, Wham and Chief OC2 in Pre FX 1; Blossom (ST) and Shimmer in
  Post FX 3.
- The pedal's own metronome (NanOS 2.3.0). The Metronome window has two tabs: **Pedal** switches the Nano's click on
  and off and sets its volume, sound, time signature and subdivision, with tap tempo; **Computer** is the metronome as
  before. Starting one stops the other. The pedal doesn't report these settings, so the tab shows what the editor
  last sent.
- A **Global | Preset** switch next to the tempo: the pedal's tempo mode (NanOS 2.3.0).

### Fixed
- Hall, Room, Cave, Modulated and Ambience: every knob was labelled one position off (Mix changed the decay, Decay the
  pre-delay, and so on). Each knob now controls what it says. Saved presets are untouched and sound as before.
- On NanOS 2.3.0 the pedal did not take a typed tempo, and dropped the first step of a change.
- More effect values read as in the official app: High Pass and Low Pass of the delays and reverbs, Low-High Cut
  (both filters run 20 Hz to 20 kHz), Graphic 9 HPF and LPF, Envelope Filter (Attack, Decay, Level, Freq Depth),
  Dyn Depth of the delays (in dB), Trig Threshold of Dual Reverse Delay, Feedback and the filters of Circular Delay,
  and the times and rates that were shown on a straight scale (delay times, attack and release, Tremolo and Chorus
  rate, reverb decay and pre-delay, compressor ratios). Only the numbers change: a knob position sounds as before.
- Pre FX 2 no longer offers Pitch effects: the pedal doesn't take them there.

### Changed
- Tempo on NanOS 2.3.0: 40–240 BPM as on the pedal, a typed decimal is kept, and the tempo is read-only while the
  pedal follows a MIDI clock.
- Tested with firmware 2.3.0.

## [1.2.3] - 2026-11-05

### Added
- Graphic 9 has a nine-band fader bank, with HPF, LPF and Output below it. Bands move in 0.1 dB steps; double-click
  resets one to 0 dB and clicking its value lets you type one.
- An effect that is off shows the values last read from the pedal for this preset, marked as saved values: the pedal
  doesn't report an effect while it is off. They are replaced as soon as the effect is on, and they are only shown,
  never sent back as a whole.

### Fixed
- Effect values now read as in the official app for Graphic 9 (including which band is which), Parametric 3 (the band
  frequencies showed as 2.2, 4.1 and 6.2), Low-High Cut, the Cab/IR level and cutoffs, Transpose and Envelope Filter
  ([#31 in the Electron repo](https://github.com/AJs-Creations/nano-cortex-editor/pull/31), thanks @itsbreaded).
- After a preset change, a late reply from the previous preset can no longer land on the new one.
- The editor no longer asks the pedal for the values of an effect that is off (doing so once crashed a Nano); turning
  an effect on, in the editor or with a footswitch, reads its values.

### Changed
- The mark in the header and in About is drawn without the app icon's rounded square, as in the Electron edition. It
  always takes the accent colour. The Dock icon is unchanged.
- Settings → About, the README and the manual say the cross-platform edition also runs on Linux.

## [1.2.2] - 2026-10-29

### Fixed
- Sending a capture or an IR from Cortex Cloud to the pedal, and Live Preview, failed with "Cortex Cloud answered
  400": Cortex Cloud now requires the headers its own web client sends with a download, and the editor sends them too.

## [1.2.1] - 2026-10-24

### Added
- Capture **Info…**: a capture whose description is just its Cortex Cloud ID shows **Open in Cortex Cloud** instead
  of the ID, which opens the capture's page in the Cortex Cloud tab.

### Fixed
- Quitting during a Live Preview or an IR preview stops it on the pedal first (the app waits at most 1.5 seconds).
- After a Live Preview stops, the editor shows the preset's own capture again instead of the previewed one.
- After the Mac wakes from sleep, the editor reconnects to the pedal and reads it again; before, it could look
  connected without updating.
- Custom metronome sounds have their own folder, moved there automatically:
  `~/Library/Application Support/com.community.nanocortex/Metronome Sounds`. Removing the Electron edition's data no
  longer deletes them.

## [1.2.0] - 2026-10-23

This edition and the Electron edition now share version numbers.

### Added
- **Live sync with the pedal**: knobs, effect parameters, footswitch bypasses (and bypasses from the expression pedal's switch or a USB MIDI CC) and the expression pedal update the editor as they change on the pedal; the unsaved-changes mark follows the pedal's own report.
- **Reorder presets** by dragging a row onto another (works with the filter on); the order is read back from the pedal.
  The row under the pointer shows a ⋮⋮ grip at its right end, with the hand cursor over it; a row itself keeps the arrow.
- **Monitoring** in Settings → Device: Mute Input and Mute Outputs 1L/2R; a header **Mute** button for the input, read from the pedal at connect.
- **Cortex Cloud IRs to the pedal**: **Send to Nano** on each IR in your Cloud profile's Impulse Responses list (and
  **IRs** in the toolbar). WAV files up to 1 MB, PCM or float, mono or stereo.
- **Auditions**: **Live Preview** plays a Cloud capture on the pedal without storing it (with **IR: On / Off**), and
  ▶ on a library IR in the Cab / IR inspector plays it without loading it into a slot. Saving or changing the preset
  stops an audition first; if the pedal doesn't confirm the stop, the action doesn't happen.
- **From the library** in the Cab / IR inspector: factory cabs and your IRs with search, audition and **Delete…** for
  your own IRs.
- One transfer to the pedal at a time: a capture, an IR or a preview; another one is refused with a message until the
  first has finished.

### Changed
- Reverbs have their own colour in the signal chain (soft pink), so a delay next to a reverb no longer looks the same.

### Fixed
- A capture description of "null" counts as no description: capture **Info…** shows nothing there, and "null" is never
  sent to the pedal with a capture.
- Combo captures from the pedal (reported as "amp_combo") had no kind icon; they show the combo icon now.
- "Unsaved changes" stayed after you put your edits back the way they were saved: the mark, Save and Discard now follow the pedal's report.
- Closing the tuner keeps the guitar input muted if it was (the pedal needs the mute re-applied).

The Cloud IR, audition and IR delete entries port the Electron edition's, contributed there by @itsbreaded (its #14).
They are verified on a Nano Cortex (firmware 2.2.1), except Live Preview of a Cloud capture, which is not yet.

## [1.1.0] - 2026-10-20

### Added
- **Updates**: the app tells you when a new version is out and installs it for you.
- **Metronome sounds from your own samples**: Settings → Metronome → Sounds sets the accent, main beat and subdivision to a built-in sound or a custom sample (WAV, AIFF, CAF, MP3, M4A or FLAC).

### Fixed
- Connecting: the app remembers a pedal only once its editor service is ready, forgets a remembered device that turns out not to be a Nano Cortex, and stops with a clear message instead of waiting forever when the setup fails, times out (10 s) or connecting keeps failing.

## [1.0.0] - 2026-10-10

First public release of the native macOS edition.

### Added after release (same version)
- Signed with a Developer ID and notarised by Apple, so the download opens without security workarounds.

### Developer tools
- **Developer tools** switch in Settings → Advanced, off by default: Record, Activity (⌘L, View → Activity Log), the
  "Sent: …" status text, the Device page's hash and raw settings and a capture's hash only show with it on.
- The log file (`~/Library/Logs/Nano Cortex Editor/activity.log`) is still written for everyone, now capped: past
  about 2 MB it moves to `activity.1.log` (one old file kept).

### Help
- **Help → Show Log File** reveals the log file in Finder, for bug reports.

### Features
- **Bluetooth editing** of a Neural DSP Nano Cortex: connects in about two seconds, remembers the pedal and
  reconnects at launch (optional), reattaches by itself after a power cycle.
- **Preset browser**: the 64 presets with a filter, current preset highlighted, unsaved-changes prompt when you
  switch, right-click menus (load, rename, save the current sound here, assign to a footswitch, delete).
- **Save, Save as, Rename, Delete, Discard**: edits are live on the pedal; Save (⌘S) commits them. Save as writes the
  current sound into another slot; Discard reloads the preset as saved.
- **Signal chain**: gate, two pre effects, capture, cab/IR, three post effects. Bypass, change or clear any block;
  every parameter as a knob (drag, arrow keys, Shift for fine control, double-click to reset, click the value to type).
- **Captures and IRs**: the 25 capture slots and 5 cab slots of the pedal, loading from the pedal's library (factory
  and your own) with device-type and instrument icons, capture **Info…** (author, tags, hash), slot usage scan, cab
  microphone and position.
- **Footswitches**: the four 4-Preset-mode footswitch slots (IA, IB, IIA, IIB) under the preset list; click to load,
  right-click to assign.
- **Expression pedal**: per-preset sweeps (heel/toe in the parameter's units, invert) and on/off switches (heel-toe
  with delay, toggle with latch, invert), from the EXP pill in the chain.
- **Preset tempo** with − / +, a typeable field, drag and Tap; the metronome can follow it.
- **Tuner** overlay with mute.
- **Metronome**: Simple, or Advanced with time signatures, accent cells, subdivisions with swing, count-in, tempo
  trainer, gap trainer, Levels; five click sounds and any audio output.
- **Settings** (⌘,): accent colour (the Dock icon follows it), metronome defaults, connect at launch, remembered
  pedal, and a **Device** page with the pedal's name, firmware and serial, LED brightness and USB playback volume.
- **Cortex Cloud** tab: the Cortex Cloud website with its own login, and **Send to Nano Cortex** on a capture page,
  which streams the capture to the pedal's library and offers to load it into a slot.
- **Session recording** of every Bluetooth packet to JSON, and an **Activity** log (⌘L).
- **Menu bar extra**: link state, current preset with previous/next, tuner, metronome.
- **Demo mode**: a simulated pedal, to try everything without hardware.
- **Help and About**: the Help menu and Settings → About link the manual, the repository, issue reporting and the
  cross-platform edition; the connect card says why a connect isn't getting anywhere (Bluetooth off or not allowed,
  no pedal found yet) with a Troubleshooting link. A quiet **♥ Support** link sits at the right end of the status bar.

### Known limitations
- Footswitch assignment, expression pedal assignments, preset tempo and the Device page's LED brightness and USB
  volume were decoded from recorded traffic of the official app and verified against those recordings and demo mode;
  they are **awaiting confirmation on hardware**.
- Tested with Nano Cortex firmware 2.2.1 only.
- Presets cannot be rearranged by drag and drop yet, and Nano presets from Cortex Cloud are not supported.
- The pedal accepts one Bluetooth connection: quit the Cortex Cloud phone app first.
