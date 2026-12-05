import Foundation
import KramaCore
import Metal

/// Reusable sub-graph / inline modifier stack node (`GroupNode`, Phase 7.1).
/// Holds references to its member nodes and forwards the designated output texture cleanly
/// so a collapsed group acts like a single node in the main Patchbay.
@MainActor
public final class GroupNode: CanvasNode, TextureInputNode, StatusBadgeProviding {
    public let id: NodeID
    public var groupName: String
    public var memberIDs: [NodeID]
    public var inlineStack: Bool
    public private(set) var outputTexture: MTLTexture?
    public private(set) var needsRender = true
    public private(set) var statusBadge: String?

    private let context: RenderContext
    private var upstreamInput: MTLTexture?
    private var memberTailTexture: MTLTexture?

    public init(id: NodeID, name: String, memberIDs: [NodeID], inlineStack: Bool = false, context: RenderContext) {
        self.id = id
        self.groupName = name
        self.memberIDs = memberIDs
        self.inlineStack = inlineStack
        self.context = context
    }

    public func setInputs(_ textures: [String: MTLTexture]) {
        upstreamInput = textures["in"] ?? textures.values.first
        needsRender = true
    }

    public func setMemberOutput(_ texture: MTLTexture?) {
        memberTailTexture = texture
        needsRender = true
    }

    public func render(_ commandBuffer: MTLCommandBuffer) {
        guard needsRender else { return }
        needsRender = false
        let chosen = memberTailTexture ?? upstreamInput
        guard let src = chosen else {
            statusBadge = memberIDs.isEmpty ? "empty group" : nil
            return
        }
        statusBadge = nil
        if outputTexture == nil || outputTexture!.width != src.width || outputTexture!.height != src.height {
            outputTexture = try? context.makeTarget(width: src.width, height: src.height)
        }
        guard let target = outputTexture else { return }
        context.copyTexture(src, into: target, on: commandBuffer)
    }
}
