import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

@Test func shaderPreprocessorResolvesRelativeSearchPathsBlocksTraversalAndCycles() throws {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("krama-inc-test-\(UUID().uuidString)", isDirectory: true)
    let project = base.appendingPathComponent("project", isDirectory: true)
    let incRoot = base.appendingPathComponent("includes", isDirectory: true)
    let libSub = incRoot.appendingPathComponent("mylib/sub", isDirectory: true)
    let libMath = incRoot.appendingPathComponent("mylib/math", isDirectory: true)
    let outside = base.appendingPathComponent("outside", isDirectory: true)

    for dir in [project, libSub, libMath, outside] {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(at: base) }

    try "float helperVal() { return 0.75; }\n".write(to: project.appendingPathComponent("helper.glsl"), atomically: true, encoding: .utf8)
    try "float piConst() { return 3.14159; }\n".write(to: libMath.appendingPathComponent("pi.glsl"), atomically: true, encoding: .utf8)
    try "#include \"../math/pi.glsl\"\nfloat twoPi() { return piConst() * 2.0; }\n"
        .write(to: libSub.appendingPathComponent("tau.glsl"), atomically: true, encoding: .utf8)
    try "float secret() { return 1.0; }\n".write(to: outside.appendingPathComponent("secret.glsl"), atomically: true, encoding: .utf8)

    // Cycle pair
    try "#include \"b.glsl\"\n".write(to: project.appendingPathComponent("a.glsl"), atomically: true, encoding: .utf8)
    try "#include \"a.glsl\"\n".write(to: project.appendingPathComponent("b.glsl"), atomically: true, encoding: .utf8)

    let shaderURL = project.appendingPathComponent("main.glsl")

    // 1. Relative + nested library include + commented-out includes ignored
    let src = """
    // #include "does_not_exist.glsl"
    /*
    #include "also_ignored.glsl"
    */
    #include "helper.glsl"
    #include "mylib/sub/tau.glsl"
    void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        fragColor = vec4(helperVal(), twoPi() * 0.1, 0.0, 1.0);
    }
    """
    let res = ShaderPreprocessor.preprocess(src, baseURL: shaderURL, language: .glsl, lineOffset: 10, searchPaths: [incRoot])
    #expect(res.error == nil)
    #expect(res.includedFiles.count == 3)
    #expect(res.source.contains("float helperVal()"))
    #expect(res.source.contains("float piConst()"))
    #expect(res.source.contains("float twoPi()"))
    #expect(res.source.contains("#line 16 0"))  // next line after line 5 (#include "helper.glsl") + offset 10 = 16

    // 2. Traversal outside project root blocked
    let escapeRes = ShaderPreprocessor.preprocess("#include \"../outside/secret.glsl\"\n", baseURL: shaderURL, language: .glsl, searchPaths: [incRoot])
    #expect(escapeRes.error?.contains("cannot find #include") == true)

    // 3. Circular include detected
    let cycleRes = ShaderPreprocessor.preprocess("#include \"a.glsl\"\n", baseURL: shaderURL, language: .glsl, searchPaths: [incRoot])
    #expect(cycleRes.error?.contains("circular #include") == true)

    // 4. Metal keeps `<metal_stdlib>` untouched while expanding local `"..."`
    let metalRes = ShaderPreprocessor.preprocess("#include <metal_stdlib>\n#include \"helper.glsl\"\n", baseURL: shaderURL, language: .metal, searchPaths: [incRoot])
    #expect(metalRes.error == nil)
    #expect(metalRes.source.contains("#include <metal_stdlib>"))
    #expect(metalRes.source.contains("float helperVal()"))
}

@MainActor @Test func shaderNodeCompilesIncludesPreservesErrorLinesAndRendersGLSLISFAndMetal() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-shader-inc-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    try """
    vec3 kramaTint() {
        return vec3(0.2, 0.9, 0.4);
    }
    """.write(to: dir.appendingPathComponent("tint.glsl"), atomically: true, encoding: .utf8)

    try """
    float3 kramaMetalTint() {
        return float3(0.9, 0.2, 0.5);
    }
    """.write(to: dir.appendingPathComponent("tint.msl"), atomically: true, encoding: .utf8)

    let context = try RenderContext()

    // 1. GLSL shader with relative #include + error line number preservation
    let glslFile = dir.appendingPathComponent("demo.glsl")
    let glslSource = """
    #include "tint.glsl"
    void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        fragColor = vec4(kramaTint(), 1.0);
    }
    """
    try glslSource.write(to: glslFile, atomically: true, encoding: .utf8)
    let glslNode = try ShaderNode(id: NodeID(), url: glslFile, context: context)
    defer { glslNode.stop() }
    glslNode.setPixelSize(width: 32, height: 32)
    try renderAndWait(glslNode, context)
    let glslTex = try #require(glslNode.outputTexture)
    var px = [UInt8](repeating: 0, count: 4)
    glslTex.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(16, 16, 1, 1), mipmapLevel: 0)
    #expect(px[1] > 200 && px[2] < 80, "expected green tint BGRA, got \(px)")

    // Syntax error on line 3 after a 3-line include must still report line 3
    let brokenGLSL = """
    #include "tint.glsl"
    void mainImage(out vec4 fragColor, in vec2 fragCoord) {
        fragColor = vec4(undefinedSymbol, 1.0);
    }
    """
    try await glslNode.compile(brokenGLSL)
    #expect(glslNode.errorText?.hasPrefix("line 3: ") == true, "got \(glslNode.errorText ?? "nil")")

    // 2. ISF (.fs) shader with relative #include
    let isfFile = dir.appendingPathComponent("demo.fs")
    let isfSource = """
    /*{
      "INPUTS": [
        { "NAME": "gain", "TYPE": "float", "DEFAULT": 1.0, "MIN": 0.0, "MAX": 2.0 }
      ]
    }*/
    #include "tint.glsl"
    void main() {
        gl_FragColor = vec4(kramaTint() * gain, 1.0);
    }
    """
    try isfSource.write(to: isfFile, atomically: true, encoding: .utf8)
    let isfNode = try ShaderNode(id: NodeID(), url: isfFile, context: context)
    defer { isfNode.stop() }
    isfNode.setPixelSize(width: 32, height: 32)
    try renderAndWait(isfNode, context)
    let isfTex = try #require(isfNode.outputTexture)
    isfTex.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(16, 16, 1, 1), mipmapLevel: 0)
    #expect(px[1] > 200, "expected green ISF output, got \(px)")

    // 3. Metal (.metal) shader with relative #include
    let metalFile = dir.appendingPathComponent("demo.metal")
    let metalSource = """
    #include "tint.msl"
    float4 krama(float2 uv, KramaInfo k) {
        return float4(kramaMetalTint(), 1.0);
    }
    """
    try metalSource.write(to: metalFile, atomically: true, encoding: .utf8)
    let metalNode = try ShaderNode(id: NodeID(), url: metalFile, context: context)
    defer { metalNode.stop() }
    metalNode.setPixelSize(width: 32, height: 32)
    try renderAndWait(metalNode, context)
    let metalTex = try #require(metalNode.outputTexture)
    metalTex.getBytes(&px, bytesPerRow: 4, from: MTLRegionMake2D(16, 16, 1, 1), mipmapLevel: 0)
    #expect(px[2] > 200 && px[1] < 80, "expected magenta/red Metal output BGRA, got \(px)")
}

@MainActor @Test func lygiaShadersCompileAndRenderWhenInstalled() async throws {
    var candidates: [URL] = [ShaderPreprocessor.defaultIncludeDirectory]
    if let pw = getpwuid(getuid()), let dirPtr = pw.pointee.pw_dir {
        let realHome = URL(fileURLWithPath: String(cString: dirPtr), isDirectory: true)
        candidates.append(realHome.appendingPathComponent("Library/Application Support/Krama/includes", isDirectory: true))
    }
    guard let incRoot = candidates.first(where: {
        FileManager.default.fileExists(atPath: $0.appendingPathComponent("lygia", isDirectory: true).path)
    }) else { return }

    let prevPaths = ShaderPreprocessor.configuredSearchPaths
    ShaderPreprocessor.configuredSearchPaths = [incRoot] + prevPaths
    defer { ShaderPreprocessor.configuredSearchPaths = prevPaths }

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-lygia-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let context = try RenderContext()

    // 1. LYGIA in ISF (.fs) using fbm + spectral palette
    let isfFile = dir.appendingPathComponent("lygia_fbm.fs")
    try """
    /*{
      "DESCRIPTION": "LYGIA fbm + spectral palette test",
      "INPUTS": [
        { "NAME": "scale", "TYPE": "float", "DEFAULT": 4.0, "MIN": 1.0, "MAX": 12.0 }
      ]
    }*/
    #include "lygia/generative/fbm.glsl"
    #include "lygia/color/palette/spectral.glsl"
    void main() {
        vec2 uv = isf_FragNormCoord;
        float n = fbm(vec3(uv * scale, TIME * 0.2)) * 0.5 + 0.5;
        vec3 col = spectral_zucconi6(clamp(n, 0.0, 1.0));
        gl_FragColor = vec4(col, 1.0);
    }
    """.write(to: isfFile, atomically: true, encoding: .utf8)
    let isfNode = try ShaderNode(id: NodeID(), url: isfFile, context: context)
    defer { isfNode.stop() }
    isfNode.setPixelSize(width: 64, height: 64)
    try renderAndWait(isfNode, context)
    #expect(isfNode.outputTexture != nil)
    #expect(isfNode.errorText == nil)

    // 2. LYGIA in Metal (.metal) using fbm.msl
    let metalFile = dir.appendingPathComponent("lygia_fbm.metal")
    try """
    #include "lygia/generative/fbm.msl"
    float4 krama(float2 uv, KramaInfo k) {
        float n = fbm(float3(uv * 4.0, k.time * 0.2)) * 0.5 + 0.5;
        return float4(float3(n), 1.0);
    }
    """.write(to: metalFile, atomically: true, encoding: .utf8)
    let metalNode = try ShaderNode(id: NodeID(), url: metalFile, context: context)
    defer { metalNode.stop() }
    metalNode.setPixelSize(width: 64, height: 64)
    try renderAndWait(metalNode, context)
    #expect(metalNode.outputTexture != nil)
    #expect(metalNode.errorText == nil)
}

@Test func configCodeIncludePathsRoundTrip() throws {
    var cfg = KramaConfig()
    cfg.codeIncludePaths = ["/tmp/shaders/lib", "~/my-glsl"]
    let parsed = try KramaConfig(toml: cfg.tomlText)
    #expect(parsed.codeIncludePaths == ["/tmp/shaders/lib", "~/my-glsl"])
}
