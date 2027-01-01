// Part of core/src/bridge/objc_bridge.mm: what iOS 9's Foundation wrote where today's writes something else -- a data's description, a number grouped in a locale, the space before AM, the names of classes, a real in JSON, a CGFloat in braces -- and the helpers the places that put each back share. See ios32/era_text.h.
// Inside namespace ios32, as every part of the file is.

std::string eraCGFloatText(double v) {
    char b[48];
    snprintf(b, sizeof b, "%.8g", v);
    return b;
}

// U+202F in `s` made `with`, or `s` itself when it has none -- which is
// nearly always, and costs one search.
static NSString* eraWithoutNarrowSpace(NSString* s, unichar with) {
    if (![s isKindOfClass:NSString.class]) return s;
    static const unichar narrow = 0x202F;
    NSString* const find = [NSString stringWithCharacters:&narrow length:1];
    if ([s rangeOfString:find].location == NSNotFound) return s;
    return [s stringByReplacingOccurrencesOfString:find
                                        withString:[NSString stringWithCharacters:&with length:1]];
}

NSString* eraNumberText(NSString* s) { return eraWithoutNarrowSpace(s, 0x00A0); }

NSString* eraDateText(NSString* s) { return eraWithoutNarrowSpace(s, 0x0020); }

NSString* eraBytesText(const void* bytes, size_t length) {
    // Two digits a byte, a space between each group of four, and the angle
    // brackets: written into one buffer rather than formatted a byte at a
    // time, because the data described may be a whole file.
    static const char kHex[] = "0123456789abcdef";
    std::string out;
    out.reserve(2 + length * 2 + length / 4);
    out.push_back('<');
    const uint8_t* p = static_cast<const uint8_t*>(bytes);
    for (size_t i = 0; i < length; ++i) {
        if (i && i % 4 == 0) out.push_back(' ');
        out.push_back(kHex[p[i] >> 4]);
        out.push_back(kHex[p[i] & 15]);
    }
    out.push_back('>');
    return [[[NSString alloc] initWithBytes:out.data()
                                     length:out.size()
                                   encoding:NSASCIIStringEncoding] autorelease];
}

// Each class whose name a guest could be told and iOS 9 never had, with the
// name iOS 9 gave the object it stands for, measured on the iPhone 5
// (fw.foundation.classes, fw.foundation.description.*, fw.defaults.*): a short
// string is an __NSCFString there, an array of one an __NSArrayI, a date an
// __NSDate. Only names that are a class of today's and of nothing else: one
// iOS 9 also had (NSConcreteData, _NSInlineData) answers for objects iOS 9
// made otherwise as often as alike, and stays what it is.
const char* eraClassName(const char* host_name) {
    if (!host_name || !*host_name) return nullptr;
    static const struct {
        const char* host;
        const char* era;
    } kNames[] = {
        // arm64's tagged strings and dates; armv7 has no tagged pointers.
        {"NSTaggedPointerString", "__NSCFString"},
        {"__NSTaggedDate", "__NSDate"},
        // +distantPast and +distantFuture, today a class of their own.
        {"NSConstantDate", "__NSDate"},
        // The collections of one, which iOS 10 added.
        {"__NSSingleObjectArrayI", "__NSArrayI"},
        {"__NSSingleEntryDictionaryI", "__NSDictionaryI"},
        // This side's stand-ins for Foundation's own: the preferences, and a
        // mutable data whose bytes are in guest memory.
        {"Ios32UserDefaults", "NSUserDefaults"},
        {"Ios32GuestData", "NSConcreteMutableData"},
        // And the screen's fixed coordinate space, told in the guest's
        // screen; see Ios32FixedCoordinateSpace.
        {"Ios32FixedCoordinateSpace", "_UIScreenFixedCoordinateSpace"},
        // And every class the guest is handed in place of the one it asked
        // for: see substitutedClassName, whose table this is read backwards.
        // Two that stand for two classes each are told by the one an app of
        // the era was likelier to make.
        {"CAMetalLayer", "CAEAGLLayer"},
        {"Ios32MetalContext", "EAGLContext"},
        {"Ios32GLContext", "EAGLContext"},
        {"Ios32GLKView", "GLKView"},
        {"Ios32GLKBaseEffect", "GLKBaseEffect"},
        {"Ios32GLKTextureLoader", "GLKTextureLoader"},
        {"Ios32GLKTextureInfo", "GLKTextureInfo"},
        {"Ios32GameCenterViewController", "GKLeaderboardViewController"},
        {"Ios32ShareViewController", "SLComposeViewController"},
        {"Ios32MoviePlayer", "MPMoviePlayerController"},
        {"Ios32MoviePlayerViewController", "MPMoviePlayerViewController"},
        {"Ios32MediaLibrary", "MPMediaLibrary"},
        {"Ios32MediaQuery", "MPMediaQuery"},
        {"Ios32MediaPickerController", "MPMediaPickerController"},
        {"Ios32AssetsLibrary", "ALAssetsLibrary"},
        {"Ios32PhotoLibrary", "PHPhotoLibrary"},
        {"Ios32PhotoFetchResult", "PHFetchResult"},
        {"Ios32PhotoAsset", "PHAsset"},
        {"Ios32PhotoCollection", "PHCollection"},
        {"Ios32PhotoAssetCollection", "PHAssetCollection"},
        {"Ios32PhotoCollectionList", "PHCollectionList"},
        {"Ios32PhotoImageManager", "PHImageManager"},
        {"Ios32PhotoCachingImageManager", "PHCachingImageManager"},
        {"Ios32ContactStore", "CNContactStore"},
        {"Ios32EventStore", "EKEventStore"},
        {"Ios32MotionActivityManager", "CMMotionActivityManager"},
        {"Ios32StepCounter", "CMStepCounter"},
        {"Ios32Pedometer", "CMPedometer"},
        {"Ios32Altimeter", "CMAltimeter"},
        {"Ios32SpeechRecognizer", "SFSpeechRecognizer"},
        {"Ios32SiriPreferences", "INPreferences"},
        {"Ios32CloudServiceController", "SKCloudServiceController"},
        {"Ios32HomeManager", "HMHomeManager"},
        {"Ios32PopoverController", "UIPopoverController"},
        {"Ios32SplitPopover", "UIPopoverController"},
        {"Ios32SplitViewController", "UISplitViewController"},
        {"Ios32SearchDisplay", "UISearchDisplayController"},
        {"Ios32SearchResults", "UITableView"},
        {"Ios32BarGround", "UIImageView"},
        {"Ios32TextView", "UITextView"},
        {"Ios32UbiquitousKeyValueStore", "NSUbiquitousKeyValueStore"},
        {"Ios32ProcessInfo", "NSProcessInfo"},
    };
    for (const auto& n : kNames)
        if (strcmp(host_name, n.host) == 0) return n.era;
    // Three whose names are put together and not written down; see wantsClass.
    static const std::string kView = "View", kWeb = "UIWeb" + kView, kAlert = "UIAlert" + kView,
                             kSheet = "UIAction" + std::string("Sheet");
    if (strcmp(host_name, "Ios32WebView") == 0) return kWeb.c_str();
    if (strcmp(host_name, "Ios32AlertView") == 0) return kAlert.c_str();
    if (strcmp(host_name, "Ios32ActionSheet") == 0) return kSheet.c_str();
    return nullptr;
}

// -[NSData description] and the generic form of -[NSConcreteValue
// description], as iOS 9 wrote them: "<01080f16 1d>" and not
// "{length = 5, bytes = 0x01080f161d}". On the class, once for the process,
// so that a data inside an array, a dictionary or an OpenStep property list
// is described the same way when the collection describes itself -- which
// it does by asking each member, inside Foundation, where no send of the
// guest's is. An app of the era made its push token's hex from this text,
// trimming the brackets and the spaces; it is also what a guest logs and what
// one compared a signature against.
//
// NSData's own method: every class of Foundation's below it inherits it
// (_NSInlineData, NSConcreteData, NSConcreteMutableData, _NSZeroData) and a
// class that writes its own description keeps it. A value's description is
// left as it was except where it was the bytes form, a struct of no type
// Foundation names -- NSRect, NSPoint, NSSize and the rest are the value's
// own text. IOS32_ERA_DATA_TEXT=0 leaves both as they are.
//
// Only a method the class defines itself: class_getInstanceMethod would hand
// back NSObject's where a Foundation of another year moved the method, and
// that one is every object's.
static Method eraOwnMethod(Class cls, SEL sel) {
    if (!cls) return nullptr;
    unsigned count = 0;
    Method* list = class_copyMethodList(cls, &count);
    Method found = nullptr;
    for (unsigned i = 0; i < count && !found; ++i)
        if (method_getName(list[i]) == sel) found = list[i];
    free(list);
    return found;
}

static void installEraDescriptions() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char* off = getenv("IOS32_ERA_DATA_TEXT");
        if (off && strcmp(off, "0") == 0) return;
        if (Method m = eraOwnMethod(NSData.class, @selector(description))) {
            method_setImplementation(m, imp_implementationWithBlock(^NSString*(NSData* self) {
                return ios32::eraBytesText(self.bytes, self.length);
            }));
        }
        // NSConcreteValue is not in the SDK: it is the class Foundation gives
        // every value whose text is its bytes. Measured on macOS 26, it is
        // the class of such values however they are made -- by
        // +valueWithBytes:objCType: of a struct no header names, of an int or
        // a char array, by +valueWithPointer:, a struct property read by
        // key-value coding, a CATransform3D, a value read back out of a keyed
        // archive -- so its own -description is the one place that reaches
        // all of them, inside Foundation as well. A published subclass of
        // NSValue handed to the guest where it makes a value would reach only
        // those the guest makes, not the ones key-value coding, Core Animation
        // or an archive make, and would change the class and the archived
        // name the guest sees. Reading the class off a value made here would
        // take only the name out of the binary and leave the same class's
        // method replaced, so the name stays where it can be seen.
        Method vm = eraOwnMethod(objc_getClass("NSConcreteValue"), @selector(description));
        if (!vm) return;
        __block IMP was = method_getImplementation(vm);
        method_setImplementation(vm, imp_implementationWithBlock(^NSString*(NSValue* self) {
            NSString* said = ((NSString * (*)(id, SEL)) was)(self, @selector(description));
            if (![said hasPrefix:@"{length = "]) return said;
            NSUInteger size = 0;
            @try {
                NSGetSizeAndAlignment(self.objCType, &size, nullptr);
            } @catch (NSException*) {
                return said;
            }
            std::vector<uint8_t> bytes(size);
            [self getValue:bytes.data() size:size];
            return ios32::eraBytesText(bytes.data(), size);
        }));
    });
}

// The prefix this side registers the guest's classes under, for the hooks below, which have
// no bridge: a text can be asked for on any thread, and one that a session's end has reached
// must not read the session. The last one said; each is kept, a few bytes for a session.
static std::atomic<const std::string*> g_class_prefix{new std::string("ios32_")};

static void noteClassPrefix(const std::string& prefix) {
    if (*g_class_prefix.load(std::memory_order_acquire) != prefix)
        g_class_prefix.store(new std::string(prefix), std::memory_order_release);
}

// See guestVisibleClassName, whose rule for a name this is.
static std::string classNameTheGuestWrote(const std::string& mine, std::string n);

// IOS32_NAMES_IN_TEXT=0 leaves the registered names in what a framework writes.
static bool namesInTextAreTheGuests() {
    static const bool on = [] {
        const char* v = getenv("IOS32_NAMES_IN_TEXT");
        return !(v && strcmp(v, "0") == 0);
    }();
    return on;
}

// The selectors whose answer is a text about objects, written by the framework.
static bool tellsOfObjects(const char* selector) {
    static const char* const kNames[] = {
        "description",
        "debugDescription",
        "descriptionWithLocale:",
        "descriptionWithLocale:indent:",
        "componentsJoinedByString:",
        "reason",
    };
    for (const char* n : kNames)
        if (strcmp(selector, n) == 0) return true;
    return false;
}

// The text with each name in it told as the guest wrote it: one under the guest's prefix,
// wherever it stands (NSKVONotifying_ is written before it), and with `standins` one of this
// side's as well, a whole word that begins with Ios32.
static NSString* textWithNamesTold(NSString* text, bool standins) {
    if (!text) return nil;
    NSMutableString* out = nil;
    const std::string& mine = *g_class_prefix.load(std::memory_order_acquire);
    static NSCharacterSet* const outside = [[[NSCharacterSet
        characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_$"]
        invertedSet] retain];
    NSUInteger from = 0;
    for (;;) {
        NSString* const now = out ?: text;
        const NSRange hit = [now rangeOfString:@"os32" options:NSLiteralSearch
                                         range:NSMakeRange(from, now.length - from)];
        if (hit.location == NSNotFound) break;
        from = NSMaxRange(hit);
        if (!hit.location) continue;
        const NSUInteger start = hit.location - 1;
        const unichar first = [now characterAtIndex:start];
        if (first != 'i' && first != 'I') continue;
        const NSRange stop = [now rangeOfCharacterFromSet:outside options:NSLiteralSearch
                                                    range:NSMakeRange(start, now.length - start)];
        const NSRange word = NSMakeRange(start, (stop.location == NSNotFound ? now.length
                                                                             : stop.location) - start);
        const std::string name = [now substringWithRange:word].UTF8String ?: "";
        std::string told;
        if (first == 'i') {
            if (name.size() <= mine.size() || name.compare(0, mine.size(), mine) != 0) continue;
            told = classNameTheGuestWrote(mine, name);
        } else {
            if (!standins || (start && ![outside characterIsMember:[now characterAtIndex:start - 1]]))
                continue;
            const char* const era = eraClassName(name.c_str());
            if (!era) continue;
            told = era;
        }
        if (!out) out = [[text mutableCopy] autorelease];
        [out replaceCharactersInRange:word withString:@(told.c_str())];
        from = start + told.size();
    }
    return out ?: text;
}

// See objc_bridge.h. The name the text is about is told besides where it is the whole text, a
// class's description, or follows the "<" of an instance's: the launcher's application is
// known by its class alone.
void* textWithGuestNames(void* text_v, void* about_v) {
    NSString* text = (NSString*)text_v;
    if (!text || !namesInTextAreTheGuests() || ![text isKindOfClass:NSString.class]) return text_v;
    ObjCBridge* const b = about_v ? ObjCBridge::live() : nullptr;
    if (b) {
        id const about = (id)about_v;
        const bool a_class = object_isClass(about);
        Class cls = a_class ? (Class)about : object_getClass(about);
        NSString* const registered = @(class_getName(cls));
        NSString* const told = @(b->guestVisibleClassName((void*)cls).c_str());
        if (![told isEqualToString:registered]) {
            if (a_class && [text isEqualToString:registered]) return (void*)told;
            if (!a_class && [text hasPrefix:[@"<" stringByAppendingString:registered]])
                text = [text stringByReplacingCharactersInRange:NSMakeRange(1, registered.length)
                                                     withString:told];
        }
    }
    return (void*)textWithNamesTold(text, true);
}

// What NSObject says of a class and of an instance, with the guest's own name for a class of
// the guest's: a collection asks its items inside Foundation, where no send of the guest's is.
// It writes a name in quotes that has an underscore in it, which the registered one always has
// and the guest's own seldom. On the iPhone 5 a class says its name, by itself, in an array and
// through -valueForKey: (class.description, array.* of fw_own_name), and an app looks things up
// by it. The stand-ins keep their names here, where the launcher's own log asks too.
static void installGuestNamesInDescriptions() {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        if (!namesInTextAreTheGuests()) return;
        Method of_class = class_getClassMethod(NSObject.class, @selector(description));
        Method of_instance = class_getInstanceMethod(NSObject.class, @selector(description));
        if (!of_class || !of_instance) return;
        IMP const class_was = method_getImplementation(of_class);
        method_setImplementation(of_class, imp_implementationWithBlock(^NSString*(Class self) {
            const std::string& mine = *g_class_prefix.load(std::memory_order_acquire);
            const char* const name = class_getName(self);
            if (strncmp(name, mine.c_str(), mine.size()) == 0)
                return @(classNameTheGuestWrote(mine, name).c_str());
            return ((NSString * (*)(id, SEL)) class_was)((id)self, @selector(description));
        }));
        IMP const instance_was = method_getImplementation(of_instance);
        method_setImplementation(of_instance, imp_implementationWithBlock(^NSString*(id self) {
            return textWithNamesTold(
                ((NSString * (*)(id, SEL)) instance_was)(self, @selector(description)), false);
        }));
    });
}

// A value of a geometry type described as iOS 9 described it: the same text
// as the host's, each CGFloat at eight digits (ios32::eraCGFloatText); nil
// for any other value. "NSSize: {0.1, 1000000}" where today's says
// "NSSize: {0.10000000149011612, 1000000}" for the 0.1 a guest's float held.
static NSString* eraGeometryValueText(NSValue* v) {
    const char* type = v.objCType;
    if (!type) return nil;
    auto t = [](double x) { return ios32::eraCGFloatText(x); };
    // Read through -getValue:size:, which both sides have; the accessors by
    // type are UIKit's.
    double f[6] = {};
    auto read = [&](size_t count) { [v getValue:f size:count * sizeof(double)]; };
    std::string out;
    if (strcmp(type, @encode(CGPoint)) == 0) {
        read(2);
        out = "NSPoint: {" + t(f[0]) + ", " + t(f[1]) + "}";
    } else if (strcmp(type, @encode(CGSize)) == 0) {
        read(2);
        out = "NSSize: {" + t(f[0]) + ", " + t(f[1]) + "}";
    } else if (strcmp(type, @encode(CGRect)) == 0) {
        read(4);
        out = "NSRect: {{" + t(f[0]) + ", " + t(f[1]) + "}, {" + t(f[2]) + ", " + t(f[3]) + "}}";
    } else if (strcmp(type, @encode(CGAffineTransform)) == 0) {
        read(6);
        out = "CGAffineTransform: {{" + t(f[0]) + ", " + t(f[1]) + ", " + t(f[2]) + ", " + t(f[3]) +
              "}, {" + t(f[4]) + ", " + t(f[5]) + "}}";
#if TARGET_OS_IPHONE
    } else if (strcmp(type, @encode(UIEdgeInsets)) == 0) {
        read(4);
        out = "UIEdgeInsets: {" + t(f[0]) + ", " + t(f[1]) + ", " + t(f[2]) + ", " + t(f[3]) + "}";
#endif
    } else {
        return nil;
    }
    return @(out.c_str());
}

// A formatter's answer, a number's in a locale and a geometry value's
// description, as iOS 9 spelt them; `result` itself where there is nothing
// to put back. Asked by retoldResult, so only of what a guest was answered:
// the launcher's own dates and numbers are today's. A subclass of the
// guest's that answers for itself is the guest's text and is left alone
// (frameworkMethodsOfKind).
//
// A date formatter: U+202F before AM and PM, and in a pattern before the
// `a`, is a plain space (ios32::eraDateText). A number formatter and a
// number's -descriptionWithLocale:: U+202F, the grouping of French and the
// rest since CLDR 34, is U+00A0 (ios32::eraNumberText).
static id eraRetoldText(const char* selector, id receiver, id result) {
    if (!result || !receiver) return result;
    static Class const date_formatter = objc_getClass("NSDateFormatter");
    static Class const number_formatter = objc_getClass("NSNumberFormatter");
    Class cls = object_isClass(receiver) ? (Class)receiver : object_getClass(receiver);
    auto below = [&](Class kind) {
        for (Class c = cls; c; c = class_getSuperclass(c))
            if (c == kind) return true;
        return false;
    };
    if (strcmp(selector, "description") == 0) {
        if (object_isClass(receiver) || !below(NSValue.class) || below(NSNumber.class)) return result;
        // Not -description itself, whose implementation on NSConcreteValue is
        // installEraDescriptions' block and in no image; what is asked of the
        // value is its type and its bytes.
        if (!ios32::frameworkMethodsOfKind(receiver, NSValue.class,
                                           {@selector(objCType), @selector(getValue:size:)}))
            return result;
        NSString* era = eraGeometryValueText((NSValue*)receiver);
        return era ?: result;
    }
    if (![result isKindOfClass:NSString.class]) return result;
    if (strcmp(selector, "descriptionWithLocale:") == 0) {
        if (object_isClass(receiver) || !below(NSNumber.class)) return result;
        return ios32::eraNumberText(result);
    }
    const SEL sel = sel_registerName(selector);
    if (below(date_formatter)) {
        if (!object_isClass(receiver) &&
            !ios32::frameworkMethodsOfKind(receiver, date_formatter, {sel}))
            return result;
        return ios32::eraDateText(result);
    }
    if (below(number_formatter)) {
        if (!object_isClass(receiver) &&
            !ios32::frameworkMethodsOfKind(receiver, number_formatter, {sel}))
            return result;
        return ios32::eraNumberText(result);
    }
    return result;
}

// The selectors eraRetoldText answers for; see retellsResult.
static bool eraRetellsText(const char* selector) {
    static const char* const kNames[] = {
        "stringFromDate:",
        "stringFromNumber:",
        "stringForObjectValue:",
        "localizedStringFromDate:dateStyle:timeStyle:",
        "localizedStringFromNumber:numberStyle:",
        "dateFormat",
        "dateFormatFromTemplate:options:locale:",
        "descriptionWithLocale:",
        "description",
    };
    for (const char* n : kNames)
        if (strcmp(selector, n) == 0) return true;
    return false;
}

// What +[NSJSONSerialization dataWithJSONObject:options:error:] answers a
// guest: the host's own writing, with each real written as iOS 9 wrote it.
// Nil where the host's writer refused or raised, so that the send goes the
// ordinary way and refuses or raises as it always has.
//
// iOS 9 wrote a real as the number's own description -- "%.16g" for a
// double, "%.7g" for a float: 0.1 as 0.1, 1.0/3 as 0.3333333333333333, 0.1f
// as 0.1, 1e-7 as 1e-07 (fw.foundation.JSON.write.*). Today's writes
// seventeen digits of the double, 0.10000000000000001 and
// 0.10000000149011612, and a server that compared, or signed, the text a
// guest sent reads another number. Everything else the writer does --
// escapes, spacing, the order of a dictionary's keys -- was measured the
// same, and is kept by keeping the host's text: the reals are found in it
// in the order the writer wrote them, each checked to be the number in that
// place (strtod), and the whole is left as written at the first that is not.
static NSData* eraJSONData(id object, NSUInteger options) {
    if (!object) return nil;
    NSData* written = nil;
    @try {
        written = [NSJSONSerialization dataWithJSONObject:object options:options error:nil];
    } @catch (NSException*) {
        return nil;
    }
    if (!written) return nil;
    const char* off = getenv("IOS32_ERA_JSON_REALS");
    // A guest of iOS 9 has no sorted keys to ask for (iOS 11's), but a bit is
    // a bit: with it set the order below is not the writer's.
    if ((off && strcmp(off, "0") == 0) || (options & 2u)) return written;
    // A real's description is kept as its text, copied in the call that
    // makes it, and never as the string: a dictionary is walked by
    // -enumerateKeysAndObjectsUsingBlock:, which runs each call of its block
    // inside a pool of its own, and the string made there is freed when the
    // call returns -- before the text below is written. Only a description
    // short enough to be a tagged pointer (0.1, 0.5) outlived it; a time in
    // seconds or a third took the host down in -length.
    struct Leaf {
        bool real;
        double value;
        std::string text;
    };
    std::vector<Leaf> leaves;
    bool any_real = false;
    std::function<void(id, int)> walk = [&](id o, int depth) {
        if (depth > 512) return;
        if ([o isKindOfClass:NSDictionary.class]) {
            [(NSDictionary*)o enumerateKeysAndObjectsUsingBlock:^(id, id v, BOOL*) {
                walk(v, depth + 1);
            }];
        } else if ([o isKindOfClass:NSArray.class]) {
            for (id v in (NSArray*)o) walk(v, depth + 1);
        } else if ([o isKindOfClass:NSNumber.class]) {
            // true and false are words, not numbers.
            if (CFGetTypeID((CFTypeRef)o) == CFBooleanGetTypeID()) return;
            const char* t = [(NSNumber*)o objCType];
            const bool real = ![o isKindOfClass:NSDecimalNumber.class] && t &&
                              (t[0] == 'f' || t[0] == 'd');
            std::string text;
            if (real) {
                const char* utf8 = [[o description] UTF8String];
                if (utf8) text = utf8;
            }
            leaves.push_back({real, [(NSNumber*)o doubleValue], std::move(text)});
            any_real = any_real || real;
        }
    };
    walk(object, 0);
    if (!any_real) return written;
    const char* p = static_cast<const char*>(written.bytes);
    const size_t n = written.length;
    std::string out;
    out.reserve(n);
    size_t leaf = 0;
    for (size_t i = 0; i < n;) {
        const char c = p[i];
        if (c == '"') {
            size_t j = i + 1;
            while (j < n && p[j] != '"') j += p[j] == '\\' ? 2 : 1;
            j = std::min(j + 1, n);
            out.append(p + i, j - i);
            i = j;
            continue;
        }
        if (c == '-' || (c >= '0' && c <= '9')) {
            size_t j = i + 1;
            while (j < n && strchr("0123456789.eE+-", p[j]) && p[j]) ++j;
            if (leaf >= leaves.size()) return written;
            const Leaf& l = leaves[leaf++];
            const std::string token(p + i, j - i);
            if (l.real) {
                if (strtod(token.c_str(), nullptr) != l.value || l.text.empty()) return written;
                out += l.text;
            } else {
                out += token;
            }
            i = j;
            continue;
        }
        out.push_back(c);
        ++i;
    }
    if (leaf != leaves.size()) return written;
    return [NSData dataWithBytes:out.data() length:out.size()];
}
