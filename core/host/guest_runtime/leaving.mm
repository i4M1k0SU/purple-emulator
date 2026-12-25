// Part of core/host/guest_runtime.mm: a standalone app that is left.
//
// See ios32/leaving.h for which ones end there. Only the add-on's build can
// tell being left from the screen going dark; any other keeps the app in the
// background, as the launcher does, where a person closes one with the ×.
#if IOS32_ADDON
static bool g_leaving = false;

static void lookWhetherTheGuestWasLeft(CFAbsoluteTime since, UIBackgroundTaskIdentifier task) {
    UIApplication* app = UIApplication.sharedApplication;
    const double seconds = CFAbsoluteTimeGetCurrent() - since;
    const int off = StandaloneScreenIsOff();
    switch (whetherItWasLeft(seconds, app.applicationState == UIApplicationStateBackground, off)) {
        case Left::Unsure:
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{ lookWhetherTheGuestWasLeft(since, task); });
            return;
        case Left::Stays:
            logf("ios32: the app is not left (the screen: %s, after %.1f s)",
                 off == 1 ? "off" : off == 0 ? "on" : "not known", seconds);
            break;
        case Left::Ends:
            if (!g_session) break;
            logf("ios32: the app was left, and ends as one of its time did");
            g_session->bridge->tellGuestItWasLeft();
            [Ios32Runtime stop];
            exit(0);
    }
    g_leaving = false;
    [app endBackgroundTask:task];
}

// Called on the main thread, in place of telling the guest of the background.
static void onGuestLeft() {
    if (g_leaving) return;
    g_leaving = true;
    UIApplication* app = UIApplication.sharedApplication;
    __block UIBackgroundTaskIdentifier task = UIBackgroundTaskInvalid;
    task = [app beginBackgroundTaskWithName:@"leaving" expirationHandler:^{ [app endBackgroundTask:task]; }];
    lookWhetherTheGuestWasLeft(CFAbsoluteTimeGetCurrent(), task);
}
#endif
