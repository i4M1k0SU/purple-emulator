// Sends every GL entry point through Purple Emulator rather than
// straight to the framework, so that one flag decides which renderer
// answers.
//
// gles_bridge.mm does the work of turning a guest stack frame into GL
// arguments, and that work is identical whichever backend runs afterwards.
// Rather than duplicate it, or thread a backend pointer through fifty-eight
// call sites, the names themselves are redirected: everything below resolves to
// a function in metal_gl.mm that forwards to OpenGL ES until Metal is up.
//
// Include this *after* the OpenGL ES headers -- the declarations here need the
// GL types, and the macros must not be in force while those headers are read.
#pragma once

#include <OpenGLES/ES2/gl.h>
#include <OpenGLES/ES2/glext.h>
// And ES 3.0, for the thirty-two entry points below that ES 2.0 has no
// spelling of. The two headers coexist: ES3/gl.h guards on __gl_es30_h_ and
// redeclares nothing ES2/gl.h declared differently, so including both gives one
// set of prototypes and one set of enums. A guest that uses ES 3.0 needs
// them: all 32 of the census's unanswered entry points are ES 3.0's.
#include <OpenGLES/ES3/gl.h>

extern "C" {
void ios32_glActiveTexture(GLenum texture);
void ios32_glAttachShader(GLuint program, GLuint shader);
void ios32_glBindAttribLocation(GLuint program, GLuint index, const GLchar* name);
void ios32_glBindBuffer(GLenum target, GLuint buffer);
void ios32_glBindFramebuffer(GLenum target, GLuint framebuffer);
void ios32_glBindRenderbuffer(GLenum target, GLuint renderbuffer);
void ios32_glBindTexture(GLenum target, GLuint texture);
void ios32_glBlendEquation(GLenum mode);
void ios32_glBlendEquationSeparate(GLenum modeRGB, GLenum modeAlpha);
void ios32_glBlendFunc(GLenum sfactor, GLenum dfactor);
void ios32_glBlendFuncSeparate(GLenum srcRGB, GLenum dstRGB, GLenum srcAlpha, GLenum dstAlpha);
void ios32_glBufferData(GLenum target, GLsizeiptr size, const void* data, GLenum usage);
void ios32_glBufferSubData(GLenum target, GLintptr offset, GLsizeiptr size, const void* data);
GLenum ios32_glCheckFramebufferStatus(GLenum target);
void ios32_glClear(GLbitfield mask);
void ios32_glClearColor(GLclampf red, GLclampf green, GLclampf blue, GLclampf alpha);
void ios32_glClearDepthf(GLclampf depth);
void ios32_glClearStencil(GLint s);
void ios32_glColorMask(GLboolean red, GLboolean green, GLboolean blue, GLboolean alpha);
void ios32_glCompileShader(GLuint shader);
void ios32_glCompressedTexImage2D(GLenum target, GLint level, GLenum internalformat, GLsizei width, GLsizei height, GLint border, GLsizei imageSize, const void* data);
void ios32_glCompressedTexSubImage2D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLsizei width, GLsizei height, GLenum format, GLsizei imageSize, const void* data);
void ios32_glCopyTexSubImage2D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLint x, GLint y, GLsizei width, GLsizei height);
GLuint ios32_glCreateProgram(void);
GLuint ios32_glCreateShader(GLenum type);
void ios32_glCullFace(GLenum mode);
void ios32_glDeleteBuffers(GLsizei n, const GLuint* buffers);
void ios32_glDeleteFramebuffers(GLsizei n, const GLuint* framebuffers);
void ios32_glDeleteProgram(GLuint program);
void ios32_glDeleteRenderbuffers(GLsizei n, const GLuint* renderbuffers);
void ios32_glDeleteShader(GLuint shader);
void ios32_glDeleteTextures(GLsizei n, const GLuint* textures);
void ios32_glDepthFunc(GLenum func);
void ios32_glDepthMask(GLboolean flag);
void ios32_glDetachShader(GLuint program, GLuint shader);
void ios32_glDisable(GLenum cap);
void ios32_glDisableVertexAttribArray(GLuint index);
void ios32_glDrawArrays(GLenum mode, GLint first, GLsizei count);
void ios32_glDrawElements(GLenum mode, GLsizei count, GLenum type, const void* indices);
void ios32_glEnable(GLenum cap);
void ios32_glEnableVertexAttribArray(GLuint index);
void ios32_glFinish(void);
void ios32_glFlush(void);
void ios32_glFramebufferRenderbuffer(GLenum target, GLenum attachment, GLenum renderbuffertarget, GLuint renderbuffer);
void ios32_glFramebufferTexture2D(GLenum target, GLenum attachment, GLenum textarget, GLuint texture, GLint level);
void ios32_glFrontFace(GLenum mode);
void ios32_glGenBuffers(GLsizei n, GLuint* buffers);
void ios32_glGenFramebuffers(GLsizei n, GLuint* framebuffers);
void ios32_glGenRenderbuffers(GLsizei n, GLuint* renderbuffers);
void ios32_glGenTextures(GLsizei n, GLuint* textures);
void ios32_glGenerateMipmap(GLenum target);
void ios32_glGetActiveAttrib(GLuint program, GLuint index, GLsizei bufSize, GLsizei* length, GLint* size, GLenum* type, GLchar* name);
void ios32_glGetActiveUniform(GLuint program, GLuint index, GLsizei bufSize, GLsizei* length, GLint* size, GLenum* type, GLchar* name);
GLint ios32_glGetAttribLocation(GLuint program, const GLchar* name);
GLenum ios32_glGetError(void);
void ios32_glGetFloatv(GLenum pname, GLfloat* params);
void ios32_glGetFramebufferAttachmentParameteriv(GLenum target, GLenum attachment, GLenum pname, GLint* params);
void ios32_glGetIntegerv(GLenum pname, GLint* params);
void ios32_glGetProgramInfoLog(GLuint program, GLsizei bufSize, GLsizei* length, GLchar* infoLog);
void ios32_glGetProgramiv(GLuint program, GLenum pname, GLint* params);
void ios32_glGetRenderbufferParameteriv(GLenum target, GLenum pname, GLint* params);
void ios32_glGetShaderInfoLog(GLuint shader, GLsizei bufSize, GLsizei* length, GLchar* infoLog);
void ios32_glGetShaderSource(GLuint shader, GLsizei bufSize, GLsizei* length, GLchar* source);
void ios32_glGetShaderiv(GLuint shader, GLenum pname, GLint* params);
void ios32_glGetShaderPrecisionFormat(GLenum shadertype, GLenum precisiontype, GLint* range, GLint* precision);
const GLubyte* ios32_glGetString(GLenum name);
void ios32_glGetTexParameteriv(GLenum target, GLenum pname, GLint* params);
GLint ios32_glGetUniformLocation(GLuint program, const GLchar* name);
void ios32_glGetUniformiv(GLuint program, GLint location, GLint* params);
void ios32_glHint(GLenum target, GLenum mode);
GLboolean ios32_glIsEnabled(GLenum cap);
GLboolean ios32_glIsProgram(GLuint program);
GLboolean ios32_glIsTexture(GLuint texture);
void ios32_glLineWidth(GLfloat width);
void ios32_glLinkProgram(GLuint program);
void ios32_glPixelStorei(GLenum pname, GLint param);
void ios32_glPolygonOffset(GLfloat factor, GLfloat units);
void ios32_glReadPixels(GLint x, GLint y, GLsizei width, GLsizei height, GLenum format, GLenum type, void* pixels);
void ios32_glRenderbufferStorage(GLenum target, GLenum internalformat, GLsizei width, GLsizei height);
void ios32_glScissor(GLint x, GLint y, GLsizei width, GLsizei height);
void ios32_glShaderSource(GLuint shader, GLsizei count, const GLchar* const* string, const GLint* length);
void ios32_glStencilFunc(GLenum func, GLint ref, GLuint mask);
void ios32_glStencilFuncSeparate(GLenum face, GLenum func, GLint ref, GLuint mask);
void ios32_glStencilMask(GLuint mask);
void ios32_glStencilMaskSeparate(GLenum face, GLuint mask);
void ios32_glStencilOp(GLenum fail, GLenum zfail, GLenum zpass);
void ios32_glStencilOpSeparate(GLenum face, GLenum fail, GLenum zfail, GLenum zpass);
void ios32_glTexImage2D(GLenum target, GLint level, GLint internalformat, GLsizei width, GLsizei height, GLint border, GLenum format, GLenum type, const void* pixels);
void ios32_glTexParameterf(GLenum target, GLenum pname, GLfloat param);
void ios32_glTexParameteri(GLenum target, GLenum pname, GLint param);
void ios32_glTexParameterfv(GLenum target, GLenum pname, const GLfloat* params);
void ios32_glTexParameteriv(GLenum target, GLenum pname, const GLint* params);
void ios32_glTexSubImage2D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLsizei width, GLsizei height, GLenum format, GLenum type, const void* pixels);
void ios32_glUniform1f(GLint location, GLfloat v0);
void ios32_glUniform1fv(GLint location, GLsizei count, const GLfloat* value);
void ios32_glUniform1i(GLint location, GLint v0);
void ios32_glUniform1iv(GLint location, GLsizei count, const GLint* value);
void ios32_glUniform2f(GLint location, GLfloat v0, GLfloat v1);
void ios32_glUniform2fv(GLint location, GLsizei count, const GLfloat* value);
void ios32_glUniform2i(GLint location, GLint v0, GLint v1);
void ios32_glUniform2iv(GLint location, GLsizei count, const GLint* value);
void ios32_glUniform3f(GLint location, GLfloat v0, GLfloat v1, GLfloat v2);
void ios32_glUniform3fv(GLint location, GLsizei count, const GLfloat* value);
void ios32_glUniform3i(GLint location, GLint v0, GLint v1, GLint v2);
void ios32_glUniform3iv(GLint location, GLsizei count, const GLint* value);
void ios32_glUniform4f(GLint location, GLfloat v0, GLfloat v1, GLfloat v2, GLfloat v3);
void ios32_glUniform4fv(GLint location, GLsizei count, const GLfloat* value);
void ios32_glUniform4i(GLint location, GLint v0, GLint v1, GLint v2, GLint v3);
void ios32_glUniform4iv(GLint location, GLsizei count, const GLint* value);
void ios32_glUniformMatrix3fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glUniformMatrix4fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glUseProgram(GLuint program);
void ios32_glValidateProgram(GLuint program);
void ios32_glVertexAttrib4f(GLuint index, GLfloat x, GLfloat y, GLfloat z, GLfloat w);
void ios32_glVertexAttrib4fv(GLuint index, const GLfloat* v);
void ios32_glVertexAttribPointer(GLuint index, GLint size, GLenum type, GLboolean normalized, GLsizei stride, const void* pointer);
void ios32_glViewport(GLint x, GLint y, GLsizei width, GLsizei height);

void ios32_glDepthRangef(GLfloat n, GLfloat f);
void ios32_glBlendColor(GLfloat r, GLfloat g, GLfloat b, GLfloat a);
void ios32_glCopyTexImage2D(GLenum target, GLint level, GLenum internalformat, GLint x, GLint y, GLsizei width, GLsizei height, GLint border);
void ios32_glUniformMatrix2fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glGetVertexAttribPointerv(GLuint index, GLenum pname, void** pointer);
void ios32_glGetVertexAttribfv(GLuint index, GLenum pname, GLfloat* params);
void ios32_glGetVertexAttribiv(GLuint index, GLenum pname, GLint* params);
void ios32_glVertexAttrib1f(GLuint index, GLfloat x);
void ios32_glVertexAttrib2f(GLuint index, GLfloat x, GLfloat y);
void ios32_glVertexAttrib3f(GLuint index, GLfloat x, GLfloat y, GLfloat z);
void ios32_glVertexAttrib1fv(GLuint index, const GLfloat* v);
void ios32_glVertexAttrib2fv(GLuint index, const GLfloat* v);
void ios32_glVertexAttrib3fv(GLuint index, const GLfloat* v);
void ios32_glSampleCoverage(GLfloat value, GLboolean invert);
void ios32_glReleaseShaderCompiler(void);
GLboolean ios32_glIsShader(GLuint shader);
GLboolean ios32_glIsBuffer(GLuint buffer);
GLboolean ios32_glIsFramebuffer(GLuint framebuffer);
GLboolean ios32_glIsRenderbuffer(GLuint renderbuffer);
void ios32_glGetAttachedShaders(GLuint program, GLsizei maxCount, GLsizei* count, GLuint* shaders);
void ios32_glGetTexParameterfv(GLenum target, GLenum pname, GLfloat* params);
void ios32_glShaderBinary(GLsizei n, const GLuint* shaders, GLenum binaryformat, const void* binary, GLsizei length);
void ios32_glTexStorage2DEXT(GLenum target, GLsizei levels, GLenum internalformat, GLsizei width, GLsizei height);
void ios32_glTexStorage2D(GLenum target, GLsizei levels, GLenum internalformat, GLsizei width, GLsizei height);
void ios32_glPushGroupMarkerEXT(GLsizei length, const GLchar* marker);
void ios32_glPopGroupMarkerEXT(void);
void ios32_glInsertEventMarkerEXT(GLsizei length, const GLchar* marker);
void ios32_glLabelObjectEXT(GLenum type, GLuint object, GLsizei length, const GLchar* label);
void ios32_glGetObjectLabelEXT(GLenum type, GLuint object, GLsizei bufSize, GLsizei* length, GLchar* label);
void ios32_glGetUniformfv(GLuint program, GLint location, GLfloat* params);

// ---- OpenGL ES 3.0
//
// Routed for the same reason as everything above, and the reason is sharper
// here: an entry point that is *not* routed reaches the real driver even while
// Metal is answering the rest of the frame, and a frame drawn half by each
// backend is a frame nobody has thought about. So all thirty-two go through
// ios32_gl* whether the Metal arm can answer them or not; what the Metal arm
// does with the ones it cannot is decline them and say so, which is a fact the
// guest can read out of glGetError. See metal_gl.mm.
void ios32_glBeginQuery(GLenum target, GLuint id);
void ios32_glBeginTransformFeedback(GLenum primitiveMode);
void ios32_glBindBufferBase(GLenum target, GLuint index, GLuint buffer);
void ios32_glBindTransformFeedback(GLenum target, GLuint id);
void ios32_glBindVertexArray(GLuint array);
void ios32_glBlitFramebuffer(GLint srcX0, GLint srcY0, GLint srcX1, GLint srcY1, GLint dstX0, GLint dstY0, GLint dstX1, GLint dstY1, GLbitfield mask, GLenum filter);
void ios32_glDeleteQueries(GLsizei n, const GLuint* ids);
void ios32_glDeleteTransformFeedbacks(GLsizei n, const GLuint* ids);
void ios32_glDeleteVertexArrays(GLsizei n, const GLuint* arrays);
void ios32_glDrawBuffers(GLsizei n, const GLenum* bufs);
void ios32_glEndQuery(GLenum target);
void ios32_glEndTransformFeedback(void);
void ios32_glFlushMappedBufferRange(GLenum target, GLintptr offset, GLsizeiptr length);
void ios32_glGenQueries(GLsizei n, GLuint* ids);
void ios32_glGenTransformFeedbacks(GLsizei n, GLuint* ids);
void ios32_glGenVertexArrays(GLsizei n, GLuint* arrays);
void ios32_glGetActiveUniformBlockName(GLuint program, GLuint uniformBlockIndex, GLsizei bufSize, GLsizei* length, GLchar* uniformBlockName);
void ios32_glGetActiveUniformBlockiv(GLuint program, GLuint uniformBlockIndex, GLenum pname, GLint* params);
void ios32_glGetActiveUniformsiv(GLuint program, GLsizei uniformCount, const GLuint* uniformIndices, GLenum pname, GLint* params);
void ios32_glGetProgramBinary(GLuint program, GLsizei bufSize, GLsizei* length, GLenum* binaryFormat, void* binary);
void ios32_glGetQueryObjectuiv(GLuint id, GLenum pname, GLuint* params);
GLuint ios32_glGetUniformBlockIndex(GLuint program, const GLchar* uniformBlockName);
void ios32_glInvalidateFramebuffer(GLenum target, GLsizei numAttachments, const GLenum* attachments);
void ios32_glGetBooleanv(GLenum pname, GLboolean* params);
void ios32_glGetBufferParameteriv(GLenum target, GLenum pname, GLint* params);
void* ios32_glMapBufferOES(GLenum target, GLenum access);
void* ios32_glMapBufferRange(GLenum target, GLintptr offset, GLsizeiptr length, GLbitfield access);
void ios32_glProgramBinary(GLuint program, GLenum binaryFormat, const void* binary, GLsizei length);
void ios32_glReadBuffer(GLenum src);
void ios32_glRenderbufferStorageMultisample(GLenum target, GLsizei samples, GLenum internalformat, GLsizei width, GLsizei height);
void ios32_glRenderbufferStorageMultisampleAPPLE(GLenum target, GLsizei samples, GLenum internalformat, GLsizei width, GLsizei height);
void ios32_glResolveMultisampleFramebufferAPPLE(void);
void ios32_glDiscardFramebufferEXT(GLenum target, GLsizei count, const GLenum* attachments);
void ios32_glTexImage3D(GLenum target, GLint level, GLint internalformat, GLsizei width, GLsizei height, GLsizei depth, GLint border, GLenum format, GLenum type, const void* pixels);
void ios32_glTransformFeedbackVaryings(GLuint program, GLsizei count, const GLchar* const* varyings, GLenum bufferMode);
void ios32_glUniformBlockBinding(GLuint program, GLuint uniformBlockIndex, GLuint uniformBlockBinding);
GLboolean ios32_glUnmapBuffer(GLenum target);
void ios32_glVertexAttribIPointer(GLuint index, GLint size, GLenum type, GLsizei stride, const void* pointer);

// The rest of ES 3.0 the corpus calls, and the two ES 2.0 extensions of the
// same era that came with it -- separate shader objects, and APPLE's
// texture-level copy. Routed for the reason above; see the end of metal_gl.mm
// for what the Metal arm makes of each.
const GLubyte* ios32_glGetStringi(GLenum name, GLuint index);
void ios32_glTexSubImage3D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLint zoffset, GLsizei width, GLsizei height, GLsizei depth, GLenum format, GLenum type, const void* pixels);
void ios32_glCompressedTexImage3D(GLenum target, GLint level, GLenum internalformat, GLsizei width, GLsizei height, GLsizei depth, GLint border, GLsizei imageSize, const void* data);
void ios32_glCompressedTexSubImage3D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLint zoffset, GLsizei width, GLsizei height, GLsizei depth, GLenum format, GLsizei imageSize, const void* data);
void ios32_glTexStorage3D(GLenum target, GLsizei levels, GLenum internalformat, GLsizei width, GLsizei height, GLsizei depth);
void ios32_glCopyTexSubImage3D(GLenum target, GLint level, GLint xoffset, GLint yoffset, GLint zoffset, GLint x, GLint y, GLsizei width, GLsizei height);
void ios32_glFramebufferTextureLayer(GLenum target, GLenum attachment, GLuint texture, GLint level, GLint layer);
void ios32_glBindBufferRange(GLenum target, GLuint index, GLuint buffer, GLintptr offset, GLsizeiptr size);
void ios32_glGetIntegeri_v(GLenum target, GLuint index, GLint* data);
void ios32_glGetInteger64i_v(GLenum target, GLuint index, GLint64* data);
void ios32_glGetTransformFeedbackVarying(GLuint program, GLuint index, GLsizei bufSize, GLsizei* length, GLsizei* size, GLenum* type, GLchar* name);
void ios32_glPauseTransformFeedback(void);
void ios32_glResumeTransformFeedback(void);
GLboolean ios32_glIsTransformFeedback(GLuint id);
void ios32_glProgramParameteri(GLuint program, GLenum pname, GLint value);
void ios32_glGenSamplers(GLsizei count, GLuint* samplers);
void ios32_glDeleteSamplers(GLsizei count, const GLuint* samplers);
void ios32_glBindSampler(GLuint unit, GLuint sampler);
GLboolean ios32_glIsSampler(GLuint sampler);
void ios32_glSamplerParameteri(GLuint sampler, GLenum pname, GLint param);
void ios32_glSamplerParameteriv(GLuint sampler, GLenum pname, const GLint* param);
void ios32_glSamplerParameterf(GLuint sampler, GLenum pname, GLfloat param);
void ios32_glSamplerParameterfv(GLuint sampler, GLenum pname, const GLfloat* param);
void ios32_glGetSamplerParameteriv(GLuint sampler, GLenum pname, GLint* params);
void ios32_glGetSamplerParameterfv(GLuint sampler, GLenum pname, GLfloat* params);
void ios32_glClearBufferiv(GLenum buffer, GLint drawbuffer, const GLint* value);
void ios32_glClearBufferuiv(GLenum buffer, GLint drawbuffer, const GLuint* value);
void ios32_glClearBufferfv(GLenum buffer, GLint drawbuffer, const GLfloat* value);
void ios32_glClearBufferfi(GLenum buffer, GLint drawbuffer, GLfloat depth, GLint stencil);
void ios32_glCopyBufferSubData(GLenum readTarget, GLenum writeTarget, GLintptr readOffset, GLintptr writeOffset, GLsizeiptr size);
void ios32_glGetBufferParameteri64v(GLenum target, GLenum pname, GLint64* params);
GLint ios32_glGetFragDataLocation(GLuint program, const GLchar* name);
void ios32_glGetInternalformativ(GLenum target, GLenum internalformat, GLenum pname, GLsizei bufSize, GLint* params);
void ios32_glGetUniformIndices(GLuint program, GLsizei uniformCount, const GLchar* const* uniformNames, GLuint* uniformIndices);
void ios32_glGetUniformuiv(GLuint program, GLint location, GLuint* params);
void ios32_glGetVertexAttribIiv(GLuint index, GLenum pname, GLint* params);
void ios32_glGetVertexAttribIuiv(GLuint index, GLenum pname, GLuint* params);
void ios32_glVertexAttribI4i(GLuint index, GLint x, GLint y, GLint z, GLint w);
void ios32_glVertexAttribI4iv(GLuint index, const GLint* v);
void ios32_glVertexAttribI4ui(GLuint index, GLuint x, GLuint y, GLuint z, GLuint w);
void ios32_glVertexAttribI4uiv(GLuint index, const GLuint* v);
void ios32_glInvalidateSubFramebuffer(GLenum target, GLsizei numAttachments, const GLenum* attachments, GLint x, GLint y, GLsizei width, GLsizei height);
GLboolean ios32_glIsVertexArray(GLuint array);
void ios32_glUniform1ui(GLint location, GLuint v0);
void ios32_glUniform2ui(GLint location, GLuint v0, GLuint v1);
void ios32_glUniform3ui(GLint location, GLuint v0, GLuint v1, GLuint v2);
void ios32_glUniform4ui(GLint location, GLuint v0, GLuint v1, GLuint v2, GLuint v3);
void ios32_glUniform1uiv(GLint location, GLsizei count, const GLuint* value);
void ios32_glUniform2uiv(GLint location, GLsizei count, const GLuint* value);
void ios32_glUniform3uiv(GLint location, GLsizei count, const GLuint* value);
void ios32_glUniform4uiv(GLint location, GLsizei count, const GLuint* value);
void ios32_glUniformMatrix2x3fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glUniformMatrix2x4fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glUniformMatrix3x2fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glUniformMatrix3x4fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glUniformMatrix4x2fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glUniformMatrix4x3fv(GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glProgramParameteriEXT(GLuint program, GLenum pname, GLint value);
void ios32_glGenProgramPipelinesEXT(GLsizei n, GLuint* pipelines);
void ios32_glDeleteProgramPipelinesEXT(GLsizei n, const GLuint* pipelines);
void ios32_glBindProgramPipelineEXT(GLuint pipeline);
GLboolean ios32_glIsProgramPipelineEXT(GLuint pipeline);
void ios32_glUseProgramStagesEXT(GLuint pipeline, GLbitfield stages, GLuint program);
void ios32_glActiveShaderProgramEXT(GLuint pipeline, GLuint program);
void ios32_glValidateProgramPipelineEXT(GLuint pipeline);
void ios32_glGetProgramPipelineivEXT(GLuint pipeline, GLenum pname, GLint* params);
void ios32_glGetProgramPipelineInfoLogEXT(GLuint pipeline, GLsizei bufSize, GLsizei* length, GLchar* infoLog);
GLuint ios32_glCreateShaderProgramvEXT(GLenum type, GLsizei count, const GLchar* const* strings);
void ios32_glProgramUniform1fEXT(GLuint program, GLint location, GLfloat x);
void ios32_glProgramUniform2fEXT(GLuint program, GLint location, GLfloat x, GLfloat y);
void ios32_glProgramUniform3fEXT(GLuint program, GLint location, GLfloat x, GLfloat y, GLfloat z);
void ios32_glProgramUniform4fEXT(GLuint program, GLint location, GLfloat x, GLfloat y, GLfloat z, GLfloat w);
void ios32_glProgramUniform1iEXT(GLuint program, GLint location, GLint x);
void ios32_glProgramUniform2iEXT(GLuint program, GLint location, GLint x, GLint y);
void ios32_glProgramUniform3iEXT(GLuint program, GLint location, GLint x, GLint y, GLint z);
void ios32_glProgramUniform4iEXT(GLuint program, GLint location, GLint x, GLint y, GLint z, GLint w);
void ios32_glProgramUniform1uiEXT(GLuint program, GLint location, GLuint x);
void ios32_glProgramUniform2uiEXT(GLuint program, GLint location, GLuint x, GLuint y);
void ios32_glProgramUniform3uiEXT(GLuint program, GLint location, GLuint x, GLuint y, GLuint z);
void ios32_glProgramUniform4uiEXT(GLuint program, GLint location, GLuint x, GLuint y, GLuint z, GLuint w);
void ios32_glProgramUniform1fvEXT(GLuint program, GLint location, GLsizei count, const GLfloat* value);
void ios32_glProgramUniform2fvEXT(GLuint program, GLint location, GLsizei count, const GLfloat* value);
void ios32_glProgramUniform3fvEXT(GLuint program, GLint location, GLsizei count, const GLfloat* value);
void ios32_glProgramUniform4fvEXT(GLuint program, GLint location, GLsizei count, const GLfloat* value);
void ios32_glProgramUniform1ivEXT(GLuint program, GLint location, GLsizei count, const GLint* value);
void ios32_glProgramUniform2ivEXT(GLuint program, GLint location, GLsizei count, const GLint* value);
void ios32_glProgramUniform3ivEXT(GLuint program, GLint location, GLsizei count, const GLint* value);
void ios32_glProgramUniform4ivEXT(GLuint program, GLint location, GLsizei count, const GLint* value);
void ios32_glProgramUniform1uivEXT(GLuint program, GLint location, GLsizei count, const GLuint* value);
void ios32_glProgramUniform2uivEXT(GLuint program, GLint location, GLsizei count, const GLuint* value);
void ios32_glProgramUniform3uivEXT(GLuint program, GLint location, GLsizei count, const GLuint* value);
void ios32_glProgramUniform4uivEXT(GLuint program, GLint location, GLsizei count, const GLuint* value);
void ios32_glProgramUniformMatrix2fvEXT(GLuint program, GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glProgramUniformMatrix3fvEXT(GLuint program, GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glProgramUniformMatrix4fvEXT(GLuint program, GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glProgramUniformMatrix2x3fvEXT(GLuint program, GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glProgramUniformMatrix2x4fvEXT(GLuint program, GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glProgramUniformMatrix3x2fvEXT(GLuint program, GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glProgramUniformMatrix3x4fvEXT(GLuint program, GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glProgramUniformMatrix4x2fvEXT(GLuint program, GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glProgramUniformMatrix4x3fvEXT(GLuint program, GLint location, GLsizei count, GLboolean transpose, const GLfloat* value);
void ios32_glCopyTextureLevelsAPPLE(GLuint destinationTexture, GLuint sourceTexture, GLint sourceBaseLevel, GLsizei sourceLevelCount);
GLsync ios32_glFenceSync(GLenum condition, GLbitfield flags);
GLboolean ios32_glIsSync(GLsync sync);
void ios32_glDeleteSync(GLsync sync);
GLenum ios32_glClientWaitSync(GLsync sync, GLbitfield flags, GLuint64 timeout);
void ios32_glWaitSync(GLsync sync, GLbitfield flags, GLuint64 timeout);
void ios32_glGetSynciv(GLsync sync, GLenum pname, GLsizei bufSize, GLsizei* length, GLint* values);
void ios32_glGetInteger64v(GLenum pname, GLint64* data);
void ios32_glDrawArraysInstanced(GLenum mode, GLint first, GLsizei count, GLsizei instances);
void ios32_glDrawElementsInstanced(GLenum mode, GLsizei count, GLenum type, const void* indices, GLsizei instances);
void ios32_glVertexAttribDivisor(GLuint index, GLuint divisor);
GLboolean ios32_glIsQuery(GLuint id);
void ios32_glGetQueryiv(GLenum target, GLenum pname, GLint* params);
}  // extern "C"

// The redirection itself. Nothing below this line may include a GL header.
#define glActiveTexture ios32_glActiveTexture
#define glAttachShader ios32_glAttachShader
#define glBindAttribLocation ios32_glBindAttribLocation
#define glBindBuffer ios32_glBindBuffer
#define glBindFramebuffer ios32_glBindFramebuffer
#define glBindRenderbuffer ios32_glBindRenderbuffer
#define glBindTexture ios32_glBindTexture
#define glBlendEquation ios32_glBlendEquation
#define glBlendEquationSeparate ios32_glBlendEquationSeparate
#define glBlendFunc ios32_glBlendFunc
#define glBlendFuncSeparate ios32_glBlendFuncSeparate
#define glBufferData ios32_glBufferData
#define glBufferSubData ios32_glBufferSubData
#define glCheckFramebufferStatus ios32_glCheckFramebufferStatus
#define glClear ios32_glClear
#define glClearColor ios32_glClearColor
#define glClearDepthf ios32_glClearDepthf
#define glClearStencil ios32_glClearStencil
#define glColorMask ios32_glColorMask
#define glCompileShader ios32_glCompileShader
#define glCompressedTexImage2D ios32_glCompressedTexImage2D
#define glCompressedTexSubImage2D ios32_glCompressedTexSubImage2D
#define glCopyTexSubImage2D ios32_glCopyTexSubImage2D
#define glCreateProgram ios32_glCreateProgram
#define glCreateShader ios32_glCreateShader
#define glCullFace ios32_glCullFace
#define glDeleteBuffers ios32_glDeleteBuffers
#define glDeleteFramebuffers ios32_glDeleteFramebuffers
#define glDeleteProgram ios32_glDeleteProgram
#define glDeleteRenderbuffers ios32_glDeleteRenderbuffers
#define glDeleteShader ios32_glDeleteShader
#define glDeleteTextures ios32_glDeleteTextures
#define glDepthFunc ios32_glDepthFunc
#define glDepthMask ios32_glDepthMask
#define glDetachShader ios32_glDetachShader
#define glDisable ios32_glDisable
#define glDisableVertexAttribArray ios32_glDisableVertexAttribArray
#define glDrawArrays ios32_glDrawArrays
#define glDrawElements ios32_glDrawElements
#define glEnable ios32_glEnable
#define glEnableVertexAttribArray ios32_glEnableVertexAttribArray
#define glFinish ios32_glFinish
#define glFlush ios32_glFlush
#define glFramebufferRenderbuffer ios32_glFramebufferRenderbuffer
#define glFramebufferTexture2D ios32_glFramebufferTexture2D
#define glFrontFace ios32_glFrontFace
#define glGenBuffers ios32_glGenBuffers
#define glGenFramebuffers ios32_glGenFramebuffers
#define glGenRenderbuffers ios32_glGenRenderbuffers
#define glGenTextures ios32_glGenTextures
#define glGenerateMipmap ios32_glGenerateMipmap
#define glGetActiveAttrib ios32_glGetActiveAttrib
#define glGetActiveUniform ios32_glGetActiveUniform
#define glGetAttribLocation ios32_glGetAttribLocation
#define glGetError ios32_glGetError
#define glGetFloatv ios32_glGetFloatv
#define glGetFramebufferAttachmentParameteriv ios32_glGetFramebufferAttachmentParameteriv
#define glGetIntegerv ios32_glGetIntegerv
#define glGetProgramInfoLog ios32_glGetProgramInfoLog
#define glGetProgramiv ios32_glGetProgramiv
#define glGetRenderbufferParameteriv ios32_glGetRenderbufferParameteriv
#define glGetShaderInfoLog ios32_glGetShaderInfoLog
#define glGetShaderSource ios32_glGetShaderSource
#define glGetShaderiv ios32_glGetShaderiv
#define glGetShaderPrecisionFormat ios32_glGetShaderPrecisionFormat
#define glGetString ios32_glGetString
#define glGetTexParameteriv ios32_glGetTexParameteriv
#define glGetUniformLocation ios32_glGetUniformLocation
#define glGetUniformiv ios32_glGetUniformiv
#define glHint ios32_glHint
#define glIsEnabled ios32_glIsEnabled
#define glIsProgram ios32_glIsProgram
#define glIsTexture ios32_glIsTexture
#define glLineWidth ios32_glLineWidth
#define glLinkProgram ios32_glLinkProgram
#define glPixelStorei ios32_glPixelStorei
#define glPolygonOffset ios32_glPolygonOffset
#define glReadPixels ios32_glReadPixels
#define glRenderbufferStorage ios32_glRenderbufferStorage
#define glScissor ios32_glScissor
#define glShaderSource ios32_glShaderSource
#define glStencilFunc ios32_glStencilFunc
#define glStencilFuncSeparate ios32_glStencilFuncSeparate
#define glStencilMask ios32_glStencilMask
#define glStencilMaskSeparate ios32_glStencilMaskSeparate
#define glStencilOp ios32_glStencilOp
#define glStencilOpSeparate ios32_glStencilOpSeparate
#define glTexImage2D ios32_glTexImage2D
#define glTexParameterf ios32_glTexParameterf
#define glTexParameteri ios32_glTexParameteri
#define glTexParameterfv ios32_glTexParameterfv
#define glTexParameteriv ios32_glTexParameteriv
#define glTexSubImage2D ios32_glTexSubImage2D
#define glUniform1f ios32_glUniform1f
#define glUniform1fv ios32_glUniform1fv
#define glUniform1i ios32_glUniform1i
#define glUniform1iv ios32_glUniform1iv
#define glUniform2f ios32_glUniform2f
#define glUniform2fv ios32_glUniform2fv
#define glUniform2i ios32_glUniform2i
#define glUniform2iv ios32_glUniform2iv
#define glUniform3f ios32_glUniform3f
#define glUniform3fv ios32_glUniform3fv
#define glUniform3i ios32_glUniform3i
#define glUniform3iv ios32_glUniform3iv
#define glUniform4f ios32_glUniform4f
#define glUniform4fv ios32_glUniform4fv
#define glUniform4i ios32_glUniform4i
#define glUniform4iv ios32_glUniform4iv
#define glUniformMatrix3fv ios32_glUniformMatrix3fv
#define glUniformMatrix4fv ios32_glUniformMatrix4fv
#define glUseProgram ios32_glUseProgram
#define glValidateProgram ios32_glValidateProgram
#define glVertexAttrib4f ios32_glVertexAttrib4f
#define glVertexAttrib4fv ios32_glVertexAttrib4fv
#define glVertexAttribPointer ios32_glVertexAttribPointer
#define glViewport ios32_glViewport
#define glBeginQuery ios32_glBeginQuery
#define glBeginTransformFeedback ios32_glBeginTransformFeedback
#define glBindBufferBase ios32_glBindBufferBase
#define glBindTransformFeedback ios32_glBindTransformFeedback
#define glBindVertexArray ios32_glBindVertexArray
#define glBlitFramebuffer ios32_glBlitFramebuffer
#define glDeleteQueries ios32_glDeleteQueries
#define glDeleteTransformFeedbacks ios32_glDeleteTransformFeedbacks
#define glDeleteVertexArrays ios32_glDeleteVertexArrays
#define glDrawBuffers ios32_glDrawBuffers
#define glEndQuery ios32_glEndQuery
#define glEndTransformFeedback ios32_glEndTransformFeedback
#define glFlushMappedBufferRange ios32_glFlushMappedBufferRange
#define glGenQueries ios32_glGenQueries
#define glGenTransformFeedbacks ios32_glGenTransformFeedbacks
#define glGenVertexArrays ios32_glGenVertexArrays
#define glGetActiveUniformBlockName ios32_glGetActiveUniformBlockName
#define glGetActiveUniformBlockiv ios32_glGetActiveUniformBlockiv
#define glGetActiveUniformsiv ios32_glGetActiveUniformsiv
#define glGetProgramBinary ios32_glGetProgramBinary
#define glGetQueryObjectuiv ios32_glGetQueryObjectuiv
#define glGetUniformBlockIndex ios32_glGetUniformBlockIndex
#define glInvalidateFramebuffer ios32_glInvalidateFramebuffer
#define glGetBooleanv ios32_glGetBooleanv
#define glGetBufferParameteriv ios32_glGetBufferParameteriv
#define glMapBufferOES ios32_glMapBufferOES
#define glMapBufferRange ios32_glMapBufferRange
#define glProgramBinary ios32_glProgramBinary
#define glReadBuffer ios32_glReadBuffer
#define glRenderbufferStorageMultisample ios32_glRenderbufferStorageMultisample
#define glTexImage3D ios32_glTexImage3D
#define glTransformFeedbackVaryings ios32_glTransformFeedbackVaryings
#define glUniformBlockBinding ios32_glUniformBlockBinding
#define glUnmapBuffer ios32_glUnmapBuffer
#define glVertexAttribIPointer ios32_glVertexAttribIPointer
#define glDepthRangef ios32_glDepthRangef
#define glBlendColor ios32_glBlendColor
#define glCopyTexImage2D ios32_glCopyTexImage2D
#define glUniformMatrix2fv ios32_glUniformMatrix2fv
#define glGetVertexAttribPointerv ios32_glGetVertexAttribPointerv
#define glGetVertexAttribfv ios32_glGetVertexAttribfv
#define glGetVertexAttribiv ios32_glGetVertexAttribiv
#define glVertexAttrib1f ios32_glVertexAttrib1f
#define glVertexAttrib2f ios32_glVertexAttrib2f
#define glVertexAttrib3f ios32_glVertexAttrib3f
#define glVertexAttrib1fv ios32_glVertexAttrib1fv
#define glVertexAttrib2fv ios32_glVertexAttrib2fv
#define glVertexAttrib3fv ios32_glVertexAttrib3fv
#define glSampleCoverage ios32_glSampleCoverage
#define glReleaseShaderCompiler ios32_glReleaseShaderCompiler
#define glIsShader ios32_glIsShader
#define glIsBuffer ios32_glIsBuffer
#define glIsFramebuffer ios32_glIsFramebuffer
#define glIsRenderbuffer ios32_glIsRenderbuffer
#define glGetAttachedShaders ios32_glGetAttachedShaders
#define glGetTexParameterfv ios32_glGetTexParameterfv
#define glShaderBinary ios32_glShaderBinary
#define glTexStorage2DEXT ios32_glTexStorage2DEXT
#define glTexStorage2D ios32_glTexStorage2D
#define glPushGroupMarkerEXT ios32_glPushGroupMarkerEXT
#define glPopGroupMarkerEXT ios32_glPopGroupMarkerEXT
#define glInsertEventMarkerEXT ios32_glInsertEventMarkerEXT
#define glLabelObjectEXT ios32_glLabelObjectEXT
#define glGetObjectLabelEXT ios32_glGetObjectLabelEXT
#define glGetUniformfv ios32_glGetUniformfv
#define glGetStringi ios32_glGetStringi
#define glTexSubImage3D ios32_glTexSubImage3D
#define glCompressedTexImage3D ios32_glCompressedTexImage3D
#define glCompressedTexSubImage3D ios32_glCompressedTexSubImage3D
#define glTexStorage3D ios32_glTexStorage3D
#define glCopyTexSubImage3D ios32_glCopyTexSubImage3D
#define glFramebufferTextureLayer ios32_glFramebufferTextureLayer
#define glBindBufferRange ios32_glBindBufferRange
#define glGetIntegeri_v ios32_glGetIntegeri_v
#define glGetInteger64i_v ios32_glGetInteger64i_v
#define glGetTransformFeedbackVarying ios32_glGetTransformFeedbackVarying
#define glPauseTransformFeedback ios32_glPauseTransformFeedback
#define glResumeTransformFeedback ios32_glResumeTransformFeedback
#define glIsTransformFeedback ios32_glIsTransformFeedback
#define glProgramParameteri ios32_glProgramParameteri
#define glGenSamplers ios32_glGenSamplers
#define glDeleteSamplers ios32_glDeleteSamplers
#define glBindSampler ios32_glBindSampler
#define glIsSampler ios32_glIsSampler
#define glSamplerParameteri ios32_glSamplerParameteri
#define glSamplerParameteriv ios32_glSamplerParameteriv
#define glSamplerParameterf ios32_glSamplerParameterf
#define glSamplerParameterfv ios32_glSamplerParameterfv
#define glGetSamplerParameteriv ios32_glGetSamplerParameteriv
#define glGetSamplerParameterfv ios32_glGetSamplerParameterfv
#define glClearBufferiv ios32_glClearBufferiv
#define glClearBufferuiv ios32_glClearBufferuiv
#define glClearBufferfv ios32_glClearBufferfv
#define glClearBufferfi ios32_glClearBufferfi
#define glCopyBufferSubData ios32_glCopyBufferSubData
#define glGetBufferParameteri64v ios32_glGetBufferParameteri64v
#define glGetFragDataLocation ios32_glGetFragDataLocation
#define glGetInternalformativ ios32_glGetInternalformativ
#define glGetUniformIndices ios32_glGetUniformIndices
#define glGetUniformuiv ios32_glGetUniformuiv
#define glGetVertexAttribIiv ios32_glGetVertexAttribIiv
#define glGetVertexAttribIuiv ios32_glGetVertexAttribIuiv
#define glVertexAttribI4i ios32_glVertexAttribI4i
#define glVertexAttribI4iv ios32_glVertexAttribI4iv
#define glVertexAttribI4ui ios32_glVertexAttribI4ui
#define glVertexAttribI4uiv ios32_glVertexAttribI4uiv
#define glInvalidateSubFramebuffer ios32_glInvalidateSubFramebuffer
#define glIsVertexArray ios32_glIsVertexArray
#define glUniform1ui ios32_glUniform1ui
#define glUniform2ui ios32_glUniform2ui
#define glUniform3ui ios32_glUniform3ui
#define glUniform4ui ios32_glUniform4ui
#define glUniform1uiv ios32_glUniform1uiv
#define glUniform2uiv ios32_glUniform2uiv
#define glUniform3uiv ios32_glUniform3uiv
#define glUniform4uiv ios32_glUniform4uiv
#define glUniformMatrix2x3fv ios32_glUniformMatrix2x3fv
#define glUniformMatrix2x4fv ios32_glUniformMatrix2x4fv
#define glUniformMatrix3x2fv ios32_glUniformMatrix3x2fv
#define glUniformMatrix3x4fv ios32_glUniformMatrix3x4fv
#define glUniformMatrix4x2fv ios32_glUniformMatrix4x2fv
#define glUniformMatrix4x3fv ios32_glUniformMatrix4x3fv
#define glProgramParameteriEXT ios32_glProgramParameteriEXT
#define glGenProgramPipelinesEXT ios32_glGenProgramPipelinesEXT
#define glDeleteProgramPipelinesEXT ios32_glDeleteProgramPipelinesEXT
#define glBindProgramPipelineEXT ios32_glBindProgramPipelineEXT
#define glIsProgramPipelineEXT ios32_glIsProgramPipelineEXT
#define glUseProgramStagesEXT ios32_glUseProgramStagesEXT
#define glActiveShaderProgramEXT ios32_glActiveShaderProgramEXT
#define glValidateProgramPipelineEXT ios32_glValidateProgramPipelineEXT
#define glGetProgramPipelineivEXT ios32_glGetProgramPipelineivEXT
#define glGetProgramPipelineInfoLogEXT ios32_glGetProgramPipelineInfoLogEXT
#define glCreateShaderProgramvEXT ios32_glCreateShaderProgramvEXT
#define glProgramUniform1fEXT ios32_glProgramUniform1fEXT
#define glProgramUniform2fEXT ios32_glProgramUniform2fEXT
#define glProgramUniform3fEXT ios32_glProgramUniform3fEXT
#define glProgramUniform4fEXT ios32_glProgramUniform4fEXT
#define glProgramUniform1iEXT ios32_glProgramUniform1iEXT
#define glProgramUniform2iEXT ios32_glProgramUniform2iEXT
#define glProgramUniform3iEXT ios32_glProgramUniform3iEXT
#define glProgramUniform4iEXT ios32_glProgramUniform4iEXT
#define glProgramUniform1uiEXT ios32_glProgramUniform1uiEXT
#define glProgramUniform2uiEXT ios32_glProgramUniform2uiEXT
#define glProgramUniform3uiEXT ios32_glProgramUniform3uiEXT
#define glProgramUniform4uiEXT ios32_glProgramUniform4uiEXT
#define glProgramUniform1fvEXT ios32_glProgramUniform1fvEXT
#define glProgramUniform2fvEXT ios32_glProgramUniform2fvEXT
#define glProgramUniform3fvEXT ios32_glProgramUniform3fvEXT
#define glProgramUniform4fvEXT ios32_glProgramUniform4fvEXT
#define glProgramUniform1ivEXT ios32_glProgramUniform1ivEXT
#define glProgramUniform2ivEXT ios32_glProgramUniform2ivEXT
#define glProgramUniform3ivEXT ios32_glProgramUniform3ivEXT
#define glProgramUniform4ivEXT ios32_glProgramUniform4ivEXT
#define glProgramUniform1uivEXT ios32_glProgramUniform1uivEXT
#define glProgramUniform2uivEXT ios32_glProgramUniform2uivEXT
#define glProgramUniform3uivEXT ios32_glProgramUniform3uivEXT
#define glProgramUniform4uivEXT ios32_glProgramUniform4uivEXT
#define glProgramUniformMatrix2fvEXT ios32_glProgramUniformMatrix2fvEXT
#define glProgramUniformMatrix3fvEXT ios32_glProgramUniformMatrix3fvEXT
#define glProgramUniformMatrix4fvEXT ios32_glProgramUniformMatrix4fvEXT
#define glProgramUniformMatrix2x3fvEXT ios32_glProgramUniformMatrix2x3fvEXT
#define glProgramUniformMatrix2x4fvEXT ios32_glProgramUniformMatrix2x4fvEXT
#define glProgramUniformMatrix3x2fvEXT ios32_glProgramUniformMatrix3x2fvEXT
#define glProgramUniformMatrix3x4fvEXT ios32_glProgramUniformMatrix3x4fvEXT
#define glProgramUniformMatrix4x2fvEXT ios32_glProgramUniformMatrix4x2fvEXT
#define glProgramUniformMatrix4x3fvEXT ios32_glProgramUniformMatrix4x3fvEXT
#define glCopyTextureLevelsAPPLE ios32_glCopyTextureLevelsAPPLE
#define glFenceSync ios32_glFenceSync
#define glIsSync ios32_glIsSync
#define glDeleteSync ios32_glDeleteSync
#define glClientWaitSync ios32_glClientWaitSync
#define glWaitSync ios32_glWaitSync
#define glGetSynciv ios32_glGetSynciv
#define glGetInteger64v ios32_glGetInteger64v
#define glDrawArraysInstanced ios32_glDrawArraysInstanced
#define glDrawElementsInstanced ios32_glDrawElementsInstanced
#define glVertexAttribDivisor ios32_glVertexAttribDivisor
#define glIsQuery ios32_glIsQuery
#define glGetQueryiv ios32_glGetQueryiv
