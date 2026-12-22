// Part of core/host/m32run.cpp: --interpreter-format.
//
// The layout of the state the interpreter's two sides share, as the Rust
// library was built with it beside the header this program was compiled with:
// the sizes, and the offset of every field of Ios32Interpreter after the register
// file. One line each, and the status says whether they are the same. A tree
// that builds has them the same -- both sides are compiled against
// ios32/rust/interpreter_layout.def -- and a process whose library says otherwise,
// being another tree's, ends as it starts with one sentence
// (Interpreter::layoutRefusal); so this prints agreement whenever it runs.
//
//   --interpreter-format refusal [ROW=VALUE]   that sentence, for the library this
//                                         program has with one row of what it
//                                         says of itself made VALUE: status 1
//                                         and the sentence, or status 0 where
//                                         the library so described is this
//                                         program's layout
int interpreterFormatMain(int argc, char** argv) {
    Ios32InterpreterFormat f = *ios32_interpreter_format();
    if (argc >= 3 && !strcmp(argv[2], "refusal")) {
        if (argc >= 4) {
            const char* eq = strchr(argv[3], '=');
            const std::string row = eq ? std::string(argv[3], size_t(eq - argv[3])) : std::string(argv[3]);
            const uint32_t value = eq ? uint32_t(strtoul(eq + 1, nullptr, 0)) : 0;
            // A row is a number of the format: the eight ahead of the fields,
            // then the fields in order.
            uint32_t* const numbers[] = {&f.cpu_size, &f.record_size, &f.interpreter_size, &f.check_size,
                                         &f.op_count, &f.cpu_d,     &f.cpu_fpscr,   &f.cpu_ge};
            const std::vector<Interpreter::LayoutRow> rows = Interpreter::layoutRows(f);
            bool found = false;
            for (size_t k = 0; k < rows.size(); ++k) {
                if (row != rows[k].name) continue;
                *(k < 8 ? numbers[k] : &f.field[k - 8]) = value;
                found = true;
            }
            if (!eq || !found) {
                fprintf(stderr, "interpreter-format: refusal ROW=VALUE, a row --interpreter-format prints\n");
                return 2;
            }
        }
        const std::string refusal = Interpreter::layoutRefusal(f);
        if (refusal.empty()) {
            printf("the library is this program's layout\n");
            return 0;
        }
        printf("%s\n", refusal.c_str());
        return 1;
    }
    bool same = true;
    for (const Interpreter::LayoutRow& r : Interpreter::layoutRows(f)) {
        printf("%s\trust %u\tc++ %u\n", r.name, r.library, r.program);
        same = same && r.library == r.program;
    }
    return same ? 0 : 1;
}
