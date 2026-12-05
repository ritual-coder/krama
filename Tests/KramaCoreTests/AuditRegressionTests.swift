import Foundation
import Testing
@testable import KramaCore

@Test func safeNumbersHandleNonFiniteAndExtremeValuesWithoutTrapping() {
    #expect(Int(clampingRounded: .nan, to: 0...10) == 0)
    #expect(Int(clampingRounded: .nan, to: 0...10, nanValue: 5) == 5)
    #expect(Int(clampingRounded: 1e30, to: 0...10) == 10)
    #expect(Int(clampingRounded: -1e30, to: 0...10) == 0)
    #expect(Int(finiteRounded: .infinity, in: 0...100) == nil)
    #expect(Int(finiteRounded: .nan, in: 0...100) == nil)
    #expect(Int(finiteRounded: 42.6, in: 0...100) == 43)

    #expect(ClosedRange<Double>.finiteOrdered(.nan, -5.0) == nil)
    #expect(ClosedRange<Double>.finiteOrdered(10.0, 2.0) == 2.0...10.0)

    let cleaned = "hello\u{0000}\u{001B}\tworld\n".strippingControlCharacters(keepTab: true)
    #expect(cleaned == "hello\tworld")
}

@Test func isfHeaderRejectsDuplicateInputNamesAndCapsLongSpans() throws {
    let dupSource = """
    /*{
      "INPUTS": [
        { "NAME": "gain", "TYPE": "float", "DEFAULT": 0.5 },
        { "NAME": "gain", "TYPE": "float", "DEFAULT": 1.0 }
      ]
    }*/
    void main() {}
    """
    #expect(throws: (any Error).self) {
        _ = try ISFHeader.read(dupSource, reserved: [], group: "Shader")
    }

    let hugeSpanSource = """
    /*{
      "INPUTS": [
        { "NAME": "mode", "TYPE": "long", "MIN": 0, "MAX": 9999999, "DEFAULT": 0 }
      ]
    }*/
    void main() {}
    """
    let parsed = try ISFHeader.read(hugeSpanSource, reserved: [], group: "Shader")
    #expect(parsed?.fields.first?.values?.count == 1024)
}

@Test func nodeHeaderAndTomlSubsetNormalizeCRLF() throws {
    let lf = """
    /* krama
    krama = 1
    [settings.gain]
    type = "number"
    range = "0...1"
    default = 0.5
    */
    """
    let crlf = lf.replacingOccurrences(of: "\n", with: "\r\n")
    let parsedLF = try #require(try NodeHeader.read(lf, reserved: [], group: "Shader"))
    let parsedCRLF = try #require(try NodeHeader.read(crlf, reserved: [], group: "Shader"))
    #expect(parsedLF == parsedCRLF)

    let badRange = """
    /* krama
    krama = 1
    [settings.gain]
    type = "number"
    range = "0...1e20"
    default = 0.5
    */
    """
    #expect(throws: (any Error).self) {
        _ = try NodeHeader.read(badRange, reserved: [], group: "Shader")
    }

    let tomlLF = "[show]\nname = \"Test\"\nbpm = 120\n"
    let tomlCRLF = tomlLF.replacingOccurrences(of: "\n", with: "\r\n")
    #expect(try TOMLSubset.parse(tomlLF) == TOMLSubset.parse(tomlCRLF))
}

@Test func showManifestDistinguishesOmittedAndExplicitWatchdogSeconds() throws {
    let omitted = try ShowManifest(toml: "[show]\nname = \"A\"\n")
    #expect(omitted.watchdogSeconds == nil)

    let explicitFive = try ShowManifest(toml: "[show]\nname = \"B\"\nwatchdog_seconds = 5\n")
    #expect(explicitFive.watchdogSeconds == 5.0)
}

@Test func studioWorkspaceSerializeAndParseRoundTripPreservesFullShowState() throws {
    var moodboard = MoodboardState()
    _ = moodboard.addSwatch(hex: "#FF7A1A", title: "Ember")
    _ = moodboard.addNote(title: "Rig Note", text: "Check projector 2")

    let original = StudioWorkspace(
        name: "RoundTrip Show",
        activeLens: .patchbay,
        focusedNode: "pd_synth",
        bpm: 128.5,
        speed: 1.25,
        seconds: 42.0,
        themeState: StudioWorkspace.ThemeState(
            theme: .dark,
            foreground: RGBColor(hex: "#E6E8EF"),
            background: RGBColor(hex: "#0D0F14"),
            selection: RGBColor(hex: "#3366FF"),
            fontFamily: "JetBrains Mono",
            fontSize: 13.5
        ),
        nodes: [
            StudioWorkspace.NodeEntry(
                name: "lfo1",
                kind: "lfo",
                params: ["rate": .float(2.0), "wave": .string("sine")],
                bypassed: false,
                frozen: false,
                pinned: true,
                exposedParams: ["rate"],
                workbenchPosition: Point2D(x: 40, y: 80),
                patchbayPosition: Point2D(x: 120, y: 200)
            ),
            StudioWorkspace.NodeEntry(
                name: "pd_synth",
                kind: "pd",
                params: ["file": .string("/tmp/patch.pd"), "gain": .float(0.75)],
                bypassed: true,
                frozen: true,
                pinned: false,
                exposedParams: ["gain"],
                workbenchPosition: Point2D(x: 320, y: 80),
                patchbayPosition: Point2D(x: 420, y: 200),
                pdSource: "#N canvas 0 50 450 300 12;\n#X obj 40 40 osc~ 1;\n#X obj 40 100 outlet~;\n#X connect 0 0 1 0;\n"
            ),
        ],
        wires: [
            StudioWorkspace.WireEntry(from: "lfo1", fromPort: "out", to: "pd_synth", toPort: "in"),
        ],
        patches: [
            Patch(source: "/sig/lfo1/out", target: "/node/pd_synth/gain", range: 0.1...0.9, curve: 1.5, smooth: 0.15, invert: true),
        ],
        macros: ["intensity": 0.8, "warmth": 0.35],
        groups: [
            StudioWorkspace.GroupEntry(name: "AudioMod", members: ["lfo1", "pd_synth"], inlineStack: false),
        ],
        cues: [
            StudioWorkspace.CueSnapshot(
                number: 1,
                name: "Intro",
                fadeSeconds: 2.5,
                targets: ["pd_synth.gain": .float(0.5)],
                deckColumn: 2,
                autoFollowSeconds: 8.0,
                followTrigger: nil
            ),
        ],
        deckSlots: [
            StudioWorkspace.DeckSlotEntry(layer: 0, column: 2, path: "/tmp/clipA.mp4", name: "Clip A", bpm: 128.5),
        ],
        moodboard: moodboard
    )

    let toml = original.serialize()
    let restored = try StudioWorkspace(toml: toml)

    #expect(restored.name == original.name)
    #expect(restored.activeLens == original.activeLens)
    #expect(restored.focusedNode == original.focusedNode)
    #expect(restored.bpm == original.bpm)
    #expect(restored.speed == original.speed)
    #expect(restored.seconds == original.seconds)
    #expect(restored.themeState == original.themeState)
    #expect(restored.nodes == original.nodes)
    #expect(restored.wires == original.wires)
    #expect(restored.patches == original.patches)
    #expect(restored.macros == original.macros)
    #expect(restored.groups == original.groups)
    #expect(restored.cues == original.cues)
    #expect(restored.deckSlots == original.deckSlots)
    #expect(restored.moodboard.items.count == 2)
    #expect(restored.nodes.first(where: { $0.name == "pd_synth" })?.params["file"] == ParamValue.string("/tmp/patch.pd"))
}
