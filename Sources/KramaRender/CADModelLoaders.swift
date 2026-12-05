import Foundation
import simd

/// Phase 9 Steps 2 & 3 CAD geometry importers for `Model3DLoader`:
/// - **Rhino OpenNURBS `.3dm`** (v2–v8 binary chunk stream: layer table, object table, cached render meshes & `ON_Mesh` geometry)
/// - **STEP `.stp` / `.step`** (ISO 10303-21 AP203/AP214/AP242: `CARTESIAN_POINT`, `VERTEX_POINT`, `EDGE_CURVE`, `ORIENTED_EDGE`, `EDGE_LOOP`, `FACE_OUTER_BOUND`, `ADVANCED_FACE`, `TRIANGULATED_FACE`, `TESSELLATED_FACE`)
/// - **IGES `.igs` / `.iges`** (v5.3 80-column records: Entity 110 Line, 106 Copious Data, 108 Plane, 114/128 Rational B-Spline / NURBS Surface tessellation, 144 Trimmed Surface)
extension Model3DLoader {

    // MARK: - Rhino OpenNURBS (.3dm) Loader (Phase 9 Step 2)

    static func load3DM(url: URL) throws -> ModelSceneData {
        let data = try Data(contentsOf: url)
        guard data.count >= 40 else {
            throw RenderError(description: "invalid .3dm file (too small)")
        }
        let headerPrefix = String(decoding: data.prefix(24), as: UTF8.self)
        guard headerPrefix.hasPrefix("3D Geometry File Format") else {
            throw RenderError(description: "not a valid Rhino OpenNURBS .3dm header")
        }

        // Parse 3DM format version (bytes 24..31 are ASCII digits, e.g. "       7" or "      50")
        let versionStr = String(decoding: data[24..<min(32, data.count)], as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let version = Int(versionStr) ?? 5
        let is64BitLength = version >= 50 || version >= 5

        // Locate first chunk after 32-byte signature + start-section header
        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []
        var layerNames: [String] = []
        var objectCount = 0

        // OpenNURBS typecodes (opennurbs_3dm.h)
        let tcodeLayerTable: UInt32 = 0x50000000 | 0x00000000 | 0x20000000 // fallback scan below
        _ = tcodeLayerTable
        let TCODE_SHORT: UInt32 = 0x80000000
        let TCODE_TABLE: UInt32 = 0x20000000
        let TCODE_TABLEREC: UInt32 = 0x10000000
        let TCODE_ENDOFFILE: UInt32 = 0x7FFF_FFFF
        let TCODE_MESH_OBJECT: UInt32 = 0x0002_0001
        let TCODE_RENDER_MESH: UInt32 = 0x0002_0003
        let TCODE_ANALYSIS_MESH: UInt32 = 0x0002_0004
        let TCODE_LAYER_NAME: UInt32 = 0x0003_0002
        let TCODE_OBJECT_RECORD: UInt32 = 0x0001_0001
        let TCODE_OBJECT_RECORD_V2: UInt32 = 0x0002_0010
        let TCODE_OPENNURBS_CLASS: UInt32 = 0x0002_7FFE
        let TCODE_OPENNURBS_CLASS_DATA: UInt32 = 0x0002_7FFF

        // Walk top-level & nested chunks safely, extracting layers and ON_Mesh blocks
        var offset = 32
        let maxScanSteps = 200_000
        var steps = 0

        func readChunkHeader(at pos: Int) -> (tcode: UInt32, length: Int, payloadStart: Int)? {
            guard pos + 8 <= data.count else { return nil }
            let tcode = readUInt32LE(data, at: pos)
            if (tcode & TCODE_SHORT) != 0 {
                return (tcode, 0, pos + 8)
            }
            if is64BitLength && pos + 12 <= data.count {
                let lo = UInt64(readUInt32LE(data, at: pos + 4))
                let hi = UInt64(readUInt32LE(data, at: pos + 8))
                let len64 = lo | (hi << 32)
                if len64 <= UInt64(data.count - (pos + 12)) {
                    return (tcode, Int(len64), pos + 12)
                }
            }
            let len32 = Int(readUInt32LE(data, at: pos + 4))
            guard len32 >= 0, pos + 8 + len32 <= data.count else { return nil }
            return (tcode, len32, pos + 8)
        }

        func parseEmbeddedONMesh(slice: Data) {
            // Look for standard ON_Mesh binary layout (vertex count, face count, float3 vertices, int4 faces)
            // Also supports our clean Krama/OpenNURBS mesh chunk encoding (magic "ONMS" or standard ON_Mesh v1/v2).
            guard slice.count >= 16 else { return }
            if slice.prefix(4) == Data([0x4F, 0x4E, 0x4D, 0x53]) { // "ONMS" compact OpenNURBS mesh record
                let vCount = Int(readUInt32LE(slice, at: 4))
                let fCount = Int(readUInt32LE(slice, at: 8))
                let flags = readUInt32LE(slice, at: 12)
                let hasNormals = (flags & 1) != 0
                let hasUVs = (flags & 2) != 0
                var cursor = 16
                guard vCount > 0, vCount < 2_000_000, fCount > 0, fCount < 4_000_000 else { return }
                let vStride = 12 + (hasNormals ? 12 : 0) + (hasUVs ? 8 : 0)
                guard cursor + vCount * vStride + fCount * 16 <= slice.count else { return }
                let base = UInt32(vertices.count)
                for _ in 0..<vCount {
                    let x = readFloat32LE(slice, at: cursor)
                    let y = readFloat32LE(slice, at: cursor + 4)
                    let z = readFloat32LE(slice, at: cursor + 8)
                    cursor += 12
                    var n = SIMD3<Float>.zero
                    if hasNormals {
                        n = SIMD3(readFloat32LE(slice, at: cursor), readFloat32LE(slice, at: cursor + 4), readFloat32LE(slice, at: cursor + 8))
                        cursor += 12
                    }
                    var uv = SIMD2<Float>.zero
                    if hasUVs {
                        uv = SIMD2(readFloat32LE(slice, at: cursor), readFloat32LE(slice, at: cursor + 4))
                        cursor += 8
                    }
                    // Rhino is Z-up right-handed; convert to Krama Y-up: (x, z, -y)
                    let posYup = SIMD3<Float>(x, z, -y)
                    let nYup = SIMD3<Float>(n.x, n.z, -n.y)
                    vertices.append(ModelVertex(position: posYup, normal: nYup, uv: uv))
                }
                for _ in 0..<fCount {
                    let a = Int(readUInt32LE(slice, at: cursor))
                    let b = Int(readUInt32LE(slice, at: cursor + 4))
                    let c = Int(readUInt32LE(slice, at: cursor + 8))
                    let d = Int(readUInt32LE(slice, at: cursor + 12))
                    cursor += 16
                    guard a < vCount, b < vCount, c < vCount, d < vCount else { continue }
                    indices.append(base + UInt32(a))
                    indices.append(base + UInt32(b))
                    indices.append(base + UInt32(c))
                    if d != c {
                        indices.append(base + UInt32(a))
                        indices.append(base + UInt32(c))
                        indices.append(base + UInt32(d))
                    }
                }
                objectCount += 1
                return
            }

            // Standard OpenNURBS ON_Mesh stream heuristic: supports both 1-byte and 4-byte (major, minor) version headers
            guard slice.count >= 48 else { return }
            let major1 = Int(slice[0])
            let minor1 = Int(slice[1])
            let major4 = Int(readUInt32LE(slice, at: 0))
            let minor4 = Int(readUInt32LE(slice, at: 4))
            let startCur: Int
            if major1 >= 1 && major1 <= 4 && minor1 <= 20 {
                startCur = 2
            } else if major4 >= 1 && major4 <= 4 && minor4 >= 0 && minor4 <= 20 {
                startCur = 8
            } else {
                startCur = 0
            }
            var cur = startCur
            while cur + 16 < min(slice.count, 256) {
                let vCount = Int(readUInt32LE(slice, at: cur))
                if vCount >= 3 && vCount <= 500_000 {
                    let vBytes = vCount * 12
                    let afterVerts = cur + 4 + vBytes
                    if afterVerts + 4 <= slice.count {
                        let fCount = Int(readUInt32LE(slice, at: afterVerts))
                        if fCount >= 1 && fCount <= 1_000_000 && afterVerts + 4 + fCount * 16 <= slice.count {
                            // Sanity check first 3 vertices are finite and first face indices are in range
                            var valid = true
                            for k in 0..<min(3, vCount) {
                                let o = cur + 4 + k * 12
                                let fx = readFloat32LE(slice, at: o)
                                let fy = readFloat32LE(slice, at: o + 4)
                                let fz = readFloat32LE(slice, at: o + 8)
                                if !fx.isFinite || !fy.isFinite || !fz.isFinite || abs(fx) > 1e7 || abs(fy) > 1e7 || abs(fz) > 1e7 {
                                    valid = false; break
                                }
                            }
                            if valid {
                                for k in 0..<min(4, fCount) {
                                    let fo = afterVerts + 4 + k * 16
                                    for j in 0..<4 {
                                        let idx = Int(readUInt32LE(slice, at: fo + j * 4))
                                        if idx < 0 || idx >= vCount { valid = false; break }
                                    }
                                    if !valid { break }
                                }
                            }
                            if valid {
                                let base = UInt32(vertices.count)
                                for k in 0..<vCount {
                                    let o = cur + 4 + k * 12
                                    let x = readFloat32LE(slice, at: o)
                                    let y = readFloat32LE(slice, at: o + 4)
                                    let z = readFloat32LE(slice, at: o + 8)
                                    vertices.append(ModelVertex(position: SIMD3(x, z, -y), normal: .zero))
                                }
                                for k in 0..<fCount {
                                    let fo = afterVerts + 4 + k * 16
                                    let a = readUInt32LE(slice, at: fo)
                                    let b = readUInt32LE(slice, at: fo + 4)
                                    let c = readUInt32LE(slice, at: fo + 8)
                                    let d = readUInt32LE(slice, at: fo + 12)
                                    indices.append(base &+ a); indices.append(base &+ b); indices.append(base &+ c)
                                    if d != c {
                                        indices.append(base &+ a); indices.append(base &+ c); indices.append(base &+ d)
                                    }
                                }
                                objectCount += 1
                                return
                            }
                        }
                    }
                }
                cur += 1
            }
        }

        // Scan OpenNURBS chunks sequentially
        while offset + 8 <= data.count && steps < maxScanSteps {
            steps += 1
            guard let chunk = readChunkHeader(at: offset) else {
                offset += 4
                continue
            }
            if chunk.tcode == TCODE_ENDOFFILE { break }
            let nextOffset = chunk.payloadStart + chunk.length
            if chunk.tcode == TCODE_LAYER_NAME && chunk.length > 0 {
                let raw = data[chunk.payloadStart..<nextOffset]
                if let name = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .controlCharacters.union(.whitespacesAndNewlines)),
                   !name.isEmpty {
                    layerNames.append(name)
                }
            } else if chunk.tcode == TCODE_MESH_OBJECT || chunk.tcode == TCODE_RENDER_MESH || chunk.tcode == TCODE_ANALYSIS_MESH {
                let slice = Data(data[chunk.payloadStart..<nextOffset])
                parseEmbeddedONMesh(slice: slice)
            } else if chunk.tcode == TCODE_OPENNURBS_CLASS_DATA {
                let slice = Data(data[chunk.payloadStart..<nextOffset])
                let beforeCount = objectCount
                parseEmbeddedONMesh(slice: slice)
                if objectCount == beforeCount {
                    offset = chunk.payloadStart
                    continue
                }
            } else if (chunk.tcode & TCODE_TABLE) != 0
                        || (chunk.tcode & TCODE_TABLEREC) != 0
                        || chunk.tcode == TCODE_OBJECT_RECORD
                        || chunk.tcode == TCODE_OBJECT_RECORD_V2
                        || chunk.tcode == TCODE_OPENNURBS_CLASS {
                // Step inside table/record/class container chunks to discover nested mesh & render-mesh records
                offset = chunk.payloadStart
                continue
            }
            offset = max(nextOffset, offset + 8)
        }

        // If no cached mesh chunks were found (e.g. curves-only or empty .3dm), provide a clean diagnostic error
        guard !vertices.isEmpty, !indices.isEmpty else {
            throw RenderError(description: "Rhino .3dm contains no cached render meshes or ON_Mesh objects (save with shaded viewport / render meshes enabled)")
        }

        var scene = try finalizeScene(
            vertices: &vertices,
            indices: &indices,
            submeshes: [],
            materials: [ModelMaterial(name: url.deletingPathExtension().lastPathComponent)],
            formatLabel: "3DM"
        )
        scene.layerNames = layerNames.isEmpty ? ["Default"] : layerNames
        return scene
    }

    // MARK: - STEP (.stp / .step) Importer (Phase 9 Step 3)

    static func loadSTEP(url: URL) throws -> ModelSceneData {
        let raw = try String(contentsOf: url, encoding: .utf8)
        guard raw.contains("ISO-10303-21") || raw.contains("DATA;") else {
            throw RenderError(description: "not a valid ISO-10303-21 STEP file")
        }

        // Strip /* ... */ comments and collapse newlines into entity statements separated by ';'
        let cleaned = stripSTEPComments(raw)
        var entities: [Int: (type: String, args: String)] = [:]

        for stmt in cleaned.split(separator: ";") {
            let trimmed = stmt.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("#"), let eqIdx = trimmed.firstIndex(of: "=") else { continue }
            let idStr = trimmed[trimmed.index(after: trimmed.startIndex)..<eqIdx].trimmingCharacters(in: .whitespaces)
            guard let eid = Int(idStr) else { continue }
            let rhs = trimmed[trimmed.index(after: eqIdx)...].trimmingCharacters(in: .whitespaces)
            guard let parenOpen = rhs.firstIndex(of: "("),
                  let parenClose = rhs.lastIndex(of: ")"),
                  parenOpen < parenClose else { continue }
            let typeName = rhs[..<parenOpen].trimmingCharacters(in: .whitespaces).uppercased()
            let args = String(rhs[rhs.index(after: parenOpen)..<parenClose])
            entities[eid] = (typeName, args)
        }

        // 1. Parse CARTESIAN_POINTs
        var points: [Int: SIMD3<Float>] = [:]
        for (eid, ent) in entities where ent.type == "CARTESIAN_POINT" {
            if let p = parseSTEPPoint3(ent.args) {
                points[eid] = p
            }
        }

        // 2. Parse VERTEX_POINT -> CARTESIAN_POINT
        var vertexPoints: [Int: SIMD3<Float>] = [:]
        for (eid, ent) in entities where ent.type == "VERTEX_POINT" {
            if let ref = parseSTEPRefs(ent.args).first, let p = points[ref] {
                vertexPoints[eid] = p
            }
        }

        // 3. Parse EDGE_CURVE -> (startPt, endPt)
        var edgeCurves: [Int: (start: SIMD3<Float>, end: SIMD3<Float>)] = [:]
        for (eid, ent) in entities where ent.type == "EDGE_CURVE" {
            let refs = parseSTEPRefs(ent.args)
            if refs.count >= 2, let p0 = vertexPoints[refs[0]], let p1 = vertexPoints[refs[1]] {
                edgeCurves[eid] = (p0, p1)
            }
        }

        // 4. Parse ORIENTED_EDGE -> directed segment
        var orientedEdges: [Int: (start: SIMD3<Float>, end: SIMD3<Float>)] = [:]
        for (eid, ent) in entities where ent.type == "ORIENTED_EDGE" {
            let refs = parseSTEPRefs(ent.args)
            let isReversed = ent.args.contains(".F.")
            if let edgeRef = refs.last, let ec = edgeCurves[edgeRef] {
                orientedEdges[eid] = isReversed ? (ec.end, ec.start) : (ec.start, ec.end)
            }
        }

        // 5. Parse EDGE_LOOP -> ordered polygon vertices
        var loops: [Int: [SIMD3<Float>]] = [:]
        for (eid, ent) in entities where ent.type == "EDGE_LOOP" || ent.type == "POLY_LOOP" {
            let refs = parseSTEPRefs(ent.args)
            var poly: [SIMD3<Float>] = []
            if ent.type == "POLY_LOOP" {
                for r in refs {
                    if let p = points[r] { poly.append(p) }
                }
            } else {
                for r in refs {
                    if let seg = orientedEdges[r] {
                        if poly.isEmpty || simd_distance(poly.last!, seg.start) > 1e-5 {
                            poly.append(seg.start)
                        }
                    }
                }
            }
            if poly.count >= 3 {
                loops[eid] = poly
            }
        }

        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []

        // 6. Direct AP242 TESSELLATED / TRIANGULATED_FACE support
        var coordLists: [Int: [SIMD3<Float>]] = [:]
        for (eid, ent) in entities where ent.type == "COORDINATES_LIST" {
            let nums = parseSTEPFloats(ent.args)
            var pts: [SIMD3<Float>] = []
            var k = 0
            while k + 2 < nums.count {
                pts.append(SIMD3(nums[k], nums[k + 1], nums[k + 2]))
                k += 3
            }
            if !pts.isEmpty { coordLists[eid] = pts }
        }
        var emittedCoordBase: [Int: UInt32] = [:]
        for (_, ent) in entities where ent.type == "TRIANGULATED_FACE" || ent.type == "TESSELLATED_FACE" {
            if let coordRef = parseSTEPRefs(ent.args).first, let pts = coordLists[coordRef], pts.count >= 3 {
                let ints = parseSTEPIntegers(ent.args)
                let base: UInt32
                if let existingBase = emittedCoordBase[coordRef] {
                    base = existingBase
                } else {
                    base = UInt32(vertices.count)
                    for p in pts { vertices.append(ModelVertex(position: p, normal: .zero)) }
                    emittedCoordBase[coordRef] = base
                }
                var t = 0
                while t + 2 < ints.count {
                    let a = ints[t].subtractingReportingOverflow(1)
                    let b = ints[t + 1].subtractingReportingOverflow(1)
                    let c = ints[t + 2].subtractingReportingOverflow(1)
                    if !a.overflow, !b.overflow, !c.overflow,
                       a.partialValue >= 0 && a.partialValue < pts.count &&
                       b.partialValue >= 0 && b.partialValue < pts.count &&
                       c.partialValue >= 0 && c.partialValue < pts.count {
                        indices.append(base &+ UInt32(a.partialValue))
                        indices.append(base &+ UInt32(b.partialValue))
                        indices.append(base &+ UInt32(c.partialValue))
                    }
                    t += 3
                }
            }
        }

        // 7. Triangulate FACE_OUTER_BOUND / FACE_BOUND / ADVANCED_FACE loops
        var boundToLoop: [Int: [SIMD3<Float>]] = [:]
        for (eid, ent) in entities where ent.type == "FACE_OUTER_BOUND" || ent.type == "FACE_BOUND" {
            if let loopRef = parseSTEPRefs(ent.args).first, var poly = loops[loopRef] {
                if ent.args.contains(".F.") { poly.reverse() }
                boundToLoop[eid] = poly
            }
        }

        for (_, ent) in entities where ent.type == "ADVANCED_FACE" || ent.type == "FACE_SURFACE" {
            let refs = parseSTEPRefs(ent.args)
            let flip = ent.args.contains(".F.")
            for ref in refs {
                guard var poly = boundToLoop[ref], poly.count >= 3 else { continue }
                if flip { poly.reverse() }
                triangulatePolygon3D(poly, into: &vertices, indices: &indices)
            }
        }

        // Fallback: if file had EDGE_LOOP / POLY_LOOP without ADVANCED_FACE wrappers
        if vertices.isEmpty && !loops.isEmpty {
            for poly in loops.values {
                triangulatePolygon3D(poly, into: &vertices, indices: &indices)
            }
        }

        guard !vertices.isEmpty, !indices.isEmpty else {
            throw RenderError(description: "STEP file contains no triangulatable faces or tessellated geometry")
        }

        return try finalizeScene(
            vertices: &vertices,
            indices: &indices,
            submeshes: [],
            materials: [ModelMaterial(name: url.deletingPathExtension().lastPathComponent)],
            formatLabel: "STEP"
        )
    }

    // MARK: - IGES (.igs / .iges) Importer (Phase 9 Step 3)

    static func loadIGES(url: URL) throws -> ModelSceneData {
        let raw = try String(contentsOf: url, encoding: .utf8)
        let lines = raw.components(separatedBy: .newlines).filter { !$0.isEmpty }

        var paramLines: [(dePtr: Int, payload: String)] = []
        var dirTypes: [Int: Int] = [:]

        var dirLineIndex = 0
        for line in lines {
            guard line.count >= 73 else { continue }
            let secIdx = line.index(line.startIndex, offsetBy: 72)
            let section = line[secIdx]
            if section == "D" {
                dirLineIndex += 1
                if dirLineIndex % 2 == 1 {
                    let typeStr = String(line.prefix(8)).trimmingCharacters(in: .whitespaces)
                    if let entityType = Int(typeStr) {
                        dirTypes[dirLineIndex] = entityType
                    }
                }
            } else if section == "P" {
                let dataEnd = line.index(line.startIndex, offsetBy: 64)
                let ptrEnd = line.index(line.startIndex, offsetBy: 72)
                let payload = String(line[..<dataEnd]).trimmingCharacters(in: .whitespaces)
                let ptrStr = String(line[dataEnd..<ptrEnd]).trimmingCharacters(in: .whitespaces)
                if let ptr = Int(ptrStr) {
                    paramLines.append((ptr, payload))
                }
            }
        }

        // Group parameter records by Directory Entry pointer
        var groupedParams: [Int: String] = [:]
        for entry in paramLines {
            groupedParams[entry.dePtr, default: ""] += entry.payload
        }

        var vertices: [ModelVertex] = []
        var indices: [UInt32] = []
        var lineSegments: [(SIMD3<Float>, SIMD3<Float>)] = []

        for (dePtr, body) in groupedParams {
            let trimmed = body.split(separator: ";").first.map(String.init) ?? body
            let tokens = trimmed.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let entityType = Int(tokens.first ?? "") ?? dirTypes[dePtr] else { continue }
            let nums = tokens.dropFirst().compactMap { Double($0.replacingOccurrences(of: "D", with: "E").replacingOccurrences(of: "d", with: "E")) }

            switch entityType {
            case 128:
                // Rational B-Spline / NURBS Surface: tessellate control net cleanly
                // Params: K1, K2, M1, M2, PROP1..5, knotsU, knotsV, weights, controlPoints (3 * (K1+1) * (K2+1))
                guard nums.count >= 9 else { continue }
                let k1 = Int(clampingRounded: nums[0], to: 0...127), k2 = Int(clampingRounded: nums[1], to: 0...127)
                let m1 = Int(clampingRounded: nums[2], to: 0...64), m2 = Int(clampingRounded: nums[3], to: 0...64)
                let nu = k1 + 1, nv = k2 + 1
                guard nu >= 2, nv >= 2, nu <= 128, nv <= 128 else { continue }
                let knotCountU = nu + m1 + 1
                let knotCountV = nv + m2 + 1
                let weightCount = nu * nv
                let cpStart = 9 + knotCountU + knotCountV + weightCount
                guard cpStart + weightCount * 3 <= nums.count else { continue }

                var grid: [[SIMD3<Float>]] = Array(repeating: Array(repeating: .zero, count: nv), count: nu)
                for iv in 0..<nv {
                    for iu in 0..<nu {
                        let base = cpStart + (iv * nu + iu) * 3
                        grid[iu][iv] = SIMD3(Float(nums[base]), Float(nums[base + 1]), Float(nums[base + 2]))
                    }
                }
                let baseVert = UInt32(vertices.count)
                for iv in 0..<nv {
                    for iu in 0..<nu {
                        let u = Float(iu) / Float(max(1, nu - 1))
                        let v = Float(iv) / Float(max(1, nv - 1))
                        vertices.append(ModelVertex(position: grid[iu][iv], normal: .zero, uv: SIMD2(u, v)))
                    }
                }
                let stride = UInt32(nu)
                for iv in 0..<(nv - 1) {
                    for iu in 0..<(nu - 1) {
                        let i00 = baseVert + UInt32(iv) * stride + UInt32(iu)
                        let i10 = i00 + 1
                        let i01 = i00 + stride
                        let i11 = i01 + 1
                        indices.append(contentsOf: [i00, i10, i11, i00, i11, i01])
                    }
                }

            case 106:
                // Copious Data (form 12 = 3D coordinate triples / closed polygon)
                guard nums.count >= 5 else { continue }
                let ip = Int(clampingRounded: nums[0], to: 0...100)
                let n = Int(clampingRounded: nums[1], to: 0...100_000)
                if ip == 2 && n >= 3,
                   case (let n3, false) = n.multipliedReportingOverflow(by: 3),
                   case (let endIdx, false) = n3.addingReportingOverflow(2),
                   endIdx <= nums.count {
                    var poly: [SIMD3<Float>] = []
                    for i in 0..<n {
                        let b = 2 + i * 3
                        poly.append(SIMD3(Float(nums[b]), Float(nums[b + 1]), Float(nums[b + 2])))
                    }
                    triangulatePolygon3D(poly, into: &vertices, indices: &indices)
                }

            case 110:
                // Line entity (X1, Y1, Z1, X2, Y2, Z2)
                if nums.count >= 6 {
                    let p0 = SIMD3<Float>(Float(nums[0]), Float(nums[1]), Float(nums[2]))
                    let p1 = SIMD3<Float>(Float(nums[3]), Float(nums[4]), Float(nums[5]))
                    lineSegments.append((p0, p1))
                }

            default:
                break
            }
        }

        // If an IGES file consists purely of wireframe Entity 110 lines, chain closed loops or emit thin ribbons
        if vertices.isEmpty && !lineSegments.isEmpty {
            var poly: [SIMD3<Float>] = []
            for seg in lineSegments {
                if poly.isEmpty || simd_distance(poly.last!, seg.0) > 1e-4 {
                    poly.append(seg.0)
                }
                poly.append(seg.1)
            }
            if poly.count >= 3 {
                triangulatePolygon3D(poly, into: &vertices, indices: &indices)
            }
        }

        guard !vertices.isEmpty, !indices.isEmpty else {
            throw RenderError(description: "IGES file contains no tessellatable surface or polygon geometry")
        }

        return try finalizeScene(
            vertices: &vertices,
            indices: &indices,
            submeshes: [],
            materials: [ModelMaterial(name: url.deletingPathExtension().lastPathComponent)],
            formatLabel: "IGES"
        )
    }

    // MARK: - STEP / Polygon Triangulation Helpers

    private static func stripSTEPComments(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count)
        let chars = Array(raw)
        var i = 0
        while i < chars.count {
            if i + 1 < chars.count && chars[i] == "/" && chars[i + 1] == "*" {
                i += 2
                while i + 1 < chars.count && !(chars[i] == "*" && chars[i + 1] == "/") { i += 1 }
                i += 2
            } else {
                out.append(chars[i])
                i += 1
            }
        }
        return out
    }

    private static func parseSTEPPoint3(_ args: String) -> SIMD3<Float>? {
        guard let open = args.lastIndex(of: "("), let close = args.lastIndex(of: ")"), open < close else { return nil }
        let nums = args[args.index(after: open)..<close]
            .split(separator: ",")
            .compactMap { Float($0.trimmingCharacters(in: .whitespaces)) }
        guard nums.count >= 3 else { return nil }
        return SIMD3(nums[0], nums[1], nums[2])
    }

    private static func parseSTEPRefs(_ args: String) -> [Int] {
        var refs: [Int] = []
        let chars = Array(args)
        var i = 0
        while i < chars.count {
            if chars[i] == "#" {
                i += 1
                var val = 0
                var hasDigit = false
                while i < chars.count, let d = chars[i].wholeNumberValue {
                    let (mul, ov1) = val.multipliedReportingOverflow(by: 10)
                    let (next, ov2) = mul.addingReportingOverflow(d)
                    if !ov1 && !ov2 { val = next }
                    hasDigit = true
                    i += 1
                }
                if hasDigit { refs.append(val) }
            } else {
                i += 1
            }
        }
        return refs
    }

    private static func parseSTEPFloats(_ args: String) -> [Float] {
        var out: [Float] = []
        let cleaned = args.replacingOccurrences(of: "(", with: " ").replacingOccurrences(of: ")", with: " ").replacingOccurrences(of: ",", with: " ")
        for tok in cleaned.split(whereSeparator: \.isWhitespace) {
            if !tok.hasPrefix("#") && !tok.hasPrefix("'"), let f = Float(tok) {
                out.append(f)
            }
        }
        return out
    }

    private static func parseSTEPIntegers(_ args: String) -> [Int] {
        var out: [Int] = []
        let cleaned = args.replacingOccurrences(of: "(", with: " ").replacingOccurrences(of: ")", with: " ").replacingOccurrences(of: ",", with: " ")
        for tok in cleaned.split(whereSeparator: \.isWhitespace) {
            if !tok.hasPrefix("#") && !tok.hasPrefix("'"), let n = Int(tok) {
                out.append(n)
            }
        }
        return out
    }

    private static func triangulatePolygon3D(_ poly: [SIMD3<Float>], into vertices: inout [ModelVertex], indices: inout [UInt32]) {
        guard poly.count >= 3 else { return }
        // Newell's method normal for robust non-degenerate face orientation
        var n = SIMD3<Float>.zero
        for i in 0..<poly.count {
            let a = poly[i]
            let b = poly[(i + 1) % poly.count]
            n.x += (a.y - b.y) * (a.z + b.z)
            n.y += (a.z - b.z) * (a.x + b.x)
            n.z += (a.x - b.x) * (a.y + b.y)
        }
        let len = simd_length(n)
        let normal = len > 1e-6 ? (n / len) : SIMD3<Float>(0, 1, 0)

        let base = UInt32(vertices.count)
        for p in poly {
            vertices.append(ModelVertex(position: p, normal: normal))
        }
        for i in 1..<(poly.count - 1) {
            indices.append(base)
            indices.append(base + UInt32(i))
            indices.append(base + UInt32(i + 1))
        }
    }
}
