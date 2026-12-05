// ACES RRT+ODT Fitted (Stephen Hill) with sRGB <-> AP1 gamut crosstalk and
// smooth asymptotic highlight compression (< 1.0) so intense specular highlights
// roll off into warm luminous cream/gold instead of clipping to flat RGB 255,255,255.
static constant float3x3 kACESInputMat = float3x3(
    float3(0.59719f, 0.07600f, 0.02840f),
    float3(0.35458f, 0.90834f, 0.13383f),
    float3(0.04823f, 0.01566f, 0.83777f)
);

static constant float3x3 kACESOutputMat = float3x3(
    float3( 1.60475f, -0.10208f, -0.00327f),
    float3(-0.53108f,  1.10813f, -0.07276f),
    float3(-0.07367f, -0.00605f,  1.07602f)
);

float3 aces(float3 x) {
    const float3 v = kACESInputMat * max(x, 0.0f) * 1.45f;
    const float3 a = v * (v + 0.0245786f);
    const float3 b = v * (1.035f * v + 0.4329510f) + 0.238081f;
    float3 r = max(kACESOutputMat * (a / b), 0.0f);
    // Soft shoulder above 0.90 preserves asymptotic highlight gradient below 1.0
    const float3 over = max(r - 0.90f, 0.0f);
    r = min(r, 0.90f) + (over * 0.098f) / (over + 0.098f);
    return clamp(r, 0.0f, 1.0f);
}

half3 acesh(half3 x) {
    return half3(aces(float3(x)));
}

float aces(float x) {
    return aces(float3(x)).x;
}
