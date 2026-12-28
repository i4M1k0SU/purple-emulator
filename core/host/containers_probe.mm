// m32run --containers: CoreFoundation's containers over a guest's own
// callbacks, called as a guest calls them. The calls and the lines are those
// of tools/devprobe/cases/fw_containers.m, in its order: which of the
// callbacks each call ran, with what, and what it answered, for
// tests/data/device_containers_iphone5_ios9.txt to be held against.
//
// A member of the guest's is eight bytes, a text and a number, and said as
// "a1". A key of the last part is an object of this side's that says what it
// is sent. The arm in core/host/m32run/probe_containers.cpp makes the
// interpreter, the memory and the guest's functions, whose log is read here:
// a count, and then the function, its first argument and its second.
#include <Foundation/Foundation.h>

#include <algorithm>
#include <cstdio>
#include <cstring>
#include <functional>
#include <string>
#include <vector>

#include "ios32/guest_memory.h"
#include "ios32/objc_bridge.h"

namespace {

std::vector<std::string> g_events;
std::function<void()> g_read_log;

}  // namespace

@interface ProbeContainerKey : NSObject <NSCopying> {
@public
    char _text;
    int _number;
}
- (unsigned)probeText;
@end

static std::string keyName(id key) {
    if (!key) return "null";
    ProbeContainerKey* k = key;
    return std::string(1, k->_text) + std::to_string(k->_number);
}
static void keySays(const std::string& what) {
    g_read_log();
    g_events.push_back(what);
}

@implementation ProbeContainerKey
- (unsigned)probeText {
    return static_cast<unsigned char>(_text);
}
- (id)copyWithZone:(NSZone*)zone {
    keySays("-copy " + keyName(self));
    ProbeContainerKey* made = [[ProbeContainerKey alloc] init];
    made->_text = _text;
    made->_number = _number + 10;
    // The guest's -retain callback only writes itself down, so nothing in the
    // container holds what it was given.
    (void)CFBridgingRetain(made);
    return made;
}
- (BOOL)isEqual:(id)other {
    keySays("-isEqual " + keyName(self) + " " + keyName(other));
    return ((ProbeContainerKey*)other)->_text == _text;
}
- (NSUInteger)hash {
    keySays("-hash " + keyName(self));
    return static_cast<unsigned char>(_text);
}
@end

int ios32ContainersProbe(ios32::ObjCBridge& bridge, ios32::GuestMemory& memory, uint32_t scratch,
                         uint32_t log, const uint32_t (&functions)[7],
                         const std::function<uint32_t(const char*, const std::vector<uint32_t>&)>& cf) {
    @autoreleasepool {
        const auto [f_retain, f_copy, f_release, f_equal, f_hash, f_key_equal, f_key_hash] = functions;
        auto nameOf = [&](uint32_t word) -> std::string {
            if (!word) return "null";
            if (id key = (id)bridge.objectFor(word); key && bridge.messageable(key) &&
                                                     [key isKindOfClass:ProbeContainerKey.class])
                return keyName(key);
            if (memory.regionEnd(word) < uint64_t(word) + 8) return "?";
            char text[5] = {};
            memcpy(text, memory.host(word), 4);
            return text + std::to_string(memory.read<uint32_t>(word + 4));
        };
        g_read_log = [&] {
            static const char* const kNames[] = {"?", "retain", "copy", "release", "equal", "hash"};
            const uint32_t n = memory.read<uint32_t>(log);
            memory.write<uint32_t>(log, 0);
            for (uint32_t i = 0; i < n; ++i) {
                const uint32_t at = log + 4 + i * 12, kind = memory.read<uint32_t>(at);
                std::string e = kNames[kind <= 5 ? kind : 0];
                e += " " + nameOf(memory.read<uint32_t>(at + 4));
                if (kind == 4) e += " " + nameOf(memory.read<uint32_t>(at + 8));
                g_events.push_back(e);
            }
        };
        std::string group;
        auto forget = [&] {
            g_read_log();
            g_events.clear();
        };
        auto say = [&](const char* call, const std::string& answer, bool sorted = false) {
            g_read_log();
            if (sorted) std::sort(g_events.begin(), g_events.end());
            std::string line;
            for (const std::string& e : g_events) line += (line.empty() ? "" : ", ") + e;
            printf("fw.containers.%s.%s: %s -> %s\n", group.c_str(), call, line.c_str(),
                   answer.empty() ? "empty" : answer.c_str());
            g_events.clear();
        };
        uint32_t next = scratch;
        auto words = [&](std::initializer_list<uint32_t> list) {
            const uint32_t at = next;
            for (uint32_t w : list) {
                memory.write<uint32_t>(next, w);
                next += 4;
            }
            next = (next + 7) & ~7u;
            return at;
        };
        int number = 0;
        auto make = [&](char text) {
            return words({static_cast<uint32_t>(static_cast<unsigned char>(text)),
                          static_cast<uint32_t>(++number)});
        };
        const uint32_t out = words({0, 0}), lists = words({0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                                                          0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0});
        auto joined = [&](std::vector<std::string> names) {
            std::sort(names.begin(), names.end());
            std::string s;
            for (const std::string& n : names) s += (s.empty() ? "" : " ") + n;
            return s;
        };
        auto pairsOf = [&](uint32_t d) {
            const uint32_t n = cf("_CFDictionaryGetCount", {d});
            if (n > 16) return std::string("too many");
            cf("_CFDictionaryGetKeysAndValues", {d, lists, lists + 64});
            std::vector<std::string> names;
            for (uint32_t i = 0; i < n; ++i)
                names.push_back(nameOf(memory.read<uint32_t>(lists + i * 4)) + "=" +
                                nameOf(memory.read<uint32_t>(lists + 64 + i * 4)));
            return joined(names);
        };
        auto membersOf = [&](const char* count, const char* values, uint32_t of) {
            const uint32_t n = cf(count, {of});
            if (n > 16) return std::string("too many");
            cf(values, {of, lists});
            std::vector<std::string> names;
            for (uint32_t i = 0; i < n; ++i)
                names.push_back(nameOf(memory.read<uint32_t>(lists + i * 4)));
            return joined(names);
        };
        auto setOf = [&](uint32_t s) { return membersOf("_CFSetGetCount", "_CFSetGetValues", s); };
        auto bagOf = [&](uint32_t b) { return membersOf("_CFBagGetCount", "_CFBagGetValues", b); };
        auto at = [&](uint32_t array, uint32_t i) {
            return nameOf(cf("_CFArrayGetValueAtIndex", {array, i}));
        };
        auto send = [&](uint32_t receiver, const char* sel, std::vector<uint32_t> args = {}) {
            args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
            return cf("_objc_msgSend", args);
        };
        auto yes = [](uint32_t is) { return std::string(is & 0xFF ? "yes" : "no"); };
        auto num = [](uint32_t n) { return std::to_string(static_cast<int32_t>(n)); };
        auto present = [&](uint32_t got) {
            return num(got & 0xFF) + " " + nameOf(memory.read<uint32_t>(out));
        };
        const uint32_t keys = words({0, f_retain, f_release, 0, f_equal, f_hash});
        const uint32_t copied_keys = words({0, f_copy, f_release, 0, f_equal, f_hash});
        const uint32_t values = words({0, f_retain, f_release, 0, f_equal});
        const uint32_t copied_values = words({0, f_copy, f_release, 0, f_equal});

        {
            group = "dictionary";
            const uint32_t d = cf("_CFDictionaryCreateMutable", {0, 0, keys, values});
            const uint32_t a1 = make('a'), a2 = make('a'), a3 = make('a'), b4 = make('b'), b5 = make('b');
            const uint32_t v6 = make('v'), v7 = make('v'), w8 = make('w'), w9 = make('w');
            cf("_CFDictionarySetValue", {d, a1, v6});
            say("set-absent", pairsOf(d));
            say("get", nameOf(cf("_CFDictionaryGetValue", {d, a2})));
            say("get-absent", nameOf(cf("_CFDictionaryGetValue", {d, b4})));
            say("get-if-present", present(cf("_CFDictionaryGetValueIfPresent", {d, a2, out})));
            say("contains-key", yes(cf("_CFDictionaryContainsKey", {d, a2})));
            say("count-of-key", num(cf("_CFDictionaryGetCountOfKey", {d, a3})));
            say("contains-value", yes(cf("_CFDictionaryContainsValue", {d, v7})));
            say("contains-value-absent", yes(cf("_CFDictionaryContainsValue", {d, w8})));
            say("count-of-value", num(cf("_CFDictionaryGetCountOfValue", {d, v7})));
            cf("_CFDictionarySetValue", {d, a2, w8});
            say("set-present", pairsOf(d));
            cf("_CFDictionaryAddValue", {d, a3, v7});
            say("add-present", pairsOf(d));
            cf("_CFDictionaryAddValue", {d, b4, v7});
            say("add-absent", pairsOf(d));
            cf("_CFDictionaryReplaceValue", {d, a3, w9});
            say("replace-present", pairsOf(d));
            const uint32_t c10 = make('c');
            cf("_CFDictionaryReplaceValue", {d, c10, w9});
            say("replace-absent", pairsOf(d));
            const uint32_t copy = cf("_CFDictionaryCreateCopy", {0, d});
            say("copy", pairsOf(copy), true);
            say("copy-get", nameOf(cf("_CFDictionaryGetValue", {copy, b5})));
            cf("_CFDictionaryRemoveValue", {d, b5});
            say("remove-present", pairsOf(d));
            cf("_CFDictionaryRemoveValue", {d, c10});
            say("remove-absent", pairsOf(d));
            cf("_CFDictionaryRemoveAllValues", {d});
            say("remove-all", pairsOf(d));
            cf("_CFDictionarySetValue", {d, a1, v6});
            forget();
            say("objectForKey", nameOf(send(d, "objectForKey:", {a3})));
            send(d, "removeObjectForKey:", {a3});
            say("removeObjectForKey", pairsOf(d));
            const uint32_t made = cf("_CFDictionaryCreate", {0, words({a1, b4, a2}), words({v6, v7, w8}), 3,
                                                             copied_keys, values});
            say("create", pairsOf(made));
            const uint32_t copied = cf("_CFDictionaryCreateMutableCopy", {0, 0, made});
            say("create-copied", pairsOf(copied), true);
            cf("_CFDictionarySetValue", {copied, a3, w9});
            say("create-copied-set", pairsOf(copied));
            cf("_CFRelease", {copy});
            say("released", "null", true);
        }
        {
            group = "set";
            number = 0;
            const uint32_t s = cf("_CFSetCreateMutable", {0, 0, keys});
            const uint32_t a1 = make('a'), a2 = make('a'), a3 = make('a'), b4 = make('b'), b5 = make('b'),
                           c6 = make('c');
            cf("_CFSetAddValue", {s, a1});
            say("add-absent", setOf(s));
            cf("_CFSetAddValue", {s, a2});
            say("add-present", setOf(s));
            say("get", nameOf(cf("_CFSetGetValue", {s, a2})));
            say("get-absent", nameOf(cf("_CFSetGetValue", {s, b4})));
            say("get-if-present", present(cf("_CFSetGetValueIfPresent", {s, a3, out})));
            say("contains", yes(cf("_CFSetContainsValue", {s, a2})));
            say("count-of", num(cf("_CFSetGetCountOfValue", {s, a2})));
            cf("_CFSetSetValue", {s, a2});
            say("set-present", setOf(s));
            cf("_CFSetSetValue", {s, b4});
            say("set-absent", setOf(s));
            cf("_CFSetReplaceValue", {s, a3});
            say("replace-present", setOf(s));
            cf("_CFSetReplaceValue", {s, c6});
            say("replace-absent", setOf(s));
            const uint32_t copy = cf("_CFSetCreateCopy", {0, s});
            say("copy", setOf(copy), true);
            say("copy-get", nameOf(cf("_CFSetGetValue", {copy, b5})));
            cf("_CFSetRemoveValue", {s, b5});
            say("remove-present", setOf(s));
            cf("_CFSetRemoveValue", {s, c6});
            say("remove-absent", setOf(s));
            say("member", nameOf(send(s, "member:", {a1})));
            say("containsObject", yes(send(s, "containsObject:", {a1})));
            send(s, "addObject:", {b5});
            say("addObject-absent", setOf(s));
            send(s, "addObject:", {b4});
            say("addObject-present", setOf(s));
            send(s, "removeObject:", {b4});
            say("removeObject", setOf(s));
            cf("_CFSetRemoveAllValues", {s});
            say("remove-all", setOf(s));
            say("create", setOf(cf("_CFSetCreate", {0, words({a1, b4, a2}), 3, keys})));
        }
        {
            group = "bag";
            number = 0;
            const uint32_t b = cf("_CFBagCreateMutable", {0, 0, keys});
            const uint32_t a1 = make('a'), a2 = make('a'), a3 = make('a'), b4 = make('b'), b5 = make('b'),
                           c6 = make('c');
            cf("_CFBagAddValue", {b, a1});
            say("add-absent", bagOf(b));
            cf("_CFBagAddValue", {b, a2});
            say("add-present", bagOf(b));
            say("get", nameOf(cf("_CFBagGetValue", {b, a3})));
            say("get-absent", nameOf(cf("_CFBagGetValue", {b, b4})));
            say("get-if-present", present(cf("_CFBagGetValueIfPresent", {b, a3, out})));
            say("contains", yes(cf("_CFBagContainsValue", {b, a3})));
            say("count-of", num(cf("_CFBagGetCountOfValue", {b, a3})));
            cf("_CFBagSetValue", {b, a3});
            say("set-present", bagOf(b));
            cf("_CFBagSetValue", {b, b4});
            say("set-absent", bagOf(b));
            cf("_CFBagReplaceValue", {b, a1});
            say("replace-present", bagOf(b));
            cf("_CFBagReplaceValue", {b, c6});
            say("replace-absent", bagOf(b));
            const uint32_t copy = cf("_CFBagCreateCopy", {0, b});
            say("copy", bagOf(copy), true);
            say("copy-count-of", num(cf("_CFBagGetCountOfValue", {copy, a2})));
            cf("_CFBagRemoveValue", {b, a2});
            say("remove-one-of-two", bagOf(b));
            cf("_CFBagRemoveValue", {b, a2});
            say("remove-last", bagOf(b));
            cf("_CFBagRemoveValue", {b, a2});
            say("remove-absent", bagOf(b));
            cf("_CFBagAddValue", {b, b5});
            forget();
            cf("_CFBagRemoveAllValues", {b});
            say("remove-all", bagOf(b));
            say("create", bagOf(cf("_CFBagCreate", {0, words({a1, b4, a2}), 3, keys})));
        }
        {
            group = "array";
            number = 0;
            const uint32_t a = cf("_CFArrayCreateMutable", {0, 0, values});
            const uint32_t a1 = make('a'), b2 = make('b'), a3 = make('a'), a4 = make('a'), c5 = make('c');
            for (uint32_t m : {a1, b2, a3}) cf("_CFArrayAppendValue", {a, m});
            forget();
            say("contains", yes(cf("_CFArrayContainsValue", {a, 0, 3, a4})));
            say("contains-itself", yes(cf("_CFArrayContainsValue", {a, 0, 3, a3})));
            say("contains-absent", yes(cf("_CFArrayContainsValue", {a, 0, 3, c5})));
            say("count-of", num(cf("_CFArrayGetCountOfValue", {a, 0, 3, a4})));
            say("first-index", num(cf("_CFArrayGetFirstIndexOfValue", {a, 0, 3, a4})));
            say("last-index", num(cf("_CFArrayGetLastIndexOfValue", {a, 0, 3, a4})));
            say("first-index-from-one", num(cf("_CFArrayGetFirstIndexOfValue", {a, 1, 2, a4})));
            say("first-index-absent", num(cf("_CFArrayGetFirstIndexOfValue", {a, 0, 3, c5})));
            const uint32_t made = cf("_CFArrayCreate", {0, words({a1, b2}), 2, copied_values});
            say("create", at(made, 0) + " " + at(made, 1));
            const uint32_t copy = cf("_CFArrayCreateMutableCopy", {0, 0, made});
            say("copy", at(copy, 0) + " " + at(copy, 1));
        }
        {
            group = "sends";
            number = 0;
            const uint32_t object_keys = words({0, f_retain, f_release, 0, f_key_equal, f_key_hash});
            const uint32_t object_values = words({0, f_retain, f_release, 0, f_key_equal});
            NSMutableArray* kept = [NSMutableArray array];
            auto key = [&](char text) {
                ProbeContainerKey* k = [[ProbeContainerKey alloc] init];
                k->_text = text;
                k->_number = ++number;
                [kept addObject:k];
                return bridge.handleFor((void*)k);
            };
            const uint32_t d = cf("_CFDictionaryCreateMutable", {0, 0, object_keys, object_values});
            const uint32_t a1 = key('a'), a2 = key('a'), b3 = key('b'), b4 = key('b'), v5 = key('v'),
                           w6 = key('w'), v7 = key('v');
            send(d, "setObject:forKey:", {v5, a1});
            say("setObject-forKey-absent", pairsOf(d));
            say("objectForKey", nameOf(send(d, "objectForKey:", {a2})));
            say("objectForKey-absent", nameOf(send(d, "objectForKey:", {b3})));
            say("subscript", nameOf(send(d, "objectForKeyedSubscript:", {a2})));
            send(d, "setObject:forKey:", {w6, a2});
            say("setObject-forKey-present", pairsOf(d));
            send(d, "setObject:forKeyedSubscript:", {v5, b3});
            say("subscript-set", pairsOf(d));
            say("allKeysForObject", num(send(send(d, "allKeysForObject:", {v7}), "count")));
            say("allKeys", num(send(send(d, "allKeys"), "count")));
            const uint32_t copy = send(d, "copy");
            say("copy", pairsOf(copy), true);
            say("copy-objectForKey", nameOf(send(copy, "objectForKey:", {b4})));
            send(d, "removeObjectForKey:", {b4});
            say("removeObjectForKey", pairsOf(d));
            send(d, "removeObjectForKey:", {b4});
            say("removeObjectForKey-absent", pairsOf(d));
            send(d, "removeAllObjects");
            say("removeAllObjects", pairsOf(d));
            const uint32_t s = cf("_CFSetCreateMutable", {0, 0, object_keys});
            send(s, "addObject:", {a1});
            say("set-addObject-absent", setOf(s));
            send(s, "addObject:", {a2});
            say("set-addObject-present", setOf(s));
            say("set-member", nameOf(send(s, "member:", {a2})));
            say("set-containsObject", yes(send(s, "containsObject:", {a2})));
            say("set-containsObject-absent", yes(send(s, "containsObject:", {b3})));
            send(s, "removeObject:", {a2});
            say("set-removeObject", setOf(s));
            const uint32_t list = cf("_CFArrayCreateMutable", {0, 0, object_values});
            send(list, "addObject:", {a1});
            send(list, "addObject:", {b3});
            say("array-addObject", num(send(list, "count")));
            say("array-containsObject", yes(send(list, "containsObject:", {a2})));
            say("array-indexOfObject", num(send(list, "indexOfObject:", {b4})));
            say("array-indexOfObjectIdenticalTo",
                send(list, "indexOfObjectIdenticalTo:", {b4}) == 0x7FFFFFFF ? "not found" : "found");
            send(list, "replaceObjectAtIndex:withObject:", {0, a2});
            say("array-replaceObjectAtIndex", nameOf(send(list, "objectAtIndex:", {0})));
            send(list, "removeObject:", {b4});
            say("array-removeObject", num(send(list, "count")));
        }
        g_read_log = nullptr;
    }
    return 0;
}
