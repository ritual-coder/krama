import Foundation

// The common layer of settings (KRAMA_SPEC.md section 5.5): the same for every node, applied
// by Krama while drawing a pane. They live on the graph record; the node never sees them.
public extension ParamSpec {
    static let opacity = ParamSpec("opacity", .number(0...1), "how solid it looks: 0 invisible, 1 solid", group: "Colour")

    static let drawing: [ParamSpec] = [
        opacity,
        ParamSpec("brightness", .number(-1...1), "darker below 0, lighter above", group: "Colour"),
        ParamSpec("contrast", .number(0...2), "1 is unchanged", group: "Colour"),
        ParamSpec("saturation", .number(0...2), "0 is black and white, 1 unchanged", group: "Colour"),
        ParamSpec("hue", .number(-180...180), "turn all colours around the colour wheel, in degrees", group: "Colour"),
        ParamSpec("invert", .bool, "negative image", group: "Colour"),
        ParamSpec("tint", .color, "multiply by an RGBA colour; #FFFFFFFF is unchanged", group: "Colour"),
        ParamSpec("publish_syphon", .bool, "publish this node's picture as a Syphon server", group: "Sharing"),
    ]
    /// Drawing settings for everything but terminals.
    static let framing: [ParamSpec] = [
        ParamSpec("fit", .choice(["fit", "fill", "stretch", "actual"]),
                  "fit shows it whole; fill covers the pane, cropping; stretch ignores its shape; actual is real pixel size", group: "Image"),
        ParamSpec("rotate", .choice(["0", "90", "180", "270"]), "turn clockwise, in degrees", group: "Image"),
        ParamSpec("flip", .bool, "upside down", group: "Image"),
        ParamSpec("mirror", .bool, "left to right", group: "Image"),
    ]
    static let drawingDefaults: [String: ParamValue] = [
        "opacity": .float(1), "brightness": .float(0), "contrast": .float(1), "saturation": .float(1), "hue": .float(0),
        "invert": .bool(false), "tint": .string("#FFFFFF"), "fit": .string("fit"), "rotate": .string("0"),
        "flip": .bool(false), "mirror": .bool(false), "publish_syphon": .bool(false),
    ]

    /// Any valid value of this setting, for the inspector's randomize button.
    func random() -> ParamValue {
        switch kind {
        case .bool: return .bool(.random())
        case .number(let r):
            guard (r.upperBound - r.lowerBound).isFinite else { return .float(r.lowerBound) }
            return .float(snapped(.random(in: r)))
        case .choice(let options): return .string(options.randomElement() ?? "")
        case .color: return .string(RGBColor(r: .random(in: 0...1), g: .random(in: 0...1), b: .random(in: 0...1)).hex)
        case .text: return .string("")
        }
    }

    /// True when `value` is a valid value of this setting (used to keep values across a reload).
    func fits(_ value: ParamValue) -> Bool {
        switch (kind, value) {
        case (.bool, .bool): return true
        case (.number(let r), .float(let v)): return r.contains(v)
        case (.choice(let options), .string(let s)): return options.contains(s)
        case (.color, .string(let s)): return RGBColor(hex: s) != nil
        case (.text, .string): return true
        default: return false
        }
    }
}

/// The settings header at the top of a node written as code (KRAMA_SPEC.md section 5.5):
/// a block comment starting `/* krama`, holding TOML.
public struct NodeHeader: Sendable, Equatable {
    public var version = 1
    public var about: String?
    public var author: String?
    /// The node's own settings, in the order the header lists them.
    public var settings: [ParamSpec] = []
    public var defaults: [String: ParamValue] = [:]

    /// The header of `source`, or nil when the file has none. Errors carry the line in the
    /// file. `reserved` are names the common and kind layers already use; `group` is the
    /// inspector heading for settings that name none.
    public static func read(_ source: String, reserved: Set<String>, group: String) throws -> NodeHeader? {
        let normalizedSource = source
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalizedSource.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard let first = lines.firstIndex(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) else { return nil }
        let opening = lines[first].trimmingCharacters(in: .whitespaces)
        guard opening.hasPrefix("/*"),
              opening.dropFirst(2).trimmingCharacters(in: .whitespaces).split(separator: " ").first == "krama" else { return nil }
        guard let last = lines.indices.dropFirst(first + 1).first(where: { lines[$0].contains("*/") }) else {
            throw ConfigError(line: first + 1, message: "the krama header has no closing */")
        }
        var body = Array(lines[(first + 1)..<last])
        body.append(String(lines[last].prefix { $0 != "*" }))  // text before */ on the last line
        let text = body.joined(separator: "\n")
        let offset = first + 1  // body line n is file line n + offset

        let table: [String: [String: TOMLSubset.Value]]
        do { table = try TOMLSubset.parse(text) } catch let e as ConfigError {
            throw ConfigError(line: e.line + offset, message: e.message)
        }
        var header = NodeHeader()
        for (key, value) in table[""] ?? [:] {
            switch (key, value) {
            case ("krama", .number(let v)):
                guard let iv = Int(finiteRounded: v, in: 0...10_000) else {
                    throw ConfigError(line: 0, message: "header format krama = \(v) is invalid")
                }
                header.version = iv
            case ("about", .string(let s)): header.about = s
            case ("author", .string(let s)): header.author = s
            case ("kind", .string): break  // informative; the file extension decides
            default: throw ConfigError(line: 0, message: "unknown header key '\(key)' (krama, kind, about, author and [settings.<name>] are known)")
            }
        }
        guard header.version == 1 else { throw ConfigError(line: 0, message: "header format krama = \(header.version) is newer than this Krama understands (1)") }

        for (section, line) in TOMLSubset.sections(text) {
            let fileLine = line + offset
            func fail(_ message: String) -> ConfigError { ConfigError(line: fileLine, message: message) }
            guard section.hasPrefix("settings.") else { throw fail("unknown section [\(section)]; settings go in [settings.<name>]") }
            let name = String(section.dropFirst("settings.".count))
            guard name.range(of: "^[a-z][a-z0-9_]*$", options: .regularExpression) != nil else {
                throw fail("setting name '\(name)' must be lower case letters, digits and _, starting with a letter")
            }
            guard !reserved.contains(name) else { throw fail("'\(name)' is already a setting of every node of this kind; pick another name") }
            guard header.defaults[name] == nil else { throw fail("'\(name)' is listed twice") }
            let keys = table[section] ?? [:]
            if let unknown = keys.keys.first(where: { !["type", "range", "options", "default", "about", "group"].contains($0) }) {
                throw fail("unknown key '\(unknown)' in [\(section)] (type, range, options, default, about, group are known)")
            }
            func string(_ key: String) throws -> String? {
                guard let v = keys[key] else { return nil }
                guard case .string(let s) = v else { throw fail("\(key) must be in quotes") }
                return s
            }
            let kind: ParamSpec.Kind, value: ParamValue
            switch try string("type") {
            case "number":
                guard let rangeText = try string("range") else { throw fail("a number needs a range, like range = \"0...1\"") }
                let ends = rangeText.components(separatedBy: "...").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
                guard ends.count == 2,
                      ends[0].isFinite, ends[1].isFinite,
                      abs(ends[0]) <= 1e15, abs(ends[1]) <= 1e15,
                      (ends[1] - ends[0]).isFinite,
                      ends[0] < ends[1] else { throw fail("range must look like \"0...1\", smallest first") }
                kind = .number(ends[0]...ends[1])
                switch keys["default"] {
                case nil: value = .float(ends[0])
                case .number(let d)? where (ends[0]...ends[1]).contains(d): value = .float(d)
                default: throw fail("default must be a number inside the range")
                }
            case "switch":
                kind = .bool
                switch keys["default"] {
                case nil: value = .bool(false)
                case .bool(let b)?: value = .bool(b)
                default: throw fail("default must be true or false")
                }
            case "choice":
                let options = (try string("options") ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                guard options.count >= 2 else { throw fail("a choice needs options = \"a, b\" with at least two") }
                kind = .choice(options)
                let d = try string("default") ?? options[0]
                guard options.contains(d) else { throw fail("default must be one of the options") }
                value = .string(d)
            case "colour", "color":
                kind = .color
                guard let c = RGBColor(hex: try string("default") ?? "#FFFFFF") else { throw fail("default must look like \"#FF66CC\"") }
                value = .string(c.hex)
            case let other:
                throw fail(other == nil ? "missing type (number, switch, choice or colour)" : "type must be number, switch, choice or colour, not '\(other!)'")
            }
            var spec = ParamSpec(name, kind, try string("about") ?? "", group: try string("group") ?? group)
            spec.local = true
            header.settings.append(spec)
            header.defaults[name] = value
        }
        return header
    }
}
