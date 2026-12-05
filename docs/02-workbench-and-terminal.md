# 02 — Workbench & Terminal

The **Workbench Lens (`⌘1`)** is Krama's primary hybrid canvas: real GPU-rendered UNIX terminals sit side-by-side with live Metal previews, code editors, documents, and web views.

---

## 1. Embedded Ghostty Terminal

Every terminal pane is powered by `libghostty-vt` rendered natively on Metal. Inside any Krama terminal pane:
- `KRAMA_SOCKET` is set to the running window's UNIX socket.
- `KRAMA_PANE` identifies which terminal pane you are typing in.
- `krm` is automatically on `$PATH`.

### Example: Splitting & Arranging Panes
```bash
# Open a shader beside your terminal
krm preview examples/plasma.glsl

# Open a second shader and organize all previews into a balanced Binary Tree
krm preview examples/rings.metal
krm layout balance

# Move a pane relative to another pane (left, right, top, bottom, or swap)
krm move rings.metal left plasma.glsl

# Rename a node for cleaner scripts and wiring
krm rename plasma.glsl bg
```

**In the UI:**
- Press **`⌘D`** to split right or **`⇧⌘D`** to split down.
- Drag any divider between panes to resize (double-click a divider to reset to 50/50).
- Drag a pane's header bar onto another pane's edge to move or swap it.
- Click the **`–`** button (`⌘M`) to minimize a pane to a bottom chip, or the **`□`** button (`krm focus`) to solo it.

---

## 2. Focusing, Minimizing, Bypassing, Freezing & Pinning

Every pane supports non-destructive live controls from its header bar, Inspector, or `krm`:

```bash
# Solo one preview (minimizes other previews); run again to restore
krm focus bg

# Minimize a pane to a chip at the bottom (toggle)
krm minimize bg

# Bypass a processing node (passes its input straight through)
krm bypass ripple.fs on
krm bypass ripple.fs off

# Freeze the current frame of any visual node
krm freeze bg on

# Pin a node onto Layer 3 Glass so it floats visibly across lenses
krm pin bg on

# Inspect what `@sel` currently points to
krm sel
```

> **Tip — `@sel` shorthand:** Almost every `krm` command accepts `@sel` in place of a node name to target whichever pane currently has focus (e.g. `krm edit @sel scale 10`).

---

## 3. Live Shader & Code Editor

Krama includes a built-in native code editor with Tree-sitter syntax highlighting for GLSL, ISF, and Metal.

### Example: Creating, Editing & Forking Shaders
```bash
# Scaffold a starter shader (.fs, .glsl, .metal, or Three.js .html)
krm new my_wave.fs
krm preview my_wave.fs

# Open it in the live Code Editor (or press Cmd+E on a focused shader)
krm code my_wave.fs

# Validate a shader from the CLI without opening a pane
krm check my_wave.fs

# Fork a shader to experiment without touching the original
krm fork my_wave.fs my_wave_v2.fs
```

**Live compilation & safety:**
- Press **`⌘S`** to save and hot-reload the shader immediately.
- Syntax or Metal compile errors appear inline with line numbers while the **previous working shader keeps rendering** — your live show never drops to black on a typo.
- In **Settings (`⌘,`) → General → Code editor**, you can toggle **Save automatically after live compile**, adjust **Live compile delay**, and choose your default format (`.fs` or `.metal`).
- You can also enable **Code over shader** (`code.over_shader = true`) to float code transparently directly over the live shader output!

---

## 4. Inspector, Snapshots & Undo History

Open the Inspector with **`⌘I`**. Every change to a parameter slider, color picker, or `krm edit` command is recorded in Krama's undo stack and snapshot history.

```bash
# Read all parameters and ranges of a node
krm get bg

# Change a parameter (number, boolean, choice, or hex color)
krm edit bg scale 12
krm edit bg warm "#FB083E"

# Undo / Redo setting changes (or Cmd+Z / Shift+Cmd+Z)
krm undo
krm redo

# Revert the last 3 edits at once
krm revert 3

# Save a named parameter snapshot and jump back to it anytime
krm history --save "red-plasma"
krm history
krm history --go "red-plasma"
```

---

## 5. Window Chrome & File Drops

- **Always-on-top & borderless:** Control the main window from **Settings → General** or via CLI:
  ```bash
  krm window top on
  krm window borderless toggle
  ```
- **Dropping files on Krama:** By default, dragging a file from Finder into Krama types its shell-quoted path into the terminal; holding **Option (`⌥`)** opens it as a live preview pane instead. You can reverse the default in **Settings → General → Dropping a file on Krama**.
- **Screenshots & Telemetry:**
  ```bash
  # Capture the full canvas or one pane as a PNG
  krm screenshot canvas.png
  krm screenshot bg bg_frame.png

  # Inspect frame time, GPU time, and MIDI-to-screen latency
  krm stats

  # Inspect per-node cook/render timings
  krm probe
  ```

---

Previous: [← 01 — Getting Started](01-getting-started.md) · Next: [**03 — Shaders, Media & Monitor →**](03-shaders-and-media.md)
