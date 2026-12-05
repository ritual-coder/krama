//
//  SwitchNode.swift
//  KramaRender
//
//  Multi-input Switch router node (`switch`) for the Patchbay (Composite category).
//  Adapted from Fabric's `SwitchNode.swift` (`Fabric-Project/Fabric`) for Krama's
//  Patchbay ports, with zero-copy direct routing in cut mode and optional GPU
//  fractional crossfading when driven by continuous signals (LFO / faders).
//
//  -----------------------------------------------------------------------------
//  BSD 3-Clause License (Fabric — SwitchNode.swift)
//
//  Copyright (c) 2025, Fabric
//
//  Redistribution and use in source and binary forms, with or without
//  modification, are permitted provided that the following conditions are met:
//
//  1. Redistributions of source code must retain the above copyright notice, this
//     list of conditions and the following disclaimer.
//
//  2. Redistributions in binary form must reproduce the above copyright notice,
//     this list of conditions and the following disclaimer in the documentation
//     and/or other materials provided with the distribution.
//
//  3. Neither the name of the copyright holder nor the names of its
//     contributors may be used to endorse or promote products derived from
//     this software without specific prior written permission.
//
//  THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
//  AND ANY EXPRESS OR IMPLIED WARRANTIES OF MERCHANTABILITY, FITNESS FOR A
//  PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE COPYRIGHT HOLDER
//  OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
//  EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
//  PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS;
//  OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY,
//  WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR
//  OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF
//  ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//  -----------------------------------------------------------------------------

import Foundation
import KramaCore
import Metal

/// Multi-input texture **Switch** node (`switch`) in the Patchbay **Composite** category.
/// Selects one of up to 8 inputs (`in0`…`in7`) via `index` (zero-copy direct pass-through in cut mode,
/// or smooth 16-bit float crossfade between adjacent inputs when `blend_between` is enabled).
@MainActor
public final class SwitchNode: CanvasNode, TextureInputNode, StatusBadgeProviding, DefaultValueProviding {
    public static let maxInputs = 8
    public static let inputPortNames: [String] = (0..<maxInputs).map { "in\($0)" }

    public static let defaultParams: [String: ParamValue] = [
        "index": .float(0.0),
        "wrap": .bool(true),
        "skip_unconnected": .bool(false),
        "blend_between": .bool(false),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var inputs: [String: MTLTexture] = [:]
    private var crossfadeTarget: MTLTexture?
    private var dirty: Bool = true

    private var indexValue: Double = 0.0
    private var wrap: Bool = true
    private var skipUnconnected: Bool = false
    private var blendBetween: Bool = false

    private struct CrossfadeUniforms {
        var factor: Float
        var hasA: Int32
        var hasB: Int32
        var pad0: Int32 = 0
    }

    private lazy var crossfadePipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "switchVS"),
              let fs = lib.makeFunction(name: "switchFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.label = "KramaSwitch.Crossfade"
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
        self.outputTexture = fallbackBlackTex
        updateStatusBadge()
    }

    public var needsRender: Bool { dirty }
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

    /// Returns the currently selected input port name (e.g. `"in0"`).
    public var selectedPortName: String {
        let pool = activePortPool()
        guard !pool.isEmpty else { return "in0" }
        let idx = resolvedDiscreteIndex(raw: indexValue, count: pool.count)
        return pool[idx]
    }

    private func activePortPool() -> [String] {
        if skipUnconnected {
            let connected = Self.inputPortNames.filter { inputs[$0] != nil }
            if !connected.isEmpty { return connected }
        }
        return Self.inputPortNames
    }

    private func resolvedDiscreteIndex(raw: Double, count: Int) -> Int {
        guard count > 0 else { return 0 }
        let rounded = Int(floor(raw + 1e-6))
        if wrap {
            let m = rounded % count
            return m < 0 ? m + count : m
        }
        return min(max(rounded, 0), count - 1)
    }

    private func updateStatusBadge() {
        let port = selectedPortName
        if inputs.isEmpty {
            statusBadge = "connect in0…in7"
        } else if inputs[port] == nil && !blendBetween {
            statusBadge = "\(port) (empty)"
        } else if blendBetween {
            statusBadge = String(format: "mix %.2f", indexValue)
        } else {
            statusBadge = port
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("index", .number(0.0...7.0), "Selected input index (0 = in0 … 7 = in7)", group: "Switch", step: 1.0, unbounded: true),
            ParamSpec("wrap", .bool, "Wrap out-of-range index around available inputs instead of clamping", group: "Switch"),
            ParamSpec("skip_unconnected", .bool, "Cycle index only across currently connected inputs", group: "Switch"),
            ParamSpec("blend_between", .bool, "Smoothly crossfade between adjacent inputs for fractional index values", group: "Switch"),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "index": .float(indexValue)
        case "wrap": .bool(wrap)
        case "skip_unconnected": .bool(skipUnconnected)
        case "blend_between": .bool(blendBetween)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("index", .float(let v)) where v.isFinite:
            indexValue = v
        case ("wrap", .bool(let b)):
            wrap = b
        case ("skip_unconnected", .bool(let b)):
            skipUnconnected = b
        case ("blend_between", .bool(let b)):
            blendBetween = b
        default:
            return
        }
        updateStatusBadge()
        dirty = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        let pool = activePortPool()
        guard !pool.isEmpty else {
            outputTexture = fallbackBlackTex
            return
        }

        if !blendBetween {
            // Zero-copy direct routing (exact Fabric SwitchNode cut behavior)
            let idx = resolvedDiscreteIndex(raw: indexValue, count: pool.count)
            outputTexture = inputs[pool[idx]] ?? fallbackBlackTex
            updateStatusBadge()
            return
        }

        // Fractional crossfade between floor(index) and ceil(index)
        let count = pool.count
        let clampedRaw: Double
        if wrap {
            let m = indexValue.truncatingRemainder(dividingBy: Double(count))
            clampedRaw = m < 0 ? m + Double(count) : m
        } else {
            clampedRaw = min(max(indexValue, 0.0), Double(max(0, count - 1)))
        }
        let i0 = Int(floor(clampedRaw)) % count
        let frac = Float(clampedRaw - floor(clampedRaw))
        let i1 = wrap ? ((i0 + 1) % count) : min(i0 + 1, count - 1)

        let texA = inputs[pool[i0]]
        let texB = inputs[pool[i1]]
        if frac <= 1e-4 || i0 == i1 {
            outputTexture = texA ?? fallbackBlackTex
            updateStatusBadge()
            return
        }
        if frac >= 1.0 - 1e-4 {
            outputTexture = texB ?? fallbackBlackTex
            updateStatusBadge()
            return
        }

        let targetW = max(1, texA?.width ?? texB?.width ?? 1280)
        let targetH = max(1, texA?.height ?? texB?.height ?? 720)
        if crossfadeTarget == nil || crossfadeTarget?.width != targetW || crossfadeTarget?.height != targetH {
            crossfadeTarget = try? context.makeTarget(width: targetW, height: targetH, format: .rgba16Float)
        }
        guard let dst = crossfadeTarget,
              let pso = crossfadePipeline,
              let fallback = fallbackBlackTex else {
            outputTexture = texA ?? texB ?? fallbackBlackTex
            return
        }

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 0, 0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "KramaSwitch.CrossfadePass"

        var u = CrossfadeUniforms(factor: frac, hasA: texA != nil ? 1 : 0, hasB: texB != nil ? 1 : 0)
        enc.setRenderPipelineState(pso)
        enc.setFragmentTexture(texA ?? fallback, index: 0)
        enc.setFragmentTexture(texB ?? fallback, index: 1)
        enc.setFragmentBytes(&u, length: MemoryLayout<CrossfadeUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()

        outputTexture = dst
        updateStatusBadge()
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct SwitchV {
        float4 position [[position]];
        float2 uv;
    };

    struct CrossfadeUniforms {
        float factor;
        int hasA;
        int hasB;
        int pad0;
    };

    vertex SwitchV switchVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        SwitchV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    fragment float4 switchFS(
        SwitchV in [[stage_in]],
        texture2d<float> texA [[texture(0)]],
        texture2d<float> texB [[texture(1)]],
        constant CrossfadeUniforms &u [[buffer(0)]]
    ) {
        constexpr sampler s(address::clamp_to_edge, filter::linear);
        float4 a = u.hasA != 0 ? texA.sample(s, in.uv) : float4(0.0);
        float4 b = u.hasB != 0 ? texB.sample(s, in.uv) : float4(0.0);
        return mix(a, b, clamp(u.factor, 0.0, 1.0));
    }
    """
}
