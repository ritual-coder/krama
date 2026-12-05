static constant float2 kShadowVogelDisk[16] = {
    float2( 0.1767767f,  0.0000000f),
    float2(-0.2266816f,  0.2073399f),
    float2( 0.0365140f, -0.3936222f),
    float2( 0.3401432f,  0.3266699f),
    float2(-0.5262734f, -0.0680896f),
    float2( 0.3264587f, -0.4910034f),
    float2( 0.1450535f,  0.6213507f),
    float2(-0.5787696f, -0.3712471f),
    float2( 0.7204719f, -0.1003578f),
    float2(-0.4220933f,  0.6458152f),
    float2(-0.1846118f, -0.7888641f),
    float2( 0.7136675f,  0.4607284f),
    float2(-0.8758401f,  0.1489359f),
    float2( 0.5206905f, -0.7611395f),
    float2( 0.1774636f,  0.9369128f),
    float2(-0.8224813f, -0.5337083f)
};

static inline float shadowInterleavedNoise(float2 pos) {
    const float3 magic = float3(0.06711056f, 0.00583715f, 52.9829189f);
    return fract(magic.z * fract(dot(pos, magic.xy)));
}

float calculateShadow(
    float4 shadowCoord, depth2d<float> shadowTex, ShadowData data, sampler shadowSampler) {
    shadowCoord.xyz /= shadowCoord.w;

    // Smooth edge fade inside the shadow frustum to avoid hard rectangular cutouts
    const float3 absCoord = abs(shadowCoord.xyz);
    const float maxAbs = max(max(absCoord.x, absCoord.y), absCoord.z);
    const float inFrustum = 1.0 - smoothstep(0.95, 1.0, maxAbs);
    if (inFrustum <= 0.0) {
        return 1.0;
    }

    shadowCoord.y *= -1.0;
    shadowCoord.xy = 0.5 + shadowCoord.xy * 0.5;

    shadowCoord.z += data.parameters.y;
    const float radius = max(data.parameters.w, 0.5);
    const float2 texelSize = 1.0 / float2(shadowTex.get_width(), shadowTex.get_height());

    // Screen/world-stable jitter angle removes axis-aligned stair-stepping
    const float angle = shadowInterleavedNoise(shadowCoord.xy * float2(shadowTex.get_width(), shadowTex.get_height())) * 6.2831853f;
    const float ca = cos(angle);
    const float sa = sin(angle);
    const float2x2 rot = float2x2(float2(ca, sa), float2(-sa, ca));

    float shadow = 0.0;
    for (int i = 0; i < 16; ++i) {
        const float2 offset = (rot * kShadowVogelDisk[i]) * (radius * texelSize);
        shadow += shadowTex.sample_compare(shadowSampler, shadowCoord.xy + offset, shadowCoord.z);
    }

    return clamp(mix(1.0, shadow * (1.0 / 16.0), data.parameters.x * inFrustum), 0.0, 1.0);
}
