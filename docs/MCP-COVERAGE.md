# MCP Tool Coverage Matrix

Maps editor actions in Nano Cortex Editor (contract v2, `mcp/tools.json`) to their MCP tools, confirmation rules, and intentional omissions. Both the native macOS edition and the cross-platform Electron edition implement this exact 37-tool contract (`mcp/PROTOCOL.md`, `DECISIONS.md` #44–#45).

## Covered Actions (37 tools)

### Read & Inspection (7 tools)

| UI / Editor Capability | MCP Tool | Kind | Pedal Required | Notes |
|---|---|---|---|---|
| Connection, firmware, loaded preset, audition & Cloud sign-in status | `get_status` | `read` | No | Always answers even when disconnected. |
| Current preset chain (amp, capture, cab, gate, 5 FX, tempo, dirty flag) | `get_current_preset` | `read` | Yes | Waits for a loading preset to settle. |
| Preset sidebar list (1–64, empty flags) & footswitch mapping (IA–IIB) | `list_presets` | `read` | Yes | Waits for settled list/footswitch state. |
| Capture or Cab/IR slots & pedal library browser (with filters) | `list_library` | `read` | Yes | `kind: "capture"` or `"cab"`. |
| Effect model catalog & parameter units/ranges per slot | `list_effects` | `read` | Yes | Optional `slot` filter (`pre1`…`post3`). |
| Slot usage scan (which presets use each capture / cab slot) | `get_slot_usage` | `read` | Yes | `scan: true` sweeps all 64 presets (refused with unsaved edits). |
| Export current preset to open `nano-preset` JSON (`File → Export Preset…`) | `export_current_preset` | `read` | Yes | References only (no capture/IR blobs or serials); never queries off-FX. |

### Live Tone & Preset Editing (13 tools)

| UI / Editor Capability | MCP Tool | Kind | Pedal Required | Notes |
|---|---|---|---|---|
| Multi-block tone build (capture/cab slots, amp, gate, cab tone, FX) | `apply_tone` | `live` | Yes | Atomic pre-check; loudness limits enforced; reads back state. |
| Amp knobs (`gain`, `bass`, `mid`, `treble`, `level`) & capture `volume_db` | `set_amp` | `live` | Yes | Loudness step/max limits (`+2` level, `+6 dB` cap vol, max `+6 dB`). |
| Choose effect model or toggle slot bypass | `set_effect` | `live` | Yes | New/enabled FX dB level controls start ≤ 0 dB (`DECISIONS.md` #49). |
| Adjust a single effect parameter by name in native units | `set_effect_param` | `live` | Yes | Level/volume params capped at +25% of range per call. |
| Noise gate on/off & reduction (%) | `set_gate` | `live` | Yes | Live edit only. |
| Cab/IR level (dB), high-pass (Hz), low-pass (Hz) | `set_cab_tone` | `live` | Yes | Loudness step/max (`+6 dB` per call, max `+6 dB`). |
| Select capture slot for current preset (or bypass capture) | `use_capture_slot` | `live` | Yes | Does not modify slot contents. |
| Select cab/IR slot for current preset (or bypass cab) | `use_cab_slot` | `live` | Yes | Does not modify slot contents. |
| Preset tempo (BPM) | `set_tempo` | `live` | Yes | Enforces firmware range (40–240 on 2.3+, 30–300 earlier). |
| Switch loaded preset (`1`–`64`) | `select_preset` | `live` | Yes | Refused while current preset has unsaved edits. |
| Discard unsaved edits (`Pedal → Discard Edits…`) | `discard_edits` | `live` (`destructive: true`) | Yes | **Known follow-up:** runs immediately without an editor confirmation dialog (see note below). |
| Audition factory cab or user IR from pedal library (`▶`) | `preview_cab` | `live` | Yes | Temporary audition; nothing stored. |
| Stop cab preview or Cortex Cloud Live Preview (`■` / Stop Preview) | `stop_preview` | `live` | Yes | Stops active audition and re-reads state. |

### Cortex Cloud (4 tools)

| UI / Editor Capability | MCP Tool | Kind | Pedal Required | Notes |
|---|---|---|---|---|
| Search Neural Captures in signed-in Cortex Cloud tab | `cloud_search` | `cloud` | No | Uses the user's signed-in Cloud tab session; read-only. |
| Open a capture page in the Cortex Cloud tab | `cloud_open` | `cloud` | No | UI navigation only; nothing sent to the pedal. |
| Start Cortex Cloud Live Preview on pedal | `cloud_preview` | `cloud` | Yes | Temporary audition; nothing stored. |
| Send a Cortex Cloud capture to pedal library (`Send to Nano Cortex`) | `cloud_send` | `confirm` | Yes | Opens the editor's Send confirmation sheet; waits for user click. |

### Confirmed Pedal Storage & Preset Import (8 tools)

| UI / Editor Capability | MCP Tool | Kind | Pedal Required | Notes |
|---|---|---|---|---|
| Save unsaved edits to current preset (`⌘S`) | `save` | `confirm` | Yes | Editor confirmation dialog; refused when clean. |
| Save as new/other preset (`⇧⌘S`) | `save_as` | `confirm` | Yes | Opens editor's Save As dialog prefilled; user can edit & click. |
| Rename current preset | `rename` | `confirm` | Yes | Opens editor's Rename dialog prefilled; user clicks Rename. |
| Load library capture into a shared capture slot | `load_capture_into_slot` | `confirm` | Yes | Editor dialog names slot and current occupant (shared across presets). |
| Load library cab/IR into a shared cab/IR slot | `load_cab_into_slot` | `confirm` | Yes | Editor dialog names slot and current occupant (shared across presets). |
| Change factory cab mic & position (1–6) | `set_cab_mic` | `confirm` | Yes | Editor dialog (stored in shared cab slot, affects all presets using it). |
| Assign preset to footswitch (`IA`, `IB`, `IIA`, `IIB`) | `assign_footswitch` | `confirm` | Yes | Editor confirmation dialog (chains unsaved-edits prompt if dirty). |
| Import `nano-preset` JSON or library preset (`File → Import Preset…`) | `import_preset` | `confirm` | Yes | Editor confirmation summary; applies as **unsaved live edits only**, never saves to flash, never mutates shared cab slots, `apply_expression` defaults `false`. |

### Local Preset Library & Offline Inspection (5 tools)

| UI / Editor Capability | MCP Tool | Kind | Pedal Required | Notes |
|---|---|---|---|---|
| Validate/summarize a `nano-preset` JSON or local library preset | `inspect_preset` | `read` | No | Works offline; adds `pedal_check` when a pedal is connected. |
| Browse presets in managed `Nano Cortex Library` (`Library` tab) | `list_library_presets` | `read` | No | Paginated summaries; opaque `library_id` (`p_<8hex>`). |
| Read full preset JSON & sidecar metadata (tags, folder, favorite, notes) | `get_library_preset` | `read` | No | Opaque `library_id`; optional `include_raw`. |
| Search/filter local library by text, tag, folder, capture, cab, FX, source, favorite | `search_library_presets` | `read` | No | Works offline without a pedal. |
| Add inline preset JSON or current pedal preset into managed local library | `save_preset_to_library` | `live` | Only if `from_current: true` | Append-only new entry (never overwrites existing entries; strips `cab.wav`; never stores capture/IR binaries). |

> **Known follow-up (`discard_edits`):** `discard_edits` is currently declared `kind: "live"` with `destructive: true` in `mcp/tools.json`, so it reloads the saved preset immediately without opening a confirmation dialog in the editor (it can discard the user's own unsaved tweaks). Whether to promote `discard_edits` to `kind: "confirm"` with an editor dialog is tracked as a follow-up candidate for a future shared MCP contract revision (not changed in 1.4.x to preserve contract v2 parity).

## Intentional Omissions

The following pedal/editor actions are deliberately **not** exposed to AI assistants:

| UI Action | Reason Omitted |
|---|---|
| **Delete preset** (`Pedal → Delete Preset…`) | Irreversibly erases a stored preset slot on the pedal. Destructive flash deletions without undo stay strictly manual in the UI. |
| **Move / reorder preset** (preset list drag-and-drop) | Shifts preset numbering across slots and can invalidate user/footswitch expectations; kept direct-manipulation only so the user sees the new layout. |
| **Back up pedal** (`File → Back Up Pedal…`) | Multi-minute muted sweep across all 64 presets with output mute/unmute guards and an interrupted-backup recovery journal; requires interactive preflight and user supervision. |
| **Restore from backup** (`File → Restore from Backup…`) | Bulk destructive write/delete across up to 64 presets, shared slots, and footswitches with dry-run diff, muted safety, and recovery journal; intentionally user-driven only. |
| **Mute input / outputs** (`Settings → Device` monitoring mutes) | Direct audio routing/mute switches; kept manual so an assistant cannot unexpectedly silence or unmute live output. |
| **Delete user IR** (`Cab / IR → From the library → Delete`) | Irreversibly removes a user IR from the pedal's library (impacting every preset referencing it); strictly user-only in the UI. |

*(Non-tone utility controls — Tuner, Metronome, Device settings such as LED brightness and USB level, Expression pedal mapping UI, Cloud IR upload, Activity log / Recording, and App settings / Updates — are likewise outside the assistant's tone-building and preset-library scope.)*
