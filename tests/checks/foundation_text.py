"""Foundation's text, numbers and names as iOS 9 answered them.

Every expected value below is what an iPhone 5 on iOS 9.0.2 answered to the
same question (tools/devprobe, the fw.foundation, fw.formatters, fw.defaults
and fw.encodings lines of 2026-12-18), except where a line says it is
inferred. m32run --eratext asks each question the way a guest asks it --
through the import, or through _objc_msgSend with the arguments where the
guest puts them -- so what is held to the device is what the bridge hands a
guest. See core/host/eratext_probe.mm.
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import tempfile
from pathlib import Path

from tests.checks.objc_classes import _FOUNDATION_STUB, _class_image
from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, read_source
from tests.harness import tier  # noqa: E402


def _eratext_run(**env: str) -> subprocess.CompletedProcess:
    return subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--eratext"],
                          capture_output=True, text=True, timeout=300,
                          env={**{k: v for k, v in os.environ.items() if not k.startswith("IOS32_ERA_")},
                               "IOS32_TRACE": "0", **env})


def _eratext(**env: str) -> dict:
    r = _eratext_run(**env)
    if r.returncode != 0:
        raise SystemExit(f"m32run --eratext failed:\n{r.stdout[-2000:]}\n{r.stderr[-2000:]}")
    return _answers(r.stdout)


def _answers(stdout: str) -> dict:
    got = {}
    for line in re.sub(r"\033\[[0-9;]*m", "", stdout).splitlines():
        if "\t" not in line:
            continue
        label, value = line.split("\t", 1)
        try:
            got[label] = json.loads(value)[0]
        except ValueError:
            pass
    return got


# fw.foundation.NSData.description:<length>, the bytes j * 7 + 1.
_DATA = {
    0: "<>",
    1: "<01>",
    4: "<01080f16>",
    5: "<01080f16 1d>",
    32: "<01080f16 1d242b32 3940474e 555c636a 71787f86 8d949ba2 a9b0b7be c5ccd3da>",
    100: "<01080f16 1d242b32 3940474e 555c636a 71787f86 8d949ba2 a9b0b7be c5ccd3da e1e8eff6 "
         "fd040b12 1920272e 353c434a 51585f66 6d747b82 8990979e a5acb3ba c1c8cfd6 dde4ebf2 f900070e "
         "151c232a 31383f46 4d545b62 6970777e 858c939a a1a8afb6>",
}


@tier("local")
def check_foundation_text_is_ios9s() -> None:
    """What the guest is answered where today's Foundation writes other text.

    The device's answers, from fw_foundation.m, fw_formatters.m, fw_defaults.m
    and fw_encodings.m: a data described as "<01080f16 1d>" (today's
    "{length = 5, bytes = 0x01080f161d}"), a JSON real as its description (0.1,
    not 0.10000000000000001), a URL of a string with a space in it nil, an
    unsigned char of 200 an "s", the class of a short string __NSCFString,
    the space before PM a plain one and French grouping U+00A0, a string read
    as an integer or a boolean only where all of it is one, and CP932's row 1
    as JIS X 0208 has it. fw_string_format's -initWithFormat:locale: ended
    the session ("variadic format method ... not handled"); it is answered.

    Each fix has a switch, or is held by its source, and the switch is
    asked: IOS32_ERA_DATA_TEXT=0, IOS32_ERA_CLASS_NAMES=0 and
    IOS32_ERA_JSON_REALS=0 give back today's text, so a run where the fix
    were not reached would read as these do.
    """
    print("\nFoundation's text as iOS 9 wrote it")
    got = _eratext()

    # ---- formats (fw.foundation.NSString.*)
    check("every conversion of fw_string_format is the device's, %a included",
          got.get("format.stringWithFormat"),
          "1.500000|1e+21|1.230000e-04|2|2.67|  3.1|42   |-0042|ff|FF|10|A|%|-9223372036854775808|"
          "18446744073709551615|abc|(null)|44|\u65e5|0.1|100000|0.10000000000000001|0x1p+0")
    check("-initWithFormat:locale: is answered, grouped and with the locale's mark",
          (got.get("format.initWithFormat:locale:fr_FR"), got.get("format.initWithFormat:locale:ja_JP")),
          ("1\u00a0234\u00a0567 1,50 2,5", "1,234,567 1.50 2.5"))

    # ---- descriptions (fw.foundation.NSData.description:*, description.*)
    check("a data describes itself as <01080f16 1d>, every byte, immutable or not",
          [(got.get(f"data.description:{n}"), got.get(f"data.mutable:{n}")) for n in _DATA],
          [(v, v) for v in _DATA.values()])
    check("...and so inside a collection's description",
          got.get("data.inArray"), "(\n    <0102>\n)")
    check("a value of a struct Foundation does not name is its bytes in that form",
          got.get("value.struct"), "<01000000 0000c03f>")
    check("a size describes its CGFloats at the guest's eight digits",
          got.get("value.CGSize"), "NSSize: {0.1, 1000000}")

    # ---- URLs (fw.foundation.NSURL.*)
    check("a string iOS 9's parser refused makes no URL",
          [got.get(f"url.URLWithString:{s}", "missing") for s in
           ("http://example.com/a b", "http://\u4f8b\u3048.jp/\u30d1\u30b9", "not a url", "http://host/%zz")],
          [None] * 4)
    check("...by -initWithString: or relative to a base either",
          (got.get("url.initWithString:not a url", "missing"),
           got.get("url.URLWithString:relativeToURL:c d", "missing")), (None, None))
    check("...and one it took is the URL it was",
          (got.get("url.URLWithString:http://user@host:8080/p/a.txt?q=1&r=a%20b#f"),
           got.get("url.URLWithString:file:///tmp/x"), got.get("url.URLWithString:"),
           got.get("url.URLWithString:relativeToURL:../c?d")),
          ("http://user@host:8080/p/a.txt?q=1&r=a%20b#f", "file:///tmp/x", "", "http://x/c?d"))

    # ---- JSON (fw.foundation.JSON.write.*)
    check("a real is written as its description",
          [got.get(f"json.{k}") for k in ("0.1", "0.1f", "1/3", "1e-7", "12345.678f")],
          ["[0.1]", "[0.1]", "[0.3333333333333333]", "[1e-07]", "[12345.68]"])
    check("...and what was already the device's is as it was",
          [got.get(f"json.{k}") for k in ("1e21", "-0.0", "100.0", "LLONG_MAX", "YES", "decimal", "pretty")],
          ["[1e+21]", "[-0]", "[100]", "[9223372036854775807]", "[true]", "[0.1]",
           '{\n  "a" : [\n    1,\n    {\n      "b" : false\n    },\n    [\n\n    ],\n    {\n\n    }\n  ]\n}'])
    # The order of a dictionary's keys is the host dictionary's -- the
    # simulator's was the device's, the Mac's is another -- and is kept.
    check("...a dictionary's keys in the order the host wrote them",
          got.get("json.keyOrder"), got.get("json.keyOrder.host") or "-")
    # Inferred: a string with a number's text in it is a string, and a real
    # inside a dictionary inside an array is found where the writer put it.
    check("...a real in a nested container too, and a string that looks like one is a string",
          got.get("json.nested"), '{"r":["0.5\\"",0.25,{"x":0.3},7]}')

    # ---- numbers (fw.foundation.NSNumber.description:uchar200, NSNumber.numberWithUnsignedChar:7)
    check("an unsigned char is an SInt16, or the cached SInt32 of a small one",
          (got.get("number.numberWithUnsignedChar:200"), got.get("number.numberWithUnsignedChar:7")),
          ("s", "i"))

    # ---- class names (fw.foundation.classes, description.*, fw.defaults.*)
    check("a class iOS 9 had no name for is named as iOS 9 named the object",
          [got.get(f"class.{n}") for n in ("NSTaggedPointerString", "__NSSingleObjectArrayI",
                                            "__NSSingleEntryDictionaryI", "__NSTaggedDate",
                                            "NSConstantDate", "Ios32UserDefaults", "Ios32GuestData")],
          ["__NSCFString", "__NSArrayI", "__NSDictionaryI", "__NSDate", "__NSDate", "NSUserDefaults",
           "NSConcreteMutableData"])
    check("...a short string's class asked of the string, too, and any other name is its own",
          (got.get("class.of:abc"), got.get("class.__NSArrayI"), got.get("class.NSObject")),
          ("__NSCFString", "__NSArrayI", "NSObject"))

    # Every class the guest is handed for one it asked for: what it is told is
    # the name of one it could have asked for, as the substitution has them.
    src = read_source("core/src/bridge/objc_bridge.mm")
    fn = src[src.index("static const char* substitutedClassName("):]
    fn = fn[:fn.index("\n}\n")]
    asked: dict[str, set[str]] = {}
    for was, now in re.findall(r'\{"(\w+)", "(Ios32\w+)"\}', fn):
        asked.setdefault(now, set()).add(was)
    for condition, now in re.findall(r'\n\s*(?:\} )?(?:else )?if \(((?:[^;{}]|\n)*?)\)\s*\{?\s*(?://[^\n]*\n\s*)*'
                                     r'want = "(\w+)"', fn):
        names = re.findall(r'strcmp\(want, "(\w+)"\)', condition)
        names += [a + b for a, b in re.findall(r'wantsClass\(want, "(\w+)", "(\w+)"\)', condition)]
        asked.setdefault(now, set()).update(names)
    told = _eratext(IOS32_ERATEXT_NAMES=",".join(asked))
    check("every stand-in the guest is handed is told by a name it asks for",
          (len(asked) > 35, set(re.findall(r'"(Ios32\w+)"', fn)) - set(asked),
           {k: told.get(f"standin.{k}") for k, v in asked.items() if told.get(f"standin.{k}") not in v}),
          (True, set(), {}))

    # ---- formatters (fw.formatters.*)
    check("a time is written with a plain space before PM",
          (got.get("date.none/short"), got.get("date.none/long"), got.get("date.short/medium")),
          ("12:34 PM", "12:34:56 PM GMT", "6/7/10, 12:34:56 PM"))
    check("...in a pattern too, a style's and a template's",
          (got.get("date.pattern.none/short"), got.get("date.template.jm"), got.get("date.template.jms")),
          ("h:mm a", "h:mm a", "h:mm:ss a"))
    check("a number in French is grouped with U+00A0",
          [got.get(f"number.fr_FR:{k}") for k in ("1e+16", "-2147483648", "12345.68", "4294967295")],
          ["10\u00a0000\u00a0000\u00a0000\u00a0000\u00a0000", "-2\u00a0147\u00a0483\u00a0648",
           "12\u00a0345,68", "4\u00a0294\u00a0967\u00a0295"])
    check("...and an unsigned long long above LLONG_MAX is the signed one of its bits",
          got.get("number.fr_FR:18446744073709551615"), "-1")
    # Inferred: the formatter groups as the number's own description does.
    check("...by a number formatter as well",
          got.get("numberFormatter.fr_FR:1234567"), "1\u00a0234\u00a0567")

    # ---- the preferences (fw.defaults.*)
    check("the preferences are an NSUserDefaults", got.get("defaults.class"), "NSUserDefaults")
    device_reads = {"12abc": (0, False), "y": (0, False), "Y": (0, False), "T": (0, False),
                    " 1": (1, False), "1.9": (0, False), "1": (1, True), "YES": (0, True),
                    "true": (0, True), "0x10": (0, False), "": (0, False), "no": (0, False),
                    "0": (0, False)}
    check("a string is an integer or a boolean only where the whole of it is one",
          {k: (lambda v: (v.get("integer"), v.get("bool")) if isinstance(v, dict) else v)(
              got.get(f"defaults.read:{k}")) for k in device_reads},
          device_reads)
    # fw.defaults.setters of the build linked against SDK 9.0, and of the same
    # build linked against 7.1 (device-sdk71.jsonl; 3.1 and 6.1 the same).
    check("a float comes back a double for an app linked on 9.0, the float for one before",
          (got.get("defaults.setFloat:sdk9.0"), got.get("defaults.setFloat:sdk7.1"),
           got.get("defaults.setFloat:sdk0.0")),
          ({"objCType": "d", "double": 0.10000000149011612},
           {"objCType": "f", "double": 0.10000000149011612},
           {"objCType": "f", "double": 0.10000000149011612}))
    check("a file URL is stored as its path: a string of its own on 9.0, the path object before",
          (got.get("defaults.setFileURL:sdk9.0"), got.get("defaults.setFileURL:sdk7.1")),
          ({"class": "__NSCFString", "string": "/tmp/devprobe"},
           {"class": "NSPathStore2", "string": "/tmp/devprobe"}))

    # ---- iconv (fw.encodings.iconv.*)
    def without_opened(v):
        return {k: x for k, x in v.items() if k != "opened"} if isinstance(v, dict) else v
    check("UTF-8 to CP932 writes the wave dash and the minus as row 1's codes",
          without_opened(got.get("iconv.fromUTF-8:CP932")),
          {"returned": 0, "errno": 0, "inLeft": 0, "out": "93fa967b81608160817c8740fbfc41"})
    check("...and to EUC-JP writes the fullwidth tilde as JIS X 0212's 0x8FA2B7",
          without_opened(got.get("iconv.fromUTF-8:EUC-JP")),
          {"returned": -1, "errno": 92, "inLeft": 7, "out": "c6fccbdca1c18fa2b7a1dd"})
    check("WINDOWS-31J and CP51932 are names iOS 9's libiconv did not have",
          (got.get("iconv.fromUTF-8:WINDOWS-31J"), got.get("iconv.fromUTF-8:CP51932")),
          ({"opened": False, "errno": 22}, {"opened": False, "errno": 22}))
    check("...and Shift_JIS, which was the device's already, is the host's",
          without_opened(got.get("iconv.fromUTF-8:SHIFT_JIS")),
          {"returned": -1, "errno": 92, "inLeft": 13, "out": "93fa967b8160"})
    # 8161, 8192 and 81ca are inferred: the rest of row 1 where CP932 and
    # Shift_JIS part, read as the device read 8160, 817c and 8191.
    check("CP932 to UTF-8 reads row 1 as JIS X 0208 has it and the rest as the host does",
          got.get("iconv.CP932:toUTF-8"),
          {"8160": "e3809c", "817c": "e28892", "815f": "efbcbc", "8740": "e291a0", "fa40": "e285b0",
           "ed40": "e7ba8a", "8191": "c2a2", "00a5": "efbda5", "005c": "5c",
           "8161": "e28096", "8192": "c2a3", "81ca": "c2ac"})
    check("...one character at a time or in a line",
          got.get("iconv.CP932:toUTF-8.line"), {"returned": 0, "out": "e697a5e3809c41e28892e291a0"})

    # ---- the switches: each fix off is today's text
    off = _eratext(IOS32_ERA_DATA_TEXT="0", IOS32_ERA_CLASS_NAMES="0", IOS32_ERA_JSON_REALS="0")
    check("IOS32_ERA_DATA_TEXT=0: a data and a value of bytes are today's",
          (off.get("data.description:5"), off.get("value.struct", "")[:14]),
          ("{length = 5, bytes = 0x01080f161d}", "{length = 8, b"))
    check("IOS32_ERA_CLASS_NAMES=0: today's names",
          (off.get("class.NSTaggedPointerString"), off.get("class.Ios32UserDefaults")),
          ("NSTaggedPointerString", "Ios32UserDefaults"))
    check("IOS32_ERA_JSON_REALS=0: today's seventeen digits",
          (off.get("json.0.1"), off.get("json.0.1f")), ("[0.10000000000000001]", "[0.10000000149011612]"))

    src = read_source("core/src/bridge/objc_bridge.mm")
    check("initWithFormat:locale: is one of the formats the bridge builds",
          '{"initWithFormat:locale:", 0, true},' in src, True)
    cg = read_source("core/src/bridge/cg_bridge.mm")
    i = cg.index('if (sym == "_NSStringFromCGPoint"')
    check("NSStringFromCGPoint and its kin write the guest's eight digits (iOS only, read here)",
          ("eraCGFloatText(v)" in cg[i - 800:i], "NSStringFromCGPoint(" in cg[i:i + 1600]),
          (True, False))


@tier("local")
def check_a_json_real_in_a_dictionary_outlives_its_enumeration() -> None:
    """A real in a dictionary a guest hands to JSON is written again, and the host lives.

    eraJSONData (core/src/bridge/objc_bridge/era_foundation_text.mm) walks
    what it is handed for its reals, a dictionary by
    -enumerateKeysAndObjectsUsingBlock:, which runs each call of its block
    inside a pool of its own. The description of a real was made inside
    that call and kept unretained, and read once the walk was over: a
    description short enough to be a tagged pointer (0.1, 0.5) is no object
    and lived, and a longer one -- a time in seconds, a third -- had been
    freed. The 12-19 crawl had 31 apps die in -length inside a send of
    dataWithJSONObject:options:error:. m32run runs under NSZombieEnabled, so
    that a freed description is named each time and not only when its
    memory has been handed on.
    """
    print("\nA JSON real inside a dictionary")
    r = _eratext_run(NSZombieEnabled="YES")
    zombie = re.search(r"message sent to deallocated instance[^\n]*", r.stdout + r.stderr)
    check("the host lives through a real in a dictionary whose description is no tagged pointer",
          (r.returncode, zombie.group(0) if zombie else None), (0, None))
    got = _answers(r.stdout)
    check("...and each is written as its description, in a dictionary at any depth",
          [got.get(f"json.{k}") for k in ("inDictionary", "inMutableDictionary", "inDictionaryInArray")],
          ['{"t":1450000000.123456}', '{"r":0.3333333333333333}', '[{"a":[-2.718281828459045]}]'])


_NAMES_IN_TEXT_DRIVER = r"""
#import <Foundation/Foundation.h>
#include <objc/message.h>
#include <objc/runtime.h>
#include <atomic>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
namespace ios32 {
struct ObjCBridge {
    static ObjCBridge* live() { static ObjCBridge one; return &one; }
    std::string guestVisibleClassName(void* cls) const;
};
static const char* eraClassName(const char* n) { return strcmp(n, "Ios32UserDefaults") ? nullptr : "NSUserDefaults"; }
//@@CUT@@
std::string ObjCBridge::guestVisibleClassName(void* cls) const {
    const std::string n = class_getName((Class)cls);
    if (const char* era = eraClassName(n.c_str())) return era;
    if (n == "TheHostsApplication") return "UIApplication";
    return classNameTheGuestWrote("ios32_com_example_app_", n);
}
}
@interface ios32_com_example_app_Thing : NSObject
@property(copy) NSString* said;
@end
@implementation ios32_com_example_app_Thing
@end
@interface ios32_com_example_app_2_Lost : NSObject
@end
@implementation ios32_com_example_app_2_Lost
@end
@interface ios32_com_example_app__TtC4Main5Swift : NSObject
@end
@implementation ios32_com_example_app__TtC4Main5Swift
@end
@interface ios32_com_example_other_Theirs : NSObject
@end
@implementation ios32_com_example_other_Theirs
@end
@interface Ios32UserDefaults : NSObject
@end
@implementation Ios32UserDefaults
@end
@interface TheHostsApplication : NSObject
@end
@implementation TheHostsApplication
@end
@interface Ios32Unnamed : NSObject
@end
@implementation Ios32Unnamed
@end
// A framework's class that writes its own description, as UIView does.
@interface ios32_com_example_app_View : NSObject
@end
@implementation ios32_com_example_app_View
- (NSString*)description {
    return [NSString stringWithFormat:@"<%s: 0x10; layer = <Ios32UserDefaults: 0x20>; next = <%s: 0x30>>",
                                      class_getName([self class]), class_getName([ios32_com_example_app_Thing class])];
}
@end
static void say(const char* what, NSString* s) {
    NSRegularExpression* at = [NSRegularExpression regularExpressionWithPattern:@"0x[0-9a-f]+" options:0 error:nil];
    s = [at stringByReplacingMatchesInString:s ?: @"nil" options:0 range:NSMakeRange(0, s ? s.length : 3)
                                withTemplate:@"0x"];
    s = [[s stringByReplacingOccurrencesOfString:@"\n" withString:@""] stringByReplacingOccurrencesOfString:@"    "
                                                                                                 withString:@""];
    printf("%s: %s\n", what, s.UTF8String);
}
static NSString* told(id about, NSString* text) { return (NSString*)ios32::textWithGuestNames((void*)text, (void*)about); }
int main() {
    @autoreleasepool {
        ios32::noteClassPrefix("ios32_com_example_app_");
        ios32::installGuestNamesInDescriptions();
        Class thing = [ios32_com_example_app_Thing class];
        id one = [[thing alloc] init];
        // Inside Foundation, which this side's sends do not reach.
        say("a class", [thing description]);
        say("an instance", [one description]);
        say("classes in an array", [@[thing, [NSString class]] description]);
        say("classes joined", [@[thing, [NSString class]] componentsJoinedByString:@","]);
        say("by a key", [[@[thing] valueForKey:@"description"] objectAtIndex:0]);
        say("the one that lost a name", [[ios32_com_example_app_2_Lost class] description]);
        say("a Swift one", [[ios32_com_example_app__TtC4Main5Swift class] description]);
        say("another app's", [[ios32_com_example_other_Theirs class] description]);
        say("a stand-in, asked by the launcher", [[Ios32UserDefaults class] description]);
        say("a stand-in's instance, asked so", [[[[Ios32UserDefaults alloc] init] autorelease] description]);
        [one addObserver:one forKeyPath:@"said" options:0 context:nullptr];
        say("an observed one", [one description]);
        [one removeObserver:one forKeyPath:@"said"];
        // And a send's answer.
        id view = [[ios32_com_example_app_View alloc] init];
        say("a text that names several", told(view, [view description]));
        say("a list of such", told(@[view], [@[view] description]));
        say("a stand-in's class", told([Ios32UserDefaults class], [[Ios32UserDefaults class] description]));
        id app = [[TheHostsApplication alloc] init];
        say("the launcher's application", told(app, [app description]));
        say("its class", told([app class], [[app class] description]));
        say("one with no name of the era", told([Ios32Unnamed class], [[Ios32Unnamed class] description]));
        say("a reason", told(nil, @"-[ios32_com_example_app_Thing x]: sent to <NSKVONotifying_ios32_com_example_app_Thing 0x1>"));
        NSString* plain = @"/a/ios32/x MyIos32UserDefaults ios32_com_example_app_ os32 \u3042";
        printf("a text with none: %s\n", told(one, plain) == plain ? "itself" : told(one, plain).UTF8String);
        printf("no text: %s\n", told(one, nil) ? "some" : "none");
        printf("no string: %s\n", told(one, (NSString*)@[plain]) ? "itself" : "none");
    }
}
"""


def _names_in_text(**env: str) -> dict:
    src = read_source("core/src/bridge/objc_bridge.mm")
    head = src.index("static std::atomic<const std::string*> g_class_prefix{")
    texts = src[head:src.index("// A value of a geometry type described as iOS 9 described it", head)]
    swift = src[src.index("static std::string demangledSwiftClassName("):]
    name = src[src.index("static std::string classNameTheGuestWrote(const std::string& mine, std::string n) {"):]
    end = "\n}\n"
    cut = texts + swift[:swift.index(end) + len(end)] + name[:name.index(end) + len(end)]
    with tempfile.TemporaryDirectory() as where:
        main = Path(where) / "names.mm"
        main.write_text(_NAMES_IN_TEXT_DRIVER.replace("//@@CUT@@", cut))
        built = subprocess.run(["xcrun", "clang++", "-std=c++17", "-fno-objc-arc", "-framework", "Foundation",
                                str(main), "-o", str(main.with_suffix(""))], capture_output=True, text=True)
        if built.returncode:
            return {"error": built.stderr[-1500:]}
        ran = subprocess.run([str(main.with_suffix(""))], capture_output=True, text=True, env={**os.environ, **env},
                             timeout=60)
        said = dict(line.split(": ", 1) for line in ran.stdout.splitlines() if ": " in line)
        return said if ran.returncode == 0 else {"error": f"exit {ran.returncode}: {ran.stderr[-800:]}", **said}


@tier("mac")
def check_a_text_names_a_class_as_the_guest_wrote_it() -> None:
    """What a framework writes about a guest's class has the guest's name for it, not the registered one.

    A class of the guest's is registered under a prefix of its app's, which
    NSStringFromClass and class_getName have always taken off. A game looked
    the picture of what it fires up by [[self class] description], which had the
    prefix on, found none and asserted at each throw. On the iPhone 5 the
    description of a class is its name -- by itself, as an array's item, joined
    in a list and through -valueForKey: -- and an instance's begins with it
    (tools/devprobe, fw_own_name).
    """
    print("\nA class's name in a framework's text")
    said = _names_in_text()
    check("the texts' code builds and runs", said.get("error"), None)
    check("NSObject's description of a class of the guest's is its name, of an instance has it, inside Foundation too",
          [said.get(k) for k in ("a class", "an instance", "classes in an array", "classes joined", "by a key",
                                 "an observed one")],
          ["Thing", "<Thing: 0x>", "(Thing,NSString)", "Thing,NSString", "Thing", "<Thing: 0x>"])
    check("...one that lost the race for a name and one of Swift's as NSStringFromClass tells them; another app's and, "
          "asked by the launcher, a stand-in keep theirs",
          [said.get(k) for k in ("the one that lost a name", "a Swift one", "another app's",
                                 "a stand-in, asked by the launcher", "a stand-in's instance, asked so")],
          ["Lost", "Main.Swift", "ios32_com_example_other_Theirs", "Ios32UserDefaults", "<Ios32UserDefaults: 0x>"])
    check("a text a guest is answered has every such name told, a stand-in's by the class it stands for",
          [said.get(k) for k in ("a text that names several", "a list of such", "a stand-in's class",
                                 "the launcher's application", "its class", "a reason")],
          ["<View: 0x; layer = <NSUserDefaults: 0x>; next = <Thing: 0x>>",
           '("<View: 0x; layer = <NSUserDefaults: 0x>; next = <Thing: 0x>>")', "NSUserDefaults",
           "<UIApplication: 0x>", "UIApplication", "-[Thing x]: sent to <NSKVONotifying_Thing 0x>"])
    check("...and one that has none is the same string",
          [said.get(k) for k in ("one with no name of the era", "a text with none", "no text", "no string")],
          ["Ios32Unnamed", "itself", "none", "itself"])
    off = _names_in_text(IOS32_NAMES_IN_TEXT="0")
    check("IOS32_NAMES_IN_TEXT=0 leaves the registered names",
          [off.get(k) for k in ("a class", "a list of such")],
          ["ios32_com_example_app_Thing",
           '("<ios32_com_example_app_View: 0x; layer = <Ios32UserDefaults: 0x>; next = '
           '<ios32_com_example_app_Thing: 0x>>")'])
    src = read_source("core/src/bridge/objc_bridge.mm")
    retold = src[src.index("void* ObjCBridge::retoldResult("):]
    check("a send's answer is told so, of the selectors that write about objects, and not a string asked for its own",
          ("if (tellsOfObjects(selector)) return true;" in src[src.index("bool retellsResult("):][:900],
           "if (tellsOfObjects(selector) && result != receiver) result = textWithGuestNames(result, receiver);"
           in retold[:400]), (True, True))
    check("...so is a %@ of the guest's, and the prefix is noted with the bundle's path",
          (src.count("textWithGuestNames((void*)said, (void*)obj)"), src.count("textWithGuestNames((void*)era, (void*)obj)"),
           "class_prefix_ = classPrefixFor(path);\n    noteClassPrefix(classPrefix());" in src,
           "installEraDescriptions();\n    installGuestNamesInDescriptions();" in src), (1, 1, True, True))


# A program that asks strings for places before their first character. Each function answers one word: a unit, or two of
# them, the first in the upper half.
_BEFORE_THE_FIRST = """
typedef signed char BOOL;
typedef unsigned short unichar;
typedef struct _NSRange { unsigned location, length; } NSRange;
@interface NSObject { Class isa; }
+ (id)alloc;
- (id)init;
@end
@interface NSString : NSObject
+ (id)stringWithFormat:(NSString *)format, ...;
- (NSString *)stringByPaddingToLength:(unsigned)length withString:(NSString *)with startingAtIndex:(unsigned)at;
- (unsigned)length;
- (unichar)characterAtIndex:(unsigned)at;
- (void)getCharacters:(unichar *)into range:(NSRange)range;
- (NSString *)substringWithRange:(NSRange)range;
- (NSString *)substringFromIndex:(unsigned)from;
- (NSString *)substringToIndex:(unsigned)to;
- (NSRange)rangeOfString:(NSString *)what options:(unsigned)options range:(NSRange)range;
@end
@interface NSMutableString : NSString
+ (id)stringWithString:(NSString *)string;
- (void)deleteCharactersInRange:(NSRange)range;
@end
// The guest's own: what it has before its first is its own business.
@interface Own : NSString
@end
@implementation Own
- (unsigned)length { return 3; }
- (unichar)characterAtIndex:(unsigned)at { return 'a' + at; }
@end

struct literal { void *isa; unsigned flags; const void *units; unsigned length; };
#define BEFORE ((unsigned)-1)
static NSRange from(unsigned at, unsigned length) { NSRange r = {at, length}; return r; }
static NSString *made(void) { return [NSString stringWithFormat:@"%@ %d", @"made by a format", 7]; }
static NSString *wide(void) { return [NSString stringWithFormat:@"%@%d", @"\u65e5\u672c\u8a9e", 7]; }
static NSString *padded(unsigned n) { return [@"" stringByPaddingToLength:n withString:@"long " startingAtIndex:0]; }
static unsigned two(const unichar *b) { return (unsigned)b[0] << 16 | b[1]; }
static unsigned got(NSString *s, NSRange r) {
    unichar b[3] = {7, 7, 7};
    [s getCharacters:b range:r];
    return b[2] == 7 ? two(b) : 0xbad;
}
static unsigned cut(NSString *s, NSRange r) {
    NSString *const part = [s substringWithRange:r];
    if ([part length] != r.length) return 0xbad;
    return r.length == 1 ? [part characterAtIndex:0]
                         : (unsigned)[part characterAtIndex:0] << 16 | [part characterAtIndex:1];
}

static NSString *few(void) { return [NSString stringWithFormat:@"%@", @"few"]; }
unsigned fewOne(void) { return [few() characterAtIndex:BEFORE]; }
unsigned fewGot(void) { return got(few(), from(BEFORE, 2)); }
unsigned fewFurther(void) { return got(few(), from(BEFORE - 1, 2)); }
unsigned fewNegative(void) { return got(few(), from(BEFORE, 0x80000000u)); }
unsigned fewCut(void) { return cut(few(), from(BEFORE, 2)); }
unsigned formatOne(void) { return [made() characterAtIndex:BEFORE]; }
unsigned fromOne(void) { return [[made() substringFromIndex:5] characterAtIndex:BEFORE]; }
unsigned toOne(void) { return [[made() substringToIndex:5] characterAtIndex:BEFORE]; }
unsigned mutableOne(void) { return [[NSMutableString stringWithString:@"one that can be changed"] characterAtIndex:BEFORE]; }
unsigned wideOne(void) { return [wide() characterAtIndex:BEFORE]; }
unsigned mostOne(void) { return [padded(255) characterAtIndex:BEFORE]; }
unsigned moreOne(void) { return [padded(300) characterAtIndex:BEFORE]; }
unsigned getNone(void) { return got(made(), from(BEFORE, 0)); }
unsigned getOne(void) { return got(made(), from(BEFORE, 1)); }
unsigned getTwo(void) { return got(made(), from(BEFORE, 2)); }
unsigned getWide(void) { return got(wide(), from(BEFORE, 2)); }
unsigned getEarly(void) { return got(made(), from(BEFORE - 2, 1)); }
unsigned subOne(void) { return cut(made(), from(BEFORE, 1)); }
unsigned subTwo(void) { return cut(made(), from(BEFORE, 2)); }
unsigned subWide(void) { return cut(wide(), from(BEFORE, 2)); }
unsigned subAll(void) { return cut(made(), from(BEFORE, 19)) == 0xbad ? 0xbad : 1; }

// Two literals, and what the image has before the first unit of each.
static NSString *const narrowLiteral = @"a literal of the image's";
static NSString *const wideLiteral = @"\u6587\u5b57\u5217";
unsigned literalAsked(void) { return (unsigned)[narrowLiteral characterAtIndex:BEFORE - 1] << 16 | [narrowLiteral characterAtIndex:BEFORE]; }
unsigned literalThere(void) {
    const unsigned char *u = ((const struct literal *)narrowLiteral)->units;
    return (unsigned)u[-2] << 16 | u[-1];
}
unsigned wideAsked(void) { return (unsigned)[wideLiteral characterAtIndex:BEFORE - 1] << 16 | [wideLiteral characterAtIndex:BEFORE]; }
unsigned wideThere(void) {
    const unichar *u = ((const struct literal *)wideLiteral)->units;
    return two(u - 2);
}

unsigned pastTheEnd(void) { return [made() characterAtIndex:18]; }
unsigned farBack(void) { return [made() characterAtIndex:0x80000000u]; }
unsigned subNone(void) { return [[made() substringWithRange:from(BEFORE, 0)] length]; }
unsigned subEarly(void) { return cut(made(), from(BEFORE - 2, 1)); }
unsigned subTooLong(void) { return [[made() substringWithRange:from(BEFORE, 20)] length]; }
unsigned findOne(void) { return [made() rangeOfString:@"a" options:0 range:from(BEFORE, 1)].length; }
unsigned deleteOne(void) {
    NSMutableString *const m = [NSMutableString stringWithString:@"abcdef"];
    [m deleteCharactersInRange:from(BEFORE, 1)];
    return [m length];
}
unsigned ownOne(void) { return cut([[Own alloc] init], from(BEFORE, 1)); }
"""


@tier("mac")
def check_a_place_before_a_strings_first_character_is_answered() -> None:
    """A string asked for the character at -1 answers with what lay there, as an iPhone 5 does, and does not raise.

    A place is an NSUInteger and CoreFoundation of the guest's day compared it with the length as a signed number, so that
    -1 was let by and read the byte before the characters: the string's length, where it is made at run time. A game's
    wrapping of its dialogue looks at the character before the one it is at, for a line's end, and begins at its first;
    here it raised out of the frame, and the page of the dialogue was asked for again inside itself at the next touch until
    the stack ran out. The answers are the phone's (tests/data/device_string_before_iphone5_ios9.txt)."""
    print("\na place before a string's first character")
    phone = dict(line.split("\t") for line in
                 (ROOT / "tests/data/device_string_before_iphone5_ios9.txt").read_text().splitlines() if line[0] != "#")

    def first(what: str) -> int:
        return int(phone["char." + what].split("; ")[0])

    def units(answer: str, n: int) -> int:
        words = [int(w) for w in answer.split()]
        return words[0] if n == 1 else words[0] << 16 | words[1]
    with tempfile.TemporaryDirectory() as tmp:
        stub = _FOUNDATION_STUB.replace("dyld_stub_binder ]", "dyld_stub_binder, _objc_alloc, _objc_alloc_init, _objc_msgSend, "
                                        "_objc_msgSend_stret, ___CFConstantStringClassReference ]").replace(
            "NSOperation ]", "NSString, NSMutableString ]")
        image = _class_image(Path(tmp), _BEFORE_THE_FIRST, stub)
        names = subprocess.run(["xcrun", "nm", str(Path(tmp) / "a.dylib")], capture_output=True, text=True).stdout
        at = {name: "0x" + addr for addr, name in re.findall(r"^([0-9a-f]+) . _(\w+)$", names, re.M)}

        def says(entry: str) -> object:
            r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--linked-sdk", "8.0", "--guestcall", at[entry]],
                               capture_output=True, text=True, errors="replace", timeout=120)
            word = re.search(r"returned (?:guest memory )?(0x[0-9a-f]+|zero)", re.sub(r"\033\[[0-9;]*m", "", r.stdout))
            if word:
                return int(word[1].replace("zero", "0"), 0)
            raised = re.search(r"stopped: .*exception from -\[\S+ (\S+)\]: (.*) out of bounds", r.stdout)
            if not raised:
                return r.stdout[-300:]
            # The refusal is of the send the guest made, and not of one made here to answer it.
            return "raised" if raised[1] == "getCharacters:range:" or "getCharacters:" not in raised[2] else raised[0]
        asked = {"formatOne": "format", "fromOne": "from", "toOne": "to", "mutableOne": "mutable", "wideOne": "wide",
                 "mostOne": "255"}
        check("the character at -1 is the phone's, by the kind of string",
              {k: says(k) for k in asked}, {k: first(v) for k, v in asked.items()})
        check("...and of one whose length is no byte", says("moreOne"), int(phone["c.long"].split("; ")[0]))
        gets, wides = phone["range.get.narrow"].split("; "), phone["range.get.wide"].split("; ")
        check("...and so are a run of them from there, of none, of one and of two",
              [says(k) for k in ("getNone", "getOne", "getTwo", "getWide")],
              [units(gets[0], 2), units(gets[1], 2), units(gets[2], 2), units(wides[2], 2)])
        subs = phone["range.sub.narrow"].split("; ")
        check("...and a string cut out from there",
              [says(k) for k in ("subOne", "subTwo", "subWide", "subAll")],
              [units(subs[1], 1), units(subs[2], 2), units(phone["range.sub.wide"].split("; ")[2], 2), 1])
        check("...and of a string so short that it is in its own pointer here", [says(k) for k in ("fewOne", "fewGot", "fewCut")],
              [3, 3 << 16 | ord("f"), 3 << 16 | ord("f")])
        check("...which has nothing further back than its length", says("fewFurther"), 3)
        there = says("literalThere")
        check("a literal's is what the image has before it", (says("literalAsked"), there != 0), (there, True))
        check("...in its own unit", says("wideAsked"), says("wideThere"))
        check("a run that ends before the first is let by too", says("getEarly"), 7)
        still = {"pastTheEnd": phone["char.format"].split("; ")[2], "subNone": subs[0],
                 "findOne": phone["range.find.narrow"].split("; ")[1], "deleteOne": phone["change.delete.some"]}
        check("what the phone refuses is refused still", {k: says(k) for k in still}, still)
        check("...and what runs past the end, or lies further back than any string answered for, or is asked of a class of "
              "the guest's own", [says(k) for k in ("subEarly", "subTooLong", "farBack", "fewNegative", "ownOne")],
              ["raised"] * 5)
    # CoreFoundation's own two are answered by a part that is built for a device alone.
    src = read_source("core/src/bridge/cg_bridge.mm")
    both = src[src.index('if (sym == "_CFStringGetCharacterAtIndex" || sym == "_CFStringGetCharacters") {'):]
    both = both[:both.index("// A copy of a container is the same kind of container.")]
    check("the two functions of CoreFoundation's ask the same of it",
          ("if (s && at < 0) {\n                ret(objc.unitBeforeTheFirst(s, at));" in both,
           "for (; at < 0 && n > 0; ++at, --n) *chars++ = objc.unitBeforeTheFirst(s, at);" in both), (True, True))
