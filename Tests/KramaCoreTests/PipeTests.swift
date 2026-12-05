import Testing
@testable import KramaCore

@Test func pipeParsesMultiStageFlagsBindingsAndContextDirections() throws {
    let expr = "syphon:TouchDesigner |> isf:bloom.fs --intensity=0.8 --bind intensity=/audio/bass |> ndi:Stage1 --dry-run"
    let plan = try PipeParser.parse(expr)

    #expect(plan.dryRun == true)
    #expect(plan.stages.count == 3)

    #expect(plan.stages[0].kind == .syphonIn)
    #expect(plan.stages[0].target == "TouchDesigner")
    #expect(plan.stages[0].flags.isEmpty)

    #expect(plan.stages[1].kind == .isf)
    #expect(plan.stages[1].target == "bloom.fs")
    #expect(plan.stages[1].flags == ["intensity": "0.8"])
    #expect(plan.stages[1].bindings == [PipeBinding(param: "intensity", address: "/audio/bass")])

    #expect(plan.stages[2].kind == .ndiOut)
    #expect(plan.stages[2].target == "Stage1")
    #expect(plan.stages[2].flags.isEmpty)
}

@Test func pipeSupportsQuotedPathsSpaceSeparatedFlagsAndExplicitIOKinds() throws {
    let expr = #"ndi-in:"Cam 1" |> shader:"/tmp/my fx.metal" --speed 1.5 --paused --bind=speed=macro.drive |> app:"Safari" --fps=30 |> syphon-out:"Final Mix""#
    let plan = try PipeParser.parse(expr)

    #expect(plan.dryRun == false)
    #expect(plan.stages.count == 4)
    #expect(plan.stages[0].kind == .ndiIn)
    #expect(plan.stages[0].target == "Cam 1")
    #expect(plan.stages[1].kind == .shader)
    #expect(plan.stages[1].target == "/tmp/my fx.metal")
    #expect(plan.stages[1].flags["speed"] == "1.5")
    #expect(plan.stages[1].flags["paused"] == "true")
    #expect(plan.stages[1].bindings == [PipeBinding(param: "speed", address: "macro.drive")])
    #expect(plan.stages[2].kind == .app)
    #expect(plan.stages[2].flags["fps"] == "30")
    #expect(plan.stages[3].kind == .syphonOut)
    #expect(plan.stages[3].target == "Final Mix")
}

@Test func pipeRejectsMalformedExpressions() {
    #expect(throws: PipeParseError.self) { try PipeParser.parse("   ") }
    #expect(throws: PipeParseError.self) { try PipeParseErrorCheck() }
}

private func PipeParseErrorCheck() throws {
    _ = try PipeParser.parse("unknown:foo")
}

@Test func pipeSupportsOutputStage() throws {
    let plan = try PipeParser.parse("isf:examples/plasma.fs |> output:2 --fit=fill")
    #expect(plan.stages.count == 2)
    #expect(plan.stages[1].kind == .output)
    #expect(plan.stages[1].target == "2")
    #expect(plan.stages[1].flags["fit"] == "fill")
}
