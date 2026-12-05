// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Krama",
    platforms: [.macOS(.v15)],
    products: [
        // The app binary is named `krama`: macOS shows the process name as the app menu title.
        .executable(name: "krama", targets: ["KramaApp"]),
        .executable(name: "krm", targets: ["krm"]),
    ],
    dependencies: [
        // Fabric-Project/Satin (MIT, pinned at ff825e4945ca19277355eda69831b9b19aad1533).
        .package(path: "Vendor/Satin"),
    ],
    targets: [
        // Upstream libghostty-vt build, pinned in Vendor/ (tracked in Vendor/DEPS.json).
        .binaryTarget(name: "GhosttyVt", path: "Vendor/ghostty-vt.xcframework"),

        // Shader translation for .glsl and ISF: glslang (GLSL to SPIR-V) and SPIRV-Cross
        // (SPIR-V to Metal), sources pinned in Vendor/ at Vulkan SDK 1.4.363.0, built here
        // with only the parts Krama uses (no HLSL, no optimizer).
        .target(name: "Glslang", path: "Vendor/glslang", exclude: ["gtests", "StandAlone", "Test", "External", "ndk_test", "kokoro", "build_overrides",
                                                                     "glslang/OSDependent/Windows", "glslang/OSDependent/Web", "glslang/HLSL"],
                sources: glslangSources, publicHeadersPath: "krama-generated",
                cxxSettings: [.headerSearchPath("."), .define("ENABLE_SPIRV"), .define("ENABLE_OPT", to: "0"),
                              .define("GLSLANG_OSINCLUDE_UNIX"), .unsafeFlags(["-w"])]),
        .target(name: "SpirvCross", path: "Vendor/SPIRV-Cross", exclude: ["main.cpp", "samples", "shaders", "reference"],
                sources: ["spirv_cross.cpp", "spirv_parser.cpp", "spirv_cross_parsed_ir.cpp", "spirv_cfg.cpp",
                          "spirv_glsl.cpp", "spirv_msl.cpp"],
                publicHeadersPath: "krama-include", cxxSettings: [.unsafeFlags(["-w"])]),
        .target(name: "KramaShaderCross", dependencies: ["Glslang", "SpirvCross"],
                cxxSettings: [.headerSearchPath("../../Vendor/glslang"), .headerSearchPath("../../Vendor/glslang/krama-generated"),
                              .headerSearchPath("../../Vendor/SPIRV-Cross"), .define("ENABLE_SPIRV"), .define("ENABLE_OPT", to: "0")]),

        // Code colouring for the shader editor: Tree-sitter 0.27.2 and its GLSL grammar 0.2.0,
        // sources pinned in Vendor/ (checksums tracked in Vendor/DEPS.json).
        .target(name: "TreeSitter", path: "Vendor/tree-sitter/lib", sources: ["src/lib.c"], publicHeadersPath: "include",
                cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "TreeSitterGLSL", dependencies: ["TreeSitter"], path: "Vendor/tree-sitter-glsl", sources: ["src/parser.c"],
                publicHeadersPath: "krama-include", cSettings: [.headerSearchPath("src"), .unsafeFlags(["-w"])]),
        .target(name: "KramaCode", dependencies: ["TreeSitter", "TreeSitterGLSL"]),

        // Syphon-Framework (BSD-licensed, sources pinned in Vendor/Syphon).
        .target(name: "Syphon", path: "Vendor/Syphon",
                exclude: ["SyphonMetalShaders.metal", "License.txt"],
                publicHeadersPath: "include",
                cSettings: [
                    .headerSearchPath("."),
                    .headerSearchPath("include"),
                    .headerSearchPath("include/Syphon"),
                    .define("SYPHON_CORE_SHARE"),
                    .unsafeFlags(["-fobjc-arc", "-include", "Syphon_Prefix.pch", "-w"])
                ],
                linkerSettings: [
                    .linkedFramework("IOSurface"),
                    .linkedFramework("Metal"),
                    .linkedFramework("OpenGL"),
                    .linkedFramework("AppKit")
                ]),

        .target(name: "KramaCore"),
        .target(name: "KramaCommands", dependencies: ["KramaCore"]),
        .target(name: "KramaTerminal", dependencies: ["GhosttyVt"]),
        .target(name: "KramaWeb", dependencies: ["KramaCore", "KramaCommands"],
                linkerSettings: [
                    .linkedFramework("WebKit"),
                    .linkedFramework("AppKit"),
                    .linkedFramework("Metal"),
                    .linkedFramework("MetalKit")
                ]),
        .target(name: "KramaRender", dependencies: [
            "KramaCore", "KramaCommands", "KramaTerminal", "KramaShaderCross", "Syphon", "KramaWeb",
            .product(name: "Satin", package: "Satin"),
        ]),
        .executableTarget(
            name: "KramaApp",
            dependencies: ["KramaCore", "KramaCommands", "KramaTerminal", "KramaRender", "KramaCode", "KramaWeb"],
            resources: [.copy("Resources")]
        ),
        // The `krm` command-line tool: a thin client for the app's socket.
        .executableTarget(name: "krm", dependencies: ["KramaCommands"]),

        .testTarget(name: "KramaCoreTests", dependencies: ["KramaCore"]),
        .testTarget(name: "KramaCommandsTests", dependencies: ["KramaCommands"]),
        .testTarget(name: "KramaTerminalTests", dependencies: ["KramaTerminal"]),
        .testTarget(name: "KramaRenderTests", dependencies: ["KramaRender"]),
        .testTarget(name: "KramaCodeTests", dependencies: ["KramaCode"]),
        .testTarget(name: "KramaWebTests", dependencies: ["KramaWeb", "KramaCore", "KramaCommands", "KramaRender", "KramaCode"]),
    ],
    cxxLanguageStandard: .cxx17
)

/// The glslang files Krama compiles: GLSL front end, SPIR-V back end, default limits.
let glslangSources: [String] = {
    let machine = ["glslang_tab", "attribute", "Constant", "iomapper", "InfoSink", "Initialize", "IntermTraverse",
                   "Intermediate", "ParseContextBase", "ParseHelper", "PoolAlloc", "RemoveTree", "Scan", "ShaderLang",
                   "SpirvIntrinsics", "SymbolTable", "Versions", "intermOut", "limits", "linkValidate", "parseConst",
                   "reflection", "propagateNoContraction",
                   "preprocessor/Pp", "preprocessor/PpAtom", "preprocessor/PpContext", "preprocessor/PpScanner",
                   "preprocessor/PpTokens"].map { "glslang/MachineIndependent/\($0).cpp" }
    let spirv = ["GlslangToSpv", "InReadableOrder", "Logger", "SpvBuilder", "SpvPostProcess", "doc", "SpvTools", "disassemble"]
        .map { "SPIRV/\($0).cpp" }
    return machine + spirv + ["glslang/GenericCodeGen/CodeGen.cpp", "glslang/GenericCodeGen/Link.cpp",
                              "glslang/OSDependent/Unix/ossource.cpp", "glslang/ResourceLimits/ResourceLimits.cpp"]
}()
