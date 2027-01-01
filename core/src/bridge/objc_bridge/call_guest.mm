// Part of core/src/bridge/objc_bridge.mm: the methods a guest view controller is given, the ownership rules by selector family, and callGuest().
#if TARGET_OS_IPHONE
// A controller's view out of its own nib, set to the screen it is loaded on.
//
// UIKit up to iOS 9 set a controller's archived view to its default frame as
// it loaded it, where the controller's autoresizesArchivedViewToFullSize was
// on -- Interface Builder's "Resize View From NIB", which a nib archives only
// when it is off -- and no container was to size it. Measured on an iPhone 5
// (tools/devprobe/cases/fw_nib_view.m), linked against the SDKs from 3.1 to
// 9.0: the frame is the application frame of the screen the app is told, all
// of it, whatever the size and the autoresizing mask the nib gave the view --
// 768x1004, 320x460, 480x320 on its side and 1136x640 with both sides fixed
// all came out the same. For an app built before iOS 8 that screen is upright
// whichever way up the app starts, so in an app that starts in landscape the
// view is 320x568 until a window turns it. A controller made in code by
// -initWithNibName:bundle: has the flag off, and its view the nib's size.
//
// A guest takes that shape at its word. A game reads the view's frame in its
// controller's -awakeFromNib and sizes its framebuffer and its viewport by it;
// one swaps the sides of the framebuffer it made there, knowing the view to be
// upright still, and with a view already on its side drew the game in a
// 640x1136 corner of a 1136x640 screen. Another has one nib for both
// families, 768x1004; another a nib for the 4-inch phone drawn in pixels,
// 1136x640, for a controller it makes in code, and halves it itself.
//
// Today's UIKit has the flag, reads it from the nib and has the method that
// applies it, but its -loadView is not the one that runs here, and the frame
// it would apply is the host's screen. The status bar the frame lacks is the
// one the guest shows now (its last -setStatusBarHidden:, or its Info.plist's
// word): off the height of an upright screen, and off the width where the
// guest was started on its side. The origin stays at the corner, as
// fitControllerView puts it, rather than below the bar as UIKit put it: the
// launcher's own bar is above the guest's window, so a view at y 20 would
// leave a band of nothing over it. IOS32_ARCHIVED_FRAME=0 leaves the view as
// its nib made it; see archivedViewBar.
//
// One thing of iOS 9's is not followed: it set a part of a page to the whole
// screen as well, a view smaller than the screen both ways whose mask lets
// neither side follow. A game built for iOS 3.2 has such a page of 638x328,
// its controller in the main nib with the flag on, and lays it over a box of
// that size by its centre alone: made 768x1024 there, the page lies 348 points
// above the box, and its one way back is outside the box, where no touch
// reaches it. It shipped so, and its page keeps the nib's size (`pinned` of
// archivedViewSize). Every view seen to need the frame has a mask that lets
// both sides follow.
//
// What the application frame asks of a controller, here and for a view its
// -loadView made (fitMadeViewToScreen), through a send its class may not
// answer: wantsFullScreenLayout, which the SDK has declared deprecated since
// iOS 7. A guest controller may answer it with its own method: its BOOL is
// a byte (see GuestBOOL).
static bool controllerSays(UIViewController* vc, const char* name, bool otherwise) {
    SEL sel = sel_registerName(name);
    if (![vc respondsToSelector:sel]) return otherwise;
    return ((ios32::GuestBOOL (*)(id, SEL))objc_msgSend)(vc, sel) != 0;
}

// The controller's autoresizesArchivedViewToFullSize, which no header has,
// read where UIKit reads it: the controller's own archive, as it is decoded.
// UIKit decodes a controller with the flag on unless its archive holds
// UIAutoresizesArchivedViewToFullSize, which Interface Builder writes only
// to turn it off, and a controller made in code -- -init,
// -initWithNibName:bundle: -- has it off (measured on Mac Catalyst's UIKit;
// iOS 16.4's -[UIViewController initWithCoder:] sets it the same way, and
// nothing else in its UIKit sends the setter). So each controller decoded is
// noted here, from UIViewController's -initWithCoder: (bindClasses), with
// what its archive says, read through NSCoder's own -containsValueForKey: and
// -decodeBoolForKey:; one not noted is one made in code. A guest controller
// that answers the flag with a method of its own is asked that, as before.
// A guest that turns the flag with UIKit's setter, which no header has
// either, is not seen.
static char kIos32ArchivedViewResizes;

static void noteTheArchivedResize(id made, NSCoder* coder) {
    if (!made || !coder) return;
    NSString* const key = @"UIAutoresizesArchivedViewToFullSize";
    bool on = true;
    @try {
        on = !coder.allowsKeyedCoding || ![coder containsValueForKey:key] ||
             [coder decodeBoolForKey:key];
    } @catch (id) {
    }
    objc_setAssociatedObject(made, &kIos32ArchivedViewResizes, on ? @YES : nil,
                             OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static bool archivedViewResizes(UIViewController* vc) {
    ObjCBridge* b = g_bridge;
    if (b && b->guestImplements((void*)vc, "autoresizesArchivedViewToFullSize"))
        return controllerSays(vc, "autoresizesArchivedViewToFullSize", true);
    return objc_getAssociatedObject(vc, &kIos32ArchivedViewResizes) != nil;
}

// Whether a controller's view is its container's to size rather than the
// application frame's: a navigation, tab or split controller's child, or any
// other with a parent, and a popover's content, which is the size the guest
// gives it.
static bool aContainerSizesTheView(UIViewController* vc) {
    return vc.parentViewController != nil ||
           vc.modalPresentationStyle == UIModalPresentationPopover;
}

static void fitArchivedViewToScreen(UIViewController* vc, NSString* nib) {
    const char* spec = screenBoundsOverride();
    unsigned w = 0, h = 0;
    if (!spec || sscanf(spec, "%ux%u", &w, &h) != 2 || !w || !h) return;
    UIView* view = vc.viewIfLoaded;
    if (!view) return;
    const double sdk = guestLinkedSdkTold();
    const bool resizes = archivedViewResizes(vc), in_container = aContainerSizesTheView(vc);
    // Before the controller is asked anything: its -wantsFullScreenLayout may
    // be the guest's code.
    if (archivedViewBar(resizes, in_container, false, false, sdk) < 0) return;
    ObjCBridge* b = g_bridge;
    const double bar = archivedViewBar(resizes, in_container, b && b->guestShowsTheStatusBarNow(),
                                       controllerSays(vc, "wantsFullScreenLayout", false), sdk);
    unsigned across = 0, down = 0;
    const char* surface = screenOverride();
    const bool on_its_side = surface && sscanf(surface, "%ux%u", &across, &down) == 2 &&
                             across > down && w < h;
    const CGSize have = view.bounds.size;
    const bool pinned = !(view.autoresizingMask & (UIViewAutoresizingFlexibleWidth |
                                                   UIViewAutoresizingFlexibleHeight));
    const ArchivedViewSize fit =
        archivedViewSize(have.width, have.height, w, h, bar, on_its_side, pinned);
    if (!fit.changed) return;
    view.frame = CGRectMake(0, 0, fit.width, fit.height);
    static int said = 0;
    if (said++ < 4) {
        NSLog(@"ios32: %@.nib's view is %.0fx%.0f; set to %.0fx%.0f, %s the guest is told, "
              @"as UIKit of the day did on loading it",
              nib, have.width, have.height, fit.width, fit.height,
              bar > 0 ? "the screen less its status bar" : "the whole screen");
    }
}

// A controller's view that UIKit's own -loadView made in code, given the
// size of the era's application frame where it came out with no width or no
// height.
//
// UIKit of iOS 3 to 9 made a controller's view at its default frame when
// there was no nib: -[UIViewController loadView] at the application frame
// (the whole screen for a controller that wanted full-screen layout), and
// -[UITableViewController loadView] the table at [[UIScreen mainScreen]
// applicationFrame], both flexible both ways. A guest could read [self view]
// straight after -initWithStyle: and find the table the screen's size less
// the bar, and add it to a view of its own with no frame or mask of its own
// and have a list. Today's UIKit, measured on Mac Catalyst, makes a plain
// controller's view, a collection view controller's and a container's own
// the size of the screen -- which fitControllerView brings to the guest's --
// but a table view controller's table at 0,0 0x0, mask 18, for its container
// to size. Added to a guest's own view with no frame, it stays 0x0 for good:
// the table asks for its sections and rows again and again and never for a
// cell, and the list is empty.
//
// So a view that came out of UIKit's -loadView with a side of nought is
// given that frame's size: the screen the guest draws into (screenOverride,
// the surface), less twenty points off its height where the guest shows a
// status bar now and the controller does not want full-screen layout, decided
// through the helpers a nib's view is. It is put at the corner, 0,0, as that
// rule puts a view, and not at the era's 0,20 below a bar: the
// launcher's own bar is above the guest's window. Its autoresizing mask is
// its own.
//
// What it is not is -applicationFrame as the guest is answered it
// (screenBoundsOverride, which takes no bar off, and is upright for a guest
// built before iOS 8 that is handed a landscape surface). For such a guest
// the size is the surface's, 1024x748 on its side and not turned upright:
// on purpose, as fitControllerView gives every view UIKit made the surface
// but a plain UIViewController's in a guest built before iOS 6 whose screen
// answers upright -- the guest's views are framed against the surface they
// are drawn into, and a table the upright size there would hang off its
// bottom edge.
//
// A view UIKit sized, and a nib's view, are left alone, and so is the view
// of a controller a container is to size: a navigation controller that a
// table controller is pushed on gives it its size when it lays the push out,
// as before. The container and IOS32_LOADVIEW_FRAME=0, which leaves every
// such view as UIKit made it, are asked before the controller's
// -wantsFullScreenLayout, which may be the guest's code: a view the rule
// leaves alone has asked the guest nothing. Nothing is done either without
// a screen the guest is told (IOS32_SCREEN=off). Each view given a size is
// said, four times a session.
static void fitMadeViewToScreen(UIViewController* vc) {
    UIView* view = vc.viewIfLoaded;
    if (!view) return;
    const CGRect had = view.frame;
    if (had.size.width > 0 && had.size.height > 0) return;
    const char* spec = screenOverride();
    unsigned w = 0, h = 0;
    if (!spec || sscanf(spec, "%ux%u", &w, &h) != 2 || !w || !h) return;
    const bool in_container = aContainerSizesTheView(vc);
    if (madeViewGrowth(in_container, false, false) < 0) return;
    ObjCBridge* b = g_bridge;
    const bool shows_bar = b && b->guestShowsTheStatusBarNow();
    const bool full_screen = controllerSays(vc, "wantsFullScreenLayout", false);
    const double bar = madeViewGrowth(in_container, shows_bar, full_screen);
    const MadeViewSize fit = madeViewSize(had.size.width, had.size.height, w, h, bar);
    if (!fit.changed) return;
    view.frame = CGRectMake(0, 0, fit.width, fit.height);
    if (b && b->madeViewSaid(4)) {
        NSLog(@"ios32: %s's view came out of UIKit's -loadView at %.0f,%.0f %.0fx%.0f; given "
              @"%.0fx%.0f, the size UIKit of the day made it (the application frame's: %s), "
              @"at the corner, 0,0; its autoresizing mask (%lu) is its own",
              object_getClassName(vc), had.origin.x, had.origin.y, had.size.width,
              had.size.height, fit.width, fit.height,
              bar > 0 ? "the screen less the status bar" : "the whole screen",
              (unsigned long)view.autoresizingMask);
    }
}

// A table view controller of the guest's whose table UIKit's own
// -[UITableViewController loadView] made: the same fit, given as that
// -loadView returns.
//
// fitMadeViewToScreen runs from guestLoadView, which the bridge puts on the
// guest's own subclasses of UIViewController that have no -loadView of their
// own, and on nothing else. A guest of the era as often made the framework's
// class itself -- [[UITableViewController alloc]
// initWithStyle:UITableViewStylePlain] -- and asked it for its view, or its
// table, before any window; or wrote a subclass whose -loadView was [super
// loadView] and a few lines after it. Measured on an iPhone of iOS 9
// (tools/devprobe, UITableViewController.initWithStyle:plain.view.frame and
// UITableViewController.subclassWithItsOwnLoadView.initWithStyle:plain.view.frame),
// with the app linked against every SDK from 3.1 to 9.0: 0,20 320x548 for
// both, the application frame, flexible both ways; here it was 0,0 0x0, which
// no list is drawn in. So -[UITableViewController loadView] is followed,
// process-wide (installFrameworkLoadViewFit, from bindClasses), by the fit,
// for a controller of the guest's alone: one the live session's handle table
// names, which is how the guest came to have it, or one of a class of the
// guest's own, which reaches this -loadView through guestLoadView or through
// its own -loadView's [super loadView]. The launcher's own controllers are
// neither and are left as UIKit makes them.
//
// Given here, inside UIKit's -loadView, the fit sees the view that -loadView
// made and nothing the guest did after: a guest -loadView that goes on to
// size the table, or to put a view of its own in its place, has the last
// word, as it had on the device, and one that never calls super never comes
// here, so a view the guest made itself is its own however small. A guest
// class that goes through guestLoadView is fitted here first, and the fit
// guestLoadView makes after it then finds a view with a size and does
// nothing. The size is fitMadeViewToScreen's and the origin its corner, with
// the same switch (IOS32_LOADVIEW_FRAME=0) and the same container rule: a
// table pushed on a navigation controller before its view is asked for is
// the navigation controller's to size.
//
// UITableViewController alone: the plain controller's view and the
// collection view controller's come out of today's -loadView the screen's
// size, a subclass's [super loadView] as the framework class's, which
// fitControllerView brings to the guest's at the -view that asked for it
// (the device's 0,0 320x568 for a plain one, measured beside the table), and
// no other framework class has been seen to make one with a side of nought.
static void fitAFrameworkControllersMadeView(UIViewController* vc) {
    ObjCBridge* b = g_bridge;
    if (!b || !vc) return;
    bool guests = b->existingHandleFor((const void*)vc) != 0;
    for (Class k = object_getClass(vc); k && !guests; k = class_getSuperclass(k)) {
        guests = b->isSynthesisedClass((const void*)k);
    }
    if (!guests) return;
    fitMadeViewToScreen(vc);
}

// UIKit's -[UITableViewController loadView], then the fit above. Its own
// method where the class has one, and one of its own over UIViewController's
// where it has not, so that no other class's -loadView is touched. Once a
// process: the hook outlives every session and asks the live one.
static void installFrameworkLoadViewFit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class tvc = objc_getClass("UITableViewController");
        SEL load = sel_registerName("loadView");
        Method m = tvc ? class_getInstanceMethod(tvc, load) : nullptr;
        if (!m) return;
        IMP was = method_getImplementation(m);
        IMP now = imp_implementationWithBlock(^(UIViewController* self) {
            ((void (*)(id, SEL))was)(self, load);
            fitAFrameworkControllersMadeView(self);
        });
        if (!class_addMethod(tvc, load, now, method_getTypeEncoding(m))) {
            method_setImplementation(m, now);
        }
    });
}

// What UIKit of the guest's day made of a few of its objects, where today's
// UIKit makes them otherwise -- measured on an iPhone 5 of iOS 9 with the app
// linked against SDK 3.1, 6.1, 7.1, 8.4 and 9.0 (tools/devprobe, the
// fw.uikit.* and fw.device.* cases) -- and the answers UIKit gives a guest's
// bars from the host's own screen.
//
// Each is a hook on UIKit's class put on once for the process (from
// bindClasses, as installFrameworkLoadViewFit is) that asks the live session
// whether what it is looking at is the guest's. The launcher's own views are
// not, and are left as UIKit makes them. IOS32_ERA_UIKIT=0 puts none of them
// on.
//
// Whose an object being made is, is said by the thread making it: inside a
// host call the guest made (ObjCBridge::insideAHostCallOfTheGuests), or
// inside one of the places this side builds the guest's things for it -- a
// nib of the guest's being read, a guest view controller's -loadView, a send
// a guest thread made that was carried to the main thread -- which mark
// themselves with GuestMakes. An object the guest already holds (it has a
// handle) or of a class of the guest's own is the guest's wherever it is
// asked from.
static thread_local int t_guest_makes = 0;

struct GuestMakes {
    explicit GuestMakes(bool on = true) : on_(on) {
        if (on_) ++t_guest_makes;
    }
    ~GuestMakes() {
        if (on_) --t_guest_makes;
    }
    GuestMakes(const GuestMakes&) = delete;
    GuestMakes& operator=(const GuestMakes&) = delete;

private:
    bool on_;
};

static bool aGuestClassFrom(ObjCBridge* b, Class k) {
    for (; k; k = class_getSuperclass(k)) {
        if (b->isSynthesisedClass((const void*)k)) return true;
    }
    return false;
}

// Whether the guest holds `obj`: a handle for it, or a class of its own.
static bool theGuestHolds(id obj) {
    ObjCBridge* b = g_bridge;
    if (!b || !obj) return false;
    return b->existingHandleFor((const void*)obj) != 0 || aGuestClassFrom(b, object_getClass(obj));
}

// Whether `obj` is being made, or asked, for the guest. See above.
static bool madeForTheGuest(id obj) {
    ObjCBridge* b = g_bridge;
    if (!b || !obj) return false;
    if (t_guest_makes > 0 || ObjCBridge::insideAHostCallOfTheGuests()) return true;
    return theGuestHolds(obj);
}

// Whether `obj` is of the framework's class itself or of a class of the
// guest's under it, and of nothing of UIKit's own in between: a private
// subclass UIKit makes for its own ends -- the table inside a picker's
// wheels -- is UIKit's business, and the guest never had it.
static bool ofTheClassOrTheGuests(id obj, Class framework) {
    ObjCBridge* b = g_bridge;
    if (!b || !obj || !framework) return false;
    for (Class k = object_getClass(obj); k; k = class_getSuperclass(k)) {
        if (k == framework) return true;
        if (!b->isSynthesisedClass((const void*)k)) return false;
    }
    return false;
}

// The IMP `cls` answers `sel` with, its own or inherited, and null where it
// answers no such method.
static IMP uikitsOwn(Class cls, SEL sel) {
    Method m = cls ? class_getInstanceMethod(cls, sel) : nullptr;
    return m ? method_getImplementation(m) : nullptr;
}

// Puts `now` in place of `cls`'s own `sel`, or adds it to `cls` where the
// method is inherited, so that no other class's is touched. The IMP it
// replaces is read first (uikitsOwn) and captured by the block, as
// installFrameworkLoadViewFit does.
static void putInPlace(Class cls, SEL sel, IMP now) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    if (!class_addMethod(cls, sel, now, method_getTypeEncoding(m))) method_setImplementation(m, now);
}

// The colour a nib names rather than spells. Interface Builder of the first
// iPhone SDKs wrote a pattern of the system's as the name of the UIColor method
// that makes it, under UIPatternSelector: a grouped table's ground, a scroll
// view's, the back of a page that flips over. UIKit of iOS 9 reads it as that
// method's colour (tools/devprobe's fw_nib_colour). Today's does not know the
// key and makes of such an entry a colour that is clear all through, so the
// table stood on whatever was behind it, black in most apps. Nil where the
// archive names none, or one that is not such a method.
static UIColor* theColourANibNames(NSCoder* coder) {
    static NSString* const kNamed = @"UIPatternSelector";
    if (!coder.allowsKeyedCoding || ![coder containsValueForKey:kNamed]) return nil;
    NSString* const name = [coder decodeObjectForKey:kNamed];
    if (![name isKindOfClass:[NSString class]]) return nil;
    for (NSString* one in @[ @"groupTableViewBackgroundColor", @"scrollViewTexturedBackgroundColor",
                             @"viewFlipsideBackgroundColor", @"underPageBackgroundColor" ]) {
        SEL const make = NSSelectorFromString(one);
        if ([name isEqualToString:one] && [UIColor respondsToSelector:make])
            return [UIColor performSelector:make];
    }
    return nil;
}

// A date picker as UIKit of the guest's day made it.
//
// The wheels: today's default style is the compact one, a button that
// opens a calendar, 172.67x40.33 in the simulator with no intrinsic size,
// where an iPhone of iOS 9 made every UIDatePicker the spinning wheels,
// 0,0 320x216 from +new, fitting 320x216 and of that intrinsic size, for an
// app linked against every SDK measured. An app of the era put the picker in
// a sheet or under a field, sized the space for it from its frame, and read
// the date off the wheels as they turned; given the compact button, it laid
// out a 40-point strip and the person had no wheels to turn. So a picker of
// the guest's is given preferredDatePickerStyle Wheels as it is made, in
// code (-initWithFrame:, which -init and +new come through) or from a nib
// (-initWithCoder:).
//
// Choosing the wheels makes the picker 320x216 whatever it was asked to be
// (measured on Mac Catalyst), so the size it was made at is given back: the
// frame -initWithFrame: was asked for, or the bounds and centre its nib
// archived. A side of nought is the wheels' own, 320 across and 216 down --
// the device's +new.
static CGSize eraDatePickerSize(CGSize asked) {
    return CGSizeMake(asked.width > 0 ? asked.width : 320, asked.height > 0 ? asked.height : 216);
}

static void makeTheEraDatePicker(id made, const CGRect* asked, NSCoder* coder) {
    if (!made || !ofTheClassOrTheGuests(made, objc_getClass("UIDatePicker")) || !madeForTheGuest(made))
        return;
    UIDatePicker* picker = (UIDatePicker*)made;
    CGRect bounds = CGRectZero;
    CGPoint center = CGPointZero;
    bool centred = false;
    if (asked) {
        bounds.size = asked->size;
    } else if (coder.allowsKeyedCoding) {
        // UIView archives its geometry as its bounds and its centre.
        if ([coder containsValueForKey:@"UIBounds"]) bounds = [coder decodeCGRectForKey:@"UIBounds"];
        if ([coder containsValueForKey:@"UICenter"]) {
            center = [coder decodeCGPointForKey:@"UICenter"];
            centred = true;
        }
    }
    const CGPoint origin = asked ? asked->origin : picker.frame.origin;
    picker.preferredDatePickerStyle = UIDatePickerStyleWheels;
    const CGSize size = eraDatePickerSize(bounds.size);
    if (centred) {
        picker.bounds = CGRectMake(bounds.origin.x, bounds.origin.y, size.width, size.height);
        picker.center = center;
    } else {
        picker.frame = CGRectMake(origin.x, origin.y, size.width, size.height);
    }
}

// The grey a text field's placeholder is written in, for an app built before iOS 7.
//
// It was one light grey, whatever the field lay on: an iPhone of iOS 9 writes it in white
// at 0.7 for an app linked against 2.0, 4.3 or 6.1, and says so in -attributedPlaceholder; for
// one linked against 7.0 or 9.0 it is nearly black, and thin (tools/devprobe, fw.placeholder.*).
// Today's is of the second kind, so the hint in a black field of an old app was black on
// black. Such a field's is written in the old grey as the app gives it, or its nib. One
// the app gave a colour of its own keeps it.
static void writeTheEraPlaceholder(UITextField* field) {
    const double sdk = guestLinkedSdkTold();
    if (!field || sdk >= 7.0 || !ofTheClassOrTheGuests(field, [UITextField class]) || !madeForTheGuest(field)) return;
    NSString* const words = field.placeholder;
    if (!words.length) return;
    UIColor* const has = [field.attributedPlaceholder attribute:NSForegroundColorAttributeName
                                                        atIndex:0
                                                 effectiveRange:nullptr];
    if (has && ![has isEqual:UIColor.placeholderTextColor]) return;
    // No font and no paragraph: UIKit fills in the field's own, and again when they change.
    NSAttributedString* const now = [[[NSAttributedString alloc]
        initWithString:words
            attributes:@{NSForegroundColorAttributeName : [UIColor colorWithWhite:0.7 alpha:1]}] autorelease];
    SEL const set = @selector(setAttributedPlaceholder:);
    ((void (*)(id, SEL, NSAttributedString*))uikitsOwn([UITextField class], set))(field, set, now);
}

// The cells of a table read again, given back to the rows they were in.
//
// A table keeps the cells its rows let go of, and -dequeueReusableCellWithIdentifier: gives
// the last one first. An iPhone of iOS 9 lets the rows in view go from the last to the first
// as it reads its data again, so every row is given the cell it had, whatever SDK the app was
// linked against (tools/devprobe, fw.cellreuse.*). Today's lets them go in no such order, and
// each row is given another's. An app whose rows are of two kinds under one name takes out of
// a new cell what its row does not want and puts nothing back: here half of its menu was blank
// once a page of it had been come back from.
//
// So the cells in view are noted as a table of the guest's reads its data again, the first row's
// first, before those noted earlier that no row has been given since. The one first in that
// order is the one a row is given. UIKit has no way to ask it for one cell, so those it gives
// first are laid aside until it is their turn: they stay the table's hidden subviews, as UIKit
// has them. A cell let go of since, by a row scrolled out of view, goes before them all. And
// UIKit keeps only so many: one it has put out of the table is still given, told as UIKit
// tells it that it is used again.
static char kIos32CellsInOrder, kIos32CellsAside;

static bool isATablesCell(UIView* view) { return [object_getClass(view) isSubclassOfClass:[UITableViewCell class]]; }

static bool holdsTheSame(NSArray* some, id one) { return some && [some indexOfObjectIdenticalTo:one] != NSNotFound; }

static void noteTheCellsInView(UITableView* table) {
    if (!ofTheClassOrTheGuests(table, [UITableView class]) || !theGuestHolds(table)) return;
    NSArray* const aside = objc_getAssociatedObject(table, &kIos32CellsAside);
    NSMutableArray<UITableViewCell*>* const now = [NSMutableArray array];
    for (UIView* v in table.subviews)
        if (!v.hidden && isATablesCell(v) && ((UITableViewCell*)v).reuseIdentifier.length && !holdsTheSame(aside, v))
            [now addObject:(UITableViewCell*)v];
    // Read twice before it is laid out: the note of the first time stands.
    if (!now.count) return;
    [now sortWithOptions:NSSortStable
         usingComparator:^NSComparisonResult(UITableViewCell* one, UITableViewCell* other) {
             const CGFloat a = one.frame.origin.y, b = other.frame.origin.y;
             return a < b ? NSOrderedAscending : a > b ? NSOrderedDescending : NSOrderedSame;
         }];
    for (UITableViewCell* older in (NSArray*)objc_getAssociatedObject(table, &kIos32CellsInOrder))
        if (older.superview == table && !holdsTheSame(now, older)) [now addObject:older];
    // Those let go of before this, by a scroll or a row taken out, come after them too.
    for (UIView* v in table.subviews)
        if (v.hidden && isATablesCell(v) && !holdsTheSame(now, v)) [now addObject:(UITableViewCell*)v];
    objc_setAssociatedObject(table, &kIos32CellsInOrder, now, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// The cell of `kind` whose turn it is, nil where none of those noted is left and none was let go
// of since; `uikits` is UIKit's own -dequeueReusableCellWithIdentifier:. A registered class is
// made anew where UIKit has none to give, so it is asked only while one is seen to wait.
static UITableViewCell* theCellWhoseTurnItIs(UITableView* table, NSString* kind, UITableViewCell* (^uikits)(void)) {
    NSMutableArray<UITableViewCell*>* const order = objc_getAssociatedObject(table, &kIos32CellsInOrder);
    if (!order.count || !kind.length) return nil;
    NSMutableArray<UITableViewCell*>* aside = objc_getAssociatedObject(table, &kIos32CellsAside);
    if (!aside) {
        aside = [NSMutableArray array];
        objc_setAssociatedObject(table, &kIos32CellsAside, aside, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    auto ofTheKind = [kind](UITableViewCell* cell) { return [cell.reuseIdentifier isEqualToString:kind]; };
    auto waits = [&] {
        for (UIView* v in table.subviews)
            if (v.hidden && isATablesCell(v) && !holdsTheSame(aside, v) && ofTheKind((UITableViewCell*)v)) return true;
        return false;
    };
    // The first of the kind, if UIKit has let go of it: given to us, or put out of the table.
    auto itsTurn = [&]() -> UITableViewCell* {
        for (UITableViewCell* first in order) {
            if (!ofTheKind(first)) continue;
            const bool put_out = !first.superview;
            if (!put_out && !holdsTheSame(aside, first)) return nil;
            [[first retain] autorelease];
            [order removeObjectIdenticalTo:first];
            [aside removeObjectIdenticalTo:first];
            if (put_out) [first prepareForReuse];
            return first;
        }
        return nil;
    };
    while (waits()) {
        UITableViewCell* const next = uikits();
        if (!next || !holdsTheSame(order, next)) return next;
        [aside addObject:next];
        if (UITableViewCell* const cell = itsTurn()) return cell;
    }
    // One noted that is a row's still, as the app reads a few rows again, is passed over.
    for (UITableViewCell* seen in [[order copy] autorelease])
        if (ofTheKind(seen) && seen.superview && !holdsTheSame(aside, seen)) [order removeObjectIdenticalTo:seen];
    return itsTurn();
}

// A table's estimated heights as UIKit of the guest's day left them: nought.
//
// An iPhone of iOS 9 answered 0 for -estimatedRowHeight with the app linked
// against every SDK measured (tools/devprobe, fw.uikit.UITableView.plain and
// .grouped): nothing estimated, every row's height asked of the delegate --
// or the table's rowHeight -- before the table was drawn, the content size
// the sum of them. Today's UIKit answers UITableViewAutomaticDimension, -1,
// and estimates: it asks a height only of the rows it is about to show and
// sizes the content from guesses, so a guest that reads its contentSize, or
// scrolls to a row, before it has scrolled finds another table than the one
// it was written for. The section headers' and footers' estimates came in iOS
// 7 at nought too. So a table of the guest's is given nought for the three as
// it is made: in code (-initWithFrame:style:, which every other initialiser
// comes through) and from a nib (-initWithCoder:). A value the guest sets
// afterwards is its own, and so is one its nib archived; only the automatic
// one today's UIKit puts there is taken back.
static void giveTheEraEstimates(id made, NSCoder* coder) {
    if (!made || !ofTheClassOrTheGuests(made, [UITableView class]) || !madeForTheGuest(made)) return;
    UITableView* table = (UITableView*)made;
    auto archived = [coder](NSString* key) {
        return coder && coder.allowsKeyedCoding && [coder containsValueForKey:key];
    };
    if (table.estimatedRowHeight == UITableViewAutomaticDimension && !archived(@"UIEstimatedRowHeight"))
        table.estimatedRowHeight = 0;
    if (table.estimatedSectionHeaderHeight == UITableViewAutomaticDimension &&
        !archived(@"UIEstimatedSectionHeaderHeight"))
        table.estimatedSectionHeaderHeight = 0;
    if (table.estimatedSectionFooterHeight == UITableViewAutomaticDimension &&
        !archived(@"UIEstimatedSectionFooterHeight"))
        table.estimatedSectionFooterHeight = 0;
    // Its ground is said outright: in a popover today's UIKit takes the one it
    // has by default away.
    if (guestLinkedSdkTold() < 7.0 && !archived(@"UIBackgroundColor"))
        table.backgroundColor = table.style == UITableViewStylePlain ? UIColor.whiteColor
                                                                     : UIColor.systemGroupedBackgroundColor;
}

// What is behind a grouped table whose background view the guest has replaced.
//
// Before iOS 7 its stripes were its backgroundView's, over a clear
// backgroundColor. An app that gave it another view, or none, saw what stood
// behind the table: an iPhone of iOS 9 does so for an app linked against 6.1
// (tools/devprobe, fw.tableground.grouped.*). For one linked against 5.1 or
// earlier the iPhone keeps the stripes until the colour is set as well; an iPad
// of that day had them in the view alone, and an app for it wrote in white on
// the dark popover behind such a table. Today they are the colour's, and stayed.
static void aBackgroundViewReplaced(UITableView* table) {
    const double sdk = guestLinkedSdkTold();
    if (sdk >= 7.0 || (sdk < 6.0 && !guestIsPad()) || table.style != UITableViewStyleGrouped) return;
    if (!ofTheClassOrTheGuests(table, [UITableView class]) || !madeForTheGuest(table)) return;
    // The day's own name for the colour, which is the one a nib has, is another
    // colour object today.
    UIColor* const ground = table.backgroundColor;
    if ([ground isEqual:UIColor.systemGroupedBackgroundColor] ||
        [ground isEqual:UIColor.groupTableViewBackgroundColor])
        table.backgroundColor = UIColor.clearColor;
}

// A text view's font, once it has text, as the guest's day answered it.
//
// A UITextView given no font answers nil, on an iPhone of iOS 9 as here; once
// it has text, the device answered Helvetica at 12 points (tools/devprobe,
// fw.uikit.UITextView, with the app linked against 7.1, 8.4 and 9.0), which
// is the font the text is drawn in -- an attributed string's, where nothing
// names another -- and today's UIKit goes on answering nil. A guest that
// measures its text with the view's font, or makes a bold one from it, was
// handed nil and measured nothing. Only for a text view the guest holds, and
// only where UIKit's answer is nil.
static UIFont* eraTextViewFont(UITextView* view, UIFont* uikits) {
    if (uikits || !g_bridge || !theGuestHolds(view)) return uikits;
    // UITextView's own -text, not a guest subclass's.
    static IMP const text = class_getMethodImplementation([UITextView class], @selector(text));
    NSString* has = ((NSString * (*)(id, SEL))text)(view, @selector(text));
    if (!has.length) return uikits;
    return [UIFont fontWithName:@"Helvetica" size:12];
}

// A bar's size, as UIKit answers it from the host's own screen.
//
// UISearchBar's and UITabBar's -sizeThatFits: take their width from the
// screen where the bar has no superview to take it from (measured on Mac
// Catalyst: the screen's width there, the superview's where there is one),
// and a tab bar its height from UIKit's bar plus the bottom of the safe area
// of the display. So a guest's bar not yet put anywhere was answered the
// host's display -- a search bar's -sizeToFit came out 402 across beside a
// told 320, a tab bar 402x83 where 34 of the 83 are the simulator's home
// indicator -- and a tab bar controller laid its bar out from that answer.
// An iPhone of iOS 9 said 320 and 320x49 (tools/devprobe, fw.uikit.UISearchBar
// and UITabBar). Such a bar is answered the told screen's width where UIKit
// answered the host's (the screen's or the scene's), and a tab bar has the
// host's bottom inset taken off its height, no screen the guest is told of
// having one. Up to iOS 18 UIKit adds that inset only for a bar in a window, and
// it has no bar less than 32 high. What the bar is otherwise -- the 64 points of
// today's search bar, the 49 of a tab bar -- is today's UIKit's, as the rest of
// the bars' sizes are.
static CGSize barSizeOnTheToldScreen(CGSize fits, bool loose, double host_w, double scene_w,
                                     double told_w, double host_inset, bool inset_counts) {
    if (!loose) return fits;
    if (told_w > 0 && (fabs(fits.width - host_w) < 0.5 || fabs(fits.width - scene_w) < 0.5))
        fits.width = told_w;
    if (inset_counts && host_inset > 0 && fits.height - host_inset >= 32) fits.height -= host_inset;
    return fits;
}

// The bottom of the host's safe area: the most any window of its scenes has
// there, which is the launcher's own, the whole height of the display.
static double hostBottomInset(void) {
    CGFloat most = 0;
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow* w in ((UIWindowScene*)scene).windows) most = std::max(most, w.safeAreaInsets.bottom);
    }
    return most;
}

static CGSize guestBarFits(UIView* bar, Class framework, CGSize fits, bool inset_counts) {
    if (!ofTheClassOrTheGuests(bar, framework) || !madeForTheGuest(bar)) return fits;
    const bool loose = !bar.superview && !bar.window;
    if (!loose) return fits;
    unsigned w = 0, h = 0;
    const char* spec = screenOverride();
    if (!spec || sscanf(spec, "%ux%u", &w, &h) != 2) return fits;
    double scene_w = 0, scene_h = 0;
    if (!hostSceneSize(&scene_w, &scene_h)) scene_w = 0;
    return barSizeOnTheToldScreen(fits, loose, UIScreen.mainScreen.bounds.size.width, scene_w, w,
                                  inset_counts ? hostBottomInset() : 0, inset_counts);
}

// The proximity sensor a guest turned on, as the phone it is told it is on
// had one: -[UIDevice setProximityMonitoringEnabled:] YES read back YES on
// an iPhone 5 of iOS 9 (tools/devprobe, fw.device.UIDevice.proximity, for
// every SDK). A simulator has no sensor and reads back NO, which an app takes
// for a device without one. So what the guest set is kept for its session
// and is the answer while it is told it is a phone; an iPad had no sensor
// and the host answers for it. The setting still goes to UIKit, so a phone
// that has the sensor uses it.
struct ProximityTold {
    uint64_t session = 0;
    bool set = false;
    bool on = false;
};
static ProximityTold g_proximity_told;

// UIView's four conversions, where the other space is the fixed one the
// guest was handed: asked of that space, which knows the told screen. See
// Ios32FixedCoordinateSpace; UIKit's own do not ask a space they do not know.
static void installFixedSpaceConversions(void) {
    Class const fixed = objc_getClass("Ios32FixedCoordinateSpace");
    Class const view = [UIView class];
    if (!fixed) return;
    SEL const pt = @selector(convertPoint:toCoordinateSpace:);
    SEL const pf = @selector(convertPoint:fromCoordinateSpace:);
    SEL const rt = @selector(convertRect:toCoordinateSpace:);
    SEL const rf = @selector(convertRect:fromCoordinateSpace:);
    IMP const point_to = uikitsOwn(view, pt), point_from = uikitsOwn(view, pf);
    IMP const rect_to = uikitsOwn(view, rt), rect_from = uikitsOwn(view, rf);
    if (!point_to || !point_from || !rect_to || !rect_from) return;
    putInPlace(view, pt, imp_implementationWithBlock(^CGPoint(UIView* self, CGPoint p, id other) {
        if (object_getClass(other) == fixed) return [other convertPoint:p fromCoordinateSpace:self];
        return ((CGPoint (*)(id, SEL, CGPoint, id))point_to)(self, pt, p, other);
    }));
    putInPlace(view, pf, imp_implementationWithBlock(^CGPoint(UIView* self, CGPoint p, id other) {
        if (object_getClass(other) == fixed) return [other convertPoint:p toCoordinateSpace:self];
        return ((CGPoint (*)(id, SEL, CGPoint, id))point_from)(self, pf, p, other);
    }));
    putInPlace(view, rt, imp_implementationWithBlock(^CGRect(UIView* self, CGRect r, id other) {
        if (object_getClass(other) == fixed) return [other convertRect:r fromCoordinateSpace:self];
        return ((CGRect (*)(id, SEL, CGRect, id))rect_to)(self, rt, r, other);
    }));
    putInPlace(view, rf, imp_implementationWithBlock(^CGRect(UIView* self, CGRect r, id other) {
        if (object_getClass(other) == fixed) return [other convertRect:r toCoordinateSpace:self];
        return ((CGRect (*)(id, SEL, CGRect, id))rect_from)(self, rf, r, other);
    }));
}

// A guest's controllers keep their bars across the top and the bottom.
//
// iOS 27.1 can put the bars of a window in a "vertical bar" down its leading
// or trailing edge -- the tab bar, and the navigation and tool bars' items
// beside it -- on a device that has one (UIVerticalBarEdge.h, and
// UINavigationItem.h's UIVerticalBarCompressionBehavior, "when the tab bar
// and navigation/toolbar items are both rendered together in the vertical
// bar"), and a launcher linked against SDK 27.1 or later is opted in. A
// guest's tab bar there is a strip down the side of a screen laid out for
// one along the bottom, and its navigation bar's buttons are not where its
// screens put them. The way out the SDK gives is per controller:
// -[UIViewController preferredVerticalBarBehavior] answering
// UIVerticalBarBehaviorDisabled, after which "bar content falls back to the
// standard horizontal top and bottom bars" (UIViewController.h).
//
// Who is asked, by the same header: the window's root, or the nearest
// presentation, and on down through
// -childViewControllerForPreferredVerticalBarBehavior -- "the system container
// view controllers forward to their active content by default,
// UINavigationController to its top view controller, UITabBarController to its
// selected view controller" -- to the first that answers no child, whose
// behaviour it is. So the root alone would do where the root is the guest's;
// but a chain may begin at a controller of UIKit's or end at one the guest
// never had a handle for. Every controller the guest holds -- UIViewController
// and every class under it, UIKit's containers and the guest's own classes
// alike -- answers Disabled and no child, so a chain that reaches any of them
// stops there with Disabled, whatever lies below it. The launcher's own
// controllers, which the guest does not hold, are UIKit's and keep the
// vertical bar.
//
// On UIViewController's methods, and on the containers' own where UIKit has
// given one of the framework's containers a -childViewController... of its
// own (UINavigationController and UITabBarController, by the header), each
// read before any is replaced. Only where UIKit has the two methods; nothing
// on a system before 27.1.
//
// Not the other means the SDK offers for a tab bar: -mode resolves to the tab
// bar already unless a tab is a UITabGroup (UITabBarController.h), and the era
// had no UITab; the sidebar's -preferredPlacement is asked only where the
// sidebar and the tab bar are both possible, which is that same mode. A
// tablet's tab bar at the top is the regular width's, and a guest's window is
// given the phone's compact width already (see the traits set where a guest
// window is adopted).
static void installGuestBarsAcrossTheTopAndBottom(void) {
    SEL const behavior = sel_registerName("preferredVerticalBarBehavior");
    SEL const child = sel_registerName("childViewControllerForPreferredVerticalBarBehavior");
    Class const base = [UIViewController class];
    IMP const base_behavior = uikitsOwn(base, behavior), base_child = uikitsOwn(base, child);
    if (!base_behavior || !base_child) return;
    static const NSInteger kDisabled = 1;  // UIVerticalBarBehaviorDisabled
    // The classes whose own methods stand between a controller and
    // UIViewController's: UIViewController itself, and each container of
    // UIKit's that answers either question with an IMP of its own.
    struct Hooked {
        Class cls;
        IMP behavior, child;
    };
    std::vector<Hooked> hooked = {{base, base_behavior, base_child}};
    for (const char* name : {"UINavigationController", "UITabBarController", "UISplitViewController",
                             "UIPageViewController"}) {
        Class const c = objc_getClass(name);
        if (!c) continue;
        IMP const b = uikitsOwn(c, behavior), k = uikitsOwn(c, child);
        if (b != base_behavior || k != base_child) hooked.push_back({c, b, k});
    }
    for (const Hooked& h : hooked) {
        IMP const was_behavior = h.behavior, was_child = h.child;
        if (h.cls == base || was_behavior != base_behavior) {
            putInPlace(h.cls, behavior, imp_implementationWithBlock(^NSInteger(UIViewController* self) {
                if (theGuestHolds(self)) return kDisabled;
                return ((NSInteger (*)(id, SEL))was_behavior)(self, behavior);
            }));
        }
        if (h.cls == base || was_child != base_child) {
            putInPlace(h.cls, child, imp_implementationWithBlock(^UIViewController*(UIViewController* self) {
                if (theGuestHolds(self)) return (UIViewController*)nil;
                return ((UIViewController * (*)(id, SEL))was_child)(self, child);
            }));
        }
    }
}

// A tab bar item's picture and title, put where both are seen.
//
// UIKit draws a tab bar item's picture at its own size in points: it never
// draws one smaller, then or now (SDK 27.3's headers say nothing of a size).
// What changed is the room. The button UIKit kept until iOS 18
// (UITabBarButton, the class the era's own bars were made of; measured on Mac
// Catalyst's UIKit under that design with a phone's traits, a 49-point bar --
// not on a device of the era) puts the picture's centre 17.5 points below the
// top of a 48-point button and the title's line from 34 points down, so a
// picture of 35 points and a title share the 49 points of the bar, the
// item's imageInsets move or shrink the picture's frame, and nothing is
// scaled. Today's floating bar (iOS 26 and later; measured the same way)
// puts its buttons in a capsule 21 points shorter than the bar and four
// points inside it, and the capsule clips; the picture's centre is 20 points
// below the button's top whatever the picture's size, the title's line on
// the button's bottom (from 34 points down in the 83 of a phone's bar), and
// the imageInsets are not read at all, though the item's own
// titlePositionAdjustment moves the title. So a picture taller than 28
// points runs into its title, one taller than 48 out of the capsule's top,
// and in a bar shorter than a phone's 83 the capsule cuts the picture and the
// title both -- in a 49-point bar the title is laid at the capsule's top and
// the picture's centre four points from its bottom. An app of the era drew
// its pictures for the room of its own day -- 35 points above a title was the
// whole of it -- and on iOS 27.3, in a bar a guest made 54 points tall, its
// pictures ran out of the capsule's top and its titles out of its bottom;
// drawn down where they stood, the pictures were still cut at the top and
// stood far from their titles, which were still cut at the bottom.
//
// So a guest's bar is read after UIKit has laid it out, and an item UIKit
// could not fit is laid out again as the era laid it out: the picture with
// its title right under it, the two a block in the middle of the part of the
// bar that is seen (the bar's bounds, less every view between that clips or
// masks) and of the item's own button, the picture as large as that leaves
// room for, never larger than its own (tabBlockIn). In a bar shorter than
// UIKit's own, whose capsule leaves a button too short for a picture of 25
// points and a title, the capsule is first given the bar's whole height
// (tabCapsuleToTheFoot): on iOS 27.3 an app's 54-point bar had a capsule of
// 33 and buttons of 25, which squeezed the title to four points under a
// picture of 35 -- and a first version of this, which found no title there
// (iOS 27.3 holds it in a view of its own) and drew the picture down where
// UIKit had centred it, left the picture cut at the top and the title at the
// bottom. The picture is drawn at the block's size first and UIKit lays the
// item out again; where that is not enough, it is drawn on a clear canvas,
// no taller than the button, whose centre is where UIKit puts the picture's,
// as far up or down it as the block wants it (tabPictureDrawnAt), and the
// title is moved by the item's titlePositionAdjustment, which today's bar
// reads. Neither rule of UIKit's is assumed: the next layout is read again
// and what is still off is moved again, four times at most for a size of bar.
// An item UIKit already fitted -- the picture inside what is seen and clear
// of its title -- is left as UIKit laid it out, and a phone's own 83-point
// bar keeps its capsule; an item whose title is beside its picture (a
// tablet's, or a phone's turned) has its picture drawn down where it stands
// (tabPictureFactor). The item's own pictures and title offset are kept with
// it and go back when the bar is another size, to be laid out again; one the
// guest gives the item afterwards is its own. The first few bars a session
// lays out again are logged -- the capsule, and each item's button, picture,
// title (its class, and how tall it would be unsqueezed) and title offset,
// before each step and as the item stays -- and IOS32_BARWATCH logs every one.
//
// A bar is the guest's when it was made for the guest (marked as it is made),
// the guest holds it or its delegate, its class is the guest's, or it is in
// a window the guest has shown. The launcher's own bars are as UIKit draws
// them.
static char g_guests_tab_bar;
static char g_tab_layout;
static char g_tab_capsule;
static char g_tab_settled;

// A tab bar controller's own view, clear as it was.
//
// An iPhone of iOS 9 gives it no backgroundColor, whichever SDK the app names
// (tools/devprobe, fw.tableground.of.tabs): behind a page the app left clear
// stood what the app had put in its window, or the popover the controller was
// in. Today's -loadView gives it the system's ground, white, and all of that
// is gone. Only UIKit's own colour is taken back, as the view is made.
static void leaveTheTabsViewClear(UIViewController* tabs) {
    if (!ofTheClassOrTheGuests(tabs, [UITabBarController class]) || !madeForTheGuest(tabs)) return;
    UIView* const view = tabs.viewIfLoaded;
    if ([view.backgroundColor isEqual:UIColor.systemBackgroundColor]) view.backgroundColor = nil;
}

// A tab bar controller of an app linked before 5.0 chooses no page as it is
// given its pages: the first is chosen, and its view loaded, as the
// controller's own view appears, or as that is laid out where it is on the
// screen already. selectedIndex is NSNotFound till then. Linked against 5.0 or
// later the choice is made in the call, and today's UIKit makes it there for
// every app. Measured on an iPhone 5 of iOS 9 (tools/devprobe,
// fw.whenloaded.*). An app of the time hands its pages over and then tells each
// what it is to show: a page loaded within the call found nothing.
//
// UIKit chooses by sending itself -setSelectedIndex:, which is not passed on
// while the pages are being handed over. Once a page has been chosen, by the app
// or for it, the next pages are chosen among at once, as they were.
static char g_tabs_chosen;                  // on a tab bar controller: @NO as it waits, @YES once a page was chosen
static UITabBarController* g_tabs_given;    // the one being given its pages; the main thread's

static bool waitsToChooseATab(UITabBarController* tabs) {
    double const sdk = guestLinkedSdkTold();
    return sdk < 5.0 && ![objc_getAssociatedObject(tabs, &g_tabs_chosen) boolValue] &&
           ofTheClassOrTheGuests(tabs, [UITabBarController class]) && madeForTheGuest(tabs) &&
           !tabs.selectedViewController;
}

// Whether a choice of a page is to be passed on.
static bool aTabIsChosen(UITabBarController* tabs) {
    bool const held = tabs == g_tabs_given;
    objc_setAssociatedObject(tabs, &g_tabs_chosen, @(!held), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return !held;
}

static void chooseTheTabThatWaits(UITabBarController* tabs) {
    NSNumber* const chosen = objc_getAssociatedObject(tabs, &g_tabs_chosen);
    if (!chosen || chosen.boolValue || tabs == g_tabs_given || !tabs.viewControllers.count) return;
    tabs.selectedIndex = 0;
}

static void installTheErasChoiceOfATab(void) {
    Class const cls = [UITabBarController class];
    SEL const give = @selector(setViewControllers:animated:), by_index = @selector(setSelectedIndex:),
              by_page = @selector(setSelectedViewController:), appears = @selector(viewWillAppear:),
              lays = @selector(viewWillLayoutSubviews);
    IMP const gives = uikitsOwn(cls, give), indexed = uikitsOwn(cls, by_index), paged = uikitsOwn(cls, by_page),
              appeared = uikitsOwn(cls, appears), laid = uikitsOwn(cls, lays);
    if (!gives || !indexed || !paged || !appeared || !laid) return;
    putInPlace(cls, give, imp_implementationWithBlock(^(UITabBarController* self, NSArray* pages, BOOL animated) {
        UITabBarController* const outer = g_tabs_given;
        if (waitsToChooseATab(self)) g_tabs_given = self;
        ((void (*)(id, SEL, NSArray*, BOOL))gives)(self, give, pages, animated);
        g_tabs_given = outer;
    }));
    putInPlace(cls, by_index, imp_implementationWithBlock(^(UITabBarController* self, NSUInteger index) {
        if (aTabIsChosen(self)) ((void (*)(id, SEL, NSUInteger))indexed)(self, by_index, index);
    }));
    putInPlace(cls, by_page, imp_implementationWithBlock(^(UITabBarController* self, UIViewController* page) {
        if (aTabIsChosen(self)) ((void (*)(id, SEL, id))paged)(self, by_page, page);
    }));
    putInPlace(cls, appears, imp_implementationWithBlock(^(UITabBarController* self, BOOL animated) {
        chooseTheTabThatWaits(self);
        ((void (*)(id, SEL, BOOL))appeared)(self, appears, animated);
    }));
    putInPlace(cls, lays, imp_implementationWithBlock(^(UITabBarController* self) {
        if (self.viewIfLoaded.window) chooseTheTabThatWaits(self);
        ((void (*)(id, SEL))laid)(self, lays);
    }));
}

static void markAGuestsTabBar(id made) {
    if (made && ofTheClassOrTheGuests(made, [UITabBar class]) && madeForTheGuest(made))
        objc_setAssociatedObject(made, &g_guests_tab_bar, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static bool aGuestsTabBar(UITabBar* bar) {
    ObjCBridge* b = g_bridge;
    if (!b || !bar || !ofTheClassOrTheGuests(bar, [UITabBar class])) return false;
    if (objc_getAssociatedObject(bar, &g_guests_tab_bar) || theGuestHolds(bar)) return true;
    if (id owner = bar.delegate; owner && theGuestHolds(owner)) return true;
    if (UIWindow* w = bar.window) {
        for (void* shown : b->guestWindows())
            if (shown == (void*)w) return true;
    }
    return false;
}

// How much a picture UIKit put at `picture` must be drawn down by: the largest
// it can be about the centre UIKit gave it, inside `room` and clear of `title`
// (CGRectNull where the item shows none) on the side the title lies -- below
// it, above it or beside it -- as a part of its size; 1 where it fits, and
// where the centre is outside the room and there is nothing to fit it to.
static CGFloat tabPictureFactor(CGRect picture, CGRect room, CGRect title) {
    if (CGRectIsNull(room) || CGRectIsEmpty(room) || picture.size.width <= 0 || picture.size.height <= 0)
        return 1;
    const CGPoint c = CGPointMake(CGRectGetMidX(picture), CGRectGetMidY(picture));
    CGFloat top = CGRectGetMinY(room), bottom = CGRectGetMaxY(room);
    CGFloat left = CGRectGetMinX(room), right = CGRectGetMaxX(room);
    if (!CGRectIsNull(title) && !CGRectIsEmpty(title)) {
        if (CGRectGetMinY(title) >= c.y) bottom = std::min(bottom, CGRectGetMinY(title));
        else if (CGRectGetMaxY(title) <= c.y) top = std::max(top, CGRectGetMaxY(title));
        else if (CGRectGetMinX(title) >= c.x) right = std::min(right, CGRectGetMinX(title));
        else if (CGRectGetMaxX(title) <= c.x) left = std::max(left, CGRectGetMaxX(title));
    }
    const CGFloat high = 2 * std::min(c.y - top, bottom - c.y);
    const CGFloat wide = 2 * std::min(c.x - left, right - c.x);
    if (high <= 0 || wide <= 0) return 1;
    return std::min<CGFloat>(1, std::min(high / picture.size.height, wide / picture.size.width));
}

// Where a stacked item's picture and title go in a room `room_height` tall
// from `room_top`: the picture with the title right under it, the two a block
// centred in the room `margin` points inside its edges, the picture as tall
// as the room leaves above a title `title_height` tall -- never taller than
// its own `picture_height`, nor wider than `across` (its width in proportion)
// -- and the title's top at the picture's foot. A picture height of nought
// where not a point of picture fits.
struct TabBlock {
    CGFloat picture_top = 0, picture_height = 0, title_top = 0;
};

static TabBlock tabBlockIn(CGFloat room_top, CGFloat room_height, CGFloat title_height,
                           CGFloat picture_width, CGFloat picture_height, CGFloat across,
                           CGFloat margin) {
    TabBlock b;
    if (picture_height <= 0 || picture_width <= 0) return b;
    CGFloat h = std::min(picture_height, room_height - 2 * margin - title_height);
    if (across > 0) h = std::min(h, across * picture_height / picture_width);
    if (h < 1) return b;
    b.picture_height = h;
    b.picture_top = room_top + (room_height - h - title_height) / 2;
    b.title_top = b.picture_top + h;
    return b;
}

// One of the bar's buttons as UIKit laid it out (the button is laid out
// first, as its own pass comes after the bar's), in the bar's space: the
// button, the frame of the picture it shows and that picture's size, its
// title's frame, the height the title would have (iOS 27.3 squeezes it to
// what the picture leaves, four points once), its class, and the bar's
// bounds less every view between them that clips or has a mask. The picture
// and the title are looked for anywhere in the button: iOS 27.3 holds the
// title in a view of its own (a TitleWrapperView), iOS 26 and the era's
// design as the button's own subview.
struct TabSlot {
    bool measured = false;
    CGRect button = CGRectNull, picture = CGRectNull, title = CGRectNull, room = CGRectNull;
    CGSize shown = CGSizeZero;
    CGFloat title_height = 0;
    NSString* title_class = nil;
};

static void tabPartsIn(UIView* v, UIImageView** picture, UILabel** title, int depth) {
    if (depth > 4) return;
    for (UIView* s in v.subviews) {
        if (s.hidden) continue;
        if ([s isKindOfClass:[UIImageView class]]) {
            if (!*picture && ((UIImageView*)s).image) *picture = (UIImageView*)s;
            continue;
        }
        if ([s isKindOfClass:[UILabel class]]) {
            if (!*title && ((UILabel*)s).text.length) *title = (UILabel*)s;
            continue;
        }
        tabPartsIn(s, picture, title, depth + 1);
    }
}

static TabSlot tabSlotIn(UIView* slot, UIView* bar) {
    [slot layoutIfNeeded];
    UIImageView* picture = nil;
    UILabel* title = nil;
    tabPartsIn(slot, &picture, &title, 0);
    TabSlot s;
    if (!picture) return s;
    s.measured = true;
    s.button = [slot convertRect:slot.bounds toView:bar];
    s.picture = [picture convertRect:picture.bounds toView:bar];
    s.shown = picture.image.size;
    if (title) {
        s.title = [title convertRect:title.bounds toView:bar];
        const CGSize natural = [title sizeThatFits:CGSizeMake(CGFLOAT_MAX, CGFLOAT_MAX)];
        s.title_height = std::max<CGFloat>(s.title.size.height, std::ceil(natural.height));
        s.title_class = NSStringFromClass(object_getClass(title));
    }
    s.room = bar.bounds;
    for (UIView* a = picture.superview; a && a != bar; a = a.superview) {
        if (a.clipsToBounds) s.room = CGRectIntersection(s.room, [a convertRect:a.bounds toView:bar]);
        if (UIView* m = a.maskView) s.room = CGRectIntersection(s.room, [m convertRect:m.bounds toView:bar]);
        if (CALayer* m = a.layer.mask) s.room = CGRectIntersection(s.room, [a.layer convertRect:m.frame toLayer:bar.layer]);
    }
    return s;
}

// The factor `p` must be drawn at to fit `s` where UIKit put it: the frame
// UIKit would give it there -- its size, changed by whatever the item's
// insets changed the one shown by, about the same centre -- against the room.
static CGFloat tabSlotFactorFor(const TabSlot& s, UIImage* p) {
    if (!s.measured || !p) return 1;
    const CGSize size = CGSizeMake(p.size.width + s.picture.size.width - s.shown.width,
                                   p.size.height + s.picture.size.height - s.shown.height);
    if (size.width <= 0 || size.height <= 0) return 1;
    const CGRect at = CGRectMake(CGRectGetMidX(s.picture) - size.width / 2, CGRectGetMidY(s.picture) - size.height / 2,
                                 size.width, size.height);
    return tabPictureFactor(at, s.room, s.title);
}

// The floating bar's capsule, given the bar's whole height.
//
// Today's bar lays its capsule along the bar's top, 21 points short of its
// foot (measured: 62 of a phone's 83, 33 of 54, 28 of 49, on Mac Catalyst
// and in a guest's bar on iOS 27.3), the 21 being the room a phone's home
// indicator takes under it, and its buttons four points inside the capsule.
// A guest's window has no home indicator, and a bar of the era's height --
// 49 points, or the 54 an app's own -sizeThatFits: answers -- leaves a button
// 20 or 25 points tall, where a picture and a title stacked cannot both be
// seen. No setting of UIKit's moves the capsule's foot (neither the bar's
// layout margins, its safe area nor its sizing does), so for a guest's bar
// whose items do not fit, the capsule is given the bar's height after UIKit
// has laid it out, every time it does: the capsule, the views in it that are
// as tall as it was, and the buttons and the views beside them as tall as
// the buttons were (the selection's lens), each the 21 points taller, and the
// buttons laid out again inside. Only where the bar is as it is measured to
// be -- a single view under the bar holding every button, lying along the
// bar's top and short of its foot -- and nothing otherwise: an unexpected
// shape is left as UIKit laid it out. Answers how much taller, and the
// capsule as it was and is for the log.
static void tabGrowTo(UIView* v, CGFloat button_height, CGFloat capsule_height, CGFloat by, int depth) {
    if (depth > 6) return;
    for (UIView* sub in v.subviews) {
        const CGFloat h = sub.frame.size.height;
        if ([sub isKindOfClass:[UIControl class]]) {
            if (fabs(h - button_height) < 0.5) {
                CGRect f = sub.frame;
                f.size.height += by;
                sub.frame = f;
                [sub setNeedsLayout];
            }
            continue;
        }
        if (fabs(h - button_height) < 0.5 || fabs(h - capsule_height) < 0.5) {
            CGRect f = sub.frame;
            f.size.height += by;
            sub.frame = f;
        } else if (fabs(h - (capsule_height + by)) >= 0.5) {
            continue;  // neither the capsule's height nor a button's: not this side's
        }
        tabGrowTo(sub, button_height, capsule_height, by, depth + 1);
    }
}

static CGFloat tabCapsuleToTheFoot(UITabBar* bar, NSArray* holders, NSArray* groups, CGRect* was, CGRect* now) {
    UIView* capsule = nil;
    for (UIView* holder in holders) {
        UIView* top = holder;
        while (top && top.superview != bar) top = top.superview;
        if (!top || (capsule && capsule != top)) return 0;
        capsule = top;
    }
    if (!capsule || !groups.count || ![groups[0] count]) return 0;
    const CGRect frame = capsule.frame;
    const CGFloat by = bar.bounds.size.height - CGRectGetMaxY(frame);
    if (by < 0.5 || CGRectGetMinY(frame) < -0.5 || CGRectGetMinY(frame) > 0.5) return 0;
    const CGFloat button_height = ((UIView*)groups[0][0]).frame.size.height;
    if (button_height <= 0) return 0;
    if (was) *was = frame;
    capsule.frame = CGRectMake(frame.origin.x, frame.origin.y, frame.size.width, frame.size.height + by);
    tabGrowTo(capsule, button_height, frame.size.height, by, 0);
    for (NSArray* group in groups)
        for (UIView* button in group) [button layoutIfNeeded];
    if (now) *now = capsule.frame;
    return by;
}

// The buttons a tab bar shows its items with -- each control under it with a
// picture among its own subviews -- grouped by the view that holds them: the
// floating bar holds one copy of its buttons for the chosen item's look and
// one for the rest.
static void tabSlotsIn(UIView* v, NSMutableArray* holders, NSMutableArray* groups) {
    for (UIView* s in v.subviews) {
        if (![s isKindOfClass:[UIControl class]]) {
            tabSlotsIn(s, holders, groups);
            continue;
        }
        bool pictured = false;
        for (UIView* inner in s.subviews)
            if (!inner.hidden && [inner isKindOfClass:[UIImageView class]] && ((UIImageView*)inner).image) pictured = true;
        if (!pictured) continue;
        NSUInteger at = [holders indexOfObjectIdenticalTo:v];
        if (at == NSNotFound) {
            [holders addObject:v];
            [groups addObject:[NSMutableArray array]];
            at = holders.count - 1;
        }
        [groups[at] addObject:s];
    }
}

// `picture` drawn at `factor` of its size, at its own scale, on a clear canvas
// as wide as it and `shift` points taller above and below, the picture
// `shift` points below the canvas's middle (above it where `shift` is less
// than nought), with its rendering mode, its alignment insets (drawn down
// with it, and not counting the clear rows, so that the canvas is placed as
// a whole) and its turn for a right-to-left layout. A picture that is
// resizable is left as it is, and one that needs neither is itself.
static UIImage* tabPictureDrawnAt(UIImage* picture, CGFloat factor, CGFloat shift) {
    if (!picture || factor <= 0) return picture;
    if (factor > 0.995 && fabs(shift) < 0.5) return picture;
    if (!UIEdgeInsetsEqualToEdgeInsets(picture.capInsets, UIEdgeInsetsZero)) return picture;
    factor = std::min<CGFloat>(factor, 1);
    const CGFloat scale = picture.scale > 0 ? picture.scale : 1;
    const CGSize to = CGSizeMake(std::floor(picture.size.width * factor * scale) / scale,
                                 std::floor(picture.size.height * factor * scale) / scale);
    const CGFloat pad = std::round(fabs(shift) * scale) / scale;
    if (to.width <= 0 || to.height <= 0) return picture;
    const CGSize canvas = CGSizeMake(to.width, to.height + 2 * pad);
    const CGFloat at = shift > 0 ? 2 * pad : 0;
    UIGraphicsImageRendererFormat* format = [UIGraphicsImageRendererFormat preferredFormat];
    format.scale = scale;
    format.opaque = NO;
    UIGraphicsImageRenderer* renderer = [[[UIGraphicsImageRenderer alloc] initWithSize:canvas format:format] autorelease];
    UIImage* drawn = [renderer imageWithActions:^(UIGraphicsImageRendererContext*) {
        [picture drawInRect:CGRectMake(0, at, to.width, to.height)];
    }];
    const UIEdgeInsets a = picture.alignmentRectInsets;
    if (!UIEdgeInsetsEqualToEdgeInsets(a, UIEdgeInsetsZero))
        drawn = [drawn imageWithAlignmentRectInsets:UIEdgeInsetsMake(a.top * factor, a.left * factor,
                                                                     a.bottom * factor, a.right * factor)];
    drawn = [drawn imageWithRenderingMode:picture.renderingMode];
    if (picture.flipsForRightToLeftLayoutDirection) drawn = [drawn imageFlippedForRightToLeftLayoutDirection];
    return drawn;
}

static NSString* tabRect(CGRect r) {
    if (CGRectIsNull(r)) return @"none";
    return [NSString stringWithFormat:@"%.1f,%.1f %.1fx%.1f", r.origin.x, r.origin.y, r.size.width, r.size.height];
}

// One item as a pass found it, for the log.
static NSString* tabSaid(UITabBarItem* item, const TabSlot& s, CGFloat offset) {
    return [NSString stringWithFormat:@"'%@' button %@, picture %@, title %@ %@ (%.1f tall unsqueezed), offset %.1f",
                                      item.title ?: @"", tabRect(s.button), tabRect(s.picture), s.title_class ?: @"",
                                      tabRect(s.title), s.title_height, offset];
}

// The guest's items in `bar`, each laid out where it is seen. See above.
//
// An item UIKit could not fit is laid out again in two steps, each read back
// from UIKit's next layout. First its picture is only drawn to the block's
// size: on iOS 27.3 UIKit stacks the picture and the title itself, in the
// middle of the button, and the title gets the height the picture leaves it,
// so a picture of the right size is all it takes -- and a taller canvas would
// squeeze the title again. Where that is not enough (Mac Catalyst 26.7 puts
// the picture's middle 20 points below the button's top whatever its size,
// and the title on the button's foot), the picture is moved on its canvas
// and the title by its offset to the block's places, the canvas no taller
// than the button.
static void fitGuestTabPictures(UITabBar* bar) {
    static thread_local bool fitting = false;
    if (fitting || !aGuestsTabBar(bar)) return;
    NSArray<UITabBarItem*>* items = bar.items;
    if (!items.count) return;
    fitting = true;
    static const bool watch = getenv("IOS32_BARWATCH") != nullptr;
    // A few bars a session, in the log by default.
    static uint64_t said_session = 0;
    static int said = 0;
    if (said_session != bridgeGeneration()) {
        said_session = bridgeGeneration();
        said = 0;
    }
    const CGSize size = bar.bounds.size;
    const bool rtl = bar.effectiveUserInterfaceLayoutDirection == UIUserInterfaceLayoutDirectionRightToLeft;
    // A copy of the buttons is the items', one each, in the order they stand
    // along the bar.
    std::vector<std::vector<TabSlot>> slots;
    NSMutableArray* holders = [NSMutableArray array];
    NSMutableArray* groups = [NSMutableArray array];
    auto measure = [&] {
        [holders removeAllObjects];
        [groups removeAllObjects];
        tabSlotsIn(bar, holders, groups);
        slots.assign(items.count, {});
        for (NSMutableArray* group in groups) {
            if (group.count != items.count) continue;
            [group sortUsingComparator:^NSComparisonResult(UIView* one, UIView* other) {
                const CGFloat x = [one convertRect:one.bounds toView:bar].origin.x;
                const CGFloat y = [other convertRect:other.bounds toView:bar].origin.x;
                if (x == y) return NSOrderedSame;
                return (x < y) != rtl ? NSOrderedAscending : NSOrderedDescending;
            }];
            for (NSUInteger i = 0; i < group.count; ++i) {
                const TabSlot s = tabSlotIn(group[i], bar);
                if (s.measured) slots[i].push_back(s);
            }
        }
    };
    measure();
    // Whether an item is seen whole and clear of its title, the title as tall
    // as it would be, and -- where this side laid it out -- right under it.
    auto seenOf = [&](const TabSlot& s, CGFloat shift) {
        const CGFloat height = s.picture.size.height - 2 * fabs(shift);
        return CGRectMake(s.picture.origin.x, CGRectGetMidY(s.picture) + shift - height / 2, s.picture.size.width,
                          height);
    };
    auto roomOf = [&](NSUInteger i) {
        const TabSlot& s = slots[i].front();
        CGRect room = s.room;
        for (const TabSlot& other : slots[i]) room = CGRectIntersection(room, other.room);
        if (CGRectIsNull(room) || CGRectIsEmpty(room)) return CGRectNull;
        return CGRectIntersection(room, CGRectMake(CGRectGetMinX(room), CGRectGetMinY(s.button), room.size.width,
                                                   s.button.size.height));
    };
    auto fitsIn = [&](const TabSlot& s, CGRect room, CGFloat shift, bool tight) {
        if (CGRectIsNull(room)) return true;
        const CGRect seen = seenOf(s, shift);
        const CGRect inside = CGRectInset(room, -0.5, -0.5);
        if (!CGRectContainsRect(inside, seen)) return false;
        if (CGRectIsNull(s.title) || s.title_height <= 0) return true;
        const CGRect title = CGRectMake(s.title.origin.x, s.title.origin.y, s.title.size.width, s.title_height);
        const CGRect both = CGRectIntersection(seen, title);
        const bool clear = CGRectIsNull(both) || both.size.width * both.size.height < 0.5;
        const bool under = !tight || CGRectGetMinY(title) - CGRectGetMaxY(seen) <= 3;
        return CGRectContainsRect(inside, title) && s.title.size.height >= s.title_height - 0.5 && clear && under;
    };
    // The capsule: given the bar's height where an item does not fit and its
    // button leaves its picture, over its title, less than its own height and
    // less than 25 points (the size of UIKit's own stacked tab pictures) --
    // a bar shorter than UIKit's -- and from then on for this size of bar. A
    // phone's own 83-point bar is left its capsule.
    NSMutableArray* lines = [NSMutableArray array];
    NSValue* grown_for = objc_getAssociatedObject(bar, &g_tab_capsule);
    bool grow = grown_for && CGSizeEqualToSize(grown_for.CGSizeValue, size);
    if (!grow) {
        for (NSUInteger i = 0; i < items.count && !grow; ++i) {
            if (slots[i].empty()) continue;
            UITabBarItem* item = items[i];
            NSDictionary* had = objc_getAssociatedObject(item, &g_tab_layout);
            const bool drawn = had && had[@"shown"] == item.image;
            const CGFloat shift = drawn ? [had[@"drawnShift"] doubleValue] : 0;
            const TabSlot& s = slots[i].front();
            const CGRect room = roomOf(i);
            if (CGRectIsNull(room) || fitsIn(s, room, shift, false)) continue;
            UIImage* own = drawn ? had[@"image"] : item.image;
            UIImage* own_selected = drawn ? had[@"selected"] : item.selectedImage;
            UIImage* tallest = own_selected && own_selected.size.height > own.size.height ? own_selected : own;
            const bool titled = !CGRectIsNull(s.title) && s.title_height > 0;
            const TabBlock fits_in = tabBlockIn(CGRectGetMinY(room), room.size.height, titled ? s.title_height : 0,
                                                tallest.size.width, tallest.size.height, s.button.size.width, 1);
            if (fits_in.picture_height < std::min<CGFloat>(tallest.size.height, 25) - 0.5) grow = true;
        }
    }
    if (grow) {
        CGRect was = CGRectNull, now = CGRectNull;
        if (const CGFloat by = tabCapsuleToTheFoot(bar, holders, groups, &was, &now)) {
            if (!grown_for)
                [lines addObject:[NSString stringWithFormat:@"capsule %@ given the bar's foot, %@ (%.1f taller)",
                                                            tabRect(was), tabRect(now), by]];
            objc_setAssociatedObject(bar, &g_tab_capsule, [NSValue valueWithCGSize:size],
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            measure();
        }
    }
    bool settled = true, laid = grow;
    for (NSUInteger i = 0; i < items.count; ++i) {
        if (slots[i].empty()) continue;
        UITabBarItem* item = items[i];
        NSMutableDictionary* had = objc_getAssociatedObject(item, &g_tab_layout);
        if (had) laid = true;
        UIImage* const image = item.image;
        UIImage* const selected = item.selectedImage;
        const UIOffset offset = item.titlePositionAdjustment;
        // What of the item is still as this side left it: its pictures, its
        // title offset. What the guest has given it since is its own.
        const bool pictures_ours = had && had[@"shown"] == image && had[@"shownSelected"] == selected;
        const bool offset_ours = had && fabs([had[@"offset"] doubleValue] - offset.vertical) < 0.01;
        const bool ours = pictures_ours && offset_ours;
        if (had && (pictures_ours || offset_ours) &&
            (fabs([had[@"width"] doubleValue] - size.width) >= 0.5 ||
             fabs([had[@"height"] doubleValue] - size.height) >= 0.5)) {
            // Another size of bar: the item's own pictures and title offset go
            // back, to be laid out in it on the next pass.
            [[had retain] autorelease];
            objc_setAssociatedObject(item, &g_tab_layout, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            if (pictures_ours) {
                item.image = had[@"image"];
                if (had[@"selected"]) item.selectedImage = had[@"selected"];
            }
            if (offset_ours)
                item.titlePositionAdjustment = UIOffsetMake(offset.horizontal, [had[@"ownOffset"] doubleValue]);
            settled = false;
            continue;
        }
        // The pictures the item was given; what this side drew of them is
        // `drawnShift` points off the middle of its canvas.
        UIImage* const own = pictures_ours ? had[@"image"] : image;
        UIImage* const own_selected = pictures_ours ? had[@"selected"] : (selected == image ? nil : selected);
        const bool follows = pictures_ours ? [had[@"selectedFollows"] boolValue] : selected == image;
        const TabSlot& s = slots[i].front();
        const CGRect room = roomOf(i);
        if (CGRectIsNull(room) || CGRectIsEmpty(room)) continue;
        const CGFloat shift = pictures_ours ? [had[@"drawnShift"] doubleValue] : 0;
        const bool titled = !CGRectIsNull(s.title) && s.title_height > 0;
        // UIKit's own layout is seen whole -- and in a capsule this side made
        // taller, with the title right under the picture.
        if (!ours && fitsIn(s, room, shift, grow)) continue;
        const CGFloat cy = CGRectGetMidY(s.picture);
        const bool inline_title = titled && CGRectGetMinY(s.title) < cy && CGRectGetMaxY(s.title) > cy;
        // The block is made for the taller of the item's pictures, and each
        // is drawn to fit it.
        UIImage* const tallest = own_selected && own_selected.size.height > own.size.height ? own_selected : own;
        const CGFloat across = std::min(2 * std::min(CGRectGetMidX(s.picture) - CGRectGetMinX(room),
                                                     CGRectGetMaxX(room) - CGRectGetMidX(s.picture)),
                                        s.button.size.width);
        TabBlock want;
        if (!inline_title)
            want = tabBlockIn(CGRectGetMinY(room), room.size.height, titled ? s.title_height : 0,
                              tallest.size.width, tallest.size.height, across, 1);
        const int stage = ours ? [had[@"stage"] intValue] : 0;
        if (ours) {
            if (fitsIn(s, room, shift, !inline_title)) continue;
            if ([had[@"passes"] intValue] >= 4) {
                if (![had[@"leftAsItIs"] boolValue]) {
                    had[@"leftAsItIs"] = @YES;
                    [lines addObject:[tabSaid(item, s, offset.vertical) stringByAppendingString:@" -> left as it is "
                                                                                                @"after four passes"]];
                }
                continue;
            }
        }
        settled = false;
        // What it is to be. Step one: the picture drawn to the block's size,
        // where UIKit puts it. Step two on: moved on its canvas to the block's
        // place (the canvas no taller than the room), the title to its foot.
        CGFloat factor = 1, factor_selected = 1, move = 0, title_by = 0;
        auto fitted = [&](UIImage* p) -> CGFloat {
            if (!p || p.size.height <= 0 || p.size.width <= 0) return 1;
            return std::min<CGFloat>(1, std::min(want.picture_height / p.size.height, across / p.size.width));
        };
        if (want.picture_height > 0) {
            factor = fitted(own);
            factor_selected = fitted(own_selected);
            if (stage >= 1) {
                const CGFloat scale = own.scale > 0 ? own.scale : 1;
                const CGFloat most = std::max<CGFloat>(0, (room.size.height - want.picture_height) / 2);
                move = want.picture_top + want.picture_height / 2 - CGRectGetMidY(s.picture);
                move = std::round(std::max(-most, std::min(most, move)) * scale) / scale;
                if (titled) title_by = want.title_top - CGRectGetMinY(s.title);
            }
        } else {
            factor = std::min(tabSlotFactorFor(s, own), own_selected ? tabSlotFactorFor(s, own_selected) : 1);
            factor_selected = factor;
        }
        UIImage* const drawn = tabPictureDrawnAt(own, factor, move);
        UIImage* const drawn_selected = follows ? nil : tabPictureDrawnAt(own_selected, factor_selected, move);
        NSMutableDictionary* now = [NSMutableDictionary dictionary];
        if (own) now[@"image"] = own;
        if (own_selected) now[@"selected"] = own_selected;
        now[@"selectedFollows"] = @(follows);
        now[@"ownOffset"] = offset_ours ? had[@"ownOffset"] : @(offset.vertical);
        now[@"width"] = @(size.width);
        now[@"height"] = @(size.height);
        now[@"passes"] = @((ours ? [had[@"passes"] intValue] : 0) + 1);
        now[@"stage"] = @(stage + 1);
        now[@"drawnShift"] = @(drawn == own ? 0 : move);
        if (item.image != drawn) item.image = drawn;
        if (!follows && drawn_selected && item.selectedImage != drawn_selected) item.selectedImage = drawn_selected;
        if (fabs(title_by) >= 0.25)
            item.titlePositionAdjustment = UIOffsetMake(offset.horizontal, offset.vertical + title_by);
        // What the item answers now, which is what a later pass compares.
        if (UIImage* shown = item.image) now[@"shown"] = shown;
        if (UIImage* shown = item.selectedImage) now[@"shownSelected"] = shown;
        now[@"offset"] = @(item.titlePositionAdjustment.vertical);
        objc_setAssociatedObject(item, &g_tab_layout, now, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [lines addObject:[tabSaid(item, s, offset.vertical)
                             stringByAppendingFormat:@" -> step %d: picture %.1f tall, %.1f off its canvas's middle, "
                                                     @"title by %.1f",
                                                     stage + 1, own.size.height * std::min<CGFloat>(factor, 1), move,
                                                     title_by]];
    }
    NSValue* said_for = objc_getAssociatedObject(bar, &g_tab_settled);
    if (settled && laid && !(said_for && CGSizeEqualToSize(said_for.CGSizeValue, size))) {
        // Laid out as it is to stay: said once a size of bar, item by item.
        objc_setAssociatedObject(bar, &g_tab_settled, [NSValue valueWithCGSize:size],
                                 OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        for (NSUInteger i = 0; i < items.count; ++i)
            if (!slots[i].empty())
                [lines addObject:[tabSaid(items[i], slots[i].front(), items[i].titlePositionAdjustment.vertical)
                                     stringByAppendingString:@" -> as it stays"]];
    } else if (!settled) {
        objc_setAssociatedObject(bar, &g_tab_settled, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (lines.count && (watch || said < 8)) {
        ++said;
        NSLog(@"ios32: a guest's tab bar %.0fx%.0f%@: %@", size.width, size.height,
              settled ? @"" : @" (laid out again)", [lines componentsJoinedByString:@"; "]);
    }
    fitting = false;
}

// IOS32_ERA_UIKIT=0: none of the above, and the guest is handed UIKit's own
// fixed coordinate space. Read once a process.
static bool eraUIKitWanted(void) {
    static const bool on = [] {
        const char* v = getenv("IOS32_ERA_UIKIT");
        return !(v && strcmp(v, "0") == 0);
    }();
    return on;
}

// Has the launcher do what UIKit did as the guest set its device's orientation, or, for
// -1, asked to be turned to where the device is. True where it did, or will: UIKit's work
// for it was the main thread's.
static bool theGuestSetsItsDevice(int device) {
    if (!g_device_set_hook) return false;
    if ([NSThread isMainThread]) return g_device_set_hook(device);
    dispatch_async(dispatch_get_main_queue(), ^{ g_device_set_hook(device); });
    return true;
}

// -[UIDevice orientation] cannot be set by what is public, and an app that wanted to be
// turned set it by its key: UIKit took it for the device's own report and turned the app
// inside the call. Today's turns nothing for it.
static void installTheDevicesOrientation(void) {
    Class const device = [UIDevice class], controller = object_getClass([UIViewController class]);
    SEL const sets = @selector(setValue:forKey:), asks = @selector(attemptRotationToDeviceOrientation);
    IMP const by_key = uikitsOwn(device, sets), asked = uikitsOwn(controller, asks);
    if (by_key) {
        putInPlace(device, sets, imp_implementationWithBlock(^(id self, id value, NSString* key) {
            if ([key isEqual:@"orientation"] && [value respondsToSelector:@selector(intValue)]) {
                const int to = [value intValue];
                if (to >= 0 && to <= 6 && theGuestSetsItsDevice(to)) return;
            }
            ((void (*)(id, SEL, id, NSString*))by_key)(self, sets, value, key);
        }));
    }
    if (asked) {
        putInPlace(controller, asks, imp_implementationWithBlock(^(id self) {
            if (!theGuestSetsItsDevice(-1)) ((void (*)(id, SEL))asked)(self, asks);
        }));
    }
}

// The page of a guest's navigation controller begins where its bar ends: see
// insetForABar. Each way a controller is made is a method of its own to UIKit, and none
// comes by another. One of UIKit's making, for a page of the system's, is not the guest's:
// it is neither held by the guest nor read from its nib.
static void installThePlaceOfABarsPage(void) {
#if TARGET_OS_IPHONE
    learnWhereABarStands();
    if (g_bars_top <= 0) return;
    Class const stack = [UINavigationController class];
    const auto its = [](id made) {
        if (!made || !ofTheClassOrTheGuests(made, [UINavigationController class])) return;
        if (t_guest_makes == 0 && !theGuestHolds(made)) return;
        UINavigationController* const nav = (UINavigationController*)made;
        giveTheBarItsInset(nav, nav.navigationBarHidden, false);
    };
    for (SEL const make : {@selector(initWithRootViewController:), @selector(initWithCoder:)}) {
        IMP const uikits = uikitsOwn(stack, make);
        if (!uikits) continue;
        putInPlace(stack, make, imp_implementationWithBlock(^id(id self, id of) {
            id const made = ((id (*)(id, SEL, id))uikits)(self, make, of);
            its(made);
            return made;
        }));
    }
    SEL const by_classes = @selector(initWithNavigationBarClass:toolbarClass:);
    SEL const by_name = @selector(initWithNibName:bundle:);
    if (IMP const uikits = uikitsOwn(stack, by_classes)) {
        putInPlace(stack, by_classes, imp_implementationWithBlock(^id(id self, Class bar, Class tools) {
            id const made = ((id (*)(id, SEL, Class, Class))uikits)(self, by_classes, bar, tools);
            its(made);
            return made;
        }));
    }
    if (IMP const uikits = uikitsOwn(stack, by_name)) {
        putInPlace(stack, by_name, imp_implementationWithBlock(^id(id self, NSString* name, NSBundle* bundle) {
            id const made = ((id (*)(id, SEL, NSString*, NSBundle*))uikits)(self, by_name, name, bundle);
            its(made);
            return made;
        }));
    }
    // The one -setNavigationBarHidden: comes by.
    SEL const hide = @selector(setNavigationBarHidden:animated:);
    if (IMP const uikits = uikitsOwn(stack, hide)) {
        putInPlace(stack, hide, imp_implementationWithBlock(^(UINavigationController* self, BOOL hidden, BOOL animated) {
            if (hasItsBarsInsetNoted(self))
                giveTheBarItsInset(self, hidden, g_bridge && !g_bridge->guestHidesTheStatusBar());
            ((void (*)(id, SEL, BOOL, BOOL))uikits)(self, hide, hidden, animated);
        }));
    }
#endif
}

// What a guest's controller is handed of the scene's safe area changes after it was taken
// back. UIKit asks a controller about the status bar once its view is in the window, and
// hands one that hides it no inset at the top any more, or one that shows it the inset it
// had not: a bar then stood 62 points down its page, or a page's first row did, for as
// long as nobody took it back again. UIKit tells the controller, and that is when it is
// measured afresh: a presented one's by the bridge, as it was at first
// (keepControllerOutOfTheSafeArea), any other's by the launcher
// (GuestTransition.takeBackTheSafeArea).
//
// One that is presented may be told before its view is in the window, and not again when
// it is. So it is looked at as it appears too, which UIKit says of a view that is in its
// window and has its insets.
static void installTheWatchOnTheSafeArea(void) {
#if TARGET_OS_IPHONE
    SEL const told = @selector(viewSafeAreaInsetsDidChange), appears = @selector(viewIsAppearing:);
    for (Class const kind : {[UINavigationController class], [UITabBarController class], [UIViewController class]}) {
        if (IMP const uikits = uikitsOwn(kind, told)) {
            putInPlace(kind, told, imp_implementationWithBlock(^(UIViewController* self) {
                ((void (*)(id, SEL))uikits)(self, told);
                if (g_bridge) g_bridge->measureTheSafeAreaAfresh((void*)self);
            }));
        }
        if (IMP const uikits = uikitsOwn(kind, appears)) {
            putInPlace(kind, appears, imp_implementationWithBlock(^(UIViewController* self, BOOL animated) {
                ((void (*)(id, SEL, BOOL))uikits)(self, appears, animated);
                if (g_bridge) g_bridge->measureTheSafeAreaAfresh((void*)self);
            }));
        }
    }
#endif
}

// A search bar that a search screen of the guest's has taken: what the app gives it as its
// delegate goes to the search screen, which is UIKit's and passes on what it hears, and text
// put into it is looked for as typed text is. See standins_search_display.mm.
static void installTheSearchBarsDelegate(void) {
    Class const bar = [UISearchBar class];
    SEL const read = @selector(delegate), set = @selector(setDelegate:), text = @selector(setText:);
    IMP const reads = uikitsOwn(bar, read), sets = uikitsOwn(bar, set), texts = uikitsOwn(bar, text);
    if (!reads || !sets || !texts) return;
    putInPlace(bar, read, imp_implementationWithBlock(^id(UISearchBar* self) {
        Ios32SearchDisplay* const search = Ios32SearchOfABar(self);
        return search ? [search ios32BarsDelegate] : ((id (*)(id, SEL))reads)(self, read);
    }));
    putInPlace(bar, set, imp_implementationWithBlock(^(UISearchBar* self, id delegate) {
        Ios32SearchDisplay* const search = Ios32SearchOfABar(self);
        if (search && delegate != search) [search setIos32BarsDelegate:delegate];
        else ((void (*)(id, SEL, id))sets)(self, set, delegate);
    }));
    putInPlace(bar, text, imp_implementationWithBlock(^(UISearchBar* self, NSString* now) {
        ((void (*)(id, SEL, id))texts)(self, text, now);
        [Ios32SearchOfABar(self) ios32TextIs:self.text];
    }));
}

// UIKit puts what is added to a search bar, or into it at an index, into the bar's plain view.
// iOS 9's did so with what goes above or below another, to the front or to the back, too
// (tools/devprobe, fw.searchbar.insert.*); today's drops the first and ignores the second.
static void installTheSearchBarsParts(void) {
    Class const bar = [UISearchBar class];
    for (SEL sel : {@selector(insertSubview:belowSubview:), @selector(insertSubview:aboveSubview:)}) {
        IMP const own = uikitsOwn(bar, sel);
        if (!own) continue;
        putInPlace(bar, sel, imp_implementationWithBlock(^(UISearchBar* self, UIView* view, UIView* beside) {
            UIView* const inside = Ios32InsideOfASearchBar(self);
            UIView* there = beside;
            while (there && there.superview != inside) there = there.superview;
            if (inside && there) ((void (*)(id, SEL, id, id))objc_msgSend)(inside, sel, view, there);
            else ((void (*)(id, SEL, id, id))own)(self, sel, view, beside);
        }));
    }
    for (SEL sel : {@selector(bringSubviewToFront:), @selector(sendSubviewToBack:)}) {
        IMP const own = uikitsOwn(bar, sel);
        if (!own) continue;
        putInPlace(bar, sel, imp_implementationWithBlock(^(UISearchBar* self, UIView* view) {
            UIView* const inside = Ios32InsideOfASearchBar(self);
            UIView* there = view;
            while (there && there.superview != inside) there = there.superview;
            if (inside && there) ((void (*)(id, SEL, id))objc_msgSend)(inside, sel, there);
            else ((void (*)(id, SEL, id))own)(self, sel, view);
        }));
    }
    SEL const lay = @selector(layoutSubviews);
    IMP const lays = uikitsOwn(bar, lay);
    if (!lays) return;
    putInPlace(bar, lay, imp_implementationWithBlock(^(UISearchBar* self) {
        UIView* const inside = Ios32InsideOfASearchBar(self);
        NSArray* const was = inside.subviews;
        ((void (*)(id, SEL))lays)(self, lay);
        Ios32KeepUnderTheParts(inside, was);
    }));
}

// What an app puts into a bar goes where it was told that place is, and stays there: see
// Ios32PutsIntoABar. In UIKit's own methods and not at the app's send, as an app that kept its
// picture at the back exchanged them for its own, and sends UIKit's under a name of its own.
static void installTheBarsParts(Class bar) {
    static thread_local bool within = false;
    // A view of the app's, or an item it was told of that is in no such place.
    auto apps = [](UIView* self, UIView* view) {
        if (within || !NSThread.isMainThread || !view || [view isKindOfClass:Ios32BarGround.class]) return false;
        if (objc_getAssociatedObject(view, &kIos32ToldOfInABar)) return view.superview != self;
        return ios32SlotOf(view) || (theGuestHolds(view) && !uikitPrivateView((const void*)view));
    };
    struct Within {
        Within() { within = true; }
        ~Within() { within = false; }
    };
    for (SEL sel : {@selector(addSubview:), @selector(bringSubviewToFront:), @selector(sendSubviewToBack:)}) {
        IMP const own = uikitsOwn(bar, sel);
        putInPlace(bar, sel, imp_implementationWithBlock(^(UIView* self, UIView* view) {
            const bool ours = apps(self, view);
            std::optional<Within> inside;
            if (ours) inside.emplace();
            if (ours) Ios32PutsIntoABar(self, sel, view, nullptr, nullptr);
            ((void (*)(id, SEL, id))own)(self, sel, view);
            if (ours) Ios32SettleABar(self);
        }));
    }
    for (SEL sel : {@selector(insertSubview:belowSubview:), @selector(insertSubview:aboveSubview:)}) {
        IMP const own = uikitsOwn(bar, sel);
        putInPlace(bar, sel, imp_implementationWithBlock(^(UIView* self, UIView* view, UIView* beside) {
            const bool ours = apps(self, view);
            std::optional<Within> inside;
            if (ours) inside.emplace();
            if (ours) Ios32PutsIntoABar(self, sel, view, &beside, nullptr);
            ((void (*)(id, SEL, id, id))own)(self, sel, view, beside);
            if (ours) Ios32SettleABar(self);
        }));
    }
    SEL const at = @selector(insertSubview:atIndex:), lay = @selector(layoutSubviews);
    IMP const inserts = uikitsOwn(bar, at), lays = uikitsOwn(bar, lay);
    putInPlace(bar, at, imp_implementationWithBlock(^(UIView* self, UIView* view, NSInteger index) {
        const bool ours = apps(self, view);
        std::optional<Within> inside;
        if (ours) inside.emplace();
        if (ours) Ios32PutsIntoABar(self, at, view, nullptr, &index);
        ((void (*)(id, SEL, id, NSInteger))inserts)(self, at, view, index);
        if (ours) Ios32SettleABar(self);
    }));
    putInPlace(bar, lay, imp_implementationWithBlock(^(UIView* self) {
        ((void (*)(id, SEL))lays)(self, lay);
        Ios32SettleABar(self);
    }));
    SEL const hit = @selector(hitTest:withEvent:);
    IMP const hits = uikitsOwn(bar, hit);
    putInPlace(bar, hit, imp_implementationWithBlock(^UIView*(UIView* self, CGPoint point, UIEvent* event) {
        UIView* const uikits = ((UIView* (*)(id, SEL, CGPoint, id))hits)(self, hit, point, event);
        return Ios32TouchedUnderTheItems(self, uikits, point, event) ?: uikits;
    }));
}

// A bar with the page it is on that an app made ready and put into a window later. The launcher looks at the
// bars in the windows as one is made or dressed (ObjCBridge::settleGuestChrome), and that one was in none.
static void installTheLookOfALaterBar(void) {
    SEL const moved = @selector(didMoveToWindow);
    for (Class bar : {[UINavigationBar class], [UIToolbar class], [UITabBar class], [UISearchBar class]}) {
        IMP const own = uikitsOwn(bar, moved);
        putInPlace(bar, moved, imp_implementationWithBlock(^(UIView* self) {
            ((void (*)(id, SEL))own)(self, moved);
            ObjCBridge* const b = [NSThread isMainThread] ? g_bridge : nullptr;
            if (!b) return;
            const auto& windows = b->guestWindows();
            if (std::find(windows.begin(), windows.end(), (void*)self.window) != windows.end()) b->settleGuestBarsSoon();
        }));
    }
}

// The app's page controls have the dots it knew: see Ios32SettleTheDots.
static void installTheErasDots(void) {
    Class const pages = [UIPageControl class];
    auto apps = [](UIPageControl* control) {
        return ios32DotsOf(control) || (ofTheClassOrTheGuests(control, [UIPageControl class]) && madeForTheGuest(control));
    };
    for (SEL sel : {@selector(setNumberOfPages:), @selector(setCurrentPage:)}) {
        IMP const own = uikitsOwn(pages, sel);
        putInPlace(pages, sel, imp_implementationWithBlock(^(UIPageControl* self, NSInteger now) {
            ((void (*)(id, SEL, NSInteger))own)(self, sel, now);
            if (apps(self)) Ios32SettleTheDots(self, false);
        }));
    }
    for (SEL sel : {@selector(setPageIndicatorTintColor:), @selector(setCurrentPageIndicatorTintColor:)}) {
        IMP const own = uikitsOwn(pages, sel);
        putInPlace(pages, sel, imp_implementationWithBlock(^(UIPageControl* self, UIColor* now) {
            ((void (*)(id, SEL, id))own)(self, sel, now);
            if (apps(self)) Ios32SettleTheDots(self, true);
        }));
    }
    SEL const coded = @selector(initWithCoder:), lay = @selector(layoutSubviews), send = @selector(sendAction:to:forEvent:);
    IMP const codes = uikitsOwn(pages, coded), lays = uikitsOwn(pages, lay), sends = uikitsOwn(pages, send);
    putInPlace(pages, coded, imp_implementationWithBlock(^id(id self, NSCoder* coder) {
        UIPageControl* const made = ((id (*)(id, SEL, id))codes)(self, coded, coder);
        if (made && apps(made)) Ios32SettleTheDots(made, false);
        return made;
    }));
    putInPlace(pages, lay, imp_implementationWithBlock(^(UIPageControl* self) {
        ((void (*)(id, SEL))lays)(self, lay);
        Ios32LayTheDotsOut(self);
    }));
    // A page chosen by a touch, which UIKit sets by no call of the control's: before the app is told.
    putInPlace(pages, send, imp_implementationWithBlock(^(UIPageControl* self, SEL action, id target, UIEvent* event) {
        if (ios32DotsOf(self)) Ios32SettleTheDots(self, false);
        ((void (*)(id, SEL, SEL, id, id))sends)(self, send, action, target, event);
    }));
}

// The words of a segmented control stand in the middle of their segments as UIKit's own
// -layoutSubviews of it returns, for an app of before iOS 7. Today's lays the segments out there
// and the word of each in that segment's own layout, which comes later: a control that puts labels
// of its own over the words, and reads in between where they are, had each half a segment too far
// to the left. iOS 9 is no better (tools/devprobe's fw_segment_words), and is not followed in it:
// the app was drawn on a phone where its labels were where the words had been.
//
// And its colours are what the app gave it (Ios32ColourTheSegments).
static void installTheErasSegments(void) {
    Class const segments = [UISegmentedControl class];
    auto const apps = ^bool(UISegmentedControl* control) {
        return ofTheClassOrTheGuests(control, [UISegmentedControl class]) && madeForTheGuest(control);
    };
    SEL const lay = @selector(layoutSubviews);
    IMP const lays = uikitsOwn(segments, lay);
    putInPlace(segments, lay, imp_implementationWithBlock(^(UISegmentedControl* self) {
        const bool its = apps(self);
        if (its) Ios32ColourTheSegments(self);
        ((void (*)(id, SEL))lays)(self, lay);
        if (!(guestLinkedSdkTold() < 7.0) || !its) return;
        // A segment that is next in the pass this one belongs to waits for no layout any more,
        // and has had none.
        for (UIView* one in ios32PartsOfSegments(self)) {
            [one setNeedsLayout];
            [one layoutIfNeeded];
        }
    }));
    SEL const changed = @selector(tintColorDidChange);
    IMP const changes = uikitsOwn(segments, changed);
    putInPlace(segments, changed, imp_implementationWithBlock(^(UISegmentedControl* self) {
        ((void (*)(id, SEL))changes)(self, changed);
        if (apps(self)) Ios32ColourTheSegments(self);
    }));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    SEL const style = @selector(setSegmentedControlStyle:), styled = @selector(segmentedControlStyle);
#pragma clang diagnostic pop
    IMP const styles = uikitsOwn(segments, style), says = uikitsOwn(segments, styled);
    auto const note = ^(UISegmentedControl* control, NSInteger now) {
        objc_setAssociatedObject(control, &kIos32StyleOfSegments, @(now), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        Ios32ColourTheSegments(control);
    };
    putInPlace(segments, style, imp_implementationWithBlock(^(UISegmentedControl* self, NSInteger now) {
        ((void (*)(id, SEL, NSInteger))styles)(self, style, now);
        if (guestLinkedSdkTold() < 7.0 && apps(self)) note(self, now);
    }));
    putInPlace(segments, styled, imp_implementationWithBlock(^NSInteger(UISegmentedControl* self) {
        return guestLinkedSdkTold() < 7.0 && apps(self) ? ios32StyleOfSegments(self) : ((NSInteger (*)(id, SEL))says)(self, styled);
    }));
    SEL const coded = @selector(initWithCoder:);
    IMP const codes = uikitsOwn(segments, coded);
    putInPlace(segments, coded, imp_implementationWithBlock(^id(id self, NSCoder* coder) {
        UISegmentedControl* const made = ((id (*)(id, SEL, id))codes)(self, coded, coder);
        if (made && guestLinkedSdkTold() < 7.0 && apps(made) && coder.allowsKeyedCoding)
            note(made, [coder decodeIntegerForKey:@"UISegmentedControlStyle"]);
        return made;
    }));
    // What the app is told of the ground and the words, while the control is coloured, is its own.
    SEL const ground = @selector(setBackgroundColor:), grounded = @selector(backgroundColor);
    IMP const grounds = uikitsOwn(segments, ground), lies = uikitsOwn(segments, grounded);
    g_gives_segments_a_ground = grounds;
    putInPlace(segments, ground, imp_implementationWithBlock(^(UISegmentedControl* self, UIColor* now) {
        NSMutableDictionary* const kept = ios32ColoursOfSegments(self);
        if (kept) kept[@"ground"] = now;
        if (!kept || !(guestLinkedSdkTold() < 7.0)) ((void (*)(id, SEL, id))grounds)(self, ground, now);
    }));
    putInPlace(segments, grounded, imp_implementationWithBlock(^UIColor*(UISegmentedControl* self) {
        NSMutableDictionary* const kept = g_colouring_segments ? nil : ios32ColoursOfSegments(self);
        return kept ? kept[@"ground"] : ((id (*)(id, SEL))lies)(self, grounded);
    }));
    SEL const word = @selector(setTitleTextAttributes:forState:), worded = @selector(titleTextAttributesForState:);
    IMP const writes = uikitsOwn(segments, word), reads = uikitsOwn(segments, worded);
    g_writes_words_of_segments = writes;
    putInPlace(segments, word, imp_implementationWithBlock(^(UISegmentedControl* self, NSDictionary* now, UIControlState state) {
        NSMutableDictionary* const kept = ios32ColoursOfSegments(self);
        if (kept && (state == UIControlStateNormal || state == UIControlStateSelected))
            kept[@"words"][@(state)] = now;
        else
            ((void (*)(id, SEL, id, UIControlState))writes)(self, word, now, state);
        if (!apps(self)) return;
        Ios32ColourTheSegments(self);
        if (ios32ColoursOfSegments(self)) ios32WriteTheSegmentsWords(self, guestLinkedSdkTold() < 7.0);
    }));
    putInPlace(segments, worded, imp_implementationWithBlock(^NSDictionary*(UISegmentedControl* self, UIControlState state) {
        NSMutableDictionary* const kept = g_colouring_segments ? nil : ios32ColoursOfSegments(self);
        if (!kept || (state != UIControlStateNormal && state != UIControlStateSelected))
            return ((id (*)(id, SEL, UIControlState))reads)(self, worded, state);
        return kept[@"words"][@(state)];
    }));
}

static void installTheErasButtons(void);
static void installTheErasTextSizes(void);
static void installWhatAToolbarHolds(void);
static void installTheBarsAtTheFoot(void);
void installTheViewsOfABar(void);

// The guest's window a view of its is in that has just become the first responder, where the
// keyboard would not come up for it: UIKit's of today comes for the key window alone. On an
// iPhone 5 it came for a field in any window that is shown, whichever is the key one
// (fw_keyboard_window), and an app that asks for a name in a small window of its own shows
// that window and does not make it key.
static UIWindow* windowThatWantsTheKeyboard(UIResponder* first, const std::vector<void*>& guests) {
    if (![first isKindOfClass:[UIView class]]) return nil;
    UIWindow* const w = ((UIView*)first).window;
    if (!w || w.hidden || w.isKeyWindow || std::find(guests.begin(), guests.end(), (void*)w) == guests.end())
        return nil;
    return w;
}

// Made the key one for UIKit. The guest's own word for which is stands: see guestKeyWindow.
static void installTheKeyboardInAnyWindow() {
    Class const cls = [UIResponder class];
    SEL const becomes = @selector(becomeFirstResponder);
    IMP const was = uikitsOwn(cls, becomes);
    if (!was) return;
    putInPlace(cls, becomes, imp_implementationWithBlock(^BOOL(UIResponder* self) {
        const BOOL took = ((BOOL (*)(id, SEL))was)(self, becomes);
        if (ObjCBridge* b = g_bridge; b && took && [NSThread isMainThread])
            [windowThatWantsTheKeyboard(self, b->guestWindows()) makeKeyWindow];
        return took;
    }));
}

static void installEraUIKitDefaults(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!eraUIKitWanted()) return;
        installTheDevicesOrientation();
        installTheKeyboardInAnyWindow();
        installTheSearchBarsDelegate();
        installTheSearchBarsParts();
        for (Class bar : {[UINavigationBar class], [UIToolbar class], [UITabBar class]}) installTheBarsParts(bar);
        installTheLookOfALaterBar();
        installTheErasDots();
        installTheErasSegments();
        installTheErasButtons();
        installTheErasTextSizes();

        Class const picker = objc_getClass("UIDatePicker");
        SEL const by_frame = @selector(initWithFrame:);
        SEL const by_coder = @selector(initWithCoder:);
        if (picker && [picker instancesRespondToSelector:@selector(setPreferredDatePickerStyle:)]) {
            IMP const framed = uikitsOwn(picker, by_frame), coded = uikitsOwn(picker, by_coder);
            if (framed) {
                putInPlace(picker, by_frame, imp_implementationWithBlock(^id(id self, CGRect frame) {
                    id made = ((id (*)(id, SEL, CGRect))framed)(self, by_frame, frame);
                    makeTheEraDatePicker(made, &frame, nil);
                    return made;
                }));
            }
            if (coded) {
                putInPlace(picker, by_coder, imp_implementationWithBlock(^id(id self, NSCoder* coder) {
                    id made = ((id (*)(id, SEL, NSCoder*))coded)(self, by_coder, coder);
                    makeTheEraDatePicker(made, nullptr, coder);
                    return made;
                }));
            }
        }

        Class const colour = [UIColor class];
        if (IMP const colour_coded = uikitsOwn(colour, by_coder)) {
            putInPlace(colour, by_coder, imp_implementationWithBlock(^id(id self, NSCoder* coder) {
                if (UIColor* const named = theColourANibNames(coder)) {
                    [self release];
                    return [named retain];
                }
                return ((id (*)(id, SEL, NSCoder*))colour_coded)(self, by_coder, coder);
            }));
        }

        Class const wheels = [UIPickerView class];
        SEL const lay = @selector(layoutSubviews);
        IMP const wheels_framed = uikitsOwn(wheels, by_frame), wheels_coded = uikitsOwn(wheels, by_coder),
                  wheels_laid = uikitsOwn(wheels, lay);
        if (wheels_framed && wheels_coded && wheels_laid) {
            putInPlace(wheels, by_frame, imp_implementationWithBlock(^id(id self, CGRect frame) {
                id made = ((id (*)(id, SEL, CGRect))wheels_framed)(self, by_frame, frame);
                if (made && madeForTheGuest(made)) Ios32DressAPicker(made);
                return made;
            }));
            putInPlace(wheels, by_coder, imp_implementationWithBlock(^id(id self, NSCoder* coder) {
                id made = ((id (*)(id, SEL, NSCoder*))wheels_coded)(self, by_coder, coder);
                if (made && madeForTheGuest(made)) Ios32DressAPicker(made);
                return made;
            }));
            putInPlace(wheels, lay, imp_implementationWithBlock(^(UIView* self) {
                ((void (*)(id, SEL))wheels_laid)(self, lay);
                if (Ios32IsDressed(self)) Ios32DressAPicker(self);
            }));
        }

        Class const table = [UITableView class];
        SEL const by_style = @selector(initWithFrame:style:);
        IMP const styled = uikitsOwn(table, by_style), table_coded = uikitsOwn(table, by_coder);
        if (styled) {
            putInPlace(table, by_style, imp_implementationWithBlock(^id(id self, CGRect frame, UITableViewStyle style) {
                id made = ((id (*)(id, SEL, CGRect, UITableViewStyle))styled)(self, by_style, frame, style);
                giveTheEraEstimates(made, nil);
                return made;
            }));
        }
        if (table_coded) {
            putInPlace(table, by_coder, imp_implementationWithBlock(^id(id self, NSCoder* coder) {
                id made = ((id (*)(id, SEL, NSCoder*))table_coded)(self, by_coder, coder);
                giveTheEraEstimates(made, coder);
                return made;
            }));
        }
        SEL const again = @selector(reloadData), reused = @selector(dequeueReusableCellWithIdentifier:),
                  reused_at = @selector(dequeueReusableCellWithIdentifier:forIndexPath:);
        IMP const table_again = uikitsOwn(table, again), table_reused = uikitsOwn(table, reused),
                  table_reused_at = uikitsOwn(table, reused_at);
        if (table_again && table_reused && table_reused_at) {
            putInPlace(table, again, imp_implementationWithBlock(^(UITableView* self) {
                noteTheCellsInView(self);
                ((void (*)(id, SEL))table_again)(self, again);
            }));
            putInPlace(table, reused, imp_implementationWithBlock(^UITableViewCell*(UITableView* self, NSString* kind) {
                auto uikits = ^{ return ((UITableViewCell * (*)(id, SEL, NSString*))table_reused)(self, reused, kind); };
                UITableViewCell* const cell = theCellWhoseTurnItIs(self, kind, uikits);
                return cell ? cell : uikits();
            }));
            putInPlace(table, reused_at, imp_implementationWithBlock(^UITableViewCell*(UITableView* self, NSString* kind,
                                                                                       NSIndexPath* path) {
                UITableViewCell* const cell = theCellWhoseTurnItIs(self, kind, ^{
                    return ((UITableViewCell * (*)(id, SEL, NSString*))table_reused)(self, reused, kind);
                });
                if (!cell)
                    return ((UITableViewCell * (*)(id, SEL, NSString*, NSIndexPath*))table_reused_at)(self, reused_at,
                                                                                                     kind, path);
                // As UIKit gives one for a row: in its place, and shown.
                cell.frame = [self rectForRowAtIndexPath:path];
                cell.hidden = NO;
                return cell;
            }));
        }
        SEL const behind = @selector(setBackgroundView:);
        if (IMP const table_behind = uikitsOwn(table, behind)) {
            putInPlace(table, behind, imp_implementationWithBlock(^(UITableView* self, UIView* view) {
                ((void (*)(id, SEL, UIView*))table_behind)(self, behind, view);
                aBackgroundViewReplaced(self);
            }));
        }

        Class const field = [UITextField class];
        SEL const hint = @selector(setPlaceholder:);
        IMP const field_hint = uikitsOwn(field, hint), field_coded = uikitsOwn(field, by_coder);
        if (field_hint && field_coded) {
            putInPlace(field, hint, imp_implementationWithBlock(^(UITextField* self, NSString* words) {
                ((void (*)(id, SEL, NSString*))field_hint)(self, hint, words);
                writeTheEraPlaceholder(self);
            }));
            putInPlace(field, by_coder, imp_implementationWithBlock(^id(id self, NSCoder* coder) {
                id made = ((id (*)(id, SEL, NSCoder*))field_coded)(self, by_coder, coder);
                writeTheEraPlaceholder(made);
                return made;
            }));
        }

        SEL const font = @selector(font);
        if (IMP const uikit_font = uikitsOwn([UITextView class], font)) {
            putInPlace([UITextView class], font, imp_implementationWithBlock(^UIFont*(UITextView* self) {
                return eraTextViewFont(self, ((UIFont * (*)(id, SEL))uikit_font)(self, font));
            }));
        }

        SEL const fits = @selector(sizeThatFits:);
        Class const search = [UISearchBar class], tabs = [UITabBar class];
        if (IMP const search_fits = uikitsOwn(search, fits)) {
            putInPlace(search, fits, imp_implementationWithBlock(^CGSize(UIView* self, CGSize size) {
                return guestBarFits(self, search, ((CGSize (*)(id, SEL, CGSize))search_fits)(self, fits, size), false);
            }));
        }
        if (IMP const tab_fits = uikitsOwn(tabs, fits)) {
            putInPlace(tabs, fits, imp_implementationWithBlock(^CGSize(UIView* self, CGSize size) {
                return guestBarFits(self, tabs, ((CGSize (*)(id, SEL, CGSize))tab_fits)(self, fits, size), true);
            }));
        }
        // A tab bar made for the guest is marked so, and a guest's bar's
        // pictures are fitted to it once UIKit has laid it out; see
        // fitGuestTabPictures.
        IMP const tab_framed = uikitsOwn(tabs, by_frame), tab_coded = uikitsOwn(tabs, by_coder);
        if (tab_framed) {
            putInPlace(tabs, by_frame, imp_implementationWithBlock(^id(id self, CGRect frame) {
                id made = ((id (*)(id, SEL, CGRect))tab_framed)(self, by_frame, frame);
                markAGuestsTabBar(made);
                return made;
            }));
        }
        if (tab_coded) {
            putInPlace(tabs, by_coder, imp_implementationWithBlock(^id(id self, NSCoder* coder) {
                id made = ((id (*)(id, SEL, NSCoder*))tab_coded)(self, by_coder, coder);
                markAGuestsTabBar(made);
                return made;
            }));
        }
        SEL const load = @selector(loadView);
        if (IMP const tabs_load = uikitsOwn([UITabBarController class], load)) {
            putInPlace([UITabBarController class], load, imp_implementationWithBlock(^(UIViewController* self) {
                ((void (*)(id, SEL))tabs_load)(self, load);
                leaveTheTabsViewClear(self);
            }));
        }
        installTheErasChoiceOfATab();
        SEL const lay_out = @selector(layoutSubviews);
        if (IMP const tab_lays_out = uikitsOwn(tabs, lay_out)) {
            putInPlace(tabs, lay_out, imp_implementationWithBlock(^(UITabBar* self) {
                ((void (*)(id, SEL))tab_lays_out)(self, lay_out);
                fitGuestTabPictures(self);
            }));
        }

        Class const device = [UIDevice class];
        SEL const set_on = @selector(setProximityMonitoringEnabled:);
        SEL const is_on = @selector(isProximityMonitoringEnabled);
        IMP const uikit_set_on = uikitsOwn(device, set_on), uikit_is_on = uikitsOwn(device, is_on);
        if (uikit_set_on && uikit_is_on) {
            putInPlace(device, set_on, imp_implementationWithBlock(^(UIDevice* self, BOOL on) {
                ((void (*)(id, SEL, BOOL))uikit_set_on)(self, set_on, on);
                if (g_bridge && (t_guest_makes > 0 || ObjCBridge::insideAHostCallOfTheGuests())) {
                    g_proximity_told.session = bridgeGeneration();
                    g_proximity_told.set = true;
                    g_proximity_told.on = on;
                }
            }));
            putInPlace(device, is_on, imp_implementationWithBlock(^BOOL(UIDevice* self) {
                const BOOL host = ((BOOL (*)(id, SEL))uikit_is_on)(self, is_on);
                if (g_bridge && g_proximity_told.set && g_proximity_told.session == bridgeGeneration() &&
                    !guestIsPad())
                    return g_proximity_told.on;
                return host;
            }));
        }

        installFixedSpaceConversions();
        installGuestBarsAcrossTheTopAndBottom();
        installThePlaceOfABarsPage();
        installWhatAToolbarHolds();
        installTheBarsAtTheFoot();
        installTheViewsOfABar();
        installTheWatchOnTheSafeArea();
    });
}

// A nib whose owner is the guest's is the guest's to have read, whichever
// way it came to be read: by UIKit's own -loadView for a guest controller
// with a -loadView of its own that calls super, by a storyboard's scene as
// UIKit loads it, by the guest. What it makes is marked as the guest's; see
// GuestMakes.
static void installGuestNibMarks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        SEL const sel = @selector(instantiateWithOwner:options:);
        IMP const uikits = uikitsOwn([UINib class], sel);
        if (!uikits) return;
        putInPlace([UINib class], sel, imp_implementationWithBlock(^NSArray*(UINib* self, id owner, NSDictionary* options) {
            const GuestMakes making(owner && theGuestHolds(owner));
            return ((NSArray * (*)(id, SEL, id, NSDictionary*))uikits)(self, sel, owner, options);
        }));
    });
}

// The mask of orientations an Info.plist's UISupportedInterfaceOrientations
// names -- the dictionary as the guest's own device folds it, see
// guestInfoDictionary -- each name read as every reader of the key reads it
// (interfaceOrientationNamed); nought where it names none.
static unsigned plistOrientationMask(NSDictionary* info) {
    NSArray* named = [info isKindOfClass:[NSDictionary class]] ? info[@"UISupportedInterfaceOrientations"] : nil;
    if (![named isKindOfClass:[NSArray class]]) return 0;
    unsigned mask = 0;
    for (id one in named) {
        if (![one isKindOfClass:[NSString class]] || !isAnOrientationName([(NSString*)one UTF8String])) continue;
        mask |= 1u << interfaceOrientationNamed([(NSString*)one UTF8String]);
    }
    return mask;
}

// What -[UITableViewController loadView] does with the table its nib gave it:
// a data source or delegate the nib connected nothing to is the controller.
// A nib that connects only the delegate is an empty table without it -- one
// section, no rows, the first header and nothing under it -- because the
// table never asks the controller how many rows there are. guestLoadView reads
// the nib itself, so UIKit's -loadView, which did this, never runs; this is
// that part of it. A connection the nib made, or one the guest makes later in
// -viewDidLoad, is the guest's and is not touched.
static void giveNibTableItsController(id self) {
    Class tvc = objc_getClass("UITableViewController");
    if (!tvc || !classDescendsFrom((const void*)object_getClass(self), tvc)) return;
    UIView* view = ((UIViewController*)self).viewIfLoaded;
    if (!view || !classDescendsFrom((const void*)object_getClass(view), [UITableView class]))
        return;
    UITableView* table = (UITableView*)view;
    const bool source = table.dataSource == nil, delegate = table.delegate == nil;
    if (source) table.dataSource = (id<UITableViewDataSource>)self;
    if (delegate) table.delegate = (id<UITableViewDelegate>)self;
    static int said = 0;
    if ((source || delegate) && said++ < 8) {
        NSLog(@"ios32: %s's table came out of its nib without a %s; the controller is "
              @"made it, as -[UITableViewController loadView] made it",
              object_getClassName(self),
              source && delegate ? "data source or delegate" : source ? "data source" : "delegate");
    }
}

// The nib of the guest's own bundle that `self`, a controller of the guest's, is in by UIKit's
// rule: the one `asked` for, where it is, or else one of its class's name.
static NSString* nibOfTheGuestsFor(id self, NSString* asked) {
    ObjCBridge* const b = g_bridge;
    NSBundle* const bundle = b ? (NSBundle*)b->guestBundle() : nil;
    if (!bundle) return nil;
    NSMutableArray<NSString*>* const names = [NSMutableArray array];
    if (asked.length) [names addObject:asked];
    const std::string own = b->guestVisibleClassName((void*)object_getClass(self));
    if (!own.empty()) [names addObject:@(own.c_str())];
    // UIKit's own second guess, and one an app can live on: a class whose
    // name ends in "Controller" also answers to the name without it. A
    // FirstViewController's nib is FirstView.nib, and no archived name says
    // so -- where nibName is nil the class name is all there ever was.
    for (NSString* one in [[names copy] autorelease])
        if ([one hasSuffix:@"Controller"] && one.length > 10)
            [names addObject:[one substringToIndex:one.length - 10]];
    for (NSString* one in names)
        if ([bundle pathForResource:one ofType:@"nib"]) return one;
    return nil;
}

// What the guest is told by -nibName where UIKit has no name to tell: that nib's. An iPhone names
// the nib a controller made with -init is found in, before its view is read and after
// (tools/devprobe, fw.nibnamed.*); today's UIKit looks for it in the launcher's bundle.
NSString* nibNameTheGuestIsTold(id controller) {
    ObjCBridge* const b = g_bridge;
    if (!b || !aGuestClassFrom(b, object_getClass(controller))) return nil;
    return nibOfTheGuestsFor(controller, nil);
}

// The view of `self`, a controller of the guest's, out of the nib of the guest's
// own bundle it is in by UIKit's rule. Whether there was one that gave it a view.
static bool loadTheGuestsNib(id self) {
    ObjCBridge* b = g_bridge;
    NSBundle* bundle = b ? (NSBundle*)b->guestBundle() : nil;
    if (getenv("IOS32_NIBWATCH"))
        NSLog(@"ios32: nib: -loadView on %s, nibName %@", object_getClassName(self),
              [(UIViewController*)self nibName]);
    if (NSString* const found = nibOfTheGuestsFor(self, [(UIViewController*)self nibName])) {
        NSArray* tops = nil;
        @try {
            tops = [bundle loadNibNamed:found owner:self options:nil];
        } @catch (NSException* e) {
            NSLog(@"ios32: %@ did not decode: %@", found, ios32::exceptionForTheLog(e));
        }
        // What came out of it, and whether any of it reached the controller.
        if (getenv("IOS32_NIBWATCH")) {
            NSMutableString* what = [NSMutableString string];
            for (id o in tops) {
                [what appendFormat:@"%s%s", what.length ? ", " : "",
                                   object_getClassName(o)];
            }
            NSLog(@"ios32: nib: %@ gave %lu top-level object(s) [%@]; view %s",
                  found, (unsigned long)tops.count, what,
                  [(UIViewController*)self isViewLoaded] ? "loaded" : "still nil");
        }
        // The nib connects File's Owner's `view` outlet, which is
        // -[UIViewController setView:] and nothing of ours. If it did not,
        // this controller's nib is not a view's, and UIKit's own answer is
        // still the right one -- if UIKit has one.
        if ([(UIViewController*)self isViewLoaded]) {
            if (b->noteNibLoaded(found.UTF8String)) {
                NSLog(@"ios32: %s loads %@.nib from the guest's own bundle",
                      object_getClassName(self), found);
            }
            giveNibTableItsController(self);
            fitArchivedViewToScreen((UIViewController*)self, found);
            return true;
        }
    }
    return false;
}

// The controller guestLoadView is at, whose nib it has looked for already.
static thread_local id t_guest_load_view = nil;

void guestLoadView(id self, SEL cmd) {
    // What it makes, from the nib or through UIKit's own -loadView, is the
    // guest controller's; see GuestMakes.
    const GuestMakes making;
    if (loadTheGuestsNib(self)) return;
    struct At {
        id const was = t_guest_load_view;
        explicit At(id now) { t_guest_load_view = now; }
        ~At() { t_guest_load_view = was; }
    } const at(self);
    // UIKit's own answer, which is still the right one whenever it has one.
    //
    // It is asked for even after the loop above has tried and failed, because
    // failing there is not the same as there being nothing: a controller a
    // storyboard made carries the scene's view nib as its nibName and the
    // storyboard's bundle in an ivar this side cannot see, and UIKit loads it
    // perfectly well from there. Reading the guest's bundle first and finding a
    // file of that name inside a .storyboardc is not a reason to take the
    // screen away from UIKit.
    //
    // What it is guarded against is the raise. -[UIViewController
    // _loadViewFromNibNamed:bundle:] raises NSInternalInconsistencyException
    // when the name it was given is not in the bundle it looks in, and the
    // frames between that raise and the guest are all UIKit's -- so nothing
    // between here and the run loop would catch it and the process goes down.
    // This frame is not UIKit's, which is the whole reason it can.
    //
    // That is a live failure and not a hypothetical: a guest's nib can stop
    // decoding on iOS 27 (see kEraClasses), its controller's nibBundle is nil
    // because a nib archives no bundle, UIKit went looking in the launcher's,
    // and the emulator went down with the app. The era table fixes that nib.
    // This makes the next one that fails, for whatever reason a later iOS
    // invents, cost one screen instead of the session -- a guest cannot use a
    // view controller with no view either way, and one of the two answers
    // leaves the app running.
    Class host = nearestHostClass(self);
    auto sup = host ? (void (*)(id, SEL))class_getMethodImplementation(host, cmd)
                    : nullptr;
    if (!sup) return;
    @try {
        sup(self, cmd);
    } @catch (NSException* e) {
        NSLog(@"ios32: -loadView on %s raised: %@", object_getClassName(self),
              ios32::exceptionForTheLog(e));
    }
    // The size UIKit made the view, where it made one with no size; see
    // fitMadeViewToScreen. Nothing where it made none.
    fitMadeViewToScreen((UIViewController*)self);
    if ([(UIViewController*)self isViewLoaded]) return;
    NSLog(@"ios32: %s has no view; it gets an empty one so that the screen is "
          @"what is lost and not the session",
          object_getClassName(self));
    Class table = objc_getClass("UITableViewController");
    UIView* bare = table && classDescendsFrom((const void*)object_getClass(self), table)
                       ? [[UITableView alloc] initWithFrame:CGRectZero
                                                      style:UITableViewStylePlain]
                       : [[UIView alloc] initWithFrame:CGRectZero];
    [(UIViewController*)self setView:bare];
    [bare release];
}

// A guest class with a -loadView of its own that sends [super loadView] reaches
// UIKit's, and guestLoadView is not on it. UIKit looks for the nib in the bundle
// the controller was made with, and one a nib decoded, or that was made without
// one, has none or the main bundle: that is the launcher's here, where the lookup
// raises, or finds nothing and makes a bare view. So such a controller's nib is
// looked for in the guest's bundle first. So is that of one that has the guest's
// bundle, as a nib gives it to a controller whose nib it names: UIKit finds it,
// and gives it the frame of the host's screen, where it is the guest's less its
// status bar (see fitArchivedViewToScreen). One that was made with another bundle,
// and a storyboard's, are UIKit's.
static void installGuestNibsUnderTheirOwnLoadView(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class const vc = [UIViewController class];
        SEL const load = @selector(loadView), its_bundle = @selector(nibBundle);
        IMP const uikits = uikitsOwn(vc, load), uikits_bundle = uikitsOwn(vc, its_bundle);
        if (!uikits || !uikits_bundle) return;
        putInPlace(vc, load, imp_implementationWithBlock(^(UIViewController* self) {
            ObjCBridge* const b = g_bridge;
            bool guests = false;
            for (Class k = object_getClass(self); b && k && k != vc && !guests; k = class_getSuperclass(k))
                guests = b->isSynthesisedClass((const void*)k);
            if (guests && t_guest_load_view != self && !self.storyboard) {
                NSBundle* const has = ((NSBundle * (*)(id, SEL))uikits_bundle)(self, its_bundle);
                const GuestMakes making;
                if ((!has || has == [NSBundle mainBundle] || has == (NSBundle*)b->guestBundle()) &&
                    loadTheGuestsNib(self))
                    return;
            }
            ((void (*)(id, SEL))uikits)(self, load);
        }));
    });
}
#else
void guestLoadView(id, SEL) {}
#endif

// -valueForUndefinedKey:, the other half. Same ivars, same reason, read back.
id guestUndefinedKey(id self, SEL cmd, NSString* key) {
    Ivar iv = nullptr;
    uint32_t bytes = 0;
    const char kind = guestKeyKind(self, key, &iv, &bytes);
    if (!kind) {
        // Foundation's, for the same reason as above.
        auto raise = (id (*)(id, SEL, NSString*))class_getMethodImplementation(
            [NSObject class], cmd);
        return raise(self, cmd, key);
    }
    if (kind != '@') {
        // A scalar, as the number a device's key-value coding makes of an
        // ivar of that type: a guest long is an int here.
        const uint8_t* at = guestKeyBytes(self, iv, bytes);
        switch (kind) {
            case '{': {
                const std::string type = guestKeyStruct(iv);
                std::vector<Field> fields;
                valueFields(type, fields);
                std::vector<uint8_t> native(nativeStructSize(fields) + 8, 0);
                guestStructToNative(fields, at, native.data());
                return [NSValue valueWithBytes:native.data() objCType:type.c_str()];
            }
            case 'c': { char v; memcpy(&v, at, 1); return [NSNumber numberWithChar:v]; }
            case 'C': { unsigned char v; memcpy(&v, at, 1); return [NSNumber numberWithUnsignedChar:v]; }
            case 'B': { uint8_t v; memcpy(&v, at, 1); return [NSNumber numberWithBool:v != 0]; }
            case 's': { short v; memcpy(&v, at, 2); return [NSNumber numberWithShort:v]; }
            case 'S': { unsigned short v; memcpy(&v, at, 2); return [NSNumber numberWithUnsignedShort:v]; }
            case 'i': case 'l': { int v; memcpy(&v, at, 4); return [NSNumber numberWithInt:v]; }
            case 'I': case 'L': { unsigned v; memcpy(&v, at, 4); return [NSNumber numberWithUnsignedInt:v]; }
            case 'q': { long long v; memcpy(&v, at, 8); return [NSNumber numberWithLongLong:v]; }
            case 'Q': { unsigned long long v; memcpy(&v, at, 8); return [NSNumber numberWithUnsignedLongLong:v]; }
            case 'f': { float v; memcpy(&v, at, 4); return [NSNumber numberWithFloat:v]; }
            default: { double v; memcpy(&v, at, 8); return [NSNumber numberWithDouble:v]; }
        }
    }
    uint32_t handle;
    if (const uint32_t* word = g_bridge->guestIvarWord(self, iv)) handle = *word;
    else memcpy(&handle, reinterpret_cast<const uint8_t*>(self) + ivar_getOffset(iv), 4);
    id obj = (id)g_bridge->objectFor(handle);
    // An ivar the guest has written itself since holds whatever it put there,
    // and only the isa says whether that is an object at all.
    return g_bridge->messageable(obj) ? obj : nil;
}

}  // namespace

// What one method encoding marshals to, or that it does not marshal at all.
//
// This runs the production path -- the same parse, the same flattening, the
// same libffi cif -- because the property under test is whether a method gets
// a trampoline, and a reimplementation of the parser in a test would agree
// with itself rather than with the bridge. It needs no image, no app and no
// device, which is what lets the encodings that motivated all of this be
// pinned: `{Vector2D=(?={?=ff}[2f])}` -- a vector type a guest declares for
// itself, a union of a struct and an array -- is in the signature of every
// method of such a guest that takes a position.
const char* guestTypeExtent(const char* enc, uint32_t* size, uint32_t* align) {
    if (!enc) return nullptr;
    const char* p = enc;
    // Qualifiers come before the type and are not part of it.
    while (*p && strchr("rnNoORV", *p)) ++p;
    // Two that only ever appear in a *method* encoding, which is what a caller
    // stepping through one will hand this. flattenMember is about struct
    // fields and neither can be one, so they are answered here rather than
    // taught to it: `v` occupies nothing and `:` is a pointer's width.
    if (*p == 'v' || *p == ':') {
        if (size) *size = *p == 'v' ? 0u : 4u;
        if (align) *align = *p == 'v' ? 1u : 4u;
        return p + 1;
    }
    std::vector<Field> fields;
    if (!flattenMember(p, fields, /*cg=*/true)) return nullptr;
    const Extent e = extentOf(fields, /*guest=*/true);
    if (size) *size = e.size;
    if (align) *align = e.align;
    return p;
}

// The functions whose answer the guest's ledger is told it owns; see
// dispatch. CoreFoundation and the families whose objects are CoreFoundation
// types and go back through CFRelease, and CoreGraphics, whose objects go back
// through CFRelease or a release of their own type's (see
// describeTypedRefcount). The rest are left out: what one of those makes is
// not written down, and its release finds nothing owed and goes through as it
// always did.
//
// CoreGraphics was left out too, and its typed releases went through whatever
// the ledger said, because nothing could tell a reference the guest was given
// by CGImageCreate from one it was only shown. So a guest that released what
// it never owned -- CGImageRelease([image CGImage]), with the UIImage never
// released -- took the image's own reference: nothing on a phone, where the
// UIImage is never deallocated, and here the session's end gave the UIImage
// back and its dealloc released a CGImage that was already gone. With these
// written down the ledger is whole for a CoreGraphics object, and a release
// of one the guest holds no reference of is declined; see
// ObjCBridge::declinesUnownedRelease.
//
// And the two functions of another family that answer a CoreGraphics object,
// a font's CGFont and a glyph's CGPath, which that rule needs written down as
// well. Core Text's own objects stay as they were.
static bool answersOwnedCFObject(const std::string& s) {
    static const char* const kFamilies[] = {"_CF", "_UT", "_AB", "_SC", "_CG"};
    // Spelled without the underscore: a quoted symbol in a hand-written file
    // is what the generator's check reads as a bridge written by hand.
    static const char* const kAnswerCoreGraphics[] = {"CTFontCopyGraphicsFont",
                                                      "CTFontCreatePathForGlyph"};
    for (const char* name : kAnswerCoreGraphics) {
        if (s.size() > 1 && s[0] == '_' && s.compare(1, std::string::npos, name) == 0) return true;
    }
    bool family = false;
    for (const char* f : kFamilies) {
        if (s.compare(0, strlen(f), f) == 0) family = true;
    }
    return family && followsCreateRule(s.c_str());
}

// ...and the one that hands its argument to the pool, which is a release the
// ledger has to hear of as CFRelease's is. CFAutorelease is the only one; it is
// matched by the shape of its name so that a generated bridge answers it, as
// one does today.
static bool autoreleasesCFObject(const std::string& s) {
    static const char kWord[] = "Autorelease";
    const size_t n = sizeof kWord - 1;
    return s.compare(0, 3, "_CF") == 0 && s.size() > n &&
           s.compare(s.size() - n, n, kWord) == 0;
}

// CoreFoundation's half of the same convention: a function with "Create" or
// "Copy" in its name answers with an object its caller owns. Only for a
// framework's function -- the name begins with its prefix in capitals, CF, CG,
// UT, AB -- which keeps the runtime's own lower-case objc_copyWeak and
// class_copyMethodList out of it; and "Create" or "Copy" has to be a whole
// word of the name, so the next letter is a capital or nothing.
bool followsCreateRule(const char* symbol) {
    if (!symbol) return false;
    while (*symbol == '_') ++symbol;
    if (!(*symbol >= 'A' && *symbol <= 'Z')) return false;
    for (const char* word : {"Create", "Copy"}) {
        const size_t n = strlen(word);
        for (const char* at = strstr(symbol, word); at; at = strstr(at + 1, word)) {
            if (!(at[n] >= 'a' && at[n] <= 'z')) return true;
        }
    }
    return false;
}

// The functions that are CFRelease and CFRetain under another name, one pair
// to a framework type: CGImageRelease, CVBufferRelease, CGColorRetain. The
// reference they take or give back is their first argument's, and the ledger
// has to hear of it as it hears of CFRelease's. A guest that took a pixel
// buffer from -copyPixelBufferForItemTime: was written down as holding it, gave
// it back through CVBufferRelease unheard, and the session's end gave it back
// a second time. The video output still had the buffer queued, so it was freed
// under the queue, and the launcher went down on the decoder's thread after
// the session was over.
//
// Told by the shape of the name: a framework's capital prefix, and the word
// last. CFRelease and CFRetain are not among them, since they tell the ledger
// themselves (see the bridge's own CFRelease). Nor is a queue's
// DequeueAndRetain, whose reference is the answer's and not the argument's.
const char* describeTypedRefcount(const char* symbol) {
    if (!symbol) return "-";
    const std::string s = symbol;
    if (s.size() < 3 || s[0] != '_' || !(s[1] >= 'A' && s[1] <= 'Z') ||
        !(s[2] >= 'A' && s[2] <= 'Z'))
        return "-";
    if (s == "_CFRelease" || s == "_CFRetain" || s.find("AndRetain") != std::string::npos)
        return "-";
    for (const char* word : {"Release", "Retain"}) {
        const size_t n = strlen(word);
        if (s.size() > n + 3 && s.compare(s.size() - n, n, word) == 0)
            return strcmp(word, "Release") == 0 ? "release" : "retain";
    }
    return "-";
}

// A directory's names in the order the guest's own volume would have listed
// them. iPhone OS kept its files on HFSX, whose catalog is a B-tree keyed by
// name, so every listing came back sorted -- and an app of the era relied on
// it: a guest can ask its bundle for the PNGs of a directory named 00 to 23 in
// hexadecimal, take the last one's name for the count, and write the rest into
// an array that size. Today's volumes list in their own order, the last name
// can be 19, and ten pictures go past the end of the array. Sorted by UTF-16
// code unit, as HFSX compared names, which NSLiteralSearch does -- of the
// name as HFS+ kept it, decomposed: é made composed came back decomposed and
// was sorted there, past every ASCII name and before 日本 (an iPhone 5 on iOS
// 9.0.2, tools/devprobe/cases/os_directories.m, os.dir.NSFileManager.*). A
// path of more than one name is sorted name by name, a directory before what
// is in it, as a walk of the catalog gave them. libc's own listings are put
// in the same order where they are answered (hfsListing).
bool answersDirectoryListing(const char* selector) {
    if (!selector) return false;
    static const char* const kListings[] = {
        "pathsForResourcesOfType:inDirectory:",
        "pathsForResourcesOfType:inDirectory:forLocalization:",
        "contentsOfDirectoryAtPath:error:",
        "directoryContentsAtPath:",
        "contentsOfDirectoryAtURL:includingPropertiesForKeys:options:error:",
        "subpathsOfDirectoryAtPath:error:",
        "subpathsAtPath:",
        "enumeratorAtPath:",
    };
    for (const char* name : kListings)
        if (strcmp(selector, name) == 0) return true;
    return false;
}

}  // namespace ios32

// A name or a path as HFS+ kept it: decomposed, by HFS+'s own table, which
// CFStringGetFileSystemRepresentation is. Itself where it cannot be.
static NSString* ios32HfsName(NSString* name) {
    if (![name isKindOfClass:NSString.class]) return name;
    const CFIndex room = CFStringGetMaximumSizeOfFileSystemRepresentation((CFStringRef)name);
    if (room <= 0) return name;
    std::vector<char> out(static_cast<size_t>(room));
    if (!CFStringGetFileSystemRepresentation((CFStringRef)name, out.data(), room)) return name;
    NSString* decomposed = [NSString stringWithUTF8String:out.data()];
    return decomposed && ![decomposed isEqualToString:name] ? decomposed : name;
}

// Two paths in the order a walk of HFSX's catalog gave them: name by name,
// each by its code units, a directory before what is in it.
static NSComparisonResult ios32HfsPathOrder(NSString* a, NSString* b) {
    NSArray* x = [a componentsSeparatedByString:@"/"];
    NSArray* y = [b componentsSeparatedByString:@"/"];
    const NSUInteger n = MIN(x.count, y.count);
    for (NSUInteger i = 0; i < n; ++i) {
        const NSComparisonResult r = [(NSString*)x[i] compare:(NSString*)y[i] options:NSLiteralSearch];
        if (r != NSOrderedSame) return r;
    }
    return x.count < y.count ? NSOrderedAscending : x.count > y.count ? NSOrderedDescending : NSOrderedSame;
}

// -enumeratorAtPath:'s answer in the catalog's order: the host's walk taken
// whole, each path's attributes as that walk had them, the paths decomposed
// and put in that order and handed out one at a time, with the questions an
// enumerator answers about the one it is at.
@interface Ios32VolumeOrderEnumerator : NSDirectoryEnumerator {
@public
    NSArray* _paths;
    NSDictionary* _attributes;
    NSDictionary* _directory;
    NSUInteger _next;
    NSString* _current;
    NSString* _skipping;
}
@end

@implementation Ios32VolumeOrderEnumerator
- (void)dealloc {
    [_paths release];
    [_attributes release];
    [_directory release];
    [_current release];
    [_skipping release];
    [super dealloc];
}
- (id)nextObject {
    while (_next < _paths.count) {
        NSString* p = _paths[_next++];
        if (_skipping && [p hasPrefix:_skipping]) continue;
        [_skipping release];
        _skipping = nil;
        [_current release];
        _current = [p retain];
        return p;
    }
    return nil;
}
- (NSDictionary*)fileAttributes {
    id a = _current ? _attributes[_current] : nil;
    return [a isKindOfClass:NSDictionary.class] ? a : nil;
}
- (NSDictionary*)directoryAttributes {
    return _directory;
}
- (void)skipDescendents {
    if (!_current) return;
    [_skipping release];
    _skipping = [[_current stringByAppendingString:@"/"] retain];
}
- (void)skipDescendants {
    [self skipDescendents];
}
- (NSUInteger)level {
    return _current ? [_current componentsSeparatedByString:@"/"].count : 0;
}
- (BOOL)isEnumeratingDirectoryPostOrder {
    return NO;
}
@end

namespace ios32 {

void* inVolumeOrder(void* listing) {
    id list = (id)listing;
    if ([list isKindOfClass:[NSDirectoryEnumerator class]] &&
        ![list isKindOfClass:[Ios32VolumeOrderEnumerator class]]) {
        NSDirectoryEnumerator* walk = (NSDirectoryEnumerator*)list;
        NSMutableArray* paths = [NSMutableArray array];
        NSMutableDictionary* attributes = [NSMutableDictionary dictionary];
        NSDictionary* directory = [walk directoryAttributes];
        for (id one = [walk nextObject]; one; one = [walk nextObject]) {
            if (![one isKindOfClass:NSString.class]) return listing;
            NSString* path = ios32HfsName((NSString*)one);
            [paths addObject:path];
            if (NSDictionary* a = [walk fileAttributes]) attributes[path] = a;
        }
        [paths sortUsingComparator:^NSComparisonResult(id a, id b) { return ios32HfsPathOrder(a, b); }];
        Ios32VolumeOrderEnumerator* e = [[[Ios32VolumeOrderEnumerator alloc] init] autorelease];
        e->_paths = [paths copy];
        e->_attributes = [attributes copy];
        e->_directory = [directory copy];
        return e;
    }
    if (![list isKindOfClass:[NSArray class]]) return listing;
    NSArray* names = (NSArray*)list;
    bool urls = false;
    for (id one in names) {
        if ([one isKindOfClass:[NSURL class]]) urls = true;
        else if (![one isKindOfClass:[NSString class]]) return listing;
    }
    if (urls) {
        for (id one in names)
            if (![one isKindOfClass:[NSURL class]]) return listing;
        NSArray* sorted = [names sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
            return ios32HfsPathOrder(ios32HfsName([(NSURL*)a lastPathComponent]),
                                     ios32HfsName([(NSURL*)b lastPathComponent]));
        }];
        return [sorted isEqualToArray:names] ? listing : (void*)sorted;
    }
    NSMutableArray* decomposed = [NSMutableArray arrayWithCapacity:names.count];
    for (NSString* one in names) [decomposed addObject:ios32HfsName(one)];
    [decomposed sortUsingComparator:^NSComparisonResult(id a, id b) { return ios32HfsPathOrder(a, b); }];
    return [decomposed isEqualToArray:names] ? listing : (void*)decomposed;
}

// See the declaration.
std::vector<std::string> retoldDirectoryListing(const char* path, int kind, bool* attributes) {
    std::vector<std::string> out;
    @autoreleasepool {
        NSFileManager* fm = [NSFileManager defaultManager];
        NSString* dir = [fm stringWithFileSystemRepresentation:path length:strlen(path)];
        id listing = nil;
        if (kind == 0) listing = [fm contentsOfDirectoryAtPath:dir error:NULL];
        else if (kind == 1)
            listing = [fm contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir]
                        includingPropertiesForKeys:nil
                                           options:0
                                             error:NULL];
        else if (kind == 3) listing = [fm subpathsOfDirectoryAtPath:dir error:NULL];
        else listing = [fm enumeratorAtPath:dir];
        listing = (id)inVolumeOrder(listing);
        if ([listing isKindOfClass:NSDirectoryEnumerator.class]) {
            NSDirectoryEnumerator* walk = (NSDirectoryEnumerator*)listing;
            if (attributes) *attributes = true;
            for (NSString* p = [walk nextObject]; p; p = [walk nextObject]) {
                out.push_back(p.fileSystemRepresentation);
                if (attributes && ![walk fileAttributes][NSFileType]) *attributes = false;
                if (kind == 4 && [p isEqualToString:@"sub"]) [walk skipDescendants];
            }
            return out;
        }
        for (id one in (NSArray*)listing) {
            NSString* name = [one isKindOfClass:NSURL.class] ? [(NSURL*)one lastPathComponent] : (NSString*)one;
            out.push_back(name.fileSystemRepresentation);
        }
    }
    return out;
}

const char* describeSelectorFamily(const char* selector) {
    switch (selectorFamily(selector)) {
        case SelectorFamily::kOwned: return "owned";
        case SelectorFamily::kInit: return "init";
        case SelectorFamily::kNone: break;
    }
    return "none";
}

// See objc_bridge.h, and fitArchivedViewToScreen for what was measured.
ArchivedViewSize archivedViewSize(double width, double height, unsigned screen_w,
                                  unsigned screen_h, double bar, bool on_its_side, bool pinned) {
    ArchivedViewSize out{width, height, false};
    if (bar < 0) return out;
    // A part of a page, sized by its nib. 320 across and as high as a phone's
    // screen less every bar, or as wide as one on its side, is a phone's whole
    // page, which an iPad may be given as well, and as wide as the screen is a
    // page with its bars left out.
    const double across = std::min(screen_w, screen_h), down = std::max(screen_w, screen_h);
    const double longer = std::max(width, height);
    const bool phones = (width == 320 && height >= 480 - 20 - 44 - 49) || width == 480 || width == 568;
    if (pinned && !phones && std::min(width, height) < across && longer < down && longer != across)
        return out;
    out.width = screen_w;
    out.height = screen_h;
    double& side = on_its_side ? out.width : out.height;
    side = side > bar ? side - bar : 0;
    out.changed = out.width != width || out.height != height;
    return out;
}

// The status bar the application frame lacks: the era's twenty points where
// the guest shows a bar, unless the controller wants its layout under it.
// One answer for a nib's view and a view -loadView made, as UIKit's default
// frame was one frame for both.
static double applicationFrameBar(bool shows_bar, bool full_screen) {
    return shows_bar && !full_screen ? 20 : 0;
}

// See objc_bridge.h. A controller its container sizes is the container's to
// size, and a popover's content is the size the guest gives it.
double archivedViewBar(bool resizes, bool in_container, bool shows_bar, bool full_screen,
                       double linked_sdk) {
    const char* off = getenv("IOS32_ARCHIVED_FRAME");
    if (off && strcmp(off, "0") == 0) return -1;
    if (!resizes || in_container) return -1;
    return applicationFrameBar(shows_bar, full_screen || linked_sdk >= 7.0);
}

// See objc_bridge.h. The frame a nib's view is given, asked of the same
// controller, and turned off by a switch of its own, so that
// what either rule does can be seen without the other.
double madeViewGrowth(bool in_container, bool shows_bar, bool full_screen) {
    const char* off = getenv("IOS32_LOADVIEW_FRAME");
    if (off && strcmp(off, "0") == 0) return -1;
    if (in_container) return -1;
    return applicationFrameBar(shows_bar, full_screen);
}

// See objc_bridge.h. Only a side of nought, which no guest asked for: a view
// UIKit sized, however small, is a size someone chose.
MadeViewSize madeViewSize(double width, double height, unsigned screen_w, unsigned screen_h,
                          double bar) {
    MadeViewSize out{width, height, false};
    if (bar < 0 || (width > 0 && height > 0)) return out;
    out.width = screen_w;
    out.height = screen_h > bar ? screen_h - bar : 0;
    out.changed = out.width != width || out.height != height;
    return out;
}

// See objc_bridge.h. Read each time rather than once: it is asked as a
// controller's view is first fitted, a few times a launch.
bool aPlainControllersViewIsUpright(bool plain_class, double linked_sdk, bool bounds_upright) {
    const char* v = getenv("IOS32_PLAIN_VIEW_UPRIGHT");
    if (v && strcmp(v, "0") == 0) return false;
    return plain_class && linked_sdk < 6.0 && bounds_upright;
}

// See objc_bridge.h. Read each time rather than once: it is asked as a main
// nib is read and at a launch's settles, a few times a launch.
bool aControllerUIKitNeverTurned(bool plain_class, double linked_sdk) {
    const char* v = getenv("IOS32_PLAIN_CONTROLLER_UPRIGHT");
    if (v && strcmp(v, "0") == 0) return false;
    return plain_class && linked_sdk < 6.0;
}

// See objc_bridge.h.
bool aViewTakenDownGoesAtItsRelease(double linked_sdk) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TAKEN_DOWN_AT_ONCE");
        return v && strcmp(v, "0") == 0;
    }();
    return !off && linked_sdk < 5.0;
}

// See objc_bridge.h.
bool aHierarchyIsChecked(double linked_sdk) { return linked_sdk >= 5.0; }

// See objc_bridge.h.
bool aRunningThreadMayBeStartedAgain(double linked_sdk) {
    static const bool off = [] {
        const char* v = getenv("IOS32_THREAD_AGAIN");
        return v && strcmp(v, "0") == 0;
    }();
    return !off && linked_sdk < 4.0;
}

// A rotation, and by no whole number of quarter turns: a and d agree, b and c
// are opposite, the scale is one, nothing is moved, and neither the cosine
// nor the sine is nought. A quarter turn is left out on purpose -- in an
// upright window that is what an app that turns its own world sets, and the
// launcher reads it as such; in a window the long side across it is
// isAQuarterTurnOneTooMany's to say -- and so is anything scaled or moved,
// which is a picture's own layout.
bool isASlantNoTurnMeant(double a, double b, double c, double d, double tx, double ty) {
    constexpr double kNear = 1e-4;
    auto near = [](double x, double y) { return std::fabs(x - y) < kNear; };
    if (!near(a, d) || !near(b, -c)) return false;
    if (!near(a * a + b * b, 1.0)) return false;
    if (!near(tx, 0.0) || !near(ty, 0.0)) return false;
    return std::fabs(a) >= kNear && std::fabs(b) >= kNear;
}

// See the declaration. The transform is tested as isASlantNoTurnMeant tests
// one, with the cosine nought where that wants it not: a guest's quarter turn
// is made of floats, and reads [-4.4e-08, 1, -1, -4.4e-08].
TurnedViewBounds boundsOfAViewTurnedInItsWindow(double a, double b, double c, double d,
                                                double tx, double ty,
                                                double view_w, double view_h,
                                                double window_w, double window_h,
                                                int orientation) {
    TurnedViewBounds out{view_w, view_h, false};
    constexpr double kNear = 1e-4;
    auto near = [](double x, double y) { return std::fabs(x - y) < kNear; };
    // To half a point, as every comparison of a view with its window here
    // is: a window that has been through a turn and back reads
    // 479.99999999999994 tall.
    auto about = [](double x, double y) { return std::fabs(x - y) < 0.5; };
    // An upright window, which is the only kind there was: one the long side
    // across is a window the launcher has laid on a landscape screen, where
    // nothing is owed a turn.
    if (window_w <= 0 || window_h < window_w + 0.5) return out;
    if (!near(a, 0.0) || !near(d, 0.0) || !near(b, -c) || !near(std::fabs(b), 1.0)) return out;
    if (!near(tx, 0.0) || !near(ty, 0.0)) return out;
    if (!about(view_w, window_w) || !about(view_h, window_h)) return out;
    // UIInterfaceOrientationLandscapeRight and ...Left, spelled as numbers
    // because this file is built for a host with no UIKit in it too.
    const bool positive = b > 0;
    if (!(orientation == 3 && positive) && !(orientation == 4 && !positive)) return out;
    out.width = window_h;
    out.height = window_w;
    out.transposed = true;
    return out;
}

// See the declaration. The complement of the above: the same turn, with the
// bounds the guest swapped itself, in a window that is no longer upright.
// Looser about the transform than the above, to a thousandth as
// unturnWindowOverlay is, because nothing here depends on which quarter it
// is.
bool isAQuarterTurnOneTooMany(double a, double b, double c, double d, double tx, double ty,
                              double view_w, double view_h,
                              double window_w, double window_h) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TURN_TOO_MANY");
        return v && *v == '0';
    }();
    if (off) return false;
    constexpr double kNear = 1e-3;
    auto near = [](double x, double y) { return std::fabs(x - y) < kNear; };
    auto about = [](double x, double y) { return std::fabs(x - y) < 0.5; };
    if (window_h <= 0 || window_w <= window_h + 0.5) return false;
    if (!near(a, 0.0) || !near(d, 0.0) || !near(std::fabs(b), 1.0) || !near(b, -c)) return false;
    if (!near(tx, 0.0) || !near(ty, 0.0)) return false;
    return about(view_w, window_w) && about(view_h, window_h);
}

// See the declaration. The quarter is read as unturnWindowOverlay always read
// it: the cosines nought and the sines one in size, to a thousandth, with
// nothing asked of their signs or of where the view was moved to -- the
// centre is corrected with the turn.
OverlayTurn overlayTurnInItsWindow(double a, double b, double c, double d,
                                   double view_w, double view_h,
                                   double window_w, double window_h, bool gl,
                                   int orientation) {
    if (window_h <= 0 || window_w <= window_h + 0.5) return kOverlayTurnKept;
    if ((orientation == 3 && b < 0) || (orientation == 4 && b > 0)) return kOverlayTurnKept;
    const bool quarter = std::fabs(a) < 1e-3 && std::fabs(d) < 1e-3 &&
                         std::fabs(std::fabs(b) - 1) < 1e-3 &&
                         std::fabs(std::fabs(c) - 1) < 1e-3;
    if (!quarter) return kOverlayTurnKept;
    // To half a point. A window the launcher has turned and turned back
    // measures 479.99999999999994 by 319.99999999999994, and an exact
    // comparison against a guest's 480x320 panel found it the wrong size, so
    // the panel stayed on its side.
    const bool fills = std::fabs(view_w - window_w) < 0.5 &&
                       std::fabs(view_h - window_h) < 0.5;
    if (fills) return kOverlayTurnFills;
    const bool transposed = std::fabs(view_w - window_h) < 0.5 &&
                            std::fabs(view_h - window_w) < 0.5;
    return transposed && !gl ? kOverlayTurnTransposed : kOverlayTurnKept;
}

// See the declaration. The quarter is read as overlayTurnInItsWindow reads
// it, with nothing asked of the signs or of where the guest moves the view:
// the centre is set with the shape.
bool aGuestTurnTakesBackItsShape(double a, double b, double c, double d,
                                 double view_w, double view_h,
                                 double had_w, double had_h,
                                 double window_w, double window_h) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TURN_TAKES_BACK_SHAPE");
        return v && *v == '0';
    }();
    if (off) return false;
    auto about = [](double x, double y) { return std::fabs(x - y) < 0.5; };
    if (window_w <= 0 || window_h <= window_w + 0.5) return false;
    const bool quarter = std::fabs(a) < 1e-3 && std::fabs(d) < 1e-3 &&
                         std::fabs(std::fabs(b) - 1) < 1e-3 &&
                         std::fabs(std::fabs(c) - 1) < 1e-3;
    if (!quarter) return false;
    if (!about(view_w, window_w) || !about(view_h, window_h)) return false;
    return about(had_w, window_h) && about(had_h, window_w);
}

// See the declaration. The quarter is read as overlayTurnInItsWindow reads
// one, to a thousandth, and its sign as boundsOfAViewTurnedInItsWindow reads
// it: the sine positive for LandscapeRight, negative for LandscapeLeft.
// Where the view is moved to is not asked; the guest puts its panel where it
// likes in the upright window, and moves it as it shows it.
bool aWindowStaysUpright(double sdk, double screen_w, double screen_h, bool controlled,
                         double window_w, double window_h, int orientation,
                         double a, double b, double c, double d,
                         double view_w, double view_h) {
    static const bool off = [] {
        const char* v = getenv("IOS32_UPRIGHT_WINDOWS");
        return v && *v == '0';
    }();
    if (off) return false;
    auto about = [](double x, double y) { return std::fabs(x - y) < 0.5; };
    auto near = [](double x, double y) { return std::fabs(x - y) < 1e-3; };
    // Linked before iOS 8, which is when UIScreen began to turn with the
    // interface; 0 is a bundle older than the key.
    if (!(sdk < 8.0)) return false;
    // Handed the landscape screen: the long side across, by more than half a
    // point. A guest given the upright screen has every window turned by the
    // launcher already.
    if (screen_h <= 0 || screen_w <= screen_h + 0.5) return false;
    // UIKit turned what a controller held, and a window that holds one is
    // that controller's to turn.
    if (controlled) return false;
    // The window framed as the screen the guest was told, upright.
    if (!about(window_w, screen_h) || !about(window_h, screen_w)) return false;
    // The quarter turn the guest drew for the landscape it is told, and no
    // other: unscaled, the cosines nought.
    const bool right = near(a, 0.0) && near(b, 1.0) && near(c, -1.0) && near(d, 0.0);
    const bool left = near(a, 0.0) && near(b, -1.0) && near(c, 1.0) && near(d, 0.0);
    if (!(orientation == 3 && right) && !(orientation == 4 && left)) return false;
    // A panel of its own size, not the window's content turned to fill it.
    if (about(view_w, window_w) && about(view_h, window_h)) return false;
    if (about(view_w, window_h) && about(view_h, window_w)) return false;
    return view_w > 0 && view_h > 0;
}

// See the declaration.
bool isAnOrientationName(const char* name) {
    if (!name) return false;
    return strstr(name, "Portrait") != nullptr || strstr(name, "Landscape") != nullptr;
}

// See the declaration. By the end of the name for the two that are told
// apart that way, as every reader of the key takes them.
int interfaceOrientationNamed(const char* name) {
    if (!name) return 1;
    auto ends = [name](const char* with) {
        const size_t n = strlen(name), m = strlen(with);
        return n >= m && strcmp(name + n - m, with) == 0;
    };
    if (ends("LandscapeLeft")) return 4;    // UIInterfaceOrientationLandscapeLeft
    if (strstr(name, "Landscape")) return 3;  // UIInterfaceOrientationLandscapeRight
    if (ends("PortraitUpsideDown")) return 2;
    return 1;                               // UIInterfaceOrientationPortrait
}

// See the declaration. By the end of the name, as every reader of the array
// takes it: "Portrait" is the end of PortraitUpsideDown's neighbour only.
size_t launchOrientationAmong(const std::vector<std::string>& names) {
    auto ends = [](const std::string& s, const char* with) {
        const size_t n = strlen(with);
        return s.size() >= n && s.compare(s.size() - n, n, with) == 0;
    };
    if (names.empty() || !ends(names[0], "PortraitUpsideDown")) return 0;
    for (size_t i = 1; i < names.size(); ++i) {
        if (ends(names[i], "Portrait")) return i;
    }
    return 0;
}

// See the declaration. UIInterfaceOrientationPortrait is 1,
// PortraitUpsideDown 2, LandscapeRight 3 and LandscapeLeft 4.
bool aGuestOrientationIsHeard(int orientation) {
    static const bool left_unheard = [] {
        const char* v = getenv("IOS32_HEAR_LANDSCAPE_LEFT");
        return v && *v == '0';
    }();
    if (orientation == 4 && left_unheard) return false;
    return orientation >= 1 && orientation <= 4;
}

// See the declaration. The mask has a bit for each of the four orientations,
// 1 << orientation, and what a guest's method leaves above them is not read.
static bool everyBarOrientationIsHeard() {
    static const bool off = [] {
        const char* v = getenv("IOS32_BAR_REFUSED_BY_ROOT");
        return v && *v == '0';
    }();
    return off;
}

bool aSetOfTheBarDoesNothing(int orientation, double linked_sdk, int started) {
    return !everyBarOrientationIsHeard() && linked_sdk >= 6.0 && (started == 3 || started == 4) &&
           (orientation == 1 || orientation == 2);
}

bool aRootRefusesTheBarOrientation(int orientation, bool linked_before_6,
                                   unsigned long root_allows) {
    if (everyBarOrientationIsHeard() || linked_before_6 || orientation < 1 || orientation > 4) return false;
    const unsigned long named = root_allows & 0x1eul;
    return named != 0 && !(named & (1ul << orientation));
}

// See the declaration. isAQuarterTurnOneTooMany's question with one more
// answer: the same quarter turn, on bounds that are the window's transpose.
bool isARootTurnUIKitSetOutright(double a, double b, double c, double d, double tx, double ty,
                                 double view_w, double view_h,
                                 double window_w, double window_h) {
    if (isAQuarterTurnOneTooMany(a, b, c, d, tx, ty, view_w, view_h, window_w, window_h))
        return true;
    // The transpose is the same view with its sides the other way round, so
    // it is asked as that view -- and IOS32_TURN_TOO_MANY=0 keeps it too.
    return isAQuarterTurnOneTooMany(a, b, c, d, tx, ty, view_h, view_w, window_w, window_h);
}

// See the declaration.
bool isASizeUIKitsTurnWroteOver(double before_w, double before_h,
                                double after_w, double after_h) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TOLD_SIZE");
        return v && *v == '0';
    }();
    if (off) return false;
    if (!(before_w > 0) || !(before_h > 0)) return false;
    return !(std::fabs(after_w - before_w) < 0.5) || !(std::fabs(after_h - before_h) < 0.5);
}

// See the declaration.
bool isATouchCallback(const char* selector, const char* encoding) {
    static const char* const kFour[] = {"touchesBegan:withEvent:", "touchesMoved:withEvent:",
                                        "touchesEnded:withEvent:", "touchesCancelled:withEvent:"};
    bool named = false;
    for (const char* one : kFour) named = named || !strcmp(selector, one);
    return named && encodedArgType(encoding, 0) == '@' && encodedArgType(encoding, 1) == '@';
}

// See the declaration.
double popoverContentScale(double want_w, double want_h, double room_w, double room_h, bool scrolls) {
    static const bool off = [] {
        const char* v = getenv("IOS32_POPOVER_FIT");
        return v && *v == '0';
    }();
    if (off || !(want_w > 0) || !(want_h > 0) || !(room_w > 0) || !(room_h > 0)) return 1;
    const double across = std::min(1.0, room_w / want_w);
    return scrolls ? across : std::min(across, room_h / want_h);
}

// See the declaration.
bool transitionsAreMadeAtOnce(double linked_sdk) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TRANSITIONS_AT_ONCE");
        return v && *v == '0';
    }();
    return !off && linked_sdk < 8.0;
}

static bool firstViewsAreLeft() {
    static const bool off = [] {
        const char* v = getenv("IOS32_FIRST_VIEW_OUTRIGHT");
        return v && *v == '0';
    }();
    return off;
}

// Whether a view is of a size, or of that less a status bar along one side.
static bool isThatSizeOrABarLess(double view_w, double view_h, double w, double h) {
    const double less_w = w - view_w, less_h = h - view_h;
    const bool whole_w = std::fabs(less_w) < 0.5, whole_h = std::fabs(less_h) < 0.5;
    return (whole_w && less_h > -0.5 && less_h < 20.5) || (whole_h && less_w > -0.5 && less_w < 20.5);
}

// See the declaration.
bool aFirstViewIsSetOutright(double a, double b, double c, double d, double tx, double ty,
                             double view_w, double view_h, double window_w, double window_h) {
    if (firstViewsAreLeft() || !(window_w > 0) || !(window_h > 0)) return false;
    auto near = [](double x, double y) { return std::fabs(x - y) < 1e-3; };
    const bool level = near(a, 1) && near(b, 0) && near(c, 0) && near(d, 1) && near(tx, 0) && near(ty, 0);
    if (!level) return true;
    return !isThatSizeOrABarLess(view_w, view_h, window_w, window_h) &&
           !isThatSizeOrABarLess(view_w, view_h, window_h, window_w);
}

// See the declaration.
bool aLevelViewLiesAcross(double view_w, double view_h, double window_w, double window_h) {
    return !firstViewsAreLeft() && window_w > 0 && window_h > window_w && view_w > view_h &&
           isThatSizeOrABarLess(view_w, view_h, window_h, window_w);
}

// See the declaration. The size is isASizeUIKitsTurnWroteOver's question; the
// centre is asked the same way round, so a coordinate that is no number
// counts as moved. A view of the same size in the same place is asked for
// what that function refuses outright -- the switch, and a view that had no
// size -- by a size no view has.
bool isAFrameUIKitsTurnWroteOver(double before_w, double before_h,
                                 double before_cx, double before_cy,
                                 double after_w, double after_h,
                                 double after_cx, double after_cy) {
    if (isASizeUIKitsTurnWroteOver(before_w, before_h, after_w, after_h)) return true;
    if (!isASizeUIKitsTurnWroteOver(before_w, before_h, -1.0, -1.0)) return false;
    return !(std::fabs(after_cx - before_cx) < 0.5) || !(std::fabs(after_cy - before_cy) < 0.5);
}

// See the declaration.
bool guestStatusBarFrame(bool hidden, unsigned screen_w, unsigned screen_h, int orientation,
                         bool follows, float out[4]) {
    static const bool off = [] {
        const char* v = getenv("IOS32_STATUS_BAR_FRAME");
        return v && *v == '0';
    }();
    if (off) return false;
    constexpr float kBar = 20.0f;
    const float w = static_cast<float>(screen_w), h = static_cast<float>(screen_h);
    out[0] = out[1] = out[2] = out[3] = 0.0f;
    if (hidden) return true;
    // The screen stayed upright under a turned interface only before iOS 8,
    // and only an upright screen has a side for the bar to lie down.
    const bool upright_screen = !follows && screen_w < screen_h;
    if (upright_screen && orientation == 3) {         // LandscapeRight
        out[0] = w - kBar; out[2] = kBar; out[3] = h;
    } else if (upright_screen && orientation == 4) {  // LandscapeLeft
        out[2] = kBar; out[3] = h;
    } else if (upright_screen && orientation == 2) {  // PortraitUpsideDown
        out[1] = h - kBar; out[2] = w; out[3] = kBar;
    } else {
        out[2] = w; out[3] = kBar;
    }
    return true;
}

// See the declaration.
uint64_t guestBoolAsThisSides(uint64_t raw) {
    static const bool off = [] {
        const char* v = getenv("IOS32_GUEST_BOOL");
        return v && *v == '0';
    }();
    if (off) return static_cast<uint32_t>(raw);
    return (raw & 0xff) != 0 ? 1 : 0;
}

// See the declaration.
bool isTheUprightScreenOfALandscapeHolder(double frame_w, double frame_h,
                                          double holder_w, double holder_h) {
    auto about = [](double x, double y) { return std::fabs(x - y) < 0.5; };
    if (holder_h <= 0 || holder_w <= holder_h + 0.5) return false;
    return about(frame_w, holder_h) && about(frame_h, holder_w);
}

// See the declaration. Pure but for the switch.
bool theUprightBoxOfALevelContentView(double bounds_w, double bounds_h,
                                      double holder_w, double holder_h,
                                      double off_x, double off_y, float out[4]) {
    static const bool off = [] {
        const char* v = getenv("IOS32_UPRIGHT_ROOT_FRAME");
        return v && *v == '0';
    }();
    if (off) return false;
    auto about = [](double x, double y) { return std::fabs(x - y) < 0.5; };
    if (!std::isfinite(bounds_w) || !std::isfinite(bounds_h) || !std::isfinite(off_x) ||
        !std::isfinite(off_y))
        return false;
    if (holder_h <= 0 || holder_w <= holder_h + 0.5) return false;
    if (!about(bounds_w, holder_w) || !about(bounds_h, holder_h)) return false;
    if (!about(off_x, 0) || !about(off_y, 0)) return false;
    out[0] = 0.0f;
    out[1] = 0.0f;
    out[2] = static_cast<float>(holder_h);
    out[3] = static_cast<float>(holder_w);
    return true;
}

// See the declaration.
bool aHolderIsItsWindowsSize(double holder_w, double holder_h, double window_w,
                             double window_h) {
    auto about = [](double x, double y) { return std::fabs(x - y) < 0.5; };
    return (about(holder_w, window_w) && about(holder_h, window_h)) ||
           (about(holder_w, window_h) && about(holder_h, window_w));
}

// See the declaration.
bool presentationHasNoWayUp(unsigned long supported, long orientation) {
    // UIInterfaceOrientationMask's bit for an orientation is one shifted by
    // it: Portrait 1, PortraitUpsideDown 2, LandscapeRight 3, LandscapeLeft 4.
    if (orientation < 1 || orientation > 4) return true;
    return (supported & (1ul << orientation)) == 0;
}

// See the declaration.
long orientationTurnedFrom(bool turned_before, long previous, long now) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TURNED_FROM");
        return v && *v == '0';
    }();
    if (off) return now;
    // UIInterfaceOrientationPortrait is 1, and LandscapeLeft, the last, 4.
    if (!turned_before || previous < 1 || previous > 4) return 1;
    return previous;
}

// See the declaration.
bool isATurnToldAlready(long* turned_to, char call, long to) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TURN_TOLD_TWICE");
        return v && *v == '1';
    }();
    if (off || *turned_to == 0) return false;
    if (call == 'w') {
        const long in = *turned_to < 0 ? -*turned_to : *turned_to;
        *turned_to = to == in ? -in : 0;
        return to == in;
    }
    if (*turned_to > 0) return false;
    if (call == 'd') *turned_to = -*turned_to;
    return true;
}

// See the declaration.
char callOfATurn(const char* selector) {
    static constexpr struct { std::string_view name; char call; } kCalls[] = {
        {"willRotateToInterfaceOrientation:duration:", 'w'},
        {"willAnimateRotationToInterfaceOrientation:duration:", 'a'},
        {"didRotateFromInterfaceOrientation:", 'd'},
        {"willAnimateFirstHalfOfRotationToInterfaceOrientation:duration:", 'f'},
        {"didAnimateFirstHalfOfRotationToInterfaceOrientation:", 'b'},
        {"willAnimateSecondHalfOfRotationFromInterfaceOrientation:duration:", 's'},
        {"viewWillTransitionToSize:withTransitionCoordinator:", 'z'},
        {"willTransitionToTraitCollection:withTransitionCoordinator:", 't'},
    };
    if (!selector) return 0;
    const std::string_view asked = selector;
    for (const auto& one : kCalls)
        if (asked == one.name) return one.call;
    return 0;
}

static bool turnToldTwice() {
    static const bool on = [] {
        const char* v = getenv("IOS32_TURN_TOLD_TWICE");
        return v && *v == '1';
    }();
    return on;
}

// See the declaration.
bool TurnTeller::keepsSizes() { return !turnToldTwice(); }

// See the declaration.
bool TurnTeller::keeps(const void* controller, char call, bool guests_own) {
    if (turnToldTwice()) return false;
    if (telling_) return !told_.insert({controller, call}).second;
    if (guests_own) return false;
    if (call == 'w') {
        if (!followed_) begun_.insert(controller);
        return followed_;
    }
    if (begun_.count(controller)) {
        if (call == 'd') begun_.erase(controller);
        return false;
    }
    return call == 'd' ? heard_ : followed_;
}

// See the declaration.
bool rotatesAfterLaunch() {
    static const bool on = [] {
        const char* v = getenv("IOS32_ROTATE_AFTER_LAUNCH");
        return !(v && *v == '0');
    }();
    return on;
}

// See the declaration. The masks are UIInterfaceOrientationMask's bits,
// spelled as numbers because this file is built for a host with no UIKit:
// Portrait 1 << 1, PortraitUpsideDown 1 << 2, LandscapeRight 1 << 3 and
// LandscapeLeft 1 << 4.
unsigned orientationsTheGuestTurnsTo(const TurnRule& rule) {
    constexpr unsigned kAll = 0x1e, kUpsideDown = 1u << 2;
    const int told = rule.told >= 1 && rule.told <= 4 ? rule.told : 1;
    const unsigned now = 1u << told;
    if (!rotatesAfterLaunch()) return now;
    // Turned its own world: nothing of UIKit's turned it, and what it would
    // do if it were told cannot be seen. Told nothing.
    if (rule.turned_by_launcher) return now;
    if (!rule.has_controller) return now;
    unsigned allows;
    if (rule.sdk < 6.0) {
        // The controller's question was the whole of it before iOS 6.
        allows = rule.accepts;
    } else {
        if (!rule.autorotates) return now;
        unsigned app = rule.for_window ? rule.for_window : rule.plist;
        if (!(app & kAll)) app = kAll;
        allows = app & rule.supported;
    }
    allows &= kAll;
    if (!rule.pad) allows &= ~kUpsideDown;
    return allows | now;
}

// See the declaration.
std::vector<TurnStep> stepsOfATurn(bool allowed, bool turned_by_launcher, int from, int to, double sdk) {
    std::vector<TurnStep> steps;
    if (!rotatesAfterLaunch() || to < 1 || to > 4 || from == to) return steps;
    const auto wide = [](int o) { return o == 3 || o == 4; };
    if (turned_by_launcher || !allowed) return steps;
    const bool shape = from >= 1 && from <= 4 && wide(from) != wide(to);
    steps = {TurnStep::kDevice, TurnStep::kQuestion, TurnStep::kWillRotate,
             TurnStep::kWillChangeBar, TurnStep::kBar};
    if (shape && sdk >= 8.0) steps.push_back(TurnStep::kShape);
    steps.push_back(TurnStep::kDidChangeBar);
    if (shape && sdk < 8.0) steps.push_back(TurnStep::kShape);
    steps.insert(steps.end(), {TurnStep::kWillAnimate, TurnStep::kDeviceNotification,
                               TurnStep::kDidRotate});
    return steps;
}

// See the declaration.
int turnAtTheLaunchFor(unsigned plist, bool all_four, int first, int held, bool as_pad,
                       bool host_pad) {
    if (!rotatesAfterLaunch() || first != 1 || held < 2 || held > 4) return 0;
    if (held == 2 && !host_pad) return 0;
    if (!(plist & 0x18u)) return 0;
    if (all_four && !as_pad) return 0;
    if (!(plist & (1u << held))) return 0;
    return held;
}

// See the declaration. Upright and upside down are 1 and 2,
// LandscapeRight and LandscapeLeft 3 and 4.
bool accelerationIsTurnedHalfRound(int told, int scene) {
    if (!rotatesAfterLaunch() || told == scene) return false;
    const auto pair = [](int o) { return o == 1 || o == 2 ? 1 : o == 3 || o == 4 ? 3 : 0; };
    return pair(told) != 0 && pair(told) == pair(scene);
}

// See the declaration.
bool aSelfTurnedViewIsToldTheTurn(double a, double b, double c, double d, bool marked, bool undone,
                                  bool in_the_window, bool root, bool first, bool presented,
                                  bool child) {
    // A quarter turn of either sign, whatever it was moved by: (0, 1, -1, 0)
    // or (0, -1, 1, 0).
    const bool quarter = fabs(a) < 1e-3 && fabs(d) < 1e-3 && fabs(fabs(b) - 1) < 1e-3 &&
                         fabs(b + c) < 1e-3;
    if (!undone && (!quarter || marked)) return true;
    if (!in_the_window) return true;
    return root || first || presented || child;
}

// See the declaration. UIInterfaceOrientationLandscapeRight is 3 and
// LandscapeLeft 4.
long landscapeARefusingControllerIsHeldIn(long named, bool accepts_other,
                                          bool accepts_upright) {
    static const bool off = [] {
        const char* v = getenv("IOS32_OTHER_LANDSCAPE");
        return v && *v == '0';
    }();
    if (off) return 0;
    if (named != 3 && named != 4) return 0;
    if (!accepts_other || accepts_upright) return 0;
    return named == 3 ? 4 : 3;
}

// See the declaration. (0, 1, -1, 0) or (0, -1, 1, 0), at any scale.
bool subviewsAreLaidOnTheirSide(const double (*turns)[6], size_t count, double across,
                                int orientation) {
    static const bool off = [] {
        const char* v = getenv("IOS32_LAID_BY_HAND");
        return v && *v == '0';
    }();
    if (off || !count) return false;
    for (size_t i = 0; i < count; ++i) {
        const double* const t = turns[i];
        if (fabs(t[0]) > 1e-3 || fabs(t[3]) > 1e-3) return false;
        if (fabs(t[1]) < 0.1 || fabs(t[2]) < 0.1 || (t[1] > 0) == (t[2] > 0)) return false;
        const bool clockwise = orientation == 3 || (orientation != 4 && turns[0][1] > 0);
        if ((t[1] > 0) != clockwise) return false;
        if (fabs(t[2]) * t[5] > across + 0.5 && fabs(t[1]) * t[4] < across + 0.5) return false;
    }
    return true;
}

// See the declaration.
UprightModal aPortraitModalOnALandscapeScreen(long orientation, bool refuses_landscape,
                                              double a, double b, double c, double d,
                                              double tx, double ty,
                                              double view_w, double view_h,
                                              double holder_w, double holder_h) {
    const UprightModal kept{view_w, view_h, 0, false};
    static const bool off = [] {
        const char* v = getenv("IOS32_PORTRAIT_MODAL");
        return v && *v == '0';
    }();
    if (off || !refuses_landscape) return kept;
    // UIInterfaceOrientationLandscapeRight is 3 and LandscapeLeft 4.
    if (orientation != 3 && orientation != 4) return kept;
    const bool level = fabs(a - 1) < 1e-6 && fabs(b) < 1e-6 && fabs(c) < 1e-6 &&
                       fabs(d - 1) < 1e-6 && fabs(tx) < 1e-6 && fabs(ty) < 1e-6;
    if (!level) return kept;
    if (!(holder_w > holder_h + 0.5)) return kept;
    auto about = [](double p, double q) { return fabs(p - q) < 0.5; };
    const bool as_presented = about(view_w, holder_w) && about(view_h, holder_h);
    const bool upright_already = about(view_w, holder_h) && about(view_h, holder_w);
    if (!as_presented && !upright_already) return kept;
    return UprightModal{holder_h, holder_w, orientation == 3 ? -1 : 1, true};
}

// See the declaration. UIInterfaceOrientationMask's bits, spelled as numbers
// because this file is built for a host with no UIKit in it too: Portrait is
// 1 << 1, PortraitUpsideDown 1 << 2, LandscapeRight 1 << 3 and LandscapeLeft
// 1 << 4.
unsigned long landscapeARootHoldsItsAppTo(unsigned long plist, unsigned long root) {
    constexpr unsigned long kUpright = (1ul << 1) | (1ul << 2);
    constexpr unsigned long kLandscape = (1ul << 3) | (1ul << 4);
    plist &= kUpright | kLandscape;
    if (!(plist & kUpright) || !(plist & kLandscape)) return 0;
    if (plist == (kUpright | kLandscape)) return 0;
    const unsigned long both = plist & root;
    if (!both || (both & kUpright)) return 0;
    return both;
}

// See the declaration.
bool aGuessedLandscapeIsTheGuestsOwnTurn(bool linked_before_6, bool starts_upright,
                                         bool said_landscape, bool accepts_portrait,
                                         bool accepts_other_landscape) {
    static const bool off = [] {
        const char* v = getenv("IOS32_OWN_TURN");
        return v && *v == '0';
    }();
    if (off) return false;
    return linked_before_6 && starts_upright && said_landscape && accepts_portrait &&
           !accepts_other_landscape;
}

// See the declaration.
bool aPresentersTurnIsPutBack(double kept_a, double kept_b, double kept_c, double kept_d,
                              double kept_w, double kept_h,
                              double now_a, double now_b, double now_c, double now_d,
                              double now_w, double now_h, bool guest_set_it_since) {
    static const bool off = [] {
        const char* v = getenv("IOS32_KEEP_PRESENTER_TURN");
        return v && *v == '0';
    }();
    if (off || guest_set_it_since) return false;
    // A quarter turn of either sign: (0, 1, -1, 0) or (0, -1, 1, 0).
    const bool quarter = fabs(kept_a) < 1e-3 && fabs(kept_d) < 1e-3 &&
                         fabs(fabs(kept_b) - 1) < 1e-3 && fabs(kept_b + kept_c) < 1e-3;
    if (!quarter) return false;
    const bool level = fabs(now_a - 1) < 1e-3 && fabs(now_b) < 1e-3 && fabs(now_c) < 1e-3 &&
                       fabs(now_d - 1) < 1e-3;
    const bool still = fabs(now_a - kept_a) < 1e-3 && fabs(now_b - kept_b) < 1e-3 &&
                       fabs(now_c - kept_c) < 1e-3 && fabs(now_d - kept_d) < 1e-3;
    if (!level && !still) return false;
    if (!(kept_w > 0) || !(kept_h > 0) || fabs(kept_w - kept_h) < 0.5) return false;
    return fabs(now_w - kept_h) < 0.5 && fabs(now_h - kept_w) < 0.5;
}

// See the declaration.
ViewsTurn whoseTurnAControllersViewIs(bool linked_before_6, bool linked_before_8, bool root,
                                      bool adopted, bool presented) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TURN_ADOPTED");
        return v && *v == '0';
    }();
    if (off) return root || !linked_before_6 ? ViewsTurn::kUIKits : ViewsTurn::kTheErasQuestion;
    if (!linked_before_8) return ViewsTurn::kUIKits;
    if (root && !adopted) {
        static const bool root_off = [] {
            const char* v = getenv("IOS32_TURN_REFUSED_ROOT");
            return v && *v == '0';
        }();
        return linked_before_6 || root_off ? ViewsTurn::kUIKits
                                           : ViewsTurn::kTheLaterQuestion;
    }
    if (linked_before_6) return ViewsTurn::kTheErasQuestion;
    return presented ? ViewsTurn::kUIKits : ViewsTurn::kNobodys;
}

// See the declaration.
ShownTurn aShownWindowIsTurnedNow(bool turns_itself, bool landscape_is_a_guess,
                                  bool declares_no_orientation, bool linked_before_6) {
    static const bool off = [] {
        const char* v = getenv("IOS32_TURN_AS_SHOWN");
        return v && *v == '0';
    }();
    if (turns_itself) {
        if (landscape_is_a_guess) return ShownTurn::kGuess;
        return linked_before_6 && !off ? ShownTurn::kInItsTurnedWindow : ShownTurn::kWaits;
    }
    if (!declares_no_orientation || !linked_before_6) return ShownTurn::kWaits;
    return off ? ShownTurn::kWaits : ShownTurn::kHeldSideways;
}

// See the declaration.
bool aViewIsTurnedAsItGoesIntoItsWindow(bool turns_itself, bool landscape_is_a_guess,
                                        bool declares_no_orientation, bool linked_before_6) {
    if (aShownWindowIsTurnedNow(turns_itself, landscape_is_a_guess, declares_no_orientation,
                                linked_before_6) == ShownTurn::kInItsTurnedWindow)
        return true;
    static const bool off = [] {
        const char* v = getenv("IOS32_TURN_AS_SHOWN");
        return v && *v == '0';
    }();
    return !off && turns_itself && landscape_is_a_guess && !declares_no_orientation &&
           linked_before_6;
}

// See the declaration.
bool aViewIsTurnedUnlessItTakesPortrait(bool turns_itself, bool declares_no_orientation,
                                        bool linked_before_6) {
    return aShownWindowIsTurnedNow(turns_itself, false, declares_no_orientation,
                                   linked_before_6) == ShownTurn::kHeldSideways;
}

// See the declaration.
bool modalTurnHasWaitedLongEnough(uint64_t waited_ms) { return waited_ms >= kModalTurnWaitMs; }

// See the declaration.
size_t viewsToBringBackAbove(const uintptr_t* before, size_t n_before, const uintptr_t* now,
                             const bool* furniture, size_t n_now, size_t container,
                             size_t* out) {
    if (!now || !out || container >= n_now) return 0;
    auto wasThere = [&](uintptr_t v) {
        for (size_t i = 0; before && i < n_before; ++i)
            if (before[i] == v) return true;
        return false;
    };
    size_t count = 0;
    bool under = false;
    for (size_t i = 0; i < n_now; ++i) {
        if (i == container || (furniture && furniture[i]) || wasThere(now[i])) continue;
        out[count++] = i;
        under = under || i < container;
    }
    return under ? count : 0;
}

// See the declaration.
bool filmTapShowsDone(long control_style, long control_mode, bool own_window) {
    if (control_style == 2) return true;
    return own_window && control_mode == 0 && control_style != 0;
}

// See the declaration.
bool filmTakesTheScreen(int sdk, bool asked, bool held, bool own_window) {
    static const bool off = [] {
        const char* v = getenv("IOS32_FILM_FULLSCREEN");
        return v && *v == '0';
    }();
    if (off || !asked || held || own_window) return false;
    return sdk >= 302;
}

// See the declaration. UIInterfaceOrientationLandscapeRight is 3 and
// LandscapeLeft 4.
int filmTurnInItsWindow(int sdk, int host_orientation, double guest_turn_degrees, int named) {
    static const bool off = [] {
        const char* v = getenv("IOS32_FILM_LANDSCAPE_RIGHT");
        return v && *v == '0';
    }();
    if (off || host_orientation < 1 || host_orientation > 4) return 0;
    double way = 0;
    if (host_orientation > 2) {
        if (sdk >= 300) return 0;
        way = host_orientation == 4 ? 180 : 0;
    } else {
        if (sdk >= 302) return 0;
        // What is upright to each orientation, seen on an upright display.
        static constexpr double kSeen[] = {90, 0, 180, 90, 270};
        way = kSeen[named >= 1 && named <= 4 ? named : 0] + (host_orientation == 2 ? 180 : 0);
    }
    const long turn = lround(way + guest_turn_degrees) % 360;
    return static_cast<int>(turn < 0 ? turn + 360 : turn);
}

// See the declaration. By name and not by class, because this file is built
// for a host with no UIKit in it too.
bool answersOnlyTheGuestsRecognizers(const char* const* class_names, size_t count) {
    static const bool off = [] {
        const char* v = getenv("IOS32_GUEST_RECOGNIZERS");
        return v && *v == '0';
    }();
    if (off || !class_names) return false;
    bool control = false;
    for (size_t i = 0; i < count; ++i) {
        const char* n = class_names[i];
        if (!n) continue;
        if (strcmp(n, "UITextField") == 0) return false;
        if (strcmp(n, "UIControl") == 0) control = true;
    }
    return control;
}

std::string describeEncoding(const char* enc) {
    Trampoline t{};
    t.encoding = enc;
    // Zero, not two: a fixture is a type or a fragment as often as it is a
    // whole method, and "too few arguments" is not what is being asked.
    if (!prepareTrampoline(&t, 0)) return "refused";

    auto describe = [](const ArgType& a, const std::vector<Field>& fields) {
        if (fields.empty()) {
            char buf[32];
            snprintf(buf, sizeof buf, "%u", a.guest_size);
            return std::string(buf);
        }
        std::string s = "{";
        for (const Field& f : fields) s.push_back(f.kind);
        char buf[32];
        snprintf(buf, sizeof buf, "}/%u/%u", guestStructSize(fields),
                 nativeStructSize(fields));
        return s + buf;
    };

    std::string out = "ok ret=" + describe(t.shape->ret, t.shape->ret_fields);
    for (size_t i = 0; i < t.shape->args.size(); ++i) {
        out += " a" + std::to_string(i) + "=" +
               describe(t.shape->args[i], t.shape->arg_fields[i]);
    }
    if (t.closure) ffi_closure_free(t.closure);
    return out;
}

// Where the guest was when a raise last left a callGuest on this thread; see
// the catch there and trampolineEntry.
static thread_local std::string g_raise_guest_where;

// Set for the one callGuest a callGuestPointer makes, and taken at its door so
// that a refusal cannot leave it set for whatever is called next.
static thread_local bool t_call_by_pointer = false;

// Which session this thread's guest signal state is of, as serial() counts
// them. A host thread outlives a session -- the main thread is every
// session's, and a framework's thread that calls back can be -- and what an
// earlier session left on one is that session's: a mark standing for a
// handler nothing will leave now, and a siginfo and a context in its heap.
// Put down at the first call of a session on the thread; see makeGuestCall.
static thread_local uint64_t t_signal_session = 0;

namespace {
// A guest signal handler's mark (ObjCBridge::in_signal_handler_) as a call
// into the guest found it, put back however the call ends. See makeGuestCall.
class SignalHandlerMark {
public:
    SignalHandlerMark(int& mark, const uint32_t& fault_pc)
        : mark_(mark), was_(mark), raised_(ObjCBridge::raisedSignals()), fault_pc_(fault_pc) {}
    ~SignalHandlerMark() {
        ObjCBridge::dropRaisedSignals(raised_);
        if (mark_ && !was_) {
            static std::atomic<uint32_t> said{0};
            if (said.fetch_add(1, std::memory_order_relaxed) < 8) {
                NSLog(@"ios32: the guest's handler for the signal at %#x was left by "
                      @"neither sigreturn nor longjmp; it ends with the call it ran in",
                      fault_pc_);
            }
        }
        mark_ = was_;
    }
    SignalHandlerMark(const SignalHandlerMark&) = delete;
    SignalHandlerMark& operator=(const SignalHandlerMark&) = delete;

private:
    int& mark_;
    const int was_;
    const size_t raised_;
    const uint32_t& fault_pc_;
};
}  // namespace

// The callback budget in force: kCallbackBudget, or what IOS32_CALLBACK_BUDGET
// names in guest steps, read once. The variable is there so the backstop can
// be reached by a test in less than four thousand million steps.
static uint64_t callbackBudget() {
    static const uint64_t budget = [] {
        const char* v = getenv("IOS32_CALLBACK_BUDGET");
        const unsigned long long n = v ? strtoull(v, nullptr, 0) : 0;
        return n ? static_cast<uint64_t>(n) : kCallbackBudget;
    }();
    return budget;
}

bool ObjCBridge::callGuestPointer(uint32_t ptr, const std::vector<uint32_t>& core,
                                  const std::vector<uint32_t>& stack, uint64_t* result,
                                  std::string* why) {
    t_call_by_pointer = true;
    return callGuest(ptr, core, stack, result, why);
}

bool guestInfoHoldOn() {
    static const bool on = [] {
        const char* v = getenv("IOS32_CF_CONTEXT_HOLD");
        return !(v && v[0] == '0');
    }();
    return on;
}

// A guest context's retain or release, for CoreFoundation; see
// guest_info_hold.h. A refusal once the session is over is what every
// callout of a session's objects meets after it -- the session's end
// invalidates its timers, and the table's references go with it -- and is
// not said.
bool ObjCBridge::callGuestInfoFunction(uint32_t fn, uint32_t info, const char* what,
                                       uint32_t* answer) {
    if (!fn) return false;
    uint64_t answered = 0;
    std::string why;
    if (callGuestPointer(fn, {info}, {}, &answered, &why)) {
        if (answer) *answer = static_cast<uint32_t>(answered);
        return true;
    }
    static std::atomic<uint32_t> said{0};
    if (!shut_down_ && !died_ && said.fetch_add(1, std::memory_order_relaxed) < 8) {
        NSLog(@"ios32: a CoreFoundation context's %s callback %#x, for info %#x, FAILED: %s",
              what, fn, info, why.c_str());
    }
    return false;
}

bool callGuestInfo(ObjCBridge* bridge, uint32_t fn, uint32_t info, const char* what,
                   uint32_t* answer) {
    return bridge && bridge->callGuestInfoFunction(fn, info, what, answer);
}

// A release of a timer's, an observer's or a descriptor's info, asked for
// where CoreFoundation may hold a lock of its own: entered from the main
// queue, as every callout of a session is entered, and refused once the
// session is over. See guest_info_hold.h.
void releaseGuestInfoLater(ObjCBridge* bridge, uint32_t fn, uint32_t info) {
    if (!bridge || !fn) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        bridge->callGuestInfoFunction(fn, info, "release", nullptr);
    });
}

bool guestInfoKeepsTheRecord(const GuestInfoHold& hold, bool asked, uint32_t answered,
                             uint32_t info) {
    if (asked && hold.held && answered == info) return true;
    // A client with no release has nothing that would free a copy: one is made
    // only to hand the callback another info than the record's.
    return !hold.release && (!asked || answered == info);
}

void guestInfoHoldDropped(ObjCBridge* bridge, std::atomic<int>& holds, const GuestInfoHold& hold,
                          uint32_t info) {
    if (holds.fetch_sub(1, std::memory_order_acq_rel) != 1) return;
    if (hold.held) releaseGuestInfoLater(bridge, hold.release, info);
}

static std::atomic<long> g_guest_info_copies{0};

long guestInfoCopiesAlive() { return g_guest_info_copies.load(std::memory_order_relaxed); }

void noteGuestInfoCopy(int change) {
    g_guest_info_copies.fetch_add(change, std::memory_order_relaxed);
}

void retainGuestInfoOnce(ObjCBridge* bridge, GuestInfoHold& hold, uint32_t& info) {
    hold.retained = true;
    if (!hold.retain) return;
    uint32_t answered = 0;
    hold.held = callGuestInfo(bridge, hold.retain, info, "retain", &answered);
    if (hold.held) info = answered;
}

// One call into the guest is a GuestCalls of one: the prologue, the call and
// the epilogue, which is what callGuest always was. See GuestCalls.
bool ObjCBridge::callGuest(uint32_t addr, const std::vector<uint32_t>& core,
                           const std::vector<uint32_t>& stack, uint64_t* result,
                           std::string* why) {
    const bool by_pointer = std::exchange(t_call_by_pointer, false);
    GuestCalls calls(*this, addr, by_pointer, why);
    const bool answered = calls.call(core, stack, result);
    calls.finish();
    return answered;
}

// The prologue of a call into the guest, or of a run of them: the questions
// asked at the door, a call slice, the interpreter, and this thread's turn
// named as the one inside. False, with the reason in `why`, for a refusal.
//
// The other door into the bridge, the one native code comes in by. What is
// behind it is the same state a trap reaches -- the call slices, the nesting
// depth, the live interpreter -- so it is the same section: GuestCalls holds
// a BridgeSection for its whole length, which is this one.
//
// It covers the prologue and the epilogue and *not* the guest run between
// them: see GuestRun in makeGuestCall. It is the marshalling either side of
// this call that needs it -- trampolineCall's out_slots, the struct-return
// slices, the handle table -- and the caller is usually holding it already
// for exactly that, so this is one thread-local load in the app.
bool ObjCBridge::beginGuestCalls(GuestCalls& c) {
    const uint32_t addr = c.addr_;
    std::string* const why = c.why_;
    // A finished session still owns UIKit objects -- a display link, a queued
    // block, a view still in a hierarchy -- and any of them can call in after
    // the launcher has moved on. Their guest is gone; refusing here is what
    // makes stopping an app survivable.
    if (shut_down_) {
        if (why) *why = "session has been shut down";
        return false;
    }
    // And the same refusal for the moments between a guest dying and the host
    // getting round to taking it away. Its memory is intact -- that is what
    // the callbacks below need -- but its own state is not: it faulted part
    // way through something, and running the next callback on top of that is
    // how one fault becomes a second one somewhere less recoverable.
    if (died_) {
        if (why) *why = "the guest has stopped";
        return false;
    }
    // A stop asked for inside this call and still standing when it ends has
    // lost its asker: a collector lifts its stops before it returns, and a
    // call that did not was cut where it stood -- an abort, a fault -- or is
    // a guest that means the stop to outlast it. Either way nobody is at work
    // on lifting it, and the bound on it starts to run. See
    // stopAskerAtWork; the count is this context's own. Put back when each
    // call of a GuestCalls ends, and when the GuestCalls goes.
    c.asked_ = &stopsAskedBy(stopAsker());
    c.asked_before_ = c.asked_->load(std::memory_order_acquire);
    // Not `current_`: this asks whether the session has a guest running at
    // all, and the calling thread may be a framework's own, which has never
    // trapped and so has no interpreter of its own to name. See session_live_.
    if (!img_ || !session_live_.load(std::memory_order_relaxed)) {
        if (why) *why = "no interpreter context";
        return false;
    }
    int slot = claimCallSlot();
    // None left, on a thread that can wait for one: see waitForCallSlot. The
    // session may have ended while it waited, and the questions asked at the
    // door are asked again.
    if (slot < 0) {
        slot = waitForCallSlot(addr);
        if (slot >= 0 && (shut_down_ || died_ || !img_ ||
                          !session_live_.load(std::memory_order_relaxed))) {
            releaseCallSlot(slot);
            if (why) *why = shut_down_ ? "session has been shut down"
                                       : "the guest has stopped";
            return false;
        }
    }
    if (slot < 0) {
        if (why) *why = "guest re-entry too deep";
        // Who has them, the first few times: "too deep" is a count, and launch
        // blocks can be refused with no nesting in sight. The slices are
        // claimed and not counted, so a call that parked on a thread of its own
        // holds one for as long as it is parked.
        if (slots_full_said_ < 3) {
            ++slots_full_said_;
            const double now = CFAbsoluteTimeGetCurrent();
            NSLog(@"ios32: no call slice left for a call into %#x; held by:", addr);
            for (uint32_t i = 0; i < kCallStackDepth; ++i) {
                if (!(call_slots_ & (uint64_t(1) << i))) continue;
                const SlotUse& use = slot_use_[i];
                NSLog(@"ios32:   slice %u: entered %#x on %s thread %llu %.1f s ago",
                      i, use.entry, use.main ? "the main" : "a",
                      (unsigned long long)use.thread, now - use.since);
            }
        }
        return false;
    }

    // A callback is allowed to run for a long time, because some of them
    // legitimately do: unarchiving the nib decodes the launch images, and
    // _create_png_image_raw on a 640x960 PNG is tens of millions of guest
    // instructions with no bridge call in it to break the run up. When the
    // budget was fifty million that decode was cut off half-finished, the
    // object it belonged to came back nil, and the view controller then sent
    // startAnimation to nothing -- a black screen for the whole run, with the
    // only trace being one FAILED line eight hundred lines up the log. The
    // budget is a runaway backstop, not a scheduling quantum; the livelock
    // reporter is what actually finds a stuck guest. It also has to be far
    // above what a compiled call charges: entering compiled code bills 400
    // steps at once, so the same work counts for orders of magnitude more than
    // it did under the interpreter.
    Interpreter& nested = c.nested_.emplace(*img_, memory_, loader_);
    // FPSCR: the thread's. A callback on a thread the guest is on -- a
    // framework calling back from inside a call the guest made -- has the
    // FPSCR that guest code had, as the device's framework called back under
    // the caller's; one on a thread of the host's alone starts as an iPhone
    // starts a thread, the Interpreter's own, with no flag raised (cleared
    // where its first call is made: makeGuestCall).
    if (fpMode() && current_ && fpMutation() != FpMutation::Inherit) nested.cpu().fpscr = current_->cpu().fpscr;
    // A slice of its own, claimed for the length of the calls. Independent of
    // wherever the caller's sp happens to be, which is the point: see
    // kCallStackBase. See claimCallSlot for why it is claimed and not counted.
    c.slot_ = slot;
    c.top_ = callSlotTopLive(static_cast<uint32_t>(slot));

    c.saved_ = current_;
    c.saved_slot_ = call_slot_;
    current_ = &nested;
    call_slot_ = slot;
    depth_.fetch_add(1, std::memory_order_relaxed);
    ++calls_here_;
    {
        // See slot_use_: what keeps a session from letting go at its stop.
        SlotUse& use = slot_use_[slot];
        uint64_t tid = 0;
        pthread_threadid_np(nullptr, &tid);
        use.entry = addr;
        use.thread = tid;
        use.main = pthread_main_np() != 0;
        use.since = CFAbsoluteTimeGetCurrent();
        use.holder = turn_holder_.load(std::memory_order_relaxed);
    }
    // Whether this thread was in no call into the guest when these began:
    // where a callGuest's epilogue pumped the audio at its end, and so did
    // the one of every comparison a sort made. See makeGuestCall.
    c.outermost_here_ = calls_here_ == 1;
    // The exceptions in flight now: more at the destructor is a throw
    // leaving through the calls. See leaveGuestCalls.
    c.exceptions_ = std::uncaught_exceptions();
    return true;
}

// One call of a GuestCalls: its arguments, its run, and what it answered.
// A call that does not return ends the GuestCalls there, with the epilogue
// and what callGuest answered for that stop: see endGuestCalls.
bool ObjCBridge::makeGuestCall(GuestCalls& c, const std::vector<uint32_t>& core,
                               const std::vector<uint32_t>& stack, uint64_t* result) {
    if (!c.ready_ || c.ended_) {
        if (c.why_ && c.why_->empty()) *c.why_ = "the calls ended at an earlier stop";
        return false;
    }
    Interpreter& nested = *c.nested_;
    if (c.calls_ > 0) {
        // Between two calls, which is as much a door as the first: the
        // session may have ended or the guest died while the last ran or
        // since, and a call made into that now is what the refusals in
        // beginGuestCalls are there to stop. Refused as they refuse, with
        // the calls ended first.
        if (shut_down_ || died_ || !session_live_.load(std::memory_order_relaxed)) {
            const char* said = shut_down_ ? "session has been shut down"
                               : died_    ? "the guest has stopped"
                                          : "no interpreter context";
            endGuestCalls(c, StopReason::Returned, nullptr);
            if (c.why_) *c.why_ = said;
            return false;
        }
        // A stop asked for in the last call and still standing has lost
        // its asker, as it has when a callGuest returns.
        if (c.asked_->load(std::memory_order_acquire) > c.asked_before_)
            c.asked_->store(c.asked_before_, std::memory_order_release);
        // The calls of a sort are short, and a slice's worth of them is a
        // slice: told to the stall watch, which hears of guest_steps_ only
        // when the calls end, and a point to let somebody else in, as the
        // end of a slice inside one call is. Not a park for a Mach stop:
        // the registers a collector would be shown are of a call that has
        // returned.
        //
        // And the audio pumped there, where these calls are this thread's
        // outermost. A callGuest pumps it at its end when it is (see
        // endGuestCalls), so a sort made by a thread in no call -- a guest
        // thread on a host thread of its own, whose body is not a callback --
        // had it pumped after every comparison; now that a sort's calls end
        // once, a long sort would hold it off until the end, and the offer
        // above pumps only the main context's. A slice's worth of guest steps
        // is a millisecond or two, far inside a render buffer.
        if (nested.steps() - c.steps_told_ >= kGuestSlice) {
            atGuestSliceEnd(nested, c.slot_, &c.steps_told_, /*park=*/false);
            if (c.outermost_here_) pumpAudioOnce();
        }
        // One FPSCR for the calls, as one thread's: what the last left.
        const uint32_t fpscr = nested.cpu().fpscr;
        nested.readyForAnotherCall();
        if (fpMode()) nested.cpu().fpscr = fpscr;
    }
    // The words past the fourth are the stack's, below the ones given for it.
    // A caller that listed a fifth with the first four had it dropped in
    // silence: a notification's userInfo, a net service browser's info.
    const size_t spilt = core.size() > 4 ? core.size() - 4 : 0;
    uint32_t sp = (c.top_ - 16) & ~15u;
    sp -= static_cast<uint32_t>((spilt + stack.size()) * 4);
    sp &= ~7u;
    for (size_t i = 0; i < spilt; ++i) {
        memory_.write<uint32_t>(sp + static_cast<uint32_t>(i * 4), core[4 + i]);
    }
    for (size_t i = 0; i < stack.size(); ++i) {
        memory_.write<uint32_t>(sp + static_cast<uint32_t>((spilt + i) * 4), stack[i]);
    }
    nested.cpu().sp() = sp;
    c.frame_sp_ = sp;
    // This interpreter is the live one for the length of the call, and the
    // caller's again once it returns (below): between two calls this thread
    // is in the host's side of the sort, and a crash there is reported from
    // current_ (signalGuestWhere) -- as the caller's frames, where the
    // returned call's would say "the guest was at" the return sentinel. Both
    // are this thread's own (thread_local), so writing them stamps over
    // nobody.
    current_ = &nested;
    call_slot_ = c.slot_;
    // The whole of the guest run, with the bridge given back. This is the
    // section boundary the rest of this file is about: a callback that
    // polls -- which is what a loading screen is -- used to hold the one
    // lock from the moment UIKit entered the guest until it returned, and
    // a guest thread on a host thread of its own could not make a single
    // trap meanwhile. Measured before: five hosted threads blocked in
    // enterBridge for thirty-six seconds while this loop made forty
    // million bridge calls.
    //
    // The turn is *kept*, so nothing else enters guest code from native
    // code here and every native-side thing the turn serialises --
    // trampolineCall's per-trampoline slots, the runtime's KVC callbacks
    // -- is as exclusive as it was. What comes off the lock is
    // interpretation, which touches nothing but guest memory, and every
    // trap below takes the section again for itself.
    //
    // At every nesting depth and not only the outermost, which is worth
    // saying because the conservative choice was available and is worse.
    // A nested call -- a qsort comparator, a queued block, +initialize --
    // is guest interpretation too, and the callback that wedged might have
    // been one; keeping the lock for those would have left the same hole
    // one frame down. What makes it safe is what the whole boundary rests
    // on, and it is checkable rather than hoped for: the concurrent party
    // is a guest thread's own trap, which takes the section, or a framework
    // thread testing turn_owner_ in takeGuestTurn -- which touches the turn
    // and nothing else.
    //
    // Taken at the first call and kept until the calls end, so a sort's
    // host side between two comparisons -- an exchange of two elements in
    // guest memory -- runs off the lock as interpretation does, and the
    // section is left and taken once for the whole sort.
    if (!c.run_) c.run_.emplace(*this);
    // Where the budget was last restarted (see runGuestCall). What it counts
    // is steps taken without returning to native code, which is what "stuck"
    // means here, so every serviced trap moves it -- and a slice boundary,
    // which services nothing, must not. From this call's first step: the
    // interpreter of a GuestCalls has run the calls before it.
    //
    // And a trap the interpreter answered inside its loop is a serviced trap
    // that never came back here: memcpy, the string and divide helpers, the
    // SjLj pair. Only every kFastTrapRun-th of those reaches dispatch, so a
    // long computation whose only calls are a few thousand of them ran its
    // whole length on one budget and was cut half-way as stuck -- a guest
    // can compress eight megabytes with zlib at level nine in a display-link
    // callback, eleven thousand million steps with a memcpy every few tens of
    // millions. How many the loop had answered when the budget was last
    // looked at; see where it is compared, below.
    GuestCallRun run;
    run.budget_from = nested.steps();
    run.fast_seen = nested.fastTrapsAnswered();
    run.steps_told = c.steps_told_;
    const uint64_t from = nested.steps();
    StopReason r;
    {
        // And which call this is, which is how long a pool made in it lasts.
        GuestEntry entry;
        // And the guest's signal handlers. A fault inside one is handed to
        // nobody (deliverGuestSignal), and the mark that says one is running
        // came off only at the two ways a handler returns, the sigreturn trap
        // and a longjmp. A handler that leaves another way -- a crash
        // reporter puts SIG_DFL back and raises its signal again, a runtime
        // raises an exception out of it that nothing in the guest catches, a
        // handler faults -- ends the run it was entered in, and with it this
        // call. The mark stood for the life of the thread after that, and
        // every fault on it went to nobody -- in the next session too, on the
        // main thread: a guest whose handler raised an exception carried
        // on, and its next launch died at the same pc without the
        // handler being asked.
        //
        // So the mark is put back as the call found it, however the call
        // ends: not running where it was not, and still running for a call
        // made from inside a handler -- a framework the handler called that
        // calls back -- whose own faults are the handler's to have stopped
        // on. And what this thread holds of an earlier session's signals is
        // put down first (t_signal_session), the siginfo and the context with
        // the mark: they are cells of that session's heap.
        if (t_signal_session != serial_) {
            t_signal_session = serial_;
            in_signal_handler_ = 0;
            dropRaisedSignals(0);
            siginfo_cell_ = ucontext_cell_ = signal_fault_pc_ = 0;
        }
        const SignalHandlerMark signals(in_signal_handler_, signal_fault_pc_);
        // A callback on a thread no guest code is on begins with no
        // cumulative flag raised (beginGuestCalls): cleared here, where
        // nothing of the host's is left to raise one before its first
        // instruction.
        if (c.calls_ == 0 && !c.saved_) clearGuestFlags();
        r = runGuestCall(nested, c.addr_, core, c.by_pointer_, c.slot_, run, c.why_);
    }
    c.steps_told_ = run.steps_told;
    ++c.calls_;
    if (nested.steps() - from > c.deepest_) {
        c.deepest_ = nested.steps() - from;
        c.deepest_stop_ = nested.stopPc();
    }
    if (r != StopReason::Returned) {
        c.last_ = run;
        return endGuestCalls(c, r, result);
    }
    if (result) {
        *result = nested.cpu().r[0] | (static_cast<uint64_t>(nested.cpu().r[1]) << 32);
    }
    // The caller's again until the next call; see above.
    current_ = c.saved_;
    call_slot_ = c.saved_slot_;
    return true;
}

// The end of a slice of guest steps: told to the stall watch, a Mach stop
// asked for on the main context taken where `park` says this is a place to
// take one, and the turn offered. See runGuestCall, where a slice ends
// inside a call, and makeGuestCall, where one ends between two.
void ObjCBridge::atGuestSliceEnd(Interpreter& nested, int slot, uint64_t* steps_told, bool park) {
    // Counted here as well as when the call returns, for the stall
    // watch. A callback that never traps runs whole minutes inside
    // one call, and guest_steps_ hears of none of it until the end:
    // a guest that measured its text for two minutes inside one
    // draw callback had every heartbeat say "0 steps in the last
    // second, so it is blocked" -- the watch's cue to take the turn
    // back.
    slice_steps_.fetch_add(nested.steps() - *steps_told, std::memory_order_relaxed);
    *steps_told = nested.steps();
    // A Mach stop asked for on the main context, taken at the end
    // of a slice as well as at a trap -- which is the same pair of
    // places hostedThreadMain parks at, and for the same reason.
    //
    // The trap alone is not enough. A main context can spend whole
    // seconds inside a decompressor of its own -- half a billion
    // instructions in one call was measured -- and a stretch of
    // guest arithmetic asks this side for nothing at all. A suspend
    // is then withdrawn after its two seconds, Boehm reads the
    // registers of the thread it has therefore not stopped, and its
    // collector answers the refusal with ABORT("thread_get_state
    // failed") holding the allocation lock. Unity's main loop then
    // spins in pthread_mutex_trylock for the rest of the run.
    //
    // The trap park cannot be moved earlier to cover this: it is
    // already the first thing dispatch does after the two fast
    // paths, and those two are exactly where a Unity main thread's
    // traps go -- a third of them each to the guest's own mutex
    // lock and unlock. A slice is 131072 steps, so this is a park
    // point every few milliseconds of guest arithmetic whatever
    // the guest is asking for.
    //
    // Before offerGuestTurn rather than after, so the restore of
    // current_ below covers the park as well: anything that ran
    // while this context was standing still names itself in there.
    if (park && __builtin_expect(machThreadsHonest(), 0) &&
        !current_thread_ &&
        main_suspends_.load(std::memory_order_acquire) > 0) {
        parkMainContext(nested);
    }
    offerGuestTurn();
    // Whoever was let in ran a callback of its own through here
    // and put both of these back on the way out -- unless it lent
    // its own turn while still inside, in which case this context
    // resumed underneath it and they are its. They name the run
    // about to continue, so this context says which that is.
    current_ = &nested;
    call_slot_ = slot;
}

// The run of one call, from its entry to its stop: the loop every call into
// the guest runs, a callGuest's and each of a GuestCalls'.
StopReason ObjCBridge::runGuestCall(Interpreter& nested, uint32_t addr,
                                    const std::vector<uint32_t>& core, bool by_pointer,
                                    int slot, GuestCallRun& run, std::string* why) {
    // What the last call into the guest freed is not this one's to be given.
    nested.freedJustNow().forget();
    // Each resume gets a fresh budget, which is right -- a long call is not a
    // stuck one -- but it also means a guest looping over bridge calls never
    // trips any limit. Saying where it is turns that from a hang into a lead.
    uint64_t traps = 0;
    // The same traps, counted separately because the one above is a report's
    // cadence and this one is a safe point's. Per callback rather than per
    // thread: a nested callback that traps hard is as much in need of standing
    // aside as an outer one, and a shared counter would let a short one ride
    // on a long one's arithmetic.
    uint64_t dispatch_traps = 0;
    // Whether the loop below gave up because the session ended rather than
    // because the guest stopped for a reason of its own, and which of the
    // abandonments it was, are `run`'s: see GuestCallRun. So are where the
    // budget below was last restarted, what the loop had answered then, and
    // how many of the steps slice_steps_ has been told of.
    const uint64_t budget = callbackBudget();
    // Whether this call is a thread's body that has passed the budget, which
    // is said once. See where the budget is compared, below.
    bool body_over_budget = false;
    // Run in slices, so that a callback which never calls out still reaches a
    // point where somebody else can be let in. See kGuestSlice: a step limit
    // here is not a stop, it is the yield point, and the budget is measured
    // across the slices rather than within one.
    StopReason r;
    // A raise that leaves the guest through here says where the guest was.
    // trampolineEntry is where it is caught and reported, and by then this
    // interpreter is gone with the frame it lived in -- so the pc, the
    // import and the frames are written down on the way past and the
    // exception goes on. Free unless something is thrown.
    try {
        r = by_pointer ? nested.callPointer(addr, core, kGuestSlice)
                       : nested.call(addr, core, kGuestSlice);
        for (;;) {
            // The session ended underneath this call.
            //
            // A callback in flight when that happens is one whose guest is
            // being taken apart around it, and a great many of them never
            // return of their own accord: a game's frame timer and a
            // renderer's display link are written as loops that end when the
            // process does. Left to run, such a call holds the bridge for ever
            // -- and the launcher's own teardown is waiting to enter it, on
            // the main thread, with every hosted guest thread queued behind
            // that. The whole app stopped answering: `stopping <bundle>`,
            // then `waiting 75 s to enter the bridge; it is inside
            // RepaintDisplayLink`, and nothing after it.
            //
            // So it stops here instead, at the next slice or bridge call --
            // which is the only place it can stop safely, because between them
            // the guest is mid-instruction and this side holds nothing.
            if (shut_down_) {
                run.abandoned = true;
                break;
            }
            // And the guest has stopped: exit() on another thread, or a death
            // there. On a device either is the process gone, this thread with
            // it -- and here this thread is often the main one, inside the
            // callback the stop is queued behind. An emulator's Exit button
            // calls exit(0) on its emulation thread while the main thread
            // waits in -glkView:drawInRect: on a condition that thread was to
            // signal; every wait came back a spurious wakeup, the guest waited
            // again, and the stop on the main queue never ran.
            if (died_) {
                run.abandoned = true;
                run.stopped_elsewhere = true;
                break;
            }
            // ...and the same thing one step earlier, for the three
            // callbacks that tell the guest it is going away. Those run
            // before shut_down_ is set -- on purpose, so that an app which
            // saves in -applicationWillTerminate: still can -- so the test
            // above cannot cover them, and one of them that does not return
            // holds the main thread with the whole teardown behind it.
            //
            // A guest whose -applicationWillTerminate: shuts Mono down made
            // it necessary: Mono waited a hundred milliseconds that never
            // ended -- the deadline came out of the div shim, which answered
            // through the wrong registers (see the div answer in
            // rust/crates/ios32-interpreter/src/imports.rs). That is fixed
            // and such a guest returns on its own in about a second; the budget
            // stays, because the next guest whose goodbye does not return still
            // must not take the launcher with it. And a goodbye that is cut
            // short now says on what.
            const double until =
                going_away_until_.load(std::memory_order_relaxed);
            if (until != 0.0 && CFAbsoluteTimeGetCurrent() > until) {
                run.abandoned = true;
                run.overran_going_away = true;
                goodbye_cut_short_.store(true, std::memory_order_relaxed);
                {
                    BridgeSection report(*this);
                    reportGoingAwayOverrun(nested);
                }
                break;
            }
            if (r == StopReason::StepLimit) {
                // The backstop, still in the units the comment above describes
                // it in. Left as a StepLimit stop so the failure below reads
                // exactly as it did before there were slices.
                //
                // Restarted first where the loop answered a trap during the
                // slices since it was last looked at: that is a return to
                // native code like any other, seen a slice late at most.
                if (nested.fastTrapsAnswered() != run.fast_seen) {
                    run.fast_seen = nested.fastTrapsAnswered();
                    run.budget_from = nested.steps();
                }
                if (nested.steps() - run.budget_from >= budget) {
                    // The body of a thread the guest started is not a
                    // callback: NSThread's, an operation's,
                    // performSelectorInBackground:'s. The budget is there to
                    // free a framework that waits for an answer, and nobody
                    // waits for a body's return: the host thread is the
                    // guest's own. A thread made with pthread_create is never
                    // cut (see hostedThreadMain), and one made through
                    // Foundation was. A guest's network thread can poll its
                    // flags in a loop that sleeps nowhere until the guest says
                    // quit, and another's can build its tables for longer than
                    // the budget. Both were cut half-way, as stuck. So a body
                    // keeps its slices and its turns and ends with the
                    // session, above; and says so once.
                    if (!current_thread_ || !current_thread_->thread_body) break;
                    if (!body_over_budget) {
                        body_over_budget = true;
                        NSLog(@"ios32: a thread's body has run %llu steps with no trap "
                              @"served, at %#x: a callback is cut there; a body, kept running",
                              static_cast<unsigned long long>(nested.steps() - run.budget_from),
                              nested.cpu().pc());
                    }
                    run.budget_from = nested.steps();
                }
                atGuestSliceEnd(nested, slot, &run.steps_told, /*park=*/true);
                r = nested.run(kGuestSlice);
                continue;
            }
            // A fault, or an instruction the processor refuses, that the
            // guest asked to be told about: SIGSEGV, SIGILL or SIGTRAP, as an
            // iPhone 5 raises each (guestSignalOf). Delivered here rather
            // than at the break below because the run continues: the handler
            // is guest code and this loop is what runs guest code. See
            // deliverGuestSignal, and the sigaction shim that used to answer
            // success and remember nothing.
            if (r != StopReason::ImportTrap &&
                deliverGuestSignal(nested, guestSignalOf(nested, r))) {
                r = nested.run(kGuestSlice);
                continue;
            }
            if (r != StopReason::ImportTrap) break;
            // And counted where a trap stops the run, once a slice's worth has
            // gathered. A slice is measured from the last stop, so a call
            // that traps every few hundred instructions never ends one: a
            // loader that parsed its scripts for thirty-six seconds inside
            // one call, raising and catching as it went, had the watch say
            // "The guest has run 6726 steps" of some three thousand million.
            // The traps were counted, so the verdict was right and only the
            // number was not.
            if (nested.steps() - run.steps_told >= kGuestSlice) {
                slice_steps_.fetch_add(nested.steps() - run.steps_told, std::memory_order_relaxed);
                run.steps_told = nested.steps();
            }
            if (++traps % 200000 == 0) {
                uint32_t idx = nested.stopImport();
                BridgeSection report(*this);
                const char* sym = idx < loader_.imports().size()
                                      ? loader_.imports()[idx].symbol.c_str()
                                      : "?";
                // The trap address says which import; the link register says
                // which of the guest's own loops is making the call, and that
                // is the one that is not finishing. Without it every one of
                // these lines names the same handful of traps and none of them
                // names a suspect.
                // And the frames above it, because the caller alone names one
                // rung of a loop and not the loop. r7 is a frame pointer in
                // every one of these images; see guestCallChain.
                NSLog(@"ios32: %llu bridge calls without returning from %#x;"
                       " at %s (pc %#x, called from %#x)%s",
                      (unsigned long long)traps, addr, sym, nested.stopPc(),
                      nested.cpu().lr() & ~1u,
                      guestCallChain(nested.cpu().r[7]).c_str());
            }
            BridgeResult br = dispatch(nested, nested.stopImport());
            if (!br.handled) {
                // With the frames above the refused call, because the reason
                // names only the shim and the address that called it: an AddRef
                // of an object read through a null pointer says only
                // "_OSAtomicAdd32 ... (called from ...)" -- the refcount helper
                // every object in such a guest goes through.
                // Not once the session has ended: the window may be the next
                // app's by now, and the frames in it someone else's.
                if (why) {
                    *why = br.error;
                    if (!shut_down_) *why += guestCallChain(nested.cpu().r[7]);
                }
                break;
            }
            // And once more here, between the trap and the next instruction,
            // rather than only at the top of the loop: a trap can be a wait,
            // and a session can end during one. Running on to the next slice
            // first is running this guest in memory the next app has been
            // given; see the refusal after regainGuestTurn in msgSend.
            if (shut_down_) {
                run.abandoned = true;
                break;
            }
            // A wait is also where a guest stopped by another thread is found:
            // the main context's condition waits come back every half second
            // for exactly this. See the same test above.
            if (died_) {
                run.abandoned = true;
                run.stopped_elsewhere = true;
                break;
            }
            // A wait on a context with a host thread of its own -- a callback
            // that adopted one, or a guest thread inside a nested call. The
            // shim asked for a park and left the pc on the trap, which is
            // hostedThreadMain's protocol, and nothing here ever took the
            // request: the trap was re-taken at once, millions of times a
            // second, and the turn was never let go.
            //
            // Titanium's Kroll thread is that callback. -[KrollContext main]
            // runs on an NSThread of its own, and TiThreadPerformOnMainThread
            // queues a block for the main queue and waits on a dispatch
            // semaphore for it -- with two guest mutexes held, so the offer
            // below refused every hand-over as unsafe. The main thread waited
            // twenty seconds for the turn it needed to run that block, until
            // the stall watch took the turn back.
            //
            // The offer's refusal is about a context answering with the main
            // context's identity, and one with a host thread of its own has an
            // identity of its own; see offerGuestTurn. So the park is taken
            // here as hostedThreadMain takes it, with the turn lent for its
            // length, and it is bounded by kParkSlice as that one is.
            if (own_host_thread_ && current_thread_ && libc_.takeYield()) {
                const LentTurn held = lendGuestTurn();
                parkHostedThread(*current_thread_);
                regainGuestTurn(held);
                callback_parks_.fetch_add(1, std::memory_order_relaxed);
                current_ = &nested;
                call_slot_ = slot;
            }
            // The offer above is made when a slice runs out, and a callback
            // that traps constantly never reaches one: every run() ends in
            // ImportTrap and comes back here instead. A Unity guest's loading
            // screen can be that callback -- a million traps a heartbeat, 20,000
            // C++ exceptions a second while il2cpp runs its finally blocks --
            // and repaintDisplayLink held the guest for ten seconds without
            // once standing aside. What was waiting was NSURLConnection:
            // didReceiveResponse, didReceiveData and didFinishLoading were all
            // declined, so the download the loading bar was waiting on
            // completed and the guest never heard.
            //
            // dispatch() says it in its own words at the pump: a bridge call
            // is as much a safe point as a sleep is. It cannot offer from
            // there because it holds the bridge; here the section is already
            // gone. Every kDispatchPump traps, and offerGuestTurn's own clock
            // decides whether that becomes an actual hand-over -- so this is
            // a counter and a compare on all but a few hundred of them.
            static const bool trap_offer = [] {
                const char* v = getenv("IOS32_NOTRAPOFFER");
                return !(v && strcmp(v, "0") != 0);
            }();
            //
            // And at any trap once a waiter has waited an offer's interval
            // for one. The count is a clock only for a guest whose calls are
            // short: a thread that builds an engine's shaders makes two
            // thousand calls a second, each of them the host's work, so 4096
            // of them and a slice's steps are both seconds apart. The main
            // thread waited its two for a touch, was refused, and everything
            // after it was refused at once -- a film's "I have finished"
            // among it, which is said once: the game waited behind the last
            // picture of its opening film for good.
            if (trap_offer &&
                ((++dispatch_traps & (kDispatchPump - 1)) == 0 || turnOfferIsOverdue())) {
                // Only when somebody else actually ran. `current_` is shared
                // bridge state naming the interpreter a re-entrant call
                // continues on: putting it back after a handover is right,
                // and writing it when nothing handed over is this thread
                // stamping its answer over a guest thread's, from outside the
                // section, hundreds of thousands of times a second.
                //
                // Measured, because it does not fail -- it starves. The share
                // harness has a guest thread beside a computing callback
                // keeping 77% of its solo rate before this offer existed and
                // 39-45% with the write unconditional; beside a polling one,
                // 47-49% against 15-16%.
                if (offerGuestTurn(/*pump=*/false)) {
                    current_ = &nested;
                    call_slot_ = slot;
                }
            }
            run.budget_from = nested.steps();
            r = nested.run(kGuestSlice);
        }
    } catch (...) {
        char at[160];
        const uint32_t pc = nested.stopPc();
        const char* imp = Loader::isTrap(pc) && loader_.importIndexForTrap(pc) <
                                                    loader_.imports().size()
                              ? loader_.imports()[loader_.importIndexForTrap(pc)].symbol.c_str()
                              : nullptr;
        snprintf(at, sizeof at, "the guest was at %s (pc %#x, called from %#x)",
                 imp ? imp : "guest code", pc, nested.cpu().lr() & ~1u);
        g_raise_guest_where = std::string(at) + guestCallChain(nested.cpu().r[7]);
        throw;
    }
    return r;
}

// The epilogue of a GuestCalls, made once when its calls end: after the last
// of them, or at the first that did not return, `r` being how that one
// stopped. Answers what callGuest answered for that stop, and writes
// `result` where it answers one.
bool ObjCBridge::endGuestCalls(GuestCalls& c, StopReason r, uint64_t* result) {
    if (!c.ready_ || c.ended_) return false;
    c.ended_ = true;
    // The bridge's section again, for everything below.
    c.run_.reset();
    Interpreter& nested = *c.nested_;
    const int slot = c.slot_;
    std::string* const why = c.why_;
    guest_steps_ += nested.steps();
    if (c.deepest_ > deepest_call_) {
        deepest_call_ = c.deepest_;
        deepest_stop_ = c.deepest_stop_;
    }
    const int left = depth_.fetch_sub(1, std::memory_order_relaxed) - 1;
    const int left_here = --calls_here_;
    current_ = c.saved_;
    call_slot_ = c.saved_slot_;
    // Anything this run registered with the unwinder and did not unregister.
    // A run that returns normally has already balanced them; one that stopped
    // -- on a fault, a budget, or an exception on its way to an outer handler
    // -- has not, and the frames it left name a stack that is about to be
    // handed to somebody else.
    if (r != StopReason::Returned) {
        libc_.dropUnwindFrames(static_cast<uint32_t>(slot) + 1, memory_);
    }
    slot_use_[slot].entry = 0;
    releaseCallSlot(slot);
    // The outermost callback has finished, which is the one moment nothing
    // guest-side is on the stack: the safe point to run queued guest work.
    if (left == 0) pumpThreads();
    // A Core Animation transaction the guest opened on the main thread and
    // did not commit, closed for it as the main thread leaves the guest. See
    // closeGuestTransactions.
    if (left_here == 0 && guest_transactions_ > 0 && pthread_main_np()) {
        closeGuestTransactions();
    }

    if (r != StopReason::Returned) {
        if (c.last_.abandoned) {
            // Not a failure of the guest's, and not worth a fault report: the
            // call was cut short on purpose and every register in it names a
            // point the guest was legitimately at.
            if (why) {
                *why = c.last_.overran_going_away
                           ? "it was still running when the session's goodbye "
                             "ran out of time"
                       : c.last_.stopped_elsewhere
                           ? "the guest stopped (exit, or a death on another "
                             "thread) while it was running"
                           : "the session ended while it was running";
            }
            return false;
        }
        // An exception on its way to a @catch in an outer run stops this one
        // on purpose: the raise defers rather than longjmp past the native
        // frames that re-entered the guest, and this run is one of them. That
        // is an unwind through this call and not a failure of it -- so the
        // answer is the zero a real unwind would leave behind, and the caller
        // returns normally. Telling it otherwise is what used to stop the
        // *outer* run as well, and the outer run is the one holding the
        // handler.
        //
        // A guest reaches its own @catch through exactly this when it calls
        // `[mgr performSelector:sel withObject:obj]` inside a @try: the bridge
        // answers that perform by calling the guest's method here, and the
        // method throws. With the failure passed back out, the perform shim
        // stopped the run whose frame carried the handler and the exception had
        // nowhere left to land: "guest handler frame did not take the exception
        // it claimed".
        //
        // It lands as the outer run's own trap returns -- see returnToGuest
        // and LibcBridge::resumePendingUnwind. And it ends a GuestCalls as it
        // ends a callGuest: a sort is unwound with its comparator's frame.
        if (libc_.hasPendingUnwind()) {
            if (result) *result = 0;
            return true;
        }
        reportGuestCallStop(c, r);
        return false;
    }
    // Audio last, and only after the calls' results have been taken out of
    // the interpreter (makeGuestCall takes each as its call returns). The
    // render callback is itself a guest call and reuses the same nested
    // state, so running it any earlier overwrites the value the caller came
    // here for -- which is how every menu button stopped working the moment
    // audio started.
    // This thread's outermost call, not the session's. See calls_here_: with
    // the game loop parked inside a callGuest of its own, `left` is never zero
    // again and this ran for the last time as that thread started.
    if (left_here == 0) pumpAudioOnce();
    return true;
}

// What a call that stopped is reported as, in `why`, and the death a fault
// is. Out of line: endGuestCalls is put in line where it is called, and
// this is the most of it and the least often run.
void ObjCBridge::reportGuestCallStop(GuestCalls& c, StopReason r) {
    Interpreter& nested = *c.nested_;
    const uint32_t addr = c.addr_;
    // Where the last call's frame began, which the report names.
    const uint32_t sp = c.frame_sp_;
    std::string* const why = c.why_;
    if (why && why->empty()) {
        // Hex, and with the return address: a stop at pc 0 says nothing
        // on its own, but lr names the guest function that branched there.
        //
        // The argument registers are here because without them a fault
        // address is a riddle. `touching 0x4` looks like a null pointer and
        // is not: it was r0 = 0xfffffff8 with a +0xc field offset, wrapping
        // round in 32 bits, which is a bad handle rather than a missing one
        // -- a different bug entirely, and it cost several runs to work out
        // by elimination.
        CpuState& fc = nested.cpu();
        // A fault address inside the trap page is not a wild pointer: it
        // is a symbol nothing answered, being read rather than called, and
        // the slot it lands in is worth naming.
        //
        // Named and not concluded from. The guest may hold one symbol's
        // trap and be reading a field of the structure it stands for, in
        // which case the fault lands in a *neighbour's* slot -- which is
        // exactly what a guest can do, and an earlier version of this line
        // said "the unbound ___CFConstantStringClassReference" about a
        // symbol that was bound and innocent. The slot number is here so
        // that a neighbour is visible as one.
        std::string named;
        if (Loader::isTrap(nested.faultAddr())) {
            const uint32_t slot =
                (nested.faultAddr() - kTrapBase) / kTrapStride;
            if (slot < loader_.imports().size()) {
                named = ", trap slot " + std::to_string(slot) + " (" +
                        loader_.imports()[slot].symbol + ")";
            }
        }
        // And what the receiver was, where this side made it. A guest
        // address in the object heap is not the guest's own allocation:
        // it is a shell, a shadow class or an instance +allocWithZone:
        // handed out, and which of those it is decides what the fault
        // means. `count` faulting on r4 = 0x4004e900 with a zero at
        // offset 0x10 reads as a wild pointer until the line says the
        // address is a sixteen-byte shell -- at which point it is a Swift
        // guest reading past the end of one, which is a different bug
        // entirely and the one worth fixing.
        for (uint32_t reg : {fc.r[0], fc.r[4]}) {
            auto sh = shell_names_.find(reg);
            if (sh != shell_names_.end()) {
                named += ", " + std::to_string(reg) + " is a shell for " +
                         sh->second;
                // Whether it is still the shell it was made as. A shell
                // read past the end of and a shell written over from
                // underneath look the same in a register dump, and they
                // are different bugs.
                auto was = shell_isa_.find(reg);
                const uint32_t now =
                    memory_.isMapped(reg) &&
                            static_cast<uint64_t>(reg) + 4 <= memory_.regionEnd(reg)
                        ? memory_.read<uint32_t>(reg)
                        : 0;
                if (was != shell_isa_.end() && was->second != now) {
                    char over[96];
                    snprintf(over, sizeof over,
                             " whose isa is now %#x and was %#x", now,
                             was->second);
                    named += over;
                }
                continue;
            }
            auto sc = std::find_if(
                shadow_classes_.begin(), shadow_classes_.end(),
                [reg](const auto& kv) { return kv.second == reg; });
            if (sc != shadow_classes_.end()) {
                named += std::string(", a shadow class for ") +
                         class_getName((Class)sc->first);
            }
        }
        // And any register holding a trap, which is a symbol rather than
        // a number. A trap in a register is an import the guest has just
        // loaded out of its slot and is about to call, so it says what the
        // code was doing better than the address it faulted on does: three
        // identical fault reports in a row carried r2=0xf00002f0 and that
        // number answered nothing.
        for (int i = 0; i <= 12; ++i) {
            if (!Loader::isTrap(fc.r[i])) continue;
            const uint32_t slot = (fc.r[i] - kTrapBase) / kTrapStride;
            if (slot >= loader_.imports().size()) continue;
            named += ", r" + std::to_string(i) + " is the trap for " +
                     loader_.imports()[slot].symbol;
        }

        // ...and which region a register points into, for the ones that
        // point anywhere this side can name.
        //
        // A dangling pointer is only readable as one when its address is
        // placed. A number on its own says nothing: read by hand against a
        // guest thread stack allocated a little above it, an address looks
        // like a pointer into a dead frame and is not -- a stack base is
        // the bottom of its stack, so the address is below that one, not
        // inside it. The heap knows all along which block it is and whether
        // that block is still handed out. Ask the things that know, and say
        // it on the line.
        // Tried, not waited for. The object heap's table is read below
        // and another thread may be allocating into it; a report is not
        // worth blocking on, and it is certainly not worth a host crash
        // from reading a map somebody else is rehashing.
        std::unique_lock<std::mutex> object_heap(heap_mutex_,
                                                 std::try_to_lock);
        unsigned dumped = 0;
        // What an instance in the object heap says it is, read out of its
        // own first word. Empty for anything whose isa is not a class
        // this session registered -- which is itself worth seeing, since
        // an instance whose isa has gone is the shape of a block that was
        // written over.
        auto guestClassAt = [&](uint32_t at) -> std::string {
            if (!memory_.isMapped(at) ||
                memory_.regionEnd(at) < static_cast<uint64_t>(at) + 4) {
                return {};
            }
            const uint32_t isa = memory_.read<uint32_t>(at);
            auto gc = guest_classes_.find(isa);
            if (gc != guest_classes_.end()) {
                return std::string(" of ") +
                       class_getName((Class)gc->second);
            }
            char unknown[32];
            snprintf(unknown, sizeof unknown, " whose isa is %#x", isa);
            return unknown;
        };
        for (int i = 0; i <= 12; ++i) {
            const uint32_t v = fc.r[i];
            if (v < 0x1000) continue;
            const std::string where = ", r" + std::to_string(i);
            // The slot an import is bound in, which r12 holds after a call
            // through its stub: the last function the guest called.
            const Import* bound = nullptr;
            for (const Import& imp : loader_.imports())
                for (const uint32_t site : imp.sites)
                    if (site == v) bound = &imp;
            if (bound) {
                named += where + " is where " + bound->symbol + " is bound";
                continue;
            }
            // The native -> guest call stacks: one slice per nesting
            // level, counted down from the top of the region. Which slice
            // is worth saying -- slice 0 is the main thread's and the rest
            // are nested callbacks under it.
            if (v >= kCallStackBase &&
                v < kCallStackBase + kCallStackSize) {
                named += where + " is in call stack " +
                         std::to_string((callSlotTop(0) - 1 - v) / kCallStackSlice);
                continue;
            }
            bool on_a_stack = false;
            for (size_t k = 0; k < threads_.size(); ++k) {
                const uint32_t bottom = threads_[k].stack_base;
                if (!bottom || v < bottom ||
                    v >= bottom + kGuestThreadStackSize) {
                    continue;
                }
                named += where + " is in guest thread " + std::to_string(k) +
                         "'s stack";
                on_a_stack = true;
                break;
            }
            if (on_a_stack) continue;
            // The object heap, which is a different heap from malloc's:
            // shells, shadow classes and the instances +allocWithZone:
            // handed out live here. An interior address is worth as much
            // as a base one -- an ivar read is always interior -- and the
            // block it is interior to is the thing the register means.
            if (object_heap && v >= kGuestHeapBase && v < heap_next_) {
                uint32_t at = 0, size = 0;
                for (const auto& e : alloc_sizes_) {
                    if (e.first > v || e.first < at) continue;
                    at = e.first;
                    size = e.second;
                }
                char what[192];
                if (at && v < at + size) {
                    auto nm = shell_names_.find(at);
                    snprintf(what, sizeof what, " is +%u in a %u-byte %s",
                             v - at, size,
                             nm != shell_names_.end()
                                 ? ("shell for " + nm->second).c_str()
                                 : ("guest instance" + guestClassAt(at))
                                       .c_str());
                } else {
                    snprintf(what, sizeof what,
                             " is in the object heap, in no block");
                }
                named += where + what;
                // And what is immediately below it, because an instance
                // whose ivars have gone bad without being released is one
                // whose neighbour may have written past its own end --
                // and the object heap hands its blocks out in order, so
                // the neighbour is knowable.
                if (at) {
                    uint32_t under = 0, under_size = 0;
                    for (const auto& e : alloc_sizes_) {
                        if (e.first >= at || e.first < under) continue;
                        under = e.first;
                        under_size = e.second;
                    }
                    if (under) {
                        char below[192];
                        auto nm = shell_names_.find(under);
                        snprintf(below, sizeof below,
                                 " (under it, %#x is a %u-byte %s)", under,
                                 under_size,
                                 nm != shell_names_.end()
                                     ? ("shell for " + nm->second).c_str()
                                     : ("instance" + guestClassAt(under))
                                           .c_str());
                        named += below;
                    }
                }
                // Released, and the whole answer when it is. dealloc
                // writes the corpse class over the isa, so a pointer into
                // a block carrying it is one the guest gave up.
                const uint32_t head = at ? at : (v & ~15u);
                if (memory_.isMapped(head) &&
                    static_cast<uint64_t>(head) + 8 <= memory_.regionEnd(head) &&
                    memory_.read<uint64_t>(head) ==
                        reinterpret_cast<uint64_t>(
                            objc_getClass("Ios32Corpse"))) {
                    named += " that has been released";
                }
                continue;
            }
            const std::string block = libc_.heap().describe(v);
            if (block.empty()) continue;
            named += where + block;
            // And what is in it, for the first two.
            //
            // A block's identity is decided by its contents: the crash
            // this was written for reads a field of a C struct through a
            // pointer the guest has held for a while, and "a live 64-byte
            // block" and "sizeof(tHashElement) is 52" together say the
            // pointer is probably right -- while the words themselves say
            // whether it is that struct or whatever was put there next.
            //
            // For every placement the heap can make, not only a live
            // block. The two that were excluded are the two that most
            // need the bytes: a pointer that landed on a block *header*
            // is sixteen below a payload and the words say whether the
            // object is really there, and a pointer into a block that has
            // been given back is a use-after-free whose remaining
            // contents say what it used to be. One crash was read without
            // either and cost a run each way.
            if (block.empty() || dumped >= 2) continue;
            ++dumped;
            const uint32_t from = v & ~3u;
            std::string words;
            for (int w = 0; w < 16; ++w) {
                const uint32_t a = from + w * 4;
                if (!memory_.isMapped(a) ||
                    memory_.regionEnd(a) < static_cast<uint64_t>(a) + 4) {
                    break;
                }
                char one[16];
                snprintf(one, sizeof one, "%s%08x", w ? " " : "",
                         memory_.read<uint32_t>(a));
                words += one;
            }
            if (!words.empty()) named += " holding " + words;
        }

        // And the address the fault was on, said outright rather than
        // left to whichever register happens to be carrying it.
        //
        // The loop above describes registers, and it says nothing about
        // the ones it cannot place -- which is right for a register and
        // wrong for this one, because "nothing" is then indistinguishable
        // from "not looked at". A guest can die touching an address with
        // that value sitting in r11 and not one word about it on the line,
        // when the whole of what is missing is which region it is in.
        //
        // So this always answers. Where the heap can say more -- a freed
        // block, a block still held back, heap never handed out -- that is
        // what appears; where it cannot, the region is named anyway, and
        // an address in the arena that the heap says nothing about is
        // itself the answer: it is below where the arena begins.
        {
            const uint32_t a = nested.faultAddr();
            std::string place;
            if (a < 0x1000) {
                place = " is the null page";
            } else if (isNullPoison(a)) {
                // Every word of the null page holds kNullPoison, so this
                // is a pointer read out of a null object and then
                // followed. A device faulted one load earlier, on the null
                // object itself: look for the instruction that loaded the
                // register this fault went through.
                char poisoned[112];
                snprintf(poisoned, sizeof poisoned,
                         " is the null page's poison word + %#x: a field of a "
                         "null object, followed",
                         a - kNullPoison);
                place = poisoned;
            } else if (Loader::isTrap(a)) {
                place = " is in the trap table";
            } else if (a >= kHandleBase &&
                       a < kHandleBase + kHandleLimit * kHandleStride) {
                place = " is a handle, not memory";
            } else if (a >= kCallStackBase && a < kCallStackTop) {
                place = " is in call stack " +
                        std::to_string((callSlotTop(0) - 1 - a) / kCallStackSlice);
            } else if (a >= kGuestThreadStackBase && a < kGuestThreadStackTop) {
                // Which slot's, counted the way they are laid out: slot 0
                // is directly under the slices.
                place = " is in guest thread " +
                        std::to_string((kGuestThreadStackTop - 1 - a) /
                                       kGuestThreadStackSize) +
                        "'s stack";
            } else if (a >= kGuestStackTop - kGuestStackSize &&
                       a < kGuestStackTop + kGuestStackHeadroom) {
                place = " is on the guest's main stack";
            } else if (a >= kGuestHeapBase && a < kGuestHeapBase + kGuestHeapSize) {
                place = " is in the object heap";
            } else if (a >= kMmapArenaBase && a < kMmapArenaBase + kMmapArenaSize) {
                place = " is in the mmap arena";
            } else if (std::string in_heap = libc_.heap().describe(a);
                       !in_heap.empty()) {
                // Either part of the malloc arena: the one below
                // 0x40000000 that blocks come from first, or the one
                // above. See kLowMallocBase.
                place = in_heap;
            } else if (inMallocArena(a) && memory_.isMapped(a)) {
                place = " is in the malloc arena, in front of its first block";
            } else if (memory_.isMapped(a)) {
                place = " is mapped, in no region this side names";
            } else {
                place = " is not mapped at all";
                // A heap pointer with bit 30 cleared. A device's heap was
                // all below 0x40000000, so code that masks the bit off a
                // pointer -- a console's uncached mirror of RAM, ported --
                // did nothing there, and here it lands on nothing when
                // the block is in the arena above. Said only for a block
                // that is handed out now: any address can be made to fall
                // in heap that is free. See kLowMallocBase.
                const uint32_t up = a | 0x40000000u;
                if (up != a && libc_.heap().inLiveBlock(up)) {
                    place += "; with bit 30 set it" + libc_.heap().describe(up) +
                             ", as a heap pointer whose bit 30 the guest cleared "
                             "would be";
                }
            }
            named += ", the address it touched" + place;
        }

        // And whether the heap those blocks came out of still adds up.
        // Two live blocks over the same bytes would explain a corrupted
        // struct without any guest bug at all, so it is worth the one
        // pass to say it is not that.
        named += ", " + libc_.heap().selfCheck();

        // All of them, not a chosen few.
        //
        // Which register matters is not knowable in advance: a fault
        // reached through `blx r9` is about r9, one through a getter is
        // about r0, and every time the dump has held four of them the next
        // question has been about a fifth. Sixteen words is one line.
        char buf[384];
        {
            char regs[224];
            int n = 0;
            for (int i = 0; i <= 12 && n < (int)sizeof regs - 24; ++i) {
                n += snprintf(regs + n, sizeof regs - n, "%sr%d=%#x",
                              i ? " " : "", i, fc.r[i]);
            }
            snprintf(buf, sizeof buf,
                     " at %#x (entered %#x, lr %#x sp %#x, frame from %#x, "
                     "touching %#x; %s)",
                     nested.stopPc(), addr & ~1u, fc.lr(), fc.sp(), sp,
                     nested.faultAddr(), regs);
        }
        // Who called whom, walked rather than guessed.
        //
        // This ABI keeps a frame pointer: every Thumb function of this era
        // opens `push {..., r7, lr}` then `add r7, sp, #n`, so r7 points at
        // a pair -- the caller's r7 and the return address -- and the chain
        // runs to the bottom of the call. Without it a fault report names
        // one address and nothing above it, and reconstructing the path by
        // hand from sp arithmetic is guesswork that has already been wrong
        // twice: a guest can fault with a stack pointer that belongs to no
        // prologue in the function it is in, and the difference between
        // "entered normally" and "jumped into the middle through a stale
        // block invoke" is exactly what these words settle.
        //
        // Bounded and checked at every step: a frame pointer that leaves
        // the call stack, does not move downward, or is unreadable ends the
        // walk rather than the process.
        std::string calls = guestCallChain(fc.r[7]);
        // And when the chain does not run, the stack read as words.
        //
        // A frame pointer only chains while every frame between here and
        // the bottom set one up, and the interesting faults are exactly
        // the ones where that is not true: a guest that arrives somewhere
        // through a stale function pointer never ran a prologue, so r7
        // still belongs to whoever called *it* or to nothing at all. What
        // is still on the stack, though, is every return address pushed on
        // the way in. So: the words from sp up to the frame this call
        // started from, keeping the ones that point into the image the
        // guest is running -- addresses, not proof, and said as such.
        if (calls.empty() && fc.sp() && fc.sp() < sp && sp - fc.sp() <= 0x4000) {
            std::string words;
            unsigned kept = 0;
            for (uint32_t a = fc.sp(); a + 4 <= sp && kept < 16; a += 4) {
                if (!memory_.isMapped(a) ||
                    memory_.regionEnd(a) < static_cast<uint64_t>(a) + 4) {
                    continue;
                }
                const uint32_t w = memory_.read<uint32_t>(a);
                // Thumb code, in the main image: it is loaded at the
                // bottom of the window and every library sits above
                // kLibraryBase, so that constant is the whole test.
                if (!(w & 1) || w < 0x1000 || w >= kLibraryBase) continue;
                char one[24];
                snprintf(one, sizeof one, "%s%#x", kept ? " " : "", w & ~1u);
                words += one;
                ++kept;
            }
            if (!words.empty()) calls = "; on the stack " + words;
        }
        // And what the guest had just been told, oldest first. A fault on
        // a value the guest was handed is invisible in a register dump:
        // the register says 1 and nothing says which send answered with
        // it. See recent_sends_.
        std::string lately;
        for (size_t i = 0; i < kRecentSends; ++i) {
            const std::string one =
                sendName(recent_sends_[(recent_send_at_ + i) % kRecentSends]);
            if (one.empty()) continue;
            lately += lately.empty() ? "; lately " : ", ";
            lately += one;
        }
        *why = std::string(stopReasonName(r)) + buf + named + calls + lately;
    }
    // A fault is the one stop here that means what it would have meant on
    // the phone the app was written for: the process is gone. Until now it
    // was answered by fabricating a return value and letting UIKit carry
    // on believing it, which is how a guest with a wild pointer went on
    // being messaged sixty times a second, faulting each time, with the
    // person holding a frozen picture and no way to know why.
    //
    // Only a fault. Everything else that stops a run here -- an op the
    // lowering has not reached, an import nobody answered, the runaway
    // budget -- is this emulator's own gap, and ending the session for one
    // would file a Purple Emulator bug under "the app crashed".
    if (r == StopReason::MemoryFault) {
        // With what a poisoned address means beside it: this is the line
        // the log's "died:" and the launcher's alert are made of.
        char where[80];
        snprintf(where, sizeof where, "%#x touching %#x%s", nested.stopPc(),
                 nested.faultAddr(), nullPoisonNote(nested.faultAddr()));
        noteGuestDeath(Death::MemoryFault, where);
    }
}

// The calls of a GuestCalls over, all of them having returned: the epilogue,
// if a stop has not made it already.
void ObjCBridge::finishGuestCalls(GuestCalls& c) {
    if (c.ready_ && !c.ended_) endGuestCalls(c, StopReason::Returned, nullptr);
}

// A GuestCalls going. Every user finishes its calls itself (finish()), in
// the open: the epilogue runs guest code -- the render callbacks, the thread
// pump -- and what that throws must go up as it did from a callGuest, where a
// destructor is noexcept. So this finishes them only for a user that left
// without, and never on the way out of an exception thrown through them or
// between two of them: a callGuest a throw left never ran its epilogue, and
// trampolineEntry, which catches the throw, ends the session. What a stop
// asked for in the calls and left standing is put back either way, as
// callGuest's StopsAsked put it back.
void ObjCBridge::leaveGuestCalls(GuestCalls& c) {
    if (c.ready_ && !c.ended_ && std::uncaught_exceptions() <= c.exceptions_) finishGuestCalls(c);
    if (c.asked_ && c.asked_->load(std::memory_order_acquire) > c.asked_before_)
        c.asked_->store(c.asked_before_, std::memory_order_release);
}

// The guest's own [CATransaction begin]s that it left open, committed for it.
//
// A transaction is the process's, not the guest's: one left open on the main
// thread swallows every change made under it, the launcher's own included,
// and none of them reaches the screen until somebody commits. A web-wrapper
// app of the era began one to fade its splash away when its page had loaded
// and never committed it -- the iOS it was written for flushed what was open
// at the end of the run loop's turn, today's does not. Its page stayed white,
// and the launcher's own animation taking the app off the screen never
// finished, so the stop that waits for it never ran.
//
// Closed when the main thread's outermost call into the guest returns, which
// is the end of the guest's say in that turn: what it opened in one callback
// it meant to show in that turn. A commit of its own that arrives later for
// one closed here is answered without being passed on; see msgSendBody.
void ObjCBridge::closeGuestTransactions() {
    const int open = guest_transactions_;
    guest_transactions_ = 0;
    guest_transactions_closed_ += open;
#if TARGET_OS_IPHONE
    for (int i = 0; i < open; ++i) [CATransaction commit];
#endif
    static int said = 0;
    if (said++ < 3) {
        NSLog(@"ios32: the guest left %d Core Animation transaction%s open as its "
              @"callback returned; committed for it",
              open, open == 1 ? "" : "s");
    }
}
