// Part of core/src/bridge/libc_bridge.mm: the libraries an app ships and opens
// itself, by dlopen, as it runs -- a game's modules, an emulator's cores.
//
// They are converted with the app and mapped and bound with it (Loader::load),
// and what happens at dlopen is what the app can tell: the initialisers run, the
// handle finds what the library exports, and a library let go of by as many
// dlcloses begins afresh the next time, its variables as the file has them. A game
// loads its menu's module, lets it go and loads it again for the next one, and
// the module counts on its variables being zero.

void LibcBridge::setDlError(std::string why) {
    // IOS32_DLWATCH: every name this answers no to. A runtime that fills a
    // function table through dlsym calls through the table unchecked, so
    // the miss is seen only as a jump to zero somewhere later.
    static const bool watch = getenv("IOS32_DLWATCH") != nullptr;
    if (watch) NSLog(@"ios32: dl: %s", why.c_str());
    dl_error_ = std::move(why);
    if (!dl_error_cell_) dl_error_cell_ = heap_.alloc(256);
    if (!dl_error_cell_) return;
    const size_t n = std::min<size_t>(dl_error_.size(), 255);
    heap_.memory()->writeBytes(dl_error_cell_, dl_error_.data(), n);
    heap_.memory()->write<uint8_t>(dl_error_cell_ + static_cast<uint32_t>(n), 0);
}

void LibcBridge::setOwnLibraries(std::vector<std::string> files) {
    own_libraries_.assign(files.size(), OwnLibrary{});
    for (size_t k = 0; k < files.size(); ++k) own_libraries_[k].file = std::move(files[k]);
}

size_t LibcBridge::ownLibraryHolding(uint32_t addr, const Loader& loader) const {
    const auto& images = loader.images();
    for (size_t k = 0; k < images.size(); ++k) {
        const auto& [img, slide] = images[k];
        const ImageSegment* seg = img->segments();
        for (uint32_t i = 0; i < img->segmentCount(); ++i) {
            const uint64_t lo = uint64_t(seg[i].vmaddr) + slide;
            if (seg[i].vmsize && addr >= lo && addr < lo + seg[i].vmsize) return k;
        }
    }
    return 0;
}

// Which of the app's libraries `path` is, or 0. By the file it leads to, for a
// guest's paths go through links of this side's; and with dyld's own words for
// the places a library is looked for in.
size_t LibcBridge::ownLibraryNamed(const std::string& path, uint32_t caller, const Loader& loader) const {
    if (own_libraries_.size() < 2 || path.empty()) return 0;
    auto directoryOf = [](const std::string& file) { return file.substr(0, file.rfind('/') + 1); };
    const std::string app = directoryOf(own_libraries_[0].file);
    std::vector<std::string> places;
    auto after = [&](const char* word) { return path.substr(strlen(word)); };
    if (path.rfind("@executable_path/", 0) == 0) {
        places = {app + after("@executable_path/")};
    } else if (path.rfind("@loader_path/", 0) == 0) {
        const size_t from = ownLibraryHolding(caller, loader);
        const std::string& file = own_libraries_[from < own_libraries_.size() ? from : 0].file;
        places = {(file.empty() ? app : directoryOf(file)) + after("@loader_path/")};
    } else if (path.rfind("@rpath/", 0) == 0) {
        places = {app + "Frameworks/" + after("@rpath/"), app + after("@rpath/")};
    } else {
        places = {path};
    }
    for (const std::string& place : places) {
        struct stat asked, ours;
        if (::stat(place.c_str(), &asked) != 0) continue;
        for (size_t k = 1; k < own_libraries_.size(); ++k) {
            const std::string& file = own_libraries_[k].file;
            if (!file.empty() && ::stat(file.c_str(), &ours) == 0 && ours.st_ino == asked.st_ino &&
                ours.st_dev == asked.st_dev)
                return k;
        }
    }
    return 0;
}

// What `dlsym` finds by a library's handle: its own, or what it links has, or
// what those link. `asked` is those already looked in, for two may link each
// other.
uint32_t LibcBridge::ownLibraryExport(size_t k, const std::string& name, const Loader& loader,
                                      std::vector<size_t>* asked) const {
    std::vector<size_t> first;
    if (!asked) asked = &first;
    if (k >= loader.images().size() || std::find(asked->begin(), asked->end(), k) != asked->end()) return 0;
    asked->push_back(k);
    const auto& [img, slide] = loader.images()[k];
    const ImageExport* e = img->exports();
    for (uint32_t i = 0; i < img->exportCount(); ++i) {
        const std::string_view sym = img->str(e[i].sym_off);
        if (sym.size() > 1 && sym[0] == '_' && sym.substr(1) == name) return e[i].addr + slide;
    }
    for (size_t j = 1; j < loader.images().size(); ++j)
        if (loader.links(k, j))
            if (const uint32_t at = ownLibraryExport(j, name, loader, asked)) return at;
    return 0;
}

void LibcBridge::openOwnLibrary(size_t k, Interpreter& interpreter, ObjCBridge& objc) {
    const Loader& loader = interpreter.loaderRef();
    GuestMemory& memory = *heap_.memory();
    OwnLibrary& lib = own_libraries_[k];
    // One that was there at the launch had its beginning then.
    if (lib.opens++ || k < loader.firstLater() || (lib.stays && !lib.as_loaded.empty())) return;
    const auto& [img, slide] = loader.images()[k];
    if (lib.as_loaded.empty()) {
        // What the runtime holds of a library's classes it holds for good, so
        // dyld keeps one that has any.
        lib.stays |= img->findSection("__DATA", "__objc_imageinfo") || img->findSection("__DATA", "__objc_classlist");
        const ImageSegment* seg = img->segments();
        for (uint32_t i = 0; i < img->segmentCount(); ++i) {
            if (!(seg[i].prot & kProtWrite) || !seg[i].vmsize) continue;
            OwnLibrary::Segment kept{seg[i].vmaddr + slide, seg[i].vmsize, {}};
            const uint8_t* from = static_cast<const uint8_t*>(memory.host(kept.at));
            size_t n = kept.size;
            while (n && !from[n - 1]) --n;
            kept.bytes.assign(from, from + n);
            lib.as_loaded.push_back(std::move(kept));
        }
        // So that one with nothing to write is known to have been opened.
        if (lib.as_loaded.empty()) lib.as_loaded.emplace_back();
    } else if (lib.was_let_go) {
        for (const OwnLibrary::Segment& kept : lib.as_loaded) {
            uint8_t* to = static_cast<uint8_t*>(memory.host(kept.at));
            if (!kept.size) continue;
            memcpy(to, kept.bytes.data(), kept.bytes.size());
            memset(to + kept.bytes.size(), 0, kept.size - kept.bytes.size());
        }
    }
    lib.was_let_go = false;
    // What it links has its beginning first.
    for (size_t j = loader.firstLater(); j < loader.images().size(); ++j)
        if (j != k && j < own_libraries_.size() && loader.links(k, j)) openOwnLibrary(j, interpreter, objc);
    auto run = [&](uint32_t fn, std::vector<uint32_t> with, const char* what) {
        uint64_t out = 0;
        std::string why;
        if (!objc.callGuestPointer(fn, with, {}, &out, &why))
            NSLog(@"ios32: dlopen: %s of %s at %#x: %s", what, own_libraries_[k].file.c_str(), fn, why.c_str());
    };
    // Its +load methods and then its initialisers, which is dyld's order.
    const auto loads = objc.guestLoadMethods(*img, slide);
    const uint32_t load = loads.empty() ? 0 : objc.guestSelector("load");
    for (const auto& [cls, imp] : loads) run(imp, {cls, load}, "a +load");
    for (uint32_t i = 0; i < img->initialiserCount(); ++i) run(img->initialisers()[i] + slide, {}, "an initialiser");
    NSLog(@"ios32: dlopen: %s, %zu +load methods and %u initialisers", own_libraries_[k].file.c_str(), loads.size(),
          img->initialiserCount());
}

void LibcBridge::closeOwnLibrary(size_t k, Interpreter& interpreter, ObjCBridge& objc) {
    const Loader& loader = interpreter.loaderRef();
    if (!own_libraries_[k].opens || --own_libraries_[k].opens) return;
    if (k < loader.firstLater() || own_libraries_[k].stays) return;
    auto run = [&](uint32_t fn, uint32_t with) {
        uint64_t out = 0;
        std::string why;
        if (!objc.callGuestPointer(fn, {with}, {}, &out, &why))
            NSLog(@"ios32: dlclose: %#x of %s: %s", fn, own_libraries_[k].file.c_str(), why.c_str());
    };
    // The last asked for goes first; one of them may ask for another.
    while (!own_libraries_[k].at_exit.empty()) {
        const auto [fn, arg] = own_libraries_[k].at_exit.back();
        own_libraries_[k].at_exit.pop_back();
        run(fn, arg);
    }
    const auto& [img, slide] = loader.images()[k];
    if (const ImageSection* ends = img->findSection("__DATA", "__mod_term_func"))
        for (uint32_t i = ends->size / 4; i-- > 0;) run(heap_.memory()->read<uint32_t>(ends->addr + slide + i * 4), 0);
    own_libraries_[k].was_let_go = true;
    own_libraries_[k].everyones = false;
    for (size_t j = loader.firstLater(); j < loader.images().size(); ++j)
        if (j != k && j < own_libraries_.size() && loader.links(k, j)) closeOwnLibrary(j, interpreter, objc);
}

void LibcBridge::ownLibraryRunsAtItsEnd(uint32_t fn, uint32_t arg, const Loader& loader) {
    if (loader.firstLater() >= loader.images().size() || !fn) return;
    const size_t k = ownLibraryHolding(fn & ~1u, loader);
    if (k >= loader.firstLater() && k < own_libraries_.size()) own_libraries_[k].at_exit.push_back({fn, arg});
}
