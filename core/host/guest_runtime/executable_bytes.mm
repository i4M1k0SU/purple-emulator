// Part of core/host/guest_runtime.mm, which includes it; not compiled by itself.
//
// The Mach-O at a path, as everything that reads the code of an app reads it.
//
// Mapped rather than read: a build already peaks at a quarter of a gigabyte,
// and file-backed pages are the one part of that the kernel can drop again
// under pressure.

NSData* executableBytes(NSString* path, NSError** error) {
    return [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:error];
}
