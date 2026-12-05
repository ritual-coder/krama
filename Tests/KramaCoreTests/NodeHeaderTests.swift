import Testing
@testable import KramaCore

private let rings = """

/* krama
krama = 1
about = "Rings"

[settings.ring_count]
type = "number"
range = "1...60"
default = 30
about = "how many rings"

[settings.spin]
type = "switch"
default = true

[settings.style]
type = "choice"
options = "soft, hard"
group = "Look"

[settings.color]
type = "colour"
default = "#ff66cc"
*/
float4 krama(float2 uv, KramaInfo k, KramaSettings s) { return 1; }
"""

@Test func headerGivesSettingsInOrderWithDefaults() throws {
    let header = try #require(try NodeHeader.read(rings, reserved: [], group: "Shader"))
    #expect(header.about == "Rings")
    #expect(header.settings.map(\.name) == ["ring_count", "spin", "style", "color"])
    #expect(header.settings[0].kind == .number(1...60) && header.settings[0].summary == "how many rings")
    #expect(header.settings[2].kind == .choice(["soft", "hard"]) && header.settings[2].group == "Look")
    #expect(header.settings[0].group == "Shader")
    #expect(header.defaults == ["ring_count": .float(30), "spin": .bool(true), "style": .string("soft"), "color": .string("#FF66CC")])
    #expect(try NodeHeader.read("float4 krama() {}\n/* krama */", reserved: [], group: "S") == nil)  // not at the top
    #expect(try NodeHeader.read("/* just a comment */", reserved: [], group: "S") == nil)
}

@Test func headerErrorsNameTheLineInTheFile() {
    func error(_ text: String, reserved: Set<String> = []) -> String {
        do { _ = try NodeHeader.read(text, reserved: reserved, group: "S"); return "no error" } catch { return "\(error)" }
    }
    // Line 3 of the file is the [settings.n] header of the bad setting.
    #expect(error("/* krama\n\n[settings.n]\ntype = \"number\"\nrange = \"5...1\"\n*/") == "line 3: range must look like \"0...1\", smallest first")
    #expect(error("/* krama\n[settings.speed]\ntype = \"switch\"\n*/", reserved: ["speed"]).hasPrefix("line 2: 'speed' is already a setting"))
    #expect(error("/* krama\n[settings.Big]\ntype = \"switch\"\n*/").hasPrefix("line 2: setting name 'Big'"))
    #expect(error("/* krama\n[settings.a]\ntype = \"switch\"\nmin = 1\n*/").hasPrefix("line 2: unknown key 'min'"))
    #expect(error("/* krama\n[settings.a]\ntype = \"slider\"\n*/").hasPrefix("line 2: type must be"))
    #expect(error("/* krama\n[settings.a]\ntype = what\n*/").hasPrefix("line 3: cannot read value"))  // syntax error, file line
    #expect(error("/* krama\n[settings.a]\n") == "line 1: the krama header has no closing */")
}

@Test func fitsChecksValueAgainstSetting() {
    #expect(ParamSpec("a", .number(0...1), "").fits(.float(0.5)))
    #expect(!ParamSpec("a", .number(0...1), "").fits(.float(2)))
    #expect(!ParamSpec("a", .number(0...1), "").fits(.bool(true)))
    #expect(ParamSpec("a", .choice(["x", "y"]), "").fits(.string("y")))
    #expect(!ParamSpec("a", .choice(["x", "y"]), "").fits(.string("z")))
}

@Test func randomValuesAlwaysFitTheirSetting() {
    let specs = ParamSpec.drawing + ParamSpec.framing + [ParamSpec("pitch", .number(-12...12), "")]
    for spec in specs { for _ in 0..<50 { #expect(spec.fits(spec.random()), "\(spec.name)") } }
}
