// Which of the addresses a page goes to its delegate is asked about (device).
//   fw.web.goes.<how>
// A page of the era talked to its app by going to addresses of its own, and the
// app heard of them in -webView:shouldStartLoadWithRequest:. <how> is how the page
// goes to more than one: "together", two in one piece of script; "timers", two or
// three from timers of the same moment; "written", the second from a timer set by
// a script that writes the page first, as one SDK's page does; "apart.N", N
// milliseconds between them; "frames", each in a frame of its own, "frames.gone",
// taken away as soon as it is put in; "loading", one as the page is read and one
// as it has loaded; ".let" where the app answers YES. "asked" is what the
// delegate was asked about, in its order, and "in" what it had been asked by the
// time the script that started it was over.

#import <UIKit/UIKit.h>

#import "fw_common.h"

@interface WebGoes : NSObject <UIWebViewDelegate>
@property(nonatomic, strong) NSMutableArray *asked;
@property(nonatomic) BOOL lets;
@end

@implementation WebGoes
- (BOOL)webView:(UIWebView *)web shouldStartLoadWithRequest:(NSURLRequest *)request navigationType:(UIWebViewNavigationType)kind {
    if (![request.URL.scheme isEqualToString:@"probe"]) return YES;
    [self.asked addObject:request.URL.lastPathComponent];
    return self.lets;
}
- (void)webView:(UIWebView *)web didFailLoadWithError:(NSError *)error {
}
@end

static UIWindow *goesWindow;

static UIWebView *goesWeb;
static WebGoes *goesHears;

// One view for all of them: an iPhone 5 does not load every page where each is a
// new view's.
static void askGoes(DPCase *c, int n, NSString *how, NSString *head, NSString *script, BOOL lets) {
    __block NSUInteger within = 0;
    DPAfter(c, n * 1.6 + 0.4, ^{
        goesHears.asked = [NSMutableArray array];
        goesHears.lets = lets;
        [goesWeb loadHTMLString:[NSString stringWithFormat:
            @"<html><head><script>function go(n) { window.location.href = 'probe://go/' + n; }"
            @"function frame(n, gone) { var f = document.createElement('iframe'); f.src = 'probe://go/' + n;"
            @"document.body.appendChild(f); if (gone) document.body.removeChild(f); }</script></head><body>%@</body></html>", head]
                        baseURL:nil];
    });
    if (script.length) DPAfter(c, n * 1.6 + 1.2, ^{
        NSString *const said = [goesWeb stringByEvaluatingJavaScriptFromString:script];
        within = said ? goesHears.asked.count : 99;
    });
    DPAfter(c, n * 1.6 + 1.9, ^{
        DPReport(c, [@"fw.web.goes." stringByAppendingString:how].UTF8String, YES, nil,
                 DPJStr([NSString stringWithFormat:@"asked %@; in %lu", goesHears.asked.count ? [goesHears.asked componentsJoinedByString:@" "] : @"nothing",
                                                   (unsigned long)within]));
        if (![how isEqual:@"last"]) return;
        goesWeb.delegate = nil;
        [goesWeb removeFromSuperview];
        goesWeb = nil;
        goesWindow.hidden = YES;
    });
}

DP_CASE(fw_web_goes, device) {
    goesWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    goesWindow.hidden = NO;
    goesHears = [WebGoes new];
    goesWeb = [[UIWebView alloc] initWithFrame:CGRectMake(0, 20, 320, 300)];
    goesWeb.delegate = goesHears;
    [goesWindow addSubview:goesWeb];
    NSString *const written = @"setTimeout(function() { go(1); }, 1); setTimeout(function() { var s = '';"
                              @"for (var i = 0; i < 400; ++i) s += '<div>' + i + '</div>'; document.body.innerHTML = s;"
                              @"setTimeout(function() { go(2); }, 1); }, 0);";
    int n = 0;
    for (NSNumber *lets in @[ @NO, @YES ]) {
        NSString *const end = lets.boolValue ? @".let" : @"";
        const BOOL let = lets.boolValue;
        askGoes(c, n++, [@"together" stringByAppendingString:end], @"", @"go(1); go(2);", let);
        askGoes(c, n++, [@"timers.2" stringByAppendingString:end], @"",
                @"setTimeout(function() { go(1); }, 1); setTimeout(function() { go(2); }, 1);", let);
        askGoes(c, n++, [@"timers.3" stringByAppendingString:end], @"",
                @"for (var i = 1; i <= 3; ++i) (function(i) { setTimeout(function() { go(i); }, 1); })(i);", let);
        askGoes(c, n++, [@"written" stringByAppendingString:end], @"", written, let);
        for (NSNumber *ms in @[ @1, @5, @20, @100 ])
            askGoes(c, n++, [NSString stringWithFormat:@"apart.%@%@", ms, end], @"",
                    [NSString stringWithFormat:@"setTimeout(function() { go(1); }, 1); setTimeout(function() { go(2); }, %d);", ms.intValue + 1], let);
        askGoes(c, n++, [@"frames" stringByAppendingString:end], @"", @"frame(1); frame(2);", let);
        askGoes(c, n++, [@"frames.gone" stringByAppendingString:end], @"", @"frame(1, true); frame(2, true);", let);
        askGoes(c, n++, [@"loading" stringByAppendingString:end],
                @"<script>go(1); window.onload = function() { go(2); };</script>", @"", let);
    }
    askGoes(c, n, @"last", @"", @"go(1);", NO);
}
