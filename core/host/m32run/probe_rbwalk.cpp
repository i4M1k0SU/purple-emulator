// Part of core/host/m32run.cpp: main's probe --rbwalk.
        if (do_rbwalk) {
            hdr("a walk of a red-black tree through the loop");
            // Iterating a std::map or a std::set is one call of
            // std::_Rb_tree_increment a step, out of line in libstdc++, so an
            // import. The interpreter answers it inside its own loop
            // (Interpreter::fastImport, FastImport::RbNext and RbPrev) with
            // the walk LibcBridge::call's arm makes -- LibcBridge::rbStep --
            // and a link that is not mapped guest memory is left for the
            // bridge to refuse.
            //
            // The tree is seven nodes laid out in scratch as libstdc++ lays
            // out _Rb_tree_node_base -- colour, parent, left, right -- under a
            // header: 4 at the root, 2 and 6 red under it, 1 3 5 7 black
            // leaves. It is walked from the smallest node to the header and
            // back, by both spellings of each call, through the app's own
            // import traps. IOS32_ARITH_FAST=0 is the arm in which every step
            // stops.
            static const char* const kNames[4] = {
                "__ZSt18_Rb_tree_incrementPSt18_Rb_tree_node_base",
                "__ZSt18_Rb_tree_incrementPKSt18_Rb_tree_node_base",
                "__ZSt18_Rb_tree_decrementPSt18_Rb_tree_node_base",
                "__ZSt18_Rb_tree_decrementPKSt18_Rb_tree_node_base",
            };
            uint32_t idx[4] = {UINT32_MAX, UINT32_MAX, UINT32_MAX, UINT32_MAX};
            for (size_t i = 0; i < loader.imports().size(); ++i) {
                for (int k = 0; k < 4; ++k)
                    if (loader.imports()[i].symbol == kNames[k]) idx[k] = (uint32_t)i;
            }
            for (int k = 0; k < 4; ++k) {
                if (idx[k] != UINT32_MAX) continue;
                printf("  this app does not import %s\n", kNames[k]);
                return 0;
            }
            constexpr uint32_t kScratch = 0xB2000000u, kSpan = 0x20000u;
            {
                std::string perr;
                if (!memory.mapRange(kScratch, kSpan, kProtRead | kProtWrite, &perr) ||
                    !memory.commit(&perr)) {
                    fprintf(stderr, "error: %s\n", perr.c_str());
                    return 1;
                }
            }
            memset(memory.host(kScratch), 0, kSpan);
            const uint32_t sp = kScratch + kSpan - 4096;
            // Node k of 1..7 and the header, 0x40 apart, so that a walk which
            // read one node's links out of its neighbour would read zeroes.
            const uint32_t header = kScratch + 0x1000;
            auto node = [&](uint32_t k) { return header + k * 0x40; };
            auto link = [&](uint32_t n, uint32_t colour, uint32_t parent, uint32_t left,
                            uint32_t right) {
                memory.write<uint32_t>(n, colour);
                memory.write<uint32_t>(n + 4, parent);
                memory.write<uint32_t>(n + 8, left);
                memory.write<uint32_t>(n + 12, right);
            };
            constexpr uint32_t kRed = 0, kBlack = 1;
            link(header, kRed, node(4), node(1), node(7));
            link(node(4), kBlack, header, node(2), node(6));
            link(node(2), kRed, node(4), node(1), node(3));
            link(node(6), kRed, node(4), node(5), node(7));
            link(node(1), kBlack, node(2), 0, 0);
            link(node(3), kBlack, node(2), 0, 0);
            link(node(5), kBlack, node(6), 0, 0);
            link(node(7), kBlack, node(6), 0, 0);
            auto name = [&](uint32_t n) -> std::string {
                if (n == header) return "end";
                for (uint32_t k = 1; k <= 7; ++k)
                    if (n == node(k)) return std::to_string(k);
                char buf[16];
                snprintf(buf, sizeof buf, "%#x", n);
                return buf;
            };

            Interpreter probe(img, memory, loader);
            probe.setUseRecompiler(false);
            // One trap through the ordinary door, which is what installs the
            // loop's table: the first trap any interpreter takes goes the long
            // way.
            {
                probe.cpu().sp() = sp;
                probe.cpu().lr() = kReturnSentinel;
                probe.cpu().r[0] = node(1);
                bridge.dispatch(probe, idx[0]);
            }
            uint64_t stopped = 0;
            bool refused = false;
            // One step through the interpreter's own loop, as a guest's `bl`
            // to the stub arrives: answered there, or handed out as a stop.
            auto step = [&](int k, uint32_t from) -> uint32_t {
                probe.cpu().sp() = sp;
                StopReason r = probe.call(loader.imports()[idx[k]].trap_addr, {from}, 64);
                if (r == StopReason::ImportTrap) {
                    ++stopped;
                    if (!bridge.dispatch(probe, probe.stopImport()).handled) refused = true;
                }
                return probe.cpu().r[0];
            };
            auto walk = [&](const char* what, int k, uint32_t from) {
                const uint64_t was = stopped;
                std::string order;
                uint32_t at = from;
                for (int i = 0; i < 7; ++i) {
                    at = step(k, at);
                    order += (i ? " " : "") + name(at);
                }
                printf("  %-44s %s, %llu stops\n", what, order.c_str(),
                       (unsigned long long)(stopped - was));
            };
            walk("increment from the smallest", 0, node(1));
            walk("...of a const iterator", 1, node(1));
            walk("decrement from the end", 2, header);
            walk("...of a const iterator", 3, header);
            // And a link that is not mapped guest memory: the loop does not
            // follow it, and the bridge says so.
            {
                const uint32_t lone = kScratch + 0x3000;
                link(lone, kBlack, header, 0, 0x10);
                const uint64_t was = stopped;
                refused = false;
                step(0, lone);
                printf("  %-44s %llu stops, %s\n", "increment through a link to nowhere",
                       (unsigned long long)(stopped - was),
                       refused ? "refused by the bridge" : "answered");
            }
            return 0;
        }
