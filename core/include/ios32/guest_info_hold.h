// The guest's own retain and release for the info of a context it gave
// CoreFoundation.
//
// A CFRunLoopTimer, a CFRunLoopObserver, a CFFileDescriptor and a
// CFRunLoopSource are made with a context, and a stream, a CFHost and a
// CFNetService are given a client with one (a net service browser and a
// monitor when they are made): version, info, retain, release,
// copyDescription. CoreFoundation does not keep info as a word. It calls
// retain on it when the object is made or the client set, keeps what retain
// answers as the info, hands that to every callback, and calls release on it
// when it lets go -- and around a callout of a timer, a descriptor or a
// stream it takes a hold of its own with retain and gives it back after. When
// it lets go depends on the kind, measured on this Mac's CoreFoundation and
// CFNetwork (the device's are the same code): a timer, an observer, a
// descriptor, a socket, a browser and a monitor at their invalidation, which a
// one-shot timer has as soon as it has fired; a run loop source only when it
// is deallocated; a client when it is replaced or taken away, and with the
// object it was set on.
//
// The bridge hands CoreFoundation a record of its own as the info -- the
// callbacks are guest code and have to find the bridge and the guest's
// function again -- and it used to give the guest's retain and release to
// nobody. A guest that passed CFRetain and CFRelease and then let go of its
// own reference had every callback after that with an info that was gone;
// one whose release frees the info leaked it. Now the guest's two are called
// where CoreFoundation calls them, each entered the way every callout of
// these objects is entered: through ObjCBridge::callGuestPointer, on the
// thread CoreFoundation is on.
//
// No guest code is entered while CoreFoundation holds a lock of its own.
// Entering the guest needs the bridge's section, and a run of guest code gives
// the section up again until its next trap, so a guest call made under one of
// CoreFoundation's locks can wait for a thread that is waiting for that lock.
// Which calls hold which, measured by trying the lock from another thread
// while the callback runs: a timer's retain around its callout is made
// holding the run loop's lock and the timer's, and a descriptor's holding the
// descriptor's; a timer's and an observer's release at their invalidation
// holding the object's own lock (the one-shot timer's too, which the run
// loop's thread makes after the callout); a descriptor's at its invalidation,
// a source's at its deallocation and a client's none. CFRunLoop and
// CFFileDescriptor calls are made inside the section, so a guest thread
// asking a timer its next fire date, or invalidating it, while another thread
// is in such a callback is exactly that wait.
//
// So a timer, an observer and a descriptor are given functions of the
// bridge's that enter nothing (countGuestInfoHold, dropGuestInfoHold): they
// count CoreFoundation's holds on the record -- the object's own, from its
// making, and one around each callout -- and when the last goes, which is
// after the invalidation and after any callout still in flight, the guest's
// release is entered later, from the main queue (releaseGuestInfoLater). The
// guest's retain is entered by the bridge: the first before it asks for the
// object (retainGuestInfoFirst), and the hold around a timer's or a
// descriptor's callout inside the callout, after CoreFoundation has let go of
// its locks (GuestInfoCalloutHold). CoreFoundation's own hold is taken under
// its lock, before the callout, so no invalidation can release the info
// between the two. A source is given the guest's release itself
// (releaseGuestInfo), and a client both (retainGuestInfo too), since
// CoreFoundation holds no lock of its own around them that a thread in the
// section could be waiting for: the calls on a stream, a host or a net
// service are made outside the section by rule (see callOutsideTheBridge).
// The release of a timer, an observer or a descriptor comes a turn of the
// main thread's run loop after it would on a device, and after the guest's
// hold around a callout in flight rather than before it.
//
// copyDescription is kept to be answered back (CFRunLoopTimerGetContext) and
// is not given to CoreFoundation: nothing on this side asks one of these
// objects for its description.
//
// IOS32_CF_CONTEXT_HOLD=0 calls neither, as before: a context is taken as its
// info alone (see GuestInfoHold::take), and a run loop source of the guest's
// is kept for the session again (ObjCBridge::isGuestsOwnRunLoopSource).
#pragma once

#include <atomic>
#include <cstdint>

#include "ios32/guest_memory.h"

namespace ios32 {

class ObjCBridge;
struct GuestInfoHold;

// The words of a context as the guest laid it out, from the second: the
// version is not kept. Zero where the guest gave none.
struct GuestCFContext {
    uint32_t info = 0;
    uint32_t retain = 0;
    uint32_t release = 0;
    uint32_t describe = 0;
};

// The guest's context at `at`: version, info, retain, release and
// copyDescription, the five words every one of these contexts starts with.
// The info alone where only two words are there to read, and nothing for a
// null or an unmapped address.
inline GuestCFContext guestCFContextAt(const GuestMemory& memory, uint32_t at) {
    GuestCFContext c;
    if (!at || memory.regionEnd(at) < static_cast<uint64_t>(at) + 8) return c;
    c.info = memory.read<uint32_t>(at + 4);
    if (memory.regionEnd(at) < static_cast<uint64_t>(at) + 20) return c;
    c.retain = memory.read<uint32_t>(at + 8);
    c.release = memory.read<uint32_t>(at + 12);
    c.describe = memory.read<uint32_t>(at + 16);
    return c;
}

// Whether the guest's retain and release are called at all:
// IOS32_CF_CONTEXT_HOLD=0 says no. Read once for the process.
bool guestInfoHoldOn();

// A guest context's retain or release (`what`, for the log), entered with the
// info; ObjCBridge::callGuestInfoFunction. False, and nothing written to
// `answer`, for a null function or a call that was refused.
bool callGuestInfo(ObjCBridge* bridge, uint32_t fn, uint32_t info, const char* what,
                   uint32_t* answer);

// The guest's release of `info`, entered from the main queue rather than
// where it is asked for: the thread asking may hold a lock of CoreFoundation's
// (see above). dispatch_async takes no lock of CoreFoundation's, where
// putting a block on a run loop would take that loop's. Nothing where `fn` is
// null.
void releaseGuestInfoLater(ObjCBridge* bridge, uint32_t fn, uint32_t info);

// How many copies of a record retainGuestInfo has made and their releases have
// not freed yet, for m32run --cfcontext.
long guestInfoCopiesAlive();
void noteGuestInfoCopy(int change);

// Whether a client's later retain answers with the record itself rather than a
// copy: where the guest answered the record's info, and where nothing would
// free a copy -- a client with no release -- unless the guest answered another
// info to hand the callback. `asked` says whether the guest's retain answered.
bool guestInfoKeepsTheRecord(const GuestInfoHold& hold, bool asked, uint32_t answered,
                             uint32_t info);

// One of CoreFoundation's holds on a timer's, an observer's or a descriptor's
// record given back (dropGuestInfoHold): the guest's release, later, where it
// was the last and the guest is owed one.
void guestInfoHoldDropped(ObjCBridge* bridge, std::atomic<int>& holds, const GuestInfoHold& hold,
                          uint32_t info);

// What a record that stands for a guest context keeps of its retain and
// release, as the member `hold`. The record also has `bridge` (an
// ObjCBridge*) and `info`, the word every callback is given.
struct GuestInfoHold {
    uint32_t retain = 0;
    uint32_t release = 0;
    uint32_t describe = 0;
    // Whether the first retain, the one the object is made or the client set
    // with, has been made. Every later one is a hold around a callout.
    bool retained = false;
    // Whether the guest is owed a release of `info` by this record: its
    // retain answered, or it has none and CoreFoundation releases the info as
    // it was given.
    bool held = false;
    // A record made by a hold that answered another info than the record's,
    // or none; its release frees it.
    bool derived = false;

    // The guest's three functions, or none where the switch says so.
    void take(const GuestCFContext& c) {
        const bool on = guestInfoHoldOn();
        retain = on ? c.retain : 0;
        release = on ? c.release : 0;
        describe = on ? c.describe : 0;
        held = !retain;
    }
};

// The first retain, made by the bridge before it asks CoreFoundation for the
// object, which is then given no retain of the guest's: what the guest
// answers is the record's info from here, as CoreFoundation keeps what retain
// answers. One that was refused owes the guest no release. A client's is
// CoreFoundation's call of retainGuestInfo, which makes this one.
void retainGuestInfoOnce(ObjCBridge* bridge, GuestInfoHold& hold, uint32_t& info);
template <class Record>
void retainGuestInfoFirst(Record* rec) {
    retainGuestInfoOnce(rec->bridge, rec->hold, rec->info);
}

// CoreFoundation's retain of a record's info, for a client: the guest's
// retain, entered with the info. The first is the client's own, as above. A
// later one, around a delivery, answers the record itself where the guest
// answered the same info, and otherwise a copy of the record with the info it
// answered, which that hold's release frees: the callback is handed what
// retain answered, and so is the release after it. One the guest's turn was
// refused for owes the guest nothing, and its release calls nothing.
template <class Record>
const void* retainGuestInfo(const void* record) {
    auto* rec = static_cast<Record*>(const_cast<void*>(record));
    if (!rec->hold.retained) {
        retainGuestInfoFirst(rec);
        return record;
    }
    uint32_t answered = 0;
    const bool asked =
        callGuestInfo(rec->bridge, rec->hold.retain, rec->info, "retain", &answered);
    if (guestInfoKeepsTheRecord(rec->hold, asked, answered, rec->info)) return record;
    auto* another = new Record(*rec);
    noteGuestInfoCopy(1);
    another->hold.derived = true;
    another->hold.held = asked;
    if (asked) another->info = answered;
    return another;
}

// CoreFoundation's release of a record's info: the guest's release, entered
// with the info, where the guest is owed one.
template <class Record>
void releaseGuestInfo(const void* record) {
    auto* rec = static_cast<Record*>(const_cast<void*>(record));
    if (rec->hold.held) callGuestInfo(rec->bridge, rec->hold.release, rec->info, "release", nullptr);
    if (rec->hold.derived) {
        noteGuestInfoCopy(-1);
        delete rec;
    }
}

// The same two for the contexts that spell them without const: a file
// descriptor's and a stream client's.
template <class Record>
void* retainGuestInfoMutable(void* record) {
    return const_cast<void*>(retainGuestInfo<Record>(record));
}
template <class Record>
void releaseGuestInfoMutable(void* record) {
    releaseGuestInfo<Record>(record);
}

// What a timer, an observer and a descriptor are given as retain and
// release: CoreFoundation's holds on the record counted (`cf_holds`), and the
// guest's release entered later once the last has gone, where the guest is
// owed one. Neither enters guest code, since CoreFoundation may hold its own
// locks; see above.
template <class Record>
const void* countGuestInfoHold(const void* record) {
    auto* rec = static_cast<Record*>(const_cast<void*>(record));
    rec->cf_holds.fetch_add(1, std::memory_order_acq_rel);
    return record;
}
template <class Record>
void dropGuestInfoHold(const void* record) {
    auto* rec = static_cast<Record*>(const_cast<void*>(record));
    guestInfoHoldDropped(rec->bridge, rec->cf_holds, rec->hold, rec->info);
}
template <class Record>
void* countGuestInfoHoldMutable(void* record) {
    return const_cast<void*>(countGuestInfoHold<Record>(record));
}
template <class Record>
void dropGuestInfoHoldMutable(void* record) {
    dropGuestInfoHold<Record>(record);
}

// The hold CoreFoundation takes around a timer's or a descriptor's callout,
// taken inside the callout: where the guest gave a retain, it is entered with
// the record's info, the callout is given what it answers (`info`), and the
// release is entered with that when the hold goes. Nothing where the guest
// gave no retain, as CoreFoundation takes no hold then.
class GuestInfoCalloutHold {
public:
    template <class Record>
    explicit GuestInfoCalloutHold(const Record& rec) : bridge_(rec.bridge), info(rec.info) {
        if (!rec.hold.retain) return;
        uint32_t answered = 0;
        if (!callGuestInfo(bridge_, rec.hold.retain, rec.info, "retain", &answered)) return;
        info = answered;
        release_ = rec.hold.release;
    }
    ~GuestInfoCalloutHold() {
        if (release_) callGuestInfo(bridge_, release_, info, "release", nullptr);
    }
    GuestInfoCalloutHold(const GuestInfoCalloutHold&) = delete;
    GuestInfoCalloutHold& operator=(const GuestInfoCalloutHold&) = delete;

private:
    ObjCBridge* bridge_;
    uint32_t release_ = 0;

public:
    // What the callout is given.
    uint32_t info;
};

}  // namespace ios32
