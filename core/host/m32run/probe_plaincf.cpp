// Part of core/host/m32run.cpp: main's probe --plaincf.
        if (do_plaincf) {
            hdr("plain containers, asked both ways");
            // A container made with null callbacks holds the guest's own
            // words, and CoreFoundation compares them as words. Its C
            // functions are bridged that way: what CFDictionarySetValue is
            // given is what it keeps. An Objective-C send to the same
            // container goes through the marshalling every send goes
            // through, which turns an object argument into the host object
            // it names -- so -objectForKey: asked with the very word
            // CFDictionarySetValue was given looked for a host address the
            // dictionary had never seen, and answered nil.
            //
            // So each container below is filled through the C functions and
            // asked through sends, with the words a guest would use: two of
            // the image's own constant strings where it has them, which is
            // what CFSTR() is, and handles otherwise. Every expected answer
            // is the word that went in.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0300000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            auto args_in = [&](const std::vector<uint32_t>& args) {
                for (uint32_t& r : probe.cpu().r) r = 0;
                const uint32_t sp = scratch + 0x7000;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4, args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
            };
            // A C function, by the bridge that answers it: one written by
            // hand, or failing that whatever the guest's import would reach.
            auto cf = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                args_in(args);
                std::string serr;
                if (bridge.cg().call(sym, probe, memory, bridge, &serr)) return probe.cpu().r[0];
                args_in(args);
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return 0xDEADBEEFu;
                return probe.cpu().r[0];
            };
            // A send, as the guest's objc_msgSend has it.
            const uint32_t send_idx =
                loader.importIndexForTrap(loader.trapForSymbol("_objc_msgSend"));
            if (send_idx == UINT32_MAX) {
                printf("  this image imports no objc_msgSend\n");
                return 1;
            }
            auto send = [&](uint32_t receiver, const char* sel,
                            std::vector<uint32_t> rest = {}) -> uint32_t {
                std::vector<uint32_t> args = {receiver, bridge.guestSelector(sel)};
                args.insert(args.end(), rest.begin(), rest.end());
                args_in(args);
                if (!bridge.dispatch(probe, send_idx).handled) return 0xDEADBEEFu;
                return probe.cpu().r[0];
            };
            auto say = [&](const char* what, const char* answer) {
                printf("  %-29s  %s\n", what, answer);
            };
            // What a lookup answered, against the word that went in.
            auto hit = [&](const char* what, uint32_t got, uint32_t want) {
                say(what, got == want ? "the word that went in" : got == 0 ? "nil" : "another word");
            };
            auto yes = [&](const char* what, bool is) { say(what, is ? "yes" : "NO"); };

            // Three words of the guest's: constant strings out of the image
            // where it carries them, which the bridge answers with a host
            // string apiece, and handles to host strings where it does not.
            std::vector<uint32_t> words;
            if (const ImageSection* strings = img.findSection("__DATA", "__cfstring")) {
                for (uint32_t at = strings->addr;
                     at + 16 <= strings->addr + strings->size && words.size() < 3; at += 16)
                    if (bridge.isImageLiteral(at)) words.push_back(at);
            }
            yes("the words are image constants", words.size() == 3);
            if (words.size() < 3) {
                words = {bridge.handleFor((void*)CFSTR("message")),
                         bridge.handleFor((void*)CFSTR("loaded")),
                         bridge.handleFor((void*)CFSTR("other"))};
            }
            const uint32_t key = words[0], value = words[1], other = words[2];

            // The dictionary: no callbacks on either side.
            const uint32_t dict = cf("_CFDictionaryCreateMutable", {0, 0, 0, 0});
            cf("_CFDictionarySetValue", {dict, key, value});
            hit("CFDictionaryGetValue", cf("_CFDictionaryGetValue", {dict, key}), value);
            hit("objectForKey:", send(dict, "objectForKey:", {key}), value);
            hit("objectForKeyedSubscript:", send(dict, "objectForKeyedSubscript:", {key}), value);
            hit("valueForKey:", send(dict, "valueForKey:", {key}), value);
            say("a key that never went in", send(dict, "objectForKey:", {other}) == 0 ? "nil" : "NOT nil");
            // Its keys and its values, each as an array of the same words.
            {
                const uint32_t keys = send(dict, "allKeys");
                const uint32_t values = send(dict, "allValues");
                yes("allKeys is the one key",
                    send(keys, "count") == 1 && send(keys, "objectAtIndex:", {0}) == key);
                yes("allValues is the one value",
                    send(values, "count") == 1 && send(values, "objectAtIndex:", {0}) == value);
                // And walked with for-in, which hands over a state and a
                // buffer of its own and reads the words out of it.
                const uint32_t state = scratch + 0x100, buf = scratch + 0x200;
                memset(memory.host(state), 0, 64);
                std::vector<uint32_t> a = {dict,
                                           bridge.guestSelector("countByEnumeratingWithState:objects:count:"),
                                           state, buf, 16};
                args_in(a);
                const bool walked = bridge.dispatch(probe, send_idx).handled;
                const uint32_t n = probe.cpu().r[0];
                const uint32_t items = memory.read<uint32_t>(state + 4);
                yes("for-in reads the one key",
                    walked && n == 1 && items && memory.read<uint32_t>(items) == key);
            }
            // The same dictionary as a notification's userInfo, posted on
            // the local center and read where an observer is handed it. The
            // observer here is the host's, since no guest code is written at
            // run time; what a guest observer would send to is the handle of
            // the dictionary it is given, which is what is asked below.
            {
                static const void* seen = nullptr;
                seen = nullptr;
                CFNotificationCenterRef center = CFNotificationCenterGetLocalCenter();
                CFNotificationCenterAddObserver(
                    center, &seen,
                    [](CFNotificationCenterRef, void*, CFNotificationName, const void*,
                       CFDictionaryRef info) { seen = info; },
                    CFSTR("Ios32PlainProbeNotification"), nullptr,
                    CFNotificationSuspensionBehaviorDeliverImmediately);
                cf("_CFNotificationCenterPostNotification",
                   {bridge.handleFor((void*)center),
                    bridge.handleFor((void*)CFSTR("Ios32PlainProbeNotification")), 0, dict, 1});
                CFNotificationCenterRemoveEveryObserver(center, &seen);
                yes("an observer is handed it", seen != nullptr);
                yes("...and it is the same one", seen && seen == bridge.objectFor(dict));
                const uint32_t handed = seen ? bridge.handleFor(const_cast<void*>(seen)) : 0;
                hit("objectForKey: of the userInfo",
                    handed ? send(handed, "objectForKey:", {key}) : 0, value);
            }
            // A send that sets a key the C side put in changes that entry
            // rather than adding one beside it.
            send(dict, "setObject:forKey:", {other, key});
            yes("a send sets the same entry",
                cf("_CFDictionaryGetCount", {dict}) == 1 &&
                    cf("_CFDictionaryGetValue", {dict, key}) == other);
            send(dict, "removeObjectForKey:", {key});
            yes("removeObjectForKey: takes it",
                cf("_CFDictionaryGetCount", {dict}) == 0 &&
                    cf("_CFDictionaryContainsKey", {dict, key}) == 0);
            // And one filled by sends alone still answers sends.
            send(dict, "setObject:forKey:", {value, other});
            hit("set and asked by sends alone", send(dict, "objectForKey:", {other}), value);

            // An array and a set of the same kind.
            {
                const uint32_t array = cf("_CFArrayCreateMutable", {0, 0, 0});
                cf("_CFArrayAppendValue", {array, key});
                cf("_CFArrayAppendValue", {array, value});
                hit("objectAtIndex:", send(array, "objectAtIndex:", {1}), value);
                hit("lastObject", send(array, "lastObject"), value);
                yes("containsObject: of an array", send(array, "containsObject:", {value}) == 1 &&
                                                       send(array, "containsObject:", {other}) == 0);
                yes("indexOfObject:", send(array, "indexOfObject:", {value}) == 1 &&
                                          send(array, "indexOfObject:", {other}) == 0x7FFFFFFFu);
                send(array, "removeObject:", {key});
                yes("removeObject: of an array",
                    cf("_CFArrayGetCount", {array}) == 1 &&
                        cf("_CFArrayGetValueAtIndex", {array, 0}) == value);
                const uint32_t set = cf("_CFSetCreateMutable", {0, 0, 0});
                cf("_CFSetAddValue", {set, key});
                hit("member:", send(set, "member:", {key}), key);
                yes("containsObject: of a set", send(set, "containsObject:", {key}) == 1 &&
                                                    send(set, "containsObject:", {other}) == 0);
                send(set, "removeObject:", {key});
                yes("removeObject: of a set", cf("_CFSetGetCount", {set}) == 0);
            }

            // The control: a dictionary given the CFType callbacks, by a
            // callbacks record whose retain is the framework's. It holds
            // objects, is not noted as anything else, and a send and the C
            // function give the same answer for it as they always did.
            {
                const uint32_t cbs = scratch + 0x400;
                memory.write<uint32_t>(cbs + 4, loader.trapForSymbol("_CFRetain"));
                const uint32_t control = cf("_CFDictionaryCreateMutable", {0, 0, cbs, cbs});
                cf("_CFDictionarySetValue", {control, key, value});
                const void* host = bridge.objectFor(control);
                yes("the control holds objects",
                    host && !bridge.holdsPlainKeys(host) && !bridge.holdsPlainPointers(host) &&
                        CFDictionaryGetValue((CFDictionaryRef)host, bridge.objectFor(key)) ==
                            bridge.objectFor(value));
                const uint32_t by_c = cf("_CFDictionaryGetValue", {control, key});
                const uint32_t by_send = send(control, "objectForKey:", {key});
                yes("...and answers both alike",
                    by_c && by_c == by_send && bridge.objectFor(by_c) == bridge.objectFor(value));
                send(control, "removeObjectForKey:", {key});
                yes("...and gives up its key", cf("_CFDictionaryGetCount", {control}) == 0);
            }
            return 0;
        }
