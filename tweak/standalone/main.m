// standalone <X.app> <host.app> <Out.app>: makes the bundle standalone.h
// describes, copying the app. Without Out.app it is made of X.app where it is,
// as on a device. For a Mac, where the suite asks it what it makes.
#import "standalone.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3 && argc != 4) {
            fprintf(stderr, "usage: standalone <X.app> <host.app> [<Out.app>]\n");
            return 2;
        }
        NSError *error = nil;
        const BOOL ok = argc == 3 ? StandaloneWrap(@(argv[1]), @(argv[2]), &error)
                                  : StandaloneMake(@(argv[1]), @(argv[2]), @(argv[3]), NO, &error);
        if (!ok) {
            fprintf(stderr, "error: %s\n", error.localizedDescription.UTF8String);
            return (int)(error.code > 0 && error.code < 100 ? error.code : 1);
        }
    }
    return 0;
}
