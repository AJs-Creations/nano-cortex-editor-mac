# Changelog

All notable changes to Nano Cortex Editor for Mac. Versions follow [Semantic Versioning](https://semver.org).
The release workflow copies the section of a version into its GitHub Release notes and into the update alert.

## [Unreleased]

### Fixed

- **Input gate:** a preset whose gate value lies outside the range the editor shows as 0–100 % (the official app can
  store one) kept showing the previous preset's percentage. It now shows the pedal's raw value ("raw 82") in the chain
  and on the knob, with a note in the gate's inspector. AI assistants get no percentage for it instead of a wrong one.
- **Knobs and preset changes:** a value being dragged or typed while the preset changes (a footswitch, for example) is no
  longer written to the new preset. A change made while the preset is still loading is not made, and a notice says so,
  instead of showing up and disappearing. Opening a knob's value and leaving it without typing sends nothing, and a typed gate
  value may carry its % sign.
- **Effects:** the editor asks the pedal only for the values of effects that are on. A request that was still waiting when you changed
  the preset or switched the effect off could go out afterwards; reading an effect that is off can crash the pedal.
  When an answer of the pedal is late, effect values are not read until it has come and the pedal was asked once more, or it was
  connected again. A question that could not be sent no longer keeps them from being read, and after a footswitch assignment
  the preset is always read again: the pedal then plays the saved version.
  If an answer never comes, effect values stay unread until the next connection, and the editor says so.
- **Footswitch assignment:** when the pedal's confirmation got lost, the editor said that the pedal had not taken the assignment
  although it had. It now reads what the pedal has and says that, also to AI assistants, and never sends the assignment again by itself.
  When the pedal doesn't say it, the footswitches show "—" and AI assistants are told that it is not known, instead of the old
  presets, until the pedal has answered.
- **Refresh** keeps the preset, capture and cab names when the pedal's answer is not complete, and says that it failed. It could
  show used presets as empty when another read crossed it.
- **Save as while connecting:** Shift-Command-S and Return, pressed while the editor still said "Syncing…", could save over
  preset 2 without a warning, because every preset looked empty. Save, Save as, Delete, Rename, moving presets and footswitch
  assignments now wait until the presets have been read from the pedal, also after a lost connection.
- **After a short loss of the connection** the editor changes nothing until it has read the pedal again. Choosing another preset in
  that moment dropped, without a question, what you had changed on the pedal meanwhile. AI assistants get no answer from before
  the loss, and the last pedal's device settings and expression assignments are never written to another one.
  When it is lost while a save, a rename, a move or a delete waits for the pedal's answer, a notice says which preset it was for and
  that it could not be confirmed.
- **Empty presets:** only a preset the pedal itself lists as empty counts as free. One that is called "Empty", or whose name
  can't be read, was offered by **Save as** without the overwrite warning and could not be deleted. The slot usage scan, the
  footswitch picker and AI assistants follow the same rule. A name that can't be read no longer moves the presets after it.
- **Moving, renaming and deleting presets:** a quick **Save as** while a preset was being moved, or after a move whose new list did
  not arrive, could save over the moved preset without a warning. The editor now waits for the pedal's list before anything
  goes by the place of a preset. If the list can't be read, it says so and offers **Try again**, and AI assistants are told that
  it is not known. A rename or a save whose answer got lost is looked up, and a deleted preset is free once the list shows it.
- **Confirmations that were for another preset:** a save, rename, delete or move counted as done when the pedal's answer didn't say which
  preset it was for, and a rename or delete also when it named another one. The editor now reads what the pedal has in that case, and
  says so when it could not confirm it. A late answer to a first try no longer confirms a second one, and a rename or delete without an
  answer says "could not confirm" instead of "failed", because the pedal may have done it.
- **Save right after a move:** moving the loaded preset gives it another number, and for a moment the editor still had the old
  one, so **Save** could go to the preset that is there now. Until the pedal has said which preset is loaded, after a move and after
  deleting the loaded preset, nothing is saved, renamed or assigned, and AI assistants are told neither a current preset nor
  what the footswitches play.
- **Slot usage:** a scan that stopped early, because the connection was lost for example, counted as a whole one, so a slot that
  presets use could be shown as free, also to AI assistants and in the question before a slot is replaced. Only a scan that ran
  to its end counts now. A capture that was waiting for "Send" is no longer offered to the pedal that connects next.
- **A first sync that fails** no longer shows "Syncing…" for ever: the editor says why and offers **Try again**.
- **AI assistants** wait while a preset loads or the editor has just connected, instead of working with the old values. A
  change they ask for is never made on a preset the pedal switched to in the meantime, and a tone that did not fully
  arrive is no longer reported as done. If you move the same knob while the assistant's change still waits, yours is sent
  and the assistant is told.
- **Save:** Save and Save as first wait until every edit on screen is on the pedal, switches included, also one made while
  they wait. When one did not arrive, nothing is saved until the pedal has been read again. Save only reports success when
  the pedal has confirmed it, and it never saves over the preset the pedal was switched to in the meantime. **Save and
  switch**, **Save and assign** and **Save and reorder** go on only after a confirmed save. Anything changed after the save
  went out, in the editor or on the pedal, keeps the editor on the preset instead of being lost. **Save as**
  too counts as done only when the pedal has confirmed it, also when an AI assistant asked for it. If the pedal refuses that save or
  doesn't confirm it, the dialog closes and the assistant is told why.
- **The same knob on the pedal:** a knob or switch turned on the pedal right after it was changed in the editor counted as no change,
  so "Save and switch" and the like could lose it, and the editor kept showing its own value. Now it counts, and the pedal's is shown.
- **Edits the pedal did not take** no longer stay on screen as if they had arrived: the editor reads the pedal again.
- **Tempo:** a tempo edit stays with the preset it was made for. Steps, taps, a drag or a typed value begun before another
  preset loads, or before the same one is loaded again, are dropped instead of changing the new sound's tempo, and Return in a tempo field you didn't type into sends
  nothing. A step or a tap is no longer undone when the editor happens to read the same preset before it is written, and a
  tempo the pedal did not take is sent again when it is asked for again. Before NanOS 2.3, a step of the tempo trainer or a tap
  on the pedal no longer takes the place of the preset's tempo. Deleting the loaded preset counts as loading one: until the pedal
  has said what it plays now, nothing is changed or saved, and an AI assistant is not told that a tempo is set that the pedal
  doesn't have. A step, a tap or a drag that was still waiting when a preset was moved, switched, assigned or deleted was dropped
  without a word before NanOS 2.3. It counts as an unsaved edit now: it goes into its preset first, and the editor asks. While a
  preset loads or a move is read back, a new one is refused with the same note as other edits.
- **Metronome that follows the preset:** its tempo slider, still held when another preset was loaded with a footswitch, wrote its
  tempo into the new preset. It stops at the change now; take it again to set the new one. The same goes for a tempo typed there.
- **Tempo right after a footswitch, NanOS 2.3 and newer:** when the preset was changed on the pedal while a tempo change was still under
  way, the next tempo could show in the editor without reaching the pedal.
- **Tempo while a preset loads:** the tempo fields show "…" until the pedal has said the new tempo, instead of the old number.
- **Cab level and filters:** when the pedal doesn't report them (the cab is off, or plays straight from the library), the
  knobs show "?" instead of the last cab's values and don't turn from them. Click the "?" to type a value. A cab that is
  switched on, or another slot, is read before its knobs can be turned. AI assistants get `null` for unknown values and
  can't change an unknown level.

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
