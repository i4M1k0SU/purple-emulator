// Written for the tests: 02's vertices with a precision statement in the
// vertex shader and precisions on the varyings, as the fragment shaders have
// them; the colour is scaled by a product and the coordinates by a quotient.
// The projection's y points down and a camera offset of half a unit in x is
// taken off after it: a component scaled in place and one moved by a constant.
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
	gl_Position.y *= -1.0;
	gl_Position.x -= 0.5;
	vColor = vertexColor * (1.0 / 255.0);
	vUV = vertexUV / 2048.0;
}
