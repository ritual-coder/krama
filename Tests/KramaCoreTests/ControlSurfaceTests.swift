import Testing
@testable import KramaCore

@Test func controlSurfacePinUnpinPresentationAndRename() {
    var surface = ControlSurfaceState()

    #expect(!surface.isPinned(node: "plasma", param: "speed"))
    surface.pin(node: "plasma", param: "speed", alias: "Master Speed", bank: "FX")
    surface.pin(node: "plasma", param: "zoom")
    #expect(surface.isPinned(node: "plasma", param: "speed"))
    #expect(surface.pinnedControls(for: "plasma").map(\.paramName) == ["speed", "zoom"])

    // Updating existing pin preserves order and merges alias/bank.
    surface.pin(node: "plasma", param: "zoom", alias: "Warp Zoom")
    #expect(surface.pinned.count == 2)
    #expect(surface.pinEntry(node: "plasma", param: "zoom")?.alias == "Warp Zoom")

    // Reorder zoom before speed.
    surface.movePin(node: "plasma", param: "zoom", toIndex: 0)
    #expect(surface.pinned.map(\.paramName) == ["zoom", "speed"])

    // Per-pane Presentation Mode hides unpinned descriptors.
    var s1 = ParamSpec("speed", .number(0...4), "Speed", group: "Shader")
    s1.local = true
    var s2 = ParamSpec("zoom", .number(0.1...5), "Zoom", group: "Shader")
    s2.local = true
    var s3 = ParamSpec("fit", .choice(["fit", "fill"]), "Fit", group: "Image")
    s3.local = false
    let allSpecs = [s1, s2, s3]

    #expect(surface.visibleSpecs(forNode: "plasma", specs: allSpecs).map(\.name) == ["speed", "zoom", "fit"])
    let enabled = surface.togglePresentationMode(node: "plasma")
    #expect(enabled)
    #expect(surface.visibleSpecs(forNode: "plasma", specs: allSpecs).map(\.name) == ["zoom", "speed"])

    // Node rename propagates pins and presentation flag.
    surface.renameNode(from: "plasma", to: "tunnel")
    #expect(surface.isPresentationMode(node: "tunnel"))
    #expect(!surface.isPresentationMode(node: "plasma"))
    #expect(surface.pinned.allSatisfy { $0.nodeName == "tunnel" })

    // Node removal cleans up both pins and presentation mode.
    surface.removeNode("tunnel")
    #expect(surface.pinned.isEmpty)
    #expect(!surface.isPresentationMode(node: "tunnel"))
}

@Test func controlSurfaceGeneratesDescriptorControlsAcrossScopes() {
    var localSpeed = ParamSpec("speed", .number(0...2), "Speed", group: "Shader")
    localSpeed.local = true
    var localInvert = ParamSpec("invert", .bool, "Invert", group: "Shader")
    localInvert.local = true
    let imageFit = ParamSpec("fit", .choice(["fit", "fill"]), "Fit", group: "Image")

    let mixOpacity = ParamSpec("opacity", .number(0...1), "Master", group: "Mix")

    let nodes = [
        ControlSurfaceState.NodeSnapshot(
            name: "shader1",
            kind: "fs",
            specs: [localSpeed, localInvert, imageFit],
            values: ["speed": .float(1.2), "invert": .bool(true), "fit": .string("fit")],
            isFocused: true
        ),
        ControlSurfaceState.NodeSnapshot(
            name: "mix1",
            kind: "mix",
            specs: [mixOpacity],
            values: ["opacity": .float(0.85)],
            isFocused: false
        ),
    ]

    var surface = ControlSurfaceState()

    // Auto scope with no pins generates local shader controls and primary mix controls (skipping boilerplate Image group).
    let autoControls = surface.controls(from: nodes, scope: .auto)
    #expect(autoControls.map(\.id) == ["shader1/speed", "shader1/invert", "mix1/opacity"])
    #expect(autoControls.first(where: { $0.id == "shader1/speed" })?.value == .float(1.2))

    // Pinning one control and enabling Presentation Mode on shader1 restricts auto/focused to pinned only for shader1.
    surface.pin(node: "shader1", param: "invert", alias: "Flip Polarity")
    surface.setPresentationMode(node: "shader1", enabled: true)

    let presentedAuto = surface.controls(from: nodes, scope: .auto)
    #expect(presentedAuto.map(\.id) == ["shader1/invert", "mix1/opacity"])
    #expect(presentedAuto.first?.displayLabel == "Flip Polarity")

    let focusedControls = surface.controls(from: nodes, scope: .focused)
    #expect(focusedControls.map(\.id) == ["shader1/invert"])

    // Pinned scope returns strictly pinned descriptors across all nodes.
    surface.pin(node: "mix1", param: "opacity")
    let pinnedOnly = surface.controls(from: nodes, scope: .pinned)
    #expect(pinnedOnly.map(\.id) == ["shader1/invert", "mix1/opacity"])
}
