#import "script.h"

@interface NSObject (JSScript)
+ (id)scriptOfType:(NSInteger)type
           withSource:(NSString *)source
         andSourceURL:(NSURL *)sourceURL
     andBytecodeCache:(NSURL *)cache
     inVirtualMachine:(JSVirtualMachine *)machine
                error:(NSError **)error;
@end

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

id StoreScriptOfFile(NSInteger type, NSURL *file, NSURL *sourceURL, JSVirtualMachine *machine) {
    Class made = NSClassFromString(@"JSScript");
    if (![made respondsToSelector:@selector(scriptOfType:
                                               withSource:andSourceURL:andBytecodeCache:inVirtualMachine:error:)])
        return nil;
    NSString *script = [NSString stringWithContentsOfURL:file encoding:NSASCIIStringEncoding error:nil];
    NSString *ours = script ? StoreScript(script) : nil;
    if (!ours) return nil;
    return [made scriptOfType:type
                   withSource:ours
                 andSourceURL:sourceURL
             andBytecodeCache:nil
             inVirtualMachine:machine
                        error:nil];
}
