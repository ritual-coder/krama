import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

@MainActor @Test func shaderDrawsReloadsAndKeepsLastGoodFrameOnError() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let file = build.appendingPathComponent("test-shader.metal")
    try "float4 krama(float2 uv, KramaInfo k) { return float4(uv.x, uv.y, 0, 1); }\n".write(to: file, atomically: true, encoding: .utf8)

    let context = try RenderContext()
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    node.setPixelSize(width: 64, height: 32)
    func pixel(_ x: Int, _ y: Int) throws -> [UInt8] {  // BGRA
        try renderAndWait(node, context)
        let texture = try #require(node.outputTexture)
        var p = [UInt8](repeating: 0, count: 4)
        texture.getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return p
    }
    // uv (0, 0) is the bottom left: the top-left pixel is green, the bottom-right red.
    let topLeft = try pixel(0, 0), bottomRight = try pixel(63, 31)
    #expect(topLeft[1] > 240 && topLeft[2] < 15, "top left \(topLeft)")
    #expect(bottomRight[2] > 240 && bottomRight[1] < 15, "bottom right \(bottomRight)")
    #expect(node.errorText == nil)

    // A typo on line 2 of the file: the error names that line, and the old shader keeps drawing.
    try await node.compile("float4 krama(float2 uv, KramaInfo k) {\n  return float4(oops, 0, 0, 1); }\n")
    #expect(node.errorText?.hasPrefix("line 2: ") == true, "\(node.errorText ?? "nil")")
    #expect(node.errorText?.contains("oops") == true)
    #expect(try pixel(0, 0)[1] > 240)

    // Fixed: the new shader is swapped in and the error clears.
    try await node.compile("float4 krama(float2 uv, KramaInfo k) { return float4(0, 0, 1, 1); }\n")
    #expect(node.errorText == nil)
    #expect(try pixel(0, 0)[0] > 240)  // blue

    // A broken file cannot start a shader node: there is no good frame to keep.
    let bad = build.appendingPathComponent("test-shader-bad.metal")
    try "float4 krama(float2 uv, KramaInfo k) { return nope; }\n".write(to: bad, atomically: true, encoding: .utf8)
    #expect(throws: RenderError.self) { try ShaderNode(id: NodeID(), url: bad, context: context) }
}

@MainActor @Test func shaderHeaderSettingsReachTheCodeAndSurviveReload() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let file = build.appendingPathComponent("test-shader-settings.metal")
    let header = """
        /* krama
        [settings.level]
        type = "number"
        range = "0...1"
        default = 0.5
        [settings.color]
        type = "colour"
        default = "#0000FF"
        [settings.on]
        type = "switch"
        */

        """
    // Red channel = level, blue from the colour, green = the switch.
    try (header + "float4 krama(float2 uv, KramaInfo k, KramaSettings s) { return float4(s.level, s.on, s.color.b, 1); }\n")
        .write(to: file, atomically: true, encoding: .utf8)
    let context = try RenderContext()
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    node.setPixelSize(width: 4, height: 4)
    func pixel() throws -> [UInt8] {  // BGRA
        try renderAndWait(node, context)
        var p = [UInt8](repeating: 0, count: 4)
        try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return p
    }
    #expect(node.paramSpecs.map(\.name) == ["level", "color", "on", "paused", "speed"])
    var p = try pixel()
    #expect(p[0] > 250 && (126...129).contains(p[2]) && p[1] < 3, "\(p)")
    node.setParam("level", .float(1)); node.setParam("on", .bool(true)); node.setParam("color", .string("#000000"))
    p = try pixel()
    #expect(p[2] > 250 && p[1] > 250 && p[0] < 3, "\(p)")

    // Reload: `level` gets a smaller range (1 no longer fits: back to default), `on` stays,
    // `color` is removed, `gain` is new.
    let reloaded = """
        /* krama
        [settings.level]
        type = "number"
        range = "0...0.8"
        default = 0.2
        [settings.on]
        type = "switch"
        [settings.gain]
        type = "number"
        range = "0...1"
        default = 1
        */
        float4 krama(float2 uv, KramaInfo k, KramaSettings s) { return float4(s.level, s.on, s.gain, 1); }
        """
    try await node.compile(reloaded)
    #expect(node.errorText == nil, "\(node.errorText ?? "")")
    #expect(node.paramSpecs.map(\.name) == ["level", "on", "gain", "paused", "speed"])
    #expect(node.paramValue("level") == .float(0.2) && node.paramValue("on") == .bool(true) && node.paramValue("gain") == .float(1))
    #expect(node.paramValue("color") == nil)

    // A broken header: the error is shown with its line, and since the code uses the
    // settings it does not compile, so the last good program keeps drawing.
    try await node.compile(reloaded.replacingOccurrences(of: "range = \"0...1\"", with: "range = \"1...0\""))
    #expect(node.errorText?.hasPrefix("settings header: line 8: range must") == true, "\(node.errorText ?? "")")
    #expect(node.paramSpecs.map(\.name) == ["level", "on", "gain", "paused", "speed"])
}

@MainActor @Test func glslShadertoyFileDrawsWithSettingsAndErrors() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let file = build.appendingPathComponent("test-shader.glsl")
    let source = """
        /* krama
        [settings.shade]
        type = "colour"
        default = "#0000FF"
        [settings.level]
        type = "number"
        range = "0...1"
        default = 1
        */
        void mainImage(out vec4 fragColor, in vec2 fragCoord) {
            vec2 uv = fragCoord / iResolution.xy;
            // red follows x, green follows y (bottom left is 0), blue from the colour setting.
            fragColor = vec4(uv.x * level, uv.y * level, shade.b, 1.0);
        }
        """
    try source.write(to: file, atomically: true, encoding: .utf8)
    let context = try RenderContext()
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    #expect(node.glsl && node.errorText == nil)
    #expect(node.paramSpecs.map(\.name) == ["shade", "level", "paused", "speed"])
    node.setPixelSize(width: 64, height: 32)
    func pixel(_ x: Int, _ y: Int) throws -> [UInt8] {  // BGRA
        try renderAndWait(node, context)
        var p = [UInt8](repeating: 0, count: 4)
        try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return p
    }
    let topLeft = try pixel(0, 0), bottomRight = try pixel(63, 31)
    #expect(topLeft[1] > 240 && topLeft[2] < 10 && topLeft[0] > 250, "top left \(topLeft)")        // green + blue
    #expect(bottomRight[2] > 240 && bottomRight[1] < 10, "bottom right \(bottomRight)")           // red
    node.setParam("level", .float(0)); node.setParam("shade", .string("#000000"))
    let dark = try pixel(63, 31)
    #expect(dark[0] < 3 && dark[1] < 3 && dark[2] < 3, "\(dark)")

    // A typo on line 13 of the file: reported on that line; the last good program stays.
    try await node.compile(source.replacingOccurrences(of: "fragColor = vec4(", with: "fragColor = vec4(oops + "))
    #expect(node.errorText?.hasPrefix("line 13: ") == true, "\(node.errorText ?? "nil")")
    #expect(node.errorText?.contains("oops") == true)
    #expect(try pixel(63, 31)[2] < 3)

    // A syntax error has no token to quote: the message starts with the problem itself.
    try await node.compile(source.replacingOccurrences(of: "vec2 uv = fragCoord / iResolution.xy;", with: "vec2 uv = ;"))
    #expect(node.errorText?.hasPrefix("line 11: syntax error") == true, "\(node.errorText ?? "nil")")
}

@MainActor @Test func isfShaderRunsWithItsInputsAndBuiltins() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let file = build.appendingPathComponent("test-shader.fs")
    let source = """
        /*{
            "ISFVSN": "2",
            "INPUTS": [
                { "NAME": "level", "TYPE": "float", "MIN": 0, "MAX": 1, "DEFAULT": 1 },
                { "NAME": "useBlue", "TYPE": "bool", "DEFAULT": 0 },
                { "NAME": "mode", "TYPE": "long", "VALUES": [3, 7], "LABELS": ["three", "seven"], "DEFAULT": 3 },
                { "NAME": "tone", "TYPE": "color", "DEFAULT": [0, 0, 0, 1] },
                { "NAME": "where", "TYPE": "point2D", "DEFAULT": [32, 16], "MIN": [0, 0], "MAX": [64, 32] }
            ]
        }*/
        void main() {
            vec2 uv = isf_FragNormCoord;  // 0..1, bottom left is 0
            float blue = useBlue ? 1.0 : (mode == 7 ? 0.5 : tone.b);
            gl_FragColor = vec4(uv.x * level, uv.y * level * step(where.x, RENDERSIZE.x), blue, 1.0);
        }
        """
    try source.write(to: file, atomically: true, encoding: .utf8)
    let context = try RenderContext()
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    #expect(node.language == .isf && node.errorText == nil, "\(node.errorText ?? "")")
    #expect(node.paramSpecs.map(\.name) == ["level", "useBlue", "mode", "tone", "where_x", "where_y", "paused", "speed"])
    node.setPixelSize(width: 64, height: 32)
    func pixel(_ x: Int, _ y: Int) throws -> [UInt8] {  // BGRA
        try renderAndWait(node, context)
        var p = [UInt8](repeating: 0, count: 4)
        try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return p
    }
    var topLeft = try pixel(0, 0)
    #expect(topLeft[1] > 240 && topLeft[2] < 10 && topLeft[0] < 3, "top left \(topLeft)")   // green, no blue
    #expect(try pixel(63, 31)[2] > 240)                                                     // bottom right red
    node.setParam("mode", .string("seven"))                                                  // long sends its VALUE 7
    #expect((126...129).contains(try pixel(0, 0)[0]))
    node.setParam("useBlue", .bool(true))
    #expect(try pixel(0, 0)[0] > 250)
    node.setParam("useBlue", .bool(false)); node.setParam("mode", .string("three")); node.setParam("tone", .string("#0000FF"))
    #expect(try pixel(0, 0)[0] > 250)                                                       // colour reaches the code
    node.setParam("where_x", .float(64)); node.setParam("level", .float(1))
    topLeft = try pixel(0, 0)
    #expect(topLeft[1] > 240, "\(topLeft)")                                                 // step(64, 64) = 1: point reaches

    // A typo on line 12 of the file is reported on that line.
    try await node.compile(source.replacingOccurrences(of: "vec2 uv = isf_FragNormCoord;", with: "vec2 uv = nope;"))
    #expect(node.errorText?.hasPrefix("line 12: ") == true, "\(node.errorText ?? "nil")")
}

@MainActor @Test func isfImageInputSamplesTheWiredPictureTheRightWayUp() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let file = build.appendingPathComponent("test-shader-image.fs")
    let source = """
        /*{ "INPUTS": [ { "NAME": "inputImage", "TYPE": "image" }, { "NAME": "gain", "TYPE": "float", "DEFAULT": 1 } ] }*/
        void main() {
            vec4 c = IMG_THIS_PIXEL(inputImage) * gain;
            // green marks a 4x2 picture, read back through IMG_SIZE
            gl_FragColor = vec4(c.r, IMG_SIZE(inputImage) == vec2(4.0, 2.0) ? 1.0 : 0.0, c.b, 1.0);
        }
        """
    try source.write(to: file, atomically: true, encoding: .utf8)
    let context = try RenderContext()
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    #expect(node.imageInputs == ["inputImage"] && node.errorText == nil, "\(node.errorText ?? "")")
    #expect(node.paramSpecs.map(\.name) == ["gain", "paused", "speed"])  // the image is a port, not a setting

    // A 4x2 picture, top row red, bottom row blue (BGRA, top row first as every node's output is).
    let picture = try context.makeTarget(width: 4, height: 2)
    let red: [UInt8] = [0, 0, 255, 255], blue: [UInt8] = [255, 0, 0, 255]
    picture.replace(region: MTLRegionMake2D(0, 0, 4, 2), mipmapLevel: 0,
                    withBytes: Array(repeating: red, count: 4).flatMap { $0 } + Array(repeating: blue, count: 4).flatMap { $0 }, bytesPerRow: 16)
    node.setPixelSize(width: 8, height: 8)
    func pixel(_ x: Int, _ y: Int) throws -> [UInt8] {  // BGRA
        try renderAndWait(node, context)
        var p = [UInt8](repeating: 0, count: 4)
        try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return p
    }
    // Nothing wired: transparent black, and the size is 1x1.
    var top = try pixel(0, 0)
    #expect(top[0] < 3 && top[1] < 3 && top[2] < 3, "\(top)")

    node.setInputs(["inputImage": picture])
    top = try pixel(0, 0)
    let bottom = try pixel(7, 7)
    #expect(top[2] > 250 && top[0] < 3 && top[1] > 250, "top \(top)")            // red on top, IMG_SIZE 4x2
    #expect(bottom[0] > 250 && bottom[2] < 3, "bottom \(bottom)")               // blue below
    node.setParam("gain", .float(0))
    #expect(try pixel(0, 0)[2] < 3)

    // texture2D with ISF coordinates reads the same way up.
    try await node.compile(source.replacingOccurrences(of: "IMG_THIS_PIXEL(inputImage)", with: "texture2D(inputImage, isf_FragNormCoord)"))
    #expect(node.errorText == nil, "\(node.errorText ?? "")")
    node.setParam("gain", .float(1))
    #expect(try pixel(0, 0)[2] > 250 && (try pixel(7, 7))[0] > 250)
}

@MainActor @Test func isfPassesDrawIntoBuffersAndPersistentOnesKeepTheLastFrame() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let file = build.appendingPathComponent("test-shader-passes.fs")
    // Pass 0 adds 0.25 red to the persistent buffer `acc` each frame (reading its own last
    // frame); pass 1 draws `greens`; pass 2 shows acc's red, greens' green, and blue from PASSINDEX.
    let source = """
        /*{
            "PASSES": [ { "TARGET": "acc", "PERSISTENT": true }, { "TARGET": "greens" }, {} ]
        }*/
        void main() {
            if (PASSINDEX == 0) {
                gl_FragColor = vec4(IMG_THIS_PIXEL(acc).r + 0.25, 0.0, 0.0, 1.0);
            } else if (PASSINDEX == 1) {
                gl_FragColor = vec4(0.0, 0.5, 0.0, 1.0);
            } else {
                gl_FragColor = vec4(IMG_THIS_PIXEL(acc).r, IMG_THIS_PIXEL(greens).g, float(PASSINDEX) / 2.0, 1.0);
            }
        }
        """
    try source.write(to: file, atomically: true, encoding: .utf8)
    let context = try RenderContext()
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    #expect(node.errorText == nil, "\(node.errorText ?? "")")
    #expect(node.imageInputs.isEmpty)  // buffers are not ports
    node.setPixelSize(width: 8, height: 8)
    func pixel() throws -> [UInt8] {  // BGRA
        try renderAndWait(node, context)
        var p = [UInt8](repeating: 0, count: 4)
        try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(3, 3, 1, 1), mipmapLevel: 0)
        return p
    }
    var p = try pixel()
    #expect((62...66).contains(p[2]) && (126...129).contains(p[1]) && p[0] > 250, "frame 1 \(p)")  // red 0.25
    p = try pixel()
    #expect((126...129).contains(p[2]), "frame 2 \(p)")                                            // red 0.5: kept
    _ = try pixel(); p = try pixel()
    #expect(p[2] > 250, "frame 4 \(p)")                                                              // red 1.0

    // A new size starts the buffers again from black.
    node.setPixelSize(width: 4, height: 4)
    p = try pixel()
    #expect((62...66).contains(p[2]), "after resize \(p)")
}

@MainActor @Test func isfFeedbackThatFadesReachesBlack() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let file = build.appendingPathComponent("test-shader-fade.fs")
    // 0.05 red, then 10 % darker each frame: in 8 bits it would stop at about 5/255.
    try """
        /*{ "PASSES": [ { "TARGET": "acc", "PERSISTENT": true }, {} ] }*/
        void main() {
            if (PASSINDEX == 0) { gl_FragColor = FRAMEINDEX == 0 ? vec4(0.05, 0.0, 0.0, 1.0) : IMG_THIS_PIXEL(acc) * 0.9; }
            else { gl_FragColor = vec4(IMG_THIS_PIXEL(acc).r * 20.0, 0.0, 0.0, 1.0); }
        }
        """.write(to: file, atomically: true, encoding: .utf8)
    let context = try RenderContext()
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    node.setPixelSize(width: 4, height: 4)
    var p = [UInt8](repeating: 0, count: 4)
    for _ in 0..<60 { try renderAndWait(node, context) }
    try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(1, 1, 1, 1), mipmapLevel: 0)
    #expect(p[2] < 3, "\(p)")  // red x20 shown: an 8-bit buffer stuck at 5/255 would show about 100
}

@MainActor @Test func isfImportedPictureIsReadFromTheShadersFolder() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let context = try RenderContext()
    // A 2x2 picture next to the shader: top row red, bottom row blue (BGRA).
    let picture = try context.makeTarget(width: 2, height: 2)
    picture.replace(region: MTLRegionMake2D(0, 0, 2, 2), mipmapLevel: 0,
                    withBytes: [0, 0, 255, 255, 0, 0, 255, 255, 255, 0, 0, 255, 255, 0, 0, 255] as [UInt8], bytesPerRow: 8)
    try writePNG(picture, to: build.appendingPathComponent("test-imported.png"))
    let file = build.appendingPathComponent("test-shader-imported.fs")
    let source = """
        /*{ "IMPORTED": { "pic": { "PATH": "test-imported.png" } } }*/
        void main() { gl_FragColor = IMG_THIS_PIXEL(pic); }
        """
    try source.write(to: file, atomically: true, encoding: .utf8)
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    #expect(node.imageInputs.isEmpty)  // not a port
    node.setPixelSize(width: 8, height: 8)
    func pixel(_ x: Int, _ y: Int) throws -> [UInt8] {  // BGRA
        try renderAndWait(node, context)
        var p = [UInt8](repeating: 0, count: 4)
        try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return p
    }
    #expect(try pixel(1, 1)[2] > 250 && (try pixel(6, 6))[0] > 250)  // red on top, blue below

    // A reload naming a missing picture is refused; the last good one keeps drawing.
    try await node.compile(source.replacingOccurrences(of: "test-imported.png", with: "nope.png"))
    #expect(node.errorText == "IMPORTED pic: cannot read nope.png", "\(node.errorText ?? "nil")")
    #expect(try pixel(1, 1)[2] > 250)
    // A shader whose picture is missing cannot start.
    let bad = build.appendingPathComponent("test-shader-imported-bad.fs")
    try source.replacingOccurrences(of: "test-imported.png", with: "nope.png").write(to: bad, atomically: true, encoding: .utf8)
    #expect(throws: RenderError.self) { try ShaderNode(id: NodeID(), url: bad, context: context) }
}

@MainActor @Test func isfVertexShaderPassesVaryingsToTheFragmentShader() async throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let file = build.appendingPathComponent("test-shader-vertex.fs"), vertexFile = build.appendingPathComponent("test-shader-vertex.vs")
    // The two files list the varyings in opposite orders: slots are matched by name.
    try """
        /*{ "INPUTS": [ { "NAME": "amount", "TYPE": "float", "DEFAULT": 0.5 } ] }*/
        varying float flag;
        varying vec2 shifted;
        void main() { gl_FragColor = vec4(shifted.x, flag, 0.0, 1.0); }
        """.write(to: file, atomically: true, encoding: .utf8)
    let vertex = """
        varying vec2 shifted;
        varying float flag;
        void main() {
            isf_vertShaderInit();
            shifted = isf_FragNormCoord * 0.5 + vec2(amount, 0.0);
            flag = 1.0;
        }
        """
    try vertex.write(to: vertexFile, atomically: true, encoding: .utf8)
    let context = try RenderContext()
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    #expect(node.errorText == nil, "\(node.errorText ?? "")")
    node.setPixelSize(width: 64, height: 8)
    func pixel(_ x: Int) throws -> [UInt8] {  // BGRA
        try renderAndWait(node, context)
        var p = [UInt8](repeating: 0, count: 4)
        try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, 4, 1, 1), mipmapLevel: 0)
        return p
    }
    var left = try pixel(0)
    #expect((125...131).contains(left[2]) && left[1] > 250, "left \(left)")      // 0.5 from the uniform, flag 1
    let middle = try pixel(32)
    #expect((188...194).contains(middle[2]), "middle \(middle)")                // 0.5 + 0.5 x 0.5
    node.setParam("amount", .float(0))
    left = try pixel(0)
    #expect(left[2] < 4, "after amount 0 \(left)")                               // the .vs reads the same settings

    // An error in the .vs names its line there; the last good program keeps drawing.
    try await node.compile(try String(contentsOf: file, encoding: .utf8), vertex: vertex.replacingOccurrences(of: "flag = 1.0;", with: "flag = nope;"))
    #expect(node.errorText?.hasPrefix("vertex shader: line 6: ") == true, "\(node.errorText ?? "nil")")
    #expect(try pixel(0)[1] > 250)
}

@MainActor @Test func mouseUniformReachesMetalAndGLSL() throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let context = try RenderContext()

    let metalFile = build.appendingPathComponent("test-mouse.metal")
    try "float4 krama(float2 uv, KramaInfo k) { return float4(k.mouse.xy / k.resolution, 0, 1); }\n"
        .write(to: metalFile, atomically: true, encoding: .utf8)
    let metalNode = try ShaderNode(id: NodeID(), url: metalFile, context: context)
    defer { metalNode.stop() }
    metalNode.setPixelSize(width: 100, height: 100)
    metalNode.mouse = SIMD4(50, 25, 50, 25)
    try renderAndWait(metalNode, context)
    var p = [UInt8](repeating: 0, count: 4)
    try #require(metalNode.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
    #expect((124...132).contains(p[2]) && (60...68).contains(p[1]), "metal k.mouse: \(p)")

    let glslFile = build.appendingPathComponent("test-mouse.glsl")
    try """
        void mainImage(out vec4 fragColor, in vec2 fragCoord) {
            fragColor = vec4(iMouse.xy / iResolution.xy, 0.0, 1.0);
        }
        """.write(to: glslFile, atomically: true, encoding: .utf8)
    let glslNode = try ShaderNode(id: NodeID(), url: glslFile, context: context)
    defer { glslNode.stop() }
    glslNode.setPixelSize(width: 100, height: 100)
    glslNode.mouse = SIMD4(75, 50, 75, 50)
    try renderAndWait(glslNode, context)
    try #require(glslNode.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
    #expect((188...196).contains(p[2]) && (124...132).contains(p[1]), "glsl iMouse: \(p)")
}

@MainActor @Test func isfAudioAndPassDebuggerWork() throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let context = try RenderContext()

    let fsFile = build.appendingPathComponent("test-audio-pass.fs")
    try """
        /*{
            "INPUTS": [
                { "NAME": "wave", "TYPE": "audio" },
                { "NAME": "fft", "TYPE": "audioFFT" }
            ],
            "PASSES": [
                { "TARGET": "buf" },
                {}
            ]
        }*/
        void main() {
            if (PASSINDEX == 0) {
                gl_FragColor = vec4(IMG_NORM_PIXEL(wave, vec2(0.5, 0.25)).r, IMG_NORM_PIXEL(fft, vec2(0.5, 0.25)).r, 0.0, 1.0);
            } else {
                gl_FragColor = IMG_THIS_PIXEL(buf);
            }
        }
        """.write(to: fsFile, atomically: true, encoding: .utf8)
    let node = try ShaderNode(id: NodeID(), url: fsFile, context: context)
    defer { node.stop() }
    node.setPixelSize(width: 32, height: 16)
    try renderAndWait(node, context)

    // Default silent waveform reads ~0.5 in red, silent FFT reads 0 in green.
    var p = [UInt8](repeating: 0, count: 4)
    try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
    #expect((125...131).contains(p[2]) && p[1] < 4, "silent audio defaults: \(p)")
    #expect(node.passTargets == ["buf"])
    #expect(node.passTexture("buf") != nil)

    // Custom audio textures propagate through the intermediate pass buffer.
    let waveTex = try context.makeTarget(width: 4, height: 2)
    let fftTex = try context.makeTarget(width: 4, height: 2)
    var waveBytes = [UInt8](repeating: 0, count: 4 * 2 * 4)
    for i in 0..<(4 * 2) { waveBytes[i * 4 + 2] = 255; waveBytes[i * 4 + 3] = 255 }  // red = 1.0
    var fftBytes = [UInt8](repeating: 0, count: 4 * 2 * 4)
    for i in 0..<(4 * 2) { fftBytes[i * 4 + 2] = 200; fftBytes[i * 4 + 3] = 255 }   // red = ~0.78
    waveTex.replace(region: MTLRegionMake2D(0, 0, 4, 2), mipmapLevel: 0, withBytes: waveBytes, bytesPerRow: 16)
    fftTex.replace(region: MTLRegionMake2D(0, 0, 4, 2), mipmapLevel: 0, withBytes: fftBytes, bytesPerRow: 16)
    node.setAudio(wave: waveTex, fft: fftTex)
    try renderAndWait(node, context)
    try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
    #expect(p[2] > 250 && (196...204).contains(p[1]), "live audio textures: \(p)")
}

@MainActor @Test func starterSourcesPassShaderCheck() throws {
    let build = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(".build")
    let context = try RenderContext()
    for ext in ["metal", "glsl", "fs"] {
        let url = build.appendingPathComponent("test-starter.\(ext)")
        let src = try ShaderNode.starterSource(for: ext, name: "starter")
        try src.write(to: url, atomically: true, encoding: .utf8)
        let info = try ShaderNode.check(url: url, context: context)
        #expect(info.kind == ".\(ext)")
        #expect(info.settings.map(\.name) == ["scale", "glow"])
    }
    let broken = build.appendingPathComponent("test-broken.metal")
    try "float4 krama(float2 uv, KramaInfo k) { return nope; }\n".write(to: broken, atomically: true, encoding: .utf8)
    #expect(throws: RenderError.self) { try ShaderNode.check(url: broken, context: context) }
}

@MainActor @Test func perlinTransitionDisconnectsCleanly() throws {
    let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let file = root.appendingPathComponent("Vendor/ISF-Files/ISF/Perlin Transition.fs")
    let context = try RenderContext()
    let node = try ShaderNode(id: NodeID(), url: file, context: context)
    defer { node.stop() }
    node.setPixelSize(width: 16, height: 16)

    func solid(_ b: UInt8, _ g: UInt8, _ r: UInt8) throws -> MTLTexture {
        let t = try context.makeTarget(width: 4, height: 4)
        let px: [UInt8] = [b, g, r, 255]
        t.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0,
                  withBytes: (0..<16).flatMap { _ in px }, bytesPerRow: 16)
        return t
    }
    let red = try solid(0, 0, 255)
    let green = try solid(0, 255, 0)
    let blue = try solid(255, 0, 0)

    func readPixel(_ x: Int, _ y: Int) throws -> [UInt8] {
        try renderAndWait(node, context)
        var p = [UInt8](repeating: 0, count: 4)
        try #require(node.outputTexture).getBytes(&p, bytesPerRow: 4, from: MTLRegionMake2D(x, y, 1, 1), mipmapLevel: 0)
        return p
    }

    node.setParam("progress", .float(1.0))
    node.setInputs(["startImage": red, "endImage": green])
    let pGreen = try readPixel(8, 8)
    #expect(pGreen[1] > 250 && pGreen[2] < 5, "progress 1 with endImage=green: \(pGreen)")

    // Disconnect endImage -> None: should read transparent black (0,0,0,0), NOT keep green.
    node.setInputs(["startImage": red])
    let pCleared = try readPixel(8, 8)
    #expect(pCleared[1] < 5 && pCleared[2] < 5, "progress 1 with endImage=None: \(pCleared)")

    // Connect blue to endImage: should read blue cleanly.
    node.setInputs(["startImage": red, "endImage": blue])
    let pBlue = try readPixel(8, 8)
    #expect(pBlue[0] > 250 && pBlue[1] < 5, "progress 1 with endImage=blue: \(pBlue)")

    // At progress 0.5 with both inputs disconnected, every pixel must be black (no residual mask).
    node.setParam("progress", .float(0.5))
    node.setInputs([:])
    try renderAndWait(node, context)
    var all = [UInt8](repeating: 0, count: 16 * 16 * 4)
    try #require(node.outputTexture).getBytes(&all, bytesPerRow: 16 * 4, from: MTLRegionMake2D(0, 0, 16, 16), mipmapLevel: 0)
    #expect(all.allSatisfy { $0 < 5 }, "disconnected inputs at progress 0.5 must be black")
}
