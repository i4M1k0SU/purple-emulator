#import "script.h"

NSString *StoreScript(NSString *script) {
    NSMutableString *ours = nil;
    for (NSString *name in @[ @"is32bitOnly", @"requires32bit" ])
        for (NSString *quote in @[ @"\"", @"'" ]) {
            NSString *asked = [NSString stringWithFormat:@"%@%@%@", quote, name, quote];
            if ([script rangeOfString:asked options:NSLiteralSearch].location == NSNotFound) continue;
            if (!ours) ours = [script mutableCopy];
            [ours replaceOccurrencesOfString:asked
                                  withString:[NSString stringWithFormat:@"%@-%@%@", quote, name, quote]
                                     options:NSLiteralSearch
                                       range:NSMakeRange(0, ours.length)];
        }
    return ours;
}
