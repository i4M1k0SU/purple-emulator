// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: libgcc's arithmetic helpers, pthread's mutexes, keys and once, and malloc's family.
    // ---- the compiler's own helpers, first
    //
    // These are at the head of the chain rather than in topic order with the
    // rest, and the reason is what calls them: not the app, but the compiler
    // that built it. armv7 has no integer divide instruction and no way to
    // express a 64-bit divide, a double-to-int64 conversion or softfp
    // arithmetic inline, so every one of those operations in the guest's
    // source is a call to one of the names below. That makes them, structurally,
    // the highest-frequency imports any armv7 binary can have -- and they sat
    // at the very bottom of a chain of five hundred and forty-six symbol
    // comparisons, which is a walk of about 790 ns to answer "convert this
    // double to a u64".
    //
    // A guest's own profile says how much: IOS32_SYMHIST over --bench-mix
    // counts 961,714 calls to ___fixunsdfdi and 420,769 to ___udivdi3, and
    // --bench-import prices them at 930 and 901 ns each against 39 ns for
    // _malloc, which is near the head. That is over a second of a six-second
    // run spent walking past symbols the guest was never asking for. At the
    // head of the chain the same two cost 104 and 101 ns, --bench-mix's whole
    // bridge share falls from 182 ns a trap to 55, and the run goes from 6026
    // to 4499 ms. Other staged apps import the same names for the same reason.
    //
    // Every staged app's every moved symbol was run through the bridge before
    // and after with the same registers and the same guest memory, and each
    // answered identically -- 117 calls over 43 of these names across the nine
    // images under build/apps. The reordering is not a judgement call.
    //
    // Moving them is behaviour-preserving and was checked as such rather than
    // assumed: every test in this block is an exact match on a name beginning
    // with three underscores (or, for the VFP forms, one ending in "vfp"), and
    // none of the twenty names, nor any name ending in "vfp", is claimed by
    // any of the 546 comparisons this now jumps in front of. The prefix tests
    // among them -- _pthread_mutex_, _malloc, _CC_, _ctime, __Unwind_,
    // __ZNSt3__1 -- cannot match a ___ name either. The block reads only `a`,
    // `cpu`, `memory`, `range` and floatHelper, all of which are as they are at
    // the old position: nothing in the chain between the two places touches
    // the argument cursor except inside a match that would have returned.
    //
    // A compiler of this era emits calls to these rather than VFP instructions
    // even on a target that has the unit: the `vfp` suffix means the operands
    // travel in core registers, which is what the softfp calling convention
    // asks for, and only the arithmetic itself was meant to happen in floating
    // point. So they arrive here exactly like any other libgcc helper, and the
    // arithmetic is the host's instruction for the device's, under the
    // guest's mode.
    //
    // The whole block behind one test, because it is now in front of every
    // other symbol the chain answers and they must not pay for it: every name
    // below begins with three underscores, and Sym::helperPrefix answers that
    // from the word it took on arrival. Without the gate, hoisting cost malloc
    // 25 ns and strlen 28 ns a call -- which over their own call counts in the
    // same profile is most of what the move was worth.
    case 0: {
    if (__builtin_expect(sym.helperPrefix(), 0)) {
        if (sym.size() > 6 && sym.compare(sym.size() - 3, 3, "vfp") == 0) {
            const std::string op = sym.substr(3, sym.size() - 6);  // "___" and "vfp"
            // Each the one VFP instruction the device's helper is, under the
            // caller's FPSCR as the device's ran it: the guest's FZ, DN and
            // rounding mode in FPCR for the answer (FpGuestModeFor), and the
            // host's instruction (vfp_op) so that the flags it raises are that
            // instruction's alone. The loop's own answer is the same
            // instructions under the same mode (Interpreter::fastImport), and
            // this is the answer for the call that comes here instead -- the
            // first of an interpreter, every kFastTrapRun-th, one compiled
            // code makes -- which ran under the host's FPCR before, keeping a
            // denormal the loop flushed.
            FpGuestModeFor mode(cpu);
            // Single precision: two floats in r0 and r1.
            if (op == "addsf3") { const float x = a.nextf(); retf(cpu, vfp_op::add(x, a.nextf())); return true; }
            if (op == "subsf3") { const float x = a.nextf(); retf(cpu, vfp_op::sub(x, a.nextf())); return true; }
            if (op == "mulsf3") { const float x = a.nextf(); retf(cpu, vfp_op::mul(x, a.nextf())); return true; }
            if (op == "divsf3") { const float x = a.nextf(); retf(cpu, vfp_op::div(x, a.nextf())); return true; }
            if (op == "adddf3") { const double x = a.nextd(); retd(cpu, vfp_op::add(x, a.nextd())); return true; }
            if (op == "subdf3") { const double x = a.nextd(); retd(cpu, vfp_op::sub(x, a.nextd())); return true; }
            if (op == "muldf3") { const double x = a.nextd(); retd(cpu, vfp_op::mul(x, a.nextd())); return true; }
            if (op == "divdf3") { const double x = a.nextd(); retd(cpu, vfp_op::div(x, a.nextd())); return true; }
            // Comparisons answer the way the caller's conditional branch expects:
            // the ordered relations return 1 for true, and `ne` is the negation of
            // equality rather than a relation of its own, so an unordered pair
            // compares not-equal. Each is VCMP, its flags left in FPSCR as the
            // device's were (vfp_op::compareFlags), the answer read off them.
            {
                FloatCmp kind;
                bool vfp = false, single = false;
                if (floatCompareFor(sym.c_str(), &kind, &vfp, &single) && vfp) {
                    uint32_t nzcv;
                    if (single) {
                        const float x = a.nextf();
                        nzcv = vfp_op::compareFlags(x, a.nextf());
                    } else {
                        const double x = a.nextd();
                        nzcv = vfp_op::compareFlags(x, a.nextd());
                    }
                    vfp_op::leaveCompareFlags(cpu, nzcv);
                    ret32(cpu, vfp_op::compareAnswer(kind, nzcv));
                    return true;
                }
            }
            // Conversions: VCVT toward nought, saturating, a NaN nought.
            if (op == "extendsfdf2") { retd(cpu, vfp_op::extend(a.nextf())); return true; }
            if (op == "truncdfsf2") { retf(cpu, vfp_op::trunc(a.nextd())); return true; }
            if (op == "fixsfsi") { ret32(cpu, static_cast<uint32_t>(vfp_op::fix(a.nextf()))); return true; }
            if (op == "fixdfsi") { ret32(cpu, static_cast<uint32_t>(vfp_op::fix(a.nextd()))); return true; }
            if (op == "fixunssfsi") { ret32(cpu, vfp_op::fixuns(a.nextf())); return true; }
            if (op == "fixunsdfsi") { ret32(cpu, vfp_op::fixuns(a.nextd())); return true; }
            if (op == "floatsisf") {
                retf(cpu, vfp_op::floatSingle(static_cast<int32_t>(a.next())));
                return true;
            }
            if (op == "floatsidf") {
                retd(cpu, vfp_op::floatDouble(static_cast<int32_t>(a.next())));
                return true;
            }
            if (op == "floatunssisf") { retf(cpu, vfp_op::floatSingle(a.next())); return true; }
            if (op == "floatunssidf") { retd(cpu, vfp_op::floatDouble(a.next())); return true; }
            if (op == "negsf2") { retf(cpu, vfp_op::neg(a.nextf())); return true; }
            if (op == "negdf2") { retd(cpu, vfp_op::neg(a.nextd())); return true; }
        }

        // ---- libgcc integer helpers
        if (sym == "___divsi3" || sym == "___modsi3") {
            int32_t x = static_cast<int32_t>(a.next()), y = static_cast<int32_t>(a.next());
            int32_t v = y == 0 ? 0 : (sym == "___divsi3" ? x / y : x % y);
            ret32(cpu, static_cast<uint32_t>(v));
            return true;
        }
        if (sym == "___udivsi3" || sym == "___umodsi3") {
            uint32_t x = a.next(), y = a.next();
            ret32(cpu, y == 0 ? 0 : (sym == "___udivsi3" ? x / y : x % y));
            return true;
        }
        // A divisor of nought is a quotient of nought and the remainder the
        // device's (modByZero, umodByZero).
        if (sym == "___divdi3" || sym == "___moddi3") {
            int64_t x = static_cast<int64_t>(a.next64()), y = static_cast<int64_t>(a.next64());
            int64_t v = y == 0 ? (sym == "___divdi3" ? 0 : modByZero(x)) : (sym == "___divdi3" ? x / y : x % y);
            ret64(cpu, static_cast<uint64_t>(v));
            return true;
        }
        // Signed and unsigned are the same instruction sequence for a multiply --
        // the low 64 bits of the product do not depend on how the operands are
        // read -- so one arm answers both names. A guest can trap on this
        // within a second of its first scene.
        if (sym == "___muldi3" || sym == "___umuldi3") {
            uint64_t x = a.next64(), y = a.next64();
            ret64(cpu, x * y);
            return true;
        }
        // Every one of these begins with three underscores, so the chain pays four
        // character compares for a symbol that is not one. See floatHelper.
        if (sym.size() > 4 && sym[0] == '_' && sym[1] == '_' && sym[2] == '_' &&
            floatHelper(sym, a, cpu)) {
            return true;
        }
        if (sym == "___udivdi3" || sym == "___umoddi3") {
            uint64_t x = a.next64(), y = a.next64();
            ret64(cpu, y == 0 ? (sym == "___udivdi3" ? 0 : umodByZero(x)) : (sym == "___udivdi3" ? x / y : x % y));
            return true;
        }
        // Both at once, the remainder through the pointer after the two
        // operands (on the stack: the operands fill r0-r3). Not one a compiler
        // of this era calls, but libcompiler_rt exports it, an iPhone 5 hands
        // it to dlsym, and a divide by zero answers as the two above do.
        if (sym == "___udivmoddi4") {
            const uint64_t x = a.next64(), y = a.next64();
            const uint32_t rem = a.next();
            if (rem) {
                if (!range(rem, 8)) return bail(sym.c_str());
                memory.write<uint64_t>(rem, y == 0 ? umodByZero(x) : x % y);
            }
            ret64(cpu, y == 0 ? 0 : x / y);
            return true;
        }
        if (sym == "___fixunsdfdi") { ret64(cpu, static_cast<uint64_t>(a.nextd())); return true; }
        // ___fixdfdi, ___fixsfdi, ___fixunssfdi, ___floatdisf, ___floatundisf,
        // ___cmpdi2, ___ucmpdi2, ___divmodsi4 and ___udivmodsi4 are the
        // library's, which the interpreter's loop answers where the guest calls
        // one (rust/crates/ios32-interpreter/src/imports.rs).
        if (sym == "___floatundidf") { retd(cpu, static_cast<double>(a.next64())); return true; }
        // Signed, so the 64 bits have to be read as such before they are widened:
        // taken unsigned, every negative value arrives as something around 1.8e19.
        if (sym == "___floatdidf") {
            retd(cpu, static_cast<double>(static_cast<int64_t>(a.next64())));
            return true;
        }
    }
    }  // and on into case 1

    // Not reached through a trap: the ObjC bridge answers all five first
    // (dispatchGuestMutex), because mutual exclusion between guest contexts
    // needs to know which context is running and only that side does --
    // IOS32_GUEST_MUTEX=0 included, whose no-op, the arm m32run --gmutex
    // has to see lose, is answered there too. What is here is that no-op as
    // this bridge alone would give it, for a caller that asks LibcBridge by
    // name.
    case 1: {
    if (sym.compare(0, 15, "_pthread_mutex_") == 0 &&
        (sym == "_pthread_mutex_lock" || sym == "_pthread_mutex_unlock" ||
         sym == "_pthread_mutex_init" || sym == "_pthread_mutex_destroy" ||
         sym == "_pthread_mutex_trylock")) {
        a.next();
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 2
    // The attributes those mutexes have. Every guest mutex nests whatever its
    // type, so the type decides one thing only: whether another context's
    // unlock releases it, which a normal mutex on Darwin allows and the two
    // owner-checked types do not. So it is remembered, in the attribute
    // object itself and in Darwin's own layout for its first two words, and
    // pthread_mutex_init reads it back; see kMutexAttrSig. A C++ runtime that
    // cannot set up its attribute object gives up during static
    // initialisation, long before the app has a say, so every one of these
    // answers success for a type it knows.
    case 2: {
    if (sym == "_pthread_mutexattr_init") {
        const uint32_t attr = a.next();
        if (range(attr, 12)) {
            memory.write<uint32_t>(attr, kMutexAttrSig);
            memory.write<uint32_t>(attr + 4, 0);  // PTHREAD_MUTEX_DEFAULT, which is NORMAL
            memory.write<uint32_t>(attr + 8, 0);
        }
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_pthread_mutexattr_settype") {
        const uint32_t attr = a.next(), type = a.next();
        if (type > 2) {  // pthread answers its error as the result, not in errno
            ret32(cpu, EINVAL);
            return true;
        }
        if (!range(attr, 8)) return bail(sym.c_str());
        memory.write<uint32_t>(attr, kMutexAttrSig);
        memory.write<uint32_t>(attr + 4, type);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_pthread_mutexattr_gettype") {
        const uint32_t attr = a.next(), out = a.next();
        if (!range(attr, 8) || (out && !range(out, 4))) return bail(sym.c_str());
        const uint32_t type =
            memory.read<uint32_t>(attr) == kMutexAttrSig ? memory.read<uint32_t>(attr + 4) & 3 : 0;
        if (out) memory.write<uint32_t>(out, type);
        ret32(cpu, 0);
        return true;
    }
    if (sym == "_pthread_mutexattr_destroy" || sym == "_pthread_mutexattr_setprotocol" ||
        sym == "_pthread_mutexattr_setpshared" || sym == "_pthread_condattr_init" ||
        sym == "_pthread_condattr_destroy") {
        a.next();
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 3
    // Thread-local storage. The keys are counted rather than allocated, and a
    // value is filed under the context that set it (see getSpecific and
    // forgetThreadLocals). A key's destructor is kept, and run on a guest
    // thread's own host thread as it ends; see pthread_key_create below.
    // pthread_once, run as a tail call into the guest's own initialiser.
    //
    // Answering it with a bare zero and running nothing is the shape of bug
    // that costs the most to find: the library it was guarding is never set
    // up, and the whole price is paid much later and somewhere else -- see
    // fillGuestRuneLocale for what a half-built OpenCV looks like four screens
    // downstream. So the initialiser is really run.
    //
    // The control word is marked before the call rather than after, because an
    // initialiser that reaches pthread_once for its own control -- which is
    // what a recursive singleton does -- would otherwise never stop.
    //
    // Called and returned from, as std::call_once's is below, and then
    // answered zero. It used to be a tail call -- the guest resumed *at* the
    // initialiser, so that its return landed where the caller expected -- but
    // then pthread_once answered whatever the initialiser left in r0, and a
    // void function leaves anything there. A guest that checks the answer
    // reports an unknown error whose number is an address, and aborts.
    //
    // The sentinel is this bridge's own. pthread_once_t is opaque to the
    // guest, which only ever hands the address back here.
    case 3: {
    if (sym == "_pthread_once") {
        constexpr uint32_t kOnceDone = 0x1032DEADu;
        uint32_t control = a.next();
        uint32_t init = a.next();
        if (!control || !memory.isMapped(control)) {
            ret32(cpu, 22);  // EINVAL
            return true;
        }
        if (memory.read<uint32_t>(control) != kOnceDone) {
            memory.write<uint32_t>(control, kOnceDone);
            if (init) {
                uint64_t out = 0;
                std::string why;
                if (!objc.callGuestPointer(init, {}, {}, &out, &why)) {
                    if (err) *err = "pthread_once: " + why;
                    return false;
                }
            }
        }
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 4
    case 4: {
    if (sym == "_pthread_key_create") {
        uint32_t key = a.next();
        // Kept, and run when a thread with a value under the key ends: a
        // runtime keeps its per-thread record behind one and lets go of it
        // there. Mono registers each thread it starts in a list keyed by
        // pthread_self and takes it out in that destructor; with the
        // destructor never run, the next thread a recycled slot started had
        // the same pthread_self, mono_lls_insert found it already listed and
        // the worker asserted -- and the collector then spun for ever trying to
        // stop a thread that had long finished.
        const uint32_t destructor = a.next();
        if (key) {
            memory.write<uint32_t>(key, ++pthread_keys_);
            if (destructor) pthread_destructors_[pthread_keys_] = destructor;
        }
        ret32(cpu, 0);
        return true;
    }
    // A key by number rather than by allocation: the fixed slots Darwin keeps
    // for its own frameworks. libswiftCore's thread-local storage takes
    // __PTK_FRAMEWORK_SWIFT_KEY0 (100) this way inside a dispatch_once and
    // reads it inline afterwards; with no answer, a guest's first Swift view
    // ends in "no bridge for _pthread_key_init_np". The slot is already in
    // every context's TSD array, so there is nothing to make -- only to keep
    // pthread_key_create from handing the same number out later.
    if (sym == "_pthread_key_init_np") {
        const uint32_t key = a.next();
        const uint32_t destructor = a.next();  // run as pthread_key_create's are
        if (key >= ObjCBridge::kThreadTsdSlots) {
            ret32(cpu, 22);  // EINVAL
            return true;
        }
        if (pthread_keys_ < key) pthread_keys_ = key;
        if (destructor) pthread_destructors_[key] = destructor;
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 5
    case 5: {
    if (sym == "_pthread_key_delete") {
        // Every context's value for that key, because the key is what is being
        // destroyed and it belonged to all of them.
        const uint32_t key = a.next();
        if (getenv("IOS32_TSDWATCH"))
            NSLog(@"ios32: tsd key %u deleted from %#x", key, cpu.lr() & ~1u);
        for (auto it = pthread_values_.begin(); it != pthread_values_.end();) {
            if (static_cast<uint32_t>(it->first) == key)
                it = pthread_values_.erase(it);
            else
                ++it;
        }
        pthread_destructors_.erase(key);
        objc.clearTsdSlot(key);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 6
    case 6: {
    // The one body is setSpecific's, which the interpreter's loop calls too.
    if (sym == "_pthread_setspecific") {
        const uint32_t key = a.next();
        const uint32_t value = a.next();
        setSpecific(objc, memory, key, value, cpu.lr(), true);
        ret32(cpu, 0);
        return true;
    }
    }  // and on into case 7
    case 7: {
    // And getSpecific's.
    if (sym == "_pthread_getspecific") {
        uint32_t v = 0;
        getSpecific(objc, memory, a.next(), cpu.lr(), true, &v);
        ret32(cpu, v);
        return true;
    }
    }  // and on into case 8

    // ---- memory
    case 8: {
    if (sym == "_malloc") {
        uint32_t want = a.next();
        asking();
        uint32_t p = heap_.alloc(want, interpreter.freedJustNow());
        // A guest that does not check its own malloc turns an exhausted heap
        // into a null pointer several frames away from here. Say so once.
        if (!p && want &&
            oom_reports_.fetch_add(1, std::memory_order_relaxed) < 8) {
            NSLog(@"ios32: guest malloc(%u) failed; %u of %u bytes handed out, "
                   "%zu free blocks",
                  want, heap_.used(), heap_.capacity(), heap_.freeBlocks());
        }
        ret32(cpu, p);
        return true;
    }
    }  // and on into case 9
    case 9: {
    if (sym == "_calloc") {
        uint32_t n = a.next(), sz = a.next();
        uint64_t total = static_cast<uint64_t>(n) * sz;
        asking();
        uint32_t p = total > UINT32_MAX
                         ? 0
                         : heap_.alloc(static_cast<uint32_t>(total), interpreter.freedJustNow());
        if (p) {
            // The whole block the device would have handed out, slack and all:
            // iOS's tiny and small zones clear the rounded size, not the size
            // asked for. A guest's TBXML writes its 101st element into the
            // slack of a 100-element calloc and reads that element's unwritten
            // fields as null -- its first attribute, its first child. Cleared
            // only to the bytes asked for, they hold whatever the block's last
            // owner left, and a walk follows one of them out of the heap.
            const uint32_t clear = clearedBytes(static_cast<uint32_t>(total));
            uint8_t* block = range(p, clear);
            if (overflow) return bail("calloc");
            memset(block, 0, clear);
        }
        ret32(cpu, p);
        return true;
    }
    }  // and on into case 10
    // reallocf differs from realloc in one thing and it is the thing its
    // callers use it for: a failed grow frees the old block instead of leaving
    // the caller holding it. Getting that wrong either way is a leak or a
    // double free, so it is spelled out rather than aliased.
    case 10: {
    if (sym == "_realloc" || sym == "_reallocf") {
        uint32_t p = a.next(), sz = a.next();
        // Where a big one came from. GuestHeap says the arena moved and by how
        // much; only this side of the call knows who asked. A guest can grow
        // one block 1, 2, 4 ... 512 MB in place -- a doubling buffer whose
        // block happens to be last in the arena, so it never moves and never
        // passes through the allocator -- and then ask for a gigabyte. Which
        // buffer that is is the whole question, and the return address is the
        // answer.
        if (sz >= 1024u * 1024u) {
            static uint32_t said = 0;
            if (++said <= 32) {
                NSLog(@"ios32: realloc to %u bytes (%.1f MB) of %#x; from %#x%s",
                      sz, sz / 1048576.0, p, cpu.lr() & ~1u,
                      objc.guestCallChain(cpu.r[7]).c_str());
            }
        }
        asking();
        uint32_t q = heap_.realloc(p, sz);
        if (!q && p && sz && sym == "_reallocf") heap_.free(p);
        ret32(cpu, q);
        return true;
    }
    }  // and on into case 11
    case 11: {
    if (sym == "_free") {
        uint32_t p = a.next();
        asking();
        heap_.free(p, interpreter.freedJustNow());
        return true;
    }
    }  // and on into case 12

    // ---- malloc zones, which here are one more name for that heap
    //
    // A zone on the device is a whole separate allocator with its own pages,
    // and the reason to make one is usually to be able to throw the lot away
    // at once or to keep an allocation pattern out of the default zone's way.
    // Neither is a thing this side can offer: there is one guest window and
    // one GuestHeap over it, every guest pointer has to come out of that
    // window, and a second allocator would be the same arena under another
    // name. So it is answered as the same arena under another name, and
    // malloc_zone_malloc is malloc.
    //
    // The token the guest is given is a real malloc_zone_t's worth of guest
    // memory, with its function members filled in. Every one of them takes
    // the zone first, and so does the public call of the same job --
    // zone->malloc(zone, size) is malloc_zone_malloc(zone, size) -- so each
    // slot is that call's trap. The two with no public twin (size and
    // free_definite_size) and pressure_relief get names of their own below.
    // They were zero, and the guest that calls through the struct rather than
    // the functions is sqlite: on Apple builds its allocator is
    // _sqliteZone_->malloc and ->size, and a guest that opens a database
    // branches to zero there.
    //
    // malloc_destroy_zone therefore does not destroy anything. Freeing every
    // block a zone ever handed out is exactly what this cannot do without
    // per-zone bookkeeping, and doing it wrongly would free memory the guest
    // still holds; leaving the blocks alive costs the arena and nothing else.
    case 12: {
    if (sym.compare(0, 7, "_malloc") == 0 &&
        (sym == "_malloc_default_zone" || sym == "_malloc_create_zone" ||
         sym == "_malloc_default_purgeable_zone" || sym == "_malloc_destroy_zone" ||
         sym == "_malloc_set_zone_name" || sym == "_malloc_get_zone_name" ||
         sym == "_malloc_zone_malloc" || sym == "_malloc_zone_calloc" ||
         sym == "_malloc_zone_valloc" || sym == "_malloc_zone_realloc" ||
         sym == "_malloc_zone_free" || sym == "_malloc_zone_from_ptr" ||
         sym == "_malloc_zone_batch_malloc" || sym == "_malloc_zone_batch_free" ||
         sym == "_malloc_zone_register" || sym == "_malloc_zone_unregister" ||
         sym == "_malloc_zone_memalign" || sym == "_malloc_zone_ios32_size" ||
         sym == "_malloc_zone_ios32_free_definite_size" ||
         sym == "_malloc_zone_ios32_pressure_relief")) {
        // Seventeen words is what a malloc_zone_t of version 8 is, the iOS 6
        // one; the name pointer is the tenth of them. Sized generously because
        // the struct grew a member at a time over the years and a guest that
        // stores through a slot past the end of a short block would be writing
        // on the block behind it.
        constexpr uint32_t kZoneSize = 128;
        constexpr uint32_t kZoneName = 36;
        constexpr uint32_t kZoneVersion = 52;
        auto& zone = string_cells_["\1malloc_zone"];
        if (!zone) {
            zone = heap_.alloc(kZoneSize);
            if (zone) {
                memset(memory.host(zone), 0, kZoneSize);
                static const std::pair<uint32_t, const char*> kSlots[] = {
                    {8, "_malloc_zone_ios32_size"},
                    {12, "_malloc_zone_malloc"},
                    {16, "_malloc_zone_calloc"},
                    {20, "_malloc_zone_valloc"},
                    {24, "_malloc_zone_free"},
                    {28, "_malloc_zone_realloc"},
                    {32, "_malloc_destroy_zone"},
                    {40, "_malloc_zone_batch_malloc"},
                    {44, "_malloc_zone_batch_free"},
                    {56, "_malloc_zone_memalign"},
                    {60, "_malloc_zone_ios32_free_definite_size"},
                    {64, "_malloc_zone_ios32_pressure_relief"},
                };
                for (const auto& [at, name] : kSlots) {
                    memory.write<uint32_t>(zone + at,
                                        interpreter.loaderRef().trapForSymbol(name));
                }
                memory.write<uint32_t>(zone + kZoneVersion, 8);
                // Named as the device's default zone is named: malloc_get_zone_name
                // of malloc_default_zone() is "DefaultMallocZone" on an iPhone 5
                // on iOS 9.0.2 (libc.malloc.default_zone), where this answered
                // NULL. One string, the guest's, for the life of the session;
                // malloc_set_zone_name puts another in its place.
                if (const uint32_t name = objc.guestCString("DefaultMallocZone"))
                    memory.write<uint32_t>(zone + kZoneName, name);
            }
        }
        if (sym == "_malloc_default_zone" || sym == "_malloc_create_zone" ||
            sym == "_malloc_default_purgeable_zone") {
            if (sym == "_malloc_create_zone") { a.next(); a.next(); }
            ret32(cpu, zone);
            return true;
        }
        if (sym == "_malloc_destroy_zone") {
            a.next();
            return true;
        }
        // A zone the guest built itself, offered to the system's list so that
        // malloc_zone_from_ptr and the introspection walkers can find it.
        // There is no list here -- one arena, one zone -- so there is nothing
        // to add it to, and the guest goes on calling through its own struct
        // as it always meant to. Three apps of the corpus register one at
        // launch, and unbridged the call stopped the thread that made it.
        if (sym == "_malloc_zone_register" || sym == "_malloc_zone_unregister") {
            a.next();
            return true;
        }
        if (sym == "_malloc_set_zone_name") {
            a.next();
            // Copied, as the real one copies it: the caller is entitled to
            // free the name it passed, and a guest reading zone->zone_name
            // afterwards has to find characters rather than whatever took
            // their place.
            std::string name = gstr(a.next());
            uint32_t held = objc.guestCString(name.c_str());
            if (zone && held) memory.write<uint32_t>(zone + kZoneName, held);
            return true;
        }
        if (sym == "_malloc_get_zone_name") {
            a.next();
            ret32(cpu, zone ? memory.read<uint32_t>(zone + kZoneName) : 0);
            return true;
        }
        // The one call in the family that names a pointer instead of a zone,
        // so its argument is read before the zone is stepped over below.
        if (sym == "_malloc_zone_from_ptr") {
            // Zero for a pointer this heap never handed out, which is what the
            // real one says about a pointer no zone owns.
            uint32_t p = a.next();
            ret32(cpu, heap_.blockSize(p) ? zone : 0);
            return true;
        }
        // Everything a zone is actually asked to do, which is what malloc,
        // calloc, realloc and free already do -- the zone argument is dropped
        // because there is only ever the one.
        a.next();
        if (sym == "_malloc_zone_ios32_size") {
            // zone->size, which is malloc_size's answer, and zero for a pointer
            // the zone does not own -- which is how the real one says so.
            uint32_t p = a.next();
            uint32_t got = heap_.blockSize(p);
            if (!got) got = objc.allocGuestBlockSize(p);
            ret32(cpu, got);
            return true;
        }
        if (sym == "_malloc_zone_ios32_pressure_relief") {
            a.next();
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_malloc_zone_memalign") {
            // As posix_memalign: a block of its own on the boundary, as the
            // device's szone_memalign made one (GuestHeap::memalignBlock).
            uint32_t alignment = a.next(), size = a.next();
            if (!alignment || (alignment & (alignment - 1))) { ret32(cpu, 0); return true; }
            asking();
            ret32(cpu, heap_.memalign(alignment, size));
            return true;
        }
        if (sym == "_malloc_zone_free" ||
            sym == "_malloc_zone_ios32_free_definite_size") {
            uint32_t p = a.next();
            asking();
            heap_.free(p, interpreter.freedJustNow());
            return true;
        }
        if (sym == "_malloc_zone_realloc") {
            uint32_t p = a.next(), sz = a.next();
            asking();
            uint32_t q = heap_.realloc(p, sz);
            ret32(cpu, q);
            return true;
        }
        if (sym == "_malloc_zone_batch_malloc") {
            uint32_t size = a.next(), out = a.next(), want = a.next();
            uint32_t made = 0;
            if (out && range(out, static_cast<uint64_t>(want) * 4)) {
                for (; made < want; ++made) {
                    uint32_t p = heap_.alloc(size);
                    if (!p) break;
                    memory.write<uint32_t>(out + made * 4, p);
                }
            }
            ret32(cpu, made);
            return true;
        }
        if (sym == "_malloc_zone_batch_free") {
            uint32_t list = a.next(), n = a.next();
            if (list && range(list, static_cast<uint64_t>(n) * 4)) {
                for (uint32_t i = 0; i < n; ++i)
                    heap_.free(memory.read<uint32_t>(list + i * 4));
            }
            return true;
        }
        const bool clearing = sym == "_malloc_zone_calloc";
        const bool paged = sym == "_malloc_zone_valloc";
        uint32_t n = a.next(), sz = clearing ? a.next() : 1;
        uint64_t total = static_cast<uint64_t>(n) * sz;
        // valloc is a block of its own on a page, as malloc's own valloc is
        // (GuestHeap::valloc).
        asking();
        uint32_t p = total > UINT32_MAX ? 0
                     : paged            ? heap_.valloc(static_cast<uint32_t>(total))
                                        : heap_.alloc(static_cast<uint32_t>(total),
                                                      interpreter.freedJustNow());
        if (p && clearing) {
            // Slack and all, as calloc does; see there.
            const uint32_t clear = clearedBytes(static_cast<uint32_t>(total));
            uint8_t* block = range(p, clear);
            if (overflow) return bail(sym.c_str());
            memset(block, 0, clear);
        }
        ret32(cpu, p);
        return true;
    }
    }  // and on into case 13
