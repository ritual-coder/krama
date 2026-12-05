# 01 — Getting Started

Welcome to **Krama**, a terminal-native GPU creative studio for Apple Silicon (macOS 15+). This guide walks through installation, workspace anatomy, core shortcuts, themes, and automatic updates.

---

## 1. Installing Krama

### From the `.dmg` Installer
1. Download `Krama-0.1.0-arm64.dmg` from [GitHub Releases](https://github.com/ritual-coder/krama/releases/latest).
2. Open the disk image and drag **`Krama.app`** to **`Applications`**.
3. Open **Krama** from `Applications`.
   - If macOS shows an ad-hoc signature warning on first launch, right-click `Krama.app` → **Open**, or run:
     ```bash
     xattr -dr com.apple.quarantine /Applications/Krama.app
     ```
4. *(Optional)* Make `krm` available in external terminal apps too (inside Krama's built-in terminal it is already on `$PATH`):
   ```bash
   sudo ln -sf /Applications/Krama.app/Contents/MacOS/krm /usr/local/bin/krm
   ```

### From Source
```bash
git clone https://github.com/ritual-coder/krama.git
cd krama
swift build -c release --product krama
swift build -c release --product krm
.build/release/krama
```

---

## 2. Studio Anatomy

When Krama launches in **Studio Layout** (default), the window has five coordinated zones:

| Zone | Purpose | Toggle |
|---|---|---|
| **Top Studio Toolbar** | Brand/About button, lens switcher (`Work`, `Patch`, `Board`, `Stage`), split/tree actions, panel toggles, `Undo`/`Redo`, `Output`/`Blackout`, `REC`, `Show` lock, Master Transport, BPM/Tap Tempo, Clock Sync, Settings | View → Studio Layout |
| **Left Sidebar** | Active Panes list (select, solo, minimize, send to output, close) + Spotlight File Search & Vault Browser | `⇧⌘F` |
| **Center Canvas** | Displays the active Lens: **Workbench**, **Patchbay**, **Moodboard**, or **3D Stage** | `⌘1` / `⌘2` / `⌘3` / `⌘6` |
| **Right Inspector** | Live parameter sliders, color pickers, inputs/wires, Bus patches, OSC routing, and history snapshots for the focused node | `⌘I` |
| **Bottom Dock & Status Bar** | Optional **Show Deck / Timeline** (`⌘4`), **Control Surface** (`⌘5`), minimized pane chips, FPS/GPU readout | `⌘4` / `⌘5` |

---

## 3. Essential Keyboard Shortcuts

| Shortcut | Action |
|---|---|
| `⌘K` | Open Command Palette (fuzzy search every command & action) |
| `⌘1` / `⌘2` / `⌘3` / `⌘6` | Switch Lens: Workbench / Patchbay / Moodboard / 3D Stage |
| `⌘4` / `⌘5` | Toggle Show Deck / Control Surface |
| `⌘D` / `⇧⌘D` | Split focused pane Right / Down |
| `⌘B` | Organize preview panes into a balanced Binary Tree |
| `⌘]` / `⌘[` | Focus Next / Previous pane |
| `⌘M` / `⌘W` | Minimize / Close focused pane |
| `⌘E` | Open focused shader in live Code Editor |
| `⌘S` | Save active Code Editor (recompiles & hot-reloads shader) |
| `⇧⌘S` / `⌘O` | Save / Open Studio Workspace (`.studio.toml`) |
| `⌘Z` / `⇧⌘Z` | Undo / Redo parameter edit |
| `⇧⌘M` | Create a new multi-layer Mix node |
| `⇧⌘A` / `⇧⌘K` | Send workspace context to AI agent / Ask agent to rewrite code |
| `⇧⌘↩` | Toggle Show Mode safety lock |
| `⌘,` | Open Settings (General tab) |

---

## 4. Themes & Appearance

Krama ships with the signature **Krama** theme by default — anchored on warm obsidian (`#090907`) with the logo's 10-color spectrum (`#FB083E` Neon Red primary accent, `#08FCFA` Cyan secondary accent, and 8 distinct semantic node category colors).

### Built-In Themes
`krama` *(default)* · `system` · `dark` · `light` · `minimal` · `y2k` · `retro` · plus any **Ghostty** theme!

**In the UI:** Open **Settings (`⌘,`) → Appearance**, click any theme card, or use **Import Ghostty Theme…** / **From Ghostty**.

**Via `krm` CLI:**
```bash
# List built-in & available Ghostty themes
krm theme list

# Switch to Krama's signature obsidian theme (saved to config.toml)
krm theme set krama

# Try Cyber-Deck or Retro CRT
krm theme set y2k
krm theme set retro

# Import any Ghostty theme by name or file path
krm theme import-ghostty "TokyoNight"

# Live-reload manual edits to ~/Library/Application Support/Krama/config.toml
krm theme reload
```

---

## 5. Workspaces & Templates

A workspace file (`.studio.toml`) captures your nodes, wires, parameter values, Bus patches, macros, groups, cues, Show Deck slots, Moodboard items, active lens, transport tempo, and theme state.

**In the UI:** `File → Save Workspace…` (`⇧⌘S`) and `File → Open Workspace…` (`⌘O`).

**Via `krm` CLI:**
```bash
# List starter templates
krm studio templates

# Create a new workspace from a template
krm studio new vj-starter

# Save and reload a studio file
krm studio save ~/Shows/set1.studio.toml
krm studio load ~/Shows/set1.studio.toml

# Export your current Patchbay graph as a runnable shell script
krm studio export-script
```

---

## 6. Software Updates

Krama checks `ritual-coder/krama` on GitHub Releases automatically so you stay up to date without hunting for links.

**Configure in Settings (`⌘,`) → General → Software Updates:**
- **Automatically check for updates** *(on by default)* — checks on launch and every 24 hours.
- **Automatically install updates** *(off by default)*:
  - When **OFF** and a new release is found, Krama opens a non-intrusive **floating update reminder window** showing the version change, release notes, **Install Update**, **Remind Me Later**, and **Skip Version**.
  - When **ON**, Krama downloads the new `.dmg`, replaces `Krama.app` in place, and relaunches automatically.
- You can also trigger a check manually via **Krama → Check for Updates…** in the menu bar or **Check for Updates Now** in Settings.

---

Next: [**02 — Workbench & Terminal →**](02-workbench-and-terminal.md)
