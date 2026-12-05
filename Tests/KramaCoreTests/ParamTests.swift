import Testing
@testable import KramaCore

@Test func typedValuesAreReadAndChecked() throws {
    let paused = ParamSpec("paused", .bool, "")
    #expect(try paused.parse("true") == .bool(true))
    #expect(try paused.parse(" On ") == .bool(true))
    #expect(try paused.parse("0") == .bool(false))
    #expect(throws: ParamError("paused must be true or false, not 'maybe'")) { try paused.parse("maybe") }

    let volume = ParamSpec("volume", .number(0...1), "")
    #expect(try volume.parse("0.5") == .float(0.5))
    #expect(try volume.parse("1") == .float(1))
    #expect(throws: ParamError("volume must be a number from 0 to 1, not '2'")) { try volume.parse("2") }
    #expect(throws: ParamError.self) { try volume.parse("loud") }
    #expect(ParamSpec("speed", .number(0.25...4), "").allowed == "a number from 0.25 to 4")
}

@Test func choicesAndColoursAreReadAndChecked() throws {
    let fit = ParamSpec("fit", .choice(["fit", "fill", "stretch", "actual"]), "")
    #expect(try fit.parse("FILL") == .string("fill"))
    #expect(throws: ParamError("fit must be one of fit, fill, stretch, actual, not 'zoom'")) { try fit.parse("zoom") }
    let tint = ParamSpec("tint", .color, "")
    #expect(try tint.parse("#ff8800") == .string("#FF8800"))
    #expect(try tint.parse("00ff00") == .string("#00FF00"))
    #expect(try tint.parse("#ff880080") == .string("#FF880080"))
    #expect(try tint.parse("00ff0040") == .string("#00FF0040"))
    #expect(throws: ParamError("tint must be a colour like #FF8800 or #FF8800FF, not 'orange'")) { try tint.parse("orange") }
}
