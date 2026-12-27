// Reads an app as it was bought. The App Store encrypts the code of an app for
// the account that bought it, and iOS decrypts it, page by page as they are
// touched, on a device that account is signed in to. A 32-bit app is no
// exception: no system since iOS 11 runs one, and iPadOS 16.7 still decrypts
// it (docs/standalone.md, "An app that is still encrypted").
//
// This is not a decryption. It asks the system for its own, by the call dyld
// maps an encrypted library with, and copies what the system then lets this
// process read. Where the system refuses -- another account's app, one whose
// SC_Info is missing -- there is nothing here to go round it with, and the
// bytes are left encrypted.
//
// Apple publishes no way to ask, so this is in the add-on's build alone
// (IOS32_ADDON=1); see AGENTS.md, "APIs Apple does not publish".
import Foundation
import MachO

/// What became of the encrypted code of an executable.
@objc(PurpleDecryption)
public final class PurpleDecryption: NSObject {
    /// How many slices are now readable that were not.
    @objc public private(set) var slices = 0
    /// What became of the last of those that are not. Nil when there was none.
    @objc public private(set) var why: String?

    /// The call: a range already mapped from a file is from then on what the system
    /// decrypts of it. mremap_encrypted, or a check's stand-in for it. Called on a
    /// thread of its own.
    public typealias Remap = @convention(c) (
        _ at: UnsafeMutableRawPointer, _ size: UInt, _ cryptid: UInt32, _ cputype: UInt32, _ cpusubtype: UInt32
    ) -> Int32

    /// `bytes` is the Mach-O open at `file`, whole and writable, and the memory's own
    /// (a private mapping of the file or a copy of it). Every encrypted range of its
    /// 32-bit ARM slices is replaced by what the system decrypts it to, and that
    /// slice's cryptid by 0, which is how a slice nobody encrypted reads. One the
    /// system refuses is left as it was, and so is one it says nothing of for
    /// `patience` seconds. What has to be asked for in a copy of the file is copied to
    /// `copies`, a directory that is this process's alone and is made for it.
    @objc public init(file: Int32, bytes: UnsafeMutableRawPointer, size: Int, remap: Remap, patience: Int,
                      copies: String) {
        super.init()
        let whole = UnsafeMutableRawBufferPointer(start: bytes, count: size)
        let headers = FileBytes(data: Data(bytesNoCopy: bytes, count: size, deallocator: .none))
        for start in headers.sliceStarts {
            guard let range = EncryptedRange(ofSliceAt: start, in: headers) else { continue }
            do {
                try range.decrypt(whole, headers, file: file, remap: remap, patience: patience, copies: copies)
                slices += 1
            } catch {
                why = error.localizedDescription
            }
        }
    }
}

extension PurpleDecryption {
    /// The directory for the copies of the app of this identifier.
    @objc public static func copies(ofApp identifier: String) -> String { copiesDirectory(ofApp: identifier) }
}

private struct Refusal: LocalizedError {
    let errorDescription: String?
    init(_ why: String) { errorDescription = why }
}

extension FileBytes {
    fileprivate var sliceStarts: [UInt64] {
        sliceCount == nil ? [0] : sliceIndices.compactMap { slice($0)?.offset }
    }
}

/// The encrypted code of a slice, by its place in the file.
private struct EncryptedRange {
    private let slice, start, size: Int
    /// Where the slice says that it is encrypted.
    private let cryptid: Int
    private let header: mach_header

    /// The two kinds of encryption the call knows. An app's binary is of the first,
    /// which it takes only over a mapping that may be executed, and iOS makes no
    /// such mapping of a file whose signature it does not take for this process's.
    /// The second is what a compiled model is encrypted with; it asks for nothing
    /// but a mapping to read. Which of the two decides only that: the key is found
    /// by the file, and is the app's either way.
    static let toBeRead: UInt32 = 2

    init?(ofSliceAt slice: UInt64, in file: FileBytes) {
        guard let (header, at) = file.command(LC_ENCRYPTION_INFO, ofThe32BitSliceAt: slice),
              let info = file.value(encryption_info_command.self, at: at),
              info.cmdsize >= MemoryLayout<encryption_info_command>.size,
              file.part(at: at, count: UInt64(info.cmdsize)) != nil, info.cryptid != 0, info.cryptsize != 0,
              file.part(at: slice + UInt64(info.cryptoff), count: UInt64(info.cryptsize)) != nil else { return nil }
        self.header = header
        self.slice = Int(slice)
        start = Int(slice) + Int(info.cryptoff)
        size = Int(info.cryptsize)
        // The last of the command's numbers.
        cryptid = Int(at) + MemoryLayout<encryption_info_command>.size - MemoryLayout<UInt32>.size
    }

    func decrypt(_ whole: UnsafeMutableRawBufferPointer, _ headers: FileBytes, file: Int32,
                 remap: PurpleDecryption.Remap, patience: Int, copies: String) throws {
        // The range begins on a page of 4 KiB, which is a quarter of one of these:
        // mapped from the page it is in. What of the slice is before it in that
        // page comes out as noise, and is not read. What is before the slice is
        // another matter: asked for a page that begins there the system never
        // answers, nor for that file again until the one who asked has been ended.
        // A slice of a file of several begins on any page of 4 KiB when it was linked
        // before 2013, and is then asked for in a copy where it begins lower.
        let low = start & ~(Int(getpagesize()) - 1)
        let moved = low < slice ? try MovedSlice(of: file, headers, slice: slice, toHold: low, in: copies) : nil
        guard low >= slice || moved != nil else {
            throw Refusal("the slice at \(slice.hex) begins within the page its code begins in, at \(low.hex), "
                          + "and there is no room for its header before that")
        }
        let question = try Question(file: moved?.file ?? file, from: low, lead: start - low, size: size, cpu: header,
                                    remap: remap)
        // The answer is the question's memory, which goes with it, and what it is read
        // from is the copy's.
        try withExtendedLifetime((question, moved)) {
            whole[start..<start + size].copyBytes(from: try question.answer(patience: patience))
        }
        whole.storeBytes(of: 0, toByteOffset: cryptid, as: UInt32.self)
    }
}

/// One range being asked for, on a thread of its own, because the system can
/// leave the question unanswered: a thread it does that to waits in the kernel
/// and is not to be had back. Everything the thread touches is here, so that it
/// can be left behind; whoever of the two is last lets go of it.
private final class Question: @unchecked Sendable {
    private let seen: UnsafeMutableRawBufferPointer
    private let plain: UnsafeMutableRawBufferPointer
    private let lead: Int
    private let cpu: mach_header
    private let remap: PurpleDecryption.Remap

    private let moved = NSCondition()
    // Under the lock: how much of `plain` is in, and whether that is all there will be.
    private var done = 0
    private var isOver = false
    private var why: String?

    init(file: Int32, from low: Int, lead: Int, size: Int, cpu: mach_header, remap: PurpleDecryption.Remap) throws {
        self.lead = lead
        self.cpu = cpu
        self.remap = remap
        seen = try .mapped(lead + size, PROT_READ, MAP_PRIVATE, file, low)
        do {
            plain = try .mapped(size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
        } catch {
            munmap(seen.baseAddress, seen.count)
            throw error
        }
    }

    deinit {
        munmap(seen.baseAddress, seen.count)
        munmap(plain.baseAddress, plain.count)
    }

    /// The range decrypted. Waits as long again for each piece that comes.
    func answer(patience: Int) throws -> UnsafeRawBufferPointer {
        let asked = Unmanaged.passRetained(self)
        var thread: pthread_t?
        let failure = pthread_create(&thread, nil, { asked in
            Unmanaged<Question>.fromOpaque(asked).takeRetainedValue().ask()
            return nil
        }, asked.toOpaque())
        guard failure == 0, let thread else {
            asked.release()
            throw Refusal("it could not be asked for: \(String(cString: strerror(failure)))")
        }
        pthread_detach(thread)
        moved.lock()
        defer { moved.unlock() }
        while !isOver {
            let before = done, until = Date(timeIntervalSinceNow: TimeInterval(patience))
            while !isOver, done == before {
                if !moved.wait(until: until), !isOver, done == before {
                    throw Refusal("the system has not answered in \(patience) s")
                }
            }
        }
        if let why { throw Refusal(why) }
        return UnsafeRawBufferPointer(plain)
    }

    private func ask() {
        guard let from = seen.baseAddress, let to = plain.baseAddress else { return }
        if remap(from, UInt(seen.count), EncryptedRange.toBeRead, UInt32(bitPattern: cpu.cputype),
                 UInt32(bitPattern: cpu.cpusubtype)) != 0 {
            return tell(over: "the system does not decrypt it: \(String(cString: strerror(errno)))")
        }
        // Copied by the kernel, which answers for a page it cannot decrypt; a load
        // of our own would end the process at it.
        for start in stride(from: 0, to: plain.count, by: 0x100000) {
            let piece = min(0x100000, plain.count - start)
            var got: vm_size_t = 0
            let answer = vm_read_overwrite(mach_task_self_, vm_address_t(bitPattern: from + lead + start), vm_size_t(piece),
                                           vm_address_t(bitPattern: to + start), &got)
            guard answer == KERN_SUCCESS, got == piece else {
                let why = String(cString: mach_error_string(answer))
                return tell(over: "\(start.hex) bytes in, it could not be decrypted: \(why)")
            }
            moved.lock()
            done = start + piece
            isOver = done == plain.count
            moved.signal()
            moved.unlock()
        }
    }

    private func tell(over why: String) {
        moved.lock()
        self.why = why
        isOver = true
        moved.signal()
        moved.unlock()
    }
}

extension UnsafeMutableRawBufferPointer {
    fileprivate static func mapped(_ size: Int, _ protection: Int32, _ flags: Int32, _ file: Int32,
                                   _ offset: Int) throws -> Self {
        guard let at = mmap(nil, size, protection, flags, file, off_t(offset)), at != MAP_FAILED else {
            throw Refusal("it could not be asked for: \(String(cString: strerror(errno)))")
        }
        return Self(start: at, count: size)
    }
}

extension Int {
    /// As C's %#zx has it.
    fileprivate var hex: String { self == 0 ? "0" : "0x" + String(self, radix: 16) }
}
