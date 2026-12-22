// Written for the tests: coloured, textured vertices as a sprite batch packs
// them, the colour in unsigned bytes and the texture coordinates in fixed
// point, both fed unnormalised and scaled here by a division. The projection
// gives [0, 1] with y down; the shader widens it to clip space through a
// swizzle written from itself and turns y over by negating a component.
attribute vec4 position;
attribute vec4 vertexColor;
attribute vec2 vertexUV;
varying vec4 vColor;
varying vec2 vUV;
uniform mat4 viewProjection;
void main()
{
	gl_Position = viewProjection * position;
	gl_Position.xy = gl_Position.xy * 2.0 - gl_Position.w;
	gl_Position.y = -gl_Position.y;
	vColor = vertexColor / 255.0;
	vUV = vertexUV / 4096.0;
}
