// Part of core/host/m32run.cpp: main's probe --systemstores.
        if (do_systemstores) {
            hdr("the person's stores, asked for by name");
            // The class a guest is given for each, first as the launcher's
            // guest and then as an app whose process is its own: the system's
            // where the main bundle has words to ask the person in and the
            // class is there. Only looked up; nothing is sent to any of them.
            Interpreter probe(img, memory, loader);
            const uint32_t scratch = 0xC0790000u;
            std::string perr;
            if (!memory.mapRange(scratch, 0x8000, kProtRead | kProtWrite, &perr) || !memory.commit(&perr)) {
                fprintf(stderr, "error: %s\n", perr.c_str());
                return 1;
            }
            auto given = [&](const char* name) -> std::string {
                memcpy(memory.host(scratch), name, strlen(name) + 1);
                probe.cpu().r[0] = scratch;
                probe.cpu().sp() = scratch + 0x7000;
                probe.cpu().lr() = 0;
                const uint32_t idx = loader.importIndexForTrap(loader.trapForSymbol("_objc_getClass"));
                if (idx == UINT32_MAX || !bridge.dispatch(probe, idx).handled) return "declined";
                const uint32_t cls = probe.cpu().r[0];
                return cls ? class_getName((Class)bridge.objectFor(cls)) : "nil";
            };
            const char* const names[] = {
                "PHPhotoLibrary", "PHFetchResult", "PHAsset", "PHCollection", "PHAssetCollection",
                "PHCollectionList", "PHImageManager", "PHCachingImageManager", "ALAssetsLibrary",
                "CNContactStore", "EKEventStore", "MPMediaLibrary", "MPMediaQuery",
                "SKCloudServiceController", "CMPedometer", "INPreferences"};
            std::vector<std::string> launchers;
            for (const char* name : names) launchers.push_back(given(name));
            const std::string type = "_probe._tcp", listed = bonjourListing(type);
            actAsAStandaloneApp("com.example.probe.host", "com.example.probe.addon");
            for (size_t i = 0; i < std::size(names); ++i)
                printf("  %-26s %-32s %s\n", names[i], launchers[i].c_str(), given(names[i]).c_str());
            printf("  to the launcher: %s\n  to the app: %s\n", listed.c_str(), bonjourListing(type).c_str());
            return 0;
        }
