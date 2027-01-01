// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::msgSendBody, 8 of 9: sends answered here, from the variadic collection constructors on.
    // Variadic collection constructors. The encoding only describes the first
    // argument, so a generic call drops the rest of the nil-terminated list and
    // Foundation raises. Read the list out of the guest's own argument area and
    // build the collection with the counted API instead.
    if (!super && !stret && (cs.flags & CachedSel::kVariadicCollection)) {
        std::vector<id> items;
        uint32_t core = 2, stack_off = 0;
        while (items.size() < 512) {
            uint32_t w = core < 4 ? cpu.r[core++]
                                  : memory_.read<uint32_t>(cpu.sp() + (stack_off += 4) - 4);
            if (w == 0) break;
            id obj = (id)objectOrBlockFor(w);
            if (!obj) break;
            // And an object, not merely an address. A collection is where the
            // host will hash its contents, describe them, or hand them to
            // CoreText -- all of which read an isa. A string measured with an
            // attributes dictionary holding one word that was never an object
            // takes CFHash down inside __NSValidateCoreTextAttributes.
            if (!messageable(obj)) {
                static uint32_t skipped = 0;
                if (++skipped <= 20) {
                    NSLog(@"ios32: %#x is not an object and was left out of "
                          @"the collection %s built",
                          w, sel_name);
                }
                continue;
            }
            items.push_back(obj);
        }
        // Whether the guest asked for the mutable kind. A class method says so
        // in its receiver, and an init's receiver makes what it was allocated
        // for (listMadeByItsAllocation). For an instance of a class of the
        // guest's own it is the mutable kind, the safe direction: that answers
        // everything asked of the other, while the reverse raises the moment
        // it is written to.
        Class recv_cls = object_isClass(receiver) ? (Class)receiver
                                                  : object_getClass(receiver);
        const bool init = strncmp(sel_name, "init", 4) == 0;
        auto mutable_kind = [&](const char* name) {
            return init || [recv_cls isSubclassOfClass:objc_getClass(name)];
        };
        // And which collection. -initWithObjects: is NSSet's and
        // NSOrderedSet's as well as NSArray's, and only the placeholder alloc
        // handed back says which was meant. Building an array for all three
        // gave a guest an NSMutableArray for its ordered set, and
        // -unionOrderedSet: raised.
        const bool ordered_kind =
            [recv_cls isSubclassOfClass:[NSOrderedSet class]] ||
            !strcmp(sel_name, "orderedSetWithObjects:");
        const bool set_kind = !ordered_kind &&
            ([recv_cls isSubclassOfClass:[NSSet class]] ||
             !strcmp(sel_name, "setWithObjects:"));
        const bool keyed = !strcmp(sel_name, "dictionaryWithObjectsAndKeys:") ||
                           !strcmp(sel_name, "initWithObjectsAndKeys:");
        std::vector<id> objects, keys;
        if (keyed) {
            // The list alternates value, key, value, key ...
            for (size_t i = 0; i + 1 < items.size(); i += 2) {
                objects.push_back(items[i]);
                keys.push_back(items[i + 1]);
            }
        }
        id built = init ? listMadeByItsAllocation(receiver, belongsToTheGuest(receiver),
                                                  keyed ? objects : items, keyed ? &keys : nullptr)
                        : nil;
        const bool made = built != nil;
        if (made) {
            // By what +alloc answered, which has become it.
        } else if (keyed) {
            NSDictionary* d = [NSDictionary dictionaryWithObjects:objects.data()
                                                         forKeys:keys.data()
                                                           count:objects.size()];
            built = mutable_kind("NSMutableDictionary") ? [[d mutableCopy] autorelease] : d;
        } else if (ordered_kind) {
            NSOrderedSet* o = [NSOrderedSet orderedSetWithObjects:items.data()
                                                            count:items.size()];
            built = mutable_kind("NSMutableOrderedSet") ? [[o mutableCopy] autorelease] : o;
        } else if (set_kind) {
            NSSet* s = [NSSet setWithObjects:items.data() count:items.size()];
            built = mutable_kind("NSMutableSet") ? [[s mutableCopy] autorelease] : s;
        } else {
            NSArray* v = [NSArray arrayWithObjects:items.data() count:items.size()];
            built = mutable_kind("NSMutableArray") ? [[v mutableCopy] autorelease] : v;
        }
        // An initialiser's answer is its caller's own; see msgSend, which
        // writes that down.
        if (init && !made) [built retain];
        ++messages_;
        returnToGuest(interpreter, handleFor((void*)built));
        result.handled = true;
        return result;
    }
    // Variadic format methods. The format string names the arguments; nothing
    // in the type encoding does.
    if ((!super || m) && !stret &&
        (cs.flags & CachedSel::kFormat)) {
        id fmt_obj = (id)objectFor(cpu.r[2]);
        if (!fmt_obj) {
            result.error = std::string(sel_name) + ": format argument is not a string";
            return result;
        }
        std::string fmt = [[fmt_obj description] UTF8String];
        // -initWithFormat:locale: has its locale in r3 and its list on the
        // stack after it; each number and %@ is written in that locale. See
        // formatWithWords.
        const bool fmt_localed = !strcmp(sel_name, "initWithFormat:locale:");
        std::string built = formatFromGuest(fmt, interpreter, fmt_localed ? 4 : 3,
                                            fmt_localed ? objectFor(cpu.r[3]) : nullptr);
        NSString* out = [NSString stringWithUTF8String:built.c_str()];
        if (super) {
            // From an override of the guest's own: the class above does what
            // it does, with the text already written for its one argument.
            const IMP above = method_getImplementation(m);
            id answered = nil;
            {
                HostCall outside(*this);
                answered = fmt_localed
                    ? ((id (*)(id, SEL, id, id, ...))above)(receiver, sel, @"%@",
                                                            (id)objectFor(cpu.r[3]), out)
                    : ((id (*)(id, SEL, id, ...))above)(receiver, sel, @"%@", out);
            }
            ++messages_;
            returnToGuest(interpreter, *enc == 'v' ? 0 : handleFor((void*)answered));
            result.handled = true;
            return result;
        }
        if (!strcmp(sel_name, "stringByAppendingFormat:")) {
            id base = (id)objectFor(cpu.r[0]);
            out = [NSString stringWithFormat:@"%@%@", base, out];
        } else if (!strcmp(sel_name, "appendFormat:")) {
            id base = (id)objectFor(cpu.r[0]);
            if (![base respondsToSelector:@selector(appendString:)]) {
                result.error = "appendFormat: on a receiver that cannot be appended to";
                return result;
            }
            [base appendString:out];
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
        ++messages_;
        // Which kind the guest asked for. A class method says so in its
        // receiver, and an init's receiver makes what it was allocated for
        // (textMadeByItsAllocation). -stringByAppendingFormat: is a string's
        // own, mutable or not, and answers one that is not -- and every string
        // of CoreFoundation's is of a class below NSMutableString, so its class
        // says nothing.
        const bool fmt_init = strncmp(sel_name, "init", 4) == 0;
        const bool fmt_mutable = object_isClass(receiver) &&
                                 [(Class)receiver isSubclassOfClass:objc_getClass("NSMutableString")];
        id answer = fmt_init      ? textMadeByItsAllocation(receiver, belongsToTheGuest(receiver), out)
                    : fmt_mutable ? [out mutableCopy]
                                  : [out copy];
        // Owned only where the selector says so. -initWithFormat: answers
        // with a reference its caller owns; +stringWithFormat: and
        // -stringByAppendingFormat: with one it does not, and handing those a
        // copy's reference as well left every string a guest ever formatted
        // alive until the process ended -- two hundred in one measured session.
        // See msgSend, which writes down the one that is owned.
        if (!fmt_init) [answer autorelease];
        returnToGuest(interpreter, handleFor((void*)answer));
        result.handled = true;
        return result;
    }
    // The va_list forms of the same methods. A va_list is not a variadic call
    // and the encoding does describe it -- as a char*, which is exactly the
    // problem: the marshaller hands the guest address through and Foundation
    // walks it as an arm64 va_list, taking eight bytes for every word the
    // guest wrote as four. Twelve of the staged apps send
    // initWithFormat:arguments:, and it is how Swift's String(format:) and
    // Realm's exception text both reach Foundation.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret &&
        (!strcmp(sel_name, "initWithFormat:arguments:") ||
         !strcmp(sel_name, "initWithFormat:locale:arguments:") ||
         !strcmp(sel_name, "raise:format:arguments:"))) {
        const bool raising = sel_name[0] == 'r';
        const bool localed = strstr(sel_name, "locale:") != nullptr;
        // The format is the first declared argument except for raise:, where
        // the exception's name comes first; the list is the argument after the
        // last declared one, which for the three-argument forms is already on
        // the guest's stack.
        id fmt_obj = (id)objectFor(raising ? cpu.r[3] : cpu.r[2]);
        const uint32_t va = (raising || localed) ? memory_.read<uint32_t>(cpu.sp())
                                                 : cpu.r[3];
        if (!fmt_obj) {
            result.error = std::string(sel_name) + ": format argument is not a string";
            return result;
        }
        std::string built =
            formatFromGuestVaList([[fmt_obj description] UTF8String], va,
                                  localed ? objectFor(cpu.r[3]) : nullptr);
        NSString* out = [NSString stringWithUTF8String:built.c_str()] ?: @"";
        if (raising) {
            id name_obj = (id)objectFor(cpu.r[2]);
            NSString* nm = name_obj ? [name_obj description] : @"NSGenericException";
            NSLog(@"ios32: the guest raised %@ from %#x: %@", nm, cpu.lr() & ~1u, out);
            std::string why;
            if (raiseGuestNSException(interpreter, [nm UTF8String], [out UTF8String], &why)) {
                result.handled = true;
                return result;
            }
            result.error = !why.empty() ? why
                                        : std::string("the guest raised ") + [nm UTF8String] +
                                              ": " + [out UTF8String];
            return result;
        }
        ++messages_;
        returnToGuest(interpreter, handleFor((void*)textMadeByItsAllocation(
                                       receiver, belongsToTheGuest(receiver), out)));
        result.handled = true;
        return result;
    }
    // A keyword called format is evidence of nothing on its own: it names an
    // out-parameter in dataFromPropertyList:format:errorDescription: and a
    // date pattern in setDateFormat:, and both marshal from their encodings
    // like any other message. Only the table of printf-style selectors knows
    // which methods really carry a list the encoding cannot see. The encoding
    // still gets a vote, because a guest class may declare a method of the
    // same name: one whose format argument is not a string is not the Cocoa
    // method the table is naming.
    // NSPredicate's format is not printf's. It has %K for a key path, it quotes
    // what it substitutes for %@ and does not quote what it substitutes for %K,
    // and every argument reaches it as an object rather than as text -- so
    // building a string first and handing that to the parser would lose the
    // difference between a string argument and a literal, and would quote a
    // key path into a constant. The arguments are boxed one at a time out of
    // the guest's own argument area instead, and given to the array form,
    // which is the same method with the varargs already collected.
    //
    // A guest may build one in its delegate and another in
    // tableView:cellForRowAtIndexPath:; unhandled, the first ends the launch on
    // a white window and the second ends the run.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret &&
        (!strcmp(sel_name, "predicateWithFormat:") || !strcmp(sel_name, "expressionWithFormat:"))) {
        id fmt_obj = (id)objectFor(cpu.r[2]);
        if (![fmt_obj isKindOfClass:objc_getClass("NSString")]) {
            result.error = std::string(sel_name) + " format argument is not a string";
            return result;
        }
        const std::string fmt = [(NSString*)fmt_obj UTF8String];
        uint32_t core = 3, stack_off = 0;
        NSArray* args = (NSArray*)predicateArgumentsWithWords(
            fmt, [&]() -> uint32_t {
                if (core < 4) return cpu.r[core++];
                uint32_t v = memory_.read<uint32_t>(cpu.sp() + stack_off);
                stack_off += 4;
                return v;
            });
        // An NSExpression's format is a predicate's, parsed by the same parser.
        id parsed = nil;
        // Outside the section, as the marshalled path's call is -- see
        // HostCall. The parser holds a lock of NSPredicate's own while it
        // validates key paths, and validating one asks the objects about them:
        // a guest's worker threads build their fetch predicates two at a time,
        // and the one inside the parse was called back into the guest and
        // queued for a turn while still holding the bridge, so the main thread
        // could not enter it and the other worker could not get the lock.
        @try {
            const HostCall out(*this);
            parsed = sel_name[0] == 'e'
                         ? (id)[NSExpression expressionWithFormat:(NSString*)fmt_obj argumentArray:args]
                         : (id)[NSPredicate predicateWithFormat:(NSString*)fmt_obj argumentArray:args];
        } @catch (NSException* e) {
            result.error = std::string(sel_name) + " " +
                           ios32::exceptionForTheLogUTF8(e);
            return result;
        }
        ++messages_;
        returnToGuest(interpreter, handleFor((void*)parsed));
        result.handled = true;
        return result;
    }
    // And the va_list form of it, which the three above do not cover because
    // what it needs is not a string.
    //
    // The list is declared a `char*` like the others, so the marshaller handed
    // the guest address straight to Foundation and Foundation walked it as an
    // arm64 va_list -- two guest words for every `%@`. What it then messages is
    // a word like `0x4006096040060960`, which is one guest pointer read twice
    // and is not an address anything can be at. A guest reaches it through a
    // category of its own that takes a `...` and forwards the list, which is
    // why the variadic path above never sees it. The fault comes only
    // sometimes, because what those two words happen to spell is sometimes a
    // readable address and sometimes not.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && !strcmp(sel_name, "predicateWithFormat:arguments:")) {
        id fmt_obj = (id)objectFor(cpu.r[2]);
        if (![fmt_obj isKindOfClass:objc_getClass("NSString")]) {
            result.error =
                "predicateWithFormat:arguments: format argument is not a string";
            return result;
        }
        uint32_t at = cpu.r[3];
        NSArray* args = (NSArray*)predicateArgumentsWithWords(
            [(NSString*)fmt_obj UTF8String], [&]() -> uint32_t {
                if (!at || !memory_.isMapped(at) ||
                    static_cast<uint64_t>(at) + 4 > memory_.regionEnd(at)) {
                    return 0;
                }
                uint32_t v = memory_.read<uint32_t>(at);
                at += 4;
                return v;
            });
        NSPredicate* pred = nil;
        @try {
            const HostCall out(*this);  // see predicateWithFormat: above
            pred = [NSPredicate predicateWithFormat:(NSString*)fmt_obj
                                      argumentArray:args];
        } @catch (NSException* e) {
            result.error = std::string("predicateWithFormat:arguments: ") +
                           ios32::exceptionForTheLogUTF8(e);
            return result;
        }
        ++messages_;
        returnToGuest(interpreter, handleFor((void*)pred));
        result.handled = true;
        return result;
    }
    // +[NSException raise:format:] -- the name is the first argument and the
    // format the second, which is why the general path above does not fit it.
    // Raised here rather than refused: the guest asked for an exception and
    // whatever catches it, guest or bridge, is entitled to see it.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && !strcmp(sel_name, "raise:format:")) {
        id name_obj = (id)objectFor(cpu.r[2]);
        id fmt_obj = (id)objectFor(cpu.r[3]);
        std::string reason;
        if (fmt_obj) {
            reason = formatFromGuest([[fmt_obj description] UTF8String], interpreter, 4);
        }
        NSString* nm = name_obj ? [name_obj description] : @"NSGenericException";
        NSLog(@"ios32: the guest raised %@ from %#x: %s", nm,
              cpu.lr() & ~1u, reason.c_str());
        std::string why;
        if (raiseGuestNSException(interpreter, [nm UTF8String], reason, &why)) {
            result.handled = true;
            return result;
        }
        result.error = !why.empty() ? why
                                    : std::string("the guest raised ") + [nm UTF8String] +
                                          ": " + reason;
        return result;
    }
    // The two halves of NSAssert, which is a send and not a macro by the time
    // it gets here: NSAssert expands to -handleFailureInMethod:... on
    // +[NSAssertionHandler currentHandler], and NSCAssert to
    // -handleFailureInFunction:.... Both take a format and a variable list
    // after it, so both used to end at the refusal below -- and what that
    // refusal costs is the message. A Unity guest stopped inside
    // -[UnityAppController startUnity:] with nothing said but "variadic format
    // method ... not handled", when the app had a sentence ready about what it
    // had found wrong.
    //
    // Ended here rather than passed on, the way +[NSException raise:format:]
    // above is: an assertion handler's whole contract is to raise, and an app
    // that asserts has already decided it cannot go on. What changes is only
    // that the stop now carries what the guest wrote.
    //
    // The variable list does not begin where formatFromGuest would look. Four
    // registers hold self, _cmd and the first two arguments, so everything
    // from the third argument on is already on the stack, and the format is
    // one of those -- the varargs start behind it rather than at sp. For the
    // method form that is file, lineNumber, description at stack words 0, 1
    // and 2; for the function form, lineNumber and description at 0 and 1.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret &&
        (!strcmp(sel_name, "handleFailureInMethod:object:file:lineNumber:"
                           "description:") ||
         !strcmp(sel_name,
                 "handleFailureInFunction:file:lineNumber:description:"))) {
        const bool in_method = strstr(sel_name, "InMethod:") != nullptr;
        const uint32_t desc_off = in_method ? 8 : 4;
        std::string reason;
        if (id fmt_obj = (id)objectFor(memory_.read<uint32_t>(cpu.sp() + desc_off))) {
            uint32_t at = cpu.sp() + desc_off + 4;
            reason = formatWithWords([[fmt_obj description] UTF8String],
                                     [&]() -> uint32_t {
                                         if (!memory_.isMapped(at) ||
                                             static_cast<uint64_t>(at) + 4 >
                                                 memory_.regionEnd(at)) {
                                             return 0;
                                         }
                                         uint32_t v = memory_.read<uint32_t>(at);
                                         at += 4;
                                         return v;
                                     });
        }
        // Which assertion, in the guest's own words. The method form names a
        // selector and the object it was sent to; the function form names a
        // C string, which arrives as a guest address rather than as an object.
        std::string in;
        if (in_method) {
            std::string sel = guestString(cpu.r[2]);
            if (!sel.empty()) {
                id where = (id)objectFor(cpu.r[3]);
                in = std::string("-[") +
                     (where && messageable(where) ? nativeClassName(where) : "?") +
                     " " + sel + "]";
            }
        } else {
            in = guestString(cpu.r[2]);
        }
        // The line, which is the one piece a reason usually leaves out.
        const uint32_t line = memory_.read<uint32_t>(cpu.sp() + desc_off - 4);
        NSLog(@"ios32: the guest's assertion failed%s%s, line %u: %s",
              in.empty() ? "" : " in ", in.c_str(), line, reason.c_str());
        result.error = std::string("the guest's assertion failed") +
                       (in.empty() ? "" : " in " + in) + ": " + reason;
        return result;
    }
    if (!super && (cs.flags & CachedSel::kVariadicFormat)) {
        char fmt_type = encodedArgType(enc, cs.format_arg);
        if (fmt_type == '@' || fmt_type == '*') {
            result.error = std::string("variadic format method ") + sel_name +
                           " not handled";
            return result;
        }
    }

#if TARGET_OS_IPHONE
    // The white rounded button of before iOS 7, which UIKit makes no more; see era_buttons.mm. Asked for
    // here and not in a hook on UIKit's method: UIKit makes system buttons, of the same number, for itself.
    if ((cs.more & CachedSel::kLateCase) && !stret && cpu.r[2] == UIButtonTypeRoundedRect &&
        strcmp(sel_name, "buttonWithType:") == 0 && object_isClass(receiver) && theErasButtonsAreRounded() &&
        classDescendsFrom((const void*)receiver, [UIButton class])) {
        id made = nil;
        if (![NSThread isMainThread] && !insideOwnDrawCallback()) {
            // As every view a guest's thread asks for is made; see mainThreadOnlyReceiver.
            __block id there = nil;
            noteMainThreadHop(receiver, sel_name);
            runOnMainThread(^{ there = [anEraRoundedButton() retain]; });
            made = [there autorelease];
        } else {
            const HostCall out(*this);
            made = anEraRoundedButton();
        }
        ++messages_;
        returnToGuest(interpreter, handleFor((void*)made));
        result.handled = true;
        return result;
    }
#endif

    // A perform for later, noted so the teardown can take it back; see
    // noteDelayedPerform. Here, before the two paths part: the delay is a
    // double, so every such send goes the NSInvocation way below, and a note
    // made on the libffi path alone -- where it was first put -- was never
    // reached.
    if ((cs.more & CachedSel::kLateCase) &&
        !stret && strncmp(sel_name, "performSelector:withObject:afterDelay:", 38) == 0)
        noteDelayedPerform(receiver);
    // And the selector it names, with the one a perform onto the main thread
    // names, as a delivery made once; see noteOncePerform. Here for the same
    // reason: the delayed one never reaches the libffi path, where a thread's
    // body is noted. The selector is the first argument of both.
    if ((cs.more & CachedSel::kLateCase) && !stret && sel_name[0] == 'p' &&
        (strncmp(sel_name, "performSelector:withObject:afterDelay:", 38) == 0 ||
         strncmp(sel_name, "performSelectorOnMainThread:withObject:waitUntilDone:", 53) == 0)) {
        const CachedSel& later = cachedSelector(cpu.r[2]);
        if (later.sel) noteOncePerform(sel_getName((SEL)later.sel));
    }

    // Whether this send would have been NSInvocation's and goes on below
    // instead: what that path said of a raise and of a struct handed back is
    // still said of it.
    bool typed_send = false;
    // A struct return or a float anywhere went through NSInvocation, which
    // already knows those conventions, and what the libffi path below is not
    // known to carry still does. A super send cannot: NSInvocation always
    // dispatches on the receiver's own class, which would call the override
    // again and recurse forever. Those go down the libffi path, which calls
    // the resolved IMP directly.
    if (!super && (stret || strpbrk(enc, "{fd") != nullptr)) {
        // A size, a point or a rectangle asked for with no arguments is a
        // typed call; see msgSendPlainStruct, which declines the rest.
        if (stret && msgSendPlainStruct(interpreter, (void*)receiver, (void*)sel, (void*)m,
                                        enc, result,
                                        (cs.more & CachedSel::kNamedWidths)
                                            ? (const void*)cls : nullptr)) {
            return result;
        }
        // And one whose every argument and return the libffi path widens and
        // narrows already goes on to it, as a super send does; see
        // sendIsTyped, which is asked of the Method. The selector's bits are
        // asked here: a name an arm below tests for, and a variadic one, stay.
        if ((cs.more & CachedSel::kLateCase) ||
            (cs.flags & (CachedSel::kVariadicFormat | CachedSel::kVariadicCollection |
                         CachedSel::kCountedCollection | CachedSel::kVariadicButtons)) ||
            !sendIsTyped((void*)m, (void*)sel, enc))
            return msgSendInvocation(interpreter, (void*)receiver, (void*)sel, (void*)m, stret,
                                     (cs.more & CachedSel::kNamedWidths) != 0);
        typed_send = true;
    }

    // What the encoding says of the send -- the return and each argument as
    // the marshaller reads them, the layouts of their structs, and the call
    // as libffi is told of it -- read once and found again by the Method;
    // see SendShape and sendShapeFor. It was parsed here, and the call laid
    // out below, for every send.
    const char* const exchanged = exchangedName(sel);
    const SendShape& shape = *static_cast<const SendShape*>(
        sendShapeFor((void*)m, (void*)sel, enc, forwarded.empty(), sel_name, exchanged,
                     (cs.more & CachedSel::kNamedWidths) != 0, (const void*)cls));
    // A struct return this wide comes back through a buffer the caller
    // owns, and its address is the r0 the guest arrived with -- which only
    // the _stret entry point supplies. Asked before anything an argument had
    // wrong, as it was when the arguments were read after it.
    if (!shape.ret_fields.empty() && !stret) {
        result.error = "struct return arrived without objc_msgSend_stret";
        return result;
    }
    if (!shape.error.empty()) {
        result.error = shape.error;
        return result;
    }
    const ArgType& ret = shape.ret;
    const std::vector<Field>& ret_fields = shape.ret_fields;
    // The rows of the send, one per argument, are the shape's where they are
    // the encoding's and this frame's where they are the send's; see SendVec.
    // `storage` stays a vector: it is handed to the arms and helpers below
    // as one.
    const std::vector<ArgType>& types = shape.types;
    const std::vector<std::vector<Field>>& fields = shape.fields;
    std::vector<uint64_t> storage;
    // Host copies of guest strings handed over below, released once the send
    // is over: the callee keeps what it means to keep.
    struct ReleasedAfterTheSend {
        std::vector<id> objects;
        ~ReleasedAfterTheSend() {
            for (id o : objects) [o release];
        }
    } string_copies;

    storage.resize(types.size());
    // Widened structs live here rather than in `storage`, which is one register
    // wide; libffi is handed the address of each.
    SendVec<std::vector<uint8_t>, 4> struct_args(types.size());
    SendVec<void*, 8> values(types.size());
    // Each '^' argument carried through a cell of this side's width; no slot
    // for every argument that is not one. See the '^' case below.
    SendVec<OutCell, 8> out_cells(types.size());
    // And each '^' at a struct laid out differently on the two sides: the
    // guest's own struct, and this side's copy the callee reads and writes.
    SendVec<uint32_t, 8> struct_out(types.size(), 0);
    SendVec<std::vector<uint8_t>, 4> struct_wide(types.size());

    uint32_t next_core = stret ? 1 : 0;  // next core register to consume
    uint32_t stack_off = 0;   // byte offset into the outgoing stack area
    // Everything is read as a run of words with nothing skipped between
    // arguments, including the eight-byte ones. Generic AAPCS would round the
    // register number up to an even one and pad the stack to eight, because a
    // 64-bit type is eight-byte aligned there; iOS aligns it to four. The
    // guests say so plainly -- a message send taking a double at the fourth
    // word puts its low half in r3 and its high half at the bottom of the
    // stack, which is a split the other rule never produces.
    auto nextWord = [&]() -> uint32_t {
        if (next_core < 4) return cpu.r[next_core++];
        uint32_t v = memory_.read<uint32_t>(cpu.sp() + stack_off);
        stack_off += 4;
        return v;
    };
    for (size_t i = 0; i < types.size(); ++i) {
        const ArgType& t = types[i];
        if (!fields[i].empty()) {
            // A struct is passed by value in consecutive core registers, then
            // on the stack, in the guest's narrower layout -- so it is read
            // back a word at a time and widened before libffi ever sees it.
            std::vector<uint8_t> gbuf(t.guest_size + 4, 0);
            for (uint32_t off = 0; off < t.guest_size; off += 4) {
                uint32_t w = nextWord();
                memcpy(gbuf.data() + off, &w, 4);
            }
            struct_args[i].assign(nativeStructSize(fields[i]) + 8, 0);
            guestStructToNative(fields[i], gbuf.data(), struct_args[i].data());
            values[i] = struct_args[i].data();
            continue;
        }
        uint32_t words = (t.guest_size + 3) / 4;
        uint64_t raw = 0;
        for (uint32_t w = 0; w < words; ++w) {
            raw |= static_cast<uint64_t>(nextWord()) << (32 * w);
        }

        if (i == 0) {
            storage[i] = reinterpret_cast<uint64_t>(receiver);
        } else if (i == 1) {
            storage[i] = reinterpret_cast<uint64_t>(sel);
        } else if (t.is_block) {
            storage[i] = reinterpret_cast<uint64_t>(
                scopedBlockFor(static_cast<uint32_t>(raw), sel_name));
        } else if ((t.is_object || t.is_opaque) && i >= 3 && types[2].is_selector &&
                   (cs.more & CachedSel::kLateCase) &&
                   strncmp(sel_name, "performSelector", 15) == 0 &&
                   isGuestBlockLiteral(static_cast<uint32_t>(raw))) {
            // A block handed to a perform, which the performed method is going
            // to call. The perform's own signature says only `id`, and an id
            // that is a guest block is otherwise its stand-in -- an object
            // that answers messages and is not a block. A guest asks for the
            // microphone as
            //
            //     [session performSelector:@selector(requestRecordPermission:)
            //                   withObject:^(BOOL granted) { ... }];
            //
            // and AVAudioSession called the stand-in as a block: signal 10 at a
            // wild address. Made for the performed selector, which is the one
            // whose block it is.
            const char* performed =
                storage[2] ? sel_getName(reinterpret_cast<SEL>(storage[2])) : sel_name;
            storage[i] = reinterpret_cast<uint64_t>(
                blockFor(static_cast<uint32_t>(raw), performed));
        } else if (t.is_function) {
            storage[i] = reinterpret_cast<uint64_t>(
                functionFor(static_cast<uint32_t>(raw), sel_name));
            // The callee is going to branch to whatever this is. Refusing the
            // send is what the marshaller did with every '^?' before it could
            // build one of these, and for a selector nothing has described it
            // stays the better of the two answers: the guest's caller ends
            // here with a line saying why, rather than the process ending in a
            // branch to zero with nothing to read afterwards.
            if (raw && !storage[i]) {
                result.error = std::string("no stand-in for the function passed to ") +
                               sel_name;
                return result;
            }
        } else if (t.is_object || t.is_opaque) {
            storage[i] = reinterpret_cast<uint64_t>(
                objectFor(static_cast<uint32_t>(raw)));
            // An object argument that is not an object is the one shape that
            // gets past here in silence and ends the process somewhere else
            // entirely. objectFor answers any mapped address with base +
            // address, so a guest char* or a plain integer becomes a receiver
            // the framework then retains, autoreleases on whichever thread it
            // finishes on, and reads the isa of when that pool drains -- by
            // which time nothing names the send that supplied it. Crash reports
            // of this kind end exactly there, in objc_release under
            // __NSThreadPerformPerform, on addresses whose bytes read like the
            // middle of a string.
            //
            // Named rather than refused: what the guest meant by the word is
            // not knowable here, and substituting nil would change what every
            // app sees on a path every send takes. The line is the thing that
            // was missing.
            // A dispatch queue is the one shape of "not an object" that has
            // a right answer: the token stands for a queue this side made,
            // and the framework wants the queue. See hostQueueFor.
            //
            // Asked once and the answer kept, where it used to be asked twice
            // over. messageable() ends in isRegisteredClass, which a device
            // session counted 3,243,400 calls of, and this arm runs for every
            // object argument of every send -- so the second ask was one of
            // those per argument, about a word that has only changed if the
            // substitution below took. Where it did take, the question is put
            // again, because then it really is a different word.
            bool an_object =
                !t.is_object || !storage[i] ||
                messageable(reinterpret_cast<const void*>(storage[i]));
            if (!an_object) {
                if (void* q = hostQueueFor(static_cast<uint32_t>(raw))) {
                    storage[i] = reinterpret_cast<uint64_t>(q);
                    an_object =
                        messageable(reinterpret_cast<const void*>(storage[i]));
                }
            }
            // And a guest block, which is an object to the guest whatever the
            // encoding says -- and which the host may *call*, not only keep.
            // Its own bytes are the 32-bit layout, so a host that calls one
            // reads its invoke from where the descriptor is; and where the
            // __NSConcreteStackBlock cell is a guest-heap word they are not
            // even an object the host can retain. The wrapper goes instead, in
            // both cases, and comes back out of a container as the guest's
            // block again; see handleFor. Everyplay keeps its copied handlers
            // with -[NSMutableDictionary setValue:forKey:], and the
            // dictionary's objc_retain on the raw block took the launcher down;
            // Aspects runs its hooks with -[NSInvocation
            // invokeWithTarget:block], and the invocation called through the
            // descriptor.
            if (t.is_object && raw &&
                isGuestBlockLiteral(static_cast<uint32_t>(raw))) {
                // Declared an object, so held: -[NSInvocation setTarget:] of
                // a block with no signature keeps the wrapper, where it was
                // handed the guest's own bytes.
                if (void* w = blockFor(static_cast<uint32_t>(raw), sel_name, /*hold=*/true)) {
                    storage[i] = reinterpret_cast<uint64_t>(w);
                    an_object = true;
                }
            }
            // An object handed over is as exposed as a receiver is: UIKit
            // sends -view to a controller it is given, without going anywhere
            // near this bridge, and a guest that never called [super init]
            // raises there just the same. -presentModalViewController: is the
            // whole of the difference. See hostInitIfRaw.
            if (an_object && t.is_object && storage[i]) {
                void* o = reinterpret_cast<void*>(storage[i]);
                hostInitIfRaw(o, object_getClass((id)o), nullptr);
                // A Swift String's native storage goes over as a host copy of
                // its characters. The framework keeps what it is given and
                // asks it things later, on threads of its own, where a guest
                // already inside a call cannot answer: an NSURL kept the
                // storage it was made from (its -copyWithZone: is itself),
                // CFNetwork asked its scheme on a dispatch worker, -length was
                // declined there and answered 0, and the substring it took
                // raised on the way out of the launcher. Only the runtime's own
                // strings, which carry nothing but their characters: an
                // NSString subclass the app wrote may have state of its own and
                // be asked for it back, and a mutable one is handed over to be
                // changed.
                static Class const ns_string = objc_getClass("NSString");
                static Class const ns_mutable_string = objc_getClass("NSMutableString");
                Class oc = object_getClass((id)o);
                if (isSynthesisedClass((const void*)oc) && classDescendsFrom((const void*)oc, ns_string) &&
                    !classDescendsFrom((const void*)oc, ns_mutable_string) &&
                    isSwiftRuntimeClass((const void*)oc)) {
                    if (id copy = [[NSString alloc] initWithString:(NSString*)o]) {
                        string_copies.objects.push_back(copy);
                        storage[i] = reinterpret_cast<uint64_t>(copy);
                    }
                }
            }
            // Except to a receiver that is not a collection, where a word
            // that could not be an object has no reading but a fault: the
            // callee retains or messages what it is handed, inside the
            // framework, with the guest nowhere on the stack. The rule below
            // was made for containers, where the word may be a plain pointer
            // the guest asked to keep; no other receiver can keep one in an
            // object slot. A guest handed -[NSCalendar
            // components:fromDate:toDate:options:] an odd word for its toDate
            // and the launcher ended in objc_retain. Nil is what an argument
            // the guest never filled in looks like, and the guest goes on with
            // the answer to nil.
            //
            // And to a collection too, where the word is an opaque token's
            // pointer: an audio queue, a Method, an XML reader. That is a host
            // address this side minted and knows is no object, a collection
            // that retains what it is given faults on it like any other
            // callee, and only one made to hold plain pointers can keep it.
            // A guest's send to an instance it has freed can leave an audio
            // queue's token where an object argument is read.
            if (!an_object && storage[i] && t.is_object &&
                cannotBeAnObject(reinterpret_cast<void*>(storage[i]))) {
                static Class array_c = objc_getClass("NSArray");
                static Class dict_c = objc_getClass("NSDictionary");
                static Class set_c = objc_getClass("NSSet");
                const void* rc = nativeClassOf(receiver);
                const bool minted =
                    opaqueThatIsNoObject(reinterpret_cast<void*>(storage[i]));
                if (((!classDescendsFrom(rc, array_c) && !classDescendsFrom(rc, dict_c) &&
                      !classDescendsFrom(rc, set_c)) ||
                     minted) &&
                    !holdsPlainPointers(receiver)) {
                    static uint64_t nilled = 0;
                    if (++nilled <= 20) {
                        NSLog(@"ios32: [%s %s] arg%zu %#x could not be an object; "
                              @"nil instead (from %#x)",
                              object_getClassName(receiver), sel_name, i,
                              static_cast<uint32_t>(raw), cpu.lr() & ~1u);
                    }
                    storage[i] = 0;
                }
            }
            if (!an_object && storage[i]) {
                static uint64_t not_objects = 0;
                if (++not_objects <= 20) {
                    NSLog(@"ios32: [%s %s] arg%zu %#x -> %p is not an "
                          @"object%s, handed over anyway (from %#x)",
                          object_getClassName(receiver), sel_name, i,
                          static_cast<uint32_t>(raw),
                          reinterpret_cast<void*>(storage[i]),
                          cannotBeAnObject(reinterpret_cast<void*>(storage[i]))
                              ? " and could not be one"
                              : "",
                          cpu.lr() & ~1u);
                }
                // Named and handed over, which is the older rule here and
                // the right one. Substituting something retainable was tried
                // -- a guest was dying in objc_retain on one of these -- and it
                // only moved the failure: the guest asked for the element back,
                // got a stand-in, and dereferenced that instead. What it was
                // really passing was a plain pointer into a container it had
                // asked to hold plain pointers; see _CFArrayCreateMutable in
                // cg_bridge.mm, which was giving it the retaining callbacks
                // whatever it asked for. The line below is what found that, and
                // is worth more than any substitution.
            }
        } else if (t.is_selector) {
            std::string name = guestString(static_cast<uint32_t>(raw));
            storage[i] = reinterpret_cast<uint64_t>(
                name.empty() ? nullptr : (void*)sel_registerName(name.c_str()));
        } else if (t.is_cstring && static_cast<uint32_t>(raw) &&
                   !isHandle(static_cast<uint32_t>(raw)) &&
                   !image_objects_.count(static_cast<uint32_t>(raw)) &&
                   !guestCStringIsWhole(static_cast<uint32_t>(raw))) {
            // A C string the callee will read to its NUL, which a pointer
            // into nothing -- or into memory that ends before a NUL -- does
            // not have. Read here, strlen faulted in Foundation and took the
            // launcher with it; on a device the guest's own fault would have
            // been the end of it. Refused as the guest's, with the address.
            char why[96];
            snprintf(why, sizeof why, ": the C string argument %u at %#x is not in mapped memory",
                     static_cast<unsigned>(i), static_cast<uint32_t>(raw));
            result.error = std::string(sel_name) + why;
            return result;
        } else if (t.is_pointer && (isHandle(static_cast<uint32_t>(raw)) ||
                                    image_objects_.count(static_cast<uint32_t>(raw)))) {
            // And a constant string the guest's image carries, which is the
            // same kind of word: an address of the guest's that this side
            // answers with an object of its own. Translated as the address,
            // it reached the callee as the window base plus the CFString's
            // place in __cfstring -- 32-bit bytes no runtime can read --
            // and a guest's `textLayer.font = CFSTR("...")` kept it as the
            // layer's font; the next -setFont: compared the new font
            // against it in CFEqual and the launcher died in objc_msgSend.
            // A token where the encoding says `void *`, which is how CFTypeRef
            // encodes: -[CATextLayer setFont:] takes a CTFont, a CGFont or a
            // font's name, and spells all three `^v`. Translated as the
            // address below, a handle comes out as base + handle -- inside the
            // window, in a range nothing is ever mapped at, so it can never
            // have been the guest's own buffer -- and the callee reads it as an
            // object. A guest that does `textLayer.font = [font fontName]` has
            // CFEqual, comparing the new font against the old, take an
            // alignment fault on such a word.
            //
            // So the object the handle stands for. A handle whose object has
            // gone keeps the old translation, which is no worse than it was,
            // and is still the same word when it comes back -- a `void *` is
            // also every context pointer, and those come back to be compared.
            // See existingHandleFor, which is how this one does.
            const uint32_t g = static_cast<uint32_t>(raw);
            void* o = objectFor(g);
            storage[i] = o ? reinterpret_cast<uint64_t>(o)
                           : reinterpret_cast<uint64_t>(memory_.host(g));
        } else if (t.is_pointer && !t.pointee_struct.empty() &&
                   static_cast<uint32_t>(raw) >= 0x1000 && [&] {
                       std::vector<Field> fields;
                       const uint32_t g = static_cast<uint32_t>(raw);
                       if (!pointeeStructFields(t, fields)) return false;
                       const uint32_t gsize = guestStructSize(fields);
                       if (memory_.regionEnd(g) < static_cast<uint64_t>(g) + gsize) return false;
                       // A struct read and written through a pointer: an
                       // NSRange the callee fills -- -attributesAtIndex:
                       // effectiveRange: -- is sixteen bytes here and eight in
                       // the guest, so the callee wrote past the guest's and
                       // the guest read half of each NSUInteger. Widened into
                       // a copy of this side's layout and narrowed back.
                       struct_wide[i].assign(nativeStructSize(fields) + 8, 0);
                       guestStructToNative(fields, memory_.host(g), struct_wide[i].data());
                       struct_out[i] = g;
                       storage[i] = reinterpret_cast<uint64_t>(struct_wide[i].data());
                       return true;
                   }()) {
            // Done in the test above.
        } else if (t.is_pointer) {
            uint32_t g = static_cast<uint32_t>(raw);
            // An out parameter of a width the guest does not have. The callee
            // writes eight bytes through the pointer it is given and the
            // guest reserved four, so the four after them go too -- and they
            // are not spare: +[NSPropertyListSerialization propertyListFrom-
            // Data:mutabilityOption:format:errorDescription:] wrote a nil
            // error into the slot of a guest's -init and took the r4 saved
            // beside it with it, so `self` came back from the call as zero and
            // the store after it faulted on 0xc. `NSError **` is the same
            // shape and is in half of Foundation.
            //
            // A cell of the right width instead, and the value moved into it
            // and back out: an object becomes a handle, an NSInteger and a
            // CGFloat their narrow selves. A pointer to a real double is not
            // given one -- the shape took its pointee off, and the callee
            // writes the guest's own eight bytes; see keepRealDoublePointee.
            // The cell is guest memory rather
            // than this side's because the same encoding also spells a buffer
            // of N values -- -[NSDictionary getObjects:andKeys:] -- and
            // nothing in it tells the two apart. A callee filling one of
            // those overruns a single cell whichever side it is on; in the
            // guest's window it overruns where it already does today.
            if (outSlotUnusable(memory_, t, g)) g = 0;
            // The one that wrote nil over an error it had none of, on iOS 9,
            // and today leaves it: a guest may ask the error it never set.
            if (g && t.pointee_object && (cs.more & CachedSel::kLateCase) &&
                strcmp(sel_name, "dataDetectorWithTypes:error:") == 0)
                memory_.write<uint32_t>(g, 0);
            // And a pointer to a real double with fewer than its eight bytes
            // mapped, which has no cell to be refused at; see
            // keepRealDoublePointee.
            if (realDoublePointeeUnmapped(memory_, t, g)) g = 0;
            uint32_t cell = t.pointee && g ? wideArgSlot(i) : 0;
            if (cell) {
                out_cells[i] = lendOutCell(*this, t, g, cell);
                g = cell;
            }
            storage[i] = g ? reinterpret_cast<uint64_t>(memory_.host(g)) : 0;
        } else if (t.native == &ffi_type_double && t.guest_size == 4) {
            // A CGFloat: the four bytes that arrived are a float, so they have
            // to be converted to a double rather than reinterpreted as the low
            // half of one.
            uint32_t bits = static_cast<uint32_t>(raw);
            float g;
            memcpy(&g, &bits, 4);
            double v = g;
            memcpy(&storage[i], &v, 8);
        } else if (t.native == &ffi_type_sint64 && t.guest_size == 4) {
            // NSInteger: 32 bits in the guest, 64 natively. Sign-extend.
            storage[i] = static_cast<uint64_t>(
                static_cast<int64_t>(static_cast<int32_t>(raw)));
        } else if (t.native == &ffi_type_uint64 && t.guest_size == 4) {
            storage[i] = static_cast<uint32_t>(raw);  // NSUInteger: zero-extend
        } else {
            storage[i] = raw;
        }
        values[i] = &storage[i];
    }

#if TARGET_OS_IPHONE
    // An index a 32-bit app left on its own stack.
    //
    // A guest can switch screens through a method of its own that walks the
    // parent's subviews to find the outgoing view's index and then inserts the
    // incoming one there. If one of its paths -- the outgoing view is not
    // nil and its superview is not the parent -- leaves the index local
    // unwritten, the send reads whatever that stack slot held. It is the
    // app's own bug and it shipped, because on the hardware it shipped on that
    // slot held something small.
    //
    // Here it holds whatever this interpreter last left there. A large
    // negative index and UIKit refuses the insert outright, so the guest's
    // view goes into no window at all: it loads, runs at sixty frames a second,
    // draws its background at 0,0 and cannot be seen or touched. A large
    // positive one UIKit clamps, which is why the same bug works in one guest
    // and not in another.
    //
    // So the index is clamped rather than the app's stack guessed at: an
    // in-range index is untouched, and every out-of-range one lands where the
    // era's own tolerance put it instead of losing the view. A bar's is one in the
    // list the app was told, which is not UIKit's: Ios32PutsIntoABar reads it.
    if ((cs.more & CachedSel::kLateCase) &&
        strcmp(sel_name, "insertSubview:atIndex:") == 0 && types.size() == 4 &&
        receiver && [(id)receiver isKindOfClass:[UIView class]] && !Ios32IsABar((UIView*)receiver)) {
        if (Ios32PartsOfASearchBar((UIView*)receiver))
            storage[3] = static_cast<uint64_t>(
                Ios32PlaceAmongParts((UIView*)receiver, static_cast<int64_t>(storage[3])));
        const int64_t asked = static_cast<int64_t>(storage[3]);
        const int64_t count =
            static_cast<int64_t>(((UIView*)receiver).subviews.count);
        if (asked < 0 || asked > count) {
            static uint64_t said = 0;
            if (++said <= 8) {
                NSLog(@"ios32: insertSubview:atIndex: %lld into a view with "
                      @"%lld subviews; clamped, the way the era's own would "
                      @"have taken it",
                      static_cast<long long>(asked),
                      static_cast<long long>(count));
            }
            storage[3] = static_cast<uint64_t>(asked < 0 ? 0 : count);
        }
    }
#endif

    // The perform family named as it crosses, because crash reports of one kind
    // end the same way: objc_release inside objc_autoreleasePoolPop under
    // __NSThreadPerformPerform, on an address that is not an object. That frame
    // is this send, and what it carries is retained here, autoreleased on the
    // destination thread, and released when that thread's pool drains -- so the
    // pointer handed over, the thread it was handed over on, and the guest
    // address that asked are the three things that say which side lost it.
    //
    // A prefix compare on the selector and nothing else: this sits on the path
    // every message send takes, and asking the receiver its class here cost a
    // lookup per send for an answer only these few need.
    // A guest method reached through -performSelector: answers with the value
    // it put in r0, not with an object made out of it.
    //
    // -performSelector: is declared to return id, so the marshalling below
    // turns whatever came back into a handle. That is right when the method
    // really does return an object and wrong for everything else: a guest's
    // own methods return scene codes, counts and flags through the same
    // register, and a handle made out of -1 is not -1. When the method does
    // return an object, the guest already had it as a handle before this
    // bridge unwrapped it, so handing that word straight back is right there
    // too -- the conversion is the only thing that was ever wrong.
    //
    // A guest can drive its whole scene graph through this: the manager sends
    // -run to the current scene and reads the answer to decide what follows.
    // Given a fresh handle every frame it never recognised the code that means
    // "this scene has finished", so it tore the scene down and built it again,
    // sixty times a second, forever.
    //
    // Calling the implementation directly is also the shorter path: the host's
    // -performSelector: would do nothing but turn round and call the same
    // trampoline this bridge installed.
    if ((cs.more & CachedSel::kLateCase) &&
        !super && !stret && types.size() >= 3 && types[2].is_selector &&
        (!strcmp(sel_name, "performSelector:") ||
         !strcmp(sel_name, "performSelector:withObject:") ||
         !strcmp(sel_name, "performSelector:withObject:withObject:"))) {
        SEL target = (SEL)reinterpret_cast<void*>(storage[2]);
        // The application's way out asked for by name, which is how a guest
        // reaches a private method its headers do not declare: the direct
        // send is the guest's session ending (see the arm for it), and this
        // one went on to the launcher's application and ended the launcher.
        // A guest's quit button can be exactly
        // [[UIApplication sharedApplication] performSelector:@selector(terminateWithSuccess)].
        if (embedded_ && target &&
            (!strcmp(sel_getName(target), "terminateWithSuccess") ||
             !strcmp(sel_getName(target), "_terminateWithStatus:")) &&
            classDescendsFrom(nativeClassOf(receiver), objc_getClass("UIApplication"))) {
            NSLog(@"ios32: the guest asked the application to -%s by -%s; the guest's "
                  @"session ends, not the launcher",
                  sel_getName(target), sel_name);
            ios32::noteGuestExited(0);
            result.error = std::string("the guest asked the application to ") + sel_getName(target);
            return result;
        }
        // The device's own setter by name, with the orientation where an object
        // would be: `performSelector:@selector(setOrientation:)
        // withObject:(id)UIInterfaceOrientationLandscapeRight`.
        if (embedded_ && target && types.size() >= 4 && !strcmp(sel_getName(target), "setOrientation:")) {
            bool set = false;
            {
                HostCall out(*this);
                set = setsTheDevice((void*)receiver, sel_getName(target), static_cast<int32_t>(cpu.r[3]));
            }
            if (set) {
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
        }
        uint32_t imp = 0;
        for (Class c = object_getClass(receiver); c && !imp;
             c = class_getSuperclass(c)) {
            auto it = guest_imps_.find({(const void*)c, (const void*)target});
            if (it != guest_imps_.end()) imp = it->second;
        }
        // Under IOS32_FFIWATCH, because this arm returns before the line that
        // names every other send and so is otherwise invisible: which method
        // was found, on which class, and the words it is about to be given.
        static const char* const perform_watch = getenv("IOS32_FFIWATCH");
        if (__builtin_expect(perform_watch != nullptr, 0)) {
            NSLog(@"ios32: ffi [%s(%p) %s] -> %s imp %#x args %#x %#x",
                  object_getClassName(receiver), (void*)receiver, sel_name,
                  target ? sel_getName(target) : "(null)", imp, cpu.r[3],
                  types.size() >= 5 ? memory_.read<uint32_t>(cpu.sp()) : 0u);
        }
        if (imp) {
            // The guest's own words, in the order its method expects them:
            // self and _cmd as it passed them, then the perform arguments.
            //
            // And the words the device's -performSelector: left behind in
            // the registers past them. It moves each argument down one
            // register and branches to objc_msgSend, touching nothing else:
            // after -performSelector:withObject: the callee's r3 still holds
            // the object, and after -performSelector: its r2 still holds the
            // selector. A guest can call a method of two arguments that way and
            // read its second from r3 -- the same object, by that accident --
            // and with a zero there the object was nil and the guest died
            // writing through it half a second after a tap.
            std::vector<uint32_t> core_args{cpu.r[0], cpu.r[2]};
            const size_t extra = types.size() - 3;
            if (extra == 0) {
                core_args.push_back(cpu.r[2]);
                core_args.push_back(cpu.r[3]);
            }
            if (extra >= 1) core_args.push_back(cpu.r[3]);
            if (extra == 1) core_args.push_back(cpu.r[3]);
            if (extra >= 2) core_args.push_back(memory_.read<uint32_t>(cpu.sp()));
            uint64_t out = 0;
            std::string why;
            if (!callGuest(imp, core_args, {}, &out, &why)) {
                result.error = std::string(sel_name) + ": " + why;
                return result;
            }
            ++messages_;
            returnToGuest(interpreter, static_cast<uint32_t>(out));
            result.handled = true;
            return result;
        }
    }
