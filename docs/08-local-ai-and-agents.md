# 08 — Local AI, Vision & Agents

Krama brings **on-device Apple Silicon AI** and **external coding agents** directly into your live creative graph — with zero cloud lock-in, full Moodboard awareness, and safety checks that prevent bad edits from breaking live shaders.

---

## 1. Configuring Your Local AI Server

Krama speaks standard OpenAI-compatible HTTP APIs, so it works out of the box with:
- **oMLX** (`http://127.0.0.1:8000/v1`, supports Bearer API key auth)
- **LM Studio** (`http://127.0.0.1:1234/v1`)
- **MLX (`mlx_lm.server`)** (`http://127.0.0.1:8080/v1`)
- **Ollama** (`http://127.0.0.1:11434/v1`)

### Setup in Settings (`⌘,`) → Agents & AI → Local AI Engine
1. Click a preset button (**oMLX :8000**, **LM Studio :1234**, **MLX :8080**, or **Ollama :11434**).
2. Enter your **API Key** if your local server requires Bearer authentication (e.g. oMLX).
3. Click **Probe Server** — Krama separates **Loaded on Server** models from **Cached on Disk** (`~/.cache/huggingface/hub`, `~/.lmstudio/models`) and auto-reconciles model IDs (skipping embedding models automatically).

### Or via `krm ai` CLI
```bash
# Check status and probe loaded + cached local models
krm ai status
krm ai probe
krm ai models

# Set endpoint and active model
krm ai endpoint http://127.0.0.1:8000/v1
krm ai model Qwen3.8-27B-MLX-4bit
```

---

## 2. `AgentNode` — Live On-Device Studio Operator

`AgentNode` (`agent`) is a first-class graph node you can wire to **any** node (shader, texture, signal, or data) and trigger on demand or automatically via a rising-edge Bus signal.

### What `AgentNode` Can Do Automatically
1. **Live Workspace Actions (` ```krama `):** Executes verified `krm` commands (`edit`, `node`, `connect`, `patch`, `cue`, `timeline`, `tempo`, `board`, `theme`, etc.) directly against your live canvas.
2. **Safe Shader Rewriting (`.fs`, `.glsl`, `.metal`):** Rewrites the wired target shader — **always pre-validating compilation in a temporary file first** (with 1-shot automatic compiler-error repair) so a broken generation **never** overwrites your working shader on disk!
3. **Moodboard Style Context & Blackboard:** Automatically reads your Moodboard's palette, notes, and (when using a Vision `-VL` model) reference images, and can post generated notes/palettes back to the Moodboard.

### Example: Wiring `AgentNode` to Rewrite & Tune a Shader
```bash
# 1. Open a shader and add an AgentNode wired to it
krm preview examples/plasma.glsl
krm node add agent ai_director
krm connect plasma.glsl ai_director

# 2. Give it a prompt and enable live actions
krm edit ai_director prompt "Make the plasma faster with obsidian #090907 shadows and #FB083E neon red & #08FCFA cyan waves"
krm edit ai_director apply_actions true

# 3. Trigger execution (or click "Run Now" in the Inspector)
krm ai run ai_director
```

---

## 3. `MLXNode` — Apple Silicon Neural Engine Vision

`MLXNode` (`mlx`) runs real-time Apple Vision / Neural Engine image processing and local VLM captioning on any input texture, outputting `out`, `mask`, `data`, and `signal`:

| Mode | Output |
|---|---|
| `Person Matte` | Soft real-time human segmentation alpha matte |
| `Foreground Mask` | Subject vs. background separation mask |
| `Attention Saliency` | Heatmap of visual focus areas |
| `Object Saliency` | Object-level saliency mask |
| `Upscale 2x` / `Upscale 4x` | Crisp GPU/ANE upscaling |
| `VLM Caption` | Live scene description text + semantic data via your local Vision model |

### Example: Live Camera Person Matte Compositing
```bash
krm camera open cam1
krm node add mlx matte
krm edit matte mode "Person Matte"
krm connect cam1 matte

# Inspect the clean segmentation mask or feed it into a Blend/Mask node
krm monitor matte:mask
```

---

## 4. `VisionPoseNode` — Real-Time Hand, Face & Body Tracking

`VisionPoseNode` (`vision-pose`) tracks hands, faces, and full body skeletons in real time from any camera or video feed, draws an optional neon skeleton HUD, and publishes smooth `0.0–1.0` signals directly to the Parameter Bus:

| Tracking Mode | Published Bus Signals (`/vision/<node>/*`) |
|---|---|
| **Hand** | `hand_x`, `hand_y`, `pinch`, `openness` |
| **Face** | `head_x`, `head_y`, `head_yaw`, `mouth` |
| **Body** | `body_x`, `body_y`, `hands_up`, `confidence` |

### Example: Pinch-to-Control Shader Waves
```bash
krm camera open cam1
krm node add vision-pose pose1
krm connect cam1 pose1
krm preview examples/ripple.fs

# Pinch your fingers to bend the ripples live!
krm patch '/vision/pose1/pinch -> ripple.fs.strength' --range 0.0 0.04
krm patch '/vision/pose1/hand_x -> ripple.fs.waves' --range 6 48
```

---

## 5. External AI Agents & Hosted MCP Servers

Krama acts as **both** an MCP server (so external coding agents can see screenshots, inspect nodes, edit shaders, and wire graphs) and an **MCP Host** (so Krama can call external MCP tools using hermetic `uv` and `bun` runtimes).

```bash
# Launch Claude Code, Gemini CLI, or Antigravity inside a Krama terminal pane with Krama's MCP tools pre-wired
krm agent claude
krm agent gemini

# Or press Shift+Cmd+A to send live workspace context to your default agent,
# and Shift+Cmd+K inside a Code Editor for inline AI shader rewrites.

# Manage hosted external MCP servers inside Krama
krm mcp list
krm mcp runtimes
krm mcp tools
```

---

Previous: [← 07 — Moodboard & Vault](07-moodboard-and-vault.md) · Next: [**09 — Hardware, Audio & Network I/O →**](09-hardware-and-io.md)
