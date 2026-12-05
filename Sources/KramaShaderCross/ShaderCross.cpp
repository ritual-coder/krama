#include "KramaShaderCross.h"

#include <cstdlib>
#include <cstring>
#include <mutex>
#include <string>
#include <vector>

#include "glslang/Public/ResourceLimits.h"
#include "glslang/Public/ShaderLang.h"
#include "SPIRV/GlslangToSpv.h"
#include "spirv_msl.hpp"

static char *copy(const std::string &text) { return strdup(text.c_str()); }

int krama_glsl_to_msl(const char *glsl, int stage, char **msl, char **log) {
    static std::mutex compiler_mutex;
    std::lock_guard<std::mutex> lock(compiler_mutex);
    *msl = nullptr;
    *log = nullptr;
    static std::once_flag started;
    std::call_once(started, [] { glslang::InitializeProcess(); });

    const EShLanguage language = stage == KRAMA_STAGE_VERTEX ? EShLangVertex : EShLangFragment;
    glslang::TShader shader(language);
    shader.setStrings(&glsl, 1);
    // Vulkan-style GLSL with the relaxed rules: loose `uniform float x;` declarations (as in
    // Shadertoy and ISF code) are gathered into one block instead of being errors.
    shader.setEnvInput(glslang::EShSourceGlsl, language, glslang::EShClientVulkan, 100);
    shader.setEnvClient(glslang::EShClientVulkan, glslang::EShTargetVulkan_1_0);
    shader.setEnvTarget(glslang::EShTargetSpv, glslang::EShTargetSpv_1_0);
    shader.setEnvInputVulkanRulesRelaxed();
    shader.setGlobalUniformBlockName("KramaUniforms");
    shader.setAutoMapLocations(true);
    shader.setAutoMapBindings(true);
    const auto messages = static_cast<EShMessages>(EShMsgSpvRules | EShMsgVulkanRules);
    if (!shader.parse(GetDefaultResources(), 450, ENoProfile, false, false, messages)) {
        *log = copy(shader.getInfoLog());
        return 0;
    }
    glslang::TProgram program;
    program.addShader(&shader);
    if (!program.link(messages) || !program.mapIO()) {
        *log = copy(program.getInfoLog());
        return 0;
    }
    std::vector<uint32_t> spirv;
    glslang::GlslangToSpv(*program.getIntermediate(language), spirv);

    try {
        spirv_cross::CompilerMSL compiler(std::move(spirv));
        auto options = compiler.get_msl_options();
        options.platform = spirv_cross::CompilerMSL::Options::macOS;
        options.set_msl_version(2, 1);
        compiler.set_msl_options(options);
        *msl = copy(compiler.compile());
        return 1;
    } catch (const std::exception &error) {
        *log = copy(error.what());
        return 0;
    }
}

void krama_cross_free(char *text) { free(text); }
