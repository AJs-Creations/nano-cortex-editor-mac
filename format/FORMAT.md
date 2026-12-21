# The Nano Cortex preset format (draft)

A JSON format for one preset (`nano-preset`) and for a whole pedal (`nano-backup`), shared by both Nano Cortex editors
(Electron and Mac). It is open: anyone can write or read these files. Unofficial, like the editors.

> **Draft.** The version is `1.0-draft.1`. Some of it still has to be proven on a pedal, so it can change without
> notice, and the editors have no import or export yet. Don't rely on it before `1.0`.

This folder is the source of truth. The native repo keeps an unchanged copy; change it here first, then copy it whole.

| File | What |
|---|---|
| `FORMAT.md` | This file. |
| `preset.schema.json`, `backup.schema.json` | The structure, as JSON Schema. |
| `effects.json` | Every effect: name, id, slots, parameters with unit, range or options, default and curve. Generated from the Electron edition's `pro/core.js` (`npm run build:effects`); never edited by hand. |
| `errors.json` | Every code a check can give. |
| `examples/` | Files to start from. |
| `tests/` | Valid and broken files; `cases.json` says what a check gives for each. Both editors must agree on all of them. |

## A preset

`examples/hand-written.nano-preset.json` is the short form, for people and AI: values as the editor shows them.
`examples/blues-club.nano-preset.json` is what an editor would export: the same, with the pedal's own values added.
All examples are made up; they are not presets from a pedal.

- File name: `<name>.nano-preset.json`. UTF-8, at most 256 KB.
- `format`, `formatVersion` and `preset` are required. `meta` (author, description) and `origin` (app, firmware,
  date) are optional. Never put a serial number or the pedal's name in a file.

### Values: `{ "value", "unit", "raw" }`

- `value` is the number the editor shows, in real units. A switch takes the text of its option (`"Off"`, `"1/4"`).
- `unit` is required wherever there is one (`"ms"`, `"Hz"`, `"%"`, `"dB"`) and left out where there is none, so 2.5 s
  can never be read as 2.5 ms.
- `raw` is the number the pedal stores. Leave it out when you write a file by hand. **When `raw` is there it is what
  counts**: it is exact, while `value` is rounded. After changing a `value`, delete its `raw`.
- With both there, they have to say the same, else the check warns (`value.mismatch`) and `raw` counts. They do when
  `value` is at most half a step away from what `raw` stands for (the step the editor shows: 0.1 for the amp and dB
  values, 1 for % of the gate and Hz of the cab, `step` in `effects.json`; plus 0.01 % of a step for rounding), or, for
  a `raw` of 0–255, when no neighbouring `raw` is closer to `value`. The second rule is for `capture.volume`, where one
  `raw` is up to 0.19 dB. So 1 % with `raw` 108, which is 0 %, is a mismatch. A switch has to name the same option.
- One of `value` and `raw` has to be there. `value` is `null` only when the pedal holds something that can't be shown in
  the unit.

| Where | `value` | `raw` |
|---|---|---|
| `amp.*` | 0–10 | 0–255; raw / 25.5 |
| `capture.volume` | −24–12 dB | 0–255; 0–128 is −24–0 dB, 128–255 is 0–12 dB |
| `gate.reduction` | 0–100 % | 0–255; raw − 108 |
| `cab.level` | −96–12 dB | 0–1; 0 dB at 0.66212219; below it dB = (raw / 0.66212219)^0.2841331 · 96 − 96, above it a straight line to 12 dB |
| `cab.highPass`, `cab.lowPass` | 20–800 Hz, 1000–20000 Hz | 0–1; min + raw^1.68 · (max − min) |
| `effects.*.params.*` | `effects.json` | 0–1; min + share · (max − min), share = raw, or raw^p (`power`), or 1 − (1 − raw)^p (`reversePower`); a switch: option index / (options − 1) |

An editor writes 0–1 values with 9 significant digits, which keeps the pedal's 32-bit numbers exact.

**The gate is open.** 108–208 is what the editors know as 0–100 %, but the official app has written lower values. The
real scale has to be measured. Until then a value outside that range is stored as `{ "value": null, "raw": 82 }`.

### Effects

- Five slots, all required: `pre1`, `pre2`, `post1`, `post2`, `post3`. `null` is an empty slot.
- `model` is the name in `effects.json`, spelled exactly like there. `id` is the pedal's number; leave it out when
  writing by hand. If both are there they must name the same effect. An old name stays valid as an alias.
- Parameters go by name, never by position: on the pedal, Graphic 9 and five reverbs have another order than on screen
  (`wireIndex` is the pedal's).
- A parameter you leave out gets its default, and the check says so.
- `"unread": true`: the editor could not read the values. The pedal doesn't report them for an effect that is off. It
  can't have `params`, not even empty ones and not for an effect from newer firmware: that would contradict itself.
- An effect from newer firmware is kept by its `id`, with `"model": null`. An import leaves that slot alone. Its
  parameters need a `value` or a `raw` like any other.
- `id` is a whole number from 1 to 2147483647 (the largest signed 32-bit number), which every language reads exactly; a
  larger one could silently turn into its neighbour. The largest one known is 24006.

### Captures and cabs

**A file says which capture or cab it needs and where that is. It never contains one.** `source` is always there:

| `source` | Meaning | What names it |
|---|---|---|
| `factory` | Comes with every Nano. | `name` (a capture also by `hash`); a cab also has `mic` and `position` (1 = centre, 6 = edge) |
| `cloud` | On Cortex Cloud. | `name`, `cloudId` (required), `author`; a capture also by `hash` |
| `pedal` | Only on the pedal the file came from. | `name`; a capture also by `hash` |
| `unknown` | The writer doesn't know. | whatever is known, without `cloudId` |

- `hash` is the pedal's 64-digit id of a capture. The pedal lists IRs by name only, so they have none.
- A capture is looked for by `hash` first, then by its exact `name`; a cab or IR by `name`.
- **Captures are only ever referenced.** An editor never saves a capture file beside a preset or a backup.
- `slotHint` is the slot it came from, only a hint. `fromLibrary` says the preset played it without a slot.
- If it isn't on the pedal, an import asks before sending anything: keep the current one, choose another, switch it off,
  or, for `cloud`, get it from Cortex Cloud. Loading a capture or cab into a slot changes every preset using that slot,
  and so does a cab's mic, so an import has to say that too.

**A saved IR.** An IR from Cortex Cloud may also be kept as a WAV file beside the JSON file. The cab then has
`"wav": { "file": "irs/Open Back 112.wav", "md5": "…" }` (`examples/cloud-references.nano-preset.json`). Only `source`
`cloud` can have one, and `cloudId` stays, so the file is still of use without the WAV.

- `file` is a path from the folder the JSON file is in, with `/` between names. It is **untrusted**: no absolute path, no
  drive, no `\`, no `.` or `..`, no name Windows reserves or changes, and it ends in `.wav`. Nothing in it is decoded
  (`%2e` is just text).
- Windows reserves these in every part of a path and any letter case: `CON`, `PRN`, `AUX`, `NUL`, `CONIN$`, `CONOUT$`,
  `CLOCK$`, and `COM` or `LPT` with one digit (0–9, or ¹ ² ³). They stay reserved with spaces, a dot and anything after
  them: `NUL .wav`, `COM1 .abc/x.wav`.
- An editor that opens the file also has to resolve links and make sure the result is inside the folder, limit the size,
  and compare the MD5 before using it.
- **When sharing a preset, leave the WAV out.** It may be someone else's work. An editor's export for sharing has no `wav`
  unless the user asks for it.

### Expression pedal

`expression` left out or `null`: not known, so an import leaves the assignments alone. Empty `sweeps` and `switches`: no
assignments. `heel` and `toe` are raw 0–255; their units are not confirmed for every control. `delayMs` (0–2000, 600 when
left out) is for the modes `heelToe` and `stop`, `latch` for `switch`.

### What is missing

`incomplete` lists what a preset on the pedal may hold that this format can't say yet: `irPhase` and `usbMidiOut`.

## A backup

`<name>.nano-backup.json`, at most 4 MB. `examples/whole-pedal.nano-backup.json` shows one.

- `presets`: one entry per preset, `{ "number", "status", "preset" }`. `preset` is exactly the object of a preset file,
  so one can be taken out. `status` is `ok`, `empty`, `partial` (something was not read) or `failed` (nothing was).
- `ok` means nothing readable was missed: every parameter of every switched-on effect (and every read switched-off
  effect) is there, the `expression` is there (empty when nothing is assigned), and a factory cab that is on has its
  `mic` and `position`. A switched-off effect marked `"unread": true` still counts as `ok` (still recorded
  transparently as `"unread": true`, because querying switched-off effects on the pedal is unsafe). An effect from
  newer firmware that is on needs its `params`, at least one, named as well as the editor can. True read failures
  (including a switched-on `"unread": true` effect, omitted parameters without `"unread": true`, missing `expression`,
  or missing factory cab `mic`/`position`) stay `partial`.
- `complete` is true only when all 64 are there as `ok` or `empty`.
- `pedal`: the four footswitch places (preset numbers) and what was in the capture and cab slots, with the same
  references as in a preset.
- Global settings of the pedal are not in it.

## Checks

A file is checked in this order, and nothing is sent to a pedal before all of it has passed. Nothing is corrected or
clamped. Each step runs only when the one before found no error.

1. **File:** size and UTF-8; then, before anything parses it, depth: at most 32 brackets open at once, not counting those
   inside texts. Then JSON, no key twice in an object, no field name over 100 characters, no number too large for a
   64-bit float (`1e400`; one too small is 0), no half of a surrogate pair (`\ud800` on its own) in any text or name, also
   in `x-` fields. Then `format` and `formatVersion`.
2. **Schema:** types, required fields, limits. The entries of a list that is too long are not looked at.
3. **Meaning:** effects and their slots, parameters, units, ranges, options, `raw` against `value`, references, WAV paths,
   names, and for a backup its numbers and statuses.
4. *(later)* **This pedal:** connected, firmware, captures and IRs found, saved WAVs, shared slots, unsaved edits.
5. *(later)* **The user** confirms a summary.

A check gives every error and warning it finds, each with a `code` (`errors.json`), a `path`
(`preset.effects.post3.params.Mix.value`, `presets[3].preset.name`) and a sentence for people. The sentence is each
editor's own; code and path are part of the format. An error stops an import; warnings are shown before it goes on.

**A file is untrusted.** The check never fails in another way than with a code, whatever is in the file. After 1000 errors
and warnings it stops with `file.tooManyProblems`. A field called `__proto__` or `constructor` is a field like any other.

**Unknown fields** are a warning, and an editor that saves the file again keeps them. Fields that start with `x-` are for
your own use and never reported.

## Versions

- A draft (`1.0-draft.N`) is read only by an editor that knows exactly that draft. Any change to what a file may say is a
  new draft.
- From `1.0` on, `1.1` only adds optional fields, so an editor reads every `1.x` and warns about fields it doesn't know.
  A change in meaning is `2.0`, and older editors refuse it.

## The schemas

The editors check them with small validators of their own, so they use only these keywords: `type`, `enum`, `minimum`,
`maximum`, `maxLength`, `pattern`, `maxItems`, `items`, `properties`, `required`, `additionalProperties` (as a schema) and
`$ref` to a `$defs` entry, also in the other file. What stands beside a `$ref` holds as well as the
definition, as in standard JSON Schema 2020-12: it can narrow it, never widen it (`preset` is `null` only in a backup).
`maxLength` counts Unicode code points. `$` in a `pattern` is the very end; some engines also let it match before a last
line break, so every fixed-length text has a `maxLength` too.

`scripts/check-format-schemas.py` in the Electron repo compares them with a standard validator (a development check;
neither editor needs it).

## The test cases

`tests/cases.json` lists `{ file, errors, warnings }`, with `file` relative to `tests/`. The check must give exactly these
codes and paths, in any order. `"padToBytes": n` appends spaces until the file has `n` bytes. With `"stops": true` the
check hits its limit: the one error listed has to be there, with 1000 others of any kind.

## Not proven on a pedal yet

The gate's scale; a full round trip of every effect; whether Save keeps expression assignments; whether the state's
capture id is the whole hash; what saving does to IR phase and USB MIDI Out. The format stays a draft until then.
