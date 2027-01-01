// Whether a copy of a value is the value.
//
//   fw.same.string.<how the string was made>    fw.same.value.<what it is>
//
// Each answer names the ways that gave the same object back, out of -copy, -initWithString:,
// +stringWithString: and -retain's own, and after a bar those that made another. What an app
// of the era stored without a reference lives on by such a copy, which is a reference to it.
// "mutable" in front says the string is one that can be changed.
#import <Foundation/Foundation.h>
#import "fw_common.h"
#import "runner.h"

static NSString *of(id one, NSArray *ways, NSArray *given) {
    NSMutableArray *const same = [NSMutableArray array], *const other = [NSMutableArray array];
    for (NSUInteger i = 0; i < ways.count; i++) [(given[i] == one ? same : other) addObject:ways[i]];
    return [NSString stringWithFormat:@"%@%@ | %@", [NSStringFromClass([one class]) rangeOfString:@"Mutable"].length ? @"mutable " : @"",
                                      [same componentsJoinedByString:@" "], [other componentsJoinedByString:@" "]];
}
static void string(DPCase *c, NSString *how, NSString *s) {
    FWTry(c, "fw.same.string.raised", ^{
        NSString *const copy = [s copy], *const again = [[NSString alloc] initWithString:s], *const with = [NSString stringWithString:s];
        NSString *const format = [[NSString alloc] initWithFormat:@"%@", s], *const property = [NSString stringWithFormat:@"%@", s];
        DPReport(c, [@"fw.same.string." stringByAppendingString:how].UTF8String, YES, nil,
                 DPJStr(of(s, @[@"copy", @"init", @"with", @"initformat", @"format"], @[copy, again, with, format, property])));
    });
}
static void value(DPCase *c, NSString *how, id v, NSArray *ways, NSArray *given) {
    DPReport(c, [@"fw.same.value." stringByAppendingString:how].UTF8String, YES, nil, DPJStr(of(v, ways, given)));
}

DP_CASE(fw_same_string, device) {
    NSString *const home = NSHomeDirectory();
    NSString *const utf = @"\u65e5\u672c\u8a9e\u306e\u6587\u5b57";
    NSMutableString *const m = [NSMutableString stringWithString:@"a string that can be changed"];
    NSData *const d = [@"bytes that are made a string of" dataUsingEncoding:NSUTF8StringEncoding];
    string(c, @"literal", @"a literal that is long enough");
    string(c, @"home", home);
    string(c, @"format", [NSString stringWithFormat:@"%@/%d and some more", home, 7]);
    string(c, @"format.wide", [NSString stringWithFormat:@"%@/%d and some more", utf, 7]);
    string(c, @"initformat", [[NSString alloc] initWithFormat:@"%@/%d and some more", home, 7]);
    string(c, @"localizedformat", [NSString localizedStringWithFormat:@"%@/%d and some more", home, 7]);
    string(c, @"append", [home stringByAppendingString:@"/Documents/html"]);
    string(c, @"append.wide", [home stringByAppendingString:utf]);
    string(c, @"appendformat", [home stringByAppendingFormat:@"/Documents/html"]);
    string(c, @"appendformat.wide", [home stringByAppendingFormat:@"/%@", utf]);
    string(c, @"component", [home stringByAppendingPathComponent:@"Documents"]);
    string(c, @"extension", [home stringByAppendingPathExtension:@"html"]);
    string(c, @"lastcomponent", [[home stringByAppendingString:@"/a last component of it"] lastPathComponent]);
    string(c, @"nolast", [[home stringByAppendingString:@"/a last component of it"] stringByDeletingLastPathComponent]);
    string(c, @"noextension", [[home stringByAppendingString:@"/a last component.html"] stringByDeletingPathExtension]);
    string(c, @"itsextension", [@"/a/file.anextensionthatislong" pathExtension]);
    string(c, @"replace", [home stringByReplacingOccurrencesOfString:@"/" withString:@"--"]);
    string(c, @"replace.none", [home stringByReplacingOccurrencesOfString:@"%%%" withString:@"--"]);
    string(c, @"replacerange", [home stringByReplacingCharactersInRange:NSMakeRange(0, 1) withString:@"--"]);
    string(c, @"trim", [@"   trimmed at both of its ends   " stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]);
    string(c, @"trim.none", [home stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]]);
    string(c, @"pad", [home stringByPaddingToLength:200 withString:@"." startingAtIndex:0]);
    string(c, @"upper", [home uppercaseString]);
    string(c, @"lower", [home lowercaseString]);
    string(c, @"capital", [home capitalizedString]);
    string(c, @"escape", [[home stringByAppendingString:@" with a space"] stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding]);
    string(c, @"unescape", [@"a%20string%20with%20spaces" stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding]);
    string(c, @"from", [home substringFromIndex:1]);
    string(c, @"from.0", [home substringFromIndex:0]);
    string(c, @"to", [home substringToIndex:home.length - 1]);
    string(c, @"range", [home substringWithRange:NSMakeRange(1, home.length - 2)]);
    string(c, @"split", [@"the first of them/the second of them" componentsSeparatedByString:@"/"][1]);
    string(c, @"join", [@[@"the first of them", @"the second of them"] componentsJoinedByString:@"/"]);
    string(c, @"utf8", [NSString stringWithUTF8String:"a string out of some bytes"]);
    string(c, @"utf8.wide", [NSString stringWithUTF8String:utf.UTF8String]);
    string(c, @"cstring", [NSString stringWithCString:"a string out of some bytes" encoding:NSASCIIStringEncoding]);
    string(c, @"data", [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding]);
    string(c, @"bytes", [[NSString alloc] initWithBytes:d.bytes length:d.length encoding:NSUTF8StringEncoding]);
    string(c, @"mutable", m);
    string(c, @"mutablecopy", [home mutableCopy]);
    string(c, @"ofmutable", [NSString stringWithString:m]);
    string(c, @"copyofmutable", [m copy]);
    string(c, @"appendtomutable", [m stringByAppendingString:@" and added to"]);
    string(c, @"description", [@{@"a key that is long": @"a value that is long"} description]);
    string(c, @"number", [@1234567890123LL stringValue]);
    string(c, @"bundle", [[NSBundle mainBundle] bundlePath]);
    string(c, @"resource", [[NSBundle mainBundle] pathForResource:@"Info" ofType:@"plist"]);
    string(c, @"localized", NSLocalizedString(@"a key nobody has written down", nil));
    string(c, @"default", ({ NSUserDefaults *const u = [NSUserDefaults standardUserDefaults]; [u setObject:@"a value that is kept" forKey:@"fw.same"]; [u stringForKey:@"fw.same"]; }));
    string(c, @"file", ({ NSString *const p = [NSTemporaryDirectory() stringByAppendingPathComponent:@"fw-same.txt"];
                          [@"what is in the file" writeToFile:p atomically:YES encoding:NSUTF8StringEncoding error:NULL];
                          [NSString stringWithContentsOfFile:p encoding:NSUTF8StringEncoding error:NULL]; }));
    string(c, @"url", [[NSURL URLWithString:@"http://example.com/a/path/of/it"] absoluteString]);
    string(c, @"urlpath", [[NSURL URLWithString:@"http://example.com/a/path/of/it"] path]);
    string(c, @"date", [[[NSDateFormatter alloc] init] stringFromDate:[NSDate date]]);

    NSArray *const a = [NSArray arrayWithObjects:@"one", @"two", nil];
    value(c, @"array", a, @[@"copy", @"init", @"with"], @[[a copy], [[NSArray alloc] initWithArray:a], [NSArray arrayWithArray:a]]);
    NSArray *const more = [a arrayByAddingObject:@"three"];
    value(c, @"array.added", more, @[@"copy"], @[[more copy]]);
    NSArray *const part = [a subarrayWithRange:NSMakeRange(0, 1)];
    value(c, @"array.part", part, @[@"copy"], @[[part copy]]);
    NSArray *const sorted = [a sortedArrayUsingSelector:@selector(compare:)];
    value(c, @"array.sorted", sorted, @[@"copy"], @[[sorted copy]]);
    NSArray *const pieces = [@"a/b/c" componentsSeparatedByString:@"/"];
    value(c, @"array.split", pieces, @[@"copy"], @[[pieces copy]]);
    NSDictionary *const t = [NSDictionary dictionaryWithObjectsAndKeys:@"one", @"1", @"two", @"2", nil];
    value(c, @"dictionary", t, @[@"copy", @"init", @"with"], @[[t copy], [[NSDictionary alloc] initWithDictionary:t], [NSDictionary dictionaryWithDictionary:t]]);
    value(c, @"dictionary.keys", t.allKeys, @[@"copy"], @[[t.allKeys copy]]);
    NSSet *const s = [NSSet setWithObjects:@"one", @"two", nil];
    value(c, @"set", s, @[@"copy", @"init", @"with"], @[[s copy], [[NSSet alloc] initWithSet:s], [NSSet setWithSet:s]]);
    value(c, @"data", d, @[@"copy", @"init", @"with"], @[[d copy], [[NSData alloc] initWithData:d], [NSData dataWithData:d]]);
    NSData *const sub = [d subdataWithRange:NSMakeRange(0, 20)];
    value(c, @"data.part", sub, @[@"copy"], @[[sub copy]]);
    NSURL *const u = [NSURL URLWithString:@"http://example.com/a"];
    value(c, @"url", u, @[@"copy"], @[[u copy]]);
    NSDate *const now = [NSDate date];
    value(c, @"date", now, @[@"copy"], @[[now copy]]);
    NSNumber *const n = [NSNumber numberWithDouble:1234.5678];
    value(c, @"number", n, @[@"copy"], @[[n copy]]);
}

// Of which kind what an initialiser answers is: the one that was asked for, or the other.
//   fw.kind.<class asked>.<how>    "<whether its copy is it>, <what comes of adding to it>"
static void kind(DPCase *c, NSString *what, id made, SEL add, id with, id key) {
    NSString *const copy = [made copy] == made ? @"its copy is it" : @"its copy is another";
    __block NSString *added = @"takes more";
    if (![made respondsToSelector:add]) added = @"does not know how to take more";
    else @try {
        if (key) [(NSMutableDictionary *)made setObject:with forKey:key];
        else if (add == @selector(appendString:)) [(NSMutableString *)made appendString:with];
        else [(NSMutableArray *)made addObject:with];
    } @catch (NSException *e) { added = [@"raises " stringByAppendingString:e.name]; }
    DPReport(c, [@"fw.kind." stringByAppendingString:what].UTF8String, YES, nil, DPJStr([NSString stringWithFormat:@"%@, %@", copy, added]));
}
static id listed(id one, ...) {
    va_list args; va_start(args, one);
    id const made = [one initWithFormat:@"%@ and %d more of them" arguments:args];
    va_end(args);
    return made;
}

DP_CASE(fw_kind_made, device) {
    NSLocale *const here = [[NSLocale alloc] initWithLocaleIdentifier:@"en_US"];
    NSString *const home = NSHomeDirectory();
    const SEL append = @selector(appendString:), add = @selector(addObject:), set = @selector(setObject:forKey:);
    id two[] = {@"one", @"two"}, keys[] = {@"1", @"2"};
    kind(c, @"string.format", [[NSString alloc] initWithFormat:@"%@ and %d more of them", home, 7], append, @"x", nil);
    kind(c, @"mutablestring.format", [[NSMutableString alloc] initWithFormat:@"%@ and %d more of them", home, 7], append, @"x", nil);
    kind(c, @"string.format.locale", [[NSString alloc] initWithFormat:@"%@ and %d more of them" locale:here, home, 7], append, @"x", nil);
    kind(c, @"mutablestring.format.locale", [[NSMutableString alloc] initWithFormat:@"%@ and %d more of them" locale:here, home, 7], append, @"x", nil);
    kind(c, @"string.format.arguments", listed([NSString alloc], home, 7), append, @"x", nil);
    kind(c, @"mutablestring.format.arguments", listed([NSMutableString alloc], home, 7), append, @"x", nil);
    kind(c, @"string.appending", [home stringByAppendingFormat:@" and %d more of them", 7], append, @"x", nil);
    kind(c, @"mutablestring.appending", [[home mutableCopy] stringByAppendingFormat:@" and %d more of them", 7], append, @"x", nil);
    kind(c, @"string.with", [NSString stringWithFormat:@"%@ and %d more of them", home, 7], append, @"x", nil);
    kind(c, @"mutablestring.with", [NSMutableString stringWithFormat:@"%@ and %d more of them", home, 7], append, @"x", nil);
    kind(c, @"string.string", [[NSString alloc] initWithString:home], append, @"x", nil);
    kind(c, @"mutablestring.string", [[NSMutableString alloc] initWithString:home], append, @"x", nil);
    kind(c, @"array.objects", [[NSArray alloc] initWithObjects:@"one", @"two", nil], add, @"x", nil);
    kind(c, @"array.none", [[NSArray alloc] initWithObjects:nil], add, @"x", nil);
    kind(c, @"array.init", [[NSArray alloc] init], add, @"x", nil);
    kind(c, @"mutablearray.objects", [[NSMutableArray alloc] initWithObjects:@"one", @"two", nil], add, @"x", nil);
    kind(c, @"mutablearray.none", [[NSMutableArray alloc] initWithObjects:nil], add, @"x", nil);
    kind(c, @"array.count", [[NSArray alloc] initWithObjects:two count:2], add, @"x", nil);
    kind(c, @"mutablearray.count", [[NSMutableArray alloc] initWithObjects:two count:2], add, @"x", nil);
    kind(c, @"array.with", [NSArray arrayWithObjects:@"one", @"two", nil], add, @"x", nil);
    kind(c, @"mutablearray.with", [NSMutableArray arrayWithObjects:@"one", @"two", nil], add, @"x", nil);
    kind(c, @"dictionary.objects", [[NSDictionary alloc] initWithObjectsAndKeys:@"one", @"1", @"two", @"2", nil], set, @"x", @"k");
    kind(c, @"dictionary.none", [[NSDictionary alloc] initWithObjectsAndKeys:nil], set, @"x", @"k");
    kind(c, @"mutabledictionary.objects", [[NSMutableDictionary alloc] initWithObjectsAndKeys:@"one", @"1", @"two", @"2", nil], set, @"x", @"k");
    kind(c, @"mutabledictionary.none", [[NSMutableDictionary alloc] initWithObjectsAndKeys:nil], set, @"x", @"k");
    kind(c, @"dictionary.count", [[NSDictionary alloc] initWithObjects:two forKeys:keys count:2], set, @"x", @"k");
    kind(c, @"mutabledictionary.count", [[NSMutableDictionary alloc] initWithObjects:two forKeys:keys count:2], set, @"x", @"k");
    kind(c, @"set.objects", [[NSSet alloc] initWithObjects:@"one", @"two", nil], add, @"x", nil);
    kind(c, @"set.none", [[NSSet alloc] initWithObjects:nil], add, @"x", nil);
    kind(c, @"mutableset.objects", [[NSMutableSet alloc] initWithObjects:@"one", @"two", nil], add, @"x", nil);
    kind(c, @"set.count", [[NSSet alloc] initWithObjects:two count:2], add, @"x", nil);
    kind(c, @"mutableset.count", [[NSMutableSet alloc] initWithObjects:two count:2], add, @"x", nil);
    kind(c, @"orderedset.objects", [[NSOrderedSet alloc] initWithObjects:@"one", @"two", nil], add, @"x", nil);
    kind(c, @"mutableorderedset.objects", [[NSMutableOrderedSet alloc] initWithObjects:@"one", @"two", nil], add, @"x", nil);
    kind(c, @"orderedset.count", [[NSOrderedSet alloc] initWithObjects:two count:2], add, @"x", nil);
    kind(c, @"mutableorderedset.count", [[NSMutableOrderedSet alloc] initWithObjects:two count:2], add, @"x", nil);
    kind(c, @"countedset.objects", [[NSCountedSet alloc] initWithObjects:@"one", @"two", nil], add, @"x", nil);
}
