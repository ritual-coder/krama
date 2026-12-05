import AppKit
@preconcurrency import CoreGraphics
@preconcurrency import CoreImage
import Foundation
import KramaCore
import Metal
@preconcurrency import Vision

/// Phase 12.1 Apple Silicon Neural Engine Hand, Body Pose & Face Landmark tracker (`vision-pose`).
/// Wire `Camera In (MacBook)` or any video/texture into `in` to extract real-time normalized
/// control signals (`hand_x`, `hand_y`, `pinch`, `openness`, `head_x`, `head_y`, `head_yaw`,
/// `mouth`, `body_x`, `body_y`, `hands_up`, `confidence`) and render a live neon skeleton HUD on `out`.
@MainActor
public final class VisionPoseNode: CanvasNode, TextureInputNode, StatusBadgeProviding {
    public static let modes = ["Hand + Face", "Hand", "Face", "Body Pose", "All"]

    public static let outputSignalPortNames: [String] = [
        "hand_x", "hand_y", "pinch", "openness",
        "head_x", "head_y", "head_yaw", "mouth",
        "body_x", "body_y", "hands_up", "confidence",
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true
    public private(set) var statusBadge: String? = "POSE · IDLE"

    public var trackingMode: String = "Hand + Face" { didSet { needsRender = true } }
    public var smoothing: Double = 0.28 { didSet { needsRender = true } }
    public var showOverlay: Bool = true { didSet { needsRender = true } }
    public var mirrorX: Bool = false { didSet { needsRender = true } }

    // Smoothed normalized output signals (0..1)
    public private(set) var handX: Double = 0.5
    public private(set) var handY: Double = 0.5
    public private(set) var pinch: Double = 0.0
    public private(set) var openness: Double = 0.0
    public private(set) var headX: Double = 0.5
    public private(set) var headY: Double = 0.5
    public private(set) var headYaw: Double = 0.5
    public private(set) var mouth: Double = 0.0
    public private(set) var bodyX: Double = 0.5
    public private(set) var bodyY: Double = 0.5
    public private(set) var handsUp: Double = 0.0
    public private(set) var confidence: Double = 0.0

    public var primarySignalValue: Double { pinch > 0.01 ? pinch : confidence }

    private struct OverlayFrame: Sendable {
        var handPoints: [CGPoint] = []
        var handSegments: [(CGPoint, CGPoint)] = []
        var bodyPoints: [CGPoint] = []
        var bodySegments: [(CGPoint, CGPoint)] = []
        var faceRect: CGRect?
        var facePoints: [CGPoint] = []
        var rawSignals: [String: Double] = [:]
        var detectedCount: Int = 0
    }

    private let context: RenderContext
    private let ciContext: CIContext
    private let colorSpace = CGColorSpaceCreateDeviceRGB()
    private let visionQueue = DispatchQueue(label: "krama.vision.pose", qos: .userInitiated)

    private var inputTexture: MTLTexture?
    private var latestOverlay = OverlayFrame()
    private var isBusy = false
    private var lastDispatchTime: CFTimeInterval = 0

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.ciContext = CIContext(mtlDevice: context.device, options: [
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
            .cacheIntermediates: false,
        ])
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("mode", .choice(Self.modes), "Apple Silicon Vision landmark detectors to run", group: "Vision"),
            ParamSpec("smoothing", .number(0...0.92), "Exponential smoothing on landmark signals", group: "Vision"),
            ParamSpec("overlay", .bool, "Draw live skeleton, hand joints, and face landmarks on output", group: "Vision"),
            ParamSpec("mirror_x", .bool, "Flip X coordinates horizontally for selfie camera control", group: "Vision"),
        ]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "mode": .string(trackingMode)
        case "smoothing": .float(smoothing)
        case "overlay": .bool(showOverlay)
        case "mirror_x": .bool(mirrorX)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("mode", .string(let s)) where Self.modes.contains(s): trackingMode = s
        case ("smoothing", .float(let v)): smoothing = min(max(v, 0), 0.92)
        case ("overlay", .bool(let b)): showOverlay = b
        case ("mirror_x", .bool(let b)): mirrorX = b
        default: break
        }
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        let next = textures["in"] ?? textures.values.first
        if next !== inputTexture {
            inputTexture = next
            needsRender = true
        } else if next != nil {
            needsRender = true
        }
    }

    public func signalValues() -> [String: Double] {
        [
            "hand_x": handX,
            "hand_y": handY,
            "pinch": pinch,
            "openness": openness,
            "head_x": headX,
            "head_y": headY,
            "head_yaw": headYaw,
            "mouth": mouth,
            "body_x": bodyX,
            "body_y": bodyY,
            "hands_up": handsUp,
            "confidence": confidence,
        ]
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard let srcTex = inputTexture else {
            renderEmptyPlaceholder(commandBuffer)
            needsRender = false
            return
        }

        let now = CACurrentMediaTime()
        if !isBusy && (now - lastDispatchTime) >= 0.033 { // up to ~30 Hz Neural Engine tracking
            lastDispatchTime = now
            if let cg = captureCGImage(from: srcTex, maxDimension: 512) {
                dispatchPoseTracking(cgImage: cg, mode: trackingMode, mirror: mirrorX)
            }
        }

        let w = srcTex.width
        let h = srcTex.height
        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = makeWritableTarget(width: w, height: h)
        }
        guard let target = outputTexture,
              let ciInput = CIImage(mtlTexture: srcTex, options: [.colorSpace: colorSpace]) else { return }

        let bounds = CGRect(x: 0, y: 0, width: w, height: h)
        var finalImg = ciInput
        if showOverlay, let hudCG = renderSkeletonOverlay(width: w, height: h, overlay: latestOverlay) {
            let hudCI = CIImage(cgImage: hudCG)
                .transformed(by: CGAffineTransform(scaleX: 1, y: -1).translatedBy(x: 0, y: -CGFloat(h)))
            finalImg = hudCI.composited(over: ciInput).cropped(to: bounds)
        }
        ciContext.render(finalImg, to: target, commandBuffer: commandBuffer, bounds: bounds, colorSpace: colorSpace)
        needsRender = false
    }

    // MARK: - Vision Landmark Worker

    private func dispatchPoseTracking(cgImage: CGImage, mode: String, mirror: Bool) {
        isBusy = true
        visionQueue.async { [weak self] in
            let frame = Self.detectLandmarksSync(cgImage: cgImage, mode: mode, mirror: mirror)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isBusy = false
                self.latestOverlay = frame
                let a = 1.0 - self.smoothing
                func blend(_ cur: inout Double, key: String) {
                    if let target = frame.rawSignals[key], target.isFinite {
                        cur = min(max(cur * (1.0 - a) + target * a, 0), 1)
                    }
                }
                blend(&self.handX, key: "hand_x")
                blend(&self.handY, key: "hand_y")
                blend(&self.pinch, key: "pinch")
                blend(&self.openness, key: "openness")
                blend(&self.headX, key: "head_x")
                blend(&self.headY, key: "head_y")
                blend(&self.headYaw, key: "head_yaw")
                blend(&self.mouth, key: "mouth")
                blend(&self.bodyX, key: "body_x")
                blend(&self.bodyY, key: "body_y")
                blend(&self.handsUp, key: "hands_up")
                blend(&self.confidence, key: "confidence")

                if frame.detectedCount > 0 {
                    self.statusBadge = String(format: "POSE · P:%.2f H:%.2f", self.pinch, self.headX)
                } else {
                    self.statusBadge = "POSE · SCAN"
                }
                self.needsRender = true
            }
        }
    }

    private nonisolated static func detectLandmarksSync(cgImage: CGImage, mode: String, mirror: Bool) -> OverlayFrame {
        var out = OverlayFrame()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        let wantHand = mode == "Hand" || mode == "Hand + Face" || mode == "All"
        let wantFace = mode == "Face" || mode == "Hand + Face" || mode == "All"
        let wantBody = mode == "Body Pose" || mode == "All"

        var requests: [VNRequest] = []
        let handReq = VNDetectHumanHandPoseRequest()
        handReq.maximumHandCount = 2
        if wantHand { requests.append(handReq) }

        let faceReq = VNDetectFaceLandmarksRequest()
        if wantFace { requests.append(faceReq) }

        let bodyReq = VNDetectHumanBodyPoseRequest()
        if wantBody { requests.append(bodyReq) }

        do { try handler.perform(requests) } catch { return out }

        var maxConf: Double = 0
        func mapX(_ x: CGFloat) -> CGFloat { mirror ? (1.0 - x) : x }

        // 1. Hand Pose Landmarks
        if wantHand, let hands = handReq.results, let primary = hands.first {
            out.detectedCount += hands.count
            if let allPts = try? primary.recognizedPoints(.all) {
                let good: [VNHumanHandPoseObservation.JointName: CGPoint] = allPts.compactMapValues { pt in
                    guard pt.confidence > 0.25 else { return nil }
                    maxConf = max(maxConf, Double(pt.confidence))
                    return CGPoint(x: pt.location.x, y: pt.location.y)
                }
                out.handPoints = Array(good.values)
                let chains: [[VNHumanHandPoseObservation.JointName]] = [
                    [.wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip],
                    [.wrist, .indexMCP, .indexPIP, .indexDIP, .indexTip],
                    [.wrist, .middleMCP, .middlePIP, .middleDIP, .middleTip],
                    [.wrist, .ringMCP, .ringPIP, .ringDIP, .ringTip],
                    [.wrist, .littleMCP, .littlePIP, .littleDIP, .littleTip],
                ]
                for chain in chains {
                    for i in 0..<(chain.count - 1) {
                        if let a = good[chain[i]], let b = good[chain[i + 1]] {
                            out.handSegments.append((a, b))
                        }
                    }
                }
                if let idx = good[.indexTip] ?? good[.wrist] {
                    out.rawSignals["hand_x"] = Double(mapX(idx.x))
                    out.rawSignals["hand_y"] = Double(idx.y)
                }
                if let thumb = good[.thumbTip], let idx = good[.indexTip] {
                    let dist = hypot(thumb.x - idx.x, thumb.y - idx.y)
                    let palmRef = good[.wrist].flatMap { w in good[.middleMCP].map { hypot(w.x - $0.x, w.y - $0.y) } } ?? 0.22
                    let normDist = dist / max(0.05, palmRef)
                    // 1.0 = tight pinch, 0.0 = wide open
                    out.rawSignals["pinch"] = Double(min(max(1.0 - (normDist - 0.12) / 0.75, 0), 1))
                }
                if let wrist = good[.wrist] {
                    let tips = [good[.thumbTip], good[.indexTip], good[.middleTip], good[.ringTip], good[.littleTip]].compactMap { $0 }
                    if !tips.isEmpty {
                        let avgR = tips.map { hypot($0.x - wrist.x, $0.y - wrist.y) }.reduce(0, +) / CGFloat(tips.count)
                        let palmRef = good[.middleMCP].map { hypot(wrist.x - $0.x, wrist.y - $0.y) } ?? 0.20
                        let ratio = avgR / max(0.05, palmRef)
                        out.rawSignals["openness"] = Double(min(max((ratio - 0.85) / 1.15, 0), 1))
                    }
                }
            }
        }

        // 2. Face Landmarks
        if wantFace, let face = faceReq.results?.first {
            out.detectedCount += 1
            maxConf = max(maxConf, Double(face.confidence))
            let bb = face.boundingBox
            out.faceRect = bb
            out.rawSignals["head_x"] = Double(mapX(bb.midX))
            out.rawSignals["head_y"] = Double(bb.midY)
            if let yaw = face.yaw?.doubleValue {
                // Vision yaw is radians roughly in [-1.2, 1.2] -> map to [0, 1]
                out.rawSignals["head_yaw"] = min(max(0.5 + yaw / 1.6, 0), 1)
            }
            if let lm = face.landmarks {
                let regions = [lm.faceContour, lm.leftEye, lm.rightEye, lm.outerLips, lm.innerLips, lm.nose]
                for reg in regions.compactMap({ $0 }) {
                    for p in reg.normalizedPoints {
                        out.facePoints.append(CGPoint(x: bb.origin.x + p.x * bb.width, y: bb.origin.y + p.y * bb.height))
                    }
                }
                if let lips = lm.innerLips ?? lm.outerLips, lips.pointCount >= 4 {
                    let ys = lips.normalizedPoints.map(\.y)
                    let xs = lips.normalizedPoints.map(\.x)
                    let hSpan = (ys.max() ?? 0) - (ys.min() ?? 0)
                    let wSpan = max(0.01, (xs.max() ?? 0) - (xs.min() ?? 0))
                    out.rawSignals["mouth"] = Double(min(max((hSpan / wSpan - 0.08) / 0.55, 0), 1))
                }
            }
        }

        // 3. Body Pose Landmarks
        if wantBody, let body = bodyReq.results?.first, let allPts = try? body.recognizedPoints(.all) {
            out.detectedCount += 1
            let good: [VNHumanBodyPoseObservation.JointName: CGPoint] = allPts.compactMapValues { pt in
                guard pt.confidence > 0.2 else { return nil }
                maxConf = max(maxConf, Double(pt.confidence))
                return CGPoint(x: pt.location.x, y: pt.location.y)
            }
            out.bodyPoints = Array(good.values)
            let bones: [(VNHumanBodyPoseObservation.JointName, VNHumanBodyPoseObservation.JointName)] = [
                (.nose, .neck), (.neck, .leftShoulder), (.neck, .rightShoulder),
                (.leftShoulder, .leftElbow), (.leftElbow, .leftWrist),
                (.rightShoulder, .rightElbow), (.rightElbow, .rightWrist),
                (.neck, .root), (.root, .leftHip), (.root, .rightHip),
                (.leftHip, .leftKnee), (.leftKnee, .leftAnkle),
                (.rightHip, .rightKnee), (.rightKnee, .rightAnkle),
            ]
            for (a, b) in bones {
                if let pa = good[a], let pb = good[b] { out.bodySegments.append((pa, pb)) }
            }
            if let center = good[.neck] ?? good[.root] {
                out.rawSignals["body_x"] = Double(mapX(center.x))
                out.rawSignals["body_y"] = Double(center.y)
            }
            if let ls = good[.leftShoulder], let rs = good[.rightShoulder] {
                let shoulderY = (ls.y + rs.y) * 0.5
                let maxWristY = max(good[.leftWrist]?.y ?? 0, good[.rightWrist]?.y ?? 0)
                out.rawSignals["hands_up"] = Double(min(max((maxWristY - (shoulderY - 0.15)) / 0.35, 0), 1))
            }
        }

        out.rawSignals["confidence"] = min(max(maxConf, 0), 1)
        return out
    }

    // MARK: - Neon Skeleton Overlay

    private func renderSkeletonOverlay(width w: Int, height h: Int, overlay: OverlayFrame) -> CGImage? {
        let cs = CGColorSpaceCreateDeviceRGB()
        let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: cs, bitmapInfo: info) else {
            return nil
        }

        let fw = CGFloat(w), fh = CGFloat(h)
        // Vision normalized points have (0,0) at bottom-left, matching CGContext!
        func pt(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * fw, y: p.y * fh) }

        // Body bones (cyan)
        if !overlay.bodySegments.isEmpty {
            ctx.setStrokeColor(CGColor(red: 0.22, green: 0.86, blue: 0.98, alpha: 0.9))
            ctx.setLineWidth(3)
            for (a, b) in overlay.bodySegments {
                ctx.move(to: pt(a)); ctx.addLine(to: pt(b)); ctx.strokePath()
            }
            ctx.setFillColor(CGColor(red: 0.90, green: 0.98, blue: 1.0, alpha: 1))
            for p in overlay.bodyPoints {
                let c = pt(p)
                ctx.fillEllipse(in: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8))
            }
        }

        // Hand bones (electric lime)
        if !overlay.handSegments.isEmpty {
            ctx.setStrokeColor(CGColor(red: 0.64, green: 0.94, blue: 0.22, alpha: 0.95))
            ctx.setLineWidth(2.6)
            for (a, b) in overlay.handSegments {
                ctx.move(to: pt(a)); ctx.addLine(to: pt(b)); ctx.strokePath()
            }
            ctx.setFillColor(CGColor(red: 0.98, green: 0.96, blue: 0.35, alpha: 1))
            for p in overlay.handPoints {
                let c = pt(p)
                ctx.fillEllipse(in: CGRect(x: c.x - 3.5, y: c.y - 3.5, width: 7, height: 7))
            }
        }

        // Face box & landmarks (amber)
        if let bb = overlay.faceRect {
            let rect = CGRect(x: bb.origin.x * fw, y: bb.origin.y * fh, width: bb.width * fw, height: bb.height * fh)
            ctx.setStrokeColor(CGColor(red: 0.98, green: 0.72, blue: 0.22, alpha: 0.85))
            ctx.setLineWidth(2)
            ctx.stroke(rect)
            ctx.setFillColor(CGColor(red: 0.98, green: 0.84, blue: 0.42, alpha: 0.9))
            for p in overlay.facePoints {
                let c = pt(p)
                ctx.fillEllipse(in: CGRect(x: c.x - 1.8, y: c.y - 1.8, width: 3.6, height: 3.6))
            }
        }

        return ctx.makeImage()
    }

    private func renderEmptyPlaceholder(_ commandBuffer: MTLCommandBuffer) {
        let w = 480, h = 270
        if outputTexture?.width != w || outputTexture?.height != h {
            outputTexture = makeWritableTarget(width: w, height: h)
        }
        guard let target = outputTexture else { return }
        let bg = CIImage(color: CIColor(red: 0.06, green: 0.07, blue: 0.09, alpha: 1)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        ciContext.render(bg, to: target, commandBuffer: commandBuffer, bounds: CGRect(x: 0, y: 0, width: w, height: h), colorSpace: colorSpace)
    }

    private func captureCGImage(from tex: MTLTexture, maxDimension: Int) -> CGImage? {
        guard let ci = CIImage(mtlTexture: tex, options: [.colorSpace: colorSpace]) else { return nil }
        let w = CGFloat(tex.width), h = CGFloat(tex.height)
        guard w > 0, h > 0 else { return nil }
        let scale = min(1.0, CGFloat(maxDimension) / max(w, h))
        let upright = ci.transformed(by: CGAffineTransform(scaleX: scale, y: -scale).translatedBy(x: 0, y: -h))
        return ciContext.createCGImage(upright, from: CGRect(x: 0, y: 0, width: max(1, (w * scale).rounded()), height: max(1, (h * scale).rounded())))
    }

    private func makeWritableTarget(width: Int, height: Int) -> MTLTexture? {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: max(1, width),
            height: max(1, height),
            mipmapped: false
        )
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]
        desc.storageMode = .private
        return context.device.makeTexture(descriptor: desc)
    }
}
