#import "sign.h"

#import <CommonCrypto/CommonDigest.h>
#import <libkern/OSByteOrder.h>
#import <mach-o/fat.h>
#import <mach-o/loader.h>
#import <mach/machine.h>
#import <sys/stat.h>

#import "standalone.h"

// The parts of a signature, as the kernel's cs_blobs.h has them. Every number
// in one is big-endian.
enum : uint32_t {
    kSuperBlob = 0xfade0cc0,
    kCodeDirectory = 0xfade0c02,
    kRequirements = 0xfade0c01,
    kEntitlements = 0xfade7171,
    kEntitlementsDER = 0xfade7172,
    kCMS = 0xfade0b01,
    kSlotCodeDirectory = 0,
    kSlotRequirements = 2,
    kSlotEntitlements = 5,
    kSlotEntitlementsDER = 7,
    kSlotCMS = 0x10000,
    kAdHoc = 0x2,
    kMainBinary = 0x1,
    kAllowUnsigned = 0x10,
    kJIT = 0x20,
    // What is hashed at a time: a page of the machines this is for.
    kPage = 0x4000,
};

struct CodeDirectory {
    uint32_t magic, length, version, flags, hashOffset, identOffset, nSpecialSlots, nCodeSlots,
        codeLimit;
    uint8_t hashSize, hashType, platform, pageSize;
    uint32_t spare2, scatterOffset, teamOffset, spare3;
    uint64_t codeLimit64, execSegBase, execSegLimit, execSegFlags;
} __attribute__((packed));

static NSError *because(NSString *words) {
    return [NSError errorWithDomain:@"PurpleStandalone"
                               code:StandaloneErrorSignature
                           userInfo:@{NSLocalizedDescriptionKey : words}];
}

static void append32(NSMutableData *to, uint32_t value) {
    const uint32_t big = OSSwapHostToBigInt32(value);
    [to appendBytes:&big length:sizeof big];
}

static NSData *blob(uint32_t magic, NSData *content) {
    NSMutableData *made = [NSMutableData data];
    append32(made, magic);
    append32(made, (uint32_t)(8 + content.length));
    [made appendData:content];
    return made;
}

// -- the entitlements as DER --

static NSData *tagged(uint8_t tag, NSData *content) {
    NSMutableData *made = [NSMutableData dataWithBytes:&tag length:1];
    const NSUInteger n = content.length;
    if (n < 0x80) {
        const uint8_t one = (uint8_t)n;
        [made appendBytes:&one length:1];
    } else {
        uint8_t bytes[1 + sizeof n];
        int count = 0;
        for (NSUInteger rest = n; rest; rest >>= 8) ++count;
        bytes[0] = (uint8_t)(0x80 | count);
        for (int i = 0; i < count; ++i) bytes[1 + i] = (uint8_t)(n >> (8 * (count - 1 - i)));
        [made appendBytes:bytes length:(NSUInteger)count + 1];
    }
    [made appendData:content];
    return made;
}

static NSData *derOf(id value);

// A dictionary is the pairs of it in the order of their keys' bytes.
static NSData *derOfPairs(NSDictionary *pairs) {
    NSMutableData *all = [NSMutableData data];
    NSArray *keys = [pairs.allKeys sortedArrayUsingComparator:^(NSString *a, NSString *b) {
        const int order = strcmp(a.UTF8String, b.UTF8String);
        return order < 0 ? NSOrderedAscending : order ? NSOrderedDescending : NSOrderedSame;
    }];
    for (NSString *key in keys) {
        NSData *value = derOf(pairs[key]);
        if (!value) return nil;
        NSMutableData *pair = [derOf(key) mutableCopy];
        [pair appendData:value];
        [all appendData:tagged(0x30, pair)];
    }
    return tagged(0xb0, all);
}

static NSData *derOf(id value) {
    if ([value isKindOfClass:NSString.class])
        return tagged(0x0c, [value dataUsingEncoding:NSUTF8StringEncoding]);
    if (CFGetTypeID((__bridge CFTypeRef)value) == CFBooleanGetTypeID()) {
        const uint8_t truth = [value boolValue] ? 0xff : 0;
        return tagged(0x01, [NSData dataWithBytes:&truth length:1]);
    }
    if ([value isKindOfClass:NSNumber.class]) {
        // The fewest bytes that keep the sign.
        const int64_t n = [value longLongValue];
        uint8_t bytes[8];
        for (int i = 0; i < 8; ++i) bytes[i] = (uint8_t)((uint64_t)n >> (56 - 8 * i));
        int from = 0;
        while (from < 7 && ((bytes[from] == 0 && !(bytes[from + 1] & 0x80)) ||
                            (bytes[from] == 0xff && (bytes[from + 1] & 0x80))))
            ++from;
        return tagged(0x02, [NSData dataWithBytes:bytes + from length:(NSUInteger)(8 - from)]);
    }
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableData *all = [NSMutableData data];
        for (id one in value) {
            NSData *der = derOf(one);
            if (!der) return nil;
            [all appendData:der];
        }
        return tagged(0x30, all);
    }
    if ([value isKindOfClass:NSDictionary.class]) return derOfPairs(value);
    return nil;
}

NSData *StandaloneEntitlementsDER(NSDictionary *entitlements) {
    NSData *pairs = derOfPairs(entitlements);
    if (!pairs) return nil;
    NSMutableData *all = [derOf(@1) mutableCopy];
    [all appendData:pairs];
    return tagged(0x70, all);
}

NSDictionary *StandaloneEntitlements(NSString *identifier, NSString *directory,
                                     NSDictionary *shipped) {
    NSMutableDictionary *entitlements = [@{
        @"application-identifier" : identifier,
        // The recompiler's buffer: two views of the same pages, one to write
        // and one to run.
        @"dynamic-codesigning" : @YES,
        @"get-task-allow" : @YES,
        // A guest has the low four gigabytes to itself.
        @"com.apple.developer.kernel.extended-virtual-addressing" : @YES,
        // It is the app Game Center knows by this identifier.
        @"com.apple.developer.game-center" : @YES,
        // The devices near it, under whatever name the app has for its service.
        // The names would else have to be in the Info.plist, and in the app they
        // are encrypted.
        @"com.apple.developer.networking.multicast" : @YES,
        // The add-on's settings, which are nobody's container's: read there and
        // written in the Settings app (core/include/ios32/host_defaults.h).
        @"com.apple.security.exception.shared-preference.read-only" : @[ @"jp.i4m1k0su.purple-addon" ],
        // Its own container and a sandbox around it, which the system gives an app
        // for being where it installs them. The bundle is not there, and says so
        // as Apple's own apps do.
        @"com.apple.private.security.container-required" : @YES,
        // The app itself, which is not in the bundle: a process may read its own
        // bundle and no other. Of a path that ends in a slash it is all that is
        // under it.
        @"com.apple.security.exception.files.absolute-path.read-only" :
            @[ [directory stringByAppendingString:@"/"] ],
    } mutableCopy];
    // What is filed under its team's name for it, where the maker's other apps,
    // the person's other devices and a backup have it.
    [entitlements addEntriesFromDictionary:shipped];
    return entitlements;
}

// -- the entitlements an app came with --

// `size` bytes at `at`, or null where the file does not have them.
static const void *within(NSData *file, uint64_t at, uint64_t size) {
    return at <= file.length && size <= file.length - at ? (const uint8_t *)file.bytes + at : NULL;
}

static uint32_t big32(const void *at) {
    uint32_t value;
    memcpy(&value, at, sizeof value);
    return OSSwapBigToHostInt32(value);
}

// The property list in the signature of the 32-bit Mach-O at `start`. The file
// is whatever somebody installed, and who reads it is root.
static NSDictionary *entitlementsAt(NSData *file, uint64_t start) {
    struct mach_header header;
    const void *head = within(file, start, sizeof header);
    if (!head) return nil;
    memcpy(&header, head, sizeof header);
    if (header.magic != MH_MAGIC || header.cputype != CPU_TYPE_ARM) return nil;
    uint64_t at = start + sizeof header;
    for (uint32_t i = 0; i < header.ncmds; ++i) {
        struct linkedit_data_command command;
        const void *found = within(file, at, sizeof command);
        if (!found) return nil;
        memcpy(&command, found, sizeof command);
        if (command.cmdsize < sizeof(struct load_command)) return nil;
        if (command.cmd != LC_CODE_SIGNATURE) {
            at += command.cmdsize;
            continue;
        }
        const uint64_t signature = start + command.dataoff;
        const uint8_t *super = within(file, signature, 12);
        if (!super || big32(super) != kSuperBlob) return nil;
        const uint32_t count = big32(super + 8);
        for (uint32_t b = 0; b < count; ++b) {
            const uint8_t *index = within(file, signature + 12 + 8 * (uint64_t)b, 8);
            if (!index) return nil;
            if (big32(index) != kSlotEntitlements) continue;
            const uint64_t blobAt = signature + big32(index + 4);
            const uint8_t *entitlements = within(file, blobAt, 8);
            if (!entitlements || big32(entitlements) != kEntitlements) return nil;
            const uint32_t length = big32(entitlements + 4);
            if (length < 8 || !within(file, blobAt, length)) return nil;
            id list = [NSPropertyListSerialization
                propertyListWithData:[NSData dataWithBytes:entitlements + 8 length:length - 8]
                             options:NSPropertyListImmutable
                              format:nil
                               error:nil];
            return [list isKindOfClass:NSDictionary.class] ? list : nil;
        }
        return nil;
    }
    return nil;
}

// Those of the names in `list` that begin so and stand for one thing. A profile of
// Apple's gives an app no other, and a signature nobody vouches for may claim any.
static NSArray<NSString *> *namesIn(id list, NSString *start) {
    NSMutableOrderedSet<NSString *> *names = [NSMutableOrderedSet orderedSet];
    for (id name in [list isKindOfClass:NSArray.class] ? list : @[])
        if ([name isKindOfClass:NSString.class] && [name hasPrefix:start] && ![name containsString:@"*"])
            [names addObject:name];
    return names.array;
}

NSDictionary *StandaloneShipped(NSString *executable) {
    NSData *file = [NSData dataWithContentsOfFile:executable
                                          options:NSDataReadingMappedIfSafe
                                            error:nil];
    NSDictionary *entitlements = entitlementsAt(file, 0);
    const uint8_t *fat = within(file, 0, sizeof(struct fat_header));
    if (fat && big32(fat) == FAT_MAGIC) {
        const uint32_t slices = big32(fat + 4);
        for (uint32_t i = 0; i < slices && !entitlements; ++i) {
            const uint8_t *arch = within(
                file, sizeof(struct fat_header) + sizeof(struct fat_arch) * (uint64_t)i,
                sizeof(struct fat_arch));
            if (!arch) break;
            entitlements = entitlementsAt(file, big32(arch + offsetof(struct fat_arch, offset)));
        }
    }
    // The team's name for the app: ten characters, a full stop, and the
    // identifier.
    NSString *own = entitlements[@"application-identifier"];
    if (![own isKindOfClass:NSString.class] || [own rangeOfString:@"."].location != 10) return @{};
    NSString *team = [own substringToIndex:11];
    NSMutableDictionary *shipped = [NSMutableDictionary dictionary];
    id keychain = entitlements[@"keychain-access-groups"];
    shipped[@"keychain-access-groups"] =
        namesIn([keychain isKindOfClass:NSArray.class] ? [keychain arrayByAddingObject:own] : @[ own ], team);
    // A group of apps has a name of its own, by which Apple gives it to a team.
    NSString *const kGroups = @"com.apple.security.application-groups";
    NSArray *groups = namesIn(entitlements[kGroups], @"group.");
    if (groups.count) shipped[kGroups] = groups;
    NSString *const kStore = @"com.apple.developer.ubiquity-kvstore-identifier";
    id store = entitlements[kStore];
    shipped[kStore] = store ? namesIn(@[ store ], team).firstObject : nil;
    return shipped;
}

// -- the signature --

static NSData *hashOf(const void *bytes, size_t size) {
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes, (CC_LONG)size, digest);
    return [NSData dataWithBytes:digest length:sizeof digest];
}

BOOL StandaloneSign(NSString *path, NSString *identifier, NSDictionary *entitlements,
                    NSError **error) {
    NSMutableData *file = [NSMutableData dataWithContentsOfFile:path options:0 error:error];
    if (!file) return NO;
    NSData *xml = [NSPropertyListSerialization dataWithPropertyList:entitlements
                                                             format:NSPropertyListXMLFormat_v1_0
                                                            options:0
                                                              error:error];
    if (!xml) return NO;
    NSData *der = StandaloneEntitlementsDER(entitlements);
    struct mach_header_64 *header = file.mutableBytes;
    if (!der || file.length < sizeof *header || header->magic != MH_MAGIC_64 ||
        header->cputype != CPU_TYPE_ARM64 || header->filetype != MH_EXECUTE ||
        file.length - sizeof *header < header->sizeofcmds) {
        if (error)
            *error = because(der ? @"it is not an executable for arm64 alone"
                                 : @"an entitlement is of a kind there is none of");
        return NO;
    }

    // Where the signature goes, and what else says how large the file is.
    struct segment_command_64 *text = NULL, *linkedit = NULL;
    struct linkedit_data_command *signature = NULL;
    uint64_t firstByte = file.length;
    uint8_t *command = (uint8_t *)(header + 1), *end = command + header->sizeofcmds;
    for (uint32_t i = 0; i < header->ncmds && (size_t)(end - command) >= 8; ++i) {
        struct load_command *lc = (struct load_command *)command;
        if (lc->cmdsize < 8 || lc->cmdsize > (size_t)(end - command)) break;
        if (lc->cmd == LC_SEGMENT_64 && lc->cmdsize >= sizeof *text) {
            struct segment_command_64 *segment = (struct segment_command_64 *)command;
            if (!strncmp(segment->segname, SEG_TEXT, 16)) text = segment;
            if (!strncmp(segment->segname, SEG_LINKEDIT, 16)) linkedit = segment;
            const struct section_64 *section = (const struct section_64 *)(segment + 1);
            for (uint32_t s = 0; s < segment->nsects &&
                                 (const uint8_t *)(section + s + 1) <= command + lc->cmdsize; ++s)
                if (section[s].offset && section[s].offset < firstByte)
                    firstByte = section[s].offset;
        } else if (lc->cmd == LC_CODE_SIGNATURE && lc->cmdsize >= sizeof *signature) {
            signature = (struct linkedit_data_command *)command;
        }
        command += lc->cmdsize;
    }
    if (!text || !linkedit) {
        if (error) *error = because(@"it has no __TEXT or no __LINKEDIT");
        return NO;
    }
    if (!signature) {
        // Nobody has signed it: the command goes after the last one.
        const uint64_t at = sizeof *header + header->sizeofcmds;
        if (at + sizeof *signature > firstByte) {
            if (error) *error = because(@"it has no room for the command that names a signature");
            return NO;
        }
        signature = (struct linkedit_data_command *)((uint8_t *)header + at);
        signature->cmd = LC_CODE_SIGNATURE;
        signature->cmdsize = sizeof *signature;
        signature->dataoff = (uint32_t)((file.length + 15) & ~15ull);
        header->ncmds += 1;
        header->sizeofcmds += sizeof *signature;
    }
    const uint32_t limit = signature->dataoff;
    if (limit > ((file.length + 15) & ~15ull) || limit < linkedit->fileoff) {
        if (error) *error = because(@"its signature is not at its end");
        return NO;
    }

    NSData *requirements = blob(kRequirements, [NSMutableData dataWithLength:4]);
    NSData *asXML = blob(kEntitlements, xml), *asDER = blob(kEntitlementsDER, der);
    NSData *cms = blob(kCMS, NSData.data);
    const char *name = identifier.UTF8String;
    const uint32_t special = kSlotEntitlementsDER, pages = (limit + kPage - 1) / kPage;
    const uint32_t identOffset = sizeof(struct CodeDirectory);
    const uint32_t hashOffset =
        identOffset + (uint32_t)strlen(name) + 1 + special * CC_SHA256_DIGEST_LENGTH;
    const uint32_t directorySize = hashOffset + pages * CC_SHA256_DIGEST_LENGTH;
    const uint32_t indexSize = 12 + 5 * 8;
    const uint32_t size = indexSize + directorySize + (uint32_t)(requirements.length + asXML.length +
                                                                 asDER.length + cms.length);

    // Everything the pages say, before they are hashed.
    signature->datasize = (size + 15) & ~15u;
    linkedit->filesize = limit + signature->datasize - linkedit->fileoff;
    linkedit->vmsize = (linkedit->filesize + 0x3fff) & ~0x3fffull;
    const uint64_t textAt = text->fileoff, textSize = text->filesize;
    file.length = limit;  // no pointer into the file is good from here on

    uint64_t segment = kMainBinary;
    if ([entitlements[@"get-task-allow"] boolValue]) segment |= kAllowUnsigned;
    if ([entitlements[@"dynamic-codesigning"] boolValue]) segment |= kJIT;
    struct CodeDirectory head = {
        .magic = OSSwapHostToBigInt32(kCodeDirectory),
        .length = OSSwapHostToBigInt32(directorySize),
        .version = OSSwapHostToBigInt32(0x20400),
        .flags = OSSwapHostToBigInt32(kAdHoc),
        .hashOffset = OSSwapHostToBigInt32(hashOffset),
        .identOffset = OSSwapHostToBigInt32(identOffset),
        .nSpecialSlots = OSSwapHostToBigInt32(special),
        .nCodeSlots = OSSwapHostToBigInt32(pages),
        .codeLimit = OSSwapHostToBigInt32(limit),
        .hashSize = CC_SHA256_DIGEST_LENGTH,
        .hashType = 2,   // SHA-256
        .pageSize = 14,  // kPage
        .execSegBase = OSSwapHostToBigInt64(textAt),
        .execSegLimit = OSSwapHostToBigInt64(textSize),
        .execSegFlags = OSSwapHostToBigInt64(segment),
    };
    NSMutableData *directory = [NSMutableData dataWithBytes:&head length:sizeof head];
    [directory appendBytes:name length:strlen(name) + 1];
    // The special slots count down to the first page's. An empty one is of what
    // is not there: a bundle's Info.plist and its list of resources, which are
    // not looked at of an executable signed by itself.
    for (uint32_t slot = special; slot; --slot) {
        NSData *of = slot == kSlotRequirements      ? requirements
                     : slot == kSlotEntitlements    ? asXML
                     : slot == kSlotEntitlementsDER ? asDER
                                                    : nil;
        [directory appendData:of ? hashOf(of.bytes, of.length)
                                 : [NSMutableData dataWithLength:CC_SHA256_DIGEST_LENGTH]];
    }
    const uint8_t *code = file.bytes;
    for (uint32_t at = 0; at < limit; at += kPage)
        [directory appendData:hashOf(code + at, MIN((uint32_t)kPage, limit - at))];

    NSArray<NSData *> *blobs = @[ directory, requirements, asXML, asDER, cms ];
    const uint32_t slots[] = {kSlotCodeDirectory, kSlotRequirements, kSlotEntitlements,
                              kSlotEntitlementsDER, kSlotCMS};
    append32(file, kSuperBlob);
    append32(file, size);
    append32(file, (uint32_t)blobs.count);
    uint32_t at = indexSize;
    for (NSUInteger i = 0; i < blobs.count; ++i) {
        append32(file, slots[i]);
        append32(file, at);
        at += (uint32_t)blobs[i].length;
    }
    for (NSData *one in blobs) [file appendData:one];
    file.length = limit + ((size + 15) & ~15u);

    struct stat was;
    const BOOL known = stat(path.fileSystemRepresentation, &was) == 0;
    if (![file writeToFile:path options:NSDataWritingAtomic error:error]) return NO;
    chmod(path.fileSystemRepresentation, known ? was.st_mode & 07777 : 0755);
    return YES;
}
