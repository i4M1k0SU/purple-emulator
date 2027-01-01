// Part of core/src/bridge/objc_bridge.mm: ObjCBridge::msgSendBody, 5 of 9: sends answered here, from +[NSBundle mainBundle] on.
    // +[NSBundle mainBundle] is the guest's idea of where it lives, and every
    // resource path it builds comes from it. The host's real main bundle is
    // the launcher's, whose root holds every app at once; handing the guest a
    // bundle rooted at its own directory is what keeps one guest's resources
    // from answering another's lookups. Everything else about NSBundle then
    // works unchanged, because what comes back is a real bundle.
    if (!guest_bundle_path_.empty()) guestBundle();
    // Every arm below is keyed on the selector's name, so the names are asked
    // for once, as a bit; see CachedSel::kLateCase.
    if (!guest_bundle_path_.empty() && (cs.more & CachedSel::kLateCase)) {
        // A resource lookup the guest makes for itself, answered from the
        // .lproj its own bundle should be read in. NSBundle would otherwise
        // decide that, and it decides using the languages the *host* declares
        // support for -- the launcher is localised into nothing at all, so a
        // Japanese app on a Japanese phone was handed its English artwork.
        if (receiver == (id)guest_bundle_ &&
            strcmp(sel_name, "pathForResource:ofType:") == 0) {
            NSString* name = (NSString*)objectFor(cpu.r[2]);
            NSString* type = (NSString*)objectFor(cpu.r[3]);
            // An empty name with no type is the resource directory itself. A
            // game framework of 2009 takes its whole resource root from
            // [[NSBundle mainBundle] pathForResource:@"" ofType:nil] and keeps
            // it up to and including its last '/'. iPhone OS 3 answered with a
            // path inside the bundle's directory; today's NSBundle answers nil,
            // the root became "", every file was opened relative to the
            // launcher's working directory, and a font that never loaded was
            // used. Answered as the directory with a '/' after it, which is
            // the smallest answer whose directory is the bundle's.
            if ([name isKindOfClass:NSString.class] && !name.length &&
                (!type || ([type isKindOfClass:NSString.class] && !type.length))) {
                NSString* root = ((NSBundle*)guest_bundle_).resourcePath;
                ++messages_;
                returnToGuest(interpreter, handleFor(root.length
                    ? [guestShortPath(root) stringByAppendingString:@"/"] : nil));
                result.handled = true;
                return result;
            }
            // A nil name is a question with an answer: see guestResource. Only
            // a nil the guest sent -- a word that names no object this side
            // knows is not one, and is answered nil as it was.
            ++messages_;
            returnToGuest(interpreter, handleFor(name || !cpu.r[2] ? guestResource(name, type)
                                                               : nil));
            result.handled = true;
            return result;
        }
        // What the guest's bundle says of itself. The bundle would answer
        // with its Info.plist folded for the device this process is on -- a
        // phone -- and an iPad app is told it is on an iPad: the keys it
        // wrote as `key~ipad` were gone from the answer, and the ones under
        // `key~iphone` stood where the iPad had nothing. Answered from the
        // file folded for the guest's own device; see guestInfoDictionary.
        if (receiver == (id)guest_bundle_ && !stret &&
            strcmp(sel_name, "infoDictionary") == 0) {
            ++messages_;
            returnToGuest(interpreter, handleFor(guestInfoDictionary()));
            result.handled = true;
            return result;
        }
        if (receiver == (id)guest_bundle_ && !stret &&
            strcmp(sel_name, "objectForInfoDictionaryKey:") == 0) {
            ++messages_;
            returnToGuest(interpreter, handleFor(guestInfoValue(objectFor(cpu.r[2]))));
            result.handled = true;
            return result;
        }
        // Whether the code of the guest's bundle, or of a framework it embeds,
        // is loaded or can be. It is, from before the guest's first
        // instruction; the host's NSBundle finds an armv7 executable and
        // answers that it cannot be. The error, where one is asked for, is
        // left as it stands, as an iPhone 5 leaves it.
        if (!stret && !super &&
            (strcmp(sel_name, "load") == 0 || strcmp(sel_name, "isLoaded") == 0 ||
             strcmp(sel_name, "loadAndReturnError:") == 0 ||
             strcmp(sel_name, "preflightAndReturnError:") == 0) &&
            classDescendsFrom(receiverNativeClass(), [NSBundle class]) && bundleIsLoadedHere(receiver)) {
            ++messages_;
            returnToGuest(interpreter, 1);
            result.handled = true;
            return result;
        }
        // A class asked of the guest's bundle by name. NSBundle answers from
        // the classes its executable defines, and this bundle has no
        // executable it loaded -- the guest's classes are registered here
        // under names of this bridge's making -- so it answered nil for every
        // one. A guest that builds each page from a class named in a list puts
        // that nil into an array and raises. Answered from the guest's own
        // classes and nothing else: a framework's class is not in the guest's
        // bundle either.
        if (receiver == (id)guest_bundle_ && !stret &&
            strcmp(sel_name, "classNamed:") == 0) {
            NSString* name = (NSString*)objectFor(cpu.r[2]);
            void* cls = nullptr;
            if ([name isKindOfClass:[NSString class]] && name.length)
                cls = classForGuestName(name.UTF8String);
            ++messages_;
            returnToGuest(interpreter, cls ? handleFor(cls) : 0u);
            result.handled = true;
            return result;
        }
        // And the strings, for the same reason and from the same .lproj.
        //
        // NSLocalizedString comes through here, and answering it was left to
        // NSBundle -- which chooses the localisation from the languages the
        // *process* declares support for, not from the ones the guest's own
        // bundle contains. The launcher's list is not the guest's, so a guest
        // came up in English on a Japanese phone while its ja.lproj sat unread
        // beside the English one. The artwork was already answered from the
        // right directory by guestResource above; this is the other half.
        //
        // Read out of the file rather than asked of a second NSBundle: a
        // bundle opened on the .lproj would make the same process-wide
        // decision one level down.
        if (receiver == (id)guest_bundle_ && !stret &&
            strcmp(sel_name, "localizedStringForKey:value:table:") == 0) {
            NSString* key = (NSString*)objectFor(cpu.r[2]);
            NSString* fallback = (NSString*)objectFor(cpu.r[3]);
            NSString* table = (NSString*)objectFor(memory_.read<uint32_t>(cpu.sp()));
            NSString* answer = guestLocalizedString(key, table);
            if (!answer) answer = fallback.length ? fallback : key;
            ++messages_;
            returnToGuest(interpreter, handleFor(answer));
            result.handled = true;
            return result;
        }
        // The URL form of the same lookup with no name: the same answer, as a
        // file URL. With a name it is NSBundle's own send, shortened on its
        // way back (retoldResult); with none the localisation would not be
        // asked first, and (nil, nil) would be today's nil.
        if (receiver == (id)guest_bundle_ && !cpu.r[2] &&
            strcmp(sel_name, "URLForResource:withExtension:") == 0) {
            NSString* path = guestResource(nil, (NSString*)objectFor(cpu.r[3]));
            ++messages_;
            returnToGuest(interpreter, handleFor(path ? [NSURL fileURLWithPath:path] : nil));
            result.handled = true;
            return result;
        }
        // Where the bundle says it is, said the short way. NSBundle standardises
        // the path it was opened with and would answer with the long one, which
        // is the answer a guest that puts paths in fixed buffers cannot hold:
        // see setGuestBundlePath. The two lookups that name a file are
        // shortened at their source in guestResource, so what a guest
        // concatenates and what it is handed ready-made start with the same
        // prefix.
        //
        // -pathForResource:ofType:inDirectory:, its forLocalization: form and
        // the lists are not here, because their later arguments are on the
        // guest's stack and nothing about them needs reading by hand: the
        // send goes to NSBundle as it is and the answer is shortened on its
        // way back. See retoldResult. They were once left long, as working
        // paths nothing truncated -- until a guest cut the bundle path's
        // length off the front of one.
        if (receiver == (id)guest_bundle_ && !guest_bundle_short_.empty()) {
            NSBundle* gb = (NSBundle*)guest_bundle_;
            id answer = nil;
            // And the executable's path and the URL forms, under the same
            // link. A guest can save to "the executable's parent's parent, then
            // Documents" -- the app's own Documents on a phone, because the
            // bundle sits in the app's own container. The long answer's
            // parent's parent is the directory every guest bundle lives in,
            // so its Documents was every guest's: a guest could read another's
            // save file of the same name as its own, take a name's bytes for
            // a count of profiles and allocate until the heap ran out.
            id url_answer = nil;
            if (strcmp(sel_name, "resourcePath") == 0) {
                answer = guestShortPath(gb.resourcePath);
            } else if (strcmp(sel_name, "bundlePath") == 0) {
                answer = guestShortPath(gb.bundlePath);
            } else if (strcmp(sel_name, "executablePath") == 0) {
                answer = guestShortPath(gb.executablePath);
            } else if (strcmp(sel_name, "bundleURL") == 0) {
                url_answer = [NSURL fileURLWithPath:guestShortPath(gb.bundlePath) isDirectory:YES];
            } else if (strcmp(sel_name, "resourceURL") == 0) {
                url_answer = [NSURL fileURLWithPath:guestShortPath(gb.resourcePath) isDirectory:YES];
            } else if (strcmp(sel_name, "executableURL") == 0) {
                url_answer = [NSURL fileURLWithPath:guestShortPath(gb.executablePath) isDirectory:NO];
            }
            if (url_answer) answer = url_answer;
            if (answer) {
                ++messages_;
                // NSBundle's of the era kept each of these.
                returnToGuest(interpreter, handleFor(theSameAgain(sel_name, answer)));
                result.handled = true;
                return result;
            }
        }
        // The classes the next few arms compare the receiver against, looked
        // up once. These comparisons come before any selector test, so every
        // send that reached this far paid five lookups by name through dyld's
        // class table -- a guest's search threads can make that a tenth of the
        // time they spend sending.
        static const id bundle_class = (id)objc_getClass("NSBundle");
        // +[NSBundle bundleForClass:] asked about a class this side
        // synthesised answers with the launcher's own bundle, because that is
        // where the class really lives -- and an SDK compiled into the guest
        // then reads the launcher's Info.plist and finds none of its keys.
        // VMobSDK raised on exactly that: "Authorization key or site ID were
        // not set in the app's plist", with both sitting in the guest's.
        if (receiver == bundle_class &&
            strcmp(sel_name, "bundleForClass:") == 0 && guest_bundle_) {
            id asked = (id)objectFor(cpu.r[2]);
            const void* ac = asked ? nativeClassOf(asked) : nullptr;
            bool ours = false;
            if (asked && isRegisteredClass(asked)) {
                // A class of the guest's is one this bridge made a name for.
                const char* n = class_getName((Class)asked);
                ours = n && strncmp(n, classPrefix().c_str(),
                                    classPrefix().size()) == 0;
            }
            (void)ac;
            if (ours) {
                // A class an embedded framework defines lives in that
                // framework's bundle, which is where a framework keeps its
                // nibs, its models and its .bundle of resources -- and where
                // SVProgressHUD and its kind look for them, by
                // [NSBundle bundleForClass:[self class]]. Answering the app's
                // bundle for those sent them looking in the wrong directory.
                id answer = (id)guest_bundle_;
                auto sg = synthesised_guest_.find((const void*)asked);
                if (sg != synthesised_guest_.end()) {
                    if (void* fw = frameworkBundleHolding(sg->second)) answer = (id)fw;
                }
                // Said, because the send itself is answered here and leaves no
                // line of its own: which bundle a class was given is the whole
                // question when a resource beside it is then not found.
                if (trace_out_ < traceLimit()) {
                    NSLog(@"ios32:    [NSBundle bundleForClass:%s] -> %@ (class_t %#x)",
                          class_getName((Class)asked), [(NSBundle*)answer bundlePath],
                          sg != synthesised_guest_.end() ? sg->second : 0u);
                }
                returnToGuest(interpreter, handleFor((void*)answer));
                result.handled = true;
                return result;
            }
            // And asked about no class at all, or about one that lives in
            // the launcher's own binary. Foundation answers the main bundle
            // for the first, and for the second the main bundle again or, in a
            // standalone app, the host's own. The launcher is the main bundle:
            // an engine that builds its read-only path out of
            // `[[NSBundle bundleForClass:nil] executablePath]` then opened
            // every one of its files beside the launcher's executable, and
            // found none. The main bundle a guest means is its own, which is
            // what +mainBundle answers below. A class of a system framework
            // is left to the real answer, which is that framework's.
            NSBundle* of = object_isClass(asked) ? [NSBundle bundleForClass:(Class)asked] : nil;
            if (!asked || of == NSBundle.mainBundle || of == hostBundle()) {
                if (trace_out_ < traceLimit()) {
                    NSLog(@"ios32:    [NSBundle bundleForClass:%s] -> the guest's own bundle, "
                          @"where Foundation's answer is the launcher's",
                          asked ? class_getName((Class)asked) : "nil");
                }
                returnToGuest(interpreter, handleFor(guest_bundle_));
                result.handled = true;
                return result;
            }
        }
        if (receiver == bundle_class &&
            strcmp(sel_name, "mainBundle") == 0) {
            returnToGuest(interpreter, handleFor(guest_bundle_));
            result.handled = true;
            return result;
        }
        // +[NSBundle allBundles], which is "every bundle this process has
        // loaded that is not a framework" -- and this process has loaded the
        // launcher. An SDK that walks the list to find the app's own reads
        // jp.i4m1k0su.ios32 and its Info.plist; the guest's own bundle is the
        // only one a guest has any business seeing.
        if (receiver == bundle_class &&
            strcmp(sel_name, "allBundles") == 0 && guest_bundle_) {
            returnToGuest(interpreter, handleFor((void*)@[ (NSBundle*)guest_bundle_ ]));
            result.handled = true;
            return result;
        }
        // +[NSBundle bundleWithIdentifier:] asked for the guest's own
        // identifier answered nil, because the bundle with that identifier is
        // not one this process loaded -- it is a directory the launcher staged
        // and opened by path. An app that looks itself up this way got nothing
        // and everything after it read out of nothing. Anybody else's
        // identifier is left to the real one, which is what will say no.
        //
        // Except an identifier that is not the system's. The real lookup says
        // no to one of those only after it has been through every framework
        // the runtime has, and in the simulator that took 5.8 seconds with a
        // guest's main thread waiting on it (Scoreloop asks for its own
        // identifier at start-up). What a guest of this era can have under such
        // an identifier is a bundle it ships, so that is where it is looked for
        // -- beside the executable, in Frameworks and in PlugIns -- and
        // anything not there is nil at once.
        if (receiver == bundle_class &&
            strcmp(sel_name, "bundleWithIdentifier:") == 0 && guest_bundle_) {
            NSString* wanted = (NSString*)objectFor(cpu.r[2]);
            NSString* mine = [(NSBundle*)guest_bundle_ bundleIdentifier];
            if (mine.length && [wanted isKindOfClass:NSString.class] &&
                [wanted isEqualToString:mine]) {
                returnToGuest(interpreter, handleFor(guest_bundle_));
                result.handled = true;
                return result;
            }
            if ([wanted isKindOfClass:NSString.class] && ![wanted hasPrefix:@"com.apple."]) {
                NSBundle* found = nil;
                NSString* root = [(NSBundle*)guest_bundle_ bundlePath];
                for (NSString* sub in @[@"", @"Frameworks", @"PlugIns"]) {
                    NSString* dir = [root stringByAppendingPathComponent:sub];
                    for (NSString* leaf in [NSFileManager.defaultManager
                             contentsOfDirectoryAtPath:dir
                                                 error:nil]) {
                        if (![@[@"bundle", @"framework", @"appex"]
                                containsObject:leaf.pathExtension])
                            continue;
                        NSBundle* b = [NSBundle
                            bundleWithPath:[dir stringByAppendingPathComponent:leaf]];
                        if ([b.bundleIdentifier isEqualToString:wanted]) {
                            found = b;
                            break;
                        }
                    }
                    if (found) break;
                }
                returnToGuest(interpreter, found ? handleFor(found) : 0);
                result.handled = true;
                return result;
            }
        }
        // A sound asked of UIKit's own bundle:
        // [[NSBundle bundleWithIdentifier:@"com.apple.UIKit"]
        // pathForResource:@"Tock" ofType:@"aiff"]. The framework of the
        // guest's years held the keyboard's click there and today's holds no
        // sounds, so the answer was nil, and the file URL an app made of it
        // raised in its launch. Asked of the bundle first -- a system that has
        // the file answers for itself -- and then of the table of what those
        // files became; see eraUIKitSoundFile. The answer is a path the host
        // opens as it stands, which is what the guest hands to
        // AudioServicesCreateSystemSoundID a line later.
        if (receiver && receiver != (id)guest_bundle_ && !stret && !object_isClass(receiver) &&
            (strcmp(sel_name, "pathForResource:ofType:") == 0 ||
             strcmp(sel_name, "URLForResource:withExtension:") == 0) &&
            classDescendsFrom(receiverNativeClass(), objc_getClass("NSBundle")) &&
            [((NSBundle*)receiver).bundleIdentifier isEqualToString:@"com.apple.UIKit"]) {
            NSBundle* uikit = (NSBundle*)receiver;
            NSString* name = (NSString*)objectFor(cpu.r[2]);
            NSString* type = (NSString*)objectFor(cpu.r[3]);
            if (![name isKindOfClass:NSString.class]) name = nil;
            if (![type isKindOfClass:NSString.class]) type = nil;
            const bool as_url = sel_name[0] == 'U';
            id answer = as_url ? (id)[uikit URLForResource:name withExtension:type]
                               : (id)[uikit pathForResource:name ofType:type];
            if (!answer && name) {
                const std::string file =
                    eraUIKitSoundFile(name.UTF8String ?: "", type.UTF8String ?: "");
                if (!file.empty()) {
                    NSString* path = @(file.c_str());
                    answer = as_url ? (id)[NSURL fileURLWithPath:path isDirectory:NO] : (id)path;
                    static int said = 0;
                    if (said++ < 3)
                        NSLog(@"ios32: UIKit's bundle no longer holds %@%s%@; answered with "
                              @"%@, where the system keeps that sound now",
                              name, type.length ? "." : "", type ?: @"", path);
                }
            }
            ++messages_;
            returnToGuest(interpreter, handleFor(answer));
            result.handled = true;
            return result;
        }
#if TARGET_OS_IPHONE
        // +[UIImage imageNamed:] takes no bundle and searches the main one and
        // nothing else, so pointing NSBundle at the guest does not reach it --
        // the launcher's root holds no images at all, and every name the guest
        // asks for comes back nil. The bundle-taking form is the same lookup
        // aimed somewhere it can succeed.
        //
        // +applicationImageNamed: is the same question under the name it had
        // before iPhone OS 2.0 shipped: the SDK's betas called the lookup
        // that, the release renamed it +imageNamed:, and UIKit 2.x kept
        // answering the old name for the programs written against a beta.
        // Today's UIKit has no such method, so it is answered here as what it
        // meant -- the picture of that name from the application's bundle,
        // nil when there is none.
        static const id image_class = (id)objc_getClass("UIImage");
        if (receiver == image_class &&
            (strcmp(sel_name, "imageNamed:") == 0 ||
             strcmp(sel_name, "applicationImageNamed:") == 0)) {
            NSString* name = (NSString*)objectFor(cpu.r[2]);
            UIImage* image = nil;
            if (name) {
                // Asked for by path rather than by name, because these apps
                // localise their artwork -- the whole of this one's text is
                // drawn into its PNGs, so ja.lproj and en.lproj hold different
                // pictures under the same names. -pathForResource:ofType: is
                // the lookup that consults the .lproj the device asks for;
                // +imageNamed: answered with English on a Japanese phone.
                NSString* ext = name.pathExtension.length ? name.pathExtension : @"png";
                NSString* path = guestResource([name stringByDeletingPathExtension], ext);
                const std::string file = path ? path.UTF8String : "";
                if (const auto kept = named_images_.find(file); kept != named_images_.end())
                    image = [[(UIImage*)kept->second retain] autorelease];
                // Outside the section, as every framework call the guest sends
                // for is -- see HostCall. UIKit's image lookup asks
                // +[UIScreen mainScreen] for a scale, which runs a block under
                // a lock of UIScreen's own, and that block calls back into the
                // guest. A guest loads an image on a thread of its own while
                // the main thread, holding the turn in -layoutSubviews, waits
                // in -addSubview: for that same lock: the callback queued for
                // the turn because this thread was not, as far as the bridge
                // knew, inside a host call of its own, and neither thread moved
                // again.
                if (!image && path) {
                    {
                        const HostCall out(*this);
                        PictureFile chosen;
                        image = guestPictureFile(file.c_str(), true, chosen) ? pictureOutOf(chosen, nil)
                                                                            : [UIImage imageWithContentsOfFile:path];
                    }
                    // Another thread may have asked meanwhile, and its is the one.
                    if (image) {
                        const auto [at, first] = named_images_.emplace(file, (void*)image);
                        if (first) [image retain];
                        else image = [[(UIImage*)at->second retain] autorelease];
                    }
                }
                if (!image) {
                    const HostCall out(*this);
                    image = [UIImage imageNamed:name
                                       inBundle:(NSBundle*)guest_bundle_
                  compatibleWithTraitCollection:toldScreenTraits()];
                }
            }
            ++messages_;
            returnToGuest(interpreter, handleFor(image));
            result.handled = true;
            return result;
        }
        // A picture asked for by its path, where the told screen's file is another
        // than UIKit's own choice. Any other goes to UIKit below.
        const bool file_of_an_image = receiver == image_class && strcmp(sel_name, "imageWithContentsOfFile:") == 0;
        const bool into_an_image = !file_of_an_image && strcmp(sel_name, "initWithContentsOfFile:") == 0 &&
                                   receiverNativeClass() == (const void*)image_class;
        if (file_of_an_image || into_an_image) {
            NSString* path = (NSString*)objectFor(cpu.r[2]);
            PictureFile chosen;
            if ([path isKindOfClass:NSString.class] && guestPictureFile(path.UTF8String, false, chosen)) {
                UIImage* image = nil;
                {
                    const HostCall out(*this);
                    image = pictureOutOf(chosen, into_an_image ? (UIImage*)receiver : nil);
                }
                ++messages_;
                returnToGuest(interpreter, handleFor(image));
                result.handled = true;
                return result;
            }
        }
#endif
        // -[UIDocument initWithFileURL:] with a file URL that has a host and
        // no path.
        //
        // A guest can make [NSURL URLWithString:@"file://www.example.net"]
        // and give it to the UIDocument its saves live in, in -viewDidLoad,
        // on every launch. It is a file URL -- the scheme says so -- whose
        // path is the empty string. UIDocument.h promises an
        // NSInvalidArgumentException for "an empty URL" and says nothing of
        // this one; such a guest shipped for iOS 6 and ran, so the UIDocument of
        // its day took it. Today's raises, and not from a check of its own:
        // Foundation's -URLByStandardizingPath answers nil for a file URL
        // with no path, and that nil reaches -[NSURL
        // initFileURLWithPath:isDirectory:] inside the init ("nil string
        // parameter"). The raise ended -viewDidLoad, the guest's engine was
        // never made, and nothing was drawn.
        //
        // UIDocument is handed a file URL it can keep instead: a file named
        // for the URL's host in the guest's temporary directory, which is as
        // much of a place as a URL with no path names. The guest's own
        // reference to its URL is untouched; what -fileURL answers
        // afterwards is the stand-in.
        static const Class document_class = objc_getClass("UIDocument");
        if (document_class && !stret && !object_isClass(receiver) &&
            strcmp(sel_name, "initWithFileURL:") == 0 &&
            [(id)receiver isKindOfClass:document_class]) {
            id asked = (id)objectFor(cpu.r[2]);
            if ([asked isKindOfClass:[NSURL class]] && [(NSURL*)asked isFileURL] &&
                ![(NSURL*)asked path].length) {
                NSString* host = [(NSURL*)asked host];
                NSString* in_tmp = [guestContainerPath(NSTemporaryDirectory())
                    stringByAppendingPathComponent:host.length ? host : @"document"];
                NSURL* standin = [NSURL fileURLWithPath:in_tmp isDirectory:NO];
                static bool said = false;
                if (!said) {
                    said = true;
                    NSLog(@"ios32: -[%s initWithFileURL:] was given %@, a file URL with "
                          @"no path; the document is given %@",
                          class_getName(object_getClass(receiver)), asked, standin);
                }
                if (standin) cpu.r[2] = handleFor((void*)standin);
            }
        }
        // A nib whose landscape twin the bundle does not have.
        //
        // OpenFeint builds its nib names by inserting "Landscape" -- the
        // format string in the binary is literally "%@ControllerLandscape%@"
        // -- and a guest may ship some of those beside their portrait twins and
        // not the one its approval screen asks for first. -[NSBundle
        // loadNibNamed:owner:options:] raises for a nib that is not there, and
        // that raise ends the guest call it is in, which can be the method that
        // takes a panel down: the panel stays on the screen for ever and
        // nothing underneath it can be reached.
        //
        // Answered with the name without "Landscape", when that one is in the
        // bundle and the asked-for one is not. The twins are the same view laid
        // out two ways, so what the guest gets is its own screen at the other
        // geometry; the alternative is a modal it can never dismiss.
        //
        // It is what the device did too, for OpenFeint: its loader asks for the
        // landscape name, and on a nil asks for the portrait one itself (see
        // below). For a guest with no fallback of its own it is still the
        // screen rather than nothing.
        //
        // And a nib the bundle does not have at all is answered nil, without
        // asking UIKit. iPhone OS 2 and 3 answered nil there, and code was
        // written against that: OpenFeint's controller loader of that era
        // sends -loadNibNamed: for "<name>ControllerLandscapeOf", then for
        // "<name>ControllerOf", with no existence check and no @catch, and
        // only when both come back empty builds the class "OF<name>Controller"
        // in code. Its tabbed dashboard has no nib at all, so every dashboard
        // it opened went through two misses -- on a 2010 phone those were two
        // nils, here they were a raise that ended the tap that opened it. The
        // OpenFeint that came with the iOS 4 SDK asks -pathForResource:ofType:
        // first, which is what the raise this iOS makes needs.
        //
        // The same lookup UIKit makes, on the same bundle, so a nib UIKit
        // could have found is never answered nil here; the name as given is
        // tried too, for a guest that wrote the extension itself.
        if (!stret && strcmp(sel_name, "loadNibNamed:owner:options:") == 0 &&
            [(id)receiver isKindOfClass:[NSBundle class]]) {
            forgetReceiverClass();
            NSBundle* bundle = (NSBundle*)receiver;
            id asked = (id)objectFor(cpu.r[2]);
            if ([asked isKindOfClass:[NSString class]]) {
                NSString* name = (NSString*)asked;
                if ([name rangeOfString:@"Landscape"].location != NSNotFound &&
                    ![bundle pathForResource:name ofType:@"nib"]) {
                    NSString* plain =
                        [name stringByReplacingOccurrencesOfString:@"Landscape"
                                                        withString:@""];
                    if ([bundle pathForResource:plain ofType:@"nib"]) {
                        static bool said = false;
                        if (!said) {
                            said = true;
                            NSLog(@"ios32: %@ is not in the bundle and %@ is; "
                                  @"the guest is given that one",
                                  name, plain);
                        }
                        cpu.r[2] = handleFor((void*)plain);
                        name = plain;
                    }
                }
                if (![bundle pathForResource:name ofType:@"nib"] &&
                    ![bundle pathForResource:name ofType:nil]) {
                    static uint32_t said = 0;
                    if (++said <= 8) {
                        NSLog(@"ios32: there is no nib named %@ in %@; "
                              @"-loadNibNamed: answers nil, as iPhone OS 3 did",
                              name, bundle.bundlePath.lastPathComponent);
                    }
                    ++messages_;
                    returnToGuest(interpreter, 0);
                    result.handled = true;
                    return result;
                }
            }
        }
        // A nil bundle means "the app's own", and UIKit reads that as the
        // host's. The guest passes nil for every nib it owns, so this is the
        // difference between its views loading and its launch raising.
        if (strcmp(sel_name, "initWithNibName:bundle:") == 0 && cpu.r[3] == 0) {
            cpu.r[3] = handleFor(guest_bundle_);
        } else if ((strcmp(sel_name, "nibWithNibName:bundle:") == 0 ||
                    strcmp(sel_name, "storyboardWithName:bundle:") == 0 ||
                    strcmp(sel_name, "imageNamed:inBundle:compatibleWithTraitCollection:") == 0) &&
                   cpu.r[3] == 0) {
            cpu.r[3] = handleFor(guest_bundle_);
        }
#if TARGET_OS_IPHONE
        // And no traits means the screen's, which here is the host's.
        if (strcmp(sel_name, "imageNamed:inBundle:compatibleWithTraitCollection:") == 0 &&
            memory_.read<uint32_t>(cpu.sp()) == 0) {
            if (UITraitCollection* told = toldScreenTraits()) memory_.write<uint32_t>(cpu.sp(), handleFor(told));
        }
#endif
    }



    // The receiver's class, read once and vouched for. object_getClass reads
    // the isa itself, and this is the point every send passes: a receiver that
    // arrived as a bare guest address -- 0x40001f40, a guest heap pointer that
    // never had the window base added to it -- takes the host down here rather
    // than anywhere that could name the send. Failing the send instead leaves
    // the app to end the way every other guest fault ends.
    Class receiver_class = nil;
    if (reinterpret_cast<uintptr_t>(receiver) >> 63) {
        // A tagged pointer carries its class in its bits, not in an isa this
        // side could read: nothing is dereferenced and the runtime decodes the
        // tag itself. Reading it the careful way answers nothing at all, which
        // is how the first version of this check refused a tagged NSNumber the
        // guest was holding through a handle.
        receiver_class = object_getClass(receiver);
    } else {
        // The read the census made at the top of the send, where the receiver
        // is the host's and nothing since has sent it anything; see
        // receiverNativeClass. Read here, as it always was, otherwise.
        //
        // A class that was kept is asked about again, since it was read at
        // the top of the send. One read here is not: nativeClassOf answers a
        // class only where isRegisteredClass has this moment said yes to it,
        // or has been told of it, and asking the same thing of the same word
        // on the next line was a second lock and a second lookup on every
        // send to an object in the guest's window.
        const void* rc = receiverNativeClass();
        if (rc && (!receiverClassWasKept() || isRegisteredClass(rc))) {
            receiver_class = (Class)const_cast<void*>(rc);
        }
    }
    if (!receiver_class) {
        char buf[144];
        const uint8_t* rp = reinterpret_cast<const uint8_t*>(receiver);
        const bool in_window =
            rp >= memory_.base() && rp < memory_.base() + GuestMemory::kAddressSpace;
        // Which table answered, because the address alone does not say and
        // the answer changes what is wrong: a shell means a host object this
        // side handed out and then lost, a handle means the same one table
        // lower, and neither means the guest is holding bytes.
        const char* via = "no table";
        {
            std::lock_guard<std::mutex> lock(handles_mutex_);
            if (isHandle(recv_handle)) via = "handle table";
            else if (shell_objects_.count(recv_handle)) {
                auto nm = shell_names_.find(recv_handle);
                static std::string said;
                said = "a shell for " +
                       (nm == shell_names_.end() ? std::string("?") : nm->second);
                via = said.c_str();
            }
            else if (swift_proxies_.count(recv_handle)) via = "a stand-in";
            else if (in_window) via = "the guest window";
        }
        // The four that are answered rather than refused.
        //
        // Failing a send fails the *call*, and a guest -dealloc is a call: the
        // release it makes half way down is the end of it, so everything the
        // rest of that dealloc would have undone stays done. A guest dies of
        // that -- `guest dealloc FAILED: receiver 0x4001a950 (via a stand-in)
        // has no class this side can vouch for, sending release`, and then,
        // seconds later, a fault in objc_retain inside FramePacing on a pointer
        // nothing had unregistered. A leak is a much smaller wrong answer than
        // a teardown that stops in the middle.
        //
        // What the era's runtime would have done with these is what is done
        // here: retain and autorelease answer the receiver, release and
        // dealloc answer nothing. The object is not one this side can take
        // apart -- that is what "cannot vouch for" means -- so it is left
        // whole.
        const bool gives_back_self =
            !strcmp(sel_name, "retain") || !strcmp(sel_name, "autorelease");
        const bool gives_back_nothing =
            !strcmp(sel_name, "release") || !strcmp(sel_name, "dealloc");
        const bool counting = !super && (gives_back_self || gives_back_nothing);
        {
            static uint32_t said = 0;
            if (++said <= 20) {
                snprintf(buf, sizeof buf,
                         "receiver %#x (%p%s, via %s) has no class this side "
                         "can vouch for, sending %s",
                         recv_handle, receiver, in_window ? ", guest window" : "",
                         via, sel_name);
                NSLog(@"ios32: %s%s", buf,
                      counting ? "; left alone" : "");
            }
        }
        if (counting) {
            ++messages_;
            returnToGuest(interpreter, gives_back_self ? recv_handle : 0u);
            result.handled = true;
            return result;
        }
        snprintf(buf, sizeof buf,
                 "receiver %#x (%p%s, via %s) has no class this side can vouch "
                 "for, sending %s",
                 recv_handle, receiver, in_window ? ", guest window" : "", via,
                 sel_name);
        result.error = buf;
        return result;
    }
    Class cls = start_class ? start_class : receiver_class;
    // A class-method super send starts from the metaclass -- unless the class
    // the sender named was already the metaclass, which is what the compiler
    // writes into objc_super from a class method and what the lookup above
    // then took the superclass of.
    if (start_class && !class_isMetaClass(start_class) &&
        class_isMetaClass(receiver_class)) {
        cls = object_getClass(start_class);
    }
    // Whatever of this receiver's chain has not run its +initialize yet.
    if (!guest_initialisers_.empty()) {
        void* const used = object_isClass(receiver) ? (void*)receiver : (void*)receiver_class;
        if (initialised_lately_[initialisedSlot(used)] != used) initialiseGuestClass(used);
    }
    // Every reference-count operation on a watched class, wherever it enters:
    // the MRC sends land here, the ARC calls land in dispatch, and the two
    // have to be read as one ledger to see which side lost a count.
    {
        static const char* rcwatch = getenv("IOS32_RCWATCH");
        if (__builtin_expect(rcwatch != nullptr, 0) &&
            (!strcmp(sel_name, "retain") || !strcmp(sel_name, "release") ||
             !strcmp(sel_name, "autorelease") || !strcmp(sel_name, "copy"))) {
            const char* cn = class_getName(receiver_class);
            if (strstr(cn, rcwatch)) {
                NSLog(@"ios32: RC send %s %#x (%p) %s rc=%ld from %#x", sel_name, recv_handle,
                      (void*)receiver, cn, (long)CFGetRetainCount((CFTypeRef)receiver),
                      cpu.lr() & ~1u);
            }
        }
    }
    // -setObservationInfo: and -observationInfo, where they are NSObject's own.
    //
    // NSObject keeps an object's observation info in a process-wide table
    // keyed by the object's address, which neither retains the value nor
    // forgets it when the object goes. A guest of this era used the slot as a
    // tag of its own: a movie player was given a number to say which film it
    // was playing, read back when the film ended. Stored there, the guest's
    // word outlived the session -- the launcher runs the next app in the same
    // process -- and when a new object of the next session's came to that
    // address, Foundation's KVO took the stale word for its observation info
    // and retained it: a guest heap address read as an object, and the
    // launcher ended under -[NSProgress setTotalUnitCount:]. Kept here
    // instead, per session; the tag comes back exactly as it went in, and
    // Foundation's table never sees a guest word. A class that answers the
    // two itself is left to its own answer.
    if (!stret && (cs.flags & CachedSel::kSpecialCase) && receiver &&
        (strcmp(sel_name, "setObservationInfo:") == 0 ||
         strcmp(sel_name, "observationInfo") == 0)) {
        const bool setting = sel_name[0] == 's';
        static SEL const get_sel = sel_registerName("observationInfo");
        static SEL const set_sel = sel_registerName("setObservationInfo:");
        static IMP const ns_get = class_getMethodImplementation([NSObject class], get_sel);
        static IMP const ns_set = class_getMethodImplementation([NSObject class], set_sel);
        Class cls = object_getClass((id)receiver);
        if (cls && class_getMethodImplementation(cls, setting ? set_sel : get_sel) ==
                       (setting ? ns_set : ns_get)) {
            uint32_t answer = 0;
            {
                std::lock_guard<std::mutex> held(observation_info_mutex_);
                if (setting) {
                    if (cpu.r[2]) guest_observation_info_[(const void*)receiver] = cpu.r[2];
                    else guest_observation_info_.erase((const void*)receiver);
                } else {
                    auto it = guest_observation_info_.find((const void*)receiver);
                    if (it != guest_observation_info_.end()) answer = it->second;
                }
            }
            ++messages_;
            returnToGuest(interpreter, answer);
            result.handled = true;
            return result;
        }
    }
#if TARGET_OS_IPHONE
    // What goes into a view hierarchy has to be a view. UIKit does not check
    // -- it files whatever it is handed and asks it view questions at the
    // next layout, on the main thread, under no guest frame anything here
    // could catch -- so the raise is an abort, minutes of launch work ending
    // on "-[OS_dispatch_mach_msg preservesSuperviewLayoutMargins]". A word
    // that resolves to something this side cannot vouch for as a view fails
    // the send instead, which the guest survives the way it survives every
    // refused send.
    // What the guest is building its view tree and its constraints out of.
    // A constraint that names a view outside the tree is an install-time
    // raise, and by then neither the raise nor the description says which
    // send put the two together.
    {
        static const bool uiwatch = getenv("IOS32_UIWATCH") != nullptr;
        if (__builtin_expect(uiwatch, 0) &&
            (strncmp(sel_name, "addSubview", 10) == 0 ||
             strncmp(sel_name, "insertSubview", 13) == 0 ||
             strncmp(sel_name, "constraintWithItem", 18) == 0 ||
             strncmp(sel_name, "addConstraint", 13) == 0 ||
             strcmp(sel_name, "setTranslatesAutoresizingMaskIntoConstraints:") == 0)) {
            auto name = [&](uint32_t w) -> const char* {
                id o = (id)objectFor(w);
                if (!o) return "nil";
                const void* c = nativeClassOf(o);
                return c ? class_getName((Class)c) : "NOT-AN-OBJECT";
            };
            NSLog(@"ios32: UI [%s %s] self=%#x(%s) a2=%#x(%s) a3=%#x sp0=%#x(%s)",
                  class_getName(receiver_class), sel_name, recv_handle,
                  name(recv_handle), cpu.r[2], name(cpu.r[2]), cpu.r[3],
                  memory_.read<uint32_t>(cpu.sp()), name(memory_.read<uint32_t>(cpu.sp())));
        }
    }
    // Only where the receiver is the UIKit class whose method this is. The
    // names are common: a guest's helper can be an NSObject with a `view`
    // property of its own, set every frame to an object that is not a UIView --
    // refused here, the refusal fails the whole of the method that draws the
    // frame, and the guest clears its screen sixty times a second without ever
    // presenting it.
    // A navigation bar pushed no item at all. Today's UIKit keeps the nil in
    // the bar's stack without a word, and every later reader of -items -- its
    // own layout, and the launcher's pass over the guest's bars -- raises
    // "object cannot be nil" copying it out. The push came from a guest that
    // pushed its navigation controller's back item onto a bar of its own,
    // read in a -viewDidLoad that UIKit now runs before that bar has one. A
    // push of nothing is nothing, and the guest goes on.
    if (!stret && (cs.flags & CachedSel::kSpecialCase) && !cpu.r[2] &&
        strcmp(sel_name, "pushNavigationItem:animated:") == 0) {
        static Class const bar_class = objc_getClass("UINavigationBar");
        if (bar_class && classDescendsFrom(nativeClassOf((const void*)receiver), bar_class)) {
            static int said = 0;
            if (said++ < 4)
                NSLog(@"ios32: [%s %s] with no item: nothing pushed",
                      class_getName(receiver_class), sel_name);
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
    }
    auto uikitReceiverFor = [&](const char* sel) -> bool {
        static Class const view_c = objc_getClass("UIView");
        static Class const vc_c = objc_getClass("UIViewController");
        static Class const window_c = objc_getClass("UIWindow");
        const Class want = sel[0] == 'a' || sel[0] == 'i'          ? view_c
                           : strcmp(sel, "setView:") == 0           ? vc_c
                                                                    : window_c;
        return classDescendsFrom(nativeClassOf((const void*)receiver), want);
    };
    if (!stret && (cs.flags & CachedSel::kSpecialCase) &&
        (strncmp(sel_name, "addSubview", 10) == 0 ||
                   strncmp(sel_name, "insertSubview", 13) == 0 ||
                   strcmp(sel_name, "setView:") == 0 ||
                   strcmp(sel_name, "setRootViewController:") == 0) &&
        uikitReceiverFor(sel_name)) {
        // setView: nil is legitimate -- unloading -- so only a non-nil word
        // that resolves to a non-view is refused.
        const bool nil_ok = sel_name[0] == 's';
        // A nil subview is not refused either; it is nothing. UIKit of the
        // guest's era added nothing and went on, and code was written against
        // that: a navigation transition adds the next state's footer view
        // whether or not the state has one. Refused, the failure ends the
        // -viewDidLoad it came from and the screen is never put together. Not
        // forwarded, because what UIKit does with a nil it declares nonnull is
        // a later iOS's choice and not the guest's.
        if (!nil_ok && !cpu.r[2]) {
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
        id arg = (id)objectFor(cpu.r[2]);
        static Class view_class = objc_getClass("UIView");
        static Class vc_class = objc_getClass("UIViewController");
        Class want = strcmp(sel_name, "setRootViewController:") == 0
                         ? vc_class
                         : view_class;
        const bool fine =
            (nil_ok && !cpu.r[2]) ||
            (arg && classDescendsFrom(nativeClassOf(arg), want));
        if (!fine) {
            NSLog(@"ios32: [%s %s] refused: %#x is not a %s",
                  class_getName(receiver_class), sel_name, cpu.r[2],
                  want == vc_class ? "view controller" : "view");
            result.error = std::string(sel_name) + ": the argument is not what it must be";
            return result;
        }
#if TARGET_OS_IPHONE
        // See unturnWindowOverlay. addSubview: is the moment to ask, because
        // setXibWithOrientation: sets the transform before the view is in any
        // window and an intercept on setTransform: would have no window to
        // measure it against.
        if (screenFollowsOrientation() && strncmp(sel_name, "addSubview", 10) == 0) {
            UIWindow* into = nil;
            if (std::find(guest_windows_.begin(), guest_windows_.end(),
                          (void*)receiver) != guest_windows_.end()) {
                into = (UIWindow*)receiver;
            } else if ([(id)receiver isKindOfClass:[UIView class]]) {
                // Or the view that already fills one. A guest's own panel goes
                // straight into the window; OpenFeint's screen goes into the
                // controller's view, which is the same rectangle and the same
                // question. Anything smaller is a part of the guest's own
                // layout and is turned because it wants to be.
                UIView* v = (UIView*)receiver;
                UIWindow* w = v.window;
                // To half a point, for the reason unturnWindowOverlay gives.
                if (w && std::find(guest_windows_.begin(), guest_windows_.end(),
                                   (void*)w) != guest_windows_.end() &&
                    fabs(v.bounds.size.width - w.bounds.size.width) < 0.5 &&
                    fabs(v.bounds.size.height - w.bounds.size.height) < 0.5) {
                    into = w;
                }
            }
            if (into)
                unturnWindowOverlay(into, (UIView*)arg, 0,
                                    into == (UIWindow*)receiver ? 0 : hostInterfaceOrientation());
            // And a view that goes straight into a window may be the panel of
            // one kept upright, turned before it went in. See
            // Ios32AWindowMayStandUpright.
            if (into == (UIWindow*)receiver && screenBoundsUpright()) {
                Ios32AWindowMayStandUpright(into);
                // Or one the guest turned before it went in: see left_upright.mm.
                standUprightIfTurnedForIt((void*)arg, into, nullptr);
            }
        }
        // And a view that goes into a window as its root controller's, which
        // is the same question asked by another send. An engine's plugin
        // turns the engine's GL view by hand -- a quarter turn and the bounds
        // swapped, for the upright window of its day -- and never adds it to
        // anything: it gives the window the view's controller. On a device
        // UIKit then turned the root view outright, to that very turn and
        // those bounds, so the view kept the window's shape the long side
        // across. Here the window is landscape already and today's UIKit
        // turns nothing: it fits the view's frame to the window through the
        // turn the guest left on it, and the bounds come out upright -- a
        // portrait drawable for a guest that draws landscape.
        //
        // Asked before the send is forwarded, because that fit is made inside
        // it: afterwards the view is a GL view at the window's transpose,
        // which is the shape of one that turns its own world and is kept.
        // Only a view the controller has already (-viewIfLoaded loads
        // nothing), and one not yet in this window: a view that went in by
        // -addSubview: was asked then. On the main thread, where UIKit is
        // read. IOS32_ROOT_HANDED_TURNED=0 leaves the view as the guest
        // turned it.
        static const bool root_left_turned = [] {
            const char* v = getenv("IOS32_ROOT_HANDED_TURNED");
            return v && v[0] == '0' && !v[1];
        }();
        if (screenFollowsOrientation() && !root_left_turned && arg &&
            strcmp(sel_name, "setRootViewController:") == 0 &&
            std::find(guest_windows_.begin(), guest_windows_.end(), (void*)receiver) !=
                guest_windows_.end()) {
            UIWindow* const win = (UIWindow*)receiver;
            UIViewController* const root = (UIViewController*)arg;
            void (^level)(void) = ^{
                UIView* const view = root.viewIfLoaded;
                if (!view || view.window == win) return;
                const unsigned before = g_overlay_turns_undone;
                unturnWindowOverlay(win, view, 0);
                static int said = 0;
                if (g_overlay_turns_undone != before && said++ < 8)
                    NSLog(@"ios32: the view of %s, %s, was turned by hand before the "
                          @"controller was given to a window that is landscape "
                          @"already; levelled as one added to it is (%u view%s)",
                          object_getClassName(root), object_getClassName(view),
                          g_overlay_turns_undone - before,
                          g_overlay_turns_undone - before == 1 ? "" : "s");
            };
            if ([NSThread isMainThread]) {
                level();
            } else {
                runOnMainThread(level);
            }
        }
#endif
    }

    // A guest window's centre, in the space the guest is about to use it in.
    //
    // `inbound.center = [[view window] center]` is how an app of this era puts
    // a whole screen in the middle of the display, and it worked because the
    // two rectangles a window has were the same one: the frame was
    // {0,0,320,480} and so was the bounds, so the frame's midpoint was also
    // the midpoint of the space its subviews live in. Here they are not the
    // same. A guest window keeps the bounds the guest drew for -- 320x568 --
    // and is fitted onto the display with a scale and an offset, so its frame
    // is {0,116.2,402,713.6} and -center answers {201,473}: a point in the
    // scene's coordinates, handed straight to -setCenter: on a view whose
    // parent is 320 by 568.
    //
    // A screen centred exactly this way comes up to the right of and below
    // where it belongs, hanging off the window's right edge and its bottom. One
    // put up before the window is fitted never takes the difference.
    //
    // Answered with the midpoint of the window's own bounds, which is what
    // every caller that can reach this line means by it: the centre of the
    // space it is about to put something in. A view's own -center is left
    // alone -- it is a real answer in a real parent, and only a window has a
    // frame this side chose.
    //
    // But for a view that stands in the upright window of the guest's day,
    // whose place there is not the one it has here. See left_upright.mm.
    if ((cs.flags & CachedSel::kSpecialCase) && receiver && !super && stret && embedded_ &&
        (strcmp(sel_name, "center") == 0 || strcmp(sel_name, "transform") == 0) &&
        classDescendsFrom(receiverNativeClass(), objc_getClass("UIView"))) {
        float place[6];
        const int floats = placeOfAViewLeftUpright((void*)receiver, sel_name, place);
        const uint32_t buf = cpu.r[0];
        if (floats && buf && memory_.isWritable(buf) &&
            static_cast<uint64_t>(buf) + 4 * floats <= memory_.regionEnd(buf)) {
            memory_.writeBytes(buf, place, 4 * floats);
            ++messages_;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }
    // And the transform of the layer of a view this side has turned.
    if ((cs.flags & CachedSel::kSpecialCase) && receiver && !super && stret && embedded_ &&
        (strcmp(sel_name, "transform") == 0 || strcmp(sel_name, "affineTransform") == 0) &&
        classDescendsFrom(receiverNativeClass(), objc_getClass("CALayer")) && [NSThread isMainThread]) {
        const CATransform3D t = ((CALayer*)receiver).transform;
        const CGFloat all[16] = {t.m11, t.m12, t.m13, t.m14, t.m21, t.m22, t.m23, t.m24,
                                 t.m31, t.m32, t.m33, t.m34, t.m41, t.m42, t.m43, t.m44};
        const CGFloat flat[6] = {t.m11, t.m12, t.m21, t.m22, t.m41, t.m42};
        const int floats = sel_name[0] == 'a' ? 6 : 16;
        float words[16];
        for (int i = 0; i < floats; ++i) words[i] = static_cast<float>(floats == 6 ? flat[i] : all[i]);
        const uint32_t buf = cpu.r[0];
        if (transformUnderATurnOfOurs((void*)receiver, words, floats, false) && buf && memory_.isWritable(buf) &&
            static_cast<uint64_t>(buf) + 4 * floats <= memory_.regionEnd(buf)) {
            memory_.writeBytes(buf, words, 4 * floats);
            ++messages_;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }
    // And a window's own turn, which is the guest's to say: the identity, or
    // what the guest set, and never the launcher's fit. Not where a class of
    // the guest's answers -transform itself. See window_places.mm.
    if ((cs.flags & CachedSel::kSpecialCase) && receiver && stret && embedded_ &&
        strcmp(sel_name, "transform") == 0 && [NSThread isMainThread] && Ios32WindowTurnKept() &&
        std::find(guest_windows_.begin(), guest_windows_.end(), (void*)receiver) !=
            guest_windows_.end()) {
        static IMP views = class_getMethodImplementation([UIView class], @selector(transform));
        const uint32_t buf = cpu.r[0];
        if ((super || class_getMethodImplementation(object_getClass((id)receiver),
                                                    @selector(transform)) == views) &&
            buf && memory_.isWritable(buf) &&
            static_cast<uint64_t>(buf) + 24 <= memory_.regionEnd(buf)) {
            const CGAffineTransform t = Ios32GuestsTurnOf((UIWindow*)receiver);
            const float six[6] = {static_cast<float>(t.a),  static_cast<float>(t.b),
                                  static_cast<float>(t.c),  static_cast<float>(t.d),
                                  static_cast<float>(t.tx), static_cast<float>(t.ty)};
            memory_.writeBytes(buf, six, sizeof six);
            ++messages_;
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }
    if ((cs.flags & CachedSel::kSpecialCase) && receiver &&
        strcmp(sel_name, "center") == 0 &&
        std::find(guest_windows_.begin(), guest_windows_.end(),
                  (void*)receiver) != guest_windows_.end()) {
        const CGRect b = ((UIWindow*)receiver).bounds;
        CGPoint middle = CGPointMake(CGRectGetMidX(b), CGRectGetMidY(b));
        // But a window the guest turned, or made smaller than its screen, is
        // somewhere on that screen, and that is what it asks.
        if (embedded_ && [NSThread isMainThread] && Ios32MiddleIsTheScreens((UIWindow*)receiver))
            middle = Ios32GuestsMiddleOf((UIWindow*)receiver);
        // CGFloat is float on a 32-bit runtime, so the point the guest is
        // owed is two 4-byte words wherever it goes.
        const float cx = static_cast<float>(middle.x);
        const float cy = static_cast<float>(middle.y);
        uint32_t wx, wy;
        memcpy(&wx, &cx, 4);
        memcpy(&wy, &cy, 4);
        bool answered = false;
        if (stret) {
            // objc_msgSend_stret puts the caller's own buffer in r0 and gives
            // it back there.
            const uint32_t buf = cpu.r[0];
            if (buf && memory_.isWritable(buf) &&
                static_cast<uint64_t>(buf) + 8 <= memory_.regionEnd(buf)) {
                memory_.write<uint32_t>(buf, wx);
                memory_.write<uint32_t>(buf + 4, wy);
                answered = true;
            }
        } else {
            // Eight bytes of integer-class data come back in r0 and r1. Which
            // of the two entry points a CGPoint takes is the compiler's
            // choice, so both are answered rather than only one.
            cpu.r[0] = wx;
            cpu.r[1] = wy;
            answered = true;
        }
        if (answered) {
            static bool said = false;
            if (!said) {
                said = true;
                NSLog(@"ios32: a guest window's -center answered %g,%g -- the "
                      @"middle of its own %gx%g, not of the %gx%g it is fitted "
                      @"into",
                      cx, cy, b.size.width, b.size.height,
                      ((UIWindow*)receiver).frame.size.width,
                      ((UIWindow*)receiver).frame.size.height);
            }
            cpu.pc() = cpu.lr() & ~1u;
            result.handled = true;
            return result;
        }
    }

    // A window the guest has emptied comes off the screen.
    //
    // An app of this era puts a modal up in a window of its own, and takes it
    // down by emptying that window and letting go of it: the last reference
    // goes, UIKit deallocates the window, and the window leaves the screen
    // with it. That last step cannot happen here. The handle and shell tables
    // hold every object the guest made for the length of the session on
    // purpose -- see guestTookReference, where the trade is written down --
    // so the guest's release frees nothing, and a window it has finished with
    // stays up: no root view controller, nothing drawn in it, and still
    // hit-testing. Everything under it stops answering.
    //
    // A guest that closes a panel it presented in a second UIWindow sends
    // exactly two things -- `setRootViewController:nil` here, and
    // `makeKeyAndVisible` to the app's own window -- and then drops the window.
    // What is left is a window with an empty UITransitionView in it, invisible,
    // over part of the display: whatever is under it answers nothing.
    //
    // The nil is the moment, and it is not a guess about what the app meant:
    // a window with no root view controller has nothing to show and nothing
    // to press, so taking it off the screen costs it nothing that a window
    // with something in it would notice. Only windows this bridge adopted --
    // the launcher's own and the dialogue window are nobody's business here --
    // and only on nil; a guest that hands one a controller again brings it
    // back the way it brought it up the first time, with -makeKeyAndVisible.
    //
    // And back again, which is the other thing that nil means. `window
    // .rootViewController = nil; window.rootViewController = next;` is how a
    // guest swaps one whole screen for another, and there is no
    // -makeKeyAndVisible on the far side of it: the window was already
    // visible and the app has no reason to say so twice. A window hidden by
    // the line above must not stay hidden through the line after it. Only one
    // that line hid, and only while it is still in the state that line left
    // it in -- hidden, with no controller -- so a window the guest itself put
    // away stays where it put it until it shows it.
    //
    // Which is not the same as every window in that state. A window that has
    // never been shown is hidden and has no controller too, and a guest's
    // window subclass can hand itself its controller from inside its own
    // -setHidden:NO, before calling super. Such a window was shown again from
    // here -- through its own override, which set the controller again, which
    // came back here with the window still hidden -- until the guest's call
    // depth ran out and every callback after it was refused.
    //
    // Both through UIWindow's own -setHidden: for the same reason: the guest's
    // override is the guest's answer to being shown or hidden, and this is
    // neither. See the teardown, which does the same.
    if (!stret && (cs.flags & CachedSel::kSpecialCase) &&
        strcmp(sel_name, "setRootViewController:") == 0 && receiver &&
        std::find(guest_windows_.begin(), guest_windows_.end(),
                  (void*)receiver) != guest_windows_.end()) {
        UIWindow* window = (UIWindow*)receiver;
        // On the main thread, because showing and hiding a window is a change
        // to the scene's key window and UIKit refuses those anywhere else --
        // and this runs before the send itself, outside every @try the bridge
        // has. See runOnMainThread.
        const bool empty = cpu.r[2] == 0;
        std::vector<void*>* emptied = &emptied_windows_;
        runOnMainThread(^{
            // The root is the guest's own from here, whatever the launcher
            // had given the window: see whoseTurnAControllersViewIs.
            forgetARootTheLauncherAdopted((const void*)window);
            // And its place in the window, which UIKit works out from the scene.
            // The launch's settle sees to the first; see GuestChrome.settleGuestBars.
            if (!empty) settleGuestBarsSoon();
            IMP hide = class_getMethodImplementation([UIWindow class],
                                                     @selector(setHidden:));
            auto mine = std::find(emptied->begin(), emptied->end(), (void*)window);
            if (empty && !window.hidden) {
                ((void (*)(id, SEL, BOOL))hide)(window, @selector(setHidden:), YES);
                if (mine == emptied->end()) emptied->push_back((void*)window);
                NSLog(@"ios32: the guest emptied a window it had on screen; "
                      @"hidden, because nothing here can free it the way the "
                      @"phone would");
            } else if (!empty && mine != emptied->end()) {
                emptied->erase(mine);
                if (window.hidden && !window.rootViewController) {
                    ((void (*)(id, SEL, BOOL))hide)(window, @selector(setHidden:), NO);
                }
            }
        });
        // And a controller whose view the guest had already put straight into
        // the window, which is how an app that ran on iOS 3 as well as 4 wrote
        // it: `[window addSubview:vc.view]` for the one, then
        // `window.rootViewController = vc` for the other. On a window that is
        // already on the screen UIKit takes that for a move -- the view is
        // lifted into a transition view and the controller is sent
        // -viewWillAppear: twice -- and the cycle it opens is never closed:
        // "Unbalanced calls to begin/end appearance transitions", and the
        // -viewDidAppear: it owed is never sent. A guest that starts its home
        // screen from there shows its splash for good.
        //
        // The same answer the launcher gives a root it adopts in that state
        // (GuestChrome.adoptGuestRoots): one balanced pair on the next turn, by
        // which UIKit's own count is back at zero, so the controller ends the
        // cycle as having appeared. Only for this shape -- a window already
        // shown and the view already a child of it -- and only while that
        // controller is still the window's root on a live session.
        if (!empty) {
            id vc = (id)objectFor(cpu.r[2]);
            __block bool moved = false;
            if (messageable(vc) && [vc isKindOfClass:[UIViewController class]]) {
                UIViewController* controller = (UIViewController*)vc;
                runOnMainThread(^{
                    moved = !window.hidden && controller.isViewLoaded &&
                            controller.view.superview == window &&
                            window.rootViewController != controller;
                });
            }
            if (moved) {
                ObjCBridge* self_bridge = this;
                UIViewController* controller = (UIViewController*)vc;
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self_bridge->shut_down_) return;
                    if (window.rootViewController != controller ||
                        !controller.viewIfLoaded.window)
                        return;
                    NSLog(@"ios32: %s was made the root of a window it was "
                          @"already in; its appearance is completed",
                          class_getName(object_getClass(controller)));
                    [controller beginAppearanceTransition:YES animated:NO];
                    [controller endAppearanceTransition];
                });
            }
            if (messageable(vc) && [vc isKindOfClass:[UIViewController class]]) {
                // And a controller UIKit started showing and never finished:
                // -viewWillAppear: and no -viewDidAppear:. A nib's window that
                // is already visible, given its root by the guest's
                // -application:didFinishLaunching..., had its root wrapped for
                // an iPad and told it will appear, and the cycle was not closed.
                // A guest that starts its sound in -viewDidAppear: and resumes
                // it half a second after it becomes active read its sound
                // device back null. Looked at once UIKit has had a quarter of
                // a second to finish by itself, and closed with the same
                // balanced pair only if it has not. One the pair above was
                // made for is looked at as well: UIKit let that pair pass now
                // and then without a word to the guest, and a game that starts
                // from its -viewDidAppear: stayed black.
                //
                // The controller is named by its address and taken back from
                // the window, rather than held by the block: a guest's
                // instance a block let go of after the session had taken it
                // apart would be a release of nothing.
                ObjCBridge* self_bridge = this;
                const void* wanted = (const void*)vc;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC / 4),
                               dispatch_get_main_queue(), ^{
                    if (self_bridge->shut_down_ || self_bridge->died_) return;
                    if (!self_bridge->appearing_.count(wanted)) return;
                    UIViewController* controller = window.rootViewController;
                    if (window.hidden || (const void*)controller != wanted ||
                        !controller.viewIfLoaded.window)
                        return;
                    NSLog(@"ios32: %s was told it will appear and never that it "
                          @"did; its appearance is completed",
                          class_getName(object_getClass(controller)));
                    [controller beginAppearanceTransition:YES animated:NO];
                    [controller endAppearanceTransition];
                    // And where UIKit still does not say it -- measured: the
                    // pair alone left such a guest's controller without its
                    // -viewDidAppear: -- it is said here, once. The
                    // trampoline takes the controller off appearing_ when the
                    // method runs, so UIKit's own, should it come, is not
                    // doubled by this.
                    if (self_bridge->appearing_.count(wanted)) {
                        NSLog(@"ios32: ...and UIKit said nothing either; "
                              @"-viewDidAppear: is sent to it here");
                        [controller viewDidAppear:NO];
                    }
                });
            }
        }
    }
    // And content put back with no controller at all, which is the third
    // thing the nil can be followed by. A guest sets the window's controller to
    // nil when one screen is done and then puts its next views straight into
    // the window with -addSubview: and says nothing else. The window the line
    // above hid would stay hidden over a guest that is running: no frame on the
    // screen. A window this side hid is shown again by the first view the guest
    // gives it.
    if (!stret && (cs.flags & CachedSel::kSpecialCase) && receiver && cpu.r[2] &&
        (strncmp(sel_name, "addSubview", 10) == 0 ||
         strncmp(sel_name, "insertSubview", 13) == 0) &&
        std::find(guest_windows_.begin(), guest_windows_.end(),
                  (void*)receiver) != guest_windows_.end()) {
        UIWindow* window = (UIWindow*)receiver;
        std::vector<void*>* emptied = &emptied_windows_;
        runOnMainThread(^{
            auto mine = std::find(emptied->begin(), emptied->end(), (void*)window);
            if (mine == emptied->end()) return;
            emptied->erase(mine);
            if (window.hidden) {
                IMP hide = class_getMethodImplementation([UIWindow class], @selector(setHidden:));
                ((void (*)(id, SEL, BOOL))hide)(window, @selector(setHidden:), NO);
                NSLog(@"ios32: the guest put a view into a window it had emptied; shown again");
            }
        });
    }
#endif
    // The same floor the ARC path has, for the message spelling of it. An
    // app of this era is written in MRC and sends -release directly; the
    // reasons it can send more of them than it sent retains are the ones the
    // note there gives.
    //
    // A Swift stand-in belongs on this list too, and its absence was a
    // use-after-free the ARC path never saw because these apps do not use ARC.
    // swiftProxyFor makes an Ios32OpaqueSwiftObject with class_createInstance
    // and lets the map own that one reference for the session -- but the map's
    // reference is not banked, so an MRC guest that releases the object more
    // than it retained walked that reference off and freed the proxy while the
    // map still pointed at it. NSZombie caught it directly (a freed
    // Ios32OpaqueSwiftObject sent -release under heavy play), and the block it
    // freed is exactly the kind that gets reissued as a touch, a view, or an
    // attributed string and then read as a corpse in a framework nobody
    // suspects. Gated here, the release is declined once the guest's own
    // retains are spent, so the map's reference stands and the proxy lives.
    //
    // But for an object Swift counts, whose own method the send goes on to:
    // the reference given back may have been taken by objc_retain, which wrote
    // nothing here, and declined it stayed. See swift_counts.mm.
    if (!super && !stret && receiver && (cs.more & CachedSel::kCountsReference) &&
        !object_isClass(receiver) &&
        ledgered(recv_handle) && !swiftCounting(recv_handle).retain) {
        // A touch and its event belong to UIKit for the length of a touch
        // sequence and to nobody else. The guest reads a location out of one
        // inside -touches...:withEvent: and is told, by the documentation the
        // era's apps were written against, not to hold it past the sequence --
        // and UIKit keeps it alive for the whole of it. So the guest's own
        // retain and release of one do nothing to the real count, which is the
        // one guarantee the guest cannot drop a touch UIKit is still holding.
        // The ledger below balances a retain against a release, but a touch was
        // dying anyway: -[UITouchesEvent _clearTouches] on the phone released
        // one whose memory had been freed and reused, with nothing of the
        // guest's on the stack. An autorelease that drains at a moment the
        // device never would is enough to do it; a no-op cannot.
        if ((strcmp(sel_name, "retain") == 0 ||
             strcmp(sel_name, "release") == 0 ||
             strcmp(sel_name, "autorelease") == 0) &&
            uikitOwnsLifetime(receiver)) {
            ++messages_;
            returnToGuest(interpreter,
                          strcmp(sel_name, "release") == 0 ? 0u : recv_handle);
            result.handled = true;
            return result;
        }
        // A -dealloc the guest sends a framework's object itself is its last
        // reference let go, not the object taken apart under everyone else's.
        // An app of this era does it -- wrongly, and harmlessly on the phone
        // of its day, where -[NSDictionary initWithContentsOfFile:] answered an
        // object nobody else held. A guest can deallocate the plist dictionaries
        // it reads; here that initialiser also leaves one reference in the
        // autorelease pool and the handle table holds two, and the pool's
        // release reached a freed dictionary at the pop of the perform the
        // guest's whole loop runs in. The guest's own instances are taken apart
        // where their dealloc lands (see guestDealloc), so this is a
        // framework's object only.
        if (sel_name[0] == 'd' && strcmp(sel_name, "dealloc") == 0 &&
            !isGuestInstance(receiver)) {
            const bool owned = guestMayRelease(receiver);
            static uint32_t said = 0;
            if (++said <= 8) {
                NSLog(@"ios32: the guest sent -dealloc to %s %#x (rc %ld); %s",
                      class_getName(receiver_class), recv_handle,
                      (long)CFGetRetainCount((CFTypeRef)receiver),
                      owned ? "its reference is let go instead"
                            : "it held none, so nothing is done");
            }
            if (owned) [receiver release];
            ++messages_;
            returnToGuest(interpreter, 0);
            result.handled = true;
            return result;
        }
        // A pool's -drain where its boundary may already have been popped is
        // answered and goes no further; see guestPoolIsOpenHere.
        if (sel_name[0] == 'd' && strcmp(sel_name, "drain") == 0) {
            static Class pool_class = objc_getClass("NSAutoreleasePool");
            if (classDescendsFrom((const void*)receiver_class, pool_class) &&
                !guestPoolIsOpenHere(receiver)) {
                static uint64_t declined = 0;
                if (++declined <= 3) {
                    NSLog(@"ios32: -drain of a pool made outside this call into "
                          @"the guest; left to the host's own pool");
                }
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
            if (classDescendsFrom((const void*)receiver_class, pool_class)) {
                std::lock_guard<std::mutex> lock(guest_pools_mutex_);
                noteDrainedPool(recv_handle);
            }
        }
        // The count the guest is told is the one a device of its day would
        // have told it, as near as this side can say: the object's own, less
        // what this bridge holds of it and what it declined below. See
        // guestRetainCount. A class of the guest's that answers the question
        // itself is asked, as ever.
        if (strcmp(sel_name, "retainCount") == 0) {
            if (!guestImplements(receiver, "retainCount")) {
                const unsigned long real = (unsigned long)[receiver retainCount];
                ++messages_;
                returnToGuest(interpreter, guestRetainCount(recv_handle, receiver, real));
                result.handled = true;
                return result;
            }
        } else
        if (strcmp(sel_name, "retain") == 0) {
            guestTookReference(receiver);
        } else if ((strcmp(sel_name, "release") == 0 ||
                    strcmp(sel_name, "autorelease") == 0) &&
                   !guestMayRelease(receiver) &&
                   !(sel_name[0] == 'r' &&
                     guestPoolReleasePopsHere(receiver, (const void*)receiver_class,
                                              recv_handle))) {
            // Except a pool's -release, which is declined for a reason of its
            // own and is the guest finishing with the pool: see
            // disposeOfGuestPool. A guest can send it every frame.
            static Class pool_class = objc_getClass("NSAutoreleasePool");
            if (sel_name[0] == 'r' && classDescendsFrom((const void*)receiver_class, pool_class)) {
                disposeOfGuestPool(receiver);
                ++messages_;
                returnToGuest(interpreter, 0);
                result.handled = true;
                return result;
            }
            // Said by class and counted by object: a -release the guest
            // believes happened is one its next -retainCount has to show, or
            // `while ([d retainCount] > 1) [d release];` never ends. See
            // noteDeclinedRelease.
            noteDeclinedRelease(receiver, class_getName(receiver_class), sel_name,
                                recv_handle, sel_name[0] == 'r');
            ++messages_;
            returnToGuest(interpreter, recv_handle);
            result.handled = true;
            return result;
        } else if (strcmp(sel_name, "release") == 0) {
            // Counted, and on its way to the object. Where it was the last
            // reference the guest had to a window it made, the window goes
            // from the screen before the send, as it went inside this very
            // -release on a device. See guestLetGoOfItsLast.
            guestLetGoOfItsLast(receiver);
        } else if (strcmp(sel_name, "autorelease") == 0) {
            guestLeftItToAPool(receiver);
        }
    } else if (!super && !stret && receiver && (cs.more & CachedSel::kCountsReference) &&
               any_watched_instances_.load(std::memory_order_relaxed) &&
               !object_isClass(receiver)) {
        // And an instance of the guest's own, whose counts are its own and
        // go on to the object as they always did: a window of a guest class
        // is only counted on the way past. See watchInstanceForLastReference.
        if (strcmp(sel_name, "retain") == 0) guestInstanceRetained(receiver);
        else if (strcmp(sel_name, "release") == 0) guestLetGoOfItsLast(receiver);
        else if (strcmp(sel_name, "autorelease") == 0) guestLeftItToAPool(receiver);
    }
