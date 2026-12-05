import Foundation
import KramaCore
import Metal
import MetalKit
import QuartzCore

/// A live `.metal` shader file drawn to a texture every frame (KRAMA_SPEC.md section 7.1).
///
/// The file defines one function, Krama adds everything else:
///
///     float4 krama(float2 uv, KramaInfo k) {
///         return float4(uv, 0.5 + 0.5 * sin(k.time), 1);
///     }
///
/// `uv` runs 0...1 with (0, 0) at the bottom left. `KramaInfo` has `resolution` (pixels),
/// `time` and `timeDelta` (seconds), and `frame`. A file that starts with a settings header
/// (`NodeHeader`, spec section 5.5) gets its own settings as a third argument,
/// `KramaSettings s`, generated from the header.
///
/// Hot reload rule: the file is checked four times a second; a changed file is compiled off
/// the main thread. Success swaps the pipeline between frames; failure keeps the last good
/// one drawing and puts the first error in `errorText`.
@MainActor
public final class ShaderNode: CanvasNode, TextureInputNode {
    public let id: NodeID
    public let url: URL
    public private(set) var outputTexture: MTLTexture?
    /// The first compiler error with its line in the user's file, or nil when it compiled.
    public private(set) var errorText: String?
    /// Goes up whenever `errorText` changes, so the canvas can redraw its error label.
    public private(set) var errorRevision = 0
    /// The source now running (the last that compiled), and a count that goes up with each
    /// clean compile, for history snapshots.
    public private(set) var goodSource = ""
    public private(set) var goodRevision = 0
    public var needsRender: Bool { pipeline != nil && ((!paused && engineClockPlaying) || dirty) }

    private let context: RenderContext
    private var pipeline: MTLRenderPipelineState?
    private var paused = false, dirty = true
    private var speed = 1.0, time = 0.0, frame: Int32 = 0
    private var lastTick: CFTimeInterval?
    private var engineClockDelta: Double?
    private var engineClockPlaying = true
    private var engineResetRevision: UInt64 = 0
    private var pixels = (width: 640, height: 360)
    private var watcher: Timer?
    private var seen: [String] = []
    private var includedURLs: [URL] = []
    private var generation = 0
    /// The node's own settings (from its header) and their values.
    private var own: [ParamSpec] = []
    private var values: [String: ParamValue] = [:]
    private var defaults: [String: ParamValue] = [:]
    /// The starting value of a setting: from the file's header, or the kind's own.
    public func defaultValue(_ name: String) -> ParamValue? {
        ["paused": .bool(false), "speed": .float(1)][name] ?? defaults[name]
    }
    /// Interactive pointer state in pane bottom-left pixel coordinates:
    /// `xy` current click/drag position, `zw` click-start position (negative on release).
    public var mouse = SIMD4<Float>(0, 0, 0, 0) {
        didSet { if mouse != oldValue { dirty = true } }
    }
    /// ISF image inputs, in file order: Texture ports another node's picture is wired into.
    public private(set) var imageInputs: [String] = []
    /// ISF live waveform inputs (`"TYPE": "audio"`).
    public private(set) var audioInputs: [String] = []
    /// ISF live FFT spectrum inputs (`"TYPE": "audioFFT"`).
    public private(set) var audioFFTInputs: [String] = []
    /// Named intermediate pass targets (`PASSES` with a `TARGET`) in execution order.
    public var passTargets: [String] {
        var seen: Set<String> = []
        return passes.compactMap(\.target).filter { seen.insert($0).inserted }
    }
    /// The current front texture of a named intermediate pass target.
    public func passTexture(_ target: String) -> MTLTexture? { buffers[target]?.front }
    /// Optional intermediate pass target name to display as `outputTexture` (`nil` = final pass).
    public var selectedPass: String? { didSet { if selectedPass != oldValue { dirty = true } } }
    private var inputs: [String: MTLTexture] = [:]
    private var audioWave: MTLTexture?
    private var audioFFT: MTLTexture?
    /// IMPORTED pictures, loaded with the program that names them.
    private var imported: [String: MTLTexture] = [:]
    private var passes: [ISFHeader.Pass] = []
    /// True when an ISF `.vs` file draws the corners (it reads the same uniform block).
    private var hasVertexShader = false
    /// Each pass buffer as two textures: `front` holds the last result and is what shaders
    /// read; a pass draws into `back`, then the two swap (Metal cannot read and write one
    /// texture in one pass, and a persistent buffer reads its own last frame).
    private var buffers: [String: (front: MTLTexture, back: MTLTexture)] = [:]
    /// The texture the last pass draws into when it has no target.
    private var frameTexture: MTLTexture?
    /// Pass buffers are 16-bit float: in 8 bits, feedback that fades by a few percent a
    /// frame rounds back to the same value and never reaches black.
    nonisolated static let bufferFormat = MTLPixelFormat.rgba16Float
    /// The same program, drawing into float pass buffers; nil when it has no buffers.
    private var bufferPipeline: MTLRenderPipelineState?
    /// Where each image input is bound in the compiled program: texture and sampler index.
    private var slots: [String: (texture: Int, sampler: Int?)] = [:]
    private lazy var sampler: MTLSamplerState? = {
        let d = MTLSamplerDescriptor()
        d.minFilter = .linear; d.magFilter = .linear
        d.sAddressMode = .clampToEdge; d.tAddressMode = .clampToEdge
        return context.device.makeSamplerState(descriptor: d)
    }()
    /// Drawn for an image input nothing is wired to: one transparent black pixel.
    private lazy var empty: MTLTexture? = {
        guard let t = try? context.makeTarget(width: 1, height: 1) else { return nil }
        t.replace(region: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0, withBytes: [UInt8](repeating: 0, count: 4), bytesPerRow: 4)
        return t
    }()
    /// Neutral 256×2 waveform (0.5 centered) when no Audio pane is active.
    private lazy var silentWave: MTLTexture? = {
        guard let t = try? context.makeTarget(width: SpectrumAnalyzer.textureWidth, height: 2) else { return nil }
        var bytes = [UInt8](repeating: 128, count: SpectrumAnalyzer.textureWidth * 2 * 4)
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        t.replace(region: MTLRegionMake2D(0, 0, SpectrumAnalyzer.textureWidth, 2), mipmapLevel: 0,
                  withBytes: bytes, bytesPerRow: SpectrumAnalyzer.textureWidth * 4)
        return t
    }()
    /// Silent 256×2 FFT spectrum (0) when no Audio pane is active.
    private lazy var silentFFT: MTLTexture? = {
        guard let t = try? context.makeTarget(width: SpectrumAnalyzer.textureWidth, height: 2) else { return nil }
        var bytes = [UInt8](repeating: 0, count: SpectrumAnalyzer.textureWidth * 2 * 4)
        for i in stride(from: 3, to: bytes.count, by: 4) { bytes[i] = 255 }
        t.replace(region: MTLRegionMake2D(0, 0, SpectrumAnalyzer.textureWidth, 2), mipmapLevel: 0,
                  withBytes: bytes, bytesPerRow: SpectrumAnalyzer.textureWidth * 4)
        return t
    }()

    nonisolated static let kindSpecs = [
        ParamSpec("paused", .bool, "stop time and hold the current frame", group: "Playback"),
        ParamSpec("speed", .number(0...4), "how fast time runs, 1 is normal", group: "Playback"),
    ]
    /// Names a header may not use: the common and kind layers have them.
    nonisolated static let reserved = Set((ParamSpec.drawing + ParamSpec.framing + kindSpecs).map(\.name))

    /// `.metal` files define `krama(uv, k[, s])`; `.glsl` files are Shadertoy style, defining
    /// `mainImage(out vec4 fragColor, in vec2 fragCoord)` with `iResolution`, `iTime`,
    /// `iTimeDelta`, `iFrame` and `iMouse` (always 0 for now), plus the header's settings by name.
    /// `.fs` files are ISF 2.0: a JSON header whose INPUTS become the node's own settings,
    /// with the ISF built-ins (RENDERSIZE, TIME, TIMEDELTA, DATE, FRAMEINDEX, PASSINDEX,
    /// isf_FragNormCoord, gl_FragColor).
    public static let supportedExtensions: Set<String> = ["metal", "glsl", "fs"]
    public enum Language: Sendable { case metal, glsl, isf }
    public let language: Language
    /// True for a Shadertoy-style `.glsl` file, translated to Metal by `ShaderCross`.
    public var glsl: Bool { language == .glsl }
    /// For ISF `long` inputs: the integer each option stands for.
    private var choiceValues: [String: [Int]] = [:]

    nonisolated static let preamble = """
        #include <metal_stdlib>
        using namespace metal;
        struct KramaInfo { float2 resolution; float time; float timeDelta; int frame; float4 mouse; };

        """
    /// One triangle covering the target; `uv` 0...1 from the bottom left.
    nonisolated static let vertexMSL = """

        struct KramaV { float4 position [[position]]; float2 uv; };
        vertex KramaV kramaVS(uint vid [[vertex_id]]) {
            float2 p = float2((vid << 1) & 2, vid & 2);
            KramaV out; out.position = float4(p * 2 - 1, 0, 1); out.uv = p; return out;
        }
        """
    nonisolated static let wrapper = vertexMSL + """
        fragment float4 kramaFS(KramaV in [[stage_in]], constant KramaInfo& k [[buffer(0)]]) { return krama(in.uv, k); }
        """
    nonisolated static let wrapperWithSettings = wrapper.replacingOccurrences(
        of: "constant KramaInfo& k [[buffer(0)]]) { return krama(in.uv, k); }",
        with: "constant KramaInfo& k [[buffer(0)]], constant KramaSettings& s [[buffer(1)]]) { return krama(in.uv, k, s); }")

    /// Throws if the file cannot be read or its first version does not compile: a shader
    /// that never compiled has no last good frame to keep. The first compile blocks; reloads
    /// do not.
    public init(id: NodeID, url: URL, context: RenderContext) throws {
        self.id = id; self.url = url; self.context = context
        switch url.pathExtension.lowercased() {
        case "glsl": language = .glsl
        case "fs": language = .isf
        default: language = .metal
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        let program = Program(text, language: language, fileURL: url, vertex: vertexText(), vertexURL: vertexURL)
        do {
            let library = try context.device.makeLibrary(source: try program.metalSource(), options: nil)
            let vertexLibrary = try program.vertexMetalSource().map { try context.device.makeLibrary(source: $0, options: nil) }
            var reflection: MTLRenderPipelineReflection?
            pipeline = try context.device.makeRenderPipelineState(descriptor: Self.descriptor(library, vertexLibrary, fragment: program.fragmentName),
                                                                  options: .bindingInfo, reflection: &reflection)
            bufferPipeline = program.passes.contains { $0.target != nil }
                ? try context.device.makeRenderPipelineState(descriptor: Self.descriptor(library, vertexLibrary, fragment: program.fragmentName,
                                                                                         format: Self.bufferFormat))
                : nil
            slots = Self.slots(reflection, program.textureNames)
            imported = try loadImports(program)
        } catch {
            throw RenderError(description: "\(url.lastPathComponent): \(program.headerError ?? program.includeError ?? program.firstError(in: "\(error)"))")
        }
        includedURLs = program.includedFiles
        seen = stamps()
        adopt(program)
        setError(program.headerError)
        goodSource = text; goodRevision = 1
        watcher = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkFile() }
        }
    }

    // Timers retain their block; invalidate so a removed node stops polling.
    public func stop() { watcher?.invalidate(); watcher = nil }

    /// Compile text not saved yet (the code editor while typing); the file is not touched,
    /// and text that does not compile keeps the last good picture.
    public func compileUnsaved(_ source: String) { Task { try? await compile(source, vertex: vertexText()) } }

    /// Compile the file again, e.g. after the editor's unsaved text was dropped.
    public func reloadFile() { seen = []; checkFile() }

    private static func stamp(_ url: URL) -> (Date, Int)? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        return (a[.modificationDate] as? Date ?? .distantPast, a[.size] as? Int ?? 0)
    }

    /// An ISF shader's companion vertex shader: `name.vs` beside `name.fs`.
    private var vertexURL: URL? { language == .isf ? url.deletingPathExtension().appendingPathExtension("vs") : nil }
    private func vertexText() -> String? { vertexURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) } }
    /// Change stamps of the file, its `.vs`, and any `#include`d files, so editing any of them reloads.
    private func stamps() -> [String] {
        let watched = [url, vertexURL].compactMap { $0 } + includedURLs
        return watched.map { Self.stamp($0).map { "\($0.0.timeIntervalSince1970)/\($0.1)" } ?? "-" }
    }

    private func checkFile() {
        let now = stamps()
        guard now != seen else { return }
        seen = now
        guard let source = try? String(contentsOf: url, encoding: .utf8) else { return }  // mid-save; next tick retries
        Task { try? await compile(source, vertex: vertexText()) }
    }

    /// Compile `source` (the user's file) off the main thread and swap it in if it is
    /// still the newest version when it finishes.
    func compile(_ source: String, vertex: String? = nil) async throws {
        generation += 1
        let mine = generation, device = context.device
        let program = Program(source, language: language, fileURL: url, vertex: vertex, vertexURL: vertexURL)
        do {
            let (state, reflection, bufferState) = try await Self.build(program, device: device)
            guard mine == generation else { return }
            let pictures = try loadImports(program)  // a missing picture keeps the last good program
            pipeline = state; bufferPipeline = bufferState; dirty = true
            imported = pictures
            slots = Self.slots(reflection, program.textureNames)
            includedURLs = program.includedFiles
            seen = stamps()
            adopt(program)  // new settings arrive together with the code that uses them
            setError(program.headerError)
            goodSource = source; goodRevision += 1
        } catch {
            guard mine == generation else { return }
            if !program.includedFiles.isEmpty {
                includedURLs = program.includedFiles
                seen = stamps()
            }
            setError(program.headerError ?? program.includeError ?? program.firstError(in: "\(error)"))
        }
    }

    /// Resolves an ISF `IMPORTED` image path relative to the shader's folder and refuses any
    /// absolute path, `..` traversal, or symlink pointing outside that folder.
    public nonisolated static func resolveImportedURL(path: String, shaderURL: URL) throws -> URL {
        let rootURL = shaderURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL
        let rootPath = rootURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        let candidate = URL(fileURLWithPath: path, relativeTo: rootURL).resolvingSymlinksInPath().standardizedFileURL
        guard candidate.path.hasPrefix(prefix) else {
            throw RenderError(description: "path '\(path)' escapes the shader's folder")
        }
        return candidate
    }

    /// The program's IMPORTED pictures; paths are relative to the shader's folder.
    /// shortcut: loaded on the main thread at each (re)load; fine for a few pictures, move off
    /// the main thread if large ones stall drawing.
    private func loadImports(_ program: Program) throws -> [String: MTLTexture] {
        let loader = MTKTextureLoader(device: context.device)
        var textures: [String: MTLTexture] = [:]
        for item in program.imports {
            let file: URL
            do {
                file = try Self.resolveImportedURL(path: item.path, shaderURL: url)
            } catch {
                throw RenderError(description: "IMPORTED \(item.name): \(error)")
            }
            do { textures[item.name] = try loader.newTexture(URL: file, options: [.SRGB: false]) } catch {
                throw RenderError(description: "IMPORTED \(item.name): cannot read \(item.path)")
            }
        }
        return textures
    }

    /// Take a compiled program's settings: values whose name and range survive are kept,
    /// new settings start at their default.
    private func adopt(_ program: Program) {
        own = program.header?.settings ?? []
        defaults = program.header?.defaults ?? [:]
        values = Dictionary(uniqueKeysWithValues: own.map { spec in
            (spec.name, values[spec.name].flatMap { spec.fits($0) ? $0 : nil } ?? defaults[spec.name]!)
        })
        layout = program.layout
        choiceValues = program.choiceValues
        imageInputs = program.images
        audioInputs = program.audioInputs
        audioFFTInputs = program.audioFFTInputs
        hasVertexShader = program.vertexSource != nil
        if program.passes != passes { buffers = [:] }  // start feedback afresh when the passes change
        passes = program.passes
    }

    /// Texture and sampler indices of the image inputs, by name. SPIRV-Cross names the
    /// sampler of a GLSL `sampler2D x` as `xSmplr`.
    nonisolated static func slots(_ reflection: MTLRenderPipelineReflection?, _ images: [String]) -> [String: (texture: Int, sampler: Int?)] {
        let bindings = reflection?.fragmentBindings ?? []
        var result: [String: (texture: Int, sampler: Int?)] = [:]
        for name in images {
            guard let t = bindings.first(where: { $0.type == .texture && $0.name == name }) else { continue }  // unused: compiled out
            result[name] = (t.index, bindings.first(where: { $0.type == .sampler && $0.name == name + "Smplr" })?.index)
        }
        return result
    }

    /// The pictures wired into the image inputs, by input name, before each `render`.
    /// An input left out draws as transparent black.
    public func setInputs(_ textures: [String: MTLTexture]) {
        guard textures.count != inputs.count || textures.contains(where: { inputs[$0.key] !== $0.value }) else { return }
        inputs = textures; dirty = true
    }

    /// Live waveform and FFT textures from an active Audio pane, fed into ISF `"audio"` and
    /// `"audioFFT"` inputs every frame.
    public func setAudio(wave: MTLTexture?, fft: MTLTexture?) {
        guard audioWave !== wave || audioFFT !== fft else { return }
        audioWave = wave
        audioFFT = fft
        dirty = true
    }

    /// Validate and compile a shader file without opening a pane (`krm check`).
    public static func check(url: URL, context: RenderContext) throws -> (kind: String, inputs: [String], settings: [ParamSpec]) {
        let ext = url.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            throw RenderError(description: "\(url.lastPathComponent): expected a .metal, .glsl or .fs shader")
        }
        let lang: Language = ext == "glsl" ? .glsl : ext == "fs" ? .isf : .metal
        let text = try String(contentsOf: url, encoding: .utf8)
        let vsURL = lang == .isf ? url.deletingPathExtension().appendingPathExtension("vs") : nil
        let vsText = vsURL.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        let program = Program(text, language: lang, fileURL: url, vertex: vsText, vertexURL: vsURL)
        if let headerError = program.headerError {
            throw RenderError(description: headerError)
        }
        if let includeError = program.includeError {
            throw RenderError(description: includeError)
        }
        do {
            let library = try context.device.makeLibrary(source: try program.metalSource(), options: nil)
            let vertexLibrary = try program.vertexMetalSource().map { try context.device.makeLibrary(source: $0, options: nil) }
            _ = try context.device.makeRenderPipelineState(descriptor: descriptor(library, vertexLibrary, fragment: program.fragmentName))
            if program.passes.contains(where: { $0.target != nil }) {
                _ = try context.device.makeRenderPipelineState(descriptor: descriptor(library, vertexLibrary, fragment: program.fragmentName, format: bufferFormat))
            }
            for item in program.imports {
                let file: URL
                do {
                    file = try Self.resolveImportedURL(path: item.path, shaderURL: url)
                } catch {
                    throw RenderError(description: "IMPORTED \(item.name): \(error)")
                }
                guard FileManager.default.isReadableFile(atPath: file.path) else {
                    throw RenderError(description: "IMPORTED \(item.name): cannot read \(item.path)")
                }
            }
        } catch {
            throw RenderError(description: program.firstError(in: "\(error)"))
        }
        return ("." + ext, program.images + program.audioInputs + program.audioFFTInputs, program.header?.settings ?? [])
    }

    /// Starter shader source for `krm new <file>`.
    public nonisolated static func starterSource(for ext: String, name: String) throws -> String {
        switch ext.lowercased() {
        case "metal":
            return """
                /* krama
                kind = "shader"
                about = "\(name)"

                [settings.scale]
                type = "number"
                range = "1...12"
                default = 4.0
                about = "pattern frequency"

                [settings.glow]
                type = "colour"
                default = "#4DA6FF"
                about = "accent colour"
                */

                float4 krama(float2 uv, KramaInfo k, KramaSettings s) {
                    float2 p = (uv - 0.5) * s.scale;
                    float wave = 0.5 + 0.5 * sin(length(p) * 3.14159 - k.time * 2.0);
                    float3 col = mix(float3(0.05, 0.07, 0.12), s.glow.rgb, wave);
                    return float4(col, 1.0);
                }
                """
        case "glsl", "frag":
            return """
                /* krama
                kind = "shader"
                about = "\(name)"

                [settings.scale]
                type = "number"
                range = "1...12"
                default = 4.0
                about = "pattern frequency"

                [settings.glow]
                type = "colour"
                default = "#4DA6FF"
                about = "accent colour"
                */

                void mainImage(out vec4 fragColor, in vec2 fragCoord) {
                    vec2 uv = fragCoord / iResolution.xy;
                    vec2 p = (uv - 0.5) * scale;
                    float wave = 0.5 + 0.5 * sin(length(p) * 3.14159 - iTime * 2.0);
                    vec3 col = mix(vec3(0.05, 0.07, 0.12), glow.rgb, wave);
                    fragColor = vec4(col, 1.0);
                }
                """
        case "fs":
            return """
                /*{
                    "DESCRIPTION": "\(name)",
                    "CREDIT": "krama",
                    "ISFVSN": "2",
                    "CATEGORIES": [ "Generator" ],
                    "INPUTS": [
                        {
                            "NAME": "scale",
                            "TYPE": "float",
                            "MIN": 1.0,
                            "MAX": 12.0,
                            "DEFAULT": 4.0
                        },
                        {
                            "NAME": "glow",
                            "TYPE": "color",
                            "DEFAULT": [ 0.3, 0.65, 1.0, 1.0 ]
                        }
                    ]
                }*/

                void main() {
                    vec2 uv = isf_FragNormCoord;
                    vec2 p = (uv - 0.5) * scale;
                    float wave = 0.5 + 0.5 * sin(length(p) * 3.14159 - TIME * 2.0);
                    vec3 col = mix(vec3(0.05, 0.07, 0.12), glow.rgb, wave);
                    gl_FragColor = vec4(col, 1.0);
                }
                """
        default:
            throw RenderError(description: "cannot create .\(ext) starter: use .metal, .glsl or .fs")
        }
    }

    /// Order of the fields in `KramaSettings`: colours (16 bytes each) first, so the 4-byte
    /// fields after them need no padding.
    private var layout: [ParamSpec] = []

    /// The user's file wrapped into a complete program (Metal, or GLSL to be translated),
    /// with the header read.
    struct Program: Sendable {
        var source: String
        var language: Language
        var header: NodeHeader?
        var headerError: String?
        /// First `#include` resolution error, if any.
        var includeError: String?
        /// Canonical URLs of `#include`d files referenced by this program (for hot reload).
        var includedFiles: [URL] = []
        /// Maps GLSL `#line <line> <sourceID>` indices (`1...`) to display names.
        var sourceNames: [Int: String] = [:]
        var vertexSourceNames: [Int: String] = [:]
        /// Lines Krama put before the user's first line, for error line numbers.
        var offset: Int
        /// Settings in the order their values are packed into the settings buffer.
        var layout: [ParamSpec] = []
        var choiceValues: [String: [Int]] = [:]
        /// ISF image inputs, in file order.
        var images: [String] = []
        /// ISF audio waveform inputs (`"TYPE": "audio"`), in file order.
        var audioInputs: [String] = []
        /// ISF audio FFT inputs (`"TYPE": "audioFFT"`), in file order.
        var audioFFTInputs: [String] = []
        /// ISF passes; empty for one pass.
        var passes: [ISFHeader.Pass] = []
        /// ISF IMPORTED pictures.
        var imports: [ISFHeader.Import] = []
        /// An ISF `.vs` file wrapped into a complete vertex shader, and Krama's lines before it.
        var vertexSource: String?
        var vertexOffset = 0
        /// Every name the shader samples: image inputs, audio/FFT textures, pass buffers, imported pictures.
        var textureNames: [String] { images + audioInputs + audioFFTInputs + passes.compactMap(\.target) + imports.map(\.name) }
        var glsl: Bool { language != .metal }  // GLSL source, translated by ShaderCross
        var fragmentName: String { glsl ? "main0" : "kramaFS" }

        /// `vertex` is the text of an ISF shader's companion `.vs` file, if it has one.
        init(_ user: String, language: Language, fileURL: URL? = nil, vertex: String? = nil, vertexURL: URL? = nil, searchPaths: [URL] = []) {
            if language == .isf {
                self = Program(isf: user, fileURL: fileURL, vertex: vertex, vertexURL: vertexURL, searchPaths: searchPaths)
                return
            }
            self.language = language
            do { header = try NodeHeader.read(user, reserved: ShaderNode.reserved, group: "Shader") } catch {
                headerError = "settings header: \(error)"
            }
            let settings = header?.settings ?? []
            let ordered = settings.filter { $0.kind == .color } + settings.filter { $0.kind != .color }
            layout = ordered
            if language == .glsl {
                // Auto-expose Shadertoy iChannel0..3 sampler2D inputs referenced in the shader.
                var chImages: [String] = []
                for idx in 0...3 {
                    let ch = "iChannel\(idx)"
                    if user.range(of: "\\b\(ch)\\b", options: .regularExpression) != nil {
                        chImages.append(ch)
                    }
                }
                images = chImages
                let chSamplers = chImages.map { "uniform sampler2D \($0);\n" }.joined()
                let chResDefine = user.contains("iChannelResolution")
                    ? "#define iChannelResolution vec3[4](iResolution, iResolution, iResolution, iResolution)\n"
                    : ""
                // One std140 block: Shadertoy inputs (48 bytes), then the settings in `layout`
                // order. `render` writes the same bytes.
                let fields = ordered.map { spec -> String in
                    switch spec.kind {
                    case .color: return " vec4 \(spec.name);"
                    case .number: return " float \(spec.name);"
                    case .bool, .choice: return " int \(spec.name);"
                    case .text: return ""
                    }
                }.joined()
                let top = """
                    #version 450
                    layout(std140, binding = 0) uniform KramaBlock { vec3 iResolution; float iTime; float iTimeDelta; int iFrame; vec4 iMouse;\(fields) };
                    layout(location = 0) out vec4 krama_fragColor;
                    \(chSamplers)\(chResDefine)
                    """
                offset = top.filter { $0 == "\n" }.count
                let prep = ShaderPreprocessor.preprocess(user, baseURL: fileURL, language: .glsl, lineOffset: offset, searchPaths: searchPaths)
                includedFiles = prep.includedFiles
                sourceNames = prep.sourceNames
                includeError = prep.error
                source = top + prep.source + """

                    void main() {
                        vec4 color = vec4(0.0, 0.0, 0.0, 1.0);
                        mainImage(color, vec2(gl_FragCoord.x, iResolution.y - gl_FragCoord.y));
                        krama_fragColor = color;
                    }
                    """
                return
            }
            var top = ShaderNode.preamble
            if !settings.isEmpty {
                top += "struct KramaSettings { " + ordered.map { spec in
                    switch spec.kind {
                    case .color: return "float4 \(spec.name);"
                    case .number: return "float \(spec.name);"
                    case .bool, .choice: return "int \(spec.name);"
                    case .text: return ""
                    }
                }.joined(separator: " ") + " };\n"
            }
            offset = top.filter { $0 == "\n" }.count
            let prep = ShaderPreprocessor.preprocess(user, baseURL: fileURL, language: .metal, lineOffset: offset, searchPaths: searchPaths)
            includedFiles = prep.includedFiles
            sourceNames = prep.sourceNames
            includeError = prep.error
            source = top + prep.source + (settings.isEmpty ? ShaderNode.wrapper : ShaderNode.wrapperWithSettings)
        }

        /// An ISF file: inputs from its JSON header, built-ins in one std140 block, and the
        /// ISF spellings mapped to GLSL 4.5.
        private init(isf user: String, fileURL: URL?, vertex: String?, vertexURL: URL?, searchPaths: [URL]) {
            language = .isf
            var fields: [ISFHeader.Field] = []
            do {
                if let isf = try ISFHeader.read(user, reserved: ShaderNode.reserved, group: "Shader") {
                    header = isf.node; fields = isf.fields; passes = isf.passes; imports = isf.imports
                    audioInputs = isf.audioInputs; audioFFTInputs = isf.audioFFTInputs
                }
            } catch { headerError = "ISF header: \(error)" }
            images = fields.filter { $0.type == "sampler2D" }.map(\.uniform)
            for idx in 0...3 {
                let ch = "iChannel\(idx)"
                if !images.contains(ch), user.range(of: "\\b\(ch)\\b", options: .regularExpression) != nil {
                    images.append(ch)
                }
            }
            // Pass buffers and audio/FFT inputs are read like image inputs.
            var names: [String] = []  // a local: self is not fully set up yet
            for name in images + audioInputs + audioFFTInputs + passes.compactMap(\.target) + imports.map(\.name) where !names.contains(name) { names.append(name) }
            // Each picture also has ISF's size values: _name_imgSize, _name_imgRect (origin, size), _name_flip.
            let samplers = names.map {
                "uniform sampler2D \($0);\n#define _\($0)_imgSize vec2(textureSize(\($0), 0))\n"
                    + "#define _\($0)_imgRect vec4(0.0, 0.0, vec2(textureSize(\($0), 0)))\n#define _\($0)_flip false\n"
            }.joined()
            fields.removeAll { $0.type == "sampler2D" }  // not block members
            // Block order: vec4s, then vec2s, then 4-byte values, so no field needs padding.
            let rank = ["vec4": 0, "vec2": 1]
            let ordered = fields.enumerated().sorted { (rank[$0.element.type] ?? 2, $0.offset) < (rank[$1.element.type] ?? 2, $1.offset) }.map(\.element)
            let specs = Dictionary(uniqueKeysWithValues: (header?.settings ?? []).map { ($0.name, $0) })
            layout = ordered.flatMap { $0.settings.compactMap { specs[$0] } }
            for field in ordered { if let values = field.values { choiceValues[field.settings[0]] = values } }
            let declarations = ordered.map { " \($0.type) \($0.uniform);" }.joined()
            let block = "layout(std140, binding = 0) uniform KramaBlock { vec2 RENDERSIZE; float TIME; float TIMEDELTA; vec4 DATE; int FRAMEINDEX; int PASSINDEX; int krama_pad0; int krama_pad1;\(declarations) };\n"
            // `varying`s pass values from the .vs to the .fs. Each gets a slot by name, so the
            // two files match even when they list them in different orders.
            // shortcut: one `varying <type> <name>;` per declaration; arrays and lists of names
            // are not rewritten (glslang then reports them).
            let pattern = "\\bvarying\\s+(\\w+)\\s+(\\w+)\\s*;"
            func varyings(_ text: String) -> [String] {
                let regex = try? NSRegularExpression(pattern: pattern)
                return (regex?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []).compactMap {
                    Range($0.range(at: 2), in: text).map { String(text[$0]) }
                }
            }
            let slotNames = Array(Set(varyings(user) + varyings(vertex ?? ""))).sorted()
            func declare(_ text: String, _ direction: String) -> String {
                var text = text
                for (slot, name) in slotNames.enumerated() {
                    let escaped = NSRegularExpression.escapedPattern(for: name)
                    text = text.replacingOccurrences(of: "\\bvarying\\s+(\\w+)\\s+\(escaped)\\s*;",
                                                     with: "layout(location = \(slot)) \(direction) $1 \(name);", options: .regularExpression)
                }
                return text
            }
            if let vertex {
                let vertexTop = """
                    #version 450
                    \(block)vec2 isf_FragNormCoord;
                    #define vv_FragNormCoord isf_FragNormCoord
                    // One triangle covering the target; isf_FragNormCoord 0...1 from the bottom left.
                    void isf_vertShaderInit() {
                        vec2 p = vec2((gl_VertexIndex << 1) & 2, gl_VertexIndex & 2);
                        gl_Position = vec4(p * 2.0 - 1.0, 0.0, 1.0);
                        isf_FragNormCoord = p;
                    }
                    #define vv_vertShaderInit isf_vertShaderInit

                    """
                vertexOffset = vertexTop.filter { $0 == "\n" }.count
                let vPrep = ShaderPreprocessor.preprocess(
                    declare(vertex, "out"),
                    baseURL: vertexURL ?? fileURL,
                    language: .isf,
                    lineOffset: vertexOffset,
                    searchPaths: searchPaths
                )
                includedFiles.append(contentsOf: vPrep.includedFiles)
                vertexSourceNames = vPrep.sourceNames
                if let err = vPrep.error, includeError == nil { includeError = "vertex shader: \(err)" }
                vertexSource = vertexTop + vPrep.source
            }
            let top = """
                #version 450
                \(block)layout(location = 0) out vec4 krama_FragColor;
                \(samplers)#define isf_FragNormCoord (vec2(gl_FragCoord.x, RENDERSIZE.y - gl_FragCoord.y) / RENDERSIZE)
                #define vv_FragNormCoord isf_FragNormCoord
                #define IMG_NORM_PIXEL(img, c) texture(img, vec2((c).x, 1.0 - (c).y))
                #define IMG_PIXEL(img, c) IMG_NORM_PIXEL(img, (c) / vec2(textureSize(img, 0)))
                #define IMG_THIS_NORM_PIXEL(img) IMG_NORM_PIXEL(img, isf_FragNormCoord)
                #define IMG_THIS_PIXEL(img) IMG_THIS_NORM_PIXEL(img)
                #define IMG_SIZE(img) vec2(textureSize(img, 0))
                // A fine GLSL name but a reserved word in Metal, which the translation keeps.
                #define signed krama_signed
                // shortcut: texture2D takes two arguments here (no bias), the common case.
                #define texture2D(img, c) IMG_NORM_PIXEL(img, c)
                // Allow Shadertoy snippets saved as .fs to resolve built-in uniforms smoothly.
                #define iTime TIME
                #define iTimeDelta TIMEDELTA
                #define iFrame FRAMEINDEX
                #define iResolution vec3(RENDERSIZE, 1.0)
                #define iMouse vec4(0.0)

                """
            offset = top.filter { $0 == "\n" }.count
            // gl_FragColor is not in GLSL 4.5 and cannot be a macro (gl_ names are reserved).
            // Run `renameOwnBuiltins` on the user's code before expanding `#include`s so shared
            // shader libraries like LYGIA keep their standard GLSL built-in calls intact.
            let userBody = Self.renameOwnBuiltins(declare(user, "in"))
                .replacingOccurrences(of: "\\bgl_FragColor\\b", with: "krama_FragColor", options: .regularExpression)
            let fPrep = ShaderPreprocessor.preprocess(
                userBody,
                baseURL: fileURL,
                language: .isf,
                lineOffset: offset,
                searchPaths: searchPaths
            )
            var seenInc = Set(includedFiles.map(\.path))
            for u in fPrep.includedFiles where seenInc.insert(u.path).inserted {
                includedFiles.append(u)
            }
            sourceNames = fPrep.sourceNames
            if let err = fPrep.error, includeError == nil { includeError = err }
            source = top + fPrep.source
        }

        /// The Metal source to compile: as is, or translated from GLSL (which can throw with
        /// glslang's messages).
        nonisolated func metalSource() throws -> String {
            if let includeError { throw RenderError(description: includeError) }
            return glsl ? try ShaderCross.metal(fromGLSL: source, stage: .fragment) + ShaderNode.vertexMSL : source
        }

        /// Old desktop OpenGL let a shader define its own `distance` or `round`; GLSL 4.5 refuses a
        /// second definition of a built-in. The shader's own version is renamed in that file,
        /// so its calls reach it as before.
        static func renameOwnBuiltins(_ code: String) -> String {
            let builtins = ["distance", "length", "round", "mod", "fract", "sign", "clamp", "mix", "step", "smoothstep",
                            "abs", "floor", "ceil", "min", "max", "dot", "cross", "normalize", "reflect"]
            var code = code
            for name in builtins where code.range(of: "\\b(float|vec[234]|int|bool)\\s+\(name)\\s*\\(", options: .regularExpression) != nil {
                code = code.replacingOccurrences(of: "\\b\(name)\\b", with: "krama_own_\(name)", options: .regularExpression)
            }
            return code
        }

        /// The `.vs` translated to Metal (entry `main0`), or nil without one. Errors name the
        /// line in the `.vs` file.
        nonisolated func vertexMetalSource() throws -> String? {
            guard let vertexSource else { return nil }
            do { return try ShaderCross.metal(fromGLSL: vertexSource, stage: .vertex) } catch {
                var shifted = self
                shifted.offset = vertexOffset
                shifted.sourceNames = vertexSourceNames
                throw RenderError(description: "vertex shader: " + shifted.firstError(in: "\(error)"))
            }
        }

        /// "program_source:7:12: error: use of undeclared identifier 'x'" (Metal) or
        /// "ERROR: 0:7: 'x' : undeclared identifier" (glslang) becomes
        /// "line 4: ...", counted in the user's file (or "<included>:<line>: ..." when inside an #include).
        func firstError(in log: String) -> String {
            if glsl {
                for line in log.split(separator: "\n") where line.hasPrefix("ERROR: ") {
                    let parts = line.dropFirst("ERROR: ".count).split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
                    if parts.count == 3, let n = Int(parts[1]) {
                        var message = parts[2].trimmingCharacters(in: .whitespaces)
                        if message.hasPrefix("'' :") { message = message.dropFirst(4).trimmingCharacters(in: .whitespaces) }  // no token to name
                        if let srcID = Int(parts[0].trimmingCharacters(in: .whitespaces)), srcID > 0, let file = sourceNames[srcID] {
                            return "\(file):\(n): \(message)"
                        }
                        return n > offset ? "line \(n - offset): \(message)" : message
                    }
                }
                return log.split(separator: "\n").first.map(String.init) ?? "shader did not compile"
            }
            // Metal may wrap diagnostics in `Error Domain=MTLLibraryErrorDomain Code=3 "<diag>" UserInfo=...`
            // and newer macOS toolchains omit both `:col` and `error:` (`program_source:5: use of ...`).
            let regex = try? NSRegularExpression(pattern: #"^(.*?):(\d+)(?::\d+)?: (?:error: )?(.*)$"#)
            func cleanLine(_ raw: Substring) -> String {
                var s = String(raw).trimmingCharacters(in: .whitespaces)
                if let range = s.range(of: #"^Error Domain=[^\s]+ Code=-?\d+ ""#, options: .regularExpression) {
                    s.removeSubrange(range)
                }
                if let range = s.range(of: #"" UserInfo=\{.*$"#, options: .regularExpression) {
                    s.removeSubrange(range)
                }
                if s.hasSuffix("\"") && !s.contains(" \"") {
                    s.removeLast()
                }
                return s
            }
            func parseMetalDiagnostic(_ line: String) -> String? {
                guard let regex else { return nil }
                let ns = line as NSString
                guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                      match.numberOfRanges == 4 else { return nil }
                let file = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
                let n = Int(ns.substring(with: match.range(at: 2))) ?? 0
                let message = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
                guard !message.hasPrefix("warning:"), !message.hasPrefix("note:") else { return nil }
                if !file.isEmpty && file != "program_source" && !file.hasPrefix("<") {
                    return "\(file):\(n): \(message)"
                }
                return n > offset ? "line \(n - offset): \(message)" : message
            }
            let cleanedLines = log.split(separator: "\n").map(cleanLine)
            for line in cleanedLines where line.contains(": error: ") {
                if let formatted = parseMetalDiagnostic(line) { return formatted }
            }
            for line in cleanedLines {
                if let formatted = parseMetalDiagnostic(line) { return formatted }
            }
            return log.split(separator: "\n").first.map(String.init) ?? "shader did not compile"
        }
    }

    /// Off the main actor, so a reload never stalls drawing.
    nonisolated static func build(_ program: Program, device: MTLDevice) async throws
        -> (MTLRenderPipelineState, MTLRenderPipelineReflection?, MTLRenderPipelineState?) {
        let library = try await device.makeLibrary(source: try program.metalSource(), options: nil)
        var vertexLibrary: MTLLibrary?
        if let vertex = try program.vertexMetalSource() { vertexLibrary = try await device.makeLibrary(source: vertex, options: nil) }
        let (state, reflection) = try await device.makeRenderPipelineState(descriptor: descriptor(library, vertexLibrary, fragment: program.fragmentName),
                                                                           options: .bindingInfo)
        let buffers = program.passes.contains { $0.target != nil }
            ? try await device.makeRenderPipelineState(descriptor: descriptor(library, vertexLibrary, fragment: program.fragmentName, format: bufferFormat))
            : nil
        return (state, reflection, buffers)
    }

    /// `vertexLibrary` holds an ISF `.vs` translated to Metal; without one, Krama's own vertex
    /// function draws one triangle over the target.
    nonisolated static func descriptor(_ library: MTLLibrary, _ vertexLibrary: MTLLibrary? = nil, fragment: String,
                                       format: MTLPixelFormat = RenderContext.pixelFormat) -> MTLRenderPipelineDescriptor {
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = vertexLibrary?.makeFunction(name: "main0") ?? library.makeFunction(name: "kramaVS")
        d.fragmentFunction = library.makeFunction(name: fragment)
        d.colorAttachments[0].pixelFormat = format
        return d
    }

    private func setError(_ text: String?) {
        guard text != errorText else { return }
        errorText = text; errorRevision += 1; dirty = true  // redraw so the canvas shows it
    }

    public func setPixelSize(width: Int, height: Int) {
        let size = (max(1, width), max(1, height))
        guard size != pixels else { return }
        pixels = size; dirty = true
    }

    public var paramSpecs: [ParamSpec] { own + Self.kindSpecs }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("paused", .bool(let on)): paused = on; lastTick = nil
        case ("speed", .float(let v)): speed = v
        default:
            guard values[name] != nil else { return }
            values[name] = value; dirty = true  // a paused shader still shows the change
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "paused": return .bool(paused)
        case "speed": return .float(speed)
        default: return values[name]
        }
    }

    /// The bytes of `KramaSettings`, in `layout` order, padded to 16 bytes.
    private var settingsBytes: [UInt32] {
        var words: [UInt32] = []
        for spec in layout {
            switch (spec.kind, values[spec.name]) {
            case (.color, .string(let hex)?):
                let c = RGBColor(hex: hex) ?? RGBColor(r: 1, g: 1, b: 1)
                words += [Float(c.r), Float(c.g), Float(c.b), Float(c.a)].map(\.bitPattern)
            case (.number, .float(let v)?): words.append(Float(v).bitPattern)
            case (.bool, .bool(let on)?): words.append(on ? 1 : 0)
            case (.choice(let options), .string(let s)?):
                let index = options.firstIndex(of: s) ?? 0
                let value = choiceValues[spec.name].map { $0[index] } ?? index  // ISF long: the option's value
                words.append(UInt32(bitPattern: Int32(clamping: value)))
            default: words.append(0)
            }
        }
        while words.count % 4 != 0 { words.append(0) }
        return words
    }

    private struct MetalKramaInfo {
        var resolution: SIMD2<Float>
        var time: Float
        var timeDelta: Float
        var frame: Int32
        var mouse: SIMD4<Float>
    }

    private func texture(for name: String) -> MTLTexture? {
        if let buffer = buffers[name]?.front { return buffer }
        if let wired = inputs[name] { return wired }
        if let imp = imported[name] { return imp }
        if audioInputs.contains(name) { return audioWave ?? silentWave }
        if audioFFTInputs.contains(name) { return audioFFT ?? silentFFT }
        return empty
    }

    /// Feed frame-locked timing from the engine-level `MasterClock`.
    public func syncMasterClock(delta: Double, playing: Bool, resetRevision: UInt64) {
        if engineResetRevision != resetRevision {
            engineResetRevision = resetRevision
            time = 0
            frame = 0
            dirty = true
        }
        engineClockDelta = delta
        engineClockPlaying = playing
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard let pipeline else { return }
        if frameTexture?.width != pixels.width || frameTexture?.height != pixels.height {
            frameTexture = try? context.makeTarget(width: pixels.width, height: pixels.height)
            buffers = [:]  // pass buffers are the pane's size: start them again, black
        }
        guard let frameTexture else { return }
        let delta: Double
        if let masterDelta = engineClockDelta {
            delta = paused ? 0 : masterDelta * speed
            engineClockDelta = nil
        } else {
            let now = CACurrentMediaTime()
            delta = paused ? 0 : (lastTick.map { now - $0 } ?? 0) * speed
            lastTick = paused ? nil : now
        }
        time += delta
        var info = MetalKramaInfo(resolution: SIMD2<Float>(Float(pixels.width), Float(pixels.height)),
                                  time: Float(time), timeDelta: Float(delta), frame: frame, mouse: mouse)
        var words: [UInt32] = []
        if language == .isf {
            // KramaBlock (std140): RENDERSIZE, TIME, TIMEDELTA, DATE, FRAMEINDEX, PASSINDEX, 2 padding.
            let now = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: Date())
            let seconds = Double((now.hour ?? 0) * 3600 + (now.minute ?? 0) * 60 + (now.second ?? 0)) + Double(now.nanosecond ?? 0) / 1e9
            words = [Float(pixels.width), Float(pixels.height), Float(time), Float(delta),
                     Float(now.year ?? 0), Float(now.month ?? 0), Float(now.day ?? 0), Float(seconds)].map(\.bitPattern)
                + [UInt32(bitPattern: frame), 0, 0, 0] + settingsBytes
        } else if glsl {
            // KramaBlock (std140): iResolution xyz, iTime, iTimeDelta, iFrame, 2 padding, iMouse.
            words = [Float(pixels.width), Float(pixels.height), 1, Float(time), Float(delta)].map(\.bitPattern)
                + [UInt32(bitPattern: frame), 0, 0]
                + [mouse.x, mouse.y, mouse.z, mouse.w].map(\.bitPattern)
                + settingsBytes
        }
        let steps = passes.isEmpty ? [ISFHeader.Pass(target: nil)] : passes
        for (index, step) in steps.enumerated() {
            var destination = frameTexture
            if let name = step.target {
                if buffers[name] == nil, let a = try? context.makeTarget(width: pixels.width, height: pixels.height, format: Self.bufferFormat),
                   let b = try? context.makeTarget(width: pixels.width, height: pixels.height, format: Self.bufferFormat) {
                    clear([a, b], commandBuffer)
                    buffers[name] = (a, b)
                }
                guard let buffer = buffers[name] else { return }
                destination = buffer.back
            }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = destination
            pass.colorAttachments[0].loadAction = .dontCare
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return }
            guard let state = step.target == nil ? pipeline : bufferPipeline else { encoder.endEncoding(); return }
            encoder.setRenderPipelineState(state)
            if language == .metal {
                // Same layout as KramaInfo: float2, float, float, int, 12 bytes pad, float4 mouse (48 bytes).
                let size = MemoryLayout.stride(ofValue: info)
                withUnsafeBytes(of: &info) { encoder.setFragmentBytes($0.baseAddress!, length: size, index: 0) }
                if !layout.isEmpty {
                    let settings = settingsBytes
                    settings.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 1) }
                }
            } else {
                if language == .isf { words[9] = UInt32(index) }  // PASSINDEX
                words.withUnsafeBytes { encoder.setFragmentBytes($0.baseAddress!, length: $0.count, index: 0) }
                if hasVertexShader { words.withUnsafeBytes { encoder.setVertexBytes($0.baseAddress!, length: $0.count, index: 0) } }
            }
            for (name, slot) in slots {
                // A not-yet-drawn buffer reads as transparent black, like an unwired input; audio/FFT fall back to silent textures.
                encoder.setFragmentTexture(texture(for: name), index: slot.texture)
                if let index = slot.sampler { encoder.setFragmentSamplerState(sampler, index: index) }
            }
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()
            if let name = step.target, let buffer = buffers[name] { buffers[name] = (buffer.back, buffer.front) }
        }
        // shortcut: a buffer that is not persistent still keeps its last frame (ISF leaves it
        // undefined); clear it each frame if a shader turns out to depend on that.
        outputTexture = selectedPass.flatMap { buffers[$0]?.front } ?? (steps.last?.target.flatMap { buffers[$0]?.front } ?? frameTexture)
        if !paused && engineClockPlaying { frame += 1 }
        dirty = false
    }

    /// Fill new buffers with transparent black (new textures hold whatever memory had).
    private func clear(_ textures: [MTLTexture], _ commandBuffer: MTLCommandBuffer) {
        for texture in textures {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            pass.colorAttachments[0].storeAction = .store
            commandBuffer.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        }
    }
}
