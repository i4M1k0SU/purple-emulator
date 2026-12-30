// Part of core/src/bridge/objc_bridge.mm: the buttons of UIKit's own look, for an app built before iOS 7.
#if TARGET_OS_IPHONE
namespace {

// UIButtonTypeRoundedRect was a white button with a grey edge and a dark blue
// title, blue all over while it was held, and what picture it was given was
// drawn as it was. Its number, 1, is UIButtonTypeSystem's since iOS 7: a title
// in the tint's colour on nothing, and every picture a stencil filled with that
// colour. An iPhone of iOS 9 draws the first for an app linked before 7.0 and
// the second for one linked later (tools/devprobe, fw.button.*). Today's draws
// the second for all, so a game whose buttons are pictures had a page of plain
// blue blocks, and a blue title was lost on a blue page.
//
// A button of UIKit's that is custom draws a picture as it is and dims it while
// it is held, as the old one did, so that is what is made, with the old one's
// colours and, below everything in it, its ground: a layer and no view, so that
// the app finds the subviews it would have.
//
// One that a nib made as a class of the app's own had the colours and no
// ground: the ground was drawn by a class of UIKit's own, which
// +buttonWithType: answered whatever class it was asked of, the app's
// too. A background picture lies on the ground, which shows where the picture
// is clear.
static char kIos32EraButton;  // the ground, or NSNull for a button that has none

static const CGFloat kIos32EraButtonAcross = 24, kIos32EraButtonDown = 16;  // what -sizeToFit left round its content

// Whether `button` is UIKit's or of the app's own class under it, of an app of that time. UIKit had
// the old one's class until iOS 27, which looks as UIButton does.
static bool isAButtonOfTheEra(id button) {
    if (!button || !g_bridge || guestLinkedSdkTold() >= 7.0) return false;
    return ofTheClassOrTheGuests(button, [UIButton class]) ||
           object_getClass(button) == objc_getClass("UIRoundedRectButton");
}

static void layTheErasGround(UIButton* button) {
    CAGradientLayer* const ground = objc_getAssociatedObject(button, &kIos32EraButton);
    if (!ground || (id)ground == NSNull.null) return;
    const auto shade = [](CGFloat red, CGFloat green, CGFloat blue, CGFloat alpha) {
        return (id)[UIColor colorWithRed:red / 255 green:green / 255 blue:blue / 255 alpha:alpha].CGColor;
    };
    const bool held = button.highlighted;
    ground.colors = held ? @[ shade(5, 140, 246, 1), shade(1, 93, 230, 1) ] : @[ shade(255, 255, 255, 1), shade(255, 255, 255, 1) ];
    ground.borderColor = (CGColorRef)(held ? shade(41, 69, 103, 1) : shade(153, 153, 153, 0.94));
    ground.borderWidth = held ? 0.5 : 1;
    ground.frame = held ? CGRectInset(button.layer.bounds, 0.5, 0.5) : button.layer.bounds;
    if (button.layer.sublayers.firstObject != ground) [button.layer insertSublayer:ground atIndex:0];
}

// Gives a custom button the old one's colours, where the nib it was read from gave none, and its ground.
static void dressTheEraButton(UIButton* button, bool grounded, bool read) {
    UIColor* const title = [UIColor colorWithRed:56 / 255. green:84 / 255. blue:135 / 255. alpha:1];
    UIColor* const given = [[[button titleColorForState:UIControlStateNormal] retain] autorelease];
    // A state with no colour of its own answers the ordinary state's.
    [button setTitleColor:title forState:UIControlStateNormal];
    const bool held_given = [button titleColorForState:UIControlStateHighlighted] != title;
    const bool off_given = [button titleColorForState:UIControlStateDisabled] != title;
    // White is also what a custom button says that was given nothing. Interface Builder wrote the
    // ordinary colour and the held one, or neither.
    if (read && (held_given || ![given isEqual:UIColor.whiteColor]))
        [button setTitleColor:given forState:UIControlStateNormal];
    if (!held_given) [button setTitleColor:UIColor.whiteColor forState:UIControlStateHighlighted];
    if (!off_given) [button setTitleColor:[UIColor colorWithWhite:0.5 alpha:1] forState:UIControlStateDisabled];
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    // By the button's own setter of iPhone OS 2: asking for the title's label makes it, and the app
    // would find a view in its new button.
    if (!read) button.font = [UIFont boldSystemFontOfSize:15];
#pragma clang diagnostic pop
    CAGradientLayer* const ground = grounded ? [CAGradientLayer layer] : nil;
    ground.cornerRadius = 8;
    NSNull* const still = NSNull.null;
    ground.actions = @{@"bounds" : still, @"position" : still, @"colors" : still, @"borderColor" : still,
                       @"borderWidth" : still, kCAOnOrderIn : still};
    objc_setAssociatedObject(button, &kIos32EraButton, ground ? (id)ground : (id)still, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    layTheErasGround(button);
}

// Whether +buttonWithType: of 1 is asked for the old one.
static bool theErasButtonsAreRounded() {
    return eraUIKitWanted() && guestLinkedSdkTold() < 7.0;
}

// What +buttonWithType:UIButtonTypeRoundedRect answered: a button of UIKit's class, whichever class was asked.
static UIButton* anEraRoundedButton() {
    UIButton* const made = [UIButton buttonWithType:UIButtonTypeCustom];
    dressTheEraButton(made, true, false);
    return made;
}

// A button's type as its nib is read: where a rounded one is said to be a custom one, and that it was is noted.
static thread_local bool* t_was_rounded = nullptr;

struct RoundedTypeHidden {
    explicit RoundedTypeHidden(bool* was) : before_(t_was_rounded) { t_was_rounded = was; }
    ~RoundedTypeHidden() { t_was_rounded = before_; }
    RoundedTypeHidden(const RoundedTypeHidden&) = delete;
    RoundedTypeHidden& operator=(const RoundedTypeHidden&) = delete;

private:
    bool* before_;
};

// Has the coder's class answer so while a button is read. False for a coder of the guest's own class, left alone.
static bool hidesARoundedType(NSCoder* coder) {
    Class const cls = object_getClass(coder);
    if (!coder.allowsKeyedCoding || aGuestClassFrom(g_bridge, cls)) return false;
    static char kHides;
    @synchronized([UIButton class]) {
        if (objc_getAssociatedObject(cls, &kHides)) return true;
        SEL const read = @selector(decodeIntegerForKey:);
        IMP const reads = uikitsOwn(cls, read);
        if (!reads) return false;
        putInPlace(cls, read, imp_implementationWithBlock(^NSInteger(id self, NSString* key) {
            const NSInteger is = ((NSInteger (*)(id, SEL, NSString*))reads)(self, read, key);
            if (!t_was_rounded || is != UIButtonTypeRoundedRect || ![key isEqualToString:@"UIButtonType"]) return is;
            *t_was_rounded = true;
            return UIButtonTypeCustom;
        }));
        objc_setAssociatedObject(cls, &kHides, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    return true;
}

// Whether a button's size is its content's, as it was before iOS 7, which adds six points above a
// title and six below.
static bool isSizedAsThen(UIButton* button) {
    return isAButtonOfTheEra(button) && theGuestHolds(button);
}

static CGSize theErasButtonFits(UIButton* button, CGSize within) {
    const UIEdgeInsets round = button.contentEdgeInsets;
    const CGSize picture = button.currentImage.size, ground = button.currentBackgroundImage.size;
    CGSize words = CGSizeZero;
    NSAttributedString* said = button.currentAttributedTitle;
    if (!said && button.currentTitle.length) {
        said = [[[NSAttributedString alloc] initWithString:button.currentTitle
                                                attributes:@{NSFontAttributeName : button.titleLabel.font}] autorelease];
    }
    if (said.length) {
        const bool folds = button.titleLabel.numberOfLines != 1 && within.width > 0;
        const CGFloat across = folds ? within.width - picture.width - round.left - round.right : CGFLOAT_MAX;
        words = [said boundingRectWithSize:CGSizeMake(std::max<CGFloat>(across, 1), CGFLOAT_MAX)
                                   options:NSStringDrawingUsesLineFragmentOrigin
                                   context:nil].size;
    }
    CGSize fits = CGSizeMake(std::max(ground.width, std::ceil(words.width) + picture.width) + round.left + round.right,
                             std::max(ground.height, std::max(std::ceil(words.height), picture.height)) + round.top + round.bottom);
    CALayer* const own = objc_getAssociatedObject(button, &kIos32EraButton);
    if (own && (id)own != NSNull.null) {
        fits.width += kIos32EraButtonAcross;
        fits.height += kIos32EraButtonDown;
        if (guestLinkedSdkTold() >= 6.0) fits.height = std::max<CGFloat>(fits.height, 44);
    }
    return fits;
}

static void installTheErasButtons(void) {
    Class const button = [UIButton class];
    SEL const by_coder = @selector(initWithCoder:), to_coder = @selector(encodeWithCoder:),
              lay = @selector(layoutSubviews), kind = @selector(buttonType), fit = @selector(sizeThatFits:),
              own_size = @selector(intrinsicContentSize);
    IMP const coded = uikitsOwn(button, by_coder), codes = uikitsOwn(button, to_coder), laid = uikitsOwn(button, lay),
              kinds = uikitsOwn(button, kind), fits = uikitsOwn(button, fit), sized = uikitsOwn(button, own_size);
    if (!coded || !codes || !laid || !kinds || !fits || !sized) return;
    putInPlace(button, by_coder, imp_implementationWithBlock(^id(UIButton* self, NSCoder* coder) {
        bool rounded = false;
        const bool asks = isAButtonOfTheEra(self) && madeForTheGuest(self) && hidesARoundedType(coder);
        const bool grounded = !aGuestClassFrom(g_bridge, object_getClass(self));
        id made = nil;
        {
            const RoundedTypeHidden hidden(asks ? &rounded : nullptr);
            made = ((id (*)(id, SEL, NSCoder*))coded)(self, by_coder, coder);
        }
        if (made && rounded) dressTheEraButton(made, grounded, true);
        return made;
    }));
    // An app that wants one more like it writes a button to an archive and reads it back. UIKit
    // writes no type for a custom one.
    putInPlace(button, to_coder, imp_implementationWithBlock(^(UIButton* self, NSCoder* coder) {
        ((void (*)(id, SEL, NSCoder*))codes)(self, to_coder, coder);
        if (coder.allowsKeyedCoding && objc_getAssociatedObject(self, &kIos32EraButton))
            [coder encodeInteger:UIButtonTypeRoundedRect forKey:@"UIButtonType"];
    }));
    putInPlace(button, lay, imp_implementationWithBlock(^(UIButton* self) {
        ((void (*)(id, SEL))laid)(self, lay);
        layTheErasGround(self);
    }));
    putInPlace(button, kind, imp_implementationWithBlock(^UIButtonType(UIButton* self) {
        if (objc_getAssociatedObject(self, &kIos32EraButton)) return UIButtonTypeRoundedRect;
        return ((UIButtonType (*)(id, SEL))kinds)(self, kind);
    }));
    putInPlace(button, fit, imp_implementationWithBlock(^CGSize(UIButton* self, CGSize size) {
        if (isSizedAsThen(self)) return theErasButtonFits(self, size);
        return ((CGSize (*)(id, SEL, CGSize))fits)(self, fit, size);
    }));
    putInPlace(button, own_size, imp_implementationWithBlock(^CGSize(UIButton* self) {
        if (isSizedAsThen(self)) return theErasButtonFits(self, CGSizeZero);
        return ((CGSize (*)(id, SEL))sized)(self, own_size);
    }));
}

}  // namespace
#endif
