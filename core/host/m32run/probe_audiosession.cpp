// Part of core/host/m32run.cpp: --audiosession.
//
// The guest's audio session as the audio bridge keeps it, asked what
// tools/devprobe/cases/fw_audiosession.m asks an iPhone 5, step for step:
// whether the C API answers once +[AVAudioSession sharedInstance] has made
// the session (fw.audiosession.implicit.froma and .fromb), and the current
// rate once a rate is preferred, through the C API and through
// AVAudioSession (fw.audiosession.rate.c and .objc). Each step is put to an
// AudioBridge through the calls its arms make -- sessionMade,
// sessionRefusal, preferGuestRate, sessionWentActiveIn, sessionRateIn --
// with the category the case sets, since this host has no session to set
// one in; and each line is the case's own, past "fw.audiosession.", with
// the fields those calls decide. tests/checks/audio.py holds every line to
// the device's (tests/data/device_audiosession_iphone5_ios9.txt).
//
// The arms themselves -- _AudioSessionGetProperty and the sends to
// AVAudioSession -- are in the half of the bridge built for the phone.
namespace audiosessionprobe {

// A status as the device's probe writes one: 0, or its four characters.
std::string status(uint32_t st) {
    if (!st) return "0";
    const char c[5] = {char(st >> 24), char(st >> 16), char(st >> 8), char(st), 0};
    return std::string("\"") + c + "\"";
}

std::string number(double v) {
    char out[32];
    snprintf(out, sizeof out, "%.17g", v);
    return out;
}

void say(const std::string& name, const std::string& json) { printf("  %s\t%s\n", name.c_str(), json.c_str()); }

const struct {
    const char* name;
    uint32_t id;
} kProperties[] = {
    {"othr", 'othr'}, {"chsr", 'chsr'}, {"hwsr", 'hwsr'}, {"acat", 'acat'}, {"choc", 'choc'},
    {"chic", 'chic'}, {"aiav", 'aiav'}, {"rout", 'rout'}, {"colt", 'colt'}, {"iobd", 'iobd'},
};

// Every property, as the case asks one: AudioSessionGetPropertySize, then
// AudioSessionGetProperty into a slot of the property's width. A refused
// call writes nothing: the size asked is 0 as the case left it, and the
// size given back the slot's own. The values are the two rates'; the rest
// are the host session's, which there is none of here.
void askEveryProperty(const ios32::AudioBridge& s, const std::string& prefix, uint32_t category) {
    for (const auto& p : kProperties) {
        const uint32_t refused = s.sessionRefusal(p.id);
        const uint32_t size = ios32::audioSessionPropertyGuestSize(p.id);
        std::string json = "{\"sizeStatus\": " + status(refused) +
                           ", \"sizeSaid\": " + std::to_string(refused ? 0 : size) +
                           ", \"status\": " + status(refused) + ", \"size\": " + std::to_string(size);
        if (refused)
            json += ", \"value\": null";
        else if (p.id == 'chsr')
            json += ", \"value\": " + number(s.sessionRateIn(category));
        else if (p.id == 'hwsr')
            json += ", \"value\": " + number(s.guestPreferredRate());
        say(prefix + ".AudioSessionGetProperty." + p.name, json + "}");
    }
}

// The category written through AudioSessionSetProperty: refused, '!ini',
// before the session is made, as every property is.
void writeCategory(const ios32::AudioBridge& s, const std::string& prefix, uint32_t category) {
    const char c[5] = {char(category >> 24), char(category >> 16), char(category >> 8), char(category), 0};
    say(prefix + ".AudioSessionSetProperty.acat",
        std::string("{\"wrote\": \"") + c + "\", \"status\": " + status(s.sessionRefusal('acat')) + "}");
}

const char* const kAnswered = "{\"returned\": true, \"error\": 0}";

void implicitFrom(bool from_a) {
    const std::string base = from_a ? "implicit.froma" : "implicit.fromb";
    ios32::AudioBridge s;
    uint32_t category = 'solo';
    if (from_a) {
        askEveryProperty(s, base + ".a", category);
        writeCategory(s, base + ".a", 'solo');
    }
    s.sessionMade();  // +[AVAudioSession sharedInstance], answered
    say(base + ".b.sharedInstance", "{\"made\": true}");
    askEveryProperty(s, base + ".b", category);
    writeCategory(s, base + ".b", 'solo');
    category = 'medi';  // -setCategory:AVAudioSessionCategoryPlayback error:
    say(base + ".c.setCategory:Playback", kAnswered);
    askEveryProperty(s, base + ".c", category);
    writeCategory(s, base + ".c", 'medi');
    s.sessionWentActiveIn(true, category);  // -setActive:YES error:
    say(base + ".d.setActive:YES", kAnswered);
    askEveryProperty(s, base + ".d", category);
    writeCategory(s, base + ".d", 'medi');
    askEveryProperty(s, base + ".d.later", category);
    say(base + ".end.AVAudioSession", "{\"sampleRate\": " + number(s.sessionRateIn(category)) +
                                          ", \"preferredSampleRate\": " + number(s.guestPreferredRate()) + "}");
    s.sessionMade();  // AudioSessionInitialize
    say(base + ".end.AudioSessionInitialize", "{\"status\": 0}");
    askEveryProperty(s, base + ".end", category);
    s.sessionWentActiveIn(false, category);
    say(base + ".end.setActive:NO", kAnswered);
}

// What the rate cases read after each step: the current and the preferred
// rate through both APIs, the C API's first in .c and AVAudioSession's in
// .objc, as the case reads them.
std::string rates(const ios32::AudioBridge& s, uint32_t category, bool c_first) {
    const uint32_t refused = s.sessionRefusal('chsr');
    auto c_rate = [&](double v) {
        return "{\"status\": " + status(refused) + ", \"value\": " + (refused ? "null" : number(v)) + "}";
    };
    const std::string c = "\"c\": {\"chsr\": " + c_rate(s.sessionRateIn(category)) +
                          ", \"hwsr\": " + c_rate(s.guestPreferredRate()) + "}";
    const std::string objc = "\"objc\": {\"sampleRate\": " + number(s.sessionRateIn(category)) +
                             ", \"preferredSampleRate\": " + number(s.guestPreferredRate()) + "}";
    return "{" + (c_first ? c + ", " + objc : objc + ", " + c) + "}";
}

// A step and what was read after it, and for one that makes the session
// active or prefers a rate while it is, a second later: the same, since
// nothing here moves by itself.
void step(const ios32::AudioBridge& s, const std::string& name, const std::string& did, uint32_t category,
          bool c_first, bool later) {
    const std::string now = rates(s, category, c_first);
    say(name, "{" + (did.empty() ? std::string() : "\"did\": " + did + ", ") + "\"now\": " + now +
                  (later ? ", \"later\": " + now : std::string()) + "}");
}

void rate(bool through_c) {
    const std::string base = through_c ? "rate.c" : "rate.objc";
    ios32::AudioBridge s;
    uint32_t category = 'solo';
    // .c begins with AudioSessionInitialize, .objc with the shared instance.
    s.sessionMade();
    if (through_c) step(s, base + ".AudioSessionInitialize", "{\"status\": 0}", category, true, false);
    const struct {
        const char* c_name;
        const char* objc_name;
        uint32_t category;
    } kCategories[] = {{"PlayAndRecord", "PlayAndRecord", 'plar'}, {"MediaPlayback", "Playback", 'medi'}};
    const std::string prefer = through_c ? ".hwsr:" : ".setPreferredSampleRate:";
    // What a C call that the session answers says: the status sessionRefusal
    // gives a property, which is noErr once the session is made. A send's
    // YES is the host's, and not said.
    const std::string set = through_c ? "{\"status\": " + status(s.sessionRefusal('hwsr')) + "}" : "";
    for (const auto& k : kCategories) {
        const std::string cat = base + "." + (through_c ? k.c_name : k.objc_name);
        category = k.category;
        if (through_c)
            step(s, cat + ".category",
                 "{\"wrote\": \"" + std::string(k.category == 'plar' ? "plar" : "medi") +
                     "\", \"status\": " + status(s.sessionRefusal('acat')) + "}",
                 category, true, false);
        else
            step(s, cat + ".setCategory", "", category, false, false);
        for (const double r : {16000.0, 8000.0, 22050.0}) {
            const std::string at = cat + prefer + std::to_string(static_cast<int>(r));
            s.preferGuestRate(r);
            step(s, at, set, category, through_c, false);
            s.sessionWentActiveIn(true, category);
            step(s, at + ".active", "", category, through_c, true);
            s.sessionWentActiveIn(false, category);
            step(s, at + ".inactive", "", category, through_c, false);
        }
        const std::string active = cat + ".whileActive";
        s.sessionWentActiveIn(true, category);
        step(s, active + ".active", "", category, through_c, true);
        for (const double r : {16000.0, 44100.0}) {
            s.preferGuestRate(r);
            step(s, active + prefer + std::to_string(static_cast<int>(r)), set, category, through_c, true);
        }
        s.sessionWentActiveIn(false, category);
        step(s, active + ".inactive", "", category, through_c, false);
    }
}

int run() {
    hdr("the guest's audio session, asked what fw_audiosession.m asks an iPhone 5");
    implicitFrom(true);
    implicitFrom(false);
    rate(true);
    rate(false);
    return 0;
}

}  // namespace audiosessionprobe
