// Written for the tests: 03's texel lit by one coloured light over an ambient
// floor, which keeps a part of the texel and gives the light the rest. The
// colour part of gl_FragColor is written after the whole of it, and read back
// to do it; a vec3 uniform beside a float one, and one minus the float.
precision mediump float;
varying mediump vec4 vColor;
varying mediump vec2 vUV;
uniform sampler2D texture;
uniform vec3 lightColor;
uniform float ambientLevel;
void main()
{
	gl_FragColor = vColor * texture2D(texture, vUV.st);
	gl_FragColor.rgb = ambientLevel * gl_FragColor.rgb + (1.0 - ambientLevel) * lightColor * gl_FragColor.rgb;
}
