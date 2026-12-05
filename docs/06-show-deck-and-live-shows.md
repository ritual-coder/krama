# 06 — Show Deck, Timeline & Live Shows

Krama is engineered for live concerts, club visuals, theatre cueing, and unattended gallery installations — combining a multi-layer **Show Deck**, a **Cue Stack**, a **Bezier Timeline**, a customizable **Control Surface**, **external clock sync**, GPU **recording**, and **Show Mode** safety locks.

---

## 1. Show Deck (`⌘4`) & Mix Compositor (`⇧⌘M`)

Open the **Show Deck** dock along the bottom of the canvas with **`⌘4`** (or toolbar **Deck**).
- Organizes videos, images, and shaders into a multi-layer × multi-column clip matrix.
- Supports **beat-quantized launch** (`free`, `beat`, `bar`), **autopilot** clip advancement, per-layer **opacity**, **blend modes**, **solo**, and a **Preview / Program crossfader** (with blind preview before hitting **Take**).

### Example: Driving the Show Deck & Mix Node via CLI
```bash
# Assign files to Layer 1 / Columns 1 & 2
krm deck assign 0 0 examples/plasma.glsl
krm deck assign 0 1 examples/rings.metal

# Trigger column 1 quantized to the next bar
krm deck launch 0 0

# Crossfade smoothly from A to B and send Program to Output
krm deck crossfade 0.5
krm deck output

# Or create a standalone multi-layer MixNode compositor (Shift+Cmd+M)
krm mix stage_mix
krm connect plasma.glsl stage_mix:layer0
krm connect rings.metal stage_mix:layer1
```

---

## 2. Cue Stack & Timed Crossfades

Capture snapshots of any set of parameters across your entire studio and transition smoothly between looks with **Space** (when Show Deck is focused) or `krm cue`.

```bash
# Capture the current look as Cue 1 with a 2.5-second crossfade
krm cue capture "Intro Calm" --fade 2.5

# Tweak parameters, then capture Cue 2
krm edit plasma.glsl scale 16
krm edit plasma.glsl warm "#FB083E"
krm cue capture "Drop Neon" --fade 0.5

# List cues and step through them
krm cue list
krm cue go 0
krm cue next
krm cue prev

# Auto-follow Cue 2 when master clock reaches 42.5 seconds
krm cue autofollow 1 /time/master/seconds 42.5
```

---

## 3. Interactive Bezier Timeline

Inside the Show Deck dock (or via `krm timeline`), animate any node parameter over time with smooth Bezier keyframe curves, **Bus Trigger Wait Gates**, and **live gesture recording**:

```bash
# Open the Timeline panel and set a 30-second looping sequence
krm timeline open
krm timeline duration 30
krm timeline loop true

# Add a track and drop keyframes on plasma.glsl scale
krm timeline add-track /node/plasma.glsl/scale
krm timeline keyframe /node/plasma.glsl/scale 0.0 4.0
krm timeline keyframe /node/plasma.glsl/scale 15.0 18.0
krm timeline keyframe /node/plasma.glsl/scale 30.0 4.0

# Play, pause, seek, or arm live knob recording
krm timeline play
krm timeline seek 7.5
krm timeline arm /node/plasma.glsl/scale
krm timeline record on
```

---

## 4. Control Surface (`⌘5`) & Presentation Mode

Open the **Control Surface** with **`⌘5`** to build a clean live performance desk containing only the sliders, color wells, toggles, and macros you actually touch during a show — hiding all wiring clutter.

```bash
# Open Control Surface and pin specific parameters
krm surface open
krm surface pin plasma.glsl scale
krm surface pin ripple.fs strength

# Inspect pinned controls or switch a pane into Max/MSP-style Presentation Mode
krm surface list
krm surface present stage_mix on
```

---

## 5. Master Transport & External Clock Sync

Control tempo and playback from the top Studio Toolbar (Play/Pause, Reset, BPM box, **TAP** button, Clock Sync menu) or via CLI:

```bash
# Set tempo and control master transport
krm tempo 128
krm transport play
krm transport speed 1.0
krm transport reset

# Lock Krama to external show sync (internal, midi, mtc, ltc, link)
krm clock source midi
krm clock source ltc
krm clock midi-out on
```

---

## 6. External Display Output & GPU Movie Recording

### External Displays & Blackout
```bash
# List connected monitors/projectors
krm output list

# Send a node to external display #2 (borderless fullscreen)
krm output open 2
krm connect stage_mix output

# Instant blackout or alignment test pattern
krm output blackout on
krm output blackout off
```

### GPU Movie Recording (`AVAssetWriter`)
Record the full canvas or any individual node in **ProRes**, **ProRes 4444 (with alpha)**, **HEVC**, or **H.264** — including deterministic **`--offline`** frame-by-frame rendering for guaranteed 60 FPS exports with zero dropped frames!

```bash
# Record a node live to ~/Movies in ProRes
krm record start stage_mix --codec prores
krm record stop

# Deterministic offline render (10 seconds at 60 FPS, zero dropped frames)
krm record start stage_mix --codec prores4444 --fps 60 --offline --duration 10
```

---

## 7. Show Mode (`⇧⌘↩`) & Kiosk Watchdog

Before walking on stage or leaving an installation running overnight, engage **Show Mode (`⇧⌘↩`)**:
- Locks destructive graph edits (no accidental node deletion, rewiring, or pane splits).
- Hides code editors and keeps the display awake (`IOPMAssertion`).
- Requires explicit confirmation (`--confirm true`) to unlock.
- Optional **Kiosk Watchdog** automatically recovers closed Output windows or stalled frames, and you can boot directly into a show manifest from the command line:

```bash
# Toggle Show Mode safely
krm show-mode on
krm show-mode off --confirm true

# Boot Krama directly into a saved show manifest (kiosk/installation mode)
/Applications/Krama.app/Contents/MacOS/krama --show ~/Shows/gallery.studio.toml
```

---

Previous: [← 05 — 3D Stage & Projection Mapping](05-3d-stage-and-mapping.md) · Next: [**07 — Moodboard & Vault →**](07-moodboard-and-vault.md)
