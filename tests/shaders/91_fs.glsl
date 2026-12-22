precision mediump float;
varying mediump vec2 uv;
varying mediump vec4 shaded;
varying mediump vec4 proj;
varying mediump vec4 texCoord[2];
varying mediump vec2 single[1];
uniform sampler2D tex;
uniform sampler2D mask;
uniform vec2 tiling;
uniform float cutoff;

vec4 tinted(sampler2D s, vec2 c) {
    return texture2D(s, mod(c * tiling, vec2(1.0)));
}

void main() {
    vec4 base = tinted(tex, uv);
    base += texture2D(tex, texCoord[0].xy) * 0.0;
    base += texture2D(tex, texCoord[1].xy + single[0]) * 0.0;
    vec4 m = texture2DProj(mask, proj);
    if (m.a < cutoff) discard;
    float t = dot(base.rgb, vec3(0.299, 0.587, 0.114));
    base.rgb = mix(base.rgb, vec3(t), m.r);
    base.st *= 1.0;
    gl_FragData[0] = base * shaded;
    gl_FragData[0].a = clamp(gl_FragData[0].a, 0.0, 1.0);
}
