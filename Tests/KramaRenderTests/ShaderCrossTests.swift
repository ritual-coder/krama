import Metal
import Testing
@testable import KramaRender

@Test func glslBecomesMetalThatCompiles() throws {
    // Shadertoy/ISF style: a loose uniform, no explicit locations or blocks.
    let glsl = """
        #version 450
        uniform float amount;
        layout(location = 0) in vec2 uv;
        out vec4 color;
        void main() { color = vec4(uv * amount, 0.0, 1.0); }
        """
    let msl = try ShaderCross.metal(fromGLSL: glsl, stage: .fragment)
    #expect(msl.contains("fragment") && msl.contains("main0") && msl.contains("amount"))
    let device = try #require(MTLCreateSystemDefaultDevice())
    let library = try device.makeLibrary(source: msl, options: nil)
    #expect(library.makeFunction(name: "main0") != nil)

    // Errors come back as text with the line.
    #expect(throws: RenderError.self) { try ShaderCross.metal(fromGLSL: "#version 450\nvoid main() { oops; }", stage: .fragment) }
    do { _ = try ShaderCross.metal(fromGLSL: "#version 450\nvoid main() { oops; }", stage: .fragment) } catch {
        #expect("\(error)".contains("oops"), "\(error)")
    }
}
