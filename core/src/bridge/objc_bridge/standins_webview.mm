// Part of core/src/bridge/objc_bridge.mm: stand-in classes: UIWebView on WKWebView, its script primer and answer cache, and what is retired when a session ends.
// UIWebView, rebuilt on WKWebView, because the real one deadlocks the process.
//
// A UIWebView whose page runs script that touches localStorage hangs the app
// the first time it does, in a cycle that closes entirely inside WebKitLegacy:
//
//   main thread   -- CATransaction::commit -> -[WebView
//                    _willStartRenderingUpdateDisplay] -> WebThreadLock,
//                    waiting for the WebThread
//   WebThread     -- parsing HTML, ran a script, StorageAreaImpl::item ->
//                    StorageAreaSync::blockUntilImportComplete, waiting for
//                    the storage thread
//   LocalStorage  -- SQLiteDatabase::open -> initializeSQLiteIfNecessary ->
//                    WTF::callOnMainThreadAndWait, waiting for the main thread
//
// A guest can reach it through an advertising SDK's web view: touch an item and
// the app never answers again, not even to leave. Nothing of the guest's and
// nothing of this emulator's is in any of the three stacks -- the guest is not
// running at all. Warming the path early and turning local storage off through
// WebPreferences were both tried and neither is a way out: the first forms the
// same cycle on the launcher's own web view at boot, and the second UIWebView
// ignores.
//
// So UIWebView is substituted at the bind site and this is what the guest gets
// instead. WKWebView has no web thread and no in-process storage thread, so
// the cycle has nothing to form out of.
//
// The surface below is the one the apps here actually send, counted out of
// five of their binaries rather than guessed at: between them they use
// loadRequest:, loadHTMLString:, stringByEvaluatingJavaScriptFromString:, the
// four back/forward calls, reload, stopLoading, isLoading, request, scrollView,
// scalesPageToFit, dataDetectorTypes, the two media properties, and all four
// delegate callbacks. Everything here is one of those or something UIWebView
// answered that a guest can reach without asking for it.
//
// One difference is worth knowing about and is not fixable from here. WKWebView
// renders out of process, so a guest that reads pixels back out of the view's
// layer gets nothing.

// What UIWebView was asked of its pages, from iOS 7: which way they follow each
// other (UIWebPaginationMode), whether a page break or a column break begins one
// (UIWebPaginationBreakingMode), and how long one is and how far from the next, in
// whole points, as it kept them. No length is the view's own.
struct Ios32WebPages {
    NSInteger mode, breaking;
    int length, gap;
};

@interface Ios32WebView : UIView <WKNavigationDelegate, WKUIDelegate> {
    WKWebView* _web;
    id _delegate;  // assign, as UIWebView's was: the guest owns its delegate
    NSURLRequest* _request;
    NSUInteger _dataDetectorTypes;
    BOOL _scalesPageToFit;
    BOOL _allowsInlineMediaPlayback;
    BOOL _mediaPlaybackRequiresUserAction;
    BOOL _mediaPlaybackAllowsAirPlay;
    BOOL _allowsPictureInPictureMediaPlayback;
    BOOL _suppressesIncrementalRendering;
    BOOL _keyboardDisplayRequiresUserAction;
    BOOL _allowsLinkPreview;
    Ios32WebPages _pages;  // how a page is laid out in pages, from iOS 7
    BOOL _retired;  // the session that made this has ended
    // The empty document loaded when the view is built, and whether its
    // navigation callbacks have been swallowed yet. See ios32Web.
    BOOL _priming;
    // What this view's pages are told the browser is; see -ios32Agent.
    NSString* _agent;
}
@end

// IOS32_WEBWATCH=n: every page, script and question of a web view, the first n
// characters of each.
static void Ios32WebWatch(id view, NSString* what, NSString* text) {
    static const long most = getenv("IOS32_WEBWATCH") ? atol(getenv("IOS32_WEBWATCH")) : 0;
    if (__builtin_expect(most <= 0, 1)) return;
    NSString* const head = (NSInteger)text.length > most ? [text substringToIndex:most] : text;
    NSLog(@"ios32: web %p %@ (%lu) %@", (void*)view, what, (unsigned long)text.length, head);
}

// What the era's call returned: a string, whatever the script evaluated to.
// WKWebView hands back the typed value instead, so the conversion JavaScript
// would have done is done here. Booleans are the case worth naming -- they
// arrive as NSNumber exactly as numbers do, and a guest testing for @"true"
// would never match the @"1" a plain -stringValue gives.
static NSString* Ios32WebViewString(id value) {
    if (!value || value == (id)NSNull.null) return @"";
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) {
        if (CFGetTypeID((CFTypeRef)value) == CFBooleanGetTypeID())
            return [value boolValue] ? @"true" : @"false";
        return [value stringValue];
    }
    // Reached only when the script's last expression was an array or an
    // object. String() would have given "[object Object]", which is true and
    // useless; JSON is the same content in a form the caller can read.
    NSData* json = [NSJSONSerialization dataWithJSONObject:value
                                                   options:0
                                                     error:nil];
    if (!json) return [value description];
    return [[[NSString alloc] initWithData:json
                                  encoding:NSUTF8StringEncoding] autorelease];
}

// What scalesPageToFit meant, in the terms a modern engine takes it in, as an
// iPhone of iOS 9 answers (tools/devprobe, fw_web_width).
//
// On, a page is laid out as wide as its viewport tag says, 980 where it says
// nothing, and shrunk to fit: WKWebView's own way, and nothing is done.
//
// Off, which is UIWebView's default and what a nib that never mentions it gets,
// a page is held at scale 1 and cannot be zoomed. A width its tag names is the
// page's, which then scrolls; without one the page is as wide as the view. The
// tag is written so, or put there, and keeps what it said for the switch turned
// later. A page whose tag said "user-scalable = no" and no width was laid out 980
// wide in a column of 268, its words too small to read.
//
// A script put into a page runs among the page's own names: what it calls by name
// is inside a function, or a page's own `m` is gone.
static NSString* Ios32WebViewFitSource(BOOL fit) {
    if (fit) {
        return @"(function(){var m=document.querySelector('meta[data-ios32]');"
               @"if(m)m.content=m.getAttribute('data-ios32')||'width=980';})();";
    }
    return @"(function(){var a=document.querySelectorAll('meta[name=\"viewport\" i]'),m=a[a.length-1];"
           @"if(!m){m=document.createElement('meta');m.name='viewport';"
           @"m.setAttribute('data-ios32','');"
           @"(document.head||document.documentElement).appendChild(m);}"
           @"else if(!m.hasAttribute('data-ios32'))m.setAttribute('data-ios32',m.content);"
           @"var w=/(?:^|[\\s,;])width\\s*=\\s*([^\\s,;]+)/i.exec(m.getAttribute('data-ios32'));"
           @"m.content='width='+(w?w[1]:'device-width')"
           @"+',initial-scale=1,minimum-scale=1,maximum-scale=1,user-scalable=no';})();";
}

// The same for a page that is still being read, with the switch off: it is told the
// view's own size from its first script on (tools/devprobe, fw_web_heights), and a
// page that zooms itself to that size as it is ready has it. Held at its end alone,
// one with no width in its tag was 980 wide until then, and a list of games zoomed
// for a view twice as high stood past the view's edge. So a tag is put in before
// anything of the page is there, and taken out again, which leaves its word standing;
// and one of the page's own is held as it comes in, before the script after it runs.
static NSString* Ios32WebViewFitAsReadSource() {
    return [NSString stringWithFormat:
        @"(function(d){var r=d.documentElement,t=d.createElement('meta');t.name='viewport';"
        @"t.content='width=device-width,initial-scale=1,minimum-scale=1,maximum-scale=1,user-scalable=no';"
        @"r.appendChild(t);r.removeChild(t);"
        @"var o=new MutationObserver(function(){"
        @"if(d.querySelector('meta[name=\"viewport\" i]:not([data-ios32])'))%@});"
        @"o.observe(d,{childList:true,subtree:true});"
        @"d.addEventListener('DOMContentLoaded',function(){o.disconnect();},true);})(document);",
        Ios32WebViewFitSource(NO)];
}

// Puts the scripts for the switch, on or off, among `scripts`, in place of those that
// are there. The others are taken out one by one before all are removed: what
// `userScripts` answers is the controller's own list, a copy of it too, and is empty
// with it. A guest that set the switch once its view was made had none of the others
// from then on, the era's names and Web SQL among them.
static void Ios32FitPages(WKUserContentController* scripts, BOOL fit) {
    NSArray<NSString*>* const ours =
        @[ Ios32WebViewFitAsReadSource(), Ios32WebViewFitSource(NO), Ios32WebViewFitSource(YES) ];
    NSMutableArray<WKUserScript*>* const others = [NSMutableArray array];
    for (WKUserScript* script in scripts.userScripts)
        if (![ours containsObject:script.source]) [others addObject:script];
    [scripts removeAllUserScripts];
    for (WKUserScript* script in others) [scripts addUserScript:script];
    if (!fit)
        [scripts addUserScript:[[[WKUserScript alloc] initWithSource:ours[0]
                                                       injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                    forMainFrameOnly:YES] autorelease]];
    [scripts addUserScript:[[[WKUserScript alloc] initWithSource:Ios32WebViewFitSource(fit)
                                                   injectionTime:WKUserScriptInjectionTimeAtDocumentEnd
                                                forMainFrameOnly:YES] autorelease]];
}

// The rules that lay a page out in pages, as UIWebView did by its pagination
// properties (tools/devprobe, fw_web_pages): columns as wide as the view and as high,
// each beside the last or below it. WebKit's own word for a paged page ("-webkit-paged-x")
// begins a new one at a page break, as the mode of that name did, but takes no length; so
// a length of its own is laid out in columns, which begin a new one at a column break.
//
// Pages that go to the left begin at the right, where the scroll view of today is put as
// the page is there; UIWebView's was left at the last page. Pages that go upwards are laid
// out downwards: nothing scrolls above a page's top.
static NSString* Ios32WebViewPagesRules(Ios32WebPages pages) {
    if (pages.mode < 1 || pages.mode > 4) return @"";
    const BOOL down = pages.mode == 2 || pages.mode == 3, left = pages.mode == 4;
    NSString* const gap = [NSString stringWithFormat:@"column-gap:%dpx!important;", pages.gap];
    NSString* const side = left ? @"direction:rtl!important;" : @"";
    NSString* const inside = left ? @"body{direction:ltr}" : @"";
    if (pages.breaking == 0 && pages.length <= 0)
        return [NSString stringWithFormat:@"html{overflow:-webkit-paged-%@!important;%@%@}%@",
                                          down ? @"y" : @"x", gap, side, inside];
    NSString* const length = pages.length > 0 ? [NSString stringWithFormat:@"%dpx", pages.length]
                             : down           ? @"100vh"
                                              : @"100vw";
    return [NSString stringWithFormat:
        @"html{column-fill:auto!important;column-width:%@!important;width:%@!important;height:%@!important;%@%@%@}%@",
        down ? @"100vw" : length, down ? @"100vw" : length, down ? length : @"100vh",
        down ? @"-webkit-column-axis:vertical!important;" : @"", gap, side, inside];
}

// The same, put into a page that is there or is about to be.
static NSString* Ios32WebViewPagesSource(Ios32WebPages pages) {
    return [NSString stringWithFormat:
        @"/*ios32 pages*/(function(d){var s=d.querySelector('style[data-ios32-pages]');"
        @"if(!s){s=d.createElement('style');s.setAttribute('data-ios32-pages','');"
        @"(d.head||d.documentElement).appendChild(s);}s.textContent='%@';})(document);",
        Ios32WebViewPagesRules(pages)];
}

// Puts it among `scripts` in place of the one that is there; with no pages, none.
static void Ios32PutInPages(WKUserContentController* scripts, Ios32WebPages pages) {
    NSMutableArray<WKUserScript*>* const others = [NSMutableArray array];
    for (WKUserScript* script in scripts.userScripts)
        if (![script.source hasPrefix:@"/*ios32 pages*/"]) [others addObject:script];
    if (pages.mode == 0 && others.count == scripts.userScripts.count) return;
    [scripts removeAllUserScripts];
    for (WKUserScript* script in others) [scripts addUserScript:script];
    if (pages.mode == 0) return;
    [scripts addUserScript:[[[WKUserScript alloc] initWithSource:Ios32WebViewPagesSource(pages)
                                                   injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                                forMainFrameOnly:YES] autorelease]];
}

// How many there are of what is `content` large, in a view of `view`, drawn at `zoom`.
// One, before anything is laid out.
static NSUInteger Ios32WebPageCount(Ios32WebPages pages, CGSize content, CGSize view, CGFloat zoom) {
    if (pages.mode < 1 || pages.mode > 4) return 0;
    const BOOL down = pages.mode == 2 || pages.mode == 3;
    const CGFloat all = down ? content.height : content.width;
    const CGFloat gap = pages.gap * zoom;
    const CGFloat one = (pages.length > 0 ? pages.length * zoom : down ? view.height : view.width) + gap;
    return one > 0 ? (NSUInteger)std::max<long>(1, lround((all + gap) / one)) : 1;
}

// A timer of no time at all is one of a millisecond, as it was to the era's WebKit,
// so timers of 1 and of 0 go off in the order they were set (tools/devprobe,
// fw_web_timers). Today's lets the one of 0 go first, and the pages of an SDK that
// talks to its app by going to addresses then go to two at once, of which the app
// is asked about the last (fw_web_goes).
static NSString* const kIos32WebViewTimersSource =
    @"(function(){['setTimeout','setInterval'].forEach(function(name){var set=window[name];"
    @"window[name]=function(work,after){var given=[].slice.call(arguments);"
    @"given[1]=after>=1?after:1;return set.apply(window,given);};});})();";

// What the guest's pages are told of the device: "platform" and "language", and the
// screen the guest is told, "width" and "height" upright and "scale", which are 0
// where it is told the host's own.
static NSDictionary* Ios32PageIsTold() {
    double wide = 0, high = 0, scale = 2;
    if (const char* spec = ios32::screenOverride()) sscanf(spec, "%lfx%lf@%lf", &wide, &high, &scale);
    // As WebKit said it on iOS 9: "ja-jp".
    NSString* language = [NSUserDefaults.standardUserDefaults stringArrayForKey:@"AppleLanguages"].firstObject;
    if (ios32::systemVersionOverride()) language = language.lowercaseString;
    return @{
        @"platform" : ios32::guestIsPad() ? @"iPad" : @"iPhone",
        @"language" : language ?: @"en-us",
        @"width" : @(MIN(wide, high)),
        @"height" : @(MAX(wide, high)),
        @"scale" : @(scale),
    };
}

// Puts a page back among what UIWebView's told it and had, where today's WebKit
// answers for the host or no longer has the name (tools/devprobe, fw_web_agent). In
// every frame, before the page's own scripts:
//
// - the device, the language and the screen are the ones the guest is told, in
//   navigator, in screen and in every media question about the device, of a style
//   sheet or of matchMedia: a page made for an iPad's width is an iPad's on a phone;
// - WebKit's own names of the events of a transition and of an animation, of the
//   audio context and of its nodes, and document.width and height;
// - the application cache, which has nothing newer for a page that names a manifest;
// - the events of a change to the document. They are sent when the script that made
//   the change is over, where UIWebView sent them inside it, and what a listener
//   changes itself sends none: one that keeps itself from being called again with a
//   mark of its own would be called for ever.
static NSString* const kIos32WebViewEraSource = @R"JS((function (w, d, told) {
    function part(work) { try { work(); } catch (x) {} }
    function tell(on, name, get) { Object.defineProperty(on, name, {get: get, configurable: true, enumerable: true}); }
    function says(on, name, value) { tell(on, name, function () { return value; }); }
    function has(on, name, value) {
        if (value && !(name in on)) Object.defineProperty(on, name, {value: value, writable: true, configurable: true});
    }
    var W = told.width, H = told.height, R = told.scale;
    part(function () {
        says(w.Navigator.prototype, 'platform', told.platform);
        says(w.Navigator.prototype, 'language', told.language);
    });
    if (W) part(function () {
        var S = w.Screen.prototype;
        says(S, 'width', W); says(S, 'availWidth', W); says(S, 'height', H); says(S, 'availHeight', H);
        says(S, 'colorDepth', 32); says(S, 'pixelDepth', 32);
        Object.defineProperty(w, 'devicePixelRatio', {value: R, writable: true, configurable: true, enumerable: true});
    });
    if (W) part(function () {
        var asked = /\(\s*(?:-webkit-)?(min-|max-)?(?:-webkit-)?device-(width|height|aspect-ratio|pixel-ratio)\s*:\s*([\d.]+)\s*(px|em|rem|\/\s*([\d.]+))?\s*\)/gi;
        function answered(text) {
            return text.replace(asked, function (all, most, what, number, unit, under) {
                what = what.toLowerCase();
                var ratio = what == 'aspect-ratio' || what == 'pixel-ratio', wanted = parseFloat(number);
                if (under) wanted /= parseFloat(under);
                else if (/em/i.test(unit)) wanted *= 16;
                else if (!unit && !ratio && wanted) return all;
                var have = what == 'width' ? W : what == 'height' ? H : what == 'pixel-ratio' ? R : W / H;
                var holds = !most ? Math.abs(have - wanted) < 1e-4 : /min/i.test(most) ? have >= wanted - 1e-4 : have <= wanted + 1e-4;
                return holds ? '(min-width: 0px)' : '(min-width: 99999px)';
            }).replace(/\((min-|max-)?resolution\s*(:[^)]*)?\)/gi, '(min-width: 99999px)');  // one it did not know
        }
        function settle(media) {
            var text = media && media.mediaText, now = text && answered(text);
            if (now && now !== text) media.mediaText = now;
        }
        function rules(list) {
            for (var i = 0; list && i < list.length; ++i) {
                settle(list[i].media);
                if (list[i].styleSheet) sheet(list[i].styleSheet);
                else if (list[i].cssRules) rules(list[i].cssRules);
            }
        }
        var seen = new WeakMap();
        function sheet(one) {
            settle(one.media);
            var list = null;
            try { list = one.cssRules; } catch (x) {}
            if (!list || seen.get(one) === list.length) return;
            seen.set(one, list.length);
            rules(list);
        }
        function all() { part(function () { for (var i = 0; i < d.styleSheets.length; ++i) sheet(d.styleSheets[i]); }); }
        d.addEventListener('DOMContentLoaded', all, false);
        d.addEventListener('load', function (e) { if (/^(link|style)$/i.test(e.target.nodeName)) all(); }, true);
        w.addEventListener('load', all, false);
        var ask = w.matchMedia;
        w.matchMedia = function (question) { return ask.call(w, answered(String(question))); };
    });
    part(function () {
        has(w, 'WebKitTransitionEvent', w.TransitionEvent);
        has(w, 'WebKitAnimationEvent', w.AnimationEvent);
        ['Width', 'Height'].forEach(function (name) {
            var on = w.Document.prototype;
            if (!(name.toLowerCase() in on)) tell(on, name.toLowerCase(), function () {
                return this.documentElement ? this.documentElement['scroll' + name] : 0;
            });
        });
    });
    part(function () {
        if (!w.AudioContext || w.webkitAudioContext) return;
        has(w, 'webkitAudioContext', w.AudioContext);
        function also(kind, name, now) { if (w[kind]) has(w[kind].prototype, name, w[kind].prototype[now]); }
        also('AudioContext', 'createGainNode', 'createGain');
        also('AudioContext', 'createDelayNode', 'createDelay');
        also('AudioContext', 'createJavaScriptNode', 'createScriptProcessor');
        ['AudioBufferSourceNode', 'OscillatorNode'].forEach(function (kind) {
            also(kind, 'noteOn', 'start');
            also(kind, 'noteOff', 'stop');
        });
        also('AudioBufferSourceNode', 'noteGrainOn', 'start');
    });
    part(function () {
        if ('applicationCache' in w) return;
        var cache = new w.EventTarget(), page = d.documentElement, status = 0;
        ['UNCACHED', 'IDLE', 'CHECKING', 'DOWNLOADING', 'UPDATEREADY', 'OBSOLETE'].forEach(function (name, i) { cache[name] = i; });
        ['checking', 'error', 'noupdate', 'downloading', 'progress', 'updateready', 'cached', 'obsolete'].forEach(function (name) { cache['on' + name] = null; });
        tell(cache, 'status', function () { return status; });
        function hear(name) {
            var e = new w.Event(name), own = cache['on' + name];
            cache.dispatchEvent(e);
            if (typeof own == 'function') own.call(cache, e);
        }
        function look() { w.setTimeout(function () { status = 2; hear('checking'); status = 1; hear('noupdate'); }, 0); }
        function refuse() { throw new w.DOMException('no newer cache', 'InvalidStateError'); }
        cache.update = function () { if (status) look(); else refuse(); };
        cache.swapCache = refuse;
        cache.abort = function () {};
        has(w, 'applicationCache', cache);
        if (w === w.top && /^http/.test(w.location.protocol) && page && page.hasAttribute('manifest')) {
            status = 2;
            w.addEventListener('load', look, false);
        }
    });
    part(function () {
        if ('MutationEvent' in w) return;
        var names = ['DOMSubtreeModified', 'DOMNodeInserted', 'DOMNodeRemoved', 'DOMCharacterDataModified'];
        var add = w.EventTarget.prototype.addEventListener, watch = null;
        function send(name, to, node, more) {
            var e = new w.Event(name, {bubbles: true});
            for (var key in more) e[key] = more[key];
            if (to !== node) Object.defineProperty(e, 'target', {value: node});
            to.dispatchEvent(e);
        }
        function heard(changes) {
            changes.forEach(function (change) {
                var at = change.target;
                if (change.type == 'childList') {
                    [].forEach.call(change.removedNodes, function (node) { send(names[2], at, node, {relatedNode: at}); });
                    if (change.removedNodes.length) send(names[0], at, at);
                    [].forEach.call(change.addedNodes, function (node) { send(names[1], node, node, {relatedNode: at}); });
                    if (change.addedNodes.length) send(names[0], at, at);
                } else if (change.type == 'characterData') {
                    send(names[3], at, at, {prevValue: change.oldValue, newValue: at.data});
                    send(names[0], at, at);
                } else if (change.attributeName != 'style' && change.oldValue !== at.getAttribute(change.attributeName)) {
                    send(names[0], at, at);
                }
            });
            watch.takeRecords();
        }
        w.EventTarget.prototype.addEventListener = function (name) {
            if (!watch && names.indexOf(name) >= 0) {
                watch = new w.MutationObserver(heard);
                watch.observe(d, {subtree: true, childList: true, characterData: true, characterDataOldValue: true,
                                  attributes: true, attributeOldValue: true});
            }
            return add.apply(this, arguments);
        };
    });
}))JS";

static NSString* Ios32WebViewEraSource() {
    NSString* const told = [[[NSString alloc]
        initWithData:[NSJSONSerialization dataWithJSONObject:Ios32PageIsTold() options:0 error:nil]
            encoding:NSUTF8StringEncoding] autorelease];
    return [NSString stringWithFormat:@"%@(window, document, %@);", kIos32WebViewEraSource, told];
}

// UIKit's own word for a button, in whatever language the guest is running in.
// Reading another bundle's strings is not private API, and the alternative is
// shipping an English OK into a Japanese app.
static NSString* Ios32WebViewButton(NSString* key) {
    NSBundle* uikit = [NSBundle bundleForClass:UIView.class];
    return [uikit localizedStringForKey:key value:key table:nil];
}

// Every web view alive in this process. Not an owner -- a weak table, so an
// entry leaves when its object does; this is a list of who to tell, not what
// to keep. See Ios32RetireWebViews for what it is for.
//
// Written and read in pools of this side's own, as g_ios32LiveTextViews is.
// A weak table reads an entry as a retain and an autorelease, and reads more
// of them than it is asked for: -addObject: the ones whose hash lands where
// it looks, and all of them each time the table grows; -containsObject:,
// -removeObject: and -anyObject the one they find; -allObjects, an
// enumeration and -removeAllObjects every one. Only -count reads none.
// Measured on this Mac's Foundation. In the pool the guest has open, that
// held a view, an alert or an observer past its owners until the guest
// drained the pool, and for good in one it never drains.
static NSHashTable* g_ios32LiveWebViews = nil;

// Every alert, action sheet, popover and Game Center or media picker notice
// a guest has had on screen. Same weak table, same reason -- a list of who to
// tell. See Ios32DismissAlerts.
static NSHashTable* g_ios32LiveAlerts = nil;

// From the dialogue's own -show or presentation, inside the guest's send.
static void Ios32NoteLiveAlert(id view) {
    @autoreleasepool {
        if (!g_ios32LiveAlerts)
            g_ios32LiveAlerts = [[NSHashTable weakObjectsHashTable] retain];
        [g_ios32LiveAlerts addObject:view];
    }
}

// The user agent the guest has put into its registered defaults, or nil. In
// standins_defaults_keychain.mm.
static NSString* Ios32RegisteredUserAgent();

@implementation Ios32WebView

- (instancetype)initWithFrame:(CGRect)frame {
    if (!(self = [super initWithFrame:frame])) return nil;
    [self ios32Begin];
    return self;
}

// Out of a nib, which is where most of this era's web views came from: a
// controller's outlet, built by UINibDecoder by class name and so never seen
// by the substitution at the bind site. A guest's can be, and the real
// UIWebView it got ran WebKitLegacy's own thread, which released an over-released
// argument out of a delegate invocation on the first orientation change and
// took the launcher with it. -[UIWebView initWithCoder:] hands back one of
// these instead; see the swap beside UISearchDisplayController's.
//
// The keys are UIWebView's own, read only when the nib has them: an absent
// key is the default the frame initialiser has already set.
- (instancetype)initWithCoder:(NSCoder*)coder {
    if (!(self = [super initWithCoder:coder])) return nil;
    [self ios32Begin];
    if ([coder containsValueForKey:@"UIScalesPageToFit"])
        _scalesPageToFit = [coder decodeBoolForKey:@"UIScalesPageToFit"];
    if ([coder containsValueForKey:@"UIDataDetectorTypes"])
        _dataDetectorTypes = (NSUInteger)[coder decodeIntegerForKey:@"UIDataDetectorTypes"];
    else if ([coder containsValueForKey:@"UIDetectsPhoneNumbers"])
        _dataDetectorTypes = [coder decodeBoolForKey:@"UIDetectsPhoneNumbers"]
                                 ? UIDataDetectorTypePhoneNumber
                                 : UIDataDetectorTypeNone;
    if ([coder containsValueForKey:@"UIAllowsInlineMediaPlayback"])
        _allowsInlineMediaPlayback = [coder decodeBoolForKey:@"UIAllowsInlineMediaPlayback"];
    if ([coder containsValueForKey:@"UIMediaPlaybackRequiresUserAction"])
        _mediaPlaybackRequiresUserAction =
            [coder decodeBoolForKey:@"UIMediaPlaybackRequiresUserAction"];
    return self;
}

- (void)ios32Begin {
    // UIWebView's own defaults, which a guest that sets none of these was
    // written against.
    _dataDetectorTypes = UIDataDetectorTypePhoneNumber;
    _mediaPlaybackRequiresUserAction = YES;
    _mediaPlaybackAllowsAirPlay = YES;
    _allowsPictureInPictureMediaPlayback = YES;
    _keyboardDisplayRequiresUserAction = YES;
    // In a pool of its own, drained before the guest is answered; see
    // g_ios32LiveWebViews.
    @autoreleasepool {
        if (!g_ios32LiveWebViews)
            g_ios32LiveWebViews = [[NSHashTable weakObjectsHashTable] retain];
        [g_ios32LiveWebViews addObject:self];
    }
}

- (void)ios32LetGoOfItsOwn {
    // Both delegates are assign on WKWebView as well, and this object is on
    // its way out: a callback delivered after it would land on freed memory.
    _web.navigationDelegate = nil;
    _web.UIDelegate = nil;
    [_web stopLoading];
    [_web removeFromSuperview];
    [_web release];
    _web = nil;
    [_request release];
    _request = nil;
    [_agent release];
    _agent = nil;
    // The table is weak and clears its own entry; nothing to do here.
}

- (void)dealloc {
    [self ios32LetGoOfItsOwn];
    [super dealloc];
}

// Built on first use rather than in -init, so that the properties a guest sets
// in between land in the configuration. WKWebViewConfiguration is copied when
// the view is made and cannot be changed afterwards, and alloc, set, load is
// the order every app here uses.
// The session that asked for this is over, so the engine behind it goes now
// rather than whenever the guest's last view happens to be let go.
//
// It has to be now, and this is the crash that says so: a WKWebView in a
// window registers a WKApplicationStateTrackingView with the scene, and on
// every return to the foreground WebKit walks *up the responder chain* from it
// -- applicationWillEnterForeground -> hardwareKeyboardAvailabilityChanged ->
// -[UIResponder reloadInputViews] -> -[UIView nextResponder]. A web view left
// behind by a finished session is still registered and its chain still runs
// into that session's views, which are gone; five links up the walk retains
// freed memory and the whole launcher dies. Locking and unlocking the phone
// during a session did it, with a web view that was another app's, from the
// session before -- the app running had no web view of its own.
//
// The same reasoning as the run loop sources torn down in shutdown(): anything
// the guest left registered with the system goes on being called for as long
// as it is registered, and being called is the problem. UIWebView never showed
// this because WebKitLegacy does not watch the scene.
- (BOOL)ios32Retire {
    const BOOL had_engine = _web != nil;
    _retired = YES;
    _delegate = nil;
    _web.navigationDelegate = nil;
    _web.UIDelegate = nil;
    [_web stopLoading];
    // Out of the window first: that is what unregisters the state tracker, and
    // it is the registration rather than the object that does the harm.
    [_web removeFromSuperview];
    [_web release];
    _web = nil;
    [self removeFromSuperview];
    return had_engine;
}

- (WKWebView*)ios32Web {
    return [self ios32WebPrimed:YES];
}

// Built for a load the guest asked for, the view is not primed: that page is
// the document that gives it a JavaScript context. Priming it anyway set
// _priming *after* the load method had cleared it, so the guest's own page was
// the one whose start and finish were swallowed -- a PhoneGap shell loads
// www/index.html as the first thing its web view ever does, waits for
// webViewDidFinishLoad: to take its splash down, and shows the splash for ever.
- (WKWebView*)ios32WebForLoad {
    return [self ios32WebPrimed:NO];
}

- (WKWebView*)ios32WebPrimed:(BOOL)prime {
    if (_web) return _web;
    // Retired means the guest behind this is gone. Nothing is built for it --
    // a send arriving after the session ended is answered with nothing, which
    // is what every other part of a stopped session answers.
    if (_retired) return nil;
    WKWebViewConfiguration* cfg = [[[WKWebViewConfiguration alloc] init]
        autorelease];
    cfg.allowsInlineMediaPlayback = _allowsInlineMediaPlayback;
    cfg.mediaTypesRequiringUserActionForPlayback =
        _mediaPlaybackRequiresUserAction ? WKAudiovisualMediaTypeAll
                                         : (WKAudiovisualMediaTypes)0;
    cfg.allowsAirPlayForMediaPlayback = _mediaPlaybackAllowsAirPlay;
    cfg.allowsPictureInPictureMediaPlayback = _allowsPictureInPictureMediaPlayback;
    cfg.suppressesIncrementalRendering = _suppressesIncrementalRendering;
    // The two enumerations were declared a decade apart and share every bit,
    // including the all-ones "all": see UIDataDetectorTypes against
    // WKDataDetectorTypes.
    cfg.dataDetectorTypes = (WKDataDetectorTypes)_dataDetectorTypes;
    // A page loaded from a file reads the files beside it, as UIWebView let
    // it: an XMLHttpRequest for a file: URL, and one from the file: origin to
    // the network. WKWebView refuses both by default ("Cross origin requests
    // are only supported for HTTP"), and an Angular or Ionic shell of this era
    // fetches every template that way. Refused, a Cordova page starts, its
    // scripts run, and the screen stays white. Both switches are key-value
    // settings on the two objects; a WebKit without them leaves the page as it
    // was rather than taking the launch down.
    //
    // Neither key is one the SDK declares, and no published call does what
    // they do: the read access -loadFileURL:allowingReadAccessToURL: grants
    // lets WebKit load the files, not the page treat them as its own. Measured
    // on macOS 26.7's WebKit, AppKit's and Mac Catalyst's alike, on a page
    // loaded that way: without the keys an XMLHttpRequest or a fetch of a file
    // beside it fails, an image beside it taints a canvas and is refused as a
    // WebGL texture (SecurityError), its iframe's document is null to it, a
    // Worker or an import() from beside it is refused, and self.origin is
    // "null"; with them all of it works. A user script answering
    // XMLHttpRequest and fetch itself would bring back only those two. A URL
    // scheme handler of this side's own brings back all of it, but the page's
    // location, origin and responseURL stop being file: ones, a synchronous
    // request for a missing file throws instead of answering status 0, and a
    // file: URL the page builds itself is another origin's. So the keys stay.
    @try {
        [cfg.preferences setValue:@YES forKey:@"allowFileAccessFromFileURLs"];
        [cfg setValue:@YES forKey:@"allowUniversalAccessFromFileURLs"];
    } @catch (NSException* e) {
        NSLog(@"ios32: a page from a file keeps WebKit's file rules: %@",
              ios32::exceptionForTheLog(e));
    }
    Ios32FitPages(cfg.userContentController, _scalesPageToFit);
    Ios32PutInPages(cfg.userContentController, _pages);
    WKUserScript* timers = [[[WKUserScript alloc]
          initWithSource:kIos32WebViewTimersSource
           injectionTime:WKUserScriptInjectionTimeAtDocumentStart
        forMainFrameOnly:NO] autorelease];
    [cfg.userContentController addUserScript:timers];
    WKUserScript* era = [[[WKUserScript alloc]
          initWithSource:Ios32WebViewEraSource()
           injectionTime:WKUserScriptInjectionTimeAtDocumentStart
        forMainFrameOnly:NO] autorelease];
    [cfg.userContentController addUserScript:era];
    // A UIWebView's pages were a phone's or a pad's own. On an iPad WebKit asks
    // for a Mac's today, and lays them out as one's.
    cfg.defaultWebpagePreferences.preferredContentMode = WKContentModeMobile;
    // Web SQL, which UIWebView had and WebKit no longer does: in every frame,
    // before the page's own scripts, and only where the page finds no
    // openDatabase of its own. See webSqlScript and the text input panel
    // below, which is the channel it answers through.
    WKUserScript* websql = [[[WKUserScript alloc]
          initWithSource:@(ios32::webSqlScript().c_str())
           injectionTime:WKUserScriptInjectionTimeAtDocumentStart
        forMainFrameOnly:NO] autorelease];
    [cfg.userContentController addUserScript:websql];
    _web = [[WKWebView alloc] initWithFrame:self.bounds configuration:cfg];
    _web.customUserAgent = [self ios32Agent];
    _web.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                            UIViewAutoresizingFlexibleHeight;
    _web.allowsLinkPreview = _allowsLinkPreview;
    _web.navigationDelegate = self;
    _web.UIDelegate = self;
    _web.backgroundColor = self.backgroundColor;
    _web.opaque = self.isOpaque;
    _web.scrollView.backgroundColor = self.backgroundColor;
    [self addSubview:_web];
    // UIWebView drew from the process's cookie jar, so an app that signed in
    // over NSURLConnection and then opened a web view was already signed in
    // there. WKWebView keeps its own and starts empty. What is in the shared
    // jar is copied across at this point, which is the half that matters --
    // the sign-in comes first and the page that needs it comes second.
    WKHTTPCookieStore* jar =
        _web.configuration.websiteDataStore.httpCookieStore;
    for (NSHTTPCookie* cookie in NSHTTPCookieStorage.sharedHTTPCookieStorage
                                     .cookies)
        [jar setCookie:cookie completionHandler:nil];
    if (!prime) return _web;
    // An empty document, so that there is a JavaScript context to evaluate in.
    //
    // A UIWebView always had one; a WKWebView that has never been asked to
    // load anything has none, and -evaluateJavaScript:completionHandler: on
    // one of those **never calls back at all**. Not an error, not nil -- the
    // handler is simply never run, so the synchronous shim above waits out its
    // whole two seconds and answers nothing.
    //
    // Measured, and it is not a corner: an app of this age asks
    // `navigator.userAgent` to build its own, and every one of those calls took
    // 2,010 milliseconds. One launch made twelve of them in its first twenty
    // seconds, on the main thread, with the guest turn held. That is most of
    // the launch.
    //
    // The callbacks this load produces are swallowed: the guest did not ask
    // for it and its delegate must not hear about it.
    _priming = YES;
    NSLog(@"ios32: priming a web view with an empty document");
    [_web loadHTMLString:@"<html><body></body></html>"
                 baseURL:[NSURL URLWithString:@"about:blank"]];
    return _web;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _web.frame = self.bounds;
}

// Both forwarded, because the guest set them on what it believes is the web
// view itself. A guest that clears the colour means to see what is behind the
// page, and the page has a background of its own that has to be cleared too.
- (void)setBackgroundColor:(UIColor*)color {
    [super setBackgroundColor:color];
    _web.backgroundColor = color;
    _web.scrollView.backgroundColor = color;
}

- (void)setOpaque:(BOOL)opaque {
    [super setOpaque:opaque];
    _web.opaque = opaque;
}

- (id)delegate {
    return _delegate;
}

- (void)setDelegate:(id)delegate {
    _delegate = delegate;
}

- (void)loadRequest:(NSURLRequest*)request {
    // Whatever the priming load is doing, from here the callbacks belong to
    // the guest -- it has asked for a page and its delegate is entitled to
    // hear about that one.
    _priming = NO;
    Ios32WebWatch(self, @"loads", request.URL.absoluteString);
    [_request release];
    _request = [request retain];
    WKWebView* web = [self ios32WebForLoad];
    // WKWebView refuses a file: URL through -loadRequest: and keeps a separate
    // call for it, which also has to be told what else on disk the page may
    // read: a local page of this era pulls its images and scripts out of the
    // directory it sits in.
    if (request.URL.isFileURL) {
        [web loadFileURL:request.URL
            allowingReadAccessToURL:[request.URL URLByDeletingLastPathComponent]];
        return;
    }
    // A web address with no host -- "http://" and nothing after it -- is one
    // WebKit drops without a word: no policy question, no failure. UIWebView
    // asked its delegate about it like any other and then failed the load.
    // One SDK learns the browser's user agent that way: it loads "http://",
    // reads the header off the request its -webView:shouldStartLoadWithRequest:
    // is handed, answers no, and turns the run loop until it has the header.
    // Told nothing, it turned it for ever inside the app's launch.
    NSString* scheme = request.URL.scheme.lowercaseString;
    if (([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) &&
        !request.URL.host.length) {
        [self ios32AnswerHostlessLoad:request];
        return;
    }
    [web loadRequest:request];
}

- (void)loadHTMLString:(NSString*)html baseURL:(NSURL*)base {
    // Whatever the priming load is doing, from here the callbacks belong to
    // the guest -- it has asked for a page and its delegate is entitled to
    // hear about that one.
    _priming = NO;
    Ios32WebWatch(self, @"is given a page", html);
    [_request release];
    _request = base ? [[NSURLRequest requestWithURL:base] retain] : nil;
    [[self ios32WebForLoad] loadHTMLString:(html ?: @"") baseURL:base];
}

- (void)loadData:(NSData*)data
             MIMEType:(NSString*)mime
     textEncodingName:(NSString*)encoding
              baseURL:(NSURL*)base {
    // Whatever the priming load is doing, from here the callbacks belong to
    // the guest -- it has asked for a page and its delegate is entitled to
    // hear about that one.
    _priming = NO;
    [_request release];
    _request = base ? [[NSURLRequest requestWithURL:base] retain] : nil;
    [[self ios32WebForLoad] loadData:(data ?: NSData.data)
                     MIMEType:(mime ?: @"text/html")
        characterEncodingName:(encoding ?: @"UTF-8")
                      baseURL:(base ?: [NSURL URLWithString:@"about:blank"])];
}

// None of these builds the view: a guest asking whether it can go back before
// anything was ever loaded gets the answer it would have got, and does not pay
// for a web engine to hear it.
- (void)reload {
    // Whatever the priming load is doing, from here the callbacks belong to
    // the guest -- it has asked for a page and its delegate is entitled to
    // hear about that one.
    _priming = NO;
    [_web reload];
}

- (void)stopLoading {
    [_web stopLoading];
}

- (void)goBack {
    [_web goBack];
}

- (void)goForward {
    [_web goForward];
}

- (BOOL)canGoBack {
    return _web.canGoBack;
}

- (BOOL)canGoForward {
    return _web.canGoForward;
}

- (BOOL)isLoading {
    return _web.isLoading;
}

- (NSURLRequest*)request {
    return _request;
}

- (UIScrollView*)scrollView {
    return [self ios32Web].scrollView;
}

- (BOOL)scalesPageToFit {
    return _scalesPageToFit;
}

- (void)setScalesPageToFit:(BOOL)scales {
    _scalesPageToFit = scales;
    // Set after the view exists, which is what a guest reconfiguring a web
    // view it has already loaded into does. The user scripts were made from the
    // old value and run on every page, so they are made again from the new one,
    // and the page that is there now is told directly.
    if (_web) {
        Ios32FitPages(_web.configuration.userContentController, scales);
        [_web evaluateJavaScript:Ios32WebViewFitSource(scales) completionHandler:nil];
    }
}

// Data detectors and the two media switches live in the configuration, which
// WKWebView copies when it is built and never reads again. That is a real trap
// here rather than a footnote: the view is built lazily, and -scrollView builds
// it -- so a guest that turns off bouncing before it sets these, which is an
// ordinary thing to write, would have had them silently dropped.
//
// While nothing has been loaded there is nothing to lose, so the view is simply
// built again with the new configuration. Once a page is in it, rebuilding
// would throw that page away, which is worse than the property not taking; that
// case is said out loud instead.
- (void)ios32Reconfigure {
    if (!_web) return;  // not built yet: the build will read them
    if (_request || _web.URL) {
        static dispatch_once_t said;
        dispatch_once(&said, ^{
            NSLog(@"ios32: a web view property that lives in the configuration "
                  @"was set after a page was loaded, so it does not take; see "
                  @"-[Ios32WebView ios32Reconfigure]");
        });
        return;
    }
    _web.navigationDelegate = nil;
    _web.UIDelegate = nil;
    [_web removeFromSuperview];
    [_web release];
    _web = nil;
    [self ios32Web];
}

- (NSUInteger)dataDetectorTypes {
    return _dataDetectorTypes;
}

- (void)setDataDetectorTypes:(NSUInteger)types {
    if (types == _dataDetectorTypes) return;
    _dataDetectorTypes = types;
    [self ios32Reconfigure];
}

// The property this one was called before iOS 3.0 renamed it.
- (BOOL)detectsPhoneNumbers {
    return (_dataDetectorTypes & UIDataDetectorTypePhoneNumber) != 0;
}

- (void)setDetectsPhoneNumbers:(BOOL)detects {
    [self setDataDetectorTypes:(detects ? UIDataDetectorTypePhoneNumber
                                        : UIDataDetectorTypeNone)];
}

- (BOOL)allowsInlineMediaPlayback {
    return _allowsInlineMediaPlayback;
}

- (void)setAllowsInlineMediaPlayback:(BOOL)allows {
    if (allows == _allowsInlineMediaPlayback) return;
    _allowsInlineMediaPlayback = allows;
    [self ios32Reconfigure];
}

- (BOOL)mediaPlaybackRequiresUserAction {
    return _mediaPlaybackRequiresUserAction;
}

- (void)setMediaPlaybackRequiresUserAction:(BOOL)requires {
    if (requires == _mediaPlaybackRequiresUserAction) return;
    _mediaPlaybackRequiresUserAction = requires;
    [self ios32Reconfigure];
}

- (BOOL)mediaPlaybackAllowsAirPlay {
    return _mediaPlaybackAllowsAirPlay;
}

- (void)setMediaPlaybackAllowsAirPlay:(BOOL)allows {
    if (allows == _mediaPlaybackAllowsAirPlay) return;
    _mediaPlaybackAllowsAirPlay = allows;
    [self ios32Reconfigure];
}

- (BOOL)allowsPictureInPictureMediaPlayback {
    return _allowsPictureInPictureMediaPlayback;
}

- (void)setAllowsPictureInPictureMediaPlayback:(BOOL)allows {
    if (allows == _allowsPictureInPictureMediaPlayback) return;
    _allowsPictureInPictureMediaPlayback = allows;
    [self ios32Reconfigure];
}

- (BOOL)suppressesIncrementalRendering {
    return _suppressesIncrementalRendering;
}

- (void)setSuppressesIncrementalRendering:(BOOL)suppresses {
    if (suppresses == _suppressesIncrementalRendering) return;
    _suppressesIncrementalRendering = suppresses;
    [self ios32Reconfigure];
}

- (BOOL)allowsLinkPreview {
    return _allowsLinkPreview;
}

- (void)setAllowsLinkPreview:(BOOL)allows {
    _allowsLinkPreview = allows;
    _web.allowsLinkPreview = allows;
}

// Kept and told, and nothing else: WKWebView has no public switch for it, so a page
// that asks for its field from a script alone has it without the keyboard.
- (BOOL)keyboardDisplayRequiresUserAction {
    return _keyboardDisplayRequiresUserAction;
}

- (void)setKeyboardDisplayRequiresUserAction:(BOOL)requires {
    _keyboardDisplayRequiresUserAction = requires;
}

- (void)ios32LayOutInPages:(Ios32WebPages)pages {
    if (memcmp(&pages, &_pages, sizeof pages) == 0) return;
    const BOOL there = pages.mode != 0 || _pages.mode != 0;
    _pages = pages;
    if (!_web || !there) return;
    Ios32PutInPages(_web.configuration.userContentController, pages);
    [_web evaluateJavaScript:Ios32WebViewPagesSource(pages) completionHandler:nil];
}

- (NSInteger)paginationMode {
    return _pages.mode;
}

- (void)setPaginationMode:(NSInteger)mode {
    Ios32WebPages pages = _pages;
    pages.mode = mode;
    [self ios32LayOutInPages:pages];
}

- (NSInteger)paginationBreakingMode {
    return _pages.breaking;
}

- (void)setPaginationBreakingMode:(NSInteger)breaking {
    Ios32WebPages pages = _pages;
    pages.breaking = breaking;
    [self ios32LayOutInPages:pages];
}

- (CGFloat)pageLength {
    return _pages.length;
}

- (void)setPageLength:(CGFloat)length {
    Ios32WebPages pages = _pages;
    pages.length = (int)length;
    [self ios32LayOutInPages:pages];
}

- (CGFloat)gapBetweenPages {
    return _pages.gap;
}

- (void)setGapBetweenPages:(CGFloat)gap {
    Ios32WebPages pages = _pages;
    pages.gap = (int)gap;
    [self ios32LayOutInPages:pages];
}

- (NSUInteger)pageCount {
    return Ios32WebPageCount(_pages, _web ? _web.scrollView.contentSize : CGSizeZero, self.bounds.size,
                             _web ? _web.scrollView.zoomScale : 1);
}

// The era's call is synchronous and WKWebView's is not, and nothing rearranges
// that: the guest is inside a send that has to come back with a string.
//
// On the main thread the wait has to turn the run loop, because the main queue
// is where WKWebView delivers the reply -- a plain block there would be
// waiting for a message only this thread can deliver. Turning it re-enters,
// which is a state the callback path already handles and which UIWebView put
// its own callers in every time it ran the web thread.
//
// Off the main thread the work is sent there and this one waits on a
// semaphore. Either way the turn is lent for the duration: a guest thread
// holding the turn while the main thread is what it is waiting for is the
// shape of every hang this project has had. And either way the wait is
// bounded, because an unbounded one inside a guest send is the other shape.
//
// Except where the script asks what the page is told of the device, which needs no
// page to answer; see -ios32SaysOfTheDevice:. That is also the only way an answer
// reaches a guest's callback at all. The reply to -evaluateJavaScript: arrives on
// the main queue, and a guest callback is already inside a block on that queue, so
// it cannot be delivered until the callback returns -- and an app of this age makes
// the view and reads navigator.userAgent in the same one.
- (NSString*)stringByEvaluatingJavaScriptFromString:(NSString*)script {
    if (!script.length) return @"";
    Ios32WebWatch(self, @"runs", script);
    if (NSString* known = [self ios32SaysOfTheDevice:script]) return known;
    // How many, how long, and how many gave up. A synchronous script on the
    // main thread is the most expensive thing a guest can ask for here -- it
    // is a round trip to another process with the run loop turning underneath
    // it -- and the only way to argue about the cost is to have measured it.
    static std::atomic<uint64_t> js_calls{0};
    static std::atomic<uint64_t> js_nanos{0};
    static std::atomic<uint64_t> js_gave_up{0};
    const uint64_t js_began = mach_absolute_time();
    WKWebView* web = [self ios32Web];
    static const NSTimeInterval kLimit = 2.0;
    __block NSString* answer = nil;
    __block BOOL done = NO;
    __block BOOL abandoned = NO;
    // The run loop this is about to be turned on, so the reply can stop it the
    // moment it lands. Without that the wait below polls, and polling is what
    // made this the slowest thing in the process: a reply that was ready in a
    // tenth of a millisecond still cost a whole ten-millisecond slice, and a
    // guest that runs a script per view -- which is what a web-backed screen
    // does -- pays that on every one of them. `sample` on the phone's own
    // workload put 4,636 of 5,491 main-thread samples inside this method:
    // eighty-four per cent of everything the main thread did.
    CFRunLoopRef loop = NSThread.isMainThread ? CFRunLoopGetCurrent() : nullptr;
    void (^reply)(id, NSError*) = ^(id value, NSError* error) {
        NSString* text = error ? nil : [Ios32WebViewString(value) retain];
        // The wait gave up and the caller has its answer already. Nothing to
        // hand this to, so it is let go rather than left behind.
        if (abandoned) {
            [text release];
            return;
        }
        answer = text;
        done = YES;
        if (loop) CFRunLoopStop(loop);
    };

    ios32::ObjCBridge* bridge =
        ios32::bridgeOfGeneration(ios32::bridgeGeneration());
    ios32::ObjCBridge::LentTurn lent;
    // Lent off the main thread and kept on it, which is not an inconsistency
    // but the two halves of the same rule.
    //
    // Off the main thread the wait is *for* the main thread, and a guest
    // context holding the turn while it waits for the main one is the shape of
    // every hang this project has had. On the main thread there is nothing to
    // hand the turn to that would help: the reply comes from WebKit, which
    // wants nothing from the guest. What lending there did instead was let
    // another context take the turn -- and then the run loop this method is
    // turning fired one of the guest's own timers, whose trampoline asked for
    // the turn back and waited two seconds for it.
    //
    // Measured: after the polling wait was replaced, 1,074 of the 1,314
    // samples still inside this method were exactly that -- __NSFireTimer into
    // a trampoline into pthread_cond_wait -- against 238 actually waiting for
    // the script. The turn is recursive on the same thread, so keeping it
    // means the re-entrant timer runs straight through instead.
    if (bridge && !NSThread.isMainThread) lent = bridge->lendGuestTurn();
    if (NSThread.isMainThread) {
        [web evaluateJavaScript:script completionHandler:reply];
        // Whether the main *queue* can be drained from here at all, asked
        // rather than assumed -- because the answer turned out to be no, and
        // everything about this wait follows from it.
        //
        // A guest callback arrives inside a block on the main queue, and
        // libdispatch does not drain that queue re-entrantly. WebKit delivers
        // this completion handler on the main queue. So turning the run loop
        // runs run-loop sources -- a CFRunLoopPerformBlock posted here does
        // run -- and never the reply, however long it waits. Measured with
        // both probes side by side: the run-loop one ran, the main-queue one
        // never did, and every `navigator.userAgent` in a guest's launch took
        // 2,010 milliseconds, which is this method's whole bound.
        //
        // So the bound is not waited out any more. A sentinel goes on the
        // queue with the request; one short turn of the run loop is enough to
        // see whether it came back. If it did, the queue is live and the reply
        // can arrive, so the rest of the bound is worth waiting. If it did
        // not, nothing this thread does will produce an answer and waiting is
        // just a stall with the guest turn held.
        __block BOOL queue_lives = NO;
        dispatch_async(dispatch_get_main_queue(), ^{ queue_lives = YES; });
        NSDate* deadline = [NSDate dateWithTimeIntervalSinceNow:kLimit];
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.02, false);
        // The whole of what is left rather than a slice of it, and without
        // returning after one source: the reply stops the loop itself, so this
        // is one turn in the ordinary case instead of a hundred a second.
        while (queue_lives && !done && deadline.timeIntervalSinceNow > 0) {
            CFRunLoopRunInMode(kCFRunLoopDefaultMode,
                               deadline.timeIntervalSinceNow, false);
        }
        if (!queue_lives && !done) {
            static uint64_t unreachable = 0;
            if (++unreachable <= 5) {
                NSLog(@"ios32: a script cannot be answered from inside a guest "
                      @"callback -- WebKit replies on the main queue and this "
                      @"thread is already inside one of its blocks. See "
                      @"Ios32WebView.");
            }
        }
    } else {
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_main_queue(), ^{
            [web evaluateJavaScript:script
                  completionHandler:^(id value, NSError* error) {
                      reply(value, error);
                      dispatch_semaphore_signal(ready);
                  }];
        });
        dispatch_semaphore_wait(
            ready, dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(kLimit * NSEC_PER_SEC)));
        dispatch_release(ready);
    }
    abandoned = !done;
    if (bridge && !NSThread.isMainThread) bridge->regainGuestTurn(lent);
    {
        static mach_timebase_info_data_t tb = [] {
            mach_timebase_info_data_t v;
            mach_timebase_info(&v);
            return v;
        }();
        const uint64_t took =
            (mach_absolute_time() - js_began) * tb.numer / tb.denom;
        const uint64_t n = js_calls.fetch_add(1, std::memory_order_relaxed) + 1;
        const uint64_t total =
            js_nanos.fetch_add(took, std::memory_order_relaxed) + took;
        if (abandoned) js_gave_up.fetch_add(1, std::memory_order_relaxed);
        // Any one of them that cost a frame or more, by name. An average
        // hides the shape of this completely: a hundred scripts that answer
        // instantly and four that take a quarter of a second each are the
        // same average as a hundred slow ones, and only the first is worth
        // doing anything about.
        if (took > 16000000) {
            static uint64_t slow = 0;
            if (++slow <= 40) {
                NSString* head = script.length > 70
                                     ? [script substringToIndex:70]
                                     : script;
                NSLog(@"ios32: a script took %.0f ms: %@", took / 1e6, head);
            }
        }
        if (n % 20 == 0) {
            NSLog(@"ios32: %llu synchronous scripts, %.1f s in them (%.1f ms "
                  @"each), %llu gave up",
                  (unsigned long long)n, total / 1e9, total / 1e6 / (double)n,
                  (unsigned long long)js_gave_up.load(std::memory_order_relaxed));
        }
    }
    if (abandoned) {
        // Said once: a script that outlives the bound is a real finding, and
        // the empty string the guest is about to get is not an answer.
        static dispatch_once_t said;
        dispatch_once(&said, ^{
            NSLog(@"ios32: a script did not finish within %.0f s and the guest "
                  @"was told nothing came back; see Ios32WebView",
                  kLimit);
        });
    }
    // Never nil. UIWebView's own contract is a string, and a guest of this age
    // reads one without checking: a guest can put the answer straight into
    // -[NSMutableString stringWithString:], which raises on nil, and the raise
    // came out through the block that was building its user agent and ended it.
    // An empty string is not an answer either -- the comment above says so, and
    // the log line beside it says which script -- but it is the shape of the
    // thing the guest asked for, and the guest can carry on.
    return answer ? [answer autorelease] : @"";
}

// The guest's delegate is a guest object, and asking one whether it responds
// is a send like any other. Its method table is read instead: the class is
// registered with the runtime, so the method is either in it or it is not, and
// nothing has to be messaged to find out.
- (BOOL)ios32DelegateHas:(SEL)selector {
    if (!_delegate) return NO;
    return class_getInstanceMethod(object_getClass(_delegate), selector) !=
           nullptr;
}

- (void)ios32Tell:(SEL)selector {
    if (![self ios32DelegateHas:selector]) return;
    ((void (*)(id, SEL, id))objc_msgSend)(_delegate, selector, self);
}

// What this view's pages are told the browser is: the guest's own words where it has
// registered some, and else those for what it is told of the device. Settled when
// the view first needs it, as UIWebView settled it: a view that has shown a page
// keeps its own whatever is registered after (tools/devprobe, fw_web_agent).
- (NSString*)ios32Agent {
    if (!_agent) {
        NSString* const own = Ios32RegisteredUserAgent();
        _agent = own ? [own copy]
                     : [@(ios32::webUserAgentFor(ios32::systemVersionOverride(),
                                                 UIDevice.currentDevice.systemVersion.UTF8String,
                                                 ios32::guestIsPad()).c_str()) retain];
    }
    return _agent;
}

// The answer to a script that only asks what the page is told of the device, or nil.
- (NSString*)ios32SaysOfTheDevice:(NSString*)script {
    if (![script hasPrefix:@"navigator."]) return nil;
    NSString* const name = [[script substringFromIndex:10]
        stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"; \n"]];
    if ([name isEqualToString:@"userAgent"]) return [self ios32Agent];
    if ([name isEqualToString:@"appVersion"]) {
        NSString* const agent = [self ios32Agent];
        return [agent hasPrefix:@"Mozilla/"] ? [agent substringFromIndex:8] : agent;
    }
    if ([name isEqualToString:@"platform"] || [name isEqualToString:@"language"])
        return Ios32PageIsTold()[name];
    return nil;
}

// The request as UIWebView handed it to the delegate: with the User-Agent
// header on it, the view's own whatever the guest had put there. WebKit adds that
// header later, on the way to the network, so the request a navigation action
// carries has none -- and a delegate that learns the browser's user agent by
// reading it off this request learned nil.
- (NSURLRequest*)ios32RequestAsUIWebViewSentIt:(NSURLRequest*)request {
    if (!request) return request;
    NSMutableURLRequest* sent = [[request mutableCopy] autorelease];
    [sent setValue:[self ios32Agent] forHTTPHeaderField:@"User-Agent"];
    return sent;
}

// A load WebKit will not start; see -loadRequest:. Asked on the next turn of
// the main run loop, as WebKit's own question would arrive, and failed as
// UIWebView failed it if the delegate lets it go ahead.
- (void)ios32AnswerHostlessLoad:(NSURLRequest*)request {
    [self retain];
    [request retain];
    dispatch_async(dispatch_get_main_queue(), ^{
        SEL ask = @selector(webView:shouldStartLoadWithRequest:navigationType:);
        BOOL go = YES;
        if ([self ios32DelegateHas:ask]) {
            // A guest's BOOL, read as its byte; see guestBoolAsThisSides.
            go = ((ios32::GuestBOOL (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
                     _delegate, ask, self, [self ios32RequestAsUIWebViewSentIt:request],
                     5 /* UIWebViewNavigationTypeOther */) != 0;
        }
        if (go) {
            [self ios32Tell:@selector(webViewDidStartLoad:)];
            [self ios32Failed:[NSError errorWithDomain:NSURLErrorDomain
                                                  code:NSURLErrorBadURL
                                              userInfo:@{NSURLErrorFailingURLErrorKey :
                                                             request.URL ?: (id)NSNull.null}]];
        }
        [request release];
        [self release];
    });
}

- (void)webView:(WKWebView*)web
    decidePolicyForNavigationAction:(WKNavigationAction*)action
                    decisionHandler:(void (^)(WKNavigationActionPolicy))decide {
    SEL ask = @selector(webView:shouldStartLoadWithRequest:navigationType:);
    if (![self ios32DelegateHas:ask]) {
        decide(WKNavigationActionPolicyAllow);
        return;
    }
    // The empty document ios32Web loads for its JavaScript context is not the
    // guest's navigation, and "its delegate must not hear about it" has to
    // mean the *start* as well as the finish. The finish was already swallowed
    // and this was not, so a guest that pairs the two was told a load began
    // and never told how it ended -- which for a delegate keeping a state
    // machine on that pair is a state it never leaves. A guest that keeps one
    // over shouldStartLoadWithRequest: and webViewDidFinishLoad: had its
    // loading spinner turn for ever.
    //
    // Matched on the URL and not on the flag alone. _priming is cleared on the
    // way through didFinishNavigation rather than before the load, exactly so
    // that the guest's own first request -- which can arrive while the empty
    // document is still in flight -- is one it does hear about; suppressing on
    // the flag would swallow that one too.
    if (_priming) {
        NSString* url = action.request.URL.absoluteString;
        if (!url.length || [url isEqualToString:@"about:blank"]) {
            decide(WKNavigationActionPolicyAllow);
            return;
        }
    }
    // The two enumerations agree on all five named cases and part company only
    // on "other", which WebKit numbers -1 where UIKit numbered 5.
    NSInteger kind = action.navigationType;
    if (kind < 0) kind = 5;  // UIWebViewNavigationTypeOther
    BOOL go = ((ios32::GuestBOOL (*)(id, SEL, id, id, NSInteger))objc_msgSend)(
                  _delegate, ask, self, [self ios32RequestAsUIWebViewSentIt:action.request],
                  kind) != 0;
    Ios32WebWatch(self, go ? @"asked, and may go to" : @"asked, and may not go to",
                  action.request.URL.absoluteString);
    decide(go ? WKNavigationActionPolicyAllow : WKNavigationActionPolicyCancel);
}

// What a response is shown as is WebKit's to decide but for one case: a page
// of the guest's own, read from a file.
//
// UIWebView looked at what a file held. A guest whose whole interface is a
// page can keep it in its bundle under a name with no extension -- the file
// starts <!doctype html> -- and loads it with -loadRequest: of a file URL.
// WebKit today takes a file's type from its extension, calls this one
// application/octet-stream, which it cannot show, and with nobody to ask
// turns the response away: the load fails as "Frame load interrupted"
// (WebKitErrorDomain 102), the guest hears -webView:didFailLoadWithError:,
// and a guest that is driven by what its page asks for never leaves its first
// frame. Allowed, the same bytes are read as the page they are.
//
// So the main frame's response from a file is allowed whatever type it was
// given. Everything else is as WebKit decides when it is not asked: shown
// if it can be, and turned away if not.
- (void)webView:(WKWebView*)web
    decidePolicyForNavigationResponse:(WKNavigationResponse*)response
                      decisionHandler:(void (^)(WKNavigationResponsePolicy))decide {
    if (response.forMainFrame && response.response.URL.isFileURL) {
        if (!response.canShowMIMEType) {
            static int said = 0;
            if (++said <= 3)
                NSLog(@"ios32: %@ is a file WebKit calls %@ and would not show; read as the "
                      @"page UIWebView read it as",
                      response.response.URL.lastPathComponent, response.response.MIMEType);
        }
        decide(WKNavigationResponsePolicyAllow);
        return;
    }
    decide(response.canShowMIMEType ? WKNavigationResponsePolicyAllow
                                    : WKNavigationResponsePolicyCancel);
}

- (void)webView:(WKWebView*)web
    didStartProvisionalNavigation:(WKNavigation*)navigation {
    if (_priming) return;
    [self ios32Tell:@selector(webViewDidStartLoad:)];
}

- (void)webView:(WKWebView*)web didFinishNavigation:(WKNavigation*)navigation {
    // The empty document ios32Web loads to give the view a JavaScript context.
    // Cleared on the way through rather than before the load, because the
    // guest's own first request can arrive while it is still in flight and
    // that one it must hear about.
    if (_priming) {
        _priming = NO;
        NSLog(@"ios32: the web view's empty document finished; it has a "
              @"JavaScript context now");
        return;
    }
    [self ios32Tell:@selector(webViewDidFinishLoad:)];
}

- (void)ios32Failed:(NSError*)error {
    if (_priming) {
        _priming = NO;
        NSLog(@"ios32: the web view's empty document failed: %@", error);
        return;
    }
    SEL tell = @selector(webView:didFailLoadWithError:);
    if (![self ios32DelegateHas:tell]) return;
    // Passed on unchanged, including the cancel WebKit reports when one
    // navigation replaces another. UIWebView reported that too, and what to
    // make of it is the guest's own delegate's judgement to make.
    ((void (*)(id, SEL, id, id))objc_msgSend)(_delegate, tell, self, error);
}

- (void)webView:(WKWebView*)web
    didFailNavigation:(WKNavigation*)navigation
            withError:(NSError*)error {
    [self ios32Failed:error];
}

- (void)webView:(WKWebView*)web
    didFailProvisionalNavigation:(WKNavigation*)navigation
                       withError:(NSError*)error {
    [self ios32Failed:error];
}

// target="_blank" and window.open. WKWebView asks whether to make a second web
// view and shows nothing at all if the answer is none; UIWebView had no second
// view to make and loaded the link where it stood. Same here.
- (WKWebView*)webView:(WKWebView*)web
    createWebViewWithConfiguration:(WKWebViewConfiguration*)configuration
               forNavigationAction:(WKNavigationAction*)action
                    windowFeatures:(WKWindowFeatures*)features {
    if (!action.targetFrame && action.request.URL) [web loadRequest:action.request];
    return nil;
}

// The three panels UIWebView put up by itself. WKWebView shows nothing unless
// its UI delegate does, so a page calling alert() would sit there having
// apparently done nothing -- and a page calling confirm() would take the "no"
// branch without asking anybody.
- (void)webView:(WKWebView*)web
    runJavaScriptAlertPanelWithMessage:(NSString*)message
                      initiatedByFrame:(WKFrameInfo*)frame
                     completionHandler:(void (^)(void))done {
    UIViewController* host = Ios32HostPresenter();
    if (!host) {
        done();
        return;
    }
    UIAlertController* panel =
        [UIAlertController alertControllerWithTitle:nil
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [panel addAction:[UIAlertAction actionWithTitle:Ios32WebViewButton(@"OK")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* a) {
                                              done();
                                            }]];
    [host presentViewController:panel animated:YES completion:nil];
}

- (void)webView:(WKWebView*)web
    runJavaScriptConfirmPanelWithMessage:(NSString*)message
                        initiatedByFrame:(WKFrameInfo*)frame
                       completionHandler:(void (^)(BOOL))done {
    UIViewController* host = Ios32HostPresenter();
    if (!host) {
        done(NO);
        return;
    }
    UIAlertController* panel =
        [UIAlertController alertControllerWithTitle:nil
                                            message:message
                                     preferredStyle:UIAlertControllerStyleAlert];
    [panel addAction:[UIAlertAction actionWithTitle:Ios32WebViewButton(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction* a) {
                                              done(NO);
                                            }]];
    [panel addAction:[UIAlertAction actionWithTitle:Ios32WebViewButton(@"OK")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* a) {
                                              done(YES);
                                            }]];
    [host presentViewController:panel animated:YES completion:nil];
}

- (void)webView:(WKWebView*)web
    runJavaScriptTextInputPanelWithPrompt:(NSString*)prompt
                              defaultText:(NSString*)text
                         initiatedByFrame:(WKFrameInfo*)frame
                        completionHandler:(void (^)(NSString*))done {
    // A Web SQL request from webSqlScript rather than a prompt for a person:
    // answered at once, and the page goes on with the answer. The origin is
    // the frame's, spelled as WebKit named its database folders.
    static NSString* const websql = @"\x01ios32-websql\x01";
    if ([prompt hasPrefix:websql]) {
        WKSecurityOrigin* o = frame.securityOrigin;
        const std::string origin = std::string(o.protocol.UTF8String ?: "") + "_" +
                                   (o.host.UTF8String ?: "") + "_" +
                                   std::to_string((long)o.port);
        NSString* request = [prompt substringFromIndex:websql.length];
        done(@(ios32::webSqlAnswer(origin, request.UTF8String ?: "").c_str()));
        return;
    }
    UIViewController* host = Ios32HostPresenter();
    if (!host) {
        done(nil);
        return;
    }
    UIAlertController* panel =
        [UIAlertController alertControllerWithTitle:nil
                                            message:prompt
                                     preferredStyle:UIAlertControllerStyleAlert];
    [panel addTextFieldWithConfigurationHandler:^(UITextField* field) {
      field.text = text;
    }];
    [panel addAction:[UIAlertAction actionWithTitle:Ios32WebViewButton(@"Cancel")
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction* a) {
                                              done(nil);
                                            }]];
    __block UIAlertController* held = panel;
    [panel addAction:[UIAlertAction actionWithTitle:Ios32WebViewButton(@"OK")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction* a) {
                                              done(held.textFields.firstObject.text
                                                       ?: @"");
                                            }]];
    [host presentViewController:panel animated:YES completion:nil];
}

@end

// Every alert a guest still had on screen, taken down with the session.
//
// The alert is a real UIAlertController presented on the launcher's own scene,
// so nothing about the guest going away removes it: it stayed up over the app
// list and over whatever was started next, with buttons whose handler belongs
// to a session that is over. A guest whose server has gone raises one whenever
// it cannot reach it, which is every time now, so this is the ordinary case
// rather than a corner of it.
//
// Not animated. The window it is over is being emptied in the same breath, and
// an animation would still be running when it is.
// Every window over the screen, and what each answers where the bars are.
//
// A dead-looking app that has not crashed is almost always a window nobody can
// see: it is over part of the display, it answers hitTest: with itself, and
// everything under it -- the guest's tab bar, and the launcher's own back
// button -- stops taking touches. Nothing in a log said so before this, and
// finding one took a debugger attached to the running process.
//
// Read rather than reasoned about: the level, the frame, whether it is hidden
// and whether it has a root controller are each a different reason a window
// might be lying there, and the last column is the one that decides it --
// which window actually answers a touch at the middle of the screen, at the
// tab bar and at the navigation bar.
void ios32::ObjCBridge::reportWindowsOverTheScreen() const {
#if TARGET_OS_IPHONE
    UIWindowScene* scene = nil;
    for (UIScene* s in UIApplication.sharedApplication.connectedScenes) {
        if ([s isKindOfClass:[UIWindowScene class]]) { scene = (UIWindowScene*)s; break; }
    }
    if (!scene) return;
    // The scene's own extent rather than its screen's: on a tablet in Split
    // View the screen reaches into the app beside this one.
    const CGSize screen = scene.coordinateSpace.bounds.size;
    const CGPoint probes[3] = {
        {screen.width / 2, screen.height / 2},        // the middle
        {screen.width / 2, screen.height - 40},       // where a tab bar sits
        {screen.width / 2, 60},                       // where a bar's back is
    };
    static const char* const kWhere[3] = {"middle", "tab bar", "nav bar"};
    for (UIWindow* w in scene.windows) {
        char answers[160];
        int n = 0;
        for (int i = 0; i < 3 && n < (int)sizeof answers - 40; ++i) {
            UIView* hit = [w hitTest:[w convertPoint:probes[i] fromWindow:nil]
                           withEvent:nil];
            n += snprintf(answers + n, sizeof answers - n, "%s%s=%s",
                          i ? " " : "", kWhere[i],
                          hit ? object_getClassName(hit) : "nothing");
        }
        // The bounds and the transform beside the frame, because a guest's
        // window is scaled: the frame is the two multiplied together and says
        // neither of them, and a hit test is asked in the bounds.
        const CGAffineTransform t = w.transform;
        NSLog(@"ios32: window %p %s level %g frame %g,%g %gx%g bounds %gx%g "
              @"scale %g,%g%s%s, root %s; %s",
              w, w.isKeyWindow ? "key" : "not key", (double)w.windowLevel,
              w.frame.origin.x, w.frame.origin.y, w.frame.size.width,
              w.frame.size.height, w.bounds.size.width, w.bounds.size.height,
              t.a, t.d, w.isHidden ? ", hidden" : "",
              w.alpha < 0.01 ? ", transparent" : "",
              w.rootViewController ? object_getClassName(w.rootViewController)
                                   : "none",
              answers);
    }
    // And which of them a touch actually reaches, which the lines above only
    // hint at: several windows answer hitTest: at the same point and the one in
    // front is the one UIKit delivers to. Reading a stack of "answers" and
    // guessing the order is how an afternoon goes; this says it.
    for (int i = 0; i < 3; ++i) {
        UIWindow* winner = nil;
        for (UIWindow* w in scene.windows) {
            if (w.isHidden || w.alpha < 0.01) continue;
            if (![w hitTest:[w convertPoint:probes[i] fromWindow:nil]
                  withEvent:nil]) {
                continue;
            }
            // Later in the scene's list wins at the same level: that list is
            // back to front, which is the order UIKit draws and tests them in.
            if (!winner || w.windowLevel >= winner.windowLevel) winner = w;
        }
        NSLog(@"ios32:   a touch at the %s goes to %p (%s)", kWhere[i], winner,
              winner ? (winner.rootViewController
                            ? object_getClassName(winner.rootViewController)
                            : "no root")
                     : "nobody");
    }
    // IOS32_HITAT=x,y -- one point, in the display's own coordinates, walked
    // all the way down.
    //
    // The three probes above say which window a touch reaches, and the next
    // question is always which *view*, because "the guest's window" is not an
    // answer when the guest is not responding to a tap on one of its own
    // controls. This prints the chain the hit test actually returned, from the
    // window to the deepest view, with each one's frame in its parent.
    static const char* const at = getenv("IOS32_HITAT");
    double hx = 0, hy = 0;
    if (at && sscanf(at, "%lf,%lf", &hx, &hy) == 2) {
        const CGPoint p = CGPointMake(hx, hy);
        UIWindow* win = nil;
        UIView* hit = nil;
        for (UIWindow* w in scene.windows) {
            if (w.isHidden || w.alpha < 0.01) continue;
            UIView* v = [w hitTest:[w convertPoint:p fromWindow:nil]
                         withEvent:nil];
            if (!v) continue;
            if (!win || w.windowLevel >= win.windowLevel) { win = w; hit = v; }
        }
        // And who is presenting over the window, because an empty container on
        // top of the guest's own view is a presentation and nothing else, and
        // the class of the thing being presented is the only way to say whose.
        for (UIWindow* w in scene.windows) {
            UIViewController* vc = w.rootViewController;
            if (!vc) continue;
            NSLog(@"ios32:   window %p root %s", w, object_getClassName(vc));
            for (UIViewController* p = vc.presentedViewController; p;
                 p = p.presentedViewController) {
                NSLog(@"ios32:     presenting %s, style %ld, view %gx%g",
                      object_getClassName(p), (long)p.modalPresentationStyle,
                      p.view.bounds.size.width, p.view.bounds.size.height);
            }
        }
        if (!hit) {
            NSLog(@"ios32:   nothing is under %g,%g", hx, hy);
        } else {
            NSLog(@"ios32:   %g,%g is in window %p:", hx, hy, win);
            NSMutableArray<UIView*>* chain = [NSMutableArray array];
            for (UIView* v = hit; v; v = v.superview) [chain insertObject:v atIndex:0];
            for (UIView* v in chain) {
                NSLog(@"ios32:     %s frame %g,%g %gx%g%s%s%s",
                      object_getClassName(v), v.frame.origin.x, v.frame.origin.y,
                      v.frame.size.width, v.frame.size.height,
                      v.isUserInteractionEnabled ? "" : ", no touches",
                      v.isHidden ? ", hidden" : "",
                      v.alpha < 0.01 ? ", transparent" : "");
            }
            // And every control in that window, with where it is on the glass.
            //
            // The chain above says what the hit test found; this says what it
            // should have found. A control drawn in one place and living in
            // another is the difference between an app that ignores a tap and
            // one that never had a chance to see it, and the two look the same
            // from outside.
            __block int said = 0;
            __block void (^walk)(UIView*, int) = nil;
            walk = ^(UIView* v, int depth) {
                if (said++ > 70 || depth > 10) return;
                char pad[24];
                const int n = depth * 2 < 22 ? depth * 2 : 22;
                memset(pad, ' ', n);
                pad[n] = 0;
                // The rect in the window's own space, which is the space a hit
                // test is asked in -- convertRect:toView:nil stops at the
                // window and does not undo its transform, so these are not
                // display coordinates and must not be read as any.
                const CGRect r = [v convertRect:v.bounds toView:nil];
                // A disabled control is drawn and takes nothing, which is the
                // exact shape of "the button does not respond" -- and it is
                // not covered by the three flags every view has, so it has to
                // be asked of the control itself. Without it, a menu whose
                // three buttons look alike and two of them ignore a tap is
                // walked as three that take touches.
                const bool off = [v isKindOfClass:[UIControl class]] &&
                                 !((UIControl*)v).isEnabled;
                const bool takes = v.isUserInteractionEnabled && !v.isHidden &&
                                   v.alpha >= 0.01 && !off;
                NSLog(@"ios32:     %s%s %g,%g %gx%g%s%s%s%s", pad,
                      object_getClassName(v), r.origin.x, r.origin.y,
                      r.size.width, r.size.height,
                      takes ? "" : " <- takes no touch",
                      off ? " disabled" : "",
                      v.isHidden ? " hidden" : "",
                      v.clipsToBounds ? " clips" : "");
                for (UIView* sub in v.subviews) walk(sub, depth + 1);
            };
            walk(win, 0);
            walk = nil;
        }
    }
#endif
}

void Ios32DismissAlerts(void) {
    NSUInteger dismissed = 0;
    // In a pool of its own: reading the table, and emptying it, is a retain
    // and an autorelease of every dialogue in it, and the list holds each one
    // too. See g_ios32LiveWebViews.
    @autoreleasepool {
        for (id view in g_ios32LiveAlerts.allObjects) {
            // Its delegate first, which is a guest object, named by a weak
            // reference: see Ios32ForgetDelegate.
            if ([view respondsToSelector:@selector(ios32ForgetDelegate)])
                [view performSelector:@selector(ios32ForgetDelegate)];
            // The alert's and the sheet's controller; the rest go with the
            // dialogue window below.
            if (![view isKindOfClass:[Ios32AlertView class]] &&
                ![view isKindOfClass:[Ios32ActionSheet class]])
                continue;
            UIViewController* vc = [view valueForKey:@"_shownController"];
            if (!vc) continue;
            [vc dismissViewControllerAnimated:NO completion:nil];
            // One that shows the dialogue itself holds it, and views of the
            // app's in it.
            if ([vc respondsToSelector:@selector(ios32LetGo)]) [vc performSelector:@selector(ios32LetGo)];
            ++dismissed;
        }
        [g_ios32LiveAlerts removeAllObjects];
    }
    // And whatever else is standing in the dialogue window, which the table
    // above does not name.
    //
    // Everything in that window used to belong to one of the stand-ins, and
    // each of those keeps its own way out. A share sheet does not: a guest
    // that presents a UIActivityViewController of its own has it moved to this
    // window on the way up -- see the swap in msgSend, and Ios32HostPresenter
    // -- and nothing on the guest's side then holds it. Left up it outlives
    // the session, over the app list, listing a page from an app that has
    // stopped. Found by walking the scene rather than kept in a table of its
    // own, because the window is the table: it holds exactly what this bridge
    // put there and nothing else may be presented into it.
    for (UIScene* scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow* w in ((UIWindowScene*)scene).windows) {
            if (![w isKindOfClass:[Ios32HostWindow class]]) continue;
            UIViewController* root = w.rootViewController;
            if (!root.presentedViewController) continue;
            [root dismissViewControllerAnimated:NO completion:nil];
            ++dismissed;
        }
    }
    if (!dismissed) return;
    NSLog(@"ios32:   alerts: %lu left on screen, dismissed",
          (unsigned long)dismissed);
}

// Every era text view this session made that is still alive, taken off the
// screen with it. See g_ios32LiveTextViews, which names them without holding
// them: what still has one -- the handle table, a window of the session's --
// lets go of it as the session's other objects go.
//
// In a pool of its own: reading the table is a retain and an autorelease of
// every view in it, and the list holds each one too, so in the pool of whoever
// called this a view taken off the screen would stay until that pool drained.
void Ios32RetireTextViews(void) {
    @autoreleasepool {
        NSArray* live = g_ios32LiveTextViews.allObjects;
        [g_ios32LiveTextViews removeAllObjects];
        if (!live.count) return;
        // Off the screen first, as the session's own windows are being taken
        // down around this.
        for (UIView* v in live) [v removeFromSuperview];
        NSLog(@"ios32:   text views: %lu taken off the screen", (unsigned long)live.count);
    }
}

// A guest instance freed while a web view still names it its delegate. The
// delegate is assign, as UIWebView's was, and a guest controller of the era
// let go of its web view in its own -dealloc without clearing it -- harmless
// on a phone, where the web view died with the controller. Here the handle
// table keeps the web view, and its engine, to the end of the turn at least,
// and a view it is still in longer: a load still in flight told its failure
// to the freed controller, whose address the allocator was free to give
// somebody else. Cleared as the instance is
// recycled, beside the notification registrations, on the main thread where
// the web views live. That is inside the guest's last release, with the
// guest's pool open, so the table is read in a pool of its own; see
// g_ios32LiveWebViews.
void Ios32ForgetWebViewDelegate(const void* obj) {
    if (!obj || !g_ios32LiveWebViews) return;
    void (^forget)(void) = ^{
        @autoreleasepool {
            for (Ios32WebView* view in g_ios32LiveWebViews.allObjects)
                if ([view delegate] == (id)obj) [view setDelegate:nil];
        }
    };
    if ([NSThread isMainThread]) forget();
    else dispatch_async(dispatch_get_main_queue(), forget);
}

// Every web view this session made, taken down with it. Called from
// ObjCBridge::shutdown; see -ios32Retire for why it cannot wait.
void Ios32RetireWebViews(void) {
    // -count reads no entry.
    if (!g_ios32LiveWebViews.count) return;
    NSUInteger retired = 0;
    // In a pool of its own, as Ios32RetireTextViews reads its table: every
    // web view the list names is retained and autoreleased by the reading.
    @autoreleasepool {
        for (Ios32WebView* view in g_ios32LiveWebViews.allObjects)
            if ([view ios32Retire]) ++retired;
    }
    if (!retired) return;
    // Counted in the log beside the other teardown counts, because the number
    // that matters is whether it reached zero: a web view still standing after
    // a session is the shape of the crash this is here to prevent. Engines
    // rather than shims -- a shim that never loaded anything never built one,
    // and counting those made this line answer a question nobody asked.
    NSLog(@"ios32:   web views: %lu engine%s shut down", (unsigned long)retired,
          retired == 1 ? "" : "s");
}
