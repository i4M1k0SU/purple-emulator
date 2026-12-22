// Runs the GLSL ES to MSL translator over a shader pair and prints the result.
//
// This exists so the translation can be checked against a real Metal compiler
// without a device, a simulator, or a running guest: `metal -x metal -c -` will
// reject anything that is not valid MSL, which turns "does the shader still
// work" from a question about pixels into a question about exit codes.
#include <cstdio>
#include <cstring>
#include <fstream>
#include <iostream>
#include <map>
#include <sstream>
#include <string>

#include "ios32/glsl_corpus.h"
#include "ios32/glsl_msl.h"

namespace {

std::string slurp(const char* path) {
    std::ifstream f(path);
    if (!f) {
        fprintf(stderr, "glslc: cannot read %s\n", path);
        exit(2);
    }
    std::ostringstream ss;
    ss << f.rdbuf();
    return ss.str();
}

}  // namespace

int main(int argc, char** argv) {
    if (argc < 3) {
        fprintf(stderr, "usage: glslc <vertex.glsl> <fragment.glsl> [name=location ...]\n");
        return 2;
    }
    std::map<std::string, int> bound;
    for (int i = 3; i < argc; ++i) {
        std::string a = argv[i];
        size_t eq = a.find('=');
        if (eq == std::string::npos) {
            fprintf(stderr, "glslc: '%s' is not name=location\n", argv[i]);
            return 2;
        }
        bound[a.substr(0, eq)] = atoi(a.c_str() + eq + 1);
    }

    // IOS32_GLSL_CORPUS=<dir> keeps the pair as a link under a guest would;
    // see ios32/glsl_corpus.h.
    const std::string vertex_src = slurp(argv[1]), fragment_src = slurp(argv[2]);
    ios32::glslCorpusSetOrigin("glslc");
    ios32::glslCorpusRecord(vertex_src, fragment_src, bound);
    ios32::GlslProgram p = ios32::glslTranslate(vertex_src, fragment_src, bound);
    if (!p.ok) {
        fprintf(stderr, "glslc: %s\n", p.error.c_str());
        return 1;
    }

    // Reflection goes to stderr so stdout stays pipeable straight into `metal`.
    fprintf(stderr, "uniform buffer: %u bytes, %d samplers\n", p.uniform_size, p.sampler_count);
    for (const ios32::GlslAttribute& a : p.attributes)
        fprintf(stderr, "  attribute %-20s location %d, %d components%s\n", a.name.c_str(), a.index,
                a.components, a.active ? "" : ", not read");
    for (const ios32::GlslUniform& u : p.uniforms) {
        if (u.is_sampler)
            fprintf(stderr, "  sampler   %-20s slot %d%s%s\n", u.name.c_str(), u.sampler_index,
                    u.in_vertex ? " vs" : "", u.in_fragment ? " fs" : "");
        else
            fprintf(stderr, "  uniform   %-20s +%-4u %u bytes, %d components%s%s%s\n",
                    u.name.c_str(), u.offset, u.size, u.components, u.is_matrix ? " matrix" : "",
                    u.in_vertex ? " vs" : "", u.in_fragment ? " fs" : "");
    }
    fputs(p.msl.c_str(), stdout);
    return 0;
}
