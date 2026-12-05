import Foundation

/// Full `.studio.toml` workspace persistence (KRAMA_SPEC.md Phase 8.1):
/// saves and restores nodes, per-lens coordinates, wires, parameter bus patches, macros,
/// groups, cues, master transport state, theme, and terminal working directories + scrollback.
public struct StudioWorkspace: Sendable, Equatable {
    public struct NodeEntry: Sendable, Equatable {
        public var name: String
        public var kind: String
        public var params: [String: ParamValue] = [:]
        public var bypassed: Bool = false
        public var frozen: Bool = false
        public var pinned: Bool = false
        public var exposedParams: [String] = []
        public var workbenchPosition: Point2D? = nil
        public var patchbayPosition: Point2D? = nil
        public var pdSource: String? = nil
        public var terminalCwd: String? = nil
        public var terminalScrollback: String? = nil

        public init(name: String, kind: String, params: [String: ParamValue] = [:],
                    bypassed: Bool = false, frozen: Bool = false, pinned: Bool = false,
                    exposedParams: [String] = [],
                    workbenchPosition: Point2D? = nil, patchbayPosition: Point2D? = nil,
                    pdSource: String? = nil, terminalCwd: String? = nil, terminalScrollback: String? = nil) {
            self.name = name
            self.kind = kind
            self.params = params
            self.bypassed = bypassed
            self.frozen = frozen
            self.pinned = pinned
            self.exposedParams = exposedParams
            self.workbenchPosition = workbenchPosition
            self.patchbayPosition = patchbayPosition
            self.pdSource = pdSource
            self.terminalCwd = terminalCwd
            self.terminalScrollback = terminalScrollback
        }
    }

    public struct WireEntry: Sendable, Equatable {
        public var from: String
        public var fromPort: String
        public var to: String
        public var toPort: String

        public init(from: String, fromPort: String = "out", to: String, toPort: String = "in") {
            self.from = from
            self.fromPort = fromPort
            self.to = to
            self.toPort = toPort
        }
    }

    public struct GroupEntry: Sendable, Equatable {
        public var name: String
        public var members: [String]
        public var inlineStack: Bool

        public init(name: String, members: [String], inlineStack: Bool = false) {
            self.name = name
            self.members = members
            self.inlineStack = inlineStack
        }
    }

    public struct CueSnapshot: Sendable, Equatable {
        public var number: Int
        public var name: String
        public var fadeSeconds: Double
        public var targets: [String: ParamValue]
        public var deckColumn: Int?
        public var autoFollowSeconds: Double?
        public var followTrigger: CueFollowTrigger?

        public init(number: Int, name: String, fadeSeconds: Double = 1.0,
                    targets: [String: ParamValue] = [:], deckColumn: Int? = nil,
                    autoFollowSeconds: Double? = nil, followTrigger: CueFollowTrigger? = nil) {
            self.number = max(1, number)
            self.name = name
            self.fadeSeconds = max(0, fadeSeconds)
            self.targets = targets
            self.deckColumn = deckColumn
            self.autoFollowSeconds = autoFollowSeconds
            self.followTrigger = followTrigger
        }
    }

    public struct DeckSlotEntry: Sendable, Equatable {
        public var layer: Int
        public var column: Int
        public var path: String
        public var name: String?
        public var bpm: Double?

        public init(layer: Int, column: Int, path: String, name: String? = nil, bpm: Double? = nil) {
            self.layer = layer
            self.column = column
            self.path = path
            self.name = name
            self.bpm = bpm
        }
    }

    public struct ThemeState: Sendable, Equatable {
        public var theme: Theme = .krama
        public var foreground: RGBColor? = nil
        public var background: RGBColor? = nil
        public var selection: RGBColor? = nil
        public var fontFamily: String? = nil
        public var fontSize: Double? = nil

        public init(theme: Theme = .krama, foreground: RGBColor? = nil, background: RGBColor? = nil,
                    selection: RGBColor? = nil, fontFamily: String? = nil, fontSize: Double? = nil) {
            self.theme = theme
            self.foreground = foreground
            self.background = background
            self.selection = selection
            self.fontFamily = fontFamily
            self.fontSize = fontSize
        }
    }

    public var schemaVersion: Int = 1
    public var name: String = "Workspace"
    public var activeLens: KramaLens = .patchbay
    public var focusedNode: String? = nil
    public var bpm: Double = 120.0
    public var speed: Double = 1.0
    public var seconds: Double = 0.0
    public var themeState: ThemeState? = nil
    public var nodes: [NodeEntry] = []
    public var wires: [WireEntry] = []
    public var patches: [Patch] = []
    public var macros: [String: Double] = [:]
    public var groups: [GroupEntry] = []
    public var cues: [CueSnapshot] = []
    public var deckSlots: [DeckSlotEntry] = []
    public var moodboard: MoodboardState = MoodboardState()
    public var timeline: TimelineState = TimelineState()

    public init(schemaVersion: Int = 1, name: String = "Workspace", activeLens: KramaLens = .patchbay,
                focusedNode: String? = nil, bpm: Double = 120.0, speed: Double = 1.0, seconds: Double = 0.0,
                themeState: ThemeState? = nil, nodes: [NodeEntry] = [], wires: [WireEntry] = [],
                patches: [Patch] = [], macros: [String: Double] = [:], groups: [GroupEntry] = [],
                cues: [CueSnapshot] = [], deckSlots: [DeckSlotEntry] = [],
                moodboard: MoodboardState = MoodboardState(),
                timeline: TimelineState = TimelineState()) {
        self.schemaVersion = schemaVersion
        self.name = name
        self.activeLens = activeLens
        self.focusedNode = focusedNode
        self.bpm = bpm
        self.speed = speed
        self.seconds = seconds
        self.themeState = themeState
        self.nodes = nodes
        self.wires = wires
        self.patches = patches
        self.macros = macros
        self.groups = groups
        self.cues = cues
        self.deckSlots = deckSlots
        self.moodboard = moodboard
        self.timeline = timeline
    }

    // MARK: Serialization

    public func serialize(embedBoardAssets: Bool = false) -> String {
        var out: [String] = []
        out.append("schema_version = \(schemaVersion)")
        out.append("")
        out.append("[workspace]")
        out.append("name = \(Self.tomlString(name))")
        out.append("active_lens = \(Self.tomlString(activeLens.rawValue))")
        if let focusedNode, !focusedNode.isEmpty {
            out.append("focused_node = \(Self.tomlString(focusedNode))")
        }
        out.append("")
        out.append("[transport]")
        out.append("bpm = \(Self.formatNum(bpm))")
        out.append("speed = \(Self.formatNum(speed))")
        out.append("seconds = \(Self.formatNum(seconds))")
        out.append("")

        if let ts = themeState {
            out.append("[theme]")
            out.append("name = \(Self.tomlString(ts.theme.rawValue))")
            if let fg = ts.foreground { out.append("foreground = \(Self.tomlString(fg.hex))") }
            if let bg = ts.background { out.append("background = \(Self.tomlString(bg.hex))") }
            if let sel = ts.selection { out.append("selection = \(Self.tomlString(sel.hex))") }
            if let ff = ts.fontFamily, !ff.isEmpty { out.append("font_family = \(Self.tomlString(ff))") }
            if let fs = ts.fontSize { out.append("font_size = \(Self.formatNum(fs))") }
            out.append("")
        }

        for node in nodes.sorted(by: { $0.name < $1.name }) {
            out.append("[[nodes]]")
            out.append("name = \(Self.tomlString(node.name))")
            out.append("kind = \(Self.tomlString(node.kind))")
            if node.bypassed { out.append("bypassed = true") }
            if node.frozen { out.append("frozen = true") }
            if node.pinned { out.append("pinned = true") }
            if !node.exposedParams.isEmpty {
                out.append("exposed_params = [\(node.exposedParams.map(Self.tomlString).joined(separator: ", "))]")
            }

            let sortedParams = node.params.sorted { $0.key < $1.key }
            if !sortedParams.isEmpty {
                out.append("[nodes.params]")
                for (k, v) in sortedParams {
                    out.append("\(Self.tomlKey(k)) = \(Self.tomlParam(v))")
                }
            }
            if let wp = node.workbenchPosition {
                out.append("[nodes.workbench_pos]")
                out.append("x = \(Self.formatNum(wp.x))")
                out.append("y = \(Self.formatNum(wp.y))")
            }
            if let pp = node.patchbayPosition {
                out.append("[nodes.patchbay_pos]")
                out.append("x = \(Self.formatNum(pp.x))")
                out.append("y = \(Self.formatNum(pp.y))")
            }
            if let pd = node.pdSource, !pd.isEmpty {
                out.append("[nodes.pd]")
                out.append("source = \(Self.tomlString(pd))")
            }
            if node.terminalCwd != nil || node.terminalScrollback != nil {
                out.append("[nodes.terminal]")
                if let cwd = node.terminalCwd { out.append("cwd = \(Self.tomlString(cwd))") }
                if let sb = node.terminalScrollback, !sb.isEmpty {
                    out.append("scrollback = \(Self.tomlString(sb))")
                }
            }
            out.append("")
        }

        for w in wires.sorted(by: { ($0.from, $0.fromPort, $0.to, $0.toPort) < ($1.from, $1.fromPort, $1.to, $1.toPort) }) {
            out.append("[[wires]]")
            out.append("from = \(Self.tomlString(w.from))")
            out.append("from_port = \(Self.tomlString(w.fromPort))")
            out.append("to = \(Self.tomlString(w.to))")
            out.append("to_port = \(Self.tomlString(w.toPort))")
            out.append("")
        }

        for p in patches.sorted(by: { ($0.target, $0.source) < ($1.target, $1.source) }) {
            out.append("[[patches]]")
            out.append("source = \(Self.tomlString(p.source))")
            out.append("target = \(Self.tomlString(p.target))")
            if let r = p.range {
                out.append("range_low = \(Self.formatNum(r.lowerBound))")
                out.append("range_high = \(Self.formatNum(r.upperBound))")
            }
            if p.curve != 1 { out.append("curve = \(Self.formatNum(p.curve))") }
            if p.smooth != 0 { out.append("smooth = \(Self.formatNum(p.smooth))") }
            if p.invert { out.append("invert = true") }
            if p.spring != 0 { out.append("spring = \(Self.formatNum(p.spring))") }
            if p.quantize >= 2 { out.append("quantize = \(p.quantize)") }
            if p.hold != 0 { out.append("hold = \(Self.formatNum(p.hold))") }
            out.append("")
        }

        if !macros.isEmpty {
            out.append("[macros]")
            for k in macros.keys.sorted() {
                out.append("\(Self.tomlKey(k)) = \(Self.formatNum(macros[k] ?? 0))")
            }
            out.append("")
        }

        for g in groups.sorted(by: { $0.name < $1.name }) {
            out.append("[[groups]]")
            out.append("name = \(Self.tomlString(g.name))")
            out.append("members = [\(g.members.sorted().map(Self.tomlString).joined(separator: ", "))]")
            out.append("inline_stack = \(g.inlineStack ? "true" : "false")")
            out.append("")
        }

        for c in cues.sorted(by: { $0.number < $1.number }) {
            out.append("[[cues]]")
            out.append("number = \(c.number)")
            out.append("name = \(Self.tomlString(c.name))")
            out.append("fade = \(Self.formatNum(c.fadeSeconds))")
            if let dc = c.deckColumn { out.append("deck_column = \(dc)") }
            if let af = c.autoFollowSeconds { out.append("auto_follow = \(Self.formatNum(af))") }
            if let trig = c.followTrigger {
                out.append("[cues.follow_trigger]")
                out.append("address = \(Self.tomlString(trig.address))")
                out.append("op = \(Self.tomlString(trig.op.rawValue))")
                out.append("threshold = \(Self.formatNum(trig.threshold))")
                out.append("once = \(trig.once ? "true" : "false")")
            }
            if !c.targets.isEmpty {
                out.append("[cues.targets]")
                for k in c.targets.keys.sorted() {
                    if let val = c.targets[k] {
                        out.append("\(Self.tomlKey(k)) = \(Self.tomlParam(val))")
                    }
                }
            }
            out.append("")
        }

        for s in deckSlots.sorted(by: { ($0.layer, $0.column) < ($1.layer, $1.column) }) {
            out.append("[[deck_slots]]")
            out.append("layer = \(s.layer)")
            out.append("column = \(s.column)")
            out.append("path = \(Self.tomlString(s.path))")
            if let n = s.name { out.append("name = \(Self.tomlString(n))") }
            if let b = s.bpm { out.append("bpm = \(Self.formatNum(b))") }
            out.append("")
        }

        if !moodboard.items.isEmpty || !moodboard.groups.isEmpty || !moodboard.connectors.isEmpty || moodboard.panX != 0 || moodboard.panY != 0 || moodboard.zoom != 1.0 {
            out.append("[board]")
            out.append("pan_x = \(Self.formatNum(moodboard.panX))")
            out.append("pan_y = \(Self.formatNum(moodboard.panY))")
            out.append("zoom = \(Self.formatNum(moodboard.zoom))")
            out.append("")
        }
        for bg in moodboard.groups.sorted(by: { $0.name < $1.name }) {
            out.append("[[board_groups]]")
            out.append("name = \(Self.tomlString(bg.name))")
            out.append("color = \(Self.tomlString(bg.colorHex))")
            out.append("x = \(Self.formatNum(bg.x))")
            out.append("y = \(Self.formatNum(bg.y))")
            out.append("width = \(Self.formatNum(bg.width))")
            out.append("height = \(Self.formatNum(bg.height))")
            out.append("")
        }
        for item in moodboard.items {
            out.append("[[board_items]]")
            out.append("id = \(Self.tomlString(item.id))")
            out.append("kind = \(Self.tomlString(item.kind.rawValue))")
            out.append("title = \(Self.tomlString(item.title))")
            if let p = item.filePath { out.append("file = \(Self.tomlString(p))") }
            if let c = item.colorHex { out.append("color = \(Self.tomlString(c))") }
            if let t = item.noteText { out.append("note = \(Self.tomlString(t))") }
            out.append("x = \(Self.formatNum(item.x))")
            out.append("y = \(Self.formatNum(item.y))")
            out.append("width = \(Self.formatNum(item.width))")
            out.append("height = \(Self.formatNum(item.height))")
            if let g = item.groupName { out.append("group = \(Self.tomlString(g))") }
            if !item.palette.isEmpty {
                out.append("palette = [\(item.palette.map(Self.tomlString).joined(separator: ", "))]")
            }
            if embedBoardAssets {
                let b64 = item.embeddedBase64 ?? item.filePath.flatMap { path -> String? in
                    let fileURL = URL(fileURLWithPath: path)
                    guard let rv = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                          rv.isRegularFile == true,
                          let sz = rv.fileSize, sz <= 15 * 1024 * 1024,
                          let data = try? Data(contentsOf: fileURL),
                          data.count <= 15 * 1024 * 1024 else { return nil }
                    return data.base64EncodedString()
                }
                let ext = item.embeddedMimeExtension ?? item.filePath.map { URL(fileURLWithPath: $0).pathExtension.lowercased() }
                if let b64 {
                    if let ext, !ext.isEmpty { out.append("embedded_ext = \(Self.tomlString(ext))") }
                    out.append("embedded_data = \(Self.tomlString(b64))")
                }
            }
            out.append("")
        }
        for conn in moodboard.connectors {
            out.append("[[board_connectors]]")
            out.append("id = \(Self.tomlString(conn.id))")
            out.append("from = \(Self.tomlString(conn.fromID))")
            out.append("to = \(Self.tomlString(conn.toID))")
            if let label = conn.label, !label.isEmpty { out.append("label = \(Self.tomlString(label))") }
            out.append("color = \(Self.tomlString(conn.colorHex))")
            out.append("")
        }
        if !timeline.tracks.isEmpty || !timeline.triggers.isEmpty || timeline.duration != 32.0 {
            var persisted = timeline
            persisted.isPlaying = false
            persisted.waitingTriggerID = nil
            persisted.waitingElapsed = 0
            persisted.lastBusSamples = [:]
            if let encoded = try? JSONEncoder().encode(persisted) {
                out.append("[timeline]")
                out.append("duration = \(Self.formatNum(persisted.duration))")
                out.append("loop = \(persisted.loop ? "true" : "false")")
                out.append("speed = \(Self.formatNum(persisted.speed))")
                out.append("data_b64 = \(Self.tomlString(encoded.base64EncodedString()))")
                out.append("")
            }
        }

        return out.joined(separator: "\n")
    }

    // MARK: Parser

    private enum ParsedVal {
        case string(String)
        case number(Double, isInt: Bool)
        case bool(Bool)
        case array([String])

        var stringValue: String? {
            if case .string(let s) = self { return s }
            return nil
        }
        var numberValue: Double? {
            if case .number(let n, _) = self { return n }
            return nil
        }
        var boolValue: Bool? {
            if case .bool(let b) = self { return b }
            return nil
        }
        var stringArrayValue: [String]? {
            if case .array(let a) = self { return a }
            return nil
        }
        var paramValue: ParamValue {
            switch self {
            case .string(let s): .string(s)
            case .number(let n, let isInt): isInt ? .float(n) : .float(n)
            case .bool(let b): .bool(b)
            case .array(let a): .string(a.joined(separator: ","))
            }
        }
    }

    public init(toml text: String, baseURL: URL? = nil) throws {
        self.init()
        var currentSection = ""
        var currentSubtable: String? = nil

        var activeNode: NodeEntry? = nil
        var activeWire: WireEntry? = nil
        var activePatch: (source: String, target: String, low: Double?, high: Double?, curve: Double, smooth: Double, invert: Bool, spring: Double, quantize: Int, hold: Double)? = nil
        var activeGroup: GroupEntry? = nil
        var activeCue: CueSnapshot? = nil
        var activeDeckSlot: DeckSlotEntry? = nil
        var activeBoardItem: MoodboardItem? = nil
        var activeBoardGroup: MoodboardGroup? = nil
        var activeBoardConnector: MoodboardConnector? = nil

        var seenBoardItemIDs: Set<String> = []
        func flushActive() {
            if let n = activeNode { nodes.append(n); activeNode = nil }
            if let w = activeWire { wires.append(w); activeWire = nil }
            if let p = activePatch, !p.source.isEmpty, !p.target.isEmpty {
                let range: ClosedRange<Double>? = {
                    guard let lo = p.low, let hi = p.high, lo != hi, (hi - lo).isFinite else { return nil }
                    return ClosedRange.finiteOrdered(lo, hi)
                }()
                patches.append(Patch(source: p.source, target: p.target, range: range, curve: p.curve, smooth: p.smooth,
                                     invert: p.invert, spring: p.spring, quantize: p.quantize, hold: p.hold))
                activePatch = nil
            }
            if let g = activeGroup { groups.append(g); activeGroup = nil }
            if let c = activeCue { cues.append(c); activeCue = nil }
            if let d = activeDeckSlot, !d.path.isEmpty { deckSlots.append(d); activeDeckSlot = nil }
            if var bi = activeBoardItem {
                if !seenBoardItemIDs.insert(bi.id).inserted {
                    bi.id = UUID().uuidString
                    seenBoardItemIDs.insert(bi.id)
                }
                moodboard.items.append(bi)
                activeBoardItem = nil
            }
            if let bg = activeBoardGroup, !bg.name.isEmpty { moodboard.groups.append(bg); activeBoardGroup = nil }
            if let bc = activeBoardConnector, !bc.fromID.isEmpty, !bc.toID.isEmpty { moodboard.connectors.append(bc); activeBoardConnector = nil }
        }

        func resolveFileIfRelative(_ path: String) -> String {
            guard let baseURL, !path.isEmpty, !path.hasPrefix("/"), !path.hasPrefix("~") else { return path }
            return baseURL.deletingLastPathComponent().appendingPathComponent(path).standardizedFileURL.path
        }

        let normalizedText = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        for (index, rawLine) in normalizedText.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let lineNum = index + 1
            let line = Self.stripComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if line.hasPrefix("[[") {
                guard line.hasSuffix("]]"), line.count > 4 else {
                    throw ConfigError(line: lineNum, message: "malformed array table header")
                }
                flushActive()
                currentSection = String(line.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespaces)
                currentSubtable = nil
                switch currentSection {
                case "nodes": activeNode = NodeEntry(name: "", kind: "")
                case "wires": activeWire = WireEntry(from: "", to: "")
                case "patches": activePatch = ("", "", nil, nil, 1, 0, false, 0, 0, 0)
                case "groups": activeGroup = GroupEntry(name: "", members: [])
                case "cues": activeCue = CueSnapshot(number: cues.count + 1, name: "Cue \(cues.count + 1)")
                case "deck_slots": activeDeckSlot = DeckSlotEntry(layer: 0, column: 0, path: "")
                case "board_items": activeBoardItem = MoodboardItem(kind: .note, title: "Note")
                case "board_groups": activeBoardGroup = MoodboardGroup(name: "")
                case "board_connectors": activeBoardConnector = MoodboardConnector(fromID: "", toID: "")
                default: break
                }
                continue
            }

            if line.hasPrefix("[") {
                guard line.hasSuffix("]"), line.count > 2 else {
                    throw ConfigError(line: lineNum, message: "malformed section header")
                }
                let header = String(line.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
                if header.hasPrefix("nodes.") && activeNode != nil {
                    currentSubtable = String(header.dropFirst("nodes.".count))
                } else if header.hasPrefix("cues.") && activeCue != nil {
                    currentSubtable = String(header.dropFirst("cues.".count))
                } else {
                    flushActive()
                    currentSection = header
                    currentSubtable = nil
                    if header == "theme" && themeState == nil { themeState = ThemeState() }
                }
                continue
            }

            guard let eq = line.firstIndex(of: "=") else {
                throw ConfigError(line: lineNum, message: "expected key = value")
            }
            let rawKey = String(line[..<eq]).trimmingCharacters(in: .whitespaces)
            let key = Self.unquoteKey(rawKey)
            let rawVal = String(line[line.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            let parsed = try Self.parseValue(rawVal, line: lineNum)

            if currentSection == "", key == "schema_version", let v = parsed.numberValue, let iv = Int(exactly: v.rounded()) {
                schemaVersion = iv
                continue
            }

            switch (currentSection, currentSubtable) {
            case ("workspace", nil):
                if key == "name", let s = parsed.stringValue { name = s }
                else if key == "active_lens", let s = parsed.stringValue, let l = KramaLens(rawValue: s) { activeLens = l }
                else if key == "focused_node", let s = parsed.stringValue { focusedNode = s }
            case ("transport", nil):
                if key == "bpm", let n = parsed.numberValue { bpm = min(max(n, 20), 300) }
                else if key == "speed", let n = parsed.numberValue { speed = min(max(n, -8), 8) }
                else if key == "seconds", let n = parsed.numberValue { seconds = max(0, n) }
            case ("timeline", nil):
                if key == "data_b64", let s = parsed.stringValue,
                   let data = Data(base64Encoded: s),
                   let decoded = try? JSONDecoder().decode(TimelineState.self, from: data) {
                    timeline = decoded
                } else if key == "duration", let n = parsed.numberValue {
                    timeline.duration = max(1, n)
                } else if key == "loop", let b = parsed.boolValue {
                    timeline.loop = b
                } else if key == "speed", let n = parsed.numberValue {
                    timeline.speed = min(max(n, 0.05), 8.0)
                }
            case ("theme", nil):
                if themeState == nil { themeState = ThemeState() }
                if key == "name", let s = parsed.stringValue, let th = Theme(rawValue: s.lowercased()) {
                    themeState?.theme = th
                } else if key == "foreground", let s = parsed.stringValue { themeState?.foreground = RGBColor(hex: s) }
                else if key == "background", let s = parsed.stringValue { themeState?.background = RGBColor(hex: s) }
                else if key == "selection", let s = parsed.stringValue { themeState?.selection = RGBColor(hex: s) }
                else if key == "font_family", let s = parsed.stringValue { themeState?.fontFamily = s }
                else if key == "font_size", let n = parsed.numberValue { themeState?.fontSize = n }
            case ("nodes", nil):
                guard activeNode != nil else { break }
                if key == "name", let s = parsed.stringValue { activeNode?.name = s }
                else if key == "kind", let s = parsed.stringValue { activeNode?.kind = s }
                else if key == "bypassed", let b = parsed.boolValue { activeNode?.bypassed = b }
                else if key == "frozen", let b = parsed.boolValue { activeNode?.frozen = b }
                else if key == "pinned", let b = parsed.boolValue { activeNode?.pinned = b }
                else if key == "exposed_params", let arr = parsed.stringArrayValue { activeNode?.exposedParams = arr }
            case ("nodes", "params"):
                var pv = parsed.paramValue
                if key == "file", case .string(let path) = pv {
                    pv = .string(resolveFileIfRelative(path))
                }
                activeNode?.params[key] = pv
            case ("nodes", "workbench_pos"):
                var pt = activeNode?.workbenchPosition ?? Point2D(x: 0, y: 0)
                if key == "x", let n = parsed.numberValue { pt.x = n }
                else if key == "y", let n = parsed.numberValue { pt.y = n }
                activeNode?.workbenchPosition = pt
            case ("nodes", "patchbay_pos"):
                var pt = activeNode?.patchbayPosition ?? Point2D(x: 0, y: 0)
                if key == "x", let n = parsed.numberValue { pt.x = n }
                else if key == "y", let n = parsed.numberValue { pt.y = n }
                activeNode?.patchbayPosition = pt
            case ("nodes", "pd"):
                if key == "source", let s = parsed.stringValue { activeNode?.pdSource = s }
            case ("nodes", "terminal"):
                if key == "cwd", let s = parsed.stringValue { activeNode?.terminalCwd = s }
                else if key == "scrollback", let s = parsed.stringValue { activeNode?.terminalScrollback = s }
            case ("wires", nil):
                if key == "from", let s = parsed.stringValue { activeWire?.from = s }
                else if key == "from_port", let s = parsed.stringValue { activeWire?.fromPort = s }
                else if key == "to", let s = parsed.stringValue { activeWire?.to = s }
                else if key == "to_port", let s = parsed.stringValue { activeWire?.toPort = s }
            case ("patches", nil):
                if key == "source", let s = parsed.stringValue { activePatch?.source = s }
                else if key == "target", let s = parsed.stringValue { activePatch?.target = s }
                else if key == "range_low", let n = parsed.numberValue { activePatch?.low = n }
                else if key == "range_high", let n = parsed.numberValue { activePatch?.high = n }
                else if key == "curve", let n = parsed.numberValue { activePatch?.curve = n }
                else if key == "smooth", let n = parsed.numberValue { activePatch?.smooth = n }
                else if key == "invert", let b = parsed.boolValue { activePatch?.invert = b }
                else if key == "spring", let n = parsed.numberValue { activePatch?.spring = n }
                else if key == "quantize", let n = parsed.numberValue, n.isFinite {
                    activePatch?.quantize = Int(min(max(n.rounded(), 0), 1024))
                }
                else if key == "hold", let n = parsed.numberValue { activePatch?.hold = n }
            case ("macros", nil):
                if let n = parsed.numberValue { macros[key] = min(max(n, 0), 1) }
            case ("groups", nil):
                if key == "name", let s = parsed.stringValue { activeGroup?.name = s }
                else if key == "members", case .array(let arr) = parsed { activeGroup?.members = arr }
                else if key == "inline_stack", let b = parsed.boolValue { activeGroup?.inlineStack = b }
            case ("cues", nil):
                if key == "number", let n = parsed.numberValue, let iv = Int(exactly: n.rounded()) { activeCue?.number = max(1, iv) }
                else if key == "name", let s = parsed.stringValue { activeCue?.name = s }
                else if key == "fade", let n = parsed.numberValue { activeCue?.fadeSeconds = max(0, n) }
                else if key == "deck_column", let n = parsed.numberValue, let iv = Int(exactly: n.rounded()) { activeCue?.deckColumn = max(0, iv) }
                else if key == "auto_follow", let n = parsed.numberValue { activeCue?.autoFollowSeconds = max(0, n) }
            case ("cues", "follow_trigger"):
                var trig = activeCue?.followTrigger ?? CueFollowTrigger(address: "")
                if key == "address", let s = parsed.stringValue { trig.address = s }
                else if key == "op", let s = parsed.stringValue, let op = CueFollowOp(rawValue: s) ?? CueFollowOp.from(name: s) { trig.op = op }
                else if key == "threshold", let n = parsed.numberValue { trig.threshold = n }
                else if key == "once", let b = parsed.boolValue { trig.once = b }
                activeCue?.followTrigger = trig
            case ("cues", "targets"):
                activeCue?.targets[key] = parsed.paramValue
            case ("deck_slots", nil):
                if key == "layer", let n = parsed.numberValue, let iv = Int(exactly: n.rounded()) { activeDeckSlot?.layer = max(0, iv) }
                else if key == "column", let n = parsed.numberValue, let iv = Int(exactly: n.rounded()) { activeDeckSlot?.column = max(0, iv) }
                else if key == "path", let s = parsed.stringValue { activeDeckSlot?.path = resolveFileIfRelative(s) }
                else if key == "name", let s = parsed.stringValue { activeDeckSlot?.name = s }
                else if key == "bpm", let n = parsed.numberValue { activeDeckSlot?.bpm = n }
            case ("board", nil):
                if key == "pan_x", let n = parsed.numberValue { moodboard.panX = n }
                else if key == "pan_y", let n = parsed.numberValue { moodboard.panY = n }
                else if key == "zoom", let n = parsed.numberValue { moodboard.zoom = max(0.25, min(3.0, n)) }
            case ("board_groups", nil):
                if key == "name", let s = parsed.stringValue { activeBoardGroup?.name = s }
                else if key == "color", let s = parsed.stringValue { activeBoardGroup?.colorHex = s }
                else if key == "x", let n = parsed.numberValue { activeBoardGroup?.x = n }
                else if key == "y", let n = parsed.numberValue { activeBoardGroup?.y = n }
                else if key == "width", let n = parsed.numberValue { activeBoardGroup?.width = max(120, n) }
                else if key == "height", let n = parsed.numberValue { activeBoardGroup?.height = max(100, n) }
            case ("board_items", nil):
                if key == "id", let s = parsed.stringValue { activeBoardItem?.id = s }
                else if key == "kind", let s = parsed.stringValue, let k = MoodboardItem.Kind(rawValue: s) { activeBoardItem?.kind = k }
                else if key == "title", let s = parsed.stringValue { activeBoardItem?.title = s }
                else if key == "file", let s = parsed.stringValue { activeBoardItem?.filePath = resolveFileIfRelative(s) }
                else if key == "color", let s = parsed.stringValue { activeBoardItem?.colorHex = s }
                else if key == "note", let s = parsed.stringValue { activeBoardItem?.noteText = s }
                else if key == "x", let n = parsed.numberValue { activeBoardItem?.x = n }
                else if key == "y", let n = parsed.numberValue { activeBoardItem?.y = n }
                else if key == "width", let n = parsed.numberValue { activeBoardItem?.width = max(80, n) }
                else if key == "height", let n = parsed.numberValue { activeBoardItem?.height = max(60, n) }
                else if key == "group", let s = parsed.stringValue { activeBoardItem?.groupName = s }
                else if key == "palette", case .array(let arr) = parsed { activeBoardItem?.palette = arr }
                else if key == "embedded_ext", let s = parsed.stringValue { activeBoardItem?.embeddedMimeExtension = s }
                else if key == "embedded_data", let s = parsed.stringValue { activeBoardItem?.embeddedBase64 = s }
            case ("board_connectors", nil):
                if key == "id", let s = parsed.stringValue { activeBoardConnector?.id = s }
                else if key == "from", let s = parsed.stringValue { activeBoardConnector?.fromID = s }
                else if key == "to", let s = parsed.stringValue { activeBoardConnector?.toID = s }
                else if key == "label", let s = parsed.stringValue { activeBoardConnector?.label = s }
                else if key == "color", let s = parsed.stringValue { activeBoardConnector?.colorHex = s }
            default:
                break
            }
        }
        flushActive()
        moodboard.materializeEmbeddedAssetsIfNeeded()
    }

    // MARK: Built-In Starter Templates

    public enum TemplateKind: String, CaseIterable, Sendable {
        case blank
        case shaderLab = "shader-lab"
        case liveVJ = "live-vj"
        case projection

        public var summary: String {
            switch self {
            case .blank: "Clean workspace with a shell terminal"
            case .shaderLab: "Time -> Noise -> Ramp -> Output procedural studio"
            case .liveVJ: "Mix compositor + Noise + Ramp + LFO + Time -> Output"
            case .projection: "Projection mapping Surface + Noise -> Ramp -> Output"
            }
        }
    }

    public static func template(_ kind: TemplateKind) -> StudioWorkspace {
        switch kind {
        case .blank:
            return StudioWorkspace(
                name: "Blank Workspace",
                activeLens: .workbench,
                nodes: [
                    NodeEntry(name: "terminal", kind: "terminal",
                              patchbayPosition: Point2D(x: 40, y: 40))
                ]
            )
        case .shaderLab:
            return StudioWorkspace(
                name: "Shader Lab",
                activeLens: .patchbay,
                focusedNode: "ramp",
                nodes: [
                    NodeEntry(name: "time", kind: "time",
                              params: ["mode": .string("seconds"), "speed": .float(0.35), "offset": .float(0), "paused": .bool(false)],
                              patchbayPosition: Point2D(x: 40, y: 80)),
                    NodeEntry(name: "noise", kind: "noise",
                              params: ["algorithm": .string("simplex"), "dimension": .string("2D"), "period": .float(0.6), "harmonics": .float(4)],
                              patchbayPosition: Point2D(x: 340, y: 80)),
                    NodeEntry(name: "ramp", kind: "ramp",
                              params: ["stops": .string("0:#0B1021,0.5:#2979FF,1:#FF6B35"), "interpolation": .string("smooth")],
                              patchbayPosition: Point2D(x: 640, y: 80)),
                    NodeEntry(name: "output:window", kind: "output",
                              params: ["target": .string("window"), "enabled": .bool(true)],
                              patchbayPosition: Point2D(x: 940, y: 80)),
                ],
                wires: [
                    WireEntry(from: "time", fromPort: "out", to: "noise", toPort: "phase"),
                    WireEntry(from: "noise", fromPort: "out", to: "ramp", toPort: "in"),
                    WireEntry(from: "ramp", fromPort: "out", to: "output:window", toPort: "in"),
                ]
            )
        case .liveVJ:
            return StudioWorkspace(
                name: "Live VJ",
                activeLens: .patchbay,
                focusedNode: "mix",
                nodes: [
                    NodeEntry(name: "time", kind: "time",
                              params: ["mode": .string("seconds"), "speed": .float(0.25), "offset": .float(0), "paused": .bool(false)],
                              patchbayPosition: Point2D(x: 40, y: 60)),
                    NodeEntry(name: "lfo", kind: "lfo",
                              params: ["shape": .string("sine"), "rate": .float(0.5), "amp": .float(1), "offset": .float(0)],
                              patchbayPosition: Point2D(x: 40, y: 260)),
                    NodeEntry(name: "noise", kind: "noise",
                              params: ["algorithm": .string("cellular"), "dimension": .string("2D"), "period": .float(0.45), "harmonics": .float(3)],
                              patchbayPosition: Point2D(x: 340, y: 60)),
                    NodeEntry(name: "ramp", kind: "ramp",
                              params: ["type": .string("radial"), "stops": .string("0:#000000,0.6:#FF2E93,1:#00F0FF")],
                              patchbayPosition: Point2D(x: 340, y: 260)),
                    NodeEntry(name: "mix", kind: "mix",
                              params: ["layers": .int(4)],
                              patchbayPosition: Point2D(x: 660, y: 150)),
                    NodeEntry(name: "output:window", kind: "output",
                              params: ["target": .string("window"), "enabled": .bool(true)],
                              patchbayPosition: Point2D(x: 960, y: 150)),
                ],
                wires: [
                    WireEntry(from: "time", fromPort: "out", to: "noise", toPort: "phase"),
                    WireEntry(from: "noise", fromPort: "out", to: "mix", toPort: "layer1"),
                    WireEntry(from: "ramp", fromPort: "out", to: "mix", toPort: "preview"),
                    WireEntry(from: "mix", fromPort: "out", to: "output:window", toPort: "in"),
                ],
                patches: [
                    Patch(source: "/sig/lfo/out", target: "/node/mix/crossfade")
                ]
            )
        case .projection:
            return StudioWorkspace(
                name: "Projection Stage",
                activeLens: .patchbay,
                focusedNode: "surface",
                nodes: [
                    NodeEntry(name: "time", kind: "time",
                              params: ["mode": .string("seconds"), "speed": .float(0.3), "offset": .float(0), "paused": .bool(false)],
                              patchbayPosition: Point2D(x: 40, y: 80)),
                    NodeEntry(name: "noise", kind: "noise",
                              params: ["algorithm": .string("simplex"), "dimension": .string("2D"), "period": .float(0.5)],
                              patchbayPosition: Point2D(x: 320, y: 80)),
                    NodeEntry(name: "ramp", kind: "ramp",
                              params: ["stops": .string("0:#120824,0.5:#7B2CBF,1:#00F5D4")],
                              patchbayPosition: Point2D(x: 600, y: 80)),
                    NodeEntry(name: "surface", kind: "surface",
                              patchbayPosition: Point2D(x: 880, y: 80)),
                    NodeEntry(name: "output:window", kind: "output",
                              params: ["target": .string("window"), "enabled": .bool(true)],
                              patchbayPosition: Point2D(x: 1160, y: 80)),
                ],
                wires: [
                    WireEntry(from: "time", fromPort: "out", to: "noise", toPort: "phase"),
                    WireEntry(from: "noise", fromPort: "out", to: "ramp", toPort: "in"),
                    WireEntry(from: "ramp", fromPort: "out", to: "surface", toPort: "slice1"),
                    WireEntry(from: "surface", fromPort: "out", to: "output:window", toPort: "in"),
                ]
            )
        }
    }

    // MARK: TOML Helpers

    private static func tomlKey(_ k: String) -> String {
        !k.isEmpty && k.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" }) ? k : tomlString(k)
    }

    private static func unquoteKey(_ k: String) -> String {
        if k.count >= 2, k.hasPrefix("\""), k.hasSuffix("\"") {
            return unescapeString(String(k.dropFirst().dropLast()))
        }
        return k
    }

    private static func tomlString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\t", with: "\\t")
        return "\"\(escaped)\""
    }

    private static func unescapeString(_ s: String) -> String {
        var out = ""
        var iter = s.makeIterator()
        while let ch = iter.next() {
            if ch == "\\", let esc = iter.next() {
                switch esc {
                case "n": out.append("\n")
                case "r": out.append("\r")
                case "t": out.append("\t")
                case "\\": out.append("\\")
                case "\"": out.append("\"")
                default: out.append(esc)
                }
            } else {
                out.append(ch)
            }
        }
        return out
    }

    private static func tomlParam(_ v: ParamValue) -> String {
        switch v {
        case .float(let d): formatNum(d)
        case .int(let i): "\(i)"
        case .bool(let b): b ? "true" : "false"
        case .string(let s): tomlString(s)
        }
    }

    private static func formatNum(_ v: Double) -> String {
        guard v.isFinite else { return "0.0" }
        if v == v.rounded() && abs(v) < 1e9 { return String(format: "%.1f", v) }
        return String(v)
    }

    private static func stripComment(_ line: String) -> String {
        var inString = false
        var escaped = false
        for (i, ch) in zip(line.indices, line) {
            if escaped { escaped = false; continue }
            if ch == "\\" && inString { escaped = true; continue }
            if ch == "\"" { inString.toggle() }
            if ch == "#" && !inString { return String(line[..<i]) }
        }
        return line
    }

    private static func parseValue(_ raw: String, line: Int) throws -> ParsedVal {
        if raw.count >= 2, raw.hasPrefix("\""), raw.hasSuffix("\"") {
            return .string(unescapeString(String(raw.dropFirst().dropLast())))
        }
        if raw == "true" || raw == "false" {
            return .bool(raw == "true")
        }
        if raw.hasPrefix("[") && raw.hasSuffix("]") {
            let inner = String(raw.dropFirst().dropLast()).trimmingCharacters(in: .whitespaces)
            guard !inner.isEmpty else { return .array([]) }
            var items: [String] = []
            var cur = ""
            var inStr = false
            var esc = false
            for ch in inner {
                if esc { cur.append(ch); esc = false; continue }
                if ch == "\\" && inStr { cur.append(ch); esc = true; continue }
                if ch == "\"" { inStr.toggle(); cur.append(ch); continue }
                if ch == "," && !inStr {
                    let t = cur.trimmingCharacters(in: .whitespaces)
                    if t.hasPrefix("\""), t.hasSuffix("\""), t.count >= 2 {
                        items.append(unescapeString(String(t.dropFirst().dropLast())))
                    } else if !t.isEmpty {
                        items.append(t)
                    }
                    cur = ""
                } else {
                    cur.append(ch)
                }
            }
            let tail = cur.trimmingCharacters(in: .whitespaces)
            if tail.hasPrefix("\""), tail.hasSuffix("\""), tail.count >= 2 {
                items.append(unescapeString(String(tail.dropFirst().dropLast())))
            } else if !tail.isEmpty {
                items.append(tail)
            }
            return .array(items)
        }
        if !raw.contains("."), let i = Int(raw) {
            return .number(Double(i), isInt: true)
        }
        if let n = Double(raw) {
            return .number(n, isInt: false)
        }
        throw ConfigError(line: line, message: "cannot parse TOML value '\(raw)'")
    }

    public static let maxAutomaticBackups = 20

    /// Prunes automatic `autosave-*.studio.toml` backups in `directory`, keeping only the newest `keepNewest`.
    @discardableResult
    public static func pruneAutomaticBackups(in directory: URL, keepNewest limit: Int = maxAutomaticBackups) -> Int {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        let backups = entries.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix("autosave-") && name.hasSuffix(".studio.toml")
        }
        let clampedLimit = max(0, limit)
        guard backups.count > clampedLimit else { return 0 }
        let sorted = backups.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if da != db { return da > db }
            return a.lastPathComponent > b.lastPathComponent
        }
        var removed = 0
        for stale in sorted.dropFirst(clampedLimit) {
            if (try? fm.removeItem(at: stale)) != nil {
                removed += 1
            }
        }
        return removed
    }
}
