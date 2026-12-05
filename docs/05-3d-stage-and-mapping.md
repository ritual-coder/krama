# 05 — 3D Stage & Projection Mapping

Switch to the **3D Stage Lens (`⌘6`)** to build, light, shade, and render real-time 3D scenes on Krama's **Satin 4× MSAA Linear HDR PBR** Metal renderer — then feed those 3D renders straight back into your 2D Patchbay, Show Deck, or Projection Mapping surfaces.

---

## 1. Satin Linear HDR PBR Pipeline

Every 3D scene rendered through `render3d` or the 3D Stage viewport supports:
- **4× MSAA** anti-aliased Linear HDR rendering
- **Directional shadows** & matte shadow-catching studio floor
- **Image-Based Lighting (IBL)** with studio HDRI skybox (`env3d`)
- **XeGTAO** screen-space ambient occlusion (SSAO)
- **Bokeh Depth of Field (DoF)**
- **Jimenez physically-based HDR bloom** (intensity, threshold, radius)
- **Filmic Tone Mapping:** `ACES`, `AgX`, or `None`
- **Debug / Inspection Passes:** `lit`, `wireframe`, `normals`, `uv`, `depth`, `albedo`, `roughness`, `metallic`

Configure global defaults in **Settings (`⌘,`) → 3D Stage** (or `[stage3d]` in `config.toml`).

---

## 2. Building a Modular 3D Scene Graph

3D scenes are assembled using **Spatial** nodes wired into a `render3d` node (whose output is a live 2D Metal texture + optional AOV pass ports!):

### Example: Procedural Torus + PBR Material + Light + Camera + Render
```bash
# 1. Create geometry, material, light, environment, camera, and renderer
krm node add shape3d torus
krm edit torus shape torus

krm node add mat3d chrome
krm edit chrome metallic 0.95
krm edit chrome roughness 0.12

krm node add light3d key_light
krm node add env3d studio_env
krm node add cam3d main_cam
krm node add render3d stage_out

# 2. Wire everything cleanly into render3d
krm connect chrome torus:material
krm connect torus stage_out
krm connect key_light stage_out
krm connect studio_env stage_out
krm connect main_cam stage_out:camera

# 3. Inspect depth or normal AOV passes directly!
krm node add monitor depth_probe
krm connect stage_out:depth depth_probe

# 4. Switch to the 3D Stage lens to orbit, frame, or use Quad View
krm lens stage3d
```

### Spatial Node Catalog
| Node Kind | What It Does |
|---|---|
| `shape3d` | Parametric 3D primitives (sphere, box, torus, cylinder, cone, plane, icosahedron) |
| `text3d` | Extruded 3D typography mesh |
| `model` | Imports **USD / USDZ / USDA / USDC**, **glTF / GLB**, **OBJ**, **Alembic (.abc)**, **PLY**, **STL**, and **CAD (.3dm, .step, .iges)** |
| `splat` | Real-time **3D Gaussian Splatting** (`.splat` / `.ply`) |
| `displace3d` | GPU heightmap & procedural vertex displacement |
| `trail3d` | Motion-extruded 3D ribbons & trails |
| `raymarch` | Signed Distance Field (SDF) / metaball raymarching |
| `clone` / `array3d` | GPU instanced cloning & geometric arrays |
| `particles3d` + `pointmat` | GPU particle simulation & point sprite shading |
| `merge3d` | Combines multiple 3D subgraphs into one scene |
| `mat3d` / `light3d` / `env3d` / `cam3d` | PBR materials, directional/point/spot lights, HDRI environments, cameras |
| `render3d` / `pass3d` | Rasterizes 3D scene to RGBA + Depth/Normal/Edge/Cryptomatte AOV passes |
| `draft` | Technical orthographic/isometric line drawings exported to **SVG, PDF, or G-code** |

---

## 3. Importing 3D Models & Capturing AOV Passes

```bash
# Preview any USDZ, glTF, GLB, OBJ, PLY, or STL file directly
krm preview ~/Models/sculpture.glb

# Export Depth, Normal, Edge, and Cryptomatte/ID AOV passes as PNGs
krm capture_passes ~/Desktop/aov_passes
```

---

## 4. Technical Drafting & Plotter Output (`DraftNode`)

`DraftNode` turns 3D geometry into crisp vector linework for pen plotters, laser cutters, and architectural plates:

```bash
krm node add draft blueprint
krm connect torus blueprint

# Export vector SVG, PDF, or G-code
krm draft export blueprint ~/Desktop/torus.svg
krm draft export blueprint ~/Desktop/torus.pdf
krm draft export blueprint ~/Desktop/torus.gcode

# Stream G-code to a connected USB plotter (explicit --confirm safety flag)
krm draft stream blueprint /dev/cu.usbserial-1410 --confirm true
```

---

## 5. Projection Mapping & Mesh Warp (`SurfaceNode`)

`SurfaceNode` (`surface`) maps any 2D texture, shader, video, or 3D render onto physical walls, sculptures, or multi-projector setups with 4-corner perspective pinning, Bézier/mesh warp grids (2×2 up to 12×12), soft-edge blending, and calibration grids.

### Example: Creating & Mapping a Surface
```bash
# Create a Surface Warp node and feed it your visuals
krm map node wall_left
krm connect plasma.glsl wall_left

# Adjust the 4 perspective corners (normalized 0...1)
krm map corner wall_left tl 0.05 0.08
krm map corner wall_left tr 0.92 0.04
krm map corner wall_left br 0.96 0.95
krm map corner wall_left bl 0.02 0.90

# Switch to a 4x4 curved mesh warp grid
krm map mesh wall_left 4 4

# Send the mapped surface straight to an external projector display
krm output open 2
krm connect wall_left output
```

Configure mesh subdivisions, soft-edge blend gamma, handle snapping, and default calibration grid in **Settings (`⌘,`) → Output & Mapping**.

---

Previous: [← 04 — Patchbay & Signal Routing](04-patchbay-and-signals.md) · Next: [**06 — Show Deck, Timeline & Live Shows →**](06-show-deck-and-live-shows.md)
