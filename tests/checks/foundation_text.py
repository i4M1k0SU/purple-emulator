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

from tests.harness import M32RUN, PRIMARY_IMAGE, check, read_source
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
