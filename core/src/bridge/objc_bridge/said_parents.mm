// Part of core/src/bridge/objc_bridge.mm: a controller whose parent the app
// says, and whose view it puts somewhere else.

// Before iPhone OS 5 an app had no -addChildViewController:. One that laid its
// pages by hand said the parent through key-value coding,
//
//     [settings setValue:home forKey:@"parentViewController"];
//
// or in a class with a -parentViewController of its own, so that the page's
// -navigationController answered, and put the page's view into any view it liked.
// Since iOS 5 UIKit looks, as a view goes into a window, whether the controller's
// parent is one of those whose views it goes into, and raises
// UIViewControllerHierarchyInconsistency where it is not -- on iOS 9 of an app
// linked against 5.0 or later only (tools/devprobe's fw_parent_key). Today's asks
// what the launcher was linked against. The game's settings never opened.
//
// So of an app linked before 5.0 UIKit is not told a parent said by the key. It
// then takes the controller for one that has none, which is how UIKit of the time
// took each: it is told of its appearance in the window's own view, and of none in
// another controller's (appearanceIsLeftUntold). The app is told the parent it
// said, and so are the questions UIKit answers by going from parent to parent.
//
// What a getter of the app's own answers is told to UIKit only where UIKit itself
// has made the page a child of that controller, whatever the app was linked
// against. Outside a window today's UIKit asks such a page for its parent, finds
// itself at the page again and asks, for ever: loading the page's view ended the
// launcher, on iOS 16 and since.

#if TARGET_OS_IPHONE
bool saidParentsWanted() {
    static const bool off = [] {
        const char* v = getenv("IOS32_SAID_PARENTS");
        return v && *v == '0';
    }();
    return !off && g_bridge;
}

bool parentsAreUnchecked() {
    return saidParentsWanted() && !aHierarchyIsChecked(guestLinkedSdkTold());
}

// Whether the view of `vc` is, or is on its way to be, in the view of `parent`,
// at any depth: all UIKit asks.
bool isInTheViewOf(UIViewController* vc, id parent) {
    int depth = 0;
    for (UIView* v = vc.viewIfLoaded; v && ++depth < 1000;
         v = v == (UIView*)t_guest_added_view ? (UIView*)t_guest_adding_into : v.superview) {
        if (v.nextResponder == parent && v != vc.viewIfLoaded) return true;
    }
    return false;
}

// Whether the view of `vc` is in one the app is putting into another now.
bool isBeingPutIn(UIViewController* vc) {
    UIView* const added = (UIView*)t_guest_added_view;
    return added && vc.viewIfLoaded && [vc.viewIfLoaded isDescendantOfView:added];
}

// What the frameworks are told of `said`, the parent `vc` answers with. `own`: by
// a method of the app's.
static id parentForTheFrameworks(UIViewController* vc, id said, bool own) {
    if (!said || t_guest_asking_kvc > 0 || !NSThread.isMainThread || !saidParentsWanted() ||
        ![said isKindOfClass:UIViewController.class] ||
        guestAsksContainer(vc, containerGetterOf(@selector(parentViewController))))
        return said;
    const bool child = [((UIViewController*)said).childViewControllers containsObject:vc];
    if (own && !child && t_asking_the_app > 0) return said;
    if (!own || child) {
        if (t_climbing_parents > 0 || !parentsAreUnchecked() || !vc.viewIfLoaded) return said;
        const bool put_in = isBeingPutIn(vc);
        if (!put_in && !objc_getAssociatedObject(vc, &kIos32SaidParent)) return said;
        // One that UIKit was told of as a child is that until the app moves its view.
        if ((!put_in && child) || isInTheViewOf(vc, said)) return said;
    }
    static std::atomic<uint32_t> told{0};
    if (told.fetch_add(1, std::memory_order_relaxed) < 4) {
        NSLog(@"ios32: %s says its parent is %s, which UIKit has not made it a child of; UIKit is "
              @"not told",
              object_getClassName(vc), object_getClassName(said));
    }
    return nil;
}

// And the two an app sends such a page to have a screen come or go. UIKit goes to
// the last of the parents that were said to it for either.
static UIViewController* theOneThatPresentsFor(UIViewController* vc, IMP uikits_parent) {
    if (!NSThread.isMainThread || !parentsAreUnchecked()) return nil;
    UIViewController* at = vc;
    for (int depth = 0; depth < 32 && objc_getAssociatedObject(at, &kIos32SaidParent); ++depth) {
        UIViewController* const up =
            ((id (*)(id, SEL))uikits_parent)(at, @selector(parentViewController));
        if (!up || up == vc || [up.childViewControllers containsObject:at]) break;
        at = up;
    }
    return at == vc ? nil : at;
}

// The parent `page` was said to have is on its way out. UIKit keeps the parent
// without holding it, and what the key wrote stood when the parent had gone: iOS 16
// goes from parent to parent as a view has disappeared, and ended the launcher
// (fw.parentkey.root). One that has another parent by now keeps that. UIKit's own
// two are asked: the parent is half gone, and is to be sent nothing.
static char kIos32PagesOfASaidParent;
static IMP g_uikits_parent = nullptr, g_uikits_set_value = nullptr;
static void aSaidParentHasEnded(id page, const void* parent) {
    const SEL asks = @selector(parentViewController), says = @selector(setValue:forKey:);
    if (((const void* (*)(id, SEL))g_uikits_parent)(page, asks) == parent)
        ((void (*)(id, SEL, id, NSString*))g_uikits_set_value)(page, says, nil, @"parentViewController");
}

static void hearTheEndOfASaidParent(id parent, UIViewController* page) {
    Ios32SaidParentEnd* end = objc_getAssociatedObject(parent, &kIos32PagesOfASaidParent);
    if (!end) {
        end = [[[Ios32SaidParentEnd alloc] init] autorelease];
        // By its address: the table is never to ask a guest's -hash or -isEqual:.
        end->end_pages = [[NSHashTable alloc]
            initWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality
                   capacity:1];
        end->end_parent = (const void*)parent;
        end->end_tell = aSaidParentHasEnded;
        objc_setAssociatedObject(parent, &kIos32PagesOfASaidParent, end, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    [end->end_pages addObject:page];
}

static void installSaidParents(void) {
    if (!parentsAreUnchecked()) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class const c = UIViewController.class;
        SEL const asks = @selector(parentViewController), says = @selector(setValue:forKey:);
        IMP const parent = uikitsOwn(c, asks), set = uikitsOwn(c, says);
        g_uikits_parent = parent, g_uikits_set_value = set;
        putInPlace(c, asks, imp_implementationWithBlock(^id(UIViewController* self) {
            return parentForTheFrameworks(self, ((id (*)(id, SEL))parent)(self, asks), false);
        }));
        putInPlace(c, says, imp_implementationWithBlock(^(UIViewController* self, id value, NSString* key) {
            if ([key isEqual:@"parentViewController"] && parentsAreUnchecked()) {
                objc_setAssociatedObject(self, &kIos32SaidParent, value ? @YES : nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                if (value) hearTheEndOfASaidParent(value, self);
            }
            ((void (*)(id, SEL, id, NSString*))set)(self, says, value, key);
        }));
        const std::pair<const char*, Class> climbers[] = {
            {"navigationController", UINavigationController.class},
            {"tabBarController", UITabBarController.class},
            {"splitViewController", UISplitViewController.class},
            {"presentedViewController", Nil},
            {"modalViewController", Nil},
            {"presentingViewController", Nil},
        };
        for (const auto& [name, container] : climbers) {
            SEL const climbs = sel_registerName(name);
            Class const kind = container;
            if (IMP const uikits = uikitsOwn(c, climbs)) {
                putInPlace(c, climbs, imp_implementationWithBlock(^id(UIViewController* self) {
                    const ClimbsParents climbing;
                    const id found = ((id (*)(id, SEL))uikits)(self, climbs);
                    if (found || !kind || !NSThread.isMainThread || t_climbing_parents > 32 ||
                        !parentsAreUnchecked() ||
                        !g_bridge->guestImplements((void*)self, "parentViewController"))
                        return found;
                    // Today's goes by the parent it keeps, and that of the time by
                    // what the controller answers.
                    const AsksTheApp asking;
                    UIViewController* const up = self.parentViewController;
                    return !up || [up isKindOfClass:kind] ? up : ((id (*)(id, SEL))objc_msgSend)(up, climbs);
                }));
            }
        }
        SEL const present = @selector(presentViewController:animated:completion:);
        SEL const dismiss = @selector(dismissViewControllerAnimated:completion:);
        IMP const presents = uikitsOwn(c, present), dismisses = uikitsOwn(c, dismiss);
        typedef void (^Done)(void);
        putInPlace(c, present, imp_implementationWithBlock(^(UIViewController* self, id shown, BOOL animated, Done done) {
            if (UIViewController* const by = theOneThatPresentsFor(self, parent))
                [by presentViewController:shown animated:animated completion:done];
            else
                ((void (*)(id, SEL, id, BOOL, Done))presents)(self, present, shown, animated, done);
        }));
        putInPlace(c, dismiss, imp_implementationWithBlock(^(UIViewController* self, BOOL animated, Done done) {
            if (UIViewController* const by = theOneThatPresentsFor(self, parent))
                [by dismissViewControllerAnimated:animated completion:done];
            else
                ((void (*)(id, SEL, BOOL, Done))dismisses)(self, dismiss, animated, done);
        }));
    });
}
#endif
