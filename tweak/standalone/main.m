// standalone <X.app> <host.app> <Out.app>: makes the bundle standalone.h
// describes, copying the app. For a Mac, where the suite asks it what it makes.
#import "standalone.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 4) {
            fprintf(stderr, "usage: standalone <X.app> <host.app> <Out.app>\n");
            return 2;
        }
        NSError *error = nil;
        if (!StandaloneMake(@(argv[1]), @(argv[2]), @(argv[3]), NO, &error)) {
            fprintf(stderr, "error: %s\n", error.localizedDescription.UTF8String);
            return (int)(error.code > 0 && error.code < 100 ? error.code : 1);
        }
    }
    return 0;
}
