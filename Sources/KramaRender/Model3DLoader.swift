import Foundation
import Metal
import MetalKit
import ModelIO
import simd

/// GPU-aligned vertex layout shared between Swift loaders and the Metal PBR shader.
public struct ModelVertex: Sendable {
    public var position: SIMD4<Float>  // xyz, w = 1
    public var normal: SIMD4<Float>    // xyz, w = hasVertexColorFlag (1 when PLY/glTF vertex color provided)
    public var uv: SIMD2<Float>
    public var pad: SIMD2<Float> = .zero
    public var color: SIMD4<Float>

    public init(position: SIMD3<Float>, normal: SIMD3<Float>, uv: SIMD2<Float> = .zero,
                color: SIMD4<Float> = SIMD4(1, 1, 1, 1), hasVertexColor: Bool = false) {
        self.position = SIMD4(position.x, position.y, position.z, 1)
        self.normal = SIMD4(normal.x, normal.y, normal.z, hasVertexColor ? 1 : 0)
        self.uv = uv
        self.color = color
    }
}

public struct ModelMaterial: @unchecked Sendable {
    public var name: String
    public var baseColorFactor: SIMD4<Float>
    public var metallicFactor: Float
    public var roughnessFactor: Float
    public var emissiveFactor: SIMD3<Float>
    public var baseColorMap: MTLTexture?
    public var normalMap: MTLTexture?
    public var roughnessMap: MTLTexture?
    public var metallicMap: MTLTexture?
    public var emissiveMap: MTLTexture?
    /// True when this material was loaded from an imported 3D asset (glTF/GLB/USD/OBJ) with authored PBR properties.
    public var hasImportedPBR: Bool

    public init(
        name: String = "Default",
        baseColorFactor: SIMD4<Float> = SIMD4(1, 1, 1, 1),
        metallicFactor: Float = 0.0,
        roughnessFactor: Float = 0.5,
        emissiveFactor: SIMD3<Float> = .zero,
        hasImportedPBR: Bool = false
    ) {
        self.name = name
        self.baseColorFactor = baseColorFactor
        self.metallicFactor = metallicFactor
        self.roughnessFactor = roughnessFactor
        self.emissiveFactor = emissiveFactor
        self.hasImportedPBR = hasImportedPBR
    }
}

public struct ModelSubmesh: Sendable {
    public var indexOffset: Int
    public var indexCount: Int
    public var materialIndex: Int

    public init(indexOffset: Int, indexCount: Int, materialIndex: Int) {
        self.indexOffset = indexOffset
        self.indexCount = indexCount
        self.materialIndex = materialIndex
    }
}

public struct ModelSceneData: @unchecked Sendable {
    public var vertices: [ModelVertex]
    public var indices: [UInt32]
    public var quadEdgeIndices: [UInt32] = []
    public var layerNames: [String] = []
    public var submeshes: [ModelSubmesh]
    public var materials: [ModelMaterial]
    public var minBounds: SIMD3<Float>
    public var maxBounds: SIMD3<Float>
    public var formatLabel: String

    public var center: SIMD3<Float> { (minBounds + maxBounds) * 0.5 }
    public var radius: Float {
        let ext = (maxBounds - minBounds) * 0.5
        return max(simd_length(ext), 0.0001)
    }
    public var triangleCount: Int { indices.count / 3 }
    public var vertexCount: Int { vertices.count }
}

/// Multi-format 3D mesh + material loader supporting USD/USDZ/OBJ/Alembic (`ModelIO`),
/// glTF 2.0 / GLB, PLY (ASCII & binary), and STL (ASCII & binary).
public enum Model3DLoader {
    public static let supportedExtensions: Set<String> = [
        "usd", "usdz", "usda", "usdc", "obj", "abc", "gltf", "glb", "ply", "stl",
        "3dm", "stp", "step", "igs", "iges",
    ]

    public static func load(url: URL, device: MTLDevice) throws -> ModelSceneData {
        let ext = url.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            throw RenderError(description: "unsupported 3D model format '.\(ext)'")
        }
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            throw RenderError(description: "cannot read model file \(url.lastPathComponent)")
        }
        switch ext {
        case "stl":
            return try loadSTL(url: url)
        case "ply":
            return try loadPLY(url: url)
        case "gltf", "glb":
            return try loadGLTF(url: url, device: device)
        case "3dm":
            return try load3DM(url: url)
        case "stp", "step":
            return try loadSTEP(url: url)
        case "igs", "iges":
            return try loadIGES(url: url)
        default:
            return try loadWithModelIO(url: url, device: device, formatLabel: ext.uppercased())
        }
    }

    // MARK: - Bounds & Normal Helpers

    static func finalizeScene(
        vertices: inout [ModelVertex],
        indices: inout [UInt32],
        submeshes: [ModelSubmesh],
        materials: [ModelMaterial],
        formatLabel: String,
        recomputeNormalsIfMissing: Bool = true
    ) throws -> ModelSceneData {
        guard !vertices.isEmpty, !indices.isEmpty else {
            throw RenderError(description: "3D model contains no renderable geometry")
        }
        let vertCount = UInt32(vertices.count)
        for k in indices.indices where indices[k] >= vertCount {
            indices[k] = 0
        }
        if recomputeNormalsIfMissing {
            let hasMissingNormals = vertices.contains {
                let n = SIMD3<Float>($0.normal.x, $0.normal.y, $0.normal.z)
                return simd_length_squared(n) < 1e-6
            }
            if hasMissingNormals {
                computeSmoothNormals(vertices: &vertices, indices: indices, onlyMissing: true)
            }
        }
        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for v in vertices {
            let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z)
            minB = simd_min(minB, p)
            maxB = simd_max(maxB, p)
        }
        let finalMaterials = materials.isEmpty ? [ModelMaterial()] : materials
        let finalSubmeshes = submeshes.isEmpty ? [ModelSubmesh(indexOffset: 0, indexCount: indices.count, materialIndex: 0)] : submeshes
        return ModelSceneData(
            vertices: vertices,
            indices: indices,
            submeshes: finalSubmeshes,
            materials: finalMaterials,
            minBounds: minB,
            maxBounds: maxB,
            formatLabel: formatLabel
        )
    }

    static func computeSmoothNormals(vertices: inout [ModelVertex], indices: [UInt32], onlyMissing: Bool = false) {
        var acc = [SIMD3<Float>](repeating: .zero, count: vertices.count)
        var i = 0
        while i + 2 < indices.count {
            let i0 = Int(indices[i]), i1 = Int(indices[i + 1]), i2 = Int(indices[i + 2])
            if i0 < vertices.count && i1 < vertices.count && i2 < vertices.count {
                let p0 = SIMD3<Float>(vertices[i0].position.x, vertices[i0].position.y, vertices[i0].position.z)
                let p1 = SIMD3<Float>(vertices[i1].position.x, vertices[i1].position.y, vertices[i1].position.z)
                let p2 = SIMD3<Float>(vertices[i2].position.x, vertices[i2].position.y, vertices[i2].position.z)
                let fn = simd_cross(p1 - p0, p2 - p0)
                if simd_length_squared(fn) > 1e-12 {
                    let n = simd_normalize(fn)
                    acc[i0] += n
                    acc[i1] += n
                    acc[i2] += n
                }
            }
            i += 3
        }
        for idx in vertices.indices {
            if onlyMissing {
                let existing = SIMD3<Float>(vertices[idx].normal.x, vertices[idx].normal.y, vertices[idx].normal.z)
                if simd_length_squared(existing) >= 1e-6 { continue }
            }
            let len = simd_length_squared(acc[idx])
            let n = len > 1e-12 ? simd_normalize(acc[idx]) : SIMD3<Float>(0, 1, 0)
            let w = vertices[idx].normal.w
            vertices[idx].normal = SIMD4(n.x, n.y, n.z, w)
        }
    }

    // MARK: - STL Loader (Binary + ASCII)

    static func loadSTL(url: URL) throws -> ModelSceneData {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        if data.count >= 84 {
            let triCount = readUInt32LE(data, at: 80)
            let expectedBytes = 84 + Int(triCount) * 50
            if expectedBytes == data.count && triCount > 0 {
                return try parseBinarySTL(data: data, triangleCount: Int(triCount))
            }
        }
        if let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .ascii),
           text.localizedCaseInsensitiveContains("facet") {
            return try parseASCIISTL(text: text)
        }
        // Fallback when binary STL has trailing padding bytes beyond 84 + 50*N.
        if data.count >= 84 {
            let triCount = Int(readUInt32LE(data, at: 80))
            if triCount > 0 && 84 + triCount * 50 <= data.count {
                return try parseBinarySTL(data: data, triangleCount: triCount)
            }
        }
        throw RenderError(description: "invalid or empty STL file \(url.lastPathComponent)")
    }

    private static func parseBinarySTL(data: Data, triangleCount: Int) throws -> ModelSceneData {
        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []
        vertices.reserveCapacity(triangleCount * 3)
        indices.reserveCapacity(triangleCount * 3)

        var offset = 84
        for _ in 0..<triangleCount {
            guard offset + 50 <= data.count else { break }
            let fn = SIMD3<Float>(
                readFloat32LE(data, at: offset),
                readFloat32LE(data, at: offset + 4),
                readFloat32LE(data, at: offset + 8)
            )
            let p0 = SIMD3<Float>(readFloat32LE(data, at: offset + 12), readFloat32LE(data, at: offset + 16), readFloat32LE(data, at: offset + 20))
            let p1 = SIMD3<Float>(readFloat32LE(data, at: offset + 24), readFloat32LE(data, at: offset + 28), readFloat32LE(data, at: offset + 32))
            let p2 = SIMD3<Float>(readFloat32LE(data, at: offset + 36), readFloat32LE(data, at: offset + 40), readFloat32LE(data, at: offset + 44))
            offset += 50

            let n = resolveFaceNormal(declared: fn, p0: p0, p1: p1, p2: p2)
            let base = UInt32(vertices.count)
            vertices.append(ModelVertex(position: p0, normal: n))
            vertices.append(ModelVertex(position: p1, normal: n))
            vertices.append(ModelVertex(position: p2, normal: n))
            indices.append(contentsOf: [base, base + 1, base + 2])
        }
        return try finalizeScene(vertices: &vertices, indices: &indices, submeshes: [], materials: [], formatLabel: "STL", recomputeNormalsIfMissing: false)
    }

    private static func parseASCIISTL(text: String) throws -> ModelSceneData {
        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []
        var currentNormal = SIMD3<Float>(0, 0, 0)
        var loopVerts: [SIMD3<Float>] = []

        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            let low = line.lowercased()
            if low.hasPrefix("facet normal") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 5, let x = Float(parts[2]), let y = Float(parts[3]), let z = Float(parts[4]) {
                    currentNormal = SIMD3(x, y, z)
                } else {
                    currentNormal = .zero
                }
                loopVerts.removeAll(keepingCapacity: true)
            } else if low.hasPrefix("vertex") {
                let parts = line.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4, let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    loopVerts.append(SIMD3(x, y, z))
                }
            } else if low.hasPrefix("endfacet") || low.hasPrefix("endloop") {
                if loopVerts.count >= 3 {
                    let p0 = loopVerts[0], p1 = loopVerts[1], p2 = loopVerts[2]
                    let n = resolveFaceNormal(declared: currentNormal, p0: p0, p1: p1, p2: p2)
                    let base = UInt32(vertices.count)
                    vertices.append(ModelVertex(position: p0, normal: n))
                    vertices.append(ModelVertex(position: p1, normal: n))
                    vertices.append(ModelVertex(position: p2, normal: n))
                    indices.append(contentsOf: [base, base + 1, base + 2])
                }
                loopVerts.removeAll(keepingCapacity: true)
            }
        }
        return try finalizeScene(vertices: &vertices, indices: &indices, submeshes: [], materials: [], formatLabel: "STL", recomputeNormalsIfMissing: false)
    }

    private static func resolveFaceNormal(declared: SIMD3<Float>, p0: SIMD3<Float>, p1: SIMD3<Float>, p2: SIMD3<Float>) -> SIMD3<Float> {
        if simd_length_squared(declared) > 1e-8 { return simd_normalize(declared) }
        let cross = simd_cross(p1 - p0, p2 - p0)
        return simd_length_squared(cross) > 1e-12 ? simd_normalize(cross) : SIMD3(0, 1, 0)
    }

    // MARK: - PLY Loader (ASCII + Binary Little/Big Endian + Vertex Colors)

    private enum PLYFormat { case ascii, binaryLittle, binaryBig }

    private enum PLYScalarType {
        case int8, uint8, int16, uint16, int32, uint32, float32, float64

        init?(_ raw: String) {
            switch raw.lowercased() {
            case "char", "int8": self = .int8
            case "uchar", "uint8": self = .uint8
            case "short", "int16": self = .int16
            case "ushort", "uint16": self = .uint16
            case "int", "int32": self = .int32
            case "uint", "uint32": self = .uint32
            case "float", "float32": self = .float32
            case "double", "float64": self = .float64
            default: return nil
            }
        }

        var byteSize: Int {
            switch self {
            case .int8, .uint8: return 1
            case .int16, .uint16: return 2
            case .int32, .uint32, .float32: return 4
            case .float64: return 8
            }
        }

        var isNormalizedByte: Bool { self == .uint8 || self == .int8 }
    }

    private struct PLYProperty {
        var name: String
        var scalarType: PLYScalarType?
        var listCountType: PLYScalarType?
        var listElemType: PLYScalarType?
    }

    private struct PLYElement {
        var name: String
        var count: Int
        var properties: [PLYProperty] = []
    }

    static func loadPLY(url: URL) throws -> ModelSceneData {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard let endHeaderMarker = "end_header".data(using: .ascii),
              let markerRange = data.range(of: endHeaderMarker) else {
            throw RenderError(description: "invalid PLY header in \(url.lastPathComponent)")
        }

        // Advance past the newline immediately ending `end_header`.
        var bodyStart = markerRange.upperBound
        while bodyStart < data.count {
            let b = data[bodyStart]
            bodyStart += 1
            if b == 0x0A { break }
            if b == 0x0D {
                if bodyStart < data.count && data[bodyStart] == 0x0A { bodyStart += 1 }
                break
            }
        }

        guard let headerText = String(data: data[..<markerRange.lowerBound], encoding: .utf8)
                ?? String(data: data[..<markerRange.lowerBound], encoding: .ascii) else {
            throw RenderError(description: "unreadable PLY header")
        }

        var format: PLYFormat = .ascii
        var elements: [PLYElement] = []

        for rawLine in headerText.split(whereSeparator: \.isNewline) {
            let parts = rawLine.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let head = parts.first?.lowercased() else { continue }
            switch head {
            case "format":
                guard parts.count >= 2 else { continue }
                switch parts[1].lowercased() {
                case "ascii": format = .ascii
                case "binary_little_endian": format = .binaryLittle
                case "binary_big_endian": format = .binaryBig
                default: throw RenderError(description: "unsupported PLY format '\(parts[1])'")
                }
            case "element":
                guard parts.count >= 3, let count = Int(parts[2]), count >= 0 else { continue }
                elements.append(PLYElement(name: parts[1].lowercased(), count: count))
            case "property":
                guard !elements.isEmpty, parts.count >= 3 else { continue }
                if parts[1].lowercased() == "list", parts.count >= 5,
                   let cType = PLYScalarType(parts[2]), let eType = PLYScalarType(parts[3]) {
                    elements[elements.count - 1].properties.append(
                        PLYProperty(name: parts[4].lowercased(), scalarType: nil, listCountType: cType, listElemType: eType)
                    )
                } else if let sType = PLYScalarType(parts[1]) {
                    elements[elements.count - 1].properties.append(
                        PLYProperty(name: parts[2].lowercased(), scalarType: sType, listCountType: nil, listElemType: nil)
                    )
                }
            default:
                continue
            }
        }

        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []

        if format == .ascii {
            guard let bodyText = String(data: data[bodyStart...], encoding: .utf8)
                    ?? String(data: data[bodyStart...], encoding: .ascii) else {
                throw RenderError(description: "unreadable ASCII PLY body")
            }
            let lines = bodyText.split(whereSeparator: \.isNewline)
            var lineIdx = 0
            for el in elements {
                let safeCount = min(max(0, el.count), min(20_000_000, lines.count))
                for _ in 0..<safeCount {
                    while lineIdx < lines.count && lines[lineIdx].trimmingCharacters(in: .whitespaces).isEmpty {
                        lineIdx += 1
                    }
                    guard lineIdx < lines.count else { break }
                    let tokens = lines[lineIdx].split(whereSeparator: \.isWhitespace).map(String.init)
                    lineIdx += 1
                    if el.name == "vertex" {
                        guard vertices.count < 20_000_000 else { break }
                        vertices.append(parsePLYASCIIVertex(tokens: tokens, props: el.properties))
                    } else if el.name == "face" {
                        parsePLYASCIIFace(tokens: tokens, props: el.properties, into: &indices)
                    }
                }
            }
        } else {
            let bigEndian = (format == .binaryBig)
            var cursor = bodyStart
            let remainingBodyBytes = max(0, data.count - bodyStart)
            for el in elements {
                guard el.count > 0, !el.properties.isEmpty else { continue }
                // Each binary element consumes at least 1 byte per property; cap count by remaining bytes and 20M vertices (#4).
                let minBytesPerElem = max(1, el.properties.count)
                let maxPossibleInFile = remainingBodyBytes / minBytesPerElem
                let safeCount = min(el.count, min(20_000_000, maxPossibleInFile))
                for _ in 0..<safeCount {
                    guard cursor < data.count else { break }
                    let prevCursor = cursor
                    if el.name == "vertex" {
                        guard vertices.count < 20_000_000 else { break }
                        if let v = parsePLYBinaryVertex(data: data, cursor: &cursor, props: el.properties, bigEndian: bigEndian) {
                            vertices.append(v)
                        }
                    } else if el.name == "face" {
                        parsePLYBinaryFace(data: data, cursor: &cursor, props: el.properties, bigEndian: bigEndian, into: &indices)
                    } else {
                        skipPLYBinaryElement(data: data, cursor: &cursor, props: el.properties, bigEndian: bigEndian)
                    }
                    if cursor <= prevCursor { break }
                }
            }
        }

        if indices.isEmpty && !vertices.isEmpty {
            synthesizePointCloudTriangles(vertices: &vertices, indices: &indices)
        }
        return try finalizeScene(vertices: &vertices, indices: &indices, submeshes: [], materials: [], formatLabel: "PLY")
    }

    private static func parsePLYASCIIVertex(tokens: [String], props: [PLYProperty]) -> ModelVertex {
        var pos = SIMD3<Float>(0, 0, 0)
        var nrm = SIMD3<Float>(0, 0, 0)
        var uv = SIMD2<Float>(0, 0)
        var col = SIMD4<Float>(1, 1, 1, 1)
        var hasColor = false
        var ti = 0

        for prop in props {
            if prop.listCountType != nil {
                if ti < tokens.count, let count = Int(tokens[ti]) {
                    let safeSkip = max(0, min(count, tokens.count - ti - 1))
                    ti += 1 + safeSkip
                }
                continue
            }
            guard ti < tokens.count, let sType = prop.scalarType else { break }
            let val = Double(tokens[ti]) ?? 0
            ti += 1
            assignPLYVertexScalar(name: prop.name, value: val, type: sType, pos: &pos, nrm: &nrm, uv: &uv, col: &col, hasColor: &hasColor)
        }
        return ModelVertex(position: pos, normal: nrm, uv: uv, color: col, hasVertexColor: hasColor)
    }

    private static func parsePLYASCIIFace(tokens: [String], props: [PLYProperty], into indices: inout [UInt32]) {
        var ti = 0
        for prop in props {
            if prop.listCountType != nil {
                guard ti < tokens.count, let n = Int(tokens[ti]), n >= 0 else { return }
                ti += 1
                var poly: [UInt32] = []
                poly.reserveCapacity(min(n, max(0, tokens.count - ti)))
                for _ in 0..<n {
                    guard ti < tokens.count else { break }
                    if let idx = UInt32(tokens[ti]) { poly.append(idx) }
                    ti += 1
                }
                if (prop.name.contains("index") || prop.name.contains("indices")), poly.count >= 3 {
                    appendTriangulatedFan(poly, into: &indices)
                }
            } else {
                ti += 1
            }
        }
    }

    private static func parsePLYBinaryVertex(data: Data, cursor: inout Int, props: [PLYProperty], bigEndian: Bool) -> ModelVertex? {
        var pos = SIMD3<Float>(0, 0, 0)
        var nrm = SIMD3<Float>(0, 0, 0)
        var uv = SIMD2<Float>(0, 0)
        var col = SIMD4<Float>(1, 1, 1, 1)
        var hasColor = false

        for prop in props {
            if let cType = prop.listCountType, let eType = prop.listElemType {
                guard let count = readPLYScalarAsInt(data, cursor: &cursor, type: cType, bigEndian: bigEndian) else { return nil }
                cursor = min(data.count, cursor + max(0, count) * eType.byteSize)
                continue
            }
            guard let sType = prop.scalarType,
                  let val = readPLYScalarAsDouble(data, cursor: &cursor, type: sType, bigEndian: bigEndian) else {
                return nil
            }
            assignPLYVertexScalar(name: prop.name, value: val, type: sType, pos: &pos, nrm: &nrm, uv: &uv, col: &col, hasColor: &hasColor)
        }
        return ModelVertex(position: pos, normal: nrm, uv: uv, color: col, hasVertexColor: hasColor)
    }

    private static func parsePLYBinaryFace(data: Data, cursor: inout Int, props: [PLYProperty], bigEndian: Bool, into indices: inout [UInt32]) {
        for prop in props {
            if let cType = prop.listCountType, let eType = prop.listElemType {
                guard let count = readPLYScalarAsInt(data, cursor: &cursor, type: cType, bigEndian: bigEndian), count >= 0 else { return }
                let isVertList = prop.name.contains("index") || prop.name.contains("indices")
                let maxElems = max(0, (data.count - cursor) / max(1, eType.byteSize))
                let cappedCount = min(count, maxElems)
                var poly: [UInt32] = []
                if isVertList { poly.reserveCapacity(cappedCount) }
                for _ in 0..<cappedCount {
                    guard let v = readPLYScalarAsInt(data, cursor: &cursor, type: eType, bigEndian: bigEndian) else { return }
                    if isVertList && v >= 0 { poly.append(UInt32(clampingRounded: Double(v))) }
                }
                if isVertList && poly.count >= 3 {
                    appendTriangulatedFan(poly, into: &indices)
                }
            } else if let sType = prop.scalarType {
                cursor = min(data.count, cursor + sType.byteSize)
            }
        }
    }

    private static func skipPLYBinaryElement(data: Data, cursor: inout Int, props: [PLYProperty], bigEndian: Bool) {
        for prop in props {
            if let cType = prop.listCountType, let eType = prop.listElemType {
                guard let count = readPLYScalarAsInt(data, cursor: &cursor, type: cType, bigEndian: bigEndian) else { return }
                cursor = min(data.count, cursor + max(0, count) * eType.byteSize)
            } else if let sType = prop.scalarType {
                cursor = min(data.count, cursor + sType.byteSize)
            }
        }
    }

    private static func assignPLYVertexScalar(
        name: String, value: Double, type: PLYScalarType,
        pos: inout SIMD3<Float>, nrm: inout SIMD3<Float>, uv: inout SIMD2<Float>,
        col: inout SIMD4<Float>, hasColor: inout Bool
    ) {
        let f = Float(value)
        let colorVal = type.isNormalizedByte ? Float(value / 255.0) : f
        switch name {
        case "x": pos.x = f
        case "y": pos.y = f
        case "z": pos.z = f
        case "nx": nrm.x = f
        case "ny": nrm.y = f
        case "nz": nrm.z = f
        case "u", "s", "texture_u": uv.x = f
        case "v", "t", "texture_v": uv.y = 1.0 - f
        case "red", "r", "diffuse_red":
            col.x = min(max(colorVal, 0), 1); hasColor = true
        case "green", "g", "diffuse_green":
            col.y = min(max(colorVal, 0), 1); hasColor = true
        case "blue", "b", "diffuse_blue":
            col.z = min(max(colorVal, 0), 1); hasColor = true
        case "alpha", "a":
            col.w = min(max(colorVal, 0), 1)
        default:
            break
        }
    }

    private static func appendTriangulatedFan(_ poly: [UInt32], into indices: inout [UInt32]) {
        guard poly.count >= 3 else { return }
        for i in 1..<(poly.count - 1) {
            indices.append(poly[0])
            indices.append(poly[i])
            indices.append(poly[i + 1])
        }
    }

    /// Expands a faceless point-cloud PLY into tiny camera-facing-agnostic micro-triangles so
    /// scans render immediately inside the triangle PBR pipeline without extra pipeline modes.
    private static func synthesizePointCloudTriangles(vertices: inout [ModelVertex], indices: inout [UInt32]) {
        var minB = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var maxB = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        for v in vertices {
            let p = SIMD3<Float>(v.position.x, v.position.y, v.position.z)
            minB = simd_min(minB, p); maxB = simd_max(maxB, p)
        }
        let span = max(simd_length(maxB - minB), 0.01)
        let s = span * 0.0045
        let points = vertices
        vertices.removeAll(keepingCapacity: true)
        vertices.reserveCapacity(points.count * 3)
        indices.reserveCapacity(points.count * 3)

        let up = SIMD3<Float>(0, s, 0)
        let right = SIMD3<Float>(s * 0.866, -s * 0.5, 0)
        let left = SIMD3<Float>(-s * 0.866, -s * 0.5, 0)
        for pt in points {
            let p = SIMD3<Float>(pt.position.x, pt.position.y, pt.position.z)
            let n = SIMD3<Float>(pt.normal.x, pt.normal.y, pt.normal.z)
            let norm = simd_length_squared(n) > 1e-6 ? simd_normalize(n) : SIMD3<Float>(0, 0, 1)
            let hasCol = pt.normal.w > 0.5
            let base = UInt32(vertices.count)
            vertices.append(ModelVertex(position: p + up, normal: norm, uv: pt.uv, color: pt.color, hasVertexColor: hasCol))
            vertices.append(ModelVertex(position: p + left, normal: norm, uv: pt.uv, color: pt.color, hasVertexColor: hasCol))
            vertices.append(ModelVertex(position: p + right, normal: norm, uv: pt.uv, color: pt.color, hasVertexColor: hasCol))
            indices.append(contentsOf: [base, base + 1, base + 2])
        }
    }

    // MARK: - glTF 2.0 / GLB Loader

    static func loadGLTF(url: URL, device: MTLDevice) throws -> ModelSceneData {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        let baseDir = url.deletingLastPathComponent()
        let jsonObject: [String: Any]
        var glbBinChunk: Data?

        if url.pathExtension.lowercased() == "glb" || (data.count >= 12 && readUInt32LE(data, at: 0) == 0x46546C67) {
            guard data.count >= 20, readUInt32LE(data, at: 0) == 0x46546C67 else {
                throw RenderError(description: "invalid GLB header")
            }
            var offset = 12
            var jsonChunk: Data?
            while offset + 8 <= data.count {
                let chunkLen = Int(readUInt32LE(data, at: offset))
                let chunkType = readUInt32LE(data, at: offset + 4)
                offset += 8
                guard chunkLen >= 0, offset + chunkLen <= data.count else { break }
                let slice = data.subdata(in: offset..<(offset + chunkLen))
                if chunkType == 0x4E4F534A { jsonChunk = slice }
                else if chunkType == 0x004E4942 { glbBinChunk = slice }
                offset += chunkLen
            }
            guard let jData = jsonChunk,
                  let obj = try JSONSerialization.jsonObject(with: jData) as? [String: Any] else {
                throw RenderError(description: "invalid GLB JSON chunk")
            }
            jsonObject = obj
        } else {
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw RenderError(description: "invalid glTF JSON")
            }
            jsonObject = obj
        }

        let rawBuffers = jsonObject["buffers"] as? [[String: Any]] ?? []
        var buffers: [Data] = []
        for (idx, bufDesc) in rawBuffers.enumerated() {
            if let uri = bufDesc["uri"] as? String {
                buffers.append(try resolveGLTFURI(uri, baseDir: baseDir))
            } else if idx == 0, let bin = glbBinChunk {
                buffers.append(bin)
            } else {
                buffers.append(Data())
            }
        }
        let bufferViews = jsonObject["bufferViews"] as? [[String: Any]] ?? []
        let accessors = jsonObject["accessors"] as? [[String: Any]] ?? []
        let rawImages = jsonObject["images"] as? [[String: Any]] ?? []
        let rawTextures = jsonObject["textures"] as? [[String: Any]] ?? []
        let rawMaterials = jsonObject["materials"] as? [[String: Any]] ?? []
        let rawMeshes = jsonObject["meshes"] as? [[String: Any]] ?? []
        let rawNodes = jsonObject["nodes"] as? [[String: Any]] ?? []

        let texLoader = MTKTextureLoader(device: device)
        var loadedImages: [String: MTLTexture] = [:]
        func textureAt(_ texIndex: Int?, srgb: Bool) -> MTLTexture? {
            guard let texIndex, rawTextures.indices.contains(texIndex),
                  let sourceIdx = rawTextures[texIndex]["source"] as? Int else { return nil }
            let cacheKey = "\(sourceIdx)-\(srgb)"
            if let cached = loadedImages[cacheKey] { return cached }
            guard rawImages.indices.contains(sourceIdx) else { return nil }
            let imgDesc = rawImages[sourceIdx]
            let imgData: Data?
            if let bvIdx = imgDesc["bufferView"] as? Int, bufferViews.indices.contains(bvIdx) {
                let bv = bufferViews[bvIdx]
                let bIdx = bv["buffer"] as? Int ?? 0
                let byteOffset = bv["byteOffset"] as? Int ?? 0
                let byteLength = bv["byteLength"] as? Int ?? 0
                let (end, ov) = byteOffset.addingReportingOverflow(byteLength)
                if buffers.indices.contains(bIdx), !ov, byteOffset >= 0, byteLength >= 0, end <= buffers[bIdx].count {
                    imgData = buffers[bIdx].subdata(in: byteOffset..<end)
                } else {
                    imgData = nil
                }
            } else if let uri = imgDesc["uri"] as? String {
                imgData = try? resolveGLTFURI(uri, baseDir: baseDir)
            } else {
                imgData = nil
            }
            guard let imgData,
                  let tex = try? texLoader.newTexture(data: imgData, options: [
                    .SRGB: srgb,
                    .generateMipmaps: true,
                    .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                  ]) else { return nil }
            loadedImages[cacheKey] = tex
            return tex
        }

        var materials: [ModelMaterial] = rawMaterials.map { m in
            var mat = ModelMaterial(name: (m["name"] as? String) ?? "Material", hasImportedPBR: true)
            if let pbr = m["pbrMetallicRoughness"] as? [String: Any] {
                if let f = pbr["baseColorFactor"] as? [NSNumber], f.count >= 4 {
                    mat.baseColorFactor = SIMD4(f[0].floatValue, f[1].floatValue, f[2].floatValue, f[3].floatValue)
                }
                if let met = pbr["metallicFactor"] as? NSNumber { mat.metallicFactor = met.floatValue }
                if let rgh = pbr["roughnessFactor"] as? NSNumber { mat.roughnessFactor = rgh.floatValue }
                if let bcTex = (pbr["baseColorTexture"] as? [String: Any])?["index"] as? Int {
                    mat.baseColorMap = textureAt(bcTex, srgb: true)
                }
                if let mrTex = (pbr["metallicRoughnessTexture"] as? [String: Any])?["index"] as? Int,
                   let tex = textureAt(mrTex, srgb: false) {
                    // glTF 2.0 packs roughness in Green (.g) and metalness in Blue (.b), whereas Satin samples .r for both (#2).
                    let roughSwizzle = MTLTextureSwizzleChannels(red: .green, green: .green, blue: .green, alpha: .alpha)
                    let metalSwizzle = MTLTextureSwizzleChannels(red: .blue, green: .blue, blue: .blue, alpha: .alpha)
                    let levels = 0..<max(1, tex.mipmapLevelCount)
                    let slices = 0..<max(1, tex.arrayLength)
                    mat.roughnessMap = tex.makeTextureView(pixelFormat: tex.pixelFormat, textureType: tex.textureType, levels: levels, slices: slices, swizzle: roughSwizzle) ?? tex
                    mat.metallicMap = tex.makeTextureView(pixelFormat: tex.pixelFormat, textureType: tex.textureType, levels: levels, slices: slices, swizzle: metalSwizzle) ?? tex
                }
            }
            if let nTex = (m["normalTexture"] as? [String: Any])?["index"] as? Int {
                mat.normalMap = textureAt(nTex, srgb: false)
            }
            if let em = m["emissiveFactor"] as? [NSNumber], em.count >= 3 {
                mat.emissiveFactor = SIMD3(em[0].floatValue, em[1].floatValue, em[2].floatValue)
            }
            if let eTex = (m["emissiveTexture"] as? [String: Any])?["index"] as? Int {
                mat.emissiveMap = textureAt(eTex, srgb: true)
            }
            return mat
        }
        if materials.isEmpty { materials = [ModelMaterial()] }

        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []
        var submeshes: [ModelSubmesh] = []
        let maxTotalVertices = 20_000_000
        let maxNodeVisits = 100_000
        var totalNodeVisits = 0

        func appendMesh(_ meshIdx: Int, worldTransform: simd_float4x4) {
            guard rawMeshes.indices.contains(meshIdx), vertices.count < maxTotalVertices else { return }
            let mesh = rawMeshes[meshIdx]
            let normalMat = upperLeft3x3(worldTransform).inverse.transpose
            for prim in (mesh["primitives"] as? [[String: Any]] ?? []) {
                let mode = prim["mode"] as? Int ?? 4
                guard mode == 4 else { continue }  // TRIANGLES
                guard let attrs = prim["attributes"] as? [String: Any],
                      let posAccIdx = attrs["POSITION"] as? Int else { continue }
                let positions = readGLTFVec3(accessorIdx: posAccIdx, accessors: accessors, bufferViews: bufferViews, buffers: buffers)
                guard !positions.isEmpty, positions.count <= maxTotalVertices - vertices.count else { continue }
                let normals = (attrs["NORMAL"] as? Int).map { readGLTFVec3(accessorIdx: $0, accessors: accessors, bufferViews: bufferViews, buffers: buffers) } ?? []
                let uvs = (attrs["TEXCOORD_0"] as? Int).map { readGLTFVec2(accessorIdx: $0, accessors: accessors, bufferViews: bufferViews, buffers: buffers) } ?? []
                let colors = (attrs["COLOR_0"] as? Int).map { readGLTFColor4(accessorIdx: $0, accessors: accessors, bufferViews: bufferViews, buffers: buffers) } ?? []

                let baseVert = UInt32(vertices.count)
                for i in positions.indices {
                    let wp = worldTransform * SIMD4(positions[i], 1)
                    let wn: SIMD3<Float> = i < normals.count && simd_length_squared(normals[i]) > 1e-8
                        ? simd_normalize(normalMat * normals[i])
                        : .zero
                    let uv = i < uvs.count ? uvs[i] : .zero
                    let hasC = i < colors.count
                    let col = hasC ? colors[i] : SIMD4<Float>(1, 1, 1, 1)
                    vertices.append(ModelVertex(position: SIMD3(wp.x, wp.y, wp.z), normal: wn, uv: uv, color: col, hasVertexColor: hasC))
                }

                let idxStart = indices.count
                if let idxAcc = prim["indices"] as? Int {
                    let rawIdx = readGLTFIndices(accessorIdx: idxAcc, accessors: accessors, bufferViews: bufferViews, buffers: buffers)
                    for idx in rawIdx { indices.append(baseVert &+ idx) }
                } else {
                    for i in 0..<positions.count { indices.append(baseVert &+ UInt32(i)) }
                }
                let idxCount = indices.count - idxStart
                if idxCount > 0 {
                    let matIdx = min(max(prim["material"] as? Int ?? 0, 0), materials.count - 1)
                    submeshes.append(ModelSubmesh(indexOffset: idxStart, indexCount: idxCount, materialIndex: matIdx))
                }
            }
        }

        var visitedNodes: Set<Int> = []
        func visitNode(_ nodeIdx: Int, parent: simd_float4x4, depth: Int) {
            guard depth <= 64,
                  totalNodeVisits < maxNodeVisits,
                  vertices.count < maxTotalVertices,
                  rawNodes.indices.contains(nodeIdx),
                  visitedNodes.insert(nodeIdx).inserted else { return }
            totalNodeVisits += 1
            defer { visitedNodes.remove(nodeIdx) }
            let n = rawNodes[nodeIdx]
            let world = parent * gltfNodeMatrix(n)
            if let meshIdx = n["mesh"] as? Int {
                appendMesh(meshIdx, worldTransform: world)
            }
            for child in (n["children"] as? [Int] ?? []) {
                visitNode(child, parent: world, depth: depth + 1)
            }
        }

        if let scenes = jsonObject["scenes"] as? [[String: Any]], !scenes.isEmpty {
            let activeScene = min(max(jsonObject["scene"] as? Int ?? 0, 0), scenes.count - 1)
            for rootNode in (scenes[activeScene]["nodes"] as? [Int] ?? []) {
                visitNode(rootNode, parent: matrix_identity_float4x4, depth: 0)
            }
        } else {
            for meshIdx in rawMeshes.indices {
                appendMesh(meshIdx, worldTransform: matrix_identity_float4x4)
            }
        }

        return try finalizeScene(
            vertices: &vertices,
            indices: &indices,
            submeshes: submeshes,
            materials: materials,
            formatLabel: url.pathExtension.uppercased()
        )
    }

    private static func resolveGLTFURI(_ uri: String, baseDir: URL) throws -> Data {
        if uri.hasPrefix("data:"), let comma = uri.firstIndex(of: ",") {
            let b64 = String(uri[uri.index(after: comma)...])
            guard let d = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
                throw RenderError(description: "invalid base64 data URI in glTF")
            }
            return d
        }
        let decoded = uri.removingPercentEncoding ?? uri
        guard !decoded.contains("\0"), !decoded.hasPrefix("/") else {
            throw RenderError(description: "glTF resource path outside model directory is not allowed: \(uri)")
        }
        let canonicalBase = baseDir.resolvingSymlinksInPath().standardizedFileURL
        let basePrefix = canonicalBase.path.hasSuffix("/") ? canonicalBase.path : canonicalBase.path + "/"
        let target = canonicalBase.appendingPathComponent(decoded).resolvingSymlinksInPath().standardizedFileURL
        guard target.path.hasPrefix(basePrefix) else {
            throw RenderError(description: "glTF resource path escapes model directory: \(uri)")
        }
        guard let rv = try? target.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              rv.isRegularFile == true,
              (rv.fileSize ?? 0) <= 512 * 1024 * 1024 else {
            throw RenderError(description: "glTF resource is not a regular file or exceeds 512 MB: \(uri)")
        }
        return try Data(contentsOf: target, options: .mappedIfSafe)
    }

    private static func gltfNodeMatrix(_ node: [String: Any]) -> simd_float4x4 {
        if let m = node["matrix"] as? [NSNumber], m.count == 16 {
            let v = m.map(\.floatValue)
            return simd_float4x4(
                SIMD4(v[0], v[1], v[2], v[3]),
                SIMD4(v[4], v[5], v[6], v[7]),
                SIMD4(v[8], v[9], v[10], v[11]),
                SIMD4(v[12], v[13], v[14], v[15])
            )
        }
        var mat = matrix_identity_float4x4
        if let s = node["scale"] as? [NSNumber], s.count == 3 {
            let sm = simd_float4x4(diagonal: SIMD4(s[0].floatValue, s[1].floatValue, s[2].floatValue, 1))
            mat = sm * mat
        }
        if let r = node["rotation"] as? [NSNumber], r.count == 4 {
            let q = simd_quatf(ix: r[0].floatValue, iy: r[1].floatValue, iz: r[2].floatValue, r: r[3].floatValue)
            mat = simd_float4x4(q) * mat
        }
        if let t = node["translation"] as? [NSNumber], t.count == 3 {
            var tm = matrix_identity_float4x4
            tm.columns.3 = SIMD4(t[0].floatValue, t[1].floatValue, t[2].floatValue, 1)
            mat = tm * mat
        }
        return mat
    }

    private static func gltfAccessorSlice(
        accessorIdx: Int,
        accessors: [[String: Any]],
        bufferViews: [[String: Any]],
        buffers: [Data]
    ) -> (data: Data, start: Int, count: Int, stride: Int, componentType: Int, type: String)? {
        guard accessors.indices.contains(accessorIdx) else { return nil }
        let acc = accessors[accessorIdx]
        guard let bvIdx = acc["bufferView"] as? Int, bufferViews.indices.contains(bvIdx) else { return nil }
        let bv = bufferViews[bvIdx]
        let bufIdx = bv["buffer"] as? Int ?? 0
        guard buffers.indices.contains(bufIdx) else { return nil }
        let buf = buffers[bufIdx]
        let count = acc["count"] as? Int ?? 0
        let componentType = acc["componentType"] as? Int ?? 5126
        let type = acc["type"] as? String ?? "SCALAR"
        let accOffset = acc["byteOffset"] as? Int ?? 0
        let bvOffset = bv["byteOffset"] as? Int ?? 0
        guard count >= 0, count <= 50_000_000, accOffset >= 0, bvOffset >= 0 else { return nil }
        let compBytes: Int = switch componentType {
        case 5120, 5121: 1
        case 5122, 5123: 2
        default: 4
        }
        let compCount: Int = switch type {
        case "VEC2": 2
        case "VEC3": 3
        case "VEC4": 4
        case "MAT4": 16
        default: 1
        }
        let elemSize = compBytes * compCount
        let rawStride = bv["byteStride"] as? Int
        // glTF 2.0: byteStride == 0 (or omitted) means tightly packed; otherwise byteStride must be >= elemSize (#3, #4).
        let stride = (rawStride == nil || rawStride == 0) ? elemSize : rawStride!
        let (start, ovStart) = bvOffset.addingReportingOverflow(accOffset)
        guard !ovStart, stride >= elemSize, stride <= 4096, start >= 0, start <= buf.count else { return nil }
        if count > 0 {
            let (spanCount, ov1) = (count - 1).multipliedReportingOverflow(by: stride)
            let (spanBytes, ov2) = spanCount.addingReportingOverflow(elemSize)
            let (endOff, ov3) = start.addingReportingOverflow(spanBytes)
            guard !ov1, !ov2, !ov3, endOff <= buf.count else { return nil }
        }
        return (buf, start, count, stride, componentType, type)
    }

    private static func readGLTFVec2(accessorIdx: Int, accessors: [[String: Any]], bufferViews: [[String: Any]], buffers: [Data]) -> [SIMD2<Float>] {
        guard let s = gltfAccessorSlice(accessorIdx: accessorIdx, accessors: accessors, bufferViews: bufferViews, buffers: buffers) else { return [] }
        var out: [SIMD2<Float>] = []
        out.reserveCapacity(s.count)
        for i in 0..<s.count {
            let (prod, ov1) = i.multipliedReportingOverflow(by: s.stride)
            let (off, ov2) = s.start.addingReportingOverflow(prod)
            guard !ov1, !ov2, off >= 0, off <= s.data.count - 8 else { break }
            out.append(SIMD2(readFloat32LE(s.data, at: off), readFloat32LE(s.data, at: off + 4)))
        }
        return out
    }

    private static func readGLTFVec3(accessorIdx: Int, accessors: [[String: Any]], bufferViews: [[String: Any]], buffers: [Data]) -> [SIMD3<Float>] {
        guard let s = gltfAccessorSlice(accessorIdx: accessorIdx, accessors: accessors, bufferViews: bufferViews, buffers: buffers) else { return [] }
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(s.count)
        for i in 0..<s.count {
            let (prod, ov1) = i.multipliedReportingOverflow(by: s.stride)
            let (off, ov2) = s.start.addingReportingOverflow(prod)
            guard !ov1, !ov2, off >= 0, off <= s.data.count - 12 else { break }
            out.append(SIMD3(readFloat32LE(s.data, at: off), readFloat32LE(s.data, at: off + 4), readFloat32LE(s.data, at: off + 8)))
        }
        return out
    }

    private static func readGLTFColor4(accessorIdx: Int, accessors: [[String: Any]], bufferViews: [[String: Any]], buffers: [Data]) -> [SIMD4<Float>] {
        guard let s = gltfAccessorSlice(accessorIdx: accessorIdx, accessors: accessors, bufferViews: bufferViews, buffers: buffers) else { return [] }
        let comps = s.type == "VEC4" ? 4 : 3
        var out: [SIMD4<Float>] = []
        out.reserveCapacity(s.count)
        for i in 0..<s.count {
            let (prod, ov1) = i.multipliedReportingOverflow(by: s.stride)
            let (off, ov2) = s.start.addingReportingOverflow(prod)
            guard !ov1, !ov2, off >= 0 else { break }
            if s.componentType == 5126 {  // FLOAT
                guard off <= s.data.count - comps * 4 else { break }
                let a: Float = comps == 4 ? readFloat32LE(s.data, at: off + 12) : 1
                out.append(SIMD4(readFloat32LE(s.data, at: off), readFloat32LE(s.data, at: off + 4), readFloat32LE(s.data, at: off + 8), a))
            } else if s.componentType == 5121 {  // UNSIGNED_BYTE
                guard off <= s.data.count - comps else { break }
                let a: Float = comps == 4 ? Float(s.data[off + 3]) / 255.0 : 1
                out.append(SIMD4(Float(s.data[off]) / 255.0, Float(s.data[off + 1]) / 255.0, Float(s.data[off + 2]) / 255.0, a))
            } else if s.componentType == 5123 {  // UNSIGNED_SHORT
                guard off <= s.data.count - comps * 2 else { break }
                let a: Float = comps == 4 ? Float(readUInt16LE(s.data, at: off + 6)) / 65535.0 : 1
                out.append(SIMD4(Float(readUInt16LE(s.data, at: off)) / 65535.0, Float(readUInt16LE(s.data, at: off + 2)) / 65535.0, Float(readUInt16LE(s.data, at: off + 4)) / 65535.0, a))
            }
        }
        return out
    }

    private static func readGLTFIndices(accessorIdx: Int, accessors: [[String: Any]], bufferViews: [[String: Any]], buffers: [Data]) -> [UInt32] {
        guard let s = gltfAccessorSlice(accessorIdx: accessorIdx, accessors: accessors, bufferViews: bufferViews, buffers: buffers) else { return [] }
        var out: [UInt32] = []
        out.reserveCapacity(min(s.count, 1_000_000))
        loop: for i in 0..<s.count {
            let (prod, ov1) = i.multipliedReportingOverflow(by: s.stride)
            let (off, ov2) = s.start.addingReportingOverflow(prod)
            guard !ov1, !ov2, off >= 0 else { break loop }
            switch s.componentType {
            case 5121:  // UNSIGNED_BYTE
                guard off < s.data.count else { break loop }
                out.append(UInt32(s.data[off]))
            case 5123:  // UNSIGNED_SHORT
                guard off + 2 <= s.data.count else { break loop }
                out.append(UInt32(readUInt16LE(s.data, at: off)))
            default:    // UNSIGNED_INT (5125)
                guard off + 4 <= s.data.count else { break loop }
                out.append(readUInt32LE(s.data, at: off))
            }
        }
        return out
    }

    // MARK: - Model I/O Loader (USD / USDZ / OBJ / Alembic)

    private static func loadWithModelIO(url: URL, device: MTLDevice, formatLabel: String) throws -> ModelSceneData {
        let asset = MDLAsset(url: url)
        asset.loadTextures()

        let texLoader = MTKTextureLoader(device: device)
        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []
        var submeshes: [ModelSubmesh] = []
        var materials: [ModelMaterial] = []

        func loadTexture(fromFileURL texURL: URL, srgb: Bool) -> MTLTexture? {
            let ext = texURL.pathExtension.lowercased()
            let wantSRGB = srgb && ext != "exr" && ext != "hdr"
            if let tex = try? texLoader.newTexture(URL: texURL, options: [
                .SRGB: wantSRGB,
                .generateMipmaps: true,
                .textureUsage: MTLTextureUsage.shaderRead.rawValue,
            ]) {
                return tex
            }
            if wantSRGB {
                return try? texLoader.newTexture(URL: texURL, options: [
                    .SRGB: false,
                    .generateMipmaps: true,
                    .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                ])
            }
            return nil
        }

        func extractTexture(_ prop: MDLMaterialProperty?, srgb: Bool) -> MTLTexture? {
            guard let prop else { return nil }
            if let mdlTex = prop.textureSamplerValue?.texture,
               let cg = mdlTex.imageFromTexture()?.takeUnretainedValue() {
                let isFloatOrWide = cg.bitsPerComponent > 8 || cg.bitmapInfo.contains(.floatComponents)
                let wantSRGB = srgb && !isFloatOrWide
                if let tex = try? texLoader.newTexture(cgImage: cg, options: [
                    .SRGB: wantSRGB,
                    .generateMipmaps: true,
                    .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                ]) {
                    return tex
                }
                if wantSRGB {
                    return try? texLoader.newTexture(cgImage: cg, options: [
                        .SRGB: false,
                        .generateMipmaps: true,
                        .textureUsage: MTLTextureUsage.shaderRead.rawValue,
                    ])
                }
            }
            if let texURL = prop.urlValue, let tex = loadTexture(fromFileURL: texURL, srgb: srgb) {
                return tex
            }
            if let path = prop.stringValue, !path.isEmpty {
                let resolvedURL = path.hasPrefix("/")
                    ? URL(fileURLWithPath: path)
                    : url.deletingLastPathComponent().appendingPathComponent(path)
                if FileManager.default.fileExists(atPath: resolvedURL.path),
                   let tex = loadTexture(fromFileURL: resolvedURL, srgb: srgb) {
                    return tex
                }
            }
            return nil
        }

        func extractColorFactor(_ p: MDLMaterialProperty) -> SIMD4<Float>? {
            switch p.type {
            case .color:
                guard let c = p.color?.components, c.count >= 3 else { return nil }
                let a = Float(c.count >= 4 ? c[3] : 1)
                return SIMD4(Float(c[0]), Float(c[1]), Float(c[2]), a)
            case .float3:
                let f = p.float3Value
                return SIMD4(f.x, f.y, f.z, 1.0)
            case .float4:
                let f = p.float4Value
                return SIMD4(f.x, f.y, f.z, f.w > 0 ? f.w : 1.0)
            default:
                return nil
            }
        }

        func convertMaterial(_ mdlMat: MDLMaterial?) -> Int {
            guard let mdlMat else {
                if materials.isEmpty { materials.append(ModelMaterial()) }
                return 0
            }
            var mat = ModelMaterial(name: mdlMat.name.isEmpty ? "Material" : mdlMat.name, hasImportedPBR: true)
            var foundBaseFactor: SIMD4<Float>?
            for p in mdlMat.properties(with: .baseColor) {
                if mat.baseColorMap == nil {
                    mat.baseColorMap = extractTexture(p, srgb: true)
                }
                if foundBaseFactor == nil {
                    foundBaseFactor = extractColorFactor(p)
                }
            }
            if mat.baseColorMap != nil {
                // Keep albedo multiplier neutral when a texture map is bound so USD's default 0.18 fallback color does not crush the map.
                mat.baseColorFactor = SIMD4(1, 1, 1, 1)
            } else if let foundBaseFactor {
                mat.baseColorFactor = foundBaseFactor
            }

            var foundMetallic = false
            for p in mdlMat.properties(with: .metallic) {
                if !foundMetallic && p.type == .float {
                    mat.metallicFactor = p.floatValue
                    foundMetallic = true
                }
                if mat.metallicMap == nil {
                    mat.metallicMap = extractTexture(p, srgb: false)
                }
            }

            var foundRoughness = false
            for p in mdlMat.properties(with: .roughness) {
                if !foundRoughness && p.type == .float {
                    mat.roughnessFactor = p.floatValue
                    foundRoughness = true
                }
                if mat.roughnessMap == nil {
                    mat.roughnessMap = extractTexture(p, srgb: false)
                }
            }

            for p in mdlMat.properties(with: .tangentSpaceNormal) where mat.normalMap == nil {
                mat.normalMap = extractTexture(p, srgb: false)
            }

            var foundEmissive = false
            for p in mdlMat.properties(with: .emission) {
                if !foundEmissive, let c = extractColorFactor(p) {
                    mat.emissiveFactor = SIMD3(c.x, c.y, c.z)
                    foundEmissive = true
                }
                if mat.emissiveMap == nil {
                    mat.emissiveMap = extractTexture(p, srgb: true)
                }
            }
            let idx = materials.count
            materials.append(mat)
            return idx
        }

        func visitObject(_ obj: MDLObject, parentTransform: simd_float4x4) {
            let local = obj.transform?.matrix ?? matrix_identity_float4x4
            let world = parentTransform * local
            if let mesh = obj as? MDLMesh {
                if mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal, as: .float3) == nil {
                    mesh.addNormals(withAttributeNamed: MDLVertexAttributeNormal, creaseThreshold: 0.5)
                }
                let posData = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributePosition, as: .float3)
                let nrmData = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeNormal, as: .float3)
                let uvData = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeTextureCoordinate, as: .float2)
                let colData = mesh.vertexAttributeData(forAttributeNamed: MDLVertexAttributeColor, as: .float4)
                let normalMat = upperLeft3x3(world).inverse.transpose

                if let posData, mesh.vertexCount > 0 {
                    let baseVert = UInt32(vertices.count)
                    for vIdx in 0..<mesh.vertexCount {
                        let p = loadFloat3(from: posData, index: vIdx)
                        let wp = world * SIMD4(p, 1)
                        let rawN = nrmData.map { loadFloat3(from: $0, index: vIdx) } ?? .zero
                        let wn = simd_length_squared(rawN) > 1e-8 ? simd_normalize(normalMat * rawN) : .zero
                        let rawUV = uvData.map { loadFloat2(from: $0, index: vIdx) } ?? .zero
                        let uv = SIMD2<Float>(rawUV.x, 1.0 - rawUV.y)
                        let hasCol = colData != nil
                        let col = colData.map { loadFloat4(from: $0, index: vIdx) } ?? SIMD4<Float>(1, 1, 1, 1)
                        vertices.append(ModelVertex(position: SIMD3(wp.x, wp.y, wp.z), normal: wn, uv: uv, color: col, hasVertexColor: hasCol))
                    }

                    for case let sub as MDLSubmesh in (mesh.submeshes ?? [])
                    where sub.geometryType == .triangles || sub.geometryType == .quads || sub.geometryType == .variableTopology {
                        let startIdx = indices.count
                        let map = sub.indexBuffer.map()
                        let ptr = map.bytes
                        let elemStride = sub.indexType == .uint32 ? 4 : (sub.indexType == .uint16 ? 2 : 1)
                        let maxReadableIndices = min(sub.indexCount, sub.indexBuffer.length / max(elemStride, 1))
                        func readIdx(_ k: Int) -> UInt32 {
                            switch sub.indexType {
                            case .uint32: return ptr.load(fromByteOffset: k * 4, as: UInt32.self)
                            case .uint16: return UInt32(ptr.load(fromByteOffset: k * 2, as: UInt16.self))
                            default: return UInt32(ptr.load(fromByteOffset: k, as: UInt8.self))
                            }
                        }
                        if sub.geometryType == .triangles {
                            for k in 0..<maxReadableIndices {
                                indices.append(baseVert &+ readIdx(k))
                            }
                        } else if sub.geometryType == .quads {
                            var k = 0
                            while k + 3 < maxReadableIndices {
                                let i0 = baseVert &+ readIdx(k), i1 = baseVert &+ readIdx(k + 1)
                                let i2 = baseVert &+ readIdx(k + 2), i3 = baseVert &+ readIdx(k + 3)
                                indices.append(contentsOf: [i0, i1, i2, i0, i2, i3])
                                k += 4
                            }
                        } else if sub.geometryType == .variableTopology,
                                  let topo = sub.topology,
                                  let faceBuf = topo.faceTopology,
                                  topo.faceCount > 0 {
                            let faceMap = faceBuf.map()
                            let facePtr = faceMap.bytes
                            let fCount = min(topo.faceCount, faceBuf.length)
                            var offset = 0
                            for f in 0..<fCount {
                                let n = Int(facePtr.load(fromByteOffset: f, as: UInt8.self))
                                guard n > 0, offset + n <= maxReadableIndices else { break }
                                if n >= 3 {
                                    let i0 = baseVert &+ readIdx(offset)
                                    for m in 1..<(n - 1) {
                                        let i1 = baseVert &+ readIdx(offset + m)
                                        let i2 = baseVert &+ readIdx(offset + m + 1)
                                        indices.append(contentsOf: [i0, i1, i2])
                                    }
                                }
                                offset += n
                            }
                        }
                        let count = indices.count - startIdx
                        if count > 0 {
                            let matIdx = convertMaterial(sub.material)
                            submeshes.append(ModelSubmesh(indexOffset: startIdx, indexCount: count, materialIndex: matIdx))
                        }
                    }
                }
            }
            for child in obj.children.objects {
                visitObject(child, parentTransform: world)
            }
        }

        for i in 0..<asset.count {
            visitObject(asset.object(at: i), parentTransform: matrix_identity_float4x4)
        }
        return try finalizeScene(vertices: &vertices, indices: &indices, submeshes: submeshes, materials: materials, formatLabel: formatLabel)
    }

    // MARK: - Low-Level Binary Readers

    private static func upperLeft3x3(_ m: simd_float4x4) -> simd_float3x3 {
        simd_float3x3(
            SIMD3(m.columns.0.x, m.columns.0.y, m.columns.0.z),
            SIMD3(m.columns.1.x, m.columns.1.y, m.columns.1.z),
            SIMD3(m.columns.2.x, m.columns.2.y, m.columns.2.z)
        )
    }

    private static func loadFloat2(from attr: MDLVertexAttributeData, index: Int) -> SIMD2<Float> {
        let p = attr.dataStart.advanced(by: index * attr.stride)
        return p.bindMemory(to: SIMD2<Float>.self, capacity: 1).pointee
    }

    private static func loadFloat3(from attr: MDLVertexAttributeData, index: Int) -> SIMD3<Float> {
        let p = attr.dataStart.advanced(by: index * attr.stride)
        return SIMD3(
            p.load(fromByteOffset: 0, as: Float.self),
            p.load(fromByteOffset: 4, as: Float.self),
            p.load(fromByteOffset: 8, as: Float.self)
        )
    }

    private static func loadFloat4(from attr: MDLVertexAttributeData, index: Int) -> SIMD4<Float> {
        let p = attr.dataStart.advanced(by: index * attr.stride)
        return p.bindMemory(to: SIMD4<Float>.self, capacity: 1).pointee
    }

    static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    static func readFloat32LE(_ data: Data, at offset: Int) -> Float {
        Float(bitPattern: readUInt32LE(data, at: offset))
    }

    private static func readPLYScalarAsDouble(_ data: Data, cursor: inout Int, type: PLYScalarType, bigEndian: Bool) -> Double? {
        guard cursor + type.byteSize <= data.count else { return nil }
        let start = cursor
        cursor += type.byteSize

        func readUInt16() -> UInt16 {
            bigEndian
                ? (UInt16(data[start]) << 8) | UInt16(data[start + 1])
                : UInt16(data[start]) | (UInt16(data[start + 1]) << 8)
        }
        func readUInt32() -> UInt32 {
            bigEndian
                ? (UInt32(data[start]) << 24) | (UInt32(data[start + 1]) << 16) | (UInt32(data[start + 2]) << 8) | UInt32(data[start + 3])
                : UInt32(data[start]) | (UInt32(data[start + 1]) << 8) | (UInt32(data[start + 2]) << 16) | (UInt32(data[start + 3]) << 24)
        }
        func readUInt64() -> UInt64 {
            var v: UInt64 = 0
            if bigEndian {
                for i in 0..<8 { v = (v << 8) | UInt64(data[start + i]) }
            } else {
                for i in (0..<8).reversed() { v = (v << 8) | UInt64(data[start + i]) }
            }
            return v
        }

        switch type {
        case .int8: return Double(Int8(bitPattern: data[start]))
        case .uint8: return Double(data[start])
        case .int16: return Double(Int16(bitPattern: readUInt16()))
        case .uint16: return Double(readUInt16())
        case .int32: return Double(Int32(bitPattern: readUInt32()))
        case .uint32: return Double(readUInt32())
        case .float32: return Double(Float(bitPattern: readUInt32()))
        case .float64: return Double(bitPattern: readUInt64())
        }
    }

    private static func readPLYScalarAsInt(_ data: Data, cursor: inout Int, type: PLYScalarType, bigEndian: Bool) -> Int? {
        guard let d = readPLYScalarAsDouble(data, cursor: &cursor, type: type, bigEndian: bigEndian),
              d.isFinite else { return nil }
        return Int(finiteRounded: d, in: -50_000_000...50_000_000)
    }
}
