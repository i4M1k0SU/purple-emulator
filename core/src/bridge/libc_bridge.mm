// C library entry points the guest imports from libSystem.
//
// Everything here has to work in guest terms: malloc returns a guest address,
// pointer arguments are guest addresses, and a returned buffer has to be
// reachable by 32-bit guest code. That is why the guest heap exists and why
// none of these can simply forward to the host's libc with the arguments
// untouched.
//
// Floating point follows Apple's armv7 convention of passing values in the
// core registers, which is visible in the guest's own code as the `vmov r0, s0`
// that precedes every call into these functions.
#include <Foundation/Foundation.h>
#include <CoreMedia/CoreMedia.h>
#include <CoreText/CoreText.h>  // which file a face of the system's is in
#include <CoreVideo/CoreVideo.h>
#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonDigest.h>
#include <CommonCrypto/CommonHMAC.h>
#include <CommonCrypto/CommonKeyDerivation.h>
#include <CommonCrypto/CommonSymmetricKeywrap.h>
#include <Security/SecRandom.h>
#include <VideoToolbox/VideoToolbox.h>
#include <JavaScriptCore/JSBase.h>
#include <JavaScriptCore/JSContextRef.h>
#include <JavaScriptCore/JSObjectRef.h>
#include <JavaScriptCore/JSStringRef.h>
#include <JavaScriptCore/JSStringRefCF.h>
#include <JavaScriptCore/JSValueRef.h>

#include <cxxabi.h>
#include <objc/runtime.h>
#include <runetype.h>
#include <zlib.h>

#include <cmath>
#include <complex>
#include <cstdio>
#include <cstdlib>
#include <algorithm>
#include <cerrno>
#include <cctype>
#include <cstring>
#include <deque>
#include <functional>
#include <wctype.h>
#include <map>
#include <tuple>
#include <ctime>
#include <cwctype>
#include <arpa/inet.h>
#include <sys/un.h>
#include <copyfile.h>
#include <removefile.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <notify.h>
#include <grp.h>
#include <iconv.h>
#include <libgen.h>
#include <sys/times.h>
#include <resolv.h>
#include <glob.h>
#include <fnmatch.h>
#include <sys/attr.h>
#include <ifaddrs.h>
#include <mach-o/dyld.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <bzlib.h>
#include <dns_sd.h>
#include <fts.h>
#include <net/if.h>
#include <inttypes.h>
#include <sys/ipc.h>
#include <net/if_dl.h>
#include <net/if_types.h>

// From <net/route.h>, which the iOS SDK does not ship: the question the
// route-table reply answers. What the reply is built of, RTM_VERSION,
// RTM_IFINFO and RTA_IFP, is ios32/guest_network.h's (ifInfoMessage).
#ifndef NET_RT_IFLIST
#define NET_RT_IFLIST 3
#endif
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <pwd.h>
#include <regex.h>
#include <sched.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/resource.h>
#include <sys/select.h>
#include <sys/socket.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <sys/xattr.h>
#include <sys/uio.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <sys/utsname.h>
#include <termios.h>
#include <sqlite3.h>
#include <string_view>
#include <unistd.h>
#include <unordered_map>

#include "ios32/al_engine.h"
#include "ios32/bonjour_types.h"
#include "ios32/system_prompt_hold.h"
#include "ios32/bridge_sym.h"
#include "ios32/fp_mode.h"
#include "ios32/helper_answers.h"
#include "ios32/host_defaults.h"
#include "ios32/framework_object.h"
#include "ios32/gles_bridge.h"
#include "ios32/guest_time_zone.h"
#include "ios32/guest_network.h"
#include "ios32/libc_bridge.h"
#include "ios32/rust/dh.h"
#include "ios32/generated_bridge.h"
#include "ios32/objc_bridge.h"

// The host's own environment vector, for _NSGetEnviron below. Declared rather
// than included: iOS marks both <crt_externs.h>'s _NSGetEnviron and unistd.h's
// `environ` unavailable to an app, and the symbol is in libSystem all the same
// -- which is how every port of a POSIX programme to this platform reaches it.
extern "C" char** environ;

namespace ios32 {

// A path through the guest's home -- the directory of links its
// NSHomeDirectory() names (see setGuestContainer) -- with its `..` and `.`
// taken out as text, the way a device's would have come out.
//
// On a device the bundle was a directory beside Documents, so
// `<bundle>/../Documents` was the app's Documents. Here the bundle is a link
// in that home to wherever the .app really is, and the kernel takes `..` from
// the link's target: the parent of the .app, a directory of other apps,
// where there is no Documents. A guest that opens its save database that way
// throws at launch, and one that keeps its downloadable content there finds
// none.
// Everything in the home is a link or a real directory of the app's own, so
// collapsing the text answers what the device answered. A path that would
// climb out of the home is left as it is. False when there is nothing to fold.
bool foldThroughHome(const std::string& home, const std::string& path, std::string* out) {
    if (home.empty() || path.compare(0, home.size(), home) != 0 ||
        (path.size() > home.size() && path[home.size()] != '/'))
        return false;
    if (path.find("/.", home.size()) == std::string::npos) return false;
    std::vector<std::string> parts;
    bool changed = false;
    size_t at = home.size();
    while (at < path.size()) {
        const size_t next = path.find('/', at + 1);
        const std::string part = path.substr(at + 1, next == std::string::npos
                                                          ? std::string::npos
                                                          : next - at - 1);
        at = next == std::string::npos ? path.size() : next;
        if (part.empty() || part == ".") {
            changed = changed || !part.empty();
            continue;
        }
        if (part == "..") {
            if (parts.empty()) return false;
            parts.pop_back();
            changed = true;
            continue;
        }
        parts.push_back(part);
    }
    if (!changed) return false;
    std::string folded = home;
    for (const std::string& part : parts) folded += "/" + part;
    *out = std::move(folded);
    return true;
}

// The iOS root's half of guestSystemPath; see the header.
static bool systemRootPath(const std::string& path, std::string* out);

namespace {

// A font file of the system's that an app of the iPhone OS 2 and 3 years
// opened by its path, and the face that was in it, by the PostScript names
// today's systems know it under -- the first one this system has.
//
// The files went; most of the faces did not. They are inside collections
// now, under other names and in other directories, and on a simulator on the
// developer's Mac. So the table says which face, Core Text says which file
// has it here, and nothing is said about a name that is not in the table.
//
// The table is the file names the executables of the corpus spell out after
// /System/Library/Fonts/Cache/, and no more than those: the two weights of
// the Japanese face, and the Latin faces a text engine of those years fell
// back on.
struct RetiredFontFile {
    const char* file;
    const char* faces[3];
};
const RetiredFontFile kRetiredFontFiles[] = {
    {"HiraginoKakuGothicProNW3.otf", {"HiraKakuProN-W3", "HiraginoSans-W3", nullptr}},
    {"HiraginoKakuGothicProNW6.otf", {"HiraKakuProN-W6", "HiraginoSans-W6", nullptr}},
    {"Helvetica.ttf", {"Helvetica", nullptr, nullptr}},
    {"HelveticaBold.ttf", {"Helvetica-Bold", nullptr, nullptr}},
    {"HelveticaOblique.ttf", {"Helvetica-Oblique", nullptr, nullptr}},
    {"HelveticaBoldOblique.ttf", {"Helvetica-BoldOblique", nullptr, nullptr}},
    {"Courier.ttf", {"Courier", nullptr, nullptr}},
    {"CourierBold.ttf", {"Courier-Bold", nullptr, nullptr}},
    {"CourierOblique.ttf", {"Courier-Oblique", nullptr, nullptr}},
    {"CourierBoldOblique.ttf", {"Courier-BoldOblique", nullptr, nullptr}},
    {"TimesNewRoman.ttf", {"TimesNewRomanPSMT", nullptr, nullptr}},
    {"TimesNewRomanBold.ttf", {"TimesNewRomanPS-BoldMT", nullptr, nullptr}},
    {"TimesNewRomanItalic.ttf", {"TimesNewRomanPS-ItalicMT", nullptr, nullptr}},
    {"TimesNewRomanBoldItalic.ttf", {"TimesNewRomanPS-BoldItalicMT", nullptr, nullptr}},
    {"Arial.ttf", {"ArialMT", nullptr, nullptr}},
    {"TrebuchetMSBold.ttf", {"TrebuchetMS-Bold", nullptr, nullptr}},
};

uint32_t sfntWord(const uint8_t* p) {
    return static_cast<uint32_t>(p[0]) << 24 | static_cast<uint32_t>(p[1]) << 16 |
           static_cast<uint32_t>(p[2]) << 8 | p[3];
}
uint16_t sfntHalf(const uint8_t* p) { return static_cast<uint16_t>(p[0] << 8 | p[1]); }

// The PostScript name (name ID 6) of the face whose table directory is at
// `face` in the `size` bytes of a font file, or empty.
std::string sfntPostScriptName(const uint8_t* bytes, size_t size, uint32_t face) {
    if (static_cast<uint64_t>(face) + 12 > size) return {};
    const uint16_t tables = sfntHalf(bytes + face + 4);
    if (static_cast<uint64_t>(face) + 12 + 16ull * tables > size) return {};
    for (uint16_t t = 0; t < tables; ++t) {
        const uint8_t* entry = bytes + face + 12 + 16 * t;
        if (memcmp(entry, "name", 4) != 0) continue;
        const uint32_t at = sfntWord(entry + 8), length = sfntWord(entry + 12);
        if (static_cast<uint64_t>(at) + length > size || length < 6) return {};
        const uint8_t* name = bytes + at;
        const uint16_t count = sfntHalf(name + 2), strings = sfntHalf(name + 4);
        if (6 + 12ull * count > length) return {};
        for (uint16_t r = 0; r < count; ++r) {
            const uint8_t* record = name + 6 + 12 * r;
            if (sfntHalf(record + 6) != 6) continue;
            const uint16_t platform = sfntHalf(record), bytes_long = sfntHalf(record + 8),
                           offset = sfntHalf(record + 10);
            if (static_cast<uint32_t>(strings) + offset + bytes_long > length) continue;
            const uint8_t* text = name + strings + offset;
            // Macintosh records are a byte a character; the others are
            // UTF-16, and a PostScript name is ASCII in either.
            std::string said;
            if (platform == 1) {
                said.assign(reinterpret_cast<const char*>(text), bytes_long);
            } else {
                for (uint16_t c = 0; c + 1 < bytes_long; c += 2)
                    said.push_back(text[c] ? '?' : static_cast<char>(text[c + 1]));
            }
            if (!said.empty()) return said;
        }
        return {};
    }
    return {};
}

// The one face at `face` of a collection, written to `to` as a font file of
// its own: its table directory, then its tables one after another. The
// tables are the collection's bytes, so a character has the glyph number it
// has in the collection and every table's checksum still holds.
bool writeOneFace(const uint8_t* bytes, size_t size, uint32_t face, const std::string& to) {
    if (static_cast<uint64_t>(face) + 12 > size) return false;
    const uint16_t tables = sfntHalf(bytes + face + 4);
    const size_t head = 12 + 16 * static_cast<size_t>(tables);
    if (tables == 0 || tables > 256 || static_cast<uint64_t>(face) + head > size) return false;
    std::vector<uint8_t> directory(bytes + face, bytes + face + head);
    uint64_t at = head;
    for (uint16_t t = 0; t < tables; ++t) {
        uint8_t* entry = directory.data() + 12 + 16 * t;
        const uint32_t from = sfntWord(entry + 8), length = sfntWord(entry + 12);
        if (static_cast<uint64_t>(from) + length > size || at > UINT32_MAX) return false;
        entry[8] = static_cast<uint8_t>(at >> 24);
        entry[9] = static_cast<uint8_t>(at >> 16);
        entry[10] = static_cast<uint8_t>(at >> 8);
        entry[11] = static_cast<uint8_t>(at);
        at += (static_cast<uint64_t>(length) + 3) & ~3ull;
    }
    // Under another name until it is whole: a reader never sees half of one,
    // and two processes writing the same face each put a whole one there.
    const std::string part = to + "." + std::to_string(::getpid()) + ".part";
    FILE* fp = ::fopen(part.c_str(), "wb");
    if (!fp) return false;
    bool ok = ::fwrite(directory.data(), 1, head, fp) == head;
    static const uint8_t kPad[4] = {0, 0, 0, 0};
    for (uint16_t t = 0; ok && t < tables; ++t) {
        const uint8_t* entry = bytes + face + 12 + 16 * t;
        const uint32_t from = sfntWord(entry + 8), length = sfntWord(entry + 12);
        const size_t pad = (4 - (length & 3)) & 3;
        ok = ::fwrite(bytes + from, 1, length, fp) == length &&
             ::fwrite(kPad, 1, pad, fp) == pad;
    }
    ok = (::fclose(fp) == 0) && ok;
    if (ok) ok = ::rename(part.c_str(), to.c_str()) == 0;
    if (!ok) ::unlink(part.c_str());
    return ok;
}

// A directory of this process's own for the faces written out of collections:
// the container's Library/Caches, which the guest's home does not lead to and
// the system may empty, since what is in it is made again when it is asked
// for. The macOS harness has no container and uses its temporary directory.
std::string retiredFontDirectory() {
    @autoreleasepool {
#if TARGET_OS_IPHONE
        NSString* base = NSSearchPathForDirectoriesInDomains(NSCachesDirectory,
                                                             NSUserDomainMask, YES).firstObject;
#else
        NSString* base = NSTemporaryDirectory();
#endif
        if (!base.length) return {};
        NSString* dir = [base stringByAppendingPathComponent:@"ios32-fonts"];
        if (![NSFileManager.defaultManager createDirectoryAtPath:dir
                                     withIntermediateDirectories:YES
                                                      attributes:nil
                                                           error:nil])
            return {};
        return dir.fileSystemRepresentation;
    }
}

// The file the system keeps the face of this PostScript name in, or empty
// where it has no such face. The match is on the name and nothing else: Core
// Text asked for a font by a name it does not know answers with another one.
std::string systemFileOfFace(const char* postscript) {
    std::string path;
    CFStringRef name = CFStringCreateWithCString(nullptr, postscript, kCFStringEncodingUTF8);
    CTFontDescriptorRef asked = CTFontDescriptorCreateWithNameAndSize(name, 0);
    const void* must[] = {kCTFontNameAttribute};
    CFSetRef mandatory = CFSetCreate(nullptr, must, 1, &kCFTypeSetCallBacks);
    CTFontDescriptorRef found = CTFontDescriptorCreateMatchingFontDescriptor(asked, mandatory);
    if (found) {
        auto url = static_cast<CFURLRef>(CTFontDescriptorCopyAttribute(found, kCTFontURLAttribute));
        UInt8 buf[PATH_MAX];
        if (url && CFGetTypeID(url) == CFURLGetTypeID() &&
            CFURLGetFileSystemRepresentation(url, true, buf, sizeof buf))
            path = reinterpret_cast<const char*>(buf);
        if (url) CFRelease(url);
        CFRelease(found);
    }
    CFRelease(mandatory);
    CFRelease(asked);
    CFRelease(name);
    return path;
}

// A file that holds the face `postscript` of the system's file `file` as its
// first face, which is the one a reader given a path and nothing else takes:
// CGFontCreateWithDataProvider reads the first face of a collection, and so
// does a FreeType asked for face 0. `file` itself where the face is first or
// alone in it; otherwise the face written out on its own, once, and found
// again for as long as the system's file is the one it was written from.
std::string fileWithFaceFirst(const std::string& file, const char* postscript) {
    @autoreleasepool {
        NSData* data = [NSData dataWithContentsOfFile:@(file.c_str())
                                              options:NSDataReadingMappedIfSafe
                                                error:nil];
        const auto* bytes = static_cast<const uint8_t*>(data.bytes);
        const size_t size = data.length;
        if (size < 12) return {};
        if (memcmp(bytes, "ttcf", 4) != 0) return file;
        const uint32_t faces = sfntWord(bytes + 8);
        if (faces == 0 || 12 + 4ull * faces > size) return {};
        uint32_t index = UINT32_MAX;
        for (uint32_t i = 0; i < faces && index == UINT32_MAX; ++i)
            if (sfntPostScriptName(bytes, size, sfntWord(bytes + 12 + 4 * i)) == postscript)
                index = i;
        if (index == UINT32_MAX) return {};
        if (index == 0) return file;
        const uint32_t face = sfntWord(bytes + 12 + 4 * index);
        if (static_cast<uint64_t>(face) + 4 > size) return {};
        struct stat st {};
        const std::string dir = retiredFontDirectory();
        if (dir.empty() || ::stat(file.c_str(), &st) != 0) return {};
        const std::string to =
            dir + "/" + postscript + "-" + std::to_string(static_cast<long long>(st.st_size)) +
            "-" + std::to_string(static_cast<long long>(st.st_mtime)) +
            (memcmp(bytes + face, "OTTO", 4) == 0 ? ".otf" : ".ttf");
        if (::access(to.c_str(), R_OK) == 0) return to;
        return writeOneFace(bytes, size, face, to) ? to : std::string();
    }
}

// The retired font file's half of guestSystemPath; see the header. True, and
// the path of a file with today's copy of the face in `out`, for a path under
// /System/Library/Fonts whose file name is in the table above and which the
// system does not have.
bool retiredSystemFontFile(const std::string& path, std::string* out) {
    static const char kFonts[] = "/System/Library/Fonts/";
    if (path.compare(0, sizeof kFonts - 1, kFonts) != 0) return false;
    // IOS32_RETIRED_FONT_FILES=0 leaves such a path as it was asked, missing.
    static const bool on = [] {
        const char* v = getenv("IOS32_RETIRED_FONT_FILES");
        return !(v && strcmp(v, "0") == 0);
    }();
    if (!on || path.find("/../") != std::string::npos) return false;
    const std::string file = path.substr(path.find_last_of('/') + 1);
    const RetiredFontFile* era = nullptr;
    for (const RetiredFontFile& e : kRetiredFontFiles)
        if (file == e.file) era = &e;
    if (!era) return false;
    // A file that is there is the system's own answer, asked where every
    // other question about the system is.
    std::string there = path;
    systemRootPath(path, &there);
    if (::access(there.c_str(), F_OK) == 0) return false;

    static std::mutex mutex;
    static std::map<std::string, std::string> answered;
    std::lock_guard<std::mutex> held(mutex);
    auto known = answered.find(file);
    if (known != answered.end() &&
        (known->second.empty() || ::access(known->second.c_str(), R_OK) == 0)) {
        if (known->second.empty()) return false;
        *out = known->second;
        return true;
    }
    std::string answer;
    const char* face = nullptr;
    for (const char* candidate : era->faces) {
        if (!candidate || !answer.empty()) break;
        const std::string in = systemFileOfFace(candidate);
        if (in.empty()) continue;
        answer = fileWithFaceFirst(in, candidate);
        face = candidate;
    }
    if (answer.empty())
        NSLog(@"ios32: font file %s is no longer on the system, and the system has no "
              @"face to answer for it", path.c_str());
    else
        NSLog(@"ios32: font file %s is no longer on the system; %s answers for it, in %s",
              path.c_str(), face, answer.c_str());
    answered[file] = answer;
    if (answer.empty()) return false;
    *out = answer;
    return true;
}

}  // namespace

namespace {
std::mutex g_device_media_mutex;
// This guest's /var/mobile/Media, and whether it has been made yet.
std::string g_device_media;
bool g_device_media_made = false;
}  // namespace

// See the header.
void setGuestDeviceMediaDirectory(const std::string& dir) {
    std::lock_guard<std::mutex> held(g_device_media_mutex);
    g_device_media = dir;
    g_device_media_made = false;
}

// See the header.
bool guestDeviceMediaPath(const std::string& path, std::string* out) {
    static const char kMedia[] = "/var/mobile/Media";
    constexpr size_t kMediaLength = sizeof kMedia - 1;
    // Nearly every path is turned away by its second character.
    if (path.size() < kMediaLength || path[0] != '/' || (path[1] != 'v' && path[1] != 'p'))
        return false;
    const size_t lead = path.compare(0, 9, "/private/") == 0 ? 8 : 0;
    if (path.compare(lead, kMediaLength, kMedia) != 0) return false;
    const size_t rest = lead + kMediaLength;
    if (rest < path.size() && path[rest] != '/') return false;
    // Not out of Media again: /var/mobile/Media/../Library is /var/mobile's.
    for (size_t at = path.find("/..", rest); at != std::string::npos;
         at = path.find("/..", at + 1))
        if (at + 3 == path.size() || path[at + 3] == '/') return false;
    // The one place the switch is read.
    static const bool on = [] {
        const char* v = getenv("IOS32_DEVICE_MEDIA");
        return !(v && v[0] == '0' && !v[1]);
    }();
    if (!on) return false;
    std::lock_guard<std::mutex> held(g_device_media_mutex);
    if (g_device_media.empty()) return false;
    if (!g_device_media_made) {
        g_device_media_made = true;
        // With DCIM in it, as every device had: an app makes its own
        // directory under DCIM one level at a time and never DCIM itself.
        NSError* err = nil;
        if (![NSFileManager.defaultManager
                      createDirectoryAtPath:@((g_device_media + "/DCIM").c_str())
                withIntermediateDirectories:YES
                                 attributes:nil
                                      error:&err])
            NSLog(@"ios32: could not make %s/DCIM (%@)", g_device_media.c_str(),
                  err.localizedDescription);
        NSLog(@"ios32: the guest names %s; the device's media directory is its own %s",
              path.c_str(), g_device_media.c_str());
    }
    *out = g_device_media + path.substr(rest);
    return true;
}

namespace {

struct GuestHomeLinks {
    std::string home;
    std::vector<std::pair<std::string, std::string>> links;
};
std::mutex g_home_links_mutex;
std::shared_ptr<const GuestHomeLinks> g_home_links;

// Whether the `..` of `path`, from `at` on, go above where it is at `at`.
bool climbsOut(const std::string& path, size_t at) {
    int depth = 0;
    while (at < path.size()) {
        const size_t slash = std::min(path.find('/', at), path.size());
        const size_t n = slash - at;
        if (n == 2 && path.compare(at, 2, "..") == 0) {
            if (--depth < 0) return true;
        } else if (n && !(n == 1 && path[at] == '.')) {
            ++depth;
        }
        at = slash + 1;
    }
    return false;
}

// `path`, relative or by a link's target, as the home has it, when its `..`
// take it out of the link it starts in. See guestHomeFoldedPath's declaration.
bool foldOutOfALink(const std::string& path, std::string* out) {
    if (path.find("..") == std::string::npos) return false;
    std::shared_ptr<const GuestHomeLinks> now;
    {
        std::lock_guard<std::mutex> held(g_home_links_mutex);
        now = g_home_links;
    }
    if (!now) return false;
    std::string full = path;
    if (path[0] != '/') {
        char cwd[PATH_MAX];
        if (!::getcwd(cwd, sizeof cwd)) return false;
        full = std::string(cwd) + "/" + path;
    }
    // A target is as realpath says it, and a path may leave its /private out.
    static const std::string kPrivate = "/private";
    if (full.compare(0, 5, "/var/") == 0 || full.compare(0, 5, "/tmp/") == 0)
        full = kPrivate + full;
    for (const auto& [target, link] : now->links) {
        if (full.compare(0, target.size(), target) != 0 ||
            (full.size() > target.size() && full[target.size()] != '/'))
            continue;
        // One that stays inside is the kernel's, which asks that what is
        // climbed out of be there. The home is no link of its own.
        if (link != now->home && !climbsOut(full, target.size())) return false;
        return foldThroughHome(now->home, link + full.substr(target.size()), out);
    }
    // By the home's own name, where that is not the launcher's link directory:
    // the harness's home, and an app's of its own.
    return foldThroughHome(now->home, path, out);
}

}  // namespace

// See the header.
void setGuestHomeLinks(const std::string& home,
                       const std::vector<std::pair<std::string, std::string>>& links) {
    auto made = home.empty() ? nullptr
                             : std::make_shared<const GuestHomeLinks>(GuestHomeLinks{home, links});
    std::lock_guard<std::mutex> held(g_home_links_mutex);
    g_home_links = std::move(made);
}

// See the header.
bool guestHomeFoldedPath(const std::string& path, std::string* out) {
    // The device's media directory is this guest's own; see the header.
    if (guestDeviceMediaPath(path, out)) return true;
    static const std::string home = [] {
        const std::string links = guestLinkDirectory();
        return links.empty() ? std::string() : links + "/h";
    }();
    return foldThroughHome(home, path, out) || foldOutOfALink(path, out);
}

// See the header for why this exists and what it is authoritative about.
bool guestSystemPath(const std::string& path, std::string* out) {
    if (retiredSystemFontFile(path, out)) return true;
    // The device's media directory: the guest's own, and nothing of the
    // system's root.
    if (guestDeviceMediaPath(path, out)) return true;
    std::string folded;
    if (!guestHomeFoldedPath(path, &folded)) return systemRootPath(path, out);
    if (!systemRootPath(folded, out)) *out = folded;
    static std::atomic<int> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 8)
        NSLog(@"ios32: %s is %s, read through the guest's home as a device's "
              @"would have been", path.c_str(), folded.c_str());
    return true;
}

// See the header.
bool deviceDataDirectory(const std::string& path, std::string* out) {
    if (path.size() < 4 || path[0] != '/') return false;
    std::string name = path;
    while (name.size() > 1 && name.back() == '/') name.pop_back();
    if (name.compare(0, 9, "/private/") == 0) name.erase(0, 8);
    static const char* const kKnown[] = {
        "/var", "/var/mobile", "/var/mobile/Media", "/var/mobile/Library",
        "/var/mobile/Applications",
    };
    bool known = false;
    for (const char* k : kKnown) known = known || name == k;
    if (!known) return false;
    // Only where the host has nothing to ask: what it would have been asked
    // about, by the name it would have been asked under.
    std::string sys;
    struct stat st;
    if (::stat((guestSystemPath(path, &sys) ? sys : path).c_str(), &st) == 0) return false;
    static const std::string home = [] {
        NSString* h = NSHomeDirectory();
        return std::string(h.length ? h.fileSystemRepresentation : "");
    }();
    if (home.empty()) return false;
    static std::atomic<int> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 4)
        NSLog(@"ios32: %s is not on this host; what is asked about its file system is "
              @"answered for the home's, as a device answered for its data partition",
              path.c_str());
    *out = home;
    return true;
}

// See the header.
void* guestSystemFileURL(const void* url) {
    auto asked = static_cast<CFURLRef>(url);
    if (!asked || CFGetTypeID(asked) != CFURLGetTypeID()) return nullptr;
    CFStringRef scheme = CFURLCopyScheme(asked);
    const bool file = scheme && CFStringCompare(scheme, CFSTR("file"),
                                                kCFCompareCaseInsensitive) == kCFCompareEqualTo;
    if (scheme) CFRelease(scheme);
    UInt8 path[PATH_MAX];
    std::string sys;
    if (!file || !CFURLGetFileSystemRepresentation(asked, true, path, sizeof path) ||
        !guestSystemPath(reinterpret_cast<const char*>(path), &sys))
        return nullptr;
    return (void*)CFURLCreateFromFileSystemRepresentation(
        nullptr, reinterpret_cast<const UInt8*>(sys.data()), static_cast<CFIndex>(sys.size()),
        false);
}

static bool systemRootPath(const std::string& path, std::string* out) {
    // Read once: one process runs many guests and the harness does not change
    // under them. Empty on a device, which is the whole of the check there.
    static const std::string root = [] {
        // IOS32_SYSROOT=0 puts the harness's own root back, which is the only
        // way to see what this changes: the symptom it exists for is an app
        // *not* saying something, and an absence is not evidence until the
        // other arm has been run.
        const char* off = getenv("IOS32_SYSROOT");
        if (off && strcmp(off, "0") == 0) return std::string();
        const char* v = getenv("IPHONE_SIMULATOR_ROOT");
        return (v && *v) ? std::string(v) : std::string();
    }();
    if (root.empty() || path.size() < 2 || path[0] != '/') return false;
    // Already answered from there, or handed out by this side from under it.
    if (path.compare(0, root.size(), root) == 0) return false;
    // Nor the way to where this process lives. On the simulator the app's own
    // container is on the Mac, under /Users, and a guest that makes its data
    // directory one component at a time asks about /Users first. Answered from
    // the iOS root, /Users is not there, the mkdir under it fails, and the
    // guest's own assertion ends the launch. A path on the way to the home
    // directory or the bundle, or under either, is the process's own and keeps
    // its real answer.
    //
    // And so is the way to the links the guest is actually handed, which are
    // not under either: they moved to /var/tmp/i32-xxxx, a directory of the
    // container's own (see guestLinkDirectory). The system volume carries no
    // /tmp -- they were under /tmp first -- so `/tmp` itself was answered from
    // it and came back missing, and
    // a guest that walks its own path from the top went wrong at the first
    // step. A guest that makes its directories a prefix at a time, told /tmp is
    // not there, tries to make it, fails, and logs the failure -- and when its
    // logger makes its own directory the same way, that fails and is logged
    // too, until the recursion has run its stack down through every call slice
    // beneath it.
    static const std::vector<std::string> own = [] {
        std::vector<std::string> v;
        for (NSString* p in @[ NSHomeDirectory() ?: @"",
                               NSBundle.mainBundle.bundlePath ?: @"" ]) {
            if (p.length) v.emplace_back(p.UTF8String);
        }
        if (std::string links = guestLinkDirectory(); !links.empty())
            v.push_back(std::move(links));
        return v;
    }();
    for (const std::string& o : own) {
        // An ancestor of it, itself, or inside it.
        const bool ancestor = o.size() > path.size() && o.compare(0, path.size(), path) == 0 &&
                              o[path.size()] == '/';
        const bool inside = path.compare(0, o.size(), o) == 0 &&
                            (path.size() == o.size() || path[o.size()] == '/');
        if (ancestor || inside) return false;
    }
    // The time zone database, where the system volume says nothing of it.
    // Every device has /usr/share/zoneinfo: a directory of TZif files and a
    // +VERSION, which a runtime that keeps its own time zone code lists and
    // reads file by file. The root may model /usr/share and have no zoneinfo
    // a path can be followed into -- the database is the host's to supply,
    // and a simulator process reads the Mac's. By the rule below the
    // directory itself was then a path /usr/share does not have, while every
    // file in it, whose own directory the root does not model, was the
    // host's: a guest opened +VERSION, could not list the directory it was
    // in, and read the null listing. So where the root has no such directory
    // the whole tree is left to the host, the directory with its files; a
    // root that has one answers for all of it, by the rule below.
    // IOS32_TZ_HOST=0 leaves the directory to the root again.
    static const char kZoneinfo[] = "/usr/share/zoneinfo";
    if (path.compare(0, sizeof kZoneinfo - 1, kZoneinfo) == 0 &&
        (path.size() == sizeof kZoneinfo - 1 || path[sizeof kZoneinfo - 1] == '/')) {
        static const bool hosts = [] {
            const char* v = getenv("IOS32_TZ_HOST");
            return !(v && strcmp(v, "0") == 0);
        }();
        struct stat tz;
        if (hosts && (::stat((root + kZoneinfo).c_str(), &tz) != 0 || !S_ISDIR(tz.st_mode))) {
            static std::atomic<int> told{0};
            if (told.fetch_add(1, std::memory_order_relaxed) < 1)
                NSLog(@"ios32: the simulator's iOS root has no /usr/share/zoneinfo; the time "
                      @"zone database is the host's, as a device had one of its own (%s)",
                      path.c_str());
            return false;
        }
    }
    // The directory the question is about, which is what says whether the
    // system volume has an opinion at all. `/usr/sbin/sshd` asks about
    // `/usr/sbin`, which it models with twelve entries and no sshd; a path
    // under `/dev` or `/tmp` asks about a directory it does not carry, and
    // gets no answer from here.
    const size_t slash = path.find_last_of('/');
    const std::string dir = slash == 0 ? std::string("/") : path.substr(0, slash);
    struct stat st;
    if (::stat((root + dir).c_str(), &st) != 0 || !S_ISDIR(st.st_mode))
        return false;
    *out = root + path;
    // Said for the first few, because this changes the answer to a question
    // the guest asked and a run where it mattered should be able to show it.
    static std::atomic<int> said{0};
    if (said.fetch_add(1, std::memory_order_relaxed) < 20) {
        NSLog(@"ios32: system path %s answered from the simulator's iOS root",
              path.c_str());
    }
    return true;
}

// See the header.
std::string eraUIKitSoundFile(const std::string& name, const std::string& type) {
    // The names the executables of the corpus ask UIKit's bundle for, and no
    // more than those.
    static const struct {
        const char* name;
        const char* type;
        const char* today;
    } kSounds[] = {
        {"Tock", "aiff", "Tock.caf"},
    };
    // "Tock" and "aiff", or "Tock.aiff" and no type: NSBundle took both.
    std::string base = name, ext = type;
    if (ext.empty()) {
        const size_t dot = base.find_last_of('.');
        if (dot != std::string::npos && dot > 0) {
            ext = base.substr(dot + 1);
            base.erase(dot);
        }
    }
    for (const auto& e : kSounds) {
        if (base != e.name || ext != e.type) continue;
        const std::string asked = std::string("/System/Library/Audio/UISounds/") + e.today;
        // Where every other question about the system is asked: under the
        // simulator's iOS root there, and as it stands on a device.
        std::string there = asked;
        systemRootPath(asked, &there);
        return ::access(there.c_str(), R_OK) == 0 ? there : std::string();
    }
    return {};
}

#include "libc_bridge/state.mm"

#include "libc_bridge/string_jmpbuf_eh.mm"

#include "libc_bridge/personality_format_scan.mm"

#include "libc_bridge/heap_mmap.mm"

#include "libc_bridge/guest_time.mm"

#include "libc_bridge/own_libraries.mm"

#include "libc_bridge/helpers_rtti_unwind.mm"

#include "libc_bridge/sqlite_callbacks.mm"

#include "libc_bridge/iostream_tables.mm"

#include "libc_bridge/libcxx_streams_1.mm"
#include "libc_bridge/libcxx_streams_2.mm"

#include "libc_bridge/wide_iostream_1.mm"

#include "libc_bridge/wide_iostream_2.mm"

#include "libc_bridge/entry_table.mm"

#include "libc_bridge/standard_streams_tls.mm"
#include "libc_bridge/held_exceptions.mm"

bool LibcBridge::call(const std::string& sym_name, Interpreter& interpreter,
                      ObjCBridge& objc, std::string* err, uint16_t entry) {
    // A caller with nowhere to keep the answer -- the harness probes, anything
    // that reaches libc without an import index -- looks it up here. A trap
    // never does: ObjCBridge::classifyImports did it once at load.
    if (entry == kEntryLookUp) entry = entrySection(sym_name);
    // An import the library answers, by its one body: libm, OSAtomic, the C
    // strings that write, the rest of libgcc, std::string::compare, the time
    // of day. What reaches here of one is what the interpreter's loop left the
    // bridge -- an interpreter's first trap, every kFastTrapRun-th, one the
    // loop declined -- and what compiled code and the probes ask by name.
    // See rust/crates/ios32-interpreter/src/imports.rs.
    if (entry == kEntryRust) {
        char why[192] = "";
        if (ios32_import_answer(sym_name.c_str(), interpreter.sharedState(), why, sizeof why)) return true;
        if (err) *err = why;
        return false;
    }
    if (entry >= kEntryXml) return xml().call(entry - kEntryXml, interpreter, objc, err);
    // Shadowing the parameter, so that the several hundred `sym == "..."`
    // below become integer compares without one of them being rewritten. See
    // bridge_sym.h: this chain is where a third of an interpreted app's time
    // was going.
    const Sym sym(sym_name);
    // Whichever of the unwinder shims below this call turns out to be, the
    // thread-local record it reads has to belong to this session. One compare.
    freshUnwind();
    CpuState& cpu = interpreter.cpu();
    GuestMemory& memory = *heap_.memory();
    Args a(cpu, memory);
    // Whoever called into libc, for the heap watch. Set once for the whole
    // call: every allocation this shim makes happens below here, and pinning it
    // at each call site instead means getting it wrong at the one site that
    // logs after the fact rather than before. Only when the watch is armed --
    // see GuestHeap::watch_lr, which is thread_local and so not free to write.
    if (GuestHeap::watching()) {
        GuestHeap::watch_lr = cpu.lr() & ~1u;
        uint32_t fp = cpu.r[7];
        for (uint32_t& up : GuestHeap::watch_up) {
            up = 0;
            if (!fp || (fp & 3) || memory.regionEnd(fp) < static_cast<uint64_t>(fp) + 8) continue;
            up = memory.read<uint32_t>(fp + 4) & ~1u;
            fp = memory.read<uint32_t>(fp);
        }
    }

    // A guest length must never be able to reach past the end of the guest
    // window. Without this, a bogus size from the guest turns a memcpy into a
    // write into the host heap, which surfaces much later as an unrelated
    // malloc abort -- exactly how this was found.
    bool overflow = false;
    // The offending address and length are the whole diagnosis: a null base
    // means an allocation the guest never checked, a wild one means a pointer
    // the emulator got wrong.
    uint32_t bad_addr = 0;
    uint64_t bad_len = 0;
    // Staying inside the 4 GiB window is not enough: bridge code runs with the
    // guest fault handler disarmed, so an in-window address whose pages were
    // never mapped kills the host outright rather than raising a guest fault.
    // The whole span has to be mapped before it is touched.
    auto range = [&](uint32_t g, uint64_t len) -> uint8_t* {
        if (len == 0) return memory.host(g);
        if (static_cast<uint64_t>(g) + len > GuestMemory::kAddressSpace ||
            memory.regionEnd(g) < static_cast<uint64_t>(g) + len) {
            overflow = true;
            bad_addr = g;
            bad_len = len;
            // Deliberately not a usable pointer. Returning the window base
            // instead would turn a rejected range into a write starting at
            // guest address 0 -- which is how a failed calloc came to zero the
            // image's own symbol pointers and send the guest branching to null.
            return nullptr;
        }
        return memory.host(g);
    };
    auto host = [&](uint32_t g) { return memory.host(g); };
    // The memory watch checks the guest's stores and memory.write, and a bulk
    // copy or fill made here through a host pointer is neither. TiCore's
    // bytecode lives in FastMalloc spans that only memcpy ever fills, and a
    // watch over one said nobody had written it.
    auto wrote = [&](uint32_t d, uint32_t n, const char* what) {
        if (__builtin_expect(detail::g_mwatch_hi != 0, 0))
            detail::reportBulkWrite(d, n, what, cpu.lr());
    };
    // IOS32_HEAPWATCH=lo:hi names every allocation, free and realloc that
    // touches a range of guest addresses, with the guest return address that
    // asked for it. A memory watch says what was written to an address; this
    // says who owned it at the time, which is the question when the same bytes
    // end up with two owners. Getting the pointer is not enough on its own --
    // it has to be paired with the caller, because the whole failure is one
    // piece of code freeing what another is still holding.
    //
    // The range itself is parsed by GuestHeap, which is what does the
    // reporting; all this side owes it is the caller. (A copy of the range used
    // to be parsed here too, into two statics nothing read -- dead, and a racy
    // write on a path malloc now reaches without any lock.)
    //
    // Called *before* the heap operation, never after. It used to run after
    // the allocating ones, so the address the heap recorded for a new block
    // was the caller of the previous malloc -- a diagnostic that names the
    // wrong line is worse than one that says nothing, and this one had been
    // quietly naming the wrong line for every alloc it ever reported.
    auto asking = [&] {
        if (GuestHeap::watching()) GuestHeap::watch_lr = cpu.lr() & ~1u;
    };
    auto cstr = [&](uint32_t g) { return reinterpret_cast<char*>(memory.host(g)); };
    // A guest string pointer is untrusted. Reading one without a bound walks
    // to the first zero byte anywhere in the 4 GiB window, which lands in
    // unmapped memory and takes the process with it -- the guest only has to
    // hand over one uninitialised pointer.
    // The last string this call read out of the guest, kept only while
    // IOS32_ERRNOWATCH is on. For open, stat, access, opendir, readlink and
    // sysctlbyname -- which is most of what ever fails here -- it is the path
    // or the name, and a refusal without it is half a fact: "sysctl -> No such
    // file or directory" names no sysctl. A call that reads several strings
    // shows the last, which is said in the line rather than guessed at.
    std::string last_string_read;
    // How far a guest string is read. The end of its region is the real bound
    // -- that is what keeps an unterminated pointer from walking off into
    // unmapped memory -- and this is only a backstop for a copy, sized to no
    // string an app means. It was 4096, which is a path's length and nothing
    // else's: every strstr, strchr, strcpy, strcat, strdup and strcmp here
    // stopped reading a guest string at its four thousandth byte. A guest that
    // resolves the #include lines of its shaders by strstr over the source it
    // is building lost every include past 4 KB -- the vertex shader went to the
    // driver without its varyings and every program it built failed to
    // link. strlen, written separately, never had the cap, which is how the two
    // disagreed.
    constexpr uint64_t kGuestStringCap = 16u << 20;
    auto gstr = [&](uint32_t g) -> std::string {
        if (!g) return {};
        uint32_t end = memory.regionEnd(g);
        if (end <= g) return {};  // not mapped at all
        uint64_t cap = end - g;
        if (cap > kGuestStringCap) cap = kGuestStringCap;
        const char* p = cstr(g);
        size_t n = strnlen(p, (size_t)cap);
        std::string got(p, n);
        if (__builtin_expect(errnoWatchOn(), 0)) last_string_read = got;
        return got;
    };
    // The same bound without the copy. gstr's string exists only to guarantee a
    // terminator, and the guest's bytes usually carry one already -- a zero
    // inside the bound makes them a C string where they lie, which the host's
    // own libc can read in place. `hold` takes the copy for the ones that do
    // not: a run to the end of a region, or past the cap. Either way data() is
    // NUL-terminated, and every caller below depends on that.
    //
    // Two paths rather than one are worth it only where the copy shows: it was
    // a malloc, a memcpy and a free per argument, ~10% of a _strcmp trap.
    // Callers that need the bytes to outlive a guest write -- anything that
    // allocates, or writes through a second guest pointer before reading this
    // one -- keep gstr, whose copy is the point.
    auto gview = [&](uint32_t g, std::string& hold) -> std::string_view {
        if (!g) return "";
        uint32_t end = memory.regionEnd(g);
        if (end <= g) return "";  // not mapped at all
        uint64_t cap = end - g;
        if (cap > kGuestStringCap) cap = kGuestStringCap;
        const char* p = cstr(g);
        size_t n = strnlen(p, (size_t)cap);
        if (n < cap) return std::string_view(p, n);  // the guest terminated it
        hold.assign(p, n);
        return hold;
    };
    // A guest buffer that cannot hold what is about to be written. Reported
    // rather than truncated: silently writing less is how a guest ends up
    // reading a string it never finished building.
    auto bailStr = [&](const char* what, uint32_t dst) {
        if (err) {
            char buf[96];
            snprintf(buf, sizeof buf, ": destination %#x has no room", dst);
            *err = std::string(what) + buf;
        }
        return false;
    };
    auto bail = [&](const char* what) {
        if (err) {
            char buf[96];
            snprintf(buf, sizeof buf,
                     ": %#x + %llu is not mapped guest memory (called from %#x)",
                     bad_addr, (unsigned long long)bad_len,
                     cpu.lr() & ~1u);
            *err = std::string(what) + buf;
        }
        return false;
    };
    // Everything below reads a guest string. `gstr` bounds the read to the
    // mapped region the pointer starts in; handing a raw pointer to host libc
    // instead lets one bad guest pointer walk into unmapped memory and take the
    // process with it, because bridge code runs with the fault handler down.
    // Writes are bounded the same way, through `room`.
    auto room = [&](uint32_t g) -> size_t {
        uint32_t end = memory.regionEnd(g);
        return end > g ? end - g : 0;
    };
    // The same bound again, for the UTF-16 the ICU shims read. `gstr` cannot
    // be used for these: it stops at the first zero *byte*, and every
    // ASCII character in a UTF-16 string has one in its high half.
    //
    // A negative length is ICU's way of saying the guest terminated it, so the
    // length has to be found before the read can be bounded -- looked for only
    // inside the region the pointer starts in, and reported rather than
    // truncated when there is no terminator in it, because a regex silently
    // matched against half a string is a wrong answer wearing a right one's
    // face. The copy carries a terminator of its own past the length it
    // reports, so ICU may be handed either form.
    auto icuText = [&](uint32_t at, int32_t len, std::vector<IcuChar>* out) -> bool {
        out->clear();
        if (!at) {
            // A null string is only honest at zero length, and a length behind
            // a null pointer is reported as the unmapped read it would have
            // been. ICU is then given an empty buffer rather than the null the
            // guest passed: the length it is told is what it reads, and one
            // unit costs nothing.
            if (len > 0) {
                overflow = true;
                bad_addr = 0;
                bad_len = static_cast<uint64_t>(len) * 2;
                return false;
            }
            out->assign(1, 0);
            return true;
        }
        uint64_t n = len < 0 ? 0 : static_cast<uint64_t>(len);
        if (len < 0) {
            const uint64_t space = room(at) / 2;
            while (n < space && memory.read<IcuChar>(at + static_cast<uint32_t>(n * 2))) ++n;
            if (n >= space) {
                overflow = true;
                bad_addr = at;
                bad_len = space * 2 + 2;  // what a terminator would have needed
                return false;
            }
        }
        if (n && !range(at, n * 2)) return false;
        out->assign(static_cast<size_t>(n) + 1, 0);
        if (n) memcpy(out->data(), memory.host(at), static_cast<size_t>(n) * 2);
        return true;
    };
    // The same file table, reached by the three calls that could not go in the
    // chain above: two of them answer nothing at all and the third allocates.
    auto stream = [&](uint32_t h) -> FILE* {
        const uint32_t i = fileIndex(h);
        return i < files_.size() ? files_[i] : nullptr;
    };
    // A read that waits for somebody else to write, made with the turn lent.
    //
    // A regular file's read comes back when the disk has answered. A pipe's,
    // a socket's and a terminal's come back when another thread or process
    // has written, and a guest thread that reads its own pipe is waiting for
    // another thread of the guest's: a guest's engine thread can sit in
    // fgets on a stream it made of a pipe's read end with fdopen, waiting
    // for the command its interface writes when the player moves.
    // Made inside the bridge like any other stdio call, that fgets held the
    // bridge for as long as it waited, and the thread that was to write could
    // not get in to do it: "waiting N s to enter the bridge ... last import
    // trap was _fgets", for the life of the session.
    //
    // So such a read is made as every wait here is made, with both halves of
    // the guest given up for its length (see waitPoll): into memory of this
    // side's, which the caller copies to the guest once the turn is back.
    // Before the read the descriptor is waited on in slices, so that the end
    // of the session, or a pthread_cancel of the thread, ends the wait; the read is then not made, and answers
    // as a stream at its end with EINTR.
    //
    // Not a descriptor the guest put in non-blocking mode, whose read comes
    // back at once and is the guest's to see come back empty. And not a
    // stream that already holds what is asked for: `buffered` is asked of
    // the bytes stdio has read ahead, and a line or a count that is all
    // there is taken from them inside the bridge as before.
    //
    // IOS32_PIPE_READS_LENT=0 makes every such read inside the bridge again,
    // for the arm of `m32run --piperead` that has to see the writer wait.
    auto waitsForAWriter = [&](int fd) -> bool {
        static const bool on = [] {
            const char* v = getenv("IOS32_PIPE_READS_LENT");
            return !(v && v[0] == '0');
        }();
        if (!on || fd < 0) return false;
        struct stat st {};
        if (::fstat(fd, &st) != 0) return false;
        if (!S_ISFIFO(st.st_mode) && !S_ISSOCK(st.st_mode) && !S_ISCHR(st.st_mode)) return false;
        const int flags = ::fcntl(fd, F_GETFL, 0);
        return flags >= 0 && !(flags & O_NONBLOCK);
    };
    // Whether there is something to read on `fd`, waited for with the turn
    // already lent: false when the session ended first.
    auto inputArrived = [&](int fd) -> bool {
        struct pollfd p {};
        p.fd = fd;
        p.events = POLLIN;
        for (;;) {
            const int got = ::poll(&p, 1, 100);
            if (got > 0 || (got < 0 && errno != EINTR)) return true;
            if (objc.waitIsCutShort()) return false;
        }
    };
    // `read` made on stream `f` with the turn lent, if a read of `f` waits
    // for a writer and `buffered` says stdio does not hold the answer
    // already. Answers 1 when it made the read, 0 when it is the caller's to
    // make as it always has, and -1 when the session ended while it waited.
    auto readStreamLent = [&](FILE* f, auto&& buffered, auto&& read) -> int {
        if (!waitsForAWriter(::fileno(f))) return 0;
        if (f->_r > 0 && buffered(reinterpret_cast<const char*>(f->_p),
                                  static_cast<size_t>(f->_r)))
            return 0;
        const ObjCBridge::LentTurn lent = objc.lendGuestTurn();
        const bool there = f->_r > 0 || inputArrived(::fileno(f));
        if (there) read();
        // Taking the turn back is free to leave errno holding something of
        // its own.
        const int e = there ? errno : EINTR;
        objc.regainGuestTurn(lent);
        errno = e;
        yield_ = true;
        return there ? 1 : -1;
    };
    // errno, in a cell the guest holds the address of. __error() hands that
    // address out once and the guest keeps it, so it has to outlive the call.
    // Every failure below sets it before returning: the whole reason for
    // failing rather than trapping is that the caller gets to act on it, and a
    // stale number is something to act on wrongly.
    auto errnoCell = [&]() -> uint32_t { return errnoAddress(memory, true); };
    // IOS32_ERRNOWATCH: every libc answer that carries an errno, with the call
    // that asked and the number it was told.
    //
    // This is the one place all of them meet, and until now none of them said
    // anything. A refusal here is not a gap -- the bridge answered, correctly,
    // that the thing could not be done -- so nothing traps and nothing is
    // logged, and the guest carries the news upwards in whatever shape its own
    // error handling has. By the time a person sees it, it is a middleware
    // reporting a generic error, or a game sitting on Now Loading, and there is
    // no way back down from either to the call that started it.
    //
    // What surfaces can be the error of the *shutdown* the real failure
    // triggered -- the original discarded by a wrapper -- with seconds between
    // this side's last line and the exception in which nothing was logged at
    // all. Whatever said no is in that window.
    //
    // Counted per (call, errno) pair and said the first few times each, so a
    // guest that polls a non-blocking socket does not bury the one refusal
    // that mattered.
    auto failWith = [&](int e, uint32_t answer) {
        if (uint32_t cell = errnoCell()) memory.write<int32_t>(cell, e);
        if (errnoWatchOn()) {
            // Keyed by what was refused and not only by which call refused it:
            // Mono probes a few hundred assembly paths at every launch, and a
            // cap that counted those as one `open -> ENOENT` would spend
            // itself on them and hide the one the app's own middleware asked
            // for afterwards. Twice each, and a ceiling over the whole run so
            // that a guest looping on a name it will never get cannot bury the
            // log either.
            static std::map<std::tuple<std::string, int, std::string>, uint32_t> said;
            static uint64_t total = 0;
            uint32_t& n = said[{sym_name, e, last_string_read}];
            if (++n <= 2 && total <= 400) {
                ++total;
                NSLog(@"ios32: errno: %s%s%s -> %s (%d)%s", sym_name.c_str() + 1,
                      last_string_read.empty() ? "" : " ",
                      last_string_read.c_str(), strerror(e), e,
                      total == 400 ? ", and no more of any of these" : "");
            }
        }
        ret32(cpu, answer);
        return true;
    };
    auto fail = [&](int e) { return failWith(e, UINT32_MAX); };
    // Descriptors this side handed over, which is what every call that takes
    // one acts on -- sockets below and files further down alike. A number the
    // guest arrived at by accident cannot reach a file the launcher is
    // holding. The three every process starts with are let through untouched,
    // because something writing a warning to stderr should reach the same
    // place everything else here does.
    auto ownFd = [&](uint32_t fd) { return fd <= 2 || fds_.count(fd) != 0 || lentToGuest(fd); };
    // ---- and from here down, one case per group of arms
    //
    // All of it used to be a single chain of `if (sym == "...")` walked from
    // the top on every trap, and what a trap cost was its position in that
    // chain and almost nothing else. --bench-import on a staged guest's own
    // image, min of five, IOS32_SECTIONS=0 against the default -- which is the
    // same binary either way, so the pair is one measurement and not two:
    //
    //   _malloc          case   8   45 ns -> 28
    //   _strlen          case  19   61 ns -> 24
    //   _gettimeofday    case 117  216 ns -> 21  (no case now: imports.rs answers it)
    //   ___error         case 193  887 ns -> 41
    //   _getpid          case 267 1087 ns -> 45
    //   _sched_yield     case 289 1124 ns -> 46
    //   _sqlite3_errmsg  case 308 1210 ns -> 77
    //
    // On a phone that difference is heat, spent comparing the symbol against
    // names the guest never asked for. --bench-mix over a guest's real
    // instruction mix, with dispatch's own switch as well: 13.6% of the run in
    // the bridge at 58 ns a call, down to 3.4% at 14, and the whole mix from
    // 4085 ms to 3634.
    //
    // The arms are the same arms in the same order. They are cut into cases at
    // every point where no local declaration's live range crosses the cut, and
    // a case falls through into the next -- so entering at case 0 is the chain
    // exactly as it was, and entering at case N is that same chain with the
    // first N groups skipped. The switch is dense and compiles to a jump
    // table, so finding the place is one indexed branch instead of a walk.
    //
    // Which case a name may enter at is decided once per import, off the trap
    // path -- see entrySection and the table above it. It is derived from
    // these arms' own conditions, the prefix and suffix and substring gates
    // included, so a name enters at the *first* case that could possibly claim
    // it and never later. Entry 0 is always safe and is what an unrecognised
    // name gets. Over the 436 symbols the benchmarked image imports that this
    // chain spells out, the arms walked fall from a mean of 229 to 11.4 and a
    // median of 226 to 1. The worst left is 47: the socket, file and mmap
    // family, which share a dozen lambdas and so cannot be cut apart.
    //
    // The eleven helpers hoisted above the switch -- gstr, gview, bail, room,
    // stream, errnoCell and the rest -- were declared in the middle of the
    // chain and read by arms hundreds of lines below, which is a live range
    // crossing every cut point between. Defining them here costs nothing (each
    // is a by-reference lambda the compiler inlines at its use) and is what
    // lets the cases in between exist at all.
    switch (entry) {


#include "libc_bridge/call_libgcc_pthread_malloc.mm"

#include "libc_bridge/call_memory_strings.mm"
#include "libc_bridge/call_math_time_crypto.mm"
#include "libc_bridge/call_zlib_ctype_fstreams.mm"
#include "libc_bridge/call_atexit_libcxx.mm"
#include "libc_bridge/call_libstdcxx_string.mm"
#include "libc_bridge/call_libstdcxx_wstring.mm"
#include "libc_bridge/call_stringstreams.mm"

#include "libc_bridge/call_ios_ostream.mm"
#include "libc_bridge/call_istream_filebuf.mm"
#include "libc_bridge/call_fstream_strstream_locale.mm"

#include "libc_bridge/call_unwind_cxx_runtime.mm"
#include "libc_bridge/call_exceptions_stdio.mm"

#include "libc_bridge/call_sysctl_sockets.mm"
#include "libc_bridge/call_poll_notify_asl.mm"
#include "libc_bridge/call_files_mmap_dl.mm"
#include "libc_bridge/call_mach_dyld_osatomic.mm"
#include "libc_bridge/call_signals_processes.mm"
#include "libc_bridge/call_env_pthread_iconv_regex.mm"
#include "libc_bridge/call_sqlite.mm"

#include "libc_bridge/call_corevideo_coremedia.mm"
#include "libc_bridge/call_icu.mm"
#include "libc_bridge/call_later_decimal_resolver.mm"
#include "libc_bridge/call_later_javascriptcore_midi.mm"
#include "libc_bridge/call_later_dnssd_fts_private.mm"
#include "libc_bridge/call_later_bzip2_iokit_mapkit.mm"
#include "libc_bridge/call_later_caption_aio_libcxx.mm"
    }
    }  // switch (entry)

    (void)host;
    return false;
}

// Everything the guest opened and never closed, given back at the end of its
// session.
//
// The handles are the guest's and go with its memory; what stands behind each
// one is the host's, and nothing else here lets go of it. Measured over four
// launches of a guest, the first session's film, database and asset files
// were all still open during the fourth -- six to eight descriptors a session
// against a soft limit of 256, so somebody switching apps for long enough runs
// the process out of them, and the failure lands on whichever open comes next
// and names nothing about the cause.
//
// Idempotent: a session can be taken down from more than one direction, and
// everything closed here leaves the table it was in.
long LibcBridge::flushFileMapping(const FileMapping& m) {
    if (!memory_ || m.fd < 0 || !m.length) return 0;
    // Clamped to what the file actually holds. A guest rounds a mapping up to
    // a page, so a 200-byte file mapped for 4096 would otherwise be written
    // back as 4096 and the file would grow to a page -- which a real shared
    // mapping never does, and which Realm would read as a lock file of the
    // wrong size. Bytes past the end of the file are the ones a real mapping
    // faults on rather than keeps, so dropping them is the faithful answer.
    struct stat st {};
    if (::fstat(m.fd, &st) != 0) return -1;
    uint64_t end = static_cast<uint64_t>(st.st_size);
    if (m.offset >= end) return 0;
    size_t n = static_cast<size_t>(std::min<uint64_t>(m.length, end - m.offset));
    long wrote = ::pwrite(m.fd, memory_->host(m.addr), n, static_cast<off_t>(m.offset));
    if (mapWatch()) {
        NSLog(@"ios32: flushed %ld of %u bytes at %#x back to %s+%#llx%s",
              wrote, m.length, m.addr, m.path.c_str(),
              (unsigned long long)m.offset,
              wrote < 0 ? " -- FAILED" : "");
    }
    return wrote;
}

unsigned LibcBridge::flushFileMappings(int fd) {
    // The same file is the same device and inode, whatever path or
    // descriptor reached it: a mapping holds a dup of its own.
    struct stat want {};
    if (fd >= 0 && ::fstat(fd, &want) != 0) fd = -1;
    unsigned n = 0;
    for (const FileMapping& m : file_maps_) {
        if (fd >= 0) {
            struct stat st {};
            if (::fstat(m.fd, &st) != 0 || st.st_dev != want.st_dev || st.st_ino != want.st_ino)
                continue;
        }
        if (flushFileMapping(m) >= 0) ++n;
    }
    return n;
}

unsigned LibcBridge::releaseFileMappings(uint32_t addr, uint32_t length) {
    unsigned n = 0;
    // Every mapping this range touches goes, not only one it covers exactly.
    // A partial munmap of a shared mapping therefore gives up write-back on
    // the part that is left -- deliberately, because the alternative is to go
    // on reading arena pages that have been handed back, and nothing observed
    // so far unmaps half of a file mapping. Realm unmaps exactly what it
    // mapped.
    for (auto it = file_maps_.begin(); it != file_maps_.end();) {
        if (addr >= static_cast<uint64_t>(it->addr) + it->length ||
            it->addr >= static_cast<uint64_t>(addr) + length) {
            ++it;
            continue;
        }
        flushFileMapping(*it);
        ::close(it->fd);
        it = file_maps_.erase(it);
        ++n;
    }
    return n;
}

LibcBridge::GuestDescriptors::Identity LibcBridge::GuestDescriptors::identify(uint32_t fd) {
    Identity id;
    struct stat st {};
    if (::fstat(static_cast<int>(fd), &st) != 0) return id;
    id.dev = static_cast<uint64_t>(st.st_dev);
    id.ino = static_cast<uint64_t>(st.st_ino);
    id.type = static_cast<uint32_t>(st.st_mode & S_IFMT);
    id.known = true;
    return id;
}

void LibcBridge::GuestDescriptors::insert(uint32_t fd) {
    ids_[fd] = identify(fd);
}

bool LibcBridge::GuestDescriptors::stillAsHandedOver(uint32_t fd) const {
    auto it = ids_.find(fd);
    if (it == ids_.end()) return false;
    const Identity now = identify(fd);
    if (!now.known) return false;
    // A number recorded without an identity was open when it was listed --
    // every caller lists a descriptor it has just been given -- so not
    // knowing what it was is no reason to keep it from being closed.
    if (!it->second.known) return true;
    return now.dev == it->second.dev && now.ino == it->second.ino &&
           now.type == it->second.type;
}

int LibcBridge::openForGuest(const std::string& guest_path, int flags, int mode) {
    std::string path = guest_path;
    if (std::string sys; guestSystemPath(path, &sys)) path = sys;
    const int fd = ::open(path.c_str(), flags, mode);
    if (fd >= 0) fds_.insert(static_cast<uint32_t>(fd));
    return fd;
}

void LibcBridge::closeForGuest(int fd) {
    if (fd > 2 && fds_.erase(static_cast<uint32_t>(fd))) ::close(fd);
}

bool LibcBridge::refusesWrite(const GuestMemory& memory, uint32_t addr, uint32_t length) {
    if (!length) return false;
    constexpr uint64_t kPage = 4096;
    const uint64_t lo = addr & ~(kPage - 1);
    const uint64_t hi = std::min<uint64_t>((static_cast<uint64_t>(addr) + length + kPage - 1) &
                                               ~(kPage - 1),
                                           GuestMemory::kAddressSpace);
    // By region rather than by page of the request: a request can be for
    // gigabytes, and the regions without write access are an image's few.
    for (const GuestMemory::Region& r : memory.regions()) {
        if (r.prot & kProtWrite) continue;
        const uint64_t from = std::max<uint64_t>(lo, r.addr);
        const uint64_t to = std::min<uint64_t>(hi, static_cast<uint64_t>(r.addr) + r.size);
        // A page two regions share has what either asked for, and a page the
        // guest closed is not there: both are what isWritable and isMapped
        // already answer.
        for (uint64_t at = from; at < to; at = (at & ~(kPage - 1)) + kPage) {
            const uint32_t page = static_cast<uint32_t>(at);
            if (memory.isMapped(page) && !memory.isWritable(page)) return true;
        }
    }
    return false;
}

void LibcBridge::writeFileSlot(uint32_t i, int fd) {
    if (!memory_ || i >= kFileHandleSlots) return;
    const uint32_t at = fileHandle(i);
    if (!memory_->isMapped(at) || memory_->regionEnd(at) < uint64_t(at) + kFileHandleStride) return;
    memset(memory_->host(at), 0, kFileHandleStride);
    memory_->write<uint16_t>(at + kFileDescriptorAt, static_cast<uint16_t>(static_cast<int16_t>(fd)));
}

uint32_t LibcBridge::addFile(FILE* f) {
    uint32_t i = kStandardStreams;
    while (i < files_.size() && files_[i]) ++i;
    if (i >= kFileHandleSlots) return 0;
    if (i == files_.size()) files_.push_back(f);
    else files_[i] = f;
    const int fd = ::fileno(f);
    if (fd >= 0) fds_.insert(static_cast<uint32_t>(fd));
    writeFileSlot(i, fd);
    return fileHandle(i);
}

uint32_t LibcBridge::addDir(DIR* d) {
    uint32_t i = 0;
    while (i < dirs_.size() && dirs_[i]) ++i;
    if (i >= kDirHandleSlots) return 0;
    if (i == dirs_.size()) dirs_.push_back(d);
    else dirs_[i] = d;
    if (dir_lists_.size() < dirs_.size()) dir_lists_.resize(dirs_.size());
    dir_lists_[i] = DirListing{};
    const int fd = ::dirfd(d);
    if (fd >= 0) fds_.insert(static_cast<uint32_t>(fd));
    const uint32_t at = dirHandle(i);
    if (memory_ && memory_->isMapped(at) && memory_->regionEnd(at) >= uint64_t(at) + kDirHandleStride) {
        memset(memory_->host(at), 0, kDirHandleStride);
        // DIR::__dd_fd, the first word.
        memory_->write<int32_t>(at, fd);
    }
    return at;
}

void LibcBridge::closeDir(uint32_t i) {
    if (i >= dirs_.size() || !dirs_[i]) return;
    // closedir closes the descriptor, so it stops being the guest's first: a
    // number left in the set would be closed again at the end of the session,
    // by which time it can be somebody else's.
    const int fd = ::dirfd(dirs_[i]);
    if (fd >= 0) fds_.erase(static_cast<uint32_t>(fd));
    ::closedir(dirs_[i]);
    dirs_[i] = nullptr;
    if (i < dir_lists_.size()) dir_lists_[i] = DirListing{};
    const uint32_t at = dirHandle(i);
    if (memory_ && memory_->isMapped(at) && memory_->regionEnd(at) >= uint64_t(at) + kDirHandleStride)
        memset(memory_->host(at), 0, kDirHandleStride);
}

int LibcBridge::DnsQuery::socket() const {
    return ref ? DNSServiceRefSockFD(static_cast<DNSServiceRef>(ref)) : nobody[0];
}

void LibcBridge::DnsQuery::letGo() {
    if (ref) DNSServiceRefDeallocate(static_cast<DNSServiceRef>(ref));
    ref = nullptr;
    // The other end first, which ends a read of the guest's.
    for (int i : {1, 0}) {
        if (nobody[i] >= 0) ::close(nobody[i]);
        nobody[i] = -1;
    }
}

void LibcBridge::closeOpenFiles() {
    unsigned closed = 0, refused = 0;

    // File-backed shared mappings first, and before the descriptor sweep at
    // the bottom, because flushing one is a write and the arena it reads from
    // is about to be reset. This is what a process exiting does for real: the
    // kernel writes a dirty shared page back whether or not anyone unmapped
    // it. A guest that built a database and was killed with the mapping still
    // live would otherwise leave the file as it found it, and the next session
    // would open an empty one.
    for (const FileMapping& m : file_maps_) {
        if (flushFileMapping(m) >= 0) ++closed;
        if (m.fd >= 0) ::close(m.fd);
    }
    file_maps_.clear();
    mappings_.dropFiles();

    // SQLite first, and its statements ahead of its connections, because
    // sqlite3_close refuses a connection that still has one prepared --
    // SQLITE_BUSY, and the database file stays open, which is the leak rather
    // than a report of it.
    //
    // Closing a connection the guest never closed is not the same act as
    // closing a descriptor: a transaction it left open is rolled back by this
    // rather than committed. That is the only thing a connection whose owner
    // has gone can do, and it is what the device does for an app killed
    // part way through a write.
    // An open blob holds its connection the same way a statement does.
    if (!sqlite_blobs_.empty()) {
        auto close_blob = (int (*)(void*))sqliteEntry("sqlite3_blob_close");
        for (void* p : sqlite_blobs_)
            if (p && close_blob) close_blob(p);
        sqlite_blobs_.clear();
    }
    // A backup the guest never finished holds both its connections the same
    // way, so it goes first of all.
    if (!sqlite_backups_.empty()) {
        auto finish = (int (*)(void*))sqliteEntry("sqlite3_backup_finish");
        for (void* p : sqlite_backups_) {
            if (p && finish) finish(p);
        }
        sqlite_backups_.clear();
    }
    if (!sqlite_stmts_.empty() || !sqlite_dbs_.empty()) {
        auto finalize = (int (*)(sqlite3_stmt*))sqliteEntry("sqlite3_finalize");
        auto close_db = (int (*)(sqlite3*))sqliteEntry("sqlite3_close");
        for (void* p : sqlite_stmts_) {
            if (!p) continue;
            if (finalize) finalize((sqlite3_stmt*)p);
            ++closed;
        }
        sqlite_stmts_.clear();
        sqlite_files_.clear();
        sqlite_file_standins_.clear();
        sqlite_io_methods_ = 0;
        for (void* p : sqlite_dbs_) {
            if (!p) continue;
            int rc = close_db ? close_db((sqlite3*)p) : SQLITE_MISUSE;
            if (rc == SQLITE_OK) ++closed;
            else ++refused;
        }
        sqlite_dbs_.clear();
        sqlite_cells_.clear();
    }
    // And what the guest registered to be called back through. After the
    // connections above are closed nothing holds these any more -- closing a
    // connection is what unregisters its functions and its busy handler -- and
    // every one of them names a guest that has gone. Cleared unconditionally
    // because the launcher runs app after app in the same process, and a
    // struct left behind here would be handed to the next app's SQLite.
    sqlite_guest_fns_.clear();
    sqlite_hook_args_.clear();
    sqlite_ctxs_.clear();
    sqlite_values_.clear();
    // Guest blocks, which went with the guest's heap.
    sqlite_printed_.clear();
    sqlite_tables_.clear();
    // libxml2's trees, parsers and readers the guest never freed, which are
    // the host's memory to give back.
    if (xml_) xml_->endSession();
    // And the other host objects a session's handles stood for.
    for (IcuBreak* b : icu_breaks_) {
        static auto close_fn = (void (*)(void*))icuEntry("ubrk_close");
        if (b && b->bi && close_fn) close_fn(b->bi);
        delete b;
    }
    icu_breaks_.clear();
    for (IcuBreak* b : icu_bidis_) {
        static auto close_fn = (void (*)(void*))icuEntry("ubidi_close");
        if (b && b->bi && close_fn) close_fn(b->bi);
        delete b;
    }
    icu_bidis_.clear();
    for (DhKey* key : dh_keys_) {
        wipeSecret(key->private_key.data(), key->private_key.size());
        delete key;
    }
    dh_keys_.clear();
    for (DnsQuery* q : dns_queries_) {
        if (!q) continue;
        const int fd = q->socket();
        if (fd >= 0) fds_.erase(static_cast<uint32_t>(fd));
        q->letGo();
        delete q;
    }
    dns_queries_.clear();
    // A JavaScript class's trampolines can still be called -- a context the
    // guest never released is the host's and outlives it -- and must find
    // nothing of this session's when they are.
    for (JsGuestClass& c : js_classes_) jsKeepAlive(&c, false);
    js_functions_.clear();
    // A compression session the guest left running: invalidated, so its
    // callback -- this session's record -- is never made again.
    if (!vt_encoders_.empty()) {
        static void* vt = dlopen("/System/Library/Frameworks/VideoToolbox.framework/VideoToolbox", RTLD_LAZY);
        static auto invalidate = vt ? reinterpret_cast<decltype(&VTCompressionSessionInvalidate)>(
                                          dlsym(vt, "VTCompressionSessionInvalidate"))
                                    : nullptr;
        for (VtEncoder& e : vt_encoders_) {
            if (e.session && invalidate) invalidate(static_cast<VTCompressionSessionRef>(e.session));
            std::lock_guard<std::mutex> g(e.lock);
            for (VtEncoder::Out& o : e.pending)
                if (o.sample) CFRelease(o.sample);
            e.pending.clear();
        }
    }
    for (FtsWalk* w : fts_walks_) {
        if (!w) continue;
        ::fts_close(static_cast<FTS*>(w->fts));
        delete w;
    }
    fts_walks_.clear();
    for (auto& [g, host] : bz_streams_) {
        static void* lib = dlopen("/usr/lib/libbz2.1.0.dylib", RTLD_LAZY);
        static auto dend = lib ? (int (*)(bz_stream*))dlsym(lib, "BZ2_bzDecompressEnd") : nullptr;
        static auto cend = lib ? (int (*)(bz_stream*))dlsym(lib, "BZ2_bzCompressEnd") : nullptr;
        auto end = bz_compressing_.count(g) ? cend : dend;
        if (end) end(static_cast<bz_stream*>(host));
        delete static_cast<bz_stream*>(host);
    }
    bz_streams_.clear();
    bz_compressing_.clear();

    // The ifstreams the guest constructed and never destructed. Their FILE* is
    // this side's shadow of an object in guest memory, so nothing but the
    // destructor was ever going to reach it.
    for (auto& [addr, fp] : streams_) {
        if (!fp) continue;
        ::fclose(fp);
        ++closed;
    }
    streams_.clear();

    // And the iostreams records beside them, for the reason the SQLite ones
    // above are cleared: the launcher runs app after app in one process. The
    // characters and the ios-to-streambuf links are keyed on guest addresses
    // the next app will be handed again, and the tables are guest addresses
    // out of a heap that is about to be reset -- so a table left here would be
    // bound into the next app's vtable slots and read as somebody else's.
    // A file-backed record's FILE* is the one streams_ just closed, so there
    // is nothing left here to close.
    cxx_bufs_.clear();
    cxx_ios_buf_.clear();
    gnu_impls_.clear();
    gnu_locale_refused_ = false;
    cxx_iostream_tables_.clear();
    for (auto& [fb, wf] : wide_files_) {
        if (wf.f) ::fclose(wf.f);
    }
    wide_files_.clear();
    for (int i = 0; i < 3; ++i) {
        wide_std_bufs_[i] = 0;
        wide_std_line_[i].clear();
    }

    // The streams reached by handle. fileno may have entered one's descriptor
    // in fds_ and fclose gives it back, so it comes out of the set before the
    // close -- otherwise the sweep below closes a number the host has since
    // handed to something of the launcher's.
    for (size_t i = 0; i < files_.size(); ++i) {
        // The first three are stdin, stdout and stderr, which this process
        // shares with the launcher and did not open. Same reason the
        // descriptor sweep below skips 0, 1 and 2.
        if (i < kStandardStreams) continue;
        FILE* f = files_[i];
        if (!f) continue;
        int fd = ::fileno(f);
        if (fd >= 0) fds_.erase(static_cast<uint32_t>(fd));
        ::fclose(f);
        ++closed;
    }
    files_.clear();

    for (uint32_t i = 0; i < dirs_.size(); ++i) {
        if (!dirs_[i]) continue;
        closeDir(i);
        ++closed;
    }
    dirs_.clear();
    dir_lists_.clear();

    // The host objects the shims in this file hold on the guest's behalf. They
    // are not descriptors and are not in fds_, so nothing below reaches them
    // -- and unlike the tables above they are statics of this translation
    // unit, so a session that leaves one behind leaves it for the next guest
    // rather than for nobody. A gz stream in particular is not just a leak: it
    // holds a deflate buffer that only gzclose flushes, so a log the guest
    // wrote and did not close would end truncated.
    for (gzFile z : gzFiles()) {
        if (!z) continue;
        ::gzclose(z);
        ++closed;
    }
    gzFiles().clear();
    // And the z_streams a guest initialised and never ended. The table is
    // keyed on guest addresses -- each stream's state word, a block of the
    // guest's heap -- which the next session hands out again: a stream left
    // here would be found under a new guest's z_stream, and answer for it.
    closed += zStreams().clear();
    for (copyfile_state_t s : copyfileStates()) {
        if (!s) continue;
        ::copyfile_state_free(s);
    }
    copyfileStates().clear();
    for (iconv_t cd : iconvs()) {
        if (!cd) continue;
        if (auto close_fn = (int (*)(iconv_t))iconvEntry("iconv_close")) close_fn(cd);
    }
    iconvs().clear();
    for (regex_t* r : regexes()) {
        if (!r) continue;
        ::regfree(r);
        delete r;
    }
    regexes().clear();
    // The compiled expressions, and with each one the copy of the subject text
    // ICU was left pointing into. Closed here rather than left: a guest that
    // stops between a setText and a close leaves ICU holding a buffer this
    // side owns, and the next guest's first uregex_open would inherit both.
    //
    // Asked for only when there is something to close, so that every app that
    // never matched anything -- which so far is all of them but this one --
    // does not open libicucore, or hear about it not being there, on the way
    // out of a session.
    if (!icuRegexes().empty()) {
        static auto close_fn = (IcuCloseFn)icuEntry("uregex_close");
        for (IcuRegex* r : icuRegexes()) {
            if (!r) continue;
            if (close_fn && r->re) close_fn(r->re);
            delete r;
        }
        icuRegexes().clear();
    }

    // And the descriptors opened as descriptors, which is how a runtime that
    // loads its own assemblies works. Only the ones this side handed over: a
    // number the guest arrived at by accident was never acted on while it ran
    // and is not this side's to close now either -- and the first three are
    // the process's own, shared with the launcher.
    //
    // And only a number that still names what the guest was given. A
    // framework the guest handed the number to may have closed it already,
    // and the number since given to something of the launcher's; see fds_.
    unsigned passed = 0;
    fds_.forEach([&](uint32_t fd) {
        if (fd <= 2) return;
        // Closed already, and the number not given out again: nothing to do.
        if (::fcntl(static_cast<int>(fd), F_GETFD) == -1) return;
        if (!fds_.stillAsHandedOver(fd)) {
            if (++passed <= 8) {
                char path[PATH_MAX] = "";
                if (::fcntl(static_cast<int>(fd), F_GETPATH, path) != 0) path[0] = 0;
                NSLog(@"ios32: descriptor %u was the guest's and names something else now%s%s; "
                      @"something closed it for the guest, and it is left open",
                      fd, path[0] ? " -- " : "", path);
            }
            return;
        }
        ::close(static_cast<int>(fd));
        ++closed;
    });
    fds_.clear();
    // Lent ones are their owners' to close, and the owners are the session's
    // objects, which go with it.
    lent_.clear();
    // Sockets were in that set too -- they are descriptors and closed as ones
    // -- so all that is left is what this side knew about them, and the
    // resolver's answers, which are guest memory the session is about to lose.
    sockets_.clear();
    addrinfo_lists_.clear();
    hostent_blocks_.clear();
    hostent_cell_ = 0;

    // One line, and only when there was something to give back: the count is
    // what says whether a session ended with its descriptors still out.
    if (closed || refused)
        NSLog(@"ios32: %u files the guest left open closed, %u refused", closed, refused);
}

}  // namespace ios32
