// Part of core/host/m32run.cpp: main's probe --glkit.
        if (do_glkit) {
            hdr("GLKit's effect as the guest speaks to it");
            // GLKBaseEffect is a stand-in, and what the guest says to it is
            // matrices and vectors by value: sixteen floats in r2, r3 and the
            // stack, and sixteen more written back through the buffer
            // objc_msgSend_stret is given. GLKit's own types are unions, which
            // no send here carries, so the stand-in's are structs of the same
            // floats -- and the sends are marshalled by the receiver's
            // encoding, so the guest's union arrives whole. This asks for the
            // class the way a guest does and sends what three apps send.
            //
            // There is no GL on the harness, so -prepareToDraw binds nothing
            // here; what it would bind is asked for as the features word, and
            // the programs behind the words are checked by --glkshaders.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0500000u, span = 0x8000u;
            std::string perr;
            if (!memory.mapRange(scratch, span, kProtRead | kProtWrite, &perr) ||
                !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            memset(memory.host(scratch), 0, span);
            bool declined = false;
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) {
                for (uint32_t& r : probe.cpu().r) r = 0xDEADBEEF;
                const uint32_t sp = scratch + 0x7000;
                for (size_t i = 0; i < args.size(); ++i) {
                    if (i < 4) probe.cpu().r[i] = args[i];
                    else memory.write<uint32_t>(sp + static_cast<uint32_t>(i - 4) * 4,
                                             args[i]);
                }
                probe.cpu().sp() = sp;
                probe.cpu().lr() = 0;
                const uint32_t idx =
                    loader.importIndexForTrap(loader.trapForSymbol(sym));
                if (idx == UINT32_MAX) {
                    declined = true;
                    return 0xDEADBEEFu;
                }
                BridgeResult br = bridge.dispatch(probe, idx);
                if (!br.handled) {
                    printf("  declined: %s\n", br.error.c_str());
                    declined = true;
                    return 0xDEADBEEFu;
                }
                return probe.cpu().r[0];
            };
            auto send = [&](uint32_t receiver, const char* sel, std::vector<uint32_t> args) {
                args.insert(args.begin(), {receiver, bridge.guestSelector(sel)});
                return call("_objc_msgSend", args);
            };
            // A struct back: the buffer first, then the receiver and selector.
            const uint32_t ret = scratch + 0x400;
            auto floats = [&](uint32_t receiver, const char* sel, int count) {
                memset(memory.host(ret), 0xEE, 128);
                call("_objc_msgSend_stret", {ret, receiver, bridge.guestSelector(sel)});
                std::string out;
                for (int i = 0; i < count; ++i) {
                    float f;
                    memcpy(&f, memory.host(ret + static_cast<uint32_t>(i) * 4), 4);
                    char buf[32];
                    snprintf(buf, sizeof buf, "%s%g", i ? " " : "", f);
                    out += buf;
                }
                // Nothing past the struct is written.
                uint32_t after;
                memcpy(&after, memory.host(ret + static_cast<uint32_t>(count) * 4), 4);
                if (after != 0xEEEEEEEEu) out += " +overrun";
                return out;
            };
            auto bits = [](float f) {
                uint32_t u;
                memcpy(&u, &f, 4);
                return u;
            };
            auto words = [&](std::initializer_list<float> fs) {
                std::vector<uint32_t> out;
                for (float f : fs) out.push_back(bits(f));
                return out;
            };
            auto said = [&](const char* what, const std::string& v) {
                printf("  %-34s %s\n", what, v.c_str());
            };
            auto class_named = [&](const char* name) {
                const uint32_t at = scratch + 0x100;
                strcpy(reinterpret_cast<char*>(memory.host(at)), name);
                const uint32_t h = call("_objc_getClass", {at});
                void* cls = h && h != 0xDEADBEEFu ? bridge.objectFor(h) : nullptr;
                said(name, cls ? class_getName((Class)cls) : "(nil)");
                return h;
            };

            const uint32_t cls = class_named("GLKBaseEffect");
            class_named("GLKTextureLoader");
            const uint32_t effect = send(send(cls, "alloc", {}), "init", {});
            const uint32_t transform = send(effect, "transform", {});
            said("transform", transform && transform != 0xDEADBEEFu
                                  ? object_getClassName((id)bridge.objectFor(transform))
                                  : "(nil)");
            said("projection at first", floats(transform, "projectionMatrix", 16));
            send(transform, "setProjectionMatrix:",
                 words({1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16}));
            said("projection set and read", floats(transform, "projectionMatrix", 16));
            // A modelview that scales by 2, 4 and 5 and moves: its normal
            // matrix is the scale undone and nothing of the move.
            send(transform, "setModelviewMatrix:",
                 words({2, 0, 0, 0, 0, 4, 0, 0, 0, 0, 5, 0, 7, 8, 9, 1}));
            said("modelview set and read", floats(transform, "modelviewMatrix", 16));
            said("normal matrix", floats(transform, "normalMatrix", 9));
            said("features at first", std::to_string(send(effect, "ios32Features", {})));

            const uint32_t tex = send(effect, "texture2d0", {});
            send(tex, "setName:", {7});
            send(tex, "setEnabled:", {1});
            said("texture name, enabled, mode",
                 std::to_string(send(tex, "name", {})) + " " +
                     std::to_string(send(tex, "enabled", {}) & 0xFF) + " " +
                     std::to_string(send(tex, "envMode", {})));
            said("features with a texture", std::to_string(send(effect, "ios32Features", {})));

            const uint32_t light = send(effect, "light0", {});
            said("light diffuse at first", floats(light, "diffuseColor", 4));
            send(light, "setDiffuseColor:", words({1.0f, 0.4f, 0.4f, 1.0f}));
            send(light, "setEnabled:", {1});
            said("light diffuse set and read", floats(light, "diffuseColor", 4));
            said("light position", floats(light, "position", 4));
            said("spot direction", floats(light, "spotDirection", 3));
            const uint32_t material = send(effect, "material", {});
            send(material, "setShininess:", {bits(12.5f)});
            float shine;
            const uint32_t shine_bits = send(material, "shininess", {});
            memcpy(&shine, &shine_bits, 4);
            char shine_text[32];
            snprintf(shine_text, sizeof shine_text, "%g", shine);
            said("shininess set and read", shine_text);
            said("features with a light", std::to_string(send(effect, "ios32Features", {})));

            said("constant colour", floats(effect, "constantColor", 4));
            send(effect, "setConstantColor:", words({0.25f, 0.5f, 0.75f, 1.0f}));
            said("constant colour set and read", floats(effect, "constantColor", 4));
            said("use constant colour",
                 std::to_string(send(effect, "useConstantColor", {}) & 0xFF));
            declined = false;
            send(effect, "prepareToDraw", {});
            said("prepareToDraw", declined ? "declined" : "answered");

            // The loader, with a picture of this probe's own: three wide and
            // two high, with alpha. No texture is made of it here -- the name
            // is 0 -- but the picture is read and what it is is answered.
            const char* tmp_env = getenv("TMPDIR");
            std::string png = std::string(tmp_env && *tmp_env ? tmp_env : "/tmp");
            if (png.back() != '/') png += '/';
            png += "ios32-glkit-XXXXXX";
            if (!mkdtemp(png.data())) {
                fprintf(stderr, "error: no temporary directory at %s\n", png.c_str());
                return 1;
            }
            const std::string png_dir = png;
            png += "/t.png";
            {
                uint8_t px[2 * 3 * 4];
                for (size_t i = 0; i < sizeof px; ++i) px[i] = static_cast<uint8_t>(40 + i * 8);
                for (size_t i = 3; i < sizeof px; i += 4) px[i] = 255;
                CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
                CGContextRef bitmap = CGBitmapContextCreate(
                    px, 3, 2, 8, 12, space,
                    (CGBitmapInfo)((uint32_t)kCGImageAlphaPremultipliedLast |
                                   (uint32_t)kCGBitmapByteOrder32Big));
                CGImageRef image = bitmap ? CGBitmapContextCreateImage(bitmap) : nullptr;
                CFURLRef url = CFURLCreateFromFileSystemRepresentation(
                    nullptr, reinterpret_cast<const UInt8*>(png.c_str()),
                    static_cast<CFIndex>(png.size()), false);
                CGImageDestinationRef dest =
                    url ? CGImageDestinationCreateWithURL(url, CFSTR("public.png"), 1, nullptr)
                        : nullptr;
                if (dest && image) {
                    CGImageDestinationAddImage(dest, image, nullptr);
                    CGImageDestinationFinalize(dest);
                }
                if (dest) CFRelease(dest);
                if (url) CFRelease(url);
                if (image) CGImageRelease(image);
                if (bitmap) CGContextRelease(bitmap);
                CGColorSpaceRelease(space);
            }
            const uint32_t loader_cls = class_named("GLKTextureLoader");
            const uint32_t err_at = scratch + 0x800;
            auto load = [&](const std::string& path) {
                CFStringRef cf =
                    CFStringCreateWithCString(nullptr, path.c_str(), kCFStringEncodingUTF8);
                memory.write<uint32_t>(err_at, 0xEEEEEEEEu);
                const uint32_t info =
                    send(loader_cls, "textureWithContentsOfFile:options:error:",
                         {bridge.handleFor((void*)cf), 0, err_at});
                CFRelease(cf);
                return info;
            };
            const uint32_t info = load(png);
            said("a texture's info",
                 info && info != 0xDEADBEEFu ? object_getClassName((id)bridge.objectFor(info))
                                             : "(nil)");
            if (info && info != 0xDEADBEEFu) {
                said("...width, height, target",
                     std::to_string(send(info, "width", {})) + " " +
                         std::to_string(send(info, "height", {})) + " " +
                         std::to_string(send(info, "target", {})));
                said("...alpha state, origin",
                     std::to_string(send(info, "alphaState", {})) + " " +
                         std::to_string(send(info, "textureOrigin", {})));
            }
            said("...and no error", memory.read<uint32_t>(err_at) == 0 ? "nil" : "set");
            const uint32_t none = load(png_dir + "/missing.png");
            said("a missing file", none == 0 ? "nil" : "something");
            said("...and its error", memory.read<uint32_t>(err_at) != 0 &&
                                             memory.read<uint32_t>(err_at) != 0xEEEEEEEEu
                                         ? "set" : "not set");
            unlink(png.c_str());
            rmdir(png_dir.c_str());
            return 0;
        }
