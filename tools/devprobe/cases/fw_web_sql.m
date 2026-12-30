// What a page is told by its Web SQL databases (device).
//   fw.web.sql.<what>
// "error.<value>": a statement fails, and its error callback asks for a table to be
// made and then returns <value> ("nothing" returns nothing, "throws" throws): whether
// that statement ran, how the transaction ended, and whether the table is there for the
// next one. "frames" is a page that makes its table so, and a frame in it that reads
// the table as it has loaded. The others are what the
// callbacks of one page heard, line by line.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *sqlWindow;
static UIWebView *sqlWeb;

static NSString *const kSqlHead =
    @"var said = []; function log(s) { said.push(String(s)); }"
    @"function open(n) { return openDatabase(n + Date.now(), '1.0', 'probe', 100000); }";

static void askSql(DPCase *c, int n, NSString *what, NSString *script, BOOL last) {
    DPAfter(c, n * 2 + 0.3, ^{
        NSString *const page = [NSString stringWithFormat:@"<html><head><script>%@ try { %@ } catch (e) { log('threw ' + e); }</script></head><body></body></html>",
                                                          kSqlHead, script];
        [sqlWeb loadHTMLString:page baseURL:[NSURL URLWithString:@"http://probe.invalid/"]];
    });
    DPAfter(c, n * 2 + 2.1, ^{
        NSString *const said = [sqlWeb stringByEvaluatingJavaScriptFromString:@"said.join(' | ')"];
        DPReport(c, [@"fw.web.sql." stringByAppendingString:what].UTF8String, YES, nil, DPJStr(said ?: @"nil"));
        if (!last) return;
        [sqlWeb removeFromSuperview];
        sqlWeb = nil;
        sqlWindow.hidden = YES;
    });
}

static void showSql(void) {
    sqlWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    sqlWindow.hidden = NO;
    sqlWeb = [[UIWebView alloc] initWithFrame:CGRectMake(0, 20, 320, 300)];
    [sqlWindow addSubview:sqlWeb];
}

DP_CASE(fw_web_sql, device) {
    showSql();
    int n = 0;
    NSArray *const ends = @[ @"nothing", @"", @"true", @"return true;", @"false", @"return false;", @"null", @"return null;",
                             @"0", @"return 0;", @"1", @"return 1;", @"empty", @"return '';", @"throws", @"throw 1;" ];
    for (NSUInteger i = 0; i < ends.count; i += 2) {
        NSString *const script = [NSString stringWithFormat:
            @"var db = open('error');"
            @"db.transaction(function (tx) { tx.executeSql('SELECT * FROM t', [], function () { log('read'); }, function (t, e) {"
            @"  log('error ' + e.code); t.executeSql('CREATE TABLE t (a)', [], function () { log('made'); }, function () { log('not made'); }); %@ }); },"
            @"  function (e) { log('failed ' + e.code + ' ' + e.message); }, function () { log('succeeded'); });"
            @"db.transaction(function (tx) { tx.executeSql('SELECT * FROM t', [], function () { log('there'); }, function (t, e) { log('gone'); }); });", ends[i + 1]];
        askSql(c, n++, [@"error." stringByAppendingString:ends[i]], script, NO);
    }
    askSql(c, n++, @"frames",
           @"var name = 'frames' + Date.now(); var db = openDatabase(name, '1.0', 'probe', 100000);"
           @"db.transaction(function (tx) { tx.executeSql('SELECT * FROM t', [], null, function (t, e) { log('page: ' + e.message);"
           @"  t.executeSql('CREATE TABLE t (a)', [], function () { log('page: made'); }); return false; }); });"
           @"window.addEventListener('load', function () { var f = document.createElement('iframe'); document.body.appendChild(f);"
           @"  f.contentWindow.up = window; f.contentWindow.named = name;"
           @"  f.contentWindow.document.write('<script>var db = openDatabase(named, \"1.0\", \"probe\", 100000); db.transaction(function (tx) {'"
           @"    + 'tx.executeSql(\"SELECT * FROM t\", [], function () { up.log(\"frame: there\"); }, function (t, e) { up.log(\"frame: \" + e.message); }); });</scr' + 'ipt>');"
           @"  f.contentWindow.document.close(); });", NO);
    askSql(c, n++, @"order",
           @"var db = open('order'); log('opened at ' + db.version);"
           @"db.transaction(function (tx) { log('first begins'); tx.executeSql('CREATE TABLE t (a UNIQUE)', [], function (t, r) { log('made, ' + r.rowsAffected);"
           @"  t.executeSql('INSERT INTO t VALUES (?)', [1], function (t, r) { log('nested ' + r.insertId + ', ' + r.rowsAffected); }); });"
           @"  tx.executeSql('INSERT INTO t VALUES (2)', [], function (t, r) { log('second ' + r.insertId); }); },"
           @"  function (e) { log('first fails ' + e.message); }, function () { log('first done'); });"
           @"db.transaction(function (tx) { log('second begins'); tx.executeSql('INSERT INTO t VALUES (3)'); tx.executeSql('INSERT INTO t VALUES (1)'); },"
           @"  function (e) { log('second fails ' + e.code + ' ' + e.message); }, function () { log('second done'); });"
           @"db.readTransaction(function (tx) { tx.executeSql('SELECT a FROM t ORDER BY a', [], function (t, r) { var o = []; for (var i = 0; i < r.rows.length; ++i) o.push(r.rows.item(i).a);"
           @"  log('rows ' + o); }); tx.executeSql('DELETE FROM t', [], null, function (t, e) { log('read only ' + e.code + ' ' + e.message); return false; }); });"
           @"setTimeout(function () { log('a timer'); }, 0); log('script over');", YES);
}

// In a run of its own: the pages an iPhone 5 is given late in a long one it loads late, or not at all.
DP_CASE(fw_web_sql_more, device) {
    showSql();
    int n = 0;
    askSql(c, n++, @"texts",
           @"var db = open('texts'); function bad(sql, a) { db.transaction(function (tx) { tx.executeSql(sql, a, null, function (t, e) { log(e.code + ' ' + e.message); return false; }); }); }"
           @"bad('SELEC nonsense', []); bad('SELECT ?', []); bad('SELECT 1; SELECT 2', []); bad('SELECT * FROM none', []); bad('SELECT 1;  ', [1]);"
           @"db.transaction(function (tx) { tx.executeSql('CREATE TABLE u (a UNIQUE)'); tx.executeSql('INSERT INTO u VALUES (1)'); }); bad('INSERT INTO u VALUES (1)', []);", NO);
    askSql(c, n++, @"versions",
           @"var name = 'versions' + Date.now(); var db = openDatabase(name, '1.0', '', 0);"
           @"db.changeVersion('1.0', '2.0', function (tx) { tx.executeSql('CREATE TABLE t (a)'); }, function (e) { log('change fails ' + e.message); }, function () { log('now ' + db.version);"
           @"  try { openDatabase(name, '1.0', '', 0); log('the old one opens'); } catch (e) { log('the old one: ' + e.name + ' ' + e.code + ' ' + e.message); }"
           @"  log('any: ' + openDatabase(name, '', '', 0).version); });"
           @"db.changeVersion('1.0', '3.0', null, function (e) { log('stale ' + e.code + ' ' + e.message); });"
           @"var made = openDatabase(name + 'b', '1.0', '', 0, function (d) { log('created at \"' + d.version + '\"'); }); log('made at \"' + made.version + '\"');", NO);
    NSString *const names = @"var db = open('calls'), held; function name(e) { return e.name + ' ' + e.code; }";
    askSql(c, n++, @"values", [names stringByAppendingString:
           @"db.transaction(function (tx) { tx.executeSql('SELECT typeof(?) AS a, typeof(?) AS b, typeof(?) AS c, typeof(?) AS d, ? AS e', [1, 'x', null, true, 2.5], function (t, r) {"
           @"  var o = r.rows.item(0); log([o.a, o.b, o.c, o.d, o.e].join(' ')); try { log('id ' + r.insertId); } catch (e) { log('id throws ' + name(e)); }"
           @"  try { log('past the end ' + r.rows.item(9)); } catch (e) { log('past the end throws ' + name(e)); } }); });"], NO);
    askSql(c, n++, @"asked", [names stringByAppendingString:
           @"try { openDatabase('few'); log('few passes'); } catch (e) { log('few throws ' + name(e)); }"
           @"try { db.transaction(); log('no callback passes'); } catch (e) { log('no callback throws ' + name(e)); }"], NO);
    askSql(c, n++, @"late", [names stringByAppendingString:
           @"db.transaction(function (tx) { held = tx; }, null, function () {"
           @"  try { held.executeSql('SELECT 1'); log('late runs'); } catch (e) { log('late throws ' + name(e)); } });"], NO);
    askSql(c, n++, @"thrown", [names stringByAppendingString:
           @"db.transaction(function (tx) { tx.executeSql('SELECT 1', [], function () { throw 1; }); }, function (e) { log('thrown ' + e.code + ' ' + e.message); });"], NO);
    askSql(c, n++, @"thrown.at.once", [names stringByAppendingString:
           @"db.transaction(function (tx) { throw 1; }, function (e) { log('thrown at once ' + e.code + ' ' + e.message); });"], YES);
}
