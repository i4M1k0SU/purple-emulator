// A library of the app's with a class in it: see own.c.
#import <Foundation/Foundation.h>

extern void devprobe_own_library_says(int number, const char *what);

@interface DPClassOfALibrary : NSObject
@end

@implementation DPClassOfALibrary
+ (void)load {
    devprobe_own_library_says(4, "load");
}
- (NSString *)description {
    return @"a library's";
}
@end

__attribute__((constructor)) static void begins(void) { devprobe_own_library_says(4, "begins"); }
__attribute__((destructor)) static void ends(void) { devprobe_own_library_says(4, "ends"); }

int classes_calls(void) {
    static int calls;
    return ++calls;
}
