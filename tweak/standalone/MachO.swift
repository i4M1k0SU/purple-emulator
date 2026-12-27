// What an executable or a library is, by its headers.
//
// The file is whatever somebody installed, and who reads it can be root. So a
// place the file names is asked for like any other, and is nil where the file does
// not reach; no number in it is counted on to be one that can be added up in 32 bits.
import Foundation
import MachO

/// The bytes of a file, by their place in it.
struct FileBytes {
    let data: Data

    func part(at offset: UInt64, count: UInt64) -> Data? {
        let size = UInt64(data.count)
        guard offset <= size, count <= size - offset else { return nil }
        let start = data.startIndex + Int(offset)
        return data[start..<start + Int(count)]
    }

    /// One of the headers' structures as the file has it, which need not be aligned there.
    func value<Value>(_: Value.Type, at offset: UInt64) -> Value? {
        part(at: offset, count: UInt64(MemoryLayout<Value>.size))?.withUnsafeBytes { $0.loadUnaligned(as: Value.self) }
    }

    /// A number of a universal header or of a signature, which are big-endian.
    func big32(at offset: UInt64) -> UInt32? {
        value(UInt32.self, at: offset).map(UInt32.init(bigEndian:))
    }
}

extension FileBytes {
    /// How many slices a universal file says it has. Nil where it is not one.
    var sliceCount: UInt32? {
        big32(at: 0) == FAT_MAGIC ? big32(at: 4) : nil
    }

    /// The first sixteen of them, which is more than there are kinds of ARM.
    var sliceIndices: Range<UInt32> { 0..<min(sliceCount ?? 0, 16) }

    /// What such a file says of one of them.
    func slice(_ index: UInt32) -> (cpu: cpu_type_t, subtype: cpu_subtype_t, offset: UInt64, size: UInt64)? {
        let at = UInt64(MemoryLayout<fat_header>.size) + UInt64(MemoryLayout<fat_arch>.stride) * UInt64(index)
        guard let arch = value(fat_arch.self, at: at) else { return nil }
        // The top byte of a subtype is not of the processor.
        return (cpu_type_t(bigEndian: arch.cputype), cpu_subtype_t(bigEndian: arch.cpusubtype) & 0xFF,
                UInt64(UInt32(bigEndian: arch.offset)), UInt64(UInt32(bigEndian: arch.size)))
    }

    /// The header of the 32-bit ARM Mach-O at `start`, and the place of its first load
    /// command of this kind. Nil where it has none, or is not such a Mach-O. How long
    /// the command says it is has not been looked at.
    func command(_ kind: Int32, ofThe32BitSliceAt start: UInt64) -> (header: mach_header, offset: UInt64)? {
        guard let header = value(mach_header.self, at: start), header.magic == MH_MAGIC, header.cputype == CPU_TYPE_ARM
        else { return nil }
        var at = start + UInt64(MemoryLayout<mach_header>.size)
        for _ in 0..<header.ncmds {
            guard let command = value(load_command.self, at: at),
                  command.cmdsize >= MemoryLayout<load_command>.size else { return nil }
            if command.cmd == UInt32(kind) { return (header, at) }
            at += UInt64(command.cmdsize)
        }
        return nil
    }
}

/// Which of the two kinds of ARM there is code for.
struct ArmCode: OptionSet {
    let rawValue: Int
    static let thirtyTwoBit = ArmCode(rawValue: 1 << 0)
    static let sixtyFourBit = ArmCode(rawValue: 1 << 1)
}

extension ArmCode {
    /// In the file at `path`: neither where it is no Mach-O.
    init(ofFileAt path: String) {
        // The headers of every slice are in here: a universal header names twenty
        // bytes a slice, and what is asked is only what it names.
        let head = try? FileHandle(forReadingAtPath: path)?.read(upToCount: 4096)
        self = FileBytes(data: head ?? Data()).code
    }

    fileprivate init(cpu: cpu_type_t) {
        switch cpu {
        case CPU_TYPE_ARM: self = .thirtyTwoBit
        case CPU_TYPE_ARM64: self = .sixtyFourBit
        default: self = []
        }
    }
}

extension FileBytes {
    fileprivate var code: ArmCode {
        if let header = value(mach_header.self, at: 0), header.magic == MH_MAGIC || header.magic == MH_MAGIC_64 {
            return ArmCode(cpu: header.cputype)
        }
        var found: ArmCode = []
        for index in 0..<(sliceCount ?? 0) {
            // One that says it has more than there are says nothing to go by.
            guard let slice = slice(index) else { return [] }
            found.formUnion(ArmCode(cpu: slice.cpu))
        }
        return found
    }
}
