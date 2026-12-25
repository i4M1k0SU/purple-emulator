// Part of core/host/guest_runtime.mm: what a guest's Info.plist and nibs say about it: iPad or iPhone, its orientations, the screen it was written for.
// What an Info.plist's UIDeviceFamily names: the phone (1), the iPad (2). A
// number or an array, as Xcode wrote either; missing names neither, which iOS
// reads as a phone app.
static void guestInfoFamily(NSDictionary* info, bool* pad, bool* phone) {
    id family = info[@"UIDeviceFamily"];
    NSArray* list = [family isKindOfClass:[NSArray class]] ? family
                  : [family isKindOfClass:[NSNumber class]] ? @[ family ] : @[];
    *pad = *phone = false;
    for (id f in list) {
        if (![f respondsToSelector:@selector(intValue)]) continue;
        if ([f intValue] == 2) *pad = true;
        if ([f intValue] == 1) *phone = true;
    }
}

// Whether an Info.plist is an iPad app's and nothing else's; see guestIsPadOnly,
// which asks the same of a bundle directory. Which is what runs as an iPad on
// a phone, and is asked as that, so that on a phone guestInfoRunsAsPad below
// is this and nothing else: the same family read, the same call, with the one
// argument that differs being the device.
static bool guestInfoIsPadOnly(NSDictionary* info) {
    bool pad = false, phone = false;
    guestInfoFamily(info, &pad, &phone);
    return ios32::guestRunsAsPadFor(pad, phone, /*host_is_pad=*/false);
}

// Whether the device this runs on is an iPad. The launcher's own idiom, which
// is the device's: UIDevice answers this side the truth, and only the guest's
// question is answered through the bridge. Asked once; a device does not
// change what it is.
static bool hostIsPad() {
    static const bool pad =
        UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad;
    return pad;
}

// Whether an Info.plist's app runs as an iPad on this device; see
// guestRunsAsPadFor, which decides it, and guestRunsAsPad, which asks the same
// of a bundle directory.
static bool guestInfoRunsAsPad(NSDictionary* info) {
    bool pad = false, phone = false;
    guestInfoFamily(info, &pad, &phone);
    return ios32::guestRunsAsPadFor(pad, phone, hostIsPad());
}

// A key as it applies to the device the guest is told it is.
//
// Info.plist keys carry a device suffix, and NSBundle resolves it by the
// device the *host* is, which need not be the guest's. A guest is told it is a
// phone unless it runs as an iPad -- an iPad app and nothing else, or a
// universal one on an iPad; see guestRunsAsPadFor and the userInterfaceIdiom
// answer in objc_bridge -- so the suffix read is that device's, then the
// plain key.
//
// One bundle here has only the suffixed forms of the key: both ~iphone and
// ~ipad name LandscapeLeft and the plain key is absent, so it read as an app
// with no declared orientation at all and came up upright with its logo on its
// side. Another bundle is iPad-only and lists Portrait among the four in
// the plain key and only the two landscapes under ~ipad; read the plain key, it
// was run upright, and its first landscape-only controller to be presented
// raised "no common orientation with the application".
//
// The platform's suffix, -iphoneos, is CFBundle's too, and ranks below the
// device's and above none (see guestInfoKey in objc_bridge, where one bundle
// names its main nib only that way).
static NSArray<NSString*>* guestInfoKeys(NSDictionary* info, NSString* key) {
    NSString* device = guestInfoRunsAsPad(info) ? @"~ipad" : @"~iphone";
    return @[[key stringByAppendingFormat:@"-iphoneos%@", device],
             [key stringByAppendingString:device], [key stringByAppendingString:@"-iphoneos"],
             key];
}

static id guestInfoValue(NSDictionary* info, NSString* key) {
    for (NSString* name in guestInfoKeys(info, key))
        if (id v = info[name]) return v;
    return nil;
}

// The orientation an app's plist says it launches in, or nil where it says
// none: the older UIInterfaceOrientation key, from the spelling that applies
// to the device it is told it is, and only a value that names an orientation.
//
// A key that is there with nothing in it is a key that is not there. Xcode's
// editor of 2010 wrote the row out as an empty string when the menu beside it
// was left unchosen, and iOS read a launch orientation it did not know as
// none given. Guests ship exactly that, beside an array
// naming the two landscapes: read as a statement, the empty string was "not
// landscape" to every question asked of this key and stopped the array being
// asked at all, while the launcher's own mask read the array -- so the host
// was turned landscape for a guest told it was upright, and the guest drew an
// upright picture as a band across the middle of the screen. Every reader of
// the key goes through here, so they cannot disagree about it again. Which
// values name one is ios32::isAnOrientationName's to say.
static NSString* guestLaunchOrientation(NSDictionary* info) {
    id named = guestInfoValue(info, @"UIInterfaceOrientation");
    if (![named isKindOfClass:NSString.class]) return nil;
    return ios32::isAnOrientationName([(NSString*)named UTF8String]) ? named : nil;
}

// The orientations an app declares, from the key that applies to the device
// it is told it is. See guestInfoValue.
static NSArray* guestSupportedOrientations(NSDictionary* info) {
    for (NSString* key in guestInfoKeys(info, @"UISupportedInterfaceOrientations")) {
        NSArray* a = info[key];
        if ([a isKindOfClass:NSArray.class] && a.count) return a;
    }
    return nil;
}

// Whether that array said anything at all.
//
// One that names all four orientations is the template's default and is not a
// statement about which way the app runs. A guest can have all four in
// the array, and UIInterfaceOrientationLandscapeRight in the older key -- which
// in 4.2 was the orientation the app *launched* in, and on a device it launches
// landscape. Its own array would otherwise answer "portrait is supported,
// therefore not landscape-only" and stand it on end.
//
// Read off the corpus rather than assumed: of the bundles staged here, only
// such an app's array names more than three, so this moves no other kind of
// app. An array that names Portrait alone is a statement and is left to
// decide; the bundles that name no array at all go on resting on
// the nib test below, where nothing about them changes.
static bool guestOrientationArraySaysNothing(NSArray* a) {
    if (![a isKindOfClass:NSArray.class]) return true;
    NSUInteger named = 0;
    for (NSString* one in @[@"UIInterfaceOrientationPortrait",
                            @"UIInterfaceOrientationPortraitUpsideDown",
                            @"UIInterfaceOrientationLandscapeLeft",
                            @"UIInterfaceOrientationLandscapeRight"]) {
        if ([a containsObject:one]) ++named;
    }
    return named == 4;
}

// What the supported array names, as a UIInterfaceOrientationMask, and
// nought for a bundle with no array. The array as it is written: an array of
// all four is all four here, and what that means is the caller's to say.
static UIInterfaceOrientationMask guestSupportedOrientationMask(NSString* directory) {
    NSString* path = [directory stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary* info = [NSDictionary dictionaryWithContentsOfFile:path];
    UIInterfaceOrientationMask mask = 0;
    for (id o in guestSupportedOrientations(info)) {
        if (![o isKindOfClass:NSString.class]) continue;
        NSString* name = o;
        if ([name hasSuffix:@"LandscapeLeft"]) mask |= UIInterfaceOrientationMaskLandscapeLeft;
        else if ([name hasSuffix:@"LandscapeRight"])
            mask |= UIInterfaceOrientationMaskLandscapeRight;
        else if ([name hasSuffix:@"PortraitUpsideDown"])
            mask |= UIInterfaceOrientationMaskPortraitUpsideDown;
        else if ([name hasSuffix:@"Portrait"]) mask |= UIInterfaceOrientationMaskPortrait;
    }
    return mask;
}

// The orientation an app declares, which is what iOS turned the status bar to
// before the app's first line ran -- and so what the app finds when it asks.
NSString* guestOrientationName(NSString* directory) {
    NSString* path = [directory stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary* info = [NSDictionary dictionaryWithContentsOfFile:path];
    NSString* declared = guestLaunchOrientation(info);
    if (![declared isKindOfClass:NSString.class]) {
        NSArray* supported = guestSupportedOrientations(info);
        if (supported) declared = supported.firstObject;
        // The first one named, as the way a person held a game whose array
        // begins with a landscape -- but never upside down where Portrait
        // is there to start in. No phone or iPad started an app upside down
        // that it could start upright, whatever order an editor wrote the
        // four in: guests that list
        // PortraitUpsideDown first and Portrait second were told
        // orientation 2 by their status bar, their device and each
        // controller. Which entry is launchOrientationAmong's to say.
        if (supported.count > 1 && [declared isKindOfClass:NSString.class]) {
            std::vector<std::string> names;
            for (id one in supported) {
                names.push_back([one isKindOfClass:NSString.class] ? [(NSString*)one UTF8String]
                                                                   : "");
            }
            declared = supported[ios32::launchOrientationAmong(names)];
        }
    }
    return [declared isKindOfClass:NSString.class] ? declared
                                                   : @"UIInterfaceOrientationPortrait";
}

// The orientation an app is turned to at once after its launch, 0 for none:
// the way the device was held as it was tapped, where its plist starts it
// upright and names that one too. See ios32::turnAtTheLaunchFor, and
// +setHeldOrientation:, which says how the device was held. Names are read as
// numbers by ios32::interfaceOrientationNamed, the one reading of them.
static int guestLaunchTurn(NSString* directory) {
    NSDictionary* info = [NSDictionary
        dictionaryWithContentsOfFile:[directory stringByAppendingPathComponent:@"Info.plist"]];
    NSArray* named = guestSupportedOrientations(info);
    return ios32::turnAtTheLaunchFor(
        (unsigned)guestSupportedOrientationMask(directory),
        named && guestOrientationArraySaysNothing(named),
        ios32::interfaceOrientationNamed(guestOrientationName(directory).UTF8String),
        (int)g_held_orientation, guestInfoRunsAsPad(info),
        UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad);
}

// Whether the app was built to run on a 16:9 screen, decided the way iOS
// itself decided it: by whether the bundle ships a 568-point launch image.
//
// That was the whole contract in 2012. An app without one was run letterboxed
// at 320x480 whatever it was running on, and an app with one got the taller
// screen -- so the file is not a hint about the app's intent, it *is* the
// app's declaration, and every app of the era that supports 16:9 has one.
//
// Both spellings, because the name moved: `Default-568h@2x.png` in the bundle
// root before asset catalogues, `LaunchImage-568h@2x.png` after. An app that
// has the second and is told 320x480 correctly concludes the screen cannot show
// 16:9, and offers only 3:2.
bool guestSupports568(NSString* directory) {
    NSFileManager* fm = NSFileManager.defaultManager;
    for (NSString* name in [fm contentsOfDirectoryAtPath:directory error:nil]) {
        // Suffix rather than the two exact names: the era also produced
        // `LaunchImage-700-568h@2x.png` and other prefixes, and what every one
        // of them means is the same thing.
        if ([name hasSuffix:@"-568h@2x.png"]) return YES;
    }
    return NO;
}

// The screen geometry to hand a guest. Upright, always, whatever the app says
// it draws.
//
// `[[UIScreen mainScreen] bounds]` answered the same portrait rectangle to
// every app before iOS 8, whatever its interface orientation, and every app
// this runs predates iOS 8. A landscape app therefore got a 320x480 screen and
// a 320x480 window, laid its landscape world out inside that, and turned the
// result itself -- and the person turned the phone to match. What made it
// landscape was the rotation, never the numbers.
//
// The corpus says so in the apps' own arithmetic. Landscape guests of 2010
// build their views from `mainScreen` and then
// place them with `setCenter:(160, 240)` under a
// `CGAffineTransformMakeRotation(M_PI_2)`:
//
//   in a view controller's -viewDidLoad, on finding the status bar in
//     LandscapeRight, or
//   in -applicationDidFinishLaunching:, which sets the status bar
//     to LandscapeRight *first* and takes the screen's bounds after, so what
//     it read cannot have followed the bar.
//
// (160, 240) is the middle of a 320-wide, 480-tall screen and of nothing else.
// Others do the same thing in GL rather than in UIKit: they build
// `glOrthof(width, 0, 0, height)` out of those same bounds and then turn
// it with `glRotatef(±90)`.
//
// Outside the corpus, the dates line up: UIScreen gained `coordinateSpace`,
// `fixedCoordinateSpace` and `nativeBounds` in iOS 8, which is when there
// started to be more than one space to name. UIKit still carries the
// compatibility switch that keeps the old answer for old binaries --
// -[UIApplicationSceneSettings screenBoundsIgnoresSceneOrientation], beside
// `screenBoundsInAppOrientation` and `_isLinkedOnOrAfterYukon`, Yukon being
// iOS 8.
//
// Which leaves one thing this has to get right for a guest to behave the way it
// did: the app has to be able to *find out* that it is landscape. iOS applied
// the plist's UIInterfaceOrientation before the app's first line ran, so
// -[UIApplication statusBarOrientation] was already answering LandscapeRight in
// -viewDidLoad. See LauncherModel.launch, which turns the host before the boot
// for exactly that reason, and GuestChrome.resting, which turns the window back
// for the display afterwards.
// Whether the app's own nibs archive a landscape root view.
//
// The question this answers is the one the plist cannot: of two apps that name
// a landscape UIInterfaceOrientation and no UISupportedInterfaceOrientations,
// which one expected UIKit to turn its view and which one turns its own world.
// UIKit decided that at run time, by asking the root controller
// -shouldAutorotateToInterfaceOrientation:, and that answer does not exist
// until the controller does -- by which time the screen has been decided and
// the guest has laid out against it.
//
// The nib holds the same fact statically, because it holds the view the
// controller was drawn with. Of two such apps, one's view controller nib
// archives {{0, 0}, {460, 320}} and the other's archives
// {{0, 0}, {320, 460}} -- 460 being 480 less the status bar in both. One was
// laid out landscape and one portrait, and each is telling the truth about the
// surface it means to draw into. Their plists are indistinguishable and their
// SDKs (2.1 and 3.0) draw no line worth trusting; this does.
//
// Read out of the bytes rather than through a property list, because a nib of
// this era is sometimes a binary plist and sometimes a NIBArchive. Those two
// do not spell the rectangle alike: a binary plist writes the ASCII
// {{0, 0}, {480, 320}}, and a NIBArchive writes UIBounds as a tagged blob of
// four little-endian floats. Reading only the first made a guest's
// nib -- a NIBArchive holding {0, 0, 320, 460} -- look as though it
// held no view at all. Both spellings are read below.
//
// MainWindow.nib is skipped: the window is 320x480 in every one of these apps
// whichever way the app runs, so counting it would make every app look
// portrait.
//
// Only full-screen shapes count. A subview is any size at all, and what is
// being asked here is the shape of the surface -- so the short side has to be
// the width of the screen these were drawn for and the long side has to be the
// rest of it, with or without the twenty points of status bar.
// Whether a rectangle is the whole of one of these screens, and which way up.
// A subview is any size at all, so the short side has to be the width of the
// screen these were drawn for and the long side the rest of it, with or
// without the twenty points of status bar.
static bool nibFullScreenShape(double w, double h, bool* landscape) {
    const double lo = w < h ? w : h, hi = w < h ? h : w;
    if (lo < 315 || lo > 325) return false;
    if (hi < 440 || hi > 580) return false;
    *landscape = w > h;
    return true;
}

// A NIBArchive variable-length integer, whose *last* byte is the one with the
// high bit set -- the opposite of every other varint, and reading it the usual
// way walks the table into garbage. False if the run leaves the buffer.
static bool nibVarint(const uint8_t* d, size_t n, size_t* i, uint32_t* out) {
    uint32_t v = 0;
    unsigned shift = 0;
    while (*i < n) {
        const uint8_t b = d[(*i)++];
        v |= (uint32_t)(b & 0x7f) << shift;
        shift += 7;
        if (b & 0x80) {
            *out = v;
            return true;
        }
        if (shift > 28) return false;
    }
    return false;
}

// The same question asked of a NIBArchive: 1 landscape, -1 portrait, 0 nothing
// full-screen. The header is ten bytes of magic and ten counts and offsets;
// keys are a flat run of length-prefixed names, and values a run of
// key-index/type/payload. Nothing here trusts the file: every walk is bounded
// by the length, and anything unrecognised ends it rather than guessing.
static int nibArchiveShape(const uint8_t* d, size_t n) {
    if (n < 50 || memcmp(d, "NIBArchive", 10) != 0) return 0;
    uint32_t hdr[10];
    memcpy(hdr, d + 10, sizeof hdr);
    const uint32_t keyCount = hdr[4], keyOffset = hdr[5];
    const uint32_t valueCount = hdr[6], valueOffset = hdr[7];
    // Which key index spells UIBounds; the keys carry no other identity.
    uint32_t boundsKey = UINT32_MAX;
    size_t i = keyOffset;
    for (uint32_t k = 0; k < keyCount && i < n; ++k) {
        uint32_t len = 0;
        if (!nibVarint(d, n, &i, &len) || len > n - i) return 0;
        if (len == 8 && memcmp(d + i, "UIBounds", 8) == 0) boundsKey = k;
        i += len;
    }
    if (boundsKey == UINT32_MAX) return 0;
    bool sawLandscape = false;
    i = valueOffset;
    for (uint32_t v = 0; v < valueCount && i < n; ++v) {
        uint32_t key = 0;
        if (!nibVarint(d, n, &i, &key) || i >= n) break;
        const uint8_t type = d[i++];
        size_t width = 0;
        switch (type) {
            case 0: width = 1; break;                 // int8
            case 1: width = 2; break;                 // int16
            case 2: case 6: width = 4; break;         // int32, float
            case 3: case 7: width = 8; break;         // int64, double
            case 4: case 5: case 9: width = 0; break; // true, false, nil
            case 10: width = 4; break;                // object reference
            case 8: {                                 // data
                uint32_t len = 0;
                if (!nibVarint(d, n, &i, &len) || len > n - i) break;
                // UIBounds is a leading tag -- 6, meaning float -- and then
                // x, y, width, height.
                if (key == boundsKey && len == 1 + 4 * sizeof(float) && d[i] == 6) {
                    float r[4];
                    memcpy(r, d + i + 1, sizeof r);
                    bool landscape = false;
                    if (nibFullScreenShape(r[2], r[3], &landscape)) {
                        if (!landscape) return -1;
                        sawLandscape = true;
                    }
                }
                i += len;
                continue;
            }
            default: return sawLandscape ? 1 : 0;     // unrecognised: stop
        }
        if (width > n - i) break;
        i += width;
    }
    return sawLandscape ? 1 : 0;
}

// One nib's answer: 1 if it archives a full-screen landscape view, -1 if a
// full-screen portrait one, 0 if it holds no full-screen view at all.
static int nibShape(NSString* path) {
    NSData* data = [NSData dataWithContentsOfFile:path];
    if (!data.length) return 0;
    const uint8_t* bytes = (const uint8_t*)data.bytes;
    const NSUInteger n = data.length;
    bool sawLandscape = false;
    for (NSUInteger i = 0; i + 8 < n; ++i) {
        if (bytes[i] != '{' || bytes[i + 1] != '{') continue;
        double x = 0, y = 0, w = 0, h = 0;
        // Bounded: the longest of these is under forty characters, and a run
        // that does not parse is simply not one of them.
        char buf[64];
        NSUInteger len = n - i < sizeof buf - 1 ? n - i : sizeof buf - 1;
        memcpy(buf, bytes + i, len);
        buf[len] = 0;
        if (sscanf(buf, "{{%lf, %lf}, {%lf, %lf}}", &x, &y, &w, &h) != 4) continue;
        bool landscape = false;
        if (!nibFullScreenShape(w, h, &landscape)) continue;
        if (!landscape) return -1;  // a full-screen portrait view settles it
        sawLandscape = true;
    }
    if (sawLandscape) return 1;
    return nibArchiveShape(bytes, n);
}

static bool guestNibViewIsLandscape(NSString* directory) {
    NSFileManager* fm = NSFileManager.defaultManager;
    NSArray<NSString*>* names = [fm contentsOfDirectoryAtPath:directory error:nil];
    bool sawLandscape = false;
    for (NSString* name in names) {
        if (![name.pathExtension isEqualToString:@"nib"]) continue;
        if ([name.stringByDeletingPathExtension isEqualToString:@"MainWindow"])
            continue;
        const int shape =
            nibShape([directory stringByAppendingPathComponent:name]);
        if (shape < 0) return false;
        if (shape > 0) sawLandscape = true;
    }
    return sawLandscape;
}

// The same question asked of the app's own nib alone.
//
// For an app that declares no orientation at all there is nothing else to ask.
// One such names UIStatusBarHidden in its plist and nothing more, so it
// used to be taken for portrait and drew its landscape world sideways. Its own
// view controller nib archives {{0, 0}, {480, 320}}, and its Default.png
// is a 320x480 file whose artwork lies on its side, which is what a launch
// image for a landscape app looked like when the springboard always showed it
// upright. Both say the same thing.
//
// Every nib will not do here, because it ships one hundred and thirty-four
// of OpenFeint's beside its own and those come in both orientations -- a
// full-screen portrait view among them would settle the question wrongly. The
// app's own is the one named for its executable, which is what the template of
// the day produced: the executable's name and then ViewController.nib.
static bool guestOwnNibIsLandscape(NSString* directory, NSDictionary* info) {
    NSString* exe = info[@"CFBundleExecutable"];
    if (![exe isKindOfClass:NSString.class] || !exe.length) return false;
    NSFileManager* fm = NSFileManager.defaultManager;
    NSArray<NSString*>* names = [fm contentsOfDirectoryAtPath:directory error:nil];
    bool sawLandscape = false;
    for (NSString* name in names) {
        if (![name.pathExtension isEqualToString:@"nib"]) continue;
        if (![name hasPrefix:exe]) continue;
        const int shape =
            nibShape([directory stringByAppendingPathComponent:name]);
        if (shape < 0) return false;
        if (shape > 0) sawLandscape = true;
    }
    return sawLandscape;
}

// Whether every orientation the app declares is a landscape one.
bool guestIsLandscapeOnly(NSString* directory) {
    NSString* info = [directory stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary* d = [NSDictionary dictionaryWithContentsOfFile:info];
    NSArray* want = guestSupportedOrientations(d);
    // An array that names every orientation has told you nothing; the older
    // key, which named the one the app launched in, is then the only line in
    // the file that has. Answered here rather than through the branch below,
    // because that branch goes on to ask the app's nibs -- a question written
    // for apps of before the array existed, and one an app that ships an array
    // has no answer to. See guestOrientationArraySaysNothing.
    if (guestOrientationArraySaysNothing(want)) {
        NSString* one = guestLaunchOrientation(d);
        if ([one isKindOfClass:NSString.class] && want) {
            return [one rangeOfString:@"Landscape"].location != NSNotFound;
        }
    }
    if (!want) {
        // No array at all, which is every app older than iOS 3.2 and some
        // after it. The array is what UIKit's own test read, so its absence
        // used to answer no here -- and that was wrong in a way a person sees:
        // the mask came out landscape from the older key, the screen stayed
        // portrait, the window was turned to fit, and a picture laid out
        // landscape stood on end. Told a landscape screen and left unturned,
        // the same picture lies flat.
        //
        // So the older key is read, and then the app's own nib is asked
        // whether it was laid out landscape -- because that key alone does not
        // separate such an app from one that declares the same key and must
        // keep turning its own world. See guestNibViewIsLandscape.
        NSString* one = guestLaunchOrientation(d);
        // Not even the older key, as a guest can have it: nothing in the plist says
        // which way up it runs, so its own nib is asked instead. See
        // guestOwnNibIsLandscape.
        if (![one isKindOfClass:NSString.class])
            return guestOwnNibIsLandscape(directory, d);
        if ([one rangeOfString:@"Landscape"].location == NSNotFound) return false;
        return guestNibViewIsLandscape(directory);
    }
    for (id o in want) {
        if (![o isKindOfClass:NSString.class]) return false;
        if ([(NSString*)o rangeOfString:@"Landscape"].location == NSNotFound)
            return false;
    }
    return true;
}

// Whether the answer above was a guess.
//
// One branch of guestIsLandscapeOnly is: the app names the older
// UIInterfaceOrientation, names no array at all, and the verdict then rests on
// what shape its nibs archive. A guest whose nibs archive nothing that
// decides it lands in that branch -- see
// +reconsiderGuestRotation, which is the only place this is asked and which
// asks the running app instead.
//
// Every other branch has a statement in it and is left alone. That matters
// for a guest that names an array, and the array names Portrait, so the
// question is settled before any of this -- and one of whose controllers does
// accept a landscape orientation, so a rule that reached it would move an app
// that turns its own world and plays correctly today.
static bool guestLandscapeIsAGuess(NSString* directory) {
    NSString* path = [directory stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary* d = [NSDictionary dictionaryWithContentsOfFile:path];
    // An array that names all four is no statement either -- see
    // guestOrientationArraySaysNothing -- so the landscape such an app is run
    // in came from somewhere other than its plist, and is as much a guess as
    // the nib test's. An iPad guest can name all four and no older key,
    // its landscape its own -setStatusBarOrientation:. Its window was
    // turned as an app that turns its own world, while its controller accepts
    // every orientation -- UIKit turned it -- and it draws the right way up
    // for that: the picture came out a quarter turn round.
    NSArray* named = guestSupportedOrientations(d);
    if (named && guestOrientationArraySaysNothing(named)) return true;
    if (named) return false;
    NSString* one = guestLaunchOrientation(d);
    if (![one isKindOfClass:NSString.class]) return false;
    return [one rangeOfString:@"Landscape"].location != NSNotFound;
}

// Whether the app says nothing about which orientations it accepts: no array
// of supported orientations, or one naming all four, and the older
// UIInterfaceOrientation either absent or Portrait. That key is only the
// orientation the app launches in, and Portrait is the one it launched in
// without it -- an app naming it has said no more than an app naming nothing,
// and before iOS 6 its controller's -shouldAutorotateToInterfaceOrientation:
// decided the rest. One storybook names Portrait (the template's line) and its
// controller accepts orientations 3 and 4 and nothing else; its pages are laid
// out 1024 across, and in the upright window they ran off the right-hand edge
// with white below.
//
// All four is the template's array and no statement either -- see
// guestOrientationArraySaysNothing. On an iPad of 3.2 it let the app start in
// whichever way the device was held, and the controller decided from there.
// A guest can name all four, with a controller that sets its own view and its
// EAGLView to 1024x768 and then accepts the two landscapes alone; in the
// upright window its menu ran off the right-hand edge.
static bool guestDeclaresNoOrientation(NSString* directory) {
    NSString* path = [directory stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary* d = [NSDictionary dictionaryWithContentsOfFile:path];
    NSArray* named = guestSupportedOrientations(d);
    if (named && !guestOrientationArraySaysNothing(named)) return false;
    id launch = guestLaunchOrientation(d);
    return !launch || ([launch isKindOfClass:NSString.class] &&
                       [launch isEqualToString:@"UIInterfaceOrientationPortrait"]);
}

// The screen an app is told it has when the launcher is asking for the room
// inside the display's safe area rather than the one the app was drawn for.
//
// Zero unless a session was started with that setting on, and set immediately
// before the launch that uses it -- see LauncherModel.boot, which hands over
// the other per-session settings at the same moment and for the same reason.
// Upright, whichever way the app runs: guestScreen turns it over below for the
// one shape of app that is told a landscape screen, exactly as it does for the
// sizes an app was drawn for.
CGSize g_expanded_screen = CGSizeZero;

// The バンドル版/ホスト版 setting for libxml2, set beside the expanded screen for the
// same reason. See setHostLibxml2: in guest_runtime.h and the launch, which
// is the only reader.
BOOL g_host_libxml2 = NO;

// Defined below, next to the note that explains it.
static bool guestTurnsItsOwnView(NSString* directory);

// Whether the app carries Boehm's Darwin stop-the-world: the collector that
// finds itself among its thread records by comparing Mach ports, and so the
// one kind of guest that needs ports of its own. Asked of the app's own
// __TEXT, by the message that code aborts with when a port answers nothing --
// it is in every build of darwin_stop_world.c and in nothing else. See
// setMachThreadsForGuest.
//
// And a JavaScriptCore of its own, whose conservative collector does the same:
// MachineStackMarker suspends every thread it has registered and reads its
// registers with thread_get_state, and calls CRASH() -- a store to 0xbbadbeef
// -- when that is refused. Titanium ships it as TiCore. A guest's
// JavaScript thread died that way at its first collection, "garbage collection
// failed because thread_get_state returned an error (4)", with the main
// context parked and no stop asked of it. The message is that file's own.
//
// And a Boehm built without its abort messages, which is the same collector
// with nothing to read it by: a Boehm of its own (its GC_init asks for
// GC_LOOP_ON_ABORT, a variable no other code reads) and an import of
// thread_get_state, which only a collector that stops threads by port has a
// use for. A MonoTouch guest's Boehm can be that build, and it does not abort
// when a port is refused -- GC_push_all_stacks skips the thread and goes on.
// So every collection run on one thread left the others' stacks unscanned,
// and what only they held was freed under them: GC_pthread_create's start
// record went while the main context waited on it, and its GC_free faulted on
// a block with no header. Five Unity builds of the corpus are the same shape.
bool stopsThreadsByPort(const GuestMemory& memory, const Loader& loader) {
    static const char* const kMarks[] = {
        "thread_get_state failed",
        "garbage collection failed because thread_get_state returned an error",
    };
    static const char kBoehm[] = "GC_LOOP_ON_ABORT";
    bool boehm = false;
    for (const auto& [img, slide] : loader.images()) {
        const ImageSegment* seg = img->segments();
        for (uint32_t k = 0; k < img->segmentCount(); ++k) {
            if (img->str(seg[k].name_off) != "__TEXT" || !seg[k].vmsize) continue;
            const uint32_t lo = seg[k].vmaddr + slide;
            const uint32_t end = memory.regionEnd(lo);
            if (end <= lo) continue;
            const uint32_t n = std::min<uint32_t>(seg[k].vmsize, end - lo);
            for (const char* mark : kMarks)
                if (memmem(memory.host(lo), n, mark, strlen(mark))) return true;
            if (memmem(memory.host(lo), n, kBoehm, sizeof kBoehm - 1)) boehm = true;
        }
        break;  // the app's own image is images()[0]; libraries do not decide
    }
    if (!boehm) return false;
    for (const Import& im : loader.imports())
        if (im.symbol == "_thread_get_state") return true;
    return false;
}

// Whether the app is an iPad app and nothing else: UIDeviceFamily naming the
// iPad (2) and not the phone (1). A number or an array, as Xcode wrote either.
// Missing means a phone app, which is what iOS reads it as too.
//
// What a bundle *is*, wherever it runs. What the guest is *told* it is on is
// guestRunsAsPad's to say; this is asked only where the question is the
// bundle's own -- the overlay that lets a phone's Foundation read an iPad
// app's resources, see moddedBundlePath.
bool guestIsPadOnly(NSString* directory) {
    return guestInfoIsPadOnly([NSDictionary
        dictionaryWithContentsOfFile:[directory stringByAppendingPathComponent:@"Info.plist"]]);
}

// Whether the app runs as an iPad on this device: an iPad app and nothing
// else anywhere, and a universal one on an iPad. See guestRunsAsPadFor. Every
// answer about the device the guest is on follows this -- the idiom, the
// model, the machine, the Info.plist keys and the main nib, the screen -- so
// they name one device.
//
// A universal game reached its title on an iPad told it was on a phone, and
// showed its phone layout enlarged, where on a real iPad it lays itself out
// for the iPad. On a phone this is guestIsPadOnly, exactly.
bool guestRunsAsPad(NSString* directory) {
    return guestInfoRunsAsPad([NSDictionary
        dictionaryWithContentsOfFile:[directory stringByAppendingPathComponent:@"Info.plist"]]);
}

// Whether the bundle was built against an SDK older than `version`, read off
// DTPlatformVersion as guestLinkedBeforeIOS8 reads it; a bundle that names none
// predates the key.
static bool guestLinkedBefore(NSString* directory, double version) {
    NSString* path = [directory stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary* d = [NSDictionary dictionaryWithContentsOfFile:path];
    NSString* sdk = d[@"DTPlatformVersion"];
    if (![sdk isKindOfClass:NSString.class] || !sdk.length) return true;
    return sdk.doubleValue < version;
}

// That SDK as a number, for guestMachineFor: zero for a bundle that names
// none or whose value does not parse, which falls before every version as
// guestLinkedBefore has it fall.
static double guestLinkedSdk(NSString* directory) {
    NSString* path = [directory stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary* d = [NSDictionary dictionaryWithContentsOfFile:path];
    NSString* sdk = d[@"DTPlatformVersion"];
    if (![sdk isKindOfClass:NSString.class] || !sdk.length) return 0;
    return sdk.doubleValue;
}

#if IOS32_ADDON
static bool guestSaysExitsOnSuspend(NSString* directory) {
    NSString* path = [directory stringByAppendingPathComponent:@"Info.plist"];
    id says = [NSDictionary dictionaryWithContentsOfFile:path][@"UIApplicationExitsOnSuspend"];
    return [says respondsToSelector:@selector(boolValue)] && [says boolValue];
}
#endif

std::string guestScreen(NSString* directory) {
    // The room inside the safe area, when the launcher has been told to offer
    // it. An app of this era lays out against whatever UIScreen says, so one
    // that positions by autoresizing mask -- a navigation bar at the top, a tab
    // bar at the bottom, a list between them -- simply gets a longer list. One
    // that positions by constant does not move, and what it leaves is a band of
    // its own background at the bottom: the app is not told anything false, it
    // is told a bigger screen and does what it was written to do with it.
    std::string upright;
    // The scale the screen answers, where it is not the 2 every phone app is
    // told. See below.
    std::string scale;
    if (guestRunsAsPad(directory)) {
        // An iPad app's own screen: what every iPad of its era reported, in
        // points, upright. It is fitted into the display the way a phone
        // app's 320x480 is. Ahead of the expanded room, which is a phone's
        // room made longer and nothing an iPad app was written for. A
        // universal app on an iPad the same: it is an iPad app there, and
        // given a phone's screen it lays out its phone interface and is
        // scaled up to the iPad's display.
        upright = "768x1024";
        // And at the scale of its era. The first iPad with a retina screen
        // came with iOS 5.1; an iPad app built against anything older had
        // only ever been told 1, and one told 2 believes itself on a device
        // it was never written for. One such is Unity 3 against the 4.2
        // SDK: told 2, it set its view's contentScaleFactor to 2 and went on
        // drawing the 1024x768 an iPad of its day had -- a quarter of the
        // 2048x1536 surface, in the corner of the screen.
        if (guestLinkedBefore(directory, 5.1)) scale = "@1";
    } else if (g_expanded_screen.width > 0 && g_expanded_screen.height > 0) {
        const unsigned w = (unsigned)std::lround(g_expanded_screen.width);
        const unsigned h = (unsigned)std::lround(g_expanded_screen.height);
        upright = std::to_string(w) + "x" + std::to_string(h);
    } else {
        upright = guestSupports568(directory) ? "320x568" : "320x480";
    }
    // The one shape of app the paragraph above does not describe: a landscape
    // one linked against iOS 8 or later. iOS itself draws that line and draws
    // it by link time -- an app linked before iOS 8 gets the fixed portrait
    // bounds whatever it is doing, and one linked on or after gets the scene's;
    // UIKit still carries the switch, `_isLinkedOnOrAfterYukon`, Yukon being
    // iOS 8. So the answer is the app's own SDK.
    //
    // A Unity 4.6 guest built against the iOS 9.1 SDK is the case. Unity
    // does not turn itself the way a game of 2010 does: it asks for the
    // screen, believes the answer, and leaves the turning to a view controller
    // UIKit is supposed to rotate. Told 320x568 it laid a portrait world out,
    // and the launcher then turned that portrait window into the landscape
    // rectangle the app had asked the host for -- a quarter turn out with the
    // aspect ratio destroyed, which is what a person looking at the screen
    // sees and what no log line says.
    //
    // The link-time line was drawn here and it was the wrong line, which
    // apps that predate it showed. It is the right line for what UIScreen
    // *answered* -- an app linked before iOS 8 was told the portrait bounds
    // whatever it was doing -- and the wrong one for the question this
    // function is really deciding, which is what shape the app's drawing
    // surface is.
    //
    // Because UIKit rotated the view. An app whose Info.plist names only
    // landscape orientations was turned by UIKit on every system back to iOS
    // 2: the window stayed portrait, the root controller's view was given the
    // swapped bounds and a quarter turn, and a CAEAGLLayer on that view was
    // landscape. So the app read a portrait UIScreen, swapped it itself, and
    // set a landscape viewport into a landscape drawable. Here it got a
    // portrait layer instead -- nothing rotates a guest's view, the launcher
    // turns the whole window -- and the two disagreed.
    //
    // A guest that sets glViewport 0 0 1136 640 and glOrthof -88 1048 640 0
    // into a 640x1136 drawable shows it in full. Everything past 640
    // pixels fell off, the picture came out a quarter turn from the interface,
    // and touches landed where the app was not drawing. Another's splash
    // was a narrow vertical strip of white in the middle of a landscape
    // screen. Both are iphoneos7.1 and both were excluded by the line above.
    //
    // The plist is the whole test, and it is the same one UIKit applied: an
    // array that names landscape and nothing else. An app built against
    // iphoneos7.1 whose array names Portrait too is not one of them,
    // because UIKit would not have forced it either way; nor is one with
    // no array at all or one that names Portrait among three, which
    // turn their own world and still do.
    //
    // Except an app that turns its own view: it swaps whatever this answers,
    // so the turned rectangle comes back turned twice. See
    // guestTurnsItsOwnView.
    if (guestIsLandscapeOnly(directory) && !guestTurnsItsOwnView(directory)) {
        unsigned w = 0, h = 0;
        if (sscanf(upright.c_str(), "%ux%u", &w, &h) == 2) {
            return std::to_string(h) + "x" + std::to_string(w) + scale;
        }
    }
    return upright + scale;
}


// Whether a landscape-only app turns its own drawing view, rather than leaving
// the turn to UIKit -- which decides which of the two screens it must be told.
//
// Unity 3.x is the case, and the whole of it in this corpus. Its AppController
// does the turn itself, in OrientView:
//
//     [CATransaction begin];
//     view.transform = TransformForOrientation(orient);
//     CGRect b = [[UIScreen mainScreen] bounds];
//     view.bounds  = CGRectMake(0, 0, b.size.height, b.size.width);
//
// It *swaps whatever it is told*. Handed the turned 568x320 this file makes for
// a landscape-only plist, it sets a 320x568 drawable and then goes on setting
// glViewport 0 0 1136 640 into it: measured on such a guest, the drawable went
// 1136x640 -> 640x1136 the instant -[EAGLView setTransform:] ran, and the
// picture came up a quarter turn out, filling 320 of the window's 568 points.
// Told the upright 320x568 instead, the same swap produces 568x320 and the
// viewport lines up -- verified with IOS32_SCREEN and IOS32_TURN before this
// existed.
//
// Unity 4.0 moved that turn onto UnityViewControllerBase and UIKit's own
// autorotation, which is why games built with 4.0 and later
// need the opposite treatment and already have it. So the version is the
// question, and it is asked of the one string Unity leaves in the binary.
//
// Read as a whole C string rather than as a substring: a bare
// digits-dot-digits-dot-digits run occurs in plenty of data, and what is
// wanted is the string that is *only* that. The first one settles it.
static bool guestTurnsItsOwnView(NSString* directory) {
    NSString* info = [directory stringByAppendingPathComponent:@"Info.plist"];
    NSDictionary* d = [NSDictionary dictionaryWithContentsOfFile:info];
    NSString* exe = d[@"CFBundleExecutable"];
    if (![exe isKindOfClass:NSString.class] || !exe.length) return false;
    NSData* image = executableBytes([directory stringByAppendingPathComponent:exe], nil);
    if (!image.length) return false;
    const uint8_t* p = (const uint8_t*)image.bytes;
    const NSUInteger n = image.length;
    // A Unity version is major.minor.patch then one of f, p or b then a build
    // number: 3.5.7f6, 4.0.0f7, 4.6.1p3.
    NSUInteger start = 0;
    for (NSUInteger i = 0; i <= n; ++i) {
        if (i < n && p[i]) continue;              // still inside a string
        const NSUInteger len = i - start;
        start = i + 1;
        if (len < 7 || len > 12) continue;
        const uint8_t* s0 = p + i - len;
        unsigned dots = 0, marks = 0, digits = 0;
        bool shaped = true;
        for (NSUInteger k = 0; k < len && shaped; ++k) {
            const uint8_t c = s0[k];
            if (c >= '0' && c <= '9') { ++digits; continue; }
            if (c == '.' && marks == 0) { ++dots; continue; }
            if ((c == 'f' || c == 'p' || c == 'b') && dots == 2 && marks == 0) {
                ++marks;
                continue;
            }
            shaped = false;
        }
        if (!shaped || dots != 2 || marks != 1 || digits < 4) continue;
        const unsigned major = (unsigned)(s0[0] - '0');
        if (s0[1] != '.') continue;               // a single-digit major only
        NSLog(@"ios32: the app is Unity %.*s", (int)len, (const char*)s0);
        return major <= 3;
    }
    return false;
}

// Whether the app was linked before iOS 8, which is the line iOS itself drew
// for what `-[UIScreen bounds]` answered: before, the fixed portrait
// rectangle whatever the app was doing; on or after, the scene's. UIKit still
// carries the switch, `_isLinkedOnOrAfterYukon`.
//
// Read off DTPlatformVersion, which is the SDK the bundle was built against
// and the nearest thing a bundle carries to its link date. A bundle that does
// not name one predates the key and is certainly older than iOS 8, and so is
// one whose value does not parse -- "GM" among them -- which is why the
// unreadable answers all fall the same way.
static bool guestLinkedBeforeIOS8(NSString* directory) {
    return guestLinkedBefore(directory, 8.0);
}

// Whether an app means to open a camera, from the classes it imports.
//
// The AVCapture family and nothing wider. AVFoundation is also where
// AVAudioPlayer lives, so the framework a guest links against says only that
// it has sound; a class out of that family is named by an app that intends to
// capture and by no other. The image's bind table is the same list of imports
// the loader works from, read here before there is a session to read it out of.
bool guestWantsCamera(NSString* directory) {
    Image img;
    std::string err;
    std::string path = imagePathFor(directory).UTF8String;
    if (!img.open(path, &err)) return false;
    constexpr std::string_view kCaptureClass = "_OBJC_CLASS_$_AVCapture";
    const ImageBind* binds = img.binds();
    for (uint32_t i = 0; i < img.bindCount(); ++i) {
        if (img.str(binds[i].sym_off).compare(0, kCaptureClass.size(),
                                              kCaptureClass) == 0) {
            return true;
        }
    }
    return false;
}

// How long the launch will hold for an answer. Long enough that a person who
// looks up from the phone and reads the dialog still decides the guest's
// question, short enough that a dialog nobody ever answers cannot leave a
// tapped app permanently unstarted.
constexpr double kCameraAnswerWait = 30.0;
