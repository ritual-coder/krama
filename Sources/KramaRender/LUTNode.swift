import Foundation
import KramaCore
import Metal
import simd

/// Parsed Adobe `.cube` 3D LUT data.
/// `.cube` parser and 3D `MTLTexture` upload adapted from Fabric's `LUTProcessorNode.swift`
/// (https://github.com/Fabric-Project/Fabric).
///
/// Copyright (c) 2025, Fabric (Anton Marini). BSD 3-Clause License.
public struct CubeLUT: Sendable {
    public let title: String?
    public let size: Int
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>
    /// Flattened RGBA float buffer (`size * size * size * 4`), R fastest, then G, then B.
    public let rgbaData: [Float]

    public enum ParseError: Error, LocalizedError {
        case invalidSize(Int)
        case entryCountMismatch(expected: Int, actual: Int)
        case allocationFailed(Int)

        public var errorDescription: String? {
            switch self {
            case .invalidSize(let n):
                "Invalid LUT_3D_SIZE (\(n)); expected 2...128"
            case .entryCountMismatch(let expected, let actual):
                "Invalid .cube LUT data size: expected \(expected) entries, got \(actual)"
            case .allocationFailed(let n):
                "Could not allocate \(n)x\(n)x\(n) 3D LUT texture"
            }
        }
    }

    public static func parse(contents: String) throws -> CubeLUT {
        var title: String?
        var lutSize = 0
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var lutData = [Float]()

        for rawLine in contents.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                continue
            }
            if trimmed.hasPrefix("TITLE") {
                let rest = trimmed.dropFirst("TITLE".count).trimmingCharacters(in: .whitespaces)
                let cleaned = rest.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if !cleaned.isEmpty { title = cleaned }
                continue
            }
            if trimmed.hasPrefix("LUT_3D_SIZE") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if let sizeStr = parts.last, let size = Int(sizeStr) {
                    lutSize = size
                    if size >= 2 && size <= 128 {
                        lutData.reserveCapacity(size * size * size * 4)
                    }
                }
                continue
            }
            if trimmed.hasPrefix("DOMAIN_MIN") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4,
                   let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]) {
                    domainMin = SIMD3<Float>(r, g, b)
                }
                continue
            }
            if trimmed.hasPrefix("DOMAIN_MAX") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4,
                   let r = Float(parts[1]), let g = Float(parts[2]), let b = Float(parts[3]) {
                    domainMax = SIMD3<Float>(r, g, b)
                }
                continue
            }

            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            if parts.count == 3,
               let r = Float(parts[0]),
               let g = Float(parts[1]),
               let b = Float(parts[2]) {
                lutData.append(r)
                lutData.append(g)
                lutData.append(b)
                lutData.append(1.0)
            }
        }

        guard lutSize >= 2 && lutSize <= 128 else {
            throw ParseError.invalidSize(lutSize)
        }
        let expected = lutSize * lutSize * lutSize
        guard lutData.count == expected * 4 else {
            throw ParseError.entryCountMismatch(expected: expected, actual: lutData.count / 4)
        }
        return CubeLUT(
            title: title,
            size: lutSize,
            domainMin: domainMin,
            domainMax: domainMax,
            rgbaData: lutData
        )
    }

    public static func load(fileURL: URL) throws -> CubeLUT {
        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        return try parse(contents: contents)
    }

    public func makeTexture(device: MTLDevice) throws -> MTLTexture {
        let desc = MTLTextureDescriptor()
        desc.textureType = .type3D
        desc.pixelFormat = .rgba32Float
        desc.width = size
        desc.height = size
        desc.depth = size
        desc.usage = .shaderRead

        guard let texture = device.makeTexture(descriptor: desc) else {
            throw ParseError.allocationFailed(size)
        }

        let bytesPerPixel = 4 * MemoryLayout<Float>.size
        let bytesPerRow = size * bytesPerPixel
        let bytesPerImage = bytesPerRow * size

        rgbaData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake3D(0, 0, 0, size, size, size),
                mipmapLevel: 0,
                slice: 0,
                withBytes: base,
                bytesPerRow: bytesPerRow,
                bytesPerImage: bytesPerImage
            )
        }
        return texture
    }
}

/// 2D GPU 3D **LUT** (`.cube`) color grading node (`lut`) in the Patchbay **Texture** category.
/// Loads Adobe `.cube` files into a 3D `MTLTexture` (adapted from Fabric `LUTProcessorNode.swift`,
/// BSD 3-Clause) or uses built-in 17³ creative 3D LUT presets, sampled in Metal with trilinear
/// hardware interpolation and half-texel alignment.
@MainActor
public final class LUTNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["in"]

    public enum Preset: String, CaseIterable, Sendable {
        case tealOrange = "Teal & Orange"
        case warmFilm = "Warm Film"
        case coldCinema = "Cold Cinema"
        case noirBW = "Noir B&W"
        case kodakFade = "Kodak Fade"
        case acidCyber = "Acid Cyberpunk"
        case identity = "Identity"
    }

    public static let defaultParams: [String: ParamValue] = [
        "file": .string(""),
        "preset": .string(Preset.tealOrange.rawValue),
        "intensity": .float(1.0),
    ]

    private struct Uniforms {
        var domainMin: SIMD4<Float>
        var domainMax: SIMD4<Float>
        var lutSize: Float
        var intensity: Float
        var hasLUT: Float
        var pad: Float = 0
    }

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputTexture: MTLTexture?
    private var lutTexture: MTLTexture?
    private var lutSize: Int = 17
    private var domainMin = SIMD3<Float>(0, 0, 0)
    private var domainMax = SIMD3<Float>(1, 1, 1)
    private var loadedLabel: String = Preset.tealOrange.rawValue
    private var loadError: String?

    private var dirty: Bool = true
    private var defaultSize = (width: 1280, height: 720)

    private var filePath: String = ""
    private var preset: Preset = .tealOrange
    private var intensity: Double = 1.0

    private var pipeline: MTLRenderPipelineState?

    public init(id: NodeID, url: URL? = nil, context: RenderContext) {
        self.id = id
        self.context = context
        if let url { self.filePath = url.path }
        self.outputTexture = Self.makeTarget(device: context.device, width: defaultSize.width, height: defaultSize.height)
        self.pipeline = Self.makePipeline(device: context.device)
        rebuildLUT()
        updateStatusBadge()
    }

    /// Scans `~/.config/krama/luts` and `~/Library/Application Support/Krama/luts` for user `.cube` files.
    public static func discoverUserLUTs() -> [(label: String, url: URL)] {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let dirs = [
            home.appendingPathComponent(".config/krama/luts", isDirectory: true),
            home.appendingPathComponent("Library/Application Support/Krama/luts", isDirectory: true),
        ]
        var results: [(String, URL)] = []
        var seen = Set<String>()
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
                continue
            }
            for item in items.sorted(by: { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }) {
                guard item.pathExtension.lowercased() == "cube" else { continue }
                let label = "User: \(item.deletingPathExtension().lastPathComponent)"
                if seen.insert(label).inserted {
                    results.append((label, item))
                }
            }
        }
        return results
    }

    public var needsRender: Bool { dirty }
    public var outputAlphaMode: OutputAlphaMode { .premultiplied }

    public func markDirty() {
        dirty = true
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let next = textures["in"]
        guard next !== inputTexture else { return }
        inputTexture = next
        updateStatusBadge()
        dirty = true
    }

    private func updateStatusBadge() {
        if let err = loadError {
            statusBadge = "err: \(err)"
        } else if inputTexture == nil {
            statusBadge = "connect in"
        } else {
            statusBadge = "\(loadedLabel) (\(lutSize)³)"
        }
    }

    private static func makeTarget(device: MTLDevice, width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget, .pixelFormatView]
        desc.storageMode = .shared
        return device.makeTexture(descriptor: desc)
    }

    private static func makePipeline(device: MTLDevice) -> MTLRenderPipelineState? {
        let source = """
        #include <metal_stdlib>
        using namespace metal;

        struct VOut {
            float4 pos [[position]];
            float2 uv;
        };

        struct LUTUniforms {
            float4 domainMin;
            float4 domainMax;
            float lutSize;
            float intensity;
            float hasLUT;
            float pad;
        };

        vertex VOut lutVert(uint vid [[vertex_id]]) {
            float2 pos[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
            VOut o;
            o.pos = float4(pos[vid], 0, 1);
            o.uv = float2((pos[vid].x + 1.0) * 0.5, (1.0 - pos[vid].y) * 0.5);
            return o;
        }

        fragment float4 lutFrag(
            VOut in [[stage_in]],
            texture2d<float> srcTex [[texture(0)]],
            texture3d<float> lutTex [[texture(1)]],
            constant LUTUniforms& u [[buffer(0)]]
        ) {
            constexpr sampler s2d(coord::normalized, address::clamp_to_edge, filter::linear);
            constexpr sampler s3d(coord::normalized, address::clamp_to_edge, filter::linear);
            float4 raw = srcTex.sample(s2d, in.uv);
            if (u.hasLUT < 0.5 || u.intensity <= 1e-5) {
                return raw;
            }
            float3 rgb = raw.a > 1e-4 ? (raw.rgb / raw.a) : raw.rgb;
            float3 norm = clamp((rgb - u.domainMin.xyz) / max(u.domainMax.xyz - u.domainMin.xyz, float3(1e-5)), 0.0, 1.0);
            float3 coord = (norm * (u.lutSize - 1.0) + 0.5) / u.lutSize;
            float3 graded = lutTex.sample(s3d, coord).rgb;
            float3 outRgb = mix(rgb, graded, clamp(u.intensity, 0.0, 1.0));
            return float4(outRgb * raw.a, raw.a);
        }
        """
        guard let lib = try? device.makeLibrary(source: source, options: nil),
              let vf = lib.makeFunction(name: "lutVert"),
              let ff = lib.makeFunction(name: "lutFrag") else { return nil }
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vf
        desc.fragmentFunction = ff
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        return try? device.makeRenderPipelineState(descriptor: desc)
    }

    private func rebuildLUT() {
        loadError = nil
        let trimmed = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = NSString(string: trimmed).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            do {
                let cube = try CubeLUT.load(fileURL: url)
                let tex = try cube.makeTexture(device: context.device)
                lutTexture = tex
                lutSize = cube.size
                domainMin = cube.domainMin
                domainMax = cube.domainMax
                loadedLabel = cube.title ?? url.deletingPathExtension().lastPathComponent
                return
            } catch {
                loadError = error.localizedDescription
                // Fall back to identity so output remains visible while showing the error badge.
                if let fallback = try? Self.buildPresetLUT(.identity).makeTexture(device: context.device) {
                    lutTexture = fallback
                    lutSize = 17
                    domainMin = SIMD3<Float>(0, 0, 0)
                    domainMax = SIMD3<Float>(1, 1, 1)
                }
                return
            }
        }

        let cube = Self.buildPresetLUT(preset)
        if let tex = try? cube.makeTexture(device: context.device) {
            lutTexture = tex
            lutSize = cube.size
            domainMin = cube.domainMin
            domainMax = cube.domainMax
            loadedLabel = preset.rawValue
        }
    }

    /// Generates an analytical 17×17×17 `CubeLUT` for built-in presets (R fastest, then G, then B).
    public static func buildPresetLUT(_ preset: Preset, size: Int = 17) -> CubeLUT {
        var data = [Float]()
        data.reserveCapacity(size * size * size * 4)
        let denom = Float(max(1, size - 1))

        for bi in 0..<size {
            let b = Float(bi) / denom
            for gi in 0..<size {
                let g = Float(gi) / denom
                for ri in 0..<size {
                    let r = Float(ri) / denom
                    let out = applyPreset(preset, r: r, g: g, b: b)
                    data.append(out.x)
                    data.append(out.y)
                    data.append(out.z)
                    data.append(1.0)
                }
            }
        }
        return CubeLUT(
            title: preset.rawValue,
            size: size,
            domainMin: SIMD3<Float>(0, 0, 0),
            domainMax: SIMD3<Float>(1, 1, 1),
            rgbaData: data
        )
    }

    private static func applyPreset(_ preset: Preset, r: Float, g: Float, b: Float) -> SIMD3<Float> {
        let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
        func clamp01(_ x: Float) -> Float { min(max(x, 0), 1) }
        func sCurve(_ x: Float, amt: Float) -> Float {
            let s = x * x * (3.0 - 2.0 * x)
            return x + (s - x) * amt
        }

        switch preset {
        case .identity:
            return SIMD3<Float>(r, g, b)
        case .tealOrange:
            // Classic cinema split-tone: teal shadows, warm orange highlights + gentle S-curve
            let shadow = pow(1.0 - luma, 1.8)
            let high = pow(luma, 1.4)
            let ro = sCurve(r, amt: 0.35) + high * 0.14 - shadow * 0.08
            let go = sCurve(g, amt: 0.30) + high * 0.04 + shadow * 0.04
            let bo = sCurve(b, amt: 0.35) - high * 0.12 + shadow * 0.14
            return SIMD3<Float>(clamp01(ro), clamp01(go), clamp01(bo))
        case .warmFilm:
            let ro = sCurve(r * 1.06 + 0.03, amt: 0.25)
            let go = sCurve(g * 1.01 + 0.015, amt: 0.25)
            let bo = sCurve(b * 0.90 + 0.02, amt: 0.20)
            return SIMD3<Float>(clamp01(ro), clamp01(go), clamp01(bo))
        case .coldCinema:
            let ro = sCurve(r * 0.88, amt: 0.35)
            let go = sCurve(g * 0.98 + 0.01, amt: 0.30)
            let bo = sCurve(b * 1.12 + 0.04, amt: 0.30)
            return SIMD3<Float>(clamp01(ro), clamp01(go), clamp01(bo))
        case .noirBW:
            let bw = sCurve(clamp01(0.30 * r + 0.59 * g + 0.11 * b), amt: 0.65)
            return SIMD3<Float>(bw, bw, bw)
        case .kodakFade:
            // Lifted blacks, soft highlights, subtle warm-magenta vintage tone
            let ro = 0.06 + sCurve(r, amt: 0.2) * 0.90 + 0.02 * (1.0 - luma)
            let go = 0.05 + sCurve(g, amt: 0.2) * 0.88
            let bo = 0.07 + sCurve(b, amt: 0.15) * 0.84
            return SIMD3<Float>(clamp01(ro), clamp01(go), clamp01(bo))
        case .acidCyber:
            // High-contrast magenta/cyan push
            let ro = clamp01(pow(r, 0.85) * 1.12 + b * 0.10)
            let go = clamp01(pow(g, 1.15) * 0.95 + b * 0.08)
            let bo = clamp01(pow(b, 0.82) * 1.18 + r * 0.08)
            return SIMD3<Float>(ro, go, bo)
        }
    }

    public var paramSpecs: [ParamSpec] {
        let userLUTLabels = Self.discoverUserLUTs().map(\.label)
        return [
            ParamSpec("file", .text, "path to a .cube 3D LUT file (leave empty to use Preset)", group: "LUT"),
            ParamSpec("preset", .choice(Preset.allCases.map(\.rawValue) + userLUTLabels), "built-in 17³ 3D LUT or .cube from ~/.config/krama/luts/", group: "LUT"),
            ParamSpec("intensity", .number(0.0...1.0), "blend amount between original image and 3D LUT grade", group: "LUT", step: 0.01),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "file": .string(filePath)
        case "preset": .string(preset.rawValue)
        case "intensity": .float(intensity)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("file", .string(let s)):
            guard s != filePath else { return }
            filePath = s
            rebuildLUT()
        case ("preset", .string(let s)):
            if let next = Preset.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                preset = next
                if filePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    rebuildLUT()
                }
            } else if let match = Self.discoverUserLUTs().first(where: { $0.label.caseInsensitiveCompare(s) == .orderedSame }) {
                filePath = match.url.path
                rebuildLUT()
            } else {
                return
            }
        case ("intensity", .float(let v)) where v.isFinite:
            intensity = min(max(v, 0.0), 1.0)
        default:
            return
        }
        updateStatusBadge()
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let srcTex = inputTexture
        let targetW = max(1, srcTex?.width ?? defaultSize.width)
        let targetH = max(1, srcTex?.height ?? defaultSize.height)
        if outputTexture == nil || outputTexture?.width != targetW || outputTexture?.height != targetH {
            outputTexture = Self.makeTarget(device: context.device, width: targetW, height: targetH)
        }
        guard let dst = outputTexture else { return }

        guard let src = srcTex, let pipe = pipeline else {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = dst
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
            pass.colorAttachments[0].storeAction = .store
            if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) {
                enc.endEncoding()
            }
            return
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentTexture(src, index: 0)
        if let lutTex = lutTexture {
            enc.setFragmentTexture(lutTex, index: 1)
        }
        var u = Uniforms(
            domainMin: SIMD4<Float>(domainMin.x, domainMin.y, domainMin.z, 0),
            domainMax: SIMD4<Float>(domainMax.x, domainMax.y, domainMax.z, 0),
            lutSize: Float(lutSize),
            intensity: Float(intensity),
            hasLUT: lutTexture != nil ? 1.0 : 0.0
        )
        enc.setFragmentBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }
}
