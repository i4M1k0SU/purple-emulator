// Part of core/src/bridge/objc_bridge.mm: addGuestMethod(), block and function signatures, and blocks crossing in both directions.
bool ObjCBridge::encodingReturnsStret(const std::string& enc) {
    // The return type is the head of a method encoding, behind whatever
    // qualifiers the compiler put in front of it. A struct or a union wider
    // than a register comes back through a hidden first argument on armv7,
    // and that -- not the name of the type -- is what objc_msgSend_stret is.
    //
    // Wider in the guest, which is where the caller was compiled: a struct of
    // one pointer or one NSInteger is eight bytes here and a register there.
    // And one that fits a register comes back through the hidden argument
    // all the same unless it is integer-like -- a struct of two shorts or of
    // one float does. See returnedThroughPointer.
    size_t i = 0;
    while (i < enc.size() && strchr("rnNoORV", enc[i])) ++i;
    if (i >= enc.size() || (enc[i] != '{' && enc[i] != '(')) return false;
    uint32_t guest_size = 0;
    if (!guestTypeExtent(enc.c_str() + i, &guest_size, nullptr)) {
        // One this side cannot lay out the guest's way: its own measure.
        NSUInteger size = 0, align = 0;
        NSGetSizeAndAlignment(enc.c_str() + i, &size, &align);
        guest_size = static_cast<uint32_t>(size);
    }
    return returnedThroughPointer(enc.c_str() + i, guest_size);
}

bool ObjCBridge::addGuestMethod(void* target_v, const char* name,
                                const std::string& enc, uint32_t imp,
                                uint32_t block, bool replace) {
    Class target = (Class)target_v;
    if (!class_realm_) return false;  // nothing has classes yet, so nothing to add to
    SEL sel = sel_registerName(name);
    const std::pair<const void*, const void*> key{(const void*)target, (const void*)sel};
    // What was there, for a refusal to put back. See the end.
    auto was_imp = guest_imps_.find(key);
    const bool had_imp = was_imp != guest_imps_.end();
    const uint32_t old_imp = had_imp ? was_imp->second : 0;
    auto was_block = guest_imp_blocks_.find(key);
    const bool had_block = was_block != guest_imp_blocks_.end();
    const uint32_t old_block = had_block ? was_block->second : 0;
    // class_addMethod refuses a selector the class implements itself, and a
    // class this session registered implements everything it has an entry for
    // here. Refused before anything is touched, because the trampoline below
    // that the realm already holds for it is the class's own method's, and
    // re-aiming that is a replacement the guest did not ask for.
    //
    // Soomla Traceback swizzles -[AppsFlyerTracker setDelegate:] by adding the
    // original under its own selector, then adding its hook under setDelegate:
    // and exchanging only if that add is refused. The add answered YES and
    // re-aimed setDelegate:'s trampoline at the hook, so the "added" branch put
    // the hook under the hook's own name as well, and the first setDelegate:
    // called itself until the main stack was gone.
    if (!replace) {
        bool own = had_imp;
        // And a class whose own list holds something other than what the
        // realm would re-aim: a framework method, left alone by every session.
        auto realm_t = static_cast<ClassRealm*>(class_realm_)->imps.find(key);
        if (!own && realm_t != static_cast<ClassRealm*>(class_realm_)->imps.end()) {
            unsigned n = 0;
            Method* list = class_copyMethodList(target, &n);
            for (unsigned i = 0; i < n && !own; ++i) {
                own = method_getName(list[i]) == sel &&
                      method_getImplementation(list[i]) != (IMP)realm_t->second->code;
            }
            free(list);
        }
        if (own) return false;
    }
    noteGuestImpSelector(key.second);
    guest_imps_[key] = imp;
    // A guest method on a framework class is reached with the framework's own
    // instances, which arrive as handles, and the send path takes a handle
    // receiver of a guest method for the leftover of a finished session
    // unless the class is in this set -- the registration a category, a
    // method_setImplementation and a tweak's hook already make. class_addMethod
    // made none: a guest that adds a -substringToIndex: of its own to the
    // string classes and exchanges it in had every substring of a constant
    // string declined as stale and answered nil, and WebKit's key-value
    // observation of that nil key took the launcher down.
    if (!isSynthesisedClass((const void*)target) && !class_isMetaClass(target))
        category_hosts_.insert((const void*)target);
    // Whether this implementation is a block, recorded beside it: the
    // guest-to-guest branch below reads the pair together and a stale entry
    // from an earlier launch would send a plain function a block it never had.
    if (block) guest_imp_blocks_[key] = block;
    else guest_imp_blocks_.erase(key);
    ClassRealm& realm = *static_cast<ClassRealm*>(class_realm_);

    // The class is already standing when this arrives, so a trampoline the
    // realm holds for the selector is one an earlier launch installed on it and
    // re-aiming is the whole of what this launch needs -- the same reasoning as
    // the method list's, one method at a time.
    auto known = realm.imps.find({(const void*)target, (const void*)sel});
    if (known != realm.imps.end()) {
        known->second->bridge = this;
        known->second->guest_imp = imp;
        known->second->imp_block = block;
        ++trampolines_;
        // A replacement on a framework class, which the last session's
        // shutdown put back: the trampoline is still the realm's, but the
        // class no longer points at it. Installed again, and what it displaces
        // written down again, on the same terms as the first time below.
        if (replace) {
            Method m = class_getInstanceMethod(target, sel);
            IMP now = m ? method_getImplementation(m) : nullptr;
            if (now != (IMP)known->second->code) {
                noteDisplaced(target, (const void*)sel, (void*)now);
                class_replaceMethod(target, sel, (IMP)known->second->code,
                                    known->second->encoding.c_str());
            }
        }
        return true;
    }

    // What the caller will really pass, where anything native knows: a method
    // added at run time is overwhelmingly one the framework itself is going to
    // send, which is exactly the case where the guest's own 32-bit widths
    // cannot say what it means.
    const char* native_enc = nullptr;
    if (Method m = class_getInstanceMethod(class_getSuperclass(target), sel)) {
        native_enc = method_getTypeEncoding(m);
    }
    // A replacement is standing on a method that already exists, so the class
    // itself is the better authority than its superclass -- the encoding being
    // displaced is the one every caller already agreed on.
    if (replace && !native_enc) {
        if (Method m = class_getInstanceMethod(target, sel)) {
            native_enc = method_getTypeEncoding(m);
        }
    }
    auto* t = new Trampoline();
    t->bridge = this;
    t->guest_imp = imp;
    t->imp_block = block;
    t->selector = name;
    t->encoding = native_enc ? std::string(native_enc) : hostAgreedEncoding(enc, name);
    if (t->encoding.empty()) t->encoding = encodingFromShape(target, name);
    t->guest_encoding = enc;
    // class_addMethod refuses when the class implements the selector itself --
    // which is precisely the case a hook is for -- and refused silently, so
    // guest_imps_ held the replacement while the class kept its own and only
    // sends that came through this bridge ever saw the new one.
    const auto install = [&] {
        if (!prepareTrampoline(t, 2)) return false;
        if (replace) {
            // What it displaces, so that the session can put it back. A
            // swizzle of a framework class -- method_setImplementation arrives
            // here -- otherwise outlived the session that made it: an
            // A/B-testing SDK replaces +[UIViewController allocWithZone:], and
            // after the session ended the launcher's own UIHostingController
            // was allocated through the dead session's trampoline, given nil,
            // and the launcher died in SwiftUI. Recorded where a category's
            // displaced methods are, which is also what a call arriving after
            // the session consults for the original. See noteDisplaced.
            if (Method m = class_getInstanceMethod(target, sel)) {
                noteDisplaced(target, (const void*)sel, (void*)method_getImplementation(m));
            }
            class_replaceMethod(target, sel, (IMP)t->code, t->encoding.c_str());
            return true;
        }
        // An addition displaces something too, where the class inherits the
        // selector: what answered it before was the superclass's, and after
        // the session it would be this trampoline instead. An A/B-testing SDK
        // adds +allocWithZone: to UIViewController's metaclass -- added, not
        // replaced, because that metaclass inherits NSObject's -- and the
        // launcher's next UIHostingController was allocated through it once the
        // session had gone. Written down as the inherited implementation, which
        // the shutdown puts in its place.
        Class up = class_getSuperclass(target);
        IMP inherited = up && class_getInstanceMethod(up, sel)
                            ? class_getMethodImplementation(up, sel)
                            : nullptr;
        if (class_addMethod(target, sel, (IMP)t->code, t->encoding.c_str()) == NO) return false;
        if (inherited) noteDisplaced(target, (const void*)sel, (void*)inherited);
        return true;
    };
    if (t->encoding.empty() || !install()) {
        ++trampolines_failed_;
        NSLog(@"ios32: cannot add %s to %s (%s)", name, class_getName(target),
              t->encoding.c_str());
        if (t->closure) ffi_closure_free(t->closure);
        delete t;
        // And the table back as it was, because the class is. A refused
        // class_addMethod is the first half of the commonest swizzle there
        // is -- add, and if the class already has one, method_setImplementation
        // and keep what it answers as the original -- and the answer is
        // displacedImplementation's, which reads this table first. Left
        // holding the refused IMP, it handed the replacement back as the
        // original: an A/B-testing SDK hooks -[UIView setNeedsDisplay] that way
        // and its hook called itself until the stack ran out, on the first
        // label that drew.
        if (had_imp) guest_imps_[key] = old_imp;
        else guest_imps_.erase(key);
        if (had_block) guest_imp_blocks_[key] = old_block;
        else guest_imp_blocks_.erase(key);
        return false;
    }
    // Which side it went on, asked rather than assumed: a class method and an
    // instance method of the same name are different methods, and a line that
    // says `-` whatever it was given cannot tell you the guest put one where
    // the other belonged. Realm adds +className to each of its model classes
    // and reads it back with a class send.
    NSLog(@"ios32: added %c[%s %s] (%s) at run time",
          class_isMetaClass(target) ? '+' : '-', class_getName(target), name,
          t->encoding.c_str());
    realm.imps[{(const void*)target, (const void*)sel}] = t;
    realm.by_code[t->code] = t;
    ++trampolines_;
    return true;
}

namespace {

// The 32-bit Block_literal the guest's compiler emits: isa, flags, reserved,
// invoke, descriptor, and then whatever the block captured.
constexpr uint32_t kGuestBlockHeader = 20;
constexpr uint32_t kBlockHasCopyDispose = 1u << 25;
constexpr uint32_t kBlockHasSignature = 1u << 30;
constexpr int32_t kBlockIsGlobal = 1 << 28;
// The runtime's own bits of a heap block's flags, and of a moved __block
// variable's: the count, two to a reference, the bit below it that says the
// last one has gone, and BLOCK_NEEDS_FREE (BLOCK_BYREF_NEEDS_FREE, the same
// bit). See block_counts.mm.
constexpr uint32_t kBlockDeallocating = 1u;
constexpr uint32_t kBlockRefcountMask = 0xfffeu;
constexpr uint32_t kBlockRefcountOne = 2u;
constexpr uint32_t kBlockNeedsFree = 1u << 24;

// One more reference, unless the word is not a live heap block or variable --
// not ours, or at nought and on its way out -- or is latched at the top, as
// the runtime latches one it can no longer count. Atomic, because a host
// copy of a wrapper takes its reference on whatever thread the framework
// copies it on.
bool countGuestBlockUp(GuestMemory& memory, uint32_t flags_at) {
    for (;;) {
        const uint32_t old = memory.read<uint32_t>(flags_at);
        if (!(old & kBlockNeedsFree) || (old & kBlockDeallocating) ||
            !(old & kBlockRefcountMask))
            return false;
        if ((old & kBlockRefcountMask) == kBlockRefcountMask) return true;
        if (memory.compareExchange<uint32_t>(flags_at, old, old + kBlockRefcountOne)) return true;
    }
}

// The shape of a block that says nothing about its own shape.
//
// The signature is optional in the ABI and a literal compiled without it
// carries only its invoke, so the only remaining authority is the method the
// block is on its way to. Two collections spell the same selector differently
// -- an NSSet block takes no index where an NSArray block does -- so a name
// whose answer depends on the receiver is deliberately not here: refusing says
// what went wrong, and guessing calls the guest with the arguments of some
// other method.
const char* blockSignatureFor(const char* selector) {
    if (!selector) return nullptr;
    static const struct { const char* selector; const char* signature; } kKnown[] = {
        {"enumerateKeysAndObjectsUsingBlock:", "v@?@@^c"},
        // NSRange is the case this table exists for now as well as the case it
        // was written for. The guest's own descriptor spells it {_NSRange=II}
        // -- two 32-bit words, one register on arm64 -- and Foundation passes
        // {_NSRange=QQ}, which is two. Everything after it then comes out of
        // the wrong register: `BOOL *stop` was read as the range's *length*,
        // 19, and the trampoline dereferenced it. See makeBlockTrampoline,
        // where this is preferred over what the block says about itself.
        {"enumerateByteRangesUsingBlock:", "v@?^v{_NSRange=QQ}^c"},
        {"animateWithDuration:animations:", "v@?"},
        // Two blocks, and the shape is the completion's, as the rule below has
        // it: the animations block ignores the BOOL it is not given a use for,
        // and a completion called without one reads `finished` out of a
        // register nobody set.
        {"animateWithDuration:animations:completion:", "v@?c"},
        {"animateWithDuration:delay:options:animations:completion:", "v@?c"},
        {"dismissViewControllerAnimated:completion:", "v@?"},
        // The rest of the SDK that takes a block whose shape the selector
        // settles, for the compilers of 2010 that wrote no signature. A guest
        // that observes with -addObserverForName:object:queue:usingBlock: has
        // its block go to NSNotificationCenter as nil, which raises. Where one
        // selector takes two blocks the shape is the one with more arguments: a
        // block called with an argument it does not read ignores it, and one
        // that reads an argument it was not given reads a register nobody set.
        // NSUInteger and NSInteger are spelled at today's width, as above: the
        // framework is the caller.
        {"addObserverForName:object:queue:usingBlock:", "v@?@"},
        {"enumerateKeysAndObjectsWithOptions:usingBlock:", "v@?@@^c"},
        {"keysOfEntriesPassingTest:", "c@?@@^c"},
        {"keysOfEntriesWithOptions:passingTest:", "c@?@@^c"},
        {"keysSortedByValueUsingComparator:", "q@?@@"},
        {"keysSortedByValueWithOptions:usingComparator:", "q@?@@"},
        {"indexOfObjectPassingTest:", "c@?@Q^c"},
        {"indexOfObjectWithOptions:passingTest:", "c@?@Q^c"},
        {"indexesOfObjectsPassingTest:", "c@?@Q^c"},
        {"indexesOfObjectsWithOptions:passingTest:", "c@?@Q^c"},
        {"objectsPassingTest:", "c@?@^c"},
        {"objectsWithOptions:passingTest:", "c@?@^c"},
        {"sortedArrayUsingComparator:", "q@?@@"},
        {"sortedArrayWithOptions:usingComparator:", "q@?@@"},
        {"sortUsingComparator:", "q@?@@"},
        {"sortWithOptions:usingComparator:", "q@?@@"},
        {"enumerateIndexesUsingBlock:", "v@?Q^c"},
        {"enumerateIndexesWithOptions:usingBlock:", "v@?Q^c"},
        {"indexPassingTest:", "c@?Q^c"},
        {"indexesPassingTest:", "c@?Q^c"},
        {"enumerateRangesUsingBlock:", "v@?{_NSRange=QQ}^c"},
        {"enumerateLinesUsingBlock:", "v@?@^c"},
        {"enumerateSubstringsInRange:options:usingBlock:",
         "v@?@{_NSRange=QQ}{_NSRange=QQ}^c"},
        {"enumerateAttributesInRange:options:usingBlock:", "v@?@{_NSRange=QQ}^c"},
        {"enumerateAttribute:inRange:options:usingBlock:", "v@?@{_NSRange=QQ}^c"},
        {"enumerateMatchesInString:options:range:usingBlock:", "v@?@Q^c"},
        {"addOperationWithBlock:", "v@?"},
        {"blockOperationWithBlock:", "v@?"},
        {"addExecutionBlock:", "v@?"},
        {"setCompletionBlock:", "v@?"},
        {"performBlock:", "v@?"},
        {"performBlockAndWait:", "v@?"},
        {"beginBackgroundTaskWithExpirationHandler:", "v@?"},
        {"setKeepAliveTimeout:handler:", "v@?"},
        {"presentViewController:animated:completion:", "v@?"},
        {"transitionWithView:duration:options:animations:completion:", "v@?c"},
        {"transitionFromView:toView:duration:options:completion:", "v@?c"},
        {"performBatchUpdates:completion:", "v@?c"},
        {"requestRecordPermission:", "v@?c"},
        {"requestAccessForMediaType:completionHandler:", "v@?c"},
        {"requestAccessToEntityType:completion:", "v@?c@"},
        // A function's and not a method's, under its name: a C++ bool.
        {"ABAddressBookRequestAccessWithCompletion:", "v@?B@"},
        {"requestAccessToAccountsWithType:withCompletionHandler:", "v@?c@"},
        {"requestAccessToAccountsWithType:options:completion:", "v@?c@"},
        {"performRequestWithHandler:", "v@?@@@"},
        {"sendAsynchronousRequest:queue:completionHandler:", "v@?@@@"},
        {"exportAsynchronouslyWithCompletionHandler:", "v@?"},
        {"loadValuesAsynchronouslyForKeys:completionHandler:", "v@?"},
        {"addBoundaryTimeObserverForTimes:queue:usingBlock:", "v@?"},
        {"reverseGeocodeLocation:completionHandler:", "v@?@@"},
        {"geocodeAddressString:completionHandler:", "v@?@@"},
        {"geocodeAddressDictionary:completionHandler:", "v@?@@"},
        {"startAccelerometerUpdatesToQueue:withHandler:", "v@?@@"},
        {"startGyroUpdatesToQueue:withHandler:", "v@?@@"},
        {"startMagnetometerUpdatesToQueue:withHandler:", "v@?@@"},
        {"startDeviceMotionUpdatesToQueue:withHandler:", "v@?@@"},
        {"startDeviceMotionUpdatesUsingReferenceFrame:toQueue:withHandler:", "v@?@@"},
        // ALAssetsLibrary, whose result and failure blocks share a selector:
        // the failure block's one argument is the result block's first.
        {"assetForURL:resultBlock:failureBlock:", "v@?@"},
        {"groupForURL:resultBlock:failureBlock:", "v@?@"},
        {"enumerateGroupsWithTypes:usingBlock:failureBlock:", "v@?@^c"},
        {"enumerateAssetsUsingBlock:", "v@?@Q^c"},
        {"enumerateAssetsWithOptions:usingBlock:", "v@?@Q^c"},
        {"writeImageToSavedPhotosAlbum:orientation:completionBlock:", "v@?@@"},
        {"writeImageToSavedPhotosAlbum:metadata:completionBlock:", "v@?@@"},
        {"writeImageDataToSavedPhotosAlbum:metadata:completionBlock:", "v@?@@"},
        {"writeVideoAtPathToSavedPhotosAlbum:completionBlock:", "v@?@@"},
        // The other stores answered as refused (standins_privacy.mm), for a
        // literal that carries no signature: each name has one shape in
        // every framework that uses it, the status of +requestAuthorization:
        // an NSInteger in all four.
        {"requestAuthorization:", "v@?q"},
        {"requestSiriAuthorization:", "v@?q"},
        {"requestAccessForEntityType:completionHandler:", "v@?c@"},
        {"fetchRemindersMatchingPredicate:completion:", "v@?@"},
        {"queryActivityStartingFromDate:toDate:toQueue:withHandler:", "v@?@@"},
        {"queryStepCountStartingFrom:to:toQueue:withHandler:", "v@?q@"},
        {"queryPedometerDataFromDate:toDate:withHandler:", "v@?@@"},
        {"recognitionTaskWithRequest:resultHandler:", "v@?@@"},
        {"requestCapabilitiesWithCompletionHandler:", "v@?Q@"},
        {"requestStorefrontIdentifierWithCompletionHandler:", "v@?@@"},
        {"addHomeWithName:completionHandler:", "v@?@@"},
        // Game Center, which arrived in 4.1 with the compilers that wrote no
        // signature. GKLeaderboard's categories come with their titles.
        {"authenticateWithCompletionHandler:", "v@?@"},
        {"reportScoreWithCompletionHandler:", "v@?@"},
        {"reportAchievementWithCompletionHandler:", "v@?@"},
        {"resetAchievementsWithCompletionHandler:", "v@?@"},
        {"loadAchievementsWithCompletionHandler:", "v@?@@"},
        {"loadAchievementDescriptionsWithCompletionHandler:", "v@?@@"},
        {"loadScoresWithCompletionHandler:", "v@?@@"},
        {"loadFriendsWithCompletionHandler:", "v@?@@"},
        {"loadPlayersForIdentifiers:withCompletionHandler:", "v@?@@"},
        {"loadCategoriesWithCompletionHandler:", "v@?@@@"},
        {"loadImageWithCompletionHandler:", "v@?@@"},
        {"loadPhotoForSize:withCompletionHandler:", "v@?@@"},
    };
    for (const auto& k : kKnown) {
        if (strcmp(k.selector, selector) == 0) return k.signature;
    }
    return nullptr;
}

// What the function behind a '^?' looks like, which the encoding does not say:
// '?' is the runtime's word for "unknown", and a bare function pointer carries
// no description of itself the way a block's descriptor does. The selector it
// was passed to is the only thing that knows.
const char* functionSignatureFor(const char* selector) {
    if (!selector) return nullptr;
    static const struct { const char* selector; const char* signature; } kKnown[] = {
        // NSInteger (*)(id, id, void*) -- the comparator, taking two elements
        // and the context handed to the sort beside it.
        {"sortUsingFunction:context:", "q@@^v"},
        {"sortedArrayUsingFunction:context:", "q@@^v"},
        {"sortedArrayUsingFunction:context:hint:", "q@@^v"},
    };
    for (const auto& k : kKnown) {
        if (strcmp(k.selector, selector) == 0) return k.signature;
    }
    return nullptr;
}

}  // namespace

// The first word of a literal on a stack. A compiler writes the cell
// __NSConcreteStackBlock was bound to; a runtime that builds literals of its
// own writes whatever class it asked the runtime for. MonoTouch's BlockLiteral
// takes Class.GetHandle("__NSStackBlock") -- CoreFoundation's stack block
// class, the superclass of the one _NSConcreteStackBlock is -- and on a phone
// that is no obstacle, because Block_copy reads the flags and the descriptor
// and never the isa. Here the isa was the only mark, the class's handle was
// not the cell, and an animation completion built that way was handed to UIKit
// as the frame it was built in: by the time it ran the frame held other things,
// and the GC handle it read out of it "belongs to a different domain".
//
// So a handle that stands for either stack block class is a stack literal's
// isa too. Not a handle given as the literal itself: a handle reads as its
// class, and the class's handle read through would otherwise be one.
//
// The first is the storage Block.h declares (runtime_classes.h). The second
// is still asked for by its name, which is the name the guest's runtime asked
// for: today's __NSStackBlock__ sits directly below NSBlock, so no object the
// SDK says how to make has __NSStackBlock as its class or above it, and
// nothing published finds it any other way.
bool ObjCBridge::isStackBlockIsa(uint32_t addr, uint32_t isa) const {
    if (!isa) return false;
    if (isa == stack_block_isa_) return true;
    if (!isHandle(isa) || isHandle(addr)) return false;
    static Class const stack = ios32::stackBlockClass();
    static Class const stack_base = objc_getClass("__NSStackBlock");
    const void* cls = objectFor(isa);
    return cls && (cls == (const void*)stack || cls == (const void*)stack_base);
}

// The size of a literal the guest built in a frame, or zero for anything else.
//
// By the isa, not by the address. Which memory gets reused is not one range:
// the guest's own stack, each thread's, and the call-stack slices native code
// enters the guest through are all frames, and a literal in any of them is
// gone the moment its frame is. What separates a block from every other four
// bytes the guest passes around is the cell __NSConcreteStackBlock is bound
// to, written into the first word by the compiler -- and it is written there
// wherever the frame happens to be, so no range needs listing here at all.
//
// The flags are asked too, because the other kind of literal carries its own
// storage class: a block that captures nothing is emitted into __DATA and
// marked global, and __DATA is not reused. Copying one would be a waste; the
// combination is not a shape the compiler emits, so it is refused rather than
// reasoned about.
uint32_t ObjCBridge::stackBlockSize(uint32_t addr, bool of_own_class) const {
    if (!addr) return 0;
    // Enough of a literal to have an isa, flags, reserved, invoke and a
    // descriptor before any of those five words is believed.
    if (memory_.regionEnd(addr) < static_cast<uint64_t>(addr) + kGuestBlockHeader) return 0;
    // Or, for _Block_copy alone, a class of the guest's own in a frame. The
    // system's _Block_copy never reads the isa -- it copies by the flags and
    // the descriptor -- and a guest that carries a blocks runtime for the
    // systems before there was one hands it literals whose isa is that
    // runtime's own class. Only where the caller was told it is a block, so
    // the cell stays the whole test everywhere a word is merely asked about.
    if (!isStackBlockIsa(addr, memory_.read<uint32_t>(addr)) &&
        !(of_own_class && onGuestStack(addr) && memory_.read<uint32_t>(addr + 12) &&
          guestBytesClass(addr)))
        return 0;
    // Global, or a heap copy -- ours, counted, which keeps the frame's isa it
    // was copied with -- is no literal in a frame.
    if (memory_.read<uint32_t>(addr + 4) &
        (static_cast<uint32_t>(kBlockIsGlobal) | kBlockNeedsFree))
        return 0;
    uint32_t descriptor = memory_.read<uint32_t>(addr + 16);
    if (!descriptor || memory_.regionEnd(descriptor) < static_cast<uint64_t>(descriptor) + 8) {
        return 0;
    }
    uint32_t size = memory_.read<uint32_t>(descriptor + 4);
    // The descriptor's own idea of how big the literal is, which is the only
    // record of how many captured variables follow the header.
    if (size < kGuestBlockHeader || size > (1u << 16) ||
        memory_.regionEnd(addr) < static_cast<uint64_t>(addr) + size) {
        return 0;
    }
    return size;
}

// Block_copy, for a literal the guest built on its stack.
//
// A stack block's whole life is the frame it was built in, and the compiler
// only ever emits this where it has arranged for a copy to outlive that frame.
// The copy is a byte-for-byte move onto the guest heap, which is what makes the
// address safe to keep; the captured variables come across as bytes, and the
// copy helper that would retain the objects among them is guest code, which a
// property store is no place to be re-entering the guest from. Answers false
// for anything that is not a block, leaving `out` alone.
//
// The copy is marked as the runtime marks its own: BLOCK_NEEDS_FREE, and a
// count of one, the caller's, in the flags (see block_counts.mm). That is what
// keeps it from being copied again -- stackBlockSize refuses it -- and what
// _Block_copy and _Block_release count. A guest that copies the same literal
// twice, or a wrap that follows a copy, finds the work already done and is
// handed the same copy with one more reference, rather than a second heap
// block that says the same thing. IOS32_BLOCKS_COUNTED=0 marks it global
// instead, as it was: a block nothing frees, which _Block_copy hands
// straight back and _Block_release leaves alone.
// The block's own copy helper, run over a fresh copy of its literal. It is
// the half of Block_copy the memcpy is not: each captured __block variable
// goes through _Block_object_assign, which moves its byref struct to the heap
// and leaves a forwarding pointer in the frame -- so the copy's captures
// survive the frame instead of naming it. The shape this exists for is a
// literal safely copied to the heap whose captured byref still named a frame
// the next callback had since written over. Guest code, but every caller is
// marshalling a guest call that is already in flight, so the turn is in hand.
thread_local uint32_t ObjCBridge::current_queue_ = 0;

// A block handed to a guest thread runs on its queue as much as one the FIFO
// runs does. Parse marks each of its serial queues with
// dispatch_queue_set_specific(queue, queue, queue) and asserts the mark from
// inside the blocks it sends there; on a thread of its own the block was told
// NULL, and -[PFEventuallyQueue _runCommands] raised.
uint32_t ObjCBridge::currentQueue() {
    if (current_queue_) return current_queue_;
    return current_thread_ ? current_thread_->queue : 0;
}
thread_local uint32_t ObjCBridge::copying_block_ = 0;
thread_local uint32_t ObjCBridge::copying_sp_ = 0;
thread_local uint32_t ObjCBridge::copying_lr_ = 0;

void ObjCBridge::runGuestBlockCopyHelper(uint32_t copy, uint32_t addr) {
    const uint32_t flags = memory_.read<uint32_t>(addr + 4);
    const uint32_t descriptor = memory_.read<uint32_t>(addr + 16);
    if (!(flags & kBlockHasCopyDispose) || !descriptor ||
        memory_.regionEnd(descriptor) < static_cast<uint64_t>(descriptor) + 12) {
        return;
    }
    const uint32_t helper = memory_.read<uint32_t>(descriptor + 8);
    if (!helper) return;
    std::string why;
    const uint32_t was = copying_block_;
    const uint32_t was_sp = copying_sp_, was_lr = copying_lr_;
    copying_block_ = addr;
    copying_sp_ = current_ ? current_->cpu().sp() : 0;
    copying_lr_ = current_ ? current_->cpu().lr() : 0;
    if (!callGuestPointer(helper, {copy, addr}, {}, nullptr, &why)) {
        NSLog(@"ios32: block copy helper %#x FAILED: %s", helper, why.c_str());
    }
    copying_block_ = was;
    copying_sp_ = was_sp;
    copying_lr_ = was_lr;
}

bool ObjCBridge::blockCopyForGuest(uint32_t addr, uint32_t* out, bool told_a_block) {
    // The literal of a host block this side holds no reference to is kept
    // on that side, by a copy or a retain of the block; the word the guest
    // holds stays the same. See keepUnownedNativeBlock.
    guestKeepsNativeBlock(addr);
    uint32_t size = stackBlockSize(addr, told_a_block);
    if (!size) {
        // Why, and once per address. A refusal here is not always wrong --
        // most callers ask about every word a copy property is assigned, and
        // most of those words are not blocks -- but where the word *is* in a
        // frame it is always a bug, because a frame is reused and the caller
        // is about to keep the address. Silence made that indistinguishable
        // from a copy that worked.
        if (onGuestStack(addr)) {
            static std::set<uint32_t> told;
            if (told.size() < 32 && told.insert(addr).second) {
                const uint64_t end = memory_.regionEnd(addr);
                NSLog(@"ios32: %#x is in a frame and is not a block this side "
                      @"can copy; its first words are %#x %#x %#x %#x, "
                      @"__NSConcreteStackBlock is %#x -- whoever keeps it will "
                      @"be holding a reused frame",
                      addr,
                      end >= addr + 4u ? memory_.read<uint32_t>(addr) : 0,
                      end >= addr + 8u ? memory_.read<uint32_t>(addr + 4) : 0,
                      end >= addr + 12u ? memory_.read<uint32_t>(addr + 8) : 0,
                      end >= addr + 16u ? memory_.read<uint32_t>(addr + 12) : 0,
                      stack_block_isa_);
            }
        }
        return false;
    }
    // Copied once, whoever asks. The guest's own copy helper moves what the
    // literal captured rather than sharing it: one such helper reads the
    // captured __block pointer out of the source, writes it into the copy and
    // stores nil back into the source --
    //
    //     ldr r2, [r1, #0x18]; str r2, [r0, #0x18]; movs r0, #0; str r0, [r1, #0x18]
    //
    // -- so a second copy of the same literal takes a nil where the pointer
    // was, and the guest reads that nil's fields. This side copies a literal
    // when it hands it to a framework, the guest then calls objc_retainBlock on
    // the same literal, and only the first of those two is a copy the compiler
    // asked for.
    //
    // The same spent literal is told from a new one built at the same address
    // by what the source looks like *after* the helper ran, which is recorded
    // here at the moment it does.
    //
    // And unchanged all the way down. A literal that captured another literal
    // names it by its frame address, which is the same each time the same
    // code builds the pair -- so the outer bytes match a pair built a second
    // time with different captures inside the inner one, and the copy handed
    // back called the first pair's inner block. A guest's -[NSArray map:] that
    // builds an -each: block around the caller's block, both in the same frames
    // every call, had its second map run the first map's block over its array.
    std::function<bool(uint32_t, int)> unchanged = [&](uint32_t at, int depth) -> bool {
        auto it = block_copies_.find(at);
        if (it == block_copies_.end()) return false;
        const GuestBlockCopy& k = it->second;
        if (k.spent.size() != k.size || memory_.regionEnd(at) < static_cast<uint64_t>(at) + k.size ||
            memcmp(k.spent.data(), memory_.host(at), k.size) != 0)
            return false;
        for (const auto& [frame, moved] : k.byrefs) {
            if (memory_.regionEnd(frame) < static_cast<uint64_t>(frame) + 8 ||
                memory_.read<uint32_t>(frame + 4) != moved)
                return false;
        }
        if (depth >= 8) return true;
        for (uint32_t n : k.nested)
            if (!unchanged(n, depth + 1)) return false;
        return true;
    };
    auto had = block_copies_.find(addr);
    if (had != block_copies_.end() && had->second.size == size && unchanged(addr, 0)) {
        // One more reference to the copy that is there -- unless it is on its
        // way out, which a copy at nought is: then this is a new copy.
        const uint32_t kept = had->second.copy;
        if (!blocksCounted() || !counted_blocks_.count(kept) ||
            countGuestBlockUp(memory_, kept + 4)) {
            *out = kept;
            return true;
        }
    }
    uint32_t copy = allocGuest(size);
    if (!copy) return false;
    memcpy(memory_.host(copy), memory_.host(addr), size);
    // Counted where the literal is the system's kind. One of a blocks runtime
    // the guest carries, whose class is the guest's own, is copied as it was,
    // global: that runtime's -retain and -release are the guest's code, and
    // what it would make of BLOCK_NEEDS_FREE on a copy of ours is its own.
    if (blocksCounted() && isStackBlockIsa(addr, memory_.read<uint32_t>(addr))) {
        // Before the helper runs, which may ask about it.
        const uint32_t flags = memory_.read<uint32_t>(copy + 4);
        memory_.write<uint32_t>(copy + 4, (flags & ~(kBlockRefcountMask | kBlockDeallocating)) |
                                              kBlockNeedsFree | kBlockRefcountOne);
        counted_blocks_[copy] = CountedBlock{size, addr};
        ++block_counts_.copies_made;
    } else {
        memory_.write<uint32_t>(copy + 4, memory_.read<uint32_t>(copy + 4) |
                                           static_cast<uint32_t>(kBlockIsGlobal));
    }
    runGuestBlockCopyHelper(copy, addr);
    if (blocksCounted() && blockDebug())
        NSLog(@"ios32: block literal %#x copied to %#x (%u bytes); %s", addr, copy, size,
              guestBlockCountsLine().c_str());
    GuestBlockCopy& kept = block_copies_[addr];
    kept.copy = copy;
    kept.size = size;
    kept.spent.assign(static_cast<const uint8_t*>(memory_.host(addr)),
                      static_cast<const uint8_t*>(memory_.host(addr)) + size);
    // The captures that are literals in frames, past the twenty-byte header
    // and the descriptor -- the ones the helper just copied as blocks.
    kept.nested.clear();
    kept.byrefs.clear();
    for (uint32_t off = kGuestBlockHeader; off + 4 <= size; off += 4) {
        const uint32_t w = memory_.read<uint32_t>(addr + off);
        if (w != addr && stackBlockSize(w)) kept.nested.push_back(w);
        // And the __block variables, which the frame rebuilds as well: a
        // struct in a frame whose forwarding pointer the helper has just sent
        // to a moved struct that forwards to itself. A guest can wrap a
        // completion in `__block id copy = [block copy]` and a main-queue block
        // that calls it and sets it to nil; the second call's literal can
        // match the first's byte for byte, and the cache handed back the first
        // copy, which ran a second time on the struct it had already emptied
        // -- a nil block called at launch, every launch.
        //
        // Told by its shape rather than by where it lies, because a worker's
        // frames are in the guest heap: the moved struct forwards to itself
        // and says the same size the one in the frame does.
        if (w && w != addr && memory_.regionEnd(w) >= static_cast<uint64_t>(w) + 16) {
            const uint32_t fwd = memory_.read<uint32_t>(w + 4);
            const uint32_t bytes = memory_.read<uint32_t>(w + 12);
            if (fwd && fwd != w && bytes >= 16 && bytes < (1u << 16) &&
                memory_.regionEnd(fwd) >= static_cast<uint64_t>(fwd) + 16 &&
                memory_.read<uint32_t>(fwd + 4) == fwd &&
                memory_.read<uint32_t>(fwd + 12) == bytes) {
                kept.byrefs.push_back({w, fwd});
            }
        }
    }
    *out = copy;
    return true;
}

void* ObjCBridge::objectOrBlockFor(uint32_t word) {
    if (word && isGuestBlockLiteral(word)) {
        if (void* w = blockFor(word, nullptr)) return w;
    }
    return objectFor(word);
}

bool ObjCBridge::isGuestBlockLiteral(uint32_t addr) const {
    if (!addr) return false;
    if (memory_.regionEnd(addr) < static_cast<uint64_t>(addr) + kGuestBlockHeader) return false;
    const uint32_t isa = memory_.read<uint32_t>(addr);
    // The invoke before the isa's class, which costs a lookup when the isa is
    // a handle -- and a word that holds a handle first is most often a struct.
    if (!isa || memory_.read<uint32_t>(addr + 12) == 0) return false;
    return isa == global_block_isa_ || isStackBlockIsa(addr, isa);
}

// `hold` says the block is wanted as an object and not as something to call:
// it is the receiver of a send, or the argument of a method that declares an
// `id` there. A block that says what it takes is wrapped the same either way.
// One that does not -- compilers of 2010 and 2011 set the signature flag and
// left the pointer null, or wrote neither -- used to be refused in both
// places, so a guest that sent its block -methodSignatureForSelector: for a
// method its own category put on NSObject was told the receiver was guest
// bytes, and an NSInvocation's -setTarget: was handed the guest's raw
// literal.
//
// Such a block is wrapped for a holder as an Ios32HeldBlock: laid out as a
// block, with the one shape every block has -- itself and nothing else --
// behind its invoke, and of a class under NSObject rather than NSBlock. It is
// an object the frameworks can keep and message; it is the guest's literal
// again on its way back (see handleFor); and a call of it runs the guest's
// invoke with the block alone, said once. Not an NSBlock, because today's
// -[NSInvocation invoke] calls a target that is one through its invoke, with
// the selector where the block's first argument goes, and never sends the
// selector: the guest's category method, which is what calls the block with
// the right argument, would not run. A device of the guest's day sent it.
//
// Where the block is to be called -- an argument declared `@?`, a selector
// the table knows -- nothing changes: the table's shape or nil, and a block
// that was only held until then gets an ordinary wrapper of that shape.
void* ObjCBridge::blockFor(uint32_t addr, const char* selector, bool hold) {
    if (!addr) return nullptr;
    // Marshalling a send, which does not enter the guest for a block's last
    // release: one that a copy helper run below makes waits for the pump.
    NoGuestEntryForBlocks marshalling;
    // Every field below is guest data, and bridge code runs with the guest
    // fault handler disarmed, so the literal has to be shown to fit inside a
    // mapped region before any of it is believed.
    const uint32_t end = memory_.regionEnd(addr);
    if (end <= addr || end - addr < kGuestBlockHeader) {
        static uint32_t unmapped = 0;
        if (++unmapped <= 20) {
            NSLog(@"ios32: block %#x is not in mapped memory", addr);
        }
        return nullptr;
    }
    const uint32_t flags = memory_.read<uint32_t>(addr + 4);
    const uint32_t invoke = memory_.read<uint32_t>(addr + 12);
    const uint32_t descriptor = memory_.read<uint32_t>(addr + 16);
    if (!invoke) return nullptr;
    // A literal this side made for a host block, coming back: the block it
    // stands for, rather than a wrapper whose invoke is the trap that calls
    // that block. See guestBlockForNative.
    //
    // As it is, with no reference taken for the framework: one that keeps
    // the block copies it, as it would on a phone. A block this side only
    // borrows is handed on while its owner still has it, and is nil once it
    // has gone.
    {
        auto nb = native_blocks_.find(addr);
        if (nb != native_blocks_.end()) {
            bool retained = false;
            void* live = liveNativeBlock(nb->second, &retained);
            if (retained) [(id)live release];
            return live;
        }
    }

    // A stack block is built in a frame, and the next call down the same frame
    // builds another one at the same address, so an address on its own does not
    // identify a block. What it stands for does.
    bool held = false;
    auto have = blocks_.find(addr);
    if (have != blocks_.end()) {
        GuestBlock* had = static_cast<GuestBlock*>(have->second);
        if (had->guest_invoke == invoke && had->guest_descriptor == descriptor) {
            // The same literal, unchanged: the wrapper already stands for it.
            // Unless it was made only to be held and this caller means to
            // call it: that caller gets a wrapper of the shape it knows, or
            // nothing, as if this one were not here.
            if (!had->copy_size ||
                memcmp(memory_.host(had->guest), memory_.host(addr),
                       had->copy_size) == 0) {
                if (!had->hold_only || hold) return had;
                held = true;
            }
            // The same call site, at the same frame address, with different
            // captures -- which is two live blocks and not one block twice.
            // A sheet may build its actions in a loop: one invoke, one
            // descriptor, a different capture each time round. The wrapper used
            // to be reused and its copy overwritten, so both UIAlertActions
            // ended up standing for the last block built, and one button did
            // what the other does.
            //
            // So the second one gets a wrapper of its own and the first is
            // left exactly as it was. Nothing is lost by that: each wrapper
            // owns its own copy of the literal on the guest heap, so neither
            // is looking at the frame any more, and the framework holding
            // either of them holds the block it was actually given.
            //
            // Bounded, because a wrapper costs a libffi closure and a copy and
            // nothing frees either, and a guest that hands a block over every
            // frame would otherwise spend both sixty times a second. Past the
            // bound the old arrangement comes back: the newest wrapper's copy
            // is brought up to date, and a holder from more than this many
            // wraps ago sees the newer captures. That is what every holder saw
            // before, so the bound is a limit on how much better this is
            // rather than a new way to be wrong.
            constexpr uint32_t kWrappersPerSite = 32;
            const uint64_t site = (static_cast<uint64_t>(addr) << 32) | invoke;
            if (!held && ++block_wraps_[site] > kWrappersPerSite) {
                static uint32_t capped = 0;
                if (++capped <= 5) {
                    NSLog(@"ios32: the block at %#x (invoke %#x) has been "
                          @"wrapped %u times; from here they share one wrapper "
                          @"again",
                          addr, invoke, kWrappersPerSite);
                }
                // All but the copy's flags, which are its count and are left
                // alone, not read and written back: a framework's copy of a
                // wrapper may be counting them on another thread. The
                // literal's own say it is in a frame, and would make the copy
                // one.
                memcpy(memory_.host(had->guest), memory_.host(addr), 4);
                if (had->copy_size > 8)
                    memcpy(memory_.host(had->guest + 8), memory_.host(addr + 8),
                           had->copy_size - 8);
                runGuestBlockCopyHelper(had->guest, addr);
                return had;
            }
        }
    }

    // What the *caller* will pass, before what the block says about itself.
    //
    // A block's descriptor carries the signature its own compiler wrote, and
    // that compiler was targeting a 32-bit runtime: NSUInteger is `I` there
    // and `Q` here, and a struct of two of them is one register on arm64 where
    // the guest's reading is two words in one. Foundation calls the block with
    // today's ABI whatever the block believes, so every argument after such a
    // struct arrives from a register nobody is reading.
    //
    // -[NSData enumerateByteRangesUsingBlock:] is the case: it hands a block
    // (bytes, NSRange, BOOL *stop), the guest's descriptor says {_NSRange=II},
    // and `stop` comes out of the register holding the range's length -- a
    // small number, which the trampoline then dereferences, taking the host
    // with it. The signature this side knows is the one the call is actually
    // made with, so it wins; the block's own is what is left for the blocks
    // nothing here has been told about, which is nearly all of them.
    std::string signature;
    if (const char* known = blockSignatureFor(selector)) signature = known;
    // Or under the framework name the guest exchanged this one with, whose
    // body the send runs; see sendWidths.
    else if (const char* known = blockSignatureFor(exchangedName(selector))) signature = known;
    if (signature.empty() && (flags & kBlockHasSignature) && descriptor) {
        // reserved and size, then the copy and dispose helpers where the block
        // has them, and the signature after whichever of those are there.
        const uint32_t at = descriptor + ((flags & kBlockHasCopyDispose) ? 16 : 8);
        const uint32_t desc_end = memory_.regionEnd(descriptor);
        if (desc_end > at && desc_end - at >= 4) {
            signature = guestString(memory_.read<uint32_t>(at));
        }
    }
    const bool hold_only = signature.empty() && hold;
    if (hold_only) {
        signature = "v@?";
    } else if (signature.empty()) {
        static uint32_t unsigned_blocks = 0;
        if (++unsigned_blocks <= 20) {
            NSLog(@"ios32: block %#x carries no signature and %s does not say "
                  @"what one looks like",
                  addr, selector ? selector : "its caller");
        }
        return nullptr;
    }
    // And the structs the frameworks pass by value, widened from the guest's
    // spelling to today's -- the general case of what the table above does
    // one selector at a time. An
    // -enumerateSubstringsInRange:options:usingBlock: block has two NSRanges
    // and then `BOOL *stop`, which was read from a range's length and written
    // through. See widenFrameworkStructs.
    signature = widenFrameworkStructs(std::move(signature));

    // The signature is already the shape a trampoline is built from: a return
    // type and then the arguments, the first of which is the block standing
    // where a method's self stands.
    char named[32];
    snprintf(named, sizeof named, "block %#x", invoke);
    auto* t = new Trampoline();
    t->bridge = this;
    t->guest_imp = invoke;
    t->selector = named;
    t->encoding = signature;
    t->block = addr;
    t->unsigned_block = hold_only;
    // The block standing where self stands is what the whole arrangement rests
    // on, so a signature that does not say so is not one.
    if (!prepareTrampoline(t, 1) || !t->shape->args[0].is_block) {
        ++trampolines_failed_;
        NSLog(@"ios32: no trampoline for the block at %#x (%s)", addr,
              signature.c_str());
        if (t->closure) ffi_closure_free(t->closure);
        delete t;
        return nullptr;
    }

    // The literal off the frame that built it, for as long as the wrapper
    // lives -- which is Block_copy, done here because there is nowhere else
    // left to do it.
    //
    // Native code holding one of these has no way to tell this side when it
    // will call it, and the guest's compiler emitted no copy in front of the
    // call because on a real phone the callee's own Block_copy did the work.
    // Both of the blocks that have taken this emulator down were the same
    // shape: a completion handler built in the frame of a touch callback, in a
    // call-stack slice rather than the guest's own stack, so the frame was not
    // merely dead when the handler ran but had been written over by the next
    // callback. One, a share sheet's, sent its message twelve milliseconds
    // later to whatever the frame then held and hung a result screen for ever;
    // three more came back from Game Center six hundred milliseconds later,
    // read their captured self out of +0x14 as 0x2601, and the third one took
    // the whole process down inside libobjc.
    //
    // What the copy is not: a Block_copy of the captures. The copy helper that
    // would retain a captured object is guest code, and this is not a place to
    // re-enter the guest from -- a __block variable still points at the byref
    // struct in the frame, and a captured object is still only as alive as
    // whoever else is holding it. What it buys is that the literal itself --
    // isa, invoke, descriptor, and the captured words -- says the same thing
    // when the block is called as it did when it was handed over.
    //
    // What it costs: one allocation per entry in blocks_, freed by nothing.
    // That is the same bound the libffi closures already live under, and it is
    // small -- counted off the logs, a whole session of a guest, four thousand
    // callbacks and 1.9 million messages, wrapped four; the widest run seen
    // wrapped nine. A copy per *wrap* would not be small, and is what the cache
    // above exists to avoid.
    // Through blockCopyForGuest rather than a copy of its own, because a
    // literal must be copied exactly *once* however many people ask -- the
    // guest's copy helper is a move, not a share: it reads each capture out of
    // the source, writes it into the copy, and leaves nil behind. A literal
    // copied twice comes out right the first time and gutted the second.
    //
    // This path used to make its own copy and record it nowhere, so the two
    // halves of the rule did not meet: this side copies a literal when it
    // hands it to a framework, and the guest then calls objc_retainBlock on
    // the same literal because on a real phone that would have been the only
    // copy there was. The second copy found a source whose captures had
    // already been moved out -- a dump of the blocks shows exactly that, one
    // capture set and every one after it zero -- and the block that reached the
    // framework then read those nils.
    const uint32_t size_before = stackBlockSize(addr);
    uint32_t body = addr, body_size = 0;
    if (size_before) {
        uint32_t copy = 0;
        if (blockCopyForGuest(addr, &copy)) {
            body = copy;
            body_size = size_before;
        }
        // Or the heap is full, in which case the wrapper stands for the frame
        // as it always did. Nothing else is going anywhere either by then.
    } else if (isCountedGuestBlock(addr)) {
        // A copy the guest made and keeps itself, which it may give back
        // while a framework still holds this. The wrapper is never taken back
        // out of blocks_, so neither is the reference it takes here: the copy,
        // and what it captured, live as long as the wrapper does, which is
        // what every copy here did before they were counted. The copy
        // blockCopyForGuest made above is held the same way.
        retainGuestBlock(addr);
    } else if (onGuestStack(addr)) {
        // A literal in a frame that is not one stackBlockSize can measure,
        // which leaves the wrapper standing for a frame that will be reused.
        // Said with the words that decided it: a literal built by a runtime
        // rather than a compiler -- MonoTouch builds its own -- is the shape
        // this has been, and which of its words differs is the whole question.
        static std::set<uint32_t> told;
        if (told.size() < 16 && told.insert(invoke).second) {
            const uint64_t dend = descriptor ? memory_.regionEnd(descriptor) : 0;
            auto dw = [&](uint32_t k) {
                return dend >= static_cast<uint64_t>(descriptor) + 4 * k + 4
                           ? memory_.read<uint32_t>(descriptor + 4 * k)
                           : 0u;
            };
            NSLog(@"ios32: block %#x (invoke %#x) in a frame is not copied: isa %#x "
                  @"(__NSConcreteStackBlock %#x), flags %#x, descriptor %#x "
                  @"[%#x %#x %#x %#x]",
                  addr, invoke, memory_.read<uint32_t>(addr), stack_block_isa_, flags,
                  descriptor, dw(0), dw(1), dw(2), dw(3));
        }
    }

    auto* wrapper = new GuestBlock();
    // A block, or for one that is only held an object laid out as one; see
    // Ios32HeldBlock.
    wrapper->isa = hold_only ? (void*)[Ios32HeldBlock class]
                             : dlsym(RTLD_DEFAULT, "_NSConcreteGlobalBlock");
    // Global, because the wrapper is not the guest's memory to copy and there
    // is nothing for a copy to do: _Block_copy hands a global block straight
    // back and _Block_release leaves it alone, so a block that escapes finds
    // this side of it still standing -- and, since the copy above is what it
    // points at, so does what it stands for.
    wrapper->flags = kBlockIsGlobal;
    wrapper->reserved = 0;
    wrapper->invoke = t->code;
    wrapper->descriptor = &kGuestBlockDescriptor;
    wrapper->guest = body;
    wrapper->copy_size = body_size;
    wrapper->guest_invoke = invoke;
    wrapper->guest_descriptor = descriptor;
    wrapper->hold_only = hold_only;
    if (!wrapper->isa) {
        // Without a class the wrapper is callable but not messageable, and
        // Foundation retains what it is given before it calls it.
        NSLog(@"ios32: _NSConcreteGlobalBlock is missing; block %#x will not "
              @"survive being retained", addr);
    }
    if (blocks_.size() < 20) {
        char moved[40] = "";
        if (body != addr) snprintf(moved, sizeof moved, ", copied to %#x", body);
        NSLog(@"ios32: block %#x invoke %#x (%s)%s%s%s", addr, invoke,
              signature.c_str(), selector ? "" : " returned by the guest", moved,
              hold_only ? ", unsigned, to be held" : "");
    }
    blocks_[addr] = wrapper;
    ++trampolines_;
    return wrapper;
}

// Where a wrapper's guest bytes ended up, for a probe that has no other way to
// ask. The copy blockFor makes has no name outside this file: the guest never
// sees it, the framework holds the wrapper and not it, and the log only names
// it once.
uint32_t ObjCBridge::guestBlockBody(const void* native) const {
    return guestBlockAddress(native);
}

// The native stand-in for a plain C function of the guest's.
//
// Simpler than a block only in that there is no literal to wrap: what the
// caller wants is something it can branch to, and the closure is that by
// itself. The guest address it stands for cannot be handed over instead --
// translated into the window it points at ARM32 instructions, which the host
// would execute as AArch64.
//
// Keyed by the guest address alone, unlike a block: a function is code, so the
// same address is always the same function, and there is no frame it could be
// rebuilt in.
void* ObjCBridge::functionFor(uint32_t addr, const char* selector) {
    if (!addr) return nullptr;
    auto have = functions_.find(addr);
    if (have != functions_.end()) return have->second;

    const char* signature = functionSignatureFor(selector);
    if (!signature) signature = functionSignatureFor(exchangedName(selector));
    if (!signature) {
        static uint32_t unknown = 0;
        if (++unknown <= 20) {
            NSLog(@"ios32: nothing says what the function at %#x passed to %s "
                  @"looks like", addr, selector ? selector : "an unnamed call");
        }
        return nullptr;
    }

    char named[48];
    snprintf(named, sizeof named, "function %#x", addr);
    auto* t = new Trampoline();
    t->bridge = this;
    t->guest_imp = addr;
    t->selector = named;
    t->encoding = signature;
    t->function = true;
    if (!prepareTrampoline(t, 0)) {
        ++trampolines_failed_;
        NSLog(@"ios32: no trampoline for the function at %#x (%s)", addr, signature);
        if (t->closure) ffi_closure_free(t->closure);
        delete t;
        return nullptr;
    }
    NSLog(@"ios32: function %#x (%s) for %s", addr, signature,
          selector ? selector : "the guest");
    functions_[addr] = t->code;
    ++trampolines_;
    return t->code;
}
