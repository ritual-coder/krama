# 07 — Moodboard & Vault

Krama treats visual research and media organization as first-class creative tools inside the same window — not scattered Finder folders.

---

## 1. Infinite Moodboard Lens (`⌘3`)

Switch to the **Moodboard Lens (`⌘3`)** to collect visual references, shaders, palettes, and notes on an infinite pan-and-zoom canvas.

### What You Can Drop Onto the Moodboard
- **Images** (PNG, JPG, WebP, HEIC, GIF, TIFF)
- **Videos** (MOV, MP4, M4V — with auto-generated preview frames)
- **Live Shaders** (`.fs`, `.glsl`, `.metal`)
- **Documents** (Markdown `.md`, plain text `.txt`, PDFs)
- **Resizable Sticky Notes & Color Swatches** (drag the bottom-right grip on any card or note to resize freely)
- **Visual Connectors & Groups** linking related ideas

### Floating Moodboard Overlay
Click the **PiP (`Float Board`)** icon in the top studio toolbar (or `krm board float`) to pop the Moodboard out into an **always-on-top floating window** over your Workbench and Patchbay while you code shaders or grade colors!

### Live Color Sampling → Gradient Ramps
Sample colors directly off reference images onto swatches, then convert a group of swatches straight into a live **`ramp` gradient node** in your Patchbay:

```bash
# Open Moodboard and add reference images, swatches, and notes
krm lens board
krm board add-media ~/Pictures/cyber_ref.png
krm board add-swatch "#FB083E" "Neon Red"
krm board add-swatch "#08FCFA" "Electric Cyan"
krm board add-note "Keep shadows near #090907 with subtle cyan rim light"

# Convert board swatches into a live Patchbay Ramp node!
krm board to-ramp mood_palette

# Pop out as a floating borderless overlay
krm board float
krm board top on
krm board borderless on

# Embed board assets into .studio.toml for portable sharing (or keep lightweight links)
krm board embed on
```

> **Bonus — Moodboard feeds Local AI automatically!** When you run an **`AgentNode`** (see [Guide 08](08-local-ai-and-agents.md)), Krama automatically reads your Moodboard's reference images, extracted hex palettes, and art-direction notes so the AI matches your exact visual direction.

---

## 2. Vault & Asset Browser

The **Vault** lives in the left sidebar (`⇧⌘F`) alongside Spotlight search. Point it at your shader libraries, VJ clip packs, texture folders, 3D model folders, and audio stems — Krama indexes thousands of files in the background (10,000+ files in under half a second) into `~/Library/Application Support/Krama/` for instant search.

### Key Capabilities
- **Fuzzy instant search** across filenames, tags, folders, and types
- **Live shader thumbnails** & video preview frames in grid view
- **Dominant color & BPM metadata** filtering
- **Duplicate file detection**
- **Region screen capture straight into Vault** (`krm capture-region`)

### Example: Managing Your Vault via UI & CLI
**In the UI:** Open **Settings (`⌘,`) → General → Spotlight Search & Vault** and click **Add Vault Folder…** (or click **Reindex Vault**).

**Via `krm` CLI:**
```bash
# Add media & shader folders to the Vault and index them
krm vault add-folder ~/Movies/VJ-Loops
krm vault add-folder ~/Shaders
krm vault index

# Check Vault statistics
krm vault status

# Fuzzy search by query, tag, or BPM
krm vault search "plasma"
krm vault search --tag neon --bpm 128

# Tag an asset or set its BPM
krm vault tag ~/Movies/VJ-Loops/tunnel.mov neon,fast
krm vault bpm ~/Movies/VJ-Loops/tunnel.mov 128

# Find duplicate files across your library
krm vault duplicates

# Capture a macOS screen region straight into the Vault (and Moodboard)
krm capture-region --board true
```

---

Previous: [← 06 — Show Deck, Timeline & Live Shows](06-show-deck-and-live-shows.md) · Next: [**08 — Local AI, Vision & Agents →**](08-local-ai-and-agents.md)
