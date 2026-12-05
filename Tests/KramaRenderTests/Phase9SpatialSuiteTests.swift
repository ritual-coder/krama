import AVFoundation
import CoreMedia
import Foundation
import KramaCore
import KramaRender
import Metal
import simd
import Testing

@MainActor
@Test func phase9Step1CloneAndArray3DNodesRenderGPUInstancesAndMergedMeshes() throws {
    let context = try RenderContext()

    func renderNonBgCount(_ node: Model3DNode) throws -> Int {
        node.setPixelSize(width: 128, height: 128)
        node.setParam("show_grid", .bool(false))
        node.setParam("show_axes", .bool(false))
        let cmd = try #require(context.queue.makeCommandBuffer())
        node.render(cmd)
        cmd.commit()
        cmd.waitUntilCompleted()
        let tex = try #require(node.outputTexture)
        var bytes = [UInt8](repeating: 0, count: tex.width * tex.height * 4)
        tex.getBytes(&bytes, bytesPerRow: tex.width * 4, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
        var lit = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            if abs(Int(bytes[i + 2]) - 18) + abs(Int(bytes[i + 1]) - 21) + abs(Int(bytes[i]) - 28) > 35 { lit += 1 }
        }
        return lit
    }

    let srcShape = try Shape3DNode(id: NodeID(), context: context)
    let capShape = try Shape3DNode(id: NodeID(), context: context)
    capShape.setParam("shape", .string("Cone"))

    // 1. Array3DNode: 5 flush boxes -> width = 5.0; center_pivot -> [-2.5, 2.5]; vertex welding reduces vertex count
    let arr = try Array3DNode(id: NodeID(), context: context)
    arr.setGeometryInputs(["geometry": (srcShape.outputGeometry, srcShape.outputGeometryRevision)])
    #expect(arr.scene.triangleCount == srcShape.scene.triangleCount * 5)
    let rawVertCount = arr.scene.vertexCount
    #expect(abs((arr.scene.maxBounds.x - arr.scene.minBounds.x) - 5.0) < 0.01)

    arr.setParam("center_pivot", .bool(true))
    #expect(abs(arr.scene.minBounds.x - (-2.5)) < 0.01 && abs(arr.scene.maxBounds.x - 2.5) < 0.01)

    arr.setParam("merge_vertices", .bool(true))
    arr.setParam("merge_distance", .float(0.01))
    #expect(arr.scene.vertexCount < rawVertCount)

    // Attach Start & End Caps
    arr.setParam("merge_vertices", .bool(false))
    arr.setGeometryInputs([
        "geometry": (srcShape.outputGeometry, srcShape.outputGeometryRevision),
        "start_cap": (capShape.outputGeometry, capShape.outputGeometryRevision),
        "end_cap": (capShape.outputGeometry, capShape.outputGeometryRevision),
    ])
    #expect(arr.scene.triangleCount == srcShape.scene.triangleCount * 5 + capShape.scene.triangleCount * 2)
    #expect(try renderNonBgCount(arr) > 200)

    // 2. CloneNode: Grid (10x1x10 = 100), Radial, Scatter, On Target, and 10K GPU instances + texture maps
    let clone = try CloneNode(id: NodeID(), context: context)
    clone.setGeometryInputs(["geometry": (srcShape.outputGeometry, srcShape.outputGeometryRevision)])
    #expect(clone.activeInstanceCount == 100)
    #expect(try renderNonBgCount(clone) > 100)

    let targetSphere = try Shape3DNode(id: NodeID(), context: context)
    targetSphere.setParam("shape", .string("Sphere"))
    clone.setGeometryInputs([
        "geometry": (srcShape.outputGeometry, srcShape.outputGeometryRevision),
        "target": (targetSphere.outputGeometry, targetSphere.outputGeometryRevision),
    ])
    clone.setParam("mode", .string("On Target"))
    clone.setParam("align_to_normal", .bool(true))
    clone.setParam("count", .float(64))
    #expect(clone.activeInstanceCount == 64)
    #expect(try renderNonBgCount(clone) > 100)

    // Wire live position_map & scale_map textures and test 10,000 hardware GPU instances
    let mapColor = ColorNode(id: NodeID(), context: context)
    mapColor.setParam("color", .string("#80FF40FF"))
    let mapCmd = try #require(context.queue.makeCommandBuffer())
    mapColor.render(mapCmd)
    mapCmd.commit()
    mapCmd.waitUntilCompleted()
    let mapTex = try #require(mapColor.outputTexture)
    clone.setInputs(["position_map": mapTex, "scale_map": mapTex])
    clone.setParam("mode", .string("Scatter"))
    clone.setParam("count", .float(10_000))
    #expect(clone.activeInstanceCount == 10_000)
    #expect(try renderNonBgCount(clone) > 100)
}

@MainActor
@Test func phase9Steps2And3Load3DMSTEPAndIGESFiles() throws {
    let context = try RenderContext()
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("krama-cad-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    // 1. Rhino .3dm with layer chunk + ONMS render mesh chunk
    var dmData = Data("3D Geometry File Format       7 ".utf8)
    func appendU32(_ d: inout Data, _ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { d.append(contentsOf: $0) }
    }
    func appendF32(_ d: inout Data, _ v: Float) { appendU32(&d, v.bitPattern) }

    // Layer name chunk (TCODE_LAYER_NAME = 0x0003_0002)
    let layerBytes = Data("Architecture".utf8)
    appendU32(&dmData, 0x0003_0002)
    appendU32(&dmData, UInt32(layerBytes.count))
    appendU32(&dmData, 0)
    dmData.append(layerBytes)

    // Render mesh chunk (TCODE_RENDER_MESH = 0x0002_0003) with 4 vertices & 1 quad face
    var meshPayload = Data("ONMS".utf8)
    appendU32(&meshPayload, 4) // vCount
    appendU32(&meshPayload, 1) // fCount
    appendU32(&meshPayload, 0) // flags
    for p: (Float, Float, Float) in [(0, 0, 0), (1, 0, 0), (1, 1, 0), (0, 1, 0)] {
        appendF32(&meshPayload, p.0); appendF32(&meshPayload, p.1); appendF32(&meshPayload, p.2)
    }
    for idx: UInt32 in [0, 1, 2, 3] { appendU32(&meshPayload, idx) }
    appendU32(&dmData, 0x0002_0003)
    appendU32(&dmData, UInt32(meshPayload.count))
    appendU32(&dmData, 0)
    dmData.append(meshPayload)
    appendU32(&dmData, 0x7FFF_FFFF) // TCODE_ENDOFFILE
    appendU32(&dmData, 0)

    let dmURL = tmp.appendingPathComponent("arch.3dm")
    try dmData.write(to: dmURL)
    let dmScene = try Model3DLoader.load(url: dmURL, device: context.device)
    #expect(dmScene.formatLabel == "3DM")
    #expect(dmScene.triangleCount == 2)
    #expect(dmScene.layerNames == ["Architecture"])

    // 2. STEP (.step) ISO-10303-21 planar face
    let stepText = """
    ISO-10303-21;
    HEADER;
    FILE_DESCRIPTION(('Krama test'),'2;1');
    ENDSEC;
    DATA;
    #1 = CARTESIAN_POINT('', (0.0, 0.0, 0.0));
    #2 = CARTESIAN_POINT('', (2.0, 0.0, 0.0));
    #3 = CARTESIAN_POINT('', (2.0, 1.5, 0.0));
    #4 = CARTESIAN_POINT('', (0.0, 1.5, 0.0));
    #10 = POLY_LOOP('', (#1, #2, #3, #4));
    #11 = FACE_OUTER_BOUND('', #10, .T.);
    #12 = ADVANCED_FACE('', (#11), #99, .T.);
    ENDSEC;
    END-ISO-10303-21;
    """
    let stepURL = tmp.appendingPathComponent("panel.step")
    try stepText.write(to: stepURL, atomically: true, encoding: .utf8)
    let stepScene = try Model3DLoader.load(url: stepURL, device: context.device)
    #expect(stepScene.formatLabel == "STEP")
    #expect(stepScene.triangleCount == 2)

    // 3. IGES (.igs) Entity 128 NURBS surface patch
    func igesLine(_ content: String, section: Character, seq: Int, dePtr: Int? = nil) -> String {
        if let p = dePtr {
            let body = content.padding(toLength: 64, withPad: " ", startingAt: 0)
            let ptrStr = String(format: "%8d", p)
            return "\(body)\(ptrStr)\(section)\(String(format: "%7d", seq))"
        } else {
            let body = content.padding(toLength: 72, withPad: " ", startingAt: 0)
            return "\(body)\(section)\(String(format: "%7d", seq))"
        }
    }
    let pRecord = "128,1,1,1,1,0,0,1,0,0,0,0,1,1,0,0,1,1,1,1,1,1,0,0,0,1,0,0,0,1,0,1,1,0;"
    let igsLines = [
        igesLine("Krama IGES Test", section: "S", seq: 1),
        igesLine("1H,,1H;,", section: "G", seq: 1),
        igesLine("     128       1       0       0       0       0       0       000000000", section: "D", seq: 1),
        igesLine("     128       0       0       1       0                                ", section: "D", seq: 2),
        igesLine(String(pRecord.prefix(64)), section: "P", seq: 1, dePtr: 1),
        igesLine(String(pRecord.dropFirst(64)), section: "P", seq: 2, dePtr: 1),
        igesLine("S      1G      1D      2P      2", section: "T", seq: 1),
    ].joined(separator: "\n")
    let igsURL = tmp.appendingPathComponent("patch.igs")
    try igsLines.write(to: igsURL, atomically: true, encoding: .utf8)
    let igsScene = try Model3DLoader.load(url: igsURL, device: context.device)
    #expect(igsScene.formatLabel == "IGES")
    #expect(igsScene.triangleCount == 2)
}

@MainActor
@Test func phase9Steps5To8FourViewPassSplatDraftAndStageVenueWorkEndToEnd() throws {
    let context = try RenderContext()
    let box = try Shape3DNode(id: NodeID(), context: context)
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("krama-p9-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmp) }

    // Step 5: Four-View Stage3DRenderer renders all 4 quadrants
    let stageRenderer = try Stage3DRenderer(context: context)
    stageRenderer.setPixelSize(width: 256, height: 256)
    let cam = Stage3DCamera()
    let cb = try #require(context.queue.makeCommandBuffer())
    stageRenderer.render(
        models: [box], selectedIDs: [box.id], primarySelectedID: box.id,
        camera: cam, gizmoMode: .move, renderPass: "lit",
        showGrid: true, showAxes: true, backgroundHex: "#12151C",
        accentColor: RGBColor(r: 0.3, g: 0.6, b: 1.0), fourView: true, on: cb
    )
    cb.commit()
    cb.waitUntilCompleted()
    #expect(stageRenderer.outputTexture != nil)

    // Step 6A: PassNode + captureAllPasses writes all 4 AOV pass PNGs
    let passDir = tmp.appendingPathComponent("passes")
    let captured = try PassNode.captureAllPasses(context: context, models: [box], camera: cam, directory: passDir)
    #expect(Set(captured.keys) == ["depth", "normal", "edge", "id"])
    for path in captured.values {
        #expect(FileManager.default.fileExists(atPath: path))
    }

    // Step 6B: SplatNode loads 32-byte .splat binary and renders on Metal
    var splatBin = Data()
    for i in 0..<8 {
        for f: Float in [Float(i) * 0.1 - 0.35, 0, 0, 0.05, 0.05, 0.05] {
            var le = f.bitPattern.littleEndian
            withUnsafeBytes(of: &le) { splatBin.append(contentsOf: $0) }
        }
        splatBin.append(contentsOf: [255, 120, 40, 220, 128, 128, 128, 255] as [UInt8])
    }
    let splatURL = tmp.appendingPathComponent("mini.splat")
    try splatBin.write(to: splatURL)
    let splatNode = try SplatNode(id: NodeID(), url: splatURL, context: context)
    #expect(splatNode.splats.count == 8)
    let sCmd = try #require(context.queue.makeCommandBuffer())
    splatNode.render(sCmd)
    sCmd.commit()
    sCmd.waitUntilCompleted()
    #expect(splatNode.outputTexture != nil)

    // Step 7: DraftNode renders sheet, exports SVG + PDF + G-code, and gates serial streaming without confirm
    let draft = DraftNode(id: NodeID(), context: context)
    draft.setGeometryInputs(["geometry": (box.outputGeometry, box.outputGeometryRevision)])
    draft.setParam("view", .string("Four-View Sheet"))
    let dCmd = try #require(context.queue.makeCommandBuffer())
    draft.render(dCmd)
    dCmd.commit()
    dCmd.waitUntilCompleted()
    #expect(draft.outputTexture != nil)

    let svgURL = tmp.appendingPathComponent("sheet.svg")
    let pdfURL = tmp.appendingPathComponent("sheet.pdf")
    let gcodeURL = tmp.appendingPathComponent("sheet.gcode")
    try draft.exportSVG(to: svgURL)
    try draft.exportPDF(to: pdfURL)
    try draft.exportGCode(to: gcodeURL)
    let svgText = try String(contentsOf: svgURL, encoding: .utf8)
    let pdfData = try Data(contentsOf: pdfURL)
    let gcodeText = try String(contentsOf: gcodeURL, encoding: .utf8)
    #expect(svgText.contains("<svg") && svgText.contains("<line"))
    #expect(String(decoding: pdfData.prefix(5), as: UTF8.self) == "%PDF-")
    #expect(gcodeText.contains("G21") && gcodeText.contains("G1"))
    #expect(throws: Error.self) {
        _ = try draft.streamGCode(toSerialPort: "/dev/null", confirm: false)
    }

    // Step 8: StageNode projects live texture onto 3D venue geometry
    let stage = StageNode(id: NodeID(), context: context)
    let projFeed = ColorNode(id: NodeID(), context: context)
    projFeed.setParam("color", .string("#00FFFFFF"))
    let fCmd = try #require(context.queue.makeCommandBuffer())
    projFeed.render(fCmd)
    fCmd.commit()
    fCmd.waitUntilCompleted()
    stage.setInputs(["proj1": try #require(projFeed.outputTexture)])
    let vCmd = try #require(context.queue.makeCommandBuffer())
    stage.render(vCmd)
    vCmd.commit()
    vCmd.waitUntilCompleted()
    let vTex = try #require(stage.outputTexture)
    var vBytes = [UInt8](repeating: 0, count: vTex.width * vTex.height * 4)
    vTex.getBytes(&vBytes, bytesPerRow: vTex.width * 4, from: MTLRegionMake2D(0, 0, vTex.width, vTex.height), mipmapLevel: 0)
    // Verify bright cyan projection illuminates venue screen pixels
    var cyanHits = 0
    for i in stride(from: 0, to: vBytes.count, by: 4) {
        if vBytes[i] > 100 && vBytes[i + 1] > 100 && vBytes[i + 2] < 80 { cyanHits += 1 }
    }
    #expect(cyanHits > 200)
}

@Test @MainActor func satinPBRStageRendererBridgesShapesClonesAndFourView() throws {
    let context = try RenderContext()
    let renderer = try Stage3DRenderer(context: context)
    renderer.setPixelSize(width: 320, height: 240)

    let sphere = try Shape3DNode(id: NodeID(), context: context)
    sphere.setParam("shape", .string("Sphere"))
    sphere.setParam("color", .string("#FF7A33FF"))
    sphere.setParam("metallic", .float(0.6))
    sphere.setParam("roughness", .float(0.25))

    let clone = try CloneNode(id: NodeID(), context: context)
    clone.setGeometryInputs(["geometry": (sphere.outputGeometry, sphere.outputGeometryRevision)])
    clone.setParam("count_x", .float(3))
    clone.setParam("count_y", .float(1))
    clone.setParam("count_z", .float(2))
    clone.setParam("pos_x", .float(2.2))

    let camera = Stage3DCamera()
    let opts = SatinStageOptions(shadows: true, ibl: true, studioFloor: true)

    // 1. Single-view Satin PBR render with selection + gizmo overlay
    let cmd1 = try #require(context.queue.makeCommandBuffer())
    renderer.render(
        models: [sphere, clone],
        selectedIDs: [sphere.id],
        primarySelectedID: sphere.id,
        camera: camera,
        gizmoMode: .move,
        renderPass: "lit",
        satinOptions: opts,
        showGrid: true,
        showAxes: true,
        backgroundHex: "#10141C",
        accentColor: RGBColor(r: 1.0, g: 0.45, b: 0.2),
        fourView: false,
        on: cmd1
    )
    cmd1.commit()
    cmd1.waitUntilCompleted()

    let tex1 = try #require(renderer.outputTexture)
    var bytes1 = [UInt8](repeating: 0, count: tex1.width * tex1.height * 4)
    tex1.getBytes(&bytes1, bytesPerRow: tex1.width * 4, from: MTLRegionMake2D(0, 0, tex1.width, tex1.height), mipmapLevel: 0)
    var litPixels = 0
    for i in stride(from: 0, to: bytes1.count, by: 4) {
        // Count pixels clearly brighter than the dark #10141C background
        if Int(bytes1[i]) + Int(bytes1[i + 1]) + Int(bytes1[i + 2]) > 140 {
            litPixels += 1
        }
    }
    #expect(litPixels > 500)

    // 2. Four-View Satin PBR render
    let cmd2 = try #require(context.queue.makeCommandBuffer())
    renderer.render(
        models: [sphere, clone],
        selectedIDs: [sphere.id],
        primarySelectedID: sphere.id,
        camera: camera,
        gizmoMode: .rotate,
        renderPass: "lit",
        satinOptions: opts,
        showGrid: true,
        showAxes: true,
        backgroundHex: "#10141C",
        accentColor: RGBColor(r: 1.0, g: 0.45, b: 0.2),
        fourView: true,
        on: cmd2
    )
    cmd2.commit()
    cmd2.waitUntilCompleted()
    #expect(renderer.outputTexture != nil)
}

@Test @MainActor func satinMilestones2And3NodesPostFXAndAOVs() throws {
    let context = try RenderContext()

    // 1. Text3DNode extruded typography powered by SatinCore
    let text3d = try Text3DNode(id: NodeID(), context: context)
    #expect(text3d.outputGeometry.vertices.count > 50)
    #expect(text3d.outputGeometry.triangleCount > 20)
    let revBefore = text3d.outputGeometryRevision
    text3d.setParam("text", .string("SATIN"))
    text3d.setParam("depth", .float(0.35))
    #expect(text3d.outputGeometryRevision > revBefore)
    #expect(text3d.outputGeometry.triangleCount > 20)

    // 2. Light3DNode (Directional / Point / Spot + gobo input)
    let goboTex = ColorNode(id: NodeID(), context: context)
    goboTex.setParam("color", .string("#FFDD88FF"))
    let gCmd = try #require(context.queue.makeCommandBuffer())
    goboTex.render(gCmd)
    gCmd.commit()
    gCmd.waitUntilCompleted()

    let keyLight = Light3DNode(id: NodeID(), context: context)
    keyLight.setParam("type", .string("Spot"))
    keyLight.setParam("intensity", .float(5.5))
    keyLight.setInputs(["gobo": try #require(goboTex.outputTexture)])
    let lCmd = try #require(context.queue.makeCommandBuffer())
    keyLight.render(lCmd)
    lCmd.commit()
    lCmd.waitUntilCompleted()
    #expect(keyLight.outputTexture != nil)
    #expect(keyLight.descriptor.kind == .spot)
    #expect(keyLight.descriptor.goboTexture != nil)

    let fillLight = Light3DNode(id: NodeID(), context: context)
    fillLight.setParam("type", .string("Point"))
    fillLight.setParam("color", .string("#4488FFFF"))
    fillLight.setParam("pos_x", .float(-4.0))
    #expect(fillLight.descriptor.kind == .point)

    // 3. Environment3DNode (presets + rotation + skybox)
    let envNode = Environment3DNode(id: NodeID(), context: context)
    envNode.setParam("preset", .string("Neon Cyberpunk"))
    envNode.setParam("rotation", .float(45.0))
    envNode.setParam("show_skybox", .bool(true))
    let eCmd = try #require(context.queue.makeCommandBuffer())
    envNode.render(eCmd)
    eCmd.commit()
    eCmd.waitUntilCompleted()
    #expect(envNode.outputTexture != nil)
    #expect(envNode.descriptor.equirectTexture != nil)
    #expect(envNode.descriptor.showSkybox == true)

    // 4. Material3DNode (Full PhysicalMaterial + live Satin PBR sphere preview)
    let matNode = Material3DNode(id: NodeID(), context: context)
    matNode.setParam("base_color", .string("#FF6633FF"))
    matNode.setParam("metallic", .float(0.85))
    matNode.setParam("roughness", .float(0.18))
    matNode.setParam("clearcoat", .float(0.75))
    matNode.setParam("emissive_color", .string("#33CCFFFF"))
    matNode.setParam("emissive_strength", .float(1.5))
    matNode.setParam("subsurface", .float(0.2))
    matNode.setParam("sheen", .float(0.3))
    let mCmd = try #require(context.queue.makeCommandBuffer())
    matNode.render(mCmd)
    mCmd.commit()
    mCmd.waitUntilCompleted()
    let matTex = try #require(matNode.outputTexture)
    var matBytes = [UInt8](repeating: 0, count: matTex.width * matTex.height * 4)
    matTex.getBytes(&matBytes, bytesPerRow: matTex.width * 4, from: MTLRegionMake2D(0, 0, matTex.width, matTex.height), mipmapLevel: 0)
    var matLit = 0
    for i in stride(from: 0, to: matBytes.count, by: 4) {
        if Int(matBytes[i]) + Int(matBytes[i + 1]) + Int(matBytes[i + 2]) > 90 { matLit += 1 }
    }
    #expect(matLit > 400)
    #expect(matNode.descriptor.clearcoat > 0.7)

    // Wire Material3DNode override onto Text3DNode
    text3d.materialOverride = matNode.descriptor

    // 5. Render3DNode (Forward+ + AOVs + Skybox + SSAO + SSGI + MotionBlur + DoF)
    let renderNode = Render3DNode(id: NodeID(), context: context)
    renderNode.setSceneContext(
        models: [text3d],
        lights: [keyLight.descriptor, fillLight.descriptor],
        lightRevision: keyLight.stageRevision &+ fillLight.stageRevision,
        environment: envNode.descriptor,
        envRevision: envNode.stageRevision
    )
    renderNode.setParam("show_skybox", .bool(true))
    renderNode.setParam("ssao", .bool(true))
    renderNode.setParam("ssgi", .bool(true))
    renderNode.setParam("dof", .bool(true))
    renderNode.setParam("motion_blur", .bool(true))
    renderNode.setParam("distance", .float(2.8))

    let rCmd1 = try #require(context.queue.makeCommandBuffer())
    renderNode.render(rCmd1)
    rCmd1.commit()
    rCmd1.waitUntilCompleted()

    for port in Render3DNode.outputPortNames {
        let aov = try #require(renderNode.outputTexture(forPort: port), "Missing AOV port \(port)")
        #expect(aov.width > 0 && aov.height > 0)
    }
    let beautyTex = try #require(renderNode.outputTexture)
    var bBytes = [UInt8](repeating: 0, count: beautyTex.width * beautyTex.height * 4)
    beautyTex.getBytes(&bBytes, bytesPerRow: beautyTex.width * 4, from: MTLRegionMake2D(0, 0, beautyTex.width, beautyTex.height), mipmapLevel: 0)
    var beautyLit = 0
    for i in stride(from: 0, to: bBytes.count, by: 4) {
        if Int(bBytes[i]) + Int(bBytes[i + 1]) + Int(bBytes[i + 2]) > 80 { beautyLit += 1 }
    }
    #expect(beautyLit > 1000)

    // 6. Rapid Environment preset switching stress test (regression for concurrent IBLScene.setEnvironment crash)
    for preset in ["Daylight Sky", "Warm Sunset", "Dark Minimal", "Studio Softbox", "Neon Cyberpunk"] {
        envNode.setParam("preset", .string(preset))
        renderNode.setSceneContext(
            models: [text3d],
            lights: [keyLight.descriptor, fillLight.descriptor],
            lightRevision: keyLight.stageRevision &+ fillLight.stageRevision,
            environment: envNode.descriptor,
            envRevision: envNode.stageRevision
        )
        let stressCmd = try #require(context.queue.makeCommandBuffer())
        renderNode.render(stressCmd)
        stressCmd.commit()
        stressCmd.waitUntilCompleted()
    }

    // 7. Native Square 1:1 resolution preset & Deferred mode on Render3DNode
    renderNode.setParam("resolution", .string("1080×1080 (1:1 Square)"))
    renderNode.setParam("mode", .string("Deferred"))
    let rCmd2 = try #require(context.queue.makeCommandBuffer())
    renderNode.render(rCmd2)
    rCmd2.commit()
    rCmd2.waitUntilCompleted()
    let sqTex = try #require(renderNode.outputTexture)
    #expect(sqTex.width == 1080 && sqTex.height == 1080)

    // 7. Config roundtrip for Satin + HDR Bloom / Tone Mapping flags (and legacy "krama" coercion)
    var cfg = KramaConfig()
    cfg.stageRenderEngine = "satin"
    cfg.stageTonemapping = "AgX"
    cfg.stageExposure = 1.35
    cfg.stageBloom = true
    cfg.stageBloomIntensity = 0.4
    cfg.stageBloomThreshold = 1.2
    cfg.stageBloomRadius = 1.25
    cfg.stageSatinSSAO = true
    cfg.stageSatinDoF = true
    cfg.stageSatinSkybox = true
    let parsed = try KramaConfig(toml: cfg.tomlText)
    #expect(parsed.stageRenderEngine == "satin")
    #expect(parsed.stageTonemapping == "AgX")
    #expect(abs(parsed.stageExposure - 1.35) < 0.01)
    #expect(parsed.stageBloom == true)
    #expect(abs(parsed.stageBloomIntensity - 0.4) < 0.01)
    #expect(abs(parsed.stageBloomThreshold - 1.2) < 0.01)
    #expect(abs(parsed.stageBloomRadius - 1.25) < 0.01)
    #expect(parsed.stageSatinSSAO == true)
    #expect(parsed.stageSatinDoF == true)
    #expect(parsed.stageSatinSkybox == true)

    let legacyTOML = """
    [stage3d]
    render_engine = "krama"
    """
    let legacyParsed = try KramaConfig(toml: legacyTOML)
    #expect(legacyParsed.stageRenderEngine == "satin")
}

@Test @MainActor func multiCameraRender3DNodesRenderDistinctAnglesAndSwitchLive() throws {
    let context = try RenderContext()

    let box = try Shape3DNode(id: NodeID(), context: context)
    box.setParam("shape", .string("Box"))
    box.setParam("color", .string("#FF5522FF"))

    // Camera 1: Wide perspective orbit camera
    let camWide = Camera3DNode(id: NodeID(), context: context)
    camWide.setParam("mode", .string("Orbit"))
    camWide.setParam("yaw", .float(35.0))
    camWide.setParam("pitch", .float(20.0))
    camWide.setParam("distance", .float(4.8))
    camWide.setParam("fov", .float(50.0))

    // Camera 2: Close-up orthographic Free camera with roll
    let camClose = Camera3DNode(id: NodeID(), context: context)
    camClose.setParam("mode", .string("Free"))
    camClose.setParam("projection", .string("Orthographic"))
    camClose.setParam("pos_x", .float(-1.8))
    camClose.setParam("pos_y", .float(0.6))
    camClose.setParam("pos_z", .float(1.8))
    camClose.setParam("ortho_scale", .float(1.6))
    camClose.setParam("roll", .float(15.0))

    // Render preview viewfinders for both cameras
    let cCmd = try #require(context.queue.makeCommandBuffer())
    camWide.render(cCmd)
    camClose.render(cCmd)
    cCmd.commit()
    cCmd.waitUntilCompleted()
    #expect(camWide.outputTexture != nil)
    #expect(camClose.outputTexture != nil)

    let available = [
        (name: "cam_wide", descriptor: camWide.descriptor),
        (name: "cam_close", descriptor: camClose.descriptor),
    ]

    // Render 3D #1: Wired directly to cam_wide
    let renderA = Render3DNode(id: NodeID(), context: context)
    renderA.setSceneContext(models: [box], lights: [], lightRevision: 0, environment: nil, envRevision: 0)
    renderA.setCameraContext(wired: (name: "cam_wide", descriptor: camWide.descriptor), available: available)

    // Render 3D #2: Selects cam_close via Inspector dropdown (no wire)
    let renderB = Render3DNode(id: NodeID(), context: context)
    renderB.setSceneContext(models: [box], lights: [], lightRevision: 0, environment: nil, envRevision: 0)
    renderB.setParam("camera", .string("cam_close"))
    renderB.setCameraContext(wired: nil, available: available)

    #expect(renderA.statusBadge?.contains("cam_wide") == true)
    #expect(renderB.statusBadge?.contains("cam_close") == true)

    let cmd1 = try #require(context.queue.makeCommandBuffer())
    renderA.render(cmd1)
    renderB.render(cmd1)
    cmd1.commit()
    cmd1.waitUntilCompleted()

    let texA = try #require(renderA.outputTexture)
    let texB = try #require(renderB.outputTexture)
    var bytesA = [UInt8](repeating: 0, count: texA.width * texA.height * 4)
    var bytesB = [UInt8](repeating: 0, count: texB.width * texB.height * 4)
    texA.getBytes(&bytesA, bytesPerRow: texA.width * 4, from: MTLRegionMake2D(0, 0, texA.width, texA.height), mipmapLevel: 0)
    texB.getBytes(&bytesB, bytesPerRow: texB.width * 4, from: MTLRegionMake2D(0, 0, texB.width, texB.height), mipmapLevel: 0)

    var diffPixels = 0
    for i in stride(from: 0, to: min(bytesA.count, bytesB.count), by: 4) {
        let d = abs(Int(bytesA[i]) - Int(bytesB[i])) + abs(Int(bytesA[i + 1]) - Int(bytesB[i + 1])) + abs(Int(bytesA[i + 2]) - Int(bytesB[i + 2]))
        if d > 30 { diffPixels += 1 }
    }
    #expect(diffPixels > 10_000, "Two Render3D nodes with distinct cameras must produce distinct images")

    // Live camera switch on renderB from cam_close -> cam_wide
    renderB.setParam("camera", .string("cam_wide"))
    renderB.setCameraContext(wired: nil, available: available)
    #expect(renderB.statusBadge?.contains("cam_wide") == true)
    let cmd2 = try #require(context.queue.makeCommandBuffer())
    renderB.render(cmd2)
    cmd2.commit()
    cmd2.waitUntilCompleted()
    #expect(renderB.outputTexture != nil)

    // Verify 3D Stage camera & light helper picking, marquee, gizmo origin, transforms, and viewport overlay render
    let spot = Light3DNode(id: NodeID(), context: context)
    spot.setParam("type", .string("Spot"))
    spot.setParam("pos_x", .float(1.5))
    spot.setParam("pos_y", .float(2.0))
    spot.setParam("pos_z", .float(1.5))

    let oldCamPos = camWide.worldPosition
    camWide.translateBy(SIMD3(0.5, 0.25, -0.5))
    #expect(simd_length(camWide.worldPosition - (oldCamPos + SIMD3(0.5, 0.25, -0.5))) < 0.01)
    let oldFov = camWide.descriptor.fov
    camWide.scaleUniformlyBy(factor: 1.2)
    #expect(camWide.descriptor.fov > oldFov)

    // Verify Camera 3D target tracking (wired .geometry input & Inspector target dropdown)
    let targetPos = SIMD3<Float>(3.0, 1.2, -2.5)
    camWide.setTargetContext(wired: (name: "box", position: targetPos), available: [(name: "box", position: targetPos)])
    #expect(simd_length(camWide.descriptor.target - targetPos) < 0.001)
    #expect(camWide.statusBadge?.contains("box") == true)
    camWide.setTargetContext(wired: nil, available: [(name: "box", position: targetPos)])
    camWide.setParam("target", .string("box"))
    camWide.setTargetContext(wired: nil, available: [(name: "box", position: targetPos)])
    #expect(simd_length(camWide.descriptor.target - targetPos) < 0.001)
    camWide.setParam("target", .string("Manual"))
    camWide.setTargetContext(wired: nil, available: [(name: "box", position: targetPos)])

    let oldSpotPos = spot.worldPosition
    spot.translateBy(SIMD3(-0.5, 0.0, 0.5))
    #expect(simd_length(spot.worldPosition - (oldSpotPos + SIMD3(-0.5, 0.0, 0.5))) < 0.01)
    let oldSpotTarget = spot.descriptor.target
    spot.rotateBy(deltaDegrees: SIMD3(0, 25, 0))
    #expect(simd_length(spot.descriptor.target - oldSpotTarget) > 0.05)
    let oldOuter = spot.descriptor.angleOuter
    spot.scaleUniformlyBy(factor: 1.2)
    #expect(spot.descriptor.angleOuter > oldOuter)

    let helpers = [Stage3DSceneHelper(camera: camWide.descriptor), Stage3DSceneHelper(light: spot.descriptor)]
    let stageCam = Stage3DCamera()
    let origin = Stage3DRenderer.gizmoOrigin(for: [box], helpers: helpers, selectedIDs: [spot.id])
    #expect(origin != nil && simd_length(origin! - spot.worldPosition) < 0.01)

    if let proj = stageCam.projectPoint(spot.worldPosition, aspect: 16.0 / 9.0) {
        let picked = Stage3DRenderer.pickHelper(atNormalizedPoint: proj, helpers: helpers, camera: stageCam, aspect: 16.0 / 9.0)
        #expect(picked == spot.id)
        let marqueeHits = Stage3DRenderer.helpersInMarquee(
            CGRect(x: proj.x - 0.05, y: proj.y - 0.05, width: 0.1, height: 0.1),
            helpers: helpers,
            camera: stageCam,
            aspect: 16.0 / 9.0
        )
        #expect(marqueeHits.contains(spot.id))
    }

    let stageRenderer = try Stage3DRenderer(context: context)
    stageRenderer.setPixelSize(width: 320, height: 180)
    let cmd3 = try #require(context.queue.makeCommandBuffer())
    stageRenderer.render(
        models: [box],
        lights: [spot.descriptor],
        helpers: helpers,
        selectedIDs: [spot.id],
        primarySelectedID: spot.id,
        camera: stageCam,
        gizmoMode: .move,
        renderPass: "lit",
        showGrid: true,
        showAxes: true,
        backgroundHex: "#10141C",
        accentColor: RGBColor(r: 1, g: 0.5, b: 0.2),
        on: cmd3
    )
    cmd3.commit()
    cmd3.waitUntilCompleted()
    #expect(stageRenderer.outputTexture != nil)
}

@Test @MainActor func text3DBaseColorDefaultMatchesParamSpecs() throws {
    let context = try RenderContext()
    let text3d = try Text3DNode(id: NodeID(), context: context)
    #expect(text3d.defaultValue("base_color") == .string("#E8ECF2FF"))
    #expect(text3d.defaultValue("color") == nil)
    #expect(text3d.paramSpecs.contains(where: { $0.name == "base_color" }))
    text3d.setParam("base_color", .string("#11AAFFFF"))
    #expect(text3d.paramValue("base_color") == .string("#11AAFFFF"))
}

@MainActor private func renderOfflineAndMuxSync(
    context: RenderContext,
    colorNode: ColorNode,
    wavURL: URL,
    rawVideoURL: URL,
    muxedURL: URL,
    codec: VideoRecordCodec,
    fps: Int,
    totalFrames: Int
) throws -> VideoRecordingSummary {
    let recorder = try VideoRecorder(
        url: rawVideoURL,
        width: 320,
        height: 180,
        codec: codec,
        targetFPS: fps,
        targetNodeName: "color",
        offline: true,
        context: context
    )
    for frame in 0..<totalFrames {
        let t = Double(frame) / Double(totalFrames)
        colorNode.setParam("color", .string(String(format: "#%02X4080FF", Int(t * 255))))
        let cb = try #require(context.queue.makeCommandBuffer())
        colorNode.render(cb)
        let tex = try #require(colorNode.outputTexture)
        let pts = CMTime(value: Int64(frame), timescale: CMTimeScale(fps))
        let enqueue = try recorder.encodeOfflineFrame(texture: tex, presentationTime: pts, on: cb)
        cb.commit()
        cb.waitUntilCompleted()
        enqueue()
    }
    let summary = try recorder.stopSync(endSessionAt: CMTime(value: Int64(totalFrames), timescale: CMTimeScale(fps)))
    try AudioMuxer.mux(
        videoURL: rawVideoURL,
        audioURL: wavURL,
        audioStartSeconds: 0,
        targetDurationSeconds: 1.0,
        outputURL: muxedURL,
        codec: codec
    )
    return summary
}

@Test @MainActor func videoRecorderOfflineFramesAndAudioMuxerProduceSyncedMP4AndMOV() async throws {
    let tmpDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("krama-mux-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // Create a 1.0-second 44.1 kHz mono WAV tone to exercise resampling + mono->stereo muxing
    let wavURL = tmpDir.appendingPathComponent("tone.wav")
    let audioFmt = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    let audioBuf = AVAudioPCMBuffer(pcmFormat: audioFmt, frameCapacity: 44_100)!
    audioBuf.frameLength = 44_100
    let ptr = audioBuf.floatChannelData![0]
    for i in 0..<44_100 { ptr[i] = Float(0.35 * sin(2 * .pi * 440.0 * Double(i) / 44_100.0)) }
    do {
        let audioFile = try AVAudioFile(forWriting: wavURL, settings: audioFmt.settings)
        try audioFile.write(from: audioBuf)
    }

    let context = try RenderContext()
    let colorNode = ColorNode(id: NodeID(), context: context)

    func verifyCodec(codec: VideoRecordCodec, rawName: String, muxedName: String) async throws {
        let rawVideoURL = tmpDir.appendingPathComponent(rawName)
        let muxedURL = tmpDir.appendingPathComponent(muxedName)
        let totalFrames = 30
        let summary = try renderOfflineAndMuxSync(
            context: context,
            colorNode: colorNode,
            wavURL: wavURL,
            rawVideoURL: rawVideoURL,
            muxedURL: muxedURL,
            codec: codec,
            fps: 30,
            totalFrames: totalFrames
        )
        #expect(summary.frames == totalFrames)
        #expect(summary.droppedFrames == 0)

        let asset = AVURLAsset(url: muxedURL)
        let vTracks = try await asset.loadTracks(withMediaType: .video)
        let aTracks = try await asset.loadTracks(withMediaType: .audio)
        let duration = try await asset.load(.duration)
        #expect(vTracks.count == 1)
        #expect(aTracks.count == 1)
        let durSec = CMTimeGetSeconds(duration)
        #expect(abs(durSec - 1.0) < 0.2, "expected ~1.0s muxed duration for \(codec.rawValue), got \(durSec)")
    }

    try await verifyCodec(codec: .h264, rawName: "raw.mp4", muxedName: "muxed.mp4")
    try await verifyCodec(codec: .prores, rawName: "raw.mov", muxedName: "muxed.mov")
}

// MARK: - Round 2A Engine & Rendering Fix Tests

@MainActor
private func readBGRA(_ tex: MTLTexture) -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: tex.width * tex.height * 4)
    tex.getBytes(&bytes, bytesPerRow: tex.width * 4, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
    return bytes
}

@MainActor
private func sampleCenterRGB(_ tex: MTLTexture, normX: Double = 0.5, normY: Double = 0.5, radius: Int = 4) -> (r: Double, g: Double, b: Double) {
    let bytes = readBGRA(tex)
    let cx = min(max(Int(Double(tex.width) * normX), radius), tex.width - 1 - radius)
    let cy = min(max(Int(Double(tex.height) * normY), radius), tex.height - 1 - radius)
    var sr = 0.0, sg = 0.0, sb = 0.0, count = 0.0
    for y in (cy - radius)...(cy + radius) {
        for x in (cx - radius)...(cx + radius) {
            let idx = (y * tex.width + x) * 4
            sb += Double(bytes[idx + 0])
            sg += Double(bytes[idx + 1])
            sr += Double(bytes[idx + 2])
            count += 1.0
        }
    }
    return (sr / count, sg / count, sb / count)
}

@Test @MainActor func acesHighlightRollOffAndExposurePreventWhiteClipping() throws {
    let context = try RenderContext()

    let plane = try Shape3DNode(id: NodeID(), context: context)
    plane.setParam("shape", .string("Plane"))
    plane.setParam("plane_w", .float(12.0))
    plane.setParam("plane_h", .float(12.0))
    plane.setParam("base_color", .string("#141C24FF"))
    plane.setParam("metallic", .float(0.15))
    plane.setParam("roughness", .float(0.08))

    let sun = Light3DNode(id: NodeID(), context: context)
    sun.setParam("type", .string("Directional"))
    sun.setParam("color", .string("#FFAA44FF"))
    sun.setParam("intensity", .float(16.0))
    sun.setParam("pos_x", .float(0.0))
    sun.setParam("pos_y", .float(3.0))
    sun.setParam("pos_z", .float(-8.0))

    let render = Render3DNode(id: NodeID(), context: context)
    #expect(render.defaultValue("exposure") == .float(1.0))
    #expect(render.defaultValue("tonemapping") == .string("ACES"))
    #expect(render.paramSpecs.contains(where: { $0.name == "exposure" }))
    #expect(render.paramSpecs.contains(where: { $0.name == "tonemapping" }))

    render.setParam("resolution", .string("Custom"))
    render.setParam("width", .float(320))
    render.setParam("height", .float(240))
    render.setParam("studio_floor", .bool(false))
    render.setParam("yaw", .float(0.0))
    render.setParam("pitch", .float(14.0))
    render.setParam("distance", .float(5.0))
    render.setSceneContext(models: [plane], lights: [sun.descriptor], lightRevision: sun.stageRevision, environment: nil, envRevision: 0)
    render.prewarmEnvironment()

    let cmd1 = try #require(context.queue.makeCommandBuffer())
    render.render(cmd1)
    cmd1.commit()
    cmd1.waitUntilCompleted()

    let tex1 = try #require(render.outputTexture)
    let bytes1 = readBGRA(tex1)
    var pureWhitePixels = 0
    var warmLuminousPixels = 0
    var sumLuma1 = 0.0
    for i in stride(from: 0, to: bytes1.count, by: 4) {
        let b = bytes1[i + 0], g = bytes1[i + 1], r = bytes1[i + 2]
        sumLuma1 += Double(r) + Double(g) + Double(b)
        if r == 255 && g == 255 && b == 255 { pureWhitePixels += 1 }
        if r > 170 && r > b + 5 { warmLuminousPixels += 1 }
    }
    #expect(warmLuminousPixels > 50, "Warm intense specular should compress smoothly into warm highlights")
    #expect(pureWhitePixels == 0, "ACES fitted highlight roll-off must not hard-clip specular highlights to RGB(255,255,255)")

    // Lower exposure reduces scene brightness smoothly
    render.setParam("exposure", .float(0.5))
    let cmd2 = try #require(context.queue.makeCommandBuffer())
    render.render(cmd2)
    cmd2.commit()
    cmd2.waitUntilCompleted()
    let bytes2 = readBGRA(try #require(render.outputTexture))
    var sumLuma2 = 0.0
    for i in stride(from: 0, to: bytes2.count, by: 4) {
        sumLuma2 += Double(bytes2[i + 0]) + Double(bytes2[i + 1]) + Double(bytes2[i + 2])
    }
    #expect(sumLuma2 < sumLuma1 * 0.85)
}

@MainActor
private func renderSync(_ render: Render3DNode, context: RenderContext) throws {
    let cmd = try #require(context.queue.makeCommandBuffer())
    render.render(cmd)
    cmd.commit()
    cmd.waitUntilCompleted()
}

@Test @MainActor func coastalSkyDomeGradientAndLiveTintUpdateWithoutIBLRebake() async throws {
    let context = try RenderContext()

    let env = Environment3DNode(id: NodeID(), context: context)
    env.setParam("preset", .string("Coastal Sky"))
    env.setParam("show_skybox", .bool(true))
    env.setParam("sky_horizon_color", .string("#FF7722FF"))
    env.setParam("sky_zenith_color", .string("#101830FF"))
    env.setParam("sun_color", .string("#FFCC66FF"))
    env.setParam("sun_elevation", .float(12.0))
    env.setParam("sun_azimuth", .float(0.0))

    let render = Render3DNode(id: NodeID(), context: context)
    render.setParam("resolution", .string("Custom"))
    render.setParam("width", .float(256))
    render.setParam("height", .float(256))
    render.setParam("studio_floor", .bool(false))
    render.setParam("show_skybox", .bool(true))
    render.setParam("yaw", .float(0.0))
    render.setParam("pitch", .float(5.0))
    render.setSceneContext(models: [], lights: [], lightRevision: 0, environment: env.descriptor, envRevision: env.stageRevision)
    render.prewarmEnvironment()
    let deadline = Date().addingTimeInterval(40.0)
    while render.isWaitingForIBL, Date() < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    #expect(!render.isWaitingForIBL, "Initial environment prewarm should complete")
    let revBefore = env.descriptor.textureRevision

    try renderSync(render, context: context)
    let tex1 = try #require(render.outputTexture)
    let horizonWarm = sampleCenterRGB(tex1, normX: 0.5, normY: 0.52)
    #expect(horizonWarm.r > horizonWarm.b + 30, "Warm amber coastal horizon should render warmly (got \(horizonWarm))")

    // Animate sky colors live: must NOT trigger an async cubemap re-bake!
    env.setParam("sky_horizon_color", .string("#11BBFFFF"))
    env.setParam("sky_zenith_color", .string("#061838FF"))
    env.setParam("sun_color", .string("#88EEFFFF"))
    #expect(env.descriptor.textureRevision == revBefore, "Live coastal sky color animation must not change equirect textureRevision")
    render.setSceneContext(models: [], lights: [], lightRevision: 0, environment: env.descriptor, envRevision: env.stageRevision)
    #expect(!render.isWaitingForIBL, "Live coastal sky color animation must not trigger async IBL cubemap re-bake")

    try renderSync(render, context: context)
    let tex2 = try #require(render.outputTexture)
    let horizonCool = sampleCenterRGB(tex2, normX: 0.5, normY: 0.52)
    #expect(horizonCool.b > horizonCool.r + 30, "Animated coastal sky horizon should shift to cool cyan-blue immediately (got \(horizonCool))")
}

@Test @MainActor func transmissiveMaterialRefractsDistinctBackgroundColors() throws {
    let context = try RenderContext()

    let glassSphere = try Shape3DNode(id: NodeID(), context: context)
    glassSphere.setParam("shape", .string("Sphere"))
    glassSphere.setParam("radius", .float(0.8))

    let glassMat = Material3DNode(id: NodeID(), context: context)
    glassMat.setParam("base_color", .string("#FFFFFFFF"))
    glassMat.setParam("metallic", .float(0.0))
    glassMat.setParam("roughness", .float(0.05))
    glassMat.setParam("transmission", .float(0.95))
    glassMat.setParam("ior", .float(1.54))
    glassMat.setParam("thickness", .float(0.6))
    glassSphere.materialOverride = glassMat.descriptor

    let backdrop = try Shape3DNode(id: NodeID(), context: context)
    backdrop.setParam("shape", .string("Plane"))
    backdrop.setParam("orientation", .string("XY"))
    backdrop.setParam("plane_w", .float(12.0))
    backdrop.setParam("plane_h", .float(12.0))
    backdrop.setParam("pos_z", .float(-2.5))
    backdrop.setParam("base_color", .string("#FF2211FF"))
    backdrop.setParam("emissive", .string("#FF2211FF"))
    backdrop.setParam("emissive_strength", .float(1.5))

    let render = Render3DNode(id: NodeID(), context: context)
    render.setParam("resolution", .string("Custom"))
    render.setParam("width", .float(256))
    render.setParam("height", .float(256))
    render.setParam("studio_floor", .bool(false))
    render.setParam("yaw", .float(0.0))
    render.setParam("pitch", .float(0.0))
    render.setParam("distance", .float(3.0))
    render.setSceneContext(models: [glassSphere, backdrop], lights: [], lightRevision: 0, environment: nil, envRevision: 0)

    let cmd1 = try #require(context.queue.makeCommandBuffer())
    render.render(cmd1)
    cmd1.commit()
    cmd1.waitUntilCompleted()
    let centerRed = sampleCenterRGB(try #require(render.outputTexture))
    #expect(centerRed.r > centerRed.b + 40, "Transmissive glass must transmit vivid red background instead of chalky grey (got \(centerRed))")

    // Switch background to vivid blue and confirm transmitted color tracks it
    backdrop.setParam("base_color", .string("#1144FFFF"))
    backdrop.setParam("emissive", .string("#1144FFFF"))
    render.setSceneContext(models: [glassSphere, backdrop], lights: [], lightRevision: 0, environment: nil, envRevision: 0)
    let cmd2 = try #require(context.queue.makeCommandBuffer())
    render.render(cmd2)
    cmd2.commit()
    cmd2.waitUntilCompleted()
    let centerBlue = sampleCenterRGB(try #require(render.outputTexture))
    #expect(centerBlue.b > centerBlue.r + 40, "Transmissive glass must transmit vivid blue background (got \(centerBlue))")
}

@Test @MainActor func light3DShadowControlsSSAOAndAerialFogWorkTogether() throws {
    let context = try RenderContext()

    let floor = try Shape3DNode(id: NodeID(), context: context)
    floor.setParam("shape", .string("Plane"))
    floor.setParam("plane_w", .float(40.0))
    floor.setParam("plane_h", .float(40.0))
    floor.setParam("pos_y", .float(-1.0))

    let nearBox = try Shape3DNode(id: NodeID(), context: context)
    nearBox.setParam("shape", .string("Box"))
    nearBox.setParam("pos_x", .float(-0.8))
    nearBox.setParam("pos_z", .float(0.0))
    nearBox.setParam("base_color", .string("#101012FF"))

    let farBox = try Shape3DNode(id: NodeID(), context: context)
    farBox.setParam("shape", .string("Box"))
    farBox.setParam("size_w", .float(3.0))
    farBox.setParam("size_h", .float(3.0))
    farBox.setParam("pos_x", .float(1.2))
    farBox.setParam("pos_z", .float(-18.0))
    farBox.setParam("base_color", .string("#101012FF"))

    let sun = Light3DNode(id: NodeID(), context: context)
    #expect(sun.paramSpecs.contains(where: { $0.name == "shadow_bias" }))
    #expect(sun.paramSpecs.contains(where: { $0.name == "shadow_normal_bias" }))
    #expect(sun.paramSpecs.contains(where: { $0.name == "shadow_frustum" }))
    sun.setParam("shadow_bias", .float(0.0004))
    sun.setParam("shadow_normal_bias", .float(0.012))
    sun.setParam("shadow_frustum", .float(14.0))
    #expect(abs(sun.descriptor.shadowFrustum - 14.0) < 0.01)

    let render = Render3DNode(id: NodeID(), context: context)
    render.setParam("resolution", .string("Custom"))
    render.setParam("width", .float(320))
    render.setParam("height", .float(240))
    render.setParam("studio_floor", .bool(false))
    render.setParam("ssao", .bool(true))
    render.setParam("yaw", .float(0.0))
    render.setParam("pitch", .float(4.0))
    render.setParam("distance", .float(3.5))
    render.setParam("fog_density", .float(0.0))
    render.setParam("fog_color", .string("#88CCFFFF"))
    render.setParam("fog_start", .float(5.0))
    render.setSceneContext(models: [floor, nearBox, farBox], lights: [sun.descriptor], lightRevision: sun.stageRevision, environment: nil, envRevision: 0)

    let cmdNoFog = try #require(context.queue.makeCommandBuffer())
    render.render(cmdNoFog)
    cmdNoFog.commit()
    cmdNoFog.waitUntilCompleted()
    let texNoFog = try #require(render.outputTexture)
    let farNoFog = sampleCenterRGB(texNoFog, normX: 0.56, normY: 0.45, radius: 2)
    let nearNoFog = sampleCenterRGB(texNoFog, normX: 0.35, normY: 0.45, radius: 2)

    render.setParam("fog_density", .float(0.14))
    let cmdFog = try #require(context.queue.makeCommandBuffer())
    render.render(cmdFog)
    cmdFog.commit()
    cmdFog.waitUntilCompleted()
    let texFog = try #require(render.outputTexture)
    let farFog = sampleCenterRGB(texFog, normX: 0.56, normY: 0.45, radius: 2)
    let nearFog = sampleCenterRGB(texFog, normX: 0.35, normY: 0.45, radius: 2)

    #expect(farFog.b > farNoFog.b + 50, "Distant geometry beyond fog_start must tint strongly toward fog_color")
    #expect(abs(nearFog.b - nearNoFog.b) < 12, "Foreground geometry inside fog_start must keep crisp contrast")
}

@Test @MainActor func modelVisibleParamAndMixNodeRenderCleanly() throws {
    let context = try RenderContext()

    let template = try Shape3DNode(id: NodeID(), context: context)
    template.setParam("shape", .string("Box"))
    template.setParam("base_color", .string("#FF4422FF"))
    #expect(template.paramSpecs.contains(where: { $0.name == "visible" }))
    #expect(template.defaultValue("visible") == .bool(true))

    let render = Render3DNode(id: NodeID(), context: context)
    render.setParam("resolution", .string("Custom"))
    render.setParam("width", .float(256))
    render.setParam("height", .float(256))
    render.setParam("studio_floor", .bool(false))
    render.setParam("background", .string("#000000FF"))

    template.setParam("visible", .bool(false))
    render.setSceneContext(models: [template], lights: [], lightRevision: 0, environment: nil, envRevision: 0)
    let cmdHidden = try #require(context.queue.makeCommandBuffer())
    render.render(cmdHidden)
    cmdHidden.commit()
    cmdHidden.waitUntilCompleted()
    let hiddenBytes = readBGRA(try #require(render.outputTexture))
    let maxHidden = hiddenBytes.enumerated().filter { $0.offset % 4 != 3 }.map(\.element).max() ?? 0
    #expect(maxHidden == 0, "Invisible Model3DNode/Shape3DNode must not render in Render3DNode")

    template.setParam("visible", .bool(true))
    render.setSceneContext(models: [template], lights: [], lightRevision: 0, environment: nil, envRevision: 0)
    let cmdShown = try #require(context.queue.makeCommandBuffer())
    render.render(cmdShown)
    cmdShown.commit()
    cmdShown.waitUntilCompleted()
    let shownBytes = readBGRA(try #require(render.outputTexture))
    let maxShown = shownBytes.enumerated().filter { $0.offset % 4 != 3 }.map(\.element).max() ?? 0
    #expect(maxShown > 50)

    // Verify MixNode compositing produces uniform clean output without tile artifacts
    let c1 = ColorNode(id: NodeID(), context: context)
    c1.setParam("color", .string("#3388CCFF"))
    let c2 = ColorNode(id: NodeID(), context: context)
    c2.setParam("color", .string("#221100FF"))
    let mix = try MixNode(id: NodeID(), context: context)
    mix.setParam("resolution", .string("1920×1080 (16:9)"))
    mix.setParam("layer1_blend", .string("Normal"))
    mix.setParam("layer2_blend", .string("Add"))
    let mc1 = try #require(context.queue.makeCommandBuffer())
    c1.render(mc1)
    c2.render(mc1)
    mc1.commit()
    mc1.waitUntilCompleted()
    mix.setInputs([
        "layer1": try #require(c1.outputTexture),
        "layer2": try #require(c2.outputTexture),
    ])
    let mc2 = try #require(context.queue.makeCommandBuffer())
    mix.render(mc2)
    mc2.commit()
    mc2.waitUntilCompleted()
    let mBytes = readBGRA(try #require(mix.outputTexture))
    // Spot-check corners & center across 1920x1080 tiles for uniform #5599CC (B=204, G=153, R=85)
    for idx in [0, (1080 * 960 + 960) * 4, (1080 * 1920 - 1) * 4] {
        #expect(abs(Int(mBytes[idx + 0]) - 204) <= 2)
        #expect(abs(Int(mBytes[idx + 1]) - 153) <= 2)
        #expect(abs(Int(mBytes[idx + 2]) - 85) <= 2)
    }
}

@Test @MainActor func hdrPostProcessBloomSpreadsBeforeToneMappingAndAgXWorks() throws {
    let context = try RenderContext()
    let hdrTex = try context.makeTarget(width: 64, height: 64, format: .rgba16Float)
    let outAgX = try context.makeTarget(width: 64, height: 64)
    let outACES = try context.makeTarget(width: 64, height: 64)
    let outNoBloom = try context.makeTarget(width: 64, height: 64)

    // Populate rgba16Float source with a bright HDR emitter core > 1.0 in center on pure black backdrop
    var halfPixels = [Float16](repeating: 0, count: 64 * 64 * 4)
    for y in 0..<64 {
        for x in 0..<64 {
            let idx = (y * 64 + x) * 4
            let inCore = (x >= 28 && x < 36 && y >= 28 && y < 36)
            halfPixels[idx + 0] = inCore ? Float16(8.0) : Float16(0.0)
            halfPixels[idx + 1] = inCore ? Float16(4.0) : Float16(0.0)
            halfPixels[idx + 2] = inCore ? Float16(1.5) : Float16(0.0)
            halfPixels[idx + 3] = Float16(1.0)
        }
    }
    halfPixels.withUnsafeBytes { raw in
        hdrTex.replace(region: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0, withBytes: raw.baseAddress!, bytesPerRow: 64 * 8)
    }

    let post = HDRPostProcess(device: context.device)
    let cmd = try #require(context.queue.makeCommandBuffer())
    post.encode(
        hdrSource: hdrTex,
        into: outAgX,
        settings: HDRPostProcessSettings(tonemapMode: .agx, exposure: 1.0, bloomEnabled: true, bloomIntensity: 0.9, bloomThreshold: 1.0, bloomRadius: 1.2),
        commandBuffer: cmd
    )
    post.encode(
        hdrSource: hdrTex,
        into: outACES,
        settings: HDRPostProcessSettings(tonemapMode: .aces, exposure: 1.0, bloomEnabled: true, bloomIntensity: 0.9, bloomThreshold: 1.0, bloomRadius: 1.2),
        commandBuffer: cmd
    )
    post.encode(
        hdrSource: hdrTex,
        into: outNoBloom,
        settings: HDRPostProcessSettings(tonemapMode: .agx, exposure: 1.0, bloomEnabled: false),
        commandBuffer: cmd
    )
    cmd.commit()
    cmd.waitUntilCompleted()

    let agxBytes = readBGRA(outAgX)
    let acesBytes = readBGRA(outACES)
    let noBloomBytes = readBGRA(outNoBloom)

    // Adjacent halo pixel (x=24, y=32) was 0.0 in HDR source, must glow with Bloom ON and stay 0 with Bloom OFF
    let haloIdx = (32 * 64 + 24) * 4
    let haloAgX = Int(agxBytes[haloIdx]) + Int(agxBytes[haloIdx + 1]) + Int(agxBytes[haloIdx + 2])
    let haloNoBloom = Int(noBloomBytes[haloIdx]) + Int(noBloomBytes[haloIdx + 1]) + Int(noBloomBytes[haloIdx + 2])
    #expect(haloAgX > 5, "Jimenez HDR bloom must spread energy into adjacent dark halo pixels")
    #expect(haloNoBloom == 0, "Without bloom, unlit adjacent pixels must remain black")

    // Center pixel in AgX vs ACES should differ meaningfully and avoid hard clipping under AgX/ACES
    let centerIdx = (32 * 64 + 32) * 4
    let agxR = agxBytes[centerIdx + 2]
    let acesR = acesBytes[centerIdx + 2]
    #expect(agxR > 180 && acesR > 180)
    #expect(acesR < 255)
    #expect(agxBytes != acesBytes, "AgX and ACES curves should produce distinct color reproduction")
}

@Test @MainActor func srgbLoaderAudit60AndSatinOnlyTopologyAndInstancesAudit64() throws {
    let context = try RenderContext()

    // 1. Minimal valid GLB with a 1x1 PNG texture used as baseColor, emissive, normal, and metallicRoughness
    let pngBase64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"
    let pngData = try #require(Data(base64Encoded: pngBase64))

    // Vertex positions (3 floats * 3), UVs (2 floats * 3), indices (3 UInt16 + 2 pad bytes -> 4-byte aligned)
    var binData = Data()
    func appendF(_ v: Float) {
        var le = v.bitPattern.littleEndian
        withUnsafeBytes(of: &le) { binData.append(contentsOf: $0) }
    }
    func appendU16(_ v: UInt16) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { binData.append(contentsOf: $0) }
    }
    for f: Float in [-0.5, -0.5, 0,  0.5, -0.5, 0,  0, 0.5, 0] { appendF(f) } // 36 bytes
    for f: Float in [0, 0,  1, 0,  0.5, 1] { appendF(f) }                     // 24 bytes (offset 36)
    for idx: UInt16 in [0, 1, 2, 0] { appendU16(idx) }                         // 8 bytes (offset 60)
    let imgOffset = binData.count                                               // 68 bytes
    binData.append(pngData)
    while binData.count % 4 != 0 { binData.append(0) }

    let json: [String: Any] = [
        "asset": ["version": "2.0"],
        "scenes": [["nodes": [0]]],
        "nodes": [["mesh": 0]],
        "buffers": [["byteLength": binData.count]],
        "bufferViews": [
            ["buffer": 0, "byteOffset": 0, "byteLength": 36],
            ["buffer": 0, "byteOffset": 36, "byteLength": 24],
            ["buffer": 0, "byteOffset": 60, "byteLength": 6],
            ["buffer": 0, "byteOffset": imgOffset, "byteLength": pngData.count],
        ],
        "accessors": [
            ["bufferView": 0, "componentType": 5126, "count": 3, "type": "VEC3"],
            ["bufferView": 1, "componentType": 5126, "count": 3, "type": "VEC2"],
            ["bufferView": 2, "componentType": 5123, "count": 3, "type": "SCALAR"],
        ],
        "images": [["bufferView": 3, "mimeType": "image/png"]],
        "textures": [["source": 0]],
        "materials": [[
            "pbrMetallicRoughness": [
                "baseColorTexture": ["index": 0],
                "metallicRoughnessTexture": ["index": 0],
            ],
            "normalTexture": ["index": 0],
            "emissiveTexture": ["index": 0],
        ]],
        "meshes": [[
            "primitives": [[
                "attributes": ["POSITION": 0, "TEXCOORD_0": 1],
                "indices": 2,
                "material": 0,
            ]],
        ]],
    ]
    var jsonBytes = try JSONSerialization.data(withJSONObject: json)
    while jsonBytes.count % 4 != 0 { jsonBytes.append(0x20) }

    var glb = Data()
    func appendU32(_ v: UInt32) {
        var le = v.littleEndian
        withUnsafeBytes(of: &le) { glb.append(contentsOf: $0) }
    }
    appendU32(0x46546C67) // "glTF"
    appendU32(2)
    appendU32(UInt32(12 + 8 + jsonBytes.count + 8 + binData.count))
    appendU32(UInt32(jsonBytes.count))
    appendU32(0x4E4F534A) // "JSON"
    glb.append(jsonBytes)
    appendU32(UInt32(binData.count))
    appendU32(0x004E4942) // "BIN"
    glb.append(binData)

    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("krama-srgb-test-\(UUID().uuidString).glb")
    try glb.write(to: tmp)
    defer { try? FileManager.default.removeItem(at: tmp) }

    let loaded = try Model3DLoader.load(url: tmp, device: context.device)
    let mat = try #require(loaded.materials.first)
    let bc = try #require(mat.baseColorMap)
    let em = try #require(mat.emissiveMap)
    let nrm = try #require(mat.normalMap)
    let rgh = try #require(mat.roughnessMap)
    #expect(bc.pixelFormat == .rgba8Unorm_srgb || bc.pixelFormat == .bgra8Unorm_srgb, "Audit #60: baseColor must load as sRGB")
    #expect(em.pixelFormat == .rgba8Unorm_srgb || em.pixelFormat == .bgra8Unorm_srgb, "Audit #60: emissive must load as sRGB")
    #expect(nrm.pixelFormat == .rgba8Unorm || nrm.pixelFormat == .bgra8Unorm, "Normal map must stay linear")
    #expect(rgh.pixelFormat == .rgba8Unorm || rgh.pixelFormat == .bgra8Unorm, "Metallic/roughness map must stay linear")

    // 2. Audit #64 + MSAA -> MRT switching + retired custom renderer verification
    let shape = try Shape3DNode(id: NodeID(), context: context)
    shape.setParam("shape", .string("Box"))
    shape.setParam("base_color", .string("#44AAFFFF"))
    let cmdStand = try #require(context.queue.makeCommandBuffer())
    shape.render(cmdStand)
    cmdStand.commit()
    cmdStand.waitUntilCompleted()
    #expect(shape.outputTexture != nil)

    let stage = try Stage3DRenderer(context: context)
    stage.setPixelSize(width: 256, height: 144)
    let cam = Stage3DCamera()

    // Default 4× MSAA render -> topology switch to .points & instanceCount = 4 -> 1× MRT SSAO switch
    shape.setParam("instance_count", .float(4))
    let cmdA = try #require(context.queue.makeCommandBuffer())
    stage.render(
        models: [shape],
        selectedIDs: [],
        primarySelectedID: nil,
        camera: cam,
        renderPass: "lit",
        satinOptions: SatinStageOptions(tonemapMode: .agx, bloom: true, ssao: false),
        showGrid: true,
        showAxes: true,
        backgroundHex: "#12151C",
        accentColor: RGBColor(r: 0.3, g: 0.7, b: 1.0),
        on: cmdA
    )
    cmdA.commit()
    cmdA.waitUntilCompleted()
    #expect(stage.isUsingMRT == false)

    shape.setParam("topology", .string(Model3DNode.TopologyMode.points.rawValue))
    shape.setParam("instance_spread", .float(2.2))
    let cmdB = try #require(context.queue.makeCommandBuffer())
    stage.render(
        models: [shape],
        selectedIDs: [],
        primarySelectedID: nil,
        camera: cam,
        renderPass: "lit",
        satinOptions: SatinStageOptions(tonemapMode: .aces, bloom: true, ssao: true),
        showGrid: true,
        showAxes: true,
        backgroundHex: "#12151C",
        accentColor: RGBColor(r: 0.3, g: 0.7, b: 1.0),
        on: cmdB
    )
    cmdB.commit()
    cmdB.waitUntilCompleted()
    #expect(stage.isUsingMRT == true)
    #expect(stage.outputTexture != nil)

    // 3. PassNode Depth / Normal / Edge / ID through Satin
    let passNode = PassNode(id: NodeID(), context: context)
    shape.setParam("topology", .string(Model3DNode.TopologyMode.triangles.rawValue))
    for kind: PassNode.PassKind in [.depth, .normal, .edge, .id] {
        let cmdP = try #require(context.queue.makeCommandBuffer())
        passNode.renderPass(kind, models: [shape], camera: cam, on: cmdP)
        cmdP.commit()
        cmdP.waitUntilCompleted()
        let tex = try #require(passNode.outputTexture)
        let bytes = readBGRA(tex)
        let maxC = bytes.enumerated().filter { $0.offset % 4 != 3 }.map(\.element).max() ?? 0
        #expect(maxC > 20, "PassNode \(kind.rawValue) via Satin must produce visible output")
    }
}

@MainActor
@Test func cloneNodeGPUFalloffShapesModifiersAndHighScaleComputeWork() throws {
    let context = try RenderContext()
    let clone = try CloneNode(id: NodeID(), context: context)
    let box = try Shape3DNode(id: NodeID(), context: context)
    clone.setGeometryInputs(["geometry": (box.outputGeometry, box.outputGeometryRevision)])

    func dispatch(_ node: CloneNode) throws {
        let cb = try #require(context.queue.makeCommandBuffer())
        node.encodeCompute(on: cb, parentModelMatrix: matrix_identity_float4x4)
        cb.commit()
        cb.waitUntilCompleted()
    }

    // 1. Line of 5 copies at x = -4, -2, 0, +2, +4
    clone.setParam("mode", .string("Line"))
    clone.setParam("count", .float(5))
    clone.setParam("spacing_x", .float(2.0))
    clone.setParam("falloff_shape", .string("Sphere"))
    clone.setParam("falloff_center_x", .float(0.0))
    clone.setParam("falloff_radius", .float(3.0))
    clone.setParam("falloff_softness", .float(0.5))
    clone.setParam("falloff_offset_y", .float(5.0))
    clone.setParam("falloff_rot_y", .float(90.0))
    clone.setParam("falloff_scale", .float(1.0))
    clone.setParam("falloff_color", .string("#FF2200"))
    clone.setParam("falloff_color_amount", .float(1.0))
    try dispatch(clone)

    let outer = try #require(clone.readComputedInstance(at: 0))   // x = -4 (outside radius 3 -> w = 0)
    let mid   = try #require(clone.readComputedInstance(at: 1))   // x = -2 (inside soft ramp -> 0 < w < 1)
    let center = try #require(clone.readComputedInstance(at: 2))  // x = 0  (at center -> w = 1)

    // Offset check
    #expect(abs(outer.modelMatrix.columns.3.y - 0.0) < 1e-4)
    #expect(mid.modelMatrix.columns.3.y > 0.5 && mid.modelMatrix.columns.3.y < 4.5)
    #expect(abs(center.modelMatrix.columns.3.y - 5.0) < 1e-4)

    // Scale check (base scale = 1.0, falloff_scale = +1.0 -> outer=1.0, center=2.0)
    let outerCol0 = outer.modelMatrix.columns.0
    let centerCol0 = center.modelMatrix.columns.0
    #expect(abs(simd_length(SIMD3(outerCol0.x, outerCol0.y, outerCol0.z)) - 1.0) < 1e-4)
    #expect(abs(simd_length(SIMD3(centerCol0.x, centerCol0.y, centerCol0.z)) - 2.0) < 1e-4)

    // Rotation check (center rotated 90° around Y -> column 0 points along -Z or +Z, x ≈ 0)
    #expect(abs(outer.modelMatrix.columns.0.x - 1.0) < 1e-4)
    #expect(abs(center.modelMatrix.columns.0.x) < 1e-3 && abs(abs(center.modelMatrix.columns.0.z) - 2.0) < 1e-3)

    // Color check (outer = white (1,1,1), center = warm red (r > 0.9, b < 0.05))
    #expect(outer.color.x > 0.99 && outer.color.y > 0.99 && outer.color.z > 0.99)
    #expect(center.color.x > 0.95 && center.color.z < 0.05)

    // 2. Box falloff on a 3D grid corner vs sphere
    clone.setParam("falloff_shape", .string("Box"))
    clone.setParam("falloff_softness", .float(0.0))
    clone.setParam("falloff_radius", .float(2.1))
    try dispatch(clone)
    let boxOuter = try #require(clone.readComputedInstance(at: 0)) // |x|=4 > 2.1 -> w=0
    let boxMid = try #require(clone.readComputedInstance(at: 1))   // |x|=2 <= 2.1 -> w=1
    #expect(abs(boxOuter.modelMatrix.columns.3.y) < 1e-4)
    #expect(abs(boxMid.modelMatrix.columns.3.y - 5.0) < 1e-4)

    // 3. Plane falloff sweeping across x = 0 (x < 0 gets w=1, x > 0 gets w=0)
    clone.setParam("falloff_shape", .string("Plane"))
    clone.setParam("falloff_center_x", .float(0.0))
    clone.setParam("falloff_radius", .float(2.0))
    clone.setParam("falloff_softness", .float(0.5))
    try dispatch(clone)
    let leftSide = try #require(clone.readComputedInstance(at: 0))  // x = -4 -> w = 1
    let rightSide = try #require(clone.readComputedInstance(at: 4)) // x = +4 -> w = 0
    #expect(abs(leftSide.modelMatrix.columns.3.y - 5.0) < 1e-4)
    #expect(abs(rightSide.modelMatrix.columns.3.y - 0.0) < 1e-4)

    // 4. Noise falloff produces varied non-constant weights across copies
    clone.setParam("falloff_shape", .string("Noise"))
    clone.setParam("falloff_softness", .float(1.0))
    clone.setParam("falloff_noise_scale", .float(0.9))
    try dispatch(clone)
    let ys = try (0..<5).map { try #require(clone.readComputedInstance(at: $0)).modelMatrix.columns.3.y }
    let minY = ys.min() ?? 0, maxY = ys.max() ?? 0
    #expect(maxY - minY > 0.1, "Noise falloff should vary across copies (got \(ys))")

    // 5. Render colored falloff through Satin PBR and verify red tint appears in output pixels
    clone.setParam("falloff_shape", .string("Sphere"))
    clone.setParam("falloff_radius", .float(10.0))
    clone.setParam("falloff_softness", .float(0.0))
    clone.setParam("falloff_offset_y", .float(0.0))
    clone.setParam("falloff_rot_y", .float(0.0))
    clone.setParam("falloff_scale", .float(0.0))
    clone.setParam("falloff_color", .string("#FF1000"))
    clone.setParam("falloff_color_amount", .float(1.0))
    clone.setPixelSize(width: 128, height: 128)
    clone.setParam("show_grid", .bool(false))
    clone.setParam("show_axes", .bool(false))
    let rcb = try #require(context.queue.makeCommandBuffer())
    clone.render(rcb)
    rcb.commit()
    rcb.waitUntilCompleted()
    let tex = try #require(clone.outputTexture)
    var px = [UInt8](repeating: 0, count: tex.width * tex.height * 4)
    tex.getBytes(&px, bytesPerRow: tex.width * 4, from: MTLRegionMake2D(0, 0, tex.width, tex.height), mipmapLevel: 0)
    var redDominantPixels = 0
    for i in stride(from: 0, to: px.count, by: 4) {
        let b = Int(px[i]), g = Int(px[i + 1]), r = Int(px[i + 2])
        if r > 90 && r > g + 40 && r > b + 40 { redDominantPixels += 1 }
    }
    #expect(redDominantPixels > 40, "Expected red-tinted clones via GPU per-instance falloff color, got \(redDominantPixels) pixels")

    // 6. High-scale GPU compute benchmark: 200,000 copies updated with moving falloff on GPU
    clone.setParam("mode", .string("Scatter"))
    clone.setParam("count", .float(200_000))
    clone.setParam("spacing_x", .float(20.0))
    clone.setParam("spacing_y", .float(20.0))
    clone.setParam("spacing_z", .float(20.0))
    clone.setParam("falloff_offset_y", .float(2.0))
    #expect(clone.activeInstanceCount == 200_000)
    let t0 = Date()
    clone.setParam("falloff_center_x", .float(1.5))
    try dispatch(clone)
    let elapsed = Date().timeIntervalSince(t0)
    #expect(elapsed < 1.0, "200K GPU clone falloff update should finish quickly (took \(elapsed)s)")
    let last = try #require(clone.readComputedInstance(at: 199_999))
    #expect(last.modelMatrix.columns.3.x.isFinite && last.color.x.isFinite)
}
