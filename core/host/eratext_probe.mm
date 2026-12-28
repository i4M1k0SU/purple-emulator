// m32run --eratext: the text a guest is answered with where iOS 9's
// Foundation wrote something other than today's, and the names, numbers and
// conversions beside it -- each asked the way a guest asks it, through its
// import or through _objc_msgSend, so that what is answered is what the
// bridge hands a guest. tests/checks/foundation_text.py holds each answer to
// the one an iPhone 5 on iOS 9.0.2 gave (tools/devprobe, the fw.foundation,
// fw.formatters, fw.defaults and fw.encodings lines).
//
// The arm in core/host/m32run/probe_eratext.cpp makes the interpreter and the
// scratch range and hands this a way to call an import; one line an answer,
// "label<TAB>JSON".
#include <Foundation/Foundation.h>
#include <objc/runtime.h>

#include <cstdio>
#include <cstring>
#include <functional>
#include <string>
#include <vector>

#include "ios32/era_text.h"
#include "ios32/guest_memory.h"
#include "ios32/objc_bridge.h"

namespace {

// A value as JSON, the way the check reads it back: a string, a number, true,
// false or null, inside a one-element array so that NSJSONSerialization
// writes a fragment.
void say(const char* label, id value) {
    NSData* d = [NSJSONSerialization dataWithJSONObject:@[ value ?: (id)NSNull.null ]
                                                options:0
                                                  error:nil];
    NSString* text = d ? [[[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] autorelease]
                       : @"[\"(not JSON)\"]";
    printf("%s\t%s\n", label, text.UTF8String);
}

std::string hexOf(const uint8_t* p, size_t n) {
    std::string s;
    char b[4];
    for (size_t i = 0; i < n; ++i) {
        snprintf(b, sizeof b, "%02x", p[i]);
        s += b;
    }
    return s;
}

}  // namespace

int ios32EraTextProbe(ios32::ObjCBridge& bridge, ios32::GuestMemory& memory, uint32_t scratch,
                      uint32_t span,
                      const std::function<uint32_t(const char*, const std::vector<uint32_t>&)>& call) {
    @autoreleasepool {
        auto h = [&](id o) { return o ? bridge.handleFor((void*)o) : 0u; };
        auto obj = [&](uint32_t w) -> id { return w && w != 0xDEADu ? (id)bridge.objectFor(w) : nil; };
        auto send = [&](uint32_t receiver, const char* sel, std::vector<uint32_t> args) {
            args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
            return call("_objc_msgSend", args);
        };
        auto lo = [](double v) {
            uint64_t b;
            memcpy(&b, &v, 8);
            return static_cast<uint32_t>(b);
        };
        auto hi = [](double v) {
            uint64_t b;
            memcpy(&b, &v, 8);
            return static_cast<uint32_t>(b >> 32);
        };
        // Guest memory for strings and out-parameters, from the top of the
        // range down; the call's own stack is at the bottom.
        uint32_t free_at = scratch + span;
        auto guest = [&](const void* bytes, uint32_t n) {
            free_at = (free_at - n - 4) & ~3u;
            memset(memory.host(free_at), 0, n + 4);
            if (bytes) memcpy(memory.host(free_at), bytes, n);
            return free_at;
        };
        auto gstr = [&](const char* s) { return guest(s, static_cast<uint32_t>(strlen(s) + 1)); };
        const uint32_t ns_string = h(NSString.class);

        // ---- formats
        // NSString's printf family as fw_string_format asks it: every
        // conversion of fw.foundation.NSString.stringWithFormat with its
        // arguments laid out as the guest lays them out (a double is two
        // words wherever it falls), then -initWithFormat:locale:, which ended
        // the session.
        {
            std::vector<uint32_t> words = {lo(1.5),    hi(1.5),     lo(1e21),    hi(1e21),
                                           lo(0.000123), hi(0.000123), lo(2.5),   hi(2.5),
                                           lo(2.675),  hi(2.675),   lo(3.14159), hi(3.14159),
                                           42u,        static_cast<uint32_t>(-42), 255u, 255u,
                                           8u,         'A'};
            const uint64_t llmin = 0x8000000000000000ull, ullmax = ~0ull;
            for (uint64_t v : {llmin, ullmax}) {
                words.push_back(static_cast<uint32_t>(v));
                words.push_back(static_cast<uint32_t>(v >> 32));
            }
            words.push_back(gstr("abcdef"));
            words.push_back(0);     // %@ of nil
            words.push_back(44u);   // %hhd of (char)300, promoted
            words.push_back(0x65E5u);
            for (double v : {0.1, 100000.0, 0.1, 1.0}) {
                words.push_back(lo(v));
                words.push_back(hi(v));
            }
            std::vector<uint32_t> args = {h(@"%f|%g|%e|%.0f|%.2f|%5.1f|%-5d|%05d|%x|%X|%o|%c|%%|%lld|"
                                            @"%qu|%.3s|%@|%hhd|%C|%g|%g|%.17g|%a")};
            args.insert(args.end(), words.begin(), words.end());
            say("format.stringWithFormat", obj(send(ns_string, "stringWithFormat:", args)));
            for (const char* id_ : {"fr_FR", "ja_JP"}) {
                NSLocale* locale = [NSLocale localeWithLocaleIdentifier:@(id_)];
                const uint32_t made =
                    send(send(ns_string, "alloc", {}), "initWithFormat:locale:",
                         {h(@"%d %.2f %@"), h(locale), 1234567u, lo(1.5), hi(1.5), h(@2.5)});
                say((std::string("format.initWithFormat:locale:") + id_).c_str(), obj(made));
            }
        }

        // ---- descriptions
        {
            for (NSUInteger length : {0u, 1u, 4u, 5u, 32u, 100u}) {
                NSMutableData* d = [NSMutableData dataWithLength:length];
                uint8_t* p = static_cast<uint8_t*>(d.mutableBytes);
                for (NSUInteger j = 0; j < length; ++j) p[j] = static_cast<uint8_t>(j * 7 + 1);
                NSData* immutable = [NSData dataWithData:d];
                char label[64];
                snprintf(label, sizeof label, "data.description:%lu", (unsigned long)length);
                say(label, obj(send(h(immutable), "description", {})));
                snprintf(label, sizeof label, "data.mutable:%lu", (unsigned long)length);
                say(label, obj(send(h(d), "description", {})));
            }
            NSArray* list = @[ [NSData dataWithBytes:"\x01\x02" length:2] ];
            say("data.inArray", obj(send(h(list), "description", {})));
            struct {
                int a;
                float b;
            } s = {1, 1.5f};
            say("value.struct", obj(send(h([NSValue valueWithBytes:&s objCType:"{?=if}"]), "description", {})));
            const double size[2] = {static_cast<double>(0.1f), 1e6};
            say("value.CGSize",
                obj(send(h([NSValue valueWithBytes:size objCType:"{CGSize=dd}"]), "description", {})));
        }

        // ---- URLs
        {
            const uint32_t url_class = h(NSURL.class);
            for (NSString* s in @[ @"http://example.com/a b", @"http://例え.jp/パス", @"not a url",
                                  @"http://host/%zz", @"http://user@host:8080/p/a.txt?q=1&r=a%20b#f",
                                  @"file:///tmp/x", @"" ]) {
                id u = obj(send(url_class, "URLWithString:", {h(s)}));
                say((std::string("url.URLWithString:") + s.UTF8String).c_str(),
                    u ? [(NSURL*)u absoluteString] : nil);
            }
            id made = obj(send(send(url_class, "alloc", {}), "initWithString:", {h(@"not a url")}));
            say("url.initWithString:not a url", made ? [(NSURL*)made absoluteString] : nil);
            NSURL* base = [NSURL URLWithString:@"http://x/a/b"];
            id rel = obj(send(url_class, "URLWithString:relativeToURL:", {h(@"c d"), h(base)}));
            say("url.URLWithString:relativeToURL:c d", rel ? [(NSURL*)rel absoluteString] : nil);
            rel = obj(send(url_class, "URLWithString:relativeToURL:", {h(@"../c?d"), h(base)}));
            say("url.URLWithString:relativeToURL:../c?d", rel ? [(NSURL*)rel absoluteString] : nil);
        }

        // ---- JSON
        {
            const uint32_t json = h(NSClassFromString(@"NSJSONSerialization"));
            const uint32_t error_out = guest(nullptr, 4);
            auto write = [&](const char* label, id object, uint32_t options) {
                memory.write<uint32_t>(error_out, 0);
                const uint32_t d = send(json, "dataWithJSONObject:options:error:",
                                        {h(object), options, error_out});
                id data = obj(d);
                say(label, data ? [[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding]
                                      autorelease]
                                : nil);
            };
            write("json.0.1", @[ @0.1 ], 0);
            write("json.0.1f", @[ @0.1f ], 0);
            write("json.1/3", @[ @(1.0 / 3) ], 0);
            write("json.1e-7", @[ @1e-7 ], 0);
            write("json.12345.678f", @[ @12345.678f ], 0);
            write("json.1e21", @[ @1e21 ], 0);
            write("json.-0.0", @[ @(-0.0) ], 0);
            write("json.100.0", @[ @100.0 ], 0);
            write("json.LLONG_MAX", @[ @(LLONG_MAX) ], 0);
            write("json.YES", @[ @YES ], 0);
            write("json.decimal", @[ [NSDecimalNumber decimalNumberWithString:@"0.1"] ], 0);
            // The order of a dictionary's keys is the host's dictionary's, and
            // the device's was the same as the simulator's; on the Mac it is
            // another, so what is held is that the arm keeps the host's.
            NSDictionary* keyed = @{@"b" : @1, @"a" : @2, @"10" : @3, @"9" : @4, @"aa" : @5, @"B" : @6, @"r" : @0.5};
            write("json.keyOrder", keyed, 0);
            say("json.keyOrder.host",
                [[[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:keyed options:0 error:nil]
                                       encoding:NSUTF8StringEncoding] autorelease]);
            write("json.pretty", @{@"a" : @[ @1, @{@"b" : @NO}, [NSArray array], [NSDictionary dictionary] ]},
                  NSJSONWritingPrettyPrinted);
            write("json.nested", @{@"r" : @[ @"0.5\"", @0.25f, @{@"x" : @(0.1 + 0.2)}, @7 ]}, 0);
            // A real inside a dictionary whose description is too long to be
            // a tagged pointer: a time in seconds, as the analytics a guest
            // carries write one, a third, and e.
            // -enumerateKeysAndObjectsUsingBlock: runs each call of its block
            // inside a pool of its own, and a description made there is gone
            // when the call returns. 0.5, 0.25 and 0.3 above are tagged, no
            // object to free. Made at run time, as a guest's are;
            // tests/checks/foundation_text.py runs these under
            // NSZombieEnabled.
            write("json.inDictionary", @{@"t" : [NSNumber numberWithDouble:1450000000.123456]}, 0);
            NSMutableDictionary* grown = [NSMutableDictionary dictionary];
            grown[@"r"] = [NSNumber numberWithDouble:1.0 / 3];
            write("json.inMutableDictionary", grown, 0);
            write("json.inDictionaryInArray",
                  @[ @{@"a" : @[ [NSNumber numberWithDouble:-2.718281828459045] ]} ], 0);
        }

        // ---- numbers
        {
            for (uint32_t v : {7u, 200u}) {
                id n = obj(send(h(NSNumber.class), "numberWithUnsignedChar:", {v}));
                char label[48];
                snprintf(label, sizeof label, "number.numberWithUnsignedChar:%u", v);
                say(label, n ? @([(NSNumber*)n objCType]) : nil);
            }
        }

        // ---- class names
        {
            for (const char* name : {"NSTaggedPointerString", "__NSSingleObjectArrayI",
                                     "__NSSingleEntryDictionaryI", "__NSTaggedDate", "NSConstantDate",
                                     "Ios32UserDefaults", "Ios32GuestData", "__NSArrayI", "NSObject"}) {
                Class c = objc_getClass(name);
                const uint32_t n = c ? call("_NSStringFromClass", {h(c)}) : 0;
                say((std::string("class.") + name).c_str(), c ? obj(n) : @"(no such class)");
            }
            // The stand-ins a guest is handed for a class it asked for, most of
            // which need UIKit and are no classes here: by name.
            for (const char* at = getenv("IOS32_ERATEXT_NAMES"); at && *at;) {
                const size_t n = strcspn(at, ",");
                const std::string name(at, n);
                const char* era = ios32::eraClassName(name.c_str());
                say(("standin." + name).c_str(), era ? @(era) : @"(its own)");
                at += n + (at[n] == ',');
            }
            const uint32_t cls = send(h([NSString stringWithUTF8String:"abc"]), "class", {});
            say("class.of:abc", obj(call("_NSStringFromClass", {cls})));
        }

        // ---- formatters
        {
            NSLocale* posix = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            NSDateFormatter* df = [[[NSDateFormatter alloc] init] autorelease];
            df.locale = posix;
            df.timeZone = [NSTimeZone timeZoneForSecondsFromGMT:0];
            NSDate* when = [NSDate dateWithTimeIntervalSince1970:1275914096];  // 2010-06-07T12:34:56Z
            df.dateStyle = NSDateFormatterNoStyle;
            df.timeStyle = NSDateFormatterShortStyle;
            say("date.none/short", obj(send(h(df), "stringFromDate:", {h(when)})));
            say("date.pattern.none/short", obj(send(h(df), "dateFormat", {})));
            df.timeStyle = NSDateFormatterLongStyle;
            say("date.none/long", obj(send(h(df), "stringFromDate:", {h(when)})));
            df.dateStyle = NSDateFormatterShortStyle;
            df.timeStyle = NSDateFormatterMediumStyle;
            say("date.short/medium", obj(send(h(df), "stringFromDate:", {h(when)})));
            say("date.template.jm",
                obj(send(h(NSDateFormatter.class), "dateFormatFromTemplate:options:locale:",
                         {h(@"jm"), 0, h(posix)})));
            say("date.template.jms",
                obj(send(h(NSDateFormatter.class), "dateFormatFromTemplate:options:locale:",
                         {h(@"jms"), 0, h(posix)})));
            NSLocale* fr = [NSLocale localeWithLocaleIdentifier:@"fr_FR"];
            // Made as a guest's are made, at run time: a literal here is a
            // constant of the compiler's, which the guest is never handed.
            for (NSNumber* n in @[ [NSNumber numberWithDouble:1e16], [NSNumber numberWithInt:INT_MIN],
                                   [NSNumber numberWithFloat:12345.678f], [NSNumber numberWithUnsignedInt:UINT_MAX],
                                   [NSNumber numberWithUnsignedLongLong:ULLONG_MAX] ]) {
                say((std::string("number.fr_FR:") + n.description.UTF8String).c_str(),
                    obj(send(h(n), "descriptionWithLocale:", {h(fr)})));
            }
            NSNumberFormatter* nf = [[[NSNumberFormatter alloc] init] autorelease];
            nf.locale = fr;
            nf.numberStyle = NSNumberFormatterDecimalStyle;
            say("numberFormatter.fr_FR:1234567", obj(send(h(nf), "stringFromNumber:", {h(@1234567)})));
        }

        // ---- the preferences
        {
            const uint32_t cls = call("_NSClassFromString", {h(@"Ios32UserDefaults")});
            const uint32_t prefs = cls ? send(send(cls, "alloc", {}), "init", {}) : 0;
            say("defaults.class", obj(call("_NSStringFromClass", {send(prefs, "class", {})})));
            for (NSString* s in @[ @"12abc", @"y", @"Y", @"T", @" 1", @"1.9", @"1", @"YES", @"true",
                                  @"0x10", @"", @"no", @"0" ]) {
                const uint32_t key = h(@"devprobe.fw.key");
                send(prefs, "setObject:forKey:", {h(s), key});
                const int32_t integer = static_cast<int32_t>(send(prefs, "integerForKey:", {key}));
                const bool boolean = (send(prefs, "boolForKey:", {key}) & 0xffu) != 0;
                say((std::string("defaults.read:") + s.UTF8String).c_str(),
                    @{@"integer" : @(integer), @"bool" : @(boolean)});
            }
            // A float set is read back as the link SDK says: see
            // -[Ios32UserDefaults setFloat:forKey:].
            const uint32_t fkey = h(@"devprobe.fw.setFloat");
            const float tenth = 0.1f;
            uint32_t bits;
            memcpy(&bits, &tenth, 4);
            const double was_sdk = ios32::guestLinkedSdkTold();
            for (double sdk : {9.0, 7.1, 0.0}) {
                ios32::setGuestLinkedSdk(sdk);
                send(prefs, "setFloat:forKey:", {bits, fkey});
                id f = obj(send(prefs, "objectForKey:", {fkey}));
                char label[48];
                snprintf(label, sizeof label, "defaults.setFloat:sdk%.1f", sdk);
                say(label, f ? @{@"objCType" : @([(NSNumber*)f objCType]),
                                 @"double" : @([(NSNumber*)f doubleValue])}
                             : nil);
                send(prefs, "removeObjectForKey:", {fkey});
            }
            ios32::setGuestLinkedSdk(was_sdk);
            const uint32_t ukey = h(@"devprobe.fw.setFileURL");
            for (double sdk : {9.0, 7.1}) {
                ios32::setGuestLinkedSdk(sdk);
                send(prefs, "setURL:forKey:", {h([NSURL fileURLWithPath:@"/tmp/devprobe"]), ukey});
                const uint32_t stored = send(prefs, "objectForKey:", {ukey});
                id s = obj(stored);
                char label[48];
                snprintf(label, sizeof label, "defaults.setFileURL:sdk%.1f", sdk);
                say(label, s ? @{@"class" : obj(call("_NSStringFromClass", {send(stored, "class", {})})) ?: @"?",
                                 @"string" : [s isKindOfClass:NSString.class] ? s : NSNull.null}
                             : nil);
                send(prefs, "removeObjectForKey:", {ukey});
            }
            ios32::setGuestLinkedSdk(was_sdk);
        }

        // ---- iconv
        {
            const uint32_t err_at = call("___error", {});
            auto errno_now = [&]() -> int32_t {
                return err_at && err_at != 0xDEADu ? static_cast<int32_t>(memory.read<uint32_t>(err_at)) : -999;
            };
            const char text[] = "\xe6\x97\xa5\xe6\x9c\xac\xe3\x80\x9c\xef\xbd\x9e\xe2\x88\x92\xe2\x91\xa0\xe9\xab\x99"
                                "A";
            for (const char* to : {"CP932", "WINDOWS-31J", "EUC-JP", "CP51932", "SHIFT_JIS"}) {
                const uint32_t cd = call("_iconv_open", {gstr(to), gstr("UTF-8")});
                const std::string label = std::string("iconv.fromUTF-8:") + to;
                if (cd == 0xFFFFFFFFu || cd == 0xDEADu) {
                    say(label.c_str(), @{@"opened" : @NO, @"errno" : @(errno_now())});
                    continue;
                }
                const uint32_t in = guest(text, sizeof text - 1), out = guest(nullptr, 128);
                const uint32_t inp = guest(&in, 4), outp = guest(&out, 4);
                const uint32_t il = sizeof text - 1, ol = 128;
                const uint32_t inleft = guest(&il, 4), outleft = guest(&ol, 4);
                const uint32_t r = call("_iconv", {cd, inp, inleft, outp, outleft});
                const int32_t e = static_cast<int32_t>(r) == -1 ? errno_now() : 0;
                const uint32_t wrote = 128 - memory.read<uint32_t>(outleft);
                say(label.c_str(), @{@"returned" : @(static_cast<int32_t>(r)),
                                     @"errno" : @(e),
                                     @"inLeft" : @(memory.read<uint32_t>(inleft)),
                                     @"out" : @(hexOf(memory.host(out), wrote).c_str())});
                call("_iconv_close", {cd});
            }
            const uint32_t cd = call("_iconv_open", {gstr("UTF-8"), gstr("CP932")});
            NSMutableDictionary* each = [NSMutableDictionary dictionary];
            for (uint16_t code : {0x8160, 0x817C, 0x815F, 0x8740, 0xFA40, 0xED40, 0x8191, 0x00A5, 0x005C,
                                  0x8161, 0x8192, 0x81CA}) {
                uint8_t bytes[2];
                uint32_t n = code > 0xFF ? 2 : 1;
                if (n == 2) bytes[0] = static_cast<uint8_t>(code >> 8), bytes[1] = static_cast<uint8_t>(code);
                else bytes[0] = static_cast<uint8_t>(code);
                const uint32_t in = guest(bytes, n), out = guest(nullptr, 16);
                const uint32_t inp = guest(&in, 4), outp = guest(&out, 4);
                const uint32_t ol = 16;
                const uint32_t inleft = guest(&n, 4), outleft = guest(&ol, 4);
                const uint32_t r = call("_iconv", {cd, inp, inleft, outp, outleft});
                char key[8];
                snprintf(key, sizeof key, "%04x", code);
                each[@(key)] = static_cast<int32_t>(r) == -1
                                   ? (id) @{@"errno" : @(errno_now())}
                                   : (id) @(hexOf(memory.host(out), 16 - memory.read<uint32_t>(outleft)).c_str());
                call("_iconv", {cd, 0, 0, 0, 0});
            }
            say("iconv.CP932:toUTF-8", each);
            // A line split in the middle: the six codes still read as JIS
            // X 0208 has them, and the rest as the host reads it.
            const char line[] = "\x93\xfa\x81\x60\x41\x81\x7c\x87\x40";
            const uint32_t in = guest(line, sizeof line - 1), out = guest(nullptr, 64);
            const uint32_t inp = guest(&in, 4), outp = guest(&out, 4);
            const uint32_t il = sizeof line - 1, ol = 64;
            const uint32_t inleft = guest(&il, 4), outleft = guest(&ol, 4);
            const uint32_t r = call("_iconv", {cd, inp, inleft, outp, outleft});
            say("iconv.CP932:toUTF-8.line",
                @{@"returned" : @(static_cast<int32_t>(r)),
                  @"out" : @(hexOf(memory.host(out), 64 - memory.read<uint32_t>(outleft)).c_str())});
            call("_iconv_close", {cd});
        }
    }
    return 0;
}
