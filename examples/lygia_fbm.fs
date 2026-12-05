/*{
  "DESCRIPTION": "Domain-warped FBM using LYGIA generative/fbm.glsl + color/palette/spectral.glsl",
  "CREDIT": "Krama LYGIA Example",
  "ISFVSN": "2.0",
  "INPUTS": [
    { "NAME": "scale", "TYPE": "float", "DEFAULT": 3.5, "MIN": 0.5, "MAX": 12.0 },
    { "NAME": "speed", "TYPE": "float", "DEFAULT": 0.25, "MIN": 0.0, "MAX": 2.0 },
    { "NAME": "warp",  "TYPE": "float", "DEFAULT": 1.2, "MIN": 0.0, "MAX": 3.0 }
  ]
}*/

#include "lygia/generative/fbm.glsl"
#include "lygia/color/palette/spectral.glsl"

void main() {
    vec2 uv = isf_FragNormCoord;
    vec2 aspect = vec2(RENDERSIZE.x / max(RENDERSIZE.y, 1.0), 1.0);
    vec2 p = (uv - 0.5) * aspect * scale;
    float t = TIME * speed;

    vec2 q = vec2(
        fbm(vec3(p, t)),
        fbm(vec3(p + vec2(5.2, 1.3), t + 1.7))
    );
    float n = fbm(vec3(p + warp * q, t * 0.7)) * 0.5 + 0.5;
    vec3 col = spectral_zucconi6(clamp(n, 0.0, 1.0));
    gl_FragColor = vec4(col, 1.0);
}
