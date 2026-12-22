// Written for the tests: coloured vertices, their alpha premultiplied into
// the colour. A precision statement in the vertex shader, and nothing done to
// gl_Position after the matrix.
precision mediump float;
attribute vec4 position;
attribute vec4 vertexColor;
varying mediump vec4 vColor;
uniform mat4 viewProjection;
void main()
{
	gl_Position = viewProjection * position;
	vColor = vec4(vertexColor.rgb * vertexColor.a, vertexColor.a);
}
