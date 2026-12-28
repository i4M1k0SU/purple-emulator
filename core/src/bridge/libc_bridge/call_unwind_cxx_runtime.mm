// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: the unwinder's entry points, exception_ptr and nested_exception, terminate, and the list and tree hooks.
    // ---- ios_base::failure, and the rest of <exception> these apps name
    if (sym == "__ZSt14set_unexpectedPFvvE") {
        const uint32_t fn = a.next();
        const uint32_t was = unexpected_handler_;
        unexpected_handler_ = fn;
        ret32(cpu, was);
        return true;
    }
    // std::exception_ptr, which is one word: the thrown object. Its owners
    // are counted beside the exception's header (see exception_ptr_refs_),
    // and __cxa_end_catch leaves an object alone while any are left. The
    // last owner out destroys an exception no handler is holding, the way
    // the last handler out destroys one no exception_ptr is holding.
    // The thrown object of the exception being handled, or null: for none,
    // and for a foreign one, which std::current_exception answers empty for.
    auto handledCxxObject = [&]() -> uint32_t {
        if (caught_exceptions_.empty() || foreignException(memory, caught_exceptions_.back()))
            return 0;
        return caught_exceptions_.back() + kUnwindExcSize;
    };
    auto excRelease = [&](uint32_t obj) -> bool {
        auto it = exception_ptr_refs_.find(obj);
        if (it == exception_ptr_refs_.end()) return true;
        if (--it->second) return true;
        exception_ptr_refs_.erase(it);
        const uint32_t exc = obj - kUnwindExcSize;
        for (uint32_t held : caught_exceptions_)
            if (held == exc) return true;
        const uint32_t header = obj - kCxaPrefixSize;
        if (obj < kCxaPrefixSize || !range(header, kCxaHeaderSize)) return true;
        if (static_cast<int32_t>(memory.read<uint32_t>(header + kCxaHandlerCount)) != 0) return true;
        if (const uint32_t dtor = memory.read<uint32_t>(header + kCxaDestructor)) {
            std::string why;
            if (!objc.callGuestPointer(dtor, {obj}, {}, nullptr, &why)) {
                if (err) *err = "an exception_ptr's exception destructor: " + why;
                return false;
            }
        }
        heap_.free(header);
        return true;
    };
    if (sym == "__ZNSt13exception_ptrC1ERKS_" || sym == "__ZNSt13exception_ptrC2ERKS_") {
        const uint32_t self = a.next(), from = a.next();
        const uint32_t obj = range(from, 4) ? memory.read<uint32_t>(from) : 0;
        if (obj) ++exception_ptr_refs_[obj];
        if (!range(self, 4)) return bail("std::exception_ptr::exception_ptr");
        memory.write<uint32_t>(self, obj);
        ret32(cpu, self);
        return true;
    }
    // std::nested_exception: its vptr and an exception_ptr to whatever is
    // being handled when it is made, released with it.
    if (sym == "__ZNSt16nested_exceptionC1Ev" || sym == "__ZNSt16nested_exceptionC2Ev") {
        const uint32_t self = a.next();
        if (!range(self, 8)) return bail("std::nested_exception::nested_exception");
        const uint32_t vt = objc.cxxRuntimeSymbol("__ZTVSt16nested_exception");
        const uint32_t obj = handledCxxObject();
        if (obj) ++exception_ptr_refs_[obj];
        memory.write<uint32_t>(self, vt ? vt + 8 : 0);
        memory.write<uint32_t>(self + 4, obj);
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZNSt16nested_exceptionD0Ev" || sym == "__ZNSt16nested_exceptionD1Ev" ||
        sym == "__ZNSt16nested_exceptionD2Ev") {
        const uint32_t self = a.next();
        const uint32_t obj = range(self + 4, 4) ? memory.read<uint32_t>(self + 4) : 0;
        if (obj) {
            memory.write<uint32_t>(self + 4, 0);
            if (!excRelease(obj)) return false;
        }
        if (sym == "__ZNSt16nested_exceptionD0Ev") heap_.free(self);
        return true;
    }
    if (sym == "__ZNSt13exception_ptrD1Ev" || sym == "__ZNSt13exception_ptrD2Ev") {
        const uint32_t self = a.next();
        const uint32_t obj = range(self, 4) ? memory.read<uint32_t>(self) : 0;
        if (obj) {
            memory.write<uint32_t>(self, 0);
            if (!excRelease(obj)) return false;
        }
        return true;
    }
    if (sym == "__ZNSt13exception_ptraSERKS_") {
        const uint32_t self = a.next(), from = a.next();
        const uint32_t obj = range(from, 4) ? memory.read<uint32_t>(from) : 0;
        if (!range(self, 4)) return bail("std::exception_ptr::operator=");
        const uint32_t was = memory.read<uint32_t>(self);
        if (obj) ++exception_ptr_refs_[obj];
        memory.write<uint32_t>(self, obj);
        if (was && !excRelease(was)) return false;
        ret32(cpu, self);
        return true;
    }
    if (sym == "__ZSt17current_exceptionv") {
        // The exception being handled, by value through the caller's room --
        // or an empty exception_ptr when there is none.
        const uint32_t out = a.next();
        const uint32_t obj = handledCxxObject();
        if (obj) ++exception_ptr_refs_[obj];
        if (!range(out, 4)) return bail("std::current_exception");
        memory.write<uint32_t>(out, obj);
        ret32(cpu, out);
        return true;
    }
    if (sym == "__ZSt17rethrow_exceptionSt13exception_ptr") {
        // By value, so by reference to the caller's copy: the same object
        // thrown again, with the type and destructor its header kept.
        const uint32_t from = a.next();
        const uint32_t obj = range(from, 4) ? memory.read<uint32_t>(from) : 0;
        if (obj < kCxaPrefixSize || !range(obj - kCxaPrefixSize, kCxaPrefixSize)) {
            if (err) *err = "std::rethrow_exception of an empty exception_ptr";
            return false;
        }
        const uint32_t header = obj - kCxaPrefixSize;
        cpu.r[0] = obj;
        cpu.r[1] = memory.read<uint32_t>(header + kCxaExceptionType);
        cpu.r[2] = memory.read<uint32_t>(header + kCxaDestructor);
        return call(kCxaThrowName, interpreter, objc, err);
    }
    // The reference counts of libstdc++'s strings and locales: add, and for
    // __exchange_and_add answer what was there. __atomic_add answers nothing,
    // and a guest whose string copies reach it stopped on each one.
    if (sym == "__ZN9__gnu_cxx18__exchange_and_addEPVii" ||
        sym == "__ZN9__gnu_cxx12__atomic_addEPVii") {
        const uint32_t at = a.next();
        const int32_t by = static_cast<int32_t>(a.next());
        if (!range(at, 4)) return bail("__gnu_cxx::__exchange_and_add");
        const uint32_t was = memory.read<uint32_t>(at);
        memory.write<uint32_t>(at, was + static_cast<uint32_t>(by));
        if (sym == "__ZN9__gnu_cxx18__exchange_and_addEPVii") ret32(cpu, was);
        return true;
    }

    // Every other method of libstdc++'s string, at both widths, by the
    // generic reading in libstdcxxStringMethod. Last, so that the ones
    // spelled out above keep answering.
    {
        static const char kWide[] = "__ZNSbIwSt11char_traitsIwESaIwEE";
        const bool konst = sym.compare(0, 5, "__ZNK") == 0;
        const std::string plain = konst ? "__ZN" + sym.str().substr(5) : sym.str();
        std::string why;
        bool done = false, known = false;
        if (plain.compare(0, 6, "__ZNSs") == 0) {
            known = true;
            done = libstdcxxStringMethod<uint8_t>(plain.substr(6), konst, a, cpu, memory, heap_, &why);
        } else if (plain.compare(0, sizeof kWide - 1, kWide) == 0) {
            known = true;
            done = libstdcxxStringMethod<uint32_t>(plain.substr(sizeof kWide - 1), konst, a, cpu,
                                                   memory, heap_, &why);
        }
        if (done) return true;
        if (known && !why.empty()) {
            if (err) *err = why;
            return false;
        }
    }
    }  // if (cxx_mangled)
    }  // and on into case 170
    // std::list, whose out-of-line half is exactly these four. Nearly all of
    // <list> is templates the guest carries inlined, so only the link surgery
    // arrives here -- and it is the whole of the data structure's invariant: a
    // list is a ring closed through its own header, so an insertion is four
    // stores that have to happen together or not at all. Refusing them stops
    // the guest dead at the first push_back; answering them wrongly would be
    // worse, since a ring that does not close is walked for ever rather than
    // reported.
    case 170: {
    const bool list_hook = sym == "__ZNSt15_List_node_base4hookEPS_";
    const bool list_unhook = sym == "__ZNSt15_List_node_base6unhookEv";
    const bool list_transfer = sym == "__ZNSt15_List_node_base8transferEPS_S0_";
    const bool list_swap = sym == "__ZNSt15_List_node_base4swapERS_S0_";
    const bool list_reverse = sym == "__ZNSt15_List_node_base7reverseEv";
    if (list_hook || list_unhook || list_transfer || list_swap || list_reverse) {
        ListRing ring{memory};
        uint32_t self = a.next();
        if (!ring.ok(self)) {
            if (err) *err = "std::list node is not mapped guest memory";
            return false;
        }
        if (list_reverse) {
            // Called on the header: every node's two links exchanged, once
            // round the ring. Bounded, because a ring that does not close
            // would otherwise be walked for ever.
            uint32_t at = self;
            uint32_t walked = 0;
            do {
                const uint32_t after = ring.next(at), before = ring.prev(at);
                if (!ring.ok(after) || !ring.ok(before) || ++walked > (1u << 24)) {
                    if (err) *err = "std::list::reverse on a node that is not in a ring";
                    return false;
                }
                ring.setNext(at, before);
                ring.setPrev(at, after);
                at = after;
            } while (at != self);
            return true;
        }
        if (list_hook) {
            uint32_t at = a.next();
            if (!ring.ok(at) || !ring.ok(ring.prev(at))) {
                if (err) *err = "std::list insertion point is not a list node";
                return false;
            }
            uint32_t before = ring.prev(at);
            ring.setNext(self, at);
            ring.setPrev(self, before);
            ring.setNext(before, self);
            ring.setPrev(at, self);
            return true;
        }
        if (list_unhook) {
            uint32_t after = ring.next(self), before = ring.prev(self);
            if (!ring.ok(after) || !ring.ok(before)) {
                if (err) *err = "std::list node is not linked into a ring";
                return false;
            }
            ring.setNext(before, after);
            ring.setPrev(after, before);
            return true;
        }
        if (list_transfer) {
            // Moves [first, last) to sit in front of this node. Splicing a
            // range onto itself is a no-op in libstdc++ and has to stay one:
            // the pointer shuffle below would tie the ring in a knot.
            uint32_t first = a.next(), last = a.next();
            if (!ring.ok(first) || !ring.ok(last)) {
                if (err) *err = "std::list range is not a pair of list nodes";
                return false;
            }
            if (self == last) return true;
            uint32_t last_prev = ring.prev(last), first_prev = ring.prev(first);
            uint32_t self_prev = ring.prev(self);
            if (!ring.ok(last_prev) || !ring.ok(first_prev) || !ring.ok(self_prev)) {
                if (err) *err = "std::list range is not linked into a ring";
                return false;
            }
            ring.setNext(last_prev, self);
            ring.setNext(first_prev, last);
            ring.setNext(self_prev, first);
            ring.setPrev(self, last_prev);
            ring.setPrev(last, first_prev);
            ring.setPrev(first, self_prev);
            return true;
        }
        // swap, which is a free function over two headers rather than a
        // method. A header's self-reference is an address rather than a value,
        // so an empty list cannot simply have its links copied: each side is
        // pointed back at its own header instead, and the nodes that were in
        // the other ring are told where their header moved to.
        uint32_t other = a.next();
        if (!ring.ok(other)) {
            if (err) *err = "std::list node is not mapped guest memory";
            return false;
        }
        uint32_t self_next = ring.next(self), self_prev = ring.prev(self);
        uint32_t other_next = ring.next(other), other_prev = ring.prev(other);
        const bool self_empty = self_next == self;
        const bool other_empty = other_next == other;
        if ((!self_empty && (!ring.ok(self_next) || !ring.ok(self_prev))) ||
            (!other_empty && (!ring.ok(other_next) || !ring.ok(other_prev)))) {
            if (err) *err = "std::list node is not linked into a ring";
            return false;
        }
        ring.setNext(self, other_empty ? self : other_next);
        ring.setPrev(self, other_empty ? self : other_prev);
        ring.setNext(other, self_empty ? other : self_next);
        ring.setPrev(other, self_empty ? other : self_prev);
        if (!other_empty) {
            ring.setPrev(other_next, self);
            ring.setNext(other_prev, self);
        }
        if (!self_empty) {
            ring.setPrev(self_next, other);
            ring.setNext(self_prev, other);
        }
        return true;
    }
    }  // and on into case 171
    // std::map and std::set, whose out-of-line half is these four. The same
    // bargain as std::list above: the guest carries every template inlined and
    // only the rebalancing crosses a library boundary, so what arrives here is
    // the red-black invariant itself. Answering an insertion without
    // rebalancing would leave a tree that still looks well formed and degrades
    // to a list; refusing it stops a guest's static initialisers at
    // their first map entry.
    //
    // These are transcriptions of libstdc++'s own, which is what they have to
    // be: the guest's inlined half was compiled against exactly this
    // arrangement, down to which of two equal-length rotations is chosen, and
    // a tree the two halves disagree about is worse than no tree at all.
    case 171: {
    const bool rb_insert =
        sym == "__ZSt29_Rb_tree_insert_and_rebalancebPSt18_Rb_tree_node_baseS0_RS_";
    const bool rb_erase = sym == "__ZSt28_Rb_tree_rebalance_for_erasePSt18_Rb_tree_node_baseRS_";
    const bool rb_next = sym == "__ZSt18_Rb_tree_incrementPSt18_Rb_tree_node_base" ||
                         sym == "__ZSt18_Rb_tree_incrementPKSt18_Rb_tree_node_base";
    const bool rb_prev = sym == "__ZSt18_Rb_tree_decrementPSt18_Rb_tree_node_base" ||
                         sym == "__ZSt18_Rb_tree_decrementPKSt18_Rb_tree_node_base";
    if (rb_insert || rb_erase || rb_next || rb_prev) {
        RbTree t{memory};
        // The address as well as the complaint: which node is unreachable is
        // the whole of what separates "the guest handed over a null" from "a
        // link inside the tree is wrong", and the message used to say neither.
        uint32_t refused_at = 0;
        auto refuse = [&] {
            char at[96];
            const uint32_t where = t.bad_at ? t.bad_at : refused_at;
            snprintf(at, sizeof at, " (from node %#x, at %#x, region ends %#x)",
                     refused_at, where, memory.regionEnd(where));
            if (err) {
                *err = std::string(sym) + ": the tree's links are not mapped guest memory" + at;
            }
            return false;
        };
        if (rb_next || rb_prev) {
            uint32_t x = a.next();
            refused_at = x;
            // The walk is rbStep's, which the interpreter's loop makes too
            // (FastImport::RbNext and RbPrev) and declines exactly where this
            // refuses: what arrives here from a guest in the loop is the step
            // it could not make, and the trap counter's every 4096th.
            if (!rbStep(memory, x, rb_next, &x, &t.bad_at)) return refuse();
            ret32(cpu, x);
            return true;
        }
        if (rb_insert) {
            const bool insert_left = a.next() != 0;
            uint32_t x = a.next(), p = a.next(), header = a.next();
            // Which of the three, and not just that one of them was bad. This
            // arm used to refuse without setting refused_at at all, so every
            // insert printed "(from node 0, at 0, region ends 0)" whichever
            // word was wrong -- and the one word that is wrong is the whole of
            // what the line is for. A worker died here with a scribbled-over
            // tree and the message named nothing.
            for (uint32_t word : {x, p, header}) {
                if (t.ok(word)) continue;
                refused_at = word;
                return refuse();
            }

            t.setParent(x, p);
            t.setLeft(x, 0);
            t.setRight(x, 0);
            t.setColour(x, RbTree::kRed);
            if (insert_left) {
                t.setLeft(p, x);
                // The first node of all goes in on the left of the header,
                // which is also how the header comes to hold the root.
                if (p == header) {
                    t.setRoot(header, x);
                    t.setRight(header, x);
                } else if (p == t.left(header)) {
                    t.setLeft(header, x);
                }
            } else {
                t.setRight(p, x);
                if (p == t.right(header)) t.setRight(header, x);
            }
            while (!t.bad && x != t.root(header) &&
                   t.colour(t.parent(x)) == RbTree::kRed) {
                uint32_t xpp = t.parent(t.parent(x));
                const bool left_side = t.parent(x) == t.left(xpp);
                uint32_t y = left_side ? t.right(xpp) : t.left(xpp);
                if (y && t.colour(y) == RbTree::kRed) {
                    t.setColour(t.parent(x), RbTree::kBlack);
                    t.setColour(y, RbTree::kBlack);
                    t.setColour(xpp, RbTree::kRed);
                    x = xpp;
                    continue;
                }
                if (left_side) {
                    if (x == t.right(t.parent(x))) {
                        x = t.parent(x);
                        t.rotateLeft(x, header);
                    }
                    t.setColour(t.parent(x), RbTree::kBlack);
                    t.setColour(xpp, RbTree::kRed);
                    t.rotateRight(xpp, header);
                } else {
                    if (x == t.left(t.parent(x))) {
                        x = t.parent(x);
                        t.rotateRight(x, header);
                    }
                    t.setColour(t.parent(x), RbTree::kBlack);
                    t.setColour(xpp, RbTree::kRed);
                    t.rotateLeft(xpp, header);
                }
            }
            t.setColour(t.root(header), RbTree::kBlack);
            if (t.bad) return refuse();
            return true;
        }
        // Erase. The node that leaves the tree is not always the one asked
        // for: a node with two children swaps places with its successor and
        // that one is unlinked instead, which is why this answers with the
        // node the caller should free.
        uint32_t z = a.next(), header = a.next();
        if (!t.ok(z) || !t.ok(header)) return refuse();
        uint32_t y = z, x = 0, x_parent = 0;
        if (!t.left(y)) {
            x = t.right(y);
        } else if (!t.right(y)) {
            x = t.left(y);
        } else {
            y = t.minimum(t.right(y));
            x = t.right(y);
        }
        if (y != z) {
            t.setParent(t.left(z), y);
            t.setLeft(y, t.left(z));
            if (y != t.right(z)) {
                x_parent = t.parent(y);
                if (x) t.setParent(x, t.parent(y));
                t.setLeft(t.parent(y), x);
                t.setRight(y, t.right(z));
                t.setParent(t.right(z), y);
            } else {
                x_parent = y;
            }
            if (t.root(header) == z) t.setRoot(header, y);
            else if (t.left(t.parent(z)) == z) t.setLeft(t.parent(z), y);
            else t.setRight(t.parent(z), y);
            t.setParent(y, t.parent(z));
            uint32_t c = t.colour(y);
            t.setColour(y, t.colour(z));
            t.setColour(z, c);
            y = z;
        } else {
            x_parent = t.parent(y);
            if (x) t.setParent(x, t.parent(y));
            if (t.root(header) == z) t.setRoot(header, x);
            else if (t.left(t.parent(z)) == z) t.setLeft(t.parent(z), x);
            else t.setRight(t.parent(z), x);
            // Losing the smallest or largest node moves the header's own
            // shortcut to it; when that node was also the root the shortcut
            // lands back on the header, which is an empty tree.
            if (t.left(header) == z)
                t.setLeft(header, t.right(z) ? t.minimum(x) : t.parent(z));
            if (t.right(header) == z)
                t.setRight(header, t.left(z) ? t.maximum(x) : t.parent(z));
        }
        if (t.colour(y) != RbTree::kRed) {
            while (!t.bad && x != t.root(header) &&
                   (!x || t.colour(x) == RbTree::kBlack)) {
                const bool left_side = x == t.left(x_parent);
                uint32_t w = left_side ? t.right(x_parent) : t.left(x_parent);
                if (t.colour(w) == RbTree::kRed) {
                    t.setColour(w, RbTree::kBlack);
                    t.setColour(x_parent, RbTree::kRed);
                    if (left_side) t.rotateLeft(x_parent, header);
                    else t.rotateRight(x_parent, header);
                    w = left_side ? t.right(x_parent) : t.left(x_parent);
                }
                uint32_t near = left_side ? t.left(w) : t.right(w);
                uint32_t far = left_side ? t.right(w) : t.left(w);
                if ((!near || t.colour(near) == RbTree::kBlack) &&
                    (!far || t.colour(far) == RbTree::kBlack)) {
                    t.setColour(w, RbTree::kRed);
                    x = x_parent;
                    x_parent = t.parent(x_parent);
                    continue;
                }
                if (!far || t.colour(far) == RbTree::kBlack) {
                    t.setColour(near, RbTree::kBlack);
                    t.setColour(w, RbTree::kRed);
                    if (left_side) t.rotateRight(w, header);
                    else t.rotateLeft(w, header);
                    w = left_side ? t.right(x_parent) : t.left(x_parent);
                    far = left_side ? t.right(w) : t.left(w);
                }
                t.setColour(w, t.colour(x_parent));
                t.setColour(x_parent, RbTree::kBlack);
                if (far) t.setColour(far, RbTree::kBlack);
                if (left_side) t.rotateLeft(x_parent, header);
                else t.rotateRight(x_parent, header);
                break;
            }
            if (x) t.setColour(x, RbTree::kBlack);
        }
        if (t.bad) return refuse();
        ret32(cpu, y);
        return true;
    }
    }  // and on into case 172
    case 172: {
    if (sym == "__ZSt9terminatev") {
        // The C++ side of the same thing: a raise that found no handler
        // answers _URC_END_OF_STACK, and the guest's own __cxa_throw calls
        // this. A device aborts here too.
        objc.noteGuestDeath(ObjCBridge::Death::Exception,
                            "guest called std::terminate");
        if (err) *err = "guest called std::terminate";
        return false;
    }
    }  // and on into case 173
    // ---- C++ exceptions, unwound the way armv7 iOS unwound them
    //
    // Not DWARF. The compilers of this era emitted setjmp/longjmp exceptions
    // for ARM, so there are no unwind tables and nothing that touches a native
    // stack: a function with a catch or a cleanup keeps a context in its own
    // frame, registers it on a list at entry and unregisters it on the way
    // out, and raising walks that list from the top calling each frame's
    // personality routine. Reaching a handler is a longjmp into the frame that
    // has it.
    //
    // All three moving parts are the guest's -- the list, the personality
    // routine, and the tables that routine reads. What libgcc_s supplied on
    // the device, and what was missing here, is only the loop that drives
    // them.
    //
    // An OpenCV built with exceptions is what needs it. It carries the whole of
    // libstdc++'s C++ ABI inside itself -- __cxa_throw, __gxx_personality_sj0,
    // the type_info classes -- and imports just these thirteen entry points, so
    // without the loop every cvError stops the run instead of arriving at the
    // handler OpenCV puts four frames up.
    // Both bodies live in the header now, because the fast paths reach them
    // without coming through this chain at all: ObjCBridge::dispatchUnlocked,
    // and the interpreter's own loop, which answers them without stopping at
    // all. They are still answered here for a guest that arrives by the slow
    // route -- IOS32_SJLJ_FAST=0, which is the arm that falsifies the other
    // two.
    //
    // Through sjljOp rather than sjljPush/sjljPop directly, so that the slow
    // route bounds the frame exactly as the fast ones do. It did not, and that
    // was a difference between the two arms of an experiment which is supposed
    // to differ only in price: a guest handing over something that is not a
    // frame had this side write through it under IOS32_SJLJ_FAST=0 and
    // refused under the default.
    case 173: {
    if (sym == "__Unwind_SjLj_Register") {
        sjljOp(memory, a.next(), true);
        return true;
    }
    }  // and on into case 174
    case 174: {
    if (sym == "__Unwind_SjLj_Unregister") {
        sjljOp(memory, a.next(), false);
        return true;
    }
    }  // and on into case 175
    // The accessors the personality routine reaches this side through. A
    // _Unwind_Context is the frame itself here, which is what libgcc does too:
    // the guest only ever receives one and hands it back, so what it points at
    // is this side's to decide.
    case 175: {
    if (sym.compare(0, 9, "__Unwind_") == 0) {
        // Every one of these is called from inside a personality routine, with
        // a frame this side put on the stack a moment ago -- but the guest is
        // free to call them with anything at all, and reading four words out of
        // an address that is not a frame is a host fault rather than a guest
        // one.
        auto frameArg = [&](uint32_t fc) -> bool {
            if (fc && (fc & 3) == 0 &&
                memory.regionEnd(fc) >= static_cast<uint64_t>(fc) + kSjLjFrameSize)
                return true;
            if (err) {
                char buf[96];
                snprintf(buf, sizeof buf,
                         "guest unwinder was handed %#x, which is not a frame", fc);
                *err = buf;
            }
            return false;
        };
        if (sym == "__Unwind_GetGR" || sym == "__Unwind_SetGR") {
            uint32_t fc = a.next(), index = a.next();
            if (!frameArg(fc)) return false;
            // Four slots, and the personality routine uses the first two: the
            // exception object and the switch value the landing pad reads back
            // out. An index past them would write over the personality routine
            // pointer, which is the next field along.
            if (index >= kSjLjDataSlots) {
                if (err) {
                    char buf[96];
                    snprintf(buf, sizeof buf,
                             "guest unwinder asked for register %u, and a "
                             "setjmp frame carries %u",
                             index, kSjLjDataSlots);
                    *err = buf;
                }
                return false;
            }
            const uint32_t at = fc + kSjLjData + index * 4;
            if (sym == "__Unwind_GetGR") ret32(cpu, memory.read<uint32_t>(at));
            else memory.write<uint32_t>(at, a.next());
            return true;
        }
        // Not an address: the call-site index, one past what the frame holds.
        // -1 in the frame is "outside every call site", which arrives at the
        // personality routine as a zero it subtracts one from and rejects.
        if (sym == "__Unwind_GetIP" || sym == "__Unwind_GetIPInfo") {
            uint32_t fc = a.next();
            if (!frameArg(fc)) return false;
            // GetIPInfo's second argument says whether the address it answered
            // is the call rather than the return; a call-site index is neither,
            // and libgcc answers no.
            if (sym == "__Unwind_GetIPInfo") {
                if (uint32_t before = a.next()) {
                    range(before, 4);
                    if (overflow) return bail(sym.c_str());
                    memory.write<uint32_t>(before, 0);
                }
            }
            ret32(cpu, memory.read<uint32_t>(fc + kSjLjCallSite) + 1);
            return true;
        }
        if (sym == "__Unwind_SetIP") {
            uint32_t fc = a.next();
            if (!frameArg(fc)) return false;
            memory.write<uint32_t>(fc + kSjLjCallSite, a.next() - 1);
            return true;
        }
        if (sym == "__Unwind_GetLanguageSpecificData") {
            uint32_t fc = a.next();
            if (!frameArg(fc)) return false;
            ret32(cpu, memory.read<uint32_t>(fc + kSjLjLsda));
            return true;
        }
        // Zero, as libgcc's own setjmp/longjmp unwinder answers: there is no
        // function start to be relative to when the frame is a struct rather
        // than a range of code. base_of_encoded_value asks for it only for a
        // funcrel encoding, which nothing on this platform emits.
        if (sym == "__Unwind_GetRegionStart") {
            a.next();
            ret32(cpu, 0);
            return true;
        }
        if (sym == "__Unwind_FindEnclosingFunction") {
            a.next();
            ret32(cpu, 0);
            return true;
        }
        // The two the real one aborts on, refused for the same reason it
        // aborts: a setjmp frame carries no image bases, so there is no honest
        // answer and a plausible one would be read as an address. Reached only
        // by a datarel or textrel encoding in the exception tables, which is
        // what a shared library on a platform with those relocations produces
        // and not what an iOS app has -- so getting here means the tables are
        // being read at the wrong offset, and saying so is the whole value.
        if (sym == "__Unwind_GetDataRelBase" || sym == "__Unwind_GetTextRelBase") {
            if (err)
                *err = "guest exception tables use " +
                       std::string(sym == "__Unwind_GetDataRelBase" ? "data"
                                                                   : "text") +
                       "-relative encoding, which a setjmp frame cannot resolve";
            return false;
        }
        // Handing an exception back. The cleanup routine belongs to whoever
        // raised it -- for C++ it is the one __cxa_throw stored, which frees
        // the object -- and it is guest code like everything else here.
        if (sym == "__Unwind_DeleteException") {
            uint32_t exc = a.next();
            if (!exc) return true;
            if (memory.regionEnd(exc) < static_cast<uint64_t>(exc) + kUnwindExcPrivate2 + 4) {
                if (err) {
                    char buf[112];
                    snprintf(buf, sizeof buf,
                             "guest deleted an exception at %#x, which is not "
                             "mapped guest memory", exc);
                    *err = buf;
                }
                return false;
            }
            uint32_t cleanup = memory.read<uint32_t>(exc + kUnwindExcCleanup);
            if (!cleanup) return true;
            std::string why;
            if (!objc.callGuestPointer(cleanup,
                                {kUrcForeignExceptionCaught, exc}, {}, nullptr,
                                &why)) {
                if (err) *err = "guest exception cleanup did not run: " + why;
                return false;
            }
            return true;
        }
    }
    }  // and on into case 176
    // Raising, resuming and rethrowing, which are one walk with several ways
    // in.
    case 176: {
    if (sym == "__Unwind_SjLj_RaiseException" ||
        sym == "__Unwind_SjLj_Resume_or_Rethrow" ||
        sym == "__Unwind_SjLj_Resume" || sym == "___cxa_rethrow" ||
        sym == "___cxa_throw" ||
        sym == "_objc_exception_throw" || sym == "_objc_exception_rethrow") {
        // A rethrow is a resume of whatever the innermost handler is holding.
        // libstdc++ writes it that way too -- a guest's own __cxa_rethrow finds
        // the caught exception, marks its handler count negative so that the
        // __cxa_end_catch still to come does not destroy it, and calls
        // _Unwind_SjLj_Resume_or_Rethrow on it.
        uint32_t exc = 0;
        // A __cxa_rethrow of an Objective-C exception a catch-all was holding.
        bool foreign_rethrow = false;
        if (sym == "_objc_exception_throw" || sym == "_objc_exception_rethrow") {
            // The guest throws an object; the unwinder wants an
            // _Unwind_Exception. libobjc allocates one with the object behind
            // it and so does this, out of the guest's own heap so that the
            // address is one the guest's tables and this side's checks both
            // accept. Freed where the handler lets go of it, in
            // objc_end_catch.
            const uint32_t obj = a.next();
            if (sym == "_objc_exception_rethrow") {
                // A rethrow inside a handler re-raises what that handler is
                // holding, which is the shape __cxa_rethrow has too.
                if (objc_exceptions_.empty()) {
                    if (err) *err = "guest rethrew an Objective-C exception "
                                    "with none being handled";
                    return false;
                }
                exc = objc_exceptions_.back();
            } else {
                exc = heap_.alloc(kObjcExcSize);
                if (!exc) {
                    if (err) *err = "no room in the guest heap for an "
                                    "Objective-C exception";
                    return false;
                }
                memory.write<uint32_t>(exc + kUnwindExcClass, kObjcExcClassLo);
                memory.write<uint32_t>(exc + kUnwindExcClass + 4, kObjcExcClassHi);
                memory.write<uint32_t>(exc + kUnwindExcCleanup, 0);
                memory.write<uint32_t>(exc + kUnwindExcPrivate1, 0);
                memory.write<uint32_t>(exc + kUnwindExcPrivate2, 0);
                memory.write<uint32_t>(exc + kObjcExcObject, obj);
            }
        } else if (sym == "___cxa_throw") {
            // `throw Foo(...)` is two calls: __cxa_allocate_exception for the
            // room, the constructor into it, and then this with the object,
            // its type and the destructor that will free it again. The
            // allocation already has the whole prefix in front of it -- see
            // __cxa_allocate_exception -- so all that happens here is that the
            // three arguments are written into it and the walk begins.
            const uint32_t obj = a.next();
            const uint32_t tinfo = a.next();
            const uint32_t dtor = a.next();
            if (obj < kCxaPrefixSize ||
                memory.regionEnd(obj - kCxaPrefixSize) <
                    static_cast<uint64_t>(obj) + 4) {
                if (err) {
                    char buf[128];
                    snprintf(buf, sizeof buf,
                             "guest threw an object at %#x with no exception "
                             "header in front of it", obj);
                    *err = buf;
                }
                return false;
            }
            const uint32_t header = obj - kCxaPrefixSize;
            // What was thrown, by name. IOS32_UNWINDWATCH already says that a
            // raise happened and what it walked; it did not say what the thing
            // was, and the type is the whole of the question when the throw is
            // inside a middleware that catches its own exceptions and reports
            // a number. A middleware that does exactly that fails, and all
            // that reaches anyone is its generic error code.
            {
                static const bool watch = getenv("IOS32_UNWINDWATCH") != nullptr;
                if (__builtin_expect(watch, 0)) {
                    NSLog(@"ios32: unwind: throwing %s (object %#x, type %#x) "
                          @"from %#x%s",
                          rttiName(memory, tinfo).c_str(), obj, tinfo, cpu.lr() & ~1u,
                          objc.guestCallChain(cpu.r[7]).c_str());
                }
            }
            noteThrow(tinfo);
            memory.write<uint32_t>(header + kCxaExceptionType, tinfo);
            memory.write<uint32_t>(header + kCxaDestructor, dtor);
            // The two handlers a real runtime records so that a std::terminate
            // during the unwind uses the ones in force at the throw. Nothing
            // reads them here: std::terminate is answered by this side and
            // does not consult them. Written anyway, as zero, so the words are
            // known rather than whatever the heap last held.
            memory.write<uint32_t>(header + kCxaUnexpectedHandler, 0);
            memory.write<uint32_t>(header + kCxaTerminateHandler, 0);
            memory.write<uint32_t>(header + kCxaNextException, 0);
            memory.write<uint32_t>(header + kCxaHandlerCount, 0);
            // Where the handler's reference will point. The personality
            // routine overwrites this with the catch's own view of the object
            // -- a base subobject, or a pointer's value -- and it is the object
            // itself until one does.
            memory.write<uint32_t>(header + kCxaAdjustedPtr, obj);
            exc = obj - kUnwindExcSize;
            memory.write<uint32_t>(exc + kUnwindExcClass, kCxxExcClassLo);
            memory.write<uint32_t>(exc + kUnwindExcClass + 4, kCxxExcClassHi);
            // No cleanup routine. On a device this is __gxx_exception_cleanup,
            // which runs the destructor above and frees the allocation; here
            // __cxa_end_catch does both of those directly, and anything
            // written into this slot is an address _Unwind_DeleteException
            // would call into the guest -- so the honest value is none.
            memory.write<uint32_t>(exc + kUnwindExcCleanup, 0);
            memory.write<uint32_t>(exc + kUnwindExcPrivate1, 0);
            memory.write<uint32_t>(exc + kUnwindExcPrivate2, 0);
        } else if (sym == "___cxa_rethrow") {
            if (caught_exceptions_.empty()) {
                if (err) *err = "guest rethrew with no exception being handled";
                return false;
            }
            exc = caught_exceptions_.back();
            if (foreignException(memory, exc)) {
                // A foreign exception is not marked and left for the
                // __cxa_end_catch to come: it has no count to mark. The
                // runtime forgets it and resumes the same _Unwind_Exception,
                // and whoever catches it next is the one holding it.
                caught_exceptions_.pop_back();
                foreign_rethrow = true;
            } else {
                const uint32_t count_at = exc - kCxaHeaderSize + kCxaHandlerCount;
                const int32_t count =
                    static_cast<int32_t>(memory.read<uint32_t>(count_at));
                memory.write<uint32_t>(count_at, static_cast<uint32_t>(-count));
            }
        } else {
            exc = a.next();
        }
        if (memory.regionEnd(exc) < static_cast<uint64_t>(exc) + kUnwindExcPrivate2 + 4) {
            if (err) {
                char buf[112];
                snprintf(buf, sizeof buf,
                         "guest raised an exception at %#x, which is not mapped "
                         "guest memory", exc);
                *err = buf;
            }
            return false;
        }
        // A forced unwind is the pthread_cancel shape: it carries a stop
        // function that is consulted at every frame instead of a search phase.
        // Nothing raises one here -- private_1 is only ever written by
        // _Unwind_ForcedUnwind, which no app in the census imports -- so
        // finding one set means the exception is not one of ours.
        if (memory.read<uint32_t>(exc + kUnwindExcPrivate1)) {
            if (err) *err = "guest resumed a forced unwind, which nothing here raises";
            return false;
        }
        // Which stack an address is on. Frames on different stacks are not one
        // chain, however the list happens to be linked: native code enters the
        // guest on a slice of its own (see kCallStackBase), so a landing pad in
        // an outer run is on the far side of a host frame and longjmping to it
        // would leave that frame on the host's stack with nothing to return to.
        // Refusing is the whole point -- the exception is genuinely uncatchable
        // there, and it is the same thing a real unwinder cannot do through a
        // frame with no tables.
        const uint32_t on = stackOf(cpu.sp());
        // Walks one frame's personality routine, which is guest code. Version
        // 1, the action bits, the exception class in the register pair, and the
        // exception and the frame on the stack: see __gxx_personality_sj0's own
        // prologue, as a guest carries it, which reads its last two arguments from
        // [sp,#0x104] and [sp,#0x108].
        auto personality = [&](uint32_t fn, uint32_t action, uint32_t fc,
                               uint32_t* code) -> bool {
            // A guest that imported its personality routine rather than
            // carrying one has this side's trap in the slot, and calling it
            // would arrive at the refusal that used to be all there was.
            // Answered here instead, out of the guest's own table. Which of
            // the three symbols it is does not matter: a trap in this slot
            // means the routine is not the guest's to run.
            if (Loader::isTrap(fn & ~1u)) {
                std::string why;
                *code = sjljPersonality(memory, objc, action, exc, fc, &why);
                if (!why.empty()) {
                    if (err) *err = why;
                    return false;
                }
                return true;
            }
            uint64_t out = 0;
            std::string why;
            if (objc.callGuestPointer(fn,
                               {1, action, memory.read<uint32_t>(exc + kUnwindExcClass),
                                memory.read<uint32_t>(exc + kUnwindExcClass + 4)},
                               {exc, fc}, &out, &why)) {
                *code = static_cast<uint32_t>(out);
                return true;
            }
            char buf[96];
            snprintf(buf, sizeof buf, "guest personality routine at %#x did not run: ",
                     fn & ~1u);
            if (err) *err = std::string(buf) + why;
            return false;
        };
        // Whether a frame may be stepped into at all. The list is the guest's
        // own and every link in it is whatever the guest last handed
        // _Unwind_SjLj_Register: reading four words out of an address that is
        // not a frame is a host fault rather than a guest one, so nothing is
        // followed before it is checked.
        bool broken = false;
        // Phase one reads; phase two lands. Only the first may leave the run
        // the exception was raised on.
        bool crossing_ok = true;
        auto usable = [&](uint32_t fc, uint32_t from) -> bool {
            if ((fc & 3) != 0 ||
                memory.regionEnd(fc) < static_cast<uint64_t>(fc) + kSjLjFrameSize) {
                broken = true;
                if (err) {
                    char buf[128];
                    if (from)
                        snprintf(buf, sizeof buf,
                                 "guest unwind frame %#x links to %#x, which is "
                                 "not a frame", from, fc);
                    else
                        snprintf(buf, sizeof buf,
                                 "guest registered %#x as an unwind frame and it "
                                 "is not one", fc);
                    *err = buf;
                }
                return false;
            }
            // Searching may cross into an outer run's frames -- reading a
            // table changes nothing, and the handler is very often out there:
            // a guest inside @try calls something that comes back into the
            // guest, and the throw happens a slice deeper. Landing there is
            // what may not be done from here, because the native frames
            // between the two would be left with nothing to return to. See
            // the deferral below.
            if (!crossing_ok && stackOf(fc) != on) {
                broken = true;
                if (err) {
                    char buf[152];
                    snprintf(buf, sizeof buf,
                             "guest unwind reached %#x on slice %u while "
                             "cleaning up, and the raise was on slice %u",
                             fc, stackOf(fc), on);
                    *err = buf;
                }
                return false;
            }
            return true;
        };
        auto next = [&](uint32_t fc) -> uint32_t {
            const uint32_t prev = memory.read<uint32_t>(fc + kSjLjPrev);
            return prev && usable(prev, fc) ? prev : 0;
        };
        const uint32_t head = sjlj_top_;
        {
            static const bool watch = getenv("IOS32_UNWINDWATCH") != nullptr;
            if (__builtin_expect(watch, 0))
                NSLog(@"ios32: unwind: raising %s with chain top %#x (slice %u), "
                      @"raise on slice %u", sym.c_str(), head, stackOf(head), on);
        }
        if (head && !usable(head, 0)) return false;

        // Phase one: find the frame that means to catch this, without changing
        // anything. A raise searches; a resume already knows, because the
        // frame it is resuming from wrote the answer into the exception.
        uint32_t handler = 0;
        if (sym == "__Unwind_SjLj_Resume") {
            handler = memory.read<uint32_t>(exc + kUnwindExcPrivate2);
        } else {
            uint32_t fc = head;
            for (uint32_t steps = 0; fc; ++steps) {
                if (steps >= kSjLjMaxFrames) {
                    if (err) *err = "guest unwind frame list does not end";
                    return false;
                }
                uint32_t code = kUrcContinueUnwind;
                const uint32_t fn0 = memory.read<uint32_t>(fc + kSjLjPersonality);
                if (fn0) {
                    if (!personality(fn0, kUaSearchPhase, fc, &code)) return false;
                }
                // What the search actually walked. IOS32_UNWINDWATCH, because
                // "no frame catches" is a claim about every frame on the chain
                // and the only way to check it is to see them.
                {
                    static const bool watch = getenv("IOS32_UNWINDWATCH") != nullptr;
                    if (__builtin_expect(watch, 0)) {
                        // The resume address names the function: it is the
                        // frame's own landing-pad dispatch, inside it.
                        const uint32_t at = memory.read<uint32_t>(fc + kSjLjJbufPc);
                        NSLog(@"ios32: unwind: frame %#x slice %u lsda %#x "
                              @"site %d personality %#x resume %#x (the map has %s there) -> %u",
                              fc, stackOf(fc),
                              memory.read<uint32_t>(fc + kSjLjLsda),
                              static_cast<int32_t>(
                                  memory.read<uint32_t>(fc + kSjLjCallSite)),
                              fn0, at, interpreter.mapSays(at), code);
                    }
                }
                // One frame searched, and one guest call into its
                // personality routine to do it. See LibcBridge::unwindFrames.
                ++unwind_frames_;
                if (code == kUrcHandlerFound) { handler = fc; break; }
                if (code != kUrcContinueUnwind) {
                    if (err) {
                        char buf[128];
                        snprintf(buf, sizeof buf,
                                 "guest personality routine answered %u while "
                                 "searching frame %#x", code, fc);
                        *err = buf;
                    }
                    return false;
                }
                fc = next(fc);
                if (broken) return false;
            }
            // Nobody wants it. What that means depends on who asked: a guest
            // that called _Unwind_SjLj_RaiseException itself is owed an answer
            // and will call std::terminate on it, and the two that cannot
            // return -- objc_exception_throw and __cxa_throw -- end the run
            // here instead.
            if (!handler) {
                // Nothing caught it. This is what the whole of this used to do
                // for every ObjC throw.
                const bool objc_raise = sym == "_objc_exception_throw" ||
                                        sym == "_objc_exception_rethrow" ||
                                        foreign_rethrow;
                if (objc_raise || sym == "___cxa_throw") {
                    std::string what;
                    if (objc_raise) {
                        what = "guest threw an Objective-C exception "
                               "no frame catches";
                        const uint32_t obj =
                            memory.read<uint32_t>(exc + kObjcExcObject);
                        if (id o = (id)objc.objectFor(obj)) {
                            // The guest's own name for the class, not this
                            // side's. Where this ends up is the alert the
                            // launcher puts in front of the person -- see
                            // guestStopped -- and
                            // `ios32_<app>_<class>`
                            // names the emulator where the app named itself.
                            // The prefix is only there to keep two apps'
                            // classes apart in the one host runtime, and the
                            // guest never asked for it; see
                            // guestVisibleClassName, which is what
                            // NSStringFromClass has always answered with.
                            what += ": a " +
                                    objc.guestVisibleClassName(object_getClass(o));
                            // The class alone says almost nothing -- every one
                            // of these is "a NSException" -- and the two things
                            // that do say something are the name and the reason
                            // the raiser wrote. Only through the host's own
                            // accessors: this runs after the guest has stopped,
                            // so nothing here may re-enter it to ask a guest
                            // object anything. What the guest threw may be a
                            // class of its own below NSException -- and
                            // -isKindOfClass: would itself have been a question
                            // put to it -- so it is asked as an NSException is
                            // where -name and -reason are still NSException's,
                            // which return what it was raised with; one that
                            // answers either itself is named by its class
                            // alone. That, rather than reading the two ivars:
                            // an override is the guest saying what its reason
                            // is, and the ivar would put another in front of
                            // the person. The strings are the guest's as well,
                            // written only where they are a framework's. See
                            // framework_object.h.
                            if (ios32::frameworkMethodsOfKind(
                                    o, [NSException class],
                                    {@selector(name), @selector(reason)})) {
                                NSException* e = (NSException*)o;
                                auto told = [](id s, const char* none) -> std::string {
                                    if (!s) return none;
                                    if (const char* u = ios32::frameworkUTF8(s)) return u;
                                    return std::string("a ") + object_getClassName(s);
                                };
                                what += " " + told([e name], "(no name)") + ": " +
                                        told([e reason], "(no reason)");
                            }
                        }
                        heap_.free(exc);
                    } else {
                        // The same question for a C++ raise, where the type is
                        // the whole of what there is to say: the object is the
                        // guest's and asking it anything would mean running
                        // guest code after the run has stopped. Still mangled,
                        // because undoing that here would be a demangler in the
                        // middle of a death -- and the type is what says which
                        // `catch` should have taken this and did not, which is
                        // the likeliest reason to be reading the line.
                        what = "guest threw a C++ exception no frame catches: " +
                               rttiName(memory, memory.read<uint32_t>(
                                                 exc - kCxaHeaderSize +
                                                 kCxaExceptionType));
                        heap_.free(exc - kCxaHeaderSize);
                    }
                    // A framework's raise offered to the guest's handlers and
                    // taken by none of them is not a death: it is the failed
                    // send it has always been, and the caller says so. Nothing
                    // has been disturbed -- phase one only reads -- so this
                    // answers empty and leaves the report to the caller.
                    if (host_raise_) {
                        if (err) err->clear();
                        return false;
                    }
                    // On a device this is where the app ends: the uncaught
                    // handler runs and the process aborts. Told as a death so
                    // that it ends the same way here -- the launcher takes the
                    // session off the screen and says what happened, which is
                    // this emulator's shape of a crash. Stopping only the
                    // thread leaves whatever raised it on screen for ever,
                    // which is neither what a device does nor any use.
                    objc.noteGuestDeath(ObjCBridge::Death::Exception,
                                        what.c_str());
                    if (err) *err = what;
                    return false;
                }
                ret32(cpu, kUrcEndOfStack);
                return true;
            }
            memory.write<uint32_t>(exc + kUnwindExcPrivate1, 0);
            memory.write<uint32_t>(exc + kUnwindExcPrivate2, handler);
        }

        // The handler belongs to an outer run. Landing on it from here would
        // longjmp past the native frames that re-entered the guest -- the
        // framework call in the middle, and this side's own trampoline -- and
        // leave them on the host's stack with nothing to return to.
        //
        // So the exception waits. This run stops the way any stopped run does,
        // the trampoline hands its caller a zero, the framework returns
        // normally, and when the outer run is about to carry on this side
        // picks the exception back up and lands it then. That is later than a
        // real unwind, and one thing is genuinely different for it: the native
        // frames in between run their ordinary return path rather than being
        // unwound through. For -performSelector: there is nothing in that path
        // to matter, and it errs towards doing more cleanup than a real unwind
        // would, not less.
        //
        // Only deferred when the handler frame's routine is this side's, since
        // resuming has to ask it again from a place where the guest cannot be
        // called back into.
        if (handler && stackOf(handler) != on) {
            if (!Loader::isTrap(memory.read<uint32_t>(handler + kSjLjPersonality) & ~1u)) {
                if (err)
                    *err = "guest handler is behind a native frame and carries "
                           "its own personality routine, which this side cannot "
                           "ask again from outside the run";
                return false;
            }
            pending_exc_ = exc;
            pending_handler_ = handler;
            // Said rather than left blank. An empty refusal reads to the
            // dispatcher as "this bridge declines", and the run then stopped
            // on "no bridge for _objc_exception_throw" with the symbol filed
            // among the unimplemented ones -- which is the opposite of what
            // happened. Nothing logs this: ObjCBridge::callGuest recognises a
            // run stopped by a waiting exception and answers its caller the
            // way a return does.
            if (err) *err = "an exception is on its way to a handler in an "
                            "outer run";
            return false;
        }
        crossing_ok = false;

        // Phase two: walk the same frames again, this time letting each one
        // clean up, until one asks to be resumed into. A cleanup-only frame
        // asks for that too and calls back in through _Unwind_SjLj_Resume when
        // it is done, which is why this half is entered from three places.
        uint32_t fc = head;
        uint32_t code = kUrcContinueUnwind;
        for (uint32_t steps = 0; fc; ++steps) {
            if (steps >= kSjLjMaxFrames) {
                if (err) *err = "guest unwind frame list does not end";
                return false;
            }
            if (uint32_t fn = memory.read<uint32_t>(fc + kSjLjPersonality)) {
                const uint32_t action =
                    kUaCleanupPhase | (fc == handler ? kUaHandlerFrame : 0);
                if (!personality(fn, action, fc, &code)) return false;
                if (code == kUrcInstallContext) break;
                if (code != kUrcContinueUnwind) {
                    if (err) {
                        char buf[128];
                        snprintf(buf, sizeof buf,
                                 "guest personality routine answered %u while "
                                 "unwinding frame %#x", code, fc);
                        *err = buf;
                    }
                    return false;
                }
            }
            fc = next(fc);
            if (broken) return false;
        }
        // A frame said it would take this in phase one and then did not take it
        // in phase two. The real unwinder aborts here; there is nowhere left to
        // send the guest and no way to put the frames back.
        if (code != kUrcInstallContext) {
            if (err) *err = "guest unwind passed the frame that claimed the handler";
            return false;
        }
        // The frames between the raise and the handler are gone, and the
        // handler's own is the top again.
        sjlj_top_ = fc;
        cpu.r[7] = memory.read<uint32_t>(fc + kSjLjJbufFp);
        cpu.sp() = memory.read<uint32_t>(fc + kSjLjJbufSp);
        // The same mechanism longjmp uses two hundred lines down, for the same
        // reason: the guest carries on inside the frame that caught, not after
        // the call that threw. The Thumb bit the frame stored says which set
        // the landing pad is in: the image's map has read no branch to it.
        const uint32_t landing = memory.read<uint32_t>(fc + kSjLjJbufPc);
        interpreter.enterWhereAFrameSaid(landing);
        resume_ = landing & ~1u;
        return true;
    }
    }  // and on into case 177
