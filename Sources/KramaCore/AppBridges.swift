import Foundation

/// Phase 10 Config-Driven App Bridges (`KRAMA_SPEC.md` §10, Phase 10 item 5 — excluding ComfyUI).
///
/// Every app bridge is pure declarative configuration pairing a **control protocol**
/// (`mcp`, `oscQuery`, `openAPI`, or `osc`) with a **texture route** (`syphon`, `ndi`, `screenCapture`, or `imageNode`).
/// No app-specific bridge code is needed: the Schema Compiler compiles each bridge's control schema directly into
/// Krama CLI commands, Inspector controls, Bus targets, and Agent tools.
public struct AppBridgeConfig: Sendable, Codable, Equatable, Identifiable {
    public enum ControlKind: String, CaseIterable, Sendable, Codable {
        case mcpStdio = "mcp-stdio"
        case mcpHTTP = "mcp-http"
        case oscQuery = "oscquery"
        case openAPI = "openapi"
        case osc = "osc"
    }

    public enum TextureRoute: String, CaseIterable, Sendable, Codable {
        case syphon = "Syphon"
        case ndi = "NDI"
        case screenCapture = "ScreenCaptureKit"
        case imageNode = "ImageNode"
        case none = "None"
    }

    public var id: String
    public var displayName: String
    public var controlKind: ControlKind
    /// Endpoint URL (OSCQuery, OpenAPI, MCP HTTP) or `host:port` (OSC).
    public var endpoint: String
    /// Optional stdio command & args when `controlKind == .mcpStdio`.
    public var command: String?
    public var args: [String]
    /// Paired texture pipeline (Syphon / NDI / ScreenCaptureKit / ImageNode).
    public var textureRoute: TextureRoute
    /// Optional app window/Syphon name hint for one-click texture pairing.
    public var textureTargetHint: String?
    /// Optional watched file exchange extension (e.g. `.3dm`, `.usd`, `.glb`).
    public var fileExchange: String?
    /// Human notes explaining prerequisites or capabilities.
    public var notes: String
    public var enabled: Bool

    public init(
        id: String,
        displayName: String,
        controlKind: ControlKind,
        endpoint: String,
        command: String? = nil,
        args: [String] = [],
        textureRoute: TextureRoute,
        textureTargetHint: String? = nil,
        fileExchange: String? = nil,
        notes: String = "",
        enabled: Bool = true
    ) {
        self.id = id
        self.displayName = displayName
        self.controlKind = controlKind
        self.endpoint = endpoint
        self.command = command
        self.args = args
        self.textureRoute = textureRoute
        self.textureTargetHint = textureTargetHint
        self.fileExchange = fileExchange
        self.notes = notes
        self.enabled = enabled
    }
}

public enum AppBridgePresets {
    /// Built-in declarative bridge presets from `KRAMA_SPEC.md` §10 (excluding ComfyUI).
    public static let all: [AppBridgeConfig] = [
        AppBridgeConfig(
            id: "td",
            displayName: "TouchDesigner",
            controlKind: .osc,
            endpoint: "127.0.0.1:9001",
            textureRoute: .syphon,
            textureTargetHint: "TouchDesigner",
            notes: "Native OSC (`OSC In CHOP` on 9001 / `OSC Out CHOP` -> 9000) + two-way Syphon. Pass an http:// URL to use OSCQuery/TD MCP instead."
        ),
        AppBridgeConfig(
            id: "rhino",
            displayName: "Rhino 3D",
            controlKind: .mcpHTTP,
            endpoint: "http://127.0.0.1:1999/mcp",
            textureRoute: .screenCapture,
            textureTargetHint: "Rhinoceros",
            fileExchange: ".3dm",
            notes: "Rhino MCP plugin + ScreenCaptureKit + live `.3dm` reload; Grasshopper sliders compile to descriptors."
        ),
        AppBridgeConfig(
            id: "blender",
            displayName: "Blender",
            controlKind: .mcpStdio,
            endpoint: "",
            command: "uvx",
            args: ["blender-mcp"],
            textureRoute: .screenCapture,
            textureTargetHint: "Blender",
            fileExchange: ".usdc",
            notes: "Blender MCP + ScreenCaptureKit + USD scene exchange; renders arrive as ImageNodes."
        ),
        AppBridgeConfig(
            id: "godot",
            displayName: "Godot Engine",
            controlKind: .mcpStdio,
            endpoint: "",
            command: "bunx",
            args: ["-y", "godot-mcp"],
            textureRoute: .syphon,
            textureTargetHint: "Godot",
            fileExchange: ".glb",
            notes: "Godot MCP / OSC control + Syphon / ScreenCaptureKit + glTF 2.0 scene exchange."
        ),
        AppBridgeConfig(
            id: "unreal",
            displayName: "Unreal Engine",
            controlKind: .openAPI,
            endpoint: "http://127.0.0.1:30010",
            textureRoute: .ndi,
            textureTargetHint: "Unreal",
            notes: "Unreal Remote Control OpenAPI REST spec + NDI video I/O."
        ),
        AppBridgeConfig(
            id: "unity",
            displayName: "Unity",
            controlKind: .osc,
            endpoint: "127.0.0.1:9000",
            textureRoute: .syphon,
            textureTargetHint: "Unity",
            notes: "OSC parameter bus + Syphon / NDI textures."
        ),
        AppBridgeConfig(
            id: "figma",
            displayName: "Figma",
            controlKind: .mcpHTTP,
            endpoint: "http://127.0.0.1:3845/mcp",
            textureRoute: .imageNode,
            textureTargetHint: "Figma",
            notes: "Figma MCP server + exported frames imported as ImageNodes."
        ),
    ]

    public static func preset(id: String) -> AppBridgeConfig? {
        all.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }
}

/// Persists user-configured bridges in `~/Library/Application Support/Krama/bridges.json`.
public final class AppBridgeStore: @unchecked Sendable {
    public let storeURL: URL
    public private(set) var bridges: [AppBridgeConfig] = []

    public init(storeURL: URL? = nil) {
        if let storeURL {
            self.storeURL = storeURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support", isDirectory: true)
            self.storeURL = appSupport
                .appendingPathComponent("Krama", isDirectory: true)
                .appendingPathComponent("bridges.json")
        }
        load()
    }

    public func load() {
        guard let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([AppBridgeConfig].self, from: data) else { return }
        bridges = decoded
    }

    public func save() {
        try? FileManager.default.createDirectory(at: storeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(bridges) {
            try? data.write(to: storeURL, options: .atomic)
        }
    }

    public func upsert(_ config: AppBridgeConfig) {
        bridges.removeAll { $0.id.caseInsensitiveCompare(config.id) == .orderedSame }
        bridges.append(config)
        bridges.sort { $0.id < $1.id }
        save()
    }

    @discardableResult
    public func remove(id: String) -> Bool {
        let before = bridges.count
        bridges.removeAll { $0.id.caseInsensitiveCompare(id) == .orderedSame }
        if bridges.count != before { save(); return true }
        return false
    }

    public func bridge(id: String) -> AppBridgeConfig? {
        bridges.first { $0.id.caseInsensitiveCompare(id) == .orderedSame }
    }
}
