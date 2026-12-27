// Part of core/src/bridge/xml_bridge.mm: libxml2's strings, encodings, addresses, variables, errors and catalogs.

namespace ios32 {

namespace {

// An answer that points into one of the arguments: the guest's address of the
// same byte.
void within(Call& c, const xmlChar* at) {
    c.ret(at ? static_cast<uint32_t>(at - c.m().host(0)) : 0u);
}

// The encodings that are functions of libxml2's own, which a program finds in
// the struct and calls: `handler->input(out, &room, in, &size)`. They have no
// names in the headers, so the names are this side's. For any other encoding
// the struct has none, and what there is is iconv's.
struct OwnEncoding {
    const char* name;
    const char* input;
    const char* output;
};
constexpr OwnEncoding kOwnEncodings[] = {
    {"UTF-8", "_ios32_xml_input_utf8", "_ios32_xml_output_utf8"},
    {"UTF-16LE", "_ios32_xml_input_utf16le", "_ios32_xml_output_utf16le"},
    {"UTF-16BE", "_ios32_xml_input_utf16be", "_ios32_xml_output_utf16be"},
    {"UTF-16", "_ios32_xml_input_utf16", "_ios32_xml_output_utf16"},
    {"ISO-8859-1", "_ios32_xml_input_latin1", "_ios32_xml_output_latin1"},
    {"ASCII", "_ios32_xml_input_ascii", "_ios32_xml_output_ascii"},
    {"US-ASCII", "_ios32_xml_input_ascii", "_ios32_xml_output_ascii"},
    {"HTML", nullptr, "_ios32_xml_output_html"},
};

// The guest's word for an encoding: libxml2's struct, whose name says which
// it is. The host's own is found by that name each time one is wanted,
// because the call it is given to closes it.
uint32_t encoderFor(XmlState& b, const char* name) {
    if (!name) return 0;
    for (auto& [at, n] : b.encoder_names)
        if (n == name) return at;
    const uint32_t at = b.heap.alloc(kEncoderSize), text = b.guestText(BAD_CAST name);
    if (!at) return 0;
    uint32_t words[kEncoderSize / 4] = {text, 0, 0, 0, 0};
    for (const OwnEncoding& e : kOwnEncodings)
        if (!strcasecmp(e.name, name)) {
            words[1] = e.input ? b.trap(e.input) : 0;
            words[2] = b.trap(e.output);
        }
    memcpy(b.memory().host(at), words, sizeof words);
    b.encoder_names[at] = name;
    return at;
}
xmlCharEncodingHandlerPtr encoderOf(XmlState& b, uint32_t guest) {
    auto it = guest ? b.encoder_names.find(guest) : b.encoder_names.end();
    return it == b.encoder_names.end() ? nullptr : xmlFindCharEncodingHandler(it->second.c_str());
}

// (out, &outlen, in, &inlen), every count an int on both sides.
void convertLatin(Call& c, int (*convert)(unsigned char*, int*, const unsigned char*, int*)) {
    const uint32_t out = c.word(), room_at = c.word(), in = c.word(), size_at = c.word();
    if (!c.holds(room_at, 4) || !c.holds(size_at, 4)) return c.ret(-1);
    int room = c.m().read<int32_t>(room_at), size = c.m().read<int32_t>(size_at);
    if (!c.bytes(out, room) || (in && !c.bytes(in, size))) return c.ret(-1);
    const int rc = convert(c.m().host(out), &room, in ? c.m().host(in) : nullptr, &size);
    c.m().write<int32_t>(room_at, room);
    c.m().write<int32_t>(size_at, size);
    c.ret(rc);
}

template <size_t i, bool input>
void convertOwn(Call& c) {
    xmlCharEncodingHandlerPtr h = xmlFindCharEncodingHandler(kOwnEncodings[i].name);
    if (!h) return c.ret(-1);
    const auto convert = input ? h->input : h->output;
    if (convert) convertLatin(c, convert);
    else c.ret(-1);
    xmlCharEncCloseFunc(h);
}

// A path as the guest spells it, or a file URL, as the host opens it.
std::string hostPath(const char* name) {
    if (!name) return {};
    std::string path = name, prefix, moved;
    for (const char* p : {"file://localhost", "file://"})
        if (!path.compare(0, strlen(p), p)) {
            prefix = p;
            path.erase(0, strlen(p));
            break;
        }
    return prefix + (guestSystemPath(path, &moved) ? moved : path);
}

std::string formatted(Call& c, const xmlChar* format) {
    if (!format || !c.b.format) return {};
    return c.b.format(reinterpret_cast<const char*>(format), [&c] { return c.word(); });
}

void appendTo(Call& c, uint32_t cur, const xmlChar* add, size_t n) {
    // The first string is the caller's own and comes back longer, elsewhere
    // or not.
    const xmlChar* have = c.b.textAt(cur);
    const size_t was = have ? strlen(reinterpret_cast<const char*>(have)) : 0;
    const std::string more(reinterpret_cast<const char*>(add), n);
    if (c.b.ownAllocator()) {
        const std::string whole = std::string(reinterpret_cast<const char*>(have), was) + more;
        c.release(cur);
        return c.give(whole.data(), whole.size());
    }
    const uint32_t at = cur ? c.b.heap.realloc(cur, static_cast<uint32_t>(was + n) + 1)
                            : c.b.heap.alloc(static_cast<uint32_t>(n) + 1);
    if (at) {
        memcpy(c.m().host(at + static_cast<uint32_t>(was)), more.data(), n);
        c.m().write<uint8_t>(at + static_cast<uint32_t>(was + n), 0);
    }
    c.ret(at);
}

uint32_t threadCell(Call& c, uint16_t var) {
    Thread& t = c.op->t;
    if (isSaxVar(var)) c.b.needSax(t);
    return t.cells + var;
}
template <uint16_t var>
void addressOf(Call& c) {
    c.ret(threadCell(c, var));
}

// An error's words copied from one struct to another, with strings of its own.
void copyError(Call& c, uint32_t from, uint32_t to) {
    if (!c.holds(from, kErrorSize) || !c.holds(to, kErrorSize)) return c.ret(-1);
    for (uint32_t i = 0; i < 13; ++i) {
        const uint32_t w = c.m().read<uint32_t>(from + 4 * i);
        const bool text = i == 2 || i == 4 || i == 6 || i == 7 || i == 8;
        if (text)
            if (const uint32_t old = c.m().read<uint32_t>(to + 4 * i)) c.release(old);
        c.m().write<uint32_t>(to + 4 * i, text ? c.b.guestText(c.b.textAt(w)) : w);
    }
    c.ret(0);
}

void nothing(Call&) {}
void nought(Call& c) { c.ret(0); }

// What a parser's own error handlers print, through the generic error with
// the line the input is at: libxml2's, given the message already formatted.
void parserSays(Call& c, void (*say)(void*, const char*, ...)) {
    Ctxt* x = c.b.ctxtAt(c.word());
    const std::string text = formatted(c, c.text());
    say(x ? x->running : nullptr, "%s", text.c_str());
}

const Entry kTextEntries[] = {
    // ---- strings
    {"_xmlStrlen", is<xmlStrlen>, true},
    {"_xmlStrdup", is<xmlStrdup>, true},
    {"_xmlStrndup", is<xmlStrndup>, true},
    {"_xmlCharStrdup", is<xmlCharStrdup>, true},
    {"_xmlCharStrndup", is<xmlCharStrndup>, true},
    {"_xmlStrsub", is<xmlStrsub>, true},
    {"_xmlStrcmp", is<xmlStrcmp>, true},
    {"_xmlStrncmp", is<xmlStrncmp>, true},
    {"_xmlStrcasecmp", is<xmlStrcasecmp>, true},
    {"_xmlStrncasecmp", is<xmlStrncasecmp>, true},
    {"_xmlStrEqual", is<xmlStrEqual>, true},
    {"_xmlStrQEqual", is<xmlStrQEqual>, true},
    {"_xmlStrncatNew", is<xmlStrncatNew>, true},
    {"_xmlStrchr", [](Call& c) {
         const xmlChar* s = c.text();
         within(c, xmlStrchr(s, static_cast<xmlChar>(c.word())));
     }, true},
    {"_xmlStrstr", [](Call& c) {
         const xmlChar* s = c.text();
         within(c, xmlStrstr(s, c.text()));
     }, true},
    {"_xmlStrcasestr", [](Call& c) {
         const xmlChar* s = c.text();
         within(c, xmlStrcasestr(s, c.text()));
     }, true},
    {"_xmlStrcat", [](Call& c) {
         const uint32_t cur = c.word();
         const xmlChar* add = c.text();
         if (!add) return c.ret(cur);
         appendTo(c, cur, add, strlen(reinterpret_cast<const char*>(add)));
     }, true},
    {"_xmlStrncat", [](Call& c) {
         const uint32_t cur = c.word();
         const xmlChar* add = c.text();
         const int n = c.integer();
         if (!add || !n) return c.ret(cur);
         if (n < 0) return c.ret(0);
         appendTo(c, cur, add, strnlen(reinterpret_cast<const char*>(add), static_cast<size_t>(n)));
     }, true},
    {"_xmlUTF8Strlen", is<xmlUTF8Strlen>, true},
    {"_xmlUTF8Strsize", is<xmlUTF8Strsize>, true},
    {"_xmlUTF8Strsub", is<xmlUTF8Strsub>, true},
    {"_xmlUTF8Strndup", is<xmlUTF8Strndup>, true},
    {"_xmlUTF8Strloc", is<xmlUTF8Strloc>, true},
    {"_xmlUTF8Size", is<xmlUTF8Size>, true},
    {"_xmlUTF8Charcmp", is<xmlUTF8Charcmp>, true},
    {"_xmlUTF8Strpos", [](Call& c) {
         const xmlChar* s = c.text();
         within(c, xmlUTF8Strpos(s, c.integer()));
     }, true},
    {"_xmlCheckUTF8", is<xmlCheckUTF8>, true},
    {"_xmlGetUTF8Char", [](Call& c) {
         const xmlChar* s = c.text();
         const uint32_t at = c.word();
         if (!s || !c.holds(at, 4)) return c.ret(-1);
         int n = c.m().read<int32_t>(at);
         const int rc = xmlGetUTF8Char(s, &n);
         c.m().write<int32_t>(at, n);
         c.ret(rc);
     }, true},
    {"_xmlValidateNCName", is<xmlValidateNCName>, true},
    {"_xmlValidateQName", is<xmlValidateQName>, true},
    {"_xmlValidateName", is<xmlValidateName>, true},
    {"_xmlValidateNMToken", is<xmlValidateNMToken>, true},
    {"_xmlSplitQName2", [](Call& c) {
         const xmlChar* name = c.text();
         const uint32_t at = c.word();
         xmlChar* prefix = nullptr;
         xmlChar* local = c.holds(at, 4) ? xmlSplitQName2(name, &prefix) : nullptr;
         if (c.holds(at, 4)) c.give(prefix, at);
         c.give(local);
     }, true},

    // ---- encodings
    {"_xmlParseCharEncoding", is<xmlParseCharEncoding>, true},
    {"_xmlGetCharEncodingName", [](Call& c) {
         c.ret(c.b.lendStatic(BAD_CAST xmlGetCharEncodingName(static_cast<xmlCharEncoding>(c.integer()))));
     }, true},
    {"_xmlDetectCharEncoding", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         c.ret(static_cast<uint32_t>(xmlDetectCharEncoding(reinterpret_cast<const unsigned char*>(c.bytes(at, n)), n)));
     }, true},
    {"_xmlFindCharEncodingHandler", [](Call& c) {
         const char* name = c.chars();
         xmlCharEncodingHandlerPtr h = name ? xmlFindCharEncodingHandler(name) : nullptr;
         c.ret(h ? encoderFor(c.b, h->name) : 0);
         if (h) xmlCharEncCloseFunc(h);
     }},
    {"_xmlGetCharEncodingHandler", [](Call& c) {
         xmlCharEncodingHandlerPtr h = xmlGetCharEncodingHandler(static_cast<xmlCharEncoding>(c.integer()));
         c.ret(h ? encoderFor(c.b, h->name) : 0);
         if (h) xmlCharEncCloseFunc(h);
     }},
    {"_ios32_xml_input_utf8", convertOwn<0, true>, true},
    {"_ios32_xml_output_utf8", convertOwn<0, false>, true},
    {"_ios32_xml_input_utf16le", convertOwn<1, true>, true},
    {"_ios32_xml_output_utf16le", convertOwn<1, false>, true},
    {"_ios32_xml_input_utf16be", convertOwn<2, true>, true},
    {"_ios32_xml_output_utf16be", convertOwn<2, false>, true},
    {"_ios32_xml_input_utf16", convertOwn<3, true>, true},
    {"_ios32_xml_output_utf16", convertOwn<3, false>, true},
    {"_ios32_xml_input_latin1", convertOwn<4, true>, true},
    {"_ios32_xml_output_latin1", convertOwn<4, false>, true},
    {"_ios32_xml_input_ascii", convertOwn<5, true>, true},
    {"_ios32_xml_output_ascii", convertOwn<5, false>, true},
    {"_ios32_xml_output_html", convertOwn<7, false>, true},
    // The guest's struct is one for the name and is kept for the session.
    {"_xmlCharEncCloseFunc", nought, true},
    {"_UTF8Toisolat1", [](Call& c) { convertLatin(c, UTF8Toisolat1); }, true},
    {"_isolat1ToUTF8", [](Call& c) { convertLatin(c, isolat1ToUTF8); }, true},

    // ---- addresses
    {"_xmlBuildURI", is<xmlBuildURI>},
    {"_xmlBuildRelativeURI", is<xmlBuildRelativeURI>},
    {"_xmlURIEscapeStr", is<xmlURIEscapeStr>},
    {"_xmlURIEscape", is<xmlURIEscape>},
    {"_xmlURIUnescapeString", [](Call& c) {
         // (string, length, target): into the target, or a new string.
         const uint32_t from = c.word();
         const int n = c.integer();
         const uint32_t target = c.word();
         const char* text = n > 0 ? c.bytes(from, n) : reinterpret_cast<const char*>(c.b.textAt(from));
         char* got = text ? xmlURIUnescapeString(text, n, nullptr) : nullptr;
         if (!got || !target) return c.give(BAD_CAST got);
         const uint32_t size = static_cast<uint32_t>(strlen(got)) + 1;
         if (c.holds(target, size)) memcpy(c.m().host(target), got, size);
         xmlFree(got);
         c.ret(target);
     }},
    {"_xmlCanonicPath", is<xmlCanonicPath>},
    {"_xmlPathToURI", is<xmlPathToURI>},

    // ---- the library
    {"_xmlInitParser", [](Call&) { xmlInitParser(); }},
    {"_xmlInitGlobals", nothing, true},
    {"_xmlInitMemory", nought, true},
    {"_xmlInitThreads", nothing, true},
    {"_xmlInitCharEncodingHandlers", nothing, true},
    // The cleanups are deliberately not forwarded. They tear down what is the
    // process's -- the encoding handlers, the schema types, the allocator's
    // books -- and this process is not the guest's alone: the launcher runs
    // one guest after another, and Foundation and WebKit call libxml2 too.
    {"_xmlCleanupParser", nothing, true},
    {"_xmlCleanupGlobals", nothing, true},
    {"_xmlCleanupMemory", nothing, true},
    {"_xmlCleanupThreads", nothing, true},
    {"_xmlCleanupCharEncodingHandlers", nothing, true},
    {"_xmlSchemaCleanupTypes", nothing, true},
    // The memory debugger's: nothing is counted unless the library was built
    // to, and none ever was.
    {"_xmlMemoryDump", nothing, true},
    {"_xmlIsMainThread", [](Call& c) { c.ret(ObjCBridge::currentContextIdentity() ? 0 : 1); }, true},
    {"_xmlCheckVersion", is<xmlCheckVersion>},
    {"_xmlHasFeature", is<xmlHasFeature>},

    // ---- the variables' setters, which the call's own copy of them hears
    {"_xmlKeepBlanksDefault", is<xmlKeepBlanksDefault>},
    {"_xmlLineNumbersDefault", is<xmlLineNumbersDefault>},
    {"_xmlSubstituteEntitiesDefault", is<xmlSubstituteEntitiesDefault>},
    {"_xmlPedanticParserDefault", is<xmlPedanticParserDefault>},
    {"___xmlLastError", addressOf<kLastError>},
    {"___oldXMLWDcompatibility", addressOf<kOldCompatibility>},
    {"___xmlIndentTreeOutput", addressOf<kIndentTreeOutput>},
    {"___xmlKeepBlanksDefaultValue", addressOf<kKeepBlanks>},
    {"___xmlSubstituteEntitiesDefaultValue", addressOf<kSubstituteEntities>},
    {"___xmlLineNumbersDefaultValue", addressOf<kLineNumbers>},
    {"___xmlLoadExtDtdDefaultValue", addressOf<kLoadExtDtd>},
    {"___xmlPedanticParserDefaultValue", addressOf<kPedantic>},
    {"___xmlDoValidityCheckingDefaultValue", addressOf<kValidate>},
    {"___xmlGetWarningsDefaultValue", addressOf<kGetWarnings>},
    {"___xmlSaveNoEmptyTags", addressOf<kSaveNoEmptyTags>},
    {"___xmlParserDebugEntities", addressOf<kDebugEntities>},
    {"___xmlBufferAllocScheme", addressOf<kBufferScheme>},
    {"___xmlDefaultBufferSize", addressOf<kBufferDefaultSize>},
    {"___xmlTreeIndentString", addressOf<kIndentString>},
    {"___xmlParserVersion", addressOf<kVersion>},
    {"___xmlGenericError", addressOf<kGenericError>},
    {"___xmlGenericErrorContext", addressOf<kGenericErrorContext>},
    {"___xmlStructuredError", addressOf<kStructuredError>},
    {"___xmlStructuredErrorContext", addressOf<kStructuredErrorContext>},
    {"___xmlRegisterNodeDefaultValue", addressOf<kRegisterNode>},
    {"___xmlDeregisterNodeDefaultValue", addressOf<kDeregisterNode>},
    {"___xmlDefaultSAXHandler", addressOf<kXmlSax>},
    {"___htmlDefaultSAXHandler", addressOf<kHtmlSax>},
    {"___docbDefaultSAXHandler", addressOf<kDocbSax>},
    {"___xmlDefaultSAXLocator", addressOf<kSaxLocator>},

    // ---- errors
    {"_xmlGetLastError", [](Call& c) {
         // libxml2 answers the address of its variable, and null once it has
         // been reset.
         c.b.showLastError(c.op->t);
         const uint32_t at = c.op->t.cells + kLastError;
         c.ret(c.m().read<uint32_t>(at + 4) ? at : 0);
     }},
    {"_xmlResetLastError", [](Call& c) {
         xmlResetLastError();
         c.b.showLastError(c.op->t);
         memset(c.m().host(c.op->t.cells + kLastError), 0, kErrorSize);
     }},
    {"_xmlResetError", [](Call& c) {
         const uint32_t at = c.word();
         if (at == c.op->t.cells + kLastError) {
             xmlResetLastError();
             c.b.showLastError(c.op->t);
         } else if (c.holds(at, kErrorSize)) {
             for (uint32_t i : {2u, 4u, 6u, 7u, 8u})
                 if (const uint32_t s = c.m().read<uint32_t>(at + 4 * i)) c.release(s);
         }
         if (c.holds(at, kErrorSize)) memset(c.m().host(at), 0, kErrorSize);
     }},
    {"_xmlCopyError", [](Call& c) {
         const uint32_t from = c.word();
         copyError(c, from, c.word());
     }},
    {"_xmlSetGenericErrorFunc", [](Call& c) {
         const uint32_t context = c.word(), fn = c.word();
         c.m().write<uint32_t>(c.op->t.cells + kGenericErrorContext, context);
         c.m().write<uint32_t>(c.op->t.cells + kGenericError, fn ? fn : c.b.default_error);
     }},
    {"_xmlSetStructuredErrorFunc", [](Call& c) {
         const uint32_t context = c.word(), fn = c.word();
         c.m().write<uint32_t>(c.op->t.cells + kStructuredErrorContext, context);
         c.m().write<uint32_t>(c.op->t.cells + kStructuredError, fn);
     }},
    {"_initGenericErrorDefaultFunc", [](Call& c) {
         const uint32_t at = c.word();
         const uint32_t fn = c.holds(at, 4) ? c.m().read<uint32_t>(at) : 0;
         c.m().write<uint32_t>(c.op->t.cells + kGenericError, fn ? fn : c.b.default_error);
     }},
    {"_ios32_xml_default_error", [](Call& c) {
         c.word();
         const std::string text = formatted(c, c.text());
         c.b.write(c.m().read<uint32_t>(c.op->t.cells + kGenericErrorContext), text);
     }},
    {"_xmlParserError", [](Call& c) { parserSays(c, xmlParserError); }},
    {"_xmlParserWarning", [](Call& c) { parserSays(c, xmlParserWarning); }},
    {"_xmlParserValidityError", [](Call& c) { parserSays(c, xmlParserValidityError); }},
    {"_xmlParserValidityWarning", [](Call& c) { parserSays(c, xmlParserValidityWarning); }},

    // ---- catalogs
    //
    // The process's, in the host's library, so what a guest adds is taken out
    // again with everything else when its session ends.
    {"_xmlInitializeCatalog", [](Call& c) {
         c.b.used_catalogs = true;
         xmlInitializeCatalog();
     }},
    {"_xmlLoadCatalog", [](Call& c) {
         c.b.used_catalogs = true;
         const std::string path = hostPath(c.chars());
         c.ret(path.empty() ? -1 : xmlLoadCatalog(path.c_str()));
     }},
    {"_xmlCatalogAdd", [](Call& c) {
         c.b.used_catalogs = true;
         is<xmlCatalogAdd>(c);
     }},
    {"_xmlCatalogRemove", is<xmlCatalogRemove>},
    {"_xmlCatalogResolve", is<xmlCatalogResolve>},
    {"_xmlCatalogResolveSystem", is<xmlCatalogResolveSystem>},
    {"_xmlCatalogResolvePublic", is<xmlCatalogResolvePublic>},
    {"_xmlCatalogResolveURI", is<xmlCatalogResolveURI>},
    {"_xmlCatalogCleanup", [](Call&) { xmlCatalogCleanup(); }},

    // ---- dictionaries
    {"_xmlDictLookup", [](Call& c) {
         Handle* h = c.handle(What::Dict);
         const uint32_t at = c.word();
         const int n = c.integer();
         const xmlChar* text = n < 0 ? c.b.textAt(at) : reinterpret_cast<const xmlChar*>(c.bytes(at, n));
         DictRec* rec = h && text ? c.b.dictOf(static_cast<xmlDictPtr>(h->host)) : nullptr;
         const xmlChar* found = rec ? xmlDictLookup(rec->host, text, n) : nullptr;
         c.ret(found ? c.b.dictText(*rec, found) : 0);
     }},
    {"_xmlDictOwns", [](Call& c) {
         Handle* h = c.handle(What::Dict);
         const uint32_t at = c.word();
         DictRec* rec = h ? c.b.dictOf(static_cast<xmlDictPtr>(h->host)) : nullptr;
         c.ret(!rec || !at ? -1 : c.b.dictOwns(rec, at));
     }},
    {"_xmlDictSize", [](Call& c) {
         Handle* h = c.handle(What::Dict);
         c.ret(h ? xmlDictSize(static_cast<xmlDictPtr>(h->host)) : -1);
     }},
    {"_xmlDictCreate", [](Call& c) {
         xmlDictPtr dict = xmlDictCreate();
         DictRec* rec = c.b.dictOf(dict);
         if (!rec) return c.ret(0);
         ++rec->holders;
         xmlDictFree(dict);  // the record has a reference of its own
         c.ret(c.b.dictHandle(rec));
     }},
    {"_xmlDictReference", [](Call& c) {
         Handle* h = c.handle(What::Dict);
         if (h) ++c.b.dictOf(static_cast<xmlDictPtr>(h->host))->holders;
         c.ret(h ? 0 : -1);
     }},
    {"_xmlDictFree", [](Call& c) {
         Handle* h = c.handle(What::Dict);
         DictRec* rec = h ? c.b.dictOf(static_cast<xmlDictPtr>(h->host)) : nullptr;
         if (rec) c.b.dropDict(rec);
     }},
};

}  // namespace

}  // namespace ios32
