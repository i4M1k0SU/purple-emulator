// The order a page's timers go off in (device).
//   fw.web.timers.<what>
// "a.b" is a timer of a milliseconds set before one of b, in the same piece of
// script; "none", "neg" and "half" are no time at all, -5 and 0.5. "busy.1.0" has
// the script go on for five milliseconds after setting them, "interval" sets a
// repeating one of 1 before one of 0 and "interval.0" one of 1 before a repeating
// one of 0. "message" sets one of 0 and then posts the page a message. "string"
// and "given" are a timer whose work is text and one that is given two words.
// "nested" is how long twenty of 0 take, each set by the last, to within ten.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *timersWindow;

static void askTimers(DPCase *c, UIWebView *web, int n, NSString *what, NSString *script) {
    DPAfter(c, n * 0.6 + 2, ^{
        NSString *const said = [web stringByEvaluatingJavaScriptFromString:[@"window.L = [];" stringByAppendingString:script]];
        if (!said) DPSkip(c, "fw.web.timers", "the page took no script");
    });
    DPAfter(c, n * 0.6 + 2.5, ^{
        NSString *const went = [web stringByEvaluatingJavaScriptFromString:@"L.join(' ')"];
        DPReport(c, [@"fw.web.timers." stringByAppendingString:what].UTF8String, YES, nil, DPJStr(went ?: @"nil"));
        if ([what isEqual:@"nested"]) {
            [web removeFromSuperview];
            timersWindow.hidden = YES;
        }
    });
}

DP_CASE(fw_web_timers, device) {
    timersWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    timersWindow.hidden = NO;
    UIWebView *const web = [[UIWebView alloc] initWithFrame:CGRectMake(0, 20, 320, 300)];
    [timersWindow addSubview:web];
    [web loadHTMLString:@"<html><head><script>function m(x) { L.push(x); }"
                        @"function t(x, ms) { setTimeout(function() { m(x); }, ms); }"
                        @"function i(x, ms) { var k = setInterval(function() { m(x); clearInterval(k); }, ms); }"
                        @"</script></head><body>x</body></html>"
                baseURL:nil];
    NSArray *const asked = @[
        @[ @"1.0", @"t('one', 1); t('nought', 0);" ],
        @[ @"1.none", @"t('one', 1); setTimeout(function() { m('none'); });" ],
        @[ @"1.neg", @"t('one', 1); t('neg', -5);" ],
        @[ @"1.half", @"t('one', 1); t('half', 0.5);" ],
        @[ @"2.1.0", @"t('two', 2); t('one', 1); t('nought', 0);" ],
        @[ @"4.0", @"t('four', 4); t('nought', 0);" ],
        @[ @"busy.1.0", @"t('one', 1); t('nought', 0); for (var s = Date.now(); Date.now() - s < 5;);" ],
        @[ @"interval", @"i('interval', 1); t('nought', 0);" ],
        @[ @"interval.0", @"t('one', 1); i('interval', 0);" ],
        @[ @"message", @"onmessage = function() { m('message'); }; t('nought', 0); postMessage('x', '*');" ],
        @[ @"string", @"setTimeout(\"m('text ' + typeof this.L)\", 0);" ],
        @[ @"given", @"setTimeout(function(a, b) { m(a + ' ' + b); }, 0, 'two', 'words');" ],
        @[ @"nested", @"var s = Date.now(), k = 0; (function f() { if (++k < 21) setTimeout(f, 0);"
                      @"else m(Math.floor((Date.now() - s) / 10) * 10); })();" ],
    ];
    int n = 0;
    for (NSArray *one in asked) askTimers(c, web, n++, one[0], one[1]);
}
