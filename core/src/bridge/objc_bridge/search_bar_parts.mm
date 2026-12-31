// Part of core/src/bridge/objc_bridge.mm: the views a search bar says it has.
//
// An app of the era gave its search bar a look by taking it apart: the background, the first
// of the bar's -subviews, taken out; a picture put in at index 1, over the background and
// under the field; the field looked for by its class. Today's UIKit has the field and the
// Cancel button in a view of its own, _UI by name, which is kept from an app
// (uikitPrivateView), and they with it: an app found neither. It raises at the bar's next
// layout where the background has gone, and moves what an app put under the field over it.
//
// So the app is told what an iPhone of iOS 9 told it (tools/devprobe,
// fw_search_bar_parts.m): the scopes, the background, the Cancel button, the field, and then
// what the app has added. One linked before iOS 7 has them in the bar itself, a later one in
// a plain view that is the bar's only one. See docs/uikit.md, "The parts of a search bar".

// On a part an app has taken out, which stays where it is and is not seen: how much of it was.
static char kIos32PartTakenOut;

// The plain view of a search bar's that everything of it is in.
static UIView* Ios32InsideOfASearchBar(UIView* bar) {
    if (![bar isKindOfClass:UISearchBar.class]) return nil;
    UIView* const first = bar.subviews.firstObject;
    return object_getClass(first) == UIView.class ? first : nil;
}

static bool ios32IsUIKitsPart(UIView* v) {
    return uikitPrivateView((const void*)v) || strncmp(object_getClassName(v), "UISearchBar", 11) == 0;
}

static void ios32PartsIn(UIView* in, bool uikits, NSMutableArray* into) {
    UIView* field = nil;
    for (UIView* v in in.subviews) {
        if (objc_getAssociatedObject(v, &kIos32PartTakenOut)) continue;
        if (uikitPrivateView((const void*)v)) ios32PartsIn(v, true, into);
        else if (uikits && [v isKindOfClass:UITextField.class]) field = v;
        else if (uikits && [v isKindOfClass:UISegmentedControl.class]) [into insertObject:v atIndex:0];
        // Of what is in a view of UIKit's, what a user can press and nothing else.
        else if (!uikits || ([v isKindOfClass:UIControl.class] && !v.hidden && v.alpha > 0)) [into addObject:v];
    }
    if (field) [into addObject:field];
}

// What a view of a search bar says is in it, the bar's own or its plain one's; nil for any
// other view.
static NSArray* Ios32PartsOfASearchBar(UIView* view) {
    UIView* inside = Ios32InsideOfASearchBar(view);
    if (!inside && object_getClass(view) == UIView.class && Ios32InsideOfASearchBar(view.superview) == view) inside = view;
    if (!inside) return nil;
    if (inside != view && guestLinkedSdkTold() >= 7.0) return @[ inside ];
    NSMutableArray* const parts = [NSMutableArray array];
    ios32PartsIn(inside, false, parts);
    return parts;
}

// Whose subview a view in a search bar is, where UIKit's answer is not the era's: `told`,
// nil for a part that was taken out.
static bool Ios32HolderOfAPart(UIView* part, UIView** told) {
    if (objc_getAssociatedObject(part, &kIos32PartTakenOut)) {
        *told = nil;
        return true;
    }
    UIView* up = part.superview;
    const bool uikits = up && uikitPrivateView((const void*)up);
    while (up && uikitPrivateView((const void*)up)) up = up.superview;
    if (!up || object_getClass(up) != UIView.class || Ios32InsideOfASearchBar(up.superview) != up) return false;
    *told = guestLinkedSdkTold() < 7.0 ? up.superview : up;
    return uikits || *told != up;
}

// The place in UIKit's own order of one an app names in the list above, for a view it puts
// into the bar or its plain view: under what the app was told is there.
static NSInteger Ios32PlaceAmongParts(UIView* view, NSInteger asked) {
    UIView* const inside = Ios32InsideOfASearchBar(view) ?: view;
    NSMutableArray* const parts = [NSMutableArray array];
    ios32PartsIn(inside, false, parts);
    if (asked < 0 || asked >= (NSInteger)parts.count) return asked < 0 ? 0 : (NSInteger)inside.subviews.count;
    UIView* there = parts[asked];
    while (there.superview != inside) there = there.superview;
    return (NSInteger)[inside.subviews indexOfObjectIdenticalTo:there];
}

// An app takes one of UIKit's parts out, which UIKit must go on having. It is made clear, as
// a layout leaves what is clear and shows again what is hidden.
static bool Ios32TakesAPartOut(UIView* part) {
    UIView* told = nil;
    if (!Ios32HolderOfAPart(part, &told) && !Ios32InsideOfASearchBar(part.superview.superview)) return false;
    if (objc_getAssociatedObject(part, &kIos32PartTakenOut)) return true;
    if (!ios32IsUIKitsPart(part) && !uikitPrivateView((const void*)part.superview)) return false;
    objc_setAssociatedObject(part, &kIos32PartTakenOut, @(part.alpha), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [part resignFirstResponder];
    part.alpha = 0;
    return true;
}

// And puts it into a view again.
static void Ios32PutsAPartBack(UIView* part) {
    NSNumber* const was = objc_getAssociatedObject(part, &kIos32PartTakenOut);
    if (!was) return;
    if (part.alpha == 0) part.alpha = was.doubleValue;
    objc_setAssociatedObject(part, &kIos32PartTakenOut, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// A layout puts UIKit's parts straight over one another, and what an app had put between
// them over them all. Each view of the app's goes back under the one it was under.
static void Ios32KeepUnderTheParts(UIView* inside, NSArray* was) {
    UIView* over = nil;
    for (UIView* v in was.reverseObjectEnumerator) {
        if (v.superview != inside) continue;
        NSArray* const now = inside.subviews;
        if (over && !ios32IsUIKitsPart(v) && [now indexOfObjectIdenticalTo:v] > [now indexOfObjectIdenticalTo:over])
            [inside insertSubview:v belowSubview:over];
        over = v;
    }
}
