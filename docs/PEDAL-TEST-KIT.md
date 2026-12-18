# Pedal test kit

`nano-pedal-kit` is a developer command-line tool that finds out how a real Nano Cortex answers. It is not part of the app
and no release contains it. It uses the app's Bluetooth transport and NanoCore's protocol code.

**State:** one read-only session was made on a real pedal (2026-12-18, firmware 2.3.0, the kit of commit 4b03be6): 12 messages, all reads,
both readings the same, and everything that was compared matched the pedal and the official app (Mute Input was not). The fake pedal now answers in the form
that session showed. The kit has never written to a real pedal. There are two kinds of session, in this order:
1. The **read-only session** (`look`). It can't change anything.
2. The **writing tests** (`run`), and `restore`, which puts back one that was cut off. Both are locked: the kit writes only on a firmware whose real answers have been compared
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

At the end it says two things:
- **Collected:** every answer came in full and was the same the second time, the preset has no unsaved edits, the serial
  number was the same at the end, and the packet log is complete.
- **Verified:** nothing in the answers is open. The lines under "Verified: NO" are what the review has to settle: an
  expected field that was left out (the pedal leaves out zeros, so it may be one, or missing; the gate amount too), no capture hash to compare
  with, an entry without a name that is not the known empty one. Mute Guitar Output is left out when it is off, as in both
  recordings, so compare that one with the app yourself.

A writing test needs a session with both. One made by the first version of the kit (commit 4b03be6) is kept, but doesn't
count: that version checked less.

### What the first one showed
| Assumed by the writing tests | On the pedal |
|---|---|
| An empty preset's list entry has no name field | **Wrong:** the field is there, with an empty text. The kit would have found no empty preset and stopped before any change. Corrected |
| The gate amount is a whole step of 255 | **Wrong:** it can be a fraction |
| Field 25 is an id of the pedal | **Wrong:** it changes with the firmware. The kit goes by the serial number and never used it |
| Field 41 tells of unsaved edits; a mute that is off is left out; the footswitch presets, the gate and the effects read as assumed | Yes |
| Every answer comes fast enough for the 2 and 5 second limits | Yes, the slowest took 1.4 s |
| The state holds the whole hash of the capture (test 7) | Yes |

Still open, because only a writing session can show it:
- what a loaded empty preset holds: its effects, amp and the capture details in field 34
- whether fields 28 and 29 change by loading a preset; `restore` would list them as a difference
- what the pedal answers to a save and a delete on this firmware, and whether a delete resets every hidden value
- whether Save keeps expression assignments, and what expression and cab reads for a preset that is not loaded return
- the official gate scale

### Why it can't change anything
- The messages the kit can send are a closed list (`KitMessage.swift`), each marked as a read or not.
- Every packet passes one last check just before the link (`LastCheck.swift`): it is read back, and refused unless it
  encodes to the very same bytes as a message of the list. In this session the check refuses everything that is not a
  read, the mute included, and nothing can switch that off while the session lasts.
- It doesn't read the values of effects. That read once crashed a pedal when the effect was off.
- One question at a time, each with a time limit that covers the sending. The first thing that goes wrong, or that is
  changed on the pedal meanwhile, ends the connection. It never reconnects by itself.

### Run sheet: the read-only session
1. Note the loaded preset, the footswitch that is lit and whether Mute Guitar Output is on.
2. Save or discard unsaved edits **before** you change presets or unplug anything. Best stay on the preset that is loaded,
   if it has a capture and a cab from a slot. Otherwise load one that has both.
3. Make a backup in the official app: menu, Backups, Create new Cloud backup. Wait until it is in the list. The session
   doesn't need it, but nothing should touch the pedal without one.
4. Stop any preview that plays. Then quit the official app and the editor completely. Unplug the expression pedal. Keep other Nano
   devices, MIDI controllers and anything else that could change the pedal off.
5. Put the Mac within a few metres of the pedal. Hold EXIT + CAPTURE on the pedal until the Gain ring lights up.
6. Run exactly the tool you just built, without `--dry-run`: `build/Build/Products/Debug/nano-pedal-kit look`. macOS asks once
   whether the terminal may use Bluetooth: allow it. Don't touch the pedal until it is done. Reading takes less than a minute;
   the kit looks for the pedal for up to 3 minutes.
7. Check for yourself that the serial number it shows is your pedal's.
8. Compare the last lines with the pedal and the official app: the loaded preset, the four footswitches, capture and cab, the
   effects, the gate, and the mute. Play a note: the preset sounds as before.
9. Plug the expression pedal back in, and undo whatever else you changed in steps 2 and 4.
10. Read `shapes.txt` through, then send it together with a description of any difference you saw, without names or numbers of yours.
    Everything else in the folder, and what the terminal showed, stays private.

If it was interrupted or says NO, only run `look` again. Never run `restore` for it.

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
- The newest read-only session passed (collected and verified), and its firmware is on the reviewed list.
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
| save | the same, and the target's entry is exactly the empty one, or whole and with this run's own name after it saved there; and it is on no footswitch |
| empty a preset | muted, another preset is loaded, the target's entry is whole, has this run's own name after it saved there, and is on no footswitch |
| mute off | the original preset is loaded again, without edits |
| read an effect's values | that effect is on |

- A preset is saved under a name no other run uses (`KIT`, the run's id, the number).
- What a run is about to save or assign is on disk before it is sent.
- The pedal names the preset it saved or emptied. If that is another one than asked for, nothing more is saved or emptied,
  only the mute goes back. Look at the pedal before you run `restore`.
- In a test, something left out of an answer ends the test; it is never read as a zero. One exception: a gate amount left out of
  an otherwise complete answer. The gate test says so and leaves that point out of its result.
- A preset change or a knob turned on the pedal, a lost link, a late answer or Ctrl-C ends the test. The pedal is put back.

### Putting it back
After every test, and with `nano-pedal-kit restore` after one that was cut off:
1. Read the lists and the settings. If they are not complete, stop.
2. With `restore`: show what else has changed since, and ask whether to go on.
3. For each preset this run saved before a connection was lost: ask by its number and name whether it may be emptied. You may
   have edited and saved it since, under the same name; the kit can't tell. After a "no" it stays. A yes is good for this
   connection only.
4. Nothing has been changed on the pedal up to here, the mute included. Now mute, reset expression assignments, load the
   original preset, empty the presets.
5. Read the test presets, load the original preset, set the mute as it was.
6. Read everything again and compare it with the state before. Every difference is listed. The run is closed only when
   there is none, or when the operator says the differences are their own changes.

`restore` has the same lock as the tests, and puts back only what a writing test of this kit recorded. If the pedal's firmware
was updated in between, or is not on the list, do the steps by hand: the kit shows them with the numbers and names of that run.

A preset that has another name by now, or sits on a footswitch, is left alone and reported. A finished run can't be put
back again. If a run's files are missing, damaged, not complete for where the run stopped, or from another run, nothing is
sent. If putting back fails five times, the kit still tries to set the mute as it was, on or off, reads it back, and says what
it could not confirm.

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
6. At the end it says two things. "Test" is what the test found; "NOT passed" there is a result, not damage. "Pedal" must say
   "as it was before". If it doesn't, stop here: run `nano-pedal-kit restore`, and report it before any other test.
7. Look at the pedal yourself: the loaded preset, a few of your own presets, the footswitches, the mute. Only then go on
   with the next test of the table, in that order, one at a time.

**By hand, if the kit can't do it.** The kit's last lines, and `report.txt` in the run's folder, name the presets of this run, like
`preset 63 "KIT 1A2B3C4D 63"`.
1. Load your own preset.
2. In the official app delete exactly those presets, by number **and** whole name. Not another one that also begins with
   `KIT`, and not one you have edited and want to keep.
3. Set Settings, Monitoring Options, Mute Guitar Output as it was before.

Restoring the backup is the last resort.

## What it leaves on the Mac
A folder per run in `~/Library/Application Support/nano-pedal-kit`: `run.json`, `snapshot.json`, `packets.log` (every
packet sent and received), `report.txt` and `shapes.txt`, for a writing test also `presets.json`. They hold preset names and the serial number: **private, never commit
them.** Only `shapes.txt` is free of personal data. It lists which fields each answer has, of what kind and how many, next
to what the fake pedal gives (`+` only on the pedal, `-` only on the fake one, `*` another kind or number).

One run at a time: the folder is locked while a run goes on. Each `run.json` says how far the run came, and what has to be in
it and in the folder by then. If any of that is missing or damaged, nothing starts until somebody has looked at it. If the packet
log can't be written, the session says so; a writing test stops there and puts the pedal back.

Exit code: 0 the test or session passed and the pedal is as before, 1 it did not pass or stopped early, with the pedal as
before, 2 the pedal is not confirmed as before, 64 not started.

## Tests of the kit
`swift test --package-path NanoCore`, all on the fake pedal:
- `LookTests`: the read-only session and that it changes nothing, every other message refused, every bent copy of a read,
  every kind of missing answer, another pedal, a lost link and a stuck send, the folder's lock and damaged runs.
- `LastCheckTests`: each rule of the table above, message by message.
- `SecondReviewTests`: what the second safety review found, each as it could have happened.
- `TrialTests`: every writing test leaves the fake pedal as it was. So does a link cut at any packet (with and without the
  pedal having got it, and with a later `restore`), Ctrl-C, a footswitch press, a mute turned off while the kit waits and
  another pedal on reconnecting. `KIT_EVERY_CUT=1` cuts at every packet instead of about 40 places per test; run it
  before the kit goes near a pedal, and after any change to it.
