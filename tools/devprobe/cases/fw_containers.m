// CoreFoundation's containers over callbacks of the guest's own (behaviour):
// which of a program's retain, release, equal and hash each call on a
// CFDictionary, a CFSet, a CFBag and a CFArray runs, in what order and with
// what, and which of two equal keys the container then holds. A program keeps
// C strings, or structures of its own, in one that way, and looks them up
// with a key it has just made on its stack.
//
// A member is said by its text and its number, so that "a1" and "a2" are
// equal and not the same. Lines fw.containers.<kind>.<call>: the events, and
// what the call answered.

#import <CoreFoundation/CoreFoundation.h>
#import <objc/message.h>

#import "fw_common.h"

typedef struct {
    char text[4];
    int number;
} Member;

static NSMutableArray *g_events;
static int g_next;

static NSString *nameOf(const void *p) {
    const Member *m = p;
    return m ? [NSString stringWithFormat:@"%s%d", m->text, m->number] : @"null";
}
static const void *memberRetain(CFAllocatorRef a, const void *p) {
    [g_events addObject:[NSString stringWithFormat:@"retain %@", nameOf(p)]];
    return p;
}
// One that keeps a copy of what it is given, as strdup in a retain does. The
// copy's number is ten more.
static const void *memberCopy(CFAllocatorRef a, const void *p) {
    [g_events addObject:[NSString stringWithFormat:@"copy %@", nameOf(p)]];
    Member *made = malloc(sizeof *made);
    *made = *(const Member *)p;
    made->number += 10;
    return made;
}
static void memberRelease(CFAllocatorRef a, const void *p) {
    [g_events addObject:[NSString stringWithFormat:@"release %@", nameOf(p)]];
}
static Boolean memberEqual(const void *a, const void *b) {
    [g_events addObject:[NSString stringWithFormat:@"equal %@ %@", nameOf(a), nameOf(b)]];
    return strcmp(((const Member *)a)->text, ((const Member *)b)->text) == 0;
}
static CFHashCode memberHash(const void *p) {
    [g_events addObject:[NSString stringWithFormat:@"hash %@", nameOf(p)]];
    return (CFHashCode)((const Member *)p)->text[0];
}

static Member *make(const char *text) {
    Member *m = calloc(1, sizeof *m);
    strlcpy(m->text, text, sizeof m->text);
    m->number = ++g_next;
    return m;
}

// The events since the last line, and an answer.
static void say(DPCase *c, const char *name, NSString *answer) {
    NSMutableArray *events = [NSMutableArray array];
    for (NSString *e in g_events) [events addObject:DPJStr(e)];
    DPReport(c, name, YES, nil,
             DPJObject(@"events", DPJArray(events), @"answer", answer ? DPJStr(answer) : @"null", nil));
    [g_events removeAllObjects];
}

static NSString *pairsOf(CFDictionaryRef d) {
    const CFIndex n = CFDictionaryGetCount(d);
    const void *keys[16], *values[16];
    if (n > 16) return @"too many";
    CFDictionaryGetKeysAndValues(d, keys, values);
    NSMutableArray *out = [NSMutableArray array];
    for (CFIndex i = 0; i < n; i++) [out addObject:[NSString stringWithFormat:@"%@=%@", nameOf(keys[i]), nameOf(values[i])]];
    [out sortUsingSelector:@selector(compare:)];
    return [out componentsJoinedByString:@" "];
}
static NSString *membersOf(const void **values, CFIndex n) {
    NSMutableArray *out = [NSMutableArray array];
    for (CFIndex i = 0; i < n; i++) [out addObject:nameOf(values[i])];
    [out sortUsingSelector:@selector(compare:)];
    return [out componentsJoinedByString:@" "];
}
static NSString *setOf(CFSetRef s) {
    const void *values[16];
    const CFIndex n = CFSetGetCount(s);
    if (n > 16) return @"too many";
    CFSetGetValues(s, values);
    return membersOf(values, n);
}
static NSString *bagOf(CFBagRef b) {
    const void *values[16];
    const CFIndex n = CFBagGetCount(b);
    if (n > 16) return @"too many";
    CFBagGetValues(b, values);
    return membersOf(values, n);
}

static const CFDictionaryKeyCallBacks kKeys = {0, memberRetain, memberRelease, NULL, memberEqual, memberHash};
static const CFDictionaryKeyCallBacks kCopiedKeys = {0, memberCopy, memberRelease, NULL, memberEqual, memberHash};
static const CFDictionaryValueCallBacks kValues = {0, memberRetain, memberRelease, NULL, memberEqual};

DP_CASE(fw_containers_dictionary, behaviour) {
    g_events = [NSMutableArray array];
    g_next = 0;
#define LINE(call) "fw.containers.dictionary." call
    CFMutableDictionaryRef d = CFDictionaryCreateMutable(NULL, 0, &kKeys, &kValues);
    Member *a1 = make("a"), *a2 = make("a"), *a3 = make("a"), *b4 = make("b"), *b5 = make("b");
    Member *v6 = make("v"), *v7 = make("v"), *w8 = make("w"), *w9 = make("w");
    CFDictionarySetValue(d, a1, v6);
    say(c, LINE("set-absent"), pairsOf(d));
    say(c, LINE("get"), nameOf(CFDictionaryGetValue(d, a2)));
    say(c, LINE("get-absent"), nameOf(CFDictionaryGetValue(d, b4)));
    const void *found = NULL;
    const Boolean got = CFDictionaryGetValueIfPresent(d, a2, &found);
    say(c, LINE("get-if-present"), [NSString stringWithFormat:@"%d %@", got, nameOf(found)]);
    say(c, LINE("contains-key"), CFDictionaryContainsKey(d, a2) ? @"yes" : @"no");
    say(c, LINE("count-of-key"), [NSString stringWithFormat:@"%ld", (long)CFDictionaryGetCountOfKey(d, a3)]);
    say(c, LINE("contains-value"), CFDictionaryContainsValue(d, v7) ? @"yes" : @"no");
    say(c, LINE("contains-value-absent"), CFDictionaryContainsValue(d, w8) ? @"yes" : @"no");
    say(c, LINE("count-of-value"), [NSString stringWithFormat:@"%ld", (long)CFDictionaryGetCountOfValue(d, v7)]);
    CFDictionarySetValue(d, a2, w8);
    say(c, LINE("set-present"), pairsOf(d));
    CFDictionaryAddValue(d, a3, v7);
    say(c, LINE("add-present"), pairsOf(d));
    CFDictionaryAddValue(d, b4, v7);
    say(c, LINE("add-absent"), pairsOf(d));
    CFDictionaryReplaceValue(d, a3, w9);
    say(c, LINE("replace-present"), pairsOf(d));
    Member *c10 = make("c");
    CFDictionaryReplaceValue(d, c10, w9);
    say(c, LINE("replace-absent"), pairsOf(d));
    CFDictionaryRef copy = CFDictionaryCreateCopy(NULL, d);
    [g_events sortUsingSelector:@selector(compare:)];
    say(c, LINE("copy"), pairsOf(copy));
    say(c, LINE("copy-get"), nameOf(CFDictionaryGetValue(copy, b5)));
    CFDictionaryRemoveValue(d, b5);
    say(c, LINE("remove-present"), pairsOf(d));
    CFDictionaryRemoveValue(d, c10);
    say(c, LINE("remove-absent"), pairsOf(d));
    CFDictionaryRemoveAllValues(d);
    say(c, LINE("remove-all"), pairsOf(d));
    CFDictionarySetValue(d, a1, v6);
    [g_events removeAllObjects];
    // By a send, which on a device reaches the same container.
    // -setObject:forKey: is not sent here: it copies its key, and these are
    // no objects. See fw.containers.sends.
    typedef const void *(*Ask)(const void *, SEL, const void *);
    typedef void (*Drop)(const void *, SEL, const void *);
    say(c, LINE("objectForKey"), nameOf(((Ask)objc_msgSend)(d, @selector(objectForKey:), a3)));
    ((Drop)objc_msgSend)(d, @selector(removeObjectForKey:), a3);
    say(c, LINE("removeObjectForKey"), pairsOf(d));
    // A retain that answers a copy, and a dictionary made of two arrays with
    // an equal pair of keys in them.
    const void *keys[] = {a1, b4, a2}, *values[] = {v6, v7, w8};
    CFDictionaryRef made = CFDictionaryCreate(NULL, keys, values, 3, &kCopiedKeys, &kValues);
    say(c, LINE("create"), pairsOf(made));
    CFMutableDictionaryRef copied = CFDictionaryCreateMutableCopy(NULL, 0, made);
    [g_events sortUsingSelector:@selector(compare:)];
    say(c, LINE("create-copied"), pairsOf(copied));
    CFDictionarySetValue(copied, a3, w9);
    say(c, LINE("create-copied-set"), pairsOf(copied));
    [g_events removeAllObjects];
    CFRelease(copy);
    [g_events sortUsingSelector:@selector(compare:)];
    say(c, LINE("released"), nil);
#undef LINE
}

DP_CASE(fw_containers_set, behaviour) {
    g_events = [NSMutableArray array];
    g_next = 0;
#define LINE(call) "fw.containers.set." call
    const CFSetCallBacks callbacks = {0, memberRetain, memberRelease, NULL, memberEqual, memberHash};
    CFMutableSetRef s = CFSetCreateMutable(NULL, 0, &callbacks);
    Member *a1 = make("a"), *a2 = make("a"), *a3 = make("a"), *b4 = make("b"), *b5 = make("b"), *c6 = make("c");
    CFSetAddValue(s, a1);
    say(c, LINE("add-absent"), setOf(s));
    CFSetAddValue(s, a2);
    say(c, LINE("add-present"), setOf(s));
    say(c, LINE("get"), nameOf(CFSetGetValue(s, a2)));
    say(c, LINE("get-absent"), nameOf(CFSetGetValue(s, b4)));
    const void *found = NULL;
    const Boolean got = CFSetGetValueIfPresent(s, a3, &found);
    say(c, LINE("get-if-present"), [NSString stringWithFormat:@"%d %@", got, nameOf(found)]);
    say(c, LINE("contains"), CFSetContainsValue(s, a2) ? @"yes" : @"no");
    say(c, LINE("count-of"), [NSString stringWithFormat:@"%ld", (long)CFSetGetCountOfValue(s, a2)]);
    CFSetSetValue(s, a2);
    say(c, LINE("set-present"), setOf(s));
    CFSetSetValue(s, b4);
    say(c, LINE("set-absent"), setOf(s));
    CFSetReplaceValue(s, a3);
    say(c, LINE("replace-present"), setOf(s));
    CFSetReplaceValue(s, c6);
    say(c, LINE("replace-absent"), setOf(s));
    CFSetRef copy = CFSetCreateCopy(NULL, s);
    [g_events sortUsingSelector:@selector(compare:)];
    say(c, LINE("copy"), setOf(copy));
    say(c, LINE("copy-get"), nameOf(CFSetGetValue(copy, b5)));
    CFSetRemoveValue(s, b5);
    say(c, LINE("remove-present"), setOf(s));
    CFSetRemoveValue(s, c6);
    say(c, LINE("remove-absent"), setOf(s));
    typedef const void *(*Ask)(const void *, SEL, const void *);
    typedef BOOL (*Has)(const void *, SEL, const void *);
    typedef void (*Put)(const void *, SEL, const void *);
    say(c, LINE("member"), nameOf(((Ask)objc_msgSend)(s, @selector(member:), a1)));
    say(c, LINE("containsObject"), ((Has)objc_msgSend)(s, @selector(containsObject:), a1) ? @"yes" : @"no");
    ((Put)objc_msgSend)(s, @selector(addObject:), b5);
    say(c, LINE("addObject-absent"), setOf(s));
    ((Put)objc_msgSend)(s, @selector(addObject:), b4);
    say(c, LINE("addObject-present"), setOf(s));
    ((Put)objc_msgSend)(s, @selector(removeObject:), b4);
    say(c, LINE("removeObject"), setOf(s));
    CFSetRemoveAllValues(s);
    say(c, LINE("remove-all"), setOf(s));
    const void *values[] = {a1, b4, a2};
    CFSetRef made = CFSetCreate(NULL, values, 3, &callbacks);
    say(c, LINE("create"), setOf(made));
#undef LINE
}

DP_CASE(fw_containers_bag, behaviour) {
    g_events = [NSMutableArray array];
    g_next = 0;
#define LINE(call) "fw.containers.bag." call
    const CFBagCallBacks callbacks = {0, memberRetain, memberRelease, NULL, memberEqual, memberHash};
    CFMutableBagRef b = CFBagCreateMutable(NULL, 0, &callbacks);
    Member *a1 = make("a"), *a2 = make("a"), *a3 = make("a"), *b4 = make("b"), *b5 = make("b"), *c6 = make("c");
    CFBagAddValue(b, a1);
    say(c, LINE("add-absent"), bagOf(b));
    CFBagAddValue(b, a2);
    say(c, LINE("add-present"), bagOf(b));
    say(c, LINE("get"), nameOf(CFBagGetValue(b, a3)));
    say(c, LINE("get-absent"), nameOf(CFBagGetValue(b, b4)));
    const void *found = NULL;
    const Boolean got = CFBagGetValueIfPresent(b, a3, &found);
    say(c, LINE("get-if-present"), [NSString stringWithFormat:@"%d %@", got, nameOf(found)]);
    say(c, LINE("contains"), CFBagContainsValue(b, a3) ? @"yes" : @"no");
    say(c, LINE("count-of"), [NSString stringWithFormat:@"%ld", (long)CFBagGetCountOfValue(b, a3)]);
    CFBagSetValue(b, a3);
    say(c, LINE("set-present"), bagOf(b));
    CFBagSetValue(b, b4);
    say(c, LINE("set-absent"), bagOf(b));
    CFBagReplaceValue(b, a1);
    say(c, LINE("replace-present"), bagOf(b));
    CFBagReplaceValue(b, c6);
    say(c, LINE("replace-absent"), bagOf(b));
    CFBagRef copy = CFBagCreateCopy(NULL, b);
    [g_events sortUsingSelector:@selector(compare:)];
    say(c, LINE("copy"), bagOf(copy));
    say(c, LINE("copy-count-of"), [NSString stringWithFormat:@"%ld", (long)CFBagGetCountOfValue(copy, a2)]);
    CFBagRemoveValue(b, a2);
    say(c, LINE("remove-one-of-two"), bagOf(b));
    CFBagRemoveValue(b, a2);
    say(c, LINE("remove-last"), bagOf(b));
    CFBagRemoveValue(b, a2);
    say(c, LINE("remove-absent"), bagOf(b));
    CFBagAddValue(b, b5);
    [g_events removeAllObjects];
    CFBagRemoveAllValues(b);
    say(c, LINE("remove-all"), bagOf(b));
    const void *values[] = {a1, b4, a2};
    CFBagRef made = CFBagCreate(NULL, values, 3, &callbacks);
    say(c, LINE("create"), bagOf(made));
#undef LINE
}

DP_CASE(fw_containers_array, behaviour) {
    g_events = [NSMutableArray array];
    g_next = 0;
#define LINE(call) "fw.containers.array." call
    const CFArrayCallBacks callbacks = {0, memberRetain, memberRelease, NULL, memberEqual};
    CFMutableArrayRef a = CFArrayCreateMutable(NULL, 0, &callbacks);
    Member *a1 = make("a"), *b2 = make("b"), *a3 = make("a"), *a4 = make("a"), *c5 = make("c");
    CFArrayAppendValue(a, a1);
    CFArrayAppendValue(a, b2);
    CFArrayAppendValue(a, a3);
    [g_events removeAllObjects];
    const CFRange all = CFRangeMake(0, 3);
    say(c, LINE("contains"), CFArrayContainsValue(a, all, a4) ? @"yes" : @"no");
    say(c, LINE("contains-itself"), CFArrayContainsValue(a, all, a3) ? @"yes" : @"no");
    say(c, LINE("contains-absent"), CFArrayContainsValue(a, all, c5) ? @"yes" : @"no");
    say(c, LINE("count-of"), [NSString stringWithFormat:@"%ld", (long)CFArrayGetCountOfValue(a, all, a4)]);
    say(c, LINE("first-index"), [NSString stringWithFormat:@"%ld", (long)CFArrayGetFirstIndexOfValue(a, all, a4)]);
    say(c, LINE("last-index"), [NSString stringWithFormat:@"%ld", (long)CFArrayGetLastIndexOfValue(a, all, a4)]);
    say(c, LINE("first-index-from-one"),
        [NSString stringWithFormat:@"%ld", (long)CFArrayGetFirstIndexOfValue(a, CFRangeMake(1, 2), a4)]);
    say(c, LINE("first-index-absent"), [NSString stringWithFormat:@"%ld", (long)CFArrayGetFirstIndexOfValue(a, all, c5)]);
    const CFArrayCallBacks copying = {0, memberCopy, memberRelease, NULL, memberEqual};
    const void *values[] = {a1, b2};
    CFArrayRef made = CFArrayCreate(NULL, values, 2, &copying);
    say(c, LINE("create"), [NSString stringWithFormat:@"%@ %@", nameOf(CFArrayGetValueAtIndex(made, 0)),
                                                     nameOf(CFArrayGetValueAtIndex(made, 1))]);
    CFArrayRef copy = CFArrayCreateMutableCopy(NULL, 0, made);
    say(c, LINE("copy"), [NSString stringWithFormat:@"%@ %@", nameOf(CFArrayGetValueAtIndex(copy, 0)),
                                                   nameOf(CFArrayGetValueAtIndex(copy, 1))]);
#undef LINE
}

// The same with objects in them, whose retain, release, equal and hash the
// program's callbacks ask for themselves, and reached by sends.
@interface DPKey : NSObject <NSCopying> {
  @public
    NSString *text;
    int number;
}
@end
@implementation DPKey
- (NSString *)name { return [NSString stringWithFormat:@"%@%d", text, number]; }
- (id)copyWithZone:(NSZone *)zone {
    [g_events addObject:[NSString stringWithFormat:@"-copy %@", self.name]];
    DPKey *made = [[DPKey alloc] init];
    made->text = text;
    made->number = number + 10;
    return made;
}
- (BOOL)isEqual:(id)other {
    [g_events addObject:[NSString stringWithFormat:@"-isEqual %@ %@", self.name, [other name]]];
    return [other isKindOfClass:[DPKey class]] && [((DPKey *)other)->text isEqualToString:text];
}
- (NSUInteger)hash {
    [g_events addObject:[NSString stringWithFormat:@"-hash %@", self.name]];
    return [text characterAtIndex:0];
}
@end

static DPKey *key(NSString *text) {
    DPKey *k = [[DPKey alloc] init];
    k->text = text;
    k->number = ++g_next;
    return k;
}
static NSString *keyName(const void *p) { return p ? [(__bridge DPKey *)p name] : @"null"; }
static const void *keyRetain(CFAllocatorRef a, const void *p) {
    [g_events addObject:[NSString stringWithFormat:@"retain %@", keyName(p)]];
    return CFRetain(p);
}
static void keyRelease(CFAllocatorRef a, const void *p) {
    [g_events addObject:[NSString stringWithFormat:@"release %@", keyName(p)]];
    CFRelease(p);
}
static Boolean keyEqual(const void *a, const void *b) {
    [g_events addObject:[NSString stringWithFormat:@"equal %@ %@", keyName(a), keyName(b)]];
    return [((__bridge DPKey *)a)->text isEqualToString:((__bridge DPKey *)b)->text];
}
static CFHashCode keyHash(const void *p) {
    [g_events addObject:[NSString stringWithFormat:@"hash %@", keyName(p)]];
    return [((__bridge DPKey *)p)->text characterAtIndex:0];
}

DP_CASE(fw_containers_sends, behaviour) {
    g_events = [NSMutableArray array];
    g_next = 0;
#define LINE(call) "fw.containers.sends." call
    const CFDictionaryKeyCallBacks keys = {0, keyRetain, keyRelease, NULL, keyEqual, keyHash};
    const CFDictionaryValueCallBacks values = {0, keyRetain, keyRelease, NULL, keyEqual};
    NSMutableDictionary *d = CFBridgingRelease(CFDictionaryCreateMutable(NULL, 0, &keys, &values));
    NSString *(^pairs)(NSDictionary *) = ^(NSDictionary *of) {
        const CFIndex n = CFDictionaryGetCount((__bridge CFDictionaryRef)of);
        const void *k[16], *v[16];
        CFDictionaryGetKeysAndValues((__bridge CFDictionaryRef)of, k, v);
        NSMutableArray *out = [NSMutableArray array];
        for (CFIndex i = 0; i < n; i++) [out addObject:[NSString stringWithFormat:@"%@=%@", keyName(k[i]), keyName(v[i])]];
        [out sortUsingSelector:@selector(compare:)];
        return [out componentsJoinedByString:@" "];
    };
    DPKey *a1 = key(@"a"), *a2 = key(@"a"), *b3 = key(@"b"), *b4 = key(@"b");
    DPKey *v5 = key(@"v"), *w6 = key(@"w"), *v7 = key(@"v");
    [d setObject:v5 forKey:a1];
    say(c, LINE("setObject-forKey-absent"), pairs(d));
    say(c, LINE("objectForKey"), [[d objectForKey:a2] name]);
    say(c, LINE("objectForKey-absent"), [[d objectForKey:b3] name] ?: @"null");
    say(c, LINE("subscript"), [d[a2] name]);
    [d setObject:w6 forKey:a2];
    say(c, LINE("setObject-forKey-present"), pairs(d));
    d[b3] = v5;
    say(c, LINE("subscript-set"), pairs(d));
    say(c, LINE("allKeysForObject"), [NSString stringWithFormat:@"%lu", (unsigned long)[d allKeysForObject:v7].count]);
    say(c, LINE("allKeys"), [NSString stringWithFormat:@"%lu", (unsigned long)d.allKeys.count]);
    __block int seen = 0;
    [d enumerateKeysAndObjectsUsingBlock:^(id k, id v, BOOL *stop) { seen += [(DPKey *)k name].length && [(DPKey *)v name].length; }];
    say(c, LINE("enumerate"), [NSString stringWithFormat:@"%d", seen]);
    NSDictionary *copy = [d copy];
    [g_events sortUsingSelector:@selector(compare:)];
    say(c, LINE("copy"), pairs(copy));
    say(c, LINE("copy-objectForKey"), [[copy objectForKey:b4] name]);
    [d removeObjectForKey:b4];
    say(c, LINE("removeObjectForKey"), pairs(d));
    [d removeObjectForKey:b4];
    say(c, LINE("removeObjectForKey-absent"), pairs(d));
    [d removeAllObjects];
    say(c, LINE("removeAllObjects"), pairs(d));
    const CFSetCallBacks members = {0, keyRetain, keyRelease, NULL, keyEqual, keyHash};
    NSMutableSet *s = CFBridgingRelease(CFSetCreateMutable(NULL, 0, &members));
    NSString *(^of)(NSSet *) = ^(NSSet *set) {
        const CFIndex n = CFSetGetCount((__bridge CFSetRef)set);
        const void *v[16];
        CFSetGetValues((__bridge CFSetRef)set, v);
        NSMutableArray *out = [NSMutableArray array];
        for (CFIndex i = 0; i < n; i++) [out addObject:keyName(v[i])];
        [out sortUsingSelector:@selector(compare:)];
        return [out componentsJoinedByString:@" "];
    };
    [s addObject:a1];
    say(c, LINE("set-addObject-absent"), of(s));
    [s addObject:a2];
    say(c, LINE("set-addObject-present"), of(s));
    say(c, LINE("set-member"), [[s member:a2] name]);
    say(c, LINE("set-containsObject"), [s containsObject:a2] ? @"yes" : @"no");
    say(c, LINE("set-containsObject-absent"), [s containsObject:b3] ? @"yes" : @"no");
    [s removeObject:a2];
    say(c, LINE("set-removeObject"), of(s));
    const CFArrayCallBacks elements = {0, keyRetain, keyRelease, NULL, keyEqual};
    NSMutableArray *list = CFBridgingRelease(CFArrayCreateMutable(NULL, 0, &elements));
    [list addObject:a1];
    [list addObject:b3];
    say(c, LINE("array-addObject"), [NSString stringWithFormat:@"%lu", (unsigned long)list.count]);
    say(c, LINE("array-containsObject"), [list containsObject:a2] ? @"yes" : @"no");
    say(c, LINE("array-indexOfObject"), [NSString stringWithFormat:@"%lu", (unsigned long)[list indexOfObject:b4]]);
    say(c, LINE("array-indexOfObjectIdenticalTo"),
        [list indexOfObjectIdenticalTo:b4] == NSNotFound ? @"not found" : @"found");
    [list replaceObjectAtIndex:0 withObject:a2];
    say(c, LINE("array-replaceObjectAtIndex"), keyName((__bridge const void *)list[0]));
    [list removeObject:b4];
    say(c, LINE("array-removeObject"), [NSString stringWithFormat:@"%lu", (unsigned long)list.count]);
#undef LINE
}
