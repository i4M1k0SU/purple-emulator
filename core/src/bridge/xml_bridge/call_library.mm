// Part of core/src/bridge/xml_bridge.mm: the library itself -- what a new thread starts with, its memory functions, mutexes and modules, encodings a program adds, and the names it had before 2.6.

namespace ios32 {

namespace {

const std::vector<Entry>& table();

// Answers the call as another function of the table does: with the same
// arguments, or with the ones given.
void as(Call& c, const char* symbol) {
    const int i = XmlBridge::indexOf(symbol);
    if (i < 0) return;
    c.at = 0;
    if (c.op) c.op->entry = static_cast<uint16_t>(i);
    table()[static_cast<size_t>(i)].answer(c);
}
uint32_t as(Call& c, const char* symbol, std::vector<uint32_t> args) {
    const std::vector<uint32_t> was = std::exchange(c.instead, std::move(args));
    c.instead.resize(std::max<size_t>(c.instead.size(), 1));
    as(c, symbol);
    c.instead = was;
    return c.cpu.r[0];
}

// ---- the names of before 2.6

// Each says once that it is old, and is another function by now or nothing any
// more. SAX's say it once between them all, and two of them never.
void sayOld(Call& c, const char* who, const char* format, const char* name) {
    if (!c.b.said_old.insert(who).second) return;
    const std::array<uint32_t, 4> args = {c.cpu.r[0], c.cpu.r[1], c.cpu.r[2], c.cpu.r[3]};
    xmlGenericError(xmlGenericErrorContext, format, name);
    std::copy(args.begin(), args.end(), c.cpu.r);
}
void oldSax(Call& c, const char* name, const char* now) {
    sayOld(c, "SAX", "Use of deprecated SAXv1 function %s\n", name);
    if (now) as(c, now);
    else c.ret(0);
}
// Some of DocBook's say another's name.
void oldBook(Call& c, const char* name) {
    sayOld(c, c.symbol, "%s() deprecated function reached\n", name);
}
void oldBook(Call& c, const char* name, const char* now) {
    oldBook(c, name);
    as(c, now);
}

// ---- what a new thread's variables start as

// The setter of one answers what was there.
template <uint16_t var>
void firstOfThread(Call& c) {
    const uint32_t cells = c.b.newThreadCells();
    if (!cells) return c.ret(0);
    const uint32_t was = c.m().read<uint32_t>(cells + var);
    c.m().write<uint32_t>(cells + var, c.word());
    c.ret(was);
}
// (context, function), of the two kinds of errors.
template <uint16_t function, uint16_t context>
void errorsOfThread(Call& c) {
    const uint32_t cells = c.b.newThreadCells();
    if (!cells) return;
    c.m().write<uint32_t>(cells + context, c.word());
    const uint32_t fn = c.word();
    c.m().write<uint32_t>(cells + function, !fn && function == kGenericError ? c.b.default_error : fn);
}
// What is told of each node made, or freed: this thread's, or a new one's.
// libxml2 looks at neither until one of these functions was called.
template <uint16_t var, bool first>
void tellsOfNodes(Call& c) {
    c.b.registers = true;
    const uint32_t cells = first ? c.b.newThreadCells() : c.op->t.cells;
    if (!cells) return c.ret(0);
    const uint32_t was = c.m().read<uint32_t>(cells + var);
    c.m().write<uint32_t>(cells + var, c.word());
    c.ret(was);
}

// ---- memory

// libxml2's own allocator, the one that counts: the C library's, with a
// record of each block.
uint32_t countedBlock(Call& c, uint32_t at, uint32_t size) {
    if (!at) return 0;
    c.b.counted_blocks[at] = size;
    c.b.counted_bytes += size;
    c.b.counted_most = std::max(c.b.counted_most, c.b.counted_bytes);
    return at;
}
bool forgetCounted(Call& c, uint32_t at) {
    auto it = c.b.counted_blocks.find(at);
    if (it == c.b.counted_blocks.end()) return false;
    c.b.counted_bytes -= it->second;
    c.b.counted_blocks.erase(it);
    return true;
}
void countedMalloc(Call& c) {
    const uint32_t size = c.word();
    c.ret(countedBlock(c, c.b.heap.alloc(size), size));
}
void countedRealloc(Call& c) {
    const uint32_t at = c.word(), size = c.word();
    if (!at) return c.ret(countedBlock(c, c.b.heap.alloc(size), size));
    if (!forgetCounted(c, at)) return c.ret(0);
    c.ret(countedBlock(c, c.b.heap.realloc(at, size), size));
}
void countedStrdup(Call& c) {
    const xmlChar* text = c.text();
    c.ret(text ? countedBlock(c, c.b.guestText(text), static_cast<uint32_t>(xmlStrlen(text)) + 1) : 0);
}
void countedFree(Call& c) {
    const uint32_t at = c.word();
    if (forgetCounted(c, at)) c.b.heap.free(at);
}

constexpr const char* kNoMemoryList = "Memory list not compiled (MEM_LIST not defined !)\n";

// What the library allocates with, into the program's places and from its words.
void readAllocators(Call& c, std::initializer_list<uint16_t> which) {
    const uint32_t cells = c.b.threadFor(0).cells;
    for (uint16_t w : which)
        if (const uint32_t at = c.word(); c.holds(at, 4)) c.m().write<uint32_t>(at, c.m().read<uint32_t>(cells + w));
    c.ret(0);
}
void setAllocators(Call& c, std::initializer_list<uint16_t> which) {
    std::vector<uint32_t> functions;
    for (size_t i = 0; i < which.size(); ++i) functions.push_back(c.word());
    // All of them, or none.
    if (std::count(functions.begin(), functions.end(), 0u)) return c.ret(-1);
    const uint32_t cells = c.b.threadFor(0).cells;
    auto fn = functions.begin();
    for (uint16_t w : which) c.m().write<uint32_t>(cells + w, *fn++);
    c.ret(0);
}

// ---- mutexes
//
// A block of the guest's that is a pthread mutex of its own, so that locking
// one is pthread_mutex_lock itself: see kCxxSync in objc_bridge/dispatch_entry.mm,
// which is where a wait can be made.

constexpr uint32_t kMutexBytes = 44, kMutexFirst = 0x32AAABA7u, kMutexNests = 0x32AAABA2u;
uint32_t newMutex(Call& c, uint32_t signature) {
    const uint32_t at = c.b.heap.alloc(kMutexBytes);
    if (!at) return 0;
    memset(c.m().host(at), 0, kMutexBytes);
    c.m().write<uint32_t>(at, signature);
    return at;
}

// ---- encodings a program adds
//
// libxml2 looks for one by its name in a table that is the process's, and
// hands its functions nothing that says which it is. So a few places are taken
// in that table, each with two functions of its own, and a session has one for
// as long as it lasts: between sessions the name is one no document asks for.

constexpr size_t kAddedEncodings = 16;
struct AddedEncoding {
    xmlCharEncodingHandlerPtr host = nullptr;
    XmlState* b = nullptr;
    uint32_t input = 0, output = 0;
};
AddedEncoding g_added[kAddedEncodings];
std::mutex g_added_mutex;

int convertByGuest(XmlState& b, uint32_t fn, unsigned char* out, int* room, const unsigned char* in, int* size) {
    Home home;
    if (!fn || b.ended || !room || !size) return -1;
    const uint32_t counts = b.heap.alloc(8), to = b.heap.alloc(static_cast<uint32_t>(std::max(*room, 0)) + 1);
    const uint32_t from = in ? b.guestText(in, static_cast<size_t>(std::max(*size, 0))) : 0;
    int rc = -1;
    if (counts && to && (from || !in)) {
        GuestMemory& m = b.memory();
        const int32_t was = *room;
        m.write<int32_t>(counts, *room);
        m.write<int32_t>(counts + 4, *size);
        uint32_t got = static_cast<uint32_t>(-1);
        if (b.enter(fn, {to, counts, from, counts + 4}, &got)) {
            rc = static_cast<int>(got);
            *room = std::clamp(m.read<int32_t>(counts), 0, was);
            *size = std::clamp(m.read<int32_t>(counts + 4), 0, *size);
            memcpy(out, m.host(to), static_cast<size_t>(*room));
        }
    }
    if (!b.ended)
        for (uint32_t at : {counts, to, from})
            if (at) b.heap.free(at);
    return rc;
}

// The function is given nothing that says whose it is, so the context a call
// writes by is remembered while it does.
int escapeByGuest(unsigned char* out, int* room, const unsigned char* in, int* size) {
    return t_op && t_escape ? convertByGuest(t_op->b, t_escape, out, room, in, size) : -1;
}
template <size_t i>
int addedInput(unsigned char* out, int* room, const unsigned char* in, int* size) {
    return t_op && g_added[i].b == &t_op->b ? convertByGuest(t_op->b, g_added[i].input, out, room, in, size) : -1;
}
template <size_t i>
int addedOutput(unsigned char* out, int* room, const unsigned char* in, int* size) {
    return t_op && g_added[i].b == &t_op->b ? convertByGuest(t_op->b, g_added[i].output, out, room, in, size) : -1;
}
template <size_t... i>
constexpr std::array<std::pair<xmlCharEncodingInputFunc, xmlCharEncodingOutputFunc>, sizeof...(i)>
addedFunctions(std::index_sequence<i...>) {
    return {{{addedInput<i>, addedOutput<i>}...}};
}
constexpr const char* kNoEncoding = "IOS32-NOT-IN-USE";

// Another thread of the process's may be reading the name, so none is freed:
// there are as many as programs have thought of.
void nameAdded(AddedEncoding& a, const char* name) {
    static std::map<std::string, char*> names;
    char*& text = names[name];
    if (!text) text = reinterpret_cast<char*>(xmlStrdup(BAD_CAST name));
    a.host->name = text;
}
// Whether there was a place for it. `name` is in capitals.
bool addEncoding(XmlState& b, const char* name, uint32_t input, uint32_t output) {
    static constexpr auto kFunctions = addedFunctions(std::make_index_sequence<kAddedEncodings>());
    std::lock_guard<std::mutex> held(g_added_mutex);
    AddedEncoding* a = nullptr;
    for (AddedEncoding& e : g_added)
        if (e.b == &b && !strcmp(e.host->name, name)) a = &e;
    for (AddedEncoding& e : g_added)
        if (!a && !e.b) a = &e;
    if (!a) return false;
    const size_t i = static_cast<size_t>(a - g_added);
    if (!a->host) a->host = xmlNewCharEncodingHandler(kNoEncoding, kFunctions[i].first, kFunctions[i].second);
    if (!a->host) return false;
    nameAdded(*a, name);
    // One that converts in one direction only has null for the other.
    a->host->input = input ? kFunctions[i].first : nullptr;
    a->host->output = output ? kFunctions[i].second : nullptr;
    a->b = &b;
    a->input = input;
    a->output = output;
    return true;
}
void XmlState::endEncodings() {
    std::lock_guard<std::mutex> held(g_added_mutex);
    for (AddedEncoding& e : g_added)
        if (e.b == this) {
            nameAdded(e, kNoEncoding);
            e = {e.host, nullptr, 0, 0};
        }
    for (const std::string& alias : aliases) xmlDelEncodingAlias(alias.c_str());
    aliases.clear();
}

// As libxml2 keeps the names of encodings and their aliases.
std::string capitals(std::string name) {
    for (char& ch : name) ch = static_cast<char>(toupper(static_cast<unsigned char>(ch)));
    return name;
}

// The guest's struct for one it added, which it goes on to use as libxml2's.
uint32_t showAdded(Call& c, const char* asked, uint32_t input, uint32_t output) {
    const std::string name = capitals(asked);
    if (!addEncoding(c.b, name.c_str(), input, output)) return 0;
    const uint32_t at = encoderFor(c.b, name.c_str());
    if (at) {
        c.m().write<uint32_t>(at + 4, input);
        c.m().write<uint32_t>(at + 8, output);
    }
    return at;
}

// Between two of the guest's buffers: what is taken off the front of the one
// is added to the other.
template <int (*convert)(xmlCharEncodingHandler*, xmlBufferPtr, xmlBufferPtr)>
void convertBuffer(Call& c) {
    xmlCharEncodingHandlerPtr encoder = encoderOf(c.b, c.word());
    const uint32_t out = c.word(), in = c.word();
    if (!encoder || !c.holds(out, kBufferSize)) return c.ret(-1);
    GuestMemory& m = c.m();
    xmlBufferPtr to = xmlBufferCreate(), from = nullptr;
    uint32_t had = 0;
    if (c.holds(in, kBufferSize)) {
        had = m.read<uint32_t>(in + kUse);
        const char* bytes = c.bytes(m.read<uint32_t>(in + kContent), had);
        from = xmlBufferCreate();
        if (from && bytes) xmlBufferAdd(from, BAD_CAST bytes, static_cast<int>(had));
    }
    const int rc = convert(encoder, to, from);
    if (!c.b.ended) {
        if (to) c.b.bufferAdd(out, xmlBufferContent(to), static_cast<size_t>(xmlBufferLength(to)));
        if (from) bufferShrink(c, in, had - static_cast<uint32_t>(xmlBufferLength(from)));
    }
    if (to) xmlBufferFree(to);
    if (from) xmlBufferFree(from);
    c.ret(rc);
}

// ---- modules, which are the dynamic linker's

constexpr uint32_t kOpenGlobalNow = 0xA;  // RTLD_GLOBAL | RTLD_NOW
uint32_t cLibrary(Call& c, const char* symbol, std::initializer_list<uint32_t> args) {
    const std::array<uint32_t, 4> was = {c.cpu.r[0], c.cpu.r[1], c.cpu.r[2], c.cpu.r[3]};
    std::copy(args.begin(), args.end(), c.cpu.r);
    const bool ok = c.b.library && c.b.library(symbol, c.interpreter, c.objc);
    const uint32_t got = c.cpu.r[0];
    std::copy(was.begin(), was.end(), c.cpu.r);
    return ok ? got : 0;
}

const Entry kLibraryEntries[] = {
    // ---- the variables of the threads there are not yet
    {"_xmlThrDefBufferAllocScheme", firstOfThread<kBufferScheme>},
    {"_xmlThrDefDefaultBufferSize", firstOfThread<kBufferDefaultSize>},
    {"_xmlThrDefDoValidityCheckingDefaultValue", firstOfThread<kValidate>},
    {"_xmlThrDefGetWarningsDefaultValue", firstOfThread<kGetWarnings>},
    {"_xmlThrDefIndentTreeOutput", firstOfThread<kIndentTreeOutput>},
    {"_xmlThrDefKeepBlanksDefaultValue", firstOfThread<kKeepBlanks>},
    {"_xmlThrDefLineNumbersDefaultValue", firstOfThread<kLineNumbers>},
    {"_xmlThrDefLoadExtDtdDefaultValue", firstOfThread<kLoadExtDtd>},
    {"_xmlThrDefParserDebugEntities", firstOfThread<kDebugEntities>},
    {"_xmlThrDefPedanticParserDefaultValue", firstOfThread<kPedantic>},
    {"_xmlThrDefSaveNoEmptyTags", firstOfThread<kSaveNoEmptyTags>},
    {"_xmlThrDefSubstituteEntitiesDefaultValue", firstOfThread<kSubstituteEntities>},
    {"_xmlThrDefTreeIndentString", firstOfThread<kIndentString>},
    {"_xmlThrDefSetGenericErrorFunc", errorsOfThread<kGenericError, kGenericErrorContext>},
    {"_xmlThrDefSetStructuredErrorFunc", errorsOfThread<kStructuredError, kStructuredErrorContext>},
    {"_xmlRegisterNodeDefault", tellsOfNodes<kRegisterNode, false>},
    {"_xmlDeregisterNodeDefault", tellsOfNodes<kDeregisterNode, false>},
    {"_xmlThrDefRegisterNodeDefault", tellsOfNodes<kRegisterNode, true>},
    {"_xmlThrDefDeregisterNodeDefault", tellsOfNodes<kDeregisterNode, true>},
    // The state as one struct, which a thread's block begins with. A program
    // may have one of its own filled in.
    {"_xmlGetGlobalState", [](Call& c) {
         c.b.needSax(c.op->t);
         c.ret(c.op->t.cells);
     }},
    {"_xmlInitializeGlobalState", [](Call& c) {
         const uint32_t at = c.word(), cells = c.b.newThreadCells();
         if (!cells || !c.holds(at, kGlobalStateBytes)) return;
         Thread first;
         first.cells = cells;
         c.b.needSax(first);
         memcpy(c.m().host(at), c.m().host(cells), kGlobalStateBytes);
     }},

    // ---- memory
    {"_xmlMemMalloc", countedMalloc, true},
    {"_xmlMallocLoc", countedMalloc, true},
    {"_xmlMallocAtomicLoc", countedMalloc, true},
    {"_xmlMemRealloc", countedRealloc, true},
    {"_xmlReallocLoc", countedRealloc, true},
    {"_xmlMemoryStrdup", countedStrdup, true},
    {"_xmlMemStrdupLoc", countedStrdup, true},
    {"_xmlMemFree", countedFree, true},
    {"_xmlMemSize", [](Call& c) {
         auto it = c.b.counted_blocks.find(c.word());
         c.ret(it == c.b.counted_blocks.end() ? 0 : it->second);
     }, true},
    {"_xmlMemUsed", [](Call& c) { c.ret(c.b.counted_bytes); }, true},
    {"_xmlMemBlocks", [](Call& c) { c.ret(static_cast<uint32_t>(c.b.counted_blocks.size())); }, true},
    // Which keep no list of the blocks, and say so.
    {"_xmlMemDisplay", [](Call& c) { c.b.write(c.word(), kNoMemoryList); }, true},
    {"_xmlMemDisplayLast", [](Call& c) {
         const uint32_t stream = c.word();
         if (c.integer() > 0) c.b.write(stream, kNoMemoryList);
     }, true},
    {"_xmlMemShow", [](Call& c) {
         const uint32_t stream = c.word();
         c.b.write(stream, "      MEMORY ALLOCATED : " + std::to_string(c.b.counted_bytes) + ", MAX was " +
                               std::to_string(c.b.counted_most) + "\n");
     }, true},
    // The same variables an image binds. Of what they are for, the guest sees
    // what crosses: a string it is given comes from its own function, and one it
    // gives away goes to it. See Call::give and tradeBlocks.
    {"_xmlMemGet", [](Call& c) { readAllocators(c, {kFree, kMalloc, kRealloc, kMemStrdup}); }, true},
    {"_xmlGcMemGet", [](Call& c) { readAllocators(c, {kFree, kMalloc, kMallocAtomic, kRealloc, kMemStrdup}); }, true},
    {"_xmlMemSetup", [](Call& c) {
         setAllocators(c, {kFree, kMalloc, kRealloc, kMemStrdup});
         // The one for text is the other one here.
         const uint32_t cells = c.b.threadFor(0).cells;
         if (!c.cpu.r[0]) c.m().write<uint32_t>(cells + kMallocAtomic, c.m().read<uint32_t>(cells + kMalloc));
     }, true},
    {"_xmlGcMemSetup", [](Call& c) { setAllocators(c, {kFree, kMalloc, kMallocAtomic, kRealloc, kMemStrdup}); }, true},

    // ---- mutexes and threads. The locking, and which thread this is, are
    // not here: see newMutex.
    {"_xmlNewMutex", [](Call& c) { c.ret(newMutex(c, kMutexFirst)); }, true},
    {"_xmlNewRMutex", [](Call& c) { c.ret(newMutex(c, kMutexNests)); }, true},
    {"_xmlFreeMutex", [](Call& c) { if (const uint32_t at = c.word()) c.b.heap.free(at); }, true},
    {"_xmlFreeRMutex", [](Call& c) { if (const uint32_t at = c.word()) c.b.heap.free(at); }, true},
    {"_xmlMutexLock", nothing, true},
    {"_xmlMutexUnlock", nothing, true},
    {"_xmlRMutexLock", nothing, true},
    {"_xmlRMutexUnlock", nothing, true},
    {"_xmlLockLibrary", nothing, true},
    {"_xmlUnlockLibrary", nothing, true},
    {"_xmlGetThreadId", nought, true},

    // ---- modules
    {"_xmlModuleOpen", [](Call& c) { c.ret(cLibrary(c, "_dlopen", {c.cpu.r[0], kOpenGlobalNow})); }, true},
    {"_xmlModuleSymbol", [](Call& c) {
         const uint32_t module = c.word(), name = c.word(), to = c.word();
         if (!module || !name || !c.holds(to, 4)) return c.ret(-1);
         const uint32_t at = cLibrary(c, "_dlsym", {module, name});
         c.m().write<uint32_t>(to, at);
         c.ret(at ? 0 : -1);
     }, true},
    {"_xmlModuleClose", [](Call& c) {
         const uint32_t module = c.word();
         c.ret(module ? static_cast<int>(cLibrary(c, "_dlclose", {module})) : -1);
     }, true},
    {"_xmlModuleFree", [](Call& c) { c.ret(c.word() ? 0 : -1); }, true},

    // ---- encodings
    {"_xmlNewCharEncodingHandler", [](Call& c) {
         const char* name = c.chars();
         const uint32_t input = c.word(), output = c.word();
         // One of an alias's name is the encoding's it stands for.
         const char* stands = name ? xmlGetEncodingAlias(name) : nullptr;
         if (!name) return c.ret(0);
         c.ret(showAdded(c, stands ? stands : name, input, output));
     }},
    {"_xmlRegisterCharEncodingHandler", [](Call& c) {
         const uint32_t at = c.word();
         if (!c.holds(at, kEncoderSize)) return;
         GuestMemory& m = c.m();
         const xmlChar* name = c.b.textAt(m.read<uint32_t>(at));
         if (!name) return;
         addEncoding(c.b, reinterpret_cast<const char*>(name), m.read<uint32_t>(at + 4), m.read<uint32_t>(at + 8));
         // And the struct that is found for the name from now on is this one.
         for (auto it = c.b.encoder_names.begin(); it != c.b.encoder_names.end();)
             it = !strcasecmp(it->second.c_str(), reinterpret_cast<const char*>(name)) ? c.b.encoder_names.erase(it) : ++it;
         c.b.encoder_names[at] = reinterpret_cast<const char*>(name);
     }},
    {"_xmlAddEncodingAlias", [](Call& c) {
         const char* name = c.chars();
         const char* alias = c.chars();
         const int rc = xmlAddEncodingAlias(name, alias);
         if (rc == 0) c.b.aliases.insert(capitals(alias));
         c.ret(rc);
     }},
    {"_xmlDelEncodingAlias", [](Call& c) {
         const char* alias = c.chars();
         const int rc = xmlDelEncodingAlias(alias);
         if (rc == 0) c.b.aliases.erase(alias);
         c.ret(rc);
     }},
    {"_xmlGetEncodingAlias", is<xmlGetEncodingAlias>},
    {"_xmlCleanupEncodingAliases", [](Call& c) {
         for (const std::string& alias : c.b.aliases) xmlDelEncodingAlias(alias.c_str());
         c.b.aliases.clear();
     }},
    {"_xmlCharEncInFunc", convertBuffer<xmlCharEncInFunc>},
    {"_xmlCharEncOutFunc", convertBuffer<xmlCharEncOutFunc>},
    {"_xmlCharEncFirstLine", convertBuffer<xmlCharEncFirstLine>},

    // ---- links by XLink
    {"_xlinkGetDefaultDetect", [](Call& c) { c.ret(c.b.xlink_detect); }, true},
    {"_xlinkSetDefaultDetect", [](Call& c) { c.b.xlink_detect = c.word(); }, true},
    {"_xlinkGetDefaultHandler", [](Call& c) { c.ret(c.b.xlink_handler); }, true},
    {"_xlinkSetDefaultHandler", [](Call& c) { c.b.xlink_handler = c.word(); }, true},
    {"_xlinkIsLink", [](Call& c) {
         xmlDocPtr doc = c.doc();
         xmlNodePtr n = c.node();
         c.b.pullProps(n);
         c.b.pullUp(n);
         c.ret(xlinkIsLink(doc, n));
     }},

    // ---- SAX's names before SAX2
    {"_getPublicId", [](Call& c) { oldSax(c, "getPublicId", "_xmlSAX2GetPublicId"); }},
    {"_getSystemId", [](Call& c) { oldSax(c, "getSystemId", "_xmlSAX2GetSystemId"); }},
    {"_setDocumentLocator", [](Call& c) { oldSax(c, "setDocumentLocator", nullptr); }},
    {"_getLineNumber", [](Call& c) { oldSax(c, "getLineNumber", "_xmlSAX2GetLineNumber"); }},
    {"_getColumnNumber", [](Call& c) { oldSax(c, "getColumnNumber", "_xmlSAX2GetColumnNumber"); }},
    {"_isStandalone", [](Call& c) { oldSax(c, "isStandalone", "_xmlSAX2IsStandalone"); }},
    {"_hasInternalSubset", [](Call& c) { oldSax(c, "hasInternalSubset", "_xmlSAX2HasInternalSubset"); }},
    {"_hasExternalSubset", [](Call& c) { oldSax(c, "hasExternalSubset", "_xmlSAX2HasExternalSubset"); }},
    {"_internalSubset", [](Call& c) { oldSax(c, "internalSubset", "_xmlSAX2InternalSubset"); }},
    {"_externalSubset", [](Call& c) { oldSax(c, "externalSubset", "_xmlSAX2ExternalSubset"); }},
    {"_getEntity", [](Call& c) { oldSax(c, "getEntity", "_xmlSAX2GetEntity"); }},
    {"_getParameterEntity", [](Call& c) { oldSax(c, "getParameterEntity", "_xmlSAX2GetParameterEntity"); }},
    {"_resolveEntity", [](Call& c) { oldSax(c, "resolveEntity", "_xmlSAX2ResolveEntity"); }},
    {"_entityDecl", [](Call& c) { oldSax(c, "entityDecl", "_xmlSAX2EntityDecl"); }},
    {"_attributeDecl", [](Call& c) { oldSax(c, "attributeDecl", "_xmlSAX2AttributeDecl"); }},
    {"_elementDecl", [](Call& c) { oldSax(c, "elementDecl", "_xmlSAX2ElementDecl"); }},
    {"_notationDecl", [](Call& c) { oldSax(c, "notationDecl", "_xmlSAX2NotationDecl"); }},
    {"_unparsedEntityDecl", [](Call& c) { oldSax(c, "unparsedEntityDecl", "_xmlSAX2UnparsedEntityDecl"); }},
    {"_startDocument", [](Call& c) { as(c, "_xmlSAX2StartDocument"); }},
    {"_endDocument", [](Call& c) { oldSax(c, "endDocument", "_xmlSAX2EndDocument"); }},
    {"_attribute", [](Call& c) { oldSax(c, "attribute", nullptr); }},
    {"_startElement", [](Call& c) { as(c, "_xmlSAX2StartElement"); }},
    {"_endElement", [](Call& c) { oldSax(c, "endElement", "_xmlSAX2EndElement"); }},
    {"_reference", [](Call& c) { oldSax(c, "reference", "_xmlSAX2Reference"); }},
    {"_characters", [](Call& c) { oldSax(c, "characters", "_xmlSAX2Characters"); }},
    {"_ignorableWhitespace", [](Call& c) { oldSax(c, "ignorableWhitespace", nullptr); }},
    {"_processingInstruction", [](Call& c) { oldSax(c, "processingInstruction", "_xmlSAX2ProcessingInstruction"); }},
    {"_globalNamespace", [](Call& c) { oldSax(c, "globalNamespace", nullptr); }},
    {"_setNamespace", [](Call& c) { oldSax(c, "setNamespace", nullptr); }},
    {"_getNamespace", [](Call& c) { oldSax(c, "getNamespace", nullptr); }},
    {"_checkNamespace", [](Call& c) { oldSax(c, "checkNamespace", nullptr); }},
    {"_namespaceDecl", [](Call& c) { oldSax(c, "namespaceDecl", nullptr); }},
    {"_comment", [](Call& c) { oldSax(c, "comment", "_xmlSAX2Comment"); }},
    {"_cdataBlock", [](Call& c) { oldSax(c, "cdataBlock", "_xmlSAX2CDataBlock"); }},

    // ---- the parser of DocBook's SGML, which is XML's by now
    {"_docbEncodeEntities", [](Call& c) {
         oldBook(c, "docbEncodeEntities");
         c.ret(-1);
     }},
    {"_docbSAXParseDoc", [](Call& c) {
         oldBook(c, "docbParseChunk");
         const uint32_t text = c.word();
         c.word();
         const uint32_t sax = c.word(), data = c.word();
         as(c, "_xmlSAXParseMemoryWithData", {sax, text, static_cast<uint32_t>(xmlStrlen(c.b.textAt(text))), 0, data});
     }},
    {"_docbParseDoc", [](Call& c) { oldBook(c, "docbParseChunk", "_xmlParseDoc"); }},
    {"_docbSAXParseFile", [](Call& c) {
         oldBook(c, "docbSAXParseFile");
         const uint32_t name = c.word();
         c.word();
         const uint32_t sax = c.word();
         as(c, "_xmlSAXParseFileWithData", {sax, name, 0, c.word()});
     }},
    {"_docbParseFile", [](Call& c) { oldBook(c, "docbParseFile", "_xmlParseFile"); }},
    {"_docbFreeParserCtxt", [](Call& c) { oldBook(c, "docbFreeParserCtxt", "_xmlFreeParserCtxt"); }},
    {"_docbCreatePushParserCtxt", [](Call& c) {
         oldBook(c, "docbParseChunk", "_xmlCreatePushParserCtxt");
     }},
    {"_docbParseChunk", [](Call& c) { oldBook(c, "docbParseChunk", "_xmlParseChunk"); }},
    {"_docbCreateFileParserCtxt", [](Call& c) {
         oldBook(c, "docbCreateFileParserCtxt", "_xmlCreateFileParserCtxt");
     }},
    {"_docbParseDocument", [](Call& c) { oldBook(c, "docbParseDocument", "_xmlParseDocument"); }},
};

}  // namespace

}  // namespace ios32
