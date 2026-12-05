<p align="center">
  <img src="assets/krama-banner.png" alt="Krama" width="800">
</p>

<h3 align="center">Terminal-Native GPU Creative Studio for Apple Silicon</h3>

<p align="center">
  <a href="https://github.com/ritual-coder/krama/releases/latest"><img src="https://img.shields.io/badge/download-macOS%20arm64%20.dmg-FB083E?style=for-the-badge&logo=apple&logoColor=white" alt="Download macOS DMG"></a>
  <img src="https://img.shields.io/badge/macOS-15%2B%20Apple%20Silicon-090907?style=for-the-badge&labelColor=1C1C17" alt="macOS 15+">
  <img src="https://img.shields.io/badge/Swift%206.2-Metal%20GPU-08FCFA?style=for-the-badge&labelColor=1C1C17" alt="Swift 6.2 & Metal">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-7CD420?style=for-the-badge&labelColor=1C1C17" alt="MIT License"></a>
</p>

---

## What Is Krama?

**Krama** is a native macOS Apple Silicon creative studio that unites a **real GPU-rendered terminal**, a **modular visual Patchbay**, a **4× MSAA Linear HDR PBR 3D Stage**, an **infinite Moodboard & asset Vault**, a **live Show Deck & keyframe Timeline**, and **on-device Local AI & Vision nodes** inside one fast Swift & Metal application.

Most creative coding and live-visual tools force you to choose: either click around a closed node graph, write scripts blind in a separate terminal, or glue five separate apps together with fragile bridges. **Krama collapses that divide.** Every pane, shader parameter, wire, 3D light, cue, timeline track, and hardware signal lives in one unified graph that you can manipulate visually with your mouse **or** script instantaneously via the built-in `krm` CLI and Model Context Protocol (MCP).

---

## What Makes Krama Unique

### 1. Terminal-Native Creative Studio (Powered by `libghostty-vt`)
Real UNIX shell panes run directly on the same Metal canvas as your live shaders, videos, cameras, and 3D renders. `krm` is automatically wired into every embedded shell's `PATH` and connected to the live window over a local UNIX socket — so you can `ls`, `git`, run Python/Node scripts, or build live GPU pipelines from the exact same workspace.

### 2. Four Unified Lenses Over One Live Graph
Switch seamlessly without losing state or stopping playback:
- **Workbench (`⌘1`)** — Tiled splits, balanced binary-tree auto-layout (`⌘B`), live Tree-sitter code editors, and embedded terminals.
- **Patchbay (`⌘2`)** — Visual node graph across **9 semantic categories** (*I/O, Sensors, AI, Data, Control, Audio, Spatial, Texture, Composite*) with color-coded typed wires.
- **Moodboard (`⌘3`)** — Infinite visual reference canvas with images, videos, live shaders, PDFs, resizable notes, connectors, live eyedropper palettes, and an optional **always-on-top floating overlay**.
- **3D Stage (`⌘6`)** — Full Satin PBR 3D viewport with camera orbit/quad views, outliner, HDR lighting, and AOV pass inspection.

### 3. Three Shader Languages — One Native Metal Pipeline
Write or drop in **ISF 2.0 (`.fs`)**, **Shadertoy GLSL (`.glsl`)**, or native **Metal (`.metal`)**. Krama compiles GLSL/ISF directly to Metal via vendored `glslang` + `SPIRV-Cross`, auto-generates Inspector sliders, color pickers, and point pads from header metadata, and hot-reloads without dropping frames.

### 4. Universal Pass-Through `MonitorNode`
Drop a `monitor` node inline on **any** wire — texture, float signal, data table, or 3D scene — and pass the signal downstream completely untouched while inspecting:
- **Texture wires:** Zero-stall 32×24 GPU downsample for live RGB/Luma histograms, per-channel statistics, and a 4×4 pixel value matrix.
- **Signal wires:** Real-time Float64, DMX (0–255), MIDI (0–127), Hex, velocity readout, and scrolling sample tape.
- **3D wires:** Houdini-style live vertex & attribute spreadsheet.

### 5. Local AI & Apple Silicon Vision as First-Class Graph Nodes
- **`AgentNode`** — Connects to your local OpenAI-compatible runtime (**oMLX**, **LM Studio**, **MLX**, **Ollama**), reads your **Moodboard** visual/color context, executes live `krm` workspace actions, and **pre-validates shader rewrites in temporary files** (with automatic compile-error repair) so a bad edit never breaks a working shader on disk.
- **`MLXNode`** — On-device Neural Engine person matte, foreground segmentation, attention/object saliency, 2×/4× upscaling, and Vision-Language captioning.
- **`VisionPoseNode`** — Real-time hand, face, and body pose landmark tracking with neon HUD overlay, publishing clean `0.0–1.0` signals directly to `/vision/<node>/*`.
- **External AI Agents & MCP** — Launch Claude Code, Gemini CLI, or Antigravity inside a pane with Krama's live MCP toolset (`krm agent claude`), or host external MCP servers inside Krama (`krm mcp`).

### 6. One-Line Pipe Syntax (`|>`) & Full Bidirectional Scriptability
Build entire multi-stage reactive pipelines from a single shell command — or export any hand-wired Patchbay graph back into an executable `krm` script (`krm studio export-script`):

```bash
krm pipe 'noise:simplex --period=0.4 |> isf:examples/ripple.fs --bind strength=/audio/bass |> output:0'
```

### 7. 4× MSAA Linear HDR PBR 3D Stage & Projection Mapping
Built on a customized **Satin** Metal PBR engine featuring directional shadows, studio HDRI IBL, XeGTAO SSAO, Bokeh DoF, ACES / AgX tone mapping, Jimenez HDR bloom, Gaussian Splats (`.splat`), 3D particles/trails/cloners/raymarching, **USD/OBJ/glTF/PLY/STL/CAD** import, technical **SVG/PDF/G-code** drafting (`DraftNode`), and **mesh-warped projection mapping** (`SurfaceNode`).

### 8. Show-Ready Live Performance Engine
**Show Deck (`⌘4`)** multi-layer clip matrix, **Cue Stack** with timed crossfades & follow triggers, **Bezier Timeline** with live gesture recording, customizable **Control Surface (`⌘5`)**, **Master Clock** (Tap Tempo, MIDI Clock In/Out, MTC, SMPTE LTC, Ableton Link), external **Output** windows with blackout & alignment patterns, GPU **ProRes / ProRes 4444 / HEVC / H.264** recording (including deterministic `--offline` renders), **Show Mode (`⇧⌘↩`)** safety lock, and **Kiosk watchdog** recovery.

### 9. Hardware, Protocol & Creative App Bridges Built In
Zero-copy **Syphon** In/Out, **NDI** In/Out, **ScreenCaptureKit** live window capture, **Camera In** (MacBook / Continuity / USB), **CoreMIDI**, **OSC & OSCQuery**, **DMX / Art-Net**, **MQTT**, **USB Serial & Arduino Firmata**, **Gamepad**, embedded **Pure Data (`.pd`)**, interactive **WebKit (`KramaWeb`)**, and config-driven app bridges for **TouchDesigner, Blender, Rhino, Godot, Unreal, Unity, and Figma**.

### 10. Signature Obsidian Aesthetic & Built-In Updates
Ships with the custom **Krama** theme anchored on obsidian `#090907` and the 10-color logo spectrum (plus *System, Dark, Light, Minimal, Y2K, Retro*, and **Ghostty theme import**), and built-in GitHub Releases update checking with optional auto-install or a non-intrusive floating update reminder window.

---

## Requirements

- **macOS 15 (Sequoia) or later**
- **Apple Silicon Mac** (M1 / M2 / M3 / M4 series)
- For building from source: **Xcode 16+ / Swift 6.2 toolchain**

---

## Installation

### Option 1: Download the macOS `.dmg` Installer *(Recommended)*

1. Download the latest **`Krama-0.1.0-arm64.dmg`** from [**GitHub Releases**](https://github.com/ritual-coder/krama/releases/latest).
2. Open the `.dmg` and drag **`Krama.app`** into **`Applications`**.
3. Launch **Krama** from `Applications`.
   > **First-launch Gatekeeper note:** v0.1 releases are ad-hoc signed. If macOS warns about an unidentified developer, right-click `Krama.app` → **Open**, or run:
   > ```bash
   > xattr -dr com.apple.quarantine /Applications/Krama.app
   > ```
4. *(Optional)* Expose the `krm` CLI in external terminals too (`krm` already works automatically inside Krama's built-in terminal):
   ```bash
   sudo ln -sf /Applications/Krama.app/Contents/MacOS/krm /usr/local/bin/krm
   ```

### Option 2: Build from Source

All core dependencies are vendored and pinned in `Vendor/` (tracked in [`Vendor/DEPS.json`](Vendor/DEPS.json)), so building works cleanly right after cloning:

```bash
git clone https://github.com/ritual-coder/krama.git
cd krama

# Build the studio app and CLI (built as separate products)
swift build -c release --product krama
swift build -c release --product krm

# Launch Krama
.build/release/krama
```

To build a drag-and-drop `.app` bundle and `.dmg` locally:

```bash
./Scripts/package-dmg.sh --version 0.1.0
# Outputs dist/Krama.app, dist/Krama-0.1.0-arm64.dmg, and .sha256
```

---

## 60-Second Quickstart

Open Krama — you land in the **Workbench** with a live terminal already focused. Try pasting these commands right into Krama's terminal:

```bash
# 1. Open two starter shaders side by side
krm preview examples/plasma.glsl
krm preview examples/ripple.fs

# 2. Wire plasma into ripple and tweak live parameters
krm connect plasma.glsl ripple.fs
krm edit ripple.fs strength 0.025
krm edit ripple.fs waves 24

# 3. Drive ripple strength from a live LFO
krm node add lfo wave
krm patch 'wave -> ripple.fs.strength' --range 0.005 0.035

# 4. Drop a universal Monitor probe onto the signal
krm monitor ripple.fs

# 5. Switch to the Patchbay lens to see and wire your live graph
krm lens patchbay
```

Press **`⌘K`** at any time to open the Command Palette, **`⌘1 / ⌘2 / ⌘3 / ⌘6`** to switch lenses, **`⌘E`** to open the live shader code editor, or **`⌘,`** for Settings.

---

## Documentation

Every feature in Krama is documented with concise **UI + `krm` CLI** examples:

| # | Guide | What You'll Learn |
|---|---|---|
| 01 | [**Getting Started**](docs/01-getting-started.md) | `.dmg` install, `krm` setup, studio layout, keyboard shortcuts, themes, Settings & auto-updates |
| 02 | [**Workbench & Terminal**](docs/02-workbench-and-terminal.md) | Embedded Ghostty terminal, splits & binary tree layout, live code editor, snapshots, undo/history |
| 03 | [**Shaders, Media & Monitor**](docs/03-shaders-and-media.md) | Writing `.fs` (ISF), `.glsl` (Shadertoy), and `.metal` shaders, video/image/camera/web/PDF panes, `MonitorNode` |
| 04 | [**Patchbay & Signal Routing**](docs/04-patchbay-and-signals.md) | All 9 node categories, wiring textures/signals/data/3D, parameter Bus & `krm patch`, pipe syntax (`\|>`) |
| 05 | [**3D Stage & Projection Mapping**](docs/05-3d-stage-and-mapping.md) | Satin HDR PBR 3D Stage, primitives, USD/glTF/OBJ/CAD models, Gaussian Splats, particles, `DraftNode`, `SurfaceNode` mesh warp |
| 06 | [**Show Deck, Timeline & Live Shows**](docs/06-show-deck-and-live-shows.md) | Clip grid, Cue Stack & crossfades, Bezier Timeline, Control Surface, Master Clock/LTC/MIDI sync, Output, Recording, Show Mode |
| 07 | [**Moodboard & Vault**](docs/07-moodboard-and-vault.md) | Infinite reference canvas, color sampling, connectors, floating board overlay, Vault indexing & instant search |
| 08 | [**Local AI, Vision & Agents**](docs/08-local-ai-and-agents.md) | `AgentNode` (oMLX/LM Studio/MLX/Ollama), `MLXNode` Neural Engine, `VisionPoseNode`, Moodboard AI context, MCP & external agents |
| 09 | [**Hardware, Audio & Network I/O**](docs/09-hardware-and-io.md) | Syphon, NDI, MIDI, OSC & OSCQuery, DMX/Art-Net, MQTT, Serial & Firmata, Gamepad, Pure Data, App Bridges |
| 10 | [**CLI & Configuration Reference**](docs/10-cli-and-config-reference.md) | Complete `krm` command reference, `config.toml` schema, and `.studio.toml` workspace format |

---

## Architecture & Dependencies

Krama is organized as clean SwiftPM targets:

| Target | Responsibility |
|---|---|
| `KramaCore` | Graph model, parameter Bus, TOML config, workspace serialization, Cue/Timeline/Moodboard/Vault state, Local AI client & action parser, release update checker |
| `KramaCommands` | Command registry, UNIX socket RPC protocol, MCP server/host, hermetic `uv`/`bun` runtime manager |
| `KramaTerminal` | Native Metal terminal surface powered by `libghostty-vt` |
| `KramaShaderCross` | GLSL/ISF → SPIR-V → Metal Shading Language compiler bridge (`glslang` + `SPIRV-Cross`) |
| `KramaCode` | Tree-sitter incremental GLSL/ISF/Metal syntax highlighting |
| `KramaWeb` | Offscreen & interactive WebKit panes (`KramaWeb`) with live JS ↔ Bus bridge |
| `KramaRender` | Metal render engine, 2D/3D/Media/Audio/Syphon/NDI/Vision/MLX/Agent/Monitor nodes, Satin HDR 3D renderer, AVAssetWriter recorder |
| `KramaApp` | macOS AppKit + SwiftUI studio UI (Workbench, Patchbay, Moodboard, 3D Stage, Show Deck, Control Surface, Inspector, Settings, Auto-Updater) |
| `krm` | Lightweight CLI client talking to the running Krama app socket |

### Managing Dependencies

All vendored dependencies are tracked in [`Vendor/DEPS.json`](Vendor/DEPS.json) and audited automatically every week by [`.github/workflows/check-deps.yml`](.github/workflows/check-deps.yml):

```bash
# Audit pinned dependencies against upstream GitHub releases
./Scripts/check-deps.sh

# Validate local manifest consistency offline (used in CI)
./Scripts/check-deps.sh --offline

# Upgrade a single dependency, verify checksum/signature, and run swift test
./Scripts/update-dep.sh tree-sitter --latest --test
```

---

## Running Tests

```bash
swift test
```

---

## License & Acknowledgments

Krama is released under the [**MIT License**](LICENSE).
Third-party open-source components (`libghostty-vt`, `Satin`, `glslang`, `SPIRV-Cross`, `Syphon`, `Tree-sitter`, `tree-sitter-glsl`, `ISF-Files`) are credited with their respective licenses in [**THIRD_PARTY_LICENSES.md**](THIRD_PARTY_LICENSES.md).
