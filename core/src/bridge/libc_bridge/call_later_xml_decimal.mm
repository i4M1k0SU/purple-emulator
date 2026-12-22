// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: the names that came later: libxml2's tree and HTML parser, NSDecimal, CFURL's character sets and the resolver.
    // NSDecimal's arithmetic. The struct is twenty bytes on both sides -- a
    // word of bitfields, then eight 16-bit digits -- and every one of these
    // takes it by pointer, so each is copied in, worked on by Foundation's own
    // and copied back out: the rounding and the errors are the real ones.
    if (sym == "_NSDecimalAdd" || sym == "_NSDecimalSubtract" || sym == "_NSDecimalMultiply" ||
        sym == "_NSDecimalDivide" || sym == "_NSDecimalPower" || sym == "_NSDecimalMultiplyByPowerOf10" ||
        sym == "_NSDecimalRound" || sym == "_NSDecimalNormalize" || sym == "_NSDecimalCompare" ||
        sym == "_NSDecimalCompact" || sym == "_NSDecimalCopy" || sym == "_NSDecimalString") {
        static_assert(sizeof(NSDecimal) == 20, "NSDecimal is the guest's twenty bytes");
        constexpr uint32_t kDec = sizeof(NSDecimal);
        auto load = [&](uint32_t at, NSDecimal* d) {
            if (!range(at, kDec)) return false;
            memcpy(d, memory.host(at), kDec);
            return true;
        };
        auto store = [&](uint32_t at, const NSDecimal& d) { memcpy(memory.host(at), &d, kDec); };
        const uint32_t first = a.next(), second = a.next();
        NSDecimal x{}, y{}, z{};
        if (sym == "_NSDecimalCompact") {
            if (!load(first, &x)) return bail("NSDecimalCompact");
            NSDecimalCompact(&x);
            store(first, x);
            return true;
        }
        if (sym == "_NSDecimalCopy") {
            if (!load(second, &x) || !range(first, kDec)) return bail("NSDecimalCopy");
            store(first, x);
            return true;
        }
        if (sym == "_NSDecimalString") {
            if (!load(first, &x)) return bail("NSDecimalString");
            NSString* text = NSDecimalString(&x, second ? (id)objc.objectFor(second) : nil);
            ret32(cpu, text ? objc.handleFor((void*)text) : 0);
            return true;
        }
        if (sym == "_NSDecimalCompare") {
            if (!load(first, &x) || !load(second, &y)) return bail("NSDecimalCompare");
            ret32(cpu, static_cast<uint32_t>(static_cast<int32_t>(NSDecimalCompare(&x, &y))));
            return true;
        }
        if (sym == "_NSDecimalNormalize") {
            const auto mode = static_cast<NSRoundingMode>(a.next());
            if (!load(first, &x) || !load(second, &y)) return bail("NSDecimalNormalize");
            const NSCalculationError e = NSDecimalNormalize(&x, &y, mode);
            store(first, x);
            store(second, y);
            ret32(cpu, static_cast<uint32_t>(e));
            return true;
        }
        // (result, number, n, mode) for the three that take a count; the
        // power of ten is a short, so its register is read as one.
        const bool counted = sym == "_NSDecimalPower" || sym == "_NSDecimalMultiplyByPowerOf10" ||
                             sym == "_NSDecimalRound";
        const uint32_t third = a.next();
        const auto mode = static_cast<NSRoundingMode>(a.next());
        if (!range(first, kDec) || !load(second, &x) || (!counted && !load(third, &y)))
            return bail(sym.c_str() + 1);
        NSCalculationError e = NSCalculationNoError;
        if (sym == "_NSDecimalRound") {
            NSDecimalRound(&z, &x, static_cast<int32_t>(third), mode);
        } else if (sym == "_NSDecimalPower") {
            e = NSDecimalPower(&z, &x, third, mode);
        } else if (sym == "_NSDecimalMultiplyByPowerOf10") {
            e = NSDecimalMultiplyByPowerOf10(&z, &x, static_cast<int16_t>(third), mode);
        } else if (sym == "_NSDecimalAdd") {
            e = NSDecimalAdd(&z, &x, &y, mode);
        } else if (sym == "_NSDecimalSubtract") {
            e = NSDecimalSubtract(&z, &x, &y, mode);
        } else if (sym == "_NSDecimalMultiply") {
            e = NSDecimalMultiply(&z, &x, &y, mode);
        } else {
            e = NSDecimalDivide(&z, &x, &y, mode);
        }
        store(first, z);
        ret32(cpu, static_cast<uint32_t>(e));
        return true;
    }
    // CoreFoundation's own names for the sets NSCharacterSet publishes as
    // URL...AllowedCharacterSet: the same objects, and a Get, so the guest
    // takes no reference.
    if (sym == "__CFURLComponentsGetURLFragmentAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLHostAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLPasswordAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLPathAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLQueryAllowedCharacterSet" ||
        sym == "__CFURLComponentsGetURLUserAllowedCharacterSet") {
        NSCharacterSet* set = sym == "__CFURLComponentsGetURLFragmentAllowedCharacterSet"
                                  ? NSCharacterSet.URLFragmentAllowedCharacterSet
                              : sym == "__CFURLComponentsGetURLHostAllowedCharacterSet"
                                  ? NSCharacterSet.URLHostAllowedCharacterSet
                              : sym == "__CFURLComponentsGetURLPasswordAllowedCharacterSet"
                                  ? NSCharacterSet.URLPasswordAllowedCharacterSet
                              : sym == "__CFURLComponentsGetURLPathAllowedCharacterSet"
                                  ? NSCharacterSet.URLPathAllowedCharacterSet
                              : sym == "__CFURLComponentsGetURLQueryAllowedCharacterSet"
                                  ? NSCharacterSet.URLQueryAllowedCharacterSet
                                  : NSCharacterSet.URLUserAllowedCharacterSet;
        ret32(cpu, objc.handleFor((void*)set));
        return true;
    }
    // A data symbol by name, which is how an app of this era weak-links a
    // constant: dlsym's answers, in dlsym's order -- the variable the guest's
    // own imports were bound to, a cell for a constant the bridge knows, the
    // guest's own exports -- whichever bundle is named, since every one of
    // those is the guest's view of the name.
    if (sym == "_CFBundleGetDataPointerForName") {
        a.next();
        auto name_obj = (NSString*)objc.objectFor(a.next());
        const std::string name = name_obj.UTF8String ?: "";
        uint32_t at = 0;
        if (!name.empty()) {
            at = objc.boundDataSymbolAddress(("_" + name).c_str());
            if (!at) at = objc.namedObjectCell(name.c_str());
            for (const auto& [img, slide] : interpreter.loaderRef().images()) {
                if (at) break;
                const ImageExport* e = img->exports();
                for (uint32_t i = 0; i < img->exportCount() && !at; ++i) {
                    const std::string_view x = img->str(e[i].sym_off);
                    if (x.size() > 1 && x[0] == '_' && x.substr(1) == name) at = e[i].addr + slide;
                }
            }
        }
        ret32(cpu, at);
        return true;
    }
    // ---- the resolver's message parsing, over the guest's own bytes
    //
    // An ns_msg is pointers into the message and the counts, which the
    // guest's ns_msg_count macro reads where it lies: so the guest's copy is
    // the record, written in its own layout -- _msg, _eom, the id, the flags,
    // four counts, four section pointers, the section, the record number and
    // the cursor, forty-eight bytes -- and turned back into the host's for
    // each call. An ns_rr is the name, two shorts, the TTL, the data length
    // and a pointer into the message: 1044 bytes here.
    if (sym == "_res_9_ns_initparse" || sym == "_res_9_ns_parserr" || sym == "_res_9_ns_get16" ||
        sym == "_res_9_ns_name_uncompress" || sym == "_res_9_search") {
        static void* resolv = dlopen("/usr/lib/libresolv.9.dylib", RTLD_LAZY);
        auto entry = [&](const char* name) { return resolv ? dlsym(resolv, name) : nullptr; };
        const uint8_t* base = memory.host(0);
        auto toGuest = [&](const u_char* p) { return p ? static_cast<uint32_t>(p - base) : 0u; };
        auto toHost = [&](uint32_t g) { return g ? static_cast<const u_char*>(memory.host(g)) : nullptr; };
        constexpr uint32_t kGuestNsMsg = 48;
        auto loadMsg = [&](uint32_t at, ns_msg* m) {
            *m = {};
            m->_msg = toHost(memory.read<uint32_t>(at));
            m->_eom = toHost(memory.read<uint32_t>(at + 4));
            m->_id = memory.read<uint16_t>(at + 8);
            m->_flags = memory.read<uint16_t>(at + 10);
            for (int i = 0; i < 4; ++i) m->_counts[i] = memory.read<uint16_t>(at + 12 + 2 * i);
            for (int i = 0; i < 4; ++i) m->_sections[i] = toHost(memory.read<uint32_t>(at + 20 + 4 * i));
            m->_sect = static_cast<ns_sect>(memory.read<int32_t>(at + 36));
            m->_rrnum = memory.read<int32_t>(at + 40);
            m->_msg_ptr = toHost(memory.read<uint32_t>(at + 44));
        };
        auto storeMsg = [&](uint32_t at, const ns_msg& m) {
            memory.write<uint32_t>(at, toGuest(m._msg));
            memory.write<uint32_t>(at + 4, toGuest(m._eom));
            memory.write<uint16_t>(at + 8, m._id);
            memory.write<uint16_t>(at + 10, m._flags);
            for (int i = 0; i < 4; ++i) memory.write<uint16_t>(at + 12 + 2 * i, m._counts[i]);
            for (int i = 0; i < 4; ++i) memory.write<uint32_t>(at + 20 + 4 * i, toGuest(m._sections[i]));
            memory.write<int32_t>(at + 36, m._sect);
            memory.write<int32_t>(at + 40, m._rrnum);
            memory.write<uint32_t>(at + 44, toGuest(m._msg_ptr));
        };
        if (sym == "_res_9_ns_get16") {
            const uint32_t at = a.next();
            ret32(cpu, range(at, 2) ? (uint32_t(memory.read<uint8_t>(at)) << 8) | memory.read<uint8_t>(at + 1) : 0);
            return true;
        }
        if (sym == "_res_9_ns_initparse") {
            auto fn = (int (*)(const u_char*, int, ns_msg*))entry("res_9_ns_initparse");
            const uint32_t msg = a.next();
            const int32_t len = static_cast<int32_t>(a.next());
            const uint32_t out = a.next();
            if (len < 0 || !range(msg, static_cast<uint32_t>(len)) || !range(out, kGuestNsMsg) || !fn)
                return failWith(EMSGSIZE, UINT32_MAX);
            ns_msg m;
            if (fn(toHost(msg), len, &m) != 0) return failWith(errno ? errno : EMSGSIZE, UINT32_MAX);
            storeMsg(out, m);
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_res_9_ns_parserr") {
            auto fn = (int (*)(ns_msg*, ns_sect, int, ns_rr*))entry("res_9_ns_parserr");
            const uint32_t handle = a.next();
            const int32_t section = static_cast<int32_t>(a.next()), rrnum = static_cast<int32_t>(a.next());
            const uint32_t out = a.next();
            constexpr uint32_t kGuestNsRr = 1044;
            if (!range(handle, kGuestNsMsg) || !range(out, kGuestNsRr) || !fn) return failWith(EINVAL, UINT32_MAX);
            ns_msg m;
            loadMsg(handle, &m);
            ns_rr rr;
            if (fn(&m, static_cast<ns_sect>(section), rrnum, &rr) != 0) return failWith(errno ? errno : ENODEV, UINT32_MAX);
            storeMsg(handle, m);
            memory.writeBytes(out, rr.name, sizeof rr.name);
            memory.write<uint16_t>(out + 1026, rr.type);
            memory.write<uint16_t>(out + 1028, rr.rr_class);
            memory.write<uint32_t>(out + 1032, rr.ttl);
            memory.write<uint16_t>(out + 1036, rr.rdlength);
            memory.write<uint32_t>(out + 1040, toGuest(rr.rdata));
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_res_9_ns_name_uncompress") {
            auto fn = (int (*)(const u_char*, const u_char*, const u_char*, char*, size_t))
                entry("res_9_ns_name_uncompress");
            const uint32_t msg = a.next(), eom = a.next(), src = a.next(), dst = a.next(), size = a.next();
            if (!fn || eom < msg || !range(msg, eom - msg) || src < msg || src > eom || !range(dst, size))
                return failWith(EMSGSIZE, UINT32_MAX);
            const int n = fn(toHost(msg), toHost(eom), toHost(src), reinterpret_cast<char*>(memory.host(dst)), size);
            if (n < 0) return failWith(EMSGSIZE, UINT32_MAX);
            ret32(cpu, static_cast<uint32_t>(n));
            return true;
        }
        // (state, name, class, type, answer, length): the guest's state is
        // not read, as res_9_getservers does not; the host's own default is.
        auto ninit = (int (*)(res_state))entry("res_9_ninit");
        auto search = (int (*)(res_state, const char*, int, int, u_char*, int))entry("res_9_nsearch");
        auto ndestroy = (void (*)(res_state))entry("res_9_ndestroy");
        a.next();
        const std::string name = gstr(a.next());
        const int32_t klass = static_cast<int32_t>(a.next()), type = static_cast<int32_t>(a.next());
        const uint32_t answer = a.next();
        const int32_t len = static_cast<int32_t>(a.next());
        if (!ninit || !search || len <= 0 || !range(answer, static_cast<uint32_t>(len))) return failWith(EINVAL, UINT32_MAX);
        struct __res_state state;
        memset(&state, 0, sizeof state);
        if (ninit(&state) != 0) return failWith(ENETDOWN, UINT32_MAX);
        const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
        const int n = search(&state, name.c_str(), klass, type, memory.host(answer), len);
        objc.regainGuestTurn(lent);
        if (ndestroy) ndestroy(&state);
        ret32(cpu, static_cast<uint32_t>(n));
        return true;
    }
    // ---- libxml2's tree and XPath, over the mirror built in xmlFill
    auto xhost = [&](uint32_t g) -> const void* {
        auto it = xml_to_host_.find(g);
        return it == xml_to_host_.end() ? nullptr : it->second;
    };
    auto xnode = [&](uint32_t g) { return const_cast<xmlNode*>(static_cast<const xmlNode*>(xhost(g))); };
    // A string the caller frees with xmlFree, which is the guest's free.
    auto xmlOwned = [&](xmlChar* text) -> uint32_t {
        if (!text) return 0;
        const size_t n = strlen(reinterpret_cast<const char*>(text));
        const uint32_t at = heap_.alloc(static_cast<uint32_t>(n) + 1);
        if (at) memcpy(memory.host(at), text, n + 1);
        xmlFree(text);
        return at;
    };
    auto xmlMirrorDoc = [&](xmlDocPtr doc) -> uint32_t {
        if (!doc) return 0;
        xmlFillTree(doc);
        return xmlGuestOf(doc, XmlKind::Doc);
    };
    if (sym == "_xmlReadMemory" || sym == "_htmlReadDoc" || sym == "_xmlReadDoc" || sym == "_htmlReadMemory") {
        const bool from_memory = sym == "_xmlReadMemory" || sym == "_htmlReadMemory";
        const uint32_t buf = a.next();
        const int32_t size = from_memory ? static_cast<int32_t>(a.next()) : 0;
        const uint32_t url = a.next(), encoding = a.next(), options = a.next();
        const std::string url_s = url ? gstr(url) : std::string(), enc_s = encoding ? gstr(encoding) : std::string();
        std::string text;
        if (from_memory) {
            if (size < 0 || !range(buf, static_cast<uint32_t>(size))) return bail(sym.c_str());
            text.assign(reinterpret_cast<const char*>(memory.host(buf)), static_cast<size_t>(size));
        } else {
            text = guestText(memory, buf, 64u << 20);
        }
        const char* u = url ? url_s.c_str() : nullptr;
        const char* e = encoding ? enc_s.c_str() : nullptr;
        xmlDocPtr doc = nullptr;
        if (sym == "_xmlReadMemory") doc = xmlReadMemory(text.data(), static_cast<int>(text.size()), u, e, options);
        else if (sym == "_htmlReadMemory") doc = htmlReadMemory(text.data(), static_cast<int>(text.size()), u, e, options);
        else if (sym == "_htmlReadDoc") doc = htmlReadDoc(reinterpret_cast<const xmlChar*>(text.c_str()), u, e, options);
        else doc = xmlReadDoc(reinterpret_cast<const xmlChar*>(text.c_str()), u, e, options);
        ret32(cpu, xmlMirrorDoc(doc));
        return true;
    }
    if (sym == "_xmlFreeDoc") {
        const uint32_t g = a.next();
        auto doc = (xmlDocPtr)xhost(g);
        if (doc && xmlKindOfNode(reinterpret_cast<xmlNode*>(doc)) == XmlKind::Doc) {
            xmlForgetDocument(doc);
            xmlFreeDoc(doc);
        }
        return true;
    }
    if (sym == "_xmlDocGetRootElement") {
        auto doc = (xmlDocPtr)xhost(a.next());
        xmlNodePtr root = doc ? xmlDocGetRootElement(doc) : nullptr;
        ret32(cpu, root ? xmlGuestOf(root, XmlKind::Node) : 0);
        return true;
    }
    if (sym == "_xmlNodeGetContent" || sym == "_xmlNodeIsText") {
        xmlNodePtr n = xnode(a.next());
        if (sym == "_xmlNodeIsText") ret32(cpu, n && xmlNodeIsText(n) ? 1 : 0);
        else ret32(cpu, n ? xmlOwned(xmlNodeGetContent(n)) : 0);
        return true;
    }
    if (sym == "_xmlNodeListGetString") {
        auto doc = (xmlDocPtr)xhost(a.next());
        xmlNodePtr list = xnode(a.next());
        const int in_line = static_cast<int32_t>(a.next());
        ret32(cpu, list ? xmlOwned(xmlNodeListGetString(doc, list, in_line)) : 0);
        return true;
    }
    if (sym == "_xmlGetProp" || sym == "_xmlGetNsProp") {
        xmlNodePtr n = xnode(a.next());
        const std::string name = gstr(a.next());
        const uint32_t ns_at = sym == "_xmlGetNsProp" ? a.next() : 0;
        const std::string ns = ns_at ? gstr(ns_at) : std::string();
        xmlChar* v = nullptr;
        if (n && sym == "_xmlGetProp") v = xmlGetProp(n, BAD_CAST name.c_str());
        else if (n) v = xmlGetNsProp(n, BAD_CAST name.c_str(), ns_at ? BAD_CAST ns.c_str() : nullptr);
        ret32(cpu, xmlOwned(v));
        return true;
    }
    if (sym == "_xmlSetProp") {
        xmlNodePtr n = xnode(a.next());
        const std::string name = gstr(a.next());
        const uint32_t value_at = a.next();
        const std::string value = value_at ? gstr(value_at) : std::string();
        xmlAttrPtr made = n ? xmlSetProp(n, BAD_CAST name.c_str(), value_at ? BAD_CAST value.c_str() : nullptr) : nullptr;
        if (n) xmlFillTree(n);
        ret32(cpu, made ? xmlGuestOf(made, XmlKind::Attr) : 0);
        return true;
    }
    if (sym == "_xmlNewNode") {
        auto ns = (xmlNsPtr)xhost(a.next());
        const std::string name = gstr(a.next());
        xmlNodePtr made = xmlNewNode(ns, BAD_CAST name.c_str());
        if (made) xmlFillTree(made);
        ret32(cpu, made ? xmlGuestOf(made, XmlKind::Node) : 0);
        return true;
    }
    if (sym == "_xmlAddChild" || sym == "_xmlAddPrevSibling" || sym == "_xmlAddNextSibling" ||
        sym == "_xmlAddSibling") {
        // The tree changes around both nodes, and the node handed in may be
        // merged into a neighbouring text node and freed, so the answer is
        // whatever libxml2 says now holds it, and the parent is written again.
        xmlNodePtr first = xnode(a.next());
        xmlNodePtr second = xnode(a.next());
        if (!first || !second) { ret32(cpu, 0); return true; }
        xmlNodePtr got = sym == "_xmlAddChild" ? xmlAddChild(first, second)
                         : sym == "_xmlAddPrevSibling" ? xmlAddPrevSibling(first, second)
                         : sym == "_xmlAddNextSibling" ? xmlAddNextSibling(first, second)
                                                       : xmlAddSibling(first, second);
        if (got && got != second) {
            if (auto it = xml_to_guest_.find(second); it != xml_to_guest_.end()) {
                xml_to_host_.erase(it->second);
                xml_to_guest_.erase(it);
            }
        }
        xmlNodePtr top = sym == "_xmlAddChild" ? first : (first->parent ? first->parent : first);
        xmlFillTree(top);
        ret32(cpu, got ? xmlGuestOf(got, xmlKindOfNode(got)) : 0);
        return true;
    }
    if (sym == "_xmlUnlinkNode") {
        xmlNodePtr n = xnode(a.next());
        if (!n) return true;
        xmlNodePtr parent = n->parent;
        xmlNodePtr prev = n->prev, next = n->next;
        xmlUnlinkNode(n);
        if (parent) xmlFill(parent, xmlKindOfNode(parent));
        if (prev) xmlFill(prev, xmlKindOfNode(prev));
        if (next) xmlFill(next, xmlKindOfNode(next));
        xmlFill(n, xmlKindOfNode(n));
        return true;
    }
    if (sym == "_xmlCopyNode") {
        xmlNodePtr n = xnode(a.next());
        const int extended = static_cast<int32_t>(a.next());
        xmlNodePtr made = n ? xmlCopyNode(n, extended) : nullptr;
        if (made) xmlFillTree(made);
        ret32(cpu, made ? xmlGuestOf(made, XmlKind::Node) : 0);
        return true;
    }
    if (sym == "_xmlSearchNsByHref") {
        auto doc = (xmlDocPtr)xhost(a.next());
        xmlNodePtr n = xnode(a.next());
        const std::string href = gstr(a.next());
        xmlNsPtr ns = n ? xmlSearchNsByHref(doc, n, BAD_CAST href.c_str()) : nullptr;
        if (ns) xmlFill(ns, XmlKind::Ns);
        ret32(cpu, ns ? xmlGuestOf(ns, XmlKind::Ns) : 0);
        return true;
    }
    if (sym == "_xmlGetNsList") {
        // A null-terminated array the caller frees with xmlFree.
        auto doc = (xmlDocPtr)xhost(a.next());
        xmlNodePtr n = xnode(a.next());
        xmlNsPtr* list = n ? xmlGetNsList(doc, n) : nullptr;
        uint32_t count = 0;
        while (list && list[count]) ++count;
        const uint32_t out = list ? heap_.alloc(4 * (count + 1)) : 0;
        for (uint32_t i = 0; out && i < count; ++i) {
            xmlFill(list[i], XmlKind::Ns);
            memory.write<uint32_t>(out + 4 * i, xmlGuestOf(list[i], XmlKind::Ns));
        }
        if (out) memory.write<uint32_t>(out + 4 * count, 0);
        if (list) xmlFree(list);
        ret32(cpu, out);
        return true;
    }
    if (sym == "_xmlXPathNewContext") {
        auto doc = (xmlDocPtr)xhost(a.next());
        xmlXPathContextPtr ctx = doc ? xmlXPathNewContext(doc) : nullptr;
        ret32(cpu, ctx ? objc.opaqueHandle(ctx) : 0);
        return true;
    }
    if (sym == "_xmlXPathFreeContext") {
        if (auto ctx = (xmlXPathContextPtr)objc.opaqueFor(a.next())) xmlXPathFreeContext(ctx);
        return true;
    }
    if (sym == "_xmlXPathRegisterNs") {
        auto ctx = (xmlXPathContextPtr)objc.opaqueFor(a.next());
        const std::string prefix = gstr(a.next());
        const uint32_t uri_at = a.next();
        const std::string uri = uri_at ? gstr(uri_at) : std::string();
        ret32(cpu, static_cast<uint32_t>(ctx ? xmlXPathRegisterNs(ctx, BAD_CAST prefix.c_str(),
                                                                  uri_at ? BAD_CAST uri.c_str() : nullptr)
                                             : -1));
        return true;
    }
    if (sym == "_xmlXPathEvalExpression" || sym == "_xmlXPathEval") {
        // The result in the guest's layout: the type, a node set, a boolean,
        // the number at twelve -- a double is four-aligned here -- and the
        // string; the node set a count, a capacity and the guest's array of
        // the mirrors of its nodes.
        const std::string expr = gstr(a.next());
        auto ctx = (xmlXPathContextPtr)objc.opaqueFor(a.next());
        xmlXPathObjectPtr obj = ctx ? xmlXPathEvalExpression(BAD_CAST expr.c_str(), ctx) : nullptr;
        if (!obj) { ret32(cpu, 0); return true; }
        const uint32_t g = heap_.alloc(40);
        if (!g) { xmlXPathFreeObject(obj); ret32(cpu, 0); return true; }
        std::vector<uint32_t>& blocks = xml_xpath_blocks_[g];
        blocks.push_back(g);
        memset(memory.host(g), 0, 40);
        memory.write<uint32_t>(g, static_cast<uint32_t>(obj->type));
        if (xmlNodeSetPtr set = obj->nodesetval) {
            const uint32_t gs = heap_.alloc(12);
            const uint32_t n = static_cast<uint32_t>(std::max(set->nodeNr, 0));
            const uint32_t tab = n ? heap_.alloc(4 * n) : 0;
            if (gs) {
                blocks.push_back(gs);
                if (tab) blocks.push_back(tab);
                memory.write<int32_t>(gs, tab || !n ? static_cast<int32_t>(n) : 0);
                memory.write<int32_t>(gs + 4, tab || !n ? static_cast<int32_t>(n) : 0);
                memory.write<uint32_t>(gs + 8, tab);
                for (uint32_t i = 0; tab && i < n; ++i) {
                    xmlNodePtr x = set->nodeTab[i];
                    const XmlKind k = xmlKindOfNode(x);
                    // A namespace in a result is libxml2's own copy, made for
                    // the result and freed with it: mirrored, and forgotten
                    // again when the result goes.
                    xmlFill(x, k);
                    memory.write<uint32_t>(tab + 4 * i, xmlGuestOf(x, k));
                }
                memory.write<uint32_t>(g + 4, gs);
            }
        }
        memory.write<int32_t>(g + 8, obj->boolval);
        memory.write<double>(g + 12, obj->floatval);
        if (obj->stringval) {
            const size_t len = strlen(reinterpret_cast<const char*>(obj->stringval));
            if (const uint32_t str = heap_.alloc(static_cast<uint32_t>(len) + 1)) {
                memcpy(memory.host(str), obj->stringval, len + 1);
                blocks.push_back(str);
                memory.write<uint32_t>(g + 20, str);
            }
        }
        xml_xpath_objects_[g] = obj;
        ret32(cpu, g);
        return true;
    }
    if (sym == "_xmlXPathFreeObject") {
        const uint32_t g = a.next();
        auto it = xml_xpath_objects_.find(g);
        if (it == xml_xpath_objects_.end()) return true;
        auto* obj = static_cast<xmlXPathObjectPtr>(it->second);
        if (obj->nodesetval)
            for (int i = 0; i < obj->nodesetval->nodeNr; ++i) {
                xmlNodePtr x = obj->nodesetval->nodeTab[i];
                if (x && x->type == XML_NAMESPACE_DECL)
                    if (auto m = xml_to_guest_.find(x); m != xml_to_guest_.end()) {
                        xml_to_host_.erase(m->second);
                        xml_to_guest_.erase(m);
                    }
            }
        xmlXPathFreeObject(obj);
        for (uint32_t b : xml_xpath_blocks_[g]) heap_.free(b);
        xml_xpath_blocks_.erase(g);
        xml_xpath_objects_.erase(it);
        return true;
    }
    // ---- the reader's other ways in and its remaining questions
    if (sym == "_xmlReaderForDoc" || sym == "_xmlReaderForFile" || sym == "_xmlReaderForIO") {
        xmlTextReaderPtr reader = nullptr;
        std::string kept;
        if (sym == "_xmlReaderForIO") {
            // (read, close, context, URL, encoding, options): reads are the
            // guest's callback into a block of its heap, copied across.
            const uint32_t rd = a.next(), cl = a.next(), ctx = a.next();
            const uint32_t url = a.next(), encoding = a.next(), options = a.next();
            const std::string url_s = url ? gstr(url) : std::string(), enc_s = encoding ? gstr(encoding) : std::string();
            xml_guest_io_.push_back({this, &objc, rd, cl, ctx});
            XmlGuestIo* io = &xml_guest_io_.back();
            reader = xmlReaderForIO(
                [](void* c, char* buf, int len) -> int {
                    auto* io = static_cast<XmlGuestIo*>(c);
                    if (!io->first || len <= 0) return -1;
                    const uint32_t g = io->self->heap_.alloc(static_cast<uint32_t>(len));
                    if (!g) return -1;
                    uint64_t n = 0;
                    std::string why;
                    const bool ok = io->objc->callGuestPointer(io->first, {io->context, g, static_cast<uint32_t>(len)},
                                                        {}, &n, &why);
                    const int32_t got = ok ? static_cast<int32_t>(static_cast<uint32_t>(n)) : -1;
                    if (got > 0) memcpy(buf, io->self->heap_.memory()->host(g), static_cast<size_t>(std::min(got, len)));
                    io->self->heap_.free(g);
                    return got > len ? len : got;
                },
                [](void* c) -> int {
                    auto* io = static_cast<XmlGuestIo*>(c);
                    if (!io->second) return 0;
                    uint64_t n = 0;
                    std::string why;
                    io->objc->callGuestPointer(io->second, {io->context}, {}, &n, &why);
                    return static_cast<int32_t>(static_cast<uint32_t>(n));
                },
                io, url ? url_s.c_str() : nullptr, encoding ? enc_s.c_str() : nullptr, static_cast<int>(options));
        } else if (sym == "_xmlReaderForFile") {
            std::string path = gstr(a.next());
            const uint32_t encoding = a.next(), options = a.next();
            const std::string enc_s = encoding ? gstr(encoding) : std::string();
            if (std::string sys; guestSystemPath(path, &sys)) path = sys;
            reader = xmlReaderForFile(path.c_str(), encoding ? enc_s.c_str() : nullptr, static_cast<int>(options));
        } else {
            kept = guestText(memory, a.next(), 64u << 20);
            const uint32_t url = a.next(), encoding = a.next(), options = a.next();
            const std::string url_s = url ? gstr(url) : std::string(), enc_s = encoding ? gstr(encoding) : std::string();
            reader = xmlReaderForMemory(kept.data(), static_cast<int>(kept.size()), url ? url_s.c_str() : nullptr,
                                        encoding ? enc_s.c_str() : nullptr, static_cast<int>(options));
            if (reader) xml_reader_buffers_[reader] = std::move(kept);
        }
        ret32(cpu, reader ? objc.opaqueHandle(reader) : 0);
        return true;
    }
    if (sym == "_xmlTextReaderMoveToElement" || sym == "_xmlTextReaderMoveToFirstAttribute" ||
        sym == "_xmlTextReaderMoveToNextAttribute" || sym == "_xmlTextReaderGetParserLineNumber" ||
        sym == "_xmlTextReaderByteConsumed") {
        auto reader = (xmlTextReaderPtr)objc.opaqueFor(a.next());
        long v = -1;
        if (reader) {
            if (sym == "_xmlTextReaderMoveToElement") v = xmlTextReaderMoveToElement(reader);
            else if (sym == "_xmlTextReaderMoveToFirstAttribute") v = xmlTextReaderMoveToFirstAttribute(reader);
            else if (sym == "_xmlTextReaderMoveToNextAttribute") v = xmlTextReaderMoveToNextAttribute(reader);
            else if (sym == "_xmlTextReaderGetParserLineNumber") v = xmlTextReaderGetParserLineNumber(reader);
            else v = xmlTextReaderByteConsumed(reader);
        }
        ret32(cpu, static_cast<uint32_t>(v));
        return true;
    }
    if (sym == "_xmlTextReaderSetParserProp") {
        auto reader = (xmlTextReaderPtr)objc.opaqueFor(a.next());
        const int prop = static_cast<int32_t>(a.next()), value = static_cast<int32_t>(a.next());
        ret32(cpu, static_cast<uint32_t>(reader ? xmlTextReaderSetParserProp(reader, prop, value) : -1));
        return true;
    }
    if (sym == "_xmlTextReaderConstLocalName" || sym == "_xmlTextReaderConstNamespaceUri" ||
        sym == "_xmlTextReaderConstString" || sym == "_xmlTextReaderGetAttribute" ||
        sym == "_xmlTextReaderLookupNamespace") {
        // The Const answers into a buffer kept per reader and call, as
        // ConstName's is; the other two are the caller's to xmlFree.
        const uint32_t reader_handle = a.next();
        auto reader = (xmlTextReaderPtr)objc.opaqueFor(reader_handle);
        const bool owned = sym == "_xmlTextReaderGetAttribute" || sym == "_xmlTextReaderLookupNamespace";
        const uint32_t arg_at = sym == "_xmlTextReaderConstLocalName" || sym == "_xmlTextReaderConstNamespaceUri" ? 0 : a.next();
        const std::string arg = arg_at ? gstr(arg_at) : std::string();
        const xmlChar* borrowed = nullptr;
        xmlChar* answer = nullptr;
        if (reader) {
            if (sym == "_xmlTextReaderConstLocalName") borrowed = xmlTextReaderConstLocalName(reader);
            else if (sym == "_xmlTextReaderConstNamespaceUri") borrowed = xmlTextReaderConstNamespaceUri(reader);
            else if (sym == "_xmlTextReaderConstString") borrowed = xmlTextReaderConstString(reader, BAD_CAST arg.c_str());
            else if (sym == "_xmlTextReaderGetAttribute") answer = xmlTextReaderGetAttribute(reader, BAD_CAST arg.c_str());
            else answer = xmlTextReaderLookupNamespace(reader, arg_at ? BAD_CAST arg.c_str() : nullptr);
        }
        if (owned) {
            uint32_t at = 0;
            if (answer) {
                const size_t n = strlen(reinterpret_cast<const char*>(answer));
                if ((at = heap_.alloc(static_cast<uint32_t>(n) + 1))) memcpy(memory.host(at), answer, n + 1);
                xmlFree(answer);
            }
            ret32(cpu, at);
            return true;
        }
        uint32_t at = 0;
        if (borrowed) {
            const size_t n = strlen(reinterpret_cast<const char*>(borrowed));
            const uint32_t slot = sym == "_xmlTextReaderConstLocalName" ? 0 : sym == "_xmlTextReaderConstNamespaceUri" ? 1 : 2;
            auto& k = xml_reader_more_strings_[(static_cast<uint64_t>(reader_handle) << 3) | slot];
            if (k.room < n + 1) {
                if (k.at) heap_.free(k.at);
                k.at = heap_.alloc(static_cast<uint32_t>(n) + 1);
                k.room = k.at ? static_cast<uint32_t>(n) + 1 : 0;
            }
            at = k.at;
            if (at) memcpy(memory.host(at), borrowed, n + 1);
        }
        ret32(cpu, at);
        return true;
    }
    if (sym == "_xmlTextReaderSetErrorHandler") {
        // (reader, handler, arg): the handler is guest code, called from
        // inside the guest's Read with the message in a guest copy.
        auto reader = (xmlTextReaderPtr)objc.opaqueFor(a.next());
        const uint32_t fn = a.next(), arg = a.next();
        if (!reader) return true;
        if (!fn) {
            xmlTextReaderSetErrorHandler(reader, nullptr, nullptr);
            return true;
        }
        xml_guest_io_.push_back({this, &objc, fn, 0, arg});
        xmlTextReaderSetErrorHandler(
            reader,
            [](void* c, const char* msg, xmlParserSeverities severity, xmlTextReaderLocatorPtr) {
                auto* io = static_cast<XmlGuestIo*>(c);
                const size_t n = msg ? strlen(msg) + 1 : 1;
                const uint32_t g = io->self->heap_.alloc(static_cast<uint32_t>(n));
                if (!g) return;
                memcpy(io->self->heap_.memory()->host(g), msg ? msg : "", n);
                std::string why;
                io->objc->callGuestPointer(io->first, {io->context, g, static_cast<uint32_t>(severity), 0}, {}, nullptr, &why);
                io->self->heap_.free(g);
            },
            &xml_guest_io_.back());
        return true;
    }
    // ---- the push parser, with the guest's SAX table entered from libxml2
    //
    // libxml2 hands each callback the user data it was given, which is this
    // side's record of the parser: the guest's table says which guest function
    // to enter, and what that function is handed first is the guest's own
    // user data -- or, as libxml2 does when there is none, the context. The
    // strings and arrays a callback is given go across as guest copies that
    // live for the one call. With no table the parser builds a document, and
    // the guest finds it where it would look: the context's myDoc.
    //
    // The guest's context is the four words a caller reads after a chunk:
    // the table, the user data, myDoc and wellFormed.
    if (sym == "_xmlCreatePushParserCtxt" || sym == "_xmlParseChunk" || sym == "_xmlFreeParserCtxt") {
        auto pushFor = [&](uint32_t g) -> XmlPush* {
            for (XmlPush* p : xml_pushes_)
                if (p && p->guest_ctxt == g) return p;
            return nullptr;
        };
        auto publish = [&](XmlPush* p, bool finished) {
            auto* ctxt = static_cast<xmlParserCtxtPtr>(p->ctxt);
            memory.write<uint32_t>(p->guest_ctxt + 8,
                                finished && ctxt->myDoc ? (xmlFillTree(ctxt->myDoc), xmlGuestOf(ctxt->myDoc, XmlKind::Doc))
                                                        : 0);
            memory.write<int32_t>(p->guest_ctxt + 12, ctxt->wellFormed);
        };
        if (sym == "_xmlFreeParserCtxt") {
            XmlPush* p = pushFor(a.next());
            if (!p) return true;
            xmlFreeParserCtxt(static_cast<xmlParserCtxtPtr>(p->ctxt));
            for (XmlPush*& q : xml_pushes_)
                if (q == p) q = nullptr;
            heap_.free(p->guest_ctxt);
            delete p;
            return true;
        }
        if (sym == "_xmlParseChunk") {
            XmlPush* p = pushFor(a.next());
            const uint32_t chunk = a.next();
            const int32_t size = static_cast<int32_t>(a.next());
            const int terminate = static_cast<int32_t>(a.next());
            if (!p || size < 0 || (size && !range(chunk, static_cast<uint32_t>(size)))) {
                ret32(cpu, static_cast<uint32_t>(XML_ERR_INTERNAL_ERROR));
                return true;
            }
            const int rc = xmlParseChunk(static_cast<xmlParserCtxtPtr>(p->ctxt),
                                         size ? reinterpret_cast<const char*>(memory.host(chunk)) : nullptr, size, terminate);
            publish(p, terminate != 0);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        const uint32_t sax_at = a.next(), user = a.next(), chunk = a.next();
        const int32_t size = static_cast<int32_t>(a.next());
        const uint32_t file = a.next();
        const std::string file_s = file ? gstr(file) : std::string();
        if (size < 0 || (size && !range(chunk, static_cast<uint32_t>(size)))) { ret32(cpu, 0); return true; }
        auto* p = new XmlPush;
        p->self = this;
        p->objc = &objc;
        const bool has_sax = sax_at && range(sax_at, 128);
        if (has_sax) for (uint32_t k = 0; k < 32; ++k) p->sax[k] = memory.read<uint32_t>(sax_at + 4 * k);
        p->guest_ctxt = heap_.alloc(16);
        if (!p->guest_ctxt) { delete p; ret32(cpu, 0); return true; }
        memset(memory.host(p->guest_ctxt), 0, 16);
        memory.write<uint32_t>(p->guest_ctxt, sax_at);
        memory.write<uint32_t>(p->guest_ctxt + 4, user);
        p->user = user ? user : p->guest_ctxt;
        // A copy of a C string into the guest heap, and the call; each
        // callback frees what it made once the guest is done.
        struct Call {
            XmlPush* p;
            std::vector<uint32_t> made;
            uint32_t str(const xmlChar* t, int len = -1) {
                if (!t) return 0;
                const size_t n = len < 0 ? strlen(reinterpret_cast<const char*>(t)) : static_cast<size_t>(len);
                const uint32_t g = p->self->heap_.alloc(static_cast<uint32_t>(n) + 1);
                if (!g) return 0;
                uint8_t* h = p->self->heap_.memory()->host(g);
                memcpy(h, t, n);
                h[n] = 0;
                made.push_back(g);
                return g;
            }
            uint32_t words(const std::vector<uint32_t>& v) {
                const uint32_t g = p->self->heap_.alloc(static_cast<uint32_t>(4 * v.size() + 4));
                if (!g) return 0;
                for (size_t i = 0; i < v.size(); ++i) p->self->heap_.memory()->write<uint32_t>(g + 4 * static_cast<uint32_t>(i), v[i]);
                p->self->heap_.memory()->write<uint32_t>(g + 4 * static_cast<uint32_t>(v.size()), 0);
                made.push_back(g);
                return g;
            }
            void enter(int slot, std::vector<uint32_t> args) {
                const uint32_t fn = p->sax[slot];
                if (fn) {
                    args.insert(args.begin(), p->user);
                    std::string why;
                    if (!p->objc->callGuestPointer(fn, args, {}, nullptr, &why))
                        NSLog(@"ios32: a SAX callback (slot %d) did not run: %s", slot, why.c_str());
                }
                for (uint32_t g : made) p->self->heap_.free(g);
            }
        };
        xmlSAXHandler h{};
        if (has_sax) {
            auto* q = p;
            (void)q;
            if (p->sax[12]) h.startDocument = [](void* c) { Call{static_cast<XmlPush*>(c)}.enter(12, {}); };
            if (p->sax[13]) h.endDocument = [](void* c) { Call{static_cast<XmlPush*>(c)}.enter(13, {}); };
            if (p->sax[14])
                h.startElement = [](void* c, const xmlChar* name, const xmlChar** atts) {
                    Call k{static_cast<XmlPush*>(c)};
                    std::vector<uint32_t> list;
                    for (int i = 0; atts && atts[i]; ++i) list.push_back(k.str(atts[i]));
                    k.enter(14, {k.str(name), atts ? k.words(list) : 0});
                };
            if (p->sax[15]) h.endElement = [](void* c, const xmlChar* name) { Call k{static_cast<XmlPush*>(c)}; k.enter(15, {k.str(name)}); };
            if (p->sax[17])
                h.characters = [](void* c, const xmlChar* ch, int len) {
                    Call k{static_cast<XmlPush*>(c)};
                    k.enter(17, {k.str(ch, len), static_cast<uint32_t>(len)});
                };
            if (p->sax[18])
                h.ignorableWhitespace = [](void* c, const xmlChar* ch, int len) {
                    Call k{static_cast<XmlPush*>(c)};
                    k.enter(18, {k.str(ch, len), static_cast<uint32_t>(len)});
                };
            if (p->sax[19])
                h.processingInstruction = [](void* c, const xmlChar* target, const xmlChar* data) {
                    Call k{static_cast<XmlPush*>(c)};
                    k.enter(19, {k.str(target), k.str(data)});
                };
            if (p->sax[20]) h.comment = [](void* c, const xmlChar* v) { Call k{static_cast<XmlPush*>(c)}; k.enter(20, {k.str(v)}); };
            // The message callbacks are variadic: the message is formatted
            // here and handed on behind a "%s", which says the same thing.
            if (p->sax[21]) h.warning = xmlSaxWarning;
            if (p->sax[22]) h.error = xmlSaxError;
            if (p->sax[23]) h.fatalError = xmlSaxFatalError;
            if (p->sax[25])
                h.cdataBlock = [](void* c, const xmlChar* ch, int len) {
                    Call k{static_cast<XmlPush*>(c)};
                    k.enter(25, {k.str(ch, len), static_cast<uint32_t>(len)});
                };
            // SAX2: the namespaced forms, whose attributes are five pointers
            // each -- the value two of them, its start and its end inside
            // libxml2's buffer -- so each value is copied and its two
            // pointers are into the copy.
            h.initialized = p->sax[27] == XML_SAX2_MAGIC ? XML_SAX2_MAGIC : 1;
            if (p->sax[29])
                h.startElementNs = [](void* c, const xmlChar* local, const xmlChar* prefix, const xmlChar* uri, int nns,
                                      const xmlChar** nss, int nattr, int ndef, const xmlChar** attrs) {
                    Call k{static_cast<XmlPush*>(c)};
                    std::vector<uint32_t> ns, at;
                    for (int i = 0; i < 2 * nns; ++i) ns.push_back(k.str(nss[i]));
                    for (int i = 0; i < nattr; ++i) {
                        at.push_back(k.str(attrs[5 * i]));
                        at.push_back(k.str(attrs[5 * i + 1]));
                        at.push_back(k.str(attrs[5 * i + 2]));
                        const int len = static_cast<int>(attrs[5 * i + 4] - attrs[5 * i + 3]);
                        const uint32_t v = k.str(attrs[5 * i + 3], len);
                        at.push_back(v);
                        at.push_back(v ? v + static_cast<uint32_t>(len) : 0);
                    }
                    k.enter(29, {k.str(local), k.str(prefix), k.str(uri), static_cast<uint32_t>(nns),
                                 nns ? k.words(ns) : 0, static_cast<uint32_t>(nattr), static_cast<uint32_t>(ndef),
                                 nattr ? k.words(at) : 0});
                };
            if (p->sax[30])
                h.endElementNs = [](void* c, const xmlChar* local, const xmlChar* prefix, const xmlChar* uri) {
                    Call k{static_cast<XmlPush*>(c)};
                    k.enter(30, {k.str(local), k.str(prefix), k.str(uri)});
                };
            if (p->sax[31])
                h.serror = [](void* c, xmlErrorPtr e) {
                    // The guest's xmlError: domain, code, message, level,
                    // file, line, three strings, two ints, and two pointers.
                    Call k{static_cast<XmlPush*>(c)};
                    std::vector<uint32_t> fields = {
                        e ? static_cast<uint32_t>(e->domain) : 0, e ? static_cast<uint32_t>(e->code) : 0,
                        e ? k.str(BAD_CAST e->message) : 0, e ? static_cast<uint32_t>(e->level) : 0,
                        e ? k.str(BAD_CAST e->file) : 0, e ? static_cast<uint32_t>(e->line) : 0,
                        e ? k.str(BAD_CAST e->str1) : 0, e ? k.str(BAD_CAST e->str2) : 0, e ? k.str(BAD_CAST e->str3) : 0,
                        e ? static_cast<uint32_t>(e->int1) : 0, e ? static_cast<uint32_t>(e->int2) : 0, 0};
                    const uint32_t g = k.words(fields);
                    // serror takes the user data, then the error: enter() puts
                    // the user data first, which is the whole argument list.
                    k.enter(31, {g});
                };
        }
        auto* ctxt = xmlCreatePushParserCtxt(has_sax ? &h : nullptr, has_sax ? p : nullptr,
                                             size ? reinterpret_cast<const char*>(memory.host(chunk)) : nullptr, size,
                                             file ? file_s.c_str() : nullptr);
        if (!ctxt) {
            heap_.free(p->guest_ctxt);
            delete p;
            ret32(cpu, 0);
            return true;
        }
        p->ctxt = ctxt;
        xml_pushes_.push_back(p);
        publish(p, false);
        ret32(cpu, p->guest_ctxt);
        return true;
    }
    // ---- the writer, onto a file or onto the guest's own output callbacks
    if (sym == "_xmlOutputBufferCreateIO") {
        // (write, close, context, encoder): writes are copied into a block of
        // the guest's heap and handed to its callback.
        const uint32_t wr = a.next(), cl = a.next(), ctx = a.next();
        a.next();
        xml_guest_io_.push_back({this, &objc, wr, cl, ctx});
        XmlGuestIo* io = &xml_guest_io_.back();
        xmlOutputBufferPtr out = xmlOutputBufferCreateIO(
            [](void* c, const char* buf, int len) -> int {
                auto* io = static_cast<XmlGuestIo*>(c);
                if (!io->first || len <= 0) return len <= 0 ? 0 : -1;
                const uint32_t g = io->self->heap_.alloc(static_cast<uint32_t>(len));
                if (!g) return -1;
                memcpy(io->self->heap_.memory()->host(g), buf, static_cast<size_t>(len));
                uint64_t n = 0;
                std::string why;
                const bool ok = io->objc->callGuestPointer(io->first, {io->context, g, static_cast<uint32_t>(len)},
                                                    {}, &n, &why);
                io->self->heap_.free(g);
                return ok ? static_cast<int32_t>(static_cast<uint32_t>(n)) : -1;
            },
            [](void* c) -> int {
                auto* io = static_cast<XmlGuestIo*>(c);
                if (!io->second) return 0;
                uint64_t n = 0;
                std::string why;
                io->objc->callGuestPointer(io->second, {io->context}, {}, &n, &why);
                return static_cast<int32_t>(static_cast<uint32_t>(n));
            },
            io, nullptr);
        ret32(cpu, out ? objc.opaqueHandle(out) : 0);
        return true;
    }
    if (sym == "_xmlNewTextWriter" || sym == "_xmlNewTextWriterFilename") {
        xmlTextWriterPtr w = nullptr;
        if (sym == "_xmlNewTextWriter") {
            auto out = (xmlOutputBufferPtr)objc.opaqueFor(a.next());
            w = out ? xmlNewTextWriter(out) : nullptr;
        } else {
            std::string path = gstr(a.next());
            const int compression = static_cast<int32_t>(a.next());
            if (std::string sys; guestSystemPath(path, &sys)) path = sys;
            w = xmlNewTextWriterFilename(path.c_str(), compression);
        }
        ret32(cpu, w ? objc.opaqueHandle(w) : 0);
        return true;
    }
    if (sym == "_xmlFreeTextWriter" || sym == "_xmlTextWriterStartDocument" || sym == "_xmlTextWriterEndDocument" ||
        sym == "_xmlTextWriterStartElement" || sym == "_xmlTextWriterStartElementNS" ||
        sym == "_xmlTextWriterEndElement" || sym == "_xmlTextWriterStartAttribute" ||
        sym == "_xmlTextWriterEndAttribute" || sym == "_xmlTextWriterWriteAttribute" ||
        sym == "_xmlTextWriterWriteAttributeNS" || sym == "_xmlTextWriterWriteString" ||
        sym == "_xmlTextWriterWriteDTD" || sym == "_xmlTextWriterFlush" || sym == "_xmlTextWriterSetIndent" ||
        sym == "_xmlTextWriterSetIndentString") {
        auto w = (xmlTextWriterPtr)objc.opaqueFor(a.next());
        // Every string argument is the guest's, and null stays null.
        std::string held[4];
        bool present[4] = {};
        auto str_arg = [&](int k) -> const xmlChar* {
            const uint32_t at = a.next();
            present[k] = at != 0;
            if (at) held[k] = gstr(at);
            return present[k] ? BAD_CAST held[k].c_str() : nullptr;
        };
        int rc = -1;
        if (!w) {
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_xmlFreeTextWriter") {
            xmlFreeTextWriter(w);
            return true;
        }
        if (sym == "_xmlTextWriterStartDocument") {
            const xmlChar* v = str_arg(0);
            const xmlChar* e = str_arg(1);
            const xmlChar* st = str_arg(2);
            rc = xmlTextWriterStartDocument(w, reinterpret_cast<const char*>(v), reinterpret_cast<const char*>(e),
                                            reinterpret_cast<const char*>(st));
        } else if (sym == "_xmlTextWriterEndDocument") rc = xmlTextWriterEndDocument(w);
        else if (sym == "_xmlTextWriterStartElement") rc = xmlTextWriterStartElement(w, str_arg(0));
        else if (sym == "_xmlTextWriterStartElementNS") {
            const xmlChar* pre = str_arg(0);
            const xmlChar* name = str_arg(1);
            const xmlChar* uri = str_arg(2);
            rc = xmlTextWriterStartElementNS(w, pre, name, uri);
        } else if (sym == "_xmlTextWriterEndElement") rc = xmlTextWriterEndElement(w);
        else if (sym == "_xmlTextWriterStartAttribute") rc = xmlTextWriterStartAttribute(w, str_arg(0));
        else if (sym == "_xmlTextWriterEndAttribute") rc = xmlTextWriterEndAttribute(w);
        else if (sym == "_xmlTextWriterWriteAttribute") {
            const xmlChar* name = str_arg(0);
            const xmlChar* value = str_arg(1);
            rc = xmlTextWriterWriteAttribute(w, name, value);
        } else if (sym == "_xmlTextWriterWriteAttributeNS") {
            const xmlChar* pre = str_arg(0);
            const xmlChar* name = str_arg(1);
            const xmlChar* uri = str_arg(2);
            const xmlChar* value = str_arg(3);
            rc = xmlTextWriterWriteAttributeNS(w, pre, name, uri, value);
        } else if (sym == "_xmlTextWriterWriteString") rc = xmlTextWriterWriteString(w, str_arg(0));
        else if (sym == "_xmlTextWriterWriteDTD") {
            const xmlChar* name = str_arg(0);
            const xmlChar* pub = str_arg(1);
            const xmlChar* sys = str_arg(2);
            const xmlChar* sub = str_arg(3);
            rc = xmlTextWriterWriteDTD(w, name, pub, sys, sub);
        } else if (sym == "_xmlTextWriterFlush") rc = xmlTextWriterFlush(w);
        else if (sym == "_xmlTextWriterSetIndent") rc = xmlTextWriterSetIndent(w, static_cast<int32_t>(a.next()));
        else rc = xmlTextWriterSetIndentString(w, str_arg(0));
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    // Latin-1 and UTF-8 the other way: (out, &outlen, in, &inlen), every
    // pointer the guest's and every count an int on both sides.
    if (sym == "_UTF8Toisolat1" || sym == "_isolat1ToUTF8") {
        const uint32_t out = a.next(), outlen_at = a.next(), in = a.next(), inlen_at = a.next();
        if (!range(outlen_at, 4) || !range(inlen_at, 4)) { ret32(cpu, static_cast<uint32_t>(-1)); return true; }
        int outlen = memory.read<int32_t>(outlen_at), inlen = memory.read<int32_t>(inlen_at);
        if (outlen < 0 || inlen < 0 || (outlen && !range(out, static_cast<uint32_t>(outlen))) ||
            (inlen && !range(in, static_cast<uint32_t>(inlen)))) {
            ret32(cpu, static_cast<uint32_t>(-1));
            return true;
        }
        const int rc = sym == "_UTF8Toisolat1" ? UTF8Toisolat1(memory.host(out), &outlen, memory.host(in), &inlen)
                                               : isolat1ToUTF8(memory.host(out), &outlen, memory.host(in), &inlen);
        memory.write<int32_t>(outlen_at, outlen);
        memory.write<int32_t>(inlen_at, inlen);
        ret32(cpu, static_cast<uint32_t>(rc));
        return true;
    }
    // libxml2's string helpers, over the guest's own bytes; what they make
    // is the guest's to xmlFree.
    if (sym == "_xmlStrlen") {
        const uint32_t s0 = a.next();
        ret32(cpu, s0 ? static_cast<uint32_t>(gstr(s0).size()) : 0);
        return true;
    }
    if (sym == "_xmlStrdup" || sym == "_xmlStrsub" || sym == "_xmlStrndup") {
        const uint32_t s0 = a.next();
        if (!s0) { ret32(cpu, 0); return true; }
        std::string t = gstr(s0);
        if (sym == "_xmlStrsub") {
            // A count of UTF-8 characters, from a character offset.
            const int32_t start = static_cast<int32_t>(a.next()), len = static_cast<int32_t>(a.next());
            xmlChar* sub = xmlUTF8Strsub(BAD_CAST t.c_str(), start, len);
            ret32(cpu, xmlOwned(sub));
            return true;
        }
        if (sym == "_xmlStrndup") {
            const int32_t len = static_cast<int32_t>(a.next());
            if (len >= 0 && static_cast<size_t>(len) < t.size()) t.resize(static_cast<size_t>(len));
        }
        const uint32_t at = heap_.alloc(static_cast<uint32_t>(t.size()) + 1);
        if (at) memcpy(memory.host(at), t.c_str(), t.size() + 1);
        ret32(cpu, at);
        return true;
    }
