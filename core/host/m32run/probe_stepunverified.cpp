// Part of core/host/m32run.cpp: main's probe --step-unverified.
        if (do_stepunverified) {
            hdr("one step onto a record nobody has verified");
            // Interpreter::stepOne is how an engine that fetches for itself --
            // compiled C falling back -- has the interpreter run one record.
            // A record the linear sweep made and nothing has arrived at is
            // marked, and the loop treats one it comes to in one way wherever
            // it comes to it: it is verified where it lies, and named, or with
            // IOS32_STRICTCODE it is the stop. stepOne is to do the same, and
            // this says what it did with the first such record of the image
            // that touches no memory and goes nowhere.
            const ImageHeader& h = img.header();
            uint32_t marked = 0, at = 0;
            const Record* rec = nullptr;
            for (uint32_t slot = 0; slot < h.n_pcmap; ++slot) {
                const uint32_t idx = img.pcmap()[slot];
                if (idx == kNoRecord || idx >= h.n_code) continue;
                const Record& in = img.code()[idx];
                if (!(in.cond & kCondUnverified)) continue;
                ++marked;
                const bool plain = in.op == OP_MOV || in.op == OP_MOVW || in.op == OP_ADD || in.op == OP_SUB ||
                                   in.op == OP_NOP || in.op == OP_CMP;
                if (!rec && plain && in.rd != kRegPC && in.rn != kRegPC && in.rm != kRegPC) {
                    rec = &in;
                    at = h.pcmap_base + slot * 2;
                }
            }
            printf("  %-34s  %u\n", "records nobody has verified", marked);
            if (!rec) {
                printf("  %-34s  none that only computes\n", "the record stepped");
                return 0;
            }
            Interpreter probe(img, memory, loader);
            const uint64_t before = probe.steps();
            const uint32_t next = probe.stepOne(at);
            printf("  %-34s  %s at %#x\n", "the record stepped", irOpName(rec->op), at);
            printf("  %-34s  %s\n", "the step",
                   next != at ? "ran it" : probe.lastStop() == StopReason::Running ? "ran it in place"
                                                                                  : stopReasonName(probe.lastStop()));
            printf("  %-34s  %llu\n", "instructions counted", (unsigned long long)(probe.steps() - before));
            printf("  %-34s  %s\n", "the record is now",
                   (rec->cond & kCondUnverified) ? "still marked" : "verified");
            return 0;
        }
