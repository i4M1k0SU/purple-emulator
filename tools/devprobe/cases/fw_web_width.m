// How wide UIWebView lays a page out, and how large it is drawn (device).
//   fw.web.width.<fit>.<tag>.<width>
// <fit> is scalesPageToFit, "off" or "on"; <tag> the page's viewport tag -- "none",
// "nozoom" ("user-scalable = no"), "scale1" ("initial-scale=1"), "device"
// ("width=device-width"), "w500" ("width=500"), "both" (width=device-width and
// initial-scale=1) -- and <width> the web view's. "page" is what the page says of
// its own width, "seen" how many of its points the view shows across, "drawn" how
// many points across a box of 100 is, "text" how tall a line of 16 pixels is in
// the page, "zoom" the scroll view's scale and "content" how wide what it scrolls
// is; ".wide" is a page with a table 600 across.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *webWindow;

static double webSays(UIWebView *web, NSString *what) {
    return [web stringByEvaluatingJavaScriptFromString:what].doubleValue;
}

// A second and a half for each: loaded at its beginning and asked at its end.
static void webAsk(DPCase *c, NSArray *ask, int n) {
    const BOOL fit = [ask[0] boolValue];
    const CGFloat width = [ask[3] doubleValue];
    const BOOL wide = [ask[4] boolValue];
    __block UIWebView *web;
    DPAfter(c, n * 1.5 + 1.4, ^{
        const double seen = webSays(web, @"window.innerWidth");
        NSMutableArray *const says = [NSMutableArray array];
        [says addObject:[NSString stringWithFormat:@"page %g", (double)webSays(web, @"document.documentElement.clientWidth")]];
        [says addObject:[NSString stringWithFormat:@"seen %g", (double)seen]];
        [says addObject:[NSString stringWithFormat:@"drawn %g", (double)round(webSays(web, @"document.getElementById('b').getBoundingClientRect().width") * width / seen * 10) / 10]];
        [says addObject:[NSString stringWithFormat:@"text %g", (double)webSays(web, @"document.getElementById('t').getBoundingClientRect().height")]];
        [says addObject:[NSString stringWithFormat:@"zoom %g", (double)round(web.scrollView.zoomScale * 1000) / 1000]];
        [says addObject:[NSString stringWithFormat:@"content %g", (double)web.scrollView.contentSize.width]];
        NSString *const name = [NSString stringWithFormat:@"fw.web.width.%@.%@.%g%@", fit ? @"on" : @"off",
                                                          ask[1], width, wide ? @".wide" : @""];
        DPReport(c, name.UTF8String, YES, nil, DPJStr([says componentsJoinedByString:@", "]));
        [web removeFromSuperview];
        web = nil;
    });
    NSString *const tag = [ask[2] length] ? [NSString stringWithFormat:@"<meta name=\"viewport\" content=\"%@\">", ask[2]] : @"";
    DPAfter(c, n * 1.5, ^{
        web = [[UIWebView alloc] initWithFrame:CGRectMake(0, 20, width, 300)];
        web.scalesPageToFit = fit;
        [webWindow addSubview:web];
        [web loadHTMLString:[NSString stringWithFormat:@"<html><head>%@</head><body style='margin:0;font:16px Helvetica'>"
                                                   @"<div id=b style='width:100px;height:10px'></div><span id=t>A line of the "
                                                   @"page's own words, long enough to go on for more than one line where it is "
                                                   @"narrow, as an app's page of help is in a narrow column of its own.</span>%@</body></html>",
                                                   tag, wide ? @"<table width=600><tr><td>wide</td></tr></table>" : @""]
                    baseURL:nil];
    });
}

DP_CASE(fw_web_width, device) {
    webWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    webWindow.hidden = NO;
    NSMutableArray *const asked = [NSMutableArray array];
    NSArray *const tags = @[ @[ @"none", @"" ], @[ @"nozoom", @"user-scalable = no" ], @[ @"scale1", @"initial-scale=1" ],
                             @[ @"device", @"width=device-width" ], @[ @"w500", @"width=500" ],
                             @[ @"both", @"width=device-width, initial-scale=1" ] ];
    for (NSNumber *fit in @[ @NO, @YES ])
        for (NSArray *tag in tags)
            for (NSNumber *width in @[ @320, @268 ])
                [asked addObject:@[ fit, tag[0], tag[1], width, @NO ]];
    for (NSNumber *fit in @[ @NO, @YES ])
        for (NSArray *tag in @[ tags[0], tags[1], tags[3], tags[5] ])
            [asked addObject:@[ fit, tag[0], tag[1], @268, @YES ]];
    for (NSUInteger i = 0; i < asked.count; ++i) webAsk(c, asked[i], (int)i);
}
