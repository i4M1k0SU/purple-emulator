// The network interfaces a guest is told of: an iPhone 5's, whatever the
// host has.
//
// An iPhone 5 on iOS 9.0.2 answered tools/devprobe's cases/net_ifname.m
// (tests/data/device_net_iphone5_ios9.txt) with nine interfaces, numbered
// one to nine in this order -- lo0, the cellular pdp_ip0 to pdp_ip3, ap1,
// en0 (its Wi-Fi), en1, awdl0 -- and the same nine in a build linked against
// SDK 4.3. A name it does not have, or the empty one, is if_nametoindex's 0
// with ENXIO, and a number it does not have is if_indextoname's NULL with
// ENXIO and the buffer untouched. Each link entry -- getifaddrs's AF_LINK,
// the route table's RTM_IFINFO, SIOCGIFCONF's -- is a sockaddr_dl of twenty
// bytes with the interface's own number and type: IFT_LOOP (24) for lo0,
// IFT_CELLULAR (255) for pdp_ip, IFT_ETHER (6) for the rest, a hardware
// address of six bytes only for those last; and the if_data behind it says
// the same, with lo0's header of four bytes and MTU of 16384, awdl0's 1484.
//
// The host's are another machine's. A Mac numbers its en0 eleven and has a
// dozen a phone has not (utun, bridge0, anpi0, llw0); x86Sim's Linux has no
// en0 at all, and asking it answered if_nametoindex("en0") 0 -- the number
// the advertising and analytics components of the era ask before they make
// an identifier of the Wi-Fi hardware address, and give up with nil on.
// So the names and the numbers are this table's on every host: the Mac,
// an iOS device, the simulator, x86Sim.
//
// What an address is, is the host's: a guest's sockets are the host's, and
// an address it is told is one it can bind to and be found at. Which of the
// nine a host's IPv4 address is listed under is carriers()'s answer:
//
//   - the host's loopback's (IFF_LOOPBACK: lo0 on Darwin, lo on Linux),
//     lo0's;
//   - pdp_ip0 to pdp_ip3's, the host's of those names, which only an iOS
//     device has and which are its cellular data there as on the phone;
//   - en0's, the host's en0's where it has an IPv4 address, and otherwise
//     those of the first interface the host lists that is up and running,
//     neither a loopback nor point to point, and has one: the network of a
//     Mac whose en0 is something else or is not connected, x86Sim's eth0;
//   - and nothing else's. A VPN's tunnel, a virtual machine's bridge, a
//     second network of the host's, are not a phone's interfaces.
//
// An interface that carries an address is up and running: its flags are
// the device's, as it answered them with its Wi-Fi joined and its cellular
// data off, with IFF_UP and IFF_RUNNING added where it carries one; flags of
// a state it was not seen in are not made up. No IPv6 address is listed, as
// none was before the table: an IPv6 address can be made of the hardware
// address (EUI-64), and a link-local one carries the host's interface number
// in its scope. The hardware address is 02:00:00:00:00:00, which every iOS
// since 7 answers in place of the real one -- the device itself answered its
// own to a process of its own, which is not the host's to hand on.
//
// A number the guest hands back to a socket -- IP_BOUND_IF, IPV6_BOUND_IF,
// IP_MULTICAST_IFINDEX, IPV6_MULTICAST_IF, an ipv6_mreq's interface -- is
// this table's and is not the host's: it crosses as the number of the host
// interface that carries the guest's (hostIndexOf), and back the same way
// (guestIndexOf).
//
// Header-only and of the C library's network headers alone, so that
// tests/checks/devprobe_memory.py can compile it beside a driver and give it
// hosts of its own making; what the device answered is held through the
// bridge (m32run --netnames).
#pragma once

#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <sys/socket.h>

#include <algorithm>
#include <cerrno>
#include <array>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

namespace ios32::net {

// The guest's numbers, which are a Darwin kernel's of the time: what a
// guest compiled in, and what it reads back.
constexpr uint8_t kAfInet = 2;
constexpr uint8_t kAfLink = 18;
// <net/if.h>'s flags that decide what is listed, and are the same bits on
// Linux: up, broadcast, loopback, point to point, running.
constexpr uint32_t kIffUp = 0x1;
constexpr uint32_t kIffBroadcast = 0x2;
constexpr uint32_t kIffLoopback = 0x8;
constexpr uint32_t kIffPointToPoint = 0x10;
constexpr uint32_t kIffRunning = 0x40;

struct Interface {
    const char* name;
    uint16_t index;    // if_nametoindex; sdl_index; ifm_index
    uint8_t type;      // sdl_type and ifi_type: IFT_LOOP, IFT_CELLULAR, IFT_ETHER
    uint8_t addrlen;   // sdl_alen and ifi_addrlen: a hardware address, or none
    uint8_t hdrlen;    // ifi_hdrlen
    uint32_t mtu;      // ifi_mtu
    uint32_t flags;    // ifa_flags and ifm_flags, at rest
};

// The device's, in its order, which is its numbers'.
inline constexpr Interface kInterfaces[] = {
    {"lo0", 1, 24, 0, 4, 16384, 0x8049},     // UP LOOPBACK RUNNING MULTICAST
    {"pdp_ip0", 2, 255, 0, 0, 1500, 0x8010}, // POINTOPOINT MULTICAST
    {"pdp_ip1", 3, 255, 0, 0, 1500, 0x8010},
    {"pdp_ip2", 4, 255, 0, 0, 1500, 0x8010},
    {"pdp_ip3", 5, 255, 0, 0, 1500, 0x8010},
    {"ap1", 6, 6, 6, 14, 1500, 0x8802},      // BROADCAST SIMPLEX MULTICAST
    {"en0", 7, 6, 6, 14, 1500, 0x8863},      // UP BROADCAST SMART RUNNING SIMPLEX MULTICAST
    {"en1", 8, 6, 6, 14, 1500, 0x8822},      // BROADCAST SMART SIMPLEX MULTICAST
    {"awdl0", 9, 6, 6, 14, 1484, 0x8843},    // UP BROADCAST RUNNING SIMPLEX MULTICAST
};
inline constexpr uint32_t kInterfaceCount = sizeof kInterfaces / sizeof kInterfaces[0];
inline constexpr uint16_t kLo0 = 1;
inline constexpr uint16_t kEn0 = 7;

inline const Interface* named(const char* name) {
    if (!name) return nullptr;
    for (const Interface& i : kInterfaces)
        if (!strcmp(i.name, name)) return &i;
    return nullptr;
}

inline const Interface* numbered(uint32_t index) {
    for (const Interface& i : kInterfaces)
        if (i.index == index) return &i;
    return nullptr;
}

// An interface's sockaddr_dl: the eight bytes of its header, the name, and
// the hardware address -- 02:00:00:00:00:00, or none -- never shorter than
// the struct's twenty bytes, as the kernel makes it. The whole name: one of
// seven letters is seven bytes, not cut to six.
inline constexpr uint32_t kSockaddrDl = 20;
inline std::vector<uint8_t> linkAddress(const Interface& i) {
    const uint32_t nlen = static_cast<uint32_t>(strlen(i.name));
    const uint32_t len = std::max<uint32_t>(kSockaddrDl, 8 + nlen + i.addrlen);
    std::vector<uint8_t> s(len, 0);
    s[0] = static_cast<uint8_t>(len);
    s[1] = kAfLink;
    s[2] = static_cast<uint8_t>(i.index);
    s[3] = static_cast<uint8_t>(i.index >> 8);
    s[4] = i.type;
    s[5] = static_cast<uint8_t>(nlen);
    s[6] = i.addrlen;
    memcpy(&s[8], i.name, nlen);
    if (i.addrlen) s[8 + nlen] = 0x02;
    return s;
}

// The struct if_data behind a link entry, ninety-six bytes of fixed-width
// fields alike at every width: the interface's type, the length of its
// address and of its header, its MTU. The counters are zero -- the host's
// traffic is not the guest's to read, and a device just started says the
// same.
inline constexpr uint32_t kIfData = 96;
inline std::array<uint8_t, kIfData> linkData(const Interface& i) {
    std::array<uint8_t, kIfData> d{};
    d[0] = i.type;
    d[3] = i.addrlen;
    d[4] = i.hdrlen;
    memcpy(&d[8], &i.mtu, 4);
    return d;
}

// One RTM_IFINFO of the route table's interface list (CTL_NET, AF_ROUTE, 0,
// AF_LINK, NET_RT_IFLIST): the if_msghdr, a hundred and twelve bytes at a
// 32-bit process's width -- its length, RTM_VERSION, RTM_IFINFO, RTA_IFP,
// the flags, the number, then the if_data -- and the sockaddr_dl it points
// at, rounded to four bytes. A hundred and thirty-two for each of the nine.
inline constexpr uint32_t kIfMsghdr = 112;
inline std::vector<uint8_t> ifInfoMessage(const Interface& i, uint32_t flags) {
    const std::vector<uint8_t> dl = linkAddress(i);
    const uint32_t padded = (static_cast<uint32_t>(dl.size()) + 3) & ~3u;
    std::vector<uint8_t> m(kIfMsghdr + padded, 0);
    const uint16_t msglen = static_cast<uint16_t>(m.size());
    memcpy(&m[0], &msglen, 2);
    m[2] = 5;      // RTM_VERSION
    m[3] = 0xe;    // RTM_IFINFO
    const uint32_t addrs = 0x10;  // RTA_IFP
    memcpy(&m[4], &addrs, 4);
    memcpy(&m[8], &flags, 4);
    memcpy(&m[12], &i.index, 2);
    const std::array<uint8_t, kIfData> data = linkData(i);
    memcpy(&m[16], data.data(), kIfData);
    memcpy(&m[kIfMsghdr], dl.data(), dl.size());
    return m;
}

// An IPv4 address of the host's as the guest is given it: the address, its
// mask and the far end -- the broadcast address, or the other end of a
// point-to-point link -- each in network order, as sin_addr holds it.
struct Address {
    uint32_t addr = 0;
    uint32_t mask = 0;
    uint32_t dst = 0;
    bool hasMask = false;
    bool hasDst = false;
};

// A host interface, as far as the guest's are concerned: its name, its flags
// (the first entry's: every entry of an interface has them), the host's
// number for it, and its IPv4 addresses in the order listed.
struct HostInterface {
    std::string name;
    uint32_t flags = 0;
    uint32_t index = 0;
    std::vector<Address> inet;
};

inline bool readInet(const struct sockaddr* sa, uint32_t* out) {
    if (!sa || sa->sa_family != AF_INET) return false;
    *out = reinterpret_cast<const struct sockaddr_in*>(sa)->sin_addr.s_addr;
    return true;
}

// The host's interfaces in the order getifaddrs first names them. The far
// end is the host's own where it has one, and otherwise the one an
// interface marked IFF_BROADCAST has by definition: its address with every
// bit the mask leaves free set -- a guest finding its peers on the local
// network sends there, and hands sin_addr to inet_ntoa without looking.
inline std::vector<HostInterface> hostInterfaces(const struct ifaddrs* list,
                                                 unsigned (*indexOf)(const char*) = nullptr) {
    std::vector<HostInterface> out;
    for (const struct ifaddrs* it = list; it; it = it->ifa_next) {
        if (!it->ifa_name) continue;
        auto at = std::find_if(out.begin(), out.end(),
                               [&](const HostInterface& h) { return h.name == it->ifa_name; });
        if (at == out.end()) {
            HostInterface h;
            h.name = it->ifa_name;
            h.flags = it->ifa_flags;
            h.index = indexOf ? indexOf(it->ifa_name) : 0;
            out.push_back(std::move(h));
            at = out.end() - 1;
        }
        Address a;
        if (!readInet(it->ifa_addr, &a.addr)) continue;
        a.hasMask = readInet(it->ifa_netmask, &a.mask);
        a.hasDst = readInet(it->ifa_dstaddr, &a.dst);
        if (!a.hasDst && (it->ifa_flags & kIffBroadcast) && a.hasMask) {
            a.dst = a.addr | ~a.mask;
            a.hasDst = true;
        }
        at->inet.push_back(a);
    }
    return out;
}

// Which of the guest's interfaces (its number, 0 for none) each host
// interface's IPv4 addresses are listed under: see the head of this file.
inline std::vector<uint16_t> carriers(const std::vector<HostInterface>& host) {
    std::vector<uint16_t> out(host.size(), 0);
    bool en0 = false;
    for (size_t k = 0; k < host.size(); ++k) {
        const HostInterface& h = host[k];
        if (h.flags & kIffLoopback) {
            out[k] = kLo0;
        } else if (h.name.size() == 7 && !h.name.compare(0, 6, "pdp_ip") && h.name[6] >= '0' &&
                   h.name[6] <= '3') {
            out[k] = named(h.name.c_str())->index;
        } else if (h.name == "en0" && !h.inet.empty()) {
            out[k] = kEn0;
            en0 = true;
        }
    }
    if (!en0) {
        for (size_t k = 0; k < host.size(); ++k) {
            const HostInterface& h = host[k];
            if (out[k] || h.inet.empty()) continue;
            if ((h.flags & (kIffUp | kIffRunning)) != (kIffUp | kIffRunning)) continue;
            if (h.flags & (kIffLoopback | kIffPointToPoint)) continue;
            out[k] = kEn0;
            break;
        }
    }
    return out;
}

// The guest's nine as the host's make them: each one's flags and the IPv4
// addresses it carries, in the table's order.
struct Shown {
    uint32_t flags = 0;
    std::vector<Address> inet;
};

inline std::vector<Shown> shown(const std::vector<HostInterface>& host) {
    std::vector<Shown> out(kInterfaceCount);
    const std::vector<uint16_t> by = carriers(host);
    for (size_t k = 0; k < host.size(); ++k) {
        if (!by[k]) continue;
        std::vector<Address>& to = out[by[k] - 1].inet;
        to.insert(to.end(), host[k].inet.begin(), host[k].inet.end());
    }
    for (uint32_t g = 0; g < kInterfaceCount; ++g)
        out[g].flags = kInterfaces[g].flags | (out[g].inet.empty() ? 0 : kIffUp | kIffRunning);
    return out;
}

// What ioctl tells a socket of one interface, asked by its name in a struct
// ifreq: 32 bytes, the name's sixteen and then the answer's, which on both
// sides hold no pointer. The requests are _IOWR('i', n, struct ifreq), by n.
enum class OfOne : uint8_t {
    kFlags = 17,        // SIOCGIFFLAGS
    kMetric = 23,       // SIOCGIFMETRIC
    kAddress = 33,      // SIOCGIFADDR
    kFarEnd = 34,       // SIOCGIFDSTADDR
    kBroadcast = 35,    // SIOCGIFBRDADDR
    kMask = 37,         // SIOCGIFNETMASK
    kMtu = 51,          // SIOCGIFMTU
    kWire = 53,         // SIOCGIFPHYS
};

inline bool asksOfOne(uint32_t request, OfOne* which) {
    if ((request & 0xFFFFFF00u) != 0xC0206900u) return false;
    for (const OfOne one : {OfOne::kFlags, OfOne::kMetric, OfOne::kAddress, OfOne::kFarEnd, OfOne::kBroadcast,
                            OfOne::kMask, OfOne::kMtu, OfOne::kWire}) {
        if ((request & 0xFF) != static_cast<uint8_t>(one)) continue;
        *which = one;
        return true;
    }
    return false;
}

// The answer: how many bytes of the struct's union are written, or errno.
struct Told {
    int error = 0;
    uint32_t written = 0;
    std::array<uint8_t, 16> bytes = {};
};

// As the device answers each (tools/devprobe's cases/net_ifreq.m). A name it
// has not is ENXIO, whatever is asked. An address is asked of an IPv4 socket
// (`inet`) alone, and an interface that carries none has EADDRNOTAVAIL; but
// the far end of a link that is not point to point is EINVAL before that, and
// the broadcast address of an interface that has no broadcast EINVAL after.
// A mask is as the kernel keeps one, its length up to the last byte that is
// not zero: five for 255.0.0.0.
inline Told tellOfOne(OfOne what, const char* name, bool inet, const std::vector<Shown>& all) {
    Told told;
    const auto refuse = [&](int error) {
        told.error = error;
        return told;
    };
    const auto number = [&](uint32_t value, uint32_t bytes) {
        told.written = bytes;
        memcpy(told.bytes.data(), &value, bytes);
        return told;
    };
    const Interface* i = named(name);
    if (!i) return refuse(ENXIO);
    const Shown& now = all[i->index - 1];
    switch (what) {
        case OfOne::kFlags: return number(now.flags, 2);
        case OfOne::kMetric: return number(0, 4);
        case OfOne::kMtu: return number(i->mtu, 4);
        case OfOne::kWire: return number(0, 4);
        default: break;
    }
    if (!inet) return refuse(EOPNOTSUPP);
    if (what == OfOne::kFarEnd && !(now.flags & kIffPointToPoint)) return refuse(EINVAL);
    if (now.inet.empty()) return refuse(EADDRNOTAVAIL);
    if (what == OfOne::kBroadcast && !(now.flags & kIffBroadcast)) return refuse(EINVAL);
    const Address& own = now.inet.front();
    const uint32_t value = what == OfOne::kAddress ? own.addr : what == OfOne::kMask ? own.mask : own.dst;
    told.written = 16;
    told.bytes[0] = 16;
    told.bytes[1] = kAfInet;
    memcpy(&told.bytes[4], &value, 4);
    if (what == OfOne::kMask) {
        uint8_t length = 8;
        while (length > 4 && !told.bytes[length - 1]) --length;
        told.bytes[0] = length > 4 ? length : 0;
    }
    return told;
}

// The host's number for the guest's interface numbered `guest`: the host
// interface that carries its addresses, or failing that the host's of the
// same name -- an iOS device's en1 or awdl0, which carry none -- and 0 where
// the host has neither.
inline uint32_t hostIndexOf(uint32_t guest, const std::vector<HostInterface>& host) {
    const Interface* i = numbered(guest);
    if (!i) return 0;
    const std::vector<uint16_t> by = carriers(host);
    for (size_t k = 0; k < host.size(); ++k)
        if (by[k] == guest && host[k].index) return host[k].index;
    for (const HostInterface& h : host)
        if (h.name == i->name && h.index) return h.index;
    return 0;
}

// ...and the guest's number for the host's: the one hostIndexOf would have
// crossed as it, 0 for one that is none of the guest's.
inline uint32_t guestIndexOf(uint32_t hostIndex, const std::vector<HostInterface>& host) {
    if (!hostIndex) return 0;
    for (const Interface& i : kInterfaces)
        if (hostIndexOf(i.index, host) == hostIndex) return i.index;
    return 0;
}

// The socket options whose value is or holds an interface's number, and
// where in it: at IPPROTO_IP (0), IP_BOUND_IF (25) and IP_MULTICAST_IFINDEX
// (66), and at IPPROTO_IPV6 (41), IPV6_MULTICAST_IF (9) and IPV6_BOUND_IF
// (125), an int; IPV6_JOIN_GROUP (12) and IPV6_LEAVE_GROUP (13), an
// ipv6_mreq, whose interface follows the group's sixteen bytes. -1 for an
// option that holds none. The numbers are a Darwin kernel's, the guest's and
// the host's alike.
inline int indexOffsetOf(int level, int option) {
    if (level == 0 && (option == 25 || option == 66)) return 0;
    if (level == 41 && (option == 9 || option == 125)) return 0;
    if (level == 41 && (option == 12 || option == 13)) return 16;
    return -1;
}

// The host's interfaces as they are now, none where it cannot say; with the
// host's numbers only where `indexOf` is given, which only a socket's
// options need.
inline std::vector<HostInterface> askHost(unsigned (*indexOf)(const char*) = nullptr) {
    struct ifaddrs* list = nullptr;
    if (::getifaddrs(&list) != 0) return {};
    std::vector<HostInterface> host = hostInterfaces(list, indexOf);
    ::freeifaddrs(list);
    return host;
}

}  // namespace ios32::net
