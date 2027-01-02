// Part of core/host/m32run.cpp, at file scope: --glsl-frozen and --glsl-say.
//
// The GLSL translator is rust/crates/ios32-glsl. While the C++ it was written
// from was kept, --glsl-diff put pairs through both and compared all a caller
// can read: whether the pair translated, the words of the refusal, the MSL
// byte for byte, and every field of the reflection. What both answered is on
// record, and --glsl-frozen holds the translator to it: see glslFrozenArm.
// --glsl-say is the same pairs with each answer printed and counted, held to
// nothing: see glslSayArm.

namespace glsl_diff {

struct Pair {
    std::string vs, fs;
    std::map<std::string, int> bound;
    std::string name;  // what a line about it calls it
};

// A text on one line: a byte that is no printing character, and a backslash,
// as \xNN.
static std::string oneLine(const std::string& s) {
    std::string out;
    char hex[8];
    for (unsigned char c : s) {
        if (c < 0x20 || c >= 0x7f || c == '\\') {
            snprintf(hex, sizeof hex, "\\x%02x", c);
            out += hex;
        } else {
            out += static_cast<char>(c);
        }
    }
    return out;
}

// FNV-1a, 64 bits: enough to say that a text is the text it was.
static uint64_t fnv(const std::string& s) {
    uint64_t h = 1469598103934665603ull;
    for (unsigned char c : s) h = (h ^ c) * 1099511628211ull;
    return h;
}

// --say: everything a caller can read of a program, on one line. A check
// keeps these lines for a directory of pairs (tests/shaders/edge) and holds
// the translator to them, and the Rust crate's own tests write the same line
// from the same pairs.
static std::string said(const GlslProgram& p) {
    char buf[96];
    std::string s;
    if (p.ok) {
        snprintf(buf, sizeof buf, "ok msl=%016llx/%zu", static_cast<unsigned long long>(fnv(p.msl)),
                 p.msl.size());
        s = buf;
    } else {
        s = "refused: " + oneLine(p.error) + " |";
    }
    s += " A[";
    for (size_t i = 0; i < p.attributes.size(); ++i) {
        const GlslAttribute& a = p.attributes[i];
        s += (i ? "," : "") + oneLine(a.name) + ":" + std::to_string(a.index) + ":" +
             std::to_string(a.components) +
             (a.locations == 1 ? "" : "/" + std::to_string(a.locations)) +
             (a.active ? ":read" : ":unread");
    }
    s += "] U[";
    for (size_t i = 0; i < p.uniforms.size(); ++i) {
        const GlslUniform& u = p.uniforms[i];
        s += (i ? "," : "") + oneLine(u.name) + ":" + std::to_string(u.offset) + ":" +
             std::to_string(u.size) + ":" + std::to_string(u.components) + ":" +
             std::to_string(u.array_len) +
             (u.listed == u.array_len ? "" : "/" + std::to_string(u.listed)) + ":";
        if (u.is_array) s += 'a';
        if (u.is_matrix) s += 'm';
        if (u.is_int) s += 'i';
        if (u.is_bool) s += 'b';
        if (u.is_sampler) s += 's';
        if (u.is_cube) s += 'c';
        if (u.is_shadow) s += 'h';
        if (u.in_vertex) s += 'v';
        if (u.in_fragment) s += 'f';
        s += ":" + std::to_string(u.sampler_index) + ":" + std::to_string(u.sampler_elements);
    }
    s += "] size=" + std::to_string(p.uniform_size) + " samplers=" + std::to_string(p.sampler_count) +
         " discard=" + std::to_string(p.uses_discard ? 1 : 0) + " pointcoord=" +
         std::to_string(p.uses_point_coord ? 1 : 0) + (p.uses_flat ? " flat" : "") + " unwritten=[";
    for (size_t i = 0; i < p.unwritten_varyings.size(); ++i)
        s += (i ? "," : "") + oneLine(p.unwritten_varyings[i]);
    return s + "]";
}

// --tamper: one field of a program changed, a different one each time it is
// asked, so that the digest of an answer can be seen to notice each of them.
// Answers the field it changed. `turn` picks where to start; a field the
// program has none of (an attribute's, with no attributes) passes to the next.
static const char* tamper(GlslProgram& p, size_t turn) {
    static const char* kFields[] = {
        "ok", "error", "msl", "attributes", "attribute.name", "attribute.index",
        "attribute.components", "attribute.locations", "attribute.active", "uniforms",
        "uniform.name", "uniform.offset", "uniform.size", "uniform.components",
        "uniform.array_len", "uniform.listed", "uniform.is_array", "uniform.is_matrix",
        "uniform.is_int", "uniform.is_bool", "uniform.is_sampler", "uniform.is_cube",
        "uniform.is_shadow", "uniform.sampler_index",
        "uniform.sampler_elements", "uniform.in_vertex", "uniform.in_fragment", "uniform_size",
        "sampler_count", "uses_discard", "uses_point_coord", "uses_flat",
        "unwritten_varyings"};
    const size_t count = sizeof kFields / sizeof *kFields;
    for (size_t step = 0; step < count; ++step) {
        const char* field = kFields[(turn + step) % count];
        const std::string f = field;
        const bool attribute = f.compare(0, 10, "attribute.") == 0;
        const bool uniform = f.compare(0, 8, "uniform.") == 0;
        if ((attribute && p.attributes.empty()) || (uniform && p.uniforms.empty())) continue;
        // The last of each, so that the fields the comparison reads before it
        // are still alike.
        GlslAttribute* a = p.attributes.empty() ? nullptr : &p.attributes.back();
        GlslUniform* u = p.uniforms.empty() ? nullptr : &p.uniforms.back();
        if (f == "ok") p.ok = !p.ok;
        else if (f == "error") p.error += "!";
        else if (f == "msl") p.msl += "!";
        else if (f == "attributes") p.attributes.emplace_back();
        else if (f == "attribute.name") a->name += "!";
        else if (f == "attribute.index") ++a->index;
        else if (f == "attribute.components") ++a->components;
        else if (f == "attribute.locations") ++a->locations;
        else if (f == "attribute.active") a->active = !a->active;
        else if (f == "uniforms") p.uniforms.emplace_back();
        else if (f == "uniform.name") u->name += "!";
        else if (f == "uniform.offset") ++u->offset;
        else if (f == "uniform.size") ++u->size;
        else if (f == "uniform.components") ++u->components;
        else if (f == "uniform.array_len") ++u->array_len;
        else if (f == "uniform.listed") ++u->listed;
        else if (f == "uniform.is_array") u->is_array = !u->is_array;
        else if (f == "uniform.is_matrix") u->is_matrix = !u->is_matrix;
        else if (f == "uniform.is_int") u->is_int = !u->is_int;
        else if (f == "uniform.is_bool") u->is_bool = !u->is_bool;
        else if (f == "uniform.is_sampler") u->is_sampler = !u->is_sampler;
        else if (f == "uniform.is_cube") u->is_cube = !u->is_cube;
        else if (f == "uniform.is_shadow") u->is_shadow = !u->is_shadow;
        else if (f == "uniform.sampler_index") ++u->sampler_index;
        else if (f == "uniform.sampler_elements") ++u->sampler_elements;
        else if (f == "uniform.in_vertex") u->in_vertex = !u->in_vertex;
        else if (f == "uniform.in_fragment") u->in_fragment = !u->in_fragment;
        else if (f == "uniform_size") ++p.uniform_size;
        else if (f == "sampler_count") ++p.sampler_count;
        else if (f == "uses_discard") p.uses_discard = !p.uses_discard;
        else if (f == "uses_point_coord") p.uses_point_coord = !p.uses_point_coord;
        else if (f == "uses_flat") p.uses_flat = !p.uses_flat;
        else p.unwritten_varyings.push_back("!");
        return field;
    }
    return "ok";
}

static bool readFile(const std::string& path, std::string* out) {
    FILE* fp = fopen(path.c_str(), "rb");
    if (!fp) return false;
    out->clear();
    char buf[65536];
    size_t n;
    while ((n = fread(buf, 1, sizeof buf, fp)) > 0) out->append(buf, n);
    fclose(fp);
    return true;
}

static bool endsWith(const std::string& s, const char* tail) {
    const size_t n = strlen(tail);
    return s.size() >= n && s.compare(s.size() - n, n, tail) == 0;
}

// The pairs of a directory: every *.glslpair file (ios32/glsl_corpus.h), and
// every *_vs.glsl with every *_fs.glsl, as the shader checks pair
// tests/shaders. In the order of the names, so that a run is the same run
// each time.
static bool pairsOfDirectory(const std::string& dir, std::vector<Pair>* out) {
    DIR* d = opendir(dir.c_str());
    if (!d) return false;
    std::vector<std::string> names;
    while (dirent* e = readdir(d)) names.push_back(e->d_name);
    closedir(d);
    std::sort(names.begin(), names.end());
    std::vector<std::pair<std::string, std::string>> vs, fs;  // name, text
    for (const std::string& name : names) {
        std::string text;
        if (endsWith(name, ".glslpair")) {
            Pair p;
            if (!readFile(dir + "/" + name, &text) || !glslPairParse(text, &p.vs, &p.fs, &p.bound)) {
                fprintf(stderr, "error: %s/%s is not a pair file\n", dir.c_str(), name.c_str());
                return false;
            }
            p.name = name.substr(0, name.size() - strlen(".glslpair"));
            out->push_back(std::move(p));
        } else if (endsWith(name, "_vs.glsl") && readFile(dir + "/" + name, &text)) {
            vs.emplace_back(name.substr(0, name.size() - strlen(".glsl")), std::move(text));
        } else if (endsWith(name, "_fs.glsl") && readFile(dir + "/" + name, &text)) {
            fs.emplace_back(name.substr(0, name.size() - strlen(".glsl")), std::move(text));
        }
    }
    for (const auto& v : vs)
        for (const auto& f : fs) out->push_back({v.second, f.second, {}, v.first + "+" + f.first});
    return true;
}

// A generator of numbers that is the same on every machine and every run.
struct Random {
    uint64_t state;
    explicit Random(uint64_t seed) : state(seed * 0x9E3779B97F4A7C15ull + 0x632BE59BD9B4E019ull) {
        if (!state) state = 1;
    }
    uint64_t next() {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        return state;
    }
    size_t below(size_t n) { return n ? static_cast<size_t>((next() >> 11) % n) : 0; }
};

// A source cut where a mutation may cut it: a run of letters, digits and
// underscores, a run of white space, or one byte of anything else.
static std::vector<std::string> pieces(const std::string& s) {
    auto kind = [](unsigned char c) {
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_')
            return 1;
        if (c == ' ' || c == '\t' || c == '\n' || c == '\r') return 2;
        return 0;
    };
    std::vector<std::string> out;
    for (size_t i = 0; i < s.size();) {
        const int k = kind(static_cast<unsigned char>(s[i]));
        size_t j = i + 1;
        while (k && j < s.size() && kind(static_cast<unsigned char>(s[j])) == k) ++j;
        out.push_back(s.substr(i, j - i));
        i = j;
    }
    return out;
}

static std::string joined(const std::vector<std::string>& v) {
    std::string s;
    for (const std::string& x : v) s += x;
    return s;
}

// One mutation of a source: what a shader a tool wrote badly, an editor saved
// oddly or a download cut short looks like, and what no shader looks like.
// Nothing in it is random beyond `r`.
static std::string mutated(const std::string& src, Random& r) {
    static const char* kLines[] = {
        "#if 0\n", "#if 1\n", "#ifdef GL_ES\n", "#ifndef GL_ES\n", "#if defined(GL_ES) && N > 1\n",
        "#if (3 << 2) % 5 == 2 || !defined X\n", "#if N\n", "#if 0x1F >= N ? 1 : 0\n", "#if 08\n",
        "#else\n", "#endif\n", "#elif 1\n", "#define N 2\n", "#define F(a, b) (a + b)\n",
        "#undef N\n", "#endif]\n", "#pragma debug(on)\n", "#\n", "#if 1 /\n", "#define main\n",
        "#define vec4 F(vec3\n", "#define G(x) x x\n", "#if 1/0\n", "#define float G(\n"};
    static const char kBytes[] = {'\x80', '\xff', '\xc3', '\xa9', '\xe3', '\x00', '\x0b', '\x0c',
                                  '\\',   '@',    '$',    '`',    '"',    '\'',   '#'};
    std::vector<std::string> p = pieces(src);
    // The piece that begins the line after the nth line feed, or the end.
    auto lineStart = [&](size_t nth) {
        size_t seen = 0;
        for (size_t i = 0; i < p.size(); ++i)
            for (char c : p[i])
                if (c == '\n' && seen++ == nth) return i + 1;
        return p.size();
    };
    auto insertAt = [&](size_t at, const std::string& what) {
        p.insert(p.begin() + static_cast<std::ptrdiff_t>(std::min(at, p.size())), what);
    };
    size_t lines = 1;
    for (char c : src) lines += c == '\n';
    switch (r.below(10)) {
        case 0:  // a token gone
            if (!p.empty()) p.erase(p.begin() + static_cast<std::ptrdiff_t>(r.below(p.size())));
            return joined(p);
        case 1: {  // a token twice
            if (p.empty()) return src;
            const size_t at = r.below(p.size());
            insertAt(at, std::string(p[at]));
            return joined(p);
        }
        case 2: {  // two tokens the other way round
            if (p.size() < 2) return src;
            const size_t at = r.below(p.size() - 1);
            std::swap(p[at], p[at + 1]);
            return joined(p);
        }
        case 3: {  // a directive on a line of its own
            const size_t line = r.below(lines + 1);
            insertAt(line == 0 ? 0 : lineStart(line - 1), kLines[r.below(sizeof kLines / sizeof *kLines)]);
            return joined(p);
        }
        case 4: {  // a group opened and closed around some lines
            const size_t a = r.below(lines), b = a + r.below(lines - a + 1);
            insertAt(lineStart(b), r.below(4) ? "#endif\n" : "#else\n#endif\n");
            insertAt(a == 0 ? 0 : lineStart(a - 1), kLines[r.below(9)]);
            return joined(p);
        }
        case 5:  // cut short
            return src.substr(0, r.below(src.size() + 1));
        case 6: {  // carriage returns for line feeds, alone or with them
            const bool both = r.below(2) != 0;
            std::string s;
            for (char c : src) {
                if (c != '\n') {
                    s += c;
                    continue;
                }
                s += '\r';
                if (both) s += '\n';
            }
            return s;
        }
        case 7: {  // a byte that is no part of the language, put in or over another
            std::string s = src;
            const char c = kBytes[r.below(sizeof kBytes)];
            const size_t at = r.below(s.size() + 1);
            if (at < s.size() && r.below(2)) s[at] = c;
            else s.insert(s.begin() + static_cast<std::ptrdiff_t>(at), c);
            return s;
        }
        case 8: {  // a token from somewhere else in the source
            if (p.empty()) return src;
            const std::string piece = p[r.below(p.size())];
            insertAt(r.below(p.size() + 1), piece);
            return joined(p);
        }
        default: {  // a line gone
            const size_t line = r.below(lines);
            const size_t a = line == 0 ? 0 : lineStart(line - 1);
            const size_t b = lineStart(line);
            if (a < b) p.erase(p.begin() + static_cast<std::ptrdiff_t>(a), p.begin() + static_cast<std::ptrdiff_t>(b));
            return joined(p);
        }
    }
}

struct Tally {
    size_t pairs = 0, translated = 0;
};

// What --glsl-say counts: the refusals met, each kind once -- the words with
// the names and the numbers taken out -- and how often they were said.
struct Run {
    bool kinds = false;
    bool say = false;
    std::map<std::string, size_t> refusals;

    static std::string kindOf(const std::string& error) {
        std::string kind;
        bool quoted = false;
        for (char c : error) {
            if (c == '\'') {
                quoted = !quoted;
                kind += c;
            } else if (quoted) {
                continue;
            } else if (c >= '0' && c <= '9') {
                if (kind.empty() || kind.back() != 'N') kind += 'N';
            } else {
                kind += c;
            }
        }
        return kind;
    }

    void one(const Pair& p, Tally* tally, bool base = false) {
        const GlslProgram a = glslTranslate(p.vs, p.fs, p.bound);
        ++tally->pairs;
        if (a.ok) ++tally->translated;
        else ++refusals[kindOf(a.error)];
        if (say && base) printf("%s\t%s\n", p.name.c_str(), said(a).c_str());
    }
};

// The pairs of a set: `ff`, `glk`, or a directory. `words` is how many words
// a generated set went through to make them, and `fuzz_every` which of them
// are mutated: of a generated set, where neighbours are much alike, one pair
// in sixty-four.
static bool pairsOfSet(const std::string& set, std::vector<Pair>* out, size_t* words, size_t* fuzz_every) {
    std::vector<Pair>& pairs = *out;
    *fuzz_every = 1;
    if (set == "ff") {
        std::set<std::string> seen;
        for (int variant = 0; variant < kFfVariantCount; ++variant) {
            Pair p;
            ffVariantPair(variant, &p.vs, &p.fs, &p.bound);
            p.name = "ff:" + std::to_string(variant);
            ++*words;
            if (seen.insert(glslPairText(p.vs, p.fs, p.bound)).second) pairs.push_back(std::move(p));
        }
        *fuzz_every = 64;
        return true;
    }
    if (set == "glk") {
        for (uint32_t f = 0; f < (1u << kGlkFeatureBits); ++f) {
            if (glkEffectCanonical(f) != f) continue;
            Pair p;
            glkEffectShaderSource(f, &p.vs, &p.fs);
            p.name = "glk:" + std::to_string(f);
            p.bound = {{"a_position", kGlkAttribPosition},
                       {"a_normal", kGlkAttribNormal},
                       {"a_color", kGlkAttribColor},
                       {"a_texCoord0", kGlkAttribTexCoord0},
                       {"a_texCoord1", kGlkAttribTexCoord1}};
            ++*words;
            pairs.push_back(std::move(p));
        }
        *fuzz_every = 64;
        return true;
    }
    return pairsOfDirectory(set, out);
}

// The m-th mutant of a pair. Seeded by the pair's own bytes and the mutant's
// number, so a mutant is the same mutant wherever and whenever it is made.
static Pair mutantOf(const Pair& pair, int m) {
    uint64_t seed = 1469598103934665603ull;
    for (const std::string* s : {&pair.vs, &pair.fs})
        for (unsigned char c : *s) seed = (seed ^ c) * 1099511628211ull;
    Random r(seed + static_cast<uint64_t>(m) * 0x100000001B3ull);
    Pair mutant = pair;
    // One to three mutations, of either stage.
    for (size_t k = 1 + r.below(3); k > 0; --k) {
        std::string& stage = r.below(2) ? mutant.vs : mutant.fs;
        stage = mutated(stage, r);
    }
    return mutant;
}

}  // namespace glsl_diff

// --glsl-frozen [--fuzz N] [--tamper] <set> record | <record> | list <line>
//
// The translator over one set of pairs, and all a caller can read of each
// answer -- the line --glsl-say prints of it, with the error's words and the
// MSL whichever way it went -- into a digest, 64 pairs a line, beside a
// digest of the pairs themselves: `glsl/SET:NNN` (core/host/frozen.h,
// tests/frozen/glsl.txt). With --fuzz N the lines are of the mutants and not
// of the pairs, `glsl-fuzz/N/SET:NNN`, a line being the N mutants of each
// pair of those 64 that is mutated. --tamper changes one field of
// each answer, a different one each pair, and says of each field how often
// the line of the answer changed with it: that is how the digest is shown to
// leave no field out, and with a record's path the hold then fails on every
// line.
static int glslFrozenArm(int argc, char** argv) {
    using namespace glsl_diff;
    int fuzz = 0;
    bool tamper_on = false;
    int i = 2;
    for (; i < argc; ++i) {
        if (!strcmp(argv[i], "--fuzz") && i + 1 < argc) fuzz = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--tamper")) tamper_on = true;
        else break;
    }
    const frozen::Ask ask = i + 1 < argc ? frozen::ask(argc - i - 1, argv + i + 1) : frozen::Ask();
    if (!ask.given) {
        fprintf(stderr, "usage: m32run --glsl-frozen [--fuzz N] [--tamper] ff | glk | <dir> "
                        "record | <record> | list <line>\n");
        return 2;
    }
    const std::string set = argv[i];
    std::vector<Pair> pairs;
    size_t words = 0, fuzz_every = 1;
    if (!pairsOfSet(set, &pairs, &words, &fuzz_every)) {
        fprintf(stderr, "error: cannot read the directory %s\n", set.c_str());
        return 2;
    }
    const std::string prefix = (fuzz ? "glsl-fuzz/" + std::to_string(fuzz) + "/" : std::string("glsl/")) + set + ":";
    frozen::Chunk chunk;
    chunk.list = ask.list;
    size_t answered = 0, translated = 0, turn = 0;
    std::map<std::string, size_t> by_field;
    auto one = [&](const Pair& p, const std::string& label) {
        GlslProgram program = glslTranslate(p.vs, p.fs, p.bound);
        ++answered;
        if (program.ok) ++translated;
        // --glsl-say's line, and the two things it prints one or the other
        // of both: the words of a refusal a program that translated carries
        // all the same, and the MSL of one that was refused. The comparison
        // of two translators read them too.
        auto all = [](const GlslProgram& g) {
            return said(g) + " | " + oneLine(g.error) + " | " + std::to_string(fnv(g.msl)) + "/" +
                   std::to_string(g.msl.size());
        };
        std::string line = all(program);
        if (tamper_on) {
            const char* changed = tamper(program, turn++);
            const std::string spoiled = all(program);
            ++by_field[(spoiled != line ? "" : "missed ") + std::string(changed)];
            line = spoiled;
        }
        const std::string text = glslPairText(p.vs, p.fs, p.bound);
        ++chunk.count;
        chunk.input = frozen::fnvText(chunk.input, text);
        chunk.answer = frozen::fnvText(chunk.answer, line);
        if (chunk.listed()) printf("%s %s\t%s\n", chunk.name.c_str(), label.c_str(), line.c_str());
    };
    for (size_t at = 0; at < pairs.size(); ++at) {
        if (at % 64 == 0) {
            char nth[16];
            snprintf(nth, sizeof nth, "%03zu", at / 64);
            chunk.begin(prefix + nth, true);
        }
        if (!fuzz) {
            one(pairs[at], pairs[at].name);
            continue;
        }
        if (at % fuzz_every) continue;
        for (int m = 0; m < fuzz; ++m) one(mutantOf(pairs[at], m), pairs[at].name + "~" + std::to_string(m));
    }
    chunk.end();
    if (ask.list) {
        if (chunk.found()) return 0;
        fprintf(stderr, "glsl-frozen: no line %s\n", ask.list);
        return 2;
    }
    if (ask.path) {
        printf("glsl-frozen %s: %zu %s of %zu pairs, %zu translate\n", set.c_str(), answered,
               fuzz ? "mutants" : "answers", pairs.size(), translated);
        if (tamper_on)
            for (const auto& [field, n] : by_field) printf("tampered %s: %zu found\n", field.c_str(), n);
    }
    return frozen::finish(ask, prefix, chunk.lines);
}

// --glsl-say [--fuzz N] [--kinds] [--lines] <set>...
//
// A set is `ff` (the fixed-function variants), `glk` (GLKit's effect: every
// word that is a program of its own), or a directory: its *.glslpair files
// and its *_vs.glsl by its *_fs.glsl. Each pair is translated and counted;
// --fuzz N adds N mutants of each pair of a directory and of every
// sixty-fourth pair of a generated set. --kinds lists the refusals met, the
// names and numbers taken out of them, so that what a run of mutants reached
// can be read. --lines prints a line for each pair of the sets, its name and
// all that was answered for it: the lines tests/shaders/edge/expected.tsv
// keeps. Nothing is held to anything here; --glsl-frozen is what holds.
static int glslSayArm(int argc, char** argv) {
    using namespace glsl_diff;
    Run run;
    int fuzz = 0;
    std::vector<std::string> sets;
    for (int i = 2; i < argc; ++i) {
        if (!strcmp(argv[i], "--fuzz") && i + 1 < argc) fuzz = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--kinds")) run.kinds = true;
        else if (!strcmp(argv[i], "--lines")) run.say = true;
        else sets.push_back(argv[i]);
    }
    if (sets.empty()) {
        fprintf(stderr, "usage: m32run --glsl-say [--fuzz N] [--kinds] [--lines] ff | glk | <dir> ...\n");
        return 2;
    }
    Tally fuzzed;
    for (const std::string& set : sets) {
        std::vector<Pair> pairs;
        size_t words = 0;
        size_t fuzz_every = 1;
        if (!pairsOfSet(set, &pairs, &words, &fuzz_every)) {
            fprintf(stderr, "error: cannot read the directory %s\n", set.c_str());
            return 2;
        }
        Tally tally;
        for (size_t i = 0; i < pairs.size(); ++i) {
            run.one(pairs[i], &tally, true);
            if (i % fuzz_every) continue;
            for (int m = 0; m < fuzz; ++m) run.one(mutantOf(pairs[i], m), &fuzzed);
        }
        if (words)
            printf("%s: %zu words, %zu pairs, %zu translate\n", set.c_str(), words, tally.pairs,
                   tally.translated);
        else
            printf("%s: %zu pairs, %zu translate\n", set.c_str(), tally.pairs, tally.translated);
    }
    if (fuzz) printf("fuzz: %zu mutants, %zu translate\n", fuzzed.pairs, fuzzed.translated);
    printf("refusals: %zu kinds\n", run.refusals.size());
    if (run.kinds)
        for (const auto& [kind, n] : run.refusals) printf("  %6zu  %s\n", n, kind.c_str());
    return 0;
}
