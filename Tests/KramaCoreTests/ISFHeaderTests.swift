import Testing
@testable import KramaCore

@Test func isfInputsBecomeSettings() throws {
    let source = """
        /*{
            "DESCRIPTION": "test", "CREDIT": "me", "ISFVSN": "2",
            "INPUTS": [
                { "NAME": "amount", "TYPE": "float", "MIN": 0, "MAX": 2, "DEFAULT": 0.5, "LABEL": "Amount" },
                { "NAME": "flip", "TYPE": "bool", "DEFAULT": 1 },
                { "NAME": "mode", "TYPE": "long", "VALUES": [10, 20, 30], "LABELS": ["a", "b", "c"], "DEFAULT": 20 },
                { "NAME": "tone", "TYPE": "color", "DEFAULT": [1, 0, 0, 1] },
                { "NAME": "center", "TYPE": "point2D", "DEFAULT": [5, 6], "MIN": [0, 0], "MAX": [10, 12] },
                { "NAME": "speed", "TYPE": "float" }
            ]
        }*/
        void main() {}
        """
    let isf = try #require(try ISFHeader.read(source, reserved: ["speed"], group: "Shader"))
    #expect(isf.node.about == "test" && isf.node.author == "me")
    #expect(isf.node.settings.map(\.name) == ["amount", "flip", "mode", "tone", "center_x", "center_y", "input_speed"])
    let allLocal = isf.node.settings.allSatisfy { $0.local }
    #expect(allLocal)
    #expect(isf.node.settings[0].kind == .number(0...2) && isf.node.settings[0].summary == "Amount")
    #expect(isf.node.settings[2].kind == .choice(["a", "b", "c"]))
    #expect(isf.node.defaults["amount"] == .float(0.5) && isf.node.defaults["flip"] == .bool(true))
    #expect(isf.node.defaults["mode"] == .string("b") && isf.node.defaults["tone"] == .string("#FF0000"))
    #expect(isf.node.defaults["center_y"] == .float(6))
    #expect(isf.fields.map(\.type) == ["float", "bool", "int", "vec4", "vec2", "float"])
    #expect(isf.fields[2].values == [10, 20, 30])
    #expect(isf.fields[5].uniform == "speed" && isf.fields[5].settings == ["input_speed"])  // code name kept

    #expect(try ISFHeader.read("/* krama */ void main(){}", reserved: [], group: "S") == nil)
    func error(_ text: String) -> String {
        do { _ = try ISFHeader.read(text, reserved: [], group: "S"); return "no error" } catch { return "\(error)" }
    }
    let image = try #require(try ISFHeader.read("/*{ \"INPUTS\": [ { \"NAME\": \"inputImage\", \"TYPE\": \"image\" } ] }*/", reserved: [], group: "S"))
    #expect(image.images == ["inputImage"] && image.node.settings.isEmpty)  // a port, not a setting
    let audio = try #require(try ISFHeader.read("/*{ \"INPUTS\": [ { \"NAME\": \"sound\", \"TYPE\": \"audio\" }, { \"NAME\": \"fft\", \"TYPE\": \"audioFFT\" } ] }*/", reserved: [], group: "S"))
    #expect(audio.audioInputs == ["sound"] && audio.audioFFTInputs == ["fft"] && audio.node.settings.isEmpty)
    let passes = try #require(try ISFHeader.read("/*{ \"PASSES\": [ { \"TARGET\": \"buf\", \"PERSISTENT\": true }, {} ] }*/", reserved: [], group: "S"))
    #expect(passes.passes == [ISFHeader.Pass(target: "buf", persistent: true), ISFHeader.Pass(target: nil)] && passes.targets == ["buf"])
    #expect(error("/*{ \"PASSES\": [ { \"TARGET\": \"a\" }, { \"TARGET\": \"a\" } ] }*/").contains("already the target"))
    let v2 = try #require(try ISFHeader.read("/*{ \"IMPORTED\": { \"logo\": { \"PATH\": \"logo.png\" } } }*/", reserved: [], group: "S"))
    let v1 = try #require(try ISFHeader.read("/*{ \"IMPORTED\": [ { \"NAME\": \"logo\", \"PATH\": \"logo.png\" } ] }*/", reserved: [], group: "S"))
    #expect(v2.imports == [ISFHeader.Import(name: "logo", path: "logo.png")] && v1.imports == v2.imports)
    #expect(error("/*{ \"IMPORTED\": { \"logo\": {} } }*/") == "ISF IMPORTED logo needs a NAME and a PATH")
    #expect(error("/*{ \"INPUTS\": [ { \"NAME\": \"x\" } ] }*/") == "ISF input 1 needs a NAME and a TYPE")
    #expect(error("/*{ \"INPUTS\": [ { \"NAME\": \"bad name\", \"TYPE\": \"float\" } ] }*/").contains("not a valid GLSL identifier"))
    #expect(error("/*{ \"PASSES\": [ { \"TARGET\": \"1bad\" } ] }*/").contains("invalid TARGET name"))
    #expect(error("/*{ \"IMPORTED\": { \"bad-name\": { \"PATH\": \"a.png\" } } }*/").contains("not a valid GLSL identifier"))
    #expect(error("/*{ broken").contains("not valid JSON") || error("/*{ broken") == "no error")  // no closing */: not a header

    let atLimit = (0..<ISFHeader.maxPasses).map { "{ \"TARGET\": \"b\($0)\" }" }.joined(separator: ", ")
    let okPasses = try #require(try ISFHeader.read("/*{ \"PASSES\": [ \(atLimit) ] }*/", reserved: [], group: "S"))
    #expect(okPasses.passes.count == ISFHeader.maxPasses)
    let overLimit = (0..<(ISFHeader.maxPasses + 1)).map { "{ \"TARGET\": \"b\($0)\" }" }.joined(separator: ", ")
    #expect(error("/*{ \"PASSES\": [ \(overLimit) ] }*/").contains("maximum supported is \(ISFHeader.maxPasses)"))
}
