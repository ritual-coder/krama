import Foundation

/// Stage types accepted by `krm pipe` (`stage |> stage ...`).
public enum PipeStageKind: String, Sendable, Codable, Equatable {
    case file
    case image
    case video
    case audio
    case shader
    case isf
    case app
    case web
    case model
    case syphonIn = "syphon-in"
    case syphonOut = "syphon-out"
    case ndiIn = "ndi-in"
    case ndiOut = "ndi-out"
    case mix = "mix"
    case blend = "blend"
    case mask = "mask"
    case color = "color"
    case surface = "surface"
    case cue = "cue"
    case output = "output"
    case vision = "vision"
    case shape2d = "shape2d"
    case shape3d = "shape3d"
    case text3d = "text3d"
    case displace3d = "displace3d"
    case trail3d = "trail3d"
    case raymarch = "raymarch"
    case merge3d = "merge3d"
    case outline = "outline"
    case clone = "clone"
    case array3d = "array3d"
    case particles3d = "particles3d"
    case pointmat = "pointmat"
    case cam3d = "cam3d"
    case light3d = "light3d"
    case env3d = "env3d"
    case mat3d = "mat3d"
    case render3d = "render3d"
    case pass3d = "pass3d"
    case splat = "splat"
    case draft = "draft"
    case stage = "stage"
    case noise = "noise"
    case ramp = "ramp"
    case feedback = "feedback"
    case transform = "transform"
    case level = "level"
    case blur = "blur"
    case switchNode = "switch"
    case displace = "displace"
    case edge = "edge"
    case key = "key"
    case lut = "lut"
    case audioBands = "audio-bands"
    case group = "group"
}

public struct PipeBinding: Sendable, Codable, Equatable {
    public let param: String
    public let address: String

    public init(param: String, address: String) {
        self.param = param
        self.address = address
    }
}

public struct PipeStage: Sendable, Codable, Equatable {
    public let kind: PipeStageKind
    public let target: String
    public let flags: [String: String]
    public let bindings: [PipeBinding]

    public init(kind: PipeStageKind, target: String, flags: [String: String] = [:], bindings: [PipeBinding] = []) {
        self.kind = kind
        self.target = target
        self.flags = flags
        self.bindings = bindings
    }
}

public struct PipePlan: Sendable, Codable, Equatable {
    public let stages: [PipeStage]
    public let dryRun: Bool

    public init(stages: [PipeStage], dryRun: Bool = false) {
        self.stages = stages
        self.dryRun = dryRun
    }
}

public struct PipeParseError: Error, Equatable, CustomStringConvertible {
    public let description: String
    public init(_ description: String) { self.description = description }
}

/// Parses `krm pipe` expressions:
/// `syphon:TouchDesigner |> isf:bloom.fs --intensity=0.8 --bind intensity=/audio/bass |> ndi:Stage1`
public enum PipeParser {
    public static func parse(_ expression: String) throws -> PipePlan {
        let stageTexts = splitPipelineStages(expression)
        guard !stageTexts.isEmpty else {
            throw PipeParseError("empty pipe expression")
        }

        var stages: [PipeStage] = []
        var dryRun = false

        for (index, rawStage) in stageTexts.enumerated() {
            let tokens = tokenize(rawStage)
            guard !tokens.isEmpty else {
                throw PipeParseError("empty stage at position \(index + 1)")
            }

            let head = tokens[0]
            let (kind, target) = try parseStageHead(head, stageIndex: index)
            var flags: [String: String] = [:]
            var bindings: [PipeBinding] = []

            var i = 1
            while i < tokens.count {
                let tok = tokens[i]
                if tok == "--dry-run" {
                    dryRun = true
                    i += 1
                    continue
                }
                if tok == "--bind" {
                    guard i + 1 < tokens.count else {
                        throw PipeParseError("--bind requires param=address")
                    }
                    bindings.append(try parseBinding(tokens[i + 1]))
                    i += 2
                    continue
                }
                if tok.hasPrefix("--bind=") {
                    bindings.append(try parseBinding(String(tok.dropFirst(7))))
                    i += 1
                    continue
                }
                if tok.hasPrefix("--") {
                    let body = String(tok.dropFirst(2))
                    if let eq = body.firstIndex(of: "=") {
                        let key = String(body[..<eq])
                        let val = String(body[body.index(after: eq)...])
                        guard !key.isEmpty else { throw PipeParseError("empty flag name") }
                        flags[key] = val
                        i += 1
                    } else if i + 1 < tokens.count && !tokens[i + 1].hasPrefix("--") {
                        flags[body] = tokens[i + 1]
                        i += 2
                    } else {
                        flags[body] = "true"
                        i += 1
                    }
                    continue
                }
                throw PipeParseError("unexpected token '\(tok)' in stage '\(head)'")
            }

            stages.append(PipeStage(kind: kind, target: target, flags: flags, bindings: bindings))
        }

        return PipePlan(stages: stages, dryRun: dryRun)
    }

    private static func parseBinding(_ raw: String) throws -> PipeBinding {
        guard let eq = raw.firstIndex(of: "=") else {
            throw PipeParseError("--bind must look like param=/bus/address, not '\(raw)'")
        }
        let param = String(raw[..<eq]).trimmingCharacters(in: .whitespaces)
        let address = String(raw[raw.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
        guard !param.isEmpty, !address.isEmpty else {
            throw PipeParseError("--bind must specify both param and bus address")
        }
        return PipeBinding(param: param, address: address)
    }

    private static func parseStageHead(_ head: String, stageIndex: Int) throws -> (PipeStageKind, String) {
        guard let colon = head.firstIndex(of: ":") else {
            return (.file, unquote(head))
        }
        let scheme = head[..<colon].lowercased()
        let target = unquote(String(head[head.index(after: colon)...]))
        switch scheme {
        case "file": return (.file, target)
        case "image": return (.image, target)
        case "video": return (.video, target)
        case "audio": return (.audio, target)
        case "shader": return (.shader, target)
        case "isf": return (.isf, target)
        case "app": return (.app, target)
        case "web": return (.web, target)
        case "model", "3d", "model3d": return (.model, target)
        case "http", "https", "krama": return (.web, head)
        case "syphon": return (stageIndex == 0 ? .syphonIn : .syphonOut, target)
        case "syphon-in": return (.syphonIn, target)
        case "syphon-out": return (.syphonOut, target)
        case "ndi": return (stageIndex == 0 ? .ndiIn : .ndiOut, target)
        case "ndi-in": return (.ndiIn, target)
        case "ndi-out": return (.ndiOut, target)
        case "mix": return (.mix, target)
        case "blend": return (.blend, target)
        case "mask": return (.mask, target)
        case "color": return (.color, target)
        case "surface", "map": return (.surface, target)
        case "cue": return (.cue, target)
        case "output": return (.output, target)
        case "vision": return (.vision, target)
        case "shape2d", "shape": return (.shape2d, target)
        case "shape3d", "shape3", "geo", "prim": return (.shape3d, target)
        case "text3d", "text3", "extrude": return (.text3d, target)
        case "displace3d", "terrain", "heightmap": return (.displace3d, target)
        case "trail3d", "trail", "ribbon": return (.trail3d, target)
        case "raymarch", "sdf", "metaballs": return (.raymarch, target)
        case "merge3d", "merge", "join3d", "group3d": return (.merge3d, target)
        case "outline", "toon", "jfa", "silhouette": return (.outline, target)
        case "clone", "instance": return (.clone, target)
        case "array3d", "array": return (.array3d, target)
        case "particles3d", "particles", "particle": return (.particles3d, target)
        case "pointmat", "point_material", "pointmaterial": return (.pointmat, target)
        case "cam3d", "camera3d", "camera", "cam": return (.cam3d, target)
        case "light3d", "light": return (.light3d, target)
        case "env3d", "env", "hdri": return (.env3d, target)
        case "mat3d", "material", "pbr": return (.mat3d, target)
        case "render3d", "render", "satin": return (.render3d, target)
        case "pass3d", "pass", "aov": return (.pass3d, target)
        case "splat", "3dgs": return (.splat, target)
        case "draft", "sheet": return (.draft, target)
        case "stage", "venue": return (.stage, target)
        case "noise": return (.noise, target)
        case "ramp": return (.ramp, target)
        case "feedback", "trails": return (.feedback, target)
        case "transform", "xform", "transform2d": return (.transform, target)
        case "level", "levels", "grade": return (.level, target)
        case "blur", "gaussian": return (.blur, target)
        case "switch", "select", "router": return (.switchNode, target)
        case "displace", "displacement", "warp": return (.displace, target)
        case "edge", "sobel", "edges": return (.edge, target)
        case "key", "chromakey", "lumakey", "keyer": return (.key, target)
        case "lut", "cube", "lut3d": return (.lut, target)
        case "audio-bands", "audiobands", "bands", "beat", "onset": return (.audioBands, target)
        case "group": return (.group, target)
        default:
            throw PipeParseError("unknown stage kind '\(scheme)' in '\(head)'")
        }
    }

    private static func splitPipelineStages(_ input: String) -> [String] {
        var result: [String] = []
        var current = ""
        var quote: Character?
        let chars = Array(input)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if quote == nil && (c == "\"" || c == "'") {
                quote = c
                current.append(c)
                i += 1
            } else if c == quote {
                quote = nil
                current.append(c)
                i += 1
            } else if quote == nil && c == "|" && i + 1 < chars.count && chars[i + 1] == ">" {
                let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result.append(trimmed) }
                current = ""
                i += 2
            } else {
                current.append(c)
                i += 1
            }
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { result.append(tail) }
        return result
    }

    private static func tokenize(_ stage: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var quote: Character?
        for c in stage {
            if quote == nil && (c == "\"" || c == "'") {
                quote = c
            } else if c == quote {
                quote = nil
            } else if quote == nil && c.isWhitespace {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(c)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    private static func unquote(_ s: String) -> String {
        guard s.count >= 2, (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) else {
            return s
        }
        return String(s.dropFirst().dropLast())
    }
}
