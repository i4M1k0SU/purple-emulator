// What a program is told of a Bonjour search for a type nobody offers, by the
// three ways the era had: NSNetServiceBrowser, CFNetServiceBrowser and
// DNSServiceBrowse.
//
// Since iOS 14 an app may search only for the types its own Info.plist lists,
// and a search for any other is refused as it is asked for. The era's program
// had no such list and was never refused: its search began, and found nothing.
//
// Lines fw.bonjour.<way>: what the call answered and what the program was
// told in the three seconds after it. The type is one of the probe's own, and
// nothing is offered on the network.

#import <CFNetwork/CFNetwork.h>
#import <UIKit/UIKit.h>
#include <dns_sd.h>
#include <sys/select.h>

#import "devprobe.h"
#import "fw_common.h"

#define FW_TYPE "_dpnobody._tcp"

@interface FWBonjourTold : UIResponder <NSNetServiceBrowserDelegate>
@property (nonatomic, retain) NSMutableArray *told;
@end
@implementation FWBonjourTold
@synthesize told;
- (void)netServiceBrowserWillSearch:(NSNetServiceBrowser *)b {
    [told addObject:@"will search"];
}
- (void)netServiceBrowserDidStopSearch:(NSNetServiceBrowser *)b {
    [told addObject:@"stopped"];
}
- (void)netServiceBrowser:(NSNetServiceBrowser *)b didNotSearch:(NSDictionary *)e {
    [told addObject:[NSString stringWithFormat:@"did not search, %@", [e objectForKey:NSNetServicesErrorCode]]];
}
- (void)netServiceBrowser:(NSNetServiceBrowser *)b didFindService:(NSNetService *)s moreComing:(BOOL)more {
    [told addObject:@"found"];
}
@end

static NSMutableArray *s_cf_told;
static void FWFound(CFNetServiceBrowserRef b, CFOptionFlags flags, CFTypeRef found, CFStreamError *e, void *info) {
    [s_cf_told addObject:[NSString stringWithFormat:@"called with flags %d%s, error %d of domain %d", (int)flags,
                                                    found ? " and a find" : "", e ? (int)e->error : 0,
                                                    e ? (int)e->domain : 0]];
}
static int s_replies;
static void DNSSD_API FWReply(DNSServiceRef r, DNSServiceFlags f, uint32_t i, DNSServiceErrorType e, const char *name,
                              const char *type, const char *domain, void *context) {
    s_replies++;
}

static NSString *FWTold(NSArray *told) {
    return told.count ? [told componentsJoinedByString:@"; "] : @"nothing";
}

DP_CASE(fw_bonjour_search, behaviour) {
    static NSNetServiceBrowser *browser;
    static FWBonjourTold *delegate;
    delegate = [[FWBonjourTold alloc] init];
    delegate.told = [NSMutableArray array];
    browser = [[NSNetServiceBrowser alloc] init];
    browser.delegate = delegate;
    [browser searchForServicesOfType:@FW_TYPE "." inDomain:@"local."];
    NSString *within = FWTold(delegate.told);
    [browser searchForServicesOfType:@FW_TYPE "." inDomain:@"local."];

    s_cf_told = [[NSMutableArray alloc] init];
    static CFNetServiceBrowserRef cf;
    NSString *began = nil;
    CFNetServiceClientContext context = {0, NULL, NULL, NULL, NULL};
    CFStreamError e = {0, 0}, again = {0, 0};
    cf = CFNetServiceBrowserCreate(NULL, FWFound, &context);
    CFNetServiceBrowserScheduleWithRunLoop(cf, CFRunLoopGetMain(), kCFRunLoopCommonModes);
    const Boolean one = CFNetServiceBrowserSearchForServices(cf, CFSTR("local."), CFSTR(FW_TYPE), &e);
    const Boolean two = CFNetServiceBrowserSearchForServices(cf, CFSTR("local."), CFSTR(FW_TYPE), &again);
    began = [NSString stringWithFormat:@"%d, error %d; again %d, error %d; told %@", one, (int)e.error, two,
                                       (int)again.error, FWTold(s_cf_told)];

    static DNSServiceRef dns;
    const DNSServiceErrorType answered = DNSServiceBrowse(&dns, 0, 0, FW_TYPE, "local.", FWReply, NULL);

    DPAfter(c, 3, ^{
        DPReport(c, "fw.bonjour.NSNetServiceBrowser.within", YES, nil, DPJStr(within));
        DPReport(c, "fw.bonjour.NSNetServiceBrowser", YES, nil, DPJStr(FWTold(delegate.told)));
        [delegate.told removeAllObjects];
        [browser stop];
        DPReport(c, "fw.bonjour.NSNetServiceBrowser.stop.within", YES, nil, DPJStr(FWTold(delegate.told)));
        DPReport(c, "fw.bonjour.CFNetServiceBrowser", YES, nil, DPJStr(began));
        DPReport(c, "fw.bonjour.CFNetServiceBrowser.told", YES, nil, DPJStr(FWTold(s_cf_told)));
        [s_cf_told removeAllObjects];
        CFStreamError mine = {7, 42};
        CFNetServiceBrowserStopSearch(cf, &mine);
        DPReport(c, "fw.bonjour.CFNetServiceBrowser.stop.within", YES, nil, DPJStr(FWTold(s_cf_told)));
        NSString *said = @"no socket";
        if (answered == kDNSServiceErr_NoError && dns) {
            const int fd = DNSServiceRefSockFD(dns);
            fd_set ready;
            FD_ZERO(&ready);
            struct timeval no_time = {0, 0};
            if (fd >= 0) {
                FD_SET(fd, &ready);
                const int n = select(fd + 1, &ready, NULL, NULL, &no_time);
                const DNSServiceErrorType e = n > 0 ? DNSServiceProcessResult(dns) : 0;
                said = [NSString stringWithFormat:@"%d to read, error %d, %d replies", n, (int)e, s_replies];
            }
            DNSServiceRefDeallocate(dns);
        }
        DPReport(c, "fw.bonjour.DNSServiceBrowse", YES, nil,
                 DPJStr([NSString stringWithFormat:@"%d; %@", (int)answered, said]));
        DPAfter(c, 1, ^{
            DPReport(c, "fw.bonjour.NSNetServiceBrowser.stop", YES, nil, DPJStr(FWTold(delegate.told)));
            DPReport(c, "fw.bonjour.CFNetServiceBrowser.stop", YES, nil, DPJStr(FWTold(s_cf_told)));
            CFNetServiceBrowserInvalidate(cf);
            CFRelease(cf);
            cf = NULL;
            browser.delegate = nil;
            browser = nil;
            delegate = nil;
        });
    });
}
