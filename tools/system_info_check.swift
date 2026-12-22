// What the launcher's system information readout says, run: ios32/SystemInfo.swift
// as the app compiles it, with this file for a main.
//
//     system_info_check       every case, a line each: its name and what was answered
//
// tests/checks/launcher.py holds the lines to the ones written there. What
// is drawn on the glass is these rows -- GuestChromeOverlay asks
// SystemInfoText.rows and draws a row to a line, a field's name and number
// apart upright and as one string turned -- so the formats and the two
// layouts are held here by running them, and the sampling around them by the
// same check reading GuestChrome.swift.
import Foundation

@main
enum SystemInfoCheck {
    static func say(_ name: String, _ value: Any?) {
        let said: String
        switch value {
        case let text as String: said = String(reflecting: text)
        case let value?: said = "\(value)"
        case nil: said = "nil"
        }
        print(name.padding(toLength: 32, withPad: " ", startingAt: 0) + said)
    }

    static func main() {
        // ---- the words
        let usual = SystemInfoSample(fps: 60, cpu: 50, gpu: 50)
        say("line", SystemInfoText.text(usual, .line))
        say("stack", SystemInfoText.text(usual, .stack))
        say("rows, line", SystemInfoText.rows(usual, .line).map { $0.map(\.text) })
        say("rows, stack", SystemInfoText.rows(usual, .stack).map { $0.map(\.text) })
        // Each field's two halves, which upright are drawn apart: the name at
        // the field's leading end and the number at its trailing one.
        say("halves", SystemInfoText.fields(SystemInfoSample(fps: 209, cpu: 22, gpu: 3))
                .map { [$0.label, $0.value] })
        say("halves, nothing", SystemInfoText.fields(SystemInfoSample(fps: nil, cpu: 7, gpu: nil))
                .map { [$0.label, $0.value] })
        // Several busy threads, a screen at 120 and a GPU that never rests.
        say("busy", SystemInfoText.text(SystemInfoSample(fps: 120, cpu: 180, gpu: 100), .line))
        say("idle", SystemInfoText.text(SystemInfoSample(fps: 0, cpu: 0, gpu: 0), .line))
        // The framework's OpenGL ES: nothing says what the GPU spent, and the
        // readout has no GPU line at all -- in either layout, and whatever
        // number the sample happens to carry.
        let gl = SystemInfoSample(fps: 30, cpu: 95, gpu: nil, gpuShown: false)
        say("OpenGL ES, line", SystemInfoText.text(gl, .line))
        say("OpenGL ES, stack", SystemInfoText.text(gl, .stack))
        say("OpenGL ES, rows", SystemInfoText.rows(gl, .stack).map { $0.map(\.text) })
        say("OpenGL ES, a number given", SystemInfoText.text(SystemInfoSample(fps: 30, cpu: 95, gpu: 40,
                                                                              gpuShown: false), .line))
        say("fields, Metal and OpenGL ES", [SystemInfoText.fieldCount(gpuShown: true),
                                            SystemInfoText.fieldCount(gpuShown: false)])
        // Metal with no number yet: the line is there, and says so.
        say("Metal, no number", SystemInfoText.text(SystemInfoSample(fps: 30, cpu: 95, gpu: nil), .line))
        // A guest that presents nothing: no frame rate, and the rest as real.
        say("no frames", SystemInfoText.text(SystemInfoSample(fps: nil, cpu: 12, gpu: 0), .line))
        say("nothing", SystemInfoText.text(SystemInfoSample(fps: nil, cpu: nil, gpu: nil), .stack))

        // ---- the arithmetic
        say("30 frames in half a second", SystemInfoMath.rate(30, over: 0.5))
        say("31 frames in 0.52 s", SystemInfoMath.rate(31, over: 0.52))
        say("no frames in a window", SystemInfoMath.rate(0, over: 0.5))
        say("frames in no window", SystemInfoMath.rate(30, over: 0))
        // One core for the whole window is 100; two are 200.
        say("half a core", SystemInfoMath.percent(0.25, over: 0.5))
        say("one core", SystemInfoMath.percent(0.5, over: 0.5))
        say("1.8 cores", SystemInfoMath.percent(0.9, over: 0.5))
        say("six cores", SystemInfoMath.percent(3.0, over: 0.5))
        say("rounded down", SystemInfoMath.percent(0.00249, over: 0.5))
        say("rounded up", SystemInfoMath.percent(0.00251, over: 0.5))
        say("nothing used", SystemInfoMath.percent(0, over: 0.5))
        say("no window", SystemInfoMath.percent(0.25, over: 0))
        say("less than nothing", SystemInfoMath.percent(-0.1, over: 0.5))
        // The GPU's share has a most: an interval that ended in this window
        // may have begun in the last.
        say("GPU, 40%", SystemInfoMath.percent(0.2, over: 0.5, limit: 100))
        say("GPU, over the window", SystemInfoMath.percent(0.51, over: 0.5, limit: 100))

        // ---- the processor's time
        //
        // A thread works until the process's own count has gone up by a
        // twentieth of a second, and ends. What it used is still in the count
        // afterwards -- which is the half task_info's basic answer has alone,
        // and the reason this asks getrusage -- and the count never goes back.
        let before = SystemInfoMath.processorSeconds()
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            var spin: UInt64 = 0
            while SystemInfoMath.processorSeconds() - before < 0.05 { spin &+= 1 }
            done.signal()
        }
        thread.start()
        done.wait()
        while !thread.isFinished { usleep(1000) }
        usleep(20_000)
        let after = SystemInfoMath.processorSeconds()
        say("a thread that ended is counted", after - before >= 0.05)
        say("...and the count goes on", SystemInfoMath.processorSeconds() >= after)
    }
}
