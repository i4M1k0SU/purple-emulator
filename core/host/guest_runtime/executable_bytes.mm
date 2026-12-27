// Part of core/host/guest_runtime.mm, which includes it; not compiled by itself.
//
// The Mach-O at a path, as everything that reads the code of an app reads it.
//
// Mapped rather than read: a build already peaks at a quarter of a gigabyte,
// and file-backed pages are the one part of that the kernel can drop again
// under pressure.
//
// In the add-on's build (IOS32_ADDON=1) an executable that is still encrypted
// is given as the system decrypts it, in this process's memory and nowhere
// else: the file stays as it was bought, and what is written is the image made
// of it. See tweak/standalone/Decryption.swift and docs/standalone.md. No other build
// has that; there it is refused, as before.
#if IOS32_ADDON
extern "C" int mremap_encrypted(void*, size_t, uint32_t, uint32_t, uint32_t);
#endif

NSData* executableBytes(NSString* path, NSError** error) {
    NSData* as_stored = [NSData dataWithContentsOfFile:path
                                               options:NSDataReadingMappedIfSafe
                                                 error:error];
#if IOS32_ADDON
    const size_t size = as_stored.length;
    const int fd = size ? open(path.fileSystemRepresentation, O_RDONLY | O_CLOEXEC) : -1;
    if (fd < 0) return as_stored;
    // A mapping of its own to write in: only the pages decrypted are copied.
    void* bytes = mmap(nullptr, size, PROT_READ | PROT_WRITE, MAP_PRIVATE, fd, 0);
    if (bytes != MAP_FAILED) {
        NSString* copies = [PurpleDecryption copiesOfApp:NSBundle.mainBundle.bundleIdentifier ?: @""];
        PurpleDecryption* read = [[[PurpleDecryption alloc] initWithFile:fd
                                                                   bytes:bytes
                                                                    size:size
                                                                   remap:mremap_encrypted
                                                                patience:20
                                                                  copies:copies] autorelease];
        if (read.why)
            logf("ios32: %s is encrypted: %s", path.lastPathComponent.UTF8String, read.why.UTF8String);
        if (read.slices) {
            close(fd);
            return [[NSData alloc] initWithBytesNoCopy:bytes
                                                length:size
                                           deallocator:^(void* at, NSUInteger length) {
                                               munmap(at, length);
                                           }];
        }
        munmap(bytes, size);
    }
    close(fd);
#endif
    return as_stored;
}
