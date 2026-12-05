import Foundation

/// The JSON header of an ISF 2.0 shader (`/*{ ... }*/` at the top of a `.fs` file), read
/// into the same settings descriptors as a Krama header (KRAMA_SPEC.md sections 5.5, 7.1).
public struct ISFHeader: Sendable, Equatable {
    /// One uniform the shader expects, and the setting(s) that feed it.
    public struct Field: Sendable, Equatable {
        /// GLSL type: float, bool, int, vec2, vec4, or sampler2D for an image input.
        public var type: String
        /// The uniform's name in the shader code.
        public var uniform: String
        /// The settings that give its value: two (x, y) for a vec2, none for an image, else one.
        public var settings: [String]
        /// For a `long` input: the integer each option stands for, in option order.
        public var values: [Int]?
    }

    public var node = NodeHeader()
    public var fields: [Field] = []
    /// One render pass: the whole shader drawn again with PASSINDEX set to its number. A pass
    /// with a target draws into that named buffer, which later passes (and, if persistent,
    /// the next frame) read as an image; the last pass is what the pane shows.
    public struct Pass: Sendable, Equatable {
        public var target: String?
        public var persistent = false
        public init(target: String?, persistent: Bool = false) { self.target = target; self.persistent = persistent }
    }
    /// Empty for a one-pass shader.
    public var passes: [Pass] = []
    /// A picture file the shader reads by name, like an image input (IMPORTED).
    public struct Import: Sendable, Equatable {
        public var name: String
        /// As written in the file: relative paths are from the shader's folder.
        public var path: String
        public init(name: String, path: String) { self.name = name; self.path = path }
    }
    public var imports: [Import] = []
    /// Names of the buffers passes draw into, in pass order.
    public var targets: [String] { passes.compactMap(\.target) }
    /// Names of the image inputs, in file order: each is a Texture port another node feeds.
    public var images: [String] { fields.filter { $0.type == "sampler2D" }.map(\.uniform) }
    /// Names of the live waveform audio inputs (`"TYPE": "audio"`), in file order.
    public var audioInputs: [String] = []
    /// Names of the live FFT spectrum inputs (`"TYPE": "audioFFT"`), in file order.
    public var audioFFTInputs: [String] = []

    private static func isValidIdentifier(_ name: String) -> Bool {
        var it = name.unicodeScalars.makeIterator()
        guard let first = it.next() else { return false }
        func isAlpha(_ s: UnicodeScalar) -> Bool {
            (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122) || s == "_"
        }
        func isAlnum(_ s: UnicodeScalar) -> Bool {
            isAlpha(s) || (s.value >= 48 && s.value <= 57)
        }
        guard isAlpha(first) else { return false }
        while let s = it.next() {
            if !isAlnum(s) { return false }
        }
        return true
    }

    /// nil when the file does not start with an ISF header. `reserved` are setting names the
    /// common and kind layers already use: an input with such a name is listed as `input_<name>`.
    public static func read(_ source: String, reserved: Set<String>, group: String) throws -> ISFHeader? {
        let trimmed = source.drop { $0.isWhitespace }
        guard trimmed.hasPrefix("/*"), trimmed.dropFirst(2).drop(while: { $0.isWhitespace }).hasPrefix("{"),
              let end = trimmed.range(of: "*/") else { return nil }
        let json = trimmed[trimmed.index(trimmed.startIndex, offsetBy: 2)..<end.lowerBound]
        return try parseJSON(json, reserved: reserved, group: group)
    }

    /// Reads either a leading ISF header (`read`) or an embedded `/*{ ... }*/` block inside
    /// an HTML/JS file (within the leading 64 KB) containing `INPUTS`, `DESCRIPTION`, or `CREDIT`.
    public static func readEmbedded(_ source: String, reserved: Set<String>, group: String) throws -> ISFHeader? {
        if let top = try read(source, reserved: reserved, group: group) { return top }
        let prefix = source.prefix(65_536)
        var cursor = prefix.startIndex
        while let open = prefix[cursor...].range(of: "/*") {
            let afterOpen = prefix[open.upperBound...].drop(while: { $0.isWhitespace })
            if afterOpen.hasPrefix("{"), let close = prefix[afterOpen.startIndex...].range(of: "*/") {
                let candidate = prefix[afterOpen.startIndex..<close.lowerBound]
                if candidate.contains("\"INPUTS\"") || candidate.contains("\"DESCRIPTION\"") || candidate.contains("\"CREDIT\"") {
                    return try parseJSON(candidate, reserved: reserved, group: group)
                }
                cursor = close.upperBound
            } else {
                cursor = open.upperBound
            }
        }
        return nil
    }

    public static let maxPasses = 32

    private static func parseJSON(_ json: Substring, reserved: Set<String>, group: String) throws -> ISFHeader {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw ConfigError(line: 0, message: "the ISF header is not valid JSON")
        }
        var header = ISFHeader()
        header.node.about = object["DESCRIPTION"] as? String
        header.node.author = object["CREDIT"] as? String

        // shortcut: a pass's WIDTH/HEIGHT are ignored: every buffer is the pane's size. Read them
        // when a shader needs smaller buffers. FLOAT is not needed: every buffer is 16-bit float.
        let rawPasses = (object["PASSES"] as? [[String: Any]]) ?? []
        guard rawPasses.count <= maxPasses else {
            throw ConfigError(line: 0, message: "ISF header has \(rawPasses.count) PASSES; maximum supported is \(maxPasses)")
        }
        for (index, pass) in rawPasses.enumerated() {
            let target = (pass["TARGET"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let target {
                guard isValidIdentifier(target) else {
                    throw ConfigError(line: 0, message: "ISF pass \(index + 1): invalid TARGET name '\(target)'")
                }
                if header.passes.contains(where: { $0.target == target }) {
                    throw ConfigError(line: 0, message: "ISF pass \(index + 1): TARGET \(target) is already the target of another pass")
                }
            }
            let persistent = (pass["PERSISTENT"] as? NSNumber)?.boolValue ?? ((pass["PERSISTENT"] as? String).map { $0.lowercased() == "true" } ?? false)
            header.passes.append(Pass(target: target, persistent: persistent))
        }
        // ISF 2 lists IMPORTED as { "name": { "PATH": ... } }; ISF 1 as [ { "NAME": ..., "PATH": ... } ].
        let imported: [(String?, [String: Any])] = (object["IMPORTED"] as? [String: [String: Any]])?.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
            ?? ((object["IMPORTED"] as? [[String: Any]]) ?? []).map { ($0["NAME"] as? String, $0) }
        for (name, entry) in imported {
            guard let name, let path = entry["PATH"] as? String, !path.isEmpty else {
                throw ConfigError(line: 0, message: "ISF IMPORTED \(name ?? "image") needs a NAME and a PATH")
            }
            guard isValidIdentifier(name) else {
                throw ConfigError(line: 0, message: "ISF IMPORTED '\(name)' is not a valid GLSL identifier")
            }
            header.imports.append(Import(name: name, path: path))
        }

        var seenSettingNames: Set<String> = []
        for (index, input) in ((object["INPUTS"] as? [[String: Any]]) ?? []).enumerated() {
            guard let name = input["NAME"] as? String, let type = input["TYPE"] as? String else {
                throw ConfigError(line: 0, message: "ISF input \(index + 1) needs a NAME and a TYPE")
            }
            guard isValidIdentifier(name) else {
                throw ConfigError(line: 0, message: "ISF input '\(name)' is not a valid GLSL identifier")
            }
            let setting = reserved.contains(name) ? "input_\(name)" : name
            let about = input["LABEL"] as? String ?? ""
            func number(_ key: String) -> Double? {
                guard let v = (input[key] as? NSNumber)?.doubleValue, v.isFinite else { return nil }
                return v
            }
            func numbers(_ key: String) -> [Double]? {
                guard let arr = (input[key] as? [NSNumber])?.map(\.doubleValue), arr.allSatisfy(\.isFinite) else { return nil }
                return arr
            }
            func add(_ spec: ParamSpec, _ value: ParamValue) throws {
                guard seenSettingNames.insert(spec.name).inserted else {
                    throw ConfigError(line: 0, message: "ISF duplicate input '\(spec.name)'")
                }
                var spec = spec
                spec.local = true
                header.node.settings.append(spec)
                header.node.defaults[spec.name] = value
            }
            switch type {
            case "float":
                let a = number("MIN") ?? 0, b = number("MAX") ?? max(1, (number("DEFAULT") ?? 0) * 2)
                guard a != b else { throw ConfigError(line: 0, message: "ISF input \(name): MIN and MAX must not be equal") }
                let d = number("DEFAULT") ?? min(a, b)
                let low = a < b ? a : min(a, b, d), high = a < b ? b : max(a, b, d)
                try add(ParamSpec(setting, .number(low...high), about, group: group), .float(min(max(d, low), high)))
                header.fields.append(Field(type: "float", uniform: name, settings: [setting]))
            case "bool", "event":
                try add(ParamSpec(setting, .bool, about, group: group), .bool((number("DEFAULT") ?? 0) != 0))
                header.fields.append(Field(type: "bool", uniform: name, settings: [setting]))
            case "long":
                var values: [Int] = []
                if let rawVals = numbers("VALUES") {
                    values = rawVals.compactMap { Int(finiteRounded: $0, in: Int(Int32.min)...Int(Int32.max)) }
                }
                if values.isEmpty, let lowD = number("MIN"), let highD = number("MAX"),
                   let low = Int(finiteRounded: lowD, in: Int(Int32.min)...Int(Int32.max)),
                   let high = Int(finiteRounded: highD, in: Int(Int32.min)...Int(Int32.max)),
                   low <= high {
                    let cappedHigh = min(high, low.addingReportingOverflow(1023).partialValue)
                    values = Array(low...cappedHigh)
                }
                guard !values.isEmpty else { throw ConfigError(line: 0, message: "ISF input \(name): a long needs VALUES (or MIN and MAX)") }
                var labels = (input["LABELS"] as? [String]) ?? values.map(String.init)
                if labels.count != values.count || Set(labels).count != labels.count { labels = values.map(String.init) }
                let defVal = number("DEFAULT").flatMap { Int(finiteRounded: $0, in: Int(Int32.min)...Int(Int32.max)) } ?? values[0]
                let chosen = values.firstIndex(of: defVal) ?? 0
                try add(ParamSpec(setting, .choice(labels), about, group: group), .string(labels[chosen]))
                header.fields.append(Field(type: "int", uniform: name, settings: [setting], values: values))
            case "color":
                let c = numbers("DEFAULT") ?? [1, 1, 1, 1]
                let rgb = RGBColor(r: c.count > 0 ? c[0] : 1, g: c.count > 1 ? c[1] : 1, b: c.count > 2 ? c[2] : 1, a: c.count > 3 ? c[3] : 1)
                try add(ParamSpec(setting, .color, about, group: group), .string(rgb.hex))
                header.fields.append(Field(type: "vec4", uniform: name, settings: [setting]))
            case "point2D":
                // shortcut: with no MIN/MAX the range is a 1920x1080 canvas in pixels; read the
                // pane size instead once settings can have live ranges.
                let low = numbers("MIN") ?? [0, 0], high = numbers("MAX") ?? [1920, 1080], d = numbers("DEFAULT") ?? [0, 0]
                guard low.count == 2, high.count == 2, d.count == 2, low[0] < high[0], low[1] < high[1] else {
                    throw ConfigError(line: 0, message: "ISF input \(name): point2D DEFAULT, MIN and MAX need two numbers each")
                }
                for axis in 0..<2 {
                    try add(ParamSpec(setting + (axis == 0 ? "_x" : "_y"), .number(low[axis]...high[axis]), about, group: group),
                            .float(min(max(d[axis], low[axis]), high[axis])))
                }
                header.fields.append(Field(type: "vec2", uniform: name, settings: [setting + "_x", setting + "_y"]))
            case "image":
                header.fields.append(Field(type: "sampler2D", uniform: name, settings: []))
            case "audio":
                header.audioInputs.append(name)
            case "audioFFT":
                header.audioFFTInputs.append(name)
            default:
                throw ConfigError(line: 0, message: "ISF input \(name) has unknown TYPE \(type)")
            }
        }
        return header
    }
}
