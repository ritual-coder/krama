/*{
    "DESCRIPTION": "Water ripples over a picture. Wire one in: krm connect <picture> ripple.fs",
    "CREDIT": "krama example",
    "ISFVSN": "2",
    "INPUTS": [
        { "NAME": "inputImage", "TYPE": "image" },
        { "NAME": "strength", "LABEL": "how far the picture bends", "TYPE": "float", "MIN": 0, "MAX": 0.05, "DEFAULT": 0.012 },
        { "NAME": "waves", "LABEL": "rings across the picture", "TYPE": "float", "MIN": 1, "MAX": 60, "DEFAULT": 18 },
        { "NAME": "center", "LABEL": "where the rings start, 0 to 1", "TYPE": "point2D", "DEFAULT": [0.5, 0.5], "MIN": [0, 0], "MAX": [1, 1] }
    ]
}*/

void main() {
    vec2 uv = isf_FragNormCoord;
    vec2 away = uv - center;
    float d = length(away * vec2(RENDERSIZE.x / RENDERSIZE.y, 1.0));
    vec2 bend = normalize(away + 1e-6) * sin(d * waves * 6.2832 - TIME * 4.0) * strength;
    gl_FragColor = IMG_NORM_PIXEL(inputImage, uv + bend);
}
