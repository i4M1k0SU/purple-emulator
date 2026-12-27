// A slice of a universal file that begins past the page its code begins in, told to
// begin before it, in a copy of the file.
//
// The system decrypts by pages of 16 KiB, and a page by its place in the file; but
// it never answers for one that begins before the slice does (Decryption.swift). A
// slice linked before 2013 begins on any page of 4 KiB, and then its code's first
// page can be such a one. Where a slice begins is what the file's headers say, and
// the system takes their word: in a copy that says the slice begins lower, with its
// header there, every byte of the code is where it was, and is decrypted.
//
// Measured on iPadOS 16.7: of a file it has not seen, the system reads the universal
// header, and the header and the signature of every slice, and refuses the file if one
// of those is not as it was signed for, apart from where it is. The rest it does not
// look at until it is asked for it. The copy is as encrypted as the file.
import Foundation
import MachO

final class MovedSlice {
    /// The copy, open.
    var file: Int32 { handle.fileDescriptor }

    private let handle: FileHandle
    private let directory: URL

    /// Of the Mach-O open at `file`, whose bytes are `bytes`, with the slice at `slice`
    /// beginning at `page` or below. Nil where nothing before the page can be spared.
    /// The copy is made in `copies`, a directory of this process's alone, which goes
    /// with the last of them.
    init?(of file: Int32, _ bytes: FileBytes, slice: Int, toHold page: Int, in copies: String) throws {
        guard let header = bytes.header(ofSliceAt: slice, movedBelow: page) else { return nil }
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(file, F_GETPATH, &name) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let original = URL(fileURLWithPath: String(cString: name)), files = FileManager.default
        // The system knows a file it has seen by its path, whatever is there by then: so
        // one that has not been.
        let place = URL(fileURLWithPath: copies, isDirectory: true), ours = "\(getpid())-"
        directory = place.appendingPathComponent(ours + UUID().uuidString, isDirectory: true)
        // What is not this process's was left by one that was ended.
        for left in (try? files.contentsOfDirectory(atPath: copies)) ?? [] where !left.hasPrefix(ours) {
            try? files.removeItem(at: place.appendingPathComponent(left))
        }
        let app = original.deletingLastPathComponent()
        let beside = directory.appendingPathComponent(app.lastPathComponent, isDirectory: true)
        let copy = beside.appendingPathComponent(original.lastPathComponent)
        do {
            try files.createDirectory(at: beside, withIntermediateDirectories: true)
            // On one volume the two share their blocks, and a copy takes no room. Nor is what
            // is below read, which the sandbox keeps an app from.
            try files.copyItem(at: original, to: copy)
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: copy.path)
            // Whose the app is, and what it was encrypted with.
            let keys = app.appendingPathComponent("SC_Info", isDirectory: true)
            if files.fileExists(atPath: keys.path) {
                try files.copyItem(at: keys, to: beside.appendingPathComponent("SC_Info", isDirectory: true))
            }
            handle = try FileHandle(forUpdating: copy)
            for part in header {
                try handle.seek(toOffset: UInt64(part.at))
                try handle.write(contentsOf: part.bytes)
            }
        } catch {
            Self.remove(directory)
            throw error
        }
    }

    deinit {
        try? handle.close()
        Self.remove(directory)
    }

    /// The directory above is not empty, and stays, while there is another copy.
    private static func remove(_ directory: URL) {
        try? FileManager.default.removeItem(at: directory)
        rmdir(directory.deletingLastPathComponent().path)
    }
}

extension FileBytes {
    private static let page = 0x1000

    /// Whether the system can be asked for the code of the 32-bit slice at `start`, or
    /// need not be: false of one it knows no page of and that has no room before it.
    func canBeRead(sliceAt start: UInt64) -> Bool {
        guard let (_, at) = command(LC_ENCRYPTION_INFO, ofThe32BitSliceAt: start),
              let range = value(encryption_info_command.self, at: at), range.cryptid != 0 else { return true }
        let low = (Int(start) + Int(range.cryptoff)) & ~(Int(getpagesize()) - 1)
        return low >= Int(start) || header(ofSliceAt: Int(start), movedBelow: low) != nil
    }

    /// What is to be written, and where, for the slice at `slice` to begin at `limit`, or as
    /// little below it as there is room for its header: that header, and what the
    /// file's own says of the slice.
    fileprivate func header(ofSliceAt slice: Int, movedBelow limit: Int) -> [(at: Int, bytes: Data)]? {
        guard let length = headerLength(ofSliceAt: slice) else { return nil }
        let kept = self.kept
        guard let place = stride(from: limit, to: 0, by: -Self.page).first(where: { place in
                  !kept.contains { $0.overlaps(place..<place + length) }
              }), var header = part(at: UInt64(slice), count: UInt64(length)).map({ Data($0) }) else { return nil }
        let lower = slice - place
        // Two places in it are counted from where the slice begins, and asked for: the
        // code that is encrypted, and the signature.
        for (kind, field) in [(LC_ENCRYPTION_INFO, MemoryLayout<encryption_info_command>.offset(of: \.cryptoff)),
                              (LC_CODE_SIGNATURE, MemoryLayout<linkedit_data_command>.offset(of: \.dataoff))] {
            guard let field, let (_, at) = command(kind, ofThe32BitSliceAt: UInt64(slice)) else { continue }
            guard header.add(lower, at: Int(at) - slice + field, \.littleEndian) else { return nil }
        }
        var written = [(at: place, bytes: header)]
        for index in sliceIndices where self.slice(index)?.offset == UInt64(slice) {
            let at = MemoryLayout<fat_header>.size + MemoryLayout<fat_arch>.stride * Int(index)
            guard var arch = part(at: UInt64(at), count: UInt64(MemoryLayout<fat_arch>.stride)).map({ Data($0) }),
                  let offset = MemoryLayout<fat_arch>.offset(of: \.offset), arch.add(-lower, at: offset, \.bigEndian),
                  let size = MemoryLayout<fat_arch>.offset(of: \.size), arch.add(lower, at: size, \.bigEndian)
            else { return nil }
            written.append((at, arch))
        }
        return written
    }

    /// How long the header of the 32-bit slice at `slice` is, with its load commands.
    private func headerLength(ofSliceAt slice: Int) -> Int? {
        guard let header = value(mach_header.self, at: UInt64(slice)), header.magic == MH_MAGIC,
              header.cputype == CPU_TYPE_ARM else { return nil }
        return MemoryLayout<mach_header>.size + Int(header.sizeofcmds)
    }

    /// What the system reads of the file before anything else, which is to stay as it is:
    /// the header of the file, and of each slice the header, the signature and the first
    /// page that is encrypted. All of a slice that is not 32-bit ARM.
    private var kept: [Range<Int>] {
        var kept = [0..<MemoryLayout<fat_header>.size + MemoryLayout<fat_arch>.stride * sliceIndices.count]
        for slice in sliceIndices.compactMap(slice) {
            let start = Int(slice.offset)
            guard let length = headerLength(ofSliceAt: start) else {
                kept.append(start..<start + Int(slice.size))
                continue
            }
            kept.append(start..<start + length)
            if let (_, at) = command(LC_CODE_SIGNATURE, ofThe32BitSliceAt: slice.offset),
               let signature = value(linkedit_data_command.self, at: at) {
                kept.append(start + Int(signature.dataoff)..<start + Int(signature.dataoff) + Int(signature.datasize))
            }
            if let (_, at) = command(LC_ENCRYPTION_INFO, ofThe32BitSliceAt: slice.offset),
               let code = value(encryption_info_command.self, at: at) {
                kept.append(start + Int(code.cryptoff)..<start + Int(code.cryptoff) + Self.page)
            }
        }
        return kept
    }
}

extension Data {
    /// Adds to a number of 32 bits, whose bytes are in the order `order` gives. False where
    /// there is none, or the sum is not one.
    fileprivate mutating func add(_ more: Int, at offset: Int, _ order: KeyPath<UInt32, UInt32>) -> Bool {
        guard offset + MemoryLayout<UInt32>.size <= count else { return false }
        return withUnsafeMutableBytes { bytes in
            let was = Int(bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)[keyPath: order])
            guard let sum = UInt32(exactly: was + more) else { return false }
            bytes.storeBytes(of: sum[keyPath: order], toByteOffset: offset, as: UInt32.self)
            return true
        }
    }
}
