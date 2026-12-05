import KramaShaderCross

/// GLSL to Metal Shading Language (glslang, then SPIRV-Cross). The entry point in the
/// result is named `main0`. Loose `uniform` values are gathered into one buffer.
public enum ShaderCross {
    public enum Stage { case vertex, fragment }

    /// Throws `RenderError` with the compiler's messages when the GLSL has errors.
    public static func metal(fromGLSL glsl: String, stage: Stage) throws -> String {
        var msl: UnsafeMutablePointer<CChar>?, log: UnsafeMutablePointer<CChar>?
        let ok = krama_glsl_to_msl(glsl, stage == .vertex ? Int32(KRAMA_STAGE_VERTEX) : Int32(KRAMA_STAGE_FRAGMENT), &msl, &log)
        defer { krama_cross_free(msl); krama_cross_free(log) }
        guard ok == 1, let msl else {
            throw RenderError(description: log.map { String(cString: $0) } ?? "GLSL translation failed")
        }
        return String(cString: msl)
    }
}
