// Part of core/src/bridge/xml_bridge.mm: nanohttp.h and nanoftp.h, the clients
// libxml2 reads a server's documents with.
//
// Every one of these may wait for a server, so the guest's other threads run
// meanwhile: what a call works on is read before, and what it answers written
// after. A connection is the guest's by an address and has no words to show. A
// descriptor is the same number on both sides.

namespace ios32 {

namespace {

// The session has the process's proxies set. They are libxml2's one of each.
void proxied(Call& c) { c.b.proxies_set = true; }

template <class F>
auto waiting(Call& c, F&& f) {
    c.op->away();
    auto got = f();
    c.op->back();
    return got;
}
// A string another thread may write over while a server is waited for.
struct Kept {
    std::string text;
    bool given = false;
    explicit Kept(const char* s) : text(s ? s : ""), given(s) {}
    const char* get() const { return given ? text.c_str() : nullptr; }
};
// "-" is the standard output, and no name of a file.
Kept fileName(const char* name) { return Kept(name && strcmp(name, "-") ? hostPath(name).c_str() : name); }

void* connection(Call& c, What what) { return hostOf<void*>(c.handle(what)); }

// Into a block of its own: the guest's memory is its other threads' meanwhile.
template <What what, int (*read)(void*, void*, int)>
void readConnection(Call& c) {
    void* from = connection(c, what);
    const uint32_t to = c.word();
    const int n = c.integer();
    if (!from || !c.bytes(to, n)) return c.ret(-1);
    std::vector<char> bytes(static_cast<size_t>(n) + 1);
    const int got = waiting(c, [&] { return read(from, bytes.data(), n); });
    if (got > 0 && !c.b.ended) memcpy(c.m().host(to), bytes.data(), static_cast<size_t>(got));
    c.ret(got);
}

// ---- HTTP

// The strings an answer to a request comes with: the guest's to free, and null
// from the start where it has a place for one.
void giveString(Call& c, uint32_t place, char* text) {
    if (c.holds(place, 4)) c.give(BAD_CAST text, place);
    else if (text) xmlFree(text);
}
template <bool redirected>
void httpOpen(Call& c) {
    const Kept url(c.chars());
    const uint32_t type_at = c.word(), redirect_at = redirected ? c.word() : 0;
    char *type = nullptr, *redirect = nullptr;
    void* got = waiting(c, [&] { return xmlNanoHTTPOpenRedir(url.get(), &type, &redirect); });
    if (c.b.ended) return;
    c.hold(What::Http, got);
    giveString(c, type_at, type);
    giveString(c, redirect_at, redirect);
}
template <bool redirected>
void httpMethod(Call& c) {
    const Kept url(c.chars()), method(c.chars());
    const uint32_t input = c.word(), type_at = c.word(), redirect_at = redirected ? c.word() : 0;
    const Kept headers(c.chars());
    const int n = c.integer();
    const char* bytes = c.bytes(input, n);
    const std::string body = bytes ? std::string(bytes, static_cast<size_t>(n)) : std::string();
    char *type = nullptr, *redirect = nullptr;
    void* got = waiting(c, [&] {
        return xmlNanoHTTPMethodRedir(url.get(), method.get(), bytes ? body.c_str() : nullptr, &type, &redirect,
                                      headers.get(), static_cast<int>(body.size()));
    });
    if (c.b.ended) return;
    c.hold(What::Http, got);
    giveString(c, type_at, type);
    giveString(c, redirect_at, redirect);
}

// ---- FTP

struct FtpAsk {
    XmlState* b;
    uint32_t fn, data;
};
void onListed(void* p, const char* name, const char* attributes, const char* owner, const char* group,
              unsigned long size, int links, int year, const char* month, int day, int hour, int minute) {
    Home home;
    const auto* ask = static_cast<FtpAsk*>(p);
    if (ask->b->ended || !t_op) return;
    uint32_t texts[5];
    const char* const from[5] = {name, attributes, owner, group, month};
    for (int i = 0; i < 5; ++i) texts[i] = ask->b->guestText(BAD_CAST from[i]);
    ask->b->enter(ask->fn, {ask->data, texts[0], texts[1], texts[2], texts[3], static_cast<uint32_t>(size),
                            static_cast<uint32_t>(links), static_cast<uint32_t>(year), texts[4],
                            static_cast<uint32_t>(day), static_cast<uint32_t>(hour), static_cast<uint32_t>(minute)});
    if (ask->b->ended) return;
    for (uint32_t at : texts)
        if (at) ask->b->heap.free(at);
}
void onData(void* p, const char* bytes, int n) {
    Home home;
    const auto* ask = static_cast<FtpAsk*>(p);
    if (ask->b->ended || !t_op) return;
    const uint32_t at = n > 0 ? ask->b->guestText(bytes, static_cast<size_t>(n)) : 0;
    ask->b->enter(ask->fn, {ask->data, at, static_cast<uint32_t>(n)});
    if (at && !ask->b->ended) ask->b->heap.free(at);
}

template <int (*fn)(void*)>
void ftpAsk(Call& c) {
    void* ftp = connection(c, What::Ftp);
    c.ret(waiting(c, [&] { return fn(ftp); }));
}
template <int (*fn)(void*, const char*)>
void ftpNamed(Call& c) {
    void* ftp = connection(c, What::Ftp);
    const Kept name(c.chars());
    c.ret(waiting(c, [&] { return fn(ftp, name.get()); }));
}
// `name` is null for all there is.
template <class Callback, int (*fn)(void*, Callback, void*, const char*), Callback hook>
void ftpTold(Call& c) {
    void* ftp = connection(c, What::Ftp);
    FtpAsk ask{&c.b, c.word(), c.word()};
    const Kept name(c.chars());
    c.ret(waiting(c, [&] { return fn(ftp, ask.fn ? hook : nullptr, &ask, name.get()); }));
}
template <void* (*open)(const char*)>
void ftpOpen(Call& c) {
    const Kept url(c.chars());
    c.hold(What::Ftp, waiting(c, [&] { return open(url.get()); }));
}

const Entry kNetEntries[] = {
    // ---- HTTP
    {"_xmlNanoHTTPInit", is<xmlNanoHTTPInit>},
    {"_xmlNanoHTTPCleanup", is<xmlNanoHTTPCleanup>},
    {"_xmlNanoHTTPScanProxy", [](Call& c) {
         proxied(c);
         xmlNanoHTTPScanProxy(c.chars());
     }},
    {"_xmlNanoHTTPFetch", [](Call& c) {
         const Kept url(c.chars()), to = fileName(c.chars());
         const uint32_t type_at = c.word();
         char* type = nullptr;
         c.ret(waiting(c, [&] { return xmlNanoHTTPFetch(url.get(), to.get(), &type); }));
         if (!c.b.ended) giveString(c, type_at, type);
     }},
    {"_xmlNanoHTTPOpen", httpOpen<false>},
    {"_xmlNanoHTTPOpenRedir", httpOpen<true>},
    {"_xmlNanoHTTPMethod", httpMethod<false>},
    {"_xmlNanoHTTPMethodRedir", httpMethod<true>},
    {"_xmlNanoHTTPReturnCode", [](Call& c) { c.ret(xmlNanoHTTPReturnCode(connection(c, What::Http))); }},
    {"_xmlNanoHTTPContentLength", [](Call& c) { c.ret(xmlNanoHTTPContentLength(connection(c, What::Http))); }},
    {"_xmlNanoHTTPAuthHeader", [](Call& c) { answerWith(c, xmlNanoHTTPAuthHeader(connection(c, What::Http))); }},
    {"_xmlNanoHTTPRedir", [](Call& c) { answerWith(c, xmlNanoHTTPRedir(connection(c, What::Http))); }},
    {"_xmlNanoHTTPEncoding", [](Call& c) { answerWith(c, xmlNanoHTTPEncoding(connection(c, What::Http))); }},
    {"_xmlNanoHTTPMimeType", [](Call& c) { answerWith(c, xmlNanoHTTPMimeType(connection(c, What::Http))); }},
    {"_xmlNanoHTTPRead", readConnection<What::Http, xmlNanoHTTPRead>},
    {"_xmlNanoHTTPSave", [](Call& c) {
         Handle* h = c.handle(What::Http);
         const Kept to = fileName(c.chars());
         if (!h || !to.given) return c.ret(-1);
         // Which closes it as well.
         void* http = h->host;
         c.b.drop(h);
         c.ret(waiting(c, [&] { return xmlNanoHTTPSave(http, to.get()); }));
     }},
    {"_xmlNanoHTTPClose", letGo<What::Http, xmlNanoHTTPClose, void*>},

    // ---- FTP
    {"_xmlNanoFTPInit", is<xmlNanoFTPInit>},
    {"_xmlNanoFTPCleanup", is<xmlNanoFTPCleanup>},
    {"_xmlNanoFTPScanProxy", [](Call& c) {
         proxied(c);
         xmlNanoFTPScanProxy(c.chars());
     }},
    {"_xmlNanoFTPProxy", [](Call& c) {
         proxied(c);
         const char* host = c.chars();
         const int port = c.integer();
         const char *user = c.chars(), *password = c.chars();
         xmlNanoFTPProxy(host, port, user, password, c.integer());
     }},
    {"_xmlNanoFTPNewCtxt", [](Call& c) { c.hold(What::Ftp, xmlNanoFTPNewCtxt(c.chars())); }},
    {"_xmlNanoFTPFreeCtxt", letGo<What::Ftp, xmlNanoFTPFreeCtxt, void*>},
    {"_xmlNanoFTPConnectTo", [](Call& c) {
         const Kept server(c.chars());
         const int port = c.integer();
         c.hold(What::Ftp, waiting(c, [&] { return xmlNanoFTPConnectTo(server.get(), port); }));
     }},
    {"_xmlNanoFTPOpen", ftpOpen<xmlNanoFTPOpen>},
    {"_xmlNanoFTPConnect", ftpAsk<xmlNanoFTPConnect>},
    {"_xmlNanoFTPClose", [](Call& c) {
         Handle* h = c.handle(What::Ftp);
         if (!h) return c.ret(-1);
         void* ftp = h->host;
         c.b.drop(h);
         c.ret(waiting(c, [&] { return xmlNanoFTPClose(ftp); }));
     }},
    {"_xmlNanoFTPQuit", ftpAsk<xmlNanoFTPQuit>},
    {"_xmlNanoFTPUpdateURL", ftpNamed<xmlNanoFTPUpdateURL>},
    {"_xmlNanoFTPGetResponse", ftpAsk<xmlNanoFTPGetResponse>},
    {"_xmlNanoFTPCheckResponse", ftpAsk<xmlNanoFTPCheckResponse>},
    {"_xmlNanoFTPCwd", ftpNamed<xmlNanoFTPCwd>},
    {"_xmlNanoFTPDele", ftpNamed<xmlNanoFTPDele>},
    {"_xmlNanoFTPGetConnection", ftpAsk<xmlNanoFTPGetConnection>},
    {"_xmlNanoFTPCloseConnection", ftpAsk<xmlNanoFTPCloseConnection>},
    {"_xmlNanoFTPList", ftpTold<ftpListCallback, xmlNanoFTPList, onListed>},
    {"_xmlNanoFTPGetSocket", ftpNamed<xmlNanoFTPGetSocket>},
    {"_xmlNanoFTPGet", ftpTold<ftpDataCallback, xmlNanoFTPGet, onData>},
    {"_xmlNanoFTPRead", readConnection<What::Ftp, xmlNanoFTPRead>},
};

}  // namespace

}  // namespace ios32
