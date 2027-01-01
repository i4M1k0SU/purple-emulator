// Part of core/src/bridge/objc_bridge.mm: sends that go through NSInvocation, format strings read from the guest's arguments, and msgSend().
// A view initialised a second time, which used to be allowed.
//
// -[UIView initWithFrame:] raises NSInternalInconsistencyException, "View was
// already initialized", when the receiver already has its UIKit half. That
// assertion is newer than these apps, and a guest may depend on its absence:
// its main view comes out of the main nib -- alloc, initWithCoder:, layerClass,
// layer -- and the code that installs it then sends -initWithFrame: to that
// same instance. The raise comes back out through the send, so everything the
// app does after the init does not happen -- and for an EAGLView of this era
// what comes after the init is the context and
// -renderbufferStorage:fromDrawable:. No layer is ever given to the colour
// renderbuffer, so no render pass can open: every draw is lost as "the layer
// has no drawable", and the screen stays black while the guest runs its loop at
// sixty frames a second.
//
// What the old runtime did is answer the same object, so that is what is
// answered here. The frame goes on as well, because it is the one part of
// -initWithFrame: a caller can observe -- and a caller that passes a different
// rectangle to a second init means it.
//
// Narrow on purpose. It is this one assertion, by its own text, on a selector
// that begins with "init"; anything else UIKit raises is still a raise. And
// the text is read only where the raise is NSException's own class answering
// with a framework's string, through -rangeOfString:options: alone
// (frameworkExceptionSays): what was caught may be the guest's exception,
// whose -reason is its own code, and that is no assertion of UIKit's; and an
// app of this age may bring its own -containsString: or -hasPrefix:, which
// must not decide whether UIKit's own assertion is recognised.
bool ios32AnswerRepeatedInit(id receiver, SEL sel, NSException* raised) {
#if TARGET_OS_IPHONE
    if (!receiver || !raised) return false;
    // And -init sent to a class, which the same old runtime answered with the
    // class: +[NSObject init] returned self, and today's raises "cannot init
    // a class object". A view controller that sends -init to one of its classes
    // from -loadView never loads its views.
    if (object_isClass(receiver) && sel == @selector(init) &&
        ios32::frameworkExceptionSays(raised, @selector(reason), @"cannot init a class object",
                                      0)) {
        static bool said_class = false;
        if (!said_class) {
            said_class = true;
            NSLog(@"ios32: +[%s init] answered with the class, as the runtime this "
                  @"app was written for did",
                  class_getName((Class)receiver));
        }
        return true;
    }
    if (!ios32::frameworkExceptionSays(raised, @selector(reason), @"View was already initialized",
                                       NSAnchoredSearch))
        return false;
    if (strncmp(sel_getName(sel), "init", 4) != 0) return false;
    static bool said = false;
    if (!said) {
        said = true;
        NSLog(@"ios32: -[%s %s] on a view that was initialised already; "
              @"answering the receiver, which is what the runtime this app "
              @"was written for did",
              class_getName(object_getClass(receiver)), sel_getName(sel));
    }
    return true;
#else
    (void)receiver; (void)sel; (void)raised;
    return false;
#endif
}

// Foundation's refusal of a second -start, for an app whose own system took one
// while the thread ran: nothing is done and the send comes back. Whether it runs
// is NSThread's to say, not a guest's override of -isExecuting; a thread that
// has ended is refused as ever. See aRunningThreadMayBeStartedAgain.
bool ios32LetsAThreadRunOn(id receiver, SEL sel, NSException* raised) {
    if (!receiver || !raised || sel != @selector(start)) return false;
    if (!ios32::aRunningThreadMayBeStartedAgain(ios32::guestLinkedSdkTold())) return false;
    Class threads = [NSThread class];
    Class of = object_getClass(receiver);
    while (of && of != threads) of = class_getSuperclass(of);
    if (!of || !ios32::frameworkExceptionSays(raised, @selector(reason),
                                              @"attempt to start the thread again", 0))
        return false;
    IMP running = class_getMethodImplementation(threads, @selector(isExecuting));
    if (!((BOOL (*)(id, SEL))running)(receiver, @selector(isExecuting))) return false;
    static std::atomic<bool> said{false};
    if (!said.exchange(true))
        NSLog(@"ios32: -[%s start] on a thread that is running; it runs on, as an app linked before "
              @"iOS 4 was answered",
              class_getName(object_getClass(receiver)));
    return true;
}

// UIKit's refusal to put a view into the one it is the mask of. Up to iOS 18 it went in
// and was the mask no more, so the mask is taken off by UIKit's own setter and the view
// put in again. Read by what the receiver's mask is and not by the text, which names two
// views. The phone's -maskView goes on naming it, and ours does not: UIKit would refuse
// the next view that is put in. See docs/bridge.md, "A name the framework took since".
bool ios32TakesItsMaskIn(id receiver, SEL sel, NSException* raised,
                         const std::function<void(size_t, void*)>& argument) {
#if TARGET_OS_IPHONE
    const bool puts_in = sel == @selector(addSubview:) || sel == @selector(insertSubview:atIndex:) ||
                         sel == @selector(insertSubview:belowSubview:) || sel == @selector(insertSubview:aboveSubview:);
    if (!puts_in || !raised || ![receiver isKindOfClass:UIView.class]) return false;
    UIView* view = nil;
    argument(2, &view);
    const SEL get = @selector(maskView), set = @selector(setMaskView:);
    if (!view || ((id (*)(id, SEL))class_getMethodImplementation(UIView.class, get))(receiver, get) != view) return false;
    Class framework = object_getClass(receiver);
    ios32::ObjCBridge* const bridge = ios32::ObjCBridge::live();
    while (bridge && bridge->isSynthesisedClass((const void*)framework)) framework = class_getSuperclass(framework);
    const IMP puts = class_getMethodImplementation(framework, sel);
    [[view retain] autorelease];
    ((void (*)(id, SEL, id))class_getMethodImplementation(UIView.class, set))(receiver, set, nil);
    if (sel == @selector(addSubview:)) {
        ((void (*)(id, SEL, id))puts)(receiver, sel, view);
    } else {
        uintptr_t place = 0;  // an index or a view: one register either way
        argument(3, &place);
        ((void (*)(id, SEL, id, uintptr_t))puts)(receiver, sel, view, place);
    }
    static std::atomic<bool> said{false};
    if (!said.exchange(true))
        NSLog(@"ios32: -[%s %s] with the receiver's own mask; it is the mask no more and goes in",
              class_getName(object_getClass(receiver)), sel_getName(sel));
    return true;
#else
    (void)receiver; (void)sel; (void)raised; (void)argument;
    return false;
#endif
}

// What CoreFoundation of the guest's day read before a string's first character: whatever
// was there. A constant of an image's has the image's own bytes before it; a string of
// 8-bit characters made at run time, mutable or not, has its length in a byte, nought where
// it is past 255; one of 16-bit ones the high half of its length, which is nought. A byte is
// a character of the system's 8-bit encoding, MacRoman. Further back lie the object's own
// words or the heap's, which nothing can have counted on, and those are nought here.
uint16_t ObjCBridge::unitBeforeTheFirst(const void* string, int64_t place) const {
    NSString* const s = (NSString*)string;
    uint8_t byte = 0;
    const uint32_t literal = existingHandleFor(string);
    if (literal && isImageLiteral(literal)) {
        const bool wide = memory_.read<uint32_t>(literal + 4) & 0x10;
        const int64_t at = int64_t{memory_.read<uint32_t>(literal + 8)} + place * (wide ? 2 : 1);
        if (at < 0 || !memory_.isMapped(static_cast<uint32_t>(at))) return 0;
        if (wide) return memory_.read<uint16_t>(static_cast<uint32_t>(at));
        byte = memory_.read<uint8_t>(static_cast<uint32_t>(at));
    } else if (place == -1) {
        const NSUInteger length = s.length;
        if (length <= 255 && [s canBeConvertedToEncoding:NSASCIIStringEncoding])
            byte = static_cast<uint8_t>(length);
    }
    if (byte < 0x80) return byte;
    NSString* const one = [[NSString alloc] initWithBytes:&byte length:1 encoding:NSMacOSRomanStringEncoding];
    const unichar unit = one.length ? [one characterAtIndex:0] : 0;
    [one release];
    return unit;
}

// Foundation's refusal of a place before a string's first character, which the guest's did
// not make of three sends. A place is an NSUInteger and -1 the largest there is, but
// -characterAtIndex: compared it with the length as the signed number CFIndex is, and
// -getCharacters:range: and -substringWithRange: compared the range's end, which for a range
// of one from -1 is nought -- as a signed number the first and an unsigned one the second, so
// that a range that ends before the first character is refused by -substringWithRange: alone.
// Every other send refused such a place then as today, and goes on raising. More than a page
// back is no place any string answered for. What was raised is not asked its name, which
// was NSRangeException's and is NSInvalidArgumentException's today: for a place before the
// first there is nothing else the three refuse.
bool ObjCBridge::answeredBeforeTheFirst(void* receiver, void* sel,
                                        const std::function<void(size_t, void*)>& argument,
                                        uint64_t* answer) {
    const SEL asked = (SEL)sel;
    const bool one = asked == @selector(characterAtIndex:);
    const bool get = asked == @selector(getCharacters:range:);
    const bool part = asked == @selector(substringWithRange:);
    if (!one && !get && !part) return false;
    const void* const of = (const void*)object_getClass((id)receiver);
    if (!classDescendsFrom(of, [NSString class]) || isSynthesisedClass(of)) return false;
    NSString* const me = (NSString*)receiver;
    NSRange range = NSMakeRange(0, 1);
    argument(get ? 3 : 2, one ? (void*)&range.location : (void*)&range);
    const int32_t from = static_cast<int32_t>(range.location), count = static_cast<int32_t>(range.length);
    const int64_t length = static_cast<int64_t>(me.length), end = int64_t{from} + count;
    if (from >= 0 || from < -4096 || count < 0 || end > length || (part && end < 0)) return false;

    std::vector<unichar> units(static_cast<size_t>(count));
    const int64_t before = std::min<int64_t>(count, -int64_t{from});
    for (int64_t i = 0; i < before; ++i) units[i] = unitBeforeTheFirst(receiver, from + i);
    if (end > 0) [me getCharacters:units.data() + before range:NSMakeRange(0, static_cast<NSUInteger>(end))];
    if (one) {
        *answer = units[0];
    } else if (part) {
        *answer = reinterpret_cast<uint64_t>([NSString stringWithCharacters:units.data() length:units.size()]);
    } else if (count) {
        uint8_t* into = nullptr;
        argument(2, &into);
        const int64_t at = into - memory_.host(0);
        const uint64_t bytes = units.size() * sizeof(unichar);
        if (at <= 0 || at > UINT32_MAX || !memory_.isWritable(static_cast<uint32_t>(at)) ||
            static_cast<uint64_t>(at) + bytes > memory_.regionEnd(static_cast<uint32_t>(at)))
            return false;
        memory_.writeBytes(static_cast<uint32_t>(at), units.data(), static_cast<uint32_t>(bytes));
    }
    static std::atomic<int> said{0};
    if (said.fetch_add(1) < 4)
        NSLog(@"ios32: -%s asked for %d character(s) at %d of a string of %lld; answered as "
              @"CF did, with what lay before the first",
              sel_getName(asked), count, from, (long long)length);
    return true;
}

// Whether a raise is UIKit refusing a thread that is not the main one, which
// the senders answer by sending again from the main thread. Read by its text,
// and the text only where the raise is NSException's own class answering with
// a framework's string, through -rangeOfString:options: alone
// (frameworkExceptionSays): a guest's exception class may answer -reason with
// its own code, and it is not UIKit's refusal -- it is raised on, as every
// raise that is not one is.
bool ios32MainThreadRefusal(NSException* raised) {
    return ios32::frameworkExceptionSays(raised, @selector(reason), @"main thread", 0);
}

// Whether a raise out of -initWithFrame: sent to a button +buttonWithType:
// already made is UIKit's assertion that it is initialised already, which
// msgSendBody answers as -setFrame:. Read through the rule, as
// ios32MainThreadRefusal reads its raise.
bool ios32AButtonWasMadeAlready(NSException* raised) {
    return ios32::frameworkExceptionSays(raised, @selector(reason), @"already initialized", 0);
}

// A second -initWithCoder: on a view that is one already: what the archive
// says of the view is still applied.
//
// A view class of the era may write its -initWithCoder: as `[super init]` and
// then `[super initWithCoder:coder]` -- a game's GL view may. The first
// makes the view, with an empty frame; the second was, on the runtime the
// app was written for, the decode: the nib's bounds, centre and autoresizing
// mask. Today the second raises "View was already initialized",
// ios32AnswerRepeatedInit answers the receiver, and nothing is decoded: the
// view stays {{0, 0}, {0, 0}}, is never laid out, -layoutSubviews never makes
// its framebuffer, and every draw is lost for want of a render pass under
// the archived window's white.
//
// So the part of the decode a caller can observe is made here, from the keys
// UIKit's own archives use, each only when the archive has it: the geometry,
// and the few plain properties beside it. Subviews and constraints are not
// decoded twice -- the first init made none and a view written this way has
// none in its nib to speak of.
void ios32ApplyRepeatedCoderInit(id receiver, SEL sel, id coder) {
#if TARGET_OS_IPHONE
    if (sel != @selector(initWithCoder:) || !receiver || object_isClass(receiver)) return;
    if (![NSThread isMainThread] || ![receiver isKindOfClass:UIView.class]) return;
    if (!coder || ![coder isKindOfClass:NSCoder.class] ||
        ![(NSCoder*)coder allowsKeyedCoding]) {
        return;
    }
    UIView* view = (UIView*)receiver;
    NSCoder* archive = (NSCoder*)coder;
    @try {
        // Bounds before centre, as UIKit decodes them: the frame is made of
        // both, around the centre.
        if ([archive containsValueForKey:@"UIBounds"])
            view.bounds = [archive decodeCGRectForKey:@"UIBounds"];
        if ([archive containsValueForKey:@"UICenter"])
            view.center = [archive decodeCGPointForKey:@"UICenter"];
        if ([archive containsValueForKey:@"UIAutoresizingMask"])
            view.autoresizingMask =
                (UIViewAutoresizing)[archive decodeIntegerForKey:@"UIAutoresizingMask"];
        if ([archive containsValueForKey:@"UIHidden"])
            view.hidden = [archive decodeBoolForKey:@"UIHidden"];
        if ([archive containsValueForKey:@"UIOpaque"])
            view.opaque = [archive decodeBoolForKey:@"UIOpaque"];
        if ([archive containsValueForKey:@"UIAlpha"])
            view.alpha = [archive decodeDoubleForKey:@"UIAlpha"];
        if ([archive containsValueForKey:@"UITag"])
            view.tag = [archive decodeIntegerForKey:@"UITag"];
        if ([archive containsValueForKey:@"UIBackgroundColor"]) {
            id colour = [archive decodeObjectForKey:@"UIBackgroundColor"];
            if ([colour isKindOfClass:UIColor.class]) view.backgroundColor = colour;
        }
    } @catch (NSException* e) {
        // What was caught may be the guest's own exception class, answering
        // -reason with its own code: asked only through the rule. See
        // framework_object.h.
        NSLog(@"ios32: the archive of a view initialised twice could not be read: %@",
              ios32::exceptionForTheLog(e));
        return;
    }
    static bool said = false;
    if (!said) {
        said = true;
        NSLog(@"ios32: -[%s initWithCoder:] on a view that was initialised already; "
              @"its archived geometry is applied: %@",
              class_getName(object_getClass(receiver)), NSStringFromCGRect(view.frame));
    }
#else
    (void)receiver; (void)sel; (void)coder;
#endif
}

// An encoding with every run of bitfields written as the unsigned ints that
// hold them, which is a spelling NSMethodSignature can read.
//
// It cannot read a bitfield. -[NSNumber decimalValue] is
// `{?=b8b4b1b1b18[8S]}16@0:8`, and the signature made from that answers a
// return type of `{?}` and a return length of 0: NSInvocation then gives the
// method no room to return its 20 bytes into, and the host wrote them through
// a null pointer. A guest can ask its prices for -decimalValue. The
// bits go into an unsigned int whatever their declared width, which is how
// Foundation declares NSDecimal and how both ABIs lay it out, so `I` per 32
// bits has the same size, alignment and bytes as the fields it replaces.
static std::string encodingWithoutBitfields(const char* enc) {
    std::string out;
    if (!enc) return out;
    if (!strchr(enc, 'b')) return enc;
    uint32_t bits = 0;
    auto flush = [&] {
        for (; bits > 0; bits = bits > 32 ? bits - 32 : 0) out += 'I';
    };
    for (const char* p = enc; *p;) {
        if (*p == 'b' && isdigit((unsigned char)p[1])) {
            ++p;
            uint32_t n = 0;
            while (isdigit((unsigned char)*p)) n = n * 10 + (uint32_t)(*p++ - '0');
            // A field that would straddle the unit starts a new one.
            if (bits % 32 && bits % 32 + n > 32) bits += 32 - bits % 32;
            bits += n;
            continue;
        }
        flush();
        if (*p == '{' || *p == '(') {
            // The name, which may hold any letter at all.
            while (*p && *p != '=' && *p != '}' && *p != ')') out += *p++;
            continue;
        }
        if (*p == '"') {
            out += *p++;
            while (*p && *p != '"') out += *p++;
            if (*p) out += *p++;
            continue;
        }
        out += *p++;
    }
    flush();
    return out;
}

// What a raise out of UIKit leaves behind.
//
// UIKit makes a view its current trait environment for the length of an
// update -- saved, set, restored -- and a raise that unwinds through it skips
// the restore, so the view stays UIKit's fallback trait environment for as
// long as the process lives. On a device that raise ended the app; here the
// bridge catches it and the session goes on. When -[UITableView endUpdates]
// raised "Invalid batch updates" in one such session, the table view was let go
// of with the session's other objects, and the launcher's own tab bar then
// asked UIKit for the current fallback traits and faulted on the freed view. A
// view a raise came out of is kept for the life of the process: one view
// against a pointer UIKit never clears.
static void keepAfterRaise(id receiver) {
#if TARGET_OS_IPHONE
    if (!receiver || ![NSThread isMainThread] || object_isClass(receiver)) return;
    if (![receiver isKindOfClass:[UIView class]]) return;
    static NSMutableSet* kept = [[NSMutableSet alloc] init];
    [kept addObject:receiver];
#endif
}

// Whether an encoding has a union anywhere in it. A struct's name and a quoted
// class name are stepped over, as a C++ name can hold a parenthesis:
// `{function<void (int)>=...}` has no union in it.
static bool encodingHasUnion(const char* p) {
    while (p && *p) {
        if (*p == '"') {
            ++p;
            while (*p && *p != '"') ++p;
            if (*p) ++p;
            continue;
        }
        if (*p == '{') {
            ++p;
            while (*p && *p != '=' && *p != '}') ++p;
            continue;
        }
        if (*p == '(') return true;
        ++p;
    }
    return false;
}

// What a raise out of a framework method comes to, whichever way the send was
// made: msgSendInvocation's and msgSendPlainStruct's are this one. The
// exception is already the pool's.
BridgeResult ObjCBridge::hostSendRaised(Interpreter& interpreter, void* receiver_v,
                                        void* sel_v, void* exception_v) {
    id receiver = (id)receiver_v;
    SEL sel = (SEL)sel_v;
    NSException* e = (NSException*)exception_v;
    BridgeResult result;
    CpuState& cpu = interpreter.cpu();
    keepAfterRaise(receiver);
    // A framework's raise that the guest means to catch.
    //
    // A guest of this era uses @catch as control flow, and a raise out of
    // Foundation is one it wrote a handler for as readily as one of its
    // own. Muneris broadcasts a lifecycle selector to every plugin
    // conforming to MunerisPluginProtocol and lets +[NSInvocation
    // invocationWithMethodSignature:nil] raise for each plugin that does
    // not implement it; -[AbstractMunerisPluginExecutor callPlugin:]
    // catches NSException and calls -retryNext. Five of the guest's frames
    // were on the unwind chain declaring that catch when this turned the
    // raise into an error instead, and the first plugin that did not
    // implement the selector ended the guest's whole launch.
    //
    // Offered, not forced: raiseHostObjCException answers false with
    // nothing to say when no frame of the guest's catches, and then this
    // reports the raise exactly as it always has.
    {
        std::string why;
        if (libc_.raiseHostObjCException(handleFor((void*)e), interpreter, *this,
                                         &why)) {
            ++messages_;
            if (uint32_t at = libc_.takeResume()) cpu.pc() = at;
            result.handled = true;
            return result;
        }
        if (!why.empty()) {
            result.error = why;
            return result;
        }
    }
    // A reason is not promised. An exception raised with none answers nil,
    // nil's UTF8String is a null pointer, and appending that is a strlen
    // of address zero -- which took the host down while this very message
    // was being composed, one appearance-proxy send into a guest's first
    // viewDidLoad. And what was caught may be the guest's own exception
    // class, answering -reason or -name with its own code: they are asked
    // only through the rule, and the string they hand back written only
    // where it is a framework's -- as UTF-8 that is never null, since a
    // string -UTF8String cannot convert answers null. See framework_object.h.
    const std::string why = ios32::exceptionForTheLogUTF8(e);
    result.error = std::string("exception from -[") +
                   class_getName(object_getClass(receiver)) + " " +
                   sel_getName(sel) + "]: " + why;
    return result;
}

// N doubles and nothing else, which is what a CGSize, a CGRect and a
// CGAffineTransform are on this side. Up to four of them come back in d0-d3
// and more through the indirect result register; declared as what it is, the
// compiler makes either call.
template <int N>
struct PlainDoubles {
    double v[N];
};

template <int N>
static void sendForDoubles(id receiver, SEL sel, double* out) {
    const PlainDoubles<N> got =
        ((PlainDoubles<N>(*)(id, SEL))objc_msgSend)(receiver, sel);
    memcpy(out, got.v, sizeof got.v);
}

static const int kMostPlainDoubles = 8;

static void sendForDoubles(int n, id receiver, SEL sel, double* out) {
    switch (n) {
        case 1: sendForDoubles<1>(receiver, sel, out); break;
        case 2: sendForDoubles<2>(receiver, sel, out); break;
        case 3: sendForDoubles<3>(receiver, sel, out); break;
        case 4: sendForDoubles<4>(receiver, sel, out); break;
        case 5: sendForDoubles<5>(receiver, sel, out); break;
        case 6: sendForDoubles<6>(receiver, sel, out); break;
        case 7: sendForDoubles<7>(receiver, sel, out); break;
        case 8: sendForDoubles<8>(receiver, sel, out); break;
    }
}

// A send with nothing after _cmd that answers a struct of doubles, made as a
// typed call.
//
// Every struct return went through NSInvocation: a signature parsed from the
// encoding, an invocation made for it, both in a pool of their own, the struct
// laid out again from the encoding and three vectors to carry it. That is
// some microseconds a send, where the device's own objc_msgSend_stret was a
// tenth of one, and a guest may put the send in a loop's condition: one walks
// a picture a pixel at a time and asks the picture its -size before each one,
// twenty million times before its first screen is up.
//
// What is answered here is the narrowest shape of that: no arguments, and a
// return that is one to eight doubles on this side -- a point, a size, a
// rectangle, edge insets, an affine transform. The shape is read from the
// Method's encoding once and kept with the Method's body, so a Method given
// another body is read again. Everything else is declined and goes on to
// NSInvocation as it did:
//
//  - a method whose body is a trampoline into the guest, which is the guest's
//    method and not a framework's;
//  - a send that would lend the turn or hop to the main thread, which
//    msgSendInvocation knows how to do;
//  - an init, which has an answer of its own for one of UIKit's raises;
//  - any send at all under IOS32_INVWATCH, which is that path's diagnostic,
//    and under IOS32_NOPLAINSTRUCT, which is how the two are compared.
//
// The body of msgSend has run by now, so the special cases, the guest's own
// methods and the trace line are all behind this. A raise comes to
// hostSendRaised, as NSInvocation's does.
bool ObjCBridge::msgSendPlainStruct(Interpreter& interpreter, void* receiver_v, void* sel_v,
                                    void* method_v, const char* enc,
                                    BridgeResult& result, const void* widths_cls) {
#if defined(__arm64__)
    static const bool off = getenv("IOS32_NOPLAINSTRUCT") != nullptr ||
                            getenv("IOS32_INVWATCH") != nullptr;
    if (off || !receiver_v || !method_v || !enc) return false;
    id receiver = (id)receiver_v;
    SEL sel = (SEL)sel_v;
    const Method m = (Method)method_v;
    const IMP imp = method_getImplementation(m);

    // The table by class's entry, for a selector it may know: a struct of
    // the guest's laid out otherwise than its name says is not this path's.
    // Kept with the Method, as a SentShape keeps it.
    const void* const entry =
        widths_cls ? guestWidthsFor(widths_cls, sel_v, sel_getName(sel), nullptr) : nullptr;
    PlainStruct& shape = plain_structs_[(const void*)m];
    if (shape.enc != enc || shape.imp != (const void*)imp || shape.guest != entry) {
        shape = PlainStruct{};
        shape.enc = enc;
        shape.imp = (const void*)imp;
        shape.guest = entry;
        // The return, and then self and _cmd and the end of the string. A
        // union or an array is left to the path that has always read them.
        std::vector<Field> fields;
        const char* after = enc;
        bool plain = *enc == '{' && flattenStruct(after, fields, false) &&
                     !fields.empty() && fields.size() <= kMostPlainDoubles &&
                     memchr(enc, '(', after - enc) == nullptr &&
                     memchr(enc, '[', after - enc) == nullptr;
        // Not where the table by class lays the struct out otherwise than its
        // name does: UIFloatRange's two CGFloats are a struct with no name,
        // which this would hand back as two doubles. A -[CALayer position]
        // the table has, a CGPoint either way, stays here.
        // An entry that does not pair with this encoding is another method's
        // under the selector's name -- AssetsLibrary's -size is a long long,
        // a view's a CGSize -- and is not this send's, as on the other paths.
        if (plain && entry) {
            const std::vector<std::string> guest =
                pairedGuestTypes(enc, static_cast<const GuestWidths*>(entry));
            std::vector<Field> laid = fields;
            if (!guest.empty() && takeGuestLayout(laid, guest[0].c_str())) {
                for (size_t i = 0; plain && i < fields.size(); ++i)
                    plain = laid[i].guest_size == fields[i].guest_size;
            }
        }
        uint8_t narrowed = 0;
        for (size_t i = 0; plain && i < fields.size(); ++i) {
            const Field& f = fields[i];
            plain = f.kind == 'd' && f.native_size == 8 &&
                    (f.guest_size == 4 || f.guest_size == 8);
            if (f.guest_size == 4) narrowed |= static_cast<uint8_t>(1u << i);
        }
        if (plain) {
            auto digits = [&] {
                while (*after >= '0' && *after <= '9') ++after;
            };
            digits();
            plain = *after == '@';
            if (plain) {
                ++after;
                digits();
                plain = *after == ':';
            }
            if (plain) {
                ++after;
                digits();
                plain = *after == '\0';
            }
        }
        // And a body that is a framework's. The trampolines standing as the
        // guest's methods are the realm's; this is asked once a Method.
        if (plain) {
            if (const ClassRealm* realm = static_cast<const ClassRealm*>(class_realm_)) {
                plain = !realm->standing((const void*)imp);
            }
        }
        if (plain) {
            shape.doubles = static_cast<uint8_t>(fields.size());
            shape.narrowed = narrowed;
        }
    }
    if (!shape.doubles) return false;

    const char* sel_name = sel_getName(sel);
    if (strncmp(sel_name, "init", 4) == 0) return false;
    static const std::vector<uint64_t> no_words;
    if (sendBlocksOutsideTheGuest(receiver, sel_name, no_words)) return false;
    const bool on_main = [NSThread isMainThread];
#if TARGET_OS_IPHONE
    if (!on_main && !insideOwnDrawCallback() &&
                    (mainThreadOnlyReceiver(receiver) ||
                     mainThreadOnlyApplicationSend(receiver, sel_name) ||
                     mainThreadOnlyNibSend(receiver, sel_name) ||
                     mainThreadOnlyStandInSend(receiver, sel_name))) {
        return false;
    }
#endif

    // Copied out: the call may come back into the bridge, and the map may
    // grow under it.
    const int n = shape.doubles;
    const uint8_t narrowed = shape.narrowed;
    double wide[kMostPlainDoubles] = {};
    NSException* raised = nil;
    {
        const HostCall out(*this);
        @try {
            sendForDoubles(n, receiver, sel, wide);
        } @catch (NSException* e) {
            raised = [e retain];
        }
    }
    if (raised) {
        // UIKit refusing a thread that is not the main one: sent again from
        // the main thread, which is msgSendInvocation's to do. It sends from
        // here first, as it always has, and is refused as this was. Read
        // through the rule; see ios32MainThreadRefusal.
        if (!on_main && ios32MainThreadRefusal(raised)) {
            [raised release];
            return false;
        }
        result = hostSendRaised(interpreter, receiver_v, sel_v, (void*)[raised autorelease]);
        return true;
    }
    ++messages_;
    ++plain_struct_sends_;

    // Into the buffer the guest gave objc_msgSend_stret in r0, in its own
    // widths: a CGFloat is a float there, and a double that is one on both
    // sides is copied. Each as the device's framework left it, as the other
    // two paths answer a struct: see frameworkStructAnswer.
    CpuState& cpu = interpreter.cpu();
    uint8_t guest[kMostPlainDoubles * 8];
    uint32_t guest_size = 0;
    for (int i = 0; i < n; ++i) {
        if (narrowed & (1u << i)) {
            const float f = frameworkAnswer(cpu, static_cast<float>(wide[i]));
            memcpy(guest + guest_size, &f, 4);
            guest_size += 4;
        } else {
            const double d = frameworkAnswer(cpu, wide[i]);
            memcpy(guest + guest_size, &d, 8);
            guest_size += 8;
        }
    }
    const uint32_t dst = cpu.r[0];
    memory_.writeBytes(dst, guest, guest_size);
    cpu.r[0] = dst;
    // The line msgSendInvocation writes for a struct this size.
    if ((guest_size == 8 || guest_size == 16) && trace_out_ < traceLimit()) {
        float f[4] = {0, 0, 0, 0};
        memcpy(f, guest, guest_size);
        NSLog(@"ios32:    [%s %s] -> {%g %g %g %g}",
              class_getName(object_getClass(receiver)), sel_name, f[0], f[1], f[2],
              f[3]);
    }
    cpu.pc() = cpu.lr() & ~1u;
    result = BridgeResult{};
    result.handled = true;
    return true;
#else
    (void)interpreter; (void)receiver_v; (void)sel_v; (void)method_v; (void)enc; (void)result;
    return false;
#endif
}

// Whether a send is one the libffi path carries whole, and so need not be an
// NSInvocation.
//
// Every send with a float, a double or a struct anywhere in its signature
// went through NSInvocation: a signature parsed from the encoding and an
// invocation made for it, in a pool of their own, for each send. That is
// every piece of UIKit geometry there is and every time interval -- about a
// send in seven while an app starts -- at some three quarters of a
// microsecond more than the libffi path costs. And the libffi path already
// widens a CGFloat, lays a struct argument out in this side's widths and
// narrows a struct or a double on the way back: a super send has always gone
// that way, since NSInvocation cannot make one.
//
// So a send goes there when everything in it is of a kind that path is
// known to carry: objects, classes and selectors, integers of every width,
// floats and doubles, a struct that is nothing but CGFloats (a point, a size,
// a rectangle, edge insets, an affine transform, a CATransform3D) and an
// NSRange. Asked once of a Method and kept with its encoding, its body and
// the selector, so a Method given another body is read again. Everything
// else is left to NSInvocation as it was:
//
//  - a send with no Method behind it, or with an encoding that is not the
//    Method's own: a proxy's, a forwarded one;
//  - a method whose body is a trampoline into the guest;
//  - a pointer, a C string, a block, a union, an array, a bitfield, a long
//    double, a qualifier, and a struct of anything else -- a pointer's out
//    parameter and an opaque token's return are read differently by the two
//    paths in ways nothing has measured;
//  - an init, whose second arrival at a view NSInvocation answers with the
//    frame it was asked for (see ios32AnswerRepeatedInit); a perform; and
//    +[NSThread sleepForTimeInterval:], whose seconds the main context's
//    sleep is handed there and has no way to read here;
//  - a name an arm of msgSendBody past this point tests for, and a variadic
//    one, both asked of the selector's bits by the caller;
//  - any send at all under IOS32_INVWATCH, which is that path's diagnostic,
//    under IOS32_TYPED_FLOAT_SENDS=0, which is how the two are compared, and
//    under IOS32_NOPLAINSTRUCT, which says every struct return is to be an
//    NSInvocation's.
//
// A raise out of such a send comes to hostSendRaised, as NSInvocation's did;
// see where the libffi path reports one.
bool ObjCBridge::sendIsTyped(void* method_v, void* sel_v, const char* enc) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TYPED_FLOAT_SENDS");
        return (v && v[0] == '0') || getenv("IOS32_INVWATCH") != nullptr ||
               getenv("IOS32_NOPLAINSTRUCT") != nullptr;
    }();
    if (off || !method_v || !sel_v || !enc) return false;
    const Method m = (Method)method_v;
    const IMP imp = method_getImplementation(m);
    TypedSend& shape = typed_sends_[(const void*)m];
    if (shape.enc == enc && shape.imp == (const void*)imp && shape.sel == sel_v)
        return shape.typed;
    shape = TypedSend{};
    shape.enc = enc;
    shape.imp = (const void*)imp;
    shape.sel = sel_v;
    if (method_getTypeEncoding(m) != enc) return false;

    for (const char* name : {sel_getName((SEL)sel_v), sel_getName(method_getName(m)),
                             selectorAnAliasStandsFor(sel_getName((SEL)sel_v))}) {
        if (!name) continue;
        if (strncmp(name, "init", 4) == 0 || strncmp(name, "performSelector", 15) == 0 ||
            strcmp(name, "sleepForTimeInterval:") == 0) {
            return false;
        }
    }
    // The return, self, _cmd and each argument, a type at a time. Nothing
    // parseType would have to be asked about is let through: a letter not
    // named here is a no.
    size_t n = 0;
    for (const char* p = enc; *p; ++n) {
        if (n == 1 && *p != '@' && *p != '#') return false;
        if (n == 2 && *p != ':') return false;
        if (*p == kEncStruct) {
            const char* const from = p;
            std::vector<Field> fields;
            if (!flattenStruct(p, fields, false) || fields.empty() || fields.size() > 16)
                return false;
            const size_t len = static_cast<size_t>(p - from);
            static const char kRange[] = "{_NSRange=QQ}";
            const bool range = len == sizeof kRange - 1 && memcmp(from, kRange, len) == 0;
            if (!range) {
                // CGFloats and nothing else: each a double here that the
                // guest holds as a float, and no union or array around them.
                if (memchr(from, '(', len) || memchr(from, '[', len)) return false;
                for (const Field& f : fields) {
                    if (f.kind != 'd' || f.native_size != 8 || f.guest_size != 4) return false;
                }
            }
        } else if (*p == '@') {
            ++p;
            if (*p == '?' || *p == '"') return false;
        } else if (*p == 'v') {
            if (n != 0) return false;
            ++p;
        } else if (strchr("cCsSiIBlLqQfd#:", *p)) {
            ++p;
        } else {
            return false;
        }
        while (*p >= '0' && *p <= '9') ++p;  // frame size and offsets
    }
    if (n < 3) return false;
    // And a body that is a framework's, as msgSendPlainStruct asks.
    if (const ClassRealm* realm = static_cast<const ClassRealm*>(class_realm_)) {
        if (realm->standing((const void*)imp)) return false;
    }
    shape.typed = true;
    return true;
}

// The shape of the send the libffi path is about to make; see SendShape.
//
// A shape is an encoding's, and finding one by its text is a string hashed
// and compared for every send. A send to a framework's method has a Method,
// whose encoding is the same string at the same address every time, so the
// Method is asked first: what it was read from the last time -- the encoding,
// the body, the selector, and the name the guest exchanged the selector with
// if it did -- and the shape that came of it. A Method given another body,
// or exchanged since, is looked up by its text again.
//
// An encoding that is not the Method's own -- a signature the receiver was
// asked for, a method list read out of guest memory -- is a string of this
// send's, at an address the next send may put another at. Those are found by
// text every time.
//
// The width lists are asked only for a name they know, or an exchanged one,
// and only where the shape is not already the Method's: the lookups (four of
// them then; a fifth, the pointers to a real double, since) were a twentieth
// of an ordinary send, for an answer that is the selector's. See
// CachedSel::kNamedWidths.
//
// The table by class is a question of the class as well: one Method may be
// what a CGFloat's class and a double's class both inherit. So a shape a
// Method had is this send's without a question only where the selector is one
// no list or table knows and nothing was exchanged, or where it was found for
// the same class; for another class the table's entry is asked again --
// through guestWidthsFor's memory of each class and selector -- and a shape
// made with another entry is made again. The lookups are made only there.
const void* ObjCBridge::sendShapeFor(void* method_v, void* sel_v, const char* enc,
                                     bool own_encoding, const char* sel_name,
                                     const char* exchanged, bool named_widths,
                                     const void* cls) {
    const bool asks = named_widths || exchanged;
    auto widths = [&](const void* entry) {
        if (!asks) return SendWidths{};
        SendWidths w = sendWidths(sel_name, exchanged);
        w.guest = static_cast<const GuestWidths*>(entry);
        return w;
    };
    if (!method_v || !own_encoding) {
        return sendShape(enc, widths(asks ? guestWidthsFor(cls, sel_v, sel_name, exchanged)
                                          : nullptr));
    }
    const void* const imp = (const void*)method_getImplementation((Method)method_v);
    SentShape& sent = sent_shapes_[method_v];
    const bool same = sent.shape && sent.enc == enc && sent.imp == imp && sent.sel == sel_v &&
                      sent.exchanged == exchanged;
    if (same && (!asks || sent.cls == cls)) return sent.shape;
    const void* const entry = asks ? guestWidthsFor(cls, sel_v, sel_name, exchanged) : nullptr;
    if (same && sent.guest == entry) {
        sent.cls = cls;
        return sent.shape;
    }
    const SendShape* const shape = sendShape(enc, widths(entry));
    sent = SentShape{enc, imp, sel_v, exchanged, shape, entry, cls};
    return shape;
}

// The table by class's entry for a send of `sel` to an object of `cls`, or
// of the name the guest exchanged it with; null where it has neither. A walk
// of the class's chain by name the first time a class is sent a selector --
// with that exchange, or none -- and a lookup after.
const void* ObjCBridge::guestWidthsFor(const void* cls, const void* sel, const char* sel_name,
                                       const char* exchanged) {
    if (widthsBySelector()) return nullptr;
    const ClassAndSelector key{cls, sel, exchanged};
    const auto it = guest_widths_seen_.find(key);
    if (it != guest_widths_seen_.end()) return it->second;
    const char* const real = selectorAnAliasStandsFor(sel_name);
    const GuestWidths* e = guestWidthsOf(cls, real ? real : sel_name);
    if (!e && exchanged) e = guestWidthsOf(cls, exchanged);
    guest_widths_seen_.emplace(key, e);
    return e;
}

// What is said of a struct a send has just written into the guest's buffer,
// whichever way the send was made: msgSendInvocation's struct returns come
// here, and so do the libffi path's now that a send with a point or a
// rectangle in it may go that way. `guest` is the struct in the guest's own
// widths. The registers are still the send's: r0 the buffer, r1 the receiver.
void ObjCBridge::noteStructReturned(Interpreter& interpreter, void* receiver_v, void* sel_v,
                                    const uint8_t* guest, uint32_t guest_size) {
    id receiver = (id)receiver_v;
    SEL sel = (SEL)sel_v;
    CpuState& cpu = interpreter.cpu();
    (void)cpu;
    // Geometry is where a struct return going subtly wrong does the most
    // damage and says the least: a view laid out from a bad CGRect simply
    // ends up the wrong size, with nothing anywhere reporting an error.
    // Touch coordinates get their own small budget, independent of the
    // message trace: by the time a tap happens the trace is long exhausted,
    // and "no line in the log" is not evidence of anything.
    // The budget follows IOS32_TRACE when that is raised. A diagnostic
    // that stops on its own is worse than none: the fortieth report is
    // reached after a handful of taps, and every tap after that logs the
    // same last line, which reads exactly like a coordinate that has
    // stopped updating.
    static uint32_t touch_reports = 0;
    const uint64_t touch_budget = traceLimit() > 3000 ? traceLimit() : 40;
    bool touchy = strcmp(sel_getName(sel), "locationInView:") == 0 ||
                  strcmp(sel_getName(sel), "previousLocationInView:") == 0;
    if (touchy && guest_size == 8 && touch_reports < touch_budget) {
        ++touch_reports;
        float f[2];
        memcpy(f, guest, 8);
        // ...and the view it was asked about, which is the half that
        // decides the answer. The window and the view under the finger can
        // agree on their shape and their transform and the guest still be
        // handed a point from somewhere else, because the guest names its
        // own view here and that one may be turned when neither of the
        // others is. A pause button in a corner can be the case: a tap read
        // {382.7, 273.4} on a phone with the window and the hit view both
        // {480, 320} and the conversion between them identity.
        NSString* asked = @"";
#if TARGET_OS_IPHONE
        // r3, not r2: this is the struct-return path, where r0 carries
        // the buffer the result goes in and everything else has moved up
        // one. Both are tried, because a diagnostic that names the wrong
        // register says nothing at all and looks like a view that is not
        // a view. Whether it is one is decided by walking its class, without
        // asking the object its kind: it is the guest's, and a guest's proxy
        // would answer -isKindOfClass: with its own code. Its bounds and
        // transform are then UIKit's state, which UIKit asks of every view.
        // See framework_object.h.
        for (uint32_t reg : {3u, 2u}) {
            id target = (id)objectFor(cpu.r[reg]);
            if (target && messageable(target) &&
                classDescendsFrom(object_getClass(target), [UIView class])) {
                UIView* v = (UIView*)target;
                asked = [NSString stringWithFormat:@" of %s %@%s",
                         object_getClassName(v),
                         NSStringFromCGSize(v.bounds.size),
                         CGAffineTransformIsIdentity(v.transform)
                             ? "" : " turned"];
                break;
            }
        }
#endif
        NSLog(@"ios32: TOUCH %s -> {%g %g}%@", sel_getName(sel), f[0], f[1],
              asked);
#if TARGET_OS_IPHONE
        // Once, with the first touch: the geometry every later touch will
        // be judged against. UIKit does not clip drawing to a view's
        // bounds but it does clip hit-testing to them, so a view that is
        // shorter than the window is invisible in every screenshot and
        // decides which half of the interface can be pressed.
        static bool dumped = false;
        if (!dumped) {
            dumped = true;
            // From the window, not the receiver: locationInView: is sent
            // to a UITouch, and the view is the argument.
            UIView* top = nil;
            for (UIWindow* w in [UIApplication sharedApplication].windows) {
                if (!top || w.isKeyWindow) top = w;
            }
            if (top) {
                __block void (^walk)(UIView*, int) = ^(UIView* v, int d) {
                    // Disabled with the rest. A disabled control is drawn
                    // and takes nothing, which is the exact shape of "the
                    // button does not respond" -- and it is not one of the
                    // three flags every view has, so it has to be asked of
                    // the control itself. The other walk already says this;
                    // this one is the walk a device log actually carries,
                    // and it did not.
                    const bool off = [v isKindOfClass:[UIControl class]] &&
                                     !((UIControl*)v).isEnabled;
                    NSLog(@"ios32: view%*s %s frame %g,%g %gx%g "
                          @"bounds %gx%g%s%s%s",
                          d * 2, "", object_getClassName(v),
                          v.frame.origin.x, v.frame.origin.y,
                          v.frame.size.width, v.frame.size.height,
                          v.bounds.size.width, v.bounds.size.height,
                          v.userInteractionEnabled ? "" : " (no touch)",
                          off ? " (disabled)" : "",
                          v.clipsToBounds ? " (clips)" : "");
                    for (UIView* c in v.subviews) walk(c, d + 1);
                };
                walk(top, 0);
            }
        }
#endif
    }
    if ((guest_size == 8 || guest_size == 16) && trace_out_ < traceLimit()) {
        float f[4] = {0, 0, 0, 0};
        memcpy(f, guest, guest_size);
        NSLog(@"ios32:    [%s %s] -> {%g %g %g %g}",
              class_getName(object_getClass(receiver)), sel_getName(sel), f[0],
              f[1], f[2], f[3]);
    }
}

// Sends a message through NSInvocation rather than libffi.
//
// NSInvocation already knows every calling convention the runtime supports --
// struct returns, floats in their own register bank, the arm64 indirect result
// register -- so it is the right tool for exactly the signatures the hand-built
// ffi path cannot describe. It is slower, which is why it is the fallback.
BridgeResult ObjCBridge::msgSendInvocation(Interpreter& interpreter, void* receiver_v,
                                           void* sel_v, void* method_v, bool stret,
                                           bool named_widths) {
    id receiver = (id)receiver_v;
    SEL sel = (SEL)sel_v;
    Method m = (Method)method_v;
    BridgeResult result;
    CpuState& cpu = interpreter.cpu();
    ++invocation_sends_;
    const char* enc = m ? method_getTypeEncoding(m) : nullptr;
    const std::string plain = encodingWithoutBitfields(enc);
    // The class the method is looked up in decides the table by class's
    // entry, as on the libffi path: a metaclass for a class's method.
    // Asked only of a selector the lists or the table may know, or one the
    // guest exchanged, as the libffi path asks.
    const char* const exchanged = exchangedName(sel);
    SendWidths widths = sendWidths(sel_getName(sel), exchanged);
    if (named_widths || exchanged) {
        widths.guest = static_cast<const GuestWidths*>(
            guestWidthsFor((const void*)object_getClass(receiver), (const void*)sel,
                           sel_getName(sel), exchanged));
    }
    // ...and the guest's types, position by position, where that entry pairs
    // with the signature this send is made by; see takeGuestWidth.
    const std::vector<std::string> guest_types =
        pairedGuestTypes(m ? method_getTypeEncoding(m) : nullptr, widths.guest);

    // Except a signature with a union in it, which NSInvocation does not take:
    // +signatureWithObjCTypes: raises for a union by value, and for one inside
    // a struct the signature is made and -setArgument:atIndex: traps -- the
    // launcher's end, not the guest's, and nothing a @catch sees. Refused, by
    // name, instead.
    if (encodingHasUnion(plain.c_str())) {
        result.error = std::string("NSInvocation cannot take the union in -") +
                       sel_getName(sel) + " " + plain;
        return result;
    }

    // The signature and the invocation are this side's, made in a pool of
    // their own and released on the way out, rather than autoreleased into
    // whatever pool the guest has open. A guest pool is not always drained:
    // a logic thread may open one when it starts and never again, then send
    // +[NSThread sleepForTimeInterval:0] some three hundred thousand times a
    // second while it waits for a frame -- a double, so this path -- and the
    // two objects each send left behind were 15 GB of the host's heap in
    // seventy seconds. On a device that send autoreleases nothing.
    NSMethodSignature* sig = nil;
    NSInvocation* inv = nil;
    struct Owned {
        NSMethodSignature*& sig;
        NSInvocation*& inv;
        ~Owned() {
            [inv release];
            [sig release];
        }
    } owned{sig, inv};
    @autoreleasepool {
        sig = enc ? [[NSMethodSignature signatureWithObjCTypes:plain.c_str()] retain] : nil;
        if (!sig) {
            // A method with no encoding is not hypothetical: an appearance proxy's
            // methods are stubs the runtime makes on demand, and what it makes
            // carries none. The proxy still answers for itself -- its forwarding
            // machinery is the whole point of it -- so the signature is asked of
            // the receiver. A guest that sets -[UITabBarItem.appearance
            // setTitlePositionAdjustment:] comes this way, and the null
            // encoding was a strlen of address zero while the error message was
            // being composed.
            @try {
                sig = [[receiver methodSignatureForSelector:sel] retain];
            } @catch (NSException*) {
                sig = nil;
            }
        }
        if (sig) inv = [[NSInvocation invocationWithMethodSignature:sig] retain];
    }
    if (!sig) {
        result.error = std::string("no method signature for ") +
                       (enc ? enc : sel_getName(sel));
        return result;
    }
    [inv setTarget:receiver];
    [inv setSelector:sel];

    // Guest arguments start after self and _cmd. With _stret, r0 held the
    // return buffer, so everything shifts along by one register.
    uint32_t next_core = stret ? 3 : 2;
    uint32_t stack_off = 0;
    auto nextWord = [&]() -> uint32_t {
        if (next_core < 4) return cpu.r[next_core++];
        uint32_t v = memory_.read<uint32_t>(cpu.sp() + stack_off);
        stack_off += 4;
        return v;
    };

    // IOS32_INVWATCH=<substring>. Every argument of a send that goes this way,
    // by the encoding the *signature* gives and the word the guest supplied.
    //
    // Written because reasoning about this path from a crash report does not
    // work: what reaches a framework here is decided by getArgumentTypeAtIndex,
    // and a stack that ends in objc_retain says only that something was
    // retained. A guest heap address used as a host one reached +[NSTimer
    // scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:] and
    // none of the "not an object" lines below fired, which means the value did
    // not take the arm they guard.
    static const char* const inv_watch = getenv("IOS32_INVWATCH");
    const bool watch =
        inv_watch && (!*inv_watch || strstr(sel_getName(sel), inv_watch));
    if (watch) {
        NSLog(@"ios32: invocation [%s %s] sig %s, %lu arguments",
              object_getClassName(receiver), sel_getName(sel),
              enc ? enc : "(from the receiver)",
              (unsigned long)sig.numberOfArguments);
    }

    // Each '^' argument carried through a cell, and its type. See the '^'
    // argument below.
    struct WideOut { OutCell out; ArgType type; };
    // A struct read and written through a pointer, widened into a buffer of
    // this side's; see the same case in the ffi path.
    struct StructOut { uint32_t slot; std::vector<Field> fields; std::vector<uint8_t> wide; };
    std::vector<StructOut> struct_out;
    struct_out.reserve(8);
    std::vector<WideOut> wide_out;
    for (NSUInteger i = 2; i < sig.numberOfArguments; ++i) {
        const char* at = [sig getArgumentTypeAtIndex:i];
        if (watch) {
            // The word without consuming it: the reader is a closure over two
            // counters, so this reads where it is about to read from.
            const uint32_t peek = next_core < 4
                                      ? cpu.r[next_core]
                                      : memory_.read<uint32_t>(cpu.sp() + stack_off);
            NSLog(@"ios32:   arg%lu type %s next word %#x",
                  (unsigned long)i, at, peek);
        }

        if (*at == '{') {
            // Structs are passed by value in consecutive core registers, then
            // on the stack, using the guest's narrower layout.
            std::vector<Field> fields;
            const char* sp = at;
            if (!flattenStruct(sp, fields, false)) {
                result.error = std::string("cannot lay out struct argument ") + at;
                return result;
            }
            // In the guest's layout where the table by class has the send.
            if (i + 1 < guest_types.size()) takeGuestLayout(fields, guest_types[i + 1].c_str());
            uint32_t gsize = guestStructSize(fields);
            std::vector<uint8_t> gbuf(gsize + 4, 0);
            for (uint32_t off = 0; off < gsize; off += 4) {
                uint32_t w = nextWord();
                memcpy(gbuf.data() + off, &w, 4);
            }
            std::vector<uint8_t> nbuf(nativeStructSize(fields) + 8, 0);
            guestStructToNative(fields, gbuf.data(), nbuf.data());
            [inv setArgument:nbuf.data() atIndex:i];
            continue;
        }

        const char* p = at;
        ArgType t = parseType(p);
        if (i + 1 < guest_types.size()) {
            // The guest's own type at this position, from the table by
            // class: see takeGuestWidth.
            takeGuestWidth(t, guest_types[i + 1]);
        } else {
            if (t.native == &ffi_type_double && widths.double_args) {
                t.guest_size = 8;
            }
            if ((t.native == &ffi_type_sint64 || t.native == &ffi_type_uint64) &&
                widths.ll_args) {
                t.guest_size = 8;
            }
            // And a pointer to a real double is the guest's eight bytes, which
            // the cell below would have narrowed to a float's four. See
            // keepRealDoublePointee.
            keepRealDoublePointee(t, widths, i);
        }
        if (!t.ok) {
            result.error = std::string("unsupported argument type ") + at;
            return result;
        }
        if (t.is_float) {
            // The guest passes floats in core registers; a double takes two
            // of them, starting wherever the last argument left off.
            if (t.guest_size == 8) {
                uint64_t bits = nextWord();
                bits |= static_cast<uint64_t>(nextWord()) << 32;
                double v;
                memcpy(&v, &bits, 8);
                [inv setArgument:&v atIndex:i];
            } else {
                uint32_t bits = nextWord();
                float f;
                memcpy(&f, &bits, 4);
                // A native `d` parameter takes the guest's float widened.
                if (*at == 'd') {
                    double v = f;
                    [inv setArgument:&v atIndex:i];
                } else {
                    [inv setArgument:&f atIndex:i];
                }
            }
            continue;
        }
        if (t.is_block) {
            void* blk = scopedBlockFor(nextWord(), sel_getName(sel));
            [inv setArgument:&blk atIndex:i];
            continue;
        }
        if (t.is_object || t.is_opaque) {
            uint32_t obj_raw = nextWord();
            void* obj = objectFor(obj_raw);
            // A guest block where an object goes is its native wrapper, as on
            // the ffi path. A guest may hand NSTimer a copied block as the
            // userInfo, and the timer retains it: the raw block took the
            // launcher down in objc_retain once objectFor stopped answering
            // block literals with the opaque stand-in.
            if (t.is_object && obj_raw && isGuestBlockLiteral(obj_raw)) {
                if (void* w = blockFor(obj_raw, sel_getName(sel), /*hold=*/true)) obj = w;
            }
            // And a dispatch queue is the real queue behind the token, as on
            // the ffi path (see hostQueueFor). A send to an observed object
            // comes this way: a guest that observes its AVPlayer gave
            // -addPeriodicTimeObserverForInterval: queue:usingBlock: a
            // main-queue token, and it went over as base + address, which
            // AVFoundation retained.
            if (t.is_object && obj && !messageable(obj)) {
                if (void* q = hostQueueFor(obj_raw)) obj = q;
            }
            // The same hand-off the ffi path makes, and the same hole: see the
            // note there. Both are instrumented because a run that says
            // nothing has to mean the argument was sound, not that it went the
            // other way -- this path takes the struct returns and some of the
            // floating-point signatures, and it is already the one
            // noteRegistration never sees.
            if (t.is_object && obj && !messageable(obj)) {
                static uint64_t not_objects = 0;
                if (++not_objects <= 20) {
                    NSLog(@"ios32: [%s %s] arg%zu %#x -> %p is not an object, "
                          @"handed over anyway (invocation path)",
                          object_getClassName(receiver), sel_getName(sel), i,
                          obj_raw, obj);
                }
                // But not the pointer behind an opaque token, as on the ffi
                // path: see opaqueThatIsNoObject.
                if (opaqueThatIsNoObject(obj) && !holdsPlainPointers(receiver)) {
                    obj = nullptr;
                }
            }
            [inv setArgument:&obj atIndex:i];
            continue;
        }
        if (t.is_selector) {
            std::string name = guestString(nextWord());
            SEL s = name.empty() ? nullptr : sel_registerName(name.c_str());
            [inv setArgument:&s atIndex:i];
            continue;
        }
        if (t.is_pointer) {
            uint32_t g = nextWord();
            // See the C string argument on the ffi path.
            if (t.is_cstring && g && !isHandle(g) && !image_objects_.count(g) &&
                !guestCStringIsWhole(g)) {
                char why[96];
                snprintf(why, sizeof why, ": the C string argument %u at %#x is not in mapped memory",
                         static_cast<unsigned>(i), g);
                result.error = std::string(sel_getName(sel)) + why;
                return result;
            }
            void* p = g ? (void*)memory_.host(g) : nullptr;
            // A token is its object here as on the ffi path, and so is a
            // constant string of the image's; see the '^' argument in msgSend.
            std::vector<Field> sfields;
            if (isHandle(g) || image_objects_.count(g)) {
                if (void* o = objectFor(g)) p = o;
            } else if (outSlotUnusable(memory_, t, g) || realDoublePointeeUnmapped(memory_, t, g)) {
                // An out parameter the guest cannot itself write, and a
                // pointer to a real double with fewer than its eight bytes
                // mapped goes over as nil, as it does on the ffi path: the
                // callee would write through it from this side, past the
                // guest's memory. See keepRealDoublePointee.
                p = nullptr;
            } else if (g >= 0x1000 && struct_out.size() < struct_out.capacity() &&
                       pointeeStructFields(t, sfields) &&
                       memory_.regionEnd(g) >= static_cast<uint64_t>(g) + guestStructSize(sfields)) {
                StructOut so{g, sfields, std::vector<uint8_t>(nativeStructSize(sfields) + 8, 0)};
                guestStructToNative(so.fields, memory_.host(g), so.wide.data());
                struct_out.push_back(std::move(so));
                p = struct_out.back().wide.data();
            } else if (uint32_t cell = t.pointee && g ? wideArgSlot(i) : 0) {
                // And an out parameter of a width the guest does not have
                // goes through a cell of the right one, as it does there --
                // a CGFloat * among them, and not a pointer to a real double,
                // which is the guest's address as it is (see above).
                // This path is the one any signature with a `d` in it takes,
                // so `^d` sends every `^@` beside it here: -[NSCalendar
                // rangeOfUnit:startDate:interval:forDate:] wrote its NSDate,
                // a tagged pointer, eight bytes wide into the guest's
                // four-byte local, and the low half went on to
                // components:fromDate:toDate:options: as the date and
                // ended the host in objc_retain.
                wide_out.push_back({lendOutCell(*this, t, g, cell), t});
                p = memory_.host(cell);
            }
            [inv setArgument:&p atIndex:i];
            continue;
        }
        if (t.guest_size == 8) {
            uint64_t v = nextWord();
            v |= static_cast<uint64_t>(nextWord()) << 32;
            [inv setArgument:&v atIndex:i];
            continue;
        }
        // Into a cell that is never narrower than the argument.
        //
        // -[NSInvocation setArgument:atIndex:] copies sizeof(the argument's
        // own type) bytes from the address it is handed, and it is the
        // signature that says how many -- not the caller. A guest word is
        // four, so handing over the address of a four-byte local let every
        // native type wider than that take four bytes of *this frame* along
        // with the value, and whatever was in them arrived as the top half of
        // an argument. That is a stack read past the end of an object and it
        // is wrong whether or not anything has noticed: the cases above are
        // all eight bytes wide already, and this fall-through is the one that
        // was not.
        //
        // Little-endian, so a narrower read of the same cell is unchanged: one,
        // two and four bytes come out of the low end exactly as they did.
        // Signed and unsigned are kept apart because the filling differs -- an
        // NSInteger the guest passed as -1 is 0xffffffffffffffff over here and
        // not 0xffffffff.
        uint32_t raw = nextWord();
        if (t.native == &ffi_type_sint64 || t.native == &ffi_type_sint32 ||
            t.native == &ffi_type_sint16 || t.native == &ffi_type_sint8) {
            int64_t wide = static_cast<int32_t>(raw);
            [inv setArgument:&wide atIndex:i];
        } else {
            uint64_t cell = raw;
            [inv setArgument:&cell atIndex:i];
        }
    }

    // The same turn-lending the ffi path does, because a send that blocks
    // blocks whichever of the two carried it.
    //
    // This was only on the other one, and a game loop can come through here: an
    // NSInvocation is built for -[NSThread sleepForTimeInterval:] and the
    // thread sits inside Foundation's sleep with the guest turn held. Every
    // -layoutSubviews UIKit sends the guest's EAGLView is declined against it,
    // and the framebuffer that layout would have built is never built, so
    // nothing the guest draws reaches the screen. Which path a send takes is
    // decided by its signature and says nothing about whether it blocks.
    //
    // Answered without the argument words, which this path reads as it goes
    // and does not keep: they matter only to the perform-on-another-thread
    // family, and that reads as "does not block" without them -- exactly what
    // this path assumed for every send until now.
    const std::vector<uint64_t> no_words;
    const bool blocks = sendBlocksOutsideTheGuest(receiver, sel_getName(sel), no_words);
    // And what it uses kept through a stop, as there; see SendOutside.
    SendOutside outside;
    if (blocks || !pthread_main_np()) {
        const void* used[8] = {(const void*)receiver};
        size_t count = 1;
        for (NSUInteger i = 2; i < sig.numberOfArguments && count < std::size(used); ++i) {
            if ([sig getArgumentTypeAtIndex:i][0] != '@') continue;
            [inv getArgument:&used[count] atIndex:static_cast<NSInteger>(i)];
            if (used[count]) ++count;
        }
        outside.uses(used, count);
    }
    const LentTurn lent = blocks ? lendGuestTurn() : LentTurn{};
    NSException* raised = nil;
#if TARGET_OS_IPHONE
    // The same pre-emptive hop the ffi path makes -- and this is the path that
    // needed it.
    //
    // Which of the two paths a send takes is decided by its signature: a
    // struct return or a float anywhere goes through NSInvocation. That is
    // every piece of UIKit geometry there is. -setFrame:, -setBounds:,
    // -setCenter:, -setAlpha:, -[NSLayoutConstraint setConstant:] -- the exact
    // sends that change the layout engine -- came down here, where the hop was
    // not, while -setText: and -addSubview: went through libffi, where it was.
    // So the rule covered the half of UIKit that raises and missed the half
    // that quietly succeeds and blows up in CoreAnimation's commit later, and
    // takes the launcher with it.
    //
    // Not from inside a draw callback this thread is running itself, as on
    // the ffi path; see t_own_draw_callback.
    if (![NSThread isMainThread] && !insideOwnDrawCallback() && !aRunLoopIsToTakeIt(sel_getName(sel)) &&
        (mainThreadOnlyReceiver(receiver) ||
         mainThreadOnlyApplicationSend(receiver, sel_getName(sel)) ||
         mainThreadOnlyNibSend(receiver, sel_getName(sel)) ||
         mainThreadOnlyStandInSend(receiver, sel_getName(sel)))) {
        __block NSException* from_main = nil;
        // Retained across the hop by the block copy, which is what makes the
        // give-up arm safe: an invocation that is only autoreleased would be
        // gone by the time a block that lost the race finally ran.
        NSInvocation* the_inv = inv;
        // As on the ffi path: an object answered on the main queue is kept
        // past that queue's pool and given to this thread's.
        const bool answers_object = inv.methodSignature.methodReturnType[0] == '@';
        noteMainThreadHop(receiver, sel_getName(sel));
        runOnMainThread(^{
            @try {
                [the_inv invoke];
                if (answers_object) {
                    id made = nil;
                    [the_inv getReturnValue:&made];
                    [made retain];
                }
            } @catch (NSException* e) {
                from_main = [e retain];
            }
        });
        if (answers_object && !from_main) {
            id made = nil;
            [inv getReturnValue:&made];
            [made autorelease];
        }
        raised = from_main;
    } else
#endif
    // The same section boundary the ffi path draws, because which path a send
    // takes is decided by its signature and says nothing about what the
    // framework does with it. See HostCall.
    {
        const HostCall out(*this);
        void* put_in = nullptr;
        if (sig.numberOfArguments > 2 && [sig getArgumentTypeAtIndex:2][0] == '@')
            [inv getArgument:&put_in atIndex:2];
        const GuestAddsViews adding((void*)receiver, sel_getName(sel), put_in);
        const GuestAsksKVC asking(sel_getName(sel));
        const GuestAsksContainer asking_container((void*)receiver, sel);
#if TARGET_OS_IPHONE
        GuestSetsALabel labelling(receiver, sel_getName(sel));
#endif
        @try {
            // The main context's own sleep is slept by the bridge, which
            // goes on running the UI sends guest threads hand the main
            // thread; see sleepOnMainServingHops. An interval is a double,
            // so this is the path that one takes.
            double nap = 0.0;
            const bool naps = receiver == (id)[NSThread class] &&
                              strcmp(sel_getName(sel), "sleepForTimeInterval:") == 0 &&
                              sig.numberOfArguments == 3 &&
                              [sig getArgumentTypeAtIndex:2][0] == 'd';
            if (naps) [inv getArgument:&nap atIndex:2];
            if (!naps || !sleepOnMainServingHops((__bridge void*)receiver, sel_getName(sel),
                                                 &nap, nullptr)) {
                [inv invoke];
            }
#if TARGET_OS_IPHONE
            labelling.set();
#endif
        } @catch (NSException* e) {
            raised = [e retain];
        }
    }
    regainGuestTurn(lent);
    // See the ffi path: a session that ended while this waited outside the
    // guest has no memory left to answer into.
    if (lent.any() && shut_down_) {
        if (raised) [raised release];
        result.error = "the session ended while this send waited outside the guest";
        return result;
    }
    // The same retry the ffi path makes, and for the same reason: UIKit will
    // only take a UI change on the main thread, and an app of this age sends
    // them from wherever it happens to be. See the note there. Still reached
    // for a receiver the hop above does not name -- the list is families UIKit
    // documents, not everything that might refuse.
    if (raised && ![NSThread isMainThread] && ios32MainThreadRefusal(raised)) {
        __block NSException* again = nil;
        NSInvocation* the_inv = inv;
        runOnMainThread(^{
            @try {
                [the_inv invoke];
            } @catch (NSException* e2) {
                again = [e2 retain];
            }
        });
        [raised release];
        raised = again;
    }
    if (raised && ios32LetsAThreadRunOn(receiver, sel, raised)) {
        [raised autorelease];
        raised = nil;
    }
    if (raised && ios32TakesItsMaskIn(receiver, sel, raised, [&](size_t i, void* into) {
            [inv getArgument:into atIndex:static_cast<NSInteger>(i)];
        })) {
        [raised autorelease];
        raised = nil;
    }
    if (raised && ios32AnswerRepeatedInit(receiver, sel, raised)) {
        [raised autorelease];
        raised = nil;
#if TARGET_OS_IPHONE
        // The frame the caller asked for, since the init it asked for did not
        // apply it. Only for the selector that carries one.
        if (strcmp(sel_getName(sel), "initWithFrame:") == 0 &&
            [receiver isKindOfClass:UIView.class] && sig.numberOfArguments > 2) {
            CGRect frame = CGRectZero;
            [inv getArgument:&frame atIndex:2];
            if (frame.size.width > 0 && frame.size.height > 0)
                [(UIView*)receiver setFrame:frame];
        }
#endif
        // And what the archive says, for a second -initWithCoder:.
        if (sel == @selector(initWithCoder:) && sig.numberOfArguments > 2 &&
            *[sig getArgumentTypeAtIndex:2] == '@') {
            id coder = nil;
            [inv getArgument:&coder atIndex:2];
            ios32ApplyRepeatedCoderInit(receiver, sel, coder);
        }
        id self_again = receiver;
        [inv setReturnValue:&self_again];
    }
    uint64_t before_the_first = 0;
    if (raised && answeredBeforeTheFirst((void*)receiver, (void*)sel,
                                         [&](size_t i, void* into) {
                                             [inv getArgument:into atIndex:static_cast<NSInteger>(i)];
                                         },
                                         &before_the_first)) {
        [raised autorelease];
        raised = nil;
        if (sig.methodReturnLength) [inv setReturnValue:&before_the_first];
    }
    if (raised) {
        return hostSendRaised(interpreter, (void*)receiver, (void*)sel,
                              (void*)[raised autorelease]);
    }
    ++messages_;
    for (const WideOut& w : wide_out) takeOutCellBack(*this, w.type, w.out);
    for (const StructOut& so : struct_out) {
        if (memory_.isWritable(so.slot)) nativeStructToGuest(memory_, so.fields, so.wide.data(), memory_.host(so.slot));
    }

    const char* ret_enc = sig.methodReturnType;
    // Marked in a signature the guest's own receiver answered with, a double
    // or a long long is one in the guest too; see kWholeMark.
    const bool whole = *ret_enc == kWholeMark;
    if (whole) ++ret_enc;
    NSUInteger ret_size = sig.methodReturnLength;
    if (ret_size == 0 || *ret_enc == 'v') {
        cpu.pc() = cpu.lr() & ~1u;
        result.handled = true;
        return result;
    }

    std::vector<uint8_t> buf(ret_size + 16, 0);
    [inv getReturnValue:buf.data()];

    if (*ret_enc == '{') {
        // The guest passed the address of its own return buffer in r0.
        std::vector<Field> fields;
        const char* p = ret_enc;
        if (!flattenStruct(p, fields, false)) {
            result.error = std::string("cannot lay out struct return ") + ret_enc;
            return result;
        }
        if (!guest_types.empty()) takeGuestLayout(fields, guest_types[0].c_str());
        if (!stret) {
            result.error = "struct return arrived without objc_msgSend_stret";
            return result;
        }
        uint32_t dst = cpu.r[0];
        uint32_t guest_size = 0;
        for (const Field& f : fields) {
            guest_size = align_to(guest_size, guestAlign(f)) + f.guest_size;
        }
        std::vector<uint8_t> guest(guest_size, 0);
        nativeStructToGuest(memory_, fields, buf.data(), guest.data());
        // As the libffi path answers one: see frameworkStructAnswer.
        frameworkStructAnswer(cpu, fields, guest.data());
        memory_.writeBytes(dst, guest.data(), guest_size);
        cpu.r[0] = dst;  // stret returns the buffer pointer
        noteStructReturned(interpreter, (void*)receiver, (void*)sel, guest.data(), guest_size);
    } else if (*ret_enc == 'f') {
        // A denormal the zero of its sign under the caller's FZ, as on the
        // libffi path: see frameworkAnswer in fp_mode.h. So the double and
        // the CGFloat below.
        float f;
        memcpy(&f, buf.data(), 4);
        f = frameworkAnswer(cpu, f);
        memcpy(&cpu.r[0], &f, 4);
    } else if (*ret_enc == 'd') {
        double v;
        memcpy(&v, buf.data(), 8);
        // A double where the guest's own encoding has one, or the lists say
        // the selector answers one where the table by class has no entry.
        if (whole || (!guest_types.empty() ? *withoutQualifiers(guest_types[0].c_str()) == 'd'
                                           : widths.double_ret)) {
            v = frameworkAnswer(cpu, v);
            uint64_t bits;
            memcpy(&bits, &v, 8);
            cpu.r[0] = static_cast<uint32_t>(bits);
            cpu.r[1] = static_cast<uint32_t>(bits >> 32);
        } else {
            // A native double coming back to a guest expecting a float,
            // narrowed first: the device's CGFloat was the float.
            float f = frameworkAnswer(cpu, static_cast<float>(v));
            memcpy(&cpu.r[0], &f, 4);
        }
    } else if (ret_enc[0] == '@' && ret_enc[1] == '?') {
        // A block handed back to the guest. Only one this side made for it is
        // representable there at all; anything else is a host function with no
        // guest address, and null says so.
        void* blk;
        memcpy(&blk, buf.data(), sizeof blk);
        cpu.r[0] = guestBlockAddress(blk);
    } else if (*ret_enc == '@' || *ret_enc == '#') {
        void* obj;
        memcpy(&obj, buf.data(), sizeof obj);
        // Told in the guest's terms -- a listing's order, a bundle's short
        // path, a file URL's string; see the libffi path.
        if (obj && retellsResult(sel_getName(sel)))
            obj = retoldResult(sel_getName(sel), (void*)receiver, obj);
        cpu.r[0] = handleFor(obj);
        // A timer's interval is a double, which is exactly the shape of
        // signature that lands here rather than on the libffi path.
        noteScheduledSource(sel_getName(sel), obj);
        noteNetworkWork(sel_getName(sel), obj);
    } else if (opaqueStructPointer(ret_enc)) {
        // -[UIImage CGImage] and its like. A brace anywhere in the signature
        // routes the send here, and `^{CGImage=}` has two, so this is the
        // branch every CoreFoundation return actually takes. Truncating one to
        // 32 bits is how every image the guest loaded became a 1x1 texture:
        // the width it then asked CoreGraphics for came back zero.
        void* obj;
        memcpy(&obj, buf.data(), sizeof obj);
        cpu.r[0] = handleFor(obj);
    } else if (*ret_enc == '*') {
        // The whole string, in the units of its encoding; see the libffi path.
        const char* p;
        memcpy(&p, buf.data(), sizeof p);
        size_t unit = 1;
        if (sig.numberOfArguments == 3 && *[sig getArgumentTypeAtIndex:2] == 'Q') {
            uint64_t encoding = 0;
            [inv getArgument:&encoding atIndex:2];
            unit = returnedCStringUnit(sel_getName(sel), encoding);
        }
        cpu.r[0] = !p ? 0
                   : unit > 1 ? guestWideCString(p, unit, kLongestReturnedCString)
                              : guestCString(p, kLongestReturnedCString);
    } else if (strchr("rnNoORV^", *ret_enc) && ret_size == sizeof(void*) &&
               existingHandleFor(*reinterpret_cast<void**>(buf.data()))) {
        // A token coming back, as on the libffi path.
        cpu.r[0] = existingHandleFor(*reinterpret_cast<void**>(buf.data()));
    } else if (*withoutQualifiers(ret_enc) == '^' && ret_size == sizeof(void*) &&
               memory_.holds(*reinterpret_cast<void**>(buf.data()))) {
        // And a word of the guest's, base + word on the way out, as the
        // word: as on the libffi path, where the reason is.
        cpu.r[0] = memory_.guestAddressOf(*reinterpret_cast<void**>(buf.data()));
    } else if (ret_size >= 8 && (*ret_enc == 'q' || *ret_enc == 'Q')) {
        // NSInteger/NSUInteger narrow to one guest word; only a selector known
        // to return a real 64-bit value uses the register pair. Asked of the
        // returning list rather than the taking one: the two are different
        // questions, and a selector can be on either without being on both.
        uint64_t v;
        memcpy(&v, buf.data(), 8);
        cpu.r[0] = static_cast<uint32_t>(v);
        const char ret_guest = guest_types.empty() ? 0 : *withoutQualifiers(guest_types[0].c_str());
        if (whole || (guest_types.empty() ? widths.ll_ret : ret_guest == 'q' || ret_guest == 'Q')) {
            cpu.r[1] = static_cast<uint32_t>(v >> 32);
        }
    } else {
        uint64_t v = 0;
        memcpy(&v, buf.data(), std::min<size_t>(ret_size, 8));
        cpu.r[0] = static_cast<uint32_t>(v);
    }

    cpu.pc() = cpu.lr() & ~1u;
    result.handled = true;
    return result;
}

// +[NSException raise:format:], offered to the guest's own @catch.
//
// It is answered by hand, because its format is variadic, and the hand-written
// answer reported the raise as a failed send and stopped there. Every other
// raise out of a framework is offered to the guest first (see the end of
// msgSendInvocation). This one was not, although it is the raise a guest
// writes itself. A guest of this era can look for its picture as a JPEG inside
// @try and ask for the PNG in its @catch; with the raise never reaching the
// @catch, every picture that was a PNG ended the call that drew it.
bool ObjCBridge::raiseGuestNSException(Interpreter& interpreter, const std::string& name,
                                       const std::string& reason, std::string* why) {
    NSException* e =
        [NSException exceptionWithName:@(name.c_str())
                                reason:[NSString stringWithUTF8String:reason.c_str()] ?: @""
                              userInfo:nil];
    if (!libc_.raiseHostObjCException(handleFor((void*)e), interpreter, *this, why)) return false;
    ++messages_;
    if (uint32_t at = libc_.takeResume()) interpreter.cpu().pc() = at;
    return true;
}

// What NSObject's -doesNotRecognizeSelector: raises NSInvalidArgumentException
// with on a device, word for word: "-[X sel]: unrecognized selector sent to
// instance 0x...", and "+[X sel]: ... sent to class 0x..." when the receiver
// is a class. A guest that catches it may log it, compare it or show it.
//
// X is the receiver's class by the name the guest is answered for it --
// NSStringFromClass's and class_getName's, without the prefix this side
// registers a guest's class under. For a stand-in that is the stand-in's own
// name: a UIWebView the guest made is an Ios32WebView, and that is what -class
// and NSStringFromClass already tell the guest it is, so the reason says the
// same rather than a third thing. The address is the guest's word for the
// receiver, which is the one the guest itself would print.
std::string ObjCBridge::unrecognizedSelectorReason(const void* receiver, uint32_t handle,
                                                   const char* sel) const {
    const bool on_class = object_isClass((id)receiver);
    Class named = on_class ? (Class)receiver : object_getClass((id)receiver);
    char addr[16];
    snprintf(addr, sizeof addr, "0x%x", handle);
    return std::string(on_class ? "+[" : "-[") + guestVisibleClassName((void*)named) + " " +
           (sel ? sel : "?") + "]: unrecognized selector sent to " +
           (on_class ? "class " : "instance ") + addr;
}


// ---- variadic format methods --------------------------------------------

// Builds the result of a printf-style format using the guest's own argument
// area. The conversions have to be walked one at a time because each one says
// how many guest words it consumes: a variadic float is promoted to double and
// takes two, everything else takes one.
std::string ObjCBridge::formatFromGuest(const std::string& fmt, Interpreter& interpreter,
                                        uint32_t first_core, void* locale) {
    CpuState& cpu = interpreter.cpu();
    uint32_t core = first_core, stack_off = 0;
    return formatWithWords(fmt, [&]() -> uint32_t {
        if (core < 4) return cpu.r[core++];
        uint32_t v = memory_.read<uint32_t>(cpu.sp() + stack_off);
        stack_off += 4;
        return v;
    }, locale);
}

// A guest va_list is a pointer into the guest's own memory at the next
// argument, and the words behind it are four bytes each and laid out the way
// the guest's compiler laid them out. Reading it here rather than handing the
// pointer on is the whole of the fix: `-[NSPlaceholderString
// initWithFormat:arguments:]` is declared `@32@0:8@16*24`, so the marshaller
// saw a char* and passed the guest address through, and Foundation walked it
// as an arm64 va_list -- taking two guest words for every `%@` and asking
// whatever they spelled out for its description. Realm formats its schema
// errors this way, and a guest that uses it died in objc_opt_respondsToSelector
// on 0x4002de704002de70, which is one guest pointer read twice and is not an
// address anything can be at.
std::string ObjCBridge::formatFromGuestVaList(const std::string& fmt, uint32_t va,
                                              void* locale) {
    uint32_t at = va;
    return formatWithWords(fmt, [&]() -> uint32_t {
        if (!at || !memory_.isMapped(at) ||
            static_cast<uint64_t>(at) + 4 > memory_.regionEnd(at)) {
            return 0;
        }
        uint32_t v = memory_.read<uint32_t>(at);
        at += 4;
        return v;
    }, locale);
}

std::string ObjCBridge::formatWithWords(const std::string& fmt,
                                        const std::function<uint32_t()>& word,
                                        void* locale) {
    // Positional arguments, `%1$@`: the conversions name which argument they
    // take, and may take one twice or in any order. The arguments are still
    // in the list in order, so they are read out of it once -- each as wide
    // as the conversion that names it says it is -- and the format is written
    // again without the positions, over the same values in the order its
    // conversions use them, which every conversion below already handles.
    // A guest can build its layout grammar as a regular expression with `%1$@`
    // in it three times; read as a conversion this did not know, the pattern came
    // out wrong and its parser raised out of the first view it laid out.
    {
        struct Conv { size_t at, end; uint32_t arg; };
        std::vector<Conv> convs;
        std::map<uint32_t, uint32_t> widths;  // argument -> words
        bool positional = false, usable = true;
        for (size_t i = 0; i < fmt.size() && usable; ++i) {
            if (fmt[i] != '%') continue;
            if (i + 1 < fmt.size() && fmt[i + 1] == '%') { ++i; continue; }
            size_t j = i + 1;
            uint32_t n = 0;
            size_t d = j;
            while (d < fmt.size() && isdigit(static_cast<unsigned char>(fmt[d])))
                n = n * 10 + static_cast<uint32_t>(fmt[d++] - '0');
            const bool here = d > j && d < fmt.size() && fmt[d] == '$' && n > 0;
            if (here) { positional = true; j = d + 1; }
            const size_t body = j;
            while (j < fmt.size() && strchr("-+ #0123456789.'", fmt[j])) ++j;
            // A `*` takes an argument of its own, which under positions is
            // spelled `*m$`; an app that mixes them is one this does not
            // second-guess.
            if (j < fmt.size() && fmt[j] == '*') { usable = false; break; }
            int longs = 0;
            while (j < fmt.size() && strchr("hlLqztj", fmt[j])) {
                if (fmt[j] == 'q' || fmt[j] == 'j') longs = 2;
                else if (fmt[j] == 'l') ++longs;
                ++j;
            }
            if (j >= fmt.size()) break;
            const char c = fmt[j];
            const uint32_t w = strchr("fFeEgGaA", c) ? 2
                               : (strchr("diuxXo", c) && longs >= 2) ? 2 : 1;
            if (here) {
                widths[n] = std::max(widths[n], w);
                convs.push_back({i, j + 1, n});
            } else if (positional) {
                usable = false;  // positions and none mixed: undefined in C too
            }
            (void)body;
            i = j;
        }
        if (positional && usable && !widths.empty()) {
            const uint32_t last = widths.rbegin()->first;
            std::vector<std::vector<uint32_t>> args(last + 1);
            for (uint32_t k = 1; k <= last; ++k) {
                const uint32_t w = widths.count(k) ? widths[k] : 1;
                for (uint32_t x = 0; x < w; ++x) args[k].push_back(word());
            }
            std::string plain;
            std::vector<uint32_t> ordered;
            size_t from = 0;
            for (const Conv& cv : convs) {
                plain.append(fmt, from, cv.at - from);
                // The conversion with its `n$` taken out.
                size_t p = cv.at + 1;
                while (p < cv.end && fmt[p] != '$') ++p;
                plain.push_back('%');
                plain.append(fmt, p + 1, cv.end - p - 1);
                for (uint32_t v : args[cv.arg]) ordered.push_back(v);
                from = cv.end;
            }
            plain.append(fmt, from, std::string::npos);
            size_t next = 0;
            return formatWithWords(plain, [&]() -> uint32_t {
                return next < ordered.size() ? ordered[next++] : 0;
            }, locale);
        }
    }
    auto dword = [&]() -> uint64_t {
        uint64_t lo = word();
        return lo | (static_cast<uint64_t>(word()) << 32);
    };

    std::string out;
    // One conversion, written at its full length. A fixed buffer here cut
    // whatever a conversion made at the buffer's last byte and said nothing:
    // a `%s` over a string of some thousands of bytes came back as its first
    // 511, which is still a string. A guest that keeps an encrypted record as
    // text and reads it back through `%s` got a record that no longer
    // decrypted. snprintf says how long the whole would have been, so a
    // conversion longer than the buffer is written again into one that size.
    auto put = [&out](const char* spec, auto value) {
        char buf[512];
        const int n = snprintf(buf, sizeof buf, spec, value);
        if (n < 0) return;
        if (static_cast<size_t>(n) < sizeof buf) {
            out.append(buf, static_cast<size_t>(n));
            return;
        }
        std::string whole(static_cast<size_t>(n) + 1, '\0');
        snprintf(whole.data(), whole.size(), spec, value);
        out.append(whole.data(), static_cast<size_t>(n));
    };
    // A number in the locale -initWithFormat:locale: was given, which is
    // Foundation's to write: grouped, with the locale's decimal mark, the
    // conversion's flags, width and precision as they were. One conversion at
    // a time, through the host's own -initWithFormat:locale: with the value
    // already read at the guest's width; and with today's narrow no-break
    // space, which French and others group with since CLDR 34, put back to
    // the no-break space iOS 9 grouped with (ios32::eraNumberText). Measured
    // on the iPhone 5: "%d %.2f %@" of 1234567, 1.5 and @2.5 is
    // "1<U+00A0>234<U+00A0>567 1,50 2,5" for fr_FR, "1,234,567 1.50 2.5" for
    // ja_JP. Without a locale the conversion is printf's, as it was.
    // Asked of the class, not sent: either argument may be the guest's.
    id const in_locale = ios32::objectOfKind((id)locale, NSLocale.class) ||
                                 ios32::objectOfKind((id)locale, NSDictionary.class)
                             ? (id)locale
                             : nil;
    auto localized = [&](const std::string& spec, auto value) {
        NSString* made = [[NSString alloc] initWithFormat:@(spec.c_str()) locale:in_locale, value];
        NSString* era = ios32::eraNumberText(made);
        out += era.UTF8String ?: "";
        [made release];
    };
    for (size_t i = 0; i < fmt.size(); ++i) {
        if (fmt[i] != '%') {
            out.push_back(fmt[i]);
            continue;
        }
        if (i + 1 < fmt.size() && fmt[i + 1] == '%') {
            out.push_back('%');
            ++i;
            continue;
        }
        // Copy the whole conversion spec, then hand it to snprintf so flags,
        // width and precision behave exactly as the guest expects.
        std::string spec = "%";
        size_t j = i + 1;
        int longs = 0, shorts = 0;
        while (j < fmt.size() && strchr("-+ #0123456789.*'", fmt[j])) {
            // A width or precision written `*` is not in the format string at
            // all -- it is another guest word, sitting in front of the value it
            // describes. Read it here and put it back as a number, which does
            // both halves of the job: the guest's word is consumed, so the
            // value itself comes out of the next slot rather than one along,
            // and the spec snprintf is handed no longer asks for an argument
            // this side was never going to pass it. Left as `*` it read the
            // host's own register file for the width.
            if (fmt[j] == '*') {
                char n[16];
                snprintf(n, sizeof n, "%d", static_cast<int32_t>(word()));
                spec += n;
                ++j;
            } else {
                spec += fmt[j++];
            }
        }
        while (j < fmt.size() && strchr("hlLqztj", fmt[j])) {
            // How wide the guest's word or words are, which for a 32-bit guest
            // is not what the same letters mean here. `l` is one word, because
            // its long is four bytes, and only `ll` is two. `q` is Darwin's own
            // spelling of `ll` and `j` is intmax_t, so both are two on their
            // own -- read as one word each, they left every argument after them
            // short by one, which is a neighbouring value printed with no sign
            // that anything went wrong. `z` and `t` really are one word here:
            // the guest's size_t and ptrdiff_t are four bytes.
            if (fmt[j] == 'q' || fmt[j] == 'j') longs = 2;
            else if (fmt[j] == 'l') ++longs;
            else if (fmt[j] == 'h') ++shorts;
            ++j;
        }
        if (j >= fmt.size()) break;
        char conv = fmt[j];
        i = j;

        switch (conv) {
            case 'd': case 'i': {
                int64_t v = longs >= 2 ? static_cast<int64_t>(dword())
                                       : static_cast<int32_t>(word());
                // A short or a char is promoted to int on its way into the
                // list, so it arrives as a whole word with whatever the guest
                // had in the top half of the register. The conversion is what
                // says how much of it was ever the value.
                if (shorts == 1) v = static_cast<int16_t>(v);
                else if (shorts >= 2) v = static_cast<int8_t>(v);
                spec += "lld";
                if (in_locale) localized(spec, (long long)v);
                else put(spec.c_str(), (long long)v);
                break;
            }
            case 'u': case 'x': case 'X': case 'o': {
                uint64_t v = longs >= 2 ? dword() : word();
                if (shorts == 1) v = static_cast<uint16_t>(v);
                else if (shorts >= 2) v = static_cast<uint8_t>(v);
                spec += "ll";
                spec += conv;
                if (in_locale) localized(spec, (unsigned long long)v);
                else put(spec.c_str(), (unsigned long long)v);
                break;
            }
            // `%a` and `%A` too, a double in hexadecimal: 1.0 is "0x1p+0" on
            // the iPhone 5. Left to the default below it was the letter, and
            // the double's two words were left for the conversions after it.
            case 'f': case 'F': case 'e': case 'E': case 'g': case 'G':
            case 'a': case 'A': {
                // Variadic floats are promoted to double, so two words.
                uint64_t bits = dword();
                double v;
                memcpy(&v, &bits, 8);
                spec += conv;
                if (in_locale) localized(spec, v);
                else put(spec.c_str(), v);
                break;
            }
            case 'c': {
                spec += 'c';
                put(spec.c_str(), static_cast<int>(word()));
                break;
            }
            case 's': {
                std::string g = guestString(word());
                spec += 's';
                put(spec.c_str(), g.c_str());
                break;
            }
            case 'p': {
                put("0x%x", word());
                break;
            }
            // Foundation's own two, which C has no equivalent of and this used
            // to leave standing: `%C` is a unichar and `%S` a run of them.
            // Falling through to the default below copied the spec out
            // verbatim *and left the argument unread*, so every value after it
            // came out of the wrong slot as well.
            //
            // A guest that builds image names this way, one character at a
            // time, asks UIKit for an image whose name still has `%C` in it,
            // gets nil, and draws a row of empty image views.
            case 'C': {
                // Promoted through the varargs to an int, so one guest word.
                const uint32_t u = word() & 0xffff;
                char utf8[5] = {0};
                if (u < 0x80) {
                    utf8[0] = static_cast<char>(u);
                } else if (u < 0x800) {
                    utf8[0] = static_cast<char>(0xc0 | (u >> 6));
                    utf8[1] = static_cast<char>(0x80 | (u & 0x3f));
                } else if (u >= 0xd800 && u <= 0xdfff) {
                    // Half of a surrogate pair, which is not a character on
                    // its own; the replacement says so rather than emitting
                    // bytes no reader can make sense of.
                    memcpy(utf8, "\xef\xbf\xbd", 3);
                } else {
                    utf8[0] = static_cast<char>(0xe0 | (u >> 12));
                    utf8[1] = static_cast<char>(0x80 | ((u >> 6) & 0x3f));
                    utf8[2] = static_cast<char>(0x80 | (u & 0x3f));
                }
                // Through `%s` so that a width or a `-` still means what the
                // guest wrote.
                spec += 's';
                put(spec.c_str(), utf8);
                break;
            }
            case 'S': {
                const uint32_t at = word();
                // To the terminator, as `%s` goes to its own: the region the
                // run starts in is the bound, and the cap only a backstop for
                // the copy. A count of 4096 here cut a longer run short as the
                // fixed buffer cut what was written of it.
                std::vector<unichar> units;
                for (uint32_t k = 0; k < (8u << 20) && at; ++k) {
                    const uint32_t a = at + k * 2;
                    if (!memory_.isMapped(a) ||
                        static_cast<uint64_t>(a) + 2 > memory_.regionEnd(a)) {
                        break;
                    }
                    unichar u = memory_.read<uint16_t>(a);
                    if (!u) break;
                    units.push_back(u);
                }
                NSString* str = [NSString stringWithCharacters:units.data()
                                                        length:units.size()];
                spec += 's';
                put(spec.c_str(), str.UTF8String ?: "");
                break;
            }
            case '@': {
                id obj = (id)objectFor(word());
                // A word that names no object -- guest bytes whose first word
                // is no class -- is written as nil is. Asked whether it was a
                // class, it took the launcher down in class_isMetaClass on
                // whatever its first eight bytes were.
                if (obj && !messageable((const void*)obj)) {
                    if (!format_nonobject_said_) {
                        format_nonobject_said_ = true;
                        NSLog(@"ios32: format %%@ given a word that is no object; written "
                              @"as nil (\"%s\")",
                              fmt.c_str());
                    }
                    obj = nil;
                }
                // A class describes itself by name, and the name it is
                // registered under here is not the one the guest wrote. Fabric
                // says which kit it refused by formatting the class, and named
                // `ios32_Some_Name_app_Answers`.
                if (obj && object_isClass(obj)) {
                    out += guestVisibleClassName((void*)obj);
                } else if (obj && in_locale) {
                    // Foundation's own, which asks -descriptionWithLocale:
                    // of an object that has one: @2.5 is "2,5" in fr_FR.
                    NSString* made = [[NSString alloc] initWithFormat:@"%@" locale:in_locale, obj];
                    NSString* era = ios32::objectOfKind(obj, NSNumber.class)
                                        ? ios32::eraNumberText(made)
                                        : made;
                    era = (NSString*)textWithGuestNames((void*)era, (void*)obj);
                    out += era.UTF8String ?: "(null)";
                    [made release];
                } else {
                    // A description is an NSString by contract and not by
                    // checking, and its UTF-8 can be absent: an object of the
                    // guest's that answers nil, or a string with an unpaired
                    // surrogate. Appending the null that leaves takes the
                    // launcher down in strlen.
                    // A string is its own description, and what it says is its own.
                    NSString* said = obj ? [obj description] : nil;
                    if (said != obj) said = (NSString*)textWithGuestNames((void*)said, (void*)obj);
                    const char* d = said.UTF8String;
                    out += d ? d : "(null)";
                }
                break;
            }
            default:
                // A letter that is no conversion at all, written the way
                // CoreFoundation writes it: the % goes, whatever flags, width
                // and precision came after it stay, then the letter, and no
                // argument is taken. Asked of the Mac's Foundation:
                // @"%@%&%@" over A, B, C is "A&B", @"%@/%Info.plist" over a
                // directory is "<dir>/Info.plist", @"a%5&b" is "a5&b". Nine
                // apps of pass 12 format "%@%&%@" -- a query string glued from
                // a base and its parameters -- and were handed "A%&B".
                //
                // Said once, by name, because a letter this does not know may
                // also be a conversion it should: a real one taken for none
                // leaves every argument after it one along.
                if (formats_unknown_.insert(conv).second) {
                    NSLog(@"ios32: format %%%c is no conversion; written as Foundation "
                          @"writes it, the letter without its %% (\"%s\")",
                          conv, fmt.c_str());
                }
                out.append(spec, 1, std::string::npos);
                out.push_back(conv);
                break;
        }
    }
    return out;
}

// NSPredicate's arguments, boxed one at a time out of the guest's own words.
//
// The parser is not printf's and building a string first would lose what it
// cares about: `%K` names a key path and goes in unquoted, `%@` is a value and
// is quoted, and a number is a number rather than its digits. So each argument
// is boxed as the conversion says and the array form of the method -- the same
// method with the varargs already collected -- does the parsing.
//
// Taking the words from a supplier rather than from the call frame is what
// lets the va_list form share this. The two differ in nothing else: the
// variadic send has its arguments in r3 and then on the guest's stack, and
// `predicateWithFormat:arguments:` has them in guest memory behind a pointer.
void* ObjCBridge::predicateArgumentsWithWords(
    const std::string& fmt, const std::function<uint32_t()>& word) {
    NSMutableArray* args = [NSMutableArray array];
    for (size_t i = 0; i + 1 < fmt.size(); ++i) {
        if (fmt[i] != '%') continue;
        size_t j = i + 1;
        if (fmt[j] == '%') { ++i; continue; }
        while (j < fmt.size() && strchr("-+ #0123456789.", fmt[j])) ++j;
        // How wide the value on the list is. A guest long is four bytes, so
        // only `ll` and `q` take two words; a float has been promoted to
        // double and takes two whatever it was written as.
        int longs = 0;
        while (j < fmt.size() && strchr("lhqzjt", fmt[j])) {
            if (fmt[j] == 'l' || fmt[j] == 'q') ++longs;
            ++j;
        }
        if (j >= fmt.size()) break;
        const char conv = fmt[j];
        id boxed = nil;
        if (conv == '@' || conv == 'K') {
            boxed = (id)objectFor(word());
            if (boxed && !messageable((const void*)boxed)) boxed = nil;
        } else if (conv == 's') {
            uint32_t sp = word();
            if (sp && memory_.isMapped(sp)) {
                uint32_t end = memory_.regionEnd(sp);
                const char* cs2 = reinterpret_cast<const char*>(memory_.host(sp));
                if (end > sp && strnlen(cs2, end - sp) < end - sp) {
                    boxed = [NSString stringWithUTF8String:cs2];
                }
            }
        } else if (strchr("fFeEgGaA", conv)) {
            uint64_t lo = word();
            uint64_t bits = lo | (static_cast<uint64_t>(word()) << 32);
            double d = 0.0;
            memcpy(&d, &bits, sizeof d);
            boxed = @(d);
        } else if (strchr("diouxXc", conv)) {
            const bool sign = conv == 'd' || conv == 'i';
            if (longs >= 2) {
                uint64_t lo = word();
                uint64_t bits = lo | (static_cast<uint64_t>(word()) << 32);
                boxed = sign ? @((long long)bits) : @(bits);
            } else {
                uint32_t v = word();
                boxed = sign ? @((int32_t)v) : @(v);
            }
        } else {
            // A conversion this does not know still consumed a word on the
            // guest's list, and guessing wrong about that puts every argument
            // after it one place out.
            boxed = @(word());
        }
        [args addObject:boxed ?: (id)[NSNull null]];
        i = j;
    }
    return (void*)args;
}

// Two frames of silence, as a WAV file, for the one initialiser AVAudioPlayer
// has lost. See the +new case in msgSend: the guest asks for a player with
// nothing in it, this system will not build one, and this is the smallest
// thing that is a player. Forty-eight bytes: a canonical 44-byte header and
// one 16-bit mono frame either side of it, which decodes to a duration of
// 0.0 -- the same answer an unsourced player gave in 2013.
//
// Held here rather than written to a file because nothing should have to exist
// on disk for a guest to make a sound, and -initWithData:error: is the same
// designated initialiser -initWithContentsOfURL:error: is.
static NSData* silentAudioAsset() {
    static NSData* asset = [] {
        static const uint8_t wav[] = {
            'R', 'I', 'F', 'F', 0x28, 0x00, 0x00, 0x00, 'W', 'A', 'V', 'E',
            // fmt: 16 bytes, PCM (1), one channel, 44100 Hz,
            // 88200 bytes a second, 2 bytes a frame, 16 bits a sample.
            'f', 'm', 't', ' ', 0x10, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00,
            0x44, 0xac, 0x00, 0x00, 0x88, 0x58, 0x01, 0x00, 0x02, 0x00, 0x10, 0x00,
            'd', 'a', 't', 'a', 0x04, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        };
        return [[NSData alloc] initWithBytesNoCopy:(void*)wav
                                            length:sizeof wav
                                      freeWhenDone:NO];
    }();
    return asset;
}

// A send, and then what its selector's name says the guest now holds.
//
// The ledger has to hear about every reference the guest takes -- see
// guestTookReference -- and the commonest way a guest takes one is not a
// retain at all: it is +alloc, -copy and +new, whose answers are the caller's
// by convention, and -init, which hands its receiver's reference on to its
// answer. Told here rather than at each of the body's returns, because the
// body has dozens. Its special cases answer for themselves: each hands back
// what the real method would, owned or not, and this is what holds them to it.
//
// Only a send that came straight back. One that went into a guest method has
// pc at that method rather than at the caller's return address, and what it
// answers is the guest's own code answering; one that raised is somewhere else
// again.
BridgeResult ObjCBridge::msgSend(Interpreter& interpreter, bool super, bool stret,
                                 bool super2) {
    CpuState& cpu = interpreter.cpu();
    // Looked up once, here, and handed to the body, which used to look it up
    // itself: this is the path every send takes.
    const CachedSel& cs = cachedSelector(cpu.r[stret ? 2 : 1]);
    uint32_t receiver = cpu.r[stret ? 1 : 0];
    if (super) {
        receiver = receiver && memory_.isMapped(receiver) &&
                           memory_.regionEnd(receiver) >= static_cast<uint64_t>(receiver) + 4
                       ? memory_.read<uint32_t>(receiver)
                       : 0;
    }
    if (__builtin_expect(classes_initialising_.load(std::memory_order_relaxed) != 0, 0) &&
        receiver && waitsForClassInitialiser(interpreter, receiver)) {
        BridgeResult again;
        again.handled = true;
        return again;
    }
    const uint32_t back = cpu.lr() & ~1u;
    uint32_t& handle_made = t_handle_made;
    handle_made = 0;
    // The references taken for the blocks this send hands a framework, given
    // back as it ends, whichever way it ends: the literal's own, which a
    // framework that keeps the block has copied by then. See scopedBlockFor.
    WrapperScope wrappers(*this);
    BridgeResult r;
    // A raise out of anything the body does by hand rather than through the
    // marshalled call -- a special case building a collection, a stand-in
    // asking the framework something -- which the call's own @catch never
    // sees. It used to leave the bridge altogether, through the interpreter
    // and every native frame above it, and end at the uncaught-exception
    // handler: an array literal with a nil in it took the
    // launcher down where on a phone it would have taken the app. Offered to
    // the guest's @catch the way the marshalled path offers it, and otherwise
    // a failed send, which ends the guest and not the process.
    @try {
        r = msgSendBody(interpreter, super, stret, super2, cs);
    } @catch (NSException* e) {
        std::string why;
        if (libc_.raiseHostObjCException(handleFor((void*)e), interpreter, *this, &why)) {
            if (uint32_t at = libc_.takeResume()) cpu.pc() = at;
            r = BridgeResult{};
            r.handled = true;
            return r;
        }
        // The reason only through the rule: what was caught may be the
        // guest's own exception class. See framework_object.h.
        r = BridgeResult{};
        r.error = std::string("exception from ") + (cs.name ? cs.name : "?") + ": " +
                  ios32::exceptionForTheLogUTF8(e);
        return r;
    }
    // The guest's own method, or an answer that made the guest no object: what the
    // guest freed before the send is still the next to be handed out.
    if (r.handled && (cpu.pc() != back || !(handle_made || (cs.flags & CachedSel::kOwnsResult))))
        interpreter.freedJustNow().recall();
    if (stret || !r.handled || cpu.pc() != back) return r;
    if (!(cs.flags & (CachedSel::kOwnsResult | CachedSel::kInitFamily))) {
        // An object the guest has for the first time, and has only been shown.
        if (__builtin_expect(handle_made && handle_made == cpu.r[0], 0)) noteShownResult(cpu.r[0]);
        return r;
    }
    if (!super && (cs.flags & CachedSel::kAllocCall)) noteFreshController(cpu.r[0]);
    // A guest's -initWithNibName:bundle: can be `bx lr`: the host's -init sends
    // it there and nothing reaches UIKit's own, and its first -view raises
    // "missing its initial trait collection".
    if (cs.flags & CachedSel::kInitFamily) remarkIfStillRaw(cpu.r[0]);
    noteOwnedResult(receiver, cpu.r[0], (cs.flags & CachedSel::kInitFamily) != 0);
    return r;
}

// The options a seed store from an old Core Data is opened with.
//
// An app of this era ships a store its own Core Data wrote -- framework
// version 248 to 251 -- and today's Core Data hashes the same model
// differently, so the open fails with NSPersistentStoreIncompatibleVersionHash
// Error and the app, which never saw it fail, aborts. Where the store holds
// every entity the model has, only the hashes drifted, and the comparison is
// switched off with NSIgnorePersistentStoreVersioningOption, the option made
// for exactly this.
//
// Where the model has entities the store lacks, the app meant the store to be
// migrated, and switching the comparison off also switched the migration off:
// a guest may ship a seed with the tables of its main model and merge a second
// model whose table only a migration makes -- opened as it stood, Core Data
// answers 134020 "Can't find table for entity" and the app aborts. So when the
// guest asked for automatic migration, the migration is done here instead: the
// source model is today's model cut down to the entities the store has, whose
// hashes are written into the store's metadata so that it describes the store
// in today's terms, and a mapping inferred from that model to the full one
// migrates the store in place. Anything that goes wrong falls back to the
// comparison being switched off, which is no worse than before.
//
// Null when nothing about the open needs to change; otherwise the options to
// pass, autoreleased.
void* ObjCBridge::seedStoreOptions(void* coordinator, void* type_v, void* configuration,
                                   void* url_v, void* options_v) {
    id type = (id)type_v;
    NSURL* url = (NSURL*)url_v;
    NSDictionary* options = (NSDictionary*)options_v;
    if (![type isKindOfClass:[NSString class]] || ![url isKindOfClass:[NSURL class]] ||
        ![[NSFileManager defaultManager] fileExistsAtPath:url.path]) {
        return nullptr;
    }
    Class psc = objc_getClass("NSPersistentStoreCoordinator");
    if (!psc) return nullptr;
    NSDictionary* meta = ((id (*)(id, SEL, id, id, id, id*))objc_msgSend)(
        (id)psc, sel_registerName("metadataForPersistentStoreOfType:URL:options:error:"), type,
        url, nil, nullptr);
    id model = ((id (*)(id, SEL))objc_msgSend)((id)coordinator,
                                                sel_registerName("managedObjectModel"));
    const BOOL compatible =
        !meta || !model ||
        ((BOOL (*)(id, SEL, id, id))objc_msgSend)(
            model, sel_registerName("isConfiguration:compatibleWithStoreMetadata:"),
            (id)configuration, meta);
    const int framework = [[meta objectForKey:@"NSPersistenceFrameworkVersion"] intValue];
    if (compatible || framework <= 0 || framework >= 500) return nullptr;

    NSDictionary* hashes = [meta objectForKey:@"NSStoreModelVersionHashes"];
    NSSet* stored = [hashes isKindOfClass:[NSDictionary class]]
                        ? [NSSet setWithArray:hashes.allKeys]
                        : [NSSet set];
    NSArray* entities = ((id (*)(id, SEL))objc_msgSend)(model, sel_registerName("entities"));
    NSMutableArray* missing = [NSMutableArray array];
    for (id e in entities) {
        NSString* n = ((id (*)(id, SEL))objc_msgSend)(e, sel_registerName("name"));
        if (n && ![stored containsObject:n]) [missing addObject:n];
    }
    const BOOL migrate =
        [[options objectForKey:@"NSMigratePersistentStoresAutomaticallyOption"] boolValue];
    if (missing.count && migrate && stored.count) {
        // The source model: today's, with only the entities the store has --
        // and only if none of those points at one it does not.
        id src = [[model copy] autorelease];
        NSMutableArray* keep = [NSMutableArray array];
        BOOL closed = YES;
        for (id e in ((id (*)(id, SEL))objc_msgSend)(src, sel_registerName("entities"))) {
            NSString* n = ((id (*)(id, SEL))objc_msgSend)(e, sel_registerName("name"));
            if (![stored containsObject:n]) continue;
            NSDictionary* rels =
                ((id (*)(id, SEL))objc_msgSend)(e, sel_registerName("relationshipsByName"));
            for (id r in rels.allValues) {
                id dest = ((id (*)(id, SEL))objc_msgSend)(r, sel_registerName("destinationEntity"));
                NSString* dn = ((id (*)(id, SEL))objc_msgSend)(dest, sel_registerName("name"));
                if (dn && ![stored containsObject:dn]) closed = NO;
            }
            [keep addObject:e];
        }
        NSError* err = nil;
        BOOL done = NO;
        if (closed && keep.count) {
            ((void (*)(id, SEL, id))objc_msgSend)(src, sel_registerName("setEntities:"), keep);
            NSMutableDictionary* restamped = [[meta mutableCopy] autorelease];
            [restamped setObject:((id (*)(id, SEL))objc_msgSend)(
                                     src, sel_registerName("entityVersionHashesByName"))
                          forKey:@"NSStoreModelVersionHashes"];
            const BOOL stamped = ((BOOL (*)(id, SEL, id, id, id, id, NSError**))objc_msgSend)(
                (id)psc,
                sel_registerName("setMetadata:forPersistentStoreOfType:URL:options:error:"),
                restamped, type, url, nil, &err);
            Class mapping = objc_getClass("NSMappingModel");
            Class manager = objc_getClass("NSMigrationManager");
            id map = stamped && mapping
                         ? ((id (*)(id, SEL, id, id, NSError**))objc_msgSend)(
                               (id)mapping,
                               sel_registerName(
                                   "inferredMappingModelForSourceModel:destinationModel:error:"),
                               src, model, &err)
                         : nil;
            if (map && manager) {
                id mgr = ((id (*)(id, SEL, id, id))objc_msgSend)(
                    [(id)manager alloc], sel_registerName("initWithSourceModel:destinationModel:"),
                    src, model);
                [mgr autorelease];
                NSURL* tmp = [NSURL fileURLWithPath:[url.path stringByAppendingString:@".ios32-migrated"]];
                NSFileManager* fm = [NSFileManager defaultManager];
                [fm removeItemAtURL:tmp error:nil];
                // One file, as the seed was: an old store has no journal
                // beside it, and a write-ahead log left next to the moved file
                // would belong to the name it was written under.
                NSDictionary* single =
                    [type isEqual:@"SQLite"]
                        ? @{@"NSSQLitePragmasOption": @{@"journal_mode": @"DELETE"}}
                        : nil;
                const BOOL moved = ((BOOL (*)(id, SEL, id, id, id, id, id, id, id, NSError**))
                                        objc_msgSend)(
                    mgr,
                    sel_registerName("migrateStoreFromURL:type:options:withMappingModel:"
                                     "toDestinationURL:destinationType:destinationOptions:error:"),
                    url, type, nil, map, tmp, type, single, &err);
                if (moved) {
                    // With whatever journal the restamp and the migration's own
                    // read left beside the old file: a write-ahead log that
                    // outlives the file it was written for is read against the
                    // new one, and SQLite answers 522, a short read.
                    for (NSString* side : @[@"", @"-wal", @"-shm", @"-journal"]) {
                        [fm removeItemAtPath:[url.path stringByAppendingString:side] error:nil];
                    }
                    done = [fm moveItemAtURL:tmp toURL:url error:&err];
                }
            }
        }
        if (done) {
            NSLog(@"ios32: %@ was written by Core Data %d without %@; migrated to the "
                  @"model the app opens it with",
                  url.lastPathComponent, framework,
                  [missing componentsJoinedByString:@", "]);
            return options ? (void*)options : (void*)[NSDictionary dictionary];
        }
        NSLog(@"ios32: %@ needed %@ and could not be migrated here (%@); opened "
              @"without comparing hashes",
              url.lastPathComponent, [missing componentsJoinedByString:@", "],
              err.localizedDescription ?: (closed ? @"no mapping" : @"a relationship leaves the store"));
    }
    NSMutableDictionary* more = options ? [[options mutableCopy] autorelease]
                                        : [NSMutableDictionary dictionary];
    [more setObject:@YES forKey:@"NSIgnorePersistentStoreVersioningOption"];
    NSLog(@"ios32: %@ was written by Core Data %d and its hashes no longer match the model; "
          @"opened without comparing them",
          url.lastPathComponent, framework);
    return (void*)more;
}

// A view controller straight out of +alloc, written down until its first send.
//
// UIKit of the era let a controller be used without an initialiser: its view
// was made on demand all the same. Today's populates the trait collection in
// -init and raises from -view without it -- "UIViewController is missing its
// initial trait collection populated during initialization". A guest can do
// `[UIViewController alloc]` and ask for `view` on the next line, or give its
// controller an -init of its own that never calls up to UIKit's. A
// controller stays on the record until one of UIKit's designated initialisers
// runs for it, and the first send it is given that is not an initialiser sends
// it -init first.
void ObjCBridge::noteFreshController(uint32_t word) {
    static Class const controller = objc_getClass("UIViewController");
    if (!controller || !ledgered(word)) return;
    id made = (id)objectFor(word);
    if (!made || object_isClass(made) || !classDescendsFrom(nativeClassOf(made), controller))
        return;
    std::lock_guard<std::mutex> lock(g_fresh_mu);
    if (g_fresh_controllers.insert((const void*)made).second)
        g_fresh_count.fetch_add(1, std::memory_order_relaxed);
}
