# Pedal test kit

`nano-pedal-kit` is a developer command-line tool that finds out how a real Nano Cortex answers. It is not part of the app
and no release contains it. It uses the app's Bluetooth transport and NanoCore's protocol code.

**State:** tested only against the fake pedal so far. There are two kinds of session, in this order:
1. The **read-only session** (`look`). It can't change anything.
2. The **writing tests** (`run`). They are locked: the kit writes only on a firmware whose real answers have been compared
   with what the fake pedal assumes, and no firmware is on that list yet (`Reviewed.builds` in `Trial.swift`). Adding one
   is a reviewed change to the code, made after a read-only session.

## Build and try without a pedal
```bash
xcodegen generate
xcodebuild -project NanoCortexEditor.xcodeproj -scheme nano-pedal-kit -configuration Debug -destination 'platform=macOS' -derivedDataPath build build
build/Build/Products/Debug/nano-pedal-kit look --dry-run        # every message it would send, on a made-up pedal; no Bluetooth
build/Build/Products/Debug/nano-pedal-kit list                  # the writing tests
build/Build/Products/Debug/nano-pedal-kit run empty --dry-run   # the same for a writing test
```

## The read-only session
`nano-pedal-kit look` reads, twice, and compares:
- the serial number, firmware and name
- the 64 presets, 25 capture slots and 5 cab slots as the pedal lists them
- the global settings with both mutes, the four footswitch presets
- the loaded preset with its cab settings and expression assignments

It also answers test 7 of the preset-format analysis: is the capture's id in the state (field 32.3) its whole hash?

It **passes** when everything was there in full, both readings were the same, and the loaded preset has a capture and no
unsaved edits. A left-out field is reported, never taken for a zero.

### Why it can't change anything
- The messages the kit can send are a closed list (`KitMessage.swift`), each marked as a read or not.
- Every packet passes one last check just before the link (`LastCheck.swift`): it is read back, and refused unless it
  encodes to the very same bytes as a message of the list. In this session the check refuses everything that is not a
  read, the mute included, and nothing can switch that off while the session lasts.
- It doesn't read the values of effects. That read once crashed a pedal when the effect was off.
- One question at a time, each with a time limit that covers the sending. The first thing that goes wrong, or that is
  changed on the pedal meanwhile, ends the connection. It never reconnects by itself.

### Run sheet: the read-only session
1. Make a backup in the official app: menu, Backups, Create new Cloud backup. Then close the app completely. The session
   doesn't need it, but nothing should touch the pedal without one.
2. Quit the editor. Unplug the expression pedal. Load a preset that has a capture, with no unsaved edits.
3. Put the Mac within a few metres of the pedal. Hold EXIT + CAPTURE on the pedal until the Gain ring lights up.
4. Run `nano-pedal-kit look`. macOS asks once whether the terminal may use Bluetooth: allow it. Don't touch the pedal until
   it is done; it takes less than a minute.
5. Compare the last lines with the pedal and the official app: the loaded preset, the four footswitches, the effects, the
   gate and the mute.
6. Send `shapes.txt` for the review. No writing test before that is done.

## The writing tests
| Test | Empty presets | By hand | About |
|---|---|---|---|
| 4 `empty`: do unused slots stay empty when a preset is saved elsewhere | 2 | - | 2 min |
| 6 `expression`: does Save keep expression assignments | 2 | - | 3 min |
| 5 `not-loaded`: expression and cab reads for a preset that is not loaded | 2 | - | 3 min |
| 3 `off-effects`: turn effects on, read, discard | 1 | play and listen | 4 min |
| 10 `timing`: 1 and 64 presets, a lost connection in the middle of writing | 1 | - | 6 min |
| 2 `roundtrip`: read, change, write back, save, compare | 3 | - | 6 min |
| 1 `gate`: the raw value the official app writes for each percentage | 1 | pedal knob, official app | 10 min |

Left out, because the kit could not put the pedal back: test 8 (IR phase, USB MIDI Out), test 9 (missing captures, full
slots) and the power cycle of test 2 (it resets metronome settings nobody can read). The kit doesn't write a cab's level
or filters either: whether they belong to the preset or to a cab slot that other presets share is not known.

### What has to hold before the first change
- The newest read-only session passed, and its firmware is on the reviewed list.
- The pedal has that session's serial number and firmware, and it is the same Bluetooth device. This is checked on every
  connection before anything else is asked.
- No earlier run is waiting to be put back, and no other run is going on.
- The pedal's state was read in full just now, has no unsaved edits, and is on disk.
- The operator typed yes to the backup, the headphones and the numbers of the test presets.

### Which presets it uses
Only presets whose list entry is, byte for byte, that of a preset nobody has saved to; not the loaded one and none that
is on a footswitch. A name that is missing is no proof, so at least three of them are loaded (muted) and must hold the
same and play nothing. If they differ, the run stops before any edit.

### What holds during the run
- `LastCheck.swift` lets a change out only when the pedal itself has just said, not more than 2 seconds ago, that the
  conditions hold. Each change uses that word up, so the kit asks again before the next one:

| Change | The pedal has just said |
|---|---|
| load a preset | the output is muted |
| an edit, expression assignments | muted, and a test preset of this run is loaded |
| save | the same, and the target is empty or holds what this run saved there, and is on no footswitch |
| empty a preset | muted, another preset is loaded, the target has this run's own name and is on no footswitch |
| mute off | the original preset is loaded again, without edits |
| read an effect's values | that effect is on |

- A preset is saved under a name no other run uses (`KIT`, the run's id, the number).
- What a run is about to save or assign is on disk before it is sent.
- A preset change or a knob turned on the pedal, a lost link, a late answer or Ctrl-C ends the test. The pedal is put back.

### Putting it back
After every test, and with `nano-pedal-kit restore` after one that was cut off:
1. Read the lists and the settings. With `restore`: show what else has changed since, and ask. Nothing has been changed on
   the pedal up to here, the mute included, so "no" leaves it alone.
2. Mute. Reset expression assignments, load the original preset, empty the presets that still carry this run's name.
3. Read the test presets, load the original preset, set the mute as it was.
4. Read everything again and compare it with the state before. Every difference is listed. The run is closed only when
   there is none, or when the operator says the differences are their own changes.

A preset that has another name by now, or sits on a footswitch, is left alone and reported. A finished run can't be put
back again. If a run's files are missing, damaged or from another run, nothing is sent. If putting back fails five times,
the kit still tries to load the original preset and set the mute as it was, and says what it could not confirm.

**Not compared, because the pedal doesn't tell:** the values of effects that are off, the stored sound of presets the kit
didn't use, IR phase, USB MIDI Out and the metronome settings. The kit has no message that sets any of these in a preset
it doesn't use. That emptying a preset resets every hidden value is an assumption.

### Run sheet: the writing session
Only after the read-only session, its review, and a build of the kit with that firmware on the list.
1. Make a **new** backup in the official app: menu, Backups, Create new Cloud backup. Wait until it is in the list. Then
   close the app completely.
   - It is the way back if the kit fails. Restoring it **overwrites everything on the pedal**: all presets, captures,
     IRs and settings. Whatever was changed after the backup is lost.
   - It is not proven that it brings back every global setting. Write down or photograph the settings pages you care
     about: monitoring, USB, MIDI, metronome, tempo.
2. Quit the editor. Unplug the expression pedal. Turn HP OUT all the way down or unplug the headphones: Mute Guitar Output
   covers Outputs 1L/2R only. Turn the amp down.
3. Check that at least four presets are empty: the test's own and the ones it compares them with.
4. Run `nano-pedal-kit look` again. It has to pass.
5. Run `nano-pedal-kit run empty`. Read each question before you type yes. Don't touch the pedal unless the kit asks for it.
6. At the end it must say "The pedal is as it was before." If it doesn't, stop here: run `nano-pedal-kit restore`, and
   report it before any other test.
7. Look at the pedal yourself: the loaded preset, a few of your own presets, the footswitches, the mute. Only then go on
   with the next test of the table, in that order, one at a time.

**By hand, if the kit can't do it:** load your own preset, delete the presets named `KIT …` in the official app, and turn off
Settings, Monitoring Options, Mute Guitar Output if it was off before. Restoring the backup is the last resort.

## What it leaves on the Mac
A folder per run in `~/Library/Application Support/nano-pedal-kit`: `run.json`, `snapshot.json`, `packets.log` (every
packet sent and received), `report.txt` and `shapes.txt`, for a writing test also `presets.json`. They hold preset names and the serial number: **private, never commit
them.** Only `shapes.txt` is free of personal data. It lists which fields each answer has, of what kind and how many, next
to what the fake pedal gives (`+` only on the pedal, `-` only on the fake one, `*` another kind or number).

One run at a time: the folder is locked while a run goes on. If anything in it is missing or damaged, nothing starts until
somebody has looked at it.

Exit code: 0 passed, 1 not passed or stopped early with the pedal as before, 2 the pedal is not confirmed as before, 64 not
started.

## Tests of the kit
`swift test --package-path NanoCore`, all on the fake pedal:
- `LookTests`: the read-only session and that it changes nothing, every other message refused, every bent copy of a read,
  every kind of missing answer, another pedal, a lost link and a stuck send, the folder's lock and damaged runs.
- `LastCheckTests`: each rule of the table above, message by message.
- `TrialTests`: every writing test leaves the fake pedal as it was. So does a link cut at any packet (with and without the
  pedal having got it, and with a later `restore`), Ctrl-C, a footswitch press, a mute turned off while the kit waits and
  another pedal on reconnecting. `KIT_EVERY_CUT=1` cuts at every packet instead of about 40 places per test; run it
  before the kit goes near a pedal, and after any change to it.
