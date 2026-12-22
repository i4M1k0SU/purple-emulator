// NSUserDefaults (behaviour): which keys and domains a fresh app sees -- by
// name, every value withheld, since the global domain's are the owner's --
// and what the typed getters make of a value stored as another type: a
// string read as an integer or a bool, a real read as an integer, a number
// read as a string. A save file of the era was a handful of these keys.
//
// Every key written is the app's own, named devprobe.fw.*, in the app's own
// domain, and is removed before the case ends. Lines fw.defaults.<what>.

#import "fw_common.h"

static NSString *const prefix = @"devprobe.fw.";

static NSString *key(NSString *k) { return [prefix stringByAppendingString:k]; }

DP_CASE(fw_defaults_domains, behaviour) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    FWTry(c, "fw.defaults.standardUserDefaults", ^{
        NSArray *keys = [d.dictionaryRepresentation.allKeys sortedArrayUsingSelector:@selector(compare:)];
        NSMutableArray *ours = [NSMutableArray array];
        for (NSString *k in keys)
            if (![k hasPrefix:prefix]) [ours addObject:k];
        NSString *bundle = [NSBundle mainBundle].bundleIdentifier;
        DPReport(c, "fw.defaults.standardUserDefaults", YES, nil,
                 DPJObject(@"class", FWJClass(d), @"keys", FWJStrs(ours),
                           @"volatileDomainNames", FWJStrs([d.volatileDomainNames sortedArrayUsingSelector:@selector(compare:)]),
                           @"persistentDomainKeys",
                           FWJStrs([[d persistentDomainForName:bundle].allKeys sortedArrayUsingSelector:@selector(compare:)]),
                           @"registrationDomainKeys",
                           FWJStrs([[d volatileDomainForName:NSRegistrationDomain].allKeys sortedArrayUsingSelector:@selector(compare:)]),
                           @"argumentDomainKeys",
                           FWJStrs([[d volatileDomainForName:NSArgumentDomain].allKeys sortedArrayUsingSelector:@selector(compare:)]),
                           @"globalDomainKeyCount", DPJUInt([d persistentDomainForName:NSGlobalDomain].count), nil));
    });
}

DP_CASE(fw_defaults_types, behaviour) {
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSArray *values = @[
        @"string12abc", @"12abc", @"stringYES", @"YES", @"stringy", @"y", @"stringY", @"Y", @"string1", @"1",
        @"stringtrue", @"true", @"stringno", @"no", @"string0", @"0", @"stringSpace1", @" 1", @"stringT", @"T",
        @"string1.9", @"1.9", @"string0x10", @"0x10", @"stringEmpty", @"", @"real1.9", @1.9, @"real-1.5", @(-1.5),
        @"realHuge", @1e20, @"number5", @5, @"bool", @YES, @"data", [NSData dataWithBytes:"\x01" length:1],
        @"date", DPFixedDate(), @"array", @[ @"a" ], @"dictionary", @{@"k" : @"v"}, @"stringPath", @"/tmp/x",
        @"stringTilde", @"~/x", @"stringURL", @"http://example.com/"
    ];
    for (NSUInteger i = 0; i + 1 < values.count; i += 2) {
        NSString *k = key(values[i]);
        NSString *name = [@"fw.defaults.read." stringByAppendingString:values[i]];
        id v = values[i + 1];
        FWTry(c, name.UTF8String, ^{
            [d setObject:v forKey:k];
            NSString *(^asked)(NSString * (^)(void)) = ^NSString *(NSString * (^getter)(void)) {
                @try {
                    return getter();
                } @catch (NSException *e) {
                    return DPJObject(@"raised", DPJStr(e.name), nil);
                }
            };
            DPReport(c, name.UTF8String, YES, nil,
                     DPJObject(@"class", FWJClass([d objectForKey:k]),
                               @"integer", asked(^{ return DPJInt([d integerForKey:k]); }),
                               @"float", asked(^{ return DPJDouble([d floatForKey:k]); }),
                               @"double", asked(^{ return DPJDouble([d doubleForKey:k]); }),
                               @"bool", asked(^{ return DPJBool([d boolForKey:k]); }),
                               @"string", asked(^{ return DPJStr([d stringForKey:k]); }),
                               @"array", asked(^{ return DPJBool([d arrayForKey:k] != nil); }),
                               @"dictionary", asked(^{ return DPJBool([d dictionaryForKey:k] != nil); }),
                               @"data", asked(^{ return DPJBool([d dataForKey:k] != nil); }),
                               @"stringArray", asked(^{ return DPJBool([d stringArrayForKey:k] != nil); }),
                               @"url", asked(^{
                                   NSURL *url = [d URLForKey:k];
                                   return url ? DPJStr(url.absoluteString) : @"null";
                               }),
                               nil));
            [d removeObjectForKey:k];
        });
    }
    // What the typed setters store.
    FWTry(c, "fw.defaults.setters", ^{
        NSString *b = key(@"setBool"), *n = key(@"setInteger"), *f = key(@"setFloat"), *g = key(@"setDouble"), *u = key(@"setURL");
        [d setBool:YES forKey:b];
        [d setInteger:5 forKey:n];
        [d setFloat:0.1f forKey:f];
        [d setDouble:0.1 forKey:g];
        [d setURL:[NSURL URLWithString:@"http://example.com/a"] forKey:u];
        [d setURL:[NSURL fileURLWithPath:@"/tmp/devprobe"] forKey:key(@"setFileURL")];
        id fileURL = [d objectForKey:key(@"setFileURL")];
        NSString *out = DPJObject(
            @"setBool", DPJObject(@"class", FWJClass([d objectForKey:b]), @"objCType", DPJCStr([[d objectForKey:b] objCType]), nil),
            @"setInteger", DPJObject(@"class", FWJClass([d objectForKey:n]), @"objCType", DPJCStr([[d objectForKey:n] objCType]), nil),
            @"setFloat", DPJObject(@"objCType", DPJCStr([[d objectForKey:f] objCType]), @"double", DPJDouble([d doubleForKey:f]), nil),
            @"setDouble", DPJObject(@"objCType", DPJCStr([[d objectForKey:g] objCType]), @"float", DPJDouble([d floatForKey:g]), nil),
            @"setURL", DPJObject(@"class", FWJClass([d objectForKey:u]), @"url", DPJStr([d URLForKey:u].absoluteString), nil),
            @"setFileURL", DPJObject(@"class", FWJClass(fileURL), @"string", [fileURL isKindOfClass:[NSString class]] ? DPJStr(fileURL) : @"null", nil),
            nil);
        for (NSString *k in @[ b, n, f, g, u, key(@"setFileURL") ]) [d removeObjectForKey:k];
        DPReport(c, "fw.defaults.setters", YES, nil, out);
    });
    FWTry(c, "fw.defaults.nonPropertyList", ^{
        NSString *k = key(@"object");
        NSString *raised = @"null";
        @try {
            [d setObject:[NSObject new] forKey:k];
        } @catch (NSException *e) {
            raised = DPJStr(e.name);
        }
        const BOOL stored = [d objectForKey:k] != nil;
        [d removeObjectForKey:k];
        NSString *nested = @"null";
        @try {
            [d setObject:@[ FWNull() ] forKey:k];
        } @catch (NSException *e) {
            nested = DPJStr(e.name);
        }
        const BOOL nestedStored = [d objectForKey:k] != nil;
        [d removeObjectForKey:k];
        DPReport(c, "fw.defaults.nonPropertyList", YES, nil,
                 DPJObject(@"raised", raised, @"stored", DPJBool(stored), @"nullInArray.raised", nested,
                           @"nullInArray.stored", DPJBool(nestedStored), nil));
    });
    FWTry(c, "fw.defaults.registerDefaults", ^{
        NSString *k = key(@"registered");
        [d registerDefaults:@{k : @"registered"}];
        id first = [d objectForKey:k];
        [d setObject:@"set" forKey:k];
        id second = [d objectForKey:k];
        [d removeObjectForKey:k];
        id third = [d objectForKey:k];
        [d setObject:nil forKey:k];
        id fourth = [d objectForKey:k];
        const BOOL synced = [d synchronize];
        DPReport(c, "fw.defaults.registerDefaults", YES, nil,
                 DPJObject(@"registered", DPJStr(first), @"afterSet", DPJStr(second), @"afterRemove", DPJStr(third),
                           @"afterSetNil", DPJStr(fourth), @"synchronize", DPJBool(synced), nil));
    });
    // Nothing of the case's is left.
    for (NSString *k in d.dictionaryRepresentation.allKeys)
        if ([k hasPrefix:prefix]) [d removeObjectForKey:k];
    [d synchronize];
}
