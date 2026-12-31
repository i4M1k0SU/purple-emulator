// What a UIWebView's properties are before anyone sets them and after, and how it lays a
// page out in pages (device).
//   fw.web.values.default      each property of a new view
//   fw.web.values.set          the same, each set to the other value
//   fw.web.values.archived     the same, out of a coder that holds nothing of them
//   fw.web.pages.<mode>.<length>.<gap>.<breaking>[.<break asked for>][.fit]
// ".fit" is with scalesPageToFit, ".tag" with a viewport tag, ".400" with one of that width. The pages' page holds six
// boxes of 200 points in a view of 300 x 260: the fourth of them asked to begin a page or a
// column where the name ends in one. "count" is -pageCount, "content" and "offset" the
// scroll view's, "seen" the page's own window, "body" the size of its body, and "boxes"
// where each box begins and how large it is.

#import <UIKit/UIKit.h>
#import <objc/message.h>

#import "fw_common.h"

static UIWindow *valuesWindow;

static NSString *valueOf(UIWebView *web, NSString *name) {
    if (![web respondsToSelector:NSSelectorFromString(name)]) return [name stringByAppendingString:@" -"];
    return [NSString stringWithFormat:@"%@ %@", name, [web valueForKey:name]];
}

static NSString *valuesOf(UIWebView *web) {
    NSMutableArray *const says = [NSMutableArray array];
    for (NSString *name in @[ @"scalesPageToFit", @"detectsPhoneNumbers", @"dataDetectorTypes", @"allowsInlineMediaPlayback",
                              @"mediaPlaybackRequiresUserAction", @"mediaPlaybackAllowsAirPlay", @"suppressesIncrementalRendering",
                              @"keyboardDisplayRequiresUserAction", @"paginationMode", @"paginationBreakingMode", @"pageLength",
                              @"gapBetweenPages", @"pageCount", @"allowsPictureInPictureMediaPlayback", @"allowsLinkPreview" ])
        [says addObject:valueOf(web, name)];
    return [says componentsJoinedByString:@", "];
}

static void setTheOthers(UIWebView *web) {
    for (NSString *name in @[ @"mediaPlaybackAllowsAirPlay", @"suppressesIncrementalRendering", @"keyboardDisplayRequiresUserAction",
                              @"allowsPictureInPictureMediaPlayback", @"allowsLinkPreview" ])
        if ([web respondsToSelector:NSSelectorFromString(name)]) [web setValue:@(![[web valueForKey:name] boolValue]) forKey:name];
    if (![web respondsToSelector:@selector(setPaginationMode:)]) return;
    web.paginationMode = UIWebPaginationModeTopToBottom;
    web.paginationBreakingMode = UIWebPaginationBreakingModeColumn;
    web.pageLength = 123.5;
    web.gapBetweenPages = 7.25;
}

static NSString *pageSays(UIWebView *web, NSString *what) {
    return [web stringByEvaluatingJavaScriptFromString:what] ?: @"nil";
}

static NSString *const kBoxes =
    @"(function(){var o=[];for(var i=0;i<6;++i){var r=document.getElementById('b'+i).getBoundingClientRect();"
    @"o.push(Math.round(r.left)+','+Math.round(r.top)+' '+Math.round(r.width)+'x'+Math.round(r.height));}return o.join(' ');})()";

static void pagesAsk(DPCase *c, NSArray *ask, int n) {
    __block UIWebView *web;
    DPAfter(c, n * 1.5, ^{
        web = [[UIWebView alloc] initWithFrame:CGRectMake(10, 20, 300, 260)];
        web.scalesPageToFit = ask.count > 6;
        web.paginationMode = [ask[1] integerValue];
        web.pageLength = [ask[2] doubleValue];
        web.gapBetweenPages = [ask[3] doubleValue];
        web.paginationBreakingMode = [ask[4] integerValue];
        [valuesWindow addSubview:web];
        NSMutableString *const boxes = [NSMutableString string];
        for (int i = 0; i < 6; ++i)
            [boxes appendFormat:@"<div id=b%d style='height:200px;%@'>%d</div>", i,
                                i == 3 && [ask[5] length] ? [ask[5] stringByAppendingString:@"-break-before:always"] : @"", i];
        [web loadHTMLString:[NSString stringWithFormat:@"<html>%@<body style='margin:0'>%@</body></html>",
                                                       ask.count > 6 ? ask[6] : @"", boxes] baseURL:nil];
    });
    DPAfter(c, n * 1.5 + 1.4, ^{
        const CGSize content = web.scrollView.contentSize;
        const CGPoint offset = web.scrollView.contentOffset;
        NSString *const says = [NSString stringWithFormat:@"zoom %g, count %d, content %gx%g, offset %g,%g, paging %d, seen %@, body %@, boxes %@",
            (double)round(web.scrollView.zoomScale * 1000) / 1000, (int)web.pageCount, (double)content.width, (double)content.height, (double)offset.x, (double)offset.y,
            web.scrollView.pagingEnabled, pageSays(web, @"window.innerWidth+'x'+window.innerHeight"),
            pageSays(web, @"document.body.scrollWidth+'x'+document.body.scrollHeight"), pageSays(web, kBoxes)];
        DPReport(c, [NSString stringWithFormat:@"fw.web.pages.%@.%@.%@.%@%@%@", ask[0], ask[2], ask[3],
                                               [ask[4] intValue] ? @"column" : @"page",
                                               [ask[5] length] ? [@"." stringByAppendingString:[ask[5] stringByReplacingOccurrencesOfString:@"-webkit-" withString:@""]] : @"",
                                               ask.count < 7 ? @"" : [ask[6] rangeOfString:@"400"].length ? @".fit.400" : [ask[6] length] ? @".fit.tag" : @".fit"].UTF8String,
                 YES, nil, DPJStr(says));
        [web removeFromSuperview];
        web = nil;
    });
}

DP_CASE(fw_web_values, device) {
    UIWebView *const web = [[UIWebView alloc] initWithFrame:CGRectMake(0, 0, 300, 260)];
    DPReport(c, "fw.web.values.default", YES, nil, DPJStr(valuesOf(web)));
    setTheOthers(web);
    DPReport(c, "fw.web.values.set", YES, nil, DPJStr(valuesOf(web)));
    // A nib's own web view, as its keys: what the archive holds of them.
    NSData *const kept = [NSKeyedArchiver archivedDataWithRootObject:web];
    NSDictionary *const plist = [NSPropertyListSerialization propertyListWithData:kept options:0 format:NULL error:NULL];
    NSMutableArray *const keys = [NSMutableArray array];
    for (id object in plist[@"$objects"])
        if ([object isKindOfClass:[NSDictionary class]] && object[@"UIBounds"])
            for (NSString *key in [[object allKeys] sortedArrayUsingSelector:@selector(compare:)])
                if (![object[key] isKindOfClass:[NSDictionary class]] || ![key hasPrefix:@"$"])
                    [keys addObject:[NSString stringWithFormat:@"%@=%@", key,
                                     [object[key] isKindOfClass:[NSNumber class]] ? object[key] : @"*"]];
    DPReport(c, "fw.web.values.keys", YES, nil, DPJStr([keys componentsJoinedByString:@" "]));
    UIWebView *const back = [NSKeyedUnarchiver unarchiveObjectWithData:kept];
    DPReport(c, "fw.web.values.archived", YES, nil, DPJStr(valuesOf(back)));
}

DP_CASE(fw_web_pages, device) {
    if (![UIWebView instancesRespondToSelector:@selector(setPaginationMode:)]) {
        DPSkip(c, "fw.web.pages", "no pages before iOS 7");
        return;
    }
    valuesWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    valuesWindow.hidden = NO;
    NSArray *const asked = @[
        @[ @"none", @0, @0, @0, @0, @"" ], @[ @"right", @1, @0, @0, @0, @"" ], @[ @"right", @1, @0, @20, @0, @"" ],
        @[ @"right", @1, @150, @0, @0, @"" ], @[ @"right", @1, @150, @20, @1, @"" ], @[ @"down", @2, @0, @0, @0, @"" ],
        @[ @"down", @2, @0, @20, @0, @"" ], @[ @"down", @2, @150, @20, @0, @"" ], @[ @"up", @3, @0, @0, @0, @"" ],
        @[ @"left", @4, @0, @0, @0, @"" ], @[ @"left", @4, @0, @20, @0, @"" ],
        @[ @"right", @1, @0, @0, @0, @"page" ], @[ @"right", @1, @0, @0, @1, @"page" ],
        @[ @"right", @1, @0, @0, @0, @"-webkit-column" ], @[ @"right", @1, @0, @0, @1, @"-webkit-column" ],
        @[ @"right", @1, @0, @0, @0, @"", @"" ],
        @[ @"right", @1, @0, @0, @0, @"", @"<meta name=viewport content='width=device-width'>" ],
        @[ @"right", @1, @150, @0, @0, @"", @"<meta name=viewport content='width=device-width'>" ],
        @[ @"none", @0, @0, @0, @0, @"", @"<meta name=viewport content='width=device-width'>" ],
        @[ @"none", @0, @0, @0, @0, @"", @"<meta name=viewport content='width=400'>" ],
        @[ @"right", @1, @0, @0, @0, @"", @"<meta name=viewport content='width=400'>" ],
        @[ @"down", @2, @0, @0, @0, @"", @"" ], @[ @"right", @1, @60, @80, @0, @"" ], @[ @"down", @2, @60, @80, @0, @"" ],
    ];
    for (NSUInteger i = 0; i < asked.count; ++i) pagesAsk(c, asked[i], (int)i);
}
