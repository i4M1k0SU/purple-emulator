// Which of the keyboard's notifications an app hears, and how often (device).
//   fw.keyboard.<what>.<step>
// <what> is "fields" -- two text fields, a third for numbers and a fourth with an
// accessory view of 44 points -- "page", a web page with three, or "window", a field in
// the key window and one in a second window that was only shown: after what was heard
// comes which of the two windows is the key one. Each step is one thing done, and the
// entry names what was posted by the time of the next, in order:
// "willShow 216" is UIKeyboardWillShowNotification with a keyboard 216 points high at
// its end, "+" before it that it was posted while the call that did it had not come
// back. iOS 5's two of the frame are "willChange" and "didChange".

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *keyboardWindow, *keyboardOther;

@interface FWKeyboardEar : NSObject {
@public
    NSMutableArray *heard;
    BOOL inside;
}
@end

@implementation FWKeyboardEar
- (void)told:(NSNotification *)note {
    NSString *name = [note.name stringByReplacingOccurrencesOfString:@"UIKeyboard" withString:@""];
    name = [name stringByReplacingOccurrencesOfString:@"Notification" withString:@""];
    name = [[name substringToIndex:1].lowercaseString stringByAppendingString:[name substringFromIndex:1]];
    const CGRect end = [note.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
    name = [name stringByReplacingOccurrencesOfString:@"ChangeFrame" withString:@"Change"];
    [heard addObject:[NSString stringWithFormat:@"%@%@ %g", inside ? @"+" : @"", name, (double)MIN(end.size.width, end.size.height)]];
}
- (void)keys:(NSNotification *)note {
    [heard addObject:[NSString stringWithFormat:@"%@%@ %@", inside ? @"+" : @"", note.object == keyboardOther ? @"other" : @"first",
                                                [note.name isEqualToString:UIWindowDidBecomeKeyNotification] ? @"is key" : @"is not key"]];
}
@end

static FWKeyboardEar *keyboardEar;


static void keyboardStep(DPCase *c, NSString *what, NSString *step, double at, void (^work)(void)) {
    DPAfter(c, at, ^{
        [keyboardEar->heard removeAllObjects];
        keyboardEar->inside = YES;
        work();
        keyboardEar->inside = NO;
    });
    DPAfter(c, at + 1.4, ^{
        NSString *const name = [NSString stringWithFormat:@"fw.keyboard.%@.%@", what, step];
        NSString *said = [keyboardEar->heard componentsJoinedByString:@", "];
        if (!said.length) said = @"nothing";
        if (keyboardOther)
            said = [NSString stringWithFormat:@"%@ | %d %d, asked %@", said, keyboardWindow.isKeyWindow, keyboardOther.isKeyWindow,
                                              [UIApplication sharedApplication].keyWindow == keyboardWindow ? @"first" : @"other"];
        DPReport(c, name.UTF8String, YES, nil, DPJStr(said));
    });
}

static void listenToTheKeyboard(void) {
    keyboardEar = [FWKeyboardEar new];
    keyboardEar->heard = [NSMutableArray array];
    for (NSString *name in @[ UIKeyboardWillShowNotification, UIKeyboardDidShowNotification,
                              UIKeyboardWillHideNotification, UIKeyboardDidHideNotification,
                              // iOS 5's, which an earlier SDK does not name.
                              @"UIKeyboardWillChangeFrameNotification", @"UIKeyboardDidChangeFrameNotification" ])
        [[NSNotificationCenter defaultCenter] addObserver:keyboardEar selector:@selector(told:) name:name object:nil];
    keyboardWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    [keyboardWindow makeKeyAndVisible];
}

DP_CASE(fw_keyboard_fields, device) {
    listenToTheKeyboard();
    NSMutableArray *const fields = [NSMutableArray array];
    for (int i = 0; i < 4; ++i) {
        UITextField *const field = [[UITextField alloc] initWithFrame:CGRectMake(20, 40 + 30 * i, 200, 24)];
        field.borderStyle = UITextBorderStyleRoundedRect;
        [keyboardWindow addSubview:field];
        [fields addObject:field];
    }
    [fields[2] setKeyboardType:UIKeyboardTypeNumberPad];
    [fields[3] setInputAccessoryView:[[UIView alloc] initWithFrame:CGRectMake(0, 0, 320, 44)]];
    NSString *const what = @"fields";
    keyboardStep(c, what, @"1.first", 0.5, ^{ [fields[0] becomeFirstResponder]; });
    keyboardStep(c, what, @"2.second", 2, ^{ [fields[1] becomeFirstResponder]; });
    keyboardStep(c, what, @"3.numbers", 3.5, ^{ [fields[2] becomeFirstResponder]; });
    keyboardStep(c, what, @"4.back", 5, ^{ [fields[1] becomeFirstResponder]; });
    keyboardStep(c, what, @"5.accessory", 6.5, ^{ [fields[3] becomeFirstResponder]; });
    keyboardStep(c, what, @"6.again", 8, ^{ [fields[3] becomeFirstResponder]; });
    keyboardStep(c, what, @"7.away", 9.5, ^{ [fields[3] resignFirstResponder]; });
    keyboardStep(c, what, @"8.first", 11, ^{ [fields[0] becomeFirstResponder]; });
    keyboardStep(c, what, @"9.awayandback", 12.5, ^{
        [fields[0] resignFirstResponder];
        [fields[0] becomeFirstResponder];
    });
}

DP_CASE(fw_keyboard_window, device) {
    listenToTheKeyboard();
    keyboardOther = [[UIWindow alloc] initWithFrame:CGRectMake(40, 100, 240, 60)];
    keyboardOther.windowLevel = 1;
    keyboardOther.hidden = NO;
    UITextField *const here = [[UITextField alloc] initWithFrame:CGRectMake(20, 40, 200, 24)];
    UITextField *const there = [[UITextField alloc] initWithFrame:CGRectMake(20, 20, 200, 24)];
    [keyboardWindow addSubview:here];
    [keyboardOther addSubview:there];
    for (NSString *name in @[ UIWindowDidBecomeKeyNotification, UIWindowDidResignKeyNotification ])
        [[NSNotificationCenter defaultCenter] addObserver:keyboardEar selector:@selector(keys:) name:name object:nil];
    NSString *const what = @"window";
    keyboardStep(c, what, @"1.other", 0.5, ^{ [there becomeFirstResponder]; });
    keyboardStep(c, what, @"2.key", 2, ^{ [here becomeFirstResponder]; });
    keyboardStep(c, what, @"3.away", 3.5, ^{ [here resignFirstResponder]; });
    keyboardStep(c, what, @"4.other", 5, ^{ [there becomeFirstResponder]; });
    keyboardStep(c, what, @"5.away", 6.5, ^{ [there resignFirstResponder]; });
}

DP_CASE(fw_keyboard_page, device) {
    listenToTheKeyboard();
    static UIWebView *web;
    web = [[UIWebView alloc] initWithFrame:CGRectMake(0, 20, 320, 200)];
    web.keyboardDisplayRequiresUserAction = NO;
    [keyboardWindow addSubview:web];
    [web loadHTMLString:@"<html><body><input id=a><input id=b type=password><input id=n type=tel></body></html>" baseURL:nil];
    NSString *const what = @"page";
    static NSString *said;
    void (^const run)(NSString *) = ^(NSString *script) { said = [web stringByEvaluatingJavaScriptFromString:script]; };
    keyboardStep(c, what, @"1.first", 1.5, ^{ run(@"document.getElementById('a').focus()"); });
    keyboardStep(c, what, @"2.password", 3, ^{ run(@"document.getElementById('b').focus()"); });
    keyboardStep(c, what, @"3.numbers", 4.5, ^{ run(@"document.getElementById('n').focus()"); });
    keyboardStep(c, what, @"4.back", 6, ^{ run(@"document.getElementById('a').focus()"); });
    keyboardStep(c, what, @"5.away", 7.5, ^{ run(@"document.activeElement.blur()"); });
    keyboardStep(c, what, @"6.first", 9, ^{ run(@"document.getElementById('a').focus()"); });
    keyboardStep(c, what, @"7.gone", 10.5, ^{ [web removeFromSuperview]; });
}
