#include "../TextureTransform.metal"

#if defined(USE_IBL)
float3 getIBLRadiance(texturecube<float> reflectionMap, float3 dir, float roughness) {
    const float levels = float(reflectionMap.get_num_mip_levels() - 1);
    const float mipRoughness = saturate((roughness - 0.045) / (1.0 - 0.045));
    const float mipLevel = mipRoughness * levels;
    return reflectionMap.sample(reflectionSampler, dir, level(mipLevel)).rgb;
}
#endif

#if defined(HAS_REFRACTION_MAP) && defined(HAS_TRANSMISSION)
float3 sampleScreenSpaceRefraction(
    texture2d<float> refractionMap,
    thread PixelInfo &pixel,
    float3 N,
    float3 V,
    float NdotV,
    float roughness,
    float ior,
    float3 F_glass
) {
    constexpr sampler refractionSampler(filter::linear, mip_filter::linear, address::clamp_to_edge);
    const float3 thicknessVec = max(pixel.material.thickness, float3(0.25));
    const float3 transmissionRay = getVolumeTransmissionRay(N, V, thicknessVec, ior);
    const float3 refractedExit = pixel.position + transmissionRay;
    const float4 ndcPos = pixel.material.refractionViewProjection * float4(refractedExit, 1.0);
    float2 refractionCoords = ndcPos.xy / max(abs(ndcPos.w), 1.0e-4);
    refractionCoords = float2(refractionCoords.x * 0.5 + 0.5, 0.5 - refractionCoords.y * 0.5);

    const float maxMip = float(max(int(refractionMap.get_num_mip_levels()) - 1, 0));
    const float mipLevel = applyIorToRoughness(roughness, ior) * maxMip;
    const float dispScale = max(ior - 1.0, 0.0) * 0.0085 * (1.0 - saturate(NdotV));
    const float2 dispVec = float2(N.x, -N.y) * dispScale;

    const float2 uvR = clamp(refractionCoords + dispVec, 0.002, 0.998);
    const float2 uvG = clamp(refractionCoords, 0.002, 0.998);
    const float2 uvB = clamp(refractionCoords - dispVec, 0.002, 0.998);

    const float3 refractionSample = float3(
        refractionMap.sample(refractionSampler, uvR, level(mipLevel)).r,
        refractionMap.sample(refractionSampler, uvG, level(mipLevel)).g,
        refractionMap.sample(refractionSampler, uvB, level(mipLevel)).b
    );
    // Refraction pass renders into linear HDR rgba16Float without tonemapping or gamma.
    const float3 transmittedLight = max(refractionSample, 0.0f);

    const float pathLen = length(transmissionRay);
    const float3 absorption = mix(
        float3(1.0),
        clamp(pixel.material.baseColor, 0.04, 1.0),
        saturate(1.0 - exp(-pathLen * 0.75))
    );
    return (1.0 - F_glass) * transmittedLight * absorption;
}

void pbrScreenSpaceTransmission(
    texture2d<float> refractionMap,
    thread PixelInfo &pixel) {
    if (pixel.material.transmission <= 0.0) { return; }
    const float3 N = pixel.normal;
    const float3 V = pixel.view;
    const float NdotV = max(dot(N, V), 0.0);
    const float ior = max(pixel.material.ior, 1.0);
    const float f0_ior = pow((ior - 1.0) / (ior + 1.0), 2.0);
    const float3 F_glass = fresnelSchlickRoughness(NdotV, float3(f0_ior), pixel.material.roughness);
    const float3 radiance_t = sampleScreenSpaceRefraction(
        refractionMap, pixel, N, V, NdotV, pixel.material.roughness, ior, F_glass
    );
    pixel.radiance += radiance_t * pixel.material.transmission * pixel.material.occlusion;
}
#endif

#if defined(USE_IBL)
#if defined(HAS_REFRACTION_MAP)
void pbrIndirectLighting(
    texturecube<float> irradianceMap,
    texturecube<float> reflectionMap,
    texture2d<float> brdfMap,
    texture2d<float> refractionMap,
    thread PixelInfo &pixel)
#else
void pbrIndirectLighting(
    texturecube<float> irradianceMap,
    texturecube<float> reflectionMap,
    texture2d<float> brdfMap,
    thread PixelInfo &pixel)
#endif
{
    float roughness = pixel.material.roughness;
    float metallic = pixel.material.metallic;
    float3 baseColor = pixel.material.baseColor;
    float3 envTint = pixel.material.environmentTint;

    float3 radiance_s = 0.0;
    float3 radiance_d = 0.0;

    float3 N = pixel.normal;
    float3 V = pixel.view;
    float NdotV = max(dot(N, V), 1e-4f);

    float3 F0 = getMaterialSpecularColor(pixel.material);
    float3 Ks = fresnelSchlickRoughness(NdotV, F0, roughness);
    float3 Kd = (1.0 - Ks) * (1.0 - metallic);

    float2 ggxLut = brdfMap.sample(brdfSampler, saturate(float2(NdotV, roughness))).rg;
    float3 Fs = (F0 * ggxLut.x + ggxLut.y);

    const float3 irradianceSampleDirection =
        applyDirectionTransform(N, pixel.material.irradianceTexcoordTransform);
    // Diffuse
    radiance_d += Kd * baseColor * pixel.material.environmentIntensity * envTint *
                  irradianceMap.sample(irradianceSampler, irradianceSampleDirection).rgb;

    float3 R = reflect(-V, N);

#if defined(HAS_ANISOTROPIC)
    // https://google.github.io/filament/Filament.md.html#lighting/imagebasedlights/anisotropy
    float anisotropic = pixel.material.anisotropic;
    if (abs(anisotropic) > 0) {
        float3 anisotropyDirection = anisotropic >= 0.0 ? pixel.bitangent : pixel.tangent;
        float3 anisotropicTangent = cross(anisotropyDirection, V);
        float3 anisotropicNormal = cross(anisotropicTangent, anisotropyDirection);
        float3 bentNormal = normalize(mix(N, anisotropicNormal, abs(anisotropic)));
        R = reflect(-V, bentNormal);
    }
#endif

    const float3 reflectionSampleDirection =
        applyDirectionTransform(R, pixel.material.reflectionTexcoordTransform);

    // Specular
    float3 specularLight = pixel.material.environmentIntensity * envTint *
                           getIBLRadiance(reflectionMap, reflectionSampleDirection, roughness);
    radiance_s = Fs * specularLight;

#if defined(HAS_TRANSMISSION)
    if (pixel.material.transmission > 0.0) {
        float ior = max(pixel.material.ior, 1.0);
        float f0_ior = pow((ior - 1.0) / (ior + 1.0), 2.0);
        float3 F_glass = fresnelSchlickRoughness(max(NdotV, 0.0), float3(f0_ior), roughness);
#if defined(HAS_REFRACTION_MAP)
        float3 radiance_t = sampleScreenSpaceRefraction(
            refractionMap, pixel, N, V, max(NdotV, 0.0), roughness, ior, F_glass
        );
#else
        float3 transmissionRay = applyDirectionTransform(
            getVolumeTransmissionRay(N, V, 1.0, ior), pixel.material.reflectionTexcoordTransform
        );
        float3 transmittedLight =
            pixel.material.environmentIntensity * envTint *
            getIBLRadiance(reflectionMap, transmissionRay, applyIorToRoughness(roughness, ior));
        float3 radiance_t = (1.0 - F_glass) * transmittedLight * baseColor;
#endif
        radiance_d = mix(radiance_d, radiance_t, pixel.material.transmission);
        radiance_s = mix(radiance_s, F_glass * specularLight, pixel.material.transmission);
    }
#endif

    pixel.radiance += (radiance_d + radiance_s) * pixel.material.occlusion;

#if defined(HAS_CLEARCOAT)
    float clearcoat = pixel.material.clearcoat;
    if (clearcoat > 0) {
        float clearcoatRoughness = pixel.material.clearcoatRoughness;
        float3 clearcoatLight = pixel.material.environmentIntensity * envTint *
                                getIBLRadiance(reflectionMap, R, clearcoatRoughness);
        float3 Kc = fresnelSchlickRoughness(NdotV, 0.04, clearcoatRoughness);
        float2 brdfClearcoat =
            brdfMap.sample(brdfSampler, saturate(float2(NdotV, clearcoatRoughness))).rg;
        float3 Fcc = clearcoatLight * (Kc * brdfClearcoat.x + brdfClearcoat.y);
        pixel.radiance += clearcoat * Fcc * pixel.material.occlusion;
    }
#endif
}
#endif
