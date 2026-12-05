//
//  FeedbackNode.swift
//  KramaRender
//
//  GPU ping-pong Feedback / Trails node for the Patchbay (Texture category).
//  Ported from Infinite's `src/nodes/FeedbackNodes.cpp` (`TrailsNode` / `kTrailsFrag`)
//  to Metal in 16-bit float (`rgba16Float`) HDR space.
//
//  -----------------------------------------------------------------------------
//  MIT License (Infinite — src/nodes/FeedbackNodes.cpp)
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
import simd

/// Self-contained ping-pong GPU **Feedback** node (`feedback`) in the Patchbay **Texture** category.
/// Keeps a decaying 16-bit float (`rgba16Float`) history buffer with per-frame zoom, rotation,
/// X/Y drift, HSV hue shift, and selectable feedback blend modes (`Max`, `Add`, `Screen`, `Mix`).
@MainActor
public final class FeedbackNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let inputPortNames: [String] = ["in"]

    public enum FeedbackBlend: String, CaseIterable, Sendable {
        case max = "Max"
        case add = "Add"
        case screen = "Screen"
        case mix = "Mix"

        var rawID: Int32 {
            switch self {
            case .max: 0
            case .add: 1
            case .screen: 2
            case .mix: 3
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        "decay": .float(0.92),
        "zoom": .float(1.01),
        "rotate": .float(0.0),
        "drift_x": .float(0.0),
        "drift_y": .float(0.0),
        "hue_shift": .float(0.0),
        "blend": .string(FeedbackBlend.max.rawValue),
        "clamp_output": .bool(true),
        "clear": .bool(false),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputTexture: MTLTexture?
    private var buffers: [MTLTexture?] = [nil, nil]
    private var frontIndex: Int = 0
    private var needsClear: Bool = true
    private var dirty: Bool = true
    private var defaultSize = (width: 1280, height: 720)

    // Parameters (matching Infinite TrailsNode)
    private var decay: Double = 0.92
    private var zoom: Double = 1.01
    private var rotateDeg: Double = 0.0
    private var driftX: Double = 0.0
    private var driftY: Double = 0.0
    private var hueShift: Double = 0.0
    private var blendMode: FeedbackBlend = .max
    private var clampOutput: Bool = true

    private struct FeedbackUniforms {
        var decay: Float
        var zoom: Float
        var rotateRad: Float
        var hueShift: Float
        var drift: SIMD2<Float>
        var blendMode: Int32
        var clearFlag: Int32
        var clampOutput: Int32
        var hasSrc: Int32
        var pad0: Int32 = 0
        var pad1: Int32 = 0
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "feedbackVS"),
              let fs = lib.makeFunction(name: "feedbackFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.label = "KramaFeedback.Pipeline"
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = .rgba16Float
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    private lazy var fallbackBlackTex: MTLTexture? = {
        let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 1, height: 1, mipmapped: false)
        desc.usage = [.shaderRead]
        guard let tex = context.device.makeTexture(descriptor: desc) else { return nil }
        var px: [UInt8] = [0, 0, 0, 0]
        tex.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: &px, bytesPerRow: 4)
        return tex
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        ensureBuffers(width: defaultSize.width, height: defaultSize.height)
        self.outputTexture = buffers[frontIndex]
        updateStatusBadge()
    }

    /// Runs continuously while an input texture is connected so decay, zoom, rotation,
    /// drift, and hue shift evolve smoothly every frame even on static inputs.
    public var needsRender: Bool {
        dirty || inputTexture != nil
    }

    public var outputAlphaMode: OutputAlphaMode { .premultiplied }

    public func markDirty() {
        dirty = true
    }

    public func clearHistory() {
        needsClear = true
        dirty = true
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let next = textures["in"]
        if next !== inputTexture {
            if inputTexture == nil && next != nil {
                needsClear = true
            }
            inputTexture = next
            updateStatusBadge()
            dirty = true
        }
    }

    private func updateStatusBadge() {
        if inputTexture == nil {
            statusBadge = "connect in"
        } else {
            statusBadge = String(format: "%@ · %.2f", blendMode.rawValue, decay)
        }
    }

    private func ensureBuffers(width: Int, height: Int) {
        let w = max(1, width)
        let h = max(1, height)
        if buffers[0]?.width != w || buffers[0]?.height != h {
            buffers[0] = try? context.makeTarget(width: w, height: h, format: .rgba16Float)
            buffers[1] = try? context.makeTarget(width: w, height: h, format: .rgba16Float)
            frontIndex = 0
            needsClear = true
        } else if buffers[1] == nil {
            buffers[1] = try? context.makeTarget(width: w, height: h, format: .rgba16Float)
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("decay", .number(0.0...0.999), "Feedback history persistence per frame (0 = none, 0.99 = long trails)", group: "Feedback", step: 0.005),
            ParamSpec("zoom", .number(0.8...1.25), "Per-frame feedback zoom (>1 zooms outward, <1 pulls inward)", group: "Feedback", step: 0.002),
            ParamSpec("rotate", .number(-30.0...30.0), "Per-frame feedback rotation in degrees", group: "Feedback", step: 0.1),
            ParamSpec("drift_x", .number(-0.1...0.1), "Per-frame horizontal UV drift", group: "Feedback", step: 0.001),
            ParamSpec("drift_y", .number(-0.1...0.1), "Per-frame vertical UV drift", group: "Feedback", step: 0.001),
            ParamSpec("hue_shift", .number(-0.25...0.25), "Per-frame HSV hue shift applied to history", group: "Feedback", step: 0.002),
            ParamSpec("blend", .choice(FeedbackBlend.allCases.map(\.rawValue)), "Composite mode between live input and decayed history", group: "Feedback"),
            ParamSpec("clamp_output", .bool, "Clamp RGB to 0...1 (disable to preserve HDR headroom for downstream bloom)", group: "Feedback"),
            ParamSpec("clear", .bool, "Reset and clear the feedback history buffer", group: "Feedback"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "decay": .float(decay)
        case "zoom": .float(zoom)
        case "rotate": .float(rotateDeg)
        case "drift_x": .float(driftX)
        case "drift_y": .float(driftY)
        case "hue_shift": .float(hueShift)
        case "blend": .string(blendMode.rawValue)
        case "clamp_output": .bool(clampOutput)
        case "clear": .bool(false)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("decay", .float(let v)) where v.isFinite:
            decay = min(max(v, 0.0), 0.999)
        case ("zoom", .float(let v)) where v.isFinite:
            zoom = min(max(v, 0.05), 4.0)
        case ("rotate", .float(let v)) where v.isFinite:
            rotateDeg = min(max(v, -180.0), 180.0)
        case ("drift_x", .float(let v)) where v.isFinite:
            driftX = min(max(v, -1.0), 1.0)
        case ("drift_y", .float(let v)) where v.isFinite:
            driftY = min(max(v, -1.0), 1.0)
        case ("hue_shift", .float(let v)) where v.isFinite:
            hueShift = min(max(v, -1.0), 1.0)
        case ("blend", .string(let s)):
            guard let next = FeedbackBlend.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            blendMode = next
        case ("clamp_output", .bool(let b)):
            clampOutput = b
        case ("clear", .bool(let b)):
            if b { needsClear = true }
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
        ensureBuffers(width: targetW, height: targetH)

        let backIndex = 1 - frontIndex
        guard let dst = buffers[backIndex],
              let prevTex = buffers[frontIndex],
              let pso = pipeline,
              let fallback = fallbackBlackTex else { return }

        let clearNow = needsClear || srcTex == nil

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "KramaFeedback.Pass"

        var u = FeedbackUniforms(
            decay: Float(decay),
            zoom: Float(max(zoom, 0.01)),
            rotateRad: Float(rotateDeg * .pi / 180.0),
            hueShift: Float(hueShift),
            drift: SIMD2<Float>(Float(driftX), Float(driftY)),
            blendMode: blendMode.rawID,
            clearFlag: clearNow ? 1 : 0,
            clampOutput: clampOutput ? 1 : 0,
            hasSrc: srcTex != nil ? 1 : 0
        )

        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(srcTex ?? fallback, index: 0)
        enc.setFragmentTexture(prevTex, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<FeedbackUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        frontIndex = backIndex
        outputTexture = dst
        if srcTex != nil {
            needsClear = false
        }
    }

    // Ported from Infinite src/nodes/FeedbackNodes.cpp (`kTrailsFrag`, MIT License, Copyright (c) 2026 n1m21n)
    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct FeedbackV {
        float4 position [[position]];
        float2 uv;
    };

    struct FeedbackUniforms {
        float decay;
        float zoom;
        float rotateRad;
        float hueShift;
        float2 drift;
        int blendMode;
        int clearFlag;
        int clampOutput;
        int hasSrc;
        int pad0;
        int pad1;
    };

    vertex FeedbackV feedbackVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        FeedbackV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    static inline float3 rgb2hsv(float3 c) {
        float4 K = float4(0.0, -1.0 / 3.0, 2.0 / 3.0, -1.0);
        float4 p = mix(float4(c.bg, K.wz), float4(c.gb, K.xy), step(c.b, c.g));
        float4 q = mix(float4(p.xyw, c.r), float4(c.r, p.yzx), step(p.x, c.r));
        float d = q.x - min(q.w, q.y);
        return float3(abs(q.z + (q.w - q.y) / (6.0 * d + 1e-10)), d / (q.x + 1e-10), q.x);
    }

    static inline float3 hsv2rgb(float3 c) {
        float4 K = float4(1.0, 2.0 / 3.0, 1.0 / 3.0, 3.0);
        float3 p = abs(fract(c.xxx + K.xyz) * 6.0 - K.www);
        return c.z * mix(K.xxx, clamp(p - K.xxx, 0.0, 1.0), c.y);
    }

    fragment float4 feedbackFS(
        FeedbackV in [[stage_in]],
        texture2d<float> srcTex [[texture(0)]],
        texture2d<float> prevTex [[texture(1)]],
        constant FeedbackUniforms &u [[buffer(0)]]
    ) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float4 src = u.hasSrc != 0 ? srcTex.sample(s, in.uv) : float4(0.0);
        if (u.clearFlag != 0) {
            return src;
        }

        float2 uv = in.uv - 0.5;
        float sn = sin(u.rotateRad);
        float cs = cos(u.rotateRad);
        uv = float2(cs * uv.x - sn * uv.y, sn * uv.x + cs * uv.y);
        uv /= max(u.zoom, 0.01);
        uv += 0.5 + u.drift;

        // Sample history inside [0, 1]; outside fades cleanly instead of smearing edge pixels
        float inBounds = step(0.0, uv.x) * step(uv.x, 1.0) * step(0.0, uv.y) * step(uv.y, 1.0);
        float4 prev = prevTex.sample(s, clamp(uv, 0.0, 1.0)) * (u.decay * inBounds);

        if (abs(u.hueShift) > 1e-6) {
            float3 hsv = rgb2hsv(max(prev.rgb, float3(0.0)));
            hsv.x = fract(hsv.x + u.hueShift);
            prev.rgb = hsv2rgb(hsv);
        }

        float3 outCol;
        if (u.blendMode == 1) {
            // Add
            outCol = u.clampOutput != 0 ? clamp(src.rgb + prev.rgb, 0.0, 1.0) : (src.rgb + prev.rgb);
        } else if (u.blendMode == 2) {
            // Screen
            float3 sc = 1.0 - (1.0 - clamp(src.rgb, 0.0, 1.0)) * (1.0 - clamp(prev.rgb, 0.0, 1.0));
            outCol = u.clampOutput != 0 ? clamp(sc, 0.0, 1.0) : max(sc, max(src.rgb, prev.rgb));
        } else if (u.blendMode == 3) {
            // Mix (alpha-weighted Over)
            float a = clamp(src.a, 0.0, 1.0);
            outCol = mix(prev.rgb, src.rgb, a);
        } else {
            // Max (Infinite default)
            outCol = max(src.rgb, prev.rgb);
        }

        float outA = clamp(max(src.a, prev.a), 0.0, 1.0);
        return float4(outCol, outA);
    }
    """
}
