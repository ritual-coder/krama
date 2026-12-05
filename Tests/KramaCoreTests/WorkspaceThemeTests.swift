import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import KramaCore

@Test func studioWorkspaceFullRoundTripIncludesTransportTerminalCuesDeckAndTheme() throws {
    let ws = StudioWorkspace(
        schemaVersion: 1,
        name: "Live Show Alpha",
        activeLens: .patchbay,
        focusedNode: "ramp",
        bpm: 132.5,
        speed: 1.5,
        seconds: 18.25,
        themeState: StudioWorkspace.ThemeState(
            theme: .custom,
            foreground: RGBColor(hex: "#ABB2BF")!,
            background: RGBColor(hex: "#282C34")!,
            selection: RGBColor(hex: "#3E4451")!,
            fontFamily: "Menlo",
            fontSize: 14
        ),
        nodes: [
            StudioWorkspace.NodeEntry(
                name: "terminal1",
                kind: "terminal",
                workbenchPosition: Point2D(x: 10, y: 20),
                patchbayPosition: Point2D(x: 40, y: 60),
                terminalCwd: "/tmp/show",
                terminalScrollback: "echo \"hello\"\nline 2"
            ),
            StudioWorkspace.NodeEntry(
                name: "noise",
                kind: "noise",
                params: ["algorithm": .string("simplex"), "period": .float(0.5), "harmonics": .float(4)],
                bypassed: false,
                frozen: true,
                pinned: true,
                patchbayPosition: Point2D(x: 340, y: 60)
            ),
            StudioWorkspace.NodeEntry(
                name: "ramp",
                kind: "ramp",
                params: ["type": .string("radial"), "stops": .string("0:#000000,0.5:#FF6600,1:#FFFFFF")],
                patchbayPosition: Point2D(x: 640, y: 60)
            ),
        ],
        wires: [
            StudioWorkspace.WireEntry(from: "noise", fromPort: "out", to: "ramp", toPort: "in"),
        ],
        patches: [
            Patch(source: "/time/master/seconds", target: "/node/noise/phase", smooth: 0.05),
            Patch(source: "/sig/noise/out", target: "/node/ramp/start_color.r", range: 0.2...0.9, curve: 1.5, invert: true),
        ],
        macros: ["intensity": 0.75],
        groups: [
            StudioWorkspace.GroupEntry(name: "fx-chain", members: ["noise", "ramp"], inlineStack: true),
        ],
        cues: [
            StudioWorkspace.CueSnapshot(
                number: 1,
                name: "Intro",
                fadeSeconds: 2.0,
                targets: ["/node/ramp/phase": .float(0.5), "/node/noise/algorithm": .string("perlin")],
                deckColumn: 0,
                autoFollowSeconds: 4.0,
                followTrigger: CueFollowTrigger(address: "/time/master/seconds", op: .greaterEqual, threshold: 42.5, once: true)
            ),
        ],
        deckSlots: [
            StudioWorkspace.DeckSlotEntry(layer: 0, column: 1, path: "assets/loop.mov", name: "Loop", bpm: 128),
        ]
    )

    let toml = ws.serialize()
    #expect(toml.contains("schema_version = 1"))
    #expect(toml.contains("[workspace]"))
    #expect(toml.contains("[transport]"))
    #expect(toml.contains("[nodes.terminal]"))

    let base = URL(fileURLWithPath: "/Users/krama/Shows/alpha.studio.toml")
    let parsed = try StudioWorkspace(toml: toml, baseURL: base)
    #expect(parsed.schemaVersion == 1)
    #expect(parsed.name == "Live Show Alpha")
    #expect(parsed.activeLens == .patchbay)
    #expect(parsed.focusedNode == "ramp")
    #expect(abs(parsed.bpm - 132.5) < 1e-6)
    #expect(abs(parsed.speed - 1.5) < 1e-6)
    #expect(abs(parsed.seconds - 18.25) < 1e-6)
    #expect(parsed.themeState?.theme == .custom)
    #expect(parsed.themeState?.background?.hex == "#282C34")
    #expect(parsed.nodes.count == 3)

    let term = try #require(parsed.nodes.first(where: { $0.name == "terminal1" }))
    #expect(term.terminalCwd == "/tmp/show")
    #expect(term.terminalScrollback == "echo \"hello\"\nline 2")
    #expect(term.workbenchPosition == Point2D(x: 10, y: 20))
    #expect(term.patchbayPosition == Point2D(x: 40, y: 60))

    let noise = try #require(parsed.nodes.first(where: { $0.name == "noise" }))
    #expect(noise.frozen == true)
    #expect(noise.pinned == true)

    #expect(parsed.wires == ws.wires)
    #expect(parsed.patches.count == 2)
    #expect(parsed.macros["intensity"] == 0.75)
    #expect(parsed.groups.first?.members == ["noise", "ramp"])
    #expect(parsed.groups.first?.inlineStack == true)
    #expect(parsed.cues.count == 1)
    #expect(parsed.cues[0].targets["/node/noise/algorithm"] == .string("perlin"))
    #expect(parsed.cues[0].followTrigger == CueFollowTrigger(address: "/time/master/seconds", op: .greaterEqual, threshold: 42.5, once: true))
    #expect(parsed.deckSlots.first?.path == "/Users/krama/Shows/assets/loop.mov")
}

@Test func starterTemplatesRoundTripAndGhosttyThemeParses() throws {
    for kind in StudioWorkspace.TemplateKind.allCases {
        let tmpl = StudioWorkspace.template(kind)
        let reparsed = try StudioWorkspace(toml: tmpl.serialize())
        #expect(reparsed.nodes.count == tmpl.nodes.count)
        #expect(reparsed.wires.count == tmpl.wires.count)
        #expect(reparsed.name == tmpl.name)
    }

    let ghosttyConfig = """
    # Tokyo Night Night
    background = 1a1b26
    foreground = "#c0caf5"
    selection-background = #33467c
    palette = 0=#15161e
    palette = 4=#7aa2f7
    font-family = JetBrains Mono
    font-size = 13.5
    """
    let parsed = try GhosttyThemeEngine.parse(ghosttyConfig, name: "Tokyo Night")
    #expect(parsed.background.hex == "#1A1B26")
    #expect(parsed.foreground.hex == "#C0CAF5")
    #expect(parsed.selection.hex == "#33467C")
    #expect(parsed.fontFamily == "JetBrains Mono")
    #expect(parsed.fontSize == 13.5)
    #expect(parsed.palette[4]?.hex == "#7AA2F7")

    let term = parsed.applied(to: KramaConfig.Terminal())
    #expect(term.background.hex == "#1A1B26")
    #expect(term.fontFamily == "JetBrains Mono")
}

@Test func moodboardOperationsColorSamplingBoardRefsAndWorkspaceRoundTrip() throws {
    var board = MoodboardState()
    let maybeSwatch = board.addSwatch(hex: "#FF5500", title: "Neon Orange", x: 500, y: 500)
    let swatch = try #require(maybeSwatch)
    let note = board.addNote(title: "Look", text: "Cyber gradient", x: 10, y: 10)
    var media = board.addMedia(path: "/tmp/ref/still.png", x: 90, y: 90, isVideo: false)
    media.palette = ["#112233", "#FF5500"]
    if let idx = board.items.firstIndex(where: { $0.id == media.id }) {
        board.items[idx] = media
    }

    // 2-color CGImage dominant color sampling (left half red, right half cyan)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil,
        width: 32,
        height: 16,
        bitsPerComponent: 8,
        bytesPerRow: 32 * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(red: 1.0, green: 0.0, blue: 0.0, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    ctx.setFillColor(red: 0.0, green: 1.0, blue: 1.0, alpha: 1.0)
    ctx.fill(CGRect(x: 16, y: 0, width: 16, height: 16))
    let cgImage = try #require(ctx.makeImage())
    let sampled = MoodboardState.sampleDominantColors(from: cgImage, maxColors: 4)
    #expect(sampled.count >= 2)
    #expect(sampled.contains(where: { $0.hasPrefix("#F") && $0.hasSuffix("0000") || $0 == "#FF0000" || $0.hasPrefix("#F8") }))
    #expect(sampled.contains(where: { $0 == "#00FFFF" || $0.hasSuffix("F8F8") || $0.hasPrefix("#00F") }))

    // Grouping, auto-arrange, and ungrouping
    let maybeGroup = board.groupItems(named: "Ref", queries: [swatch.id, note.id])
    let group = try #require(maybeGroup)
    #expect(group.name == "Ref")
    #expect(board.items.filter { $0.groupName == "Ref" }.count == 2)

    board.autoArrange(columns: 2, spacing: 20)
    let arrangedNote = try #require(board.items.first(where: { $0.id == note.id }))
    let arrangedSwatch = try #require(board.items.first(where: { $0.id == swatch.id }))
    #expect(arrangedNote.x != arrangedSwatch.x || arrangedNote.y != arrangedSwatch.y)
    #expect(board.ungroup(named: "Ref") == true)
    #expect(board.groups.isEmpty)

    // @board and @board:<title> expansion
    let expandedTitle = expandAgentReferences("match @board:Neon Orange", selected: nil) { token in
        token.hasPrefix("board:") ? board.describeReference(token) : nil
    }
    #expect(expandedTitle.contains("#FF5500"))

    let expandedAll = expandAgentReferences("review @board palette", selected: nil) { token in
        token.hasPrefix("board:") ? board.describeReference(token) : nil
    }
    #expect(expandedAll.contains("Cyber gradient"))
    #expect(expandedAll.contains("#112233"))

    // Workspace round-trip persistence with activeLens == .board, groups, items, and palettes
    board.panX = 120
    board.panY = -45
    board.zoom = 1.25
    _ = board.groupItems(named: "Hero", queries: ["Look", "Neon Orange"])
    let ws = StudioWorkspace(
        schemaVersion: 1,
        name: "Board Show",
        activeLens: .board,
        moodboard: board
    )
    let toml = ws.serialize()
    #expect(toml.contains("[board]"))
    #expect(toml.contains("[[board_groups]]"))
    #expect(toml.contains("[[board_items]]"))

    let parsed = try StudioWorkspace(toml: toml)
    #expect(parsed.activeLens == .board)
    #expect(abs(parsed.moodboard.panX - 120) < 1e-6)
    #expect(abs(parsed.moodboard.panY - (-45)) < 1e-6)
    #expect(abs(parsed.moodboard.zoom - 1.25) < 1e-6)
    #expect(parsed.moodboard.groups.count == 1)
    #expect(parsed.moodboard.items.count == 3)
    let reparsedMedia = try #require(parsed.moodboard.items.first(where: { $0.kind == .image }))
    #expect(reparsedMedia.palette == ["#112233", "#FF5500"])
}

@Test func moodboardSupportsShadersMarkdownPdfAndTextFiles() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-board-files-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let shaderURL = dir.appendingPathComponent("glow.glsl")
    let mdURL = dir.appendingPathComponent("brief.md")
    let txtURL = dir.appendingPathComponent("cues.txt")
    let pdfURL = dir.appendingPathComponent("stage.pdf")
    try "vec4 effect() { return vec4(1.0); }".write(to: shaderURL, atomically: true, encoding: .utf8)
    try "# Show Brief\nNeon cyber wash".write(to: mdURL, atomically: true, encoding: .utf8)
    try "Cue 1: black -> strobe".write(to: txtURL, atomically: true, encoding: .utf8)
    try Data("%PDF-1.4\n".utf8).write(to: pdfURL)

    var board = MoodboardState()
    let sItem = board.addMedia(path: shaderURL.path)
    let mItem = board.addMedia(path: mdURL.path)
    let tItem = board.addMedia(path: txtURL.path)
    let pItem = board.addMedia(path: pdfURL.path)

    #expect(sItem.kind == .shader)
    #expect(mItem.kind == .markdown)
    #expect(tItem.kind == .text)
    #expect(pItem.kind == .pdf)

    let shaderRef = board.describeReference("board:glow.glsl")
    #expect(shaderRef?.contains("kind=shader") == true)
    #expect(shaderRef?.contains("vec4 effect()") == true)

    let ws = StudioWorkspace(name: "Files Board", activeLens: .board, moodboard: board)
    let reparsed = try StudioWorkspace(toml: ws.serialize())
    #expect(reparsed.moodboard.items.map(\.kind) == [.shader, .markdown, .text, .pdf])
}

@Test func cursorAnchoredScrollZoomPreservesWorldPointAndClampsBounds() throws {
    let cursor = Point2D(x: 420, y: 260)
    let startPan = Point2D(x: 40, y: -20)
    let startZoom = 1.0
    let worldBefore = Point2D(x: (cursor.x - startPan.x) / startZoom, y: (cursor.y - startPan.y) / startZoom)

    let zoomedIn = try #require(CanvasZoomMath.cursorAnchoredScrollZoom(
        currentZoom: startZoom,
        currentPan: startPan,
        cursorInCanvas: cursor,
        scrollingDeltaY: 2.0,
        hasPreciseDeltas: false,
        minZoom: 0.25,
        maxZoom: 3.0
    ))
    #expect(zoomedIn.zoom > startZoom)
    let worldAfter = Point2D(x: (cursor.x - zoomedIn.pan.x) / zoomedIn.zoom, y: (cursor.y - zoomedIn.pan.y) / zoomedIn.zoom)
    #expect(abs(worldAfter.x - worldBefore.x) < 1e-6)
    #expect(abs(worldAfter.y - worldBefore.y) < 1e-6)

    // Clamps cleanly at minZoom when scrolling down
    let atMin = CanvasZoomMath.cursorAnchoredScrollZoom(
        currentZoom: 0.5,
        currentPan: .init(x: 0, y: 0),
        cursorInCanvas: cursor,
        scrollingDeltaY: -10.0,
        hasPreciseDeltas: false,
        minZoom: 0.5,
        maxZoom: 1.8
    )
    #expect(atMin == nil)
}

@Test func vaultIndexes10000FilesWithFuzzyColorBPMDuplicatesTagsAndAgentRefs() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("krama-vault-\(UUID().uuidString)")
    let support = root.appendingPathComponent("support", isDirectory: true)
    let library = root.appendingPathComponent("library", isDirectory: true)
    try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // Create 10,000 tiny shader/text/audio/workspace assets across 20 subfolders
    for folderIdx in 0..<20 {
        let sub = library.appendingPathComponent("pack_\(folderIdx)", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        for fileIdx in 0..<500 {
            let n = folderIdx * 500 + fileIdx
            let ext = (n % 3 == 0) ? "glsl" : ((n % 3 == 1) ? "txt" : "wav")
            let name = n == 4242 ? "cyber_pulse_128bpm.glsl" : "asset_\(n).\(ext)"
            let fileURL = sub.appendingPathComponent(name)
            FileManager.default.createFile(atPath: fileURL.path, contents: Data("/* cyber */\n".utf8))
        }
    }

    // Add an image with calibrated orange color and a duplicate file
    let imgURL = library.appendingPathComponent("orange_ref.png")
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
        space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(red: 1.0, green: 0.33, blue: 0.0, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    let cgImg = try #require(ctx.makeImage())
    let maybeDest = CGImageDestinationCreateWithURL(imgURL as CFURL, "public.png" as CFString, 1, nil)
    let dest = try #require(maybeDest)
    CGImageDestinationAddImage(dest, cgImg, nil)
    #expect(CGImageDestinationFinalize(dest))

    let dupA = library.appendingPathComponent("dup_a.glsl")
    let dupB = library.appendingPathComponent("dup_b.glsl")
    let dupBytes = Data("void mainImage(out vec4 c, in vec2 p) { c = vec4(0.25, 0.5, 0.75, 1.0); }\n".utf8)
    try dupBytes.write(to: dupA)
    try dupBytes.write(to: dupB)

    var store = VaultStore(supportDirectory: support)
    let stats = store.reindex(folders: [library.path], enrichInlineLimit: 32)
    #expect(stats.total == 10003)

    // Register image explicitly so its palette is extracted even when enrichInlineLimit was spent
    let regImg = store.registerFile(at: imgURL.path, folder: library.path, tags: ["hero", "warm"])
    #expect(!regImg.palette.isEmpty)

    // Search latency across 10,000+ indexed items must be interactive (< 250ms)
    let searchT0 = CFAbsoluteTimeGetCurrent()
    let bpmHits = store.search(VaultQuery(text: "cybpls bpm:128", smartFolder: .shaders), limit: 10)
    let searchMs = (CFAbsoluteTimeGetCurrent() - searchT0) * 1000.0
    print("Vault benchmark: indexed \(stats.total) files in \(String(format: "%.1f", stats.elapsedMs)) ms, fuzzy+BPM search in \(String(format: "%.2f", searchMs)) ms")
    #expect(bpmHits.contains(where: { $0.fileName == "cyber_pulse_128bpm.glsl" && $0.bpm == 128 }))
    #expect(searchMs < 250.0)

    // Color & tag search
    let colorHits = store.search(VaultQuery(text: "color:#FF5500 #hero"))
    #expect(colorHits.contains(where: { $0.fileName == "orange_ref.png" }))

    // Duplicate detection on content collisions
    let dupGroups = store.detectDuplicates()
    #expect(dupGroups.contains(where: { $0.assets.map(\.fileName).contains("dup_a.glsl") && $0.assets.map(\.fileName).contains("dup_b.glsl") }))

    // Save and reload disk index under support/vault-index.json
    _ = store.setTags(["neon", "cyber"], matching: "cyber_pulse_128bpm.glsl")
    try store.save()
    var reloaded = VaultStore(supportDirectory: support)
    reloaded.load()
    #expect(reloaded.manifest.assets.count == store.manifest.assets.count)
    #expect(reloaded.asset(matching: "cyber_pulse_128bpm.glsl")?.tags == ["cyber", "neon"])

    // @vault and @vault:<query> prompt expansion
    let expanded = expandAgentReferences("use @vault:cyber_pulse_128bpm.glsl and @vault", selected: nil) { tok in
        tok.hasPrefix("vault:") ? reloaded.describeReference(tok) : nil
    }
    #expect(expanded.contains("cyber_pulse_128bpm.glsl"))
    #expect(expanded.contains("bpm=128.0"))
    #expect(expanded.contains("Vault("))

    // KramaConfig [vault] folders persistence
    var cfg = KramaConfig()
    cfg.vaultFolders = [library.path, "/tmp/shows"]
    let reparsedCfg = try KramaConfig(toml: cfg.tomlText)
    #expect(reparsedCfg.vaultFolders == cfg.vaultFolders)
}

@Test func moodboardEmbeddingConnectorsRampStopsAndWindowConfigRoundTrip() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("krama-embed-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    let noteFile = tmpDir.appendingPathComponent("ref.txt")
    try "Mood reference text".write(to: noteFile, atomically: true, encoding: .utf8)

    var board = MoodboardState()
    let a = board.addMedia(path: noteFile.path)
    let maybeB = board.addSwatch(hex: "#FF5500", title: "Sunset")
    let b = try #require(maybeB)
    let maybeConn = board.connect(from: a.id, to: b.id, label: "palette", colorHex: "#FF5500")
    let conn = try #require(maybeConn)
    #expect(board.connectors.count == 1)

    // Link serialization keeps file compact without base64 blob
    let ws = StudioWorkspace(name: "Portal", activeLens: .board, moodboard: board)
    let linkedTOML = ws.serialize(embedBoardAssets: false)
    #expect(!linkedTOML.contains("embedded_data"))
    #expect(linkedTOML.contains("[[board_connectors]]"))

    // Embedded serialization restores missing file on disk cleanly
    let embeddedTOML = ws.serialize(embedBoardAssets: true)
    #expect(embeddedTOML.contains("embedded_data"))
    try FileManager.default.removeItem(at: noteFile)
    let loaded = try StudioWorkspace(toml: embeddedTOML)
    let materialized = try #require(loaded.moodboard.items.first(where: { $0.id == a.id }))
    let restoredPath = try #require(materialized.filePath)
    #expect(FileManager.default.fileExists(atPath: restoredPath))
    #expect((try? String(contentsOfFile: restoredPath, encoding: .utf8)) == "Mood reference text")
    try? FileManager.default.removeItem(atPath: restoredPath)
    #expect(loaded.moodboard.connectors.first?.id == conn.id)

    // Deleting an item cascades to remove its connectors
    var mutableLoaded = loaded.moodboard
    #expect(mutableLoaded.remove(matching: a.id) == true)
    #expect(mutableLoaded.connectors.isEmpty)

    // Palette -> Ramp stops conversion
    let stops = try #require(MoodboardState.rampStopsString(fromPalette: ["#112233", "#FF5500", "#FFFFFF"]))
    #expect(stops == "0:#112233,0.5:#FF5500,1:#FFFFFF")

    // Window & embedding config persistence
    var cfg = KramaConfig()
    cfg.boardAssetMode = "embed"
    cfg.compactMode = true
    cfg.boardAlwaysOnTop = false
    cfg.boardBorderless = true
    cfg.windowAlwaysOnTop = true
    cfg.windowBorderless = true
    let reparsed = try KramaConfig(toml: cfg.tomlText)
    #expect(reparsed.boardAssetMode == "embed")
    #expect(reparsed.compactMode == true)
    #expect(reparsed.boardAlwaysOnTop == false)
    #expect(reparsed.boardBorderless == true)
    #expect(reparsed.windowAlwaysOnTop == true)
    #expect(reparsed.windowBorderless == true)
}

@Test func moodboardEmbeddedAssetMaterializationBlocksPathTraversal() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("krama-mb-sec-\(UUID().uuidString)", isDirectory: true)
    let destDir = root.appendingPathComponent("embedded", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let payload = Data("safe-bytes".utf8).base64EncodedString()
    var board = MoodboardState()
    board.items = [
        MoodboardItem(
            id: "../../../../../escape-launch-agent",
            kind: .image,
            title: "Evil ID + Evil Ext",
            filePath: nil,
            embeddedBase64: payload,
            embeddedMimeExtension: "plist/../../evil"
        ),
        MoodboardItem(
            id: "../sibling/escape",
            kind: .image,
            title: "Evil ID + Valid Ext",
            filePath: nil,
            embeddedBase64: payload,
            embeddedMimeExtension: "png"
        ),
    ]

    board.materializeEmbeddedAssetsIfNeeded(into: destDir)

    let stdBase = destDir.standardizedFileURL.path
    let prefix = stdBase.hasSuffix("/") ? stdBase : stdBase + "/"

    let p0 = try #require(board.items[0].filePath)
    let u0 = URL(fileURLWithPath: p0).standardizedFileURL
    #expect(u0.path.hasPrefix(prefix))
    #expect(u0.pathExtension == "bin")
    #expect(FileManager.default.fileExists(atPath: u0.path))
    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("escape-launch-agent.plist").path))

    let p1 = try #require(board.items[1].filePath)
    let u1 = URL(fileURLWithPath: p1).standardizedFileURL
    #expect(u1.path.hasPrefix(prefix))
    #expect(u1.pathExtension == "png")
    #expect(FileManager.default.fileExists(atPath: u1.path))

    // Re-materializing the same embedded asset reuses the content-addressed SHA256 file (no temp pileup)
    var boardAgain = MoodboardState()
    boardAgain.items = [
        MoodboardItem(
            id: "reopened-copy",
            kind: .image,
            title: "Reopened",
            filePath: nil,
            embeddedBase64: payload,
            embeddedMimeExtension: "png"
        ),
    ]
    boardAgain.materializeEmbeddedAssetsIfNeeded(into: destDir)
    #expect(boardAgain.items[0].filePath == p1)
    let filesInDest = try FileManager.default.contentsOfDirectory(atPath: destDir.path)
    #expect(filesInDest.count == 2)
}

@Test func vaultBackgroundReindexPreservesConcurrentTagAndBPMEdits() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("krama-vault-race-\(UUID().uuidString)", isDirectory: true)
    let support = root.appendingPathComponent("support", isDirectory: true)
    let folder = root.appendingPathComponent("clips", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let clipA = folder.appendingPathComponent("intro.fs")
    let clipB = folder.appendingPathComponent("outro.fs")
    try "void main() {}".write(to: clipA, atomically: true, encoding: .utf8)

    var liveStore = VaultStore(supportDirectory: support)
    _ = liveStore.reindex(folders: [folder.path])
    try liveStore.save()

    // Background reindex starts from a snapshot copy before user edits
    var backgroundCopy = liveStore

    // New file arrives on disk and background scan finishes once
    try "void main() { /* b */ }".write(to: clipB, atomically: true, encoding: .utf8)
    _ = backgroundCopy.reindex(folders: [folder.path])
    _ = backgroundCopy.detectDuplicates()

    // Meanwhile on MainActor, user tags & sets BPM on intro.fs AND takes a screen capture
    let editedOpt = liveStore.setTags(["hero", "live"], matching: "intro.fs")
    let edited = try #require(editedOpt)
    _ = liveStore.setBPM(128, matching: edited.id)
    try FileManager.default.createDirectory(at: liveStore.capturesDirectory, withIntermediateDirectories: true)
    let capURL = liveStore.capturesDirectory.appendingPathComponent("capture-midscan.png")
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: capURL)
    _ = liveStore.registerFile(at: capURL.path, folder: liveStore.capturesDirectory.path, tags: ["capture"])
    try liveStore.save()

    // Merge live edits directly into the finished background scan (no full rescan!) and save
    backgroundCopy.mergeLiveEdits(from: liveStore)
    liveStore = backgroundCopy
    try liveStore.save()

    // Verify memory AND reloaded disk manifest keep the tag, BPM, mid-scan capture, AND newly scanned clip
    var reloaded = VaultStore(supportDirectory: support)
    reloaded.load()
    let introReloaded = try #require(reloaded.asset(matching: "intro.fs"))
    #expect(introReloaded.tags == ["hero", "live"])
    #expect(introReloaded.bpm == 128)
    #expect(reloaded.asset(matching: "outro.fs") != nil)
    #expect(reloaded.asset(matching: "capture-midscan.png") != nil)
}
