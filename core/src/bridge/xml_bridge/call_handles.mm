// Part of core/src/bridge/xml_bridge.mm: the reader, the writer, schemas and regular expressions, which a guest holds by a handle.

namespace ios32 {

namespace {

// ---- the callbacks a handle keeps

void sayValidity(void* p, bool warning, const char* format, va_list ap) {
    Home home;
    auto* io = static_cast<GuestIo*>(p);
    if (!io || io->bridge->ended || !t_op) return;
    const uint32_t fn = warning ? io->warning : io->error;
    if (fn) io->bridge->say(fn, io->context, format, ap);
}
void onSchemaError(void* p, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    sayValidity(p, false, format, ap);
    va_end(ap);
}
void onSchemaWarning(void* p, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    sayValidity(p, true, format, ap);
    va_end(ap);
}
void onStructuredError(void* p, xmlErrorPtr e) {
    Home home;
    auto* io = static_cast<GuestIo*>(p);
    if (io && !io->bridge->ended && t_op) io->bridge->structured(io->structured, io->context, e);
}
// A reader's: the message whole, how bad it is, and a locator that is good
// for as long as the call.
void onReaderError(void* p, const char* text, xmlParserSeverities severity, xmlTextReaderLocatorPtr locator) {
    Home home;
    auto* io = static_cast<GuestIo*>(p);
    if (!io || io->bridge->ended || !t_op || !io->error) return;
    XmlState& b = *io->bridge;
    const uint32_t at = b.guestText(BAD_CAST text);
    Handle* h = b.keep(What::Locator, locator);
    const uint32_t handle = h ? h->guest : 0;
    b.enter(io->error, {io->context, at, static_cast<uint32_t>(severity), handle});
    if (b.ended) return;
    if (at) b.heap.free(at);
    b.drop(b.handleOf(handle, What::Locator));
}

GuestIo* errorsOf(Call& c, Handle* h) {
    if (!h->errors) h->errors = std::make_unique<GuestIo>();
    h->errors->bridge = &c.b;
    return h->errors.get();
}

// ---- readers

Handle* newReader(Call& c, xmlTextReaderPtr reader, std::unique_ptr<GuestIo> io = nullptr) {
    Handle* h = c.hold(What::Reader, reader);
    if (h) h->io = std::move(io);
    return h;
}

// Reading on frees the nodes that are behind and makes new ones, which hang
// from the last of each list there is: from the document's last node down.
// The guest knows of none of it until it asks for a node, and from then on it
// may walk from any it holds.
void showReader(Call& c, Handle* h) {
    if (!h->seen || c.b.ended) return;
    XmlState& b = c.b;
    for (uint32_t g : h->open) b.touch(b.slotAt(g));
    h->open.clear();
    xmlNodePtr const current = xmlTextReaderCurrentNode(static_cast<xmlTextReaderPtr>(h->host));
    if (!current || current->type == XML_NAMESPACE_DECL) return;
    for (xmlNodePtr n = current; n; n = n->parent) b.touch(b.slotOf(n));
    for (auto* n = reinterpret_cast<xmlNodePtr>(current->doc); n;
         n = n->type == XML_ENTITY_REF_NODE || n->type == XML_DTD_NODE ? nullptr : n->last)
        if (Slot* s = b.mirror(n)) {
            b.touch(s);
            h->open.push_back(s->guest);
        }
}

template <int (*step)(xmlTextReaderPtr)>
void readOn(Call& c) {
    Handle* h = c.handle(What::Reader);
    if (!h) return c.ret(-1);
    auto* reader = static_cast<xmlTextReaderPtr>(h->host);
    // Not once the guest has a node of it: reading on frees that node.
    if (h->remote && !h->seen) c.op->away();
    const int rc = step(reader);
    c.op->back();
    showReader(c, h);
    c.ret(rc);
}
// The ones that read to the end of the current element for their answer.
template <auto fn>
void readersText(Call& c) {
    Handle* h = c.b.handleOf(c.cpu.r[0], What::Reader);
    Is<fn>::answer(c);
    if (h) showReader(c, h);
}
template <auto get>
void readersNode(Call& c) {
    Handle* h = c.handle(What::Reader);
    if (!h) return c.ret(0);
    auto* n = reinterpret_cast<xmlNodePtr>(get(static_cast<xmlTextReaderPtr>(h->host)));
    if (n && c.b.slotOf(n)) {
        c.edit();
        c.b.pullUp(n);
        if (n->type != XML_NAMESPACE_DECL) c.b.pullTree(n);
    }
    h->seen = h->seen || n;
    c.show(n);
    showReader(c, h);
}
// A reader made again over something else.
template <class F>
void again(Call& c, std::unique_ptr<std::string> kept, std::unique_ptr<GuestIo> io, F&& f) {
    Handle* h = c.b.handleOf(c.cpu.r[0], What::Reader);
    if (!h) return c.ret(-1);
    // What it was over is let go of by this, and only then are its bytes.
    std::swap(h->text, kept);
    std::swap(h->io, io);
    c.ret(f(static_cast<xmlTextReaderPtr>(h->host), h));
}
std::string copyOf(Call& c, uint32_t at, int n) {
    const char* bytes = c.bytes(at, n);
    return bytes ? std::string(bytes, static_cast<size_t>(n)) : std::string();
}

// ---- writers

// `content` in the last place, printed from a format and what follows it, or
// from a format and a list.
template <auto write, bool list, class F = decltype(write)>
struct Printed;
template <auto write, bool list, class... A>
struct Printed<write, list, int (*)(A...)> {
    template <size_t... I>
    static int go(Call& c, std::index_sequence<I...>) {
        using Args = std::tuple<A...>;
        std::tuple<std::tuple_element_t<I, Args>...> given{Take<std::tuple_element_t<I, Args>>::from(c)...};
        const std::string format = [&] {
            const char* f = c.chars();
            return std::string(f ? f : "");
        }();
        std::string text;
        if (c.b.format) {
            uint32_t at = list ? c.word() : 0;
            text = c.b.format(format, [&]() -> uint32_t {
                if (!list) return c.word();
                at += 4;
                return c.holds(at - 4, 4) ? c.m().read<uint32_t>(at - 4) : 0;
            });
        }
        return std::apply([&](auto... a) { return write(a..., BAD_CAST text.c_str()); }, given);
    }
};
template <auto write, bool list>
void printed(Call& c) {
    using P = Printed<write, list>;
    c.ret(P::go(c, std::make_index_sequence<std::tuple_size_v<typename Is<write>::Arguments> - 1>()));
}

template <int (*write)(xmlTextWriterPtr, const char*, int, int)>
void writeBytes(Call& c) {
    Handle* h = c.handle(What::Writer);
    const uint32_t at = c.word();
    const int start = c.integer(), n = c.integer();
    if (!h || start < 0 || !c.bytes(at, static_cast<int64_t>(start) + std::max(n, 0))) return c.ret(-1);
    c.ret(write(static_cast<xmlTextWriterPtr>(h->host), c.bytes(at, 0), start, n));
}

// ---- schemas

// (context, error, warning, what they are handed first)
template <What what, class P, void (*set)(P, xmlSchemaValidityErrorFunc, xmlSchemaValidityWarningFunc, void*)>
void setErrors(Call& c) {
    Handle* h = c.handle(what);
    if (!h) return;
    GuestIo* io = errorsOf(c, h);
    io->error = c.word();
    io->warning = c.word();
    io->context = c.word();
    set(static_cast<P>(h->host), io->error ? onSchemaError : nullptr, io->warning ? onSchemaWarning : nullptr, io);
}
template <What what, class P, void (*set)(P, xmlStructuredErrorFunc, void*)>
void setStructured(Call& c) {
    Handle* h = c.handle(what);
    if (!h) return;
    GuestIo* io = errorsOf(c, h);
    io->structured = c.word();
    io->context = c.word();
    set(static_cast<P>(h->host), io->structured ? onStructuredError : nullptr, io);
}
template <What what, auto release, class P>
void letGo(Call& c) {
    Handle* h = c.handle(what);
    if (!h) return;
    release(static_cast<P>(h->host));
    c.b.drop(h);
}

const Entry kHandleEntries[] = {
    // ---- making and freeing a reader
    {"_xmlReaderForMemory", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         if (!c.bytes(at, n)) return c.ret(0);
         // libxml2 reads this in place, and guest memory does stay put; but a
         // later release of it copies, and a guest written for either may free
         // its buffer as soon as it has the reader. A copy serves both.
         auto kept = std::make_unique<std::string>(copyOf(c, at, n));
         xmlTextReaderPtr reader = xmlReaderForMemory(kept->data(), n, url, encoding, options);
         if (Handle* h = newReader(c, reader)) h->text = std::move(kept);
     }},
    {"_xmlReaderForDoc", [](Call& c) {
         const xmlChar* text = c.text();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         if (!text) return c.ret(0);
         auto kept = std::make_unique<std::string>(reinterpret_cast<const char*>(text));
         xmlTextReaderPtr reader =
             xmlReaderForMemory(kept->data(), static_cast<int>(kept->size()), url, encoding, options);
         if (Handle* h = newReader(c, reader)) h->text = std::move(kept);
     }},
    {"_xmlReaderForFile", [](Call& c) {
         const std::string path = hostPath(c.chars());
         const char* encoding = c.chars();
         const int options = c.integer();
         if (Handle* h = newReader(c, opening(c, path, [&] { return xmlReaderForFile(path.c_str(), encoding, options); })))
             h->remote = isRemote(path);
     }},
    {"_xmlNewTextReaderFilename", [](Call& c) {
         const std::string path = hostPath(c.chars());
         if (Handle* h = newReader(c, opening(c, path, [&] { return xmlNewTextReaderFilename(path.c_str()); })))
             h->remote = isRemote(path);
     }},
    {"_xmlReaderForFd", [](Call& c) {
         const int fd = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         newReader(c, xmlReaderForFd(fd, url, encoding, c.integer()));
     }},
    {"_xmlReaderForIO", [](Call& c) {
         std::unique_ptr<GuestIo> io = readerIo(c);
         const char* url = c.chars();
         const char* encoding = c.chars();
         xmlTextReaderPtr reader = xmlReaderForIO(readFromGuest, closeGuest, io.get(), url, encoding, c.integer());
         newReader(c, reader, std::move(io));
     }},
    {"_xmlFreeTextReader", letGo<What::Reader, xmlFreeTextReader, xmlTextReaderPtr>},
    {"_xmlReaderNewMemory", [](Call& c) {
         c.word();
         const uint32_t at = c.word();
         const int n = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         auto kept = std::make_unique<std::string>(copyOf(c, at, n));
         again(c, std::move(kept), nullptr, [&](xmlTextReaderPtr r, Handle* h) {
             return xmlReaderNewMemory(r, h->text->data(), n, url, encoding, options);
         });
     }},
    {"_xmlReaderNewDoc", [](Call& c) {
         c.word();
         const xmlChar* text = c.text();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         if (!text) return c.ret(-1);
         auto kept = std::make_unique<std::string>(reinterpret_cast<const char*>(text));
         again(c, std::move(kept), nullptr, [&](xmlTextReaderPtr r, Handle* h) {
             return xmlReaderNewMemory(r, h->text->data(), static_cast<int>(h->text->size()), url, encoding, options);
         });
     }},
    {"_xmlReaderNewFile", [](Call& c) {
         c.word();
         const std::string path = hostPath(c.chars());
         const char* encoding = c.chars();
         const int options = c.integer();
         again(c, nullptr, nullptr, [&](xmlTextReaderPtr r, Handle*) {
             return xmlReaderNewFile(r, path.c_str(), encoding, options);
         });
     }},
    {"_xmlReaderNewFd", [](Call& c) {
         c.word();
         const int fd = c.integer();
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         again(c, nullptr, nullptr, [&](xmlTextReaderPtr r, Handle*) {
             return xmlReaderNewFd(r, fd, url, encoding, options);
         });
     }},
    {"_xmlReaderNewIO", [](Call& c) {
         c.word();
         std::unique_ptr<GuestIo> io = readerIo(c);
         const char* url = c.chars();
         const char* encoding = c.chars();
         const int options = c.integer();
         again(c, nullptr, std::move(io), [&](xmlTextReaderPtr r, Handle* h) {
             return xmlReaderNewIO(r, readFromGuest, closeGuest, h->io.get(), url, encoding, options);
         });
     }},

    // ---- reading
    {"_xmlTextReaderRead", readOn<xmlTextReaderRead>},
    {"_xmlTextReaderNext", readOn<xmlTextReaderNext>},
    {"_xmlTextReaderNextSibling", readOn<xmlTextReaderNextSibling>},
    {"_xmlTextReaderClose", readOn<xmlTextReaderClose>},
    {"_xmlTextReaderCurrentNode", readersNode<xmlTextReaderCurrentNode>},
    {"_xmlTextReaderCurrentDoc", readersNode<xmlTextReaderCurrentDoc>},
    {"_xmlTextReaderExpand", readersNode<xmlTextReaderExpand>},
    {"_xmlTextReaderPreserve", readersNode<xmlTextReaderPreserve>},
    {"_xmlTextReaderSetErrorHandler", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         if (!h) return;
         GuestIo* io = errorsOf(c, h);
         io->error = c.word();
         io->context = c.word();
         io->structured = 0;
         xmlTextReaderSetErrorHandler(static_cast<xmlTextReaderPtr>(h->host), io->error ? onReaderError : nullptr, io);
     }},
    {"_xmlTextReaderSetStructuredErrorHandler", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         if (!h) return;
         GuestIo* io = errorsOf(c, h);
         io->structured = c.word();
         io->context = c.word();
         io->error = 0;
         xmlTextReaderSetStructuredErrorHandler(static_cast<xmlTextReaderPtr>(h->host),
                                                io->structured ? onStructuredError : nullptr, io);
     }},
    {"_xmlTextReaderGetErrorHandler", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         const uint32_t fn = c.word(), arg = c.word();
         if (!h) return;
         if (c.holds(fn, 4)) c.m().write<uint32_t>(fn, h->errors ? h->errors->error : 0);
         if (c.holds(arg, 4)) c.m().write<uint32_t>(arg, h->errors ? h->errors->context : 0);
     }},
    {"_xmlTextReaderSchemaValidate", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.ret(h ? xmlTextReaderSchemaValidate(static_cast<xmlTextReaderPtr>(h->host), name ? path.c_str() : nullptr) : -1);
     }},
    {"_xmlTextReaderSetSchema", [](Call& c) {
         Handle* h = c.handle(What::Reader);
         Handle* schema = c.handle(What::Schema);
         c.ret(h ? xmlTextReaderSetSchema(static_cast<xmlTextReaderPtr>(h->host),
                                          schema ? static_cast<xmlSchemaPtr>(schema->host) : nullptr)
                 : -1);
     }},
    {"_xmlTextReaderReadInnerXml", readersText<xmlTextReaderReadInnerXml>},
    {"_xmlTextReaderReadOuterXml", readersText<xmlTextReaderReadOuterXml>},
    {"_xmlTextReaderReadString", readersText<xmlTextReaderReadString>},
    {"_xmlTextReaderReadAttributeValue", is<xmlTextReaderReadAttributeValue>},
    {"_xmlTextReaderAttributeCount", is<xmlTextReaderAttributeCount>},
    {"_xmlTextReaderDepth", is<xmlTextReaderDepth>},
    {"_xmlTextReaderHasAttributes", is<xmlTextReaderHasAttributes>},
    {"_xmlTextReaderHasValue", is<xmlTextReaderHasValue>},
    {"_xmlTextReaderIsDefault", is<xmlTextReaderIsDefault>},
    {"_xmlTextReaderIsEmptyElement", is<xmlTextReaderIsEmptyElement>},
    {"_xmlTextReaderNodeType", is<xmlTextReaderNodeType>},
    {"_xmlTextReaderQuoteChar", is<xmlTextReaderQuoteChar>},
    {"_xmlTextReaderReadState", is<xmlTextReaderReadState>},
    {"_xmlTextReaderIsNamespaceDecl", is<xmlTextReaderIsNamespaceDecl>},
    {"_xmlTextReaderConstBaseUri", is<xmlTextReaderConstBaseUri>},
    {"_xmlTextReaderConstLocalName", is<xmlTextReaderConstLocalName>},
    {"_xmlTextReaderConstName", is<xmlTextReaderConstName>},
    {"_xmlTextReaderConstNamespaceUri", is<xmlTextReaderConstNamespaceUri>},
    {"_xmlTextReaderConstPrefix", is<xmlTextReaderConstPrefix>},
    {"_xmlTextReaderConstXmlLang", is<xmlTextReaderConstXmlLang>},
    {"_xmlTextReaderConstString", is<xmlTextReaderConstString>},
    {"_xmlTextReaderConstValue", is<xmlTextReaderConstValue>},
    {"_xmlTextReaderBaseUri", is<xmlTextReaderBaseUri>},
    {"_xmlTextReaderLocalName", is<xmlTextReaderLocalName>},
    {"_xmlTextReaderName", is<xmlTextReaderName>},
    {"_xmlTextReaderNamespaceUri", is<xmlTextReaderNamespaceUri>},
    {"_xmlTextReaderPrefix", is<xmlTextReaderPrefix>},
    {"_xmlTextReaderXmlLang", is<xmlTextReaderXmlLang>},
    {"_xmlTextReaderValue", is<xmlTextReaderValue>},
    {"_xmlTextReaderGetAttributeNo", is<xmlTextReaderGetAttributeNo>},
    {"_xmlTextReaderGetAttribute", is<xmlTextReaderGetAttribute>},
    {"_xmlTextReaderGetAttributeNs", is<xmlTextReaderGetAttributeNs>},
    {"_xmlTextReaderLookupNamespace", is<xmlTextReaderLookupNamespace>},
    {"_xmlTextReaderMoveToAttributeNo", is<xmlTextReaderMoveToAttributeNo>},
    {"_xmlTextReaderMoveToAttribute", is<xmlTextReaderMoveToAttribute>},
    {"_xmlTextReaderMoveToAttributeNs", is<xmlTextReaderMoveToAttributeNs>},
    {"_xmlTextReaderMoveToFirstAttribute", is<xmlTextReaderMoveToFirstAttribute>},
    {"_xmlTextReaderMoveToNextAttribute", is<xmlTextReaderMoveToNextAttribute>},
    {"_xmlTextReaderMoveToElement", is<xmlTextReaderMoveToElement>},
    {"_xmlTextReaderNormalization", is<xmlTextReaderNormalization>},
    {"_xmlTextReaderConstEncoding", is<xmlTextReaderConstEncoding>},
    {"_xmlTextReaderSetParserProp", is<xmlTextReaderSetParserProp>},
    {"_xmlTextReaderGetParserProp", is<xmlTextReaderGetParserProp>},
    {"_xmlTextReaderGetParserLineNumber", is<xmlTextReaderGetParserLineNumber>},
    {"_xmlTextReaderGetParserColumnNumber", is<xmlTextReaderGetParserColumnNumber>},
    {"_xmlTextReaderIsValid", is<xmlTextReaderIsValid>},
    {"_xmlTextReaderConstXmlVersion", is<xmlTextReaderConstXmlVersion>},
    {"_xmlTextReaderStandalone", is<xmlTextReaderStandalone>},
    {"_xmlTextReaderByteConsumed", is<xmlTextReaderByteConsumed>},
    {"_xmlTextReaderLocatorLineNumber", is<xmlTextReaderLocatorLineNumber>},
    {"_xmlTextReaderLocatorBaseURI", is<xmlTextReaderLocatorBaseURI>},

    // ---- writers
    {"_xmlNewTextWriter", [](Call& c) {
         Handle* out = output(c);
         if (!out) return c.ret(0);
         // The output is the writer's from here on, and closed with it.
         Handle* h = c.hold(What::Writer, xmlNewTextWriter(static_cast<xmlOutputBufferPtr>(out->host)));
         if (h) h->inner = out->guest;
     }},
    {"_xmlNewTextWriterFilename", [](Call& c) {
         const std::string path = hostPath(c.chars());
         c.hold(What::Writer, xmlNewTextWriterFilename(path.c_str(), c.integer()));
     }},
    {"_xmlNewTextWriterMemory", [](Call& c) {
         const uint32_t buffer = c.word();
         if (!c.holds(buffer, kBufferSize)) return c.ret(0);
         std::unique_ptr<GuestIo> io = toBuffer(c, buffer);
         xmlOutputBufferPtr out = outputTo(io.get(), nullptr);
         xmlTextWriterPtr writer = out ? xmlNewTextWriter(out) : nullptr;
         if (Handle* h = c.hold(What::Writer, writer)) h->io = std::move(io);
     }},
    {"_xmlFreeTextWriter", [](Call& c) {
         Handle* h = c.handle(What::Writer);
         if (!h) return;
         xmlFreeTextWriter(static_cast<xmlTextWriterPtr>(h->host));
         if (c.b.ended) return;
         if (Handle* out = c.b.handleOf(h->inner, What::Output)) dropOutput(c.b, out);
         c.b.drop(h);
     }},
    {"_xmlTextWriterWriteRawLen", [](Call& c) {
         Handle* h = c.handle(What::Writer);
         const uint32_t at = c.word();
         const int n = c.integer();
         c.ret(h ? xmlTextWriterWriteRawLen(static_cast<xmlTextWriterPtr>(h->host), run(c, at, n), n) : -1);
     }},
    {"_xmlTextWriterWriteBase64", writeBytes<xmlTextWriterWriteBase64>},
    {"_xmlTextWriterWriteBinHex", writeBytes<xmlTextWriterWriteBinHex>},
    {"_xmlTextWriterStartDocument", is<xmlTextWriterStartDocument>},
    {"_xmlTextWriterEndDocument", is<xmlTextWriterEndDocument>},
    {"_xmlTextWriterStartComment", is<xmlTextWriterStartComment>},
    {"_xmlTextWriterEndComment", is<xmlTextWriterEndComment>},
    {"_xmlTextWriterWriteFormatComment", printed<xmlTextWriterWriteComment, false>},
    {"_xmlTextWriterWriteVFormatComment", printed<xmlTextWriterWriteComment, true>},
    {"_xmlTextWriterWriteComment", is<xmlTextWriterWriteComment>},
    {"_xmlTextWriterStartElement", is<xmlTextWriterStartElement>},
    {"_xmlTextWriterStartElementNS", is<xmlTextWriterStartElementNS>},
    {"_xmlTextWriterEndElement", is<xmlTextWriterEndElement>},
    {"_xmlTextWriterFullEndElement", is<xmlTextWriterFullEndElement>},
    {"_xmlTextWriterWriteFormatElement", printed<xmlTextWriterWriteElement, false>},
    {"_xmlTextWriterWriteVFormatElement", printed<xmlTextWriterWriteElement, true>},
    {"_xmlTextWriterWriteElement", is<xmlTextWriterWriteElement>},
    {"_xmlTextWriterWriteFormatElementNS", printed<xmlTextWriterWriteElementNS, false>},
    {"_xmlTextWriterWriteVFormatElementNS", printed<xmlTextWriterWriteElementNS, true>},
    {"_xmlTextWriterWriteElementNS", is<xmlTextWriterWriteElementNS>},
    {"_xmlTextWriterWriteFormatRaw", printed<xmlTextWriterWriteRaw, false>},
    {"_xmlTextWriterWriteVFormatRaw", printed<xmlTextWriterWriteRaw, true>},
    {"_xmlTextWriterWriteRaw", is<xmlTextWriterWriteRaw>},
    {"_xmlTextWriterWriteFormatString", printed<xmlTextWriterWriteString, false>},
    {"_xmlTextWriterWriteVFormatString", printed<xmlTextWriterWriteString, true>},
    {"_xmlTextWriterWriteString", is<xmlTextWriterWriteString>},
    {"_xmlTextWriterStartAttribute", is<xmlTextWriterStartAttribute>},
    {"_xmlTextWriterStartAttributeNS", is<xmlTextWriterStartAttributeNS>},
    {"_xmlTextWriterEndAttribute", is<xmlTextWriterEndAttribute>},
    {"_xmlTextWriterWriteFormatAttribute", printed<xmlTextWriterWriteAttribute, false>},
    {"_xmlTextWriterWriteVFormatAttribute", printed<xmlTextWriterWriteAttribute, true>},
    {"_xmlTextWriterWriteAttribute", is<xmlTextWriterWriteAttribute>},
    {"_xmlTextWriterWriteFormatAttributeNS", printed<xmlTextWriterWriteAttributeNS, false>},
    {"_xmlTextWriterWriteVFormatAttributeNS", printed<xmlTextWriterWriteAttributeNS, true>},
    {"_xmlTextWriterWriteAttributeNS", is<xmlTextWriterWriteAttributeNS>},
    {"_xmlTextWriterStartPI", is<xmlTextWriterStartPI>},
    {"_xmlTextWriterEndPI", is<xmlTextWriterEndPI>},
    {"_xmlTextWriterWriteFormatPI", printed<xmlTextWriterWritePI, false>},
    {"_xmlTextWriterWriteVFormatPI", printed<xmlTextWriterWritePI, true>},
    {"_xmlTextWriterWritePI", is<xmlTextWriterWritePI>},
    {"_xmlTextWriterStartCDATA", is<xmlTextWriterStartCDATA>},
    {"_xmlTextWriterEndCDATA", is<xmlTextWriterEndCDATA>},
    {"_xmlTextWriterWriteFormatCDATA", printed<xmlTextWriterWriteCDATA, false>},
    {"_xmlTextWriterWriteVFormatCDATA", printed<xmlTextWriterWriteCDATA, true>},
    {"_xmlTextWriterWriteCDATA", is<xmlTextWriterWriteCDATA>},
    {"_xmlTextWriterStartDTD", is<xmlTextWriterStartDTD>},
    {"_xmlTextWriterEndDTD", is<xmlTextWriterEndDTD>},
    {"_xmlTextWriterWriteFormatDTD", printed<xmlTextWriterWriteDTD, false>},
    {"_xmlTextWriterWriteVFormatDTD", printed<xmlTextWriterWriteDTD, true>},
    {"_xmlTextWriterWriteDTD", is<xmlTextWriterWriteDTD>},
    {"_xmlTextWriterStartDTDElement", is<xmlTextWriterStartDTDElement>},
    {"_xmlTextWriterEndDTDElement", is<xmlTextWriterEndDTDElement>},
    {"_xmlTextWriterWriteFormatDTDElement", printed<xmlTextWriterWriteDTDElement, false>},
    {"_xmlTextWriterWriteVFormatDTDElement", printed<xmlTextWriterWriteDTDElement, true>},
    {"_xmlTextWriterWriteDTDElement", is<xmlTextWriterWriteDTDElement>},
    {"_xmlTextWriterStartDTDAttlist", is<xmlTextWriterStartDTDAttlist>},
    {"_xmlTextWriterEndDTDAttlist", is<xmlTextWriterEndDTDAttlist>},
    {"_xmlTextWriterWriteFormatDTDAttlist", printed<xmlTextWriterWriteDTDAttlist, false>},
    {"_xmlTextWriterWriteVFormatDTDAttlist", printed<xmlTextWriterWriteDTDAttlist, true>},
    {"_xmlTextWriterWriteDTDAttlist", is<xmlTextWriterWriteDTDAttlist>},
    {"_xmlTextWriterStartDTDEntity", is<xmlTextWriterStartDTDEntity>},
    {"_xmlTextWriterEndDTDEntity", is<xmlTextWriterEndDTDEntity>},
    {"_xmlTextWriterWriteFormatDTDInternalEntity", printed<xmlTextWriterWriteDTDInternalEntity, false>},
    {"_xmlTextWriterWriteVFormatDTDInternalEntity", printed<xmlTextWriterWriteDTDInternalEntity, true>},
    {"_xmlTextWriterWriteDTDInternalEntity", is<xmlTextWriterWriteDTDInternalEntity>},
    {"_xmlTextWriterWriteDTDExternalEntity", is<xmlTextWriterWriteDTDExternalEntity>},
    {"_xmlTextWriterWriteDTDExternalEntityContents", is<xmlTextWriterWriteDTDExternalEntityContents>},
    {"_xmlTextWriterWriteDTDEntity", is<xmlTextWriterWriteDTDEntity>},
    {"_xmlTextWriterWriteDTDNotation", is<xmlTextWriterWriteDTDNotation>},
    {"_xmlTextWriterSetIndent", is<xmlTextWriterSetIndent>},
    {"_xmlTextWriterSetIndentString", is<xmlTextWriterSetIndentString>},
    {"_xmlTextWriterSetQuoteChar", is<xmlTextWriterSetQuoteChar>},
    {"_xmlTextWriterFlush", is<xmlTextWriterFlush>},

    // ---- schemas
    {"_xmlSchemaNewMemParserCtxt", [](Call& c) {
         const uint32_t at = c.word();
         const int n = c.integer();
         if (!c.bytes(at, n)) return c.ret(0);
         auto kept = std::make_unique<std::string>(copyOf(c, at, n));  // it is parsed where it is, later
         xmlSchemaParserCtxtPtr p = xmlSchemaNewMemParserCtxt(kept->data(), n);
         if (Handle* h = c.hold(What::SchemaParser, p)) h->text = std::move(kept);
     }},
    {"_xmlSchemaNewParserCtxt", [](Call& c) {
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.hold(What::SchemaParser, xmlSchemaNewParserCtxt(name ? path.c_str() : nullptr));
     }},
    {"_xmlSchemaNewDocParserCtxt", [](Call& c) {
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.hold(What::SchemaParser, xmlSchemaNewDocParserCtxt(doc));
     }},
    {"_xmlSchemaFreeParserCtxt", letGo<What::SchemaParser, xmlSchemaFreeParserCtxt, xmlSchemaParserCtxtPtr>},
    {"_xmlSchemaSetParserErrors",
     setErrors<What::SchemaParser, xmlSchemaParserCtxtPtr, xmlSchemaSetParserErrors>},
    {"_xmlSchemaSetParserStructuredErrors",
     setStructured<What::SchemaParser, xmlSchemaParserCtxtPtr, xmlSchemaSetParserStructuredErrors>},
    {"_xmlSchemaParse", [](Call& c) {
         Handle* h = c.handle(What::SchemaParser);
         c.hold(What::Schema, h ? xmlSchemaParse(static_cast<xmlSchemaParserCtxtPtr>(h->host)) : nullptr);
     }},
    {"_xmlSchemaFree", letGo<What::Schema, xmlSchemaFree, xmlSchemaPtr>},
    {"_xmlSchemaDump", [](Call& c) {
         const uint32_t handle = c.word();
         Handle* h = c.handle(What::Schema);
         onStream(c, handle, [&](FILE* f) {
             xmlSchemaDump(f, h ? static_cast<xmlSchemaPtr>(h->host) : nullptr);
             return 0;
         });
     }},
    {"_xmlSchemaNewValidCtxt", [](Call& c) {
         Handle* h = c.handle(What::Schema);
         c.hold(What::SchemaValid, xmlSchemaNewValidCtxt(h ? static_cast<xmlSchemaPtr>(h->host) : nullptr));
     }},
    {"_xmlSchemaFreeValidCtxt", letGo<What::SchemaValid, xmlSchemaFreeValidCtxt, xmlSchemaValidCtxtPtr>},
    {"_xmlSchemaSetValidErrors", setErrors<What::SchemaValid, xmlSchemaValidCtxtPtr, xmlSchemaSetValidErrors>},
    {"_xmlSchemaSetValidStructuredErrors",
     setStructured<What::SchemaValid, xmlSchemaValidCtxtPtr, xmlSchemaSetValidStructuredErrors>},
    {"_xmlSchemaSetValidOptions", is<xmlSchemaSetValidOptions>},
    {"_xmlSchemaValidCtxtGetOptions", is<xmlSchemaValidCtxtGetOptions>},
    {"_xmlSchemaIsValid", is<xmlSchemaIsValid>},
    {"_xmlSchemaValidateSetFilename", is<xmlSchemaValidateSetFilename>},
    {"_xmlSchemaValidateDoc", [](Call& c) {
         Handle* h = c.handle(What::SchemaValid);
         auto* v = h ? static_cast<xmlSchemaValidCtxtPtr>(h->host) : nullptr;
         // With this option it adds the attributes a schema has defaults for.
         if (v && (xmlSchemaValidCtxtGetOptions(v) & XML_SCHEMA_VAL_VC_I_CREATE)) c.edit();
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(xmlSchemaValidateDoc(v, doc));
     }},
    {"_xmlSchemaValidateOneElement", [](Call& c) {
         Handle* h = c.handle(What::SchemaValid);
         auto* v = h ? static_cast<xmlSchemaValidCtxtPtr>(h->host) : nullptr;
         if (v && (xmlSchemaValidCtxtGetOptions(v) & XML_SCHEMA_VAL_VC_I_CREATE)) c.edit();
         xmlNodePtr n = c.node();
         c.b.pullTree(n);
         c.b.pullUp(n);
         c.ret(xmlSchemaValidateOneElement(v, n));
     }},
    {"_xmlSchemaValidateFile", [](Call& c) {
         Handle* h = c.handle(What::SchemaValid);
         const char* name = c.chars();
         const std::string path = hostPath(name);
         c.ret(xmlSchemaValidateFile(h ? static_cast<xmlSchemaValidCtxtPtr>(h->host) : nullptr,
                                     name ? path.c_str() : nullptr, c.integer()));
     }},

    // ---- regular expressions
    {"_xmlRegexpCompile", [](Call& c) { c.hold(What::Regexp, xmlRegexpCompile(c.text())); }},
    {"_xmlRegFreeRegexp", letGo<What::Regexp, xmlRegFreeRegexp, xmlRegexpPtr>},
    {"_xmlRegexpExec", is<xmlRegexpExec>},
    {"_xmlRegexpIsDeterminist", is<xmlRegexpIsDeterminist>},

    // ---- inclusion
    {"_xmlXIncludeProcess", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(xmlXIncludeProcess(doc));
     }},
    {"_xmlXIncludeProcessFlags", [](Call& c) {
         c.edit();
         xmlDocPtr doc = c.doc();
         c.b.pullDoc(doc);
         c.ret(xmlXIncludeProcessFlags(doc, c.integer()));
     }},
};

}  // namespace

}  // namespace ios32
