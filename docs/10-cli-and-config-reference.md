# 10 — CLI & Configuration Reference

Every action in Krama is addressable from the `krm` CLI, from Krama's built-in MCP server, and from `config.toml` / `.studio.toml` files.

---

## 1. Complete `krm` Command Reference

Run `krm --help` or `krm <command> --help` inside Krama's terminal for live parameter schemas.

### Graph, Nodes & Wiring
| Command | Description | Example |
|---|---|---|
| `ls` | List all nodes on the canvas | `krm ls` |
| `node` | List node kinds or create a Patchbay node | `krm node add noise n1` |
| `preview` | Open a shader, video, image, audio, 3D model, or doc | `krm preview examples/plasma.glsl` |
| `clip` | Open a beat-synced ClipNode | `krm clip ~/Movies/loop.mov` |
| `mix` | Create a multi-layer MixNode compositor | `krm mix master` |
| `monitor` | Open a universal pass-through Monitor / Data Probe | `krm monitor plasma.glsl` |
| `connect` | Wire compatible ports (`node` or `node:port`) | `krm connect render3d:depth probe` |
| `disconnect` | Disconnect one input or all inputs of a node | `krm disconnect ripple.fs` |
| `pipe` | Build, wire, configure, and bind a multi-stage chain | `krm pipe 'noise:simplex \|> output:0'` |
| `group` / `ungroup` | Wrap nodes into a reusable GroupNode / unwrap | `krm group fx n1 b1` |
| `rename` | Rename a node | `krm rename plasma.glsl bg` |
| `rm` | Remove a node (closes shell if terminal) | `krm rm bg` |

### Parameters, Bus, Undo & Inspection
| Command | Description | Example |
|---|---|---|
| `get` | Show a node's parameters, values, and ranges | `krm get bg` |
| `edit` | Change a node parameter (number, bool, choice, hex color) | `krm edit bg scale 12` |
| `inspect` | Full inspector data (params, inputs, patches, errors) | `krm inspect bg` |
| `kind` | Show built-in parameter header schema for a node kind | `krm kind noise` |
| `patch` / `unpatch` / `patches` | Bind/unbind/list Parameter Bus modulation | `krm patch 'lfo1 -> bg.scale' --range 2 14` |
| `macro` | Create, read, set (`0...1`), or delete Bus macros | `krm macro set energy 0.7` |
| `learn` | Bind next moved MIDI/OSC/Gamepad control to a setting | `krm learn bg.scale` |
| `undo` / `redo` / `revert` | Undo, redo, or revert N parameter edits | `krm revert 3` |
| `history` | List, save (`--save`), or restore (`--go`) snapshots | `krm history --save "look-a"` |
| `sel` | Inspect what `@sel` currently targets | `krm sel` |

### Workbench, Code & Telemetry
| Command | Description | Example |
|---|---|---|
| `lens` | Switch active lens (`workbench`, `patchbay`, `board`, `stage3d`, `vault`, `show_deck`) | `krm lens patchbay` |
| `layout` | Arrange previews in a balanced Binary Tree (`balance`, `binary`, `status`) | `krm layout balance` |
| `move` | Move a pane beside another (`left`, `right`, `top`, `bottom`, `swap`) | `krm move a left b` |
| `focus` / `minimize` | Solo a pane / minimize to bottom chip | `krm focus bg` |
| `bypass` / `freeze` / `pin` | Bypass processing / freeze frame / pin to Glass overlay | `krm freeze bg on` |
| `new` | Scaffold starter `.fs`, `.glsl`, `.metal`, or `.html` | `krm new wave.fs` |
| `code` / `check` / `fork` | Open code editor / validate without opening / clone file | `krm check wave.fs` |
| `screenshot` | Save PNG of full canvas or one pane | `krm screenshot out.png` |
| `stats` / `probe` | Frame/GPU/latency metrics and per-node cook times | `krm probe` |
| `window` | Window always-on-top, borderless, and embed mode | `krm window top on` |
| `theme` | List, switch, live-reload, or import Ghostty themes | `krm theme set krama` |
| `studio` | Save, load, create from template, dump TOML, or export script | `krm studio save show.studio.toml` |

### Show Deck, Timeline, 3D & Mapping
| Command | Description | Example |
|---|---|---|
| `deck` | Control Show Deck grid, launch, autopilot, crossfader | `krm deck launch 0 0` |
| `cue` | Capture, list, trigger, autofollow, go/next/prev cues | `krm cue capture "Look 1" --fade 2` |
| `timeline` | Play, seek, tracks, Bezier keyframes, triggers, live gesture rec | `krm timeline play` |
| `surface` | Control Surface pin/unpin & per-pane Presentation Mode | `krm surface pin bg scale` |
| `tempo` / `transport` / `clock` | BPM, master clock playback, MIDI/MTC/LTC/Link sync | `krm tempo 128` |
| `output` | List displays, open Output window, toggle blackout | `krm output blackout on` |
| `record` | GPU ProRes/ProRes4444/HEVC/H.264 live or `--offline` capture | `krm record start bg --codec prores` |
| `show-mode` | Lock/unlock Show Mode safety guard | `krm show-mode on` |
| `map` | SurfaceNode projection mapping corners, mesh grid, presets | `krm map mesh wall 4 4` |
| `draft` | Export DraftNode SVG/PDF/G-code or stream to plotter | `krm draft export bp out.svg` |
| `capture_passes` | Export 3D Stage Depth/Normal/Edge/Cryptomatte AOV PNGs | `krm capture_passes ~/Desktop/aov` |

### Moodboard, Vault, AI & I/O
| Command | Description | Example |
|---|---|---|
| `board` | Moodboard media, swatches, notes, connectors, `to-ramp`, float | `krm board to-ramp pal1` |
| `vault` | Index folders, search, tag, BPM, duplicates | `krm vault search neon` |
| `ai` | Local AI engine probe, models, endpoint, run `AgentNode` | `krm ai probe` |
| `agent` | Launch Claude Code, Gemini CLI, Antigravity, or local AgentNode | `krm agent claude` |
| `mcp` | Host external MCP servers & manage hermetic `uv`/`bun` runtimes | `krm mcp list` |
| `camera` / `windows` / `capture` / `capture-region` | Live camera, ScreenCaptureKit window capture, region capture | `krm capture Safari` |
| `syphon` / `ndi` / `web` | Syphon, NDI, and interactive WebKit panes | `krm syphon list` |
| `oscquery` / `mqtt` / `serial` / `gamepad` / `bridge` | OSCQuery, MQTT, USB Serial/Firmata, Gamepads, App Bridges | `krm bridge presets` |

---

## 2. Configuration File (`config.toml`)

Krama reads and writes one human-readable settings file:

```
~/Library/Application Support/Krama/config.toml
```

Changes in **Settings (`⌘,`)** apply immediately and update this file. You can also edit it by hand and run `krm theme reload` (or restart Krama). Delete any key to restore its default.

### Key Sections Overview
```toml
[terminal]
font_family = "SF Mono"
font_size = 13
foreground = "#F3F2EC"
background = "#090907"
selection = "#FB083E"

[theme]
# "krama", "system", "dark", "light", "minimal", "y2k", "retro", or "custom"
name = "krama"
node_colors = "full"     # "full" or "dots"

[panes]
style = "header"         # "header" or "pills"
compact_mode = false
resizable = true
studio_layout = true
hover_chrome_only = false

[code]
auto_save = false
compile_delay = 0.5
default_format = "fs"    # "fs" or "metal"
over_shader = false

[agents]
default_agent = "claude"
auto_snapshot = true
local_ai_endpoint = "http://127.0.0.1:8000/v1"
local_ai_model = ""
local_ai_api_key = ""

[stage3d]
render_engine = "satin"
satin_shadows = true
satin_ibl = true
satin_floor = true
tonemapping = "ACES"     # "ACES", "AgX", or "None"
exposure = 1.0
bloom = true

[performance]
target_fps = 60
render_scale = 1.0
shader_resolution = "match"

[updates]
auto_check = true
auto_install = false
repo = "ritual-coder/krama"
skipped_version = ""
```

> **Tip:** Override the config path for automated setups or alternate show profiles via the `KRAMA_CONFIG=/path/to/custom.toml` environment variable.

---

## 3. Studio Workspace Format (`.studio.toml`)

Workspaces saved via `⇧⌘S` or `krm studio save` use a clean, diff-friendly TOML format containing:
- `[workspace]` — schema version, name, active lens, focused node
- `[transport]` — BPM, speed, elapsed time
- `[theme]` — theme preset & terminal palette overrides
- `[nodes.*]` — every node's kind, file path, parameters, workbench/patchbay coordinates, freeze/pin/bypass state, and terminal working directory
- `[[wires]]` — node-to-node port connections
- `[[patches]]` & `[macros]` — Bus modulations and macro values
- `[[cues]]` & `[[deck]]` — Cue Stack targets/triggers and Show Deck slot assignments
- `[board]` — Moodboard items, swatches, notes, connectors, and optional embedded assets

---

Previous: [← 09 — Hardware, Audio & Network I/O](09-hardware-and-io.md) · Back to [**README**](../README.md)
