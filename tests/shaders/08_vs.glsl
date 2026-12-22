// Written for the tests: coloured, textured vertices fed as floats and passed
// on as they come.
precision mediump float;
attribute vec4 position;
attribute vec4 vertexColor;
attribute vec2 vertexUV;
varying mediump vec4 vColor;
varying mediump vec2 vUV;
uniform mat4 viewProjection;
void main()
{
	gl_Position = viewProjection * position;
	vColor = vertexColor;
	vUV = vertexUV;
}
