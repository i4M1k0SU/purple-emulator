// Part of core/host/m32run.cpp: main's probe --pumplend.
        if (do_pumplend) {
            hdr("a turn lent from inside a pump");
            // The main context runs the guest's queue callbacks from its
            // audio pump, and a callback may make a call that lends the turn:
            // AudioQueueStop does. Whoever takes the lent turn has to be able
            // to give it back, and a game loop that is the body of a thread
            // of its own gives it back only through the offer its slices
            // make. The offer used to refuse while a pump was running
            // anywhere in the process, and the pump that was running was the
            // one the main thread was waiting inside: the turn never came
            // back, and neither did the main thread.
            //
            // Nothing of the guest's runs here. The holder is a thread with a
            // context of its own that takes the turn the moment it is lent
            // and offers it as a game loop's slices would; the main role
            // lends the turn from inside what the audio pump runs its
            // callbacks as, and times how long the turn takes to come back.
            // A watchdog ends the holder at two seconds, which is how the
            // losing arm gets out at all. IOS32_PUMP_HERE=0 is that arm.
            auto say = [](const char* what, const std::string& value) {
                printf("  %-26s  %s\n", what, value.c_str());
            };
            auto yes = [](bool b) { return std::string(b ? "yes" : "no"); };
            say("an offer asks this thread", yes(ObjCBridge::pumpHereOnly()));
            std::atomic<int> stage{0};
            std::atomic<bool> done{false}, back{false};
            std::thread holder([&] {
                armFaultStack();
                bridge.adoptCallbackContext();
                {
                    stage = 1;
                    GuestTurn turn(bridge, -1.0);
                    stage = 2;
                    while (!done.load()) {
                        bridge.offerGuestTurn(false);
                        usleep(200);
                    }
                }
                bridge.releaseGuestContext();
            });
            bool ran = false, took = false, in_time = false, own_handed = true;
            bool outside = false;
            double waited_ms = 0.0;
            uint64_t refused = 0, own_refused = 0;
            {
                GuestTurn mine(bridge, -1.0);
                while (stage.load() < 1) usleep(1000);
                // Long enough for the holder to be in its wait for the turn.
                usleep(20000);
                const uint64_t refused0 = bridge.offersRefusedMidPumpForProbe();
                std::thread watchdog([&] {
                    for (int i = 0; i < 2000 && !back.load(); ++i) usleep(1000);
                    if (!back.load()) done = true;
                });
                ran = bridge.runInAudioPumpForProbe([&] {
                    std::chrono::steady_clock::time_point asked;
                    {
                        LentGuestTurn out(bridge);
                        // What the call the turn was lent for takes; the
                        // holder has the turn long before it is over.
                        usleep(20000);
                        took = stage.load() == 2;
                        asked = std::chrono::steady_clock::now();
                    }
                    waited_ms = std::chrono::duration<double, std::milli>(
                                    std::chrono::steady_clock::now() - asked).count();
                    in_time = !done.load();
                    back = true;
                    refused = bridge.offersRefusedMidPumpForProbe() - refused0;
                    // And the other half, which has to stay as it was: an
                    // offer made from inside this thread's own pump is
                    // refused, with the holder waiting to take the turn back.
                    // Past the offer's own interval first, so that it is the
                    // pump and not the clock that refuses.
                    usleep(10000);
                    const uint64_t before = bridge.offersRefusedMidPumpForProbe();
                    own_handed = bridge.offerGuestTurn(false);
                    own_refused = bridge.offersRefusedMidPumpForProbe() - before;
                });
                watchdog.join();
                // Outside the pump the same offer hands the turn to the
                // holder, whose next offer hands it back.
                usleep(10000);
                outside = bridge.offerGuestTurn(false);
            }
            done = true;
            holder.join();
            say("the pump ran what was asked", yes(ran));
            say("the holder took the loan", yes(took));
            say("lent in a pump, came back", yes(in_time));
            say("...after", std::to_string((long long)waited_ms) + " ms");
            say("...refused as mid-pump", refused ? "some" : "none");
            say("...how many", std::to_string(refused));
            say("its own pump's offer", !own_handed && own_refused == 1 ? "refused"
                                                                         : "not refused");
            say("outside the pump", outside ? "handed over" : "not handed over");
            return 0;
        }
