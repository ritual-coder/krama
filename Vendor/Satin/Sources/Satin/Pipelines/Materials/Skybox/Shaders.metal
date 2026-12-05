#include "Library/Gamma.metal"
#include "Library/TextureTransform.metal"
#include "Library/Tonemap.metal"

typedef struct {
    float4 color;               // color
    float4 skyHorizonColor;     // color,0.6,0.45,0.35,1
    float4 skyZenithColor;      // color,0.05,0.12,0.28,1
    float4 sunColor;            // color,1,0.85,0.65,1
    float4 sunParams;           // color,0.4,0.3,0.85,1.2
    float gammaCorrection;      // slider,0.0,1.0,1.0
    float exposure;             // slider,0,10,1
    float environmentIntensity; // slider,0,1,1
    float blur;                 // slider,0,1,0
    float4x4 textureTransform;
} SkyboxUniforms;

typedef struct {
    float4 position [[position]];
    float3 texcoord;
} SkyboxVertexData;

vertex SkyboxVertexData skyboxVertex(
    Vertex v [[stage_in]],
    ushort amp_id [[amplification_id]],
    // inject instancing args
    constant VertexUniforms *vertexUniforms [[buffer(VertexBufferVertexUniforms)]]) {
#if INSTANCING
    const float4x4 modelViewProjectionMatrix =
        vertexUniforms[amp_id].viewProjectionMatrix * instanceUniforms[instanceID].modelMatrix;
#else
    const float4x4 modelViewProjectionMatrix = vertexUniforms[amp_id].modelViewProjectionMatrix;
#endif

    const float4 position = float4(v.position, 1.0);
    SkyboxVertexData out;
    out.position = modelViewProjectionMatrix * position;
    out.texcoord = position.xyz;
    return out;
}

fragment float4 skyboxFragment(
    SkyboxVertexData in [[stage_in]],
    constant SkyboxUniforms &uniforms [[buffer(FragmentBufferMaterialUniforms)]]
#if !defined(PROCEDURAL_SKY)
    ,
    texturecube<float> cubeTex [[texture(FragmentTextureCustom0)]],
    sampler cubeTexSampler [[sampler(FragmentSamplerCustom0)]]
#endif
) {

#if defined(PROCEDURAL_SKY)
    const float3 dir = normalize(applyDirectionTransform(in.texcoord, uniforms.textureTransform));
    const float3 horizon = uniforms.skyHorizonColor.rgb;
    const float3 zenith = uniforms.skyZenithColor.rgb;
    const float3 sunCol = uniforms.sunColor.rgb;
    const float3 sunDir = normalize(uniforms.sunParams.xyz);
    const float sunIntensity = max(uniforms.sunParams.w, 0.0);

    const float zenithBlend = 1.0 - pow(1.0 - clamp(dir.y, 0.0, 1.0), 2.35);
    const float3 upperSky = mix(horizon, zenith, zenithBlend) + horizon * (exp(-max(dir.y, 0.0) * 8.5) * 0.25);
    const float depthT = clamp(pow(max(-dir.y, 0.0), 0.55), 0.0, 1.0);
    const float3 lowerSky = mix(horizon * 0.92, zenith * 0.18, depthT);
    float3 sky = mix(lowerSky, upperSky, smoothstep(-0.04, 0.04, dir.y));

    const float sunDot = max(dot(dir, sunDir), 0.0);
    const float mieBroad = pow(sunDot, 8.0) * 0.28;
    const float mieTight = pow(sunDot, 72.0) * 0.75;
    const float solarDisc = smoothstep(0.9982, 0.9997, sunDot) * 2.2;
    // Fade sun contribution gracefully below horizon
    const float aboveHorizon = smoothstep(-0.18, 0.08, dir.y);
    sky += sunCol * sunIntensity * (mieBroad + mieTight + solarDisc) * aboveHorizon;

    float4 color = float4(sky * uniforms.exposure, 1.0);
#else
    const float levels = float(cubeTex.get_num_mip_levels() - 1);
    const float mipLevel = uniforms.blur * levels;

    float4 color =
        cubeTex.sample(cubeTexSampler, applyDirectionTransform(in.texcoord, uniforms.textureTransform), level(mipLevel));
    color.rgb *= uniforms.environmentIntensity * uniforms.exposure;
#endif

    color.rgb = tonemap(color.rgb);

#ifndef TONEMAPPING_UNREAL
    color.rgb = mix(color.rgb, gamma(color.rgb), uniforms.gammaCorrection);
#endif

    return uniforms.color * color;
}
