// Part of core/src/bridge/objc_bridge.mm: Web SQL, answered with SQLite from inside the page.
// Web SQL. See objc_bridge.h for the shape; what follows is the two halves.
//
// UIWebView answered window.openDatabase from WebKitLegacy, and an HTML5 app
// of 2010 kept everything it remembered there -- the page it is on, say. WebKit
// has since taken the API out altogether, so in the WKWebView the stand-in is
// built on the name is undefined, and such an app's first line about its
// database throws: its script stops before it schedules the page after the
// title, and the title stays up for good.
//
// The script is the API, written to the specification and to WebKit's reading
// of it where the two part: insertId throws when nothing was inserted, and an
// error callback that returns nothing, null, 0 or an empty string carries on as
// one that returns false does (an iPhone 5 of iOS 9; tools/devprobe, fw_web_sql).
// A page makes its tables from the error callback of its first read and returns
// nothing; rolled back, they were never there. It asks this
// side through prompt(), which a WKWebView hands to its UI delegate and which
// blocks the page until the delegate answers -- the one channel from a page to
// its app that answers synchronously, which openDatabase needs: it returns the
// database, with its version, or throws, before the next line runs.
//
// Each transaction runs to its end inside one task -- BEGIN, the callback, the
// statements and the callbacks they queue, COMMIT -- with the success or
// error callback queued after it. The specification lets a statement's
// callback run in a later task; running it in the same one is a reading no
// page can tell from the other, and it means no two transactions of one page
// ever interleave on the one connection a file has here.
namespace ios32 {
namespace {

struct WebSqlLib {
    decltype(&::sqlite3_open_v2) open_v2 = nullptr;
    decltype(&::sqlite3_close) close = nullptr;
    decltype(&::sqlite3_prepare_v2) prepare_v2 = nullptr;
    decltype(&::sqlite3_finalize) finalize = nullptr;
    decltype(&::sqlite3_step) step = nullptr;
    decltype(&::sqlite3_bind_double) bind_double = nullptr;
    decltype(&::sqlite3_bind_text) bind_text = nullptr;
    decltype(&::sqlite3_bind_null) bind_null = nullptr;
    decltype(&::sqlite3_bind_parameter_count) bind_parameter_count = nullptr;
    decltype(&::sqlite3_column_count) column_count = nullptr;
    decltype(&::sqlite3_column_name) column_name = nullptr;
    decltype(&::sqlite3_column_type) column_type = nullptr;
    decltype(&::sqlite3_column_int64) column_int64 = nullptr;
    decltype(&::sqlite3_column_double) column_double = nullptr;
    decltype(&::sqlite3_column_text) column_text = nullptr;
    decltype(&::sqlite3_column_bytes) column_bytes = nullptr;
    decltype(&::sqlite3_changes) changes = nullptr;
    decltype(&::sqlite3_total_changes) total_changes = nullptr;
    decltype(&::sqlite3_last_insert_rowid) last_insert_rowid = nullptr;
    decltype(&::sqlite3_errmsg) errmsg = nullptr;
    decltype(&::sqlite3_stmt_readonly) stmt_readonly = nullptr;
    decltype(&::sqlite3_get_autocommit) get_autocommit = nullptr;
    decltype(&::sqlite3_exec) exec = nullptr;
    decltype(&::sqlite3_busy_timeout) busy_timeout = nullptr;
    bool ok = false;
};

// The host's SQLite, opened rather than linked for the reason the guest's is
// (see sqliteEntry in libc_bridge.mm): an app that never shows a database
// page should not pay for the library.
const WebSqlLib& webSqlLib() {
    static const WebSqlLib lib = [] {
        WebSqlLib l;
        void* h = dlopen("libsqlite3.dylib", RTLD_LAZY);
        if (!h) h = dlopen("/usr/lib/libsqlite3.dylib", RTLD_LAZY);
        bool all = h != nullptr;
        auto load = [&](auto& slot, const char* name) {
            slot = h ? reinterpret_cast<std::remove_reference_t<decltype(slot)>>(dlsym(h, name))
                     : nullptr;
            all = all && slot;
        };
        load(l.open_v2, "sqlite3_open_v2");
        load(l.close, "sqlite3_close");
        load(l.prepare_v2, "sqlite3_prepare_v2");
        load(l.finalize, "sqlite3_finalize");
        load(l.step, "sqlite3_step");
        load(l.bind_double, "sqlite3_bind_double");
        load(l.bind_text, "sqlite3_bind_text");
        load(l.bind_null, "sqlite3_bind_null");
        load(l.bind_parameter_count, "sqlite3_bind_parameter_count");
        load(l.column_count, "sqlite3_column_count");
        load(l.column_name, "sqlite3_column_name");
        load(l.column_type, "sqlite3_column_type");
        load(l.column_int64, "sqlite3_column_int64");
        load(l.column_double, "sqlite3_column_double");
        load(l.column_text, "sqlite3_column_text");
        load(l.column_bytes, "sqlite3_column_bytes");
        load(l.changes, "sqlite3_changes");
        load(l.total_changes, "sqlite3_total_changes");
        load(l.last_insert_rowid, "sqlite3_last_insert_rowid");
        load(l.errmsg, "sqlite3_errmsg");
        load(l.stmt_readonly, "sqlite3_stmt_readonly");
        load(l.get_autocommit, "sqlite3_get_autocommit");
        load(l.exec, "sqlite3_exec");
        load(l.busy_timeout, "sqlite3_busy_timeout");
        l.ok = all;
        if (!all) NSLog(@"ios32: web SQL has no SQLite to run on: %s", dlerror() ?: "?");
        return l;
    }();
    return lib;
}

struct WebSqlFile {
    std::string path;
    sqlite3* db = nullptr;
};

std::mutex g_websql_mu;
std::string g_websql_dir;
// Index + 1 is the handle the page holds. A file is opened once however many
// times a page names it, so that every Database object for it shares the one
// connection and sees what the others committed.
std::vector<WebSqlFile> g_websql_files;

// The table and key WebKit kept a database's version under, so that a file
// brought over from a phone reads with the version it had there.
constexpr const char* kWebSqlInfo =
    "CREATE TABLE IF NOT EXISTS __WebKitDatabaseInfoTable__ (key TEXT NOT NULL ON "
    "CONFLICT FAIL UNIQUE ON CONFLICT REPLACE,value TEXT NOT NULL ON CONFLICT FAIL);";

// A name made safe to be one component of a path, reversibly: everything but
// letters, digits, '.', '_' and '-' as %XX. An empty one is "_".
std::string webSqlComponent(const std::string& s) {
    if (s.empty()) return "_";
    std::string out;
    for (unsigned char c : s) {
        if (isalnum(c) || c == '.' || c == '_' || c == '-') {
            out += static_cast<char>(c);
        } else {
            char hex[4];
            snprintf(hex, sizeof hex, "%%%02X", c);
            out += hex;
        }
    }
    return out;
}

NSDictionary* webSqlError(int code, NSString* message) {
    return @{@"error" : @{@"code" : @(code), @"message" : message ?: @""}};
}

NSString* webSqlText(const unsigned char* p, int n) {
    if (!p) return @"";
    NSString* s = [[[NSString alloc] initWithBytes:p length:(NSUInteger)n
                                          encoding:NSUTF8StringEncoding] autorelease];
    if (!s)
        s = [[[NSString alloc] initWithBytes:p length:(NSUInteger)n
                                    encoding:NSISOLatin1StringEncoding] autorelease];
    return s ?: @"";
}

// The version row, or nil if the file has none.
NSString* webSqlReadVersion(const WebSqlLib& q, sqlite3* db) {
    sqlite3_stmt* st = nullptr;
    if (q.prepare_v2(db,
                     "SELECT value FROM __WebKitDatabaseInfoTable__ WHERE key = "
                     "'WebKitDatabaseVersionKey';",
                     -1, &st, nullptr) != SQLITE_OK)
        return nil;
    NSString* v = nil;
    if (q.step(st) == SQLITE_ROW) v = webSqlText(q.column_text(st, 0), q.column_bytes(st, 0));
    q.finalize(st);
    return v;
}

bool webSqlWriteVersion(const WebSqlLib& q, sqlite3* db, const std::string& version) {
    sqlite3_stmt* st = nullptr;
    if (q.prepare_v2(db,
                     "INSERT INTO __WebKitDatabaseInfoTable__ (key, value) VALUES "
                     "('WebKitDatabaseVersionKey', ?);",
                     -1, &st, nullptr) != SQLITE_OK)
        return false;
    q.bind_text(st, 1, version.c_str(), -1, SQLITE_TRANSIENT);
    const bool ok = q.step(st) == SQLITE_DONE;
    q.finalize(st);
    return ok;
}

NSString* webSqlString(id v) {
    return [v isKindOfClass:NSString.class] ? v : v ? [v description] : @"";
}

NSDictionary* webSqlOpen(const WebSqlLib& q, const std::string& origin, NSDictionary* req) {
    const std::string name = webSqlString(req[@"name"]).UTF8String ?: "";
    const std::string want = webSqlString(req[@"version"]).UTF8String ?: "";
    const bool has_callback = [req[@"callback"] isKindOfClass:NSNumber.class] &&
                              [req[@"callback"] boolValue];
    std::string dir = g_websql_dir;
    if (dir.empty()) {
        // No guest container (the macOS harness, or one that could not be
        // made): the session's own temporary directory, which is what a page
        // with nowhere to keep things would get anyway -- a database that
        // lasts as long as the run.
        dir = std::string(NSTemporaryDirectory().fileSystemRepresentation) + "/ios32-websql";
    }
    dir += "/" + webSqlComponent(origin);
    const std::string path = dir + "/" + webSqlComponent(name) + ".db";

    int64_t id = 0;
    for (size_t i = 0; i < g_websql_files.size(); ++i)
        if (g_websql_files[i].db && g_websql_files[i].path == path) id = (int64_t)i + 1;
    bool created = false;
    sqlite3* db = nullptr;
    if (id) {
        db = g_websql_files[id - 1].db;
    } else {
        [NSFileManager.defaultManager createDirectoryAtPath:@(dir.c_str())
                                withIntermediateDirectories:YES
                                                 attributes:nil
                                                      error:nil];
        struct stat st;
        created = ::stat(path.c_str(), &st) != 0;
        if (q.open_v2(path.c_str(), &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE,
                      nullptr) != SQLITE_OK) {
            NSString* why = db ? @(q.errmsg(db)) : @"out of memory";
            if (db) q.close(db);
            return webSqlError(18, [NSString stringWithFormat:@"unable to open database, %@", why]);
        }
        q.busy_timeout(db, 2000);
        q.exec(db, kWebSqlInfo, nullptr, nullptr, nullptr);
    }
    NSString* had = webSqlReadVersion(q, db);
    // A new file -- or one a page made before it ever named a version. With a
    // creation callback the version starts empty, for the callback to set
    // with changeVersion, and is not held against the one asked for: that is
    // the specification's rule, WebKit's (setVersionInNewDatabase is "no
    // callback"), and the reason the callback exists.
    const bool fresh = !had;
    if (fresh) {
        const std::string start = has_callback ? std::string() : want;
        webSqlWriteVersion(q, db, start);
        had = @(start.c_str());
    }
    if (!(fresh && has_callback) && !want.empty() && ![had isEqualToString:@(want.c_str())]) {
        if (!id) q.close(db);
        return webSqlError(
            11, [NSString stringWithFormat:@"unable to open database, version mismatch, '%@' "
                                           @"does not match the currentVersion of '%@'",
                                           @(want.c_str()), had]);
    }
    if (!id) {
        g_websql_files.push_back({path, db});
        id = (int64_t)g_websql_files.size();
        NSLog(@"ios32: web SQL: '%@' %s at %@, version '%@'", @(name.c_str()),
              created ? "made" : "opened", @(path.c_str()), had);
    }
    return @{@"db" : @(id), @"version" : had, @"created" : @(fresh)};
}

NSDictionary* webSqlExec(const WebSqlLib& q, sqlite3* db, NSDictionary* req) {
    NSString* sql = webSqlString(req[@"sql"]);
    NSArray* args = [req[@"args"] isKindOfClass:NSArray.class] ? req[@"args"] : @[];
    const bool readonly = [req[@"readonly"] isKindOfClass:NSNumber.class] &&
                          [req[@"readonly"] boolValue];
    auto failed = [&](int code, NSString* what, int rc) {
        return webSqlError(code, [NSString stringWithFormat:@"%@ (%d %s)", what, rc,
                                                            q.errmsg(db)]);
    };
    sqlite3_stmt* st = nullptr;
    const char* tail = nullptr;
    int rc = q.prepare_v2(db, sql.UTF8String ?: "", -1, &st, &tail);
    if (rc != SQLITE_OK) return failed(5, @"could not prepare statement", rc);
    // One statement to a call, as WebKit allowed: what follows the first may
    // only be space and semicolons.
    for (const char* p = tail; p && *p; ++p) {
        if (!isspace((unsigned char)*p) && *p != ';') {
            q.finalize(st);
            return webSqlError(5, @"could not prepare statement (1 not an error)");
        }
    }
    if (!st) {
        // Nothing but space: a statement that does nothing.
        return @{@"cols" : @[], @"rows" : @[], @"changes" : @0};
    }
    if (readonly && !q.stmt_readonly(st)) {
        q.finalize(st);
        return webSqlError(5, @"could not prepare statement (23 not authorized)");
    }
    if (q.bind_parameter_count(st) != (int)args.count) {
        q.finalize(st);
        return webSqlError(5, @"number of '?'s in statement string does not match argument count");
    }
    for (NSUInteger i = 0; i < args.count; ++i) {
        id v = args[i];
        const int at = (int)i + 1;
        if ([v isKindOfClass:NSNumber.class]) {
            rc = q.bind_double(st, at, [v doubleValue]);
        } else if ([v isKindOfClass:NSNull.class]) {
            rc = q.bind_null(st, at);
        } else {
            rc = q.bind_text(st, at, webSqlString(v).UTF8String ?: "", -1, SQLITE_TRANSIENT);
        }
        if (rc != SQLITE_OK) {
            q.finalize(st);
            return failed(1, @"could not bind value", rc);
        }
    }
    const int ncol = q.column_count(st);
    NSMutableArray* cols = [NSMutableArray arrayWithCapacity:(NSUInteger)ncol];
    for (int c = 0; c < ncol; ++c) {
        const char* name = q.column_name(st, c);
        [cols addObject:webSqlText(reinterpret_cast<const unsigned char*>(name ?: ""),
                                   name ? (int)strlen(name) : 0)];
    }
    NSMutableArray* rows = [NSMutableArray array];
    const int before = q.total_changes(db);
    while ((rc = q.step(st)) == SQLITE_ROW) {
        NSMutableArray* row = [NSMutableArray arrayWithCapacity:(NSUInteger)ncol];
        for (int c = 0; c < ncol; ++c) {
            switch (q.column_type(st, c)) {
                case SQLITE_INTEGER: [row addObject:@(q.column_int64(st, c))]; break;
                case SQLITE_FLOAT: {
                    const double d = q.column_double(st, c);
                    [row addObject:std::isfinite(d) ? (id)@(d) : (id)NSNull.null];
                    break;
                }
                case SQLITE_NULL: [row addObject:NSNull.null]; break;
                // Text, and a blob read as text: WebKit's values had no third
                // kind.
                default:
                    [row addObject:webSqlText(q.column_text(st, c), q.column_bytes(st, c))];
                    break;
            }
        }
        [rows addObject:row];
    }
    const bool wrote = !q.stmt_readonly(st);
    q.finalize(st);
    if (rc != SQLITE_DONE) {
        if ((rc & 0xff) == SQLITE_FULL)
            return failed(4, @"there was not enough remaining storage space", rc);
        if ((rc & 0xff) == SQLITE_CONSTRAINT)
            return failed(6, @"could not execute statement due to a constraint failure", rc);
        return failed(1, @"could not execute statement", rc);
    }
    const int changes = wrote && q.total_changes(db) != before ? q.changes(db) : 0;
    NSMutableDictionary* out = [NSMutableDictionary
        dictionaryWithDictionary:@{@"cols" : cols, @"rows" : rows, @"changes" : @(changes)}];
    // insertId only for a statement that inserted something; reading it
    // otherwise throws, in the script.
    NSString* verb = [[sql stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]
        uppercaseString];
    if (changes > 0 && ([verb hasPrefix:@"INSERT"] || [verb hasPrefix:@"REPLACE"]))
        out[@"insertId"] = @(q.last_insert_rowid(db));
    return out;
}

NSDictionary* webSqlRun(const WebSqlLib& q, const std::string& origin, NSDictionary* req) {
    NSString* op = webSqlString(req[@"op"]);
    if ([op isEqualToString:@"open"]) return webSqlOpen(q, origin, req);
    // Numbers and flags are read only from what is a number: a request is a
    // page's to write, and NSNull answers neither.
    auto number = [&](NSString* key) -> NSNumber* {
        id v = req[key];
        return [v isKindOfClass:NSNumber.class] ? v : nil;
    };
    const int64_t id = number(@"db").longLongValue;
    if (id <= 0 || id > (int64_t)g_websql_files.size() || !g_websql_files[id - 1].db)
        return webSqlError(1, @"the database is closed");
    sqlite3* db = g_websql_files[id - 1].db;
    auto run = [&](const char* sql, NSString* what) -> NSDictionary* {
        const int rc = q.exec(db, sql, nullptr, nullptr, nullptr);
        if (rc == SQLITE_OK) return @{};
        return webSqlError(1, [NSString stringWithFormat:@"%@ (%d %s)", what, rc, q.errmsg(db)]);
    };
    if ([op isEqualToString:@"begin"]) {
        // A transaction still open here is one a page began and never ended
        // -- it went away mid-way, since a page's transaction runs inside one
        // of its tasks. Rolled back rather than nested.
        if (!q.get_autocommit(db)) {
            NSLog(@"ios32: web SQL: a transaction left open is rolled back");
            run("ROLLBACK;", @"unable to roll back");
        }
        return run("BEGIN;", @"unable to begin transaction");
    }
    if ([op isEqualToString:@"commit"]) return run("COMMIT;", @"unable to commit transaction");
    if ([op isEqualToString:@"rollback"]) {
        if (q.get_autocommit(db)) return @{};
        return run("ROLLBACK;", @"unable to roll back transaction");
    }
    if ([op isEqualToString:@"exec"]) return webSqlExec(q, db, req);
    if ([op isEqualToString:@"version"]) return @{@"version" : webSqlReadVersion(q, db) ?: @""};
    if ([op isEqualToString:@"setversion"]) {
        return webSqlWriteVersion(q, db, webSqlString(req[@"version"]).UTF8String ?: "")
                   ? @{}
                   : webSqlError(0, @"unable to set new version in database");
    }
    return webSqlError(0, [NSString stringWithFormat:@"no such request: %@", op]);
}

}  // namespace

void setWebSqlDirectory(const std::string& dir) {
    std::lock_guard<std::mutex> hold(g_websql_mu);
    if (!g_websql_files.empty()) {
        const WebSqlLib& q = webSqlLib();
        for (WebSqlFile& f : g_websql_files)
            if (f.db && q.ok) q.close(f.db);
        g_websql_files.clear();
    }
    g_websql_dir = dir;
}

std::string webSqlAnswer(const std::string& origin, const std::string& request) {
    @autoreleasepool {
        NSDictionary* answer = nil;
        const WebSqlLib& q = webSqlLib();
        NSData* in = [NSData dataWithBytes:request.data() length:request.size()];
        id req = [NSJSONSerialization JSONObjectWithData:in options:0 error:nil];
        if (!q.ok) {
            answer = webSqlError(0, @"there is no SQLite on this host");
        } else if (![req isKindOfClass:NSDictionary.class]) {
            answer = webSqlError(0, @"the request is not an object");
        } else {
            std::lock_guard<std::mutex> hold(g_websql_mu);
            answer = webSqlRun(q, origin, req);
        }
        NSData* out = [NSJSONSerialization dataWithJSONObject:answer options:0 error:nil];
        if (!out) return "{\"error\":{\"code\":0,\"message\":\"the answer could not be written\"}}";
        return std::string(static_cast<const char*>(out.bytes), out.length);
    }
}

std::string webSqlScript() {
    return R"WEBSQL((function () {
  'use strict';
  if (typeof window === 'undefined' || window.openDatabase) return;
  var TOKEN = '\u0001ios32-websql\u0001';
  var ask = function (req) {
    var out = null;
    try { out = window.prompt(TOKEN + JSON.stringify(req), ''); } catch (e) {}
    if (typeof out !== 'string') return { error: { code: 0, message: 'the host did not answer' } };
    try { return JSON.parse(out); } catch (e) { return { error: { code: 0, message: 'the host answered nonsense' } }; }
  };
  var later = function (f) { setTimeout(f, 0); };
  var domError = function (message, name, code) {
    try { return new DOMException(message, name); } catch (e) {
      var x = new Error(message); x.name = name; x.code = code; return x;
    }
  };
  // A callback is a function or an object with handleEvent, as WebIDL has it.
  var callable = function (f) {
    if (typeof f === 'function') return f;
    if (f && typeof f.handleEvent === 'function') return function () { return f.handleEvent.apply(f, arguments); };
    return null;
  };
  // An exception a callback throws is reported as an uncaught one, after the
  // fact, and fails the step that called it.
  var invoke = function (f, args) {
    try { return { ok: true, value: f.apply(null, args) }; }
    catch (e) { later(function () { throw e; }); return { ok: false }; }
  };
  var fire = function (f, args) { if (f) later(function () { invoke(f, args); }); };

  function SQLError(code, message) { this.code = code; this.message = message; }
  var names = ['UNKNOWN_ERR', 'DATABASE_ERR', 'VERSION_ERR', 'TOO_LARGE_ERR', 'QUOTA_ERR', 'SYNTAX_ERR', 'CONSTRAINT_ERR', 'TIMEOUT_ERR'];
  for (var n = 0; n < names.length; ++n) SQLError[names[n]] = SQLError.prototype[names[n]] = n;
  var sqlError = function (e) { return new SQLError(e.code | 0, String(e.message)); };

  function SQLResultSetRowList(rows) { this._rows = rows; this.length = rows.length; }
  SQLResultSetRowList.prototype.item = function (index) {
    if (index >>> 0 < this._rows.length) return this._rows[index >>> 0];
    throw domError('Index or size was negative, or greater than the allowed value.', 'IndexSizeError', 1);
  };
  function SQLResultSet(r) {
    var cols = r.cols || [], raw = r.rows || [], rows = [];
    for (var i = 0; i < raw.length; ++i) {
      var row = {};
      for (var j = 0; j < cols.length; ++j) row[cols[j]] = raw[i][j];
      rows.push(row);
    }
    var insertId = r.insertId;
    this.rows = new SQLResultSetRowList(rows);
    this.rowsAffected = r.changes | 0;
    Object.defineProperty(this, 'insertId', { enumerable: true, get: function () {
      if (typeof insertId !== 'number') throw domError("The query didn't result in any rows being added.", 'InvalidAccessError', 15);
      return insertId;
    } });
  }

  function SQLTransaction() { this._queue = []; this._open = true; }
  SQLTransaction.prototype.executeSql = function (sql, args, ok, fail) {
    if (arguments.length < 1) throw new TypeError('Not enough arguments');
    if (!this._open) throw domError('SQL execution is disallowed.', 'InvalidStateError', 11);
    var values = [];
    if (args !== undefined && args !== null) {
      for (var i = 0; i < args.length; ++i) {
        var v = args[i];
        values.push(v === null || v === undefined ? null
                    : typeof v === 'number' ? v
                    : String(v));
      }
    }
    this._queue.push({ sql: String(sql), args: values, ok: callable(ok), fail: callable(fail) });
  };

  var run = function (db, t) {
    var tx = new SQLTransaction();
    var failure = null;
    var begun = ask({ op: 'begin', db: db._id });
    if (begun.error) failure = sqlError(begun.error);
    if (!failure && t.change) {
      var now = ask({ op: 'version', db: db._id });
      if (now.error) failure = sqlError(now.error);
      else if (now.version !== t.change.from)
        failure = new SQLError(2, 'current version of the database and `oldVersion` argument do not match');
    }
    if (!failure && t.cb && !invoke(t.cb, [tx]).ok)
      failure = new SQLError(0, 'the SQLTransactionCallback was null or threw an exception');
    while (!failure && tx._queue.length) {
      var s = tx._queue.shift();
      var r = ask({ op: 'exec', db: db._id, sql: s.sql, args: s.args, readonly: !!t.readonly });
      if (r.error) {
        var e = sqlError(r.error);
        if (!s.fail) { failure = e; break; }
        var said = invoke(s.fail, [tx, e]);
        if (!said.ok || said.value)
          failure = new SQLError(0, 'the statement callback raised an exception or statement error callback did not return false');
      } else if (s.ok && !invoke(s.ok, [tx, new SQLResultSet(r)]).ok) {
        failure = new SQLError(0, 'the statement callback raised an exception or statement error callback did not return false');
      }
    }
    if (!failure && t.change) {
      var set = ask({ op: 'setversion', db: db._id, version: t.change.to });
      if (set.error) failure = sqlError(set.error);
    }
    if (!failure) {
      var done = ask({ op: 'commit', db: db._id });
      if (done.error) failure = sqlError(done.error);
    }
    tx._open = false;
    if (failure) {
      ask({ op: 'rollback', db: db._id });
      fire(t.fail, [failure]);
      return;
    }
    if (t.change) db._version = t.change.to;
    fire(t.ok, []);
  };
  var drain = function (db) {
    var t = db._pending.shift();
    if (!t) { db._running = false; return; }
    run(db, t);
    later(function () { drain(db); });
  };
  var queue = function (db, t) {
    db._pending.push(t);
    // After what the page's own script has set for the same moment: a device went to a
    // thread for its databases and back first.
    if (!db._running) { db._running = true; later(function () { later(function () { drain(db); }); }); }
  };

  function Database(id, version) { this._id = id; this._version = version; this._pending = []; this._running = false; }
  Object.defineProperty(Database.prototype, 'version', { get: function () { return this._version; } });
  Database.prototype.transaction = function (cb, fail, ok) {
    var f = callable(cb);
    if (!f) throw new TypeError('Argument 1 (\'callback\') to Database.transaction must be a function');
    queue(this, { cb: f, fail: callable(fail), ok: callable(ok) });
  };
  Database.prototype.readTransaction = function (cb, fail, ok) {
    var f = callable(cb);
    if (!f) throw new TypeError('Argument 1 (\'callback\') to Database.readTransaction must be a function');
    queue(this, { cb: f, fail: callable(fail), ok: callable(ok), readonly: true });
  };
  Database.prototype.changeVersion = function (from, to, cb, fail, ok) {
    if (arguments.length < 2) throw new TypeError('Not enough arguments');
    queue(this, { cb: callable(cb), fail: callable(fail), ok: callable(ok),
                  change: { from: String(from), to: String(to) } });
  };

  window.openDatabase = function openDatabase(name, version, displayName, estimatedSize, creationCallback) {
    if (arguments.length < 4) throw new TypeError('Not enough arguments');
    var made = callable(creationCallback);
    var r = ask({ op: 'open', name: String(name), version: String(version), callback: !!made });
    if (r.error) {
      var mismatch = r.error.code === 11;
      throw domError(String(r.error.message), mismatch ? 'InvalidStateError' : 'SecurityError', mismatch ? 11 : 18);
    }
    var db = new Database(r.db, String(r.version));
    if (r.created && made) later(function () { invoke(made, [db]); });
    return db;
  };
})();
)WEBSQL";
}

}  // namespace ios32
