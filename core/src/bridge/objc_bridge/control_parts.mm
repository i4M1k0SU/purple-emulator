// Part of core/src/bridge/objc_bridge.mm: what UIKit's controls say they are made of.
//
// An app of the era reached into a control for what UIKit had no call for: a picture put into
// a bar over its ground and under its buttons, the dots of a page control given pictures of
// the app's own, a segment coloured, the lines across a picker hidden. It did so by the
// control's -subviews and by a place in them, and an iPhone of iOS 9 still had the parts an
// app of its SDK knew. Today's UIKit has others, in views of its own that an app is not told
// of (uikitPrivateView): a list was empty or short, the app's index was past its end, and a
// picture for the ground of a bar covered its title and its buttons.
//
// So each says what an iPhone of iOS 9 said (tools/devprobe, fw_control_parts.m,
// fw_bar_ground.m, fw_parts_changed.m). See docs/uikit.md, "The parts of a control".

// ---- The bars
//
// The parts of a bar are its ground and then its items: a title, buttons, an app's own views in
// them. UIKit of today has the items in one view that cannot be parted, so an app's view lies
// under them all or over them all; which place among them the app gave it is remembered.

// On a view an app put into a control: in a bar, 0 for under the ground and else 1 and how many
// of the items are under it. And, on the same view, its place among those of the same number.
static char kIos32SlotInABar, kIos32RankInABar;
// On an item of UIKit's an app has been told of, which is no view of the app's for it.
static char kIos32ToldOfInABar;
// On a bar: the ground it tells of, and whose items the bar had.
static char kIos32GroundOfABar, kIos32WhatABarHeld;

static bool Ios32IsABar(UIView* v) {
    return [v isKindOfClass:UINavigationBar.class] || [v isKindOfClass:UIToolbar.class] || [v isKindOfClass:UITabBar.class];
}

static NSNumber* ios32SlotOf(UIView* v) { return objc_getAssociatedObject(v, &kIos32SlotInABar); }

static void ios32PutAt(UIView* v, NSInteger slot, double rank) {
    objc_setAssociatedObject(v, &kIos32SlotInABar, @(slot), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(v, &kIos32RankInABar, @(rank), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// The ground a bar tells of, the first of its parts: a view of this side's right over what UIKit
// draws the bar on, which is none for a toolbar and a tab bar since iOS 26. What an app does to
// it is done to UIKit's by Ios32ShowTheGround: that one comes back with the bar's next page, which
// an iPhone's does not. Nil for one the app has taken out.
static UIView* Ios32GroundOfABar(UIView* bar) {
    UIView* ground = objc_getAssociatedObject(bar, &kIos32GroundOfABar);
    if (!ground) {
        ground = [[[Ios32BarGround alloc] initWithFrame:bar.bounds] autorelease];
        ground.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        objc_setAssociatedObject(bar, &kIos32GroundOfABar, ground, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        // UIView's own, as this is no view of the app's; see installTheBarsParts.
        SEL const at = @selector(insertSubview:atIndex:);
        ((void (*)(id, SEL, id, NSInteger))class_getMethodImplementation(UIView.class, at))(bar, at, ground, 0);
    }
    return ground.superview == bar ? ground : nil;
}

// What UIKit draws a bar on: the first it put in, which takes no touch.
static UIView* ios32UIKitsGround(UIView* bar) {
    for (UIView* v in bar.subviews)
        if (!ios32SlotOf(v) && ![v isKindOfClass:Ios32BarGround.class])
            return !v.userInteractionEnabled && uikitPrivateView((const void*)v) ? v : nil;
    return nil;
}

static void Ios32ShowTheGround(UIView* bar) {
    UIView* const told = objc_getAssociatedObject(bar, &kIos32GroundOfABar);
    if (!told) return;
    const CGFloat shown = told.superview != bar || told.hidden ? 0 : told.alpha;
    UIView* const uikits = ios32UIKitsGround(bar);
    CALayer* const mask = uikits.layer.mask;
    if (!uikits || (mask ? mask.opacity : 1) == (float)shown) return;
    if (shown == 1) {
        uikits.layer.mask = nil;
        return;
    }
    // By a mask, as UIKit gives the view its own alpha again at the bar's next page.
    CALayer* const through = mask ?: [CALayer layer];
    [CATransaction begin];
    CATransaction.disableActions = YES;
    through.frame = CGRectMake(-10000, -10000, 20000, 20000);
    through.backgroundColor = UIColor.blackColor.CGColor;
    through.opacity = (float)shown;
    uikits.layer.mask = through;
    [CATransaction commit];
}

// The views an app gave a bar's items, and what tells one lot of items from the next.
static NSArray* ios32ViewsInTheItems(UIView* bar, NSMutableData* held) {
    NSMutableArray* const own = [NSMutableArray array];
    auto hold = [&](id one) { [held appendBytes:&one length:sizeof one]; };
    auto from = [&](NSArray<UIBarButtonItem*>* items) {
        for (UIBarButtonItem* item in items)
            if (UIView* const v = item.customView) [own addObject:v];
    };
    if ([bar isKindOfClass:UINavigationBar.class]) {
        UINavigationItem* const top = ((UINavigationBar*)bar).topItem;
        hold(top);
        if (top.titleView) [own addObject:top.titleView];
        from(top.leftBarButtonItems);
        from(top.rightBarButtonItems);
    } else if ([bar isKindOfClass:UIToolbar.class]) {
        for (UIBarButtonItem* item in ((UIToolbar*)bar).items) hold(item);
        from(((UIToolbar*)bar).items);
    } else {
        for (UITabBarItem* item in ((UITabBar*)bar).items) hold(item);
    }
    return own;
}

static void ios32ItemsIn(UIView* v, NSArray* own, NSMutableArray* into) {
    if (v.hidden || ios32SlotOf(v)) return;
    if ([own indexOfObjectIdenticalTo:v] != NSNotFound) {
        [into addObject:v];
        return;
    }
    const NSUInteger had = into.count;
    for (UIView* s in v.subviews) ios32ItemsIn(s, own, into);
    // A button of UIKit's is one part, whatever it is made of; the wrapper of a view is not.
    if (![v isKindOfClass:UIControl.class]) return;
    for (NSUInteger i = had; i < into.count; ++i)
        if ([own indexOfObjectIdenticalTo:into[i]] != NSNotFound) return;
    [into removeObjectsInRange:NSMakeRange(had, into.count - had)];
    [into addObject:v];
}

static bool ios32HasAButton(UIView* v) {
    if ([v isKindOfClass:UIButton.class]) return true;
    for (UIView* s in v.subviews)
        if (ios32HasAButton(s)) return true;
    return false;
}

static NSArray* ios32ItemsOfABar(UIView* bar) {
    NSMutableArray* const items = [NSMutableArray array];
    NSArray* const own = ios32ViewsInTheItems(bar, nil);
    UIView* const ground = Ios32GroundOfABar(bar);
    for (UIView* v in bar.subviews)
        if (v != ground) ios32ItemsIn(v, own, items);
    // A tab bar of iOS 26 has each button twice, once as it looks when it is chosen.
    const NSUInteger tabs = [bar isKindOfClass:UITabBar.class] ? ((UITabBar*)bar).items.count : items.count;
    if (items.count > tabs) [items removeObjectsInRange:NSMakeRange(0, items.count - tabs)];
    if (![bar isKindOfClass:UINavigationBar.class]) return items;
    // The title came first, then the buttons from the left. UIKit's title is the one with no
    // button in it.
    UIView* const title = ((UINavigationBar*)bar).topItem.titleView;
    auto place = [&](UIView* v) {
        const bool first = v == title || ([own indexOfObjectIdenticalTo:v] == NSNotFound && !ios32HasAButton(v));
        return first ? -CGFLOAT_MAX : [v convertPoint:CGPointZero toView:bar].x;
    };
    [items sortWithOptions:NSSortStable
           usingComparator:^NSComparisonResult(UIView* one, UIView* other) {
               const CGFloat a = place(one), b = place(other);
               return a < b ? NSOrderedAscending : a > b ? NSOrderedDescending : NSOrderedSame;
           }];
    return items;
}

// The app's views in a bar, from the lowest to the highest.
static NSArray* ios32AppsInABar(UIView* bar) {
    NSMutableArray* const apps = [NSMutableArray array];
    for (UIView* v in bar.subviews)
        if (ios32SlotOf(v)) [apps addObject:v];
    [apps sortWithOptions:NSSortStable
          usingComparator:^NSComparisonResult(UIView* one, UIView* other) {
              const NSComparisonResult by_slot = [ios32SlotOf(one) compare:ios32SlotOf(other)];
              return by_slot != NSOrderedSame ? by_slot
                                              : [objc_getAssociatedObject(one, &kIos32RankInABar)
                                                    compare:objc_getAssociatedObject(other, &kIos32RankInABar)];
          }];
    return apps;
}

static NSArray* ios32PartsOfABar(UIView* bar) {
    NSMutableArray* const parts = [NSMutableArray array];
    NSArray* const items = ios32ItemsOfABar(bar);
    for (UIView* item in items) objc_setAssociatedObject(item, &kIos32ToldOfInABar, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    UIView* const ground = Ios32GroundOfABar(bar);
    NSInteger below = 0;
    for (UIView* app in ios32AppsInABar(bar)) {
        const NSInteger slot = ios32SlotOf(app).integerValue;
        for (; below < slot && below <= (NSInteger)items.count; ++below)
            if (UIView* const part = below ? items[below - 1] : ground) [parts addObject:part];
        [parts addObject:app];
    }
    for (; below <= (NSInteger)items.count; ++below)
        if (UIView* const part = below ? items[below - 1] : ground) [parts addObject:part];
    return parts;
}

// Puts what a bar holds in the order it is to be drawn: UIKit moves its own views over an
// app's as it lays a bar out. The bar's next items go over what an app put over the last.
//
// An app linked before iOS 5 knew bars that drew their ground themselves, under every view in
// them, so that a picture at the very back was seen. iOS 9 has it under the ground for them too,
// which is the ground it was put there to replace, so here it is over it.
static void Ios32SettleABar(UIView* bar) {
    NSArray* const apps = ios32AppsInABar(bar);
    if (!apps.count && !objc_getAssociatedObject(bar, &kIos32GroundOfABar)) return;
    Ios32ShowTheGround(bar);
    NSMutableData* const held = [NSMutableData data];
    ios32ViewsInTheItems(bar, held);
    NSData* const before = objc_getAssociatedObject(bar, &kIos32WhatABarHeld);
    if (![held isEqualToData:before]) {
        objc_setAssociatedObject(bar, &kIos32WhatABarHeld, held, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        double rank = 0;
        if (before)
            for (UIView* app in apps) ios32PutAt(app, MIN(ios32SlotOf(app).integerValue, 1), ++rank);
    }
    const NSInteger items = (NSInteger)ios32ItemsOfABar(bar).count;
    UIView *const ground = Ios32GroundOfABar(bar), *const uikits = ios32UIKitsGround(bar);
    NSMutableArray *const under = [NSMutableArray array], *const among = [NSMutableArray array], *const over = [NSMutableArray array];
    for (UIView* app in apps) {
        const NSInteger slot = ios32SlotOf(app).integerValue;
        [(slot == 0 && guestLinkedSdkTold() >= 5.0 ? under : items && slot > items ? over : among) addObject:app];
    }
    if (uikits) [under addObject:uikits];
    if (ground) [under addObject:ground];
    [under addObjectsFromArray:among];
    for (UIView* v in bar.subviews)
        if (v != ground && v != uikits && !ios32SlotOf(v)) [under addObject:v];
    [under addObjectsFromArray:over];
    if ([under isEqualToArray:bar.subviews]) return;
    // UIView's own, as a bar of UIKit's has a mind of its own of where a view goes.
    SEL const front = @selector(bringSubviewToFront:);
    IMP const brings = class_getMethodImplementation(UIView.class, front);
    for (UIView* v in under) ((void (*)(id, SEL, id))brings)(bar, front, v);
}

// An app puts a view into a bar, or moves it there: where it is to go, by what the app was told
// is in it. The view it names or the index it gives is of that list, and UIKit is given one of
// its own (`beside`, `index`).
static void Ios32PutsIntoABar(UIView* bar, SEL how, UIView* view, UIView** beside, NSInteger* index) {
    const char* const sel = sel_getName(how);
    NSArray* const items = ios32ItemsOfABar(bar);
    NSArray* const told = ios32PartsOfABar(bar);
    NSMutableArray* const apps = [NSMutableArray arrayWithArray:ios32AppsInABar(bar)];
    [apps removeObjectIdenticalTo:view];
    UIView* const ground = Ios32GroundOfABar(bar);
    const NSInteger over = (NSInteger)items.count + 1;
    NSInteger slot = over;
    UIView *after = nil, *before = nil;  // Of the app's own.
    bool lowest = false;                 // Right over a part of UIKit's, and so under the app's there.
    auto under = [&](UIView* there) {
        const NSUInteger item = [items indexOfObjectIdenticalTo:there];
        if (there == ground) slot = 0;
        else if (item != NSNotFound) slot = (NSInteger)item + 1;
        else if (ios32SlotOf(there)) slot = ios32SlotOf(before = there).integerValue;
    };
    if (strcmp(sel, "insertSubview:atIndex:") == 0) {
        if (*index < (NSInteger)told.count) under(told[*index < 0 ? 0 : *index]);
    } else if (strcmp(sel, "insertSubview:belowSubview:") == 0) {
        under(*beside);
    } else if (strcmp(sel, "insertSubview:aboveSubview:") == 0) {
        const NSUInteger item = [items indexOfObjectIdenticalTo:*beside];
        lowest = *beside == ground || item != NSNotFound;
        if (lowest) slot = *beside == ground ? 1 : (NSInteger)item + 2;
        else if (ios32SlotOf(*beside)) slot = ios32SlotOf(after = *beside).integerValue;
    } else if (strcmp(sel, "sendSubviewToBack:") == 0) {
        if (!ios32SlotOf(view)) return;
        slot = 0;
        for (UIView* app in apps)
            if (!before && ios32SlotOf(app).integerValue == 0) before = app;
    } else if (strcmp(sel, "bringSubviewToFront:") == 0) {
        // One of the items: they all come over what the app has put over them.
        if ([items indexOfObjectIdenticalTo:view] != NSNotFound)
            for (UIView* app in apps)
                if (ios32SlotOf(app).integerValue >= over) ios32PutAt(app, over - 1, [objc_getAssociatedObject(app, &kIos32RankInABar) doubleValue]);
        if (!ios32SlotOf(view)) return;
    }
    NSUInteger at = 0;
    while (at < apps.count && apps[at] != before && ios32SlotOf(apps[at]).integerValue <= (lowest ? slot - 1 : slot)) {
        ++at;
        if (after && apps[at - 1] == after) break;
    }
    ios32PutAt(view, slot, 0);
    [apps insertObject:view atIndex:at];
    double rank = 0;
    for (UIView* app in apps) ios32PutAt(app, ios32SlotOf(app).integerValue, ++rank);
    if (index) *index = (NSInteger)bar.subviews.count;
    while (beside && *beside && (*beside).superview && (*beside).superview != bar) *beside = (*beside).superview;
}

// What of the app's a touch in a bar meets that UIKit gives to its view of the items, where no
// item is: an app's button in a bar was pressed there, though the next page's items lay over it.
static UIView* Ios32TouchedUnderTheItems(UIView* bar, UIView* hit, CGPoint at, UIEvent* event) {
    NSArray* const apps = ios32AppsInABar(bar);
    if (!hit || !apps.count) return nil;
    NSArray* const items = ios32ItemsOfABar(bar);
    for (UIView* up = hit; up && up != bar; up = up.superview)
        if (ios32SlotOf(up) || [items indexOfObjectIdenticalTo:up] != NSNotFound) return nil;
    for (UIView* app in apps.reverseObjectEnumerator)
        if (UIView* const met = [app hitTest:[bar convertPoint:at toView:app] withEvent:event]) return met;
    return nil;
}

// ---- What else an app looked into

// The segments of a segmented control are UIKit's own kind of image view, among plain ones.
static void ios32SegmentsIn(UIView* v, NSMutableArray* into) {
    for (UIView* s in v.subviews) {
        if (ios32SlotOf(s)) continue;
        if (![s isKindOfClass:UIImageView.class]) ios32SegmentsIn(s, into);
        else if (object_getClass(s) != UIImageView.class) [into addObject:s];
    }
}

// From the last to the first, once they have been laid out.
static NSArray* ios32PartsOfSegments(UISegmentedControl* control) {
    NSMutableArray* const parts = [NSMutableArray array];
    ios32SegmentsIn(control, parts);
    if (parts.count != control.numberOfSegments) return nil;
    [parts sortWithOptions:NSSortStable
           usingComparator:^NSComparisonResult(UIView* one, UIView* other) {
               const CGFloat a = one.frame.origin.x, b = other.frame.origin.x;
               return a > b ? NSOrderedAscending : a < b ? NSOrderedDescending : NSOrderedSame;
           }];
    return parts;
}

// The two pictures of a progress view: the whole way, and as far as it has come.
static void ios32PicturesIn(UIView* v, NSMutableArray* into) {
    for (UIView* s in v.subviews) {
        if (ios32SlotOf(s)) continue;
        if ([s isKindOfClass:UIImageView.class]) [into addObject:s];
        else ios32PicturesIn(s, into);
    }
}

// ---- The wheels of a picker

// On a picker: the views made for the parts UIKit no longer has.
static char kIos32PickersParts;

// The `i`th of those, made where it is not there yet: under `under`, or over all.
static UIView* ios32MadePart(UIView* in, NSUInteger i, CGRect frame, UIView* under, UIColor* colour = nil) {
    NSMutableArray* const made = objc_getAssociatedObject(in, &kIos32PickersParts);
    if (made.count <= i) {
        UIView* const one = [[[UIView alloc] initWithFrame:frame] autorelease];
        one.backgroundColor = colour;
        one.userInteractionEnabled = NO;
        ios32PutAt(one, -1, 0);
        [made addObject:one];
        if (under) [in insertSubview:one belowSubview:under];
        else [in addSubview:one];
    }
    UIView* const one = made[i];
    if (!CGRectEqualToRect(one.frame, frame)) one.frame = frame;
    return one;
}

static void ios32TablesIn(UIView* v, NSMutableArray* into) {
    for (UIView* s in v.subviews) {
        if ([s isKindOfClass:UITableView.class]) [into addObject:s];
        else ios32TablesIn(s, into);
    }
}

// The wheels and the mark across them, which are what UIKit has in a picker.
static NSArray* ios32UIKitsInAPicker(UIView* picker) {
    NSMutableArray* const uikits = [NSMutableArray array];
    for (UIView* v in picker.subviews)
        if (!ios32SlotOf(v)) [uikits addObject:v];
    return uikits;
}

// What a picker of the app's is drawn with that UIKit's is not, as it is made and at each layout.
//
// Before iOS 7 it was opaque: a white drum in a frame of its own, whatever stood behind it. An
// iPhone of iOS 9 draws it so for an app linked against 4.3 or 6.1, with a backgroundColor of
// clear as well, and clear for one linked against 7.0 (tools/devprobe, fw.picker.*). Today's is
// always clear, so its black rows were lost on whatever dark view the app had put it over -- an
// action sheet's panel, most often. So it has a white ground below its wheels, which is the first
// of its parts and goes as an app hides it or takes it out. A date picker's wheels are a
// UIPickerView of UIKit's own, made with it, and come this way too.
//
// From iOS 7 on it had two lines across its wheels, which an app coloured or hid. Today's has a
// grey field there in their place, so an app of that day has the lines again.
static void Ios32DressAPicker(UIView* picker) {
    if (!objc_getAssociatedObject(picker, &kIos32PickersParts))
        objc_setAssociatedObject(picker, &kIos32PickersParts, [NSMutableArray array], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    const CGSize size = picker.bounds.size;
    if (guestLinkedSdkTold() < 7.0) {
        UIView* const ground = ios32MadePart(picker, 0, CGRectMake(0, 0, size.width, size.height), nil, UIColor.whiteColor);
        if (ground.superview == picker && picker.subviews.firstObject != ground) [picker sendSubviewToBack:ground];
        return;
    }
    NSArray* const uikits = ios32UIKitsInAPicker(picker);
    if (uikits.count < 2) return;
    ((UIView*)uikits[1]).hidden = YES;
    const CGFloat y = floor(size.height / 2);
    UIColor* const grey = [UIColor colorWithWhite:0 alpha:0.2];
    ios32MadePart(picker, 0, CGRectMake(0, y - 17.5, size.width, 0.5), nil, grey);
    ios32MadePart(picker, 1, CGRectMake(0, y + 17, size.width, 0.5), nil, grey);
}

static bool Ios32IsDressed(UIView* picker) { return objc_getAssociatedObject(picker, &kIos32PickersParts) != nil; }

static NSArray* ios32PartsOfAPicker(UIPickerView* picker) {
    NSArray* const uikits = ios32UIKitsInAPicker(picker);
    if (!uikits.count) return nil;
    NSMutableArray* const parts = [NSMutableArray array];
    Ios32DressAPicker(picker);
    if (guestLinkedSdkTold() >= 7.0) {
        [parts addObject:uikits[0]];
        for (UIView* line in (NSArray*)objc_getAssociatedObject(picker, &kIos32PickersParts))
            if (line.superview == picker) [parts addObject:line];
        return parts;
    }
    // Before it, a ground, and for each wheel its paper, its rows and its shade, with a bar and a
    // glass across it where the picker has a mark, and an edge to either side; and a frame over all.
    // UIKit has the rows and one mark. The others are clear and are there to be told.
    NSUInteger next = 0;
    UIView* under = uikits[0];
    auto part = [&](CGRect frame) {
        UIView* const one = ios32MadePart(picker, next++, frame, under);
        if (one.superview == picker) [parts addObject:one];
    };
    const CGSize size = picker.bounds.size;
    const CGFloat y = floor(size.height / 2) - 22;
    const bool marked = picker.showsSelectionIndicator;
    NSArray* const wheels = [uikits[0] subviews];
    CGFloat wide = 0, x = 11;
    for (NSUInteger i = 0; i < wheels.count; ++i) wide += [picker rowSizeForComponent:(NSInteger)i].width;
    const CGFloat room = size.width - 22 - 2 * ((CGFloat)wheels.count - 1);
    part(CGRectMake(0, 0, size.width, size.height));
    for (NSUInteger i = 0; i < wheels.count; ++i) {
        const CGFloat own = wide > 0 ? floor([picker rowSizeForComponent:(NSInteger)i].width * room / wide) : room;
        const CGRect whole = CGRectMake(x, 0, own, size.height);
        NSMutableArray* const tables = [NSMutableArray array];
        ios32TablesIn(wheels[i], tables);
        if (marked) part(CGRectMake(i ? x - 2 : x - 1, y, i ? 2 : 1, 48));
        part(whole);
        if (marked && !i && uikits.count > 1) [parts addObject:uikits[1]];
        else if (marked) part(CGRectMake(x, y, own, 44));
        if (tables.count) [parts addObject:tables.lastObject];
        under = nil;
        part(whole);
        if (marked) part(CGRectMake(x, y, own, 62));
        under = uikits[0];
        x += own + 2;
    }
    under = nil;
    if (marked) part(CGRectMake(x - 2, y, 1, 48));
    part(CGRectMake(0, 0, size.width, size.height));
    return parts;
}

// ---- What a control says, and what an app does to it

// What a control tells the app it is made of; nil for any other view, and where UIKit's own
// answer will do.
static NSArray* Ios32PartsOfAControl(UIView* view) {
    NSMutableArray* parts = nil;
    if (Ios32IsABar(view)) return ios32PartsOfABar(view);
    if ([view isKindOfClass:UISegmentedControl.class]) {
        parts = (NSMutableArray*)ios32PartsOfSegments((UISegmentedControl*)view);
    } else if ([view isKindOfClass:UIPickerView.class]) {
        parts = (NSMutableArray*)ios32PartsOfAPicker((UIPickerView*)view);
    } else if ([view isKindOfClass:UIProgressView.class]) {
        ios32PicturesIn(view, parts = [NSMutableArray array]);
        if (!parts.count) parts = nil;
    } else if ([view isKindOfClass:UIDatePicker.class]) {
        for (UIView* v in view.subviews)
            if ([v isKindOfClass:UIPickerView.class]) parts = [NSMutableArray arrayWithObject:v];
    }
    if (!parts) return nil;
    for (UIView* v in view.subviews)
        if (ios32SlotOf(v).integerValue > 0) [parts addObject:v];
    return parts;
}

static bool ios32HasParts(UIView* view) {
    return Ios32IsABar(view) || [view isKindOfClass:UISegmentedControl.class] || [view isKindOfClass:UIPickerView.class] ||
           [view isKindOfClass:UIProgressView.class] || [view isKindOfClass:UIDatePicker.class];
}

// Whose subview a part is said to be, where a view of UIKit's is between; nil for any other.
static UIView* Ios32ControlOfAPart(UIView* part) {
    UIView* up = part.superview;
    if (!up || ios32HasParts(up)) return nil;
    for (; up && !ios32HasParts(up); up = up.superview)
        if (ios32SlotOf(up)) return nil;
    return up && [Ios32PartsOfAControl(up) indexOfObjectIdenticalTo:part] != NSNotFound ? up : nil;
}

// An app puts a view into a control that has parts and is no bar, before UIKit hears of it.
static void Ios32PutsIntoAControl(UIView* control, UIView* view) {
    if (ios32HasParts(control) && !Ios32IsABar(control) && !ios32SlotOf(view)) ios32PutAt(view, 1, 0);
}

// ---- The colours of a segmented control
//
// Since iOS 13 the chosen segment is a white plate and every word is black, whatever tint the app
// gives. iOS 9 (tools/devprobe's fw_segment_colour) draws one of a later app in its tint, the chosen
// segment filled and the other words written in it. One of before iOS 7, in the two styles made for
// a bar, has the tint for its ground, darker where it is chosen, and white words; with none of its
// own the tint of the bar it is in, or black in a black one. The other styles of that time took no
// colour. So an app that gave one has it here, in what UIKit has for it, and is told what it gave
// itself of the ground and of the words. One that gave none has today's look, as a bar has, unless
// it gave the words a colour, which was chosen for the plate iOS had then: white, on blue.

static char kIos32StyleOfSegments, kIos32ColoursOfSegments;
static bool g_colouring_segments = false;
// UIKit's own setters. What is heard at the selector of one is noted as the word for this one
// control, and what the app gave every control by `+appearance` is not put into it any more.
static IMP g_writes_words_of_segments = nullptr, g_gives_segments_a_ground = nullptr;

// What an app of before iOS 7 is told of the style; today's answers 5 to everyone.
static NSInteger ios32StyleOfSegments(UISegmentedControl* control) {
    return [(NSNumber*)objc_getAssociatedObject(control, &kIos32StyleOfSegments) integerValue];
}

// "tint": the one the control is coloured with, in which case "ground" is the background colour
// the app itself gave, "words" its attributes by the state, and "where" which kind of bar it is in
// or look it is of (1: a black bar, whose colour it has; 2: a bar of glass; 3: the plain look of
// before iOS 7); nil where nothing is coloured.
static NSMutableDictionary* ios32ColoursOfSegments(UISegmentedControl* control) {
    return objc_getAssociatedObject(control, &kIos32ColoursOfSegments);
}

// The tint a view of the kind has by itself.
static UIColor* ios32TintOfAKind(Class kind) {
    const bool was = g_colouring_segments;
    g_colouring_segments = true;
    UIColor* const tint = ((UIView*)[[[kind alloc] init] autorelease]).tintColor;
    g_colouring_segments = was;
    return [tint retain];
}

// The tint given to the view itself, told from its kind's and from one only passed on to it.
static UIColor* ios32TintGivenTo(UIView* view, UIColor* kinds) {
    UIColor* const tint = view.tintColor;
    return [tint isEqual:kinds] || [tint isEqual:view.superview.tintColor] ? nil : tint;
}

// The app's own attributes of the words, by the state.
static NSMutableDictionary* ios32WordsOfSegments(UISegmentedControl* control) {
    NSMutableDictionary* words = ios32ColoursOfSegments(control)[@"words"];
    if (words) return words;
    words = [NSMutableDictionary dictionary];
    const bool was = g_colouring_segments;
    g_colouring_segments = true;
    for (NSNumber* state in @[ @(UIControlStateNormal), @(UIControlStateSelected) ])
        words[state] = [control titleTextAttributesForState:state.unsignedIntegerValue];
    g_colouring_segments = was;
    return words;
}

static UIColor* ios32TintOfSegments(UISegmentedControl* control, bool old, int& where) {
    static UIColor *const controls = ios32TintOfAKind(UISegmentedControl.class), *const bars = ios32TintOfAKind(UINavigationBar.class);
    where = 0;
    if ([control backgroundImageForState:UIControlStateNormal barMetrics:UIBarMetricsDefault]) return nil;
    UIView* bar = control.superview;
    while (bar && ![bar isKindOfClass:UINavigationBar.class] && ![bar isKindOfClass:UIToolbar.class]) bar = bar.superview;
    bool written = false;
    for (NSDictionary* of in ios32WordsOfSegments(control).allValues) written = written || of[NSForegroundColorAttributeName];
    if (!old) {
        // Since iOS 26 a control in a bar is of glass, whose chosen segment takes no colour.
        if (@available(iOS 26.0, macCatalyst 26.0, *)) where = bar ? 2 : 0;
        return [control.tintColor isEqual:controls] && !written ? nil : control.tintColor;
    }
    if (ios32StyleOfSegments(control) != 2 && ios32StyleOfSegments(control) != 3) {
        where = written ? 3 : 0;
        return written ? [UIColor colorWithWhite:0.87 alpha:1] : nil;
    }
    UIColor* tint = ios32TintGivenTo(control, controls);
    if (!tint && bar) tint = ios32TintGivenTo(bar, bars);
    if (!tint && bar && (((UINavigationBar*)bar).barStyle == UIBarStyleBlack || ((UINavigationBar*)bar).barStyle == UIBarStyleBlackTranslucent)) {
        where = 1;
        tint = UIColor.blackColor;
    }
    if (!tint && written) tint = [UIColor colorWithRed:0.47 green:0.6 blue:0.67 alpha:1];
    return tint && CGColorGetAlpha(tint.CGColor) < 1 ? [tint colorWithAlphaComponent:1] : tint;
}

static void ios32WriteTheSegmentsWords(UISegmentedControl* control, bool old) {
    NSMutableDictionary* const kept = ios32ColoursOfSegments(control);
    UIColor* const tint = kept[@"tint"];
    const int where = [kept[@"where"] intValue];
    NSDictionary* const words = kept[@"words"];
    NSDictionary *const all = words[@(UIControlStateNormal)], *const chosen = words[@(UIControlStateSelected)];
    NSMutableDictionary *const normal = [NSMutableDictionary dictionary], *const selected = [NSMutableDictionary dictionary];
    if (tint) {
        CGFloat r = 0, g = 0, b = 0;
        const double light = [tint getRed:&r green:&g blue:&b alpha:nullptr] ? 0.3 * r + 0.59 * g + 0.11 * b : 0;
        UIColor *word = tint, *plates = light > 0.6 ? UIColor.blackColor : UIColor.whiteColor;
        if (old) {
            // Grey on white, and where a black bar's black is under it.
            word = where ? [UIColor colorWithWhite:where == 1 ? 0.53 : 0.47 alpha:1] : light > 0.95 ? [UIColor colorWithWhite:0.73 alpha:1] : UIColor.whiteColor;
            plates = UIColor.whiteColor;
        } else if (where == 2) {
            plates = tint;
        }
        normal[NSForegroundColorAttributeName] = word;
        selected[NSForegroundColorAttributeName] = plates;
        [normal addEntriesFromDictionary:all ?: @{}];
        [selected addEntriesFromDictionary:all ?: @{}];
        [selected addEntriesFromDictionary:chosen ?: @{}];
    }
    auto const write = (void (*)(id, SEL, id, UIControlState))g_writes_words_of_segments;
    write(control, @selector(setTitleTextAttributes:forState:), tint ? normal : all, UIControlStateNormal);
    write(control, @selector(setTitleTextAttributes:forState:), tint ? selected : chosen, UIControlStateSelected);
}

// After anything that may have changed it. Under a dialogue every tint reads as its grey: what was
// read before stands.
static void Ios32ColourTheSegments(UISegmentedControl* control) {
    if (g_colouring_segments || control.tintAdjustmentMode == UIViewTintAdjustmentModeDimmed) return;
    const bool old = guestLinkedSdkTold() < 7.0;
    int where = 0;
    UIColor* const tint = ios32TintOfSegments(control, old, where);
    NSMutableDictionary* kept = ios32ColoursOfSegments(control);
    if (tint ? [tint isEqual:kept[@"tint"]] && where == [kept[@"where"] intValue] : !kept) return;
    if (!kept) {
        objc_setAssociatedObject(control, &kIos32ColoursOfSegments, kept = [NSMutableDictionary dictionary], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        kept[@"words"] = ios32WordsOfSegments(control);
        g_colouring_segments = true;
        kept[@"ground"] = control.backgroundColor;
        g_colouring_segments = false;
    }
    kept[@"tint"] = tint;
    kept[@"where"] = @(where);
    UIColor* plate = where == 1 ? [UIColor colorWithWhite:0.27 alpha:1] : where == 3 ? [UIColor colorWithRed:0.33 green:0.53 blue:0.93 alpha:1] : tint;
    CGFloat r = 0, g = 0, b = 0;
    if (old && !where && [tint getRed:&r green:&g blue:&b alpha:nullptr])
        plate = [UIColor colorWithRed:r * 2 / 3 green:g * 2 / 3 blue:b * 2 / 3 alpha:1];
    control.selectedSegmentTintColor = plate;
    ((void (*)(id, SEL, id))g_gives_segments_a_ground)(control, @selector(setBackgroundColor:), tint && old ? tint : kept[@"ground"]);
    ios32WriteTheSegmentsWords(control, old);
    if (!tint) objc_setAssociatedObject(control, &kIos32ColoursOfSegments, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

// ---- The dots of a page control
//
// A view each, in the control itself: before iOS 7 an image view of six points, ten from the
// next, whose picture an app put its own in place of, again at each page; since then a plain view
// of seven points, nine from the next. UIKit's of today are larger, in views of its own that take
// no such picture for long. So a control of the app's has the dots it knew, and UIKit's are hidden.

static char kIos32Dots, kIos32DotsLaidOut, kIos32DotOfThePage;

static NSMutableArray* ios32DotsOf(UIPageControl* control) { return objc_getAssociatedObject(control, &kIos32Dots); }

static UIImage* ios32PictureOfADot(UIColor* colour) {
    UIGraphicsImageRenderer* const draws = [[[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(6, 6)] autorelease];
    return [draws imageWithActions:^(UIGraphicsImageRendererContext*) {
        [colour setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(0, 0, 6, 6)] fill];
    }];
}

static void ios32DrawADot(UIPageControl* control, NSUInteger i) {
    NSArray* const dots = ios32DotsOf(control);
    if (i >= dots.count) return;
    const bool now = (NSInteger)i == control.currentPage;
    UIColor* const said = now ? control.currentPageIndicatorTintColor : control.pageIndicatorTintColor;
    if ([dots[i] isKindOfClass:UIImageView.class]) {
        ((UIImageView*)dots[i]).image = ios32PictureOfADot(said ?: [UIColor colorWithWhite:1 alpha:now ? 1 : 0.3]);
    } else {
        ((UIView*)dots[i]).bounds = CGRectMake(0, 0, 7, 7);
        ((UIView*)dots[i]).backgroundColor = said ?: [UIColor colorWithWhite:1 alpha:now ? 1 : 0.2];
        objc_setAssociatedObject(control, &kIos32DotsLaidOut, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
}

static void Ios32LayTheDotsOut(UIPageControl* control) {
    NSArray* const dots = ios32DotsOf(control);
    if (!dots) return;
    for (UIView* v in control.subviews)
        if (uikitPrivateView((const void*)v)) v.hidden = YES;
    const bool alone = dots.count < 2 && control.hidesForSinglePage;
    const CGSize size = control.bounds.size;
    const bool pictures = [dots.firstObject isKindOfClass:UIImageView.class];
    // One of iOS 7's stays as an app sized it until its page comes or goes.
    NSValue* const laid = [NSValue valueWithCGSize:size];
    const bool all = pictures || ![laid isEqual:objc_getAssociatedObject(control, &kIos32DotsLaidOut)];
    objc_setAssociatedObject(control, &kIos32DotsLaidOut, laid, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CGFloat wide = 0;
    for (UIView* dot in dots) wide += pictures ? dot.bounds.size.width + 10 : 16;
    CGFloat x = (size.width - (wide - (pictures ? 10 : 9))) / 2;
    if (pictures) x = floor(x);
    for (UIView* dot in dots) {
        if (all) {
            if (!pictures) dot.bounds = CGRectMake(0, 0, 7, 7);
            const CGSize own = dot.bounds.size;
            const CGFloat y = (size.height - own.height) / 2;
            dot.center = CGPointMake(x + own.width / 2, (pictures ? floor(y) : y) + own.height / 2);
        }
        x += pictures ? dot.bounds.size.width + 10 : 16;
        if (alone) dot.hidden = YES;
    }
}

// After anything that may have changed how many there are or which is the page's.
static void Ios32SettleTheDots(UIPageControl* control, bool again) {
    NSMutableArray* dots = ios32DotsOf(control);
    if (!dots) objc_setAssociatedObject(control, &kIos32Dots, dots = [NSMutableArray array], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    const NSUInteger pages = (NSUInteger)MAX(control.numberOfPages, 0);
    NSNumber* const was = objc_getAssociatedObject(control, &kIos32DotOfThePage);
    const NSUInteger had = dots.count;
    const bool old = guestLinkedSdkTold() < 7.0;
    while (dots.count > pages) {
        [dots.lastObject removeFromSuperview];
        [dots removeLastObject];
    }
    while (dots.count < pages) {
        UIView* const dot = [[[old ? UIImageView.class : UIView.class alloc] initWithFrame:old ? CGRectMake(0, 0, 6, 6) : CGRectMake(-3.5, -3.5, 7, 7)] autorelease];
        dot.userInteractionEnabled = NO;
        if (!old) dot.layer.cornerRadius = 3.5;
        [dots addObject:dot];
        [control addSubview:dot];
    }
    objc_setAssociatedObject(control, &kIos32DotOfThePage, @(control.currentPage), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (had != pages) objc_setAssociatedObject(control, &kIos32DotsLaidOut, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    for (NSUInteger i = 0; i < pages; ++i)
        if (again || i >= had) ios32DrawADot(control, i);
    if (!again && was && was.integerValue != control.currentPage) {
        ios32DrawADot(control, (NSUInteger)was.integerValue);
        ios32DrawADot(control, (NSUInteger)control.currentPage);
    }
    [control setNeedsLayout];
}
