// m32run --websql-js <dir> <script.js>...: the Web SQL a page is given, run
// whole in JavaScriptCore against the host side that answers it in the web
// view (ios32::webSqlScript and ios32::webSqlAnswer).
//
// The script is the part a WKWebView cannot be asked about from here, and the
// part that decides what a page sees: the order callbacks arrive in, what an
// error callback's return value does, when insertId throws. So it is run
// rather than read. window is the global object, prompt() reaches
// webSqlAnswer for the origin "file__0" exactly as the web view's text input
// panel does, setTimeout queues a task that is run once the script before it
// has finished, and report() prints one line. Every script after the first
// argument runs in the same context, so a second run over the same directory
// sees what the first one committed.
#include <Foundation/Foundation.h>
#include <JavaScriptCore/JavaScriptCore.h>

#include <cstdio>
#include <string>

#include "ios32/objc_bridge.h"

int ios32WebSqlScriptProbe(int argc, char** argv) {
    @autoreleasepool {
        ios32::setWebSqlDirectory(argv[2]);
        JSContext* cx = [[[JSContext alloc] init] autorelease];
        NSMutableArray* tasks = [NSMutableArray array];
        cx[@"window"] = cx.globalObject;
        cx[@"prompt"] = ^NSString*(NSString* message, NSString* text) {
            NSString* token = @"\x01ios32-websql\x01";
            if (![message hasPrefix:token]) return nil;
            NSString* request = [message substringFromIndex:token.length];
            return @(ios32::webSqlAnswer("file__0", request.UTF8String).c_str());
        };
        cx[@"setTimeout"] = ^int(JSValue* task) {
            [tasks addObject:task];
            return (int)tasks.count;
        };
        cx[@"report"] = ^(NSString* line) { printf("%s\n", line.UTF8String); };
        cx.exceptionHandler = ^(JSContext* c, JSValue* e) {
            printf("uncaught: %s\n", e.toString.UTF8String);
        };
        [cx evaluateScript:@(ios32::webSqlScript().c_str())];
        for (int i = 3; i < argc; ++i) {
            NSString* src = [NSString stringWithContentsOfFile:@(argv[i])
                                                      encoding:NSUTF8StringEncoding
                                                         error:nil];
            if (!src) {
                fprintf(stderr, "cannot read %s\n", argv[i]);
                return 1;
            }
            [cx evaluateScript:src];
            // Every task the script queued, and the tasks those queue, in
            // order -- a page's event loop with nothing else on it.
            for (int n = 0; tasks.count && n < 100000; ++n) {
                JSValue* task = [[tasks.firstObject retain] autorelease];
                [tasks removeObjectAtIndex:0];
                if (task.isString) {
                    [cx evaluateScript:task.toString];
                } else {
                    [task callWithArguments:@[]];
                }
            }
        }
        ios32::setWebSqlDirectory("");
    }
    return 0;
}
