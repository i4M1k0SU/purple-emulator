// The order a directory is listed in, and what a name is made into (O5):
// each listing call's order of one set of names -- capitals and small
// letters, "9" and "10", a space, punctuation, a dot first, é composed and
// decomposed, Japanese, a directory and a symbolic link -- what readdir
// says of each entry, whether two names that differ in case alone are two
// files, whether a name made composed comes back decomposed, and what
// statfs and pathconf say of the volume.
//
// The names are made in a directory of the app's own temporary directory,
// devprobe-o5, removed first if a run that died left it and removed when
// the case is over; nothing else is written. The bundle is listed too, read
// alone. A name is said byte by byte (\u00NN for each byte past ASCII), so
// that composed and decomposed forms are told apart. A line is
// os.dir.<what>.

#import <Foundation/Foundation.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fts.h>
#include <glob.h>
#include <string.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#import "devprobe.h"

static NSString *jname(const char *p) {
    NSMutableString *s = [NSMutableString stringWithString:@"\""];
    for (const unsigned char *b = (const unsigned char *)p; *b; b++) {
        if (*b == '"' || *b == '\\') [s appendFormat:@"\\%c", *b];
        else if (*b >= 0x20 && *b < 0x7F) [s appendFormat:@"%c", *b];
        else [s appendFormat:@"\\u%04x", *b];
    }
    [s appendString:@"\""];
    return s;
}

static NSString *jnameNS(NSString *s) { return jname(s.fileSystemRepresentation); }

// The names made, in the order they are made: neither sorted nor reversed.
static const char *const kNames[] = {
    "c",          "B",       "a",        "10",       "9",       "_x",     "-y",       ".hidden", "a b",
    "\xc3\xa9",   "e\xcc\x81x", "\xe6\x97\xa5\xe6\x9c\xac", "~t", "Z1",  "b2",      "a.png",  "a.PNG",
    "\xef\xbd\x81", "\xc3\x85", "A\xcc\x8a\x62",
};

static NSString *base(void) { return [NSTemporaryDirectory() stringByAppendingPathComponent:@"devprobe-o5"]; }

// The directory with every name in it, a directory "sub" with a file in it,
// and a symbolic link "link" to "a". What each make said, in order.
static NSString *makeTree(NSString *dir) {
    [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
    NSMutableArray *made = [NSMutableArray array];
    const char *d = dir.fileSystemRepresentation;
    errno = 0;
    const int mk = mkdir(d, 0755);
    [made addObject:DPJArray(@[ @"\"mkdir\"", DPJInt(mk), DPJInt(mk ? errno : 0) ])];
    for (size_t i = 0; i < sizeof kNames / sizeof kNames[0]; i++) {
        char path[1024];
        snprintf(path, sizeof path, "%s/%s", d, kNames[i]);
        errno = 0;
        const int fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0644);
        const int e = fd < 0 ? errno : 0;
        if (fd >= 0) close(fd);
        [made addObject:DPJArray(@[ jname(kNames[i]), DPJInt(fd >= 0 ? 0 : -1), DPJInt(e) ])];
    }
    char path[1024];
    snprintf(path, sizeof path, "%s/sub", d);
    const int sub = mkdir(path, 0755);
    snprintf(path, sizeof path, "%s/sub/inner", d);
    const int inner = open(path, O_CREAT | O_EXCL | O_WRONLY, 0644);
    if (inner >= 0) close(inner);
    snprintf(path, sizeof path, "%s/link", d);
    const int link = symlink("a", path);
    [made addObject:DPJArray(@[ @"\"sub\"", DPJInt(sub), DPJInt(inner >= 0 ? 0 : -1), DPJInt(link) ])];
    return DPJArray(made);
}

static const char *typeName(unsigned char t) {
    switch (t) {
    case DT_REG: return "reg";
    case DT_DIR: return "dir";
    case DT_LNK: return "lnk";
    case DT_UNKNOWN: return "unknown";
    default: return "other";
    }
}

// readdir's entries in its order: the name, the type, the name's length and
// the record's, and whether an inode is given.
static NSString *readdirEntries(const char *d, BOOL details) {
    DIR *dir = opendir(d);
    if (!dir) return @"null";
    NSMutableArray *out = [NSMutableArray array];
    for (struct dirent *e; (e = readdir(dir));) {
        if (!details) {
            [out addObject:jname(e->d_name)];
            continue;
        }
        [out addObject:DPJArray(@[ jname(e->d_name), DPJCStr(typeName(e->d_type)), DPJUInt(e->d_namlen),
                                   DPJUInt(e->d_reclen), DPJBool(e->d_ino != 0) ])];
    }
    closedir(dir);
    return DPJArray(out);
}

static NSString *readdirREntries(const char *d) {
    DIR *dir = opendir(d);
    if (!dir) return @"null";
    NSMutableArray *out = [NSMutableArray array];
    struct dirent entry, *e = NULL;
    while (readdir_r(dir, &entry, &e) == 0 && e) [out addObject:jname(e->d_name)];
    closedir(dir);
    return DPJArray(out);
}

static NSString *scandirEntries(const char *d, int (*compar)(const struct dirent **, const struct dirent **)) {
    struct dirent **list = NULL;
    const int n = scandir(d, &list, NULL, compar);
    if (n < 0) return DPJObject(@"returned", DPJInt(n), @"errno", DPJInt(errno), nil);
    NSMutableArray *out = [NSMutableArray array];
    for (int i = 0; i < n; i++) {
        [out addObject:jname(list[i]->d_name)];
        free(list[i]);
    }
    free(list);
    return DPJArray(out);
}

static NSString *globEntries(const char *d, int flags) {
    char pattern[1024];
    snprintf(pattern, sizeof pattern, "%s/*", d);
    glob_t g;
    memset(&g, 0, sizeof g);
    const int r = glob(pattern, flags, NULL, &g);
    if (r != 0) return DPJObject(@"returned", DPJInt(r), nil);
    NSMutableArray *out = [NSMutableArray array];
    const size_t skip = strlen(d) + 1;
    for (size_t i = 0; i < g.gl_pathc; i++) [out addObject:jname(g.gl_pathv[i] + skip)];
    globfree(&g);
    return DPJArray(out);
}

static NSString *ftsEntries(const char *d) {
    char *paths[] = {(char *)d, NULL};
    FTS *fts = fts_open(paths, FTS_PHYSICAL | FTS_NOCHDIR, NULL);
    if (!fts) return @"null";
    NSMutableArray *out = [NSMutableArray array];
    for (FTSENT *e; (e = fts_read(fts));) {
        if (e->fts_level == 0) continue;
        if (e->fts_info == FTS_DP) continue;
        [out addObject:jname(e->fts_path + strlen(d) + 1)];
    }
    fts_close(fts);
    return DPJArray(out);
}

static NSString *namesOf(NSArray *strings, NSString *strip) {
    NSMutableArray *out = [NSMutableArray array];
    for (id s in strings) {
        NSString *name = [s isKindOfClass:[NSURL class]] ? [s lastPathComponent] : s;
        if (strip && [name hasPrefix:strip]) name = [name substringFromIndex:strip.length];
        [out addObject:jnameNS(name)];
    }
    return DPJArray(out);
}

DP_CASE(os_dir_order, behaviour) {
    NSString *dir = base();
    NSString *made = makeTree(dir);
    const char *d = dir.fileSystemRepresentation;
    NSFileManager *fm = [NSFileManager defaultManager];
    DPReport(c, "os.dir.made", YES, nil, made);
    DPReport(c, "os.dir.readdir", YES, nil, readdirEntries(d, YES));
    DPReport(c, "os.dir.readdir_r", YES, nil, readdirREntries(d));
    DPReport(c, "os.dir.scandir:NULL", YES, nil, scandirEntries(d, NULL));
    DPReport(c, "os.dir.scandir:alphasort", YES, nil, scandirEntries(d, alphasort));
    DPReport(c, "os.dir.glob", YES, nil, globEntries(d, 0));
    DPReport(c, "os.dir.glob:NOSORT", YES, nil, globEntries(d, GLOB_NOSORT));
    DPReport(c, "os.dir.fts", YES, nil, ftsEntries(d));
    NSError *error = nil;
    DPReport(c, "os.dir.NSFileManager.contentsOfDirectoryAtPath", YES, nil,
             namesOf([fm contentsOfDirectoryAtPath:dir error:&error], nil));
    DPReport(c, "os.dir.NSFileManager.contentsOfDirectoryAtURL", YES, nil,
             namesOf([fm contentsOfDirectoryAtURL:[NSURL fileURLWithPath:dir] includingPropertiesForKeys:nil
                                          options:0 error:&error],
                     nil));
    NSMutableArray *walked = [NSMutableArray array];
    for (NSString *p in [fm enumeratorAtPath:dir]) [walked addObject:p];
    DPReport(c, "os.dir.NSFileManager.enumeratorAtPath", YES, nil, namesOf(walked, nil));
    DPReport(c, "os.dir.NSFileManager.subpathsOfDirectoryAtPath", YES, nil,
             namesOf([fm subpathsOfDirectoryAtPath:dir error:&error], nil));
    DPReport(c, "os.dir.NSBundle.pathsForResourcesOfType:nil", YES, nil,
             namesOf([NSBundle pathsForResourcesOfType:nil inDirectory:dir], [dir stringByAppendingString:@"/"]));
    DPReport(c, "os.dir.NSBundle.pathsForResourcesOfType:png", YES, nil,
             namesOf([NSBundle pathsForResourcesOfType:@"png" inDirectory:dir], [dir stringByAppendingString:@"/"]));
    [fm removeItemAtPath:dir error:NULL];
    DPReport(c, "os.dir.removed", YES, nil, DPJObject(@"gone", DPJBool(![fm fileExistsAtPath:dir]), nil));
}

// The app's own bundle, listed and never written.
DP_CASE(os_dir_bundle, behaviour) {
    NSString *bundle = [NSBundle mainBundle].bundlePath;
    DPReport(c, "os.dir.bundle.readdir", YES, nil, readdirEntries(bundle.fileSystemRepresentation, NO));
    DPReport(c, "os.dir.bundle.contentsOfDirectoryAtPath", YES, nil,
             namesOf([[NSFileManager defaultManager] contentsOfDirectoryAtPath:bundle error:NULL], nil));
    DPReport(c, "os.dir.bundle.pathsForResourcesOfType:png", YES, nil,
             namesOf([[NSBundle mainBundle] pathsForResourcesOfType:@"png" inDirectory:nil],
                     [bundle stringByAppendingString:@"/"]));
}

// Two names that differ in case alone, and é made composed and asked for
// decomposed, and the other way round.
DP_CASE(os_dir_names, behaviour) {
    NSString *dir = base();
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:dir error:NULL];
    const char *d = dir.fileSystemRepresentation;
    mkdir(d, 0755);
    static const struct {
        const char *what;
        const char *first, *second;
    } pairs[] = {
        {"case", "Abc", "abc"},
        {"composed,decomposed", "\xc3\xa9", "e\xcc\x81"},
        {"decomposed,composed", "o\xcc\x88", "\xc3\xb6"},
        {"fullwidth,ascii", "\xef\xbc\xa1", "A"},
    };
    for (size_t i = 0; i < sizeof pairs / sizeof pairs[0]; i++) {
        char a[1024], b[1024];
        snprintf(a, sizeof a, "%s/%s", d, pairs[i].first);
        snprintf(b, sizeof b, "%s/%s", d, pairs[i].second);
        errno = 0;
        const int fa = open(a, O_CREAT | O_EXCL | O_WRONLY, 0644);
        const int ea = fa < 0 ? errno : 0;
        if (fa >= 0) close(fa);
        struct stat sa, sb;
        errno = 0;
        const int statB = stat(b, &sb);
        const int eStatB = statB ? errno : 0;
        stat(a, &sa);
        errno = 0;
        const int fb = open(b, O_CREAT | O_EXCL | O_WRONLY, 0644);
        const int eb = fb < 0 ? errno : 0;
        if (fb >= 0) close(fb);
        char line[64];
        snprintf(line, sizeof line, "os.dir.name:%s", pairs[i].what);
        DPReport(c, line, YES, nil,
                 DPJObject(@"makeFirst", DPJArray(@[ DPJInt(fa >= 0 ? 0 : -1), DPJInt(ea) ]),
                           @"statSecond", DPJArray(@[ DPJInt(statB), DPJInt(eStatB) ]),
                           @"sameFile", DPJBool(statB == 0 && sa.st_ino == sb.st_ino),
                           @"makeSecond", DPJArray(@[ DPJInt(fb >= 0 ? 0 : -1), DPJInt(eb) ]),
                           @"listed", readdirEntries(d, NO), nil));
        unlink(a);
        unlink(b);
    }
    [fm removeItemAtPath:dir error:NULL];
}

// The volume the temporary directory is on, and what pathconf says of it.
DP_CASE(os_dir_volume, behaviour) {
    NSString *tmp = NSTemporaryDirectory();
    const char *d = tmp.fileSystemRepresentation;
    struct statfs s;
    memset(&s, 0, sizeof s);
    errno = 0;
    const int r = statfs(d, &s);
    const int e = r ? errno : 0;
    const uint32_t flags = s.f_flags & (MNT_RDONLY | MNT_NOSUID | MNT_NODEV | MNT_LOCAL | MNT_JOURNALED |
                                        MNT_DOVOLFS | MNT_ROOTFS | MNT_NOEXEC | MNT_UNION | MNT_ASYNC);
    DPReport(c, "os.dir.statfs:tmp", r == 0, nil,
             DPJObject(@"returned", DPJInt(r), @"errno", DPJInt(e), @"fstypename", DPJCStr(s.f_fstypename),
                       @"bsize", DPJUInt(s.f_bsize), @"iosize", DPJInt(s.f_iosize), @"flags", DPJHex32(flags),
                       @"mntonname", DPJCStr(s.f_mntonname), @"mntfromname", DPJCStr(s.f_mntfromname),
                       @"fssubtype", DPJUInt(s.f_fssubtype), nil));
    static const struct {
        const char *name;
        int which;
    } confs[] = {{"_PC_NAME_MAX", _PC_NAME_MAX}, {"_PC_PATH_MAX", _PC_PATH_MAX}, {"_PC_LINK_MAX", _PC_LINK_MAX},
                 {"_PC_CASE_SENSITIVE", _PC_CASE_SENSITIVE}, {"_PC_CASE_PRESERVING", _PC_CASE_PRESERVING},
                 {"_PC_FILESIZEBITS", _PC_FILESIZEBITS}, {"_PC_PIPE_BUF", _PC_PIPE_BUF},
                 {"_PC_XATTR_SIZE_BITS", _PC_XATTR_SIZE_BITS}};
    NSMutableArray *out = [NSMutableArray array];
    for (size_t i = 0; i < sizeof confs / sizeof confs[0]; i++) {
        errno = 0;
        const long v = pathconf(d, confs[i].which);
        [out addObject:[NSString stringWithFormat:@"%@:%@", DPJCStr(confs[i].name),
                                                  DPJArray(@[ DPJInt(v), DPJInt(v == -1 ? errno : 0) ])]];
    }
    DPReport(c, "os.dir.pathconf:tmp", YES, nil, [NSString stringWithFormat:@"{%@}", [out componentsJoinedByString:@","]]);
}
