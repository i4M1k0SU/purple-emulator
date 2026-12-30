// What a socket is told of one network interface (device): the requests of
// ioctl that name an interface in a struct ifreq and are answered in it --
// SIOCGIFADDR, SIOCGIFDSTADDR, SIOCGIFBRDADDR, SIOCGIFNETMASK, SIOCGIFFLAGS,
// SIOCGIFMETRIC, SIOCGIFMTU and SIOCGIFPHYS. It is how a program written for
// any Unix finds its own address: a game that serves a match to the network
// it is on asks it of "en0", and says that it has none where it is refused.
//
// Nothing of the owner's is said: no IP address, no mask. An address is said
// by its family and length and by what it is the same as in getifaddrs's
// list, whose own answers are cases/net_ifname.m's.

#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/sockio.h>
#include <unistd.h>

#import "devprobe.h"

static const char *const kAsked[] = {
    "lo0", "pdp_ip0", "ap1", "en0", "en1", "awdl0", "nosuch0", "",
};

static const struct {
    const char *name;
    unsigned long request;
    BOOL address;
} kRequests[] = {
    {"SIOCGIFADDR", SIOCGIFADDR, YES},       {"SIOCGIFDSTADDR", SIOCGIFDSTADDR, YES},
    {"SIOCGIFBRDADDR", SIOCGIFBRDADDR, YES}, {"SIOCGIFNETMASK", SIOCGIFNETMASK, YES},
    {"SIOCGIFFLAGS", SIOCGIFFLAGS, NO},      {"SIOCGIFMETRIC", SIOCGIFMETRIC, NO},
    {"SIOCGIFMTU", SIOCGIFMTU, NO},          {"SIOCGIFPHYS", SIOCGIFPHYS, NO},
};

static BOOL inet(const struct sockaddr *sa, uint32_t *out) {
    if (!sa || sa->sa_family != AF_INET) return NO;
    *out = ((const struct sockaddr_in *)(const void *)sa)->sin_addr.s_addr;
    return YES;
}

// What an address is: zero, or the interface's own first address, its far end
// or its mask as getifaddrs lists them.
static NSString *sameAs(const char *name, uint32_t v) {
    if (!v) return @"zero";
    NSString *said = @"other";
    struct ifaddrs *all = NULL;
    if (getifaddrs(&all) != 0) return said;
    for (struct ifaddrs *a = all; a; a = a->ifa_next) {
        uint32_t own = 0, far = 0;
        if (strcmp(a->ifa_name, name) != 0 || !inet(a->ifa_addr, &own)) continue;
        if (own == v) said = @"its address";
        else if (inet(a->ifa_dstaddr, &far) && far == v) said = @"its far end";
        else if (a->ifa_netmask && ((const struct sockaddr_in *)(const void *)a->ifa_netmask)->sin_addr.s_addr == v)
            said = @"its mask";
        break;
    }
    freeifaddrs(all);
    return said;
}

static NSString *ask(int s, const char *name, unsigned long request, BOOL address) {
    // The sixteen bytes after the name begin as 0xA5, to see which are written.
    struct ifreq q;
    memset(&q, 0xA5, sizeof q);
    memset(q.ifr_name, 0, sizeof q.ifr_name);
    strncpy(q.ifr_name, name, sizeof q.ifr_name - 1);
    errno = 0;
    const int returned = ioctl(s, request, &q);
    const int e = errno;
    const unsigned char *b = (const unsigned char *)&q.ifr_ifru;
    unsigned written = 0;
    for (unsigned i = 0; i < 16; i++)
        if (b[i] != 0xA5) written = i + 1;
    if (returned != 0) return DPJObject(@"errno", DPJInt(e), @"written", DPJUInt(written), nil);
    if (!address) {
        int number = 0;
        memcpy(&number, b, sizeof number);
        if (written <= 2) number = q.ifr_flags;
        return DPJObject(@"value", DPJHex32((uint32_t)number & (written <= 2 ? 0xFFFFu : ~0u)), @"written",
                         DPJUInt(written), nil);
    }
    const struct sockaddr_in *in = (const struct sockaddr_in *)(const void *)&q.ifr_addr;
    BOOL rest = in->sin_port == 0;
    for (unsigned i = 0; i < sizeof in->sin_zero; i++) rest = rest && in->sin_zero[i] == 0;
    return DPJObject(@"len", DPJUInt(in->sin_len), @"family", DPJUInt(in->sin_family), @"is",
                     DPJStr(sameAs(name, in->sin_addr.s_addr)), @"rest zero", DPJBool(rest), nil);
}

DP_CASE(net_ifreq, device) {
    const int s = socket(AF_INET, SOCK_DGRAM, 0);
    for (size_t i = 0; i < sizeof kAsked / sizeof kAsked[0]; i++) {
        NSMutableString *said = [NSMutableString string];
        for (size_t k = 0; k < sizeof kRequests / sizeof kRequests[0]; k++)
            [said appendFormat:@"%s%@:%@", k ? "," : "", DPJCStr(kRequests[k].name),
                               ask(s, kAsked[i], kRequests[k].request, kRequests[k].address)];
        NSString *line = [NSString stringWithFormat:@"net.ifreq.%s", kAsked[i][0] ? kAsked[i] : "empty"];
        DPReport(c, line.UTF8String, YES, nil, [NSString stringWithFormat:@"{%@}", said]);
    }

    // Other sockets, and what is no socket.
    const int stream = socket(AF_INET, SOCK_STREAM, 0), six = socket(AF_INET6, SOCK_DGRAM, 0);
    int ends[2] = {-1, -1};
    pipe(ends);
    DPReport(c, "net.ifreq.asked.of", YES, nil,
             DPJObject(@"a stream", ask(stream, "lo0", SIOCGIFADDR, YES), @"an IPv6 socket",
                       ask(six, "lo0", SIOCGIFADDR, YES), @"an IPv6 socket's MTU", ask(six, "lo0", SIOCGIFMTU, NO),
                       @"a pipe", ask(ends[0], "lo0", SIOCGIFADDR, YES), @"nothing",
                       ask(-1, "lo0", SIOCGIFADDR, YES), nil));
    // The name fills its sixteen bytes and has no end.
    struct ifreq q;
    memset(&q, 'x', sizeof q);
    errno = 0;
    const int endless = ioctl(s, SIOCGIFADDR, &q);
    DPReport(c, "net.ifreq.a.name.without.an.end", YES, nil,
             DPJObject(@"returned", DPJInt(endless), @"errno", DPJInt(endless ? errno : 0), nil));
    close(s);
    close(stream);
    close(six);
    close(ends[0]);
    close(ends[1]);
}
