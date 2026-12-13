import Foundation
import KramaCore
import Metal
import simd
import Testing
@testable import KramaRender

@MainActor
@Test func model3DLoadsAndRendersASCIIAndBinarySTL() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-stl-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let asciiURL = dir.appendingPathComponent("tri.stl")
    let asciiSTL = """
    solid tri
      facet normal 0 0 0
        outer loop
          vertex -1 -1 0
          vertex 1 -1 0
          vertex 0 1 0
        endloop
      endfacet
    endsolid tri
    """
    try asciiSTL.write(to: asciiURL, atomically: true, encoding: .utf8)

    let context = try RenderContext()
    let asciiScene = try Model3DLoader.load(url: asciiURL, device: context.device)
    #expect(asciiScene.formatLabel == "STL")
    #expect(asciiScene.triangleCount == 1)
    #expect(abs(asciiScene.vertices[0].normal.z - 1.0) < 0.01)

    // Binary STL: 80-byte header + uint32 count (1) + 50-byte triangle
    var bin = Data(repeating: 0, count: 80)
    var triCount: UInt32 = 1
    withUnsafeBytes(of: &triCount) { bin.append(contentsOf: $0) }
    let floats: [Float] = [
        0, 0, 1,
        -1, -1, 0,
        1, -1, 0,
        0, 1, 0,
    ]
    for f in floats {
        var bits = f.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { bin.append(contentsOf: $0) }
    }
    bin.append(contentsOf: [0, 0])  // attribute byte count
    let binURL = dir.appendingPathComponent("tri-bin.stl")
    try bin.write(to: binURL)

    let node = try Model3DNode(id: NodeID(), url: binURL, context: context)
    node.setPixelSize(width: 256, height: 256)
    node.setParam("background", .string("#000000"))
    node.setParam("base_color", .string("#FF6622"))
    node.setParam("instance_count", .float(4))

    let cmd = try #require(context.queue.makeCommandBuffer())
    node.render(cmd)
    cmd.commit()
    cmd.waitUntilCompleted()

    let tex = try #require(node.outputTexture)
    #expect(tex.width == 256 && tex.height == 256)
    #expect(hasNonBlackPixels(tex))
}

@MainActor
@Test func model3DLoadsPLYWithVertexColorsAndPointCloudFallback() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-ply-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // ASCII quad with uchar RGB vertex colors (triangulates to 2 triangles)
    let plyURL = dir.appendingPathComponent("quad.ply")
    let plyASCII = """
    ply
    format ascii 1.0
    element vertex 4
    property float x
    property float y
    property float z
    property uchar red
    property uchar green
    property uchar blue
    element face 1
    property list uchar int vertex_indices
    end_header
    -1 -1 0 255 0 0
    1 -1 0 0 255 0
    1 1 0 0 0 255
    -1 1 0 255 255 0
    4 0 1 2 3
    """
    try plyASCII.write(to: plyURL, atomically: true, encoding: .utf8)

    let context = try RenderContext()
    let scene = try Model3DLoader.load(url: plyURL, device: context.device)
    #expect(scene.formatLabel == "PLY")
    #expect(scene.vertexCount == 4)
    #expect(scene.triangleCount == 2)
    #expect(scene.vertices[0].normal.w > 0.5)
    #expect(abs(scene.vertices[0].color.x - 1.0) < 0.01)

    // Binary little-endian faceless point-cloud PLY
    let header = """
    ply
    format binary_little_endian 1.0
    element vertex 2
    property float x
    property float y
    property float z
    end_header\n
    """
    var binPLY = Data(header.utf8)
    for f: Float in [-0.5, 0, 0, 0.5, 0, 0] {
        var bits = f.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { binPLY.append(contentsOf: $0) }
    }
    let cloudURL = dir.appendingPathComponent("cloud.ply")
    try binPLY.write(to: cloudURL)
    let cloudScene = try Model3DLoader.load(url: cloudURL, device: context.device)
    #expect(cloudScene.triangleCount == 2)
}

@MainActor
@Test func model3DLoadsGLBAndOBJAndSupportsTextureChannelsAndPasses() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-glb-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // Minimal valid GLB with 1 triangle + PBR material
    var binBuf = Data()
    for f: Float in [0, 0.8, 0, -0.8, -0.6, 0, 0.8, -0.6, 0] {
        var bits = f.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { binBuf.append(contentsOf: $0) }
    }
    for idx: UInt16 in [0, 1, 2] {
        var le = idx.littleEndian
        withUnsafeBytes(of: &le) { binBuf.append(contentsOf: $0) }
    }
    while binBuf.count % 4 != 0 { binBuf.append(0) }

    let gltfJSON: [String: Any] = [
        "asset": ["version": "2.0"],
        "scene": 0,
        "scenes": [["nodes": [0]]],
        "nodes": [["mesh": 0]],
        "meshes": [[
            "primitives": [[
                "attributes": ["POSITION": 0],
                "indices": 1,
                "material": 0,
            ]],
        ]],
        "materials": [[
            "name": "Chrome",
            "pbrMetallicRoughness": [
                "baseColorFactor": [0.9, 0.4, 0.2, 1.0],
                "metallicFactor": 0.8,
                "roughnessFactor": 0.2,
            ],
        ]],
        "buffers": [["byteLength": binBuf.count]],
        "bufferViews": [
            ["buffer": 0, "byteOffset": 0, "byteLength": 36],
            ["buffer": 0, "byteOffset": 36, "byteLength": 6],
        ],
        "accessors": [
            ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"],
            ["bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR"],
        ],
    ]
    var jsonData = try JSONSerialization.data(withJSONObject: gltfJSON)
    while jsonData.count % 4 != 0 { jsonData.append(0x20) }

    let totalLen = UInt32(12 + 8 + jsonData.count + 8 + binBuf.count)
    var glb = Data()
    func appendLE(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { glb.append(contentsOf: $0) }
    }
    appendLE(0x46546C67)  // "glTF"
    appendLE(2)
    appendLE(totalLen)
    appendLE(UInt32(jsonData.count))
    appendLE(0x4E4F534A)  // "JSON"
    glb.append(jsonData)
    appendLE(UInt32(binBuf.count))
    appendLE(0x004E4942)  // "BIN\0"
    glb.append(binBuf)

    let glbURL = dir.appendingPathComponent("chrome.glb")
    try glb.write(to: glbURL)

    let context = try RenderContext()
    let node = try Model3DNode(id: NodeID(), url: glbURL, context: context)
    #expect(node.scene.formatLabel == "GLB")
    #expect(node.scene.triangleCount == 1)
    #expect(node.scene.materials[0].metallicFactor > 0.7)

    // Wire a live baseColor texture and test debug pass + orbit/zoom
    let liveTex = try context.makeTarget(width: 8, height: 8)
    node.setInputs(["baseColor": liveTex])
    node.orbitBy(deltaYaw: 15, deltaPitch: -5)
    node.zoomBy(delta: -0.1)
    node.setParam("render_pass", .string("normals"))
    node.setPixelSize(width: 128, height: 128)
    let cmd = try #require(context.queue.makeCommandBuffer())
    node.render(cmd)
    cmd.commit()
    cmd.waitUntilCompleted()
    #expect(node.outputTexture != nil)

    // OBJ via ModelIO
    let objURL = dir.appendingPathComponent("tri.obj")
    try "v 0 1 0\nv -1 -1 0\nv 1 -1 0\nf 1 2 3\n".write(to: objURL, atomically: true, encoding: .utf8)
    let objScene = try Model3DLoader.load(url: objURL, device: context.device)
    #expect(objScene.triangleCount == 1)

    // Core Vault + Pipe + Category integration
    #expect(VaultStore.classifyKind(fileName: "scan.ply", ext: "ply") == .model)
    #expect(VaultStore.classifyKind(fileName: "part.stl", ext: "stl") == .model)
    #expect(Theme.PatchbayNodeCategory.category(forKind: "model") == .spatial)
    let plan = try PipeParser.parse("model:scan.ply |> output:")
    #expect(plan.stages.count == 2)
    #expect(plan.stages[0].kind == .model)

    // Stage settings live in Settings ([stage3d]), not Model3DNode's Inspector paramSpecs,
    // and instancing params are deferred to a dedicated InstanceNode.
    let specNames = Set(node.paramSpecs.map(\.name))
    #expect(!node.paramSpecs.contains { $0.group == "Stage" })
    #expect(!specNames.contains("render_pass"))
    #expect(!specNames.contains("show_grid"))
    #expect(!specNames.contains("show_axes"))
    #expect(!specNames.contains("background"))
    #expect(!specNames.contains("instance_count"))
    #expect(!specNames.contains("instance_spread"))

    node.applyStageSettings(renderPass: "normals", showGrid: false, showAxes: true, background: "#202430")
    #expect(node.paramValue("render_pass") == .string("normals"))
    #expect(node.paramValue("show_grid") == .bool(false))
    #expect(node.paramValue("background") == .string("#202430"))

    var cfg = KramaConfig()
    cfg.stageRenderPass = "wireframe"
    cfg.stageShowGrid = false
    cfg.stageShowAxes = false
    cfg.stageBackground = "#1A1E28"
    let parsedCfg = try KramaConfig(toml: cfg.tomlText)
    #expect(parsedCfg.stageRenderPass == "wireframe")
    #expect(parsedCfg.stageShowGrid == false)
    #expect(parsedCfg.stageShowAxes == false)
    #expect(parsedCfg.stageBackground == "#1A1E28")
}

@MainActor
@Test func stage3DCameraPanClickPickingAndMarqueeMultiSelectionWork() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-stage-pick-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let objA = dir.appendingPathComponent("left.obj")
    let objB = dir.appendingPathComponent("right.obj")
    let cube = """
    v -1 -1 -1
    v 1 -1 -1
    v 1 1 -1
    v -1 1 -1
    v -1 -1 1
    v 1 -1 1
    v 1 1 1
    v -1 1 1
    f 1 2 3 4
    f 5 6 7 8
    f 1 2 6 5
    f 2 3 7 6
    f 3 4 8 7
    f 4 1 5 8
    """
    try cube.write(to: objA, atomically: true, encoding: .utf8)
    try cube.write(to: objB, atomically: true, encoding: .utf8)

    let context = try RenderContext()
    let mA = try Model3DNode(id: NodeID(), url: objA, context: context)
    let mB = try Model3DNode(id: NodeID(), url: objB, context: context)
    mA.setParam("pos_x", .float(-1.5))
    mB.setParam("pos_x", .float(1.5))
    let models = [mA, mB]

    // Verify Transform Inspector params exist and mutate world transform + bounds
    let transformSpecs = mA.paramSpecs.filter { $0.group == "Transform" }.map(\.name)
    #expect(transformSpecs == ["pos_x", "pos_y", "pos_z", "rot_x", "rot_y", "rot_z", "scale", "scale_x", "scale_y", "scale_z"])
    mA.rotateBy(deltaDegrees: SIMD3(0, 45, 0))
    mA.scaleUniformlyBy(factor: 1.5)
    #expect(mA.paramValue("rot_y") == .float(45))
    #expect(mA.paramValue("scale") == .float(1.5))
    mA.setParam("rot_y", .float(0))
    mA.setParam("scale", .float(1.0))

    var cam = Stage3DCamera()
    cam.yaw = 0; cam.pitch = 0; cam.distance = 6.0; cam.target = .zero
    let aspect: Float = 16.0 / 9.0

    // Click picking left vs right model
    let pA = try #require(cam.projectPoint(mA.worldPosition, aspect: aspect))
    let pB = try #require(cam.projectPoint(mB.worldPosition, aspect: aspect))
    #expect(Stage3DRenderer.pickModel(atNormalizedPoint: pA, models: models, camera: cam, aspect: aspect) == mA.id)
    #expect(Stage3DRenderer.pickModel(atNormalizedPoint: pB, models: models, camera: cam, aspect: aspect) == mB.id)
    #expect(Stage3DRenderer.pickModel(atNormalizedPoint: CGPoint(x: 0.02, y: 0.02), models: models, camera: cam, aspect: aspect) == nil)

    // Gizmo axis picking on Move, Scale, and Rotate tools (including center .free handle)
    let origin = try #require(Stage3DRenderer.gizmoOrigin(for: models, selectedIDs: Set([mA.id])))
    let selRad = Stage3DRenderer.gizmoSelectionRadius(for: models, selectedIDs: Set([mA.id]), origin: origin)
    let len = Stage3DRenderer.gizmoLength(origin: origin, selectedRadius: selRad, camera: cam)
    let xTip = try #require(cam.projectPoint(origin + SIMD3(len * 0.85, 0, 0), aspect: aspect))
    let centerPt = try #require(cam.projectPoint(origin, aspect: aspect))
    #expect(Stage3DRenderer.pickGizmoAxis(atNormalizedPoint: xTip, origin: origin, selectedRadius: selRad, mode: .move, camera: cam, aspect: aspect) == .x)
    #expect(Stage3DRenderer.pickGizmoAxis(atNormalizedPoint: xTip, origin: origin, selectedRadius: selRad, mode: .scale, camera: cam, aspect: aspect) == .x)
    #expect(Stage3DRenderer.pickGizmoAxis(atNormalizedPoint: centerPt, origin: origin, selectedRadius: selRad, mode: .move, camera: cam, aspect: aspect) == .free)
    let zRingPt = try #require(cam.projectPoint(origin + SIMD3(len * 0.92, 0, 0), aspect: aspect))
    #expect(Stage3DRenderer.pickGizmoAxis(atNormalizedPoint: zRingPt, origin: origin, selectedRadius: selRad, mode: .rotate, camera: cam, aspect: aspect) != nil)
    let rotDelta = Stage3DRenderer.rotateDragDegrees(
        axis: .z, origin: origin, atNormalizedPoint: zRingPt,
        deltaX: 0, deltaY: -20, viewportWidth: 1280, viewportHeight: 720, camera: cam
    )
    #expect(abs(rotDelta) > 1.0)

    // Marquee drag rect picking BOTH models at once, and a narrow rect picking only one
    let bothHits = Stage3DRenderer.modelsInMarquee(CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8), models: models, camera: cam, aspect: aspect)
    #expect(bothHits == Set([mA.id, mB.id]))
    let leftOnly = Stage3DRenderer.modelsInMarquee(CGRect(x: pA.x - 0.04, y: pA.y - 0.04, width: 0.08, height: 0.08), models: models, camera: cam, aspect: aspect)
    #expect(leftOnly == Set([mA.id]))

    // Pan + heavy orbit: analytical unprojectRay must pick accurately from any angle/pan offset
    let oldTarget = cam.target
    cam.panBy(deltaX: 80, deltaY: 40)
    #expect(simd_length(cam.target - oldTarget) > 0.05)
    for (yaw, pitch, panX, panY) in [(137.0, -42.0, 120.0, -70.0), (-215.0, 63.0, -180.0, 95.0), (45.0, 22.0, 40.0, -30.0)] {
        var c = Stage3DCamera()
        c.yaw = yaw; c.pitch = pitch; c.distance = 8.5
        c.panBy(deltaX: panX, deltaY: panY)
        if let pa = c.projectPoint(mA.worldPosition, aspect: aspect) {
            #expect(Stage3DRenderer.pickModel(atNormalizedPoint: pa, models: models, camera: c, aspect: aspect) == mA.id)
        }
        if let pb = c.projectPoint(mB.worldPosition, aspect: aspect) {
            #expect(Stage3DRenderer.pickModel(atNormalizedPoint: pb, models: models, camera: c, aspect: aspect) == mB.id)
        }
    }

    // Multi-model Stage3DRenderer GPU pixel-exact ID picking works at any orbit/pan angle + returns nil on empty space
    let renderer = try Stage3DRenderer(context: context)
    renderer.setPixelSize(width: 256, height: 144)
    for (yaw, pitch, panX, panY) in [(0.0, 0.0, 0.0, 0.0), (137.0, -42.0, 120.0, -70.0), (-215.0, 63.0, -180.0, 95.0)] {
        var c = Stage3DCamera()
        c.yaw = yaw; c.pitch = pitch; c.distance = 8.5
        c.panBy(deltaX: panX, deltaY: panY)
        if let pa = c.projectPoint(mA.worldPosition, aspect: aspect) {
            #expect(renderer.pickModelOnGPU(atNormalizedPoint: pa, models: models, camera: c, aspect: aspect) == mA.id)
        }
        if let pb = c.projectPoint(mB.worldPosition, aspect: aspect) {
            #expect(renderer.pickModelOnGPU(atNormalizedPoint: pb, models: models, camera: c, aspect: aspect) == mB.id)
        }
    }
    #expect(renderer.pickModelOnGPU(atNormalizedPoint: CGPoint(x: 0.02, y: 0.02), models: models, camera: cam, aspect: aspect) == nil)

    // Verify sparse PLY point-cloud model alongside solid OBJ models is equally clickable (GPU + OBB fallback)
    let plyCloudURL = dir.appendingPathComponent("cloud.ply")
    let plyCloud = """
    ply
    format ascii 1.0
    element vertex 8
    property float x
    property float y
    property float z
    end_header
    -1 -1 -1
    1 -1 -1
    1 1 -1
    -1 1 -1
    -1 -1 1
    1 -1 1
    1 1 1
    -1 1 1
    """
    try plyCloud.write(to: plyCloudURL, atomically: true, encoding: .utf8)
    let mCloud = try Model3DNode(id: NodeID(), url: plyCloudURL, context: context)
    mCloud.setParam("pos_x", .float(0))
    let threeModels = [mA, mCloud, mB]
    var wideCam = Stage3DCamera()
    wideCam.yaw = 18; wideCam.pitch = 16; wideCam.distance = 8.0
    for m in threeModels {
        let pt = try #require(wideCam.projectPoint(m.worldPosition, aspect: aspect))
        #expect(renderer.pickModelOnGPU(atNormalizedPoint: pt, models: threeModels, camera: wideCam, aspect: aspect) == m.id)
    }

    // Renders into GPU texture for all 3 gizmo modes (.move, .rotate, .scale)
    // using real MTLBuffers (never hitting Metal's 4 KB setVertexBytes limit).
    for mode in [Stage3DGizmoMode.move, .rotate, .scale] {
        let cmd = try #require(context.queue.makeCommandBuffer())
        renderer.render(
            models: models,
            selectedIDs: Set([mA.id, mB.id]),
            primarySelectedID: mA.id,
            camera: cam,
            gizmoMode: mode,
            activeGizmoAxis: .x,
            renderPass: "lit",
            showGrid: true,
            showAxes: true,
            backgroundHex: "#000000",
            accentColor: RGBColor(r: 0.3, g: 0.65, b: 1.0),
            on: cmd
        )
        cmd.commit()
        cmd.waitUntilCompleted()
        #expect(cmd.status == .completed)
        let tex = try #require(renderer.outputTexture)
        #expect(hasNonBlackPixels(tex))
    }

    // Standalone pane render must NOT steal `needsStageRender` from the 3D Stage
    // (otherwise a 1 Hz MOD LFO only repaints on the 2 Hz background refresh and flips between 2 values).
    mA.setParam("rot_x", .float(33.5))
    #expect(mA.needsRender)
    #expect(mA.needsStageRender)
    mA.setPixelSize(width: 64, height: 64)
    let standaloneCmd = try #require(context.queue.makeCommandBuffer())
    mA.render(standaloneCmd)
    standaloneCmd.commit()
    standaloneCmd.waitUntilCompleted()
    #expect(!mA.needsRender)
    #expect(mA.needsStageRender)
    let stageCmd = try #require(context.queue.makeCommandBuffer())
    renderer.render(
        models: [mA],
        selectedIDs: Set([mA.id]),
        primarySelectedID: mA.id,
        camera: cam,
        gizmoMode: .none,
        activeGizmoAxis: nil,
        renderPass: "lit",
        showGrid: true,
        showAxes: true,
        backgroundHex: "#000000",
        accentColor: RGBColor(r: 0.3, g: 0.65, b: 1.0),
        on: stageCmd
    )
    stageCmd.commit()
    stageCmd.waitUntilCompleted()
    #expect(!mA.needsStageRender)

    // Calling setInputs([:]) with no wired inputs must NOT mark the model dirty (prevents 60 FPS idle GPU storm)
    mA.setInputs([:])
    #expect(!mA.needsRender)
    #expect(!mA.needsStageRender)
}

@MainActor
@Test func model3DIsolatedPreviewCentersDespiteTranslationAndLoadsUSDA() throws {
    let context = try RenderContext()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-usda-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // Write a self-contained USD ASCII triangle mesh with a UsdPreviewSurface material
    let usdaURL = dir.appendingPathComponent("quad.usda")
    let usda = """
    #usda 1.0
    (
        defaultPrim = "Root"
        upAxis = "Y"
    )
    def Xform "Root" {
        def Material "CopperMat" {
            token outputs:surface.connect = </Root/CopperMat/PBR.outputs:surface>
            def Shader "PBR" {
                uniform token info:id = "UsdPreviewSurface"
                color3f inputs:diffuseColor = (0.9, 0.4, 0.25)
                float inputs:metallic = 0.85
                float inputs:roughness = 0.18
                token outputs:surface
            }
        }
        def Mesh "Quad" (prepend apiSchemas = ["MaterialBindingAPI"]) {
            rel material:binding = </Root/CopperMat>
            int[] faceVertexCounts = [4]
            int[] faceVertexIndices = [0, 1, 2, 3]
            point3f[] points = [(-1, -1, 0), (1, -1, 0), (1, 1, 0), (-1, 1, 0)]
            texCoord2f[] primvars:st = [(0, 0.2), (1, 0.2), (1, 0.8), (0, 0.8)] (
                interpolation = "vertex"
            )
        }
    }
    """
    try usda.write(to: usdaURL, atomically: true, encoding: .utf8)

    let scene = try Model3DLoader.load(url: usdaURL, device: context.device)
    #expect(!scene.vertices.isEmpty)
    #expect(!scene.indices.isEmpty)
    #expect(scene.triangleCount >= 2)
    #expect(!scene.materials.isEmpty)
    let firstMat = scene.materials[0]
    #expect(abs(firstMat.baseColorFactor.x - 0.9) < 0.02)
    #expect(abs(firstMat.baseColorFactor.y - 0.4) < 0.02)
    #expect(abs(firstMat.baseColorFactor.z - 0.25) < 0.02)
    // USD bottom-left UV V is flipped to Metal top-left origin (0.2 -> 0.8)
    #expect(abs(scene.vertices[0].uv.y - 0.8) < 0.01)
    // IEC sRGB -> linear helper converts 0.5 sRGB to ~0.214 linear (prevents double-gamma washout)
    #expect(abs(RenderContext.srgbToLinear(0.5) - 0.21404) < 0.002)

    let node = try Model3DNode(id: NodeID(), url: usdaURL, context: context)
    node.setParam("pos_x", .float(5.0))
    node.setParam("rot_y", .float(20.0))
    node.setParam("scale", .float(1.2))
    node.setParam("show_grid", .bool(false))
    node.setParam("show_axes", .bool(false))

    let withTx = node.normalizedModelMatrix(includeTransform: true, includeTranslation: true)
    let noTx = node.normalizedModelMatrix(includeTransform: true, includeTranslation: false)
    let baseMat = node.normalizedModelMatrix(includeTransform: false)
    let noTxLen = simd_length(SIMD3(noTx.columns.0.x, noTx.columns.0.y, noTx.columns.0.z))
    let baseLen = simd_length(SIMD3(baseMat.columns.0.x, baseMat.columns.0.y, baseMat.columns.0.z))
    #expect(abs(withTx.columns.3.x - 5.0) < 1e-4)
    #expect(abs(noTx.columns.3.x) < 1e-4)
    #expect(abs(noTxLen - 1.2 * baseLen) < 1e-4)

    node.setPixelSize(width: 128, height: 128)
    let cmd = try #require(context.queue.makeCommandBuffer())
    node.render(cmd)
    cmd.commit()
    cmd.waitUntilCompleted()
    #expect(cmd.status == .completed)
    let tex = try #require(node.outputTexture)
    #expect(hasNonBlackPixels(tex))

    // If StandardShaderBall hero wrapper is present in workspace, verify full USD composition load
    let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    let repoHero = repoRoot.appendingPathComponent("Benchmarks/StandardShaderBall/shaderball_hero.usda")
    if FileManager.default.fileExists(atPath: repoHero.path) {
        let heroScene = try Model3DLoader.load(url: repoHero, device: context.device)
        #expect(heroScene.triangleCount > 60_000)
        #expect(!heroScene.materials.isEmpty)
        #expect(heroScene.materials.contains { $0.baseColorFactor.x > 0.85 && $0.baseColorFactor.y < 0.5 })
    }
}

@MainActor
@Test func importedPBRMetallicRoughnessAndWiredTextureFactorsReachSatinRenderer() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-pbr-sync-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    var binBuf = Data()
    for f: Float in [0, 0.8, 0, -0.8, -0.6, 0, 0.8, -0.6, 0] {
        var bits = f.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { binBuf.append(contentsOf: $0) }
    }
    for idx: UInt16 in [0, 1, 2] {
        var le = idx.littleEndian
        withUnsafeBytes(of: &le) { binBuf.append(contentsOf: $0) }
    }
    while binBuf.count % 4 != 0 { binBuf.append(0) }

    let gltfJSON: [String: Any] = [
        "asset": ["version": "2.0"],
        "scene": 0,
        "scenes": [["nodes": [0]]],
        "nodes": [["mesh": 0]],
        "meshes": [[
            "primitives": [[
                "attributes": ["POSITION": 0],
                "indices": 1,
                "material": 0,
            ]],
        ]],
        "materials": [[
            "name": "Gold",
            "pbrMetallicRoughness": [
                "baseColorFactor": [1.0, 1.0, 1.0, 1.0],
                "metallicFactor": 0.8,
                "roughnessFactor": 0.2,
            ],
        ]],
        "buffers": [["byteLength": binBuf.count]],
        "bufferViews": [
            ["buffer": 0, "byteOffset": 0, "byteLength": 36],
            ["buffer": 0, "byteOffset": 36, "byteLength": 6],
        ],
        "accessors": [
            ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"],
            ["bufferView": 1, "componentType": 5123, "count": 3, "type": "SCALAR"],
        ],
    ]
    var jsonData = try JSONSerialization.data(withJSONObject: gltfJSON)
    while jsonData.count % 4 != 0 { jsonData.append(0x20) }

    let totalLen = UInt32(12 + 8 + jsonData.count + 8 + binBuf.count)
    var glb = Data()
    func appendLE(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { glb.append(contentsOf: $0) }
    }
    appendLE(0x46546C67)
    appendLE(2)
    appendLE(totalLen)
    appendLE(UInt32(jsonData.count))
    appendLE(0x4E4F534A)
    glb.append(jsonData)
    appendLE(UInt32(binBuf.count))
    appendLE(0x004E4942)
    glb.append(binBuf)

    let glbURL = dir.appendingPathComponent("gold.glb")
    try glb.write(to: glbURL)

    let context = try RenderContext()
    let node = try Model3DNode(id: NodeID(), url: glbURL, context: context)
    node.setPixelSize(width: 64, height: 64)

    // 1. Imported metallic (0.8) and roughness (0.2) must reach PhysicalMaterial unchanged (#2, #11).
    do {
        let cmd = try #require(context.queue.makeCommandBuffer())
        node.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
    }
    let mats1 = context.sharedSatinPreviewRenderer.cachedMaterialsForTesting(nodeID: node.id)
    let pbr1 = try #require(mats1.first)
    #expect(abs(pbr1.metallic - 0.8) < 1e-4, "expected metallic 0.8, got \(pbr1.metallic)")
    #expect(abs(pbr1.roughness - 0.2) < 1e-4, "expected roughness 0.2, got \(pbr1.roughness)")

    // 2. Wiring an emissive map + baseColor map into Material3DNode must not wipe emissiveStrength (8) or tint (#1, #11).
    let liveMap = try context.makeTarget(width: 8, height: 8)
    let matNode = Material3DNode(id: NodeID(), context: context)
    matNode.setParam("base_color", .string("#3366CC"))
    matNode.setParam("emissive_color", .string("#FF7A1A"))
    matNode.setParam("emissive_strength", .float(8.0))
    matNode.setInputs(["baseColor": liveMap, "emissive": liveMap])
    node.materialOverride = matNode.descriptor
    node.markDirty()
    do {
        let cmd = try #require(context.queue.makeCommandBuffer())
        node.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
    }
    let pbr2 = try #require(context.sharedSatinPreviewRenderer.cachedMaterialsForTesting(nodeID: node.id).first)
    #expect(pbr2.emissiveColor.x > 7.5, "expected emissive x ~8.0, got \(pbr2.emissiveColor)")
    #expect(pbr2.emissiveColor.y > 1.2 && pbr2.emissiveColor.y < 2.5, "expected orange emissive y, got \(pbr2.emissiveColor)")
    #expect(pbr2.baseColor.x < 0.1 && pbr2.baseColor.z > 0.5, "expected tinted baseColor, got \(pbr2.baseColor)")

    // 3. Two preview nodes sharing `sharedSatinPreviewRenderer` must not evict each other (#4).
    let secondNode = try Shape3DNode(id: NodeID(), context: context)
    secondNode.setPixelSize(width: 64, height: 64)
    do {
        let cmd = try #require(context.queue.makeCommandBuffer())
        secondNode.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
    }
    #expect(!context.sharedSatinPreviewRenderer.cachedMaterialsForTesting(nodeID: node.id).isEmpty)
    #expect(!context.sharedSatinPreviewRenderer.cachedMaterialsForTesting(nodeID: secondNode.id).isEmpty)

    // 4. Render3DNode unlatches auxiliary AOVs when wires are removed (#3, #5) and syncs preview tone-mapping (#8).
    let render3D = Render3DNode(id: NodeID(), context: context)
    render3D.setParam("tonemapping", .string("AgX"))
    #expect(render3D.statusBadge?.contains("PBR 4×") == true)
    render3D.setWiredOutputPorts(["normal"])
    #expect(render3D.statusBadge?.contains("PBR MRT") == true)
    render3D.setWiredOutputPorts([])
    #expect(render3D.statusBadge?.contains("PBR 4×") == true)
    do {
        let cmd = try #require(context.queue.makeCommandBuffer())
        render3D.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
    }
    #expect(context.previewStageOptions.tonemapMode == .agx)
}

@MainActor
@Test func stage3DCameraViewProjectionMatchesSatinAtRollAndNearTopDown() throws {
    let context = try RenderContext()
    let aspect: Float = 16.0 / 9.0
    let testPoints: [SIMD3<Float>] = [
        SIMD3(1.2, 0.4, -0.7),
        SIMD3(-0.8, 1.5, 0.9),
        SIMD3(0.3, -1.1, 0.2),
    ]

    var rolledCam = Stage3DCamera()
    rolledCam.yaw = 25
    rolledCam.pitch = 18
    rolledCam.roll = 30
    rolledCam.distance = 4.0

    var nearTopCam = Stage3DCamera()
    nearTopCam.yaw = 90
    nearTopCam.pitch = 86
    nearTopCam.roll = 0
    nearTopCam.distance = 4.0

    for cam in [rolledCam, nearTopCam] {
        let overlayVP = cam.viewProjection(aspect: aspect, nearZ: cam.nearClip, farZ: cam.farClip)
        let satinVP = context.sharedSatinPreviewRenderer.satinViewProjectionMatrixForTesting(from: cam, aspect: aspect)

        for p in testPoints {
            let hp = SIMD4<Float>(p.x, p.y, p.z, 1.0)
            let cOverlay = overlayVP * hp
            let cSatin = satinVP * hp
            let ndcOverlay = SIMD2<Float>(cOverlay.x / cOverlay.w, cOverlay.y / cOverlay.w)
            let ndcSatin = SIMD2<Float>(cSatin.x / cSatin.w, cSatin.y / cSatin.w)
            #expect(simd_distance(ndcOverlay, ndcSatin) < 1e-4, "expected matching NDC at yaw=\(cam.yaw) pitch=\(cam.pitch) roll=\(cam.roll), got overlay=\(ndcOverlay) satin=\(ndcSatin)")
        }
    }
}

@MainActor
@Test func hostile3DModelInputsThrowOrStayWithinLimits() throws {
    let context = try RenderContext()
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-hostile-3d-\(UUID().uuidString)", isDirectory: true)
    let subDir = dir.appendingPathComponent("sub", isDirectory: true)
    try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    // Write a 12-byte dummy binary buffer (one VEC3 float) for glTF tests
    var oneVec3: [Float] = [0, 0, 0]
    let binData = Data(bytes: &oneVec3, count: 12)
    let binBase64 = binData.base64EncodedString()
    let dataURI = "data:application/octet-stream;base64,\(binBase64)"

    // 1. glTF embedded image with negative byteOffset (-4)
    let gltfNegImageURL = subDir.appendingPathComponent("neg_image.gltf")
    try """
    {
      "asset": { "version": "2.0" },
      "buffers": [{ "byteLength": 12, "uri": "\(dataURI)" }],
      "bufferViews": [
        { "buffer": 0, "byteOffset": -4, "byteLength": 8 },
        { "buffer": 0, "byteOffset": 0, "byteLength": 12 }
      ],
      "images": [{ "bufferView": 0, "mimeType": "image/png" }],
      "textures": [{ "source": 0 }],
      "materials": [{ "pbrMetallicRoughness": { "baseColorTexture": { "index": 0 } } }],
      "accessors": [{ "bufferView": 1, "componentType": 5126, "count": 1, "type": "VEC3" }],
      "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 }, "material": 0 }] }],
      "nodes": [{ "mesh": 0 }],
      "scenes": [{ "nodes": [0] }]
    }
    """.write(to: gltfNegImageURL, atomically: true, encoding: .utf8)

    // 2. glTF accessor with byteStride near Int.max
    let gltfHugeStrideURL = subDir.appendingPathComponent("huge_stride.gltf")
    try """
    {
      "asset": { "version": "2.0" },
      "buffers": [{ "byteLength": 12, "uri": "\(dataURI)" }],
      "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 12, "byteStride": \(Int.max - 8) }],
      "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }],
      "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }],
      "nodes": [{ "mesh": 0 }],
      "scenes": [{ "nodes": [0] }]
    }
    """.write(to: gltfHugeStrideURL, atomically: true, encoding: .utf8)

    // 3. glTF accessor with byteStride: 0 and count: 50_000_000 on a 12-byte buffer
    let gltfZeroStrideBombURL = subDir.appendingPathComponent("zero_stride_bomb.gltf")
    try """
    {
      "asset": { "version": "2.0" },
      "buffers": [{ "byteLength": 12, "uri": "\(dataURI)" }],
      "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 12, "byteStride": 0 }],
      "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 50000000, "type": "VEC3" }],
      "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }],
      "nodes": [{ "mesh": 0 }],
      "scenes": [{ "nodes": [0] }]
    }
    """.write(to: gltfZeroStrideBombURL, atomically: true, encoding: .utf8)

    // 4. glTF accessor with byteStride: 4 (< 12-byte VEC3 element size)
    let gltfUndersizedStrideURL = subDir.appendingPathComponent("small_stride.gltf")
    try """
    {
      "asset": { "version": "2.0" },
      "buffers": [{ "byteLength": 12, "uri": "\(dataURI)" }],
      "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 12, "byteStride": 4 }],
      "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }],
      "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }],
      "nodes": [{ "mesh": 0 }],
      "scenes": [{ "nodes": [0] }]
    }
    """.write(to: gltfUndersizedStrideURL, atomically: true, encoding: .utf8)

    // 5. glTF 40-level diamond shared-child DAG (children: [k+1, k+1])
    var threeVec3: [Float] = [0, 0, 0, 1, 0, 0, 0, 1, 0]
    let triData = Data(bytes: &threeVec3, count: 36)
    let triURI = "data:application/octet-stream;base64,\(triData.base64EncodedString())"
    var dagNodes: [String] = []
    for k in 0..<40 {
        dagNodes.append("{ \"children\": [\(k + 1), \(k + 1)] }")
    }
    dagNodes.append("{ \"mesh\": 0 }")
    let gltfDiamondURL = subDir.appendingPathComponent("diamond_dag.gltf")
    try """
    {
      "asset": { "version": "2.0" },
      "buffers": [{ "byteLength": 36, "uri": "\(triURI)" }],
      "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }],
      "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }],
      "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 } }] }],
      "nodes": [\(dagNodes.joined(separator: ","))],
      "scenes": [{ "nodes": [0] }]
    }
    """.write(to: gltfDiamondURL, atomically: true, encoding: .utf8)

    // 6. glTF path traversal texture URI (../outside.png)
    let outsidePNG = dir.appendingPathComponent("outside.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: outsidePNG)
    let gltfTraversalURL = subDir.appendingPathComponent("traversal.gltf")
    try """
    {
      "asset": { "version": "2.0" },
      "buffers": [{ "byteLength": 36, "uri": "\(triURI)" }],
      "bufferViews": [{ "buffer": 0, "byteOffset": 0, "byteLength": 36 }],
      "images": [{ "uri": "../outside.png" }],
      "textures": [{ "source": 0 }],
      "materials": [{ "pbrMetallicRoughness": { "baseColorTexture": { "index": 0 } } }],
      "accessors": [{ "bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3" }],
      "meshes": [{ "primitives": [{ "attributes": { "POSITION": 0 }, "material": 0 }] }],
      "nodes": [{ "mesh": 0 }],
      "scenes": [{ "nodes": [0] }]
    }
    """.write(to: gltfTraversalURL, atomically: true, encoding: .utf8)

    // 7. ASCII PLY with 1e300 face count in list property
    let plyHugeFloatURL = subDir.appendingPathComponent("huge_float.ply")
    try """
    ply
    format ascii 1.0
    element vertex 3
    property float x
    property float y
    property float z
    element face 1
    property list float int vertex_indices
    end_header
    0 0 0
    1 0 0
    0 1 0
    1e300 0 1 2
    """.write(to: plyHugeFloatURL, atomically: true, encoding: .utf8)

    // 8. Binary PLY claiming 50,000,000 vertices with 12-byte body
    let plyVertexBombURL = subDir.appendingPathComponent("vertex_bomb.ply")
    var plyBombData = Data("""
    ply
    format binary_little_endian 1.0
    element vertex 50000000
    property float x
    property float y
    property float z
    end_header\n
    """.utf8)
    plyBombData.append(binData)
    try plyBombData.write(to: plyVertexBombURL)

    // 9. Truncated binary PLY with list property where cursor cannot advance
    let plyTruncatedListURL = subDir.appendingPathComponent("truncated_list.ply")
    var plyTruncData = Data("""
    ply
    format binary_little_endian 1.0
    element vertex 3
    property float x
    property float y
    property float z
    element face 100
    property list uchar int vertex_indices
    end_header\n
    """.utf8)
    plyTruncData.append(triData)
    try plyTruncData.write(to: plyTruncatedListURL)

    // 10. STEP file with backwards parentheses `#1=A)(;`
    let stepBackwardsParensURL = subDir.appendingPathComponent("bad.step")
    try """
    ISO-10303-21;
    DATA;
    #1=A)(;
    ENDSEC;
    END-ISO-10303-21;
    """.write(to: stepBackwardsParensURL, atomically: true, encoding: .utf8)

    let hostileURLs: [URL] = [
        gltfNegImageURL,
        gltfHugeStrideURL,
        gltfZeroStrideBombURL,
        gltfUndersizedStrideURL,
        gltfDiamondURL,
        gltfTraversalURL,
        plyHugeFloatURL,
        plyVertexBombURL,
        plyTruncatedListURL,
        stepBackwardsParensURL,
    ]

    for url in hostileURLs {
        do {
            let scene = try Model3DLoader.load(url: url, device: context.device)
            #expect(scene.vertexCount <= 300_000, "hostile input \(url.lastPathComponent) exceeded safe vertex bound: \(scene.vertexCount)")
            if url == gltfTraversalURL {
                #expect(scene.materials.first?.baseColorMap == nil, "path traversal texture ../outside.png must be rejected")
            }
        } catch {
            // Throwing a clean LoaderError / Model3DError is expected for malformed inputs.
        }
    }
}

@MainActor
@Test func particles3DNodeSimulatesGPUKernelsAndRendersInSatinAndSpriteModes() throws {
    let context = try RenderContext()
    let particles = try Particles3DNode(id: NodeID(), context: context)
    particles.setPixelSize(width: 96, height: 96)
    particles.setParam("capacity", .float(1024))
    particles.setParam("birth_rate", .float(1200))
    particles.setParam("turbulence", .float(4.5))
    particles.setParam("vortex_strength", .float(2.0))
    particles.setParam("collider_kind", .string("Sphere"))
    particles.setParam("floor_collider", .bool(true))

    // 0. Default Points mode (neutral unstyled GPU points) + wired PointMaterialNode (`pointmat`)
    #expect(particles.renderMode == .points)
    let pointMat = PointMaterialNode(id: NodeID(), context: context)
    pointMat.setParam("shape", .string("Star"))
    pointMat.setParam("start_color", .string("#00F5D4FF"))
    pointMat.setParam("end_color", .string("#FF2A85FF"))
    pointMat.setParam("blend_mode", .string("Additive"))
    do {
        let pmCmd = try #require(context.queue.makeCommandBuffer())
        pointMat.render(pmCmd)
        pmCmd.commit()
        pmCmd.waitUntilCompleted()
        let pmTex = try #require(pointMat.outputTexture)
        #expect(hasNonBlackPixels(pmTex))
    }
    particles.pointMaterialOverride = pointMat.descriptor
    for _ in 0..<2 {
        particles.syncMasterClock(delta: 1.0 / 30.0, playing: true, resetRevision: 0)
        let cmd = try #require(context.queue.makeCommandBuffer())
        particles.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
    }
    let pointsOut = try #require(particles.outputTexture)
    #expect(hasNonBlackPixels(pointsOut))
    particles.pointMaterialOverride = nil

    // 1. Satin PBR Instanced Mesh mode + wired emitter_mesh surface emission
    particles.setParam("render_mode", .string("Mesh"))
    let emitterShape = try Shape3DNode(id: NodeID(), context: context)
    emitterShape.setParam("shape", .string("Torus"))
    particles.setGeometryInputs(["emitter_mesh": (emitterShape.outputGeometry, emitterShape.outputGeometryRevision)])
    #expect(particles.statusBadge?.contains("Mesh") == true)

    for _ in 0..<3 {
        particles.syncMasterClock(delta: 1.0 / 30.0, playing: true, resetRevision: 0)
        let cmd = try #require(context.queue.makeCommandBuffer())
        particles.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
    }
    let meshOut = try #require(particles.outputTexture)
    #expect(hasNonBlackPixels(meshOut))

    // 2. Sprite mode + Boids Flocking + 16-bit Radix Sort + Collider Wireframe overlay
    particles.setParam("render_mode", .string("Sprite"))
    particles.setParam("blend_mode", .string("Alpha"))
    particles.setParam("sort_particles", .bool(true))
    particles.setParam("flocking", .bool(true))
    particles.setParam("show_collider", .bool(true))
    for _ in 0..<2 {
        particles.syncMasterClock(delta: 1.0 / 30.0, playing: true, resetRevision: 0)
        let cmd = try #require(context.queue.makeCommandBuffer())
        particles.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
    }
    let spriteOut = try #require(particles.outputTexture)
    #expect(hasNonBlackPixels(spriteOut))

    // 3. Render3DNode rendering Particles3DNode with scene depth collision
    particles.setParam("render_mode", .string("Both"))
    let render3D = Render3DNode(id: NodeID(), context: context)
    render3D.setSceneContext(models: [particles, emitterShape], lights: [], lightRevision: 0, environment: nil, envRevision: 0)
    do {
        particles.syncMasterClock(delta: 1.0 / 30.0, playing: true, resetRevision: 0)
        let cmd = try #require(context.queue.makeCommandBuffer())
        render3D.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
    }
    let stageOut = try #require(render3D.outputTexture)
    #expect(hasNonBlackPixels(stageOut))
}

@MainActor
@Test func feedbackNodeAccumulatesDecaysTransformsAndClearsHistory() throws {
    let context = try RenderContext()
    let src = Shape2DNode(id: NodeID(), context: context)
    src.setParam("shape", .string("circle"))
    src.setParam("radius", .float(0.18))
    src.setParam("fill", .string("#FF6622FF"))
    let srcCmd = try #require(context.queue.makeCommandBuffer())
    src.render(srcCmd)
    srcCmd.commit()
    srcCmd.waitUntilCompleted()
    let srcTex = try #require(src.outputTexture)

    let fb = FeedbackNode(id: NodeID(), context: context)
    fb.setInputs(["in": srcTex])
    fb.setParam("decay", .float(0.92))
    fb.setParam("zoom", .float(1.06))
    fb.setParam("rotate", .float(4.0))
    fb.setParam("drift_x", .float(0.01))
    fb.setParam("hue_shift", .float(0.04))
    fb.setParam("blend", .string("Add"))

    func nonZeroPixelCount(_ tex: MTLTexture) -> Int {
        // rgba16Float -> 8 bytes/pixel (4x Float16)
        let bpp = 8
        var bytes = [UInt16](repeating: 0, count: tex.width * tex.height * 4)
        tex.getBytes(&bytes, bytesPerRow: tex.width * bpp, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
        var lit = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            if Float(Float16(bitPattern: bytes[i])) > 0.02
                || Float(Float16(bitPattern: bytes[i + 1])) > 0.02
                || Float(Float16(bitPattern: bytes[i + 2])) > 0.02 {
                lit += 1
            }
        }
        return lit
    }

    // Frame 1 (initial clear copies src)
    let cmd1 = try #require(context.queue.makeCommandBuffer())
    fb.render(cmd1)
    cmd1.commit()
    cmd1.waitUntilCompleted()
    let litFrame1 = nonZeroPixelCount(try #require(fb.outputTexture))
    #expect(litFrame1 > 0)

    // Subsequent frames zoom/rotate/drift and expand the accumulated trail
    for _ in 0..<5 {
        let cmd = try #require(context.queue.makeCommandBuffer())
        fb.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
    }
    let litFrame6 = nonZeroPixelCount(try #require(fb.outputTexture))
    #expect(litFrame6 > litFrame1, "Feedback zoom/rotate/drift should accumulate a wider trail over multiple frames")

    // Clear resets back to just the current source frame
    fb.setParam("clear", .bool(true))
    let cmdClear = try #require(context.queue.makeCommandBuffer())
    fb.render(cmdClear)
    cmdClear.commit()
    cmdClear.waitUntilCompleted()
    let litCleared = nonZeroPixelCount(try #require(fb.outputTexture))
    #expect(litCleared == litFrame1)
}

@MainActor
@Test func transform2DNodeAppliesAffineMatrixAndEdgeModes() throws {
    let context = try RenderContext()
    let src = Shape2DNode(id: NodeID(), context: context)
    src.setParam("shape", .string("circle"))
    src.setParam("radius", .float(0.2))
    src.setParam("fill_color", .string("#44CCFFFF"))
    let srcCmd = try #require(context.queue.makeCommandBuffer())
    src.render(srcCmd)
    srcCmd.commit()
    srcCmd.waitUntilCompleted()
    let srcTex = try #require(src.outputTexture)

    let xf = Transform2DNode(id: NodeID(), context: context)
    xf.setInputs(["in": srcTex])
    xf.setParam("scale", .float(0.35))
    xf.setParam("rotate", .float(25.0))
    xf.setParam("edge_mode", .string("Transparent"))

    func litCount(_ tex: MTLTexture) -> Int {
        var buf = [UInt16](repeating: 0, count: tex.width * tex.height * 4)
        tex.getBytes(&buf, bytesPerRow: tex.width * 8, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
        var n = 0
        for i in stride(from: 0, to: buf.count, by: 4) {
            if Float(Float16(bitPattern: buf[i + 2])) > 0.05 { n += 1 }
        }
        return n
    }

    let c1 = try #require(context.queue.makeCommandBuffer())
    xf.render(c1)
    c1.commit()
    c1.waitUntilCompleted()
    let litTransparent = litCount(try #require(xf.outputTexture))
    #expect(litTransparent > 0)

    // Tile repeats the shrunken shape across the frame, multiplying lit pixel coverage
    xf.setParam("edge_mode", .string("Tile"))
    let c2 = try #require(context.queue.makeCommandBuffer())
    xf.render(c2)
    c2.commit()
    c2.waitUntilCompleted()
    let litTiled = litCount(try #require(xf.outputTexture))
    #expect(litTiled > litTransparent * 3, "Tile mode should repeat the scaled shape across the frame")

    // Mirror & Clamp modes execute cleanly
    for mode in ["Mirror", "Clamp"] {
        xf.setParam("edge_mode", .string(mode))
        let cmd = try #require(context.queue.makeCommandBuffer())
        xf.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        #expect(cmd.status == .completed)
        #expect(litCount(try #require(xf.outputTexture)) > 0)
    }
}

@MainActor
@Test func levelNodeGradesInLinearHDRAndPreservesHighlights() throws {
    let context = try RenderContext()
    // Build a 4x4 rgba16Float HDR test texture with a bright value (2.0, 0.5, 0.25, 1.0)
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 4, height: 4, mipmapped: false)
    desc.usage = [.shaderRead]
    let hdrTex = try #require(context.device.makeTexture(descriptor: desc))
    var srcPixels = [UInt16](repeating: 0, count: 4 * 4 * 4)
    for i in stride(from: 0, to: srcPixels.count, by: 4) {
        srcPixels[i] = Float16(2.0).bitPattern
        srcPixels[i + 1] = Float16(0.5).bitPattern
        srcPixels[i + 2] = Float16(0.25).bitPattern
        srcPixels[i + 3] = Float16(1.0).bitPattern
    }
    hdrTex.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: &srcPixels, bytesPerRow: 4 * 8)

    let lvl = LevelNode(id: NodeID(), context: context)
    lvl.setInputs(["in": hdrTex])

    func readPixel(_ tex: MTLTexture) -> SIMD4<Float> {
        var px = [UInt16](repeating: 0, count: 4)
        tex.getBytes(&px, bytesPerRow: tex.width * 8, from: MTLRegionMake2D(1, 1, 1, 1), mipmapLevel: 0)
        return SIMD4(
            Float(Float16(bitPattern: px[0])),
            Float(Float16(bitPattern: px[1])),
            Float(Float16(bitPattern: px[2])),
            Float(Float16(bitPattern: px[3]))
        )
    }

    // 1. Neutral defaults preserve HDR > 1.0 without clipping
    let c1 = try #require(context.queue.makeCommandBuffer())
    lvl.render(c1)
    c1.commit()
    c1.waitUntilCompleted()
    let pNeutral = readPixel(try #require(lvl.outputTexture))
    #expect(abs(pNeutral.x - 2.0) < 0.02, "Neutral LevelNode must preserve HDR > 1.0 (got \(pNeutral.x))")
    #expect(abs(pNeutral.y - 0.5) < 0.01)

    // 2. Desaturation collapses RGB to equal linear luminance
    lvl.setParam("saturation", .float(0.0))
    let c2 = try #require(context.queue.makeCommandBuffer())
    lvl.render(c2)
    c2.commit()
    c2.waitUntilCompleted()
    let pGray = readPixel(try #require(lvl.outputTexture))
    #expect(abs(pGray.x - pGray.y) < 0.02 && abs(pGray.y - pGray.z) < 0.02)

    // 3. Hue rotation shifts red-dominant color toward green/blue
    lvl.setParam("saturation", .float(1.0))
    lvl.setParam("hue", .float(120.0))
    let c3 = try #require(context.queue.makeCommandBuffer())
    lvl.render(c3)
    c3.commit()
    c3.waitUntilCompleted()
    let pHue = readPixel(try #require(lvl.outputTexture))
    #expect(pHue.y > pHue.x, "120-degree hue shift should move red peak into green channel (got \(pHue))")

    // 4. Positive exposure boosts HDR further; clamp_output clamps to 1.0
    lvl.setParam("hue", .float(0.0))
    lvl.setParam("exposure", .float(1.0))
    let c4 = try #require(context.queue.makeCommandBuffer())
    lvl.render(c4)
    c4.commit()
    c4.waitUntilCompleted()
    let pBoost = readPixel(try #require(lvl.outputTexture))
    #expect(pBoost.x > pNeutral.x)

    lvl.setParam("clamp_output", .bool(true))
    let c5 = try #require(context.queue.makeCommandBuffer())
    lvl.render(c5)
    c5.commit()
    c5.waitUntilCompleted()
    let pClamped = readPixel(try #require(lvl.outputTexture))
    #expect(pClamped.x <= 1.001)
}

@MainActor
@Test func blurNodeAppliesMPSGaussianBlurAndSpreadsImpulse() throws {
    let context = try RenderContext()
    // Build a 64x64 texture with a single bright square impulse in the center
    let w = 64, h = 64
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
    desc.usage = [.shaderRead]
    let srcTex = try #require(context.device.makeTexture(descriptor: desc))
    var srcPixels = [UInt16](repeating: 0, count: w * h * 4)
    for y in 28..<36 {
        for x in 28..<36 {
            let idx = (y * w + x) * 4
            srcPixels[idx] = Float16(1.0).bitPattern
            srcPixels[idx + 1] = Float16(1.0).bitPattern
            srcPixels[idx + 2] = Float16(1.0).bitPattern
            srcPixels[idx + 3] = Float16(1.0).bitPattern
        }
    }
    srcTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &srcPixels, bytesPerRow: w * 8)

    let blur = BlurNode(id: NodeID(), context: context)
    blur.setInputs(["in": srcTex])

    func readRed(_ tex: MTLTexture, x: Int, y: Int) -> Float {
        // Copy private blur output into a shared readback buffer via blit
        let staged = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: tex.width, height: tex.height, mipmapped: false)
        staged.storageMode = .shared
        guard let dst = context.device.makeTexture(descriptor: staged),
              let cb = context.queue.makeCommandBuffer(),
              let blit = cb.makeBlitCommandEncoder() else { return 0 }
        blit.copy(from: tex, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: tex.width, height: tex.height, depth: 1),
                  to: dst, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        blit.endEncoding()
        cb.commit()
        cb.waitUntilCompleted()
        var px = [UInt16](repeating: 0, count: 4)
        dst.getBytes(&px, bytesPerRow: tex.width * 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return Float(Float16(bitPattern: px[0]))
    }

    // Radius 0 -> exact sharp passthrough (outside impulse is 0)
    blur.setParam("radius", .float(0.0))
    let c0 = try #require(context.queue.makeCommandBuffer())
    blur.render(c0)
    c0.commit()
    c0.waitUntilCompleted()
    let sharpTex = try #require(blur.outputTexture)
    #expect(readRed(sharpTex, x: 32, y: 32) > 0.95)
    #expect(readRed(sharpTex, x: 22, y: 32) < 0.01)

    // Radius 8 -> MPS Gaussian spreads energy smoothly to neighbors and lowers center peak
    blur.setParam("radius", .float(8.0))
    let c1 = try #require(context.queue.makeCommandBuffer())
    blur.render(c1)
    c1.commit()
    c1.waitUntilCompleted()
    let blurredTex = try #require(blur.outputTexture)
    let centerVal = readRed(blurredTex, x: 32, y: 32)
    let haloVal = readRed(blurredTex, x: 22, y: 32)
    #expect(centerVal > 0.05 && centerVal < 0.9, "Gaussian blur should soften impulse center (got \(centerVal))")
    #expect(haloVal > 0.02, "Gaussian blur should spread energy into surrounding halo (got \(haloVal))")
}

@MainActor
@Test func switchNodeRoutesSelectedBranchAndCrossfades() throws {
    let context = try RenderContext()
    let red = ColorNode(id: NodeID(), context: context)
    red.setParam("color", .string("#FF0000FF"))
    let blue = ColorNode(id: NodeID(), context: context)
    blue.setParam("color", .string("#0000FFFF"))
    do {
        let cb = try #require(context.queue.makeCommandBuffer())
        red.render(cb)
        blue.render(cb)
        cb.commit()
        cb.waitUntilCompleted()
    }
    let redTex = try #require(red.outputTexture)
    let blueTex = try #require(blue.outputTexture)

    let sw = SwitchNode(id: NodeID(), context: context)
    sw.setInputs(["in0": redTex, "in1": blueTex])

    // 1. Cut mode zero-copy passthrough
    sw.setParam("index", .float(0))
    let c0 = try #require(context.queue.makeCommandBuffer())
    sw.render(c0)
    c0.commit()
    c0.waitUntilCompleted()
    #expect(sw.outputTexture === redTex)

    sw.setParam("index", .float(1))
    let c1 = try #require(context.queue.makeCommandBuffer())
    sw.render(c1)
    c1.commit()
    c1.waitUntilCompleted()
    #expect(sw.outputTexture === blueTex)

    // 2. skip_unconnected wraps index 2 back to in0
    sw.setParam("skip_unconnected", .bool(true))
    sw.setParam("index", .float(2))
    let c2 = try #require(context.queue.makeCommandBuffer())
    sw.render(c2)
    c2.commit()
    c2.waitUntilCompleted()
    #expect(sw.outputTexture === redTex)

    // 3. Fractional crossfade mode blends 50/50 between red (in0) and blue (in1)
    sw.setParam("blend_between", .bool(true))
    sw.setParam("index", .float(0.5))
    let c3 = try #require(context.queue.makeCommandBuffer())
    sw.render(c3)
    c3.commit()
    c3.waitUntilCompleted()
    let mixTex = try #require(sw.outputTexture)
    #expect(mixTex !== redTex && mixTex !== blueTex)
    var px = [UInt16](repeating: 0, count: 4)
    mixTex.getBytes(&px, bytesPerRow: mixTex.width * 8, from: MTLRegionMake2D(1, 1, 1, 1), mipmapLevel: 0)
    let r = Float(Float16(bitPattern: px[0]))
    let b = Float(Float16(bitPattern: px[2]))
    #expect(abs(r - 0.5) < 0.05 && abs(b - 0.5) < 0.05)
}

@MainActor
@Test func displaceNodeWarpsUVsFromMapAndNoiseFallback() throws {
    let context = try RenderContext()
    // Source: left half red, right half blue
    let w = 64, h = 64
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
    desc.usage = [.shaderRead]
    let srcTex = try #require(context.device.makeTexture(descriptor: desc))
    var srcPx = [UInt16](repeating: 0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let i = (y * w + x) * 4
            let isRight = x >= w / 2
            srcPx[i] = Float16(isRight ? 0.0 : 1.0).bitPattern
            srcPx[i + 2] = Float16(isRight ? 1.0 : 0.0).bitPattern
            srcPx[i + 3] = Float16(1.0).bitPattern
        }
    }
    srcTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &srcPx, bytesPerRow: w * 8)

    // Constant displacement map: R = 1.0, G = 0.5 -> d.x = +1.0, d.y = 0.0
    let mapTex = try #require(context.device.makeTexture(descriptor: desc))
    var mapPx = [UInt16](repeating: 0, count: w * h * 4)
    for i in stride(from: 0, to: mapPx.count, by: 4) {
        mapPx[i] = Float16(1.0).bitPattern
        mapPx[i + 1] = Float16(0.5).bitPattern
        mapPx[i + 3] = Float16(1.0).bitPattern
    }
    mapTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &mapPx, bytesPerRow: w * 8)

    let disp = DisplaceNode(id: NodeID(), context: context)
    disp.setInputs(["in": srcTex, "map": mapTex])
    disp.setParam("amount", .float(0.35))
    disp.setParam("source_mode", .string("RG"))

    let c1 = try #require(context.queue.makeCommandBuffer())
    disp.render(c1)
    c1.commit()
    c1.waitUntilCompleted()
    let outTex = try #require(disp.outputTexture)
    // At x = 16 (u = 0.25), uv.x + 1.0 * 0.35 = 0.60 -> samples the right (blue) half!
    var px = [UInt16](repeating: 0, count: 4)
    outTex.getBytes(&px, bytesPerRow: w * 8, from: MTLRegionMake2D(16, 32, 1, 1), mipmapLevel: 0)
    let r = Float(Float16(bitPattern: px[0]))
    let b = Float(Float16(bitPattern: px[2]))
    #expect(b > 0.9 && r < 0.1, "Positive RG displacement should shift left pixels to sample right blue half (got r=\(r), b=\(b))")

    // Procedural noise fallback without map
    disp.setInputs(["in": srcTex])
    let c2 = try #require(context.queue.makeCommandBuffer())
    disp.render(c2)
    c2.commit()
    c2.waitUntilCompleted()
    #expect(c2.status == .completed)
}

@MainActor
@Test func audioBandsNodeComputesVDSPBandsAndDetectsOnsetBeats() throws {
    let context = try RenderContext()
    let node = AudioBandsNode(id: NodeID(), context: context)
    let dsp = node.dsp
    let sr = 48000.0
    let n = AudioBandsDSP.fftSize

    // 1. Feed silence frames to establish low flux baseline
    let silence = [Float](repeating: 0, count: n)
    for step in 0..<5 {
        dsp.analyze(samples: silence, sampleRate: sr, timestamp: Double(step) * 0.02, dt: 0.02)
    }

    // 2. Inject a strong 80 Hz bass transient (kick) -> should trigger onset beat + light up low & b1/b2
    var bassBurst = [Float](repeating: 0, count: n)
    for i in 0..<n {
        bassBurst[i] = Float(sin(2.0 * .pi * 80.0 * Double(i) / sr)) * 0.85
    }
    let kickSnap = dsp.analyze(samples: bassBurst, sampleRate: sr, timestamp: 0.50, dt: 0.02)
    #expect(kickSnap.beatPulse > 0.5, "Sudden bass transient should trigger spectral-flux onset")
    #expect(kickSnap.beatEnvelope > 0.9)
    #expect(kickSnap.low > 0.4, "80 Hz tone should light up low band (got \(kickSnap.low))")
    #expect(kickSnap.bands[1] > kickSnap.bands[7], "80 Hz tone should have much more energy in low band than high band")

    // 3. Step node with Test Beat mode and verify live GPU meter renders non-black pixels
    node.setParam("source", .string("Test Beat"))
    node.stepAnalysis(audioNode: nil, time: 1.0, dt: 1.0 / 60.0, bpm: 120.0)
    let cmd = try #require(context.queue.makeCommandBuffer())
    node.render(cmd)
    cmd.commit()
    cmd.waitUntilCompleted()
    #expect(hasNonBlackPixels(try #require(node.outputTexture)))
}

@MainActor
@Test func edgeNodeDetectsStepEdgesWithMPSImageSobel() throws {
    let context = try RenderContext()
    let w = 64, h = 64
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
    desc.usage = [.shaderRead]
    desc.storageMode = .shared
    let srcTex = try #require(context.device.makeTexture(descriptor: desc))

    // Left half black (0), right half white (1) -> sharp vertical edge at x = 32
    var srcPixels = [UInt16](repeating: 0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let v: Float = x >= 32 ? 1.0 : 0.0
            let idx = (y * w + x) * 4
            srcPixels[idx] = Float16(v).bitPattern
            srcPixels[idx + 1] = Float16(v).bitPattern
            srcPixels[idx + 2] = Float16(v).bitPattern
            srcPixels[idx + 3] = Float16(1.0).bitPattern
        }
    }
    srcTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &srcPixels, bytesPerRow: w * 8)

    let edge = EdgeNode(id: NodeID(), context: context)
    edge.setInputs(["in": srcTex])
    edge.setParam("gain", .float(1.5))
    edge.setParam("threshold", .float(0.05))
    edge.setParam("color", .string("#00FFFF"))

    let cmd = try #require(context.queue.makeCommandBuffer())
    edge.render(cmd)
    cmd.commit()
    cmd.waitUntilCompleted()

    let outTex = try #require(edge.outputTexture)
    func readRGBA(_ x: Int, _ y: Int) -> SIMD4<Float> {
        var px = [UInt16](repeating: 0, count: 4)
        outTex.getBytes(&px, bytesPerRow: w * 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return SIMD4<Float>(
            Float(Float16(bitPattern: px[0])),
            Float(Float16(bitPattern: px[1])),
            Float(Float16(bitPattern: px[2])),
            Float(Float16(bitPattern: px[3]))
        )
    }

    let flatLeft = readRGBA(10, 32)
    let flatRight = readRGBA(54, 32)
    let boundary = readRGBA(32, 32)
    #expect(flatLeft.y < 0.05 && flatRight.y < 0.05, "Flat regions should have near-zero Sobel response")
    #expect(boundary.y > 0.7 && boundary.z > 0.7 && boundary.x < 0.1, "Cyan-tinted vertical edge should glow brightly at x=32 (got \(boundary))")
}

@MainActor
@Test func keyNodePerformsChromaAndLumaKeyingAndBackgroundComposite() throws {
    let context = try RenderContext()
    let w = 32, h = 32
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
    desc.usage = [.shaderRead]
    desc.storageMode = .shared
    let fgTex = try #require(context.device.makeTexture(descriptor: desc))
    let bgTex = try #require(context.device.makeTexture(descriptor: desc))

    // Left half green screen (0, 1, 0), right half bright red subject (1, 0, 0)
    var fgPixels = [UInt16](repeating: 0, count: w * h * 4)
    var bgPixels = [UInt16](repeating: 0, count: w * h * 4)
    for y in 0..<h {
        for x in 0..<w {
            let idx = (y * w + x) * 4
            if x < 16 {
                fgPixels[idx] = Float16(0.0).bitPattern
                fgPixels[idx + 1] = Float16(1.0).bitPattern
                fgPixels[idx + 2] = Float16(0.0).bitPattern
                fgPixels[idx + 3] = Float16(1.0).bitPattern
            } else {
                fgPixels[idx] = Float16(1.0).bitPattern
                fgPixels[idx + 1] = Float16(0.0).bitPattern
                fgPixels[idx + 2] = Float16(0.0).bitPattern
                fgPixels[idx + 3] = Float16(1.0).bitPattern
            }
            // Solid blue background
            bgPixels[idx] = Float16(0.0).bitPattern
            bgPixels[idx + 1] = Float16(0.0).bitPattern
            bgPixels[idx + 2] = Float16(1.0).bitPattern
            bgPixels[idx + 3] = Float16(1.0).bitPattern
        }
    }
    fgTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &fgPixels, bytesPerRow: w * 8)
    bgTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &bgPixels, bytesPerRow: w * 8)

    let key = KeyNode(id: NodeID(), context: context)
    key.setInputs(["in": fgTex])
    key.setParam("mode", .string("Chroma"))
    key.setParam("key_color", .string("#00FF00"))
    key.setParam("threshold", .float(0.25))
    key.setParam("softness", .float(0.05))

    func renderAndSample(_ x: Int, _ y: Int) throws -> SIMD4<Float> {
        let cmd = try #require(context.queue.makeCommandBuffer())
        key.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        let outTex = try #require(key.outputTexture)
        var px = [UInt16](repeating: 0, count: 4)
        outTex.getBytes(&px, bytesPerRow: w * 8, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return SIMD4<Float>(
            Float(Float16(bitPattern: px[0])),
            Float(Float16(bitPattern: px[1])),
            Float(Float16(bitPattern: px[2])),
            Float(Float16(bitPattern: px[3]))
        )
    }

    // 1. Chroma key without bg: green left half becomes transparent (a ~ 0), red right half stays opaque red
    let greenKeyed = try renderAndSample(4, 16)
    let redKept = try renderAndSample(24, 16)
    #expect(greenKeyed.w < 0.05, "Green screen should key to alpha ~ 0 (got \(greenKeyed))")
    #expect(redKept.x > 0.9 && redKept.w > 0.95, "Red subject should remain opaque (got \(redKept))")

    // 2. Chroma key WITH blue bg: green left half shows blue bg, red right half stays red
    key.setInputs(["in": fgTex, "bg": bgTex])
    let bgExposed = try renderAndSample(4, 16)
    #expect(bgExposed.z > 0.9 && bgExposed.y < 0.05, "Keyed area should reveal blue background (got \(bgExposed))")

    // 3. Luma key: left half black (0), right half white (1)
    for y in 0..<h {
        for x in 0..<w {
            let idx = (y * w + x) * 4
            let v: Float = x < 16 ? 0.0 : 1.0
            fgPixels[idx] = Float16(v).bitPattern
            fgPixels[idx + 1] = Float16(v).bitPattern
            fgPixels[idx + 2] = Float16(v).bitPattern
            fgPixels[idx + 3] = Float16(1.0).bitPattern
        }
    }
    fgTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &fgPixels, bytesPerRow: w * 8)
    key.setInputs(["in": fgTex])
    key.setParam("mode", .string("Luma"))
    key.setParam("threshold", .float(0.3))
    key.setParam("softness", .float(0.05))
    let darkKeyed = try renderAndSample(4, 16)
    let brightKept = try renderAndSample(24, 16)
    #expect(darkKeyed.w < 0.05, "Black region should key out in Luma mode (got \(darkKeyed))")
    #expect(brightKept.w > 0.95 && brightKept.x > 0.95, "White region should remain in Luma mode (got \(brightKept))")
}

@MainActor
@Test func lutNodeParsesCubeFilesUploads3DTextureAndSamplesAccurately() throws {
    let context = try RenderContext()

    // 1. Write a real 2x2x2 .cube LUT that swaps Red <-> Blue (R fastest, then G, then B)
    let cubeText = """
    # Test RGB -> BGR channel-swap 3D LUT
    TITLE "SwapRB"
    DOMAIN_MIN 0.0 0.0 0.0
    DOMAIN_MAX 1.0 1.0 1.0
    LUT_3D_SIZE 2
    0.0 0.0 0.0
    0.0 0.0 1.0
    0.0 1.0 0.0
    0.0 1.0 1.0
    1.0 0.0 0.0
    1.0 0.0 1.0
    1.0 1.0 0.0
    1.0 1.0 1.0
    """
    let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("krama_test_swaprb_\(UUID().uuidString).cube")
    try cubeText.write(to: tmpURL, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: tmpURL) }

    // Input image: solid red (1.0, 0.25, 0.0, 1.0)
    let w = 16, h = 16
    let desc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: w, height: h, mipmapped: false)
    desc.usage = [.shaderRead]
    desc.storageMode = .shared
    let srcTex = try #require(context.device.makeTexture(descriptor: desc))
    var srcPixels = [UInt16](repeating: 0, count: w * h * 4)
    for i in 0..<(w * h) {
        srcPixels[i * 4 + 0] = Float16(1.0).bitPattern
        srcPixels[i * 4 + 1] = Float16(0.25).bitPattern
        srcPixels[i * 4 + 2] = Float16(0.0).bitPattern
        srcPixels[i * 4 + 3] = Float16(1.0).bitPattern
    }
    srcTex.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: &srcPixels, bytesPerRow: w * 8)

    let lut = LUTNode(id: NodeID(), context: context)
    lut.setInputs(["in": srcTex])
    lut.setParam("file", .string(tmpURL.path))
    lut.setParam("intensity", .float(1.0))

    func renderCenter() throws -> SIMD4<Float> {
        let cmd = try #require(context.queue.makeCommandBuffer())
        lut.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        let outTex = try #require(lut.outputTexture)
        var px = [UInt16](repeating: 0, count: 4)
        outTex.getBytes(&px, bytesPerRow: w * 8, from: MTLRegionMake2D(8, 8, 1, 1), mipmapLevel: 0)
        return SIMD4<Float>(
            Float(Float16(bitPattern: px[0])),
            Float(Float16(bitPattern: px[1])),
            Float(Float16(bitPattern: px[2])),
            Float(Float16(bitPattern: px[3]))
        )
    }

    // Full intensity: (1.0, 0.25, 0.0) -> swapped to (0.0, 0.25, 1.0)!
    let swapped = try renderCenter()
    #expect(swapped.x < 0.02 && abs(swapped.y - 0.25) < 0.02 && swapped.z > 0.98, "SwapRB .cube should map (1,0.25,0) -> (0,0.25,1) (got \(swapped))")
    #expect(lut.statusBadge == "SwapRB (2³)")

    // 50% intensity blends halfway: (0.5, 0.25, 0.5)
    lut.setParam("intensity", .float(0.5))
    let blended = try renderCenter()
    #expect(abs(blended.x - 0.5) < 0.02 && abs(blended.z - 0.5) < 0.02, "50% intensity should blend R and B to 0.5 (got \(blended))")

    // Built-in Noir B&W preset works with empty file path
    lut.setParam("file", .string(""))
    lut.setParam("preset", .string("Noir B&W"))
    lut.setParam("intensity", .float(1.0))
    let bw = try renderCenter()
    #expect(abs(bw.x - bw.y) < 0.01 && abs(bw.y - bw.z) < 0.01, "Noir B&W 3D LUT should output neutral grayscale (got \(bw))")
}

@MainActor
@Test func splatNodeLoads3DGSPLYAndReloadsViaFileParam() throws {
    let context = try RenderContext()

    // Minimal ASCII 3DGS .ply with SH DC color, logit opacity, and log scales
    let ply = """
    ply
    format ascii 1.0
    element vertex 3
    property float x
    property float y
    property float z
    property float f_dc_0
    property float f_dc_1
    property float f_dc_2
    property float opacity
    property float scale_0
    property float scale_1
    property float scale_2
    end_header
    -1.0 0.0 0.0 1.77 0.0 -1.77 4.0 -2.5 -2.5 -2.5
    1.0 0.0 0.0 -1.77 1.77 0.0 4.0 -2.5 -2.5 -2.5
    0.0 1.0 0.0 -1.77 0.0 1.77 4.0 -2.5 -2.5 -2.5
    """
    let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("krama_test_3dgs_\(UUID().uuidString).ply")
    try ply.write(to: tmpURL, atomically: true, encoding: .utf8)
    defer { try? FileManager.default.removeItem(at: tmpURL) }

    #expect(SplatNode.isGaussianSplatPLY(tmpURL))

    let node = try SplatNode(id: NodeID(), url: nil, context: context)
    #expect(node.splats.count == 2400) // procedural default

    node.setParam("file", .string(tmpURL.path))
    #expect(node.splats.count == 3)
    #expect(node.splats[0].color.x > 0.95 && node.splats[0].color.w > 0.95)
    #expect(node.statusBadge == "Splat · 3●")

    // Clearing file reverts cleanly to procedural cloud
    node.setParam("file", .string(""))
    #expect(node.splats.count == 2400)

    // Verify SplatNode renders directly into Stage3DRenderer (3D Stage viewport)
    let stage = try Stage3DRenderer(context: context)
    stage.setPixelSize(width: 256, height: 144)
    let cb = try #require(context.queue.makeCommandBuffer())
    stage.render(
        models: [],
        splats: [node],
        selectedIDs: [],
        primarySelectedID: nil,
        camera: Stage3DCamera(),
        renderPass: "lit",
        showGrid: false,
        showAxes: false,
        backgroundHex: "#000000",
        accentColor: RGBColor(r: 1, g: 0.5, b: 0, a: 1),
        on: cb
    )
    cb.commit()
    cb.waitUntilCompleted()
    #expect(hasNonBlackPixels(try #require(stage.outputTexture)), "SplatNode should render visible Gaussian splats into the 3D Stage viewport")

    // Verify Render3DNode renders a wired SplatNode directly
    let r3d = Render3DNode(id: NodeID(), context: context)
    r3d.setParam("studio_floor", .bool(false))
    r3d.setParam("background", .string("#000000FF"))
    r3d.setWiredSplat(node)
    let cb2 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()
    #expect(hasNonBlackPixels(try #require(r3d.outputTexture)), "Render3DNode should render a wired SplatNode")
}

@MainActor
@Test func render3DUpdatesLiveWhenCameraOrTurntableMoves() throws {
    let context = try RenderContext()
    let splat = try SplatNode(id: NodeID(), url: nil, context: context)
    let cam = Camera3DNode(id: NodeID(), context: context)
    let r3d = Render3DNode(id: NodeID(), context: context)
    r3d.setParam("studio_floor", .bool(false))
    r3d.setParam("background", .string("#000000FF"))
    r3d.setWiredSplat(splat)

    // 1. Camera3DNode turntable pre-step advances cameraRevision and marks Render3DNode dirty.
    cam.setParam("turntable", .bool(true))
    cam.setParam("turntable_speed", .float(90.0))
    #expect(cam.isTurntableActive)
    let rev0 = cam.cameraRevision
    let eye0 = cam.descriptor.eyePosition
    cam.syncMasterClock(delta: 0.25)
    cam.stepTurntableIfNeeded()
    #expect(cam.cameraRevision > rev0)
    #expect(simd_length(cam.descriptor.eyePosition - eye0) > 0.05)

    r3d.setCameraContext(wired: (name: "cam1", descriptor: cam.descriptor), available: [(name: "cam1", descriptor: cam.descriptor)], animated: cam.isTurntableActive)
    #expect(r3d.needsRender)

    let cb1 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()
    let tex = try #require(r3d.outputTexture)
    let frame1 = readPixels(tex)
    // Still needsRender while external camera turntable is active
    #expect(r3d.needsRender)

    // Advance camera another 0.5s (~45°), verify Render3DNode pixels actually change
    cam.syncMasterClock(delta: 0.5)
    cam.stepTurntableIfNeeded()
    r3d.setCameraContext(wired: (name: "cam1", descriptor: cam.descriptor), available: [(name: "cam1", descriptor: cam.descriptor)], animated: cam.isTurntableActive)
    let cb2 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()
    let frame2 = readPixels(tex)
    #expect(frame1 != frame2, "Render3DNode output must update when wired Camera3DNode moves/turntables")

    // 2. "3D Stage" camera option marks Render3DNode dirty when stageCamera revision bumps
    r3d.setParam("camera", .string("3D Stage"))
    var stageCam = Stage3DCamera()
    let stageDesc1 = Camera3DDescriptor(
        id: NodeID(), mode: .orbit, projection: .perspective,
        eyePosition: stageCam.eyePosition(), target: stageCam.target,
        fov: Float(stageCam.fov), orthoScale: 4, near: 0.05, far: 180,
        rollDegrees: 0, autoFocus: true, focusDistance: Float(stageCam.distance), revision: 1
    )
    r3d.setCameraContext(wired: nil, available: [], stageCamera: stageDesc1, animated: false)
    let cb3 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb3)
    cb3.commit()
    cb3.waitUntilCompleted()
    #expect(!r3d.needsRender)

    stageCam.orbitBy(deltaYaw: 60, deltaPitch: 10)
    let stageDesc2 = Camera3DDescriptor(
        id: NodeID(), mode: .orbit, projection: .perspective,
        eyePosition: stageCam.eyePosition(), target: stageCam.target,
        fov: Float(stageCam.fov), orthoScale: 4, near: 0.05, far: 180,
        rollDegrees: 0, autoFocus: true, focusDistance: Float(stageCam.distance), revision: 2
    )
    r3d.setCameraContext(wired: nil, available: [], stageCamera: stageDesc2, animated: false)
    #expect(r3d.needsRender, "Moving 3D Stage camera must mark Render3DNode dirty when camera == 3D Stage")

    // 3. SplatNode turntable keeps Render3DNode animated
    splat.setParam("turntable", .bool(true))
    #expect(splat.isStageAnimated)
    #expect(r3d.needsRender)
}

@MainActor
@Test func multiWirePortAndMerge3DCombineGeometriesInRender3D() throws {
    // 1. Graph multi-wire Port support & single-wire disconnect
    var graph = Graph()
    let s1 = try graph.add(NodeRecord(name: "shape1", kind: "shape3d", outputs: [Port("geo", .geometry)]))
    let s2 = try graph.add(NodeRecord(name: "shape2", kind: "shape3d", outputs: [Port("geo", .geometry)]))
    let sp = try graph.add(NodeRecord(name: "splat1", kind: "splat", outputs: [Port("geo", .geometry)]))
    let r = try graph.add(NodeRecord(
        name: "r3d", kind: "render3d",
        inputs: [Port("geometry", .geometry, multiple: true), Port("camera", .data)],
        outputs: [Port("out", .texture)]
    ))
    try graph.connect(s1, "geo", to: r, "geometry")
    try graph.connect(s2, "geo", to: r, "geometry")
    try graph.connect(sp, "geo", to: r, "geometry")
    let geoWires = graph.snapshot.wires.filter { $0.to == r && $0.toPort == "geometry" }
    #expect(geoWires.count == 3, "Multi-wire geometry socket should keep all 3 connected wires")

    // Disconnecting a single specific wire preserves the other 2
    graph.disconnect(from: s2, "geo", to: r, "geometry")
    let remaining = graph.snapshot.wires.filter { $0.to == r && $0.toPort == "geometry" }
    #expect(remaining.count == 2)
    let hasS1Wire = remaining.contains { $0.from == s1 && $0.fromPort == "geo" && $0.to == r && $0.toPort == "geometry" }
    let hasSpWire = remaining.contains { $0.from == sp && $0.fromPort == "geo" && $0.to == r && $0.toPort == "geometry" }
    #expect(hasS1Wire)
    #expect(hasSpWire)

    // 2. Merge3DNode combines multiple meshes + splat and bakes combined ModelSceneData
    let context = try RenderContext()
    let leftBox = try Shape3DNode(id: s1, context: context)
    leftBox.setParam("shape", .string("Box"))
    leftBox.setParam("pos_x", .float(-1.4))

    let rightSphere = try Shape3DNode(id: s2, context: context)
    rightSphere.setParam("shape", .string("Sphere"))
    rightSphere.setParam("pos_x", .float(1.4))

    let splat = try SplatNode(id: sp, url: nil, context: context)

    let merge = Merge3DNode(id: NodeID(), context: context)
    merge.setMergedInputs(models: [leftBox, rightSphere], splats: [splat])
    #expect(merge.mergedModels.count == 2)
    #expect(merge.mergedSplats.count == 1)
    #expect(merge.statusBadge == "Merge · 2m + 1s")

    let baked = merge.outputGeometry
    #expect(baked.vertices.count == leftBox.outputGeometry.vertices.count + rightSphere.outputGeometry.vertices.count)
    #expect(baked.minBounds.x < -1.2 && baked.maxBounds.x > 1.2, "Baked geometry should preserve per-model world transforms")

    // 3. Render3DNode renders multiple models + splat simultaneously via setWiredGeometries
    let r3d = Render3DNode(id: r, context: context)
    r3d.setParam("studio_floor", .bool(false))
    r3d.setParam("background", .string("#000000FF"))
    r3d.setWiredGeometries(models: merge.mergedModels, splats: merge.mergedSplats, hasWiredGeometry: true)
    let cb1 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()
    let tex = try #require(r3d.outputTexture)
    #expect(hasNonBlackPixels(tex), "Render3DNode should render merged models + splat together")

    // Hiding Merge3DNode hides all its children cleanly
    merge.setParam("visible", .bool(false))
    #expect(merge.mergedModels.isEmpty && merge.mergedSplats.isEmpty)
    r3d.setWiredGeometries(models: merge.mergedModels, splats: merge.mergedSplats, hasWiredGeometry: true)
    let cb2 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()
    #expect(!hasNonBlackPixels(tex), "Hidden wired Merge3DNode should render empty rather than falling back to stage")
}

@MainActor
@Test func expandedShape3DIncludesSatinParametricAndSupershapes() throws {
    let context = try RenderContext()
    let shape = try Shape3DNode(id: NodeID(), context: context)
    for kind in [
        ProceduralMeshBuilder.ShapeKind.roundedBox,
        .tube, .arc, .squircle, .parametric, .supershape
    ] {
        shape.setParam("shape", .string(kind.rawValue))
        #expect(shape.scene.vertices.count > 16, "\(kind.rawValue) should generate valid vertices")
        #expect(shape.scene.indices.count >= 12, "\(kind.rawValue) should generate valid triangle indices")
    }
    // Check parametric surface & supershape presets switch cleanly
    shape.setParam("shape", .string("Parametric"))
    shape.setParam("param_surface", .string("Trefoil Knot"))
    #expect(shape.scene.formatLabel == "Trefoil Knot")
    shape.setParam("shape", .string("Supershape"))
    shape.setParam("super_preset", .string("Sea Urchin"))
    #expect(shape.scene.vertices.count > 100)
}

@MainActor
@Test func displace3DAndTrail3DAndPoissonCloneProduceValidMeshes() throws {
    let context = try RenderContext()

    // 1. Displace3DNode pushes vertices on GPU along terrain Y and updates bounds
    let disp = try Displace3DNode(id: NodeID(), context: context)
    disp.setParam("source", .string("Noise (FBM)"))
    disp.setParam("direction", .string("Y Axis (Terrain)"))
    disp.setParam("amount", .float(1.2))
    let terrainGeo = disp.outputGeometry
    let heightSpan = terrainGeo.maxBounds.y - terrainGeo.minBounds.y
    #expect(heightSpan > 0.25, "Displace3D terrain should displace vertices vertically (got span \(heightSpan))")

    // Verify wired Box auto-subdivides and stays 100% watertight across split face corners (no exploded faces!)
    let box = try Shape3DNode(id: NodeID(), context: context)
    box.setParam("shape", .string("Box"))
    disp.setParam("direction", .string("Smooth Normal"))
    disp.setParam("amount", .float(0.45))
    disp.setGeometryInputs(["geometry": (box.outputGeometry, box.outputGeometryRevision)])
    let boxDisplaced = disp.outputGeometry
    #expect(boxDisplaced.triangleCount >= 192, "Wired 12-tri Box should auto-subdivide for smooth whole-object displacement (got \(boxDisplaced.triangleCount))")
    // Verify corner vertices that were colocated in the Box remain strictly colocated after GPU displacement
    let corner0 = boxDisplaced.vertices[0].position
    let cornerMatches = boxDisplaced.vertices.filter { v in
        simd_length(SIMD3(v.position.x - corner0.x, v.position.y - corner0.y, v.position.z - corner0.z)) < 1e-4
    }
    #expect(cornerMatches.count >= 3, "All 3 split face vertices at a Box corner must remain welded/watertight after displacement (got \(cornerMatches.count))")

    // 2. CloneNode Surface Scatter & Poisson Surface distribute points evenly with zero clumps
    let targetSphere = try Shape3DNode(id: NodeID(), context: context)
    targetSphere.setParam("shape", .string("Sphere"))
    targetSphere.setParam("radius", .float(1.5))

    let clone = try CloneNode(id: NodeID(), context: context)
    clone.setGeometryInputs(["target": (targetSphere.outputGeometry, targetSphere.outputGeometryRevision)])
    clone.setParam("mode", .string("Surface Scatter"))
    clone.setParam("count", .float(120))
    #expect(clone.activeInstanceCount == 120)

    clone.setParam("mode", .string("Poisson Surface"))
    clone.setParam("poisson_min_distance", .float(0.35))
    clone.setParam("count", .float(200))
    #expect(clone.activeInstanceCount > 20, "Poisson Surface should produce well-spaced instances on sphere")

    // 3. Trail3DNode builds tube & ribbon meshes for Lissajous, Sweep / Revolve, and live GPU Particles3DNode
    let trail = try Trail3DNode(id: NodeID(), context: context)
    #expect(trail.outputGeometry.vertices.count > 100 && trail.outputGeometry.indices.count > 100)
    trail.setParam("style", .string("Ribbon"))
    trail.setParam("mode", .string("Sweep / Revolve"))
    #expect(trail.outputGeometry.vertices.count > 30 && trail.outputGeometry.indices.count > 30)

    // Wire a live Particles3DNode into Trail3DNode and verify 1:1 dedicated GPU trail per particle
    let particles = try Particles3DNode(id: NodeID(), context: context)
    particles.setParam("capacity", .float(512.0))
    particles.setParam("birth_rate", .float(600.0))
    particles.setParam("speed", .float(2.0))
    let pTrail = try Trail3DNode(id: NodeID(), context: context)
    pTrail.setParam("length", .float(16.0))
    pTrail.setTargetParticles(particles)
    #expect(pTrail.trailMode == .pointTrails, "Wiring Particles3DNode should auto-switch Trail3D from Lissajous to Point Trails")
    for _ in 0..<6 {
        particles.syncMasterClock(delta: 0.05, playing: true, resetRevision: 0)
        let cb = try #require(context.queue.makeCommandBuffer())
        particles.render(cb)
        pTrail.stepTrail(on: cb, forceStep: true)
        cb.commit()
        cb.waitUntilCompleted()
    }
    #expect(pTrail.activeStrandCount == particles.capacity, "All Particles 1:1 mode should dedicate 1 trail strand to every single particle (\(pTrail.activeStrandCount) vs \(particles.capacity))")
    let pTrailGeo = pTrail.outputGeometry
    let span = simd_length(pTrailGeo.maxBounds - pTrailGeo.minBounds)
    #expect(span > 0.15, "GPU particle trails should trace real moving Particles3D positions (got span \(span))")
}

@MainActor
@Test func raymarchDepthOutlineJFAAndCameraSplinePathWork() throws {
    let context = try RenderContext()

    // 1. RaymarchNode per-scene tailored params, custom geometry 3D SDF voxelization, gizmo origin, and depth-mixed Render3D
    let rm = RaymarchNode(id: NodeID(), context: context)
    rm.setParam("scene", .string("Metaballs"))
    #expect(rm.paramSpecs.contains(where: { $0.name == "ball_count" }) && !rm.paramSpecs.contains(where: { $0.name == "bulb_power" }))
    rm.setParam("scene", .string("Mandelbulb"))
    #expect(rm.paramSpecs.contains(where: { $0.name == "bulb_power" }) && !rm.paramSpecs.contains(where: { $0.name == "ball_count" }))
    rm.setParam("scene", .string("Menger Sponge"))
    #expect(rm.paramSpecs.contains(where: { $0.name == "menger_hole" }))
    rm.setParam("scene", .string("Twisted Torus"))
    #expect(rm.paramSpecs.contains(where: { $0.name == "rib_count" }))
    rm.setParam("scene", .string("Smooth Primitives"))
    #expect(rm.paramSpecs.contains(where: { $0.name == "box_roundness" }))

    // Custom geometry input bakes a 3D SDF volume and renders visibly
    let torus = try Shape3DNode(id: NodeID(), context: context)
    torus.setParam("shape", .string("Torus"))
    let customRM = RaymarchNode(id: NodeID(), context: context)
    customRM.setGeometryInputs(["geometry": (torus.outputGeometry, torus.outputGeometryRevision)])
    #expect(customRM.sceneKind == .customMesh)
    #expect(customRM.paramSpecs.contains(where: { $0.name == "mesh_gyroid_carve" }))
    customRM.translateBy(SIMD3(0.2, 0.0, 0.0))
    let gizmoOrigin = Stage3DRenderer.gizmoOrigin(for: [], raymarches: [customRM], selectedIDs: [customRM.id])
    #expect(gizmoOrigin != nil && abs(gizmoOrigin!.x - 0.2) < 1e-4)

    let box = try Shape3DNode(id: NodeID(), context: context)
    let r3d = Render3DNode(id: NodeID(), context: context)
    r3d.setParam("studio_floor", .bool(false))
    r3d.setParam("background", .string("#000000FF"))

    // First verify RaymarchNode renders SOLID pixels ALONE (no polygon meshes) in Satin's Reverse-Z 4x MSAA pipeline!
    r3d.setWiredGeometries(models: [], splats: [], raymarches: [customRM], hasWiredGeometry: true)
    let cb0 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb0)
    cb0.commit()
    cb0.waitUntilCompleted()
    let soloTex = try #require(r3d.outputTexture)
    let soloPixels = readPixels(soloTex)
    var litSoloPixels = 0
    for i in stride(from: 0, to: soloPixels.count, by: 4) {
        if soloPixels[i] > 12 || soloPixels[i + 1] > 12 || soloPixels[i + 2] > 12 {
            litSoloPixels += 1
        }
    }
    let totalSoloPixels = soloTex.width * soloTex.height
    #expect(litSoloPixels > totalSoloPixels / 50,
            "RaymarchNode Custom Mesh SDF alone must render visibly in Satin Reverse-Z 4x MSAA stage (got \(litSoloPixels)/\(totalSoloPixels) lit pixels)")

    r3d.setWiredGeometries(models: [box], splats: [], raymarches: [customRM], hasWiredGeometry: true)

    let cb1 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb1)
    cb1.commit()
    cb1.waitUntilCompleted()
    let renderTex = try #require(r3d.outputTexture)
    #expect(hasNonBlackPixels(renderTex), "Render3DNode should composite RaymarchNode SDF + mesh")

    // 2. OutlineNode runs Jump Flood Algorithm and renders silhouette glow around Render3D output
    let outline = OutlineNode(id: NodeID(), context: context)
    outline.setParam("style", .string("Outline Only"))
    outline.setParam("mask_source", .string("Luma"))
    outline.setParam("width", .float(12.0))
    outline.setInputs(["in": renderTex])
    let cb2 = try #require(context.queue.makeCommandBuffer())
    outline.render(cb2)
    cb2.commit()
    cb2.waitUntilCompleted()
    #expect(hasNonBlackPixels(try #require(outline.outputTexture)), "Jump Flood OutlineNode should draw glowing silhouette pixels")

    // 3. Camera3DNode Spline Path holds manual path_progress when path_auto is off, and advances when path_auto is on
    let camA = Camera3DNode(id: NodeID(), context: context)
    camA.setParam("mode", .string("Spline Path"))
    camA.setParam("path_preset", .string("Figure-8"))
    #expect(camA.paramValue("path_auto") == .bool(false), "Spline Path Auto should default to off so manual scrubbing holds position")
    camA.setParam("path_progress", .float(0.35))
    let held0 = camA.descriptor.eyePosition
    camA.syncMasterClock(delta: 0.4)
    camA.stepTurntableIfNeeded()
    let held1 = camA.descriptor.eyePosition
    #expect(simd_length(held1 - held0) < 1e-6, "With Auto unchecked, Camera3D Spline Path must hold at the scrubbed path_progress")
    #expect(camA.paramValue("path_progress") == .float(0.35))

    camA.setParam("path_auto", .bool(true))
    camA.setParam("path_speed", .float(0.5))
    let p0 = camA.descriptor.eyePosition
    camA.syncMasterClock(delta: 0.4)
    camA.stepTurntableIfNeeded()
    let p1 = camA.descriptor.eyePosition
    #expect(simd_length(p1 - p0) > 0.2, "Camera3D Spline Path with Auto checked should move camera smoothly along trajectory")

    let camB = Camera3DNode(id: NodeID(), context: context)
    camB.setParam("yaw", .float(140.0))
    r3d.setCameraContext(
        wired: nil,
        available: [(name: "camA", descriptor: camA.descriptor), (name: "camB", descriptor: camB.descriptor)],
        animated: false
    )
    r3d.setParam("cam_transition", .float(0.5))
    r3d.setParam("camera_index", .float(1.0))
    let cb3 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb3)
    cb3.commit()
    cb3.waitUntilCompleted()
    r3d.setParam("camera_index", .float(2.0))
    let cb4 = try #require(context.queue.makeCommandBuffer())
    r3d.render(cb4)
    cb4.commit()
    cb4.waitUntilCompleted()
    #expect(r3d.needsRender, "Render3DNode with cam_transition > 0 should smoothly transition between cameras")
}

private func readPixels(_ texture: MTLTexture) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
    texture.getBytes(&bytes, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    return bytes
}

private func hasNonBlackPixels(_ texture: MTLTexture) -> Bool {
    let count = texture.width * texture.height * 4
    var bytes = [UInt8](repeating: 0, count: count)
    texture.getBytes(&bytes, bytesPerRow: texture.width * 4, from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
    for i in stride(from: 0, to: count, by: 4) {
        if bytes[i] > 4 || bytes[i + 1] > 4 || bytes[i + 2] > 4 { return true }
    }
    return false
}
