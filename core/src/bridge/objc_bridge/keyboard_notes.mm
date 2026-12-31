// Part of core/src/bridge/objc_bridge.mm: what the guest hears of the keyboard.
//
// The guest's observers of UIKit's six notifications about it are registered with a
// centre of the session's own (keyboardCentreFor), and what UIKit posts is heard here
// first: as often as an iOS of the guest's age said it (ios32/keyboard_told.h), and with
// the frames on the screen the guest has (keyboard_frames.mm). UIKit's own listeners,
// which need every one as it came, stay with the default centre. See docs/uikit.md, "What
// an app hears of the keyboard".

// See the header.
void ObjCBridge::hearTheKeyboard() {
#if TARGET_OS_IPHONE
    if (!embedded_ || keyboard_centre_ || !Ios32KeyboardNotesKept()) return;
    keyboard_centre_ = (void*)[NSNotificationCenter new];
    for (const Ios32KeyboardNote& one : Ios32KeyboardNotes()) {
        const KeyboardTold::Note note = one.note;
        id token = [NSNotificationCenter.defaultCenter
            addObserverForName:one.name
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification* said) {
                        if (shut_down_ || died_ || !keyboard_centre_) return;
                        // The guest's own post is the guest's own to word.
                        if (insideTheGuestsOwnPost() || ![NSThread isMainThread]) {
                            [(NSNotificationCenter*)keyboard_centre_ postNotification:said];
                            return;
                        }
                        tellOfTheKeyboard((void*)said, static_cast<int>(note));
                    }];
        lifecycle_observers_.push_back((void*)[token retain]);
    }
#endif
}

#if TARGET_OS_IPHONE
void ObjCBridge::tellOfTheKeyboard(void* said, int what) {
    NSNotification* const note = (NSNotification*)said;
    NSNotificationCenter* const centre = [[(NSNotificationCenter*)keyboard_centre_ retain] autorelease];
    // The guest's window that is its screen: the key one, unless that is a small one of
    // its own over the rest.
    UIWindow* window = (UIWindow*)guestKeyWindow();
    if (!window || Ios32IsASmallWindow(window))
        for (void* one : guestWindows())
            if (!Ios32IsASmallWindow((UIWindow*)one)) window = (UIWindow*)one;
    UIScreen* const display = window.windowScene.screen ?: UIScreen.mainScreen;
    const CGSize glass = display.bounds.size;
    const CGRect begin = Ios32OnThisDisplay([note.userInfo[UIKeyboardFrameBeginUserInfoKey] CGRectValue], glass);
    const CGRect end = Ios32OnThisDisplay([note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue], glass);
    const CGRect on = CGRectIntersection(end, display.bounds);
    const bool seen = !CGRectIsNull(on) && on.size.width >= 1 && on.size.height >= 1;
    UIResponder* const whose = Ios32FirstResponder();
    const auto told = keyboard_told_.hears(
        static_cast<KeyboardTold::Note>(what), {end.origin.x, end.origin.y, end.size.width, end.size.height}, seen,
        (const void*)whose, Ios32IsInAWebPage(whose));
    static std::atomic<int> logged{0};
    if (logged.fetch_add(1, std::memory_order_relaxed) < 64) {
        NSLog(@"ios32: %@ to {%g, %g, %g, %g} is %s", note.name, end.origin.x, end.origin.y, end.size.width,
              end.size.height,
              !told.told ? "one more of what the guest was told, and not told it"
              : told.gone_first ? "told the guest after the keyboard's going"
                                : "told the guest");
    }
    if (!told.told) return;
    const auto post = [&](NSNotificationName name, CGRect from, CGRect to) {
        NSDictionary* info = note.userInfo;
        if (window && window.windowScene) {
            id<UICoordinateSpace> const scene = window.windowScene.coordinateSpace;
            const int up = screenFollowsOrientation() && screenBoundsUpright() ? hostInterfaceOrientation() : 0;
            const int quarter = up == 3 ? -1 : up == 4 ? 1 : 0;
            const CGRect screen = Ios32GuestsFrameOf(window);
            const Ios32KeyboardPlaces at = Ios32PlaceTheKeyboard(
                Ios32FitOf(window), window.center, Ios32GuestsMiddleOf(window), screen, quarter,
                [scene convertRect:from fromCoordinateSpace:display.coordinateSpace],
                [scene convertRect:to fromCoordinateSpace:display.coordinateSpace]);
            const auto frame = [](CGRect r) {
                return KeyboardTold::Frame{r.origin.x, r.origin.y, r.size.width, r.size.height};
            };
            const auto kept = [&](CGRect told, CGRect level) {
                const CGRect carried = Ios32InTheUprightWindow(told, quarter, screen.size);
                return KeyboardFrameTold{frame(told), frame(level), frame(carried)};
            };
            keyboard_frames_ = {kept(at.end_told, at.end_level), kept(at.begin_told, at.begin_level)};
            info = Ios32KeyboardInfo(info, at);
        }
        // From nobody, as the era's was: UIKit's is from the screen since iOS 16.1.
        [centre postNotification:[NSNotification notificationWithName:name object:nil userInfo:info]];
    };
    if (told.gone_first) {
        const CGRect was = CGRectMake(told.from.x, told.from.y, told.from.w, told.from.h);
        const CGRect gone = CGRectMake(was.origin.x, glass.height, was.size.width, was.size.height);
        for (NSNotificationName name :
             {UIKeyboardWillChangeFrameNotification, UIKeyboardWillHideNotification,
              UIKeyboardDidChangeFrameNotification, UIKeyboardDidHideNotification}) {
            post(name, was, gone);
            if (shut_down_ || died_) return;
        }
        // It comes from where it went to.
        post(note.name, CGRectMake(end.origin.x, gone.origin.y, end.size.width, end.size.height), end);
        return;
    }
    if (told.elsewhere) {
        post(note.name, end, CGRectMake(told.end.x, told.end.y, told.end.w, told.end.h));
        return;
    }
    post(note.name, begin, end);
}

// See the header.
void* ObjCBridge::keyboardCentreFor(void* receiver, const char* sel_name, const std::vector<uint64_t>& args) {
    if (!keyboard_centre_ || receiver != (void*)NSNotificationCenter.defaultCenter) return nullptr;
    const bool by_block = strcmp(sel_name, "addObserverForName:object:queue:usingBlock:") == 0;
    if (!by_block && strcmp(sel_name, "addObserver:selector:name:object:") != 0) return nullptr;
    const size_t at = by_block ? 2 : 4;
    if (args.size() <= at) return nullptr;
    id const name = (id)(void*)args[at];
    for (const Ios32KeyboardNote& one : Ios32KeyboardNotes())
        if ([one.name isEqual:name]) return keyboard_centre_;
    return nullptr;
}

// See the header.
void ObjCBridge::leaveTheKeyboardsCentreToo(void* receiver, const char* sel_name, const std::vector<uint64_t>& args) {
    if (!keyboard_centre_ || args.size() < 3 || !args[2] || receiver != (void*)NSNotificationCenter.defaultCenter)
        return;
    NSNotificationCenter* const centre = (NSNotificationCenter*)keyboard_centre_;
    if (strcmp(sel_name, "removeObserver:") == 0)
        [centre removeObserver:(id)(void*)args[2]];
    else if (strcmp(sel_name, "removeObserver:name:object:") == 0 && args.size() >= 5)
        [centre removeObserver:(id)(void*)args[2] name:(NSString*)(void*)args[3] object:(id)(void*)args[4]];
}

// See the header.
int ObjCBridge::carryTheKeyboardsFrame(void* receiver, const char* sel_name, void* other, float rect[4]) {
    const bool to = strncmp(sel_name, "convertRect:to", 14) == 0;
    const bool by_windows = strstr(sel_name, "Window:") != nullptr;
    if (other && ![(id)other isKindOfClass:[UIWindow class]]) return 0;
    const KeyboardTold::Frame asked{rect[0], rect[1], rect[2], rect[3]};
    for (const KeyboardFrameTold& one : keyboard_frames_) {
        if (!(one.told.w > 0) || !(one.told.h > 0) || !asked.is(one.told)) continue;
        // A window is where its screen is. UIKit would take its fit off a frame that never
        // had one.
        if ([(id)receiver isKindOfClass:[UIWindow class]]) return by_windows && !other ? 2 : 0;
        const KeyboardTold::Frame& in = to ? one.carried : one.level;
        if (in.is(one.told)) return 0;
        rect[0] = static_cast<float>(in.x);
        rect[1] = static_cast<float>(in.y);
        rect[2] = static_cast<float>(in.w);
        rect[3] = static_cast<float>(in.h);
        return 1;
    }
    return 0;
}
#endif
