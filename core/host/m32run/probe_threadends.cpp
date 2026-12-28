// Part of core/host/m32run.cpp: main's probe --threadends.
        if (do_threadends) {
            hdr("which thread, and a thread cancelled");
            // The image this is run with has the start routine, _waits, and its
            // two cleanup handlers. A thread's record, as _waits reads it.
            struct Record {
                uint32_t wait, arg[3], began, leave, inner, self, before, before_arg, went_on, count, routine[2], outer;
            };
            const uint32_t scratch = 0xC0B00000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x8000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            Interpreter probe(img, memory, loader);
            auto shim = [&](const char* symbol, const std::vector<uint32_t>& words) {
                for (size_t i = 0; i < words.size(); ++i) probe.cpu().r[i] = words[i];
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                BridgeResult br = bridge.dispatch(probe, loader.importIndexForTrap(loader.trapForSymbol(symbol)));
                if (!br.handled) printf("  %s: %s\n", symbol, br.error.c_str());
                return probe.cpu().r[0];
            };
            auto exported = [&](std::string_view name) -> uint32_t {
                for (uint32_t i = 0; i < img.exportCount(); ++i)
                    if (std::string_view(img.str(img.exports()[i].sym_off)) == name) return img.exports()[i].addr;
                return 0;
            };
            auto said = [](uint32_t e) {
                return e == 0 ? "0" : e == ESRCH ? "ESRCH" : e == EINVAL ? "EINVAL" : e == EDEADLK ? "EDEADLK" : "another";
            };
            auto settled = [](auto&& over) {
                for (int i = 0; i < 2000 && !over(); ++i) usleep(1000);
                return over();
            };
            const uint32_t handle = scratch + 0x10, value = scratch + 0x20, mutex = scratch + 0x40;
            const uint32_t cond = scratch + 0x80, buffer = scratch + 0x100, old = scratch + 0x140;
            uint32_t next_record = scratch + 0x1000;
            shim("_pthread_mutex_init", {mutex, 0});
            shim("_pthread_cond_init", {cond, 0});
            memcpy(memory.host(buffer), "/ios32-threadends", 18);
            shim("_sem_unlink", {buffer});
            const uint32_t named = shim("_sem_open", {buffer, 0x200 /* O_CREAT */, 0600, 0});
            shim("_sem_unlink", {buffer});
            int ends[2] = {-1, -1};
            pipe(ends);

            auto start = [&](const char* wait, std::array<uint32_t, 3> args, const char* before = nullptr,
                             uint32_t before_arg = 0) {
                Record* r = reinterpret_cast<Record*>(memory.host(next_record));
                *r = Record{};
                r->wait = loader.trapForSymbol(wait);
                for (int i = 0; i < 3; ++i) r->arg[i] = args[i];
                r->self = loader.trapForSymbol("_pthread_self");
                r->before = before ? loader.trapForSymbol(before) : 0;
                r->before_arg = before_arg;
                r->routine[0] = exported("_outer");
                r->routine[1] = exported("_inner");
                shim("_pthread_create", {handle, 0, exported("_waits"), next_record});
                next_record += 0x80;
                settled([&] { return __atomic_load_n(&r->began, __ATOMIC_ACQUIRE) != 0; });
                usleep(20000);
                return std::make_pair(memory.read<uint32_t>(handle), r);
            };
            auto leave = [&](Record* r) { __atomic_store_n(&r->leave, 1u, __ATOMIC_RELEASE); };

            // Who is there.
            const uint32_t me = shim("_pthread_self", {});
            auto [running, running_record] = start("_usleep", {2000});
            auto make = [&](uint32_t start_at) {
                shim("_pthread_create", {handle, 0, start_at, 3});
                const uint32_t t = memory.read<uint32_t>(handle);
                settled([&] { return bridge.threadFinished(t); });
                return t;
            };
            const uint32_t exits = loader.trapForSymbol("_pthread_exit");
            const uint32_t joined = make(exits), ended = make(exits), let_go = make(exits);
            shim("_pthread_join", {joined, value});
            shim("_pthread_detach", {let_go});
            printf("  pthread_kill with 0  running %s, ended %s, joined %s, detached %s, self %s, none %s\n",
                   said(shim("_pthread_kill", {running, 0})), said(shim("_pthread_kill", {ended, 0})),
                   said(shim("_pthread_kill", {joined, 0})), said(shim("_pthread_kill", {let_go, 0})),
                   said(shim("_pthread_kill", {me, 0})), said(shim("_pthread_kill", {0, 0})));
            printf("  pthread_kill with no signal  -1 %s, 32 %s, 99 %s, none and 99 %s\n",
                   said(shim("_pthread_kill", {running, UINT32_MAX})), said(shim("_pthread_kill", {running, 32})),
                   said(shim("_pthread_kill", {running, 99})), said(shim("_pthread_kill", {0, 99})));
            printf("  pthread_join refused  none %s, self %s, again %s, detached %s\n", said(shim("_pthread_join", {0, 0})),
                   said(shim("_pthread_join", {me, 0})), said(shim("_pthread_join", {joined, 0})),
                   said(shim("_pthread_join", {let_go, 0})));
            memory.write<uint32_t>(value, 0);
            printf("  cancelled after it ended  %s", said(shim("_pthread_cancel", {ended})));
            printf(", joined %s", said(shim("_pthread_join", {ended, value})));
            printf(" with %u, none %s\n", memory.read<uint32_t>(value), said(shim("_pthread_cancel", {0})));
            printf("  pthread_detach  none %s, joined %s,", said(shim("_pthread_detach", {0})),
                   said(shim("_pthread_detach", {joined})));
            printf(" running %s,", said(shim("_pthread_detach", {running})));
            printf(" again %s,", said(shim("_pthread_detach", {running})));
            printf(" joined then %s\n", said(shim("_pthread_join", {running, 0})));
            leave(running_record);

            // Its state and type.
            memory.write<uint32_t>(old, 77);
            shim("_pthread_setcancelstate", {0, old});
            printf("  its state  was %d,", memory.read<int32_t>(old));
            shim("_pthread_setcancelstate", {1, old});
            printf(" then %d,", memory.read<int32_t>(old));
            shim("_pthread_setcanceltype", {0, old});
            printf(" its type %d,", memory.read<int32_t>(old));
            shim("_pthread_setcanceltype", {2, 0});
            printf(" neither %s", said(shim("_pthread_setcancelstate", {7, 0})));
            printf(" %s\n", said(shim("_pthread_setcanceltype", {7, 0})));

            // Where it ends.
            auto [other, other_record] = start("_usleep", {2000});
            const struct {
                const char* label;
                const char* wait;
                std::array<uint32_t, 3> args;
                const char* before;
                uint32_t before_arg;
            } waits[] = {
                {"in usleep", "_usleep", {100000000}, nullptr, 0},
                {"in a condition wait", "_pthread_cond_wait", {cond, mutex}, "_pthread_mutex_lock", mutex},
                {"in sem_wait", "_sem_wait", {named}, nullptr, 0},
                {"in a read of a pipe", "_read", {static_cast<uint32_t>(ends[0]), buffer, 1}, nullptr, 0},
                {"in pthread_join", "_pthread_join", {other, 0}, nullptr, 0},
                {"in pthread_testcancel", "_pthread_testcancel", {}, nullptr, 0},
                {"in no such call", "_pthread_self", {}, nullptr, 0},
                {"refusing it", "_usleep", {20000}, "_pthread_setcancelstate", 0},
            };
            for (const auto& w : waits) {
                auto [thread, r] = start(w.wait, w.args, w.before, w.before_arg);
                const uint32_t id = thread;
                shim("_pthread_cancel", {id});
                bool over = false;
                for (int i = 0; i < 500 && !(over = bridge.threadFinished(id)); ++i) usleep(1000);
                leave(r);
                if (!over) {
                    shim("_pthread_cond_broadcast", {cond});
                    write(ends[1], "x", 1);
                    shim("_sem_post", {named});
                    settled([&] { return bridge.threadFinished(id); });
                }
                memory.write<uint32_t>(value, 77);
                const uint32_t rc = bridge.threadFinished(id) ? shim("_pthread_join", {id, value}) : 77;
                printf("  cancelled %s  %s, joined %s with %u, handlers %u %u%s\n", w.label,
                       r->went_on ? "went on" : over ? "ended" : "still there", said(rc), memory.read<uint32_t>(value),
                       r->inner, r->outer,
                       w.before && w.before_arg ? shim("_pthread_mutex_trylock", {mutex}) ? ", its mutex held" : ", its mutex free"
                                                : "");
            }
            leave(other_record);
            return 0;
        }
