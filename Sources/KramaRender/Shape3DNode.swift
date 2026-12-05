import Foundation
import KramaCore
import Metal
import QuartzCore
import SatinCore
import simd

/// Procedural 3D mesh generator for `Shape3DNode` (`Box`, `Rounded Box`, `Sphere`, `Plane`,
/// `Cylinder`, `Tube`, `Arc`, `Cone`, `Torus`, `Capsule`, `Squircle`, `Polyhedron`,
/// `Parametric`, `Supershape`) with Smooth/Flat normals and Flip Normals support.
public enum ProceduralMeshBuilder {
    public enum ShapeKind: String, CaseIterable, Sendable {
        case box = "Box"
        case roundedBox = "Rounded Box"
        case sphere = "Sphere"
        case plane = "Plane"
        case cylinder = "Cylinder"
        case tube = "Tube"
        case arc = "Arc"
        case cone = "Cone"
        case torus = "Torus"
        case capsule = "Capsule"
        case squircle = "Squircle"
        case polyhedron = "Polyhedron"
        case parametric = "Parametric"
        case supershape = "Supershape"
    }

    public enum ParametricSurfaceKind: String, CaseIterable, Sendable {
        case kleinBottle = "Klein Bottle"
        case mobiusStrip = "Möbius Strip"
        case seashell = "Seashell"
        case trefoilKnot = "Trefoil Knot"
        case diniSurface = "Dini Surface"
        case enneper = "Enneper"
        case hyperboloid = "Hyperboloid"
        case waveSheet = "Wave Sheet"
    }

    public enum SupershapePreset: String, CaseIterable, Sendable {
        case starburst = "Starburst"
        case seaUrchin = "Sea Urchin"
        case crystal = "Crystal"
        case nautilus = "Nautilus"
        case organicBlob = "Organic Blob"
        case custom = "Custom"
    }

    public enum NormalsMode: String, CaseIterable, Sendable {
        case smooth = "Smooth"
        case flat = "Flat"
    }

    public enum SphereType: String, CaseIterable, Sendable {
        case uv = "UV"
        case icosphere = "Icosphere"
    }

    public enum PlaneOrientation: String, CaseIterable, Sendable {
        case xy = "XY"
        case xz = "XZ"
        case yz = "YZ"
    }

    public enum PolyhedronSolid: String, CaseIterable, Sendable {
        case tetrahedron = "Tetrahedron"
        case octahedron = "Octahedron"
        case dodecahedron = "Dodecahedron"
        case icosahedron = "Icosahedron"
    }

    public struct Spec: Equatable, Sendable {
        public var shape: ShapeKind = .box
        public var normals: NormalsMode = .smooth
        public var flipNormals: Bool = false

        // Box
        public var boxW: Double = 1.0
        public var boxH: Double = 1.0
        public var boxD: Double = 1.0
        public var boxSegX: Int = 1
        public var boxSegY: Int = 1
        public var boxSegZ: Int = 1

        // Sphere
        public var sphereType: SphereType = .icosphere
        public var sphereRadius: Double = 0.5
        public var sphereDetail: Int = 3

        // Plane
        public var planeW: Double = 2.0
        public var planeH: Double = 2.0
        public var planeSegX: Int = 1
        public var planeSegY: Int = 1
        public var planeOrientation: PlaneOrientation = .xz

        // Cylinder
        public var cylRadiusTop: Double = 0.5
        public var cylRadiusBottom: Double = 0.5
        public var cylHeight: Double = 1.0
        public var cylRadialSegments: Int = 32
        public var cylHeightSegments: Int = 1
        public var cylCapped: Bool = true

        // Cone
        public var coneRadius: Double = 0.5
        public var coneHeight: Double = 1.0
        public var coneRadialSegments: Int = 32
        public var coneCapped: Bool = true

        // Torus
        public var torusMajorRadius: Double = 0.5
        public var torusTubeRadius: Double = 0.15
        public var torusRadialSegments: Int = 24
        public var torusTubularSegments: Int = 48

        // Capsule
        public var capsuleRadius: Double = 0.25
        public var capsuleLength: Double = 0.5
        public var capsuleSegments: Int = 24

        // Polyhedron
        public var polySolid: PolyhedronSolid = .icosahedron
        public var polyRadius: Double = 0.5
        public var polySubdivisions: Int = 0

        // Rounded Box (SatinCore)
        public var rboxW: Double = 1.0
        public var rboxH: Double = 1.0
        public var rboxD: Double = 1.0
        public var rboxRadius: Double = 0.16
        public var rboxResolution: Int = 4

        // Tube (SatinCore)
        public var satinTubeRadius: Double = 0.5
        public var satinTubeHeight: Double = 1.0
        public var satinTubeStartAngle: Double = 0.0
        public var satinTubeEndAngle: Double = 360.0
        public var satinTubeAngularRes: Int = 48
        public var satinTubeVerticalRes: Int = 8

        // Arc (SatinCore)
        public var arcInnerRadius: Double = 0.25
        public var arcOuterRadius: Double = 0.65
        public var arcStartAngle: Double = 0.0
        public var arcEndAngle: Double = 270.0
        public var arcAngularRes: Int = 48
        public var arcRadialRes: Int = 4

        // Squircle (SatinCore)
        public var squircleSize: Double = 1.2
        public var squirclePower: Double = 4.0
        public var squircleAngularRes: Int = 64
        public var squircleRadialRes: Int = 12

        // Parametric Surface
        public var parametricSurface: ParametricSurfaceKind = .kleinBottle
        public var paramScale: Double = 0.5
        public var paramUSegments: Int = 64
        public var paramVSegments: Int = 48
        public var paramTwist: Double = 1.0
        public var paramA: Double = 1.0
        public var paramB: Double = 0.35

        // Supershape (3D Gielis Superformula)
        public var superPreset: SupershapePreset = .starburst
        public var superRadius: Double = 0.65
        public var superSegments: Int = 64
        public var superM1: Double = 7.0
        public var superN1: Double = 0.2
        public var superN2: Double = 1.7
        public var superN3: Double = 1.7
        public var superM2: Double = 7.0
        public var superN4: Double = 0.2
        public var superN5: Double = 1.7
        public var superN6: Double = 1.7

        public init() {}
    }

    public static func build(_ spec: Spec) -> ModelSceneData {
        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []
        var quadEdges: [UInt32] = []
        let label: String

        switch spec.shape {
        case .box:
            buildBox(
                w: Float(max(spec.boxW, 0.001)),
                h: Float(max(spec.boxH, 0.001)),
                d: Float(max(spec.boxD, 0.001)),
                sx: min(max(spec.boxSegX, 1), 128),
                sy: min(max(spec.boxSegY, 1), 128),
                sz: min(max(spec.boxSegZ, 1), 128),
                vertices: &vertices,
                indices: &indices,
                quadEdges: &quadEdges
            )
            label = "Box"
        case .sphere:
            let r = Float(max(spec.sphereRadius, 0.001))
            switch spec.sphereType {
            case .icosphere:
                // Cap geodesic passes at 6 (81,920 tris) so extreme detail values stay responsive.
                let passes = min(max(spec.sphereDetail, 0), 6)
                buildPolyhedron(solid: .icosahedron, radius: r, subdivisions: passes, vertices: &vertices, indices: &indices, quadEdges: &quadEdges)
                label = "Icosphere"
            case .uv:
                let detail = min(max(spec.sphereDetail, 1), 64)
                buildUVSphere(radius: r, slices: max(3, detail), stacks: max(2, (detail + 1) / 2), vertices: &vertices, indices: &indices, quadEdges: &quadEdges)
                label = "UV Sphere"
            }
        case .plane:
            buildPlane(
                w: Float(max(spec.planeW, 0.001)),
                h: Float(max(spec.planeH, 0.001)),
                sx: min(max(spec.planeSegX, 1), 512),
                sy: min(max(spec.planeSegY, 1), 512),
                orientation: spec.planeOrientation,
                vertices: &vertices,
                indices: &indices,
                quadEdges: &quadEdges
            )
            label = "Plane (\(spec.planeOrientation.rawValue))"
        case .cylinder:
            buildCylinder(
                radiusTop: Float(max(spec.cylRadiusTop, 0.0)),
                radiusBottom: Float(max(spec.cylRadiusBottom, 0.0)),
                height: Float(max(spec.cylHeight, 0.001)),
                radialSegments: min(max(spec.cylRadialSegments, 3), 128),
                heightSegments: min(max(spec.cylHeightSegments, 1), 64),
                capped: spec.cylCapped,
                vertices: &vertices,
                indices: &indices,
                quadEdges: &quadEdges
            )
            label = "Cylinder"
        case .cone:
            buildCylinder(
                radiusTop: 0.0,
                radiusBottom: Float(max(spec.coneRadius, 0.001)),
                height: Float(max(spec.coneHeight, 0.001)),
                radialSegments: min(max(spec.coneRadialSegments, 3), 128),
                heightSegments: 1,
                capped: spec.coneCapped,
                vertices: &vertices,
                indices: &indices,
                quadEdges: &quadEdges
            )
            label = "Cone"
        case .torus:
            buildTorus(
                majorRadius: Float(max(spec.torusMajorRadius, 0.001)),
                tubeRadius: Float(max(spec.torusTubeRadius, 0.001)),
                radialSegments: min(max(spec.torusRadialSegments, 3), 128),
                tubularSegments: min(max(spec.torusTubularSegments, 3), 256),
                vertices: &vertices,
                indices: &indices,
                quadEdges: &quadEdges
            )
            label = "Torus"
        case .capsule:
            buildCapsule(
                radius: Float(max(spec.capsuleRadius, 0.001)),
                length: Float(max(spec.capsuleLength, 0.0)),
                segments: min(max(spec.capsuleSegments, 4), 64),
                vertices: &vertices,
                indices: &indices,
                quadEdges: &quadEdges
            )
            label = "Capsule"
        case .polyhedron:
            buildPolyhedron(
                solid: spec.polySolid,
                radius: Float(max(spec.polyRadius, 0.001)),
                subdivisions: min(max(spec.polySubdivisions, 0), 5),
                vertices: &vertices,
                indices: &indices,
                quadEdges: &quadEdges
            )
            label = spec.polySolid.rawValue
        case .roundedBox:
            let w = Float(max(spec.rboxW, 0.01))
            let h = Float(max(spec.rboxH, 0.01))
            let d = Float(max(spec.rboxD, 0.01))
            let maxR = min(w, min(h, d)) * 0.49
            let r = min(max(Float(spec.rboxRadius), 0.001), maxR)
            let res = Int32(min(max(spec.rboxResolution, 1), 16))
            appendSatinGeometryData(
                generateRoundedBoxGeometryData(w, h, d, r, res),
                vertices: &vertices,
                indices: &indices
            )
            label = "Rounded Box"
        case .tube:
            let r = Float(max(spec.satinTubeRadius, 0.005))
            let h = Float(max(spec.satinTubeHeight, 0.005))
            let a0 = Float(spec.satinTubeStartAngle * .pi / 180.0)
            let a1 = Float(spec.satinTubeEndAngle * .pi / 180.0)
            let aRes = Int32(min(max(spec.satinTubeAngularRes, 3), 256))
            let vRes = Int32(min(max(spec.satinTubeVerticalRes, 1), 128))
            appendSatinGeometryData(
                generateTubeGeometryData(r, h, a0, a1, aRes, vRes),
                vertices: &vertices,
                indices: &indices
            )
            label = "Tube"
        case .arc:
            let rIn = Float(max(spec.arcInnerRadius, 0.0))
            let rOut = max(Float(spec.arcOuterRadius), rIn + 0.005)
            let a0 = Float(spec.arcStartAngle * .pi / 180.0)
            let a1 = Float(spec.arcEndAngle * .pi / 180.0)
            let aRes = Int32(min(max(spec.arcAngularRes, 3), 256))
            let rRes = Int32(min(max(spec.arcRadialRes, 1), 64))
            appendSatinGeometryData(
                generateArcGeometryData(rIn, rOut, a0, a1, aRes, rRes),
                vertices: &vertices,
                indices: &indices
            )
            label = "Arc"
        case .squircle:
            let size = Float(max(spec.squircleSize, 0.01))
            let pwr = Float(min(max(spec.squirclePower, 0.5), 24.0))
            let aRes = Int32(min(max(spec.squircleAngularRes, 8), 256))
            let rRes = Int32(min(max(spec.squircleRadialRes, 1), 64))
            appendSatinGeometryData(
                generateSquircleGeometryData(size, pwr, aRes, rRes),
                vertices: &vertices,
                indices: &indices
            )
            label = "Squircle"
        case .parametric:
            buildParametricSurface(
                kind: spec.parametricSurface,
                scale: Float(max(spec.paramScale, 0.01)),
                uSegs: min(max(spec.paramUSegments, 8), 160),
                vSegs: min(max(spec.paramVSegments, 8), 160),
                twist: Float(spec.paramTwist),
                paramA: Float(spec.paramA),
                paramB: Float(spec.paramB),
                vertices: &vertices,
                indices: &indices,
                quadEdges: &quadEdges
            )
            label = spec.parametricSurface.rawValue
        case .supershape:
            buildSupershape(
                radius: Float(max(spec.superRadius, 0.01)),
                segments: min(max(spec.superSegments, 12), 144),
                m1: Float(spec.superM1), n1: Float(max(spec.superN1, 0.05)),
                n2: Float(max(spec.superN2, 0.05)), n3: Float(max(spec.superN3, 0.05)),
                m2: Float(spec.superM2), n4: Float(max(spec.superN4, 0.05)),
                n5: Float(max(spec.superN5, 0.05)), n6: Float(max(spec.superN6, 0.05)),
                vertices: &vertices,
                indices: &indices,
                quadEdges: &quadEdges
            )
            label = "Supershape"
        }

        finalizeGeometry(
            vertices: &vertices,
            indices: &indices,
            quadEdges: &quadEdges,
            flat: spec.normals == .flat,
            flipNormals: spec.flipNormals
        )

        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for v in vertices {
            let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z)
            minB = simd_min(minB, p)
            maxB = simd_max(maxB, p)
        }
        if vertices.isEmpty {
            minB = SIMD3(-0.5, -0.5, -0.5)
            maxB = SIMD3(0.5, 0.5, 0.5)
        }

        return ModelSceneData(
            vertices: vertices,
            indices: indices,
            quadEdgeIndices: quadEdges,
            submeshes: [ModelSubmesh(indexOffset: 0, indexCount: indices.count, materialIndex: 0)],
            materials: [ModelMaterial(name: label)],
            minBounds: minB,
            maxBounds: maxB,
            formatLabel: label
        )
    }

    // MARK: - Finalize Normals & Winding

    private static func finalizeGeometry(
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32],
        flat: Bool,
        flipNormals: Bool
    ) {
        if flipNormals {
            var i = 0
            while i + 2 < indices.count {
                indices.swapAt(i + 1, i + 2)
                i += 3
            }
            for idx in vertices.indices {
                vertices[idx].normal.x = -vertices[idx].normal.x
                vertices[idx].normal.y = -vertices[idx].normal.y
                vertices[idx].normal.z = -vertices[idx].normal.z
            }
        }

        if flat {
            var flatVerts: [ModelVertex] = []
            var flatIndices: [UInt32] = []
            var origToFlat: [UInt32?] = Array(repeating: nil, count: vertices.count)
            flatVerts.reserveCapacity(indices.count)
            flatIndices.reserveCapacity(indices.count)
            var i = 0
            while i + 2 < indices.count {
                let idx0 = Int(indices[i])
                let idx1 = Int(indices[i + 1])
                let idx2 = Int(indices[i + 2])
                let v0 = vertices[idx0]
                let v1 = vertices[idx1]
                let v2 = vertices[idx2]
                let p0 = SIMD3<Float>(v0.position.x, v0.position.y, v0.position.z)
                let p1 = SIMD3<Float>(v1.position.x, v1.position.y, v1.position.z)
                let p2 = SIMD3<Float>(v2.position.x, v2.position.y, v2.position.z)
                let crossN = simd_cross(p1 - p0, p2 - p0)
                let len = simd_length(crossN)
                let n = len > 1e-7 ? (crossN / len) : SIMD3<Float>(v0.normal.x, v0.normal.y, v0.normal.z)
                let base = UInt32(flatVerts.count)
                if origToFlat[idx0] == nil { origToFlat[idx0] = base }
                if origToFlat[idx1] == nil { origToFlat[idx1] = base + 1 }
                if origToFlat[idx2] == nil { origToFlat[idx2] = base + 2 }
                flatVerts.append(ModelVertex(position: p0, normal: n, uv: v0.uv))
                flatVerts.append(ModelVertex(position: p1, normal: n, uv: v1.uv))
                flatVerts.append(ModelVertex(position: p2, normal: n, uv: v2.uv))
                flatIndices.append(base)
                flatIndices.append(base + 1)
                flatIndices.append(base + 2)
                i += 3
            }
            if !quadEdges.isEmpty {
                var remapped: [UInt32] = []
                remapped.reserveCapacity(quadEdges.count)
                var e = 0
                while e + 1 < quadEdges.count {
                    if let a = origToFlat[Int(quadEdges[e])], let b = origToFlat[Int(quadEdges[e + 1])] {
                        remapped.append(a)
                        remapped.append(b)
                    }
                    e += 2
                }
                quadEdges = remapped
            }
            vertices = flatVerts
            indices = flatIndices
        }
    }

    private static func appendGridQuadEdges(base: UInt32, uSegs: Int, vSegs: Int, into quadEdges: inout [UInt32]) {
        let stride = UInt32(uSegs + 1)
        for iv in 0...vSegs {
            for iu in 0..<uSegs {
                let a = base + UInt32(iv) * stride + UInt32(iu)
                quadEdges.append(a)
                quadEdges.append(a + 1)
            }
        }
        for iv in 0..<vSegs {
            for iu in 0...uSegs {
                let a = base + UInt32(iv) * stride + UInt32(iu)
                quadEdges.append(a)
                quadEdges.append(a + stride)
            }
        }
    }

    // MARK: - Box

    private static func buildBox(
        w: Float, h: Float, d: Float,
        sx: Int, sy: Int, sz: Int,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        let hw = w * 0.5, hh = h * 0.5, hd = d * 0.5

        func addFace(
            origin: SIMD3<Float>,
            uAxis: SIMD3<Float>,
            vAxis: SIMD3<Float>,
            normal: SIMD3<Float>,
            uSegs: Int,
            vSegs: Int
        ) {
            let base = UInt32(vertices.count)
            for iv in 0...vSegs {
                let fv = Float(iv) / Float(vSegs)
                for iu in 0...uSegs {
                    let fu = Float(iu) / Float(uSegs)
                    let pos = origin + uAxis * fu + vAxis * fv
                    vertices.append(ModelVertex(position: pos, normal: normal, uv: SIMD2(fu, 1.0 - fv)))
                }
            }
            let stride = UInt32(uSegs + 1)
            for iv in 0..<vSegs {
                for iu in 0..<uSegs {
                    let i00 = base + UInt32(iv) * stride + UInt32(iu)
                    let i10 = i00 + 1
                    let i01 = i00 + stride
                    let i11 = i01 + 1
                    indices.append(contentsOf: [i00, i10, i11, i00, i11, i01])
                }
            }
            appendGridQuadEdges(base: base, uSegs: uSegs, vSegs: vSegs, into: &quadEdges)
        }

        // +Z (front)
        addFace(origin: SIMD3(-hw, -hh, hd), uAxis: SIMD3(w, 0, 0), vAxis: SIMD3(0, h, 0), normal: SIMD3(0, 0, 1), uSegs: sx, vSegs: sy)
        // -Z (back)
        addFace(origin: SIMD3(hw, -hh, -hd), uAxis: SIMD3(-w, 0, 0), vAxis: SIMD3(0, h, 0), normal: SIMD3(0, 0, -1), uSegs: sx, vSegs: sy)
        // +X (right)
        addFace(origin: SIMD3(hw, -hh, hd), uAxis: SIMD3(0, 0, -d), vAxis: SIMD3(0, h, 0), normal: SIMD3(1, 0, 0), uSegs: sz, vSegs: sy)
        // -X (left)
        addFace(origin: SIMD3(-hw, -hh, -hd), uAxis: SIMD3(0, 0, d), vAxis: SIMD3(0, h, 0), normal: SIMD3(-1, 0, 0), uSegs: sz, vSegs: sy)
        // +Y (top)
        addFace(origin: SIMD3(-hw, hh, hd), uAxis: SIMD3(w, 0, 0), vAxis: SIMD3(0, 0, -d), normal: SIMD3(0, 1, 0), uSegs: sx, vSegs: sz)
        // -Y (bottom)
        addFace(origin: SIMD3(-hw, -hh, -hd), uAxis: SIMD3(w, 0, 0), vAxis: SIMD3(0, 0, d), normal: SIMD3(0, -1, 0), uSegs: sx, vSegs: sz)
    }

    // MARK: - Plane

    private static func buildPlane(
        w: Float, h: Float,
        sx: Int, sy: Int,
        orientation: PlaneOrientation,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        let hw = w * 0.5, hh = h * 0.5
        let origin: SIMD3<Float>
        let uAxis: SIMD3<Float>
        let vAxis: SIMD3<Float>
        let normal: SIMD3<Float>

        switch orientation {
        case .xy:
            origin = SIMD3(-hw, -hh, 0)
            uAxis = SIMD3(w, 0, 0)
            vAxis = SIMD3(0, h, 0)
            normal = SIMD3(0, 0, 1)
        case .xz:
            origin = SIMD3(-hw, 0, hh)
            uAxis = SIMD3(w, 0, 0)
            vAxis = SIMD3(0, 0, -h)
            normal = SIMD3(0, 1, 0)
        case .yz:
            origin = SIMD3(0, -hh, hw)
            uAxis = SIMD3(0, 0, -w)
            vAxis = SIMD3(0, h, 0)
            normal = SIMD3(1, 0, 0)
        }

        let base = UInt32(vertices.count)
        vertices.reserveCapacity((sx + 1) * (sy + 1))
        indices.reserveCapacity(sx * sy * 6)

        for iy in 0...sy {
            let fv = Float(iy) / Float(sy)
            for ix in 0...sx {
                let fu = Float(ix) / Float(sx)
                let pos = origin + uAxis * fu + vAxis * fv
                vertices.append(ModelVertex(position: pos, normal: normal, uv: SIMD2(fu, 1.0 - fv)))
            }
        }
        let stride = UInt32(sx + 1)
        for iy in 0..<sy {
            for ix in 0..<sx {
                let i00 = base + UInt32(iy) * stride + UInt32(ix)
                let i10 = i00 + 1
                let i01 = i00 + stride
                let i11 = i01 + 1
                indices.append(contentsOf: [i00, i10, i11, i00, i11, i01])
            }
        }
        appendGridQuadEdges(base: base, uSegs: sx, vSegs: sy, into: &quadEdges)
    }

    // MARK: - UV Sphere

    private static func buildUVSphere(
        radius: Float,
        slices: Int,
        stacks: Int,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        let base = UInt32(vertices.count)
        vertices.reserveCapacity((slices + 1) * (stacks + 1))
        indices.reserveCapacity(slices * stacks * 6)

        for iy in 0...stacks {
            let v = Float(iy) / Float(stacks)
            let phi = v * .pi // 0 at +Y north pole, pi at -Y south pole
            let sinPhi = sin(phi)
            let cosPhi = cos(phi)
            for ix in 0...slices {
                let u = Float(ix) / Float(slices)
                let theta = u * (.pi * 2.0)
                let nx = sinPhi * cos(theta)
                let ny = cosPhi
                let nz = sinPhi * sin(theta)
                let n = SIMD3<Float>(nx, ny, nz)
                vertices.append(ModelVertex(position: n * radius, normal: n, uv: SIMD2(u, v)))
            }
        }

        let stride = UInt32(slices + 1)
        for iy in 0..<stacks {
            for ix in 0..<slices {
                let i00 = base + UInt32(iy) * stride + UInt32(ix)
                let i10 = i00 + 1
                let i01 = i00 + stride
                let i11 = i01 + 1
                if iy > 0 {
                    indices.append(contentsOf: [i00, i10, i01])
                }
                if iy < stacks - 1 {
                    indices.append(contentsOf: [i10, i11, i01])
                }
            }
        }
        appendGridQuadEdges(base: base, uSegs: slices, vSegs: stacks, into: &quadEdges)
    }

    // MARK: - Cylinder & Cone

    private static func buildCylinder(
        radiusTop: Float,
        radiusBottom: Float,
        height: Float,
        radialSegments: Int,
        heightSegments: Int,
        capped: Bool,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        let halfH = height * 0.5
        let slope = (radiusBottom - radiusTop) / max(height, 1e-5)

        // Side wall
        let sideBase = UInt32(vertices.count)
        for iy in 0...heightSegments {
            let v = Float(iy) / Float(heightSegments) // 0 bottom -> 1 top
            let y = -halfH + v * height
            let r = radiusBottom + (radiusTop - radiusBottom) * v
            for ix in 0...radialSegments {
                let u = Float(ix) / Float(radialSegments)
                let theta = u * (.pi * 2.0)
                let ct = cos(theta)
                let st = sin(theta)
                let pos = SIMD3<Float>(r * ct, y, r * st)
                let n = simd_normalize(SIMD3<Float>(ct, slope, st))
                vertices.append(ModelVertex(position: pos, normal: n, uv: SIMD2(u, 1.0 - v)))
            }
        }
        let stride = UInt32(radialSegments + 1)
        for iy in 0..<heightSegments {
            for ix in 0..<radialSegments {
                let i00 = sideBase + UInt32(iy) * stride + UInt32(ix)
                let i10 = i00 + 1
                let i01 = i00 + stride
                let i11 = i01 + 1
                indices.append(contentsOf: [i00, i01, i10, i10, i01, i11])
            }
        }
        appendGridQuadEdges(base: sideBase, uSegs: radialSegments, vSegs: heightSegments, into: &quadEdges)

        // Top cap (+Y)
        if capped && radiusTop > 1e-5 {
            let centerIdx = UInt32(vertices.count)
            vertices.append(ModelVertex(position: SIMD3(0, halfH, 0), normal: SIMD3(0, 1, 0), uv: SIMD2(0.5, 0.5)))
            let ringStart = UInt32(vertices.count)
            for ix in 0...radialSegments {
                let u = Float(ix) / Float(radialSegments)
                let theta = u * (.pi * 2.0)
                let ct = cos(theta), st = sin(theta)
                vertices.append(ModelVertex(
                    position: SIMD3(radiusTop * ct, halfH, radiusTop * st),
                    normal: SIMD3(0, 1, 0),
                    uv: SIMD2(0.5 + 0.5 * ct, 0.5 - 0.5 * st)
                ))
            }
            for ix in 0..<radialSegments {
                let a = ringStart + UInt32(ix)
                let b = a + 1
                indices.append(contentsOf: [centerIdx, b, a])
                quadEdges.append(contentsOf: [a, b])
            }
        }

        // Bottom cap (-Y)
        if capped && radiusBottom > 1e-5 {
            let centerIdx = UInt32(vertices.count)
            vertices.append(ModelVertex(position: SIMD3(0, -halfH, 0), normal: SIMD3(0, -1, 0), uv: SIMD2(0.5, 0.5)))
            let ringStart = UInt32(vertices.count)
            for ix in 0...radialSegments {
                let u = Float(ix) / Float(radialSegments)
                let theta = u * (.pi * 2.0)
                let ct = cos(theta), st = sin(theta)
                vertices.append(ModelVertex(
                    position: SIMD3(radiusBottom * ct, -halfH, radiusBottom * st),
                    normal: SIMD3(0, -1, 0),
                    uv: SIMD2(0.5 + 0.5 * ct, 0.5 + 0.5 * st)
                ))
            }
            for ix in 0..<radialSegments {
                let a = ringStart + UInt32(ix)
                let b = a + 1
                indices.append(contentsOf: [centerIdx, a, b])
                quadEdges.append(contentsOf: [a, b])
            }
        }
    }

    // MARK: - Torus

    private static func buildTorus(
        majorRadius: Float,
        tubeRadius: Float,
        radialSegments: Int,
        tubularSegments: Int,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        let base = UInt32(vertices.count)
        vertices.reserveCapacity((tubularSegments + 1) * (radialSegments + 1))
        indices.reserveCapacity(tubularSegments * radialSegments * 6)

        for iu in 0...tubularSegments {
            let fu = Float(iu) / Float(tubularSegments)
            let u = fu * (.pi * 2.0)
            let cu = cos(u), su = sin(u)
            for iv in 0...radialSegments {
                let fv = Float(iv) / Float(radialSegments)
                let v = fv * (.pi * 2.0)
                let cv = cos(v), sv = sin(v)
                let ringR = majorRadius + tubeRadius * cv
                let pos = SIMD3<Float>(ringR * cu, tubeRadius * sv, ringR * su)
                let n = simd_normalize(SIMD3<Float>(cv * cu, sv, cv * su))
                vertices.append(ModelVertex(position: pos, normal: n, uv: SIMD2(fu, fv)))
            }
        }

        let stride = UInt32(radialSegments + 1)
        for iu in 0..<tubularSegments {
            for iv in 0..<radialSegments {
                let i00 = base + UInt32(iu) * stride + UInt32(iv)
                let i01 = i00 + 1
                let i10 = i00 + stride
                let i11 = i10 + 1
                indices.append(contentsOf: [i00, i01, i10, i10, i01, i11])
            }
        }
        appendGridQuadEdges(base: base, uSegs: radialSegments, vSegs: tubularSegments, into: &quadEdges)
    }

    // MARK: - Capsule

    private static func buildCapsule(
        radius: Float,
        length: Float,
        segments: Int,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        let base = UInt32(vertices.count)
        let hemiRings = max(2, segments / 2)
        let halfL = length * 0.5
        let totalH = max(length + 2.0 * radius, 1e-5)

        // Profile rings from north pole (+Y) down to south pole (-Y)
        var rings: [(y: Float, r: Float, ny: Float, nr: Float, v: Float)] = []
        rings.reserveCapacity(hemiRings * 2 + 2)

        for i in 0...hemiRings {
            let t = Float(i) / Float(hemiRings)
            let phi = t * (.pi * 0.5)
            let ny = cos(phi)
            let nr = sin(phi)
            let y = halfL + radius * ny
            let v = (halfL + radius - y) / totalH
            rings.append((y: y, r: radius * nr, ny: ny, nr: nr, v: v))
        }

        for i in 0...hemiRings {
            let t = Float(i) / Float(hemiRings)
            let phi = (.pi * 0.5) + t * (.pi * 0.5)
            let ny = cos(phi)
            let nr = sin(phi)
            let y = -halfL + radius * ny
            let v = (halfL + radius - y) / totalH
            rings.append((y: y, r: radius * nr, ny: ny, nr: nr, v: v))
        }

        let stride = UInt32(segments + 1)
        for ring in rings {
            for ix in 0...segments {
                let u = Float(ix) / Float(segments)
                let theta = u * (.pi * 2.0)
                let ct = cos(theta), st = sin(theta)
                let pos = SIMD3<Float>(ring.r * ct, ring.y, ring.r * st)
                let n = simd_normalize(SIMD3<Float>(ring.nr * ct, ring.ny, ring.nr * st))
                vertices.append(ModelVertex(position: pos, normal: n, uv: SIMD2(u, ring.v)))
            }
        }

        for iy in 0..<(rings.count - 1) {
            for ix in 0..<segments {
                let i00 = base + UInt32(iy) * stride + UInt32(ix)
                let i10 = i00 + 1
                let i01 = i00 + stride
                let i11 = i01 + 1
                if iy > 0 {
                    indices.append(contentsOf: [i00, i10, i01])
                }
                if iy < rings.count - 2 {
                    indices.append(contentsOf: [i10, i11, i01])
                }
            }
        }
        appendGridQuadEdges(base: base, uSegs: segments, vSegs: rings.count - 1, into: &quadEdges)
    }

    // MARK: - Platonic Polyhedra & Geodesic Subdivision

    private static func buildPolyhedron(
        solid: PolyhedronSolid,
        radius: Float,
        subdivisions: Int,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        let baseVertOffset = UInt32(vertices.count)
        var unitPositions: [SIMD3<Float>] = []
        var tris: [(Int, Int, Int)] = []
        var dodecaPentEdges: [(Int, Int)] = []

        switch solid {
        case .tetrahedron:
            unitPositions = [
                simd_normalize(SIMD3<Float>( 1,  1,  1)),
                simd_normalize(SIMD3<Float>( 1, -1, -1)),
                simd_normalize(SIMD3<Float>(-1,  1, -1)),
                simd_normalize(SIMD3<Float>(-1, -1,  1)),
            ]
            tris = [
                (0, 2, 1),
                (0, 1, 3),
                (0, 3, 2),
                (1, 2, 3),
            ]
        case .octahedron:
            unitPositions = [
                SIMD3<Float>( 1,  0,  0),
                SIMD3<Float>(-1,  0,  0),
                SIMD3<Float>( 0,  1,  0),
                SIMD3<Float>( 0, -1,  0),
                SIMD3<Float>( 0,  0,  1),
                SIMD3<Float>( 0,  0, -1),
            ]
            tris = [
                (2, 4, 0), (2, 0, 5), (2, 5, 1), (2, 1, 4),
                (3, 0, 4), (3, 5, 0), (3, 1, 5), (3, 4, 1),
            ]
        case .icosahedron:
            let phi: Float = (1.0 + sqrt(5.0)) * 0.5
            let raw: [SIMD3<Float>] = [
                SIMD3(-1,  phi, 0), SIMD3( 1,  phi, 0), SIMD3(-1, -phi, 0), SIMD3( 1, -phi, 0),
                SIMD3( 0, -1,  phi), SIMD3( 0,  1,  phi), SIMD3( 0, -1, -phi), SIMD3( 0,  1, -phi),
                SIMD3( phi, 0, -1), SIMD3( phi, 0,  1), SIMD3(-phi, 0, -1), SIMD3(-phi, 0,  1),
            ]
            unitPositions = raw.map(simd_normalize)
            tris = [
                (0, 11, 5), (0, 5, 1), (0, 1, 7), (0, 7, 10), (0, 10, 11),
                (1, 5, 9), (5, 11, 4), (11, 10, 2), (10, 7, 6), (7, 1, 8),
                (3, 9, 4), (3, 4, 2), (3, 2, 6), (3, 6, 8), (3, 8, 9),
                (4, 9, 5), (2, 4, 11), (6, 2, 10), (8, 6, 7), (9, 8, 1),
            ]
        case .dodecahedron:
            let phi: Float = (1.0 + sqrt(5.0)) * 0.5
            let invPhi: Float = 1.0 / phi
            var rawVerts: [SIMD3<Float>] = []
            for sx: Float in [-1, 1] {
                for sy: Float in [-1, 1] {
                    for sz: Float in [-1, 1] {
                        rawVerts.append(SIMD3(sx, sy, sz))
                    }
                }
            }
            for a: Float in [-invPhi, invPhi] {
                for b: Float in [-phi, phi] {
                    rawVerts.append(SIMD3(0, a, b))
                    rawVerts.append(SIMD3(a, b, 0))
                    rawVerts.append(SIMD3(b, 0, a))
                }
            }
            unitPositions = rawVerts.map(simd_normalize)

            // Dual face normals = the 12 vertices of the regular icosahedron.
            let faceNormals: [SIMD3<Float>] = [
                SIMD3(-1,  phi, 0), SIMD3( 1,  phi, 0), SIMD3(-1, -phi, 0), SIMD3( 1, -phi, 0),
                SIMD3( 0, -1,  phi), SIMD3( 0,  1,  phi), SIMD3( 0, -1, -phi), SIMD3( 0,  1, -phi),
                SIMD3( phi, 0, -1), SIMD3( phi, 0,  1), SIMD3(-phi, 0, -1), SIMD3(-phi, 0,  1),
            ].map(simd_normalize)

            for fn in faceNormals {
                // Pick the 5 vertices with the largest projection onto this face normal.
                let ranked = unitPositions.enumerated()
                    .map { (idx: $0.offset, d: simd_dot($0.element, fn)) }
                    .sorted { $0.d > $1.d }
                let pentIndices = Array(ranked.prefix(5).map(\.idx))
                let refAxis = abs(fn.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
                let tAxis = simd_normalize(simd_cross(refAxis, fn))
                let bAxis = simd_cross(fn, tAxis)
                let ordered = pentIndices.sorted { a, b in
                    let va = unitPositions[a], vb = unitPositions[b]
                    let angA = atan2(simd_dot(va, bAxis), simd_dot(va, tAxis))
                    let angB = atan2(simd_dot(vb, bAxis), simd_dot(vb, tAxis))
                    return angA < angB
                }
                for k in 1..<4 {
                    tris.append((ordered[0], ordered[k], ordered[k + 1]))
                }
                for k in 0..<5 {
                    dodecaPentEdges.append((ordered[k], ordered[(k + 1) % 5]))
                }
            }
        }

        // Guarantee outward CCW winding on every base convex face.
        for idx in tris.indices {
            let (a, b, c) = tris[idx]
            let p0 = unitPositions[a], p1 = unitPositions[b], p2 = unitPositions[c]
            let n = simd_cross(p1 - p0, p2 - p0)
            if simd_dot(n, p0 + p1 + p2) < 0 {
                tris[idx] = (a, c, b)
            }
        }

        // Geodesic midpoint subdivision
        if subdivisions > 0 {
            for _ in 0..<subdivisions {
                var midpointCache: [UInt64: Int] = [:]
                var nextTris: [(Int, Int, Int)] = []
                nextTris.reserveCapacity(tris.count * 4)

                func midpoint(_ i1: Int, _ i2: Int) -> Int {
                    let lo = UInt64(min(i1, i2))
                    let hi = UInt64(max(i1, i2))
                    let key = (lo << 32) | hi
                    if let cached = midpointCache[key] { return cached }
                    let mid = simd_normalize(unitPositions[i1] + unitPositions[i2])
                    let newIdx = unitPositions.count
                    unitPositions.append(mid)
                    midpointCache[key] = newIdx
                    return newIdx
                }

                for (a, b, c) in tris {
                    let ab = midpoint(a, b)
                    let bc = midpoint(b, c)
                    let ca = midpoint(c, a)
                    nextTris.append((a, ab, ca))
                    nextTris.append((b, bc, ab))
                    nextTris.append((c, ca, bc))
                    nextTris.append((ab, bc, ca))
                }
                tris = nextTris
            }
        }

        vertices.reserveCapacity(unitPositions.count)
        for p in unitPositions {
            let u = atan2(p.z, p.x) / (.pi * 2.0) + 0.5
            let v = acos(min(max(p.y, -1.0), 1.0)) / .pi
            vertices.append(ModelVertex(position: p * radius, normal: p, uv: SIMD2(u, v)))
        }
        indices.reserveCapacity(tris.count * 3)
        for (a, b, c) in tris {
            indices.append(baseVertOffset + UInt32(a))
            indices.append(baseVertOffset + UInt32(b))
            indices.append(baseVertOffset + UInt32(c))
        }
        if subdivisions == 0 && !dodecaPentEdges.isEmpty {
            for (a, b) in dodecaPentEdges {
                quadEdges.append(baseVertOffset + UInt32(a))
                quadEdges.append(baseVertOffset + UInt32(b))
            }
        }
    }

    // MARK: - SatinCore Geometry Bridge (Rounded Box, Tube, Arc, Squircle)

    private static func appendSatinGeometryData(
        _ raw: GeometryData,
        vertices: inout [ModelVertex],
        indices: inout [UInt32]
    ) {
        var data = raw
        defer { freeGeometryData(&data) }
        guard data.vertexCount > 0, let vPtr = data.vertexData else { return }
        let base = UInt32(vertices.count)
        let vCount = Int(data.vertexCount)
        vertices.reserveCapacity(vertices.count + vCount)
        for i in 0..<vCount {
            let sv = vPtr[i]
            let nLen = simd_length(sv.normal)
            let n = nLen > 1e-6 ? sv.normal / nLen : SIMD3<Float>(0, 1, 0)
            vertices.append(ModelVertex(position: sv.position, normal: n, uv: sv.uv))
        }
        if data.indexCount > 0, let iPtr = data.indexData {
            let tCount = Int(data.indexCount)
            indices.reserveCapacity(indices.count + tCount * 3)
            for i in 0..<tCount {
                let tri = iPtr[i]
                indices.append(base + tri.i0)
                indices.append(base + tri.i1)
                indices.append(base + tri.i2)
            }
        } else {
            for i in 0..<vCount {
                indices.append(base + UInt32(i))
            }
        }
    }

    // MARK: - Parametric Surfaces & 3D Supershapes

    private static func buildParametricGrid(
        uSegs: Int,
        vSegs: Int,
        evaluate: (_ u: Float, _ v: Float) -> SIMD3<Float>,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        let cols = uSegs + 1
        let rows = vSegs + 1
        let base = UInt32(vertices.count)
        var grid = [SIMD3<Float>](repeating: .zero, count: cols * rows)
        for iv in 0..<rows {
            let v = Float(iv) / Float(vSegs)
            for iu in 0..<cols {
                let u = Float(iu) / Float(uSegs)
                var p = evaluate(u, v)
                if !p.x.isFinite || !p.y.isFinite || !p.z.isFinite { p = .zero }
                grid[iv * cols + iu] = p
            }
        }
        vertices.reserveCapacity(vertices.count + cols * rows)
        for iv in 0..<rows {
            let v = Float(iv) / Float(vSegs)
            let iv0 = max(0, iv - 1), iv1 = min(rows - 1, iv + 1)
            for iu in 0..<cols {
                let u = Float(iu) / Float(uSegs)
                let iu0 = max(0, iu - 1), iu1 = min(cols - 1, iu + 1)
                let p = grid[iv * cols + iu]
                let du = grid[iv * cols + iu1] - grid[iv * cols + iu0]
                let dv = grid[iv1 * cols + iu] - grid[iv0 * cols + iu]
                let cr = simd_cross(du, dv)
                let n = simd_length(cr) > 1e-6 ? simd_normalize(cr) : SIMD3<Float>(0, 1, 0)
                vertices.append(ModelVertex(position: p, normal: n, uv: SIMD2(u, v)))
            }
        }
        indices.reserveCapacity(indices.count + uSegs * vSegs * 6)
        quadEdges.reserveCapacity(quadEdges.count + uSegs * vSegs * 8)
        for iv in 0..<vSegs {
            for iu in 0..<uSegs {
                let a = base + UInt32(iv * cols + iu)
                let b = base + UInt32(iv * cols + iu + 1)
                let c = base + UInt32((iv + 1) * cols + iu + 1)
                let d = base + UInt32((iv + 1) * cols + iu)
                indices.append(contentsOf: [a, b, c, a, c, d])
                quadEdges.append(contentsOf: [a, b, b, c, c, d, d, a])
            }
        }
    }

    private static func buildParametricSurface(
        kind: ParametricSurfaceKind,
        scale: Float,
        uSegs: Int,
        vSegs: Int,
        twist: Float,
        paramA: Float,
        paramB: Float,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        let twoPi = Float.pi * 2.0
        buildParametricGrid(uSegs: uSegs, vSegs: vSegs, evaluate: { u, v in
            switch kind {
            case .kleinBottle:
                let uu = u * twoPi
                let vv = v * twoPi
                let r = 4.0 * (1.0 - cos(uu) * 0.5)
                let x: Float
                let y: Float
                if uu < Float.pi {
                    x = 6.0 * cos(uu) * (1.0 + sin(uu)) + r * cos(uu) * cos(vv)
                    y = 16.0 * sin(uu) + r * sin(uu) * cos(vv)
                } else {
                    x = 6.0 * cos(uu) * (1.0 + sin(uu)) + r * cos(vv + Float.pi)
                    y = 16.0 * sin(uu)
                }
                let z = r * sin(vv)
                return SIMD3(x, y * 0.65 - 2.0, z) * (scale * 0.12)
            case .mobiusStrip:
                let uu = u * twoPi
                let vv = (v - 0.5) * 2.0 * max(0.1, paramB)
                let halfTwist = uu * 0.5 * twist
                let r = max(0.2, paramA) + vv * cos(halfTwist)
                return SIMD3(r * cos(uu), vv * sin(halfTwist), r * sin(uu)) * scale
            case .seashell:
                let turns = max(1.0, twist * 2.5)
                let uu = u * twoPi * turns
                let vv = v * twoPi
                let grow = exp(0.16 * uu / turns) * (1.0 - u * 0.25)
                let r = max(0.08, paramB) * grow
                let x = (paramA * 0.45 * grow + r * cos(vv)) * cos(uu)
                let z = (paramA * 0.45 * grow + r * cos(vv)) * sin(uu)
                let y = r * sin(vv) + (u - 0.5) * 1.4
                return SIMD3(x, y, z) * scale
            case .trefoilKnot:
                let t = u * twoPi
                let phi = v * twoPi
                let p = SIMD3<Float>(
                    sin(t) + 2.0 * sin(2.0 * t),
                    cos(t) - 2.0 * cos(2.0 * t),
                    -sin(3.0 * t)
                ) * (0.42 * max(0.2, paramA))
                let dt: Float = 0.002
                let p2 = SIMD3<Float>(
                    sin(t + dt) + 2.0 * sin(2.0 * (t + dt)),
                    cos(t + dt) - 2.0 * cos(2.0 * (t + dt)),
                    -sin(3.0 * (t + dt))
                ) * (0.42 * max(0.2, paramA))
                let tangent = simd_normalize(p2 - p)
                let up = abs(tangent.y) < 0.9 ? SIMD3<Float>(0, 1, 0) : SIMD3<Float>(1, 0, 0)
                let n = simd_normalize(simd_cross(tangent, up))
                let b = simd_cross(tangent, n)
                let tubeR = max(0.03, paramB * 0.42)
                return (p + (n * cos(phi) + b * sin(phi)) * tubeR) * scale
            case .diniSurface:
                let uu = u * twoPi * max(0.5, twist * 2.0)
                let vv = 0.08 + v * (Float.pi * 0.62)
                let a = max(0.2, paramA)
                let b = max(0.05, paramB * 0.6)
                let x = a * cos(uu) * sin(vv)
                let z = a * sin(uu) * sin(vv)
                let y = a * (cos(vv) + log(max(1e-4, tan(vv * 0.5)))) + b * uu
                return SIMD3(x, (y - 0.5) * 0.45, z) * scale
            case .enneper:
                let uu = (u - 0.5) * 2.6
                let vv = (v - 0.5) * 2.6
                let x = uu - (uu * uu * uu) / 3.0 + uu * vv * vv
                let z = vv - (vv * vv * vv) / 3.0 + vv * uu * uu
                let y = uu * uu - vv * vv
                return SIMD3(x, y * 0.5, z) * (scale * 0.55)
            case .hyperboloid:
                let uu = u * twoPi
                let vv = (v - 0.5) * 2.4
                let r = max(0.15, paramA * 0.6) * sqrt(1.0 + vv * vv * max(0.2, twist))
                return SIMD3(r * cos(uu), vv * 0.75, r * sin(uu)) * scale
            case .waveSheet:
                let x = (u - 0.5) * 2.4
                let z = (v - 0.5) * 2.4
                let freq = max(0.5, twist * 3.0)
                let y = sin(x * freq * Float.pi) * cos(z * freq * Float.pi) * max(0.05, paramB)
                return SIMD3(x, y, z) * scale
            }
        }, vertices: &vertices, indices: &indices, quadEdges: &quadEdges)
    }

    private static func superformulaRadius(angle: Float, m: Float, n1: Float, n2: Float, n3: Float) -> Float {
        let t1 = abs(cos(m * angle * 0.25))
        let t2 = abs(sin(m * angle * 0.25))
        let p1 = pow(t1, n2)
        let p2 = pow(t2, n3)
        let sum = p1 + p2
        guard sum > 1e-6 else { return 0 }
        let r = pow(sum, -1.0 / max(0.05, n1))
        return r.isFinite ? min(r, 4.0) : 0
    }

    private static func buildSupershape(
        radius: Float,
        segments: Int,
        m1: Float, n1: Float, n2: Float, n3: Float,
        m2: Float, n4: Float, n5: Float, n6: Float,
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        quadEdges: inout [UInt32]
    ) {
        buildParametricGrid(uSegs: segments, vSegs: max(12, segments / 2), evaluate: { u, v in
            let theta = (u - 0.5) * Float.pi * 2.0
            let phi = (v - 0.5) * Float.pi
            let r1 = superformulaRadius(angle: theta, m: m1, n1: n1, n2: n2, n3: n3)
            let r2 = superformulaRadius(angle: phi, m: m2, n1: n4, n2: n5, n3: n6)
            let x = r1 * cos(theta) * r2 * cos(phi)
            let z = r1 * sin(theta) * r2 * cos(phi)
            let y = r2 * sin(phi)
            return SIMD3(x, y, z) * radius
        }, vertices: &vertices, indices: &indices, quadEdges: &quadEdges)
    }

    public static func applySupershapePreset(_ preset: SupershapePreset, to spec: inout Spec) {
        spec.superPreset = preset
        switch preset {
        case .starburst:
            spec.superM1 = 7; spec.superN1 = 0.2; spec.superN2 = 1.7; spec.superN3 = 1.7
            spec.superM2 = 7; spec.superN4 = 0.2; spec.superN5 = 1.7; spec.superN6 = 1.7
        case .seaUrchin:
            spec.superM1 = 10; spec.superN1 = 0.35; spec.superN2 = 0.5; spec.superN3 = 0.5
            spec.superM2 = 10; spec.superN4 = 0.35; spec.superN5 = 0.5; spec.superN6 = 0.5
        case .crystal:
            spec.superM1 = 4; spec.superN1 = 1.0; spec.superN2 = 1.0; spec.superN3 = 1.0
            spec.superM2 = 4; spec.superN4 = 1.0; spec.superN5 = 1.0; spec.superN6 = 1.0
        case .nautilus:
            spec.superM1 = 6; spec.superN1 = 1.0; spec.superN2 = 1.0; spec.superN3 = 1.0
            spec.superM2 = 3; spec.superN4 = 1.0; spec.superN5 = 1.0; spec.superN6 = 1.0
        case .organicBlob:
            spec.superM1 = 3; spec.superN1 = 0.6; spec.superN2 = 1.2; spec.superN3 = 1.5
            spec.superM2 = 5; spec.superN4 = 0.8; spec.superN5 = 1.1; spec.superN6 = 1.4
        case .custom:
            break
        }
    }
}

/// Unified procedural 3D geometry node (`Box`, `Sphere`, `Plane`, `Cylinder`, `Cone`,
/// `Torus`, `Capsule`, `Polyhedron`) in the Patchbay **Spatial** category.
///
/// Subclasses `Model3DNode` so it automatically integrates with the 3D Stage lens
/// (selection, Move/Rotate/Scale gizmos, framing, camera presets, PBR shading & live
/// `baseColor`/`normal`/`roughness`/`metallic`/`emissive` texture inputs) while keeping
/// transform edits matrix-only with zero mesh rebuild overhead.
@MainActor
public final class Shape3DNode: Model3DNode {
    public static let defaultParams: [String: ParamValue] = [
        // Shared
        "shape": .string(ProceduralMeshBuilder.ShapeKind.box.rawValue),
        "pos_x": .float(0.0),
        "pos_y": .float(0.0),
        "pos_z": .float(0.0),
        "rot_x": .float(0.0),
        "rot_y": .float(0.0),
        "rot_z": .float(0.0),
        "scale_x": .float(1.0),
        "scale_y": .float(1.0),
        "scale_z": .float(1.0),
        "normals": .string(ProceduralMeshBuilder.NormalsMode.smooth.rawValue),
        "topology": .string(Model3DNode.TopologyMode.triangles.rawValue),
        "viewport": .string(Model3DNode.ViewportDisplayMode.solid.rawValue),
        "flip_normals": .bool(false),

        // Box
        "size_w": .float(1.0),
        "size_h": .float(1.0),
        "size_d": .float(1.0),
        "seg_x": .float(1.0),
        "seg_y": .float(1.0),
        "seg_z": .float(1.0),

        // Sphere
        "sphere_type": .string(ProceduralMeshBuilder.SphereType.icosphere.rawValue),
        "radius": .float(0.5),
        "detail": .float(3.0),

        // Plane
        "plane_w": .float(2.0),
        "plane_h": .float(2.0),
        "plane_seg_x": .float(1.0),
        "plane_seg_y": .float(1.0),
        "orientation": .string(ProceduralMeshBuilder.PlaneOrientation.xz.rawValue),

        // Cylinder
        "radius_top": .float(0.5),
        "radius_bottom": .float(0.5),
        "cyl_height": .float(1.0),
        "cyl_radial_segments": .float(32.0),
        "cyl_height_segments": .float(1.0),
        "cyl_capped": .bool(true),

        // Cone
        "cone_radius": .float(0.5),
        "cone_height": .float(1.0),
        "cone_radial_segments": .float(32.0),
        "cone_capped": .bool(true),

        // Torus
        "major_radius": .float(0.5),
        "tube_radius": .float(0.15),
        "torus_radial_segments": .float(24.0),
        "torus_tubular_segments": .float(48.0),

        // Capsule
        "capsule_radius": .float(0.25),
        "capsule_length": .float(0.5),
        "capsule_segments": .float(24.0),

        // Polyhedron
        "solid": .string(ProceduralMeshBuilder.PolyhedronSolid.icosahedron.rawValue),
        "poly_radius": .float(0.5),
        "subdivisions": .float(0.0),

        // Rounded Box
        "rbox_w": .float(1.0),
        "rbox_h": .float(1.0),
        "rbox_d": .float(1.0),
        "rbox_radius": .float(0.16),
        "rbox_resolution": .float(4.0),

        // Tube
        "satin_tube_radius": .float(0.5),
        "satin_tube_height": .float(1.0),
        "satin_tube_start": .float(0.0),
        "satin_tube_end": .float(360.0),
        "satin_tube_angular_res": .float(48.0),
        "satin_tube_vertical_res": .float(8.0),

        // Arc
        "arc_inner_radius": .float(0.25),
        "arc_outer_radius": .float(0.65),
        "arc_start_angle": .float(0.0),
        "arc_end_angle": .float(270.0),
        "arc_angular_res": .float(48.0),
        "arc_radial_res": .float(4.0),

        // Squircle
        "squircle_size": .float(1.2),
        "squircle_power": .float(4.0),
        "squircle_angular_res": .float(64.0),
        "squircle_radial_res": .float(12.0),

        // Parametric Surface
        "param_surface": .string(ProceduralMeshBuilder.ParametricSurfaceKind.kleinBottle.rawValue),
        "param_scale": .float(0.5),
        "param_u_segments": .float(64.0),
        "param_v_segments": .float(48.0),
        "param_twist": .float(1.0),
        "param_a": .float(1.0),
        "param_b": .float(0.35),

        // Supershape
        "super_preset": .string(ProceduralMeshBuilder.SupershapePreset.starburst.rawValue),
        "super_radius": .float(0.65),
        "super_segments": .float(64.0),
        "super_m1": .float(7.0),
        "super_n1": .float(0.2),
        "super_n2": .float(1.7),
        "super_n3": .float(1.7),
        "super_m2": .float(7.0),
        "super_n4": .float(0.2),
        "super_n5": .float(1.7),
        "super_n6": .float(1.7),

        // Material
        "base_color": .string("#E6E9EF"),
        "metallic": .float(0.15),
        "roughness": .float(0.42),
        "emissive": .string("#000000"),
        "emissive_strength": .float(0.0),
        "ibl_intensity": .float(1.0),
        "visible": .bool(true),
        "double_sided": .bool(false),
    ]

    public private(set) var meshSpec = ProceduralMeshBuilder.Spec()
    private var icoDetail: Int = 3
    private var uvDetail: Int = 32

    public init(id: NodeID, context: RenderContext) throws {
        let initialSpec = ProceduralMeshBuilder.Spec()
        let initialScene = ProceduralMeshBuilder.build(initialSpec)
        try super.init(id: id, scene: initialScene, url: URL(fileURLWithPath: "/procedural/shape3d"), context: context)
        self.meshSpec = initialSpec
        // Procedural shapes use exact world dimensions — never auto-rescale bounds.
        self.autoCenter = false
        // Back-face culling enabled by default so Flip Normals visibly inverts closed solids.
        self.doubleSided = false
    }

    public override var statusBadge: String? {
        if topologyMode == .points {
            let pts = scene.vertexCount
            let label = pts >= 1000 ? String(format: "%.1fK•", Double(pts) / 1000.0) : "\(pts)•"
            return "\(scene.formatLabel) · \(label)"
        }
        return super.statusBadge
    }

    public override var paramSpecs: [ParamSpec] {
        var specs: [ParamSpec] = [
            // Shared Shape & Topology
            ParamSpec("shape", .choice(ProceduralMeshBuilder.ShapeKind.allCases.map(\.rawValue)),
                      "Procedural 3D mesh primitive: Box, Sphere, Plane, Cylinder, Cone, Torus, Capsule, or Polyhedron", group: "Shape"),
            ParamSpec("normals", .choice(ProceduralMeshBuilder.NormalsMode.allCases.map(\.rawValue)),
                      "Vertex shading normals: Smooth or faceted Flat", group: "Shape"),
            ParamSpec("topology", .choice(Model3DNode.TopologyMode.allCases.map(\.rawValue)),
                      "Mesh topology: Triangles, Quads, or Points", group: "Shape"),
            ParamSpec("flip_normals", .bool, "Invert triangle winding and vertex normals", group: "Shape"),

            // Viewport display mode
            ParamSpec("viewport", .choice(Model3DNode.ViewportDisplayMode.allCases.map(\.rawValue)),
                      "Viewport shading overlay: Solid, Wireframe, or Solid + Wireframe", group: "Viewport"),

            // Transform (matrix-only, zero mesh rebuild)
            ParamSpec("pos_x", .number(-20...20), "World/local X translation (matrix only)", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_y", .number(-20...20), "World/local Y translation (matrix only)", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("pos_z", .number(-20...20), "World/local Z translation (matrix only)", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("rot_x", .number(-360...360), "X rotation in degrees (-360 to 360)", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_y", .number(-360...360), "Y rotation in degrees (-360 to 360)", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("rot_z", .number(-360...360), "Z rotation in degrees (-360 to 360)", group: "Transform", step: 0.1, unbounded: true),
            ParamSpec("scale_x", .number(0.001...10.0), "Non-uniform X scale (0.001 to +∞)", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("scale_y", .number(0.001...10.0), "Non-uniform Y scale (0.001 to +∞)", group: "Transform", step: 0.01, unbounded: true),
            ParamSpec("scale_z", .number(0.001...10.0), "Non-uniform Z scale (0.001 to +∞)", group: "Transform", step: 0.01, unbounded: true),
        ]

        // Shape-specific parameters
        switch meshSpec.shape {
        case .box:
            specs += [
                ParamSpec("size_w", .number(0.001...100.0), "Box width along X (0.001 to 100)", group: "Box", step: 0.01),
                ParamSpec("size_h", .number(0.001...100.0), "Box height along Y (0.001 to 100)", group: "Box", step: 0.01),
                ParamSpec("size_d", .number(0.001...100.0), "Box depth along Z (0.001 to 100)", group: "Box", step: 0.01),
                ParamSpec("seg_x", .number(1...128), "Subdivisions along X (1 to 128)", group: "Box", step: 1),
                ParamSpec("seg_y", .number(1...128), "Subdivisions along Y (1 to 128)", group: "Box", step: 1),
                ParamSpec("seg_z", .number(1...128), "Subdivisions along Z (1 to 128)", group: "Box", step: 1),
            ]
        case .sphere:
            specs += [
                ParamSpec("sphere_type", .choice(ProceduralMeshBuilder.SphereType.allCases.map(\.rawValue)),
                          "UV sphere or uniform-triangle Icosphere", group: "Sphere"),
                ParamSpec("radius", .number(0.001...100.0), "Sphere radius (0.001 to 100)", group: "Sphere", step: 0.01),
                ParamSpec("detail", .number(1...64), "Subdivision level (Icosphere, default 3) or radial/ring segments (UV, default 32)", group: "Sphere", step: 1),
            ]
        case .plane:
            specs += [
                ParamSpec("plane_w", .number(0.001...100.0), "Plane width (0.001 to 100)", group: "Plane", step: 0.01),
                ParamSpec("plane_h", .number(0.001...100.0), "Plane height/depth (0.001 to 100)", group: "Plane", step: 0.01),
                ParamSpec("plane_seg_x", .number(1...512), "Subdivisions along U (1 to 512)", group: "Plane", step: 1),
                ParamSpec("plane_seg_y", .number(1...512), "Subdivisions along V (1 to 512)", group: "Plane", step: 1),
                ParamSpec("orientation", .choice(ProceduralMeshBuilder.PlaneOrientation.allCases.map(\.rawValue)),
                          "Plane axis alignment: XZ (floor), XY (backdrop), or YZ", group: "Plane"),
            ]
        case .cylinder:
            specs += [
                ParamSpec("radius_top", .number(0.0...100.0), "Top cap radius (0 creates a cone taper)", group: "Cylinder", step: 0.01),
                ParamSpec("radius_bottom", .number(0.0...100.0), "Bottom base radius (0 to 100)", group: "Cylinder", step: 0.01),
                ParamSpec("cyl_height", .number(0.001...100.0), "Vertical cylinder height (0.001 to 100)", group: "Cylinder", step: 0.01),
                ParamSpec("cyl_radial_segments", .number(3...128), "Radial segments (3-6 creates prisms)", group: "Cylinder", step: 1),
                ParamSpec("cyl_height_segments", .number(1...64), "Vertical subdivisions (1 to 64)", group: "Cylinder", step: 1),
                ParamSpec("cyl_capped", .bool, "Close top and bottom ends (false creates an open tube)", group: "Cylinder"),
            ]
        case .cone:
            specs += [
                ParamSpec("cone_radius", .number(0.001...100.0), "Cone base radius (0.001 to 100)", group: "Cone", step: 0.01),
                ParamSpec("cone_height", .number(0.001...100.0), "Tip-to-base height (0.001 to 100)", group: "Cone", step: 0.01),
                ParamSpec("cone_radial_segments", .number(3...128), "Radial segments (3 = triangular pyramid, 4 = square pyramid)", group: "Cone", step: 1),
                ParamSpec("cone_capped", .bool, "Close the bottom face", group: "Cone"),
            ]
        case .torus:
            specs += [
                ParamSpec("major_radius", .number(0.001...100.0), "Center to tube center radius (0.001 to 100)", group: "Torus", step: 0.01),
                ParamSpec("tube_radius", .number(0.001...50.0), "Tube cross-section thickness (0.001 to 50)", group: "Torus", step: 0.005),
                ParamSpec("torus_radial_segments", .number(3...128), "Cross-section smoothness (3 to 128)", group: "Torus", step: 1),
                ParamSpec("torus_tubular_segments", .number(3...256), "Main ring loop smoothness (3 to 256)", group: "Torus", step: 1),
            ]
        case .capsule:
            specs += [
                ParamSpec("capsule_radius", .number(0.001...50.0), "Hemisphere and body radius (0.001 to 50)", group: "Capsule", step: 0.005),
                ParamSpec("capsule_length", .number(0.0...100.0), "Length of straight middle section (0 to 100)", group: "Capsule", step: 0.01),
                ParamSpec("capsule_segments", .number(4...64), "Radial smoothness (4 to 64)", group: "Capsule", step: 1),
            ]
        case .polyhedron:
            specs += [
                ParamSpec("solid", .choice(ProceduralMeshBuilder.PolyhedronSolid.allCases.map(\.rawValue)),
                          "Platonic solid: Tetrahedron, Octahedron, Dodecahedron, or Icosahedron", group: "Polyhedron"),
                ParamSpec("poly_radius", .number(0.001...100.0), "Circumradius (0.001 to 100)", group: "Polyhedron", step: 0.01),
                ParamSpec("subdivisions", .number(0...5), "Geodesic subdivision passes (0 to 5)", group: "Polyhedron", step: 1),
            ]
        case .roundedBox:
            specs += [
                ParamSpec("rbox_w", .number(0.01...100.0), "Rounded box width along X", group: "Rounded Box", step: 0.01),
                ParamSpec("rbox_h", .number(0.01...100.0), "Rounded box height along Y", group: "Rounded Box", step: 0.01),
                ParamSpec("rbox_d", .number(0.01...100.0), "Rounded box depth along Z", group: "Rounded Box", step: 0.01),
                ParamSpec("rbox_radius", .number(0.005...20.0), "Bevel corner radius", group: "Rounded Box", step: 0.005),
                ParamSpec("rbox_resolution", .number(1...16), "Corner bevel smoothness (1 to 16)", group: "Rounded Box", step: 1),
            ]
        case .tube:
            specs += [
                ParamSpec("satin_tube_radius", .number(0.01...100.0), "Tube radius", group: "Tube", step: 0.01),
                ParamSpec("satin_tube_height", .number(0.01...100.0), "Tube height", group: "Tube", step: 0.01),
                ParamSpec("satin_tube_start", .number(0...360), "Start sweep angle (degrees)", group: "Tube", step: 1),
                ParamSpec("satin_tube_end", .number(0...360), "End sweep angle (degrees)", group: "Tube", step: 1),
                ParamSpec("satin_tube_angular_res", .number(3...256), "Angular segments", group: "Tube", step: 1),
                ParamSpec("satin_tube_vertical_res", .number(1...128), "Vertical subdivisions", group: "Tube", step: 1),
            ]
        case .arc:
            specs += [
                ParamSpec("arc_inner_radius", .number(0.0...100.0), "Inner radius", group: "Arc", step: 0.01),
                ParamSpec("arc_outer_radius", .number(0.01...100.0), "Outer radius", group: "Arc", step: 0.01),
                ParamSpec("arc_start_angle", .number(0...360), "Start angle (degrees)", group: "Arc", step: 1),
                ParamSpec("arc_end_angle", .number(0...360), "End angle (degrees)", group: "Arc", step: 1),
                ParamSpec("arc_angular_res", .number(3...256), "Angular segments", group: "Arc", step: 1),
                ParamSpec("arc_radial_res", .number(1...64), "Radial rings", group: "Arc", step: 1),
            ]
        case .squircle:
            specs += [
                ParamSpec("squircle_size", .number(0.01...100.0), "Squircle diameter", group: "Squircle", step: 0.01),
                ParamSpec("squircle_power", .number(0.5...24.0), "Superellipse exponent (2 = circle, 4 = squircle, 10+ = rounded square)", group: "Squircle", step: 0.1),
                ParamSpec("squircle_angular_res", .number(8...256), "Angular segments", group: "Squircle", step: 1),
                ParamSpec("squircle_radial_res", .number(1...64), "Radial rings", group: "Squircle", step: 1),
            ]
        case .parametric:
            specs += [
                ParamSpec("param_surface", .choice(ProceduralMeshBuilder.ParametricSurfaceKind.allCases.map(\.rawValue)),
                          "Parametric surface formula", group: "Parametric"),
                ParamSpec("param_scale", .number(0.05...20.0), "Overall surface scale", group: "Parametric", step: 0.02),
                ParamSpec("param_u_segments", .number(8...160), "U subdivisions", group: "Parametric", step: 1),
                ParamSpec("param_v_segments", .number(8...160), "V subdivisions", group: "Parametric", step: 1),
                ParamSpec("param_twist", .number(0.1...8.0), "Twist / turns / frequency", group: "Parametric", step: 0.05),
                ParamSpec("param_a", .number(0.1...4.0), "Shape parameter A (major radius)", group: "Parametric", step: 0.05),
                ParamSpec("param_b", .number(0.05...2.0), "Shape parameter B (thickness / amplitude)", group: "Parametric", step: 0.02),
            ]
        case .supershape:
            specs += [
                ParamSpec("super_preset", .choice(ProceduralMeshBuilder.SupershapePreset.allCases.map(\.rawValue)),
                          "3D Gielis superformula preset", group: "Supershape"),
                ParamSpec("super_radius", .number(0.05...20.0), "Overall radius", group: "Supershape", step: 0.02),
                ParamSpec("super_segments", .number(12...144), "Mesh resolution", group: "Supershape", step: 2),
                ParamSpec("super_m1", .number(0...24), "Azimuth symmetry m1", group: "Supershape", step: 0.1),
                ParamSpec("super_n1", .number(0.05...20), "Azimuth exponent n1", group: "Supershape", step: 0.05),
                ParamSpec("super_n2", .number(0.05...20), "Azimuth exponent n2", group: "Supershape", step: 0.05),
                ParamSpec("super_n3", .number(0.05...20), "Azimuth exponent n3", group: "Supershape", step: 0.05),
                ParamSpec("super_m2", .number(0...24), "Elevation symmetry m2", group: "Supershape", step: 0.1),
                ParamSpec("super_n4", .number(0.05...20), "Elevation exponent n1", group: "Supershape", step: 0.05),
                ParamSpec("super_n5", .number(0.05...20), "Elevation exponent n2", group: "Supershape", step: 0.05),
                ParamSpec("super_n6", .number(0.05...20), "Elevation exponent n3", group: "Supershape", step: 0.05),
            ]
        }

        // Material
        specs += [
            ParamSpec("base_color", .color, "Base albedo tint (RGBA #RRGGBBAA)", group: "Material"),
            ParamSpec("metallic", .number(0...1), "Metallic factor", group: "Material", step: 0.01),
            ParamSpec("roughness", .number(0.04...1), "Surface roughness", group: "Material", step: 0.01),
            ParamSpec("emissive", .color, "Emissive color (RGBA #RRGGBBAA)", group: "Material"),
            ParamSpec("emissive_strength", .number(0...5), "Emissive intensity", group: "Material", step: 0.05),
            ParamSpec("ibl_intensity", .number(0...3), "Studio IBL ambient reflection strength", group: "Material", step: 0.05),
            ParamSpec("visible", .bool, "Show this shape in Render 3D / 3D Stage (disable for Clone/Array templates)", group: "Material"),
            ParamSpec("double_sided", .bool, "Render both front and back faces", group: "Material"),
        ]

        return specs
    }

    public override func defaultValue(_ name: String) -> ParamValue? {
        if name == "detail" {
            return .float(meshSpec.sphereType == .icosphere ? 3.0 : 32.0)
        }
        return Self.defaultParams[name] ?? super.defaultValue(name)
    }

    public override func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "shape": .string(meshSpec.shape.rawValue)
        case "normals": .string(meshSpec.normals.rawValue)
        case "topology": .string(topologyMode.rawValue)
        case "viewport": .string(viewportMode.rawValue)
        case "flip_normals": .bool(meshSpec.flipNormals)
        case "size_w": .float(meshSpec.boxW)
        case "size_h": .float(meshSpec.boxH)
        case "size_d": .float(meshSpec.boxD)
        case "seg_x": .float(Double(meshSpec.boxSegX))
        case "seg_y": .float(Double(meshSpec.boxSegY))
        case "seg_z": .float(Double(meshSpec.boxSegZ))
        case "sphere_type": .string(meshSpec.sphereType.rawValue)
        case "radius": .float(meshSpec.sphereRadius)
        case "detail": .float(Double(meshSpec.sphereDetail))
        case "plane_w": .float(meshSpec.planeW)
        case "plane_h": .float(meshSpec.planeH)
        case "plane_seg_x": .float(Double(meshSpec.planeSegX))
        case "plane_seg_y": .float(Double(meshSpec.planeSegY))
        case "orientation": .string(meshSpec.planeOrientation.rawValue)
        case "radius_top": .float(meshSpec.cylRadiusTop)
        case "radius_bottom": .float(meshSpec.cylRadiusBottom)
        case "cyl_height": .float(meshSpec.cylHeight)
        case "cyl_radial_segments": .float(Double(meshSpec.cylRadialSegments))
        case "cyl_height_segments": .float(Double(meshSpec.cylHeightSegments))
        case "cyl_capped": .bool(meshSpec.cylCapped)
        case "cone_radius": .float(meshSpec.coneRadius)
        case "cone_height": .float(meshSpec.coneHeight)
        case "cone_radial_segments": .float(Double(meshSpec.coneRadialSegments))
        case "cone_capped": .bool(meshSpec.coneCapped)
        case "major_radius": .float(meshSpec.torusMajorRadius)
        case "tube_radius": .float(meshSpec.torusTubeRadius)
        case "torus_radial_segments": .float(Double(meshSpec.torusRadialSegments))
        case "torus_tubular_segments": .float(Double(meshSpec.torusTubularSegments))
        case "capsule_radius": .float(meshSpec.capsuleRadius)
        case "capsule_length": .float(meshSpec.capsuleLength)
        case "capsule_segments": .float(Double(meshSpec.capsuleSegments))
        case "solid": .string(meshSpec.polySolid.rawValue)
        case "poly_radius": .float(meshSpec.polyRadius)
        case "subdivisions": .float(Double(meshSpec.polySubdivisions))
        case "rbox_w": .float(meshSpec.rboxW)
        case "rbox_h": .float(meshSpec.rboxH)
        case "rbox_d": .float(meshSpec.rboxD)
        case "rbox_radius": .float(meshSpec.rboxRadius)
        case "rbox_resolution": .float(Double(meshSpec.rboxResolution))
        case "satin_tube_radius": .float(meshSpec.satinTubeRadius)
        case "satin_tube_height": .float(meshSpec.satinTubeHeight)
        case "satin_tube_start": .float(meshSpec.satinTubeStartAngle)
        case "satin_tube_end": .float(meshSpec.satinTubeEndAngle)
        case "satin_tube_angular_res": .float(Double(meshSpec.satinTubeAngularRes))
        case "satin_tube_vertical_res": .float(Double(meshSpec.satinTubeVerticalRes))
        case "arc_inner_radius": .float(meshSpec.arcInnerRadius)
        case "arc_outer_radius": .float(meshSpec.arcOuterRadius)
        case "arc_start_angle": .float(meshSpec.arcStartAngle)
        case "arc_end_angle": .float(meshSpec.arcEndAngle)
        case "arc_angular_res": .float(Double(meshSpec.arcAngularRes))
        case "arc_radial_res": .float(Double(meshSpec.arcRadialRes))
        case "squircle_size": .float(meshSpec.squircleSize)
        case "squircle_power": .float(meshSpec.squirclePower)
        case "squircle_angular_res": .float(Double(meshSpec.squircleAngularRes))
        case "squircle_radial_res": .float(Double(meshSpec.squircleRadialRes))
        case "param_surface": .string(meshSpec.parametricSurface.rawValue)
        case "param_scale": .float(meshSpec.paramScale)
        case "param_u_segments": .float(Double(meshSpec.paramUSegments))
        case "param_v_segments": .float(Double(meshSpec.paramVSegments))
        case "param_twist": .float(meshSpec.paramTwist)
        case "param_a": .float(meshSpec.paramA)
        case "param_b": .float(meshSpec.paramB)
        case "super_preset": .string(meshSpec.superPreset.rawValue)
        case "super_radius": .float(meshSpec.superRadius)
        case "super_segments": .float(Double(meshSpec.superSegments))
        case "super_m1": .float(meshSpec.superM1)
        case "super_n1": .float(meshSpec.superN1)
        case "super_n2": .float(meshSpec.superN2)
        case "super_n3": .float(meshSpec.superN3)
        case "super_m2": .float(meshSpec.superM2)
        case "super_n4": .float(meshSpec.superN4)
        case "super_n5": .float(meshSpec.superN5)
        case "super_n6": .float(meshSpec.superN6)
        default: super.paramValue(name)
        }
    }

    public override func scaleUniformlyBy(factor: Double) {
        scaleX = max(scaleX * factor, 0.001)
        scaleY = max(scaleY * factor, 0.001)
        scaleZ = max(scaleZ * factor, 0.001)
        markDirty()
    }

    public override func scaleAxis(_ axis: Int, factor: Double) {
        switch axis {
        case 0: scaleX = max(scaleX * factor, 0.001)
        case 1: scaleY = max(scaleY * factor, 0.001)
        case 2: scaleZ = max(scaleZ * factor, 0.001)
        default: scaleUniformlyBy(factor: factor)
        }
        markDirty()
    }

    public override func setParam(_ name: String, _ value: ParamValue) {
        // Matrix-only transform params — NEVER rebuild procedural mesh!
        switch (name, value) {
        case ("pos_x", .float(let v)) where v.isFinite:
            posX = v; markDirty(); return
        case ("pos_y", .float(let v)) where v.isFinite:
            posY = v; markDirty(); return
        case ("pos_z", .float(let v)) where v.isFinite:
            posZ = v; markDirty(); return
        case ("rot_x", .float(let v)) where v.isFinite:
            rotX = v; markDirty(); return
        case ("rot_y", .float(let v)) where v.isFinite:
            rotY = v; markDirty(); return
        case ("rot_z", .float(let v)) where v.isFinite:
            rotZ = v; markDirty(); return
        case ("scale_x", .float(let v)) where v.isFinite:
            scaleX = max(v, 0.001); markDirty(); return
        case ("scale_y", .float(let v)) where v.isFinite:
            scaleY = max(v, 0.001); markDirty(); return
        case ("scale_z", .float(let v)) where v.isFinite:
            scaleZ = max(v, 0.001); markDirty(); return
        case ("topology", .string(let s)):
            if let mode = Model3DNode.TopologyMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                topologyMode = mode
                markDirty()
            }
            return
        case ("viewport", .string(let s)):
            if let mode = Model3DNode.ViewportDisplayMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                viewportMode = mode
                wireframe = (mode == .wireframe)
                markDirty()
            }
            return
        default:
            break
        }

        // Geometry-affecting parameters
        var nextSpec = meshSpec
        var handledGeometry = true
        switch (name, value) {
        case ("shape", .string(let s)):
            let low = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let match = ProceduralMeshBuilder.ShapeKind.allCases.first(where: { $0.rawValue.lowercased() == low }) {
                nextSpec.shape = match
            } else {
                switch low {
                case "cube": nextSpec.shape = .box
                case "rbox", "roundedbox", "rounded_box", "bevelbox": nextSpec.shape = .roundedBox
                case "ball", "ico", "icosphere", "uvsphere": nextSpec.shape = .sphere
                case "grid", "quad", "floor": nextSpec.shape = .plane
                case "cyl": nextSpec.shape = .cylinder
                case "pipe": nextSpec.shape = .tube
                case "sector", "annulus": nextSpec.shape = .arc
                case "pyramid": nextSpec.shape = .cone
                case "donut", "ring": nextSpec.shape = .torus
                case "pill": nextSpec.shape = .capsule
                case "superellipse": nextSpec.shape = .squircle
                case "poly", "platonic", "tetra", "octa", "dodeca", "icosa": nextSpec.shape = .polyhedron
                case "klein", "mobius", "seashell", "knot", "surface": nextSpec.shape = .parametric
                case "super", "superformula": nextSpec.shape = .supershape
                default: handledGeometry = false
                }
            }
        case ("normals", .string(let s)):
            if let m = ProceduralMeshBuilder.NormalsMode.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                nextSpec.normals = m
            }
        case ("flip_normals", .bool(let b)):
            nextSpec.flipNormals = b
        case ("size_w", .float(let v)):
            nextSpec.boxW = min(max(v, 0.001), 100.0)
        case ("size_h", .float(let v)):
            nextSpec.boxH = min(max(v, 0.001), 100.0)
        case ("size_d", .float(let v)):
            nextSpec.boxD = min(max(v, 0.001), 100.0)
        case ("seg_x", .float(let v)):
            nextSpec.boxSegX = Int(clampingRounded: v, to: 1...128)
        case ("seg_y", .float(let v)):
            nextSpec.boxSegY = Int(clampingRounded: v, to: 1...128)
        case ("seg_z", .float(let v)):
            nextSpec.boxSegZ = Int(clampingRounded: v, to: 1...128)
        case ("sphere_type", .string(let s)):
            if let st = ProceduralMeshBuilder.SphereType.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                if st != nextSpec.sphereType {
                    nextSpec.sphereType = st
                    nextSpec.sphereDetail = (st == .icosphere) ? icoDetail : uvDetail
                }
            }
        case ("radius", .float(let v)):
            nextSpec.sphereRadius = min(max(v, 0.001), 100.0)
        case ("detail", .float(let v)):
            if nextSpec.sphereType == .icosphere {
                let clamped = Int(clampingRounded: v, to: 0...6)
                if clamped == min(max(nextSpec.sphereDetail, 0), 6) {
                    icoDetail = clamped
                    nextSpec.sphereDetail = clamped
                    return
                }
                nextSpec.sphereDetail = clamped
                icoDetail = clamped
            } else {
                let clamped = Int(clampingRounded: v, to: 1...64)
                nextSpec.sphereDetail = clamped
                uvDetail = clamped
            }
        case ("plane_w", .float(let v)):
            nextSpec.planeW = min(max(v, 0.001), 100.0)
        case ("plane_h", .float(let v)):
            nextSpec.planeH = min(max(v, 0.001), 100.0)
        case ("plane_seg_x", .float(let v)):
            nextSpec.planeSegX = Int(clampingRounded: v, to: 1...512)
        case ("plane_seg_y", .float(let v)):
            nextSpec.planeSegY = Int(clampingRounded: v, to: 1...512)
        case ("orientation", .string(let s)):
            if let o = ProceduralMeshBuilder.PlaneOrientation.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                nextSpec.planeOrientation = o
            }
        case ("radius_top", .float(let v)):
            nextSpec.cylRadiusTop = min(max(v, 0.0), 100.0)
        case ("radius_bottom", .float(let v)):
            nextSpec.cylRadiusBottom = min(max(v, 0.0), 100.0)
        case ("cyl_height", .float(let v)):
            nextSpec.cylHeight = min(max(v, 0.001), 100.0)
        case ("cyl_radial_segments", .float(let v)):
            nextSpec.cylRadialSegments = Int(clampingRounded: v, to: 3...128)
        case ("cyl_height_segments", .float(let v)):
            nextSpec.cylHeightSegments = Int(clampingRounded: v, to: 1...64)
        case ("cyl_capped", .bool(let b)):
            nextSpec.cylCapped = b
        case ("cone_radius", .float(let v)):
            nextSpec.coneRadius = min(max(v, 0.001), 100.0)
        case ("cone_height", .float(let v)):
            nextSpec.coneHeight = min(max(v, 0.001), 100.0)
        case ("cone_radial_segments", .float(let v)):
            nextSpec.coneRadialSegments = Int(clampingRounded: v, to: 3...128)
        case ("cone_capped", .bool(let b)):
            nextSpec.coneCapped = b
        case ("major_radius", .float(let v)):
            nextSpec.torusMajorRadius = min(max(v, 0.001), 100.0)
        case ("tube_radius", .float(let v)):
            nextSpec.torusTubeRadius = min(max(v, 0.001), 50.0)
        case ("torus_radial_segments", .float(let v)):
            nextSpec.torusRadialSegments = Int(clampingRounded: v, to: 3...128)
        case ("torus_tubular_segments", .float(let v)):
            nextSpec.torusTubularSegments = Int(clampingRounded: v, to: 3...256)
        case ("capsule_radius", .float(let v)):
            nextSpec.capsuleRadius = min(max(v, 0.001), 50.0)
        case ("capsule_length", .float(let v)):
            nextSpec.capsuleLength = min(max(v, 0.0), 100.0)
        case ("capsule_segments", .float(let v)):
            nextSpec.capsuleSegments = Int(clampingRounded: v, to: 4...64)
        case ("solid", .string(let s)):
            if let sol = ProceduralMeshBuilder.PolyhedronSolid.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                nextSpec.polySolid = sol
            }
        case ("poly_radius", .float(let v)):
            nextSpec.polyRadius = min(max(v, 0.001), 100.0)
        case ("subdivisions", .float(let v)):
            nextSpec.polySubdivisions = Int(clampingRounded: v, to: 0...5)
        case ("rbox_w", .float(let v)): nextSpec.rboxW = min(max(v, 0.01), 100.0)
        case ("rbox_h", .float(let v)): nextSpec.rboxH = min(max(v, 0.01), 100.0)
        case ("rbox_d", .float(let v)): nextSpec.rboxD = min(max(v, 0.01), 100.0)
        case ("rbox_radius", .float(let v)): nextSpec.rboxRadius = min(max(v, 0.005), 20.0)
        case ("rbox_resolution", .float(let v)): nextSpec.rboxResolution = Int(clampingRounded: v, to: 1...16)
        case ("satin_tube_radius", .float(let v)): nextSpec.satinTubeRadius = min(max(v, 0.01), 100.0)
        case ("satin_tube_height", .float(let v)): nextSpec.satinTubeHeight = min(max(v, 0.01), 100.0)
        case ("satin_tube_start", .float(let v)): nextSpec.satinTubeStartAngle = min(max(v, 0), 360)
        case ("satin_tube_end", .float(let v)): nextSpec.satinTubeEndAngle = min(max(v, 0), 360)
        case ("satin_tube_angular_res", .float(let v)): nextSpec.satinTubeAngularRes = Int(clampingRounded: v, to: 3...256)
        case ("satin_tube_vertical_res", .float(let v)): nextSpec.satinTubeVerticalRes = Int(clampingRounded: v, to: 1...128)
        case ("arc_inner_radius", .float(let v)): nextSpec.arcInnerRadius = min(max(v, 0), 100.0)
        case ("arc_outer_radius", .float(let v)): nextSpec.arcOuterRadius = min(max(v, 0.01), 100.0)
        case ("arc_start_angle", .float(let v)): nextSpec.arcStartAngle = min(max(v, 0), 360)
        case ("arc_end_angle", .float(let v)): nextSpec.arcEndAngle = min(max(v, 0), 360)
        case ("arc_angular_res", .float(let v)): nextSpec.arcAngularRes = Int(clampingRounded: v, to: 3...256)
        case ("arc_radial_res", .float(let v)): nextSpec.arcRadialRes = Int(clampingRounded: v, to: 1...64)
        case ("squircle_size", .float(let v)): nextSpec.squircleSize = min(max(v, 0.01), 100.0)
        case ("squircle_power", .float(let v)): nextSpec.squirclePower = min(max(v, 0.5), 24.0)
        case ("squircle_angular_res", .float(let v)): nextSpec.squircleAngularRes = Int(clampingRounded: v, to: 8...256)
        case ("squircle_radial_res", .float(let v)): nextSpec.squircleRadialRes = Int(clampingRounded: v, to: 1...64)
        case ("param_surface", .string(let s)):
            if let k = ProceduralMeshBuilder.ParametricSurfaceKind.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                nextSpec.parametricSurface = k
            }
        case ("param_scale", .float(let v)): nextSpec.paramScale = min(max(v, 0.05), 20.0)
        case ("param_u_segments", .float(let v)): nextSpec.paramUSegments = Int(clampingRounded: v, to: 8...160)
        case ("param_v_segments", .float(let v)): nextSpec.paramVSegments = Int(clampingRounded: v, to: 8...160)
        case ("param_twist", .float(let v)): nextSpec.paramTwist = min(max(v, 0.1), 8.0)
        case ("param_a", .float(let v)): nextSpec.paramA = min(max(v, 0.1), 4.0)
        case ("param_b", .float(let v)): nextSpec.paramB = min(max(v, 0.05), 2.0)
        case ("super_preset", .string(let s)):
            if let p = ProceduralMeshBuilder.SupershapePreset.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) {
                ProceduralMeshBuilder.applySupershapePreset(p, to: &nextSpec)
            }
        case ("super_radius", .float(let v)): nextSpec.superRadius = min(max(v, 0.05), 20.0)
        case ("super_segments", .float(let v)): nextSpec.superSegments = Int(clampingRounded: v, to: 12...144)
        case ("super_m1", .float(let v)): nextSpec.superM1 = min(max(v, 0), 24); nextSpec.superPreset = .custom
        case ("super_n1", .float(let v)): nextSpec.superN1 = min(max(v, 0.05), 20); nextSpec.superPreset = .custom
        case ("super_n2", .float(let v)): nextSpec.superN2 = min(max(v, 0.05), 20); nextSpec.superPreset = .custom
        case ("super_n3", .float(let v)): nextSpec.superN3 = min(max(v, 0.05), 20); nextSpec.superPreset = .custom
        case ("super_m2", .float(let v)): nextSpec.superM2 = min(max(v, 0), 24); nextSpec.superPreset = .custom
        case ("super_n4", .float(let v)): nextSpec.superN4 = min(max(v, 0.05), 20); nextSpec.superPreset = .custom
        case ("super_n5", .float(let v)): nextSpec.superN5 = min(max(v, 0.05), 20); nextSpec.superPreset = .custom
        case ("super_n6", .float(let v)): nextSpec.superN6 = min(max(v, 0.05), 20); nextSpec.superPreset = .custom
        default:
            handledGeometry = false
        }

        if handledGeometry {
            if nextSpec != meshSpec {
                meshSpec = nextSpec
                replaceScene(ProceduralMeshBuilder.build(nextSpec))
            }
            return
        }

        super.setParam(name, value)
    }
}
