#pragma once
// What IOS32_NETBODY=n writes of the data a connection hands the guest: its first n bytes on one line, a byte that
// is not a printable ASCII one as \xNN (a line's end as \n).

#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <string>

namespace ios32 {

inline std::string netBodyLine(const uint8_t* bytes, size_t count) {
    std::string line;
    for (size_t i = 0; i < count; ++i) {
        const uint8_t c = bytes[i];
        if (c == '\n') {
            line += "\\n";
        } else if (c == '\\') {
            line += "\\\\";
        } else if (c >= 0x20 && c < 0x7f) {
            line += static_cast<char>(c);
        } else {
            char hex[5];
            snprintf(hex, sizeof hex, "\\x%02x", c);
            line += hex;
        }
    }
    return line;
}

}  // namespace ios32
