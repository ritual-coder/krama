/*{
    "DESCRIPTION": "A dot circling the pane, leaving trails that fade. Two passes: the first keeps last frame's picture in a persistent buffer.",
    "CREDIT": "krama example",
    "ISFVSN": "2",
    "INPUTS": [
        { "NAME": "fade", "LABEL": "how fast trails disappear", "TYPE": "float", "MIN": 0.0, "MAX": 0.2, "DEFAULT": 0.03 },
        { "NAME": "size", "LABEL": "dot size", "TYPE": "float", "MIN": 0.005, "MAX": 0.15, "DEFAULT": 0.04 },
        { "NAME": "dotColor", "LABEL": "dot colour", "TYPE": "color", "DEFAULT": [1.0, 0.45, 0.1, 1.0] }
    ],
    "PASSES": [
        { "TARGET": "trail", "PERSISTENT": true },
        {}
    ]
}*/

void main() {
    if (PASSINDEX == 0) {
        vec2 uv = isf_FragNormCoord;
        vec2 aspect = vec2(RENDERSIZE.x / RENDERSIZE.y, 1.0);
        vec2 dot = 0.5 + 0.35 * vec2(cos(TIME * 1.3), sin(TIME * 1.7));
        float inside = 1.0 - smoothstep(size * 0.8, size, length((uv - dot) * aspect));
        vec4 last = IMG_THIS_PIXEL(trail) * (1.0 - fade);
        gl_FragColor = max(last, dotColor * inside);
    } else {
        gl_FragColor = vec4(IMG_THIS_PIXEL(trail).rgb, 1.0);
    }
}
