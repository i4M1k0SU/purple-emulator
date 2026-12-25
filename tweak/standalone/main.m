// standalone <X.app> <host.app>: makes the bundle standalone.h describes, beside
// X.app. For a Mac, where the suite asks it what it makes.
//
// standalone --refresh <host.app> <directory>: brings every such bundle that is
// in a directory of `directory` up to the host. On a device, as the package is
// installed, that is where the system has its apps.
//
// standalone --unwrap <bundle.app>: StandaloneUnwrap, for the suite.
#import "standalone.h"

static int refresh(NSString *host, NSString *containers) {
    NSFileManager *fm = NSFileManager.defaultManager;
    int found = 0, done = 0;
    for (NSString *container in [fm contentsOfDirectoryAtPath:containers error:nil]) {
        NSString *directory = [containers stringByAppendingPathComponent:container];
        for (NSString *name in [fm contentsOfDirectoryAtPath:directory error:nil]) {
            NSString *app = [directory stringByAppendingPathComponent:name];
            if (![name.pathExtension isEqualToString:@"app"] ||
                ![fm fileExistsAtPath:StandaloneBeside(app)])
                continue;
            ++found;
            NSError *why = nil;
            if (StandaloneMake(app, host, &why))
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
        if (argc != 3) {
            fprintf(stderr, "usage: standalone <X.app> <host.app>\n"
                            "       standalone --refresh <host.app> <directory>\n"
                            "       standalone --unwrap <bundle.app>\n");
            return 2;
        }
        NSError *error = nil;
        const BOOL ok = !strcmp(argv[1], "--unwrap") ? StandaloneUnwrap(@(argv[2]), &error)
                                                     : StandaloneMake(@(argv[1]), @(argv[2]), &error);
        if (!ok) {
            fprintf(stderr, "error: %s\n", error.localizedDescription.UTF8String);
            return (int)(error.code > 0 && error.code < 100 ? error.code : 1);
        }
    }
    return 0;
}
