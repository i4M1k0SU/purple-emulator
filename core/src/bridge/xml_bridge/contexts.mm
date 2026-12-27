// Part of core/src/bridge/xml_bridge.mm: the objects a guest holds by an address, and a parser's context as the guest sees it, its table of handlers among it.

namespace ios32 {

namespace {

// ---- objects behind an address

Handle* XmlState::keep(What what, void* host, uint32_t bytes) {
    if (!host) return nullptr;
    const uint32_t at = heap.alloc(bytes);
    if (!at) return nullptr;
    memset(memory().host(at), 0, bytes);
    auto h = std::make_unique<Handle>();
    h->what = what;
    h->guest = at;
    standFor(*h, host);
    return (handles[at] = std::move(h)).get();
}

void XmlState::standFor(Handle& h, void* host) {
    for (auto [at, end] = by_host.equal_range(h.host); at != end; ++at)
        if (at->second == &h) {
            by_host.erase(at);
            break;
        }
    h.host = host;
    if (host) by_host.emplace(host, &h);
}

Handle* XmlState::handleOf(uint32_t guest, What what) const {
    auto it = guest ? handles.find(guest) : handles.end();
    return it != handles.end() && it->second->what == what ? it->second.get() : nullptr;
}

Handle* XmlState::handleFor(const void* host, What what) const {
    for (auto [at, end] = by_host.equal_range(host); at != end; ++at)
        if (at->second->what == what) return at->second;
    return nullptr;
}

void XmlState::drop(Handle* h) {
    if (!h) return;
    if (h->view) {
        dropView(*h->view);
        --inputs_held;
    }
    if (h->buffer) {
        for (auto& t : h->buffer->text)
            if (t.block) heap.free(t.block);
        --inputs_held;
    }
    for (auto& [slot, at] : h->lent) heap.free(at);
    const uint32_t at = h->guest;
    standFor(*h, nullptr);
    handles.erase(at);
    heap.free(at);
}

// A string that is the object's own and good until the call that answered it
// is made again: a copy in a block kept for the pair, as good for as long.
uint32_t XmlState::lend(Handle* h, uint16_t slot, const xmlChar* text) {
    if (!text) return 0;
    const uint32_t n = static_cast<uint32_t>(strlen(reinterpret_cast<const char*>(text))) + 1;
    if (!h) return lendStatic(text);
    uint32_t& at = h->lent[slot];
    if (at && heap.blockSize(at) < n) {
        heap.free(at);
        at = 0;
    }
    if (!at) at = heap.alloc(std::max<uint32_t>(n, 32));
    if (at) memcpy(memory().host(at), text, n);
    return at;
}

// A string of libxml2's own that is never freed: an encoding's name.
uint32_t XmlState::lendStatic(const xmlChar* text) {
    if (!text) return 0;
    uint32_t& at = static_texts[text];
    if (!at || strcmp(reinterpret_cast<const char*>(memory().host(at)), reinterpret_cast<const char*>(text)))
        at = guestText(text);
    return at;
}

// ---- a parser's context
//
// The guest reads myDoc and wellFormed after a parse, and in a handler much
// more: the node being built, the input's line, the options. It writes too --
// its own table over `sax`, its own object over `userData`, null over myDoc to
// keep the document. So the context has a struct of its own in guest memory,
// written before the guest runs and read after it, as a node's mirror is.

Ctxt* XmlState::ctxtAt(uint32_t guest) const {
    auto it = guest ? ctxts.find(guest) : ctxts.end();
    if (it != ctxts.end()) return it->second.get();
    auto other = guest ? strangers.find(guest) : strangers.end();
    return other == strangers.end() ? nullptr : other->second;
}

// `place` is a struct of the program's own, for one it has xmlInitParserCtxt
// fill.
Ctxt* XmlState::newCtxt(xmlParserCtxtPtr host, uint32_t place) {
    if (!host) return nullptr;
    const uint32_t at = place ? place : heap.alloc(kCtxtSize), sax = heap.alloc(kSaxSize);
    if (!at || !sax) {
        for (uint32_t g : {place ? 0 : at, sax})
            if (g) heap.free(g);
        return nullptr;
    }
    GuestMemory& m = memory();
    memset(m.host(at), 0, kCtxtSize);
    memset(m.host(sax), 0, kSaxSize);
    auto c = std::make_unique<Ctxt>();
    c->bridge = this;
    c->host = c->running = host;
    c->guest = at;
    c->shadow.assign(kCtxtSize / 4, 0);
    host->_private = c.get();
    m.write<uint32_t>(at, sax);
    m.write<uint32_t>(at + 4, at);
    // vctxt, as xmlInitParserCtxt leaves it: messages about validity go where
    // the parser's go.
    m.write<uint32_t>(at + 108, at);
    m.write<uint32_t>(at + 112, trap("_xmlParserValidityError"));
    m.write<uint32_t>(at + 116, trap("_xmlParserValidityWarning"));
    Ctxt* got = (ctxts[at] = std::move(c)).get();
    giveSax(*got);
    showCtxt(*got);
    return got;
}

// The words of the host's table into the guest's.
void XmlState::giveSax(Ctxt& c) {
    GuestMemory& m = memory();
    const uint32_t at = m.read<uint32_t>(c.guest);
    if (!at || !c.host->sax || m.regionEnd(at) < static_cast<uint64_t>(at) + kSaxSize) return;
    auto* slots = reinterpret_cast<void**>(c.host->sax);
    for (uint32_t i = 0; i < 32; ++i) {
        void* host = i < 27 ? slots[i] : nullptr;
        if (i == 29) host = reinterpret_cast<void*>(c.host->sax->startElementNs);
        if (i == 30) host = reinterpret_cast<void*>(c.host->sax->endElementNs);
        if (i == 31) host = reinterpret_cast<void*>(c.host->sax->serror);
        c.sax_default[i] = host;
        c.sax_given[i] = i == 27 ? c.host->sax->initialized : saxWord(*this, host);
        c.sax_words[i] = c.sax_given[i];
        m.write<uint32_t>(at + 4 * i, c.sax_given[i]);
    }
}

// How many bytes of the input either side of where the parser is are shown.
constexpr long kWindow = 80;

void XmlState::showCtxt(Ctxt& c) {
    xmlParserCtxtPtr host = c.running;
    GuestMemory& m = memory();
    if (c.stranger) return showInputs(c);
    holdDict(c.dict, host->dict);
    const Image im = {host, c.guest, c.shadow.data(), c.texts, layout(kCtxtFields, kCtxtSize, kCtxtTexts), c.dict};
    show(im);
    // The elements that are open, innermost last.
    if (host->nodeNr > 0) {
        const uint32_t n = static_cast<uint32_t>(host->nodeNr);
        if (c.nodes_room < n) {
            if (c.nodes) heap.free(c.nodes);
            c.nodes_room = std::max<uint32_t>(n * 2, 16);
            c.nodes = heap.alloc(4 * c.nodes_room);
        }
        for (uint32_t i = 0; c.nodes && i < n; ++i) m.write<uint32_t>(c.nodes + 4 * i, guestOf(host->nodeTab[i]));
    }
    m.write<uint32_t>(c.guest + 64, host->nodeNr > 0 ? c.nodes : 0);
    // The last error, which is not the thread's once another parser has one.
    const xmlError& e = c.host->lastError;
    const char* const message = e.message ? e.message : "";
    if (e.code != c.error_code || e.line != c.error_line || c.error_message != message) {
        for (uint32_t g : c.error_blocks) heap.free(g);
        c.error_blocks.clear();
        c.error_code = e.code;
        c.error_line = e.line;
        c.error_message = message;
        Slot* node = e.node && e.code ? slotOf(e.node) : nullptr;
        writeError(c.guest + 384, e, c.error_blocks, e.ctxt ? c.guest : 0, node ? node->guest : 0);
    }
    showInputs(c);
}

// ---- a parser's inputs
//
// One inside another: the document's, and those of the entities being read,
// innermost last. The ones the guest made, or was given by a function that
// makes one, keep the struct it knows them by.

Handle* XmlState::inputHandle(const xmlParserInput* host) const {
    return inputs_held ? handleFor(host, What::Input) : nullptr;
}

void XmlState::showInputs(Ctxt& c) {
    GuestMemory& m = memory();
    xmlParserCtxtPtr host = c.running;
    const uint32_t n = host->input && host->inputNr > 0 ? static_cast<uint32_t>(host->inputNr) : 0;
    uint32_t top = 0;
    if (c.input_room < n) {
        if (c.input_tab) heap.free(c.input_tab);
        c.input_room = std::max<uint32_t>(2 * n, 4);
        c.input_tab = heap.alloc(4 * c.input_room);
    }
    if (c.inputs.size() < n) c.inputs.resize(n);
    for (uint32_t i = 0; i < n; ++i) {
        xmlParserInputPtr in = host->inputTab[i];
        Handle* h = inputHandle(in);
        InputView& v = h ? *h->view : c.inputs[i];
        if (!v.guest) {
            v.guest = heap.alloc(kInputSize);
            if (!v.guest) return;
            memset(m.host(v.guest), 0, kInputSize);
        }
        // Only the innermost moves.
        if (v.host != in || i + 1 == n) {
            v.host = in;
            showInput(v);
        }
        top = v.guest;
        if (c.input_tab) m.write<uint32_t>(c.input_tab + 4 * i, top);
    }
    m.write<uint32_t>(c.guest + 36, top);
    m.write<uint32_t>(c.guest + 48, c.input_tab);
}

constexpr Layout kInputLayout = {kInputFields, std::size(kInputFields), kInputSize, 4};

void XmlState::showInput(InputView& v) {
    GuestMemory& m = memory();
    const xmlParserInput* in = v.host;
    show(Image{v.host, v.guest, v.shadow, v.texts, kInputLayout, nullptr});
    uint32_t base = 0, cur = 0, end = 0;
    auto consumed = static_cast<uint32_t>(in->consumed);
    if (!in->base) {
        // Not over anything yet.
    } else if (m.holds(in->base)) {
        base = m.guestAddressOf(in->base);
        cur = in->cur ? base + static_cast<uint32_t>(in->cur - in->base) : 0;
        end = in->end ? base + static_cast<uint32_t>(in->end - in->base) : 0;
    } else if (in->cur) {
        // With `consumed` counting what is before the stretch, so that
        // consumed + (cur - base) is the offset it always was.
        if (!v.window) v.window = heap.alloc(static_cast<uint32_t>(2 * kWindow + 1));
        if (!v.window) return;
        const long before = std::clamp<long>(in->cur - in->base, 0, kWindow);
        const long after = in->end ? std::clamp<long>(in->end - in->cur, 0, kWindow) : 0;
        uint8_t* to = m.host(v.window);
        memcpy(to, in->cur - before, static_cast<size_t>(before + after));
        to[before + after] = 0;
        base = v.window;
        cur = base + static_cast<uint32_t>(before);
        end = cur + static_cast<uint32_t>(after);
        consumed += static_cast<uint32_t>(in->cur - in->base - before);
    }
    Handle* buffer = in->buf && inputs_held ? handleFor(in->buf, What::InputBuffer) : nullptr;
    auto put = [&](uint32_t at, uint32_t word) {
        if (v.shadow[at / 4] == word) return;
        v.shadow[at / 4] = word;
        m.write<uint32_t>(v.guest + at, word);
    };
    put(0, buffer ? buffer->guest : 0);
    put(12, base);
    put(16, cur);
    put(20, end);
    put(36, consumed);
}

// What the guest wrote in one: a place further on, for a handler that reads
// part of the text itself; or text of its own, for one it fills by hand.
void XmlState::readInput(InputView& v) {
    GuestMemory& m = memory();
    uint32_t now[kInputSize / 4], was[kInputSize / 4];
    memcpy(now, m.host(v.guest), sizeof now);
    if (!memcmp(now, v.shadow, sizeof now)) return;
    memcpy(was, v.shadow, sizeof was);
    read(Image{v.host, v.guest, v.shadow, v.texts, kInputLayout, nullptr});
    xmlParserInputPtr in = v.host;
    if (now[0] != was[0]) {
        Handle* buffer = handleOf(now[0], What::InputBuffer);
        in->buf = buffer ? static_cast<xmlParserInputBufferPtr>(buffer->host) : nullptr;
        if (buffer) buffer->borrowed = true;
    }
    if (now[3] != was[3] || (now[5] != was[5] && m.holds(in->base))) {
        const uint32_t base = now[3], room = base ? static_cast<uint32_t>(m.regionEnd(base) - base) : 0;
        if (!room) {
            in->base = in->cur = in->end = nullptr;
        } else {
            const uint8_t* text = m.host(base);
            const uint32_t n = now[5] >= base && now[5] - base <= room ? now[5] - base
                               : static_cast<int32_t>(now[6]) > 0      ? std::min(now[6], room)
                                       : static_cast<uint32_t>(strnlen(reinterpret_cast<const char*>(text), room));
            in->base = text;
            in->cur = text + (now[4] >= base && now[4] - base <= n ? now[4] - base : 0);
            in->end = text + n;
        }
    } else if (now[4] != was[4] && in->cur) {
        const long moved = static_cast<int32_t>(now[4] - was[4]);
        in->cur = std::clamp(in->cur + moved, in->base, in->end ? in->end : in->cur + std::max(moved, 0l));
    }
    in->consumed += static_cast<unsigned long>(static_cast<long>(static_cast<int32_t>(now[9] - was[9])));
}

void XmlState::dropView(InputView& v) {
    for (Text& t : v.texts) dropText(t);
    if (v.window && !ended) heap.free(v.window);
    v.window = 0;
}

// Called as an input the guest has a struct of is freed, with where its text
// is by then: the guest's own function for that is called, and the struct is
// gone.
void inputGone(xmlChar* base) {
    XmlState* b = t_ending ? t_ending : t_op ? &t_op->b : nullptr;
    if (!b) return;
    Home home;
    for (auto& [at, h] : b->handles) {
        if (h->what != What::Input || !h->host || static_cast<xmlParserInputPtr>(h->host)->base != base) continue;
        if (b->ended) {
            b->standFor(*h, nullptr);
            return;
        }
        const uint32_t guest = at, fn = b->memory().read<uint32_t>(guest + 40), text = h->view->shadow[3];
        b->standFor(*h, nullptr);
        if (fn) b->enter(fn, {text});
        if (!b->ended) b->drop(b->handleOf(guest, What::Input));
        return;
    }
}

// An input the guest is given. `place` is the struct a parser had it in.
Handle* XmlState::keepInput(xmlParserInputPtr host, InputView* place) {
    if (!host) return nullptr;
    if (Handle* h = inputHandle(host)) return h;
    Handle* h = nullptr;
    if (place) {
        auto made = std::make_unique<Handle>();
        made->what = What::Input;
        made->guest = place->guest;
        standFor(*made, host);
        h = (handles[place->guest] = std::move(made)).get();
        h->view = std::make_unique<InputView>(std::exchange(*place, InputView()));
    } else {
        h = keep(What::Input, host, kInputSize);
        if (!h) return nullptr;
        h->view = std::make_unique<InputView>();
        h->view->guest = h->guest;
        h->view->host = host;
    }
    ++inputs_held;
    host->free = inputGone;
    showInput(*h->view);
    return h;
}

// One the guest gives, which is the parser's from then on.
xmlParserInputPtr XmlState::takeInput(uint32_t guest) {
    Handle* h = handleOf(guest, What::Input);
    if (!h || !h->host) return nullptr;
    readInput(*h->view);
    h->borrowed = true;
    auto* in = static_cast<xmlParserInputPtr>(h->host);
    if (!in->base) in->base = in->cur = in->end = memory().host(text_empty);
    return in;
}

// The parser behind an error, for a guest that never saw it: xmlReadMemory's
// or a reader's own. It has the numbers and the place in the input, for as
// long as the error is being said; the document, which is not finished and may
// never be given to the guest, is left out.
void XmlState::showStranger(Ctxt& c, xmlParserCtxtPtr host) {
    c.bridge = this;
    c.host = c.running = host;
    c.stranger = true;
    c.guest = heap.alloc(kCtxtSize);
    if (!c.guest) return;
    strangers[c.guest] = &c;
    GuestMemory& m = memory();
    memset(m.host(c.guest), 0, kCtxtSize);
    for (const Field& f : kCtxtFields)
        if (f.as == As::Int) memcpy(m.host(c.guest + f.at), reinterpret_cast<const uint8_t*>(host) + f.host, 4);
    needSax(t_op->t);
    m.write<uint32_t>(c.guest, t_op->t.cells + (host->html ? kHtmlSax : kXmlSax));
    m.write<uint32_t>(c.guest + 4, c.guest);
    showInputs(c);
}
void XmlState::forgetStranger(Ctxt& c) {
    strangers.erase(c.guest);
    if (ended) return;
    dropInputs(c);
    if (c.guest) heap.free(c.guest);
}
void XmlState::dropInputs(Ctxt& c) {
    for (InputView& v : c.inputs) {
        dropView(v);
        if (v.guest) heap.free(v.guest);
    }
    c.inputs.clear();
    if (c.input_tab) heap.free(c.input_tab);
    c.input_tab = c.input_room = 0;
}

// The nodes libxml2 has made and changed since the guest last looked, in a
// parse whose handlers build a document. Between two callbacks only the open
// elements change, and what is new hangs from one of them: the ones that were
// open then and the ones that are now are written again, and through their
// links everything that was made meanwhile is reached.
//
// `finished` is the document of a parse that is over and has given it up. Its
// DTDs' declarations are looked at then too: an entity has its content from
// the first reference to it on, and that can be after the guest was shown it.
void XmlState::showOpen(Ctxt& c, xmlDocPtr finished) {
    xmlParserCtxtPtr host = c.running;
    xmlDocPtr const doc = finished ? finished : host->myDoc;
    if (!doc || c.stranger || (finished && !slotOf(doc))) return;
    auto again = [&](xmlNodePtr n) {
        if (Slot* s = slotOf(n)) touch(s);
        else mirror(n);
    };
    again(reinterpret_cast<xmlNodePtr>(doc));
    for (uint32_t g : c.open)
        if (Slot* s = slotAt(g); s && s->host) {
            touch(s);
            if (s->kind == Kind::Node)
                if (Slot* last = slotOf(static_cast<xmlNodePtr>(s->host)->last)) touch(last);
        }
    c.open.clear();
    auto remember = [&](xmlNodePtr n) {
        if (Slot* s = mirror(n)) c.open.push_back(s->guest);
    };
    remember(reinterpret_cast<xmlNodePtr>(doc));
    if (Slot* last = slotOf(doc->last)) touch(last);
    for (xmlDtdPtr dtd : {doc->intSubset, doc->extSubset}) {
        if (!dtd) continue;
        again(reinterpret_cast<xmlNodePtr>(dtd));
        for (xmlNodePtr n = finished ? dtd->children : dtd->last; n; n = n->next) again(n);
    }
    if (finished) return;
    for (int i = 0; i < host->nodeNr; ++i) {
        again(host->nodeTab[i]);
        remember(host->nodeTab[i]);
        if (Slot* last = slotOf(host->nodeTab[i]->last)) touch(last);
    }
}

// Where each element was read, which a parser notes when it is asked to.
void XmlState::showInfos(Ctxt& c) {
    const xmlParserNodeInfoSeq& seq = c.running->node_seq;
    const auto n = static_cast<uint32_t>(seq.buffer ? seq.length : 0);
    if (n == c.infos_shown) return;
    GuestMemory& m = memory();
    if (c.infos) heap.free(c.infos);
    c.infos = n ? heap.alloc(20 * n) : 0;
    c.infos_shown = c.infos ? n : 0;
    for (uint32_t i = 0; i < c.infos_shown; ++i) {
        const xmlParserNodeInfo& info = seq.buffer[i];
        const uint32_t words[5] = {guestOf(info.node), static_cast<uint32_t>(info.begin_pos), static_cast<uint32_t>(info.begin_line),
                                   static_cast<uint32_t>(info.end_pos), static_cast<uint32_t>(info.end_line)};
        memcpy(m.host(c.infos + 20 * i), words, sizeof words);
    }
    const uint32_t words[3] = {static_cast<uint32_t>(seq.maximum), c.infos_shown, c.infos};
    memcpy(m.host(c.guest + 72), words, sizeof words);
}

void onInvalid(void* ctx, const char* format, ...);
void onDoubtful(void* ctx, const char* format, ...);

// What the guest wrote in the context and in its table of handlers.
void XmlState::readCtxt(Ctxt& c) {
    for (int i = 0; i < c.running->inputNr; ++i) {
        Handle* h = inputHandle(c.running->inputTab[i]);
        InputView* v = h ? h->view.get() : static_cast<size_t>(i) < c.inputs.size() ? &c.inputs[static_cast<size_t>(i)] : nullptr;
        if (v && v->guest && v->host == c.running->inputTab[i]) readInput(*v);
    }
    if (c.stranger) return;
    {
        const Image im = {c.running, c.guest, c.shadow.data(), c.texts, layout(kCtxtFields, kCtxtSize, kCtxtTexts), c.dict};
        // The words written by hand are no field's, and are not looked at here.
        read(im);
        GuestMemory& m = memory();
        const uint32_t error = m.read<uint32_t>(c.guest + 112), warning = m.read<uint32_t>(c.guest + 116);
        c.running->vctxt.error = !error ? nullptr : error == trap("_xmlParserValidityError") ? xmlParserValidityError
                                                                                             : onInvalid;
        c.running->vctxt.warning = !warning ? nullptr
                                   : warning == trap("_xmlParserValidityWarning") ? xmlParserValidityWarning
                                                                                  : onDoubtful;
        c.running->vctxt.userData = c.running;
        // libxml2 asks whether userData is the context itself before it looks
        // an entity up in the document by its own: a guest whose handlers take
        // an object of its own, and answer for no entity, is told of none.
        if (m.read<uint32_t>(c.guest + 4) == c.guest) {
            c.running->userData = c.running;
        } else {
            if (!c.stand) {
                c.stand = std::make_unique<xmlParserCtxt>();
                memset(c.stand.get(), 0, sizeof(xmlParserCtxt));
                c.stand->_private = &c;
            }
            c.running->userData = c.stand.get();
        }
    }
    readSax(c);
}

// The handlers a call replaced in the host's table -- the options do: NOERROR
// takes the error's out, SAX1 puts the first version's in -- in the guest's.
void XmlState::showSax(Ctxt& c, const xmlSAXHandler& was) {
    if (c.stranger) return;
    xmlSAXHandlerPtr now = c.host->sax;
    const uint32_t at = memory().read<uint32_t>(c.guest);
    if (!now || !at || memory().regionEnd(at) < static_cast<uint64_t>(at) + kSaxV1Size) return;
    const bool whole = memory().regionEnd(at) >= static_cast<uint64_t>(at) + kSaxSize;
    auto put = [&](uint32_t i, const void* before, const void* after) {
        if (before == after || (i > 27 && !whole)) return;
        c.sax_default[i] = const_cast<void*>(after);
        c.sax_given[i] = c.sax_words[i] = saxWord(*this, after);
        memory().write<uint32_t>(at + 4 * i, c.sax_words[i]);
    };
    for (uint32_t i = 0; i < 27; ++i)
        put(i, reinterpret_cast<void* const*>(&was)[i], reinterpret_cast<void* const*>(now)[i]);
    put(29, reinterpret_cast<const void*>(was.startElementNs), reinterpret_cast<const void*>(now->startElementNs));
    put(30, reinterpret_cast<const void*>(was.endElementNs), reinterpret_cast<const void*>(now->endElementNs));
    put(31, reinterpret_cast<const void*>(was.serror), reinterpret_cast<const void*>(now->serror));
    if (was.initialized != now->initialized) {
        c.sax_given[27] = c.sax_words[27] = now->initialized;
        memory().write<uint32_t>(at + 108, now->initialized);
    }
}

void hookSax(xmlSAXHandlerPtr sax, uint32_t slot, bool ours, void* standard);

void XmlState::readSax(Ctxt& c) {
    GuestMemory& m = memory();
    const uint32_t at = m.read<uint32_t>(c.guest);
    uint32_t words[32] = {};
    if (at && m.regionEnd(at) >= static_cast<uint64_t>(at) + kSaxV1Size) {
        memcpy(words, m.host(at), kSaxV1Size);
        // Only a table that says it is of the second version has the members
        // after `initialized`: a guest's own may be the shorter struct.
        if (words[27] == XML_SAX2_MAGIC && m.regionEnd(at) >= static_cast<uint64_t>(at) + kSaxSize)
            memcpy(words, m.host(at), kSaxSize);
    }
    const bool own = m.read<uint32_t>(c.guest + 4) == c.guest;
    if (own == c.sax_own && !memcmp(words, c.sax_words, sizeof words)) return;
    c.sax_own = own;
    memcpy(c.sax_words, words, sizeof words);
    xmlSAXHandlerPtr sax = c.host->sax;
    if (!sax) return;
    sax->initialized = words[27];
    for (uint32_t i = 0; i < 32; ++i) {
        if (i == 27 || i == 28) continue;
        void* standard = words[i] == c.sax_given[i] ? c.sax_default[i] : const_cast<void*>(saxHost(*this, words[i]));
        const bool ours = words[i] && !standard;
        // libxml2's own handlers build the tree of the context they are
        // handed: over an object of the guest's they have none. Those that
        // say an error are compared by address, and not called.
        if (!own && (i < 21 || i > 23)) standard = nullptr;
        hookSax(sax, i, ours, standard);
    }
}

void XmlState::freeCtxt(Ctxt& c) {
    if (c.stranger) return;  // not the guest's to free
    // The guest's words, because what it put there is what libxml2 frees: a
    // table it set aside is its own again, and one of its own it left is gone.
    GuestMemory& m = memory();
    readCtxt(c);  // a document it took is not this parser's to name
    for (Text& t : c.texts) dropText(t);
    if (const uint32_t sax = m.read<uint32_t>(c.guest)) heap.free(sax);
    dropInputs(c);
    for (uint32_t g : {c.nodes, c.infos})
        if (g) heap.free(g);
    for (uint32_t g : c.error_blocks) heap.free(g);
    linkTo(c.shadow[8 / 4], 0);
    linkTo(c.shadow[52 / 4], 0);
    dropDict(c.dict);
    // The guest's close callbacks are called by this.
    xmlFreeParserCtxt(c.host);
    if (ended) return;
    const uint32_t at = c.guest;
    ctxts.erase(at);
    heap.free(at);
}

// ---- the guest's handlers, called by libxml2
//
// A handler is handed the context's userData first: the guest's word for it,
// which is the context itself unless the guest said otherwise. The strings and
// lists are copies that live for the one call, and those of the parser's
// dictionary -- the names -- the dictionary's one copy.

// Whose a context is that a callback came with. One libxml2 made for itself,
// to parse a piece of a document with the guest's table, is the call's.
Ctxt* behind(void* ctx) {
    if (!ctx) return nullptr;
    if (void* p = static_cast<xmlParserCtxtPtr>(ctx)->_private) return static_cast<Ctxt*>(p);
    return t_op ? t_op->b.expected : nullptr;
}

struct SaxCall {
    Home home;  // before anything else is asked, and until everything is given back
    XmlState& b;
    Ctxt& c;
    std::vector<uint32_t> blocks;
    bool on;

    explicit SaxCall(void* ctx)
        : b(*behind(ctx)->bridge), c(*behind(ctx)), on(!b.ended && t_op) {
        if (ctx != c.stand.get()) c.running = static_cast<xmlParserCtxtPtr>(ctx);
    }
    ~SaxCall() {
        if (!b.ended)
            for (uint32_t g : blocks) b.heap.free(g);
    }
    uint32_t text(const xmlChar* t) {
        if (!t || !on) return 0;
        if (c.dict)
            if (const uint32_t g = b.dictText(*c.dict, t)) return g;
        return bytes(t, strlen(reinterpret_cast<const char*>(t)));
    }
    uint32_t bytes(const xmlChar* t, size_t n) {
        if (!t || !on) return 0;
        const uint32_t g = b.guestText(t, n);
        if (g) blocks.push_back(g);
        return g;
    }
    uint32_t words(const std::vector<uint32_t>& v) {
        if (!on) return 0;
        const uint32_t g = b.heap.alloc(static_cast<uint32_t>(4 * v.size() + 4));
        if (!g) return 0;
        blocks.push_back(g);
        if (!v.empty()) memcpy(b.memory().host(g), v.data(), 4 * v.size());
        b.memory().write<uint32_t>(g + 4 * static_cast<uint32_t>(v.size()), 0);
        return g;
    }
    uint32_t user() const { return b.memory().read<uint32_t>(c.guest + 4); }
    // What the guest is about to look at, written; and what it wrote, read.
    void before() {
        b.showOpen(c);
        b.showCtxt(c);
    }
    void after() {
        if (b.ended) return;
        const std::vector<uint32_t> open = c.open;
        for (uint32_t g : open)
            if (Slot* s = b.slotAt(g); s && s->host && s->kind != Kind::Ns)
                b.pullProps(static_cast<xmlNodePtr>(s->host));
        b.readCtxt(c);
    }
    uint32_t enter(uint32_t slot, std::vector<uint32_t> args) {
        if (!on) return 0;
        before();
        args.insert(args.begin(), user());
        uint32_t got = 0;
        b.enter(c.sax_words[slot], args, &got);
        after();
        return got;
    }
};

void saxSay(void* ctx, uint32_t slot, const char* format, va_list ap) {
    if (!behind(ctx)) return;
    SaxCall k(ctx);
    if (!k.on) return;
    k.before();
    k.b.say(k.c.sax_words[slot], k.user(), format, ap);
    k.after();
}
void onWarning(void* ctx, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    saxSay(ctx, 21, format, ap);
    va_end(ap);
}
void onError(void* ctx, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    saxSay(ctx, 22, format, ap);
    va_end(ap);
}
void onFatalError(void* ctx, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    saxSay(ctx, 23, format, ap);
    va_end(ap);
}

// The context's vctxt has callbacks of its own, with a userData of their own.
void validitySay(void* ctx, uint32_t at, const char* format, va_list ap) {
    if (!behind(ctx)) return;
    SaxCall k(ctx);
    if (!k.on) return;
    k.before();
    k.b.say(k.b.memory().read<uint32_t>(k.c.guest + at), k.b.memory().read<uint32_t>(k.c.guest + 108), format, ap);
    k.after();
}
void onInvalid(void* ctx, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    validitySay(ctx, 112, format, ap);
    va_end(ap);
}
void onDoubtful(void* ctx, const char* format, ...) {
    va_list ap;
    va_start(ap, format);
    validitySay(ctx, 116, format, ap);
    va_end(ap);
}

template <uint32_t slot>
void onThreeNames(void* ctx, const xmlChar* name, const xmlChar* external, const xmlChar* system) {
    SaxCall k(ctx);
    k.enter(slot, {k.text(name), k.text(external), k.text(system)});
}
template <uint32_t slot>
int onQuestion(void* ctx) {
    return static_cast<int>(SaxCall(ctx).enter(slot, {}));
}
template <uint32_t slot>
void onMoment(void* ctx) {
    SaxCall(ctx).enter(slot, {});
}
template <uint32_t slot>
void onName(void* ctx, const xmlChar* name) {
    SaxCall k(ctx);
    k.enter(slot, {k.text(name)});
}
template <uint32_t slot>
void onRun(void* ctx, const xmlChar* text, int n) {
    SaxCall k(ctx);
    k.enter(slot, {k.bytes(text, n > 0 ? static_cast<size_t>(n) : 0), static_cast<uint32_t>(n)});
}
template <uint32_t slot>
xmlEntityPtr onEntity(void* ctx, const xmlChar* name) {
    SaxCall k(ctx);
    const uint32_t got = k.enter(slot, {k.text(name)});
    Slot* s = got && !k.b.ended ? k.b.find(got, kEntityOnly) : nullptr;
    if (!s) return nullptr;
    k.b.pull(s);
    return static_cast<xmlEntityPtr>(s->host);
}
xmlParserInputPtr onResolve(void* ctx, const xmlChar* external, const xmlChar* system) {
    SaxCall k(ctx);
    const uint32_t got = k.enter(4, {k.text(external), k.text(system)});
    return k.b.ended ? nullptr : k.b.takeInput(got);
}
void onEntityDecl(void* ctx, const xmlChar* name, int type, const xmlChar* external, const xmlChar* system,
                  xmlChar* content) {
    SaxCall k(ctx);
    k.enter(6, {k.text(name), static_cast<uint32_t>(type), k.text(external), k.text(system), k.text(content)});
}
void onAttributeDecl(void* ctx, const xmlChar* element, const xmlChar* name, int type, int def, const xmlChar* value,
                     xmlEnumerationPtr tree) {
    SaxCall k(ctx);
    // The list is the handler's to free, there with xmlFreeEnumeration.
    std::vector<uint32_t> given;
    k.enter(8, {k.text(element), k.text(name), static_cast<uint32_t>(type), static_cast<uint32_t>(def), k.text(value),
                k.on ? showValues(k.b, tree, given) : 0});
    xmlFreeEnumeration(tree);
}
void onElementDecl(void* ctx, const xmlChar* name, int type, xmlElementContentPtr content) {
    SaxCall k(ctx);
    k.enter(9, {k.text(name), static_cast<uint32_t>(type), k.on ? showContent(k.b, content, 0, k.blocks) : 0});
}
void onUnparsedEntityDecl(void* ctx, const xmlChar* name, const xmlChar* external, const xmlChar* system,
                          const xmlChar* notation) {
    SaxCall k(ctx);
    k.enter(10, {k.text(name), k.text(external), k.text(system), k.text(notation)});
}
void onLocator(void* ctx, xmlSAXLocatorPtr) {
    SaxCall k(ctx);
    if (!k.on) return;
    k.b.needSax(t_op->t);
    k.enter(11, {t_op->t.cells + kSaxLocator});
}
void onStartElement(void* ctx, const xmlChar* name, const xmlChar** atts) {
    SaxCall k(ctx);
    std::vector<uint32_t> list;
    // Pairs, and an HTML attribute without a value is a pair with a null.
    for (int i = 0; atts && atts[i]; i += 2) {
        list.push_back(k.text(atts[i]));
        list.push_back(k.text(atts[i + 1]));
    }
    if (atts) list.push_back(0);
    k.enter(14, {k.text(name), atts ? k.words(list) : 0});
}
void onInstruction(void* ctx, const xmlChar* target, const xmlChar* data) {
    SaxCall k(ctx);
    k.enter(19, {k.text(target), k.text(data)});
}
void onStartElementNs(void* ctx, const xmlChar* local, const xmlChar* prefix, const xmlChar* uri, int namespaces,
                      const xmlChar** names, int attributes, int defaulted, const xmlChar** list) {
    SaxCall k(ctx);
    std::vector<uint32_t> ns, at;
    for (int i = 0; i < 2 * namespaces; ++i) ns.push_back(k.text(names[i]));
    // Five to an attribute: its three names, and where its value begins and
    // ends in the parser's buffer, which are two addresses in one copy here.
    for (int i = 0; i < attributes; ++i) {
        const xmlChar** a = list + 5 * i;
        for (int j = 0; j < 3; ++j) at.push_back(k.text(a[j]));
        const size_t n = a[3] && a[4] > a[3] ? static_cast<size_t>(a[4] - a[3]) : 0;
        const uint32_t value = k.bytes(a[3], n);
        at.push_back(value);
        at.push_back(value ? value + static_cast<uint32_t>(n) : 0);
    }
    k.enter(29, {k.text(local), k.text(prefix), k.text(uri), static_cast<uint32_t>(namespaces),
                 namespaces ? k.words(ns) : 0, static_cast<uint32_t>(attributes), static_cast<uint32_t>(defaulted),
                 attributes ? k.words(at) : 0});
}
void onStructured(void* ctx, xmlErrorPtr e) {
    if (!behind(ctx)) return;
    SaxCall k(ctx);
    if (!k.on) return;
    k.before();
    k.b.structured(k.c.sax_words[31], k.user(), e);
    k.after();
}

// One member of a host's table: libxml2's own handler, the one that enters the
// guest's, or none.
void hookSax(xmlSAXHandlerPtr sax, uint32_t slot, bool guest, void* standard) {
    void* hook = standard;
    if (guest) switch (slot) {
        case 0: hook = reinterpret_cast<void*>(onThreeNames<0>); break;
        case 1: hook = reinterpret_cast<void*>(onQuestion<1>); break;
        case 2: hook = reinterpret_cast<void*>(onQuestion<2>); break;
        case 3: hook = reinterpret_cast<void*>(onQuestion<3>); break;
        case 4: hook = reinterpret_cast<void*>(onResolve); break;
        case 5: hook = reinterpret_cast<void*>(onEntity<5>); break;
        case 6: hook = reinterpret_cast<void*>(onEntityDecl); break;
        case 7: hook = reinterpret_cast<void*>(onThreeNames<7>); break;
        case 8: hook = reinterpret_cast<void*>(onAttributeDecl); break;
        case 9: hook = reinterpret_cast<void*>(onElementDecl); break;
        case 10: hook = reinterpret_cast<void*>(onUnparsedEntityDecl); break;
        case 11: hook = reinterpret_cast<void*>(onLocator); break;
        case 12: hook = reinterpret_cast<void*>(onMoment<12>); break;
        case 13: hook = reinterpret_cast<void*>(onMoment<13>); break;
        case 14: hook = reinterpret_cast<void*>(onStartElement); break;
        case 15: hook = reinterpret_cast<void*>(onName<15>); break;
        case 16: hook = reinterpret_cast<void*>(onName<16>); break;
        case 17: hook = reinterpret_cast<void*>(onRun<17>); break;
        case 18: hook = reinterpret_cast<void*>(onRun<18>); break;
        case 19: hook = reinterpret_cast<void*>(onInstruction); break;
        case 20: hook = reinterpret_cast<void*>(onName<20>); break;
        case 21: hook = reinterpret_cast<void*>(onWarning); break;
        case 22: hook = reinterpret_cast<void*>(onError); break;
        case 23: hook = reinterpret_cast<void*>(onFatalError); break;
        case 24: hook = reinterpret_cast<void*>(onEntity<24>); break;
        case 25: hook = reinterpret_cast<void*>(onRun<25>); break;
        case 26: hook = reinterpret_cast<void*>(onThreeNames<26>); break;
        case 29: hook = reinterpret_cast<void*>(onStartElementNs); break;
        case 30: hook = reinterpret_cast<void*>(onThreeNames<30>); break;
        case 31: hook = reinterpret_cast<void*>(onStructured); break;
        default: break;
    }
    switch (slot) {
        case 29: sax->startElementNs = reinterpret_cast<startElementNsSAX2Func>(hook); break;
        case 30: sax->endElementNs = reinterpret_cast<endElementNsSAX2Func>(hook); break;
        case 31: sax->serror = reinterpret_cast<xmlStructuredErrorFunc>(hook); break;
        default: reinterpret_cast<void**>(sax)[slot] = hook; break;
    }
}

}  // namespace

}  // namespace ios32
