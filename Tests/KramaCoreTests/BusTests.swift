import Foundation
import Testing
@testable import KramaCore

@Test func shorthandBecomesFullAddresses() throws {
    let nodes = ["clip.mov", "clip.mov.copy", "ripple.fs"]
    #expect(try Bus.address("ripple.fs.strength", nodes: nodes, audio: nil) == "/node/ripple.fs/strength")
    #expect(try Bus.address("clip.mov.copy.opacity", nodes: nodes, audio: nil) == "/node/clip.mov.copy/opacity")  // longest name first
    #expect(try Bus.address("audio.bass", nodes: nodes, audio: "song.mp3") == "/audio/song.mp3/bass")
    #expect(try Bus.address("/osc/td/fader1", nodes: nodes, audio: nil) == "/osc/td/fader1")
    #expect(throws: ConfigError.self) { try Bus.address("audio.bass", nodes: nodes, audio: nil) }
    #expect(throws: ConfigError.self) { try Bus.address("nothing.here", nodes: nodes, audio: nil) }
    #expect(Bus.nodeParts("/node/clip.mov/opacity")! == ("clip.mov", "opacity"))
    #expect(Bus.nodeParts("/audio/x/bass") == nil)
    #expect(try Bus.split(" audio.bass->ripple.fs.strength ") == ("audio.bass", "ripple.fs.strength"))
    #expect(throws: ConfigError.self) { try Bus.split("audio.bass") }
}

@Test func patchesShapeAndSmoothTheirSource() {
    var table = PatchTable()
    table.add(Patch(source: "/s", target: "/node/a/x"))
    table.add(Patch(source: "/s", target: "/node/a/y", curve: 2, invert: true))
    table.add(Patch(source: "/s", target: "/node/a/z", smooth: 1))
    var out = Dictionary(uniqueKeysWithValues: table.step(seconds: 1 / 60) { _ in 0.5 }.map { ($0.patch.target, $0.value) })
    #expect(out["/node/a/x"] == 0.5 && out["/node/a/y"] == 0.25 && out["/node/a/z"] == 0.5)  // first frame: no history
    out = Dictionary(uniqueKeysWithValues: table.step(seconds: 1) { _ in 1.5 }.map { ($0.patch.target, $0.value) })  // clamped to 1
    #expect(out["/node/a/x"] == 1 && out["/node/a/y"] == 0)
    #expect(abs(out["/node/a/z"]! - (0.5 + 0.5 * (1 - exp(-1)))) < 1e-9)  // one smoothing time: 63 % of the way
    #expect(table.step(seconds: 0.1) { _ in nil }.isEmpty)  // no source value: nothing applied

    table.add(Patch(source: "/t", target: "/node/a/x"))  // same target: replaced
    #expect(table.patches.filter { $0.target == "/node/a/x" }.map(\.source) == ["/t"])
    #expect(table.remove(target: "/node/a/y") && !table.remove(target: "/node/a/y"))
    table.renameNode("a", to: "b c")
    #expect(table.patches.map(\.target).sorted() == ["/node/b c/x", "/node/b c/z"])
    table.add(Patch(source: "/node/b c/x", target: "/node/other/x"))
    table.removeNode("b c")
    #expect(table.patches.isEmpty)  // read from or wrote to the closed node
}

@Test func macroAndGamepadAddressesResolveAndValidate() throws {
    #expect(try Bus.address("macro.intensity", nodes: [], audio: nil) == "/macro/intensity")
    #expect(Bus.macroName("/macro/intensity") == "intensity")
    #expect(Bus.macroName("/macro/a/b") == nil)
    #expect(Bus.macroName("/node/a/b") == nil)

    #expect(try Bus.address("gamepad.lx", nodes: [], audio: nil, gamepad: "dualshock") == "/gamepad/dualshock/lx")
    #expect(try Bus.address("gamepad.rt", nodes: [], audio: nil) == "/gamepad/pad1/rt")
    #expect(try Bus.address("gamepad.xbox.a", nodes: [], audio: nil) == "/gamepad/xbox/a")
    #expect(Bus.gamepadDevice("/gamepad/dualshock/lx") == "dualshock")
    #expect(Bus.gamepadDevice("/gamepad/dualshock/bogus") == nil)

    #expect(throws: ConfigError.self) { try Bus.address("macro.", nodes: [], audio: nil) }
    #expect(throws: ConfigError.self) { try Bus.address("macro.a/b", nodes: [], audio: nil) }
    #expect(throws: ConfigError.self) { try Bus.address("gamepad.unknown", nodes: [], audio: nil) }
}

@Test func patchModifiersQuantizeHoldSpringAndMacroFanOut() {
    var table = PatchTable()

    // Downstream targets added BEFORE upstream macro patch to verify same-frame topological evaluation.
    table.add(Patch(source: "/macro/master", target: "/node/a/m1"))
    table.add(Patch(source: "/macro/master", target: "/node/a/m2", curve: 2))
    table.add(Patch(source: "/s", target: "/macro/master", invert: true))

    // Quantize across 5 discrete steps: 0, 0.25, 0.5, 0.75, 1.0.
    let qPatch = Patch(source: "/qsrc", target: "/node/a/q", quantize: 5)
    #expect(qPatch.summary.contains("quantize 5"))
    table.add(qPatch)

    // Sample-and-hold every 0.2s.
    let hPatch = Patch(source: "/hsrc", target: "/node/a/h", hold: 0.2)
    #expect(hPatch.summary.contains("hold 0.2"))
    table.add(hPatch)

    // Damped spring toward target.
    let spPatch = Patch(source: "/spsrc", target: "/node/a/sp", spring: 2.0)
    #expect(spPatch.summary.contains("spring 2.0"))
    table.add(spPatch)

    var sVal = 0.2, qVal = 0.13, hVal = 0.2, spVal = 0.0
    func lookup(_ addr: String) -> Double? {
        switch addr {
        case "/s": return sVal
        case "/macro/master": return 0.0  // stale stored macro value: overridden same-frame by /s -> /macro/master
        case "/qsrc": return qVal
        case "/hsrc": return hVal
        case "/spsrc": return spVal
        default: return nil
        }
    }

    var out = Dictionary(uniqueKeysWithValues: table.step(seconds: 0.05, value: lookup).map { ($0.patch.target, $0.value) })
    #expect(abs((out["/macro/master"] ?? -1) - 0.8) < 1e-9)
    #expect(abs((out["/node/a/m1"] ?? -1) - 0.8) < 1e-9)
    #expect(abs((out["/node/a/m2"] ?? -1) - 0.64) < 1e-9)
    #expect(abs((out["/node/a/q"] ?? -1) - 0.25) < 1e-9)
    #expect(abs((out["/node/a/h"] ?? -1) - 0.2) < 1e-9)
    #expect(abs((out["/node/a/sp"] ?? -1) - 0.0) < 1e-9)

    // Change sources: held channel keeps 0.2 while elapsed < 0.2s, quantize snaps to 0.5, spring lags then overshoots 0.7.
    qVal = 0.62
    hVal = 0.9
    spVal = 0.7
    out = Dictionary(uniqueKeysWithValues: table.step(seconds: 0.02, value: lookup).map { ($0.patch.target, $0.value) })
    #expect(abs((out["/node/a/q"] ?? -1) - 0.5) < 1e-9)
    #expect(abs((out["/node/a/h"] ?? -1) - 0.2) < 1e-9)
    let springFirst = out["/node/a/sp"] ?? -1
    #expect(springFirst > 0.01 && springFirst < 0.5)

    // Still under 0.2s hold window at 0.02 + 0.08 = 0.10s; spring keeps advancing toward and past 0.7.
    var springPeak = springFirst
    for _ in 0..<4 {
        out = Dictionary(uniqueKeysWithValues: table.step(seconds: 0.02, value: lookup).map { ($0.patch.target, $0.value) })
        springPeak = max(springPeak, out["/node/a/sp"] ?? 0)
    }
    #expect(abs((out["/node/a/h"] ?? -1) - 0.2) < 1e-9)

    // Past 0.2s total elapsed, hold samples new 0.9 value; spring overshoots 0.7 then settles near 0.7.
    out = Dictionary(uniqueKeysWithValues: table.step(seconds: 0.12, value: lookup).map { ($0.patch.target, $0.value) })
    springPeak = max(springPeak, out["/node/a/sp"] ?? 0)
    #expect(abs((out["/node/a/h"] ?? -1) - 0.9) < 1e-9)
    for _ in 0..<90 {
        out = Dictionary(uniqueKeysWithValues: table.step(seconds: 1.0 / 60.0, value: lookup).map { ($0.patch.target, $0.value) })
        springPeak = max(springPeak, out["/node/a/sp"] ?? 0)
    }
    #expect(springPeak > 0.75)
    #expect(abs((out["/node/a/sp"] ?? -1) - 0.7) < 0.01)

    // Removing the macro removes every patch reading or writing it.
    table.removeMacro("master")
    #expect(table.patches.allSatisfy { $0.source != "/macro/master" && $0.target != "/macro/master" })
}

@Test func gamepadInjectNormalizesTracksChangesAndLearns() {
    #expect(Signals.gamepadAxis(-1) == 0)
    #expect(Signals.gamepadAxis(0) == 0.5)
    #expect(Signals.gamepadAxis(1) == 1)

    let gp = GamepadInput()
    let t0 = Date(timeIntervalSince1970: 100)
    gp.inject(device: "DualSense Wireless", control: "lx", value: 0.75, now: t0)
    #expect(gp.value("/gamepad/dualsense-wireless/lx") == 0.75)

    // Jitter within 0.002 threshold does not advance moved timestamp.
    gp.inject(device: "DualSense Wireless", control: "lx", value: 0.751, now: t0.addingTimeInterval(0.5))
    #expect(gp.changes["/gamepad/dualsense-wireless/lx"] == t0)

    let t1 = t0.addingTimeInterval(1.0)
    gp.inject(device: "DualSense Wireless", control: "lx", value: 0.80, now: t1)
    #expect(gp.changes["/gamepad/dualsense-wireless/lx"] == t1)

    let learner = Learner(target: "/node/a/x", changes: gp.changes, now: t1.addingTimeInterval(0.1))
    #expect(learner.pick(gp.changes, now: t1.addingTimeInterval(0.15)) == nil)

    gp.inject(device: "DualSense Wireless", control: "rt", value: 0.5, now: t1.addingTimeInterval(0.2))
    #expect(learner.pick(gp.changes, now: t1.addingTimeInterval(0.25)) == "/gamepad/dualsense-wireless/rt")
}

@Test func gamepadDeadzoneAndHistoryLimitTrimming() {
    #expect(Signals.gamepadAxis(0.05, deadzone: 0.1) == 0.5)
    #expect(Signals.gamepadAxis(-0.09, deadzone: 0.1) == 0.5)
    #expect(Signals.gamepadAxis(1.0, deadzone: 0.1) == 1.0)
    #expect(Signals.gamepadAxis(-1.0, deadzone: 0.1) == 0.0)
    #expect(abs(Signals.gamepadAxis(0.55, deadzone: 0.1) - 0.75) < 1e-6)

    var history = History(limit: 5)
    for i in 1...4 {
        history.record(node: "a", reason: "s\(i)", values: ["x": .float(Double(i))], name: "n\(i)")
    }
    #expect(history.entries.count == 4)
    history.limit = 2
    #expect(history.entries.map(\.name) == ["n3", "n4"])
}
