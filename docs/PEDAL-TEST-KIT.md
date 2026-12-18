# Pedal test kit

`nano-pedal-kit` is a developer command-line tool that finds out how a real Nano Cortex answers. It is not part of the app
and no release contains it. It uses the app's Bluetooth transport and NanoCore's protocol code.

**State:** tested only against the fake pedal so far. There is one command, the read-only session. Tests that write to
the pedal come after it, when its answers have been compared with what the fake pedal assumes.

## Build and try without a pedal
```bash
xcodegen generate
xcodebuild -project NanoCortexEditor.xcodeproj -scheme nano-pedal-kit -configuration Debug -destination 'platform=macOS' -derivedDataPath build build
build/Build/Products/Debug/nano-pedal-kit look --dry-run     # every message it would send, on a made-up pedal; no Bluetooth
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
- The messages it can send are a closed list of reads (`KitMessage.swift`). There is no code in the tool that builds a
  message which mutes, loads, edits, saves or deletes.
- Every packet passes one last check just before the link: it is read back, and refused unless it encodes to the very same
  bytes as one of those reads.
- It doesn't read the values of effects. That read once crashed a pedal when the effect was off.
- One question at a time, each with a time limit that covers the sending. The first thing that goes wrong, or that is
  changed on the pedal meanwhile, ends the connection. It never reconnects by itself.

### Run sheet
1. Make a backup in the official app: menu, Backups, Create new Cloud backup. Then close the app completely. The session
   doesn't need it, but nothing should touch the pedal without one.
2. Quit the editor. Unplug the expression pedal. Load a preset that has a capture, with no unsaved edits.
3. Put the Mac within a few metres of the pedal. Hold EXIT + CAPTURE on the pedal until the Gain ring lights up.
4. Run `nano-pedal-kit look`. macOS asks once whether the terminal may use Bluetooth: allow it. Don't touch the pedal until
   it is done; it takes less than a minute.
5. Compare the last lines with the pedal and the official app: the loaded preset, the four footswitches, the effects, the
   gate and the mute.

## What it leaves on the Mac
A folder per run in `~/Library/Application Support/nano-pedal-kit`: `run.json`, `snapshot.json`, `packets.log` (every
packet sent and received), `report.txt` and `shapes.txt`. They hold preset names and the serial number: **private, never commit
them.** Only `shapes.txt` is free of personal data. It lists which fields each answer has, of what kind and how many, next
to what the fake pedal gives (`+` only on the pedal, `-` only on the fake one, `*` another kind or number).

One run at a time: the folder is locked while a run goes on. If anything in it is missing or damaged, nothing starts until
somebody has looked at it.

Exit code: 0 passed, 1 not passed, 64 not started.

## Tests of the kit
`swift test --package-path NanoCore` (`LookTests`), all on the fake pedal: the whole session and that it changes nothing;
every other message of the editors refused, and every bent copy of a read; every kind of missing answer; another pedal; a
lost link and a stuck send; the folder's lock and damaged runs.
