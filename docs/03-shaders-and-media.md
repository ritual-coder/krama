# 03 — Shaders, Media & Universal Monitor

Krama renders every 2D visual source — shaders, video clips, still images, cameras, screen captures, PDFs, and interactive WebKit views — into native Metal textures (`MTLTexture`) at up to 120 FPS.

---

## 1. Three Native Shader Formats

Krama supports three shader formats side by side and auto-generates Inspector controls from each shader's header.

### A. ISF 2.0 (`.fs`) — Recommended for Filters & Generators
Uses the standard Interactive Shader Format JSON header and writes `gl_FragColor`. Krama compiles ISF to native Metal via `glslang` + `SPIRV-Cross`.

```glsl
/*{
    "DESCRIPTION": "Water ripples over an input texture",
    "ISFVSN": "2",
    "INPUTS": [
        { "NAME": "inputImage", "TYPE": "image" },
        { "NAME": "strength", "TYPE": "float", "MIN": 0.0, "MAX": 0.05, "DEFAULT": 0.012 },
        { "NAME": "waves", "TYPE": "float", "MIN": 1.0, "MAX": 60.0, "DEFAULT": 18.0 },
        { "NAME": "tint", "TYPE": "color", "DEFAULT": [0.98, 0.03, 0.24, 1.0] }
    ]
}*/

void main() {
    vec2 uv = isf_FragNormCoord;
    vec2 d = uv - vec2(0.5);
    float r = length(d * vec2(RENDERSIZE.x / RENDERSIZE.y, 1.0));
    vec2 bend = normalize(d + 1e-6) * sin(r * waves * 6.2832 - TIME * 4.0) * strength;
    gl_FragColor = IMG_NORM_PIXEL(inputImage, uv + bend) * tint;
}
```
> **Note:** ISF `"TYPE": "color"` defaults must be 4-float RGBA arrays (`[r, g, b, a]`). Optional vertex shaders (`.vs` with matching stem, like `examples/blur.fs` + `examples/blur.vs`) are automatically paired.

### B. Shadertoy GLSL (`.glsl`)
Uses a compact `/* krama ... */` TOML header for Inspector controls and standard `mainImage(out vec4 fragColor, in vec2 fragCoord)`:

```glsl
/* krama
krama = 1
about = "Soft plasma waves"

[settings.scale]
type = "number"
range = "1...20"
default = 6

[settings.warm]
type = "colour"
default = "#FB083E"
*/

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 uv = fragCoord / iResolution.xy;
    float v = 0.5 + 0.5 * sin(uv.x * scale + iTime) * cos(uv.y * scale - iTime);
    fragColor = vec4(warm.rgb * v, 1.0);
}
```

### C. Native Metal (`.metal`)
Compiles straight through Apple's Metal compiler with zero translation overhead:

```metal
/* krama
krama = 1
about = "Concentric rings"

[settings.ring_count]
type = "number"
range = "1...60"
default = 15

[settings.color]
type = "colour"
default = "#08FCFA"

[settings.hard]
type = "switch"
default = false
*/

float4 krama(float2 uv, KramaInfo k, KramaSettings s) {
    float2 p = (uv - 0.5) * float2(k.resolution.x / k.resolution.y, 1.0);
    float w = 0.5 + 0.5 * sin(s.ring_count * 6.2832 * length(p) - k.time * 4.0);
    if (s.hard) w = step(0.5, w);
    return float4(s.color.rgb * w, 1.0);
}
```

### Try the Built-In Examples
```bash
krm preview examples/plasma.glsl
krm preview examples/rings.metal
krm preview examples/ripple.fs
krm preview examples/lygia_fbm.fs
krm preview examples/trails.fs
```

---

## 2. Built-In GPU Texture Nodes

You don't have to write shader code for common generators and effects — create built-in Metal texture nodes directly from the Patchbay `Nodes → Texture` menu or CLI:

| Node Kind | Purpose | Example |
|---|---|---|
| `noise` | Simplex / Perlin / Worley / FBM procedural noise | `krm node add noise n1` |
| `ramp` | Linear / radial / angular multi-stop gradient | `krm node add ramp grad` |
| `shape2d` | Crisp SDF 2D shapes (circle, rect, polygon, star, ring) | `krm node add shape2d disc` |
| `color` | Solid RGBA color generator | `krm node add color bg` |
| `mask` | Soft/hard geometric & luma masking | `krm node add mask m1` |
| `feedback` | Frame-delay trails & feedback loops | `krm node add feedback fb` |
| `transform` | Translate, rotate, scale, tile, mirror | `krm node add transform xf` |
| `level` | Brightness, contrast, gamma, saturation, exposure | `krm node add level grade` |
| `blur` | Separable Gaussian blur | `krm node add blur soft` |
| `displace` | UV displacement driven by a second texture | `krm node add displace warp` |
| `edge` / `outline` | Sobel edge detect & Jump Flood (JFA) toon outlines | `krm node add outline rim` |
| `key` | Chroma-key & luma-key transparency | `krm node add key green` |
| `lut` | 3D `.cube` LUT color grading | `krm node add lut film` |

---

## 3. Media, Camera, Screen Capture & Web Panes

```bash
# Open images, videos, audio, Markdown, or PDFs
krm preview ~/Movies/loop.mov
krm preview ~/Pictures/texture.png

# Open a beat-synced clip node with quantization & autopilot
krm clip ~/Movies/loop.mov

# List cameras and open live MacBook / Continuity / USB camera
krm camera list
krm camera open

# List capturable macOS windows and capture one live via ScreenCaptureKit
krm windows
krm capture Safari

# Open an interactive WebKit pane (Three.js, p5.js, Hydra, dashboards)
krm web open https://threejs.org/examples/webgl_animation_keyframes.html
krm web eval web1 "document.title"
krm web extract-shader web1
```

---

## 4. Universal Pass-Through `MonitorNode`

`MonitorNode` (`monitor`) is a polymorphic pass-through probe you can insert on **any wire** — texture, control signal, data table, or 3D scene — without altering what flows downstream.

### What It Shows Automatically
- **Texture input:** Zero-stall 32×24 GPU downsample displaying a live **RGB / Luma histogram**, per-channel min/mean/max statistics, and a **4×4 pixel value matrix** (while downstream wires still receive the full-resolution untouched texture!).
- **Signal input:** Live **Float64**, **DMX (0–255)**, **MIDI (0–127)**, **Hex**, instantaneous velocity, and a scrolling sample tape log.
- **3D scene input:** Houdini-style live **vertex & attribute spreadsheet** (position, normal, UV, material counts).
- **Patchbay card:** Renders crisp native SwiftUI readouts right on the node card.

### Example
```bash
# Attach a Monitor directly to an existing node
krm monitor plasma.glsl

# Or create an empty monitor and wire any node into it
krm node add monitor probe1
krm connect lfo1 probe1
```

---

Previous: [← 02 — Workbench & Terminal](02-workbench-and-terminal.md) · Next: [**04 — Patchbay & Signal Routing →**](04-patchbay-and-signals.md)
