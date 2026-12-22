// Part of core/src/bridge/libc_bridge.mm: the callbacks SQLite makes into guest code.
// A long statement's progress, every N virtual-machine steps. A guest handler
// that did not run lets the statement go on, which is what a connection with
// no handler does.
int LibcBridge::sqliteProgressCall(void* vfn) {
    SqliteGuestFn* f = static_cast<SqliteGuestFn*>(vfn);
    if (!f || !f->self || !f->objc) return 0;
    uint64_t out = 0;
    std::string why;
    if (!f->objc->callGuestPointer(f->fn, {f->arg}, {}, &out, &why)) {
        NSLog(@"ios32: sqlite: guest progress handler did not run: %s", why.c_str());
        return 0;
    }
    return static_cast<int>(static_cast<uint32_t>(out));
}

// The busy handler, which SQLite calls instead of returning SQLITE_BUSY.
//
// Its answer decides whether to keep waiting, so a guest handler that did not
// run has to read as "stop": returning what a stopped guest left in r0 would
// be asking a lock to be retried for ever on the strength of a register nobody
// wrote.
int LibcBridge::sqliteBusyCall(void* vfn, int tries) {
    SqliteGuestFn* f = static_cast<SqliteGuestFn*>(vfn);
    if (!f || !f->self || !f->objc) return 0;
    uint64_t out = 0;
    std::string why;
    if (!f->objc->callGuestPointer(f->fn, {f->arg, static_cast<uint32_t>(tries)},
                            {}, &out, &why)) {
        NSLog(@"ios32: sqlite: guest busy handler did not run: %s", why.c_str());
        return 0;
    }
    return static_cast<int>(static_cast<uint32_t>(out));
}

// A statement's text as it runs, for sqlite3_trace: (arg, sql), the SQL in a
// guest copy that lives for the call.
void LibcBridge::sqliteTraceCall(void* vfn, const char* sql) {
    SqliteGuestFn* f = static_cast<SqliteGuestFn*>(vfn);
    if (!f || !f->self || !f->objc || !sql) return;
    const size_t n = strlen(sql);
    const uint32_t at = f->self->heap_.alloc(static_cast<uint32_t>(n) + 1);
    if (!at) return;
    memcpy(f->self->heap_.memory()->host(at), sql, n + 1);
    std::string why;
    if (!f->objc->callGuestPointer(f->fn, {f->arg, at}, {}, nullptr, &why))
        NSLog(@"ios32: sqlite: guest trace callback did not run: %s", why.c_str());
    f->self->heap_.free(at);
}

// A transaction about to commit, for sqlite3_commit_hook: (arg), and a
// non-zero answer turns the commit into a rollback. A guest hook that did not
// run lets the commit through -- that is what a connection with no hook does,
// and refusing would roll back the guest's own data on the strength of a
// register nobody wrote.
int LibcBridge::sqliteCommitCall(void* vfn) {
    SqliteGuestFn* f = static_cast<SqliteGuestFn*>(vfn);
    if (!f || !f->self || !f->objc) return 0;
    uint64_t out = 0;
    std::string why;
    if (!f->objc->callGuestPointer(f->fn, {f->arg}, {}, &out, &why)) {
        NSLog(@"ios32: sqlite: guest commit hook did not run: %s", why.c_str());
        return 0;
    }
    return static_cast<int>(static_cast<uint32_t>(out));
}

// A transaction rolled back, for sqlite3_rollback_hook: (arg).
void LibcBridge::sqliteRollbackCall(void* vfn) {
    SqliteGuestFn* f = static_cast<SqliteGuestFn*>(vfn);
    if (!f || !f->self || !f->objc) return;
    std::string why;
    if (!f->objc->callGuestPointer(f->fn, {f->arg}, {}, nullptr, &why))
        NSLog(@"ios32: sqlite: guest rollback hook did not run: %s", why.c_str());
}

// A row inserted, updated or deleted, for sqlite3_update_hook: (arg, op,
// database, table, rowid). The two names go over as guest copies that live
// for the call, and the rowid as the 64-bit argument it is, which a 32-bit
// caller finds on the stack after the four registers.
void LibcBridge::sqliteUpdateCall(void* vfn, int op, const char* db, const char* table,
                                  long long rowid) {
    SqliteGuestFn* f = static_cast<SqliteGuestFn*>(vfn);
    if (!f || !f->self || !f->objc) return;
    auto copy = [&](const char* s) -> uint32_t {
        if (!s) return 0;
        const size_t n = strlen(s);
        const uint32_t at = f->self->heap_.alloc(static_cast<uint32_t>(n) + 1);
        if (at) memcpy(f->self->heap_.memory()->host(at), s, n + 1);
        return at;
    };
    const uint32_t g_db = copy(db), g_table = copy(table);
    const uint64_t r = static_cast<uint64_t>(rowid);
    std::string why;
    if (!f->objc->callGuestPointer(f->fn,
                            {f->arg, static_cast<uint32_t>(op), g_db, g_table},
                            {static_cast<uint32_t>(r), static_cast<uint32_t>(r >> 32)},
                            nullptr, &why)) {
        NSLog(@"ios32: sqlite: guest update hook did not run: %s", why.c_str());
    }
    if (g_db) f->self->heap_.free(g_db);
    if (g_table) f->self->heap_.free(g_table);
}

// One row of a sqlite3_exec, delivered to the guest.
//
// The two arrays are the reason this is more than a call: the guest is owed a
// `char**` it can walk and strings it can read, and what SQLite offers is host
// pointers to memory that is gone as soon as this returns. Both arrays and
// every string in them are copied into one guest block, which is freed when
// the row has been delivered -- the same life the real ones have, so a guest
// that holds a column pointer past its row is wrong in the same way on either
// side.
int LibcBridge::sqliteExecRow(void* vfn, int argc, char** argv, char** names) {
    SqliteGuestFn* f = static_cast<SqliteGuestFn*>(vfn);
    if (!f || !f->self || !f->objc) return 1;
    LibcBridge& self = *f->self;
    GuestMemory& memory = *self.heap_.memory();

    const uint32_t n = argc > 0 ? static_cast<uint32_t>(argc) : 0;
    size_t bytes = static_cast<size_t>(n) * 8;
    for (uint32_t i = 0; i < n; ++i) {
        if (argv && argv[i]) bytes += strlen(argv[i]) + 1;
        if (names && names[i]) bytes += strlen(names[i]) + 1;
    }
    const uint32_t block = self.heap_.alloc(static_cast<uint32_t>(bytes ? bytes : 4));
    // Nowhere to put the row. Stopping the exec says so; carrying on would
    // hand the callback a null argv and let the guest read through it.
    if (!block) return 1;
    uint32_t at = block + n * 8;
    auto put = [&](const char* s) -> uint32_t {
        if (!s) return 0;
        const size_t len = strlen(s) + 1;
        memory.writeBytes(at, s, len);
        const uint32_t was = at;
        at += static_cast<uint32_t>(len);
        return was;
    };
    for (uint32_t i = 0; i < n; ++i) {
        memory.write<uint32_t>(block + i * 4, put(argv ? argv[i] : nullptr));
        memory.write<uint32_t>(block + (n + i) * 4, put(names ? names[i] : nullptr));
    }
    uint64_t out = 0;
    std::string why;
    const bool ran = f->objc->callGuestPointer(
        f->fn, {f->arg, n, n ? block : 0, n ? block + n * 4 : 0}, {}, &out,
        &why);
    self.heap_.free(block);
    if (!ran) {
        NSLog(@"ios32: sqlite: guest exec callback did not run: %s", why.c_str());
        return 1;  // which sqlite3_exec turns into SQLITE_ABORT
    }
    return static_cast<int>(static_cast<uint32_t>(out));
}
