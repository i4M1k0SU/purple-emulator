// Part of core/host/m32run.cpp: main's probe --launchturn.
        if (do_launchturn) {
            hdr("a run loop turn inside the launch");
            // A guest that turns the main run loop from inside its own launch
            // may never return from it -- an engine can run its whole game
            // loop inside -applicationDidFinishLaunching: -- and a host that
            // waits for the return before taking down what it put up to say
            // "starting" waits for the session. So the first such turn is told
            // to the host: once for a launch, and only while one is open. See
            // ObjCBridge::watchLaunchForTurns.
            //
            // The launch card is the launcher's and is not built here, so the
            // hook it hangs from is given a counter instead. The turns are the
            // call every arm that turns the main run loop makes first, with no
            // frame to walk: who asked is the log line's business and not the
            // hook's.
            static int told = 0;
            told = 0;
            setGuestRunsInLaunchHook(+[] { ++told; });
            auto say = [](const char* label, int n) { printf("  %-28s  %d\n", label, n); };
            auto turn = [&] { bridge.noteNestedMainTurn("CFRunLoopRunInMode", 0); };
            // Before any launch is open: an app waiting inside a callback.
            turn();
            say("told with no launch open", told);
            bridge.watchLaunchForTurns(true);
            say("told as the launch opens", told);
            turn();
            say("told at the first turn", told);
            // An engine's second frame, and its twelve-thousandth.
            turn();
            turn();
            say("told after two more", told);
            // A turn a thread of the guest's own takes is that thread's loop
            // and nothing the main thread's touches come through.
            std::thread([&] { turn(); }).join();
            say("told by a worker's turn", told);
            // The launch came back after all -- it had turned the loop for a
            // splash, or an alert -- and what turns it afterwards is a
            // callback's wait.
            bridge.watchLaunchForTurns(false);
            turn();
            say("told once the launch is over", told);
            // And the next launch is told of its own.
            bridge.watchLaunchForTurns(true);
            turn();
            turn();
            say("told in a second launch", told);
            bridge.watchLaunchForTurns(false);
            setGuestRunsInLaunchHook(nullptr);
            return 0;
        }
