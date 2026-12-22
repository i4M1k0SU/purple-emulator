// Written for the tests: 03's texel toned. A grey from integer weights near
// the luma ones, coloured by a uniform and mixed in a channel at a time by
// another. Locals declared before they are given a value, a vec3 uniform read
// through a swizzle of all three, mix() by a vec3, and gl_FragColor written a
// part at a time and never whole.
precision mediump float;
varying mediump vec4 vColor;
varying mediump vec2 vUV;
uniform sampler2D texture;
uniform vec3 tone;
uniform vec3 strength;
void main()
{
	vec4 texel;
	vec3 toned;
	float grey;
	texel = texture2D(texture, vUV.st);
	texel *= vColor;
	grey = (2.0 * texel.r + 5.0 * texel.g + texel.b) / 8.0;
	toned = grey * tone.rgb;
	gl_FragColor.a = texel.a;
	gl_FragColor.rgb = mix(texel.rgb, toned, strength);
}
