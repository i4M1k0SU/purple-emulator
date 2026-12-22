// Part of core/src/bridge/libc_bridge.mm: LibcBridge::call: SQLite.
    if (sym == "_utf8_nextCharSafeBody") {
        static auto next_char =
            reinterpret_cast<int32_t (*)(const uint8_t*, int32_t*, int32_t, int32_t, int8_t)>(
                dlsym(RTLD_DEFAULT, "utf8_nextCharSafeBody"));
        uint32_t s = a.next(), ip = a.next();
        int32_t length = static_cast<int32_t>(a.next());
        int32_t c = static_cast<int32_t>(a.next());
        int8_t strict = static_cast<int8_t>(a.next());
        if (!next_char || length < 0 || !ip || !range(ip, 4) ||
            !range(s, static_cast<uint32_t>(length))) {
            // U+FFFD, which is what a malformed sequence decodes to and the
            // one answer every caller of this already handles.
            ret32(cpu, 0xFFFD);
            return true;
        }
        int32_t i = static_cast<int32_t>(memory.read<uint32_t>(ip));
        const int32_t got = next_char(memory.host(s), &i, length, c, strict);
        memory.write<uint32_t>(ip, static_cast<uint32_t>(i));
        ret32(cpu, static_cast<uint32_t>(got));
        return true;
    }
    }  // and on into case 307

    // ---- SQLite
    //
    // Not libSystem, but the guest imports it the same way and the host has the
    // real library, so nothing here implements a database. What it does is move
    // things across the boundary: a connection or a statement becomes a handle
    // narrow enough for the guest to hold, a string the guest hands in is
    // copied out of its memory before SQLite is shown it, and a value SQLite
    // answers with by pointer is written back into guest memory, because a
    // host address is the one kind of answer the guest cannot use.
    case 307: {
    if (sym.compare(0, 8, "_sqlite3") == 0) {
        if (sqlite_used_.insert(sym).second) {
            NSLog(@"ios32: sqlite: %s", sym.c_str() + 1);
        }
        auto dbFor = [&](uint32_t h) -> sqlite3* {
            uint32_t i = h - kSqliteDbBase;
            return i < sqlite_dbs_.size() ? (sqlite3*)sqlite_dbs_[i] : nullptr;
        };
        auto stmtFor = [&](uint32_t h) -> sqlite3_stmt* {
            uint32_t i = h - kSqliteStmtBase;
            return i < sqlite_stmts_.size() ? (sqlite3_stmt*)sqlite_stmts_[i] : nullptr;
        };
        // The two a callback is handed. Both tables are empty except while
        // SQLite is inside a user-defined function, so a handle out of one of
        // them that the guest kept from a previous call resolves to nothing.
        auto ctxFor = [&](uint32_t h) -> sqlite3_context* {
            uint32_t i = h - kSqliteCtxBase;
            return i < sqlite_ctxs_.size() ? (sqlite3_context*)sqlite_ctxs_[i]
                                           : nullptr;
        };
        auto valueFor = [&](uint32_t h) -> sqlite3_value* {
            uint32_t i = h - kSqliteValueBase;
            return i < sqlite_values_.size() ? (sqlite3_value*)sqlite_values_[i]
                                             : nullptr;
        };
        // A closed slot is filled again rather than dropped, so that a handle
        // the guest is still holding can never come to mean something else.
        auto keep = [&](std::vector<void*>& table, uint32_t base, void* p) -> uint32_t {
            return sqliteKeep(table, base, p);
        };
        // Cells are keyed by handle and then by what they hold, and the two
        // handle ranges are disjoint, so a database's error message and a
        // statement's third column can share one map without either having to
        // know the other exists.
        auto cellKey = [](uint32_t handle, uint32_t what) -> uint64_t {
            return (static_cast<uint64_t>(handle) << 32) | what;
        };
        auto cell = [&](uint64_t key, const void* data, size_t n) -> uint32_t {
            return sqliteCell(key, data, n);
        };
        auto dropCells = [&](uint32_t handle) { sqliteDropCells(handle); };
        // A statement can be any length the guest's own buffer allows, so the
        // 4 KB the other readers here settle for would cut a long insert in
        // half and hand SQLite something that parses.
        constexpr size_t kSqlMax = 1u << 20;

        if (sym == "_sqlite3_open" || sym == "_sqlite3_open_v2") {
            static auto open_v2 = (int (*)(const char*, sqlite3**, int, const char*))
                sqliteEntry("sqlite3_open_v2");
            std::string path = guestText(memory, a.next(), 1024);
            // As every other open the guest makes: see guestSystemPath.
            if (std::string sys; guestSystemPath(path, &sys)) path = sys;
            uint32_t out = a.next();
            // The v2 spelling names its own flags; the plain one is defined as
            // read/write with creation, which is what a database the app has
            // not shipped yet depends on.
            int flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE;
            if (sym == "_sqlite3_open_v2") {
                flags = static_cast<int>(a.next());
                a.next();  // the VFS name, which nothing on this side can register
            }
            sqlite3* db = nullptr;
            int rc = open_v2 ? open_v2(path.c_str(), &db, flags, nullptr) : SQLITE_CANTOPEN;
            // SQLite hands back a connection even when the open failed, so that
            // the caller can ask it what went wrong. The guest is owed the same.
            uint32_t h = db ? keep(sqlite_dbs_, kSqliteDbBase, db) : 0;
            if (out) {
                if (!range(out, 4)) return bail(sym.c_str());
                memory.write<uint32_t>(out, h);
            }
            NSLog(@"ios32: sqlite: open(\"%s\") -> %s", path.c_str(),
                  rc == SQLITE_OK ? "ok" : "FAILED");
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_close") {
            static auto close_fn = (int (*)(sqlite3*))sqliteEntry("sqlite3_close");
            uint32_t h = a.next();
            sqlite3* db = dbFor(h);
            int rc = db && close_fn ? close_fn(db) : SQLITE_OK;
            if (db && rc == SQLITE_OK) {
                sqlite_dbs_[h - kSqliteDbBase] = nullptr;
                dropCells(h);
            }
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // The v2 spelling and the one it replaced, which are the same call
        // with the same five arguments. What differs is the statement it
        // leaves behind: a legacy one hands SQLITE_SCHEMA back out of
        // sqlite3_step and expects the caller to prepare it again, and a v2 one
        // re-prepares itself. Each is given the entry point it asked for rather
        // than the better-behaved one, because a caller written against the
        // legacy contract has the retry loop and a caller written against v2
        // does not -- and answering `prepare` with `prepare_v2` would leave the
        // first kind's loop unreachable, which is a difference nothing here
        // could see. A guest that imports the legacy spelling stopped its
        // launch on it.
        // prepare_v3 is v2 with a word of flags in front of the out
        // pointers; the persistent-statement hint it carries changes how
        // SQLite allocates and nothing a caller can see.
        if (sym == "_sqlite3_prepare" || sym == "_sqlite3_prepare_v2" ||
            sym == "_sqlite3_prepare_v3") {
            using PrepareFn = int (*)(sqlite3*, const char*, int, sqlite3_stmt**,
                                      const char**);
            static auto prepare_v2 = (PrepareFn)sqliteEntry("sqlite3_prepare_v2");
            static auto prepare_legacy = (PrepareFn)sqliteEntry("sqlite3_prepare");
            PrepareFn prepare =
                sym == "_sqlite3_prepare" ? prepare_legacy : prepare_v2;
            sqlite3* db = dbFor(a.next());
            uint32_t sql_g = a.next();
            int32_t nbyte = static_cast<int32_t>(a.next());
            if (sym == "_sqlite3_prepare_v3") a.next();
            uint32_t out = a.next(), tail_out = a.next();
            std::string sql;
            if (nbyte < 0) {
                sql = guestText(memory, sql_g, kSqlMax);
            } else {
                if (!range(sql_g, static_cast<uint32_t>(nbyte))) return bail(sym.c_str());
                sql.assign(reinterpret_cast<const char*>(memory.host(sql_g)),
                           static_cast<size_t>(nbyte));
            }
            sqlite3_stmt* st = nullptr;
            const char* tail = nullptr;
            int rc = db && prepare
                         ? prepare(db, sql.c_str(), static_cast<int>(sql.size()), &st, &tail)
                         : SQLITE_MISUSE;
            uint32_t h = st ? keep(sqlite_stmts_, kSqliteStmtBase, st) : 0;
            if (out) {
                if (!range(out, 4)) return bail(sym.c_str());
                memory.write<uint32_t>(out, h);
            }
            if (tail_out) {
                if (!range(tail_out, 4)) return bail(sym.c_str());
                // The tail points into the copy this made, so what the guest is
                // owed is the same distance into the string it handed over.
                size_t off = tail ? static_cast<size_t>(tail - sql.c_str()) : sql.size();
                memory.write<uint32_t>(tail_out, sql_g + static_cast<uint32_t>(off));
            }
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_step" || sym == "_sqlite3_reset" ||
            sym == "_sqlite3_finalize") {
            static auto step = (int (*)(sqlite3_stmt*))sqliteEntry("sqlite3_step");
            static auto reset = (int (*)(sqlite3_stmt*))sqliteEntry("sqlite3_reset");
            static auto finalize = (int (*)(sqlite3_stmt*))sqliteEntry("sqlite3_finalize");
            uint32_t h = a.next();
            sqlite3_stmt* st = stmtFor(h);
            int rc = SQLITE_MISUSE;
            if (st && sym == "_sqlite3_step") {
                rc = step ? step(st) : SQLITE_MISUSE;
            } else if (st && sym == "_sqlite3_reset") {
                rc = reset ? reset(st) : SQLITE_MISUSE;
            } else if (st) {
                rc = finalize ? finalize(st) : SQLITE_MISUSE;
                sqlite_stmts_[h - kSqliteStmtBase] = nullptr;
                dropCells(h);
            }
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // The UTF-16 spellings, through their UTF-8 twins. A statement's SQL
        // is converted whole and its tail mapped back to the same distance into
        // the guest's own UTF-16; a bound value is converted and copied, as
        // bind_text's is.
        if (sym == "_sqlite3_prepare16_v2") {
            static auto prepare_v2 = (int (*)(sqlite3*, const char*, int, sqlite3_stmt**,
                                              const char**))sqliteEntry("sqlite3_prepare_v2");
            sqlite3* db = dbFor(a.next());
            const uint32_t sql_g = a.next();
            const int32_t nbyte = static_cast<int32_t>(a.next());
            const uint32_t out = a.next(), tail_out = a.next();
            // UTF-16 units, up to nbyte bytes or the first zero unit.
            std::vector<uint16_t> units;
            for (uint32_t i = 0; nbyte < 0 || 2 * i + 1 < static_cast<uint32_t>(nbyte); ++i) {
                if (!range(sql_g + 2 * i, 2) || units.size() >= kSqlMax) break;
                const uint16_t u = memory.read<uint16_t>(sql_g + 2 * i);
                if (!u) break;
                units.push_back(u);
            }
            // The UTF-8 text, and for each of its bytes the unit it came from.
            std::string sql;
            std::vector<uint32_t> unit_of;
            for (size_t i = 0; i < units.size(); ++i) {
                uint32_t c = units[i];
                const size_t first = i;
                if (c >= 0xD800 && c < 0xDC00 && i + 1 < units.size() &&
                    units[i + 1] >= 0xDC00 && units[i + 1] < 0xE000) {
                    c = 0x10000 + ((c - 0xD800) << 10) + (units[i + 1] - 0xDC00);
                    ++i;
                }
                char buf[4];
                const size_t n = c < 0x80 ? (buf[0] = static_cast<char>(c), 1)
                               : c < 0x800 ? (buf[0] = static_cast<char>(0xC0 | (c >> 6)),
                                              buf[1] = static_cast<char>(0x80 | (c & 0x3F)), 2)
                               : c < 0x10000 ? (buf[0] = static_cast<char>(0xE0 | (c >> 12)),
                                                buf[1] = static_cast<char>(0x80 | ((c >> 6) & 0x3F)),
                                                buf[2] = static_cast<char>(0x80 | (c & 0x3F)), 3)
                                             : (buf[0] = static_cast<char>(0xF0 | (c >> 18)),
                                                buf[1] = static_cast<char>(0x80 | ((c >> 12) & 0x3F)),
                                                buf[2] = static_cast<char>(0x80 | ((c >> 6) & 0x3F)),
                                                buf[3] = static_cast<char>(0x80 | (c & 0x3F)), 4);
                sql.append(buf, n);
                unit_of.insert(unit_of.end(), n, static_cast<uint32_t>(first));
            }
            sqlite3_stmt* st = nullptr;
            const char* tail = nullptr;
            const int rc = db && prepare_v2
                               ? prepare_v2(db, sql.c_str(), static_cast<int>(sql.size()), &st, &tail)
                               : SQLITE_MISUSE;
            const uint32_t h = st ? keep(sqlite_stmts_, kSqliteStmtBase, st) : 0;
            if (out) {
                if (!range(out, 4)) return bail(sym.c_str());
                memory.write<uint32_t>(out, h);
            }
            if (tail_out) {
                if (!range(tail_out, 4)) return bail(sym.c_str());
                const size_t off = tail ? static_cast<size_t>(tail - sql.c_str()) : sql.size();
                const uint32_t unit = off < unit_of.size() ? unit_of[off]
                                                           : static_cast<uint32_t>(units.size());
                memory.write<uint32_t>(tail_out, sql_g + 2 * unit);
            }
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_bind_text16") {
            static auto bind_text16 =
                (int (*)(sqlite3_stmt*, int, const void*, int, void (*)(void*)))
                    sqliteEntry("sqlite3_bind_text16");
            static auto bind_null = (int (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_bind_null");
            sqlite3_stmt* st = stmtFor(a.next());
            const int idx = static_cast<int>(a.next());
            const uint32_t data_g = a.next();
            const int32_t n = static_cast<int32_t>(a.next());
            a.next();  // the destructor: SQLite is shown a copy, as bind_text is
            std::vector<uint16_t> units;
            if (data_g) {
                for (uint32_t i = 0; n < 0 || 2 * i + 1 < static_cast<uint32_t>(n); ++i) {
                    if (!range(data_g + 2 * i, 2) || units.size() >= kSqlMax) break;
                    const uint16_t u = memory.read<uint16_t>(data_g + 2 * i);
                    if (n < 0 && !u) break;
                    units.push_back(u);
                }
            }
            int rc = SQLITE_MISUSE;
            if (st && !data_g) rc = bind_null ? bind_null(st, idx) : SQLITE_MISUSE;
            else if (st && bind_text16)
                rc = bind_text16(st, idx, units.data(), static_cast<int>(units.size() * 2),
                                 SQLITE_TRANSIENT);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_bind_text" || sym == "_sqlite3_bind_blob") {
            static auto bind_text =
                (int (*)(sqlite3_stmt*, int, const char*, int, void (*)(void*)))
                    sqliteEntry("sqlite3_bind_text");
            static auto bind_blob =
                (int (*)(sqlite3_stmt*, int, const void*, int, void (*)(void*)))
                    sqliteEntry("sqlite3_bind_blob");
            static auto bind_null = (int (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_bind_null");
            sqlite3_stmt* st = stmtFor(a.next());
            int idx = static_cast<int>(a.next());
            uint32_t data_g = a.next();
            int32_t n = static_cast<int32_t>(a.next());
            // Whatever the guest asked to have done with its buffer afterwards
            // is beside the point here: the bytes SQLite is shown are this
            // side's copy, so it is told to take its own, and the guest's
            // buffer is never touched again. A guest that passed a real
            // destructor would not see it called, which is a leak of its own
            // making rather than a wrong answer -- and both spellings this app
            // uses are the two that mean "there is nothing to call".
            a.next();
            std::string bytes;
            bool null_value = data_g == 0;
            if (!null_value) {
                if (n < 0 && sym == "_sqlite3_bind_text") {
                    bytes = guestText(memory, data_g, kSqlMax);
                } else {
                    uint32_t len = n > 0 ? static_cast<uint32_t>(n) : 0;
                    if (!range(data_g, len)) return bail(sym.c_str());
                    bytes.assign(reinterpret_cast<const char*>(memory.host(data_g)), len);
                }
            }
            int rc = SQLITE_MISUSE;
            if (st && null_value) {
                rc = bind_null ? bind_null(st, idx) : SQLITE_MISUSE;
            } else if (st && sym == "_sqlite3_bind_text") {
                rc = bind_text ? bind_text(st, idx, bytes.data(), (int)bytes.size(),
                                           SQLITE_TRANSIENT)
                               : SQLITE_MISUSE;
            } else if (st) {
                rc = bind_blob ? bind_blob(st, idx, bytes.data(), (int)bytes.size(),
                                           SQLITE_TRANSIENT)
                               : SQLITE_MISUSE;
            }
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_bind_int" || sym == "_sqlite3_bind_int64" ||
            sym == "_sqlite3_bind_double" || sym == "_sqlite3_bind_null") {
            static auto bind_int = (int (*)(sqlite3_stmt*, int, int))
                sqliteEntry("sqlite3_bind_int");
            static auto bind_int64 = (int (*)(sqlite3_stmt*, int, sqlite3_int64))
                sqliteEntry("sqlite3_bind_int64");
            static auto bind_double = (int (*)(sqlite3_stmt*, int, double))
                sqliteEntry("sqlite3_bind_double");
            static auto bind_null = (int (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_bind_null");
            sqlite3_stmt* st = stmtFor(a.next());
            int idx = static_cast<int>(a.next());
            int rc = SQLITE_MISUSE;
            if (sym == "_sqlite3_bind_int") {
                int v = static_cast<int32_t>(a.next());
                if (st && bind_int) rc = bind_int(st, idx, v);
            } else if (sym == "_sqlite3_bind_int64") {
                sqlite3_int64 v = static_cast<sqlite3_int64>(a.next64());
                if (st && bind_int64) rc = bind_int64(st, idx, v);
            } else if (sym == "_sqlite3_bind_double") {
                double v = a.nextd();
                if (st && bind_double) rc = bind_double(st, idx, v);
            } else if (st && bind_null) {
                rc = bind_null(st, idx);
            }
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_bind_parameter_count") {
            static auto count = (int (*)(sqlite3_stmt*))
                sqliteEntry("sqlite3_bind_parameter_count");
            sqlite3_stmt* st = stmtFor(a.next());
            ret32(cpu, st && count ? static_cast<uint32_t>(count(st)) : 0);
            return true;
        }
        // Not decltype, which the column family's prefix also covers: it is
        // answered further down with bind_parameter_name, and this block
        // answers "no bridge" for any column call it does not know, and a
        // statement that stops there sends its transaction down a failure path.
        if (sym.compare(0, 16, "_sqlite3_column_") == 0 &&
            sym != "_sqlite3_column_decltype" && sym != "_sqlite3_column_database_name" &&
            sym != "_sqlite3_column_table_name" && sym != "_sqlite3_column_origin_name") {
            static auto col_count = (int (*)(sqlite3_stmt*))
                sqliteEntry("sqlite3_column_count");
            static auto col_type = (int (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_type");
            static auto col_int = (int (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_int");
            static auto col_int64 = (sqlite3_int64 (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_int64");
            static auto col_double = (double (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_double");
            static auto col_bytes = (int (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_bytes");
            static auto col_text = (const unsigned char* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_text");
            static auto col_blob = (const void* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_blob");
            static auto col_name = (const char* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_name");
            // The UTF-16 readers, the same values in the other encoding.
            static auto col_text16 = (const void* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_text16");
            static auto col_bytes16 = (int (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_bytes16");
            static auto col_name16 = (const void* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_name16");
            uint32_t h = a.next();
            sqlite3_stmt* st = stmtFor(h);
            if (sym == "_sqlite3_column_count") {
                ret32(cpu, st && col_count ? static_cast<uint32_t>(col_count(st)) : 0);
                return true;
            }
            int idx = static_cast<int>(a.next());
            if (!st) {
                // Nothing to read from, answered the way SQLite answers a
                // column that holds nothing: zero, and a null pointer.
                if (sym == "_sqlite3_column_double") retd(cpu, 0.0);
                else if (sym == "_sqlite3_column_int64") ret64(cpu, 0);
                else if (sym == "_sqlite3_column_type") ret32(cpu, SQLITE_NULL);
                else ret32(cpu, 0);
                return true;
            }
            if (sym == "_sqlite3_column_type") {
                ret32(cpu, col_type ? static_cast<uint32_t>(col_type(st, idx)) : SQLITE_NULL);
            } else if (sym == "_sqlite3_column_int") {
                ret32(cpu, col_int ? static_cast<uint32_t>(col_int(st, idx)) : 0);
            } else if (sym == "_sqlite3_column_int64") {
                ret64(cpu, col_int64 ? static_cast<uint64_t>(col_int64(st, idx)) : 0);
            } else if (sym == "_sqlite3_column_double") {
                retd(cpu, col_double ? col_double(st, idx) : 0.0);
            } else if (sym == "_sqlite3_column_bytes") {
                ret32(cpu, col_bytes ? static_cast<uint32_t>(col_bytes(st, idx)) : 0);
            } else if (sym == "_sqlite3_column_text") {
                const unsigned char* p = col_text ? col_text(st, idx) : nullptr;
                int n = p && col_bytes ? col_bytes(st, idx) : 0;
                ret32(cpu, p ? cell(cellKey(h, static_cast<uint32_t>(idx) * 4 + 0), p,
                                    n < 0 ? 0 : static_cast<size_t>(n))
                             : 0);
            } else if (sym == "_sqlite3_column_blob") {
                const void* p = col_blob ? col_blob(st, idx) : nullptr;
                int n = p && col_bytes ? col_bytes(st, idx) : 0;
                ret32(cpu, p ? cell(cellKey(h, static_cast<uint32_t>(idx) * 4 + 1), p,
                                    n < 0 ? 0 : static_cast<size_t>(n))
                             : 0);
            } else if (sym == "_sqlite3_column_name") {
                const char* p = col_name ? col_name(st, idx) : nullptr;
                ret32(cpu, p ? cell(cellKey(h, static_cast<uint32_t>(idx) * 4 + 2), p,
                                    strlen(p))
                             : 0);
            } else if (sym == "_sqlite3_column_bytes16") {
                ret32(cpu, col_bytes16 ? static_cast<uint32_t>(col_bytes16(st, idx)) : 0);
            } else if (sym == "_sqlite3_column_text16" || sym == "_sqlite3_column_name16") {
                // Handed over as the UTF-8 ones are, in a cell per statement
                // and slot -- in a range of slots of their own, so that a
                // column's two encodings are two cells. SQLite ends a UTF-16
                // string with two zero bytes, and the cell adds one to however
                // many it is given, so it is given the first of SQLite's.
                // Unbridged, the read stops the thread at the first row.
                const bool text = sym == "_sqlite3_column_text16";
                const void* p = text ? (col_text16 ? col_text16(st, idx) : nullptr)
                                     : (col_name16 ? col_name16(st, idx) : nullptr);
                size_t n = 0;
                if (p && text) {
                    const int b = col_bytes16 ? col_bytes16(st, idx) : 0;
                    n = b < 0 ? 0 : static_cast<size_t>(b);
                } else if (p) {
                    const uint16_t* u = static_cast<const uint16_t*>(p);
                    while (u[n / 2]) n += 2;
                }
                ret32(cpu, p ? cell(cellKey(h, 0x80000000u |
                                                   (static_cast<uint32_t>(idx) * 2 + (text ? 0u : 1u))),
                                    p, n + 1)
                             : 0);
            } else {
                return false;
            }
            return true;
        }
        // Four more the same family already had the machinery for, added
        // together because a guest can import all of them and stop at whichever
        // it reaches first.
        if (sym == "_sqlite3_busy_timeout") {
            static auto busy = (int (*)(sqlite3*, int))sqliteEntry("sqlite3_busy_timeout");
            sqlite3* db = dbFor(a.next());
            int ms = static_cast<int32_t>(a.next());
            ret32(cpu, static_cast<uint32_t>(db && busy ? busy(db, ms) : SQLITE_MISUSE));
            return true;
        }
        if (sym == "_sqlite3_total_changes") {
            static auto total = (int (*)(sqlite3*))sqliteEntry("sqlite3_total_changes");
            sqlite3* db = dbFor(a.next());
            ret32(cpu, static_cast<uint32_t>(db && total ? total(db) : 0));
            return true;
        }
        // Two strings SQLite owns and keeps for as long as the statement does,
        // handed over the way column_name's are: a cell per statement and slot,
        // so the address the guest is given stays the same one across calls and
        // dies with the statement. The keys are past the three the column
        // readers use, which is what keeps them from writing over each other.
        if (sym == "_sqlite3_column_decltype" ||
            sym == "_sqlite3_bind_parameter_name") {
            static auto decltype_fn = (const char* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_decltype");
            static auto param_name = (const char* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_bind_parameter_name");
            uint32_t h = a.next();
            sqlite3_stmt* st = stmtFor(h);
            int idx = static_cast<int32_t>(a.next());
            const bool decl = sym == "_sqlite3_column_decltype";
            const char* p = nullptr;
            if (st) p = decl ? (decltype_fn ? decltype_fn(st, idx) : nullptr)
                             : (param_name ? param_name(st, idx) : nullptr);
            ret32(cpu, p ? cell(cellKey(h, static_cast<uint32_t>(idx) * 4 +
                                               (decl ? 3u : 4u)),
                                p, strlen(p))
                         : 0);
            return true;
        }
        // Whether what the guest has is a whole statement, which is what a
        // console or an importer asks before it hands a buffer over.
        if (sym == "_sqlite3_complete") {
            static auto complete = (int (*)(const char*))sqliteEntry("sqlite3_complete");
            std::string sql = guestText(memory, a.next(), kSqlMax);
            ret32(cpu, static_cast<uint32_t>(complete ? complete(sql.c_str()) : 0));
            return true;
        }
        if (sym == "_sqlite3_errmsg") {
            static auto errmsg = (const char* (*)(sqlite3*))sqliteEntry("sqlite3_errmsg");
            uint32_t h = a.next();
            sqlite3* db = dbFor(h);
            const char* m = db && errmsg ? errmsg(db) : "out of memory";
            ret32(cpu, cell(cellKey(h, 0), m, strlen(m)));
            return true;
        }
        if (sym == "_sqlite3_errcode") {
            static auto errcode = (int (*)(sqlite3*))sqliteEntry("sqlite3_errcode");
            sqlite3* db = dbFor(a.next());
            ret32(cpu, db && errcode ? static_cast<uint32_t>(errcode(db)) : SQLITE_MISUSE);
            return true;
        }
        if (sym == "_sqlite3_changes") {
            static auto changes = (int (*)(sqlite3*))sqliteEntry("sqlite3_changes");
            sqlite3* db = dbFor(a.next());
            ret32(cpu, db && changes ? static_cast<uint32_t>(changes(db)) : 0);
            return true;
        }
        // The rest of a connection's and a statement's plain questions, each
        // answered by the host library's own entry point. A guest asks
        // sqlite3_get_autocommit at launch and stops on its absence; these are
        // its neighbours in sqlite3.h, answered whole.
        if (sym == "_sqlite3_get_autocommit" || sym == "_sqlite3_db_release_memory") {
            static auto autocommit = (int (*)(sqlite3*))sqliteEntry("sqlite3_get_autocommit");
            static auto release = (int (*)(sqlite3*))sqliteEntry("sqlite3_db_release_memory");
            sqlite3* db = dbFor(a.next());
            auto fn = sym == "_sqlite3_get_autocommit" ? autocommit : release;
            ret32(cpu, db && fn ? static_cast<uint32_t>(fn(db)) : 0);
            return true;
        }
        if (sym == "_sqlite3_stmt_readonly" || sym == "_sqlite3_stmt_busy") {
            static auto readonly = (int (*)(sqlite3_stmt*))sqliteEntry("sqlite3_stmt_readonly");
            static auto busy = (int (*)(sqlite3_stmt*))sqliteEntry("sqlite3_stmt_busy");
            sqlite3_stmt* st = stmtFor(a.next());
            auto fn = sym == "_sqlite3_stmt_readonly" ? readonly : busy;
            ret32(cpu, st && fn ? static_cast<uint32_t>(fn(st)) : 0);
            return true;
        }
        // A database name the guest may leave null, which SQLite reads as
        // "main" for these two.
        if (sym == "_sqlite3_db_readonly" || sym == "_sqlite3_db_filename") {
            static auto readonly = (int (*)(sqlite3*, const char*))sqliteEntry("sqlite3_db_readonly");
            static auto filename =
                (const char* (*)(sqlite3*, const char*))sqliteEntry("sqlite3_db_filename");
            const uint32_t h = a.next(), name_at = a.next();
            sqlite3* db = dbFor(h);
            const std::string name = name_at ? guestText(memory, name_at, 256) : std::string("main");
            if (sym == "_sqlite3_db_readonly") {
                ret32(cpu, db && readonly ? static_cast<uint32_t>(readonly(db, name.c_str()))
                                          : UINT32_MAX);
                return true;
            }
            const char* f = db && filename ? filename(db, name.c_str()) : nullptr;
            ret32(cpu, f ? cell(cellKey(h, 0x464E0000u), f, strlen(f)) : 0);
            return true;
        }
        // Closes now if it can and otherwise once the last statement is
        // finalized; either way the guest's handle is finished with.
        if (sym == "_sqlite3_close_v2") {
            static auto close_v2 = (int (*)(sqlite3*))sqliteEntry("sqlite3_close_v2");
            const uint32_t h = a.next();
            sqlite3* db = dbFor(h);
            const int rc = db && close_v2 ? close_v2(db) : SQLITE_OK;
            if (db && rc == SQLITE_OK) {
                sqlite_dbs_[h - kSqliteDbBase] = nullptr;
                dropCells(h);
            }
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_limit") {
            static auto limit = (int (*)(sqlite3*, int, int))sqliteEntry("sqlite3_limit");
            sqlite3* db = dbFor(a.next());
            const int id = static_cast<int32_t>(a.next()), value = static_cast<int32_t>(a.next());
            ret32(cpu, db && limit ? static_cast<uint32_t>(limit(db, id, value)) : UINT32_MAX);
            return true;
        }
        // Process-wide strings, kept in cells of no connection's.
        if (sym == "_sqlite3_errstr") {
            static auto errstr = (const char* (*)(int))sqliteEntry("sqlite3_errstr");
            const int rc = static_cast<int32_t>(a.next());
            const char* m = errstr ? errstr(rc) : "unknown error";
            ret32(cpu, cell(cellKey(0, 0x45520000u | (static_cast<uint32_t>(rc) & 0xFFFFu)), m,
                            strlen(m)));
            return true;
        }
        if (sym == "_sqlite3_compileoption_used" || sym == "_sqlite3_compileoption_get") {
            static auto used = (int (*)(const char*))sqliteEntry("sqlite3_compileoption_used");
            static auto get = (const char* (*)(int))sqliteEntry("sqlite3_compileoption_get");
            if (sym == "_sqlite3_compileoption_used") {
                const std::string name = guestText(memory, a.next(), 256);
                ret32(cpu, used ? static_cast<uint32_t>(used(name.c_str())) : 0);
                return true;
            }
            const int n = static_cast<int32_t>(a.next());
            const char* o = get ? get(n) : nullptr;
            ret32(cpu, o ? cell(cellKey(0, 0x434F0000u | (static_cast<uint32_t>(n) & 0xFFFFu)), o,
                                strlen(o))
                         : 0);
            return true;
        }
        // The library's own memory, which the guest's queries are only part of.
        if (sym == "_sqlite3_memory_used" || sym == "_sqlite3_memory_highwater") {
            static auto used = (sqlite3_int64 (*)())sqliteEntry("sqlite3_memory_used");
            static auto high = (sqlite3_int64 (*)(int))sqliteEntry("sqlite3_memory_highwater");
            const sqlite3_int64 v = sym == "_sqlite3_memory_used"
                                        ? (used ? used() : 0)
                                        : (high ? high(static_cast<int32_t>(a.next())) : 0);
            ret64(cpu, static_cast<uint64_t>(v));
            return true;
        }
        if (sym == "_sqlite3_release_memory") {
            static auto release = (int (*)(int))sqliteEntry("sqlite3_release_memory");
            ret32(cpu, release ? static_cast<uint32_t>(release(static_cast<int32_t>(a.next()))) : 0);
            return true;
        }
        if (sym == "_sqlite3_strnicmp") {
            const std::string x = guestText(memory, a.next(), kSqlMax), y = guestText(memory, a.next(), kSqlMax);
            const int n = static_cast<int32_t>(a.next());
            ret32(cpu, static_cast<uint32_t>(n > 0 ? strncasecmp(x.c_str(), y.c_str(),
                                                                 static_cast<size_t>(n))
                                                   : 0));
            return true;
        }
        if (sym == "_sqlite3_randomness") {
            const int n = static_cast<int32_t>(a.next());
            const uint32_t into = a.next();
            if (n > 0 && into && range(into, static_cast<uint32_t>(n)))
                arc4random_buf(memory.host(into), static_cast<size_t>(n));
            return true;
        }
        if (sym == "_sqlite3_wal_checkpoint" || sym == "_sqlite3_wal_checkpoint_v2" ||
            sym == "_sqlite3_wal_autocheckpoint") {
            static auto checkpoint_v2 = (int (*)(sqlite3*, const char*, int, int*, int*))
                sqliteEntry("sqlite3_wal_checkpoint_v2");
            static auto autocheckpoint = (int (*)(sqlite3*, int))
                sqliteEntry("sqlite3_wal_autocheckpoint");
            sqlite3* db = dbFor(a.next());
            if (sym == "_sqlite3_wal_autocheckpoint") {
                const int n = static_cast<int32_t>(a.next());
                ret32(cpu, db && autocheckpoint ? static_cast<uint32_t>(autocheckpoint(db, n))
                                                : SQLITE_MISUSE);
                return true;
            }
            const uint32_t name_at = a.next();
            const std::string name = name_at ? guestText(memory, name_at, 256) : std::string();
            int mode = 0, log = -1, done = -1;  // SQLITE_CHECKPOINT_PASSIVE
            uint32_t log_at = 0, done_at = 0;
            if (sym == "_sqlite3_wal_checkpoint_v2") {
                mode = static_cast<int32_t>(a.next());
                log_at = a.next();
                done_at = a.next();
            }
            const int rc = db && checkpoint_v2
                               ? checkpoint_v2(db, name_at ? name.c_str() : nullptr, mode, &log,
                                               &done)
                               : SQLITE_MISUSE;
            if (log_at && range(log_at, 4)) memory.write<int32_t>(log_at, log);
            if (done_at && range(done_at, 4)) memory.write<int32_t>(done_at, done);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // Where a result column came from, which SQLite keeps for as long as
        // the statement: cells per statement and column, in a range of keys
        // the column readers do not use.
        if (sym == "_sqlite3_column_database_name" || sym == "_sqlite3_column_table_name" ||
            sym == "_sqlite3_column_origin_name") {
            static auto database = (const char* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_database_name");
            static auto table = (const char* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_table_name");
            static auto origin = (const char* (*)(sqlite3_stmt*, int))
                sqliteEntry("sqlite3_column_origin_name");
            const uint32_t h = a.next();
            sqlite3_stmt* st = stmtFor(h);
            const int idx = static_cast<int32_t>(a.next());
            const uint32_t which = sym == "_sqlite3_column_database_name" ? 0
                                   : sym == "_sqlite3_column_table_name" ? 1 : 2;
            auto fn = which == 0 ? database : which == 1 ? table : origin;
            const char* p = st && fn ? fn(st, idx) : nullptr;
            ret32(cpu, p ? cell(cellKey(h, 0x80000000u | (static_cast<uint32_t>(idx) << 2) | which),
                                p, strlen(p))
                         : 0);
            return true;
        }
        // (db, database, table, column, &type, &collation, &notnull, &key,
        // &autoincrement): the two names out as cells of the connection's, the
        // three flags as the guest's ints. Any out pointer may be null.
        if (sym == "_sqlite3_table_column_metadata") {
            static auto meta = (int (*)(sqlite3*, const char*, const char*, const char*,
                                        const char**, const char**, int*, int*, int*))
                sqliteEntry("sqlite3_table_column_metadata");
            const uint32_t h = a.next();
            sqlite3* db = dbFor(h);
            const uint32_t db_at = a.next(), table_at = a.next(), column_at = a.next();
            const uint32_t type_at = a.next(), coll_at = a.next(), notnull_at = a.next(),
                           key_at = a.next(), autoinc_at = a.next();
            const std::string dbname = db_at ? guestText(memory, db_at, 256) : std::string();
            const std::string tname = guestText(memory, table_at, 1024);
            const std::string cname = column_at ? guestText(memory, column_at, 1024) : std::string();
            const char* type = nullptr;
            const char* coll = nullptr;
            int notnull = 0, key = 0, autoinc = 0;
            const int rc = db && meta ? meta(db, db_at ? dbname.c_str() : nullptr, tname.c_str(),
                                             column_at ? cname.c_str() : nullptr, &type, &coll,
                                             &notnull, &key, &autoinc)
                                      : SQLITE_MISUSE;
            auto put = [&](uint32_t at, const char* s, uint32_t what) {
                if (!at || !range(at, 4)) return;
                memory.write<uint32_t>(at, s ? cell(cellKey(h, 0x54430000u | what), s, strlen(s)) : 0);
            };
            put(type_at, type, 0);
            put(coll_at, coll, 1);
            if (notnull_at && range(notnull_at, 4)) memory.write<int32_t>(notnull_at, notnull);
            if (key_at && range(key_at, 4)) memory.write<int32_t>(key_at, key);
            if (autoinc_at && range(autoinc_at, 4)) memory.write<int32_t>(autoinc_at, autoinc);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // An extension is a library of the guest's architecture, which nothing
        // here can load into the host's SQLite. Enabling is agreed to; a load
        // fails the way a missing file does, with no message to free.
        if (sym == "_sqlite3_enable_load_extension") {
            ret32(cpu, dbFor(a.next()) ? SQLITE_OK : SQLITE_MISUSE);
            return true;
        }
        if (sym == "_sqlite3_load_extension") {
            a.next();
            a.next();
            a.next();
            const uint32_t err_at = a.next();
            if (err_at && range(err_at, 4)) memory.write<uint32_t>(err_at, 0);
            ret32(cpu, SQLITE_ERROR);
            return true;
        }
        if (sym == "_sqlite3_last_insert_rowid") {
            static auto rowid = (sqlite3_int64 (*)(sqlite3*))
                sqliteEntry("sqlite3_last_insert_rowid");
            sqlite3* db = dbFor(a.next());
            ret64(cpu, db && rowid ? static_cast<uint64_t>(rowid(db)) : 0);
            return true;
        }
        // A collation of the guest's, compared by its own function on the
        // thread that is running the query -- which is this one, inside the
        // guest's sqlite3_step.
        if (sym == "_sqlite3_create_collation" || sym == "_sqlite3_create_collation_v2") {
            static auto create = (int (*)(sqlite3*, const char*, int, void*,
                                          int (*)(void*, int, const void*, int, const void*)))
                sqliteEntry("sqlite3_create_collation");
            sqlite3* db = dbFor(a.next());
            const std::string name = guestText(memory, a.next(), 256);
            const int rep = static_cast<int32_t>(a.next());
            const uint32_t arg = a.next(), compare = a.next();
            if (!db || !create) { ret32(cpu, SQLITE_MISUSE); return true; }
            if (!compare) {
                ret32(cpu, static_cast<uint32_t>(create(db, name.c_str(), rep, nullptr, nullptr)));
                return true;
            }
            sqlite_guest_fns_.push_back({compare, arg, this, &objc});
            const int rc = create(db, name.c_str(), rep, &sqlite_guest_fns_.back(),
                                  &LibcBridge::sqliteCollationCall);
            if (rc != SQLITE_OK) sqlite_guest_fns_.pop_back();
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // The callback a connection calls when a query names a collation it
        // does not have. Nothing here registers one on demand, so the request
        // is accepted and the query meets "no such collation sequence", which
        // is what it meets when the callback declines.
        if (sym == "_sqlite3_collation_needed" || sym == "_sqlite3_collation_needed16") {
            ret32(cpu, dbFor(a.next()) ? SQLITE_OK : SQLITE_MISUSE);
            return true;
        }
        // A stand-in's methods; see SQLITE_FCNTL_FILE_POINTER below. Each is
        // the host file's own, with the guest's buffers and out-parameters
        // read and written where the guest put them -- except xClose, because
        // the file is the connection's: closing it would be closing it under
        // SQLite, and the stand-in answers that it is done.
        if (sym.compare(0, 20, "_sqlite3_ios32_file_") == 0) {
            const uint32_t standin = a.next();
            const uint32_t index =
                range(standin, 8) ? memory.read<uint32_t>(standin + 4) : UINT32_MAX;
            auto* file = index < sqlite_files_.size()
                             ? static_cast<sqlite3_file*>(sqlite_files_[index])
                             : nullptr;
            const sqlite3_io_methods* m = file ? file->pMethods : nullptr;
            const std::string op = sym.substr(20);
            int rc = SQLITE_MISUSE;
            if (!m) {
            } else if (op == "xClose") {
                rc = SQLITE_OK;
            } else if (op == "xRead" || op == "xWrite") {
                const uint32_t buf = a.next();
                const int amount = static_cast<int32_t>(a.next());
                const sqlite3_int64 at = static_cast<sqlite3_int64>(a.next64());
                if (amount >= 0 && range(buf, static_cast<uint32_t>(amount))) {
                    rc = op == "xRead" ? m->xRead(file, memory.host(buf), amount, at)
                                       : m->xWrite(file, memory.host(buf), amount, at);
                }
            } else if (op == "xTruncate") {
                rc = m->xTruncate(file, static_cast<sqlite3_int64>(a.next64()));
            } else if (op == "xSync") {
                rc = m->xSync(file, static_cast<int32_t>(a.next()));
            } else if (op == "xFileSize") {
                const uint32_t out = a.next();
                sqlite3_int64 size = 0;
                rc = m->xFileSize(file, &size);
                if (range(out, 8)) memory.write<uint64_t>(out, static_cast<uint64_t>(size));
            } else if (op == "xLock") {
                rc = m->xLock(file, static_cast<int32_t>(a.next()));
            } else if (op == "xUnlock") {
                rc = m->xUnlock(file, static_cast<int32_t>(a.next()));
            } else if (op == "xCheckReservedLock") {
                const uint32_t out = a.next();
                int held = 0;
                rc = m->xCheckReservedLock(file, &held);
                if (range(out, 4)) memory.write<int32_t>(out, held);
            } else if (op == "xFileControl") {
                rc = SQLITE_NOTFOUND;
            } else if (op == "xSectorSize") {
                rc = m->xSectorSize(file);
            } else if (op == "xDeviceCharacteristics") {
                rc = m->xDeviceCharacteristics(file);
            }
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // The file controls with an integer or 64-bit argument -- chunk size,
        // size hint, persistent WAL, the PowerSafe overwrite flag -- pass
        // through with the guest's own slot; any other is not found, which is
        // what SQLite answers for an opcode a VFS does not know.
        if (sym == "_sqlite3_file_control") {
            static auto control = (int (*)(sqlite3*, const char*, int, void*))
                sqliteEntry("sqlite3_file_control");
            sqlite3* db = dbFor(a.next());
            const uint32_t name_at = a.next();
            const std::string name = name_at ? guestText(memory, name_at, 256) : std::string();
            const int op = static_cast<int32_t>(a.next());
            const uint32_t arg = a.next();
            // SQLITE_FCNTL_FILE_POINTER and SQLITE_FCNTL_JOURNAL_POINTER: the
            // file itself, which a guest asks for in order to call its methods
            // -- to sync through pMethods->xSync, for one. Answered "not found"
            // with the guest's slot left as it was, a guest that does not look
            // at the code reads a method table out of an uninitialised stack
            // word on its first sync. The guest is handed a stand-in whose
            // methods reach the host file's.
            if ((op == 7 || op == 28) && db && control && range(arg, 4)) {
                sqlite3_file* file = nullptr;
                const int rc = control(db, name_at ? name.c_str() : nullptr, op, &file);
                uint32_t standin = 0;
                if (rc == SQLITE_OK && file) {
                    auto had = sqlite_file_standins_.find(file);
                    if (had != sqlite_file_standins_.end()) {
                        standin = had->second;
                    } else {
                        static const char* const kMethods[] = {
                            "xClose", "xRead", "xWrite", "xTruncate", "xSync", "xFileSize",
                            "xLock", "xUnlock", "xCheckReservedLock", "xFileControl",
                            "xSectorSize", "xDeviceCharacteristics"};
                        constexpr uint32_t kCount = sizeof kMethods / sizeof *kMethods;
                        if (!sqlite_io_methods_ &&
                            (sqlite_io_methods_ = heap_.alloc(4 * (kCount + 1)))) {
                            // iVersion 1: these twelve and no shared memory.
                            memory.write<uint32_t>(sqlite_io_methods_, 1);
                            for (uint32_t i = 0; i < kCount; ++i) {
                                memory.write<uint32_t>(sqlite_io_methods_ + 4 * (i + 1),
                                                    interpreter.loaderRef().trapForSymbol(
                                                        std::string("_sqlite3_ios32_file_") +
                                                        kMethods[i]));
                            }
                        }
                        if (sqlite_io_methods_ && (standin = heap_.alloc(8))) {
                            memory.write<uint32_t>(standin, sqlite_io_methods_);
                            memory.write<uint32_t>(standin + 4,
                                                static_cast<uint32_t>(sqlite_files_.size()));
                            sqlite_files_.push_back(file);
                            sqlite_file_standins_[file] = standin;
                        }
                    }
                }
                memory.write<uint32_t>(arg, standin);
                ret32(cpu, static_cast<uint32_t>(standin || rc != SQLITE_OK ? rc : SQLITE_NOMEM));
                return true;
            }
            const bool scalar = op == 5 || op == 6 || op == 10 || op == 13;
            if (!db || !control || !scalar || !range(arg, op == 5 ? 8 : 4)) {
                ret32(cpu, db ? SQLITE_NOTFOUND : SQLITE_MISUSE);
                return true;
            }
            ret32(cpu, static_cast<uint32_t>(control(db, name_at ? name.c_str() : nullptr, op,
                                                     memory.host(arg))));
            return true;
        }
        // The UTF-16 open, as the UTF-8 one over the same name.
        if (sym == "_sqlite3_open16") {
            const uint32_t name16 = a.next(), out = a.next();
            std::u16string wide;
            for (uint32_t p = name16; range(p, 2) && wide.size() < 4096; p += 2) {
                const uint16_t c = memory.read<uint16_t>(p);
                if (!c) break;
                wide.push_back(static_cast<char16_t>(c));
            }
            NSString* path = [NSString stringWithCharacters:reinterpret_cast<const unichar*>(wide.data())
                                                     length:wide.size()];
            const std::string utf8 = path.UTF8String ? path.UTF8String : "";
            const uint32_t at = heap_.alloc(static_cast<uint32_t>(utf8.size()) + 1);
            if (!at) { ret32(cpu, SQLITE_NOMEM); return true; }
            memcpy(memory.host(at), utf8.c_str(), utf8.size() + 1);
            cpu.r[0] = at;
            cpu.r[1] = out;
            const bool ok = call("_sqlite3_open", interpreter, objc, err);
            heap_.free(at);
            return ok;
        }
        if (sym == "_sqlite3_libversion_number") {
            static auto number = (int (*)())sqliteEntry("sqlite3_libversion_number");
            ret32(cpu, number ? static_cast<uint32_t>(number()) : 3007000);
            return true;
        }
        if (sym == "_sqlite3_sql") {
            // The statement's own text, kept in a cell of the statement's so
            // that it lives exactly as long as the statement does.
            static auto sql = (const char* (*)(sqlite3_stmt*))sqliteEntry("sqlite3_sql");
            const uint32_t h = a.next();
            sqlite3_stmt* st = stmtFor(h);
            const char* text = st && sql ? sql(st) : nullptr;
            ret32(cpu, text ? cell(cellKey(h, 0x5101), text, strlen(text) + 1) : 0);
            return true;
        }
        // An online backup between two connections the guest opened, each
        // one this side's handle; the backup is a handle of its own until
        // sqlite3_backup_finish gives it up.
        if (sym == "_sqlite3_backup_init") {
            static auto init = (sqlite3_backup* (*)(sqlite3*, const char*, sqlite3*, const char*))
                sqliteEntry("sqlite3_backup_init");
            sqlite3* dst = dbFor(a.next());
            const std::string dst_name = guestText(memory, a.next(), 256);
            sqlite3* src = dbFor(a.next());
            const std::string src_name = guestText(memory, a.next(), 256);
            sqlite3_backup* b = dst && src && init ? init(dst, dst_name.c_str(), src, src_name.c_str())
                                                   : nullptr;
            ret32(cpu, b ? keep(sqlite_backups_, kSqliteBackupBase, b) : 0);
            return true;
        }
        if (sym == "_sqlite3_backup_step" || sym == "_sqlite3_backup_finish" ||
            sym == "_sqlite3_backup_remaining" || sym == "_sqlite3_backup_pagecount") {
            static auto step = (int (*)(sqlite3_backup*, int))sqliteEntry("sqlite3_backup_step");
            static auto finish = (int (*)(sqlite3_backup*))sqliteEntry("sqlite3_backup_finish");
            static auto remaining = (int (*)(sqlite3_backup*))sqliteEntry("sqlite3_backup_remaining");
            static auto pagecount = (int (*)(sqlite3_backup*))sqliteEntry("sqlite3_backup_pagecount");
            const uint32_t h = a.next();
            const uint32_t i = h - kSqliteBackupBase;
            sqlite3_backup* b = i < sqlite_backups_.size() ? (sqlite3_backup*)sqlite_backups_[i] : nullptr;
            if (!b) { ret32(cpu, SQLITE_MISUSE); return true; }
            int r = SQLITE_MISUSE;
            if (sym == "_sqlite3_backup_step" && step) r = step(b, static_cast<int32_t>(a.next()));
            else if (sym == "_sqlite3_backup_remaining" && remaining) r = remaining(b);
            else if (sym == "_sqlite3_backup_pagecount" && pagecount) r = pagecount(b);
            else if (finish) {
                r = finish(b);
                sqlite_backups_[i] = nullptr;
            }
            ret32(cpu, static_cast<uint32_t>(r));
            return true;
        }
        if (sym == "_sqlite3_libversion") {
            static auto version = (const char* (*)())sqliteEntry("sqlite3_libversion");
            const char* v = version ? version() : "0.0.0";
            // Handle zero belongs to no connection and no statement, so the one
            // string that outlives every one of them has somewhere to live.
            ret32(cpu, cell(cellKey(0, 0), v, strlen(v)));
            return true;
        }
        if (sym == "_sqlite3_exec") {
            static auto exec = (int (*)(sqlite3*, const char*,
                                        int (*)(void*, int, char**, char**), void*,
                                        char**))sqliteEntry("sqlite3_exec");
            static auto sqfree = (void (*)(void*))sqliteEntry("sqlite3_free");
            uint32_t h = a.next();
            sqlite3* db = dbFor(h);
            std::string sql = guestText(memory, a.next(), kSqlMax);
            uint32_t callback = a.next();
            uint32_t cb_arg = a.next();
            uint32_t errmsg_out = a.next();
            // The row callback is guest code, entered from inside this bridge
            // call through ObjCBridge::callGuest -- the same re-entry qsort's
            // comparator uses. It used to say here that this side had no stack
            // discipline for that; it has had one since callGuest gained its
            // own call slices, and what the guest gets is a row per call with
            // its two arrays copied into guest memory. See sqliteExecRow.
            //
            // On the stack, unlike the ones a registered function needs: this
            // one is SQLite's for exactly as long as the exec below, and there
            // is no later call that could come back to it.
            SqliteGuestFn rows{callback, cb_arg, this, &objc};
            char* msg = nullptr;
            int rc = db && exec
                         ? exec(db, sql.c_str(),
                                callback ? &LibcBridge::sqliteExecRow : nullptr,
                                callback ? &rows : nullptr,
                                errmsg_out ? &msg : nullptr)
                         : SQLITE_MISUSE;
            if (errmsg_out) {
                if (!range(errmsg_out, 4)) return bail(sym.c_str());
                memory.write<uint32_t>(errmsg_out,
                                    msg ? cell(cellKey(h, 1), msg, strlen(msg)) : 0);
            }
            if (msg && sqfree) sqfree(msg);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }

        // exec's older sibling: the whole answer as one array of strings, the
        // column names first and then each row, which the guest walks by
        // nrow and ncol and gives back with free_table. Copied out of SQLite's
        // into one guest block -- the array, then the text it points at --
        // so that giving it back is a single free.
        if (sym == "_sqlite3_get_table" || sym == "_sqlite3_free_table") {
            static auto get_table = (int (*)(sqlite3*, const char*, char***, int*, int*, char**))
                sqliteEntry("sqlite3_get_table");
            static auto free_table = (void (*)(char**))sqliteEntry("sqlite3_free_table");
            static auto sqfree = (void (*)(void*))sqliteEntry("sqlite3_free");
            if (sym == "_sqlite3_free_table") {
                const uint32_t t = a.next();
                if (t && sqlite_tables_.erase(t)) heap_.free(t);
                return true;
            }
            const uint32_t h = a.next();
            sqlite3* db = dbFor(h);
            const std::string sql = guestText(memory, a.next(), kSqlMax);
            const uint32_t result_out = a.next(), nrow_out = a.next(), ncol_out = a.next();
            const uint32_t errmsg_out = a.next();
            char** table = nullptr;
            int nrow = 0, ncol = 0;
            char* msg = nullptr;
            int rc = db && get_table ? get_table(db, sql.c_str(), &table, &nrow, &ncol,
                                                 errmsg_out ? &msg : nullptr)
                                     : SQLITE_MISUSE;
            uint32_t block = 0;
            if (rc == SQLITE_OK && table) {
                const size_t n = static_cast<size_t>(nrow + 1) * static_cast<size_t>(ncol);
                size_t bytes = 4 * n;
                for (size_t i = 0; i < n; ++i) bytes += table[i] ? strlen(table[i]) + 1 : 0;
                block = bytes < (64u << 20) ? heap_.alloc(static_cast<uint32_t>(bytes) + 4) : 0;
                if (block) {
                    uint32_t text = block + 4 * static_cast<uint32_t>(n);
                    for (size_t i = 0; i < n; ++i) {
                        uint32_t at = 0;
                        if (table[i]) {
                            const size_t len = strlen(table[i]) + 1;
                            memory.writeBytes(text, table[i], len);
                            at = text;
                            text += static_cast<uint32_t>(len);
                        }
                        memory.write<uint32_t>(block + 4 * static_cast<uint32_t>(i), at);
                    }
                    sqlite_tables_.insert(block);
                } else {
                    rc = SQLITE_NOMEM;
                }
            }
            if (table && free_table) free_table(table);
            if (range(result_out, 4)) memory.write<uint32_t>(result_out, block);
            if (range(nrow_out, 4)) memory.write<int32_t>(nrow_out, block ? nrow : 0);
            if (range(ncol_out, 4)) memory.write<int32_t>(ncol_out, block ? ncol : 0);
            if (errmsg_out && range(errmsg_out, 4))
                memory.write<uint32_t>(errmsg_out, msg ? cell(cellKey(h, 1), msg, strlen(msg)) : 0);
            if (msg && sqfree) sqfree(msg);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // The library-wide set-up a guest does before its first open. The
        // host's SQLite is initialised already -- its own frameworks opened
        // databases long before the guest ran -- so a configuration call made
        // now would be refused as misuse, and the threading modes the guest
        // asks for are all weaker than the serialised one the host runs in.
        // So each is agreed to; nothing is changed.
        if (sym == "_sqlite3_config") {
            a.next();
            ret32(cpu, SQLITE_OK);
            return true;
        }
        if (sym == "_sqlite3_initialize") {
            static auto init = (int (*)())sqliteEntry("sqlite3_initialize");
            ret32(cpu, static_cast<uint32_t>(init ? init() : SQLITE_OK));
            return true;
        }
        if (sym == "_sqlite3_extended_result_codes") {
            static auto ext = (int (*)(sqlite3*, int))sqliteEntry("sqlite3_extended_result_codes");
            sqlite3* db = dbFor(a.next());
            const int on = static_cast<int32_t>(a.next());
            ret32(cpu, static_cast<uint32_t>(db && ext ? ext(db, on) : SQLITE_MISUSE));
            return true;
        }
        // The per-connection switches, (db, op, int, int*) for every one past
        // the lookaside -- whose buffer would be the guest's, so SQLite is let
        // allocate its own of the size asked for.
        if (sym == "_sqlite3_db_config") {
            static auto db_config = (int (*)(sqlite3*, int, ...))sqliteEntry("sqlite3_db_config");
            sqlite3* db = dbFor(a.next());
            const int op = static_cast<int32_t>(a.next());
            int rc = SQLITE_MISUSE;
            if (db && db_config && op == 1001 /* SQLITE_DBCONFIG_LOOKASIDE */) {
                a.next();
                const int size = static_cast<int32_t>(a.next()), count = static_cast<int32_t>(a.next());
                rc = db_config(db, op, nullptr, size, count);
            } else if (db && db_config) {
                const int on = static_cast<int32_t>(a.next());
                const uint32_t out = a.next();
                int now = 0;
                rc = db_config(db, op, on, &now);
                if (out && range(out, 4)) memory.write<int32_t>(out, now);
            }
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // The connection a statement belongs to, as the handle the guest was
        // given for it at open.
        if (sym == "_sqlite3_db_handle") {
            static auto db_handle = (sqlite3* (*)(sqlite3_stmt*))sqliteEntry("sqlite3_db_handle");
            sqlite3_stmt* st = stmtFor(a.next());
            sqlite3* db = st && db_handle ? db_handle(st) : nullptr;
            uint32_t h = 0;
            for (size_t i = 0; i < sqlite_dbs_.size() && db; ++i) {
                if (sqlite_dbs_[i] == db) {
                    h = kSqliteDbBase + static_cast<uint32_t>(i);
                    break;
                }
            }
            ret32(cpu, h);
            return true;
        }

        // What sqlite3_exec's error message is meant to be given back with,
        // and the one entry point here that must not do what its name says.
        //
        // The pointer the guest holds is not SQLite's -- it is the cell this
        // side copied the message into, guest memory owned by the handle it
        // was made for and rewritten in place the next time that handle has
        // something to say. Freeing it would leave the guest's own pointer
        // naming a block on the free list, and freeing it through SQLite would
        // hand SQLite an address in the guest window. So the guest's obligation
        // is discharged by having nothing to discharge, and nothing leaks:
        // there is one cell per connection, not one per message.
        //
        // Answered here rather than left to fall through because the census
        // could not see it missing. It looks for the name in the bridge
        // sources and finds `sqliteEntry("sqlite3_free")` -- this side's own
        // use of the host's -- which reads exactly like an answer.
        // ...except what sqlite3_mprintf made, which is the guest's to free
        // and is freed: see below.
        if (sym == "_sqlite3_free") {
            const uint32_t p = a.next();
            if (sqlite_printed_.erase(p)) heap_.free(p);
            return true;
        }
        // SQLite's allocator, for the guest's own use: a block of its heap,
        // which sqlite3_free gives back as it gives mprintf's back. realloc
        // keeps that promise across the move.
        if (sym == "_sqlite3_malloc" || sym == "_sqlite3_realloc") {
            const uint32_t old_p = sym == "_sqlite3_realloc" ? a.next() : 0;
            const int32_t n = static_cast<int32_t>(a.next());
            if (n <= 0) {
                if (old_p && sqlite_printed_.erase(old_p)) heap_.free(old_p);
                ret32(cpu, 0);
                return true;
            }
            const uint32_t p = old_p && sqlite_printed_.count(old_p)
                                   ? heap_.realloc(old_p, static_cast<uint32_t>(n))
                                   : heap_.alloc(static_cast<uint32_t>(n));
            if (p) {
                if (old_p) sqlite_printed_.erase(old_p);
                sqlite_printed_.insert(p);
            }
            ret32(cpu, p);
            return true;
        }
        // ---- incremental blobs, by handle; the bytes go straight between
        // SQLite and the guest's buffer.
        auto blobFor = [&](uint32_t h) -> void* {
            const uint32_t i = h - kSqliteBlobBase;
            return i < sqlite_blobs_.size() ? sqlite_blobs_[i] : nullptr;
        };
        if (sym == "_sqlite3_blob_open") {
            // (db, database, table, column, rowid64, flags, &blob): the rowid
            // takes the two words after the column, the rest the stack.
            static auto open_fn = (int (*)(sqlite3*, const char*, const char*, const char*, sqlite3_int64, int,
                                           void**))sqliteEntry("sqlite3_blob_open");
            sqlite3* db = dbFor(a.next());
            const std::string database = guestText(memory, a.next(), 256), table = guestText(memory, a.next(), 256);
            const std::string column = guestText(memory, a.next(), 256);
            const sqlite3_int64 rowid = static_cast<sqlite3_int64>(a.next64());
            const int flags = static_cast<int32_t>(a.next());
            const uint32_t out = a.next();
            void* blob = nullptr;
            const int rc = db && open_fn ? open_fn(db, database.c_str(), table.c_str(), column.c_str(), rowid, flags, &blob)
                                         : SQLITE_MISUSE;
            if (out && range(out, 4)) memory.write<uint32_t>(out, blob ? keep(sqlite_blobs_, kSqliteBlobBase, blob) : 0);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_blob_close" || sym == "_sqlite3_blob_bytes") {
            static auto close_fn = (int (*)(void*))sqliteEntry("sqlite3_blob_close");
            static auto bytes_fn = (int (*)(void*))sqliteEntry("sqlite3_blob_bytes");
            const uint32_t h = a.next();
            void* blob = blobFor(h);
            if (sym == "_sqlite3_blob_bytes") {
                ret32(cpu, static_cast<uint32_t>(blob && bytes_fn ? bytes_fn(blob) : 0));
                return true;
            }
            const int rc = blob && close_fn ? close_fn(blob) : SQLITE_OK;
            if (blob) sqlite_blobs_[h - kSqliteBlobBase] = nullptr;
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_blob_read" || sym == "_sqlite3_blob_write") {
            static auto read_fn = (int (*)(void*, void*, int, int))sqliteEntry("sqlite3_blob_read");
            static auto write_fn = (int (*)(void*, const void*, int, int))sqliteEntry("sqlite3_blob_write");
            void* blob = blobFor(a.next());
            const uint32_t buf = a.next();
            const int32_t n = static_cast<int32_t>(a.next()), offset = static_cast<int32_t>(a.next());
            if (!blob || n < 0 || (n && !range(buf, static_cast<uint32_t>(n)))) { ret32(cpu, SQLITE_MISUSE); return true; }
            const int rc = sym == "_sqlite3_blob_read" ? (read_fn ? read_fn(blob, memory.host(buf), n, offset) : SQLITE_MISUSE)
                                                       : (write_fn ? write_fn(blob, memory.host(buf), n, offset) : SQLITE_MISUSE);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_bind_zeroblob") {
            static auto fn = (int (*)(sqlite3_stmt*, int, int))sqliteEntry("sqlite3_bind_zeroblob");
            sqlite3_stmt* st = stmtFor(a.next());
            const int idx = static_cast<int32_t>(a.next()), n = static_cast<int32_t>(a.next());
            ret32(cpu, static_cast<uint32_t>(st && fn ? fn(st, idx, n) : SQLITE_MISUSE));
            return true;
        }
        // The counters: (op, &current, &highwater, reset) for the library
        // and a connection, (statement, op, reset) for a statement.
        if (sym == "_sqlite3_status" || sym == "_sqlite3_db_status") {
            static auto status_fn = (int (*)(int, int*, int*, int))sqliteEntry("sqlite3_status");
            static auto db_fn = (int (*)(sqlite3*, int, int*, int*, int))sqliteEntry("sqlite3_db_status");
            sqlite3* db = sym == "_sqlite3_db_status" ? dbFor(a.next()) : nullptr;
            const int op = static_cast<int32_t>(a.next());
            const uint32_t cur_at = a.next(), hi_at = a.next();
            const int reset = static_cast<int32_t>(a.next());
            int cur = 0, hi = 0;
            const int rc = sym == "_sqlite3_status" ? (status_fn ? status_fn(op, &cur, &hi, reset) : SQLITE_MISUSE)
                                                    : (db && db_fn ? db_fn(db, op, &cur, &hi, reset) : SQLITE_MISUSE);
            if (cur_at && range(cur_at, 4)) memory.write<int32_t>(cur_at, cur);
            if (hi_at && range(hi_at, 4)) memory.write<int32_t>(hi_at, hi);
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        if (sym == "_sqlite3_stmt_status") {
            static auto fn = (int (*)(sqlite3_stmt*, int, int))sqliteEntry("sqlite3_stmt_status");
            sqlite3_stmt* st = stmtFor(a.next());
            const int op = static_cast<int32_t>(a.next()), reset = static_cast<int32_t>(a.next());
            ret32(cpu, static_cast<uint32_t>(st && fn ? fn(st, op, reset) : 0));
            return true;
        }
        if (sym == "_sqlite3_soft_heap_limit64") {
            // A process-wide setting the guest is not the only user of: what
            // it was is answered, and nothing is changed.
            static auto fn = (sqlite3_int64 (*)(sqlite3_int64))sqliteEntry("sqlite3_soft_heap_limit64");
            a.next64();
            ret64(cpu, static_cast<uint64_t>(fn ? fn(-1) : 0));
            return true;
        }
        if (sym == "_sqlite3_sourceid") {
            static auto fn = (const char* (*)())sqliteEntry("sqlite3_sourceid");
            const char* id = fn ? fn() : "";
            ret32(cpu, cell(cellKey(0, 0x50555243), id, strlen(id)));
            return true;
        }
        if (sym == "_sqlite3_stricmp") {
            const std::string x = guestText(memory, a.next(), kSqlMax), y = guestText(memory, a.next(), kSqlMax);
            ret32(cpu, static_cast<uint32_t>(strcasecmp(x.c_str(), y.c_str())));
            return true;
        }
        if (sym == "_sqlite3_test_control") {
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_sqlite3_trace") {
            // (db, callback, arg): the callback is guest code, called as a
            // statement starts -- inside the guest's own step -- with the SQL.
            static auto fn = (void* (*)(sqlite3*, void (*)(void*, const char*), void*))sqliteEntry("sqlite3_trace");
            sqlite3* db = dbFor(a.next());
            const uint32_t callback = a.next(), arg = a.next();
            if (!db || !fn) { ret32(cpu, 0); return true; }
            if (!callback) {
                fn(db, nullptr, nullptr);
                ret32(cpu, 0);
                return true;
            }
            sqlite_guest_fns_.push_back({callback, arg, this, &objc});
            fn(db, [](void* f, const char* sql) { LibcBridge::sqliteTraceCall(f, sql); }, &sqlite_guest_fns_.back());
            ret32(cpu, 0);
            return true;
        }
        // Per-argument data a user function keeps between calls with the same
        // argument: the guest's own word, kept by SQLite. A destructor would
        // be guest code called whenever SQLite is done with it, so none is
        // handed over; the word is the guest's to have freed.
        if (sym == "_sqlite3_get_auxdata" || sym == "_sqlite3_set_auxdata") {
            static auto get_fn = (void* (*)(sqlite3_context*, int))sqliteEntry("sqlite3_get_auxdata");
            static auto set_fn = (void (*)(sqlite3_context*, int, void*, void (*)(void*)))sqliteEntry("sqlite3_set_auxdata");
            sqlite3_context* ctx = ctxFor(a.next());
            const int n = static_cast<int32_t>(a.next());
            if (sym == "_sqlite3_get_auxdata") {
                void* v = ctx && get_fn ? get_fn(ctx, n) : nullptr;
                ret32(cpu, static_cast<uint32_t>(reinterpret_cast<uintptr_t>(v)));
                return true;
            }
            const uint32_t word = a.next();
            if (ctx && set_fn) set_fn(ctx, n, reinterpret_cast<void*>(static_cast<uintptr_t>(word)), nullptr);
            return true;
        }
        // The library is the host's, shared with every framework in the
        // process: shutting it down is not the guest's to do, and the shared
        // cache is a per-process setting the guest's connections are opened
        // without either way. Both agreed to.
        if (sym == "_sqlite3_shutdown" || sym == "_sqlite3_enable_shared_cache") {
            if (sym == "_sqlite3_enable_shared_cache") a.next();
            ret32(cpu, SQLITE_OK);
            return true;
        }
        // The file systems SQLite reads through. Each is a struct of the host's
        // function pointers, which a guest wrapping the default one -- a quota
        // or logging shim registered over it -- would call straight into as if
        // they were its own code. So there is no default to hand over:
        // sqlite3_vfs_find answers "none of that name", as it does for any name
        // the library does not know, and a shim written against that answer goes
        // without -- one does, and only the missing bridge stopped it.
        //
        // One the guest registers of its own is agreed to and not used. The
        // connections are opened on the host's own (sqlite3_open_v2 sets the VFS
        // name aside), and a shim that hands everything to the default does
        // what that would have done anyway.
        if (sym == "_sqlite3_vfs_find") {
            ret32(cpu, 0);
            return true;
        }
        if (sym == "_sqlite3_vfs_register" || sym == "_sqlite3_vfs_unregister") {
            ret32(cpu, SQLITE_OK);
            return true;
        }
        // sqlite3_mprintf and its kin: printf, plus SQLite's own %q (a string
        // with its single quotes doubled), %Q (the same inside quotes, or
        // NULL for a null pointer), %w (double quotes doubled) and %z (a
        // string mprintf made, freed once it has been read). The format is
        // taken one conversion at a time: SQLite's own are answered here and
        // every other goes to the printf the rest of the bridge uses, both
        // pulling words from the same place -- the call's own arguments, or
        // the va_list the v-forms are handed.
        if (sym == "_sqlite3_mprintf" || sym == "_sqlite3_vmprintf" ||
            sym == "_sqlite3_snprintf" || sym == "_sqlite3_vsnprintf") {
            const bool sized = sym == "_sqlite3_snprintf" || sym == "_sqlite3_vsnprintf";
            const bool listed = sym == "_sqlite3_vmprintf" || sym == "_sqlite3_vsnprintf";
            const uint32_t cap = sized ? a.next() : 0, buf = sized ? a.next() : 0;
            const std::string fmt = gstr(a.next());
            uint32_t va = listed ? a.next() : 0;
            std::function<uint32_t()> word = [&]() -> uint32_t {
                if (listed) {
                    const uint32_t v = range(va, 4) ? memory.read<uint32_t>(va) : 0;
                    va += 4;
                    return v;
                }
                return a.next();
            };
            std::string out;
            for (size_t i = 0; i < fmt.size();) {
                if (fmt[i] != '%') {
                    const size_t next = fmt.find('%', i);
                    out += fmt.substr(i, next == std::string::npos ? std::string::npos : next - i);
                    i = next == std::string::npos ? fmt.size() : next;
                    continue;
                }
                // One conversion: flags, width, precision and length letters,
                // then the letter that names it.
                size_t j = i + 1;
                while (j < fmt.size() && strchr("-+ #0'!,123456789.*hlLqjzt", fmt[j]) &&
                       !(fmt[j] == 'q' || fmt[j] == 'z'))
                    ++j;
                if (j >= fmt.size()) { out += fmt.substr(i); break; }
                const char conv = fmt[j];
                if (conv == 'q' || conv == 'Q' || conv == 'w' || conv == 'z') {
                    const uint32_t p = word();
                    const std::string s = p ? gstr(p) : std::string();
                    if (conv == 'Q' && !p) {
                        out += "NULL";
                    } else {
                        const char quote = conv == 'w' ? '"' : '\'';
                        if (conv == 'Q') out += '\'';
                        for (char ch : s) {
                            out += ch;
                            if (conv != 'z' && ch == quote) out += ch;
                        }
                        if (conv == 'Q') out += '\'';
                    }
                    if (conv == 'z' && sqlite_printed_.erase(p)) heap_.free(p);
                } else {
                    out += objc.formatWithWords(fmt.substr(i, j + 1 - i), word);
                }
                i = j + 1;
            }
            if (sized) {
                if (cap && range(buf, cap)) {
                    const size_t n = std::min<size_t>(out.size(), cap - 1);
                    memory.writeBytes(buf, out.data(), n);
                    memory.write<uint8_t>(buf + static_cast<uint32_t>(n), 0);
                }
                ret32(cpu, buf);
                return true;
            }
            const uint32_t at = heap_.alloc(static_cast<uint32_t>(out.size()) + 1);
            if (!at) return failWith(ENOMEM, 0);
            memory.writeBytes(at, out.data(), out.size());
            memory.write<uint8_t>(at + static_cast<uint32_t>(out.size()), 0);
            sqlite_printed_.insert(at);
            ret32(cpu, at);
            return true;
        }

        // ---- the plain questions
        //
        // A handle in and a number out, one host call each. What they have in
        // common, and the only thing about them worth writing down, is what
        // happens when the host has no SQLite at all: each answers what SQLite
        // itself answers for a request it cannot carry out, so a library that
        // is missing is indistinguishable from one that refused.
        if (sym == "_sqlite3_threadsafe") {
            static auto threadsafe = (int (*)())sqliteEntry("sqlite3_threadsafe");
            ret32(cpu, threadsafe ? static_cast<uint32_t>(threadsafe()) : 0);
            return true;
        }
        if (sym == "_sqlite3_sleep") {
            // Never actually slept: a host sleep inside the shim would hold the
            // bridge's section for its length, and on the main context the
            // frame with it. The turn is given up instead and the guest is
            // told it slept for as long as it asked, which is what a sleep
            // that was not interrupted returns.
            int ms = static_cast<int32_t>(a.next());
            yield_ = true;
            ret32(cpu, static_cast<uint32_t>(ms < 0 ? 0 : ms));
            return true;
        }
        if (sym == "_sqlite3_interrupt") {
            static auto interrupt = (void (*)(sqlite3*))sqliteEntry("sqlite3_interrupt");
            sqlite3* db = dbFor(a.next());
            if (db && interrupt) interrupt(db);
            return true;
        }
        if (sym == "_sqlite3_extended_errcode") {
            static auto extended = (int (*)(sqlite3*))
                sqliteEntry("sqlite3_extended_errcode");
            sqlite3* db = dbFor(a.next());
            ret32(cpu, db && extended ? static_cast<uint32_t>(extended(db))
                                      : SQLITE_MISUSE);
            return true;
        }
        if (sym == "_sqlite3_data_count") {
            static auto data_count = (int (*)(sqlite3_stmt*))
                sqliteEntry("sqlite3_data_count");
            sqlite3_stmt* st = stmtFor(a.next());
            ret32(cpu, st && data_count ? static_cast<uint32_t>(data_count(st)) : 0);
            return true;
        }
        if (sym == "_sqlite3_clear_bindings") {
            static auto clear = (int (*)(sqlite3_stmt*))
                sqliteEntry("sqlite3_clear_bindings");
            sqlite3_stmt* st = stmtFor(a.next());
            ret32(cpu, st && clear ? static_cast<uint32_t>(clear(st)) : SQLITE_MISUSE);
            return true;
        }
        if (sym == "_sqlite3_bind_parameter_index") {
            static auto index = (int (*)(sqlite3_stmt*, const char*))
                sqliteEntry("sqlite3_bind_parameter_index");
            sqlite3_stmt* st = stmtFor(a.next());
            // The name is the guest's, and short: SQLite's own limit on a
            // parameter name is well under this, so the cap cannot truncate one
            // that would have matched.
            std::string name = guestText(memory, a.next(), 256);
            // Zero is SQLite's own answer for a name no parameter has, which is
            // also the honest answer for a statement that is not there.
            ret32(cpu, st && index ? static_cast<uint32_t>(index(st, name.c_str())) : 0);
            return true;
        }
        if (sym == "_sqlite3_next_stmt") {
            static auto next_stmt = (sqlite3_stmt* (*)(sqlite3*, sqlite3_stmt*))
                sqliteEntry("sqlite3_next_stmt");
            sqlite3* db = dbFor(a.next());
            uint32_t prev_h = a.next();
            sqlite3_stmt* prev = prev_h ? stmtFor(prev_h) : nullptr;
            // A handle that names no statement is not the same request as no
            // handle at all: SQLite reads a null second argument as "start at
            // the beginning", so passing one on for a stale handle would answer
            // the first statement where the guest asked for one after the last.
            if (!db || !next_stmt || (prev_h && !prev)) {
                ret32(cpu, 0);
                return true;
            }
            sqlite3_stmt* st = next_stmt(db, prev);
            uint32_t h = 0;
            for (size_t i = 0; i < sqlite_stmts_.size() && st; ++i) {
                if (sqlite_stmts_[i] == st) {
                    h = kSqliteStmtBase + static_cast<uint32_t>(i);
                    break;
                }
            }
            // The guest must get back the handle it already holds for this
            // statement, because that is what it will compare against and what
            // it will finalize with. A second handle onto the same statement
            // would leave one of them naming a finalized one.
            ret32(cpu, st ? (h ? h : keep(sqlite_stmts_, kSqliteStmtBase, st)) : 0);
            return true;
        }

        // ---- user-defined SQL functions
        //
        // The guest hands over a function pointer of its own and SQLite calls
        // it back while it is inside a step. What crosses in each direction is
        // handles: see sqliteScalarCall for the way in, and the accessors below
        // for what the guest can then ask of them. Every one of these is a
        // handle that is only worth anything inside the call it was made for,
        // so all of them answer nothing at all when the guest is holding a
        // stale one -- the same nothing an argument SQLite never gave it would
        // have been.
        if (sym == "_sqlite3_create_function") {
            static auto create = (int (*)(sqlite3*, const char*, int, int, void*,
                                          void (*)(sqlite3_context*, int, sqlite3_value**),
                                          void (*)(sqlite3_context*, int, sqlite3_value**),
                                          void (*)(sqlite3_context*)))
                sqliteEntry("sqlite3_create_function");
            sqlite3* db = dbFor(a.next());
            std::string name = guestText(memory, a.next(), 256);
            int n_arg = static_cast<int32_t>(a.next());
            int text_rep = static_cast<int32_t>(a.next());
            uint32_t app = a.next();
            uint32_t x_func = a.next(), x_step = a.next(), x_final = a.next();
            if (!db || !create) {
                ret32(cpu, SQLITE_MISUSE);
                return true;
            }
            // All three null deletes the function, and that is a request this
            // side can pass on unchanged: nothing has to be called back.
            if (!x_func && !x_step && !x_final) {
                ret32(cpu, static_cast<uint32_t>(
                               create(db, name.c_str(), n_arg, text_rep, nullptr,
                                      nullptr, nullptr, nullptr)));
                return true;
            }
            // A scalar is xFunc alone and an aggregate xStep and xFinal
            // together; anything else SQLite itself refuses with
            // SQLITE_MISUSE, and so does this. An aggregate keeps its running
            // total in the block sqlite3_aggregate_context hands out, which
            // is answered below out of the guest heap.
            const bool aggregate = !x_func && x_step && x_final;
            if (!aggregate && (!x_func || x_step || x_final)) {
                ret32(cpu, SQLITE_MISUSE);
                return true;
            }
            if (aggregate) {
                sqlite_guest_fns_.push_back({x_step, app, this, &objc, x_final});
                auto step = reinterpret_cast<void (*)(sqlite3_context*, int,
                                                      sqlite3_value**)>(
                    &LibcBridge::sqliteScalarCall);
                auto fin = reinterpret_cast<void (*)(sqlite3_context*)>(
                    &LibcBridge::sqliteFinalCall);
                const int rc = create(db, name.c_str(), n_arg, text_rep,
                                      &sqlite_guest_fns_.back(), nullptr, step, fin);
                if (rc != SQLITE_OK) sqlite_guest_fns_.pop_back();
                ret32(cpu, static_cast<uint32_t>(rc));
                return true;
            }
            sqlite_guest_fns_.push_back({x_func, app, this, &objc});
            // The trampoline is declared in terms of void* so that a header
            // shared with everything else does not have to include sqlite3.h.
            // Every parameter is a pointer on both spellings, so this is the
            // same function reached by the name SQLite calls it under.
            auto scalar = reinterpret_cast<void (*)(sqlite3_context*, int,
                                                    sqlite3_value**)>(
                &LibcBridge::sqliteScalarCall);
            const int rc = create(db, name.c_str(), n_arg, text_rep,
                                  &sqlite_guest_fns_.back(), scalar, nullptr, nullptr);
            // SQLite kept no reference to a registration it rejected, so the
            // struct made for it is of no use to anybody.
            if (rc != SQLITE_OK) sqlite_guest_fns_.pop_back();
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // The block an aggregate accumulates in, one per group: SQLite's own
        // cell for it holds nothing but the guest address of a block of the
        // size asked for, zeroed, which sqliteFinalCall gives back. Asked
        // with zero bytes before anything was allocated, the answer is null,
        // as SQLite's is.
        if (sym == "_sqlite3_aggregate_context") {
            static auto agg = (void* (*)(sqlite3_context*, int))
                sqliteEntry("sqlite3_aggregate_context");
            sqlite3_context* ctx = ctxFor(a.next());
            const int32_t want = static_cast<int32_t>(a.next());
            auto* cell = ctx && agg ? static_cast<uint32_t*>(agg(ctx, want > 0 ? 4 : 0))
                                    : nullptr;
            if (cell && !*cell && want > 0) {
                const uint32_t block = heap_.alloc(static_cast<uint32_t>(want));
                if (block) memset(memory.host(block), 0, static_cast<size_t>(want));
                *cell = block;
            }
            ret32(cpu, cell ? *cell : 0);
            return true;
        }
        if (sym == "_sqlite3_aggregate_count") {
            static auto count = (int (*)(sqlite3_context*))
                sqliteEntry("sqlite3_aggregate_count");
            sqlite3_context* ctx = ctxFor(a.next());
            ret32(cpu, ctx && count ? static_cast<uint32_t>(count(ctx)) : 0);
            return true;
        }
        if (sym == "_sqlite3_progress_handler") {
            static auto progress = (void (*)(sqlite3*, int, int (*)(void*), void*))
                sqliteEntry("sqlite3_progress_handler");
            sqlite3* db = dbFor(a.next());
            const int32_t every = static_cast<int32_t>(a.next());
            const uint32_t fn = a.next(), arg = a.next();
            if (!db || !progress) return true;
            if (!fn || every < 1) {
                progress(db, 0, nullptr, nullptr);
                return true;
            }
            // Kept for the session, as the busy handler's is.
            sqlite_guest_fns_.push_back({fn, arg, this, &objc});
            progress(db, every, &LibcBridge::sqliteProgressCall, &sqlite_guest_fns_.back());
            return true;
        }
        if (sym == "_sqlite3_transfer_bindings") {
            static auto transfer = (int (*)(sqlite3_stmt*, sqlite3_stmt*))
                sqliteEntry("sqlite3_transfer_bindings");
            sqlite3_stmt* from = stmtFor(a.next());
            sqlite3_stmt* to = stmtFor(a.next());
            ret32(cpu, from && to && transfer ? static_cast<uint32_t>(transfer(from, to))
                                              : SQLITE_MISUSE);
            return true;
        }
        if (sym == "_sqlite3_user_data") {
            static auto user_data = (void* (*)(sqlite3_context*))
                sqliteEntry("sqlite3_user_data");
            sqlite3_context* ctx = ctxFor(a.next());
            SqliteGuestFn* f =
                ctx && user_data ? static_cast<SqliteGuestFn*>(user_data(ctx)) : nullptr;
            // The guest's own word, given back exactly as it arrived. What
            // SQLite is holding is this side's struct, and the guest has never
            // seen it.
            ret32(cpu, f ? f->arg : 0);
            return true;
        }
        if (sym == "_sqlite3_busy_handler") {
            static auto busy = (int (*)(sqlite3*, int (*)(void*, int), void*))
                sqliteEntry("sqlite3_busy_handler");
            sqlite3* db = dbFor(a.next());
            uint32_t fn = a.next(), arg = a.next();
            if (!db || !busy) {
                ret32(cpu, SQLITE_MISUSE);
                return true;
            }
            if (!fn) {
                ret32(cpu, static_cast<uint32_t>(busy(db, nullptr, nullptr)));
                return true;
            }
            // Kept for the session rather than until the next registration:
            // SQLite is holding this pointer and gives no notice of having let
            // go of it, and a handler is registered once or twice at most.
            sqlite_guest_fns_.push_back({fn, arg, this, &objc});
            const int rc = busy(db, &LibcBridge::sqliteBusyCall,
                                &sqlite_guest_fns_.back());
            if (rc != SQLITE_OK) sqlite_guest_fns_.pop_back();
            ret32(cpu, static_cast<uint32_t>(rc));
            return true;
        }
        // The three hooks SQLite calls as a transaction ends or a row changes:
        // guest code, entered on the thread running the guest's own statement.
        // Each registration answers the word the previous one on the same
        // connection was given -- the guest's word, which is what it handed
        // over, and not this side's record of it. A guest registers one at
        // launch and stops there when nothing answers.
        if (sym == "_sqlite3_commit_hook" || sym == "_sqlite3_rollback_hook" ||
            sym == "_sqlite3_update_hook") {
            static auto set_commit = (void* (*)(sqlite3*, int (*)(void*), void*))
                sqliteEntry("sqlite3_commit_hook");
            static auto set_rollback = (void* (*)(sqlite3*, void (*)(void*), void*))
                sqliteEntry("sqlite3_rollback_hook");
            static auto set_update =
                (void* (*)(sqlite3*, void (*)(void*, int, const char*, const char*, sqlite3_int64),
                           void*))sqliteEntry("sqlite3_update_hook");
            sqlite3* db = dbFor(a.next());
            const uint32_t fn = a.next(), arg = a.next();
            const int kind = sym == "_sqlite3_commit_hook" ? 0
                             : sym == "_sqlite3_rollback_hook" ? 1 : 2;
            if (!db) { ret32(cpu, 0); return true; }
            uint32_t& had = sqlite_hook_args_[{static_cast<const void*>(db), kind}];
            const uint32_t previous = had;
            // Kept for the session, as the busy handler's is: SQLite gives no
            // notice of having let go of the pointer.
            SqliteGuestFn* f = nullptr;
            if (fn) {
                sqlite_guest_fns_.push_back({fn, arg, this, &objc});
                f = &sqlite_guest_fns_.back();
            }
            had = fn ? arg : 0;
            if (kind == 0 && set_commit) {
                set_commit(db, f ? &LibcBridge::sqliteCommitCall : nullptr, f);
            } else if (kind == 1 && set_rollback) {
                set_rollback(db, f ? &LibcBridge::sqliteRollbackCall : nullptr, f);
            } else if (kind == 2 && set_update) {
                set_update(db, f ? &LibcBridge::sqliteUpdateCall : nullptr, f);
            }
            ret32(cpu, previous);
            return true;
        }
        if (sym == "_sqlite3_soft_heap_limit") {
            // The 32-bit spelling of the setting below, and the same answer:
            // a process-wide limit the guest is not the only user of, left
            // alone. It returns nothing.
            a.next();
            return true;
        }

        // What one argument of a user-defined function holds. The pointer forms
        // are copied into a cell of the value's own, which lives as long as the
        // handle does -- that is, until the call it belongs to returns, which is
        // exactly how long SQLite promises the real pointer is worth anything.
        if (sym.compare(0, 15, "_sqlite3_value_") == 0) {
            static auto val_blob = (const void* (*)(sqlite3_value*))
                sqliteEntry("sqlite3_value_blob");
            static auto val_bytes = (int (*)(sqlite3_value*))
                sqliteEntry("sqlite3_value_bytes");
            static auto val_double = (double (*)(sqlite3_value*))
                sqliteEntry("sqlite3_value_double");
            static auto val_int = (int (*)(sqlite3_value*))
                sqliteEntry("sqlite3_value_int");
            static auto val_int64 = (sqlite3_int64 (*)(sqlite3_value*))
                sqliteEntry("sqlite3_value_int64");
            static auto val_text = (const unsigned char* (*)(sqlite3_value*))
                sqliteEntry("sqlite3_value_text");
            static auto val_type = (int (*)(sqlite3_value*))
                sqliteEntry("sqlite3_value_type");
            uint32_t h = a.next();
            sqlite3_value* v = valueFor(h);
            if (!v) {
                // Answered the way SQLite answers a value that holds nothing,
                // which is what a handle from a call that has ended names.
                if (sym == "_sqlite3_value_double") retd(cpu, 0.0);
                else if (sym == "_sqlite3_value_int64") ret64(cpu, 0);
                else if (sym == "_sqlite3_value_type") ret32(cpu, SQLITE_NULL);
                else ret32(cpu, 0);
                return true;
            }
            if (sym == "_sqlite3_value_type") {
                ret32(cpu, val_type ? static_cast<uint32_t>(val_type(v)) : SQLITE_NULL);
            } else if (sym == "_sqlite3_value_int") {
                ret32(cpu, val_int ? static_cast<uint32_t>(val_int(v)) : 0);
            } else if (sym == "_sqlite3_value_int64") {
                ret64(cpu, val_int64 ? static_cast<uint64_t>(val_int64(v)) : 0);
            } else if (sym == "_sqlite3_value_double") {
                retd(cpu, val_double ? val_double(v) : 0.0);
            } else if (sym == "_sqlite3_value_bytes") {
                ret32(cpu, val_bytes ? static_cast<uint32_t>(val_bytes(v)) : 0);
            } else if (sym == "_sqlite3_value_text") {
                // The length is asked for after the pointer, as it must be:
                // sqlite3_value_text may convert the value, and it is the
                // converted length sqlite3_value_bytes then reports.
                const unsigned char* p = val_text ? val_text(v) : nullptr;
                int n = p && val_bytes ? val_bytes(v) : 0;
                ret32(cpu, p ? cell(cellKey(h, 0), p, n < 0 ? 0 : static_cast<size_t>(n))
                             : 0);
            } else if (sym == "_sqlite3_value_blob") {
                const void* p = val_blob ? val_blob(v) : nullptr;
                int n = p && val_bytes ? val_bytes(v) : 0;
                ret32(cpu, p ? cell(cellKey(h, 1), p, n < 0 ? 0 : static_cast<size_t>(n))
                             : 0);
            } else {
                return false;
            }
            return true;
        }

        // What a user-defined function answers with. Every one of these returns
        // nothing, so a handle that names no live context is simply a call that
        // does not happen -- and the query then sees the NULL an unset result
        // means, which is what SQLite would have given it anyway.
        if (sym.compare(0, 16, "_sqlite3_result_") == 0) {
            uint32_t ctx_h = a.next();
            sqlite3_context* ctx = ctxFor(ctx_h);
            if (sym == "_sqlite3_result_int") {
                static auto f = (void (*)(sqlite3_context*, int))
                    sqliteEntry("sqlite3_result_int");
                int v = static_cast<int32_t>(a.next());
                if (ctx && f) f(ctx, v);
                return true;
            }
            if (sym == "_sqlite3_result_int64") {
                static auto f = (void (*)(sqlite3_context*, sqlite3_int64))
                    sqliteEntry("sqlite3_result_int64");
                sqlite3_int64 v = static_cast<sqlite3_int64>(a.next64());
                if (ctx && f) f(ctx, v);
                return true;
            }
            if (sym == "_sqlite3_result_double") {
                static auto f = (void (*)(sqlite3_context*, double))
                    sqliteEntry("sqlite3_result_double");
                double v = a.nextd();
                if (ctx && f) f(ctx, v);
                return true;
            }
            if (sym == "_sqlite3_result_null") {
                static auto f = (void (*)(sqlite3_context*))
                    sqliteEntry("sqlite3_result_null");
                if (ctx && f) f(ctx);
                return true;
            }
            if (sym == "_sqlite3_result_error_code") {
                static auto f = (void (*)(sqlite3_context*, int))
                    sqliteEntry("sqlite3_result_error_code");
                int code = static_cast<int32_t>(a.next());
                if (ctx && f) f(ctx, code);
                return true;
            }
            if (sym == "_sqlite3_result_error_nomem") {
                static auto f = (void (*)(sqlite3_context*))
                    sqliteEntry("sqlite3_result_error_nomem");
                if (ctx && f) f(ctx);
                return true;
            }
            if (sym == "_sqlite3_result_error_toobig") {
                static auto f = (void (*)(sqlite3_context*))
                    sqliteEntry("sqlite3_result_error_toobig");
                if (ctx && f) f(ctx);
                return true;
            }
            if (sym == "_sqlite3_result_error") {
                static auto f = (void (*)(sqlite3_context*, const char*, int))
                    sqliteEntry("sqlite3_result_error");
                uint32_t text_g = a.next();
                int32_t n = static_cast<int32_t>(a.next());
                std::string msg;
                if (n < 0) {
                    msg = guestText(memory, text_g, kSqlMax);
                } else if (n > 0) {
                    if (!range(text_g, static_cast<uint32_t>(n)))
                        return bail(sym.c_str());
                    msg.assign(reinterpret_cast<const char*>(memory.host(text_g)),
                               static_cast<size_t>(n));
                }
                // Copied out before SQLite is shown it, and handed over with
                // its own length: SQLite takes its own copy of an error
                // message, so nothing here has to outlive this call.
                if (ctx && f) f(ctx, msg.c_str(), static_cast<int>(msg.size()));
                return true;
            }
            if (sym == "_sqlite3_result_text" || sym == "_sqlite3_result_blob") {
                static auto text_fn =
                    (void (*)(sqlite3_context*, const char*, int, void (*)(void*)))
                        sqliteEntry("sqlite3_result_text");
                static auto blob_fn =
                    (void (*)(sqlite3_context*, const void*, int, void (*)(void*)))
                        sqliteEntry("sqlite3_result_blob");
                static auto null_fn = (void (*)(sqlite3_context*))
                    sqliteEntry("sqlite3_result_null");
                uint32_t data_g = a.next();
                int32_t n = static_cast<int32_t>(a.next());
                // Whatever the guest asked to have done with its buffer
                // afterwards is beside the point for the reason bind_text
                // gives: what SQLite is shown is this side's copy, so it is
                // told to take its own and the guest's buffer is never touched
                // again.
                a.next();
                std::string bytes;
                if (data_g) {
                    if (n < 0 && sym == "_sqlite3_result_text") {
                        bytes = guestText(memory, data_g, kSqlMax);
                    } else {
                        uint32_t len = n > 0 ? static_cast<uint32_t>(n) : 0;
                        if (!range(data_g, len)) return bail(sym.c_str());
                        bytes.assign(reinterpret_cast<const char*>(memory.host(data_g)),
                                     len);
                    }
                }
                if (!ctx) return true;
                if (!data_g) {
                    if (null_fn) null_fn(ctx);  // a null pointer is a NULL result
                } else if (sym == "_sqlite3_result_text") {
                    if (text_fn)
                        text_fn(ctx, bytes.data(), static_cast<int>(bytes.size()),
                                SQLITE_TRANSIENT);
                } else if (blob_fn) {
                    blob_fn(ctx, bytes.data(), static_cast<int>(bytes.size()),
                            SQLITE_TRANSIENT);
                }
                return true;
            }
            return false;
        }
    }
    }  // and on into case 308
