// Part of core/src/bridge/xml_bridge.mm: XPointer's places in the text of an expression -- the functions that make a range, a point or a set of those, and `range-to`.

// Points and ranges are deprecated of the host's, and not of the guest's.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

namespace ios32 {

namespace {

// The host's evaluator takes a set of places as it always did: it filters
// one, refuses it where nodes are wanted and lets it be the answer. What was
// taken out of the library is what makes one. Its functions are still there
// by name, and say that there is no memory; and `range-to`, which is a step of
// a path and no function, comes to nothing. So the functions are put in place
// of the host's here, and a text with a `range-to` in it is spelt otherwise
// for the host to read, with a function there. iOS 16's library is the first
// without them.

// ---- places of the host's

// Whether a node is one of those a place among children is counted by.
bool isCounted(const xmlNode* n) {
    return n->type == XML_ELEMENT_NODE || n->type == XML_DOCUMENT_NODE || n->type == XML_HTML_DOCUMENT_NODE;
}
int countedIn(const xmlNode* n) {
    int all = 0;
    for (const xmlNode* child = n->children; child; child = child->next) all += isCounted(child);
    return all;
}
// The text of a node that has one: of an attribute and a document that word
// is something else.
const xmlChar* contentOf(const xmlNode* n) {
    switch (n->type) {
        case XML_TEXT_NODE:
        case XML_CDATA_SECTION_NODE:
        case XML_ENTITY_REF_NODE:
        case XML_PI_NODE:
        case XML_COMMENT_NODE: return n->content;
        default: return nullptr;
    }
}

xmlXPathObjectPtr newPlace(xmlXPathObjectType type, xmlNodePtr from, int start, xmlNodePtr to = nullptr, int end = 0) {
    xmlXPathObjectPtr obj = xmlXPathNewBoolean(0);
    if (!obj) return nullptr;
    obj->type = type;
    obj->user = from;
    obj->index = start;
    obj->user2 = to;
    obj->index2 = end;
    return obj;
}
xmlXPathObjectPtr newPoint(xmlNodePtr node, int index) {
    return node && index >= 0 ? newPlace(XPATH_POINT, node, index) : nullptr;
}
// From what is first to what is after it. Of whole nodes the index is -1.
xmlXPathObjectPtr newSpan(xmlNodePtr from, int start, xmlNodePtr to, int end) {
    for (xmlNodePtr n : {from, to})
        if (n && n->type == XML_NAMESPACE_DECL) return nullptr;
    if (from && to && (from == to ? start > end : xmlXPathCmpNodes(from, to) == -1)) {
        std::swap(from, to);
        std::swap(start, end);
    }
    return newPlace(XPATH_RANGE, from, start, to, end);
}
xmlXPathObjectPtr newSpanWithin(xmlNodePtr from, int start, xmlNodePtr to, int end) {
    return from && to && start >= 0 && end >= 0 ? newSpan(from, start, to, end) : nullptr;
}

// The same range is in a set only once.
void addOnce(Locations* set, xmlXPathObjectPtr place) {
    if (!place) return;
    for (int i = 0; i < set->locNr; ++i) {
        const xmlXPathObjectPtr one = set->locTab[i];
        if (one->type == XPATH_RANGE && place->type == XPATH_RANGE && one->user == place->user &&
            one->index == place->index && one->user2 == place->user2 && one->index2 == place->index2)
            return xmlXPathFreeObject(place);
    }
    addPlace(set, place);
}
void pushPlaces(xmlXPathParserContextPtr h, Locations* set) {
    const xmlXPathObjectPtr obj = newPlace(XPATH_LOCATIONSET, nullptr, 0);
    if (obj) obj->user = set;
    valuePush(h, obj);
}

// ---- the functions

// Takes the last value off the stack: a set of places, or of nodes, each of
// which is one then.
bool takePlaces(xmlXPathParserContextPtr h, Locations*& set) {
    if (!h->value || (h->value->type != XPATH_NODESET && h->value->type != XPATH_LOCATIONSET)) {
        xmlXPathErr(h, XPATH_INVALID_TYPE);
        return false;
    }
    xmlXPathObjectPtr obj = valuePop(h);
    if (obj->type == XPATH_LOCATIONSET) {
        set = static_cast<Locations*>(obj->user);
    } else if (obj->nodesetval) {
        set = newLocationSet();
        for (int i = 0; i < obj->nodesetval->nodeNr; ++i) addOnce(set, newSpan(obj->nodesetval->nodeTab[i], -1, nullptr, -1));
    } else {
        set = nullptr;
    }
    xmlXPathFreeObject(obj);
    return true;
}

// A function of one such set, which makes a place of each of its places --
// or refuses one, and there is no answer then.
template <bool (*make)(xmlXPathParserContextPtr, xmlXPathObjectPtr, Locations*)>
void ofPlaces(xmlXPathParserContextPtr h, int nargs) {
    if (nargs != 1) return xmlXPathErr(h, XPATH_INVALID_ARITY);
    if (h->valueNr <= h->valueFrame) return xmlXPathErr(h, XPATH_STACK_ERROR);
    Locations* given = nullptr;
    if (!takePlaces(h, given)) return;
    Locations* const made = newLocationSet();
    for (int i = 0; given && i < given->locNr; ++i)
        if (!make(h, given->locTab[i], made)) return xmlXPathErr(h, XPTR_SYNTAX_ERROR);
    pushPlaces(h, made);
}

// What is around a place, its node included.
bool aroundPlace(xmlXPathParserContextPtr h, xmlXPathObjectPtr place, Locations* made) {
    auto* const node = static_cast<xmlNodePtr>(place->user);
    if (!h->context->doc) return true;
    if (place->type == XPATH_POINT) {
        addOnce(made, newSpanWithin(node, place->index, node, place->index));
    } else if (place->type == XPATH_RANGE && place->user2) {
        addOnce(made, newSpanWithin(node, place->index, static_cast<xmlNodePtr>(place->user2), place->index2));
    } else if (place->type == XPATH_RANGE && node) {
        switch (node->type) {
            case XML_ATTRIBUTE_NODE: addOnce(made, newSpanWithin(node, 0, node, countedIn(node))); break;
            case XML_DOCUMENT_NODE:
            case XML_HTML_DOCUMENT_NODE:
                if (node == reinterpret_cast<xmlNodePtr>(h->context->doc))
                    addOnce(made, newSpanWithin(node, 0, node, countedIn(node)));
                break;
            case XML_ELEMENT_NODE:
            case XML_TEXT_NODE:
            case XML_CDATA_SECTION_NODE:
            case XML_ENTITY_REF_NODE:
            case XML_PI_NODE:
            case XML_COMMENT_NODE:
            case XML_NOTATION_NODE: {
                int index = 1;
                for (const xmlNode* n = node; n; n = n->prev) index += isCounted(n);
                addOnce(made, newSpanWithin(node->parent, index - 1, node->parent, index + 1));
                break;
            }
            default: break;
        }
    }
    return true;
}
// All there is in a place.
bool insidePlace(xmlXPathParserContextPtr h, xmlXPathObjectPtr place, Locations* made) {
    auto* const node = static_cast<xmlNodePtr>(place->user);
    if (!h->context->doc || !node || !isPlace(place->type)) return true;
    if (place->type == XPATH_RANGE && place->user2) {
        addOnce(made, newSpanWithin(node, place->index, static_cast<xmlNodePtr>(place->user2), place->index2));
        return true;
    }
    switch (node->type) {
        case XML_TEXT_NODE:
        case XML_CDATA_SECTION_NODE:
        case XML_PI_NODE:
        case XML_COMMENT_NODE: addOnce(made, newSpanWithin(node, 0, node, xmlStrlen(node->content))); break;
        case XML_ELEMENT_NODE:
        case XML_ATTRIBUTE_NODE:
        case XML_ENTITY_REF_NODE:
        case XML_DOCUMENT_NODE:
        case XML_HTML_DOCUMENT_NODE:
        case XML_NOTATION_NODE: addOnce(made, newSpanWithin(node, 0, node, countedIn(node))); break;
        default: break;
    }
    return true;
}
// An end of a place, of which an attribute has none.
template <bool last>
bool endOfPlace(xmlXPathParserContextPtr, xmlXPathObjectPtr place, Locations* made) {
    if (place->type == XPATH_POINT) {
        addOnce(made, newPoint(static_cast<xmlNodePtr>(place->user), place->index));
    } else if (place->type == XPATH_RANGE) {
        auto* const node = static_cast<xmlNodePtr>(last ? place->user2 : place->user);
        if (!node) return true;
        if (node->type == XML_ATTRIBUTE_NODE || node->type == XML_NAMESPACE_DECL) return false;
        addOnce(made, newPoint(node, last ? place->index2 : place->index));
    }
    return true;
}

// One of the two nodes a context is told of.
template <xmlNodePtr xmlXPathContext::* node>
void toldNode(xmlXPathParserContextPtr h, int nargs) {
    if (nargs) return xmlXPathErr(h, XPATH_INVALID_ARITY);
    if (h->valueNr < h->valueFrame) return xmlXPathErr(h, XPATH_STACK_ERROR);
    if (!(h->context->*node)) return xmlXPathErr(h, XPTR_SYNTAX_ERROR);
    Locations* const set = newLocationSet();
    addOnce(set, newSpan(h->context->*node, -1, nullptr, -1));
    pushPlaces(h, set);
}

// ---- string-range()
//
// A place in text is a node and which of its bytes, from 1. The search goes
// from one node with text to the next in the document's order, and a string
// that is found may begin in one and end in another.

struct Spot {
    xmlNodePtr node = nullptr;
    int index = 0;
};
// The next node an expression could be about, down first.
xmlNodePtr nextNode(xmlNodePtr n) {
    while (n && n->type != XML_NAMESPACE_DECL) {
        if (n->children) {
            n = n->children;
        } else {
            while (n && !n->next) n = n->parent;
            if (!n) return nullptr;
            n = n->next;
        }
        // Past a reference to an entity, and not into it.
        while (n && n->type == XML_ENTITY_REF_NODE) {
            while (n && !n->next) n = n->parent;
            if (n) n = n->next;
        }
        if (n && (isCounted(n) || n->type == XML_TEXT_NODE || n->type == XML_CDATA_SECTION_NODE)) return n;
    }
    return nullptr;
}
xmlNodePtr countedChild(xmlNodePtr n, int which) {
    n = n->children;
    for (int at = 0; n; n = n->next)
        if (isCounted(n) && ++at == which) break;
    return n;
}
// So many bytes on, from the first text there is at a spot or after it.
bool advance(Spot& spot, int64_t bytes) {
    xmlNodePtr n = spot.node;
    if (!n || n->type == XML_NAMESPACE_DECL) return false;
    int at = spot.index;
    while (bytes >= 0) {
        while (n && isCounted(n)) {
            n = at > 0 ? countedChild(n, at) : nextNode(n);
            at = 0;
        }
        if (!n) {
            spot = {};
            return false;
        }
        if (!at) at = 1;
        if (!bytes) {
            spot = {n, at};
            return true;
        }
        const int size = xmlStrlen(contentOf(n));
        at = std::min(at, size);
        if (at + bytes < size) {
            spot = {n, at + static_cast<int>(bytes)};
            return true;
        }
        bytes -= size - at;
        n = nextNode(n);
        at = 0;
    }
    return false;
}
// To the end of the last text in it.
void toLast(Spot& spot) {
    xmlNodePtr n = spot.node;
    if (!n || n->type == XML_NAMESPACE_DECL) return;
    if (isCounted(n) && spot.index > 0) n = countedChild(n, spot.index);
    while (n && n->last) n = n->last;
    if (n && contentOf(n)) spot = {n, xmlStrlen(contentOf(n))};
}
// Whether the string is there, and where it ends then.
bool matches(const xmlChar* string, Spot from, Spot& end) {
    if (!end.node || end.node->type == XML_NAMESPACE_DECL) return true;
    xmlNodePtr n = from.node;
    int at = from.index - 1;
    for (int left = xmlStrlen(string); left > 0; at = 0) {
        if (n == end.node && at + left > end.index) return false;
        if (const xmlChar* text = contentOf(n)) {
            const int here = std::min(left, xmlStrlen(text) - at);
            if (xmlStrncmp(text + at, string, here)) return false;
            if (here == left) {
                end = {n, at + left};
                return true;
            }
            string += here;
            left -= here;
        }
        n = nextNode(n);
        if (!n) return false;
    }
    return true;
}
bool search(const xmlChar* string, Spot& start, Spot& end) {
    if (!string || !start.node || start.node->type == XML_NAMESPACE_DECL) return false;
    int at = start.index - 1;
    for (xmlNodePtr n = start.node; n; at = 1) {
        if (const xmlChar* text = contentOf(n)) {
            const int size = xmlStrlen(text);
            while (at <= size) {
                // Nothing at all is found before each letter and after the last.
                if (!*string) {
                    start = end = {n, at + 1};
                    return true;
                }
                const xmlChar* first = xmlStrchr(text + at, *string);
                if (!first) {
                    at = size + 1;
                    break;
                }
                at = static_cast<int>(first - text) + 1;
                if (matches(string, {n, at}, end)) {
                    start = {n, at};
                    return true;
                }
            }
        }
        if (n == end.node && at >= end.index) return false;
        // The first letter of the nodes after it is not looked at: it never was.
        n = nextNode(n);
    }
    return false;
}

void stringRange(xmlXPathParserContextPtr h, int nargs) {
    if (nargs < 2 || nargs > 4) return xmlXPathErr(h, XPATH_INVALID_ARITY);
    // Where in what is found the range begins, and how long it is.
    int from = 0, length = 0;
    for (int which = nargs; which > 2; --which) {
        if (!h->value || h->value->type != XPATH_NUMBER) return xmlXPathErr(h, XPATH_INVALID_TYPE);
        xmlXPathObjectPtr number = valuePop(h);
        // As a device makes an int of what does not fit in one.
        const double v = number->floatval;
        (which == 4 ? length : from) = v != v ? 0 : static_cast<int>(std::clamp(v, -2147483648.0, 2147483647.0));
        xmlXPathFreeObject(number);
    }
    if (!h->value || h->value->type != XPATH_STRING) return xmlXPathErr(h, XPATH_INVALID_TYPE);
    xmlXPathObjectPtr string = valuePop(h);
    Locations *given = nullptr, *const made = newLocationSet();
    if (takePlaces(h, given)) {
        for (int i = 0; given && i < given->locNr; ++i) {
            const xmlXPathObjectPtr place = given->locTab[i];
            Spot start;
            if (isPlace(place->type)) start = {static_cast<xmlNodePtr>(place->user), std::max(place->index, 0)};
            Spot last = start;
            advance(start, 0);
            toLast(last);
            for (Spot end = last; search(string->stringval, start, end); end = last) {
                if (nargs == 2) {
                    addOnce(made, newSpanWithin(start.node, start.index, end.node, end.index));
                } else if (advance(start, int64_t{from} - 1)) {
                    Spot to = nargs == 3 ? end : start;
                    if (nargs == 4 && length > 0) --to.index;
                    if (nargs == 3 || length <= 0 || advance(to, length))
                        addOnce(made, newSpanWithin(start.node, start.index, to.node, to.index));
                }
                // On from the last letter of what was found, or after it if that
                // is all there is: the library of then finds a single letter
                // again and again, and never comes back.
                start = end;
                if (xmlStrlen(string->stringval) < 2) ++start.index;
            }
        }
        pushPlaces(h, made);
    }
    xmlXPathFreeObject(string);
}

// A context of the host's with all of them in it.
xmlXPathContextPtr newPointerContext() {
    const xmlXPathContextPtr h = xmlXPtrNewContext(nullptr, nullptr, nullptr);
    if (!h) return h;
    static constexpr struct {
        const char* name;
        xmlXPathFunction function;
    } kAll[] = {
        {"range", ofPlaces<aroundPlace>},
        {"range-inside", ofPlaces<insidePlace>},
        {"string-range", stringRange},
        {"start-point", ofPlaces<endOfPlace<false>>},
        {"end-point", ofPlaces<endOfPlace<true>>},
        {"here", toldNode<&xmlXPathContext::here>},
        {" origin", toldNode<&xmlXPathContext::origin>},  // as it is there
    };
    for (const auto& one : kAll) {
        // A name that is taken stays what it is until it is given up.
        xmlXPathRegisterFunc(h, BAD_CAST one.name, nullptr);
        xmlXPathRegisterFunc(h, BAD_CAST one.name, one.function);
    }
    return h;
}

// ---- range-to
//
// `P/range-to(E)` is, for each node or place of P, the range from there to
// what E is there. The host reads `count(P, "...", n)` for it, where n says
// which expression E is: count() is the one function whose argument is left in
// the order it was found in.

constexpr const char kRangeTo[] = "ios32:range-to";

// Text with, for each letter, where in the program's it is from.
struct Spelt {
    std::string text;
    std::vector<int> from;
    void add(std::string_view more, int at) {
        text += more;
        from.insert(from.end(), more.size(), at);
    }
    void add(const Spelt& more) {
        text += more.text;
        from.insert(from.end(), more.from.begin(), more.from.end());
    }
    void drop() {
        text.pop_back();
        from.pop_back();
    }
};

// Reads an expression as far as it takes to tell where the path before a
// `range-to` begins. One it cannot read is left to the host as it is, which
// finds what is wrong with it.
class Speller {
public:
    Speller(const std::string& text, size_t from, std::vector<Spelt>& ends) : text_(text), at_(from), ends_(ends) {}

    std::optional<Spelt> all() {
        Spelt out = expression();
        if (!fine_ || at_ != text_.size()) return std::nullopt;
        return out;
    }

private:
    const std::string& text_;
    size_t at_;
    std::vector<Spelt>& ends_;
    bool fine_ = true;
    int depth_ = 0;

    char sign(size_t on = 0) const { return at_ + on < text_.size() ? text_[at_ + on] : '\0'; }
    static bool isBlank(char ch) { return ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r'; }
    static bool begins(char ch) { return isalpha(static_cast<unsigned char>(ch)) || ch == '_' || (ch & 0x80); }
    static bool continues(char ch) { return begins(ch) || isdigit(static_cast<unsigned char>(ch)) || ch == '-' || ch == '.'; }
    void take(Spelt& out, size_t n = 1) {
        for (; n && at_ < text_.size(); --n, ++at_) out.add(std::string_view(text_).substr(at_, 1), static_cast<int>(at_));
    }
    void blanks(Spelt& out) {
        take(out, after(0));
    }
    void need(Spelt& out, char ch) {
        blanks(out);
        if (sign() == ch) take(out);
        else fine_ = false;
    }
    size_t nameAt(size_t on) const {
        size_t n = 0;
        if (begins(sign(on)))
            while (continues(sign(on + n))) ++n;
        return n;
    }
    // Where the first sign from there on is that is no blank.
    size_t after(size_t on) const {
        while (isBlank(sign(on))) ++on;
        return on;
    }

    Spelt expression() {
        Spelt out;
        // A program's text may be nested as deep as it likes.
        if (++depth_ > 500) fine_ = false;
        while (fine_) {
            blanks(out);
            while (sign() == '-') take(out), blanks(out);
            out.add(path());
            blanks(out);
            const char ch = sign();
            if (!fine_ || !ch || ch == ')' || ch == ']' || ch == ',') break;
            if (nameAt(0)) {
                fine_ = false;
                for (const std::string_view word : {"and", "or", "div", "mod"}) {
                    if (text_.compare(at_, word.size(), word)) continue;
                    take(out, word.size());
                    fine_ = true;
                    break;
                }
            } else if (strchr("|+-*=<>!", ch)) {
                take(out, (ch == '<' || ch == '>' || ch == '!') && sign(1) == '=' ? 2 : 1);
            } else {
                fine_ = false;
            }
        }
        --depth_;
        return out;
    }
    void predicates(Spelt& out) {
        for (blanks(out); fine_ && sign() == '['; blanks(out)) {
            take(out);
            out.add(expression());
            need(out, ']');
        }
    }

    Spelt path() {
        Spelt out;
        const char ch = sign();
        bool primary = true;
        if (ch == '(') {
            take(out);
            out.add(expression());
            need(out, ')');
        } else if (ch == '"' || ch == '\'') {
            const size_t end = text_.find(ch, at_ + 1);
            fine_ = fine_ && end != std::string::npos;
            if (fine_) take(out, end + 1 - at_);
        } else if (isdigit(static_cast<unsigned char>(ch)) || (ch == '.' && isdigit(static_cast<unsigned char>(sign(1))))) {
            auto digits = [&] {
                while (isdigit(static_cast<unsigned char>(sign())) || sign() == '.') take(out);
            };
            digits();
            if (sign() == 'e' || sign() == 'E') {
                take(out, sign(1) == '-' || sign(1) == '+' ? 2 : 1);
                digits();
            }
        } else if (ch == '$') {
            take(out);
            blanks(out);
            qualified(out);
        } else if (calls()) {
            qualified(out);
            need(out, '(');
            blanks(out);
            while (fine_ && sign() != ')') {
                out.add(expression());
                if (sign() == ',') take(out);
                else if (sign() != ')') fine_ = false;
            }
            need(out, ')');
        } else {
            primary = false;
        }
        if (primary) {
            predicates(out);
            if (sign() != '/') return out;
        }
        steps(out);
        return out;
    }
    void qualified(Spelt& out) {
        const size_t n = nameAt(0);
        fine_ = fine_ && n;
        take(out, n);
        if (sign() == ':' && nameAt(1)) take(out, 1 + nameAt(1));
    }
    // Whether a function is called here, which is neither a step's test of
    // what kind a node is nor a `range-to`.
    bool calls() const {
        const size_t n = nameAt(0);
        if (!n) return false;
        const size_t local = sign(n) == ':' ? nameAt(n + 1) : 0;
        if (sign(after(local ? n + 1 + local : n)) != '(') return false;
        const std::string_view name(text_.data() + at_, n);
        return local || (name != "comment" && name != "text" && name != "processing-instruction" && name != "node" &&
                         name != "range-to");
    }

    void steps(Spelt& out) {
        for (bool first = true; fine_; first = false) {
            if (sign() == '/') take(out, sign(1) == '/' ? 2 : 1);
            else if (!first) return;
            blanks(out);
            const size_t n = nameAt(0);
            if (n == 8 && !text_.compare(at_, 8, "range-to") && sign(after(8)) == '(') {
                rangeTo(out);
            } else if (sign() == '.') {
                take(out, sign(1) == '.' ? 2 : 1);
            } else if (n || sign() == '@' || sign() == '*') {
                const size_t axis = after(n);
                if (sign() == '@') take(out);
                else if (n && sign(axis) == ':' && sign(axis + 1) == ':') take(out, axis + 2);
                blanks(out);
                if (sign() == '*') {
                    take(out);
                } else {
                    const size_t test = nameAt(0);
                    fine_ = fine_ && test;
                    take(out, test);
                    if (sign() == ':' && (sign(1) == '*' || nameAt(1))) {
                        take(out, sign(1) == '*' ? 2 : 1 + nameAt(1));
                    } else if (sign(after(0)) == '(') {
                        need(out, '(');
                        blanks(out);
                        if (sign() == '"' || sign() == '\'') out.add(path());
                        need(out, ')');
                    }
                }
                predicates(out);
            } else if (!first || out.text.empty() || out.text.back() != '/') {
                fine_ = false;
            } else {
                return;  // the root by itself
            }
            blanks(out);
        }
    }
    void rangeTo(Spelt& out) {
        const int at = static_cast<int>(at_);
        // The path so far, which is the node at hand if there is none.
        while (!out.text.empty() && isBlank(out.text.back())) out.drop();
        const size_t size = out.text.size();
        if (!size || (size > 1 && !out.text.compare(size - 2, 2, "//"))) {
            out.add(".", at);
        } else if (out.text != "/" && out.text.back() == '/') {
            out.drop();
        }
        Spelt whole;
        whole.add("count(", at);
        whole.add(out);
        Spelt end;
        take(end, 8);
        need(end, '(');
        end = expression();
        ends_.push_back(std::move(end));
        whole.add(std::string(",'") + kRangeTo + "'," + std::to_string(ends_.size() - 1), static_cast<int>(at_));
        need(whole, ')');
        // A predicate after it is read, and nothing comes of it: a step's
        // filters are not the range's.
        Spelt unused;
        predicates(unused);
        out = std::move(whole);
    }
};

// An expression with a `range-to` for the host, from `at` on.
std::optional<Spelt> respellExpression(const std::string& text, size_t at, Respelt& out) {
    if (text.find("range-to", at) == std::string::npos) return std::nullopt;
    // Those of a part before this one have their numbers.
    std::vector<Spelt> ends(out.ends.size());
    std::optional<Spelt> spelt = Speller(text, at, ends).all();
    if (!spelt || ends.size() == out.ends.size()) return std::nullopt;
    Spelt whole;
    for (size_t i = 0; i < at; ++i) whole.add(text.substr(i, 1), static_cast<int>(i));
    whole.add(*spelt);
    const size_t within = out.texts.size();
    out.texts.push_back({whole.text, text, whole.from});
    for (size_t i = out.ends.size(); i < ends.size(); ++i) {
        out.ends.push_back({out.texts.size(), within});
        out.texts.push_back({ends[i].text, text, ends[i].from});
    }
    return whole;
}
// A pointer: names of schemes, each with an expression in brackets, in which a
// bracket of its own has a `^` before it if it is one without the other.
std::optional<std::string> respellPointer(const std::string& text, Respelt& out) {
    if (text.find("range-to") == std::string::npos) return std::nullopt;
    Spelt all;
    size_t i = 0;
    bool changed = false;
    auto take = [&] { all.add(text.substr(i, 1), static_cast<int>(i)), ++i; };
    auto blank = [&] { return i < text.size() && strchr(" \t\n\r", text[i]); };
    for (;;) {
        while (blank()) take();
        const size_t name = i;
        while (i < text.size() && !strchr(" \t\n\r()/", text[i])) take();
        const bool pointer = text.compare(name, i - name, "xpointer") == 0;
        if (i == name || i == text.size() || text[i] != '(') break;
        take();
        // The expression as it is meant, and where each letter of it is.
        std::string body;
        std::vector<int> where;
        const size_t begin = i;
        int open = 1;
        for (; i < text.size(); ++i) {
            if (text[i] == '^' && i + 1 < text.size() && strchr("()^", text[i + 1])) ++i;
            else if (text[i] == '(') ++open;
            else if (text[i] == ')' && !--open) break;
            body += text[i];
            where.push_back(static_cast<int>(i));
        }
        // One that is not closed is the host's to refuse, when it comes to it.
        const bool closed = i < text.size();
        where.push_back(static_cast<int>(i));
        const std::optional<Spelt> spelt = pointer && closed ? respellExpression(body, 0, out) : std::nullopt;
        if (spelt) {
            changed = true;
            for (size_t k = 0; k < spelt->text.size(); ++k) {
                const int at = where[static_cast<size_t>(spelt->from[k])];
                if (strchr("()^", spelt->text[k])) all.add("^", at);
                all.add(spelt->text.substr(k, 1), at);
            }
        } else {
            const size_t end = std::exchange(i, begin);
            while (i < end) take();
        }
        if (!closed) break;
        take();
    }
    while (i < text.size()) take();
    if (!changed) return std::nullopt;
    out.texts.push_back({all.text, text, all.from});
    return all.text;
}

// What libxml2's numbers for errors in expressions are counted from.
constexpr int kXPathErrors = XML_XPATH_EXPRESSION_OK;

void dropRunning(Call& c, XPathCtx& x, size_t from);

// The range from each to what the expression is there.
void rangeTo(xmlXPathParserContextPtr h, Respelt& now, Respelt::End& end) {
    if (!h->value || (h->value->type != XPATH_NODESET && h->value->type != XPATH_LOCATIONSET))
        return xmlXPathErr(h, h->value ? XPATH_INVALID_TYPE : XPATH_INVALID_OPERAND);
    const bool places = h->value->type == XPATH_LOCATIONSET;
    auto* const set = static_cast<Locations*>(places ? h->value->user : nullptr);
    if (places && (!set || !set->locNr)) return;
    const xmlXPathObjectPtr from = valuePop(h);
    const xmlXPathContextPtr x = h->context;
    const xmlNodePtr node = x->node;
    const int size = x->contextSize, position = x->proximityPosition;
    Locations* const made = newLocationSet();
    const int all = places ? set->locNr : from->nodesetval ? from->nodesetval->nodeNr : 0;
    for (int i = 0; i < all && h->error == XPATH_EXPRESSION_OK; ++i) {
        const xmlXPathObjectPtr place = places ? set->locTab[i] : nullptr;
        x->node = places ? static_cast<xmlNodePtr>(place->user) : from->nodesetval->nodeTab[i];
        if (places) {
            x->contextSize = all;
            x->proximityPosition = i + 1;
        }
        const xmlNodePtr start = x->node;
        const Respelt::Text* const outer = std::exchange(now.inside, &now.texts[end.within]);
        const int before = std::exchange(x->lastError.code, 0);
        const size_t running = x->userData ? static_cast<XPathCtx*>(x->userData)->running.size() : 0;
        if (!end.comp) end.comp = xmlXPathCtxtCompile(x, BAD_CAST now.texts[end.said].said.c_str());
        const xmlXPathObjectPtr to = end.comp ? xmlXPathCompiledEval(end.comp, x) : nullptr;
        if (!to) {
            mend(&x->lastError);
            mend(__xmlLastError());
        }
        now.inside = outer;
        // The next one's own context may stand where this one's did.
        if (auto* ctx = static_cast<XPathCtx*>(x->userData); ctx && !t_op->b.ended)
            dropRunning(*t_op->call, *ctx, running);
        if (!to) h->error = x->lastError.code > kXPathErrors ? x->lastError.code - kXPathErrors : XPATH_EXPR_ERROR;
        else if (!x->lastError.code) x->lastError.code = before;
        if (!to) continue;
        if (to->type == XPATH_LOCATIONSET && places) {
            auto* const ends = static_cast<Locations*>(to->user);
            for (int k = 0; ends && k < ends->locNr; ++k)
                addOnce(made, newSpanWithin(start, place->index, static_cast<xmlNodePtr>(ends->locTab[k]->user2),
                                            ends->locTab[k]->index2));
        } else if (to->type == XPATH_NODESET && to->nodesetval && to->nodesetval->nodeNr > 0) {
            addOnce(made, newSpan(start, -1, to->nodesetval->nodeTab[to->nodesetval->nodeNr - 1], -1));
        } else if (isPlace(to->type)) {
            const bool range = to->type == XPATH_RANGE;
            addOnce(made, newSpan(start, -1, static_cast<xmlNodePtr>(range ? to->user2 : to->user),
                                  range ? to->index2 : to->index));
        }
        xmlXPathFreeObject(to);
    }
    x->node = node;
    x->contextSize = size;
    x->proximityPosition = position;
    if (h->error != XPATH_EXPRESSION_OK) return void(valuePush(h, from));
    xmlXPathFreeObject(from);
    pushPlaces(h, made);
}
void countOrRangeTo(xmlXPathParserContextPtr h, int nargs) {
    Respelt* const now = t_op ? t_op->respelt : nullptr;
    if (nargs == 3 && now && h->valueNr >= 3 && h->value->type == XPATH_NUMBER) {
        const xmlXPathObjectPtr mark = h->valueTab[h->valueNr - 2];
        const double which = h->value->floatval;
        if (mark->type == XPATH_STRING && xmlStrEqual(mark->stringval, BAD_CAST kRangeTo) && which >= 0 &&
            which < static_cast<double>(now->ends.size())) {
            for (int i = 0; i < 2; ++i) xmlXPathFreeObject(valuePop(h));
            return rangeTo(h, *now, now->ends[static_cast<size_t>(which)]);
        }
    }
    // The program's own, then: of this expression, or of the one this is
    // evaluated in the middle of.
    const Op* op = t_op;
    while (op && !op->respelt) op = op->outer;
    if (now && !now->asked) {
        now->asked = now->asking = true;
        const xmlXPathFunction told = xmlXPathFunctionLookup(h->context, BAD_CAST "count");
        now->asking = false;
        if (told && told != countOrRangeTo) now->count = told;
    }
    if (!op || !op->respelt->count) return xmlXPathErr(h, XPATH_UNKNOWN_FUNC_ERROR);
    op->respelt->count(h, nargs);
}

// An evaluation of a text that was spelt otherwise.
template <class F>
auto withRespelt(xmlXPathContextPtr h, Respelt& text, F&& f) {
    const auto count = reinterpret_cast<xmlXPathFunction>(xmlHashLookup2(h->funcHash, BAD_CAST "count", nullptr));
    text.count = count;
    for (const Op* op = t_op; count == countOrRangeTo && op; op = op->outer)
        if (op->respelt) {
            text.count = op->respelt->count;
            break;
        }
    auto put = [&](xmlXPathFunction fn) {
        xmlXPathRegisterFunc(h, BAD_CAST "count", nullptr);
        if (fn) xmlXPathRegisterFunc(h, BAD_CAST "count", fn);
    };
    Respelt* const outer = std::exchange(t_op->respelt, &text);
    put(countOrRangeTo);
    auto got = f();
    put(count);
    mend(&h->lastError);
    mend(__xmlLastError());
    t_op->respelt = outer;
    return got;
}

xmlXPathObjectPtr evaluatePointer(const xmlChar* text, xmlXPathContextPtr h) {
    Respelt respelt;
    const std::optional<std::string> spelt = respellPointer(reinterpret_cast<const char*>(text), respelt);
    if (!spelt) return xmlXPtrEval(text, h);
    return withRespelt(h, respelt, [&] { return xmlXPtrEval(BAD_CAST spelt->c_str(), h); });
}
// The same of an expression a program evaluates by itself, step by step.
void evaluateExpression(xmlXPathParserContextPtr h) {
    Respelt respelt;
    const std::string text = h->xptr && h->base ? reinterpret_cast<const char*>(h->base) : "";
    const size_t at = text.empty() || h->cur < h->base ? std::string::npos : static_cast<size_t>(h->cur - h->base);
    const std::optional<Spelt> spelt = at < text.size() ? respellExpression(text, at, respelt) : std::nullopt;
    if (!spelt || !h->context) return xmlXPathEvalExpr(h);
    const xmlChar* const base = h->base;
    h->base = BAD_CAST spelt->text.c_str();
    h->cur = h->base + at;
    withRespelt(h->context, respelt, [&] {
        xmlXPathEvalExpr(h);
        return 0;
    });
    // A function of the program's was shown its own text, and that has stayed.
    const auto now = static_cast<int>(h->cur - h->base);
    h->cur = base + (h->base == BAD_CAST spelt->text.c_str() ? respelt.texts.front().back(now) : now);
    h->base = base;
}

}  // namespace

}  // namespace ios32

#pragma clang diagnostic pop
