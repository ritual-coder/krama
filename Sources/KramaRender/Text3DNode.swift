import Foundation
import KramaCore
import Metal
import Satin
import SatinCore
import simd

/// Spatial **Text 3D** node powered by Satin's `ExtrudedTextGeometry` (CoreText + `SatinCore` triangulator).
/// Outputs standard Krama `ModelSceneData` so 3D text renders in both Krama Fast & Satin PBR 3D Stage
/// and wires directly via `.geo` into `Clone`, `Array 3D`, `Pass 3D`, `Draft` (SVG/PDF/G-code), `Stage`, and `Render 3D`.
@MainActor
public final class Text3DNode: Model3DNode {
    public static let availableFonts: [String] = [
        "Helvetica Neue Bold",
        "Helvetica Neue",
        "Menlo Bold",
        "Futura Bold",
        "Avenir Next Heavy",
        "Georgia Bold",
    ]

    public static let defaultParams: [String: ParamValue] = [
        "text": .string("KRAMA"),
        "font": .string("Helvetica Neue Bold"),
        "font_size": .float(1.0),
        "depth": .float(0.28),
        "bevel": .float(0.18),
        "kern": .float(0.0),
        "pos_x": .float(0.0),
        "pos_y": .float(0.0),
        "pos_z": .float(0.0),
        "rot_x": .float(0.0),
        "rot_y": .float(0.0),
        "rot_z": .float(0.0),
        "scale_x": .float(1.0),
        "scale_y": .float(1.0),
        "scale_z": .float(1.0),
        "base_color": .string("#E8ECF2FF"),
        "metallic": .float(0.45),
        "roughness": .float(0.25),
        "visible": .bool(true),
    ]

    private var textValue: String = "KRAMA"
    private var fontName: String = "Helvetica Neue Bold"
    private var fontSize: Double = 1.0
    private var depthValue: Double = 0.28
    private var bevelValue: Double = 0.18
    private var kernValue: Double = 0.0
    private let satinContext: Satin.Context

    public init(id: NodeID, context: RenderContext) throws {
        let sc = Satin.Context(device: context.device, sampleCount: 1, colorPixelFormat: RenderContext.pixelFormat, depthPixelFormat: .depth32Float)
        self.satinContext = sc
        let initial = Self.buildExtrudedTextScene(context: sc, text: "KRAMA", font: "Helvetica Neue Bold", fontSize: 1.0, depth: 0.28, bevel: 0.18, kern: 0.0)
        try super.init(id: id, scene: initial, context: context)
        self.doubleSided = false
        self.metallic = 0.45
        self.roughness = 0.25
        self.baseColorHex = "#E8ECF2FF"
    }

    public override var paramSpecs: [ParamSpec] {
        let textSpecs: [ParamSpec] = [
            ParamSpec("text", .text, "3D extruded text string", group: "Text 3D"),
            ParamSpec("font", .choice(Self.availableFonts), "System typeface", group: "Text 3D"),
            ParamSpec("font_size", .number(0.1...5.0), "Character height scale", group: "Text 3D", step: 0.05),
            ParamSpec("depth", .number(0.01...3.0), "3D extrusion thickness", group: "Text 3D", step: 0.01),
            ParamSpec("bevel", .number(0.0...1.0), "Chamfered edge reflection bevel (0 = flat, higher catches wider studio chrome reflections)", group: "Text 3D", step: 0.02),
            ParamSpec("kern", .number(-0.5...1.0), "Letter tracking / kerning", group: "Text 3D", step: 0.01),
        ]
        let owned = Set(textSpecs.map(\.name))
        return textSpecs + super.paramSpecs.filter { !owned.contains($0.name) }
    }

    public override func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name] ?? super.defaultValue(name)
    }

    public override func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "text": .string(textValue)
        case "font": .string(fontName)
        case "font_size": .float(fontSize)
        case "depth": .float(depthValue)
        case "bevel": .float(bevelValue)
        case "kern": .float(kernValue)
        default: super.paramValue(name)
        }
    }

    public override func setParam(_ name: String, _ value: ParamValue) {
        var rebuild = false
        switch (name, value) {
        case ("text", .string(let s)):
            textValue = String(s.prefix(512))
            rebuild = true
        case ("font", .string(let s)):
            fontName = s
            rebuild = true
        case ("font_size", .float(let v)):
            fontSize = min(max(v, 0.1), 5.0)
            rebuild = true
        case ("depth", .float(let v)):
            depthValue = min(max(v, 0.01), 3.0)
            rebuild = true
        case ("bevel", .float(let v)):
            bevelValue = min(max(v, 0.0), 1.0)
            rebuild = true
        case ("kern", .float(let v)):
            kernValue = min(max(v, -0.5), 1.0)
            rebuild = true
        default:
            super.setParam(name, value)
            return
        }
        if rebuild {
            let nextScene = Self.buildExtrudedTextScene(
                context: satinContext,
                text: textValue.isEmpty ? " " : textValue,
                font: fontName,
                fontSize: Float(fontSize),
                depth: Float(depthValue),
                bevel: Float(bevelValue),
                kern: Float(kernValue)
            )
            replaceScene(nextScene)
        }
    }

    public static func buildExtrudedTextScene(
        context: Satin.Context,
        text: String,
        font: String,
        fontSize: Float,
        depth: Float,
        bevel: Float = 0.18,
        kern: Float
    ) -> ModelSceneData {
        // Empty or blank text produces an empty 3D scene rather than a grey fallback square.
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ModelSceneData(
                vertices: [],
                indices: [],
                submeshes: [],
                materials: [ModelMaterial(name: "Text3D")],
                minBounds: SIMD3(-0.5, -0.5, -0.5),
                maxBounds: SIMD3(0.5, 0.5, 0.5),
                formatLabel: "TEXT3D"
            )
        }
        let geo = ExtrudedTextGeometry(
            context: context,
            text: text,
            fontName: font,
            fontSize: fontSize,
            distance: depth,
            kern: kern
        )
        let gd = geo.geometryData
        let vCount = Int(gd.vertexCount)
        let tCount = Int(gd.indexCount)

        if vCount > 0, tCount > 0, let vPtr = gd.vertexData, let iPtr = gd.indexData {
            var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
            var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
            var rawPositions = [SIMD3<Float>]()
            rawPositions.reserveCapacity(vCount)
            for i in 0..<vCount {
                let sv = vPtr[i]
                let p = SIMD3<Float>(sv.position.x, sv.position.y, sv.position.z)
                rawPositions.append(p)
                minB = simd_min(minB, p)
                maxB = simd_max(maxB, p)
            }
            let center = (minB + maxB) * 0.5
            let span = max(maxB.x - minB.x, max(maxB.y - minB.y, 1e-4))
            for i in 0..<vCount { rawPositions[i] -= center }

            // 1. Compute exact per-triangle geometric normals & accumulate outward XY contour normals
            struct XYKey: Hashable { let x: Int32; let y: Int32 }
            @inline(__always)
            func xyKey(_ p: SIMD3<Float>) -> XYKey {
                XYKey(x: Int32((p.x * 2000.0).rounded()), y: Int32((p.y * 2000.0).rounded()))
            }

            var faceNormals = [SIMD3<Float>](repeating: SIMD3(0, 0, 1), count: tCount)
            var vertSideNormals = [[SIMD3<Float>]](repeating: [], count: vCount)
            var contourXYNormals: [XYKey: SIMD2<Float>] = [:]
            contourXYNormals.reserveCapacity(vCount / 2)

            for ti in 0..<tCount {
                let tri = iPtr[ti]
                let i0 = Int(tri.i0), i1 = Int(tri.i1), i2 = Int(tri.i2)
                guard i0 < vCount, i1 < vCount, i2 < vCount else { continue }
                let p0 = rawPositions[i0], p1 = rawPositions[i1], p2 = rawPositions[i2]
                let crossN = simd_cross(p1 - p0, p2 - p0)
                let len2 = simd_length_squared(crossN)
                let fn = len2 > 1e-12 ? (crossN / sqrt(len2)) : SIMD3<Float>(0, 0, 1)
                faceNormals[ti] = fn

                if abs(fn.z) < 0.65 {
                    vertSideNormals[i0].append(fn)
                    vertSideNormals[i1].append(fn)
                    vertSideNormals[i2].append(fn)
                    let xy = SIMD2<Float>(fn.x, fn.y)
                    for vi in [i0, i1, i2] {
                        let k = xyKey(rawPositions[vi])
                        contourXYNormals[k, default: .zero] += xy
                    }
                }
            }

            // 2. Emit clean crease-split vertices (sharp 90° corners split cleanly; smooth curves stay silky;
            //    optional edge bevel tilts front/back perimeter normals toward the contour for studio chrome gleam)
            let bevelAmt = max(0.0, min(1.0, bevel)) * 0.42
            let creaseCos: Float = 0.72 // ~44° crease angle
            var vertices: [ModelVertex] = []
            var indices: [UInt32] = []
            vertices.reserveCapacity(tCount * 3)
            indices.reserveCapacity(tCount * 3)

            for ti in 0..<tCount {
                let tri = iPtr[ti]
                let ids = (Int(tri.i0), Int(tri.i1), Int(tri.i2))
                guard ids.0 < vCount, ids.1 < vCount, ids.2 < vCount else { continue }
                let fn = faceNormals[ti]
                let isFrontCap = fn.z > 0.65
                let isBackCap = fn.z < -0.65

                for vi in [ids.0, ids.1, ids.2] {
                    let p = rawPositions[vi]
                    var norm: SIMD3<Float>
                    if isFrontCap || isBackCap {
                        let capZ: Float = isFrontCap ? 1.0 : -1.0
                        if bevelAmt > 0.001, let rawXY = contourXYNormals[xyKey(p)] {
                            let xyLen2 = simd_length_squared(rawXY)
                            if xyLen2 > 1e-8 {
                                let cn = rawXY / sqrt(xyLen2)
                                norm = simd_normalize(SIMD3<Float>(cn.x * bevelAmt, cn.y * bevelAmt, capZ))
                            } else {
                                norm = SIMD3<Float>(0, 0, capZ)
                            }
                        } else {
                            norm = SIMD3<Float>(0, 0, capZ)
                        }
                    } else {
                        var sum = fn
                        for other in vertSideNormals[vi] where simd_dot(other, fn) >= creaseCos {
                            sum += other
                        }
                        let len2 = simd_length_squared(sum)
                        norm = len2 > 1e-10 ? (sum / sqrt(len2)) : fn
                    }
                    let uv = SIMD2<Float>((p.x / span) + 0.5, (p.y / span) + 0.5)
                    indices.append(UInt32(vertices.count))
                    vertices.append(ModelVertex(position: p, normal: norm, uv: uv))
                }
            }
            let half = (maxB - minB) * 0.5
            return ModelSceneData(
                vertices: vertices,
                indices: indices,
                submeshes: [ModelSubmesh(indexOffset: 0, indexCount: indices.count, materialIndex: 0)],
                materials: [ModelMaterial(name: "Text3D")],
                minBounds: -half,
                maxBounds: half,
                formatLabel: "TEXT3D"
            )
        }

        // Fallback minimal quad if text is blank/unrenderable
        let hw: Float = 0.2, hh: Float = 0.2
        let fallbackVerts: [ModelVertex] = [
            ModelVertex(position: SIMD3(-hw, -hh, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(0, 0)),
            ModelVertex(position: SIMD3( hw, -hh, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(1, 0)),
            ModelVertex(position: SIMD3( hw,  hh, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(1, 1)),
            ModelVertex(position: SIMD3(-hw,  hh, 0), normal: SIMD3(0, 0, 1), uv: SIMD2(0, 1)),
        ]
        let fallbackIdx: [UInt32] = [0, 1, 2, 0, 2, 3]
        return ModelSceneData(
            vertices: fallbackVerts,
            indices: fallbackIdx,
            submeshes: [ModelSubmesh(indexOffset: 0, indexCount: fallbackIdx.count, materialIndex: 0)],
            materials: [ModelMaterial(name: "Text3D")],
            minBounds: SIMD3(-hw, -hh, -0.01),
            maxBounds: SIMD3(hw, hh, 0.01),
            formatLabel: "TEXT3D"
        )
    }
}
