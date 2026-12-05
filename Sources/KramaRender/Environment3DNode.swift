import CoreGraphics
import Foundation
import ImageIO
import KramaCore
import Metal
import simd

/// Snapshot of an `Environment3DNode` consumed by `SatinStageRenderer` and `Render3DNode`.
public struct Environment3DDescriptor: @unchecked Sendable {
    public enum Preset: String, CaseIterable, Sendable {
        case studioSoftbox = "Studio Softbox"
        case coastalSky = "Coastal Sky"
        case daylightSky = "Daylight Sky"
        case neonCyber = "Neon Cyberpunk"
        case warmSunset = "Warm Sunset"
        case darkMinimal = "Dark Minimal"
        case customHDRI = "Custom HDRI"
    }

    public var preset: Preset
    public var exposure: Float
    public var rotationDegrees: Float
    public var showSkybox: Bool
    public var tint: SIMD3<Float>
    public var skyHorizonColor: SIMD3<Float>
    public var skyZenithColor: SIMD3<Float>
    public var sunColor: SIMD3<Float>
    public var sunElevation: Float
    public var sunAzimuth: Float
    public var sunIntensity: Float
    public var equirectTexture: MTLTexture?
    public var textureRevision: UInt64

    public init(
        preset: Preset = .studioSoftbox,
        exposure: Float = 1.0,
        rotationDegrees: Float = 0.0,
        showSkybox: Bool = true,
        tint: SIMD3<Float> = SIMD3(1, 1, 1),
        skyHorizonColor: SIMD3<Float> = SIMD3(0.847, 0.604, 0.416),
        skyZenithColor: SIMD3<Float> = SIMD3(0.106, 0.208, 0.361),
        sunColor: SIMD3<Float> = SIMD3(1.0, 0.878, 0.659),
        sunElevation: Float = 18.0,
        sunAzimuth: Float = 28.0,
        sunIntensity: Float = 1.2,
        equirectTexture: MTLTexture? = nil,
        textureRevision: UInt64 = 1
    ) {
        self.preset = preset
        self.exposure = exposure
        self.rotationDegrees = rotationDegrees
        self.showSkybox = showSkybox
        self.tint = tint
        self.skyHorizonColor = skyHorizonColor
        self.skyZenithColor = skyZenithColor
        self.sunColor = sunColor
        self.sunElevation = sunElevation
        self.sunAzimuth = sunAzimuth
        self.sunIntensity = sunIntensity
        self.equirectTexture = equirectTexture
        self.textureRevision = textureRevision
    }
}

/// Spatial **Environment** node providing procedural studio/sky/neon/sunset HDRI lighting,
/// custom `.hdr`/`.exr`/image equirectangular maps, or live wired Krama textures (`map` input)
/// for real-time Satin PBR IBL reflections & Skybox dome rendering.
@MainActor
public final class Environment3DNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["map"]

    public static let defaultParams: [String: ParamValue] = [
        "preset": .string(Environment3DDescriptor.Preset.studioSoftbox.rawValue),
        "hdri_file": .string(""),
        "exposure": .float(1.0),
        "rotation": .float(0.0),
        "show_skybox": .bool(true),
        "tint": .string("#FFFFFFFF"),
        "sky_horizon_color": .string("#D89A6AFF"),
        "sky_zenith_color": .string("#1B355CFF"),
        "sun_color": .string("#FFE0A8FF"),
        "sun_elevation": .float(18.0),
        "sun_azimuth": .float(28.0),
        "sun_intensity": .float(1.2),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?
    public private(set) var stageRevision: UInt64 = 1

    private let context: RenderContext
    private var dirty = true
    private var wiredMap: MTLTexture?
    private var generatedEquirect: MTLTexture?
    private var textureRevision: UInt64 = 1
    private var needsRebuildEquirect = true

    private var preset: Environment3DDescriptor.Preset = .studioSoftbox
    private var hdriFile: String = ""
    private var exposure: Double = 1.0
    private var rotation: Double = 0.0
    private var showSkybox: Bool = true
    private var tintHex: String = "#FFFFFFFF"
    private var skyHorizonHex: String = "#D89A6AFF"
    private var skyZenithHex: String = "#1B355CFF"
    private var sunColorHex: String = "#FFE0A8FF"
    private var sunElevation: Double = 18.0
    private var sunAzimuth: Double = 28.0
    private var sunIntensity: Double = 1.2

    private lazy var previewPipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.tonemapMetalSource, options: nil),
              let vs = lib.makeFunction(name: "envPrevVS"),
              let fs = lib.makeFunction(name: "envPrevFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: 512, height: 256)
        self.statusBadge = preset.rawValue
        rebuildEquirectIfNeeded()
    }

    public var needsRender: Bool { dirty }

    public func markDirty() {
        dirty = true
    }

    public var descriptor: Environment3DDescriptor {
        rebuildEquirectIfNeeded()
        let t = RGBColor(hex: tintHex) ?? RGBColor(r: 1, g: 1, b: 1, a: 1)
        let sh = RGBColor(hex: skyHorizonHex) ?? RGBColor(r: 0.847, g: 0.604, b: 0.416, a: 1)
        let sz = RGBColor(hex: skyZenithHex) ?? RGBColor(r: 0.106, g: 0.208, b: 0.361, a: 1)
        let sc = RGBColor(hex: sunColorHex) ?? RGBColor(r: 1.0, g: 0.878, b: 0.659, a: 1)
        return Environment3DDescriptor(
            preset: preset,
            exposure: Float(exposure),
            rotationDegrees: Float(rotation),
            showSkybox: showSkybox,
            tint: SIMD3(Float(t.r), Float(t.g), Float(t.b)),
            skyHorizonColor: SIMD3(Float(sh.r), Float(sh.g), Float(sh.b)),
            skyZenithColor: SIMD3(Float(sz.r), Float(sz.g), Float(sz.b)),
            sunColor: SIMD3(Float(sc.r), Float(sc.g), Float(sc.b)),
            sunElevation: Float(sunElevation),
            sunAzimuth: Float(sunAzimuth),
            sunIntensity: Float(sunIntensity),
            equirectTexture: wiredMap ?? generatedEquirect,
            textureRevision: textureRevision
        )
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let next = textures["map"]
        if next !== wiredMap {
            wiredMap = next
            textureRevision &+= 1
            stageRevision &+= 1
            dirty = true
            statusBadge = next != nil ? "Wired Map" : preset.rawValue
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("preset", .choice(Environment3DDescriptor.Preset.allCases.map(\.rawValue)), "Built-in HDRI environment or Custom HDRI file", group: "Environment"),
            ParamSpec("hdri_file", .text, "Path to custom equirectangular image (.hdr, .exr, .png, .jpg)", group: "Environment"),
            ParamSpec("exposure", .number(0...5), "IBL & skybox exposure multiplier", group: "Environment", step: 0.05),
            ParamSpec("rotation", .number(-180...180), "Horizontal IBL / skybox rotation in degrees", group: "Environment", step: 1.0),
            ParamSpec("show_skybox", .bool, "Draw environment skybox dome behind the 3D scene", group: "Environment"),
            ParamSpec("tint", .color, "Environment IBL tint color (RGBA, animated live without cubemap re-bake)", group: "Environment"),
            ParamSpec("sky_horizon_color", .color, "Coastal Sky horizon gradient color (RGBA)", group: "Coastal Sky"),
            ParamSpec("sky_zenith_color", .color, "Coastal Sky zenith gradient color (RGBA)", group: "Coastal Sky"),
            ParamSpec("sun_color", .color, "Coastal Sky solar glow tint (RGBA)", group: "Coastal Sky"),
            ParamSpec("sun_elevation", .number(-15...89), "Coastal Sky solar elevation above horizon (degrees)", group: "Coastal Sky", step: 0.5),
            ParamSpec("sun_azimuth", .number(-180...180), "Coastal Sky solar azimuth angle (degrees)", group: "Coastal Sky", step: 1.0),
            ParamSpec("sun_intensity", .number(0...5), "Coastal Sky solar glow intensity", group: "Coastal Sky", step: 0.05),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? { Self.defaultParams[name] }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "preset": .string(preset.rawValue)
        case "hdri_file": .string(hdriFile)
        case "exposure": .float(exposure)
        case "rotation": .float(rotation)
        case "show_skybox": .bool(showSkybox)
        case "tint": .string(tintHex)
        case "sky_horizon_color": .string(skyHorizonHex)
        case "sky_zenith_color": .string(skyZenithHex)
        case "sun_color": .string(sunColorHex)
        case "sun_elevation": .float(sunElevation)
        case "sun_azimuth": .float(sunAzimuth)
        case "sun_intensity": .float(sunIntensity)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("preset", .string(let s)):
            if let p = Environment3DDescriptor.Preset.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }), p != preset {
                preset = p
                needsRebuildEquirect = true
            }
        case ("hdri_file", .string(let s)):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != hdriFile {
                hdriFile = trimmed
                if !hdriFile.isEmpty { preset = .customHDRI }
                needsRebuildEquirect = true
            }
        case ("exposure", .float(let v)): exposure = min(max(v, 0), 5)
        case ("rotation", .float(let v)): rotation = min(max(v, -180), 180)
        case ("show_skybox", .bool(let b)): showSkybox = b
        case ("tint", .string(let s)):
            if let c = RGBColor(hex: s) { tintHex = c.hex }
        case ("sky_horizon_color", .string(let s)):
            if let c = RGBColor(hex: s) { skyHorizonHex = c.hex }
        case ("sky_zenith_color", .string(let s)):
            if let c = RGBColor(hex: s) { skyZenithHex = c.hex }
        case ("sun_color", .string(let s)):
            if let c = RGBColor(hex: s) { sunColorHex = c.hex }
        case ("sun_elevation", .float(let v)):
            sunElevation = min(max(v, -15), 89)
        case ("sun_azimuth", .float(let v)):
            sunAzimuth = min(max(v, -180), 180)
        case ("sun_intensity", .float(let v)):
            sunIntensity = min(max(v, 0), 5)
        default: return
        }
        statusBadge = wiredMap != nil ? "Wired Map" : preset.rawValue
        stageRevision &+= 1
        dirty = true
    }

    private func rebuildEquirectIfNeeded() {
        guard needsRebuildEquirect else { return }
        needsRebuildEquirect = false
        if preset == .customHDRI, !hdriFile.isEmpty,
           let loaded = Self.loadEquirectTexture(from: hdriFile, device: context.device) {
            generatedEquirect = loaded
        } else {
            generatedEquirect = Self.makeProceduralHDRI(preset: preset, device: context.device)
        }
        textureRevision &+= 1
    }

    private struct EnvPreviewUniforms {
        var params: SIMD4<Float>     // x=exposure, y=rotationFrac, z=isCoastalSky, w=sunIntensity
        var tint: SIMD4<Float>       // rgb=tint
        var horizon: SIMD4<Float>    // rgb=skyHorizon
        var zenith: SIMD4<Float>     // rgb=skyZenith
        var sunColor: SIMD4<Float>   // rgb=sunColor
        var sunDir: SIMD4<Float>     // xyz=sunDir
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard dirty else { return }
        dirty = false
        rebuildEquirectIfNeeded()
        guard let dst = outputTexture, let src = wiredMap ?? generatedEquirect, let pso = previewPipeline else { return }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.05, 0.06, 0.08, 1.0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        let t = RGBColor(hex: tintHex) ?? RGBColor(r: 1, g: 1, b: 1, a: 1)
        let sh = RGBColor(hex: skyHorizonHex) ?? RGBColor(r: 0.847, g: 0.604, b: 0.416, a: 1)
        let sz = RGBColor(hex: skyZenithHex) ?? RGBColor(r: 0.106, g: 0.208, b: 0.361, a: 1)
        let sc = RGBColor(hex: sunColorHex) ?? RGBColor(r: 1.0, g: 0.878, b: 0.659, a: 1)
        let el = Float(sunElevation) * .pi / 180.0
        let az = Float(sunAzimuth) * .pi / 180.0
        let sDir = simd_normalize(SIMD3<Float>(cos(el) * sin(az), sin(el), cos(el) * cos(az)))
        let isCoastal: Float = (wiredMap == nil && preset == .coastalSky) ? 1.0 : 0.0
        var u = EnvPreviewUniforms(
            params: SIMD4(Float(exposure), Float(rotation / 360.0), isCoastal, Float(sunIntensity)),
            tint: SIMD4(Float(t.r), Float(t.g), Float(t.b), 1.0),
            horizon: SIMD4(Float(sh.r), Float(sh.g), Float(sh.b), 1.0),
            zenith: SIMD4(Float(sz.r), Float(sz.g), Float(sz.b), 1.0),
            sunColor: SIMD4(Float(sc.r), Float(sc.g), Float(sc.b), 1.0),
            sunDir: SIMD4(sDir.x, sDir.y, sDir.z, 0.0)
        )
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentBytes(&u, length: MemoryLayout<EnvPreviewUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    /// Loads an equirectangular `.hdr`/`.exr`/`.png`/`.jpg` file into an `.rgba16Float` Metal texture.
    public static func loadEquirectTexture(from path: String, device: MTLDevice) -> MTLTexture? {
        let expanded = (path as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let w = min(max(cg.width, 64), 1024)
        let h = min(max(cg.height, 32), 512)
        var rgba = [Float](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(data: &rgba, width: w, height: h, bitsPerComponent: 32, bytesPerRow: w * 16, space: colorSpace, bitmapInfo: bitmapInfo) else {
            return nil
        }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        var halfs = [Float16](repeating: 0, count: w * h * 4)
        for i in 0..<rgba.count { halfs[i] = Float16(max(0, min(64, rgba[i]))) }
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }
        halfs.withUnsafeBytes { raw in
            if let ptr = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: ptr, bytesPerRow: w * 4 * MemoryLayout<Float16>.stride)
            }
        }
        return tex
    }

    /// Analytical 1024×512 `.rgba16Float` high-contrast studio HDRI generators aligned with Satin's
    /// cubemap convention (`u = atan2(z, x) / 2π + 0.5`, so `+Z` camera-side = `u = 0.75`).
    /// Built with deep negative-fill studio walls and razor-sharp light strips across the front-reflection
    /// hemisphere so flat and curved chrome reflects crisp, high-contrast studio streaks.
    public static func makeProceduralHDRI(preset: Environment3DDescriptor.Preset, tint: SIMD3<Float> = SIMD3(1, 1, 1), device: MTLDevice) -> MTLTexture? {
        let w = 1024
        let h = 512
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
        desc.usage = [.shaderRead]
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else { return nil }

        @inline(__always)
        func smoothstep(_ e0: Float, _ e1: Float, _ x: Float) -> Float {
            let t = min(max((x - e0) / max(e1 - e0, 1e-5), 0), 1)
            return t * t * (3 - 2 * t)
        }
        @inline(__always)
        func rectPanel(u: Float, v: Float, cu: Float, cv: Float, hw: Float, hh: Float, edge: Float = 0.004) -> Float {
            var du = u - cu
            if du > 0.5 { du -= 1.0 }
            if du < -0.5 { du += 1.0 }
            let dv = v - cv
            let mx = 1.0 - smoothstep(hw - edge, hw + edge, abs(du))
            let my = 1.0 - smoothstep(hh - edge, hh + edge, abs(dv))
            return mx * my
        }
        @inline(__always)
        func angledPanel(u: Float, v: Float, cu: Float, cv: Float, hw: Float, hh: Float, angleRad: Float, edge: Float = 0.0035) -> Float {
            var du = u - cu
            if du > 0.5 { du -= 1.0 }
            if du < -0.5 { du += 1.0 }
            let dv = v - cv
            let ca = cos(angleRad)
            let sa = sin(angleRad)
            let rx = du * ca - dv * sa
            let ry = du * sa + dv * ca
            let mx = 1.0 - smoothstep(hw - edge, hw + edge, abs(rx))
            let my = 1.0 - smoothstep(hh - edge, hh + edge, abs(ry))
            return mx * my
        }

        var pixels = [Float16](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            let v = (Float(y) + 0.5) / Float(h)
            let theta = v * Float.pi
            let sinT = sin(theta)
            let cosT = cos(theta)
            for x in 0..<w {
                let u = (Float(x) + 0.5) / Float(w)
                // Match Satin Cubemap/Shaders.metal: u = atan2(dir.z, dir.x) / (2π) + 0.5
                let phi = (u - 0.5) * 2.0 * Float.pi
                let dir = simd_float3(sinT * cos(phi), cosT, sinT * sin(phi))
                let upT = max(0, min(1, dir.y * 0.5 + 0.5))
                var col: SIMD3<Float>

                switch preset {
                case .coastalSky:
                    // Soft neutral coastal sky-dome IBL: gentle horizon-to-zenith gradient + soft broad solar lobe,
                    // dark ocean-slate ground hemisphere, zero harsh rectangular softbox strips.
                    // Live color temperature / gradient tinting happens per-frame in shader with zero re-bake.
                    let zenith = SIMD3<Float>(0.36, 0.44, 0.58)
                    let horizon = SIMD3<Float>(0.78, 0.74, 0.68)
                    let skyGrad = simd_mix(horizon, zenith, SIMD3(repeating: pow(max(0, dir.y), 0.55)))
                    let ground = SIMD3<Float>(0.025, 0.030, 0.040)
                    let horizonEdge = smoothstep(-0.08, 0.08, dir.y)
                    col = simd_mix(ground, skyGrad, SIMD3(repeating: horizonEdge))
                    let sunDot = max(0, simd_dot(dir, simd_normalize(SIMD3(0.42, 0.32, 0.85))))
                    col += SIMD3(1.1, 1.02, 0.90) * pow(sunDot, 10.0)
                    col += SIMD3(2.2, 2.0, 1.75) * pow(sunDot, 48.0)

                case .daylightSky:
                    let sky = simd_mix(SIMD3(0.58, 0.76, 0.96), SIMD3(0.09, 0.30, 0.86), SIMD3(repeating: pow(max(0, dir.y), 0.55)))
                    let ground = SIMD3<Float>(0.05, 0.055, 0.06)
                    let horizonEdge = smoothstep(-0.012, 0.012, dir.y)
                    col = simd_mix(ground, sky, SIMD3(repeating: horizonEdge))
                    let sun = max(0, simd_dot(dir, simd_normalize(SIMD3(0.45, 0.58, 0.68))))
                    col += SIMD3(20.0, 18.0, 14.5) * smoothstep(0.993, 0.998, sun)
                    col += SIMD3(2.4, 2.1, 1.8) * pow(sun, 18.0)
                    col += SIMD3(2.8, 2.9, 3.1) * rectPanel(u: u, v: v, cu: 0.72, cv: 0.36, hw: 0.12, hh: 0.032, edge: 0.012)
                    col += SIMD3(2.4, 2.5, 2.8) * rectPanel(u: u, v: v, cu: 0.84, cv: 0.42, hw: 0.08, hh: 0.025, edge: 0.012)

                case .neonCyber:
                    // Obsidian negative-fill studio + razor-sharp neon light tubes placed directly in
                    // the camera-side (+Z, u ≈ 0.75) reflection window and side rims for unmistakable mirror chrome!
                    let floorCol = SIMD3<Float>(0.004, 0.004, 0.010)
                    let wallCol = SIMD3<Float>(0.008, 0.007, 0.020)
                    col = simd_mix(floorCol, wallCol, SIMD3(repeating: smoothstep(-0.010, 0.010, dir.y)))
                    // Razor-thin electric horizon line
                    let horizonLine = exp(-abs(dir.y) * 140.0)
                    col += SIMD3(0.12, 2.8, 4.2) * horizonLine
                    // Front-camera reflection array (u ≈ 0.64..0.86, v ≈ 0.24..0.68) with deep black gaps between strips:
                    // 1. Crisp diagonal electric cyan tube cutting across center-left front reflections
                    col += SIMD3(0.08, 13.5, 16.0) * angledPanel(u: u, v: v, cu: 0.725, cv: 0.50, hw: 0.011, hh: 0.24, angleRad: 0.42, edge: 0.003)
                    // 2. Crisp diagonal hot-magenta tube cutting across center-right front reflections
                    col += SIMD3(15.0, 0.25, 8.8) * angledPanel(u: u, v: v, cu: 0.785, cv: 0.52, hw: 0.010, hh: 0.23, angleRad: 0.42, edge: 0.003)
                    // 3. Sharp pure white-cyan specular rib slicing high across the front face
                    col += SIMD3(11.0, 14.0, 16.0) * angledPanel(u: u, v: v, cu: 0.752, cv: 0.41, hw: 0.075, hh: 0.008, angleRad: -0.18, edge: 0.0025)
                    // 4. Lower crisp violet-cyan reflection bar (catches slightly elevated camera looking down at vertical faces)
                    col += SIMD3(0.30, 8.5, 13.5) * angledPanel(u: u, v: v, cu: 0.750, cv: 0.60, hw: 0.090, hh: 0.009, angleRad: 0.14, edge: 0.0025)
                    // 5. Outer front-left & front-right vertical neon pillars
                    col += SIMD3(13.0, 0.20, 7.5) * rectPanel(u: u, v: v, cu: 0.635, cv: 0.45, hw: 0.014, hh: 0.22, edge: 0.0035)
                    col += SIMD3(0.10, 12.5, 15.0) * rectPanel(u: u, v: v, cu: 0.865, cv: 0.45, hw: 0.014, hh: 0.22, edge: 0.0035)
                    // 6. Overhead studio light rail & side/rear rim tubes for bevels & extruded walls
                    col += SIMD3(8.5, 10.5, 13.5) * rectPanel(u: u, v: v, cu: 0.75, cv: 0.16, hw: 0.16, hh: 0.018, edge: 0.004)
                    col += SIMD3(0.15, 11.0, 14.0) * rectPanel(u: u, v: v, cu: 0.50, cv: 0.44, hw: 0.018, hh: 0.20, edge: 0.004)
                    col += SIMD3(12.5, 0.30, 7.8) * rectPanel(u: u, v: v, cu: 0.00, cv: 0.44, hw: 0.018, hh: 0.20, edge: 0.004)
                    col += SIMD3(4.5, 6.5, 10.0) * rectPanel(u: u, v: v, cu: 0.25, cv: 0.34, hw: 0.14, hh: 0.016, edge: 0.004)

                case .warmSunset:
                    let ground = SIMD3<Float>(0.015, 0.010, 0.014)
                    let sky = simd_mix(SIMD3(0.95, 0.30, 0.10), SIMD3(0.06, 0.10, 0.28), SIMD3(repeating: pow(max(0, dir.y), 0.45)))
                    col = simd_mix(ground, sky, SIMD3(repeating: smoothstep(-0.010, 0.010, dir.y)))
                    col += SIMD3(3.2, 1.05, 0.28) * exp(-abs(dir.y) * 32.0)
                    let sun = max(0, simd_dot(dir, simd_normalize(SIMD3(0.32, 0.16, 0.93))))
                    col += SIMD3(20.0, 9.0, 2.5) * smoothstep(0.992, 0.997, sun)
                    col += SIMD3(3.4, 1.35, 0.45) * pow(sun, 16.0)
                    col += SIMD3(5.5, 2.5, 1.1) * rectPanel(u: u, v: v, cu: 0.68, cv: 0.44, hw: 0.08, hh: 0.015, edge: 0.006)
                    col += SIMD3(4.2, 1.8, 0.9) * rectPanel(u: u, v: v, cu: 0.82, cv: 0.52, hw: 0.07, hh: 0.012, edge: 0.006)

                case .darkMinimal:
                    // Luxury watch / automotive studio: pitch-black negative fill + razor-sharp white/silver light ribs
                    col = simd_mix(SIMD3(0.003, 0.003, 0.005), SIMD3(0.012, 0.014, 0.019), SIMD3(repeating: upT))
                    col += SIMD3(14.0, 14.5, 15.5) * angledPanel(u: u, v: v, cu: 0.725, cv: 0.50, hw: 0.010, hh: 0.24, angleRad: 0.38, edge: 0.0025)
                    col += SIMD3(12.0, 12.2, 12.8) * angledPanel(u: u, v: v, cu: 0.785, cv: 0.53, hw: 0.009, hh: 0.22, angleRad: 0.38, edge: 0.0025)
                    col += SIMD3(11.0, 11.4, 12.0) * rectPanel(u: u, v: v, cu: 0.75, cv: 0.16, hw: 0.20, hh: 0.020, edge: 0.004)
                    col += SIMD3(9.5, 10.0, 11.0) * rectPanel(u: u, v: v, cu: 0.50, cv: 0.44, hw: 0.018, hh: 0.18, edge: 0.004)
                    col += SIMD3(9.0, 8.8, 8.4) * rectPanel(u: u, v: v, cu: 0.00, cv: 0.44, hw: 0.018, hh: 0.18, edge: 0.004)
                    col += SIMD3(1.2, 1.3, 1.5) * exp(-abs(dir.y) * 90.0)

                case .studioSoftbox, .customHDRI:
                    // High-contrast chrome photography cyclorama: deep charcoal studio + crisp white/cool/warm softboxes
                    let floorCol = SIMD3<Float>(0.010, 0.012, 0.016)
                    let wallCol = SIMD3<Float>(0.032, 0.036, 0.048)
                    col = simd_mix(floorCol, wallCol, SIMD3(repeating: smoothstep(-0.012, 0.012, dir.y)))
                    col += SIMD3(1.5, 1.6, 1.75) * exp(-abs(dir.y) * 80.0)
                    // Front-camera crisp studio light ribs for immediate mirror-chrome contrast
                    col += SIMD3(12.5, 12.8, 13.5) * angledPanel(u: u, v: v, cu: 0.72, cv: 0.49, hw: 0.014, hh: 0.22, angleRad: 0.32, edge: 0.0035)
                    col += SIMD3(11.0, 10.4, 9.6) * angledPanel(u: u, v: v, cu: 0.79, cv: 0.53, hw: 0.013, hh: 0.20, angleRad: 0.32, edge: 0.0035)
                    // Overhead main softbox
                    col += SIMD3(12.0, 11.8, 11.4) * rectPanel(u: u, v: v, cu: 0.75, cv: 0.18, hw: 0.18, hh: 0.045, edge: 0.006)
                    // Left cool key strip (-X) & right warm rim strip (+X)
                    col += SIMD3(8.0, 9.2, 11.2) * rectPanel(u: u, v: v, cu: 0.00, cv: 0.40, hw: 0.045, hh: 0.15, edge: 0.006)
                    col += SIMD3(10.5, 9.4, 7.8) * rectPanel(u: u, v: v, cu: 0.50, cv: 0.40, hw: 0.045, hh: 0.15, edge: 0.006)
                    // Back kicker strip (-Z)
                    col += SIMD3(6.5, 6.8, 7.5) * rectPanel(u: u, v: v, cu: 0.25, cv: 0.34, hw: 0.10, hh: 0.035, edge: 0.006)
                }

                col *= tint
                let base = (y * w + x) * 4
                pixels[base + 0] = Float16(min(col.x, 60.0))
                pixels[base + 1] = Float16(min(col.y, 60.0))
                pixels[base + 2] = Float16(min(col.z, 60.0))
                pixels[base + 3] = Float16(1.0)
            }
        }
        pixels.withUnsafeBytes { raw in
            if let ptr = raw.baseAddress {
                tex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: ptr, bytesPerRow: w * 4 * MemoryLayout<Float16>.stride)
            }
        }
        return tex
    }

    private nonisolated static let tonemapMetalSource = """
    #include <metal_stdlib>
    using namespace metal;
    struct V { float4 pos [[position]]; float2 uv; };
    struct EnvPrevU {
        float4 params;
        float4 tint;
        float4 horizon;
        float4 zenith;
        float4 sunColor;
        float4 sunDir;
    };
    vertex V envPrevVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        V o; o.pos = float4(p * 2.0 - 1.0, 0.0, 1.0); o.uv = float2(p.x, 1.0 - p.y); return o;
    }
    fragment float4 envPrevFS(V in [[stage_in]], texture2d<float> tex [[texture(0)]], constant EnvPrevU& u [[buffer(0)]]) {
        constexpr sampler s(address::repeat, filter::linear);
        float2 uv = float2(fract(in.uv.x + u.params.y), clamp(in.uv.y, 0.0, 1.0));
        float3 c;
        if (u.params.z > 0.5) {
            float theta = uv.y * 3.14159265;
            float phi = (uv.x - 0.5) * 6.2831853;
            float3 dir = float3(sin(theta) * cos(phi), cos(theta), sin(theta) * sin(phi));
            if (dir.y >= 0.0) {
                float zb = 1.0 - pow(1.0 - clamp(dir.y, 0.0, 1.0), 2.35);
                c = mix(u.horizon.rgb, u.zenith.rgb, zb) + u.horizon.rgb * exp(-dir.y * 8.5) * 0.25;
            } else {
                float dt = clamp(pow(-dir.y, 0.55), 0.0, 1.0);
                c = mix(u.horizon.rgb * 0.42, u.zenith.rgb * 0.14, dt);
            }
            float sd = max(dot(dir, normalize(u.sunDir.xyz)), 0.0);
            c += u.sunColor.rgb * max(u.params.w, 0.0) * (pow(sd, 8.0) * 0.28 + pow(sd, 72.0) * 0.75 + smoothstep(0.9982, 0.9997, sd) * 2.2) * smoothstep(-0.18, 0.08, dir.y);
            c *= u.tint.rgb * u.params.x;
        } else {
            c = tex.sample(s, uv).rgb * u.tint.rgb * u.params.x;
        }
        c = (c * (2.51 * c + 0.03)) / (c * (2.55 * c + 0.59) + 0.14);
        return float4(pow(clamp(c, 0.0, 1.0), float3(1.0 / 2.2)), 1.0);
    }
    """
}
