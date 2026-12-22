// UIKit's default sizes and fonts (behaviour): what each bar and control is
// made at and the size it fits, a table's row and section heights, each cell
// style's labels laid out, and the fonts a label, a button and a text field
// begin with -- each measured on a view that is made and never shown. An
// app of the era laid itself out by these numbers written into its code;
// iOS 7 remade nearly all of them, and UIKit keeps some of the old ones for
// an app linked against an older SDK, which is why a build for one
// (build.py --sdk) is run as well. iOS 9's answer is the measure, not the
// era's.
//
// Lines fw.uikit.<class>[.<form>].

#import <UIKit/UIKit.h>

#import "fw_common.h"

static NSString *fontOf(UIFont *f) {
    return f ? DPJObject(@"name", DPJStr(f.fontName), @"size", DPJDouble(f.pointSize), nil) : @"null";
}

static NSString *colorOf(UIColor *col) {
    if (!col) return @"null";
    CGFloat r = -1, g = -1, b = -1, a = -1, w = -1;
    if ([col getRed:&r green:&g blue:&b alpha:&a])
        return DPJArray(@[ DPJDouble(r), DPJDouble(g), DPJDouble(b), DPJDouble(a) ]);
    if ([col getWhite:&w alpha:&a]) return DPJArray(@[ DPJDouble(w), DPJDouble(a) ]);
    return DPJStr(@"pattern or another space");
}

static NSString *viewSizes(UIView *v, CGSize fit) {
    return DPJObject(@"frame", DPJRect(v.frame), @"sizeThatFits", FWJSize([v sizeThatFits:fit]),
                     @"intrinsicContentSize", FWJSize(v.intrinsicContentSize), nil);
}

static void measure(DPCase *c, NSString *what, NSString * (^body)(void)) {
    NSString *name = [@"fw.uikit." stringByAppendingString:what];
    FWTry(c, name.UTF8String, ^{ DPReport(c, name.UTF8String, YES, nil, body()); });
}

DP_CASE(fw_uikit_bars, behaviour) {
    const CGSize wide = CGSizeMake(320, 0);
    measure(c, @"UINavigationBar", ^NSString * {
        UINavigationBar *bar = [UINavigationBar new];
        NSString *plain = viewSizes(bar, wide);
        [bar pushNavigationItem:[[UINavigationItem alloc] initWithTitle:@"Title"] animated:NO];
        NSString *titled = viewSizes(bar, wide);
        UINavigationItem *prompted = [[UINavigationItem alloc] initWithTitle:@"Title"];
        prompted.prompt = @"Prompt";
        [bar pushNavigationItem:prompted animated:NO];
        return DPJObject(@"new", plain, @"titled", titled, @"prompt", FWJSize([bar sizeThatFits:wide]),
                         @"barStyle", DPJInt(bar.barStyle), @"translucent", DPJBool(bar.translucent),
                         @"titleFont", fontOf(bar.titleTextAttributes[NSFontAttributeName]), nil);
    });
    measure(c, @"UIToolbar", ^NSString * {
        UIToolbar *bar = [UIToolbar new];
        return DPJObject(@"new", viewSizes(bar, wide), @"barStyle", DPJInt(bar.barStyle),
                         @"translucent", DPJBool(bar.translucent), nil);
    });
    measure(c, @"UITabBar", ^NSString * {
        UITabBar *bar = [UITabBar new];
        NSString *plain = viewSizes(bar, wide);
        bar.items = @[ [[UITabBarItem alloc] initWithTabBarSystemItem:UITabBarSystemItemFavorites tag:0],
                       [[UITabBarItem alloc] initWithTitle:@"Two" image:nil tag:1] ];
        return DPJObject(@"new", plain, @"withItems", FWJSize([bar sizeThatFits:wide]), @"translucent", DPJBool(bar.translucent), nil);
    });
    measure(c, @"UISearchBar", ^NSString * {
        UISearchBar *bar = [UISearchBar new];
        NSString *plain = viewSizes(bar, wide);
        [bar sizeToFit];
        const CGRect fitted = bar.frame;
        bar.scopeButtonTitles = @[ @"One", @"Two" ];
        bar.showsScopeBar = YES;
        bar.prompt = nil;
        return DPJObject(@"new", plain, @"sizeToFit", DPJRect(fitted), @"withScopeBar", FWJSize([bar sizeThatFits:wide]),
                         @"searchBarStyle", DPJInt(bar.searchBarStyle), nil);
    });
    measure(c, @"UINavigationController", ^NSString * {
        UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[UIViewController new]];
        return DPJObject(@"view", DPJRect(nav.view.frame), @"navigationBar", DPJRect(nav.navigationBar.frame),
                         @"toolbar", DPJRect(nav.toolbar.frame), @"toolbarHidden", DPJBool(nav.toolbarHidden), nil);
    });
    measure(c, @"UITabBarController", ^NSString * {
        UITabBarController *tabs = [UITabBarController new];
        tabs.viewControllers = @[ [UIViewController new], [UIViewController new] ];
        return DPJObject(@"view", DPJRect(tabs.view.frame), @"tabBar", DPJRect(tabs.tabBar.frame), nil);
    });
}

DP_CASE(fw_uikit_controls, behaviour) {
    const CGSize any = CGSizeMake(320, 480);
    measure(c, @"UISegmentedControl", ^NSString * {
        UISegmentedControl *s = [[UISegmentedControl alloc] initWithItems:@[ @"One", @"Two" ]];
        return DPJObject(@"initWithItems", viewSizes(s, any), @"titleFont",
                         fontOf([s titleTextAttributesForState:UIControlStateNormal][NSFontAttributeName]), nil);
    });
    measure(c, @"UISwitch", ^NSString * {
        UISwitch *s = [UISwitch new];
        UISwitch *framed = [[UISwitch alloc] initWithFrame:CGRectMake(5, 5, 10, 10)];
        return DPJObject(@"new", viewSizes(s, any), @"initWithFrame10x10", DPJRect(framed.frame), nil);
    });
    measure(c, @"UISlider", ^NSString * {
        UISlider *s = [UISlider new];
        UISlider *framed = [[UISlider alloc] initWithFrame:CGRectMake(0, 0, 100, 0)];
        const CGRect bounds = CGRectMake(0, 0, 100, 40);
        const CGRect track = [framed trackRectForBounds:bounds];
        return DPJObject(@"new", viewSizes(s, any), @"initWithFrame100x0", DPJRect(framed.frame),
                         @"trackRect100x40", DPJRect(track),
                         @"thumbRect", DPJRect([framed thumbRectForBounds:bounds trackRect:track value:0.5]), nil);
    });
    measure(c, @"UIProgressView", ^NSString * {
        UIProgressView *d = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        UIProgressView *b = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleBar];
        UIProgressView *framed = [[UIProgressView alloc] initWithFrame:CGRectMake(0, 0, 100, 50)];
        return DPJObject(@"default", viewSizes(d, any), @"bar", viewSizes(b, any), @"initWithFrame100x50",
                         DPJRect(framed.frame), nil);
    });
    measure(c, @"UIPageControl", ^NSString * {
        UIPageControl *p = [UIPageControl new];
        return DPJObject(@"new", viewSizes(p, any), @"sizeForNumberOfPages5", FWJSize([p sizeForNumberOfPages:5]), nil);
    });
    measure(c, @"UIActivityIndicatorView", ^NSString * {
        NSMutableArray *out = [NSMutableArray array];
        for (UIActivityIndicatorViewStyle s = UIActivityIndicatorViewStyleWhiteLarge; s <= UIActivityIndicatorViewStyleGray; s++)
            [out addObject:DPJRect([[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:s].frame)];
        return DPJArray(out);
    });
    measure(c, @"UIStepper", ^NSString * { return viewSizes([UIStepper new], any); });
    measure(c, @"UIDatePicker", ^NSString * { return viewSizes([UIDatePicker new], any); });
    measure(c, @"UIPickerView", ^NSString * { return viewSizes([UIPickerView new], any); });

    const UIButtonType types[] = {UIButtonTypeCustom, UIButtonTypeRoundedRect, UIButtonTypeDetailDisclosure,
                                  UIButtonTypeInfoLight, UIButtonTypeInfoDark, UIButtonTypeContactAdd};
    const char *typeNames[] = {"Custom", "RoundedRect", "DetailDisclosure", "InfoLight", "InfoDark", "ContactAdd"};
    for (int i = 0; i < 6; i++) {
        const UIButtonType type = types[i];
        measure(c, [NSString stringWithFormat:@"UIButton.%s", typeNames[i]], ^NSString * {
            UIButton *b = [UIButton buttonWithType:type];
            NSString *plain = viewSizes(b, any);
            [b setTitle:@"Button" forState:UIControlStateNormal];
            return DPJObject(@"new", plain, @"titled", viewSizes(b, any), @"titleFont", fontOf(b.titleLabel.font),
                             @"titleColor", colorOf([b titleColorForState:UIControlStateNormal]),
                             @"contentEdgeInsets", DPJArray(@[ DPJDouble(b.contentEdgeInsets.top), DPJDouble(b.contentEdgeInsets.left),
                                                               DPJDouble(b.contentEdgeInsets.bottom), DPJDouble(b.contentEdgeInsets.right) ]),
                             @"class", FWJClass(b), nil);
        });
    }
    measure(c, @"UILabel", ^NSString * {
        UILabel *l = [UILabel new];
        NSString *font = fontOf(l.font);
        l.text = @"Label";
        return DPJObject(@"font", font, @"textColor", colorOf(l.textColor), @"backgroundColor", colorOf(l.backgroundColor),
                         @"numberOfLines", DPJInt(l.numberOfLines), @"lineBreakMode", DPJInt(l.lineBreakMode),
                         @"textAlignment", DPJInt(l.textAlignment), @"sizes", viewSizes(l, any), nil);
    });
    measure(c, @"UITextField", ^NSString * {
        UITextField *t = [UITextField new];
        NSString *font = fontOf(t.font);
        t.borderStyle = UITextBorderStyleRoundedRect;
        t.text = @"Text";
        const CGRect bounds = CGRectMake(0, 0, 100, 30);
        return DPJObject(@"font", font, @"borderStyle", DPJInt(t.borderStyle), @"roundedRect", viewSizes(t, any),
                         @"textRect", DPJRect([t textRectForBounds:bounds]), @"editingRect", DPJRect([t editingRectForBounds:bounds]),
                         @"placeholderRect", DPJRect([t placeholderRectForBounds:bounds]),
                         @"clearButtonRect", DPJRect([t clearButtonRectForBounds:bounds]), nil);
    });
    measure(c, @"UITextView", ^NSString * {
        UITextView *t = [UITextView new];
        NSString *font = fontOf(t.font);
        t.text = @"Text";
        const UIEdgeInsets in = t.textContainerInset;
        return DPJObject(@"font", font, @"fontWithText", fontOf(t.font), @"textContainerInset",
                         DPJArray(@[ DPJDouble(in.top), DPJDouble(in.left), DPJDouble(in.bottom), DPJDouble(in.right) ]),
                         @"lineFragmentPadding", DPJDouble(t.textContainer.lineFragmentPadding), nil);
    });
}

DP_CASE(fw_uikit_tables, behaviour) {
    const UITableViewStyle tableStyles[] = {UITableViewStylePlain, UITableViewStyleGrouped};
    const char *tableNames[] = {"plain", "grouped"};
    for (int i = 0; i < 2; i++) {
        const UITableViewStyle style = tableStyles[i];
        measure(c, [NSString stringWithFormat:@"UITableView.%s", tableNames[i]], ^NSString * {
            UITableView *t = [[UITableView alloc] initWithFrame:CGRectMake(0, 0, 320, 480) style:style];
            const UIEdgeInsets sep = t.separatorInset;
            return DPJObject(@"rowHeight", DPJDouble(t.rowHeight), @"sectionHeaderHeight", DPJDouble(t.sectionHeaderHeight),
                             @"sectionFooterHeight", DPJDouble(t.sectionFooterHeight),
                             @"estimatedRowHeight", DPJDouble(t.estimatedRowHeight), @"separatorStyle", DPJInt(t.separatorStyle),
                             @"separatorInset", DPJArray(@[ DPJDouble(sep.top), DPJDouble(sep.left), DPJDouble(sep.bottom), DPJDouble(sep.right) ]),
                             @"separatorColor", colorOf(t.separatorColor), @"backgroundColor", colorOf(t.backgroundColor),
                             @"backgroundView", FWJClass(t.backgroundView), nil);
        });
    }
    const UITableViewCellStyle cellStyles[] = {UITableViewCellStyleDefault, UITableViewCellStyleValue1, UITableViewCellStyleValue2,
                                               UITableViewCellStyleSubtitle};
    const char *cellNames[] = {"Default", "Value1", "Value2", "Subtitle"};
    for (int i = 0; i < 4; i++) {
        const UITableViewCellStyle style = cellStyles[i];
        measure(c, [NSString stringWithFormat:@"UITableViewCell.%s", cellNames[i]], ^NSString * {
            UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:style reuseIdentifier:@"devprobe"];
            NSString *made = DPJObject(@"frame", DPJRect(cell.frame), @"contentView", DPJRect(cell.contentView.frame),
                                       @"textFont", fontOf(cell.textLabel.font), @"detailFont", fontOf(cell.detailTextLabel.font),
                                       @"textColor", colorOf(cell.textLabel.textColor),
                                       @"detailColor", colorOf(cell.detailTextLabel.textColor), nil);
            cell.frame = CGRectMake(0, 0, 320, 44);
            cell.textLabel.text = @"Title";
            cell.detailTextLabel.text = @"Detail";
            [cell layoutIfNeeded];
            NSString *laid = DPJObject(@"text", DPJRect(cell.textLabel.frame), @"detail", DPJRect(cell.detailTextLabel.frame),
                                       @"contentView", DPJRect(cell.contentView.frame), nil);
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
            [cell setNeedsLayout];
            [cell layoutIfNeeded];
            NSString *withAccessory = DPJObject(@"text", DPJRect(cell.textLabel.frame), @"detail",
                                                DPJRect(cell.detailTextLabel.frame), @"contentView", DPJRect(cell.contentView.frame),
                                                nil);
            return DPJObject(@"made", made, @"laidOut320x44", laid, @"withDisclosureIndicator", withAccessory,
                             @"separatorInset", DPJDouble(cell.separatorInset.left), @"indentationWidth",
                             DPJDouble(cell.indentationWidth), nil);
        });
    }
}
