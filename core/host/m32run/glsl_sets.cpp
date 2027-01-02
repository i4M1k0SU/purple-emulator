// Part of core/host/m32run.cpp, at file scope: the shader pairs this side
// writes itself, as sets the GLSL translator can be run over.

// The pair GlesBridge::ffProgram builds for one fixed-function variant word,
// and the attribute locations it binds before it links. The word is read as
// ffProgram reads it, line for line; a check holds the two to each other.
static void ffVariantPair(int variant, std::string* vs, std::string* fs,
                          std::map<std::string, int>* bound) {
    const int units = (variant & 1) ? ((variant & 4) ? 2 : 1) : 0;
    bool per_vertex_color = (variant & 2) != 0;
    bool skinned = (variant & 8) != 0;
    bool alpha_test = (variant & 16) != 0;
    bool clipped = (variant & 32) != 0;
    bool fogged = (variant & 64) != 0;
    bool lit = (variant & 128) != 0;
    const bool color_material = (variant & 256) != 0;
    const bool sprite0 = (variant & 512) != 0;
    const bool size_array = (variant & 1024) != 0;
    const bool flat = (variant & 4096) != 0;
    *vs = ffVertexSource(units, per_vertex_color,
                         skinned ? kFfPaletteSize : 0, clipped, fogged, lit,
                         color_material, size_array, flat);
    *fs = ffFragmentSource(units > 0, per_vertex_color, units, alpha_test,
                           clipped, fogged, lit, sprite0, flat);
    const bool unit1_alone = (variant & 2048) != 0;
    bound->clear();
    (*bound)["a_position"] = 0;
    (*bound)["a_texcoord"] = unit1_alone ? 6 : 1;
    if (!unit1_alone) (*bound)["a_texcoord1"] = 6;
    (*bound)["a_color"] = 2;
    (*bound)["a_index"] = 3;
    (*bound)["a_weight"] = 4;
    (*bound)["a_normal"] = 5;
    (*bound)["a_point_size"] = 7;
}

// --ffshaders <dir>: every variant word's pair written to <dir> as
// IOS32_GLSL_CORPUS writes a guest's (ios32/glsl_corpus.h), its index naming
// each as ff:<word>. Words that differ only in what their program does not
// read are one file. Prints the words and the files they came to.
static int ffShadersArm(const char* dir) {
    mkdir(dir, 0755);
    std::set<std::string> files;
    for (int variant = 0; variant < kFfVariantCount; ++variant) {
        std::string vs, fs;
        std::map<std::string, int> bound;
        ffVariantPair(variant, &vs, &fs, &bound);
        if (!glslCorpusWrite(dir, vs, fs, bound, "ff:" + std::to_string(variant))) {
            fprintf(stderr, "error: cannot write variant %d under %s\n", variant, dir);
            return 1;
        }
        files.insert(glslPairFileName(glslPairText(vs, fs, bound)));
    }
    printf("%d\t%zu\n", kFfVariantCount, files.size());
    return 0;
}
