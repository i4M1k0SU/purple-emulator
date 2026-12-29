// Part of core/src/bridge/gles_bridge.mm: GlesBridge::call()'s chain: samplers, program pipelines, the EXT program uniforms, fences and what came last.
    case 213:
    if (sym == "_glIsTransformFeedback") {
        const GLuint id = a.u();
        ret(static_cast<uint32_t>(glIsTransformFeedback(id)));
        return true;
    }
    case 214:
    if (sym == "_glProgramParameteri") {
        const GLuint program = a.u();
        const GLenum pname = a.u();
        const GLint value = a.i();
        glProgramParameteri(program, pname, value);
        return true;
    }
    case 215:
    if (sym == "_glGenSamplers") {
        const GLsizei count = a.i();
        const uint32_t samplers = a.u();
        glGenSamplers(count, static_cast<GLuint*>(ptr(samplers)));
        return true;
    }
    case 216:
    if (sym == "_glDeleteSamplers") {
        const GLsizei count = a.i();
        const uint32_t samplers = a.u();
        glDeleteSamplers(count, static_cast<const GLuint*>(ptr(samplers)));
        return true;
    }
    case 217:
    if (sym == "_glBindSampler") {
        const GLuint unit = a.u();
        const GLuint sampler = a.u();
        glBindSampler(unit, sampler);
        return true;
    }
    case 218:
    if (sym == "_glIsSampler") {
        const GLuint sampler = a.u();
        ret(static_cast<uint32_t>(glIsSampler(sampler)));
        return true;
    }
    case 219:
    if (sym == "_glSamplerParameteri") {
        const GLuint sampler = a.u();
        const GLenum pname = a.u();
        const GLint param = a.i();
        glSamplerParameteri(sampler, pname, param);
        return true;
    }
    case 220:
    if (sym == "_glSamplerParameteriv") {
        const GLuint sampler = a.u();
        const GLenum pname = a.u();
        const uint32_t param = a.u();
        glSamplerParameteriv(sampler, pname, static_cast<const GLint*>(ptr(param)));
        return true;
    }
    case 221:
    if (sym == "_glSamplerParameterf") {
        const GLuint sampler = a.u();
        const GLenum pname = a.u();
        const GLfloat param = a.f();
        glSamplerParameterf(sampler, pname, param);
        return true;
    }
    case 222:
    if (sym == "_glSamplerParameterfv") {
        const GLuint sampler = a.u();
        const GLenum pname = a.u();
        const uint32_t param = a.u();
        glSamplerParameterfv(sampler, pname, static_cast<const GLfloat*>(ptr(param)));
        return true;
    }
    case 223:
    if (sym == "_glGetSamplerParameteriv") {
        const GLuint sampler = a.u();
        const GLenum pname = a.u();
        const uint32_t params = a.u();
        glGetSamplerParameteriv(sampler, pname, static_cast<GLint*>(ptr(params)));
        return true;
    }
    case 224:
    if (sym == "_glGetSamplerParameterfv") {
        const GLuint sampler = a.u();
        const GLenum pname = a.u();
        const uint32_t params = a.u();
        glGetSamplerParameterfv(sampler, pname, static_cast<GLfloat*>(ptr(params)));
        return true;
    }
    case 225:
    if (sym == "_glClearBufferiv") {
        const GLenum buffer = a.u();
        const GLint drawbuffer = a.i();
        const uint32_t value = a.u();
        glClearBufferiv(buffer, drawbuffer, static_cast<const GLint*>(ptr(value)));
        return true;
    }
    case 226:
    if (sym == "_glClearBufferuiv") {
        const GLenum buffer = a.u();
        const GLint drawbuffer = a.i();
        const uint32_t value = a.u();
        glClearBufferuiv(buffer, drawbuffer, static_cast<const GLuint*>(ptr(value)));
        return true;
    }
    case 227:
    if (sym == "_glClearBufferfv") {
        const GLenum buffer = a.u();
        const GLint drawbuffer = a.i();
        const uint32_t value = a.u();
        glClearBufferfv(buffer, drawbuffer, static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 228:
    if (sym == "_glClearBufferfi") {
        const GLenum buffer = a.u();
        const GLint drawbuffer = a.i();
        const GLfloat depth = a.f();
        const GLint stencil = a.i();
        glClearBufferfi(buffer, drawbuffer, depth, stencil);
        return true;
    }
    case 229:
    if (sym == "_glCopyBufferSubData") {
        const GLenum readTarget = a.u();
        const GLenum writeTarget = a.u();
        const GLintptr readOffset = a.i();
        const GLintptr writeOffset = a.i();
        const GLsizeiptr size = a.i();
        glCopyBufferSubData(readTarget, writeTarget, readOffset, writeOffset, size);
        return true;
    }
    case 230:
    if (sym == "_glGetBufferParameteri64v") {
        const GLenum target = a.u();
        const GLenum pname = a.u();
        const uint32_t params = a.u();
        glGetBufferParameteri64v(target, pname, static_cast<GLint64*>(ptr(params)));
        return true;
    }
    case 231:
    if (sym == "_glGetFragDataLocation") {
        const GLuint program = a.u();
        const uint32_t name = a.u();
        ret(static_cast<uint32_t>(
            glGetFragDataLocation(program, static_cast<const GLchar*>(ptr(name)))));
        return true;
    }
    case 232:
    if (sym == "_glGetInternalformativ") {
        const GLenum target = a.u();
        const GLenum internalformat = a.u();
        const GLenum pname = a.u();
        const GLsizei bufSize = a.i();
        const uint32_t params = a.u();
        glGetInternalformativ(target, internalformat, pname, bufSize,
                              static_cast<GLint*>(ptr(params)));
        return true;
    }
    case 233:
    if (sym == "_glGetUniformIndices") {
        const GLuint program = a.u();
        const GLsizei uniformCount = a.i();
        const uint32_t uniformNames = a.u();
        const uint32_t uniformIndices = a.u();
        glGetUniformIndices(program, uniformCount,
                            hostStrings(uniformNames, uniformCount).data(),
                            static_cast<GLuint*>(ptr(uniformIndices)));
        return true;
    }
    case 234:
    if (sym == "_glGetUniformuiv") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const uint32_t params = a.u();
        glGetUniformuiv(program, location, static_cast<GLuint*>(ptr(params)));
        return true;
    }
    case 235:
    if (sym == "_glGetVertexAttribIiv") {
        const GLuint index = a.u();
        const GLenum pname = a.u();
        const uint32_t params = a.u();
        glGetVertexAttribIiv(index, pname, static_cast<GLint*>(ptr(params)));
        return true;
    }
    case 236:
    if (sym == "_glGetVertexAttribIuiv") {
        const GLuint index = a.u();
        const GLenum pname = a.u();
        const uint32_t params = a.u();
        glGetVertexAttribIuiv(index, pname, static_cast<GLuint*>(ptr(params)));
        return true;
    }
    case 237:
    if (sym == "_glVertexAttribI4i") {
        const GLuint index = a.u();
        const GLint x = a.i();
        const GLint y = a.i();
        const GLint z = a.i();
        const GLint w = a.i();
        glVertexAttribI4i(index, x, y, z, w);
        return true;
    }
    case 238:
    if (sym == "_glVertexAttribI4iv") {
        const GLuint index = a.u();
        const uint32_t v = a.u();
        glVertexAttribI4iv(index, static_cast<const GLint*>(ptr(v)));
        return true;
    }
    case 239:
    if (sym == "_glVertexAttribI4ui") {
        const GLuint index = a.u();
        const GLuint x = a.u();
        const GLuint y = a.u();
        const GLuint z = a.u();
        const GLuint w = a.u();
        glVertexAttribI4ui(index, x, y, z, w);
        return true;
    }
    case 240:
    if (sym == "_glVertexAttribI4uiv") {
        const GLuint index = a.u();
        const uint32_t v = a.u();
        glVertexAttribI4uiv(index, static_cast<const GLuint*>(ptr(v)));
        return true;
    }
    case 241:
    if (sym == "_glInvalidateSubFramebuffer") {
        const GLenum target = a.u();
        const GLsizei numAttachments = a.i();
        const uint32_t attachments = a.u();
        const GLint x = a.i();
        const GLint y = a.i();
        const GLsizei width = a.i();
        const GLsizei height = a.i();
        glInvalidateSubFramebuffer(target, numAttachments,
                                   static_cast<const GLenum*>(ptr(attachments)), x, y,
                                   width, height);
        return true;
    }
    case 242:
    if (sym == "_glIsVertexArray") {
        const GLuint array = a.u();
        ret(static_cast<uint32_t>(glIsVertexArray(array)));
        return true;
    }
    case 243:
    if (sym == "_glUniform1ui") {
        const GLint location = a.i();
        const GLuint v0 = a.u();
        glUniform1ui(location, v0);
        return true;
    }
    case 244:
    if (sym == "_glUniform2ui") {
        const GLint location = a.i();
        const GLuint v0 = a.u();
        const GLuint v1 = a.u();
        glUniform2ui(location, v0, v1);
        return true;
    }
    case 245:
    if (sym == "_glUniform3ui") {
        const GLint location = a.i();
        const GLuint v0 = a.u();
        const GLuint v1 = a.u();
        const GLuint v2 = a.u();
        glUniform3ui(location, v0, v1, v2);
        return true;
    }
    case 246:
    if (sym == "_glUniform4ui") {
        const GLint location = a.i();
        const GLuint v0 = a.u();
        const GLuint v1 = a.u();
        const GLuint v2 = a.u();
        const GLuint v3 = a.u();
        glUniform4ui(location, v0, v1, v2, v3);
        return true;
    }
    case 247:
    if (sym == "_glUniform1uiv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glUniform1uiv(location, count, static_cast<const GLuint*>(ptr(value)));
        return true;
    }
    case 248:
    if (sym == "_glUniform2uiv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glUniform2uiv(location, count, static_cast<const GLuint*>(ptr(value)));
        return true;
    }
    case 249:
    if (sym == "_glUniform3uiv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glUniform3uiv(location, count, static_cast<const GLuint*>(ptr(value)));
        return true;
    }
    case 250:
    if (sym == "_glUniform4uiv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glUniform4uiv(location, count, static_cast<const GLuint*>(ptr(value)));
        return true;
    }
    case 251:
    if (sym == "_glUniformMatrix2x3fv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glUniformMatrix2x3fv(location, count, transpose,
                             static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 252:
    if (sym == "_glUniformMatrix2x4fv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glUniformMatrix2x4fv(location, count, transpose,
                             static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 253:
    if (sym == "_glUniformMatrix3x2fv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glUniformMatrix3x2fv(location, count, transpose,
                             static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 254:
    if (sym == "_glUniformMatrix3x4fv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glUniformMatrix3x4fv(location, count, transpose,
                             static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 255:
    if (sym == "_glUniformMatrix4x2fv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glUniformMatrix4x2fv(location, count, transpose,
                             static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 256:
    if (sym == "_glUniformMatrix4x3fv") {
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glUniformMatrix4x3fv(location, count, transpose,
                             static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 257:
    if (sym == "_glProgramParameteriEXT") {
        const GLuint program = a.u();
        const GLenum pname = a.u();
        const GLint value = a.i();
        glProgramParameteriEXT(program, pname, value);
        return true;
    }
    case 258:
    if (sym == "_glGenProgramPipelinesEXT") {
        const GLsizei n = a.i();
        const uint32_t pipelines = a.u();
        glGenProgramPipelinesEXT(n, static_cast<GLuint*>(ptr(pipelines)));
        return true;
    }
    case 259:
    if (sym == "_glDeleteProgramPipelinesEXT") {
        const GLsizei n = a.i();
        const uint32_t pipelines = a.u();
        glDeleteProgramPipelinesEXT(n, static_cast<const GLuint*>(ptr(pipelines)));
        return true;
    }
    case 260:
    if (sym == "_glBindProgramPipelineEXT") {
        const GLuint pipeline = a.u();
        glBindProgramPipelineEXT(pipeline);
        return true;
    }
    case 261:
    if (sym == "_glIsProgramPipelineEXT") {
        const GLuint pipeline = a.u();
        ret(static_cast<uint32_t>(glIsProgramPipelineEXT(pipeline)));
        return true;
    }
    case 262:
    if (sym == "_glUseProgramStagesEXT") {
        const GLuint pipeline = a.u();
        const GLbitfield stages = a.u();
        const GLuint program = a.u();
        glUseProgramStagesEXT(pipeline, stages, program);
        return true;
    }
    case 263:
    if (sym == "_glActiveShaderProgramEXT") {
        const GLuint pipeline = a.u();
        const GLuint program = a.u();
        glActiveShaderProgramEXT(pipeline, program);
        return true;
    }
    case 264:
    if (sym == "_glValidateProgramPipelineEXT") {
        const GLuint pipeline = a.u();
        glValidateProgramPipelineEXT(pipeline);
        return true;
    }
    case 265:
    if (sym == "_glGetProgramPipelineivEXT") {
        const GLuint pipeline = a.u();
        const GLenum pname = a.u();
        const uint32_t params = a.u();
        glGetProgramPipelineivEXT(pipeline, pname, static_cast<GLint*>(ptr(params)));
        return true;
    }
    case 266:
    if (sym == "_glGetProgramPipelineInfoLogEXT") {
        const GLuint pipeline = a.u();
        const GLsizei bufSize = a.i();
        const uint32_t length = a.u();
        const uint32_t infoLog = a.u();
        glGetProgramPipelineInfoLogEXT(pipeline, bufSize,
                                       static_cast<GLsizei*>(ptr(length)),
                                       static_cast<GLchar*>(ptr(infoLog)));
        return true;
    }
    case 267:
    if (sym == "_glCreateShaderProgramvEXT") {
        const GLenum type = a.u();
        const GLsizei count = a.i();
        const uint32_t strings = a.u();
        ret(static_cast<uint32_t>(
            glCreateShaderProgramvEXT(type, count, hostStrings(strings, count).data())));
        return true;
    }
    case 268:
    if (sym == "_glProgramUniform1fEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLfloat x = a.f();
        glProgramUniform1fEXT(program, location, x);
        return true;
    }
    case 269:
    if (sym == "_glProgramUniform2fEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLfloat x = a.f();
        const GLfloat y = a.f();
        glProgramUniform2fEXT(program, location, x, y);
        return true;
    }
    case 270:
    if (sym == "_glProgramUniform3fEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLfloat x = a.f();
        const GLfloat y = a.f();
        const GLfloat z = a.f();
        glProgramUniform3fEXT(program, location, x, y, z);
        return true;
    }
    case 271:
    if (sym == "_glProgramUniform4fEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLfloat x = a.f();
        const GLfloat y = a.f();
        const GLfloat z = a.f();
        const GLfloat w = a.f();
        glProgramUniform4fEXT(program, location, x, y, z, w);
        return true;
    }
    case 272:
    if (sym == "_glProgramUniform1iEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLint x = a.i();
        glProgramUniform1iEXT(program, location, x);
        return true;
    }
    case 273:
    if (sym == "_glProgramUniform2iEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLint x = a.i();
        const GLint y = a.i();
        glProgramUniform2iEXT(program, location, x, y);
        return true;
    }
    case 274:
    if (sym == "_glProgramUniform3iEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLint x = a.i();
        const GLint y = a.i();
        const GLint z = a.i();
        glProgramUniform3iEXT(program, location, x, y, z);
        return true;
    }
    case 275:
    if (sym == "_glProgramUniform4iEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLint x = a.i();
        const GLint y = a.i();
        const GLint z = a.i();
        const GLint w = a.i();
        glProgramUniform4iEXT(program, location, x, y, z, w);
        return true;
    }
    case 276:
    if (sym == "_glProgramUniform1uiEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLuint x = a.u();
        glProgramUniform1uiEXT(program, location, x);
        return true;
    }
    case 277:
    if (sym == "_glProgramUniform2uiEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLuint x = a.u();
        const GLuint y = a.u();
        glProgramUniform2uiEXT(program, location, x, y);
        return true;
    }
    case 278:
    if (sym == "_glProgramUniform3uiEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLuint x = a.u();
        const GLuint y = a.u();
        const GLuint z = a.u();
        glProgramUniform3uiEXT(program, location, x, y, z);
        return true;
    }
    case 279:
    if (sym == "_glProgramUniform4uiEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLuint x = a.u();
        const GLuint y = a.u();
        const GLuint z = a.u();
        const GLuint w = a.u();
        glProgramUniform4uiEXT(program, location, x, y, z, w);
        return true;
    }
    case 280:
    if (sym == "_glProgramUniform1fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform1fvEXT(program, location, count,
                               static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 281:
    if (sym == "_glProgramUniform2fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform2fvEXT(program, location, count,
                               static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 282:
    if (sym == "_glProgramUniform3fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform3fvEXT(program, location, count,
                               static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 283:
    if (sym == "_glProgramUniform4fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform4fvEXT(program, location, count,
                               static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 284:
    if (sym == "_glProgramUniform1ivEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform1ivEXT(program, location, count,
                               static_cast<const GLint*>(ptr(value)));
        return true;
    }
    case 285:
    if (sym == "_glProgramUniform2ivEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform2ivEXT(program, location, count,
                               static_cast<const GLint*>(ptr(value)));
        return true;
    }
    case 286:
    if (sym == "_glProgramUniform3ivEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform3ivEXT(program, location, count,
                               static_cast<const GLint*>(ptr(value)));
        return true;
    }
    case 287:
    if (sym == "_glProgramUniform4ivEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform4ivEXT(program, location, count,
                               static_cast<const GLint*>(ptr(value)));
        return true;
    }
    case 288:
    if (sym == "_glProgramUniform1uivEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform1uivEXT(program, location, count,
                                static_cast<const GLuint*>(ptr(value)));
        return true;
    }
    case 289:
    if (sym == "_glProgramUniform2uivEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform2uivEXT(program, location, count,
                                static_cast<const GLuint*>(ptr(value)));
        return true;
    }
    case 290:
    if (sym == "_glProgramUniform3uivEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform3uivEXT(program, location, count,
                                static_cast<const GLuint*>(ptr(value)));
        return true;
    }
    case 291:
    if (sym == "_glProgramUniform4uivEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const uint32_t value = a.u();
        glProgramUniform4uivEXT(program, location, count,
                                static_cast<const GLuint*>(ptr(value)));
        return true;
    }
    case 292:
    if (sym == "_glProgramUniformMatrix2fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glProgramUniformMatrix2fvEXT(program, location, count, transpose,
                                     static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 293:
    if (sym == "_glProgramUniformMatrix3fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glProgramUniformMatrix3fvEXT(program, location, count, transpose,
                                     static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 294:
    if (sym == "_glProgramUniformMatrix4fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glProgramUniformMatrix4fvEXT(program, location, count, transpose,
                                     static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 295:
    if (sym == "_glProgramUniformMatrix2x3fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glProgramUniformMatrix2x3fvEXT(program, location, count, transpose,
                                       static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 296:
    if (sym == "_glProgramUniformMatrix2x4fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glProgramUniformMatrix2x4fvEXT(program, location, count, transpose,
                                       static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 297:
    if (sym == "_glProgramUniformMatrix3x2fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glProgramUniformMatrix3x2fvEXT(program, location, count, transpose,
                                       static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 298:
    if (sym == "_glProgramUniformMatrix3x4fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glProgramUniformMatrix3x4fvEXT(program, location, count, transpose,
                                       static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 299:
    if (sym == "_glProgramUniformMatrix4x2fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glProgramUniformMatrix4x2fvEXT(program, location, count, transpose,
                                       static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 300:
    if (sym == "_glProgramUniformMatrix4x3fvEXT") {
        const GLuint program = a.u();
        const GLint location = a.i();
        const GLsizei count = a.i();
        const GLboolean transpose = a.u();
        const uint32_t value = a.u();
        glProgramUniformMatrix4x3fvEXT(program, location, count, transpose,
                                       static_cast<const GLfloat*>(ptr(value)));
        return true;
    }
    case 301:
    if (sym == "_glCopyTextureLevelsAPPLE") {
        const GLuint destinationTexture = a.u();
        const GLuint sourceTexture = a.u();
        const GLint sourceBaseLevel = a.i();
        const GLsizei sourceLevelCount = a.i();
        glCopyTextureLevelsAPPLE(destinationTexture, sourceTexture, sourceBaseLevel,
                                 sourceLevelCount);
        return true;
    }

    // GL_EXT_instanced_arrays, whose draws are beside the plain ones.
    case 302:
    if (sym == "_glVertexAttribDivisor") {
        const GLuint index = a.u();
        glVertexAttribDivisor(index, a.u());
        return true;
    }

    // The two occlusion query calls nobody answered; the rest are beside
    // glGenQueries.
    case 303:
    if (sym == "_glIsQuery") { ret(glIsQuery(a.u())); return true; }
    case 304:
    if (sym == "_glGetQueryiv") {
        const GLenum target = a.u();
        const GLenum pname = a.u();
        glGetQueryiv(target, pname, static_cast<GLint*>(ptr(a.u())));
        return true;
    }

    // Fences. A GLsync is a pointer, which the backend's does not fit in the
    // guest, so the guest has one of its own: see syncs_. A name that is not one
    // of them never reaches the backend, and is the GL_INVALID_VALUE it would
    // have been there.
    case 305:
    if (sym == "_glFenceSync") {
        const GLenum condition = a.u();
        const GLsync made = glFenceSync(condition, a.u());
        const uint32_t token = made ? heap.alloc(4) : 0;
        if (token) {
            memory.write<uint32_t>(token, 0);
            syncs_[token] = std::make_shared<GuestSync>(GuestSync{made});
        } else if (made) {
            glDeleteSync(made);
            raise(GL_OUT_OF_MEMORY);
        }
        ret(token);
        return true;
    }
    case 306:
    if (sym == "_glIsSync") {
        const auto it = syncs_.find(a.u());
        ret(it != syncs_.end() && glIsSync(it->second->host) ? GL_TRUE : GL_FALSE);
        return true;
    }
    case 307:
    if (sym == "_glDeleteSync") {
        const uint32_t token = a.u();
        const auto it = syncs_.find(token);
        if (it == syncs_.end()) {
            if (token) raise(GL_INVALID_VALUE);
            return true;
        }
        // The name goes now. What it named stays for a thread that is waiting
        // for it, which GL has finish its wait first.
        if (it->second->waiting) it->second->deleted = true;
        else glDeleteSync(it->second->host);
        syncs_.erase(it);
        heap.free(token);
        return true;
    }
    case 308:
    if (sym == "_glClientWaitSync") {
        const auto it = syncs_.find(a.u());
        const GLbitfield flags = a.u();
        // Two words where they come, as every argument of this ABI is: nothing
        // is skipped to make the pair start on an even register.
        const uint64_t low = a.u();
        const GLuint64 timeout = low | uint64_t(a.u()) << 32;
        if (it == syncs_.end()) {
            raise(GL_INVALID_VALUE);
            ret(GL_WAIT_FAILED);
            return true;
        }
        const std::shared_ptr<GuestSync> sync = it->second;
        // A look first, which is all of it for a fence that is signalled, a bad
        // flag, or a guest that is only looking.
        GLenum said = glClientWaitSync(sync->host, flags, 0);
        if (said == GL_TIMEOUT_EXPIRED && timeout) {
            ++sync->waiting;
            waitOutside([&] { said = glClientWaitSync(sync->host, flags, timeout); });
            if (!--sync->waiting && sync->deleted) glDeleteSync(sync->host);
            // Signalled between the look and the wait is signalled while it
            // waited, as far as the guest's one call goes.
            if (said == GL_ALREADY_SIGNALED) said = GL_CONDITION_SATISFIED;
        }
        ret(said);
        return true;
    }
    case 309:
    if (sym == "_glWaitSync") {
        const auto it = syncs_.find(a.u());
        const GLbitfield flags = a.u();
        const uint64_t low = a.u();  // as above
        const GLuint64 timeout = low | uint64_t(a.u()) << 32;
        if (it == syncs_.end()) raise(GL_INVALID_VALUE);
        else glWaitSync(it->second->host, flags, timeout);
        return true;
    }
    case 310:
    if (sym == "_glGetSynciv") {
        const auto it = syncs_.find(a.u());
        const GLenum pname = a.u();
        const GLsizei size = a.i();
        GLsizei* length = static_cast<GLsizei*>(ptr(a.u()));
        GLint* values = static_cast<GLint*>(ptr(a.u()));
        if (it == syncs_.end()) raise(GL_INVALID_VALUE);
        else glGetSynciv(it->second->host, pname, size, length, values);
        return true;
    }
    case 311:
    if (sym == "_glGetInteger64v") {
        const GLenum pname = a.u();
        glGetInteger64v(pname, static_cast<GLint64*>(ptr(a.u())));
        return true;
    }
