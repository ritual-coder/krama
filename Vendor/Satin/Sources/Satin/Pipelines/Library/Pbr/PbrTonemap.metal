#include "../Gamma.metal"
#include "../Tonemap.metal"

float3 pbrTonemap(thread PixelInfo &pixel) {
    float3 result = tonemap(pixel.radiance * max(pixel.material.exposure, 0.0f));
#if !defined(TONEMAPPING_UNREAL)
    if (pixel.material.gammaCorrection > 0.0f) {
        result = mix(result, gamma(max(result, 0.0f)), pixel.material.gammaCorrection);
    }
#endif
    return clamp(result, float3(0.0f), float3(65000.0f));
}
