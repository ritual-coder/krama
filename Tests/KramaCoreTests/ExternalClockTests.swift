import Foundation
import Testing
@testable import KramaCore

@Test func midiClockTracksBPMStartStopAndSongPosition() {
    var rx = MIDIClockReceiver()
    let targetBPM = 135.0
    let tickInterval = 60.0 / (targetBPM * 24.0)

    var t = 10.0
    rx.handleMessage(status: 0xFA, hostTime: t) // Start
    #expect(rx.isPlaying)
    #expect(rx.tickCount == 0)

    for _ in 0..<48 {
        t += tickInterval
        rx.handleMessage(status: 0xF8, hostTime: t)
    }
    #expect(rx.isLocked(at: t + 0.05))
    #expect(!rx.isLocked(at: t + 1.0))
    #expect(abs(rx.bpm - targetBPM) < 0.1, "expected \(targetBPM) BPM, got \(rx.bpm)")
    #expect(abs(rx.beats - 2.0) < 1e-6)

    // Song Position Pointer = 16 MIDI beats (= 4 quarter notes = 96 ticks)
    rx.handleMessage(status: 0xF2, data1: 16, data2: 0, hostTime: t)
    #expect(abs(rx.beats - 4.0) < 1e-6)

    rx.handleMessage(status: 0xFC, hostTime: t) // Stop
    #expect(!rx.isPlaying)
}

@Test func mtcDecodesQuarterFramesAndFullFrameSysEx() {
    var rx = MTCReceiver()
    let baseTC = SMPTETimecode(hours: 1, minutes: 2, seconds: 3, frames: 10, rate: .fps30)
    let qfs = MTCReceiver.quarterFrames(for: baseTC)
    var t = 100.0
    for qf in qfs {
        t += 1.0 / (30.0 * 4.0)
        rx.handleQuarterFrame(qf, hostTime: t)
    }
    #expect(rx.isLocked(at: t + 0.05))
    // Forward 8 quarter-frames advance +2 frames per MTC spec (10 -> 12)
    #expect(rx.timecode.hours == 1)
    #expect(rx.timecode.minutes == 2)
    #expect(rx.timecode.seconds == 3)
    #expect(rx.timecode.frames == 12)
    #expect(rx.timecode.rate == .fps30)

    // Full-Frame SysEx locate to 00:10:20:05 @ 25fps (rate code 1 -> 0x20)
    let sysex: [UInt8] = [0xF0, 0x7F, 0x7F, 0x01, 0x01, 0x20 | 0, 10, 20, 5, 0xF7]
    let parsed = rx.handleSysEx(sysex, hostTime: t + 0.1)
    #expect(parsed)
    #expect(rx.timecode == SMPTETimecode(hours: 0, minutes: 10, seconds: 20, frames: 5, rate: .fps25))
    #expect(rx.timecode.formatted == "00:10:20:05")
}

@Test func ltcEncodesAndDecodesAudioBiphaseMarkAcrossFrameRates() throws {
    let cases: [(SMPTETimecode, Double)] = [
        (SMPTETimecode(hours: 0, minutes: 1, seconds: 15, frames: 10, rate: .fps24), 48000.0),
        (SMPTETimecode(hours: 1, minutes: 22, seconds: 45, frames: 12, rate: .fps25), 48000.0),
        (SMPTETimecode(hours: 0, minutes: 5, seconds: 30, frames: 18, rate: .fps2997Drop), 48000.0),
        (SMPTETimecode(hours: 2, minutes: 10, seconds: 42, frames: 20, rate: .fps30), 48000.0),
    ]

    for (startTC, sr) in cases {
        let pcm = LTCEncoder.encodeFrames(startingAt: startTC, count: 6, sampleRate: sr)
        var decoder = LTCDecoder(sampleRate: sr)
        let decoded = decoder.process(samples: pcm, sampleRate: sr, hostTime: 50.0)
        let tc = try #require(decoded, "LTC failed to lock for \(startTC.rate.label)")
        #expect(decoder.isLocked(at: 50.1))
        #expect(tc.rate == startTC.rate, "rate mismatch: expected \(startTC.rate.label), got \(tc.rate.label)")
        // Last decoded frame is startTC + 5 frames
        let expectedEnd = SMPTETimecode.from(
            seconds: startTC.totalSeconds + 5.0 / startTC.rate.framesPerSecond + 1e-5,
            rate: startTC.rate
        )
        #expect(tc.hours == expectedEnd.hours)
        #expect(tc.minutes == expectedEnd.minutes)
        #expect(tc.seconds == expectedEnd.seconds)
        #expect(abs(tc.frames - expectedEnd.frames) <= 1, "expected \(expectedEnd.formatted), got \(tc.formatted)")
    }
}

@Test func abletonLinkBridgeAndExternalClockEngineSyncCleanly() {
    let engine = ExternalClockEngine()
    let internalClock = MasterClock(bpm: 120.0)

    engine.source = .abletonLink
    let ok = engine.link.parseLine(
        #"{"bpm":128.5,"beat":32.25,"phase":0.25,"quantum":4.0,"peers":3,"playing":true}"#,
        hostTime: 200.0
    )
    #expect(ok)

    let snap = engine.snapshot(at: 200.1, internalClock: internalClock)
    #expect(snap.source == .abletonLink)
    #expect(snap.locked)
    #expect(abs(snap.bpm - 128.5) < 1e-6)
    #expect(abs(snap.beats - 32.25) < 1e-6)
    #expect(abs(snap.beatPhase - 0.25) < 1e-6)
    #expect(snap.linkPeers == 3)
    #expect(snap.isPlaying)
}
