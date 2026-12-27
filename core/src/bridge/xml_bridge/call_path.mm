// Part of core/src/bridge/xml_bridge.mm: the inside of XPath -- functions a guest adds to expressions, the stack their arguments are on, the axes -- and XPointer.

// Points and ranges are deprecated of the host's, and not of the guest's.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace ios32 {

namespace {

// ---- what an expression is evaluated on
//
// A function in an expression takes its arguments off a stack and leaves its
// answer there: `valuePop(ctxt)`, `ctxt->value->type`, `valuePush(ctxt, ...)`.
// The guest's struct for that has the values as the guest's own objects while
// the guest runs, and none of them is on the host's stack then. A function of
// libxml2's that is called with it has them carried over and back, and an
// object it leaves where it was is the same one afterwards.

constexpr uint32_t kRecCur = 0, kRecBase = 4, kRecError = 8, kRecContext = 12, kRecValue = 16, kRecNr = 20,
                   kRecMax = 24, kRecTab = 28, kRecComp = 32, kRecXptr = 36, kRecAncestor = 40, kRecFrame = 44,
                   kRecSize = 48;

PathRec* pathAt(Call& c, uint32_t at) {
    auto it = at ? c.b.paths.find(at) : c.b.paths.end();
    return it == c.b.paths.end() ? nullptr : it->second.get();
}
PathRec* newPath(Call& c, xmlXPathParserContextPtr host, XPathCtx* x) {
    const uint32_t at = host ? c.b.heap.alloc(kRecSize) : 0;
    if (!at) return nullptr;
    GuestMemory& m = c.m();
    memset(m.host(at), 0, kRecSize);
    m.write<uint32_t>(at + kRecContext, x ? x->guest : 0);
    auto p = std::make_unique<PathRec>();
    p->host = host;
    p->guest = at;
    p->context = x;
    c.b.paths_by_host[host] = p.get();
    return (c.b.paths[at] = std::move(p)).get();
}
// The guest's side of one, whose values are gone or somebody else's.
void dropPath(Call& c, PathRec& p) {
    if (const uint32_t tab = c.m().read<uint32_t>(p.guest + kRecTab)) c.b.heap.free(tab);
    if (!p.own && p.text_at) c.b.heap.free(p.text_at);
    if (p.comp && p.comp->borrowed) {
        c.b.cached_functions.erase(p.comp);
        c.b.drop(p.comp);
    }
    c.b.paths_by_host.erase(p.host);
    const uint32_t at = p.guest;
    c.b.paths.erase(at);
    c.b.heap.free(at);
}
void dropRunning(Call& c, XPathCtx& x, size_t from) {
    while (x.running.size() > from) {
        PathRec* p = x.running.back();
        x.running.pop_back();
        dropPath(c, *p);
    }
}
// What it was compiled to, which goes with it unless the guest takes it off.
void showCompiled(Call& c, PathRec& p) {
    if (p.comp && p.comp->borrowed) p.comp->host = p.host->comp;
    else if (!p.comp && (p.comp = c.b.keep(What::XPathComp, p.host->comp))) p.comp->borrowed = true;
    c.m().write<uint32_t>(p.guest + kRecComp, p.comp && p.host->comp ? p.comp->guest : 0);
}

void writeValues(Call& c, PathRec& p, const std::vector<uint32_t>& words) {
    GuestMemory& m = c.m();
    const uint32_t n = static_cast<uint32_t>(words.size());
    uint32_t room = m.read<uint32_t>(p.guest + kRecMax), tab = m.read<uint32_t>(p.guest + kRecTab);
    if (!tab || n > room) {
        room = std::max<uint32_t>(room, 10);
        while (room < n) room *= 2;
        tab = tab ? c.b.heap.realloc(tab, 4 * room) : c.b.heap.alloc(4 * room);
        if (!tab) return;
        m.write<uint32_t>(p.guest + kRecTab, tab);
        m.write<uint32_t>(p.guest + kRecMax, room);
    }
    if (n) memcpy(m.host(tab), words.data(), 4 * n);
    if (n < room) m.write<uint32_t>(tab + 4 * n, 0);
    m.write<uint32_t>(p.guest + kRecNr, n);
    m.write<uint32_t>(p.guest + kRecValue, n ? words.back() : 0);
}
std::vector<uint32_t> valuesOf(Call& c, PathRec& p) {
    return wordsAt(c, c.m().read<uint32_t>(p.guest + kRecTab), c.m().read<int32_t>(p.guest + kRecNr));
}

std::vector<xmlNodePtr> nodesOf(xmlXPathObjectPtr obj) {
    const xmlNodeSetPtr set = hasSet(obj->type) ? obj->nodesetval : nullptr;
    return set && set->nodeNr > 0 ? std::vector<xmlNodePtr>(set->nodeTab, set->nodeTab + set->nodeNr)
                                  : std::vector<xmlNodePtr>();
}

// The guest's struct into the host's, and the values onto its stack.
void readPath(Call& c, PathRec& p) {
    GuestMemory& m = c.m();
    const xmlXPathParserContextPtr h = p.host;
    auto word = [&](uint32_t at) { return m.read<uint32_t>(p.guest + at); };
    if (p.own) {
        p.context = xpathAt(c, word(kRecContext));
        h->context = p.context ? p.context->host : nullptr;
        const uint32_t base = word(kRecBase), cur = word(kRecCur);
        const xmlChar* text = c.b.textAt(base);
        if (!text) text = BAD_CAST "";
        if (p.text != reinterpret_cast<const char*>(text)) p.text = reinterpret_cast<const char*>(text);
        h->base = BAD_CAST p.text.c_str();
        h->cur = cur - base <= p.text.size() ? h->base + (cur - base) : c.b.textAt(cur);
        // An expression that was taken off is the guest's to free.
        if (p.comp && !word(kRecComp)) {
            p.comp->borrowed = false;
            p.comp = nullptr;
            h->comp = nullptr;
        }
    }
    h->error = static_cast<int>(word(kRecError));
    h->xptr = static_cast<int>(word(kRecXptr));
    h->ancestor = member(c, word(kRecAncestor));
    h->valueFrame = 0;
    p.values.clear();
    std::vector<uint32_t> words = valuesOf(c, p);
    // What was not the function's to take is still there.
    for (const PathRec::Below& one : p.below)
        if (std::find(words.begin(), words.end(), one.guest) == words.end())
            words.insert(words.begin() + static_cast<ptrdiff_t>(std::min(one.at, words.size())), one.guest);
    for (uint32_t w : words) {
        auto stayed = std::find_if(p.below.begin(), p.below.end(), [&](auto& one) { return one.guest == w; });
        xmlXPathObjectPtr obj = stayed != p.below.end() ? stayed->obj : hostObject(c, w, true);
        if (!obj || valuePush(h, obj) < 0) continue;
        p.values[obj] = {w, nodesOf(obj)};
    }
    p.below.clear();
    h->valueFrame = static_cast<int>(word(kRecFrame));
}

// And back: an object that is where it was is the one the guest had, with
// what it says now, and those that are gone were freed. The host is not done
// with the first `below` of them.
void showPath(Call& c, PathRec& p, int below = 0) {
    GuestMemory& m = c.m();
    const xmlXPathParserContextPtr h = p.host;
    const int frame = std::exchange(h->valueFrame, 0);
    std::vector<xmlXPathObjectPtr> stack;
    while (xmlXPathObjectPtr obj = valuePop(h)) stack.push_back(obj);
    h->valueFrame = frame;
    std::vector<uint32_t> words;
    for (auto it = stack.rbegin(); it != stack.rend(); ++it) {
        const xmlXPathObjectPtr obj = *it;
        if (static_cast<int>(words.size()) < below && obj->type == XPATH_LOCATIONSET) {
            const uint32_t at = newObject(c, obj->type);
            if (at) showWords(c, at, obj);
            if (at) m.write<uint32_t>(at + kObjectUser, showLocations(c, static_cast<Locations*>(obj->user), true));
            p.below.push_back({words.size(), at, obj});
            words.push_back(at);
            continue;
        }
        auto was = p.values.find(obj);
        if (was == p.values.end()) {
            words.push_back(showObject(c, obj));
            continue;
        }
        const uint32_t at = was->second.guest;
        was->second.kept = true;
        const xmlChar* text = obj->type == XPATH_STRING ? c.b.textAt(m.read<uint32_t>(at + kObjectString)) : nullptr;
        const bool same = m.read<uint32_t>(at) == static_cast<uint32_t>(obj->type) &&
                          nodesOf(obj) == was->second.nodes &&
                          (obj->type != XPATH_STRING || (text && obj->stringval && xmlStrEqual(text, obj->stringval)));
        if (same && obj->type != XPATH_LOCATIONSET) {
            showWords(c, at, obj);
        } else if (!same) {
            emptyObject(c, at, false);
            fillObject(c, at, obj);
        }
        dropObject(obj);
        words.push_back(at);
    }
    for (auto& [obj, value] : p.values)
        if (!value.kept) freeObject(c, value.guest, true, false);
    p.values.clear();
    writeValues(c, p, words);
    m.write<int32_t>(p.guest + kRecError, h->error);
    m.write<int32_t>(p.guest + kRecXptr, h->xptr);
    m.write<int32_t>(p.guest + kRecFrame, h->valueFrame);
    m.write<uint32_t>(p.guest + kRecAncestor, h->ancestor ? c.b.guestOf(h->ancestor) : 0);
    const uint32_t base = p.own ? m.read<uint32_t>(p.guest + kRecBase) : p.text_at;
    m.write<uint32_t>(p.guest + kRecBase, base);
    const Respelt::Text* const spelt = t_op->respelt ? t_op->respelt->find(h->base) : nullptr;
    const auto at = h->cur ? static_cast<int>(h->cur - h->base) : -1;
    m.write<uint32_t>(p.guest + kRecCur, base && (h->cur || spelt) ? base + static_cast<uint32_t>(spelt ? spelt->back(at) : at) : 0);
    showCompiled(c, p);
}

enum class Needs { Values, Document };

// A function of libxml2's on one, with everything it can read.
template <class F>
auto onPath(Call& c, PathRec& p, Needs needs, bool here, F&& f) {
    readPath(c, p);
    if (XPathCtx* x = p.context) {
        readContext(c, *x);
        const xmlNodePtr node = x->host->node;
        if (needs == Needs::Document) c.b.pullDoc(x->host->doc);
        else if (node && node->type != XML_NAMESPACE_DECL) c.b.pullUp(node, true);
        if (here && needs != Needs::Document) c.b.pullTree(node);
    }
    auto got = f(p.host);
    if (!c.b.ended) showPath(c, p);
    if (p.context) leaveContext(c, *p.context);
    return got;
}

template <auto fn, class F = decltype(fn)>
struct OnPath;
template <auto fn, class R, class... A>
struct OnPath<fn, R (*)(xmlXPathParserContextPtr, A...)> {
    template <Needs needs>
    static void answer(Call& c) {
        PathRec* p = pathAt(c, c.word());
        std::tuple<A...> args{Take<A>::from(c)...};
        if (!p) return c.ret(0);
        // Of no arguments, most of the functions are about the node at hand.
        bool here = false;
        if constexpr (sizeof...(A) == 1) here = std::get<0>(args) == 0;
        if constexpr (std::is_void_v<R>) {
            onPath(c, *p, needs, here, [&](xmlXPathParserContextPtr h) {
                std::apply([&](A... a) { fn(h, a...); }, args);
                return 0;
            });
        } else {
            answerWith<R>(c, onPath(c, *p, needs, here, [&](xmlXPathParserContextPtr h) {
                return std::apply([&](A... a) { return fn(h, a...); }, args);
            }));
        }
    }
};
template <auto fn, Needs needs = Needs::Values>
constexpr Answer path = &OnPath<fn>::template answer<needs>;

void raise(Call& c, PathRec& p, int code) {
    onPath(c, p, Needs::Values, false, [&](xmlXPathParserContextPtr h) {
        xmlXPathErr(h, code);
        return 0;
    });
}

// The last of the values, or 0.
uint32_t popValue(Call& c, PathRec& p) {
    std::vector<uint32_t> words = valuesOf(c, p);
    if (words.empty()) return 0;
    if (static_cast<int32_t>(words.size()) <= c.m().read<int32_t>(p.guest + kRecFrame)) {
        raise(c, p, XPATH_STACK_ERROR);
        return 0;
    }
    const uint32_t got = words.back();
    words.pop_back();
    writeValues(c, p, words);
    return got;
}
// What the last of the values has inside, of an object with one of two types.
void popInside(Call& c, uint32_t field, uint32_t type, uint32_t other) {
    PathRec* p = pathAt(c, c.word());
    if (!p) return c.ret(0);
    const std::vector<uint32_t> words = valuesOf(c, *p);
    const uint32_t at = words.empty() ? 0 : words.back(), is = at ? c.m().read<uint32_t>(at) : 0;
    c.ret(0);
    if (!at) return raise(c, *p, XPATH_INVALID_OPERAND);
    if (is != type && is != other) return raise(c, *p, XPATH_INVALID_TYPE);
    if (!popValue(c, *p)) return;
    c.ret(c.m().read<uint32_t>(at + field));
    freeObject(c, at, false);
}

// ---- functions

// A name with its namespace, or without one.
std::string called(const xmlChar* name, const xmlChar* uri) {
    std::string all = name ? reinterpret_cast<const char*>(name) : "";
    if (uri) all.append(1, '\0').append(reinterpret_cast<const char*>(uri));
    return all;
}
// A guest's function that is asked for something by its name: `at` is where a
// context has the function, and after it what that is given.
uint32_t askByName(Call& c, XPathCtx& x, uint32_t at, const xmlChar* name, const xmlChar* uri) {
    XmlState& b = c.b;
    const uint32_t fn = c.m().read<uint32_t>(x.guest + at), data = c.m().read<uint32_t>(x.guest + at + 4);
    if (!fn) return 0;
    const uint32_t name_at = b.guestText(name), uri_at = b.guestText(uri);
    uint32_t got = 0;
    b.enter(fn, {data, name_at, uri_at}, &got);
    if (b.ended) return 0;
    if (name_at) b.heap.free(name_at);
    if (uri_at) b.heap.free(uri_at);
    return got;
}
// With the context as the guest can see it for as long as its function runs.
template <class F>
auto fromExpression(Call& c, XPathCtx& x, F&& f) {
    showContext(c, x);
    auto got = f();
    if (!c.b.ended) readContext(c, x);
    return got;
}

xmlXPathObjectPtr onVariableLookup(void* data, const xmlChar* name, const xmlChar* uri) {
    Home home;
    if (!t_op || t_op->b.ended) return nullptr;
    Call& c = *t_op->call;
    XPathCtx& x = *static_cast<XPathCtx*>(data);
    uint32_t at = 0;
    if (c.m().read<uint32_t>(x.guest + kPathVariableLookup))
        at = fromExpression(c, x, [&] { return askByName(c, x, kPathVariableLookup, name, uri); });
    if (c.b.ended) return nullptr;
    if (!at) {
        // A variable is copied to be used, and of a set of places that makes
        // one with no set in it, which the host's evaluator falls over.
        auto* const known = static_cast<xmlXPathObjectPtr>(xmlHashLookup2(x.host->varHash, name, uri));
        if (!known || known->type != XPATH_LOCATIONSET) return nullptr;
        xmlXPathObjectPtr none = xmlXPathNewBoolean(0);
        if (!none) return nullptr;
        none->type = XPATH_LOCATIONSET;
        none->user = newLocationSet();
        return none;
    }
    xmlXPathObjectPtr obj = hostObject(c, at, true);
    freeObject(c, at, true, false);
    return obj;
}

void onFunction(xmlXPathParserContextPtr h, int nargs) {
    Home home;
    if (!t_op || t_op->b.ended || !h->context) {
        h->error = XPATH_EXPR_ERROR;
        return;
    }
    Call& c = *t_op->call;
    XmlState& b = c.b;
    XPathCtx& x = *static_cast<XPathCtx*>(h->context->userData);
    auto known = b.paths_by_host.find(h);
    PathRec* p = known == b.paths_by_host.end() ? nullptr : known->second;
    if (!p) {
        p = newPath(c, h, &x);
        if (!p) return xmlXPathErr(h, XPATH_MEMORY_ERROR);
        const Respelt::Text* const spelt = t_op->respelt ? t_op->respelt->find(h->base) : nullptr;
        p->text_at = b.guestText(spelt ? BAD_CAST spelt->meant.c_str() : h->base);
        if (x.comp && x.comp->host == h->comp) p->comp = x.comp;
        x.running.push_back(p);
    }
    // Which it is: as just found, or as it was found the first time this
    // expression came to it, or by its name.
    const std::string name = called(h->context->function, h->context->functionURI);
    auto& cached = x.comp && x.comp->host == h->comp          ? b.cached_functions[x.comp]
                   : t_op->respelt && t_op->respelt->inside ? t_op->respelt->functions
                                                            : p->functions;
    uint32_t fn = 0;
    if (auto found = x.looked.find(name); found != x.looked.end()) {
        fn = cached[name] = found->second;
        x.looked.erase(found);
    } else if (auto before = cached.find(name); before != cached.end()) {
        fn = before->second;
    } else if (auto one = x.functions.find(name); one != x.functions.end()) {
        fn = cached[name] = one->second;
    }
    if (!fn) return xmlXPathErr(h, XPATH_UNKNOWN_FUNC_ERROR);

    showPath(c, *p, h->valueNr - nargs);
    GuestMemory& m = c.m();
    const uint32_t outer[2] = {m.read<uint32_t>(x.guest + kPathFunction), m.read<uint32_t>(x.guest + kPathFunction + 4)};
    auto kept = [&](const xmlChar* text) -> uint32_t {
        if (!text) return 0;
        uint32_t& at = x.names[reinterpret_cast<const char*>(text)];
        return at ? at : at = b.guestText(text);
    };
    m.write<uint32_t>(x.guest + kPathFunction, kept(h->context->function));
    m.write<uint32_t>(x.guest + kPathFunction + 4, kept(h->context->functionURI));
    fromExpression(c, x, [&] { return b.enter(fn, {p->guest, static_cast<uint32_t>(nargs)}); });
    if (b.ended) {
        h->error = XPATH_EXPR_ERROR;
        return;
    }
    m.write<uint32_t>(x.guest + kPathFunction, outer[0]);
    m.write<uint32_t>(x.guest + kPathFunction + 4, outer[1]);
    readPath(c, *p);
    // The values are the host's from here on: what the guest had for them goes.
    for (auto& [obj, value] : p->values) freeObject(c, value.guest, true, false);
    p->values.clear();
    writeValues(c, *p, {});
}

xmlXPathFunction onFunctionLookup(void* data, const xmlChar* name, const xmlChar* uri) {
    Home home;
    if (!t_op || t_op->b.ended) return nullptr;
    Call& c = *t_op->call;
    XPathCtx& x = *static_cast<XPathCtx*>(data);
    // Not a name of the program's: see call_places.mm.
    if (t_op->respelt && !t_op->respelt->asking && !uri && xmlStrEqual(name, BAD_CAST "count")) return nullptr;
    const uint32_t fn = fromExpression(c, x, [&] { return askByName(c, x, kPathFunctionLookup, name, uri); });
    if (!fn) return nullptr;
    x.looked[called(name, uri)] = fn;
    return onFunction;
}

// libxml2's own functions, by the names they have in expressions. A few are
// not in its headers, and the guest has them by a name of this side's.
constexpr const char kXQuery[] = "http://www.w3.org/2002/08/xquery-functions";
struct BuiltIn {
    const char* name;
    const char* symbol;
    const char* uri = nullptr;
};
constexpr BuiltIn kBuiltIns[] = {
    {"boolean", "_xmlXPathBooleanFunction"},
    {"ceiling", "_xmlXPathCeilingFunction"},
    {"count", "_xmlXPathCountFunction"},
    {"concat", "_xmlXPathConcatFunction"},
    {"contains", "_xmlXPathContainsFunction"},
    {"id", "_xmlXPathIdFunction"},
    {"false", "_xmlXPathFalseFunction"},
    {"floor", "_xmlXPathFloorFunction"},
    {"lang", "_xmlXPathLangFunction"},
    {"last", "_xmlXPathLastFunction"},
    {"local-name", "_xmlXPathLocalNameFunction"},
    {"namespace-uri", "_xmlXPathNamespaceURIFunction"},
    {"normalize-space", "_xmlXPathNormalizeFunction"},
    {"number", "_xmlXPathNumberFunction"},
    {"position", "_xmlXPathPositionFunction"},
    {"not", "_xmlXPathNotFunction"},
    {"round", "_xmlXPathRoundFunction"},
    {"string", "_xmlXPathStringFunction"},
    {"string-length", "_xmlXPathStringLengthFunction"},
    {"starts-with", "_xmlXPathStartsWithFunction"},
    {"substring", "_xmlXPathSubstringFunction"},
    {"substring-before", "_xmlXPathSubstringBeforeFunction"},
    {"substring-after", "_xmlXPathSubstringAfterFunction"},
    {"sum", "_xmlXPathSumFunction"},
    {"true", "_xmlXPathTrueFunction"},
    {"translate", "_xmlXPathTranslateFunction"},
    {"range-to", "_xmlXPtrRangeToFunction"},
    {"name", "_ios32_xml_path_name"},
    {"escape-uri", "_ios32_xml_path_escape_uri", kXQuery},
    {"range", "_ios32_xml_path_range"},
    {"range-inside", "_ios32_xml_path_range_inside"},
    {"string-range", "_ios32_xml_path_string_range"},
    {"start-point", "_ios32_xml_path_start_point"},
    {"end-point", "_ios32_xml_path_end_point"},
    {"here", "_ios32_xml_path_here"},
    {" origin", "_ios32_xml_path_origin"},  // as it is there
};
bool sameText(const char* a, const char* b) { return a && b ? !strcmp(a, b) : a == b; }

// One of those that only a context can be asked for.
void builtIn(Call& c) {
    PathRec* p = pathAt(c, c.word());
    const int nargs = c.integer();
    if (!p) return;
    static const std::map<std::string, xmlXPathFunction> all = [] {
        std::map<std::string, xmlXPathFunction> found;
        xmlXPathContextPtr any = newPointerContext();
        for (const BuiltIn& f : kBuiltIns)
            found[f.symbol] = any ? xmlXPathFunctionLookupNS(any, BAD_CAST f.name, BAD_CAST f.uri) : nullptr;
        if (any) xmlXPathFreeContext(any);
        return found;
    }();
    const auto it = all.find(c.symbol);
    if (it == all.end() || !it->second) return;
    onPath(c, *p, Needs::Document, true, [&](xmlXPathParserContextPtr h) {
        it->second(h, nargs);
        return 0;
    });
}

// The guest's pointer to the function of a name.
uint32_t functionNamed(Call& c, XPathCtx& x, const xmlChar* name, const xmlChar* uri) {
    if (!name) return 0;
    if (const uint32_t fn = askByName(c, x, kPathFunctionLookup, name, uri)) return fn;
    if (c.b.ended) return 0;
    x.host->funcLookupFunc = nullptr;
    const xmlXPathFunction got = xmlXPathFunctionLookupNS(x.host, name, uri);
    if (!got) return 0;
    if (got == onFunction) return x.functions[called(name, uri)];
    for (const BuiltIn& f : kBuiltIns)
        if (sameText(f.name, reinterpret_cast<const char*>(name)) && sameText(f.uri, reinterpret_cast<const char*>(uri)))
            return c.b.trap(f.symbol);
    return 0;
}
void newFunction(Call& c, bool spaced) {
    XPathCtx* x = xpathAt(c, c.word());
    const xmlChar* name = c.text();
    const xmlChar* uri = spaced ? c.text() : nullptr;
    const uint32_t fn = c.word();
    if (!x) return c.ret(-1);
    c.ret(xmlXPathRegisterFuncNS(x->host, name, uri, fn ? onFunction : nullptr));
    if (name) x->functions[called(name, uri)] = fn;
    showTables(c, *x);
}

// ---- axes

// What a step from a node looks at: the nodes next to it and next to those it
// is in, and for one backwards the last of what is before it.
void readAround(Call& c, xmlNodePtr n) {
    if (!n || n->type == XML_NAMESPACE_DECL) return;
    c.b.pullAround(n);
    c.b.pullUp(n);
    if (n->type == XML_ELEMENT_NODE) c.b.look(n->properties);
    if (n->type != XML_ENTITY_REF_NODE) c.b.look(n->children);
    for (xmlNodePtr up = n; up; up = up->parent) {
        c.b.look(up);
        xmlNodePtr before = up->prev;
        for (; before; before = before->last) {
            c.b.look(before);
            if (before->type == XML_ENTITY_REF_NODE || before->type == XML_ATTRIBUTE_NODE) break;
        }
        if (up->prev) break;
    }
}
template <xmlNodePtr (*next)(xmlXPathParserContextPtr, xmlNodePtr)>
void step(Call& c) {
    PathRec* p = pathAt(c, c.word());
    const uint32_t from = c.word();
    if (p && p->own) {
        p->context = xpathAt(c, c.m().read<uint32_t>(p->guest + kRecContext));
        p->host->context = p->context ? p->context->host : nullptr;
    }
    if (!p || !p->context) return c.ret(0);
    XPathCtx& x = *p->context;
    readContext(c, x);
    xmlNodePtr cur = member(c, from);
    p->host->ancestor = member(c, c.m().read<uint32_t>(p->guest + kRecAncestor));
    readAround(c, cur);
    readAround(c, x.host->node);
    readAround(c, p->host->ancestor);
    xmlNodePtr got = next(p->host, cur);
    if (next == xmlXPathNextNamespace && !cur && got) {
        // The first is always the namespace of `xml`, a constant of
        // libxml2's, which cannot have a mirror: the guest has a copy.
        if (!c.b.xml_namespace) {
            auto* one = static_cast<xmlNsPtr>(xmlMalloc(sizeof(xmlNs)));
            memset(one, 0, sizeof *one);
            one->type = XML_NAMESPACE_DECL;
            one->href = xmlStrdup(XML_XML_NAMESPACE);
            one->prefix = xmlStrdup(BAD_CAST "xml");
            c.b.xml_namespace = one;
        }
        got = reinterpret_cast<xmlNodePtr>(c.b.xml_namespace);
    }
    c.m().write<uint32_t>(p->guest + kRecAncestor, p->host->ancestor ? c.b.guestOf(p->host->ancestor) : 0);
    leaveContext(c, x);
    c.show(got);
}

// ---- sets

template <xmlNodeSetPtr (*op)(xmlNodeSetPtr)>
void ofOneSet(Call& c) {
    SortedSet set(c, c.word());
    c.ret(set.show(op(set.host)));
}
template <xmlNodeSetPtr (*op)(xmlNodeSetPtr, xmlNodePtr)>
void byNode(Call& c) {
    SortedSet set(c, c.word());
    xmlNodePtr node = member(c, c.word());
    if (node && node->type != XML_NAMESPACE_DECL) c.b.pullUp(node);
    c.ret(set.show(op(set.host, node)));
}

// ---- XPointer's places: points, ranges and sets of those
//
// They are made here, of the guest's memory, as they always were by libxml2:
// the host's has them no more, and answers null for each.

uint32_t newRange(Call& c, uint32_t from, int start, uint32_t to, int end) {
    xmlNodePtr a = member(c, from), b = member(c, to);
    if ((a && a->type == XML_NAMESPACE_DECL) || (b && b->type == XML_NAMESPACE_DECL)) return 0;
    if (a && b) {
        for (xmlNodePtr n : {a, b}) c.b.pullUp(n);
        // From what is first to what is after it.
        if (a == b ? start > end : xmlXPathCmpNodes(a, b) == -1) {
            std::swap(from, to);
            std::swap(start, end);
        }
    }
    const uint32_t at = newObject(c, XPATH_RANGE);
    if (!at) return 0;
    const uint32_t words[4] = {from, static_cast<uint32_t>(start), to, static_cast<uint32_t>(end)};
    memcpy(c.m().host(at + kObjectUser), words, sizeof words);
    return at;
}
uint32_t newLocations(Call& c, const std::vector<uint32_t>& ranges) {
    const uint32_t at = newObject(c, XPATH_LOCATIONSET), set = newSet(c, 10);
    if (!at) return 0;
    writeSet(c, set, ranges);
    c.m().write<uint32_t>(at + kObjectUser, set);
    return at;
}
// One end of a range that is given as an object: a node and a place in it.
struct End {
    uint32_t node = 0;
    int index = -1;
};
// `any`: the end of a range and the last of a set as well as a point.
End endAt(Call& c, uint32_t at, bool any) {
    if (!c.holds(at, kXPathObjectSize)) return {};
    GuestMemory& m = c.m();
    const uint32_t type = m.read<uint32_t>(at);
    if (type == XPATH_POINT) return {m.read<uint32_t>(at + kObjectUser), m.read<int32_t>(at + kObjectIndex)};
    if (any && type == XPATH_RANGE) return {m.read<uint32_t>(at + kObjectUser2), m.read<int32_t>(at + kObjectIndex2)};
    if (any && type == XPATH_NODESET)
        if (const std::vector<uint32_t> words = setWords(c, m.read<uint32_t>(at + kObjectSet)); !words.empty())
            return {words.back(), -1};
    return {};
}
// Copies of what a place or the nodes of a set are, one after another. A range
// from one node to another is left to the host's.
bool isContent(xmlNodePtr n) {
    switch (n->type) {
        case XML_ELEMENT_NODE:
        case XML_TEXT_NODE:
        case XML_CDATA_SECTION_NODE:
        case XML_ENTITY_REF_NODE:
        case XML_ENTITY_NODE:
        case XML_PI_NODE:
        case XML_COMMENT_NODE:
        case XML_DOCUMENT_NODE:
        case XML_HTML_DOCUMENT_NODE:
        case XML_XINCLUDE_START:
        case XML_XINCLUDE_END: return true;
        default: return false;
    }
}
xmlNodePtr copyPlaces(Call& c, xmlXPathObjectPtr obj) {
    auto* first = static_cast<xmlNodePtr>(isPlace(obj->type) ? obj->user : nullptr);
    if (first) c.b.pullDoc(first->doc);
    if (obj->type == XPATH_POINT) return first ? xmlCopyNode(first, 0) : nullptr;
    if (obj->type == XPATH_RANGE) return !first || obj->user2 ? xmlXPtrBuildNodeList(obj) : xmlCopyNode(first, 1);
    xmlNodePtr list = nullptr, last = nullptr;
    auto add = [&](xmlNodePtr more) {
        if (last) xmlAddNextSibling(last, more);
        else list = last = more;
        while (last && last->next) last = last->next;
    };
    if (obj->type == XPATH_NODESET) {
        for (xmlNodePtr n : nodesOf(obj))
            if (isContent(n)) add(xmlCopyNode(n, 1));
    } else if (obj->type == XPATH_LOCATIONSET) {
        auto* set = static_cast<Locations*>(obj->user);
        for (int i = 0; set && i < set->locNr; ++i) add(copyPlaces(c, set->locTab[i]));
    }
    return list;
}
// `[...]` after a set of places. An expression has to be all there is of a
// text, and this one has the bracket after it: it never was one, and what
// libxml2 did up to there is all it did.
void rangePredicate(Call& c) {
    PathRec* p = pathAt(c, c.word());
    if (!p || !p->context) return;
    GuestMemory& m = c.m();
    auto skip = [&](uint32_t from) {
        const xmlChar* text = c.b.textAt(from);
        while (text && (*text == ' ' || (*text >= 9 && *text <= 10) || *text == 13)) ++text, ++from;
        m.write<uint32_t>(p->guest + kRecCur, from);
        return text ? *text : 0;
    };
    if (skip(m.read<uint32_t>(p->guest + kRecCur)) != '[') return raise(c, *p, XPATH_INVALID_PREDICATE_ERROR);
    skip(m.read<uint32_t>(p->guest + kRecCur) + 1);
    const uint32_t at = m.read<uint32_t>(p->guest + kRecValue);
    if (!at || m.read<uint32_t>(at) != XPATH_LOCATIONSET) return raise(c, *p, XPATH_INVALID_TYPE);
    popValue(c, *p);
    const std::vector<uint32_t> places = setWords(c, m.read<uint32_t>(at + kObjectUser));
    const uint32_t context = p->context->guest;
    const uint32_t node = places.empty() ? 0 : m.read<uint32_t>(places.front() + kObjectUser);
    m.write<uint32_t>(context + kPathNode, node);
    m.write<uint32_t>(context + 68, static_cast<uint32_t>(places.size()));
    m.write<uint32_t>(context + 72, places.empty() ? 0 : 1);
    if (node) {
        const uint32_t one = newObject(c, XPATH_NODESET), set = newSet(c, 10);
        writeSet(c, set, {node});
        if (one) m.write<uint32_t>(one + kObjectSet, set);
        std::vector<uint32_t> words = valuesOf(c, *p);
        words.push_back(one);
        writeValues(c, *p, words);
    }
    onPath(c, *p, Needs::Document, false, [&](xmlXPathParserContextPtr h) {
        evaluateExpression(h);
        if (h->error == XPATH_EXPRESSION_OK) xmlXPathErr(h, XPATH_INVALID_PREDICATE_ERROR);
        return 0;
    });
    freeObject(c, at, true);
}
// An object from two others, or a node and one.
struct Given {
    xmlXPathObjectPtr const obj;
    explicit Given(Call& c) : obj(hostObject(c, c.word())) {}
    ~Given() {
        if (obj) xmlXPathFreeObject(obj);
    }
};
// Whether two are one range, which a set has only once.
bool sameRange(Call& c, uint32_t a, uint32_t b) {
    if (a == b) return true;
    GuestMemory& m = c.m();
    if (!c.holds(a, kXPathObjectSize) || !c.holds(b, kXPathObjectSize)) return false;
    if (m.read<uint32_t>(a) != XPATH_RANGE || m.read<uint32_t>(b) != XPATH_RANGE) return false;
    return !memcmp(m.host(a + kObjectUser), m.host(b + kObjectUser), 16);
}
void addLocation(Call& c, uint32_t set, uint32_t value) {
    if (!c.holds(set, kLocationsSize) || !value) return;
    std::vector<uint32_t> words = setWords(c, set);
    for (uint32_t w : words)
        if (sameRange(c, w, value)) return freeObject(c, value, true);
    words.push_back(value);
    writeSet(c, set, words);
}

const Entry kPathEntries[] = {
    // ---- an evaluation
    {"_xmlXPathNewParserContext", [](Call& c) {
         const uint32_t text = c.word();
         XPathCtx* x = xpathAt(c, c.word());
         xmlXPathParserContextPtr h = xmlXPathNewParserContext(nullptr, x ? x->host : nullptr);
         if (!h) return c.ret(0);
         // It has no room for a value until it is first evaluated.
         if (!h->valueTab) {
             h->valueTab = static_cast<xmlXPathObjectPtr*>(xmlMalloc(10 * sizeof(xmlXPathObjectPtr)));
             h->valueMax = 10;
         }
         PathRec* p = newPath(c, h, x);
         if (!p) {
             xmlXPathFreeParserContext(h);
             return c.ret(0);
         }
         p->own = true;
         c.m().write<uint32_t>(p->guest + kRecCur, text);
         c.m().write<uint32_t>(p->guest + kRecBase, text);
         showCompiled(c, *p);
         c.ret(p->guest);
     }},
    {"_xmlXPathFreeParserContext", [](Call& c) {
         PathRec* p = pathAt(c, c.word());
         if (!p || !p->own) return;
         for (uint32_t w : valuesOf(c, *p)) freeObject(c, w, true);
         writeValues(c, *p, {});
         readPath(c, *p);
         xmlXPathFreeParserContext(p->host);
         dropPath(c, *p);
     }},
    {"_xmlXPathEvalExpr", path<evaluateExpression, Needs::Document>},
    {"_xmlXPathParseName", path<xmlXPathParseName>},
    {"_xmlXPathParseNCName", path<xmlXPathParseNCName>},
    {"_xmlXPathErr", [](Call& c) {
         PathRec* p = pathAt(c, c.word());
         const int code = c.integer();
         if (p) raise(c, *p, code);
         else xmlXPathErr(nullptr, code);
     }},
    {"_xmlXPatherror", [](Call& c) {
         PathRec* p = pathAt(c, c.word());
         c.word();
         c.word();
         const int code = c.integer();
         if (p) raise(c, *p, code);
         else xmlXPathErr(nullptr, code);
     }},
    {"_xmlXPathEvaluatePredicateResult", [](Call& c) {
         PathRec* p = pathAt(c, c.word());
         Given of(c);
         c.ret(p ? onPath(c, *p, Needs::Values, false, [&](xmlXPathParserContextPtr h) {
             return xmlXPathEvaluatePredicateResult(h, of.obj);
         }) : 0);
     }},

    // ---- its values
    {"_valuePop", [](Call& c) {
         PathRec* p = pathAt(c, c.word());
         c.ret(p ? popValue(c, *p) : 0);
     }},
    {"_valuePush", [](Call& c) {
         PathRec* p = pathAt(c, c.word());
         const uint32_t value = c.word();
         if (!p) return c.ret(-1);
         if (!value) {
             // As good as said that there was no memory for it.
             c.m().write<uint32_t>(p->guest + kRecError, XPATH_MEMORY_ERROR);
             return c.ret(-1);
         }
         std::vector<uint32_t> words = valuesOf(c, *p);
         c.ret(static_cast<uint32_t>(words.size()));
         words.push_back(value);
         writeValues(c, *p, words);
     }},
    {"_xmlXPathPopBoolean", path<xmlXPathPopBoolean>},
    {"_xmlXPathPopNumber", path<xmlXPathPopNumber>},
    {"_xmlXPathPopString", path<xmlXPathPopString>},
    {"_xmlXPathPopNodeSet", [](Call& c) { popInside(c, kObjectSet, XPATH_NODESET, XPATH_XSLT_TREE); }},
    {"_xmlXPathPopExternal", [](Call& c) { popInside(c, kObjectUser, XPATH_USERS, XPATH_USERS); }},
    {"_xmlXPathAddValues", path<xmlXPathAddValues>},
    {"_xmlXPathSubValues", path<xmlXPathSubValues>},
    {"_xmlXPathMultValues", path<xmlXPathMultValues>},
    {"_xmlXPathDivValues", path<xmlXPathDivValues>},
    {"_xmlXPathModValues", path<xmlXPathModValues>},
    {"_xmlXPathValueFlipSign", path<xmlXPathValueFlipSign>},
    {"_xmlXPathCompareValues", path<xmlXPathCompareValues>},
    {"_xmlXPathEqualValues", path<xmlXPathEqualValues>},
    {"_xmlXPathNotEqualValues", path<xmlXPathNotEqualValues>},
    {"_xmlXPathRoot", path<xmlXPathRoot>},

    // ---- the functions of expressions
    {"_xmlXPathBooleanFunction", path<xmlXPathBooleanFunction>},
    {"_xmlXPathCeilingFunction", path<xmlXPathCeilingFunction>},
    {"_xmlXPathConcatFunction", path<xmlXPathConcatFunction>},
    {"_xmlXPathContainsFunction", path<xmlXPathContainsFunction>},
    {"_xmlXPathCountFunction", path<xmlXPathCountFunction>},
    {"_xmlXPathFalseFunction", path<xmlXPathFalseFunction>},
    {"_xmlXPathFloorFunction", path<xmlXPathFloorFunction>},
    {"_xmlXPathIdFunction", path<xmlXPathIdFunction, Needs::Document>},
    {"_xmlXPathLangFunction", path<xmlXPathLangFunction>},
    {"_xmlXPathLastFunction", path<xmlXPathLastFunction>},
    {"_xmlXPathLocalNameFunction", path<xmlXPathLocalNameFunction>},
    {"_xmlXPathNamespaceURIFunction", path<xmlXPathNamespaceURIFunction>},
    {"_xmlXPathNormalizeFunction", path<xmlXPathNormalizeFunction>},
    {"_xmlXPathNotFunction", path<xmlXPathNotFunction>},
    {"_xmlXPathNumberFunction", path<xmlXPathNumberFunction>},
    {"_xmlXPathPositionFunction", path<xmlXPathPositionFunction>},
    {"_xmlXPathRoundFunction", path<xmlXPathRoundFunction>},
    {"_xmlXPathStartsWithFunction", path<xmlXPathStartsWithFunction>},
    {"_xmlXPathStringFunction", path<xmlXPathStringFunction>},
    {"_xmlXPathStringLengthFunction", path<xmlXPathStringLengthFunction>},
    {"_xmlXPathSubstringAfterFunction", path<xmlXPathSubstringAfterFunction>},
    {"_xmlXPathSubstringBeforeFunction", path<xmlXPathSubstringBeforeFunction>},
    {"_xmlXPathSubstringFunction", path<xmlXPathSubstringFunction>},
    {"_xmlXPathSumFunction", path<xmlXPathSumFunction>},
    {"_xmlXPathTranslateFunction", path<xmlXPathTranslateFunction>},
    {"_xmlXPathTrueFunction", path<xmlXPathTrueFunction>},
    {"_ios32_xml_path_name", builtIn},
    {"_ios32_xml_path_escape_uri", builtIn},
    {"_ios32_xml_path_range", builtIn},
    {"_ios32_xml_path_range_inside", builtIn},
    {"_ios32_xml_path_string_range", builtIn},
    {"_ios32_xml_path_start_point", builtIn},
    {"_ios32_xml_path_end_point", builtIn},
    {"_ios32_xml_path_here", builtIn},
    {"_ios32_xml_path_origin", builtIn},

    // ---- the guest's
    {"_xmlXPathRegisterFunc", [](Call& c) { newFunction(c, false); }},
    {"_xmlXPathRegisterFuncNS", [](Call& c) { newFunction(c, true); }},
    {"_xmlXPathRegisteredFuncsCleanup", tabled<xmlXPathRegisteredFuncsCleanup>},
    {"_xmlXPathRegisterAllFunctions", tabled<xmlXPathRegisterAllFunctions>},
    {"_xmlXPathRegisterFuncLookup", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const uint32_t words[2] = {c.word(), c.word()};
         if (x) memcpy(c.m().host(x->guest + kPathFunctionLookup), words, sizeof words);
     }},
    {"_xmlXPathRegisterVariableLookup", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const uint32_t words[2] = {c.word(), c.word()};
         if (x) memcpy(c.m().host(x->guest + kPathVariableLookup), words, sizeof words);
     }},
    {"_xmlXPathFunctionLookup", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const xmlChar* name = c.text();
         if (!x) return c.ret(0);
         // Asked for twice, as it is by libxml2: by the name, and then as one
         // of no namespace.
         const uint32_t fn = askByName(c, *x, kPathFunctionLookup, name, nullptr);
         c.ret(fn ? fn : functionNamed(c, *x, name, nullptr));
     }},
    {"_xmlXPathFunctionLookupNS", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const xmlChar* name = c.text();
         const xmlChar* uri = c.text();
         c.ret(x ? functionNamed(c, *x, name, uri) : 0);
     }},
    {"_xmlXPathVariableLookup", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const xmlChar* name = c.text();
         if (!x) return c.ret(0);
         if (c.m().read<uint32_t>(x->guest + kPathVariableLookup))
             return c.ret(askByName(c, *x, kPathVariableLookup, name, nullptr));
         x->host->varLookupFunc = nullptr;
         c.ret(showObject(c, xmlXPathVariableLookup(x->host, name)));
     }},
    {"_xmlXPathVariableLookupNS", [](Call& c) {
         XPathCtx* x = xpathAt(c, c.word());
         const xmlChar* name = c.text();
         const xmlChar* uri = c.text();
         if (!x) return c.ret(0);
         if (const uint32_t got = askByName(c, *x, kPathVariableLookup, name, uri)) return c.ret(got);
         if (c.b.ended) return;
         x->host->varLookupFunc = nullptr;
         c.ret(showObject(c, xmlXPathVariableLookupNS(x->host, name, uri)));
     }},

    // ---- axes
    {"_xmlXPathNextAncestor", step<xmlXPathNextAncestor>},
    {"_xmlXPathNextAncestorOrSelf", step<xmlXPathNextAncestorOrSelf>},
    {"_xmlXPathNextAttribute", step<xmlXPathNextAttribute>},
    {"_xmlXPathNextChild", step<xmlXPathNextChild>},
    {"_xmlXPathNextDescendant", step<xmlXPathNextDescendant>},
    {"_xmlXPathNextDescendantOrSelf", step<xmlXPathNextDescendantOrSelf>},
    {"_xmlXPathNextFollowing", step<xmlXPathNextFollowing>},
    {"_xmlXPathNextFollowingSibling", step<xmlXPathNextFollowingSibling>},
    {"_xmlXPathNextNamespace", step<xmlXPathNextNamespace>},
    {"_xmlXPathNextParent", step<xmlXPathNextParent>},
    {"_xmlXPathNextPreceding", step<xmlXPathNextPreceding>},
    {"_xmlXPathNextPrecedingSibling", step<xmlXPathNextPrecedingSibling>},
    {"_xmlXPathNextSelf", step<xmlXPathNextSelf>},
    {"_xmlXPathIsNodeType", is<xmlXPathIsNodeType>, true},

    // ---- objects and sets
    {"_xmlXPathNewValueTree", [](Call& c) {
         const uint32_t tree = c.word(), at = newObject(c, XPATH_XSLT_TREE), set = newSet(c, tree ? 10 : 0);
         if (!at) return c.ret(0);
         if (tree) writeSet(c, set, {tree});
         c.m().write<uint32_t>(at + kObjectSet, set);
         c.m().write<uint32_t>(at + kObjectBool, 1);
         c.m().write<uint32_t>(at + kObjectUser, tree);
         c.ret(at);
     }},
    {"_xmlXPathWrapExternal", [](Call& c) {
         const uint32_t what = c.word(), at = newObject(c, XPATH_USERS);
         if (at) c.m().write<uint32_t>(at + kObjectUser, what);
         c.ret(at);
     }},
    {"_xmlXPathDistinct", ofOneSet<xmlXPathDistinct>},
    {"_xmlXPathDistinctSorted", ofOneSet<xmlXPathDistinctSorted>},
    {"_xmlXPathLeading", twoSets<xmlXPathLeading>},
    {"_xmlXPathLeadingSorted", twoSets<xmlXPathLeadingSorted>},
    {"_xmlXPathTrailing", twoSets<xmlXPathTrailing>},
    {"_xmlXPathTrailingSorted", twoSets<xmlXPathTrailingSorted>},
    {"_xmlXPathNodeLeading", byNode<xmlXPathNodeLeading>},
    {"_xmlXPathNodeLeadingSorted", byNode<xmlXPathNodeLeadingSorted>},
    {"_xmlXPathNodeTrailing", byNode<xmlXPathNodeTrailing>},
    {"_xmlXPathNodeTrailingSorted", byNode<xmlXPathNodeTrailingSorted>},
    {"_xmlXPathNodeSetAddNs", [](Call& c) {
         const uint32_t at = c.word();
         xmlNodePtr node = c.node();
         xmlNsPtr ns = c.ns();
         if (!c.holds(at, kNodeSetSize) || !node || node->type != XML_ELEMENT_NODE || !ns) return c.ret(-1);
         std::vector<uint32_t> words = setWords(c, at);
         for (uint32_t w : words)
             if (Slot* s = c.b.find(w, kNsOnly)) {
                 auto* one = static_cast<xmlNsPtr>(s->host);
                 if (reinterpret_cast<xmlNodePtr>(one->next) == node && xmlStrEqual(one->prefix, ns->prefix))
                     return c.ret(0);
             }
         xmlNodeSetPtr one = xmlXPathNodeSetCreate(nullptr);
         const int rc = xmlXPathNodeSetAddNs(one, node, ns);
         for (uint32_t w : takeNodes(c, one)) words.push_back(w);
         if (one) xmlXPathFreeNodeSet(one);
         writeSet(c, at, words);
         c.ret(rc);
     }},
    {"_xmlXPathNodeSetFreeNs", [](Call& c) {
         Slot* s = c.b.find(c.word(), kNsOnly);
         if (!s || !s->loose) return;
         auto* ns = static_cast<xmlNsPtr>(s->host);
         c.b.release(s);
         xmlXPathNodeSetFreeNs(ns);
     }},
    {"_xmlXPathDebugDumpObject", [](Call& c) {
         const uint32_t handle = c.word();
         Given of(c);
         const int depth = c.integer();
         onStream(c, handle, [&](FILE* f) {
             xmlXPathDebugDumpObject(f, of.obj, depth);
             return 0;
         });
     }},
    {"_xmlXPathDebugDumpCompExpr", [](Call& c) {
         const uint32_t handle = c.word();
         Handle* h = c.handle(What::XPathComp);
         const int depth = c.integer();
         if (!h) return;
         onStream(c, handle, [&](FILE* f) {
             xmlXPathDebugDumpCompExpr(f, static_cast<xmlXPathCompExprPtr>(h->host), depth);
             return 0;
         });
     }},

    // ---- XPointer
    {"_xmlXPtrNewContext", [](Call& c) {
         const uint32_t doc = c.word(), here = c.word(), origin = c.word();
         c.b.find(doc, kDocOnly);
         const uint32_t at = newXPath(c, newPointerContext(), doc);
         if (at) {
             c.m().write<uint32_t>(at + kPathHere, here);
             c.m().write<uint32_t>(at + kPathOrigin, origin);
         }
         c.ret(at);
     }},
    {"_xmlXPtrEval", [](Call& c) {
         const xmlChar* text = c.text();
         XPathCtx* x = xpathAt(c, c.word());
         if (!x || !text) return c.ret(0);
         c.ret(showObject(c, evaluate(c, *x, false, [&](xmlXPathContextPtr h) { return evaluatePointer(text, h); })));
     }},
    {"_xmlXPtrRangeToFunction", [](Call& c) {
         // `range-to` is a part of an expression, and as a function an error.
         if (PathRec* p = pathAt(c, c.word())) raise(c, *p, XPATH_EXPR_ERROR);
     }},
    {"_xmlXPtrEvalRangePredicate", rangePredicate},
    {"_xmlXPtrNewRange", [](Call& c) {
         const uint32_t from = c.word();
         const int start = c.integer();
         const uint32_t to = c.word();
         const int end = c.integer();
         c.ret(from && to && start >= 0 && end >= 0 ? newRange(c, from, start, to, end) : 0);
     }},
    {"_xmlXPtrNewRangePoints", [](Call& c) {
         const End from = endAt(c, c.word(), false), to = endAt(c, c.word(), false);
         c.ret(from.node && to.node ? newRange(c, from.node, from.index, to.node, to.index) : 0);
     }},
    {"_xmlXPtrNewRangePointNode", [](Call& c) {
         const End from = endAt(c, c.word(), false);
         const uint32_t to = c.word();
         c.ret(from.node && to ? newRange(c, from.node, from.index, to, -1) : 0);
     }},
    {"_xmlXPtrNewRangeNodePoint", [](Call& c) {
         const uint32_t from = c.word();
         const End to = endAt(c, c.word(), false);
         c.ret(from && to.node ? newRange(c, from, -1, to.node, to.index) : 0);
     }},
    {"_xmlXPtrNewRangeNodes", [](Call& c) {
         const uint32_t from = c.word(), to = c.word();
         c.ret(from && to ? newRange(c, from, -1, to, -1) : 0);
     }},
    {"_xmlXPtrNewRangeNodeObject", [](Call& c) {
         const uint32_t from = c.word();
         const End to = endAt(c, c.word(), true);
         c.ret(from && to.node ? newRange(c, from, -1, to.node, to.index) : 0);
     }},
    {"_xmlXPtrNewCollapsedRange", [](Call& c) {
         const uint32_t from = c.word();
         c.ret(from ? newRange(c, from, -1, 0, -1) : 0);
     }},
    {"_xmlXPtrNewLocationSetNodes", [](Call& c) {
         const uint32_t from = c.word(), to = c.word();
         c.ret(from ? newLocations(c, {newRange(c, from, -1, to, -1)}) : 0);
     }},
    {"_xmlXPtrNewLocationSetNodeSet", [](Call& c) {
         const uint32_t set = c.word();
         std::vector<uint32_t> ranges;
         for (uint32_t w : setWords(c, set))
             if (const uint32_t range = newRange(c, w, -1, 0, -1)) ranges.push_back(range);
         c.ret(set ? newLocations(c, ranges) : newObject(c, XPATH_LOCATIONSET));
     }},
    {"_xmlXPtrLocationSetCreate", [](Call& c) {
         const uint32_t value = c.word(), at = newSet(c, value ? 10 : 0);
         if (value) writeSet(c, at, {value});
         c.ret(at);
     }},
    {"_xmlXPtrLocationSetAdd", [](Call& c) {
         const uint32_t set = c.word();
         addLocation(c, set, c.word());
     }},
    {"_xmlXPtrLocationSetMerge", [](Call& c) {
         const uint32_t set = c.word();
         for (uint32_t w : set ? setWords(c, c.word()) : std::vector<uint32_t>()) addLocation(c, set, w);
         c.ret(set);
     }},
    {"_xmlXPtrLocationSetDel", [](Call& c) {
         const uint32_t set = c.word(), value = c.word();
         std::vector<uint32_t> words = setWords(c, set);
         auto it = std::find(words.begin(), words.end(), value);
         if (it == words.end()) return;
         words.erase(it);
         writeSet(c, set, words);
     }},
    {"_xmlXPtrLocationSetRemove", [](Call& c) {
         const uint32_t set = c.word(), i = c.word();
         std::vector<uint32_t> words = setWords(c, set);
         if (i >= words.size()) return;
         words.erase(words.begin() + static_cast<long>(i));
         writeSet(c, set, words);
     }},
    {"_xmlXPtrFreeLocationSet", [](Call& c) {
         const uint32_t set = c.word();
         for (uint32_t w : setWords(c, set)) freeObject(c, w, true);
         freeSet(c, set);
     }},
    {"_xmlXPtrWrapLocationSet", [](Call& c) {
         const uint32_t set = c.word(), at = newObject(c, XPATH_LOCATIONSET);
         if (at) c.m().write<uint32_t>(at + kObjectUser, set);
         c.ret(at);
     }},
    {"_xmlXPtrBuildNodeList", [](Call& c) {
         Given of(c);
         c.show(of.obj ? copyPlaces(c, of.obj) : nullptr);
     }},
};

}  // namespace

}  // namespace ios32

#pragma clang diagnostic pop
