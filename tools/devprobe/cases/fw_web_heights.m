// What a page is told of the view's size as it loads, in a view of 480 by 320
// (device).
//   fw.web.heights.<fit>.<tag>[.zooms]
// <fit> is scalesPageToFit, "off" or "on"; <tag> is the page's viewport tag: "none", "nozoom" ("user-scalable=0") or
// "device" ("width=device-width"). Each entry is a moment and
// window.innerWidth x window.innerHeight then: "read" as a script in the body
// runs, "ready" at DOMContentLoaded, "loaded" at load, "size" at each resize, and
// "last" a second and a half after the page was asked for. ".zooms" is a page
// 1024 points wide at the least which sets its body's zoom from the height it is
// told, ready and at each resize, to show 768 of its points; "body" is how wide
// that body is drawn at the end.

#import <UIKit/UIKit.h>

#import "fw_common.h"

static UIWindow *heightsWindow;

static void askHeights(DPCase *c, BOOL fit, NSArray *ask, int n) {
    const BOOL zooms = [ask[2] boolValue];
    __block UIWebView *web;
    DPAfter(c, n * 2 + 1.5, ^{
        NSString *const said = [web stringByEvaluatingJavaScriptFromString:
                                        @"note('last');told.join(', ')+(document.body.style.zoom?'; body '+"
                                        @"Math.round(document.body.getBoundingClientRect().width)+' zoom '+document.body.style.zoom:'')"];
        NSString *const name = [NSString stringWithFormat:@"fw.web.heights.%@.%@%@", fit ? @"on" : @"off", ask[0], zooms ? @".zooms" : @""];
        DPReport(c, name.UTF8String, YES, nil, DPJStr(said ?: @""));
        [web removeFromSuperview];
        web = nil;
    });
    NSString *const tag = [ask[1] length] ? [NSString stringWithFormat:@"<meta name=\"viewport\" content=\"%@\">", ask[1]] : @"";
    DPAfter(c, n * 2, ^{
        web = [[UIWebView alloc] initWithFrame:CGRectMake(0, 0, 480, 320)];
        web.scalesPageToFit = fit;
        [heightsWindow addSubview:web];
        [web loadHTMLString:
                 [NSString stringWithFormat:
                               @"<!DOCTYPE html><html><head>%@<style>body{margin:0;padding:0;%@}</style><script>"
                               @"var told=[];function note(when){told.push(when+' '+innerWidth+'x'+innerHeight);}"
                               @"function fit(){%@}"
                               @"document.addEventListener('DOMContentLoaded',function(){note('ready');fit();});"
                               @"addEventListener('load',function(){note('loaded');});"
                               @"addEventListener('resize',function(){note('size');fit();});"
                               @"</script></head><body><div style='height:92px;background:#36c'>a page</div>"
                               @"<script>note('read');</script></body></html>",
                               tag, zooms ? @"width:100%;min-width:1024px;height:768px;overflow:hidden" : @"",
                               zooms ? @"document.body.style.zoom=(innerHeight/768)*100+'%';" : @""]
                    baseURL:nil];
    });
}

static void askEveryTag(DPCase *c, BOOL fit) {
    heightsWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    heightsWindow.hidden = NO;
    NSMutableArray *const asked = [NSMutableArray array];
    for (NSNumber *zooms in @[ @NO, @YES ])
        for (NSArray *tag in @[ @[ @"none", @"" ], @[ @"nozoom", @"user-scalable=0" ], @[ @"device", @"width=device-width" ] ])
            [asked addObject:@[ tag[0], tag[1], zooms ]];
    for (NSUInteger i = 0; i < asked.count; ++i) askHeights(c, fit, asked[i], (int)i);
}

DP_CASE(fw_web_heights, device) { askEveryTag(c, NO); }
DP_CASE(fw_web_heights_fit, device) { askEveryTag(c, YES); }
