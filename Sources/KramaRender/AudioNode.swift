import AVFoundation
import Accelerate
import KramaCore
import Metal
import os

/// Turns audio samples into 64 spectrum bands plus an overall level. Fed from the audio
/// tap's thread, read from the main thread.
final class SpectrumAnalyzer: @unchecked Sendable {
    static let bandCount = 64
    static let textureWidth = 256
    static let fftSize = 4096
    static let waveSampleCount = 1024
    private let setup: FFTSetup
    private let window: [Float]
    private struct RingState: Sendable {
        var left = [Float](repeating: 0, count: fftSize)
        var right = [Float](repeating: 0, count: fftSize)
        var writeIndex = 0
        var filled = 0
        var liveTapEnabled = true
        var ltcTap: (@Sendable (UnsafeBufferPointer<Float>, Double) -> Void)? = nil
    }
    private let ring = OSAllocatedUnfairLock(initialState: RingState())
    private let state = OSAllocatedUnfairLock(initialState: (
        bands: [Float](repeating: 0, count: bandCount),
        rms: Float(0),
        wave: SpectrumAnalyzer.neutralWaveBytes(),
        fft: SpectrumAnalyzer.emptyFFTBytes()
    ))

    private static func neutralWaveBytes() -> [UInt8] {
        var bytes = [UInt8](repeating: 128, count: textureWidth * 2 * 4)
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        return bytes
    }

    private static func emptyFFTBytes() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: textureWidth * 2 * 4)
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        return bytes
    }

    init() {
        setup = vDSP_create_fftsetup(12, FFTRadix(kFFTRadix2))!  // 2^12 = 4096
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: Self.fftSize, isHalfWindow: false)
    }

    deinit { vDSP_destroy_fftsetup(setup) }

    func snapshot() -> (bands: [Float], rms: Float, wave: [UInt8], fft: [UInt8]) { state.withLock { $0 } }

    /// Returns the most recent `count` mono-summed PCM samples (up to `fftSize`) for downstream analyzers like `AudioBandsNode`.
    func recentMonoSamples(count: Int) -> [Float]? {
        let want = min(max(1, count), Self.fftSize)
        return ring.withLock { r in
            guard r.filled >= want else { return nil }
            let n = Self.fftSize
            var out = [Float](repeating: 0, count: want)
            let start = (r.writeIndex - want + n) % n
            for i in 0..<want {
                let idx = (start + i) % n
                out[i] = 0.5 * (r.left[idx] + r.right[idx])
            }
            return out
        }
    }

    func setLiveTapEnabled(_ enabled: Bool) {
        ring.withLock { r in
            r.liveTapEnabled = enabled
            if enabled {
                r.writeIndex = 0
                r.filled = 0
            }
        }
    }

    func setLTCTap(_ tap: (@Sendable (UnsafeBufferPointer<Float>, Double) -> Void)?) {
        ring.withLock { $0.ltcTap = tap }
    }

    /// Append live audio tap frames into a 4096-sample sliding stereo ring buffer and analyse.
    func process(_ buffer: AVAudioPCMBuffer) {
        let count = Int(buffer.frameLength)
        guard count > 0, let channelData = buffer.floatChannelData else { return }
        let channelCount = max(1, Int(buffer.format.channelCount))
        nonisolated(unsafe) let ch0 = channelData[0]
        nonisolated(unsafe) let ch1 = channelCount > 1 ? channelData[1] : ch0

        if let tap = ring.withLock({ $0.ltcTap }) {
            tap(UnsafeBufferPointer(start: ch0, count: count), buffer.format.sampleRate)
        }

        let readyWindow: ([Float], [Float])? = ring.withLock { r in
            guard r.liveTapEnabled else { return nil }
            let n = Self.fftSize
            if count >= n {
                let tail = count - n
                r.left.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress?.update(from: ch0 + tail, count: n)
                }
                r.right.withUnsafeMutableBufferPointer { dst in
                    dst.baseAddress?.update(from: ch1 + tail, count: n)
                }
                r.writeIndex = 0
                r.filled = n
            } else {
                let firstPart = min(count, n - r.writeIndex)
                let secondPart = count - firstPart
                r.left.withUnsafeMutableBufferPointer { dst in
                    guard let base = dst.baseAddress else { return }
                    (base + r.writeIndex).update(from: ch0, count: firstPart)
                    if secondPart > 0 {
                        base.update(from: ch0 + firstPart, count: secondPart)
                    }
                }
                r.right.withUnsafeMutableBufferPointer { dst in
                    guard let base = dst.baseAddress else { return }
                    (base + r.writeIndex).update(from: ch1, count: firstPart)
                    if secondPart > 0 {
                        base.update(from: ch1 + firstPart, count: secondPart)
                    }
                }
                r.writeIndex = (r.writeIndex + count) % n
                r.filled = min(n, r.filled + count)
            }
            guard r.filled >= n else { return nil }
            var left = [Float](repeating: 0, count: n)
            var right = [Float](repeating: 0, count: n)
            let head = r.writeIndex
            let tailCount = n - head
            left.withUnsafeMutableBufferPointer { dst in
                r.left.withUnsafeBufferPointer { src in
                    guard let d = dst.baseAddress, let s = src.baseAddress else { return }
                    d.update(from: s + head, count: tailCount)
                    if head > 0 { (d + tailCount).update(from: s, count: head) }
                }
            }
            right.withUnsafeMutableBufferPointer { dst in
                r.right.withUnsafeBufferPointer { src in
                    guard let d = dst.baseAddress, let s = src.baseAddress else { return }
                    d.update(from: s + head, count: tailCount)
                    if head > 0 { (d + tailCount).update(from: s, count: head) }
                }
            }
            return (left, right)
        }

        if let (left, right) = readyWindow {
            let channels: [[Float]] = channelCount > 1 ? [left, right] : [left]
            analyze(channels: channels, sampleRate: Float(buffer.format.sampleRate))
        }
    }

    /// Deterministically slice a 4096-sample window centered at `centerFrame` from a decoded PCM buffer.
    func analyzeBuffer(_ buffer: AVAudioPCMBuffer, centeredAt centerFrame: Int) {
        let total = Int(buffer.frameLength)
        let n = Self.fftSize
        let half = n / 2
        let channelCount = max(1, Int(buffer.format.channelCount))
        var channels = [[Float]](repeating: [Float](repeating: 0, count: n), count: channelCount)
        if total > 0, let data = buffer.floatChannelData {
            let winStart = centerFrame - half
            let copyStart = max(0, winStart)
            let copyEnd = min(total, winStart + n)
            if copyEnd > copyStart {
                let dstOffset = copyStart - winStart
                let copyCount = copyEnd - copyStart
                for ch in 0..<channelCount {
                    channels[ch].withUnsafeMutableBufferPointer { dst in
                        (dst.baseAddress! + dstOffset).update(from: data[ch] + copyStart, count: copyCount)
                    }
                }
            }
        }
        analyze(channels: channels, sampleRate: Float(buffer.format.sampleRate))
    }

    /// Analyse a `fftSize`-sample multi-channel window (stereo waveform, multi-channel RMS, 4096-pt FFT).
    func analyze(channels: [[Float]], sampleRate: Float) {
        let n = Self.fftSize
        guard let ch0 = channels.first, ch0.count == n else { return }
        let ch1 = channels.count > 1 && channels[1].count == n ? channels[1] : ch0

        var wave = [UInt8](repeating: 255, count: Self.textureWidth * 2 * 4)
        let waveWindow = Self.waveSampleCount
        let waveStart = n - waveWindow
        for row in 0..<2 {
            let src = row == 0 ? ch0 : ch1
            let rowBase = row * Self.textureWidth * 4
            for x in 0..<Self.textureWidth {
                let sampleIndex = waveStart + min(waveWindow - 1, x * waveWindow / Self.textureWidth)
                let clamped = min(max(src[sampleIndex], -1), 1)
                let byte = UInt8(clamping: Int((clamped * 0.5 + 0.5) * 255.0))
                let offset = rowBase + x * 4
                wave[offset] = byte
                wave[offset + 1] = byte
                wave[offset + 2] = byte
            }
        }

        // Compute RMS across all channels so stereo / hard-panned material is measured accurately.
        var meanSquareSum: Float = 0
        for ch in channels where ch.count == n {
            var ms: Float = 0
            vDSP_measqv(ch, 1, &ms, vDSP_Length(n))
            meanSquareSum += ms
        }
        let rms = sqrt(meanSquareSum / Float(max(1, channels.count)))

        // Compute 4096-pt Hann-windowed FFT power average across all channels.
        let halfN = n / 2
        var powerSum = [Float](repeating: 0, count: halfN)
        var real = [Float](repeating: 0, count: halfN)
        var imaginary = [Float](repeating: 0, count: halfN)
        var magSq = [Float](repeating: 0, count: halfN)
        var windowed = [Float](repeating: 0, count: n)
        for ch in channels where ch.count == n {
            vDSP.multiply(ch, window, result: &windowed)
            real.withUnsafeMutableBufferPointer { r in
                imaginary.withUnsafeMutableBufferPointer { i in
                    var split = DSPSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    windowed.withUnsafeBytes { raw in
                        vDSP_ctoz(raw.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(halfN))
                    }
                    vDSP_fft_zrip(setup, &split, 1, 12, FFTDirection(FFT_FORWARD))
                    vDSP_zvmags(&split, 1, &magSq, 1, vDSP_Length(halfN))
                }
            }
            vDSP.add(powerSum, magSq, result: &powerSum)
        }
        let invCh = 1.0 / Float(max(1, channels.count))
        var magnitudes = [Float](repeating: 0, count: halfN)
        for b in 0..<halfN {
            magnitudes[b] = sqrt(powerSum[b] * invCh)
        }

        // 256-bin FFT texture on the 60 dB scale for ISF `"TYPE": "audioFFT"` shaders (4 bins per texel = 0..Nyquist/2).
        var fft = [UInt8](repeating: 255, count: Self.textureWidth * 2 * 4)
        let binsPerTexel = max(1, (halfN / 2) / Self.textureWidth)  // 1024 / 256 = 4
        for x in 0..<Self.textureWidth {
            let startBin = x * binsPerTexel
            let endBin = min(halfN, startBin + binsPerTexel)
            let mag = magnitudes[startBin..<endBin].max() ?? 0
            let decibels = 20 * log10(max(mag / Float(halfN), 1e-6))
            let level = min(1, max(0, (decibels + 60) / 60))
            let byte = UInt8(clamping: Int(level * 255.0))
            for row in 0..<2 {
                let offset = (row * Self.textureWidth + x) * 4
                fft[offset] = byte
                fft[offset + 1] = byte
                fft[offset + 2] = byte
            }
        }

        // 64 bands spaced evenly in pitch from 20 Hz to 20 kHz; each takes its loudest bin,
        // shown on a 60 dB scale so quiet detail is visible.
        let binWidth = sampleRate / Float(n)
        var bands = [Float](repeating: 0, count: Self.bandCount)
        for band in 0..<Self.bandCount {
            let low = 20 * powf(1000, Float(band) / Float(Self.bandCount)), high = 20 * powf(1000, Float(band + 1) / Float(Self.bandCount))
            let first = min(halfN - 1, max(1, Int(low / binWidth))), last = min(halfN - 1, max(first, Int(high / binWidth)))
            let peak = magnitudes[first...last].max() ?? 0
            // A full-scale sine through a Hann window peaks at fftSize / 2 after vDSP's scaling.
            let decibels = 20 * log10(max(peak / Float(halfN), 1e-6))
            bands[band] = min(1, max(0, (decibels + 60) / 60))
        }
        let result = (bands: bands, rms: rms, wave: wave, fft: fft)
        state.withLock { $0 = result }
    }
}

/// An audio file playing in a loop, drawn as a live spectrum. Its levels are the control
/// signals the parameter bus will carry in Phase 3.
///
/// Sound path: player -> time/pitch -> equaliser -> output. The spectrum
/// is read after the equaliser, before the mute, so it shows what you would hear.
///
/// Trim, reverse and fades are made by building a new buffer from the decoded file and
/// playing that; every timing change goes through `replay(from:)`.
///
/// shortcut: the whole file is decoded into memory, which is fine for clips and wasteful for
/// hour-long files; stream from disk when that matters. Changing a timing setting restarts
/// playback at the same moment, which can click. File playback only: live inputs
/// (microphone, interfaces) and plugins come later.
@MainActor
public final class AudioNode: CanvasNode {
    public let id: NodeID
    public let sourceURL: URL
    public private(set) var outputTexture: MTLTexture?
    /// 256×2 BGRA8 stereo waveform texture for ISF `"TYPE": "audio"` shaders.
    public let waveTexture: MTLTexture
    /// 256×2 BGRA8 FFT spectrum texture for ISF `"TYPE": "audioFFT"` shaders.
    public let fftTexture: MTLTexture
    public static let supportedExtensions: Set<String> = ["wav", "aif", "aiff", "mp3", "m4a", "aac", "flac", "caf"]

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private let eq = AVAudioUnitEQ(numberOfBands: 3)
    private let analyzer = SpectrumAnalyzer()
    private let pipeline: MTLRenderPipelineState
    private var peaks = [Float](repeating: 0, count: 64)
    public var barColor = SIMD4<Float>(0.35, 0.80, 0.55, 1)
    public var lowColor = SIMD4<Float>(0.18, 0.72, 0.95, 1)
    public var midColor = SIMD4<Float>(0.22, 0.92, 0.68, 1)
    public var highColor = SIMD4<Float>(0.98, 0.72, 0.28, 1)
    public var bgColor = SIMD4<Float>(0.04, 0.05, 0.07, 1)

    /// Maximum duration (seconds) and frame count decoded into memory (prevents OOM on multi-hour mixes).
    public nonisolated static let maxDecodeDurationSeconds: Double = 1800.0
    public nonisolated static let maxDecodeFrames: AVAudioFramePosition = 96_000_000
    /// Files longer than this decode off the main thread in `Task.detached` so rendering never stalls.
    public nonisolated static let asyncDecodeThresholdSeconds: Double = 5.0
    private nonisolated static let decodeChunkFrames: AVAudioFrameCount = 65_536

    private struct SendableAudioBuffer: @unchecked Sendable {
        let buffer: AVAudioPCMBuffer
    }

    /// The decoded file, and the piece of it actually played (trimmed, reversed, faded).
    private var source: AVAudioPCMBuffer
    private var playable: AVAudioPCMBuffer
    private var decodeTask: Task<Void, Never>?
    private var isDecoding = false
    public private(set) var decodeError: String? = nil
    private var knownDuration: Double
    private var duration: Double { isDecoding ? knownDuration : Double(source.frameLength) / source.format.sampleRate }
    private var sampleRate: Double { source.format.sampleRate }
    public var isLoading: Bool { isDecoding }

    private var looping = true
    private var userPaused = false
    private var start = 0.0, end: Double? = nil, reverse = false, fadeIn = 0.0, fadeOut = 0.0
    /// Frame of `playable` where the current play began, to tell the position.
    private var playOffset = 0
    /// Bumped on every replay; an end-of-pass report from an older one is ignored (stopping
    /// a player reports its flushed buffers as finished too).
    private var generation = 0
    private let ended = OSAllocatedUnfairLock(initialState: (generation: 0, ended: false))
    private var offlineMode = false
    private var wasPlayingBeforeOffline = false

    public var totalDuration: Double { duration }
    public var activeStartSeconds: Double { trimRange.0 }
    public var activeEndSeconds: Double { trimRange.1 }
    public var activeDuration: Double { max(0, trimRange.1 - trimRange.0) }

    /// Returns the most recent `count` mono PCM samples and sample rate for downstream FFT analyzers (`AudioBandsNode`).
    public func recentMonoSamples(count: Int = 1024) -> (samples: [Float], sampleRate: Double)? {
        guard let samples = analyzer.recentMonoSamples(count: count) else { return nil }
        return (samples, max(sampleRate, 8000))
    }

    public func setOfflineMode(_ active: Bool) {
        if active == offlineMode { return }
        offlineMode = active
        if active {
            wasPlayingBeforeOffline = !userPaused && !hasEnded && player.isPlaying
            analyzer.setLiveTapEnabled(false)
            player.pause()
        } else {
            analyzer.setLiveTapEnabled(true)
            if wasPlayingBeforeOffline && !userPaused && !hasEnded {
                player.play()
            }
            wasPlayingBeforeOffline = false
        }
    }

    /// Deterministically analyse the stereo PCM window centered around `t` seconds from the start
    /// of `playable`, updating bands, RMS, `waveTexture`, and `fftTexture` for offline rendering.
    public func sampleForOfflineFrame(atSeconds t: Double) {
        let length = Int(playable.frameLength)
        let rate = max(0.01, Double(timePitch.rate))
        let playableDur = Double(length) / max(1, sampleRate)
        if length <= 0 || playableDur <= 0 {
            analyzer.analyze(channels: [[Float](repeating: 0, count: SpectrumAnalyzer.fftSize),
                                        [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)],
                             sampleRate: Float(max(1, sampleRate)))
        } else {
            let scaled = max(0, t) * rate
            if scaled >= playableDur && !looping {
                analyzer.analyze(channels: [[Float](repeating: 0, count: SpectrumAnalyzer.fftSize),
                                            [Float](repeating: 0, count: SpectrumAnalyzer.fftSize)],
                                 sampleRate: Float(sampleRate))
            } else {
                let wrapped = looping ? scaled.truncatingRemainder(dividingBy: playableDur) : scaled
                let centerFrame = Int((wrapped * sampleRate).rounded())
                analyzer.analyzeBuffer(playable, centeredAt: centerFrame)
            }
        }
        let snap = analyzer.snapshot()
        let region = MTLRegionMake2D(0, 0, SpectrumAnalyzer.textureWidth, 2)
        waveTexture.replace(region: region, mipmapLevel: 0, withBytes: snap.wave, bytesPerRow: SpectrumAnalyzer.textureWidth * 4)
        fftTexture.replace(region: region, mipmapLevel: 0, withBytes: snap.fft, bytesPerRow: SpectrumAnalyzer.textureWidth * 4)
    }

    public var isMuted: Bool {
        get { engine.mainMixerNode.outputVolume == 0 }
        set { engine.mainMixerNode.outputVolume = newValue ? 0 : 1 }
    }

    public var paramSpecs: [ParamSpec] {
        let length = max(duration, 0.001)
        return [
            ParamSpec("paused", .bool, "stop playing", group: "Playback"),
            ParamSpec("muted", .bool, "no sound (the spectrum keeps moving)", group: "Sound"),
            ParamSpec("volume", .number(0...1), "sound level", group: "Sound"),
            ParamSpec("loop", .bool, "start again at the end", group: "Playback"),
            ParamSpec("speed", .number(0.5...2), "tempo; the pitch stays the same", group: "Playback"),
            ParamSpec("pitch", .number(-12...12), "in semitones; the tempo stays the same", group: "Sound"),
            ParamSpec("start", .number(0...length), "play from this second", group: "Playback", live: false),
            ParamSpec("end", .number(0...length), "play up to this second", group: "Playback", live: false),
            ParamSpec("position", .number(0...length), "jump to this second", group: "Playback", live: false),
            ParamSpec("pan", .number(-1...1), "-1 left, 0 centre, 1 right", group: "Sound"),
            ParamSpec("bass", .number(-12...12), "low frequencies, in dB", group: "Sound"),
            ParamSpec("mid", .number(-12...12), "middle frequencies, in dB", group: "Sound"),
            ParamSpec("treble", .number(-12...12), "high frequencies, in dB", group: "Sound"),
            ParamSpec("fade_in", .number(0...length), "seconds of fade at the start", group: "Playback", live: false),
            ParamSpec("fade_out", .number(0...length), "seconds of fade at the end", group: "Playback", live: false),
            ParamSpec("reverse", .bool, "play backwards", group: "Playback"),
        ]
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("paused", .bool(let on)):
            userPaused = on
            if on { player.pause() } else if hasEnded { replay(from: 0) } else { player.play() }
        case ("muted", .bool(let on)): isMuted = on
        case ("volume", .float(let v)): player.volume = Float(v)
        case ("loop", .bool(let on)): looping = on; replay(from: currentFrame)
        case ("speed", .float(let v)): timePitch.rate = Float(v)
        case ("pitch", .float(let v)): timePitch.pitch = Float(v * 100)  // cents
        case ("pan", .float(let v)): player.pan = Float(v)
        case ("bass", .float(let v)): eq.bands[0].gain = Float(v)
        case ("mid", .float(let v)): eq.bands[1].gain = Float(v)
        case ("treble", .float(let v)): eq.bands[2].gain = Float(v)
        case ("start", .float(let v)):
            start = v.clampedFinite(to: 0...max(0, duration))
            rebuild(keepingPosition: false)
        case ("end", .float(let v)):
            end = v.clampedFinite(to: 0...max(0, duration))
            rebuild(keepingPosition: false)
        case ("fade_in", .float(let v)):
            fadeIn = v.clampedFinite(to: 0...max(0, duration))
            rebuild(keepingPosition: true)
        case ("fade_out", .float(let v)):
            fadeOut = v.clampedFinite(to: 0...max(0, duration))
            rebuild(keepingPosition: true)
        case ("reverse", .bool(let on)):
            let here = position
            reverse = on
            rebuild(keepingPosition: false)
            jump(to: here)
        case ("position", .float(let v)):
            guard v.isFinite else { return }
            jump(to: v)
        default: break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "paused": return .bool(userPaused || hasEnded || !player.isPlaying)
        case "muted": return .bool(isMuted)
        case "volume": return .float(Double(player.volume))
        case "loop": return .bool(looping)
        case "speed": return .float(Double(timePitch.rate))
        case "pitch": return .float(Double(timePitch.pitch) / 100)
        case "pan": return .float(Double(player.pan))
        case "bass": return .float(Double(eq.bands[0].gain))
        case "mid": return .float(Double(eq.bands[1].gain))
        case "treble": return .float(Double(eq.bands[2].gain))
        case "start": return .float(start)
        case "end": return .float(end ?? duration)
        case "fade_in": return .float(fadeIn)
        case "fade_out": return .float(fadeOut)
        case "reverse": return .bool(reverse)
        case "position": return .float(position)
        default: return nil
        }
    }

    // MARK: Timing

    private var hasEnded: Bool {
        let current = generation
        return ended.withLock { $0.generation == current && $0.ended }
    }

    /// Frame within `playable` being heard now.
    private var currentFrame: Int {
        guard playable.frameLength > 0 else { return 0 }
        var played = 0
        if let nodeTime = player.lastRenderTime, let time = player.playerTime(forNodeTime: nodeTime) {
            played = max(0, Int(time.sampleTime))
        }
        let length = Int(playable.frameLength)
        let frame = playOffset + played
        return hasEnded ? length : looping ? frame % length : min(frame, length)
    }

    /// Seconds into the file being heard now.
    private var position: Double {
        let t = Double(currentFrame) / sampleRate
        let (from, to) = trimRange
        return reverse ? to - t : from + t
    }

    private var trimRange: (Double, Double) {
        let to = max(0, min(end ?? duration, duration))
        let from = max(0, min(start, to))
        return (from, to)
    }

    private func jump(to seconds: Double) {
        guard seconds.isFinite else { return }
        let (from, to) = trimRange
        let s = seconds.clampedFinite(to: from...max(from, to))
        replay(from: Int(clampingRounded: (reverse ? to - s : s - from) * sampleRate, to: 0...Int(source.frameLength)))
    }

    /// Build `playable` from the file again: the trimmed range, reversed if asked, with fades.
    private func rebuild(keepingPosition: Bool) {
        if isDecoding { return }
        let resume = keepingPosition ? currentFrame : 0
        let (from, to) = trimRange
        let maxFrames = Int(source.frameLength)
        let first = Int(clampingRounded: from * sampleRate, to: 0...max(0, maxFrames - 1))
        let count = Int(clampingRounded: (to - from) * sampleRate, to: 1...max(1, maxFrames - first))
        guard let piece = AVAudioPCMBuffer(pcmFormat: source.format, frameCapacity: AVAudioFrameCount(count)),
              let input = source.floatChannelData, let output = piece.floatChannelData else { return }
        piece.frameLength = AVAudioFrameCount(min(count, maxFrames - first))
        let n = Int(piece.frameLength)
        let fadeInFrames = Int(clampingRounded: fadeIn * sampleRate, to: 0...n)
        let fadeOutFrames = Int(clampingRounded: fadeOut * sampleRate, to: 0...n)
        for channel in 0..<Int(source.format.channelCount) {
            let src = input[channel] + first, dst = output[channel]
            dst.update(from: src, count: n)
            if reverse { vDSP_vrvrs(dst, 1, vDSP_Length(n)) }
            for i in 0..<min(fadeInFrames, n) {
                dst[i] *= Float(i) / Float(fadeInFrames)
            }
            for i in max(0, n - fadeOutFrames)..<n {
                dst[i] *= Float(n - 1 - i) / Float(max(1, fadeOutFrames))
            }
        }
        playable = piece
        replay(from: resume)
    }

    /// Start `playable` again from a frame, looping or once, keeping a pause in place.
    private func replay(from frame: Int) {
        generation += 1
        let gen = generation
        player.stop()
        let length = Int(playable.frameLength)
        let offset = min(max(frame, 0), max(length - 1, 0))
        playOffset = offset
        var first = playable
        if offset > 0, let rest = AVAudioPCMBuffer(pcmFormat: playable.format, frameCapacity: AVAudioFrameCount(length - offset)),
           let input = playable.floatChannelData, let output = rest.floatChannelData {
            rest.frameLength = AVAudioFrameCount(length - offset)
            for channel in 0..<Int(playable.format.channelCount) {
                (output[channel]).update(from: input[channel] + offset, count: length - offset)
            }
            first = rest
        }
        if looping {
            if offset > 0 { player.scheduleBuffer(first, at: nil) }
            player.scheduleBuffer(playable, at: nil, options: .loops)
        } else {
            let endedFlag = ended
            player.scheduleBuffer(first, at: nil, completionCallbackType: .dataPlayedBack) { @Sendable _ in
                endedFlag.withLock { $0 = (gen, true) }
            }
        }
        if !userPaused { player.play() }
    }

    /// The 64 spectrum bands, each 0...1, low to high.
    public var bands: [Float] { analyzer.snapshot().bands }

    /// Named levels, each 0...1: the overall level and four frequency ranges.
    public var signals: [String: Float] {
        let (bands, rms, _, _) = analyzer.snapshot()
        // Band b starts at 20 * 1000^(b/64) Hz, so 60 Hz, 250 Hz and 4 kHz fall at bands 10, 23 and 49.
        func peak(_ range: Range<Int>) -> Float { bands[range].max() ?? 0 }
        return ["rms": min(1, rms), "sub": peak(0..<10), "bass": peak(10..<23), "mid": peak(23..<49), "high": peak(49..<64)]
    }

    public convenience init(
        id: NodeID,
        url: URL,
        context: RenderContext,
        muted: Bool = false,
        onDecodeError: (@MainActor @Sendable (String) -> Void)? = nil
    ) throws {
        try self.init(
            id: id,
            url: url,
            backgroundDecodeURL: url,
            context: context,
            muted: muted,
            onDecodeError: onDecodeError
        )
    }

    internal init(
        id: NodeID,
        url: URL,
        backgroundDecodeURL: URL,
        context: RenderContext,
        muted: Bool = false,
        onDecodeError: (@MainActor @Sendable (String) -> Void)? = nil
    ) throws {
        self.id = id
        self.sourceURL = url
        pipeline = try context.pipeline(vertex: "quadVS", fragment: "barsFS", blend: false)
        outputTexture = try context.makeTarget(width: 768, height: 256)
        waveTexture = try context.makeTarget(width: SpectrumAnalyzer.textureWidth, height: 2)
        fftTexture = try context.makeTarget(width: SpectrumAnalyzer.textureWidth, height: 2)
        let initial = analyzer.snapshot()
        let region = MTLRegionMake2D(0, 0, SpectrumAnalyzer.textureWidth, 2)
        waveTexture.replace(region: region, mipmapLevel: 0, withBytes: initial.wave, bytesPerRow: SpectrumAnalyzer.textureWidth * 4)
        fftTexture.replace(region: region, mipmapLevel: 0, withBytes: initial.fft, bytesPerRow: SpectrumAnalyzer.textureWidth * 4)

        let file = try AVAudioFile(forReading: url)
        let totalFrames = file.length
        let sr = max(file.processingFormat.sampleRate, 1.0)
        let fileDuration = Double(totalFrames) / sr
        try Self.validateDecodeLimits(url: url, totalFrames: totalFrames, durationSeconds: fileDuration)
        guard let stereoFormat = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2) else {
            throw RenderError(description: "cannot create stereo format for \(url.lastPathComponent)")
        }

        if fileDuration <= Self.asyncDecodeThresholdSeconds {
            let stereo = try Self.decodeStereoBuffer(file: file, url: url, stereoFormat: stereoFormat)
            source = stereo
            playable = stereo
            knownDuration = Double(stereo.frameLength) / stereoFormat.sampleRate
            isDecoding = false
        } else {
            guard let placeholder = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: 1) else {
                throw RenderError(description: "cannot allocate placeholder audio buffer for \(url.lastPathComponent)")
            }
            placeholder.frameLength = 1
            if let ch = placeholder.floatChannelData {
                ch[0][0] = 0
                ch[1][0] = 0
            }
            source = placeholder
            playable = placeholder
            knownDuration = fileDuration
            isDecoding = true
        }

        // Neutral until changed: flat EQ.
        let shapes: [(AVAudioUnitEQFilterType, Float)] = [(.lowShelf, 120), (.parametric, 1000), (.highShelf, 6000)]
        for (band, (type, frequency)) in zip(eq.bands, shapes) {
            band.filterType = type; band.frequency = frequency; band.bandwidth = 1; band.gain = 0; band.bypass = false
        }

        let format = stereoFormat
        [player, timePitch, eq].forEach(engine.attach)
        engine.connect(player, to: timePitch, format: format)
        engine.connect(timePitch, to: eq, format: format)
        engine.connect(eq, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = muted ? 0 : 1
        // After EQ and before mute, so the spectrum still drives shaders cleanly when muted.
        eq.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(into: analyzer))
        try engine.start()
        if !isDecoding {
            replay(from: 0)
        } else {
            let decodeURL = backgroundDecodeURL
            decodeTask = Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    let decoded = try Self.decodeStereoBuffer(url: decodeURL)
                    if Task.isCancelled { return }
                    let box = SendableAudioBuffer(buffer: decoded)
                    await MainActor.run { [weak self] in
                        guard let self, !Task.isCancelled else { return }
                        self.source = box.buffer
                        self.isDecoding = false
                        self.decodeError = nil
                        self.knownDuration = Double(box.buffer.frameLength) / box.buffer.format.sampleRate
                        let hasEdits = self.start > 0 || self.end != nil || self.reverse || self.fadeIn > 0 || self.fadeOut > 0
                        if hasEdits {
                            self.rebuild(keepingPosition: false)
                        } else {
                            self.playable = box.buffer
                            if !self.offlineMode {
                                self.replay(from: 0)
                            }
                        }
                    }
                } catch is CancellationError {
                    await MainActor.run { [weak self] in
                        self?.isDecoding = false
                    }
                } catch {
                    let message = "audio decode failed for '\(decodeURL.lastPathComponent)': \(error.localizedDescription)"
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.isDecoding = false
                        self.decodeError = message
                        onDecodeError?(message)
                    }
                }
            }
        }
    }

    public nonisolated static func validateDecodeLimits(
        url: URL,
        totalFrames: AVAudioFramePosition,
        durationSeconds: Double,
        maxDurationSeconds: Double = maxDecodeDurationSeconds,
        maxFrames: AVAudioFramePosition = maxDecodeFrames
    ) throws {
        if totalFrames > maxFrames || durationSeconds > maxDurationSeconds {
            let dur = Int(durationSeconds.rounded())
            let limit = Int(maxDurationSeconds.rounded())
            throw RenderError(description: "audio file '\(url.lastPathComponent)' is too long to decode in memory (\(dur)s; maximum supported is \(limit)s)")
        }
    }

    /// Decodes an audio file directly into a single stereo `AVAudioPCMBuffer` using a small
    /// reusable scratch chunk (avoiding a 2x full-file memory allocation).
    public nonisolated static func decodeStereoBuffer(
        url: URL,
        maxDurationSeconds: Double = maxDecodeDurationSeconds,
        maxFrames: AVAudioFramePosition = maxDecodeFrames
    ) throws -> AVAudioPCMBuffer {
        let file = try AVAudioFile(forReading: url)
        let sr = max(file.processingFormat.sampleRate, 1.0)
        let dur = Double(file.length) / sr
        try validateDecodeLimits(
            url: url,
            totalFrames: file.length,
            durationSeconds: dur,
            maxDurationSeconds: maxDurationSeconds,
            maxFrames: maxFrames
        )
        guard let stereoFormat = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 2) else {
            throw RenderError(description: "cannot create stereo format for \(url.lastPathComponent)")
        }
        return try decodeStereoBuffer(file: file, url: url, stereoFormat: stereoFormat)
    }

    private nonisolated static func decodeStereoBuffer(
        file: AVAudioFile,
        url: URL,
        stereoFormat: AVAudioFormat
    ) throws -> AVAudioPCMBuffer {
        let totalFrames = max(0, Int(file.length))
        let capacity = AVAudioFrameCount(max(1, totalFrames))
        guard let stereo = AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: capacity),
              let output = stereo.floatChannelData else {
            throw RenderError(description: "audio file too large to load: \(url.lastPathComponent)")
        }
        if totalFrames == 0 {
            stereo.frameLength = 0
            return stereo
        }
        let chunkCap = AVAudioFrameCount(min(Int(decodeChunkFrames), totalFrames))
        guard let chunk = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkCap),
              let input = chunk.floatChannelData else {
            throw RenderError(description: "cannot allocate decode chunk for \(url.lastPathComponent)")
        }
        let srcChannels = max(1, Int(file.processingFormat.channelCount))
        var written = 0
        while written < totalFrames {
            if Task.isCancelled { throw CancellationError() }
            let toRead = AVAudioFrameCount(min(Int(chunkCap), totalFrames - written))
            chunk.frameLength = 0
            try file.read(into: chunk, frameCount: toRead)
            let got = Int(chunk.frameLength)
            if got <= 0 { break }
            // The effect units need stereo: a mono file plays on both sides; beyond two
            // channels, the first two are used.
            for ch in 0..<2 {
                let srcCh = min(ch, srcChannels - 1)
                (output[ch] + written).update(from: input[srcCh], count: got)
            }
            written += got
        }
        if totalFrames > 0 && written == 0 {
            throw RenderError(description: "audio file '\(url.lastPathComponent)' could not be decoded (0 readable frames)")
        }
        stereo.frameLength = AVAudioFrameCount(written)
        return stereo
    }

    /// The tap runs on an audio thread. Built in a nonisolated function so the closure is
    /// not tied to the main actor: one written inline in `init` would be, and Swift then
    /// stops the process the first time the audio thread calls it.
    public func setLTCTap(_ tap: (@Sendable (UnsafeBufferPointer<Float>, Double) -> Void)?) {
        analyzer.setLTCTap(tap)
    }

    private nonisolated static func tap(into analyzer: SpectrumAnalyzer) -> AVAudioNodeTapBlock {
        { buffer, _ in analyzer.process(buffer) }
    }

    isolated deinit {
        decodeTask?.cancel()
        // AVAudioEngine and its nodes are safe to stop on the main actor.
        eq.removeTap(onBus: 0)
        engine.stop()
    }

    /// The spectrum moves for as long as audio plays (or during offline deterministic stepping).
    public var needsRender: Bool { player.isPlaying || offlineMode || isDecoding }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard let target = outputTexture else { return }
        let snap = analyzer.snapshot()
        let region = MTLRegionMake2D(0, 0, SpectrumAnalyzer.textureWidth, 2)
        waveTexture.replace(region: region, mipmapLevel: 0, withBytes: snap.wave, bytesPerRow: SpectrumAnalyzer.textureWidth * 4)
        fftTexture.replace(region: region, mipmapLevel: 0, withBytes: snap.fft, bytesPerRow: SpectrumAnalyzer.textureWidth * 4)

        for i in 0..<min(peaks.count, snap.bands.count) {
            peaks[i] = max(snap.bands[i], peaks[i] - 0.008)
        }
        // Fragment uniforms: 64 levels, 64 peak-hold caps, low/mid/high/bg RGBA colors.
        var uniforms = snap.bands + peaks
            + [lowColor.x, lowColor.y, lowColor.z, lowColor.w]
            + [midColor.x, midColor.y, midColor.z, midColor.w]
            + [highColor.x, highColor.y, highColor.z, highColor.w]
            + [bgColor.x, bgColor.y, bgColor.z, bgColor.w]
        var quad = QuadUniforms.plain  // whole target, unchanged

        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
        encoder.setRenderPipelineState(pipeline)
        encoder.setVertexBytes(&quad, length: MemoryLayout.stride(ofValue: quad), index: 0)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Float>.stride * uniforms.count, index: 0)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()
    }
}
