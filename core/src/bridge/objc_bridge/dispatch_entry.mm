// Part of core/src/bridge/objc_bridge.mm: the C++ synchronisation aliases, the stream locks, the wait at a run-once gate, dispatch() and dispatchCore().
enum CxxSyncForm : uint8_t { kSyncSame = 1, kSyncTryLock, kSyncInit, kSyncWait, kSyncTimedWait,
                             kSyncJoin, kSyncDetach,
                             // flockfile and its two, on a stream's lock.
                             kSyncStream,
                             // libxml2's mutexes: nothing, for a null one.
                             kSyncXml,
                             // And the one that is the library's own.
                             kSyncXmlLibrary,
                             // @synchronized, on a lock lent to its object
                             // for as long as somebody is inside.
                             kSyncObjectEnter, kSyncObjectExit,
                             // A C++ object property's atomic copy, which is
                             // a call into the guest under a lock.
                             kSyncCxxCopy,
                             // A stdio call, which is not an alias at all:
                             // answered where it always was, holding its
                             // stream's lock. See the head of dispatchBody.
                             kStreamCall,
                             // <future>'s, which are several calls each, and
                             // a thread's end for it; see
                             // ObjCBridge::dispatchCxxFuture.
                             kFutSubWait, kFutWait, kFutSet, kFutAttach, kFutPromiseEnd,
                             kFutLetGo, kFutAssign, kFutStateEnd,
                             kExitTell, kExitReady, kExitNow,
                             // The mutexes that can be waited for to a time,
                             // likewise; see dispatchCxxTimedMutex.
                             kTimedMake, kTimedEnd, kTimedLock, kTimedTry, kTimedUnlock,
                             kSharedLock, kSharedTry, kSharedUnlock };
// And which of one form's it is: a call of the shared state's own and not of
// what holds it, one about an exception, one put off to the thread's end, one
// that makes the state ready and no more, one that frees what it ends; the
// recursive mutex's, and a reader's (of a constructor: the mutex that has
// readers).
enum CxxSyncHow : uint8_t { kOnState = 1, kAnException = 2, kAtThreadExit = 4, kReadyAlone = 8,
                            kFrees = 16, kRecursive = 32, kReader = 64 };
// Which argument of a kStreamCall is its stream, or which of the three the
// process starts with it writes to or reads from without naming one.
enum StreamArg : uint8_t { kStreamR0, kStreamR1, kStreamR2, kStreamR3, kStreamStdin,
                           kStreamStdout, kStreamStderr };
struct CxxSyncAlias {
    const char* cxx;
    const char* pthread;
    CxxSyncForm form;
    StreamArg stream = kStreamR0;
    uint8_t how = 0;
};
constexpr CxxSyncAlias kCxxSync[] = {
    {"__ZNSt3__15mutex4lockEv", "_pthread_mutex_lock", kSyncSame},
    {"__ZNSt3__15mutex6unlockEv", "_pthread_mutex_unlock", kSyncSame},
    {"__ZNSt3__15mutex8try_lockEv", "_pthread_mutex_trylock", kSyncTryLock},
    {"__ZNSt3__15mutexD1Ev", "_pthread_mutex_destroy", kSyncSame},
    {"__ZNSt3__15mutexD2Ev", "_pthread_mutex_destroy", kSyncSame},
    {"__ZNSt3__115recursive_mutexC1Ev", "_pthread_mutex_init", kSyncInit},
    {"__ZNSt3__115recursive_mutexC2Ev", "_pthread_mutex_init", kSyncInit},
    {"__ZNSt3__115recursive_mutexD1Ev", "_pthread_mutex_destroy", kSyncSame},
    {"__ZNSt3__115recursive_mutexD2Ev", "_pthread_mutex_destroy", kSyncSame},
    {"__ZNSt3__115recursive_mutex4lockEv", "_pthread_mutex_lock", kSyncSame},
    {"__ZNSt3__115recursive_mutex6unlockEv", "_pthread_mutex_unlock", kSyncSame},
    {"__ZNSt3__115recursive_mutex8try_lockEv", "_pthread_mutex_trylock", kSyncTryLock},
    {"__ZNSt3__118condition_variableD1Ev", "_pthread_cond_destroy", kSyncSame},
    {"__ZNSt3__118condition_variableD2Ev", "_pthread_cond_destroy", kSyncSame},
    {"__ZNSt3__118condition_variable10notify_oneEv", "_pthread_cond_signal", kSyncSame},
    {"__ZNSt3__118condition_variable10notify_allEv", "_pthread_cond_broadcast", kSyncSame},
    {"__ZNSt3__118condition_variable4waitERNS_11unique_lockINS_5mutexEEE", "_pthread_cond_wait",
     kSyncWait},
    {"__ZNSt3__118condition_variable15__do_timed_waitERNS_11unique_lockINS_5mutexEEENS_6chrono10time_pointINS5_12system_clockENS5_8durationIxNS_5ratioILx1ELx1000000000EEEEEEE",
     "_pthread_cond_timedwait", kSyncTimedWait},
    {"__ZNSt3__16thread4joinEv", "_pthread_join", kSyncJoin},
    {"__ZNSt3__16thread6detachEv", "_pthread_detach", kSyncDetach},
    {"__ZNSt3__117__assoc_sub_state10__sub_waitERNS_11unique_lockINS_5mutexEEE",
     "_pthread_cond_wait", kFutSubWait, kStreamR0, kOnState},
    {"__ZNSt3__117__assoc_sub_state4waitEv", "_pthread_cond_wait", kFutWait, kStreamR0, kOnState},
    {"__ZNSt3__117__assoc_sub_state4copyEv", "_pthread_cond_wait", kFutWait, kStreamR0,
     kOnState | kAnException},
    {"__ZNSt3__16futureIvE3getEv", "_pthread_cond_wait", kFutWait, kStreamR0, kAnException},
    {"__ZNSt3__16futureIvEC1EPNS_17__assoc_sub_stateE", "_pthread_mutex_lock", kFutAttach,
     kStreamR0, kOnState},
    {"__ZNSt3__16futureIvEC2EPNS_17__assoc_sub_stateE", "_pthread_mutex_lock", kFutAttach,
     kStreamR0, kOnState},
    {"__ZNSt3__17promiseIvE10get_futureEv", "_pthread_mutex_lock", kFutAttach},
    {"__ZNSt3__17promiseIvE9set_valueEv", "_pthread_cond_broadcast", kFutSet},
    {"__ZNSt3__17promiseIvE24set_value_at_thread_exitEv", "_pthread_cond_broadcast", kFutSet,
     kStreamR0, kAtThreadExit},
    {"__ZNSt3__17promiseIvE13set_exceptionESt13exception_ptr", "_pthread_cond_broadcast", kFutSet,
     kStreamR0, kAnException},
    {"__ZNSt3__17promiseIvE28set_exception_at_thread_exitESt13exception_ptr",
     "_pthread_cond_broadcast", kFutSet, kStreamR0, kAnException | kAtThreadExit},
    {"__ZNSt3__117__assoc_sub_state9set_valueEv", "_pthread_cond_broadcast", kFutSet, kStreamR0,
     kOnState},
    {"__ZNSt3__117__assoc_sub_state24set_value_at_thread_exitEv", "_pthread_cond_broadcast",
     kFutSet, kStreamR0, kOnState | kAtThreadExit},
    {"__ZNSt3__117__assoc_sub_state13set_exceptionESt13exception_ptr",
     "_pthread_cond_broadcast", kFutSet, kStreamR0, kOnState | kAnException},
    {"__ZNSt3__117__assoc_sub_state28set_exception_at_thread_exitESt13exception_ptr",
     "_pthread_cond_broadcast", kFutSet, kStreamR0, kOnState | kAnException | kAtThreadExit},
    {"__ZNSt3__117__assoc_sub_state12__make_readyEv", "_pthread_cond_broadcast", kFutSet,
     kStreamR0, kOnState | kReadyAlone},
    {"__ZNSt3__16futureIvED1Ev", "_pthread_mutex_destroy", kFutLetGo},
    {"__ZNSt3__16futureIvED2Ev", "_pthread_mutex_destroy", kFutLetGo},
    {"__ZNSt3__113shared_futureIvED1Ev", "_pthread_mutex_destroy", kFutLetGo},
    {"__ZNSt3__113shared_futureIvED2Ev", "_pthread_mutex_destroy", kFutLetGo},
    {"__ZNSt3__113shared_futureIvEaSERKS1_", "_pthread_mutex_destroy", kFutAssign},
    {"__ZNSt3__117__assoc_sub_state16__on_zero_sharedEv", "_pthread_mutex_destroy", kFutStateEnd,
     kStreamR0, kOnState | kFrees},
    {"__ZNSt3__117__assoc_sub_stateD0Ev", "_pthread_mutex_destroy", kFutStateEnd, kStreamR0, kFrees},
    {"__ZNSt3__117__assoc_sub_stateD1Ev", "_pthread_mutex_destroy", kFutStateEnd},
    {"__ZNSt3__117__assoc_sub_stateD2Ev", "_pthread_mutex_destroy", kFutStateEnd},
    {"__ZNSt3__17promiseIvED1Ev", "_pthread_cond_broadcast", kFutPromiseEnd},
    {"__ZNSt3__17promiseIvED2Ev", "_pthread_cond_broadcast", kFutPromiseEnd},
    {"__ZNSt3__125notify_all_at_thread_exitERNS_18condition_variableENS_11unique_lockINS_5mutexEEE",
     "_pthread_cond_broadcast", kExitTell},
    {"__ZNSt3__115__thread_struct25notify_all_at_thread_exitEPNS_18condition_variableEPNS_5mutexE",
     "_pthread_cond_broadcast", kExitTell, kStreamR0, kOnState},
    {"__ZNSt3__115__thread_struct27__make_ready_at_thread_exitEPNS_17__assoc_sub_stateE",
     "_pthread_cond_broadcast", kExitReady},
    {"__ZNSt3__115__thread_structD1Ev", "_pthread_cond_broadcast", kExitNow},
    {"__ZNSt3__115__thread_structD2Ev", "_pthread_cond_broadcast", kExitNow},
    // And as the thread's key ends it, `delete` and all.
    {"__ZNSt3__121__thread_specific_ptrINS_15__thread_structEE16__at_thread_exitEPv",
     "_pthread_cond_broadcast", kExitNow, kStreamR0, kFrees},
    {"__ZNSt3__111timed_mutexC1Ev", "_pthread_mutex_init", kTimedMake},
    {"__ZNSt3__111timed_mutexC2Ev", "_pthread_mutex_init", kTimedMake},
    {"__ZNSt3__111timed_mutexD1Ev", "_pthread_mutex_destroy", kTimedEnd},
    {"__ZNSt3__111timed_mutexD2Ev", "_pthread_mutex_destroy", kTimedEnd},
    {"__ZNSt3__111timed_mutex4lockEv", "_pthread_cond_wait", kTimedLock},
    {"__ZNSt3__111timed_mutex8try_lockEv", "_pthread_mutex_trylock", kTimedTry},
    {"__ZNSt3__111timed_mutex6unlockEv", "_pthread_cond_signal", kTimedUnlock},
    {"__ZNSt3__121recursive_timed_mutexC1Ev", "_pthread_mutex_init", kTimedMake, kStreamR0, kRecursive},
    {"__ZNSt3__121recursive_timed_mutexC2Ev", "_pthread_mutex_init", kTimedMake, kStreamR0, kRecursive},
    {"__ZNSt3__121recursive_timed_mutexD1Ev", "_pthread_mutex_destroy", kTimedEnd},
    {"__ZNSt3__121recursive_timed_mutexD2Ev", "_pthread_mutex_destroy", kTimedEnd},
    {"__ZNSt3__121recursive_timed_mutex4lockEv", "_pthread_cond_wait", kTimedLock, kStreamR0, kRecursive},
    {"__ZNSt3__121recursive_timed_mutex8try_lockEv", "_pthread_mutex_trylock", kTimedTry, kStreamR0,
     kRecursive},
    {"__ZNSt3__121recursive_timed_mutex6unlockEv", "_pthread_cond_signal", kTimedUnlock, kStreamR0,
     kRecursive},
    // std::shared_timed_mutex is its base and nothing more.
    {"__ZNSt3__118shared_timed_mutexC1Ev", "_pthread_mutex_init", kTimedMake, kStreamR0, kReader},
    {"__ZNSt3__118shared_timed_mutexC2Ev", "_pthread_mutex_init", kTimedMake, kStreamR0, kReader},
    {"__ZNSt3__119__shared_mutex_baseC1Ev", "_pthread_mutex_init", kTimedMake, kStreamR0, kReader},
    {"__ZNSt3__119__shared_mutex_baseC2Ev", "_pthread_mutex_init", kTimedMake, kStreamR0, kReader},
    {"__ZNSt3__118shared_timed_mutex4lockEv", "_pthread_cond_wait", kSharedLock},
    {"__ZNSt3__119__shared_mutex_base4lockEv", "_pthread_cond_wait", kSharedLock},
    {"__ZNSt3__118shared_timed_mutex11lock_sharedEv", "_pthread_cond_wait", kSharedLock, kStreamR0, kReader},
    {"__ZNSt3__119__shared_mutex_base11lock_sharedEv", "_pthread_cond_wait", kSharedLock, kStreamR0, kReader},
    {"__ZNSt3__118shared_timed_mutex8try_lockEv", "_pthread_mutex_lock", kSharedTry},
    {"__ZNSt3__119__shared_mutex_base8try_lockEv", "_pthread_mutex_lock", kSharedTry},
    {"__ZNSt3__118shared_timed_mutex15try_lock_sharedEv", "_pthread_mutex_lock", kSharedTry, kStreamR0,
     kReader},
    {"__ZNSt3__119__shared_mutex_base15try_lock_sharedEv", "_pthread_mutex_lock", kSharedTry, kStreamR0,
     kReader},
    {"__ZNSt3__118shared_timed_mutex6unlockEv", "_pthread_cond_broadcast", kSharedUnlock},
    {"__ZNSt3__119__shared_mutex_base6unlockEv", "_pthread_cond_broadcast", kSharedUnlock},
    {"__ZNSt3__118shared_timed_mutex13unlock_sharedEv", "_pthread_cond_signal", kSharedUnlock, kStreamR0,
     kReader},
    {"__ZNSt3__119__shared_mutex_base13unlock_sharedEv", "_pthread_cond_signal", kSharedUnlock, kStreamR0,
     kReader},
    // The mutex shared_ptr's atomic_* free functions take, which libc++ picks
    // from a table of sixteen by hashing the pointer. LibcBridge's
    // __get_sp_mut hands out one guest cell for every pointer, and locking it
    // is locking a guest mutex keyed by that cell: coarser than libc++'s
    // sixteen, never wrong, and nothing else is kept at that address. It was
    // nothing at all, written for guest threads that took turns on one
    // context.
    {"__ZNSt3__18__sp_mut4lockEv", "_pthread_mutex_lock", kSyncSame},
    {"__ZNSt3__18__sp_mut6unlockEv", "_pthread_mutex_unlock", kSyncSame},
    // std::call_once(flag, arg, fn) out of line: the flag a guest word whose
    // done value is ~0 -- the guest's inline test before the call is "!= ~0"
    // -- and the function called with the argument. Word for word
    // dispatch_once_f(predicate, context, function), registers and all, so it
    // is that call and not a second copy of it: a caller that finds it
    // running waits until it has run (see the dispatch_once bridge). It used
    // to mark the flag done before the call, so that a second thread went on
    // with whatever the function had not finished making. One difference
    // libc++ has is not kept: a function that throws leaves a libc++ flag
    // clear for the next caller to try, and leaves this one done, as a block
    // that raises leaves dispatch_once's.
    {"__ZNSt3__111__call_onceERVmPvPFvS2_E", "_dispatch_once_f", kSyncSame},
    // A stream held against the guest's other threads: the guest mutex keyed
    // by the stream's handle. A handle is the address of a FILE slot in a
    // page of its own (LibcBridge::kFileHandleBase), so it is never the
    // address of a mutex of the guest's, and the slot's first word is zero,
    // which reads as the normal type. The guest mutex is recursive whatever
    // its type, which is what POSIX asks of these. ftrylockfile answers as
    // pthread_mutex_trylock does: zero when it took the lock.
    //
    // Not the host's flockfile on the host's FILE. That lock belongs to a host
    // thread, and the main context and a callback can be one host thread
    // between them, or one context run by two; the guest mutex belongs to the
    // context that took it.
    {"_flockfile", "_pthread_mutex_lock", kSyncStream},
    {"_funlockfile", "_pthread_mutex_unlock", kSyncStream},
    {"_ftrylockfile", "_pthread_mutex_trylock", kSyncStream},
    // libxml2's mutexes, which XmlBridge makes as pthread mutexes. Answered
    // there they could not wait: that is inside the bridge's section, and the
    // thread that holds one needs the section to let go of it.
    {"_xmlMutexLock", "_pthread_mutex_lock", kSyncXml},
    {"_xmlMutexUnlock", "_pthread_mutex_unlock", kSyncXml},
    {"_xmlRMutexLock", "_pthread_mutex_lock", kSyncXml},
    {"_xmlRMutexUnlock", "_pthread_mutex_unlock", kSyncXml},
    {"_xmlLockLibrary", "_pthread_mutex_lock", kSyncXmlLibrary},
    {"_xmlUnlockLibrary", "_pthread_mutex_unlock", kSyncXmlLibrary},
    {"_xmlGetThreadId", "_pthread_self", kSyncSame},
    // @synchronized: the guest mutex of a cell lent to the object, recursive
    // as the runtime's is (see lendObjectLock). These two answered success and
    // did nothing, written when the guest's threads took turns on one context;
    // with each on a host thread of its own, two of them walked one array
    // under one @synchronized, and CoreFoundation raised for it.
    {"_objc_sync_enter", "_pthread_mutex_lock", kSyncObjectEnter},
    {"_objc_sync_exit", "_pthread_mutex_unlock", kSyncObjectExit},
    // An atomic property holding a C++ object: the guest's own copy
    // constructor or assignment, run on its own two pointers. The runtime
    // holds a lock of each pointer's around it, so that a getter never copies
    // what a setter has half written; one lock for every property here, which
    // is coarser and never wrong.
    {"_objc_copyCppObjectAtomic", "_pthread_mutex_lock", kSyncCxxCopy},
    // And every stdio call LibcBridge answers that touches a stream, which
    // POSIX has behave as if it took the stream's lock for its length: a
    // plain fputs from one thread waits while another holds the stream with
    // flockfile. Which argument is the stream, or which standard stream the
    // call writes to or reads from without naming one. Not __srget and
    // __swbuf, which are what getc_unlocked and putc_unlocked call, and not
    // what opens a stream.
    {"_clearerr", nullptr, kStreamCall, kStreamR0},
    {"_fclose", nullptr, kStreamCall, kStreamR0},
    {"_feof", nullptr, kStreamCall, kStreamR0},
    {"_ferror", nullptr, kStreamCall, kStreamR0},
    {"_fflush", nullptr, kStreamCall, kStreamR0},
    {"_fgetc", nullptr, kStreamCall, kStreamR0},
    {"_fgetln", nullptr, kStreamCall, kStreamR0},
    {"_fgetpos", nullptr, kStreamCall, kStreamR0},
    {"_fgets", nullptr, kStreamCall, kStreamR2},
    {"_fgetwc", nullptr, kStreamCall, kStreamR0},
    {"_fgetws", nullptr, kStreamCall, kStreamR2},
    {"_fileno", nullptr, kStreamCall, kStreamR0},
    {"_fprintf", nullptr, kStreamCall, kStreamR0},
    {"_fputc", nullptr, kStreamCall, kStreamR1},
    {"_fputs", nullptr, kStreamCall, kStreamR1},
    {"_fputwc", nullptr, kStreamCall, kStreamR1},
    {"_fputws", nullptr, kStreamCall, kStreamR1},
    {"_fread", nullptr, kStreamCall, kStreamR3},
    {"_freopen", nullptr, kStreamCall, kStreamR2},
    {"_fscanf", nullptr, kStreamCall, kStreamR0},
    {"_fseek", nullptr, kStreamCall, kStreamR0},
    {"_fseeko", nullptr, kStreamCall, kStreamR0},
    {"_fsetpos", nullptr, kStreamCall, kStreamR0},
    {"_ftell", nullptr, kStreamCall, kStreamR0},
    {"_ftello", nullptr, kStreamCall, kStreamR0},
    {"_fwprintf", nullptr, kStreamCall, kStreamR0},
    {"_fwrite", nullptr, kStreamCall, kStreamR3},
    {"_getc", nullptr, kStreamCall, kStreamR0},
    {"_getchar", nullptr, kStreamCall, kStreamStdin},
    {"_getdelim", nullptr, kStreamCall, kStreamR3},
    {"_getline", nullptr, kStreamCall, kStreamR2},
    {"_perror", nullptr, kStreamCall, kStreamStderr},
    {"_printf", nullptr, kStreamCall, kStreamStdout},
    {"_putc", nullptr, kStreamCall, kStreamR1},
    {"_putchar", nullptr, kStreamCall, kStreamStdout},
    {"_puts", nullptr, kStreamCall, kStreamStdout},
    {"_putw", nullptr, kStreamCall, kStreamR1},
    {"_rewind", nullptr, kStreamCall, kStreamR0},
    {"_scanf", nullptr, kStreamCall, kStreamStdin},
    {"_setbuf", nullptr, kStreamCall, kStreamR0},
    {"_setvbuf", nullptr, kStreamCall, kStreamR0},
    {"_ungetc", nullptr, kStreamCall, kStreamR1},
    {"_vfprintf", nullptr, kStreamCall, kStreamR0},
    {"_vfwprintf", nullptr, kStreamCall, kStreamR0},
    {"_vprintf", nullptr, kStreamCall, kStreamStdout},
    {"_vscanf", nullptr, kStreamCall, kStreamStdin},
};
// An alias's place in the table, plus two, is what cxx_sync_ holds.
static_assert(std::size(kCxxSync) + 2 <= 255, "kCxxSync's places fit in a byte");
}  // namespace

bool ObjCBridge::isStreamCall(const void* alias) {
    return static_cast<const CxxSyncAlias*>(alias)->form == kStreamCall;
}

// Asked of every trap, so it is one relaxed load once an index has been
// looked at: 1 for "not one of these", and the alias's place in kCxxSync plus
// two for one that is. The first look at an index takes a lock, which a
// second thread asking about the same index at the same moment waits on.
const void* ObjCBridge::cxxSyncAliasFor(uint32_t import_index) {
    const size_t cap = loader_.imports().capacity();
    std::call_once(cxx_sync_once_, [&] {
        cxx_sync_size_ = cap;
        cxx_sync_.reset(new std::atomic<uint8_t>[cap]);
        for (size_t i = 0; i < cap; ++i) cxx_sync_[i].store(0, std::memory_order_relaxed);
    });
    if (import_index >= cxx_sync_size_) return nullptr;
    uint8_t state = cxx_sync_[import_index].load(std::memory_order_relaxed);
    if (state == 0) {
        std::lock_guard<std::mutex> held(cxx_sync_mutex_);
        state = 1;
        if (import_index < loader_.imports().size()) {
            const std::string& name = loader_.imports()[import_index].symbol;
            for (size_t k = 0; k < std::size(kCxxSync); ++k)
                if (name == kCxxSync[k].cxx) state = static_cast<uint8_t>(k + 2);
        }
        cxx_sync_[import_index].store(state, std::memory_order_relaxed);
    }
    return state > 1 ? &kCxxSync[state - 2] : nullptr;
}

// One pthread import, called as the guest would call it, for the forms that
// make several. *finished is false when it blocked and left the pc on the
// trap -- the caller then gives the guest back its own registers, and the
// retry arrives as the call it was part of.
// One attribute object saying PTHREAD_MUTEX_RECURSIVE, made once in guest
// memory, for std::recursive_mutex's constructor to hand pthread_mutex_init.
uint32_t ObjCBridge::recursiveMutexAttr() {
    std::lock_guard<std::mutex> held(cxx_sync_mutex_);
    if (!recursive_mutex_attr_) {
        if (const uint32_t cell = allocGuest(12)) {
            memory_.write<uint32_t>(cell, kMutexAttrSig);
            memory_.write<uint32_t>(cell + 4, 2);
            memory_.write<uint32_t>(cell + 8, 0);
            recursive_mutex_attr_ = cell;
        }
    }
    return recursive_mutex_attr_;
}

// The mutex of xmlLockLibrary, which a program may hold while it calls anything.
uint32_t ObjCBridge::xmlLibraryMutex() {
    std::lock_guard<std::mutex> held(cxx_sync_mutex_);
    if (!xml_library_mutex_) xml_library_mutex_ = newRecursiveMutex();
    return xml_library_mutex_;
}

// The mutex an atomic C++ object property is copied under.
uint32_t ObjCBridge::cxxCopyMutex() {
    std::lock_guard<std::mutex> held(cxx_sync_mutex_);
    if (!cxx_copy_mutex_) cxx_copy_mutex_ = newRecursiveMutex();
    return cxx_copy_mutex_;
}

uint32_t ObjCBridge::newRecursiveMutex() {
    const uint32_t cell = allocGuest(44);
    if (cell) {
        memset(memory_.host(cell), 0, 44);
        memory_.write<uint32_t>(cell, 0x32AAABA2u);  // PTHREAD_RECURSIVE_MUTEX_INITIALIZER
    }
    return cell;
}

// The lock @synchronized takes for an object.
//
// The runtime keeps a list of locks, each lent to one object for as long as
// any thread is inside a section on it or waiting to be, and lends it to
// another object afterwards; so does this, and for its reason: a guest
// synchronises on as many objects as it likes, and a guest mutex's record is
// kept for good. `users` counts the enters not yet answered by an exit, the
// ones still waiting included. The list is as long as the most objects ever
// held at once, which is a few.
//
// By the guest's word for the object and not by the object: the compiler hands
// objc_sync_exit the word it handed objc_sync_enter, so the pair always
// meets, also where the object has gone in between.
uint32_t ObjCBridge::lendObjectLock(uint32_t object) {
    std::lock_guard<std::mutex> held(object_locks_mutex_);
    ObjectLock* idle = nullptr;
    for (ObjectLock& lock : object_locks_) {
        if (lock.users && lock.object == object) {
            ++lock.users;
            return lock.cell;
        }
        if (!lock.users && !idle) idle = &lock;
    }
    if (!idle) {
        const uint32_t cell = newRecursiveMutex();
        if (!cell) return 0;
        idle = &object_locks_.emplace_back(ObjectLock{0, cell, 0});
    }
    idle->object = object;
    idle->users = 1;
    return idle->cell;
}

uint32_t ObjCBridge::objectLock(uint32_t object) {
    std::lock_guard<std::mutex> held(object_locks_mutex_);
    for (const ObjectLock& lock : object_locks_)
        if (lock.users && lock.object == object) return lock.cell;
    return 0;
}

void ObjCBridge::giveBackObjectLock(uint32_t cell) {
    std::lock_guard<std::mutex> held(object_locks_mutex_);
    for (ObjectLock& lock : object_locks_)
        if (lock.cell == cell && lock.users) --lock.users;
}

BridgeResult ObjCBridge::pthreadAs(Interpreter& interpreter, const char* name,
                                   std::initializer_list<uint32_t> args, bool* finished) {
    CpuState& cpu = interpreter.cpu();
    const uint32_t at = cpu.pc(), back = cpu.lr();
    int i = 0;
    for (uint32_t v : args) cpu.r[i++] = v;
    uint32_t target;
    {
        std::lock_guard<std::mutex> held(cxx_sync_mutex_);
        uint32_t& slot = cxx_sync_targets_[name];
        if (!slot) slot = loader_.importIndexForTrap(loader_.trapForSymbol(name)) + 1;
        target = slot;
    }
    BridgeResult r = dispatchBody(interpreter, target - 1);
    *finished = cpu.pc() != at;
    // A finished call has jumped to the return address; the form decides
    // whether that is where the guest goes, so the pc is put back.
    if (*finished) {
        cpu.pc() = at;
        cpu.lr() = back;
    }
    return r;
}

BridgeResult ObjCBridge::dispatchCxxSync(Interpreter& interpreter, const void* which) {
    const auto& alias = *static_cast<const CxxSyncAlias*>(which);
    if (alias.form >= kTimedMake) return dispatchCxxTimedMutex(interpreter, which);
    if (alias.form >= kFutSubWait) return dispatchCxxFuture(interpreter, which);
    CpuState& cpu = interpreter.cpu();
    const uint32_t saved[4] = {cpu.r[0], cpu.r[1], cpu.r[2], cpu.r[3]};
    const uint32_t at = cpu.pc();
    auto answered = [&](uint32_t value) {
        returnToGuest(interpreter, value);
        BridgeResult r;
        r.handled = true;
        return r;
    };
    uint32_t object_lock = 0;
    switch (alias.form) {
        case kSyncObjectEnter:
            // @synchronized(nil) is nothing, on the way in and on the way out.
            if (saved[0]) object_lock = lendObjectLock(saved[0]);
            if (!object_lock) return answered(0);
            cpu.r[0] = object_lock;
            break;
        case kSyncObjectExit:
            if (!saved[0]) return answered(0);
            // Not inside: OBJC_SYNC_NOT_OWNING_THREAD_ERROR, and nothing let
            // go of.
            object_lock = objectLock(saved[0]);
            if (guest_mutex_real_ &&
                (!object_lock || guestMutexOwner(object_lock) != contextId()))
                return answered(static_cast<uint32_t>(-1));
            if (!object_lock) return answered(0);
            cpu.r[0] = object_lock;
            break;
        case kSyncCxxCopy: {
            const uint32_t mutex = cxxCopyMutex(), back = cpu.lr();
            bool finished = true;
            if (mutex) {
                BridgeResult waited =
                    pthreadAs(interpreter, "_pthread_mutex_lock", {mutex}, &finished);
                if (!finished || !waited.handled) {
                    for (int i = 0; i < 4; ++i) cpu.r[i] = saved[i];
                    return waited;
                }
            }
            std::string why;
            const bool copied =
                !saved[2] || callGuestPointer(saved[2], {saved[0], saved[1]}, {}, nullptr, &why);
            if (mutex) pthreadAs(interpreter, "_pthread_mutex_unlock", {mutex}, &finished);
            cpu.lr() = back;
            if (copied) return answered(0);
            BridgeResult failed;
            failed.error = "objc_copyCppObjectAtomic's copy: " + why;
            return failed;
        }
        case kSyncInit:
            // std::recursive_mutex is the one libc++ constructor that reaches
            // here, and it asks for PTHREAD_MUTEX_RECURSIVE: attributes saying
            // so, in the layout the attribute shims write.
            cpu.r[1] = recursiveMutexAttr();
            break;
        case kSyncWait:
            // A unique_lock is the mutex's address and whether it owns it.
            cpu.r[1] = memory_.read<uint32_t>(saved[1]);
            break;
        case kSyncTimedWait: {
            // The deadline is a time_point of system_clock in nanoseconds, by
            // value in r2:r3, and pthread wants a timespec it can read.
            const int64_t ns = static_cast<int64_t>(static_cast<uint64_t>(saved[2]) |
                                                    (static_cast<uint64_t>(saved[3]) << 32));
            // On the caller's own stack, where libc++ has it.
            const uint32_t cell = (cpu.sp() - 8) & ~7u;
            memory_.write<uint32_t>(cell, static_cast<uint32_t>(ns / 1000000000ll));
            memory_.write<uint32_t>(cell + 4, static_cast<uint32_t>(ns % 1000000000ll));
            cpu.r[1] = memory_.read<uint32_t>(saved[1]);
            cpu.r[2] = cell;
            break;
        }
        case kSyncJoin:
        case kSyncDetach:
            cpu.r[0] = memory_.read<uint32_t>(saved[0]);  // the thread's pthread_t
            cpu.r[1] = 0;
            break;
        case kSyncStream:
            // A word that is not one of our streams has no lock to take, and
            // is answered as taken, which is what the old answer said of
            // every stream.
            if (LibcBridge::fileIndex(saved[0]) >= LibcBridge::kFileHandleSlots) return answered(0);
            // From here on every stdio call takes its stream's lock; see the
            // head of dispatchBody.
            stream_locks_.store(true, std::memory_order_relaxed);
            break;
        case kSyncXmlLibrary:
            cpu.r[0] = xmlLibraryMutex();
            [[fallthrough]];
        case kSyncXml:
            if (!cpu.r[0]) return answered(0);
            break;
        default:
            break;
    }
    // The pthread import it goes to, made the first time and kept by name.
    uint32_t target;
    {
        std::lock_guard<std::mutex> held(cxx_sync_mutex_);
        uint32_t& slot = cxx_sync_targets_[alias.pthread];
        if (!slot) slot = loader_.importIndexForTrap(loader_.trapForSymbol(alias.pthread)) + 1;
        target = slot;
    }
    BridgeResult r = dispatchBody(interpreter, target - 1);
    // Out of the section, or never let in: put back for a retry, which counts
    // itself again, or given up.
    if (object_lock && (alias.form == kSyncObjectExit || cpu.pc() == at || !r.handled))
        giveBackObjectLock(object_lock);
    if (cpu.pc() == at) {
        for (int i = 0; i < 4; ++i) cpu.r[i] = saved[i];
        return r;
    }
    if (!r.handled) return r;
    if (alias.form == kSyncTryLock) cpu.r[0] = cpu.r[0] == 0 ? 1 : 0;
    // Joined or detached, the std::thread no longer names a thread.
    if (alias.form == kSyncJoin || alias.form == kSyncDetach) memory_.write<uint32_t>(saved[0], 0);
    return r;
}

// A stdio call's stream lock, taken before the call and let go after it.
//
// Only once the guest has locked a stream itself (stream_locks_): until then
// nothing can be holding one, and a stdio call is one trap made inside the
// bridge's section, which no other stdio call can be inside at the same time.
// Afterwards a call on a stream another context holds has to wait for it, and
// that wait cannot be made inside the section -- the holder needs the section
// for its own calls and for its funlockfile -- so the lock is taken here,
// ahead of the section, as the guest mutex it is (pthreadAs), and taken every
// time rather than only when somebody else seems to hold it: a look at the
// owner and then the call would leave a holder's flockfile room to land in
// between, and its next call would follow this one's into the middle of the
// run it had meant to keep together. The guest mutex is recursive, so a
// holder's own calls go straight through.
//
// The registers are the call's own again afterwards, whatever the lock did
// with them. A lock that left the pc on the trap -- the main context's wait
// against a holder it may not wait for, put back for a retry -- makes the
// call wait with it: the answer is the lock's, the call is made again, and
// nothing is held.
bool ObjCBridge::takeStreamLock(Interpreter& interpreter, const void* which, uint32_t* held,
                                BridgeResult* out) {
    const auto& alias = *static_cast<const CxxSyncAlias*>(which);
    CpuState& cpu = interpreter.cpu();
    const uint32_t stream = alias.stream == kStreamStdin    ? LibcBridge::kStdinHandle
                            : alias.stream == kStreamStdout ? LibcBridge::kStdoutHandle
                            : alias.stream == kStreamStderr ? LibcBridge::kStderrHandle
                                                            : cpu.r[alias.stream];
    *held = 0;
    // fflush(NULL), or a word that is not one of our streams: no lock.
    if (LibcBridge::fileIndex(stream) >= LibcBridge::kFileHandleSlots) return true;
    const uint32_t saved[4] = {cpu.r[0], cpu.r[1], cpu.r[2], cpu.r[3]};
    const uint32_t at = cpu.pc(), back = cpu.lr();
    bool finished = false;
    BridgeResult r = pthreadAs(interpreter, "_pthread_mutex_lock", {stream}, &finished);
    for (int i = 0; i < 4; ++i) cpu.r[i] = saved[i];
    cpu.pc() = at;
    cpu.lr() = back;
    // Nothing answered the lock at all -- no room left for its trap -- and
    // the call is made as it was before there were stream locks.
    if (!r.handled) return true;
    if (!finished) {
        *out = r;
        return false;
    }
    *held = stream;
    return true;
}

// And let go, keeping every register the call left -- its answer, and the pc
// it goes on at or the trap it is to be made again from.
void ObjCBridge::dropStreamLock(Interpreter& interpreter, uint32_t stream) {
    CpuState& cpu = interpreter.cpu();
    const uint32_t saved[4] = {cpu.r[0], cpu.r[1], cpu.r[2], cpu.r[3]};
    const uint32_t at = cpu.pc(), back = cpu.lr();
    bool finished = false;
    pthreadAs(interpreter, "_pthread_mutex_unlock", {stream}, &finished);
    for (int i = 0; i < 4; ++i) cpu.r[i] = saved[i];
    cpu.pc() = at;
    cpu.lr() = back;
}

// The wait at a gate one context runs code behind and every other waits at:
// dispatch_once's predicate and a function-local static's guard, each keyed by
// its address in once_runners_. The caller holds the bridge's section, so
// what this finds in the table is still so when it returns Free and the
// caller writes itself in.
//
// A guest thread that finds another context running it is put back to try
// the trap again after a yield, as a semaphore wait is. The main context waits
// here, pumping the threads that can finish it, for as long as `running`
// says so -- bounded, because a runner that never comes back would otherwise
// hold the main thread for good; past the bound it goes on and says so. The
// context already running it is its code re-entering its own gate, which a
// device deadlocks on, and is the caller's to let through.
ObjCBridge::OnceWait ObjCBridge::waitForOnceRunner(Interpreter& interpreter, uint32_t gate,
                                                   const char* what,
                                                   const std::function<bool()>& running) {
    const void* runner = nullptr;
    {
        std::lock_guard<std::mutex> held(once_mutex_);
        auto it = once_runners_.find(gate);
        if (it == once_runners_.end()) return OnceWait::Free;
        runner = it->second;
    }
    if (runner == (const void*)current_thread_) return OnceWait::Mine;
    if (current_thread_) {
        // Back to the trap after a yield; see the semaphore.
        libc_.requestYield();
        if (interpreter.inCompiled()) {
            ++spurious_wakes_;
            interpreter.requestParkUnwind();
        }
        return OnceWait::Again;
    }
    waitOnMain(interpreter, what, gate, 0.0, [&] { return !running(); });
    return OnceWait::Waited;
}

// The main context's wait for what another thread of the guest's has yet to
// do: a semaphore's post, a block's end, a group's last, a dispatch_once.
//
// A guest thread is put back on its trap and parks there. The main context
// waits here, and between two looks at `done` runs what nothing else can: the
// UI sends of the guest's other threads, which are made on this thread and
// may stand between one of them and the very thing waited for, the work the
// pump runs, and the stop a collector asked of this thread, as the condition
// wait does. Past a few looks the poster is on a core of its own, and the turn
// is lent to it for a moment at a time.
//
// Until the guest's own deadline, where it set one, in the clock dispatch_time
// answers in; `deadline` is 0 where it did not, and a device then waits for as
// long as it takes. Here for ten seconds, and then on without it, said in the
// log: what these callers hold up is the whole launcher. The bounds were a
// quarter of a second for a dispatch semaphore, fifty milliseconds for a Mach
// one and four thousand looks for a POSIX one -- a few milliseconds -- from
// when the guest's threads ran only inside this loop, and a guest whose main
// thread waited for a second's work on another thread went on without it and
// used what was not there yet.
//
// Called with the section and the turn held, and answers whether `done` did.
bool ObjCBridge::waitOnMain(Interpreter& interpreter, const char* what, uint32_t at,
                            double deadline, const std::function<bool()>& done) {
    const double began = CFAbsoluteTimeGetCurrent();
    bool got = false;
    for (uint64_t spin = 0;; ++spin) {
        if (!shut_down_) runPendingMainHops();
        if (__builtin_expect(machThreadsHonest(), 0) &&
            main_suspends_.load(std::memory_order_acquire) > 0) {
            const LentTurn parked = lendGuestTurn();
            parkMainContext(interpreter);
            regainGuestTurn(parked);
        }
        libc_.requestYield();
        if (!pumping_) pumpThreads();
        // A framework's thread can be the one that ends the wait, and no
        // yield of ours reaches that; see handOverGuestTurn.
        handOverGuestTurn();
        // A block's end on a thread of its own is found here.
        reapThreadedQueues();
        // Asked before the clock is, so that what arrived during the last
        // sleep is taken.
        if ((got = done())) break;
        if (stop_threads_.load(std::memory_order_relaxed) || goodbyeOverran()) break;
        if (deadline != 0.0) {
            if (dispatchNow() / 1e9 >= deadline) break;
        } else if (CFAbsoluteTimeGetCurrent() - began >= kMainWaitGiveUp) {
            if (++main_waits_given_up_ <= 8)
                NSLog(@"ios32: main has waited %.0f s for %s %#x (from %#x) and goes on "
                      @"without it",
                      kMainWaitGiveUp, what, at, interpreter.cpu().lr() & ~1u);
            break;
        }
        if (spin >= kMainWaitSpins) yieldGuestTurn(kMainWaitYield);
    }
    // The pump may have run guest code on this interpreter's host thread.
    current_ = &interpreter;
    return got;
}

// OSSpinLock's word, kept the way the real lock keeps it.
//
// The guest's locks are this side's table, keyed by the lock's address, and
// the word itself was left as the guest initialised it -- zero. Code of this
// era reads the word: RegexKitLite asserts `rkl_cacheSpinLock !=
// (OSSpinLock)0` right after taking it, and a guest built on it ended every
// regex match in that NSAssert. So a lock or a successful try that completes leaves the
// word non-zero, and an unlock that leaves nobody holding it puts it back.
// Only OSSpinLock: a pthread mutex's first word is its signature, which this
// must not touch.
BridgeResult ObjCBridge::dispatch(Interpreter& interpreter, uint32_t import_index) {
    // What FPCR the bridge finds, where m32run --fpcr-boundary asks.
    fpcrAtDispatch(interpreter, import_index);
    sayCall(interpreter, import_index);
    uint8_t spin = import_index < spin_kind_.size()
                       ? __atomic_load_n(&spin_kind_[import_index], __ATOMIC_RELAXED)
                       : 0;
    // A trap handed out after the load -- dlsym's answer, mostly -- arriving
    // for the first time: what its name decides is read now, as an import's
    // is at the load. See classifyLateImport.
    if (__builtin_expect(spin == kSpinUnread, 0)) {
        classifyLateImport(import_index);
        spin = __atomic_load_n(&spin_kind_[import_index], __ATOMIC_RELAXED);
    }
    if (__builtin_expect(spin == 0, 1)) return dispatchCore(interpreter, import_index);
    if (spin >= kCancelPoint) return dispatchCancellationPoint(interpreter, import_index, spin == kCancelWait);
    CpuState& c = interpreter.cpu();
    const uint32_t word = c.r[0];
    const uint32_t back = c.lr() & ~1u;
    BridgeResult r = dispatchCore(interpreter, import_index);
    const bool completed = c.pc() == back;
    if (completed && word && memory_.isMapped(word) &&
        memory_.regionEnd(word) >= static_cast<uint64_t>(word) + 4) {
        if (spin == 1 || (spin == 2 && c.r[0] != 0)) {
            memory_.write<uint32_t>(word, 1);
        } else if (spin == 3) {
            GuestMutex* m = guestMutexLookUp(word);
            if (!m || m->owner.load(std::memory_order_acquire) == 0) memory_.write<uint32_t>(word, 0);
        }
    }
    return r;
}

// Whether a call is one a cancelled thread ends in, by its name: POSIX's list as
// iOS 9's libsystem_kernel and libsystem_pthread keep it, which is every call that
// may wait for something outside the thread but a mutex. Read once per import
// (classifyImports).
uint8_t ObjCBridge::cancellationPoint(const std::string& name) {
    static const std::unordered_set<std::string_view> points = {
        "_pthread_testcancel", "_pthread_join", "_sem_wait", "_usleep", "_sleep", "_nanosleep", kSleepForSymbol,
        "_read", "_readv", "_pread", "_write", "_writev", "_pwrite", "_open", "_openat", "_close", "_fcntl",
        "_fsync", "_msync", "_tcdrain", "_select", "_pselect", "_poll", "_accept", "_connect", "_recv",
        "_recvfrom", "_recvmsg", "_send", "_sendto", "_sendmsg", "_wait", "_wait3", "_wait4", "_waitpid",
        "_pause", "_sigwait", "_sigsuspend", "_system"};
    // The variants a header picks by a macro end in $UNIX2003, $DARWIN_EXTSN and
    // the like; the one that ends in $NOCANCEL is the one that is not.
    if (name.find("$NOCANCEL") != name.npos) return 0;
    const std::string_view plain = std::string_view(name).substr(0, name.find('$'));
    if (plain == "_pthread_cond_wait" || plain == "_pthread_cond_timedwait" ||
        plain == "_pthread_cond_timedwait_relative_np")
        return kCancelWait;
    return points.count(plain) ? kCancelPoint : uint8_t{0};
}

// A call a thread that was cancelled ends in: at its start if it had been
// asked by then, and otherwise out of the wait the call is.
//
// pthread_cancel only asks (GuestThread::cancel_asked). Answered with nothing,
// a guest that ends its worker by cancelling it and joining it never came back
// from the join, for the worker was in its wait for good. The thread is ended
// here as pthread_exit ends one, with PTHREAD_CANCELED for its joiner; its
// cleanup handlers and its keys' destructors follow (hostedThreadMain). A wait on
// a condition has its mutex back first, for the handler that unlocks it: the
// wait itself sees to that, by coming back as if it had been signalled. A thread
// cancelled while it computes goes on to its next such call, whatever its
// type says: the asynchronous one ends nothing on an iPhone 5 (tools/devprobe,
// os.thread.cancel).
BridgeResult ObjCBridge::dispatchCancellationPoint(Interpreter& interpreter, uint32_t import_index,
                                                   bool cond_wait) {
    if (!cond_wait && cancelledHere()) return endCancelledThread(interpreter);
    const uint32_t back = interpreter.cpu().lr() & ~1u;
    BridgeResult r = dispatchCore(interpreter, import_index);
    // A wait inside the call that was cut short by it says so with -1. One that
    // came to its end has its answer read, and the next one ends the thread.
    if (r.handled && cancelledHere() && interpreter.cpu().pc() == back &&
        (cond_wait || interpreter.cpu().r[0] == UINT32_MAX))
        return endCancelledThread(interpreter);
    return r;
}

bool ObjCBridge::cancelledHere() const {
    const GuestThread* t = current_thread_;
    return t && t->cancel_asked.load(std::memory_order_acquire) && t->cancel_state == kCancelEnabled;
}

BridgeResult ObjCBridge::endCancelledThread(Interpreter& interpreter) {
    BridgeSection section(*this);
    // Whatever the wait it is taken out of had begun.
    GuestThread& t = *current_thread_;
    t.sleep_until = 0.0;
    t.wait_sem = 0;
    t.wait_deadline = 0.0;
    t.joining = 0;
    t.joining_run = 0;
    return exitGuestThread(interpreter, 1 /* PTHREAD_CANCELED */);
}

// IOS32_CALLWATCH=lo:hi says every call that returns into that range of the
// guest's code, before it is answered: the import, a send's receiver and
// selector, the first four registers. With the thread at the head of the line,
// it is what tells which of a class's methods ran on which thread, and which
// lock each had taken.
void ObjCBridge::sayCall(Interpreter& interpreter, uint32_t import_index) {
    static const std::pair<uint32_t, uint32_t> range = [] {
        const char* v = getenv("IOS32_CALLWATCH");
        char* end = nullptr;
        const unsigned long lo = v ? strtoul(v, &end, 0) : 0;
        const unsigned long hi = end && *end == ':' ? strtoul(end + 1, nullptr, 0) : 0;
        return std::make_pair(static_cast<uint32_t>(lo), static_cast<uint32_t>(hi));
    }();
    if (__builtin_expect(!range.second, 1)) return;
    CpuState& c = interpreter.cpu();
    const uint32_t back = c.lr() & ~1u;
    if (back < range.first || back >= range.second) return;
    const std::string& symbol = loader_.imports()[import_index].symbol;
    char sent[160] = "";
    if (symbol.rfind("_objc_msgSend", 0) == 0) {
        const bool stret = symbol == "_objc_msgSend_stret" || symbol == "_objc_msgSendSuper_stret" ||
                           symbol == "_objc_msgSendSuper2_stret";
        const uint32_t to = c.r[stret ? 1 : 0], name = c.r[stret ? 2 : 1];
        const void* object = symbol.find("Super") == symbol.npos ? containerObject(to) : nullptr;
        const char* sel = name && memory_.isMapped(name)
                              ? reinterpret_cast<const char*>(memory_.host(name)) : "?";
        snprintf(sent, sizeof sent, " [%s %.90s]",
                 object ? class_getName(object_getClass((id)object)) : "?", sel);
    }
    NSLog(@"ios32: callwatch %s%s r0=%#x r1=%#x r2=%#x r3=%#x from %#x", symbol.c_str(), sent,
          c.r[0], c.r[1], c.r[2], c.r[3], back);
}

BridgeResult ObjCBridge::dispatchCore(Interpreter& interpreter, uint32_t import_index) {
    uint8_t owns = import_index < import_ownership_.size()
                       ? __atomic_load_n(&import_ownership_[import_index], __ATOMIC_RELAXED)
                       : 0;
    if (__builtin_expect(owns == kOwnershipUnread, 0)) owns = lateImportOwnership(import_index);
    if (__builtin_expect(owns == 0, 1)) return dispatchBody(interpreter, import_index);
    CpuState& cpu = interpreter.cpu();
    const uint32_t arg = cpu.r[0];
    // CFAutorelease of an object Swift counts: see swift_counts.mm.
    if ((owns & kAutoreleasesArgument) && swiftCounting(arg).retain) {
        autoreleaseSwiftObject(arg);
        returnToGuest(interpreter, arg);
        BridgeResult left;
        left.handled = true;
        return left;
    }
    // The guest's own reference, if it had one, is taken off. A typed release
    // of one it had not is let through as CFRelease is, except of an object
    // the ledger is whole for: that one is answered here and never reaches the
    // object. See declinesUnownedRelease.
    if ((owns & (kAutoreleasesArgument | kReleasesArgument)) && ledgered(arg)) {
        if (void* obj = objectFor(arg)) {
            const bool owed = guestMayRelease(obj);
            if (owed && (owns & kReleasesArgument)) guestLetGoOfItsLast(obj);
            else if (owed) guestLeftItToAPool(obj);
            if (!owed && (owns & kReleasesArgument) &&
                declinesUnownedRelease(obj, loader_.imports()[import_index].symbol.c_str(),
                                       cpu.lr() & ~1u)) {
                returnToGuest(interpreter, 0);
                BridgeResult declined;
                declined.handled = true;
                return declined;
            }
        }
    }
    const uint32_t back = cpu.lr() & ~1u;
    BridgeResult r = dispatchBody(interpreter, import_index);
    if ((owns & kAnswersOwned) && r.handled && cpu.pc() == back) {
        guestOwnsCreated(cpu.r[0]);
    }
    // And a typed retain is written down only where it answered with what it
    // was given. A bridge that refuses a token of the wrong kind answers zero
    // and has retained nothing, and a reference written down that was never
    // taken is one the session's end would give back from someone else.
    if ((owns & kRetainsArgument) && r.handled && cpu.pc() == back && arg && cpu.r[0] == arg) {
        guestOwnsCreated(arg);
    }
    return r;
}
