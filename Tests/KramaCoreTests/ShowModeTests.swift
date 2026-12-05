import Foundation
import Testing
@testable import KramaCore

@Test func showModeAllowListBlocksDestructiveCommands() {
    var mode = ShowModeState()
    #expect(mode.isCommandAllowed("rm"))
    #expect(mode.isCommandAllowed("cue"))

    mode.isActive = true
    #expect(mode.isCommandAllowed("cue"))
    #expect(mode.isCommandAllowed("deck"))
    #expect(mode.isCommandAllowed("surface"))
    #expect(mode.isCommandAllowed("ls"))
    #expect(!mode.isCommandAllowed("rm"))
    #expect(!mode.isCommandAllowed("pipe"))
    #expect(!mode.isCommandAllowed("fork"))
    #expect(!mode.isCommandAllowed("code"))
    #expect(mode.blockedReason(for: "rm") == "rm: blocked while Show Mode is active")
}

@Test func showManifestParsesStudioTOMLAndResolvesPaths() throws {
    let baseURL = URL(fileURLWithPath: "/tmp/gallery/main.studio.toml")
    let toml = """
    [show]
    name = "Opening Night"
    file = "shaders/plasma.fs"
    fullscreen_output = true
    display = 1
    bpm = 128
    theme = "dark"
    watchdog_seconds = 3.5
    start_cue = 2
    lock = true

    [deck]
    blind_preview = true

    [cue.intro]
    name = "Intro"
    fade = 1.5
    column = 1

    [cue.drop]
    fade = 0.25
    column = 3
    """
    let manifest = try ShowManifest(toml: toml, baseURL: baseURL)
    #expect(manifest.name == "Opening Night")
    #expect(manifest.file == "/tmp/gallery/shaders/plasma.fs")
    #expect(manifest.fullscreenOutput)
    #expect(manifest.displayIndex == 1)
    #expect(manifest.bpm == 128)
    #expect(manifest.theme == .dark)
    #expect(manifest.watchdogSeconds == 3.5)
    #expect(manifest.startCue == 2)
    #expect(manifest.lock)
    #expect(manifest.blindPreview)
    #expect(manifest.cues.count == 2)
    #expect(manifest.cues[0] == ShowManifest.CueEntry(name: "Intro", fade: 1.5, deckColumn: 0))
    #expect(manifest.cues[1] == ShowManifest.CueEntry(name: "drop", fade: 0.25, deckColumn: 2))
}

@Test func kioskWatchdogDetectsLostOutputAndRenderStall() {
    var wd = KioskWatchdog(intervalSeconds: 4.0, startTime: 10.0)

    // Healthy when frames advance and output stays open.
    #expect(wd.evaluate(now: 12.0, frameCount: 1, expectsOutput: true, outputActive: true) == .healthy)
    #expect(wd.evaluate(now: 14.0, frameCount: 60, expectsOutput: true, outputActive: true) == .healthy)

    // Missing output window triggers immediate output recovery.
    #expect(wd.evaluate(now: 15.0, frameCount: 60, expectsOutput: true, outputActive: false) == .recoverOutput)
    #expect(wd.outputRecoveryCount == 1)

    // Stalled frames below threshold stay healthy, crossing >= 4s triggers stall recovery.
    #expect(wd.evaluate(now: 17.5, frameCount: 60, expectsOutput: true, outputActive: true) == .healthy)
    #expect(wd.evaluate(now: 19.1, frameCount: 60, expectsOutput: true, outputActive: true) == .recoverRenderStall)
    #expect(wd.stallRecoveryCount == 1)
}
