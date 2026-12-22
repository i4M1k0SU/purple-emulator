// The system's prompts a guest's iOS never showed, and what a guest is not
// told of the launcher's lifecycle while one may be up.
//
// Today's iOS asks the person before an app may do some things an app of
// 2010 did without asking -- the first of them here is the local network:
// since iOS 14 the first Bonjour advertisement or browse an app makes puts up
// the system's local network prompt. The prompt is the system's, over the
// launcher, so the launcher resigns active while it is up and becomes active
// again when it is answered, and the bridge tells the guest both. The guest's
// iOS never put up anything there, and a guest takes a resign for what it was
// on its own phone -- a call coming in, the person going away -- and acts on
// it. A guest with a room open closes it as a lost connection: it
// disconnects, makes its session unavailable and lets it go, while the
// system is still waiting to be told it may advertise at all. On iOS 27 the
// advertisement that session had asked for then outlived it on the other
// phones until the launcher ended. The prompt is put up once, when the
// launcher first does it, and never after it has been answered.
//
// So such a resign is not the guest's to hear. A window opens when a guest's
// call may make the system put a prompt up; a resign inside it is held, not
// told; the active that ends it is not told either, and the guest never knew.
// If the launcher goes to the background instead, the held resign is told
// then, and the background after it, which is what a guest is owed for that.
// How a kind is known not to be asked again is the kind's own (PromptMemory):
// the local network's and Face ID's are asked once and remembered in the
// launcher's defaults, after which their windows do not open; Bluetooth's is
// the system's to say (CBManager.authorization), and its window opens only
// while the system says it has not been asked; and paste's may be asked at
// every read, so nothing is kept and each read of another app's content
// opens one.
//
// Header-only and plain C++, so that tests/checks/system_prompts.py can run
// the sequences on the host. The bridge keeps one for the process and says
// what it does: core/src/bridge/objc_bridge/system_prompts.mm. See
// docs/bridge.md, "System prompts the guest's iOS never showed".
#pragma once

#include <netinet/in.h>
#include <sys/socket.h>

#include <cstddef>
#include <cstdint>
#include <cstring>
#include <string>

namespace ios32 {

// The kinds, one bit each. More are added at the end.
enum class SystemPrompt : uint8_t {
    // The local network prompt: since iOS 14, the first time an app
    // advertises or browses for a Bonjour service type its Info.plist lists
    // under NSBonjourServices, asked with its NSLocalNetworkUsageDescription.
    LocalNetwork = 0,
    // The Bluetooth prompt: since iOS 13, when an app makes a
    // CBCentralManager or a CBPeripheralManager and the system has not asked
    // it before (CBManager.authorization NotDetermined), asked with its
    // NSBluetoothAlwaysUsageDescription. The power alert a manager may put up
    // when Bluetooth is off (CBCentralManagerOptionShowPowerAlertKey) is not
    // this: iOS 5 had it, and its resign is told.
    Bluetooth = 1,
    // The paste prompt: since iOS 16, when an app reads what another app put
    // on the general pasteboard, each time, unless the person has chosen
    // Allow or Deny for the app in Settings ("Paste from Other Apps", iOS
    // 16.1). Reading the app's own content, or only asking what types are
    // there, asks nothing.
    Paste = 2,
    // The Face ID prompt: since iOS 11, the first time an app evaluates a
    // policy with Face ID, asked with its NSFaceIDUsageDescription. Not the
    // evaluation's own dialogue, which a phone of the guest's day with Touch
    // ID put up as well, and not a phone with Touch ID, which asks nothing.
    FaceID = 3,
};
constexpr size_t kSystemPromptKinds = 4;

constexpr uint32_t systemPromptBit(SystemPrompt kind) {
    return uint32_t(1) << static_cast<unsigned>(kind);
}

// What the lines call it: "the system's local network prompt".
inline const char* systemPromptName(SystemPrompt kind) {
    switch (kind) {
        case SystemPrompt::LocalNetwork:
            return "local network";
        case SystemPrompt::Bluetooth:
            return "Bluetooth";
        case SystemPrompt::Paste:
            return "paste";
        case SystemPrompt::FaceID:
            return "Face ID";
    }
    return "unknown";
}

// What it is remembered as in the launcher's defaults, under
// kSystemPromptsAnsweredDefault: an array of these names. Only a kind whose
// memory is Kept is written there or read back.
inline const char* systemPromptKey(SystemPrompt kind) {
    switch (kind) {
        case SystemPrompt::LocalNetwork:
            return "localNetwork";
        case SystemPrompt::Bluetooth:
            return "bluetooth";
        case SystemPrompt::Paste:
            return "paste";
        case SystemPrompt::FaceID:
            return "faceID";
    }
    return "";
}
constexpr const char* kSystemPromptsAnsweredDefault = "ios32.systemPromptsAnswered";

// How the launcher knows a kind's prompt will not come again.
enum class PromptMemory : uint8_t {
    // The system asks once for the launcher: the kind is remembered, in the
    // launcher's defaults, when a held resign ends in an active or a window a
    // sure call opened runs out with none, and no window opens after that.
    Kept,
    // The system says whether it will ask, and the bridge asks the system at
    // each call (CBManager.authorization): nothing is kept, and a window
    // opens only while the system says it has not asked.
    System,
    // The system may ask at every such call: nothing is kept, and each call
    // opens a window where none is open.
    None,
};

inline PromptMemory systemPromptMemory(SystemPrompt kind) {
    switch (kind) {
        case SystemPrompt::LocalNetwork:
        case SystemPrompt::FaceID:
            return PromptMemory::Kept;
        case SystemPrompt::Bluetooth:
            return PromptMemory::System;
        case SystemPrompt::Paste:
            return PromptMemory::None;
    }
    return PromptMemory::None;
}

// The kinds remembered in the launcher's defaults, a bit each.
inline uint32_t keptSystemPrompts() {
    uint32_t bits = 0;
    for (size_t i = 0; i < kSystemPromptKinds; ++i) {
        const SystemPrompt kind = static_cast<SystemPrompt>(i);
        if (systemPromptMemory(kind) == PromptMemory::Kept) bits |= systemPromptBit(kind);
    }
    return bits;
}

// The four things a phone tells an app delegate around an interruption, as
// the launcher hears them.
enum class AppEvent : uint8_t {
    WillResignActive,
    DidBecomeActive,
    DidEnterBackground,
    WillEnterForeground,
};

enum class AppEventVerdict : uint8_t {
    Tell,           // told as it came
    Hold,           // a resign, not told now
    Drop,           // the active that ends a held resign: neither is told
    TellHeldFirst,  // the background that ends a held resign: that resign, then this
};

inline const char* appEventVerdictName(AppEventVerdict v) {
    switch (v) {
        case AppEventVerdict::Tell:
            return "tell";
        case AppEventVerdict::Hold:
            return "hold";
        case AppEventVerdict::Drop:
            return "drop";
        case AppEventVerdict::TellHeldFirst:
            return "tell the held resign first";
    }
    return "?";
}

class SystemPromptHold {
  public:
    // How long after a guest's call a resign is still taken for the prompt
    // that call may put up. On the phone that met it the resign came 2.3 s
    // after the guest made its session, so the prompt is up seconds after the
    // call, not minutes; the window is ten times that, and a resign later
    // than this is told. See docs/bridge.md for what it costs where no
    // prompt comes.
    static constexpr double kWindowSeconds = 30.0;

    // The kinds already answered, a bit each: read from the launcher's
    // defaults, and what the launcher writes back when answered() changes.
    // Only kinds whose memory is Kept are ever answered here.
    void setAnswered(uint32_t bits) { answered_ = bits & keptSystemPrompts(); }
    uint32_t answered() const { return answered_; }

    enum class Use : uint8_t {
        Opened,     // a window opened
        Restarted,  // the first call sure to ask, in a window a call that may not opened: it ends later
        Open,       // the window was open already, and ends when it did
        Answered,   // the kind was answered before; nothing opens
    };

    // A guest's call that may have the system put up `kind`'s prompt, at
    // `now` (seconds on any clock that only goes forward). `sure` where the
    // system puts the prompt up at such a call the first time -- a browse or
    // an advertisement of a type the launcher lists, a packet to an address
    // on the local network, a Bluetooth manager made while the system says it
    // has not asked, a read of another app's content on the pasteboard, a
    // biometric evaluation where Face ID may be used -- and not where it may:
    // a GKSession made and not yet available, a resolve, a type the launcher
    // does not list, an access control evaluated whatever it asks for. The window
    // ends kWindowSeconds after the call that opened it, or after the first
    // sure one: a call that comes while it is open does not move it, since
    // a game that sends to the local network thirty times a second would
    // otherwise keep it open for as long as it plays.
    Use used(SystemPrompt kind, double now, bool sure = true) {
        if (answered_ & systemPromptBit(kind)) return Use::Answered;
        Window& w = windows_[static_cast<size_t>(kind)];
        if (!w.open) {
            w.open = true;
            w.sure = sure;
            w.opened_at = w.last_use = now;
            w.until = now + kWindowSeconds;
            return Use::Opened;
        }
        if (sure && !w.sure) {
            w.sure = true;
            w.last_use = now;
            // Not shortened: a window a hold has moved past ends when it was moved to.
            if (now + kWindowSeconds > w.until) w.until = now + kWindowSeconds;
            return Use::Restarted;
        }
        return Use::Open;
    }

    // What the guest is told of `event` at `now`.
    AppEventVerdict event(AppEvent event, double now) {
        switch (event) {
            case AppEvent::WillResignActive: {
                // A second resign before the first was ended is held with it.
                if (holding_) return AppEventVerdict::Hold;
                expire(now);
                // The window opened last is the one the prompt is taken for.
                bool found = false;
                SystemPrompt kind = SystemPrompt::LocalNetwork;
                double latest = 0;
                for (size_t i = 0; i < kSystemPromptKinds; ++i) {
                    const Window& w = windows_[i];
                    if (!w.open || now > w.until) continue;
                    if (!found || w.last_use > latest) {
                        found = true;
                        kind = static_cast<SystemPrompt>(i);
                        latest = w.last_use;
                    }
                }
                if (!found) return AppEventVerdict::Tell;
                holding_ = true;
                held_ = kind;
                held_since_ = now;
                return AppEventVerdict::Hold;
            }
            case AppEvent::DidBecomeActive:
                if (holding_) {
                    // Answered: remembered where the system puts that prompt
                    // up once. Another kind's next call opens a window again.
                    endHold(now);
                    if (systemPromptMemory(held_) == PromptMemory::Kept)
                        answered_ |= systemPromptBit(held_);
                    windows_[static_cast<size_t>(held_)] = Window{};
                    return AppEventVerdict::Drop;
                }
                expire(now);
                return AppEventVerdict::Tell;
            case AppEvent::DidEnterBackground:
                if (holding_) {
                    // Not answered: the person left with the prompt up, and
                    // the next call may put it up again and open a window.
                    endHold(now);
                    windows_[static_cast<size_t>(held_)] = Window{};
                    return AppEventVerdict::TellHeldFirst;
                }
                expire(now);
                return AppEventVerdict::Tell;
            case AppEvent::WillEnterForeground:
                expire(now);
                return AppEventVerdict::Tell;
        }
        return AppEventVerdict::Tell;
    }

    // Windows that ran out by `now` with no resign held in them are closed,
    // and the kinds of those a sure call was made in are remembered as
    // answered, where the kind is one the system asks once: the system did
    // not put the prompt up after a call that puts it up the first time, so
    // it had been answered before -- on a device that ran a guest's local
    // play before this was here, say. A kind the system may ask again, or
    // says itself whether it will, is only closed. Answers the bits newly
    // remembered. Nothing runs out while a resign is held: the hold has no
    // end but an active or a background, whenever it comes, and a prompt of
    // another kind the system has queued behind the one up is put up after
    // it, and is held in its turn.
    uint32_t expire(double now) {
        uint32_t remembered = 0;
        if (holding_) return remembered;
        for (size_t i = 0; i < kSystemPromptKinds; ++i) {
            Window& w = windows_[i];
            if (!w.open || now <= w.until) continue;
            const bool sure = w.sure;
            w = Window{};
            if (!sure || systemPromptMemory(static_cast<SystemPrompt>(i)) != PromptMemory::Kept)
                continue;
            const uint32_t bit = systemPromptBit(static_cast<SystemPrompt>(i));
            if (!(answered_ & bit)) remembered |= bit;
            answered_ |= bit;
        }
        return remembered;
    }

    // The session the hold was for ended: the resign stays untold -- the
    // session told its guest what it owed it on the way out -- and the next
    // guest, which never heard it, is told the active when it comes. Nothing
    // is remembered, and the windows stay as they are.
    void forgetHeld(double now) {
        if (holding_) endHold(now);
    }

    bool holding() const { return holding_; }
    SystemPrompt heldFor() const { return held_; }
    double heldSince() const { return held_since_; }
    // When the window of `kind` opened, and the call that last moved its end.
    double openedAt(SystemPrompt kind) const { return windows_[static_cast<size_t>(kind)].opened_at; }
    double lastUse(SystemPrompt kind) const { return windows_[static_cast<size_t>(kind)].last_use; }
    bool open(SystemPrompt kind) const { return windows_[static_cast<size_t>(kind)].open; }
    // Whether a call sure to ask has been made in the open window of `kind`:
    // another one changes nothing.
    bool openAndSure(SystemPrompt kind) const {
        const Window& w = windows_[static_cast<size_t>(kind)];
        return w.open && w.sure;
    }

    // Whether there is anything to look at: a window open or a resign held.
    bool armed() const {
        if (holding_) return true;
        for (const Window& w : windows_)
            if (w.open) return true;
        return false;
    }

    // The end of the open window that ends first, or 0 where none is open
    // or a resign is held, when none ends.
    double nextEnd() const {
        if (holding_) return 0;
        double end = 0;
        for (const Window& w : windows_)
            if (w.open && (end == 0 || w.until < end)) end = w.until;
        return end;
    }

  private:
    struct Window {
        bool open = false;
        bool sure = false;
        double opened_at = 0;
        double last_use = 0;
        double until = 0;
    };

    // The other windows still open have a window's length from here: their
    // prompts, if the system queued them, come up now.
    void endHold(double now) {
        holding_ = false;
        for (size_t i = 0; i < kSystemPromptKinds; ++i) {
            Window& w = windows_[i];
            if (w.open && i != static_cast<size_t>(held_) && w.until < now + kWindowSeconds)
                w.until = now + kWindowSeconds;
        }
    }

    Window windows_[kSystemPromptKinds];
    uint32_t answered_ = 0;
    bool holding_ = false;
    SystemPrompt held_ = SystemPrompt::LocalNetwork;
    double held_since_ = 0;
};

// Whether a packet to `sa` is the local network's, which the system's local
// network prompt is put up for the first time an app sends one: an IPv4
// address that is private (10/8, 172.16/12, 192.168/16), link-local
// (169.254/16), multicast (224/4) or the broadcast address, or an IPv6 one
// that is link-local (fe80::/10), unique local (fc00::/7), multicast
// (ff00::/8) or one of those IPv4 addresses mapped. Not the loopback, nor
// the Internet. `len` is how many bytes of `sa` there are.
inline bool isLocalNetworkAddress(const struct sockaddr* sa, size_t len) {
    if (!sa || len < 2) return false;
    auto v4 = [](const uint8_t* a) {
        return a[0] == 10 || (a[0] == 172 && (a[1] & 0xf0) == 16) || (a[0] == 192 && a[1] == 168) ||
               (a[0] == 169 && a[1] == 254) || (a[0] & 0xf0) == 224 ||
               (a[0] == 255 && a[1] == 255 && a[2] == 255 && a[3] == 255);
    };
    if (sa->sa_family == AF_INET && len >= sizeof(struct sockaddr_in)) {
        const auto* in = reinterpret_cast<const struct sockaddr_in*>(sa);
        return v4(reinterpret_cast<const uint8_t*>(&in->sin_addr));
    }
    if (sa->sa_family == AF_INET6 && len >= sizeof(struct sockaddr_in6)) {
        const uint8_t* a = reinterpret_cast<const struct sockaddr_in6*>(sa)->sin6_addr.s6_addr;
        static const uint8_t kMapped[12] = {0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0xff, 0xff};
        bool mapped = true;
        for (int i = 0; i < 12; ++i) mapped = mapped && a[i] == kMapped[i];
        if (mapped) return v4(a + 12);
        return (a[0] == 0xfe && (a[1] & 0xc0) == 0x80) || (a[0] & 0xfe) == 0xfc || a[0] == 0xff;
    }
    return false;
}

// The bridge's own, for the process: opens `kind`'s window (see
// SystemPromptHold::used), says so, and asks for the window's end to be
// looked at when it comes. `by` names the call, "DNSServiceBrowse" or
// "-[GKSession setAvailable:]". Two loads and nothing else once the kind has
// been answered, or while a sure call has already been made in its open
// window: a socket's every packet asks. Nothing where there is no
// application lifecycle to hold (m32run on the Mac). Defined in
// core/src/bridge/objc_bridge/system_prompts.mm.
void guestMayRaiseSystemPrompt(SystemPrompt kind, const char* by, bool sure);

// A guest's socket call that sends to, or joins, `sa`: opens the local
// network window, sure, where isLocalNetworkAddress says it is the local
// network's. connect, sendto, sendmsg and setsockopt's IP_ADD_MEMBERSHIP and
// IPV6_JOIN_GROUP, in the libc bridge.
inline void noteGuestLocalAddress(const char* by, const struct sockaddr* sa, size_t len) {
    if (isLocalNetworkAddress(sa, len)) guestMayRaiseSystemPrompt(SystemPrompt::LocalNetwork, by, true);
}

// What a send to a UIPasteboard is to the paste prompt, by its selector:
// Reads where it hands back what is on the pasteboard, which is what the
// system asks about since iOS 16 when the content is another app's; Writes
// where it puts content there, which makes the content the launcher's own;
// Neither where it asks only how many items there are, of which types, or
// how often it has changed (numberOfItems, pasteboardTypes,
// containsPasteboardTypes:, hasStrings, changeCount), which the system
// answers without asking, or is not about the content at all. The era's
// selectors and the plurals iOS 3.0 had; nothing past them is asked here.
enum class PasteboardSend : uint8_t { Neither, Reads, Writes };

inline PasteboardSend pasteboardSend(const char* sel) {
    if (!sel) return PasteboardSend::Neither;
    static const char* const kReads[] = {
        "string", "strings", "URL", "URLs", "image", "images", "color", "colors", "items",
        "dataForPasteboardType:", "valueForPasteboardType:", "dataForPasteboardType:inItemSet:",
        "valuesForPasteboardType:inItemSet:",
    };
    static const char* const kWrites[] = {
        "setString:", "setStrings:", "setURL:", "setURLs:", "setImage:", "setImages:",
        "setColor:", "setColors:", "setItems:", "addItems:", "setData:forPasteboardType:",
        "setValue:forPasteboardType:", "setItems:options:",
    };
    for (const char* r : kReads)
        if (std::strcmp(sel, r) == 0) return PasteboardSend::Reads;
    for (const char* w : kWrites)
        if (std::strcmp(sel, w) == 0) return PasteboardSend::Writes;
    return PasteboardSend::Neither;
}

// A guest's send to the general pasteboard, `pasteboard`, before it goes on
// to UIKit (the arm in msgSend): a read of content another app put there --
// its changeCount is not the one the guest's own last write left -- opens
// the paste window, sure; a write makes what is there the guest's own. Other
// pasteboards are the launcher's own and ask nothing. Defined in
// core/src/bridge/objc_bridge/system_prompts.mm, and nothing off the phone.
void noteGuestPasteboardSend(void* pasteboard, const char* selector);

// A framework class handed to the guest, by its name: bound to an import, or
// answered to objc_getClass or NSClassFromString. Where it is one whose
// calls may put up a system prompt the guest's iOS never showed, its methods
// are watched from now on, once for the process: CBCentralManager's and
// CBPeripheralManager's -init, -initWithDelegate:queue: and
// -initWithDelegate:queue:options: open the Bluetooth window while
// +[CBManager authorization] says the system has not asked; LAContext's
// -evaluatePolicy:localizedReason:reply: and
// -evaluateAccessControl:operation:localizedReason:reply: open the Face ID
// window where Face ID may be used, and -canEvaluatePolicy:error: and the
// first answer as an iPhone 5 does where guestBiometryAvailable() says no.
// Defined in system_prompts.mm, and nothing off the phone.
void watchClassForSystemPrompts(const char* name, void* cls);

// Whether a guest may use the host's biometry -- Face ID, or Touch ID -- for
// LocalAuthentication's biometric policy. Where it may not, an iPhone 5's
// answers are given, which had none: -canEvaluatePolicy:error: of
// LAPolicyDeviceOwnerAuthenticationWithBiometrics is NO with
// LAErrorTouchIDNotAvailable (-6, com.apple.LocalAuthentication), and
// -evaluatePolicy:localizedReason:reply: of it replies NO with the same
// error, from a queue that is not the main one, and nothing is put up.
//
// kGuestBiometryByDefault is the one place the default is decided; the
// environment's IOS32_BIOMETRY ("0" for none, anything else non-empty for the
// host's) is asked first.
constexpr bool kGuestBiometryByDefault = true;

inline bool guestBiometryAvailable(const char* env) {
    if (env && *env) return std::strcmp(env, "0") != 0;
    return kGuestBiometryByDefault;
}

// LAError's numbers are the same on iOS 8 and 9 and now: what was
// LAErrorTouchIDNotAvailable (-6), NotEnrolled (-7) and Lockout (-8, iOS 9)
// is LAErrorBiometryNotAvailable, NotEnrolled and Lockout today.
constexpr long kLAErrorTouchIDNotAvailable = -6;
constexpr const char* kLAErrorDomainName = "com.apple.LocalAuthentication";
// LAPolicyDeviceOwnerAuthenticationWithBiometrics (iOS 8) and
// LAPolicyDeviceOwnerAuthentication (iOS 9).
constexpr long kLAPolicyBiometrics = 1;
constexpr long kLAPolicyDeviceOwner = 2;
// LABiometryType's Face ID (iOS 11).
constexpr long kLABiometryTypeFaceID = 2;

}  // namespace ios32
