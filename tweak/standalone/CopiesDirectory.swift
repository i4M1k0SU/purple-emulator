// Where an app puts the copy of its program that the system is asked about
// (MovedSlice.swift). What is entitled to the place and what uses it are two programs.

/// The directory of the app of this identifier, there while it has a copy in it.
///
/// Not in the app's container: the system's own program that decrypts, fairplayd, is
/// kept from reading any file there, and a copy it cannot read is refused. Measured on
/// iPadOS 16.7. It is a path with no link in it, as an entitlement has to name one.
func copiesDirectory(ofApp identifier: String) -> String {
    "/private/var/mobile/Library/Caches/jp.i4m1k0su.purple-addon.\(identifier)"
}
