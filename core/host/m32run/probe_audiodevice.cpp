// Part of core/host/m32run.cpp: --audiodevice.
//
// What AudioToolbox on an iPhone of iOS 9 answers where this host's answers
// otherwise, as the audio bridge answers it: the rules the bridge's calls go
// through before the framework is asked, each put in front of this host's
// own AudioToolbox with what the device's probe asked
// (tools/devprobe/cases/fw_audio_refusals.m and fw_audio_hardware.m).
// tests/checks/audio.py holds the lines to the iPhone 5's answers.
//
// The calls themselves -- _AudioQueueNewOutput, _AudioSessionGetProperty and
// the rest -- are in the half of the bridge built for the phone; the rules
// they go through are in the half built here too.
namespace audiodeviceprobe {

void say(const std::string& label, const std::string& value) {
    printf("  %-52s  %s\n", label.c_str(), value.c_str());
}

// A status as the device's probe writes one: four characters when it is
// four printable ones, the number otherwise.
std::string status(int32_t st) {
    const uint32_t u = static_cast<uint32_t>(st);
    const char c[5] = {char(u >> 24), char(u >> 16), char(u >> 8), char(u), 0};
    bool printable = st != 0;
    for (int i = 0; i < 4; ++i) printable = printable && c[i] >= 0x20 && c[i] < 0x7f;
    return printable ? std::string(c) : std::to_string(st);
}

// A queue made of a description as the bridge makes it -- the packed rule,
// one frame a packet, and a rate where none was given -- and what the queue
// says it holds: "status rate bytesPerFrame/bytesPerPacket".
std::string queueFor(AudioStreamBasicDescription f) {
    ios32::normalisePackedPCM(f);
    ios32::giveQueueItsRate(f);
    AudioQueueRef q = nullptr;
    const OSStatus st = AudioQueueNewOutput(
        &f, [](void*, AudioQueueRef, AudioQueueBufferRef) {}, nullptr, nullptr, nullptr, 0, &q);
    if (!q) return status(st);
    AudioStreamBasicDescription held{};
    UInt32 size = sizeof held;
    AudioQueueGetProperty(q, kAudioQueueProperty_StreamDescription, &held, &size);
    AudioQueueDispose(q, true);
    char out[96];
    snprintf(out, sizeof out, "%s %.0f %u/%u", status(st).c_str(), held.mSampleRate,
             static_cast<unsigned>(held.mBytesPerFrame), static_cast<unsigned>(held.mBytesPerPacket));
    return out;
}

// A converter unit fed IMA4 packets, as an engine of iPhone OS 2 feeds one:
// whether this host's unit takes them, whether it takes the samples in their
// place, and whether the packets of a tone, decoded a slice at a time, are
// the samples of the whole of it.
void packets() {
    constexpr UInt32 kPackets = 160, kFrames = kPackets * 64;
    AudioStreamBasicDescription pcm{44100, kAudioFormatLinearPCM,
                                    kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, 2, 1, 2, 1, 16, 0},
        ima{44100, kAudioFormatAppleIMA4, 0, 34, 64, 0, 1, 0, 0}, aac{};
    aac.mSampleRate = 44100;
    aac.mFormatID = kAudioFormatMPEG4AAC;
    aac.mFramesPerPacket = 1024;
    aac.mChannelsPerFrame = 1;
    say("a decoder of samples, of AAC, of IMA4",
        std::string(ios32::PacketDecoder::make(&pcm) ? "yes" : "no") + ", " +
            (ios32::PacketDecoder::make(&aac) ? "yes" : "no") + ", " +
            (ios32::PacketDecoder::make(&ima) ? "yes" : "no"));

    std::vector<int16_t> tone(kFrames);
    for (UInt32 i = 0; i < kFrames; ++i)
        tone[i] = static_cast<int16_t>(12000 * sin(2 * M_PI * 440 * i / 44100.0));
    AudioConverterRef encoder = nullptr;
    std::vector<uint8_t> packed(kPackets * 34);
    UInt32 made = kPackets;
    if (AudioConverterNew(&pcm, &ima, &encoder) == noErr) {
        struct Feed { const int16_t* at; UInt32 left; } feed{tone.data(), kFrames};
        AudioBufferList out{1, {{1, static_cast<UInt32>(packed.size()), packed.data()}}};
        AudioConverterFillComplexBuffer(
            encoder,
            [](AudioConverterRef, UInt32* n, AudioBufferList* list, AudioStreamPacketDescription**, void* user) -> OSStatus {
                auto* f = static_cast<Feed*>(user);
                *n = std::min(*n, f->left);
                list->mBuffers[0] = {1, *n * 2, const_cast<int16_t*>(f->at)};
                f->at += *n;
                f->left -= *n;
                return noErr;
            },
            &feed, &made, &out, nullptr);
        AudioConverterDispose(encoder);
    }
    auto decoded = [&](UInt32 at_a_time) {
        std::vector<uint8_t> all, slice;
        auto d = ios32::PacketDecoder::make(&ima);
        for (UInt32 p = 0; d && p < made; p += at_a_time) {
            d->decode(packed.data() + p * 34, std::min(at_a_time, made - p) * 34, &slice);
            all.insert(all.end(), slice.begin(), slice.end());
        }
        return all;
    };
    const std::vector<uint8_t> whole = decoded(made), sixteen = decoded(16), one = decoded(1);
    // Past the first four packets, in which the format's step grows from
    // nothing to the tone's.
    int worst = 0;
    for (size_t i = 256; i * 2 + 1 < whole.size() && i < tone.size(); ++i) {
        int16_t v;
        memcpy(&v, whole.data() + i * 2, 2);
        worst = std::max(worst, std::abs(v - tone[i]));
    }
    say("a tone's packets decoded: frames, furthest off the tone",
        std::to_string(whole.size() / 2) + ", " + (worst < 240 ? "under a fiftieth" : std::to_string(worst)));
    say("...sixteen at a time and one at a time, the same",
        std::string(sixteen == whole && !whole.empty() ? "yes" : "no") + ", " + (one == whole ? "yes" : "no"));

    AudioComponentDescription want{kAudioUnitType_FormatConverter, kAudioUnitSubType_AUConverter,
                                   kAudioUnitManufacturer_Apple, 0, 0};
    AudioComponent comp = AudioComponentFindNext(nullptr, &want);
    AudioUnit unit = nullptr;
    if (!comp || AudioComponentInstanceNew(comp, &unit) != noErr) {
        say("a converter unit given IMA4, given its samples", "no unit");
        return;
    }
    const OSStatus refused = AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0,
                                                  &ima, sizeof ima);
    auto d = ios32::PacketDecoder::make(&ima);
    const int taken = d ? d->giveTo(unit, 0) : -1;
    say("a converter unit given IMA4, given its samples",
        std::string(ios32::unitIsConverter(unit) ? "a converter, " : "not one, ") + status(refused) + ", " +
            status(taken));
    AudioComponentInstanceDispose(unit);
}

// A tenth of a second of a 440 Hz tone made into AAC in an M4A file, as
// this host's encoder makes it, and named .caf at `path`: a file whose name
// says CAF and whose bytes are MPEG-4, as a game of 2010 ships its sounds.
bool writeAac(const std::string& path, UInt32 channels) {
    const std::string made = path + ".m4a";
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        nullptr, reinterpret_cast<const UInt8*>(made.c_str()), static_cast<CFIndex>(made.size()), false);
    AudioStreamBasicDescription aac{};
    aac.mSampleRate = 44100;
    aac.mFormatID = kAudioFormatMPEG4AAC;
    aac.mFramesPerPacket = 1024;
    aac.mChannelsPerFrame = channels;
    ExtAudioFileRef f = nullptr;
    OSStatus st = ExtAudioFileCreateWithURL(url, kAudioFileM4AType, &aac, nullptr,
                                            kAudioFileFlags_EraseFile, &f);
    CFRelease(url);
    if (st != noErr) return false;
    const UInt32 S = kAudioFormatFlagIsSignedInteger, P = kAudioFormatFlagIsPacked;
    const AudioStreamBasicDescription pcm{44100, kAudioFormatLinearPCM, S | P, 2 * channels, 1,
                                          2 * channels, channels, 16, 0};
    st = ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof pcm, &pcm);
    std::vector<int16_t> tone(4410 * channels);
    for (size_t i = 0; i < tone.size(); ++i)
        tone[i] = static_cast<int16_t>(12000 * sin(2 * M_PI * 440 * double(i / channels) / 44100));
    AudioBufferList list;
    list.mNumberBuffers = 1;
    list.mBuffers[0] = {channels, static_cast<UInt32>(tone.size() * 2), tone.data()};
    if (st == noErr) st = ExtAudioFileWrite(f, 4410, &list);
    const OSStatus closed = ExtAudioFileDispose(f);
    return st == noErr && closed == noErr && rename(made.c_str(), path.c_str()) == 0;
}

// What a loader written after Apple's OpenAL sample gets from that file: its
// client format is 16-bit PCM at the file's rate and channels, with the
// sample size copied from the file's own format -- 0 for AAC -- and a
// reserved word it never set. "the framework's status, the guest's status;
// frames read of the file's length, bits held, the loudest sample".
std::string aacClientOfNoSampleSize(const std::string& path) {
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(
        nullptr, reinterpret_cast<const UInt8*>(path.c_str()), static_cast<CFIndex>(path.size()), false);
    ExtAudioFileRef f = nullptr;
    const OSStatus opened = ExtAudioFileOpenURL(url, &f);
    CFRelease(url);
    if (opened != noErr) return "opened " + status(opened);
    AudioStreamBasicDescription file{};
    UInt32 size = sizeof file;
    ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileDataFormat, &size, &file);
    AudioStreamBasicDescription client{};
    client.mSampleRate = file.mSampleRate;
    client.mChannelsPerFrame = file.mChannelsPerFrame;
    client.mFormatID = kAudioFormatLinearPCM;
    client.mBytesPerPacket = 2 * client.mChannelsPerFrame;
    client.mFramesPerPacket = 1;
    client.mBytesPerFrame = 2 * client.mChannelsPerFrame;
    client.mBitsPerChannel = file.mBitsPerChannel;
    client.mFormatFlags = kAudioFormatFlagIsPacked | kAudioFormatFlagIsSignedInteger;
    client.mReserved = 0x21886cc0;
    const OSStatus framework =
        ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof client, &client);
    // As the bridge's _ExtAudioFileSetProperty sets it.
    AudioStreamBasicDescription given = client;
    const OSStatus guest = ios32::givePackedPCMItsSampleSize(given)
        ? ExtAudioFileSetProperty(f, kExtAudioFileProperty_ClientDataFormat, sizeof given, &given)
        : framework;
    std::string out = status(framework) + ", " + status(guest);
    if (guest == noErr) {
        AudioStreamBasicDescription held{};
        size = sizeof held;
        ExtAudioFileGetProperty(f, kExtAudioFileProperty_ClientDataFormat, &size, &held);
        SInt64 frames = 0;
        size = sizeof frames;
        ExtAudioFileGetProperty(f, kExtAudioFileProperty_FileLengthFrames, &size, &frames);
        std::vector<int16_t> samples(static_cast<size_t>(frames) * held.mChannelsPerFrame + 1);
        AudioBufferList list;
        list.mNumberBuffers = 1;
        list.mBuffers[0] = {held.mChannelsPerFrame, static_cast<UInt32>(frames) * held.mBytesPerFrame,
                            samples.data()};
        UInt32 read = static_cast<UInt32>(frames);
        const OSStatus st = ExtAudioFileRead(f, &read, &list);
        int loudest = 0;
        for (UInt32 i = 0; i < read * held.mChannelsPerFrame; ++i)
            loudest = std::max(loudest, std::abs(int(samples[i])));
        char line[128];
        snprintf(line, sizeof line, "; read %s, %u of %lld frames, %u bits, loudest %s",
                 status(st).c_str(), static_cast<unsigned>(read), static_cast<long long>(frames),
                 static_cast<unsigned>(held.mBitsPerChannel), loudest > 8000 ? "over 8000" : "8000 or less");
        out += line;
    }
    ExtAudioFileDispose(f);
    return out;
}

// The probe's Ogg file: a page header and nothing after it, as
// fw_audio_refusals.m hands it over.
const uint8_t kOggHeader[] = {
    'O', 'g', 'g', 'S', 0x00, 0x02, 0, 0, 0, 0, 0, 0, 0, 0, 0x01, 0x02, 0x03, 0x04,
    0, 0, 0, 0, 0, 0, 0, 0, 0x01, 0x1e, 0x01, 'v', 'o', 'r', 'b', 'i', 's',
};

int run() {
    hdr("what AudioToolbox on an iPhone of iOS 9 answers, as the audio bridge answers it");

    const UInt32 S = kAudioFormatFlagIsSignedInteger, P = kAudioFormatFlagIsPacked,
                 NI = kAudioFormatFlagIsNonInterleaved;
    // fw.audiofiles.format.lpcm.*: made, at the rate and frame the device holds.
    say("s16 stereo, non-interleaved, two bytes a frame",
        queueFor({44100, kAudioFormatLinearPCM, S | P | NI, 2, 1, 2, 2, 16, 0}));
    say("8.24 stereo, non-interleaved, four bytes a frame",
        queueFor({44100, kAudioFormatLinearPCM, S | P | NI | (24u << kLinearPCMFormatFlagsSampleFractionShift),
                  4, 1, 4, 2, 32, 0}));
    say("s16 mono at no rate",
        queueFor({0, kAudioFormatLinearPCM, S | P, 2, 1, 2, 1, 16, 0}));
    say("s16 stereo, interleaved", queueFor({44100, kAudioFormatLinearPCM, S | P, 4, 1, 4, 2, 16, 0}));

    // fw.audiohw.AudioSessionGetProperty.*: the guest's sizes, and 0 for no
    // property of the SDK's.
    std::string sizes;
    for (const uint32_t id : {uint32_t('chsr'), uint32_t('hwsr'), uint32_t('chbd'), uint32_t('rout'),
                              uint32_t('crar'), uint32_t('died'), uint32_t('acat'), uint32_t('mode'),
                              uint32_t('zzzz'), 0u}) {
        if (!sizes.empty()) sizes += " ";
        sizes += std::to_string(ios32::audioSessionPropertyGuestSize(id));
    }
    say("session property sizes chsr hwsr chbd rout crar died acat mode zzzz 0", sizes);

    // How many frames the hardware takes at a time for each I/O buffer a
    // guest prefers, at 44100, and what inputs at other rates are asked for.
    std::string io;
    for (const double want : {0.0, 0.001, 0.0029, 0.004, 0.005, 0.0058, 0.0065, 0.008, 0.009, 0.01, 0.0116, 0.013,
                              0.016, 0.018, 0.02, 0.0232, 0.03, 0.035, 0.04, 0.0464, 0.06, 0.08, 0.0929, 0.2, 0.5}) {
        char one[32];
        snprintf(one, sizeof one, "%s%.4f:%u", io.empty() ? "" : " ", want,
                 static_cast<unsigned>(ios32::audioIoFrames(want, 44100)));
        io += one;
    }
    say("I/O buffer frames at 44100 by preference", io);
    std::string slices;
    for (const double rate : {44100.0, 22050.0, 11025.0, 48000.0, 0.0})
        slices += (slices.empty() ? "" : " ") + std::to_string(ios32::audioSliceOfIo(1024, 44100, rate));
    say("a slice of 1024 at 44100, for 44100 22050 11025 48000 0", slices);
    {
        ios32::AudioBridge session;
        const uint32_t before = session.guestIoFrames();
        session.preferGuestIoDuration(256 / 44100.0);
        char out[96];
        snprintf(out, sizeof out, "%u, %u of %.5f s", static_cast<unsigned>(before),
                 static_cast<unsigned>(session.guestIoFrames()), session.guestIoDuration());
        say("a guest's session, then preferring 256 frames", out);
    }
    say("the hardware's side: in 0, out 0, in 1, out 1",
        std::to_string(ios32::isHardwareSide(kAudioUnitScope_Input, 0)) + " " +
            std::to_string(ios32::isHardwareSide(kAudioUnitScope_Output, 0)) + " " +
            std::to_string(ios32::isHardwareSide(kAudioUnitScope_Input, 1)) + " " +
            std::to_string(ios32::isHardwareSide(kAudioUnitScope_Output, 1)));
    packets();

    // fw.audiofiles.file.ogg.header and .garbage: what the framework says of
    // each, and what the guest is told.
    // A directory of this run's own, so that two runs at once do not write
    // each other's files.
    const char* tmp = getenv("TMPDIR");
    std::string where = std::string(tmp && *tmp ? tmp : "/tmp") + "/ios32-audiodevice-XXXXXX";
    std::vector<char> dir(where.begin(), where.end());
    dir.push_back(0);
    if (!mkdtemp(dir.data())) {
        say("a directory to write the files in", "none");
        return 1;
    }
    const std::string ogg = std::string(dir.data()) + "/header.ogg",
                      junk = std::string(dir.data()) + "/garbage.wav";
    const uint8_t garbage[64] = {0x12, 0x34, 0x56, 0x78, 0x9a, 0xbc, 0xde, 0xf0};
    auto write = [](const std::string& path, const void* bytes, size_t n) {
        FILE* fp = fopen(path.c_str(), "wb");
        if (!fp) return;
        fwrite(bytes, 1, n, fp);
        fclose(fp);
    };
    write(ogg, kOggHeader, sizeof kOggHeader);
    write(junk, garbage, sizeof garbage);
    for (const auto& [name, path] : {std::pair<const char*, std::string>{"the Ogg header", ogg},
                                     std::pair<const char*, std::string>{"the garbage", junk}}) {
        CFURLRef url = CFURLCreateFromFileSystemRepresentation(
            nullptr, reinterpret_cast<const UInt8*>(path.c_str()), static_cast<CFIndex>(path.size()), false);
        uint8_t head[4] = {0};
        FILE* fp = fopen(path.c_str(), "rb");
        const size_t n = fp ? fread(head, 1, sizeof head, fp) : 0;
        if (fp) fclose(fp);
        const bool refused = ios32::audioBytesAreOgg(head, n);
        // As the bridge's _AudioServicesCreateSystemSoundID: an Ogg file is
        // refused before the framework is asked, and any refusal is -1500.
        SystemSoundID sound = 0;
        const OSStatus made = AudioServicesCreateSystemSoundID(url, &sound);
        if (made == noErr) AudioServicesDisposeSystemSoundID(sound);
        say(std::string("a system sound of ") + name + ": the framework, the guest",
            status(made) + ", " +
                status(ios32::systemSoundStatus(refused ? kAudioFileUnsupportedFileTypeError : made)));
        AudioFileID file = nullptr;
        const OSStatus opened = AudioFileOpenURL(url, kAudioFileReadPermission, 0, &file);
        if (file) AudioFileClose(file);
        say(std::string("AudioFileOpenURL of ") + name + ": the framework, the guest",
            status(opened) + ", " + status(refused ? kAudioFileUnsupportedFileTypeError : opened));
        CFRelease(url);
    }
    unlink(ogg.c_str());
    unlink(junk.c_str());

    // fw.audiofiles.format.lpcm.bits0.44100.2: the device refuses a client
    // format of PCM that gives no sample size, 'fmt?', and so does this
    // host's framework; the bridge sets the one the frame says.
    for (const UInt32 channels : {1u, 2u}) {
        const std::string aac = std::string(dir.data()) + "/tone" + std::to_string(channels) + ".caf";
        say("an AAC file of " + std::to_string(channels) +
                " ch, client PCM of no sample size: the framework, the guest",
            writeAac(aac, channels) ? aacClientOfNoSampleSize(aac) : "not written");
        unlink(aac.c_str());
        unlink((aac + ".m4a").c_str());
    }
    rmdir(dir.data());
    return 0;
}

}  // namespace audiodeviceprobe
