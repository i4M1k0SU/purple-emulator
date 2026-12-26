// Signs an executable ad hoc, as `codesign -s -` does, where there is no
// codesign: on the device, as an app is installed. A standalone app has to be
// signed for itself (docs/standalone.md), since the system takes who a process
// is from the entitlements in its signature.
//
// Ad hoc is what it says: no certificate stands behind it, and iOS runs such
// an executable only where a jailbreak has it do so.
import CommonCrypto
import Foundation
import MachO

/// The parts of a signature, as the kernel's cs_blobs.h has them. Every number in one
/// is big-endian.
enum SignatureBlob: UInt32 {
    case all = 0xfade0cc0
    case codeDirectory = 0xfade0c02
    case requirements = 0xfade0c01
    case entitlements = 0xfade7171
    case entitlementsDER = 0xfade7172
    case cms = 0xfade0b01

    fileprivate func holding(_ content: Data) -> Data {
        var made = Data()
        made.append(big: rawValue)
        made.append(big: UInt32(8 + content.count))
        return made + content
    }
}

/// ...and by what number it has each of them.
enum SignatureSlot: UInt32 {
    case codeDirectory = 0
    case requirements = 2
    case entitlements = 5
    case entitlementsDER = 7
    case cms = 0x10000
}

/// Puts a signature on the thin arm64 Mach-O at `path`, in place of the one it has.
/// The file is replaced by a new one: the kernel keeps what it knows of a signature
/// with the file it read it from.
func sign(executableAt path: String, as identifier: String, entitledTo entitlements: Entitlements) throws {
    var program = try Program(NSData(contentsOfFile: path, options: []) as Data)
    let parts = [
        Part(slot: .requirements, blob: SignatureBlob.requirements.holding(Data(count: 4))),
        Part(slot: .entitlements, blob: SignatureBlob.entitlements.holding(try entitlements.xml)),
        Part(slot: .entitlementsDER, blob: SignatureBlob.entitlementsDER.holding(entitlements.der)),
    ]
    let cms = Part(slot: .cms, blob: SignatureBlob.cms.holding(Data()))
    let directory = CodeDirectory(of: program, identifier: identifier, entitlements: entitlements)

    let index = 12 + 8 * (parts.count + 2)
    let size = index + directory.size + (parts + [cms]).reduce(0) { $0 + $1.blob.count }
    // Everything the pages say, before they are hashed.
    program.makeRoom(for: size.roundedUp(to: 16))

    let whole = [Part(slot: .codeDirectory, blob: directory.blob(over: program.bytes, and: parts))] + parts + [cms]
    var signature = Data()
    signature.append(big: SignatureBlob.all.rawValue)
    signature.append(big: UInt32(size))
    signature.append(big: UInt32(whole.count))
    var at = index
    for part in whole {
        signature.append(big: part.slot.rawValue)
        signature.append(big: UInt32(at))
        at += part.blob.count
    }
    for part in whole { signature += part.blob }
    signature += Data(count: size.roundedUp(to: 16) - size)

    let mode = (try? FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int) ?? 0o755
    try ((program.bytes + signature) as NSData).write(toFile: path, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)
}

private struct Part {
    let slot: SignatureSlot
    let blob: Data
}

// MARK: - What is signed

/// An executable for arm64 alone: all of it that is before its signature.
private struct Program {
    private(set) var bytes: Data
    let text: segment_command_64
    private var linkedit: (at: Int, command: segment_command_64)
    private var signature: (at: Int, command: linkedit_data_command)

    /// Where the signature is to begin.
    var limit: Int { Int(signature.command.dataoff) }

    init(_ file: Data) throws {
        let said = FileBytes(data: file)
        let start = MemoryLayout<mach_header_64>.size
        guard var header = said.value(mach_header_64.self, at: 0), header.magic == MH_MAGIC_64,
              header.cputype == CPU_TYPE_ARM64, header.filetype == MH_EXECUTE,
              Int(header.sizeofcmds) <= file.count - start, file.count <= Int(UInt32.max) - 16
        else { throw StandaloneError.signature("it is not an executable for arm64 alone") }

        // Where the signature goes, and what else says how large the file is.
        var text: segment_command_64?
        var linkedit: (at: Int, command: segment_command_64)?
        var signature: (at: Int, command: linkedit_data_command)?
        var firstByte = file.count
        var at = start
        let end = start + Int(header.sizeofcmds)
        for _ in 0..<header.ncmds {
            guard end - at >= MemoryLayout<load_command>.size, let command = said.value(load_command.self, at: UInt64(at)),
                  command.cmdsize >= MemoryLayout<load_command>.size, Int(command.cmdsize) <= end - at else { break }
            let next = at + Int(command.cmdsize)
            if command.cmd == LC_SEGMENT_64, next - at >= MemoryLayout<segment_command_64>.size,
               let segment = said.value(segment_command_64.self, at: UInt64(at)) {
                if segment.isNamed(SEG_TEXT) { text = segment }
                if segment.isNamed(SEG_LINKEDIT) { linkedit = (at, segment) }
                var section = at + MemoryLayout<segment_command_64>.size
                for _ in 0..<segment.nsects {
                    guard next - section >= MemoryLayout<section_64>.size,
                          let one = said.value(section_64.self, at: UInt64(section)) else { break }
                    if one.offset != 0 { firstByte = min(firstByte, Int(one.offset)) }
                    section += MemoryLayout<section_64>.size
                }
            } else if command.cmd == LC_CODE_SIGNATURE, next - at >= MemoryLayout<linkedit_data_command>.size,
                      let one = said.value(linkedit_data_command.self, at: UInt64(at)) {
                signature = (at, one)
            }
            at = next
        }
        guard let text, let linkedit else { throw StandaloneError.signature("it has no __TEXT or no __LINKEDIT") }

        let whole = file.count.roundedUp(to: 16)
        var file = file
        if signature == nil {
            // Nobody has signed it: the command goes after the last one.
            let command = linkedit_data_command(cmd: UInt32(LC_CODE_SIGNATURE), cmdsize: 16, dataoff: UInt32(whole),
                                                datasize: 0)
            guard end + Int(command.cmdsize) <= firstByte else {
                throw StandaloneError.signature("it has no room for the command that names a signature")
            }
            header.ncmds &+= 1
            header.sizeofcmds += command.cmdsize
            file.put(header, at: 0)
            signature = (end, command)
        }
        guard let signature, case let limit = Int(signature.command.dataoff), limit <= whole,
              limit >= max(linkedit.command.fileoff, UInt64(signature.at + 16), UInt64(end))
        else { throw StandaloneError.signature("its signature is not at its end") }
        self.text = text
        self.linkedit = linkedit
        self.signature = signature
        bytes = file.prefix(limit) + Data(count: max(0, limit - file.count))
    }

    /// Says in the headers that so much follows.
    mutating func makeRoom(for size: Int) {
        signature.command.datasize = UInt32(size)
        linkedit.command.filesize = UInt64(limit + size) - linkedit.command.fileoff
        linkedit.command.vmsize = (linkedit.command.filesize + 0x3fff) & ~0x3fff
        bytes.put(signature.command, at: signature.at)
        bytes.put(linkedit.command, at: linkedit.at)
    }
}

extension segment_command_64 {
    fileprivate func isNamed(_ name: String) -> Bool {
        withUnsafeBytes(of: segname) { $0.prefix { $0 != 0 }.elementsEqual(name.utf8) }
    }
}

// MARK: - The hashes

/// What a signature has of the code and of its other parts: their hashes, and what
/// the kernel knows the program by.
private struct CodeDirectory {
    private let identifier: String
    private let limit: Int
    private let text: segment_command_64
    private let flags: UInt64

    /// What is hashed at a time: a page of the machines this is for.
    private static let page = 0x4000
    private static let hashSize = Int(CC_SHA256_DIGEST_LENGTH)
    /// Its numbers, of its version 0x20400.
    private static let headSize = 88
    /// The special slots, which count down to the first page's.
    private static let special = SignatureSlot.entitlementsDER.rawValue

    init(of program: Program, identifier: String, entitlements: Entitlements) {
        self.identifier = identifier
        limit = program.limit
        text = program.text
        var flags: UInt64 = 0x1  // the process's main program
        if case .flag(true) = entitlements["get-task-allow"] { flags |= 0x10 }  // may have pages nobody signed
        if case .flag(true) = entitlements["dynamic-codesigning"] { flags |= 0x20 }  // ...and a JIT
        self.flags = flags
    }

    private var pages: Int { limit.roundedUp(to: Self.page) / Self.page }
    private var hashOffset: Int { Self.headSize + identifier.utf8.count + 1 + Int(Self.special) * Self.hashSize }
    var size: Int { hashOffset + pages * Self.hashSize }

    func blob(over code: Data, and parts: [Part]) -> Data {
        var made = Data()
        for number in [
            SignatureBlob.codeDirectory.rawValue, UInt32(size), 0x20400,
            0x2,  // ad hoc
            UInt32(hashOffset), UInt32(Self.headSize), Self.special, UInt32(pages), UInt32(limit),
        ] { made.append(big: number) }
        // The size of a hash, SHA-256, the platform, and the page as a power of two.
        made += [UInt8(Self.hashSize), 2, 0, UInt8(Self.page.trailingZeroBitCount)]
        for number: UInt32 in [0, 0, 0, 0] { made.append(big: number) }  // spare, scatter, team, spare
        // The limit in 64 bits, where 32 do not do, and the segment that is run.
        for number in [0, text.fileoff, text.filesize, flags] { made.append(big: number) }
        made += identifier.utf8
        made.append(0)
        // An empty one is of what is not there: a bundle's Info.plist and its list of
        // resources, which are not looked at of an executable signed by itself.
        for slot in (1...Self.special).reversed() {
            made += parts.first { $0.slot.rawValue == slot }?.blob.sha256 ?? Data(count: Self.hashSize)
        }
        for start in stride(from: 0, to: limit, by: Self.page) {
            made += code[start..<min(start + Self.page, limit)].sha256
        }
        return made
    }
}

// MARK: -

extension Data {
    fileprivate var sha256: Data {
        var digest = Data(count: Int(CC_SHA256_DIGEST_LENGTH))
        digest.withUnsafeMutableBytes { to in
            withUnsafeBytes { from in
                _ = CC_SHA256(from.baseAddress, CC_LONG(from.count), to.bindMemory(to: UInt8.self).baseAddress)
            }
        }
        return digest
    }

    fileprivate mutating func append<Number: FixedWidthInteger>(big number: Number) {
        Swift.withUnsafeBytes(of: number.bigEndian) { append(contentsOf: $0) }
    }

    /// Writes over what is there.
    fileprivate mutating func put<Value: BitwiseCopyable>(_ value: Value, at offset: Int) {
        Swift.withUnsafeBytes(of: value) { replaceSubrange(offset..<offset + $0.count, with: $0) }
    }
}

extension Int {
    fileprivate func roundedUp(to step: Int) -> Int { (self + step - 1) / step * step }
}
