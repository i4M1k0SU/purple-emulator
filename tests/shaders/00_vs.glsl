// Written for the tests: flat-coloured vertices. The projection leaves the
// origin at the top left with y pointing down, over [0, 2w] in both, as a 2D
// engine often sets one up, and the last step to clip space is taken here on
// gl_Position's own components: one moved by another in place, and one
// written from itself. No precision statement, and none on the varying.
attribute vec4 position;
attribute vec4 vertexColor;
varying vec4 vColor;
uniform mat4 viewProjection;
void main()
{
	gl_Position = viewProjection * position;
	gl_Position.x -= gl_Position.w;
	gl_Position.y = gl_Position.w - gl_Position.y;
	vColor = vertexColor;
}
