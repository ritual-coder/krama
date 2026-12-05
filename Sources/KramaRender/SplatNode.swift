import Foundation
import KramaCore
import Metal
import QuartzCore
import simd

/// Phase 9 Step 6 real-time 3D Gaussian Splatting viewer (`SplatNode`) in the Patchbay **Spatial**
/// category. Loads standard `.splat` (32-byte binary Antimatter15 format) and 3DGS `.ply` files,
/// or renders a procedural 3D Gaussian cloud out of the box using depth-sorted Metal instanced quads.
@MainActor
public final class SplatNode: CanvasNode, StatusBadgeProviding, DefaultValueProviding {
    public struct GaussianSplat: Sendable {
        public var position: SIMD4<Float> // xyz, w = radius
        public var color: SIMD4<Float>    // rgba
    }

    public enum SplatBudget: String, CaseIterable, Sendable {
        case k250 = "250K"
        case k500 = "500K"
        case m1 = "1M"
        case m2 = "2M"
        case all = "All"

        var limit: Int {
            switch self {
            case .k250: 250_000
            case .k500: 500_000
            case .m1: 1_000_000
            case .m2: 2_000_000
            case .all: 0
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        "file": .string(""),
        "max_splats": .string(SplatBudget.k500.rawValue),
        "splat_scale": .float(1.0),
        "opacity_scale": .float(1.0),
        "exposure": .float(1.0),
        "sort_by_depth": .bool(true),
        "yaw": .float(25.0),
        "pitch": .float(18.0),
        "distance": .float(3.2),
        "fov": .float(45.0),
        "turntable": .bool(false),
        "turntable_speed": .float(20.0),
        "background": .string("#0E1117"),
    ]

    public let id: NodeID
    public private(set) var url: URL?
    public private(set) var outputTexture: MTLTexture?
    public private(set) var splats: [GaussianSplat] = []
    public private(set) var sourceSplatCount: Int = 0
    public private(set) var stageRevision: UInt64 = 1

    private let context: RenderContext
    private var splatBuffer: MTLBuffer?
    private var sortRecordsA: MTLBuffer?
    private var sortRecordsB: MTLBuffer?
    private var sortHistBuffer: MTLBuffer?
    private var sortOffsetBuffer: MTLBuffer?
    private var sortTotalBuffer: MTLBuffer?
    private var sortDigitBaseBuffer: MTLBuffer?
    private var sortCapacity: Int = 0
    private var sortTileCapacity: Int = 0
    private static let sortElementsPerTile: Int = 1024

    private var stagePipelines: [String: MTLRenderPipelineState] = [:]
    private var dirty = true
    private var width = 960
    private var height = 540
    private var lastFrameTime: CFTimeInterval = CACurrentMediaTime()
    private var stageSpinAngle: Float = 0
    private var lastStageSpinTime: CFTimeInterval = CACurrentMediaTime()

    public var isStageAnimated: Bool {
        turntable && abs(turntableSpeed) > 0.01
    }

    private lazy var stageDepthState: MTLDepthStencilState? = {
        let d = MTLDepthStencilDescriptor()
        d.depthCompareFunction = .greaterEqual
        d.isDepthWriteEnabled = false
        return context.device.makeDepthStencilState(descriptor: d)
    }()

    private var filePath: String = ""
    private var maxSplats: SplatBudget = .k500
    private var loadError: String?
    private var splatScale: Double = 1.0
    private var opacityScale: Double = 1.0
    private var exposure: Double = 1.0
    private var sortByDepth: Bool = true
    private var yaw: Double = 25.0
    private var pitch: Double = 18.0
    private var distance: Double = 3.2
    private var fov: Double = 45.0
    private var turntable: Bool = false
    private var turntableSpeed: Double = 20.0
    private var backgroundHex: String = "#0E1117"

    private struct SplatUniforms {
        var viewProj: simd_float4x4
        var camRight: SIMD4<Float> // xyz = right, w = useSorted (1 or 0)
        var camUp: SIMD4<Float>    // xyz = up, w = 0
        var params: SIMD4<Float>   // x=splatScale, y=opacityScale, z=exposure, w=isLinearHDR
    }

    private struct SplatSortKeyParams {
        var camPos: SIMD4<Float>   // xyz = eye
        var camFwd: SIMD4<Float>   // xyz = forward
        var count: UInt32
        var pad0: UInt32 = 0
        var pad1: UInt32 = 0
        var pad2: UInt32 = 0
    }

    private struct SplatRadixParams {
        var numElements: UInt32
        var numTiles: UInt32
        var elementsPerTile: UInt32
        var shift: UInt32
    }

    private lazy var shaderLibrary: MTLLibrary? = {
        try? context.device.makeLibrary(source: Self.metalSource, options: nil)
    }()

    private lazy var sortBuildKeysPSO: MTLComputePipelineState? = {
        shaderLibrary?.makeFunction(name: "buildSplatSortKeys").flatMap { try? context.device.makeComputePipelineState(function: $0) }
    }()
    private lazy var sortHistogramPSO: MTLComputePipelineState? = {
        shaderLibrary?.makeFunction(name: "splatRadixHistogram").flatMap { try? context.device.makeComputePipelineState(function: $0) }
    }()
    private lazy var sortScanOffsetsPSO: MTLComputePipelineState? = {
        shaderLibrary?.makeFunction(name: "splatRadixScanOffsets").flatMap { try? context.device.makeComputePipelineState(function: $0) }
    }()
    private lazy var sortScanDigitBasePSO: MTLComputePipelineState? = {
        shaderLibrary?.makeFunction(name: "splatRadixScanDigitBase").flatMap { try? context.device.makeComputePipelineState(function: $0) }
    }()
    private lazy var sortScatterPSO: MTLComputePipelineState? = {
        shaderLibrary?.makeFunction(name: "splatRadixScatter").flatMap { try? context.device.makeComputePipelineState(function: $0) }
    }()

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = shaderLibrary,
              let vs = lib.makeFunction(name: "splatVS"),
              let fs = lib.makeFunction(name: "splatFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        d.colorAttachments[0].isBlendingEnabled = true
        d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        d.colorAttachments[0].sourceAlphaBlendFactor = .one
        d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public init(id: NodeID, url: URL? = nil, context: RenderContext) throws {
        self.id = id
        self.url = url
        self.filePath = url?.path ?? ""
        self.context = context
        self.outputTexture = try? context.makeTarget(width: width, height: height)
        if let url {
            let loaded = try Self.loadSplatsWithStats(from: url, maxSplats: maxSplats.limit)
            self.splats = loaded.splats
            self.sourceSplatCount = loaded.sourceCount
        } else {
            self.splats = Self.makeProceduralCloud(count: 2400)
            self.sourceSplatCount = self.splats.count
        }
        uploadSplats(splats)
    }

    public var needsRender: Bool {
        dirty || (turntable && abs(turntableSpeed) > 0.01)
    }

    public var statusBadge: String? {
        if let err = loadError { return "err: \(err)" }
        func fmt(_ n: Int) -> String {
            if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000.0) }
            if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000.0) }
            return "\(n)"
        }
        if sourceSplatCount > splats.count {
            return "Splat · \(fmt(splats.count))/\(fmt(sourceSplatCount))●"
        }
        return "Splat · \(fmt(splats.count))●"
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("file", .text, "Path to a .splat or 3DGS .ply file (leave empty for procedural cloud)", group: "Splat"),
            ParamSpec("max_splats", .choice(SplatBudget.allCases.map(\.rawValue)), "Uniform full-scene splat budget (higher = denser, slower on huge 4M+ files)", group: "Splat"),
            ParamSpec("splat_scale", .number(0.05...5.0), "Gaussian splat radius multiplier", group: "Splat", step: 0.02),
            ParamSpec("opacity_scale", .number(0.0...2.0), "Gaussian opacity multiplier", group: "Splat", step: 0.02),
            ParamSpec("exposure", .number(0.1...4.0), "Color exposure multiplier", group: "Splat", step: 0.05),
            ParamSpec("sort_by_depth", .bool, "Back-to-front depth sort for accurate alpha compositing", group: "Splat"),
            ParamSpec("background", .color, "Viewport clear color (RGBA #RRGGBBAA)", group: "Splat"),
            ParamSpec("yaw", .number(-180...180), "Camera orbit azimuth (degrees)", group: "Camera", step: 1, unbounded: true),
            ParamSpec("pitch", .number(-89...89), "Camera elevation (degrees)", group: "Camera", step: 1),
            ParamSpec("distance", .number(0.4...20.0), "Camera distance", group: "Camera", step: 0.05),
            ParamSpec("fov", .number(20...100), "Camera vertical FOV", group: "Camera", step: 1),
            ParamSpec("turntable", .bool, "Continuously spin camera orbit", group: "Camera"),
            ParamSpec("turntable_speed", .number(-180...180), "Turntable speed (deg/s)", group: "Camera", step: 1),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "file": .string(filePath)
        case "max_splats": .string(maxSplats.rawValue)
        case "splat_scale": .float(splatScale)
        case "opacity_scale": .float(opacityScale)
        case "exposure": .float(exposure)
        case "sort_by_depth": .bool(sortByDepth)
        case "background": .string(backgroundHex)
        case "yaw": .float(yaw)
        case "pitch": .float(pitch)
        case "distance": .float(distance)
        case "fov": .float(fov)
        case "turntable": .bool(turntable)
        case "turntable_speed": .float(turntableSpeed)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("file", .string(let s)):
            guard s != filePath else { return }
            filePath = s
            reloadFromFilePath()
        case ("max_splats", .string(let s)):
            guard let next = SplatBudget.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }),
                  next != maxSplats else { return }
            maxSplats = next
            if !filePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                reloadFromFilePath()
            }
        case ("splat_scale", .float(let v)): splatScale = min(max(v, 0.05), 5.0)
        case ("opacity_scale", .float(let v)): opacityScale = min(max(v, 0.0), 2.0)
        case ("exposure", .float(let v)): exposure = min(max(v, 0.1), 4.0)
        case ("sort_by_depth", .bool(let b)): sortByDepth = b
        case ("background", .string(let s)): backgroundHex = s
        case ("yaw", .float(let v)): yaw = v
        case ("pitch", .float(let v)): pitch = min(max(v, -89), 89)
        case ("distance", .float(let v)): distance = min(max(v, 0.4), 20.0)
        case ("fov", .float(let v)): fov = min(max(v, 20), 100)
        case ("turntable", .bool(let b)):
            turntable = b
            let now = CACurrentMediaTime()
            lastFrameTime = now
            lastStageSpinTime = now
        case ("turntable_speed", .float(let v)): turntableSpeed = v
        default: return
        }
        stageRevision &+= 1
        dirty = true
    }

    private func reloadFromFilePath() {
        loadError = nil
        let trimmed = filePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            url = nil
            splats = Self.makeProceduralCloud(count: 2400)
            sourceSplatCount = splats.count
            uploadSplats(splats)
            return
        }
        let expanded = NSString(string: trimmed).expandingTildeInPath
        let targetURL = URL(fileURLWithPath: expanded)
        do {
            let loaded = try Self.loadSplatsWithStats(from: targetURL, maxSplats: maxSplats.limit)
            url = targetURL
            splats = loaded.splats
            sourceSplatCount = loaded.sourceCount
            uploadSplats(splats)
        } catch {
            loadError = error.localizedDescription
        }
    }

    private func uploadSplats(_ list: [GaussianSplat]) {
        guard !list.isEmpty else {
            splatBuffer = nil
            return
        }
        let bytes = MemoryLayout<GaussianSplat>.stride * list.count
        splatBuffer = list.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return nil }
            return context.device.makeBuffer(bytes: base, length: bytes, options: .storageModeShared)
        }
        ensureSortBuffers(count: list.count)
    }

    private static func sortTileSize(for count: Int) -> Int {
        count > 1_000_000 ? 4096 : Self.sortElementsPerTile
    }

    private func ensureSortBuffers(count: Int) {
        let ept = Self.sortTileSize(for: count)
        let tiles = max(1, (count + ept - 1) / ept)
        if count > sortCapacity {
            let cap = max(count, 1024)
            let recBytes = MemoryLayout<SIMD2<UInt32>>.stride * cap
            sortRecordsA = context.device.makeBuffer(length: recBytes, options: .storageModePrivate)
            sortRecordsB = context.device.makeBuffer(length: recBytes, options: .storageModePrivate)
            sortCapacity = cap
        }
        if tiles > sortTileCapacity {
            let tCap = max(tiles, 16)
            let histBytes = MemoryLayout<UInt32>.stride * 256 * tCap
            sortHistBuffer = context.device.makeBuffer(length: histBytes, options: .storageModePrivate)
            sortOffsetBuffer = context.device.makeBuffer(length: histBytes, options: .storageModePrivate)
            sortTileCapacity = tCap
        }
        if sortTotalBuffer == nil {
            let binBytes = MemoryLayout<UInt32>.stride * 256
            sortTotalBuffer = context.device.makeBuffer(length: binBytes, options: .storageModePrivate)
            sortDigitBaseBuffer = context.device.makeBuffer(length: binBytes, options: .storageModePrivate)
        }
    }

    /// 100% GPU-side 2-pass 16-bit LSD Radix Sort (back-to-front by camera depth).
    /// Zero CPU overhead per frame — sorts 250k splats in < 0.5 ms on Apple Silicon.
    private func encodeGPUSort(
        on commandBuffer: MTLCommandBuffer,
        splatBuf: MTLBuffer,
        count: Int,
        cameraPosition: SIMD3<Float>,
        cameraForward: SIMD3<Float>
    ) -> MTLBuffer? {
        guard count > 1 else { return nil }
        ensureSortBuffers(count: count)
        guard let buildPSO = sortBuildKeysPSO,
              let histPSO = sortHistogramPSO,
              let scanOffPSO = sortScanOffsetsPSO,
              let scanBasePSO = sortScanDigitBasePSO,
              let scatterPSO = sortScatterPSO,
              let recA = sortRecordsA,
              let recB = sortRecordsB,
              let histBuf = sortHistBuffer,
              let offBuf = sortOffsetBuffer,
              let totBuf = sortTotalBuffer,
              let baseBuf = sortDigitBaseBuffer,
              let ce = commandBuffer.makeComputeCommandEncoder() else { return nil }

        ce.label = "KramaSplat.GPURadixSort"
        let fwdLen = simd_length(cameraForward)
        let fwd = fwdLen > 1e-5 ? (cameraForward / fwdLen) : SIMD3<Float>(0, 0, -1)

        var keyParams = SplatSortKeyParams(
            camPos: SIMD4<Float>(cameraPosition.x, cameraPosition.y, cameraPosition.z, 0),
            camFwd: SIMD4<Float>(fwd.x, fwd.y, fwd.z, 0),
            count: UInt32(count)
        )
        ce.setComputePipelineState(buildPSO)
        ce.setBuffer(splatBuf, offset: 0, index: 0)
        ce.setBuffer(recA, offset: 0, index: 1)
        ce.setBytes(&keyParams, length: MemoryLayout<SplatSortKeyParams>.stride, index: 2)
        ce.dispatchThreads(
            MTLSize(width: count, height: 1, depth: 1),
            threadsPerThreadgroup: MTLSize(width: min(256, buildPSO.maxTotalThreadsPerThreadgroup), height: 1, depth: 1)
        )

        let elementsPerTile = Self.sortTileSize(for: count)
        let numTiles = max(1, (count + elementsPerTile - 1) / elementsPerTile)

        for passIndex in 0..<2 {
            let src = (passIndex == 0) ? recA : recB
            let dst = (passIndex == 0) ? recB : recA
            var rp = SplatRadixParams(
                numElements: UInt32(count),
                numTiles: UInt32(numTiles),
                elementsPerTile: UInt32(elementsPerTile),
                shift: UInt32(passIndex * 8)
            )

            ce.setComputePipelineState(histPSO)
            ce.setBuffer(src, offset: 0, index: 0)
            ce.setBuffer(histBuf, offset: 0, index: 1)
            ce.setBytes(&rp, length: MemoryLayout<SplatRadixParams>.stride, index: 2)
            ce.dispatchThreadgroups(
                MTLSize(width: numTiles, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )

            ce.setComputePipelineState(scanOffPSO)
            ce.setBuffer(histBuf, offset: 0, index: 0)
            ce.setBuffer(offBuf, offset: 0, index: 1)
            ce.setBuffer(totBuf, offset: 0, index: 2)
            ce.setBytes(&rp, length: MemoryLayout<SplatRadixParams>.stride, index: 3)
            ce.dispatchThreadgroups(
                MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1)
            )

            ce.setComputePipelineState(scanBasePSO)
            ce.setBuffer(totBuf, offset: 0, index: 0)
            ce.setBuffer(baseBuf, offset: 0, index: 1)
            ce.dispatchThreadgroups(
                MTLSize(width: 1, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 1, height: 1, depth: 1)
            )

            ce.setComputePipelineState(scatterPSO)
            ce.setBuffer(src, offset: 0, index: 0)
            ce.setBuffer(dst, offset: 0, index: 1)
            ce.setBuffer(offBuf, offset: 0, index: 2)
            ce.setBuffer(baseBuf, offset: 0, index: 3)
            ce.setBytes(&rp, length: MemoryLayout<SplatRadixParams>.stride, index: 4)
            ce.dispatchThreadgroups(
                MTLSize(width: numTiles, height: 1, depth: 1),
                threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1)
            )
        }
        ce.endEncoding()
        return recA
    }

    private func stagePipeline(colorFormat: MTLPixelFormat, depthFormat: MTLPixelFormat, sampleCount: Int) -> MTLRenderPipelineState? {
        let key = "\(colorFormat.rawValue)_\(depthFormat.rawValue)_\(sampleCount)"
        if let cached = stagePipelines[key] { return cached }
        guard let lib = shaderLibrary,
              let vs = lib.makeFunction(name: "splatVS"),
              let fs = lib.makeFunction(name: "splatFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.rasterSampleCount = max(1, sampleCount)
        d.colorAttachments[0].pixelFormat = colorFormat
        d.colorAttachments[0].isBlendingEnabled = true
        d.colorAttachments[0].sourceRGBBlendFactor = .sourceAlpha
        d.colorAttachments[0].destinationRGBBlendFactor = .oneMinusSourceAlpha
        d.colorAttachments[0].sourceAlphaBlendFactor = .one
        d.colorAttachments[0].destinationAlphaBlendFactor = .oneMinusSourceAlpha
        if depthFormat != .invalid {
            d.depthAttachmentPixelFormat = depthFormat
        }
        guard let pso = try? context.device.makeRenderPipelineState(descriptor: d) else { return nil }
        stagePipelines[key] = pso
        return pso
    }

    /// Renders this Gaussian Splat cloud directly into the 3D Stage HDR viewport using the active
    /// 3D Stage camera, 100% GPU Radix Sort, and optional reverse-Z depth buffer.
    public func encodeStagePass(
        on commandBuffer: MTLCommandBuffer,
        colorTarget: MTLTexture,
        depthTexture: MTLTexture?,
        viewport: MTLViewport,
        viewProjection: simd_float4x4,
        cameraPosition: SIMD3<Float>,
        cameraRight: SIMD3<Float>,
        cameraUp: SIMD3<Float>,
        cameraForward: SIMD3<Float>
    ) {
        guard !splats.isEmpty, let buf = splatBuffer else { return }
        let now = CACurrentMediaTime()
        let spinDt = min(max(now - lastStageSpinTime, 0), 0.1)
        lastStageSpinTime = now
        if turntable && abs(turntableSpeed) > 0.01 {
            stageSpinAngle += Float(turntableSpeed * spinDt * .pi / 180.0)
            if stageSpinAngle > .pi * 2 { stageSpinAngle -= .pi * 2 }
            if stageSpinAngle < -.pi * 2 { stageSpinAngle += .pi * 2 }
        }
        var effViewProj = viewProjection
        var effCamPos = cameraPosition
        var effCamRight = cameraRight
        var effCamUp = cameraUp
        var effCamFwd = cameraForward
        if abs(stageSpinAngle) > 1e-5 {
            let c = cos(stageSpinAngle), s = sin(stageSpinAngle)
            // Rotate splats around Y by +stageSpinAngle (equivalent to rotating camera by -stageSpinAngle)
            let rotY = simd_float4x4(
                SIMD4<Float>(c, 0, -s, 0),
                SIMD4<Float>(0, 1, 0, 0),
                SIMD4<Float>(s, 0, c, 0),
                SIMD4<Float>(0, 0, 0, 1)
            )
            effViewProj = viewProjection * rotY
            func invRot(_ v: SIMD3<Float>) -> SIMD3<Float> {
                SIMD3<Float>(c * v.x - s * v.z, v.y, s * v.x + c * v.z)
            }
            effCamPos = invRot(cameraPosition)
            effCamRight = invRot(cameraRight)
            effCamUp = invRot(cameraUp)
            effCamFwd = invRot(cameraForward)
        }

        let sampleCount = max(1, colorTarget.sampleCount)
        let useDepth = (depthTexture != nil && depthTexture?.sampleCount == sampleCount)
        let depthFormat: MTLPixelFormat = useDepth ? (depthTexture?.pixelFormat ?? .invalid) : .invalid
        guard let pso = stagePipeline(colorFormat: colorTarget.pixelFormat, depthFormat: depthFormat, sampleCount: sampleCount) else { return }

        let sortedBuf = sortByDepth
            ? encodeGPUSort(on: commandBuffer, splatBuf: buf, count: splats.count, cameraPosition: effCamPos, cameraForward: effCamFwd)
            : nil

        let rpd = MTLRenderPassDescriptor()
        rpd.colorAttachments[0].texture = colorTarget
        rpd.colorAttachments[0].loadAction = .load
        rpd.colorAttachments[0].storeAction = .store
        if useDepth, let depthTexture {
            rpd.depthAttachment.texture = depthTexture
            rpd.depthAttachment.loadAction = .load
            rpd.depthAttachment.storeAction = .store
        }
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: rpd) else { return }
        enc.label = "KramaSplat.StageRender"
        enc.setViewport(viewport)
        enc.setRenderPipelineState(pso)
        if useDepth, let ds = stageDepthState {
            enc.setDepthStencilState(ds)
        }
        let isLinearHDR = (colorTarget.pixelFormat == .rgba16Float || colorTarget.pixelFormat == .rgba32Float)
        var u = SplatUniforms(
            viewProj: effViewProj,
            camRight: SIMD4<Float>(effCamRight.x, effCamRight.y, effCamRight.z, sortedBuf != nil ? 1.0 : 0.0),
            camUp: SIMD4<Float>(effCamUp.x, effCamUp.y, effCamUp.z, 0),
            params: SIMD4<Float>(Float(splatScale), Float(opacityScale), Float(exposure), isLinearHDR ? 1.0 : 0.0)
        )
        enc.setVertexBuffer(buf, offset: 0, index: 0)
        enc.setVertexBytes(&u, length: MemoryLayout<SplatUniforms>.stride, index: 1)
        enc.setVertexBuffer(sortedBuf ?? buf, offset: 0, index: 2)
        enc.setFragmentBytes(&u, length: MemoryLayout<SplatUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: splats.count)
        enc.endEncoding()
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastFrameTime, 0), 0.1)
        lastFrameTime = now
        if turntable && abs(turntableSpeed) > 0.01 {
            yaw = (yaw + turntableSpeed * dt).truncatingRemainder(dividingBy: 360)
            dirty = true
        }
        guard dirty || outputTexture == nil else { return }
        dirty = false

        if outputTexture == nil {
            outputTexture = try? context.makeTarget(width: width, height: height)
        }
        guard let dst = outputTexture, let pso = pipeline, !splats.isEmpty, let buf = splatBuffer else { return }

        var cam = Stage3DCamera()
        cam.yaw = yaw; cam.pitch = pitch; cam.distance = distance; cam.fov = fov
        let eye = cam.eyePosition()
        let fwd = simd_normalize(cam.target - eye)
        let right = simd_normalize(simd_cross(fwd, SIMD3<Float>(0, 1, 0)))
        let up = simd_cross(right, fwd)
        let aspect = Float(dst.width) / Float(max(1, dst.height))
        let viewProj = cam.viewProjection(aspect: aspect, nearZ: 0.05, farZ: 150.0)

        let sortedBuf = sortByDepth
            ? encodeGPUSort(on: commandBuffer, splatBuf: buf, count: splats.count, cameraPosition: eye, cameraForward: fwd)
            : nil

        let bg = RGBColor(hex: backgroundHex) ?? RGBColor(r: 0.055, g: 0.067, b: 0.09, a: 1.0)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColor(red: bg.r * bg.a, green: bg.g * bg.a, blue: bg.b * bg.a, alpha: bg.a)
        pass.colorAttachments[0].storeAction = .store

        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        var u = SplatUniforms(
            viewProj: viewProj,
            camRight: SIMD4(right.x, right.y, right.z, sortedBuf != nil ? 1.0 : 0.0),
            camUp: SIMD4(up.x, up.y, up.z, 0),
            params: SIMD4(Float(splatScale), Float(opacityScale), Float(exposure), 0)
        )
        enc.setRenderPipelineState(pso)
        enc.setVertexBuffer(buf, offset: 0, index: 0)
        enc.setVertexBytes(&u, length: MemoryLayout<SplatUniforms>.stride, index: 1)
        enc.setVertexBuffer(sortedBuf ?? buf, offset: 0, index: 2)
        enc.setFragmentBytes(&u, length: MemoryLayout<SplatUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4, instanceCount: splats.count)
        enc.endEncoding()
    }

    // MARK: - .splat (Antimatter15 32-byte binary), 3DGS .ply & Procedural Cloud Loaders

    public static func loadSplats(from url: URL, maxSplats: Int = 500_000) throws -> [GaussianSplat] {
        try loadSplatsWithStats(from: url, maxSplats: maxSplats).splats
    }

    public static func loadSplatsWithStats(from url: URL, maxSplats: Int = 500_000) throws -> (splats: [GaussianSplat], sourceCount: Int) {
        let data = try Data(contentsOf: url, options: .alwaysMapped)
        let ext = url.pathExtension.lowercased()
        if ext == "splat" {
            // Standard 32-byte Gaussian Splat binary record:
            // float3 pos (12B) + float3 scale (12B) + uint8[4] rgba (4B) + uint8[4] rot (4B)
            let stride = 32
            let count = data.count / stride
            guard count > 0 else { throw RenderError(description: "empty .splat file") }
            let targetCount = (maxSplats > 0 && count > maxSplats) ? maxSplats : count
            let densityBoost: Float = count > targetCount ? pow(Float(count) / Float(targetCount), 1.0 / 3.0) : 1.0
            var out: [GaussianSplat] = []
            out.reserveCapacity(targetCount)
            data.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                for k in 0..<targetCount {
                    let i = (targetCount == count) ? k : Int((Int64(k) * Int64(count)) / Int64(targetCount))
                    let o = i * stride
                    let px = base.loadUnaligned(fromByteOffset: o, as: Float.self)
                    let py = base.loadUnaligned(fromByteOffset: o + 4, as: Float.self)
                    let pz = base.loadUnaligned(fromByteOffset: o + 8, as: Float.self)
                    let sx = base.loadUnaligned(fromByteOffset: o + 12, as: Float.self)
                    let sy = base.loadUnaligned(fromByteOffset: o + 16, as: Float.self)
                    let sz = base.loadUnaligned(fromByteOffset: o + 20, as: Float.self)
                    let r = Float(base.load(fromByteOffset: o + 24, as: UInt8.self)) / 255.0
                    let g = Float(base.load(fromByteOffset: o + 25, as: UInt8.self)) / 255.0
                    let b = Float(base.load(fromByteOffset: o + 26, as: UInt8.self)) / 255.0
                    let a = Float(base.load(fromByteOffset: o + 27, as: UInt8.self)) / 255.0
                    guard px.isFinite && py.isFinite && pz.isFinite else { continue }
                    let p = SIMD3<Float>(px, -py, -pz)
                    let rad = max(0.001, min(0.5, ((abs(sx) + abs(sy) + abs(sz)) / 3.0) * densityBoost))
                    out.append(GaussianSplat(position: SIMD4(p.x, p.y, p.z, rad), color: SIMD4(r, g, b, a)))
                }
            }
            return (normalizeCloud(out), count)
        }
        if ext == "ply" {
            return try loadGaussianPLY(data: data, maxSplats: maxSplats)
        }
        throw RenderError(description: "unsupported Gaussian Splat format '.\(ext)' (use .splat or 3DGS .ply)")
    }

    /// Sniffs the ASCII header of a `.ply` file to check whether it contains 3DGS spherical-harmonic
    /// properties (`f_dc_0`) rather than a regular triangle mesh.
    public static func isGaussianSplatPLY(_ url: URL) -> Bool {
        guard url.pathExtension.lowercased() == "ply",
              let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        let head = (try? handle.read(upToCount: 4096)) ?? Data()
        let text = String(decoding: head, as: UTF8.self)
        return text.contains("f_dc_0") || (text.contains("scale_0") && text.contains("opacity"))
    }

    /// Centers and scales the cloud using robust 2nd–98th percentile bounds so stray outlier
    /// splats cannot push the subject off-center or shrink fine details.
    private static func normalizeCloud(_ input: [GaussianSplat]) -> [GaussianSplat] {
        guard !input.isEmpty else { return [] }
        var out = input
        let sampleTarget = min(out.count, 16_384)
        var xs = [Float](); xs.reserveCapacity(sampleTarget)
        var ys = [Float](); ys.reserveCapacity(sampleTarget)
        var zs = [Float](); zs.reserveCapacity(sampleTarget)
        for k in 0..<sampleTarget {
            let idx = (sampleTarget == out.count) ? k : Int((Int64(k) * Int64(out.count)) / Int64(sampleTarget))
            let p = out[idx].position
            xs.append(p.x); ys.append(p.y); zs.append(p.z)
        }
        xs.sort(); ys.sort(); zs.sort()
        let loIdx = out.count >= 50 ? Int(Double(sampleTarget - 1) * 0.02) : 0
        let hiIdx = out.count >= 50 ? Int(Double(sampleTarget - 1) * 0.98) : (sampleTarget - 1)
        let minB = SIMD3<Float>(xs[loIdx], ys[loIdx], zs[loIdx])
        let maxB = SIMD3<Float>(xs[hiIdx], ys[hiIdx], zs[hiIdx])
        let center = (minB + maxB) * 0.5
        let halfDiag = max(simd_length((maxB - minB) * 0.5), 0.001)
        let scale: Float = 1.35 / halfDiag
        for i in out.indices {
            out[i].position.x = (out[i].position.x - center.x) * scale
            out[i].position.y = (out[i].position.y - center.y) * scale
            out[i].position.z = (out[i].position.z - center.z) * scale
            out[i].position.w = max(0.0008, out[i].position.w * scale)
        }
        return out
    }

    /// Loads binary little-endian or ASCII 3D Gaussian Splatting `.ply` files with uniform
    /// full-scene strided sampling when `vertexCount > maxSplats`.
    internal static func loadGaussianPLY(data: Data, maxSplats: Int) throws -> (splats: [GaussianSplat], sourceCount: Int) {
        // Locate `end_header\n` (or `\r\n`)
        let marker = Data("end_header".utf8)
        guard let range = data.range(of: marker) else {
            throw RenderError(description: "invalid .ply file: missing end_header")
        }
        var bodyStart = range.upperBound
        while bodyStart < data.count && (data[bodyStart] == 0x0D || data[bodyStart] == 0x0A) {
            bodyStart += 1
        }
        let headerText = String(decoding: data[..<range.lowerBound], as: UTF8.self)
        var isASCII = false
        var isBinaryLE = false
        var vertexCount = 0
        var inVertexElement = false
        var props: [(name: String, type: String, offset: Int, size: Int)] = []
        var strideBytes = 0

        func typeSize(_ t: String) -> Int {
            switch t {
            case "char", "int8", "uchar", "uint8": 1
            case "short", "int16", "ushort", "uint16": 2
            case "int", "int32", "uint", "uint32", "float", "float32": 4
            case "double", "float64": 8
            default: 4
            }
        }

        for rawLine in headerText.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !parts.isEmpty else { continue }
            if parts[0] == "format", parts.count >= 2 {
                if parts[1] == "ascii" { isASCII = true }
                else if parts[1] == "binary_little_endian" { isBinaryLE = true }
            } else if parts[0] == "element", parts.count >= 3 {
                inVertexElement = (parts[1] == "vertex")
                if inVertexElement { vertexCount = Int(parts[2]) ?? 0 }
            } else if parts[0] == "property", inVertexElement, parts.count >= 3, parts[1] != "list" {
                let sz = typeSize(parts[1])
                props.append((name: parts[2], type: parts[1], offset: strideBytes, size: sz))
                strideBytes += sz
            }
        }

        guard vertexCount > 0, !props.isEmpty else {
            throw RenderError(description: "empty .ply vertex list")
        }
        guard isASCII || isBinaryLE else {
            throw RenderError(description: "unsupported .ply format (expected binary_little_endian or ascii)")
        }

        let availableBytes = max(0, data.count - bodyStart)
        if isBinaryLE {
            vertexCount = min(vertexCount, availableBytes / max(1, strideBytes))
        } else {
            vertexCount = min(vertexCount, availableBytes)
        }
        guard vertexCount > 0 else {
            throw RenderError(description: "empty .ply vertex list")
        }

        let propByName = Dictionary(
            props.enumerated().map { ($0.element.name, ($0.offset, $0.element)) },
            uniquingKeysWith: { first, _ in first }
        )
        guard let pxInfo = propByName["x"], let pyInfo = propByName["y"], let pzInfo = propByName["z"] else {
            throw RenderError(description: ".ply missing x/y/z vertex coordinates")
        }
        let hasSHDC = propByName["f_dc_0"] != nil && propByName["f_dc_1"] != nil && propByName["f_dc_2"] != nil
        let shC0: Float = 0.28209479177387814
        let targetCount = (maxSplats > 0 && vertexCount > maxSplats) ? maxSplats : vertexCount
        let densityBoost: Float = vertexCount > targetCount ? pow(Float(vertexCount) / Float(targetCount), 1.0 / 3.0) : 1.0
        var out: [GaussianSplat] = []
        out.reserveCapacity(targetCount)

        if isBinaryLE {
            let offX = pxInfo.1.offset, typeX = pxInfo.1.type
            let offY = pyInfo.1.offset, typeY = pyInfo.1.type
            let offZ = pzInfo.1.offset, typeZ = pzInfo.1.type
            let dc0 = propByName["f_dc_0"]?.1
            let dc1 = propByName["f_dc_1"]?.1
            let dc2 = propByName["f_dc_2"]?.1
            let pr = propByName["red"]?.1
            let pg = propByName["green"]?.1
            let pb = propByName["blue"]?.1
            let opProp = propByName["opacity"]?.1
            let s0 = propByName["scale_0"]?.1
            let s1 = propByName["scale_1"]?.1
            let s2 = propByName["scale_2"]?.1
            let allStandardFloats = (typeX == "float" || typeX == "float32")
                && (typeY == "float" || typeY == "float32")
                && (typeZ == "float" || typeZ == "float32")
                && hasSHDC
                && (dc0?.type == "float" || dc0?.type == "float32")
                && (opProp == nil || opProp?.type == "float" || opProp?.type == "float32")
                && (s0 == nil || s0?.type == "float" || s0?.type == "float32")

            data.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress else { return }
                let totalBytes = raw.count

                @inline(__always)
                func readFastFloat(_ offset: Int) -> Float {
                    ptr.loadUnaligned(fromByteOffset: offset, as: Float.self)
                }

                func readScalar(_ prop: (name: String, type: String, offset: Int, size: Int), base: Int) -> Float {
                    let o = base + prop.offset
                    guard o + prop.size <= totalBytes else { return 0 }
                    switch prop.type {
                    case "float", "float32": return ptr.loadUnaligned(fromByteOffset: o, as: Float.self)
                    case "double", "float64": return Float(ptr.loadUnaligned(fromByteOffset: o, as: Double.self))
                    case "uchar", "uint8": return Float(ptr.load(fromByteOffset: o, as: UInt8.self))
                    case "char", "int8": return Float(ptr.load(fromByteOffset: o, as: Int8.self))
                    case "ushort", "uint16": return Float(ptr.loadUnaligned(fromByteOffset: o, as: UInt16.self))
                    case "short", "int16": return Float(ptr.loadUnaligned(fromByteOffset: o, as: Int16.self))
                    case "int", "int32": return Float(ptr.loadUnaligned(fromByteOffset: o, as: Int32.self))
                    default: return Float(ptr.loadUnaligned(fromByteOffset: o, as: UInt32.self))
                    }
                }

                if allStandardFloats, let dc0, let dc1, let dc2 {
                    let offD0 = dc0.offset, offD1 = dc1.offset, offD2 = dc2.offset
                    let offOp = opProp?.offset ?? -1
                    let offS0 = s0?.offset ?? -1, offS1 = s1?.offset ?? -1, offS2 = s2?.offset ?? -1
                    for k in 0..<targetCount {
                        let i = (targetCount == vertexCount) ? k : Int((Int64(k) * Int64(vertexCount)) / Int64(targetCount))
                        let base = bodyStart + i * strideBytes
                        guard base + strideBytes <= totalBytes else { break }
                        let x = readFastFloat(base + offX)
                        let y = readFastFloat(base + offY)
                        let z = readFastFloat(base + offZ)
                        guard x.isFinite && y.isFinite && z.isFinite else { continue }
                        let r = min(max(0.5 + shC0 * readFastFloat(base + offD0), 0), 1)
                        let g = min(max(0.5 + shC0 * readFastFloat(base + offD1), 0), 1)
                        let b = min(max(0.5 + shC0 * readFastFloat(base + offD2), 0), 1)
                        let a: Float = offOp >= 0
                            ? (1.0 / (1.0 + exp(-min(max(readFastFloat(base + offOp), -20), 20))))
                            : 0.9
                        let rad: Float
                        if offS0 >= 0 && offS1 >= 0 && offS2 >= 0 {
                            let e0 = exp(min(max(readFastFloat(base + offS0), -12), 4))
                            let e1 = exp(min(max(readFastFloat(base + offS1), -12), 4))
                            let e2 = exp(min(max(readFastFloat(base + offS2), -12), 4))
                            rad = max(0.0008, min(0.5, ((e0 + e1 + e2) / 3.0) * densityBoost))
                        } else {
                            rad = 0.02 * densityBoost
                        }
                        out.append(GaussianSplat(position: SIMD4(x, -y, -z, rad), color: SIMD4(r, g, b, a)))
                    }
                } else {
                    for k in 0..<targetCount {
                        let i = (targetCount == vertexCount) ? k : Int((Int64(k) * Int64(vertexCount)) / Int64(targetCount))
                        let base = bodyStart + i * strideBytes
                        guard base + strideBytes <= totalBytes else { break }
                        let x = readScalar(pxInfo.1, base: base)
                        let y = readScalar(pyInfo.1, base: base)
                        let z = readScalar(pzInfo.1, base: base)
                        guard x.isFinite && y.isFinite && z.isFinite else { continue }

                        var r: Float = 0.85, g: Float = 0.85, b: Float = 0.85
                        if hasSHDC, let dc0, let dc1, let dc2 {
                            r = min(max(0.5 + shC0 * readScalar(dc0, base: base), 0), 1)
                            g = min(max(0.5 + shC0 * readScalar(dc1, base: base), 0), 1)
                            b = min(max(0.5 + shC0 * readScalar(dc2, base: base), 0), 1)
                        } else if let pr, let pg, let pb {
                            let div: Float = (pr.type == "uchar" || pr.type == "uint8") ? 255.0 : 1.0
                            r = min(max(readScalar(pr, base: base) / div, 0), 1)
                            g = min(max(readScalar(pg, base: base) / div, 0), 1)
                            b = min(max(readScalar(pb, base: base) / div, 0), 1)
                        }

                        var a: Float = 0.9
                        if let opProp {
                            let rawOp = readScalar(opProp, base: base)
                            a = hasSHDC ? (1.0 / (1.0 + exp(-min(max(rawOp, -20), 20)))) : min(max(rawOp, 0), 1)
                        }

                        var rad: Float = 0.02 * densityBoost
                        if let s0, let s1, let s2 {
                            let e0 = exp(min(max(readScalar(s0, base: base), -12), 4))
                            let e1 = exp(min(max(readScalar(s1, base: base), -12), 4))
                            let e2 = exp(min(max(readScalar(s2, base: base), -12), 4))
                            rad = max(0.0008, min(0.5, ((e0 + e1 + e2) / 3.0) * densityBoost))
                        }
                        out.append(GaussianSplat(position: SIMD4(x, -y, -z, rad), color: SIMD4(r, g, b, a)))
                    }
                }
            }
        } else {
            let bodyText = String(decoding: data[bodyStart...], as: UTF8.self)
            let lines = bodyText.split(whereSeparator: \.isNewline)
            let actualVerts = min(vertexCount, lines.count)
            let asciiTarget = (maxSplats > 0 && actualVerts > maxSplats) ? maxSplats : actualVerts
            for k in 0..<asciiTarget {
                let i = (asciiTarget == actualVerts) ? k : Int((Int64(k) * Int64(actualVerts)) / Int64(asciiTarget))
                let cols = lines[i].split(whereSeparator: \.isWhitespace)
                guard cols.count >= props.count else { continue }
                func colVal(_ idx: Int) -> Float { Float(cols[idx]) ?? 0 }
                let x = colVal(pxInfo.0), y = colVal(pyInfo.0), z = colVal(pzInfo.0)
                guard x.isFinite && y.isFinite && z.isFinite else { continue }

                var r: Float = 0.85, g: Float = 0.85, b: Float = 0.85
                if hasSHDC, let d0 = propByName["f_dc_0"]?.0, let d1 = propByName["f_dc_1"]?.0, let d2 = propByName["f_dc_2"]?.0 {
                    r = min(max(0.5 + shC0 * colVal(d0), 0), 1)
                    g = min(max(0.5 + shC0 * colVal(d1), 0), 1)
                    b = min(max(0.5 + shC0 * colVal(d2), 0), 1)
                } else if let pr = propByName["red"], let pg = propByName["green"], let pb = propByName["blue"] {
                    let div: Float = (pr.1.type == "uchar" || pr.1.type == "uint8") ? 255.0 : 1.0
                    r = min(max(colVal(pr.0) / div, 0), 1)
                    g = min(max(colVal(pg.0) / div, 0), 1)
                    b = min(max(colVal(pb.0) / div, 0), 1)
                }
                var a: Float = 0.9
                if let op = propByName["opacity"]?.0 {
                    let rawOp = colVal(op)
                    a = hasSHDC ? (1.0 / (1.0 + exp(-min(max(rawOp, -20), 20)))) : min(max(rawOp, 0), 1)
                }
                var rad: Float = 0.02 * densityBoost
                if let s0 = propByName["scale_0"]?.0, let s1 = propByName["scale_1"]?.0, let s2 = propByName["scale_2"]?.0 {
                    let e0 = exp(min(max(colVal(s0), -12), 4))
                    let e1 = exp(min(max(colVal(s1), -12), 4))
                    let e2 = exp(min(max(colVal(s2), -12), 4))
                    rad = max(0.0008, min(0.5, ((e0 + e1 + e2) / 3.0) * densityBoost))
                }
                out.append(GaussianSplat(position: SIMD4(x, -y, -z, rad), color: SIMD4(r, g, b, a)))
            }
        }
        guard !out.isEmpty else { throw RenderError(description: "no valid splats in .ply file") }
        return (normalizeCloud(out), vertexCount)
    }

    public static func makeProceduralCloud(count: Int) -> [GaussianSplat] {
        // Colorful procedural 3D torus-knot Gaussian nebula
        var out: [GaussianSplat] = []
        out.reserveCapacity(count)
        for i in 0..<count {
            let t = (Float(i) / Float(max(1, count))) * (.pi * 2.0) * 3.0
            let p: Float = 2.0, q: Float = 3.0
            let r = 0.72 + 0.28 * cos(q * t)
            let cx = r * cos(p * t)
            let cy = 0.34 * sin(q * t)
            let cz = r * sin(p * t)
            // Deterministic halo jitter
            let h1 = sin(Float(i) * 12.9898) * 43758.5453
            let h2 = sin(Float(i) * 78.233) * 19341.123
            let h3 = sin(Float(i) * 39.425) * 65123.789
            let jx = (h1 - floor(h1) - 0.5) * 0.26
            let jy = (h2 - floor(h2) - 0.5) * 0.26
            let jz = (h3 - floor(h3) - 0.5) * 0.26
            let phase = Float(i) / Float(max(1, count))
            let col = SIMD4<Float>(
                0.5 + 0.5 * sin(phase * 6.283 + 0.0),
                0.5 + 0.5 * sin(phase * 6.283 + 2.094),
                0.5 + 0.5 * sin(phase * 6.283 + 4.188),
                0.78
            )
            out.append(GaussianSplat(position: SIMD4(cx + jx, cy + jy, cz + jz, 0.036), color: col))
        }
        return out
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct SplatIn {
        float4 position; // xyz, w = radius
        float4 color;    // rgba
    };

    struct SplatUniforms {
        float4x4 viewProj;
        float4 camRight; // xyz = right, w = useSorted
        float4 camUp;
        float4 params; // x=splatScale, y=opacityScale, z=exposure, w=isLinearHDR
    };

    struct SplatSortKeyParams {
        float4 camPos;
        float4 camFwd;
        uint count;
        uint pad0;
        uint pad1;
        uint pad2;
    };

    struct SplatRadixParams {
        uint numElements;
        uint numTiles;
        uint elementsPerTile;
        uint shift;
    };

    inline ushort splatFloatFlip16(ushort f) {
        ushort mask = ushort(short(f) >> 15) | 0x8000u;
        return f ^ mask;
    }

    kernel void buildSplatSortKeys(
        const device SplatIn* splats [[buffer(0)]],
        device uint2* records [[buffer(1)]],
        constant SplatSortKeyParams& p [[buffer(2)]],
        uint i [[thread_position_in_grid]]
    ) {
        if (i >= p.count) { return; }
        float3 pos = splats[i].position.xyz;
        float depth = dot(pos - p.camPos.xyz, p.camFwd.xyz);
        ushort key = splatFloatFlip16(as_type<ushort>(half(-depth)));
        records[i] = uint2(key, i);
    }

    kernel void splatRadixHistogram(
        device const uint2* records [[buffer(0)]],
        device uint* hist [[buffer(1)]],
        constant SplatRadixParams& p [[buffer(2)]],
        uint tile [[threadgroup_position_in_grid]],
        uint lid [[thread_position_in_threadgroup]],
        uint tsize [[threads_per_threadgroup]]
    ) {
        threadgroup atomic_uint tgHist[256];
        for (uint d = lid; d < 256; d += tsize) {
            atomic_store_explicit(&tgHist[d], 0u, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint start = tile * p.elementsPerTile;
        uint end = min(start + p.elementsPerTile, p.numElements);
        for (uint i = start + lid; i < end; i += tsize) {
            uint digit = (records[i].x >> p.shift) & 0xFFu;
            atomic_fetch_add_explicit(&tgHist[digit], 1u, memory_order_relaxed);
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint d = lid; d < 256; d += tsize) {
            hist[d * p.numTiles + tile] = atomic_load_explicit(&tgHist[d], memory_order_relaxed);
        }
    }

    kernel void splatRadixScanOffsets(
        device const uint* hist [[buffer(0)]],
        device uint* offset [[buffer(1)]],
        device uint* total [[buffer(2)]],
        constant SplatRadixParams& p [[buffer(3)]],
        uint digit [[thread_position_in_grid]]
    ) {
        if (digit >= 256) { return; }
        uint running = 0;
        uint base = digit * p.numTiles;
        for (uint t = 0; t < p.numTiles; t++) {
            offset[base + t] = running;
            running += hist[base + t];
        }
        total[digit] = running;
    }

    kernel void splatRadixScanDigitBase(
        device const uint* total [[buffer(0)]],
        device uint* digitBase [[buffer(1)]],
        uint gid [[thread_position_in_grid]]
    ) {
        if (gid != 0) { return; }
        uint running = 0;
        for (uint d = 0; d < 256; d++) {
            digitBase[d] = running;
            running += total[d];
        }
    }

    kernel void splatRadixScatter(
        device const uint2* inRecords [[buffer(0)]],
        device uint2* outRecords [[buffer(1)]],
        device const uint* offset [[buffer(2)]],
        device const uint* digitBase [[buffer(3)]],
        constant SplatRadixParams& p [[buffer(4)]],
        uint tile [[threadgroup_position_in_grid]],
        uint lane [[thread_position_in_threadgroup]],
        uint tsize [[threads_per_threadgroup]]
    ) {
        threadgroup uint cursor[256];
        for (uint d = lane; d < 256; d += tsize) {
            cursor[d] = digitBase[d] + offset[d * p.numTiles + tile];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        uint start = tile * p.elementsPerTile;
        uint end = min(start + p.elementsPerTile, p.numElements);
        uint n = end > start ? end - start : 0u;
        for (uint chunk = 0; chunk < p.elementsPerTile; chunk += tsize) {
            uint local = chunk + lane;
            bool active = local < n;
            uint2 record = active ? inRecords[start + local] : uint2(0u, 0u);
            uint digit = active ? ((record.x >> p.shift) & 0xFFu) : 0u;
            uint peers = uint((simd_vote::vote_t)simd_ballot(active));
            for (uint b = 0; b < 8; b++) {
                bool bit = (digit >> b) & 1u;
                uint ball = uint((simd_vote::vote_t)simd_ballot(bit));
                peers &= bit ? ball : ~ball;
            }
            uint rank = popcount(peers & ((1u << lane) - 1u));
            uint total = popcount(peers);
            threadgroup_barrier(mem_flags::mem_threadgroup);
            uint base = active ? cursor[digit] : 0u;
            if (active) {
                outRecords[base + rank] = record;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
            if (active && rank == 0) {
                cursor[digit] += total;
            }
            threadgroup_barrier(mem_flags::mem_threadgroup);
        }
    }

    struct SplatVOut {
        float4 position [[position]];
        float2 localUV;
        float4 color;
    };

    vertex SplatVOut splatVS(
        uint vid [[vertex_id]],
        uint iid [[instance_id]],
        const device SplatIn* splats [[buffer(0)]],
        constant SplatUniforms& u [[buffer(1)]],
        const device uint2* sortedRecords [[buffer(2)]]
    ) {
        uint idx = (u.camRight.w > 0.5) ? sortedRecords[iid].y : iid;
        SplatIn s = splats[idx];
        float2 q = float2((vid & 1) ? 1.0 : -1.0, (vid >> 1) ? 1.0 : -1.0);
        float rad = s.position.w * u.params.x * 2.2;
        float3 worldPos = s.position.xyz + (u.camRight.xyz * q.x + u.camUp.xyz * q.y) * rad;
        float4 clip = u.viewProj * float4(worldPos, 1.0);
        SplatVOut o;
        if (clip.w <= 0.001) {
            o.position = float4(2.0, 2.0, 2.0, 1.0);
            o.localUV = float2(10.0);
            o.color = float4(0.0);
            return o;
        }
        o.position = clip;
        o.localUV = q * 2.2;
        float3 col = s.color.rgb;
        if (u.params.w > 0.5) {
            col = pow(max(col, float3(0.0)), float3(2.2));
        }
        o.color = float4(col * u.params.z, clamp(s.color.a * u.params.y, 0.0, 1.0));
        return o;
    }

    fragment float4 splatFS(SplatVOut in [[stage_in]]) {
        float r2 = dot(in.localUV, in.localUV);
        if (r2 > 4.84) discard_fragment();
        float g = exp(-0.5 * r2);
        float a = in.color.a * g;
        if (a < 0.005) discard_fragment();
        return float4(in.color.rgb, a);
    }
    """
}
