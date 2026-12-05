import Foundation
import Testing
@testable import KramaCode

@Test func glslPartsGetTheirColours() throws {
    let text = """
    /*{ "INPUTS": [] }*/
    uniform float strength; // how far
    #define TWO_PI 6.2832
    void main() {
        float d = sin(gl_FragCoord.x * strength) + TWO_PI;
        if (d > 1.0) { d = MIX(0.5); }
    }
    """
    let spans = try GLSLHighlighter().spans(text)
    func kind(of word: String) -> GLSLHighlighter.Kind? {
        let range = (text as NSString).range(of: word)
        return spans.first { NSIntersectionRange($0.range, range).length > 0 }?.kind
    }
    #expect(kind(of: "/*{") == .comment && kind(of: "// how far") == .comment)
    #expect(kind(of: "float") == .type && kind(of: "void") == .type)
    #expect(kind(of: "sin") == .function && kind(of: "main") == .function)
    #expect(kind(of: "1.0") == .number)
    #expect(kind(of: "gl_FragCoord") == .constant && kind(of: "TWO_PI;") == .constant)
    #expect(kind(of: "if (") == .keyword && kind(of: "#define") == .keyword)
    #expect(kind(of: "uniform") == .type)  // a qualifier: type colour
    #expect(kind(of: "strength;") == nil)  // a plain variable
    #expect(kind(of: "MIX") == .function)  // the first rule that names it wins, not the all-capitals one
    #expect(Set(spans.map { NSStringFromRange($0.range) }).count == spans.count)  // each part coloured once
}

@Test func brokenCodeStillGetsColours() throws {
    let spans = try GLSLHighlighter().spans("void main() { float x = ; sin(\n")
    #expect(spans.contains { $0.kind == .type } && spans.contains { $0.kind == .function })
}

@Test func metalPartsGetTheirColours() throws {
    let text = """
    #include <metal_stdlib>
    using namespace metal;
    // render
    fragment float4 kramaMain(float2 uv, constant KramaInfo& k, constant KramaSettings& s) {
        return float4(uv, sin(k.time), 1.0);
    }
    """
    let spans = try GLSLHighlighter().spans(text)
    func kind(of word: String) -> GLSLHighlighter.Kind? {
        let range = (text as NSString).range(of: word)
        return spans.first { NSIntersectionRange($0.range, range).length > 0 }?.kind
    }
    #expect(kind(of: "#include") == .keyword)
    #expect(kind(of: "<metal_stdlib>") == .string)
    #expect(kind(of: "using") == .keyword && kind(of: "namespace") == .keyword && kind(of: "metal;") == .keyword)
    #expect(kind(of: "// render") == .comment)
    #expect(kind(of: "fragment") == .keyword && kind(of: "constant") == .keyword)
    #expect(kind(of: "float4 kramaMain") == .type)
    #expect(kind(of: "float2") == .type && kind(of: "KramaInfo") == .type && kind(of: "KramaSettings") == .type)
    #expect(kind(of: "kramaMain") == .function && kind(of: "sin(") == .function)
    #expect(kind(of: "1.0") == .number)
}
