// What a page is told of the browser and the device it is in (device).
//   fw.web.agent.<what>
// "navigator.<name>", "screen.<name>" and "window.<name>" are the page's own
// reading, "has" the names of a list the page finds in its window, "finds" the ones
// of another it finds there, in its document, its body, a style or an event, and the
// changes of its own it hears of, and "media.<q>" whether a media question holds;
// "styles" is which of the elements a to j a style that asks one has reached, j's
// put in by a script just before. "sound" is the names the page's audio has. "asked" is the user agent the delegate finds on
// the request, "sent" the one a server on this device is sent for the page, "xhr"
// for a request of the page's own; "own.<...>" the same of a request that brought
// one with it. "change.<how>" is what a page hears of a change it makes itself:
// the event and what it was sent to. "uncached" is what the application cache of
// a page without a manifest says it is, "cached.<when>" what one with a manifest
// hears of it.
//   fw.web.agent.set.<how>.<which>
// An app that gave its pages another user agent put it into its defaults under
// "UserAgent". <how> is whether it registers it or sets it, <which> whether the
// view asked is one made before ("old") or after ("new") or made before and given
// its first page after ("made"); "again" is a second one set after that. Asked for by name: what a process has once read may stay.

#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <unistd.h>

#import "fw_common.h"
#import "runner.h"

@interface WebAgentAsked : NSObject <UIWebViewDelegate>
@property(nonatomic, strong) NSString *asked;
@end

@implementation WebAgentAsked
- (BOOL)webView:(UIWebView *)web shouldStartLoadWithRequest:(NSURLRequest *)request navigationType:(UIWebViewNavigationType)kind {
    if ([request.URL.scheme isEqualToString:@"http"]) self.asked = [request valueForHTTPHeaderField:@"User-Agent"] ?: @"none";
    return YES;
}
@end

static UIWindow *agentWindow;
static UIWebView *agentWeb;
static WebAgentAsked *agentHears;
static NSMutableDictionary *agentSent;
static int agentPort;

static NSString *agentOf(UIWebView *web, NSString *script) {
    return [web stringByEvaluatingJavaScriptFromString:
        [NSString stringWithFormat:@"(function() { try { return String(%@); } catch (e) { return 'raises'; } })()", script]] ?: @"nil";
}

// Answers every request on a port of 127.0.0.1 with a page that makes one itself,
// and keeps the user agent each came with by the path it asked for.
static int agentServe(void) {
    const int fd = socket(AF_INET, SOCK_STREAM, 0);
    struct sockaddr_in at = {0};
    at.sin_len = sizeof at;
    at.sin_family = AF_INET;
    at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    socklen_t n = sizeof at;
    if (fd < 0 || bind(fd, (struct sockaddr *)&at, n) || listen(fd, 8) || getsockname(fd, (struct sockaddr *)&at, &n)) return 0;
    dispatch_async(dispatch_get_global_queue(0, 0), ^{
        for (;;) {
            const int one = accept(fd, NULL, NULL);
            if (one < 0) return;
            // Each by itself: today's WebKit opens a connection ahead of its request and sends
            // nothing by it, and a server that read that one first would never see the other.
            dispatch_async(dispatch_get_global_queue(0, 0), ^{
                char got[4096];
                ssize_t have = 0, more;
                while (have < (ssize_t)sizeof got - 1 && (more = recv(one, got + have, sizeof got - 1 - have, 0)) > 0) {
                    have += more;
                    got[have] = 0;
                    if (strstr(got, "\r\n\r\n")) break;
                }
                got[have > 0 ? have : 0] = 0;
                NSArray *const lines = [@(got) componentsSeparatedByString:@"\r\n"];
                NSArray *const first = [lines[0] componentsSeparatedByString:@" "];
                for (NSString *line in lines)
                    if ([line.lowercaseString hasPrefix:@"user-agent: "] && first.count > 1)
                        @synchronized(agentSent) { agentSent[first[1]] = [line substringFromIndex:12]; }
                const BOOL list = first.count > 1 && [first[1] isEqual:@"/list"];
                NSString *const page = list ? @"CACHE MANIFEST\n# 1\nNETWORK:\n*\n"
                    : first.count > 1 && [first[1] isEqual:@"/cached"]
                    ? @"<html manifest='/list'><body>x<script>var L = []; ['checking','noupdate','downloading','progress','cached','updateready',"
                      @"'obsolete','error'].forEach(function(n) { applicationCache.addEventListener(n, function() { L.push(n + applicationCache.status); }, false); });"
                      @"L.push(applicationCache.status);</script></body></html>"
                    : @"<html><body>x<script>var x = new XMLHttpRequest(); x.open('GET', '/xhr', true); x.send();</script></body></html>";
                NSString *const answer = [NSString stringWithFormat:@"HTTP/1.1 200 OK\r\nContent-Type: %@\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n%@",
                                                                    list ? @"text/cache-manifest" : @"text/html", (unsigned long)page.length, page];
                const char *const text = answer.UTF8String;
                const ssize_t went = send(one, text, strlen(text), 0);
                if (went < 0) NSLog(@"the page's server could not answer");
                close(one);
            });
        }
    });
    return ntohs(at.sin_port);
}

static void agentGet(UIWebView *web, int port, NSString *page, NSString *agent) {
    NSMutableURLRequest *const request =
        [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%d/%@", port, page]]];
    if (agent) [request setValue:agent forHTTPHeaderField:@"User-Agent"];
    [web loadRequest:request];
}

static void agentOpen(void) {
    agentWindow = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    agentWindow.hidden = NO;
    agentHears = [WebAgentAsked new];
    agentSent = [NSMutableDictionary dictionary];
    agentWeb = [[UIWebView alloc] initWithFrame:CGRectMake(0, 20, agentWindow.bounds.size.width, 300)];
    agentWeb.delegate = agentHears;
    [agentWindow addSubview:agentWeb];
}

static void agentClose(void) {
    agentWeb.delegate = nil;
    [agentWeb removeFromSuperview];
    agentWeb = nil;
    agentWindow.hidden = YES;
}

DP_CASE(fw_web_agent, device) {
    agentOpen();
    // A rule, a sheet and an imported question that hold only for the device named.
    [agentWeb loadHTMLString:
        @"<html><head><meta name='viewport' content='width=device-width'><style>i { width: 1px; display: block }"
        @"@media (device-width: 320px) { #a { width: 2px } } @media only screen and (max-device-width: 480px) { #b { width: 2px } }"
        @"@media (min-device-width: 768px) { #c { width: 2px } } @media (-webkit-min-device-pixel-ratio: 3) { #d { width: 2px } }"
        @"@media (device-aspect-ratio: 40/71) { #e { width: 2px } } @media (-webkit-device-pixel-ratio: 2) and (min-width: 1px) { #f { width: 2px } }"
        @"</style><style media='(max-device-width: 320px)'>#g { width: 2px }</style>"
        @"<style media='(min-device-width: 321px)'>#h { width: 2px }</style></head>"
        @"<body><i id=a></i><i id=b></i><i id=c></i><i id=d></i><i id=e></i><i id=f></i><i id=g></i><i id=h></i><i id=j></i></body></html>" baseURL:nil];
    DPAfter(c, 3, ^{
        for (NSString *name in @[ @"navigator.userAgent", @"navigator.appVersion", @"navigator.platform", @"navigator.language",
                                  @"navigator.languages", @"navigator.vendor", @"navigator.vendorSub", @"navigator.product",
                                  @"navigator.productSub", @"navigator.appName", @"navigator.appCodeName", @"navigator.maxTouchPoints",
                                  @"navigator.standalone", @"navigator.cookieEnabled", @"navigator.onLine", @"navigator.plugins.length",
                                  @"navigator.mimeTypes.length", @"navigator.hardwareConcurrency", @"navigator.webdriver",
                                  @"screen.width", @"screen.height", @"screen.availWidth", @"screen.availHeight", @"screen.availTop",
                                  @"screen.colorDepth", @"window.devicePixelRatio", @"window.innerWidth", @"window.innerHeight",
                                  @"window.outerWidth", @"window.outerHeight", @"window.orientation" ])
            DPReport(c, [@"fw.web.agent." stringByAppendingString:name].UTF8String, YES, nil, DPJStr(agentOf(agentWeb, name)));
        DPReport(c, "fw.web.agent.has", YES, nil, DPJStr([agentWeb stringByEvaluatingJavaScriptFromString:
            @"['ontouchstart','ongesturestart','orientation','onorientationchange','ondevicemotion','ondeviceorientation',"
            @"'openDatabase','localStorage','sessionStorage','indexedDB','applicationCache','WebKitCSSMatrix','webkit','safari',"
            @"'PointerEvent','TouchEvent','GestureEvent','Notification','ServiceWorker','Promise','Symbol','fetch','WebGLRenderingContext',"
            @"'webkitAudioContext','AudioContext','webkitRequestAnimationFrame','webkitURL','chrome','opera'].filter("
            @"function(n) { return n in window; }).join(' ')"] ?: @"nil"));
        DPReport(c, "fw.web.agent.finds", YES, nil, DPJStr([agentWeb stringByEvaluatingJavaScriptFromString:
            @"(function() { var b = document.body, e = document.createEvent('MouseEvents'), found = [];"
            @"function f(name, has) { try { if (has()) found.push(name); } catch (x) {} }"
            @"e.initMouseEvent('click', true, true, window, 1, 1, 1, 1, 1, false, false, false, false, 0, null);"
            @"['webkitCancelRequestAnimationFrame','webkitCancelAnimationFrame','WebKitTransitionEvent','WebKitAnimationEvent','WebKitPoint',"
            @"'webkitPerformance','webkitNotifications','webkitStorageInfo','DeviceMotionEvent','DeviceOrientationEvent','styleMedia','showModalDialog',"
            @"'webkitConvertPointFromPageToNode','webkitIndexedDB','webkitMediaStream','WebKitMutationObserver','WebKitBlobBuilder','getMatchedCSSRules']"
            @".forEach(function(n) { f(n, function() { return n in window; }); });"
            @"['webkitMatchesSelector','webkitRequestFullScreen','webkitTransitionEnd','onwebkittransitionend','scrollIntoViewIfNeeded',"
            @"'innerText','insertAdjacentHTML'].forEach(function(n) { f('body.' + n, function() { return n in b; }); });"
            @"['width','height','createTouch','createTouchList','getCSSCanvasContext','webkitHidden','webkitVisibilityState','webkitIsFullScreen',"
            @"'caretRangeFromPoint','elementFromPoint','defaultCharset','charset','selectedStylesheetSet','createSVGPathSegLinetoAbs']"
            @".forEach(function(n) { f('document.' + n, function() { return n in document; }); });"
            @"['webkitTransform','webkitTransition','webkitTransitionDuration','webkitTapHighlightColor','webkitTouchCallout','webkitOverflowScrolling',"
            @"'webkitTextSizeAdjust','webkitBorderImage','webkitUserSelect','webkitColumnWidth','webkitMaskImage','webkitBoxReflect','webkitBoxOrient',"
            @"'webkitAppearance','webkitPerspective','zoom'].forEach(function(n) { f('style.' + n, function() { return n in b.style; }); });"
            @"['layerX','offsetX','pageX','which','keyIdentifier','initTouchEvent'].forEach(function(n) { f('event.' + n, function() { return n in e; }); });"
            @"['DOMSubtreeModified','DOMNodeInserted','DOMNodeRemoved','DOMAttrModified','DOMCharacterDataModified'].forEach(function(n) {"
            @"f('fires.' + n, function() { var told = false, t = document.createTextNode('t'), h = function() { told = true; };"
            @"document.addEventListener(n, h, true); b.appendChild(t); t.data = 'u'; b.setAttribute('x', '1'); b.removeChild(t);"
            @"document.removeEventListener(n, h, true); return told; }); });"
            @"return found.join(' '); })()"] ?: @"nil"));
        for (NSString *q in @[ @"(device-width:320px)", @"(device-height:480px)", @"(device-height:568px)", @"(-webkit-device-pixel-ratio:2)",
                               @"(-webkit-min-device-pixel-ratio:2)", @"(min-resolution:1dppx)", @"(min-resolution:96dpi)", @"(resolution)",
                               @"(orientation:portrait)", @"(hover:hover)", @"(pointer:coarse)" ])
            DPReport(c, [@"fw.web.agent.media." stringByAppendingString:q].UTF8String, YES, nil,
                     DPJStr(agentOf(agentWeb, [NSString stringWithFormat:@"window.matchMedia('%@').matches", q])));
        NSString *const later = @"(function() { var s = document.createElement('style'); s.textContent = '@media (max-device-width: 480px) { #j { width: 2px } }';"
                                @"document.head.appendChild(s); return 1; })()";
        const BOOL put = [agentWeb stringByEvaluatingJavaScriptFromString:later] != nil;
        DPReport(c, "fw.web.agent.styles", put, nil, DPJStr([agentWeb stringByEvaluatingJavaScriptFromString:
            @"['a','b','c','d','e','f','g','h','j'].filter(function(n) { return document.getElementById(n).offsetWidth == 2; }).join(' ')"] ?: @"nil"));
        DPReport(c, "fw.web.agent.document", YES, nil, DPJStr(agentOf(agentWeb, @"[document.width, document.height, document.documentElement.scrollWidth,"
                                                                             @"document.documentElement.scrollHeight, document.body.scrollHeight].join(' ')")));
        DPReport(c, "fw.web.agent.sound", YES, nil, DPJStr([agentWeb stringByEvaluatingJavaScriptFromString:
            @"(function() { try { var a = new (window.webkitAudioContext || window.AudioContext)(), found = [];"
            @"['createGain','createGainNode','createDelay','createDelayNode','createScriptProcessor','createJavaScriptNode','createOscillator','decodeAudioData',"
            @"'createStereoPanner','createPanner','suspend','resume','close','state'].forEach(function(n) { if (n in a) found.push(n); });"
            @"[a.createBufferSource(), a.createOscillator()].forEach(function(s, i) { ['start','stop','noteOn','noteOff','noteGrainOn','gain','playbackState']"
            @".forEach(function(n) { if (n in s) found.push((i ? 'oscillator.' : 'source.') + n); }); });"
            @"return found.join(' '); } catch (x) { return 'raises ' + x; } })()"] ?: @"nil"));
        // What the page hears of a change it makes itself: the event and what it was
        // sent to, "|" before what comes only after the script.
        NSString *const changes = @"window.H = {}; window.T = null; ['DOMSubtreeModified','DOMNodeInserted','DOMNodeRemoved','DOMCharacterDataModified']"
            @".forEach(function(n) { document.addEventListener(n, function(e) { if (T) H[T].push(n.substr(3) + '@' + e.target.nodeName); }, false); });"
            @"document.body.innerHTML = '<p id=p>a</p><ul id=u><li>1</li></ul>'; var p = document.getElementById('p'), u = document.getElementById('u');"
            @"function on(n, f) { T = n; H[n] = []; f(); H[n].push('|'); T = null; }"
            @"on('append', function() { u.appendChild(document.createElement('li')); });"
            @"on('data', function() { p.firstChild.data = 'b'; });"
            @"on('text', function() { p.textContent = 'c'; });"
            @"on('html', function() { u.innerHTML = '<li>2</li><li>3</li>'; });"
            @"on('remove', function() { u.removeChild(u.firstChild); });"
            @"on('attribute', function() { u.setAttribute('x', '1'); });"
            @"on('same', function() { u.setAttribute('x', '1'); });"
            @"on('class', function() { u.className = 'y'; });"
            @"on('style', function() { u.style.color = 'red'; });"
            @"on('loose', function() { var d = document.createElement('div'); d.appendChild(document.createElement('b')); });"
            @"on('move', function() { document.body.appendChild(p); });";
        const BOOL ran = [agentWeb stringByEvaluatingJavaScriptFromString:changes] != nil;
        for (NSString *what in @[ @"append", @"data", @"text", @"html", @"remove", @"attribute", @"same", @"class", @"style", @"loose", @"move" ])
            DPReport(c, [@"fw.web.agent.change." stringByAppendingString:what].UTF8String, ran, nil,
                     DPJStr(agentOf(agentWeb, [NSString stringWithFormat:@"H['%@'].join(' ')", what])));
        agentPort = agentServe();
        agentGet(agentWeb, agentPort, @"page", nil);
    });
    DPAfter(c, 7, ^{
        DPReport(c, "fw.web.agent.asked", YES, nil, DPJStr(agentHears.asked ?: @"nothing"));
        @synchronized(agentSent) {
            DPReport(c, "fw.web.agent.sent", YES, nil, DPJStr(agentSent[@"/page"] ?: @"nothing"));
            DPReport(c, "fw.web.agent.xhr", YES, nil, DPJStr(agentSent[@"/xhr"] ?: @"nothing"));
        }
        DPReport(c, "fw.web.agent.uncached", YES, nil, DPJStr(agentOf(agentWeb, @"applicationCache.status")));
        agentGet(agentWeb, agentPort, @"own", @"a header of its own");
    });
    DPAfter(c, 9, ^{
        DPReport(c, "fw.web.agent.own.asked", YES, nil, DPJStr(agentHears.asked ?: @"nothing"));
        @synchronized(agentSent) { DPReport(c, "fw.web.agent.own.sent", YES, nil, DPJStr(agentSent[@"/own"] ?: @"nothing")); }
        DPReport(c, "fw.web.agent.own.navigator", YES, nil, DPJStr(agentOf(agentWeb, @"navigator.userAgent")));
        agentGet(agentWeb, agentPort, @"cached", nil);
    });
    DPAfter(c, 12, ^{
        DPReport(c, "fw.web.agent.cached.first", YES, nil, DPJStr(agentOf(agentWeb, @"L.join(' ')")));
        agentGet(agentWeb, agentPort, @"cached", nil);
    });
    DPAfter(c, 15, ^{
        DPReport(c, "fw.web.agent.cached.again", YES, nil, DPJStr(agentOf(agentWeb, @"L.join(' ')")));
        agentClose();
    });
}

static void setAgent(DPCase *c, NSString *how, void (^give)(NSString *)) {
    agentOpen();
    void (^const ask)(NSString *, UIWebView *) = ^(NSString *which, UIWebView *web) {
        NSString *const said = agentOf(web, @"navigator.userAgent");
        DPReport(c, [NSString stringWithFormat:@"fw.web.agent.set.%@.%@", how, which].UTF8String, YES, nil,
                 DPJStr([said hasPrefix:@"Mozilla"] ? @"its own" : said));
    };
    __block UIWebView *later = nil;
    // Made before the app says anything, and given its first page after.
    __block UIWebView *made = [[UIWebView alloc] initWithFrame:CGRectMake(0, 420, 320, 40)];
    [agentWindow addSubview:made];
    [agentWeb loadHTMLString:@"<html><body>x</body></html>" baseURL:nil];
    DPAfter(c, 2, ^{
        ask(@"before", agentWeb);
        give(@"probe one");
        ask(@"old", agentWeb);
        later = [[UIWebView alloc] initWithFrame:CGRectMake(0, 320, 320, 100)];
        [agentWindow addSubview:later];
        [later loadHTMLString:@"<html><body>y</body></html>" baseURL:nil];
        [made loadHTMLString:@"<html><body>z</body></html>" baseURL:nil];
        [agentWeb loadHTMLString:@"<html><body>x</body></html>" baseURL:nil];
    });
    DPAfter(c, 4, ^{
        ask(@"old.loaded", agentWeb);
        ask(@"new", later);
        ask(@"made", made);
        give(@"probe two");
        [later removeFromSuperview];
        later = [[UIWebView alloc] initWithFrame:CGRectMake(0, 320, 320, 100)];
        [agentWindow addSubview:later];
        [later loadHTMLString:@"<html><body>y</body></html>" baseURL:nil];
        agentGet(agentWeb, agentServe(), @"page", nil);
    });
    DPAfter(c, 7, ^{
        ask(@"again", later);
        DPReport(c, [NSString stringWithFormat:@"fw.web.agent.set.%@.asked", how].UTF8String, YES, nil,
                 DPJStr([agentHears.asked hasPrefix:@"Mozilla"] ? @"its own" : agentHears.asked ?: @"nothing"));
        @synchronized(agentSent) {
            NSString *const sent = agentSent[@"/page"];
            DPReport(c, [NSString stringWithFormat:@"fw.web.agent.set.%@.sent", how].UTF8String, YES, nil,
                     DPJStr([sent hasPrefix:@"Mozilla"] ? @"its own" : sent ?: @"nothing"));
        }
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"UserAgent"];
        [later removeFromSuperview];
        [made removeFromSuperview];
        made = nil;
        agentClose();
    });
}

DP_CASE(fw_web_agent_registered, device) {
    if (![DPAskedFor() isEqual:@"fw_web_agent_registered"]) {
        DPSkip(c, "fw.web.agent.set.registered", "asked for by name in a launch of its own");
        return;
    }
    setAgent(c, @"registered", ^(NSString *agent) {
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"UserAgent" : agent}];
    });
}

DP_CASE(fw_web_agent_set, device) {
    if (![DPAskedFor() isEqual:@"fw_web_agent_set"]) {
        DPSkip(c, "fw.web.agent.set.set", "asked for by name in a launch of its own");
        return;
    }
    setAgent(c, @"set", ^(NSString *agent) {
        [[NSUserDefaults standardUserDefaults] setObject:agent forKey:@"UserAgent"];
    });
}

// Given before the app has made any view, as most did it.
DP_CASE(fw_web_agent_first, device) {
    if (![DPAskedFor() isEqual:@"fw_web_agent_first"]) {
        DPSkip(c, "fw.web.agent.set.first", "asked for by name in a launch of its own");
        return;
    }
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"UserAgent" : @"probe nought"}];
    setAgent(c, @"first", ^(NSString *agent) {
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"UserAgent" : agent}];
    });
}
