#version 100
#ifdef GL_ES
precision highp float;
#endif
#define LIGHTS 3
attribute vec4 position;
attribute vec3 normal;
attribute vec2 texcoord;
varying vec2 uv;
varying vec4 shaded;
varying vec4 proj;
// Array varyings. MSL has no arrays in a [[stage_in]] struct, so the
// translator gives each element a member of its own; Unity's fixed-function
// generator writes exactly `varying highp vec4 _glesTexCoord[1];`, so the
// one-element form is the common one and is covered here beside a longer one.
varying vec4 texCoord[2];
varying vec2 single[1];
uniform mat4 mvp;
uniform mat3 normalMatrix;
uniform vec4 lightPos[LIGHTS];
uniform float ambient;
uniform bool useLights;
const float kGain = 1.5;

float diffuse(vec3 n, vec3 l) {
    return max(dot(n, normalize(l)), 0.0) * kGain;
}

vec4 accumulate(vec3 n) {
    vec4 sum = vec4(ambient);
    for (int i = 0; i < LIGHTS; ++i) {
        sum.rgb += diffuse(n, lightPos[i].xyz) * lightPos[i].www;
    }
    return sum;
}

void main() {
    vec3 n = normalize(normalMatrix * normal);
    gl_Position = mvp * position;
    proj = gl_Position;
    uv = texcoord;
    texCoord[0] = vec4(texcoord, 0.0, 1.0);
    texCoord[1].xy = texcoord * 2.0;
    single[0] = texcoord;
    shaded = useLights ? accumulate(n) : vec4(1.0);
    gl_PointSize = 2.0;
}
