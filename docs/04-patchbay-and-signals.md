# 04 — Patchbay & Signal Routing

Switch to the **Patchbay Lens (`⌘2`)** to see and wire your entire studio as a live visual node graph. Every change you make in the Patchbay immediately updates the Workbench, Inspector, and `krm` CLI — and vice versa.

---

## 1. The Nine Semantic Node Categories

Every node in Krama belongs to one of 9 color-coded categories in the Patchbay **Nodes** menu:

| Category | Node Kinds |
|---|---|
| **I/O** | `output`, `camera-in`, `syphon-in`, `syphon-out`, `ndi-in`, `ndi-out`, `osc-out`, `midi-out`, `dmx`, `app`, `web` |
| **Sensors** | `vision`, `vision-pose` |
| **AI** | `mlx`, `agent` |
| **Data** | `monitor`, `spread`, `data-table`, `http`, `document` |
| **Control** | `clock`, `time`, `value`, `random`, `lfo`, `sequencer`, `math`, `map`, `counter`, `compare`, `gate`, `sample-hold`, `delay`, `smooth`, `trigger`, `envelope` |
| **Audio** | `pd`, `audio`, `audio-bands` |
| **Spatial** | `shape3d`, `text3d`, `displace3d`, `trail3d`, `raymarch`, `merge3d`, `clone`, `array3d`, `particles3d`, `pointmat`, `cam3d`, `light3d`, `env3d`, `mat3d`, `render3d`, `pass3d`, `splat`, `draft`, `stage`, `model`, `surface` |
| **Texture** | `shape2d`, `color`, `mask`, `noise`, `ramp`, `feedback`, `transform`, `level`, `blur`, `displace`, `edge`, `outline`, `key`, `lut`, `shader-fs`, `shader-glsl`, `shader-metal`, `shader-file`, `media` |
| **Composite** | `blend`, `mix`, `switch`, `cue`, `timeline` |

---

## 2. Creating, Wiring & Grouping Nodes

### In the UI
- Click **Nodes** in the Patchbay toolbar (or right-click the canvas) to add any node.
- Drag from an output port on the right edge of a node to any compatible input port on the left edge of another node.
- Drag a file (shader, image, video, 3D model, `.pd` patch) straight onto the Patchbay canvas. If a dropped shader has compile errors, Krama automatically opens it in the Code Editor with the exact diagnostic.
- Scroll to zoom anchored on your cursor; drag empty canvas to pan.

### Via `krm` CLI
```bash
# List all available node kinds
krm node list

# Create nodes with explicit names
krm node add noise n1
krm node add blur b1
krm node add blend comp

# Wire outputs to inputs (default ports, or explicit node:port)
krm connect n1 b1
krm connect n1 comp:a
krm connect b1 comp:b

# Disconnect an input (or all inputs on a node)
krm disconnect comp:b

# Group nodes into a reusable GroupNode (and ungroup later)
krm group my_fx n1 b1
krm ungroup my_fx
```

---

## 3. Control Signals & the Parameter Bus (`krm patch`)

In addition to direct node-to-node wires, Krama runs a lock-free **Parameter Bus** carrying real-time normalized (`0.0–1.0`) and typed signals from audio FFT, LFOs, MIDI, OSC, Gamepads, Vision Pose, MQTT, Serial, and Macros.

### Example: Audio-Reactive & LFO-Driven Shader
```bash
# Add an audio analyzer and an LFO
krm node add audio-bands bands
krm node add lfo pulse
krm edit pulse rate 0.5

# Patch audio bass into ripple strength, scaled to 0.002...0.035
krm patch 'audio.bass -> ripple.fs.strength' --range 0.002 0.035

# Patch an LFO into plasma scale
krm patch 'pulse -> plasma.glsl.scale' --range 3 14

# List active patches or remove one
krm patches
krm unpatch ripple.fs.strength
```

### Macros & Hardware Learn
```bash
# Create or set a virtual Macro (0...1) that drives multiple parameters at once
krm macro set energy 0.65
krm patch 'macro.energy -> plasma.glsl.scale' --range 2 18
krm patch 'macro.energy -> ripple.fs.waves' --range 8 40

# MIDI / OSC / Gamepad Learn: bind the very next knob or fader you move!
krm learn plasma.glsl.scale
```

---

## 4. Data & Spreads

Use **Data** nodes (`spread`, `data-table`, `http`, `document`, `monitor`) to drive visuals from live JSON APIs, CSV tables, or multi-value arrays (Yellow DAT wires):

```bash
# Fetch live JSON from an HTTP endpoint
krm node add http weather
krm edit weather url "https://api.open-meteo.com/v1/forecast?latitude=37.98&longitude=23.72&current_weather=true"

# Create a 16-element numeric spread and inspect it with MonitorNode
krm node add spread bars
krm monitor bars
```

---

## 5. One-Line Pipe Syntax (`krm pipe`)

For rapid prototyping and live coding, `krm pipe` builds, wires, configures, and binds an entire chain in a single shell command:

```bash
# Procedural noise -> radial ramp -> output
krm pipe 'noise:simplex --period=0.5 |> ramp:radial --extend=repeat |> output:0'

# Live Syphon feed -> ISF bloom bound to audio bass -> NDI out
krm pipe 'syphon:TD |> isf:examples/ripple.fs --strength=0.02 --bind strength=/audio/bass |> ndi:Stage1'

# Shader into a Cue node
krm pipe 'examples/plasma.glsl |> cue:show'
```

And whenever you build something visually in the Patchbay that you want to reuse or version-control, export the entire graph back to a clean `krm` script:

```bash
krm studio export-script
```

---

Previous: [← 03 — Shaders, Media & Monitor](03-shaders-and-media.md) · Next: [**05 — 3D Stage & Projection Mapping →**](05-3d-stage-and-mapping.md)
