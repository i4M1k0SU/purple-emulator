// Written for the tests: the texture modulated by the vertex colour. The
// sampler is named `texture`, a name Metal has and the translator renames,
// and the coordinate is read with the stpq letters, which Metal has not.
precision mediump float;
varying mediump vec4 vColor;
varying mediump vec2 vUV;
uniform sampler2D texture;
void main()
{
	gl_FragColor = texture2D(texture, vUV.st) * vColor;
}
