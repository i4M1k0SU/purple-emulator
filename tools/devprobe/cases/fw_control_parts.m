// The views UIKit's controls say they have, which apps walk to change how one looks (device).
//   fw.parts.<control>.list      -subviews of the control in a window, and of what is in it, two
//                                deep: each the class, the public class it is one of where its own
//                                name is not public, and its frame
//   fw.parts.<control>.holders   whose subview each of the first of them says it is
//   fw.parts.<control>.at<n>     a view of the app's put in at index n and laid out: the list
//   fw.parts.<control>.back      the same sent to the back
// The controls: "nav", a navigation bar with a title and two buttons; "tool", a toolbar with a
// button of words and one of a picture; "tab", a tab bar of three; "seg", three segments; "dots",
// a page control of three; "cell", a row with a picture, two texts and an arrow, and "delete",
// the same being deleted; "table", its table; "picker" and "date"; "slider", "switch", "bar" (a
// progress view), "field", "button", "text" (a text view), "scroll" and "web".

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

#import "fw_common.h"

@interface PartsMine : UIView
@end
@implementation PartsMine
@end

static UIWindow *partsWindow;

static NSString *kindOf(UIView *v) {
    static NSArray *known;
    if (!known)
        known = @[ @"UIButton", @"UISegmentedControl", @"UITextField", @"UISlider", @"UISwitch", @"UIControl", @"UILabel", @"UIImageView",
                   @"UITableViewCell", @"UITableView", @"UIPickerView", @"UITextView", @"UIScrollView", @"UIToolbar", @"UINavigationBar",
                   @"UIProgressView", @"UIActivityIndicatorView" ];
    NSString *const name = NSStringFromClass(v.class);
    if ([v isKindOfClass:[PartsMine class]]) return @"mine";
    if ([name isEqualToString:@"UIView"] || [known containsObject:name]) return name;
    for (NSString *k in known)
        if ([v isKindOfClass:NSClassFromString(k)]) return [NSString stringWithFormat:@"%@:%@", name, k];
    return [name stringByAppendingString:@":UIView"];
}

static NSString *listOf(UIView *v, int deep) {
    NSMutableArray *const said = [NSMutableArray array];
    for (UIView *s in v.subviews) {
        const CGRect f = s.frame;
        NSString *one = [NSString stringWithFormat:@"%@ %g,%g %gx%g%@", kindOf(s), round(f.origin.x), round(f.origin.y), round(f.size.width),
                                                   round(f.size.height), s.hidden ? @" hidden" : s.alpha == 0 ? @" clear" : @""];
        if (deep > 0 && s.subviews.count) one = [one stringByAppendingFormat:@" [%@]", listOf(s, deep - 1)];
        [said addObject:one];
        if (said.count == 14) break;
    }
    return [said componentsJoinedByString:@", "];
}

static UIImage *partsPicture(void) {
    UIGraphicsBeginImageContext(CGSizeMake(20, 20));
    [[UIColor redColor] setFill];
    UIRectFill(CGRectMake(4, 4, 12, 12));
    UIImage *const made = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return made;
}

@interface PartsRows : NSObject <UITableViewDataSource, UITableViewDelegate, UIPickerViewDataSource, UIPickerViewDelegate>
@end
@implementation PartsRows
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s { return 2; }
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *const cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    cell.textLabel.text = @"Row";
    cell.detailTextLabel.text = @"More";
    cell.imageView.image = partsPicture();
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (BOOL)tableView:(UITableView *)t canEditRowAtIndexPath:(NSIndexPath *)path { return YES; }
- (NSInteger)numberOfComponentsInPickerView:(UIPickerView *)p { return 2; }
- (NSInteger)pickerView:(UIPickerView *)p numberOfRowsInComponent:(NSInteger)c { return 4; }
- (NSString *)pickerView:(UIPickerView *)p titleForRow:(NSInteger)row forComponent:(NSInteger)c { return @"One"; }
@end

static PartsRows *partsRows;

static UIView *partsMade(NSString *what) {
    if (!partsRows) partsRows = [PartsRows new];
    if ([what isEqualToString:@"nav"]) {
        UINavigationBar *const bar = [[UINavigationBar alloc] initWithFrame:CGRectMake(0, 60, 320, 44)];
        UINavigationItem *const item = [[UINavigationItem alloc] initWithTitle:@"Title"];
        item.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Left" style:UIBarButtonItemStyleBordered target:nil action:nil];
        item.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Right" style:UIBarButtonItemStyleBordered target:nil action:nil];
        [bar pushNavigationItem:item animated:NO];
        return bar;
    }
    if ([what isEqualToString:@"tool"]) {
        UIToolbar *const bar = [[UIToolbar alloc] initWithFrame:CGRectMake(0, 60, 320, 44)];
        bar.items = @[ [[UIBarButtonItem alloc] initWithTitle:@"Words" style:UIBarButtonItemStyleBordered target:nil action:nil],
                       [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],
                       [[UIBarButtonItem alloc] initWithImage:partsPicture() style:UIBarButtonItemStylePlain target:nil action:nil] ];
        return bar;
    }
    if ([what isEqualToString:@"tab"]) {
        UITabBar *const bar = [[UITabBar alloc] initWithFrame:CGRectMake(0, 60, 320, 49)];
        bar.items = @[ [[UITabBarItem alloc] initWithTitle:@"One" image:partsPicture() tag:1],
                       [[UITabBarItem alloc] initWithTitle:@"Two" image:partsPicture() tag:2],
                       [[UITabBarItem alloc] initWithTitle:@"Three" image:partsPicture() tag:3] ];
        bar.selectedItem = bar.items[0];
        return bar;
    }
    if ([what isEqualToString:@"seg"]) {
        UISegmentedControl *const seg = [[UISegmentedControl alloc] initWithItems:@[ @"A", @"B", @"C" ]];
        seg.frame = CGRectMake(10, 60, 300, 30);
        seg.selectedSegmentIndex = 1;
        return seg;
    }
    if ([what isEqualToString:@"dots"]) {
        UIPageControl *const dots = [[UIPageControl alloc] initWithFrame:CGRectMake(0, 60, 320, 36)];
        dots.numberOfPages = 3;
        dots.currentPage = 1;
        return dots;
    }
    if ([what isEqualToString:@"table"] || [what isEqualToString:@"cell"] || [what isEqualToString:@"delete"]) {
        UITableView *const table = [[UITableView alloc] initWithFrame:CGRectMake(0, 60, 320, 200) style:UITableViewStylePlain];
        table.dataSource = partsRows;
        table.delegate = partsRows;
        return table;
    }
    if ([what isEqualToString:@"picker"]) {
        UIPickerView *const picker = [[UIPickerView alloc] initWithFrame:CGRectMake(0, 60, 320, 216)];
        picker.dataSource = partsRows;
        picker.delegate = partsRows;
        picker.showsSelectionIndicator = YES;
        return picker;
    }
    if ([what isEqualToString:@"date"]) return [[UIDatePicker alloc] initWithFrame:CGRectMake(0, 60, 320, 216)];
    if ([what isEqualToString:@"slider"]) return [[UISlider alloc] initWithFrame:CGRectMake(10, 60, 300, 30)];
    if ([what isEqualToString:@"switch"]) return [[UISwitch alloc] initWithFrame:CGRectMake(10, 60, 0, 0)];
    if ([what isEqualToString:@"bar"]) return [[UIProgressView alloc] initWithFrame:CGRectMake(10, 60, 300, 9)];
    if ([what isEqualToString:@"field"]) {
        UITextField *const field = [[UITextField alloc] initWithFrame:CGRectMake(10, 60, 300, 31)];
        field.borderStyle = UITextBorderStyleRoundedRect;
        field.text = @"Text";
        return field;
    }
    if ([what isEqualToString:@"button"]) {
        UIButton *const button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.frame = CGRectMake(10, 60, 200, 40);
        [button setTitle:@"Go" forState:UIControlStateNormal];
        [button setImage:partsPicture() forState:UIControlStateNormal];
        [button setBackgroundImage:partsPicture() forState:UIControlStateNormal];
        return button;
    }
    if ([what isEqualToString:@"text"]) {
        UITextView *const text = [[UITextView alloc] initWithFrame:CGRectMake(10, 60, 300, 100)];
        text.text = @"Text";
        return text;
    }
    if ([what isEqualToString:@"scroll"]) {
        UIScrollView *const scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(0, 60, 320, 200)];
        scroll.contentSize = CGSizeMake(640, 400);
        [scroll addSubview:[[UIView alloc] initWithFrame:CGRectMake(0, 0, 640, 400)]];
        return scroll;
    }
    UIWebView *const web = [[UIWebView alloc] initWithFrame:CGRectMake(0, 60, 320, 200)];
    [web loadHTMLString:@"<html><body>Page</body></html>" baseURL:nil];
    return web;
}

static UIView *partsAsked(UIView *made, NSString *what) {
    if (![what isEqualToString:@"cell"] && ![what isEqualToString:@"delete"]) return made;
    return [(UITableView *)made cellForRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]];
}

static void partsAsk(DPCase *c, NSString *what, NSString *how, double at) {
    __block UIView *made;
    __block UIView *mine;
    DPAfter(c, at, ^{
        made = partsMade(what);
        [partsWindow addSubview:made];
        [made layoutIfNeeded];
        if ([what isEqualToString:@"delete"]) [(UITableView *)made setEditing:YES animated:NO];
        UIView *const v = partsAsked(made, what);
        mine = [[PartsMine alloc] initWithFrame:CGRectMake(0, 0, 50, 20)];
        if ([how hasPrefix:@"at"]) [v insertSubview:mine atIndex:[how substringFromIndex:2].intValue];
        if ([how isEqualToString:@"back"]) {
            [v addSubview:mine];
            [v sendSubviewToBack:mine];
        }
        [v setNeedsLayout];
        [v layoutIfNeeded];
    });
    DPAfter(c, at + 0.35, ^{
        UIView *const v = partsAsked(made, what);
        if ([how isEqualToString:@"holders"]) {
            NSMutableArray *const said = [NSMutableArray array];
            for (UIView *s in v.subviews)
                if (said.count < 8) [said addObject:s.superview == v ? @"it" : s.superview ? kindOf(s.superview) : @"none"];
            DPReport(c, [NSString stringWithFormat:@"fw.parts.%@.holders", what].UTF8String, YES, nil, DPJStr([said componentsJoinedByString:@", "]));
        } else {
            DPReport(c, [NSString stringWithFormat:@"fw.parts.%@.%@", what, how].UTF8String, YES, nil,
                     DPJStr(listOf(v, [how isEqualToString:@"list"] ? 2 : 0)));
        }
        [made removeFromSuperview];
        made = nil;
    });
}

static void partsRun(DPCase *c, NSArray *controls, NSArray *hows) {
    partsWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    partsWindow.hidden = NO;
    double at = 0.1;
    for (NSString *what in controls)
        for (NSString *how in hows) {
            partsAsk(c, what, how, at);
            at += 0.45;
        }
}

DP_CASE(fw_control_parts, device) {
    partsRun(c, @[ @"nav", @"tool", @"tab", @"seg", @"dots", @"table", @"cell", @"delete", @"picker", @"date", @"slider", @"switch", @"bar",
                   @"field", @"button", @"text", @"scroll", @"web" ], @[ @"list", @"holders" ]);
}

DP_CASE(fw_control_put_in, device) {
    partsRun(c, @[ @"nav", @"tool", @"tab", @"seg", @"cell", @"picker", @"field", @"button" ], @[ @"at0", @"at1", @"back" ]);
}
