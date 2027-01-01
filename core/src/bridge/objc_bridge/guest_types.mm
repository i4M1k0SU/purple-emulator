// Part of core/src/bridge/objc_bridge.mm: a method's types as the guest's own runtime spells them -- in the strings the runtime's calls hand out, in a method signature and the invocations made from one -- and what an exchange of two methods of other widths needs.
//
// A framework's method is described here in this side's widths: a CGFloat is
// `d`, an NSUInteger `Q`, a BOOL `B`. On the guest's phone it was `f`, `I` and
// `c`, and the types are not only read: a swizzler passes
// method_getTypeEncoding's answer back to class_addMethod with a function of
// its own, whose every argument is then taken to be as wide as the string says.
// Handed this side's, a CGFloat went to the guest's function as eight bytes
// where it reads four, and every argument after it a word late; an NSInteger
// came home with whatever r1 held on top. So the guest is told the types its
// own runtime would have, and wherever one of its functions stands in a
// framework's place its widths are read from them. IOS32_HOST_TYPES=1 hands
// out this side's again.
namespace {

bool handsOutHostTypes() {
    static const bool on = [] {
        const char* v = getenv("IOS32_HOST_TYPES");
        return v && *v && strcmp(v, "0") != 0;
    }();
    return on;
}

// CMTime's body, by which it is known; see flattenStruct.
constexpr char kTimeFields[] = "qiIq}";

// One encoded type of this side's, from `p` on, as the guest's compiler spells
// it. `whole` says that a `d` or a `q` here is as wide in the guest -- a
// double and a long long, not a CGFloat and an NSInteger -- which a mark says
// as well: see kWholeMark. In a struct a `d` is a CGFloat only where the
// struct's name says so, as flattenStruct has it.
void spellForTheGuest(const char*& p, bool in_struct, bool cg, bool whole, std::string& out) {
    for (; *p && strchr("rnNoORV", *p); ++p) {
        if (*p == kWholeMark && p[1] && strchr("dqQ", p[1])) whole = true;
        else out.push_back(*p);
    }
    const char* const from = p;
    switch (*p) {
        case 0: return;
        case '^':
            out.push_back(*p++);
            if (*p == '?') out.push_back(*p++);
            else spellForTheGuest(p, false, false, whole, out);
            return;
        case '@':
            ++p;
            skipObjectDetail(p);
            out.append(from, static_cast<size_t>(p - from));
            return;
        case '[':
            out.push_back(*p++);
            while (*p >= '0' && *p <= '9') out.push_back(*p++);
            while (*p && *p != ']') spellForTheGuest(p, in_struct, cg, false, out);
            if (*p) out.push_back(*p++);
            return;
        case '{': case '(': {
            const char close = *p == '(' ? ')' : '}';
            out.push_back(*p++);
            std::string name;
            while (*p && *p != '=' && *p != close) name.push_back(*p++);
            out += name;
            if (*p == '=') {
                out.push_back(*p++);
                if ((name == "?" || name == "CMTime") &&
                    strncmp(p, kTimeFields, sizeof kTimeFields - 1) == 0) {
                    out.append(p, sizeof kTimeFields - 2);
                    p += sizeof kTimeFields - 2;
                }
                const bool cgs = cg || isCGFloatStruct(name);
                while (*p && *p != close) spellForTheGuest(p, true, cgs, false, out);
            }
            if (*p) out.push_back(*p++);
            return;
        }
        case 'b':
            out.push_back(*p++);
            while (*p >= '0' && *p <= '9') out.push_back(*p++);
            return;
        case 'd': out.push_back(whole || (in_struct && !cg) ? 'd' : 'f'); break;
        case 'q': out.push_back(whole ? 'q' : 'i'); break;
        case 'Q': out.push_back(whole ? 'Q' : 'I'); break;
        case 'B': out.push_back('c'); break;
        default: out.push_back(*p); break;
    }
    ++p;
}

std::string spelledForTheGuest(const char* type, bool whole = false) {
    std::string out;
    const char* p = type ? type : "";
    spellForTheGuest(p, false, false, whole, out);
    return out;
}

// The types of a send for the guest, the return first: the table by class's
// where it has the method, and otherwise this side's narrowed, with the
// selector lists' word on what is a double and a long long.
std::vector<std::string> narrowedTypes(const char* enc, const SendWidths& w) {
    std::vector<std::string> types = pairedGuestTypes(enc, w.guest);
    if (!types.empty()) return types;
    types = encodedTypes(enc);
    for (size_t i = 0; i < types.size(); ++i) {
        const char* t = withoutQualifiers(types[i].c_str());
        const bool real = *t == 'd', wide = *t == 'q' || *t == 'Q';
        const bool whole = *t == '^' ? i >= 3 && i - 3 < 32 && (w.double_pointees >> (i - 3) & 1u)
                                     : (real && (i ? w.double_args : w.double_ret)) ||
                                           (wide && (i ? w.ll_args : w.ll_ret));
        types[i] = spelledForTheGuest(types[i].c_str(), whole);
    }
    return types;
}

// What a value of a type the guest spells occupies in the guest: a struct's
// members laid out as armv7 lays them out, a double or a long long on four.
uint32_t bytesInTheGuest(const std::string& type) {
    const char* p = withoutQualifiers(type.c_str());
    switch (*p) {
        case 'v': case 0: return 0;
        case 'c': case 'C': case 'B': return 1;
        case 's': case 'S': return 2;
        case 'q': case 'Q': case 'd': case 'D': return 8;
        case '{': case '(': break;
        default: return 4;
    }
    std::vector<uint32_t> widths;
    const char* s = p;
    if (guestFieldWidths(s, widths)) {
        uint32_t at = 0, most = 1;
        for (uint32_t w : widths) {
            const uint32_t align = w < 4 ? w : 4;
            at = align_to(at, align) + w;
            most = std::max(most, align);
        }
        return align_to(at, most);
    }
    uint32_t size = 4;
    guestTypeExtent(p, &size, nullptr);
    return size;
}

// The types put together as the compiler writes a method's: the frame's size
// behind the return and each argument's place behind it. Every argument is in
// words, one after another: `v24@0:4{UIEdgeInsets=ffff}8`.
std::string encodingOf(const std::vector<std::string>& types) {
    if (types.empty()) return {};
    uint32_t at = 0;
    std::string arguments;
    for (size_t i = 1; i < types.size(); ++i) {
        arguments += types[i] + std::to_string(at);
        at += align_to(bytesInTheGuest(types[i]), 4);
    }
    return types[0] + std::to_string(at) + arguments;
}

// A signature's types the guest gives, for this side's own to hold: a double
// and a long long marked, the frameworks' structs as wide as they are here.
// What is left is what cannot be known -- whether an `f` is a CGFloat -- and
// is settled when the invocation is sent; see invokeAsDeclared.
void spellForThisSide(const char*& p, bool in_struct, bool cg, bool range, std::string& out) {
    while (*p && strchr("rnNoORV", *p)) out.push_back(*p++);
    const char* const from = p;
    switch (*p) {
        case 0: return;
        case '^':
            out.push_back(*p++);
            if (*p == '{' || *p == '(' || *p == '[') {
                const char* const body = p;
                skipAggregate(p);
                out.append(body, static_cast<size_t>(p - body));
            } else if (*p == '?') {
                out.push_back(*p++);
            } else {
                spellForThisSide(p, false, false, false, out);
            }
            return;
        case '@':
            ++p;
            skipObjectDetail(p);
            out.append(from, static_cast<size_t>(p - from));
            return;
        case '[':
            out.push_back(*p++);
            while (*p >= '0' && *p <= '9') out.push_back(*p++);
            while (*p && *p != ']') spellForThisSide(p, in_struct, cg, range, out);
            if (*p) out.push_back(*p++);
            return;
        case '{': case '(': {
            const char close = *p == '(' ? ')' : '}';
            out.push_back(*p++);
            std::string name;
            while (*p && *p != '=' && *p != close) name.push_back(*p++);
            out += name;
            if (*p == '=') {
                out.push_back(*p++);
                if ((name == "?" || name == "CMTime") &&
                    strncmp(p, kTimeFields, sizeof kTimeFields - 1) == 0) {
                    out.append(p, sizeof kTimeFields - 2);
                    p += sizeof kTimeFields - 2;
                }
                const bool cgs = cg || isCGFloatStruct(name);
                while (*p && *p != close) spellForThisSide(p, true, cgs, name == "_NSRange", out);
            }
            if (*p) out.push_back(*p++);
            return;
        }
        case 'b':
            out.push_back(*p++);
            while (*p >= '0' && *p <= '9') out.push_back(*p++);
            return;
        case 'f': out.push_back(cg ? 'd' : 'f'); break;
        case 'I': out.push_back(range ? 'Q' : 'I'); break;
        // A double of a struct that is not all CGFloats is one already.
        case 'd':
            if (!in_struct) out.push_back(kWholeMark);
            out.push_back(*p);
            break;
        case 'q': case 'Q':
            if (!range) out.push_back(kWholeMark);
            out.push_back(*p);
            break;
        default: out.push_back(*p); break;
    }
    ++p;
}

std::vector<std::string> typesOfSignature(NSMethodSignature* s) {
    std::vector<std::string> types{s.methodReturnType};
    for (NSUInteger i = 0; i < s.numberOfArguments; ++i) types.emplace_back([s getArgumentTypeAtIndex:i]);
    return types;
}

// Whether two lists of types say one call of this side's: qualifiers, and the
// class an object is declared as, say nothing of how a value travels.
bool sameTypes(const std::vector<std::string>& a, const std::vector<std::string>& b) {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); ++i) {
        const char* x = withoutQualifiers(a[i].c_str());
        const char* y = withoutQualifiers(b[i].c_str());
        if (*x == '@' && *y == '@' && (x[1] == '?') == (y[1] == '?')) continue;
        if (strcmp(x, y) != 0) return false;
    }
    return true;
}

// A type of a signature's as the values in it, for one to be made into
// another's. False for what flattenStruct does not take.
bool valuesOf(const std::string& type, std::vector<Field>& out) {
    const char* p = withoutQualifiers(type.c_str());
    if (*p == '{' || *p == '(') return flattenStruct(p, out, false);
    uint32_t size = 0;
    switch (*p) {
        case 'v': return true;
        case 'c': case 'C': case 'B': size = 1; break;
        case 's': case 'S': size = 2; break;
        // A signature's `l` is four bytes on this side too.
        case 'i': case 'I': case 'l': case 'L': case 'f': size = 4; break;
        case 'q': case 'Q': case 'd': case 'D':
        case '@': case '#': case ':': case '*': case '^': case '[': size = 8; break;
        default: return false;
    }
    out.push_back({*p == 'D' ? 'd' : *p, size, 0});
    return true;
}

enum class ValueKind { Number, Whole, Address };
ValueKind kindOf(char k) {
    if (k == 'f' || k == 'd') return ValueKind::Number;
    return strchr("@#:*^[", k) ? ValueKind::Address : ValueKind::Whole;
}

bool sameKinds(const std::vector<Field>& a, const std::vector<Field>& b) {
    if (a.size() != b.size()) return false;
    for (size_t i = 0; i < a.size(); ++i)
        if (kindOf(a[i].kind) != kindOf(b[i].kind)) return false;
    return true;
}

bool sameSizes(const std::vector<Field>& a, const std::vector<Field>& b) {
    for (size_t i = 0; i < a.size(); ++i)
        if (a[i].native_size != b[i].native_size) return false;
    return true;
}

// The same values, laid out as the other's.
void convertValues(const std::vector<Field>& a, const uint8_t* src,
                   const std::vector<Field>& b, uint8_t* dst) {
    uint32_t from = 0, to = 0;
    for (size_t i = 0; i < a.size(); ++i) {
        const uint32_t aw = a[i].native_size, bw = b[i].native_size;
        from = align_to(from, aw);
        to = align_to(to, bw);
        uint64_t bits = 0;
        memcpy(&bits, src + from, aw);
        if (aw != bw && kindOf(a[i].kind) == ValueKind::Number) {
            if (aw == 4) {
                float f;
                memcpy(&f, &bits, 4);
                const double d = f;
                memcpy(&bits, &d, 8);
            } else {
                double d;
                memcpy(&d, &bits, 8);
                const float f = static_cast<float>(d);
                bits = 0;
                memcpy(&bits, &f, 4);
            }
        } else if (aw < bw && strchr("csilq", a[i].kind)) {
            const uint32_t up = 64 - aw * 8;
            bits = static_cast<uint64_t>(static_cast<int64_t>(bits << up) >> up);
        } else if (aw == 8 && bw == 4 && bits == 0x7FFFFFFFFFFFFFFFull) {
            // NSNotFound: see nativeStructToGuest.
            bits = 0x7FFFFFFFull;
        }
        memcpy(dst + to, &bits, bw);
        from += aw;
        to += bw;
    }
}

}  // namespace

std::vector<std::string> ObjCBridge::guestTypesOf(const void* cls, const void* sel,
                                                  const void* method, const char* enc) {
    if (!enc || !*enc || !sel) return {};
    if (method) {
        // A function of the guest's stands there: the types it came with.
        const ClassRealm* realm = static_cast<const ClassRealm*>(class_realm_);
        const Trampoline* t =
            realm ? realm->standing((const void*)method_getImplementation((Method)method)) : nullptr;
        if (t && !t->guest_encoding.empty()) {
            std::vector<std::string> own = encodedTypes(t->guest_encoding.c_str());
            if (own.size() == encodedTypes(enc).size()) return own;
        }
    }
    const char* const name = sel_getName((SEL)sel);
    const char* const exchanged = exchangedName(sel);
    SendWidths w = sendWidths(name, exchanged);
    w.guest = static_cast<const GuestWidths*>(guestWidthsFor(cls, sel, name, exchanged));
    return narrowedTypes(enc, w);
}

std::string ObjCBridge::typesTheGuestReads(const void* cls, const void* sel, const void* method,
                                           const char* enc) {
    if (!enc || handsOutHostTypes()) return enc ? enc : "";
    const std::vector<std::string> types = guestTypesOf(cls, sel, method, enc);
    // Not a method's: nothing is said of what cannot be read.
    return types.size() < 3 ? enc : encodingOf(types);
}

std::string ObjCBridge::typesTheGuestReads(const void* method) {
    const Method m = (Method)method;
    if (!m) return {};
    const void* cls = methodHolder(method);
    if (!cls) {
        const auto owner = method_owner_.find(method);
        if (owner != method_owner_.end()) cls = owner->second;
    }
    return typesTheGuestReads(cls, (const void*)method_getName(m), method, method_getTypeEncoding(m));
}

std::string ObjCBridge::typeTheGuestReads(const char* type) {
    return handsOutHostTypes() ? (type ? type : "") : spelledForTheGuest(type);
}

// ---- properties

std::string ObjCBridge::propertyTypeTheGuestReads(const void* property, const std::string& type) {
    // Only of a property this side's own code declared, whose record lies in
    // an image: one the guest's classes were given here is a copy on the heap,
    // of the attributes the guest's compiler wrote.
    Dl_info where;
    if (handsOutHostTypes() || !property || type.empty() || !dladdr(property, &where)) return type;
    const std::string getter = property_getName((objc_property_t)property);
    SendWidths w = sendWidths(getter.c_str(), nullptr);
    w.guest = guestWidthsOf(nullptr, getter.c_str());
    const std::vector<std::string> types = narrowedTypes((type + "@:").c_str(), w);
    return types.size() == 3 ? types[0] : type;
}

std::string ObjCBridge::attributesTheGuestReads(const void* property) {
    const char* const attributes =
        property ? property_getAttributes((objc_property_t)property) : nullptr;
    if (!attributes) return {};
    // `T` and the type, to the comma the next attribute begins with: a type
    // holds one only inside the quotes or the brackets of a name.
    if (*attributes != 'T') return attributes;
    const char* const type = attributes + 1;
    const char* const end = endOfEncodedType(type);
    if (end == type || (*end && *end != ',')) return attributes;
    return "T" + propertyTypeTheGuestReads(property, std::string(type, static_cast<size_t>(end - type))) + end;
}

// ---- method signatures and invocations
//
// A signature the guest holds is this side's, because an invocation made from
// it carries this side's values. What that cannot say is which `d` is a double
// and which `q` a long long: -setArgument:atIndex: and its like moved four
// bytes for either, and an invocation of -setMinimumPressDuration: handed over
// the low half of the guest's 1.1 as a float. So each of those is marked in the
// signature (kWholeMark), which Foundation steps over as it does every
// qualifier, and every reading of the type here takes it as eight bytes on both
// sides. The guest asks for a type, or for how wide one is, and is told its
// own.

void* ObjCBridge::signatureTheGuestReads(void* signature, const void* cls, const void* sel) {
    NSMethodSignature* const s = (NSMethodSignature*)signature;
    if (!s || !sel || handsOutHostTypes()) return signature;
    const std::vector<std::string> here = typesOfSignature(s);
    std::string enc;
    for (const std::string& t : here) enc += t;
    const Method m = cls ? class_getInstanceMethod((Class)cls, (SEL)sel) : nullptr;
    const std::vector<std::string> guest = guestTypesOf(cls, sel, (const void*)m, enc.c_str());
    if (guest.size() != here.size()) return signature;
    std::string marked;
    for (size_t i = 0; i < here.size(); ++i) {
        const char* const t = withoutQualifiers(here[i].c_str());
        const char* const g = withoutQualifiers(guest[i].c_str());
        if (*t && strchr("dqQ", *t) && *g && strchr("dqQ", *g)) marked += kWholeMark;
        marked += t;
    }
    if (marked == enc) return signature;
    NSMethodSignature* const made = [NSMethodSignature signatureWithObjCTypes:marked.c_str()];
    return made ? (void*)made : signature;
}

std::string ObjCBridge::signatureTypesFrom(const std::string& guest) {
    if (handsOutHostTypes()) return guest;
    std::string out;
    for (const char* p = guest.c_str(); *p;) {
        const char* const from = p;
        spellForThisSide(p, false, false, false, out);
        while (*p >= '0' && *p <= '9') ++p;
        if (p == from) return guest;
    }
    return out;
}

uint32_t ObjCBridge::widthOfAnswer(void* signature) {
    return bytesInTheGuest(spelledForTheGuest([(NSMethodSignature*)signature methodReturnType]));
}

uint32_t ObjCBridge::frameOfSignature(void* signature) {
    NSMethodSignature* const s = (NSMethodSignature*)signature;
    uint32_t at = 0;
    const std::string answer = spelledForTheGuest(s.methodReturnType);
    const char* const a = withoutQualifiers(answer.c_str());
    if ((*a == '{' || *a == '(') && returnedThroughPointer(a, bytesInTheGuest(answer))) at += 4;
    for (NSUInteger i = 0; i < s.numberOfArguments; ++i)
        at += align_to(bytesInTheGuest(spelledForTheGuest([s getArgumentTypeAtIndex:i])), 4);
    // Four registers are the least a call has.
    return std::max(at, 16u);
}

// An invocation the guest made with types of its own -- +signatureWithObjCTypes:
// of @encode(CGFloat) is an `f` -- of a method that takes this side's. The
// values are the invocation's; the call is made as the method is declared, and
// what it answers goes back into the invocation. False where the two agree, or
// where the method cannot be read, and the invocation is sent as it is.
bool ObjCBridge::invokeAsDeclared(void* invocation, void* target) {
    NSInvocation* const inv = (NSInvocation*)invocation;
    const SEL asked = inv.selector;
    if (!target || !asked || handsOutHostTypes()) return false;
    const Class cls = object_getClass((id)target);
    SEL sel = asked;
    Method m = class_getInstanceMethod(cls, sel);
    if (ObjCBridge* const b = live()) {
        // The body an exchange put under the guest's name, by the name that
        // says its types; see nameTheBody.
        if (const std::string* alias = b->exchangedBody((const void*)cls, (const void*)sel)) {
            sel = sel_registerName(alias->c_str());
            m = class_getInstanceMethod(cls, sel);
        }
    }
    const char* const enc = m ? method_getTypeEncoding(m) : nullptr;
    if (!enc || encodingHasUnion(enc)) return false;
    NSMethodSignature* const declared =
        [NSMethodSignature signatureWithObjCTypes:encodingWithoutBitfields(enc).c_str()];
    NSMethodSignature* const given = inv.methodSignature;
    if (!declared || !given || (declared == given && sel == asked)) return false;
    const std::vector<std::string> a = typesOfSignature(given), b = typesOfSignature(declared);
    if (a.size() != b.size()) return false;
    std::vector<std::vector<Field>> from(a.size()), to(a.size());
    bool differs = sel != asked;
    for (size_t i = 0; i < a.size(); ++i) {
        if (!valuesOf(a[i], from[i]) || !valuesOf(b[i], to[i])) return false;
        // What the guest said returns nothing may return something, and the
        // other way: neither has a value to carry.
        if (i == 0 && (from[i].empty() || to[i].empty())) continue;
        if (!sameKinds(from[i], to[i])) return false;
        differs = differs || !sameSizes(from[i], to[i]);
    }
    if (!differs) return false;
    NSInvocation* const made = [NSInvocation invocationWithMethodSignature:declared];
    made.selector = sel;
    const auto room = [](const std::vector<Field>& f) {
        return std::vector<uint8_t>(extentOf(f, false).size + 8);
    };
    for (size_t i = 3; i < a.size(); ++i) {
        std::vector<uint8_t> had = room(from[i]), put = room(to[i]);
        [inv getArgument:had.data() atIndex:static_cast<NSInteger>(i - 1)];
        convertValues(from[i], had.data(), to[i], put.data());
        [made setArgument:put.data() atIndex:static_cast<NSInteger>(i - 1)];
    }
    [made invokeWithTarget:(id)target];
    if (!from[0].empty() && !to[0].empty()) {
        std::vector<uint8_t> had = room(to[0]), put = room(from[0]);
        [made getReturnValue:had.data()];
        convertValues(to[0], had.data(), from[0], put.data());
        [inv setReturnValue:put.data()];
    }
    return true;
}

// ---- an exchange of two methods declared in other widths
//
// method_exchangeImplementations swaps what two Methods call and leaves each
// its types. A guest writes -xx_setAlpha: in a category, taking a CGFloat, and
// exchanges it with -setAlpha:. On its phone both are `v12@0:4f8`. Here the
// category's method is registered as the guest declared it, an `f`, and the
// framework's is a `d`: after the exchange UIKit calls -setAlpha: with a double
// and the guest's function was handed the low half of it as a float, and the
// guest's own send of -xx_setAlpha: gave the framework's body a float where it
// reads a double. So the guest's function is put under the framework's name as
// that name is declared, and the framework's body is sent, where the guest
// names it by its own method's name, under a name that has the framework's
// types.

void ObjCBridge::standAsDeclared(void* method, const void* holder, const void* trampoline) {
    ClassRealm* const realm = static_cast<ClassRealm*>(class_realm_);
    const Trampoline* const t = static_cast<const Trampoline*>(trampoline);
    const Method m = (Method)method;
    const char* const enc = method_getTypeEncoding(m);
    if (!realm || !t || !enc || !*enc || handsOutHostTypes()) return;
    const std::vector<std::string> was = encodedTypes(t->encoding.c_str()), here = encodedTypes(enc);
    if (was.size() != here.size() || sameTypes(was, here)) return;
    // Kept for the process, as the realm's others are: the next launch makes
    // the same exchange on the same class.
    Trampoline*& kept = realm->exchanged[{holder, (const void*)method_getName(m)}];
    if (!kept || kept->selector != t->selector || kept->guest_encoding != t->guest_encoding ||
        kept->encoding != enc) {
        auto* made = new Trampoline();
        made->bridge = this;
        made->selector = t->selector;
        made->encoding = enc;
        // The function's own types, or what its method was registered as.
        made->guest_encoding = t->guest_encoding.empty() ? t->encoding : t->guest_encoding;
        if (!prepareTrampoline(made, 2)) {
            delete made;
            return;
        }
        // One it had for another function may be running still: left as it is.
        kept = made;
        realm->by_code[made->code] = made;
    }
    kept->bridge = this;
    kept->guest_imp = t->guest_imp;
    kept->imp_block = t->imp_block;
    restood_.push_back({host_exchanges_.size(), method, t->code});
    method_setImplementation(m, (IMP)kept->code);
}

void ObjCBridge::nameTheBody(void* method, const void* holder) {
    const Method m = (Method)method;
    const std::pair<const void*, const void*> key{holder, (const void*)method_getName(m)};
    exchanged_bodies_.erase(key);
    const IMP body = method_getImplementation(m);
    if (!body || body == (IMP)_objc_msgForward || handsOutHostTypes()) return;
    // By the name the body had before the guest's exchanges, which is the framework's.
    const auto was = body_before_.find((const void*)method);
    if (was == body_before_.end()) return;
    const char* const types = was->second.types;
    const char* const here = method_getTypeEncoding(m);
    if (!types || !*types || !here || (const void*)method_getName(m) == was->second.sel ||
        sameTypes(encodedTypes(types), encodedTypes(here)))
        return;
    const char* const alias = bodyAlias(holder, was->second.sel, (const void*)body, types);
    if (!alias) return;
    exchanged_bodies_[key] = alias;
    aliasWhereTheBodyWas((const void*)method, holder, alias);
}

const std::string* ObjCBridge::exchangedBody(const void* cls, const void* sel) const {
    if (exchanged_bodies_.empty()) return nullptr;
    for (Class c = (Class)cls; c; c = class_getSuperclass(c)) {
        const auto it = exchanged_bodies_.find({(const void*)c, sel});
        if (it != exchanged_bodies_.end()) return &it->second;
        if (guest_imps_.count({(const void*)c, sel})) return nullptr;
    }
    return nullptr;
}

// An alias is a name the guest sends, so the class of whatever it sends it to must have it. An
// exchange can put a framework's body on a class that has nothing to do with the one it is for. A
// library of analytics exchanged -[UIViewController viewDidAppear:] with a method of a class of its
// own, took the body from there, and added it to UIViewController under the method's name: every
// controller was sent an alias that only the library's class had. So the class the body was on has
// the alias too.
void ObjCBridge::aliasWhereTheBodyWas(const void* method, const void* holder, const char* alias) {
    const auto was = body_before_.find(method);
    if (was == body_before_.end() || !was->second.cls || was->second.cls == holder) return;
    class_replaceMethod((Class)was->second.cls, sel_registerName(alias),
                        method_getImplementation((Method)method), was->second.types);
}

// By the Method, not by the body: one body can be that of many methods, as an empty one is.
void ObjCBridge::noteTheBodiesMoved(const void* a, const void* class_of_a, const void* b,
                                    const void* class_of_b) {
    const auto before = [&](const void* m, const void* cls) {
        const auto moved = body_before_.find(m);
        return moved != body_before_.end()
                   ? moved->second
                   : BodyBefore{method_getTypeEncoding((Method)m), (const void*)method_getName((Method)m), cls};
    };
    const BodyBefore of_a = before(a, class_of_a), of_b = before(b, class_of_b);
    body_before_[a] = of_b;
    body_before_[b] = of_a;
}

// A selector of its own, on `holder`, for one implementation of `sel`: what the
// guest sends to call that body and no other.
const char* ObjCBridge::bodyAlias(const void* holder, const void* sel, const void* body,
                                  const char* types) {
    const auto key = std::make_tuple(holder, sel, body);
    const auto known = g_impl_aliases.find(key);
    if (known != g_impl_aliases.end()) return known->second.c_str();
    const Class cls = (Class)holder;
    char made[320];
    snprintf(made, sizeof made, "ios32impl_%c%s_%s_%lx", class_isMetaClass(cls) ? '+' : '-',
             class_getName(cls), sel_getName((SEL)sel), (unsigned long)(uintptr_t)body);
    const SEL alias = sel_registerName(made);
    if (!class_addMethod(cls, alias, (IMP)body, types) && !class_getInstanceMethod(cls, alias))
        return nullptr;
    noteAliasStandsFor(made, sel);
    return g_impl_aliases.emplace(key, made).first->second.c_str();
}

// The word a guest calls to send that selector with the registers it has.
uint32_t ObjCBridge::trapForAlias(const std::string& alias, const char* types) {
    const std::string trap = "_ios32_msgorig_" + alias;
    const bool fresh = orig_send_.find(trap) == orig_send_.end();
    const uint32_t answer = loader_.trapForSymbol(trap);
    if (answer && fresh) {
        orig_send_[trap] = {guestCString(alias.c_str()), encodingReturnsStret(types)};
        ++orig_sends_;
    }
    return answer;
}
