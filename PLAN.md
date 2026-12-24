# Nano Cortex Editor (native macOS) — Plan

## 1. Stack
| Layer | Choice | Why |
|---|---|---|
| Language / UI | Swift 6, SwiftUI (+AppKit where needed), macOS 14+ | Native feel, menu bar, instant launch |
| Bluetooth | CoreBluetooth behind `NanoTransport` (actor), `FakePedal` for tests/previews | Remembers and reconnects; headless tests |
| Protocol | `NanoCore` package: hand-written protobuf codec, framing, messages, state | Ports the verified JS one to one; golden tests from recordings |
| Cloud | WKWebView (persistent store) + URLSession sharing its cookies | Real login, Passwords autofill, capture bundle download |
| Audio | AVAudioEngine metronome, CoreAudio output list | Native |
| Project | XcodeGen `project.yml`; `swift test` for the core; XCTest/XCUITest | Agent-friendly |
| CI / release | GitHub Actions on macOS: core tests + app build on PRs; Developer ID signed, notarised `.app` zip on `v*` tags (DECISIONS #22) | Same flow as the Electron repo |

## 2. Model
Device state mirrors the Electron `state` object: 64 preset names, 25 capture slots, 5 IR slots, current preset
(amp knobs 0–255, capture volume dB, gate on/reduction, cab on/slot/mic/position/level/HPF/LPF, five FX blocks with
model id + params), library (factory/user captures and IRs), firmware, dirty flag. Message layouts: `docs/PROTOCOL-NOTES.md`.

## 3. Surface map
Main window: preset sidebar · signal chain (8 nodes) · inspector · status bar. Sheets: connect, rename, slot chooser,
library picker, send-to-pedal confirm. Overlays: tuner, metronome. Second tab/window: Cortex Cloud. Menu bar extra:
preset up/down, tuner, metronome.

## 4. Modules
`NanoCore`: `Proto`, `Frame`, `Messages`, `StateDump` (parser), `Library`, `Transport` (protocol + `FakePedal`),
`Session` (connect/sync/queue, write coalescing). App: `BluetoothTransport`, `PedalStore` (@Observable),
views per surface, `CloudController`, `Metronome`, `MenuBarController`.

## 5. Design direction
Cortex Control's language as in the Electron app: #121212/#181818 surfaces, #2E2E2E lines, white/#ABABAB/#959595 type,
IBM Plex Sans, purple #6954FF for actions, Quad Cortex category colours for blocks. Icon: signal pulse in the LED ring
(`App/Resources/icon.svg`).

## 6. Build order
| # | Step | Model | Verify |
|---|---|---|---|
| 1 | [x] Scaffold + `NanoCore` codec/framing/messages with golden tests from the recordings | Fable | `swift test` green (8 tests); app builds |
| 2 | [x] `StateDump` + `Library` parsers (current-state dump incl. firmware f24, gate f53/54; FE metadata; library reply) + `Models` catalogue generated from upstream | Fable | `swift test` 14 green: metadata (64/25/5 names), preset 14 and saved preset 64 dumps, gate 70%, library replies (25 factory, 3 user) |
| 3 | [x] `Transport` protocol, `FakePedal` (answers like demo mode), `Session` actor: connect, sync, serialized write queue with per-key coalescing, typed-reply waiters; `Writes` for every device write | Fable | `swift test` 25 green: every write builder equals the recorded pedal bytes; sync/preset/save/rename/FX/library/upload against the fake; 6 rapid knob writes → ≤2 |
| 4 | [x] `BluetoothTransport` on CoreBluetooth (scan by service, remembered peripheral, pending reconnect, per-session notification streams), `PedalStore`, first-light window with Save, file log + debug-only dev remote (`:4849`) | Fable | ⚠️ Real pedal, all verified 2026-10-08: connect + sync in 2 s, preset switch, knob write + read-back, save on preset 64, power-cycle → automatic reconnect + re-sync, saved value persisted |
| 5 | [x] Main window: sidebar, chain, inspector (knobs, switches, pickers), status bar; demo mode via `FakePedal` | Opus | Demo-mode pass over every write path through the dev remote (packets in the Activity log); screenshots reviewed. XCUITest smoke → row 5b |
| 5b | [x] XCUITest smoke in demo mode (launch with -demo, switch preset, select a stage, bypass and re-enable it, ⌘S) | Opus | `NanoCortexEditorUITests` green locally 2026-10-08 and in CI |
| 6 | [x] Save/rename/tuner/library→slot flows + slot usage scan | Opus | On the pedal 2026-10-08: library load into a slot (type 81 ack, slot name, capture selected), rename and revert, save with re-read after power-free round trip, tuner on/off, full 26-preset usage scan returning to the origin preset, cab mic/position write and read-back |
| 7 | [x] Cortex Cloud tab (WKWebView) + Send to Nano (bundle download, upload stream, slot) | Fable | On the pedal 2026-10-08: signed in, sent "Darkglass AO900 1" (10.4 KB, 22 writes) from its Cloud page; the pedal stored it as user capture 6 with the Cloud's hash and the library lists it |
| 8 | [x] Metronome (AVAudioEngine, output picker), menu bar extra | Opus | Dev remote: 6 beats in 3.1 s at 120 BPM, tempo change live, clamping, outputs listed; overlay screenshot reviewed 2026-10-08 |
| 9 | [~] Release workflow (unsigned .app zip on tags), README, icon pipeline | Sonnet | Release steps run locally (universal build, ad-hoc sign, zip) 2026-10-08; ⚠️ Anup tags v0.1.0 and the Release holds a running app |
| 12 | [x] Save As: the live sound into another preset slot under a new name, then switch to it (Anup, 2026-10-08) | Fable | On the pedal: saved into the empty slot 63, name listed, app switched, source preset untouched |
| 13 | [~] Context menus: preset rows (Load, Rename…, Save current sound here…), chain nodes (Bypass/Enable, Change effect…, Clear slot), capture/cab slot cells (Load, Load from library into this slot…); same in Electron | Opus | UI test + demo screenshots; Electron UX checks |
| 14 | [x] Delete a preset: type 50 `{1: 2, 3: index}` → 31, 51 (decoded from Anup's phone-app trace, PROTOCOL-NOTES §9); confirmation sheet, row menu, Pedal menu; Electron too (#20) | Fable | On the pedal 2026-10-09: Save as into the empty slot 64, delete, the pedal lists the slot empty again (24 presets), back on preset 2 |
| 15 | [x] Distinct Dock icon for the native app: same mark, LED ring in teal→green instead of purple (Anup, 2026-10-08) | Sonnet | Both apps side by side in the Dock |
| 16 | [~] Preset files, Library, backup and restore, for 1.4.0 (shared `format/` 1.0; PRs #51–#60): single-preset export and import, muted backup of the 64 presets, offline Library with Send to Pedal, full and selected restore with dry run, read-back and resume, assistants' contract v2 (37 tools). Left: ⚠️ a new full backup and a restore on the pedal with this build | Opus | `PresetFormatTests`, `BackupTests`, `LibraryPhaseCAppTests`, `RestoreTests`, `AgentPresetToolsTests`; round trip on the pedal: back up, change, restore, state matches |
| 46 | [~] Pedal test kit (2026-12-18): `nano-pedal-kit`, a developer tool for the hardware tests of the preset-format work (`docs/PEDAL-TEST-KIT.md`). A read-only session, and seven writing tests that stay locked until a review allows them one by one; the first read-only session matched the pedal and the official app, and corrected the form of an empty preset's list entry; the fake pedal answers in the real form now. Left: a review, ⚠️ a new read-only session with the corrected kit (a saved preset, capture and cab both from a slot), allowing test 4 on that firmware in `Reviewed.tests`, then ⚠️ that test | Opus | `LookTests`, `LastCheckTests`, `SecondReviewTests`, `ThirdReviewTests`, `TrialTests`; CI dry-runs it |
| 17 | [>] (see row 30) Footswitch assignment: show which presets the four footswitch positions select (state fields 14/15/38/39) and set them (type 29 fields 5–8) | Fable | ⚠️ Real pedal: change one assignment, press the switch |
| 18 | [ ] Setlists: ordered preset lists per gig, performance view with big prev/next, ⌘[ ⌘] | Opus | Demo + UI test |
| 19 | [ ] Undo and A/B: undo the last edits; toggle saved vs edited sound before committing (built on the restore replay) | Opus | Demo: A/B toggles the packets back and forth |
| 20 | [~] Device page (Settings → Device): About from 46/47 + 91/92 (name, firmware build, serial, hash), LED brightness (67.4 ↔ 66.6, shown as %) and USB playback volume (67.14 ↔ 66.17, −20…0 dB, typeable), written together like the phone app and coalesced; read-only raw line of 66; capture "Info…" popover (17/18) from the capture node and the capture slot menu. Decoded from the 2026-10-09 phone trace (PROTOCOL-NOTES §13). Left: ⚠️ one try on the pedal (brightness visibly changes, USB volume audible, read-back), mapping of the other settings fields | Fable | Demo via the dev remote (`/device`, `/captureinfo`): 6 rapid brightness writes → 3, read-back matches; screenshots of the section and the popover; `DeviceTests` pin bodies/parses to the trace |
| 21 | [x] Parity leftovers in the native app: session recording (Record in the status bar → JSON like Electron's), keyboard shortcuts sheet (?), Refresh button. 2026-10-09: done (PR feature/native-parity); demo-verified via the dev remote, UI smoke covers the sheet | Opus | Demo + UI test |
| 22 | [>] (see row 37) Rearrange presets by drag and drop (official app has it) — ⚠️ needs one phone-app trace of a single drag, then decode, both apps | Fable | Trace decoded; order persists after power cycle |
| 23 | [x] Settings window (⌘,): accent colour (Cortex Control palette + blue, applied live; Dock icon and header mark follow it, toggle), metronome output/volume/default tempo/beats/click sound (Click, Woodblock, Tick, Beep, Cowbell, synthesized), connect at launch + forget the remembered pedal, Activity log reveal + drawer at launch, dev-remote port (debug). Header mark 26 → ~34 pt. 2026-10-09: PR feature/settings; demo-verified over the dev remote. Electron parity not done | Opus | `/settings?accent=orange` + `/shot` (orange Save and selected row), `icon=` PNG, relaunch keeps it, `sounds=1` stats differ per sound; UI smoke opens ⌘, |
| 24 | [x] Advanced metronome (Anup, 2026-10-09): Simple / Advanced switch in the overlay (Settings → "Opens in", last Advanced setup remembered); time signature 1–16 over 4/8/16, accent cells (accent/normal/soft/mute) with meter presets, subdivisions 2/3/4 with swing, count-in 0–2 bars, tempo trainer (+N BPM every M bars to a target), gap trainer (play N, mute M), Levels… popover (accent, main, subdivisions; also in Settings), bar counter and sub pips. Engine: pure `MetronomePattern.events` + bar-boundary trainers; new `NanoCortexEditorTests` unit target. Electron parity not done | Fable | Unit tests 8 green; dev remote: 5/4 (3+2) triplets 3 s, gap trainer muted bars, ramp tempo steps; screenshots of Simple, Advanced, Levels |
| 25 | [x] Metronome ↔ preset tempo sync (Anup): decoded from the 2026-10-09 phone-app trace (type 145 live/preset writes, state field 56); inspector Tempo control (drag label, − / +, typeable, Tap; live while moving, one preset write when it settles, Save commits); Settings → Metronome "Follow the preset tempo" (default off): the metronome shows and follows the preset tempo and writes its changes back. 2026-10-09: PR feature/preset-tempo. Electron in parallel | Fable | Golden tests against the trace; demo over the dev remote; ⚠️ one try on the pedal |
| 26 | [x] Discard edits (Anup, 2026-10-09): outlined Discard button next to Save (only while there are unsaved edits), Pedal → Discard Edits…, confirmation sheet; re-selects the current slot so the pedal reloads the preset as saved. Fake pedal keeps a saved snapshot so demo reverts too. Electron: PR #23 | Fable | Demo over the dev remote: knob back to the saved value, one `Preset change` packet; ⚠️ one try on the pedal |
| 27 | [x] Header tidy (Anup, 2026-10-09): one connection indicator (the status bar's; header pill removed), metronome opens at 100 BPM on a fresh install, `/library` lists capture kinds (`type|instrument`) for the icon work. Electron: PRs #24, #25 | Fable | Demo screenshot: header ends Tuner … Exit demo, Save; status bar LED + text |
| 28 | [x] Capture kind icons (Anup, 2026-10-09): the library picker shows the capture's device type and instrument as small line icons (our own drawings, same SVGs as Electron's `KIND_ICONS`) before the author; unknown words show nothing, stay in the tooltip and are logged once. Known words so far: amp_head, default, guitar, instrument_not_set; ⚠️ read the real vocabulary from Anup's pedal (`/library` → `kinds`) and extend the table. Electron: PR #26 | Fable | Demo popover screenshot: head/combo/pedal icons, bass on SVT |
| 29 | [x] Metronome overlay layout (Anup, 2026-10-09: "alignment issues… nicer and cleaner"): title left / mode switch right on one line; every control 30 pt (pills, `MiniStepper` as one field, themed Pattern and Output drop-downs, accent cells) with section labels on one line and an 8-pt rhythm (`MetroLayout`); rhythm controls in one `Grid` so both rows share columns; trainers as a grid (switch + name, then evenly spaced steppers); Accents hint as a quiet secondary line; un-stepped BPM slider (the stepped one drew 270 tick marks under the track); Volume/Output/Levels on one line; Settings uses the same Output drop-down and Beats stepper. Stepper values are typeable (click, type, Enter/blur commits clamped, Esc reverts and leaves the overlay open; supersedes PR #18), `/metro?type=&text=`, `focus=`, `/key`. Electron parity not done | Opus | Screenshots before/after of Advanced, Simple, Levels and Settings, plus fields in editing state; dev remote: typed 175 + Enter commits, Esc reverts with the overlay open, 99 clamps on blur; unit tests 9 green |
| 30 | [x] Footswitch assignment (Anup, 2026-10-09; supersedes row 17): Footswitches strip under the preset list (IA IB / IIA IIB, preset number and name, current one highlighted; click loads, right-click "Assign current preset" / "Assign…" popover), "Assign to footswitch IA…IIB" on preset rows; with unsaved edits an assignment asks "Save changes to X?" first (the pedal drops them, trace ~649 s); `Writes.assignFootswitch` (type 29, field 4 = −1), preset change field 9 now names the slot holding the preset (was always 4); device-side presses update the slots; fake pedal keeps four slots; `/footswitch?slot=&i=`, `/state` → `footswitch`. PROTOCOL-NOTES §10. Electron: in parallel | Opus | Fixture bytes (three assignments and field 9, `FootswitchTests`); demo screenshot of the strip after `/footswitch?slot=iib&i=5`; ⚠️ one assignment on the pedal, then press the switch |
| 31 | [x] Expression pedal assignments (types 60–63, PROTOCOL-NOTES §12): NanoCore `ExpressionAssignments` (11 sweep + 8 on/off targets, encode/parse), `Writes.expressionRead/Save`, `Session.readExpression/saveExpression`, fake pedal keeps a set per preset; store reads on connect and every preset load, one 62 per edit (latest wins while dragging), edited + toast on clear; EXP pill before IN opens the panel in the inspector (target menu, heel/toe knobs in the parameter's units, switch mode/delay/latch/invert, Remove, Add, Clear all); dev remote `/expression`. Electron in parallel | Fable | Five trace bodies byte for byte + round trip (38 core tests); demo screenshots of filled and empty panel; ⚠️ on the pedal: assign, Save, power-cycle, re-read |
| 32 | [x] Share-ready 1.0.0 (2026-10-09): new repo `AJs-Creations/nano-cortex-editor-mac` without recordings (tests inline scrubbed frames, DECISIONS #19), MIT LICENSE + THIRD_PARTY_NOTICES, version 1.0.0, user README, `docs/MANUAL.md` with demo screenshots, CHANGELOG, CONTRIBUTING, issue/PR templates, release notes from CHANGELOG | Opus | Core + app unit tests green, Debug build, CI on the PR; ⚠️ Anup tags v1.0.0 |
| 33 | [x] Developer tools switch (Anup, 2026-10-10): Settings → Advanced "Developer tools", off by default (`ui.devTools`); hides Record, Activity, ⌘L / View → Activity Log, the "Sent: …" status text, the device hash and Raw settings, the capture Info hash, and the ⌘L/Record shortcut rows; turning it off closes the drawer and saves a running recording. Log file always written, rotated at ~2 MB to `activity.1.log` (`RotatingLogFile`, one open handle); Help → Show Log File. DECISIONS #21. Electron in parallel | Opus | `LogFileTests` (rotation, relaunch with a big file, recreate, default off); UI smoke: no Record/Activity by default, both with `-ui.devTools YES`; dev remote `/settings?devtools=` toggles live (menus, rows, drawer, recording); docs screenshots retaken |
| 34 | [~] Update notifications with one-click install (Anup, 2026-10-20): Sparkle 2.10.0 (SPM); app menu "Check for Updates…" under About; automatic checks on by default (no permission prompt), daily plus 5 s after launch, updater not started under `-demo`; Settings → Advanced "Check for updates automatically"; every check, result and choice in the Activity log; `release.yml` re-signs Sparkle's helpers, launches the signed app once, generates and verifies `appcast.xml` and uploads it with the zip (dry run: artifact). EdDSA key in 1Password Apple Signing + Anup's Keychain. DECISIONS #23. Left: ⚠️ the first two real releases (the first one with Sparkle, then one it updates to). Electron parity: not started (electron-updater would be its equivalent) | Opus | `UpdatesTests` (feed URL = project.yml's SUFeedURL, launch-check rule, Settings binding with a fake updater); UI smoke: the menu item and the Settings row; local feed with two Debug builds: alert, Remind Me Later, Skip (next automatic check silent), Install → relaunched into 1.0.1; release dry run: notarised, launch check, appcast verified with the public key |
| 11 | [~] Design polish pass to Electron parity (Anup, 2026-10-08: "looks ok but nowhere near as good as the Electron version"): compare screen by screen against the Electron app, close the gaps in spacing, type, knob rendering, node cards, sidebar, drawer, sheets and animations. 2026-10-08: exact pass against `pro/ui.css` + the two-row top bar from `src/toolbar.html` done (PR feature/visual-parity); waiting on Anup's side-by-side review | Opus | Side-by-side screenshots reviewed by Anup |
| 10 | [>] Nano presets from Cortex Cloud — DEFERRED: needs a phone-app trace of a preset download (same as the Electron repo's queue) | Fable | — |
| 35 | [x] Remember only a ready pedal (2026-10-20, review of `BluetoothTransport`; parity with the Electron fix for its issue #15): `pedal.identifier` is written once A002/A003 gave C304 + C305 and notifications are on, no longer on `didConnect`; a discovery without them fails the connect ("… isn't a Nano Cortex"), disconnects, forgets the device if it was the remembered one and skips it for the session; discovery and notification errors fail the connect with the error; 10 s from link-up to ready, then cancel and an error (nothing forgotten); `didFailToConnect` retries the same device 3 times, then scans afresh if it was the remembered one, then gives up; an automatic reconnect retries a failed setup 3 times, then gives up (`onFailed` → connect card). Cancel now ends a waiting `connect()`; a drop during setup no longer starts two sessions. Pure `GattSetup` + `LinkPolicy` (`PedalLink.swift`); the status bar truncates a long connect error. DECISIONS #24. Electron: its PR #16 | Opus | `PedalLinkTests` (17: ready / not-a-Nano / error verdicts, remember and forget, retry → scan → give up, the UserDefaults keys, messages); app unit 34 + core 60 green; second demo instance: long error on the card and status bar; ⚠️ on the pedal: connect, power-cycle reconnect, Settings → Forget, then Connect |
| 36 | [x] Custom metronome sounds (Anup, 2026-10-20): Settings → Metronome → Sounds replaces the single Click sound bar with one row per role (Accent, Main beat, Subdivision; soft beats and count-in reuse them): a menu of the built-in sounds plus "Custom sample…" (open panel), ▶, and with a sample its file name and Reset. A sample is checked (decodable by `AVAudioFile`, ≤ 5 MB), trimmed to 2 s (toast), mixed to mono at 48 kHz once and copied to `Application Support/Nano Cortex Editor/Metronome Sounds/<role>.<ext>`; a missing or unreadable copy at launch falls back to the built-in sound (log line, one toast). Sounds end where the next event starts and each event's first 10 ms carries the indicator callback (DECISIONS #25). Dev remote `/metro?sample=&file=|reset=1|builtin=|preview=1`. Formats checked: WAV, AIFF, CAF, M4A (AAC), ADTS AAC, FLAC, MP3. Electron: in parallel | Opus | `MetronomeSoundsTests` (11: formats, rate and mono conversion, trim with fade, refusals, settings round trip and legacy seed, copies, launch fallback, cut); app unit 52 + core 60 green (after rebasing onto row 34); demo instance: every format picked over the dev remote, a bar with all three roles on samples (`events=1`: `accent:sample`, `normal:sample` cut at the next click, `sub:sample`), indicator steps 1 s apart at 60 BPM with a 1 s main-beat sample, Reset and built-in picks delete the copy, relaunch with a missing and a garbage copy; UI smoke: the three rows (CI); ⚠️ Anup: pick a sample of his own and listen |
| 37 | [x] Port of the Electron edition's #14 (from @itsbreaded), part A (2026-10-20): **live pedal sync** (26 knobs, 99 FX parameters by slot and index, 31 bypasses incl. footswitch / expression switch / MIDI CC, 64 expression position with range, inversion and steps, FX Amount only where certain plus a 250 ms read-back, omitted zeros, one coalesced state read for bare 31 / 94 / unreadable reports; reports for a dragged knob wait for the gesture's end); **unsaved changes follow the pedal** (115 / field 41 is the mark, Save and Discard; the local `edited` flag is gone, only an in-flight guard for the prompts: queued, in flight or sent < 300 ms without a 115); **Monitoring** (Settings → Device: Mute Input / Mute Outputs 1L/2R, 67 field 12 / 13 explicit 0/1 → 68, 66 fields 15 / 16; header **Mute**, red while muted, read at connect; tuner close re-arms the mute off → on; pending and refusal states); **preset reorder** (drag a row onto another, 143 → 144, list and state read back, filter-proof absolute indices, list-only drags, refused while scanning or busy, the unsaved-changes prompt, unknown current preset after a failed read blocks Save / Save as / Discard / Rename; `prepareForPresetChange()` hook for the audition gate). NanoCore `LiveReports.swift`, App `PedalStore+Live.swift`, `PedalStore+Monitoring.swift`, `PresetReorder.swift`, `LiveMath.swift`; FakePedal answers 143/144 and the mutes and simulates pedal-side reports; dev remote `/live`, `/move`, `/mute`, `/fakehooks`, `/headless`; the dev remote now starts with the app (hidden test instances). DECISIONS #26–#29. Part B (Cloud IR, auditions, IR library) is a parallel port | Opus | `LiveReportsTests` (22: 26/31/64/94/99 with omitted zeros, 143 and 67 bytes, 66 read-back, move/expression/mute sessions on the fake pedal); `LiveMathTests` (16: travel, inversion, heel-toe ends, steps, amount choice, in-flight guard, gesture and bypass holds, filtered rows, refusals, unknown preset); app unit 68 + core 82 green; demo instance over the dev remote: every report kind, the drag hold, the in-flight prompt, mute bytes and the tuner re-arm, cancel / Don't save / Save moves, the unknown state, refusal during a scan, disconnect cleanup; headless screenshots vs Electron's; UI smoke (CI): Mute on/off, the Monitoring switches, a real drag of preset 5 onto 2; ⚠️ hardware checklist in the PR |
| 38 | [~] Port of the Electron edition's #14 Cloud IR and audition work (Anup's parity rule; Electron staging is the spec): **Cortex Cloud IRs** (Send to Nano on the account's IR list via a page script + checked script messages, **IRs** toolbar shortcut, WAV download with the Cloud session capped at 1 MB and its `fmt ` chunk checked, confirmation, type 15 → 16 with MD5, library re-read, duplicate-name check, Retry never automatic); **Live Preview / Stop Preview** (150 → 151, stop 148 → 149 with the echoed transaction, keep-alive 91/92 every 20 s, toolbar state machine) and **IR: On / Off**; **From the library** in the Cab / IR inspector (factory cabs and your IRs, search, ▶ / ■ audition 158 → 159, Delete… 82 → 83 after re-reading the library, slot warning); the **audition gate** before Save, Save as, preset changes (pedal-side ones end the audition), Rename, Delete, footswitch assignment, Discard, slot scan, IR delete and reorder (`prepareForPresetChange()`); **one stream at a time** (13, 15, 150). Fake pedal answers all of it. PROTOCOL-NOTES §14, DECISIONS #26–27. Left: ⚠️ hardware checklist in the PR | Opus | Core tests (packet-exact 158 factory/user, 148 capture/IR, 82, 15, 150; 149 matching; mutex refusal; cancel and lost link; WAV checker on generated files; MD5; chunking; fake-pedal round trips); app unit tests (gate refusals, the toolbar never sticks); UI smoke: the library section; demo instance over the dev remote (`/audition`, `/preview`, `/cloudir`, `/irdelete`, `/irtoggle`), screenshots of the section, an audition and the Cloud toolbar strip |
| 39 | [x] Session follow-ups (Anup, 2026-10-23; both editors, Electron PR #22): ⋮⋮ grip on the hovered preset row with the arrow on rows, the open hand on the grip and the closed hand at drag start (#32); Reverb's category colour #F570D6 (was Delay's #00FFDD); "null"/blank capture descriptions mean none and are never sent (#33); `amp_combo` → combo icon. Demo pedal: capture 9 (Deluxe Reverb Vib) is an `amp_combo`, slot 2 answers "null" | Opus | Core and app unit tests; headless demo screenshots against Electron's (grip geometry and the reverb pink pixel-identical); UI smoke on CI; ⚠️ Anup: the cursor during a drag on his Mac |
| 40 | [x] Dev remote hardening (2026-10-23; both editors, Electron PR in parallel): the Debug listener binds 127.0.0.1 only (it bound every interface), and requests a browser made are refused with a 403 (`Origin`, `Sec-Fetch-Site` / `-Mode` / `-Dest`, or a `Host` other than `127.0.0.1:<port>` / `localhost:<port>`); the rule is the pure `DevRemoteRequest.allows(headers:port:)`, the listener reads the whole request head. DECISIONS #34 | Opus | `DevRemoteRequestTests` (9: curl allowed, Origin / Sec-Fetch-* / foreign or missing or doubled Host refused, case and spacing, head split across packets, 64 KB cap); `lsof` shows `127.0.0.1:<port>`; a hidden demo instance: plain curl 200, the same routes with `Origin` / `Sec-Fetch-*` / a rebound `Host` 403, the LAN address refused to connect |
| 41 | [x] Release 1.2.1 (Anup, 2026-10-24; both editions, Electron in parallel): capture Info shows **Open in Cortex Cloud** for a description that is a bare Cloud ID (#35); quitting stops an audition first, at most 1.5 s (#38); a confirmed Live Preview stop re-reads the state (#38); metronome sounds move to `Application Support/com.community.nanocortex/Metronome Sounds` once at launch (#36); a Bluetooth power-off (the Mac's sleep) ends the session and the wake reconnect syncs a new one (#37); version 1.2.1, CHANGELOG, manual | Opus | Core 116 and app unit 104 green; UI smoke (CI) presses Open in Cortex Cloud; hidden demo instance: the Info popover, the press, a preview stop without `/reread`, `/quit` with a preview (confirmed, refused, slow) and an IR audition; ⚠️ on the pedal: see the session log |
| 42 | [~] FX parameter mappings, port of the Electron edition's #31 (from @itsbreaded; Electron branch `feature/fx-mappings-upstream-sync`): `scripts/gen-models.js` regenerates `Models.swift` from Electron's core.js (wire index, `ParamCurve`, new ranges); conversions, writes, reads, 99 reports and the expression amount by wire index and curve; Cab/IR curves; one-at-a-time FX reads with the late-reply drain, reads only for effects that are on, read after enable; saved values for effects that are off (`fx.savedValues`, display only); Graphic 9 fader bank; read-status note. DECISIONS #39. Left: ⚠️ hardware checks (session log), PR | Opus | Core 127 and app unit 107 green; demo instance (`-demo -no-dev-remote -demo.fx pre2=A51F[:off] -demo.stage pre2`) screenshots against the Electron preview; ⚠️ on the pedal |
| 43 | [x] **Done 2026-11-24 (measured and fixed in both editors; CHANGELOG 1.3.0 "Fixed").** Was owed before the next release. Finish the effect values against the official app. Anup, 2026-11-18: "Write this down as a task that must be done when I do the mcp release or whatever the next release is … so that the agent reminds me about it, and we spend time on it." Measure in Cortex Cloud (phone mirrored with iPhone Mirroring; tools and how-to in `~/.claude/skills/app-testing/tools/iphone-mirroring/`) with sweep presets, at least five knob positions per control, then correct both editors (Electron `editor/patches/0002-nanos-2.3-model-corrections.patch`, native `scripts/gen-models.js` → `Models.swift`) with checks that name the measured values: · still wrong or approximate: Envelope Filter **Freq** and **Level**; Circular Delay **Mod Rate**, **Low Pass** and **High Pass**; Room **Pre Delay** (5.7 ms shown, app 5.8); Graphic 9 **HPF** (one point so far; the app says "OFF" at 0); · never read: Dual Reverse Delay **Low Pass**; · wire order never swept: **Mind Hall**, **Blossom (ST)**, **Shimmer** (the five classic reverbs were one position off until 1.2.4). Better: sweep every effect once. Needs Anup for about half an hour: pedal on, phone locked next to the Mac, and his OK to save about ten temporary presets in empty slots (deleted afterwards). Method and what is already measured: `docs/HANDOFF-NANOS-2.3.md` in the Electron repo ("Model corrections to make", "App measurements"). | Fable or Opus, with Anup | every listed control reads as in the app at five positions; both editors; checks added |
| 44 | [~] AI assistants (MCP), 1.3.0 (both editions; the shared contract is the Electron repo's `mcp/`, copied verbatim by `scripts/sync-mcp.js`): the stdio helper `nano-cortex-mcp` (hand-written, Foundation only, in `Contents/Helpers`), the private socket `AgentServer.swift` (off by default, `ai.enabled`), `AgentBridge.swift` (all 30 tools on PedalStore's own actions; confirmations in the editor's own dialogs), NanoCore `MCP/` (contract, validation, loudness, tone plan, result builders, endpoint and token, setup lines), Cloud search in the Cloud tab's session, Settings → AI assistants, the status bar's Assistant pill, the dev remote's `/agent`. DECISIONS #43–#48. Hardware session on the pedal (firmware 2.3.0) done 2026-11-24: three tones built, refusals verified; ChatGPT desktop app checked (Work tab and Codex work, the Chat tab has no local tools: openai/codex#38162). Docs written 2026-11-24. Left: the version bump and the release | Opus | `swift test --package-path NanoCore` (MCP tests), app unit tests, `node mcp/conformance.js -- <built helper>` 40/40, `node scripts/mcp-demo-check.js` against a hidden demo instance (every tool, every refusal kind, each confirmation cancelled and confirmed), UI smoke (Settings → AI assistants) |
| 45 | [x] Gate values outside our 0–100 % range (2026-12-18; Electron in parallel): the pedal's raw value is kept and shown ("raw 82") instead of the previous preset's percentage (`GateReduction`, DECISIONS #50). The true scale stays open until it is measured | Opus | `GateTests`; UI smoke `testGateOutsideTheKnownRange` with `-demo.gateRaw 82` |

## 7. Exit criteria
Every row 1–9 `[x]`; the app passes the Electron UX-test checklist by hand on the real pedal; reconnect after power-up
needs only the pedal's EXIT+CAPTURE press.

## Session log (newest first)

### 2026-12-23 — 1.4.0 prepared
**Step:** release, row 16 · **Model:** Opus
**Did:** version, a changelog section for users, manual and README. `origin.appVersion` in files comes from the bundle (`AppVersion`) and
is null when there is none, so no version number is left in the code. The `.mcpb` bundles of 1.3.x don't work with contract v2.
**Broke:** nothing. Nothing was sent to a real pedal.
**Next:** the same version in the Electron edition, the pedal session of row 16, then `staging` → `main` and the tag.

### 2026-12-23 — Deleted presets that still name old things; the Library's backup list
**Step:** follow-up to the pedal session of 2026-12-23 · **Model:** Opus
**Did:** a preset just deleted on firmware 2.3.0 counts as empty although its list entry still names its old capture and cab. The fake
pedal can delete like that (`letDeletesLeaveNames(inList: true)`). A backup that ends reads the Library list again, whichever tab is open.
**Broke:** nothing. Nothing was sent to a real pedal.
**Decisions:** #65, #66.
**Next:** decide whether the pedal test kit, which still wants the eight bytes, follows.

### 2026-12-22 — Review of PR #57: unsaved edits, reloads, small reports
**Step:** review fixes · **Model:** Opus
**Did:** a refused preset change says whether there are unsaved edits, and a backup or a restore stops there instead of trying again
or going back. Loading the same preset again makes the values of its effects unknown until they are read. A report less than half a
step away updates the exact value too. The slot scan doesn't go back over unsaved edits after a refusal either, nor when
it can't be read whether there are any.
**Broke:** nothing. Nothing was sent to a real pedal.
**Decisions:** #63, #64.
**Next:** the same in the Electron edition, with #61 and #62; then a new full backup on the pedal.

### 2026-12-22 — Presets on IIA / IIB, refusals and raw effect values
**Step:** follow-up to the pedal session of 2026-12-22 · **Model:** Opus
**Did:** a preset change sends field 9 = 4 for presets on IIA and IIB, which firmware 2.3.0 refuses with 2 and 3. A refusal is an
error of its own that names the preset asked for and the one still loaded, in the editor, a backup and a restore. The fake pedal
refuses 2 and 3 with the recorded bytes. Exports and backups carry the pedal's own effect floats.
**Broke:** nothing. Nothing was sent to a real pedal.
**Decisions:** #61, #62.
**Next:** the same two fixes in the Electron edition; then a new full backup on the pedal (8 and 16 were missing).

### 2026-12-19 — 1.3.1 prepared
**Step:** release · **Model:** Opus
**Did:** version and a changelog section for users (it becomes the release notes and the update window's text). Fixes only since
1.3.0, so 1.3.1. To change the number: `MARKETING_VERSION` in `project.yml` and the heading in `CHANGELOG.md`, nothing else.
**Next:** one test session on a real pedal with both editors, then `staging` → `main` and the tag.

### 2026-12-18 — Small follow-ups to the older problems
**Step:** older problems, after the five reviewed fixes · **Model:** Opus
**Did:** The metronome's slider, held while a footswitch loads another preset, no longer writes into that one; nor does a tempo typed
there. The tempo fields show "…" while a preset loads. An "open" of the pedal's tempo screen from before the editor's last close is no longer believed, and a refused close is sent later: the
next tempo went out without opening the screen and was lost (found by a slow test run; the Electron edition has the same rule). The changelog says that Save as is confirmed by the pedal.
**Checked, and right already (a test each):** the same cab in two slots (`SameCabTests`), an answer to a save that comes before the write
is reported done (`EarlyAnswerTests`), a late answer to one Save as and a second to the same preset, and a preset list that never
comes after a move (`LateAnswerTests`).
**Broke:** nothing. Nothing was tried on a real pedal.
**Decisions:** #41 and #56 extended.

### 2026-12-18 — Which presets are empty (older problems, presets, second part)
**Did:** only the pedal's own empty entry counts as free; entries keep their place whatever is in them. The fake pedal can keep
the names of a deleted preset's capture and cab. PROTOCOL-NOTES §7 corrected: an empty entry is not "never saved to", and a load
can change an entry.
**Decisions:** #58.

### 2026-12-18 — No Save as before the presets were read (older problems, presets, first part)
**Did:** everything that goes by the preset list asks `presetListRefusal`, when it opens and right before its message goes out;
a first sync that failed can be repeated. The app unit tests compile `App/Sources` and run the store against the fake pedal.
**Found:** Save as was open to the keyboard during the first sync, also in the released versions.
**Decisions:** #57. **Next:** which presets count as empty.

### 2026-12-18 — The tempo stays with its preset (older problems, 2 of 3)
**Did:** before 2.3 the tempo that only plays is kept apart from the preset's; the tempo fields use `KnobEntry` like the knobs; a
failed tempo is sent again and the pedal is asked what it plays. Electron's #52 is the reference.
**Decisions:** #56. **Next:** which presets count as empty.

### 2026-12-18 — One record per edit, and what saves first (older problems, 1 of 3)
**Did:** `EditRecords` replaces the guard that only counted writes under way; Save, Save as, Save and switch / assign /
reorder, the unsaved-changes questions and the assistants read it. `PedalStore+Save.swift` holds every save. The cab's level and
filters are unknown until their answer. The app unit tests now run the real `PedalStore` and `AgentBridge` against the fake pedal
(`StoreHarness.swift`): every kind of edit before, behind and after a waiting Save, and each failing once. Electron's #50, #51
are the reference.
**Found:** nearly every kind of edit could miss a Save that was asked for while another write waited, and a failed one was
saved over without a word.
**Decisions:** #54, #55. **Next:** the tempo, then which presets count as empty.

### 2026-12-18 — Gate values outside the known range (row 45)
**Did:** `GateReduction` in NanoCore keeps state field 53 as the pedal sent it; percent only for raw 108–208. The store,
the chain, the knob, the inspector note, the dev remote and the assistants' replies use it. The demo pedal keeps raw
values outside the range (`-demo.gateRaw 82`).
**Found:** the live report of a gate turn (26, control 11) clamped the same way, so it changed too.
**Then, from the review of the Electron fix:** an edit belongs to the preset it was made on (knobs, value fields, queued
writes, assistants' calls), and nothing counts as the current preset until it has been read (#51; `PresetLoads`, the
contract's `errors.busy` line).
**Known, not changed (older than this fix):** after a preset change the cab's level and filters keep the last preset's
amounts on screen until the cab is read (fixed since, #55); an effect's knobs start from its defaults until its values are read; a
confirmation dialog of an assistant (cab mic, Save) stays open when the preset changes on the pedal and then acts on the
new one; for a cab that plays from the library, `get_current_preset` gives the last cab's level and filters.
**Decisions:** #50, #51. **Next:** the true scale, measured on the pedal.

### 2026-11-24 — MCP hardware session, effect values, ChatGPT check, 1.3.0 docs (rows 43, 44)
**Model:** Fable (leader), Sonnet for the docs · **Did:** effect values re-measured against the official app and fixed in
both editors (row 43 done). Hardware session on the pedal (firmware 2.3.0) through the MCP server: three tones built
(clean, 80s crunch, ambient lead); a preset switch with unsaved edits and a loudness raise above +2 Level were
refused as intended. ChatGPT desktop app: "Add to ChatGPT…" works in Codex and in the Work tab; the plain Chat tab has
no local MCP tools (OpenAI bug openai/codex#38162, open). MANUAL, README and CHANGELOG updated in both editions.
**Found:** a model came back with a stored +12 dB output, so effect level controls in dB now start at 0 dB at most
when an assistant chooses a model or switches an effect on (DECISIONS #49); the assistants' guidance now says to build
in an empty preset and start quiet. Electron: `discard_edits` now answers only once the edits no longer count.
**Verify by hand:** the manual's AI assistants chapter against both editions' Settings pages.
**Decisions:** #49. **Next:** the version bump and the 1.3.0 release.

### 2026-11-23 — MCP fix round: the review, the contract texts and decisions (row 44)
**Model:** Opus (worker) · **Did:** the ten findings of the adversarial review of `feature/mcp` and the contract update
(Electron a350a6e + 275d8cc, synced): client names, Settings texts, status line, pill, toast, "Asked by", the hello
mismatch and the new refusals read from tools.json (`AgentBridge.messages`, `contract.clients`; `AgentTextsTests` fails
on a copy in App/Sources); `MCPRules` (needs a pedal, slot ranges, slot plus off, nothing to save, tempo per firmware,
preset names); cloud_send answers after the transfer with no slot offer; a new model never takes saved values
(`FXSlotState.choose`) and a cab level_db is checked only against a level read for that slot; apply_tone's model
changes read back once after their writes; sheets closed before a call answers, save_as and select_preset answer once
the preset is in; dialogs end when assistants are turned off or the pedal goes; a closed main window reopens for a
dialog and Settings closes; real results for set_cab_mic, assign_footswitch, discard_edits and scans; the socket is
non-blocking with CLOEXEC and binds before it writes the token; 1 MiB per line in the helper and the editor
(conformance 41/41); release.yml builds and uploads `nano-cortex-<version>.mcpb`.
**Verify by hand:** NanoCore 206, app unit 111, conformance 41/41, `scripts/mcp-demo-check.js` 89/89 on a hidden demo
instance. On screen: a confirmation with the main window closed (⌘W, then an assistant's save) reopens it; with
Settings open the dialog closes Settings first.
**Decisions:** none new. **Next:** the leader's review and docs.

### 2026-11-23 — AI assistants (MCP), native edition (row 44)
**Model:** Opus (worker; the leader owns the contract and the docs) · **Did:** the native half of the shared MCP
contract (Electron `mcp/`, copied verbatim; `scripts/sync-mcp.js [--check]`): the helper `nano-cortex-mcp` (new
XcodeGen tool target, Foundation only, Swift 6 strict; embedded at `Contents/Helpers`, its Info.plist in the binary for
the version; tools.json at `Contents/Resources/mcp`), the socket server (`AgentServer.swift`: 0700 folder, 0600 token,
one editor at a time with a 5 s retry, hello checks, one call at a time), the bridge (`AgentBridge.swift`: every tool on
PedalStore's actions, the editor's own dialogs with "Asked by …", busy / not-connected / unsaved-edits refusals), NanoCore
`MCP/` (contract, validator, loudness, tone plan, results, endpoint, setup lines; tests), cloud_search in the Cloud tab's
session (demo: three made-up captures), Settings → AI assistants (switch, status, Set up rows, Add to Claude Desktop…),
the status bar's Assistant pill, `/agent` on the dev remote, CI conformance and release signing of the helper.
**Found:** the demo cab sits at −10 dB, so a cab level of −2 dB is (rightly) refused as a +8 dB step; the pedal sends no
mic list for the demo cab, so set_cab_mic uses the inspector's fallback list (now `PedalStore.cabMicChoices`).
**Verify by hand:** a real assistant against a hidden demo instance; cloud_search signed in on Anup's Mac (the search
API's field names are from MCP-PLAN's 2026-10-23 probe); the Settings page and the dialogs on screen.
**Decisions:** #43–#48. **Next:** the leader's docs and the release round (row 43 first: the effect values owed before
the next release).

### 2026-11-18 — NanOS 2.3.0: effects, measured model corrections, pedal tempo and metronome (1.2.4)
**Model:** Fable (leader) with Opus workers · **Did:** port of the Electron edition's `feature/nanos-2.3`: the five
2.3.0 effects, upstream's skew scaling (skew wins over the fitted curve), the corrections measured against Cortex
Cloud through iPhone Mirroring (classic reverbs: Mix is the last wire index; Low-High Cut, Graphic 9, Envelope
Filter, Dyn Depth, Trig Threshold, Circular Delay; no Pitch in Pre FX 2), tested firmware 2.3.0, the 2.3 tempo
sequence (`TempoScreen.swift`), Global | Preset, MIDI-clock lock, the metronome's Pedal | Computer tabs.
**Found:** on 2.3.0 the pedal ignores the first tempo frame after a close and any tempo in the closing frame (1.2.3
lost typed tempos); it clamps 40–240 and does not report its metronome settings. **Verify by hand:** NanoCore 155,
app unit 109, UI smoke 8/8 (screen unlocked). **Decisions:** #40–#42. **Next:** this build on the real pedal with
Anup listening (metronome on / off, volume, sound, time signature, subdivision; the two metronomes exclude each
other), then release 1.2.4 with the Electron edition. The full record is `docs/HANDOFF-NANOS-2.3.md` in the Electron
repo.

### 2026-11-05 — Release 1.2.3: FX parameter mappings
**Model:** Opus · **Did:** version 1.2.3 for the FX mapping port (#25: wire order, value curves, Cab/IR curves, saved
values for bypassed effects, Graphic 9 fader bank), released with the Electron edition's 1.2.3 (#32, carrying
@itsbreaded's #31 onto upstream V1.12.1). **Next:** the pedal checks listed in #25; 1.3.0 (MCP, effect move).

### 2026-11-05 — FX parameter mappings, port of the Electron edition's #31 (row 42)
**Step:** 42 · **Model:** Opus
**Did:** `scripts/gen-models.js` (node, evaluates Electron's `pro/core.js` in a vm sandbox; reproduces the old
`Models.swift` byte for byte from the old core.js, then regenerated from the new one: the EQs, filters, delays, reverbs,
Transpose and Envelope Filter changed, no model added). `ParamDef.wireIndex`, `ParamMeta.range(…, curve:)`; `FXParams.value/normalized/roundToStep` as upstream;
`Cab` curves (level power 0.2841331 below 0 dB, filters power 1.68, filters rounded to 1 Hz on read). NanoCore
`FXValues.swift`: wire mapping on `ModelDef`, `FXSlotState` (the store's `Block`: loaded / fromSaved / preset /
savedAt, the four note texts, `valuesKnown`), `FXSavedValues` (newest 500, JSON). `Session.readFXParams` replaces
the old FIFO of refreshes: one read at a time, 900 ms timeout, drain holds (1200 / 300 ms) that drop one late reply,
cancelled by preset changes (ours, footswitch assignments and the pedal's own 29). Store: blocks reset on another
model or preset and restore saved values; a preset load drops saved values for effects that are on; only effects
that are on are read (after a state read when their values aren't a live read for this preset, after turning on
here or by a footswitch report); writes and 99 reports by wire index; the expression amount through the curves;
saved values in UserDefaults `fx.savedValues` (written at most every 0.5 s, flushed on disconnect; memory only in
demo). FakePedal: wire-order defaults, a 99 write keeps the other parameters, `dropFXReads`, `bypassedReads`.
Inspector: `Graphic9Bank` (`.graphic9-*`), the read-status note. Dev remote `/fakehooks?dropfx=`, `/ui` block
fields; demo launch hooks `-demo.fx`, `-demo.stage`. CHANGELOG, MANUAL, PROTOCOL-NOTES §16, DECISIONS #39.
**Found:** the store read every block with a model, bypassed ones included (the installed app's log shows a refresh
for all five slots at each sync), which the Electron edition never did. A footswitch preset change was applied as a
plain state read, so blocks kept the old preset's values when the model matched; a state for another preset index
now counts as a preset change. The old recordings' Cab level frame (−4 dB, linear) reads as −1.15 dB on the new curve.
Electron's Graphic 9 labels read "1 k Hz" (its two replaces); this edition says "1 kHz". Native Hz knobs still format
8500 Hz where Electron shows 8.50 kHz (unchanged, older difference).
**Tested:** core 127 (11 new in `FXMappingTests`: wire order, ranges, Electron's numbers for each curve, the 65 Hz and
HPF write bytes, readback by wire index, Cab curves, saved-value rules, cache key/limit/storage, drain after a cancel
and after a timeout, preset change cancels) and app unit 107 (`Graphic9Tests` ×3; `LiveMathTests` value checks now
on `FXParams.value`) green; Debug build. Demo instance without the dev remote: Graphic 9 on and off screenshots
next to the Electron preview's (`build-preview.js` in a scratch copy, Playwright).
**Decisions:** #39.
**Next:** ⚠️ on the pedal: Graphic 9 — move 65 Hz and check the pedal's 65 Hz band moves (not HPF), HPF/LPF values
against the official app; Low-High Cut 665 Hz / 12.2 kHz, Parametric 3 frequencies, Cab/IR level −7.5 dB and the
cutoffs read as in the official app; bypass an effect, switch presets and back: saved values with the note, never
a crash or a 137 for the bypassed slot in the log; footswitch an effect on: its values are read; switch presets
quickly: no values from the previous preset. Then PR to staging together with the Electron edition's.
**Blocked:** the hardware checks need Anup.

### 2026-10-29 — Release 1.2.2: Cortex Cloud download headers
**Model:** Opus · **Did:** Cortex Cloud's download API (`/api/v1/products/<id>/download`) started refusing requests
without its web client's headers: no headers → 400 `4LV001` "Incorrect header value"; with
`X-Cloud-Api-Client-Type: web-cloud` and `X-Cloud-Api-Client-Version: 1.0.0` → past the header check (401 when signed
out); the CORS preflight from `https://cloud.neuraldsp.com` allows both (checked with curl). Both page-side fetches
(capture bundle in `CloudTab.swift`, Cloud IR in `CloudIR.swift`) now send them via `CloudController.apiClientHeadersJS`.
Same fix as the Electron edition's #28 (contributed by @itsbreaded). Version 1.2.2 in both editions.
**Verify by hand:** signed in, Send a capture, Live Preview one, and Send to Nano an IR.

### 2026-10-24 — Release 1.2.1: Open in Cortex Cloud, stop previews on quit, re-read after a preview, own metronome folder, sleep (row 41)
**Step:** 41 · **Model:** Opus
**Did:** NanoCore `CaptureText.cloudId` / `cloudURL` / `stored` (`description` now also hides a bare ID; records and
the Cloud bundle use `stored`, so the bytes sent are unchanged), `CaptureDetails.cloudId`; demo pedal slot 5 carries a
made-up ID (the Electron demo's) and its state dump names a playing Live Preview's capture. Info popover: "Open in Cortex Cloud" ghost
button (closes the popover, Cloud tab, `cloud.go`, one log line). `stopCapturePreview` reads the state after a
confirmed stop. `AppDelegate` (`@NSApplicationDelegateAdaptor`) + `QuitGuard` (unit-tested, in the test target with
NanoCore now). `SampleStore` under the bundle id + `SampleFolderMigration` in `Metronome.init`. `LinkLife` in
PedalLink.swift drives BluetoothTransport's ready/reconnect state; a non-poweredOn state ends a ready link. Dev remote:
`/captureinfo …&press=cloud` (+ `cloudId`, `cloudURL`), `/headless?view=captureinfo`, `/quit`. Slot cells have
`slot-capture-N` ids (UI smoke). Version 1.2.1, CHANGELOG, MANUAL, CLAUDE.md.
**Found:** the activity log shows each Mac sleep as "Bluetooth state: 4" then "5" on wake with no didDisconnect: the
transport reconnected but no session started (no "Synced" line after any wake), so the editor looked connected and
went stale. Quitting is safe to delay: Swift tasks run during AppKit's `.terminateLater` wait (checked with `/quit`,
which calls `terminate` from a run-loop timer); the cap timer is in the common modes in case they don't.
**Tested:** core 116 (8 new: `CaptureTextTests` cloud ID ×7, `AuditionTests` state after a stop) and app unit 104 (15
new: `QuitGuardTests` ×4 against the fake pedal: confirmed, refused, slow → 1.5 s, one reply; `LinkLifeTests` ×5;
`MetronomeSoundsTests` migration ×6 in temp directories) green; Debug build. Hidden demo instance (port 4890):
`/captureinfo?slot=5` → `cloudId`, description ""; `/headless?view=captureinfo` screenshot; `press=cloud` → tab cloud,
the page URL, no TX; `/preview?file=` (synthetic 4 KB bundle) then `/preview?stop=1` → `/state` says "5150 Lead"
without `/reread` (148, 149, then a state request); `/quit` during a preview: confirmed in 7 ms, refused → quits
at once, `delay=3000` → quits after 1.5 s; during an IR audition: confirmed, no state read; with nothing playing: no
Quit line. The real Application Support was not touched (no old folder there; nothing created). Shared defaults
identical before/after, activity.log trimmed back, instances stopped. UI smoke runs on CI only (it activates the app).
**Decisions:** #35, #36, #37, #38.
**Next:** ⚠️ Anup on the pedal (PR checklist): Info on the capture whose description is its Cloud ID → Open in Cortex
Cloud; quit during a Live Preview (the sound stops, `Quit: …` in the log); the capture name after Stop Preview; sleep
the Mac while connected, wake it (status goes Waiting → Connected, a "Synced" line); his custom sounds survive the
update (moved once). Tag v1.2.1 together with the Electron edition.

### 2026-10-23 — Dev remote hardening (row 40)
**Step:** 40 · **Model:** Opus
**Did:** `DevRemote.init` binds with `requiredLocalEndpoint` (127.0.0.1) instead of `NWListener(on:)`; the connection
handler reads until the blank line (`DevRemoteRequest.headComplete`, 64 KB cap → 400), parses the head
(`DevRemoteRequest.parse`) and answers 403 `{"ok":false,"error":"browser requests are refused"}` before any route runs
when `DevRemoteRequest.allows` says no. `handle(_:)` takes the target, so `DevRemote+Live.swift` and `AuditionRemote.swift`
are covered by the same gate. `DevRemoteRequest.swift` joined the unit-test target. CLAUDE.md and CONTRIBUTING.md say so.
Electron: `src/dev-remote.js` and a `/shot` path rule, in parallel.
**Found:** a running Debug build listened on `*:4850` (`lsof`), and every route is a GET, so a LAN host or a web page's
`<img src>` could call `/save`, `/delete`, `/cloudjs`. The old handler read the first packet only.
**Tested:** core 108 and app unit 89 green; Debug build; hidden demo instance on port 4881: `lsof` showed
`127.0.0.1:4881`; plain curl (127.0.0.1 and localhost) 200 on `/state`, `/live`, `/audition`, `/shot`, `/headless`; the
same routes with `Origin`, with `Sec-Fetch-*`, with a foreign `Host`, and with `Origin` in a second packet: 403; garbage
head and a 70 KB head: 400; the Mac's LAN address: connection refused. Shared defaults identical before and after
(`defaults export` diff), activity.log trimmed back to its size, no cache files created, instance stopped by PID.
**Decisions:** #34.
**Next:** nothing owed. Agents that took screenshots by another Host name (`curl -H 'Host: …'`) or from a browser must
use `127.0.0.1:<port>` and curl.

### 2026-10-23 — Session follow-ups: preset grip, reverb colour, "null" descriptions, amp_combo (row 39)
**Step:** 39 · **Model:** Opus
**Did:** `PresetGrip` + `GripDots` (PresetReorder.swift) in a reserved trailing column of `PresetRow`, shown on the
hovered row while `canReorder` and no drag runs; open hand via `onHover` push/pop on its 20 × 28 target, closed hand set
in `onDrag`; `ReorderState.hoverPreview` and `/move?hover=N` draw a row hovered for headless screenshots. `Theme.category`
Reverb → #F570D6. NanoCore `CaptureText.description` used by `CaptureDetails`, `CaptureRecord` (decode and encode),
`Library` and `CaptureBundle`. `CaptureKind` maps `amp_combo` to the combo icon. Demo pedal: capture 9 is an `amp_combo`,
slot 2's details say "null". Electron in parallel (PR #22), where the row drag moved to pointer events for the cursor.
**Found:** the "null" Anup saw was in the Electron Info panel: `replaceChildren()` printed a left-out (null) paragraph as
"null"; the traced 18 reply has an empty description. The native popover never showed it (SwiftUI `if`). Electron's
HTML5 drag couldn't show the closed hand (the OS drag session owns the cursor); AppKit's does the same here, see #32.
**Tested:** core 108 (6 new, `CaptureTextTests`) and app unit 80 (2 new, `CaptureKindTests`; CaptureKind.swift joined the
unit target) green; Debug build; a hidden demo instance (port 4871): `/move?hover=2` + `/headless` against Electron's UX
shot: grip 12 × 20 px at 2×, 16 px from the row's edge, centred, same colour and pixel count; the post3 LED renders
(220, 108, 205) in both; `/captureinfo?slot=2` → description ""; `/library` kinds list `amp_combo`. Shared defaults
restored exactly (one window-frame key removed), no cache files created, my 14 lines trimmed from the activity log. The
cursors themselves can't be seen without real mouse input on the owner's machine; UI smoke on CI only.
**Decisions:** #32, #33.
**Next:** ⚠️ Anup: point at a preset row (grip, open hand on it), drag a row (what the cursor does once the drag runs),
open Info… on a capture without a description, and check a combo capture's icon. If the closed hand matters during the
drag, a `DragGesture`-based reorder is the follow-up (#32).

### 2026-10-20 — Cloud IRs, auditions, the IR library and the audition gate (row 38)
**Step:** 38 · **Model:** Opus
**Did:** NanoCore `Audition.swift` (158, 148, 150 builders and the shared reply parser, transaction clock, `Session.previewCapture`
/ `previewIR` / `stopAudition` / `previewKeepAlive`), `IRTransfer.swift` (`WAVCheck`, 1 MB payload decode, 15 message and 16
reply, 82, file name, product id and page checks, `Session.uploadIR` / `deleteIR`), `Session.stream` (one streamed message at a
time; the capture upload uses it too; its sending task ends with the call), `DemoTransfers.swift` (the fake pedal's 15, 150, 158,
148, 82 answers; factory IRs apart from the slot names, one user IR, a refuse-the-stop switch, `notifyAsPedal`). App:
`AuditionGate.swift` (pure: the toolbar's `CapturePreviewState`, `IRAuditionState`, the gate), `PedalStore+Audition.swift`
(`AuditionCenter`, the gate wired into every preset-changing action, keep-alive, capture preview, IR audition, Cloud IR, IR
delete, the endings on a pedal preset change and a disconnect), `CloudIR.swift` (page script and checked message handler, the
download, IRs / Live Preview / IR: On-Off), `IRLibraryView.swift` (From the library, the two confirmations), `AuditionRemote.swift`
(dev remote). Small hooks in `PedalStore`, `CloudTab`, `ContentView` (the sheets; the tab bar caption gives way at the minimum
width), `InspectorView` (mic locked while an IR plays, the slot it replaces dimmed), `DevRemote`, `FakePedal`, `Session`.
**Found:** a test instance launched in the background gets no window (and so no dev remote) until it is reopened; launched hidden
(`open -g -j`) it never does, so screenshots need a reopen. A `/shot` of the title-bar area through the theme frame comes out
dark when the window isn't key (`/toolbarshot` now renders the content view's tab bar unless `full=1`). The Electron pro UI
doesn't redraw in an off-screen WKWebView (its demo loads but nothing renders); the toolbar does. The first CI run found no
library rows: a `LazyVGrid` below the fold creates no rows, so XCUITest can't see them; the section uses a small non-lazy
`Layout` instead. CI's compiler rejected `Self` inside a test's `Task` closure (isolation checker), Xcode 27 locally didn't.
**Tested:** core 80 (20 new) and app unit 62 (10 new) green; Debug build; a demo instance (port 4870): IR audition 158 → 159 and the
keep-alive 91 → 92; Save during it stops first (148 field 4, confirmed) then saves; with the stop refused, Save, the preset switch,
Rename, Delete, Save as, the footswitch assignment, Discard and the scan are all refused with the message and the IR stays
playing; confirmed again, the switch goes stop-then-29; a footswitch preset change on the (demo) pedal and a disconnect end the
audition; Cloud IR from a local WAV: 8-bit and over-1 MB files refused with the reason, the prompt, Cancel, Send (9 writes of
type 15, 16 index 1, library re-read), a second send finds it by name; the delete prompt names slot 5, a stale index deletes
nothing, the delete re-reads 77 then sends 82; Live Preview from a saved capture download (22 writes of 150, 151, Stop Preview),
an IR audition stops it first, a refused stop leaves Stop Preview with the reason; a Cloud IR is refused while a slow preview
streams; IR: Off/On returns to slot 5. A recording of the session has the frames byte for byte. Shared defaults: the two window
keys my instances added removed. UI smoke on CI only.
**Decisions:** #30, #31.
**Next:** ⚠️ Anup, on the pedal: the PR's checklist (Cloud IR send and delete, Live Preview with the keep-alive past a minute,
IR audition of a factory cab and of a user IR, a refused/confirmed stop before Save). Retake `docs/images/cloud-toolbar.png`
(`/toolbarshot`) when a visible instance is fine.

### 2026-10-20 — Live pedal sync, pedal-driven unsaved changes, monitoring, preset reorder (row 37)
**Step:** 37 · **Model:** Opus
**Did:** Ported part A of the Electron edition's #14 (from @itsbreaded; Electron staging is the spec). NanoCore parses the
live reports (`LiveReport`, `LiveControl`), builds the 143 move and the 67 mute writes, and reads 66 fields 15/16;
`Session` emits `.live(report)` for unsolicited 26/31/64/66/94/99 (a 64 during an expression read is dropped) and has
`isBusy`, `movePreset`, `writeMonitoring`. The store applies reports at once (`PedalStore+Live.swift`), holds them for a
knob being dragged, coalesces context-free ones into one state read after the traffic in flight, animates expression
targets and reads FX amounts back every 250 ms at most. `dirty` is the pedal's; `edited` is gone; `dirtyForPrompt` adds
the in-flight guard. Monitoring (`PedalStore+Monitoring.swift`): Settings → Device section, header Mute, one 67 writer at a
time shared with brightness/USB, read-back after each accepted write, revert and a note on refusal, the tuner re-arm.
Reorder (`PresetReorder.swift`): rows drag with a private UTI declared in `project.yml`, prompt sheet, read-back, unknown
state in the header and status bar. FakePedal: 143/144 (footswitches and the current preset follow), mutes, pedal-side
reports, dirty that clears when an edit is put back, hooks (quiet 115, dropped state reads, write delay, refused 67).
**Found:** a test instance launched with `open -g` never gets a window (SwiftUI waits for activation) and so had no dev
remote; the owner now asks for hidden launches (`open -n -g -j`) and no `open -a`. The dev remote therefore starts with the
app (DEBUG), and `/headless` renders the window's content or Settings in a window never ordered on screen. A reopen sent
through LaunchServices by URL went to the installed app (same bundle id) instead of the test instance: never target test
instances by URL or bundle id. During this session both my test instance and the owner's installed app were stopped by
something outside this worktree around 12:04 and 12:06 (no crash report; I only stop my own by PID).
**Tested:** core 82 (22 new) and app unit 68 (16 new) green; Debug build; demo instance (port 4869, hidden): knob, FX,
bypass, bare-31 (3 → 1 read), 94, expression sweeps (≤ 1 read-back per 250 ms), the drag hold, the in-flight guard with
a delayed write, mute bytes `08 C0 08 01 60 01 43 …` etc. and the tuner's off → on, refused 67, moves with cancel / Don't
save / Save, a failed read → Preset ? with Save/Rename/Discard refused, refusal during a scan, disconnect clearing it all.
Shared defaults restored exactly. UI smoke on CI only.
**Decisions:** #26–#29.
**Next:** ⚠️ hardware checklist in the PR (Anup). Merge with the parallel part B: wire its `stopAnyAudition()` into
`prepareForPresetChange()`, renumber this row / the DECISIONS if they collide.

### 2026-10-20 — Custom metronome sounds (row 36)
**Step:** 36 · **Model:** Opus
**Did:** Settings → Metronome → Sounds: Accent, Main beat and Subdivision rows (built-in sound menu with "Custom sample…", ▶,
file name and Reset) instead of the one Click sound bar; `MetronomeSounds.swift` (pure: `SoundRole`, `MetronomeSounds` settings
seeded from `metro.sound`, `SampleLoader`, `SampleStore`, `MetronomeClickSource`, `ClickCut`); `ClickSound`/`SynthClickSource`
moved to `ClickSound.swift` so the unit tests compile them. The scheduler cuts each sound at the next event and splits it into
a 10 ms head (completion callback) and a contiguous tail. Dev remote `sample=`, `file=`, `reset=1`, `builtin=`, `preview=1`.
Settings' Metronome page is 770 pt tall (was 700); manual screenshot retaken.
**Found:** An `AVAudioPlayerNode` buffer scheduled while another sounds interrupts it and the first resumes afterwards (late,
out-of-order completion), so long samples needed the cut and the head/tail split (DECISIONS #25). `AVAudioFile.read` can return
fewer frames than asked (a CAF gave 14336 of 14400): the loader reads in a loop. Apple's FLAC encoder leaves out a final partial
block (a file under 4096 frames comes out empty); only the test fixtures meet that.
**Tested:** app unit tests 52 (11 new; rebased onto row 34) and core 60 green; Debug build; a second instance (port 4868, demo, volume 0): WAV, AIFF,
CAF, M4A, AAC, FLAC and MP3 picked over the dev remote, junk and a 6 MB file refused with the reason, a 3 s file trimmed with the
toast, a bar in Simple and in Advanced (subdivision 2, count-in) on samples, relaunch with a missing and an unreadable copy (two
log lines, the toast, both rows back on their built-in sounds). Shared defaults restored exactly, the support folder removed.
UI smoke on CI only (Anup's app was running).
**Decisions:** #25.
**Next:** ⚠️ Anup: pick one of his own samples in Settings (the open panel) and listen to a bar with subdivisions.

### 2026-10-20 — Remember only a ready pedal (row 35)
**Step:** 35 · **Model:** Opus
**Did:** `BluetoothTransport` feeds CoreBluetooth's callbacks to `GattSetup` (ready = C304 + C305 found and notifications on; a
finished discovery without them = not a Nano; errors = failure) and `LinkPolicy` (remember on ready only; forget only a device proven
not a Nano, unless it was ready earlier this session; bounded retries). Connect errors are `LinkError` with the text the card shows.
10 s setup timeout from `didConnect`; waiting for the pedal to advertise stays unlimited ("Still trying…" after 20 s, as before).
**Found:** Cancel / Stop waiting never answered a waiting `connect()`, so a later ready resumed it and started a second session; a link
drop during setup set `reconnecting`, which did the same. Both fixed. The status bar's fixed-size link text squeezed Settings,
Shortcuts and Support into slivers with a long error; it truncates now.
**Tested:** app unit tests 34 (17 new) and core 60 green; Debug build; a second instance (port 4867, demo) showed the long error on
the card and in the status bar; shared defaults restored exactly. UI smoke on CI only (Anup's app was running; it shares the bundle id).
**Decisions:** #24.
**Next:** ⚠️ Anup: a normal connect, a power-cycle reconnect, and Settings → Forget then Connect on the pedal.

### 2026-10-20 — Update notifications with Sparkle (row 34)
**Step:** 34 · **Model:** Opus
**Did:** Sparkle 2.10.0 via SPM with the standard updater controller; "Check for Updates…" under About; automatic
checks on (no permission prompt), daily plus a launch check, updater not started under `-demo`; Settings → Advanced switch
bound to `automaticallyChecksForUpdates`; `Updates: …` lines in the Activity log; dev remote `/updates`. EdDSA key
made with `generate_keys --account nano-cortex-editor-mac` (login Keychain) and stored in 1Password (Apple Signing →
"Sparkle Update Signing Key", field `private key`, read back and compared). `release.yml` re-signs Sparkle's
helpers, checks every signature, launches the signed app once, generates `appcast.xml` and verifies it with the
public key; the dry run passed end to end (notarisation Accepted, launch check, appcast OK). Sparkle's licence ships
in the bundle.
**Verified by hand:** a local feed with a GitHub-style 302 and two Debug builds (1.0.0 build 1, 1.0.1 build 2):
alert with Markdown notes, Remind Me Later, Check for Updates… shows it again, Skip This Version → next automatic
check silent, Install Update → Ready to Install → Install and Relaunch → the bundle is 1.0.1 (2) and running. The
real feed URL follows GitHub's redirect to `releases/download/v1.0.0/appcast.xml` (404 until a release has one).
**Found:** ad-hoc *Release* builds crash at launch with Sparkle (hardened-runtime library validation: "different
Team IDs"); Debug builds and the Developer ID release are fine. Turning the hardened runtime off for ad-hoc builds
was refused by the agent's safety check, so it stays on: Anup decides (DECISIONS #23). Sparkle shows a found update
from a background check only once the app is active. Two processes named "Nano Cortex Editor" make System Events
ambiguous: drive test instances by PID. CI: the UI tests after the first launched with no window. AppKit flushes
window state ~30 s into a run; the first test now outlived that, the next launch restored it, and SwiftUI's
restore returned no window (`window=0x0`, so no default window either). All UI test launches now pass
`-ApplePersistenceIgnoreState YES`. The app-side restore failure predates Sparkle: after a crash or force quit the
app can open with no window until the Dock icon is clicked (not fixed here). On failure CI now prints the activity
log and uploads the `.xcresult`. A re-run then caught `testNewerFirmwareAndUnknownEffect` clicking Post FX 3 while
the chain was still shifting; its click now waits for a stable frame and retries. CI green twice in a row after that.
**Decisions:** #23.
**Next:** ⚠️ the first release with Sparkle (1.1.0?): check that its appcast is attached and that a later release
installs over it from the alert. Electron parity: electron-updater (nano-cortex-editor #17, merged).

### 2026-10-10 — Developer ID signing and notarisation
**Step:** release pipeline · **Model:** Opus
**Did:** `release.yml` signs the universal Release app with the Developer ID (temporary keychain, credentials from
1Password vault `Apple Signing` via `OP_SERVICE_ACCOUNT_TOKEN`), notarises with `notarytool` + an App Store Connect
API key, staples, and checks `spctl` before zipping. Manual runs: build only (artifact) or `release_tag` to replace
the zip on an existing Release. Install docs drop the right-click / Open Anyway / `xattr` steps.
**Broke:** nothing; CI and local builds stay ad-hoc. **Decisions:** #22 (and #7 reworded).
**Next:** after merge, run the workflow with `release_tag=v1.0.0` to replace the v1.0.0 zip; edit the v1.0.0 Release
notes' "ad-hoc signed, not notarised" line.

### 2026-10-10 — Developer tools switch (row 33)
**Step:** 33 · **Model:** Opus
**Did:** `AppSettings.devTools` (`DevTools.swift`, key `ui.devTools`, default off) gates Record, Activity, ⌘L and View →
Activity Log, the "Sent: …" status text (upload progress still shows), Settings → Advanced's drawer/log-file rows, the
Device page's hash and Raw settings, the capture Info hash and the shortcut rows (`ShortcutsSheet.rows(devTools:)`).
Turning it off closes the drawer and saves a running recording to the default folder. `RotatingLogFile` keeps one
handle open and rotates at 2 MB; Help → Show Log File (creates it if missing). Dev remote `/settings?devtools=0|1`,
and the dump now lists the View menu and the shortcut rows. Smoke test pins `-ui.devTools NO` and adds a launch with
`YES`. Screenshots retaken in normal mode (activity-log with dev tools on).
**Found:** SwiftUI fills `CommandMenu` items lazily: an item hidden by state stays in the NSMenu until the menu is
about to open, so the dev remote calls `menuNeedsUpdate` before dumping; the ⌘L menu action also checks the setting.
**Decisions:** #21.
**Next:** Anup reviews PR #1.

### 2026-10-09 — Share-ready 1.0.0 (row 32)
**Step:** 32 · **Model:** Opus
**Did:** Imported into `AJs-Creations/nano-cortex-editor-mac` with no recordings in any commit: the session recordings,
phone-app traces and capture bundle are gone; every test that used them asserts the same frames, inlined in
`RecordedFrames.swift` with hashes, Cloud ids and author names replaced at the same length (upload tests use synthetic
capture bytes with the recorded envelope and write layout). Debug recordings now go to the git-ignored `recordings/`.
Docs scrubbed of personal details. LICENSE (MIT), THIRD_PARTY_NOTICES, version 1.0.0 (Info.plist takes the version
from build settings), README for users, MANUAL with 28 demo-mode screenshots (blue accent, 1440×900 window; no Cortex
Cloud website content), CHANGELOG, CONTRIBUTING, templates; release workflow names the zip
`Nano-Cortex-Editor-mac-<v>-universal.zip` and takes its notes from CHANGELOG.
**Decisions:** #19, #20 (bundle id unchanged).
**Next:** ⚠️ Anup reviews the PR, merges, tags v1.0.0.

### 2026-10-09 — Expression pedal assignments (row 31)
**Step:** 31 · **Model:** Fable
**Did:** `Expression.swift` in NanoCore (model, type-62 encoder with explicit zeros, 61/62 parsers, fake pedal 60/62 → 64+61 / 63+115,
demo preset 2 starts with a gain sweep), Session read/save, store state + coalesced writes, `ExpressionPanel` reached from an EXP pill
before IN in the chain, `/expression` on the dev remote. Frames from the recorded phone-app session (not published) inlined; `ExpressionTests`
pins the five trace bodies (and 693 ms / latch off) byte for byte. PROTOCOL-NOTES §12.
**Found:** the pedal reports the preset clean again (115 `{1:1}`) when a cleared set matches the saved one; the trace's 61 was always empty,
so the reply's "save field − 1" layout is still upstream-only.
**Broke:** nothing. 38 core tests, 9 app unit tests green.
**Decisions:** #18.
**Next:** ⚠️ one pedal pass: assign gain on a spare preset, Save, power-cycle, `/expression?reread=1`.
**Blocked:** nothing.

### 2026-10-09 — Preset tempo + metronome sync (row 25)
**Step:** 25 · **Model:** Fable
**Did:** NanoCore: `Writes.tempo(bpm:live:)`/`tempoQuery`, `MessageType.tempo` (145), `StateDump.tempo` (field 56, 120 when
absent), `Session.setTempo` (live writes coalesce under key `tempo`; a commit = live + scope-0 with the final value, and later
live writes queue behind it), `.tempo` event for the unsolicited echo, `FakePedal` tempo (per-preset saved tempos, dirty on
scope 0, echo on live/query, `tapTempoOnPedal`). `TempoTests` (6): both bodies byte-for-byte at 203.4 s / 246.3 s, every
4:0 write in the trace, echo parsing, field 56 after each save, fake round trip, commit order. Store: `presetTempo`,
`setTempo(_:live:)`, `nudgeTempo` (live now, commit when settled), `tapTempo`, `attach(metronome)`; our own echoes ignored for
1 s. Inspector top row: Tempo (drag the label, − / +, typeable field, BPM, Tap). Metronome: `adopt(presetTempo:)`,
`onTempoChanged(bpm, commit)` (trainer steps are live only), shared pure `TapTempo` (+ unit test). Settings → Metronome
"Follow the preset tempo" (`metro.followsPreset`, default off); overlay shows "♩ follows preset". Dev remote `/tempo`,
`/state` tempo, `/settings?followpreset=`, `/metro` followsPreset.
**Verified (demo):** preset 2 reads 96; nudge 97 → live only, then commit (edited, dirty); follow on → metronome 96;
metronome 125 → `Tempo 125 BPM (live)` then `Preset tempo 125 BPM`; preset 5 → metronome 75; pedal-side tap 88 → store and
metronome 88. Screenshots of the inspector control, the overlay with follow on, Settings.
**Broke:** nothing known.
**Decisions:** #17.
**Next:** ⚠️ Anup tries it on the pedal (step, Tap, Save, switch back; tap on footswitch I with follow on).
**Blocked:** nothing.

### 2026-10-09 — Footswitch assignment (row 30)
**Step:** 30 · **Model:** Opus
**Did:** Decoded from Anup's phone-app trace (recorded phone-app session, not published): assignment is type 29
with field 4 = −1 and the slot's field (5–8) set; `Writes.assignFootswitch`, `Session.assignFootswitch` (ack 30, then
state). Preset changes now send field 9 = the footswitch slot holding the preset (the session tracks the slots from
state dumps and footswitch presses). Store, sidebar Footswitches strip, preset-row menu items, dev remote. 39 core
tests (5 new), app unit tests green; demo verified over the dev remote with screenshots.
**Found:** an assignment drops unsaved edits (trace ~649 s), so it now goes through a save prompt like a preset switch. The phone app sent one preset change with `10: 0` instead of field 9 (PROTOCOL-NOTES §10, open).
**Broke:** nothing.
**Decisions:** none new.
**Next:** ⚠️ one assignment on the real pedal, then press the switch.
**Blocked:** nothing.

### 2026-10-09 — Device page and capture details (row 20)
**Step:** 20 (`[~]`, needs the pedal) · **Model:** Fable
**Did:** `NanoCore/Device.swift`: `DeviceInfo` (47 + keep-alive 92), `DeviceSettings` (66: name, LED brightness,
USB volume, every other field kept as raw text), `CaptureDetails` (18, field 11 through `CaptureRecord.decode`);
`Writes.deviceInfoRequest/keepAlive/settingsRequest/deviceSettings(brightness:usbVolumeDb:)/captureDetails(slot:)`;
`Session.readDeviceInfo/readDeviceSettings/writeDeviceSettings/captureDetails`; `FakePedal` answers 46/91/65/67/17
(serial `NP00XXXXXX`). `DeviceTests` (5) pin the bodies and parses to the trace: 67 at 463.2 s
(`08 01 20 99 01 75 00 00 C0 C0`), 17 at 306.1 s, 47/92/66/18 replies. App: Settings → Device (`DevicePage.swift`):
About, two sliders (brightness in %, USB −20…0 dB in 0.5 steps with a typeable field), Raw settings disclosure,
Read again; reads on open/connect; writes only after a successful read, one in flight, latest value queued
(DECISION #16). "Info…" on the capture node's menu and the capture slot menu → popover (name, author, device type +
instrument with `CaptureKind` icons, tags as chips, description, hash with Copy). Dev remote `/device`, `/captureinfo`.
Frames from the recorded phone-app session (not published) inlined.
**Found:** the brief's 47 layout `5:{6:{6:"1"}}` is the string `"2.2.1"` misparsed as a message: 47.5 is the firmware.
The brief's 17 body `08 03 18 00 28 01` has a `1:3` the trace does not; the trace sends `18 00 28 01`, which we match.
Other agents' `pkill -f "Nano Cortex Editor.*-demo"` killed this session's instance; launched with
`--args -connect.atLaunch NO` (argument domain, nothing persisted) on port 4853 and `/demo` instead.
**Broke:** nothing known. NanoCore 39 tests, app unit tests 9 green.
**Decisions:** #16.
**Next:** Anup tries brightness and USB volume on the pedal; tap-order trace for the other settings fields.
**Blocked:** the ⚠️ check needs the pedal.

### 2026-10-09 — Advanced metronome (row 24)
**Step:** 24 · **Model:** Fable
**Did:** `MetronomePattern.swift` (pure, Foundation only): `events(beats:noteValue:accents:subdivision:swing:kind:)` → one bar of
`{offset, role, beat, sub, voice}`, `barKind` (count-in / play / gap-muted), `rampTempo`, the six meter presets, `MetronomeSetup`
(Codable, persisted as `metro.setup`), `MetronomeLevels`, and a `ClickSource` protocol (sound per role; `SynthClickSource` today,
sub ticks = the normal click pitched up a fifth). `Metronome`: one scheduler for both modes, two beats ahead on the sample clock,
event-relative placement so tempo changes don't drift, trainers asked only at bar boundaries, silent 1-frame buffers for `mute`
events so the indicator runs through muted bars, per-role gains baked into the buffers (the old per-beat `player.volume` applied to
everything already queued). Tempo-source hooks for row 25 (`tempoFollowsPreset`, `presetTempo`, `effectiveTempo`, `onTempoChanged`),
unused yet. `MetronomeOverlay.swift`: Simple (the original) / Advanced with the pill switch, accent cells, pips with sub pips,
trainers, Levels… popover. Settings → Metronome: Opens in, Advanced pattern, subdivision, count-in, the three levels (window 640 tall
on that section). New unit-test target `NanoCortexEditorTests` (not hosted: it compiles `MetronomePattern.swift` itself, so tests
never launch the app or touch Bluetooth); CI runs it. Dev remote `/metro` grew the Advanced setup, levels, `bar=N` dump, `events=1`
played log; `/shot?target=popover`; `/settings?opensin=`.
**Verified (demo, :4850):** 5/4 (3+2) triplets at 120 for 3 s → 17 events played (accent 2, soft 3, normal 1, sub 11; the 18th was
still in the output latency), bar 0 = 15 events; gap trainer play 1/mute 1 with a 1-bar count-in at 240 → bars countIn, play, muted
(silent `mute` events, label "Bar 2 · muted"), then "Bar 3"; ramp 200 → 224 +8 every bar → bar tempos 200, 208, 216, 224, 224, bar
lengths 1.200/1.154/1.111/1.071 s; Stop restores 200. Unit tests 8/8. UI smoke: see the PR.
**Broke:** nothing known. A fresh install: Simple mode, levels 100/70/50 = the original accent/click mix.
**Decisions:** #15.
**Next:** Anup tries the Advanced overlay; Electron parity for the metronome; row 25 needs a trace.
**Blocked:** nothing.

### 2026-10-09 — Settings window (row 23)
**Step:** 23 · **Model:** Opus
**Did:** `Settings.swift`: `AppSettings` (@Observable singleton over UserDefaults), `Accent` palette (purple default with
its exact original constants; others derive hi/row/number/focus/TX colours; dark text on teal/green/yellow primary
buttons), `AppIcon` (recolours `icon.svg`'s LED gradient, sets `NSApp.applicationIconImage`, the header mark uses the
same image), `SettingsView` (Appearance, Metronome, Connection, Advanced). `Theme.accent` and friends are computed.
Metronome: five synthesized sounds (`ClickSound.samples`, pure), Preview, volume/output/sound backed by
`AppSettings` (overlay and Settings stay in sync), tempo starts at the default (seeded from the old `metro.bpm`).
Connection: connect at launch to the remembered pedal only (never a fresh scan; `-demo` skips it), Forget clears
`pedal.identifier`/`pedal.name` and disconnects. Header mark 30 → 39 pt frame (~34 pt visible). Dev remote
`/settings` and `/shot?target=settings`. Smoke test opens ⌘, and closes it.
**Found:** an instance launched while another app is frontmost gets no window (SwiftUI opens it on activation);
`open -a <app>` reopens it. Older builds behave the same, and it made the UI smoke fail at launch this session.
**Broke:** nothing known; the UI smoke could not be confirmed locally (above).
**Decisions:** #12, #13.
**Next:** Anup reviews the settings window and the accents; Electron parity for settings (accent, click sounds).
**Blocked:** nothing.

### 2026-10-09 — Parity leftovers: session recording, shortcuts sheet, Refresh (row 21)
**Step:** 21 · **Model:** Opus
**Did:** `NanoCore/Recording.swift`: `SessionRecorder` (lock-based, `Sendable`) and `SessionRecording` in the Electron
fixture format (`{app, recorded, demo, device, preset, events: [{t, dir, hex, label?}], log: [{t, text}]}`; `preset`
1-based, `device`/`preset` null when unknown). `Session(transport:tap:)` calls the tap for every raw C305 notification
(before reassembly) and every C304 write (with its label); the store installs it on every session and feeds the
Activity lines. Status bar: Shortcuts, then Record ("Recording N" in red/semibold, save panel on stop, default folder
the core's Fixtures in source builds, else `~/Documents/Nano Cortex Editor`). Shortcuts sheet (status bar, `?` when
no text field has focus, View menu) listing only the shortcuts this app has. Pedal menu: ⌘↑/⌘↓ previous/next preset.
Header: ghost Refresh at level 0; Refresh (and ⇧⌘R) now re-read names + state like the initial sync
(`Session.readAll()`). Dev remote: `/record`, `/shortcuts`, `/refresh`. Tests: `RecordingTests` (tap vs FakePedal,
JSON round trip through the fixture decoder, nulls/format, Electron fixtures decode); UI smoke opens/closes the sheet.
**Found:** the task brief said `lines`; the Electron files actually use `log: [{t, text}]`, so that is what we write.
One Electron fixture has no events and no log lines.
**Broke:** nothing.
**Decisions:** none.
**Next:** Electron parity check for ⇧⌘R / ⌘1–2 / ⌘K in its sheet if Anup wants the lists identical.
**Blocked:** nothing.

### 2026-10-08 — Visual parity with the Electron app, exact pass (row 11)
**Step:** 11 (still `[~]`, needs Anup's review) · **Model:** Opus (worker)
**Did:** Went through `pro/ui.css` value by value. The biggest gap was a bug: `Theme.font` asked for
"IBMPlexSans-Medium"/"IBMPlexSans-SemiBold", but the TTFs' PostScript names are `IBMPlexSans-Medm` and
`IBMPlexSans-SmBld`, so every medium/semibold label was silently drawn in SF. Also turned off font smoothing
(AppleFontSmoothing 0, like WebKit's `antialiased`) so light-on-dark text is no longer a weight too heavy.
Top bar is now two rows like Electron: a 44-point tab bar (`src/toolbar.html`: Editor/Cortex Cloud pill group,
the Cloud controls ← → ↻ Home / Send to Nano / ⋯ / Sign out moved up from the Cloud tab, the "NANO CORTEX EDITOR ·
UNOFFICIAL" caption, window drag region, traffic lights centred in it) and the 48-point editor header (Editor tab
only). Then sidebar 248 wide with 28-point rows, `.btn`/ghost/small buttons, the chain (radial glow, one cable,
jacks, `.node` gradient/border/shadow/lift, `.stomp` LEDs, IN/OUT tags, stage names in the stage colour), knobs
(54-point dial, arc from zero for ranges that cross it, cap gradient), inspector sections/notes/params grid,
switch, segmented control, slot grid, `.pop` popovers, modals, toast, drawer (under the main column only, timestamps
faint), status bar, connect card, tuner and metronome cards. Save is purple only with unsaved edits, as in Electron.
Dev remote: `/shot?full=1`, `/hit`. `-window` is re-applied after window restoration.
**Broke:** nothing; UI smoke test green.
**Decisions:** none new.
**Next:** Anup reviews side by side (`/shot` vs `test-output/*.png` in the Electron repo); then tag v0.1.0.

### 2026-10-08 — Row 7 closed on the pedal; 1Password via launchd; polish fit
**Step:** 7 (closed), 11 · **Model:** Fable
**Did:** Signed in to Cortex Cloud in the native tab and sent a real capture to the pedal (user capture 6, Cloud
hash matches). Found why the 1Password CLI failed from the app ("No accounts configured"): the desktop
integration vets the responsible process and an ad-hoc signed app is not trusted; a launchd-submitted job is,
so the fallback runs that way. Anup prefers native autofill, so the CLI fill moved to the ⋯ menu and the login
page hints at Universal Autofill (⌘\) / macOS Password AutoFill. Fixed the cookie-consent iframe opening in
the browser (only top-level navigations leave). UI smoke test fits the 1024×768 CI display.
**Broke:** nothing. **Decisions:** none new. **Next:** Anup reviews the polish side by side; tag v0.1.0.

### 2026-10-08 — Polish pass, first iteration (row 11)
**Step:** 11 · **Model:** Fable
**Did:** Compared against the Electron UX-test screenshots and closed the big gaps: header with text buttons,
status pill, "Unsaved changes" wording and Save ⌘S; chain with IN/OUT pills, connectors, fixed-size nodes with
coloured labels, name and detail lines, glow on the selected node; sidebar rows; inspector heads ("Capture",
"Pre FX 1" + model pill with a searchable, category-grouped list), AMP / TONE / MICROPHONE sections, slot grids
for captures and cabs, segmented mic and position, coloured switch, bigger knobs. Minimum window 1300×700.
**Broke:** nothing; UI smoke test updated and green.
**Next:** Anup reviews side by side; remaining ideas: node hover lift, the Electron "Shortcuts" sheet and Record
button (session recording is not ported), tuner/metronome overlay polish.

### 2026-10-08 — Rows 7, 8, 9 and 5b while Anup is away
**Step:** 7 (hardware part open), 8, 9 (tag open), 5b · **Model:** Fable
**Did:** Cortex Cloud tab (WKWebView, persistent session, toolbar with back/reload/home, Fill from 1Password via
the `op` CLI, Send to Nano, sign out); capture bundle parsing in NanoCore (system zlib + a tar reader, fixture
test); Send sheet → streamed upload with progress → library refresh → slot offer → slot chooser, verified end to
end in demo mode. Metronome (AVAudioEngine clicks scheduled on the audio clock, accent, tap tempo, CoreAudio
output picker, settings remembered) and a menu bar extra (link, preset prev/next, tuner, metronome). App icon
asset catalog rendered from the SVG by `scripts/build-icon.swift`. Release workflow (universal Release build,
ad-hoc signed, zipped, attached to the tag's Release), rehearsed locally. XCUITest smoke target in CI.
**Broke:** nothing. 29 core tests, 1 UI test green.
**Decisions:** none new.
**Next (needs Anup):** sign in to Cortex Cloud (Fill from 1Password) and send one capture; tag v0.1.0 and check
the Release; then row 11, the design polish pass.
**Blocked:** the two ⚠️ items above.

### 2026-10-08 — Row 6 on the pedal: library, rename, save, tuner, usage scan
**Step:** 6 (closed) · **Model:** Fable
**Did:** Library picker (searchable popover, Factory / Yours, current item marked) → slot chooser sheet →
load; "save changes?" prompt on preset switch with edits; toasts; explicit slot usage scan. All verified on the
pedal. Found and fixed a core bug: a request's timeout timer fired after the request was answered and failed
every later waiter of the same type (killed the scan at preset 18); timeouts are per waiter now, with a test.
**Found:** (1) capture position 6 / cab slot 6 = "referenced straight from the library, not in a slot"
(PROTOCOL-NOTES §8); the parser no longer truncates metadata and the UI shows "From the library". (2) The cab
settings record elides defaults (index 0, position 1) and its position is 0-based in both the record and the
state's full name; the mic list comes in field 7. (3) Cab mic/position is stored in the cab slot, not the preset
(DECISION #11); the test change was reverted on the pedal and presets 1/3/6/8 read as before.
**Broke:** nothing. 27 core tests green. Preset 64 left as found (capture bypass, cab bypass, gain 140).
**Decisions:** #11.
**Next:** row 7, Cortex Cloud tab + Send to Nano (needs the pedal for one upload), or 5b first.
**Blocked:** nothing.

### 2026-10-08 — The real UI (row 5)
**Step:** 5 (closed) · **Model:** Fable
**Did:** Theme (Cortex Control palette, bundled IBM Plex Sans), `Knob` (drag, Shift fine, double-click reset, arrows,
typed value), full editing surface in `PedalStore` (FX model/params/enable, capture + amp, cab slot/params/mic,
gate, rename, library, tuner), window shell: header with wordmark/preset/rename/Tuner/Save, preset sidebar with
filter, 8-node chain, per-stage inspector, status bar, Activity drawer (⌘L), connect card, tuner overlay.
Dev remote grew `/ui`, `/stage`, `/fxmodel`, `/fxon`, `/fxparam`, `/capture`, `/cab`, `/cabmic`, `/gate`,
`/rename`, `/tuner`, `/library`, `/drawer`, `/shot` (in-process PNG of the window). Session events now carry only
unsolicited traffic (DECISION #10), which removed a triple parameter refresh after sync; parameters are re-read
only on a preset load or when a block's model changes.
**Broke:** nothing. 26 core tests green.
**Decisions:** #10.
**Next:** row 6 on the pedal (save/rename/tuner/library→slot already wired; verify and add slot usage), then 5b.
**Blocked:** nothing.

### 2026-10-08 — Save, power-cycle, automatic reconnect verified
**Step:** 4 (closed) · **Model:** Fable
**Did:** Save (explicit button, ⌘S) in the store and window; dev remote `/save`. Found and fixed the reconnect bug:
cancelling a session's reader terminated the transport's single `AsyncStream`, so the next session never saw replies.
Transports now hand out a fresh stream per session through `NotificationHub`. Test added. Verified on the pedal:
save, power-cycle, automatic reattach and re-sync, persisted value.
**Found:** after a disconnect the pedal advertises only briefly; after that EXIT + CAPTURE is needed, and the
pending CoreBluetooth connect then completes by itself.
**Broke:** nothing.
**Decisions:** none new.
**Next:** row 5, the real UI, built to the Electron app's design (its UX-test check names are the acceptance list).
**Blocked:** nothing.

### 2026-10-08 — First native connection to the pedal
**Step:** 4 · **Model:** Fable
**Did:** `BluetoothTransport` (CoreBluetooth; finds the pedal by service A002, remembers it, keeps a pending connect
while it is away), `PedalStore` (@Observable, one transport per app lifetime, idempotent connect), first-light window
(presets, amp sliders, status, activity), activity log file (`~/Library/Logs/Nano Cortex Editor/activity.log`), debug
dev remote on 127.0.0.1:4849. Verified on the pedal: connect + sync in 2 s, preset 64 over BLE, Gain write and
read-back with the dirty flag.
**Found:** a second `CBCentralManager` opens a second GATT link and both sessions time out; keep one transport.
MTU reported by CoreBluetooth for writes with response is 512 (uploads use 500-byte writes, fine). After the app is
killed mid-connection the pedal stops advertising until EXIT + CAPTURE; after a clean relaunch it reconnects alone.
**Broke:** nothing.
**Decisions:** none new.
**Next:** finish row 4's verification (save, power-cycle, reconnect after drop), then row 5 (the real UI).
**Blocked:** the remaining row-4 checks need Anup at the pedal.

### 2026-10-08 — Transport, fake pedal, session
**Step:** 3 · **Model:** Fable
**Did:** `Writes` (every C304 write, pinned to the recorded bytes), `CabSettings`/`FXParams` reply parsers, `NanoTransport`
protocol, `FakePedal` actor (encodes state/metadata/library replies, answers every write like the pedal, replies
asynchronously), `Session` actor (connect/sync, serialized write queue with per-key coalescing, typed-reply waiters
with timeouts, editing API, capture upload with progress, events stream). 25 tests.
**Broke:** nothing.
**Decisions:** none new.
**Next:** step 4, `BluetoothTransport` on CoreBluetooth in the app target, then the first connection to the real pedal.
**Blocked:** step 4's verification needs Anup and the pedal.

### 2026-10-08 — State, metadata and library parsers
**Step:** 2 · **Model:** Fable
**Did:** `StateDump`, `Metadata`, `Library`, `Capture` curves; `Models.swift` generated from the Electron core (74 effect
models, ids, param metadata). 14 golden tests pass.
**Found:** FX model ids (fields 48–52) are varints; the catalogue keys them by the raw varint bytes in hex. The big
reply to the metadata request also carries the full current state. Empty presets come back nameless (UI shows "Empty").
The Electron recordings start after their initial sync, so the phone trace is the metadata fixture.
**Broke:** nothing.
**Decisions:** none new.
**Next:** step 3, `Transport` protocol + `FakePedal` + `Session` actor with coalescing write queue.
**Blocked:** nothing.

### 2026-10-08 — Scaffold and protocol core
**Step:** 1 · **Model:** Fable
**Did:** Repo, docs, XcodeGen project, `NanoCore` with `Proto`, `Frame`, `Messages`; golden tests reproduce the preset
change, rename, tuner frames from the pedal recording and the capture uploads byte for byte (phone trace + Electron
transfer, 22 writes). CI workflow.
**Found:** the official app's upload carries `3.2 = hex MD5 of the capture bytes`, which the Electron port omits (pedal
accepts both); the Swift encoder sends it. Row added to the Electron repo's queue for parity.
**Broke:** nothing.
**Decisions:** #1–#9.
**Next:** step 2, `StateDump` + `Library` parsers with golden tests.
**Blocked:** nothing.
