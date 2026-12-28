// Part of core/src/bridge/objc_bridge.mm: an alert or an action sheet that is
// put up itself, with the views its app put into it, laid out as the systems
// before iOS 7 laid it out.
#if TARGET_OS_IPHONE

// UIAlertView and UIActionSheet were views, and apps used them so: a text
// field or a spinner went into an alert with -addSubview:, a picker into a
// sheet whose title was a dozen empty lines, and a subclass drew a panel of
// its own. A UIAlertController shows none of that, so a dialogue with a view
// of its app's in it goes up as itself, in the controller below.
//
// Only for an app linked before iOS 7, whose UIAlertView left such views out
// itself; an iPhone 5's iOS 9 leaves them out for every app, which broke those
// of the time and is not followed. The numbers are the era's as its apps used
// them -- a field at {12, 45, 260, 25} lies over the message's empty lines,
// a picker in a sheet over the title's -- and are not measured: no device of
// that age is at hand.
static bool Ios32ShowsDialoguesOfTheEra(void) {
    return ios32::guestLinkedSdkTold() < 7.0;
}

// Whether a text was given to make room: it ends in two empty lines or more,
// or is nothing else. What goes there may be put in after the dialogue is
// shown, so it is put up as itself from the start.
static bool Ios32LeavesRoom(NSString* text) {
    return [text hasSuffix:@"\n\n"];
}

static const CGFloat kIos32EraAlertWidth = 284;

// The height of a text on `width`, line by line: an empty line is a line, and
// a newline at the end does not begin another.
static CGFloat Ios32EraTextHeight(NSString* text, UIFont* font, CGFloat width) {
    if (!text.length) return 0;
    NSMutableArray* lines = [[[text componentsSeparatedByString:@"\n"] mutableCopy] autorelease];
    if (lines.count > 1 && ![lines.lastObject length]) [lines removeLastObject];
    const CGFloat one = ceil(font.lineHeight);
    CGFloat all = 0;
    for (NSString* line in lines) {
        const CGRect r = [line boundingRectWithSize:CGSizeMake(width, CGFLOAT_MAX)
                                            options:NSStringDrawingUsesLineFragmentOrigin
                                         attributes:@{NSFontAttributeName : font}
                                            context:nil];
        all += MAX(one, ceil(r.size.height));
    }
    return all;
}

static CGFloat Ios32PlaceEraLabel(UILabel* label, UIFont* font, CGFloat x, CGFloat y, CGFloat width) {
    label.font = font;
    label.textColor = UIColor.whiteColor;
    label.shadowColor = [UIColor colorWithWhite:0 alpha:0.5];
    label.shadowOffset = CGSizeMake(0, -1);
    const CGFloat h = Ios32EraTextHeight(label.text, font, width);
    label.frame = CGRectMake(x, y, width, h);
    return h;
}

// A button as it was drawn, but for one the app gave a picture of its own.
static void Ios32DressEraButton(UIButton* b, BOOL cancel, BOOL destructive) {
    if ([b backgroundImageForState:UIControlStateNormal]) return;
    b.titleLabel.font = [UIFont boldSystemFontOfSize:18];
    b.titleLabel.adjustsFontSizeToFitWidth = YES;
    b.titleLabel.minimumScaleFactor = 0.6;
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    [b setTitleColor:[UIColor colorWithWhite:1 alpha:0.4] forState:UIControlStateDisabled];
    [b setTitleColor:[UIColor colorWithWhite:1 alpha:0.5] forState:UIControlStateHighlighted];
    b.layer.cornerRadius = 6;
    b.layer.borderWidth = 1;
    b.layer.borderColor = [UIColor colorWithWhite:0 alpha:0.5].CGColor;
    b.backgroundColor = destructive ? [UIColor colorWithRed:0.72 green:0.1 blue:0.1 alpha:1]
                        : cancel    ? [UIColor colorWithWhite:0 alpha:0.35]
                                    : [UIColor colorWithWhite:1 alpha:0.22];
}

// The dialogue's own views, placed; answers the size it has by them. The
// app's are left where it put them, and a button it hid keeps its place.
static CGSize Ios32PlaceEraViews(BOOL sheet, CGFloat width, UILabel* title, UILabel* message,
                                 NSArray* fields, NSArray* buttons, NSInteger cancel,
                                 NSInteger destructive) {
    const CGFloat side = sheet ? 20 : 12, top = sheet ? 10 : 15;
    CGFloat y = top;
    CGFloat h = Ios32PlaceEraLabel(title, sheet ? [UIFont systemFontOfSize:13] : [UIFont boldSystemFontOfSize:18],
                                   side, y, width - 2 * side);
    if (h > 0) y += h + (sheet ? 4 : 5);
    h = message ? Ios32PlaceEraLabel(message, [UIFont systemFontOfSize:sheet ? 13 : 16], side, y, width - 2 * side)
                : 0;
    y += h;
    for (UITextField* field in fields) {
        field.borderStyle = UITextBorderStyleBezel;
        field.backgroundColor = UIColor.whiteColor;
        field.textColor = UIColor.blackColor;
        y += 8;
        field.frame = CGRectMake(side, y, width - 2 * side, 31);
        y += 31;
    }
    const NSInteger n = (NSInteger)buttons.count;
    // An alert with no button kept the room of a row of them: where apps put a
    // spinner, 40 or 50 points above the bottom.
    if (!n) return CGSizeMake(width, y + (sheet ? 20 : 12 + 43 + 20));
    y += sheet ? 10 : 12;
    const CGFloat bx = sheet ? 22 : 11, bw = width - 2 * bx, bh = sheet ? 47 : 43;
    for (NSInteger i = 0; i < n; ++i) Ios32DressEraButton(buttons[i], i == cancel, i == destructive);
    if (!sheet && n == 2) {
        const CGFloat half = (bw - 8) / 2;
        ((UIView*)buttons[0]).frame = CGRectMake(bx, y, half, bh);
        ((UIView*)buttons[1]).frame = CGRectMake(bx + half + 8, y, half, bh);
        return CGSizeMake(width, y + bh + 20);
    }
    // One under another, the cancel button last and a little apart.
    for (NSInteger i = 0; i < n; ++i) {
        if (i == cancel) continue;
        ((UIView*)buttons[i]).frame = CGRectMake(bx, y, bw, bh);
        y += bh + 8;
    }
    if (cancel >= 0 && cancel < n) {
        if (n > 1) y += 6;
        ((UIView*)buttons[cancel]).frame = CGRectMake(bx, y, bw, bh);
        y += bh + 8;
    }
    return CGSizeMake(width, y + 12);
}

// The panel behind them, for a dialogue whose app does not draw one: dark, as
// the era's were, since the labels apps put in are white.
static void Ios32DrawEraPanel(BOOL sheet, CGRect bounds) {
    UIBezierPath* const panel =
        sheet ? [UIBezierPath bezierPathWithRect:bounds]
              : [UIBezierPath bezierPathWithRoundedRect:CGRectInset(bounds, 2, 2) cornerRadius:10];
    [(sheet ? [UIColor colorWithRed:0.24 green:0.27 blue:0.32 alpha:0.96]
            : [UIColor colorWithRed:0.07 green:0.14 blue:0.33 alpha:0.94]) setFill];
    [panel fill];
    [[UIColor colorWithWhite:1 alpha:sheet ? 0.25 : 0.75] setStroke];
    if (sheet) {
        UIRectFill(CGRectMake(bounds.origin.x, bounds.origin.y, bounds.size.width, 1));
        return;
    }
    panel.lineWidth = 2;
    [panel stroke];
}

// The size of the screen a dialogue lies on, in the guest's points and the way
// up the guest is. A sheet of an iPad's was a popover as wide as a phone.
static CGSize Ios32EraScreen(BOOL sheet) {
    float w = 0, h = 0;
    const char* told = ios32::screenOverride();
    if (!told || sscanf(told, "%fx%f", &w, &h) != 2 || w < 1 || h < 1) {
        const CGSize s = UIScreen.mainScreen.bounds.size;
        w = s.width, h = s.height;
    }
    if (sheet && MIN(w, h) > 640) return CGSizeMake(320, 480);
    return CGSizeMake(w, h);
}

// What puts the dialogue up. It stands where a UIAlertController would, and
// answers the three things the stand-ins ask of one.
@interface Ios32EraDialogueController : UIViewController {
    UIView* _dialogue;
    // The guest's screen, which the dialogue's frame is in.
    UIView* _screen;
    CGFloat _keys;
    BOOL _sheet;
}
- (instancetype)initWithDialogue:(UIView*)dialogue sheet:(BOOL)sheet;
- (void)ios32LetGo;
@end

@implementation Ios32EraDialogueController
- (instancetype)initWithDialogue:(UIView*)dialogue sheet:(BOOL)sheet {
    if (!(self = [super initWithNibName:nil bundle:nil])) return nil;
    _dialogue = [dialogue retain];
    _sheet = sheet;
    self.modalPresentationStyle = UIModalPresentationOverFullScreen;
    self.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [NSNotificationCenter.defaultCenter addObserver:self
                                           selector:@selector(ios32KeysMoved:)
                                               name:UIKeyboardWillChangeFrameNotification
                                             object:nil];
    return self;
}
- (void)loadView {
    UIView* const view = [[[UIView alloc] initWithFrame:UIScreen.mainScreen.bounds] autorelease];
    view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.4];
    view.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    _screen = [[UIView alloc] initWithFrame:(CGRect){CGPointZero, Ios32EraScreen(_sheet)}];
    [_screen addSubview:_dialogue];
    [view addSubview:_screen];
    self.view = view;
}
// An alert is in the middle of what the keyboard leaves, wherever its app
// moved it: before iOS 4 an app moved it out of the keyboard's way itself. A
// sheet is at the bottom, and as large as the guest's picture.
- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect room = self.view.bounds;
    room.size.height = MAX(100, room.size.height - _keys);
    const CGSize on = _screen.bounds.size;
    const CGRect f = _dialogue.frame;
    if (f.size.width < 1 || f.size.height < 1) return;
    CGFloat scale = _sheet ? MIN(room.size.width / on.width, room.size.height / on.height) : 1;
    if (!_sheet) scale = MIN(scale, MIN((room.size.height - 12) / f.size.height, room.size.width / f.size.width));
    _screen.transform = CGAffineTransformMakeScale(scale, scale);
    if (_sheet) {
        _screen.center = CGPointMake(CGRectGetMidX(room), CGRectGetMaxY(room) - on.height * scale / 2);
    } else {
        _screen.center = CGPointMake(CGRectGetMidX(room) + scale * (on.width / 2 - CGRectGetMidX(f)),
                                     CGRectGetMidY(room) + scale * (on.height / 2 - CGRectGetMidY(f)));
    }
}
- (void)ios32KeysMoved:(NSNotification*)note {
    if (!self.viewIfLoaded.window) return;
    const CGRect keys = [self.view convertRect:[note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue]
                             fromCoordinateSpace:self.view.window.screen.coordinateSpace];
    const CGRect over = CGRectIntersection(keys, self.view.bounds);
    // One that floats, or is a bar of its own, leaves the bottom free.
    const bool docked = !CGRectIsNull(over) && CGRectGetMaxY(over) >= CGRectGetMaxY(self.view.bounds) - 1;
    _keys = docked ? over.size.height : 0;
    [self.view setNeedsLayout];
    [UIView animateWithDuration:[note.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue]
                     animations:^{ [self.view layoutIfNeeded]; }];
}
// What a stand-in sets on its controller as a label's text changes.
- (void)setMessage:(NSString*)message {
    if ([_dialogue respondsToSelector:@selector(ios32Shape)])
        [_dialogue performSelector:@selector(ios32Shape)];
    [self.viewIfLoaded setNeedsLayout];
}
- (NSString*)message {
    return nil;
}
// The dialogue's own fields are the ones on screen.
- (NSArray*)textFields {
    return nil;
}
- (void)ios32LetGo {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_dialogue endEditing:YES];
    if (_dialogue.superview == _screen) [_dialogue removeFromSuperview];
    [_dialogue release];
    _dialogue = nil;
}
- (void)dealloc {
    [self ios32LetGo];
    [_screen release];
    [super dealloc];
}
@end

static bool Ios32IsAnEraDialogue(id shown) {
    return [shown isKindOfClass:Ios32EraDialogueController.class];
}

// Whether a subclass of the app's lays the dialogue out or draws it.
static bool Ios32DrawsItsOwnDialogue(id dialogue, Class ours) {
    Class const its = object_getClass(dialogue);
    const auto differs = [&](SEL sel) {
        return class_getMethodImplementation(its, sel) != class_getMethodImplementation(ours, sel);
    };
    return differs(@selector(layoutSubviews)) || differs(@selector(drawRect:));
}

// The first view in `dialogue` that is none of `own`.
static UIView* Ios32ViewOfTheApps(UIView* dialogue, NSArray* own) {
    for (UIView* v in dialogue.subviews)
        if ([own indexOfObjectIdenticalTo:v] == NSNotFound) return v;
    return nil;
}
#endif
