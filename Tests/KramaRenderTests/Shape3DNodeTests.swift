import Foundation
import KramaCore
import KramaRender
import Metal
import simd
import Testing

@MainActor
@Test func shape3DNodeGeneratesAndRendersAllEightPrimitivesWithNormalsTopologyAndTransforms() throws {
    let context = try RenderContext()
    let node = try Shape3DNode(id: NodeID(), context: context)

    func renderAndCountNonBgPixels() throws -> Int {
        let cmd = try #require(context.queue.makeCommandBuffer())
        node.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        let tex = try #require(node.outputTexture)
        var bytes = [UInt8](repeating: 0, count: tex.width * tex.height * 4)
        tex.getBytes(&bytes, bytesPerRow: tex.width * 4, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
        // Default clear color is #12151C (B=28, G=21, R=18). Count pixels differing significantly.
        var lit = 0
        for idx in stride(from: 0, to: bytes.count, by: 4) {
            let dr = abs(Int(bytes[idx + 2]) - 18)
            let dg = abs(Int(bytes[idx + 1]) - 21)
            let db = abs(Int(bytes[idx]) - 28)
            if dr + dg + db > 40 { lit += 1 }
        }
        return lit
    }

    node.setPixelSize(width: 128, height: 128)
    node.setParam("show_grid", .bool(false))
    node.setParam("show_axes", .bool(false))

    // 1. Default Box (1x1x1, 1x1x1 segments -> 12 triangles, exact bounds [-0.5, 0.5])
    #expect(node.scene.triangleCount == 12)
    #expect(simd_distance(node.scene.minBounds, SIMD3(-0.5, -0.5, -0.5)) < 1e-4)
    #expect(simd_distance(node.scene.maxBounds, SIMD3(0.5, 0.5, 0.5)) < 1e-4)
    #expect(Set(node.paramSpecs.map(\.name)).contains("size_w"))
    #expect(Set(node.paramSpecs.map(\.name)).contains("seg_x"))
    #expect(try renderAndCountNonBgPixels() > 500)

    // Box subdivisions increase triangle count: 2x3x4 -> 2*(2*3 + 2*4 + 3*4)*2 = 104 tris
    node.setParam("seg_x", .float(2))
    node.setParam("seg_y", .float(3))
    node.setParam("seg_z", .float(4))
    #expect(node.scene.triangleCount == 104)

    // Matrix-only transform updates worldBoundingBox without rebuilding mesh vertex count
    let vertsBefore = node.scene.vertexCount
    node.setParam("pos_x", .float(5.0))
    node.setParam("scale_y", .float(3.0))
    #expect(node.scene.vertexCount == vertsBefore)
    let wb = node.worldBoundingBox()
    #expect(abs(wb.min.x - 4.5) < 1e-3 && abs(wb.max.x - 5.5) < 1e-3)
    #expect(abs(wb.min.y - (-1.5)) < 1e-3 && abs(wb.max.y - 1.5) < 1e-3)
    node.setParam("pos_x", .float(0.0))
    node.setParam("scale_y", .float(1.0))

    // 2. Sphere (Icosphere default detail 3 -> 20 * 4^3 = 1280 tris; switching to UV switches detail to 32)
    node.setParam("shape", .string("Sphere"))
    let sphereSpecs = Set(node.paramSpecs.map(\.name))
    #expect(sphereSpecs.contains("sphere_type") && sphereSpecs.contains("radius") && sphereSpecs.contains("detail"))
    #expect(!sphereSpecs.contains("size_w"))
    #expect(node.scene.triangleCount == 1280)
    #expect(node.paramValue("detail") == .float(3))

    node.setParam("sphere_type", .string("UV"))
    #expect(node.paramValue("detail") == .float(32))
    #expect(node.scene.triangleCount > 800)

    // Flat normals unshares vertices (vertexCount == indices.count)
    node.setParam("normals", .string("Flat"))
    #expect(node.scene.vertexCount == node.scene.indices.count)
    node.setParam("normals", .string("Smooth"))

    // Flip normals negates vertex normals and reverses winding
    let nBefore = node.scene.vertices[0].normal
    let i1Before = node.scene.indices[1]
    let i2Before = node.scene.indices[2]
    node.setParam("flip_normals", .bool(true))
    let nAfter = node.scene.vertices[0].normal
    #expect(abs(nBefore.x + nAfter.x) < 1e-4 && abs(nBefore.y + nAfter.y) < 1e-4 && abs(nBefore.z + nAfter.z) < 1e-4)
    #expect(node.scene.indices[1] == i2Before && node.scene.indices[2] == i1Before)
    node.setParam("flip_normals", .bool(false))

    // Topology (Triangles, Quads, Points) & Viewport (Solid, Wireframe, Solid + Wireframe) render cleanly
    #expect(Set(node.paramSpecs.map(\.name)).contains("viewport"))
    node.setParam("topology", .string("Quads"))
    node.setParam("viewport", .string("Wireframe"))
    #expect(try renderAndCountNonBgPixels() > 50)
    node.setParam("viewport", .string("Solid + Wireframe"))
    #expect(try renderAndCountNonBgPixels() > 500)
    node.setParam("topology", .string("Points"))
    #expect(try renderAndCountNonBgPixels() > 50)
    node.setParam("topology", .string("Triangles"))
    node.setParam("viewport", .string("Solid"))

    // Verify outward CCW triangle winding matches vertex normals across all 8 shapes
    for shapeKind in ProceduralMeshBuilder.ShapeKind.allCases {
        var spec = ProceduralMeshBuilder.Spec()
        spec.shape = shapeKind
        let mesh = ProceduralMeshBuilder.build(spec)
        #expect(!mesh.indices.isEmpty)
        var i = 0
        while i + 2 < mesh.indices.count {
            let v0 = mesh.vertices[Int(mesh.indices[i])]
            let v1 = mesh.vertices[Int(mesh.indices[i + 1])]
            let v2 = mesh.vertices[Int(mesh.indices[i + 2])]
            let p0 = SIMD3<Float>(v0.position.x, v0.position.y, v0.position.z)
            let p1 = SIMD3<Float>(v1.position.x, v1.position.y, v1.position.z)
            let p2 = SIMD3<Float>(v2.position.x, v2.position.y, v2.position.z)
            let faceN = simd_cross(p1 - p0, p2 - p0)
            if simd_length(faceN) > 1e-6 {
                let vn = SIMD3<Float>(v0.normal.x, v0.normal.y, v0.normal.z)
                #expect(simd_dot(faceN, vn) > 0, "CCW winding mismatch on \(shapeKind.rawValue)")
            }
            i += 3
        }
    }

    // 3. Plane (XY, XZ, YZ orientations + grid segments)
    node.setParam("shape", .string("Plane"))
    node.setParam("plane_seg_x", .float(4))
    node.setParam("plane_seg_y", .float(5))
    #expect(node.scene.triangleCount == 4 * 5 * 2)
    // Default XZ: Y == 0 everywhere, normal +Y
    #expect(abs(node.scene.minBounds.y) < 1e-5 && abs(node.scene.maxBounds.y) < 1e-5)
    #expect(node.scene.vertices[0].normal.y > 0.99)
    node.setParam("orientation", .string("XY"))
    #expect(abs(node.scene.minBounds.z) < 1e-5 && abs(node.scene.maxBounds.z) < 1e-5)
    #expect(node.scene.vertices[0].normal.z > 0.99)
    node.setParam("orientation", .string("YZ"))
    #expect(abs(node.scene.minBounds.x) < 1e-5 && abs(node.scene.maxBounds.x) < 1e-5)
    #expect(node.scene.vertices[0].normal.x > 0.99)

    // 4. Cylinder (capped vs open tube)
    node.setParam("shape", .string("Cylinder"))
    let cappedTris = node.scene.triangleCount
    node.setParam("cyl_capped", .bool(false))
    #expect(node.scene.triangleCount < cappedTris)
    node.setParam("cyl_capped", .bool(true))

    // 5. Cone (4 segments -> square pyramid)
    node.setParam("shape", .string("Cone"))
    node.setParam("cone_radial_segments", .float(4))
    #expect(node.scene.triangleCount == 12) // 4 side quads (8 tris) + 4 bottom cap fan tris

    // 6. Torus
    node.setParam("shape", .string("Torus"))
    #expect(node.scene.triangleCount == 24 * 48 * 2)
    #expect(abs(node.scene.maxBounds.x - 0.65) < 0.02)

    // 7. Capsule (radius 0.25, length 0.5 -> total height 1.0 -> y in [-0.5, 0.5])
    node.setParam("shape", .string("Capsule"))
    #expect(abs(node.scene.maxBounds.y - 0.5) < 0.01)
    #expect(abs(node.scene.minBounds.y - (-0.5)) < 0.01)

    // 8. Polyhedron: all 4 Platonic solids + geodesic subdivision
    node.setParam("shape", .string("Polyhedron"))
    node.setParam("solid", .string("Tetrahedron"))
    #expect(node.scene.triangleCount == 4)
    node.setParam("solid", .string("Octahedron"))
    #expect(node.scene.triangleCount == 8)
    node.setParam("solid", .string("Dodecahedron"))
    #expect(node.scene.triangleCount == 36) // 12 pentagons * 3 triangles each
    node.setParam("solid", .string("Icosahedron"))
    #expect(node.scene.triangleCount == 20)
    node.setParam("subdivisions", .float(2))
    #expect(node.scene.triangleCount == 20 * 16)

    // Patchbay Spatial category & Pipe parser integration
    #expect(Theme.PatchbayNodeCategory.category(forKind: "shape3d") == .spatial)
    #expect(Theme.PatchbayNodeCategory.spatial.menuKinds.contains("shape3d"))
    let plan = try PipeParser.parse("shape3d:torus |> output:")
    #expect(plan.stages.count == 2)
    #expect(plan.stages[0].kind == .shape3d)
}
