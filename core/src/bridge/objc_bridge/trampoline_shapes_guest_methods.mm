// Part of core/src/bridge/objc_bridge.mm: trampoline shapes and the encodings they are registered under, block signatures, weak references, and the methods every guest class is given.
namespace {

// What a trampoline's encoding decides: the argument and return types in both
// layouts, the ffi_types libffi reads them through, and the cif. A trampoline
// is made for every method of every guest class and every one of them lives
// as long as the process -- the class it is installed on cannot be taken out
// of the runtime -- and these were most of each one: a vector of ArgTypes, the
// ffi_types, a vector of field lists, a StructTypes allocated whether or not
// there was a struct, and the cif, some 700 bytes in eight allocations. An app
// of 2012 has ten thousand methods and a few hundred distinct encodings, and
// the next app's methods are spelled the same way; so one shape per encoding,
// made once and never freed, because libffi reads the cif and the types in it
// on every call through any closure prepared with them.
struct TrampolineShape {
    ArgType ret{};
    std::vector<ArgType> args;
    std::vector<ffi_type*> ffi_types;
    // Parallel to `args`, and empty for every argument that is not a struct
    // passed by value. `ret_fields` is non-empty only for a struct return.
    // Both say how to move the value between the two layouts.
    std::vector<std::vector<Field>> arg_fields;
    std::vector<Field> ret_fields;
    // Whether the guest returns that struct through a pointer it is passed in
    // r0, ahead of self: one wider than a register, and a small one that is
    // not integer-like. See returnedThroughPointer.
    bool ret_through_pointer = false;
    // The ffi_types describing those structs, which the cif points into.
    std::unique_ptr<StructTypes> struct_types;
    ffi_cif cif;
    // Whether the encoding could be read and the cif prepared at all. A shape
    // that could not is kept too, so the next method spelled that way is
    // refused without reading it again.
    bool ok = false;
};

// One per guest method exposed to the native runtime. The closure's code
// pointer becomes the method's IMP, so a framework calling the guest method
// looks like an ordinary Objective-C dispatch from its side.
struct Trampoline {
    ObjCBridge* bridge;
    uint32_t guest_imp;
    std::string selector;
    std::string encoding;
    // The guest's own encoding of the method, where it has one. Its widths
    // are 32-bit, so a `q` or `Q` in it is a long long and nothing else --
    // which `encoding`, the host's, cannot say: NSUInteger is `Q` there too.
    // See prepareTrampoline.
    std::string guest_encoding;
    // +initialize, which the bridge may already have run for itself. Kept as a
    // flag rather than compared by name on the way in, because every native ->
    // guest call would pay for the comparison.
    bool class_initialize = false;
    // ARC's own ivar destructor and constructor, which libobjc calls as
    // void(*)(id) -- self alone. There is no _cmd in x1, so whatever the
    // caller last left there must not be read as one. Flagged here for the
    // same reason class_initialize is: the argument loop would otherwise
    // compare the name on every native -> guest call there is.
    bool cxx_structors = false;
    // An instance -retain of the guest's own, flagged for the same reason:
    // whether it counted is checked on the way out. See trampolineEntry.
    bool plain_retain = false;
    // One of UIKit's four touch callbacks, by its name and its arguments. See
    // isATouchCallback.
    bool touches = false;
    // An accessor that is not on its class, where a framework's has the name:
    // key-value coding alone calls it. See keyed_accessors.mm.
    bool by_key_only = false;
    // A method whose name its framework took after the guest was built: the
    // framework's class whose own the framework is given. See calledByUIKitItself.
    Class taken_from = nil;
    // Asked by Foundation with a lock of its own held. See askedUnderALock.
    bool under_a_lock = false;
    // The guest Block_literal this stands for, and zero for a method. The
    // guest's invoke takes it where a method's IMP takes self, so it also says
    // that the first argument is not an object anyone owns; see blockFor.
    uint32_t block = 0;
    // A plain C function of the guest's, which has neither a receiver nor a
    // literal: its first argument is whatever its signature says. See
    // functionFor.
    bool function = false;
    // An IMP made out of a guest block by imp_implementationWithBlock. The
    // native side calls it as a method -- (self, _cmd, ...) -- and the guest
    // block wants (block, self, ...), which is the shuffle libobjc's own
    // block trampolines do. Zero for everything else. Distinct from `block`
    // above, which is a block called *as* a block and so has no _cmd to drop.
    uint32_t imp_block = 0;
    // A block wrapped only to be held, whose signature nobody knows: the
    // shape is `v@?`, the block alone. A call of it is said once; see
    // blockFor and trampolineCall.
    bool unsigned_block = false;
    std::atomic<bool> unsigned_call_said{false};
    // What the encoding says, which is the same for every trampoline spelled
    // the same way and so is shared; see TrampolineShape.
    const TrampolineShape* shape = nullptr;
    // Whether this is a guest category's re-implementation of a Foundation
    // method the frameworks call themselves: 0 not yet asked, 1 no, 2 yes.
    // See trampolineCall.
    std::atomic<uint8_t> polyfill{0};
    // Whether this is a view controller's container getter, whose answer the
    // frameworks take for the class it is declared to return: 0 not yet asked,
    // 1 no, and one more than what containerGetterNamed says otherwise. See
    // ContainerKindGuard.
    std::atomic<uint8_t> container{0};
    // Guest cells the out parameters are pointed at while the guest runs, one
    // set per nesting level: a block can be re-entered from inside itself, and
    // the inner call must not write over the pointer the outer one handed out.
    // Indexed by depth; each set is one cell per argument.
    std::vector<uint32_t> out_slots;
    // The same, for a struct read and written through a pointer: sixty-four
    // bytes an argument, which is room for any struct pointeeStructFields
    // accepts. Per level for the same reason.
    std::vector<uint32_t> struct_slots;
    // A method whose name says its caller owns what it answers -- see
    // selectorFamily. The guest is handing that reference on to native code,
    // so its ledger gives it up; see ObjCBridge::guestHandedOverReference.
    bool returns_owned = false;
    // How many times a framework has called it; see trampolineCall.
    std::atomic<uint64_t> calls{0};
    ffi_closure* closure;
    void* code;
};

void trampolineEntry(ffi_cif* cif, void* ret, void** avalues, void* user);

// What the host itself says a selector's signature is, for the selectors no
// class declares.
//
// A guest method is registered with an encoding, and which encoding decides how
// libffi hands its result back to the framework that called it. Two sources
// were consulted and neither answers for a delegate:
//
//   * the class hierarchy, which is right when the guest overrides something
//     its superclass declares, and silent when it implements a protocol --
//     UIViewController does not declare tableView:heightForRowAtIndexPath:.
//   * the guest's own metadata, which is a 32-bit ABI's reading. CGFloat is
//     `f` there and `d` here, NSInteger is `i` there and `q` here.
//
// So a guest's delegate method returning CGFloat was registered as returning
// float. libffi wrote the answer to s0; UIKit read d0, which nothing had
// written. A table whose row heights come back that way has every row zero
// high, so UIKit stacks the section headers on top of the labels, which are
// laid out inside the cell and keep their own size.
//
// The third source is the protocols themselves, and it is the one that was
// written for this: the process has UITableViewDelegate in it, declaring that
// selector with the widths this side uses. Enumerated once -- every protocol
// loaded, required and optional, instance and class.
//
// A selector two protocols declare differently is dropped rather than guessed
// at: what makes this safe to consult at all is that it only ever confirms
// what the guest already said, and an entry that cannot do that confirms
// nothing. The one thing it overrules is an object return the guest declared
// as a word; see hostAgreedEncoding.
//
// Every protocol of the process is read for it, some twelve thousand on an
// iPad: a tenth of a second, and two thirds of one where nothing had read
// their pages yet. So a host reads them ahead, off the main thread, as soon as
// it starts (readProtocolsAhead), and the first question reads only what has
// arrived since: the protocols of the frameworks the guest brought in. From
// then on the answers stand, as they did when that question read them all.
struct ProtocolEncodings {
    std::mutex mutex;
    std::unordered_set<const void*> read;
    // By the selector itself, which the runtime keeps one of, to the types the
    // protocol keeps: a protocol is never given back, nor is the image it came
    // in. A null is a selector two protocols describe differently.
    std::unordered_map<SEL, const char*> types;
    bool settled = false;

    void readWhatIsNew() {
        unsigned count = 0;
        Protocol* __unsafe_unretained* all = objc_copyProtocolList(&count);
        for (unsigned i = 0; i < count; ++i) {
            if (!read.insert((const void*)all[i]).second) continue;
            for (int required = 0; required < 2; ++required) {
                for (int instance = 0; instance < 2; ++instance) {
                    unsigned n = 0;
                    objc_method_description* d = protocol_copyMethodDescriptionList(
                        all[i], required != 0, instance != 0, &n);
                    for (unsigned k = 0; k < n; ++k) {
                        if (!d[k].name || !d[k].types) continue;
                        const auto [it, first] = types.emplace(d[k].name, d[k].types);
                        if (!first && it->second && strcmp(it->second, d[k].types) != 0)
                            it->second = nullptr;
                    }
                    if (d) free(d);
                }
            }
        }
        if (all) free(all);
    }
};

ProtocolEncodings& protocolEncodings() {
    static ProtocolEncodings* const kept = new ProtocolEncodings;
    return *kept;
}

// The one encoding the protocols give `selector`, or null.
const char* protocolEncodingOf(const char* selector) {
    ProtocolEncodings& kept = protocolEncodings();
    std::lock_guard<std::mutex> lock(kept.mutex);
    if (!kept.settled) {
        kept.settled = true;
        kept.readWhatIsNew();
    }
    const auto it = kept.types.find(sel_registerName(selector));
    return it == kept.types.end() ? nullptr : it->second;
}

// The structs the frameworks pass by value, widened from the guest's spelling
// to today's. A struct of 32-bit words is one register on arm64 where the
// caller passes two, and every argument after it then comes out of the wrong
// one. Only the framework's own struct names, because a guest struct of its
// own is the guest's layout on both sides.
static const std::pair<const char*, const char*> kFrameworkStructWidths[] = {
    {"{_NSRange=II}", "{_NSRange=QQ}"},
    {"{CGRect={CGPoint=ff}{CGSize=ff}}", "{CGRect={CGPoint=dd}{CGSize=dd}}"},
    {"{CGPoint=ff}", "{CGPoint=dd}"},
    {"{CGSize=ff}", "{CGSize=dd}"},
    {"{CGAffineTransform=ffffff}", "{CGAffineTransform=dddddd}"},
    {"{UIEdgeInsets=ffff}", "{UIEdgeInsets=dddd}"},
    {"{UIOffset=ff}", "{UIOffset=dd}"},
    {"{CGVector=ff}", "{CGVector=dd}"},
    {"{CATransform3D=ffffffffffffffff}", "{CATransform3D=dddddddddddddddd}"},
};

static std::string respellFrameworkStructs(std::string enc, bool widen) {
    for (const auto& [narrow, wide] : kFrameworkStructWidths) {
        const char* from = widen ? narrow : wide;
        const char* to = widen ? wide : narrow;
        for (size_t at = enc.find(from); at != std::string::npos;
             at = enc.find(from, at + strlen(to))) {
            enc.replace(at, strlen(from), to);
        }
    }
    return enc;
}

std::string widenFrameworkStructs(std::string enc) {
    return respellFrameworkStructs(std::move(enc), true);
}

// And back: the spelling a 32-bit build's @encode gives the same struct, for
// an encoding the guest is going to compare rather than use. See the NSValue
// arm in msgSend.
std::string narrowFrameworkStructs(std::string enc) {
    return respellFrameworkStructs(std::move(enc), false);
}

// An encoding without the names of a struct's fields, which an ivar's has and
// @encode's has not: `{CGPoint="x"f"y"f}` is `{CGPoint=ff}`. The class of an
// object goes with them, which no layout asks for.
std::string withoutFieldNames(const std::string& enc) {
    std::string out;
    bool quoted = false;
    for (char c : enc) {
        if (c == '"') quoted = !quoted;
        else if (!quoted) out.push_back(c);
    }
    return out;
}

// The fields of an aggregate an NSValue holds, `enc` its type in this side's
// spelling of the frameworks' structs. As flattenStruct has them, but for two
// letters that are read there as an NSInteger's: a long is `l` only in the
// guest's encodings, and an NSValue here keeps four bytes for one; and a `q`
// that is not in a struct of the frameworks' is the guest's own long long,
// eight bytes in the guest too.
bool valueFields(const std::string& enc, std::vector<Field>& out) {
    const char* p = enc.c_str();
    if (!flattenStruct(p, out, false) || out.empty()) return false;
    std::vector<uint32_t> widths;
    const std::string guests = narrowFrameworkStructs(enc);
    p = guests.c_str();
    const bool known = guestFieldWidths(p, widths) && widths.size() == out.size();
    for (size_t i = 0; i < out.size(); ++i) {
        if (out[i].kind == 'l' || out[i].kind == 'L') out[i].native_size = 4;
        if (known && (out[i].kind == 'q' || out[i].kind == 'Q')) out[i].guest_size = widths[i];
    }
    return true;
}

// The same signature as far as the two ABIs can agree, which is the only
// question worth asking of the two encodings.
//
// Offsets and frame sizes are a 32-bit frame's on one side and a 64-bit one's
// on the other, and every type that changed width between them is a letter
// that changed with it. Erasing exactly those differences leaves what the
// declaration says: the argument the method takes and the value it returns.
// If the remainder still matches, the two are the same method described twice
// and the host's widths are the ones its callers will use.
std::string abiNormalizedEncoding(std::string_view enc) {
    std::string out;
    out.reserve(enc.size());
    for (char c : enc) {
        if (c >= '0' && c <= '9') continue;  // offsets and frame sizes
        switch (c) {
            case 'd': c = 'f'; break;              // CGFloat
            case 'q': case 'l': c = 'i'; break;    // NSInteger
            case 'Q': case 'L': c = 'I'; break;    // NSUInteger
            case 'B': c = 'c'; break;              // BOOL
            default: break;
        }
        out.push_back(c);
    }
    return out;
}

// The encoding to register a guest method under: the guest's, unless the host
// declares the same method somewhere and only the two ABIs' widths differ.
//
// Deliberately not "whatever the host says". The check is that the two
// descriptions agree once the width differences are erased, so what is adopted
// is never a different method that happens to share a name -- only this one,
// spelled the way its callers will read it. A selector nothing declares, or
// one whose declaration describes something else, keeps the guest's own.
std::string hostAgreedEncoding(const std::string& guest_enc, const char* selector) {
    if (guest_enc.empty()) return guest_enc;
    const char* declared = protocolEncodingOf(selector);
    // Where nothing declares the method, or declares something else under its
    // name, the guest's own encoding stands -- with the framework's structs at
    // the width every caller on this side passes them. A guest may add a method
    // of its own and exchange it with the framework's; the framework then calls
    // the trampoline with a range in two registers, and a trampoline that reads
    // it from one takes the argument after it out of the range's length.
    if (!declared) return widenFrameworkStructs(guest_enc);
    const std::string host = abiNormalizedEncoding(declared);
    const std::string guest = abiNormalizedEncoding(guest_enc);
    // Except an object the guest's method said was a word. A guest written
    // without the protocol in view may declare a delegate method's return as
    // an int and return a string all the same: on a device the encoding is
    // never read, and the caller takes r0 as the object it is. Registered as
    // the guest spelled it, the framework was handed the bare guest address
    // instead -- a picker's row title was the address of a constant string,
    // which UIKit retained. Only the return, only between an object and a
    // word, only where every argument agrees, and only in a delegate's shape
    // -- the object calling it first, then at least one argument more -- so
    // that what is adopted is still this method and not a guest's own of the
    // same name that does return a number: the caller reads an object either
    // way, and an object is what the guest's register holds when the
    // declaration is the part that was wrong.
    const bool delegate_shape = host.size() >= 5 && host.compare(1, 3, "@:@") == 0;
    if (host != guest && delegate_shape && host.size() == guest.size() && host[0] == '@' &&
        strchr("iIlL", guest[0]) && host.compare(1, std::string::npos, guest, 1) == 0)
        return declared;
    if (host != guest) return widenFrameworkStructs(guest_enc);
    return declared;
}

// The encoding of a method a guest added at run time without saying what it
// is -- class_addMethod takes NULL types, and a resolver that synthesises its
// accessors is the one that passes it. A protocol buffer class of Google's
// adds every setter in +resolveInstanceMethod: that way, and with no encoding
// there was no trampoline, class_addMethod answered NO, and the first
// -setType: was an unknown selector. The class's own property says what an
// accessor takes or answers, and the declared properties are on the class; a
// method that is neither is given objects throughout, which is what the
// selector's shape can say and the commonest thing it would mean.
std::string encodingFromShape(Class target, const char* name) {
    const std::string n = name ? name : "";
    const size_t colons = std::count(n.begin(), n.end(), ':');
    auto typeOf = [&](const char* prop) -> std::string {
        objc_property_t p = target ? class_getProperty(target, prop) : nullptr;
        const char* attrs = p ? property_getAttributes(p) : nullptr;
        if (!attrs || attrs[0] != 'T') return {};
        std::string t;
        for (const char* q = attrs + 1; *q && *q != ','; ++q) t.push_back(*q);
        // The class an object is declared as is not part of a method's
        // encoding: `@"NSString"` is `@`.
        if (t.size() > 1 && t[0] == '@' && t[1] == '"') t = "@";
        return t;
    };
    if (colons == 1 && n.size() > 4 && n.compare(0, 3, "set") == 0 && isupper((unsigned char)n[3])) {
        std::string prop = n.substr(3, n.size() - 4);
        std::string lower = prop;
        lower[0] = static_cast<char>(tolower((unsigned char)lower[0]));
        std::string t = typeOf(lower.c_str());
        if (t.empty()) t = typeOf(prop.c_str());
        if (!t.empty()) return "v@:" + t;
        return "v@:@";
    }
    if (colons == 0) {
        std::string t = typeOf(n.c_str());
        return (t.empty() ? std::string("@") : t) + "@:";
    }
    return "@@:" + std::string(colons, '@');
}

// Reads a trampoline's encoding into the cif and the closure that stands for
// it, leaving the trampoline untouched if any part of the signature is beyond
// the marshaller. `least` is how many arguments the encoding has to describe
// before it can be the thing it claims to be: self and _cmd for a method, the
// block itself for a block.
// Reads an encoding into the shape every trampoline spelled that way shares;
// see TrampolineShape. False if any part of the signature is beyond the
// marshaller.
// Which `d` and `q` in it are the genuine article rather than CGFloat and
// NSInteger -- a question of the selector, which the encoding cannot answer.
// See selectorTakesRealDouble and its three siblings.
struct ShapeWidths {
    bool double_args = false, double_ret = false;
    bool ll_args = false, ll_ret = false;
    // The guest's own encoding of the method, where the guest spelled it:
    // where it pairs with the encoding the trampoline is called by, each
    // argument and the return are read from it, position by position, and
    // the four answers above are not asked. See takeGuestWidth.
    std::string guest;
    bool any() const { return double_args || double_ret || ll_args || ll_ret || !guest.empty(); }
};

bool buildTrampolineShape(TrampolineShape& s, const std::string& encoding,
                          ShapeWidths w = {}) {
    const char* p = encoding.c_str();
    auto widen = [](ArgType& a, bool real_double, bool real_ll) {
        if (real_double && a.native == &ffi_type_double) a.guest_size = 8;
        if (real_ll && (a.native == &ffi_type_sint64 || a.native == &ffi_type_uint64)) {
            a.guest_size = 8;
        }
    };
    // The guest's types position by position, where its own encoding pairs
    // with this one; the return is the first. +[UIView animateWithDuration:
    // delay:usingSpringWithDamping:initialSpringVelocity:options:animations:
    // completion:] exchanged with a guest's twin takes two doubles and two
    // CGFloats, and an `f` and a `d` in one guest encoding were both read as
    // the double the selector's `d` was.
    const std::vector<std::string> guest = pairedGuestTypes(encoding.c_str(), w.guest.c_str());
    auto guestAt = [&](size_t k) -> const std::string* {
        return k < guest.size() ? &guest[k] : nullptr;
    };
    // A signature cannot hold more by-value structs than it has opening
    // braces, and the ffi_types have to be given their final addresses
    // before any of them is used; see StructTypes. None at all where there
    // are none, which is most methods. A union taken or returned by value
    // opens with a parenthesis and is laid out the same way -- as the member
    // that is the whole of it; see flattenUnion.
    size_t braces = 0;
    for (char c : encoding) {
        if (c == '{' || c == '(') ++braces;
    }
    if (braces) s.struct_types = std::make_unique<StructTypes>(braces + 1);

    // The number an encoded type ends with: a method's encoding carries the
    // frame's size after the return type and each argument's offset after
    // the argument. -1 where there is none.
    auto trailing = [](const char* from, const char* to) -> long {
        const char* q = to;
        while (q > from && q[-1] >= '0' && q[-1] <= '9') --q;
        return q == to ? -1 : strtol(std::string(q, to).c_str(), nullptr, 10);
    };
    // A union at the top of a type, laid out by flattenUnion as the member
    // that is the whole of it. Carried only where the encoding's own nesting
    // gives the size the flat fields do: a member that is a struct of
    // structs can lose its padding to the flattening, and a union that came
    // out short would move every argument after it.
    auto unionAgrees = [](const char* enc, const std::vector<Field>& fields) {
        if (*enc != '(') return true;
        uint32_t size = 0, align = 1;
        const char* q = enc;
        return guestLayoutOf(q, false, &size, &align) && size == guestStructSize(fields);
    };

    bool ok = true;
    long frame = -1;
    const char* const ret_at = p;
    if (*p == '{' || *p == '(') {
        ok = flattenStruct(p, s.ret_fields, false) && unionAgrees(ret_at, s.ret_fields) &&
             (s.ret.native = s.struct_types->add(s.ret_fields)) != nullptr;
        const char* const digits = p;
        while (*p >= '0' && *p <= '9') ++p;  // frame size
        if (p > digits) frame = strtol(std::string(digits, p).c_str(), nullptr, 10);
        s.ret.ok = ok;
        if (ok) {
            if (const std::string* g = guestAt(0)) takeGuestLayout(s.ret_fields, g->c_str());
            s.ret.guest_size = guestStructSize(s.ret_fields);
            s.ret_through_pointer = returnedThroughPointer(ret_at, s.ret.guest_size);
        }
    } else {
        s.ret = parseReturnType(p);
        ok = s.ret.ok;
        if (const std::string* g = guestAt(0)) takeGuestWidth(s.ret, *g);
        else widen(s.ret, w.double_ret, w.ll_ret);
        if (ok) frame = trailing(ret_at, p);
    }
    // Where each argument is in the guest's frame, as its compiler wrote it,
    // and which of them are aggregates of the kinds carried since unions and
    // bitfields were: those are held to the room the compiler gave them.
    std::vector<long> offsets;
    std::vector<bool> held;
    while (ok && *p) {
        ArgType a{};
        std::vector<Field> f;
        const char* const at = p;
        if (*p == '{' || *p == '(') {
            ok = flattenStruct(p, f, false) && unionAgrees(at, f) &&
                 (a.native = s.struct_types->add(f)) != nullptr;
            if (!ok) break;
            if (const std::string* g = guestAt(s.args.size() + 1)) takeGuestLayout(f, g->c_str());
            held.push_back(*at == '(' || encodesBitfield(at, p));
            const char* const digits = p;
            while (*p >= '0' && *p <= '9') ++p;  // frame offset
            offsets.push_back(p > digits ? strtol(std::string(digits, p).c_str(), nullptr, 10)
                                         : -1);
            a.ok = true;
            a.guest_size = guestStructSize(f);
        } else {
            a = parseType(p);
            if (!a.ok) { ok = false; break; }
            if (const std::string* g = guestAt(s.args.size() + 1)) takeGuestWidth(a, *g);
            else widen(a, w.double_args, w.ll_args);
            held.push_back(false);
            offsets.push_back(trailing(at, p));
        }
        s.args.push_back(a);
        s.ffi_types.push_back(a.native);
        s.arg_fields.push_back(std::move(f));
    }
    // An encoding the guest's compiler wrote says how much of the frame each
    // argument takes: the next argument's offset less its own, or the frame's
    // size less its own for the last. A union or a struct with bitfields that
    // this side lays out to a different size is not the type its compiler
    // passed -- a C++ class's encoding leaves out what its members really
    // are (a pointer to member is spelled as one pointer), and such a class
    // is not passed by value at all -- so its method gets no trampoline,
    // which is what it had. Only where the offsets are a 32-bit frame's:
    // the second argument at four.
    if (ok && offsets.size() >= 2 && offsets[0] == 0 && offsets[1] == 4) {
        for (size_t i = 0; ok && i < s.args.size(); ++i) {
            if (!held[i]) continue;
            const long next = i + 1 < offsets.size() ? offsets[i + 1] : frame;
            if (offsets[i] < 0 || next < 0) continue;
            const long room = next - offsets[i];
            const long size = static_cast<long>(s.args[i].guest_size);
            if (room != size && room != ((size + 3) & ~3l)) ok = false;
        }
    }
    return ok && ffi_prep_cif(&s.cif, FFI_DEFAULT_ABI,
                              static_cast<unsigned>(s.ffi_types.size()),
                              s.ret.native, s.ffi_types.data()) == FFI_OK;
}

// The shape for an encoding, made the first time it is asked for. Under a
// lock of its own, because a block or a function is wrapped on whichever
// thread the guest hands it over from.
//
// Keyed by the widths as well where any is unusual: `v@:d` is a CGFloat for
// -setAlpha: and an NSTimeInterval for -setCurrentTime:, and the two are not
// one shape.
const TrampolineShape* trampolineShape(const std::string& encoding, ShapeWidths w = {}) {
    static std::mutex lock;
    static std::unordered_map<std::string, std::unique_ptr<TrampolineShape>> shapes;
    std::string key = encoding;
    if (w.any()) {
        key += '|';
        key += static_cast<char>('0' + (w.double_args | w.double_ret << 1 |
                                        w.ll_args << 2 | w.ll_ret << 3));
        // And the guest's own encoding, which may read the same encoding
        // two ways: see ShapeWidths::guest.
        if (!w.guest.empty()) key += "|" + w.guest;
    }
    std::lock_guard<std::mutex> held(lock);
    auto it = shapes.find(key);
    if (it != shapes.end()) return it->second.get();
    auto made = std::make_unique<TrampolineShape>();
    made->ok = buildTrampolineShape(*made, encoding, w);
    return shapes.emplace(key, std::move(made)).first->second.get();
}

bool prepareTrampoline(Trampoline* t, size_t least) {
    // A block's or a function's "selector" is a description, which no family
    // begins with.
    t->returns_owned = selectorFamily(t->selector.c_str()) == SelectorFamily::kOwned;
    // And the selector's own say in what a `d` or a `q` is, which the send in
    // the other direction has always asked. Without it a guest category on a
    // framework class, called by the host's own frameworks, is handed an
    // NSTimeInterval as a float -- one word where the guest reads two -- so
    // each argument after it reads the word of the next, and the last the word
    // past the arguments.
    ShapeWidths w;
    if (t->encoding.find_first_of("dqQ") != std::string::npos) {
        w.double_args = selectorTakesRealDouble(t->selector);
        w.double_ret = selectorReturnsRealDouble(t->selector);
        w.ll_args = selectorTakesRealLongLong(t->selector);
        w.ll_ret = selectorReturnsRealLongLong(t->selector);
        // Where the guest spelled the method itself, its own encoding
        // settles the long longs, which the selector lists can only guess at
        // by name. "length" is on them for AVAudioFile's frame count, and
        // every guest -length then came home as r0 and r1 together: a Swift
        // string storage's length arrives with the next word on top, and
        // Foundation asks for some 2.4e18 bytes to copy it into.
        if (!t->guest_encoding.empty()) {
            const char* g = t->guest_encoding.c_str();
            while (*g && strchr("rnNoORV", *g)) ++g;
            w.ll_ret = *g == 'q' || *g == 'Q';
            const char* rest = skipEncodedType(g);
            w.ll_args = strpbrk(rest, "qQ") != nullptr;
            // And a `d` the same way: CGFloat is `f` in a 32-bit encoding, so
            // a `d` there is a double.
            w.double_ret = *g == 'd';
            w.double_args = strchr(rest, 'd') != nullptr;
            // And argument by argument, where the two encodings pair: the
            // four answers above are each one for every argument at once.
            // IOS32_WIDTHS_BY_SELECTOR=1 leaves them that.
            if (!widthsBySelector()) w.guest = t->guest_encoding;
        }
    }
    const TrampolineShape* shape = trampolineShape(t->encoding, w);
    if (!shape->ok || shape->args.size() < least) return false;
    t->shape = shape;
    t->touches = least == 2 && isATouchCallback(t->selector.c_str(), t->encoding.c_str());

    t->closure = static_cast<ffi_closure*>(ffi_closure_alloc(sizeof(ffi_closure),
                                                             &t->code));
    // libffi reads the cif and does not write it; the shape is shared.
    if (!t->closure ||
        ffi_prep_closure_loc(t->closure, const_cast<ffi_cif*>(&shape->cif),
                             trampolineEntry, t, t->code) != FFI_OK) {
        if (t->closure) ffi_closure_free(t->closure);
        t->closure = nullptr;
        return false;
    }
    return true;
}

}  // namespace

// See the declaration.
bool ObjCBridge::keyValueStruct(const std::string& type, uint32_t* bytes) {
    std::vector<Field> fields;
    if (type.empty() || type[0] != '{' ||
        !valueFields(widenFrameworkStructs(withoutFieldNames(type)), fields))
        return false;
    if (bytes) *bytes = guestStructSize(fields);
    return true;
}

// See protocolEncodings.
size_t ObjCBridge::protocolsRead() {
    std::lock_guard<std::mutex> lock(protocolEncodings().mutex);
    return protocolEncodings().read.size();
}

const char* ObjCBridge::encodingTheProtocolsGive(const char* selector) {
    return protocolEncodingOf(selector);
}

void ObjCBridge::readProtocolsAhead() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                ProtocolEncodings& kept = protocolEncodings();
                std::lock_guard<std::mutex> lock(kept.mutex);
                if (!kept.settled) kept.readWhatIsNew();
            }
        });
    });
}

// Public only so the encoding probe can ask the question the registration path
// asks; see tools' --protoenc and the test that drives it.
std::string ObjCBridge::methodEncodingToRegister(const std::string& guest_enc,
                                                 const char* selector) {
    return hostAgreedEncoding(guest_enc, selector);
}

namespace {

// The native stand-in for a block the guest built.
//
// A block is the one argument whose caller does not merely hold it: Foundation
// loads `invoke` out of it and branches there, so a handle would be branched to
// and the guest's own literal has 32-bit fields at the wrong offsets -- which
// is precisely what CoreFoundation jumped into the first time an app passed one
// to enumerateObjectsUsingBlock:. The prefix here is the ABI's Block_layout as
// the host lays it out, so the branch lands in a libffi closure instead; the
// guest address it should re-enter rides along in the tail, because the ABI
// already hands the block itself back as the first argument.
struct NativeBlockDescriptor {
    unsigned long reserved;
    unsigned long size;
};

struct GuestBlock {
    void* isa;
    int32_t flags;
    int32_t reserved;
    void* invoke;
    const NativeBlockDescriptor* descriptor;
    // The guest bytes the invoke is handed as its own first argument. Not the
    // address this was wrapped from where that address was a frame: see
    // blockFor, which moves the literal onto the guest heap and points this at
    // the copy.
    uint32_t guest;
    // How much of a literal is at `guest`, or zero where nothing was copied and
    // it is the guest's own address. What the refresh in blockFor writes.
    uint32_t copy_size;
    // What the guest's literal held when this was built. A stack block sits in
    // a frame that will be handed out again, so a wrapper is only still the
    // right one for that address while both of these agree.
    uint32_t guest_invoke;
    uint32_t guest_descriptor;
    // Made for a block with no signature, to be held and messaged and not
    // called: an Ios32HeldBlock, whose invoke passes the block alone. See
    // blockFor.
    bool hold_only;
    // A wrapper made for one send's block argument (scopedBlockFor) is a
    // stack block, which a framework that keeps it copies; the host copy
    // takes a reference to `guest` -- `holds` says it did -- and gives it back
    // when the framework lets go of it, in the session these name. See
    // block_counts.mm. Unused in the wrappers blockFor makes. `in_flight`
    // counts the sends under way that handed the wrapper over; only while
    // one is may a framework copy it, or call it without copying it.
    ObjCBridge* bridge;
    uint64_t session;
    bool holds;
    uint32_t in_flight;
};

// Shared by every wrapper, and never read through: a block marked global is one
// _Block_copy hands straight back and _Block_release leaves alone, so the size
// never comes up. Its address doubles as the mark that says a block came from
// here, which is how one arriving back on the guest side is recognised.
const NativeBlockDescriptor kGuestBlockDescriptor = {0, sizeof(GuestBlock)};

// And the descriptor of a wrapper scopedBlockFor makes, with the copy and
// dispose helpers the runtime runs over a framework's copy of it: the helpers
// are in block_counts.mm. Its address is the same mark.
void scopedWrapperCopied(void* dst, const void* src);
void scopedWrapperDisposed(const void* block);
bool scopedWrapperCallable(const void* block);
struct ScopedBlockDescriptor {
    unsigned long reserved;
    unsigned long size;
    void (*copy)(void* dst, const void* src);
    void (*dispose)(const void* block);
};
const ScopedBlockDescriptor kScopedGuestBlockDescriptor = {0, sizeof(GuestBlock), scopedWrapperCopied,
                                                           scopedWrapperDisposed};

// The guest Block_literal a native block stands for, or zero for a block this
// bridge did not make -- one of Foundation's own, or one the host wrote.
// Passing those into the guest is a translation in the other direction and is
// not attempted; the guest is given null rather than something uncallable.
// A host block's own signature, out of its descriptor.
//
// The method encoding says only `@?` -- the ABI keeps a block's shape in the
// block, not in the signature of whatever it was passed to. A block compiled
// with BLOCK_HAS_SIGNATURE carries it after the descriptor's size, and after
// the copy and dispose helpers where it has them. Every block a framework
// hands out is compiled that way; one that is not gets the shape a completion
// handler most often has.
std::string nativeBlockSignature(const void* block) {
    struct Layout {
        const void* isa;
        int32_t flags;
        int32_t reserved;
        const void* invoke;
        struct Descriptor {
            unsigned long reserved;
            unsigned long size;
            // copy and dispose, then signature -- present per the flags.
            const void* rest[3];
        } const* descriptor;
    };
    const Layout* b = static_cast<const Layout*>(block);
    constexpr int32_t kHasCopyDispose = 1 << 25;
    constexpr int32_t kHasSignature = 1 << 30;
    if (b && b->descriptor && (b->flags & kHasSignature)) {
        const int at = (b->flags & kHasCopyDispose) ? 2 : 0;
        if (const char* sig = static_cast<const char*>(b->descriptor->rest[at])) {
            return sig;
        }
    }
    // Nothing said what shape it is. The guess must be conservative in the
    // one direction that matters: too few arguments and the block reads
    // registers libffi never set -- CFNetwork's willCacheResponse handler
    // retained whatever the guest had left in r1. Two object arguments is the
    // shape of nearly every completion handler, and an extra one the block
    // ignores costs nothing.
    static uint64_t unsigned_blocks = 0;
    if (++unsigned_blocks <= 20) {
        NSLog(@"ios32: a host block carries no signature; assuming v@?@");
    }
    return "v@?@";
}

uint32_t guestBlockAddress(const void* native) {
    const GuestBlock* b = static_cast<const GuestBlock*>(native);
    return b && (b->descriptor == &kGuestBlockDescriptor ||
                 static_cast<const void*>(b->descriptor) ==
                     static_cast<const void*>(&kScopedGuestBlockDescriptor))
               ? b->guest
               : 0;
}

// The part of -[UIView dealloc] that undoes what other objects hold of this
// view, done by hand for a guest view whose block is about to be recycled.
//
// UIKit's own -dealloc never runs for an instance of a synthesised class --
// it ends in free(), and the block is the guest heap's -- so the teardown is
// objc_destructInstance and nothing more. That releases the subviews, through
// UIKit's own .cxx_destruct, but a subview that something else still holds
// goes on naming this view as its superview, and this view is about to be a
// corpse and then somebody else's object. A panel whose -dealloc fills its
// labels in again on the way out is the case: its UITextView schedules a
// selection update for after the turn, and when that update walks up the
// superview chain to scale its caret it reaches the panel's recycled block --
// `-[UIView _backing_bounds]` from `-[UITextSelectionDisplayInteraction
// _updateSelectionIfNeeded...]`, through a delayed perform, on the phone and on
// the simulator alike.
//
// So each subview is taken out first, which is what clears its pointer back
// here, and the layer is told its delegate has gone -- a layer still in an
// animation outlives the view it draws, and Core Animation asks its delegate
// for actions. Nothing is done for a view that has no subviews and no layer
// yet, which is most of them.
//
// Not a view whose own storage is already dead. An ad view has gone to
// -subviews with the array behind it freed, and the launcher with it. Who
// over-released it is not known; what is known is that UIKit's own object ivars
// can be read without sending anything, so they are, and a view with one that
// is not an object any more is left as it is: a subview that goes on naming a
// corpse, which is what every view was before this function existed, rather
// than a fault.
//
// UIView's ivars are not in the SDK, and nothing published answers whether an
// object UIKit holds is still one: a getter hands back what it holds, dead or
// not, and some send it messages first -- -subviews asks the layer, the fault
// above. Of Mac Catalyst 26.7's 37 UIView ivars, 25 are objects, and seven of
// those have a getter the SDK declares (the window, the gesture recognizers,
// the layer and four layout guides). The slots are found by the runtime's
// list rather than by name, but they are UIKit's all the same, and a dead one
// is emptied below by writing it. _layer is the one named: the slot whose
// emptying UIKit could not survive, and one that is a CALayer when it is
// anything (iOS 16.4's UIKitCore exports its offset, and its -layer loads it
// and does nothing else; iOS 27.3's shared cache has the name). Telling that
// slot by its value against -layer would take only the name away.
static bool viewStorageIsDead(id self, const char** which) {
    struct Slot {
        ptrdiff_t offset;
        const char* name;
    };
    static const std::vector<Slot> slots = [] {
        std::vector<Slot> out;
        unsigned n = 0;
        Ivar* list = class_copyIvarList(objc_getClass("UIView"), &n);
        for (unsigned i = 0; i < n; ++i) {
            const char* type = ivar_getTypeEncoding(list[i]);
            if (type && type[0] == '@') {
                out.push_back({ivar_getOffset(list[i]), ivar_getName(list[i])});
            }
        }
        free(list);
        return out;
    }();
    // And the layer, which may be an object and still not be one any more:
    // freed and reissued, it is whatever malloc put there next. A teardown can
    // find an NSArray behind a view's _layer -- "an array was sent -sublayers"
    // -- and -subviews, which asks the layer, ends in the forwarding
    // machinery's trap a moment later.
    static Class layer_class = objc_getClass("CALayer");
    for (const Slot& slot : slots) {
        const void* held = nullptr;
        memcpy(&held, reinterpret_cast<const uint8_t*>(self) + slot.offset, sizeof held);
        if (!held || (reinterpret_cast<uintptr_t>(held) >> 63)) continue;
        if (!isNativeObject(held) || cfHeaderIsGone(held)) {
            *which = slot.name;
            return true;
        }
        if (layer_class && strcmp(slot.name, "_layer") == 0 &&
            !classDescendsFrom(nativeClassOf(held), layer_class)) {
            *which = slot.name;
            return true;
        }
    }
    return false;
}

// The same question asked of a whole tree, for a view about to be released:
// its last release frees its subviews, each of whose -dealloc reads its own
// ivars, so a dead object anywhere below is the fault that release would take.
bool viewTreeHasDeadStorage(id view, int depth) {
    const char* which = nullptr;
    if (viewStorageIsDead(view, &which)) return true;
    if (depth >= 32) return false;
    for (id sub in [view subviews]) {
        if (!isNativeObject((const void*)sub) || cfHeaderIsGone((const void*)sub) ||
            viewTreeHasDeadStorage(sub, depth + 1))
            return true;
    }
    return false;
}

// A controller's view points back at it -- UIView's _viewDelegate, a plain
// pointer, neither retained nor weak -- and -[UIViewController dealloc] is
// what clears it. A guest controller's teardown never runs that: its block
// goes back to the guest heap from the bridge, not through UIKit. So the view
// went on naming the controller, and whatever UIKit told the view next it told
// the controller as well.
//
// A guest controller may take its own view out of the window in its -dealloc,
// which in 2010 was tidiness. Today the move makes UIKit call
// -[UIViewController viewDidMoveToWindow:shouldAppearOrDisappear:] on the
// controller in the middle of deallocating, that takes a weak reference to it,
// and libobjc ends the process. Cut before the guest's -dealloc runs, so the
// guest keeps its view and the view no longer has a controller.
// And the controllers below it name it the same way: a child's
// _parentViewController and a presented controller's _parentModalViewController
// are plain pointers too, which -[UIViewController dealloc] clears and a guest
// controller's teardown did not. A navigation controller of the guest's went
// back to the heap with a live child still naming it; when the launcher later
// laid that child out, UIKit climbed from it to the dead parent for its window
// and read the weak slot libobjc had poisoned as the parent was destroyed.
// Asked with UIViewController's own methods, as above, and only of what is
// still an object; cleared only where it names this one.
//
// None of the three pointers is in the SDK -- UIView's _viewDelegate,
// UIViewController's _parentViewController and _parentModalViewController --
// nor is the presented list read below, and what is published to undo them
// sends a message to the controller being taken apart, which is what this is
// here to avoid. In iOS 16.4's UIKitCore (the simulator runtime's, read with
// otool), a child's -removeFromParentViewController loads _parentViewController
// and sends it -removeChildViewController:, and -presentedViewController asks
// -childModalViewController and, where that is nil, sends
// -presentedViewController to _parentViewController; a presented controller's
// dismissal runs the presentation machinery on its presenter, and a
// controller's -setView:nil moves its view and tells it. So the pointers are
// written.
//
// The presented list, an NSMutableArray, is what iOS 27.3's and Mac Catalyst
// 26.7's UIKit keep. iOS 16.4's UIKitCore has no such ivar but
// _childModalViewController, one controller, so there the lookup finds
// nothing and a presented controller is not cut. Looking that one up too
// would be a new use of the same kind, and is not made.
static void detachControllerFromItsChildren(id vc, Class vc_class) {
    static Ivar parent = class_getInstanceVariable(vc_class, "_parentViewController");
    static Ivar modal_parent = class_getInstanceVariable(vc_class, "_parentModalViewController");
    static IMP children_of = class_getMethodImplementation(vc_class, @selector(childViewControllers));
    // The presented ones read where UIKit keeps them rather than asked for:
    // -presentedViewController consults the presentation machinery, which is
    // not a thing to start on an object on its way out.
    static Ivar presented = class_getInstanceVariable(vc_class, "_childModalViewControllers");
    auto cut = [&](id below, Ivar slot) {
        if (!below || !slot || !isNativeObject((const void*)below)) return;
        if (!classDescendsFrom((const void*)object_getClass(below), vc_class)) return;
        if (object_getIvar(below, slot) == vc) object_setIvar(below, slot, nil);
    };
    if (parent && children_of) {
        id children = ((id (*)(id, SEL))children_of)(vc, @selector(childViewControllers));
        if (children && isNativeObject((const void*)children)) {
            for (id child in children) cut(child, parent);
        }
    }
    if (modal_parent && presented) {
        id shown = object_getIvar(vc, presented);
        if (shown && isNativeObject((const void*)shown) &&
            [shown isKindOfClass:[NSArray class]]) {
            for (id one in shown) cut(one, modal_parent);
        }
    }
}

static void detachControllerFromItsView(id vc) {
    static Class vc_class = objc_getClass("UIViewController");
    static Class view_class = objc_getClass("UIView");
    if (!vc_class || !view_class) return;
    if (!classDescendsFrom((const void*)object_getClass(vc), vc_class)) return;
    static Ivar back = class_getInstanceVariable(view_class, "_viewDelegate");
    if (!back) return;
    // UIViewController's own, so an override in the guest is not run on an
    // object on its way out -- and never -view, which would load one.
    static IMP loaded = class_getMethodImplementation(vc_class, @selector(viewIfLoaded));
    detachControllerFromItsChildren(vc, vc_class);
    id view = ((id (*)(id, SEL))loaded)(vc, @selector(viewIfLoaded));
    if (!view || !classDescendsFrom((const void*)object_getClass(view), view_class)) return;
    if (object_getIvar(view, back) == vc) object_setIvar(view, back, nil);
}

// What a stand-in's own -dealloc gives back, for an instance of a guest's
// subclass of the stand-in, whose teardown reaches neither that -dealloc nor
// the framework's: a web view's engine, which is a process; a film's player; a
// dialogue's labels. A stand-in a guest can subclass keeps all of it in
// -ios32LetGoOfItsOwn, which its -dealloc sends as well. Asked of the stand-in
// and not of the instance's class, whose resolver would be the guest's.
static void takeApartAStandInsOwn(id self) {
    static SEL own = sel_registerName("ios32LetGoOfItsOwn");
    Class c = object_getClass(self);
    while (c && strncmp(class_getName(c), "Ios32", 5) != 0) c = class_getSuperclass(c);
    Method m = c ? class_getInstanceMethod(c, own) : nullptr;
    if (m) ((void (*)(id, SEL))method_getImplementation(m))(self, own);
}

static void detachGuestViewForTeardown(id self) {
    detachControllerFromItsView(self);
    static Class view_class = objc_getClass("UIView");
    if (!view_class || !classDescendsFrom((const void*)object_getClass(self), view_class)) {
        takeApartAStandInsOwn(self);
        return;
    }
    // A dead object in one of UIKit's slots is let go of, and the view is then
    // taken apart as any other is. Not taking it apart left every subview it
    // held naming it as their superview, and its block went back to the heap
    // all the same, a few lines after this returned. A subview that
    // outlived the session -- a navigation bar kept because its own tree held
    // something dead -- then walked up into the recycled block: a guest window
    // held a dead constraint in _internalConstraints, and its bar's SwiftUI
    // host asked for its window geometry after the stop, reaching
    // CA::Layer::superlayer on a layer that was no longer one. The launcher
    // went with it. The slot is emptied without a release, since what it held
    // is already gone. Never the layer: a view with no layer is one UIKit
    // cannot take apart either, and that one is still left as it is.
    const char* dead = nullptr;
    for (int cleared = 0; viewStorageIsDead(self, &dead); ++cleared) {
        static int said = 0;
        Ivar slot = class_getInstanceVariable(view_class, dead);
        if (strcmp(dead, "_layer") == 0 || !slot || cleared >= 8) {
            if (said++ < 8) {
                NSLog(@"ios32: %s %p holds a dead object in UIView's %s; not taken apart",
                      object_getClassName(self), self, dead);
            }
            return;
        }
        const void* none = nullptr;
        memcpy(reinterpret_cast<uint8_t*>(self) + ivar_getOffset(slot), &none, sizeof none);
        if (said++ < 8) {
            NSLog(@"ios32: %s %p held a dead object in UIView's %s; let go of it",
                  object_getClassName(self), self, dead);
        }
    }
    takeApartAStandInsOwn(self);
    NSArray* subs = [[(id)self subviews] copy];
    for (id sub in [subs reverseObjectEnumerator]) [sub removeFromSuperview];
    [subs release];
    id layer = [(id)self layer];
    if ([layer delegate] == self) [layer setDelegate:nil];
}

// IOS32_RRTRACE's other half: who holds an instance, read off the heap. Every
// in-use block of every malloc zone is searched for the instance's address,
// each zone locked while it is read; a block that is an object is named with
// the ivar at that offset, and one that is not -- an array's storage, a
// dictionary's buckets, an autorelease page -- is looked for in turn, once.
// The trace says when a count went up; this says what still has it. A block's
// first word is read as an isa through isaClassMask, the bridge's own reading
// of which bits are the class.
extern "C" id objc_initWeak(id* location, id value);
extern "C" id objc_loadWeakRetained(id* location);
extern "C" void objc_destroyWeak(id* location);
namespace {
struct HeapHit {
    vm_address_t block;
    size_t size;
    size_t offset;
};

// The zones' enumerators read through a reader even in their own process;
// libmalloc's own fall back to one when given none, but caulk's calls it.
kern_return_t readInProcess(task_t, vm_address_t address, vm_size_t, void** out) {
    *out = reinterpret_cast<void*>(address);
    return KERN_SUCCESS;
}

size_t findOnHeap(uintptr_t want, HeapHit* hits, size_t room, uintptr_t skip) {
    struct Ctx {
        uintptr_t want, skip;
        HeapHit* hits;
        size_t room, n;
    } ctx{want, skip, hits, room, 0};
    vm_address_t* zones = nullptr;
    unsigned count = 0;
    if (malloc_get_all_zones(mach_task_self(), readInProcess, &zones, &count) != KERN_SUCCESS)
        return 0;
    for (unsigned i = 0; i < count; ++i) {
        malloc_zone_t* z = reinterpret_cast<malloc_zone_t*>(zones[i]);
        if (!z || !z->introspect || !z->introspect->enumerator) continue;
        if (z->introspect->force_lock) z->introspect->force_lock(z);
        z->introspect->enumerator(
            mach_task_self(), &ctx, MALLOC_PTR_IN_USE_RANGE_TYPE, zones[i], readInProcess,
            [](task_t, void* c, unsigned, vm_range_t* ranges, unsigned n) {
                Ctx* cx = static_cast<Ctx*>(c);
                for (unsigned r = 0; r < n; ++r) {
                    if (ranges[r].address == cx->skip) continue;
                    const uintptr_t* words = reinterpret_cast<const uintptr_t*>(ranges[r].address);
                    const size_t len = ranges[r].size / sizeof(uintptr_t);
                    for (size_t w = 0; w < len && cx->n < cx->room; ++w) {
                        if (words[w] == cx->want) {
                            cx->hits[cx->n++] = {ranges[r].address, ranges[r].size,
                                                 w * sizeof(uintptr_t)};
                        }
                    }
                }
            });
        if (z->introspect->force_unlock) z->introspect->force_unlock(z);
    }
    return ctx.n;
}

std::string nameHeapBlock(const HeapHit& h, const std::set<uintptr_t>& classes) {
    const uintptr_t isa = *reinterpret_cast<const uintptr_t*>(h.block) & isaClassMask();
    char buf[160];
    if (!classes.count(isa)) {
        snprintf(buf, sizeof buf, "block %#lx (%zu bytes) +%zu", (unsigned long)h.block, h.size,
                 h.offset);
        return buf;
    }
    Class cls = reinterpret_cast<Class>(isa);
    std::string ivar = "?";
    for (Class k = cls; k && ivar == "?"; k = class_getSuperclass(k)) {
        unsigned n = 0;
        Ivar* list = class_copyIvarList(k, &n);
        for (unsigned i = 0; i < n; ++i) {
            if ((size_t)ivar_getOffset(list[i]) == h.offset) ivar = ivar_getName(list[i]);
        }
        free(list);
    }
    snprintf(buf, sizeof buf, "%s %#lx +%zu (%s)", class_getName(cls), (unsigned long)h.block,
             h.offset, ivar.c_str());
    return buf;
}

// Up from a block that is not an object, to the first one that is: at each
// level the first few blocks that point at it, and only at their start or
// into them, since a list node or a table's storage is pointed at whole.
void describeUpward(const HeapHit& h, const std::set<uintptr_t>& classes, uintptr_t skip,
                    int depth, std::string path, std::set<vm_address_t>* seen) {
    std::string name = nameHeapBlock(h, classes);
    // Once each: a table's nodes point at one another, and every way through
    // them said the same.
    if (name.rfind("block ", 0) == 0 && !seen->insert(~h.block).second) return;
    // A collection is looked through: who has it is the question. Its word is
    // said too, which is what the guest's own code would show it by.
    // A framework's own only: it is asked for its count.
    const uintptr_t kind = *reinterpret_cast<const uintptr_t*>(h.block) & isaClassMask();
    const bool collection =
        classes.count(kind) && name.rfind("ios32", 0) != 0 && name.rfind("Ios32", 0) != 0 &&
        (classDescendsFrom((const void*)kind, [NSArray class]) ||
         classDescendsFrom((const void*)kind, [NSSet class]) ||
         classDescendsFrom((const void*)kind, [NSDictionary class]));
    if (collection) {
        if (!seen->insert(~h.block).second) return;
        char more[64];
        ObjCBridge* b = ObjCBridge::live();
        snprintf(more, sizeof more, " (word %#x, rc %ld, %lu in it)",
                 b ? b->existingHandleFor((const void*)h.block) : 0,
                 (long)CFGetRetainCount((CFTypeRef)h.block),
                 (unsigned long)[reinterpret_cast<NSArray*>(h.block) count]);
        name += more;
    }
    path += (path.empty() ? "" : " <- ") + name;
    if ((name.rfind("block ", 0) != 0 && !collection) || depth >= 7) {
        // An invocation names what it was for, and an animation its key path
        // -- asked only of a framework's own, since a class of the guest's
        // below either would answer a log's question with the guest's code;
        // that one is named by its class alone. See framework_object.h.
        const uintptr_t isa = *reinterpret_cast<const uintptr_t*>(h.block) & isaClassMask();
        std::string what;
        if (classes.count(isa) && classDescendsFrom((const void*)isa, [NSInvocation class])) {
            NSInvocation* inv = reinterpret_cast<NSInvocation*>(h.block);
            if (ios32::frameworkObjectToAsk(inv, [NSInvocation class],
                                            {@selector(selector), @selector(target),
                                             @selector(argumentsRetained)})) {
                what = std::string(" = -") + sel_getName(inv.selector) + " to " +
                       object_getClassName(inv.target) +
                       (inv.argumentsRetained ? ", retaining" : ", not retaining");
            } else {
                what = std::string(" = a ") + object_getClassName(inv) + ", not asked";
            }
        } else if (Class const animation = objc_getClass("CAAnimation");
                   animation && classes.count(isa) &&
                   classDescendsFrom((const void*)isa, animation)) {
            id anim = reinterpret_cast<id>(h.block);
            if (ios32::frameworkObjectToAsk(anim, animation, {@selector(delegate)})) {
                Class const property = objc_getClass("CAPropertyAnimation");
                id key = ios32::frameworkObjectToAsk(anim, property, {@selector(keyPath)})
                             ? [anim performSelector:@selector(keyPath)]
                             : nil;
                id delegate = [anim performSelector:@selector(delegate)];
                what = std::string(" = ") +
                       ([[ios32::forTheLog(key, NSString.class) description] UTF8String]
                            ?: "(no key path)") +
                       ", delegate " + object_getClassName(delegate) + ", rc " +
                       std::to_string((long)CFGetRetainCount((CFTypeRef)anim));
            } else {
                what = std::string(" = a ") + object_getClassName(anim) + ", not asked";
            }
        }
        NSLog(@"ios32: RR   held by %s%s", path.c_str(), what.c_str());
        return;
    }
    HeapHit up[4];
    const size_t above = findOnHeap(h.block, up, 4, skip);
    if (!above) {
        NSLog(@"ios32: RR   held by %s <- (nothing on the heap)", path.c_str());
        return;
    }
    for (size_t j = 0; j < above; ++j) describeUpward(up[j], classes, skip, depth + 1, path, seen);
}

void scanHoldersOf(id* weak_slot) {
    id me = objc_loadWeakRetained(weak_slot);
    if (!me) {
        NSLog(@"ios32: RR scan: gone");
        return;
    }
    std::set<uintptr_t> classes;
    unsigned n = 0;
    Class* all = objc_copyClassList(&n);
    for (unsigned i = 0; i < n; ++i) classes.insert(reinterpret_cast<uintptr_t>(all[i]));
    free(all);
    static HeapHit hits[64];
    const uintptr_t skip = reinterpret_cast<uintptr_t>(weak_slot);
    const size_t found = findOnHeap(reinterpret_cast<uintptr_t>(me), hits, 64, skip);
    NSLog(@"ios32: RR scan %p %s rc=%ld (one is this scan's): %zu holders on the heap", (void*)me,
          object_getClassName(me), (long)CFGetRetainCount((CFTypeRef)me), found);
    std::set<vm_address_t> seen;
    for (size_t i = 0; i < found; ++i) {
        const HeapHit h = hits[i];
        describeUpward(h, classes, skip, 0, "", &seen);
    }
    [me release];
}
}  // namespace

// IOS32_RRTRACE's taps: -retain and -release on the class itself, each
// passing to the superclass's after saying who asked. A class with a retain
// of its own takes the slow path for every count it keeps, which is the cost
// of the answer and why it is behind the environment. Ten host frames each,
// beyond this one; a nib load alone is some hundreds of lines, so there is no
// cap short of the one that keeps a runaway loop from filling the disk.
void traceRetainsOf(Class cls) {
    static std::atomic<int> said{0};
    auto frames = []() -> std::string {
        void* pcs[12];
        const int n = backtrace(pcs, 12);
        std::string out;
        for (int i = 2; i < n; ++i) {
            Dl_info info{};
            const char* name = dladdr(pcs[i], &info) && info.dli_sname ? info.dli_sname : "?";
            out += out.empty() ? "" : " < ";
            out += name;
        }
        return out;
    };
    Class const super_cls = class_getSuperclass(cls);
    const SEL retain_sel = sel_registerName("retain");
    const SEL release_sel = sel_registerName("release");
    class_addMethod(cls, retain_sel, imp_implementationWithBlock(^id(id me) {
        IMP up = class_getMethodImplementation(super_cls, retain_sel);
        id r = ((id (*)(id, SEL))up)(me, retain_sel);
        if (said.fetch_add(1) < 20000)
            NSLog(@"ios32: RR retain %p %s rc=%ld < %s", (void*)me, object_getClassName(me),
                  (long)CFGetRetainCount((CFTypeRef)me), frames().c_str());
        return r;
    }), "@@:");
    class_addMethod(cls, release_sel, imp_implementationWithBlock(^(id me) {
        const long before = (long)CFGetRetainCount((CFTypeRef)me);
        if (said.fetch_add(1) < 20000)
            NSLog(@"ios32: RR release %p %s rc=%ld < %s", (void*)me, object_getClassName(me),
                  before - 1, frames().c_str());
        // The guest's own release, by the frames that sent it -- the bridge's
        // ffi call straight into this tap: three seconds later, when a
        // dismissal it started has finished, the heap says who has the
        // instance still. The first six only.
        static std::atomic<int> scans{0};
        const bool scan =
            before > 1 &&
            frames().rfind("ffi_call_SYSV < ffi_call_int < _ZN5ios3210ObjCBridge11msgSendBody", 0) == 0 &&
            scans.fetch_add(1) < 6;
        IMP up = class_getMethodImplementation(super_cls, release_sel);
        ((void (*)(id, SEL))up)(me, release_sel);
        if (scan) {
            id* slot = static_cast<id*>(calloc(1, sizeof(id)));
            objc_initWeak(slot, me);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                               scanHoldersOf(slot);
                               objc_destroyWeak(slot);
                               free(slot);
                           });
        }
    }), "v@:");
}

// -dealloc for synthesised classes. An instance of one of these lives in the
// guest window, not the host heap, so NSObject's dealloc -- which ends in
// free() -- must never see it.
//
// The block goes back to the session that issued it. This is the one moment at
// which that is safe: objc_destructInstance is what clears the weak references
// to the object, so after it the process-wide tables that made reissuing an
// address dangerous no longer name this one.
void guestDealloc(id self, SEL cmd) {
    // Whatever the mark still says, an object being torn down is not one to
    // initialise. A guest -dealloc hands self to a framework -- [[NSNotification
    // Center defaultCenter] removeObserver:self] is the whole idiom -- and
    // that is an object argument like any other, so hostInitIfRaw would have
    // reached for the initialiser on the way past. For a view controller the
    // guest allocates, never initialises and releases, that is
    // -[UIViewController _doCommonSetup] taking a weak reference to an object
    // in the middle of deallocating, which libobjc ends the process for.
    // Dropped here, before the guest's own teardown runs.
    if (g_bridge) g_bridge->forgetUninitialised(self);
    // A stand-in dying on the host's count must not take the guest's object
    // with it. The proxy's retain count and the Swift object's are two
    // different numbers: UIKit balancing its own retains around a subview
    // can bring the proxy to zero while the guest still holds the object it
    // stands for -- and running the guest's dealloc chain then destroyed a
    // live Swift view, freed the proxy, and left swift_proxies_ answering
    // with the freed pointer. The next crossing handed UIKit whatever the
    // allocator had reissued there, which need not be a view at all. The proxy
    // is left allocated instead -- not freed, not chained -- which is a leak
    // the size of the map that already never forgets it.
    //
    // Not the stand-in of an instance laid out the guest's way, though, whose
    // count is the object's own and whose zero is the object's end: it goes on
    // to the guest's chain and to recycleInstance below, which gives back the
    // guest's block with it. See standInForFixedLayout.
    if (g_bridge) {
        // Asked once, not twice: swiftObjectOf is a map lookup and this is a
        // dealloc, which UIKit does a great many of.
        if (const uint32_t stood_for = g_bridge->swiftObjectOf(self);
            stood_for && !g_bridge->countsStandIn(self)) {
            // On a budget. Every retain UIKit balances around a subview can
            // bring a stand-in to zero, so a Swift guest that builds and tears
            // down a list reaches this once per cell per scroll -- and the
            // line says the same thing every time.
            static uint64_t kept = 0;
            if (++kept <= 20) {
                NSLog(@"ios32: a stand-in for guest %#x reached zero; kept",
                      stood_for);
            }
            return;
        }
    }
    // A guest view being torn down while it is still in a hierarchy is one
    // UIKit is still holding, and freeing it is what left a dead object in a
    // superview's subviews: -[UIView hitTest:withEvent:] walks that array and
    // retains each, and on the phone -- and now, under heavy touch input, on
    // the simulator -- it retained one whose block had been recycled and
    // reissued, and went down in objc_retain on garbage.
    //
    // It reached dealloc at all because the guest over-released it past the
    // retain its superview holds; the count is already wrong, and the only
    // question left is whether the wrongness is a leak or a crash. Kept, like
    // the Swift stand-in above: not destructed, not recycled, so the array
    // UIKit walks still finds a whole object. A guest that removed the view
    // first leaves superview and window nil and is not caught here.
    //
    // Sent through id rather than UIView*, because this file also builds for
    // the offline harness on a Mac, where there is no such type. Nothing is
    // lost: the guard is already the class lookup, which answers nil there, so
    // the two sends are only ever made to something that is a UIView.
    if (g_bridge) {
        static Class view_class = objc_getClass("UIView");
        // Walked, not asked: the instance is a guest's, and an NSProxy of the
        // guest's forwards -isKindOfClass: through its own
        // -methodSignatureForSelector:, which a guest's may answer with nil --
        // NSProxy then aborts the launcher from inside this dealloc.
        if (view_class && classDescendsFrom((const void*)object_getClass(self), view_class) &&
            ([(id)self superview] || [(id)self window])) {
            static uint64_t kept = 0;
            if (++kept <= 20) {
                NSLog(@"ios32: a guest %s reached zero while still in a view "
                      @"hierarchy; kept, so UIKit does not walk a freed one",
                      class_getName(object_getClass(self)));
            }
            return;
        }
    }
    Class cls = object_getClass(self);
    // A -dealloc the guest wrote further up the chain runs first, and instead.
    //
    // class_addMethod does nothing when the class itself defines -dealloc, and
    // that was taken for the whole of the problem. It is not: a subclass that
    // defines none *inherits* one, and adding ours to the subclass shadows the
    // superclass's. An app built that way -- a base class whose -dealloc does
    // the teardown, a subclass that defines no dealloc of its own -- had the
    // subclass's instances destructed without ever being told, and whatever
    // that teardown was to put back stayed as it was.
    //
    // Asked of each class's own method list rather than through
    // class_getMethodImplementation, which walks up and would answer with this
    // function every time. Where a guest one is found it is called and nothing
    // else happens here: its own [super dealloc] reaches the super-send path,
    // which is what recycles the instance.
    for (Class c = class_getSuperclass(cls); c; c = class_getSuperclass(c)) {
        // Only classes this bridge synthesised. The chain does not stop at the
        // guest's own root -- above it are UIViewController, UIResponder,
        // NSObject -- and calling one of *those* -dealloc directly hands the
        // instance to the framework's teardown, which ends in free() on a block
        // that came out of the guest's object heap:
        // ___BUG_IN_CLIENT_OF_LIBMALLOC_POINTER_BEING_FREED_WAS_NOT_ALLOCATED,
        // through -[UIViewController dealloc], on the first scene change.
        if (!g_bridge || !g_bridge->isSynthesisedClass((const void*)c)) break;
        IMP guest_imp = nullptr;
        unsigned n = 0;
        Method* list = class_copyMethodList(c, &n);
        for (unsigned i = 0; i < n && !guest_imp; ++i) {
            if (method_getName(list[i]) != cmd) continue;
            IMP imp = method_getImplementation(list[i]);
            if (imp != (IMP)guestDealloc) guest_imp = imp;
        }
        free(list);
        if (guest_imp) {
            ((void (*)(id, SEL))guest_imp)(self, cmd);
            return;
        }
    }
    // Measured before the teardown, because after it the object is not one.
    size_t size = class_getInstanceSize(cls);
    detachGuestViewForTeardown(self);
    objc_destructInstance(self);
    if (g_bridge) g_bridge->recycleInstance(self, size);
}

// +allocWithZone: for synthesised classes. Guest code reaches its ivars by
// pointer arithmetic on self, so the instance has to live where a 32-bit
// pointer can name it.
// The synthesised classes with a .cxx_construct of their own. See addGuestMethods.
std::mutex& cxxCtorMutex() {
    static std::mutex m;
    return m;
}
std::unordered_set<const void*>& cxxCtorClasses() {
    static std::unordered_set<const void*> classes;
    return classes;
}

// Each of an instance's C++ constructors, the root-most class's first, the
// way the runtime runs them for a class its image marked. Only a class's own
// .cxx_construct is sent, by implementation: a send by selector would reach
// the most derived one every time.
//
// Not where the runtime will do it itself. A class takes "has a C++
// constructor" from its superclass when it is made, so below a framework class
// that has one, every guest constructor is run by objc_constructInstance and a
// second run here would build each object twice.
// What +[CALayer allocWithZone:] leaves in an instance that a bare
// objc_constructInstance does not. CALayer keeps its own retain count, in the
// first word of its _attr, and +alloc starts it at one; constructed in place
// it starts at zero, which Core Animation reads as a layer on its way out.
// Such a layer is shown when it first goes into a tree, and nothing added
// under it afterwards ever reaches the render server: where one of the guest's
// own layers holds a whole menu, the screen stays black, every animation on
// what it holds unfinished. A plain CALayer constructed in a calloc'd block
// behaves the same, and one from +alloc does not, so it is the construction and
// not the window. Every place this side makes an instance in place goes through
// here.
//
// _attr is not in the SDK, and nothing published sets that count. The
// instance has to be where the guest's 32-bit pointers can name it, and
// +allocWithZone: takes no say in where (the runtime ignores the zone).
// iOS 16.4's QuartzCore (the simulator runtime's, read with otool) shows
// what +alloc does: +[CALayer allocWithZone:] lets NSObject allocate and then
// stores 1 at _attr's offset, 8; and -retain, through CALayerRetain, leaves a
// count of 0 as it is -- it takes 0 for a layer on its way out. Measured on
// Mac Catalyst 26.7: an in-place layer's count is 0, and -retain and
// CFRetain both answer the layer and leave it 0; -retainCount answers 1 for
// it as for one from +alloc, so nothing published even tells the two apart.
// With the 1 written here, the in-place layer's 32 bytes are those +alloc
// leaves.
static void startAsAllocated(id obj) {
    static Class const layer = objc_getClass("CALayer");
    static const ptrdiff_t count_at = [] {
        Ivar iv = layer ? class_getInstanceVariable(layer, "_attr") : nullptr;
        return iv ? ivar_getOffset(iv) : static_cast<ptrdiff_t>(-1);
    }();
    if (!obj || count_at < 0 || !classDescendsFrom((const void*)object_getClass(obj), layer))
        return;
    *reinterpret_cast<int32_t*>(reinterpret_cast<uint8_t*>(obj) + count_at) = 1;
}

static void runGuestCxxConstructors(id obj, Class cls) {
    static SEL ctor = sel_registerName(".cxx_construct");
    std::vector<Class> chain;
    {
        std::lock_guard<std::mutex> held(cxxCtorMutex());
        const auto& classes = cxxCtorClasses();
        if (classes.empty()) return;
        for (Class c = cls; c; c = class_getSuperclass(c)) {
            if (!g_bridge->isSynthesisedClass((const void*)c)) {
                if (class_getInstanceMethod(c, ctor)) return;
                break;
            }
            if (classes.count((const void*)c)) chain.push_back(c);
        }
    }
    for (auto it = chain.rbegin(); it != chain.rend(); ++it) {
        unsigned n = 0;
        Method* list = class_copyMethodList(*it, &n);
        IMP imp = nullptr;
        for (unsigned i = 0; i < n && !imp; ++i) {
            if (method_getName(list[i]) == ctor) imp = method_getImplementation(list[i]);
        }
        free(list);
        if (imp) ((id (*)(id, SEL))imp)(obj, ctor);
    }
}

id guestAllocWithZone(id self, SEL cmd, void* zone) {
    Class cls = (Class)self;
    const uint32_t meta = g_bridge->swiftMetadataFor((const void*)cls);
    // A managed object is Core Data's to allocate, as every one it fetches
    // already is. -initWithEntity:insertIntoManagedObjectContext: replaces an
    // instance that is not of the entity's own dynamic subclass, and frees
    // the one it was sent to -- a block out of the guest's object heap, here,
    // which libmalloc ends the process for. An [[alloc] init] of a managed
    // object's class is all it takes. A Swift class keeps its stand-in, which
    // is the host's to free.
    static Class const managed = objc_getClass("NSManagedObject");
    if (!meta && managed && classDescendsFrom((const void*)cls, managed)) {
        static IMP const core_data = method_getImplementation(
            class_getClassMethod(managed, @selector(allocWithZone:)));
        return ((id (*)(id, SEL, void*))core_data)(self, cmd, zone);
    }
    ++g_guest_allocs;
    size_t size = class_getInstanceSize(cls);
    // A Swift class's stored properties are at offsets its compiled code
    // holds as constants, after a superclass this side may have laid out
    // narrower -- SwiftObject's isa and eight-byte count are twelve bytes
    // there, and the host's stand-in for it is not. So the block is as big
    // as the guest's own class says. An object made through +allocWithZone: and
    // given sixteen bytes for a class of twenty reads a stored property out of
    // whatever was allocated after it.
    const uint32_t fixed = meta ? 0 : g_bridge->fixedLayoutGuestClass((const void*)cls);
    if (meta || fixed)
        size = std::max<size_t>(size, g_bridge->guestDeclaredSize((const void*)cls));
    uint32_t addr = g_bridge->allocGuest(size);
    if (!addr) return nil;
    void* block = g_bridge->memory().host(addr);
    memset(block, 0, size);
    // A Swift class's instance keeps the *guest's* metadata in its first word,
    // because Swift's compiled dispatch reads it there without asking the
    // runtime anything. The host is given a stand-in rather than this block --
    // the two runtimes want different things in the same four bytes, and the
    // object is one object.
    if (meta) {
        g_bridge->memory().write<uint32_t>(addr, meta);
        id stand_in = (id)g_bridge->swiftProxyFor(addr, (void*)cls);
        if (stand_in) runGuestCxxConstructors(stand_in, cls);
        return stand_in;
    }
    // The same arrangement for a class whose compiled code reads its ivars at
    // constant offsets from a four-byte isa (see guestIvarsAtFixedOffsets):
    // the guest's block is laid out the guest's way, its own class_t in the
    // first word and its ivars from +4, and the host is given a stand-in.
    // Unlike a Swift object's, the stand-in's count is the object's: the
    // map's reference is this +alloc's, the guest's retains and releases
    // reach it, and its last release is the guest's -dealloc and the end of
    // both blocks (see standInForFixedLayout). Its C++ members are built in
    // the guest's block, which is where the stand-in sends them.
    if (fixed) {
        g_bridge->memory().write<uint32_t>(addr, fixed);
        id stand_in = (id)g_bridge->standInForFixedLayout(addr, (void*)cls);
        if (stand_in) runGuestCxxConstructors(stand_in, cls);
        return stand_in;
    }
    id made = objc_constructInstance(cls, block);
    startAsAllocated(made);
    // Allocated and nothing more. Whether that is the whole of this object's
    // initialisation is not known until the guest sends it something; see
    // hostInitIfRaw, which is where the answer arrives.
    g_bridge->noteUninitialised(made, cls);
    g_bridge->noteGuestInstance(made);
    if (made) runGuestCxxConstructors(made, cls);
    return made;
}

// The ivar key-value coding would have reached for, in the order it tries
// them: _key, _isKey, key, isKey.
//
// Only the guest's own are named this way. Every ivar a native superclass
// brought with it has an encoding the runtime can read, so KVC settled it long
// before anything here was asked.
Ivar guestKeyIvar(id self, NSString* key) {
    if (!key.length) return nullptr;
    NSString* capital = [[key substringToIndex:1].uppercaseString
        stringByAppendingString:[key substringFromIndex:1]];
    Class cls = object_getClass(self);
    for (NSString* name in @[[@"_" stringByAppendingString:key],
                             [@"_is" stringByAppendingString:capital], key,
                             [@"is" stringByAppendingString:capital]]) {
        if (Ivar iv = class_getInstanceVariable(cls, name.UTF8String)) return iv;
    }
    return nullptr;
}

// Whether the key is one of ours to answer at all, which ivar answers it, and
// what that ivar holds: '@' for an object's handle, or the letter of a scalar
// with its width in the guest. Zero where the key is not ours.
//
// Only the ivars the guest declared as objects or as one of the scalars
// key-value coding sets from a number. A four-byte blob holding a count would
// take a handle just as willingly, and the guest would read it back as one;
// declared `i`, it takes -intValue of what it is given, which is what a
// device's key-value coding writes into an ivar it reaches directly. A guest
// can keep its attributes in float ivars and set each by key, with no setter
// anywhere, or set a BOOL whose property is read-only.
//
// And only where the class says its ivars may be reached, which is the
// question a device asks before it looks for one.
//
// A struct is `{`: a device's key-value coding sets one from an NSValue and
// answers with one, whatever struct it is, and has no answer for a union. A
// game's actions come out of a file that names cocos2d's own ivars, a
// CGPoint `endPosition` among them, and raised on the first.
char guestKeyKind(id self, NSString* key, Ivar* out, uint32_t* bytes) {
    ObjCBridge* b = g_bridge;
    Ivar iv = b ? guestKeyIvar(self, key) : nullptr;
    if (!iv) return 0;
    char kind = b->holdsObject(iv) ? '@' : b->scalarIvar(iv, bytes);
    if (!kind) return 0;
    if (kind == '@') *bytes = 4;
    if (![object_getClass(self) accessInstanceVariablesDirectly]) return 0;
    *out = iv;
    return kind;
}

// Where a scalar ivar's bytes are: in the guest's own block where the instance
// is laid out there, and in the instance otherwise.
uint8_t* guestKeyBytes(id self, Ivar iv, uint32_t bytes) {
    if (uint8_t* at = g_bridge->guestIvarBytes(self, iv, bytes)) return at;
    return reinterpret_cast<uint8_t*>(self) + ivar_getOffset(iv);
}

// The type of a guest's struct ivar as this side spells it.
std::string guestKeyStruct(Ivar iv) {
    return widenFrameworkStructs(withoutFieldNames(g_bridge->guestIvarType(iv)));
}

// What an NSValue holds, in the guest's layout of the type it says it is; a
// number is one field. Empty for a type nothing here can lay out.
std::vector<uint8_t> guestBytesOfValue(NSValue* value) {
    const std::string enc = value.objCType ?: "";
    std::vector<Field> fields;
    const char* p = enc.c_str();
    if (!valueFields(enc, fields)) {
        fields.clear();
        if (!flattenMember(p, fields, false) || fields.empty()) return {};
    }
    std::vector<uint8_t> native(nativeStructSize(fields) + 8, 0), guest(guestStructSize(fields), 0);
    [value getValue:native.data()];
    nativeStructToGuest(g_bridge->memory(), fields, native.data(), guest.data());
    return guest;
}

// -setValue:forUndefinedKey: for synthesised classes: an outlet, connected.
//
// A nib carries its outlets by name and connects each with setValue:forKey:.
// The ivar is there under exactly that name -- but every guest ivar is
// reserved as an opaque blob of the guest's own width (see materialiseClass),
// and KVC has no setter for a type it cannot read, so it calls the key
// undefined and raises. For a table cell's outlet that raise ends the process:
// the cell's awakeFromNib fails with it, tableView:cellForRowAtIndexPath:
// returns nil, and UITableView aborts.
//
// Here rather than in accessors of our own because this is the one hook the
// runtime reaches only after everything of its own has missed -- a real
// setter, then the four ivar spellings -- so it cannot shadow an inherited
// accessor, and a guest ivar called `text` on a UILabel subclass still means
// UILabel's own setter.
void guestSetUndefinedKey(id self, SEL cmd, id value, NSString* key) {
    Ivar iv = nullptr;
    uint32_t bytes = 0;
    const char kind = guestKeyKind(self, key, &iv, &bytes);
    if (!kind) {
        // Foundation's own answer, in its own words. Reached by implementation
        // rather than by super because a guest class may inherit from another
        // guest class and both carry this method, so a super send from the
        // receiver's class would arrive straight back here.
        auto raise = (void (*)(id, SEL, id, NSString*))class_getMethodImplementation(
            [NSObject class], cmd);
        raise(self, cmd, value, key);
        return;
    }
    if (kind != '@') {
        // A scalar: nil is the class's -setNilValueForKey:, which raises
        // unless the guest wrote one; anything else is asked for the value as
        // the ivar's type, which is how a string sets a float and how a value
        // that cannot answer raises. Written at the guest's width, where the
        // guest's own code reads it.
        if (!value) {
            [self setNilValueForKey:key];
            return;
        }
        uint8_t* at = guestKeyBytes(self, iv, bytes);
        switch (kind) {
            case '{': {
                const std::vector<uint8_t> held = guestBytesOfValue(value);
                memcpy(at, held.data(), std::min<size_t>(held.size(), bytes));
                break;
            }
            case 'c': { const char v = [value charValue]; memcpy(at, &v, 1); break; }
            case 'C': { const unsigned char v = [value unsignedCharValue]; memcpy(at, &v, 1); break; }
            case 'B': { const uint8_t v = [value boolValue] ? 1 : 0; memcpy(at, &v, 1); break; }
            case 's': { const short v = [value shortValue]; memcpy(at, &v, 2); break; }
            case 'S': { const unsigned short v = [value unsignedShortValue]; memcpy(at, &v, 2); break; }
            case 'i': { const int v = [value intValue]; memcpy(at, &v, 4); break; }
            case 'I': { const unsigned v = [value unsignedIntValue]; memcpy(at, &v, 4); break; }
            case 'l': { const int32_t v = static_cast<int32_t>([value longValue]); memcpy(at, &v, 4); break; }
            case 'L': { const uint32_t v = static_cast<uint32_t>([value unsignedLongValue]); memcpy(at, &v, 4); break; }
            case 'q': { const long long v = [value longLongValue]; memcpy(at, &v, 8); break; }
            case 'Q': { const unsigned long long v = [value unsignedLongLongValue]; memcpy(at, &v, 8); break; }
            case 'f': { const float v = [value floatValue]; memcpy(at, &v, 4); break; }
            case 'd': { const double v = [value doubleValue]; memcpy(at, &v, 8); break; }
        }
        return;
    }
    // What the guest's own code will read out of that ivar, which is the whole
    // point of writing it here rather than storing the pointer.
    uint32_t handle = g_bridge->handleFor(value);
    // KVC's object setter retains what it stores, and a class of this era
    // releases its outlets in -dealloc to match. The old value is left alone:
    // an outlet is connected once, onto an instance +allocWithZone: has just
    // zeroed, and four bytes this side cannot vouch for are not something to
    // send release to.
    [value retain];
    // Counted as the guest's own, which is whose release gives it back.
    if (value && g_bridge->ledgered(handle)) g_bridge->guestTookReference((const void*)value);
    if (uint32_t* word = g_bridge->guestIvarWord(self, iv)) *word = handle;
    else memcpy(reinterpret_cast<uint8_t*>(self) + ivar_getOffset(iv), &handle, 4);
}

// The nearest class above this one that the host owns, for the same reason
// hostInitIfRaw walks one: a guest class may inherit from another guest class
// and both carry a method added here, so a super send from the receiver's own
// class arrives straight back where it started.
//
// Above every guest class, and not merely the first class that is not one.
// Key-value observing subclasses an observed object's class at run time, so
// NSKVONotifying_X is a host class *under* a guest one -- and it overrides
// only the setters, so -loadView asked of it is the guest class's, which is
// guestLoadView again. Where a guest observes one of its own view controllers,
// asking for that controller's view recurses until the stack runs out.
Class nearestHostClass(id self) {
    ObjCBridge* b = g_bridge;
    Class found = nullptr;
    for (Class c = object_getClass(self); c; c = class_getSuperclass(c)) {
        if (b && b->isSynthesisedClass((const void*)c)) found = nullptr;
        else if (!found) found = c;
    }
    return found;
}

// A guest view left over on top of a guest window, with nothing in it, does
// not take the touch away from what is under it.
//
// An app of this era takes a view it has finished with off the screen by
// letting go of the object: the last reference goes and UIKit removes it. That
// cannot happen here. The handle table holds every host object the guest made
// for the length of the session on purpose -- see guestTookReference -- so a
// view the guest added to its window is still in that window after everything
// that owned it is gone. What is left is invisible and still hit-tests, and
// whatever is under it stops answering. It is the hole
// -setRootViewController: closes for a whole window, one level down.
//
// An ad banner is the shape of it. A guest puts one across the bottom of its
// window -- 320x50 -- and the SDK fills it in when the ad arrives. The server
// it asks has been gone for a decade, so nothing ever arrives, and the era took
// the empty view away again when its owner was deallocated. Here it stays over
// every scene after that one, and whatever buttons a later screen has on that
// line cannot be pressed at all.
//
// Only a view with nothing to press. Something in it -- a subview, a drawn
// layer, a background, a gesture recogniser, a control, a touch method of the
// guest's own -- is a view that means to be pressed, and this leaves every one
// of those alone. Asked at each touch, so a banner that does load an ad takes
// its touches back with it.
//
// And only a view the guest hung directly on its own window, which is the
// shape a leftover overlay has: a view inside the guest's own tree is placed
// by a layout that is still running, and an empty one there is somebody's
// spacer.
#if TARGET_OS_IPHONE
BOOL guestEmptyPointInside(id self, SEL, CGPoint point, id) {
    UIView* v = (UIView*)self;
    const BOOL inside = CGRectContainsPoint(v.bounds, point);
    if (!inside) return NO;
    UIWindow* window = v.window;
    if (!window || v.superview != (UIView*)window) return YES;
    ObjCBridge* b = g_bridge;
    if (!b) return YES;
    const std::vector<void*>& windows = b->guestWindows();
    if (std::find(windows.begin(), windows.end(), (void*)window) == windows.end())
        return YES;
    if (v.subviews.count || v.layer.contents || v.layer.sublayers.count) return YES;
    // A layer that is not a plain CALayer is a surface something draws into --
    // the guest's own GL view is a CAMetalLayer here -- and a view that draws
    // is not an empty one whatever its contents property says.
    if (![v.layer isMemberOfClass:[CALayer class]]) return YES;
    if (v.gestureRecognizers.count) return YES;
    if ([v isKindOfClass:[UIControl class]]) return YES;
    if (UIColor* bg = v.backgroundColor) {
        if (CGColorGetAlpha(bg.CGColor) > 0.01) return YES;
    }
    // A touch method of the guest's own, which is a view that is listening
    // whether or not anything was ever drawn in it. Compared against UIView's,
    // because a guest override is a trampoline and is nothing else's.
    Class cls = object_getClass(self);
    static Class view_class = [UIView class];
    for (SEL sel : {@selector(touchesBegan:withEvent:),
                    @selector(touchesEnded:withEvent:),
                    @selector(touchesMoved:withEvent:)}) {
        if (class_getMethodImplementation(cls, sel) !=
            class_getMethodImplementation(view_class, sel))
            return YES;
    }
    static std::set<std::string> said;
    const char* name = class_getName(cls);
    if (said.size() < 8 && said.insert(name).second) {
        NSLog(@"ios32: %s is an empty %g x %g on the guest's window with "
              @"nothing to press; touches go through it",
              name, v.bounds.size.width, v.bounds.size.height);
    }
    return NO;
}
#else
BOOL guestEmptyPointInside(id, SEL, CGPoint, id) { return NO; }
#endif

// The bundle a guest view controller looks for its nib in.
//
// -[UIViewController nibBundle] is nil for every controller a nib decoded: the
// nib archives UINibName and no bundle at all. Answered here so that a guest
// which reads it back gets its own -- UIKit's own view loading does not go
// through this accessor, which is what guestLoadView is for.
//
// Only when UIKit has no answer of its own. A guest that named a bundle meant
// that bundle.
id guestNibBundle(id self, SEL cmd) {
    ObjCBridge* b = g_bridge;
    Class host = nearestHostClass(self);
    auto sup = host ? (id (*)(id, SEL))class_getMethodImplementation(host, cmd)
                    : nullptr;
    id theirs = sup ? sup(self, cmd) : nil;
    if (theirs || !b) return theirs;
    return (id)b->guestBundle();
}

// A guest view controller's view, out of the guest's own bundle.
//
// -[UIViewController loadView] looks the nib up in the controller's nib bundle
// or, for the nil every archived controller has, in +[NSBundle mainBundle] --
// which in this process is the launcher's, and holds no guest's resources. The
// lookup misses, UIKit makes the bare UIView it makes when there is no nib at
// all, and every outlet in the class stays nil.
//
// A tab bar app whose tabs all come out of its main nib gets that empty view
// for every one: a tab fetches its list, stores it, and then sends -reloadData
// to nil. An empty screen over a request that succeeded is what that looks like
// from outside. The guest's own -initWithNibName:bundle: has been handed the
// guest bundle for a nil argument since long before this; a controller UIKit
// builds out of a nib never passes through that call.
//
// This is UIKit's own rule, with the bundle corrected: the archived nib name
// if there is one, otherwise the class's own name -- the name the guest
// compiled, not the prefixed one this side registers. Nothing is invented when
// the bundle has no such nib: super runs and does exactly what it did before.
// For a class with a -loadView of its own that calls super, see
// installGuestNibsUnderTheirOwnLoadView.
// A guest's title, kept out of its navigation controller's tab bar item.
//
// -[UIViewController setTitle:] names the controller, and UIKit of this era
// carries that name up: a title set on the root of a navigation controller
// reaches the *navigation controller's* tab bar item, which is the one on the
// screen. iOS of the guest's own era did not -- a child's title stayed with
// the child, and the tab kept whatever the nib gave it.
//
// A tab made from a UITabBarSystemItem has a name that is UIKit's own and is
// not a string in the app at all. A controller under such a tab sets its title
// meaning the navigation bar; on a phone of 2012 the tab underneath kept its
// system name, and here it took the controller's title.
//
// Restored rather than refused, and only when there was a name there to lose:
// a tab bar item with no title of its own is one whose name has always come
// from the controller, and taking that away would leave an app with unlabelled
// tabs it never had.
// What a section header with a title is worth, when the guest never said.
//
// -[UITableView sectionHeaderHeight] is taken literally now: a header is that
// tall and the title is laid out against its bottom, so a value smaller than
// the title needs puts the label above the header and the scroll view clips
// it. UIKit of the guest's era treated it as a floor and grew a titled header
// to fit.
//
// It is not a value an app of that era chose. Interface Builder archives 10.0
// for a grouped table because 10.0 is what it shows -- UISectionHeaderHeight
// 10, UISectionFooterHeight 10 -- whether or not the sections are titled. A
// first section's label then ends up at y = -12 in a header 10 tall, so the top
// of the list is cut off; later ones sit over the gap the previous section
// leaves and only look tight.
//
// Answered per section rather than by moving the table's own property,
// because a section with no title is a plain gap and that gap is the number
// the app really did choose. Installed only on a class that answers for its
// titles and not for its heights -- a guest that names a height means it.
#if TARGET_OS_IPHONE
double guestSectionHeight(id self, SEL cmd, id table, long section, SEL title) {
    id text = ((id (*)(id, SEL, id, long))objc_msgSend)(self, title, table, section);
    static const bool watch = getenv("IOS32_NIBWATCH") != nullptr;
    if (watch)
        NSLog(@"ios32: nib: %s asked for section %ld's height, title %@",
              object_getClassName(self), section, text);
    if ([text isKindOfClass:[NSString class]] && [(NSString*)text length])
        return UITableViewAutomaticDimension;
    // No title, and then this has to answer exactly what UIKit answers with no
    // delegate method at all, or it changes a layout it was not asked about.
    // A plain table gives an untitled section nothing, and a band appears over
    // its first row the moment this returns the table's own number. A grouped
    // one gives it the gap between sections, which is a number the app really
    // did choose.
    UITableView* tv = (UITableView*)table;
    if (tv.style != UITableViewStyleGrouped) return 0;
    return cmd == @selector(tableView:heightForFooterInSection:)
               ? tv.sectionFooterHeight
               : tv.sectionHeaderHeight;
}

double guestHeaderHeight(id self, SEL cmd, id table, long section) {
    return guestSectionHeight(self, cmd, table, section,
                              @selector(tableView:titleForHeaderInSection:));
}

double guestFooterHeight(id self, SEL cmd, id table, long section) {
    return guestSectionHeight(self, cmd, table, section,
                              @selector(tableView:titleForFooterInSection:));
}
#else
double guestHeaderHeight(id, SEL, id, long) { return 0; }
double guestFooterHeight(id, SEL, id, long) { return 0; }
#endif

#if TARGET_OS_IPHONE
void guestSetTitle(id self, SEL cmd, id title) {
    UIViewController* vc = (UIViewController*)self;
    UINavigationController* nav = vc.navigationController;
    UITabBarItem* item = (nav && nav != (UIViewController*)vc) ? nav.tabBarItem : nil;
    NSString* was = [[item.title copy] autorelease];
    Class host = nearestHostClass(self);
    auto sup = host ? (void (*)(id, SEL, id))class_getMethodImplementation(host, cmd)
                    : nullptr;
    if (sup) sup(self, cmd, title);
    if (!was.length || [item.title isEqualToString:was]) return;
    if (g_bridge && g_bridge->noteTabTitleKept(was.UTF8String)) {
        NSLog(@"ios32: %s named itself %@; the tab above it keeps %@, which is "
              @"what a phone of its own era showed",
              object_getClassName(self), title, was);
    }
    item.title = was;
}
#else
void guestSetTitle(id, SEL, id) {}
#endif
