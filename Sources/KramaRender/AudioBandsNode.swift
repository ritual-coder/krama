//
//  AudioBandsNode.swift
//  KramaRender
//
//  Real-time 8-band vDSP FFT Spectrum + Spectral-Flux Onset / Beat Detector node
//  (`audio-bands` / `beat`) for the Patchbay (Audio category).
//  Uses Apple Accelerate (`vDSP_fft_zrip` + `vDSP_zvabs`) for the FFT, and ports
//  the 8-band log split, attack/release envelope shaping, and spectral-flux onset
//  detection logic from Infinite's `src/nodes/AnalyzeNodes.cpp`.
//
//  -----------------------------------------------------------------------------
//  MIT License (Infinite — src/nodes/AnalyzeNodes.cpp)
//
//  Copyright (c) 2026 n1m21n
//
//  Permission is hereby granted, free of charge, to any person obtaining a copy
//  of this software and associated documentation files (the "Software"), to deal
//  in the Software without restriction, including without limitation the rights
//  to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
//  copies of the Software, and to permit persons to whom the Software is
//  furnished to do so, subject to the following conditions:
//
//  The above copyright notice and this permission notice shall be included in all
//  copies or substantial portions of the Software.
//
//  THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
//  IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
//  FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
//  AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
//  LIABILITY, WHETHER IN CONTRACT, TORT OR OTHERWISE, ARISING FROM,
//  OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
//  SOFTWARE.
//  -----------------------------------------------------------------------------

import AVFoundation
import Accelerate
import Foundation
import KramaCore
import Metal
import QuartzCore
import os
import simd

/// Lock-free vDSP 1024-pt FFT analyzer with Infinite's 8-band log split and spectral-flux onset/beat detector.
public final class AudioBandsDSP: @unchecked Sendable {
    public static let fftSize = 1024
    public static let fftLog2: vDSP_Length = 10
    public static let spectrumSize = fftSize / 2
    public static let internalBandCount = 16
    public static let outputBandCount = 8

    public struct Snapshot: Sendable {
        public var bands: [Float] = [Float](repeating: 0, count: outputBandCount)
        public var low: Float = 0
        public var mid: Float = 0
        public var high: Float = 0
        public var level: Float = 0
        public var peak: Float = 0
        public var beatEnvelope: Float = 0
        public var beatPulse: Float = 0
        public var flux: Float = 0
        public var estimatedBPM: Double = 0
    }

    private let fftSetup: FFTSetup
    private let window: [Float]

    private struct State: Sendable {
        var real = [Float](repeating: 0, count: spectrumSize)
        var imag = [Float](repeating: 0, count: spectrumSize)
        var windowed = [Float](repeating: 0, count: fftSize)
        var magnitude = [Float](repeating: 0, count: spectrumSize)
        var prevMagnitude = [Float](repeating: 0, count: spectrumSize)
        var prevFlux: Float = 0
        var smoothedSubBands = [Float](repeating: 0, count: internalBandCount)
        var smoothedLow: Float = 0
        var smoothedMid: Float = 0
        var smoothedHigh: Float = 0
        var smoothedRMS: Float = 0
        var smoothedPeak: Float = 0
        var beatEnvelope: Float = 0
        var lastOnsetTime: Double = -10
        var onsetIntervals: [Double] = []
        var estimatedBPM: Double = 0
        var snapshot = Snapshot()
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())

    public init() {
        self.fftSetup = vDSP_create_fftsetup(Self.fftLog2, FFTRadix(kFFTRadix2))!
        self.window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: Self.fftSize, isHalfWindow: false)
    }

    deinit {
        vDSP_destroy_fftsetup(fftSetup)
    }

    public func currentSnapshot() -> Snapshot {
        lock.withLock { $0.snapshot }
    }

    public func reset() {
        lock.withLock { s in
            s.prevMagnitude = [Float](repeating: 0, count: Self.spectrumSize)
            s.prevFlux = 0
            s.smoothedSubBands = [Float](repeating: 0, count: Self.internalBandCount)
            s.smoothedLow = 0
            s.smoothedMid = 0
            s.smoothedHigh = 0
            s.smoothedRMS = 0
            s.smoothedPeak = 0
            s.beatEnvelope = 0
            s.lastOnsetTime = -10
            s.onsetIntervals.removeAll()
            s.estimatedBPM = 0
            s.snapshot = Snapshot()
        }
    }

    /// Runs a 1024-pt Hann-windowed vDSP FFT + Infinite 8-band split + spectral-flux onset detection.
    @discardableResult
    public func analyze(
        samples: [Float],
        sampleRate: Double,
        timestamp: Double,
        dt: Double,
        gain: Float = 1.0,
        attack: Float = 0.5,
        release: Float = 0.12,
        onsetThreshold: Float = 1.6,
        minFlux: Float = 0.02,
        beatDecay: Float = 6.5,
        cooldownSeconds: Double = 0.14
    ) -> Snapshot {
        let n = Self.fftSize
        guard samples.count >= n else { return currentSnapshot() }

        return lock.withLock { s in
            // 1. RMS & peak
            var meanSq: Float = 0
            var peakVal: Float = 0
            samples.withUnsafeBufferPointer { buf in
                guard let base = buf.baseAddress else { return }
                vDSP_measqv(base, 1, &meanSq, vDSP_Length(n))
                vDSP_maxmgv(base, 1, &peakVal, vDSP_Length(n))
            }
            let rms = sqrt(meanSq)

            // 2. Window & forward real vDSP FFT
            for i in 0..<n {
                s.windowed[i] = samples[i] * window[i]
            }
            s.real.withUnsafeMutableBufferPointer { rBuf in
                s.imag.withUnsafeMutableBufferPointer { iBuf in
                    var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                    s.windowed.withUnsafeBytes { raw in
                        vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(Self.spectrumSize))
                    }
                    vDSP_fft_zrip(fftSetup, &split, 1, Self.fftLog2, FFTDirection(FFT_FORWARD))
                    vDSP_zvabs(&split, 1, &s.magnitude, 1, vDSP_Length(Self.spectrumSize))
                }
            }

            let norm = 2.0 / Float(n)
            var scale = norm
            vDSP_vsmul(s.magnitude, 1, &scale, &s.magnitude, 1, vDSP_Length(Self.spectrumSize))

            // 3. Spectral-flux onset detection (ported from Infinite AnalyzeNodes.cpp)
            var flux: Float = 0
            for i in 0..<Self.spectrumSize {
                let diff = s.magnitude[i] - s.prevMagnitude[i]
                if diff > 0 { flux += diff }
            }
            let canTrigger = (timestamp - s.lastOnsetTime) >= cooldownSeconds
            let isOnset = canTrigger && flux > s.prevFlux * max(1.05, onsetThreshold) && flux > max(0.001, minFlux)
            s.prevFlux = s.prevFlux * 0.7 + flux * 0.3
            s.prevMagnitude = s.magnitude

            if isOnset {
                if s.lastOnsetTime > 0 {
                    let interval = timestamp - s.lastOnsetTime
                    if interval >= 0.25 && interval <= 1.5 { // 40..240 BPM
                        s.onsetIntervals.append(interval)
                        if s.onsetIntervals.count > 8 { s.onsetIntervals.removeFirst() }
                        let avg = s.onsetIntervals.reduce(0, +) / Double(s.onsetIntervals.count)
                        if avg > 1e-3 { s.estimatedBPM = 60.0 / avg }
                    }
                }
                s.lastOnsetTime = timestamp
                s.beatEnvelope = 1.0
            } else {
                let step = Float(max(0.0, min(dt, 0.2)))
                s.beatEnvelope = max(0.0, s.beatEnvelope * exp(-max(0.5, beatDecay) * step))
            }

            // 4. Infinite 16-subband log split (20 Hz..Nyquist) folded pairwise into 8 bands
            let nyquist = max(1000.0, sampleRate * 0.5)
            func rangeEnergy(_ fromHz: Double, _ toHz: Double) -> Float {
                let lo = max(1, Int(fromHz / nyquist * Double(Self.spectrumSize)))
                let hi = min(Self.spectrumSize - 1, max(lo, Int(toHz / nyquist * Double(Self.spectrumSize))))
                var sum: Float = 0
                for i in lo...hi { sum += s.magnitude[i] }
                return sum / Float(hi - lo + 1)
            }
            @inline(__always) func shape(_ v: Float) -> Float { min(1.0, sqrt(max(0.0, v * 12.0))) }
            let atk = min(max(attack, 0.01), 1.0)
            let rel = min(max(release, 0.005), 1.0)
            @inline(__always) func smooth(_ prev: Float, _ target: Float) -> Float {
                let rate = target > prev ? atk : rel
                return prev + (target - prev) * rate
            }

            s.smoothedRMS = smooth(s.smoothedRMS, min(1.0, rms * 3.0))
            s.smoothedPeak = smooth(s.smoothedPeak, min(1.0, peakVal))
            s.smoothedLow = smooth(s.smoothedLow, shape(rangeEnergy(20.0, 250.0)))
            s.smoothedMid = smooth(s.smoothedMid, shape(rangeEnergy(250.0, 2000.0)))
            s.smoothedHigh = smooth(s.smoothedHigh, shape(rangeEnergy(2000.0, min(16000.0, nyquist))))

            for b in 0..<Self.internalBandCount {
                let loHz = 20.0 * pow(nyquist / 20.0, Double(b) / Double(Self.internalBandCount))
                let hiHz = 20.0 * pow(nyquist / 20.0, Double(b + 1) / Double(Self.internalBandCount))
                s.smoothedSubBands[b] = smooth(s.smoothedSubBands[b], shape(rangeEnergy(loHz, hiHz)))
            }

            let g = max(0.0, gain)
            var outBands = [Float](repeating: 0, count: Self.outputBandCount)
            for b in 0..<Self.outputBandCount {
                let folded = max(s.smoothedSubBands[b * 2], s.smoothedSubBands[b * 2 + 1])
                outBands[b] = min(1.0, max(0.0, folded * g))
            }

            var snap = Snapshot()
            snap.bands = outBands
            snap.low = min(1.0, max(0.0, s.smoothedLow * g))
            snap.mid = min(1.0, max(0.0, s.smoothedMid * g))
            snap.high = min(1.0, max(0.0, s.smoothedHigh * g))
            snap.level = min(1.0, max(0.0, s.smoothedRMS * g))
            snap.peak = min(1.0, max(0.0, s.smoothedPeak * g))
            snap.beatEnvelope = s.beatEnvelope
            snap.beatPulse = isOnset ? 1.0 : 0.0
            snap.flux = flux
            snap.estimatedBPM = s.estimatedBPM
            s.snapshot = snap
            return snap
        }
    }
}

/// Patchbay **Audio Bands + Beat** analyzer node (`audio-bands` / `beat`) in the **Audio** category.
/// Exposes 8 log-spaced vDSP FFT bands (`b1`…`b8`), `low`, `mid`, `high`, `level`, and spectral-flux
/// `beat` envelope as live Patchbay signals + renders a real-time GPU spectrum & beat meter texture.
@MainActor
public final class AudioBandsNode: CanvasNode, StatusBadgeProviding, DefaultValueProviding {
    public static let signalOutputPortNames: [String] = [
        "beat", "level", "low", "mid", "high",
        "b1", "b2", "b3", "b4", "b5", "b6", "b7", "b8",
    ]

    public enum InputSource: String, CaseIterable, Sendable {
        case auto = "Auto"
        case audioFile = "Audio Node"
        case microphone = "Microphone"
        case testBeat = "Test Beat"
    }

    public static let defaultParams: [String: ParamValue] = [
        "source": .string(InputSource.auto.rawValue),
        "gain": .float(1.0),
        "attack": .float(0.5),
        "release": .float(0.12),
        "threshold": .float(1.6),
        "min_flux": .float(0.02),
        "beat_decay": .float(6.5),
        "cooldown": .float(0.14),
    ]

    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    public let dsp = AudioBandsDSP()
    private var snapshot = AudioBandsDSP.Snapshot()

    // Parameters
    private var source: InputSource = .auto
    private var gain: Double = 1.0
    private var attack: Double = 0.5
    private var release: Double = 0.12
    private var threshold: Double = 1.6
    private var minFlux: Double = 0.02
    private var beatDecay: Double = 6.5
    private var cooldown: Double = 0.14

    private struct MicRingState: Sendable {
        var samples = [Float](repeating: 0, count: AudioBandsDSP.fftSize)
        var writeIndex = 0
        var filled = 0
        var sampleRate = 48000.0
        var ltcTap: (@Sendable (UnsafeBufferPointer<Float>, Double) -> Void)? = nil
    }

    public func setLTCTap(_ tap: (@Sendable (UnsafeBufferPointer<Float>, Double) -> Void)?) {
        micRing.withLock { $0.ltcTap = tap }
    }

    // Live microphone capture (started only when source == .microphone)
    private var micEngine: AVAudioEngine?
    private let micRing = OSAllocatedUnfairLock(initialState: MicRingState())
    private var micError: String?
    private var synthPhase: Double = 0

    private struct MeterUniforms {
        var bands0: SIMD4<Float> // b1..b4
        var bands1: SIMD4<Float> // b5..b8
        var summary: SIMD4<Float> // x = low, y = mid, z = high, w = level
        var beatAndPeak: SIMD4<Float> // x = beatEnvelope, y = beatPulse, z = peak, w = 0
    }

    private lazy var pipeline: MTLRenderPipelineState? = {
        guard let lib = try? context.device.makeLibrary(source: Self.metalSource, options: nil),
              let vs = lib.makeFunction(name: "audioBandsVS"),
              let fs = lib.makeFunction(name: "audioBandsFS") else { return nil }
        let d = MTLRenderPipelineDescriptor()
        d.label = "KramaAudioBands.Meter"
        d.vertexFunction = vs
        d.fragmentFunction = fs
        d.colorAttachments[0].pixelFormat = RenderContext.pixelFormat
        return try? context.device.makeRenderPipelineState(descriptor: d)
    }()

    public init(id: NodeID, context: RenderContext) {
        self.id = id
        self.context = context
        self.outputTexture = try? context.makeTarget(width: 512, height: 288)
        updateStatusBadge()
    }

    isolated deinit {
        micEngine?.inputNode.removeTap(onBus: 0)
        micEngine?.stop()
    }

    public var needsRender: Bool { true }

    public func signalValues() -> [String: Double] {
        [
            "out": Double(snapshot.beatEnvelope),
            "beat": Double(snapshot.beatEnvelope),
            "onset": Double(snapshot.beatEnvelope),
            "pulse": Double(snapshot.beatPulse),
            "level": Double(snapshot.level),
            "rms": Double(snapshot.level),
            "peak": Double(snapshot.peak),
            "low": Double(snapshot.low),
            "mid": Double(snapshot.mid),
            "high": Double(snapshot.high),
            "b1": Double(snapshot.bands[0]),
            "b2": Double(snapshot.bands[1]),
            "b3": Double(snapshot.bands[2]),
            "b4": Double(snapshot.bands[3]),
            "b5": Double(snapshot.bands[4]),
            "b6": Double(snapshot.bands[5]),
            "b7": Double(snapshot.bands[6]),
            "b8": Double(snapshot.bands[7]),
            "bpm": snapshot.estimatedBPM,
        ]
    }

    public var primarySignalValue: Double {
        Double(snapshot.beatEnvelope)
    }

    public var spreadValues: [Double] {
        snapshot.bands.map(Double.init)
    }

    private func updateStatusBadge() {
        if let err = micError, source == .microphone {
            statusBadge = "Mic: \(err)"
            return
        }
        let bpmText = snapshot.estimatedBPM > 30 ? String(format: " · %.0f BPM", snapshot.estimatedBPM) : ""
        let beatTag = snapshot.beatEnvelope > 0.45 ? " ● BEAT" : ""
        statusBadge = "\(source.rawValue)\(bpmText)\(beatTag)"
    }

    private func syncMicrophoneState() {
        if source == .microphone {
            startMicrophoneIfNeeded()
        } else {
            stopMicrophone()
        }
    }

    private nonisolated static func installMicTap(
        on input: AVAudioInputNode,
        format: AVAudioFormat,
        ring: OSAllocatedUnfairLock<MicRingState>,
        sampleRate sr: Double
    ) {
        input.installTap(onBus: 0, bufferSize: 512, format: format) { buffer, _ in
            let count = Int(buffer.frameLength)
            guard count > 0, let ch = buffer.floatChannelData else { return }
            nonisolated(unsafe) let ptr = ch[0]
            let tap: (@Sendable (UnsafeBufferPointer<Float>, Double) -> Void)? = ring.withLock { r in
                r.sampleRate = sr
                let n = r.samples.count
                for i in 0..<count {
                    r.samples[r.writeIndex] = ptr[i]
                    r.writeIndex = (r.writeIndex + 1) % n
                }
                r.filled = min(n, r.filled + count)
                return r.ltcTap
            }
            if let tap {
                tap(UnsafeBufferPointer(start: ptr, count: count), sr)
            }
        }
    }

    private func startMicrophoneIfNeeded() {
        guard micEngine == nil else { return }
        micError = nil
        let eng = AVAudioEngine()
        let input = eng.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else {
            micError = "no input"
            updateStatusBadge()
            return
        }
        Self.installMicTap(on: input, format: format, ring: micRing, sampleRate: format.sampleRate)
        do {
            try eng.start()
            micEngine = eng
        } catch {
            input.removeTap(onBus: 0)
            micError = "unavailable"
        }
        updateStatusBadge()
    }

    private func stopMicrophone() {
        guard let eng = micEngine else { return }
        eng.inputNode.removeTap(onBus: 0)
        eng.stop()
        micEngine = nil
    }

    private func readMicSamples() -> (samples: [Float], sampleRate: Double)? {
        micRing.withLock { r in
            let n = r.samples.count
            guard r.filled >= n else { return nil }
            var out = [Float](repeating: 0, count: n)
            let head = r.writeIndex
            let tail = n - head
            for i in 0..<tail { out[i] = r.samples[head + i] }
            for i in 0..<head { out[tail + i] = r.samples[i] }
            return (out, r.sampleRate)
        }
    }

    /// Synthesizes a rhythmic kick + snare + hi-hat test PCM window at `bpm` so the real
    /// vDSP FFT and spectral-flux onset detector can be tested live without external audio.
    private func synthesizeTestBeatWindow(time: Double, bpm: Double) -> (samples: [Float], sampleRate: Double) {
        let sr = 48000.0
        let n = AudioBandsDSP.fftSize
        var buf = [Float](repeating: 0, count: n)
        let beatDur = 60.0 / max(40.0, min(240.0, bpm))
        let baseT = time - Double(n) / sr
        for i in 0..<n {
            let t = max(0.0, baseT + Double(i) / sr)
            let beatIdx = Int(floor(t / beatDur))
            let bt = t - Double(beatIdx) * beatDur
            // Kick on every beat (swept 140 Hz -> 48 Hz sine)
            let kickEnv = exp(-bt * 18.0)
            let kickFreq = 48.0 + 95.0 * exp(-bt * 28.0)
            let kick = sin(2.0 * .pi * kickFreq * bt) * kickEnv * 0.72
            // Snare mid/high burst on beats 2 & 4
            var snare = 0.0
            if beatIdx % 2 == 1 {
                let sEnv = exp(-bt * 26.0)
                let h = sin(Double(i) * 12.9898 + t * 43758.5453)
                let white = (h - floor(h)) * 2.0 - 1.0
                snare = (sin(2.0 * .pi * 210.0 * bt) * 0.35 + white * 0.5) * sEnv * 0.45
            }
            // Offbeat hi-hat shimmer in upper bands
            let halfBt = (t + beatDur * 0.5).truncatingRemainder(dividingBy: beatDur)
            let hatEnv = exp(-halfBt * 55.0)
            let hat = sin(2.0 * .pi * 7800.0 * t + sin(2.0 * .pi * 3100.0 * t)) * hatEnv * 0.22
            buf[i] = Float(max(-1.0, min(1.0, kick + snare + hat)))
        }
        return (buf, sr)
    }

    /// Steps the vDSP FFT + Infinite 8-band & onset detector once per frame.
    public func stepAnalysis(audioNode: AudioNode?, time: Double, dt: Double, bpm: Double) {
        let pcm: (samples: [Float], sampleRate: Double)?
        switch source {
        case .auto:
            if let live = audioNode?.recentMonoSamples(count: AudioBandsDSP.fftSize) {
                pcm = live
            } else {
                pcm = synthesizeTestBeatWindow(time: time, bpm: bpm)
            }
        case .audioFile:
            pcm = audioNode?.recentMonoSamples(count: AudioBandsDSP.fftSize)
        case .microphone:
            startMicrophoneIfNeeded()
            pcm = readMicSamples()
        case .testBeat:
            pcm = synthesizeTestBeatWindow(time: time, bpm: bpm)
        }

        let inputSamples = pcm?.samples ?? [Float](repeating: 0, count: AudioBandsDSP.fftSize)
        let sr = pcm?.sampleRate ?? 48000.0
        snapshot = dsp.analyze(
            samples: inputSamples,
            sampleRate: sr,
            timestamp: time,
            dt: dt,
            gain: Float(gain),
            attack: Float(attack),
            release: Float(release),
            onsetThreshold: Float(threshold),
            minFlux: Float(minFlux),
            beatDecay: Float(beatDecay),
            cooldownSeconds: cooldown
        )
        updateStatusBadge()
    }

    public var paramSpecs: [ParamSpec] {
        [
            ParamSpec("source", .choice(InputSource.allCases.map(\.rawValue)), "Audio input source (Auto uses playing Audio Node or Test Beat fallback)", group: "Audio"),
            ParamSpec("gain", .number(0.0...4.0), "Output gain multiplier across all 8 bands and RMS", group: "Audio", step: 0.05),
            ParamSpec("attack", .number(0.05...1.0), "Rising envelope responsiveness (1.0 = instant)", group: "Smoothing", step: 0.01),
            ParamSpec("release", .number(0.01...1.0), "Falling envelope decay rate per frame", group: "Smoothing", step: 0.01),
            ParamSpec("threshold", .number(1.05...4.0), "Spectral-flux onset threshold multiplier (Infinite default: 1.6)", group: "Beat / Onset", step: 0.05),
            ParamSpec("min_flux", .number(0.002...0.2), "Minimum spectral-flux floor to ignore silence noise", group: "Beat / Onset", step: 0.002),
            ParamSpec("beat_decay", .number(1.0...25.0), "Beat envelope decay speed (higher = snappier flash)", group: "Beat / Onset", step: 0.25),
            ParamSpec("cooldown", .number(0.05...0.5), "Minimum seconds between consecutive beat triggers", group: "Beat / Onset", step: 0.01),
        ]
    }

    public func defaultValue(_ name: String) -> ParamValue? {
        Self.defaultParams[name]
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "source": .string(source.rawValue)
        case "gain": .float(gain)
        case "attack": .float(attack)
        case "release": .float(release)
        case "threshold": .float(threshold)
        case "min_flux": .float(minFlux)
        case "beat_decay": .float(beatDecay)
        case "cooldown": .float(cooldown)
        default: nil
        }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("source", .string(let s)):
            guard let next = InputSource.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(s) == .orderedSame }) else { return }
            source = next
            syncMicrophoneState()
        case ("gain", .float(let v)) where v.isFinite: gain = min(max(v, 0.0), 8.0)
        case ("attack", .float(let v)) where v.isFinite: attack = min(max(v, 0.01), 1.0)
        case ("release", .float(let v)) where v.isFinite: release = min(max(v, 0.005), 1.0)
        case ("threshold", .float(let v)) where v.isFinite: threshold = min(max(v, 1.05), 8.0)
        case ("min_flux", .float(let v)) where v.isFinite: minFlux = min(max(v, 0.0005), 1.0)
        case ("beat_decay", .float(let v)) where v.isFinite: beatDecay = min(max(v, 0.5), 40.0)
        case ("cooldown", .float(let v)) where v.isFinite: cooldown = min(max(v, 0.02), 2.0)
        default: return
        }
        updateStatusBadge()
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard let dst = outputTexture, let pso = pipeline else { return }
        let b = snapshot.bands
        var u = MeterUniforms(
            bands0: SIMD4(b[0], b[1], b[2], b[3]),
            bands1: SIMD4(b[4], b[5], b[6], b[7]),
            summary: SIMD4(snapshot.low, snapshot.mid, snapshot.high, snapshot.level),
            beatAndPeak: SIMD4(snapshot.beatEnvelope, snapshot.beatPulse, snapshot.peak, 0)
        )

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = dst
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].clearColor = MTLClearColorMake(0.04, 0.05, 0.07, 1.0)
        pass.colorAttachments[0].storeAction = .store
        guard let enc = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        enc.label = "KramaAudioBands.MeterPass"
        enc.setRenderPipelineState(pso)
        enc.setFragmentBytes(&u, length: MemoryLayout<MeterUniforms>.stride, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
    }

    private nonisolated static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct MeterV {
        float4 position [[position]];
        float2 uv;
    };

    struct MeterUniforms {
        float4 bands0;      // b1..b4
        float4 bands1;      // b5..b8
        float4 summary;     // low, mid, high, level
        float4 beatAndPeak; // beatEnv, beatPulse, peak, 0
    };

    vertex MeterV audioBandsVS(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        MeterV out;
        out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
        out.uv = float2(p.x, 1.0 - p.y);
        return out;
    }

    fragment float4 audioBandsFS(MeterV in [[stage_in]], constant MeterUniforms &u [[buffer(0)]]) {
        float2 uv = in.uv;
        float y = 1.0 - uv.y; // 0 bottom, 1 top
        float3 bg = mix(float3(0.035, 0.045, 0.065), float3(0.06, 0.075, 0.105), y);

        // Top Beat / Onset pulse bar (y in 0.84..0.94)
        float beatEnv = clamp(u.beatAndPeak.x, 0.0, 1.0);
        if (uv.x > 0.06 && uv.x < 0.94 && y > 0.84 && y < 0.93) {
            float barPos = (uv.x - 0.06) / 0.88;
            float3 track = float3(0.11, 0.13, 0.17);
            float3 beatCol = mix(float3(0.95, 0.35, 0.2), float3(1.0, 0.85, 0.3), beatEnv);
            float fill = step(barPos, beatEnv);
            return float4(mix(track, beatCol, fill) + beatCol * beatEnv * 0.25, 1.0);
        }

        // 8 main log-spaced FFT band bars (x in 0.06..0.78, y in 0.10..0.78)
        if (uv.x >= 0.06 && uv.x <= 0.78 && y >= 0.10 && y <= 0.78) {
            float nx = (uv.x - 0.06) / 0.72 * 8.0;
            int idx = clamp(int(floor(nx)), 0, 7);
            float cellX = fract(nx);
            float ny = (y - 0.10) / 0.68;
            if (cellX > 0.14 && cellX < 0.86) {
                float vals[8] = { u.bands0.x, u.bands0.y, u.bands0.z, u.bands0.w, u.bands1.x, u.bands1.y, u.bands1.z, u.bands1.w };
                float h = clamp(vals[idx], 0.0, 1.0);
                // Segmented LED look
                float seg = fract(ny * 16.0);
                float segMask = step(0.16, seg);
                float3 lowC = float3(0.16, 0.72, 0.98);
                float3 midC = float3(0.22, 0.92, 0.65);
                float3 hiC  = float3(1.0, 0.65, 0.24);
                float t = float(idx) / 7.0;
                float3 barCol = t < 0.5 ? mix(lowC, midC, t * 2.0) : mix(midC, hiC, (t - 0.5) * 2.0);
                float lit = step(ny, h) * segMask;
                float3 track = float3(0.09, 0.11, 0.15) * segMask;
                return float4(mix(track, barCol * (0.75 + 0.35 * ny), lit), 1.0);
            }
        }

        // Right-hand Low / Mid / High summary strip (x in 0.82..0.94, y in 0.10..0.78)
        if (uv.x >= 0.82 && uv.x <= 0.94 && y >= 0.10 && y <= 0.78) {
            float nx = (uv.x - 0.82) / 0.12 * 3.0;
            int idx = clamp(int(floor(nx)), 0, 2);
            float cellX = fract(nx);
            float ny = (y - 0.10) / 0.68;
            if (cellX > 0.18 && cellX < 0.82) {
                float sVals[3] = { u.summary.x, u.summary.y, u.summary.z };
                float3 sCols[3] = { float3(0.95, 0.35, 0.55), float3(0.35, 0.88, 0.55), float3(0.35, 0.72, 1.0) };
                float lit = step(ny, clamp(sVals[idx], 0.0, 1.0));
                return float4(mix(float3(0.09, 0.11, 0.15), sCols[idx], lit), 1.0);
            }
        }

        // Subtle beat border glow
        float edge = max(abs(uv.x - 0.5), abs(uv.y - 0.5)) * 2.0;
        float glow = smoothstep(0.92, 1.0, edge) * beatEnv * 0.45;
        return float4(bg + float3(1.0, 0.55, 0.2) * glow, 1.0);
    }
    """
}
