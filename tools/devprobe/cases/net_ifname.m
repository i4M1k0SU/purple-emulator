// The network interfaces by name and by number (device): what if_nametoindex,
// if_indextoname and if_nameindex answer, what getifaddrs lists of each
// interface, and the route table's interface list (CTL_NET, AF_ROUTE,
// NET_RT_IFLIST) and SIOCGIFCONF -- the ways the code of the era that made
// an identifier of the Wi-Fi hardware address found it. Advertising and
// analytics components of the day ask if_nametoindex("en0"), give up when it
// is 0, and otherwise read the address out of the sockaddr_dl that follows
// the route table's first if_msghdr; one that gets nil hands it on until
// the game dies. Which interfaces an iPhone has, and their numbers, are the
// model's and the system's: device.
//
// Nothing of the owner's is said: no hardware address and no IP address.
// A hardware address is said by its length and by which of three it is --
// "02:00:00:00:00:00", the constant iOS 7 and later answer, "zero", or
// "other" -- and the addresses of the other families by their family and
// their number alone. The names of the interfaces (en0, pdp_ip0) are the
// system's and are said as they are.
//
// m32run --netnames (core/host/m32run/probe_netnames.cpp) asks the same
// questions, call for call, through Purple Emulator's bridge, and says its
// answers as these lines; the two lists of names below are to be the same.

#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_types.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/sockio.h>
#include <sys/sysctl.h>
#include <unistd.h>

#import "devprobe.h"

// net/route.h is not in the iOS SDK, and was not in the era's either: the
// code that read the route table spelled these itself.
#ifndef RTM_VERSION
#define RTM_VERSION 5
#endif
#ifndef RTM_NEWADDR
#define RTM_NEWADDR 0xc
#endif
#ifndef RTM_IFINFO
#define RTM_IFINFO 0xe
#endif

// The names asked of if_nametoindex, in order; the last two are no
// interface's -- one that is not there, and the empty string ("empty" in
// the line's name).
static const char *const kInterfaceNames[] = {
    "lo0",    "en0",   "en1",   "en2",  "pdp_ip0", "pdp_ip1", "pdp_ip2", "pdp_ip3", "pdp_ip4",
    "ap1",    "awdl0", "utun0", "gif0", "stf0",    "ipsec0",  "bridge0", "nosuch0", "",
};
// if_indextoname is asked every index from 0 to this.
enum { kLastIndex = 20 };

static NSString *lineName(const char *what, const char *name) {
    return [NSString stringWithFormat:@"net.ifname.%s.%s", what, name[0] ? name : "empty"];
}

// A hardware address by which of three it is, never by its bytes.
static NSString *addressKind(const unsigned char *a, unsigned len) {
    if (!len) return DPJStr(@"none");
    BOOL zero = YES;
    for (unsigned i = 0; i < len; i++) zero = zero && a[i] == 0;
    if (zero) return DPJStr(@"zero");
    static const unsigned char constant[6] = {0x02, 0, 0, 0, 0, 0};
    if (len == 6 && memcmp(a, constant, 6) == 0) return DPJStr(@"02:00:00:00:00:00");
    return DPJStr(@"other");
}

// A sockaddr_dl's header, its name, and its address by its kind.
static NSString *linkJSON(const struct sockaddr_dl *s) {
    char name[IF_NAMESIZE + 1] = {0};
    const unsigned nlen = s->sdl_nlen < IF_NAMESIZE ? s->sdl_nlen : IF_NAMESIZE;
    memcpy(name, s->sdl_data, nlen);
    return DPJObject(@"len", DPJUInt(s->sdl_len), @"family", DPJUInt(s->sdl_family), @"index", DPJUInt(s->sdl_index),
                     @"type", DPJUInt(s->sdl_type), @"nlen", DPJUInt(s->sdl_nlen), @"alen", DPJUInt(s->sdl_alen),
                     @"slen", DPJUInt(s->sdl_slen), @"name", DPJCStr(name),
                     @"address", addressKind((const unsigned char *)LLADDR(s), s->sdl_alen), nil);
}

DP_CASE(net_ifname_index, device) {
    for (size_t i = 0; i < sizeof kInterfaceNames / sizeof kInterfaceNames[0]; i++) {
        const char *name = kInterfaceNames[i];
        errno = 0;
        const unsigned index = if_nametoindex(name);
        const int e = errno;
        DPReport(c, lineName("if_nametoindex", name).UTF8String, index != 0, nil,
                 DPJObject(@"index", DPJUInt(index), @"errno", DPJInt(e), nil));
    }
    for (unsigned index = 0; index <= kLastIndex; index++) {
        DPFence f;
        char *buf = DPFenceArm(&f);
        errno = 0;
        const char *r = if_indextoname(index, buf);
        const int e = errno;
        NSString *said = r == buf ? @"buffer" : r ? @"other" : @"null";
        DPReport(c, [NSString stringWithFormat:@"net.ifname.if_indextoname.%u", index].UTF8String, r != NULL,
                 DPFenceHex(&f, IF_NAMESIZE),
                 DPJObject(@"returned", DPJStr(said), @"name", r == buf ? DPJCStr(buf) : @"null", @"errno", DPJInt(e),
                           nil));
    }
}

DP_CASE(net_ifname_lists, device) {
    // if_nameindex: every interface's number and name, in the order given.
    {
        errno = 0;
        struct if_nameindex *list = if_nameindex();
        const int e = errno;
        NSMutableArray *pairs = [NSMutableArray array];
        for (struct if_nameindex *p = list; p && p->if_index; p++)
            [pairs addObject:DPJArray(@[ DPJUInt(p->if_index), DPJCStr(p->if_name) ])];
        if (list) if_freenameindex(list);
        DPReport(c, "net.ifname.if_nameindex", list != NULL, nil,
                 DPJObject(@"count", DPJUInt(pairs.count), @"list", DPJArray(pairs), @"errno",
                           DPJInt(list ? 0 : e), nil));
    }

    // getifaddrs: the interfaces in the order they first come, and of each
    // how many entries of each family, its flags and its link entry.
    {
        struct ifaddrs *all = NULL;
        errno = 0;
        const int r = getifaddrs(&all);
        const int e = errno;
        NSMutableArray *order = [NSMutableArray array];
        NSUInteger entries = 0;
        for (struct ifaddrs *a = all; a; a = a->ifa_next) {
            entries++;
            NSString *name = a->ifa_name ? @(a->ifa_name) : @"";
            if (![order containsObject:name]) [order addObject:name];
        }
        NSMutableArray *names = [NSMutableArray array];
        for (NSString *n in order) [names addObject:DPJStr(n)];
        DPReport(c, "net.ifname.getifaddrs", r == 0, nil,
                 DPJObject(@"returned", DPJInt(r), @"errno", DPJInt(r ? e : 0), @"entries", DPJUInt(entries),
                           @"order", DPJArray(names), nil));
        for (NSString *n in order) {
            unsigned inet = 0, inet6 = 0, link = 0, other = 0, none = 0, flags = 0;
            BOOL flagged = NO;
            NSString *linkSaid = @"null";
            for (struct ifaddrs *a = all; a; a = a->ifa_next) {
                if (![n isEqualToString:a->ifa_name ? @(a->ifa_name) : @""]) continue;
                if (!flagged) {
                    flags = a->ifa_flags;
                    flagged = YES;
                }
                if (!a->ifa_addr) {
                    none++;
                    continue;
                }
                switch (a->ifa_addr->sa_family) {
                case AF_INET: inet++; break;
                case AF_INET6: inet6++; break;
                case AF_LINK: {
                    if (link++) break;
                    const struct if_data *d = a->ifa_data;
                    linkSaid = DPJObject(
                        @"sockaddr", linkJSON((const struct sockaddr_dl *)a->ifa_addr), @"flags", DPJHex32(a->ifa_flags),
                        @"data", d ? DPJObject(@"type", DPJUInt(d->ifi_type), @"addrlen", DPJUInt(d->ifi_addrlen),
                                               @"hdrlen", DPJUInt(d->ifi_hdrlen), @"mtu", DPJUInt(d->ifi_mtu), nil)
                                   : @"null",
                        nil);
                    break;
                }
                default: other++; break;
                }
            }
            DPReport(c, lineName("getifaddrs", n.UTF8String).UTF8String, YES, nil,
                     DPJObject(@"inet", DPJUInt(inet), @"inet6", DPJUInt(inet6), @"link", DPJUInt(link),
                               @"other", DPJUInt(other), @"noAddress", DPJUInt(none), @"flags", DPJHex32(flags),
                               @"linkEntry", linkSaid, nil));
        }
        if (all) freeifaddrs(all);
    }

    // The route table's interface list, as the code of the era asked it:
    // the number of en0 (0 where there is none, which asks for every
    // interface), the size, then the list; and every interface's, 0.
    // sizeof(struct if_msghdr) is said with it, the width the code steps
    // over to the sockaddr_dl.
    const unsigned en0 = if_nametoindex("en0");
    const unsigned asked[2] = {en0, 0};
    for (int k = 0; k < 2; k++) {
        int mib[6] = {CTL_NET, AF_ROUTE, 0, AF_LINK, NET_RT_IFLIST, (int)asked[k]};
        size_t size = 0;
        errno = 0;
        const int sizeReturned = sysctl(mib, 6, NULL, &size, NULL, 0);
        const int sizeErrno = errno;
        const size_t said = size;
        char *buf = size ? malloc(size) : NULL;
        errno = 0;
        const int returned = buf ? sysctl(mib, 6, buf, &size, NULL, 0) : -1;
        const int e = errno;
        const size_t length = buf && returned == 0 ? size : 0;
        unsigned messages = 0, ifinfo = 0, newaddr = 0, others = 0;
        NSMutableArray *interfaces = [NSMutableArray array];
        for (size_t at = 0; at + sizeof(struct if_msghdr) <= length;) {
            const struct if_msghdr *m = (const struct if_msghdr *)(buf + at);
            if (!m->ifm_msglen) break;
            messages++;
            if (m->ifm_type == RTM_IFINFO) {
                ifinfo++;
                const struct sockaddr_dl *s = (const struct sockaddr_dl *)(m + 1);
                const BOOL whole = at + sizeof *m + 8 <= length;
                [interfaces addObject:DPJObject(@"msglen", DPJUInt(m->ifm_msglen), @"version", DPJUInt(m->ifm_version),
                                                @"addrs", DPJHex32((uint32_t)m->ifm_addrs),
                                                @"flags", DPJHex32((uint32_t)m->ifm_flags),
                                                @"index", DPJUInt(m->ifm_index),
                                                @"sockaddr", whole ? linkJSON(s) : @"null", nil)];
            } else if (m->ifm_type == RTM_NEWADDR) {
                newaddr++;
            } else {
                others++;
            }
            at += m->ifm_msglen;
        }
        free(buf);
        NSString *name = k == 0 ? @"net.ifname.sysctl.NET_RT_IFLIST.en0" : @"net.ifname.sysctl.NET_RT_IFLIST.0";
        DPReport(c, name.UTF8String, returned == 0 && ifinfo > 0, nil,
                 DPJObject(@"index", DPJUInt(asked[k]), @"sizeReturned", DPJInt(sizeReturned),
                           @"sizeErrno", DPJInt(sizeReturned ? sizeErrno : 0), @"sizeSaid", DPJUInt(said),
                           @"returned", DPJInt(returned), @"errno", DPJInt(returned ? e : 0), @"length",
                           DPJUInt(length), @"ifMsghdr", DPJUInt(sizeof(struct if_msghdr)), @"messages",
                           DPJUInt(messages), @"ifinfo", DPJUInt(ifinfo), @"newaddr", DPJUInt(newaddr), @"others",
                           DPJUInt(others), @"interfaces", DPJArray(interfaces), nil));
    }

    // SIOCGIFCONF on a datagram socket: the entries, each by its name, its
    // address's family and length, into room for many and into room for one.
    {
        errno = 0;
        const int s = socket(AF_INET, SOCK_DGRAM, 0);
        const int socketErrno = errno;
        static char room[8192];
        memset(room, 0xA5, sizeof room);
        struct ifconf ifc;
        ifc.ifc_len = (int)sizeof room;
        ifc.ifc_buf = room;
        errno = 0;
        const int returned = s >= 0 ? ioctl(s, SIOCGIFCONF, &ifc) : -1;
        const int e = errno;
        NSMutableArray *entries = [NSMutableArray array];
        const int length = returned == 0 ? ifc.ifc_len : 0;
        // An entry is the name and the address, which is as long as its
        // sa_len says and never shorter than a sockaddr.
        for (int at = 0; at + IFNAMSIZ + 2 <= length;) {
            const struct ifreq *q = (const struct ifreq *)(room + at);
            char name[IFNAMSIZ + 1] = {0};
            memcpy(name, q->ifr_name, IFNAMSIZ);
            const unsigned salen = q->ifr_addr.sa_len;
            [entries addObject:DPJArray(@[ DPJCStr(name), DPJUInt(q->ifr_addr.sa_family), DPJUInt(salen) ])];
            at += IFNAMSIZ + (salen > sizeof(struct sockaddr) ? salen : (unsigned)sizeof(struct sockaddr));
        }
        struct ifconf one;
        static char small[sizeof(struct ifreq)];
        one.ifc_len = (int)sizeof small;
        one.ifc_buf = small;
        errno = 0;
        const int oneReturned = s >= 0 ? ioctl(s, SIOCGIFCONF, &one) : -1;
        const int oneErrno = errno;
        if (s >= 0) close(s);
        DPReport(c, "net.ifname.ioctl.SIOCGIFCONF", returned == 0, nil,
                 DPJObject(@"socket", DPJBool(s >= 0), @"socketErrno", DPJInt(s >= 0 ? 0 : socketErrno),
                           @"returned", DPJInt(returned), @"errno", DPJInt(returned ? e : 0), @"length", DPJInt(length),
                           @"ifreq", DPJUInt(sizeof(struct ifreq)), @"entries", DPJArray(entries),
                           @"roomForOne", DPJObject(@"returned", DPJInt(oneReturned),
                                                    @"errno", DPJInt(oneReturned ? oneErrno : 0),
                                                    @"length", DPJInt(oneReturned == 0 ? one.ifc_len : 0), nil),
                           nil));
    }
}
