// standalone <X.app> <host.app> <directory>: makes the bundle standalone.h describes
// of X.app, in `directory`. For a Mac, where the suite asks it what it makes.
//
// standalone --refresh <host.app> <directory>: brings every such bundle in
// `directory` up to the host. On a device, as the package is installed, that is the
// one that has those of the apps that are installed.
//
// standalone --sweep <directory>: StandaloneSweep, and
// standalone --unwrap <bundle.app>: StandaloneUnwrap, both for the suite.
#import "standalone.h"

static int refresh(NSString *host, NSString *directory) {
    NSFileManager *fm = NSFileManager.defaultManager;
    int found = 0, done = 0;
    for (NSString *identifier in [fm contentsOfDirectoryAtPath:directory error:nil]) {
        NSString *own = [directory stringByAppendingPathComponent:identifier];
        for (NSString *name in [fm contentsOfDirectoryAtPath:own error:nil]) {
            NSString *bundle = [own stringByAppendingPathComponent:name], *app = StandaloneGuest(bundle);
            // One whose app is gone is installd's to take away.
            if (!app || ![fm fileExistsAtPath:app]) continue;
            ++found;
            NSError *why = nil;
            if (StandaloneMake(app, host, bundle, &why))
                ++done;
            else
                fprintf(stderr, "error: %s: %s\n", name.UTF8String, why.localizedDescription.UTF8String);
        }
    }
    printf("Purple Addon: %d of %d installed 32-bit apps are up to date\n", done, found);
    return done == found ? 0 : 1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 4 && !strcmp(argv[1], "--refresh")) return refresh(@(argv[2]), @(argv[3]));
        if (argc == 3 && !strcmp(argv[1], "--sweep")) {
            printf("%lu\n", (unsigned long)StandaloneSweep(@(argv[2])));
            return 0;
        }
        const BOOL unwrap = argc == 3 && !strcmp(argv[1], "--unwrap");
        NSString *bundle = argc == 4 ? StandaloneIn(@(argv[3]), @(argv[1])) : nil;
        if (!unwrap && !bundle) {
            fprintf(stderr, "usage: standalone <X.app> <host.app> <directory>\n"
                            "       standalone --refresh <host.app> <directory>\n"
                            "       standalone --sweep <directory>\n"
                            "       standalone --unwrap <bundle.app>\n");
            return 2;
        }
        NSError *error = nil;
        const BOOL ok = unwrap ? StandaloneUnwrap(@(argv[2]), &error)
                               : StandaloneMake(@(argv[1]), @(argv[2]), bundle, &error);
        if (!ok) {
            fprintf(stderr, "error: %s\n", error.localizedDescription.UTF8String);
            return (int)(error.code > 0 && error.code < 100 ? error.code : 1);
        }
    }
    return 0;
}
