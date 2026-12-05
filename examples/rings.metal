/* krama
krama = 1
about = "Coloured rings moving out from the centre"

[settings.ring_count]
type = "number"
range = "1...60"
default = 15
about = "how many rings across the pane"

[settings.color]
type = "colour"
default = "#FF66CC"
about = "colour of the rings"

[settings.hard]
type = "switch"
default = false
about = "sharp ring edges instead of soft ones"
*/

float4 krama(float2 uv, KramaInfo k, KramaSettings s) {
    float2 p = (uv - 0.5) * float2(k.resolution.x / k.resolution.y, 1);
    float wave = 0.5 + 0.5 * sin(s.ring_count * 6.2832 * length(p) - k.time * 4);
    if (s.hard) wave = step(0.5, wave);
    return float4(s.color.rgb * wave, 1);
}
