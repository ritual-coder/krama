import AppKit
import CoreGraphics
import CoreText
import Foundation
import KramaCore
import Metal
import simd

/// Single sampled vertex row displayed inside `MonitorNode`'s Houdini-style 3D Geometry Spreadsheet.
public struct MonitorVertexRow: Sendable, Equatable {
    public var index: Int
    public var position: SIMD3<Float>
    public var normal: SIMD3<Float>
    public var uv: SIMD2<Float>

    public init(index: Int, position: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float>) {
        self.index = index
        self.position = position
        self.normal = normal
        self.uv = uv
    }
}

/// Live inspected payload fed into `MonitorNode` from whichever upstream node is wired to its polymorphic `in` socket.
public enum MonitorPayload {
    case empty
    case signal(
        sourceName: String,
        sourceKind: String,
        portName: String,
        value: Double,
        allPorts: [(String, Double)]
    )
    case spread(
        sourceName: String,
        sourceKind: String,
        portName: String,
        values: [Double]
    )
    case data(
        sourceName: String,
        sourceKind: String,
        portName: String,
        formatLabel: String,
        rawText: String,
        tableRows: [[String]]?
    )
    case texture(
        sourceName: String,
        sourceKind: String,
        portName: String,
        texture: MTLTexture
    )
    case geometry(
        sourceName: String,
        sourceKind: String,
        portName: String,
        vertices: Int,
        triangles: Int,
        instances: Int,
        submeshes: Int,
        boundsMin: SIMD3<Float>,
        boundsMax: SIMD3<Float>,
        fields: [(String, String)],
        sampleVertices: [MonitorVertexRow] = []
    )
    case audio(
        sourceName: String,
        sourceKind: String,
        portName: String,
        rms: Double,
        bands: [(String, Double)]
    )
}

/// Live GPU-sampled pixel statistics, RGB/Luma histogram, and 4×4 pixel value matrix for textures.
private struct TextureAnalysis {
    struct ChannelStats {
        var min: Float = 0
        var avg: Float = 0
        var max: Float = 0
    }
    struct SampledPixel {
        var x: Int
        var y: Int
        var r: UInt8
        var g: UInt8
        var b: UInt8
        var a: UInt8
        var rf: Float { Float(r) / 255.0 }
        var gf: Float { Float(g) / 255.0 }
        var bf: Float { Float(b) / 255.0 }
        var af: Float { Float(a) / 255.0 }
        var luma: Float { 0.2126 * rf + 0.7152 * gf + 0.0722 * bf }
        var hex: String { String(format: "#%02X%02X%02X", r, g, b) }
    }

    var r = ChannelStats()
    var g = ChannelStats()
    var b = ChannelStats()
    var a = ChannelStats()
    var luma = ChannelStats()
    var histR: [Float] = Array(repeating: 0, count: 32)
    var histG: [Float] = Array(repeating: 0, count: 32)
    var histB: [Float] = Array(repeating: 0, count: 32)
    var histY: [Float] = Array(repeating: 0, count: 32)
    var grid: [SampledPixel] = []  // 4×4 = 16 pixels
    var centerPixel: SampledPixel = SampledPixel(x: 0, y: 0, r: 0, g: 0, b: 0, a: 255)
    var valid = false
}

/// Universal pass-through Raw Data / Pixel / Signal / Geometry Probe node (`monitor`).
/// Inspects the exact underlying data passing through ANY wired node (RGB/Luma histogram + pixel matrix
/// for Textures, Float/DMX/MIDI/Hex + sample tape log for Signals, Houdini-style vertex spreadsheet for
/// 3D Geometry, indexed tables for Spread/CSV/JSON, and dBFS meters for Audio) while passing the
/// untouched upstream stream straight out of `out`.
@MainActor
public final class MonitorNode: CanvasNode, StatusBadgeProviding, GeometryProvidingNode {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    /// Compact crisp live data readout rendered natively inside the Patchbay node card (never a blurry cropped thumbnail).
    public private(set) var cardHeader: String = "MON · IDLE"
    public private(set) var cardLines: [String] = ["Wire any node → in", "Inspects exact raw data", "Passes stream → out"]

    private static let emptyScene = ModelSceneData(
        vertices: [],
        indices: [],
        submeshes: [],
        materials: [],
        minBounds: .zero,
        maxBounds: .zero,
        formatLabel: "Empty"
    )

    /// Untouched upstream texture passed directly to downstream texture consumers wired to `Monitor:out`.
    public private(set) var passThroughTexture: MTLTexture?
    /// Untouched upstream 3D geometry passed directly to downstream geometry consumers wired to `Monitor:out`.
    public private(set) var outputGeometry: ModelSceneData = MonitorNode.emptyScene
    public private(set) var outputGeometryRevision: UInt64 = 0

    private let context: RenderContext
    private let texBlitPipeline: MTLRenderPipelineState?
    private let hudOverlayPipeline: MTLRenderPipelineState?
    private let sampler: MTLSamplerState?
    private var hudTexture: MTLTexture?
    private var sampleStagingTexture: MTLTexture?
    private var sampleStagingReady = false
    private var sampleFrameCounter: Int = 0
    private var texAnalysis = TextureAnalysis()

    private var pixels = (width: 720, height: 460)
    private var payload: MonitorPayload = .empty
    private var freeze: Bool = false
    private var showOverlay: Bool = true
    private var precisionChoice: String = "4 dec"
    private var viewMode: String = "Data & Scopes"
    private var dirty = true

    // Live rolling trace, sample tape log, & stats for Signal / Audio payloads
    private struct SignalSample {
        var seq: Int
        var time: Double
        var value: Double
        var delta: Double
    }
    private var history: [Double] = []
    private var sampleLog: [SignalSample] = []
    private var sampleSeq: Int = 0
    private var runningSum: Double = 0
    private var runningCount: Int = 0
    private var lastSignalValue: Double?
    private var lastSignalTime: CFTimeInterval = 0
    private var velocityPerSec: Double = 0
    private let maxHistory = 140
    private let maxLogEntries = 18
    private var seenMin: Double = .infinity
    private var seenMax: Double = -.infinity
    private var lastSourceKey: String = ""
    private var lastFrameTimestamp: CFTimeInterval = 0
    private var smoothedFPS: Double = 0
    private var lastSignature: String = ""
    private var lastDataRenderTime: CFTimeInterval = 0

    private static let sampleW = 32
    private static let sampleH = 24

    private static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VOut {
        float4 pos [[position]];
        float2 uv;
    };

    vertex VOut monBlitVS(uint vid [[vertex_id]]) {
        float2 p[3] = { float2(-1, -1), float2(3, -1), float2(-1, 3) };
        float2 t[3] = { float2(0, 1),   float2(2, 1),  float2(0, -1) };
        VOut o;
        o.pos = float4(p[vid], 0, 1);
        o.uv = t[vid];
        return o;
    }

    fragment float4 monTexFS(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]], sampler s [[sampler(0)]]) {
        return tex.sample(s, in.uv);
    }

    fragment float4 monHudFS(VOut in [[stage_in]], texture2d<float> hud [[texture(0)]], sampler s [[sampler(0)]]) {
        return hud.sample(s, in.uv);
    }
    """

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context

        let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil)
        if let lib, let vs = lib.makeFunction(name: "monBlitVS"), let fs = lib.makeFunction(name: "monTexFS") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vs
            desc.fragmentFunction = fs
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            texBlitPipeline = try? context.device.makeRenderPipelineState(descriptor: desc)
        } else {
            texBlitPipeline = nil
        }

        if let lib, let vs = lib.makeFunction(name: "monBlitVS"), let fs = lib.makeFunction(name: "monHudFS") {
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vs
            desc.fragmentFunction = fs
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            desc.colorAttachments[0].isBlendingEnabled = true
            desc.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
            desc.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
            desc.colorAttachments[0].sourceAlphaBlendFactor = .one
            desc.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
            hudOverlayPipeline = try? context.device.makeRenderPipelineState(descriptor: desc)
        } else {
            hudOverlayPipeline = nil
        }

        let sd = MTLSamplerDescriptor()
        sd.minFilter = .linear
        sd.magFilter = .linear
        sd.sAddressMode = .clampToEdge
        sd.tAddressMode = .clampToEdge
        sampler = context.device.makeSamplerState(descriptor: sd)

        let stDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: Self.sampleW,
            height: Self.sampleH,
            mipmapped: false
        )
        stDesc.usage = [.renderTarget, .shaderRead]
        stDesc.storageMode = .shared
        sampleStagingTexture = context.device.makeTexture(descriptor: stDesc)

        statusBadge = "MON · IDLE"
    }

    public var needsRender: Bool {
        if dirty || outputTexture == nil { return true }
        if case .texture = payload, !freeze { return true }
        return false
    }

    public func setPixelSize(width: Int, height: Int) {
        let next = (max(240, width), max(160, height))
        guard next != pixels else { return }
        pixels = next
        dirty = true
    }

    public func setPassThroughGeometry(_ scene: ModelSceneData?, revision: UInt64) {
        if let scene {
            if revision != outputGeometryRevision {
                outputGeometry = scene
                outputGeometryRevision = revision
            }
        } else if !outputGeometry.submeshes.isEmpty || !outputGeometry.vertices.isEmpty {
            outputGeometry = Self.emptyScene
            outputGeometryRevision &+= 1
        }
    }

    /// Updates the live inspected payload from the upstream wired node.
    public func updatePayload(_ next: MonitorPayload, now: CFTimeInterval = CACurrentMediaTime()) {
        if case .texture(_, _, _, let tex) = next {
            passThroughTexture = tex
        } else {
            passThroughTexture = nil
        }

        guard !freeze else { return }

        let sourceKey: String = switch next {
        case .empty: "empty"
        case .signal(let n, _, let p, _, _): "sig:\(n):\(p)"
        case .spread(let n, _, let p, _): "spr:\(n):\(p)"
        case .data(let n, _, let p, _, _, _): "dat:\(n):\(p)"
        case .texture(let n, _, let p, _): "tex:\(n):\(p)"
        case .geometry(let n, _, let p, _, _, _, _, _, _, _, _): "geo:\(n):\(p)"
        case .audio(let n, _, let p, _, _): "aud:\(n):\(p)"
        }
        if sourceKey != lastSourceKey {
            lastSourceKey = sourceKey
            resetStats()
            smoothedFPS = 0
            lastFrameTimestamp = 0
            sampleStagingReady = false
            texAnalysis = TextureAnalysis()
            dirty = true
        }

        if lastFrameTimestamp > 0 {
            let dt = now - lastFrameTimestamp
            if dt > 1e-4 && dt < 2.0 {
                let inst = 1.0 / dt
                smoothedFPS = smoothedFPS == 0 ? inst : (smoothedFPS * 0.88 + inst * 0.12)
            }
        }
        lastFrameTimestamp = now

        switch next {
        case .signal(_, _, _, let v, _):
            if v.isFinite {
                let delta = lastSignalValue.map { v - $0 } ?? 0
                if lastSignalTime > 0 {
                    let dt = now - lastSignalTime
                    if dt > 1e-4 && dt < 2.0 {
                        let instVel = delta / dt
                        velocityPerSec = velocityPerSec * 0.72 + instVel * 0.28
                    }
                }
                lastSignalValue = v
                lastSignalTime = now
                history.append(v)
                if history.count > maxHistory { history.removeFirst(history.count - maxHistory) }
                if v < seenMin { seenMin = v }
                if v > seenMax { seenMax = v }
                runningSum += v
                runningCount += 1
                sampleSeq += 1
                sampleLog.insert(SignalSample(seq: sampleSeq, time: now, value: v, delta: delta), at: 0)
                if sampleLog.count > maxLogEntries { sampleLog.removeLast(sampleLog.count - maxLogEntries) }
            }
            payload = next
            dirty = true
        case .audio(_, _, _, let rms, _):
            if rms.isFinite {
                let delta = lastSignalValue.map { rms - $0 } ?? 0
                lastSignalValue = rms
                history.append(rms)
                if history.count > maxHistory { history.removeFirst(history.count - maxHistory) }
                if rms < seenMin { seenMin = rms }
                if rms > seenMax { seenMax = rms }
                runningSum += rms
                runningCount += 1
                sampleSeq += 1
                sampleLog.insert(SignalSample(seq: sampleSeq, time: now, value: rms, delta: delta), at: 0)
                if sampleLog.count > maxLogEntries { sampleLog.removeLast(sampleLog.count - maxLogEntries) }
            }
            payload = next
            dirty = true
        case .texture:
            payload = next
            dirty = true
        default:
            let sig = Self.signature(for: next)
            if sig != lastSignature {
                lastSignature = sig
                payload = next
                dirty = true
            }
        }
        updateBadgeAndCardLines()
    }

    private func resetStats() {
        history.removeAll(keepingCapacity: true)
        sampleLog.removeAll(keepingCapacity: true)
        sampleSeq = 0
        runningSum = 0
        runningCount = 0
        lastSignalValue = nil
        lastSignalTime = 0
        velocityPerSec = 0
        seenMin = .infinity
        seenMax = -.infinity
        lastSignature = ""
    }

    private static func signature(for p: MonitorPayload) -> String {
        switch p {
        case .empty: return "empty"
        case .spread(let n, _, let port, let vals):
            return "spr:\(n):\(port):\(vals.count):\(vals.prefix(24).map { String(format: "%.4f", $0) }.joined(separator: ","))"
        case .data(let n, _, let port, let fmt, let raw, _):
            return "dat:\(n):\(port):\(fmt):\(raw.prefix(512))"
        case .geometry(let n, _, let port, let v, let t, let i, let s, let b0, let b1, let fields, let sv):
            return "geo:\(n):\(port):\(v):\(t):\(i):\(s):\(b0):\(b1):\(sv.count):\(fields.map { "\($0.0)=\($0.1)" }.joined(separator: ";"))"
        default:
            return UUID().uuidString
        }
    }

    private func formatNumber(_ v: Double) -> String {
        guard v.isFinite else { return "NaN" }
        switch precisionChoice {
        case "2 dec": return String(format: "%.2f", v)
        case "6 dec": return String(format: "%.6f", v)
        default: return String(format: "%.4f", v)
        }
    }

    private func updateBadgeAndCardLines() {
        let fz = freeze ? " [FRZ]" : ""
        switch payload {
        case .empty:
            statusBadge = "MON · IDLE"
            cardHeader = "MON · IDLE"
            cardLines = ["Wire any node → in", "Inspects exact raw data", "Passes stream → out"]

        case .signal(let src, _, let port, let v, _):
            statusBadge = "SIG · \(formatNumber(v))\(fz)"
            cardHeader = "SIG · \(src):\(port)\(fz)"
            let clamped = min(max(v, 0), 1)
            let dmx = Int((clamped * 255.0).rounded())
            let midi = Int((clamped * 127.0).rounded())
            let arrow = velocityPerSec > 0.01 ? "▲" : (velocityPerSec < -0.01 ? "▼" : "·")
            let minStr = seenMin.isFinite ? String(format: "%.3f", seenMin) : "—"
            let maxStr = seenMax.isFinite ? String(format: "%.3f", seenMax) : "—"
            let avg = runningCount > 0 ? runningSum / Double(runningCount) : v
            cardLines = [
                String(format: "f64 %@  %@ %+.2f/s", formatNumber(v), arrow, velocityPerSec),
                String(format: "DMX %3d · MIDI %3d · 0x%02X", dmx, midi, dmx),
                "min \(minStr)  max \(maxStr)",
                String(format: "avg %.3f · gate %@", avg, v >= 0.5 ? "HIGH" : "LOW"),
            ]

        case .spread(let src, _, let port, let vals):
            statusBadge = "SPREAD[\(vals.count)]\(fz)"
            cardHeader = "SPREAD[\(vals.count)] · \(src):\(port)\(fz)"
            let lo = vals.min() ?? 0
            let hi = vals.max() ?? 0
            let avg = vals.isEmpty ? 0 : vals.reduce(0, +) / Double(vals.count)
            let preview = vals.prefix(4).enumerated().map { "[\($0.offset)]" + String(format: "%.2f", $0.element) }.joined(separator: " ")
            cardLines = [
                "count \(vals.count) · Float64[]",
                preview.isEmpty ? "empty []" : preview,
                String(format: "min %.3f · max %.3f", lo, hi),
                String(format: "avg %.3f", avg),
            ]

        case .data(let src, _, let port, let fmt, let raw, let rows):
            if let rows { statusBadge = "\(fmt) · \(rows.count)R\(fz)" }
            else { statusBadge = "\(fmt) · \(raw.count)B\(fz)" }
            cardHeader = "\(fmt) · \(src):\(port)\(fz)"
            if let rows, rows.count > 1 {
                let sampleLines = rows.dropFirst().prefix(3).map { r in
                    r.prefix(2).joined(separator: ": ")
                }
                cardLines = ["\(rows.count - 1) rows · \(rows.first?.count ?? 0) cols"] + sampleLines
            } else {
                let lines = raw.split(whereSeparator: \.isNewline).prefix(3).map { String($0.prefix(28)) }
                cardLines = ["\(raw.utf8.count) bytes"] + (lines.isEmpty ? ["(empty)"] : lines)
            }

        case .texture(let src, _, let port, let tex):
            statusBadge = "TEX · \(tex.width)×\(tex.height)\(fz)"
            let fmt = Self.pixelFormatShortName(tex.pixelFormat)
            let mb = Self.estimatedTextureBytes(tex) / (1024.0 * 1024.0)
            cardHeader = "TEX · \(tex.width)×\(tex.height) \(fmt)\(fz)"
            if texAnalysis.valid {
                let c = texAnalysis.centerPixel
                cardLines = [
                    String(format: "R %.2f  G %.2f  B %.2f  A %.2f", texAnalysis.r.avg, texAnalysis.g.avg, texAnalysis.b.avg, texAnalysis.a.avg),
                    String(format: "Y %.2f [%.2f..%.2f]", texAnalysis.luma.avg, texAnalysis.luma.min, texAnalysis.luma.max),
                    "px(\(c.x),\(c.y)) \(c.hex) [\(c.r),\(c.g),\(c.b)]",
                    String(format: "%.2f MB · %.0f fps · %@:%@", mb, smoothedFPS, src, port),
                ]
            } else {
                cardLines = [
                    "fmt \(fmt) · \(Self.bitsPerPixel(tex.pixelFormat)) bpp",
                    String(format: "mem %.2f MB · %.0f fps", mb, smoothedFPS),
                    "src \(src):\(port)",
                ]
            }

        case .geometry(let src, _, let port, let verts, let tris, let inst, let subs, let b0, let b1, _, let sampleVerts):
            if inst > 1 { statusBadge = "GEO · \(inst)× inst\(fz)" }
            else if tris > 0 { statusBadge = "GEO · \(tris) tris\(fz)" }
            else { statusBadge = "GEO · \(verts) verts\(fz)" }
            cardHeader = "GEO · \(src):\(port)\(fz)"
            var lines = [
                "\(verts)V · \(tris)T · \(subs) sub · \(inst)×",
                String(format: "sz %.2f × %.2f × %.2f", b1.x - b0.x, b1.y - b0.y, b1.z - b0.z),
            ]
            if let v0 = sampleVerts.first {
                lines.append(String(format: "P0 (%.2f, %.2f, %.2f)", v0.position.x, v0.position.y, v0.position.z))
            }
            if sampleVerts.count > 1 {
                let v1 = sampleVerts[1]
                lines.append(String(format: "P1 (%.2f, %.2f, %.2f)", v1.position.x, v1.position.y, v1.position.z))
            }
            cardLines = lines

        case .audio(let src, _, let port, let rms, let bands):
            let db = rms > 1e-5 ? 20.0 * log10(rms) : -96.0
            statusBadge = String(format: "AUD · %.1f dB%@", db, fz)
            cardHeader = "AUD · \(src):\(port)\(fz)"
            let bLine = bands.prefix(4).map { String(format: "%@:%.2f", String($0.0.prefix(3)), $0.1) }.joined(separator: " ")
            cardLines = [
                String(format: "RMS %.4f  (%.1f dBFS)", rms, db),
                bLine.isEmpty ? "no bands" : bLine,
                String(format: "peak %.4f", seenMax.isFinite ? seenMax : rms),
            ]
        }
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("view_mode", .choice(["Data & Scopes", "Pixel Matrix", "Image + HUD"]), "How texture streams are inspected (analytical data, raw pixel grid, or image + HUD)", group: "Monitor"),
            ParamSpec("freeze", .bool, "Freeze the monitor display to inspect a single frame or exact sample log", group: "Monitor"),
            ParamSpec("precision", .choice(["2 dec", "4 dec", "6 dec"]), "Decimal places for numeric signal/spread readouts", group: "Monitor"),
            ParamSpec("show_overlay", .bool, "Show metadata HUD bar in Image + HUD mode", group: "Monitor"),
            ParamSpec("reset_stats", .bool, "Reset tracked Min/Max bounds, sample log, and oscilloscope history", group: "Monitor"),
        ]
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("view_mode", .string(let s)):
            if ["Data & Scopes", "Pixel Matrix", "Image + HUD"].contains(s) {
                viewMode = s
                dirty = true
            }
        case ("freeze", .bool(let b)):
            freeze = b
            dirty = true
            updateBadgeAndCardLines()
        case ("precision", .string(let s)):
            if ["2 dec", "4 dec", "6 dec"].contains(s) {
                precisionChoice = s
                dirty = true
                updateBadgeAndCardLines()
            }
        case ("show_overlay", .bool(let b)):
            showOverlay = b
            dirty = true
        case ("reset_stats", .bool(true)):
            resetStats()
            dirty = true
            updateBadgeAndCardLines()
        default:
            break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "view_mode": .string(viewMode)
        case "freeze": .bool(freeze)
        case "precision": .string(precisionChoice)
        case "show_overlay": .bool(showOverlay)
        case "reset_stats": .bool(false)
        default: nil
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        if case .texture(let srcName, let srcKind, let portName, let srcTex) = payload {
            // Read previous frame's GPU downsample (zero pipeline stall!) before queuing the next downsample.
            if sampleStagingReady && !freeze {
                analyzeStagingTexture(sourceWidth: srcTex.width, sourceHeight: srcTex.height)
                updateBadgeAndCardLines()
            }
            if !freeze {
                enqueueTextureDownsample(srcTex, commandBuffer: commandBuffer)
            }

            if viewMode == "Image + HUD" {
                renderImageWithHUD(srcName: srcName, srcKind: srcKind, portName: portName, srcTex: srcTex, commandBuffer: commandBuffer)
                dirty = false
                return
            }

            // Analytical Data & Scopes or Pixel Matrix mode: throttle CPU CoreGraphics redraw to ~20 Hz for buttery UI speed.
            let now = CACurrentMediaTime()
            if !dirty && outputTexture != nil && (now - lastDataRenderTime) < 0.05 {
                return
            }
            lastDataRenderTime = now
            renderSoftwarePayload(commandBuffer: commandBuffer)
            dirty = false
            return
        }

        guard dirty || outputTexture == nil else { return }
        dirty = false
        renderSoftwarePayload(commandBuffer: commandBuffer)
    }

    // MARK: - Fast Zero-Stall GPU Texture Downsample & Pixel Analysis

    private func enqueueTextureDownsample(_ srcTex: MTLTexture, commandBuffer: MTLCommandBuffer) {
        sampleFrameCounter &+= 1
        // Downsample every 2nd frame (~30 Hz analysis) — tiny 32×24 render pass costs <0.02 ms.
        guard sampleStagingReady == false || (sampleFrameCounter % 2 == 0),
              let staging = sampleStagingTexture,
              let pipe = texBlitPipeline,
              let samp = sampler else { return }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = staging
        rp.colorAttachments[0].loadAction = .dontCare
        rp.colorAttachments[0].storeAction = .store
        if let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) {
            enc.setRenderPipelineState(pipe)
            enc.setFragmentTexture(srcTex, index: 0)
            enc.setFragmentSamplerState(samp, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            enc.endEncoding()
            sampleStagingReady = true
        }
    }

    private func analyzeStagingTexture(sourceWidth: Int, sourceHeight: Int) {
        guard let staging = sampleStagingTexture else { return }
        let w = Self.sampleW
        let h = Self.sampleH
        let bpr = w * 4
        var bytes = [UInt8](repeating: 0, count: bpr * h)
        staging.getBytes(&bytes, bytesPerRow: bpr, from: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0)

        var analysis = TextureAnalysis()
        var rMin: Float = 1, rMax: Float = 0, rSum: Float = 0
        var gMin: Float = 1, gMax: Float = 0, gSum: Float = 0
        var bMin: Float = 1, bMax: Float = 0, bSum: Float = 0
        var aMin: Float = 1, aMax: Float = 0, aSum: Float = 0
        var yMin: Float = 1, yMax: Float = 0, ySum: Float = 0

        var hR = [Int](repeating: 0, count: 32)
        var hG = [Int](repeating: 0, count: 32)
        var hB = [Int](repeating: 0, count: 32)
        var hY = [Int](repeating: 0, count: 32)

        let total = w * h
        for i in 0..<total {
            let off = i * 4
            let b8 = bytes[off]
            let g8 = bytes[off + 1]
            let r8 = bytes[off + 2]
            let a8 = bytes[off + 3]

            let rf = Float(r8) / 255.0
            let gf = Float(g8) / 255.0
            let bf = Float(b8) / 255.0
            let af = Float(a8) / 255.0
            let yf = 0.2126 * rf + 0.7152 * gf + 0.0722 * bf

            if rf < rMin { rMin = rf }; if rf > rMax { rMax = rf }; rSum += rf
            if gf < gMin { gMin = gf }; if gf > gMax { gMax = gf }; gSum += gf
            if bf < bMin { bMin = bf }; if bf > bMax { bMax = bf }; bSum += bf
            if af < aMin { aMin = af }; if af > aMax { aMax = af }; aSum += af
            if yf < yMin { yMin = yf }; if yf > yMax { yMax = yf }; ySum += yf

            hR[min(31, Int(r8) >> 3)] += 1
            hG[min(31, Int(g8) >> 3)] += 1
            hB[min(31, Int(b8) >> 3)] += 1
            hY[min(31, Int(yf * 31.999))] += 1
        }

        let inv = 1.0 / Float(max(1, total))
        analysis.r = .init(min: rMin, avg: rSum * inv, max: rMax)
        analysis.g = .init(min: gMin, avg: gSum * inv, max: gMax)
        analysis.b = .init(min: bMin, avg: bSum * inv, max: bMax)
        analysis.a = .init(min: aMin, avg: aSum * inv, max: aMax)
        analysis.luma = .init(min: yMin, avg: ySum * inv, max: yMax)

        let peak = Float(max(1, max(hR.max() ?? 1, max(hG.max() ?? 1, max(hB.max() ?? 1, hY.max() ?? 1)))))
        for i in 0..<32 {
            analysis.histR[i] = Float(hR[i]) / peak
            analysis.histG[i] = Float(hG[i]) / peak
            analysis.histB[i] = Float(hB[i]) / peak
            analysis.histY[i] = Float(hY[i]) / peak
        }

        // Sample 4×4 evenly spaced pixel probes across the frame
        var grid: [TextureAnalysis.SampledPixel] = []
        grid.reserveCapacity(16)
        for row in 0..<4 {
            let sy = Int((Float(row) + 0.5) / 4.0 * Float(h))
            let origY = Int((Float(row) + 0.5) / 4.0 * Float(sourceHeight))
            for col in 0..<4 {
                let sx = Int((Float(col) + 0.5) / 4.0 * Float(w))
                let origX = Int((Float(col) + 0.5) / 4.0 * Float(sourceWidth))
                let off = (min(h - 1, sy) * w + min(w - 1, sx)) * 4
                grid.append(TextureAnalysis.SampledPixel(
                    x: origX, y: origY,
                    r: bytes[off + 2], g: bytes[off + 1], b: bytes[off], a: bytes[off + 3]
                ))
            }
        }
        analysis.grid = grid
        let cx = w / 2
        let cy = h / 2
        let cOff = (cy * w + cx) * 4
        analysis.centerPixel = TextureAnalysis.SampledPixel(
            x: sourceWidth / 2, y: sourceHeight / 2,
            r: bytes[cOff + 2], g: bytes[cOff + 1], b: bytes[cOff], a: bytes[cOff + 3]
        )
        analysis.valid = true
        texAnalysis = analysis
    }

    // MARK: - Optional Image + HUD GPU Path

    private func renderImageWithHUD(
        srcName: String,
        srcKind: String,
        portName: String,
        srcTex: MTLTexture,
        commandBuffer: MTLCommandBuffer
    ) {
        let w = max(64, srcTex.width)
        let h = max(64, srcTex.height)
        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = try? context.makeTarget(width: w, height: h)
        }
        guard let target = outputTexture, let blitPipe = texBlitPipeline, let samp = sampler else { return }

        if showOverlay {
            let hudW = min(max(w, 420), 1280)
            let hudH = min(max(h, 240), 720)
            let hudBytes = renderTextureHUDImage(
                width: hudW, height: hudH,
                srcName: srcName, srcKind: srcKind, portName: portName, srcTex: srcTex
            )
            uploadRGBABytes(hudBytes, width: hudW, height: hudH, into: &hudTexture)
        }

        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.05, green: 0.055, blue: 0.065, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return }

        enc.setRenderPipelineState(blitPipe)
        enc.setFragmentTexture(srcTex, index: 0)
        enc.setFragmentSamplerState(samp, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)

        if showOverlay, let hudPipe = hudOverlayPipeline, let hudTex = hudTexture {
            enc.setRenderPipelineState(hudPipe)
            enc.setFragmentTexture(hudTex, index: 0)
            enc.setFragmentSamplerState(samp, index: 0)
            enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        }
        enc.endEncoding()
    }

    // MARK: - Analytical CoreGraphics Data Renderer

    private func renderSoftwarePayload(commandBuffer: MTLCommandBuffer) {
        let w = pixels.width
        let h = pixels.height
        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = try? context.makeTarget(width: w, height: h)
        }
        guard let target = outputTexture else { return }

        let bytes = drawPayloadBitmap(width: w, height: h)
        var uploadTex: MTLTexture? = hudTexture
        uploadRGBABytes(bytes, width: w, height: h, into: &uploadTex)
        hudTexture = uploadTex

        guard let src = uploadTex, let pipe = texBlitPipeline, let samp = sampler else { return }
        let rp = MTLRenderPassDescriptor()
        rp.colorAttachments[0].texture = target
        rp.colorAttachments[0].loadAction = .clear
        rp.colorAttachments[0].clearColor = MTLClearColor(red: 0.06, green: 0.065, blue: 0.08, alpha: 1)
        rp.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rp) else { return }
        enc.setRenderPipelineState(pipe)
        enc.setFragmentTexture(src, index: 0)
        enc.setFragmentSamplerState(samp, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private func uploadRGBABytes(_ bytes: [UInt8], width: Int, height: Int, into texture: inout MTLTexture?) {
        if texture?.width != width || texture?.height != height {
            let desc = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm,
                width: width,
                height: height,
                mipmapped: false
            )
            desc.usage = [.shaderRead]
            desc.storageMode = .shared
            texture = context.device.makeTexture(descriptor: desc)
        }
        guard let tex = texture else { return }
        bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            tex.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: base,
                bytesPerRow: width * 4
            )
        }
    }

    // MARK: - Drawing Routines

    private func makeBitmapContext(width: Int, height: Int) -> (CGContext, [UInt8])? {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = bytes.withUnsafeMutableBytes({ raw -> CGContext? in
            CGContext(
                data: raw.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            )
        }) else { return nil }
        return (ctx, bytes)
    }

    private func drawPayloadBitmap(width w: Int, height h: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return }

            // Dark technical instrument chassis
            ctx.setFillColor(CGColor(red: 0.062, green: 0.068, blue: 0.082, alpha: 1.0))
            ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))

            switch payload {
            case .empty:
                drawEmptyState(ctx, w: w, h: h)
            case .texture(let name, let kind, let port, let tex):
                if viewMode == "Pixel Matrix" {
                    drawTexturePixelMatrixOnly(ctx, w: w, h: h, name: name, kind: kind, port: port, tex: tex)
                } else {
                    drawTextureDataInspector(ctx, w: w, h: h, name: name, kind: kind, port: port, tex: tex)
                }
            case .signal(let name, let kind, let port, let value, let allPorts):
                drawSignalInspector(ctx, w: w, h: h, name: name, kind: kind, port: port, value: value, allPorts: allPorts)
            case .spread(let name, let kind, let port, let values):
                drawSpreadInspector(ctx, w: w, h: h, name: name, kind: kind, port: port, values: values)
            case .data(let name, let kind, let port, let fmt, let rawText, let rows):
                drawDataInspector(ctx, w: w, h: h, name: name, kind: kind, port: port, fmt: fmt, rawText: rawText, rows: rows)
            case .geometry(let name, let kind, let port, let verts, let tris, let inst, let subs, let b0, let b1, let fields, let sampleVerts):
                drawGeometrySpreadsheet(ctx, w: w, h: h, name: name, kind: kind, port: port, verts: verts, tris: tris, inst: inst, subs: subs, b0: b0, b1: b1, fields: fields, sampleVertices: sampleVerts)
            case .audio(let name, let kind, let port, let rms, let bands):
                drawAudioInspector(ctx, w: w, h: h, name: name, kind: kind, port: port, rms: rms, bands: bands)
            }
        }
        return bytes
    }

    private func renderTextureHUDImage(
        width w: Int,
        height h: Int,
        srcName: String,
        srcKind: String,
        portName: String,
        srcTex: MTLTexture
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo
            ) else { return }

            let barH: CGFloat = 34
            ctx.setFillColor(CGColor(red: 0.05, green: 0.055, blue: 0.07, alpha: 0.84))
            ctx.fill(CGRect(x: 0, y: 0, width: CGFloat(w), height: barH))
            ctx.setFillColor(CGColor(red: 0.24, green: 0.78, blue: 0.96, alpha: 0.8))
            ctx.fill(CGRect(x: 0, y: barH - 1.5, width: CGFloat(w), height: 1.5))

            let fmt = Self.pixelFormatShortName(srcTex.pixelFormat)
            let fpsText = smoothedFPS > 0.5 ? String(format: "%.1f fps", smoothedFPS) : "live"
            let c = texAnalysis.centerPixel
            let info = "\(srcName):\(portName) [\(srcKind)]   \(srcTex.width)×\(srcTex.height)  \(fmt)  center \(c.hex)  \(fpsText)"
            drawText(ctx, info, at: CGPoint(x: 12, y: 11), size: 12, weight: .semibold,
                     color: CGColor(red: 0.92, green: 0.95, blue: 0.98, alpha: 1.0))
        }
        return bytes
    }

    private func drawHeader(
        _ ctx: CGContext,
        w: Int,
        h: Int,
        badge: String,
        badgeColor: CGColor,
        title: String,
        subtitle: String
    ) {
        let barH: CGFloat = 38
        ctx.setFillColor(CGColor(red: 0.095, green: 0.105, blue: 0.13, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: CGFloat(h) - barH, width: CGFloat(w), height: barH))
        ctx.setFillColor(badgeColor)
        ctx.fill(CGRect(x: 0, y: CGFloat(h) - barH, width: 4, height: barH))
        ctx.setFillColor(CGColor(red: 0.18, green: 0.21, blue: 0.27, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: CGFloat(h) - barH, width: CGFloat(w), height: 1))

        let pillW = max(58, CGFloat(badge.count) * 7.6 + 16)
        let pillRect = CGRect(x: 14, y: CGFloat(h) - barH + 9, width: pillW, height: 20)
        ctx.setFillColor(badgeColor.copy(alpha: 0.18) ?? badgeColor)
        ctx.fill(pillRect)
        ctx.setStrokeColor(badgeColor.copy(alpha: 0.75) ?? badgeColor)
        ctx.setLineWidth(1)
        ctx.stroke(pillRect)
        drawText(ctx, badge, at: CGPoint(x: pillRect.minX + 8, y: pillRect.minY + 5), size: 10.5, weight: .bold, color: badgeColor)

        drawText(ctx, title, at: CGPoint(x: pillRect.maxX + 12, y: CGFloat(h) - barH + 13), size: 12.5, weight: .semibold,
                 color: CGColor(red: 0.94, green: 0.96, blue: 0.99, alpha: 1.0))

        let sub = freeze ? "\(subtitle)  [FROZEN]" : subtitle
        drawText(ctx, sub, at: CGPoint(x: max(pillRect.maxX + 190, CGFloat(w) - 255), y: CGFloat(h) - barH + 14),
                 size: 10.5, weight: .regular,
                 color: freeze
                    ? CGColor(red: 0.98, green: 0.65, blue: 0.25, alpha: 1.0)
                    : CGColor(red: 0.58, green: 0.65, blue: 0.76, alpha: 1.0))
    }

    private func drawEmptyState(_ ctx: CGContext, w: Int, h: Int) {
        drawHeader(
            ctx, w: w, h: h,
            badge: "PROBE",
            badgeColor: CGColor(red: 0.48, green: 0.68, blue: 0.96, alpha: 1.0),
            title: "Universal Raw Data Monitor",
            subtitle: "pass-through: in → out"
        )
        let cy = CGFloat(h) * 0.56
        drawText(ctx, "Wire ANY node into `in` to inspect its raw underlying data",
                 at: CGPoint(x: 24, y: cy + 28), size: 13.5, weight: .semibold,
                 color: CGColor(red: 0.90, green: 0.93, blue: 0.97, alpha: 1.0))
        let rows = [
            "• Texture (Noise / Cam / Shader) → RGB/Luma Histogram, Channel Stats & Live Pixel Matrix",
            "• Signal (LFO / Math / Clock)    → Float64 / DMX / MIDI / Hex + Live Sample Tape Log",
            "• 3D Geometry (Shape3D / Model)  → Houdini-Style Vertex Spreadsheet (P.xyz, N.xyz, UV)",
            "• Spread / CSV / JSON / Audio    → Indexed Array Table, JSON Tree & dBFS Band Meters",
        ]
        var y = cy - 4
        for line in rows {
            drawText(ctx, line, at: CGPoint(x: 24, y: y), size: 11, weight: .regular,
                     color: CGColor(red: 0.62, green: 0.70, blue: 0.80, alpha: 1.0))
            y -= 22
        }
    }

    // MARK: - Texture Raw Data Inspector (Histogram + Channel Stats + Pixel Matrix)

    private func drawTextureDataInspector(
        _ ctx: CGContext, w: Int, h: Int,
        name: String, kind: String, port: String, tex: MTLTexture
    ) {
        let accent = CGColor(red: 0.25, green: 0.80, blue: 0.98, alpha: 1.0)
        let fmt = Self.pixelFormatShortName(tex.pixelFormat)
        let bpp = Self.bitsPerPixel(tex.pixelFormat)
        let mb = Self.estimatedTextureBytes(tex) / (1024.0 * 1024.0)
        let fps = smoothedFPS > 0.5 ? String(format: "%.1f fps", smoothedFPS) : "live"
        drawHeader(
            ctx, w: w, h: h,
            badge: "TEXTURE",
            badgeColor: accent,
            title: "\(name):\(port)  (\(kind))",
            subtitle: String(format: "%d×%d %@ · %.2f MB · %@", tex.width, tex.height, fmt, mb, fps)
        )

        let pad: CGFloat = 14
        let topY = CGFloat(h) - 48

        // Top spec strip: GPU buffer format & memory details
        let specStrip = CGRect(x: pad, y: topY - 26, width: CGFloat(w) - pad * 2, height: 24)
        ctx.setFillColor(CGColor(red: 0.085, green: 0.095, blue: 0.118, alpha: 1.0))
        ctx.fill(specStrip)
        ctx.setStrokeColor(CGColor(red: 0.16, green: 0.20, blue: 0.26, alpha: 1.0))
        ctx.setLineWidth(1)
        ctx.stroke(specStrip)
        let aspect = tex.height > 0 ? String(format: "%.3f", Double(tex.width) / Double(tex.height)) : "—"
        let specText = String(format: "MTLTexture2D   DIM %d×%d (aspect %@)   FMT %@ (%d bpp)   MIPS %d   MEM %.2f MB",
                              tex.width, tex.height, aspect, fmt, bpp, tex.mipmapLevelCount, mb)
        drawText(ctx, specText, at: CGPoint(x: specStrip.minX + 8, y: specStrip.minY + 7), size: 10, weight: .semibold,
                 color: CGColor(red: 0.78, green: 0.88, blue: 0.98, alpha: 1.0))

        // Middle band: Left = RGB/Luma Histogram, Right = Channel Statistics Table
        let midH: CGFloat = 148
        let midY = specStrip.minY - 10 - midH
        let histW = (CGFloat(w) - pad * 2 - 12) * 0.52
        let histRect = CGRect(x: pad, y: midY, width: histW, height: midH)
        let statsRect = CGRect(x: histRect.maxX + 12, y: midY, width: CGFloat(w) - pad - (histRect.maxX + 12), height: midH)

        // Histogram box
        ctx.setFillColor(CGColor(red: 0.045, green: 0.052, blue: 0.066, alpha: 1.0))
        ctx.fill(histRect)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.28, alpha: 1.0))
        ctx.stroke(histRect)
        drawText(ctx, "RGB / LUMA HISTOGRAM (32 BINS)", at: CGPoint(x: histRect.minX + 8, y: histRect.maxY - 16), size: 9.5, weight: .bold,
                 color: CGColor(red: 0.62, green: 0.70, blue: 0.82, alpha: 1.0))

        // Vertical 0.25 / 0.5 / 0.75 gridlines
        ctx.setStrokeColor(CGColor(red: 0.13, green: 0.16, blue: 0.22, alpha: 1.0))
        ctx.setLineWidth(0.75)
        for q in 1...3 {
            let gx = histRect.minX + histRect.width * CGFloat(q) / 4.0
            ctx.move(to: CGPoint(x: gx, y: histRect.minY + 18))
            ctx.addLine(to: CGPoint(x: gx, y: histRect.maxY - 22))
            ctx.strokePath()
        }

        if texAnalysis.valid {
            let plot = CGRect(x: histRect.minX + 8, y: histRect.minY + 18, width: histRect.width - 16, height: histRect.height - 42)
            drawHistogramCurve(ctx, bins: texAnalysis.histR, rect: plot, color: CGColor(red: 0.96, green: 0.34, blue: 0.36, alpha: 0.85), fillAlpha: 0.14)
            drawHistogramCurve(ctx, bins: texAnalysis.histG, rect: plot, color: CGColor(red: 0.30, green: 0.88, blue: 0.52, alpha: 0.85), fillAlpha: 0.14)
            drawHistogramCurve(ctx, bins: texAnalysis.histB, rect: plot, color: CGColor(red: 0.32, green: 0.64, blue: 0.98, alpha: 0.85), fillAlpha: 0.14)
            drawHistogramCurve(ctx, bins: texAnalysis.histY, rect: plot, color: CGColor(red: 0.94, green: 0.96, blue: 1.00, alpha: 0.95), fillAlpha: 0.08)
        }
        drawText(ctx, "0.0 (0)", at: CGPoint(x: histRect.minX + 8, y: histRect.minY + 4), size: 8.5, weight: .regular, color: CGColor(red: 0.48, green: 0.54, blue: 0.64, alpha: 1))
        drawText(ctx, "0.5 (128)", at: CGPoint(x: histRect.midX - 20, y: histRect.minY + 4), size: 8.5, weight: .regular, color: CGColor(red: 0.48, green: 0.54, blue: 0.64, alpha: 1))
        drawText(ctx, "1.0 (255)", at: CGPoint(x: histRect.maxX - 48, y: histRect.minY + 4), size: 8.5, weight: .regular, color: CGColor(red: 0.48, green: 0.54, blue: 0.64, alpha: 1))

        // Channel stats table
        ctx.setFillColor(CGColor(red: 0.055, green: 0.062, blue: 0.078, alpha: 1.0))
        ctx.fill(statsRect)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.28, alpha: 1.0))
        ctx.stroke(statsRect)
        drawText(ctx, "CHANNEL   MIN     AVG     MAX    8-BIT AVG",
                 at: CGPoint(x: statsRect.minX + 8, y: statsRect.maxY - 18), size: 9.5, weight: .bold,
                 color: CGColor(red: 0.62, green: 0.70, blue: 0.82, alpha: 1.0))

        let chRows: [(String, TextureAnalysis.ChannelStats, CGColor)] = [
            ("R (Red)",  texAnalysis.r,    CGColor(red: 0.98, green: 0.40, blue: 0.40, alpha: 1)),
            ("G (Grn)",  texAnalysis.g,    CGColor(red: 0.34, green: 0.90, blue: 0.54, alpha: 1)),
            ("B (Blu)",  texAnalysis.b,    CGColor(red: 0.36, green: 0.68, blue: 0.98, alpha: 1)),
            ("A (Alp)",  texAnalysis.a,    CGColor(red: 0.76, green: 0.78, blue: 0.86, alpha: 1)),
            ("Y (Luma)", texAnalysis.luma, CGColor(red: 0.96, green: 0.96, blue: 0.98, alpha: 1)),
        ]
        var sy = statsRect.maxY - 40
        for (label, st, col) in chRows {
            let line = String(format: "%-8s  %.3f   %.3f   %.3f    %3d/255",
                              (label as NSString).utf8String!, st.min, st.avg, st.max, Int((st.avg * 255.0).rounded()))
            drawText(ctx, line, at: CGPoint(x: statsRect.minX + 8, y: sy), size: 10, weight: .semibold, color: col)
            sy -= 22
        }

        // Bottom panel: Live 4×4 Sampled Pixel Matrix (exact coordinates + RGBA + hex + color swatch)
        let matrixRect = CGRect(x: pad, y: pad, width: CGFloat(w) - pad * 2, height: max(90, midY - pad - 10))
        drawPixelMatrixBlock(ctx, rect: matrixRect, title: "LIVE SAMPLED PIXEL MATRIX (4×4 PROBES · EXACT RGBA & HEX)")
    }

    private func drawTexturePixelMatrixOnly(
        _ ctx: CGContext, w: Int, h: Int,
        name: String, kind: String, port: String, tex: MTLTexture
    ) {
        let accent = CGColor(red: 0.25, green: 0.80, blue: 0.98, alpha: 1.0)
        drawHeader(
            ctx, w: w, h: h,
            badge: "PIXELS",
            badgeColor: accent,
            title: "\(name):\(port)  (\(kind))",
            subtitle: "\(tex.width)×\(tex.height) \(Self.pixelFormatShortName(tex.pixelFormat))"
        )
        let pad: CGFloat = 14
        let rect = CGRect(x: pad, y: pad, width: CGFloat(w) - pad * 2, height: CGFloat(h) - 52 - pad)
        drawPixelMatrixBlock(ctx, rect: rect, title: "RAW SAMPLED PIXELS — (X, Y)  [R, G, B, A]  FLOAT  #HEX")
    }

    private func drawPixelMatrixBlock(_ ctx: CGContext, rect: CGRect, title: String) {
        ctx.setFillColor(CGColor(red: 0.048, green: 0.055, blue: 0.070, alpha: 1.0))
        ctx.fill(rect)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.28, alpha: 1.0))
        ctx.stroke(rect)
        drawText(ctx, title, at: CGPoint(x: rect.minX + 8, y: rect.maxY - 16), size: 9.5, weight: .bold,
                 color: CGColor(red: 0.62, green: 0.70, blue: 0.82, alpha: 1.0))

        guard texAnalysis.valid, texAnalysis.grid.count == 16 else {
            drawText(ctx, "Sampling GPU texture buffer…", at: CGPoint(x: rect.minX + 12, y: rect.midY),
                     size: 11, weight: .regular, color: CGColor(red: 0.55, green: 0.62, blue: 0.72, alpha: 1))
            return
        }

        let inner = CGRect(x: rect.minX + 8, y: rect.minY + 8, width: rect.width - 16, height: rect.height - 30)
        let cols = 4
        let rows = 4
        let cellW = inner.width / CGFloat(cols)
        let cellH = inner.height / CGFloat(rows)

        for r in 0..<rows {
            for c in 0..<cols {
                let px = texAnalysis.grid[r * cols + c]
                let cellX = inner.minX + CGFloat(c) * cellW
                let cellY = inner.maxY - CGFloat(r + 1) * cellH
                let cell = CGRect(x: cellX + 2, y: cellY + 2, width: cellW - 4, height: cellH - 4)

                ctx.setFillColor(CGColor(red: 0.078, green: 0.088, blue: 0.11, alpha: 1.0))
                ctx.fill(cell)
                ctx.setStrokeColor(CGColor(red: 0.15, green: 0.19, blue: 0.25, alpha: 1.0))
                ctx.setLineWidth(0.75)
                ctx.stroke(cell)

                // Exact pixel color swatch
                let swSize = min(16, cell.height - 8)
                let sw = CGRect(x: cell.minX + 5, y: cell.midY - swSize * 0.5, width: swSize, height: swSize)
                ctx.setFillColor(CGColor(red: CGFloat(px.rf), green: CGFloat(px.gf), blue: CGFloat(px.bf), alpha: 1.0))
                ctx.fill(sw)
                ctx.setStrokeColor(CGColor(red: 0.4, green: 0.46, blue: 0.56, alpha: 0.8))
                ctx.stroke(sw)

                let tx = sw.maxX + 6
                let line1 = "(\(px.x),\(px.y)) \(px.hex)"
                let line2 = String(format: "%.2f %.2f %.2f", px.rf, px.gf, px.bf)
                if cell.height >= 32 {
                    drawText(ctx, line1, at: CGPoint(x: tx, y: cell.midY + 1), size: 9, weight: .semibold,
                             color: CGColor(red: 0.88, green: 0.92, blue: 0.98, alpha: 1))
                    drawText(ctx, line2, at: CGPoint(x: tx, y: cell.minY + 4), size: 8.5, weight: .regular,
                             color: CGColor(red: 0.58, green: 0.72, blue: 0.86, alpha: 1))
                } else {
                    drawText(ctx, "\(px.hex) [\(px.r),\(px.g),\(px.b)]", at: CGPoint(x: tx, y: cell.midY - 5), size: 8.5, weight: .semibold,
                             color: CGColor(red: 0.86, green: 0.92, blue: 0.98, alpha: 1))
                }
            }
        }
    }

    private func drawHistogramCurve(_ ctx: CGContext, bins: [Float], rect: CGRect, color: CGColor, fillAlpha: CGFloat) {
        guard bins.count > 1 else { return }
        let path = CGMutablePath()
        for (i, v) in bins.enumerated() {
            let x = rect.minX + CGFloat(i) / CGFloat(bins.count - 1) * rect.width
            let y = rect.minY + CGFloat(min(max(v, 0), 1)) * rect.height
            if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
            else { path.addLine(to: CGPoint(x: x, y: y)) }
        }

        let fill = path.mutableCopy()!
        fill.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        fill.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        fill.closeSubpath()
        ctx.addPath(fill)
        ctx.setFillColor(color.copy(alpha: fillAlpha) ?? color)
        ctx.fillPath()

        ctx.addPath(path)
        ctx.setStrokeColor(color)
        ctx.setLineWidth(1.5)
        ctx.strokePath()
    }

    // MARK: - Signal Raw Stream Inspector (Format Conversions + Sample Tape Log + Scope)

    private func drawSignalInspector(
        _ ctx: CGContext, w: Int, h: Int,
        name: String, kind: String, port: String,
        value: Double, allPorts: [(String, Double)]
    ) {
        let accent = CGColor(red: 0.98, green: 0.68, blue: 0.24, alpha: 1.0)
        let hz = smoothedFPS > 0.5 ? String(format: "%.1f Hz", smoothedFPS) : "live"
        drawHeader(
            ctx, w: w, h: h,
            badge: "SIGNAL",
            badgeColor: accent,
            title: "\(name):\(port)  (\(kind))",
            subtitle: "Float64 · \(hz) · #\(sampleSeq)"
        )

        let pad: CGFloat = 14
        let topY = CGFloat(h) - 48

        // Top Format Conversion Strip: Float64 | DMX (0-255) | MIDI (0-127) | HEX | Velocity Δ/s
        let clamped = min(max(value, 0), 1)
        let dmx = Int((clamped * 255.0).rounded())
        let midi = Int((clamped * 127.0).rounded())
        let arrow = velocityPerSec > 0.01 ? "▲" : (velocityPerSec < -0.01 ? "▼" : "—")
        let cards: [(String, String, CGColor)] = [
            ("FLOAT64", formatNumber(value), CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1)),
            ("DMX 8-BIT", "\(dmx)", CGColor(red: 0.98, green: 0.72, blue: 0.28, alpha: 1)),
            ("MIDI 7-BIT", "\(midi)", CGColor(red: 0.36, green: 0.86, blue: 0.98, alpha: 1)),
            ("HEX / GATE", String(format: "0x%02X · %@", dmx, value >= 0.5 ? "HI" : "LO"), CGColor(red: 0.42, green: 0.92, blue: 0.58, alpha: 1)),
            ("RATE Δ/s", String(format: "%@ %+.2f", arrow, velocityPerSec), CGColor(red: 0.78, green: 0.68, blue: 0.98, alpha: 1)),
        ]
        let stripH: CGFloat = 46
        let gap: CGFloat = 8
        let cardW = (CGFloat(w) - pad * 2 - gap * CGFloat(cards.count - 1)) / CGFloat(cards.count)
        for (i, card) in cards.enumerated() {
            let r = CGRect(x: pad + CGFloat(i) * (cardW + gap), y: topY - stripH, width: cardW, height: stripH)
            ctx.setFillColor(CGColor(red: 0.085, green: 0.095, blue: 0.12, alpha: 1.0))
            ctx.fill(r)
            ctx.setStrokeColor(CGColor(red: 0.18, green: 0.22, blue: 0.30, alpha: 1.0))
            ctx.setLineWidth(1)
            ctx.stroke(r)
            drawText(ctx, card.0, at: CGPoint(x: r.minX + 8, y: r.maxY - 15), size: 8.5, weight: .bold,
                     color: CGColor(red: 0.55, green: 0.63, blue: 0.74, alpha: 1))
            drawText(ctx, card.1, at: CGPoint(x: r.minX + 8, y: r.minY + 9), size: 13.5, weight: .bold, color: card.2)
        }

        // Split main area: Left = Live Scrolling Sample Log (Data Tape), Right = Compact Scope + Stats + Sibling Ports
        let bodyTop = topY - stripH - 12
        let bodyH = max(120, bodyTop - pad)
        let leftW = (CGFloat(w) - pad * 2 - 12) * 0.52
        let logRect = CGRect(x: pad, y: pad, width: leftW, height: bodyH)
        let rightRect = CGRect(x: logRect.maxX + 12, y: pad, width: CGFloat(w) - pad - (logRect.maxX + 12), height: bodyH)

        // Left: Live Data Tape (Timestamped Sample Stream)
        ctx.setFillColor(CGColor(red: 0.045, green: 0.052, blue: 0.066, alpha: 1.0))
        ctx.fill(logRect)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.28, alpha: 1.0))
        ctx.stroke(logRect)
        drawText(ctx, "LIVE SAMPLE STREAM   SEQ    VALUE     DELTA     LEVEL",
                 at: CGPoint(x: logRect.minX + 8, y: logRect.maxY - 16), size: 9, weight: .bold,
                 color: CGColor(red: 0.62, green: 0.70, blue: 0.82, alpha: 1))

        let rowH: CGFloat = 17
        let maxVisibleRows = max(1, Int((logRect.height - 26) / rowH))
        for (idx, sample) in sampleLog.prefix(maxVisibleRows).enumerated() {
            let ry = logRect.maxY - 36 - CGFloat(idx) * rowH
            if idx == 0 {
                ctx.setFillColor(CGColor(red: 0.98, green: 0.68, blue: 0.24, alpha: 0.12))
                ctx.fill(CGRect(x: logRect.minX + 2, y: ry - 2, width: logRect.width - 4, height: rowH - 1))
            }
            let text = String(format: "#%05d  %@  %+.4f", sample.seq % 100000, formatNumber(sample.value), sample.delta)
            let rowColor = idx == 0
                ? CGColor(red: 0.98, green: 0.96, blue: 0.92, alpha: 1)
                : CGColor(red: 0.70, green: 0.76, blue: 0.85, alpha: max(0.35, 1.0 - CGFloat(idx) * 0.045))
            drawText(ctx, text, at: CGPoint(x: logRect.minX + 8, y: ry + 2), size: 9.5, weight: idx == 0 ? .bold : .regular, color: rowColor)

            // Mini proportional bar on right side of log row
            let barX = logRect.maxX - 78
            let barW: CGFloat = 68
            let frac = CGFloat(min(max(sample.value, 0), 1))
            ctx.setFillColor(CGColor(red: 0.12, green: 0.15, blue: 0.20, alpha: 1))
            ctx.fill(CGRect(x: barX, y: ry + 3, width: barW, height: 8))
            ctx.setFillColor(accent.copy(alpha: idx == 0 ? 0.95 : 0.55) ?? accent)
            ctx.fill(CGRect(x: barX, y: ry + 3, width: max(2, barW * frac), height: 8))
        }

        // Right-top: Compact Oscilloscope
        let scopeH = bodyH * 0.52
        let scopeRect = CGRect(x: rightRect.minX, y: rightRect.maxY - scopeH, width: rightRect.width, height: scopeH)
        ctx.setFillColor(CGColor(red: 0.045, green: 0.052, blue: 0.066, alpha: 1.0))
        ctx.fill(scopeRect)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.28, alpha: 1.0))
        ctx.stroke(scopeRect)

        let lo = seenMin.isFinite ? min(0, seenMin) : 0
        let hi = seenMax.isFinite ? max(1, seenMax) : 1
        let span = max(1e-5, hi - lo)
        if history.count > 1 {
            let trace = CGMutablePath()
            for (i, v) in history.enumerated() {
                let x = scopeRect.minX + 6 + CGFloat(i) / CGFloat(max(1, history.count - 1)) * (scopeRect.width - 12)
                let norm = (v - lo) / span
                let y = scopeRect.minY + 10 + CGFloat(min(max(norm, 0), 1)) * (scopeRect.height - 24)
                if i == 0 { trace.move(to: CGPoint(x: x, y: y)) }
                else { trace.addLine(to: CGPoint(x: x, y: y)) }
            }
            ctx.addPath(trace)
            ctx.setStrokeColor(accent)
            ctx.setLineWidth(1.8)
            ctx.strokePath()
        }
        drawText(ctx, "SCOPE  [\(String(format: "%.2f", lo))..\(String(format: "%.2f", hi))]",
                 at: CGPoint(x: scopeRect.minX + 8, y: scopeRect.maxY - 15), size: 9, weight: .bold,
                 color: CGColor(red: 0.62, green: 0.70, blue: 0.82, alpha: 1))

        // Right-bottom: Stats + All Sibling Output Ports
        let infoRect = CGRect(x: rightRect.minX, y: rightRect.minY, width: rightRect.width, height: scopeRect.minY - rightRect.minY - 8)
        ctx.setFillColor(CGColor(red: 0.055, green: 0.062, blue: 0.078, alpha: 1.0))
        ctx.fill(infoRect)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.28, alpha: 1.0))
        ctx.stroke(infoRect)

        let avg = runningCount > 0 ? runningSum / Double(runningCount) : value
        let statsLine = String(format: "MIN %@   AVG %@   MAX %@",
                               seenMin.isFinite ? formatNumber(seenMin) : "—",
                               formatNumber(avg),
                               seenMax.isFinite ? formatNumber(seenMax) : "—")
        drawText(ctx, statsLine, at: CGPoint(x: infoRect.minX + 8, y: infoRect.maxY - 18), size: 9.5, weight: .semibold,
                 color: CGColor(red: 0.84, green: 0.89, blue: 0.96, alpha: 1))

        drawText(ctx, "ALL OUTPUT PORTS (\(allPorts.count))", at: CGPoint(x: infoRect.minX + 8, y: infoRect.maxY - 36), size: 8.5, weight: .bold,
                 color: CGColor(red: 0.54, green: 0.62, blue: 0.74, alpha: 1))
        var py = infoRect.maxY - 54
        for (pName, pVal) in allPorts.prefix(6) where py >= infoRect.minY + 6 {
            drawText(ctx, String(format: "%-12s  %@", (pName as NSString).utf8String!, formatNumber(pVal)),
                     at: CGPoint(x: infoRect.minX + 8, y: py), size: 10, weight: pName == port ? .bold : .regular,
                     color: pName == port ? accent : CGColor(red: 0.74, green: 0.80, blue: 0.90, alpha: 1))
            py -= 17
        }
    }

    // MARK: - Spread Inspector

    private func drawSpreadInspector(
        _ ctx: CGContext, w: Int, h: Int,
        name: String, kind: String, port: String, values: [Double]
    ) {
        let accent = CGColor(red: 0.30, green: 0.86, blue: 0.62, alpha: 1.0)
        drawHeader(
            ctx, w: w, h: h,
            badge: "SPREAD",
            badgeColor: accent,
            title: "\(name):\(port)  (\(kind))",
            subtitle: "\(values.count) Float64 slices"
        )

        let pad: CGFloat = 16
        let chartRect = CGRect(x: pad, y: CGFloat(h) * 0.44, width: CGFloat(w) - pad * 2, height: CGFloat(h) * 0.42)
        ctx.setFillColor(CGColor(red: 0.045, green: 0.052, blue: 0.066, alpha: 1.0))
        ctx.fill(chartRect)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.28, alpha: 1.0))
        ctx.stroke(chartRect)

        let lo = min(0, values.min() ?? 0)
        let hi = max(1, values.max() ?? 1)
        let span = max(1e-5, hi - lo)
        let count = max(1, min(values.count, 64))
        let barGap: CGFloat = count > 24 ? 2 : 4
        let barW = max(3, (chartRect.width - 16 - barGap * CGFloat(count - 1)) / CGFloat(count))
        for i in 0..<min(values.count, count) {
            let v = values[i]
            let norm = CGFloat(min(max((v - lo) / span, 0), 1))
            let bh = max(2, norm * (chartRect.height - 20))
            let bx = chartRect.minX + 8 + CGFloat(i) * (barW + barGap)
            ctx.setFillColor(accent.copy(alpha: 0.85) ?? accent)
            ctx.fill(CGRect(x: bx, y: chartRect.minY + 8, width: barW, height: bh))
        }

        let yStart = chartRect.minY - 18
        let cols = 4
        let colW = (CGFloat(w) - pad * 2) / CGFloat(cols)
        for idx in 0..<min(values.count, 24) {
            let col = idx % cols
            let row = idx / cols
            let ry = yStart - CGFloat(row) * 19
            if ry < 14 { break }
            let label = String(format: "[%02d] %@", idx, formatNumber(values[idx]))
            drawText(ctx, label, at: CGPoint(x: pad + CGFloat(col) * colW, y: ry), size: 10.5, weight: .regular,
                     color: CGColor(red: 0.84, green: 0.90, blue: 0.95, alpha: 1.0))
        }
    }

    // MARK: - Data / JSON / CSV / Descriptor Inspector

    private func drawDataInspector(
        _ ctx: CGContext, w: Int, h: Int,
        name: String, kind: String, port: String,
        fmt: String, rawText: String, rows: [[String]]?
    ) {
        let accent = CGColor(red: 0.34, green: 0.84, blue: 0.68, alpha: 1.0)
        drawHeader(
            ctx, w: w, h: h,
            badge: fmt,
            badgeColor: accent,
            title: "\(name):\(port)  (\(kind))",
            subtitle: rows.map { "\($0.count) rows" } ?? "\(rawText.utf8.count) bytes"
        )

        let pad: CGFloat = 14
        var y = CGFloat(h) - 62

        if let rows, !rows.isEmpty {
            let colCount = max(1, min(rows.map(\.count).max() ?? 1, 6))
            let colW = (CGFloat(w) - pad * 2) / CGFloat(colCount)
            for (rIdx, row) in rows.prefix(18).enumerated() {
                if y < 14 { break }
                if rIdx == 0 {
                    ctx.setFillColor(CGColor(red: 0.12, green: 0.15, blue: 0.20, alpha: 1.0))
                    ctx.fill(CGRect(x: pad - 4, y: y - 4, width: CGFloat(w) - pad * 2 + 8, height: 19))
                } else if rIdx % 2 == 0 {
                    ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.11, alpha: 1.0))
                    ctx.fill(CGRect(x: pad - 4, y: y - 4, width: CGFloat(w) - pad * 2 + 8, height: 18))
                }
                for (cIdx, cell) in row.prefix(colCount).enumerated() {
                    drawText(
                        ctx,
                        String(cell.prefix(26)),
                        at: CGPoint(x: pad + CGFloat(cIdx) * colW, y: y),
                        size: rIdx == 0 ? 10 : 10.5,
                        weight: rIdx == 0 ? .bold : .regular,
                        color: rIdx == 0 ? accent : CGColor(red: 0.86, green: 0.90, blue: 0.95, alpha: 1.0)
                    )
                }
                y -= 20
            }
            return
        }

        let formatted = Self.prettyJSONIfPossible(rawText)
        let lines = formatted.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        for line in lines.prefix(20) {
            if y < 14 { break }
            drawText(ctx, String(line.prefix(96)), at: CGPoint(x: pad, y: y), size: 10.5, weight: .regular,
                     color: CGColor(red: 0.86, green: 0.91, blue: 0.96, alpha: 1.0))
            y -= 17.5
        }
    }

    // MARK: - 3D Geometry Spreadsheet (Houdini / Blender style)

    private func drawGeometrySpreadsheet(
        _ ctx: CGContext, w: Int, h: Int,
        name: String, kind: String, port: String,
        verts: Int, tris: Int, inst: Int, subs: Int,
        b0: SIMD3<Float>, b1: SIMD3<Float>,
        fields: [(String, String)],
        sampleVertices: [MonitorVertexRow]
    ) {
        let accent = CGColor(red: 0.68, green: 0.48, blue: 0.98, alpha: 1.0)
        drawHeader(
            ctx, w: w, h: h,
            badge: "GEOMETRY",
            badgeColor: accent,
            title: "\(name):\(port)  (\(kind))",
            subtitle: "\(verts)V · \(tris)T · \(inst)× inst"
        )

        let pad: CGFloat = 14
        let topY = CGFloat(h) - 48

        // Compact stats + AABB strip
        let strip = CGRect(x: pad, y: topY - 26, width: CGFloat(w) - pad * 2, height: 24)
        ctx.setFillColor(CGColor(red: 0.085, green: 0.095, blue: 0.12, alpha: 1.0))
        ctx.fill(strip)
        ctx.setStrokeColor(CGColor(red: 0.18, green: 0.21, blue: 0.29, alpha: 1.0))
        ctx.stroke(strip)
        let sz = b1 - b0
        let summary = String(format: "VERTS %d   TRIS %d   SUBMESHES %d   INST %d×   SIZE (%.2f, %.2f, %.2f)",
                             verts, tris, subs, inst, sz.x, sz.y, sz.z)
        drawText(ctx, summary, at: CGPoint(x: strip.minX + 8, y: strip.minY + 7), size: 10, weight: .semibold,
                 color: CGColor(red: 0.88, green: 0.84, blue: 0.99, alpha: 1))

        // Houdini-style Geometry Spreadsheet table
        let tableRect = CGRect(x: pad, y: pad, width: CGFloat(w) - pad * 2, height: strip.minY - 10 - pad)
        ctx.setFillColor(CGColor(red: 0.045, green: 0.052, blue: 0.066, alpha: 1.0))
        ctx.fill(tableRect)
        ctx.setStrokeColor(CGColor(red: 0.17, green: 0.21, blue: 0.28, alpha: 1.0))
        ctx.stroke(tableRect)

        let headerY = tableRect.maxY - 20
        ctx.setFillColor(CGColor(red: 0.11, green: 0.12, blue: 0.17, alpha: 1.0))
        ctx.fill(CGRect(x: tableRect.minX + 1, y: headerY - 4, width: tableRect.width - 2, height: 20))
        drawText(ctx, "PT#      P.x      P.y      P.z        N.x     N.y     N.z       U      V",
                 at: CGPoint(x: tableRect.minX + 10, y: headerY + 1), size: 9.5, weight: .bold, color: accent)

        if sampleVertices.isEmpty {
            var fy = headerY - 26
            for (k, v) in fields {
                drawText(ctx, "\(k): \(v)", at: CGPoint(x: tableRect.minX + 10, y: fy), size: 10.5, weight: .regular,
                         color: CGColor(red: 0.80, green: 0.85, blue: 0.92, alpha: 1))
                fy -= 18
            }
            return
        }

        let rowH: CGFloat = 18
        let maxRows = max(1, Int((tableRect.height - 28) / rowH))
        for (i, v) in sampleVertices.prefix(maxRows).enumerated() {
            let ry = headerY - 24 - CGFloat(i) * rowH
            if i % 2 == 1 {
                ctx.setFillColor(CGColor(red: 0.072, green: 0.080, blue: 0.10, alpha: 1.0))
                ctx.fill(CGRect(x: tableRect.minX + 1, y: ry - 3, width: tableRect.width - 2, height: rowH))
            }
            let row = String(format: "%-5d  %+7.3f  %+7.3f  %+7.3f   %+6.2f  %+6.2f  %+6.2f   %.2f   %.2f",
                             v.index, v.position.x, v.position.y, v.position.z, v.normal.x, v.normal.y, v.normal.z, v.uv.x, v.uv.y)
            drawText(ctx, row, at: CGPoint(x: tableRect.minX + 10, y: ry + 1), size: 9.8, weight: .regular,
                     color: CGColor(red: 0.86, green: 0.90, blue: 0.96, alpha: 1))
        }
    }

    // MARK: - Audio Inspector

    private func drawAudioInspector(
        _ ctx: CGContext, w: Int, h: Int,
        name: String, kind: String, port: String,
        rms: Double, bands: [(String, Double)]
    ) {
        let accent = CGColor(red: 0.98, green: 0.42, blue: 0.56, alpha: 1.0)
        let db = rms > 1e-5 ? 20.0 * log10(rms) : -96.0
        drawHeader(
            ctx, w: w, h: h,
            badge: "AUDIO",
            badgeColor: accent,
            title: "\(name):\(port)  (\(kind))",
            subtitle: String(format: "%.1f dBFS · RMS %.4f", db, rms)
        )

        let pad: CGFloat = 16
        let topY = CGFloat(h) - 56
        drawText(ctx, String(format: "RMS %@   (%.1f dBFS)   PEAK %@",
                             formatNumber(rms), db, seenMax.isFinite ? formatNumber(seenMax) : "—"),
                 at: CGPoint(x: pad, y: topY - 12), size: 15, weight: .bold,
                 color: CGColor(red: 0.98, green: 0.98, blue: 1.0, alpha: 1.0))

        var y = topY - 46
        let barMaxW = CGFloat(w) - pad * 2 - 200
        for (bandName, val) in bands.prefix(8) {
            if y < 20 { break }
            let clamped = CGFloat(min(max(val, 0), 1))
            let bandDb = val > 1e-5 ? 20.0 * log10(val) : -96.0
            drawText(ctx, bandName.uppercased(), at: CGPoint(x: pad, y: y + 3), size: 10.5, weight: .bold,
                     color: CGColor(red: 0.72, green: 0.78, blue: 0.88, alpha: 1.0))
            let bg = CGRect(x: pad + 72, y: y, width: barMaxW, height: 15)
            ctx.setFillColor(CGColor(red: 0.11, green: 0.13, blue: 0.17, alpha: 1.0))
            ctx.fill(bg)
            ctx.setFillColor(accent.copy(alpha: 0.88) ?? accent)
            ctx.fill(CGRect(x: bg.minX, y: bg.minY, width: max(2, bg.width * clamped), height: bg.height))
            drawText(ctx, String(format: "%.3f (%+.0f dB)", val, bandDb), at: CGPoint(x: bg.maxX + 10, y: y + 3), size: 10, weight: .regular,
                     color: CGColor(red: 0.86, green: 0.90, blue: 0.95, alpha: 1.0))
            y -= 26
        }
    }

    private func drawText(
        _ ctx: CGContext,
        _ text: String,
        at origin: CGPoint,
        size: CGFloat,
        weight: NSFont.Weight,
        color: CGColor
    ) {
        let font = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
        ]
        let attr = NSAttributedString(string: text, attributes: attrs)
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textMatrix = .identity
        ctx.textPosition = origin
        CTLineDraw(line, ctx)
    }

    private static func prettyJSONIfPossible(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (trimmed.hasPrefix("{") || trimmed.hasPrefix("[")),
              let data = trimmed.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]),
              let str = String(data: pretty, encoding: .utf8) else {
            return raw
        }
        return str
    }

    private static func pixelFormatShortName(_ fmt: MTLPixelFormat) -> String {
        switch fmt {
        case .bgra8Unorm: return "BGRA8"
        case .bgra8Unorm_srgb: return "BGRA8_sRGB"
        case .rgba8Unorm: return "RGBA8"
        case .rgba16Float: return "RGBA16F"
        case .rgba32Float: return "RGBA32F"
        case .r32Float: return "R32F"
        case .r16Float: return "R16F"
        case .r8Unorm: return "R8"
        default: return "MTL(\(fmt.rawValue))"
        }
    }

    private static func bitsPerPixel(_ fmt: MTLPixelFormat) -> Int {
        switch fmt {
        case .r8Unorm: return 8
        case .r16Float: return 16
        case .bgra8Unorm, .bgra8Unorm_srgb, .rgba8Unorm, .r32Float: return 32
        case .rgba16Float: return 64
        case .rgba32Float: return 128
        default: return 32
        }
    }

    private static func estimatedTextureBytes(_ tex: MTLTexture) -> Double {
        Double(tex.width * tex.height * bitsPerPixel(tex.pixelFormat)) / 8.0
    }
}
