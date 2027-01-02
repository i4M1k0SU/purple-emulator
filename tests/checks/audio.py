"""The audio bridges: audio units, queues, files, OpenAL."""

from __future__ import annotations

import os
import re
import subprocess

from tests.harness import M32RUN, PRIMARY_IMAGE, ROOT, check, launcher_model, launcher_view, read_source
from tests.harness import tier  # noqa: E402


@tier("anywhere")
def check_audio_queue_calls_that_wait_leave_the_bridge() -> None:
    """AudioQueueStart and the calls that wait on the guest's callback leave the bridge.

    A starting queue asks the guest's callback for its first buffers on
    CoreAudio's thread before AudioQueueStart returns, and that thread has to
    enter the bridge. A guest that starts its music from an alert's callback
    would deadlock there.
    """
    print("\naudio queue calls that wait leave the bridge")
    src = read_source("core/src/bridge/audio_bridge.mm")
    def scoped(call: str) -> bool:
        i = src.index(call)
        block = src[src.rindex("{", 0, i):i]
        return "LentGuestTurn out(objc);" in block
    check("Start, Stop, Pause/Flush/Reset, Prime and Dispose lend the section and the turn",
          [scoped(c) for c in ("st = AudioQueueStart(q, at);",
                               "st = AudioQueueStop(gq->host, now);",
                               "st = sym == \"_AudioQueuePause\"   ? AudioQueuePause(q)",
                               "st = AudioQueuePrime(q, frames, &prepared);",
                               "st = AudioQueueDispose(dying, now);")],
          [True] * 5)


@tier("anywhere")
def check_the_audio_buffer_is_offered_from_ten_to_a_hundred_and_fifty() -> None:
    """音声バッファ is chosen from 10 to 150 ms, and 10 reaches the queue.

    The launcher offered 50 to 200 and the emulator clamped below 30, so a
    shorter depth than 30 could not have been chosen even if it were offered.
    """
    print("\nthe audio buffer is offered from 10 to 150 ms")
    import re
    model = launcher_model()
    depth = model[model.index("enum AudioDepth {"):]
    depth = depth[:depth.index("\n}\n")]
    nums = {k: int(v) for k, v in re.findall(r"static let (\w+) = (\d+)", depth)}
    check("the launcher offers 10 to 150 in steps of 10, the standard 100 among them",
          (nums.get("minimum"), nums.get("maximum"), nums.get("step"), nums.get("standard")),
          (10, 150, 10, 100))
    check("...both ends and the standard on a step",
          all(nums[k] % nums["step"] == 0 for k in ("minimum", "maximum", "standard")), True)
    view = launcher_view()
    check("...and the slider runs over that range",
          "in: Double(AudioDepth.minimum)...Double(AudioDepth.maximum)," in view, True)
    bridge = read_source("core/src/bridge/audio_bridge.mm")
    clamp = bridge[bridge.index("long clampQueueMs(long ms) {"):]
    clamp = clamp[:clamp.index("\n}\n")]
    check("the emulator takes 10 rather than holding it to 30",
          ("if (ms < 10) ms = 10;" in clamp, "if (ms < 30)" in clamp,
           "if (ms > 1000) ms = 1000;" in clamp),
          (True, False, True))
    # A depth shorter than a slice is still served: the fill is at least a
    # pull and a slice whatever the target, and the ring at least eight slices.
    pump = read_source("core/src/bridge/audio_bridge/pump.mm")
    check("...and a depth below one slice still fills a pull and a slice",
          ("const size_t fill_bytes = std::max(rated_bytes, pull_bytes + slice_bytes);" in pump,
           "std::max<size_t>(target_bytes * 5 / 2, slice_bytes * 8)" in pump),
          (True, True))


@tier("anywhere")
def check_a_recording_category_plays_until_the_guest_records() -> None:
    """A category that records is played as Playback until the guest records.

    The category alone makes the simulator move its output to a device with an
    input when an output unit starts, and that move stalled: AURemoteIO waited
    nine seconds and aborted the launcher, in games that only ever played.
    """
    print("\na recording category plays until the guest records")
    units = read_source("core/src/bridge/audio_bridge/call_services_units.mm")
    cat = units[units.index("if (id == kProp_AudioCategory && size >= 4 && data) {"):]
    cat = cat[:cat.index("ret(e ? static_cast<uint32_t>([e code]) : noErr);")]
    check("PlayAndRecord and Record are Playback while nothing records",
          ("mapped = records_ ? AVAudioSessionCategoryPlayAndRecord\n"
           "                                      : AVAudioSessionCategoryPlayback;" in cat,
           "mapped = records_ ? AVAudioSessionCategoryRecord\n"
           "                                      : AVAudioSessionCategoryPlayback;" in cat,
           "case kCat_PlayAndRecord: mapped = AVAudioSessionCategoryPlayAndRecord; break;" in cat),
          (True, True, False))
    check("...and to the speaker once something does",
          "withOptions:AVAudioSessionCategoryOptionDefaultToSpeaker" in cat, True)
    queues = read_source("core/src/bridge/audio_bridge/call_queues_extfile.mm")
    newin = queues[queues.index('if (sym == "_AudioQueueNewInput") {'):]
    newin = newin[:newin.index("return AudioQueueNewInput(")]
    check("an input queue is what says the guest records, before it sets the category",
          0 <= newin.find("records_ = true;") < newin.find("setCategory:AVAudioSessionCategoryPlayAndRecord"),
          True)
    header = read_source("core/include/ios32/audio_bridge.h")
    check("...per session, starting from not recording",
          "bool records_ = false;" in header, True)


@tier("anywhere")
def check_audio_holdback_floor() -> None:
    """What has to be left in the ring after a hold is a pull, not a slice.

    When a guest hands back an empty slice mid-song it means "not ready yet",
    and pushing it puts a hole in front of audio the ring is already holding.
    So the slice is held and asked for again -- but only while the ring has
    enough left that the hold cannot starve the speaker. The bound's own
    words are "the ring must hold more than one CoreAudio callback's worth,
    so that what is left over is longer than any single pull".

    It was written as two of the guest's slices. A slice is 1024 frames and a
    pull on this device is 235 to 552 -- the callback logs it -- so the test
    asked for 46 ms where its reason needed 13, and every dropout measured was
    a ring holding 27 to 29 ms: more than the callback could ever want, less
    than the test demanded, so the slice went in as silence and the listener
    heard it.

    Now it is two pulls, of whatever size CoreAudio has actually asked for,
    bounded below by a slice and above by half the target so that neither a
    small device nor a large callback turns the hold-back off.
    """
    src = read_source("core/src/bridge/audio_bridge.mm")
    check("the callback records the size it was asked for",
          "std::atomic<uint32_t> pull_frames{0};" in src, True)
    check("the floor is two of those",
          "2 * pull * frame_bytes" in src, True)
    check("...never less than a slice", "floor_bytes < slice_bytes" in src, True)
    check("...and never more than half the fill",
          "floor_bytes > fill_bytes / 2" in src, True)
    check("the old slice-shaped floor is gone",
          "ready < 2 * slice_bytes" in src, False)
    # The arithmetic, on the numbers the device actually reported -- a
    # 552-frame pull, a 1024-frame slice, four bytes a frame and the 50 ms
    # default at 44.1 kHz -- puts the floor at max(2 * 552, 1024) frames, held
    # under half of 2,205: 25 ms rather than 46. The dropouts that were
    # measured, rings of 27 and 29 ms, are each a hold now.



def _fmod_ring(pumps: int, slices_per_pump: int, settle: bool) -> tuple[int, int]:
    """FMOD's CoreAudio output ring, as a Unity dance game's own instructions
    run it.

    The render callback (0x17978f8) copies the frames it is asked for out of
    the ring at the read position, moves the read position on by as many,
    modulo the ring, and posts the mixer thread's semaphore. The mixer thread
    (0x17b2df0) waits on that semaphore and, each time it is woken, runs
    0x1797e34: it takes the frames from its write position up to the read
    position as the room it has -- `read - write` when read is ahead, and
    `read - write + size` otherwise, so that where the two meet the room is
    the whole ring -- and mixes a block at a time into it.

    Returns the frames mixed and the frames heard after `pumps` pumps of
    `slices_per_pump` slices each. Without `settle` the mixer runs only after
    the pump is over, as it does while the pump holds the bridge's section;
    with it, each slice is asked for once the mixer has answered the last.
    """
    size, block, slice_frames = 4 * 1024, 1024, 1024
    read = write = mixed = heard = pending = 0

    def wake() -> None:
        nonlocal write, mixed
        room = read - write if read > write else read - write + size
        while room >= block:
            write = (write + block) % size
            mixed += block
            room -= block

    for _ in range(pumps):
        for _ in range(slices_per_pump):
            read = (read + slice_frames) % size
            heard += slice_frames
            pending += 1
            if settle:
                while pending:
                    wake()
                    pending -= 1
        while pending:
            wake()
            pending -= 1
    return mixed, heard


def _fmod_real_time(fps: float, answer_ms: float | None, wait: bool, settle: bool = True,
                    share_ms: float | None = None, seconds: float = 60.0) -> dict[str, float]:
    """The same ring against a clock: one pump a frame, as on the phone under
    the interpreter, and CoreAudio draining the pump's own ring meanwhile.

    The main thread runs a frame of `1000 / fps` ms and pumps at its end;
    the pump asks slices while its ring is below the 100 ms the setting
    asks for (32 at most below half, 4 above). FMOD's mixer answers a post
    `answer_ms` after it can run -- between pumps, or inside one while the
    pump waits with the turn lent (`wait`); `None` is a mixer that never
    answers. The settle asks a slice once the last one's post has been
    answered, or a slice's length after it; with `wait` the pump waits for
    the answer, at most to that length and to `share_ms` a pump (a slice's
    length by default, as ObjCBridge::renderSettleWaitSeconds), and a wait
    that runs out with the whole share, or a whole slice, holds waiting off
    for a quarter of a second, doubling to four (RenderSettle::hold_until).
    A wait lengthens the frame by what it waits.

    Returns the audio asked for as a fraction of real time, the frames
    mixed over the frames heard (1.0 when no ring is skipped; None for a
    mixer that never answers), the milliseconds the speaker went short,
    and the main thread's wait in ms a frame.
    """
    rate, slice_frames, size, block = 44100.0, 1024, 4 * 1024, 1024
    slice_ms = slice_frames / rate * 1000
    share_ms = slice_ms if share_ms is None else share_ms
    fill = rate * 0.100
    frame_ms = 1000.0 / fps
    read = write = mixed = asked = pending = frames = 0
    t = ring = short = waited = 0.0
    last, hold_until, hold, answer = -1e9, -1e9, 0.0, 0.0

    def wake() -> None:
        nonlocal write, mixed
        room = read - write if read > write else read - write + size
        while room >= block:
            write = (write + block) % size
            mixed += block
            room -= block

    def drain(ms: float) -> None:
        nonlocal ring, short
        need = ms * rate / 1000
        take = min(ring, need)
        ring -= take
        short += need - take

    while t < seconds * 1000:
        drain(frame_ms)
        t += frame_ms
        frames += 1
        if answer_ms is not None:
            while pending:
                wake()
                pending -= 1
        until = None
        for _ in range(32 if ring < fill / 2 else 4):
            if ring >= fill:
                break
            if pending and settle:
                a = 1e9 if answer_ms is None else answer_ms
                if wait and t >= hold_until:
                    first = until is None
                    deadline = min(last + slice_ms, t + share_ms if first else until)
                    if first and deadline > t:
                        until = t + share_ms
                    if deadline > t and (first or deadline - t >= answer):
                        if t + a <= deadline:
                            drain(a)
                            t += a
                            waited += a
                            answer = a if answer == 0 else 0.75 * answer + 0.25 * a
                            hold = 0.0
                            while pending:
                                wake()
                                pending -= 1
                        else:
                            d = deadline - t
                            drain(d)
                            t += d
                            waited += d
                            if first or t - last >= slice_ms:
                                hold = min(hold * 2, 4000.0) if hold else 250.0
                                hold_until = t + hold
                if pending:
                    if t - last < slice_ms:
                        break
                    if answer_ms is None:
                        pending = 0
            read = (read + slice_frames) % size
            asked += slice_frames
            ring += slice_frames
            pending += 1
            last = t
    return {"real_time": asked / (t * rate / 1000),
            "mixed_over_heard": None if answer_ms is None else mixed / asked,
            "short_ms": short / rate * 1000,
            "wait_ms_a_frame": waited / frames}


@tier("local")
def check_a_render_callback_is_asked_again_once_what_it_woke_has_answered() -> None:
    """A render callback is not asked for a slice while a thread it woke is still running.

    A Unity dance game's songs ran ahead under the interpreter: the song from
    STEADY to the scene's end took 75 s on the phone against 103 s under the
    JIT, the music in it 68 s against 95, the pitch right, and the dance,
    which reads the song's position, ran ahead with it. The game's clock is
    mach_absolute_time and is right; the song was skipping.

    Its music goes through FMOD's CoreAudio output, whose render callback
    reads a ring and posts the mixer thread that refills it. CoreAudio asks
    once an I/O period, and the mixer runs in between. The audio pump asks as
    fast as its own ring wants -- two slices back to back after a slow frame,
    up to thirty-two -- holding the bridge's section from one to the next, so
    the mixer seldom runs between them: it reads both reads in its first pass
    and its second wake finds the ring's two
    positions met, which FMOD takes for an empty ring: it mixes a whole ring
    over audio nobody has heard. At thirty frames a second most pumps ask for
    two; at sixty, under the JIT, one.

    So the pump notes which threads a slice's semaphore posts woke and asks
    for the next once they have taken the post and stopped again, or once a
    slice's length has gone by. It first left the pump to wait, and on the
    phone the next pump was the next frame's -- the main context held
    thirteen guest mutexes all song long, and every offer mid-frame was
    refused -- so it asked one slice a frame and the song ran at 71 % of its
    speed with 1,627 underruns. Now it waits in the pump, with the turn lent,
    bounded by the slice's length and a share of the pump.
    **m32run --renderwakes** posts a parked waiter from inside a watch: one
    thread is noted, it has not answered while the section is held, it has
    once it has run, and a post with no watch open notes nothing; and it runs
    the pump's own step against a waiter that answers (a second slice in the
    same pump, after the answer) and one that never does (the wait ends at
    its deadline and holds waiting off).
    """
    print("\na render callback is asked again once what it woke has answered")
    # The arithmetic first: the ring as FMOD's instructions run it.
    one = _fmod_ring(300, 1, settle=False)
    two = _fmod_ring(300, 2, settle=False)
    settled = _fmod_ring(300, 2, settle=True)
    check("one slice a pump: FMOD mixes what is heard",
          one[0] == one[1], True)
    check("two slices a pump, asked back to back: it mixes three times what is heard",
          two[0] / two[1], 3.0)
    check("two slices a pump, each asked once the mixer has answered: what is heard",
          settled[0] == settled[1], True)
    # And against a clock: one pump a frame at the phone's thirty.
    left = _fmod_real_time(30, 5.0, wait=False)
    waited = _fmod_real_time(30, 5.0, wait=True)
    check("one pump a frame at 30 fps, leaving the pump to wait: 70 % of real time, and short",
          (round(left["real_time"], 2), left["short_ms"] > 10000), (0.7, True))
    check("...waiting in the pump for a 5 ms answer: real time, every ring heard, "
          "under 3 ms a frame",
          (round(waited["real_time"], 2), round(waited["mixed_over_heard"], 2),
           waited["short_ms"] < 50, waited["wait_ms_a_frame"] < 3.0),
          (1.0, 1.0, True, True))
    check("...real time with answers of 3, 6 and 12 ms on the default share",
          [round(_fmod_real_time(30, a, wait=True)["real_time"], 2) for a in (3.0, 6.0, 12.0)],
          [1.0, 1.0, 1.0])
    never = _fmod_real_time(30, None, wait=True)
    check("...a mixer that never answers: what leaving gave, at under half a ms a frame",
          (round(never["real_time"], 2), never["wait_ms_a_frame"] < 0.5), (0.7, True))
    check("asked back to back (IOS32_RENDER_SETTLE=0): real time by mixing twice what is heard",
          (round(_fmod_real_time(30, 5.0, wait=False, settle=False)["real_time"], 2),
           _fmod_real_time(30, 5.0, wait=False, settle=False)["mixed_over_heard"] > 2.0),
          (1.0, True))
    check("at 60 fps, as under the JIT, one slice a pump already keeps real time",
          round(_fmod_real_time(60, 5.0, wait=False)["real_time"], 2), 1.0)

    pump = read_source("core/src/bridge/audio_bridge.mm")
    i = pump.index("void AudioBridge::pumpChannel(")
    body = pump[i:pump.index("\n}\n", i)]
    check("the pump takes the settle's step before the slice is set up, and leaves or stops on it",
          (0 <= body.find("objc.settleBeforeSlice(")
           < body.find("memory.write<uint32_t>(ch.abl + 0, 1);"),
           "if (step == ObjCBridge::SettleStep::Leave) break;" in body,
           "if (step == ObjCBridge::SettleStep::Stop) return;" in body,
           "if (!ch.fn) return;" in body[body.find("objc.settleBeforeSlice("):]),
          (True, True, True, True))
    check("...and watches what this slice's callback and notifies wake",
          (0 <= body.find("std::optional<WakeWatch> watch(std::in_place, &ch.settle.woke);")
           < body.find("notify(kPreRender);")
           < body.find("objc.callGuestPointer(ch.fn,")
           < body.find("notify(kPostRender);")
           < body.find("watch.reset();")),
          True)
    check("...with a fresh share of waiting for every pump",
          "settle_until_ = 0.0;" in pump[pump.index("void AudioBridge::pumpRender("):], True)
    threads = read_source("core/src/bridge/objc_bridge/progress_threads.mm")
    i = threads.index("ObjCBridge::SettleStep ObjCBridge::settleBeforeSlice(")
    step = threads[i:threads.index("\n}\n", i)]
    check("the step asks once answered, waits in the pump only before a slice's length, "
          "and leaves while a woken thread is still running",
          (0 <= step.find("bool answered = guestWakesAnswered(s.woke);")
           < step.find("if (on && !answered && !lapsed && now >= s.hold_until) {")
           < step.find("std::min(s.asked_at + slice_seconds, end)")
           < step.find("awaitGuestWakes(s.woke, until)")
           < step.find("if (!on || answered) {")
           < step.find("if (!lapsed) {")
           < step.find("return SettleStep::Leave;")),
          True)
    i = threads.index("ObjCBridge::WakeWait ObjCBridge::awaitGuestWakes(")
    wait = threads[i:threads.index("\n}\n", i)]
    check("the wait lends the turn, looks under the section, and puts the interpreter back",
          (0 <= wait.find("if (!host_side) return WakeWait::Refused;")
           < wait.find("const LentTurn lent = lendGuestTurn();")
           < wait.find("answered = guestWakesAnswered(woke);")
           < wait.find("rt_cv_.wait_for(")
           < wait.find("regainGuestTurn(lent);")
           < wait.find("current_ = was;")),
          True)
    posts = (read_source("core/src/bridge/objc_bridge/dispatch_semaphores_conditions.mm")
             + read_source("core/src/bridge/objc_bridge/dispatch_gcd.mm"))
    check("every semaphore post notes what it wakes before it posts",
          (posts.count("noteGuestWakes(port);\n            libc_.semaphorePost(port);"),
           posts.count("noteGuestWakes(sem);\n                libc_.semaphorePost(sem);"),
           len(re.findall(r"libc_\.semaphorePost\(", posts))),
          (2, 1, 3))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "what a render callback's post wakes"

    def probe(env_changes: dict[str, str]) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_RENDER_SETTLE", None)
        env.pop("IOS32_RENDER_SETTLE_WAIT", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--renderwakes"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --renderwakes failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find(title):]
        return dict(re.findall(r"^  (\S.{0,39}?)\s\s+(\S.*)$", out, re.M))

    on = probe({})
    off = probe({"IOS32_RENDER_SETTLE": "0"})
    short = probe({"IOS32_RENDER_SETTLE_WAIT": "5"})
    check("a waiter parked, and the watched post noted it and nothing for the lone semaphore",
          (on.get("the waiter parked"), on.get("threads the watched posts woke")),
          ("yes", "1"))
    check("...not answered while the section is held, answered once it has run and ended",
          (on.get("answered before the waiter could run"),
           on.get("the waiter took its post and ended"),
           on.get("answered after it had")),
          ("no", "yes", "yes"))
    check("...and a post with no watch open notes nothing",
          (on.get("a post with no watch open added"), on.get("...and its waiter ended")),
          ("0", "yes"))
    check("the pump waits for the answer, and with IOS32_RENDER_SETTLE=0 it does not",
          (on.get("the pump waits for the answer"), off.get("the pump waits for the answer")),
          ("yes", "no"))
    check("a waiter that answers: the pump asks a second slice in the same pump, after the answer",
          (on.get("slices asked, the waiter answering"),
           on.get("...the second after the answer")),
          ("2", "yes"))
    check("...and with IOS32_RENDER_SETTLE=0 it asks the second at once",
          (off.get("slices asked, the waiter answering"),
           off.get("...the second after the answer")),
          ("2", "no"))
    try:
        median_us = float(on.get("the wait for an answer, median us", "nan"))
        look_ns = float(on.get("a look once answered, ns", "nan"))
        lapse_ms = float(on.get("...the pump waited for it, ms", "nan"))
        share_ms = float(short.get("...the pump waited for it, ms", "nan"))
        slice_ms = float(on.get("a slice's length, ms", "nan"))
    except ValueError:
        median_us = look_ns = lapse_ms = share_ms = slice_ms = float("nan")
    print(f"    (the wait for an answer on this Mac: median {median_us:.0f} us, "
          f"worst {on.get('the wait for an answer, worst us')} us; "
          f"a look once answered {look_ns:.0f} ns)")
    check("...the wait itself costs the pumping thread under a millisecond, the look under 2 us",
          (median_us < 1000.0, look_ns < 2000.0), (True, True))
    check("a waiter that never answers: the wait ends at a slice's length and the slice is asked",
          (on.get("slices asked, the waiter not answering"), on.get("a slice's length, ms"),
           slice_ms - 0.05 <= lapse_ms < slice_ms + 10.0),
          ("2", "23.2", True))
    check("...or at the pump's share (IOS32_RENDER_SETTLE_WAIT=5), and the pump leaves",
          (short.get("slices asked, the waiter not answering"),
           short.get("the pump's share of waiting, ms"), 4.95 <= share_ms < 15.0),
          ("1", "5.0", True))
    check("...and either way the waiting is held off, and the next pump does not wait",
          (on.get("...holding waiting off for, ms"),
           on.get("...and the next pump waited for it, ms"),
           short.get("...and the next pump waited for it, ms")),
          ("250", "0.0", "0.0"))
    check("...the sleeper ended once it was posted",
          on.get("...the sleeper ended once posted"), "yes")


@tier("anywhere")
def check_an_input_pulled_faster_than_real_time_is_filled_deeper() -> None:
    """A mixer input at a playback rate above one is filled a whole pull deep.

    An engine can play a sound at a pitch by setting its 3D mixer input's
    k3DMixerParam_PlaybackRate. At 3.8 CoreAudio pulled 3,891 frames a render
    from a ring filled to the 2,205 a 50 ms setting asks for. The rest was
    silence, and that one sound came out a fraction as loud as the others.
    """
    print("\nan input pulled faster than real time is filled deeper")
    src = read_source("core/src/bridge/audio_bridge.mm")
    check("the fill is the target times the input's rate, or the largest pull plus a slice",
          ("const size_t fill_bytes = std::max(rated_bytes, pull_bytes + slice_bytes);" in src,
           "static_cast<double>(target_bytes) * rate" in src,
           "if (ch.q.ready() >= fill_bytes) break;" in src,
           "const size_t low_mark = fill_bytes / 2;" in src),
          (True, True, True, True))
    # The rate is known when the guest sets it, before the first pull: a sound
    # at 3.8 is over in three or four pulls, and the first was the silent one.
    check("...and the rate is a 3D mixer input's k3DMixerParam_PlaybackRate, kept on its channel",
          ("id != 4 /* k3DMixerParam_PlaybackRate */" in src,
           "desc.componentSubType == kAudioUnitSubType_SpatialMixer" in src,
           "channelFor(unit, elem)->playback_rate.store(" in src,
           "std::atomic<float> playback_rate{1.0f};" in src),
          (True, True, True, True))
    i = src.index("    void grow(size_t cap) {")
    grow = src[i:src.index("\n    }\n", i)]
    check("...and the ring grows, keeping what is ready, to hold it",
          ("ch.q.grow(fill_bytes * 5 / 2);" in src,
           "if (cap <= buf.size()) return;" in grow,
           "push(kept.data(), n);" in grow),
          (True, True, True))
    # The numbers from the phone -- 50 ms at 44.1 kHz, four bytes a frame, a
    # 1,024-frame slice, and a 1,024-frame output pulled at 3.8 -- make the
    # fill max(2,205, 3,891 + 1,024) = 4,915 frames, where the 2,205 of the
    # target alone left most of every pull silent.

@tier("anywhere")
def check_a_3d_mixer_rate_is_held_to_its_range() -> None:
    """A 3D mixer input's playback rate is held to 0.5..2, the range it had.

    The era's embedded 3D mixer documents k3DMixerParam_PlaybackRate as 0.5
    to 2 and played a rate past it at its end; today's spatial mixer, which
    answers to the same '3dem', plays it as asked. CocosDenshion turns
    playEffect:pitch: straight into this parameter, so a sound written at a
    pitch of 3.8 played at nearly twice the speed it had on a phone -- a
    quarter of its length, two octaves up, heard as the sound being quiet --
    and the rest, at a pitch of one, were as they were.
    """
    print("\na 3D mixer rate is held to its range")
    src = read_source("core/src/bridge/audio_bridge.mm")
    i = src.index('if (sym == "_AudioUnitSetParameter") {')
    body = src[i:src.index("ret(static_cast<uint32_t>(st));", i)]
    check("the rate is held to 0.5..2 on a 3D mixer input, before it is set",
          ("if (playback_rate && !raw_rate && (value > 2.0f || value < 0.5f)) {" in body,
           "value = std::min(std::max(value, 0.5f), 2.0f);" in body,
           body.index("value = std::min(std::max(value, 0.5f), 2.0f);")
           < body.index("AudioUnitSetParameter(unit, id, scope, elem, value, offset)")),
          (True, True, True))
    check("...and only there: the unit's kind and the input scope decide it",
          ("id != 4 /* k3DMixerParam_PlaybackRate */ || scope != kAudioUnitScope_Input" in body,
           "desc.componentSubType == kAudioUnitSubType_SpatialMixer" in body),
          (True, True))
    check("...unless IOS32_ARATE_RAW asks for the rate as given, to compare",
          ('static const bool raw_rate = getenv("IOS32_ARATE_RAW") != nullptr;' in body,
           "if (playback_rate && !raw_rate && (value > 2.0f || value < 0.5f)) {" in body),
          (True, True))
    # Whether such an input ran short is a question about it alone, which the
    # session's totals cannot answer; the stats line says it per input.
    report = read_source("core/src/bridge/objc_bridge.mm")
    check("...and each input at another rate is reported on its own, with its gain and place",
          ("if (rate == 1.0f) continue;" in src,
           "AudioUnitGetParameter(unit, 3 /* Gain, dB */, kAudioUnitScope_Input, c->element, &gain);" in src,
           "for (const std::string& line : audio_.rateInputReport())" in report),
          (True, True, True))
    check("...and the channel keeps the rate the mixer was given, not the one asked",
          "if (st == noErr && playback_rate)\n            channelFor(unit, elem)->playback_rate.store(value"
          in body, True)

@tier("anywhere")
def check_a_mixer_input_has_a_channel_of_its_own() -> None:
    """A render channel is one input of one unit, not one unit.

    A multichannel mixer is a single AudioUnit with an input element per voice,
    and a guest that wants several sounds at once registers a render callback
    on each of them. Keyed by the unit alone, three registrations were one
    channel: each registration overwrote the last guest function, so two of the
    three voices were never asked to fill anything and one queue was handed to
    all three inputs.
    """
    print("\na mixer input has a channel of its own")
    src = read_source("core/src/bridge/audio_bridge.mm")
    hdr = read_source("core/include/ios32/audio_bridge.h")
    check("the channel is keyed by unit and element",
          "channelFor(void* unit, uint32_t element)" in src
          and "c->unit == unit && c->element == element" in hdr + src, True)
    check("...and every caller passes the element it is registering for",
          "channelFor(unit, input)" in src and "channelFor(unit, elem)" in src,
          True)
    # A render notify is the unit's, not an input's, so it has to reach all of
    # them -- the ones already made and the ones made later.
    check("...while a render notify still reaches the whole unit",
          "o->unit == chan->unit && o != chan" in src
          and "o->unit == unit && o->notify_fn" in src, True)


@tier("anywhere")
def check_a_planar_format_gets_a_buffer_per_channel() -> None:
    """A non-interleaved format is rendered into one buffer per channel.

    The iOS AudioUnit canonical format (8.24, flags 0xc2c) and float planar
    (0x29) are non-interleaved. A mixer handed one interleaved buffer for its
    two reads the second's mData out of whatever follows, and writes its right
    channel through zero.
    """
    print("\na planar format gets a buffer per channel")
    src = read_source("core/src/bridge/audio_bridge.mm")
    pump = src[src.index("void AudioBridge::pumpChannel(RenderChannel& ch,"):]
    pump = pump[:pump.index("\n}\n")]
    render = src[src.index("OSStatus queuedRender(void* refcon"):]
    render = render[:render.index("\n}\n")]
    check("the guest is given a buffer per channel, joined into frames for the ring",
          ("memory.write<uint32_t>(ch.abl + 0, ch.channels);" in pump,
           "memory.write<uint32_t>(ch.abl + 12 + 12 * c, ch.pcm + c * plane_bytes);" in pump,
           "n = joined_n;" in pump),
          (True, True, True))
    check("...and the host's buffers are each given their channel of the frames",
          ("if (ch->planar && data->mNumberBuffers > 1" in render,
           "chan->planar = (flags & kAudioFormatFlagIsNonInterleaved) != 0;" in src),
          (True, True))


@tier("local")
def check_an_input_with_no_format_set_has_the_units() -> None:
    """A render callback on a unit the guest set no format on is asked in the unit's format.

    A guest may set a callback and no stream format: it reads the unit's, or
    was written knowing it. The channel started from 16-bit interleaved stereo
    while CoreAudio asked for what the unit held -- Float32, a buffer per
    channel -- so the host's two buffers were a list of one to the guest: one
    callback wrote its right channel through mBuffers[1].mData, which was
    zero, and another sized a stack buffer by mNumberBuffers and mixed twice
    what it had room for.

    And an output unit of an iPhone OS 2 SDK came with 8.24 fixed point, flags
    0xC2C, which three codebases of that SDK write without setting anything.
    A guest of that SDK has its output unit given that format.

    m32run --unitformat puts the two questions to the Mac's default output
    unit; the half that runs a guest's callbacks is built for the phone and
    is read.
    """
    print("\nan input with no format set has the unit's")
    src = read_source("core/src/bridge/audio_bridge.mm")
    hdr = read_source("core/include/ios32/audio_bridge.h")
    made = src[src.index("AudioBridge::RenderChannel* AudioBridge::channelFor(void* unit,"):]
    made = made[:made.index("\n}\n")]
    sync = src[src.index("void AudioBridge::syncChannelFormat(RenderChannel& c) {"):]
    sync = sync[:sync.index("\n}\n")]
    pump = src[src.index("void AudioBridge::pumpChannel(RenderChannel& ch,"):]
    pump = pump[:pump.index("\n}\n")]
    check("a channel is made with the format its unit says the input has",
          ("syncChannelFormat(*c);" in made,
           "if (!unitInputFormat(c.unit, c.element, &f)) return;" in sync,
           "c.planar = f.planar();" in sync,
           "c.bytes_per_frame = f.bytes_per_frame;" in sync,
           "c.channels = f.channels;" in sync),
          (True, True, True, True, True))
    check("...asked once more at the first pull, before anything is in the ring",
          ("if (!ch.synced_at_pull) {" in pump,
           pump.index("if (ch.pull_frames.load(std::memory_order_relaxed) == 0) return;")
           < pump.index("syncChannelFormat(ch);")
           < pump.index("const uint32_t kSliceFrames = asked * packet_frames;")),
          (True, True))
    check("...and a format the guest sets on the input is the last word",
          ("if (c.guest_set_format || !c.unit || !unitFormatSyncOn()) return;" in sync,
           "chan->guest_set_format = true;" in src),
          (True, True))
    check("...and IOS32_UNIT_FORMAT_SYNC=0 asks no unit, here or at the first pull",
          ('const char* v = getenv("IOS32_UNIT_FORMAT_SYNC");' in src,
           src.count("unitInputFormat(c.unit, c.element, &f)"),
           sync.index("!unitFormatSyncOn()) return;") < sync.index("unitInputFormat("),
           "`IOS32_UNIT_FORMAT_SYNC=0`" in read_source("docs/debugging.md"),
           "`IOS32_ERA_AU_FORMAT=0`" in read_source("docs/debugging.md")),
          (True, 1, True, True, True))

    new = src[src.index('if (sym == "_AudioComponentInstanceNew") {'):]
    new = new[:new.index('if (sym == "_AudioComponentInstanceDispose") {')]
    give = src[src.index("void AudioBridge::giveStartingFormat(void* unit, const char* at) {"):]
    give = give[:give.index("\n}\n")]
    unit = src[src.index("bool giveUnitEraFormat(void* unit_p, int* status) {"):]
    unit = unit[:unit.index("\n}\n")]
    get = src[src.index('if (sym == "_AudioUnitGetProperty") {'):]
    get = get[:get.index('if (sym == "_AudioUnitRender") {')]
    launch = read_source("core/host/guest_runtime.mm")
    check("an iPhone OS 2 guest's output unit is given 8.24 when it is made",
          ('if (st == noErr) giveStartingFormat(inst, "its making");' in new,
           "if (!unit || (!rate_on && !era_on) || hasStartingFormat(unit)) return;" in give,
           "if (chan && chan->guest_set_format) return;" in give,
           "if (giveUnitEraFormat(unit, &st)) {" in give,
           "desc.componentType != kAudioUnitType_Output" in unit,
           "f.mFormatFlags = kEraUnitFormatFlags;" in unit,
           "constexpr uint32_t kEraUnitFormatFlags = 0xC2C;" in hdr),
          (True, True, True, True, True, True, True))
    check("...its global scope answered with it, and the guest's own format in its place",
          ("if (started && scope == kAudioUnitScope_Global) scope = kAudioUnitScope_Input;" in get,
           "if (elem == 0) dropStartingFormat(unit);" in src),
          (True, True))
    check("...for an SDK before 3.0 and no later, unless IOS32_ERA_AU_FORMAT says",
          ("setGuestCanonicalUnitEra(guestLinkedBefore(app.directory, 3.0));" in launch,
           'const char* v = getenv("IOS32_ERA_AU_FORMAT");' in src,
           "return asked < 0 ? guestCanonicalUnitEra() : asked != 0;" in src),
          (True, True, True))

    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def lines(env_changes: dict[str, str]) -> dict[str, str]:
        out, why = _unitformat_lines(env_changes)
        if why:
            raise SystemExit(why)
        return out

    on = lines({})
    if on.get("an output unit") != "made":
        # A host with no output unit to ask; the rules above are still read.
        print("  (no output unit on this host: the unit is not asked)")
        return
    off = lines({"IOS32_ERA_AU_FORMAT": "0"})
    today = "flags 0x29, 4 B/frame, 2 ch, 32 bits, a buffer per channel"
    era = "flags 0xc2c, 4 B/frame, 2 ch, 32 bits, a buffer per channel"
    check("today's output unit says its input is Float32, a buffer per channel",
          on.get("its input, nothing set"), today)
    unsynced = lines({"IOS32_UNIT_FORMAT_SYNC": "0"})
    check("...which a channel asks it, and with IOS32_UNIT_FORMAT_SYNC=0 does not",
          (on.get("a channel with no format set asks it"),
           unsynced.get("a channel with no format set asks it")),
          ("yes", "no"))
    check("an iPhone OS 2 guest's is given 8.24 and takes it, and no later guest's is",
          (on.get("a guest of SDK 3 or later is given 8.24"),
           on.get("an iPhone OS 2 guest is given 8.24"), on.get("...and the unit takes it"),
           on.get("its input, for that guest"), on.get("...and with a callback, initialised")),
          ("no", "yes", "yes", era, era))
    check("...and a mixer is not",
          on.get("a mixer is given it"), "no")
    check("with IOS32_ERA_AU_FORMAT=0 that guest's unit keeps today's format",
          (off.get("an iPhone OS 2 guest is given 8.24"), off.get("its input, for that guest"),
           off.get("...and with a callback, initialised")),
          ("no", today, today))


@tier("anywhere")
def check_a_render_callback_is_told_its_bus() -> None:
    """inBusNumber is the channel's own input, not zero for every channel.

    A callback that serves several inputs of a mixer from one function reads
    inBusNumber to know which voice it is being asked for. Kamcord's does: one
    input per sound it plays. Told zero for every input, its second voice
    rendered the first voice's buffer again -- gasp.mp3 came out in half its
    length, 0.33 s of 0.68, because two callbacks were emptying one source --
    and the sound meant for the second input, oh.mp3, was never read at all.
    That is what "the sound is not the one the 32-bit phone makes" was.

    Dumped with IOS32_AUDIODUMP after the change: gasp 0.64 s on input 0, oh
    0.47 s on input 2, bui 0.15 s on input 1, each the length of its file.
    """
    print("\na render callback is told which bus it is")
    src = read_source("core/src/bridge/audio_bridge.mm")
    check("the render callback gets ch.element",
          "objc.callGuestPointer(ch.fn, {ch.ref, ch.flags, ch.ts, ch.element}," in src, True)
    check("...and so does the render notify",
          "{ch.notify_ref, ch.flags, ch.ts, ch.element}," in src, True)
    check("AudioUnitSetParameter is answered here, with its status said",
          'if (sym == "_AudioUnitSetParameter") {' in src
          and "AudioUnitSetParameter(unit %p, param %u, scope %u" in src, True)
    gen = read_source("core/src/bridge/generated_bridges.mm")
    check("...and the generated bridge no longer claims it",
          "IOS32_GEN(AudioUnitSetParameter," not in gen, True)


@tier("anywhere")
def check_a_units_guest_callbacks_stay_here() -> None:
    """A unit property that names guest code is not handed to CoreAudio.

    A guest that enables the microphone sets
    kAudioOutputUnitProperty_SetInputCallback. Forwarded as it stands, the
    struct has AURemoteIO's I/O thread call a guest address, and the launcher
    dies on the first cycle.
    """
    print("\na unit's guest callbacks stay on this side")
    src = read_source("core/src/bridge/audio_bridge.mm")
    at = src.index('if (sym == "_AudioUnitSetProperty") {')
    body = src[at:src.index("// Everything else guests set here", at)]
    names = body[body.index("if (id == kAudioOutputUnitProperty_SetInputCallback ||"):]
    names = names[:names.index("ret(noErr);")]
    enable = body[body.index("if (id == kAudioOutputUnitProperty_EnableIO && scope == kAudioUnitScope_Input &&"):]
    enable = enable[:enable.index("ret(noErr);")]
    check("...and the input bus is left off, which would ask for the microphone",
          ("elem == 1" in enable, "AudioUnitSetProperty(unit, id" in enable), (True, False))
    check("the input callback, host callbacks and MIDI output are kept from CoreAudio",
          ("id == kAudioUnitProperty_HostCallbacks" in names,
           "id == kAudioUnitProperty_MIDIOutputCallback" in names,
           "AudioUnitSetProperty(unit, id" in names),
          (True, True, False))


@tier("anywhere")
def check_a_units_inputs_share_its_clock() -> None:
    """A render channel registered mid-session starts at the unit's time, not zero.

    Every input of an audio unit is asked for the same moment, so a channel
    that appears part way through a session must start where the unit already
    is. Starting at zero asks the guest's callback for a slice from before the
    graph began.

    Kamcord is where that shows. It replaces CocosDenshion's sound engine with
    a software mixer and sets an input callback on a fresh mixer element for
    each effect, so a channel appears at the moment of the sound. Dumped with
    IOS32_AUDIODUMP: a channel opened 17 seconds into a session played its
    sound 17 seconds later, and one opened 40 seconds in never played it at
    all. With the clock seeded, the same sound is at 0.00 s of its own channel.
    """
    print("\nevery input of a unit starts on the unit's own clock")
    src = read_source("core/src/bridge/audio_bridge.mm")
    at = src.index("AudioBridge::RenderChannel* AudioBridge::channelFor")
    body = src[at:at + 2500]
    check("a new channel takes the latest time on its unit",
          "if (o->unit == unit && o->time > c->time) c->time = o->time;" in body,
          True)


@tier("anywhere")
def check_an_audio_file_call_comes_off_the_turn() -> None:
    """AudioFile calls that reach an open file's lock run with the turn released.

    AudioToolbox keeps a lock per open file, and with the turn that makes an
    ABBA: the main thread, decoding in AudioFileReadPacketData, holds that lock
    and needs the emulator turn to run the file's getSize proc; a hosted guest
    thread in the AudioFileGetPropertyInfo hand bridge holds the turn and waits
    for the same lock. Neither moves, the run loop stops, and the stall watch
    names it -- the exit button included, because it lives on the main thread
    the guest has stopped. Sampled on the simulator: main in
    Seekable_DataSource::GetSize -> guestFileGetSize -> GuestRun on the turn,
    and a hosted thread in AudioFileGetPropertyInfo -> AudioFileLocker::Lock.

    So every hand bridge that reaches an open file's lock takes the turn off
    across the AudioToolbox call -- GetPropertyInfo, both GetProperty paths,
    ReadPackets and the hand-bridge Close. The guest read/getSize procs those
    calls make take the turn back one at a time through callGuest, and the
    pointers into the arena stay valid across the release because the base of the
    arena never moves.
    """
    print("\nan AudioFile call that takes the file lock comes off the turn")
    src = read_source("core/src/bridge/audio_bridge.mm")
    check("the per-file lock is named as the reason",
          "AudioFile takes a lock of its own per" in src, True)
    # Each hand-bridge call that reaches that lock sits inside a HostCall scope:
    # a HostCall is opened in the few lines above it and nothing closes the scope
    # in between.
    for call in ("st = AudioFileGetPropertyInfo(",
                 "return AudioFileGetProperty(f, id, n, into);",
                 "st = AudioFileGetProperty(f, id, static_cast<UInt32*>(ptr(size)),",
                 "st = AudioFileReadPackets(",
                 "st = AudioFileClose(f);"):
        at = src.find(call)
        before = src[max(0, at - 400):at] if at >= 0 else ""
        check(f"{call.rstrip('(,;')} is off the turn",
              at >= 0 and "HostCall out(objc)" in before, True)
    # The teardown close is the one that must stay on no turn: it has already
    # marked the file broken so a flush cannot call the stopped guest, and it
    # runs at session end with nothing else reading the file and no turn to lend.
    at = src.find("if (f->host) AudioFileClose(f->host);")
    before = src[max(0, at - 400):at] if at >= 0 else ""
    check("the teardown close is left alone",
          at >= 0 and "HostCall out(objc)" not in before, True)


@tier("anywhere")
def check_a_render_callbacks_pointer_is_checked() -> None:
    """mData comes back from the guest and is followed; it has to be mapped.

    A render callback may point mData at a buffer of its own, and this side
    reads the samples from wherever it points. A guest can come back from the
    background with mData at a legal 32-bit number that this session has not
    mapped, and memory.host() of that is a host address the copy walks straight
    off: SIGBUS on a framework's audio thread, under a display link, with no
    guest frame to catch it.

    So the address is checked against the mapping before it is followed, and a
    slice this side cannot read is silence.
    """
    print("\na render callback's buffer pointer is checked before it is read")
    src = read_source("core/src/bridge/audio_bridge.mm")
    at = src.index("The guest may have pointed the buffer somewhere of its own")
    body = src[at:at + 1800]
    check("the pointer and the length are both tested",
          "!memory.isMapped(got_ptr)" in body
          and "memory.regionEnd(got_ptr) <" in body, True)
    check("an unreadable slice becomes silence",
          "got_ptr = 0;" in body and "memset(memory.host(ch.pcm), 0, slice_bytes);"
          in body, True)
    check("...and is said once per channel",
          "said_bad_data" in body and "bool said_bad_data = false;" in src, True)



@tier("anywhere")
def check_a_packet_read_goes_only_where_the_guest_may_write() -> None:
    """AudioFileReadPackets is refused a buffer the guest cannot write.

    A guest that never checks AudioQueueAllocateBuffer -- whether the queue
    was never made or guest memory had run out -- reads the mAudioData of the
    null buffer reference it is left with: the null
    page's poison word, 0xdead0000. That went to the host's
    AudioFileReadPackets as the destination, and the memmove inside
    AudioToolbox took the process down with SIGBUS.
    """
    print("\na packet read goes only where the guest may write")
    src = read_source("core/src/bridge/audio_bridge.mm")
    arm = src[src.index('if (sym == "_AudioFileReadPackets") {'):]
    arm = arm[:arm.index("if (bytes) memory.write<uint32_t>(bytes, nbytes);")]
    check("both destinations are tested before the read, and refusal reads nothing",
          ("if ((buffer && !memory.isWritable(buffer)) || (descs && !memory.isWritable(descs))) {" in arm,
           arm.index("!memory.isWritable(buffer)") < arm.index("AudioFileReadPackets("),
           "ret(kAudio_ParamError);" in arm[arm.index("!memory.isWritable(buffer)"):]),
          (True, True, True))
    alloc = src[src.index("b.data = heap.alloc(size);"):]
    alloc = alloc[:alloc.index("uint32_t descs_at = 0;")]
    check("a buffer that cannot be made is a null buffer and a memory error",
          ("if (out) memory.write<uint32_t>(out, 0);" in alloc,
           "ret(static_cast<uint32_t>(kAudio_MemFullError));" in alloc,
           "if (b.data) heap.free(b.data);" in alloc),
          (True, True, True))
    check("...and a queue the host refuses is said with its format",
          'ios32: AudioQueueNewOutput refused %d for' in src, True)

@tier("anywhere")
def check_a_callback_file_is_read_whole_at_the_open() -> None:
    """A read-only file opened with the guest's callbacks is read front to
    back through them once, at the open, and parsed from that copy.

    Today's MP3 parser reads the first block, then the file's last bytes, then
    the start again and on with steps back; a guest's sequential-only proc
    answered those from the wrong place, its music was taken for MPEG layer 1
    and the queue for it was refused.
    """
    print("\na callback file is read whole at the open")
    src = read_source("core/src/bridge/audio_bridge.mm")
    whole = src[src.index("bool readWholeGuestFile(AudioBridge::GuestFile* f, uint64_t size) {"):]
    whole = whole[:whole.index("\n}\n")]
    read = src[src.index("OSStatus guestFileRead(void* client, SInt64 pos, UInt32 count, void* buffer,"):]
    read = read[:read.index("\n}\n")]
    opened = src[src.index('if (!write_fn) readWholeGuestFile(f, static_cast<uint64_t>(guestFileGetSize(f)));'):]
    check("read whole, in order, for a read-only file up to a bound",
          ("if (!f || f->write_fn || size == 0 || size > kWholeFileLimit) return false;" in whole,
           "guestFileReadThrough(f, static_cast<SInt64>(at), want, whole.data() + at, &got)" in whole,
           "at += got;" in whole),
          (True, True, True))
    check("...before the host opens it, and every later read answered from the copy",
          (opened.index("readWholeGuestFile") < opened.index("AudioFileOpenWithCallbacks("),
           "if (f && f->whole_read) {" in read,
           "memcpy(buffer, f->whole.data() + at, n);" in read,
           "return guestFileReadThrough(f, pos, count, buffer, actual);" in read),
          (True, True, True, True))

@tier("anywhere")
def check_an_output_units_notify_runs_without_a_render_callback() -> None:
    """A running unit's render notify is raised once a slice of real time
    when no render callback of the guest's is there to raise it around.

    An engine can take its sound channels' commands and acknowledge their
    stops only in its output unit's post-render notify; the output unit's
    input is a mixer, so it has no callback of the guest's, the notify was
    never raised, and the first unload of a sound group waited for ever.
    """
    print("\nan output unit's notify runs without a render callback")
    src = read_source("core/src/bridge/audio_bridge.mm")
    only = src[src.index("void AudioBridge::pumpNotifyOnly(RenderChannel& ch, ObjCBridge& objc, GuestMemory& memory,"):]
    only = only[:only.index("\nvoid AudioBridge::pumpChannel(")]
    chan = src[src.index("void AudioBridge::pumpChannel(RenderChannel& ch, ObjCBridge& objc, GuestMemory& memory,"):]
    check("a channel with a notify and no callback is raised, on a running unit, once per slice",
          ("if (ch.notify_fn) pumpNotifyOnly(ch, objc, memory, heap, sliceFrames(ch.sample_rate));" in chan[:400],
           "running_units_.end()) {" in only,
           "if (o->unit == ch.unit && o->fn) return;" in only,
           "if (cycles > 4) {" in only,
           "for (uint32_t action : {kPreRender, kPostRender}) {" in only),
          (True, True, True, True, True))
    conn = src[src.index("if (id == kAudioUnitProperty_MakeConnection && data && size >= 12 &&"):]
    conn = conn[:conn.index("return true;")]
    check("...and a callback that feeds packets nothing here decodes is not asked for frames",
          ("chan->compressed = fid != kAudioFormatLinearPCM;" in src,
           "if (ch.compressed && !ch.packets) {" in chan[:2500]),
          (True, True))
    check("...and a connection names the host unit behind the guest's handle",
          ("static_cast<AudioUnit>(handle(source))" in conn,
           "AudioUnitSetProperty(unit, id, scope, elem, &c, sizeof c);" in conn),
          (True, True))

@tier("anywhere")
def check_a_disposed_queue_is_gone_before_it_is_freed() -> None:
    """A queue being disposed of is out of the record before CoreAudio frees it.

    AudioQueueDispose lends the turn, and a callback on another thread can be
    inside the guest enqueueing a buffer on the same queue meanwhile: the
    enqueue's copy then goes into a buffer the dispose has just freed. The
    queue and its buffers' host pointers are taken out under the lock first,
    and the enqueue refuses a queue with none.
    """
    print("\na disposed queue is gone before it is freed")
    src = read_source("core/src/bridge/audio_bridge.mm")
    d = src[src.index('if (sym == "_AudioQueueDispose") {'):]
    d = d[:d.index('if (sym == "_AudioQueueSetParameter") {')]
    check("the queue leaves the record under its lock, then is disposed of",
          (d.index("dying = q->host;") < d.index("AudioQueueDispose(dying, now);"),
           "b.host = nullptr;" in d, "LentGuestTurn out(objc);" in d),
          (True, True, True))
    e = src[src.index('sym == "_AudioQueueEnqueueBuffer"'):]
    check("...and an enqueue on a queue with none is refused",
          "if (!q->host) { ret(kAudio_ParamError); return true; }" in e[:3000], True)
    done = src[src.index("void queueBufferDone("):]
    done = done[:done.index("\n}\n")]
    check("...and the buffers the dispose gives back are not taken for ones the queue never had",
          0 < done.find("q->finished.push_back(guest);") < done.find("    if (!q->host) return;\n")
          < done.find("a queue finished with a buffer it was not given"), True)


@tier("anywhere")
def check_a_decoder_asked_for_nothing_says_so() -> None:
    """An offline decode asked again and again for samples it has none of says so.

    A game's audio thread can decode with its lock held, in a loop that ends
    only when the decoder has produced the stream's whole length. When the
    decoder stopped a little short, the thread called AudioQueueOfflineRender six
    hundred thousand times a second for minutes with nothing in the log: the
    render's own lines stop after two dozen. The empty renders in a row are
    counted per queue, reset by any render that produced something, and said
    at a thousand and at every hundredfold after, with whether the guest had
    flushed the queue since its last enqueue.
    """
    print("\na decoder asked for nothing says so")
    src = read_source("core/src/bridge/audio_bridge.mm")
    r = src[src.index('if (sym == "_AudioQueueOfflineRender") {'):]
    r = r[:r.index('if (sym == "_AudioQueueDispose") {')]
    run = r[r.index("uint64_t run = 0;"):]
    run = run[:run.index("static uint32_t told = 0;")]
    check("empty renders in a row are counted, and reset by one that produced",
          ("run = got ? (q->empty_run = 0) : ++q->empty_run;" in run,
           r.index("memory.write<uint32_t>(gbuf + 8, got);") < r.index("uint64_t run = 0;")),
          (True, True))
    check("...said at a thousand and every hundredfold after, not every time",
          ("if (run == 1000 || run == 100000 || run == 10000000) {" in run,
           '"times in a row, status %d;' in run),
          (True, True))
    f = src[src.index('if (sym == "_AudioQueuePause" || sym == "_AudioQueueFlush" ||'):]
    f = f[:f.index('if (sym == "_AudioQueuePrime") {')]
    e = src[src.index('sym == "_AudioQueueEnqueueBuffer"'):]
    e = e[:e.index('if (sym == "_AudioQueueFreeBuffer") {')]
    check("...with whether the queue was flushed since the guest last enqueued",
          ('if (st == noErr && sym == "_AudioQueueFlush") {' in f and
               "gq->flushed = true;" in f,
           "q->enqueued += filled;\n            q->flushed = false;" in e,
           '"flushed since the last enqueue"' in run),
          (True, True, True))


@tier("anywhere")
def check_an_offline_render_gives_its_buffers_back_itself() -> None:
    """A queue that renders offline gives its buffers back inside the render.

    AudioQueueOfflineRender calls the queue's callback on the thread that
    called it, before it returns, and nothing calls it outside: an iPhone 5 on
    iOS 9, today's simulators and macOS answer the same (tools/devprobe's
    fw.audioqueue.offline, whose answers from the device are in
    tests/data/device_audio_queue_offline_ios9.txt). The bridge listed each
    buffer and gave it back before the next render, so those of the stream's
    last one were given back by the pump, between frames: a game that closes
    its file once it has the stream's last samples had its callback read from
    that file.
    """
    print("\nan offline render gives its buffers back itself")
    src = read_source("core/src/bridge/audio_bridge.mm")
    done = src[src.index("void queueBufferDone("):]
    done = done[:done.index("\n}\n")]
    check("a buffer finished inside this thread's render of its queue goes to the guest there",
          ("if (!r || r->queue != q) {\n            q->finished.push_back(guest);" in done,
           done.index("lock.unlock();") < done.index("giveBackInRender(*r, guest);")), (True, True))
    r = src[src.index('if (sym == "_AudioQueueOfflineRender") {'):]
    r = r[:r.index('if (sym == "_AudioQueueDispose") {')]
    check("the render is made with that known, and drains no list of its own",
          (r.index("OfflineRenderGuard inside(&render);") < r.index("return AudioQueueOfflineRender(host"),
           "finished" in r.replace("finished is reported", "")), (True, False))
    check("...and a queue the callback disposed of is not read after it",
          r.index("return AudioQueueOfflineRender(host") < r.index("if (!q->host) {") < r.index("host_buf->mAudioDataByteSize;"),
          True)
    said = (ROOT / "tests/data/device_audio_queue_offline_ios9.txt").read_text()
    runs = [line.split(": ", 1)[1].split(", ") for line in said.splitlines() if line.startswith("fw.")]
    check("the device's own callbacks are all inside a render, on its thread",
          (len(runs), [e for run in runs for e in run if e.startswith("late") or "elsewhere" in e],
           [sum(e.startswith("buffer") for e in run) for run in runs]), (3, [], [12, 12, 12]))


@tier("anywhere")
def check_a_queue_is_made_and_rendered_off_the_section() -> None:
    """The AudioQueue calls that wait for the process's one lock hold none of the bridge's.

    iOS 16's AudioToolbox has one lock for every queue of the process, held
    while a queue that renders offline is in its callback. The callback is the
    guest's and comes back into the bridge's section, so a thread that waited
    for that lock inside the section left the two waiting for each other: a
    game that decodes music and sounds on two threads stopped for good. On iOS
    16.4 the calls that make, free and listen to a queue or a buffer and the
    offline render wait; an enqueue does not. fw.audioqueue.offline.two-threads
    of tools/devprobe does it with two threads; there is no AudioQueue bridge
    on macOS to do it with here.
    """
    print("\na queue is made and rendered off the section")
    src = read_source("core/src/bridge/audio_bridge.mm")
    waits = r"AudioQueue(?:NewOutput|NewInput|AllocateBuffer\w*|FreeBuffer|AddPropertyListener|OfflineRender)\((?!\*)"
    code = re.sub(r"//[^\n]*", "", src)
    calls = [m.start() for m in re.finditer(r"(?<![\w\"])" + waits, code)]
    # Each is in a lambda offTheSection runs: the last one opened before it is
    # not closed yet.
    outside = []
    for at in calls:
        start = code.rfind("offTheSection([&] {", 0, at)
        body = code[start + len("offTheSection([&] {"):at] if start >= 0 else "}"
        if body.count("{") < body.count("}"):
            outside.append(code[at:at + 60])
    check("every call that waits for it is made off the section", (len(calls), outside), (7, []))
    helper = src[src.index("auto offTheSection = [&](auto&& call) {"):]
    check("...which gives the section up", "HostCall off(objc);" in helper[:200], True)
    buffers = src[src.index("auto hostBuffer = [&]("):]
    buffers = buffers[:buffers.index("\n    };\n")]
    made = buffers.index("offTheSection([&] {")
    held = [m.start() for m in re.finditer(r"lock_guard<AudioLock>", buffers)]
    closed = buffers.index("\n        }\n", held[0])
    check("a buffer's host one is made between two holds of the queue's lock, in neither",
          (len(held), held[0] < closed < made < held[1]), (2, True))
    enqueue = src[src.index('if (sym == "_AudioQueueEnqueueBuffer" ||'):]
    enqueue = enqueue[:enqueue.index('if (sym == "_AudioQueueFreeBuffer") {')]
    check("...and before the enqueue takes it",
          enqueue.index("hostBuffer(q, gbuf, want_descs)")
          < enqueue.index("hostBuffer(q, gbuf, 0, true)")
          < enqueue.index("// Held across the whole exchange"), True)


@tier("anywhere")
def check_a_queue_made_from_a_callback_does_not_move_the_pump() -> None:
    """The queue pump survives a queue made from inside one of its callbacks.

    A guest may play each sound on a queue of its own and make the next from
    the last one's callback. The push_back moved queues_ under the pump's
    range-for, and the launcher faulted in pumpQueues.
    """
    print("\na queue made from a callback does not move the pump")
    src = read_source("core/src/bridge/audio_bridge.mm")
    pump = src[src.index("void AudioBridge::pumpQueues(ObjCBridge& objc, GuestMemory& memory) {"):]
    pump = pump[:pump.index("\n}\n")]
    check("pumpQueues walks the queues by index, reading the size each time",
          ("for (size_t qi = 0; qi < queues_.size(); ++qi) {" in pump,
           "GuestQueue* q = queues_[qi];" in pump,
           "for (GuestQueue* q : queues_)" in pump),
          (True, True, False))
    check("...and the render channels the same way",
          "for (size_t ci = 0; ci < channels_.size(); ++ci) pumpChannel(*channels_[ci], objc, memory, heap);"
          in src, True)


@tier("anywhere")
def check_an_output_unit_starts_with_the_turn_lent() -> None:
    """AudioOutputUnitStart and AudioUnitInitialize lend the turn.

    They wait on the audio server, and the server can wait on the main
    thread, which -- while a guest thread holds the turn -- waits for that
    thread. A guest that starts its output unit from a run loop of its own
    leaves the main thread "waiting 8 s to enter the bridge" behind it, and
    AURemoteIO::Start ends the launcher with ReportXPCTimeout. The bookkeeping
    after the call runs with the turn taken back.
    """
    print("\nan output unit starts with the turn lent")
    src = read_source("core/src/bridge/audio_bridge.mm")
    s = src[src.index('if (sym == "_AudioOutputUnitStart" || sym == "_AudioOutputUnitStop") {'):]
    s = s[:s.index("ret(static_cast<uint32_t>(st));")]
    lent = s.index("LentGuestTurn out(objc);")
    check("the session, the start and the stop are inside the lent block",
          (lent < s.index("[ses setActive:YES error:&ae];") < s.index("AudioOutputUnitStart(unit)"),
           s.index("AudioOutputUnitStop(unit);\n        }") < s.index("running_units_.begin()")),
          (True, True))
    i = src[src.index('if (sym == "_AudioUnitInitialize" || sym == "_AudioUnitUninitialize") {'):][:900]
    check("...and AudioUnitInitialize is lent too",
          i.index("LentGuestTurn out(objc);") < i.index("AudioUnitInitialize(unit)"), True)


@tier("anywhere")
def check_the_audio_route_is_a_string() -> None:
    """AudioSessionGetProperty('rout') answers a route name the guest owns.

    It answered zero, and a guest hands that null straight to CFStringFind.
    """
    print("\nthe audio route is a string")
    src = read_source("core/src/bridge/audio_bridge.mm")
    arm = src[src.index("case 'rout': {"):]
    arm = arm[:arm.index("break;\n            }")]
    check("'rout' answers a named route as an owned string",
          ('NSString* name = @"Speaker";' in arm,
           'name = mic ? @"HeadsetInOut" : @"Headphone";' in arm,
           "answer = objc.handleFor((void*)[name copy]);" in arm),
          (True, True, True))


@tier("anywhere")
def check_the_audio_session_properties_are_the_sdks() -> None:
    """AudioSessionGetProperty answers the SDK's own property identifiers.

    They were spelled from memory -- 'srat', 'chan', 'ipav', 'ppao' -- and none
    of them is one, so every property fell through to the default, which wrote
    four bytes of zero. A game that asked CurrentHardwareSampleRate ('chsr')
    into a Float64 was left its uninitialised high word, sized its mixer's
    output buffer from it at four gigabytes, and built no audio system at all.
    """
    print("\nthe audio session properties are the SDK's")
    src = read_source("core/src/bridge/audio_bridge.mm")
    arm = src[src.index('if (sym == "_AudioSessionGetProperty") {'):]
    arm = arm[:arm.index("// ------------------------------------------------- AudioComponent")]
    # The values of the kAudioSessionProperty_ constants in AudioSession.h.
    sdk = {"chsr", "hwsr", "chbd", "iobd", "choc", "chic", "chov", "cilt", "colt",
           "aiav", "othr", "rout", "acat", "roch", "ovrd", "died", "duck", "cmix",
           "cspk", "cblu", "type", "mode", "srcs", "dsts", "isrc", "odst", "igav",
           "igsc", "crar"}
    cases = set(re.findall(r"case '([a-z]{4})':", arm))
    check("every property answered is one the SDK defines",
          sorted(cases - sdk), [])
    check("...and the ones a game asks before it plays are among them",
          sorted({"chsr", "chbd", "choc", "aiav", "othr", "rout"} - cases), [])
    check("...a sample rate is a Float64, and an unknown one is zeroed to the room given",
          ("case 'chsr':  // CurrentHardwareSampleRate: a Float64, the guest session's (guestSessionRate)\n"
           "                float64(guestSessionRate());" in arm,
           "const uint32_t zeroed = std::min<uint32_t>(room, 16);" in arm),
          (True, True))


@tier("anywhere")
def check_the_mixer_calls_answer_under_their_old_spelling() -> None:
    """alcMacOSMixerOutputRate is alcMacOSXMixerOutputRate before the X.

    An OpenAL of 2009 exported Apple's mixer calls without the X, and an app
    built then imports them that way, and stops on _alcMacOSMixerOutputRate
    before its first sound when nothing answers to it.
    """
    print("\nthe mixer calls answer under their old spelling")
    al = read_source("core/src/bridge/al_bridge.mm")
    block = al[al.index("std::string mac;"):]
    block = block[:block.index("++calls_;")]
    check("a name without the X is read as the one with it",
          ('if (sym.compare(0, 9, "_alcMacOS") == 0) {' in block,
           "if (mac.size() > 9 && mac[9] != 'X') mac.insert(9, \"X\");" in block,
           'mac == "_alcMacOSXMixerOutputRate"' in block,
           'sym == "_alcMacOSXMixerOutputRate"' in al),
          (True, True, True, False))


@tier("anywhere")
def check_a_queue_buffer_keeps_its_own_description_room() -> None:
    """An enqueue reads a buffer's description room from this side's record.

    A guest's AudioQueueBuffer can say anything by then: thirty million
    descriptions at an odd address, once, and the copy ran 491 MB off the end
    of guest memory.
    """
    print("\na queue buffer keeps its own description room")
    src = read_source("core/src/bridge/audio_bridge.mm")
    check("the room and the array come from the allocation, the count is clamped to them",
          ("if (c.guest == gbuf) own_room = c.own_room;" in src,
           "const uint32_t own_at = b->own_at;" in src,
           "b.own_room = ndescs;" in src,
           "memory.read<uint32_t>(gbuf + 16)" in src),
          (True, True, True, False))


@tier("anywhere")
def check_alpeak_hears_the_context_made_current() -> None:
    """IOS32_ALPEAK's capturer follows the current context.

    Apple's output capturer hears the context it was started in. OgreOggSound
    makes a context to try the device, destroys it and plays through a second,
    so the capturer started once heard nothing.
    """
    print("\nIOS32_ALPEAK hears the context made current")
    src = read_source("core/src/bridge/al_bridge.mm")
    mk = src[src.index('if (sym == "_alcMakeContextCurrent") {'):]
    mk = mk[:mk.index("ret(made);")]
    check("started again for each context made current, the last one stopped first",
          ("now != heard_context_" in mk,
           mk.index("capturer().stop();") < mk.index("capturer().prepare(44100, AL_FORMAT_STEREO16, 88200);"),
           "heard_context_ = now;" in mk),
          (True, True, True))
    ds = src[src.index('if (sym == "_alcDestroyContext") {'):]
    ds = ds[:ds.index("if (c) {")]
    check("...and stopped, drained, when its context is destroyed",
          ("c == heard_context_" in ds, "drainHeard();" in ds, "heard_context_ = nullptr;" in ds),
          (True, True, True))
    # Asked with another context current, or none, the capturer raises an
    # ALC error the guest reads next: OgreOggSound then left its trial device
    # open and could not open its own.
    dr = src[src.index("void AlBridge::drainHeard() {"):]
    check("...and touched only while the context it hears is the current one",
          ("if (!hearing_ || alcGetCurrentContext() != heard_context_) return;" in dr[:200],
           "if (alcGetCurrentContext() == c) {" in ds,
           "alcGetCurrentContext() == heard_context_" in mk[:mk.index("AL_cMakeContextCurrent(")]),
          (True, True, True))
    td = src[src.index("void AlBridge::teardown() {"):]
    td = td[:td.index("capture_devices_")]
    check("...and said at teardown whenever it was started at all",
          ("if (heard_any_) {" in td, "OpenAL output heard" in td), (True, True))


@tier("anywhere")
def check_what_is_no_al_context_is_not_made_current() -> None:
    """alcMakeContextCurrent refuses a word that is no context of the bridge's.

    A context's token is this side's, so a word that is not one has no
    pointer to forward. It was forwarded as null, which asks for no context
    at all: an engine that hands over its EAGLContext after every frame lost
    its AL context at the first, every alSourceStop after that left an error,
    and its recovery from those errors stopped it presenting. What the call
    answers is asked of m32run --survey (check_survey_gaps); this reads how.
    """
    print("\nwhat is no AL context is not made current")
    src = read_source("core/src/bridge/al_bridge.mm")
    mk = src[src.index('if (sym == "_alcMakeContextCurrent") {'):]
    mk = mk[:mk.index("ret(made);")]
    refusal = "if (tok && !forwarded && !(now && live_contexts_.count(now))) {"
    arm = mk[mk.index(refusal):] if refusal in mk else ""
    arm = arm[:arm.index("return true;")] if arm else ""
    check("a token that is not a live context's is refused before anything is touched",
          (refusal in mk,
           mk.index(refusal) < mk.index("drainHeard();") < mk.index("AL_cMakeContextCurrent(")
           if refusal in mk else False,
           "ret(ALC_FALSE);" in arm,
           "if (!alc_error_) alc_error_ = ALC_INVALID_CONTEXT;" in arm,
           # Nothing of OpenAL's is asked in the refusal: the current context
           # and the AL error are as they were.
           re.findall(r"\bAL_\w+\(|\balc?[A-Z]\w+\(", re.sub(r"//.*|@\"[^\"]*\"", "", arm))),
          (True, True, True, True, []))
    cr = src[src.index('if (sym == "_alcCreateContext") {'):]
    cr = cr[:cr.index("return true;")]
    ds = src[src.index('if (sym == "_alcDestroyContext") {'):]
    ds = ds[:ds.index('if (sym == "_alcMakeContextCurrent") {')]
    td = src[src.index("void AlBridge::teardown() {"):]
    td = td[:td.index("\n}\n")]
    cl = src[src.index('if (sym == "_alcCloseDevice") {'):]
    cl = cl[:cl.index("return true;")]
    # Which contexts are live is this side's record: the library answers that
    # a destroyed one can be made current and faults when it is destroyed
    # again. And a destroy asks nothing about sources: in the context it
    # destroys every other context's source is no source.
    check("...a destroy, a close and teardown go by that record, and a destroy asks about no source",
          ("if (!c || !live_contexts_.count(c)) {" in ds,
           ds.index("live_contexts_.count(c)") < ds.index("AL_cDestroyContext(c);")
           if "live_contexts_.count(c)" in ds else False,
           "live_contexts_.erase(c);" in cl,
           "if (!live_contexts_.erase(c)) continue;" in td,
           "AL_IsSource(" in ds, "sources_.find(c)" in ds, "sources_.find(c)" in td),
          (True, True, True, True, False, True, True))
    check("...a context is live from the call that makes it to the one that destroys it",
          ("if (c) live_contexts_.insert(c);" in cr, "live_contexts_.erase(c);" in ds,
           "live_contexts_.clear();" in td,
           src.count("AL_cCreateContext(d, attrs)"), src.count("live_contexts_.insert(")),
          (True, True, True, 1, 1))
    ge = src[src.index('if (sym == "_alcGetError") {'):]
    ge = ge[:ge.index("return true;")]
    check("...the refusal is the next alcGetError's answer, once, and no later guest's",
          ("ALCenum e = alc_error_;" in ge, "alc_error_ = 0;" in ge,
           "if (!e) e = AL_cGetError(d);" in ge, "alc_error_ = 0;" in td),
          (True, True, True, True))
    check("...said in the log, the first few and then as the count doubles, and counted at teardown",
          ("if (n <= 4 || (n & (n - 1)) == 0)" in arm, "refused: %s; the current" in arm,
           "refused what was no context %llu time%s" in td),
          (True, True, True))
    check("...and IOS32_ALC_BAD_CONTEXT=0 forwards as before",
          ('getenv("IOS32_ALC_BAD_CONTEXT")' in mk,
           "`IOS32_ALC_BAD_CONTEXT=0`" in (ROOT / "docs/debugging.md").read_text()),
          (True, True))


@tier("anywhere")
def check_a_stale_alc_error_is_not_handed_on() -> None:
    """AL teardown reads ALC's error away as well as AL's.

    Telling destroyed contexts from live ones leaves ALC_INVALID_CONTEXT, and
    the next guest's alcGetError after its first alcOpenDevice answered it:
    OgreOggSound threw "Unable to open device" with the device still open, made
    no listener, and its frame used the null one.
    """
    print("\na stale ALC error is not handed on")
    src = read_source("core/src/bridge/al_bridge.mm")
    td = src[src.index("void AlBridge::teardown() {"):]
    td = td[:td.index("\n}\n")]
    check("teardown ends by reading both errors away",
          ("AL_GetError();  // sticky" in td,
           "AL_cGetError(nullptr);" in td,
           td.index("AL_cGetError(nullptr);") > td.index("AL_cDestroyContext")),
          (True, True, True))


@tier("anywhere")
def check_a_device_closes_with_a_context_made_first() -> None:
    """The framework's alcCloseDevice has a context made in the process first.

    The simulator's OpenAL faults in DeleteContextsOfThisDevice when a device is
    closed and no context has ever been made in the process -- measured with a
    four-line program under simctl spawn, which died with SIGSEGV, and lived
    once a context had been made and destroyed before. A guest that opened a
    device and went no further took the launcher down at the session's end,
    when the teardown closed its device.
    """
    print("\na device closes with a context made first")
    src = read_source("core/src/bridge/al_bridge.mm")
    close = src[src.index("static ALCboolean AL_cCloseDevice(ALCdevice* d) {"):]
    close = close[:close.index("\n}\n")]
    make = src[src.index("static ALCcontext* AL_cCreateContext(ALCdevice* d, const ALCint* a) {"):]
    make = make[:make.index("\n}\n")]
    check("a close with no context ever made makes one and destroys it first",
          ("if (d && !g_framework_context_made.load()) {" in close,
           "if (ALCcontext* c = AL_cCreateContext(d, nullptr)) alcDestroyContext(c);" in close,
           close.index("alcDestroyContext(c);") < close.index("return alcCloseDevice(d);")),
          (True, True, True))
    check("...and every context made says one has been",
          "if (c) g_framework_context_made.store(true);" in make, True)
    check("...and the guest's own close goes the same way",
          "const ALCboolean closed = d ? AL_cCloseDevice(d) : ALC_FALSE;" in src, True)


@tier("anywhere")
def check_a_gain_bound_is_held_to_its_range() -> None:
    """alSourcef of AL_MAX_GAIN or AL_MIN_GAIN past [0, 1] is held to it.

    iPhone OS's OpenAL took AL_MAX_GAIN 2.0 without an error. Today's answers
    it AL_INVALID_VALUE, and a game that checks alGetError after setting up
    each source and calls exit(1) on any error ended before its first screen.
    """
    print("\na gain bound is held to its range")
    src = read_source("core/src/bridge/al_bridge.mm")
    arm = src[src.index('if (sym == "_alSourcef") {'):]
    arm = arm[:arm.index('if (sym == "_alSource3f") {')]
    check("both bounds are held to [0, 1] before OpenAL is asked",
          ("(p == AL_MAX_GAIN || p == AL_MIN_GAIN) && (v < 0.0f || v > 1.0f)" in arm,
           "v = v < 0.0f ? 0.0f : 1.0f;" in arm,
           arm.index("v = v < 0.0f ? 0.0f : 1.0f;") < arm.index("AL_Sourcef(s, p, v);")),
          (True, True, True))


# m32run --aldiff shows no difference between the framework and the
# AVAudioEngine backend. While that backend was on its way to being the
# default, the differences left were a list here that only shrank; it was empty
# at its third stage, and a difference now is a failure.

# m32run --aldiff with six memory cycles, run once and read by both checks
# below: the one that holds its answers and the one that holds the app's run
# of the same script.
_ALDIFF_RUN: list[subprocess.CompletedProcess] = []


def _heard_env() -> dict[str, str]:
    """This environment without what mutes the guest's audio (IOS32_MUTE, IOS32_CRAWL).

    A probe that holds what is rendered -- m32run --alsound and --almix, each
    process made inaudible first -- reads silence, or refuses, if the guest's
    audio is muted: a suite run under a crawl's environment is not to fail
    them.
    """
    return {k: v for k, v in os.environ.items() if k not in ("IOS32_MUTE", "IOS32_CRAWL")}


def _aldiff_run() -> subprocess.CompletedProcess:
    if not _ALDIFF_RUN:
        _ALDIFF_RUN.append(subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--aldiff", "6"],
                                          capture_output=True, text=True, timeout=600))
    return _ALDIFF_RUN[0]


@tier("local")
def check_the_engine_answers_as_openal_does() -> None:
    """The AVAudioEngine backend answers m32run --aldiff as the framework does, but for a written list.

    The engine backend is to be the default one day, and a guest that checks
    alGetError after every call stops on any answer the framework would not
    have given: one of the era's sound engines asserted at its first change
    of screen because alSourceUnqueueBuffers on a static source was refused
    here and not there. m32run --aldiff asks both backends the same calls,
    each through an AlBridge of its own, and prints the two answers to every
    step with DIFF where they differ. It makes no sound: every buffer is
    silence and the listener's gain is zero.

    Then the memory each keeps over six screen-like cycles: this backend
    released nothing it made and grew by some nineteen megabytes a screen
    where the framework grew by none. And over six thousand seeks of one
    playing source: a game that holds its music to its clock sets
    AL_SAMPLE_OFFSET whenever the answer disagrees, every frame while the
    answer was 0, and each seek here is a buffer cut from the sound.
    """
    print("\nthe engine backend answers as OpenAL does")
    probe = read_source("core/host/m32run/probe_aldiff.cpp")

    def body(name: str) -> str:
        b = probe[probe.index(f"inline void {name}(Run& r) {{"):]
        return b[:b.index("\n}\n")]
    zero = 'r.call("_alListenerf", {kGain, bitsOf(0.0f)});'
    check("the script plays only silence, with the listener's gain at zero from the start",
          (zero in body("basics"), zero in body("screen"),
           re.findall(r"memset\([^,]*kPcm\), ([^,]+),", probe),
           "sin(" in probe or "sinf(" in probe),
          (True, True, ["fmt == kMono8 || fmt == kStereo8 ? 0x80 : 0", "0",
                        "f.fmt == kMono8 || f.fmt == kStereo8 ? 0x80 : 0", "0",
                        "0x80", "0"], False))  # the last, eight-bit silence for the null buffer's STEREO8
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = _aldiff_run()
    if r.returncode != 0:
        raise SystemExit(f"m32run --aldiff failed:\n{r.stdout[-3000:]}\n{r.stderr[-3000:]}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("== OpenAL: the framework and the engine backend"):]
    steps = re.findall(r"(?m)^  (.+?): fw=(.*?) \| eng=(.*?)(  DIFF)?$", out)
    total = re.search(r"(?m)^== (\d+) steps, (\d+) DIFF$", out)
    check("both backends ran the whole script, nothing declined",
          (bool(total), len(steps) >= 730, len(steps) == int(total[1]) if total else None,
           "declined:" in out),
          (True, True, True, False))
    diffs = [label for label, fw, eng, d in steps if d]
    check("...and the two answer alike at every step", sorted(set(diffs)), [])
    # The steps a guest of the era is stopped by when they are wrong, named so
    # that a change to the script cannot drop them unnoticed.
    by = {label: (fw, eng) for label, fw, eng, d in steps}
    # The null buffer, name 0, is the framework's buffer like any other once
    # the process has made one -- alBufferData fills it and its getters answer
    # what it holds -- and AL_INVALID_OPERATION before; the engine answered
    # AL_INVALID_VALUE throughout. Read on the framework's side too, so that
    # the steps cannot agree on nothing.
    null = {label[len("null buffer/"):]: by[label] for label in by if label.startswith("null buffer/")}
    check("...and the null buffer answers as the framework's does, before the process has made a buffer and after",
          (len(null),
           null.get("before the process has made a buffer: AL_FREQUENCY", ("",))[0].startswith("i n=1 0 e=0xa004"),
           null.get("once the process has made one, and alBufferData on it: AL_SIZE", ("",))[0].startswith("i n=1 4410 e=0 "),
           null.get("filled again, STEREO8, 1000 bytes at 11025", ("",))[0],
           [k for k, (f, e) in null.items() if f != e]),
          (29, True, True, "e=0 ce=0 | n=1 11025; n=1 8; n=1 2; n=1 1000 e=0 ce=0", []))
    # And it is a guest's, not the process's, on the engine: a device gives
    # every app a process of its own, so the next guest finds it as a new
    # launch does -- not a buffer yet, and empty once it is, whatever the one
    # before filled it with.
    across = dict(re.findall(r"(?m)^  null/(.+?): eng=(.*)$", out))
    check("...and the next guest finds the null buffer as a new launch does",
          across,
          {"guest 1, before it makes a buffer": "n=1 0 e=0xa004 ce=0",
           "guest 1, once it has": "n=1 0 e=0 ce=0",
           "guest 1, filled": "n=1 22050 e=0 ce=0",
           "guest 2, before it makes a buffer": "n=1 0 e=0xa004 ce=0",
           "guest 2, once it has": "n=1 0 e=0 ce=0"})
    # The buffer calls answer with no context current and with no device
    # open, on the framework -- the steps read on its side, so that the two
    # cannot agree on refusing them.
    alone = {label: by[label][0] for label in by if ": alGenBuffers" in label and ("no context" in label or "no device" in label)}
    check("...and the buffer calls answer with no context current and no device open",
          sorted(alone.values()), ["a name e=0 ce=0", "a name e=0 ce=0xa001"])
    check("...the teardown of a sound object, the stream drained, the error slots and the word counts are among them",
          [k for k in ("static unqueue/teardown: unqueue(1)",
                       "streaming/two short: drained",
                       "streaming/short then long: 0.4 s in",
                       "streaming/a sound, then under a frame: 0.06 s in",
                       "streaming/a sound, then a rate of zero: 0.06 s in",
                       "errors/an AL error is not alcGetError's",
                       "listener/AL_GAIN by alGetListenerfv",
                       "source/AL_POSITION by alSource3f",
                       "delete/a buffer attached",
                       "timing/a 0.5 s sound ends at 0.4 to 0.65 s",
                       "offsets/playing, 0.25 s in",
                       "offsets/stopped",
                       "offsets/set while initial: AL_SEC_OFFSET 0.5",
                       "offsets/...it ends at 0.4 to 0.7 s",
                       "offsets/playing, set 1.0",
                       "offsets/...set 0.6, past what is left unprocessed",
                       "offsets/a seek every frame for a second, to the clock",
                       "alc/...back in the first, that source asked",
                       "alc/the second's listener and globals, read in the first",
                       "queries/alcGetIntegerv(ALC_MAJOR_VERSION)",
                       "queries/extension \"AL_EXT_OFFSET\"",
                       "close/a device holding buffers and a context",
                       "offsets/...it drains 0.55 s after the seek, at 0.45 to 0.8 s",
                       "offsets/a long stream, two thousand buffers taken back and queued again",
                       "offsets/...its offset, paused",
                       "offsets/playing, set 0.8, the first taken back 50 ms later",
                       "alc/a source of the second, the first current for 0.3 s",
                       "apple/ASA set REVERB_ON 1 (and read: the room type)",
                       "apple/ASA set ROGER_BEEP_GAIN, read once the beep is on",
                       "apple/notification: the same again",
                       "apple/the source properties taken, by alGetSourcei, alGetSourcef, alSourcei and alSourcef",
                       "apple/ASA set REVERB_ROOM_TYPE -1, which names no room",
                       "apple/ASA data or size at the end of its region, or read-only",
                       "alc/a source of the current context across the destroy of another",
                       "offsets/...then off: it ends with the lap in progress",
                       "suspend/...0.3 s later",
                       "suspend/a 0.5 s sound played while suspended ends at 0.4 to 0.65 s",
                       "suspend/no context current and the context suspended for 0.3 s, then current and processed")
           if k not in by or by[k][0] != by[k][1]],
          [])
    # And that those answers are the framework's as measured, not two
    # backends agreeing on nothing: a playing source is where its clock says,
    # a stopped one reads the whole sound, an offset set before a play is
    # read back and the play still starts from the beginning, a seek lands,
    # and a seek every frame for a second keeps up.
    fw = {k: v[0] for k, v in by.items()}
    check("...and they are the framework's answers as measured, not an agreement on nothing",
          (fw.get("offsets/playing, 0.25 s in", "").startswith("all three with the clock"),
           fw.get("offsets/stopped", "").startswith("sec 1.5 sample 33075 byte 66150, as ints 1 33075 66150"),
           fw.get("offsets/set while initial: AL_SEC_OFFSET 0.5", "").startswith(
               "e=0 ce=0 | sec 0.5 sample 11025 byte 22050"),
           fw.get("offsets/...it ends at 0.4 to 0.7 s", "").startswith("on time"),
           fw.get("offsets/playing, set 1.0", "").startswith("e=0 ce=0 | all three with the clock"),
           fw.get("offsets/...set 0.6, past what is left unprocessed", ""),
           fw.get("offsets/a seek every frame for a second, to the clock", "").startswith("all three with the clock"),
           fw.get("alc/...back in the first, that source asked", ""),
           fw.get("queries/alcGetIntegerv(ALC_MAJOR_VERSION)", "").startswith("4 words: n=1 0x1 e=0")),
          (True, True, True, True, True, "e=0xa003 ce=0", True, "0 e=0xa001 ce=0", True))
    # The follow-up's: a stream seeked into, queued behind and drained; a long
    # stream; a paused source and a seek whose head moved; a context that is
    # not current standing still; and Apple's extensions as the framework
    # answers them -- ALC_ASA_REVERB_ON reading the room type, a roger beep's
    # gain once the beep is turned on, a registration made twice.
    check("...the follow-up's steps too: streams seeked and long, heads moved, contexts not current, Apple's extensions",
          (fw.get("offsets/...it drains 0.55 s after the seek, at 0.45 to 0.8 s", "").startswith("on time"),
           fw.get("offsets/a long stream, two thousand buffers taken back and queued again", "").startswith(
               "all taken back, never stopped, every offset with the clock"),
           fw.get("offsets/...its offset, paused", "").startswith("less by the first's frames"),
           fw.get("offsets/playing, set 0.8, the first taken back 50 ms later", ""),
           fw.get("alc/a source of the second, the first current for 0.3 s", "").startswith("all three with the clock"),
           fw.get("apple/ASA set REVERB_ON 1 (and read: the room type)", ""),
           fw.get("apple/ASA set ROGER_BEEP_GAIN, read once the beep is on", ""),
           fw.get("apple/notification: the same again", ""),
           fw.get("apple/notification: no procedure", "")),
          (True, True, True, "out=M e=0 ce=0", True,
           "set 0 | read 0, size 4, n=1 0 e=0 ce=0", "set - | read 0, size 4, n=1 0xc1b9d70a e=0 ce=0",
           "0xffffffce e=0 ce=0", "0xa003 e=0 ce=0"))
    # The second review's: a room type that names none refused before the
    # framework is asked -- forwarded, it would take -1, answer 0 and hang
    # (and so would this check), or take -2 and kill the process -- while a
    # level and a distortion type it survives go to it as they come; data or
    # a size word with under a word of room, or read-only, refused before
    # either backend writes; a source of the current context playing on
    # across the destroy of another; and a loop turned off and on after a
    # seek ending with the lap in progress.
    refused = [k for k in by if k.startswith("apple/ASA set ") and k.endswith(", which names no room")]
    check("...and the second review's: hanging values and short room refused, no gap at a destroy, a loop's lap kept",
          (len(refused), [k for k in refused if not fw[k].startswith("set 0xa003 |")],
           fw.get("apple/ASA set REVERB_GLOBAL_LEVEL 1000, which the framework survives", "")[:6],
           fw.get("apple/ASA set REVERB_GLOBAL_LEVEL NaN, which the framework survives", "")[:15],
           fw.get("apple/ASA data or size at the end of its region, or read-only", ""),
           fw.get("alc/a source of the current context across the destroy of another", "").startswith(
               "went on with the clock, PLAYING"),
           fw.get("offsets/...then off: it ends with the lap in progress", "")),
          (3, [], "set 0 ", "set 0xfffefb49 ",
           "data with two bytes left 0xa003, size with two 0xa003, a set's data with two 0xa003, "
                  "data read-only 0xa003, size read-only 0xa003 e=0 ce=0", True, "on time e=0 ce=0"))
    # Stage 4's: what alcSuspendContext and alcProcessContext do, which on
    # the framework is nothing -- a source plays on through a suspend, one
    # played while suspended plays and ends, a seek and a change of looping
    # take effect at once, a context suspended while not current plays once
    # it is current. The engine paused itself at a suspend and nothing but the
    # next play started it again.
    sus = {k: v for k, v in fw.items() if k.startswith("suspend/")}
    check("...and stage 4's: suspend and process change nothing on the framework, and so on the engine",
          (len(sus),
           [k for k in ("suspend/...0.3 s later", "suspend/...set 1.0 while suspended, 0.1 s later",
                        "suspend/...processed", "suspend/suspended twice and processed once: a source played after it",
                        "suspend/...made current, a source played in it",
                        "suspend/no context current and the context suspended for 0.3 s, then current and processed")
            if not sus.get(k, "").startswith("all three with the clock")],
           [k for k in ("suspend/a 0.5 s sound played while suspended ends at 0.4 to 0.65 s",
                        "suspend/two 0.25 s buffers played while suspended: the first processed at 0.15 to 0.4 s",
                        "suspend/...the stream ends at 0.4 to 0.65 s",
                        "suspend/a 0.5 s loop, its looping turned off 0.1 s in while suspended, ends at 0.25 to 0.6 s")
            if not sus.get(k, "").startswith("on time")]),
          (16, [], []))
    # The pan, which the framework has no question for: the engine's alone,
    # held to the left and right of the source as the listener hears it. It
    # was the source's x, held to [-1, 1], with the listener nowhere; it is
    # now where the equal-power pan places it, the azimuth in the listener's
    # frame over 90 degrees on macOS (the framework's old 3D mixer, which
    # m32run --alsound hears it through), elevation not heard -- a source at
    # (3, 0, -3) is at 45 degrees, half way, and one at screen point (300,
    # 200) at 90, hard right.
    pans = dict(re.findall(r"(?m)^  pan/(.+?): eng=(-?[\d.]+)$", out))
    check("the engine pans a source by where it is from the listener, not by its x",
          pans,
          {"listener at the origin, source at x 5": "1.00",
           "...source at x -5": "-1.00",
           "...source straight ahead": "0.00",
           "...source ahead and to the right": "0.50",
           "...source at screen point (300, 200)": "1.00",
           "listener at (1000, 0, 500), source two to its right": "1.00",
           "...source two ahead of it": "0.00",
           "...source two to its left": "-1.00",
           "...source at x 5, far to its left and ahead": "-0.70",
           "listener moved back to the origin, source still at x 5": "1.00",
           "relative, listener at (1000, 0, 500), source at (0, 0, -1)": "0.00",
           "...source at (3, 0, 0)": "1.00",
           "...made absolute again: (3, 0, 0) is far to the listener's left": "-0.70",
           "listener at the origin facing +x, source at z 5": "1.00",
           "...source straight ahead at x 5": "0.00",
           "...source at z -5": "-1.00",
           "listener facing -z again, source behind it at z 5": "0.00"})
    # The framework's limit on the voices a context plays at once, which the
    # engine keeps in one place (al_engine.mm's mayPlay), by the law in force:
    # on macOS 64, a play past it -1 with the source left initial, a paused
    # source holding its voice and a stopped one giving it back -- read on the
    # framework's side, so that the two cannot agree on no limit at all.
    limit = {k[len("limit/"):]: v for k, v in by.items() if k.startswith("limit/")}
    check("...and the engine plays as many sources at once as the framework, and no more",
          ({k: f == e for k, (f, e) in limit.items()},
           limit.get("70 mono sources played one at a time", ("",))[0]),
          ({"70 mono sources played one at a time": True, "...one paused, one not heard played": True,
            "...one stopped, and 50 ms later the one not heard played again": True},
           "refused from the 65th, 6 refused; 64 PLAYING, 6 INITIAL e=0 ce=0"))
    # What the engine's mixer renders: a voice for a source only while it
    # plays -- not for a pool of idle sources, whatever their Doppler shift
    # (each had a varispeed of 0.7 MB, and one running behind an idle player
    # cost a core as much as one behind a playing one: 64 at 1.5, 30 to 33% of
    # a core, measured), nor once it is paused, stopped or played out, asked
    # about or not, across a media services reset too.
    voices = dict(re.findall(r"(?m)^  voices/(.+?): eng=(\d+) rendered$", out))
    check("...a source's voice is rendered only while it plays",
          voices,
          {"32 idle sources heard at 1.1 for the listener's velocity": "0",
           "one of them played at a pitch of 1.5": "1",
           "...paused": "0",
           "...played on": "1",
           "...stopped": "0",
           "after a media services reset, the pool idle": "0",
           "...the pitched one played": "1",
           "...played out, its state asked (STOPPED)": "0",
           "played once at 1.1, moved every 20 ms and never asked, 1.5 s on": "0"})
    # And a rate stays a number at a float's edges: a source past what a
    # float's square holds is no shift, a pitch of 0 closing faster than sound
    # the framework's floor -- a hundredth of the mixer's rate over the
    # buffer's, 0.022 for a 22050 Hz sound into a 48 kHz mixer (0.020 at 44.1),
    # where the varispeed went no lower than 1/32 -- a NaN pitch one, as the
    # framework hears it, and a NaN gain silence.
    speed = dict(re.findall(r"(?m)^  speed/(.+?): eng=([\d.]+)$", out))
    floor = speed.pop("a pitch of 0 closing faster than sound", "")
    check("...and a rate stays a number at a float's edges, and goes down to the framework's floor",
          (speed, floor in ("0.022", "0.020")),
          ({"a source at z -1e20 closing at 1e20": "1.00",
            "a pitch of NaN, heard as the framework hears it": "1.00",
            "a gain of NaN, each side": "0.00",
            "a pitch of NaN closing faster than sound": "1.00",
            "a pitch of 0.1 closing at 0.99 of the speed of sound": "1.60",
            "a linear model's NaN rolloff, at 4 of ref 2 and max 10, each side": "0.71",
            # Taken now, as both frameworks take it (an iPhone 5 and macOS
            # 26.7): heard as no shift, and the mixer told numbers alone.
            "a listener's velocity of NaN, a source closing at a tenth of the speed of sound": "1.00"}, True))
    mem = dict(re.findall(r"(?m)^  memory (fw|eng): .*?; growth per cycle after the first (-?[\d.]+) MB$",
                          out))
    check("the engine keeps no more memory a screen than the framework, give or take a megabyte",
          ("fw" in mem and "eng" in mem,
           float(mem.get("eng", "99")) <= max(float(mem.get("fw", "0")), 0.0) + 1.0),
          (True, True))
    # A seek is a command to the mixer -- the voice told an entry and a frame
    # -- and costs nothing kept: after the second thousand the footprint grows
    # by under a quarter of a megabyte a thousand (measured: nothing, as the
    # framework's), and what the engine holds for the mixer's render side while
    # the source plays is a handful, nothing once it is gone. (A seek was a
    # buffer cut from the sound and scheduled on a player node; the first two
    # thousand kept 0.4 to 0.8 MB.)
    seeks = {f"{kind.strip()} {who}".strip(): grew for kind, who, grew in re.findall(
        r"(?m)^  seeks( on a stream)? (fw|eng): .*?; growth per thousand after the second (-?[\d.]+) MB", out)}
    held = re.findall(r"(?m)^  seeks(?: on a stream)? eng: .*; held while it plays (\d+); held once it is gone (\d+)$",
                      out)
    check("...and no more over six thousand seeks of a looping sound and of a stream, holding nothing once it is gone",
          (sorted(seeks), all(float(seeks.get(f"{kind}eng", "99")) <= max(float(seeks.get(f"{kind}fw", "0")), 0.0) + 0.25
                              for kind in ("", "on a stream ")),
           [int(playing) <= 8 for playing, gone in held], [gone for playing, gone in held]),
          (["eng", "fw", "on a stream eng", "on a stream fw"], True, [True, True], ["0", "0"]))
    # A stream's queue is handed to the mixer anew each time it changes, and
    # the queue it replaces is freed once the render side is done with it: two
    # thousand buffers through a queue of 32 keep a handful.
    long = re.search(r"(?m)^  held/a long stream: eng=(-?\d+)$", out)
    check("...and a long stream keeps a handful for the mixer's render side, not one for every buffer it played",
          (bool(long), 0 < int(long[1]) <= 16 if long else None), (True, True))
    eng = read_source("core/src/al_engine.mm")
    # What it makes with alloc is released; the build is without ARC. A
    # buffer's sound is the mixer's, given back to it.
    check("...because what it makes it releases: the sound, the source node and the engine",
          ("ios32_almix_sound_release(mix(), b.sound);" in eng,
           "ios32_almix_sound_release(mix(), it->second.sound);" in eng,
           "[w.node release];" in eng, "[w.engine release];" in eng),
          (True,) * 4)
    # What the harness cannot make happen: an engine that will not start for
    # no reason the system gave. A source that cannot be heard is stopped at
    # once, from a pause as from anywhere else -- unless the system is why (an
    # interruption, the background, an engine stopped under it), when it plays
    # on in the mixer, AL_PLAYING, to be heard once the engine runs (m32run
    # --alinterrupt has those). Every source is a voice of one mixer rendered by
    # one source node straight to the output: no player node, no varispeed, no
    # converter, nothing scheduled that a stopped engine could flush; and the
    # render block is the mixer's render side and nothing else.
    play = eng[eng.index("void SourcePlay(unsigned source) {"):]
    play = play[:play.index("\n}\n")]
    hear = eng[eng.find("void hear(Source& s) {"):] if "void hear(Source& s) {" in eng else ""
    hear = hear[:hear.find("\n}\n")]
    node = eng[eng.find("void connectSourceNode(bool again) {"):]
    node = node[:node.find("\n}\n")]
    block = node[node.find("AudioBufferList* out) {"):node.find("}];")]
    code = re.sub(r"//[^\n]*", "", eng)
    check("...a source the engine cannot play is stopped at once, and every source is a voice of one mixer",
          ("s->state = kPlaying;\n        hear(*s);" in play,
           "if (!ensureRunning()) {\n        if (!waiting()) return stopAtOnce(*s);" in play,
           "if (!ensureRunning()) {\n        if (!waiting()) return stopAtOnce(s);\n        markStalled();" in hear,
           [w for w in ("AVAudioPlayerNode", "AVAudioUnitVarispeed", "AVAudioConverter", "scheduleBuffer",
                        "mainMixerNode") if w in code],
           "[w.engine connect:w.node to:w.engine.outputNode format:f];" in node,
           re.findall(r"\b\w+\(", block), "[" in block.replace("mBuffers[", "")),
          # The render block zeroes a buffer list it was not made for and
          # otherwise only asks the mixer: no message, no allocation.
          (True, True, True, [], True, ["memset(", "ios32_almix_render("], False))
    # A seek is the voice told where to go, from the mixer's next render: not
    # a stop and a play, and nothing cut or scheduled.
    seek = eng[eng.index("void seek(Source& s, int64_t target) {"):]
    seek = seek[:seek.index("\n}\n")]
    check("...and a seek tells the voice where to go, taken up at the mixer's next render",
          ("ios32_almix_seek(mix(), static_cast<uint32_t>(s.voice), entry, (uint64_t)frame);" in seek,
           "quiet(" in seek or "ios32_almix_start(" in seek),
          (True, False))
    # Apple's extensions the lists name are answered on both backends, so that
    # a call through alcGetProcAddress's trap never stops a thread: on the
    # framework by the framework's own calls, on the engine by the engine;
    # presets and missing data or sizes answered by the bridge, since the
    # framework faults on some of those.
    al = read_source("core/src/bridge/al_bridge.mm")
    check("...and Apple's ASA and notification calls are answered on both backends, never handed a null",
          ('if (sym == "_alcASASetListener" || sym == "_alcASAGetListener" || sym == "_alcASASetSource" ||' in al,
           'if (sym == "_alSourceAddNotification" || sym == "_alSourceRemoveNotification") {' in al,
           "if (isAsaPreset(property) || !d || (size >= 4 && asaValueHangs(source, property, word))) e = AL_INVALID_VALUE;" in al,
           "else if (!d || !sp) e = AL_INVALID_VALUE;" in al,
           "alengine::ASASet(" in al and "alengine::SourceAddNotification(" in al,
           "void notificationNotDelivered(ALuint, ALuint, ALvoid*) {}" in al),
          (True,) * 6)


# The formats m32run --aldiff hands alBufferData that no OpenAL has: the
# unknown one and IMA4 of old, and those guests' loaders were seen to hand over
# in the A/B crawl of 2026-12-17 when a sound would not load.
_FORMATS_NONE_HAS = ("0x1234", "0", "0x4", "0xffffffff", "0x340ffa14", "0x1300")


@tier("local")
def check_a_format_no_openal_has_is_said_by_the_bridge_for_either_backend() -> None:
    """A sound in a format no OpenAL has is refused alike by both backends, and said by the bridge for both.

    The A/B crawl of 2026-12-17 flagged twelve apps as the engine failing
    where the framework did not: the engine had logged that a sound "is not
    one OpenAL reads", a line the crawl counts among the engine's failures.
    The framework had refused the very same calls with the same
    AL_INVALID_VALUE -- format 0, 4, -1, or a value never set, from loaders
    whose file AudioFile would not open or whose client format ExtAudioFile
    refused -- and said nothing. The engine answers as the framework does
    (m32run --aldiff's "buffer data/format 0" and the steps beside it, and
    the buffer as it was after a refused fill), in the framework's order: a
    buffer a source holds, handed format 0 or no bytes, is AL_INVALID_VALUE
    as the framework answers it, where the engine answered
    AL_INVALID_OPERATION. The line is the bridge's now, once a format a
    process for each backend, and the engine says nothing of its own.
    """
    print("\na format no OpenAL has: refused alike, said by the bridge for either backend")
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = _aldiff_run()
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    steps = dict((label, (fw, eng)) for label, fw, eng in
                 re.findall(r"(?m)^  (buffer data/(?:format |filled, then refused|a buffer attached, filled).*?): "
                            r"fw=(.*?) \| eng=(.*?)(?:  DIFF)?$", out))
    check("both backends refuse the formats guests' loaders handed over, and leave a filled buffer as it was,"
          " looking at the format and the bytes before at whether a source holds the buffer",
          sorted(steps.items()),
          sorted({
              "buffer data/format 0": ("e=0xa003 ce=0 | n=1 0; n=1 0; n=1 0; n=1 0 e=0 ce=0",) * 2,
              "buffer data/format 4": ("e=0xa003 ce=0 | n=1 0; n=1 0; n=1 0; n=1 0 e=0 ce=0",) * 2,
              "buffer data/format -1": ("e=0xa003 ce=0 | n=1 0; n=1 0; n=1 0; n=1 0 e=0 ce=0",) * 2,
              "buffer data/format 0x340ffa14, a value never set":
                  ("e=0xa003 ce=0 | n=1 0; n=1 0; n=1 0; n=1 0 e=0 ce=0",) * 2,
              "buffer data/filled, then refused in format 0":
                  ("e=0xa003 ce=0 | n=1 22050; n=1 16; n=1 1; n=1 4410 e=0 ce=0",) * 2,
              "buffer data/filled, then refused in format 0x4":
                  ("e=0xa003 ce=0 | n=1 22050; n=1 16; n=1 1; n=1 4410 e=0 ce=0",) * 2,
              "buffer data/filled, then refused in format 0xffffffff":
                  ("e=0xa003 ce=0 | n=1 22050; n=1 16; n=1 1; n=1 4410 e=0 ce=0",) * 2,
              "buffer data/a buffer attached, filled in format 0":
                  ("n=1 22050; n=1 16; n=1 1; n=1 44100 e=0xa003 ce=0",) * 2,
              "buffer data/a buffer attached, filled with no bytes":
                  ("n=1 22050; n=1 16; n=1 1; n=1 44100 e=0xa003 ce=0",) * 2,
          }.items()))
    said = re.findall(r"ios32: alBufferData of buffer \d+ in format (0x[0-9a-f]+|0), which no OpenAL has: "
                      r"the (framework|engine) refuses it", r.stderr)
    by = {(fmt, who): said.count((fmt, who)) for fmt, who in said}
    check("...the bridge says each such format once, for the framework and for the engine alike",
          sorted(by.items()),
          sorted({(fmt, who): 1 for fmt in _FORMATS_NONE_HAS for who in ("framework", "engine")}.items()))
    check("...and nothing says a sound is not one OpenAL reads, the line the A/B crawl counts as the engine failing",
          ("is not one OpenAL reads" in r.stderr + r.stdout,
           "is not one OpenAL reads" in read_source("core/src/al_engine.mm")),
          (False, False))


@tier("local")
def check_the_app_shares_the_aldiff_script_a_loud_buffer_ends_it_and_ios_guards_answer_as_macos() -> None:
    """The app runs m32run's --aldiff script; a loud buffer ends it; the bridge's iOS guards answer as macOS's framework.

    The engine is to become the default on iOS, and is to answer as iOS's own
    OpenAL does there; m32run asks only macOS's. So the app compiles the same
    script by including it, and when launched with IOS32_ALDIFF runs it in
    place of the launcher and writes every line to Documents/aldiff.txt, in a
    simulator or on a phone. Held here, on a Mac:

    - both reach the one script function;
    - every buffer the script hands either backend is read on its way, and a
      run with one loud byte (IOS32_ALDIFF_LOUD=1, the process made inaudible
      first) ends at it with exit status 3 before a backend has it (the
      bridge never enters that alBufferData) -- a
      simulator's sound is the Mac's, and a phone is in someone's hand; the
      guard is the script's alone, since m32run --alsound's Run hands sines;
    - the calls iOS's framework was measured to end the process on, which the
      bridge answers itself there, are answered as macOS's framework answers
      them: with IOS32_AL_IOS_GUARDS=1 the guards answer on a Mac too, the
      framework's column is the same in every step, and each kind of guard
      says, from the branch that decided, that it answered as many times as
      the script asks it -- so that one taken out or narrowed is a count
      short;
    - m32run --aldiff still runs the whole script.

    The app's own run is read on a simulator, as docs/audio.md says.
    """
    print("\nthe app shares the aldiff script, a loud buffer ends it, and the iOS guards answer as macOS's framework")
    probe = read_source("core/host/m32run/probe_aldiff.cpp")
    # As the files are, their includes not put back: read_source would put
    # the script itself where each of the two includes it.
    m32run = (ROOT / "core/host/m32run.cpp").read_text()
    runtime = (ROOT / "core/host/guest_runtime.mm").read_text()
    app = read_source("core/host/guest_runtime/aldiff_in_app.mm")
    header = read_source("core/host/guest_runtime.h")
    swift = read_source("ios32/Ios32App.swift")
    pbx = read_source("ios32.xcodeproj/project.pbxproj")
    alsound = read_source("core/host/m32run/probe_alsound.cpp")
    check("m32run and the app include the one script and call its one entry",
          ('#include "m32run/probe_aldiff.cpp"' in m32run,
           "return aldiff::run(img, memory, loader, aldiff_cycles);" in m32run,
           '#include "../m32run/probe_aldiff.cpp"' in app,
           "status = aldiff::run(img, memory, loader, s.cycles);" in app,
           probe.count("inline int run("),
           '#include "guest_runtime/aldiff_in_app.mm"' in runtime,
           "guest_runtime.mm in Sources" in pbx, "aldiff_in_app" in pbx),
          (True, True, True, True, 1, True, True, False))
    check("...the app's only when it is launched with IOS32_ALDIFF, and in place of the launcher",
          ('const char* v = getenv("IOS32_ALDIFF");' in app,
           "+ (BOOL)alDiffRequested;" in header, "+ (void)startAlDiff;" in header,
           "if Ios32Runtime.alDiffRequested() {\n                AlDiffView()\n            } else if " in swift
           and "            } else {\n                LauncherView()\n            }\n" in swift,
           ".onAppear { Ios32Runtime.startAlDiff() }" in swift),
          (True,) * 5)
    call = probe[probe.index("    uint32_t call(const char* sym"):]
    call = call[:call.index("\n    }\n")]
    run = probe[probe.index("inline int run(const Image& img"):]
    check("every buffer is read before either backend has it, in run() alone: --alsound's Run hands sines",
          (probe.count("al_.call("), call.find("mustBeSilence(sym);") < call.find("al_.call("),
           "if (!g_only_silence) return;" in probe, run.startswith(
               "inline int run(const Image& img, GuestMemory& memory, Loader& loader, int cycles) {\n"
               "    g_only_silence = true;"),
           "using aldiff::Run;" in alsound, "g_only_silence" in alsound),
          (1, True, True, True, True, False))
    check("...the app writes each line to Documents/aldiff.txt as it goes, ends with the count and done, and ends itself",
          ('[docs stringByAppendingPathComponent:@"aldiff.txt"]' in app,
           "dup2(fd, STDOUT_FILENO);" in app, "setvbuf(stdout, nullptr, _IONBF, 0);" in app,
           'printf("== aldiff done\\n");' in app,
           0 <= app.find("fsync(STDOUT_FILENO);\n        NSLog") < app.find("_exit(status == 0 ? 0 : 1);"),
           "cut short: %s" in app, '"no steps compared"' in app),
          (True,) * 7)
    check("...silent where it runs and awake while it does: the session Ambient, the phone kept from locking",
          ("[ses setCategory:AVAudioSessionCategoryAmbient error:&refused]" in app,
           "app.idleTimerDisabled = YES;" in app,
           "beginBackgroundTaskWithName:@\"ios32.aldiff\"" in app),
          (True, True, True))
    # An image with no code, as the app's bundle carries none -- with one
    # read-only page, which a step of the script looks for below its range and
    # a converted app's __TEXT gives m32run.
    check("...over an image of its own with no code and one read-only page, which a step looks for",
          ("const ImageSegment seg{h.vm_base, h.vm_size, end, 0, kProtRead, 0};" in app,
           "h.n_seg = 1;" in app,
           "if (r.memory_.isMapped(at) && !r.memory_.isWritable(at)) ro = at;" in probe),
          (True, True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    # A loud byte in the first buffer: the run ends at it, before a backend
    # has it, the process inaudible first all the same.
    loud = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--aldiff", "0"],
                          capture_output=True, text=True, timeout=300,
                          env={**os.environ, "IOS32_ALDIFF_LOUD": "1"})
    said = re.sub(r"\033\[[0-9;]*m", "", loud.stdout)
    # The bridge names each of its first 400 calls in the log as it is
    # entered: the run's last is the buffer's alGenBuffers, and its
    # alBufferData is never entered.
    check("a run with one loud byte ends at its buffer, exit 3, the process made inaudible first",
          (loud.returncode, "  silence: ProcessIsAudible set to 0 (status 0), reads 0\n" in said,
           bool(re.search(r"(?m)^== OpenAL: alBufferData of \d+ bytes at 0x[0-9a-f]+ in format 0x1101: "
                          r"a byte is not silence; the run ends here, before either backend has it$", said)),
           "fw=" in said),
          (3, True, True, False))
    check("...before either backend has it: the bridge never entered that alBufferData",
          ("ios32: al alGenBuffers" in loud.stderr, "ios32: al alBufferData" in loud.stderr),
          (True, False))
    # The guards on a Mac: every step's framework answer the same as without
    # them, and each guard said, from the branch that answered, as many times
    # as the script asks what it guards -- so that a guard taken out or
    # narrowed is a count short. The steps they answer are these.
    guarded = ["buffer data/alGetBufferf of a name that is none",
               "offsets/set while initial: AL_SAMPLE_OFFSET -1",
               "apple/ASA a name that is no source",
               "apple/ASA with no context",
               "ios guards/a negative offset by an integer, a source initial, playing, paused or stopped",
               "ios guards/AL_SAMPLE_OFFSET -1 on a source holding no buffer",
               *[f"ios guards/a negative offset by alSourcefv, a source {s}"
                 for s in ("initial", "playing", "paused", "stopped", "holding no buffer")],
               "ios guards/ASA sets with no context, of the listener and of a source",
               "offsets/-1 on a source holding no buffer",
               "buffer data/with no context current: a name that is none, asked",
               "close/with no device open: a name that is none, asked"]
    asked = {"alSourcei of a negative offset": 11, "alSourceiv of a negative offset": 3,
             "alSourcefv of a negative offset": 61,
             "alGetBufferf of a name that is no buffer": 3,
             "an ASA get with no context": 2, "an ASA set with no context": 2,
             "an ASA get of a name that is no source": 1, "an ASA set of a name that is no source": 1}
    plain = _aldiff_run()
    guards = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--aldiff", "0"],
                            capture_output=True, text=True, timeout=600,
                            env={**os.environ, "IOS32_AL_IOS_GUARDS": "1"})

    def fw(out: str) -> list[tuple[str, str]]:
        out = re.sub(r"\033\[[0-9;]*m", "", out)
        return re.findall(r"(?m)^  (.+?): fw=(.*?) \| eng=", out)
    a, b = fw(plain.stdout), fw(guards.stdout)
    answered: dict[str, int] = {}
    for kind in re.findall(r"ios32: AL ios guard: ([^,\n]+),", guards.stderr):
        answered[kind] = answered.get(kind, 0) + 1
    check("...and the bridge's iOS guards, on a Mac, answer every step as macOS's framework does, each as often as asked",
          (guards.returncode, len(a) == len(b) and len(a) > 700,
           [la for (la, x), (lb, y) in zip(a, b) if la != lb or x != y],
           [g for g in guarded if g not in dict(a)], answered,
           "ios32: AL ios guard:" in plain.stderr),
          (0, True, [], [], asked, False))
    out = re.sub(r"\033\[[0-9;]*m", "", plain.stdout)
    total = re.search(r"(?m)^== (\d+) steps, (\d+) DIFF$", out)
    diffs = re.findall(r"(?m)^  (.+?): fw=.*  DIFF$", out)
    check("...and m32run --aldiff still runs the whole script, each buffer silence, with no difference",
          (plain.returncode, "before either backend has it" in out, bool(total), sorted(set(diffs))),
          (0, False, True, []))


# iOS's framework's answers to m32run --aldiff's script, recorded in the iOS
# 27.2 simulator (its header says how, and what each class of step means), and
# how many of them the engine may leave uncopied -- each with a reason written
# there. The number only shrinks: a longer list is a change to it, said in the
# diff of this file.
_ALDIFF_IOS = ROOT / "tests/data/aldiff-ios-27.2.txt"
_ALDIFF_IOS_EXCLUDED_MOST = 9
# Steps iOS's framework has not been asked and the recording answers as
# macOS's framework does, for the reason it gives (class a): no more than this.
# The two of 2026-12-17 an iPhone 5 has answered since (class d, one of them
# otherwise than written); the one left is the current context's destroy,
# which the phone was asked of a second context alone.
_ALDIFF_IOS_ASSUMED_MOST = 1


@tier("local")
def check_the_engine_answers_as_ios_openal_does() -> None:
    """On iOS the AVAudioEngine backend answers as iOS's OpenAL does, held on a Mac against a recorded table.

    Guests run on iOS, where the framework a guest of the framework backend is
    answered by is iOS's, and it answers otherwise than macOS's in a sixth of
    the script's steps: another error for a name that is no source and with
    no context, alIsSource and alIsBuffer that raise nothing, an offset set
    before a play kept for that play and one set while paused or stopped kept
    nowhere -- what a game that seeks its music is told -- fewer
    extensions, no roger beep or distortion, other ranges, buffers never
    filled queued, a closed device's errors, and no second device while one
    is open -- a guest that opens its device again on a later screen and is
    given one makes a second context current and finds every source it had
    gone, and plays nothing. The engine answers by iOS's rules
    on iOS and by macOS's on a Mac (al_engine.mm, Rules); m32run chooses iOS's
    with IOS32_ALDIFF_LAW=ios, and the script's engine column is held here, step
    by step, to iOS's framework's column of the app's run in the simulator
    (tests/data/aldiff-ios-27.2.txt) -- a paused offset to within the script's
    60 ms clock -- but for the steps excluded there, each with its reason: a
    second context iOS's will not make current and its AUGraph error, a
    simulator answer the phone does not give, a stall that is a defect. And
    every step iOS's answers otherwise is one the engine answers otherwise by
    macOS's rules: what makes it pass is the rules, not the script.
    """
    print("\nthe engine backend answers as iOS's OpenAL does, by iOS's rules")
    engine = read_source("core/src/al_engine.mm")
    probe = read_source("core/host/m32run/probe_aldiff.cpp")
    check("the engine's answers that differ are its rules', chosen by one law, which m32run can choose",
          ("const Rules& law() { return iosLaw() ? kIOSRules : kMacRules; }" in engine,
           "if (engine && g_engine_law >= 0) alengine::SetIOSLawForTesting(g_engine_law);" in probe,
           'getenv("IOS32_ALDIFF_LAW")' in probe),
          (True, True, True))
    reasons: dict[str, str] = {}
    recorded: list[tuple[str, str, str]] = []
    for line in _ALDIFF_IOS.read_text().splitlines():
        if m := re.match(r"# reason ([\w-]+): (.+)$", line):
            reasons[m[1]] = m[2]
        elif line and not line.startswith("#"):
            cls, label, answer = line.split("\t", 2)
            recorded.append((cls, label, answer))
    classes = sorted({cls for cls, _, _ in recorded})
    excluded = [(cls[2:], label) for cls, label, _ in recorded if cls.startswith("x:")]
    check("...the recording's steps are each of a class it names, every one left uncopied with a reason written there,"
          " and no more of them than there were, nor more answered without asking iOS's framework",
          ([c for c in classes if c not in ("=", "ios", "m", "c", "d", "a", "~60") and not c.startswith("x:")],
           sorted({k for k, _ in excluded} - set(reasons)), len(excluded) <= _ALDIFF_IOS_EXCLUDED_MOST,
           len([1 for cls, _, _ in recorded if cls == "a"]) <= _ALDIFF_IOS_ASSUMED_MOST,
           len(recorded) > 800),
          ([], [], True, True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--aldiff", "0"],
                       capture_output=True, text=True, timeout=600,
                       env={**os.environ, "IOS32_ALDIFF_LAW": "ios"})
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    said = "  the engine answers by iOS's rules (IOS32_ALDIFF_LAW=ios)\n" in out
    if "== OpenAL: the framework and the engine backend" not in out:
        raise SystemExit(f"m32run --aldiff with iOS's rules failed:\n{out[-3000:]}\n{r.stderr[-3000:]}")
    out = out[out.index("== OpenAL: the framework and the engine backend"):]
    steps = re.findall(r"(?m)^  (.+?): fw=(.*?) \| eng=(.*?)(?:  DIFF)?$", out)
    check("m32run --aldiff ran the whole script with the engine by iOS's rules, nothing declined",
          (r.returncode, said, "declined:" in out, bool(re.search(r"(?m)^== \d+ steps, \d+ DIFF$", out))),
          (0, True, False, True))
    check("...and asks the steps the recording answers, in its order: a new step is to be asked of iOS's framework",
          [(a, b) for (_, a, _), (b, _, _) in zip(recorded, steps) if a != b][:3] or len(recorded) - len(steps),
          0)
    num = r"-?[0-9.]+(?:e[-+]?[0-9]+)?"
    times = re.compile(r"sec ({0}) sample ({0}) byte ({0}), as ints ({0}) ({0}) ({0})".format(num))

    # A ~60 step's offsets, each unit and its integer within the script's
    # 60 ms clock (kClockMs), in the recorded answer's own rate and frame;
    # the rest of the answer exactly.
    def same(cls: str, ios: str, eng: str) -> bool:
        if cls != "~60":
            return ios == eng
        a, b = times.search(ios), times.search(eng)
        if not (a and b) or times.sub("-", ios) != times.sub("-", eng):
            return False
        x, y = [float(v) for v in a.groups()], [float(v) for v in b.groups()]
        rate = x[1] / x[0] if x[0] > 0 else 0.0
        frame = x[2] / x[1] if x[1] > 0 else 0.0
        within = (0.060, 0.060 * rate, 0.060 * rate * frame)
        return rate > 0 and all(abs(x[i] - y[i]) <= within[i] for i in range(3)) and \
            all(abs(x[i + 3] - y[i + 3]) <= max(1.0, within[i]) for i in range(3))
    wrong = [label for (cls, label, ios), (_, _, eng) in zip(recorded, steps)
             if not cls.startswith("x:") and not same(cls, ios, eng)]
    check("...and answers every step as iOS's framework did but those left uncopied, each for its reason",
          wrong, [])
    # Every step iOS's answers otherwise than macOS's, the engine by macOS's
    # rules answers otherwise too (the script on a Mac, as
    # check_the_engine_answers_as_openal_does runs it): the rules are what
    # makes the steps above pass.
    # By position, as the steps above: some labels are asked twice.
    plain = re.sub(r"\033\[[0-9;]*m", "", _aldiff_run().stdout)
    mac = re.findall(r"(?m)^  (.+?): fw=.*? \| eng=(.*?)(?:  DIFF)?$", plain)
    ios_steps = [(cls, label, ios, mac[i] if i < len(mac) else ("", ""))
                 for i, (cls, label, ios) in enumerate(recorded) if cls in ("ios", "~60")]
    check("...and every step iOS's framework answers otherwise is one the engine answers otherwise by macOS's rules",
          (len(ios_steps) > 150, [label for cls, label, ios, (ml, me) in ios_steps
                                  if ml != label or same(cls, ios, me)]),
          (True, []))


# What an iPhone 5 on iOS 9.0.2 answered (tools/devprobe's fw.openal lines,
# 2026-12-19) to m32run --aldiff's steps that ask the same, written as the
# script writes the steps: what tests/data/aldiff-ios-27.2.txt is to say for
# each (class d), so that the recording cannot be changed to an engine's answer
# that is not the phone's. Each from the line named beside it.
_IPHONE5: dict[str, str] = {
    # fw.openal.names.alternating, .runs, .four
    "iphone 5/names: a source and a buffer made in turn, three times": "steps 1 1 1 1 1 e=0",
    "iphone 5/names: three sources, then three buffers": "steps 1 1 1 1 1 e=0",
    "iphone 5/names: four sources and four buffers at once": "steps 1 1 1 1 1 1 1 e=0",
    # fw.openal.names.alIsSource:aBuffersName, .aBuffersNameAsASource, .alIsBuffer:aSourcesName
    "iphone 5/names: a buffer's name asked of alIsSource, alSourceStop and alDeleteSources, a source's of alIsBuffer":
        "alIsSource 0 e=0, alSourceStop e=0xa003, alDeleteSources e=0xa003, still a buffer 1, alIsBuffer 0 e=0",
    # fw.openal.names.reuse.sources, .reuse.buffers
    "iphone 5/names: two sources deleted and two made": "deleted e=0, reused 0, from the highest 1 2",
    "iphone 5/names: two buffers deleted and two made": "deleted e=0, reused 0, from the highest 1 2",
    # fw.openal.listenerNaN.*
    "iphone 5/NaN and infinity: alListener3f AL_POSITION":
        "nanX e=0 read 0x3f800000 0x40000000 0x40400000 | nanAll e=0 read 0x3f800000 0x40000000 0x40400000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    "iphone 5/NaN and infinity: alListener3f AL_VELOCITY":
        "nanX e=0 read 0x7fc00000 0 0 | nanAll e=0 read 0x7fc00000 0x7fc00000 0x7fc00000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    "iphone 5/NaN and infinity: alListenerfv AL_POSITION":
        "nanX e=0xa003 read 0x3f800000 0x40000000 0x40400000 | nanAll e=0xa003 read 0x3f800000 0x40000000 0x40400000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    "iphone 5/NaN and infinity: alListenerfv AL_VELOCITY":
        "nanX e=0 read 0x7fc00000 0 0 | nanAll e=0 read 0x7fc00000 0x7fc00000 0x7fc00000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    "iphone 5/NaN and infinity: alListenerfv AL_ORIENTATION":
        "nanAt e=0xa003 read 0 0 0xbf800000 0 0x3f800000 0 | nanUp e=0xa003 read 0 0 0xbf800000 0 0x3f800000 0 | nanAll e=0xa003 read 0 0 0xbf800000 0 0x3f800000 0 | inf e=0 read 0x7f800000 0 0xbf800000 0 0x3f800000 0 | -inf e=0 read 0xff800000 0 0xbf800000 0 0x3f800000 0",
    "iphone 5/NaN and infinity: alSource3f AL_POSITION":
        "nanX e=0xa003 read 0x3f800000 0x40000000 0x40400000 | nanAll e=0xa003 read 0x3f800000 0x40000000 0x40400000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    "iphone 5/NaN and infinity: alSource3f AL_VELOCITY":
        "nanX e=0xa003 read 0x3f800000 0x40000000 0x40400000 | nanAll e=0xa003 read 0x3f800000 0x40000000 0x40400000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    "iphone 5/NaN and infinity: alSource3f AL_DIRECTION":
        "nanX e=0xa003 read 0x3f800000 0x40000000 0x40400000 | nanAll e=0xa003 read 0x3f800000 0x40000000 0x40400000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    "iphone 5/NaN and infinity: alSourcefv AL_POSITION":
        "nanX e=0xa003 read 0x3f800000 0x40000000 0x40400000 | nanAll e=0xa003 read 0x3f800000 0x40000000 0x40400000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    "iphone 5/NaN and infinity: alSourcefv AL_VELOCITY":
        "nanX e=0xa003 read 0x3f800000 0x40000000 0x40400000 | nanAll e=0xa003 read 0x3f800000 0x40000000 0x40400000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    "iphone 5/NaN and infinity: alSourcefv AL_DIRECTION":
        "nanX e=0xa003 read 0x3f800000 0x40000000 0x40400000 | nanAll e=0xa003 read 0x3f800000 0x40000000 0x40400000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0",
    # fw.openal.emptyFill.attached.null.0, .data.0, .null.100
    "iphone 5/a buffer of 100 bytes a source holds, filled with nothing":
        "null 0: e=0xa003 size n=1 100 | data 0: e=0xa003 size n=1 100 | null 100: e=0xa003 size n=1 100",
    # fw.openal.alcCreateContext:noDevice (its "ce", alcGetError(NULL))
    "iphone 5/alcCreateContext of no device": "context 0 e=0 ce=0xa004",
    # fw.openal.alGetString's 0x1234 and 0x1234.e
    "iphone 5/alGetString of an enum there is no string for": "null e=0xa002",
    # fw.openal.alcCreateContext:frequency22050 (current 1, size 3, all)
    "iphone 5/a context destroyed with none current, one made with ALC_FREQUENCY 22050 and made current: "
    "its attributes": "made 1 current 1, size n=1 3, all n=3 4103 22050 0",
    # fw.openal.names.newContext (sourceFromHighest, bufferFromHighest)
    "iphone 5/...its first names, a source and a buffer": "from the highest 1 2",
    # fw.openal.aldiff.bufferData: "a buffer attached, filled in format 0"
    # and "...filled with no bytes", the buffer as it was
    "buffer data/a buffer attached, filled in format 0": "n=1 22050; n=1 16; n=1 1; n=1 44100 e=0xa004",
    "buffer data/a buffer attached, filled with no bytes": "n=1 22050; n=1 16; n=1 1; n=1 44100 e=0xa003",
}


@tier("local")
def check_the_engine_answers_as_an_iphone_5_did() -> None:
    """The engine names, takes a listener's NaN and keeps a current context as an iPhone 5 did, and macOS's framework too.

    tools/devprobe asked an iPhone 5 on iOS 9.0.2 what the engine's rules had
    taken from the iOS 27.2 simulator (its fw.openal lines, 2026-12-19). It
    names sources and buffers from one count, from 2400, one after the other,
    never giving a name again, across contexts and devices -- the engine named
    each kind from 1, and a buffer's name was a source's; it takes a NaN in the
    listener's velocity and leaves its position as it was without a word by
    alListener3f -- the engine refused both; a buffer a source holds, handed
    format 0, is AL_INVALID_OPERATION, the holding looked at before the format
    -- the engine, by the simulator's table written as macOS's, said
    AL_INVALID_VALUE; a context made with an attribute list reads it back --
    the engine read none; alcCreateContext of no device leaves ALC_INVALID_VALUE
    and alGetString of an enum with no string AL_INVALID_ENUM -- neither
    backend did; and a current context it is asked to destroy stays, current --
    the engine dropped it, and the bridge deleted its sources on either
    backend. m32run --aldiff asks the same of both backends (`iphone 5/`),
    which check_the_engine_answers_as_openal_does holds to macOS's framework
    on a Mac and check_the_engine_answers_as_ios_openal_does to the
    recording's class d by iOS's rules. This holds the recording's class d to
    what the phone said (_IPHONE5), macOS's column to what macOS's framework
    was measured to answer by programs of its own -- so that the two backends
    cannot agree on nothing -- and what only the engine can be asked: what a
    session begins with.
    """
    print("\nthe engine answers as an iPhone 5 did")
    engine = read_source("core/src/al_engine.mm")
    code = re.sub(r"//[^\n]*", "", engine)
    check("one count names sources and buffers, from 2400, and a session starts it again",
          ("constexpr unsigned kFirstName = 2400;" in engine, code.count("unsigned name = w.next_name++;"),
           "w.next_name = kFirstName;" in code[code.index("void Reset() {"):],
           re.findall(r"next_(?:source|buffer)\b", code)),
          (True, 2, True, []))
    recorded = {}
    for line in _ALDIFF_IOS.read_text().splitlines():
        if line and not line.startswith("#"):
            cls, label, answer = line.split("\t", 2)
            recorded[label] = (cls, answer)
    check("the recording says what the iPhone 5 said, in class d, for every step it was asked",
          [label for label, said in _IPHONE5.items()
           if recorded.get(label, ("", ""))[0] != "d" or said not in recorded[label][1]],
          [])
    check("...and every class d step is one of them",
          sorted(label for label, (cls, _) in recorded.items() if cls == "d" and label not in _IPHONE5), [])
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    out = re.sub(r"\033\[[0-9;]*m", "", _aldiff_run().stdout)
    sessions = dict(re.findall(r"(?m)^  session/(.+?): eng=(.*)$", out))
    check("a session's first source and buffer are 2400 and 2401, the next session's too, and a device's attributes "
          "before any context are none, ALC_INVALID_VALUE by iOS's rules and nothing by macOS's",
          sessions,
          {"guest 1, its first source and buffer": "0x960 0x961",
           "guest 2, its first source and buffer": "0x960 0x961",
           "a device's attributes before any context, by iOS's rules": "size untouched ce=0xa004",
           "a device's attributes before any context, by macOS's rules": "size untouched ce=0"})
    fw = {label: f for label, f, e in re.findall(r"(?m)^  (iphone 5/.+?): fw=(.*?) \| eng=(.*?)(?:  DIFF)?$", out)}
    nan_mac = ("nanX e=0xa003 read 0x3f800000 0x40000000 0x40400000 | nanAll e=0xa003 read 0x3f800000 0x40000000 "
               "0x40400000 | inf e=0 read 0x7f800000 0 0 | -inf e=0 read 0xff800000 0 0 e=0 ce=0")
    check("...and macOS's framework answers the iPhone 5's steps as it was measured to: one count, a NaN velocity "
          "taken, alListener3f's NaN position refused, a source's NaN direction taken, the current context kept, "
          "the attributes read back",
          (len(fw),
           [fw.get("iphone 5/names: " + k, "") for k in ("a source and a buffer made in turn, three times",
                                                         "three sources, then three buffers",
                                                         "four sources and four buffers at once",
                                                         "two sources deleted and two made",
                                                         "two buffers deleted and two made")],
           fw.get("iphone 5/...its first names, a source and a buffer", ""),
           fw.get("iphone 5/NaN and infinity: alListener3f AL_VELOCITY", "")
           == _IPHONE5["iphone 5/NaN and infinity: alListener3f AL_VELOCITY"] + " e=0 ce=0",
           fw.get("iphone 5/NaN and infinity: alListener3f AL_POSITION", "") == nan_mac,
           fw.get("iphone 5/NaN and infinity: alSource3f AL_DIRECTION", "")
           == _IPHONE5["iphone 5/NaN and infinity: alListener3f AL_VELOCITY"] + " e=0 ce=0",
           fw.get("iphone 5/alcDestroyContext of the current context", ""),
           fw.get("iphone 5/a context destroyed with none current, one made with ALC_FREQUENCY 22050 and made "
                  "current: its attributes", "")),
          (23, ["steps 1 1 1 1 1 e=0 ce=0", "steps 1 1 1 1 1 e=0 ce=0", "steps 1 1 1 1 1 1 1 e=0 ce=0",
                "deleted e=0, reused 0, from the highest 1 2 e=0 ce=0",
                "deleted e=0, reused 0, from the highest 1 2 e=0 ce=0"],
           "from the highest 1 2 e=0 ce=0", True, True, True,
           "e=0 ce=0 | current 1, a source still 1 e=0 ce=0",
           "e=0 ce=0 | made 1 current 1, size n=1 3, all n=3 4103 22050 0 e=0 ce=0"))


# What m32run --alsound may still show between what the framework and the
# AVAudioEngine backend make heard, by scene: why, and what would remove it.
# The list only shrinks: a difference not in it fails, an entry that no longer
# differs fails until it is taken out, and _ALSOUND_MOST is how many there may
# be -- a longer list is a change to that number, said in the diff of this
# file. A scene that differs is heard twice by the probe, and differs here only
# if it differed both times.
_ALSOUND_KNOWN: dict[str, str] = {
    "distance/the default properties, at 4":
        "macOS's framework renders through the old 3D mixer (kAudioUnitSubType_3DMixer) and, while a "
        "source's distance properties are all the defaults, leaves that mixer's own curve in place: a "
        "power law of 7.8 dB a doubling (4^-1.3, -15.6 dB at 4) in a context whose model never changed -- "
        "and none, or a gain of up to +11.5 dB, after other models, depending on what its pooled buses were "
        "last told. iOS's framework renders through the spatial mixer and tells it the formula's curve "
        "(measured in the simulator), which the engine applies (-12 dB at 4) on both platforms. Not to be "
        "matched: the engine follows iOS here.",
}
# Two went with the mixer of the engine's own: a pitch
# under 1/32, which AVAudioUnitVarispeed went no slower than where macOS's
# framework goes to a hundredth of its mixer's rate over the buffer's -- the
# mixer reads a buffer at any step from a thousandth of a frame -- and a
# source's first rate other than one while it plays, which connected its
# player node to a varispeed and cost 25 to 45 ms of silence once in its
# life. The scene a varispeed at 1/32 made start 50 to 75 ms late is no longer
# let off its onset.
_ALSOUND_MOST = 1


@tier("local")
def check_the_engine_makes_heard_what_openal_makes_heard() -> None:
    """The AVAudioEngine backend makes heard what Apple's OpenAL makes heard, but for a written list.

    --aldiff plays silence and holds the answers; what it cannot hear is the
    sound. The engine panned a mono source by the sine of its direction and
    nothing else: nothing was quieter for being far, no cone, no Doppler, the
    pitch kept and not applied, a centred mono source 3 dB louder than the
    framework's and a source's gain held to AL_MIN_GAIN and AL_MAX_GAIN, which
    macOS's framework does not apply. m32run --alsound plays one script of
    scenes on both backends, each through an AlBridge of its own, and hears
    them -- the framework through its output capturer, the engine through a
    tap on its mixer, both in real time and after the listener's gain -- with
    the process made inaudible first and asked again before each scene:
    nothing is played unless it reads so, and nothing else is touched. Each
    scene prints the left and right levels, the dominant frequency, the onset,
    the length heard and the longest silence inside it on each backend, and
    DIFF beyond the tolerances. Then Apple's two 3D mixers rendered offline:
    the old one against what macOS's framework was heard to do, and the
    spatial mixer configured as iOS's OpenAL configures it (logged in the iOS
    simulator) against the engine's iOS arithmetic, scene by scene.
    """
    print("\nthe engine backend makes heard what OpenAL makes heard")
    probe = read_source("core/host/m32run/probe_alsound.cpp")
    run = probe[probe.index("inline int run("):]
    scene = probe[probe.index("    void scene(const std::string& label"):]
    scene = scene[:scene.index("\n    }\n")]
    # Inaudible before anything plays, read back, and nothing played
    # otherwise; asked again before each scene; nothing else touched.
    check("the probe makes its own process inaudible and reads it back before anything plays, and before each scene",
          ("kAudioHardwarePropertyProcessIsAudible" in probe,
           "AudioObjectSetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, sizeof zero, &zero)" in probe,
           "return st == noErr && back == 0;" in probe,
           run.index("if (!inaudible()) {") < run.index("runBoth(cpu, memory, nullptr)"),
           scene.index("if (const UInt32 a = audible(); a != 0) {") < scene.index('r_.call("_alSourcePlay", {s});'),
           "kAudioHardwarePropertyVolume" in probe or "kAudioDevicePropertyVolume" in probe
           or "kAudioHardwarePropertyDefaultOutputDevice" in probe),
          (True, True, True, True, True, False))
    # A change made while a scene plays is made once, by a latch, not in a
    # window of the clock a late turn skips on one backend only; and a scene
    # the capturer overflowed in is heard again.
    check("...a change during a scene is a latch, and an overflowed capture is heard again",
          (re.findall(r"ms >= \d+ && ms < \d+", probe), "if (available() >= kCapturerKeeps - 256) overflowed = true;" in probe,
           "if (ear_.overflowed && attempt == 0) {" in probe),
          ([], True, True))
    check("...the known differences each say why, and are no more than they were",
          ([k for k, why in _ALSOUND_KNOWN.items() if not why], len(_ALSOUND_KNOWN) <= _ALSOUND_MOST),
          ([], True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--alsound"],
                       capture_output=True, text=True, timeout=600, env=_heard_env())
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    if r.returncode != 0 or "== OpenAL: what the framework and the engine backend make heard" not in out:
        raise SystemExit(f"m32run --alsound failed:\n{r.stdout[-3000:]}\n{r.stderr[-3000:]}")
    out = out[out.index("== OpenAL: what the framework and the engine backend make heard"):]
    check("...it was inaudible from before the first sound to the end, and both ears heard the mix all the same",
          (re.findall(r"(?m)^  silence: ProcessIsAudible set to 0 \(status (-?\d+)\), reads (\d+)$", out),
           re.findall(r"(?m)^  silence: ProcessIsAudible reads (\d+) (?:after both|at the end)$", out),
           "silence: while inaudible the framework's capturer heard the sound and the engine's tap the sound" in out,
           "refused:" in out),
          ([("0", "0")], ["0", "0"], True, False))
    scenes = re.findall(r"(?m)^  ((?:pan|stereo|format|gain|distance|cone|pitch|doppler)/.+?): fw=(.*?) \| eng=(.*?)"
                        r"(  DIFF\((.*)\))?$", out)
    total = re.search(r"(?m)^== (\d+) scenes, (\d+) DIFF$", out)
    check("...no scene the capturer overflowed in twice", re.findall(r"(?m)^  overflowed twice: (.+)$", out), [])
    check("both backends heard the whole script",
          (bool(total), len(scenes) >= 60, len(scenes) == int(total[1]) if total else None),
          (True, True, True))
    diffs = {label: why for label, fw, eng, d, why in scenes if d}
    check("...every difference is a known one", sorted(set(diffs) - set(_ALSOUND_KNOWN)), [])
    check("...and every known one still differs: take it out of the list once it does not",
          sorted(set(_ALSOUND_KNOWN) - set(diffs)), [])
    # Where each starts a source: both in the first render after the play, so
    # each scene's onset is within a render period of the other's (the probe's
    # 15 ms) and their medians over every scene within 3 ms -- measured, 0 to
    # 1 ms apart, where the engine's player nodes started 25 to 45 ms after the
    # framework's mixer and the median was 32 ms later.
    onsets = re.search(r"(?m)^== the onset after the play, the median of (\d+) scenes: fw (-?[\d.]+) ms, "
                       r"eng (-?[\d.]+) ms$", out)
    check("...and the engine starts a source when the framework does, in the next render: the medians within 3 ms",
          (bool(onsets), int(onsets[1]) >= 50 if onsets else None,
           abs(float(onsets[2]) - float(onsets[3])) <= 3.0 if onsets else None),
          (True, True, True))

    def heard(text: str) -> tuple[float, float, float, float] | None:
        m = re.match(r"L (-?[\d.]+) R (-?[\d.]+) f ([\d.]+) at (-?[\d.]+) for ([\d.]+) gap ([\d.]+)$", text)
        return (float(m[1]), float(m[2]), float(m[3]), float(m[5])) if m else None

    fw = {label: heard(f) for label, f, e, d, why in scenes}
    eng = {label: heard(e) for label, f, e, d, why in scenes}

    def near(got, want) -> bool:
        tolerance = (0.35, 0.35, None, 15.0)  # dB, dB, Hz (1% or 2), ms
        return got is not None and all(
            w is None or abs(g - w) <= (tolerance[i] if tolerance[i] is not None else max(2.0, 0.01 * w))
            for i, (g, w) in enumerate(zip(got, want)))

    # And that the framework's side is what it was measured to be, so that two
    # backends agreeing on nothing do not pass: the centre at -3 dB (each side
    # -12.06 dBFS for a sine at -9.03), the pan linear in azimuth to 90
    # degrees, stereo not placed (its right side is at -12.13), the gain held
    # to one, the distance and cone formulas, the pitch held at 8 times the
    # mixer's rate over the buffer's, the Doppler shift, a pitch through the
    # mixer with a place. Levels in dBFS, the frequency in Hz, the length in
    # ms.
    S = -999.0
    want = {
        "pan/centre: a mono source at the listener": (-12.06, -12.06, 1000, 200),
        "pan/azimuth 30": (-15.05, -10.28, 1000, None),
        "pan/azimuth 90": (S, -9.03, 1000, None),
        "pan/azimuth 135": (-17.39, -9.73, 1000, None),
        "pan/elevation 60, at the right": (S, -9.03, 1000, None),
        "pan/relative (1, 0, 0), the listener facing +x: ahead": (-12.06, -12.06, 1000, None),
        "pan/pitch 2 at azimuth 45": (-17.39, -9.73, 2000, 200),
        "stereo/at x 10 with distance properties of its own, turned away in a cone": (-9.03, -12.13, 1000, None),
        "stereo/closing at a tenth of the speed of sound, pitch 2": (-9.03, -12.13, 2000, 100),
        "gain/2 at an inverse distance of 2 (0.5)": (-18.08, -18.08, 1000, None),
        "gain/0.1 with AL_MIN_GAIN 0.5": (-32.06, -32.06, 1000, None),
        "gain/the listener's 2": (-6.04, -6.04, 1000, None),
        "distance/AL_INVERSE_DISTANCE, ref 2 rolloff 0.5 max 10, at 15": (-21.60, -21.60, 1000, None),
        "distance/AL_LINEAR_DISTANCE, ref 2 rolloff 0.5 max 10, at 4": (-14.55, -14.55, 1000, None),
        "distance/AL_INVERSE_DISTANCE_CLAMPED, ref 0 rolloff 1 max 10, at 4": (-12.06, -12.06, 1000, None),
        "distance/AL_LINEAR_DISTANCE_CLAMPED, ref 1 rolloff 0 max 10, at 4": (-12.06, -12.06, 1000, None),
        "cone/turned 45": (-22.14, -22.14, 1000, None),
        "cone/turned 180": (-30.10, -30.10, 1000, None),
        "cone/relative at (2, 0, 0), the listener facing +x, pointed at it in the world's axes":
            (-18.08, -18.08, 1000, None),
        "pitch/2": (-12.06, -12.06, 2000, 200),
        "pitch/10, of a 44.1 kHz sound": (None, None, 8707, None),
        "pitch/20, of a 22050 Hz sound": (None, None, 17414, None),
        "pitch/2, then 1 from 0.05 s and 2 again from 0.25 s": (None, None, 1000, 300),
        "doppler/the source closing at a tenth of the speed of sound": (-32.06, -32.06, 1111.1, None),
        "doppler/relative and still, the listener closing at a tenth": (None, None, 1100, None),
        "doppler/closing faster than sound": (None, None, 8707, None),
        "doppler/from the right, closing at a tenth": (S, -29.05, 1111.1, None),
        "doppler/closing at a tenth, Doppler velocity 2": (None, None, 1111.1, None),
        "doppler/at x 10 moving across": (S, -29.05, 1000, None),
        # The shift held to 16: 0.1 times 100 is 1.6.
        "doppler/pitch 0.1, closing at 0.99 of the speed of sound": (-32.06, -32.06, 1600, 125),
        "distance/AL_EXPONENT_DISTANCE_CLAMPED, ref 2 rolloff 0.5 max 10, at 4": (-15.06, -15.06, 1000, None),
        # A low pitch played out while its state is asked every 5 ms, heard
        # to its end.
        "pitch/0.5, of 0.05 s, its state asked every 5 ms": (-12.06, -12.06, 500, 100),
        "pitch/0.25, of 0.05 s, its state asked every 5 ms": (-12.06, -12.06, 250, 200),
        "pitch/0.1, of 0.02 s, its state asked every 5 ms": (-12.06, -12.06, 100, 200),
        "pitch/1/32, of 0.01 s, its state asked every 5 ms": (-12.06, -12.06, 31.25, 320),
        # NaN, which the framework takes for most properties: a NaN gain is
        # silence and the source beside it, at 1500 Hz, is heard (a NaN volume
        # on a node leaves the others alone, measured, but is no answer); a NaN cone
        # outer gain is dropped, the 0.25 before it kept; a NaN listener's gain
        # leaves the one before it; a NaN Doppler factor is no shift.
        "gain/NaN, with another source at the right": (S, -9.03, 1500, None),
        "cone/outer gain 0.25 and then NaN, turned 180, with another source at the right": (-30.12, -9.00, 1500, None),
        "gain/the listener's NaN, after 0.5": (-18.08, -18.08, 1000, None),
        "doppler/a Doppler factor of NaN, closing at a tenth": (-32.06, -32.06, 1000, None),
    }
    check("...and the framework's side is what it was measured to make heard, not an agreement on nothing",
          [k for k, w in want.items() if not near(fw.get(k), w)], [])
    check("...and so is the engine's",
          [k for k, w in want.items() if not near(eng.get(k), w)], [])
    # The end of a low pitch is the varispeed's to make heard after its player
    # has handed it the last frame -- some 64 frames of the input, 14 ms at
    # 0.1 and 48 at 1/32 -- and a bypass when the source was found played out,
    # its state asked, cut it off: 5 and 27 ms short of the framework's, where
    # it is now as long or a few ms longer.
    polled = [label for label, *_ in scenes if label.endswith("its state asked every 5 ms")]
    check("...and a low pitch whose state is asked every 5 ms is heard to its end, not cut short when it is found played out",
          (len(polled), [k for k in polled if fw.get(k) and eng.get(k) and eng[k][3] < fw[k][3] - 3]),
          (4, []))
    # And what it makes silence: a NaN cone outer angle outside the inner
    # cone, a NaN reference distance (the distance held to it is no number).
    silent = ["cone/outer angle NaN, turned 180", "distance/a reference distance of NaN, at 4"]
    heard_raw = {label: (f, e) for label, f, e, d, why in scenes}
    check("...and both make silence of a NaN cone angle outside the cone and a NaN reference distance",
          {k: heard_raw.get(k) for k in silent}, {k: ("silent", "silent") for k in silent})
    # The framework renders through the old 3D mixer on macOS -- its pan law
    # and its default distance curve are that unit's, rendered offline -- and
    # the engine's iOS law, heard through its tap, is the spatial mixer's.
    mixer = re.findall(r"(?m)^  (mixer|ios law)/(.+?): (3dmx|3dem)=(.*?) \| (fw|eng)=(.*?)(  DIFF)?$", out)
    check("...the framework is heard as the old 3D mixer renders, and the engine's iOS law as the spatial mixer does",
          (len([m for m in mixer if m[0] == "mixer"]), len([m for m in mixer if m[0] == "ios law"]),
           [f"{m[0]}/{m[1]}" for m in mixer if m[6]], bool(re.search(r"(?m)^== 0 mixer DIFF$", out))),
          (4, 3, [], True))
    # iOS's framework, as logged in the iOS simulator, is the spatial mixer
    # told the true azimuth and elevation, the distance, the gain and cone in
    # dB, AL_MIN_GAIN and AL_MAX_GAIN, the pitch times the Doppler shift, the
    # distance curve and {ref, max, A}, and the listener's gain: that unit on a
    # Mac, configured so and rendered offline, against the engine's iOS
    # arithmetic in each scene -- the pan, inside the reference distance,
    # straight up and down, every model, the gain bounds, the cone, the rate's
    # ends. And the simulator's own renders, written down: the same numbers.
    ios = {label: (fl, fr, frate, el, er, erate, d) for label, fl, fr, frate, el, er, erate, d in re.findall(
        r"(?m)^  ios/(.+?): 3dem=L (-?[\d.]+) R (-?[\d.]+) rate ([\d.]+) \| eng=L (-?[\d.]+) R (-?[\d.]+) rate ([\d.]+)"
        r"(  DIFF)?$", out)}
    simulator = {  # iOS 27.2 simulator, the spatial mixer as the framework set it, rendered offline
        "near, azimuth 90 at 0.5 (ref 1)": ("-9.03", "-1.38"),
        "near, azimuth 90 at 0.1 (ref 1)": ("-3.93", "-2.66"),
        "near, azimuth 30 at 0.5 (ref 1)": ("-6.32", "-1.55"),
        "pan, azimuth 15": ("-6.02", "-1.25"),
        "pan, azimuth 30": ("-11.74", "-0.30"),
    }
    check("...and the engine's iOS arithmetic is the spatial mixer told what iOS's framework tells it, scene by scene",
          (len(ios) >= 70, [k for k, v in ios.items() if v[6]], bool(re.search(r"(?m)^== 0 ios DIFF$", out)),
           {k: (ios[k][0], ios[k][1]) for k in simulator if k in ios},
           (ios.get("pitch 0", ("",) * 6)[2], ios.get("pitch 20", ("",) * 6)[2],
            ios.get("closing faster than sound", ("",) * 6)[2], ios.get("straight up", ("",) * 6)[:2])),
          (True, [], True, simulator, ("0.100", "10.000", "10.000", ("-6.02", "-999.00"))))
    # Straight up is hard left wherever the framework hands the mixer exactly
    # 90, which is wherever the length rounds to the height (a horizontal part
    # of 4e-4 of it, not 5e-4: logged in the simulator); straight down is the
    # azimuth's (-89.9999847, never -90); a source at the speed of sound over a
    # Doppler factor of 5.1 is the framework's 16 times its pitch, though the
    # speed less the factor times that is 3e-5 in floats; NaN and infinity as
    # the framework hands them on and the mixer refuses them; a distance past
    # what a float holds, the mixer's 10000 and so the maximum.
    check("...including the edges: straight up and down, the speed of sound in floats, NaN",
          (ios.get("straight up, the horizontal part 4e-4 of the height", ("",) * 6)[:2],
           ios.get("nearly straight up, the horizontal part 5e-4 of the height", ("",) * 6)[:2],
           ios.get("straight down, a millionth to the right", ("",) * 6)[:2],
           ios.get("pitch 0.5, closing at the speed of sound over a Doppler factor of 5.1", ("",) * 6)[2],
           ios.get("ref 1 rolloff 1 max 10, at z -1e20 (a length past a float)", ("",) * 6)[:2],
           len([k for k in ios if "NaN" in k or "infinity" in k])),
          (("-0.00", "-999.00"), ("-3.01", "-3.01"), ("-999.00", "-0.00"), "8.000", ("-23.01", "-23.01"), 13))
    eng_src = read_source("core/src/al_engine.mm")
    # Logged in the simulator: the shift held to 16 short of the speed of
    # sound too (0.9 of it is 10, 0.99 is 16); a source along a pitched,
    # rolled or turned listener's up vector hard left where the framework
    # handed the mixer 90, by its azimuth where it handed it 89.97.
    check("...and the shift is held to 16, and a tilted listener's overhead is where the framework puts it",
          tuple(ios.get(k, ("",) * 6)[i] for k, i in (
              ("pitch 0.5, closing at 0.9 of the speed of sound", 2),
              ("pitch 0.5, closing at 0.99 of the speed of sound", 2),
              ("pitch 0.1, closing at 0.99 of the speed of sound", 2),
              ("listener pitched up 30, the source at 3 times its up", 1),
              ("listener pitched up 30, the source at 3 up and 3e-4 of that ahead", 1),
              ("listener rolled 20, the source along its up", 1),
              ("listener pitched 30 and turned 40, the source at 3 times its up", 1),
              ("listener pitched -50, the source along its up", 1))),
          ("5.000", "8.000", "1.600", "-999.00", "-12.55", "-999.00", "-999.00", "-999.00"))
    # The engine's side of it: what is heard of a source worked out as the
    # framework's mixer works it out, by the law of the platform's mixer (iOS's
    # chosen on a Mac only by the probe), and told to its voice as two gains and
    # a rate the mixer ramps to; the rate's range each law's own, with no floor
    # of a varispeed's; the shift held to 16.
    apply = eng_src[eng_src.index("void applyHeard(Source& s) {"):]
    apply = apply[:apply.index("\n}\n")]
    check("...because the engine computes what the framework's mixer does, and tells the mixer the result",
          ("constexpr float kPanSpanMac = 90.0f, kPanSpanIOS = 45.0f;" in eng_src,
           "ios32_almix_params(mix(), static_cast<uint32_t>(s.voice), h.left, h.right, h.rate, h.own);" in apply,
           "const float lo = ios ? 0.1f : (float)(0.01 * mixer / own);" in eng_src,
           "const float hi = ios ? 10.0f : (float)(8.0 * mixer / own);" in eng_src,
           "1.0f / 32.0f" in eng_src,
           "for (auto& [name, s] : w.sources) applyHeard(s);\n    revive(true);" in eng_src,
           "if (param == kConeOuterGain && !(value <= 1.0f)) return;" in eng_src,
           "if (std::isfinite(value) && !(value < 0.0f)) cur().listener.heard = value;" in eng_src,
           "if (toward >= top) return INFINITY;" in eng_src,
           "std::sqrt(x * x + y * y + z * z) == y" in eng_src,
           "shift = std::min(shift, 16.0f);" in eng_src),
          (True, True, True, True, False, True, True, True, True, True, True))


@tier("local")
def check_the_engine_renders_offline_sample_for_sample() -> None:
    """The engine backend's host path, rendered offline through AVAudioEngine's manual mode, is right to the frame.

    Every playing source is a voice of the engine's own mixer
    (rust/crates/ios32-almix), rendered by one AVAudioSourceNode connected
    straight to the engine's output. m32run --almix makes the engine in
    AVAudioEngine's offline manual rendering mode -- nothing reaches a device,
    every frame is rendered when the probe asks, through the engine's own
    graph -- and holds what the guest's calls make of it, through the bridge,
    to the frame, at 512, 1024 and 2048 frames a render (a phone's IO period
    is 1024 frames at 48 kHz, measured on one: the onset and the offsets are
    to hold there too). A source starts in the first frame of the render after
    its play (its player node started 25 to 45 ms late, and the offsets read
    behind the clock on a phone); a sound at the output's rate is its own
    samples; AL_SAMPLE_OFFSET is a render's frames on each render; a loop wraps
    on its sample; a stream counts each buffer processed in the render its end
    is passed in, and a looping queue goes round whole, as the framework's do
    (a queue did not loop); a queue of mixed formats plays every buffer at the
    first's rate, as both frameworks do, each in its own channels; a play is
    not ramped in (its first frame is a cosine's peak); a stop, a pause, a
    resume, a restart and a delete leave no step larger than the sound's own (a
    stop of a node behind a varispeed left a click of -12 dBFS), nor does a
    seek told with a stop or a pause before one render (the stop or the pause
    was a cut: the seek had cleared what said the voice was heard), nor the
    engine stopped and started again by a change of configuration (the voices
    came back at full level mid-wave); a play again with no voice free -- the
    mixer's 256 taken within one render -- answers -1 and leaves the source
    playing on and stopping when it ends (it said AL_PLAYING for ever, silent);
    a seek is read as the old offset until the next render and lands on its
    frame.
    """
    print("\nthe engine renders offline sample for sample")
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--almix"],
                       capture_output=True, text=True, timeout=300, env=_heard_env())
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    said = {(int(n), label): value for n, label, value in re.findall(r"(?m)^  almix/(\d+)/(.+?): (.*)$", out)}
    check("the probe ran to its end at three sizes of render", (r.returncode, "== almix done" in out,
                                                              sorted({n for n, _ in said})), (0, True, [512, 1024, 2048]))
    clean = "no step larger than the sine's own"
    want = {
        "the engine renders offline": "yes",
        "the onset, the first frame heard of the render after the play": "0",
        "a stereo 16-bit sound at the output's rate": "exact, then silence",
        "AL_SAMPLE_OFFSET after each render, a sound at 48000": "a render's frames on each time, exactly",
        "AL_SAMPLE_OFFSET after each render, a sound at 24000": "a render's frames on each time, exactly",
        "a looping sound": "exact; its offset goes round with it, exactly",
        "a stream of four": "exact; each processed the render its end is passed in: yes; then STOPPED",
        "a looping queue": "goes round whole, processed and offset within the lap: yes",
        "a queue of mono 16-bit at 48000, stereo 16-bit at 24000 and mono 8-bit at 12000": "exact; then silence",
        "the start of a cosine": "its first frame at full level, not ramped",
        "a stop mid-sine": clean,
        "a pause mid-sine": clean,
        "a resume mid-sine": "on from where it paused, " + clean,
        "a seek and a stop in one render": "heard falling, " + clean,
        "a seek and a pause in one render": "heard falling, " + clean,
        "after a change of configuration mid-sine": "rendering again, in from silence, " + clean,
        "after a change of format mid-sine": "rendering again, in from silence, " + clean,
        "a play again mid-sine (a restart)": "no step larger than two sines' own",
        "a delete mid-sine": clean,
        "a play with no voice free": "-1, PLAYING, heard, then STOPPED",
        "every render made": "yes",
    }
    for n in (512, 1024, 2048):
        check(f"...at {n} frames a render, every answer to the frame",
              {k: said.get((n, k)) for k in want if said.get((n, k)) != want[k]}, {})
        check(f"...and a seek is the old offset until the next render, then lands on its frame ({n})",
              said.get((n, "a seek to frame 12345")),
              f"the offset before the next render the old one; that render exact; then {12345 + n}")


@tier("local")
def check_a_context_made_current_once_is_taken_off_its_device_before_it_goes() -> None:
    """A context another has replaced as current is made current and then none before it is destroyed.

    Apple's OpenAL puts a context's render notification on its device when the
    context is made current, and takes it off only when that context is
    followed by no context. A second context made current, the first made
    current again and the second destroyed left the second's notification on
    the device, and the IO thread wrote into the freed context at its next
    render: a heap corruption that, without libgmalloc, killed the process a
    while later somewhere else (once in the runtime's weak table). The bridge
    made the same sequence itself, deleting a context's sources in it and
    going back. m32run --alvisit runs the sequence through the bridge on the
    framework under libgmalloc: twenty rounds survive, and the old way
    (IOS32_AL_DESTROY_DETACH=0) dies by the signal -- ten runs of one round
    and ten of three all died by SIGSEGV, so three rounds is the margin.
    """
    print("\na context made current once is taken off its device before it goes")
    import signal
    from pathlib import Path
    src = read_source("core/src/bridge/al_bridge.mm")
    ds = src[src.index('if (sym == "_alcDestroyContext") {'):]
    ds = ds[:ds.index('if (sym == "_alcMakeContextCurrent") {')]
    check("on the framework a context made current once is made current, then none, destroyed, "
          "and the one that was current made current again",
          ("const bool detach = !g_engine_backend && destroyDetaches() && was != c;" in ds,
           # Not a context the backend has just taken, which it would fault
           # on: see the current context's destroy, below.
           "const bool visit = !taken && !g_engine_backend && (!detach || held || visited_contexts_.count(c));" in ds,
           ds.index("alcMakeContextCurrent(nullptr)") < ds.index("alcDestroyContext(c);")
           < ds.index("if (was) alcMakeContextCurrent(was);"),
           "if (made && now) visited_contexts_.insert(now);" in src,
           'getenv("IOS32_AL_DESTROY_DETACH")' in src,
           "`IOS32_AL_DESTROY_DETACH=0`" in (ROOT / "docs/debugging.md").read_text()),
          (True,) * 6)
    check("...and the guest's pending errors are kept across it",
          ("const bool keep_alc = detach && visit && device && !alc_error_;" in ds,
           "const ALCenum alc_own = keep_alc ? alcGetError(device) : 0;" in ds,
           "const ALenum own = was ? AL_GetError() : 0;" in ds),
          (True, True, True))
    # The current context is not destroyed by either framework or the engine
    # (an iPhone 5, the iOS 27.2 simulator, macOS 26.7): the backend is asked,
    # and while it has the context current nothing is let go of -- its token
    # and its sources stay, before anything is visited or deleted; one the
    # backend took after all is visited and destroyed no more.
    current = ("bool taken = false;\n        if (AL_cGetCurrentContext() == c) {\n            AL_cDestroyContext(c);\n"
               "            if (AL_cGetCurrentContext() == c) return true;\n            taken = true;\n        }")
    check("...and the current context is handed to the backend, and kept with its sources while it stays current",
          (current in ds, ds.index(current) < ds.index("live_contexts_.erase(c);") if current in ds else False,
           ds.index(current) < ds.index("AL_DeleteSources(1, &name);") if current in ds else False,
           "if (!gone && !taken) {" in ds),
          (True, True, True, True))
    gmalloc = Path("/usr/lib/libgmalloc.dylib")
    check("libgmalloc is there to run the probe under", gmalloc.exists(), True)
    if not gmalloc.exists():
        return
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    env = dict(os.environ, DYLD_INSERT_LIBRARIES=str(gmalloc))
    env.pop("IOS32_AL_DESTROY_DETACH", None)
    new = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--alvisit", "20"],
                         capture_output=True, text=True, errors="replace", env=env, timeout=120)
    out = new.stdout[new.stdout.find("== OpenAL: a context destroyed"):]
    check("under libgmalloc twenty rounds through the bridge survive",
          (new.returncode, "  survived" in out), (0, True))
    check("...and the guest reads afterwards what it read before: the context, alGetError, alcGetError",
          re.findall(r"(?m)^  (the first context is current after the destroy: \d|"
                     r"alGetError after it: \S+|alcGetError after it: \S+)$", out),
          ["the first context is current after the destroy: 1", "alGetError after it: 0xa001",
           "alcGetError after it: 0xa002"])
    old = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--alvisit", "3"],
                         capture_output=True, text=True, errors="replace",
                         env=dict(env, IOS32_AL_DESTROY_DETACH="0"), timeout=120)
    check("...and the old way (IOS32_AL_DESTROY_DETACH=0) dies by the signal on the IO thread",
          (old.returncode in (-signal.SIGSEGV, -signal.SIGBUS), "  survived" in old.stdout),
          (True, False))


@tier("local")
def check_a_device_closed_with_its_context_current_is_given_back() -> None:
    """A device closed while its context is current is closed, and nothing writes into what it freed.

    Apple's OpenAL closes a device that still holds buffers and contexts and
    answers ALC_TRUE, its current context included -- and a destroy of a
    context that had been current wrote into freed memory from the IO thread
    (see the check above). m32run --alclose closes, through the bridge, a
    device whose context is current and whose source plays, twenty rounds on
    each backend under libgmalloc, and makes the calls a guest makes next with
    the context it thinks it has. Measured: both survive, so the bridge needs
    no guard here, and both answer the same: the close ALC_TRUE, no context
    current afterwards, no AL error, ALC_INVALID_DEVICE for the closed
    device's alcGetError, and AL_INVALID_ENUM's 0xA002 for an AL call made
    after it, as for any call with no context.
    """
    print("\na device closed with its context current is given back")
    from pathlib import Path
    gmalloc = Path("/usr/lib/libgmalloc.dylib")
    check("libgmalloc is there to run the probe under", gmalloc.exists(), True)
    if not gmalloc.exists():
        return
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    env = dict(os.environ, DYLD_INSERT_LIBRARIES=str(gmalloc))
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--alclose", "20"],
                       capture_output=True, text=True, errors="replace", env=env, timeout=300)
    out = r.stdout[r.stdout.find("== OpenAL: a device closed"):]
    check("under libgmalloc twenty rounds on each backend survive", (r.returncode, "  survived" in out), (0, True))
    said = dict(re.findall(r"(?m)^  (fw|eng): (.*)$", out))
    check("...and both backends answer as the framework does",
          (said.get("fw"), said.get("eng") == said.get("fw")),
          ("closed 0x1, current afterwards none, alGetError 0, alcGetError 0xa001; alSourceStop then 0xa002; "
           "the context destroyed then 0xa002", True))


# The scenarios m32run --alinterrupt runs, each an event and one of the era's
# ways of answering it, and the ones of them that last with a context current
# to read in while they do.
_ALINTERRUPT_SCENARIOS = [
    "an interruption, the engine stopped, the guest doing nothing",
    "an interruption, the engine stopped, no context current, then the session and the context",
    "an interruption, the engine stopped, no context current and suspended, then the context and process",
    "an interruption, the engine stopped, process at the end",
    "an interruption, the engine paused, the guest doing nothing",
    "an interruption, the engine paused, no context current, then the session and the context",
    "an interruption the other thread notices first, the guest doing nothing",
    "an interruption whose end does not say to resume, the guest doing nothing",
    "an interruption, the app made active over other audio, the guest doing nothing",
    "an interruption whose resumption is refused, the guest doing nothing",
    "a change of configuration, the guest doing nothing",
    "a change of configuration the other thread notices first, the guest doing nothing",
    "a change of configuration to a new format, the guest doing nothing",
    "a change of configuration whose starts are refused, the guest doing nothing",
    "a second change of configuration while the sources are handed back, the guest doing nothing",
    "the media services reset, the guest doing nothing",
    "the background, the guest doing nothing",
    "the background, no context current, then the session and the context",
    "a stop nothing announces, the guest doing nothing",
]
_ALINTERRUPT_READ_WHILE_IT_LASTS = [
    "an interruption, the engine stopped, the guest doing nothing",
    "an interruption, the engine stopped, process at the end",
    "an interruption, the engine paused, the guest doing nothing",
    "an interruption the other thread notices first, the guest doing nothing",
    "an interruption whose end does not say to resume, the guest doing nothing",
    "an interruption, the app made active over other audio, the guest doing nothing",
    "an interruption whose resumption is refused, the guest doing nothing",
    "the background, the guest doing nothing",
]
# What the engine reads as while it waits off its nodes for what may start it.
_ALINTERRUPT_WAITING = "the engine not running, the loop PLAYING still, the stream PLAYING still"


@tier("local")
def check_the_engine_survives_what_the_system_does_to_audio() -> None:
    """Every source on the engine backend goes on from where it stood after an interruption, a change of configuration, a reset or the background.

    An interruption -- a call, Siri, an alarm, another app taking the session
    -- and a change of route or format stop AVAudioEngine, and a stopped
    engine flushes every node and calls every completion handler of what it
    flushed (measured on macOS 26.7, for every callback type; a pause flushes
    nothing). The engine backend counted every queued buffer processed, a
    stream said AL_STOPPED and the guest's refill loop ended, and nothing
    started the engine again: after one Bluetooth connect a game was silent
    for good. m32run --alinterrupt does to the engine what the system does --
    -stop or -pause, the change of configuration posted for real, each other
    notification queued as its observer queues it, from a thread of its own --
    with a looping sound, a stream in its second buffer, a paused source and a
    played-out one in the current context, and each of the era's ways of
    answering: nothing at all; no context current, then the session and the
    context; that with alcSuspendContext and alcProcessContext; process alone.
    Another thread asks the engine for every source's state, processed count
    and offset, held across the stop and the notice where the notice's own
    path is the question, and the whole probe has a timeout: a lock taken the
    wrong way round hangs it. What it is held to is the framework's rule,
    measured by --aldiff: a source whose context is not rendered stands still,
    AL_PLAYING, and goes on from there.

    And the review's: a stop a guest's question finds before the system's
    notice is answered starts nothing until it is (a poll restarted the
    engine over Siri or a call, and before a change of configuration was
    answered); a refused start is not tried again by every alcProcessContext
    (sixty a second); an interruption's end that does not say to resume, and
    becoming active over another app's audio -- the user's music started from
    Control Center -- start nothing, and a refused start at an end puts the
    interruption back; a second change of configuration while the sources are
    handed back leaves them waiting, not stopped with every buffer processed;
    a seek just before a stall stands at its target; and a stall answered late
    is not carried through the wait.
    """
    print("\nthe engine survives what the system does to audio")
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--alinterrupt", "10"],
                       capture_output=True, text=True, errors="replace", timeout=400)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("== OpenAL on the engine: what the system does to audio"):]
    answers = re.search(r"(?m)^  the system's answers: (\d+), off the engine's queue (\d+)$", out)
    check("the probe ran to its end, another thread inside the engine all the while, every answer on the engine's queue",
          (r.returncode, "  survived" in out, "declined:" in out,
           int((re.search(r"(?m)^  the other thread's calls: (\d+)$", out) or [0, "0"])[1]) > 1000,
           (int(answers[1]) >= 40, int(answers[2])) if answers else None),
          (0, True, False, True, (True, 0)))
    said: dict[str, dict[str, str]] = {}
    for scenario, what, value in re.findall(r"(?m)^  interrupt/(.+?) -- ([^:]+): (.*)$", out):
        said.setdefault(scenario, {})[what] = value
    edges = said.pop("where a source is taken off its node", {})
    sessions = said.pop("a session after an interruption", {})
    check("...every scenario, each event with each way of answering it", sorted(said), sorted(_ALINTERRUPT_SCENARIOS))
    # Afterwards, the same in every scenario: heard again from where it stood
    # and with the clock from there, the stream's processed count going on one
    # at a time from what it was to all four and draining as much later as it
    # had left -- where it used to read AL_STOPPED, all four processed, at the
    # stop -- the paused one paused where it was and played on from there, the
    # played-out one stopped, the engine running again, and no error read.
    after = {
        "the loop 0.2 s after it is heard again": "PLAYING, with the clock e=0 ce=0",
        "the stream 0.2 s after it is heard again": "PLAYING, with the clock e=0 ce=0",
        "the stream's processed count until it drains": "one at a time from where it stood e=0 ce=0",
        "the stream drains as much later as it had left":
            "on time, state=STOPPED q=4 p=4 buf=0 type=STREAMING e=0 ce=0",
        "the paused one": "PAUSED where it was e=0 ce=0",
        "...played again": "all three with the clock e=0 ce=0",
        "...and ends as much later as it had left": "on time, STOPPED e=0 ce=0",
        "the played-out one": "STOPPED, the whole sound e=0 ce=0",
        "the engine 0.2 s after": "running e=0 ce=0",
    }
    check("...and after each, every source goes on from where it stood, with the clock, the stream draining",
          {s: {w: v for w, v in said[s].items() if w in after and v != after[w]} for s in said
           if any(w in after and v != after[w] for w, v in said[s].items())
           or set(after) - set(said[s])},
          {})
    # While it lasts, with a context current to read in: what the framework's
    # sources answer while their graph is not rendered -- AL_PLAYING, the
    # offset where it stood, AL_BUFFERS_PROCESSED as it was -- and a source
    # played meanwhile is AL_PLAYING at its beginning, to be heard from there.
    lasts = "still, the loop PLAYING where it stood, the stream PLAYING where it stood with its processed count " \
            "as it was, the paused one PAUSED where it was, the played-out one STOPPED e=0 ce=0"
    check("...and while it lasts, each source stands where it was, AL_PLAYING, its processed count kept",
          ({s: said[s].get("while it lasts") for s in said if "while it lasts" in said[s]},
           {s: said[s].get("the played-out one played again while it lasts") for s in said
            if "the played-out one played again while it lasts" in said[s]}),
          ({s: lasts for s in _ALINTERRUPT_READ_WHILE_IT_LASTS},
           {s: "PLAYING at its beginning e=0 ce=0" for s in _ALINTERRUPT_READ_WHILE_IT_LASTS}))
    # Who may start the engine: not a question that finds it stopped before
    # the notice is answered (counted by the starts tried, the hold made long
    # so that a slow host does not race it; a change of configuration's
    # notice then makes the one), not an end that does not say to resume nor
    # an alcProcessContext after it, not becoming active over other audio, not
    # the guest's half second of alcProcessContext after an end's start was
    # refused, and a refused start once in half a second, not each call --
    # counted on the guests' threads -- measured before the fix: the engine
    # running before the notice, running over the other audio, and some five
    # thousand starts in half a second. And a refused start the engine tries
    # again by itself: let through with nobody asking anything, it starts.
    check("...and nothing starts the engine that should not: before a notice, over other audio, after a refusal",
          {(s, w): said.get(s, {}).get(w) for s, w in (
              ("an interruption whose resumption is refused, the guest doing nothing",
               "let through, with nobody asking"),
              ("a change of configuration whose starts are refused, the guest doing nothing",
               "let through, with nobody asking"),
              ("an interruption the other thread notices first, the guest doing nothing",
               "the engine before the notice is answered"),
              ("a change of configuration the other thread notices first, the guest doing nothing",
               "the engine before the notice is answered"),
              ("an interruption whose end does not say to resume, the guest doing nothing",
               "after its end and alcProcessContext"),
              ("an interruption, the app made active over other audio, the guest doing nothing",
               "made active over other audio"),
              ("an interruption whose resumption is refused, the guest doing nothing",
               "after its start is refused, half a second of alcProcessContext"),
              ("a change of configuration whose starts are refused, the guest doing nothing",
               "a second of alcProcessContext while starts are refused"))},
          {("an interruption whose resumption is refused, the guest doing nothing",
            "let through, with nobody asking"): "the engine starts by itself e=0 ce=0",
           ("a change of configuration whose starts are refused, the guest doing nothing",
            "let through, with nobody asking"): "the engine starts by itself e=0 ce=0",
           ("an interruption the other thread notices first, the guest doing nothing",
            "the engine before the notice is answered"): "no start tried e=0 ce=0",
           ("a change of configuration the other thread notices first, the guest doing nothing",
            "the engine before the notice is answered"): "one start, the notice's e=0 ce=0",
           ("an interruption whose end does not say to resume, the guest doing nothing",
            "after its end and alcProcessContext"): _ALINTERRUPT_WAITING + " e=0 ce=0",
           ("an interruption, the app made active over other audio, the guest doing nothing",
            "made active over other audio"): _ALINTERRUPT_WAITING + " e=0 ce=0",
           ("an interruption whose resumption is refused, the guest doing nothing",
            "after its start is refused, half a second of alcProcessContext"):
               _ALINTERRUPT_WAITING + ", no start tried e=0 ce=0",
           ("a change of configuration whose starts are refused, the guest doing nothing",
            "a second of alcProcessContext while starts are refused"):
               _ALINTERRUPT_WAITING + ", at most one start in half a second e=0 ce=0"})
    # A second change of configuration while the sources are handed back
    # leaves them waiting for the next answer, AL_PLAYING -- the stream used
    # to be stopped with all four processed -- a seek just before a stall
    # stands at its target, a stall answered 0.3 s late stands where it was
    # when the system told it, not 0.3 s on (bounded by host times taken
    # around the stop, however slow the stop), a beginning told before the
    # guest took its session back and answered after it is over, and being
    # made active over another app's audio starts nothing, even after a stop
    # nothing announced, until the app is made active with none -- nor the
    # engine's own retry of an end whose start was refused, queued before:
    # it ended the interruption and started the engine over the user's music.
    check("...and a stop while handing back waits, a seek before a stall holds, a late answer is not carried",
          (said.get("a second change of configuration while the sources are handed back, the guest doing nothing",
                    {}).get("the engine stopped again after the first was handed back"),
           edges.get("a seek just before the background, while it lasts"),
           edges.get("an interruption answered 0.3 s late, while it lasts"),
           edges.get("a beginning told before the guest took its session back, answered after"),
           edges.get("made active over other audio after a stop nothing announced, and asked 0.7 s on"),
           edges.get("...then made active with none"),
           edges.get("an end whose start was refused, then made active over other audio, for 1.5 s"),
           edges.get("...then made active with none, after the refused end")),
          (_ALINTERRUPT_WAITING + " e=0 ce=0", "PLAYING, where the seek put it e=0 ce=0",
           "PLAYING, where it was when the system told it e=0 ce=0", "the engine running, the sound moving e=0 ce=0",
           "the engine not running, the sound PLAYING e=0 ce=0", "the engine running e=0 ce=0",
           "the engine stays stopped e=0 ce=0", "the engine running e=0 ce=0"))
    # A loop at a pitch of its own, last asked about a while before the system
    # stopped the engine, stands where the mixer had got to -- at 2 for 0.3 s,
    # at 1.5 and then 2 across a change of pitch nothing read -- and is heard
    # on from there at its rate. (When a player node a source played, its place
    # after a stop was the node's clock carried on by the host's at the rate:
    # carried at one, the first stood 0.3 s behind.)
    check("...and a pitched loop stands where its clock carried on at its rate puts it, across a change of rate too",
          (edges.get("a loop at pitch 2, last asked 0.3 s before the stop, while it lasts"),
           edges.get("...0.3 s after it is heard again, what it ran over its rate"),
           edges.get("a loop at pitch 1.5 and then 2, last asked 0.55 s before the stop, while it lasts")),
          ("PLAYING, with the clock e=0 ce=0", "with the clock e=0 ce=0", "PLAYING, with the clock e=0 ce=0"))
    # A new session after an interruption whose end did not say to resume,
    # its guest never taking the session back, is a new launch: another
    # guest's stream is heard at once. And a stream played while the session
    # waits -- the device closed in the guest's own listener and opened again
    # in its end, before the engine's answer to the end -- is heard once that
    # answer comes. Each was left AL_PLAYING at 0 for good. And an end not
    # saying to resume, told after the session it interrupted has gone, is not
    # the next session's to await: its stream is heard at once.
    heard = {"PLAYING, with the clock e=0 ce=0", "0 1 2 3 4; on time e=0 ce=0"}
    check("...and a source made to wait is always heard again: in a new session, and played before the end's answer",
          (sessions.get("a stream played in the guest's end, before the engine's"),
           {w: v for w, v in sessions.items() if w != "a stream played in the guest's end, before the engine's"
            and v not in heard},
           len(sessions)),
          ("PLAYING, waiting e=0 ce=0", {}, 7))
    # Ten interruptions, every other one a -stop, and ten new engines, with a
    # loop and a stream kept fed: neither stops, the footprint grows by
    # nothing that matters after the third (measured: none, and 0.003 MB a new
    # engine), and the engine holds a handful for its mixer's render side while
    # they play and nothing once the sources are gone.
    rounds = {who: (float(grew), int(stopped), int(playing), int(gone)) for who, grew, stopped, playing, gone in
              re.findall(r"(?m)^  (interruptions|new engines): after each .*; growth per round after the third "
                         r"(-?[\d.]+) MB; stopped (\d+); held while playing (\d+); held once gone (\d+)$", out)}
    check("...ten interruptions and ten new engines: nothing stops, nothing is kept",
          {who: (grew <= 0.05, stopped, playing <= 8, gone) for who, (grew, stopped, playing, gone) in rounds.items()},
          {"interruptions": (True, 0, True, 0), "new engines": (True, 0, True, 0)})


@tier("anywhere")
def check_the_engine_answers_the_system_on_a_queue_of_its_own() -> None:
    """What m32run cannot run of the engine's side of the system: the iOS observers only queue, and the bridge hands it the guest's session.

    m32run has no audio session and no UIKit, so the observers of the
    session's interruptions and media services reset and of the app's
    background, return and activity are held here as text, narrowly: each is
    there, and its block does nothing but queue the answer -- never the
    engine's lock on the thread that delivered it. (The change of
    configuration's observer, the queue and the answers themselves m32run
    --alinterrupt runs: it posts the notification for real and counts the
    answers made off the engine's queue.) The guest's AudioSessionSetActive(true)
    starts the engine again, as the first line of every interruption listener
    of the era expects. And the background stop rests on the launcher keeping
    no audio there.
    """
    print("\nthe engine answers the system on a queue of its own")
    eng = read_source("core/src/al_engine.mm")
    at = eng.find("void observeTheSystem() {")
    observe = eng[at:eng.find("\n}\n", at)] if at >= 0 else ""
    blocks = re.findall(r"usingBlock:\^\(NSNotification\*(?: n)?\) \{(.*?)\n\s*\}\];", observe, re.S)
    # Nor does it ask the session anything there but what the notice says:
    # whether another app's audio would be stopped is a call to the audio
    # server, made on the engine's queue (it was made on the main thread).
    check("each of the session's and the app's notifications is observed, and its observer only queues",
          ([n for n in ("AVAudioSessionInterruptionNotification", "AVAudioSessionMediaServicesWereResetNotification",
                        "UIApplicationDidEnterBackgroundNotification", "UIApplicationWillEnterForegroundNotification",
                        "UIApplicationDidBecomeActiveNotification") if n not in observe],
           len(blocks) >= 5,
           [b for b in blocks if "queueSystem(" not in b or "Entry" in b or "W()" in b or "sharedInstance" in b]),
          ([], True, []))
    # Every way a guest takes its session back reaches the engine once it is
    # taken: the C call with and without flags (the flags' form was a
    # generated pass-through), and AVAudioSession's -setActive:error:,
    # -setActive:withOptions:error: and iOS 4's -setActive:withFlags:error:,
    # which went straight to the host -- seen
    # after the ordinary send has answered YES to a YES, not sent by an arm of
    # the bridge's own ahead of the guest's categories and overrides.
    calls = read_source("core/src/bridge/audio_bridge/call_services_units.mm")
    arm = calls[calls.find('if (sym == "_AudioSessionSetActive" || sym == "_AudioSessionSetActiveWithFlags") {'):]
    arm = arm[:arm.find("return true;")]
    sends = read_source("core/src/bridge/objc_bridge/msgsend_body_9.mm")
    at = sends.find('(!strcmp(sel_name, "setActive:error:") || !strcmp(sel_name, "setActive:withOptions:error:") ||\n'
                    '         !strcmp(sel_name, "setActive:withFlags:error:"))')
    hook = sends[sends.rfind("if (", 0, at):sends.find("alengine::SessionActivated();", at)] if at >= 0 else ""
    check("the guest's taking of its session back starts the engine again, by the C calls and by AVAudioSession",
          ("if (active && !e) alengine::SessionActivated();" in arm,
           all(t in hook for t in ("(cs.more & CachedSel::kLateCase)", "(storage[2] & 0xff)", "ret_buf.data()[0]",
                                   'classDescendsFrom(receiverNativeClass(), objc_getClass("AVAudioSession"))')),
           at > sends.find("noteRegistration(receiver, sel_name, storage);") > 0,
           "setActive" in read_source("core/src/bridge/objc_bridge/msgsend_body_2.mm"),
           '"_AudioSessionSetActiveWithFlags"' in read_source("core/src/bridge/generated_bridges.mm")),
          (True, True, True, False, False))
    from tests.harness import launcher_info
    check("...and the engine stops in the background because the launcher keeps no audio there",
          "audio" in (launcher_info().get("UIBackgroundModes") or []), False)


@tier("local")
def check_packets_of_no_bytes_do_not_reach_a_queue() -> None:
    """A packet description that names no bytes is dropped before AudioToolbox sees it.

    A guest that reads packets from an audio file and enqueues what the read
    left behind, without looking at the status, enqueues a full count of
    descriptions nobody wrote when the file was never opened: sixty-four
    packets of no bytes. AudioToolbox does not return from AudioQueueStart on
    a queue handed that -- its converter spins on the empty packets and the
    start's reset waits on it -- and the guest's launch stopped there for
    good. Measured with an MP3 queue outside ios32: all sixty-four empty, half
    of them, or eight of them hang the start.

    The enqueue drops a description of no bytes, or of bytes the buffer was
    not filled with, for a format decoded by its packets; a buffer left with
    none is not handed over and the guest is told kAudioQueueErr_BufferEmpty.
    The audio bridge is not built for the host, so **m32run --emptypackets**
    puts the rule in front of the host's own AudioToolbox, with an alarm for a
    start that does not return.
    """
    print("\npackets of no bytes do not reach a queue")
    src = read_source("core/src/bridge/audio_bridge.mm")
    keep = src[src.index("uint32_t keepPlayablePackets(AudioStreamPacketDescription* descs, uint32_t count,"):]
    keep = keep[:keep.index("\n}\n")]
    check("a description of no bytes, before the buffer or past what was filled is dropped",
          ("if (!d.mDataByteSize || d.mStartOffset < 0 ||" in keep,
           "static_cast<uint64_t>(d.mStartOffset) + d.mDataByteSize > filled)" in keep,
           "descs[kept++] = d;" in keep), (True, True, True))
    enq = src[src.index('if (sym == "_AudioQueueEnqueueBuffer" ||'):]
    enq = enq[:enq.index('if (sym == "_AudioQueueFreeBuffer") {')]
    check("the enqueue applies it to a format decoded by its packets, however they arrived",
          ("if (!q->format.mBytesPerPacket || !q->format.mFramesPerPacket) {" in enq,
           "kept = keepPlayablePackets(passed.data(), pass_descs, filled);" in enq,
           "kept = keepPlayablePackets(b->host->mPacketDescriptions, had, filled);" in enq),
          (True, True, True))
    refuse = enq.index("ret(static_cast<uint32_t>(kAudioQueueErr_BufferEmpty));")
    check("...and a buffer left with none is answered as empty before any host enqueue",
          (enq.index("if (had && !kept) {") < refuse,
           refuse < enq.index("AudioQueueEnqueueBufferWithParameters("),
           refuse < enq.index(": AudioQueueEnqueueBuffer(q->host, b->head, 0, nullptr);"),
           refuse < enq.index("const bool split = !pass_descs")),
          (True, True, True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--emptypackets"],
                       capture_output=True, text=True, timeout=120)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    got = dict(re.findall(r"^  ([a-e]: \S.*?)\s\s+(\S.*)$", out, re.M))
    check("every start returned: the probe was not ended by its alarm", r.returncode, 0)
    none = "kept 0, 0 of 64; not enqueued, not enqueued; the start returned 0"
    check("a buffer whose packets are all empty, or all past its end, is not enqueued",
          (got.get("a: every packet empty"), got.get("b: every one past the end")),
          (none, none))
    check("the packets that name bytes are kept, in their order, and the queue starts",
          (got.get("c: half of them empty"), got.get("d: one before the buffer")),
          ("kept 32, 32 of 64; enqueued 0, enqueued 0; the start returned 0",
           "kept 63, 63 of 64; enqueued 0, enqueued 0; the start returned 0"))
    check("...and a buffer of whole packets goes as it came",
          got.get("e: every packet 200 bytes"),
          "kept 64, 64 of 64; enqueued 0, enqueued 0; the start returned 0")


@tier("anywhere")
def check_an_extaudiofile_answers_its_converter_as_a_handle() -> None:
    """ExtAudioFile's converter and file come back as handles, at the guest's width.

    They are references, eight bytes here and four in the guest, so the
    guest's size was refused and its converter never came back. A game then
    set the converter's priming on nothing, decoded nothing, and stopped
    loading on alBufferData of a null buffer.
    """
    print("\nan ExtAudioFile answers its converter as a handle")
    src = read_source("core/src/bridge/audio_bridge.mm")
    arm = src[src.index('if (sym == "_ExtAudioFileGetProperty") {'):]
    arm = arm[:arm.index('if (sym == "_ExtAudioFileSeek") {')]
    check("the converter and the file are asked at the host's width and handed over as handles",
          ("id == kExtAudioFileProperty_AudioConverter || id == kExtAudioFileProperty_AudioFile" in arm,
           "UInt32 n = sizeof(ref);" in arm,
           "memory.write<uint32_t>(data, ref ? objc.handleFor(ref) : 0);" in arm,
           "memory.write<uint32_t>(size, 4);" in arm), (True, True, True, True))


@tier("local")
def check_an_audio_property_that_is_a_reference_is_a_handle() -> None:
    """A CoreAudio property that answers with a CF reference is four bytes to the guest.

    A player reads a song's tags with AudioFileGetProperty(file,
    kAudioFilePropertyInfoDictionary, &size, &dictionary), size four, and
    asserts noErr. A reference is eight bytes here, CoreAudio holds the size
    to its own, and the guest's went to it as it came: '!siz'.

    The info dictionary and the album artwork are asked at this side's width
    and handed over as a handle, with the size the caller gave held to the
    caller's own pointer as a device held it; the Copy rule's reference is
    written down as the guest's. AudioFileGetGlobalInfo and
    AudioFormatGetProperty had the same refusal for their names and lists and
    are answered the same way, by hand, where they were generated bridges.
    The audio bridge is not built for the host, so **m32run --audioinfo** puts
    the rule in front of the host's own AudioToolbox.
    """
    print("\nan audio property that is a reference is a handle")
    src = read_source("core/src/bridge/audio_bridge.mm")
    rule = src[src.index("int audioReferenceAtGuestWidth(uint32_t asked,"):]
    rule = rule[:rule.index("\n}\n")]
    check("the caller's size is held to four, and the framework is asked with a pointer of its own",
          ("if (asked != 4) return kAudioFileBadPropertySizeError;" in rule,
           "uint32_t size = sizeof wide;" in rule,
           "if (st == noErr) *ref = wide;" in rule),
          (True,) * 3)
    arm = src[src.index('if (sym == "_AudioFileGetProperty") {'):]
    arm = arm[:arm.index('if (sym == "_AudioFileGetGlobalInfoSize" ||')]
    check("a file's reference properties are handed over as a handle the guest owns",
          ("if (audioFilePropertyIsReference(id) && size && data &&" in arm,
           "const uint32_t word = ref ? objc.handleFor(const_cast<void*>(ref)) : 0;" in arm,
           "memory.write<uint32_t>(data, word);" in arm,
           "memory.write<uint32_t>(size, 4);" in arm,
           "if (word) objc.guestOwnsCreated(word);" in arm),
          (True,) * 5)
    info = src[src.index('if (sym == "_AudioFileGetPropertyInfo") {'):]
    info = info[:info.index('if (sym == "_AudioFileGetProperty") {')]
    # Said through the rule a file stream's and a converter's sizes are said
    # by as well: a reference is four, an item the guest's width of one.
    sized = src[src.index("auto sizeAtGuestWidth = [&](uint32_t id, uint32_t size) {"):]
    sized = sized[:sized.index("\n    };\n")]
    check("...and their size is asked for as four",
          ("if (st == noErr) sizeAtGuestWidth(id, size);" in info,
           "if (audioFilePropertyIsReference(id)) memory.write<uint32_t>(size, 4);" in sized),
          (True, True))
    both = src[src.index('if (sym == "_AudioFileGetGlobalInfoSize" || sym == "_AudioFormatGetPropertyInfo" ||'):]
    both = both[:both.index('if (sym == "_AudioFileReadPackets") {')]
    check("the askers with no file answer their references the same way",
          ("format ? audioFormatPropertyIsReference(id) : audioFileGlobalInfoIsReference(id);" in both,
           "if (st == noErr && reference) n = 4;" in both,
           "if (word) objc.guestOwnsCreated(word);" in both),
          (True,) * 3)
    check("...and a specifier that is a reference is the object its handle stands for",
          ("audioFileGlobalInfoSpecifierIsReference(id) && spec && spec_size == 4" in both,
           "spec_ref = objc.objectFor(memory.read<uint32_t>(spec));" in both),
          (True, True))
    gen = read_source("core/src/bridge/generated_bridges.mm")
    check("none of the four is a generated bridge any more",
          [n for n in ("AudioFileGetGlobalInfo,", "AudioFileGetGlobalInfoSize,",
                       "AudioFormatGetProperty,", "AudioFormatGetPropertyInfo,")
           if "IOS32_GEN(" + n in gen], [])
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--audioinfo"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --audioinfo failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("an audio file's info dictionary, asked for in four bytes"):]
    got = {label: want == was
           for label, want, was in re.findall(r"^  (\S.*?) \((\d)\)\s+(\d)$", out, re.M)}
    check("the info dictionary and the artwork are references, the data format is not",
          (got.get("the info dictionary is a reference"), got.get("...and the artwork"),
           got.get("...and the data format is not")),
          (True,) * 3)
    check("this host's framework refuses four bytes, and the rule gets a dictionary for them",
          (got.get("this framework refuses four bytes itself"),
           got.get("asked in four bytes: noErr"), got.get("...and a dictionary")),
          (True,) * 3)
    check("any other size is '!siz', as a device's framework answered",
          (got.get("asked in eight, as no 32-bit caller asks: '!siz'"),
           got.get("asked in none: '!siz'")),
          (True, True))
    check("the reference has a handle and the guest is owed exactly one release",
          (got.get("the reference has a handle, four bytes"),
           got.get("before it is written down the guest is owed no release"),
           got.get("written down, it is owed one"), got.get("...and only one")),
          (True,) * 4)
    check("a type's extensions and a format's name are answered by the same rule",
          (got.get("the list of a type's extensions is a reference"),
           got.get("...and the types for an extension are not"),
           got.get("...but are asked with one"),
           got.get("a format's name is a reference"),
           got.get("...and its description is not"),
           got.get("AIFF's extensions, asked in four bytes: an array"),
           got.get("a PCM format's name, asked in four bytes: a string")),
          (True,) * 7)


# What an iPhone 5 on iOS 9.0.2 answered (tools/devprobe, device.jsonl of
# 2026-12-18): the lines fw.audiohw.* and fw.audiofiles.*.
@tier("mac")
def check_the_audio_session_answers_as_ios_9() -> None:
    """The C API of the audio session answers as an iPhone 5 on iOS 9 does.

    It answered noErr to everything. The device says '!ini' to a property
    asked before the session is made -- by AudioSessionInitialize, or by
    +[AVAudioSession sharedInstance] (see
    check_avaudiosession_makes_the_session_the_c_api_answers) -- and writes
    nothing; 'pty?' to an
    identifier that is no property of the SDK's, from the size call and the
    get alike, again writing nothing; '!siz' to ServerDied, which is one to
    listen for, after four bytes of zero. A route and its description are four
    bytes, a reference's width in the guest, where today's framework said
    eight; the description is a dictionary of the inputs and the outputs,
    where nothing was answered. The category is 'solo' and the mode 'dflt',
    where both were zero, and the preferred rate and I/O buffer are 0 until
    the guest prefers one, where the hardware's were answered. A second
    AudioSessionInitialize is noErr on the device, as it was here.

    The bridge's session is the phone's, so the arms are read as text, and
    the sizes they answer by are asked of **m32run --audiodevice**.
    """
    print("\nthe audio session answers as iOS 9")
    src = read_source("core/src/bridge/audio_bridge.mm")
    init = src[src.index('if (sym == "_AudioSessionInitialize") {'):]
    init = init[:init.index("return true;")]
    check("AudioSessionInitialize marks the session made, and says noErr every time",
          ("session_initialised_ = true;" in init, "ret(noErr);" in init), (True, True))
    size = src[src.index('if (sym == "_AudioSessionGetPropertySize") {'):]
    size = size[:size.index('if (sym == "_AudioSessionAddPropertyListener"')]
    at = src.find("uint32_t AudioBridge::sessionRefusal(uint32_t id) const {")
    refusal = src[at:src.find("\n}\n", at)] if at >= 0 else ""
    check("the size is '!ini' before it, 'pty?' for no property, and otherwise the guest's",
          ("if (const uint32_t refused = sessionRefusal(id)) {\n            ret(refused);" in size,
           "if (!session_initialised_) return '!ini';" in refusal,
           "if (!audioSessionPropertyGuestSize(id)) return 'pty?';" in refusal,
           "if (size_at) memory.write<uint32_t>(size_at, audioSessionPropertyGuestSize(id));" in size),
          (True, True, True, True))
    get = src[src.index('if (sym == "_AudioSessionGetProperty") {'):]
    get = get[:get.index("// ------------------------------------------------- AudioComponent")]
    first = get.index("AVAudioSession* session = [AVAudioSession sharedInstance];")
    check("...and so is the get, before it writes anything",
          (-1 < get.find("if (const uint32_t refused = sessionRefusal(id)) {") < first,
           -1 < get.find("ret(refused);") < first),
          (True, True))
    arm = lambda code: get[get.index(f"case '{code}'"):][:1500]
    check("ServerDied is four bytes of zero and '!siz'",
          ("if (room >= 4 && data) memory.write<uint32_t>(data, 0);\n"
           "                ret(kSession_BadPropertySize);" in arm("died")), True)
    check("the category and the mode are the C API's codes, and the preferences the guest's own",
          ("answer = guestSessionCategory();" in arm("acat")
           and "return guest_category_ && now == guest_category_as_ ? guest_category_ : now;" in src,
           "answer = sessionModeCode([session mode]);" in arm("mode"),
           "float64(guest_preferred_rate_);" in arm("hwsr"),
           "float32(guest_preferred_io_);" in arm("iobd")),
          (True, True, True, True))
    check("the route's description is the inputs and the outputs, owned by the guest",
          ('@"RouteDetailedDescription_Inputs" : ports(session.currentRoute.inputs),' in arm("crar"),
           '@"RouteDetailedDescription_Outputs" : ports(session.currentRoute.outputs),' in arm("crar"),
           "answer = objc.handleFor((void*)[route copy]);" in arm("crar")),
          (True, True, True))
    codes = src[src.index("uint32_t sessionCategoryCode(NSString* category) {"):]
    codes = codes[:codes.index("bool urlNamesOgg(CFURLRef url) {")]
    check("SoloAmbient, the default category, is 'solo', and the default mode 'dflt'",
          ("return kCat_SoloAmbientSound;\n}" in codes, "return 'dflt';\n}" in codes), (True, True))
    out = _audiodevice()
    # Float64 for the two rates, four bytes for the rest -- the route and its
    # description among them -- and 0 ('pty?') for 'zzzz' and for nothing.
    check("m32run --audiodevice: the sizes, by AudioSession.h of iOS 9",
          out.get("session property sizes chsr hwsr chbd rout crar died acat mode zzzz 0"),
          "8 8 4 4 4 4 4 4 0 0")


_AUDIODEVICE: dict = {}


def _audiodevice() -> dict:
    """The lines of m32run --audiodevice, run once."""
    if not _AUDIODEVICE:
        r = subprocess.run([str(M32RUN), "--audiodevice"], capture_output=True, text=True, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --audiodevice failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        _AUDIODEVICE.update(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))
    return _AUDIODEVICE


@tier("mac")
def check_a_callback_is_asked_for_the_io_buffer_the_guest_prefers() -> None:
    """A render callback is asked for as many frames as the guest's I/O buffer has.

    A device asks an output unit's callback for one I/O buffer at a time: 1024
    frames with no preference, and otherwise the power of two nearest to the
    preference (tests/data/device_iobuffer_ipad_ios16.txt). The pump asked
    every callback for 1024. An engine that prefers 256, and makes its buffers
    that long, answered each slice with an error of its own and no sample, for
    the whole of a game that is played by ear. An input at another rate than
    the session's is asked for as much sound, the unit converting between the
    two. 'chbd' and -IOBufferDuration say what the guest is asked for, and not
    the host's own.

    **m32run --audiodevice** says what each preference comes to.
    """
    print("\na callback is asked for the I/O buffer the guest prefers")
    out = _audiodevice()
    device = dict(line.split("\t") for line in
                  (ROOT / "tests/data/device_iobuffer_ipad_ios16.txt").read_text().splitlines()
                  if line and not line.startswith("#"))
    said = dict(p.split(":") for p in out.get("I/O buffer frames at 44100 by preference", "").split())
    check("no preference is 1024 frames, as the iPhone 5 has it", said.pop("0.0000", None), "1024")
    check("...and each of the twenty-four the iPad was given comes to the frames the iPad ran at",
          (len(device), said), (24, device))
    check("an input at another rate is asked for as much sound, and one that says no rate for the whole buffer",
          out.get("a slice of 1024 at 44100, for 44100 22050 11025 48000 0"), "1024 512 256 1115 1024")
    check("a session's own: 1024, and 256 once the guest prefers it, for as long as they last",
          out.get("a guest's session, then preferring 256 frames"), "1024, 256 of 0.00580 s")
    src = read_source("core/src/bridge/audio_bridge.mm")
    pump = src[src.index("void AudioBridge::pumpChannel(RenderChannel& ch,"):]
    pump = pump[:pump.index("\n}\n")]
    check("the pump asks for that many, and for as much sound when the slices are shorter",
          ("return audioSliceOfIo(guestIoFrames(), guestSessionRate(), rate);" in src,
           "std::max(1u, sliceFrames(ch.sample_rate) / packet_frames);" in pump,
           "const int max_slices = (ready_now < low_mark ? 32 : 4) * shorter;" in pump),
          (True, True, True))
    get = src[src.index('if (sym == "_AudioSessionGetProperty") {'):]
    check("'chbd' says how long they last, and 'iobd' is what the guest prefers",
          ("float32(guestIoDuration());" in get[get.index("case 'chbd'"):][:200],
           "preferGuestIoDuration(memory.read<float>(data));" in src),
          (True, True))


@tier("mac")
def check_a_converter_is_fed_packets() -> None:
    """A converter unit whose input the guest feeds IMA4 packets plays them.

    An engine of iPhone OS 2 and 3 plays every effect through a converter unit
    of its own, its input set to IMA4 and its callback filling packets.
    Today's converter takes linear PCM alone, in the simulator and on a
    device: the format was refused, -10868, which the engine does not look at,
    and the pump, which knew only how to ask for frames, left the input
    silent. The unit is given the samples' format, the guest reads back its
    own, and the callback is asked for packets, which are decoded on their way
    to the unit.

    **m32run --audiodevice** decodes a tone's packets whole, sixteen at a time
    and one at a time, and puts both formats to this host's converter unit.
    """
    print("\na converter unit is fed packets")
    out = _audiodevice()
    check("there is a decoder for IMA4, and none for samples or for packets of no one size",
          out.get("a decoder of samples, of AAC, of IMA4"), "no, no, yes")
    check("a tone comes back: every frame of it, near what it was",
          out.get("a tone's packets decoded: frames, furthest off the tone"), "10240, under a fiftieth")
    check("...the same from slice to slice as whole",
          out.get("...sixteen at a time and one at a time, the same"), "yes, yes")
    check("this host's converter refuses the packets and takes their samples",
          out.get("a converter unit given IMA4, given its samples"), "a converter, -10868, 0")
    src = read_source("core/src/bridge/audio_bridge.mm")
    pump = src[src.index("void AudioBridge::pumpChannel(RenderChannel& ch,"):]
    pump = pump[:pump.index("\n}\n")]
    put = src[src.index('if (sym == "_AudioUnitSetProperty") {'):]
    get = src[src.index('if (sym == "_AudioUnitGetProperty") {'):]
    get = get[:get.index('if (sym == "_AudioUnitRender") {')]
    check("the bridge gives the unit the samples where it refuses the format, and says noErr",
          ("if (pst == kAudioUnitErr_FormatNotSupported && data &&" in put,
           "if (decoder && decoder->giveTo(unit, elem) == noErr) {" in put,
           "chan->packets = std::move(decoder);" in put),
          (True, True, True))
    check("...answers the format with the guest's own",
          "memory.writeBytes(data, c->packets->format(), want);" in get, True)
    check("...and asks the callback for packets, silent only where they cannot be decoded",
          ("if (ch.compressed && !ch.packets) {" in pump,
           "const uint32_t asked_bytes = ch.packets ? asked * ch.packets->packetBytes() : slice_bytes;" in pump,
           pump.count("{asked, ch.abl}"),
           "ch.packets->decode(src, n, &joined);" in pump),
          (True, True, 2, True))


@tier("mac")
def check_the_hardwares_side_takes_a_format() -> None:
    """A format set on the hardware's side of an output unit is noErr.

    Bus 0's output and bus 1's input are the hardware's, and today's unit
    refuses a format there with kAudioUnitErr_PropertyNotWritable, on a device
    of iOS 16 as in the simulator. An app of iOS 4 sets one on every output
    unit it makes, and throws where the status is not noErr: it ended at its
    launch, and on the systems it was sold for it ran. The side keeps the
    format it has.
    """
    print("\nthe hardware's side of an output unit takes a format")
    check("bus 0's output and bus 1's input are the hardware's",
          _audiodevice().get("the hardware's side: in 0, out 0, in 1, out 1"), "0 1 1 0")
    src = read_source("core/src/bridge/audio_bridge.mm")
    put = src[src.index('if (sym == "_AudioUnitSetProperty") {'):]
    arm = put[put.index("pst == kAudioUnitErr_PropertyNotWritable"):][:500]
    check("the refusal there, of an output unit that meets the hardware, is noErr to the guest",
          ("isHardwareSide(scope, elem) && outputUnitMeetsHardware(unit)" in arm, "pst = noErr;" in arm),
          (True, True))


@tier("mac")
def check_an_audio_queue_is_made_as_ios_9_makes_it() -> None:
    """A queue of non-interleaved PCM, or of no rate, is made as on the device.

    The device makes a queue of 16-bit stereo described as non-interleaved,
    two bytes a frame -- each channel's buffer one sample a frame -- and of
    8.24 the same at four. The packed rule made both frames the channels side
    by side, four and eight bytes, and today's AudioQueueNewOutput refuses
    that with 'fmt?' as the device would. A queue of PCM with no sample rate
    is made at 44100 Hz on the device and says so; today's answers -50.

    **m32run --audiodevice** makes each with this host's AudioToolbox, after
    the rules the bridge's _AudioQueueNewOutput applies: "status rate
    bytesPerFrame/bytesPerPacket", as the queue holds them.
    """
    print("\nan audio queue is made as iOS 9 makes it")
    out = _audiodevice()
    check("non-interleaved 16-bit and 8.24 stereo: made, one channel's sample a frame",
          (out.get("s16 stereo, non-interleaved, two bytes a frame"),
           out.get("8.24 stereo, non-interleaved, four bytes a frame")),
          ("0 44100 2/2", "0 44100 4/4"))
    check("PCM of no rate: made at 44100", out.get("s16 mono at no rate"), "0 44100 2/2")
    check("...and interleaved stereo as it was", out.get("s16 stereo, interleaved"), "0 44100 4/4")
    src = read_source("core/src/bridge/audio_bridge.mm")
    queue = src[src.index('if (sym == "_AudioQueueNewOutput") {'):]
    queue = queue[:queue.index("return AudioQueueNewOutput(")]
    check("_AudioQueueNewOutput applies both rules before the queue is made",
          ("normalisePackedPCM(q->format)" in queue, "giveQueueItsRate(q->format);" in queue),
          (True, True))


@tier("mac")
def check_a_sound_or_file_refused_is_refused_as_ios_9_refuses_it() -> None:
    """A system sound that is not made is -1500, and an Ogg file is 'typ?'.

    The device answers AudioServicesCreateSystemSoundID with -1500
    (kSystemSoundUnspecifiedError) for an Ogg file and for bytes of no
    format; today's framework says -50 and 'typ?'. iOS 9's AudioFile reads no
    Ogg: by a path, through the guest's own reader or ExtAudioFile, an Ogg
    page header is 'typ?' on the device, and today's framework knows the
    container and says -50 (macOS's -- 'dta?' -- and makes a system sound of
    it). Bytes of no format are 'typ?' on both.

    **m32run --audiodevice** writes the two files, asks this host's
    AudioToolbox and says what the guest is told after the bridge's rules.
    """
    print("\na sound or a file refused is refused as iOS 9 refuses it")
    out = _audiodevice()
    sounds = [out.get(f"a system sound of the {n}: the framework, the guest", "") for n in ("Ogg header", "garbage")]
    check("a system sound of either file is -1500 to the guest",
          [v.split(", ")[-1] for v in sounds], ["-1500", "-1500"])
    check("AudioFileOpenURL of the Ogg header is 'typ?' to the guest, and of the garbage 'typ?' as it was",
          (out.get("AudioFileOpenURL of the Ogg header: the framework, the guest", "").split(", ")[-1],
           out.get("AudioFileOpenURL of the garbage: the framework, the guest")),
          ("typ?", "typ?, typ?"))
    src = read_source("core/src/bridge/audio_bridge.mm")
    for name, rule, host in (
            ("_AudioFileOpenURL", "if (urlNamesOgg(url)) {", "OSStatus st = AudioFileOpenURL(url,"),
            ("_ExtAudioFileOpenURL", "if (urlNamesOgg(cfurl)) {", "OSStatus st = ExtAudioFileOpenURL(cfurl, &f);"),
            ("_AudioFileOpenWithCallbacks",
             "const bool ogg = f->whole_read && audioBytesAreOgg(f->whole.data(), f->whole.size());",
             ": AudioFileOpenWithCallbacks(")):
        arm = src[src.index(f'if (sym == "{name}") {{'):]
        arm = arm[:arm.index(host)]
        check(f"{name} refuses an Ogg file, 'typ?', before the framework is asked",
              (rule in arm, "kAudioFileUnsupportedFileTypeError" in arm[arm.find(rule):]), (True, True))
    made = src[src.index('if (sym == "_AudioServicesCreateSystemSoundID") {'):]
    made = made[:made.index("return true;")]
    check("_AudioServicesCreateSystemSoundID refuses an Ogg file and hands the guest the device's status",
          (": urlNamesOgg(url) ? kAudioFileUnsupportedFileTypeError" in made,
           "ret(static_cast<uint32_t>(url ? systemSoundStatus(st) : st));" in made), (True, True))


@tier("mac")
def check_a_client_format_of_no_sample_size_is_given_the_frames() -> None:
    """A packed PCM client format that gives no sample size is set at the one its frame says.

    A loader written after Apple's OpenAL sample sets a client format of
    16-bit PCM on an ExtAudioFile and copies the sample size from the file's
    own format: 16 for a file of 16-bit PCM, 0 for a file of AAC. Today's
    ExtAudioFile refuses the description with 'fmt?' -- and so does an
    iPhone 5 on iOS 9.0.2, asked with a file of PCM by a program linked
    against SDK 3.1, 6.1, 7.1, 8.4 or 9.0 (tools/devprobe,
    fw.audiofiles.format.lpcm.bits0.44100.2); what the
    system of the loader's era answered is not on record. A game of 2010
    whose sounds are all AAC, in files named .caf, filled no buffer and
    played nothing on either OpenAL backend. It reads what comes back as the
    frame it described, so the bridge sets that: four bytes a frame of
    stereo is 16 bits, as normalisePackedPCM keeps a queue's frame for the
    games whose only sound it is.

    **m32run --audiodevice** makes such a file with this host's encoder and
    sets the loader's description on it, as it is and after the rule:
    "the framework, the guest; what a read of the whole file gave".
    """
    print("\na client format of no sample size is given the frame's")
    src = read_source("core/src/bridge/audio_bridge.mm")
    at = src.find("bool givePackedPCMItsSampleSize(AudioStreamBasicDescription& f) {")
    rule = src[at:src.find("\n}\n", at)] if at >= 0 else ""
    check("the rule fills in only a packed PCM description's missing size, a channel's share of the frame",
          ("f.mBitsPerChannel || !f.mChannelsPerFrame" in rule,
           "!(f.mFormatFlags & kAudioFormatFlagIsPacked)" in rule,
           "(f.mFormatFlags & kAudioFormatFlagIsNonInterleaved) ? 1 : f.mChannelsPerFrame;" in rule,
           "f.mBitsPerChannel = 8 * (f.mBytesPerFrame / sharing);" in rule),
          (True, True, True, True))
    arm = src[src.index('if (sym == "_ExtAudioFileSetProperty") {'):]
    arm = arm[:arm.index('if (sym == "_ExtAudioFileGetProperty") {')]
    given = arm.find("if (givePackedPCMItsSampleSize(client)) {")
    check("_ExtAudioFileSetProperty sets a client format through it, on a copy, before the framework is asked",
          ("if (id == kExtAudioFileProperty_ClientDataFormat && size >= sizeof client &&" in arm,
           "memcpy(&client, memory.host(data), sizeof client);" in arm,
           0 <= given < arm.find("ExtAudioFileSetProperty(f, id, sizeof client, &client)")),
          (True, True, True))
    out = _audiodevice()
    label = "an AAC file of {} ch, client PCM of no sample size: the framework, the guest"
    read = "fmt?, 0; read 0, 4410 of 4410 frames, 16 bits, loudest over 8000"
    check("m32run --audiodevice: the framework refuses it, 'fmt?'; set by the rule, the whole file "
          "reads as 16-bit samples, mono and stereo",
          (out.get(label.format(1)), out.get(label.format(2))), (read, read))


_DEVICE_AUDIOSESSION = ROOT / "tests/data/device_audiosession_iphone5_ios9.txt"
_AUDIOSESSION: dict = {}


def _device_audiosession() -> dict:
    """The device's lines of fw_audiosession.m: name -> (value, the fence's bytes or None)."""
    import json
    lines = {}
    for line in _DEVICE_AUDIOSESSION.read_text().splitlines():
        if not line or line.startswith("#"):
            continue
        name, value, *fence = line.split("\t")
        lines[name] = (json.loads(value), fence[0] if fence else None)
    return lines


def _audiosession() -> tuple[dict, str]:
    """The lines of m32run --audiosession, run once, and why there are none where there are none.

    A run that fails is a failure of the checks that hold its lines, which still
    go on to say what else is wrong: a check of the tree as text says it too.
    """
    import json
    if not _AUDIOSESSION:
        try:
            r = subprocess.run([str(M32RUN), "--audiosession"], capture_output=True, text=True, timeout=120)
        except (OSError, subprocess.TimeoutExpired) as e:
            return {}, f"m32run --audiosession: {e}"
        if r.returncode != 0:
            return {}, f"m32run --audiosession exited {r.returncode}: {(r.stdout + r.stderr)[-300:]}"
        for name, value in re.findall(r"^  (\S+)\t(.*)$", r.stdout, re.M):
            _AUDIOSESSION[name] = json.loads(value)
    return _AUDIOSESSION, ""


def _differs(device, said, at: str = "") -> list[str]:
    """Where what m32run said -- the fields the bridge decides -- is not what the device said."""
    if isinstance(said, dict):
        if not isinstance(device, dict):
            return [f"{at}: {said!r}, the device {device!r}"]
        out = []
        for k, v in said.items():
            out += _differs(device[k], v, f"{at}.{k}") if k in device else [f"{at}.{k}: not in the device's line"]
        return out
    return [] if said == device else [f"{at}: {said!r}, the device {device!r}"]


def _hold_audiosession_to_the_device(cases: str) -> None:
    """Every line m32run --audiosession says of the cases named, held to the device's, stage by stage."""
    device = _device_audiosession()
    said, why = _audiosession()
    check(f"m32run --audiosession answers the cases {cases}*", why, "")
    names = [n for n in device if n.startswith(cases)]
    check(f"...a line for each of the device's, in its order ({len(names)})",
          [n for n in said if n.startswith(cases)], names)
    stages: dict[str, list[str]] = {}
    for n in names:
        stages.setdefault(".".join(n.split(".")[:3]), []).append(n)
    for stage, of in stages.items():
        check(f"{stage}: what the bridge decides, as the device said it",
              [n + d for n in of for d in (_differs(device[n][0], said[n]) if n in said else [": not said"])], [])


@tier("mac")
def check_avaudiosession_makes_the_session_the_c_api_answers() -> None:
    """+[AVAudioSession sharedInstance] makes the session the C API answers, as on iOS 9.

    Since the C API was made to say '!ini' before AudioSessionInitialize, as
    an iPhone 5 on iOS 9 says it, a game of iOS 4 that began its session
    through AVAudioSession and then read it through the C API took the '!ini'
    for a failure, threw and died; a sound library reading 'othr', a speech
    recogniser and a read of 'hwsr' were told the same. The device answers
    otherwise (fw.audiosession.implicit.froma and .fromb, built against SDK
    9.0 and 4.3 alike, tests/data/device_audiosession_iphone5_ios9.txt): with
    nothing done, AudioSessionGetProperty, AudioSessionGetPropertySize and
    AudioSessionSetProperty are '!ini' and write nothing; once the process has
    asked for +[AVAudioSession sharedInstance] -- that alone -- all three are
    noErr and the values are a session's, as after AudioSessionInitialize,
    which is noErr after it too. AudioSessionSetProperty answered noErr before
    it here and set the host's category.

    So the guest's +sharedInstance, once it has answered with the session,
    makes the session (AudioBridge::sessionMade): after the send, behind the
    late bit, to AVAudioSession itself -- every other message to the session
    needs the instance it answers, and the bridge's own asks of the host's
    session are not the guest's. The C API asks AudioBridge::sessionRefusal
    before it reads, and AudioSessionSetProperty is '!ini' before it sets
    anything. **m32run --audiosession** puts the cases' steps to an
    AudioBridge through those calls, and each of its lines is held to the
    device's.
    """
    print("\nAVAudioSession makes the session the C API answers")
    src = read_source("core/src/bridge/audio_bridge.mm")
    at = src.find("uint32_t AudioBridge::sessionRefusal(uint32_t id) const {")
    refusal = src[at:src.find("\n}\n", at)] if at >= 0 else ""
    check("the session is made by sessionMade as by AudioSessionInitialize, and a property is '!ini' until it is, "
          "then 'pty?' for no property of the SDK's",
          ("void AudioBridge::sessionMade() { session_initialised_ = true; }" in src,
           "if (!session_initialised_) return '!ini';" in refusal,
           "if (!audioSessionPropertyGuestSize(id)) return 'pty?';" in refusal),
          (True, True, True))
    # Both halves, the one built here and the phone's, have what the phone's
    # arms ask: the rule is in the half built for both.
    mac = src[src.find("#if !TARGET_OS_IPHONE"):src.find("#else", src.find("#if !TARGET_OS_IPHONE"))]
    check("...in the half built for both, and the phone's arms are the only other half",
          (0 <= at < src.find("#if !TARGET_OS_IPHONE"), "sessionRefusal" not in mac), (True, True))
    size = src[src.index('if (sym == "_AudioSessionGetPropertySize") {'):]
    size = size[:size.index('if (sym == "_AudioSessionAddPropertyListener"')]
    get = src[src.index('if (sym == "_AudioSessionGetProperty") {'):]
    get = get[:get.index("// ------------------------------------------------- AudioComponent")]
    refused = "if (const uint32_t refused = sessionRefusal(id)) {\n            ret(refused);\n            return true;"
    check("AudioSessionGetPropertySize and AudioSessionGetProperty ask it before they write anything",
          (-1 < size.find(refused) < size.find("memory.write"),
           -1 < get.find(refused) < get.find("AVAudioSession* session = [AVAudioSession sharedInstance];")),
          (True, True))
    setp = src[src.index('if (sym == "_AudioSessionSetProperty") {'):]
    setp = setp[:setp.index('if (sym == "_AudioSessionGetPropertySize") {')]
    check("AudioSessionSetProperty is '!ini' before the session is made, before it sets anything",
          -1 < setp.find("if (!session_initialised_) {\n            ret(kSession_NotInitialized);\n"
                         "            return true;\n        }") < setp.find("if (id == kProp_AudioCategory"),
          True)
    sends = read_source("core/src/bridge/objc_bridge/msgsend_body_9.mm")
    at = sends.find('!strcmp(sel_name, "sharedInstance")')
    arm = sends[sends.rfind("if (", 0, at):sends.find("\n    }\n", at)] if at >= 0 else ""
    late = read_source("core/src/bridge/objc_bridge/selectors_slots_settings.mm")
    late = late[late.find("static bool msgSendLateName("):]
    late = late[:late.find("\n}\n")]
    check("the guest's +[AVAudioSession sharedInstance], answered with the session, makes it: after the send, "
          "behind the late bit, which the name sets",
          ("(cs.more & CachedSel::kLateCase)" in arm,
           'receiver == (id)objc_getClass("AVAudioSession")' in arm,
           "if (session) audio_.sessionMade();" in arm,
           at > sends.find("noteRegistration(receiver, sel_name, storage);") > 0,
           '"sharedInstance",' in late),
          (True, True, True, True, True))
    _hold_audiosession_to_the_device("implicit.")


@tier("mac")
def check_the_current_rate_is_the_one_ios_9_runs_at() -> None:
    """The current sample rate follows the preferred one and the category, as an iPhone 5 on iOS 9 runs it.

    The bridge remembered the preferred rate ('hwsr') and answered the current
    one ('chsr', and AVAudioSession's -sampleRate, which went to the host) with
    the host session's, so a speech recogniser that prefers 16000, makes its
    session active and checks the current rate was told 48000 and would not
    start. On the device (fw.audiosession.rate.c and .objc, built against SDK
    9.0 and 4.3 alike) the rate is the one preferred while the session is
    active, as far as the hardware goes -- down to 8000 under PlayAndRecord,
    to 22050 under MediaPlayback, so that 16000 and 8000 run at 22050 there;
    44100 with no preference -- and at once when the preference changes while
    it is. Not active, it is what the hardware was left at: 44100 at the start
    and once a session that records is let go, and the rate it ran at once
    one that only plays is. The C API and AVAudioSession say the same.

    The rule is the half built for both's (audioSessionActiveRate,
    audioSessionRateLetGo), and the bridge's session keeps whether it is
    active and the rate it was left at: 'chsr' and -sampleRate (and iOS 3's
    -currentHardwareSampleRate) ask it, the preferences through either API
    are the guest's own and go no further, and AudioSessionSetActive and the
    three -setActive: sends tell it once they have answered. What the guest
    then plays and records is at the rate it asks its queue or unit for, which
    goes to the host's queue or unit as it was given, and they convert.
    **m32run --audiosession** puts the cases' steps to an AudioBridge, and
    each of its lines is held to the device's.
    """
    print("\nthe current rate is the one iOS 9 runs at")
    src = read_source("core/src/bridge/audio_bridge.mm")
    get = src[src.index('if (sym == "_AudioSessionGetProperty") {'):]
    get = get[:get.index("// ------------------------------------------------- AudioComponent")]
    arm = lambda code: get[get.index(f"case '{code}'"):][:300]
    setp = src[src.index('if (sym == "_AudioSessionSetProperty") {'):]
    setp = setp[:setp.index('if (sym == "_AudioSessionGetPropertySize") {')]
    active = src[src.index('if (sym == "_AudioSessionSetActive" || sym == "_AudioSessionSetActiveWithFlags") {'):]
    active = active[:active.index("return true;")]
    check("the C API: 'chsr' is the session's rate and 'hwsr' the guest's own, which AudioSessionSetProperty "
          "remembers, and AudioSessionSetActive tells the session once it has answered",
          ("float64(guestSessionRate());" in arm("chsr"), "float64(guest_preferred_rate_);" in arm("hwsr"),
           "preferGuestRate(memory.read<double>(data));" in setp,
           "if (!e) guestSessionWentActive(active);" in active, "[session sampleRate]" in get),
          (True, True, True, True, False))
    sends7 = read_source("core/src/bridge/objc_bridge/msgsend_body_7.mm")
    at = sends7.find('strcmp(sel_name, "currentHardwareSampleRate") == 0')
    rates = sends7[sends7.rfind("if (", 0, at):sends7.find("\n    }\n", at)] if at >= 0 else ""
    names = ("sampleRate", "currentHardwareSampleRate", "preferredSampleRate", "preferredHardwareSampleRate",
             "setPreferredSampleRate:error:", "setPreferredHardwareSampleRate:error:",
             "IOBufferDuration", "preferredIOBufferDuration", "setPreferredIOBufferDuration:error:")
    late = read_source("core/src/bridge/objc_bridge/selectors_slots_settings.mm")
    late = late[late.find("static bool msgSendLateName("):]
    late = late[:late.find("\n}\n")]
    check("AVAudioSession: both spellings of the rates, and the I/O buffer, are answered out of the session, ahead of the send, "
          "behind the late bit, to AVAudioSession's own methods",
          ([n for n in names if f'strcmp(sel_name, "{n}") == 0' not in rates or f'"{n}",' not in late],
           "(cs.more & CachedSel::kLateCase)" in rates and "!super && !stret" in rates,
           'classDescendsFrom(receiverNativeClass(), objc_getClass("AVAudioSession"))' in rates,
           "!guestImplements((void*)receiver, sel_name)" in rates,
           "if (io) audio_.preferGuestIoDuration(value);\n            else audio_.preferGuestRate(value);" in rates,
           "(preferred ? audio_.guestPreferredIoDuration() : audio_.guestIoDuration())" in rates
           and "(preferred ? audio_.guestPreferredRate() : audio_.guestSessionRate());" in rates,
           "cpu.r[1] = static_cast<uint32_t>(bits >> 32);" in rates),
          ([], True, True, True, True, True, True))
    sends9 = read_source("core/src/bridge/objc_bridge/msgsend_body_9.mm")
    at = sends9.find('!strcmp(sel_name, "setActive:withFlags:error:")')
    went = sends9[sends9.rfind("if (", 0, at):sends9.find("\n    }\n", at)] if at >= 0 else ""
    check("...and each of the three -setActive: sends tells the session once it has answered YES",
          ('!strcmp(sel_name, "setActive:error:")' in went, '!strcmp(sel_name, "setActive:withOptions:error:")' in went,
           "ret_buf.data()[0]" in went, "audio_.guestSessionWentActive(active);" in went,
           '"setActive:withFlags:error:",' in late),
          (True, True, True, True, True))
    queues = read_source("core/src/bridge/audio_bridge/call_queues_extfile.mm")
    newin = queues[queues.index('if (sym == "_AudioQueueNewInput") {'):]
    newin = newin[:newin.index("return true;\n    }\n    // The device's own clock")]
    units = read_source("core/src/bridge/audio_bridge/call_services_units.mm")
    check("what the guest records is at the rate it asks for: an input queue is the host's at the guest's own "
          "format, and a unit's stream format goes to the unit as it was given",
          ("memcpy(&q->format, memory.host(fmt), sizeof q->format);" in newin,
           "return AudioQueueNewInput(&q->format, queueInputDone, q," in newin,
           "q->format.mSampleRate =" in newin,
           "AudioUnitSetProperty(unit, id, scope, elem, ptr(data), size);" in units),
          (True, True, False, True))
    _hold_audiosession_to_the_device("rate.")


_DEVICE_REMOTEIO = ROOT / "tests/data/device_remoteio_iphone5_ios9.txt"


def _unitformat_lines(env_changes: dict[str, str]) -> tuple[dict[str, str], str]:
    """The lines of m32run --unitformat under the switches given, and why there are none where there are none."""
    env = dict(os.environ)
    for name in ("IOS32_ERA_AU_FORMAT", "IOS32_UNIT_FORMAT_SYNC", "IOS32_UNIT_SESSION_RATE"):
        env.pop(name, None)
    env.update(env_changes)
    # The image is loaded before the unit is asked, which on a host busy with
    # a build takes minutes.
    try:
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--unitformat"],
                           capture_output=True, text=True, env=env, timeout=600)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {}, f"m32run --unitformat: {e}"
    if r.returncode != 0:
        return {}, f"m32run --unitformat exited {r.returncode}: {(r.stdout + r.stderr)[-300:]}"
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.find("the format an output unit's input has, the guest having set none"):]
    return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M)), ""


@tier("local")
def check_an_output_unit_starts_at_the_sessions_rate() -> None:
    """An output unit the guest sets no format on says the rate 'chsr' says, and plays the guest's sound at it.

    Since 'chsr' and -[AVAudioSession sampleRate] answer the guest's session's
    rate as an iPhone 5 on iOS 9 runs it -- 44100 until the session is made
    active at another -- and no longer the host's, an output unit's input 0
    still came with the host's own rate, 48000 on today's phones. A guest that
    sets no format on its unit and makes its sound at 'chsr' was played at
    48000, off pitch, and one that read the unit's rate and 'chsr' was told
    two. On the device (fw.audiohw.RemoteIO.defaults,
    tests/data/device_remoteio_iphone5_ios9.txt) a RemoteIO unit as it is made
    says rate 0 on every side, Float32 in a buffer per channel -- today's
    layout -- and keeps a rate the guest gives it, 0 among them; a unit with
    no rate can only take the guest's samples at the hardware's, the rate
    'chsr' says. So input 0 of a guest's output unit that meets the hardware
    is given its session's rate, the rest as it came, and the host's unit
    converts: when it is made, or when a callback is set on input 0 of a
    graph's output node, which is not seen made; and again, as the session
    has it then, before the unit is initialised. Its global scope is answered
    with input 0's format and its output scope at input 0's rate. Where the
    device says 0 the bridge says the session's rate: a rate both read alike,
    where a 0 would leave a guest that reads the format and makes its sound at
    its rate with none. A format the guest sets, or a unit it connects to
    input 0, takes it away, as it takes the iPhone OS 2 format, which is given
    after it at the rate input 0 then has.

    **m32run --unitformat** puts it to a Mac's output unit with an AudioBridge's
    session, made active at 22050 between the making and the initialising;
    the arms that run a guest's units are the phone's and are read.
    IOS32_UNIT_SESSION_RATE=0 is the arm that has to see the unit keep its own
    rate while the session's moves.
    """
    print("\nan output unit starts at the session's rate")
    import json
    device = {}
    for line in _DEVICE_REMOTEIO.read_text().splitlines():
        if line and not line.startswith("#"):
            name, value, *_ = line.split("\t")
            device[name] = json.loads(value)
    made = device["audiohw.RemoteIO.defaults"]
    sides = [made[s]["format"] for s in ("input.bus0", "output.bus0", "input.bus1", "output.bus1")]
    check("the device: a RemoteIO unit as it is made says rate 0 on every side, Float32 in a buffer per channel, "
          "while 'chsr' and -sampleRate say 44100",
          ([f["rate"] for f in sides], {(f["flags"], f["bytesPerFrame"], f["channels"], f["bits"]) for f in sides},
           device["audiohw.AudioSessionGetProperty.CurrentHardwareSampleRate"]["value"],
           device["audiohw.AVAudioSession.values"]["sampleRate"]),
          ([0, 0, 0, 0], {("0x00000029", 4, 2, 32)}, 44100, 44100))
    held = {r: device[f"audiofiles.format.lpcm.s16.{r}.1.RemoteIO.StreamFormat.input0"] for r in ("22050", "rate0")}
    check("...and keeps the rate the guest gives input 0, 22050 or 0",
          [(h["status"], h["held"]["rate"]) for h in held.values()], [(0, 22050), (0, 0)])

    src = read_source("core/src/bridge/audio_bridge.mm")

    def body(head: str) -> str:
        at = src.find(head)
        return src[at:src.find("\n}\n", at)] if at >= 0 else ""

    meets = body("bool outputUnitMeetsHardware(void* unit) {")
    rate = body("bool giveUnitSessionRate(void* unit_p, double rate, int* status) {")
    era = body("bool giveUnitEraFormat(void* unit_p, int* status) {")
    give = body("void AudioBridge::giveStartingFormat(void* unit, const char* at) {")
    follow = body("void AudioBridge::followSessionRate(void* unit, const char* at) {")
    check("input 0 of an output unit that meets the hardware is given the rate alone, the rest as it has it",
          ("desc.componentType == kAudioUnitType_Output" in meets,
           "desc.componentSubType != kAudioUnitSubType_GenericOutput" in meets,
           "if (!(rate > 0) || !outputUnitMeetsHardware(unit_p)) return false;" in rate,
           re.findall(r"\bf\.m\w+ = [^;]*;", rate)),
          (True, True, True, ["f.mSampleRate = rate;"]))
    check("...the session's rate, before the iPhone OS 2 format, which keeps the rate input 0 then has",
          ("const double rate = guestSessionRate();" in give,
           -1 < give.find("giveUnitSessionRate(unit, rate, &st)") < give.find("giveUnitEraFormat(unit, &st)"),
           "if (chan && chan->guest_set_format) return;" in give,
           re.findall(r"\bf\.mSampleRate = [^;]*;", era)),
          (True, True, True, ["f.mSampleRate = 44100.0;"]))
    units = read_source("core/src/bridge/audio_bridge/call_services_units.mm")
    new = units[units.index('if (sym == "_AudioComponentInstanceNew") {'):]
    new = new[:new.index('if (sym == "_AudioComponentInstanceDispose") {')]
    init = units[units.index('if (sym == "_AudioUnitInitialize" || sym == "_AudioUnitUninitialize") {'):]
    init = init[:init.index('NSLog(@"ios32: %s(unit %p) -> %d"')]
    check("a unit starts at it when it is made, or when a callback is set on input 0 of one not seen made",
          ('if (st == noErr) giveStartingFormat(inst, "its making");' in new,
           'if (input == 0) giveStartingFormat(unit, "its node\'s input callback");' in units,
           'if (elem == 0) giveStartingFormat(unit, "its render callback");' in units),
          (True, True, True))
    check("...and has the rate the session has then before it is initialised, unless the guest set its own",
          (-1 < init.find('if (sym == "_AudioUnitInitialize") followSessionRate(unit, "its initialising");')
           < init.find("? AudioUnitInitialize(unit)"),
           "if (!unit || !unitSessionRateOn() || !hasStartingFormat(unit)) return;" in follow,
           "if (chan && chan->guest_set_format) return;" in follow,
           "const double rate = guestSessionRate();" in follow,
           "if (!giveUnitSessionRate(unit, rate, &st)) {" in follow,
           "if (chan) syncChannelFormat(*chan);" in follow),
          (True,) * 6)
    files = read_source("core/src/bridge/audio_bridge/call_units_files.mm")
    get = files[files.index('if (sym == "_AudioUnitGetProperty") {'):]
    get = get[:get.index('if (sym == "_AudioUnitRender") {')]
    setp = units[units.index('if (sym == "_AudioUnitSetProperty") {'):]
    connect = setp[setp.find("if (cst == noErr && c.sourceAudioUnit && c.destInputNumber == 0 &&"):]
    connect = connect[:connect.find("ret(static_cast<uint32_t>(cst));")]
    check("element 0 says the rate on every side, and the guest's own format or a unit connected to input 0 "
          "takes it away",
          ("const bool started = id == kAudioUnitProperty_StreamFormat && elem == 0 &&" in get,
           "if (started && scope == kAudioUnitScope_Global) scope = kAudioUnitScope_Input;" in get,
           "started && scope == kAudioUnitScope_Output && unitSessionRateOn() &&" in get,
           "memory.write<double>(data, given.sample_rate);" in get,
           "if (elem == 0) dropStartingFormat(unit);" in setp,
           "hasStartingFormat(unit)) {" in connect, "dropStartingFormat(unit);" in connect,
           "dropStartingFormat(inst);" in units),
          (True,) * 8)
    check("IOS32_UNIT_SESSION_RATE=0 gives no unit the rate, and docs/debugging.md says so",
          ('const char* v = getenv("IOS32_UNIT_SESSION_RATE");' in src,
           "const bool rate_on = unitSessionRateOn(), era_on = eraUnitFormatOn();" in give,
           "`IOS32_UNIT_SESSION_RATE=0`" in read_source("docs/debugging.md")),
          (True, True, True))

    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    on, why = _unitformat_lines({})
    check("m32run --unitformat answers", why, "")
    if not why and on.get("an output unit") != "made":
        # A host with no output unit to ask; the rules above are still read.
        print("  (no output unit on this host: the unit is not asked)")
        return
    off, why_off = _unitformat_lines({"IOS32_UNIT_SESSION_RATE": "0"})
    no_era, why_no_era = _unitformat_lines({"IOS32_ERA_AU_FORMAT": "0"})
    check("...and with each switch", (why_off, why_no_era), ("", ""))
    layout = sides[0]
    today = (f"flags {int(layout['flags'], 16):#x}, {layout['bytesPerFrame']} B/frame, {layout['channels']} ch, "
             f"{layout['bits']} bits, a buffer per channel")
    check("this host's output unit is made with the device's layout, at a rate of its own",
          (on.get("its input, nothing set"), on.get("its input's rate, nothing set", "0") not in ("0", "-")),
          (today, True))
    check("a guest's unit starts at its session's rate, 44100, which 'chsr' says, the layout as it came",
          (on.get("the guest's session runs at"), on.get("a guest's unit is given its session's rate"),
           on.get("...and the unit takes that rate"), on.get("its input's rate, for the guest"),
           on.get("its input, for the guest")),
          ("44100", "yes", "yes", "44100", today))
    check("...an iPhone OS 2 guest's at it too, and at the session's 22050 when it is initialised, with "
          "IOS32_ERA_AU_FORMAT=0 as well",
          (on.get("its input's rate, for that guest"), on.get("the session made active at 22050 runs at"),
           on.get("its input's rate, as it is initialised"), on.get("its input's rate, initialised"),
           no_era.get("its input's rate, as it is initialised"), no_era.get("its input's rate, initialised")),
          ("44100", "22050", "22050", "22050", "22050", "22050"))
    check("...and neither a mixer nor the generic output unit is given it",
          (on.get("...or the session's rate"), on.get("a generic output unit is given the rate")),
          ("no", "no"))
    host = off.get("its input's rate, nothing set")
    check("with IOS32_UNIT_SESSION_RATE=0 the unit keeps the rate it came with while the session's is 22050",
          (off.get("a guest's unit is given its session's rate"), off.get("its input's rate, for the guest"),
           off.get("its input's rate, as it is initialised"), off.get("its input's rate, initialised"),
           off.get("the session made active at 22050 runs at"), host not in (None, "22050")),
          ("no", host, host, host, "22050", True))
