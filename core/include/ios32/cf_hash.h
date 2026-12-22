// CoreFoundation's two hashes of plain bytes, CFHashBytes and
// CFStringHashCString, as a 32-bit guest's CoreFoundation answered them.
//
// A guest calls them by name -- they are exported, though only
// CoreFoundation's private headers declare them -- and may keep what they
// answer: a table of its own laid out by the hash, a value written to a file
// and compared with later. So the answer has to be the number a device gave,
// to the bit. CoreFoundation computes both in its CFHashCode, which is the
// guest's 32 bits there and 64 here, and only multiplies, adds and shifts left
// in either; the low 32 bits of this host's answer are the guest's whole one,
// and that is what is computed here, in 32 bits.
//
// The arithmetic is CoreFoundation's, as Apple published it in the open
// source CoreFoundation (CF-Lite and its successors: CFHashBytes in
// CFUtilities.c, CFStringHashCString in CFString.c) under the Apple Public
// Source License 2.0. What is here is written from the algorithm, not taken
// from that text: the ELF hash of the System V ABI, and a polynomial in 257
// over UTF-16 units that CoreFoundation unrolls four at a time (its
// multiplier, 67503105, is 257 to the fourth, modulo 2^32). No line of the
// APSL source is part of this file, so licenses/licenses.toml has no entry for
// it.
//
// m32run --cf-hash asks both of these and the host's own, by dlsym, of the
// same bytes; the suite runs it once for each system encoding this host can be
// given (check_the_cf_hashes_are_corefoundations_own).
#pragma once

#include <CoreFoundation/CoreFoundation.h>

#include <cstddef>
#include <cstdint>

namespace ios32 {

// The ELF hash: the hash moved up four bits and the byte added, and whatever
// reaches the top four bits folded back in four bits up from the bottom and
// cleared.
inline uint32_t cfHashBytes(const uint8_t* bytes, size_t length) {
    uint32_t h = 0;
    for (size_t i = 0; i < length; ++i) {
        h = (h << 4) + bytes[i];
        const uint32_t top = h & 0xF0000000u;
        if (top) h ^= top >> 24;
        h &= ~top;
    }
    return h;
}

// The UTF-16 unit CFStringHashCString counts each byte as, which is the unit
// CoreFoundation's "eight-bit" table gives it. Below 0x80 the byte itself.
// Above, what the process's system encoding makes of it when that encoding is
// one CoreFoundation converts a byte at a time by its own table -- a single
// byte encoding, such as MacRoman -- with U+FFFD for a byte it has nothing
// for; and the byte itself for any other encoding, for which the table is
// never filled. CoreFoundation fills it once, as it starts, and the system
// encoding never changes after that, so it is worked out once here too.
//
// Which single byte encodings CoreFoundation leaves out of its own table is
// its business, and no API says: measured on macOS 26, by giving a process
// each of the encodings CFStringGetListOfAvailableEncodings lists as its
// system encoding in turn, it is the four below. ASCII it fills with U+FFFD
// above 0x7F, where CFStringCreateWithBytes is more lenient and answers the
// byte. Every other answer agreed with the host's hash for every byte.
inline const uint16_t* cfCStringHashUnits() {
    struct Units {
        uint16_t of[256];
    };
    static const Units units = [] {
        Units u{};
        for (int i = 0; i < 256; ++i) u.of[i] = static_cast<uint16_t>(i);
        const CFStringEncoding system = CFStringGetSystemEncoding();
        if (system == kCFStringEncodingASCII) {
            for (int i = 0x80; i < 0x100; ++i) u.of[i] = 0xFFFD;
            return u;
        }
        const bool own_table = CFStringGetMaximumSizeForEncoding(1, system) == 1 &&
                               system != kCFStringEncodingMacThai &&
                               system != kCFStringEncodingMacSymbol &&
                               system != kCFStringEncodingMacDingbats &&
                               system != kCFStringEncodingMacRomanian;
        if (!own_table) return u;
        for (int i = 0x80; i < 0x100; ++i) {
            const UInt8 byte = static_cast<UInt8>(i);
            CFStringRef one = CFStringCreateWithBytes(kCFAllocatorDefault, &byte, 1, system, false);
            u.of[i] = one && CFStringGetLength(one) == 1 ? CFStringGetCharacterAtIndex(one, 0)
                                                         : uint16_t{0xFFFD};
            if (one) CFRelease(one);
        }
        return u;
    }();
    return units.of;
}

// h = h * 257 + unit, from the length, over every byte of a string of up to
// 96 -- or over three runs of 32 of a longer one: its first, the 32 around its
// middle, its last -- and then the result plus itself shifted left by the
// length's low five bits.
inline uint32_t cfStringHashCString(const uint8_t* bytes, size_t length) {
    const uint16_t* unit = cfCStringHashUnits();
    uint32_t h = static_cast<uint32_t>(length);
    auto run = [&](const uint8_t* from, size_t n) {
        for (size_t i = 0; i < n; ++i) h = h * 257u + unit[from[i]];
    };
    if (length <= 96) {
        run(bytes, length);
    } else {
        run(bytes, 32);
        run(bytes + length / 2 - 16, 32);
        run(bytes + length - 32, 32);
    }
    return h + (h << (length & 31));
}

}  // namespace ios32
