# Pedal test kit

`nano-pedal-kit` is a developer command-line tool that answers open questions about the pedal (what a future preset
backup and restore can rely on) and **leaves the pedal as it was**. It is not part of the app and no release contains it.
It uses the app's Bluetooth transport and NanoCore's session and protocol code.

**State:** tested only against the fake pedal so far. What a real pedal answers is what the tests are there to find out.

## Build and look
```bash
xcodegen generate
xcodebuild -project NanoCortexEditor.xcodeproj -scheme nano-pedal-kit -configuration Debug -destination 'platform=macOS' -derivedDataPath build build
build/Build/Products/Debug/nano-pedal-kit list
build/Build/Products/Debug/nano-pedal-kit run empty --dry-run     # prints every message it would send; no Bluetooth
```
The dry run plays the test against a made-up pedal, so it shows the same kinds of messages in the same order; slot
numbers and values of a real run come from the real pedal.

## Commands
| Command | Does |
|---|---|
| `list` | the tests, how long, what is done by hand |
| `run <number or name> [--presets 62,63,64] [--dry-run]` | one test, always followed by putting the pedal back |
| `restore [<run folder>]` | puts back a run that was cut off (the newest unfinished one by default) |

`--dir <folder>` keeps the runs elsewhere. A run folder (default `~/Library/Application Support/nano-pedal-kit/<date>-<test>`)
holds `snapshot.json`, `journal.json`, `packets.log` (every packet sent and received) and `report.txt`. It contains preset
names and an id of the pedal: **private, never commit it.** Exit code: 0 done and as before; 1 the test stopped early, the
pedal is as before; 2 not confirmed as before, run `restore`.

## What a run does, in order
1. **Reads only:** stops if the loaded preset has unsaved edits. Reads the loaded preset, the mutes and the other
   settings, the footswitch assignments, all 64 preset records, the 25 capture slots and the 5 cab slots with each cab's
   mic and position. Saves the snapshot to disk and reads the file back.
2. **Asks:** does a fresh backup exist in the official app, are the headphones down, may these empty presets be used.
   Anything but "yes" ends the run with nothing changed.
3. **Mutes the output** and reads it back. No confirmed mute, no run.
4. Loads each test preset once and adds its full state to the snapshot.
5. Runs the test. Any reply that is missing, late or not asked for, a footswitch press, or Ctrl-C ends it there.
6. **Puts everything back,** whatever happened: drops edits by loading the original preset, empties the presets it filled,
   sets the mute as it was. After a lost connection it reconnects by itself; if it can't, `restore` does it later, and no
   other test starts before that.
7. Reads everything again, compares it with the snapshot and prints every difference.

## What can never be sent
Every packet passes one check just before the link (`SafetyGuard.swift`). It knows the loaded preset, the mute and the
effects that are on from the pedal's own replies. It lets through reads, Mute Guitar Output, preset loads, and edits
**only while a released test preset is loaded and the output is confirmed muted**. Saving works only into a released test
preset under the kit's own name (`KIT TEST n`), emptying only for those presets. Everything else is refused: saving over,
renaming, deleting or moving a preset in use, footswitch assignments, loading a capture or IR into a slot, a cab's mic or
position (they belong to the slot and change every preset that uses it), tempo, tuner, the input mute and the other
settings. The parameters of an effect are read only after the pedal itself has said that the effect is on.

**The loaded preset is checked before every write.** The messages don't name the preset they are for. So before each edit,
save and emptying the kit asks the pedal which preset is loaded, and the check above lets nothing go without that answer.
Another preset than the one the kit loaded, or a footswitch press, ends the test and starts the restore. What remains is
a press in the few hundredths of a second between the answer and the message: that one edit would land on the other
preset, unsaved, with the output muted, and the restore drops it by loading a preset.

An emptied preset is type 50 (PROTOCOL-NOTES §9), which worked on a pedal on firmware 2.2.1 and 2.3.0. The kit loads each
test preset again afterwards and compares it with how it loaded before.

## Mute Guitar Output
- **Covers** the signal chain at Outputs 1L/2R. USB playback still plays (official manual, Monitoring Options; type 67
  field 13).
- **Headphones:** the manual names only Outputs 1L/2R, so count HP OUT as **not** muted. Test 3 asks you to listen.
- **Global**, not stored in a preset: it needs no Save and marks nothing as edited.
- **Preset change:** expected to hold, as it is global. The kit reads it back after every preset load and stops if it is off.
- **Power cycle:** not documented. Test 2 reads it first thing after the power comes back, says which, and mutes again.

## The tests
Numbers as in the preset-format analysis. Number 9 (missing captures and IRs, full slots) is left out: it can't be made
without changing slots. Minutes are estimates until test 10 has run on a pedal.

| # | Name | Finds out | By hand | Min |
|---|---|---|---|---|
| 1 | `gate` | raw value for 0 and 100 % on the knob, and for five percentages in the official app | turn one knob; set five values in the app, closing it each time | 10 |
| 2 | `roundtrip` | is everything the same after read, change, write back, save and power cycle; 15 effects from every category, with Hall and Graphic 9 | unplug the power once | 7 |
| 3 | `off-effects` | does switching an effect on to read it change the stored preset; what is heard with the mute on | play and listen | 4 |
| 4 | `empty` | do unused slots stay empty when an empty preset is edited and saved elsewhere | – | 2 |
| 5 | `not-loaded` | do expression and cab reads answer for a preset that is not loaded | – | 2 |
| 6 | `expression` | does Save keep expression assignments | – | 2 |
| 7 | `capture-hash` | is state field 32.3 the whole capture hash (**reads only**) | load a preset with a capture | 1 |
| 8 | `phase-midi` | do IR phase and USB MIDI Out survive saving over the preset | set both in the official app, check them, put them back | 10 |
| 10 | `timing` | time for one and for 64 presets; what a dropped connection leaves behind | – | 5 |

## What the kit can't put back or check
| What | Where | Why |
|---|---|---|
| IR phase | test 8 | Not decoded: neither readable nor writable. It may belong to the cab slot, and then changes other presets too. Note it before, put it back by hand. The kit keeps the run open until you confirm. |
| USB MIDI Out message | test 8 | Not decoded. Whether emptying the preset removes it is not known: delete it by hand, then check the empty preset. |
| The pedal's metronome settings | test 2 | The manual says a power cycle resets them and mutes the metronome. The pedal doesn't report them. |
| How loud effects are while they switch | test 3 | Not tested: the output stays muted. |
| Tempo in the round trip | test 2 | Not tested: the tempo message also overwrites the metronome settings. |
| Values of effects that are off | all | Listed as not read, never asked for. Nothing is saved to presets that hold them. |
| Stored presets in use | all | Their list entries (name, author, capture, cab) are compared, not every value. The check above is what keeps them from being written. |

Test 10 loads all 64 presets: a preset that sends USB MIDI Out on load will send it. Unplug USB first.

## Run sheet
**Before**
1. Make a backup in the official app: menu, Backups, Create new Cloud backup. Then close the app completely.
2. Keep three presets empty that no footswitch points at.
3. Put the Mac within a few metres of the pedal, with the phone beside it. Unplug the pedal's USB cable.
4. Amp volume down, HP OUT down, no expression pedal plugged in. Load any preset **with a capture**, with no unsaved edits.
5. Quit the editor. On the pedal hold EXIT + CAPTURE until the Gain ring lights up.

**Run, one at a time, easiest first**
1. `run capture-hash` (reads only: it shows that the connection works). macOS asks once whether the terminal may use Bluetooth: allow it.
2. `run empty`, `run expression`, `run not-loaded`
3. `run off-effects` (have the guitar ready)
4. `run timing`
5. `run roundtrip` (pull the power when it says so)
6. `run gate` (phone)
7. `run phase-midi` (phone; write down the IR phase first)

Read each question; only a typed `yes` counts. Don't touch the pedal unless the kit asks for it.

**After each run** the last line must read "The pedal is as it was before." If it doesn't, run `restore` and don't start
anything else. If `restore` can't finish either, the backup from step 1 is the way back; downloading it overwrites
everything on the pedal.

## Tests of the kit
`swift test --package-path NanoCore` runs them on the fake pedal: every test restores it; the link cut at every write
(delivered, lost, and with the pedal out of reach until a later `restore`); Ctrl-C at every write; the guard's refusals. The
two longest tests are cut at every 9th write there; `KIT_EVERY_CUT=1` cuts at every one.
