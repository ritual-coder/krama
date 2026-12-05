//
//  DisplaceNode.swift
//  KramaRender
//
//  2D GPU UV Displacement node (`displace`) for the Patchbay (Texture category).
//  Displaces `in` UVs using a wired `map` texture (RG, Luminance, or height-map Gradient),
//  with an optional built-in procedural gradient/curl noise field adapted from Infinite's
//  `src/core/DisplaceNoise.cpp` when no map is connected.
//
//  -----------------------------------------------------------------------------
//  MIT License (Infinite — src/core/DisplaceNoise.cpp)
//
//  Copyright (c) 2026 n1m21n
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//  -----------------------------------------------------------------------------

import Foundation
import KramaCore
import Metal
import QuartzCore
import simd

/// 2D GPU UV **Displace** node (`displace`) in the Patchbay **Texture** category.
/// Warps `in` texture coordinates via `uv + d.xy * amount` from a wired `map` texture
/// (`RG`, `Luminance`, or finite-difference `Gradient`) or a built-in animated procedural noise field.
@MainActor
public final class DisplaceNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["in", "map"]

    public enum SourceMode: String, CaseIterable, Sendable {
        case rg = "RG"
        case luminance = "Luminance"
        case gradient = "Gradient"

        var rawID: Int32 {
            switch self {
            case .rg: 0
            case .luminance: 1
            case .gradient: 2
            }
        }
    }

    public enum EdgeMode: String, CaseIterable, Sendable {
        case clamp = "Clamp"
        case mirror = "Mirror"
        case tile = "Tile"
        case transparent = "Transparent"

        var rawID: Int32 {
            switch self {
            case .clamp: 0
            case .mirror: 1
            case .tile: 2
            case .transparent: 3
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        "amount": .float(0.08),
        "amount_x": .float(1.0),
        "amount_y": .float(1.0),
        "midpoint": .float(0.5),
        "angle": .float(0.0),
        "source_mode": .string(SourceMode.rg.rawValue),
        "edge_mode": .string(EdgeMode.clamp.rawValue),
        "noise_scale": .float(4.0),
        "noise_speed": .float(0.35),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputs: [String: MTLTexture] = [:]
    private var dirty: Bool = true
    private var defaultSize = (width: 1280, height: 720)
    private let startTime: CFTimeInterval = CACurrentMediaTime()

    private var amount: Double = 0.08
    private var amountX: Double = 1.0
    private var amountY: Double = 1.0
    private var midpoint: Double = 0.5
    private var angleDeg: Double = 0.0
    private var sourceMode: SourceMode = .rg
    private var edgeMode: EdgeMode = .clamp
    private var noiseScale: Double = 4.0
    private var noiseSpeed: Double = 0.35

    private struct DisplaceUniforms {
        var amount: SIMD2<Float>
        var midpoint: Float
        var angleRad: Float
        var noiseScale: Float
        var time: Float
        var texelSize: SIMD2<Float>
        var sourceMode: Int32
        var edgeMode: Int32
        var hasSrc: Int32
        var hasMap: Int32
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "displaceVS"),
              let fs = lib.makeFunction(name: "displaceFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.label = "KramaDisplace.Pipeline"
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = .rgba16Float
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    private lazy var fallbackNeutralTex: MTLTexture? = {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = context.device.makeTexture(descriptor: desc) else { return nil }
        var px: [UInt8] = [128, 128, 128, 255]
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        return tex
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: defaultSize.width, height: defaultSize.height, format: .rgba16Float)
        updateStatusBadge()
    }

    /// Animate when using the built-in procedural noise fallback with non-zero speed.
    public var needsRender: Bool {
        dirty || (inputs["in"] != nil && inputs["map"] == nil && abs(noiseSpeed) > 1e-4 && abs(amount) > 1e-5)
    }

    public var outputAlphaMode: OutputAlphaMode { .premultiplied }

    public func markDirty() {
        dirty = true
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        guard textures.count != inputs.count || textures.contains(where: { inputs[$0.key] !== $0.value }) else { return }
        inputs = textures
        updateStatusBadge()
        dirty = true
    }

    private func updateStatusBadge() {
        if inputs["in"] == nil {
            statusBadge = "connect in"
        } else if inputs["map"] != nil {
            statusBadge = "\(sourceMode.rawValue) · map"
        } else {
            statusBadge = "Noise fallback"
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("amount", .number(-1.0...1.0), "Master UV displacement strength", group: "Displace", step: 0.002, unbounded: true),
            ParamSpec("amount_x", .number(-2.0...2.0), "Horizontal displacement multiplier", group: "Displace", step: 0.01, unbounded: true),
            ParamSpec("amount_y", .number(-2.0...2.0), "Vertical displacement multiplier", group: "Displace", step: 0.01, unbounded: true),
            ParamSpec("midpoint", .number(0.0...1.0), "Neutral map value that produces zero displacement (0.5 for 0..1 textures, 0 for signed HDR)", group: "Displace", step: 0.01),
            ParamSpec("angle", .number(-180.0...180.0), "Rotates the displacement vector (or sets direction for Luminance mode)", group: "Displace", step: 1.0, unbounded: true),
            ParamSpec("source_mode", .choice(SourceMode.allCases.map(\.rawValue)), "How to read `map`: RG channels, Luminance along angle, or height Gradient", group: "Displace"),
            ParamSpec("edge_mode", .choice(EdgeMode.allCases.map(\.rawValue)), "Source edge sampling mode (Clamp, Mirror, Tile, Transparent)", group: "Displace"),
            ParamSpec("noise_scale", .number(0.2...32.0), "Built-in procedural noise frequency when `map` is unconnected", group: "Noise Fallback", step: 0.1),
            ParamSpec("noise_speed", .number(-4.0...4.0), "Built-in procedural noise evolution speed when `map` is unconnected", group: "Noise Fallback", step: 0.02),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "amount": .float(amount)
        case "amount_x": .float(amountX)
        case "amount_y": .float(amountY)
        case "midpoint": .float(midpoint)
        case "angle": .float(angleDeg)
        case "source_mode": .string(sourceMode.rawValue)
        case "edge_mode": .string(edgeMode.rawValue)
        case "noise_scale": .float(noiseScale)
        case "noise_speed": .float(noiseSpeed)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("amount", .float(let v)) where v.isFinite: amount = v
        case ("amount_x", .float(let v)) where v.isFinite: amountX = v
        case ("amount_y", .float(let v)) where v.isFinite: amountY = v
        case ("midpoint", .float(let v)) where v.isFinite: midpoint = min(max(v, -1.0), 1.0)
        case ("angle", .float(let v)) where v.isFinite: angleDeg = v
        case ("source_mode", .string(let s)):
            guard let next = SourceMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            sourceMode = next
        case ("edge_mode", .string(let s)):
            guard let next = EdgeMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            edgeMode = next
        case ("noise_scale", .float(let v)) where v.isFinite: noiseScale = max(0.05, v)
        case ("noise_speed", .float(let v)) where v.isFinite: noiseSpeed = v
        default: return
        }
        updateStatusBadge()
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let srcTex = inputs["in"]
        let mapTex = inputs["map"]
        let targetW = max(1, srcTex?.width ?? defaultSize.width)
        let targetH = max(1, srcTex?.height ?? defaultSize.height)
        if outputTexture == nil || outputTexture?.width != targetW || outputTexture?.height != targetH {
            outputTexture = try? context.makeTarget(width: targetW, height: targetH, format: .rgba16Float)
        }
        guard let dst = outputTexture, let pso = pipeline, let fallback = fallbackNeutralTex else { return }

        let mapW = Float(max(1, mapTex?.width ?? targetW))
        let mapH = Float(max(1, mapTex?.height ?? targetH))
        let elapsed = Float((CACurrentMediaTime() - startTime) * noiseSpeed)

        var u = DisplaceUniforms(
            amount: SIMD2<Float>(Float(amount * amountX), Float(amount * amountY)),
            midpoint: Float(midpoint),
            angleRad: Float(angleDeg * .pi / 180.0),
            noiseScale: Float(noiseScale),
            time: elapsed,
            texelSize: SIMD2<Float>(1.0 / mapW, 1.0 / mapH),
            sourceMode: sourceMode.rawID,
            edgeMode: edgeMode.rawID,
            hasSrc: srcTex != nil ? 1 : 0,
            hasMap: mapTex != nil ? 1 : 0
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "KramaDisplace.Pass"
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(srcTex ?? fallback, index: 0)
        enc.setFragmentTexture(mapTex ?? fallback, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<DisplaceUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct DisplaceV {
        float4 position [[position]];
        float2 uv;
    };

    struct DisplaceUniforms {
        float2 amount;
        float midpoint;
        float angleRad;
        float noiseScale;
        float time;
        float2 texelSize;
        int sourceMode;
        int edgeMode;
        int hasSrc;
        int hasMap;
    };

    vertex DisplaceV displaceVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        DisplaceV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    // Procedural gradient noise fallback adapted from Infinite src/core/DisplaceNoise.cpp (MIT)
    static inline uint hash3(int x, int y, int z, uint s) {
        uint h = s ^ (uint(x) * 0x8da6b343u) ^ (uint(y) * 0xd8163841u) ^ (uint(z) * 0xcb1ab31fu);
        h ^= h >> 16; h *= 0x7feb352du;
        h ^= h >> 15; h *= 0x846ca68bu;
        h ^= h >> 16;
        return h;
    }

    static inline float fade5(float t) {
        return t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
    }

    static inline float corner3(int x, int y, int z, uint s, float dx, float dy, float dz) {
        uint h = hash3(x, y, z, s);
        float gx = float(h & 1023u) * (2.0 / 1023.0) - 1.0;
        float gy = float((h >> 10) & 1023u) * (2.0 / 1023.0) - 1.0;
        float gz = float((h >> 20) & 1023u) * (2.0 / 1023.0) - 1.0;
        return gx * dx + gy * dy + gz * dz;
    }

    static inline float gradNoise3(float3 p, uint s) {
        float3 fl = floor(p);
        int ix = int(fl.x), iy = int(fl.y), iz = int(fl.z);
        float3 f = p - fl;
        float ux = fade5(f.x), uy = fade5(f.y), uz = fade5(f.z);
        float n000 = corner3(ix,     iy,     iz,     s, f.x,       f.y,       f.z);
        float n100 = corner3(ix + 1, iy,     iz,     s, f.x - 1.0, f.y,       f.z);
        float n010 = corner3(ix,     iy + 1, iz,     s, f.x,       f.y - 1.0, f.z);
        float n110 = corner3(ix + 1, iy + 1, iz,     s, f.x - 1.0, f.y - 1.0, f.z);
        float n001 = corner3(ix,     iy,     iz + 1, s, f.x,       f.y,       f.z - 1.0);
        float n101 = corner3(ix + 1, iy,     iz + 1, s, f.x - 1.0, f.y,       f.z - 1.0);
        float n011 = corner3(ix,     iy + 1, iz + 1, s, f.x,       f.y - 1.0, f.z - 1.0);
        float n111 = corner3(ix + 1, iy + 1, iz + 1, s, f.x - 1.0, f.y - 1.0, f.z - 1.0);
        float a = mix(mix(n000, n100, ux), mix(n010, n110, ux), uy);
        float b = mix(mix(n001, n101, ux), mix(n011, n111, ux), uy);
        return mix(a, b, uz) * 1.5;
    }

    static inline float luma709(float3 c) {
        return dot(c, float3(0.2126, 0.7152, 0.0722));
    }

    fragment float4 displaceFS(
        DisplaceV in [[stage_in]],
        texture2d<float> srcTex [[texture(0)]],
        texture2d<float> mapTex [[texture(1)]],
        constant DisplaceUniforms &u [[buffer(0)]]
    ) {
        if (u.hasSrc == 0) {
            return float4(0.0);
        }

        constexpr sampler sMap(address::clamp_to_edge, filter::linear);
        float2 d;
        if (u.hasMap != 0) {
            if (u.sourceMode == 1) {
                // Luminance displaced along angle
                float L = luma709(mapTex.sample(sMap, in.uv).rgb) - u.midpoint;
                d = float2(L, 0.0);
            } else if (u.sourceMode == 2) {
                // Finite-difference gradient of luminance (refraction / bump warp)
                float2 tx = u.texelSize;
                float lL = luma709(mapTex.sample(sMap, in.uv - float2(tx.x, 0.0)).rgb);
                float lR = luma709(mapTex.sample(sMap, in.uv + float2(tx.x, 0.0)).rgb);
                float lD = luma709(mapTex.sample(sMap, in.uv - float2(0.0, tx.y)).rgb);
                float lU = luma709(mapTex.sample(sMap, in.uv + float2(0.0, tx.y)).rgb);
                d = float2(lR - lL, lU - lD) * 4.0;
            } else {
                // RG channels (0..1 centered at midpoint)
                float2 rg = mapTex.sample(sMap, in.uv).rg - u.midpoint;
                d = rg * 2.0;
            }
        } else {
            // Built-in animated procedural displacement noise when `map` is unconnected
            float3 p = float3(in.uv * u.noiseScale, u.time);
            d = float2(gradNoise3(p, 17u), gradNoise3(p + float3(19.3, 7.1, 3.7), 97u));
        }

        if (abs(u.angleRad) > 1e-5) {
            float cs = cos(u.angleRad);
            float sn = sin(u.angleRad);
            d = float2(cs * d.x - sn * d.y, sn * d.x + cs * d.y);
        }

        float2 uv = in.uv + d * u.amount;

        if (u.edgeMode == 1) {
            constexpr sampler sMirror(address::mirrored_repeat, filter::linear);
            return srcTex.sample(sMirror, uv);
        } else if (u.edgeMode == 2) {
            constexpr sampler sTile(address::repeat, filter::linear);
            return srcTex.sample(sTile, uv);
        } else if (u.edgeMode == 3) {
            constexpr sampler sZero(address::clamp_to_zero, filter::linear);
            return srcTex.sample(sZero, uv);
        } else {
            constexpr sampler sClamp(address::clamp_to_edge, filter::linear);
            return srcTex.sample(sClamp, uv);
        }
    }
    """
}
