import Foundation
import KramaCore
import Metal
import simd

/// Unified GPU 2D Signed Distance Field (SDF) shape generator (`Texture` category) supporting
/// Circle, Rectangle, Polygon, Ring (with arc angle), Line (Round/Square cap), and Star with
/// 3D plane tilt/spin (`rx`, `ry`, `rz`), edge softness, outline stroke + stroke color, invert mask,
/// and full RGBA fill, stroke, and background colors.
@MainActor
public final class Shape2DNode: CanvasNode, DefaultValueProviding {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true
    public var outputAlphaMode: OutputAlphaMode { .premultiplied }

    public enum ShapeKind: String, CaseIterable, Sendable {
        case circle = "Circle"
        case rectangle = "Rectangle"
        case polygon = "Polygon"
        case ring = "Ring"
        case line = "Line"
        case star = "Star"

        var index: Int32 {
            switch self {
            case .circle: 0
            case .rectangle: 1
            case .polygon: 2
            case .ring: 3
            case .line: 4
            case .star: 5
            }
        }

        static func parse(_ raw: String) -> ShapeKind? {
            let low = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch low {
            case "circle": return .circle
            case "rectangle", "rect": return .rectangle
            case "polygon", "poly": return .polygon
            case "ring", "arc": return .ring
            case "line", "segment": return .line
            case "star": return .star
            default: return nil
            }
        }
    }

    public enum LineCap: String, CaseIterable, Sendable {
        case round = "Round"
        case square = "Square"

        var index: Int32 { self == .round ? 0 : 1 }

        static func parse(_ raw: String) -> LineCap? {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "round": .round
            case "square": .square
            default: nil
            }
        }
    }

    public static let defaultParams: [String: ParamValue] = [
        // Shared
        "shape": .string("Circle"),
        "pos_x": .float(0.0),
        "pos_y": .float(0.0),
        "rx": .float(0.0),
        "ry": .float(0.0),
        "rz": .float(0.0),
        "softness": .float(0.002),
        "fill_color": .string("#FFFFFF"),
        "bg_color": .string("#00000000"),
        "outline": .bool(false),
        "stroke": .float(0.01),
        "stroke_color": .string("#FFFFFF"),
        "invert": .bool(false),
        // Circle
        "radius": .float(0.35),
        // Rectangle
        "size_w": .float(0.6),
        "size_h": .float(0.4),
        "rect_corners": .float(0.0),
        // Polygon
        "poly_sides": .float(6),
        "poly_radius": .float(0.35),
        "poly_corners": .float(0.0),
        // Ring
        "ring_radius": .float(0.35),
        "ring_thickness": .float(0.05),
        "arc_angle": .float(360.0),
        // Line
        "point_a_x": .float(-0.4),
        "point_a_y": .float(0.0),
        "point_b_x": .float(0.4),
        "point_b_y": .float(0.0),
        "line_thickness": .float(0.02),
        "cap": .string("Round"),
        // Star
        "star_points": .float(5),
        "star_outer_radius": .float(0.4),
        "star_inner_radius": .float(0.18),
    ]

    private let context: RenderContext
    private let width = 1024
    private let height = 1024

    // Shared parameters
    private var shape: ShapeKind = .circle
    private var posX: Double = 0.0
    private var posY: Double = 0.0
    private var rotX: Double = 0.0
    private var rotY: Double = 0.0
    private var rotZ: Double = 0.0
    private var softness: Double = 0.002
    private var fillColorHex: String = "#FFFFFF"
    private var bgColorHex: String = "#00000000"
    private var outline: Bool = false
    private var stroke: Double = 0.01
    private var strokeColorHex: String = "#FFFFFF"
    private var invert: Bool = false

    // Shape-specific parameters
    private var circleRadius: Double = 0.35
    private var rectW: Double = 0.6
    private var rectH: Double = 0.4
    private var rectCorners: Double = 0.0
    private var polySides: Int = 6
    private var polyRadius: Double = 0.35
    private var polyCorners: Double = 0.0
    private var ringRadius: Double = 0.35
    private var ringThickness: Double = 0.05
    private var arcAngle: Double = 360.0
    private var pointAX: Double = -0.4
    private var pointAY: Double = 0.0
    private var pointBX: Double = 0.4
    private var pointBY: Double = 0.0
    private var lineThickness: Double = 0.02
    private var lineCap: LineCap = .round
    private var starPoints: Int = 5
    private var starOuterRadius: Double = 0.4
    private var starInnerRadius: Double = 0.18

    /// GPU-aligned uniforms matching `Shape2DUniforms` in `shape2DMetalSource` (all SIMD4 rows = 16-byte aligned).
    private struct Shape2DUniforms {
        var fillColor: SIMD4<Float>    // r, g, b, a
        var bgColor: SIMD4<Float>      // r, g, b, a
        var strokeColor: SIMD4<Float>  // r, g, b, a
        var positionAndSoft: SIMD4<Float> // posX, posY, softness, 0
        var rotationDeg: SIMD4<Float>  // rx, ry, rz, 0
        var style: SIMD4<Float>        // shapeIndex, outline, stroke, invert
        var geomA: SIMD4<Float>        // circleRadius / rectW / polySides / ringRadius / pointAX / starPoints
        var geomB: SIMD4<Float>        // 0 / rectH / polyRadius / ringThickness / pointAY / starOuterRadius
        var geomC: SIMD4<Float>        // 0 / rectCorners / polyCorners / arcAngle / pointBX / starInnerRadius
        var geomD: SIMD4<Float>        // pointBY, lineThickness, capIndex, 0
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.shape2DMetalSource, options: nil),
              let vf = lib.makeFunction(name: "shape2DVS"),
              let ff = lib.makeFunction(name: "shape2DFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vf
        d.fragmentFunction = ff
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: width, height: height)
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public var paramSpecs: [ParamSpec] {
        var specs: [ParamSpec] = [
            ParamSpec("shape", .choice(ShapeKind.allCases.map(\.rawValue)),
                      "2D SDF primitive: Circle, Rectangle, Polygon, Ring, Line, or Star", group: "Shape"),
            ParamSpec("pos_x", .number(-1.0...1.0), "Center X position (-1 to 1)", group: "Shape", step: 0.005),
            ParamSpec("pos_y", .number(-1.0...1.0), "Center Y position (-1 to 1)", group: "Shape", step: 0.005),
            ParamSpec("rx", .number(-360.0...360.0), "3D X-axis pitch rotation in degrees (-360 to 360)", group: "Shape", step: 0.1, unbounded: true),
            ParamSpec("ry", .number(-360.0...360.0), "3D Y-axis yaw rotation in degrees (-360 to 360)", group: "Shape", step: 0.1, unbounded: true),
            ParamSpec("rz", .number(-360.0...360.0), "2D Z-axis spin rotation in degrees (-360 to 360)", group: "Shape", step: 0.1, unbounded: true),
            ParamSpec("softness", .number(0.0...0.5), "Edge feathering / anti-alias width (0 to 0.5)", group: "Shape", step: 0.001),
            ParamSpec("fill_color", .color, "Shape fill color (RGBA #RRGGBBAA)", group: "Shape"),
            ParamSpec("bg_color", .color, "Background color (RGBA #RRGGBBAA; default transparent)", group: "Shape"),
            ParamSpec("outline", .bool, "Render as outline stroke instead of filled shape", group: "Shape"),
            ParamSpec("stroke", .number(0.0...0.2), "Outline stroke thickness (0 to 0.2)", group: "Shape", step: 0.001),
            ParamSpec("stroke_color", .color, "Outline stroke color (RGBA #RRGGBBAA)", group: "Shape"),
            ParamSpec("invert", .bool, "Flip the SDF mask (useful for cutouts)", group: "Shape"),
        ]
        switch shape {
        case .circle:
            specs += [
                ParamSpec("radius", .number(0.0...1.0), "Circle radius (0 to 1)", group: "Circle", step: 0.005),
            ]
        case .rectangle:
            specs += [
                ParamSpec("size_w", .number(0.0...2.0), "Rectangle width (0 to 2)", group: "Rectangle", step: 0.005),
                ParamSpec("size_h", .number(0.0...2.0), "Rectangle height (0 to 2)", group: "Rectangle", step: 0.005),
                ParamSpec("rect_corners", .number(0.0...0.5), "Corner rounding radius (0 to 0.5)", group: "Rectangle", step: 0.005),
            ]
        case .polygon:
            specs += [
                ParamSpec("poly_sides", .number(3...16), "Number of polygon sides (3 to 16)", group: "Polygon", step: 1),
                ParamSpec("poly_radius", .number(0.0...1.0), "Outer circumradius (0 to 1)", group: "Polygon", step: 0.005),
                ParamSpec("poly_corners", .number(0.0...0.2), "Polygon corner rounding (0 to 0.2)", group: "Polygon", step: 0.002),
            ]
        case .ring:
            specs += [
                ParamSpec("ring_radius", .number(0.0...1.0), "Ring center radius (0 to 1)", group: "Ring", step: 0.005),
                ParamSpec("ring_thickness", .number(0.001...0.5), "Width of the ring band (0.001 to 0.5)", group: "Ring", step: 0.002),
                ParamSpec("arc_angle", .number(0.0...360.0), "Arc sweep angle in degrees (< 360° creates an open arc / progress dial)", group: "Ring", step: 0.5),
            ]
        case .line:
            specs += [
                ParamSpec("point_a_x", .number(-1.0...1.0), "Start point A X (-1 to 1)", group: "Line", step: 0.005),
                ParamSpec("point_a_y", .number(-1.0...1.0), "Start point A Y (-1 to 1)", group: "Line", step: 0.005),
                ParamSpec("point_b_x", .number(-1.0...1.0), "End point B X (-1 to 1)", group: "Line", step: 0.005),
                ParamSpec("point_b_y", .number(-1.0...1.0), "End point B Y (-1 to 1)", group: "Line", step: 0.005),
                ParamSpec("line_thickness", .number(0.001...0.2), "Line segment stroke width (0.001 to 0.2)", group: "Line", step: 0.001),
                ParamSpec("cap", .choice(LineCap.allCases.map(\.rawValue)), "End-cap geometry (Round or Square)", group: "Line"),
            ]
        case .star:
            specs += [
                ParamSpec("star_points", .number(3...16), "Number of star spikes (3 to 16)", group: "Star", step: 1),
                ParamSpec("star_outer_radius", .number(0.0...1.0), "Distance to outer star tips (0 to 1)", group: "Star", step: 0.005),
                ParamSpec("star_inner_radius", .number(0.0...1.0), "Distance to inner valleys controlling sharpness (0 to 1)", group: "Star", step: 0.005),
            ]
        }
        return specs
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "shape": .string(shape.rawValue)
        case "pos_x": .float(posX)
        case "pos_y": .float(posY)
        case "rx": .float(rotX)
        case "ry": .float(rotY)
        case "rz", "rotation": .float(rotZ)
        case "softness": .float(softness)
        case "fill_color": .string(fillColorHex)
        case "bg_color": .string(bgColorHex)
        case "outline": .bool(outline)
        case "stroke": .float(stroke)
        case "stroke_color": .string(strokeColorHex)
        case "invert": .bool(invert)
        case "radius": .float(circleRadius)
        case "size_w": .float(rectW)
        case "size_h": .float(rectH)
        case "rect_corners": .float(rectCorners)
        case "poly_sides": .float(Double(polySides))
        case "poly_radius": .float(polyRadius)
        case "poly_corners": .float(polyCorners)
        case "ring_radius": .float(ringRadius)
        case "ring_thickness": .float(ringThickness)
        case "arc_angle": .float(arcAngle)
        case "point_a_x": .float(pointAX)
        case "point_a_y": .float(pointAY)
        case "point_b_x": .float(pointBX)
        case "point_b_y": .float(pointBY)
        case "line_thickness": .float(lineThickness)
        case "cap": .string(lineCap.rawValue)
        case "star_points": .float(Double(starPoints))
        case "star_outer_radius": .float(starOuterRadius)
        case "star_inner_radius": .float(starInnerRadius)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("shape", .string(let s)):
            if let next = ShapeKind.parse(s) { shape = next }
        case ("pos_x", .float(let v)): posX = min(max(v, -1.0), 1.0)
        case ("pos_y", .float(let v)): posY = min(max(v, -1.0), 1.0)
        case ("rx", .float(let v)): if v.isFinite { rotX = v }
        case ("ry", .float(let v)): if v.isFinite { rotY = v }
        case ("rz", .float(let v)), ("rotation", .float(let v)): if v.isFinite { rotZ = v }
        case ("softness", .float(let v)): softness = min(max(v, 0.0), 0.5)
        case ("fill_color", .string(let s)): if let c = RGBColor(hex: s) { fillColorHex = c.hex }
        case ("bg_color", .string(let s)): if let c = RGBColor(hex: s) { bgColorHex = c.hex }
        case ("outline", .bool(let b)): outline = b
        case ("stroke", .float(let v)): stroke = min(max(v, 0.0), 0.2)
        case ("stroke_color", .string(let s)): if let c = RGBColor(hex: s) { strokeColorHex = c.hex }
        case ("invert", .bool(let b)): invert = b
        case ("radius", .float(let v)): circleRadius = min(max(v, 0.0), 1.0)
        case ("size_w", .float(let v)): rectW = min(max(v, 0.0), 2.0)
        case ("size_h", .float(let v)): rectH = min(max(v, 0.0), 2.0)
        case ("rect_corners", .float(let v)): rectCorners = min(max(v, 0.0), 0.5)
        case ("poly_sides", .float(let v)): polySides = Int(clampingRounded: v, to: 3...16)
        case ("poly_radius", .float(let v)): polyRadius = min(max(v, 0.0), 1.0)
        case ("poly_corners", .float(let v)): polyCorners = min(max(v, 0.0), 0.2)
        case ("ring_radius", .float(let v)): ringRadius = min(max(v, 0.0), 1.0)
        case ("ring_thickness", .float(let v)): ringThickness = min(max(v, 0.001), 0.5)
        case ("arc_angle", .float(let v)): arcAngle = min(max(v, 0.0), 360.0)
        case ("point_a_x", .float(let v)): pointAX = min(max(v, -1.0), 1.0)
        case ("point_a_y", .float(let v)): pointAY = min(max(v, -1.0), 1.0)
        case ("point_b_x", .float(let v)): pointBX = min(max(v, -1.0), 1.0)
        case ("point_b_y", .float(let v)): pointBY = min(max(v, -1.0), 1.0)
        case ("line_thickness", .float(let v)): lineThickness = min(max(v, 0.001), 0.2)
        case ("cap", .string(let s)): if let next = LineCap.parse(s) { lineCap = next }
        case ("star_points", .float(let v)): starPoints = Int(clampingRounded: v, to: 3...16)
        case ("star_outer_radius", .float(let v)): starOuterRadius = min(max(v, 0.0), 1.0)
        case ("star_inner_radius", .float(let v)): starInnerRadius = min(max(v, 0.0), 1.0)
        default: return
        }
        needsRender = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard needsRender, let target = outputTexture, let pso = pipeline else { return }
        needsRender = false

        let fill = RGBColor(hex: fillColorHex) ?? RGBColor(r: 1, g: 1, b: 1, a: 1)
        let bg = RGBColor(hex: bgColorHex) ?? RGBColor(r: 0, g: 0, b: 0, a: 0)
        let stCol = RGBColor(hex: strokeColorHex) ?? RGBColor(r: 1, g: 1, b: 1, a: 1)

        let geomA: Float
        let geomB: Float
        let geomC: Float
        var geomD = SIMD4<Float>(Float(pointBY), Float(lineThickness), Float(lineCap.index), 0)
        switch shape {
        case .circle:
            geomA = Float(circleRadius); geomB = 0; geomC = 0
        case .rectangle:
            geomA = Float(rectW); geomB = Float(rectH); geomC = Float(rectCorners)
        case .polygon:
            geomA = Float(polySides); geomB = Float(polyRadius); geomC = Float(polyCorners)
        case .ring:
            geomA = Float(ringRadius); geomB = Float(ringThickness); geomC = Float(arcAngle)
        case .line:
            geomA = Float(pointAX); geomB = Float(pointAY); geomC = Float(pointBX)
        case .star:
            geomA = Float(starPoints); geomB = Float(starOuterRadius); geomC = Float(starInnerRadius)
            geomD = .zero
        }

        var u = Shape2DUniforms(
            fillColor: SIMD4(Float(fill.r), Float(fill.g), Float(fill.b), Float(fill.a)),
            bgColor: SIMD4(Float(bg.r), Float(bg.g), Float(bg.b), Float(bg.a)),
            strokeColor: SIMD4(Float(stCol.r), Float(stCol.g), Float(stCol.b), Float(stCol.a)),
            positionAndSoft: SIMD4(Float(posX), Float(posY), Float(softness), 0),
            rotationDeg: SIMD4(Float(rotX), Float(rotY), Float(rotZ), 0),
            style: SIMD4(Float(shape.index), outline ? 1.0 : 0.0, Float(stroke), invert ? 1.0 : 0.0),
            geomA: SIMD4(geomA, 0, 0, 0),
            geomB: SIMD4(geomB, 0, 0, 0),
            geomC: SIMD4(geomC, 0, 0, 0),
            geomD: geomD
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.setRenderPipelineState(pso)
        enc.setFragmentBytes(&u, length: MemoryLayout<Shape2DUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        enc.endEncoding()
    }

    private static let shape2DMetalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct Shape2DUniforms {
        float4 fillColor;       // r, g, b, a
        float4 bgColor;         // r, g, b, a
        float4 strokeColor;     // r, g, b, a
        float4 positionAndSoft; // posX, posY, softness, 0
        float4 rotationDeg;     // rx, ry, rz, 0
        float4 style;           // shapeIndex, outline, stroke, invert
        float4 geomA;
        float4 geomB;
        float4 geomC;
        float4 geomD;
    };

    struct ShapeV {
        float4 position [[position]];
        float2 uv;
    };

    vertex ShapeV shape2DVS(uint vid [[vertex_id]]) {
        float2 q = float2(vid & 1, vid >> 1);
        ShapeV o;
        o.position = float4(q.x * 2.0 - 1.0, 1.0 - q.y * 2.0, 0.0, 1.0);
        o.uv = q;
        return o;
    }

    static float sdPolygon(float2 p, float sides, float radius, float cornerR) {
        if (radius <= 0.0001) return 1.0;
        float n = clamp(round(sides), 3.0, 16.0);
        float an = 3.14159265359 / n;
        float maxCorner = radius * cos(an) * 0.95;
        float cr = clamp(cornerR, 0.0, maxCorner);
        float rEff = max(radius - cr, 0.0001);
        float a = atan2(p.x, p.y) - an;
        float sector = floor((a + an) / (2.0 * an));
        float rot = sector * 2.0 * an + an;
        float cs = cos(rot), sn = sin(rot);
        float2 q = float2(p.x * cs - p.y * sn, p.x * sn + p.y * cs);
        float he = rEff * sin(an);
        float apothem = rEff * cos(an);
        float2 e = float2(abs(q.x) - he, q.y - apothem);
        float edgeDist = length(max(e, 0.0)) + min(max(e.x, e.y), 0.0);
        return edgeDist - cr;
    }

    static float sdRingArc(float2 p, float radius, float thickness, float arcDeg) {
        float ht = max(thickness * 0.5, 0.0005);
        if (arcDeg <= 0.01) return 1.0;
        if (arcDeg >= 359.99) {
            return abs(length(p) - radius) - ht;
        }
        float halfA = clamp(arcDeg, 0.0, 360.0) * 0.5 * (3.14159265359 / 180.0);
        float ch = cos(halfA), sh = sin(halfA);
        float2 q = float2(p.x * ch - p.y * sh, p.x * sh + p.y * ch);
        q.x = abs(q.x);
        float2 sc = float2(sin(halfA), cos(halfA));
        float dist = (sc.y * q.x > sc.x * q.y)
            ? length(q - sc * radius)
            : abs(length(q) - radius);
        return dist - ht;
    }

    static float sdLine(float2 p, float2 a, float2 b, float thickness, int capMode) {
        float ht = max(thickness * 0.5, 0.0005);
        float2 ba = b - a;
        if (capMode == 0) {
            float2 pa = p - a;
            float h = clamp(dot(pa, ba) / max(dot(ba, ba), 1e-7), 0.0, 1.0);
            return length(pa - ba * h) - ht;
        } else {
            float len = length(ba);
            if (len < 1e-6) {
                float2 q = abs(p - a) - float2(ht);
                return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
            }
            float2 dir = ba / len;
            float2 perp = float2(-dir.y, dir.x);
            float2 rel = p - (a + b) * 0.5;
            float2 q = float2(abs(dot(rel, dir)) - (len * 0.5 + ht), abs(dot(rel, perp)) - ht);
            return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0);
        }
    }

    static float sdStar(float2 p, float points, float rOut, float rIn) {
        if (rOut <= 0.0001) return 1.0;
        float n = clamp(round(points), 3.0, 16.0);
        float ro = max(rOut, 0.0001);
        float ri = clamp(rIn, 0.0001, ro);
        float an = 3.14159265359 / n;
        float a = atan2(p.x, p.y);
        float sector = floor((a + an) / (2.0 * an));
        float rot = sector * 2.0 * an;
        float cs = cos(rot), sn = sin(rot);
        float2 q = float2(p.x * cs - p.y * sn, p.x * sn + p.y * cs);
        q.x = abs(q.x);
        float2 A = float2(0.0, ro);
        float2 B = float2(ri * sin(an), ri * cos(an));
        float2 AB = B - A;
        float2 AQ = q - A;
        float h = clamp(dot(AQ, AB) / max(dot(AB, AB), 1e-7), 0.0, 1.0);
        float dist = length(AQ - AB * h);
        float side = dot(AQ, float2(-AB.y, AB.x));
        return dist * (side >= 0.0 ? 1.0 : -1.0);
    }

    static float3 rotateInverseXYZ(float3 v, float rxDeg, float ryDeg, float rzDeg) {
        const float deg2rad = 3.14159265359 / 180.0;
        // Inverse of R = Rz * Ry * Rx is Rx(-rx) * Ry(-ry) * Rz(-rz)
        float rz = -rzDeg * deg2rad;
        float cz = cos(rz), sz = sin(rz);
        v = float3(v.x * cz - v.y * sz, v.x * sz + v.y * cz, v.z);

        float ry = -ryDeg * deg2rad;
        float cy = cos(ry), sy = sin(ry);
        v = float3(v.x * cy + v.z * sy, v.y, -v.x * sy + v.z * cy);

        float rx = -rxDeg * deg2rad;
        float cx = cos(rx), sx = sin(rx);
        v = float3(v.x, v.y * cx - v.z * sx, v.y * sx + v.z * cx);
        return v;
    }

    fragment float4 shape2DFS(ShapeV i [[stage_in]], constant Shape2DUniforms& u [[buffer(0)]]) {
        // Centered [-1, 1] space with +Y up
        float2 screenP = float2(i.uv.x * 2.0 - 1.0, 1.0 - i.uv.y * 2.0) - u.positionAndSoft.xy;

        float4 bgPremul = float4(u.bgColor.rgb * u.bgColor.a, u.bgColor.a);

        // Ray-plane intersection onto the 3D-rotated shape plane (1:1 identical to 2D when rx = ry = 0)
        float camZ = 2.6;
        float3 rayO = rotateInverseXYZ(float3(0.0, 0.0, camZ), u.rotationDeg.x, u.rotationDeg.y, u.rotationDeg.z);
        float3 rayD = rotateInverseXYZ(normalize(float3(screenP.x, screenP.y, -camZ)), u.rotationDeg.x, u.rotationDeg.y, u.rotationDeg.z);

        bool validHit = abs(rayD.z) > 1e-5;
        float tHit = validHit ? (-rayO.z / rayD.z) : -1.0;
        bool onPlane = validHit && tHit > 0.0;
        float2 p = onPlane ? (rayO.xy + rayD.xy * tHit) : float2(100.0, 100.0);

        int kind = int(round(u.style.x));
        float d = 10.0;
        if (onPlane) {
            if (kind == 0) {
                d = length(p) - u.geomA.x;
            } else if (kind == 1) {
                float2 b = float2(u.geomA.x, u.geomB.x) * 0.5;
                float r = clamp(u.geomC.x, 0.0, min(b.x, b.y));
                float2 q = abs(p) - (b - r);
                d = length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
            } else if (kind == 2) {
                d = sdPolygon(p, u.geomA.x, u.geomB.x, u.geomC.x);
            } else if (kind == 3) {
                d = sdRingArc(p, u.geomA.x, u.geomB.x, u.geomC.x);
            } else if (kind == 4) {
                float2 a = float2(u.geomA.x, u.geomB.x);
                float2 b = float2(u.geomC.x, u.geomD.x);
                d = sdLine(p, a, b, u.geomD.y, int(round(u.geomD.z)));
            } else {
                d = sdStar(p, u.geomA.x, u.geomB.x, u.geomC.x);
            }
        }

        bool isOutline = u.style.y > 0.5;
        if (isOutline) {
            d = abs(d) - max(u.style.z * 0.5, 0.0005);
        }

        float feather = max(u.positionAndSoft.z, 0.0005);
        float mask = 1.0 - smoothstep(-feather, feather, d);
        if (u.style.w > 0.5) {
            mask = 1.0 - mask;
        }

        float4 fg = isOutline ? u.strokeColor : u.fillColor;
        float fgAlpha = fg.a * mask;
        float4 fgPremul = float4(fg.rgb * fgAlpha, fgAlpha);
        // Porter-Duff source-over so translucent RGBA fill/stroke blends cleanly over RGBA background
        return fgPremul + bgPremul * (1.0 - fgAlpha);
    }
    """
}
