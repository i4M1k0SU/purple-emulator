precision mediump float;
attribute vec4 position;
attribute vec4 vertexColor;
attribute vec2 vertexUV;
varying mediump vec4 vColor;
varying mediump vec2 vUV;
uniform mat4 viewProjection;
uniform vec4 rotation1;
uniform vec4 rotation2;
uniform vec3 axis;
uniform float angle;
const mat2 halve = mat2(vec2(0.5, 0.0), 0.0, 0.5);
void main()
{
	// Matrices made of vectors and scalars together: the components fill the
	// columns in the order they come.
	mat4 rot = mat4(rotation1, rotation2, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.0, 1.0);
	mat3 basis = mat3(axis, angle, rotation1, 1.0);
	mat2 turn = mat2(angle, vertexUV, -angle);
	// And of their columns, or of every element.
	mat3 columns = mat3(axis, axis.zxy, axis.yzx);
	mat2 elements = mat2(1.0, 0.0, 0.0, 1.0);
	gl_Position = viewProjection * (rot * position);
	vColor = vec4(basis * columns * vertexColor.rgb, vertexColor.a);
	vUV = halve * (turn * elements * vertexUV);
}
