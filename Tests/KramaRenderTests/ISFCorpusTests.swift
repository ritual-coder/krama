import Foundation
import KramaCore
import Metal
import Testing
@testable import KramaRender

/// Every shader of the official ISF collection (Vendor/ISF-Files, MIT, from Vidvox) opened as
/// a node and drawn once. Prints the failures grouped by cause; `KRAMA_ISF_REPORT` names a
/// file to write the full list to.
@MainActor @Test func officialISFShadersOpenAndDraw() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let folder = root.appendingPathComponent("Vendor/ISF-Files/ISF")
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "fs" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    try #require(files.count > 300)
    let context = try RenderContext()
    var failures: [(String, String)] = []
    for file in files {
        do {
            let node = try ShaderNode(id: NodeID(), url: file, context: context)
            node.stop()
            node.setPixelSize(width: 64, height: 36)
            try renderAndWait(node, context)
            if let error = node.errorText { failures.append((file.lastPathComponent, error)) }
        } catch {
            failures.append((file.lastPathComponent, "\(error)".replacingOccurrences(of: file.lastPathComponent + ": ", with: "")))
        }
    }
    var causes: [String: Int] = [:]
    for (_, error) in failures {
        let key = error.replacingOccurrences(of: "line \\d+: ", with: "", options: .regularExpression).prefix(70)
        causes[String(key), default: 0] += 1
    }
    print("ISF corpus: \(files.count - failures.count) of \(files.count) open and draw")
    for (cause, count) in causes.sorted(by: { $0.value > $1.value }) { print("  \(count)  \(cause)") }
    #expect(failures.isEmpty, "\(failures.map { "\($0.0): \($0.1)" }.joined(separator: "\n"))")
    if let report = ProcessInfo.processInfo.environment["KRAMA_ISF_REPORT"] {
        try failures.map { "\($0.0)\t\($0.1)" }.joined(separator: "\n").write(toFile: report, atomically: true, encoding: .utf8)
    }
}
