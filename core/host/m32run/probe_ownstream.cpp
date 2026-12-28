// Part of core/host/m32run.cpp: main's probe --ownstream.
        if (do_ownstream) {
            hdr("a stream that is an object of the guest's own");
            // What an HTTP library of the era hands over as a request's body: a
            // plain NSObject that has an input stream and answers as one, so as
            // to count what is read. CoreFoundation sends NSInputStream's
            // messages to whatever is no stream of its own. The class is made
            // here, the request goes through the bridge as a guest's does, and
            // a server on this machine says what came.
            struct Body {
                static id inner(id self) {
                    return object_getIvar(self, class_getInstanceVariable(object_getClass(self), "inner"));
                }
                static void pass(id self, SEL sel) {
                    reinterpret_cast<void (*)(id, SEL)>(objc_msgSend)(inner(self), sel);
                }
                static signed char asks(id self, SEL sel) {
                    return reinterpret_cast<signed char (*)(id, SEL)>(objc_msgSend)(inner(self), sel);
                }
                static void* word(id self, SEL sel) {
                    return reinterpret_cast<void* (*)(id, SEL)>(objc_msgSend)(inner(self), sel);
                }
                static void with(id self, SEL sel, void* a, void* b) {
                    reinterpret_cast<void (*)(id, SEL, void*, void*)>(objc_msgSend)(inner(self), sel, a, b);
                }
                static void* property(id self, SEL sel, void* a, void* b) {
                    return reinterpret_cast<void* (*)(id, SEL, void*, void*)>(objc_msgSend)(inner(self), sel, a, b);
                }
                static long read(id self, SEL sel, uint8_t* into, unsigned long most) {
                    const long got = reinterpret_cast<long (*)(id, SEL, uint8_t*, unsigned long)>(objc_msgSend)(
                        inner(self), sel, into, most);
                    if (got > 0) counted() += got;
                    return got;
                }
                static long& counted() {
                    static long n = 0;
                    return n;
                }
            };
            Class cls = objc_allocateClassPair(objc_getClass("NSObject"), "Ios32OwnStream", 0);
            class_addIvar(cls, "inner", sizeof(id), 3, "@");
            class_addMethod(cls, sel_registerName("open"), (IMP)Body::pass, "v@:");
            class_addMethod(cls, sel_registerName("close"), (IMP)Body::pass, "v@:");
            class_addMethod(cls, sel_registerName("hasBytesAvailable"), (IMP)Body::asks, "c@:");
            class_addMethod(cls, sel_registerName("streamStatus"), (IMP)Body::word, "Q@:");
            class_addMethod(cls, sel_registerName("streamError"), (IMP)Body::word, "@@:");
            class_addMethod(cls, sel_registerName("delegate"), (IMP)Body::word, "@@:");
            class_addMethod(cls, sel_registerName("setDelegate:"), (IMP)Body::with, "v@:@");
            class_addMethod(cls, sel_registerName("scheduleInRunLoop:forMode:"), (IMP)Body::with, "v@:@@");
            class_addMethod(cls, sel_registerName("removeFromRunLoop:forMode:"), (IMP)Body::with, "v@:@@");
            class_addMethod(cls, sel_registerName("propertyForKey:"), (IMP)Body::property, "@@:@");
            class_addMethod(cls, sel_registerName("setProperty:forKey:"), (IMP)Body::property, "c@:@@");
            class_addMethod(cls, sel_registerName("read:maxLength:"), (IMP)Body::read, "q@:*Q");
            objc_registerClassPair(cls);
            std::string sent(40000, ' ');
            for (size_t i = 0; i < sent.size(); ++i) sent[i] = static_cast<char>('a' + i % 26);
            CFDataRef data = CFDataCreate(nullptr, reinterpret_cast<const UInt8*>(sent.data()),
                                          static_cast<CFIndex>(sent.size()));
            // In the guest's memory, where +alloc puts an instance of a guest's
            // class: the guest names one by its address, and no handle stands
            // for it. One of the host's making has a handle, and is asked too.
            const uint32_t scratch = 0xC0B00000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x8000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            const uint32_t body_at = scratch + 0x7800, plain_at = scratch + 0x7900;
            id body = objc_constructInstance(cls, memory.host(body_at));
            objc_constructInstance(objc_getClass("NSObject"), memory.host(plain_at));
            id hosts = class_createInstance(cls, 0);
            for (id one : {body, hosts})
                object_setIvar(one, class_getInstanceVariable(cls, "inner"),
                               reinterpret_cast<id (*)(Class, SEL, const void*)>(objc_msgSend)(
                                   objc_getClass("NSInputStream"), sel_registerName("inputStreamWithData:"), data));

            const int listening = socket(AF_INET, SOCK_STREAM, 0);
            sockaddr_in at{};
            at.sin_family = AF_INET;
            at.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            socklen_t size = sizeof at;
            if (bind(listening, reinterpret_cast<sockaddr*>(&at), size) || listen(listening, 1) ||
                getsockname(listening, reinterpret_cast<sockaddr*>(&at), &size)) {
                printf("  no server could be made\n");
                return 1;
            }
            std::string came;
            std::thread server([&] {
                const int c = accept(listening, nullptr, nullptr);
                char part[4096];
                size_t head = std::string::npos;
                while (c >= 0 && (head == std::string::npos || came.size() < head + 4 + sent.size())) {
                    const ssize_t n = recv(c, part, sizeof part, 0);
                    if (n <= 0) break;
                    came.append(part, static_cast<size_t>(n));
                    head = came.find("\r\n\r\n");
                }
                came = head == std::string::npos ? "" : came.substr(head + 4);
                static const char kSaid[] = "HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\ndone";
                if (c >= 0) {
                    ::send(c, kSaid, sizeof kSaid - 1, 0);
                    close(c);
                }
            });

            Interpreter probe(img, memory, loader);
            auto call = [&](const char* sym, const std::vector<uint32_t>& args) -> uint32_t {
                for (size_t i = 0; i < 4; ++i) probe.cpu().r[i] = i < args.size() ? args[i] : 0;
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                std::string why;
                if (!bridge.cg().call(sym, probe, memory, bridge, &why)) printf("  %s: %s\n", sym, why.c_str());
                return probe.cpu().r[0];
            };
            auto word = [&](const void* o) { return bridge.handleFor(const_cast<void*>(o)); };
            char url[64], length[16];
            snprintf(url, sizeof url, "http://127.0.0.1:%d/", ntohs(at.sin_port));
            snprintf(length, sizeof length, "%zu", sent.size());
            CFURLRef where = CFURLCreateWithBytes(nullptr, reinterpret_cast<const UInt8*>(url),
                                                  static_cast<CFIndex>(strlen(url)), kCFStringEncodingUTF8, nullptr);
            CFHTTPMessageRef request = CFHTTPMessageCreateRequest(nullptr, CFSTR("POST"), where, kCFHTTPVersion1_1);
            CFStringRef long_as = CFStringCreateWithCString(nullptr, length, kCFStringEncodingUTF8);
            CFHTTPMessageSetHeaderFieldValue(request, CFSTR("Content-Length"), long_as);
            printf("  an object that is no stream: %s\n",
                   call("_CFReadStreamCreateForStreamedHTTPRequest", {0, word(request), plain_at}) ? "taken" : "null");
            printf("  one the host made: %s\n",
                   call("_CFReadStreamCreateForStreamedHTTPRequest", {0, word(request), word(hosts)}) ? "taken" : "null");
            const uint32_t stream =
                call("_CFReadStreamCreateForStreamedHTTPRequest", {0, word(request), body_at});
            printf("  one that answers as a stream: %s\n", stream ? "taken" : "null");
            std::string answer;
            if (stream) {
                call("_CFReadStreamScheduleWithRunLoop",
                     {stream, word(CFRunLoopGetCurrent()), word(kCFRunLoopDefaultMode)});
                call("_CFReadStreamOpen", {stream});
                for (int turn = 0; turn < 200 && answer.size() < 4; ++turn) {
                    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, false);
                    if (!(call("_CFReadStreamHasBytesAvailable", {stream}) & 0xFF)) continue;
                    const int32_t n = static_cast<int32_t>(call("_CFReadStreamRead", {stream, scratch, 64}));
                    if (n <= 0) break;
                    answer.append(reinterpret_cast<const char*>(memory.host(scratch)), static_cast<size_t>(n));
                }
            }
            shutdown(listening, SHUT_RDWR);
            close(listening);
            server.join();
            printf("  the server had the body: %s, and it was counted: %ld\n",
                   came == sent ? "all of it" : came.empty() ? "nothing" : "something else", Body::counted());
            printf("  its answer: %s\n", answer.c_str());
            return 0;
        }
