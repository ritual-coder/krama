/* krama
krama = 1
about = "Soft moving plasma with radial chromatic aberration"

[settings.scale]
type = "number"
range = "1...20"
default = 6
about = "size of the waves: bigger is busier"

[settings.warm]
type = "colour"
default = "#FF7A33"
about = "first colour"

[settings.cool]
type = "colour"
default = "#3355FF"
about = "second colour"

[settings.color_shift]
type = "number"
range = "0...0.2"
default = 0.02
about = "radial chromatic aberration strength"
*/

float plasmaValue(vec2 uv, float t) {
    return sin(uv.x * scale + t) + sin(uv.y * scale * 0.8 - t) + sin((uv.x + uv.y) * scale * 0.5 + t * 1.3);
}

void mainImage(out vec4 fragColor, in vec2 fragCoord) {
    vec2 uv = fragCoord / iResolution.y;
    vec2 center = vec2(iResolution.x / iResolution.y, 1.0) * 0.5;
    vec2 dir = uv - center;
    float dist = length(dir);
    vec2 offset = dir * color_shift * dist;

    float t = iTime * 0.6;

    float r = plasmaValue(uv + offset, t);
    float g = plasmaValue(uv, t);
    float b = plasmaValue(uv - offset, t);

    float rMix = 0.5 + 0.5 * sin(r * 1.5);
    float gMix = 0.5 + 0.5 * sin(g * 1.5);
    float bMix = 0.5 + 0.5 * sin(b * 1.5);

    vec3 warmC = warm.rgb;
    vec3 coolC = cool.rgb;

    vec3 col = vec3(
        mix(warmC.r, coolC.r, rMix),
        mix(warmC.g, coolC.g, gMix),
        mix(warmC.b, coolC.b, bMix)
    );

    fragColor = vec4(col, 1.0);
}