// Part of core/host/m32run.cpp: main's probe --levelclock.
        if (do_levelclock) {
            hdr("a stand-in accelerometer reading's time, the host up ten days");
            // A guest's accelerometer delegate works out the time since the
            // reading before as (int)((timestamp - last) * 1000), in
            // milliseconds, and may start `last` at zero: its first interval
            // is then the reading's whole clock. The readings themselves are
            // sent by the half of the bridge built for the phone; the rule
            // their time is made by is not, and is asked here as the timer
            // asks it, ObjCBridge::levelReadingTimestamp(now, started).
            //
            // The host has been up ten days when the guest names its
            // delegate. The first reading is sent a second later, the next
            // two a quarter and a half of a second after that -- times a
            // double holds exactly, so the intervals are whole milliseconds.
            //
            // IOS32_LEVEL_CLOCK=0 is the host's uptime, as it was.
            const double started = 10 * 86400.0;
            const double sent[] = {started + 1.0, started + 1.25, started + 1.75};
            double last = 0.0;
            const char* const names[] = {"first reading, from zero", "second, after the first",
                                         "third, after the second"};
            for (int k = 0; k < 3; ++k) {
                const double ts = ObjCBridge::levelReadingTimestamp(sent[k], started);
                printf("  %-27s  %d ms\n", names[k], static_cast<int>((ts - last) * 1000));
                last = ts;
            }
            // And a session whose delegate is named a second time, a minute
            // on: the clock is the one it had.
            printf("  %-27s  %d ms\n", "a minute after the third",
                   static_cast<int>(
                       (ObjCBridge::levelReadingTimestamp(started + 61.75, started) - last) *
                       1000));
            // What a reading says: level, unless three numbers are asked for.
            for (const char* told : {"", "1", "1,0,0", "-0.5,-0.75,0", "1,0"}) {
                const std::array<double, 3> g = ObjCBridge::levelReading(told);
                printf("  told [%s]  reads %g %g %g\n", told, g[0], g[1], g[2]);
            }
            return 0;
        }
