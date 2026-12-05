import Foundation
import Testing
@testable import KramaCore

@Test func surfaceMappingQuadMeshMaskBlendGroupsAndPresets() {
    var slice = WarpSlice(id: 1, groupIndex: 0)
    slice.tl = Vec2D(0.1, 0.2)
    slice.tr = Vec2D(0.9, 0.1)
    slice.br = Vec2D(0.8, 0.9)
    slice.bl = Vec2D(0.2, 0.85)

    // Homography maps unit square corners to warped quad corners accurately.
    let pTL = slice.evaluatePoint(u: 0, v: 0)
    let pTR = slice.evaluatePoint(u: 1, v: 0)
    let pBR = slice.evaluatePoint(u: 1, v: 1)
    let pBL = slice.evaluatePoint(u: 0, v: 1)
    #expect(abs(pTL.x - 0.1) < 1e-4 && abs(pTL.y - 0.2) < 1e-4)
    #expect(abs(pTR.x - 0.9) < 1e-4 && abs(pTR.y - 0.1) < 1e-4)
    #expect(abs(pBR.x - 0.8) < 1e-4 && abs(pBR.y - 0.9) < 1e-4)
    #expect(abs(pBL.x - 0.2) < 1e-4 && abs(pBL.y - 0.85) < 1e-4)

    // Mesh warp adds smooth displacement at center handle and preserves it across grid resizes.
    let beforeCenter = slice.evaluatePoint(u: 0.5, v: 0.5)
    slice.setMeshOffset(col: 1, row: 1, dx: 0.1, dy: -0.05)
    let afterCenter = slice.evaluatePoint(u: 0.5, v: 0.5)
    #expect(abs((afterCenter.x - beforeCenter.x) - 0.1) < 1e-4)
    #expect(abs((afterCenter.y - beforeCenter.y) + 0.05) < 1e-4)
    slice.resizeMesh(cols: 5, rows: 5)
    let resizedCenter = slice.evaluatePoint(u: 0.5, v: 0.5)
    #expect(abs(resizedCenter.x - afterCenter.x) < 1e-4)

    // Soft-edge blending attenuates edges while leaving center untouched.
    let blend = EdgeBlend(left: 0.2, right: 0.2, top: 0, bottom: 0, gamma: 2.2)
    #expect(blend.attenuation(u: 0.5, v: 0.5) > 0.999)
    #expect(blend.attenuation(u: 0.05, v: 0.5) < 0.5)
    #expect(blend.attenuation(u: 0.0, v: 0.5) < 0.001)

    // Closed Bezier mask accepts interior points and cuts exterior corners cleanly.
    var mask = BezierMask(enabled: true, inverted: false, feather: 0.02)
    #expect(mask.coverage(at: Vec2D(0.5, 0.5)) > 0.99)
    #expect(mask.coverage(at: Vec2D(0.01, 0.01)) < 0.01)
    mask.inverted = true
    #expect(mask.coverage(at: Vec2D(0.5, 0.5)) < 0.01)
    #expect(mask.coverage(at: Vec2D(0.01, 0.01)) > 0.99)

    // Multi-aspect composition targets resolve accurate dimensions.
    #expect(AspectTarget.r16x9.resolvedPixels(maxWidth: 1000, maxHeight: 1000) == (1000, 563))
    #expect(AspectTarget.r1x1.resolvedPixels(maxWidth: 1280, maxHeight: 720) == (720, 720))

    // Slice groups + presets save & recall cleanly.
    var state = SurfaceMappingState()
    state.setSliceCount(2)
    state.slices[0].opacity = 0.8
    state.slices[1].groupIndex = 1
    state.groupOpacities[0] = 0.5
    state.groupOpacities[1] = 0.25
    #expect(abs(state.effectiveOpacity(for: state.slices[0]) - 0.4) < 1e-5)
    #expect(abs(state.effectiveOpacity(for: state.slices[1]) - 0.25) < 1e-5)

    state.savePreset(named: "Wall A")
    state.setSliceCount(1)
    state.groupOpacities[0] = 1.0
    let triggered = state.triggerPreset(named: "wall a")
    #expect(triggered)
    #expect(state.slices.count == 2)
    #expect(abs(state.groupOpacities[0] - 0.5) < 1e-5)
}

@Test func pipeAcceptsSurfaceStage() throws {
    let plan = try PipeParser.parse("isf:plasma.fs |> surface:16:9 |> output:0")
    #expect(plan.stages.count == 3)
    #expect(plan.stages[1].kind == .surface)
    #expect(plan.stages[1].target == "16:9")
}
