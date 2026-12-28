// Part of core/src/bridge/cg_bridge.mm: CgBridge::call()'s chain: rects and transforms, UIGraphics, CFBundle, CFPreferences, AddressBook and MediaPlayer.
    if (sym == "_CGRectIsNull") {
        ++calls_;
        ret(CGRectIsNull(rect()));
        return true;
    }
    if (sym == "_CGRectIntersectsRect") {
        ++calls_;
        CGRect r1 = rect(), r2 = rect();
        ret(CGRectIntersectsRect(r1, r2));
        return true;
    }
    if (sym == "_CGRectEqualToRect") {
        ++calls_;
        CGRect r1 = rect(), r2 = rect();
        ret(CGRectEqualToRect(r1, r2));
        return true;
    }
    if (sym == "_CGRectApplyAffineTransform") {
        ++calls_;
        uint32_t out = a.u();
        CGRect r = rect();
        CGRect v = CGRectApplyAffineTransform(r, xform());
        stret(out, {v.origin.x, v.origin.y, v.size.width, v.size.height});
        return true;
    }
    if (sym == "_CGRectIntersection") {
        ++calls_;
        uint32_t out = a.u();
        CGRect r1 = rect(), r2 = rect();
        CGRect v = CGRectIntersection(r1, r2);
        stret(out, {v.origin.x, v.origin.y, v.size.width, v.size.height});
        return true;
    }
    if (sym == "_CGRectInset" || sym == "_CGRectOffset") {
        ++calls_;
        uint32_t out = a.u();
        CGRect r = rect();
        CGFloat dx = cgfIn(), dy = cgfIn();
        CGRect v = sym == "_CGRectInset" ? CGRectInset(r, dx, dy)
                                         : CGRectOffset(r, dx, dy);
        stret(out, {v.origin.x, v.origin.y, v.size.width, v.size.height});
        return true;
    }
    // Two rects out and none back, so no hidden pointer leads the list: the
    // buffers are declared arguments like any other and arrive after the rect.
    if (sym == "_CGRectDivide") {
        ++calls_;
        CGRect r = rect();
        uint32_t slice_out = a.u(), rest_out = a.u();
        CGFloat amount = cgfIn();
        CGRectEdge edge = static_cast<CGRectEdge>(a.u());
        CGRect slice = CGRectZero, rest = CGRectZero;
        CGRectDivide(r, &slice, &rest, amount, edge);
        stret(slice_out,
              {slice.origin.x, slice.origin.y, slice.size.width, slice.size.height});
        stret(rest_out,
              {rest.origin.x, rest.origin.y, rest.size.width, rest.size.height});
        return true;
    }

    if (sym == "_CGRectContainsPoint") {
        ++calls_;
        // The rect fills r0..r3 and the point follows it on the stack, which is
        // exactly the order the argument reader walks in.
        CGRect r = rect();
        const CGFloat px = cgfIn(), py = cgfIn();
        CGPoint p = CGPointMake(px, py);
        ret(CGRectContainsPoint(r, p));
        return true;
    }

    // -------------------------------------------------- CGAffineTransform
    if (sym == "_CGAffineTransformMakeRotation" || sym == "_CGAffineTransformRotate") {
        ++calls_;
        uint32_t out = a.u();
        bool concat = sym == "_CGAffineTransformRotate";
        CGAffineTransform t = concat ? xform() : CGAffineTransformIdentity;
        CGFloat angle = cgfIn();
        CGAffineTransform r = concat ? CGAffineTransformRotate(t, angle)
                                     : CGAffineTransformMakeRotation(angle);
        stret(out, {r.a, r.b, r.c, r.d, r.tx, r.ty});
        return true;
    }
    if (sym == "_CGAffineTransformScale") {
        ++calls_;
        uint32_t out = a.u();
        CGAffineTransform t = xform();
        CGFloat sx = cgfIn(), sy = cgfIn();
        CGAffineTransform r = CGAffineTransformScale(t, sx, sy);
        stret(out, {r.a, r.b, r.c, r.d, r.tx, r.ty});
        return true;
    }
    if (sym == "_CGAffineTransformMakeTranslation" ||
        sym == "_CGAffineTransformTranslate") {
        ++calls_;
        uint32_t out = a.u();
        bool concat = sym == "_CGAffineTransformTranslate";
        CGAffineTransform t = concat ? xform() : CGAffineTransformIdentity;
        CGFloat tx = cgfIn(), ty = cgfIn();
        CGAffineTransform r = concat ? CGAffineTransformTranslate(t, tx, ty)
                                     : CGAffineTransformMakeTranslation(tx, ty);
        stret(out, {r.a, r.b, r.c, r.d, r.tx, r.ty});
        return true;
    }
    if (sym == "_CGAffineTransformMakeScale") {
        ++calls_;
        uint32_t out = a.u();
        CGFloat sx = cgfIn(), sy = cgfIn();
        CGAffineTransform r = CGAffineTransformMakeScale(sx, sy);
        stret(out, {r.a, r.b, r.c, r.d, r.tx, r.ty});
        return true;
    }
    // Twelve words of arguments after the hidden pointer, and the order is the
    // one that matters: concat applies t1 and then t2, so reading them the
    // wrong way round is a transform that is silently the inverse composition.
    // cocos2d walks a node's parents with this to turn a touch into node
    // space, which is every button of a game built on it.
    if (sym == "_CGAffineTransformConcat") {
        ++calls_;
        uint32_t out = a.u();
        CGAffineTransform t1 = xform(), t2 = xform();
        CGAffineTransform r = CGAffineTransformConcat(t1, t2);
        stret(out, {r.a, r.b, r.c, r.d, r.tx, r.ty});
        return true;
    }
    // A singular matrix has no inverse and CoreGraphics answers with the matrix
    // it was given, which is the behaviour the guest was written against.
    if (sym == "_CGAffineTransformInvert") {
        ++calls_;
        uint32_t out = a.u();
        CGAffineTransform r = CGAffineTransformInvert(xform());
        stret(out, {r.a, r.b, r.c, r.d, r.tx, r.ty});
        return true;
    }
    if (sym == "_CGAffineTransformIsIdentity") {
        ++calls_;
        ret(CGAffineTransformIsIdentity(xform()));
        return true;
    }
    // UIKit's, not CoreGraphics', and the one place a size comes back through
    // the hidden buffer rather than going out through the argument list.
    if (sym == "_CGSizeFromString") {
        ++calls_;
        uint32_t out = a.u();
        id s = static_cast<id>(obj(a.u()));
        CGSize size = s ? CGSizeFromString(s) : CGSizeZero;
        stret(out, {size.width, size.height});
        return true;
    }

    // -------------------------------------------------------- UIGraphics
    //
    // A context of no size is not made, and the end that matches it is not
    // sent. The era's UIKit logged "failed to allocate" and went on; this one
    // raises NSInternalInconsistencyException, and a guest's image decoder may
    // ask for one whenever a picture has not loaded yet -- the raise comes up
    // through the decoder and ends the session. Which begins were real is kept
    // per thread, because the stack is per thread.
    static thread_local std::vector<bool> image_contexts;
    // The scale of the screen the guest is shown, as -[UIScreen scale] is
    // answered it: 2 unless the screen's spec names another; nought, which
    // is UIKit's own main screen, where no screen is told at all.
    auto toldScreenScale = []() -> CGFloat {
        const char* spec = screenOverride();
        if (!spec) return 0;
        CGFloat told = 2;
        if (const char* at = strchr(spec, '@')) told = atof(at + 1);
        return told > 0 ? told : 2;
    };
    auto beginImage = [&](CGFloat w, CGFloat h, bool opaque, CGFloat scale, bool with_options) {
        if (!(w > 0) || !(h > 0)) {
            image_contexts.push_back(false);
            static uint32_t said = 0;
            if (++said <= 10) {
                NSLog(@"ios32: an image context of %.0fx%.0f was asked for; none is "
                      @"made, as the era's UIKit made none", w, h);
            }
            return;
        }
        image_contexts.push_back(true);
        // A scale of nought is the main screen's: the screen the guest is
        // shown, 2 on an iPhone 5, not the host's 3 -- a 10x10 context of
        // 20x20 pixels there was one of 30x30 here
        // (fw.graphics.imageContext.*.scale0).
        if (with_options && !(scale > 0)) scale = toldScreenScale();
        if (with_options) UIGraphicsBeginImageContextWithOptions(CGSizeMake(w, h), opaque, scale);
        else UIGraphicsBeginImageContext(CGSizeMake(w, h));
    };
    if (sym == "_UIGraphicsBeginImageContext") {
        ++calls_;
        CGFloat w = a.cgf(), h = a.cgf();
        beginImage(w, h, false, 0, false);
        return true;
    }
    if (sym == "_UIGraphicsBeginImageContextWithOptions") {
        ++calls_;
        CGFloat w = a.cgf(), h = a.cgf();
        BOOL opaque = a.u() != 0;
        CGFloat scale = a.cgf();
        beginImage(w, h, opaque, scale, true);
        return true;
    }
    if (sym == "_UIGraphicsEndImageContext") {
        ++calls_;
        bool real = true;
        if (!image_contexts.empty()) {
            real = image_contexts.back();
            image_contexts.pop_back();
        }
        if (real) UIGraphicsEndImageContext();
        return true;
    }
    if (sym == "_UIGraphicsGetCurrentContext") {
        ++calls_;
        CGContextRef c = UIGraphicsGetCurrentContext();
        // Its size in points while it is current, for a guest that keeps the
        // context and asks for its bytes later, outside the -drawRect: that
        // handed it out -- when its clip no longer says. See
        // _CGBitmapContextGetData.
        if (c) {
            const CGRect clip = CGContextGetClipBoundingBox(c);
            // A view's context may be a new one every frame; the oldest are
            // let go rather than kept for the life of the session.
            if (view_ctx_size_.size() > 256) view_ctx_size_.clear();
            if (!CGRectIsNull(clip) && !CGRectIsInfinite(clip) && clip.size.width > 0)
                view_ctx_size_[(const void*)c] = {
                    static_cast<uint32_t>(std::lround(clip.origin.x + clip.size.width)),
                    static_cast<uint32_t>(std::lround(clip.origin.y + clip.size.height))};
        }
        give(c);
        // And the word it was given, where this is the context of the
        // -drawRect: that is running: the one a guest may keep.
        noteContextHanded(c, cpu.r[0]);
        return true;
    }
    if (sym == "_UIGraphicsGetImageFromCurrentImageContext") {
        ++calls_;
        // Nothing, from a context that was never made -- not the picture of
        // whichever one is underneath it.
        if (!image_contexts.empty() && !image_contexts.back()) {
            give(nullptr);
            return true;
        }
        give(UIGraphicsGetImageFromCurrentImageContext());
        return true;
    }
    if (sym == "_UIGraphicsPushContext") {
        ++calls_;
        if (void* p = obj(a.u())) UIGraphicsPushContext(static_cast<CGContextRef>(p));
        return true;
    }
    if (sym == "_UIGraphicsPopContext") {
        ++calls_;
        UIGraphicsPopContext();
        return true;
    }
    // Encoding an image the guest holds. What comes back is an NSData the
    // guest writes to a file or POSTs, so it crosses as a handle like any
    // other object -- nothing about the bytes crosses here. Autoreleased
    // rather than a +1 from a Create, unlike everything else in this file;
    // handing it to give() is what keeps it alive past the pool the pump
    // drains between turns, because the handle table takes its own reference.
    if (sym == "_UIImagePNGRepresentation") {
        ++calls_;
        id img = static_cast<id>(obj(a.u()));
        // Without the chunks iOS 9 did not write (CgBridge::pngAsIOS9Wrote),
        // and autoreleased as UIKit's own answer is.
        NSData* png = img ? UIImagePNGRepresentation((UIImage*)img) : nil;
        void* wrote = png ? pngAsIOS9Wrote((void*)png) : nullptr;
        give(wrote ? (void*)[(id)wrote autorelease] : nullptr);
        return true;
    }
    if (sym == "_UIImageJPEGRepresentation") {
        ++calls_;
        id img = static_cast<id>(obj(a.u()));
        CGFloat quality = a.cgf();
        give(img ? (void*)UIImageJPEGRepresentation((UIImage*)img, quality)
                 : nullptr);
        return true;
    }
    // UIKit's rect fills, which take the current context implicitly.
    if (sym == "_UIRectFill" || sym == "_UIRectFrame" ||
        sym == "_UIRectClip") {
        ++calls_;
        CGRect r = rect();
        if (sym == "_UIRectFill") UIRectFill(r);
        else if (sym == "_UIRectFrame") UIRectFrame(r);
        else UIRectClip(r);
        return true;
    }
    if (sym == "_UIRectFillUsingBlendMode" ||
        sym == "_UIRectFrameUsingBlendMode") {
        ++calls_;
        CGRect r = rect();
        auto mode = static_cast<CGBlendMode>(a.u());
        if (sym == "_UIRectFillUsingBlendMode") UIRectFillUsingBlendMode(r, mode);
        else UIRectFrameUsingBlendMode(r, mode);
        return true;
    }
    // Geometry as text, which is what an app of this era logs. The struct
    // arrives by value in guest words, in declaration order. Written as the
    // guest's UIKit wrote it, each CGFloat at eight digits, because a
    // guest's CGFloat is a float: "{0.1, -2}" on the iPhone 5 where today's
    // writes "{0.10000000149011612, -2}" (fw.foundation.NSStringFrom). The
    // braces and the commas are the same text as today's. See
    // ios32::eraCGFloatText.
    auto era = [](std::initializer_list<CGFloat> values, const char* open, const char* close) {
        std::string out = open;
        bool first = true;
        for (CGFloat v : values) {
            if (!first) out += ", ";
            out += eraCGFloatText(v);
            first = false;
        }
        out += close;
        return out;
    };
    if (sym == "_NSStringFromCGPoint" || sym == "_NSStringFromCGSize") {
        ++calls_;
        CGFloat x = a.cgf(), y = a.cgf();
        give((void*)@(era({x, y}, "{", "}").c_str()));
        return true;
    }
    if (sym == "_NSStringFromCGRect") {
        ++calls_;
        const CGRect r = rect();
        give((void*)@(("{" + era({r.origin.x, r.origin.y}, "{", "}") + ", " +
                       era({r.size.width, r.size.height}, "{", "}") + "}")
                          .c_str()));
        return true;
    }
    if (sym == "_NSStringFromCGAffineTransform") {
        ++calls_;
        const CGAffineTransform t = xform();
        give((void*)@(era({t.a, t.b, t.c, t.d, t.tx, t.ty}, "[", "]").c_str()));
        return true;
    }
    if (sym == "_NSStringFromUIEdgeInsets") {
        ++calls_;
        UIEdgeInsets i;
        i.top = a.cgf();
        i.left = a.cgf();
        i.bottom = a.cgf();
        i.right = a.cgf();
        give((void*)@(era({i.top, i.left, i.bottom, i.right}, "{", "}").c_str()));
        return true;
    }
    // Saving to the photo library, and -- whether or not that happens --
    // telling the guest it is over.
    //
    // This was accepted and not done, on the reasoning that the library is the
    // person's rather than the guest's. What that missed is the completion:
    // the function returns void and reports through a selector UIKit sends
    // back on the target the guest supplied, so a guest that waits for it
    // waits for ever. A camera app that puts up a "Saving" spinner, calls this,
    // and turns the spinner off in -image:didFinishSavingWithError:contextInfo:
    // sits on that spinner forgetting nothing and finishing nothing.
    //
    // So the save is really made and the callback is really sent. The person
    // pressed a save button in an app they chose to run; doing neither half of
    // that silently is the wrong kind of caution. NSPhotoLibraryAddUsageDescription
    // in Info-ios32.plist is what the system asks them on the first one.
    //
    // The completion is built here rather than sent from the guest's side
    // because the guest's target is a synthesised Objective-C object like any
    // other: an NSInvocation against it goes back through the trampoline that
    // every other callback uses. It is sent on the main thread and without
    // waiting, which is where and how UIKit sends it.
    if (sym == "_UIImageWriteToSavedPhotosAlbum") {
        ++calls_;
        UIImage* image = (UIImage*)obj(a.u());
        const uint32_t target_handle = a.u();
        const uint32_t selector_addr = a.u();
        a.u();  // contextInfo: a guest pointer, and nil in every caller seen
        if (image) UIImageWriteToSavedPhotosAlbum(image, nil, nil, nullptr);
        id target = (id)objc.objectFor(target_handle);
        const char* name = selector_addr && memory.isMapped(selector_addr)
                               ? reinterpret_cast<const char*>(memory.host(selector_addr))
                               : nullptr;
        SEL done = name && *name ? sel_registerName(name) : nullptr;
        if (target && done && [target respondsToSelector:done]) {
            NSMethodSignature* sig = [target methodSignatureForSelector:done];
            NSInvocation* inv = [NSInvocation invocationWithMethodSignature:sig];
            inv.target = target;
            inv.selector = done;
            // Filled by position and only as far as the signature goes: the
            // three-argument form is the documented one, and a guest that
            // declared fewer is answered with what it asked for.
            UIImage* saved = image;
            NSError* failure = nil;
            void* context = nullptr;
            if (sig.numberOfArguments > 2) [inv setArgument:&saved atIndex:2];
            if (sig.numberOfArguments > 3) [inv setArgument:&failure atIndex:3];
            if (sig.numberOfArguments > 4) [inv setArgument:&context atIndex:4];
            [inv retainArguments];
            [inv performSelectorOnMainThread:@selector(invoke)
                                  withObject:nil
                               waitUntilDone:NO];
        } else if (target) {
            NSLog(@"ios32: the guest asked to be told when its picture was "
                  @"saved, through -%s, which it does not answer",
                  name ? name : "?");
        }
        return true;
    }

    // The same arrangement for a movie: saved, and the guest told at once
    // through -video:didFinishSavingWithError:contextInfo:, or whatever
    // selector it named, with the path it gave and the context it gave.
    if (sym == "_UISaveVideoAtPathToSavedPhotosAlbum") {
        ++calls_;
        NSString* path = (NSString*)obj(a.u());
        const uint32_t target_handle = a.u();
        const uint32_t selector_addr = a.u();
        const uint32_t context_word = a.u();
        if ([path isKindOfClass:NSString.class] && UIVideoAtPathIsCompatibleWithSavedPhotosAlbum(path))
            UISaveVideoAtPathToSavedPhotosAlbum(path, nil, nil, nullptr);
        id target = (id)objc.objectFor(target_handle);
        const char* name = selector_addr && memory.isMapped(selector_addr)
                               ? reinterpret_cast<const char*>(memory.host(selector_addr))
                               : nullptr;
        SEL done = name && *name ? sel_registerName(name) : nullptr;
        if (target && done && [target respondsToSelector:done]) {
            NSMethodSignature* sig = [target methodSignatureForSelector:done];
            NSInvocation* inv = [NSInvocation invocationWithMethodSignature:sig];
            inv.target = target;
            inv.selector = done;
            NSString* saved = path;
            NSError* failure = nil;
            void* context = reinterpret_cast<void*>(static_cast<uintptr_t>(context_word));
            if (sig.numberOfArguments > 2) [inv setArgument:&saved atIndex:2];
            if (sig.numberOfArguments > 3) [inv setArgument:&failure atIndex:3];
            if (sig.numberOfArguments > 4) [inv setArgument:&context atIndex:4];
            [inv retainArguments];
            [inv performSelectorOnMainThread:@selector(invoke) withObject:nil waitUntilDone:NO];
        }
        return true;
    }

    // --------------------------------------------------- CoreFoundation
    // CFRetain, and not CFRelease: that one is answered by the bridge's own
    // chain, which is asked before any of the bridges it hands on to (see
    // ObjCBridge::dispatchCore, and the `_CFRelease` arm in
    // objc_bridge/dispatch_cf_sockets_log.mm). The release was written out
    // here as well, word for word the same answer, and no call ever reached
    // it -- which is how IOS32_CFWATCH, which lived in it, came to print
    // nothing.
    //
    // A standard container's callback has the object behind an allocator.
    if (sym == "_CFRetain" || sym == "_ios32_collection_retain") {
        ++calls_;
        if (sym != "_CFRetain") a.u();
        const uint32_t word = a.u();
        ret(word);
        // The camera's two tokens are guest addresses rather than handles, so
        // they resolve to nothing here and a retain of one used to do nothing
        // at all. The frame behind them is alive only while somebody holds it
        // -- GPUImage retains the sample buffer inside the delegate and reads
        // it on a queue of its own -- so this is where that hold is recorded.
        // See ObjCBridge::cameraTokenRef.
        if (objc.cameraTokenRef(word, true)) return true;
        void* p = obj(word);
        // Only what the host can count. A guest block resolves to its own
        // address in the window, whose isa is a guest cell, and ReactiveCocoa
        // keeps its blocks as CFBridgingRetain([block copy]) and lets them go
        // with CFRelease: the first -[RACDisposable dealloc] takes libobjc into
        // a 32-bit isa. A guest object's count is the guest's own business, as
        // it is for objc_release.
        if (p && !objc.messageable(p)) p = nullptr;
        // Through the guest's ledger, as every other way it takes and gives
        // back a reference is; see ObjCBridge::guestTookReference.
        if (p) {
            CFRetain(p);
            if (objc.ledgered(word)) objc.guestTookReference(p);
            else objc.guestInstanceRetained(p);
        }
        return true;
    }
    // A copying container's, which is a string's copy, the guest's to release.
    if (sym == "_ios32_collection_copy") {
        ++calls_;
        a.u();  // allocator
        const uint32_t word = a.u();
        void* p = obj(word);
        ret(word);
        if (p && objc.messageable(p) && CFGetTypeID(p) == CFStringGetTypeID())
            give((void*)CFStringCreateCopy(nullptr, (CFStringRef)p));
        return true;
    }
    // The guest's own bundle, not the launcher's.
    //
    // Hand-written rather than generated for the same reason +[NSBundle
    // mainBundle] is intercepted: the generated form calls the real function,
    // which answers the bundle of the process -- and the process is the
    // launcher. Seven of the staged apps ask, and everything downstream of the
    // answer is wrong by the same amount: CFBundleGetIdentifier said
    // jp.i4m1k0su.ios32, and CFBundleGetValueForInfoDictionaryKey read the
    // launcher's Info.plist. Those two need no shim of their own once this one
    // is right, because the bundle is their argument -- which held for the
    // identifier and not for the dictionary; see _CFBundleGetInfoDictionary
    // in foundation().
    //
    // A Get, so the reference is the bridge's and the guest is handed the same
    // one every time; see ObjCBridge::guestCFBundle.
    if (sym == "_CFBundleGetMainBundle") {
        ++calls_;
        give(objc.guestCFBundle());
        return true;
    }
    // Where the guest's own bundle is, said where -bundlePath says it: the
    // short link inside the guest's home. A device's bundle has the home and
    // its Documents beside it, and games build their saves as this URL plus
    // "/../Documents/...". The generated bridge answered the bundle's real
    // URL, in the launcher's staging directory, so those saves went into the
    // launcher's own Documents or, where the staging directory has none,
    // nowhere -- and a guest can die on the null its save gives back. Any other
    // bundle is answered as it was.
    if (sym == "_CFBundleCopyBundleURL") {
        ++calls_;
        void* bundle = obj(a.u());
        if (bundle && bundle == objc.guestCFBundle() && !objc.guestBundleShownPath().empty()) {
            give((void*)[[NSURL fileURLWithPath:@(objc.guestBundleShownPath().c_str())
                                    isDirectory:YES] retain]);
        } else {
            give(bundle ? (void*)CFBundleCopyBundleURL((CFBundleRef)bundle) : nullptr);
        }
        return true;
    }
    // The localisations a bundle has: what its Info.plist lists and what
    // .lproj directories it carries. CoreFoundation now adds the development
    // region at the end whenever it is not among them; the CF of a phone of
    // this era named it only when there was nothing else. A bundle whose
    // development region is a word of its own -- in neither list, with no
    // directory -- was told about a ninth language that does not exist, and a
    // guest that loads its strings for every language it is told of opens
    // nothing for that one and reads through the null stream. So the region
    // CF appended is taken off again when the bundle has other localisations
    // and it is neither listed nor a directory. A bundle with nothing else
    // keeps it, as it always did.
    if (sym == "_CFBundleCopyBundleLocalizations") {
        ++calls_;
        auto bundle = (CFBundleRef)obj(a.u());
        CFArrayRef host = bundle ? CFBundleCopyBundleLocalizations(bundle) : nullptr;
        const CFIndex n = host ? CFArrayGetCount(host) : 0;
        CFStringRef dev = bundle ? CFBundleGetDevelopmentRegion(bundle) : nullptr;
        if (n > 1 && dev && CFEqual(CFArrayGetValueAtIndex(host, n - 1), dev) &&
            !CFArrayContainsValue(host, CFRangeMake(0, n - 1), dev)) {
            CFTypeRef listed = CFBundleGetValueForInfoDictionaryKey(bundle, CFSTR("CFBundleLocalizations"));
            const bool in_plist = listed && CFGetTypeID(listed) == CFArrayGetTypeID() &&
                                  CFArrayContainsValue((CFArrayRef)listed,
                                                       CFRangeMake(0, CFArrayGetCount((CFArrayRef)listed)), dev);
            bool has_dir = false;
            if (CFURLRef url = CFBundleCopyBundleURL(bundle)) {
                NSString* dir = [[(NSURL*)url path]
                    stringByAppendingPathComponent:[(NSString*)dev stringByAppendingPathExtension:@"lproj"]];
                BOOL is_dir = NO;
                has_dir = [NSFileManager.defaultManager fileExistsAtPath:dir isDirectory:&is_dir] && is_dir;
                CFRelease(url);
            }
            if (!in_plist && !has_dir) {
                CFMutableArrayRef kept = CFArrayCreateMutableCopy(nullptr, 0, host);
                CFArrayRemoveValueAtIndex(kept, n - 1);
                CFRelease(host);
                host = kept;
            }
        }
        give((void*)host);
        return true;
    }
    // And the URLs of what is inside it, on the same terms: CF answers the
    // guest's bundle where it really is, and the simulator's container makes
    // that two hundred bytes before the file's own name. A guest of this era
    // can write the URL out with CFURLGetFileSystemRepresentation into 256
    // bytes on its stack; past that CF writes an empty string, fopen("")
    // fails, the stream is null and what it loads from it is read through.
    // NSBundle's answers were already the short link's; these join them. A
    // device's container is ninety bytes, which is why nothing of the time
    // overran.
    auto guestShortURL = [&](CFURLRef url) -> CFURLRef {  // takes and gives +1
        if (!url || objc.guestBundleShownPath().empty()) return url;
        CFURLRef root = CFBundleCopyBundleURL((CFBundleRef)objc.guestCFBundle());
        if (!root) return url;
        // Standardised on both sides: /private/var on a device is /var in the
        // URL one call answers and /private/var in the next.
        NSString* from = [[(NSURL*)root absoluteURL].path stringByStandardizingPath];
        NSString* path = [[(NSURL*)url absoluteURL].path stringByStandardizingPath];
        CFRelease(root);
        if (!from.length || ![path hasPrefix:from] ||
            (path.length > from.length && [path characterAtIndex:from.length] != '/'))
            return url;
        NSString* shown = [@(objc.guestBundleShownPath().c_str())
            stringByAppendingString:[path substringFromIndex:from.length]];
        CFURLRef made = (CFURLRef)[[NSURL fileURLWithPath:shown
                                               isDirectory:CFURLHasDirectoryPath(url)] retain];
        CFRelease(url);
        return made;
    };
    if (sym == "_CFBundleCopyResourceURL" || sym == "_CFBundleCopyResourceURLForLocalization" ||
        sym == "_CFBundleCopyResourcesDirectoryURL" || sym == "_CFBundleCopyResourceURLsOfType" ||
        sym == "_CFBundleCopyResourceURLsOfTypeForLocalization") {
        ++calls_;
        auto bundle = (CFBundleRef)obj(a.u());
        const bool guests = bundle && bundle == objc.guestCFBundle();
        CFTypeRef made = nullptr;
        if (sym == "_CFBundleCopyResourcesDirectoryURL") {
            made = bundle ? CFBundleCopyResourcesDirectoryURL(bundle) : nullptr;
        } else if (sym == "_CFBundleCopyResourceURL" ||
                   sym == "_CFBundleCopyResourceURLForLocalization") {
            auto name = (CFStringRef)obj(a.u());
            auto type = (CFStringRef)obj(a.u());
            auto dir = (CFStringRef)obj(a.u());
            if (bundle && sym == "_CFBundleCopyResourceURL") {
                made = CFBundleCopyResourceURL(bundle, name, type, dir);
            } else if (bundle) {
                auto loc = (CFStringRef)obj(a.u());
                made = CFBundleCopyResourceURLForLocalization(bundle, name, type, dir, loc);
            }
        } else {
            auto type = (CFStringRef)obj(a.u());
            auto dir = (CFStringRef)obj(a.u());
            CFArrayRef urls = nullptr;
            if (bundle && sym == "_CFBundleCopyResourceURLsOfType") {
                urls = CFBundleCopyResourceURLsOfType(bundle, type, dir);
            } else if (bundle) {
                auto loc = (CFStringRef)obj(a.u());
                urls = CFBundleCopyResourceURLsOfTypeForLocalization(bundle, type, dir, loc);
            }
            if (urls && guests) {
                CFMutableArrayRef shown = CFArrayCreateMutable(nullptr, 0, &kCFTypeArrayCallBacks);
                for (CFIndex i = 0, n = CFArrayGetCount(urls); i < n; ++i) {
                    CFURLRef u = guestShortURL(
                        (CFURLRef)CFRetain(CFArrayGetValueAtIndex(urls, i)));
                    CFArrayAppendValue(shown, u);
                    CFRelease(u);
                }
                CFRelease(urls);
                urls = shown;
            }
            give((void*)urls);
            return true;
        }
        if (made && guests) made = guestShortURL((CFURLRef)made);
        give((void*)made);
        return true;
    }
    // And its executable, on the same terms. The guest's CF bundle is not the
    // process's main bundle, and CF answers such a bundle's executable with a
    // URL relative to the bundle the first time it is asked -- the executable's
    // bare name with the bundle as its base, whose file system path has no
    // slash in it -- and
    // with the absolute one after that. A phone's main bundle answers the
    // absolute path every time. A guest that takes the last component off that
    // path with a loop that stops at a slash and at nothing else zeroes its
    // own stack downwards until it faults. Any other bundle is CF's answer.
    if (sym == "_CFBundleCopyExecutableURL") {
        ++calls_;
        void* bundle = obj(a.u());
        if (bundle && bundle == objc.guestCFBundle() && !objc.guestBundleShownPath().empty()) {
            id exe = (id)CFBundleGetValueForInfoDictionaryKey((CFBundleRef)bundle,
                                                             kCFBundleExecutableKey);
            if ([exe isKindOfClass:[NSString class]] && [(NSString*)exe length]) {
                NSString* shown = @(objc.guestBundleShownPath().c_str());
                give((void*)[[NSURL fileURLWithPath:[shown stringByAppendingPathComponent:exe]
                                        isDirectory:NO] retain]);
                return true;
            }
        }
        give(bundle ? (void*)CFBundleCopyExecutableURL((CFBundleRef)bundle) : nullptr);
        return true;
    }
    // Where the guest may write, in CoreFoundation's spelling. NSHomeDirectory
    // has answered the guest's own container for a long time and this answered
    // the launcher's, which is the same split HOME had; see
    // ObjCBridge::guestEnvironment. A Copy, so the guest owns what it is given.
    if (sym == "_CFCopyHomeDirectoryURL") {
        ++calls_;
        NSString* home = @(objc.guestHome().c_str());
        if (!objc.guestHome().empty()) {
            give((void*)[[NSURL fileURLWithPath:home isDirectory:YES] retain]);
        } else {
            give((void*)CFCopyHomeDirectoryURL());
        }
        return true;
    }

    // ------------------------------------------------- CFPreferences
    //
    // The guest's settings, in the guest's own plist.
    //
    // NSUserDefaults has been the guest's own for a long time -- see
    // Ios32UserDefaults in objc_bridge.mm, which files them under
    // Documents/data/<id>/Library/Preferences so that a person can reach them
    // and so that deleting the app takes them. CFPreferences is the same store
    // said the other way round, and it was still the launcher's: these bridges
    // were generated from the SDK, so they called the real function, and the
    // real function acts on the process. The process is ios32.
    //
    // The note in objc_bridge.mm left them alone because no app used them, and
    // predicted that census would not catch the first one that did -- the
    // import already had an answer, so nothing was missing. A guest can use
    // them: CopyAppValue, SetAppValue and AppSynchronize, which were reading
    // and writing jp.i4m1k0su.ios32's domain. Two guests that both used them
    // would have read each other's settings.
    //
    // Every one of them goes through -guestDefaults, the same object the
    // NSUserDefaults messages go through, because the two APIs are documented
    // as one store and a guest is entitled to write with one and read with the
    // other. What is not the guest's is still the host's: an applicationID that
    // names somebody else, and kCFPreferencesAnyApplication -- the domain the
    // device speaks in, where AppleLanguages lives -- are passed to the real
    // function exactly as before.
    //
    // One gate for fifteen names, and the length is the family's own shortest
    // (_CFPreferencesSetValue) so nothing else reaches the compare.
    if (sym.size() >= 22 && sym.compare(0, 14, "_CFPreferences") == 0) {
        id defaults = (id)objc.guestDefaults();
        // Answered out of the store when the key is a string and the domain is
        // the guest's; `mine` is false for the macOS harness, which has no
        // guest store, so everything below falls through to the real function
        // there and the harness behaves as it always has.
        auto str = [&](uint32_t g) -> NSString* {
            id v = (id)obj(g);
            return [v isKindOfClass:NSString.class] ? (NSString*)v : nil;
        };
        // A Copy hands over a reference the guest owns; handleFor takes one of
        // its own on top, which is the same arrangement -- and the same leak --
        // as the generated path, where the real function's +1 goes the same
        // way. See retOut in generated_marshal.h.
        auto giveCopy = [&](id v) { give(v ? (void*)[v retain] : nullptr); };
        if (sym == "_CFPreferencesCopyAppValue") {
            ++calls_;
            NSString* key = str(a.u());
            uint32_t app = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                giveCopy(key ? [defaults objectForKey:key] : nil);
            } else {
                // Not giveCopy: the real one already answers +1, which is the
                // reference the guest is owed, and the generated path this
                // replaces handed it over exactly this way.
                give((void*)CFPreferencesCopyAppValue((CFStringRef)key,
                                                      (CFStringRef)obj(app)));
            }
            return true;
        }
        if (sym == "_CFPreferencesSetAppValue") {
            ++calls_;
            NSString* key = str(a.u());
            uint32_t value = a.u();
            uint32_t app = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                // A null value is a removal, which is the one place the two
                // APIs differ in spelling and not in meaning.
                if (key) {
                    if (id v = (id)obj(value)) [defaults setObject:v forKey:key];
                    else [defaults removeObjectForKey:key];
                }
            } else {
                CFPreferencesSetAppValue((CFStringRef)key, obj(value),
                                         (CFStringRef)obj(app));
            }
            return true;
        }
        if (sym == "_CFPreferencesAppSynchronize") {
            ++calls_;
            uint32_t app = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                ret([defaults synchronize] ? 1 : 0);
            } else {
                ret(CFPreferencesAppSynchronize((CFStringRef)obj(app)) ? 1 : 0);
            }
            return true;
        }
        // The two typed reads. Both say through an out-parameter whether the
        // key was there *and* was of a shape the type could be read out of,
        // which is the only thing distinguishing a missing key from a stored
        // zero -- an app that tests the flag and one that ignores it are both
        // ordinary, so it is written even when the answer is false.
        if (sym == "_CFPreferencesGetAppBooleanValue" ||
            sym == "_CFPreferencesGetAppIntegerValue") {
            ++calls_;
            const bool boolean = sym == "_CFPreferencesGetAppBooleanValue";
            NSString* key = str(a.u());
            uint32_t app = a.u();
            uint32_t exists = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                id v = key ? [defaults objectForKey:key] : nil;
                const bool valid = [v isKindOfClass:NSNumber.class] ||
                                   [v isKindOfClass:NSString.class];
                if (exists && memory.isWritable(exists)) {
                    memory.write<uint8_t>(exists, valid ? 1 : 0);
                }
                if (!valid) ret(0);
                else if (boolean) ret([v boolValue] ? 1 : 0);
                else ret(static_cast<uint32_t>([v intValue]));
            } else {
                Boolean valid = false;
                const uint32_t answer =
                    boolean ? (CFPreferencesGetAppBooleanValue(
                                   (CFStringRef)key, (CFStringRef)obj(app), &valid)
                                   ? 1u
                                   : 0u)
                            : static_cast<uint32_t>(CFPreferencesGetAppIntegerValue(
                                  (CFStringRef)key, (CFStringRef)obj(app), &valid));
                if (exists && memory.isWritable(exists)) {
                    memory.write<uint8_t>(exists, valid ? 1 : 0);
                }
                ret(answer);
            }
            return true;
        }
        // Managed by a configuration profile, and there is no profile here that
        // could speak for a guest: the same NO -objectIsForcedForKey: answers.
        if (sym == "_CFPreferencesAppValueIsForced") {
            ++calls_;
            NSString* key = str(a.u());
            uint32_t app = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) ret(0);
            else {
                ret(CFPreferencesAppValueIsForced((CFStringRef)key,
                                                  (CFStringRef)obj(app))
                        ? 1
                        : 0);
            }
            return true;
        }
        // The domain-qualified four. The user and host qualifiers are read and
        // dropped for the guest's own domain: an app's preferences on a phone
        // are the current user's on the current host and there is no other
        // pair a guest could mean -- CFPreferences on iOS has been one file per
        // app since before any of these were written.
        if (sym == "_CFPreferencesCopyValue") {
            ++calls_;
            NSString* key = str(a.u());
            uint32_t app = a.u();
            uint32_t user = a.u(), host = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                giveCopy(key ? [defaults objectForKey:key] : nil);
            } else {
                give((void*)CFPreferencesCopyValue(
                    (CFStringRef)key, (CFStringRef)obj(app),
                    (CFStringRef)obj(user), (CFStringRef)obj(host)));
            }
            return true;
        }
        if (sym == "_CFPreferencesSetValue") {
            ++calls_;
            NSString* key = str(a.u());
            uint32_t value = a.u();
            uint32_t app = a.u();
            uint32_t user = a.u(), host = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                if (key) {
                    if (id v = (id)obj(value)) [defaults setObject:v forKey:key];
                    else [defaults removeObjectForKey:key];
                }
            } else {
                CFPreferencesSetValue((CFStringRef)key, obj(value),
                                      (CFStringRef)obj(app), (CFStringRef)obj(user),
                                      (CFStringRef)obj(host));
            }
            return true;
        }
        if (sym == "_CFPreferencesSynchronize") {
            ++calls_;
            uint32_t app = a.u();
            uint32_t user = a.u(), host = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                ret([defaults synchronize] ? 1 : 0);
            } else {
                ret(CFPreferencesSynchronize((CFStringRef)obj(app),
                                             (CFStringRef)obj(user),
                                             (CFStringRef)obj(host))
                        ? 1
                        : 0);
            }
            return true;
        }
        if (sym == "_CFPreferencesCopyKeyList") {
            ++calls_;
            uint32_t app = a.u();
            uint32_t user = a.u(), host = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                // The keys of this app's own domain, not of the search list:
                // the header says "in the specified domain", and a domain is
                // what -persistentDomainForName: answers.
                NSDictionary* mine = [defaults
                    persistentDomainForName:(NSString*)objc.guestPrefsIdentifier()];
                // A domain with nothing in it has no key list at all, which the
                // real one signals with null rather than with an empty array.
                giveCopy(mine.count ? mine.allKeys : nil);
            } else {
                give((void*)CFPreferencesCopyKeyList((CFStringRef)obj(app),
                                                     (CFStringRef)obj(user),
                                                     (CFStringRef)obj(host)));
            }
            return true;
        }
        if (sym == "_CFPreferencesCopyMultiple") {
            ++calls_;
            uint32_t keys = a.u();
            uint32_t app = a.u();
            uint32_t user = a.u(), host = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                id wanted = (id)obj(keys);
                NSMutableDictionary* out = [NSMutableDictionary dictionary];
                // A null key list means every key there is, which is the
                // domain -- the same one CopyKeyList answers over.
                NSArray* names =
                    [wanted isKindOfClass:NSArray.class]
                        ? (NSArray*)wanted
                        : [defaults persistentDomainForName:
                                        (NSString*)objc.guestPrefsIdentifier()]
                              .allKeys;
                for (id key in names) {
                    if (![key isKindOfClass:NSString.class]) continue;
                    // Missing keys are left out rather than answered as null;
                    // the header says the dictionary holds what was found.
                    if (id v = [defaults objectForKey:key]) out[key] = v;
                }
                giveCopy(out);
            } else {
                give((void*)CFPreferencesCopyMultiple(
                    (CFArrayRef)obj(keys), (CFStringRef)obj(app),
                    (CFStringRef)obj(user), (CFStringRef)obj(host)));
            }
            return true;
        }
        if (sym == "_CFPreferencesSetMultiple") {
            ++calls_;
            uint32_t set = a.u();
            uint32_t remove = a.u();
            uint32_t app = a.u();
            uint32_t user = a.u(), host = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                id adding = (id)obj(set);
                id dropping = (id)obj(remove);
                // Removals first: the header says a key in both lists is set,
                // so the set has to be the one that lands.
                if ([dropping isKindOfClass:NSArray.class]) {
                    for (id key in (NSArray*)dropping) {
                        if ([key isKindOfClass:NSString.class]) {
                            [defaults removeObjectForKey:key];
                        }
                    }
                }
                if ([adding isKindOfClass:NSDictionary.class]) {
                    [(NSDictionary*)adding enumerateKeysAndObjectsUsingBlock:^(
                                               id key, id value, BOOL* stop) {
                        if ([key isKindOfClass:NSString.class]) {
                            [defaults setObject:value forKey:key];
                        }
                    }];
                }
            } else {
                CFPreferencesSetMultiple((CFDictionaryRef)obj(set),
                                         (CFArrayRef)obj(remove),
                                         (CFStringRef)obj(app), (CFStringRef)obj(user),
                                         (CFStringRef)obj(host));
            }
            return true;
        }
        // Who has preferences on this device. The real one answers with the
        // host's own list -- on a Mac that is every application the person has
        // ever run, which is both a leak and an answer no phone of 2010 could
        // have given. The guest is the only application there is here.
        if (sym == "_CFPreferencesCopyApplicationList") {
            ++calls_;
            uint32_t user = a.u(), host = a.u();
            if (NSString* mine = (NSString*)objc.guestPrefsIdentifier()) {
                giveCopy(@[ mine ]);
            } else {
                // Withdrawn in iOS 7, which is after every app here was
                // written and is why it is still bridged at all.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                give((void*)CFPreferencesCopyApplicationList(
                    (CFStringRef)obj(user), (CFStringRef)obj(host)));
#pragma clang diagnostic pop
            }
            return true;
        }
        // A suite is another domain folded into this one's search list, which
        // is -addSuiteNamed: by another name.
        if (sym == "_CFPreferencesAddSuitePreferencesToApp" ||
            sym == "_CFPreferencesRemoveSuitePreferencesFromApp") {
            ++calls_;
            uint32_t app = a.u();
            uint32_t suite = a.u();
            if (defaults && objc.guestPrefsDomain(obj(app))) {
                if (sym == "_CFPreferencesAddSuitePreferencesToApp") {
                    [defaults addSuiteNamed:str(suite)];
                } else {
                    [defaults removeSuiteNamed:str(suite)];
                }
            } else if (sym == "_CFPreferencesAddSuitePreferencesToApp") {
                CFPreferencesAddSuitePreferencesToApp((CFStringRef)obj(app),
                                                      (CFStringRef)obj(suite));
            } else {
                CFPreferencesRemoveSuitePreferencesFromApp((CFStringRef)obj(app),
                                                           (CFStringRef)obj(suite));
            }
            return true;
        }
    }
    if (sym == "_CFAbsoluteTimeGetCurrent") {
        ++calls_;
        // CFAbsoluteTime is a real double, returned in the register pair.
        double t = CFAbsoluteTimeGetCurrent();
        uint64_t bits;
        memcpy(&bits, &t, 8);
        cpu.r[0] = static_cast<uint32_t>(bits);
        cpu.r[1] = static_cast<uint32_t>(bits >> 32);
        return true;
    }
    if (sym == "_CFURLCreateFromFileSystemRepresentation") {
        ++calls_;
        a.u();  // allocator: the guest reads it out of the zeroed trap page
        uint32_t path = a.u();
        CFIndex len = a.i();
        Boolean is_dir = a.u() != 0;
        // The bytes stay where the guest put them; CFURL copies them.
        give(path ? (void*)CFURLCreateFromFileSystemRepresentation(
                        kCFAllocatorDefault, static_cast<const UInt8*>(memory.host(path)),
                        len, is_dir)
                  : nullptr);
        return true;
    }
    // The address book, where the system asks the person for it in the guest's
    // own name. See address_book.mm; below is the launcher's answer.
    if (sym.compare(0, 3, "_AB") == 0 && systemMayAsk(@"NSContactsUsageDescription")) {
        uint32_t answer = 0;
        if (systemsAddressBook(sym.c_str() + 1, a, memory, objc, &answer)) {
            ++calls_;
            ret(answer);
            return true;
        }
    }
    // The address book's settings and vocabulary, which are not anybody's
    // contacts: how names are sorted and put together, and what a property or
    // a label is called. Asked of the real AddressBook, because the answers
    // are the phone's own -- a Japanese one sorts by family name -- and fall
    // back to the framework's documented defaults if it will not open.
    //
    // A guest may ask ABPersonGetSortOrdering from -loadView, and a missing
    // bridge takes the view with it.
    if (sym.compare(0, 3, "_AB") == 0 &&
        (sym == "_ABPersonGetSortOrdering" ||
         sym == "_ABPersonGetCompositeNameFormat" ||
         sym == "_ABPersonGetCompositeNameFormatForRecord" ||
         sym == "_ABPersonCopyCompositeNameDelimiterForRecord" ||
         sym == "_ABPersonCopyLocalizedPropertyName" ||
         sym == "_ABPersonGetTypeOfProperty" ||
         sym == "_ABAddressBookCopyLocalizedLabel")) {
        ++calls_;
        static void* const book = dlopen(
            "/System/Library/Frameworks/AddressBook.framework/AddressBook", RTLD_LAZY);
        void* const real = book ? dlsym(book, sym.c_str() + 1) : nullptr;
        if (sym == "_ABPersonGetSortOrdering") {
            using Fn = uint32_t (*)();
            ret(real ? reinterpret_cast<Fn>(real)() : 0);  // kABPersonSortByFirstName
            return true;
        }
        if (sym == "_ABPersonGetCompositeNameFormat" ||
            sym == "_ABPersonGetCompositeNameFormatForRecord") {
            // The record form asks about one person, and there is never a
            // person here; the phone's general setting is its answer.
            using Fn = uint32_t (*)();
            void* const general =
                book ? dlsym(book, "ABPersonGetCompositeNameFormat") : nullptr;
            ret(general ? reinterpret_cast<Fn>(general)() : 0);  // FirstNameFirst
            return true;
        }
        if (sym == "_ABPersonCopyCompositeNameDelimiterForRecord") {
            give((void*)CFStringCreateCopy(kCFAllocatorDefault, CFSTR(" ")));
            return true;
        }
        if (sym == "_ABPersonCopyLocalizedPropertyName") {
            using Fn = CFStringRef (*)(int32_t);
            const int32_t property = static_cast<int32_t>(a.u());
            CFStringRef name = real ? reinterpret_cast<Fn>(real)(property) : nullptr;
            give((void*)(name ? name : CFStringCreateCopy(kCFAllocatorDefault, CFSTR(""))));
            return true;
        }
        if (sym == "_ABPersonGetTypeOfProperty") {
            using Fn = uint32_t (*)(int32_t);
            const int32_t property = static_cast<int32_t>(a.u());
            ret(real ? reinterpret_cast<Fn>(real)(property) : 0);  // kABInvalidPropertyType
            return true;
        }
        // _ABAddressBookCopyLocalizedLabel: the label itself when there is
        // no better name for it, which is what the framework answers for a
        // label it does not know.
        using Fn = CFStringRef (*)(CFStringRef);
        CFStringRef label = static_cast<CFStringRef>(obj(a.u()));
        if (!label || CFGetTypeID(label) != CFStringGetTypeID()) {
            ret(0);
            return true;
        }
        CFStringRef named = real ? reinterpret_cast<Fn>(real)(label) : nullptr;
        give((void*)(named ? named : CFStringCreateCopy(kCFAllocatorDefault, label)));
        return true;
    }

    // The system's volume alert, which an app of this era could raise from a
    // button of its own. There is no such alert to put over the launcher today,
    // so a request to show or hide it is agreed to and the alert is never up.
    if (sym == "_MPVolumeSettingsAlertShow" || sym == "_MPVolumeSettingsAlertHide" ||
        sym == "_MPVolumeSettingsAlertIsVisible") {
        ret(0);
        return true;
    }

    // The address book, refused by name.
    //
    // This is the person's list of everyone they know, and a guest asking for
    // it is asking the launcher to hand over something that has nothing to do
    // with running the app. A guest that carries Scoreloop wants it --
    // Scoreloop looks for friends by e-mail -- and that is a good reason for
    // the guest to ask and not a reason for this to answer.
    //
    // Refused the way the API itself is refused, so the guest meets a state it
    // already knows how to be in. Before iOS 6 there was no permission prompt
    // and no error: ABAddressBookCreate simply answered NULL when the book
    // could not be opened, and every well-behaved caller of that era checks.
    // Everything downstream answers the same nothing, so a caller that does
    // not check still walks an empty list rather than a wild pointer.
    //
    // Named once, because a refusal nobody can see is indistinguishable from a
    // gap -- and this one is a decision rather than a gap.
    if (sym.compare(0, 3, "_AB") == 0 &&
        (sym == "_ABAddressBookCreate" ||
         sym == "_ABAddressBookCreateWithOptions" ||
         sym == "_ABAddressBookCopyArrayOfAllPeople" ||
         sym == "_ABAddressBookCopyArrayOfAllPeopleInSource" ||
         sym == "_ABAddressBookGetPersonCount" ||
         sym == "_ABAddressBookRegisterExternalChangeCallback" ||
         sym == "_ABAddressBookUnregisterExternalChangeCallback" ||
         sym == "_ABAddressBookRequestAccessWithCompletion" ||
         sym == "_ABRecordCopyValue" || sym == "_ABRecordCopyCompositeName" ||
         sym == "_ABRecordGetRecordID" || sym == "_ABPersonCopyImageData" ||
         sym == "_ABMultiValueGetCount" ||
         sym == "_ABMultiValueCopyValueAtIndex" ||
         sym == "_ABMultiValueCopyLabelAtIndex" ||
         // The rest of the family the corpus reaches for: asking, writing and
         // making, each answered as the same phone whose owner said no.
         sym == "_ABAddressBookGetAuthorizationStatus" ||
         sym == "_ABAddressBookHasUnsavedChanges" || sym == "_ABAddressBookSave" ||
         sym == "_ABAddressBookRevert" || sym == "_ABAddressBookAddRecord" ||
         sym == "_ABAddressBookRemoveRecord" ||
         sym == "_ABAddressBookGetPersonWithRecordID" ||
         sym == "_ABAddressBookCopyPeopleWithName" ||
         sym == "_ABAddressBookCopyArrayOfAllGroups" ||
         sym == "_ABAddressBookCopyArrayOfAllSources" ||
         sym == "_ABAddressBookCopyDefaultSource" || sym == "_ABPersonCreate" ||
         sym == "_ABRecordSetValue" || sym == "_ABRecordRemoveValue" ||
         sym == "_ABMultiValueCreateMutable" ||
         sym == "_ABMultiValueAddValueAndLabel" ||
         sym == "_ABMultiValueGetIdentifierAtIndex" ||
         // And the rest of the headers, so that a guest reaching for any of
         // them meets the same phone rather than a missing bridge: records,
         // groups, images, vCards and the multi-value edits.
         sym == "_ABRecordGetRecordType" || sym == "_ABMultiValueGetPropertyType" ||
         sym == "_ABMultiValueGetIndexForIdentifier" ||
         sym == "_ABMultiValueCopyArrayOfAllValues" ||
         sym == "_ABMultiValueCreateMutableCopy" ||
         sym == "_ABMultiValueReplaceValueAtIndex" ||
         sym == "_ABMultiValueReplaceLabelAtIndex" ||
         sym == "_ABMultiValueInsertValueAndLabelAtIndex" ||
         sym == "_ABMultiValueRemoveValueAndLabelAtIndex" ||
         sym == "_ABPersonHasImageData" || sym == "_ABPersonCopyImageDataWithFormat" ||
         sym == "_ABPersonSetImageData" || sym == "_ABPersonRemoveImageData" ||
         sym == "_ABPersonComparePeopleByName" ||
         sym == "_ABPersonCopyArrayOfAllLinkedPeople" ||
         sym == "_ABPersonCreateVCardRepresentationWithPeople" ||
         sym == "_ABPersonCreatePeopleInSourceWithVCardRepresentation" ||
         sym == "_ABPersonCreateInSource" || sym == "_ABPersonCopySource" ||
         sym == "_ABAddressBookCopyArrayOfAllPeopleInSourceWithSortOrdering" ||
         sym == "_ABAddressBookGetGroupCount" ||
         sym == "_ABAddressBookGetGroupWithRecordID" ||
         sym == "_ABAddressBookCopyArrayOfAllGroupsInSource" ||
         sym == "_ABAddressBookGetSourceWithRecordID" ||
         sym == "_ABGroupCreate" || sym == "_ABGroupCreateInSource" ||
         sym == "_ABGroupCopySource" || sym == "_ABGroupAddMember" ||
         sym == "_ABGroupRemoveMember" || sym == "_ABGroupCopyArrayOfAllMembers" ||
         sym == "_ABGroupCopyArrayOfAllMembersWithSortOrdering")) {
        ++calls_;
        static bool said = false;
        if (!said) {
            said = true;
            NSLog(@"ios32: the guest asked for the address book (%s); Purple Emulator "
                  @"does not open it, and answers as a phone whose owner has "
                  @"said no",
                  sym.c_str() + 1);
        }
        // Except the list of everyone, which is an empty array and not a null
        // one. A null is not a list to walk: a guest may copy it with
        // CFArrayCreateMutableCopy before it counts it, and a copy of NULL is
        // __CF_IS_OBJC dereferencing zero inside CoreFoundation. Empty is the
        // phone with nobody in it, which is what the rest of these say too.
        // kABAuthorizationStatusDenied, which is what the owner said -- and
        // what an iOS 6 app's own branch for it was written to show.
        if (sym == "_ABAddressBookGetAuthorizationStatus") {
            ret(2);
            return true;
        }
        // kABMultiValueInvalidIdentifier: there is no value at any index of
        // a multi-value that is never made.
        if (sym == "_ABMultiValueGetIdentifierAtIndex") {
            ret(0xFFFFFFFFu);
            return true;
        }
        // The answer to being asked is told to the block, inside the call.
        if (sym == "_ABAddressBookRequestAccessWithCompletion") {
            refuseTheAddressBook(objc, cpu.r[1]);
            ret(0);
            return true;
        }
        if (sym == "_ABAddressBookCreateWithOptions") {
            sayWhyThereIsNoAddressBook(objc, memory, cpu.r[1]);
            ret(0);
            return true;
        }
        // No index holds an identifier that was never made.
        if (sym == "_ABMultiValueGetIndexForIdentifier") {
            ret(0xFFFFFFFFu);
            return true;
        }
        if (sym == "_ABAddressBookCopyArrayOfAllPeople" ||
            sym == "_ABAddressBookCopyArrayOfAllPeopleInSource" ||
            sym == "_ABAddressBookCopyPeopleWithName" ||
            sym == "_ABAddressBookCopyArrayOfAllGroups" ||
            sym == "_ABAddressBookCopyArrayOfAllSources" ||
            sym == "_ABAddressBookCopyArrayOfAllPeopleInSourceWithSortOrdering" ||
            sym == "_ABAddressBookCopyArrayOfAllGroupsInSource" ||
            sym == "_ABGroupCopyArrayOfAllMembers" ||
            sym == "_ABGroupCopyArrayOfAllMembersWithSortOrdering" ||
            sym == "_ABPersonCopyArrayOfAllLinkedPeople" ||
            sym == "_ABPersonCreatePeopleInSourceWithVCardRepresentation") {
            give((void*)CFArrayCreate(kCFAllocatorDefault, nullptr, 0,
                                      &kCFTypeArrayCallBacks));
            return true;
        }
        // Zero is right for every other one of them: a null book, a null
        // value, and a count of none. The two callback registrations return a
        // Boolean, and false there means "not registered", which is true --
        // and so do the writes and the save, which did not happen, and
        // ABPersonCreate, whose null is a person that could not be made.
        ret(0);
        return true;
    }

    // ---- the shapes the generator refuses because a CGFloat is not a double
    //
    // Everything below takes or answers geometry through a pointer, and a
    // pointer is where the two sides stop agreeing: a CGFloat is four bytes in
    // the guest and eight here, so an array of them is not the same array and
    // a struct of them is not the same struct. The generator says so and
    // declines; the conversion is what these are.
