# Nano Cortex Editor for Mac: user manual

Version 1.0. An unofficial, free editor for the Neural DSP Nano Cortex. Every screenshot shows **demo mode** (a
simulated pedal) with the default blue accent; your presets and captures will differ.

> Neural DSP and Nano Cortex are trademarks of Neural DSP Technologies Oy; this project is not affiliated with or
> endorsed by Neural DSP.

## Contents

1. [Install and first launch](#1-install-and-first-launch)
2. [Connecting](#2-connecting)
3. [A tour of the window](#3-a-tour-of-the-window)
4. [Presets](#4-presets)
5. [Editing blocks](#5-editing-blocks)
6. [Footswitches](#6-footswitches)
7. [Expression pedal](#7-expression-pedal)
8. [Tempo](#8-tempo)
9. [Tuner](#9-tuner)
10. [Metronome](#10-metronome)
11. [Cortex Cloud](#11-cortex-cloud)
12. [Settings](#12-settings)
13. [Session recording and the Activity log](#13-session-recording-and-the-activity-log)
14. [Keyboard shortcuts](#14-keyboard-shortcuts)
15. [Menu bar extra](#15-menu-bar-extra)
16. [Troubleshooting](#16-troubleshooting)
17. [FAQ](#17-faq)
18. [AI assistants](#18-ai-assistants)
19. [Trademarks](#19-trademarks)

---

## 1. Install and first launch

1. Download `Nano-Cortex-Editor-mac-<version>-universal.zip` from the
   [Releases page](https://github.com/AJs-Creations/nano-cortex-editor-mac/releases/latest). The same app runs on
   Apple Silicon and Intel Macs, macOS 14 Sonoma or later.
2. Unzip it and drag **Nano Cortex Editor.app** into **Applications**.
3. Open it. macOS asks once whether you want to open an app downloaded from the internet: click **Open**.

The app is signed with a Developer ID ("Anup Sebastian") and notarised by Apple, so macOS has already checked it and
it opens like any other app. Version 1.0.0 doesn't update itself: download the newer zip once and replace the app
(your settings stay).

### Updates

The app tells you when a new version is out, and you can install it, skip it or be reminded later. You can turn
this off in Settings → [Advanced](#advanced).

## 2. Connecting

<img src="images/connect-card.png" alt="The connect card: make the pedal visible, close the phone app, then Connect or Try the demo, and New here? Read the manual" width="494">

1. **Make the pedal visible.** After powering it up, hold **EXIT + CAPTURE** for about a second until the Gain ring
   lights up. After a plain disconnect from the app it stays reachable, so you only need this after a power-up.
2. **Close the phone app.** The Nano Cortex accepts **one Bluetooth connection at a time**. If the Cortex Cloud
   phone app (or another editor) is connected, the Mac can't find the pedal.
3. **Connect** (the button on the card, in the header, or **⌘K**). The first time, macOS asks whether Nano Cortex
   Editor may use Bluetooth: click **Allow**. If you clicked Don't Allow, turn it on later in **System Settings →
   Privacy & Security → Bluetooth**.

Syncing takes about two seconds: the preset names, the capture and cab slots and the current preset.
If it fails, the card says why; **Try again** reads the pedal once more. Until it has been read, nothing can be saved,
renamed, deleted, moved or assigned.

If connecting doesn't get anywhere, the card says why while it keeps trying: Bluetooth is off, the app isn't allowed
to use Bluetooth, or no pedal has turned up after about 20 seconds. **Troubleshooting** under the message opens
[Troubleshooting](#16-troubleshooting) in your browser. **Read the manual** on the card opens this manual.

**The remembered pedal.** Once the first connection has found the pedal's editor service, the app remembers your
pedal. It reconnects at launch (you can turn this off in [Settings → Connection](#connection)), and if the pedal
powers off it waits and reattaches by itself when the pedal comes back; you only press EXIT + CAPTURE on the pedal.
The status bar shows *Waiting for …* meanwhile; **Stop waiting** in the header cancels it.

**Demo mode.** **Try the demo** (or **Pedal → Demo mode**) connects to a simulated pedal with 24 presets, captures and
cabs. Everything works, and nothing is sent anywhere; the status bar says *Demo data, nothing is sent*. **Exit demo**
in the header ends it.

> Edits are **live** on the pedal: what you change, you hear. **Save** (⌘S) commits them to the preset. The app
> never saves on its own.

## 3. A tour of the window

<img src="images/hero.png" alt="The main window in demo mode with preset 3, Jubilee Crunch, and the capture block selected" width="1000">

### Tab bar

<img src="images/header.png" alt="The tab bar with Editor and Cortex Cloud, and the editor header with the preset name, Tuner, Mute, Metronome, Rename, Save as, Refresh, Exit demo and Save" width="1000">

The top row switches between **Editor** (⌘1), **Library** (⌘2, see [Library](#library)) and **Cortex Cloud** (⌘3). Drag the window by its empty parts.

### Header

Left to right: the app mark, **Preset N** and its name (double-click the name to rename), *Unsaved changes* while the
pedal reports unsaved edits, then **Tuner**, **Mute** (the pedal's guitar input, see [Monitoring](#monitoring); red while
muted), **Metronome**, **Rename**, **Save as…**, **Refresh** (re-reads everything from the pedal, ⇧⌘R), **Connect /
Disconnect / Exit demo**, **Discard** (only while there are edits) and **Save**. Save turns the accent colour when there
is something to save. The unsaved-changes mark, Save and Discard follow the pedal's own report: put an edit back the way
it was saved and the mark goes away. In a narrow window the text buttons hide; they are in the menus too (Mute is in
Settings → Device).

### Preset sidebar and Footswitches strip

<img src="images/sidebar.png" alt="The preset list with a filter field, the current preset highlighted, and the Footswitches strip with IA, IB, IIA and IIB below" width="249">

The 64 presets with their numbers; the ones the pedal lists as empty read *Empty*. Type in **Filter presets** to narrow the list by name or
number. Under the list, the **Footswitches** strip shows which preset each footswitch slot holds (see
[Footswitches](#6-footswitches)).

### Signal chain

<img src="images/chain.png" alt="The signal chain: EXP pill, IN, Gate, Pre FX 1, Pre FX 2, Capture, Cab / IR, Post FX 1, Post FX 2, Post FX 3, OUT" width="1000">

The eight blocks in signal order: **Gate**, **Pre FX 1–2**, **Capture**, **Cab / IR**, **Post FX 1–3**. Each card
shows the block's name, what's loaded and a short detail; the dot in its corner turns it on or off. Click a card to
edit it below. The **EXP** pill before IN opens the [expression pedal](#7-expression-pedal) panel and shows how many
assignments the preset has.

### Inspector

<img src="images/inspector-capture.png" alt="The Capture inspector: amp knobs Gain, Bass, Mid, Treble, Level and Capture volume, and the 25 capture slots 1A to 5E" width="1000">

Everything about the selected block: its on/off switch, its controls, and for Capture and Cab / IR the slots on the
pedal. The **Tempo** control at the top right belongs to the preset (see [Tempo](#8-tempo)).

### Status bar

<img src="images/statusbar.png" alt="The status bar: link LED and state, firmware, whether the preset matches the pedal, and Settings, Shortcuts and Support" width="1000">

The link LED and state (green when connected), the pedal's firmware, and whether the preset matches what's saved on
the pedal (as the pedal reports it). After a preset move whose read-back failed it says *Current preset unknown: Refresh
to read it* instead (see [Presets](#4-presets)). On the right: **Settings**, **Shortcuts** and **♥ Support**, which opens the project's Buy Me a Coffee page
in your browser. With [Developer tools](#advanced) on, the bar also shows the last message sent ("Sent: …"),
**Record** (session recording) and **Activity** (the protocol log, ⌘L).

### Help menu

**Help** has **Nano Cortex Editor Manual** (this manual, on GitHub), **GitHub Repository**, **Report an Issue**,
**Show Log File** and **Support the Project…**. The links open in your browser; **Show Log File** shows the app's
log file (`activity.log`) in Finder, to attach to a bug report. **Nano Cortex Editor → About Nano Cortex Editor** shows the
version and the same links.

## 4. Presets

**Switch** by clicking a preset in the list, with **⌘↑ / ⌘↓**, from the menu bar extra, or by clicking a footswitch
slot. If the current preset has unsaved edits, the app asks first, because the pedal drops edits when it loads another
preset:

<img src="images/switch-prompt.png" alt="Save changes to JP2C Lead? Switching presets discards edits that haven't been saved to the pedal. Cancel, Don't save, Save and switch" width="420">

**Save** (⌘S) writes the live sound into the current preset. It waits until your last edits are on the pedal; if one did not
arrive, nothing is saved, the editor reads the pedal again and says so.

**Save as…** (⇧⌘S) writes the current sound, including unsaved edits, into another slot under a new name, then
switches to it. The preset you started from keeps what it had. Pick a slot (empty ones are at the end) and press
**Save to preset N**:

<img src="images/save-as.png" alt="Save as a new preset: a name field and a grid of the 64 preset slots, with slot 25 selected" width="640">

**Rename** (header button, double-click the name, or the row's menu): at least 4 characters. The pedal renames the
stored preset immediately; no Save needed.

**Delete** (**Pedal → Delete Preset…** or the row's menu): the slot becomes empty. There is no undo; if you might want
it back, export it or use Save as… to copy it to a free slot first. An empty preset may still show the names of the capture and cab it once
had, switched off: that is what the pedal loads.

**Discard** (header button or **Pedal → Discard Edits…**) throws your unsaved edits away and reloads the preset as it
was last saved:

<img src="images/discard-sheet.png" alt="Discard edits to JP2C Lead? The preset reloads as it was last saved on the pedal. The unsaved edits are lost." width="420">

**Right-click a preset** for: **Load**, **Rename…**, **Save current sound here…** (or *over this preset…*, which
opens Save as with that slot picked), **Assign to footswitch IA / IB / IIA / IIB**, and **Delete…**.

**Reordering.** Drag a preset onto another row to move it there; the presets in between shift by one place (an
insert, not a swap). The row under the pointer shows a ⋮⋮ grip at its right end as a hint; you can drag by it or by
any other part of the row. It works with the filter on, too. With unsaved edits the editor asks first, as for a switch. After
the move it reads the preset list and the current preset back from the pedal, so what you see is the pedal's order. Until
both are in, a moment as a rule, nothing can be changed, saved or assigned. If the current preset can't be read, the header
shows **Preset ?** and that stays so until a read succeeds: the editor tries again by itself, or use **Refresh**, or pick a
preset. When the new list can't be read after moving, saving, renaming or deleting, the sidebar
says so and offers **Try again**; until then presets go by their numbers and can't be chosen, saved or renamed. Check your
footswitch assignments after moving presets. Reordering is off while a slot usage scan (**Usage…** in the Capture inspector) runs.

**Changes on the pedal itself** show up as you make them: turning a knob, switching an effect with a footswitch (or the
expression pedal's switch, or a MIDI CC over USB), or moving the expression pedal updates the knobs and lights in the
editor. Effect amounts the expression pedal controls are read back from the pedal while it moves.

### Export and import a preset

**File → Export Preset…** (⇧⌘E) saves the current preset, as it sounds now, as a `.nano-preset.json` file. The file names
the capture and the cab or IR; it never holds a capture file, an IR WAV or your pedal's serial number. The pedal can't
report the values of an effect that is switched off, so an effect whose values aren't known is marked as unread.

**File → Import Preset…** (⌘O) checks the file first and sends nothing if something is wrong with it. Then it applies the
preset to the one that is loaded, as **unsaved live edits**: listen, then **Save**, **Save as…** or **Discard**. If a capture
or cab isn't on your pedal, the editor says so and doesn't pick another. At the end it reads the pedal back and lists any
difference.

### Library

The **Library** tab (⌘2) keeps as many presets as you like on your computer, and works without a pedal. The files are in
`Documents/Nano Cortex Library`, which the Electron edition uses too (**Reveal in Finder** opens it).

- **Add presets** with **Import JSON…**, by dragging files or a folder onto the tab, or by extracting them from a backup.
  Capture files are refused. An IR WAV that comes with a preset file is kept beside it.
- **Organise** with folders, tags, favorites and notes; search, filter and sort. Notes, tags and folders stay on this
  computer and are not part of an exported file.
- **Preview** shows a preset's whole signal chain and settings. "Unread" means that the pedal didn't report a value.
- **Send to Pedal** shows what will happen (a louder preset, a missing capture or cab), then applies the preset to the loaded
  one as unsaved live edits. Nothing is stored on the pedal until you click **Save**.
- **Export JSON…** makes a file to share. **Delete** moves a preset to the library's `.trash` folder.

### Back up the pedal

**File → Back Up Pedal…** (⇧⌘B) reads all 64 presets and the footswitch and slot assignments into the Library, under
**Pedal Backups**. Save or discard your edits first. The editor turns **Mute Guitar Output** on (Outputs 1L/2R; USB playback
still sounds), steps through the presets that are in use, returns to the one you were on and sets the mute back. Don't
use the pedal meanwhile.

If a backup is interrupted, the output may still be muted: a banner says so and offers to set it back. Captures and IRs are
named in a backup, not copied, so keep your own IR files. Loading a preset can make the pedal link its cab to a slot again;
the sound stays the same.

### Restore a backup

**File → Restore from Backup…**, or **Restore…** on a backup in the Library. Restoring **overwrites presets on the pedal**, so
make a fresh backup first (**Back Up Current Pedal First** does it).

1. Pick a backup, then **Full Restore (64)** or **Selected Presets Only**.
2. Review what would change. Nothing has been written yet. For a capture or cab that isn't on the pedal, choose to keep the
   current one, skip those presets or turn the block off.
3. Check the options. Capture and cab slot assignments (a shared slot affects every preset that uses it) and expression
   pedal assignments are off unless you turn them on. **Clear pedal slots marked empty in backup** deletes the presets in them.
4. Tick the confirmation and start. The guitar output is muted while presets are written, saved and read back to compare.

A report at the end lists every preset and can be exported. If a restore stops halfway, a banner offers **Resume Remaining**
or **Restore Mute & Stop**.

## 5. Editing blocks

### Knobs

Every parameter is a knob. **Drag** up or down to turn it; hold **Shift** for fine control. With a knob focused, the
**arrow keys** step it. **Double-click** resets it to its default. **Click the value** under it to type an exact
number. Changes go to the pedal while you drag.

### Gate

The adaptive noise gate sits at the input, before everything else. Turn it on and set **Reduction** (0–100 %).
A preset saved in the official app can hold a gate value outside the range this editor knows. It then shows the pedal's
raw value ("raw 82") instead of a percentage; the preset plays as it is stored until you turn the knob.

### Pre FX and Post FX

<img src="images/inspector-effect.png" alt="The Pre FX 1 inspector with Green 808 picked, and its Overdrive, Tone and Level knobs" width="1000">

Click the effect field to pick a model from a searchable list (**None** empties the slot). Pre slots take drives,
compressors, wahs, EQ and pitch; Post FX 1 takes modulation and EQ/utility, Post FX 2 delays and EQ/utility,
Post FX 3 reverbs and EQ/utility. Right-click a chain card for **Bypass / Enable**, **Change effect…** and
**Clear slot**.

Each effect shows its parameters with controls suited to it: knobs, switches, menus and, for **Graphic 9**, a
nine-band fader bank. Its vertical faders adjust the 65 Hz through 16 kHz bands in 0.1 dB steps (drag, or click one
and use the arrow keys); double-click a fader to reset it to 0 dB, or click the value above it to type an exact gain
(Enter applies, Escape cancels). Its HPF, LPF and Output knobs sit under the bank.

The pedal doesn't report the values of an effect while it is off. An effect that is off therefore shows the values
last read for this preset, with a note that they may be stale; they are only shown, never sent back to the pedal as a
set. If nothing was read yet, the note says so: turn the effect on once to load its values. After a preset change,
effects that are on wait for the pedal's own values rather than showing saved ones.

### Capture

The **Amp** section has Gain, Bass, Mid, Treble, **Level** (**Device-wide** master output — the pedal's LEVEL knob, which
applies across all presets and is not saved per preset; exported preset files and current import/restore still include
and write amp level, pending hardware verification before changing import behavior) and **Capture volume** (per-preset
loudness, −24.0 to +12.0 dB, saved with the preset). Below, **Captures on the pedal**
lists the 25 capture slots, named **1A–5E** (bank and position). Click a slot to use it in this preset. A small
number on a slot tells how many presets use it, after a scan: **Usage…** switches through every preset to find out
(save or discard your edits first) and lists which presets each slot feeds and which slots are free.
A scan that stops early shows nothing, because a preset it missed may use any slot.

**Load from library…** opens the pedal's library, factory captures and your own:

<img src="images/library-picker.png" alt="The library picker: a search field, then factory captures, each with an amp-head or combo icon and a guitar or bass icon, and the author" width="366">

Each capture shows small icons for its device type (amp head, combo, pedal) and instrument (guitar, bass), then its
author. Pick one, then choose the slot it should go into. **Whatever is in that slot is replaced**, and every preset
that uses the slot plays the new capture.

**Info…** (right-click the Capture card or a capture slot) shows the capture's details (with
[Developer tools](#advanced) on, also its hash, with Copy). When a capture's description is only its Cortex Cloud ID,
Info shows **Open in Cortex Cloud** there instead, which opens the capture's page in the Cortex Cloud tab:

<img src="images/capture-info.png" alt="Capture 1B details: 5150 Lead by NeuralDSP, amp head, guitar, tags Lead and Demo" width="326">

### Cab / IR

<img src="images/inspector-cab.png" alt="The Cab / IR inspector: Level, High pass and Low pass knobs, the microphone and position pickers, the five cab slots, and From the library with a search box, factory cabs and your IRs, each with a ▶ button" width="1000">

**Tone**: Level, High pass and Low pass. A **?** on one of them means that the pedal doesn't report it (the cab is off, or
plays straight from the library): click it to type a value. **Microphone**: five mics and positions 1–6. Note that mic and position
are stored **in the cab slot itself**: changing them changes every preset that uses the slot, and no save is needed.
**Cabs and IRs on the pedal** lists the five cab slots; **Bypass cab** turns the cab off; **Load from library…** works
as for captures.

**From the library** lists the pedal's factory cabs and your IRs, with a search box. Click an item to choose a slot
for it. Its **▶** button auditions it: the pedal plays that IR without loading it into a slot (the row lights up and
the button turns into **■**, which stops it). While an IR is auditioned the microphone and position are locked.
Right-click an item for **Preview** and **Load into slot…**; your own IRs also have **Delete…**, which removes the IR
from the pedal after you confirm (there is no undo; the dialog says if one of the five slots holds that IR).
Saving or changing the preset stops an audition first; if the pedal doesn't confirm the stop, the action doesn't
happen and the app says so.

<img src="images/cab-library.png" alt="From the library: the search box, factory cabs with ▶ buttons, 412 V30 lit with ■ while it is auditioned, and one of your IRs" width="1000">

### Right-click menus

- **A preset row**: load, rename, save the current sound here, assign to a footswitch, delete.
- **A chain card**: bypass/enable, change or add an effect, clear the slot; on Capture and Cab, pick from the
  library and Info….
- **A capture or cab slot**: load into this preset, put a library item in this slot, Info….
- **A cab or IR under From the library**: Preview (or Stop preview), Load into slot…, and on your own IRs Delete….

## 6. Footswitches

In the pedal's 4-Preset mode, footswitches I and II with banks A and B call up four presets: **IA, IB, IIA, IIB**.
The **Footswitches** strip under the preset list shows each slot's preset number and name; the current one is
highlighted.

- **Click** a slot to load its preset.
- **Right-click → Assign current preset** puts the current preset on that switch.
- **Right-click → Assign…** opens a searchable list of all presets:

<img src="images/footswitch-picker.png" alt="Assigning footswitch IA: a search field and the list of presets, with the current one marked" width="306">

You can also right-click a preset row → **Assign to footswitch …**. Assigning makes the pedal reload the current
preset, which drops unsaved edits, so with edits the app asks *Save changes to …?* first. Presses on the pedal's
own footswitches show up in the app as they happen.

## 7. Expression pedal

Click the **EXP** pill at the start of the chain. The panel lists the current preset's assignments:

<img src="images/expression.png" alt="The expression pedal panel for preset 2: one Gain sweep with heel 0 % and toe 100 % and an Invert switch" width="1000">

- **Add assignment** and pick a target. **Sweeps** (gain, bass, mid, treble, level, the gate and the effects'
  amounts) follow the pedal from **heel** to **toe**; set both ends with the knobs, in the parameter's own units
  (dB for capture volume, % for the rest), and **Invert** to reverse it.
- **Switches** turn a block on or off: heel-toe with a delay, toggle with **latch** (each press toggles instead of
  holding), and invert.
- **Remove** deletes one assignment; **Clear all** deletes them all.

Edits are live on the pedal; **Save** (⌘S) keeps them in the preset. Plug the expression pedal into the Nano
Cortex's EXP/MIDI jack.

## 8. Tempo

<img src="images/tempo.png" alt="The Tempo control: minus, 96, plus, BPM, Tap and the Global | Preset switch" width="380">

Each preset has a tempo (for its delays and modulation). Change it with **− / +**, by **dragging** the TEMPO label
sideways, by clicking the number and **typing**, or with **Tap** (tap the beat; the preset gets the tempo when you
stop). The pedal follows while you change it; when you stop, the app writes it into the preset, which then counts as
edited: **Save** keeps it. The metronome can follow the preset tempo (see below).

**On NanOS 2.3.0** the range is the pedal's, 40–240 BPM, and a typed decimal (120.5) is kept. Next to **Tap** is the
pedal's tempo mode: **Preset** (each preset keeps its own tempo) or **Global** (one tempo for all presets). While the
pedal follows an external MIDI clock the tempo is read-only and the row says "Following MIDI clock".

## 9. Tuner

**Tuner** in the header or **⌘T**. Play a note: the note name shows above the meter, and it turns green when you're
within 3 cents. **Mute output** silences the pedal while you tune. **Done**, Esc, or a click outside closes it. If the
guitar input was muted (header **Mute**) when you opened the tuner, it is muted again when the tuner closes.

**Reference A4** is the pitch the tuner measures against: 440 Hz is concert pitch. Click − or +, or click the number,
type one and press Enter, to tune to another reference from 400 to 480 Hz (432 or 442, for example). The change applies
at once, and the editor shows the reference the pedal reports when it connects.

<img src="images/tuner.png" alt="The tuner overlay waiting for a note, with the Reference A4 field, the Mute output switch and Done" width="414">

## 10. Metronome

**Metronome** in the header or **⌘M** opens the overlay; **Space** starts and stops it. While it runs, the header
button shows ♩ and the tempo.

### Pedal (NanOS 2.3.0)

Connected to a Nano on NanOS 2.3.0, the overlay has two tabs and opens on **Pedal**: the Nano's own click, heard
through the pedal's outputs. Set the tempo (− / +, typing, **Tap tempo** or **T**) and the **Global | Preset** tempo
mode, switch the **Metronome** on and off (**Space**), and choose its **Volume** (−60 to +9 dB), **Sound** (Blip or
Digital), **Subdivision** (1/4, 1/8, 1/8T, 1/16) and **Time signature**. The pedal keeps clicking when you close the
overlay or change preset. It doesn't report these settings back, so the tab shows what the editor last sent, and
every tempo change sends them along (the pedal would otherwise fall back to its defaults). Nothing is sent until you
change something. **Computer** is the metronome described below. Only one of the two clicks at a
time: starting one stops the other.

<img src="images/metronome-pedal.png" alt="The metronome's Pedal tab: the Pedal | Computer tabs, 96 BPM with minus and plus, Global | Preset, Metronome on, Volume −12 dB, Sound Blip, Subdivision 1/8, Time signature 4/4, Tap tempo and the note that the pedal doesn't report these settings" width="535">

### Simple

Tempo (− / +, the slider, or type), beats per bar, **Tap tempo**, volume and output.

### Advanced

<img src="images/metronome-advanced.png" alt="The Advanced metronome in 7/8 with accents, eighth-note subdivision, 20 % swing, a one-bar count-in and the tempo trainer on" width="640">

- **Beats** 1–16 over a **note value** of 4, 8 or 16; **Pattern** picks common meters (e.g. 5/4 as 3+2,
  7/8 as 2+2+3). The tempo counts the note value: 7/8 at 120 is 120 eighths per minute.
- **Accents**: click a beat to cycle **accent → normal → soft → mute**. Muted beats still play their subdivisions,
  for off-beat practice.
- **Subdivision** None, 2, 3 or 4, with **Swing** (100 % = triplet feel).
- **Count-in** off, 1 or 2 bars.
- **Tempo trainer**: from the current tempo, **+N BPM every M bars** up to a target. Stop returns to the start tempo.
- **Gap trainer**: **play N bars, mute M bars**, repeat; the indicator keeps going through the silent bars.
- The numbers in the steppers are **typeable**: click, type, Enter (Esc cancels).
- **Levels…** sets the loudness of accents, main ticks and subdivisions:

<img src="images/metronome-levels.png" alt="Levels: Accent 100 %, Main ticks 70 %, Subdivisions 50 %; soft beats play at 45 % of the main level" width="356">

The default mix is Accent 100 %, Main ticks 85 % and Subdivisions 65 % (soft beats play at 45 % of the main level);
your saved overrides are kept. Synthesized subdivisions play a major third higher than the main beat with no extra
hidden attenuation behind the slider.

**Follow the preset tempo** (in [Settings → Metronome](#metronome)): while a pedal is connected the metronome shows
and follows the preset's tempo, and changing the metronome's tempo writes it to the preset (Save keeps it). The
overlay then shows *♩ follows preset*.

## 11. Cortex Cloud

The **Cortex Cloud** tab (⌘3) shows the Cortex Cloud website inside the app. Sign in on the site's own page with your
Neural DSP account; the app keeps the session. Your Mac's password autofill works there. Links outside Cortex Cloud
open in your browser.

<img src="images/cloud-toolbar.png" alt="The Cortex Cloud toolbar: back, forward, reload, Home, IRs, Send to Nano Cortex, Live Preview, IR: On, the more menu, and Sign out" width="1000">

The toolbar has **back**, **forward**, **reload**, **Home**, **IRs**, **Send to Nano Cortex**, **Live Preview**,
**IR: On / Off**, a **⋯** menu and **Sign out**.

To put a capture on the pedal:

1. Connect the pedal (in the Editor tab).
2. In Cortex Cloud, open a capture's page. **Send to Nano Cortex** lights up.
3. Click it, check the name and size, and click **Send**. The capture streams over Bluetooth (a few seconds) into the
   pedal's library; none of your presets change.
4. The app offers to load it into a slot now (**Choose a slot**) or **Later** (Capture → Load from library…).

Nano presets on Cortex Cloud are Quad Cortex presets and can't be sent.

**Live Preview.** On a capture's page, **Live Preview** plays the capture on the pedal without storing it anywhere:
no slot or library item changes. **Stop Preview** ends it. **IR: On / Off** next to it switches the cab / IR of the
current preset, to hear the capture with or without it. A preview keeps running while you browse; anything that saves
or changes the preset (Save, switching presets, Discard, Rename, …) stops it first, and if the pedal doesn't confirm
the stop, that action doesn't happen. Quitting the app stops a preview too (it waits at most 1.5 seconds for the
pedal). The pedal must be connected (the button is grey otherwise); while a preview plays, Send to Nano Cortex waits.

**Sending an IR to the pedal.** Open your profile's **Impulse Responses** list (**IRs** in the toolbar). The app adds
**Send to Nano** beside each IR. Click it, confirm in the Editor, and the app sends the WAV to the pedal's IR library
over Bluetooth. It does not change a preset slot. After the pedal accepts the IR, the editor reads the library again,
so it appears under **From the library** (Cab / IR inspector), and the button reads **On Nano**. An IR that is already
on the pedal (same name) isn't sent again. Only WAV files up to 1 MB in PCM or float format, mono or stereo, are
sent. If something goes wrong the button reads **Retry** (its tooltip says why); nothing is retried by itself.

Only one transfer to the pedal runs at a time (a capture, an IR or a preview): while one is going, another one
doesn't start and the app says so; try again when the first has finished.

## 12. Settings

**⌘,** or **Settings** in the status bar.

### Appearance

<img src="images/settings-appearance.png" alt="Settings, Appearance: seven accent colours with Blue selected, and the Dock icon follows the accent switch with a preview" width="560">

**Accent colour**: purple, teal, green, orange, yellow, red or blue (the default). It colours primary buttons, the
selected preset, focus rings, sliders and the beat indicator, live. **Dock icon follows the accent** recolours the LED
ring of the Dock icon and the header mark; off, the app uses its own blue icon. After you quit, the Dock shows the
app's built-in blue icon.

### Metronome

<img src="images/settings-metronome.png" alt="Settings, Metronome: opens in Simple or Advanced, output, volume, default tempo, follow the preset tempo, beats, advanced pattern, subdivision, count-in, levels, and the sounds: Accent on a custom sample (Clave.wav) with Reset, Main beat and Subdivision on Click" width="560">

**Opens in** Simple or Advanced, **Output** (any audio device; System default follows macOS), **Volume**, **Default
tempo** (the overlay changes the tempo for the session only), **Follow the preset tempo**, beats for Simple, the
Advanced pattern, subdivision, count-in, **Levels**, and the **Sounds** of the **Accent**, **Main beat** and
**Subdivision**: Click, Woodblock, Low Woodblock, Warm Click, Tick, Beep or Cowbell (▶ plays one, **Preview** a bar).
Built-in transient sounds are gently soft-limited and peak-normalized to 0.98 for louder playback without clipping;
Beep stays un-distorted with a softer peak (0.78). **Custom sample…** uses
your own WAV, AIFF, CAF, MP3, M4A or FLAC file instead (up to 5 MB; the first 2 seconds play); the app keeps a copy
(in `~/Library/Application Support/com.community.nanocortex/Metronome Sounds`), and **Reset** goes back to the
built-in sound.

### Connection

<img src="images/settings-connection.png" alt="Settings, Connection: connect to the last pedal at launch, the remembered pedal and Forget the remembered pedal" width="560">

**Connect to the last pedal at launch** (on by default) and the **remembered pedal**. **Forget the remembered pedal**
disconnects and makes the next Connect scan for a pedal again.

### Device

<img src="images/settings-device.png" alt="Settings, Device: the pedal's name, firmware and serial, LED brightness 60 % and USB playback volume −6.0 dB, and Monitoring with the Mute Input and Mute Outputs 1L/2R switches" width="560">

Global settings of the pedal, read when you open the page: **About** (name, firmware build, serial), **LED
brightness** (in %) and **USB playback volume** (−20 to 0 dB, typeable) for audio from the computer over USB. They
apply on the pedal right away, not per preset. **Read again** re-reads them. With [Developer tools](#advanced) on,
About also shows the pedal's hash, and **Raw settings** shows the other values the pedal reports, read-only.

<a id="monitoring"></a>**Monitoring**: **Mute Input** mutes the guitar input (USB audio still plays) and **Mute
Outputs 1L/2R** mutes the processed sound at the outputs. Also global, and nothing to save. The header's **Mute**
button is the same switch as **Mute Input**; it is read from the pedal when you connect. If the pedal doesn't take a
change, the switch goes back and the page says so.

### Advanced

<img src="images/settings-advanced.png" alt="Settings, Advanced: Check for updates automatically, on, and the Developer tools switch, off" width="560">

**Check for updates automatically** (on by default): see [Updates](#updates).

**Developer tools** (off by default) shows the Activity log, session recording and protocol details, for
troubleshooting and development: **Record** and **Activity** in the status bar, **⌘L** and **View → Activity Log**,
the "Sent: …" text in the status bar, the pedal's hash and **Raw settings** on the Device page, and the hash in a
capture's **Info…**. It takes effect right away; turning it off closes the Activity drawer and ends a recording in
progress (the recording is saved to the default folder). With it on, this page also has **Show the Activity drawer
at launch** and the **Activity log file** with **Reveal in Finder**. (The *Dev remote* row only appears in debug
builds made from source.)

The log file (`~/Library/Logs/Nano Cortex Editor/activity.log`) is written whether Developer tools are on or not, so
a bug report can include it (**Help → Show Log File**). It is capped: past about 2 MB it moves to `activity.1.log`
and a new one starts, so at most two files are kept.

### About

<img src="images/settings-about.png" alt="Settings, About: the app icon, name, version and Made by AJs Creations; links to the GitHub repository, the manual, the cross-platform edition and Buy me a coffee; the trademark note and the MIT license" width="560">

The app's version and who made it, with links to the **GitHub repository**, this **Manual**, the **cross-platform
edition** (macOS, Windows and Linux) and **Buy me a coffee**. They open in your browser.

## 13. Session recording and the Activity log

Both need **Developer tools** (Settings → [Advanced](#advanced)).

**Activity** in the status bar (or **⌘L**, or **View → Activity Log**) opens the protocol log under the editor: every
message sent (TX) and received (RX), with times. The same lines go to the log file above, so you can `tail -f` it.

<img src="images/activity-log.png" alt="The Activity drawer listing sent messages such as Pre FX 1 param refresh, Library content request and Tuner on, with timestamps" width="1000">

*The Activity drawer, with Developer tools on.*

**Record** in the status bar captures every Bluetooth packet in both directions, with timestamps and the log lines.
The button reads *Recording N* in red while it runs; click it again to save the JSON file (by default in
`~/Documents/Nano Cortex Editor`). Recordings help when reporting a bug or decoding a feature. **They contain your
pedal's data** (preset and capture names, the serial), so check what you share.

## 14. Keyboard shortcuts

Press **?** (when no text field has focus) or **View → Keyboard Shortcuts** for this list in the app:

| Keys | Action |
|---|---|
| ⌘S | Save to the current preset |
| ⇧⌘S | Save as a new preset, in another slot |
| ⇧⌘E | Export the current preset to a JSON file |
| ⌘O | Import a preset JSON file as unsaved live edits |
| ⇧⌘B | Back up all 64 presets (muted) |
| ⌘, | Settings: accent colour, metronome sounds, connection |
| ⌘↑ / ⌘↓ | Previous / next preset |
| Pedal menu | Rename, Discard Edits…, Delete Preset…, Demo mode |
| Right-click | A preset: load, rename, save here, delete. A node: bypass, change effect, clear. A slot: load, put a library item here |
| ⇧⌘R | Re-read everything from the pedal |
| ⌘K | Connect or disconnect |
| ⌘1 / ⌘2 / ⌘3 | Editor / Library / Cortex Cloud |
| ⌘L | Show Bluetooth activity (Developer tools) |
| Record | In the status bar: record every packet, then save it as JSON (Developer tools) |
| ⌘T | Tuner (Esc closes it) |
| ⌘M | Metronome (Space starts and stops it) |
| ? | This list (Esc closes any sheet or overlay) |
| Drag, arrows | Adjust a knob. Hold Shift for fine control |
| Double-click a knob | Reset it |
| Click a value | Type an exact value |

<img src="images/shortcuts.png" alt="The Keyboard shortcuts sheet" width="520">

**Full manual…** at the bottom of the sheet opens this manual in your browser.

## 15. Menu bar extra

A waveform icon in the menu bar (filled while connected) gives you the pedal without the window: the link state, the
current preset (• when edited) with **Previous preset** and **Next preset**, **Tuner**, **Start / Stop metronome**
at the current tempo, **Show Nano Cortex Editor** and **Quit**. With no pedal connected it offers **Connect**.

## 16. Troubleshooting

**"Nano Cortex Editor can't be opened" / "Apple could not verify…" / "is damaged".** Current releases are signed
and notarised, so this means an older unsigned copy or an incomplete download. Delete the app, download the zip
again from the [Releases page](https://github.com/AJs-Creations/nano-cortex-editor-mac/releases/latest), unzip it in
Finder and move it to Applications. (Right-click → Open no longer gets past this on macOS 15 and later, so don't
rely on it.)

**Connect keeps scanning and never finds the pedal.**
- Hold **EXIT + CAPTURE** on the pedal until the Gain ring lights (needed after every power-up).
- Quit the Cortex Cloud phone app, or turn off the phone's Bluetooth: the pedal takes one connection.
- Check **System Settings → Privacy & Security → Bluetooth**: Nano Cortex Editor must be allowed.
- Turn the Mac's Bluetooth off and on, then Connect again.

**It connected before, now it says "Waiting for …".** The app is waiting for the remembered pedal. Power the pedal
up and press EXIT + CAPTURE; it reattaches by itself. **Stop waiting** cancels. The same happens when the Mac sleeps
with the pedal connected: after waking, the app reconnects and reads the pedal again.

**"… isn't a Nano Cortex" or "didn't finish setting up".** The app remembers a device only after it has found the
Nano Cortex's editor service on it. A device without that service is forgotten (if it was remembered) and skipped
until you quit the app: hold EXIT + CAPTURE on the pedal and click **Connect** to look for it. If the pedal connects
but doesn't finish setting up within 10 seconds, the app stops and keeps it remembered: move closer, close the phone
app and connect again.

**My edits disappeared.** Edits are live but not stored until you **Save**. Switching presets, assigning a footswitch
or Discard reloads the stored preset. With edits pending, the app asks before switching.

**A cab mic change affected other presets.** That's how the pedal works: mic and position belong to the cab slot.

**Send to Nano Cortex stays grey.** Open a capture's own page in Cortex Cloud (not a list or a preset), and connect
the pedal first. While a Live Preview plays, stop it first.

**No Send to Nano buttons on my IRs.** They appear on your profile's Impulse Responses list (**IRs** in the toolbar)
once you're signed in. If Cortex Cloud changes that page, the buttons may not appear until the app is updated; the
site itself keeps working.

**"The pedal did not confirm stopping the preview, so … did not happen."** An audition (Live Preview, or ▶ in From the
library) is still playing as far as the app knows. Click **Stop Preview** or **■** and try again; if the pedal keeps
not answering, disconnect and connect again.

**The metronome is silent or on the wrong device.** Check the volume in the overlay and **Output** (Settings →
Metronome).

**Something else looks wrong.** Choose **Help → Show Log File** and attach `activity.log` to your bug report (it
lists what the app sent and received; check it for anything you don't want to share). To watch the log live, turn on
**Developer tools** (Settings → Advanced) and open **Activity** (⌘L); a **Record**ing of the problem helps too.

## 17. FAQ

**Is this an official Neural DSP app?** No. It's an independent, unofficial project, not affiliated with or endorsed
by Neural DSP.

**Can it damage my pedal or lose my presets?** It sends the same messages as the official app, and nothing is stored
until you Save, rename, delete, or confirm a restore. Delete, Save as, and confirmed restore write presets to the pedal
and overwrite slots. [Back up the pedal](#back-up-the-pedal) before experimenting.

**Does it work over USB?** No. Over USB the pedal only accepts MIDI program and control changes and sends nothing
back, so editing needs Bluetooth.

**Can I use it and the phone app at the same time?** No, the pedal accepts one Bluetooth connection.

**Which firmware?** Tested with 2.3.0.

**Footswitch, expression and Device settings: are they safe?** They were decoded from the official app's traffic and
are byte-identical to it in our tests, but they're new in 1.0 and still awaiting confirmation on more pedals. Report
anything odd.

**Mac, Windows or Linux edition?** On a Mac, this one. The
[cross-platform edition](https://github.com/AJs-Creations/nano-cortex-editor) has the same features for Windows and
Linux (and macOS).

**Where are my settings?** In the app's preferences (`com.community.nanocortex`); the Cortex Cloud login lives in the
app's web data. Deleting the app keeps both.

**Can I support the project?** It's free. If it saves you time, you can
[buy me a coffee](https://buymeacoffee.com/ajscreations).

## 18. AI assistants

With **AI assistants** turned on, an assistant app on this computer can read your pedal and build tones for you as
live edits, the same as turning the knobs yourself. You talk to it in plain words:

- "Make me a Tim Henson style clean from what's on my pedal."
- "Something like John Mayer's Gravity tone, but darker."
- "Less gain, and a bit more delay mix." · "Try the other cab."

The assistant looks at the current preset, the captures and cabs in your slots and library, and the effects each slot
can take. It proposes a tone and explains its choices. Then it switches to an empty preset and builds the tone there,
starting quiet, and you listen and keep adjusting by talking (it asks before making it louder). When you like it, it
asks to **Save** that preset and **Rename** it, and you confirm each in the editor.
Examples name artists only to describe a style: no artist and no one at Neural DSP is involved.

**What it can and can't do** (37 tools)

- **Read**: presets, the current preset's whole chain, capture and cab/IR slots, the pedal's library, every effect and
  its ranges, footswitches, tempo, and the presets in your [Library](#library) (also without a pedal).
- **Live edits, freely**: amp knobs and capture volume, which capture and cab slot the preset plays, effects and their
  parameters, gate, cab level and filters, tempo, auditioning a cab, and Discard. These are the same as your own
  edits: nothing is stored until you save.
- **Preset files**: it can export the current preset, check a preset file, and add a preset to your Library as a new entry;
  it never overwrites one there and never stores capture or IR files. Importing a preset asks you in the editor first, and
  then makes unsaved live edits only.
- **Only after your click in the editor**: importing a preset, Save, Save as, Rename, loading a capture or cab into a slot (that changes
  the slot for every preset using it), the cab's mic and position, footswitch assignments, and sending a Cortex Cloud
  capture to the pedal. The editor comes to the front and shows its own dialog, starting with "Asked by Claude Code."
  (or whichever assistant asked). Cancel means nothing is stored.
- **Volume limits**: the assistant can raise the level, the capture volume and the cab level only in small steps per
  change (and not above +6 dB), so a mistake can't jump the volume. You can still go higher yourself.
- **Effects start quiet.** When an assistant picks an effect model or switches an effect on, the effect's level
  controls in dB (Output, Level, Volume and similar) start at 0 dB at most. A value the assistant sets itself is raised
  in steps from there. A model can come back with a high stored level, and this keeps it from jumping the volume.
- Assistants are told to build a new tone in an empty preset, never on one of your own presets, to start quiet
  (capture volume about −10 dB, a moderate amp level) and to ask before making it louder.
- **Presets**: it can't switch presets while the current one has unsaved edits; it asks you to save or discard first.
- **Cortex Cloud**: it can search Neural Captures with your signed-in **Cortex Cloud** tab, open a capture's page,
  start a **Live Preview** (nothing is stored) and offer to send a capture (with the usual confirmation). If you aren't
  signed in, it tells you to sign in in the Cloud tab.
- It can't run programs, read or write files outside the Library folder, or send anything to the pedal outside these actions.

**Which assistants work**

Any assistant app that runs on this computer and supports MCP (the Model Context Protocol): Claude Code, Claude
Desktop, Codex (the command line and the IDE extension) and the ChatGPT desktop app through Codex, Cursor, VS Code with
Copilot, Zed, LM Studio and others. **ChatGPT on the web, claude.ai in a browser and phone apps don't work**: they can
only reach servers on the internet, and putting the pedal on the internet isn't offered.

**Turn it on**

1. Open **Settings → Advanced** and turn on **AI assistants** (off by default; while it is off the editor shows no AI
   options at all and no assistant can connect). This is the only AI setting.
2. Set up your assistant once (below).
3. Keep the editor open while you use the assistant. It may be minimised or hidden, but it has to run: the assistant
   never opens it. When the editor is closed or the switch is off, the assistant is told "Open Nano Cortex Editor and
   turn on Settings → AI assistants".

While an assistant is connected, the status bar shows **Assistant connected** (hover for its name; it is only an
indicator). The status line under the switch says who is connected. Every action shows up in the Activity log as
"Assistant: …". A confirmation dialog an assistant opened closes by itself, as cancelled, if nobody answers it within
9 minutes (the assistant has given up by then), and when that assistant disconnects.

**Set up your assistant**

With the switch on, Settings → Advanced shows two buttons for the desktop apps:

- **Add to Claude Desktop…**: shows the entry it will add to Claude Desktop's settings file and asks first; your other
  entries stay as they are, and the old file is kept as a backup. Restart Claude Desktop afterwards. Each release on
  GitHub also has a `nano-cortex-<version>.mcpb` file: open it to install the same thing through Claude Desktop's own
  installer (it works with either edition of the editor). **Coming from 1.3.x, replace the old bundle with
  `nano-cortex-1.4.0.mcpb`:** older bundles can't connect to this version.
- **Add to ChatGPT…**: the ChatGPT desktop app reads its MCP servers from Codex's settings file,
  `~/.codex/config.toml`. The editor shows the `[mcp_servers.nano-cortex]` table it will add at the end of that file
  and asks first; the rest of the file stays as it is, the old file is kept as a backup, and if the file already has a
  `nano-cortex` entry nothing changes. Restart the ChatGPT app afterwards. (Codex on the command line reads the same
  file, so it works there too.)

Then start a new chat and ask, for example, "What's on my Nano Cortex?". In the ChatGPT app, use a chat in the **Work**
tab (or Codex); the plain **Chat** tab can't use local tools yet (an OpenAI bug, openai/codex#38162).

**Other assistants (for technical users)**

Any MCP assistant that runs on this computer can use the editor's helper. It speaks MCP over stdio:

- command: `/Applications/Nano Cortex Editor.app/Contents/Helpers/nano-cortex-mcp` (adjust the path if the app is
  somewhere else)
- arguments: none · environment: none

Examples:

- **Claude Code**: `claude mcp add -s user nano-cortex -- "/Applications/Nano Cortex Editor.app/Contents/Helpers/nano-cortex-mcp"`
- **Codex**: `codex mcp add nano-cortex -- "/Applications/Nano Cortex Editor.app/Contents/Helpers/nano-cortex-mcp"`
- **Cursor, VS Code, Zed and others** take the usual JSON entry in their MCP settings:

  ```json
  {"mcpServers": {"nano-cortex": {"command": "/Applications/Nano Cortex Editor.app/Contents/Helpers/nano-cortex-mcp"}}}
  ```

Official guides: [Claude Code](https://code.claude.com/docs/en/mcp) ·
[Codex](https://developers.openai.com/codex/mcp) ·
[Claude Desktop](https://modelcontextprotocol.io/docs/develop/connect-local-servers) ·
[Cursor](https://cursor.com/docs/context/mcp) ·
[VS Code](https://code.visualstudio.com/docs/copilot/customization/mcp-servers)

**Privacy**

The assistant and the editor talk only on this computer, through a private connection that only your user account can
open. What the assistant learns (preset, capture and cab names, settings) goes into your chat, so it reaches the
assistant's provider like anything else you type there. No password or key is written into the assistant's settings.

**If something doesn't work**

- *"Nano Cortex Editor is not running, or AI assistants are off."*: open the editor and turn on the switch.
- *"The editor is not connected to a Nano Cortex."*: connect the pedal in the editor first.
- *"Another Nano Cortex Editor is already serving AI assistants."* (in Settings): the other edition of the editor is
  open with AI assistants on. Quit it, or turn its switch off; this one takes over within a few seconds.
- *"This assistant's setup is from another version of Nano Cortex Editor."*: restart the assistant app. If you installed the
  `.mcpb` bundle, replace it with the one from this version's release page. Otherwise remove the old `nano-cortex` entry from
  the assistant's settings and add it again (the buttons in Settings → Advanced, or the lines above).
- The assistant doesn't list the Nano Cortex tools: restart the assistant app after adding the entry.
- *"The assistant's request expired before you answered, so nothing was done."*: a dialog waited more than 9 minutes;
  ask the assistant again.

## 19. Trademarks

Neural DSP and Nano Cortex are trademarks of Neural DSP Technologies Oy; this project is not affiliated with or
endorsed by Neural DSP. Quad Cortex, Neural Capture and Cortex Cloud are also trademarks of Neural DSP Technologies
Oy and are named only to describe compatibility. The app contains no Neural DSP logos or artwork.
