# Krama Patches to `Vendor/Satin`

This document tracks every local change Krama carries inside `Vendor/Satin/Sources/` on top of upstream `Fabric-Project/Satin` so fixes can be cleanly maintained and contributed upstream via focused PRs.

---

## 1. Linear Texture / sRGB PBR Correctness (Fix #60 — Avoid Double Gamma)

- **`Sources/Satin/Pipelines/Chunks/PixelInfoInitMaterial.metal`**
  - Linearizes only scalar `uniforms.baseColor.rgb` and vertex color `in.color.rgb` (`pow(max(..., 0.0f), 2.2f)`), leaving `baseColorMap.sample(...)` untouched so textures loaded with `.SRGB: true` (hardware sRGB→linear decode) are never double-gamma-darkened in either forward or deferred paths.
- **`Sources/Satin/Pipelines/Library/Pbr/PbrInit.metal`**
  - Removed the blanket `pixel.material.baseColor = pow(pixel.material.baseColor, 2.2);` line now that `PixelInfoInitMaterial.metal` initializes `pixel.material.baseColor` directly in linear space.
- **`Sources/Satin/Pipelines/Library/Pbr/Pbr.metal`**, **`Sources/Satin/Pipelines/Library/Pbr/PbrImageBasedLighting.metal`**
  - Included `PbrImageBasedLighting.metal` under `#if defined(USE_IBL) || (defined(HAS_REFRACTION_MAP) && defined(HAS_TRANSMISSION))` (and guarded `getIBLRadiance`/`pbrIndirectLighting` under `#if defined(USE_IBL)`) so `pbrScreenSpaceTransmission` is always declared even before async IBL textures finish baking.
  - Updated `sampleScreenSpaceRefraction` to consume linear HDR `rgba16Float` refraction targets directly instead of decoding tonemapped BGRA8 sRGB back to linear.

*Upstream PR candidate:* Satin PR supporting `.SRGB: true` `baseColorMap` / `emissiveMap` textures and linear HDR refraction targets without double-gamma.

---

## 2. HDR Exposure, Tone Mapping & Configurable Pipeline Control

- **`Sources/Satin/Constants/Tonemapping.swift`**
  - Marked `Tonemapping` as `Sendable`.
- **`Sources/Satin/Materials/StandardMaterial.swift`**, **`Sources/Satin/Materials/PhysicalMaterial.swift`**, **`Sources/Satin/Materials/SkyboxMaterial.swift`**, **`Sources/Satin/PostProcessing/Materials/DeferredLightingMaterial.swift`**
  - Exposed per-material `exposure` and `environmentTint` parameters (`PhysicalMaterialUniforms.metal`, `StandardMaterialUniforms.metal`, `Material.metal`, `PbrInDirectLighting.metal`, `PbrTonemap.metal`), allowing callers like Krama to set `tonemapping = .none`, `gammaCorrection = 0.0`, and `exposure = 1.0` for linear HDR `rgba16Float` scene rendering.
- **`Sources/Satin/Pipelines/Library/Tonemapping/Aces.metal`**
  - Fitted Stephen Hill ACES RRT+ODT curve with asymptotic highlight shoulder roll-off above `0.90` to prevent hard RGB `(255, 255, 255)` clipping on intense specular highlights.
- **`Sources/Satin/Core/RenderEncoder.swift`**
  - Exposed `deferredExposure`, `deferredEnvironmentTint`, `deferredTonemapping`, and `deferredGammaCorrection` for `DeferredLightingMaterial`.
- **`Sources/Satin/Pipelines/Materials/DeferredLighting/Shaders.metal`**
  - Guarded world normal reconstruction with `safeNormalize` against zero/NaN G-buffer normals and wired `DeferredLightingUniforms.exposure` & `environmentTint`.

---

## 3. Physical Transmission, Procedural Skybox, Shadows & IBL Stability

- **`Sources/Satin/Objects/IBLScene.swift`**
  - Serialized async environment/cubemap/diffuse/specular IBL GPU encoding on a dedicated `DispatchQueue` (`com.satin.iblscene.encode`) with 512 default cubemap/reflection resolution so rapid HDRI preset switching cannot race or crash Metal command encoding.
- **`Sources/Satin/Materials/PhysicalMaterial.swift`**, **`Sources/Satin/Shaders/PhysicalShader.swift`**, **`Sources/Satin/Pipelines/Materials/Physical/Shaders.metal`**, **`Sources/Satin/Pipelines/Library/Pbr/PbrEvaluate.metal`**, **`Sources/Satin/Pipelines/Library/Pbr/PbrUtilities.metal`**
  - Added screen-space transmission/refraction (`refractionTexture`, `refractionViewProjection`, dispersion & thickness attenuation), subsurface/sheen/clearcoat/anisotropy defines, and stable specular AA/BRDF evaluation.
- **`Sources/Satin/Materials/SkyboxMaterial.swift`**, **`Sources/Satin/Shaders/SkyboxShader.swift`**, **`Sources/Satin/Pipelines/Materials/Skybox/Shaders.metal`**
  - Added `PROCEDURAL_SKY` atmospheric sky/sun shader mode (`skyHorizonColor`, `skyZenithColor`, `sunColor`, `sunParams`) with horizon fade and rotation transform.
- **`Sources/Satin/Pipelines/Library/Shadow.metal`**, **`Sources/Satin/Pipelines/Library/RealtimeShadows.metal`**
  - 16-tap Vogel disk shadow sampling with interleaved gradient noise rotation + smooth frustum edge fade; `address::repeat` sampler for gobo/projector spotlight textures.
- **`Sources/Satin/Pipelines/Materials/Ssao/Shaders.metal`**
  - Guarded degenerate view normals / zero-length random rotation vectors in SSAO kernel reconstruction.
