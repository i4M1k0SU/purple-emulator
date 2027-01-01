// Part of core/src/bridge/objc_bridge.mm: the views an app gives a bar, and a toolbar with more in it than
// UIKit shows. See docs/uikit.md, "A view given to a bar" and "A full toolbar".

#if TARGET_OS_IPHONE
namespace {

char kIos32GivenToABar, kIos32RowOfABar, kIos32ItemsButton;

// ---- The size of a view

// UIKit of iOS 26 asks such a view what it would fit, and makes it that: a button framed 50x30 became
// the 24x18 of its picture, and a text field five points wide. It asks by a method nothing of the
// guest's day had, and what it is answered here is the size the view has. That also ends a quarrel: a
// view whose own -layoutSubviews sends itself -sizeToFit came to 40 points, the bar made it 44, its
// least, and asked for the layout again, for as long as the app ran.
//
// UIKit up to iOS 18 is not answered so. It keeps the view's width by itself, and it makes the one
// view of a toolbar as wide as the bar, where such a view would have the quarrel for the first time.
void keepsItsSizeInABar(UIView* view) {
    if (!view || !view.translatesAutoresizingMaskIntoConstraints || !madeForTheGuest(view)) return;
    objc_setAssociatedObject(view, &kIos32GivenToABar, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    const SEL fits = @selector(systemLayoutSizeFittingSize:withHorizontalFittingPriority:verticalFittingPriority:);
    // The class whose method it is: a button has one of its own.
    Class owner = object_getClass(view);
    Method const m = class_getInstanceMethod(owner, fits);
    while (m && class_getInstanceMethod(class_getSuperclass(owner), fits) == m) owner = class_getSuperclass(owner);
    static std::unordered_set<const void*>* const answered = new std::unordered_set<const void*>;
    if (!m || g_bridge->isSynthesisedClass((const void*)owner) || !answered->insert((const void*)owner).second) return;
    const IMP was = method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^CGSize(UIView* self, CGSize size, float across, float down) {
        if (objc_getAssociatedObject(self, &kIos32GivenToABar)) return self.bounds.size;
        return ((CGSize (*)(id, SEL, CGSize, float, float))was)(self, fits, size, across, down);
    }));
}

// ---- A row this side lays out
//
// UIKit of iOS 26 has a ground round every item, 10 points wider than a view, 12 than a picture and 32 than
// words, and 48 wide at the least, 62 for words. 12 points are between two of them, and at either end of the
// bar what its controller keeps free, or 10 where it has none. What does not fit goes behind a button of its
// own, on a phone the sixth item. All of it was measured in bars 320 and 402 points wide.
//
// An iPhone 5 puts nothing away. From one end of the bar, 12 points in, or 16 in an app linked against iOS 7
// or later, its items stand 10 apart; what is left over or wanting is shared out among the spaces that grow,
// so eight buttons of 50 points lie over one another by nine (fw.crowd.*). Each view is the bar's own subview,
// in the middle of its height.
//
// So a row that UIKit would not show whole is laid out here as the phone has it, and so is any of the app's
// views alone, in which UIKit draws nothing. UIKit is given no items then. In place of an item it would have
// drawn stands a button with the same picture or words.
constexpr double kBetween = 12, kLeastGround = 48, kLeastOfWords = 62, kOfTheSystemsWords = 72;
constexpr double kRoundAView = 10, kRoundAPicture = 12, kRoundWords = 32;

bool isTheGuests(UIBarButtonItem* item) {
    return item.customView && objc_getAssociatedObject(item.customView, &kIos32GivenToABar);
}

UIFont* fontOf(UIBarButtonItem* item) {
    UIFont* const own = [item titleTextAttributesForState:UIControlStateNormal][NSFontAttributeName];
    return own ? own : [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
}

double groundOf(UIBarButtonItem* item) {
    if (item.customView) return std::max<double>(kLeastGround, kRoundAView + item.customView.bounds.size.width);
    if (item.image) return std::max<double>(kLeastGround, kRoundAPicture + item.image.size.width);
    if (item.title.length)
        return std::max<double>(kLeastOfWords, kRoundWords + ceil([item.title sizeWithAttributes:@{NSFontAttributeName : fontOf(item)}].width));
    // Two of the system's own are words.
    const NSInteger which = [whichOfTheSystems(item) integerValue];
    return which == UIBarButtonSystemItemEdit || which == UIBarButtonSystemItemSave ? kOfTheSystemsWords : kLeastGround;
}

double keptFreeAtTheEndsOf(UIToolbar* bar) {
    for (UIResponder* up = bar; up; up = up.nextResponder)
        if ([up isKindOfClass:UIViewController.class]) {
            const NSDirectionalEdgeInsets kept = ((UIViewController*)up).systemMinimumLayoutMargins;
            return kept.leading + kept.trailing;
        }
    return 20;
}

// Whether the row is this side's.
bool isOurs(UIToolbar* bar, NSArray* items) {
    double needs = keptFreeAtTheEndsOf(bar);
    size_t things = 0, views = 0;
    for (UIBarButtonItem* item in items) {
        if (![item isKindOfClass:UIBarButtonItem.class]) return false;
        if (!item.customView && isASpace(item)) {
            needs += std::max<double>(0, item.width);
            continue;
        }
        ++things;
        views += isTheGuests(item);
        needs += groundOf(item);
    }
    if (!things) return false;
    if (views == things) return true;
    const CGFloat across = bar.bounds.size.width;
    return across > 0 && needs + kBetween * (things - 1) > across && isAToolbarOfTheApps(bar, items);
}

// Where the things of a row begin. A space that does not grow has a width, which may be less than nothing.
struct InARow {
    enum { kThing, kFixed, kGrows } kind;
    double width;
};
std::vector<double> placesInARow(double across, double end, const std::vector<InARow>& row) {
    constexpr double kApart = 10;
    double taken = 0;
    size_t things = 0, grow = 0;
    for (const InARow& one : row) {
        things += one.kind == InARow::kThing;
        grow += one.kind == InARow::kGrows;
        taken += one.width;
    }
    if (things) taken += kApart * (things - 1);
    const double each = grow ? (across - 2 * end - taken) / grow : 0;
    std::vector<double> at;
    double x = end;
    for (const InARow& one : row) {
        if (one.kind == InARow::kThing) at.push_back(x);
        x += one.kind == InARow::kThing ? one.width + kApart : one.kind == InARow::kGrows ? each : one.width;
    }
    return at;
}

// The system's own items by the names their pictures have; those without one are words.
NSString* nameOfThePicture(NSInteger which) {
    switch (which) {
        case UIBarButtonSystemItemAdd: return @"plus";
        case UIBarButtonSystemItemCompose: return @"square.and.pencil";
        case UIBarButtonSystemItemReply: return @"arrowshape.turn.up.left";
        case UIBarButtonSystemItemAction: return @"square.and.arrow.up";
        case UIBarButtonSystemItemOrganize: return @"folder";
        case UIBarButtonSystemItemBookmarks: return @"book";
        case UIBarButtonSystemItemSearch: return @"magnifyingglass";
        case UIBarButtonSystemItemRefresh: return @"arrow.clockwise";
        case UIBarButtonSystemItemStop: return @"xmark";
        case UIBarButtonSystemItemCamera: return @"camera";
        case UIBarButtonSystemItemTrash: return @"trash";
        case UIBarButtonSystemItemPlay: return @"play.fill";
        case UIBarButtonSystemItemPause: return @"pause.fill";
        case UIBarButtonSystemItemRewind: return @"backward.fill";
        case UIBarButtonSystemItemFastForward: return @"forward.fill";
        case UIBarButtonSystemItemUndo: return @"arrow.uturn.backward";
        case UIBarButtonSystemItemRedo: return @"arrow.uturn.forward";
        case UIBarButtonSystemItemPageCurl: return @"doc";
        default: return nil;
    }
}
NSString* wordOfTheSystems(NSInteger which) {
    NSString* const key = which == UIBarButtonSystemItemCancel ? @"Cancel" : which == UIBarButtonSystemItemEdit ? @"Edit"
                          : which == UIBarButtonSystemItemSave ? @"Save" : @"Done";
    return [[NSBundle bundleForClass:UIView.class] localizedStringForKey:key value:key table:nil];
}

void showTheItem(Ios32ItemsButton* button) {
    UIBarButtonItem* const item = button->item;
    const NSInteger which = item.image || item.title ? -1 : [whichOfTheSystems(item) integerValue];
    UIImage* picture = item.image;
    if (NSString* const name = nameOfThePicture(which))
        picture = [UIImage systemImageNamed:name withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:18]];
    if (picture.renderingMode == UIImageRenderingModeAutomatic) picture = [picture imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    NSString* const words = picture ? nil : item.title ? item.title : wordOfTheSystems(which);
    [button setImage:picture forState:UIControlStateNormal];
    [button setTitle:words forState:UIControlStateNormal];
    button.titleLabel.font = fontOf(item);
    button.enabled = item.enabled;
    button.accessibilityLabel = item.accessibilityLabel ? item.accessibilityLabel : words;
    const CGSize has = picture ? picture.size : [words sizeWithAttributes:@{NSFontAttributeName : button.titleLabel.font}];
    button.bounds = CGRectMake(0, 0, ceil(has.width), ceil(has.height));
}

UIView* viewOf(UIBarButtonItem* item) {
    if (item.customView) return item.customView;
    Ios32ItemsButton* button = objc_getAssociatedObject(item, &kIos32ItemsButton);
    if (button) return button;
    button = [[[Ios32ItemsButton alloc] initWithFrame:CGRectZero] autorelease];
    button->item = item;
    [button addTarget:button action:@selector(pressed:event:) forControlEvents:UIControlEventTouchUpInside];
    objc_setAssociatedObject(item, &kIos32ItemsButton, button, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    showTheItem(button);
    return button;
}

// What an item is drawn in: its own colour, or from iOS 7 on the one the app gave the bar, which for an older
// app is the bar's ground. Without either it is white on a bar that has no ground, as an iPhone 5's are, and
// as today's are on any other.
UIColor* colourIn(UIToolbar* bar, UIBarButtonItem* item) {
    if (item.tintColor) return item.tintColor;
    static UIColor* const systems = [[[[UIView new] autorelease] tintColor] retain];
    if (guestLinkedSdkTold() >= 7.0 && bar.tintColor && ![bar.tintColor isEqual:systems]) return bar.tintColor;
    UIView* const ground = objc_getAssociatedObject(bar, &kIos32GroundOfABar);
    return ground && !ground.backgroundColor ? UIColor.whiteColor : UIColor.labelColor;
}

void layTheRowOut(UIToolbar* bar, NSArray* items) {
    std::vector<InARow> row;
    std::vector<UIView*> views;
    for (UIBarButtonItem* item in items) {
        if (!item.customView && isASpace(item)) {
            row.push_back(isASpaceThatGrows(item) ? InARow{InARow::kGrows, 0} : InARow{InARow::kFixed, item.width});
            continue;
        }
        views.push_back(viewOf(item));
        if (!item.customView) views.back().tintColor = colourIn(bar, item);
        row.push_back({InARow::kThing, views.back().bounds.size.width});
    }
    const CGSize size = bar.bounds.size;
    const CGFloat scale = bar.traitCollection.displayScale > 0 ? bar.traitCollection.displayScale : 1;
    const std::vector<double> at = placesInARow(size.width, guestLinkedSdkTold() < 7.0 ? 12 : 16, row);
    for (size_t i = 0; i < views.size(); ++i) {
        UIView* const view = views[i];
        const CGSize has = view.bounds.size;
        if (view.superview != bar) [bar addSubview:view];
        view.center = CGPointMake(round(at[i] * scale) / scale + has.width / 2,
                                  floor((size.height - has.height) / 2 * scale) / scale + has.height / 2);
    }
}

void takeOut(UIToolbar* bar, NSArray* items, NSArray* but) {
    for (UIBarButtonItem* item in items) {
        if (![item isKindOfClass:UIBarButtonItem.class] || [but containsObject:item]) continue;
        UIView* const view = item.customView ? item.customView : objc_getAssociatedObject(item, &kIos32ItemsButton);
        if (view.superview == bar) [view removeFromSuperview];
    }
}

IMP g_gives_items;  // UIKit's -setItems:animated:, and what is round it on this side

// Whose the row is, which its width and its controller decide, and the row itself where it is this side's.
void settleTheRow(UIToolbar* bar, bool anew, BOOL animated) {
    Ios32RowOfABar* const row = [[objc_getAssociatedObject(bar, &kIos32RowOfABar) retain] autorelease];
    if (!row) return;
    const bool ours = isOurs(bar, row->given);
    if (anew || ours != row->laid_here) {
        row->laid_here = ours;
        if (!ours) takeOut(bar, row->given, nil);
        ((void (*)(id, SEL, NSArray*, BOOL))g_gives_items)(bar, @selector(setItems:animated:), ours ? nil : row->given, animated);
    }
    if (ours) layTheRowOut(bar, row->given);
}

void installTheViewsOfABar(void) {
    if (@available(iOS 26, *)) {
    } else {
        return;
    }
    struct Gives {
        Class of;
        SEL set, get;
    };
    for (const Gives& g : {Gives{UIBarButtonItem.class, @selector(setCustomView:), @selector(customView)},
                           Gives{UINavigationItem.class, @selector(setTitleView:), @selector(titleView)}}) {
        const SEL set = g.set, get = g.get, decodes = @selector(initWithCoder:);
        const IMP given = uikitsOwn(g.of, set), decoded = uikitsOwn(g.of, decodes);
        putInPlace(g.of, set, imp_implementationWithBlock(^(id self, UIView* view) {
            UIView* const before = ((UIView * (*)(id, SEL))objc_msgSend)(self, get);
            UIToolbar* const bar = before != view && [before.superview isKindOfClass:UIToolbar.class] ? (UIToolbar*)before.superview : nil;
            keepsItsSizeInABar(view);
            ((void (*)(id, SEL, id))given)(self, set, view);
            if (bar) settleTheRow(bar, false, NO);
        }));
        putInPlace(g.of, decodes, imp_implementationWithBlock(^id(id self, NSCoder* coder) {
            id const made = ((id (*)(id, SEL, id))decoded)(self, decodes, coder);
            if (made) keepsItsSizeInABar(((UIView * (*)(id, SEL))objc_msgSend)(made, get));
            return made;
        }));
    }

    Class const tools = UIToolbar.class, one = UIBarButtonItem.class;
    const SEL takes = @selector(setItems:animated:), has = @selector(items), lays = @selector(layoutSubviews);
    const IMP items = uikitsOwn(tools, has), laid = uikitsOwn(tools, lays);
    g_gives_items = uikitsOwn(tools, takes);
    putInPlace(tools, takes, imp_implementationWithBlock(^(UIToolbar* self, NSArray* now, BOOL animated) {
        if (Ios32RowOfABar* const before = objc_getAssociatedObject(self, &kIos32RowOfABar)) takeOut(self, before->given, now);
        Ios32RowOfABar* const row = [[Ios32RowOfABar new] autorelease];
        row->given = [now copy];
        objc_setAssociatedObject(self, &kIos32RowOfABar, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        settleTheRow(self, true, animated);
    }));
    putInPlace(tools, has, imp_implementationWithBlock(^NSArray*(UIToolbar* self) {
        Ios32RowOfABar* const row = objc_getAssociatedObject(self, &kIos32RowOfABar);
        return row && row->laid_here ? row->given : ((NSArray * (*)(id, SEL))items)(self, has);
    }));
    putInPlace(tools, lays, imp_implementationWithBlock(^(UIToolbar* self) {
        ((void (*)(id, SEL))laid)(self, lays);
        settleTheRow(self, false, NO);
    }));

    // What an item is given while a button stands for it, and where that is.
    for (const SEL set : {@selector(setTitle:), @selector(setImage:), @selector(setTintColor:)}) {
        const IMP was = uikitsOwn(one, set);
        putInPlace(one, set, imp_implementationWithBlock(^(UIBarButtonItem* self, id now) {
            ((void (*)(id, SEL, id))was)(self, set, now);
            if (Ios32ItemsButton* const button = objc_getAssociatedObject(self, &kIos32ItemsButton)) {
                showTheItem(button);
                [button.superview setNeedsLayout];
            }
        }));
    }
    const SEL enables = @selector(setEnabled:), lies = @selector(frameInView:);
    const IMP enabled = uikitsOwn(one, enables), lying = uikitsOwn(one, lies);
    putInPlace(one, enables, imp_implementationWithBlock(^(UIBarButtonItem* self, BOOL now) {
        ((void (*)(id, SEL, BOOL))enabled)(self, enables, now);
        ((UIButton*)objc_getAssociatedObject(self, &kIos32ItemsButton)).enabled = now;
    }));
    putInPlace(one, lies, imp_implementationWithBlock(^CGRect(UIBarButtonItem* self, UIView* there) {
        UIView* const shown = self.customView ? self.customView : objc_getAssociatedObject(self, &kIos32ItemsButton);
        if (shown.superview && shown.window == there.window) return [shown convertRect:shown.bounds toView:there];
        return ((CGRect (*)(id, SEL, UIView*))lying)(self, lies, there);
    }));
}

}  // namespace
#endif
