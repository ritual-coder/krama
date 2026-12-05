/*{
    "DESCRIPTION": "Moving stripes with a choice of shape, ISF example for Krama",
    "CREDIT": "Krama examples",
    "ISFVSN": "2",
    "CATEGORIES": ["Generator"],
    "INPUTS": [
        { "NAME": "count", "TYPE": "float", "MIN": 2, "MAX": 40, "DEFAULT": 12, "LABEL": "how many stripes" },
        { "NAME": "angle", "TYPE": "float", "MIN": 0, "MAX": 360, "DEFAULT": 30, "LABEL": "direction in degrees" },
        { "NAME": "shape", "TYPE": "long", "VALUES": [0, 1, 2], "LABELS": ["soft", "hard", "rings"], "DEFAULT": 0 },
        { "NAME": "colorA", "TYPE": "color", "DEFAULT": [1.0, 0.85, 0.2, 1.0], "LABEL": "first colour" },
        { "NAME": "colorB", "TYPE": "color", "DEFAULT": [0.1, 0.1, 0.35, 1.0], "LABEL": "second colour" },
        { "NAME": "center", "TYPE": "point2D", "DEFAULT": [0.5, 0.5], "MIN": [0, 0], "MAX": [1, 1], "LABEL": "centre of the rings" },
        { "NAME": "moving", "TYPE": "bool", "DEFAULT": 1, "LABEL": "animate" }
    ]
}*/

void main() {
    vec2 uv = isf_FragNormCoord;
    vec2 p = (uv - center) * vec2(RENDERSIZE.x / RENDERSIZE.y, 1.0);
    float a = radians(angle);
    float along = shape == 2 ? length(p) : dot(p, vec2(cos(a), sin(a)));
    float t = moving ? TIME * 0.5 : 0.0;
    float wave = 0.5 + 0.5 * sin((along * count - t) * 6.2832);
    if (shape == 1) wave = step(0.5, wave);
    gl_FragColor = mix(colorB, colorA, wave);
}
