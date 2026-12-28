// Part of core/src/bridge/cg_bridge.mm: the address book, for a guest whose process is its own.
//
// The launcher refuses it (see the _AB names in call_geometry_uikit_cf.mm). To
// a standalone app the system answers for itself: it asks the person, in the
// app's name, and keeps what they said. The framework is opened and not linked,
// since the launcher has no use for it.
//
// Every one of the functions takes words and answers one, so each is a line of
// its declaration. Of what it takes: an object, a 32-bit number, a CFIndex, a
// place for an error and a place for an identifier. Of what it answers: an
// object, whoever is to let go of it, a number, a CFIndex, a bool or nothing.
struct AddressBookCall {
    const char* name;
    const char* takes;  // o, i, n, e, m
    char gives;         // o, i, n, b, v
};
constexpr AddressBookCall kAddressBook[] = {
    {"ABAddressBookGetAuthorizationStatus", "", 'n'},
    {"ABAddressBookCreateWithOptions", "oe", 'o'},
    {"ABAddressBookCreate", "", 'o'},
    {"ABAddressBookSave", "oe", 'b'},
    {"ABAddressBookHasUnsavedChanges", "o", 'b'},
    {"ABAddressBookAddRecord", "ooe", 'b'},
    {"ABAddressBookRemoveRecord", "ooe", 'b'},
    {"ABAddressBookRevert", "o", 'v'},
    {"ABAddressBookGetPersonCount", "o", 'n'},
    {"ABAddressBookGetPersonWithRecordID", "oi", 'o'},
    {"ABAddressBookCopyArrayOfAllPeople", "o", 'o'},
    {"ABAddressBookCopyArrayOfAllPeopleInSource", "oo", 'o'},
    {"ABAddressBookCopyArrayOfAllPeopleInSourceWithSortOrdering", "ooi", 'o'},
    {"ABAddressBookCopyPeopleWithName", "oo", 'o'},
    {"ABAddressBookGetGroupWithRecordID", "oi", 'o'},
    {"ABAddressBookGetGroupCount", "o", 'n'},
    {"ABAddressBookCopyArrayOfAllGroups", "o", 'o'},
    {"ABAddressBookCopyArrayOfAllGroupsInSource", "oo", 'o'},
    {"ABAddressBookCopyDefaultSource", "o", 'o'},
    {"ABAddressBookGetSourceWithRecordID", "oi", 'o'},
    {"ABAddressBookCopyArrayOfAllSources", "o", 'o'},
    {"ABGroupCreate", "", 'o'},
    {"ABGroupCreateInSource", "o", 'o'},
    {"ABGroupCopySource", "o", 'o'},
    {"ABGroupCopyArrayOfAllMembers", "o", 'o'},
    {"ABGroupCopyArrayOfAllMembersWithSortOrdering", "oi", 'o'},
    {"ABGroupAddMember", "ooe", 'b'},
    {"ABGroupRemoveMember", "ooe", 'b'},
    {"ABMultiValueGetPropertyType", "o", 'i'},
    {"ABMultiValueGetCount", "o", 'n'},
    {"ABMultiValueCopyValueAtIndex", "on", 'o'},
    {"ABMultiValueCopyArrayOfAllValues", "o", 'o'},
    {"ABMultiValueCopyLabelAtIndex", "on", 'o'},
    {"ABMultiValueGetIndexForIdentifier", "oi", 'n'},
    {"ABMultiValueGetIdentifierAtIndex", "on", 'i'},
    {"ABMultiValueGetFirstIndexOfValue", "oo", 'n'},
    {"ABMultiValueCreateMutable", "i", 'o'},
    {"ABMultiValueCreateMutableCopy", "o", 'o'},
    {"ABMultiValueAddValueAndLabel", "ooom", 'b'},
    {"ABMultiValueInsertValueAndLabelAtIndex", "ooonm", 'b'},
    {"ABMultiValueRemoveValueAndLabelAtIndex", "on", 'b'},
    {"ABMultiValueReplaceValueAtIndex", "oon", 'b'},
    {"ABMultiValueReplaceLabelAtIndex", "oon", 'b'},
    {"ABPersonCreate", "", 'o'},
    {"ABPersonCreateInSource", "o", 'o'},
    {"ABPersonCopySource", "o", 'o'},
    {"ABPersonCopyArrayOfAllLinkedPeople", "o", 'o'},
    {"ABPersonGetCompositeNameFormatForRecord", "o", 'i'},
    {"ABPersonCopyCompositeNameDelimiterForRecord", "o", 'o'},
    {"ABPersonSetImageData", "ooe", 'b'},
    {"ABPersonCopyImageData", "o", 'o'},
    {"ABPersonCopyImageDataWithFormat", "oi", 'o'},
    {"ABPersonHasImageData", "o", 'b'},
    {"ABPersonRemoveImageData", "oe", 'b'},
    {"ABPersonComparePeopleByName", "ooi", 'n'},
    {"ABPersonCreatePeopleInSourceWithVCardRepresentation", "oo", 'o'},
    {"ABPersonCreateVCardRepresentationWithPeople", "o", 'o'},
    {"ABRecordGetRecordID", "o", 'i'},
    {"ABRecordGetRecordType", "o", 'i'},
    {"ABRecordCopyValue", "oi", 'o'},
    {"ABRecordSetValue", "oioe", 'b'},
    {"ABRecordRemoveValue", "oie", 'b'},
    {"ABRecordCopyCompositeName", "o", 'o'},
};

void* addressBookEntry(const char* name) {
    static void* const book =
        dlopen("/System/Library/Frameworks/AddressBook.framework/AddressBook", RTLD_LAZY);
    return book ? dlsym(book, name) : nullptr;
}

// An app from before iOS 6 opens the book and reads it: there was nobody to ask.
// iOS 6 asked for such an app as it opened one, and had it wait for the answer.
void askForTheAddressBookFirst(ObjCBridge& objc) {
    using Status = CFIndex (*)();
    using Create = CFTypeRef (*)(CFDictionaryRef, CFErrorRef*);
    using Ask = void (*)(CFTypeRef, void (^)(bool, CFErrorRef));
    const auto status = reinterpret_cast<Status>(addressBookEntry("ABAddressBookGetAuthorizationStatus"));
    const auto create = reinterpret_cast<Create>(addressBookEntry("ABAddressBookCreateWithOptions"));
    const auto ask = reinterpret_cast<Ask>(addressBookEntry("ABAddressBookRequestAccessWithCompletion"));
    if (!status || !create || !ask || status() != 0) return;  // Asked, or not to be.
    CFTypeRef book = create(nullptr, nullptr);
    if (!book) return;
    dispatch_semaphore_t answered = dispatch_semaphore_create(0);
    callOutsideTheBridge(objc, true, [&] {
        ask(book, ^(bool, CFErrorRef) { dispatch_semaphore_signal(answered); });
        dispatch_semaphore_wait(answered, DISPATCH_TIME_FOREVER);
    });
    dispatch_release(answered);
    CFRelease(book);
}

// Tells the block of an ABAddressBookRequestAccessWithCompletion that the
// owner has said no: false and no error, on the caller's thread before the
// call returns, which is what the framework does for an app already refused
// (iOS 27.3). It used not to be told at all, and an app that waits for its
// answer on a semaphore, as apps of iOS 6 did on the main thread, waited for
// ever. Outside the bridge, since the block may wait for another thread.
void refuseTheAddressBook(ObjCBridge& objc, uint32_t block) {
    void* const told =
        block ? objc.scopedBlockFor(block, "ABAddressBookRequestAccessWithCompletion:") : nullptr;
    if (!told) return;
    callOutsideTheBridge(objc, true, [&] {
        ((void (^)(bool, CFErrorRef))told)(false, nullptr);
    });
}

// And why the book is not there: an ABAddressBookCreateWithOptions that opens
// none says so in its error, ABAddressBookErrorDomain's 1, "the operation is
// not permitted by the user" (iOS 27.3).
void sayWhyThereIsNoAddressBook(ObjCBridge& objc, GuestMemory& memory, uint32_t error_at) {
    if (!error_at) return;
    CFErrorRef why = CFErrorCreate(kCFAllocatorDefault, CFSTR("ABAddressBookErrorDomain"), 1, nullptr);
    memory.write<uint32_t>(error_at, objc.handleFor((void*)why));
}

// A guest's function to be told when another process changes the book. The
// framework gives back what it was registered with, and is asked to forget it
// by the same.
struct AddressBookWatch {
    ObjCBridge* objc;
    uint32_t book, callback, context;
};
void addressBookChanged(CFTypeRef book, CFDictionaryRef info, void* context) {
    const auto* const watch = static_cast<const AddressBookWatch*>(context);
    std::string why;
    if (!watch->objc->callGuestPointer(watch->callback,
                                       {watch->objc->handleFor((void*)book),
                                        info ? watch->objc->handleFor((void*)info) : 0, watch->context},
                                       {}, nullptr, &why))
        NSLog(@"ios32: the address book's change was not told: %s", why.c_str());
}
void watchTheAddressBook(ObjCBridge& objc, void* book, bool on, const AddressBookWatch& asked) {
    using Watch = void (*)(void*, void (*)(CFTypeRef, CFDictionaryRef, void*), void*);
    // Never given back: one may be on its way to the guest as it is forgotten.
    static std::vector<AddressBookWatch*> watches;
    const auto change = reinterpret_cast<Watch>(addressBookEntry(
        on ? "ABAddressBookRegisterExternalChangeCallback" : "ABAddressBookUnregisterExternalChangeCallback"));
    if (!change || !book) return;
    auto it = std::find_if(watches.begin(), watches.end(), [&](const AddressBookWatch* one) {
        return one->objc == &objc && one->book == asked.book && one->callback == asked.callback &&
               one->context == asked.context;
    });
    if (on) {
        watches.push_back(new AddressBookWatch(asked));
        change(book, addressBookChanged, watches.back());
    } else if (it != watches.end()) {
        change(book, addressBookChanged, *it);
        watches.erase(it);
    }
}

// Answers one of the functions with the system's, or says that it is none of them.
bool systemsAddressBook(const char* name, Args& a, GuestMemory& memory, ObjCBridge& objc,
                        uint32_t* answer) {
    *answer = 0;
    auto object = [&](uint32_t g) -> void* { return g ? objc.objectFor(g) : nullptr; };
    if (strcmp(name, "ABAddressBookRequestAccessWithCompletion") == 0) {
        void* const book = object(a.u());
        const uint32_t block = a.u();
        using Ask = void (*)(void*, void*);
        const auto ask = reinterpret_cast<Ask>(addressBookEntry(name));
        void* const completion =
            block ? objc.scopedBlockFor(block, "ABAddressBookRequestAccessWithCompletion:") : nullptr;
        // Outside the bridge: an app already refused is told inside the call.
        if (ask && book && completion) callOutsideTheBridge(objc, true, [&] { ask(book, completion); });
        return true;
    }
    const bool on = strcmp(name, "ABAddressBookRegisterExternalChangeCallback") == 0;
    if (on || strcmp(name, "ABAddressBookUnregisterExternalChangeCallback") == 0) {
        const uint32_t book = a.u(), callback = a.u(), context = a.u();
        watchTheAddressBook(objc, object(book), on, {&objc, book, callback, context});
        return true;
    }
    const AddressBookCall* const it =
        std::find_if(std::begin(kAddressBook), std::end(kAddressBook),
                     [&](const AddressBookCall& one) { return strcmp(one.name, name) == 0; });
    if (it == std::end(kAddressBook)) return false;
    void* const real = addressBookEntry(name);
    if (!real) return true;  // Nothing, as on a phone with nobody in it.
    if (guestLinkedSdkTold() < 6.0 && strcmp(name, "ABAddressBookCreate") == 0) askForTheAddressBookFirst(objc);

    uint64_t given[5] = {};
    CFErrorRef error = nullptr;
    int32_t identifier = 0;
    uint32_t error_at = 0, identifier_at = 0;
    size_t n = 0;
    for (const char* kind = it->takes; *kind; ++kind) {
        const uint32_t word = a.u();
        uint64_t& to = given[n++];
        switch (*kind) {
            case 'o': to = reinterpret_cast<uint64_t>(object(word)); break;
            case 'n': to = static_cast<uint64_t>(static_cast<int64_t>(static_cast<int32_t>(word))); break;
            case 'e': error_at = word; to = word ? reinterpret_cast<uint64_t>(&error) : 0; break;
            case 'm': identifier_at = word; to = word ? reinterpret_cast<uint64_t>(&identifier) : 0; break;
            default: to = word; break;
        }
    }
    // A record or a book that is not there is a fault in the framework, as it
    // was on a phone; here it would be the host's.
    if (it->takes[0] == 'o' && !given[0] && strcmp(name, "ABAddressBookCreateWithOptions") != 0 &&
        strcmp(name, "ABPersonCreateInSource") != 0 &&
        strcmp(name, "ABPersonCreatePeopleInSourceWithVCardRepresentation") != 0)
        return true;
    using Call = uint64_t (*)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t);
    const uint64_t got = callOutsideTheBridge(objc, true, [&] {
        return reinterpret_cast<Call>(real)(given[0], given[1], given[2], given[3], given[4]);
    });
    if (error_at && error) memory.write<uint32_t>(error_at, objc.handleFor((void*)error));
    if (identifier_at) memory.write<int32_t>(identifier_at, identifier);
    switch (it->gives) {
        case 'o': *answer = got ? objc.handleFor(reinterpret_cast<void*>(got)) : 0; break;
        case 'b': *answer = static_cast<uint8_t>(got) != 0; break;
        case 'v': break;
        default: *answer = static_cast<uint32_t>(got); break;
    }
    return true;
}
