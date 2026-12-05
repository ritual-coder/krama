// GLSL to Metal Shading Language, through glslang (GLSL to SPIR-V) and SPIRV-Cross
// (SPIR-V to MSL). A plain C interface so Swift can call it.
#ifndef KRAMA_SHADER_CROSS_H
#define KRAMA_SHADER_CROSS_H

#ifdef __cplusplus
extern "C" {
#endif

/// Shader stages.
enum { KRAMA_STAGE_VERTEX = 0, KRAMA_STAGE_FRAGMENT = 1 };

/// Translate one GLSL stage to MSL. Loose `uniform` declarations are allowed and gathered
/// into one buffer. Returns 1 on success with `*msl` set; 0 on failure with `*log` set to
/// the compiler's messages. Free whichever string is set with `krama_cross_free`.
int krama_glsl_to_msl(const char *glsl, int stage, char **msl, char **log);

void krama_cross_free(char *text);

#ifdef __cplusplus
}
#endif
#endif
