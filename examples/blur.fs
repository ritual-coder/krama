/*{
    "DESCRIPTION": "A soft blur of the picture wired in (krm connect <pane> blur.fs). Its blur.vs works out the neighbour positions once per corner.",
    "CREDIT": "krama example",
    "ISFVSN": "2",
    "INPUTS": [
        { "NAME": "inputImage", "TYPE": "image" },
        { "NAME": "radius", "LABEL": "how far to blur, in pixels", "TYPE": "float", "MIN": 0.0, "MAX": 20.0, "DEFAULT": 4.0 }
    ]
}*/

varying vec2 left;
varying vec2 right;
varying vec2 above;
varying vec2 below;

void main() {
    vec4 sum = IMG_THIS_NORM_PIXEL(inputImage) * 2.0;
    sum += IMG_NORM_PIXEL(inputImage, left) + IMG_NORM_PIXEL(inputImage, right);
    sum += IMG_NORM_PIXEL(inputImage, above) + IMG_NORM_PIXEL(inputImage, below);
    gl_FragColor = sum / 6.0;
}
