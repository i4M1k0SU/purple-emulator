import Foundation

/// What the readout over a running guest says: three numbers, and the words
/// they are said in.
///
/// Everything here computes and nothing here draws or asks the runtime, so
/// that the formats, the two layouts and the arithmetic are held by running
/// them (tools/system_info_check.swift, built by `make`): this file is
/// compiled into that check as it is compiled into the app. The sampling is
/// SystemInfoReadout's and the drawing GuestChromeOverlay's, both in
/// GuestChrome.swift.

/// One window's three numbers, each nil where there is no number to give.
///
/// - `fps`: the pictures the guest finished in a second. Nil for a guest that
///   has presented none at all -- one whose drawing is all UIKit -- because
///   zero is a claim and "no frames have gone by" is not.
/// - `cpu`: the processor time this process used over the time that went by,
///   in percent with one core as 100, as Xcode's gauge has it: two busy
///   threads are 200.
/// - `gpu`: the share of the time that went by in which the GPU was executing
///   a command buffer this process committed, in percent.
/// - `gpuShown`: whether there is a GPU line at all. Not where the guest is
///   drawn by the framework's OpenGL ES, whose time on the GPU nothing an app
///   may ask can say: the readout is then FPS and CPU, and says nothing of
///   the GPU rather than a "--" that would stand there for the whole session.
struct SystemInfoSample: Equatable {
    var fps: Int?
    var cpu: Int?
    var gpu: Int?
    var gpuShown = true
}

/// Which way round the readout is written, which is which way round the
/// display is: one line where the strip lies across the top of an upright
/// screen, and three where it runs down the trailing edge of a turned one.
enum SystemInfoLayout: Equatable {
    case line
    case stack
}

/// One of the three: what it is, `FPS:`, and how much, `60`.
///
/// Two halves rather than one string because upright they are not drawn as
/// one: each field of the line has a width of its own, and the number is put
/// against the field's trailing end, so that the last field ends where the
/// readout does -- written from the leading edge, `GPU: 3%` left the width of
/// two digits blank between itself and the end of the pill, which read as a
/// space at the end of the line. Turned they are one string again, a line
/// each, and the stack is as it was.
struct SystemInfoField: Equatable {
    let label: String
    let value: String

    /// The field as it is read: `FPS: 60`.
    var text: String { label + " " + value }
}

enum SystemInfoText {
    /// What stands where a number would, when there is none.
    static let nothing = "--"

    /// The fields, in the order they are read: `FPS: 60`, `CPU: 50%`,
    /// `GPU: 50%` -- and the first two alone where there is no GPU line. Whole
    /// numbers, because the tenths of any of these change faster than they
    /// can be read.
    static func fields(_ sample: SystemInfoSample) -> [SystemInfoField] {
        let fps = SystemInfoField(label: "FPS:", value: sample.fps.map { String($0) } ?? nothing)
        let cpu = SystemInfoField(label: "CPU:", value: sample.cpu.map { "\($0)%" } ?? nothing)
        guard sample.gpuShown else { return [fps, cpu] }
        return [fps, cpu, SystemInfoField(label: "GPU:", value: sample.gpu.map { "\($0)%" } ?? nothing)]
    }

    /// How many fields the readout has, for the room it is given: three, or
    /// two with no GPU line.
    static func fieldCount(gpuShown: Bool) -> Int {
        gpuShown ? 3 : 2
    }

    /// The fields as they are laid out: one row of them all, or a row each.
    /// This is what the overlay draws, row by row and field by field.
    static func rows(_ sample: SystemInfoSample, _ layout: SystemInfoLayout) -> [[SystemInfoField]] {
        let all = fields(sample)
        switch layout {
        case .line: return [all]
        case .stack: return all.map { [$0] }
        }
    }

    /// The same rows as one string, a space between the fields of a row and a
    /// line break between rows: `FPS: 60 CPU: 50% GPU: 50%` upright, and the
    /// three under one another turned.
    static func text(_ sample: SystemInfoSample, _ layout: SystemInfoLayout) -> String {
        rows(sample, layout).map { $0.map(\.text).joined(separator: " ") }.joined(separator: "\n")
    }
}

enum SystemInfoMath {
    /// A count over a window as a whole number a second, or nil where the
    /// window is no window.
    static func rate(_ count: UInt64, over window: Double) -> Int? {
        guard window > 0 else { return nil }
        return Int((Double(count) / window).rounded())
    }

    /// Seconds of work over the seconds that went by, in percent: one busy
    /// core for the whole window is 100, and `limit`, where there is one, is
    /// the most that can be said. The processor has none -- every core this
    /// process kept busy is another hundred -- and the GPU's is 100, since an
    /// interval that ended in this window may have begun in the last.
    static func percent(_ busy: Double, over window: Double, limit: Int? = nil) -> Int? {
        guard window > 0, busy >= 0 else { return nil }
        let value = Int((busy / window * 100).rounded())
        if let limit, value > limit { return limit }
        return value
    }

    /// The processor time this process has used since it started, in seconds:
    /// user and system, of every thread it has had.
    ///
    /// getrusage rather than task_info. What a guest's threads used has to
    /// stay counted when they end -- an app of this era starts and ends them
    /// all the time -- and task_info answers that in two halves that have to
    /// be asked for separately and added: TASK_BASIC_INFO's times are the
    /// threads that have ended and TASK_THREAD_TIMES_INFO's the ones that are
    /// alive. getrusage(RUSAGE_SELF) is the kernel adding the same two, in one
    /// call that is POSIX's rather than Mach's.
    static func processorSeconds() -> Double {
        var used = rusage()
        guard getrusage(RUSAGE_SELF, &used) == 0 else { return 0 }
        func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1_000_000 }
        return seconds(used.ru_utime) + seconds(used.ru_stime)
    }
}
