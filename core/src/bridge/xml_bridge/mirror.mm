// Part of core/src/bridge/xml_bridge.mm: the mirror of the host's trees in guest memory: its places, its strings, and what crosses each way.

namespace ios32 {

namespace {

// ---- how the two trees are kept the same
//
// After a call the mirror says what the host's tree says: a struct the call
// reached for the first time is given a place and written, with everything it
// links to, and one the call may have changed is written again, word by word
// where a word is new. The host's side is known: a call that edits reads what
// it is about to change first (`touch`), so nothing else is looked at, and a
// document of ten thousand nodes costs a new child no more than one of ten.
//
// Before a call the host's tree says what the mirror says. The guest does not
// tell when it writes, so what it wrote is found by comparing a mirror with
// the copy of what was last written to it: the structs a call reads, for the
// calls that read a few -- a node, its attributes, its ancestors -- and all of
// them for the ones that walk a document. A word that differs is carried over
// as the field it is: a link to the host's struct behind it, a string copied
// into the host's heap.
//
// The invariant between calls is therefore: host == shadow, and mirror ==
// shadow wherever the guest has not written since.

constexpr uint32_t kSlabBytes = 16384;
constexpr uint32_t kSmallPlace = 64, kLargePlace = 128;

bool isLarge(Kind k) {
    return k != Kind::Node && k != Kind::Attr && k != Kind::Ns;
}

Slot* XmlState::slotAt(uint32_t guest) const {
    if (!guest) return nullptr;
    if (const auto& page = pages[guest >> 24]) {
        if (const uint32_t n = (*page)[(guest >> 14) & 1023]) {
            Slab& s = *slabs[n - 1];
            const uint32_t at = guest - s.base;
            const uint32_t i = at / s.stride;
            return at % s.stride == 0 && i && i < s.used ? &s.slots[i] : nullptr;
        }
    }
    if (auto it = adopted.find(guest); it != adopted.end()) return &it->second->slots[0];
    return nullptr;
}

bool isPredefined(const void* host) {
    return typeOf(host) == XML_ENTITY_DECL &&
           static_cast<const xmlEntity*>(host)->etype == XML_INTERNAL_PREDEFINED_ENTITY;
}

Slot* XmlState::slotOf(const void* host) const {
    if (!host) return nullptr;
    if (typeOf(host) == XML_NAMESPACE_DECL)
        return static_cast<Slot*>(static_cast<const xmlNs*>(host)->_private);
    // The five entities every document has are structs of the library's own,
    // one for the whole process, and are not written to.
    if (isPredefined(host)) {
        auto it = statics.find(host);
        return it == statics.end() ? nullptr : it->second;
    }
    return static_cast<Slot*>(static_cast<const xmlNode*>(host)->_private);
}

void XmlState::setSlotOf(void* host, Slot* s) {
    if (typeOf(host) == XML_NAMESPACE_DECL) static_cast<xmlNs*>(host)->_private = s;
    else if (isPredefined(host)) statics[host] = s;
    else static_cast<xmlNode*>(host)->_private = s;
}

Slab* XmlState::newSlab(uint32_t base, uint32_t stride, uint32_t count, uint32_t texts_each) {
    auto slab = std::make_unique<Slab>();
    slab->base = base;
    slab->stride = stride;
    slab->count = count;
    slab->texts_each = texts_each;
    slab->shadow.assign(static_cast<size_t>(stride) * count / 4, 0);
    slab->texts.resize(static_cast<size_t>(texts_each) * count);
    slab->slots.resize(count);
    for (uint32_t i = 0; i < count; ++i) {
        slab->slots[i].slab = slab.get();
        slab->slots[i].guest = base + i * stride;
    }
    slabs.push_back(std::move(slab));
    return slabs.back().get();
}

Slot* XmlState::take(bool large) {
    std::deque<Slot*>& spare = large ? spare_large : spare_small;
    const uint32_t stride = large ? kLargePlace : kSmallPlace;
    Slab*& open = large ? open_large : open_small;
    Slot* s = nullptr;
    // A place is handed out again only when there is a slab's worth of them
    // waiting, and the one that has waited longest first: a guest that still
    // reads a node it freed read, on the device, what malloc had not yet
    // given to anybody else.
    if ((!open || open->used == open->count) && spare.size() < 256) {
        const uint32_t base = heap.memalign(kSlabBytes, kSlabBytes);
        if (base) {
            open = newSlab(base, stride, kSlabBytes / stride, large ? 6 : 2);
            open->used = 1;  // see Slab: the first is never used
            memset(memory().host(base), 0, kSlabBytes);
            auto& page = pages[base >> 24];
            if (!page) page = std::make_unique<std::array<uint32_t, 1024>>();
            (*page)[(base >> 14) & 1023] = static_cast<uint32_t>(slabs.size());
        }
    }
    if (open && open->used < open->count) {
        s = &open->slots[open->used++];
    } else if (!spare.empty()) {
        s = spare.front();
        spare.pop_front();
        memset(shadowOf(*s), 0, stride);
        memset(memory().host(s->guest), 0, stride);
    }
    if (s) ++live;
    return s;
}

Slot* XmlState::mirror(const void* host) {
    if (!host) return nullptr;
    if (Slot* s = slotOf(host)) return s;
    const Kind kind = kindOf(host);
    Slot* s = take(isLarge(kind));
    if (!s) {
        static std::atomic<bool> said{false};
        if (!said.exchange(true)) NSLog(@"ios32: no room in the guest's heap for a libxml2 node");
        return nullptr;
    }
    s->host = const_cast<void*>(host);
    s->kind = kind;
    s->mark = operation;  // it is written whole below, so no edit has to say it was touched
    setSlotOf(s->host, s);
    keepTurn();
    if (kind == Kind::Doc) {
        auto rec = std::make_unique<DocRec>();
        rec->host = static_cast<xmlDocPtr>(s->host);
        docs[s] = std::move(rec);
    }
    queue.push_back(s);
    return s;
}

// Whether an address is of a string in the guest's copy of a dictionary, or of
// one it is over.
bool XmlState::dictOwns(const DictRec* rec, uint32_t guest) const {
    for (; rec; rec = rec->parent)
        for (uint32_t b : rec->blocks)
            if (guest > b && guest < b + heap.blockSize(b)) return true;
    return false;
}

// A word for a pointer the guest can only pass back or compare with null.
uint32_t XmlState::token(const void* host) {
    if (!host) return 0;
    uint32_t& at = tokens[host];
    if (!at) at = heap.alloc(16);
    return at;
}

// ---- strings

uint32_t XmlState::guestText(const void* text, size_t n) {
    const uint32_t at = heap.alloc(static_cast<uint32_t>(n) + 1);
    if (!at) return 0;
    uint8_t* to = memory().host(at);
    memcpy(to, text, n);
    to[n] = 0;
    return at;
}

// The guest's string, where it is: libxml2 copies what it keeps, and guest
// memory does not move. Null for null, and for an address that has no end of
// a string in mapped memory after it.
const xmlChar* XmlState::textAt(uint32_t guest) const {
    if (!guest) return nullptr;
    GuestMemory& m = memory();
    const uint64_t end = m.regionEnd(guest);
    if (end <= guest) return nullptr;
    const uint8_t* at = m.host(guest);
    return memchr(at, 0, static_cast<size_t>(end - guest)) ? at : nullptr;
}

DictRec* XmlState::dictOf(xmlDictPtr dict) {
    if (!dict) return nullptr;
    auto& rec = dicts[dict];
    if (!rec) {
        rec = std::make_unique<DictRec>();
        rec->host = dict;
        // Held for as long as the record is, so that an address in its table
        // is never another string's.
        xmlDictReference(dict);
    }
    return rec.get();
}

void XmlState::holdDict(DictRec*& where, xmlDictPtr dict) {
    if ((where ? where->host : nullptr) == dict) return;
    DictRec* now = dictOf(dict);
    if (now) ++now->holders;
    dropDict(where);
    where = now;
}

void XmlState::dropDict(DictRec*& where) {
    DictRec* rec = where;
    where = nullptr;
    if (!rec || --rec->holders) return;
    if (!ended) {
        for (uint32_t b : rec->blocks) heap.free(b);
        drop(handleOf(rec->handle, What::Dict));
    }
    dropDict(rec->parent);
    xmlDictFree(rec->host);
    dicts.erase(rec->host);
}

uint32_t XmlState::dictHandle(DictRec* dict) {
    if (!dict) return 0;
    if (!dict->handle)
        if (Handle* h = keep(What::Dict, dict->host)) dict->handle = h->guest;
    return dict->handle;
}

// The one guest copy of a string in a dictionary, or 0 for a string that is in
// none of its pools.
uint32_t XmlState::dictText(DictRec& dict, const xmlChar* text) {
    auto it = dict.at.find(text);
    if (it != dict.at.end()) return it->second;
    if (dict.parent)
        if (const uint32_t at = dictText(*dict.parent, text)) return at;
    if (xmlDictOwns(dict.host, text) != 1) return 0;
    const uint32_t n = static_cast<uint32_t>(strlen(reinterpret_cast<const char*>(text))) + 1;
    if (dict.room < n) {
        // Past the first sixteen bytes of its block, so that no string has
        // the block's own address: see Slab.
        const uint32_t size = std::max<uint32_t>(dict.blocks.empty() ? 1024 : 8192, n + 16);
        const uint32_t block = heap.alloc(size);
        if (!block) return 0;
        dict.blocks.push_back(block);
        dict.next = block + 16;
        dict.room = size - 16;
    }
    const uint32_t at = dict.next;
    memcpy(memory().host(at), text, n);
    dict.next += n;
    dict.room -= n;
    dict.at.emplace(text, at);
    return at;
}

// The names of the nodes that have no name of their own. libxml2 compares
// these by address -- a text whose name is xmlStringTextNoenc is written out
// with nothing escaped -- so the guest is given variables for them and either
// side's stands for the other's.
uint32_t XmlState::staticText(const xmlChar* text) const {
    return text == xmlStringText ? text_text : text == xmlStringTextNoenc ? text_noenc
           : text == xmlStringComment ? text_comment : 0;
}
const xmlChar* XmlState::staticHost(uint32_t guest) const {
    return !guest ? nullptr : guest == text_text ? xmlStringText : guest == text_noenc ? xmlStringTextNoenc
           : guest == text_comment ? xmlStringComment : nullptr;
}

void XmlState::dropText(Text& t) {
    if (t.block && !ended) heap.free(t.guest);
    t = Text();
}

// The guest's address for a host string: the same one while the string is.
uint32_t XmlState::showText(Text& t, const xmlChar* text, DictRec* dict) {
    if (!text) {
        dropText(t);
        return 0;
    }
    if (t.host == text && t.shared) return t.guest;
    const size_t n = strlen(reinterpret_cast<const char*>(text));
    // Compared by what it says and not by where it is: libxml2 grows a text in
    // place, and an address freed is an address given out again.
    if (t.block && t.size == n && !memcmp(memory().host(t.guest), text, n + 1)) {
        t.host = text;
        return t.guest;
    }
    uint32_t at = staticText(text);
    if (!at && dict) at = dictText(*dict, text);
    const bool shared = at != 0;
    if (!at) at = guestText(text, n);
    dropText(t);
    t.host = text;
    t.guest = at;
    t.size = static_cast<uint32_t>(n);
    t.block = !shared && at;
    t.shared = shared;
    return at;
}

// ---- from the host to the guest

// The number of links that name a place is kept with every word that is one,
// so that freeing a struct says at once whether another still points at it.
void XmlState::linkTo(uint32_t was, uint32_t now) {
    if (Slot* s = was ? slotAt(was) : nullptr; s && s->refs) --s->refs;
    if (Slot* s = now ? slotAt(now) : nullptr) ++s->refs;
}

// Whether a node's field holds what its name says; see hasProperties.
bool applies(const Layout& layout, const void* host, const Field& f) {
    if (layout.fields != kNodeFields || f.at < 40 || f.at > 48) return true;
    return hasProperties(typeOf(host)) ? f.at != 40 : f.at == 40;
}

// An element's content model and an attribute's enumeration, for a guest that
// walks a DTD: copies that belong to the declaration's mirror. A declared
// model's first part says it is by a parent that is no address.
uint32_t showContent(XmlState& b, const xmlElementContent* c, uint32_t parent, std::vector<uint32_t>& blocks) {
    auto text = [&](const xmlChar* t) {
        const uint32_t g = b.guestText(t);
        if (g) blocks.push_back(g);
        return g;
    };
    const auto* const declared = reinterpret_cast<const xmlElementContent*>(1);
    uint32_t first = 0, last = 0;
    // A list of many is each in the second half of the one before.
    for (; c; c = c->c2) {
        const uint32_t at = b.heap.alloc(28);
        if (!at) break;
        blocks.push_back(at);
        const uint32_t words[7] = {static_cast<uint32_t>(c->type), static_cast<uint32_t>(c->ocur), text(c->name),
                                   showContent(b, c->c1, at, blocks), 0,
                                   last ? last : parent ? parent : c->parent == declared ? 1u : 0u, text(c->prefix)};
        memcpy(b.memory().host(at), words, sizeof words);
        if (last) b.memory().write<uint32_t>(last + 16, at);
        else first = at;
        last = at;
    }
    return first;
}
uint32_t showValues(XmlState& b, const xmlEnumeration* e, std::vector<uint32_t>& blocks) {
    uint32_t first = 0, last = 0;
    for (; e; e = e->next) {
        const uint32_t at = b.heap.alloc(8);
        if (!at) break;
        blocks.push_back(at);
        const uint32_t name = b.guestText(e->name);
        if (name) blocks.push_back(name);
        const uint32_t words[2] = {0, name};
        memcpy(b.memory().host(at), words, sizeof words);
        if (last) b.memory().write<uint32_t>(last, at);
        else first = at;
        last = at;
    }
    return first;
}

void XmlState::show(const Image& im) {
    uint8_t* mirror_at = memory().host(im.guest);
    const auto* host = static_cast<const uint8_t*>(im.host);
    for (uint32_t i = 0; i < im.layout.count; ++i) {
        const Field& f = im.layout.fields[i];
        const uint8_t* from = host + f.host;
        uint32_t& was = im.shadow[f.at / 4];
        uint32_t now = 0;
        switch (f.as) {
            case As::Int:
                memcpy(&now, from, 4);
                break;
            case As::Long: {
                long v;
                memcpy(&v, from, sizeof v);
                now = static_cast<uint32_t>(v);
                break;
            }
            case As::Link: {
                if (!applies(im.layout, im.host, f)) break;
                const void* to;
                memcpy(&to, from, sizeof to);
                now = guestOf(to);
                break;
            }
            case As::Text: {
                const xmlChar* text;
                memcpy(&text, from, sizeof text);
                if (!applies(im.layout, im.host, f)) text = nullptr;
                now = showText(im.texts[f.text], text, im.dict);
                break;
            }
            case As::Table: {
                const void* to;
                memcpy(&to, from, sizeof to);
                now = token(to);
                break;
            }
            case As::Dict: {
                xmlDictPtr dict;
                memcpy(&dict, from, sizeof dict);
                now = dictHandle(dictOf(dict));
                break;
            }
            case As::Content:
            case As::Values: {
                // Written once: a declaration's do not change after it is made.
                const void* to;
                memcpy(&to, from, sizeof to);
                if (was || !to) { now = was; break; }
                std::vector<uint32_t>& blocks = extras[slotAt(im.guest)];
                now = f.as == As::Content ? showContent(*this, static_cast<const xmlElementContent*>(to), 0, blocks)
                                          : showValues(*this, static_cast<const xmlEnumeration*>(to), blocks);
                break;
            }
        }
        if (now == was) continue;
        if (f.as == As::Link) linkTo(was, now);
        was = now;
        memcpy(mirror_at + f.at, &now, 4);
    }
}

void XmlState::countDoc(Slot& s, DocRec* rec) {
    if (s.doc == rec) return;
    if (s.doc) {
        --s.doc->live;
        (s.before ? s.before->after : s.doc->first) = s.after;
        if (s.after) s.after->before = s.before;
    }
    s.doc = rec;
    s.before = nullptr;
    s.after = rec ? rec->first : nullptr;
    if (!rec) return;
    if (s.after) s.after->before = &s;
    rec->first = &s;
    ++rec->live;
}

void XmlState::show(Slot& s) {
    // Whose dictionary its strings may be in, before they are asked about.
    xmlDocPtr doc = nullptr;
    if (s.kind == Kind::Doc) doc = static_cast<xmlDocPtr>(s.host);
    else if (s.kind != Kind::Ns) doc = static_cast<const xmlNode*>(s.host)->doc;
    if (doc) {
        Slot* d = mirror(doc);
        DocRec* rec = d ? docs[d].get() : nullptr;
        if (rec) holdDict(rec->dict, doc->dict);
        countDoc(s, rec);
    } else {
        countDoc(s, nullptr);
    }
    show(imageOf(s));
}

// ---- from the guest to the host

// Whether the host's struct frees this string itself, which is whether a
// string put in its place has to.
bool ownsText(const Image& im, const Field& f, const xmlChar* text) {
    if (text == xmlStringText || text == xmlStringTextNoenc || text == xmlStringComment) return false;
    if (im.layout.fields == kNodeFields && f.text == 1) {
        auto* n = static_cast<const xmlNode*>(im.host);
        // A reference names its entity's content, and a short text is inside
        // the node.
        if (n->type == XML_ENTITY_REF_NODE || text == reinterpret_cast<const xmlChar*>(&n->properties)) return false;
    }
    return !(im.dict && xmlDictOwns(im.dict->host, text) == 1);
}

void XmlState::replaceText(const Image& im, const Field& f, uint32_t word) {
    auto** at = reinterpret_cast<const xmlChar**>(static_cast<uint8_t*>(im.host) + f.host);
    const xmlChar* old = *at;
    const xmlChar* fixed = staticHost(word);
    const xmlChar* given = fixed ? fixed : textAt(word);
    const xmlChar* fresh = fixed ? fixed : given ? xmlStrdup(given) : nullptr;
    Text& t = im.texts[f.text];
    if (old && ownsText(im, f, old)) xmlFree(const_cast<xmlChar*>(old));
    *at = fresh;
    // The string that was there is the guest's now: it freed it, or took it
    // for something else. The one it put there is the struct's.
    t = Text();
    t.host = fresh;
    t.guest = word;
    t.size = fresh ? static_cast<uint32_t>(strlen(reinterpret_cast<const char*>(fresh))) : 0;
    t.block = word && !fixed;
    t.shared = fixed != nullptr;
}

void XmlState::retype(const Image& im, uint32_t type) {
    auto* n = static_cast<xmlNode*>(im.host);
    if (im.layout.fields == kDocFields) {
        if (type == XML_DOCUMENT_NODE || type == XML_HTML_DOCUMENT_NODE) n->type = static_cast<xmlElementType>(type);
        return;
    }
    switch (type) {
        case XML_ELEMENT_NODE: case XML_TEXT_NODE: case XML_CDATA_SECTION_NODE: case XML_ENTITY_REF_NODE:
        case XML_PI_NODE: case XML_COMMENT_NODE: case XML_DOCUMENT_FRAG_NODE: case XML_XINCLUDE_START:
        case XML_XINCLUDE_END:
            break;
        default: return;  // a struct of another shape: not what this one can become
    }
    // Out of the node before its place is an attribute list's.
    if (n->content && n->content == reinterpret_cast<xmlChar*>(&n->properties)) n->content = xmlStrdup(n->content);
    if (!hasProperties(n->type)) {
        n->properties = nullptr;
        n->nsDef = nullptr;
    } else if (!hasProperties(static_cast<int>(type))) {
        n->content = nullptr;
    }
    n->type = static_cast<xmlElementType>(type);
}

// A node put into another document by hand. The strings it has from the old
// one's dictionary are its own from then on, because the new one would free
// them.
void XmlState::moveToDoc(Slot& s, Slot* doc) {
    DocRec* rec = doc ? docs[doc].get() : nullptr;
    if (rec == s.doc) return;
    DictRec* old = s.doc ? s.doc->dict : nullptr;
    if (old && (!rec || rec->dict != old)) {
        const Layout& l = layoutOf(s.kind);
        for (uint32_t i = 0; i < l.count; ++i) {
            const Field& f = l.fields[i];
            if (f.as != As::Text || !applies(l, s.host, f)) continue;
            auto** at = reinterpret_cast<const xmlChar**>(static_cast<uint8_t*>(s.host) + f.host);
            if (*at && xmlDictOwns(old->host, *at) == 1) *at = xmlStrdup(*at);
        }
        touched.push_back(&s);  // its strings are elsewhere now
    }
    countDoc(s, rec);
}

// What the guest wrote in one struct since it was last written here.
void XmlState::read(const Image& im) {
    uint32_t now[kCtxtSize / 4];
    memcpy(now, memory().host(im.guest), im.layout.bytes);
    if (!memcmp(now, im.shadow, im.layout.bytes)) return;
    auto* host = static_cast<uint8_t*>(im.host);
    const bool ctxt = im.layout.bytes == kCtxtSize;
    uint32_t was[kCtxtSize / 4];
    memcpy(was, im.shadow, im.layout.bytes);
    // First, so that a struct that links back to this one finds it read.
    memcpy(im.shadow, now, im.layout.bytes);
    for (uint32_t i = 0; i < im.layout.count; ++i) {
        const Field& f = im.layout.fields[i];
        const uint32_t w = now[f.at / 4], o = was[f.at / 4];
        if (w == o) continue;
        if (!f.writable || !applies(im.layout, im.host, f)) {
            // Not the guest's to say, or the place of something else.
            if (f.as == As::Link) im.shadow[f.at / 4] = o;
            continue;
        }
        uint8_t* to = host + f.host;
        switch (f.as) {
            case As::Int:
                if (f.at == 4 && !ctxt) retype(im, w);
                else memcpy(to, &w, 4);
                break;
            case As::Long: case As::Table: case As::Dict: case As::Content: case As::Values:
                break;
            case As::Text:
                replaceText(im, f, w);
                break;
            case As::Link: {
                Slot* s = find(w, f.kinds);
                void* p = s ? s->host : nullptr;
                if (!p && w) {
                    // A struct that is freed or none of ours. Null on the
                    // host, and remembered as a word the guest did not write:
                    // the place may be a new struct's by the next look.
                    linkTo(o, 0);
                    im.shadow[f.at / 4] = ~w;
                } else {
                    linkTo(o, w);
                }
                if (f.kinds == kDocOnly && !ctxt && f.at == 32 && im.layout.fields != kDocFields)
                    moveToDoc(*slotAt(im.guest), s && s->host ? s : nullptr);
                memcpy(to, &p, sizeof p);
                break;
            }
        }
    }
}

// A struct the guest made itself, out of its own malloc: an xmlNs it filled
// in, a node it copied by hand. It is given a host's twin of its own, and is
// one with the rest from then on; libxml2's free of the twin frees it.
Slot* XmlState::adopt(uint32_t guest, uint32_t kinds) {
    GuestMemory& m = memory();
    if ((guest & 3) || m.regionEnd(guest) < static_cast<uint64_t>(guest) + 24) return nullptr;
    const uint32_t type = m.read<uint32_t>(guest + 4);
    Kind kind = Kind::Free;
    size_t size = 0;
    if (type == XML_NAMESPACE_DECL && (kinds & kNsOnly)) kind = Kind::Ns, size = sizeof(xmlNs);
    else if (type == XML_ATTRIBUTE_NODE && (kinds & kAttrOnly)) kind = Kind::Attr, size = sizeof(xmlAttr);
    else if (type == XML_ENTITY_DECL && (kinds & kEntityOnly)) kind = Kind::Entity, size = sizeof(xmlEntity);
    else if ((kinds & bitOf(Kind::Node)) &&
             (type == XML_ELEMENT_NODE || type == XML_TEXT_NODE || type == XML_CDATA_SECTION_NODE ||
              type == XML_PI_NODE || type == XML_COMMENT_NODE || type == XML_DOCUMENT_FRAG_NODE))
        kind = Kind::Node, size = sizeof(xmlNode);
    if (kind == Kind::Free) return nullptr;
    const Layout& l = layoutOf(kind);
    if (m.regionEnd(guest) < static_cast<uint64_t>(guest) + l.bytes) return nullptr;
    auto* host = static_cast<xmlNode*>(xmlMalloc(size));
    if (!host) return nullptr;
    memset(host, 0, size);
    host->type = static_cast<xmlElementType>(type);
    if (kind == Kind::Entity) reinterpret_cast<xmlEntity*>(host)->etype =
        static_cast<xmlEntityType>(m.read<uint32_t>(guest + 48));
    Slab* slab = newSlab(guest, (l.bytes + 3) & ~3u, 1, l.texts);
    slab->used = 1;
    slab->adopted = true;
    adopted[guest] = slab;
    Slot& s = slab->slots[0];
    s.host = host;
    s.kind = kind;
    ++live;
    shadowOf(s)[1] = type;
    setSlotOf(host, &s);
    read(imageOf(s));
    return &s;
}

// A struct that was on the guest's stack, or that it freed with free: nothing
// links to it any more and its memory is something else's, so its twin goes.
void XmlState::abandon(Slot& s) {
    const Layout& l = layoutOf(s.kind);
    const uint32_t* shadow = shadowOf(s);
    for (uint32_t i = 0; i < l.count; ++i)
        if (l.fields[i].as == As::Link) linkTo(shadow[l.fields[i].at / 4], 0);
    countDoc(s, nullptr);
    freeSlot(s);
    s.kind = Kind::Free;
    s.slab->used = 0;
    --live;
    adopted.erase(s.guest);
}

Slot* XmlState::find(uint32_t guest, uint32_t kinds) {
    if (!guest) return nullptr;
    Slot* s = slotAt(guest);
    if (s && s->slab->adopted && s->host && !s->refs && memory().read<uint32_t>(guest + 4) != shadowOf(*s)[1]) {
        abandon(*s);
        s = nullptr;
    }
    if (!s) s = adopt(guest, kinds);
    return s && s->host && (bitOf(s->kind) & kinds) ? s : nullptr;
}

// ---- which structs a call reads

// To be written again when the call is over.
void XmlState::touch(Slot* s) {
    if (!s || s->mark == operation) return;
    s->mark = operation;
    touched.push_back(s);
}
// One struct the call reads: read as the guest has it now, and written again
// after if the call is one that edits.
void XmlState::look(const void* host) {
    Slot* s = slotOf(host);
    if (!s) return;
    pull(s);
    if (edits) touch(s);
}

void XmlState::pull(Slot* s) {
    if (!s || !s->host) return;
    const Image im = imageOf(*s);
    read(im);
    if (DocRec* d = s->doc; d && s->read != operation) {
        if (d->read_in != operation) d->read_in = operation, d->read = 0;
        ++d->read;
    }
    s->read = operation;
    // A string written in place: its address says nothing.
    for (uint32_t i = 0; i < im.layout.texts; ++i) {
        Text& t = im.texts[i];
        if (!t.host || !(t.block || t.shared) || staticHost(t.guest)) continue;
        const uint8_t* mine = memory().host(t.guest);
        if (!memcmp(mine, t.host, t.size + 1)) continue;
        if (t.shared && !mine[t.size]) {
            // The dictionary's, where a text of three letters is as well as a
            // name: a letter written there is written for everything that has
            // the string, and so it is on the host.
            memcpy(const_cast<xmlChar*>(t.host), mine, t.size);
            continue;
        }
        for (uint32_t k = 0; k < im.layout.count; ++k) {
            const Field& f = im.layout.fields[k];
            if (f.as != As::Text || f.text != i || !applies(im.layout, im.host, f)) continue;
            const bool block = t.block;
            replaceText(im, f, t.guest);
            t.block = block;
        }
    }
}

void XmlState::pullNames(xmlNsPtr list) {
    for (; list; list = list->next) {
        look(list);
        // The `next` of a namespace in a node set is an element.
        if (list->next && list->next->type != XML_NAMESPACE_DECL) break;
    }
}

// A node with what belongs to it alone: its attributes with their values, and
// the namespaces it declares.
void XmlState::pullProps(xmlNodePtr node) {
    look(node);
    if (!node || node->type != XML_ELEMENT_NODE) return;
    pullNames(node->nsDef);
    look(node->ns);
    for (xmlAttrPtr a = node->properties; a; a = a->next) {
        look(a);
        look(a->ns);
        for (xmlNodePtr c = a->children; c; c = c->next) look(c);
    }
}

// The way from a node to its document, with the namespaces declared on it and,
// where a call reads them, the attributes.
void XmlState::pullUp(xmlNodePtr node, bool attributes) {
    for (; node; node = node->parent) {
        look(node);
        if (node->type == XML_NAMESPACE_DECL || node->type == XML_DOCUMENT_NODE ||
            node->type == XML_HTML_DOCUMENT_NODE)
            return;
        if (attributes) pullProps(node);
        else if (node->type == XML_ELEMENT_NODE) pullNames(node->nsDef);
        if (!node->parent) look(node->doc);
    }
}

// The nodes next to one, whose links an edit of its place changes, and the
// ends of the list it is in.
void XmlState::pullAround(xmlNodePtr node) {
    look(node);
    if (!node || node->type == XML_NAMESPACE_DECL) return;
    look(node->prev);
    look(node->next);
    look(node->doc);
    if (xmlNodePtr up = node->parent) {
        look(up);
        look(up->children);
        look(up->last);
    }
}

void XmlState::pullTree(xmlNodePtr top) {
    // Without recursion: a document can be as deep as its author liked. Every
    // node of a list is read before the one after it is asked for, because
    // its `next` may be what the guest changed.
    std::vector<xmlNodePtr> left;
    auto visit = [&](xmlNodePtr n) {
        pullProps(n);
        if (n->type == XML_NAMESPACE_DECL) return;
        if (n->type == XML_ENTITY_REF_NODE) look(n->children);
        else if (n->children) left.push_back(n->children);
    };
    if (!top) return;
    visit(top);
    if (top->type == XML_DOCUMENT_NODE || top->type == XML_HTML_DOCUMENT_NODE) {
        auto* d = reinterpret_cast<xmlDocPtr>(top);
        for (xmlDtdPtr dtd : {d->intSubset, d->extSubset})
            if (dtd) {
                look(dtd);
                for (xmlNodePtr c = dtd->children; c; c = c->next) {
                    look(c);
                    // An entity's content, parsed, hangs from the entity.
                    if (c->type == XML_ENTITY_DECL && c->children && reinterpret_cast<xmlEntityPtr>(c)->owner)
                        left.push_back(c->children);
                }
            }
        pullNames(d->oldNs);
    }
    while (!left.empty()) {
        xmlNodePtr n = left.back();
        left.pop_back();
        for (; n; n = n->next) visit(n);
    }
}

void XmlState::pullAll() {
    // The guest's own structs after the rest, and only the ones something
    // links to: another may have been on a stack that has moved on since.
    for (const bool own : {false, true})
        for (size_t i = 0; i < slabs.size(); ++i) {
            Slab& slab = *slabs[i];
            if (slab.adopted != own) continue;
            for (uint32_t k = 0; k < slab.used; ++k) {
                Slot& s = slab.slots[k];
                if (!s.host || (own && !s.refs)) continue;
                pull(&s);
                if (edits) touch(&s);
            }
        }
}

// What names a document and is not in its tree, read before the document goes:
// nodes the guest took out by hand. What it wrote in them -- that they have no
// parent any more, that they are another document's -- would otherwise be found
// when the document they say they left is gone. Looked for only where fewer
// were read than there are.
void XmlState::pullStrays(DocRec& rec) {
    if (ended || (rec.read_in == operation && rec.read >= rec.live)) return;
    std::vector<Slot*> strays;
    for (Slot* s = rec.first; s; s = s->after)
        if (s->host && s->read != operation && !(s->slab->adopted && !s->refs)) strays.push_back(s);
    // Reading one can take it, or another, out of the list.
    for (Slot* s : strays)
        if (s->doc == &rec) pull(s);
}

// Everything a call that walks a document may read.
void XmlState::pullDoc(xmlDocPtr doc) {
    if (!doc) return;
    Slot* s = slotOf(doc);
    auto it = s ? docs.find(s) : docs.end();
    // Slab after slab is several times faster a node than link after link, and
    // no slower than the document as long as most of what there is is its.
    if (it == docs.end() || live <= 4 * static_cast<size_t>(it->second->live) + 64) pullAll();
    else pullTree(reinterpret_cast<xmlNodePtr>(doc));
}

// ---- when a call is over

void XmlState::fill() {
    for (size_t i = 0; i < queue.size(); ++i) {
        Slot* s = queue[i];
        if (!s->host) continue;
        show(*s);
        // What was there before and has a new neighbour links to it now.
        if (s->kind == Kind::Ns) continue;
        // An entity's content is parsed when it is first referred to.
        if (s->kind == Kind::Node && typeOf(s->host) == XML_ENTITY_REF_NODE)
            touch(slotOf(static_cast<xmlNodePtr>(s->host)->children));
        auto* n = static_cast<xmlNodePtr>(s->host);
        for (const void* p : {static_cast<const void*>(n->parent), static_cast<const void*>(n->prev),
                              static_cast<const void*>(n->next)})
            touch(slotOf(p));
    }
    queue.clear();
}

void XmlState::settle() {
    for (size_t i = 0; i < gone_docs.size(); ++i) {
        // Nodes the guest unlinked and has not freed still name the document,
        // and their strings may be in its dictionary, which the record holds
        // until here. libxml2 would read the freed document when it frees one
        // of them; such a node belongs to no document from now on.
        DocRec* rec = gone_docs[i].get();
        while (Slot* o = rec->first) {
            if (!o->host) {
                countDoc(*o, nullptr);
                continue;
            }
            forgetDangling(*o);
            moveToDoc(*o, nullptr);
            if (o->kind != Kind::Ns) static_cast<xmlNodePtr>(o->host)->doc = nullptr;
            touched.push_back(o);
        }
        dropDict(rec->dict);
    }
    gone_docs.clear();
    // Before anything is written: what follows a link asks the struct at the
    // end of it for its mirror, and one that was freed has nothing to ask.
    for (Slot* s : neighbours) forgetDangling(*s);
    fill();
    for (size_t i = 0; i < touched.size(); ++i)
        if (touched[i]->host) {
            // One that what was freed had no link to can still have one to it.
            if (!released.empty()) forgetDangling(*touched[i]);
            show(*touched[i]);
            fill();
        }
    touched.clear();
    neighbours.clear();
    if (released.empty()) return;
    // Links to a struct that is gone, in structs that are not. The ones next
    // to it were the likely ones, and are done: a guest that frees every node
    // without unlinking it must not have the whole document searched for each.
    if (std::any_of(released.begin(), released.end(), [](Slot* s) { return !s->host && s->refs; })) {
        for (auto& slab : slabs)
            for (uint32_t i = 0; i < slab->used; ++i) forgetDangling(slab->slots[i]);
        for (size_t i = 0; i < touched.size(); ++i)
            if (touched[i]->host) show(*touched[i]);
        fill();
        touched.clear();
    }
    for (Slot* s : released) {
        if (s->host) continue;
        s->refs = 0;
        if (s->slab->adopted) {
            // The guest's own block, which libxml2 would have freed.
            adopted.erase(s->guest);
            heap.free(s->guest);
            s->slab->used = 0;
        } else {
            (s->slab->stride == kLargePlace ? spare_large : spare_small).push_back(s);
        }
    }
    released.clear();
    // Swapped for a new one, not cleared: a table keeps the room of the most it
    // ever held, and emptying it goes over all of that. After a large document
    // was freed that was paid again for every single node.
    decltype(freed_at)().swap(freed_at);
}

// xmlRegisterNodeDefault's callback: a struct made where one was freed in the
// same call, which a value set again is as a rule. A link to that address is
// the new one's.
void XmlState::hostMakes(const xmlNode* node) {
    if (freed_at.empty()) return;
    auto it = freed_at.find(node);
    if (it == freed_at.end()) return;
    it->second->freed = nullptr;
    freed_at.erase(it);
}

// libxml2 leaves a link to a struct that was freed as it is, and so did the
// device: the guest that freed it is about to write another in its place, or
// never looks at it again. The host's is cleared, because the host would
// follow it, and the guest's is left, with its last-written copy made to
// differ so that the next look reads it. A host's link that has moved on from
// the struct already -- a reader frees the nodes behind it and closes the list
// over them -- is one that has yet to be shown.
void XmlState::forgetDangling(Slot& s) {
    if (!s.host) return;
    const Layout& l = layoutOf(s.kind);
    uint32_t* shadow = shadowOf(s);
    for (uint32_t k = 0; k < l.count; ++k) {
        const Field& f = l.fields[k];
        uint32_t& w = shadow[f.at / 4];
        if (f.as != As::Link || !w) continue;
        Slot* to = slotAt(w);
        if (!to || to->host) continue;
        uint8_t* at = static_cast<uint8_t*>(s.host) + f.host;
        const void* link;
        memcpy(&link, at, sizeof link);
        if (link != to->freed) {
            touched.push_back(&s);
            continue;
        }
        link = nullptr;
        memcpy(at, &link, sizeof link);
        // A reference's content is its entity's, which went with it.
        if (s.kind == Kind::Node && typeOf(s.host) == XML_ENTITY_REF_NODE && f.at == 12) {
            static_cast<xmlNodePtr>(s.host)->content = nullptr;
            dropText(textsOf(s)[1]);
            shadow[40 / 4] = 0;
            memory().write<uint32_t>(s.guest + 40, 0);
        }
        if (to->refs) --to->refs;
        w = ~w;
    }
}

// ---- when the host frees

// A struct's mirror given back: its strings freed as libxml2 frees them, its
// place kept as it is until the call is over.
void XmlState::release(Slot* s) {
    if (!s || !s->host) return;
    const Layout& l = layoutOf(s->kind);
    Text* texts = textsOf(*s);
    for (uint32_t i = 0; i < l.texts; ++i) dropText(texts[i]);
    const uint32_t* shadow = shadowOf(*s);
    for (uint32_t i = 0; i < l.count; ++i)
        if (l.fields[i].as == As::Link)
            if (Slot* to = slotAt(shadow[l.fields[i].at / 4])) {
                if (to->refs) --to->refs;
                if (to->host) neighbours.push_back(to);
            }
    if (auto it = extras.find(s); it != extras.end()) {
        if (!ended)
            for (uint32_t b : it->second) heap.free(b);
        extras.erase(it);
    }
    countDoc(*s, nullptr);
    if (isPredefined(s->host)) statics.erase(s->host);
    s->freed = s->host;
    freed_at[s->host] = s;
    s->host = nullptr;
    s->kind = Kind::Free;
    s->loose = false;
    --live;
    released.push_back(s);
}

// xmlDeregisterNodeDefault's callback, called for a node, an attribute, a DTD
// or a document as libxml2 is about to free it. The namespaces an element
// declares and a DTD's declarations go with it and are not announced.
// A document that is read adds to the last of each list there is: from its
// last node down.
void XmlState::showEdge(xmlDocPtr doc, std::vector<uint32_t>& open) {
    for (uint32_t g : open) touch(slotAt(g));
    open.clear();
    for (auto* n = reinterpret_cast<xmlNodePtr>(doc); n;
         n = n->type == XML_ENTITY_REF_NODE || n->type == XML_DTD_NODE ? nullptr : n->last)
        if (Slot* s = mirror(n)) {
            touch(s);
            open.push_back(s->guest);
        }
}
void XmlState::showGrowing() {
    for (auto& [doc, open] : growing) showEdge(doc, open);
}

void XmlState::hostFrees(xmlNodePtr node) {
    auto names = [&](xmlNsPtr ns) {
        for (; ns; ns = ns->next) release(slotOf(ns));
    };
    Slot* s = slotOf(node);
    switch (kindOf(node)) {
        case Kind::Doc:
            growing.erase(reinterpret_cast<xmlDocPtr>(node));
            if (auto it = s ? docs.find(s) : docs.end(); it != docs.end()) pullStrays(*it->second);
            names(reinterpret_cast<xmlDocPtr>(node)->oldNs);
            if (auto it = s ? docs.find(s) : docs.end(); it != docs.end()) {
                gone_docs.push_back(std::move(it->second));
                docs.erase(it);
            }
            // A parser that still names it: its guest freed the document by
            // hand, or it was broken and libxml2 did, with elements still open.
            for (auto& [at, c] : ctxts)
                for (xmlParserCtxtPtr p : {c->host, c->running}) {
                    if (!p || reinterpret_cast<xmlNodePtr>(p->myDoc) != node) continue;
                    p->myDoc = nullptr;
                    p->node = nullptr;
                    p->nodeNr = 0;
                    c->open.clear();
                    linkTo(c->shadow[8 / 4], 0);
                    c->shadow[8 / 4] = ~c->shadow[8 / 4];
                }
            break;
        case Kind::Dtd:
            for (xmlNodePtr c = node->children; c; c = c->next) {
                const Kind k = kindOf(c);
                if (k == Kind::Entity || k == Kind::Element || k == Kind::Attribute) release(slotOf(c));
            }
            break;
        case Kind::Node:
            if (hasProperties(node->type)) names(node->nsDef);
            break;
        default: break;
    }
    release(s);
}

void XmlState::freeNs(xmlNsPtr ns) {
    release(slotOf(ns));
    xmlFreeNs(ns);
}

// Whether every mirror says what the host's struct says, for the tests: the
// first that does not, or nothing. IOS32_XMLCHECK=1 asks after each call.
std::string XmlState::selfCheck() {
    char line[160];
    for (auto& slab : slabs)
        for (uint32_t i = 0; i < slab->used; ++i) {
            Slot& s = slab->slots[i];
            if (!s.host) continue;
            const Image im = imageOf(s);
            for (uint32_t k = 0; k < im.layout.count; ++k) {
                const Field& f = im.layout.fields[k];
                const uint32_t word = im.shadow[f.at / 4];
                const uint8_t* from = static_cast<const uint8_t*>(im.host) + f.host;
                bool same = true;
                if (f.as == As::Int) {
                    same = !memcmp(&word, from, 4);
                } else if (f.as == As::Link && applies(im.layout, im.host, f)) {
                    const void* to;
                    memcpy(&to, from, sizeof to);
                    Slot* t = slotOf(to);
                    same = to ? t && t->guest == word : !word || !slotAt(word);
                } else if (f.as == As::Text && applies(im.layout, im.host, f)) {
                    const xmlChar* text;
                    memcpy(&text, from, sizeof text);
                    // By what was written, which the guest may have changed.
                    const Text& t = im.texts[f.text];
                    same = text ? t.host == text && t.guest == word &&
                                      (t.shared || t.size == strlen(reinterpret_cast<const char*>(text)))
                                : !word;
                }
                if (same) continue;
                snprintf(line, sizeof line, "the mirror %#x of a struct of kind %u (type %d) differs at %u: %#x", s.guest,
                         static_cast<unsigned>(s.kind), typeOf(s.host), f.at, word);
                return line;
            }
        }
    return {};
}

}  // namespace

}  // namespace ios32
