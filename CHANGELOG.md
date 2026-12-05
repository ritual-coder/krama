# Changelog

All notable changes to Krama are documented here.

## [0.1.0] — Initial Public Release

### Studio & Lenses
- **Workbench Lens:** Native Metal canvas with embedded Ghostty terminal (`libghostty-vt`), resizable tiled splits, binary-tree auto-layout, live Tree-sitter syntax-highlighted shader editor, undo/history snapshots, and floating HUD chrome.
- **Patchbay Lens:** Visual node graph across 9 semantic categories (I/O, Sensors, AI, Data, Control, Audio, Spatial, Texture, Composite) with typed texture, signal, data, and 3D scene wires, plus CLI pipe syntax (`|>`).
- **Moodboard Lens:** Infinite reference canvas supporting images, videos, shaders, PDFs, Markdown/text notes, resizable cards, live eyedropper color palettes, connectors, and an optional always-on-top floating overlay.
- **3D Stage Lens:** Satin 4× MSAA Linear HDR PBR renderer with directional shadows, IBL, XeGTAO SSAO, Bokeh DoF, ACES/AgX tone mapping, Jimenez HDR bloom, Gaussian Splats, 3D particles/trails/cloners, USD/OBJ/glTF/PLY/STL/CAD import, and projection mapping / mesh warp.
- **Vault & Asset Browser:** Background-indexed local media and shader library with fuzzy search, color & BPM filtering, and live shader thumbnails.

### Shaders, Media & Analysis
- Native Metal compilation for **ISF 2.0 (`.fs`)**, **Shadertoy GLSL (`.glsl`)**, and **Metal (`.metal`)** via vendored `glslang` + `SPIRV-Cross`.
- Video, image, audio, Pure Data (`.pd`), camera, live app capture, PDF, and interactive WebKit browser nodes.
- **Universal Pass-Through `MonitorNode`:** Live RGB/Luma histogram, GPU pixel-value probe, signal/DMX/MIDI/Hex sample tape, and 3D vertex spreadsheet without modifying downstream wires.

### Live Performance & Hardware I/O
- **Show Deck & Timeline:** Multi-layer clip matrix, cue stack with timed crossfades and trigger conditions, interactive keyframe timeline, and customizable Control Surface.
- **Master Clock & Sync:** Internal BPM + Tap Tempo, MIDI Clock In/Out, Ableton Link / LTC audio timecode lock.
- **Show Mode & Output:** External display output with blackout/test patterns, GPU ProRes/HEVC/H.264 recording, and Kiosk watchdog recovery.
- **I/O Bridges:** Syphon In/Out, NDI In/Out, MIDI, OSC & OSCQuery, DMX / Art-Net, MQTT, Serial / Firmata, and Gamepad.

### Local AI, Vision & Automation
- **`AgentNode`:** On-device local LLM/VLM operator (oMLX, LM Studio, MLX, Ollama) with Moodboard visual/style context, live `krm` workspace actions, and compile-validated shader rewriting with automatic repair.
- **`MLXNode` & `VisionPoseNode`:** Apple Silicon Neural Engine person matte, foreground segmentation, saliency, upscaling, VLM captioning, and real-time hand/face/body pose tracking into `/vision/*` control signals.
- **`krm` CLI & MCP Server:** Full scriptable control over UNIX socket plus Model Context Protocol integration for external coding agents.

### Design & Updates
- Signature **Krama** obsidian & 10-color spectrum default theme (plus System, Dark, Light, Minimal, Y2K, Retro, and Ghostty theme import).
- Custom macOS app icon, studio toolbar brand badge, themed About panel, and built-in GitHub Releases update checker with optional auto-install or floating reminder window.
