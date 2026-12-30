// Part of core/host/m32run.cpp: main's probe --statusbar.
        if (do_statusbar) {
            hdr("the status bar's frame, as the guest's era answered it");
            // -[UIApplication statusBarFrame] is answered by the rule
            // guestStatusBarFrame from the guest's own word about the bar,
            // the screen and the orientation it is told, and whether its
            // screen follows its interface (an app linked on or after iOS 8).
            // The rule is asked here for the screens of the era, each way
            // up. Today's UIKit answers CGRectNull, an origin at infinity,
            // which is what IOS32_STATUS_BAR_FRAME=0 leaves the guest with:
            // the rule then answers nothing.
            struct Row {
                const char* what;
                bool hidden;
                unsigned w, h;
                int orientation;
                bool follows;
            };
            static const Row rows[] = {
                {"a phone, upright", false, 320, 480, 1, false},
                {"a phone, the bar hidden", true, 320, 480, 1, false},
                {"a tall phone, upright", false, 320, 568, 1, false},
                {"an iPad, upright", false, 768, 1024, 1, false},
                {"a phone, landscape right, before iOS 8", false, 320, 480, 3, false},
                {"a phone, landscape left, before iOS 8", false, 320, 480, 4, false},
                {"a phone, upside down, before iOS 8", false, 320, 480, 2, false},
                {"a tall phone, landscape right, before iOS 8", false, 320, 568, 3, false},
                {"a tall phone, landscape left, before iOS 8", false, 320, 568, 4, false},
                {"an iPad, landscape right, before iOS 8", false, 768, 1024, 3, false},
                {"an iPad, landscape left, hidden", true, 768, 1024, 4, false},
                {"a phone told a landscape screen", false, 480, 320, 3, false},
                {"a phone, landscape, from iOS 8", false, 568, 320, 3, true},
                {"a phone, upright screen, landscape, from iOS 8", false, 320, 568, 4, true},
            };
            for (const Row& r : rows) {
                float f[4] = {-1.0f, -1.0f, -1.0f, -1.0f};
                if (guestStatusBarFrame(r.hidden, r.w, r.h, r.orientation, r.follows, f))
                    printf("  %-52s {%g, %g, %g, %g}\n", r.what, f[0], f[1], f[2], f[3]);
                else
                    printf("  %-52s not answered\n", r.what);
            }
            return 0;
        }
