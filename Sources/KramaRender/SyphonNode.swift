import AppKit
import Foundation
import KramaCore
import Metal
@preconcurrency import Syphon

/// Description of a live Syphon server discovered on this Mac.
public struct SyphonServerInfo: Sendable, Codable, Equatable {
    public let name: String
    public let appName: String
    public let uuid: String
}

/// Queries active Syphon servers (external via `SyphonServerDirectory` + same-process local servers).
@MainActor
public enum SyphonDirectory {
    public static func servers() -> [SyphonServerInfo] {
        var result: [SyphonServerInfo] = []
        var seenUUIDs: Set<String> = []
        let rawList: [[String: Any]] = (SyphonServerDirectory.shared().servers as [[String: Any]]) + SyphonPublisher.activeDescriptions()
        for desc in rawList {
            let uuid = (desc[SyphonServerDescriptionUUIDKey] as? String) ?? ""
            if !uuid.isEmpty, !seenUUIDs.insert(uuid).inserted { continue }
            let name = (desc[SyphonServerDescriptionNameKey] as? String) ?? ""
            let app = (desc[SyphonServerDescriptionAppNameKey] as? String) ?? ""
            result.append(SyphonServerInfo(name: name, appName: app, uuid: uuid))
        }
        return result
    }

    static func match(name: String, appName: String? = nil) -> [String: Any]? {
        let rawList: [[String: Any]] = (SyphonServerDirectory.shared().servers as [[String: Any]]) + SyphonPublisher.activeDescriptions()
        let qName = name.lowercased()
        let qApp = appName?.lowercased()
        // Exact match first, then substring match, then any server if query is empty.
        return rawList.first(where: { desc in
            let sName = ((desc[SyphonServerDescriptionNameKey] as? String) ?? "").lowercased()
            let sApp = ((desc[SyphonServerDescriptionAppNameKey] as? String) ?? "").lowercased()
            if qName.isEmpty && (qApp == nil || qApp?.isEmpty == true) { return true }
            let nameOK = qName.isEmpty || sName == qName || "\(sApp):\(sName)" == qName
            let appOK = qApp == nil || qApp!.isEmpty || sApp == qApp
            return nameOK && appOK
        }) ?? rawList.first(where: { desc in
            let sName = ((desc[SyphonServerDescriptionNameKey] as? String) ?? "").lowercased()
            let sApp = ((desc[SyphonServerDescriptionAppNameKey] as? String) ?? "").lowercased()
            return !qName.isEmpty && (sName.contains(qName) || sApp.contains(qName))
        })
    }
}

/// Publishes any Metal texture to Syphon clients under a given server name.
/// Used both by `SyphonOutNode` and by the per-node `"Publish syphon"` drawer toggle.
@MainActor
public final class SyphonPublisher {
    private static var registry: [ObjectIdentifier: [String: Any]] = [:]
    private static var localServers: [String: SyphonMetalServer] = [:]
    private static var localRevisions: [String: UInt64] = [:]

    static func activeDescriptions() -> [[String: Any]] {
        Array(registry.values)
    }

    static func localFrame(forUUID uuid: String?) -> MTLTexture? {
        guard let uuid else { return nil }
        return localServers[uuid]?.newFrameImage()
    }

    static func localRevision(forUUID uuid: String?) -> UInt64 {
        guard let uuid else { return 0 }
        return localRevisions[uuid] ?? 0
    }

    public private(set) var serverName: String
    nonisolated(unsafe) private let server: SyphonMetalServer
    private let serverUUID: String?
    private let queue: MTLCommandQueue
    private var hadClients = false
    nonisolated(unsafe) private var stopped = false

    public init(name: String, context: RenderContext) {
        let server = SyphonMetalServer(name: name, device: context.device, options: nil)
        self.serverName = name
        self.server = server
        self.serverUUID = server.serverDescription[SyphonServerDescriptionUUIDKey] as? String
        self.queue = context.queue
        Self.registry[ObjectIdentifier(self)] = server.serverDescription as [String: Any]
        if let serverUUID { Self.localServers[serverUUID] = server }
    }

    deinit {
        let key = ObjectIdentifier(self)
        let srv = server
        let uuid = serverUUID
        let wasStopped = stopped
        DispatchQueue.main.async {
            Self.registry.removeValue(forKey: key)
            if let uuid {
                Self.localServers.removeValue(forKey: uuid)
                Self.localRevisions.removeValue(forKey: uuid)
            }
            if !wasStopped { srv.stop() }
        }
    }

    public var hasClients: Bool { server.hasClients }

    /// Returns `true` when Syphon client count transitions from zero to non-zero, so static
    /// panes push their current frame immediately when a client connects.
    public func consumeClientConnectedTrigger() -> Bool {
        let current = server.hasClients
        let triggered = current && !hadClients
        hadClients = current
        return triggered
    }

    public func updateName(_ newName: String) {
        guard !stopped, serverName != newName else { return }
        serverName = newName
        server.name = newName
        Self.registry[ObjectIdentifier(self)] = server.serverDescription as [String: Any]
    }

    /// Publishes `texture` into Syphon's shared IOSurface.
    /// Metal textures are top-left origin; passing `flipped: true` flips into Syphon's
    /// OpenGL-style bottom-left coordinate space so TouchDesigner / Syphon clients receive
    /// upright video.
    public func publish(texture: MTLTexture, on commandBuffer: MTLCommandBuffer? = nil) {
        guard !stopped else { return }
        let region = NSRect(x: 0, y: 0, width: texture.width, height: texture.height)
        if let commandBuffer {
            server.publishFrameTexture(texture, on: commandBuffer, imageRegion: region, flipped: true)
        } else if let cb = queue.makeCommandBuffer() {
            server.publishFrameTexture(texture, on: cb, imageRegion: region, flipped: true)
            cb.commit()
            cb.waitUntilCompleted()
        }
        if let serverUUID {
            Self.localRevisions[serverUUID, default: 0] &+= 1
        }
    }

    public func stop() {
        guard !stopped else { return }
        stopped = true
        Self.registry.removeValue(forKey: ObjectIdentifier(self))
        if let serverUUID {
            Self.localServers.removeValue(forKey: serverUUID)
            Self.localRevisions.removeValue(forKey: serverUUID)
        }
        server.stop()
    }
}

/// Pulls live GPU frames from an external (or local) Syphon server with zero CPU copy.
@MainActor
public final class SyphonInNode: CanvasNode, StatusBadgeProviding {
    public let id: NodeID
    public private(set) var targetServerName: String
    public private(set) var targetAppName: String?
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    nonisolated(unsafe) private var client: SyphonMetalClient?
    private var connectedUUID: String?
    private var seenLocalRevision: UInt64 = 0
    private var paused = false
    private var flipY = true

    private static func label(for server: SyphonServerInfo) -> String {
        if server.appName.isEmpty { return server.name.isEmpty ? "unnamed" : server.name }
        if server.name.isEmpty { return server.appName }
        return "\(server.appName): \(server.name)"
    }

    private var currentServerChoice: String {
        guard !targetServerName.isEmpty || !(targetAppName ?? "").isEmpty else { return "auto" }
        if let app = targetAppName, !app.isEmpty, !targetServerName.isEmpty { return "\(app): \(targetServerName)" }
        return targetServerName.isEmpty ? (targetAppName ?? "auto") : targetServerName
    }

    public var paramSpecs: [ParamSpec] {
        var choices = ["auto"]
        for s in SyphonDirectory.servers() {
            let label = Self.label(for: s)
            if !choices.contains(label) { choices.append(label) }
        }
        let cur = currentServerChoice
        if !choices.contains(cur) { choices.insert(cur, at: 1) }
        return [
            ParamSpec("server", .choice(choices), "Syphon server to receive frames from", group: "Syphon"),
            ParamSpec("paused", .bool, "hold the current frame", group: "Syphon"),
            ParamSpec("flip_y", .bool, "flip vertically from Syphon bottom-left coordinates into Metal", group: "Syphon"),
        ]
    }

    public var needsRender: Bool {
        guard !paused else { return false }
        if let client, client.isValid {
            let localAdvanced = SyphonPublisher.localRevision(forUUID: connectedUUID) != seenLocalRevision
            return client.hasNewFrame || localAdvanced || outputTexture == nil
        }
        return true
    }

    public init(id: NodeID, serverName: String, appName: String? = nil, context: RenderContext) {
        self.id = id
        self.targetServerName = serverName
        self.targetAppName = appName
        self.context = context
        reconnectIfNeeded()
    }

    deinit {
        let c = client
        DispatchQueue.main.async { c?.stop() }
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        switch (name, value) {
        case ("server", .string(let s)):
            if s == "auto" || s.isEmpty {
                targetServerName = ""
                targetAppName = nil
            } else if let hit = SyphonDirectory.servers().first(where: { Self.label(for: $0) == s || $0.name == s }) {
                targetServerName = hit.name
                targetAppName = hit.appName.isEmpty ? nil : hit.appName
            } else {
                targetServerName = s
                targetAppName = nil
            }
            let prev = client
            client = nil
            connectedUUID = nil
            seenLocalRevision = 0
            DispatchQueue.main.async { prev?.stop() }
            reconnectIfNeeded()
        case ("paused", .bool(let on)): paused = on
        case ("flip_y", .bool(let on)): flipY = on
        default: break
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        switch name {
        case "server": .string(currentServerChoice)
        case "paused": .bool(paused)
        case "flip_y": .bool(flipY)
        default: nil
        }
    }

    private func reconnectIfNeeded() {
        if let client, client.isValid {
            statusBadge = nil
            return
        }
        client = nil
        connectedUUID = nil
        guard let desc = SyphonDirectory.match(name: targetServerName, appName: targetAppName) else {
            let label = targetServerName.isEmpty ? (targetAppName ?? "any server") : targetServerName
            statusBadge = "waiting for Syphon: \(label)"
            return
        }
        let c = SyphonMetalClient(serverDescription: desc, device: context.device, options: nil, newFrameHandler: nil)
        if c.isValid {
            client = c
            connectedUUID = desc[SyphonServerDescriptionUUIDKey] as? String
            statusBadge = nil
        } else {
            statusBadge = "waiting for Syphon: \(targetServerName)"
        }
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard !paused else { return }
        reconnectIfNeeded()
        guard let client, client.isValid else { return }
        let raw = client.newFrameImage() ?? SyphonPublisher.localFrame(forUUID: connectedUUID)
        guard let rawFrame = raw else { return }
        seenLocalRevision = SyphonPublisher.localRevision(forUUID: connectedUUID)
        if outputTexture == nil || outputTexture?.width != rawFrame.width || outputTexture?.height != rawFrame.height {
            outputTexture = try? context.makeTarget(width: rawFrame.width, height: rawFrame.height)
        }
        if let dst = outputTexture {
            context.copyTexture(rawFrame, into: dst, flipY: flipY, on: commandBuffer)
        }
    }
}

/// Sink node that publishes its wired `"in"` texture to Syphon under a configured server name
/// while mirroring the input frame to `outputTexture` for live preview on the canvas.
@MainActor
public final class SyphonOutNode: CanvasNode, TextureInputNode, StatusBadgeProviding {
    public let id: NodeID
    public private(set) var outputTexture: MTLTexture?
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var publisher: SyphonPublisher?
    private var inputs: [String: MTLTexture] = [:]
    private var enabled = true
    private var dirty = true

    public var serverName: String { publisher?.serverName ?? "" }

    public var paramSpecs: [ParamSpec] {
        [ParamSpec("enabled", .bool, "publish frames to Syphon clients", group: "Syphon")]
    }

    public var needsRender: Bool {
        if enabled, publisher?.consumeClientConnectedTrigger() == true {
            dirty = true
        }
        return dirty || inputs["in"] !== outputTexture
    }

    public init(id: NodeID, serverName: String, context: RenderContext) {
        self.id = id
        self.context = context
        self.publisher = SyphonPublisher(name: serverName, context: context)
        if publisher == nil { statusBadge = "failed to start Syphon server" }
    }

    public func stop() {
        publisher?.stop()
        publisher = nil
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        guard textures["in"] !== inputs["in"] else { return }
        inputs = textures
        dirty = true
    }

    public func setParam(_ name: String, _ value: ParamValue) {
        if case ("enabled", .bool(let on)) = (name, value) {
            enabled = on
            dirty = true
        }
    }

    public func paramValue(_ name: String) -> ParamValue? {
        name == "enabled" ? .bool(enabled) : nil
    }

    public func setServerName(_ name: String) {
        publisher?.updateName(name)
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        dirty = false
        guard let source = inputs["in"] else {
            statusBadge = "no input connected"
            return
        }
        statusBadge = nil
        if outputTexture == nil || outputTexture?.width != source.width || outputTexture?.height != source.height {
            outputTexture = try? context.makeTarget(width: source.width, height: source.height)
        }
        if let dst = outputTexture {
            context.copyTexture(source, into: dst, flipY: false, on: commandBuffer)
        }
        if enabled {
            publisher?.publish(texture: source, on: commandBuffer)
        }
    }
}
