"""What m32run's probes report about the bridge: protocols, dispatch, threads and mutexes, signals, encodings."""

from __future__ import annotations

from pathlib import Path
import functools
import json
import os
import re
import subprocess
import sys
import tempfile

from tests.harness import (DISPATCH_APP, DISPATCH_IMAGE, M32RUN, PRIMARY, PRIMARY_IMAGE, ROOT, asm_image, check, field, fixture,
                           fixture_image, read_source, run_m32run)
from tests.harness import mix_args, tier  # noqa: E402
from tools import fixtures
from tools.m32 import MachO


@tier("mac")
def check_registered_encodings():
    """Which encoding a guest method is registered under.

    The guest's own metadata describes its methods in a 32-bit ABI's terms --
    CGFloat is `f` there and `d` here, NSInteger `i` and `q`, BOOL `c` and `B`
    -- and the encoding a method is registered under is what decides how the
    framework that calls it reads the result. Two sources were consulted and
    neither answers for a delegate: the class hierarchy is silent because
    UIViewController does not declare tableView:heightForRowAtIndexPath:, and
    the guest's own metadata is the wrong ABI.

    So the height came back as a float in the register a float goes in, UIKit
    read a CGFloat out of the one a CGFloat comes back in, and every row of
    a guest's list was zero points high -- the labels are laid out inside the
    cell and keep their own size, so each one drew over the section header
    beneath it.

    The third source is the protocols the process has loaded, and the probe
    registers one of its own so this asks the same question on any host.
    """
    print("\nthe encoding a guest method is registered under")
    pairs = [
        # The shape that broke: a CGFloat the guest calls a float.
        ("ios32ProbeHeight:", "f16@0:4@8"),
        # And the other width that differs between the two ABIs.
        ("ios32ProbeCount:", "i16@0:4@8"),
        # A selector the protocol declares as something else entirely. Nothing
        # stops a guest naming its own method after one, so agreeing about the
        # method is the whole of what makes consulting the protocol safe.
        ("ios32ProbeObject:", "i16@0:4@8"),
        # Same selector, a signature that is not the one declared.
        ("ios32ProbeHeight:", "f20@0:4@8@12"),
        # And a name no protocol has.
        ("ios32NoSuchSelector:", "f16@0:4@8"),
        # A delegate's object answer the guest declared as an int, and the
        # same selector with an argument that is not the declared one.
        ("ios32ProbeView:titleForRow:", "i16@0:4@8i12"),
        ("ios32ProbeView:titleForRow:", "i16@0:4@8@12"),
        # One that takes a framework struct by value, which the framework's
        # callers pass at today's width whatever declares the method.
        ("ios32NoSuchSelector:withRange:", "v20@0:4@8{_NSRange=II}12"),
        ("ios32NoSuchSelector:inRect:", "v28@0:4@8{CGRect={CGPoint=ff}{CGSize=ff}}12"),
    ]
    argv = [x for pair in pairs for x in pair]
    r = subprocess.run([str(M32RUN), "--protoenc", *argv],
                       capture_output=True, text=True)
    if r.returncode != 0:
        check("m32run answers for encodings", r.stderr.strip(), "")
        return
    got = dict(line.split("\t", 1) for line in r.stdout.splitlines())

    check("a guest's CGFloat is registered as the host spells it",
          got["ios32ProbeHeight: f16@0:4@8"], "d24@0:8@16")
    check("...and its NSInteger likewise",
          got["ios32ProbeCount: i16@0:4@8"], "q24@0:8@16")
    check("a selector a protocol declares as something else keeps the guest's",
          got["ios32ProbeObject: i16@0:4@8"], "i16@0:4@8")
    check("...as does one whose signature is not the declared one",
          got["ios32ProbeHeight: f20@0:4@8@12"], "f20@0:4@8@12")
    check("...and one no protocol declares at all",
          got["ios32NoSuchSelector: f16@0:4@8"], "f16@0:4@8")
    # A guest that declared a picker's row title as an int and returned a
    # string: on a device the encoding is never read, and here the framework
    # was handed the string's bare guest address. Only the return, and only in
    # a delegate's shape where every argument agrees; ios32ProbeObject: above,
    # one argument and no caller in front of it, keeps the guest's int.
    check("a delegate's object answer the guest declared as an int is an object",
          got["ios32ProbeView:titleForRow: i16@0:4@8i12"], "@32@0:8@16q24")
    check("...but not where an argument disagrees as well",
          got["ios32ProbeView:titleForRow: i16@0:4@8@12"], "i16@0:4@8@12")
    # A guest's exchanged twin of -replaceCharactersInRange:withString: read its
    # string out of the range's length.
    check("a framework struct in an undeclared method is registered at today's width",
          got["ios32NoSuchSelector:withRange: v20@0:4@8{_NSRange=II}12"],
          "v20@0:4@8{_NSRange=QQ}12")
    check("...a CGRect likewise",
          got["ios32NoSuchSelector:inRect: v28@0:4@8{CGRect={CGPoint=ff}{CGSize=ff}}12"],
          "v28@0:4@8{CGRect={CGPoint=dd}{CGSize=dd}}12")


@tier("mac")
def check_encodings() -> None:
    """Which method type encodings get a trampoline, and what they marshal to.

    A method with no trampoline cannot be reached from native code at all, and
    every string below is an exact one out of a device log, where about
    twenty methods got none. `Vector2D` is the guest's own 2-D vector --
    `union { struct { float x, y; }; float v[2]; }` -- so it is in the
    signature of every method that takes or returns a position, and the parser
    refused unions outright.

    The layout is pinned and not just the acceptance, because the way an
    aggregate goes wrong on arm64 says nothing: two floats are homogeneous and
    ride in the SIMD registers, and the same eight bytes described any other
    way ride in the core ones. Both sizes are checked because the guest's
    CGFloat is four bytes and the host's is eight, so the two layouts are
    genuinely different and a struct is rewritten between them field by field.
    """
    print("\nObjective-C type encodings")
    fixtures = [
        # Refused before unions were understood.
        "v16@0:4{Vector2D=(?={?=ff}[2f])}8",
        "@24@0:4i8i12{Vector2D=(?={?=ff}[2f])}16",
        "{Vector2D=(?={?=ff}[2f])}8@0:4",
        'v8@?0@"NSError"4',
        # A block that is handed a block, whose own types come with it.
        'v16@?0@"NSURL"4@"NSData"8@?<v@?>12',
        'v20@?0@4@"NSURLRequest"8@?<v@?@"<NSCopying>"@?<c@?q>>12i16',
        "v20@0:4{sockaddr_in=CCS{in_addr=I}[8c]}8",
        # The three properties of a union, one fixture each: overlaid, so as
        # wide as its widest member; described by a member, so refused when no
        # member is the whole of it; and refused when the members disagree
        # about which register file they travel in.
        "v12@0:4{W=(u=ff)}8",
        "v12@0:4{W=(u=q[2i])}8",
        "v12@0:4{W=(u=if)}8",
        # An array is N consecutive elements and nothing else.
        "v12@0:4{CloudTexture=i[2I]}8",
        # A struct with object fields that a guest puts inside an NSValue.
        "v12@0:4{_Information=@@II}8",
        # And the shapes that already worked, which the rewrite must not move.
        "v16@0:4{CGRect={CGPoint=dd}{CGSize=dd}}8",
        "{_NSRange=QQ}8@0:4",
        # -[CALayer setTransform:], sixteen CGFloats, and the struct the
        # hand-written list of geometry types was missing.
        "v80@0:4{CATransform3D=dddddddddddddddd}8",
        # The other side of the same question: these `d` fields are real
        # doubles, so the guest passes eight bytes each just as the host does.
        "v24@0:4{CLLocationCoordinate2D=dd}8",
        # CMTime: anonymous, and its two q fields are real int64s in the guest.
        "v32@0:4{?=qiIq}8",
        "v56@0:4{?={?=qiIq}{?=qiIq}}8",
        "v12@0:4{S=b3b5}8",
        # A long double, which is a double on both sides and never a CGFloat.
        "D8@0:4",
        "v16@0:4D8",
        # An array parameter, which is a pointer.
        "v12@0:4[3d]8",
        "v20@0:4@8[4i]12@16",
        "v12@0:4[3[3f]]8",
        "[4i]8@0:4",
        # Bitfields, as the bytes their bits take: three bits returned, a
        # decimal's thirty-two ahead of its mantissa, six between two ints and
        # a char.
        "{F=b1b1b1}12@0:4@8",
        "@28@0:4{?=b8b4b1b1b18[8S]}8",
        "{D=IIb1b1b1b1b1b1C@}8@0:4",
        "v25@0:4^{CGRect={CGPoint=dd}{CGSize=dd}}8^i12^i16^i20{F=b1b1b1}24",
        # ...and the ones the two sides lay out differently.
        "v12@0:4{Z=ib0i}8",
        "v16@0:4{W=b20b20}8",
        # A union taken by value: sixteen bytes however it is spelled.
        "I24@0:4(?=[16c]{h=[8c][8c]})8",
        "(?=[16c]{h=[8c][8c]})8@0:4",
        # ...one whose members travel in different registers, still refused.
        "v24@0:4(?=iqIQfdB@@@i)8",
        # ...one whose widest member is a struct of structs, which the
        # flattening lays out four bytes short of the twenty its compiler
        # gave it.
        "v28@0:4(E=C{A=CCC}{K=CCC{S=CiiS}}{U=Ci^v^v})8",
        "(E=C{A=CCC}{K=CCC{S=CiiS}}{U=Ci^v^v})8@0:4",
        # And a C++ class, whose encoding leaves out what its members are:
        # sixteen bytes of frame for what reads as eight.
        "@28@0:4{W<P, void>={F<P, void>={C<void (G::*)(P), void (*)(P)>=^{G}}}{K={H=b12b18b2}}}8B24",
        "{V<O<E>, std::allocator<O<E> > >=}8@0:4",
        "{String=(Data=[16c]*)ii}8@0:4",
    ]
    r = subprocess.run([str(M32RUN), "--encoding", *fixtures],
                       capture_output=True, text=True)
    if r.returncode != 0:
        check("m32run describes encodings", r.stderr.strip(), "")
        return
    got = dict(line.split("\t", 1) for line in r.stdout.splitlines())

    # setPos: -- a Vector2D is two floats however the union spells it, which is
    # both the right layout and the right register file.
    check("a union argument flattens to its widest member",
          got["v16@0:4{Vector2D=(?={?=ff}[2f])}8"],
          "ok ret=0 a0=4 a1=4 a2={ff}/8/8")
    # initType:No:Pos: -- the union is the last of five arguments, so a parser
    # that stopped at it took the two ints with it.
    check("...wherever in the signature it appears",
          got["@24@0:4i8i12{Vector2D=(?={?=ff}[2f])}16"],
          "ok ret=4 a0=4 a1=4 a2=4 a3=4 a4={ff}/8/8")
    # GetPos, which returns one: eight bytes on both sides, so it comes back in
    # registers rather than through a caller's buffer.
    check("a union return flattens the same way",
          got["{Vector2D=(?={?=ff}[2f])}8@0:4"],
          "ok ret={ff}/8/8 a0=4 a1=4")
    # A block a guest hands Foundation. Nothing to do with unions: the
    # class name in `@"NSError"` was skipped one quote short, and `NSError"`
    # then read as an inout qualifier, an unsigned short and a syntax error.
    check("a block argument declared with its class parses",
          got['v8@?0@"NSError"4'], "ok ret=0 a0=4 a1=4")
    # The block's own argument may be a block, and the compiler writes what
    # that one takes in brackets behind its `?`. Read as the next argument,
    # the bracket refused the whole signature, and a guest that put such a
    # block in a dictionary handed Foundation its bare address.
    check("a block that is handed a block parses, its argument's own types stepped over",
          got['v16@?0@"NSURL"4@"NSData"8@?<v@?>12'], "ok ret=0 a0=4 a1=4 a2=4 a3=4")
    check("...with a protocol's brackets and a block of a block's inside them",
          got['v20@?0@4@"NSURLRequest"8@?<v@?@"<NSCopying>"@?<c@?q>>12i16'],
          "ok ret=0 a0=4 a1=4 a2=4 a3=4 a4=4")
    # A nested struct and an array in one aggregate: 1 + 1 + 2 + 4 + 8 = 16,
    # which is the size sockaddr_in really is.
    check("a nested struct and an array lay out together",
          got["v20@0:4{sockaddr_in=CCS{in_addr=I}[8c]}8"],
          "ok ret=0 a0=4 a1=4 a2={CCSIcccccccc}/16/16")

    check("a union is as wide as its widest member, not the sum",
          got["v12@0:4{W=(u=ff)}8"], "ok ret=0 a0=4 a1=4 a2={f}/4/4")
    # `union { long long q; int i[2]; }` is eight-aligned in the guest through
    # `q` and four through `i[2]`, and both are eight bytes wide -- so neither
    # member describes the whole union and there is nothing to guess between.
    check("a union no member describes is refused",
          got["v12@0:4{W=(u=q[2i])}8"], "refused")
    # The one that would be silent: `f` alone is homogeneous and rides in the
    # SIMD registers, `i` alone rides in the core ones, and picking either puts
    # half the callers' values in the wrong register file with no diagnostic.
    check("a union whose members travel differently is refused",
          got["v12@0:4{W=(u=if)}8"], "refused")

    check("an array is its element repeated", got["v12@0:4{CloudTexture=i[2I]}8"],
          "ok ret=0 a0=4 a1=4 a2={iII}/12/12")

    # The other way the two sizes come apart, and the one an NSValue is laid
    # out by: an object field is a guest word and a host pointer. A guest wraps
    # this struct, so Foundation took twenty-four bytes out of the sixteen the
    # guest set aside and wrote twenty-four back over them -- across the saved
    # r4 of the frame that asked, which returned into a loop with its counter
    # pointing at __objc_methname. See the NSValue case in msgSend.
    check("an object field is four bytes there and eight here",
          got["v12@0:4{_Information=@@II}8"],
          "ok ret=0 a0=4 a1=4 a2={@@II}/16/24")

    # CGFloat is the whole reason the two sizes are tracked separately.
    check("a CGRect is still four floats here and four doubles there",
          got["v16@0:4{CGRect={CGPoint=dd}{CGSize=dd}}8"],
          "ok ret=0 a0=4 a1=4 a2={dddd}/16/32")
    check("an NSRange is still two guest words",
          got["{_NSRange=QQ}8@0:4"], "ok ret={QQ}/8/16 a0=4 a1=4")
    # A CGFloat matrix is half as wide in the guest, the same way CGRect is.
    # Missing from the list this used to be, every -[CALayer setTransform:]
    # from a guest read a 64-byte matrix as 128.
    check("a CATransform3D narrows like the rest of the geometry",
          got["v80@0:4{CATransform3D=dddddddddddddddd}8"],
          "ok ret=0 a0=4 a1=4 a2={dddddddddddddddd}/64/128")
    # And a struct of real doubles does not narrow. Asked because the list is
    # generated now: a rule that narrowed every `d` field would take this one
    # with it, and a coordinate is the one place that would be silent.
    check("a struct of real doubles keeps its width",
          got["v24@0:4{CLLocationCoordinate2D=dd}8"],
          "ok ret=0 a0=4 a1=4 a2={dd}/16/16")
    # And a CMTime's value and epoch are int64s on both sides: six guest words,
    # not the four an NSInteger reading made of it. Everyplay's
    # -startSessionAtSourceTime: raised CMTIME_IS_NUMERIC on every frame.
    check("a CMTime is six guest words, as wide as the host's",
          got["v32@0:4{?=qiIq}8"], "ok ret=0 a0=4 a1=4 a2={qiIq}/24/24")
    check("...and a CMTimeRange is two of them",
          got["v56@0:4{?={?=qiIq}{?=qiIq}}8"],
          "ok ret=0 a0=4 a1=4 a2={qiIqqiIq}/48/48")
    # A run of bitfields is the bytes its bits take, which is how the guest's
    # ABI lays it out: eight bits are one byte.
    check("a run of bitfields is its bytes", got["v12@0:4{S=b3b5}8"],
          "ok ret=0 a0=4 a1=4 a2={C}/1/1")
    check("three bits are one byte, returned",
          got["{F=b1b1b1}12@0:4@8"], "ok ret={C}/1/1 a0=4 a1=4 a2=4")
    check("a decimal is twenty bytes on both sides",
          got["@28@0:4{?=b8b4b1b1b18[8S]}8"],
          "ok ret=4 a0=4 a1=4 a2={CCCCSSSSSSSS}/20/20")
    check("bits between other members keep their place",
          got["{D=IIb1b1b1b1b1b1C@}8@0:4"], "ok ret={IICC@}/16/24 a0=4 a1=4")
    check("a byte of bits at the end of a frame its compiler did not round",
          got["v25@0:4^{CGRect={CGPoint=dd}{CGSize=dd}}8^i12^i16^i20{F=b1b1b1}24"],
          "ok ret=0 a0=4 a1=4 a2=4 a3=4 a4=4 a5=4 a6={C}/1/1")
    check("a zero width and a run that crosses a word are refused",
          (got["v12@0:4{Z=ib0i}8"], got["v16@0:4{W=b20b20}8"]), ("refused", "refused"))
    check("a long double is two words, returned and taken",
          (got["D8@0:4"], got["v16@0:4D8"]),
          ("ok ret=8 a0=4 a1=4", "ok ret=0 a0=4 a1=4 a2=8"))
    check("an array parameter is a pointer, and nothing returns one",
          (got["v12@0:4[3d]8"], got["v20@0:4@8[4i]12@16"], got["v12@0:4[3[3f]]8"],
           got["[4i]8@0:4"]),
          ("ok ret=0 a0=4 a1=4 a2=4", "ok ret=0 a0=4 a1=4 a2=4 a3=4 a4=4",
           "ok ret=0 a0=4 a1=4 a2=4", "refused"))
    check("a union by value is the member that is the whole of it",
          (got["I24@0:4(?=[16c]{h=[8c][8c]})8"], got["(?=[16c]{h=[8c][8c]})8@0:4"]),
          ("ok ret=4 a0=4 a1=4 a2={cccccccccccccccc}/16/16",
           "ok ret={cccccccccccccccc}/16/16 a0=4 a1=4"))
    check("...and is refused where its members travel differently",
          got["v24@0:4(?=iqIQfdB@@@i)8"], "refused")
    check("...or where the flattening loses a nested struct's padding",
          (got["v28@0:4(E=C{A=CCC}{K=CCC{S=CiiS}}{U=Ci^v^v})8"],
           got["(E=C{A=CCC}{K=CCC{S=CiiS}}{U=Ci^v^v})8@0:4"]),
          ("refused", "refused"))
    check("a C++ class stays refused: its frame says it is not what its encoding spells",
          (got["@28@0:4{W<P, void>={F<P, void>={C<void (G::*)(P), void (*)(P)>=^{G}}}{K={H=b12b18b2}}}8B24"],
           got["{V<O<E>, std::allocator<O<E> > >=}8@0:4"],
           got["{String=(Data=[16c]*)ii}8@0:4"]),
          ("refused",) * 3)


@tier("local")
def check_formats() -> None:
    """How many of the guest's words each printf conversion eats.

    Every fixture below is one conversion followed by a plain `%d`, and the
    `%d` is the whole point: a conversion that takes the wrong number of words
    does not fail or print nonsense, it shifts every argument after it by one
    and prints the neighbour. Inside a sentence the guest composed that is a
    number which looks exactly like an answer -- a guest put a score in a tweet
    and the person reading it was the only check there was.

    So the trailing `%d` is always 6264 and it always has to come back 6264.
    750 and 6264 are the two numbers from that report, kept here because what
    went wrong is easier to recognise than to describe.

    The widths are the guest's and not this host's, which is where three of
    these were wrong. `l` is one word because a 32-bit long is four bytes and
    only `ll` is two; `q` is Darwin's own spelling of `ll` and `j` is intmax_t,
    so those are two on their own; `z` and `t` are one, the guest's size_t and
    ptrdiff_t being four bytes. A `*` width is not in the string at all but a
    word ahead of the value it measures.

    m32run poisons the argument area with 0xDEADBEEF rather than clearing it,
    so a conversion reading one word too far comes back -559038737 instead of
    the nought that would have looked like a plausible thing to have been
    given. A fixture built on a zeroed stack passes either way.
    """
    print("\nGuest printf arguments")
    # Each case is a format string followed by the words the guest pushed:
    # the first into r3, the rest onto the stack, which is where a caller of
    # stringWithFormat: leaves them.
    cases = [
        # The plain one, and the plain one twice -- r3, then the stack.
        ("d %d", ["750"]),
        ("dd %d %d", ["750", "6264"]),
        # A 64-bit value is two words and is not padded to an eight-byte slot:
        # iOS aligns it to four, so one reaching the end of the core registers
        # is split between r3 and the stack. See Args::next64.
        ("lld %lld %d", ["750", "0", "6264"]),
        ("qd %qd %d", ["750", "0", "6264"]),
        ("jd %jd %d", ["750", "0", "6264"]),
        # ...and the ones that are only 64-bit on a 64-bit host.
        ("ld %ld %d", ["750", "6264"]),
        ("lu %lu %d", ["750", "6264"]),
        ("zd %zd %d", ["750", "6264"]),
        ("td %td %d", ["750", "6264"]),
        # A variadic float is promoted to double, so it is two words wherever
        # it lands. 0x400C0000_00000000 is 3.5, low half first.
        ("f %.1f %d", ["0", "0x400C0000", "6264"]),
        ("e %e %d", ["0", "0x400C0000", "6264"]),
        # An object, a string and a character are one word each. A handle of
        # zero is no object, which is the answer the guest would see for a nil
        # it passed; what is under test is that it costs one word either way.
        ("at %@ %d", ["0", "6264"]),
        ("c %c %d", ["65", "6264"]),
        ("s %s %d", ["0", "6264"]),
        # An escaped percent is not a conversion and takes nothing.
        ("pct %% %d", ["6264"]),
        # A width or precision spelt `*` is a word of its own, in front of the
        # value. Read as part of the string it left the value one slot late --
        # and handed snprintf a conversion still asking for an argument, which
        # it answered out of this host's own registers.
        ("star %*d %d", ["5", "750", "6264"]),
        ("prec %.*f %d", ["2", "0", "0x400C0000", "6264"]),
        # A short and a char arrive promoted to a whole word, so the top of it
        # is whatever the guest happened to have there. The conversion is what
        # says how much of the word was ever the value.
        ("hd %hd %d", ["70000", "6264"]),
        ("hhd %hhd %d", ["300", "6264"]),
        # Foundation's own unichar, which C has no conversion for. Left
        # unimplemented it was copied out as it stood *and took no word*, so
        # every value after it in the same string came out of the wrong slot.
        # A game names the digits of its clocks with it -- one image per
        # character -- so it asked UIKit for an image with a literal `%C` in the
        # name, got nil for every digit, and drew its times as a pair of colons
        # with nothing between them.
        ("uni %C %d", ["48", "6264"]),
        ("uniw %3C %d", ["48", "6264"]),
        ("unijp %C %d", ["12354", "6264"]),
        # Positional arguments, which name the one they take and may take it
        # again or out of order. A guest builds its layout grammar with `%1$@`
        # three times, and unread the regular expression came out wrong.
        ("pos %2$d %1$d %2$d", ["750", "6264"]),
        ("posf %2$.1f %1$d", ["750", "0", "0x400C0000"]),
        # A letter that is no conversion, written as Foundation writes it --
        # the % dropped, any flags kept, the letter, and no word taken. Asked
        # of the Mac's: @"%@%&%@" over A, B, C is "A&B", and @"a%5&b" is
        # "a5&b". Nine apps of pass 12 glue a query string with "%@%&%@".
        ("amp %&%d", ["750"]),
        ("ampw %5& %d", ["750"]),
        ("info %Info %d", ["750"]),
        # A word that points into guest memory at something that is no
        # object: the probe's own scratch, poisoned with 0xDEADBEEF, so its
        # first word is no class. Asked whether it was a class, it took the
        # launcher down in class_isMetaClass.
        ("bytes %@ %d", ["0x50030100", "6264"]),
        # A string longer than any buffer this side might have written it
        # through: "str:N" is the address of N bytes, a to z over and over, and
        # "wstr:N" of N UTF-16 units. Each conversion once went through 512
        # bytes of stack and came back as its first 511, which is still a
        # string -- a guest that kept an encrypted record as text and read it
        # back through `%s` got one that no longer decrypted, and quit.
        ("long %s %d", ["str:2000", "6264"]),
        ("longw %S %d", ["wstr:6000", "6264"]),
        ("longpad %-3000s| %d", ["str:5", "6264"]),
        ("longnum %600d %d", ["750", "6264"]),
        ("edge %s %d", ["str:511", "6264"]),
        ("edge1 %s %d", ["str:512", "6264"]),
        ("cut %.600s %d", ["str:2000", "6264"]),
    ]
    argv = []
    for fmt, words in cases:
        argv += ["--format", fmt, *words]
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", *argv],
                       capture_output=True, text=True)
    if r.returncode != 0:
        check("m32run formats guest arguments", r.stderr.strip(), "")
        return
    got = dict(line.split("\t", 1) for line in r.stdout.splitlines()
               if "\t" in line)

    check("a plain conversion reads r3", got["d %d"], "d 750")
    check("...and the next one the stack", got["dd %d %d"], "dd 750 6264")

    check("a long long is two words", got["lld %lld %d"], "lld 750 6264")
    check("...and so is Darwin's quad", got["qd %qd %d"], "qd 750 6264")
    check("...and so is intmax_t", got["jd %jd %d"], "jd 750 6264")

    check("a 32-bit long is one word", got["ld %ld %d"], "ld 750 6264")
    check("...signed or not", got["lu %lu %d"], "lu 750 6264")
    check("a 32-bit size_t is one word", got["zd %zd %d"], "zd 750 6264")
    check("a 32-bit ptrdiff_t is one word", got["td %td %d"], "td 750 6264")

    check("a double is two words", got["f %.1f %d"], "f 3.5 6264")
    check("...however it is spelt", got["e %e %d"], "e 3.500000e+00 6264")

    check("an object is one word", got["at %@ %d"], "at (null) 6264")
    check("...and a word that names no object is written as nil",
          got["bytes %@ %d"], "bytes (null) 6264")
    check("a character is one word", got["c %c %d"], "c A 6264")
    check("a string pointer is one word", got["s %s %d"], "s  6264")
    check("an escaped percent is no word at all", got["pct %% %d"], "pct % 6264")

    check("a starred width is a word of its own",
          got["star %*d %d"], "star   750 6264")
    check("...and so is a starred precision",
          got["prec %.*f %d"], "prec 3.50 6264")

    check("a unichar is one word", got["uni %C %d"], "uni 0 6264")
    check("...and takes a width like any other",
          got["uniw %3C %d"], "uniw   0 6264")
    check("...and is a character rather than a byte",
          got["unijp %C %d"], "unijp \u3042 6264")

    check("a positional argument is the one it names, as often as it is named",
          got["pos %2$d %1$d %2$d"], "pos 6264 750 6264")
    check("...and a positional double is still two words",
          got["posf %2$.1f %1$d"], "posf 3.5 750")
    check("a short is as much of the word as it declares",
          got["hd %hd %d"], "hd 4464 6264")
    check("...and a char less still", got["hhd %hhd %d"], "hhd 44 6264")
    check("a letter that is no conversion is the letter, and takes no word",
          (got["amp %&%d"], got["info %Info %d"]), ("amp &750", "info Info 750"))
    check("...with whatever flags came between it and the %",
          got["ampw %5& %d"], "ampw 5& 750")

    def run(n: int) -> str:
        return "".join(chr(ord("a") + k % 26) for k in range(n))

    check("a string is written whole, however long it is",
          got["long %s %d"], "long " + run(2000) + " 6264")
    check("...and so is a run of unichars",
          got["longw %S %d"], "longw " + run(6000) + " 6264")
    check("...and a width wider than any buffer",
          got["longpad %-3000s| %d"], "longpad abcde" + " " * 2995 + "| 6264")
    check("...and a number padded past one",
          got["longnum %600d %d"], "longnum " + " " * 597 + "750 6264")
    check("...and one byte either side of where the cut was",
          (got["edge %s %d"], got["edge1 %s %d"]),
          ("edge " + run(511) + " 6264", "edge1 " + run(512) + " 6264"))
    check("a precision is still the cut the guest asked for",
          got["cut %.600s %d"], "cut " + run(600) + " 6264")


@tier("local")
def check_protocols() -> None:
    """The protocol runtime calls, over the image's own protocol_t records.

    A protocol reaches these calls as one of two things. objc_getProtocol
    answers with an opaque token -- a tagged index, never an address -- and
    everything about it comes from the host runtime. @protocol(Foo) is the
    address of a protocol_t in the guest's own image, which the host runtime
    has never registered and must not be handed: the fields sit at different
    offsets on the two sides, and giving one to libobjc reads a name pointer
    where the guest wrote none. So the second kind is read out of guest memory
    field by field, and that is what is under test here.

    Every expected value below is in the binary rather than in this emulator's
    opinion of itself. The primary image's __objc_protolist has its records;
    UIApplicationDelegate's has instanceMethods null, optionalInstanceMethods
    a method_list_t of entsize 12 whose first entry is
    applicationDidFinishLaunching:, and a protocol_list_t of count 1 naming the
    NSObject record, which itself declares required instance methods including
    -isEqual: with the encoding c12@0:4@8. How many of each the image has is
    the image's, and is read from the private overlay's fixture-values.toml.
    A fixture written here could not have caught a wrong offset: it would be
    laid out from the same constants the reader uses and agree with itself
    whatever they were.
    """
    print("\nProtocols")
    counted = fixtures.values("check_protocols")
    if counted is None:
        print(f"  \033[33mskip\033[0m no [check_protocols] in {fixtures.VALUES_FILE}: how many records the "
              "image's own protocols have")
    out = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
        capture_output=True, text=True,
    ).stdout
    out = re.sub(r"\033\[[0-9;]*m", "", out)
    got = dict(re.findall(r'^  (\S.*?)\s\s+(-?\d+|".*")$', out, re.M))
    want = {
        "protocols the image declares": counted and str(counted["protocols"]),
        # A frame chain into a page closed under it, which the span table still
        # calls mapped: the walk names what it read and stops. It read through
        # the table, and a guest thread back from a sleep while the next launch
        # emptied the window ended the launcher in the line meant to explain it.
        "a call chain into a closed page": '"; called from 0x1234 0x2346"',
        # A delayed -release the guest's -dealloc queued fired in the next
        # session, after the teardown had given the guest's reference back.
        # A C string argument pointing into nothing: strlen faulted in
        # Foundation, outside the guest. Refused as the guest's, and a real
        # string beside it still read.
        "a C string into nothing is refused (1)": "1",
        # An exception raised with no reason: the bridge's message for the
        # raise appended nil's UTF8String, a strlen of address zero, and the
        # launcher ended. It names the exception instead.
        "a raise with no reason is said by name (1)": "1",
        # -conformsToProtocol: given what objc_getProtocol answered, an opaque
        # token: read as neither a handle nor a protocol_t, it answered no to
        # everything.
        "-conformsToProtocol: of a protocol token (1)": "1",
        "...and of one it does not conform to (0)": "0",
        "a pending perform is let go at the end (1)": "1",
        "...asking only of what is still an object (1)": "1",
        "...and nothing is asked twice (0)": "0",
        # A category's method over one the class only inherited displaces the
        # inherited one; recorded, the teardown sets the added method to it.
        "a category over an inherited method (1)": "1",
        "...and over nothing at all (0)": "0",
        # The name is the one field the two runtimes agree about, and for a
        # guest record it is a pointer the guest already holds.
        "the name in the record": '"UIApplicationDelegate"',
        # And as an NSString, which the generated bridge refused for a guest
        # record: a guest's container was keyed by nil.
        "NSStringFromProtocol of the record": '"UIApplicationDelegate"',
        # class_conformsToProtocol asks the one class, by the host's record
        # of the protocol's name, and class_addProtocol is what makes it say
        # yes. Both answered yes to anything, and Firebase, which finds the
        # application delegate by asking every class, swizzled its delegate
        # methods into hundreds of an app's classes.
        "class_conformsToProtocol of NSObject (0)": "0",
        "class_addProtocol of the record adds it (1)": "1",
        "...after which the class conforms (1)": "1",
        "...its subclass is not counted (0)": "0",
        "...and a second add is refused (0)": "0",
        # kSecRandomDefault is NULL, and a guest's configuration wants the
        # bytes the generated bridge refused to fetch for it.
        "SecRandomCopyBytes of the default source": "0",
        "...bytes of 32 it left non-zero (about 32)": "32",
        # ARC on the guest's own instance: objc_loadWeakRetained answers at
        # +1, an objc_release reaches it -- its +alloc wrote nothing in the
        # ledger of host references, and the release that balanced it was
        # declined, so a guest's FMStatement never finalised its statement and
        # FMDatabase's -close looped on SQLITE_BUSY -- and once it is gone the
        # __weak slot that named it reads nil.
        "objc_loadWeakRetained answers the instance": "1",
        "...at +1 (its count, 2)": "2",
        "an ARC release reaches it (count 1)": "1",
        # The return handshake: objc_autoreleaseReturnValue with `mov r7, r7`
        # at the caller's return address hands its reference to the
        # objc_retainAutoreleasedReturnValue after it -- no pool, no retain --
        # so an object an ARC guest returns dies where its last local goes, as
        # it does on a phone. Old FMDB's -close spins on SQLITE_BUSY while a
        # result set the caller has let go of is still sitting in a pool.
        "a marked return hands its reference over (1)": "1",
        "...an unmarked one is retained (2)": "2",
        "...and its pool lets the other go (1)": "1",
        # A typed release (CGColorRelease, CVBufferRelease) gives back the
        # guest's own reference in its ledger, and a typed retain writes one
        # down, so an objc_release after them reaches the object exactly when
        # the guest still holds one. A guest that had a pixel buffer from
        # -copyPixelBufferForItemTime: and gave it back with CVBufferRelease
        # was still counted as holding it, and the session's end freed it
        # under the video output that had it queued.
        "a typed release gives the guest's back (0)": "0",
        "...a typed retain is written down (0)": "0",
        "...and a refused one takes nothing (0)": "0",
        # An initialiser answered by hand -- -[NSData initWithBytes:length:] on
        # the shared placeholder -- is written into the guest's ledger once,
        # by msgSend. It was written by the arm as well, so with a second
        # +alloc's reference to spare on the placeholder the data was owed
        # twice, and the session's end freed it under ImageIO.
        "an initialiser built by hand is owed once (1)": "1",
        # A directory's listing comes back in name order, as an iPhone OS
        # volume (HFSX, a B-tree keyed by name) gave it. Today's volumes list
        # in their own order, and a game that took its last picture's name for
        # the count of them wrote ten pictures past the end of its array.
        "a directory listing names every file (24)": "24",
        "...in the order of their names (1)": "1",
        # Fast enumeration of a guest's own NSMutableDictionary subclass that
        # takes the framework's -countByEnumeratingWithState:objects:count:.
        # It went the generic struct way, every pointer in the state cut to
        # 32 bits, and an analytics library's loop over its own dictionary
        # loaded its mutations pointer from nowhere at launch.
        "guest dictionary subclass enumerates (2)": "2",
        "...its mutations pointer is guest memory (1)": "1",
        "...and its keys come over as handles (2)": "2",
        # An "i" ivar a guest adds with class_addIvar -- MonoTouch's registrar
        # keeps its managed peer's GC handle in one -- reads back as the word
        # that was written: read as an object it came back as the handle of 0x3,
        # and a MonoTouch guest found no peer for its app delegate and never
        # drew.
        "an int ivar a guest added (1)": "1",
        "...reads back what was set in it (3)": "3",
        "...and by its Ivar (2147483682)": "2147483682",
        # Two "@" ivars a guest adds, MonoTouch's outlets: four bytes each,
        # which passed on as "@" were read and written as eight, and key-value
        # coding connecting the second outlet read half the first as its old
        # value and autoreleased it. Registered opaque, set through the
        # fallback, and still "@" to the guest.
        "a guest's object ivar is opaque here (1)": "1",
        "...outlets set by key land in their own (1)": "1",
        "...the int beside them is untouched (3)": "3",
        "...and read back by key (1)": "1",
        "...and the guest is told it is an object": '"@"',
        # sel_isMapped: a guest SEL is its name's address, so a name is one;
        # MonoTouch's -respondsToSelector: asks before anything else.
        "sel_isMapped of a selector's name (1)": "1",
        "...and of NULL (0)": "0",
        # A C string the bridge copied out is the guest's to write in; the
        # next of the same text is a copy that says it, not the written one.
        "a copied string written over is made anew": '"ios32 copied text"',
        "...the first left as the guest wrote it": '"Xos32 copied text"',
        "...the same text unwritten, one copy (1)": "1",
        # asl_open and asl_new make a client and a message, and NULL is their
        # failure; Apigee's logger reports a failed asl_open through itself and
        # a guest's worker recursed down over the object heap.
        "asl_open answers a client (1)": "1",
        "asl_new answers a message (1)": "1",
        "asl_log succeeds (0)": "0",
        # libcompression, six arguments with two on the stack; a guest may
        # decode its data with it.
        "compression_encode_buffer packs it (1)": "1",
        "...and decode_buffer gives it back (1)": "1",
        # A framework NSValue's -objCType is the guest's @encode spelling: a
        # guest's -CGSizeValue compares it with "{CGSize=ff}" and answered
        # CGSizeZero for the host's "{CGSize=dd}", so every sprite frame in its
        # archive had no size and its figure was drawn 0x0. -getValue: then
        # writes exactly the two floats.
        "a framework NSValue's objCType": '"{CGSize=ff}"',
        "...getValue: writes its width (474)": "474",
        "...and its height (655)": "655",
        "...and nothing past the eight bytes (170)": "170",
        # A pointer is a guest word too: +valueWithPointer:'s value read back
        # with -getValue: wrote eight bytes, and a four-byte local with a saved
        # r4 beside it had that register zeroed. And four bytes in make the
        # pointer, not that word and the next.
        "a pointer value's getValue: (305419896)": "305419896",
        "...and nothing past the four bytes (170)": "170",
        "...valueWithBytes: of one takes four bytes": "305419896",
        # And through -initWithBytes:objCType: sent to +alloc's placeholder,
        # which went the generic path and copied eight: the pointer and the
        # word the frame kept after it. One engine keys its tables by such a
        # value and the word after differed from caller to caller, so no key
        # was found twice (12297829379915142776 and 0 before).
        "...initWithBytes: of one takes four bytes": "305419896",
        "...and two of one pointer are equal (1)": "1",
        "...and it is its caller's to release (1)": "1",
        # A struct of the guest's own, laid out as APCS lays it out: a double
        # on a word and the struct with it, and a selector as a pointer.
        # comScore's {CSTimer=@:@cdc@@} is thirty-six bytes on the device; it
        # could not be laid out at all (the `:`), crossed at sixty-four, and
        # -getValue: wrote the caller's saved r6, r8, r10 and r11 over with an
        # older frame's.
        "a guest struct's selector comes back (1)": "1",
        "...its double, on a word (86400)": "86400",
        "...its last object (1073741872)": "1073741872",
        "...and nothing past 36 bytes (170)": "170",
        # +[UIView animateWithDuration:delay:...] swapped with a twin of
        # the guest's and sent by the twin's name.
        "an exchanged twin sends its double (86400)": "86400",
        "...and its unsigned block gets a shape (1)": "1",
        # A native call that waited for the turn, looked up again: a framework
        # thread's -objectAtIndex: arrived between a guest's two exchanges of
        # it and ran the guest's method after the second, which named itself.
        # Left alone where the implementation it came in by is still one its
        # classes answer -- a send to super is one -- and otherwise answered
        # by what they answer now.
        "a waited call still reached is left (1)": "1",
        "...and one a send to super came in by (1)": "1",
        "an exchanged-away one gets what is there (1)": "1",
        "...the subclass by its own (1)": "1",
        "...its body under the new name is left (1)": "1",
        "a selector nothing answers is left (1)": "1",
        # A MonoTouch guest relaunched: the pairs MonoTouch made last time are
        # still registered, and this session has none of its own.
        "a name an earlier launch left gets a pair (1)": "1",
        "...which the guest is told is called": '"Ios32RelaunchProbe"',
        "...and objc_getClass of the name finds it (1)": "1",
        "...a second pair this session is nil (0)": "0",
        # A framework class's ivar offset symbol, which a subclass built
        # against the frameworks of its day could import: unbound it read as
        # zero and the subclass's own setter stored over the instance's isa.
        # It is the offset of a slot the guest's classes below that framework
        # class carry; the store and the load are the image's own instructions.
        "a framework ivar is put past the class (1)": "1",
        "...a second one is past the first (1)": "1",
        "...the same symbol is the same cell (1)": "1",
        "...the isa's is a cell holding zero (0)": "0",
        "...a class nobody has is not answered (0)": "0",
        "a subclass's own ivar is past the slots (1)": "1",
        "...and the room is no ivar of the guest's (0)": "0",
        "a store through the offset is read back": '"0 12345678 badf00d"',
        "...and the instance is still what it was (1)": "1",
        "...and on an instance of a class below it": '"0 12345678 badf00d"',
        "...which is what it was too (1)": "1",
        # A mutable data read from a file is built over guest memory, so what
        # the guest writes through -mutableBytes is what -bytes answers here.
        # A guest decrypts each texture in place and UIImage was given the
        # ciphertext.
        "a file's mutable data keeps guest writes": "1",
        # And an immutable one written through -bytes: a guest XORs each XML
        # file in what -[NSData initWithData:] made, and NSXMLParser was given
        # the ciphertext. What the initialiser answers is the guest's to
        # release, and the guest block goes back to the heap when the data is
        # deallocated.
        "an immutable data's -bytes keeps guest writes": "1",
        "...and is the guest's to release": "1",
        "...and its block goes back with it": "1",
        "...as a file's immutable data does": "1",
        # And a CFMutableData: a guest freads its pictures through
        # CFDataGetMutableBytePtr, which used to lend it a copy.
        "a CFMutableData keeps guest writes": "1",
        # CCHmacFinal writes the digest its context was started for and no
        # more: a guest's 20-byte SHA-1 local got 44 zeros after it, over its
        # saved registers, and returned to address 0.
        "a streamed SHA-1 HMAC is the digest": "1",
        "...and nothing past its 20 bytes is written": "1",
        # A @dynamic property a category declares on CALayer gets accessors
        # kept in the layer's key-value store: CALayer learns a class's
        # properties once, before the guest's category was attached, and
        # a guest's layers answered "unknown selector" to their getter.
        "a layer's @dynamic BOOL keeps its value": "1",
        # -[NSInvocation getReturnValue:] of a BOOL writes its one byte and
        # leaves the three above it (0xAA) alone: TuneIfa keeps its saved r8
        # right there, and four bytes zeroed it.
        "a BOOL return is written one byte wide": str(0xAAAAAA01),
        # -UTF8String of what -initWithData:encoding: makes of nil is "", and
        # a long one comes over whole: a guest's 113 KB response was answered
        # NULL by the 64 KB guard meant for unknown pointers.
        "an empty string's UTF8String is a zero": "1",
        "a 100000-byte string's UTF8String is whole": "100000",
        # And zeros after its zero, as CF's buffer had: a guest's AES key
        # is 32 bytes copied from the UTF8String of a 15-letter passphrase.
        "a UTF8String's zero is followed by zeros": "16",
        # A packed PCM description whose frame size disagrees with its
        # channels and bits is put right before the queue is made: today's
        # CoreAudio refuses a guest's mono 16-bit at four bytes a frame.
        "a mono 16-bit packed PCM made 2 bytes a frame": "1",
        # Linear PCM is one frame a packet to today's CoreAudio, which answers
        # -50 to a guest that calls its 1024-frame buffer a packet.
        "a 1024-frame PCM packet made one frame": "1",
        "...no frame size worked out, AAC left alone": "1",
        # -[NSNumber decimalValue]: NSDecimal is bitfields, which
        # NSMethodSignature cannot size, so the invocation had no room for the
        # 20 bytes and the host wrote them through null.
        "decimalValue is answered (1)": "1",
        "...its exponent byte (255)": "255",
        "...its first digit word (25)": "25",
        "...and nothing past the 20 bytes (170)": "170",
        "...and the last one frees it: the weak slot": "0",
        # The centre of the whole family: the encoding a class that adopts a
        # protocol at run time installs its method under. The guest's own
        # 32-bit widths, because it is the guest's own declaration -- self at
        # 0, _cmd at 4, the two objects at 8 and 12, frame 16.
        "an optional method's encoding": '"c16@0:4@8@12"',
        # And the SEL beside it is the image's own selector string, which is
        # what @selector() in that same image resolves to.
        "...and the selector handed back with it":
            '"application:didFinishLaunchingWithOptions:"',
        # UIApplicationDelegate declares nothing required and everything
        # optional, so the same selector asked for the other way has to come
        # back empty. This is the check that the four lists are four lists:
        # a reader that treated offset 12 as "the methods" answers both of
        # these the same way, and 525 of the corpus's 1305 protocols have
        # nothing at offset 12 at all.
        "...the same one asked for as required": "0",
        "a selector the protocol does not declare": "0",
        # -isEqual: is NSObject's, and UIApplicationDelegate only incorporates
        # NSObject. Finding it is the walk into the protocol list working.
        "a method reached through <NSObject>": '"c12@0:4@8"',
        "optional instance methods it declares": counted and str(counted["delegate_optional_methods"]),
        "...and the first of them": '"applicationDidFinishLaunching:"',
        # The array is the caller's to free, so it has to be in the arena the
        # guest's free() actually covers. An object-heap block reaches
        # GuestHeap::free below its base and is dropped without being
        # reclaimed, which is a leak the guest cannot see.
        "...the array is in the arena free() covers": "1",
        "...and has taken it back afterwards": "0",
        "required instance methods it declares": "0",
        "required instance methods NSObject declares": counted and str(counted["nsobject_required_methods"]),
        "protocols it incorporates": "1",
        "...and it is": '"NSObject"',
        # A sub-protocol goes back in the shape it arrived in, so what the
        # guest gets is the very record its own image carries.
        "...named by the record the guest already had": "1",
        "it conforms to NSObject": "1",
        "NSObject does not conform to it": "0",
        "nor does an unrelated protocol": "0",
        "a protocol equals itself": "1",
        "and not another": "0",
        # The other shape, and the pairings that cross between them: two of
        # the sixty call sites in the corpus get their protocol from
        # objc_getProtocol and two more from a message result, so a token has
        # to answer these as well, including against a guest record.
        "objc_getProtocol answers with a token": "1",
        "...whose name reads back": '"NSObject"',
        "...and it declares -isEqual:": '"isEqual:"',
        "the guest's record conforms to the host's": "1",
        # A CFString's bytes by pointer, for an encoding that agrees with ASCII,
        # and not for UTF-16, which has no zero-terminated bytes to point at.
        "CFStringGetCStringPtr in UTF-8": '"alpha"',
        "...and in UTF-16 there are no such bytes": "0",
        # host_statistics(HOST_VM_INFO) answers like a device of the era, and an
        # unknown flavor is KERN_FAILURE (5) as before.
        "host_statistics(HOST_VM_INFO) answers": "0",
        "...with free pages": "32768",
        "...and an unknown flavor is still refused": "5",
        "...and the host's is equal to the guest's": "1",
        # Words that are not protocols, which is what a stale value is. None
        # of these may be dereferenced and none may answer yes.
        "a null protocol describes nothing": "0",
        "a mapped page that is not a protocol_t": "0",
        "nor does a word from nowhere conform": "0",
    }
    want = {k: v for k, v in want.items() if v is not None}
    check("every protocol entry point answered", [k for k in want if k not in got], [])
    check("every answer is the one the binary says",
          {k: got[k] for k in want if k in got and got[k] != want[k]}, {})
    # Not pinned: the arena rounds a request up to its own alignment, so what
    # matters is that it knows the block at all and that it is big enough for
    # the descriptions, of two words each.
    if counted is not None:
        check("the arena sized the array at least as big as its contents",
              int(got.get("...and the arena knows how big it is", 0)) >= counted["delegate_optional_methods"] * 8,
              True)


@tier("local")
def check_null_page() -> None:
    """What a guest reads when it dereferences null.

    The image leaves __PAGEZERO out so that address zero has nothing behind
    it, but the host decides the granularity: an arm64 page is 16 KB and an
    app may put its first segment at 0x1000, so the mapping that carries
    __TEXT covers the null page too. It read as zeros, which is how a guest's
    Unity repaint came to branch to pc 0 rather than fault at the instruction
    that dereferenced nothing. The two shapes are checked against each other,
    on the images of two staged apps, each by the shape it has: a first
    segment that is page-aligned leaves no gap, one at 0x1000 leaves 4 KB of
    one.
    """
    print("\nnull page")
    for name, app, image in (("the primary app", PRIMARY, PRIMARY_IMAGE),
                             ("the dispatch app", DISPATCH_APP, DISPATCH_IMAGE)):
        if not image.exists():
            check(f"{name} is staged", False, True)
            continue
        r = subprocess.run(
            [str(M32RUN), str(image), "--classes", "0"], capture_output=True, text=True,
        )
        if r.returncode != 0:
            raise SystemExit(f"m32run failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        page = field(out, r"page size: (\d+)")
        first = min(s.vmaddr for s in MachO.from_file(str(app)).segments
                    if s.segname != "__PAGEZERO" and s.vmsize)
        gap = re.search(r"null page : (\S+)\.\.(\S+) poisoned, reads (\S+)", out)
        if first % page == 0:
            check(f"{name} leaves no gap under its first segment",
                  (bool(gap), "null page : unmapped" in out), (False, True))
            continue
        check(f"{name} has a gap under its first segment", bool(gap), True)
        if not gap:
            continue
        lo, hi, word = (int(g, 16) for g in gap.groups())
        check(f"{name}'s gap is the whole of what the host page dragged in",
              (lo, hi), (first - first % page, first))
        # The one that matters: zero is what the guest used to read, and what
        # made a null virtual call indistinguishable from a branch to nowhere.
        check(f"{name}'s null page does not read as zero", word, 0xDEAD0000)


def _dispatch_probe(env: dict[str, str] | None = None) -> tuple[str, list, list]:
    """m32run --dispatch, and the drain's own account of what it ran.

    Three things come back. `out` is the whole log; `ran` is what the *drain*
    ran, in order, which is what "queue X runs block Y" has always meant and
    still does -- a block handed to a thread says so in a line of its own and
    is deliberately not in this list. `events` is both of those interleaved
    with the probe's own markers, in the order they were printed, which is how
    a serial queue's promise is checked: not against a clock, but against the
    positions of the marker the probe printed when it let the held block go.
    """
    argv = [str(M32RUN), str(DISPATCH_IMAGE), "--classes", "0", "--dispatch"]
    r = subprocess.run(argv, capture_output=True, text=True,
                       env=None if env is None else {**os.environ, **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --dispatch failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    ran = [(int(q, 16), int(b, 16))
           for q, b in re.findall(r"queue (0x[0-9a-f]+|0) runs block (0x[0-9a-f]+)", out)]
    # Built from stderr alone, which is where every line whose *position*
    # matters is written: the bridge's own log and the probe's serial markers.
    # stdout is block-buffered into a pipe and stderr is not, so a list built
    # from the two concatenated would put every printf before every NSLog and
    # read as an order that never happened.
    events = []
    for line in r.stderr.splitlines():
        m = re.search(r"queue (?:0x[0-9a-f]+|0) runs block (0x[0-9a-f]+)", line)
        if m:
            events.append(("ran", int(m.group(1), 16)))
            continue
        m = re.search(r"queue (?:0x[0-9a-f]+|0) hands block (0x[0-9a-f]+)", line)
        if m:
            events.append(("handed", int(m.group(1), 16)))
            continue
        m = re.search(r"serial: (.+?)\s*$", line)
        if m:
            events.append(("mark", m.group(1)))
            continue
        m = re.search(r"full: (.+?)\s*$", line)
        if m:
            events.append(("full", m.group(1)))
            continue
        m = re.search(r"reuse: (.+?)\s*$", line)
        if m:
            events.append(("reuse", m.group(1)))
    return out, ran, events


@tier("local")
def check_dispatch() -> None:
    """The guest's dispatch queues, and which of them are threads.

    The main queue is a FIFO drained from the pump, because its blocks belong
    to the context that runs the frame and nothing else may run them. Every
    other kind of queue is a thread, which is what libdispatch's own queues
    are made of, and the two reasons are different.

    A *global* queue is concurrent, and so the one place a guest is entitled
    to put work that never returns -- an artwork loader may be a
    `while (!stop)` around a sleep and a semaphore. Run from the drain it
    would never give the context back.

    A queue the *guest made* is serial, and a guest puts on one exactly the
    work it does not want on the thread it is already on: the PartyTrack SDK
    puts a sixty-second run loop there from inside
    -application:didFinishLaunchingWithOptions:, and drained from the FIFO that
    minute belongs to the main context -- the launch was measured at 60.15,
    60.08 and 60.08 seconds before this and at 0.16 after.

    What a serial queue promises is the order of its *own* blocks, and that
    is what the checks below are about. They no longer say anything about the
    order of two different queues' blocks against each other: that used to
    hold because one context ran them all, and it was a property of the model
    rather than of libdispatch, which promises nothing of the sort. Two guest
    queues are two threads here now, as they are on a device.

    The held block is what makes any of this decidable. Its invoke is
    _pthread_mutex_lock and its literal is the mutex, so the probe -- which
    takes that mutex first -- chooses the moment it ends; every claim is then
    about the position of a line rather than about how long something took.
    A block that was merely slow would have made "did the one behind it wait"
    a race, and that is precisely what kept this change out of the tree twice.
    """
    print("\ndispatch queues")
    if not DISPATCH_IMAGE.exists():
        check("the dispatch probe's app is staged", False, True)
        return
    out, ran, events = _dispatch_probe()
    # Both ways a block can be taken off the queue, in the order they were
    # taken. A serial queue's promise is about this list and not about `ran`:
    # which side ends up running a block is the scheduler's business, and the
    # order it was taken in is the guest's.
    taken = [b for kind, b in events if kind in ("ran", "handed")]

    submitted = re.search(
        r"async (0x\w+) on (0x\w+), (0x\w+) on (0x\w+), (0x\w+) on (0x\w+)", out)
    check("three blocks submitted across two queues", bool(submitted), True)
    if not submitted:
        return
    b1, qa, b2, qb, b3, _ = (int(g, 16) for g in submitted.groups())
    check("two queue_creates are two queues", qa != qb, True)
    check("every block submitted is taken exactly once",
          [taken.count(b) for b in (b1, b2, b3)], [1, 1, 1])
    # b1 and b3 are the same queue's, in that order. b2 is the other queue's
    # and is deliberately not in this claim.
    check("a queue's own blocks are taken oldest first",
          taken.index(b1) < taken.index(b3), True)

    once = re.search(r"once (0x\w+) on predicate (0x\w+)", out)
    check("dispatch_once ran its block exactly once",
          [b for _, b in ran].count(int(once.group(1), 16)), 1)
    # ~0 rather than 1: the fast path the compiler inlines in front of the call
    # compares the predicate against that and nothing else, so a 1 here would
    # make every later call run the block again.
    check("dispatch_once leaves the predicate done",
          field(out, r"predicate is (0x[0-9a-f]+)", lambda v: int(v, 16)), 0xFFFFFFFF)

    pair = re.search(r"async (0x\w+) then sync (0x\w+), both on (0x\w+)", out)
    b5, b6, q = (int(g, 16) for g in pair.groups())
    check("a sync block goes behind what its queue is already owed",
          taken.index(b5) < taken.index(b6), True)

    glob = re.search(r"async (0x\w+) on global queue (0x\w+)", out)
    b7 = int(glob.group(1), 16)
    check("a block on a global queue is not the drain's",
          [b for _, b in ran].count(b7), 0)
    # And the same probe with the switch off has to be seen to put it back on
    # the FIFO. A test that only watches the new behaviour cannot tell "the
    # thread took it" from "the block was dropped on the floor".
    off_out, without, off_events = _dispatch_probe({"IOS32_DISPATCH_THREADS": "0"})
    check("...and IOS32_DISPATCH_THREADS=0 puts it back on the FIFO",
          [b for _, b in without].count(b7), 1)

    # The serial queue, whose one block is held open while the rest of its
    # work waits.
    serial = re.search(
        r"serial queue (0x\w+): (0x\w+) held open, (0x\w+) behind it", out)
    check("the probe made a serial queue with a held block", bool(serial), True)
    if not serial:
        return
    _, held, behind = (int(g, 16) for g in serial.groups())
    sync = re.search(r"serial: sync (0x\w+)", out)
    last = int(sync.group(1), 16)
    check("a guest queue's block goes out on a thread of its own",
          ("handed", held) in events, True)
    # Parse waits on its processing queue inside a
    # DATA_ADD handler; run from the drain, that wait was the main thread's.
    check("a data source's handler on a guest queue goes out on a thread too",
          field(out, r"data source handler out on a thread: (\w+)", str), "yes")
    # And a global queue with every thread out: the block after them is owed
    # a thread and waits for one, as it does behind a device's full pool. A
    # network scanner put 254 blocking connects on a global queue; the main
    # thread's drain ran the ones left over and did not come back to its run
    # loop for five minutes. Before: the drain ran it on the main thread,
    # between the first two markers.
    full = re.search(r"full: (\d+) held open on (0x\w+), (0x\w+) after them", out)
    check("the probe filled every thread of a global queue", bool(full), True)
    if full:
        after = int(full.group(3), 16)
        marks = [i for i, (kind, _) in enumerate(events) if kind == "full"]
        texts = [events[i][1] for i in marks]
        check("...and has its four markers", len(marks), 4)
        if len(marks) == 4:
            released = marks[2]
            check("a block behind a full pool is not the main thread's drain's",
                  ("ran", after) in events, False)
            check("...it waits on the FIFO while every thread is out",
                  re.search(r"\((\d+) waiting\)", texts[1]).group(1), "1")
            check("...and goes out on a thread once one is free",
                  ("handed", after) in events[released:], True)
            check("...leaving nothing waiting",
                  re.search(r"\((\d+) waiting\)", texts[3]).group(1), "0")
    # And it runs on that queue as far as the guest can ask: Parse asserts
    # dispatch_get_specific(queue) == queue inside the blocks it sends to its
    # own serial queues.
    check("a block out on a thread is told its queue's specific",
          field(out, r"specific inside a block out on a thread: (0x[0-9a-f]+)",
                lambda v: int(v, 16)), 0x5eca1ed)
    # A Kroll thread waits on a dispatch semaphore, with two guest
    # mutexes held, for a block only the main thread will run. The wait has to
    # park with the turn lent, or the main thread never gets in to run it.
    # Without the park: "no; the wait answered 49 after a second or more".
    # A guest hands sel_getName(method_getName(NULL)) to
    # +stringWithCString:encoding:; libobjc's answer is a string.
    check("sel_getName(NULL) is libobjc's string, not NULL",
          field(out, r"sel_getName\(NULL\): (.+)", str), "<null selector>")
    # An instance in the guest window carrying libobjc's own non-pointer isa
    # is asked of libobjc: its first word is a class's low half with flags in,
    # and Aspects sent -instancesRespondToSelector: to such a word.
    # Before: the odd word itself came back (0xee041f19 here).
    isa = re.search(r"libobjc's own isa \(first word (\w+)\): (\w+)", out)
    check("object_getClass of an instance with libobjc's isa is its class",
          isa.groups() if isa else None, ("odd", "NSObject"))
    # Every instance of a guest class is made that way, and its name has to
    # come back through the pair: Apptimize names a subclass "__ABT_%s" after
    # it. Before: NULL.
    named = re.search(r"class_getName\(object_getClass\(a guest class's instance\)\): "
                      r"(\S+) \(made as (\S+)\)", out)
    check("class_getName(object_getClass(...)) of a guest instance is its name",
          named and named.group(1) == named.group(2), True)
    check("a callback waiting on a semaphore with a mutex held lets the main "
          "thread in",
          field(out, r"semaphore with a mutex held let the main thread in: (\w+)", str),
          "yes")
    check("...and its wait is answered by the main thread's signal",
          field(out, r"semaphore with a mutex held let the main thread in: \w+; "
                     r"the wait answered (\d+) after", str), "0")
    # A four-millisecond wait that runs out says nothing about the holder.
    # A game loop may be a thread body that holds the turn for good and offers
    # it every few milliseconds; one of the idle pump's 4 ms waits ran out
    # against it and was recorded as the tenure waited out, so every touch after
    # it was declined without a wait.
    short = re.search(r"after a 4 ms wait ran out \((it did|it did not)\), a callback's "
                      r"wait still waited for the holder: (\w+)", out)
    check("a short wait that runs out leaves a callback its own wait",
          short.groups() if short else None, ("it did", "yes"))
    # And a tenure that was really waited out ends at the holder's next
    # offer: a caller declined at once is not counted as waiting, so the
    # holder lent to nobody and the shortcut lasted the session.
    lent = re.search(r"a tenure waited out \((\w+)\) and then declined at once \((\w+)\) "
                     r"was lent at the holder's next offer: (\w+)", out)
    check("a tenure waited out is lent at the holder's next offer",
          lent.groups() if lent else None, ("yes", "yes", "yes"))
    # A holder with a context of its own lends the turn from inside a guest
    # mutex. A game loop on a thread of its own may take a mutex before it
    # posts a method to the main thread and leave the main thread to release it
    # there, so it holds it for as long as the main thread needs the turn; the
    # method and every touch after it were declined. The mutex stays the
    # holder's to the main thread, which is what the refusal was protecting.
    # Before: "no; its mutex was not asked ...: no", after a whole second.
    own = re.search(r"a holder with a context of its own, inside a guest mutex, let the "
                    r"main thread in: (\w+); its mutex was (\w+) to the main thread, "
                    r"which then released it: (\w+)", out)
    check("a holder with a context of its own lends the turn inside a guest mutex",
          own.groups() if own else None, ("yes", "busy", "yes"))
    still_out = events.index(("mark", "pumped with the block still out"))
    check("...and the block behind it is not taken while it is out",
          behind in [b for kind, b in events[:still_out] if kind in ("ran", "handed")],
          False)
    # Ordered by the sync, which is the deterministic half of this: a
    # dispatch_sync waits for whatever its queue has out before it runs, and
    # goes on waiting while that block's successor goes out in turn. When
    # exactly a thread finishes is the host scheduler's business and nothing
    # here claims otherwise -- but by the time `last` runs, both of the
    # others must have been taken, in order.
    check("a serial queue's blocks are taken in submission order",
          taken.index(held) < taken.index(behind) < taken.index(last), True)
    check("...each exactly once",
          [taken.count(b) for b in (held, behind, last)], [1, 1, 1])
    check("...and the sync did not have to give up waiting",
          "going on without it" in out, False)

    # With the switch off all three go through the drain instead. Same
    # falsification arm as the global queue's, answered by the same run.
    off = re.search(
        r"serial queue (0x\w+): (0x\w+) held open, (0x\w+) behind it", off_out)
    off_sync = re.search(r"serial: sync (0x\w+)", off_out)
    check("the probe made the same serial queue with the switch off",
          bool(off) and bool(off_sync), True)
    if off and off_sync:
        _, off_held, off_behind = (int(g, 16) for g in off.groups())
        off_last = int(off_sync.group(1), 16)
        off_ran = [b for kind, b in off_events if kind == "ran"]
        check("...and with the switch off all three go through the FIFO",
              [off_ran.count(b) for b in (off_held, off_behind, off_last)], [1, 1, 1])
        check("...still oldest first",
              off_ran.index(off_held) < off_ran.index(off_behind) < off_ran.index(off_last),
              True)


# The probe app for dispatch sources: a staged binary that imports all five
# source calls.
SOURCES_APP = fixture("dispatch_sources")


@tier("local")
def check_a_block_out_ends_with_its_thread_not_its_slot() -> None:
    """A block out on a thread is over when that thread is, whoever has its slot.

    A queue remembers the thread its block went out on, to know when the block
    has ended: a serial queue hands out its next block then, and a block in a
    group leaves the group. It remembered the thread's identity. A recycled
    slot keeps its identity where its last thread is owed no join, as a
    block's thread is not -- it is a port a collector may still hold -- so a
    thread the guest made in the slot between the block's end and the next
    reap answered for the block, and for as long as it lived the block was
    still out. A guest's camera queue was held shut that way by a worker that
    waits on a condition for good: the dispatch_sync behind it waited the five
    seconds a sync waits and went on with the queue's order broken, at the
    same point of every launch. Each start of a slot has a number of its
    own now, kept beside the identity.

    The probe ends two blocks -- a serial queue's, and a global queue's in a
    group -- and puts a thread held open on a mutex in each slot before
    anything reaps. Before: "waited 5s" from the sync, and the group's notify
    handed out only after the threads in the slots were let go.
    """
    print("\na block out ends with its thread, not its slot")
    if not DISPATCH_IMAGE.exists():
        check("the dispatch probe's app is staged", False, True)
        return
    out, _, events = _dispatch_probe()
    made = re.search(
        r"reuse: (0x\w+) on serial queue (0x\w+), (0x\w+) on a global queue in a group; "
        r"(0x\w+) behind, sync (0x\w+), notify (0x\w+)", out)
    check("the probe put a block on a serial queue and one in a group", bool(made), True)
    if not made:
        return
    first, queue, grouped, behind, _, notify = (int(g, 16) for g in made.groups())
    marks = [text for kind, text in events if kind == "reuse"]
    check("both blocks' threads ended and a guest thread took each slot before a reap",
          [t for t in marks if t.startswith("both threads ended")],
          ["both threads ended and a thread was put in each slot before a reap: yes"])
    returned = next((i for i, e in enumerate(events)
                     if e[0] == "reuse" and e[1].startswith("sync returned")), None)
    pumped = next((i for i, e in enumerate(events) if e == ("reuse", "pumped")), None)
    check("...and the probe has its markers", (returned is not None, pumped is not None),
          (True, True))
    if returned is None or pumped is None:
        return
    check("a dispatch_sync behind the ended block does not wait for the thread in its slot",
          [line for line in out.splitlines()
           if f"dispatch_sync on queue {queue:#x} waited" in line], [])
    check("...the block behind goes out first, in the queue's order",
          ("handed", behind) in events[:returned], True)
    check("...and the sync's own block runs",
          events[returned][1], "sync returned, and its block ran")
    check("a group's block that ended leaves the group: the notify goes out",
          ("handed", notify) in events[:pumped], True)
    check("...and neither block is taken twice",
          ([e for e in events if e[0] in ("ran", "handed")].count(("handed", first)),
           [e for e in events if e[0] in ("ran", "handed")].count(("handed", grouped))),
          (1, 1))
    src = read_source("core/src/bridge/objc_bridge.mm")
    done = src[src.index("bool ObjCBridge::guestThreadDone(const QueueOut& out) const {"):]
    done = done[:done.index("\n}\n")]
    check("the thread is over when its slot is on another run, or done on that one",
          "if (t.identity == out.thread) return t.run != out.run || t.done;" in done, True)
    create = src[src.index("uint32_t ObjCBridge::createThread("):]
    create = create[:create.index("\nvoid ObjCBridge::hostedThreadMain(")]
    adopt = src[src.index("uint32_t ObjCBridge::adoptGuestContext(bool body) {"):]
    adopt = adopt[:adopt.index("\n}\n")]
    check("...a run is taken at each start of a slot, by a thread or an adoption",
          ("t.run = nextThreadRun();" in create, "t.run = nextThreadRun();" in adopt),
          (True, True))
    check("...and the slot still keeps its identity, its last thread owed no join",
          ("    made.identity = keep;" in create, "    made.port = port;" in create,
           "    t.joinable = joinable && !queue;" in create), (True, True, True))


@tier("local")
def check_a_join_is_of_the_thread_not_of_its_slot() -> None:
    """A pthread_t names a thread until it is joined; a Mach port names a slot.

    A pthread_t was the slot's identity, and a recycled slot kept it because
    the same number is the Mach port a collector may still hold. So a
    pthread_join that came after its thread had ended and a later thread had
    taken the slot found that later thread: it waited for it -- for as long
    as it lived from a guest thread, the two seconds a join of a hosted
    thread is given from the main context -- and answered with its exit
    value. On a device a joinable thread that has ended stays until it is
    joined, and no other thread is given its pthread_t meanwhile.

    The two are two numbers now. The port is the slot's and is kept
    (GuestThread::port): pthread_mach_thread_np, mach_thread_self,
    thread_suspend, thread_resume, thread_get_state, thread_info,
    task_threads and a thread's exception port go by it. The pthread_t is the
    thread's: a thread that ends joinable and unjoined keeps it as its slot
    is taken (ended_unjoined_), the slot's next thread is given another, and
    a join of the first is answered at once with what it exited with. A
    detached thread, a joined one, a queue's block and an adopted context
    leave nothing, and their slot's next thread has their pthread_t, as
    every slot's had.

    m32run --dispatch, three rounds. The thread joined is the pthread_self
    trap, which exits with its own pthread_t; the thread put in its slot is
    the usleep trap. One: the thread that ended is joined while the thread in
    its slot sleeps. Two: the thread in the slot is joined while the one that
    ended is still owed its join, and waits for the thread it names. Three: a
    thread made detached. Before: pthread_equal 1, the first join 400 ms late
    with 0, and nothing kept.
    """
    print("\na join is of the thread, not of its slot")
    if not DISPATCH_IMAGE.exists():
        check("the dispatch probe's app is staged", False, True)
        return
    out, _, _ = _dispatch_probe()
    marks = re.findall(r"^  join: (.+?)\s*$", out, re.M)

    def said(prefix: str) -> list[str]:
        return [m for m in marks if m.startswith(prefix)]

    check("a joinable thread ended and a thread took its slot: two pthread_t's, one port",
          said("one: a thread ended"),
          ["one: a thread ended and a thread was put in its slot: yes; pthread_equal 0, "
           "one port yes and it names a context yes, kept for a join yes"])
    check("pthread_join of the thread that ended answers at once with its own exit value",
          said("one: pthread_join of the thread that ended"),
          ["one: pthread_join of the thread that ended returned 0 with its own pthread_t yes, "
           "at once yes, the thread in its slot asleep yes, kept after no"])
    check("...and never gives up on the thread in its slot",
          [line for line in out.splitlines() if "pthread_join gave up" in line], [])
    check("...and a join of the thread in the slot is of that thread",
          said("one: ...and of the thread in its slot"),
          ["one: ...and of the thread in its slot: 0 with 0, finished yes"])
    check("a join of the thread in the slot waits for it, an older thread still owed its join",
          said("two: pthread_join of the thread in the slot"),
          ["two: pthread_join of the thread in the slot returned 0 with 0, waited for it yes, "
           "finished yes, the thread that ended still kept yes"])
    check("...a third thread there answers pthread_self with a pthread_t of its own",
          said("two: a third thread"),
          ["two: a third thread in the slot: yes; pthread_equal with the thread that ended 0, "
           "exits with its own pthread_self yes"])
    check("...and the older thread is still joined with its own exit value",
          said("two: pthread_join of the thread that ended"),
          ["two: pthread_join of the thread that ended returned 0 with its own pthread_t yes, "
           "kept after no"])
    check("a detached thread leaves nothing to join, and its slot's next thread has its pthread_t",
          said("three:"),
          ["three: a detached thread ended and a thread was put in its slot: yes; kept for a "
           "join no (0 more than before), the pthread_t handed on yes"])
    check("...and the probe let everything go", said("released"), ["released"])

    src = read_source("core/src/bridge/objc_bridge.mm")
    head = read_source("core/include/ios32/objc_bridge.h")
    libc = read_source("core/src/bridge/libc_bridge.mm")
    slot_of = src[src.index("uint32_t ObjCBridge::pthreadForSlot(const GuestThread* was, "
                            "uint32_t* port, bool* kept) {"):]
    slot_of = slot_of[:slot_of.index("\n}\n")]
    check("a thread owed a join keeps its pthread_t as its slot is taken, by either door",
          ("    if (last && was->joinable && was->done) {\n"
           "        ended_unjoined_[last] = EndedRun{was->run, was->exit_value, was->port};\n"
           "        last = 0;" in slot_of,
           src.count("pthreadForSlot(")), (True, 3))
    check("...the slot's next thread is given its port's number, a spare, or a new block",
          ("    if (*port && !ended_unjoined_.count(*port)) {\n        id = *port;" in slot_of,
           "        id = spare_identities_.back();" in slot_of,
           "        id = allocGuest(kThreadIdentitySize);" in slot_of), (True, True, True))
    check("...and the table is bounded, the oldest forgotten past the bound",
          ("    static constexpr size_t kMaxEndedUnjoined = 1024;" in head,
           "        if (ended_unjoined_.size() > kMaxEndedUnjoined) {" in slot_of,
           "                if (it->second.run < oldest->second.run) oldest = it;" in slot_of),
          (True, True, True))
    join = src[src.index('    if (sym == "_pthread_join") {'):]
    join = join[:join.index('    if (sym == "_pthread_detach") {')]
    check("pthread_join asks for the thread that ended before the thread in a slot",
          0 < join.index("        if (takeEndedUnjoined(cpu.r[0], &ended_value)) {")
          < join.index("        GuestThread* target = threadForIdentity(cpu.r[0]);"), True)
    check("...waits for the start of the slot it found, and marks what it joined",
          ("        auto over = [&] { return target->run != joined_run || target->done; };" in join,
           "                current_thread_->joining_run = joined_run;" in join,
           "        if (target && target->done) target->joinable = false;" in join),
          (True, True, True))
    detach = src[src.index('    if (sym == "_pthread_detach") {'):][:900]
    check("pthread_detach drops the record, or marks the thread in the slot",
          ("        if (!takeEndedUnjoined(cpu.r[0], &unused)) {\n"
           "            GuestThread* target = threadForIdentity(cpu.r[0]);" in detach,
           "            if (target) target->joinable = false;" in detach), (True, True))
    check("pthread_create makes a thread joinable unless its attribute says detached",
          ("made_with.detach == 2 /* PTHREAD_CREATE_DETACHED */;" in src,
           "        uint32_t id = createThread(start, arg, 0, !detached);" in src,
           "            sched_attrs_[attr].detach = static_cast<int32_t>(value);" in libc),
          (True, True, True))
    check("the Mach calls go by the slot's port",
          (src.count("\n    GuestThread* t = threadForPort(port);"),
           "    if (GuestThread* t = threadForPort(port)) {" in src,
           "        out.push_back(t.port);" in src,
           "        const uint32_t context = machThreadSelf();" in src,
           "        if (const GuestThread* t = current_thread_) return t->port;" in head),
          (3, True, True, True, True))
    check("...which pthread_mach_thread_np answers for the pthread_t it is handed",
          ("        const uint32_t port = machThreadPortOf(interpreter.cpu().r[0]);" in src,
           '        {"_pthread_mach_thread_np", Unlocked::SelfPort},' in src,
           "    if (how == Unlocked::SelfPort && interpreter.cpu().r[0] != contextId()) "
           "return false;" in src,
           "        const uint32_t pthread = objc.pthreadOfMachPort(port);" in libc),
          (True, True, True, True))


def _sources_image(tmp: Path) -> Path | None:
    """The probe app's image, built if nothing has staged one.

    Eleven seconds of disassembly, which is the same bargain check_build_image
    already makes for its own images, and it is what keeps this test from
    depending on somebody having run `make apps` first.
    """
    staged_image = fixture_image("dispatch_sources")
    if staged_image.exists():
        return staged_image
    if not SOURCES_APP.exists():
        return None
    out = tmp / "sources.i32"
    r = subprocess.run([str(M32RUN), "--build-image", str(SOURCES_APP), str(out)],
                       capture_output=True, text=True)
    if r.returncode != 0 or not out.exists():
        raise SystemExit(f"could not build the source probe's image:\n{r.stdout}\n{r.stderr}")
    return out


@tier("mac")
def check_a_source_is_told_what_the_kernel_says() -> None:
    """The sources of a file, a directory, a process, a signal and memory, as an iPhone 5 has them.

    dispatch_source_create ended the app for every type but a timer, the three DATA types, READ and WRITE. A media
    player watches its documents' directory from its launch and never came up. What each is told, and which handle and
    mask gets no source at all, are the device's (cases/fw_dispatch_source.m).
    """
    print("\na dispatch source is told what the kernel says")
    device = {name: json.loads(value) for name, value in
              (line.split("\t") for line in
               (ROOT / "tests/data/device_dispatch_sources_iphone5_ios9.txt").read_text().splitlines()
               if line and not line.startswith("#"))}
    with tempfile.TemporaryDirectory() as tmp:
        t = Path(tmp)
        image = asm_image(t, "    .globl _nothing\n_nothing:\n    bx lr\n")
        (t / "watched").mkdir()
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--kernelsources", str(t / "watched")],
                           capture_output=True, text=True, timeout=120)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    said = dict(re.findall(r"(?m)^  (\S.*?)  (\S.*)$", out))
    asked = [name for name in device if name in said]
    check("what is made, and with what handle and mask, is the device's",
          {name: said[name] for name in asked if name.startswith("source.made.")},
          {name: device[name] for name in device if name.startswith("source.made.") and name != "source.made.vnode"})
    for of, steps in (("file", 11), ("directory", 5), ("process", 2), ("signal", 8), ("quiet", 1)):
        names = [name for name in asked if name.startswith(f"source.{of}.")]
        check(f"{of}: what a source is told of each step is the device's",
              (len(names), {name: said[name] for name in names}), (steps, {name: device[name] for name in names}))
    check("a file closed under its source says nothing, and its cancel handler runs once",
          (said.get("file closed"), said.get("file's cancel handler ran")), ("nothing", "1"))
    check("what comes while a handler is out is the next run's, all together, and changes nothing under this one",
          (said.get("data while its handler is out"), said.get("data once it has returned")), ("1 then 1", "6"))


@tier("local")
def check_dispatch_sources() -> None:
    """Timer sources, which are a block arriving later and nothing else.

    Every claim here is one a wrong answer would keep quiet about. A source
    that never fires is a screen that never updates; one that fires before the
    guest resumes it runs a handler against state the guest has not built yet;
    one that keeps firing after a cancel calls a block whose captured object
    the guest has released. None of the three says anything at the time.

    The counting is exact rather than sampled: each handler's literal is also
    a semaphore handle, and a block's invoke is called with its literal in r0,
    so running the block posts a semaphore this side can take back afterwards.
    That is what tells the event handler from the cancel handler, which reading
    the drain's log could not.

    The interval is checked against the bridge's own line rather than against
    the firing rate, because that line is the parse itself. dispatch_source_set_timer
    is the only call in this family whose arguments do not fit in the registers
    -- one pointer and three 64-bit values, with 64-bit types four-byte aligned
    on iOS -- so the interval is split across r3 and the first stack word. A
    reader that used generic AAPCS instead, rounding each 64-bit value up to an
    even register, would take the start out of r2:r3 and the interval out of
    the stack, and would answer some other pair of numbers rather than none.
    """
    print("\ndispatch timer sources")
    with tempfile.TemporaryDirectory() as tmp:
        image = _sources_image(Path(tmp))
        if image is None:
            print("  \033[33mskip\033[0m the source probe's app is not staged")
            return
        r = subprocess.run(
            [str(M32RUN), str(image), "--classes", "0", "--sources"],
            capture_output=True, text=True,
        )
        if r.returncode != 0:
            raise SystemExit(f"m32run --sources failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    check("a source is born suspended",
          field(out, r"before resume: (\d+) firings"), 0)
    # Ten are expected in three tenths of a second at thirty milliseconds. Two
    # is the bar because this runs beside whatever else the machine is doing,
    # and what is being claimed is "repeatedly", not a rate.
    check("a resumed timer fires repeatedly",
          field(out, r"after resume: (\d+) firings") >= 2, True)
    # The parse of the split 64-bit arguments, read off the bridge's own line.
    check("the interval is the one it was given",
          field(out, r"every ([0-9.]+) s", float), 0.030)
    check("the start is the one it was given",
          field(out, r"fires in ([0-9.]+) s", float), 0.000)

    check("a cancelled source stops firing",
          field(out, r"after cancel: (\d+) firings"), 0)
    # A descriptor's read source, which GCDAsyncSocket waits on: a guest's
    # connection stopped at the create when only timers and data were made.
    check("a read source is quiet while there is nothing to read",
          field(out, r"read source: (\d+) firings idle"), 0)
    check("...fires once there is, with how much is waiting",
          field(out, r"idle, (\w+ once written with \d+) bytes", str), "fires once written with 6")
    check("...and goes quiet again once it has been read",
          field(out, r"bytes waiting, (\d+) once read"), 0)
    check("...and runs its cancel handler exactly once",
          field(out, r"cancel handler ran (\d+) times"), 1)

    # dispatch_apply promises the work is done when it returns. A guest's
    # caller reads the array the block filled in on the next instruction, so a
    # version that queued the iterations would be reading nothing.
    check("dispatch_apply runs the block once per iteration",
          field(out, r"apply ran the block (\d+) times"), 5)
    check("...before it returns, not through the FIFO",
          field(out, r"(\d+) of them through the FIFO"), 0)

    # The labels five apps read, and they are read to decide which queue the
    # code is on -- so the main queue's has to be the name a guest tests for.
    labels = dict(re.findall(r'label of (.*?): "(.*)"', out))
    check("the main queue is named the way a guest tests for it",
          labels.get("the main queue"), "com.apple.main-thread")
    check("a created queue keeps its own label", labels.get("a created queue"), "probe")
    check("off any queue the current one is the main one",
          labels.get("the current queue"), "com.apple.main-thread")

    # The dangerous direction. dispatch_get_specific is the sanctioned way to
    # ask "am I on my own queue?", and a bridge that ignored which queue was
    # running would answer yes everywhere -- so a guest would take a lock it
    # already held, or skip one it did not.
    check("a key that was never set answers nothing",
          field(out, r"specific before it is set: (0x[0-9a-f]+)", lambda v: int(v, 16)), 0)
    check("...and so does one that was set on a queue this is not on",
          field(out, r"specific off the queue: (0x[0-9a-f]+)", lambda v: int(v, 16)), 0)


@tier("local")
def check_cfuuid() -> None:
    """CFUUIDBytes, which crosses by value and by a different rule each way.

    Sixteen bytes go in through r1, r2, r3 and one stack word -- a composite
    argument fills the core registers and spills the rest -- and come back
    through an address the caller passed in r0, because a composite wider than
    a word is returned indirectly. Both were read off real call sites, two for
    the return and one for the argument. Getting either backwards answers
    sixteen plausible bytes that are simply not the guest's UUID.

    So the check is not a round trip through these two shims, which would pass
    while both read the wrong registers as long as they agreed. The bytes go in
    by value and come out as a string, and the string is what CoreFoundation
    itself spells those bytes as.
    """
    print("\ncfuuid by value")
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--uuid"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --uuid failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    check("sixteen bytes passed by value spell the uuid they are",
          field(out, r'bytes in spell "(.*)"', str),
          "01234567-89AB-CDEF-0123-456789ABCDEF")
    check("...and come back out of the slot unchanged",
          field(out, r"bytes out ([0-9a-f]+)", str),
          "0123456789abcdef0123456789abcdef")
    # The two halves a wrong answer would be silent about: the return value of
    # an indirect return is the slot itself, and nothing past the sixteen bytes
    # belongs to the callee.
    check("an indirect return answers with the slot it was given",
          field(out, r"r0 (is|is NOT) the slot", str), "is")
    check("nothing past the sixteen bytes moved",
          field(out, r"guard (\w+)", str), "intact")
    # The caller reads the slot on the next instruction whatever happened, so
    # a uuid this side cannot read still has to leave something behind.
    check("a null uuid still writes the slot",
          field(out, r"a null uuid leaves the slot (\w+)", str), "zeroed")
    # -identifierForVendor answers an NSUUID, which apps of the day handed to
    # CFUUIDGetUUIDBytes; today's CoreFoundation asserts on the type.
    check("an NSUUID handed in as a CFUUID gives its own bytes",
          field(out, r"an NSUUID's bytes out ([0-9a-f]+)", str),
          "0123456789abcdef0123456789abcdef")


@tier("local")
def check_threads() -> None:
    """One guest thread on a host thread of its own, ended from inside itself and collected.

    A thread that ends by returning proves nothing about pthread_exit: the
    exit's whole difficulty is that it must reach the same end from a frame
    nothing will unwind, and getting it wrong is invisible from inside the
    guest. A thread left running goes on into code it has already left; a join
    that writes nothing hands the caller back whatever its own frame last
    spilled into the cell. So m32run --threads runs the life cycle from outside
    and prints what each step ended with.

    Nothing in the probe runs the thread: its host thread reaches the exit by
    itself, and the probe waits on the clock for the thread to end and for its
    host thread to let go. Until 2026-12 this was asked of the cooperative
    scheduler, a pump at a time; that scheduler is gone. The calls are traps
    the probe makes, so any image will do, and the suite's own is the one.
    """
    print("\nguest threads")
    if not PRIMARY_IMAGE.exists():
        check("the thread probe's app is staged", False, True)
        return
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--threads"],
        capture_output=True, text=True, timeout=120,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --threads failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    check("pthread_create hands back a pthread_t",
          field(out, r"created thread (0x[0-9a-f]+)", lambda v: int(v, 16)) != 0, True)
    # The exit is the only thing the thread does: it ends, its host thread
    # leaves, and it is still ended a while later.
    check("the thread runs to its exit by itself, and stays ended",
          (field(out, r"the thread ended by itself: (.+)", str),
           field(out, r"its host thread let go: (.+)", str),
           field(out, r"still ended later: (.+)", str)),
          ("yes", "yes", "yes"))
    # Not a hang and not a lie: the thread is already gone, so the join has
    # nothing to wait for, and the value it writes is the one pthread_exit was
    # given rather than the poison the cell was left holding.
    joined = re.search(r"join returned (\d+) with value (0x[0-9a-f]+)", out)
    check("a join collects the value the thread exited with",
          joined and joined.groups(), ("0", "0xc0ffee04"))
    # The main context has no thread to retire and no process to end, so what
    # is pinned is that the call it was in stops there and the session -- the
    # thread table included -- is still standing afterwards.
    main = re.search(r"main-context exit lands at (.+), thread table still holds (\d+)", out)
    check("an exit on the main context ends only the call it was in",
          main and main.groups(), ("the return sentinel", "1"))


@tier("local")
def check_exclusive_monitor() -> None:
    """LDREX/STREX, from one thread and then from two.

    STREX used to succeed unconditionally, on a comment that said
    "single-threaded for now". Everything a guest builds on these -- its own
    pthread_mutex, its retain counts, every __sync_* builtin its compiler
    inlined -- then lets both threads into the critical section, and nothing
    says so: no crash, no log line, just a count that is quietly short.

    The first four cases are the local half, and each is a way the store must
    refuse. The last one is the whole point: two interpreters over one address
    space, on two host threads, each incrementing the same word the only way a
    guest can, and the answer has to be exactly right rather than nearly. The
    refusal count is checked as non-zero too, because forty thousand with no
    contention at all would mean the threads never overlapped and the case
    proved nothing.

    The app has to be one whose own code contains an exclusive instruction
    (tools/fixtures.py's exclusives): an app that reaches every atomic it needs
    through libSystem, which is bridged, has none for the probe to borrow.
    """
    print("\nexclusive monitor")
    image = fixture_image("exclusives")
    if not image.exists():
        check("the monitor probe's app is staged", False, True)
        return
    r = subprocess.run(
        [str(M32RUN), str(image), "--classes", "0", "--excl"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --excl failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    for what, want in (
        # Nothing touched the word, so the store is the guest's to make.
        ("undisturbed", ("took", "22222222")),
        # Somebody else wrote it: the reservation is gone and the value the
        # interloper left has to survive.
        ("written under it", ("refused", "33333333")),
        # A STREX with no LDREX in front of it holds nothing.
        ("with no reservation", ("refused", "11111111")),
        # A reservation is on one address, not on exclusivity in general.
        ("reserved elsewhere", ("refused", "11111111")),
    ):
        m = re.search(rf"{what}:.*strex (\w+), memory ([0-9a-f]+)", out)
        check(what, m and m.groups(), want)

    two = re.search(r"two host threads, (\d+) increments each: word (\d+), "
                    r"wanted (\d+), (\d+) stores refused", out)
    check("two host threads lose no increment",
          two and (two.group(2), two.group(3)),
          two and (two.group(3), two.group(3)))
    check("...and they really did collide",
          two and int(two.group(4)) > 0, True)


@tier("local")
def check_guest_mutex() -> None:
    """The guest's own pthread_mutex, and the two host threads it has to keep apart.

    It used to be a no-op: `ret32(cpu, 0)` and nothing else, because the
    cooperative version it replaced wedged a guest's loader and was turned off.
    So every critical section the guest wrote was open, and the only reason
    nothing had gone visibly wrong is that the emulator was serialising the
    guest anyway -- a coincidence that the bridge lock's own allowlist has
    already started to take away.

    Ownership is by guest *context* and not by host thread, and that is the
    part no host mutex can do: two guest contexts share a host thread whenever
    the pump is advancing one, so a std::recursive_mutex would let the second
    one straight into the first one's section and report success. The first
    half of the probe is exactly that case, on one host thread, asked four
    times with trylock so that asking does not itself move the recursion depth.

    The second half is two host threads that really are two guest contexts,
    4000 sections each, stamping a shared 4 KB witness with their own byte and
    checking it end to end. Content, not counts: a block of memory that has to
    hold one byte from end to end catches a single overlap, where a
    lost-increment count needs the two updates to interleave inside a few
    nanoseconds -- and, measured, they never do. The counter is reported beside
    it and passes in *both* arms, which is the whole reason it is not the
    assertion.

    Both arms are run. IOS32_GUEST_MUTEX=0 restores the old no-op, and every
    line above has to flip: four trylocks that took what they should have been
    refused, and eight thousand torn sections. A falsification that lives in
    the suite rather than in somebody's memory of having tried it once.

    The app has to be one that imports pthread_mutex_trylock (tools/fixtures.py's
    mutex_trylock), because without trylock the single-thread half has no way
    to ask its question that is not itself a lock.

    Three later halves are about the uncontended acquire being answered without
    the bridge's section at all (ObjCBridge::fastGuestMutex), which is where
    the cost of a guest mutex went: 437 ns a lock/unlock pair before, 31 after.

      * the hand-off sweep. A release that does not take the table lock can
        lose a notify to a context that has evaluated its wait predicate and
        not yet gone to sleep, and a lost notify there is a hang rather than a
        delay. The sweep holds the section for a different number of
        microseconds every round so the release lands at every phase of the
        waiter's descent. It is run with a timeout for that reason: the
        failure it looks for does not return.
      * more mutexes than the fast table holds. Ownership lives in a fixed
        open-addressed table with an overflow map behind it, and the two have
        to agree about which record an address has -- a lock-free probe that
        missed an entry the locked one placed would give one address two
        records and leave a section open. This found exactly that, twice, on
        the first run of it: a release could not see an overflow entry, so
        1905 of 6000 mutexes stayed owned for ever.
      * destroy over a holder, which is the one path that has to empty a slot
        rather than free it -- a lock-free reader may be holding a pointer to
        it -- and lower the holder's own critical-section count with it.

    IOS32_MUTEX_FAST=0 is the third arm. It is not a falsification the way the
    no-op is: both arms have to give the *same* answers, and that is what is
    checked. A fast path that agrees with the slow one everywhere except under
    load is the failure this cannot catch and the suite can only narrow.
    """
    print("\nguest mutex")
    image = fixture_image("mutex_trylock")
    if not image.exists():
        check("the guest mutex probe's app is staged", False, True)
        return

    def run(real: bool, fast: bool = True) -> str:
        env = dict(os.environ)
        env["IOS32_GUEST_MUTEX"] = "1" if real else "0"
        env["IOS32_MUTEX_FAST"] = "1" if fast else "0"
        try:
            r = subprocess.run(
                [str(M32RUN), str(image), "--classes", "0", "--gmutex"],
                capture_output=True, text=True, env=env, timeout=120,
            )
        except subprocess.TimeoutExpired:
            # The shape a lost wake-up takes. Branch (1)'s wait has no timeout
            # of its own, on purpose -- a mutex that comes free is the only
            # thing that ends it -- so a notify nobody made is a probe that
            # never returns rather than a number that comes out wrong.
            return "TIMED OUT waiting for a guest mutex"
        if r.returncode != 0:
            raise SystemExit(f"m32run --gmutex failed:\n{r.stdout}\n{r.stderr}")
        return re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    real, noop, slow = run(True), run(False), run(True, fast=False)

    # The ownership algebra, on one host thread. The last of the four is the
    # control: after both holds are given back it really is free, so a probe
    # that answered "refused" to everything would fail here.
    for what, want in (
        ("held by another context on this same host thread", "refused"),
        ("after a stranger's unlock", "refused"),
        ("one unlock of two", "refused"),
        ("and the second", "took"),
    ):
        m = re.search(rf"{what}: trylock (\w+)", real)
        check(what, m and m.group(1), want)
        # And the same question with the no-op back: every one of them takes.
        m = re.search(rf"{what}: trylock (\w+)", noop)
        check(f"...and with the no-op back, {what}", m and m.group(1), "took")
    # A section held once and unlocked by another context is released, as a
    # default mutex on Darwin is: Marmalade's loader unlocks what a function it
    # ran on the main thread locked. Held twice -- above -- it is refused, as a
    # recursive mutex refuses a stranger.
    m = re.search(r"held once, then a stranger's unlock: trylock (\w+)", real)
    check("held once, a stranger's unlock releases it", m and m.group(1), "took")
    m = re.search(r"a recursive one held once, then a stranger's unlock: trylock (\w+)", real)
    check("...but not a recursive one's", m and m.group(1), "refused")
    # An rwlock's readers share it: a guest's TiViewProxy children were
    # read-locked by a context waiting for the main thread, whose own block
    # then read-locked them too, and as a mutex the main thread waited for
    # good. A writer is still kept out, also after the first reader goes.
    m = re.search(r"rwlock read by another context: tryrdlock (\w+), trywrlock (\w+)", real)
    check("a second reader shares an rwlock a reader holds; a writer does not",
          m and m.groups(), ("took", "refused"))
    m = re.search(r"the first reader gone, the second still reading: trywrlock (\w+)", real)
    check("...the lock passes to the reader still inside", m and m.group(1), "refused")
    m = re.search(r"both readers gone: trywrlock (\w+)", real)
    check("...and is free once both have gone", m and m.group(1), "took")
    m = re.search(r"written by another context: tryrdlock (\w+)", real)
    check("...and a writer keeps a reader out", m and m.group(1), "refused")
    # And the type a mutex was initialised with, read back from its attributes,
    # and std::recursive_mutex's constructor handing over recursive ones.
    src = read_source("core/src/bridge/objc_bridge.mm")
    check("pthread_mutex_init records the type its attributes carry",
          ('memory_.read<uint32_t>(attr) == kMutexAttrSig)' in src,
           "guestMutexMake(addr)->kind.store(kind, std::memory_order_relaxed);" in src,
           "cpu.r[1] = recursiveMutexAttr();" in src),
          (True, True, True))

    # ---- the identity a framework callback used to have, and now does not
    #
    # Nothing in the app called adoptGuestContext -- its own comment said so --
    # so a host thread a framework called the guest back on arrived with
    # current_thread_ null, and contextId() answered it with the *main
    # context's* identity. Two host threads, one answer, and `owner == self`
    # true for both: every guest critical section the main context was inside
    # stood open for the length of the callback.
    #
    # These two lines are that fact and its repair, one thread and one call
    # apart. The first is what trampolineCall used to do and the second is
    # what it does now; if the first ever reads "refused" the probe has
    # stopped asking the question, which is why it is checked rather than
    # assumed.
    m = re.search(r"host thread that adopted nothing: trylock (\w+)", real)
    check("a host thread that adopts nothing is the main context",
          m and m.group(1), "took")
    m = re.search(r"same thread with a callback context: trylock (\w+)", real)
    check("...and with a context of its own it is not", m and m.group(1),
          "refused")
    # And with the mutexes back to a no-op both arms take, which is the
    # control: the second line above is the table working, not the harness
    # answering "refused" to everything.
    m = re.search(r"same thread with a callback context: trylock (\w+)", noop)
    check("...and with the no-op back, neither is", m and m.group(1), "took")
    # The other half of giving a callback a context: it puts a slot in threads_
    # that holds an identity and nothing else -- no interpreter of ours. Three
    # diagnostics walk that table, and the heartbeat read `interpreter->steps()` for
    # every slot: on a guest's launch it dereferenced null at offset 0x2a0 and
    # killed the app the moment a framework callback adopted. The harness calls
    # it with such a slot live, so a crash is a non-zero exit and a hard stop
    # above; this asks that the call is still made at all, because a probe that
    # stopped calling it would pass silently.
    check("the heartbeat survives a context with no interpreter",
          bool(re.search(r"\d+ callbacks, \d+ messages, \d+ guest steps", real)),
          True)

    # ---- a callback's wait has a bound, and a thread body's has none
    #
    # Both adopt the same kind of slot. A callback's host thread is lent, and
    # whoever lent it may be waiting for it, so after a second it takes the
    # section over. A thread body's host thread is the guest's own, so it waits
    # for the unlock. A guest's loader thread was given the callback's bound,
    # took the section from the context inside it, and the main context then
    # faulted on what the two of them had half written. The main context holds
    # each mutex for 1.6 s here, so the two answers are 1.0 s apart and cannot
    # be read as each other.
    waits = dict(
        (who, (float(s), how)) for who, s, how in re.findall(
            r"(a callback's|a thread body's) lock, the main context holding it "
            r"1\.6 s: in after ([\d.]+) s, (took it over|after the unlock)", real))
    cb, body = waits.get("a callback's"), waits.get("a thread body's")
    check("a callback's mutex wait runs out its second and takes the section",
          (cb and cb[1], cb and 0.8 <= cb[0] < 1.5), ("took it over", True))
    check("...and a thread body's waits for the unlock",
          (body and body[1], body and body[0] >= 1.5), ("after the unlock", True))
    # The control: with the table off nobody waits at all, so the lines above
    # are the table answering and not the harness's clock.
    off = re.findall(r"a thread body's lock, the main context holding it 1\.6 s: "
                     r"in after ([\d.]+) s", noop)
    check("...and with the no-op back, neither waits", off and float(off[0]) < 0.5,
          True)
    objc_src = read_source("core/src/bridge/objc_bridge.mm")
    check("...and trampolineCall marks a thread's body when it adopts for one",
          (objc_src.count("if (early.on && body) b->markThreadBody();"),
           objc_src.count("if (body) b->markThreadBody();"),
           "!current_thread_->thread_body;" in objc_src),
          (1, 1, True))

    # ---- and the two pools do not starve each other
    #
    # An adopted context sits in the same table as a guest thread, because it
    # has to be found by identity and has to carry a lock count of its own. It
    # must not sit in the same bound: a callback that adopts and does not come
    # back holds its slot for as long as it runs, and the guest's own
    # threadMain -- an NSThread whose body is a run loop -- is that shape.
    # Eight of those against one bound of eight and createThread has nothing
    # left, which is the failure its own comment describes from the last time:
    # every later pthread_create fails silently and the scene never changes.
    #
    # Falsified by making the two pools one again, which is the code this
    # replaced: the same line then reads "room for 8 threads before and 0 with
    # all of them inside".
    m = re.search(r"(\d+) of (\d+) callback contexts taken; the guest had room "
                  r"for (\d+) threads before and (\d+) with all of them inside, "
                  r"and the callback pool had (\d+) left", real)
    check("a framework may take a context on every callback slot",
          m and m.group(1), m and m.group(2))
    check("...and the guest can still make every thread it could before",
          m and m.group(4), m and m.group(3))
    # The other half, and it is what makes the line above mean anything: the
    # callback pool really was full. If it were not, "the guest still has room"
    # would be a fact about an empty table.
    check("...because the callback pool really was exhausted",
          m and m.group(5), "0")
    # And a ninth entry while they are all inside. A callback goes without,
    # and is the main context for its length. The body of a thread the guest
    # started is one of the guest's threads on a device, with a pthread_self
    # of its own: left to borrow, a loader thread that made no GL context
    # current on its way out did that to the main thread, and nothing was
    # drawn again. It takes a slot out of the guest's threads' room, is
    # counted there while it is inside, and never takes the last eight of
    # them, which are pthread_create's.
    m = re.search(r"a ninth entry, the pool full: a callback (.+?) \(it is (.+?)\), "
                  r"a thread's body (.+?) \(it is (.+?)\); the guest had room for "
                  r"(\d+) threads with the body inside and (\d+) after, and the "
                  r"callback pool had (\d+) left", real)
    check("a callback that finds the pool full borrows the main identity, as it did",
          m and m.groups()[:2], ("went without", "the main context"))
    check("...and a thread's body is given an identity of its own all the same",
          m and m.groups()[2:4], ("got a context", "a context of its own"))
    check("...out of the guest's threads' room, and given back",
          m and (int(m.group(6)) - int(m.group(5)), m.group(7)), (1, "0"))
    m = re.search(r"(\d+) of (\d+) more bodies got one, which left the guest room "
                  r"for (\d+) threads; all out, it has room for (\d+)", real)
    check("...down to the eight slots kept for pthread_create, and no further",
          m and (int(m.group(2)) - int(m.group(1)), m.group(3), m.group(4) == m.group(2)),
          (8, "8", True))

    # The arranged collision. Left to the scheduler the blocking path almost
    # never runs -- a thread that has just released the mutex takes it again
    # before the one it woke gets a core -- so one context holds the section
    # for a fixed 20 ms while the other walks into the lock. Both halves of
    # what happens next are readable, and both flip.
    for out, arm, least, stamp in ((real, "", 10, "survived"),
                                   (noop, "with the no-op back, ", -1,
                                    "was overwritten")):
        m = re.search(r"the arranged collision: the second context waited "
                      r"(\d+) ms, the first one's stamp (\w[\w ]*)", out)
        check(f"{arm}the second context's lock blocked" if least > 0
              else f"{arm}the second context's lock did not block",
              m and (int(m.group(1)) >= least if least > 0
                     else int(m.group(1)) < 10), True)
        check(f"{arm}the held section kept its contents", m and m.group(2), stamp)

    two = re.compile(r"(\d+) host threads x (\d+) sections: (\d+) torn, "
                     r"counter (\d+) of (\d+), (\d+) found it held, "
                     r"(\d+) of those really waited")
    m = two.search(real)
    check("no section was entered by two contexts at once", m and m.group(3), "0")
    check("...and every section was counted", m and m.group(4), m and m.group(5))
    # Zero waits would mean the condition-variable path -- the only one of the
    # three real guest threads will take -- never executed, and the run would
    # have proved nothing about it. The arranged collision above is what makes
    # this at least one rather than a matter of luck.
    check("...and a context really did wait on the condition variable",
          m and int(m.group(7)) > 0, True)
    n = two.search(noop)
    # The falsification, and it has to be by content: the counter beside it
    # comes out exactly right in this arm too, run after run, because two
    # read-modify-writes of one guest word only interleave in a window a few
    # nanoseconds wide. Thousands of witnesses do not need the window.
    check("...and with the no-op back, sections really were entered twice",
          n and int(n.group(3)) > 1000, True)

    # ---- and the three halves the uncontended fast path added
    #
    # The sweep. It reports rather than asserts because what it looks for does
    # not come back: a wake-up lost between a release that never took the table
    # lock and a waiter that had already looked leaves branch (1) asleep for
    # good. So the assertion is that the line is there at all -- the run
    # reached the end -- and that the sweep really blocked, because a sweep in
    # which nothing ever waited would have swept over nothing.
    sweep = re.search(r"the hand-off swept over (\d+) phases x (\d+) rounds: "
                      r"(\d+) found it held, (\d+) really waited", real)
    check("the hand-off sweep finished", bool(sweep), True)
    check("...and the release really did have somebody to wake",
          sweep and int(sweep.group(4)) > 100, True)

    # More mutexes than the fast table has slots, so the overflow map behind it
    # is used. Both halves are content: every one held has to exclude, and
    # every one released has to be takeable. The second half is what caught a
    # release that could not see an overflow entry -- 4095 of 6000, and the
    # other 1905 owned for the rest of the session.
    many = re.search(r"(\d+) mutexes, more than the fast table holds: (\d+) of "
                     r"(\d+) refused while held, (\d+) of (\d+) taken once free",
                     real)
    check("every mutex past the fast table still excludes",
          many and (many.group(2), many.group(3)),
          many and (many.group(3), many.group(3)))
    check("...and every one of them can still be released",
          many and (many.group(4), many.group(5)),
          many and (many.group(5), many.group(5)))

    # Destroy over a holder. Undefined for the guest and done anyway; the entry
    # has to come free.
    doomed = re.search(r"a mutex destroyed under its holder: trylock (\w+) "
                       r"before, (\w+) after", real)
    check("a mutex destroyed under its holder was held before", 
          doomed and doomed.group(1), "refused")
    check("...and is free after", doomed and doomed.group(2), "took")

    # The third arm, and it is an agreement rather than a falsification: with
    # IOS32_MUTEX_FAST=0 every acquire takes the bridge's section and the table
    # lock as it did before this change, and every answer above has to be the
    # same one. A fast path that is right on its own and wrong beside the slow
    # one is the failure mode this is for.
    same = [
        (r"held by another context on this same host thread: trylock (\w+)",),
        (r"after a stranger's unlock: trylock (\w+)",),
        (r"one unlock of two: trylock (\w+)",),
        (r"and the second: trylock (\w+)",),
        (r"a mutex destroyed under its holder: trylock \w+ before, (\w+) after",),
    ]
    for (pat,) in same:
        a = re.search(pat, real)
        b = re.search(pat, slow)
        check(f"the slow path agrees: {pat.split(':')[0][:44]}",
              b and a and b.group(1), a and a.group(1))
    slow_many = re.search(r"(\d+) mutexes, more than the fast table holds: (\d+) of "
                          r"(\d+) refused while held, (\d+) of (\d+) taken once free",
                          slow)
    check("the slow path agrees: every mutex past the fast table",
          slow_many and (slow_many.group(2), slow_many.group(4)),
          many and (many.group(2), many.group(4)))
    slow_two = two.search(slow)
    check("the slow path agrees: no section was entered by two contexts",
          slow_two and slow_two.group(3), "0")


@functools.lru_cache(maxsize=None)
def runloops_probe() -> dict:
    """What `m32run --runloops` says, line by line. Run once: it takes seconds."""
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--runloops", "--classes", "0"],
                       capture_output=True, text=True)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    if r.returncode != 0:
        raise SystemExit(f"m32run --runloops failed:\n{out}")
    return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))


@functools.lru_cache(maxsize=None)
def runloops_passes_probe() -> dict:
    """The same with IOS32_RUNLOOP_PASSES=1, which asks one thing and ends."""
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--runloops", "--classes", "0"],
                       capture_output=True, text=True,
                       env={**os.environ, "IOS32_RUNLOOP_PASSES": "1"})
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    if r.returncode != 0:
        raise SystemExit(f"m32run --runloops in passes failed:\n{out}")
    return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))


@tier("local")
def check_a_guest_loop_goes_with_its_thread() -> None:
    """A run the device does not time is not timed, and its loop dies on time.

    `m32run --runloops` faulted at 0x0 outside the guest, twice, under load.
    Every turn of a guest thread's loop was cut into passes of a second, and a
    timed CFRunLoopRunInMode is a dispatch timer CoreFoundation makes for the
    run: it retains the loop and gives it back from its cancel handler, on a
    queue of the system's, some time after the run has returned. One time in
    five that is after the thread has ended, so the loop was deallocated on a
    worker thread while the thread that had joined its owner went on -- and
    what the probe went on to do was invalidate the timer that had been on
    the loop, which is what a guest does after pthread_join too. On the device
    that is sound: CFRunLoopRun asks for 1.0e10 seconds, CF times nothing
    above 504911232, and the loop goes with its thread before the join
    returns. With nothing but CoreFoundation in the process, the timed pass
    and the invalidate after the join fault inside five hundred rounds.

    So an untimed wait is one untimed call, and what the passes were for is
    an observer's while the loop is listed: the session's stop, which CF drops
    for a loop not yet running and gives to the innermost run of one that is.
    IOS32_RUNLOOP_PASSES=1 is the passes.
    """
    print("\na guest thread's loop goes with its thread")
    if not PRIMARY_IMAGE.exists():
        check("the image the probe is run with is staged", False, True)
        return
    loops = runloops_probe()
    # Counted, twice a round: while the run goes on the loop is held once more
    # than before it, by the bridge's list and not by a timer of CF's as well;
    # and after the join nothing holds it but the probe.
    check("a loop CFRunLoopRun turns is held once, and gone when the join returns",
          loops.get("CFRunLoopRun's loop held once, gone at the join"), "40 of 40")
    check("...and one -[NSRunLoop run] turns",
          loops.get("run's loop held once, gone at the join"), "40 of 40")
    # The same count in passes, where CF's timer holds every one of them: what
    # says the count above can tell the two apart.
    check("...in passes not one is, which is what the count is there to see",
          runloops_passes_probe().get("in passes, loops held once and gone at the join"),
          "0 of 40")
    # A pass was in a pool, and one run is not: CoreFoundation's own pool
    # round each callout is what gives these back.
    check("what the run's callouts autoreleased is given back while it runs",
          loops.get("...and what its callouts autoreleased given back"), "yes")
    check("the session's end reaches a run that is inside one of its own",
          (loops.get("...and one that was inside a run of its own"),
           loops.get("...within half a second as well")), ("yes", "yes"))

    src = read_source("core/src/bridge/objc_bridge.mm")
    check("an untimed run asks for what CoreFoundation's own asks for",
          ("constexpr CFTimeInterval kCFUntimed = 1.0e10;" in src,
           "constexpr CFTimeInterval kCFUntimedAbove = 504911232.0;" in src),
          (True, True))
    turn = src[src.index("void ObjCBridge::turnGuestCFRunLoop() {"):]
    turn = turn[:turn.index("\n}\n")]
    check("CFRunLoopRun is one untimed call, and passes only when asked",
          ("const CFTimeInterval pass = guestLoopPasses() ? 1.0 : kCFUntimed;" in turn,
           "r = CFRunLoopRunInMode(kCFRunLoopDefaultMode, pass, false);" in turn),
          (True, True))
    nsrun = src[src.index("bool ObjCBridge::turnGuestRunLoop("):]
    nsrun = nsrun[:nsrun.index("\n}\n")]
    check("a date CoreFoundation would not time is not timed, a nearer one is",
          ("const bool untimed = left > kCFUntimedAbove && !guestLoopPasses();" in nsrun,
           "const CFTimeInterval pass = untimed ? kCFUntimed : left > 1.0 ? 1.0 : left;"
           in nsrun), (True, True))
    made = src[src.index("ObjCBridge::ListedGuestLoop::ListedGuestLoop("):]
    made = made[:made.index("\n}\n")]
    check("the observer is in the loop for as long as the loop is listed",
          ("if (guestLoopPasses()) return;" in made,
           "nullptr, kCFRunLoopEntry | kCFRunLoopBeforeTimers | kCFRunLoopBeforeWaiting,"
           in made,
           "CFRunLoopAddObserver((CFRunLoopRef)loop_, watch, (CFStringRef)mode_);" in made),
          (True, True, True))
    check("it stops the run it is called from once the session has ended",
          "if (static_cast<std::atomic<bool>*>(info)->load(std::memory_order_acquire)) {\n"
          "                CFRunLoopStop(CFRunLoopGetCurrent());" in made
          and "ctx.info = &bridge_.guest_loops_stopped_;" in made, True)
    gone = src[src.index("ObjCBridge::ListedGuestLoop::~ListedGuestLoop() {"):]
    gone = gone[:gone.index("\n}\n")]
    check("...and is out of it before the loop is given back",
          0 < gone.find("CFRunLoopRemoveObserver((CFRunLoopRef)loop_")
          < gone.find("CFRelease((CFRunLoopRef)loop_);"), True)
    switch = src[src.index("bool ObjCBridge::guestLoopPasses() {"):]
    switch = switch[:switch.index("\n}\n")]
    check("IOS32_RUNLOOP_PASSES=1 is the passes, and is written down",
          ('getenv("IOS32_RUNLOOP_PASSES")' in switch,
           "`IOS32_RUNLOOP_PASSES=1`" in read_source("docs/debugging.md")),
          (True, True))
    # The probe's own arms that still meet a timed run leave nothing for
    # whoever joins: the thread takes its timer off its loop itself.
    probe = read_source("core/host/m32run.cpp")
    arm = probe[probe.index("if (passes_env && passes_env[0] == '1') {"):]
    arm = arm[:arm.index("return 0;")]
    check("the probe's timed arm takes its timer and observer off on the thread",
          0 < arm.find("bridge.guestCFRunLoopRun(0);")
          < arm.find("CFRunLoopTimerInvalidate(timer);")
          < arm.find("CFRunLoopObserverInvalidate(leaving);")
          < arm.find("back = true;") < arm.find("t.join();"), True)


def sourceloop_probe(switch: str | None = None, passes: bool = False) -> str:
    """What `m32run --sourceloop` prints, with the fix's switch as given."""
    env = {**os.environ}
    env.pop("IOS32_SOURCE_LOOP", None)
    env.pop("IOS32_RUNLOOP_PASSES", None)
    if switch is not None:
        env["IOS32_SOURCE_LOOP"] = switch
    if passes:
        env["IOS32_RUNLOOP_PASSES"] = "1"
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--sourceloop", "--classes", "0"],
                       capture_output=True, text=True, env=env)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    if r.returncode != 0:
        raise SystemExit(f"m32run --sourceloop failed:\n{out}")
    return out


@tier("local")
def check_a_source_is_told_its_loop() -> None:
    """A run loop source's schedule and cancel callbacks are given the loop.

    A guest's CFRunLoopSource has a schedule and a cancel callback, which
    CoreFoundation calls with the loop the source went onto or came off and
    the mode. The bridge's trampolines for the two passed the guest zero for
    both. A guest that keeps the loop its schedule callback is given, and
    after CFRunLoopSourceSignal wakes it with CFRunLoopWakeUp only where it
    has one, then woke nothing; and a signal alone does not wake a loop. While
    every turn of a guest thread's loop was cut into passes of a second the
    source was performed at the next pass, up to a second late. Since
    CFRunLoopRun is the one untimed call it is on the device (see
    check_a_guest_loop_goes_with_its_thread) nothing performed it at all: a
    job thread that runs its loop for such a source never ran a job, and the
    thread that queued the jobs waited for them for good.

    The device passes the loop and the mode, so the guest is given its words
    for them: the handle CFRunLoopGetCurrent answers on the loop's thread,
    and the one in the cell of the mode constant it imported. cancel is given
    the word the loop already has. IOS32_SOURCE_LOOP=0 passes the zeroes.

    m32run --sourceloop runs it as a guest does: the three callbacks and the
    thread's body are guest code assembled into the probe, and every
    CoreFoundation call goes through its trap.
    """
    print("\na run loop source's callbacks are given the loop and the mode")
    if not PRIMARY_IMAGE.exists():
        check("the image the probe is run with is staged", False, True)
        return

    def said(out: str, prefix: str):
        m = re.search(r"(?m)^  " + re.escape(prefix) + r"(.*)$", out)
        return m.group(1).strip() if m else None

    out = sourceloop_probe()
    check("schedule is called once by the add, with a loop",
          (said(out, "schedule is called "), said(out, "...with a loop: ")),
          ("1 time(s) by the add", "yes"))
    check("...which is the word CFRunLoopGetCurrent answers on that thread",
          said(out, "...the word CFRunLoopGetCurrent answers: "), "yes")
    check("...and the mode is the word of the constant the guest imported",
          said(out, "...and the default mode's word: "), "yes")
    check("the word reaches the thread's own loop",
          said(out, "the word names this thread's loop: "), "yes")
    # What a guest does with it in schedule and undoes in cancel.
    check("a reference taken on it and a CFRelease leave the loop's count where it was",
          said(out, "a reference the guest takes on it is "),
          "1, and its CFRelease of the word leaves the count where it was")
    check("a signalled source is performed by a turn, as before",
          said(out, "signalled, the source is performed "), "1 time(s) by a turn")
    check("cancel is called once by the remove, with the same loop and mode",
          (said(out, "cancel is called 1 time(s) by the "),
           said(out, "...with the loop schedule had: "),
           said(out, "...and the mode schedule had: ")), ("remove", "yes", "yes"))
    check("a source with neither callback is called nothing and still performed",
          said(out, "with neither callback "),
          "0 call(s) are made and the source is performed 1 time(s)")
    # The behaviour: a guest thread inside CFRunLoopRun, nothing else on its
    # loop, and the wake a guest makes only through the word it was given.
    check("the thread is a guest thread, running its loop",
          said(out, "the thread "), "is running its loop")
    check("its schedule callback is given its own loop, not the asker's",
          (said(out, "on its own thread schedule is given that thread's loop: "),
           said(out, "...which is not the loop of the thread that asks: ")),
          ("yes", "yes"))
    check("...in the default mode, where the source was added in the common modes",
          said(out, "...in the default mode, for the common modes: "), "yes")
    check("signalled and woken through that word, the source is performed at once",
          said(out, "signalled and woken through that word, the source is performed "
                    "within 100 ms: "), "yes")
    check("the run still stops, and cancel is given the loop schedule had",
          (said(out, "stopped, the run returns and the thread "),
           said(out, "cancel is called 1 time(s) on the way out, with the loop "
                     "schedule had: ")), ("ends", "yes"))

    # With the switch the guest is given zero again and wakes nothing: an
    # untimed run never performs the source, which is what says the probe can
    # tell.
    off = sourceloop_probe("0")
    check("IOS32_SOURCE_LOOP=0: schedule is given no loop",
          (said(off, "schedule is called "), said(off, "...with a loop: ")),
          ("1 time(s) by the add", "no"))
    check("...and the thread's source is not performed, then or later",
          (said(off, "signalled and woken through that word, the source is performed "
                     "within 100 ms: "),
           said(off, "...or within the next second and a half: ")), ("no", "no"))
    check("...though the run still stops",
          said(off, "stopped, the run returns and the thread "), "ends")
    # And in passes of a second it is performed late, at the next pass: what
    # hid the zero for as long as every run was timed.
    late = sourceloop_probe("0", passes=True)
    check("...in passes it is performed, at a pass's end and not at the wake",
          said(late, "...or within the next second and a half: "), "yes")

    src = read_source("core/src/bridge/objc_bridge.mm")
    made = src[src.index('if (sym == "_CFRunLoopSourceCreate") {'):]
    made = made[:made.index("CFRunLoopSourceCreate(nullptr, order, &host)")]
    check("schedule is given handles for the loop and the mode it was called with",
          ("host.schedule = [](void* info, CFRunLoopRef rl, CFStringRef mode) {" in made,
           "const uint32_t rl_word = words ? s->bridge->handleFor((void*)rl) : 0;" in made,
           "const uint32_t mode_word = words ? s->bridge->handleFor((void*)mode) : 0;"
           in made,
           "callGuestPointer(s->schedule, {s->info, rl_word, mode_word}" in made),
          (True, True, True, True))
    check("cancel is given the word the loop has, and makes none",
          ("host.cancel = [](void* info, CFRunLoopRef rl, CFStringRef mode) {" in made,
           "sourceLoopWords() ? s->bridge->existingHandleFor(rl) : 0;" in made,
           "callGuestPointer(s->cancel, {s->info, rl_word, mode_word}" in made),
          (True, True, True))
    switch = src[src.index("bool ObjCBridge::sourceLoopWords() {"):]
    switch = switch[:switch.index("\n}\n")]
    check("IOS32_SOURCE_LOOP=0 is the zeroes, and is written down",
          ('getenv("IOS32_SOURCE_LOOP")' in switch,
           "`IOS32_SOURCE_LOOP=0`" in read_source("docs/debugging.md")),
          (True, True))


@tier("mac")
def check_a_callback_is_handed_every_word_it_takes() -> None:
    """A call into the guest puts the words past the fourth on its stack.

    callGuest takes the words for r0-r3 and the words for the stack apart.
    Four callbacks listed all of theirs as the first, and the fifth went
    nowhere: a notification center's userInfo, a net service browser's info,
    a compressed frame's sample buffer, and seven words of a DNS-SD record. A
    logging library that looks for its viewer on the local network asserted
    that its info was there, which stopped the callback; it made another
    browser at every turn, each with a socket, until no file could be opened.

    **m32run --callbackwords** calls a function of the guest's with ten words
    listed three ways, and posts a notification with a userInfo.
    """
    print("\na callback is handed every word it takes")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--callbackwords", "--classes", "0"],
                           capture_output=True, text=True, timeout=120)
    said = dict(re.findall(r"(?m)^  ([^:\n]+): (.*)$", r.stdout))
    check("in the registers and on the stack in order, whichever list they came in",
          [said.get(k) for k in ("four and six for the stack", "ten together", "seven and three")],
          ["1 2 3 4 5 6 7 8 9"] * 3)
    check("an observer of a CFNotificationCenter has the object and the userInfo of the post",
          said.get("a notification's observer is handed its object and its userInfo"), "yes yes")
    record = read_source("core/src/bridge/cg_bridge.mm")
    body = record[record.index("void CgBridge::HostClient::deliver("):]
    body = body[:body.index("\n}\n")]
    check("the callbacks of a host, a service, a browser and a monitor end in the error and the info, "
          "and one that fails is said",
          (body.index("args.push_back(error_cell);") < body.index("args.push_back(info);")
           < body.index("callGuestPointer(fn, args, {}, nullptr, &why)") < body.index("callback FAILED"),
           read_source("core/src/bridge/cg_bridge/network.mm").count("c->deliver(\"")), (True, 4))


@tier("local")
def check_a_cf_context_is_retained_and_released_by_the_guests_own_functions() -> None:
    """A CoreFoundation context's retain and release are the guest's, called when CF calls them.

    A timer, an observer, a file descriptor and a run loop source are made
    with a context, and a stream, a host and a net service are given a
    client with one: version, info, retain, release, copyDescription.
    CoreFoundation calls retain on the info when it makes the object or sets
    the client, keeps what retain answers and hands that to every callback,
    takes a hold of its own around each callout of a timer, a descriptor and
    a stream, and calls release when it lets go: at the invalidation (which
    a one-shot timer has once it has fired), at a source's deallocation, at a
    client's replacement or removal. Measured on this Mac's CoreFoundation
    and CFNetwork, which are the device's code.

    The bridge gave CoreFoundation a record of its own as the info and the
    guest's retain and release to nobody. A guest that passed CFRetain and
    CFRelease and let go of its own reference had every callback after that
    with an info that was gone; one whose release frees the info leaked it.
    CoreFoundation is given functions of the bridge's for whichever of the
    two the guest gave, which enter the guest's own the way the callouts are
    entered. A run loop source is released only when it is deallocated, and
    the handle table kept every one the guest made for the session; one the
    guest has let go of is given back at the end of the turn now, so its
    release comes when the guest's last reference and the loop's have gone.

    m32run --cfcontext makes every one through its trap, with a retain, a
    release and callbacks that are guest code assembled into the probe, an
    info that counts its references and is let go of at the last, and the
    guest's own reference let go of after the object is made.
    IOS32_CF_CONTEXT_HOLD=0 gives CoreFoundation neither function, as before,
    which is the arm where the callbacks are handed an info that is gone.
    """
    print("\na CoreFoundation context's retain and release are the guest's own")
    if not PRIMARY_IMAGE.exists():
        check("the image the probe is run with is staged", False, True)
        return

    def probe(switch: str | None = None) -> str | None:
        env = {**os.environ}
        env.pop("IOS32_CF_CONTEXT_HOLD", None)
        if switch is not None:
            env["IOS32_CF_CONTEXT_HOLD"] = switch
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--cfcontext", "--classes", "0"],
                           capture_output=True, text=True, env=env, timeout=300)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
        if r.returncode != 0:
            check(f"m32run --cfcontext runs (IOS32_CF_CONTEXT_HOLD={switch})", out[-2000:], "")
            return None
        return out

    out = probe()
    if out is None:
        return

    def said(label: str, text: str | None = None):
        m = re.search(r"(?m)^  " + re.escape(label) + r": (.*)$", out if text is None else text)
        return m.group(1).strip() if m else None

    # A timer: once at its making, around its callout, at its invalidation.
    check("a timer's info is retained once when it is made, the info it was given",
          said("timer: retained when it is made, with its info"), "1 yes")
    check("...and still held when the guest lets go of its own reference",
          said("timer: the guest's own reference let go, the info still held"), "yes")
    check("...its callout is given the info, never one let go of",
          said("timer: fired once, its callout given the info, never one let go of"), "yes yes")
    check("...retained and released around the callout, and released at the invalidation "
          "that ends a one-shot timer",
          said("timer: retained and released in all, around the callout and at the "
               "invalidation that ends a one-shot timer"), "2 2")
    check("...which lets the info go, and a CFRelease after releases nothing",
          (said("timer: the last release lets the info go"),
           said("timer: its CFRelease releases nothing more")), ("yes", "yes"))
    check("an unscheduled timer is released at its invalidation and not before",
          said("unscheduled timer: released before its invalidation, and at it"), "0 1")
    check("CFRunLoopTimerGetContext answers the guest's info, retain and release, and no "
          "info once the invalidation has released it",
          (said("unscheduled timer: its context's info (1 the guest's, 0 none), retain, "
                "release"),
           said("unscheduled timer: after it, its context's info, retain, release")),
          ("1 yes yes", "0 yes yes"))
    check("a retain's answer is the info: the callout is given it, and it is what is "
          "released",
          (said("timer whose retain answers another info: the callout given that one"),
           said("timer whose retain answers another info: that one retained and released, "
                "the one it was made with retained and released")),
          ("yes", "1 2 1 0"))
    check("a null function is not called, and the other one is when CoreFoundation calls it",
          (said("timer with neither function: the callout has its info, nothing else is "
                "called"),
           said("timer with a retain and no release: retained, released"),
           said("timer with a release and no retain: retained, released")),
          ("yes", "2 0", "0 1"))
    # A release CoreFoundation makes holding the object's own lock is entered
    # later, from the main queue: an invalidation from outside the bridge while
    # another thread holds it waits for nothing, and nor does a third thread's
    # call that takes the object's lock.
    held = ("invalidated outside the bridge while another thread holds it, the invalidation "
            "and a third thread's call on it come back, released meanwhile and after")
    check("a timer's and an observer's release is not entered under their lock: an "
          "invalidation outside the bridge and a call on the object come back while "
          "another thread holds the bridge, and the release is made after",
          (said("timer: " + held), said("observer: " + held)), ("yes 0 1", "yes 0 1"))
    # And waits for CoreFoundation's own hold around a callout, taken under its
    # lock, so that nothing releases the info before the callout's hold.
    check("a release made while a hold of CoreFoundation's is out waits for that hold",
          said("timer invalidated while a hold of CoreFoundation's is out: released while it "
               "is out, and once it is given back"), "0 1")
    check("a timer with no record, where an invalidated one's record points, answers no "
          "context",
          said("a timer with no record where an invalidated one's record points: its "
               "context's info, retain, release"), "0 0 0")
    check("a client with a retain and no release makes no copy of its record a refused "
          "retain would leave",
          said("stream client with a retain and no release, delivered to once the guest is "
               "refused: copies of its record made"), "0")
    # An observer: no hold around its callout.
    check("an observer's info is retained when it is made, and its callout given it",
          (said("observer: retained when it is made, with its info"),
           said("observer: its callout given the info, never one let go of")),
          ("1 yes", "yes yes"))
    check("...no hold around the callout, and released at the invalidation, which lets "
          "it go",
          (said("observer: retained and released before its invalidation"),
           said("observer: released by its invalidation, which lets the info go")),
          ("1 0", "1 yes"))
    # A file descriptor: a hold around its callout.
    check("a file descriptor's info is retained when it is made, and its callout given it",
          (said("file descriptor: made, and retained when it is made"),
           said("file descriptor: its callout given the info, never one let go of")),
          ("yes 1", "yes yes"))
    check("...held around the callout, and released at the invalidation, which lets it go",
          (said("file descriptor: retained and released in all, around the callout"),
           said("file descriptor: released by its invalidation, which lets the info go")),
          ("2 1", "2 yes"))
    # A run loop source: released only when it is deallocated.
    check("a source's info is retained when it is made, and the source performed with it",
          (said("source: retained when it is made, with its info"),
           said("source: performed with the info, never one let go of")),
          ("1 yes", "yes yes"))
    check("...not released by the perform, the remove, the invalidation, or within the "
          "turn of the guest's CFRelease",
          (said("source: released by the perform, the remove and the invalidation"),
           said("source: released by the guest's CFRelease, within the turn")),
          ("0", "0"))
    check("...but once that turn is over, which lets the info go",
          said("source: released once the turn is over, which lets the info go"), "1 yes")
    check("a source let go of on a loop is released when the loop lets go, and its word "
          "names it until then",
          (said("source let go of on a loop: released at the turn's end"),
           said("source let go of on a loop: its word still signals it, performed"),
           said("source let go of on a loop: released once the invalidation takes it off")),
          ("0", "1", "1"))
    # A stream's client: a hold around each delivery, released at replacement
    # and removal.
    check("a stream client's info is retained when it is set, and its callback given it",
          (said("stream client: retained when it is set, with its info"),
           said("stream client: its callback given the info, never one let go of")),
          ("1 yes", "yes yes"))
    check("...held around each delivery",
          said("stream client: a hold around each delivery, given back after it"), "yes")
    check("...released when the client is replaced, which lets it go, and the new one "
          "retained",
          said("stream client: set again, the one before released and let go, the new one "
               "retained"), "1 yes 1")
    check("...and the new one released when it is taken away",
          said("stream client: taken away, the new one released"), "1")
    # A host's, a net service's and a browser's.
    check("a host's and a net service's client are retained when set and released when "
          "taken away, a browser's when it is made and at its invalidation",
          (said("host client: retained when it is set, released when it is taken away"),
           said("net service client: retained when it is set, released when it is taken "
                "away"),
           said("browser: retained when it is made, released at its invalidation")),
          ("1 1", "1 1", "1 1"))
    check("a proxy configuration request's info is retained when it is asked for, given "
          "to its callback, and released when its source comes off the loop",
          (said("proxy configuration: retained when it is asked for, its callback given the "
                "info"),
           said("proxy configuration: released after the callback, and when the source comes "
                "off its loop")),
          ("1 yes", "0 1"))
    # And as it was: nothing of the guest's is called, and once the guest has
    # let go of its own reference its callbacks are handed an info that is gone.
    off = probe("0")
    if off is None:
        return
    check("IOS32_CF_CONTEXT_HOLD=0: nothing is retained, and the callouts are handed an "
          "info the guest let go of",
          (said("timer: retained when it is made, with its info", off),
           said("timer: fired once, its callout given the info, never one let go of", off),
           said("observer: its callout given the info, never one let go of", off),
           said("source: performed with the info, never one let go of", off),
           said("stream client: its callback given the info, never one let go of", off)),
          ("0 no", "yes no", "yes no", "yes no", "yes no"))
    check("...nothing is released, and a source the guest let go of is kept",
          (said("unscheduled timer: released before its invalidation, and at it", off),
           said("source let go of on a loop: released once the invalidation takes it off",
                off),
           said("host client: retained when it is set, released when it is taken away", off)),
          ("0 0", "0", "0 0"))
    src = read_source("core/src/bridge/objc_bridge.mm")
    switch = src[src.index("bool guestInfoHoldOn() {"):]
    switch = switch[:switch.index("\n}\n")]
    check("IOS32_CF_CONTEXT_HOLD=0 is the switch, and is written down",
          ('getenv("IOS32_CF_CONTEXT_HOLD")' in switch,
           "`IOS32_CF_CONTEXT_HOLD=0`" in read_source("docs/debugging.md")),
          (True, True))


@tier("local")
def check_a_guest_threads_cfrunlooprun_runs_until_it_is_stopped() -> None:
    """CFRunLoopRun on a thread of the guest's own does not come back by itself.

    It was answered everywhere with one turn of ten milliseconds, which is
    what the main thread has to be given -- the main context in an unbounded
    run loop holds the turn every answer has to come through -- and which
    assumed a guest that means to go on waiting calls it again. A thread whose
    whole body is "put a timer on my loop, CFRunLoopRun, clean up" does not:
    a guest's sound thread that does it was over ten milliseconds after it
    began, the timer that emptied its queue of commands went with it, and the
    main thread waited on a full queue for the rest of the run.

    So, off the main thread, it is what CoreFoundation's is: the default mode
    until the loop is stopped or has nothing left to run, with the loop
    listed where the session's end stops it, like -[NSRunLoop run]. Where it
    is cut into passes (IOS32_RUNLOOP_PASSES=1; see
    check_a_guest_loop_goes_with_its_thread for why it no longer is), the
    guest's own CFRunLoopStop is written down first, because CF drops a stop
    that lands between two passes and the guest that sent it goes on to join
    the thread (m32run --runloops).
    """
    print("\na guest thread's CFRunLoopRun")
    if not PRIMARY_IMAGE.exists():
        check("the image the probe is run with is staged", False, True)
        return
    loops = runloops_probe()
    check("on a thread of the guest's it goes on running, its timer firing",
          (loops.get("CFRunLoopRun on a thread, still going at a second"),
           loops.get("...its timer firing all the while")), ("yes", "yes"))
    check("...until another thread stops the loop, and then at once",
          (loops.get("...comes back when another thread stops the loop"),
           loops.get("...within a tenth of a second")), ("yes", "yes"))
    passes = runloops_passes_probe()
    check("...in passes, a stop that lands between two ends it all the same",
          (passes.get("a stop sent between two passes still ends the run"),
           passes.get("...at the end of the pass it followed")), ("yes", "yes"))
    check("on the main thread it is one bounded turn, as it was",
          (loops.get("the main thread's CFRunLoopRun is a bounded turn"),
           loops.get("...that ran the loop")), ("yes", "yes"))
    check("the session's end stops it, promptly",
          (loops.get("the session stopping it ends a CFRunLoopRun"),
           loops.get("...within half a second too")), ("yes", "yes"))
    check("...and one asked for afterwards is not run at all",
          loops.get("a CFRunLoopRun after the stop comes back at once"), "yes")

    src = read_source("core/src/bridge/objc_bridge.mm")
    run = src[src.index("void ObjCBridge::guestCFRunLoopRun(uint32_t frame) {"):]
    run = run[:run.index("\n}\n")]
    check("the main thread keeps its bound, and only the main thread",
          "if (pthread_main_np()) {\n"
          "            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);\n"
          "        } else {\n"
          "            turnGuestCFRunLoop();" in run, True)
    turn = src[src.index("void ObjCBridge::turnGuestCFRunLoop() {"):]
    turn = turn[:turn.index("\n}\n")]
    check("each pass is CF's own call, in a pool of its own",
          "@autoreleasepool {\n"
          "            r = CFRunLoopRunInMode(kCFRunLoopDefaultMode, pass, false);" in turn,
          True)
    check("...ended by what ends CF's, by the guest's stop and by the session's",
          ("if (r == kCFRunLoopRunStopped || r == kCFRunLoopRunFinished) break;" in turn,
           "if (stop_asked.load(std::memory_order_acquire)) break;" in turn,
           "if (guest_loops_stopped_.load(std::memory_order_acquire)) break;" in turn),
          (True, True, True))
    # One list for both ways of turning a loop, so that one stop reaches both.
    nsrun = src[src.index("bool ObjCBridge::turnGuestRunLoop("):]
    nsrun = nsrun[:nsrun.index("\n}\n")]
    check("the loop is on the list the session's end stops, as NSRunLoop's is",
          ("ListedGuestLoop listed(*this, loop, kCFRunLoopDefaultMode, &stop_asked);" in turn,
           "ListedGuestLoop listed(*this, loop, mode, nullptr);" in nsrun),
          (True, True))
    stop = src[src.index("void ObjCBridge::guestCFRunLoopStop(const void* loop) {"):]
    stop = stop[:stop.index("\n}\n")]
    check("the guest's stop is written down before the real one is made",
          0 < stop.find("stop_asked->store(true, std::memory_order_release);")
          < stop.find("CFRunLoopStop((CFRunLoopRef)loop);"), True)
    # By hand, which the generator reads off the source: a generated
    # CFRunLoopStop would be the real call alone.
    check("CFRunLoopStop is answered by hand, and enters where it is answered",
          ('if (sym == "_CFRunLoopStop") {' in src,
           '{"_CFRunLoopStop", 110},' in src,
           "IOS32_GEN(CFRunLoopStop," in read_source("core/src/bridge/generated_bridges.mm")),
          (True, True, False))
    # And what the heartbeat says of a guest whose worker is gone.
    check("a stall names the threads that have ended",
          '" thread(s) ended (from "' in src, True)


def _heapleftovers(**env: str) -> dict[str, str]:
    """What `m32run --heapleftovers` said, by label."""
    base = {k: v for k, v in os.environ.items()
            if k not in ("IOS32_LARGE_FREED_ZERO", "IOS32_QUARANTINE")}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--heapleftovers", "--classes", "0"],
                       capture_output=True, text=True, timeout=300, env={**base, **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --heapleftovers failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("what a freed block leaves behind"):]
    return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))


@tier("local")
def check_a_small_block_never_holds_what_a_large_one_left() -> None:
    """A small block is not handed the bytes a large block was freed with.

    A guest's list widget kept the index of its pressed row in a field neither
    of its constructors set, and read it at the end of every touch. On a
    device the field was zero, or what some other small object had left there:
    a block past 15 KB was the VM system's, came as zero pages and went back
    when it was freed, and nothing small was ever cut from its bytes. Here one
    arena holds every size, best fit cut the widget's 160 bytes out of the
    hole a 12.7 MB decoding buffer had left, and the index was a pixel.

    m32run --heapleftovers fills a large block, frees it and takes small
    blocks until one lands in its hole. It has to be zero. A small block's own
    leftovers are still there for the next small block -- zeroing everything
    would hide every such field for good and is not what a device did -- and
    a large block keeps its bytes for as long as it is held back from reuse,
    which is what the hold-back is for. IOS32_LARGE_FREED_ZERO=0 leaves the
    large block's bytes for whoever comes next.
    """
    print("\na small block never holds what a large one left")
    got = _heapleftovers()
    check("a small block cut from a large one's hole is zero",
          got.get("a small block cut from a large one's hole"), "zero")
    check("...while one that takes a small block's place finds what that left",
          got.get("a small block where a small one was"), "what the small one left")
    check("a large block keeps its bytes while it is held back",
          got.get("a large block held back keeps its bytes"), "yes")
    check("...and is zeroed as it is let go",
          got.get("...and is zero once it is let go"), "yes")
    off = _heapleftovers(IOS32_LARGE_FREED_ZERO="0")
    check("IOS32_LARGE_FREED_ZERO=0: the small block holds the large one's bytes",
          (off.get("a small block cut from a large one's hole"),
           off.get("...and is zero once it is let go")),
          ("what the large one left", "no"))
    check("...and the small one's leftovers are there either way",
          off.get("a small block where a small one was"), "what the small one left")
    src = read_source("core/src/bridge/libc_bridge.mm")
    rel = src[src.index("void GuestHeap::release(Block b) {"):]
    rel = rel[:rel.index("\n}\n")]
    zero = "if (size >= quantum(kLargeAlloc) && largeFreedZeroOn())"
    check("the bytes go as the block reaches the free list, after the hold-back",
          (zero in rel and rel.index("++double_frees_;") < rel.index(zero)
           < rel.index("uint32_t total = size;") < rel.index("it = holePut(it, block, total);"),
           "memset" in src[src.index("void GuestHeap::freeLocked(uint32_t addr) {"):
                           src.index("void setQuarantineBudget(uint64_t bytes) {")]),
          (True, False))
    check("IOS32_LARGE_FREED_ZERO=0 is read once and is in the notes",
          ('getenv("IOS32_LARGE_FREED_ZERO")' in src,
           "`IOS32_LARGE_FREED_ZERO=0`" in (ROOT / "docs" / "debugging.md").read_text()),
          (True, True))


@tier("local")
def check_best_fit_reads_the_holes_by_size() -> None:
    """The heap finds its hole in a size order, and it is the hole a full scan finds.

    The guest heap kept its holes in one vector sorted by address, and best
    fit compared every one of them for each request that no hole fitted
    exactly; a free moved half the vector to put one hole in. A guest with
    ten thousand holes -- a managed runtime after its first scene -- spent an
    eighth of its first frame in that loop and a quarter of a later load in
    it and the moves.

    The holes are kept twice now: by address, where a freed block finds its
    neighbours, and by (size, address), where the first entry at or past a
    size is the smallest hole that holds it and the lowest of those. Which
    block a request gets is pinned by other checks and must not move, so
    **m32run --heap-holes** writes the full scan out again as a model over a
    list of its own and gives a heap and the model the same requests: mixed
    sizes, frees and reallocs, large blocks with their payload on a page;
    then twenty thousand blocks into twenty thousand holes none of which
    fits exactly, timed. The full scan took 275 ms for those on the machine
    this was written on and the size order 3.3 ms; the bound here is 100 ms,
    thirty times that, and a fifth of what the model takes in the same
    process, which holds however loaded the host is.
    """
    print("\nbest fit reads the holes by size")
    base = {k: v for k, v in os.environ.items()
            if k not in ("IOS32_LARGE_FREED_ZERO", "IOS32_QUARANTINE")}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--heap-holes", "--classes", "0"],
                       capture_output=True, text=True, timeout=300, env=base)
    if r.returncode != 0:
        raise SystemExit(f"m32run --heap-holes failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("a heap with many holes"):]
    rows = re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M)
    got = dict(rows)
    mixed = re.fullmatch(r"(\d+) of (\d+)",
                         got.get("mixed sizes: placed where reading every hole places them", ""))
    check("mixed sizes, frees and reallocs: every block where the full scan puts it",
          bool(mixed) and mixed.group(1) == mixed.group(2) and int(mixed.group(2)) > 30000,
          True)
    kinds = re.fullmatch(r"(\d+) large, (\d+) grown in place", got.get("...of which", ""))
    check("...large blocks and blocks grown in place among them",
          bool(kinds) and int(kinds.group(1)) > 500 and int(kinds.group(2)) > 500, True)
    left = re.fullmatch(r"(\d+) and (\d+)",
                        got.get("...holes left, here and in the model", ""))
    check("...and the same holes left over",
          bool(left) and left.group(1) == left.group(2) and int(left.group(1)) > 100, True)
    checks = [v for k, v in rows if k == "...and the heap's own check"]
    check("the heap's own check finds no overlap and one list of holes, both times",
          (len(checks), all(c.endswith("; 0 overlaps") for c in checks)), (2, True))
    check("20000 holes are made",
          got.get("holes made, here and in the model"), "20000 and 20000")
    check("20000 blocks go where the full scan puts them",
          got.get("20000 blocks into 20000 holes: placed the same"), "20000 of 20000")
    took = re.fullmatch(r"([0-9.]+) ms", got.get("...taken by the heap in", ""))
    scan = re.fullmatch(r"([0-9.]+) ms",
                        got.get("...and by reading every hole, in the model", ""))
    heap_ms = float(took.group(1)) if took else 1e9
    scan_ms = float(scan.group(1)) if scan else 0.0
    print(f"       ({heap_ms:.1f} ms; the full scan's model {scan_ms:.1f} ms)")
    check("...in under 100 ms, and under a fifth of the full scan's time",
          (heap_ms < 100.0, heap_ms * 5 < scan_ms), (True, True))
    # A device's heap was in use past the guest's last block. Here it was two
    # hundred megabytes of zeros, and a guest that looks for the newline its
    # text does not end in ran off the arena.
    check("a read past the last block comes to every byte value, though not at once",
          (got.get("byte values past the last block"), got.get("...and past that one")),
          ("256, none at once", "256, none at once"))
    check("...and none of those bytes is ever handed out",
          (got.get("...of them in six megabytes handed out after it"),
           got.get("...or in the last block grown over them"),
           got.get("...with the arena used up, left behind")), ("0", "in place, 0", "0"))
    src = read_source("core/src/bridge/libc_bridge.mm")
    heap = src[src.index("uint32_t GuestHeap::allocLocked(uint32_t size) {"):
               src.index("void GuestMappings::init(")]
    check("no path of the heap reads the holes from end to end",
          ("auto pick = by_size_.lower_bound({need, 0u});" in heap,
           "free_.size(); ++i" in heap, "free_.begin() + i" in heap,
           "free_.find(block + old)" in heap),
          (True, False, False, True))


@tier("local")
def check_a_retired_session_gives_back_what_it_held() -> None:
    """What a session leaves behind for the one after it.

    A guest with a large image can crash after launch on the phone late in
    one process, and the phone's log says how: a session after several others
    stops at "boot: opening image" with nothing after. A large image has to be
    one run of address space; a phone leaves the process too little for a
    second of the guest's 4 GiB reservations, and the sessions before it may
    have taken the host heap from tens to hundreds of megabytes, on top of the
    images some of them left mapped at their stop. Smaller apps launched after
    it still opened. On a simulator the address space is effectively endless
    and none of this can fail, which is why each part is held here rather than
    by running an app:

    - the address space an image had is kept when it goes, and the next image
      goes back into it -- lengthened where it stands when it is too short
      and the run beside it is free (m32run --imageroom, --imageroom-hemmed);
    - the guest heap's books go when the session's code does, instead of with
      the bridge, which is for the life of the process (m32run --heapbooks);
    - every session held back at its stop is asked again, not only the last;
    - a launch that fails says why in the log and not only in the alert.
    """
    print("\nwhat a retired session gives back")
    small, big = PRIMARY_IMAGE, fixture_image("large_image")
    if not small.exists() or not big.exists():
        check("the two images the room is tried with are staged", False, True)
        return

    def run(*argv) -> dict:
        r = subprocess.run([str(M32RUN), *map(str, argv)],
                           capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
        if r.returncode != 0:
            raise SystemExit(f"m32run {argv[0]} failed:\n{out}")
        return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))

    page = os.sysconf("SC_PAGE_SIZE")

    def kept(path: Path) -> str:
        size = path.stat().st_size
        return f"{((size + page - 1) // page * page) >> 20} MB"

    room = run("--imageroom", small, big)
    # The first image of a process has nothing to go back into.
    check("the first image finds no room", room.get("small, first, in the room"), "no")
    check("...and leaves one the size of itself",
          room.get("kept once small is given back"), kept(small))
    # A room too short for the next image is lengthened where it stands when
    # the run beside it is free, which asks the address space only for the
    # difference: on the phone a larger image went into a fresh mapping
    # because the room before it was too short, and what the next guest needed
    # after it was then nowhere to be had.
    check("the run after the room is free", room.get("the run after the room is free"),
          "yes")
    check("a larger image grows the room where it stands",
          (room.get("big, after small, in the room"),
           room.get("big, after small, where small was")), ("yes", "yes"))
    check("...to the larger's size", room.get("kept while big is open"), kept(big))
    check("...which is kept when it goes",
          room.get("kept once big is given back"), kept(big))
    # And when the room cannot grow, it is given up before the larger image
    # is mapped -- so while that one is open nothing is kept at all, and its
    # own range is the room afterwards.
    hemmed = run("--imageroom-hemmed", small, big)
    check("a room hemmed in on both sides is given up for a larger image",
          hemmed.get("big, hemmed in, in the room"), "no")
    check("...before that one is mapped", hemmed.get("kept while big is open"), "0 MB")
    check("...whose own range is kept when it goes",
          hemmed.get("kept once big is given back"), kept(big))
    # The case the phone needed: the next image goes back where the last one
    # was, whatever has been allocated in between.
    check("the next image goes into it", room.get("small again, in the room"), "yes")
    check("...at the very address the last one had",
          room.get("small again, where big was"), "yes")
    check("...and a second one at the same time finds space of its own",
          room.get("a second while the room is held"), "no")
    check("...with the room still the larger's afterwards",
          room.get("kept once both are given back"), kept(big))
    check("the larger fits back into its own room",
          (room.get("big again, in the room"), room.get("big again, where it was")),
          ("yes", "yes"))

    books = run(small, "--heapbooks", "--classes", "0")
    check("the books are forgotten, every entry",
          (books.get("blocks handed out"), books.get("entries forgotten")),
          ("200000", "200000"))
    check("...and the host memory they took goes with them",
          books.get("at least 16 bytes given back an entry"), "yes")
    # A free that arrives afterwards finds nothing, and is counted and
    # ignored rather than acted on -- acting on it would put a block of an
    # arena the next app now owns on a free list.
    check("...a late free is a stray", books.get("late frees counted as stray"), "1")
    check("...and malloc_size knows nothing of it",
          books.get("size malloc_size answers afterwards"), "0")

    # Only once nothing can run: releaseGuestCode's own guards come first.
    src = read_source("core/src/bridge/objc_bridge.mm")
    rel = src[src.index("bool ObjCBridge::releaseGuestCode() {"):]
    rel = rel[:rel.index("\n}\n")]
    check("the books go only once nothing can run",
          "libc_.heap().forgetBlocks()" in rel
          and rel.index("if (depth_ != 0) {")
          < rel.index("return false;", rel.index("if (depth_ != 0) {"))
          < rel.index("libc_.heap().forgetBlocks()"), True)
    # And a session that will not let go says which call is keeping it: the
    # line that stood alone in the phone's log was "a guest call is still in
    # flight", and that was not enough to find GAIThread by.
    check("...and one that cannot says which call is still inside",
          "still in the guest: slice %u, entered %#x on %s" in rel, True)

    # GAIThread's -[NSRunLoop run], which kept a guest's image mapped:
    # turned by the bridge, answering what NSRunLoop answers, and stopped by
    # the session's end (m32run --runloops).
    loops = runloops_probe()
    check("an empty loop's runMode:beforeDate: answers NO, at once",
          (loops.get("an empty loop's runMode:beforeDate: answers"),
           loops.get("...at once")), ("NO", "yes"))
    check("...a handled source answers YES, past the end of a pass",
          (loops.get("a source handled answers"),
           loops.get("...when it is handled, past the first pass")), ("YES", "yes"))
    check("run with a source keeps turning while the session lives",
          loops.get("run, with a source, still turning after a second"), "yes")
    check("...and comes back promptly when the session stops it",
          (loops.get("...comes back when the session stops it"),
           loops.get("...within half a second")), ("yes", "yes"))
    check("...and a run asked for after the stop is not turned at all",
          loops.get("a run asked for after the stop comes back at once"), "yes")
    check("the main thread's own loop is left to NSRunLoop",
          loops.get("the main thread's run is left to NSRunLoop"), "yes")
    check("shutdown stops them before it waits for the hosted threads",
          src.index("    stopGuestRunLoops();\n")
          < src.index("    stopHostedThreads();\n", src.index("void ObjCBridge::shutdown() {")),
          True)
    rt = read_source("core/host/guest_runtime.mm")
    retire = rt[rt.index("void retireSession(Session* s) {"):]
    retire = retire[:retire.index("\n}\n")]
    # The slot this replaced kept the newest refusal and stopped asking about
    # the one before it, whose image then stayed mapped for good.
    check("every session held back at its stop is asked again",
          "std::vector<Session*> g_unreclaimed;" in rt
          and "g_unreclaimed.push_back(s);" in retire
          and "g_unreclaimed = s;" not in retire, True)
    check("...and one that lets go says so",
          "held back at its stop, has let go" in retire, True)
    # By the copy of its id, not through the launcher's entry, which is not
    # retained and can be gone by the time a held-back session lets go.
    check("...naming the app by its own copy of the id",
          "held->identifier.c_str()" in retire and "held->app" not in retire, True)
    check("a launch that cannot open its image says why in the log",
          "could not open %s's image" in rt, True)
    # A loading screen can arm the self-armed profile, whose count array is a
    # uint64_t per IR record -- 48 MB for six million -- and it used to stay
    # allocated into the next launch, freed only by the next app's first slice:
    # after its image had been mapped, not before.
    reclaim = rt[rt.index("bool reclaimSession(Session* s) {"):]
    reclaim = reclaim[:reclaim.index("\n}\n")]
    check("the profile's count array goes with the session it counts",
          "ios32::releaseProfileCounts(s->interpreter->codeCount());" in reclaim
          and reclaim.index("releaseGuestCode()")
          < reclaim.index("releaseProfileCounts"), True)
    # What an image needs is one run of address space, and no line said
    # whether there was one.
    check("the footprint line says how long a run of address space is left",
          "the longest run %llu MB" in rt, True)
    # And whose the rest is. A guest died inside libobjc with 777 MB left of
    # 7.6 GB, and all the log could say was which sessions had taken it.
    check("...and who holds the rest, by the tag on each mapping",
          'logf("ios32:   the address space is held by %s", addressOwners().c_str());'
          in rt, True)
    gm = read_source("core/src/guest_memory.cpp")
    im = read_source("core/src/image.cpp")
    # Three of the window's: its reservation, the blanking of what a session
    # left, and the fresh pages a range that shared another's gets back when
    # it is given up.
    check("...the guest's window and the image room under tags of their own",
          (gm.count("kGuestWindowTag, 0);"), im.count("kImageRoomTag, 0);"),
           'case VM_MEMORY_APPLICATION_SPECIFIC_1: return "guest window";' in rt,
           'case VM_MEMORY_APPLICATION_SPECIFIC_2: return "image room";' in rt),
          (3, 3, True, True))
    swift = read_source("ios32/LauncherModel.swift")
    # Through "%@": the reason quotes paths and an app's own strings, and a
    # "%" in either would otherwise be read as a conversion.
    check("...and so does every launch that fails",
          'NSLog("%@", "ios32: could not launch' in swift, True)


@tier("local")
def check_bridge_scope() -> None:
    """How much of the bridge a callback holds, and who is shut out while it does.

    The lock moved to the bridge's own boundary two sessions ago and guest
    threads got host threads of their own one session ago, and the second did
    not work: a guest wedged with five hosted threads blocked in enterBridge
    for thirty-six seconds while the main context made forty million bridge
    calls without returning from one callback. The reason was not the
    scheduler. `callGuest` took the section for the whole length of a callback,
    and the turn a callback takes on the way in was the same mutex -- so the
    main context held the bridge from the moment UIKit entered the guest until
    it returned, and a guest thread's every trap needed that same lock.

    So the turn stopped being the mutex. It is ownership published under
    guest_lock_ and waited for on a condition variable belonging to that same
    mutex -- not a second lock, which lendGuestTurn makes an ABBA with -- and
    the mutex itself is now dropped across guest interpretation and held
    everywhere else. What comes off the lock is guest code, which touches
    nothing but guest memory; the marshalling either side of a callback, and
    every shim under it, is as covered as it was.

    m32run --bridge is two host threads doing the two things the app does. A
    takes the turn exactly where trampolineCall takes it and enters guest code
    through callGuest, over and over; B adopts a guest context of its own --
    the same own_host_thread_ branch hostedThreadMain takes -- and interprets
    the app's own trap-dense mix on its own host thread. B is measured alone
    first, so what it keeps is measured against itself.

    Two shapes of callback, and they are the two shapes of the problem:

      * one that computes and never traps: a decoder's transform of hundreds
        of instructions and not one bridge call. This is the case the whole
        thing was started for -- a texture load held the guest most of a
        second without a single trap -- and with the section wide it holds
        the bridge for the whole computation while needing none of it.
      * one that polls: a middleware's critical section entered and left
        around an image decoder, a bridge call every twenty-odd instructions,
        which is what a loading screen is and what actually wedged.

    The falsification is IOS32_BRIDGE_WIDE=1: the same binary, the same probe,
    the old boundary put back. It is judged by content and the arms do not
    overlap -- the computing callback leaves a guest thread 0.0-0.3% of what it
    had alone with the section wide and 66-71% with it shrunk.

    The four share checks ask for IOS32_MUTEX_FAST=0, and that is not a
    workaround. A boundary can only be measured by a load that crosses it, and
    the polling callback's load is the middleware's critical section -- the
    guest's own pthread_mutex, 27.8% of that row's traps. An uncontended
    acquire is now answered without the bridge's section at all
    (ObjCBridge::fastGuestMutex), so under the default the polling row no
    longer takes the lock and no longer says anything about it: measured, the wide arm went from 9.7-13.1% of alone
    to 87.6-93.4%, which is the *losing* arm ceasing to lose. IOS32_MUTEX_FAST=0
    puts the locked load back so that the claim about leaveBridgeForGuestRun is
    still being tested by something. What the default arm is asked instead is
    the fact that replaced it, below.
    """
    print("\nthe bridge section")
    if not PRIMARY_IMAGE.exists():
        check("the section probe's app is staged", False, True)
        return
    # The image's own functions the two callbacks run, the overlay's.
    mix = mix_args()
    if mix is None:
        return

    def run(wide: bool, mutex_fast: bool = True) -> str:
        env = dict(os.environ)
        env["IOS32_BRIDGE_WIDE"] = "1" if wide else "0"
        env["IOS32_MUTEX_FAST"] = "1" if mutex_fast else "0"
        r = subprocess.run(
            [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", *mix, "--bridge"],
            capture_output=True, text=True, env=env,
        )
        if r.returncode != 0:
            raise SystemExit(f"m32run --bridge failed:\n{r.stdout}\n{r.stderr}")
        return re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    # As it ships, and with the guest's own mutex back on the bridge's lock.
    narrow, wide = run(False), run(True)
    locked_narrow, locked_wide = run(False, False), run(True, False)

    check("the boundary is read", "across bridge calls only" in narrow, True)
    check("...and the wide one is the arm that has to be asked for",
          "for the length of a callback" in wide, True)

    kept = re.compile(r"(a callback that [a-z ]+): the guest thread kept "
                      r"(\d+) of (\d+) calls, ([0-9.]+)% of alone")

    def share(out: str, which: str) -> float:
        for m in kept.finditer(out):
            if m.group(1).startswith(which):
                return float(m.group(4))
        return -1.0

    # The one the programme was started for: a callback with no bridge call in
    # it at all. Shrunk it costs a guest thread a third of its rate -- two
    # contexts on two cores of one machine -- and wide it costs it everything.
    # ---- said as a separation, because that is the claim
    #
    # These two rows are not about a rate. What is being tested is that
    # shrinking the section stops a callback starving a guest thread, and that
    # is a statement about the *difference* between the two arms. It had been
    # written as an absolute floor on one arm and an absolute ceiling on the
    # other, and an absolute floor on a shared machine is a claim about the
    # load as much as about the code: the bounds were moved once already for
    # exactly that reason, and the polling row went on failing about one run
    # in three.
    #
    # Measured on this machine with fifteen simulator launches running beside
    # it -- deliberately, because a bound that only holds on an idle machine is
    # the thing being replaced:
    #
    #                       quiet            under load
    #   computes  narrow    66-71%           49.7, 58.7
    #             wide      0.0-0.3%         2.6, 1.2
    #             ratio     200x+            19x, 49x
    #   polls     narrow    47-51%           19.9, 24.5, 20.0, 20.9, 20.6
    #             wide      5.7-10.5%        4.7, 5.4, 4.4, 3.8, 3.2
    #             ratio     4.5-9x           4.2-6.4x
    #
    # The absolute levels move by a factor of three with the load. The ratios
    # do not leave their range. So the ratio is what is asserted, with the
    # bound set below every measurement in either column, and a floor kept
    # underneath it so that a run in which *both* arms collapsed to nothing --
    # which would satisfy any ratio -- is still caught.
    ratio = lambda row: (share(locked_narrow, row) /
                         max(share(locked_wide, row), 0.01))
    check("a callback that only computes leaves the guest thread most of its rate",
          ratio("a callback that computes") >= 8.0, True)
    check("...and the narrow arm really ran", 
          share(locked_narrow, "a callback that computes") >= 20.0, True)
    # The shape that wedged. Lower on both arms because a polling callback
    # really does want the bridge, and the guest thread's own workload is the
    # trap-dense end too -- so this row is two contexts contending for the same
    # short lock rather than one of them holding it for nothing. Its ratio is
    # smaller than the computing row's for the same reason, and it is the
    # narrower of the two margins, so it is the one that decides the bound.
    check("a callback that polls leaves the guest thread a real share",
          ratio("a callback that polls") >= 2.5, True)
    check("...and with the section wide it does not",
          share(locked_wide, "a callback that polls") <= 20.0, True)

    # And what the default arm says instead, which is the whole of why the two
    # rows above have to ask for the old path.
    #
    # The polling callback is a middleware's critical section. With an
    # uncontended acquire answered off the bridge (fastGuestMutex) the row
    # stops being a contended load: the guest thread keeps 87.6-93.4% of its
    # rate even with the section wide, against 9.7-13.1% on the line above
    # with the same callback, the same probe and the same binary. That gap is
    # one flag apart and it is the measurement this whole change is for -- a
    # guest's screen transition, four million bridge calls inside one guest
    # call, all of them uncontended acquires. Bounded far from both clusters: nothing here is a
    # claim about a rate, only that a wide section stopped being able to starve
    # a neighbour whose traps are mutexes.
    # Said against the line above rather than against a number, for the reason
    # the two rows before it are: this is a comparison between two arms of the
    # same probe and the absolute level moves with the load. Quiet, the two are
    # 87.6-93.4% and 5.7-10.5%; loaded, 41-70% and 3.2-5.4%. The ratio is 8x to
    # 20x either way, and 4 is below every measurement of it.
    check("the guest's own mutex no longer queues behind the bridge",
          share(wide, "a callback that polls") /
          max(share(locked_wide, "a callback that polls"), 0.01) >= 4.0, True)

    # The other thing a callback in flight decides, and it is not a share of
    # anything: whether a *third* thread may run guest code of its own. Every
    # "may I" guard in the bridge asks a depth, and there are two depths --
    # the session's and the caller's. They agree for as long as the guest's
    # work happens on the thread that called in, and they come apart for good
    # the moment an app puts its main loop on a thread of its own: that is a
    # callGuest that does not return while the app is open, so the session's
    # count is never zero again from four seconds in.
    #
    # Both audio pumps were written against the session's count. Both stopped
    # running as that thread started, no finished AudioQueue buffer was ever
    # handed back, and every track in the app played the four buffers it had
    # primed and went silent -- with produced == consumed and no underrun,
    # because from the ring's side nothing had gone wrong at all.
    depths = re.search(r"the session was (\d+) calls deep and this thread (\d+)",
                       narrow)
    check("a callback in flight is visible to the whole session",
          bool(depths) and int(depths.group(1)) > 0, True)
    check("...and is not mistaken for one on the thread that asks",
          bool(depths) and int(depths.group(2)) == 0, True)

    # The --excl lesson one level up: two threads that were never in each
    # other's way prove nothing about who may be in the way, and a run where
    # nothing was ever contended would report these same shares about one
    # thread at a time.
    held = re.compile(r"(\d+) entries found the bridge held")
    check("...and the two really were in each other's way",
          all(int(m.group(1)) > 0 for m in held.finditer(narrow)), True)
    # Nothing may fail to return in either arm. A callback that stops somewhere
    # it did not stop before is the shape a torn handle table takes, and it
    # would otherwise read as the guest thread simply getting more time.
    stopped = re.compile(r"(\d+) did not return")
    check("no callback stopped short in either arm",
          {m.group(1) for m in stopped.finditer(narrow + wide)}, {"0"})


@tier("local")
def check_bridge_lock() -> None:
    """Four host threads through one bridge, and what stops them colliding.

    The turn mutex used to be held from the moment a host thread entered guest
    code until it left, which serialised two different things: interpreting the
    guest, and touching the bridge. Only the second needs it -- an Interpreter
    owns its CpuState and shares nothing but guest memory, and guest memory is
    what the guest's own pthreads were written to share. So the lock moved down
    to the bridge's own boundary (ObjCBridge::enterBridge), which is what will
    let guest threads interpret on host threads of their own.

    m32run --parallel is that arrangement, ahead of the threads that will use
    it. Two halves: four threads allocating out of the guest heap through the
    malloc shim, and four threads running the benchmark mix's own functions --
    real guest code, interpreted concurrently, trapping into the bridge one at
    a time.

    The allocator half is the falsifiable one. GuestHeap has no lock of its own
    -- a bump pointer and a std::map free list -- so it is exactly what the
    section is standing in front of. Each block is stamped with its owner's
    byte the moment it comes back, and the check is that every block still
    carries it: two blocks that overlap are caught by content, where an address
    comparison would miss a block handed out inside another one. With the one
    line in ObjCBridge::dispatch taken out this does not report a wrong number,
    it segfaults inside the free list in under a second.

    The collision count is asserted for the reason --excl's refused-store count
    is: four threads that never once found the bridge held are four threads
    that never overlapped, and every other number in the run would then be a
    number about one thread at a time. Only the second half's count is checked
    -- the first half's is reported and varies from tens to thousands with how
    the threads happen to convoy, and a threshold on it would be a flake.
    """
    print("\nbridge lock")
    mix = mix_args()
    if mix is None:
        return
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", *mix, "--parallel"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --parallel failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    m = re.search(r"(\d+) threads x (\d+) mallocs: (\d+) still held, (\d+) at "
                  r"an address already given away, (\d+) overwritten by another "
                  r"thread, (\d+) found the heap held", out)
    check("every concurrent malloc got a block of its own",
          m and (m.group(4), m.group(5)), ("0", "0"))
    # The falsifiability half. Four threads that never once found the heap held
    # are four threads that never overlapped, and the two zeroes above would
    # then be zeroes about one thread at a time.
    check("...and the four threads really were inside the allocator together",
          m and int(m.group(6)) > 0, True)

    # Every symbol on the allowlist, driven concurrently and compared against
    # what the same thread answered while it was alone. The list is read out of
    # the bridge by the probe, so an entry added to classifyImports is covered
    # here without anyone remembering to add it -- which is the property that
    # matters, because a symbol gets wrongly marked lock-free by being added.
    u = re.search(r"(\d+) threads x (\d+) x (\d+) unlocked symbols: (\d+) "
                  r"answers checked, (\d+) wrong, (\d+) vary by nature", out)
    check("every unlocked symbol answers the same under four threads as under one",
          u and u.group(5), "0")
    # A run that checked nothing would pass the line above. What it should have
    # checked is every deterministic entry, on every thread, every time: the
    # threads, times the iterations, times the symbols, less the ones each
    # thread found to vary by nature (gettimeofday reads a clock).
    threads, iters, syms, checked, _, varies = (
        (int(g) for g in u.groups()) if u else (0, 0, 0, -1, 0, 0))
    check("...and every entry of the allowlist was actually driven",
          checked, threads * iters * syms - iters * varies)

    runs = re.findall(r"(\w[\w-]*) \(([^)]*)\), (\d+) threads x (\d+) calls: "
                      r"(\d+) returned, (\d+) did not, (\d+) found the bridge "
                      r"held; (\d+) instructions in [\d.]+ ms, ([\d.]+) M instructions/s, "
                      r"([\d.]+)x", out)
    # Every call accounted for, and -- the assertion the rest lean on -- each
    # thread reaching what one thread reaches. Some of the mix's thirty entries
    # do not finish from a zeroed scratch and never have; what must not move is
    # how many. A torn handle table or a heap block handed out twice stops a run
    # somewhere it did not stop before, and hundreds of calls move at once.
    #
    # Not exactly, though, and that is a change: it used to be exact and it is
    # exact no longer, because what made it exact was the very serialisation
    # this probe exists to remove. The mix's entries are real app functions with
    # real guest globals behind them, and nothing in the probe locks those --
    # when every trap took the bridge lock, four threads at one trap per forty
    # instructions were serialised nearly all the time and could not race each
    # other; at one *locked* trap per thousand they genuinely run at once.
    #
    # Measured over twenty runs either side: with the allowlist off, twenty of
    # twenty were exact. With it on, eighteen of twenty were exact and the other
    # two moved by one call and by two, out of six and twelve thousand. So the
    # bound is one call in a thousand -- six times the largest drift seen, and
    # two orders of magnitude below anything a broken heap does.
    per_thread: dict = {}
    accounted, moved = [], []
    for what, _, width, calls, ok, bad, _, _, _, _ in runs:
        width, calls, ok, bad = int(width), int(calls), int(ok), int(bad)
        if ok + bad != width * calls:
            accounted.append((what, width))
        one = per_thread.setdefault(what, bad / width)
        if abs(bad - one * width) > width * calls / 1000:
            moved.append((what, width, bad, one * width))
    check("every guest call on every thread width is accounted for", accounted, [])
    check("four host threads reach the outcome one thread does", moved, [])
    check("...and they really did collide",
          runs and sum(int(r[6]) for r in runs) > 0, True)
    # Not an assertion, because it is a measurement of the machine as much as
    # of the change, and the machine this runs on is noisy. Printed because it
    # is the number the whole exercise is for: what parallel interpretation is
    # worth on guest code that traps, and on guest code that does not.
    for what, density, width, _, _, _, _, _, rate, speedup in runs:
        print(f"       {what:>12} x{width}  {density:>44}  "
              f"{rate:>6} M instructions/s  {speedup}x")


@tier("local")
def check_sliced_runs() -> None:
    """A run boundary has to be invisible to the guest.

    ObjCBridge::callGuest runs every callback in kGuestSlice pieces, so that a
    callback which never calls out -- an interpreted PNG decode is a second of
    them -- still reaches a point where the guest turn can be handed over.
    That only works if cutting a run changes nothing about it, and run() is not
    a nothing: it re-enters runInner, which re-arms the fault handler and
    clears the two flags the compiled-entry gate reads.

    m32run --slices runs each of the thirty real guest functions the
    benchmark mix is made of three ways -- whole, cut at every single
    instruction, whole again -- and compares the stop, the pc, the step count,
    all sixteen registers and a digest of the struct each was handed. The third
    run is what makes the second mean anything: these came off a real profile
    and some of them touch state outside the scratch, so a function whose two
    whole runs disagree is reported and skipped rather than blamed on the cut.
    """
    print("\nsliced runs")
    mix = mix_args()
    if mix is None:
        return
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", *mix, "--slices"],
        capture_output=True, text=True,
    )
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    check("cutting a run at every instruction changes nothing",
          (r.returncode, field(out, r"(cut at every instruction: identical)", str)),
          (0, "cut at every instruction: identical"))
    # The count, because "identical" over an empty set is also identical: a
    # probe that stopped finding functions to compare would go on passing.
    agreed = field(out, r"(\d+) repeatable functions", int)
    check("and it was compared over the whole mix", agreed >= 25, True)


@tier("local")
def check_cfnetwork() -> None:
    """The CFNetwork group, which answers no to what was never made, in full.

    Handed real objects -- a message, a host, a stream something made -- these
    are made, and check_survey_gaps reads what they answer. Handed the null a
    refused create leaves behind, which is what this drives them with, they
    refuse -- and a refusal has two ways of going wrong that nothing
    downstream reports. An
    import with no bridge kills the thread that called it, halfway through a
    download; and an answer of zero from either the stream status or a read is
    a caller settling down to poll something that will never change, which is
    the same hang arrived at politely. So the counts and those two numbers are
    what is pinned here.

    The percent-escaping shims come with them because they are the rest of the
    same import list and the only part of it with a right answer. Every string
    below is what percent-encoding defines, not what this happened to print:
    the sets are the ones the guest passes, and the last one is the rule that
    is easiest to get backwards -- no set at all means leave the escapes alone.
    """
    print("\ncfnetwork")
    image = fixture_image("cfnetwork")
    if not image.exists():
        check("the cfnetwork probe's app is staged", False, True)
        return
    r = subprocess.run(
        [str(M32RUN), str(image), "--classes", "0", "--cfnet"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --cfnet failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    check("every import in the group is imported and answered",
          re.search(r"(\d+) imports in the group, (.+), (.+)", out).groups(),
          ("29", "all imported", "all answered"))
    check("the request, the stream and the open all refuse",
          re.search(r"request (\S+), stream (\S+), open (\S+)", out).groups(),
          ("0", "0", "0"))
    # 7 is kCFStreamStatusError. 0 would be kCFStreamStatusNotOpen, which a
    # poller reads as "not started yet"; -1 from a read is an error, where 0
    # would be end of stream and a body the caller thinks it has all of.
    got = re.search(r"status (\d+), read (-?\d+), status code (\d+)", out).groups()
    check("the stream reports an error, not a stream yet to open", got[0], "7")
    check("a read of it fails rather than ending", got[1], "-1")
    check("no status code is invented", got[2], "0")
    check("the error a failed stream is asked for is a real one",
          field(out, r"error is \[(\S*)\]", str), "NSError")

    # The proxy questions, which are not refusals: a device with no proxy
    # configured answers a settings dictionary and, for a URL, a list of one
    # entry whose type is none. Null for the list is the question failing, and
    # an HTTP library that asks it before each request ends the request there.
    # Two holds at least on each: the caller's, since both are Copy functions,
    # and the handle table's.
    got = re.search(r"proxy settings: HTTP \[(.*?)\], HTTPS \[(.*?)\], "
                    r"automatic \[(.*?)\], (\d+) held", out)
    check("the system's proxy settings are a dictionary that says all three are off",
          got and got.groups()[:3], ("0", "0", "0"))
    check("...which the caller owns", bool(got) and int(got.group(4)) >= 2, True)
    got = re.search(r"proxies for a URL: (-?\d+), type \[(.*?)\], host \[(.*?)\], "
                    r"port \[(.*?)\], (\d+) held", out)
    check("the proxies for a URL are one entry, of type none, naming no host",
          got and got.groups()[:4], ("1", "kCFProxyTypeNone", "absent", "absent"))
    check("...which the caller owns", bool(got) and int(got.group(5)) >= 2, True)
    check("a script's proxies are still refused: it would have to be run",
          field(out, r"proxies for a script: (\S+)", str), "0")
    r0 = subprocess.run(
        [str(M32RUN), str(image), "--classes", "0", "--cfnet"],
        capture_output=True, text=True, env={**os.environ, "IOS32_PROXY_ANSWER": "0"},
    )
    out0 = re.sub(r"\033\[[0-9;]*m", "", r0.stdout + r0.stderr)
    check("IOS32_PROXY_ANSWER=0 answers null to both, as it was",
          (r0.returncode,
           "proxy settings: HTTP [no dictionary]" in out0,
           "proxies for a URL: -1," in out0),
          (0, True, True))

    esc = dict(re.findall(r"  (escape \w+|unescape \w+) \[(.*)\]", out))
    check("no set escapes only what is not a URL character",
          esc.get("escape none"), "a%20b&c=d?e/f")
    check("the form set escapes the separators a field would break on",
          esc.get("escape form"), "a%20b%26c%3Dd%3Fe%2Ff")
    check("characters to leave unescaped win over it",
          esc.get("escape kept"), "a b%26c%3Dd%3Fe%2Ff")
    check("an empty set unescapes everything", esc.get("unescape all"), "a b&c")
    check("a set names what stays escaped", esc.get("unescape amp"), "a b%26c")
    check("no set leaves them all escaped", esc.get("unescape null"), "a%20b%26c")
    check("NSStringEncoding converts to the CFStringEncoding the escapes take",
          field(out, r"NSUTF8StringEncoding is (\S+)", lambda v: int(v, 16)),
          0x08000100)


@tier("mac")
def check_a_stream_may_be_an_object_of_the_guests_own() -> None:
    """An object that answers as a stream is taken where a stream belongs.

    An HTTP library of the era hands its request's body over in a plain
    NSObject around an input stream. CoreFoundation sends NSInputStream's
    messages to whatever is no stream of its own; the bridge asked for
    CoreFoundation's type and answered null, and every POST of that library
    ended as "Unable to create read stream".

    m32run --ownstream sends such a body to a server on this machine."""
    print("\na stream that is an object of the guest's own")
    with tempfile.TemporaryDirectory() as tmp:
        image = asm_image(Path(tmp), "    .globl _nothing\n_nothing:\n    bx lr\n")
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--ownstream"], capture_output=True, text=True,
                           timeout=300)
    said = dict(re.findall(r"^  (\w.*?): (.*)$", r.stdout, re.M))
    check("an object that is no stream is refused", (r.returncode, said.get("an object that is no stream")), (0, "null"))
    # In the guest's memory, by its address, as +alloc of a guest's class gives
    # it: the first word there is the class as the host has it, and a token was
    # looked for by the guest's own class_t alone.
    check("one that answers as a stream is taken", said.get("one that answers as a stream"), "taken")
    check("...and so is one that has a handle", said.get("one the host made"), "taken")
    check("...its bytes go out, read through it", said.get("the server had the body"),
          "all of it, and it was counted: 40000")
    check("...and the answer comes back", said.get("its answer"), "done")


@tier("local")
def check_symbol_match() -> None:
    """Every bridge finds its shims by name, and the name match is no longer a
    string compare.

    An import is routed by asking each bridge, in turn, whether the symbol is
    one of the hundreds it lists -- and those questions are now answered from a
    length and an eight-byte prefix rather than from strlen and memcmp (see
    bridge_sym.h). A matcher that says no where the old one said yes does not
    fail loudly: the import falls off the end of every chain, the guest is told
    "no bridge for X", and the thread that called it dies.

    So the check is that symbols still resolve, chosen from all over the
    chains rather than from the front of them -- one whose answer the old code
    reached after a handful of comparisons, and ones it reached after a
    hundred -- and including a pair that shares both its length and its first
    eight bytes, which is the one case the prefix cannot separate and the
    memcmp behind it must.
    """
    print("\nbridge symbol matching")
    syms = ["_malloc", "_free", "_memcpy", "_strlen", "_strcmp", "_strncmp",
            # Same length, same first eight bytes: only the memcmp behind the
            # prefix tells these two apart, and an app may import twenty such
            # pairs.
            "_pthread_mutex_init", "_pthread_mutex_lock"]
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0",
         *sum(([f"--bench-import", f"{s}:64"] for s in syms), [])],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --bench-import failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    answered = set(re.findall(r"^  (\S+)\s+[0-9.]+ ns/call", out, re.M))
    check("every hot libc import still resolves",
          sorted(set(syms) - answered), [])
    check("no import answered by the wrong bridge",
          "unhandled" in out or "is not imported" in out, False)


@tier("local")
def check_a_tree_walk_is_answered_in_the_loop() -> None:
    """std::_Rb_tree_increment and _decrement are answered in the interpreter's loop.

    A guest built against libstdc++ carries std::map and std::set inlined,
    except for four functions: the two that rebalance and the two that step an
    iterator. Stepping is therefore an import, once per element of every walk
    of a map. A guest that finds its entries by walking a map from the
    beginning can make millions of them before its first frame, each a stop of
    the loop and a locked import that entered LibcBridge::call at the case
    libstdc++'s strings and streams begin in -- 142 exception names compared
    one after another, then the stream families -- on its way to a walk of
    twenty lines. Its first frame took over a minute.

    The four names are FastImports now (RbNext, RbPrev), answered by
    LibcBridge::rbStep, which is the walk the bridge's own arm makes; a link
    that is not mapped guest memory is declined and the bridge refuses it as
    before. And the entry table sends all six tree names to the case that
    spells them. **m32run --rbwalk** walks a tree of seven through an app's
    own imports; IOS32_ARITH_FAST=0 is the arm in which every step stops.
    """
    print("\na red-black tree walk through the loop")
    src = read_source("core/src/bridge/libc_bridge.mm")
    table_src = src[src.index("constexpr LibcEntry kLibcEntry[] = {"):]
    table_src = table_src[:table_src.index("\n};")]
    table = {n: int(v) for n, v in re.findall(r'\{"([^"]+)",\s*(\d+)\}', table_src)}
    body = src[src.index("bool LibcBridge::call("):]
    spelt: dict[str, int] = {}
    case = None
    for line in body.split("\n"):
        m = re.match(r"\s*case (\d+): \{", line)
        if m:
            case = int(m.group(1))
        for s in re.findall(r'sym == "(__ZSt\d+_Rb_tree_[A-Za-z0-9_]+)"', line):
            spelt.setdefault(s, case)
    check("the chain spells the six tree names in one case",
          (len(spelt), len(set(spelt.values()))), (6, 1))
    check("...and the entry table sends each of them to that case",
          sorted(n for n, at in spelt.items() if table.get(n) != at), [])
    arm = body[body.index("if (rb_next || rb_prev) {"):]
    arm = arm[:arm.index("if (rb_insert) {")]
    run = read_source("core/src/interpreter.cpp")
    fast = run[run.index("case FastImport::RbNext:"):]
    fast = fast[:fast.index("break;")]
    check("the bridge's arm and the loop make the same walk",
          ("if (!rbStep(memory, x, rb_next, &x, &t.bad_at)) return refuse();" in arm,
           "if (!LibcBridge::rbStep(memory_, cpu_.r[0], op == FastImport::RbNext, &to)) return false;"
           in fast), (True, True))
    osrc = read_source("core/src/bridge/objc_bridge.mm")
    check("both spellings of each step are classified for the loop",
          [n for n in spelt if "crement" in n and f'{{"{n}", FastImport::Rb' not in osrc], [])
    image = fixture_image("rb_tree_imports")
    if not M32RUN.exists() or not image.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a walk of a red-black tree through the loop"

    def lines(env_changes: dict[str, str]) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_ARITH_FAST", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--rbwalk"],
                           capture_output=True, text=True, env=env, timeout=300)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        got = [m for m in re.findall(r"^  (\S.{0,43}?)\s\s+(\S.*)$", out[out.find(title):], re.M)]
        return [f"{a}: {b}" for a, b in got]

    up, down = "2 3 4 5 6 7 end", "7 6 5 4 3 2 1"
    check("the walk is in order both ways, by both spellings, and never leaves the loop",
          lines({}),
          [f"increment from the smallest: {up}, 0 stops",
           f"...of a const iterator: {up}, 0 stops",
           f"decrement from the end: {down}, 0 stops",
           f"...of a const iterator: {down}, 0 stops",
           "increment through a link to nowhere: 1 stops, refused by the bridge"])
    check("with IOS32_ARITH_FAST=0 the order is the same and every step stops",
          lines({"IOS32_ARITH_FAST": "0"}),
          [f"increment from the smallest: {up}, 7 stops",
           f"...of a const iterator: {up}, 7 stops",
           f"decrement from the end: {down}, 7 stops",
           f"...of a const iterator: {down}, 7 stops",
           "increment through a link to nowhere: 1 stops, refused by the bridge"])


@tier("local")
def check_sjlj_fast() -> None:
    """The exception chain, over the two doors the same two words are done by.

    The interpreter answers _Unwind_SjLj_Register and _Unwind_SjLj_Unregister
    inside its own loop now, without stopping. That is worth doing because the
    pair is not one trap among many: an always-on heartbeat over
    an il2cpp guest's 48-second launch counted 29,246,341 traps in five seconds
    over eleven symbols, and the pair is 50% each of them -- il2cpp emits it
    around every C# method with a try block. Measured on this Mac, the pair
    costs 16 ns through the loop and 44 ns when it stops for the bridge to
    answer it, so what was removed is the stop and the re-entry rather than any
    of the work.

    What could go wrong is not the price. The chain is what every guest @try
    and every C++ throw unwinds through, and two places that push onto it are
    two places that can disagree about where its head is -- which this project
    has already shipped once, in the other direction: a chain shared between
    threads sent Google Analytics' raise out of its own frames and into the
    main thread's.

    So m32run --sjlj drives the pair through both doors over the app's own
    import traps, reads the chain back out of guest memory and out of
    LibcBridge between every step, and finishes by raising a real exception
    over a chain the loop built. IOS32_SJLJ_FAST picks the route -- unset for
    the loop, "bridge" for the bridge's unlocked arm, "0" for the whole symbol
    chain with the section taken -- and **every line but the two trap counts
    has to be identical in all three**. That is the assertion: three prices,
    one answer.
    """
    print("\nSjLj chain, both doors")
    runs, counted = {}, {}
    for name, mode in (("loop", None), ("bridge", "bridge"), ("chain", "0")):
        env = dict(os.environ)
        if mode is None:
            env.pop("IOS32_SJLJ_FAST", None)
        else:
            env["IOS32_SJLJ_FAST"] = mode
        # The histogram as well, because "the instrument still sees them" is
        # half of what has to stay true: the counting used to live in
        # ObjCBridge::dispatch, and a trap the loop answers never goes there.
        env["IOS32_SYMHIST"] = "8"
        r = subprocess.run(
            [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--sjlj"],
            capture_output=True, text=True, env=env,
        )
        if r.returncode != 0:
            raise SystemExit(f"m32run --sjlj failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
        runs[name] = [ln.rstrip() for ln in out.splitlines()
                      if ln.startswith("  ")]
        counted[name] = dict(
            (sym, int(n)) for n, sym in
            re.findall(r"ios32:\s+(\d+)\s+[\d.]+%\s+cum\s+[\d.]+%\s+(\S+)", out))

    # The frames the probe pushes, innermost first, read back through
    # LibcBridge's own head. Spelled out rather than matched loosely: a chain
    # in the wrong order is the failure, and a regex that only counted five
    # addresses would pass on it.
    want = "0xb2001400 0xb2001300 0xb2001200 0xb2001100 0xb2001000"
    def line(name: str, prefix: str) -> str:
        for ln in runs[name]:
            if ln.strip().startswith(prefix):
                return ln.strip()[len(prefix):].strip()
        raise SystemExit(f"--sjlj said nothing about {prefix!r}")

    for name in runs:
        check(f"{name}: the loop's chain is the bridge's chain",
              [line(name, "pushed through the loop, innermost first"),
               line(name, "pushed through the bridge"),
               line(name, "pushed through both doors alternately")],
              [want, want, want])
        check(f"{name}: a pop through the other door empties it",
              [line(name, "popped through the bridge, head back to"),
               line(name, "popped through the loop, head back to"),
               line(name, "everything popped, head back to"),
               line(name, "head at the end")],
              ["0", "0", "0", "0"])
        # A frame is a guest address the caller chose, and both doors bound it
        # the same way. The first draft of the probe used 0x7fff0000 for
        # "unmapped" and both doors took it, because that address is 768 MB
        # inside the guest's own malloc heap -- so the four are null, two
        # misalignments, and an address in the hole above the heap.
        check(f"{name}: neither door takes a frame that is not one",
              line(name, "four refusals each way leave the head"),
              "where it was")
        # _URC_END_OF_STACK. The frames carry no personality routine, so the
        # search asks nothing and walks to the end, which is the answer a real
        # unwinder gives when nothing catches.
        check(f"{name}: a real raise walks the chain the loop built",
              line(name, "a raise over that chain answered"), "yes 5")
        check(f"{name}: ...and a failed search leaves it alone",
              line(name, "...and left the chain"), want)
        # And that the walk reached the *outermost* frame rather than stopping
        # at the head: only that frame's link is poisoned, and the refusal
        # names the frame it was reached from.
        check(f"{name}: the walk crosses every frame on the chain",
              line(name, "a poisoned outermost link is caught at"),
              "guest unwind frame 0xb2001000 links to 0x7fff0001, "
              "which is not a frame")

    # ...and that the three really are three routes. Same answers above, and
    # here the difference: with the loop answering, the pair never reaches
    # ObjCBridge::dispatch except on the cadence below.
    check("the loop answers the pair without stopping",
          line("loop", "the pair through the loop stopped"), "0 times")
    for name, mode in (("bridge", "bridge"), ("chain", "0")):
        check(f"IOS32_SJLJ_FAST={mode} sends every one to the bridge",
              line(name, "the pair through the loop stopped"), "2 times")
    # And the list is two symbols and not a policy: _malloc is on the bridge's
    # *unlocked* list, which is a weaker claim than the loop's, and it still
    # stops.
    check("a trap that is not on the loop's list still stops",
          [line(n, "_malloc through the loop stopped") for n in runs],
          ["1 times"] * 3)
    # memcpy and memset are answered in the loop too: copies and fills in
    # guest memory and nothing else. A guest may load its atlases through
    # millions of small memcpys. Exactly the bytes asked for, and a range that
    # runs off the map still stops so LibcBridge can refuse it.
    check("memcpy and memset are answered in the loop, exactly",
          (line("loop", "memcpy through the loop answers its dest"),
           line("loop", "...copies the 40 bytes"),
           line("loop", "...and not the 41st"),
           line("loop", "memset through the loop fills its 8 bytes"),
           line("loop", "the two through the loop stopped")),
          ("1", "1", "1", "1", "0 times"))
    check("...and one that runs off the map still goes to the bridge",
          line("loop", "...and one that runs off the map stopped"), "1 times")
    # And the reads: strlen leads the heartbeats' trap counts in fifteen apps.
    # A null string is still LibcBridge's to read as empty.
    check("strlen and strcmp are answered in the loop with libc's answers",
          (line("loop", "strlen through the loop"),
           line("loop", "strcmp alpha/alphb through the loop"),
           line("loop", "...and a null string stopped")),
          ("5", "-1", "1 times"))

    # The cadence the loop owes the bridge. A trap answered in the loop never
    # reaches dispatch, and the pump that gives the other guest threads their
    # turns is paced in traps -- so the loop stops of its own accord every
    # kFastTrapRun-th one and hands its count over. For a Unity guest the pair
    # is 100% of every trap taken, so without this the pump would run fifty
    # times less often through exactly the phase that needs it.
    # The number is the header's, which the library's loop is held to as well
    # (rust/crates/ios32-interpreter/src/imports.rs, FAST_TRAP_RUN).
    src = read_source("core/include/ios32/cpu.h")
    abi = read_source("core/include/ios32/rust/interpreter.h")
    run_len = (int(re.search(r"IOS32_FAST_TRAP_RUN = (\d+),", abi).group(1))
               if "constexpr uint32_t kFastTrapRun = IOS32_FAST_TRAP_RUN;" in src else 0)
    bridge_h = read_source("core/include/ios32/objc_bridge.h")
    check("the loop's own stop is the pump's cadence",
          run_len,
          int(re.search(r"constexpr uint64_t kDispatchPump = (\d+);",
                        bridge_h).group(1)))
    check("...and it is taken exactly that often",
          line("loop", f"{3 * (run_len + 1) - 1} traps through the loop stopped"),
          f"3 (one per {run_len + 1})")

    # And the instrument counts the trap where the guest took it, not where the
    # bridge found it cheap. IOS32_SYMHIST and the stall watch's heartbeat read
    # one array; the heartbeat is what named this pair on the device, where no
    # environment variable can be set, and a counter that moved with the answer
    # would have made the hottest trap in the process invisible the moment it
    # got cheap. Compared across the three routes rather than against a number,
    # which is the actual claim: the instrument may not depend on who answered.
    check("the histogram counts a trap the loop answered",
          [counted[n] for n in ("bridge", "chain")],
          [counted["loop"], counted["loop"]])
    check("...and it is the pair it counted, with the memory calls beside it",
          sorted(counted["loop"]),
          ["__Unwind_SjLj_Register", "__Unwind_SjLj_Unregister", "_malloc",
           "_memcpy", "_memset", "_strcmp", "_strlen"])


@tier("local")
def check_cxx_pointer_catch() -> None:
    """Which catch takes a thrown pointer, and where a table says its types are.

    There is no guest C++ runtime: __cxa_throw is this side's, and so is the
    personality routine a guest imports, which reads the frame's exception
    table and decides each catch against the guest's own type_infos. Two things
    in that were written for the tables first met and no others.

    The first is the type table's encoding. Position-independent code stores
    each entry as the distance from the entry to a pointer to the type_info
    (indirect|pcrel|sdata4, 0x9b); a program built without it -- which is how
    gcc 4.0 and 4.2 built an application unless told otherwise -- stores the
    type_info's address outright (0x00), bound by a relocation. Every entry was
    read as relative to itself, so an absolute one named the sum of two
    addresses, which is mapped nowhere, and the catch came out as a type this
    side could not name. It stayed hidden because `catch (...)` is a stored
    zero under either encoding and an exception has to reach a *typed* catch
    for the entry to be read at all.

    The second is the conversion table for pointers. Two different pointer
    type_infos were answered "cannot decide", which stops the run -- and a
    J2ME port, whose Java-to-C++ layer throws every exception as a pointer to
    the most derived class and catches it as a pointer to Throwable, throws one
    on a first launch just to find that nothing has been saved yet.

    So m32run --ehcatch writes the type_infos and the tables into guest memory
    and throws through the real __cxa_throw at a frame holding the typed catch,
    with a `catch (...)` in the frame outside it. "caught" is the inner frame,
    with how far the handler's pointer is from the one thrown; "passed" is the
    outer one, which is the language saying no; and anything else is this side
    declining to answer, which only the last case may be.
    """
    print("\nC++ catch of a thrown pointer")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--ehcatch"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"m32run --ehcatch failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    lines = [ln.strip() for ln in out.splitlines() if ln.startswith("  ")]

    def line(prefix: str) -> str:
        for ln in lines:
            if ln.startswith(prefix):
                return ln[len(prefix):].strip()
        raise SystemExit(f"--ehcatch said nothing about {prefix!r}")

    # The same catch of the same throw through both encodings. Filter 1 and
    # landing pad 4 are what the table says, read back out of the frame the
    # way its landing pad would read them.
    caught = "caught +0, filter 1 pad 4"
    passed = "passed, filter 1 pad 4"
    check("an absolute type entry and an indirect pc-relative one name the same type",
          [line("B* by A*, absolute entry (0x00)"),
           line("B* by A*, indirect pc-relative entry (0x9b)")],
          [caught, caught])
    check("a pointer is caught as itself and as a pointer to its base",
          [line("B* by B*, absolute entry"), line("B* by A*, absolute entry (0x00)")],
          [caught, caught])
    # The handler is given the base's address, not the object's: a base that
    # is not first is eight bytes further on, and a handler handed the object
    # would read the wrong subobject through every member.
    check("...and the handler gets the base subobject's address",
          line("C* by A*, a base eight bytes in"), "caught +8, filter 1 pad 4")
    check("a pointer to a base is not caught as a pointer to derived, nor as an unrelated one",
          [line("A* by B*"), line("B* by U*")], [passed, passed])
    check("a handler may add const and may not drop it",
          [line("B* by const A*"), line("const A* by A*")], [caught, passed])
    check("void* takes any object pointer", line("B* by void*"), caught)
    # Below the first level there is no conversion to base at all, and const
    # may be added only where every level above it is const: `A**` as
    # `const A**` would let a const object be written through.
    check("below the first level only qualifiers convert, and only under const",
          [line("B** by A**"), line("A** by const A* const*"),
           line("A** by const A**")],
          [passed, caught, passed])
    # A null pointer stays null however far in the base is.
    check("a null pointer is caught as a null pointer",
          line("a null C* by A*"), caught)
    # An encoding nothing here reads is said to be one, with the table and the
    # byte, rather than read as some other encoding and answered wrongly.
    refusal = line("an entry relative to the data segment (0x30)")
    check("an encoding this side does not read is refused by name",
          bool(re.fullmatch(r"refused: guest exception table at 0x[0-9a-f]+ encodes "
                            r"its catch types as 0x30, which nothing here reads",
                            refusal)), True)
    # The type_infos libstdc++ owns -- `char*`, `const char*`, `void*`, `int`
    # -- are records this side builds, and a guest that has no pointer
    # type_info of its own does not import the vtable they would point at.
    # They carried a zero vptr then, which is no kind: a `char*` thrown at a
    # `catch (void*)` was "cannot decide", and so was any class thrown past a
    # frame that catches a `const char*`. They carry a stand-in vtable per kind
    # now and are answered by the rules above.
    check("a char* this side's record names is caught by void* and by const char*",
          [line("the runtime's char* by its void*"),
           line("the runtime's char* by const char*")], [caught, caught])
    check("...and a const char* is not caught by char*",
          line("the runtime's const char* by char*"), passed)
    check("a class passes a catch of const char*, and an int one of a class or a pointer",
          [line("a class B by the runtime's const char*"),
           line("the runtime's int by a class A"),
           line("the runtime's int by its char*")], [passed, passed, passed])
    # By value, so the handler is given where the int is kept and the distance
    # the probe prints means nothing; that the inner frame has it is the
    # answer.
    check("...and an int is caught as an int",
          line("the runtime's int by int").startswith("caught "), True)
    # An exception specification, `throw(A, B)`: a negative filter, whose list
    # of types is matched as catch clauses are. Every one of these was refused
    # as "an exception specification and nothing here implements one", and a
    # C library whose at(key) is declared throw(std::out_of_range) could not
    # report a missing key to the caller that catches exactly that.
    check("a throw its frame's exception specification lists goes on to the catch outside",
          [line("a B through throw(B)"), line("a B through throw(A), its base"),
           line("a B through throw(U, A)"), line("a B* through throw(void*)")],
          ["passed"] * 4)
    unexpected = re.compile(
        r"refused: guest threw a 1B through frame 0x[0-9a-f]+ \(slice \d+\), whose "
        r"exception specification \(table 0x[0-9a-f]+, filter -1\) (.+); a device "
        r"calls std::unexpected there, which ends the program")

    def broke(what: str) -> str:
        m = unexpected.fullmatch(line(what))
        return m.group(1) if m else line(what)

    check("one it does not list is where a device calls std::unexpected, and throw() lists nothing",
          [broke("a B through throw(U)"), broke("a B through throw()")],
          ["does not list it", "is throw()"])
    check("an Objective-C exception passes any list that is not empty",
          [line("an @throw through throw(U)"),
           line("an @throw through throw()").startswith(
               "refused: guest threw an Objective-C object through frame ")],
          ["passed", True])
    # And +[NSException raise:format:], which this side answers by hand: it
    # reaches the guest's @catch as any framework raise does, with its reason.
    # It was reported as a failed send instead, and a game that looked for its
    # picture as a JPEG in @try and as a PNG in @catch never drew a PNG.
    check("a guest's raise:format: lands in its own @catch",
          line("raise:format: by @catch (...)"),
          'caught, reason "a raise the guest catches"')
    # And a selector a host object has no method for, which a device raises as
    # NSInvalidArgumentException out of -doesNotRecognizeSelector:. A game
    # engine of 2010 sent one, untested, inside its render thread's @try, and
    # its @catch -- which marks the thread stopped -- never ran: the send ended
    # the guest call instead. With no frame to take it, it is refused as it
    # always was.
    unrecognized = ('caught NSInvalidArgumentException, reason "-[NSObject '
                    'ios32ProbeNoSuchSelector]: unrecognized selector sent to instance '
                    '<handle>"')
    check("an unknown selector to a host object lands in the guest's @catch, as a device raises it",
          line("an unknown selector by @catch (...)"), unrecognized)
    check("...and with no frame to take it, it is refused as it always was",
          line("an unknown selector with no frame"),
          "refused: unknown selector -[NSObject ios32ProbeNoSuchSelector]")
    check("...and -doesNotRecognizeSelector: sent by the guest raises the same",
          line("-doesNotRecognizeSelector: by @catch (...)"), unrecognized)
    # An Objective-C exception at a C++ `catch (...)`, which the C++ runtime
    # calls foreign and has an answer for at each of its entry points. It was
    # refused at __cxa_begin_catch -- "which this side does not carry across"
    # -- and a game whose texture loader wraps a raising Objective-C call in
    # try { } catch (...) { } stopped half way through laying out its first
    # view.
    none_handled = "refused: guest rethrew with no exception being handled"
    check("a C++ catch (...) takes a guest's @throw",
          line("an @throw by catch (...)"), "caught")
    check("...__cxa_begin_catch records it and answers null, and it has no C++ type",
          [line("...__cxa_get_exception_ptr"), line("...__cxa_begin_catch"),
           line("...__cxa_current_exception_type"),
           line("...std::current_exception holds")],
          ["0", "0", "0", "nothing"])
    check("...__cxa_end_catch is the end of it",
          [line("...__cxa_end_catch"), line("...and then a rethrow")],
          ["0", none_handled])
    check("__cxa_rethrow sends the same exception on to the next catch (...)",
          [line("rethrown from the inner catch (...)"),
           line("...which catches and leaves it"),
           line("...after which nothing is handled")],
          ["the outer one has it, object and all", "0, 0", none_handled])
    check("inside another handler it is refused, as the runtime ends the program there",
          [line("inside another handler"),
           line("...whose own exception is still handled")],
          ["refused: guest caught an Objective-C exception in a C++ catch inside "
           "another handler, which the C++ runtime ends the program for", "yes"])
    check("every frame the probe pushed is off the chain again",
          line("head at the end"), "where it was")


@tier("local")
def check_dynamic_cast_down_and_across() -> None:
    """Which subobject __dynamic_cast answers with, and by which of its two rules.

    There is no guest libstdc++, so the call the compiler emits for a
    dynamic_cast is answered here. It was answered by one rule: the subobject
    of the wanted type, if the whole object has exactly one that public bases
    alone lead to. That is the rule for a cast across an object. A cast down
    one asks something else -- whether the pointer given is a public base of an
    object of the wanted type -- and does not ask how that object sits in the
    whole one.

    The difference is a class that keeps an interface as a private base and is
    handed about as a pointer to the root the interface also derives from,
    virtually. A J2ME port's sound player is that class: it is passed as an
    Object, cast to its volume control and called through the result with no
    test, and where the cast was null the first sound was a read through the
    null page.

    m32run --dyncast writes the type_infos, the vtables and the objects and
    asks through the bridge's own entry. Each answer is the distance from the
    start of the whole object, or null. The old rule's answers, from a run of
    this probe before the change, are in the comments where they differ.
    """
    print("\ndynamic_cast down an object and across it")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--dyncast"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"m32run --dyncast failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    answers: dict[str, list[str]] = {}
    group = ""
    for ln in out.splitlines():
        m = re.fullmatch(r"  (\S.*?)  +(\S.*)", ln)
        if not m:
            continue
        label, value = m.group(1), m.group(2)
        # A line that begins "..." is the cast above it asked another way.
        if not label.startswith("..."):
            group = label
            answers[group] = []
        answers.setdefault(group, []).append(value)

    def said(label: str) -> list[str]:
        if label not in answers:
            raise SystemExit(f"--dyncast said nothing about {label!r}")
        return answers[label]

    # struct D : virtual O; class P : public virtual O, D. The O is a public
    # base of the D, so the cast is the D -- which is first in the object. The
    # old rule said null: there is no public way from P to D. With the hint
    # that O is no public base of D the downcast is not tried, as on a device,
    # and the cross-cast rule refuses the private base.
    check("a root casts down to an interface kept as a private base",
          said("private base, from its root"), ["+0", "null"])
    # The same without the virtual base: class F : public X, B, and B : A. The
    # old rule said null to the first two. An offset hint that does not lead
    # from the pointer to the B says the pointer is not that B's.
    check("...and so does the base of a private base that is derived",
          said("private derived, from base"), ["+4", "+4", "null"])
    # Two Bs in one object and a pointer to the A inside the second. The old
    # rule said null, for there being two; the cast is to the one that holds
    # the pointer, with the hint or by looking.
    check("of two objects of the wanted type, the one holding the pointer",
          said("one of two, the one held"), ["+4", "+4"])
    check("...and the whole object, from a base it has twice",
          said("whole, from a repeated base"), ["+0"])
    # What a private base does stop. The old rule said +0 to the second: it
    # found the whole object, which is the type wanted, and never asked how the
    # pointer it was given came to be in it.
    check("a private base is not cast to from beside it, nor from it to the whole",
          [said("cross-cast to private base"), said("downcast from private base")],
          [["null"], ["null"]])
    # And what was right before and is the same now.
    check("public casts down are the object, with the hint and without",
          [said("public downcast"), said("public downcast, base moved")],
          [["+0"], ["+0", "+0"]])
    check("a public cast across lands on the other base",
          said("public cross-cast"), ["+4"])
    check("a cast across to a type the object has twice is null",
          said("cross-cast to one of two"), ["null"])
    # One virtual base under two objects of the wanted type is a base of both;
    # under the whole object, or under one side, it is a base of one.
    check("a virtual base shared by two is ambiguous, and past them is not",
          said("ambiguous downcast"), ["null", "+0", "+4"])


@tier("local")
def check_generated_bridges() -> None:
    """The generated C bridges, over one case of each thing they have to decide.

    None of these is hand-written, so what is under test is the marshalling
    rather than any function: a CGFloat, which is four bytes in the guest and
    eight here; a CFIndex, which is four and eight for a completely different
    reason and cannot be told from a `long long` by any host type; a double,
    which is eight in both; an opaque token; a buffer the guest owns; an
    out-parameter; an answer of nothing; and an argument list long enough to
    run off the four registers and onto the stack.

    Every expected value is arithmetic or a published string. The seventeen-
    argument one is the UUID that those bytes spell, and the two that would
    otherwise look alike are the CGFloat pair -- 0.75 read back as anything
    but 0.75 means the width was decided by the host type, which cannot say.
    """
    print("\ngenerated bridges")
    # The guest callee of the callbacks, the image's own paeth, is the overlay's mix's.
    mix = mix_args()
    if mix is None:
        return
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", *mix, "--gen"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --gen failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    check("the table is sorted and names each symbol once",
          field(out, r"\d+ entries, self test (\S+)", str), "clean")
    check("the table is not empty", field(out, r"(\d+) entries") > 500, True)
    # Spaces, not \s: the run separating a label from its answer must not be
    # allowed to swallow the newline and pair a label with the next line's.
    got = dict(re.findall(r"^  (\S.*?)  +(\S.*)$", out, re.M))
    want = {
        "handle is a handle": "yes",
        "CFStringGetLength alpha": "5",
        'CFStringGetCString': '1 "alpha" guard intact',
        "two appends and no return": '"betagamma"',
        "CFStringGetDoubleValue 2.5": "2.500",
        "CGFloat there and back": "0.7500",
        "an int32_t out-parameter": "2 guard intact",
        "seventeen arguments": "01234567-89AB-CDEF-0123-456789ABCDEF",
        "one argument on the stack": '"delta"',
        "CFTypeRef is a token": "yes",
        # A null-callbacks array of string handles, joined by CoreFoundation:
        # the call reads the array as strings, so it is handed them.
        "a plain array joined by CF": '"alpha-betagamma"',
        "...and left holding the words": "yes",
        # A null input buffer with a length is refused rather than read at
        # address zero, which ended the launcher in a guest's own
        # -applicationWillTerminate:; a null output buffer still asks its length.
        "null bytes with a length refused": "0 then 2",
        "a null buffer written into asks": "11",
        # Nine guest words in, five of them past the registers, and the answer
        # back through an address rather than a register. Standardising a
        # negative-sized rect moves the origin, so a reader that took the four
        # fields in the wrong order would answer four different numbers rather
        # than none.
        "CGRect by value both ways": "0 0 15 15",
        "CGRect standardised": "6 4 4 6",
        # A struct the guest owns and this host reads where it lies, which is
        # only sound because both sides put its nine fields at the same
        # offsets. AudioConverterNew is the one that says so: given an
        # AudioStreamBasicDescription whose fields landed anywhere else it
        # answers an error rather than a converter, so "converter made" is the
        # layout claim checked by something that would notice.
        "a struct read where it lies": "converter made",
        # And the second answer, through a four-byte slot the guest passed
        # rather than in r0. The converter is not a CoreFoundation object --
        # it is not even a readable address on this host -- which is what the
        # handle table had to learn not to send `retain` to.
        "token through an out-parameter": "handle",
        # The same slot omitted, which is how a caller says it does not want
        # that answer. Handing the callee the guest's null page instead would
        # have it write there and report success.
        "a null slot stays null": "one stream, guards intact",
        # A shape nobody wrote down: CGAffineTransformComponents is six
        # CGFloats the generator read off both declarations and emitted a
        # reader for. Scaling by 2 and 3 and moving by 10 and 20 decomposes to
        # exactly that, and a shape read in the wrong order would still answer
        # six numbers.
        "a shape the generator derived": "2 3 0 0 10 20",
        # Eight bytes on both sides, which LP64 says is sixteen and Apple's
        # ARM64 does not. Fifty-seven of libm's `l` half were refused for it.
        "a long double is eight bytes": "5.0000",
        # A pointee the two sides lay out differently, which the callee is
        # handed a copy of. A vImage_Buffer is a pointer and three counts --
        # sixteen bytes in the guest, thirty-two here -- so four rows turned
        # upside down is the data pointer, the height and the rowBytes each
        # read from the guest's own offset; and behind a pointer to const the
        # guest's struct is not written back.
        "a struct copied in":
            "0: 7 8 5 6 3 4 1 2 guard intact, guest's copy as it was",
        # Sixteen bytes that start four from the end of what the guest has
        # mapped cannot be read with the fault handler disarmed, so the call
        # is not made.
        "a struct off the mapped end": "refused",
        # A CFIndex is four bytes there and eight here. Each of the three has
        # a guard straight after it, where the rest of an eight-byte write
        # would have gone.
        "three CFIndex out-parameters": "0 3 2 guards intact",
        "a null out-parameter is null": "3, the others untouched",
        # A CFRange written back as two four-byte words.
        "a struct copied back": "1: 6 5 guard intact",
        # Read and written through the same word: the room there is going in,
        # what was produced coming out. A capacity that did not arrive as 32
        # is a buffer error rather than ten bytes.
        "a length in and out": '0: 10 from 11 "aaaaaaaaaa" guards intact',
        # Four bins because the argument after the pointer says four, and the
        # fifth word is the guard.
        "a run as long as its count": "0: 1 2 0 1 guard intact",
        # Eight CGFloats, singles there and doubles here. Read as they lie
        # they are not a transfer function and no colour space comes back.
        "CGFloat fields widened": "colour space, error 0 guard intact",
        # A callback the callee is finished with when it returns: the callee is
        # handed a thunk, and the thunk enters the guest. The guest's function
        # is one of the image's own, which answers whichever of its three
        # arguments the other two agree against -- so each answer says which
        # register one of them arrived in: a long (negative, so the widening
        # shows), an int, and the context, which is the guest's own word.
        "a callback's three arguments": "-5 -9 15",
        # fma's trap as the callback, called (x, 3.0, 0.5) with x = 2: six
        # words, two of them on the guest's stack, and a double back in r0
        # and r1.
        "six words and a double back": "6.5000",
        # 2.0 in front of a long. Its upper word is 0x40000000 and has to be
        # the second word the guest's function sees.
        "a double is two words": "0x40000000 0",
        # The three ways a thunk can be reached with no call of its own behind
        # it. None may enter the guest: a thread that made no call has no
        # guest to enter, and neither has a callback kept past its call.
        "not entered from elsewhere": "thread 0, kept 0, context 0",
        # Null is passed on where the SDK allows it (the callee answers 2 for
        # "none") and the call is not made where it does not, nor for a word
        # that is not code.
        "a null callback": "nullable 2, never null 0, unmapped 0",
        # A block's function is called with the literal first.
        "a block is called with itself": "1234 itself, not a block 0",
        # `bool *stop`: a cell of the guest's, written through by one callback
        # and left alone by the other, in an enumeration of ten.
        "a flag to stop with": "1 then 10",
        # CMBufferQueueCallForEachBuffer out of the table, with CFEqual's trap
        # as the guest's function: (buffer, refcon). Equal at the second of
        # two buffers, and never equal to the queue itself.
        "a queue walked by a guest call": "1 then 0",
        # CGImageMetadataEnumerateTagsUsingBlock over three tags, with a guest
        # block that says go on and one that says stop.
        "tags walked by a guest block": "3 then 1",
        # A vector by value. The guest passes sixteen bytes in four core
        # registers and reads the answer out of the same four: the square
        # roots of 1, 4, 9 and 16.
        "a vector in r0-r3 and back": "1 2 3 4",
        # Two vectors, the second whole on the stack: 8, 18, 32 and 50 over
        # 2, 3, 4 and 5. Swapped, they would be fractions.
        "a second vector on the stack": "4 6 8 10",
        "a vector of integers": "4 9 64 5",
        # vsincosf answers the cosines and writes the sines through its
        # pointer, which is the fifth word: sixteen bytes of the guest's that
        # held something else, and a guard after them.
        "a vector through a pointer": "cos 1 sin 0 0 0 0 guard intact",
        # A word ahead of the vector puts it in r1, r2, r3 and a word of
        # stack, and the integer after it in the next -- 100 and 200 are added
        # to the first two elements so each says where it was found.
        "a vector split across r3": "101 202 3 4",
        # A union by value: GLKit's matrix is sixty-four bytes of floats on
        # both sides. Loaded after a token (three words in registers, thirteen
        # on the stack) and answered into the caller's buffer, whose address
        # is what the call returns.
        "a matrix by value both ways": "1 6 13 16 to the buffer guard intact",
        "three floats in r1-r3": "2 3 4",
        # A float takes r1, so the axis starts in r2: half a turn about z.
        "a float and then a struct": "-1.000 -1.000 1.000",
        # Thirty-six bytes answered and not forty.
        "nine floats answered": "-1.000 -1.000 1.000 guard intact",
        # The buffer's address in r0, nine floats after it, and the identity
        # as a quaternion back.
        "a struct in, a struct out": "0 0 0 1",
        # Twice the arc cosine of the fourth word: nought for w = 1, pi for
        # w = 0 with the one in the first word instead.
        "the fourth word of a struct": "0.0000 3.1416",
        "a struct read by Foundation": '"{1, 2, 3}"',
        # A run of the same union behind a pointer is the guest's own bytes.
        "a run of unions where they lie": "-1 -2 3, -4 -5 6 guard intact",
        # The general case, on a struct of the probe's own: a short (whose
        # word's upper half is not its), a long and a CGFloat widened, a guest
        # address and a token, between two integers that say the struct took
        # exactly five words.
        "a struct of five kinds": '7: -2 -5 1.5 "alpha" 5 chars: 9',
        "a field that is not a token": "refused",
        "...and written back": "-2 -5 2.25 the same handle guard intact",
        # Six bytes arrive as two words and are answered as six bytes.
        "six bytes are two words in": "7: 100 1 2 3: 9",
        "...and six bytes out": "100 3 guard intact",
    }
    check("every generated case was reached", [k for k in want if k not in got], [])
    check("every generated case marshalled",
          {k: got[k] for k in want if k in got and got[k] != want[k]}, {})
    check("the calls went through the generated table",
          field(out, r"generated calls made\s+(\d+)") >= len(want), True)
    # A constructor handed the guest's bytes and a deallocator for them cannot
    # be generated: the guest's null deallocator -- and its kCFAllocatorNull,
    # which it reads as null -- is the host's default, and the object's last
    # release frees a guest address with the host's malloc, which aborts. The
    # probe makes each over guest bytes with a null deallocator and lets go of
    # them as a session's end does; the process is gone before these lines if
    # one was freed.
    check("no constructor that takes guest bytes and a deallocator is generated",
          got.get("no-copy constructors generated"), "none")
    check("a read stream over guest bytes reads them, and its end frees nothing of the guest's",
          (got.get("a stream over guest bytes"), got.get("...and all let go")),
          ("read 12", "the guest's bytes its own"))
    check("...nor does a Pascal string's", got.get("a Pascal string over them"), "hello")
    # A mutable string's buffer is also grown by its allocator: within the
    # capacity the edit is in the guest's buffer, past it the string moves to
    # a block of the host's and the guest's is left as it was, and a buffer
    # given later is edited in place again.
    check("a mutable string over a guest buffer edits it in place and grows off it",
          got.get("an external string edits"),
          "in place, grows off the buffer, takes a new buffer, starts from none")


@tier("local")
def check_allocator_constants() -> None:
    """CoreFoundation's allocator constants are told apart, and kCFAllocatorNull is the host's.

    A guest that imports kCFAllocatorNull read it out of a zeroed word, as it
    reads kCFAllocatorDefault, so what it handed a bridge was the default
    allocator: the one whose deallocation is free(). No bridge could tell, and
    the one that asked -- CMBlockBufferCreateWithMemoryBlock, which uses the
    guest's memory where it lies only for kCFAllocatorNull -- compared against
    a value that never arrived.

    m32run --allocators reads each constant as the bind writes it and hands
    the null one back through the traps a guest calls through: as a
    deallocator, where the bytes stay the guest's, and as the allocator, where
    a device makes nothing. With IOS32_ALLOCATOR_CONSTANTS=0 the words are the
    zeroes they were and the block buffer copies again.
    """
    print("\nCoreFoundation's allocator constants")

    def said(env=None, image=PRIMARY_IMAGE) -> dict:
        r = subprocess.run([str(M32RUN), str(image), "--classes", "0", "--allocators"],
                           capture_output=True, text=True,
                           env={**os.environ, **(env or {})})
        if r.returncode != 0:
            raise SystemExit(f"m32run --allocators failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return dict(re.findall(r"^  (\S.*?)  +(\S.*)$", out, re.M))

    got = said()
    handle = "a handle for the host's own"
    check("the default allocator is null and every other is not",
          [got.get(name) for name in ("kCFAllocatorDefault", "kCFAllocatorSystemDefault",
                                      "kCFAllocatorMalloc", "kCFAllocatorMallocZone",
                                      "kCFAllocatorNull", "kCFAllocatorUseContext")],
          ["null", handle, handle, handle, handle, "the number 0x3ab"])
    check("a bridge can ask whether a word is the null allocator",
          got.get("the null allocator is told apart"), "yes")
    # Asked of a staged image that imports the null one and others, where it
    # is staged: every one bound, the null one among them, in the image's
    # order.
    importer = fixture_image("imports_allocator_null")
    if importer.exists():
        bound, _, names = said(image=importer).get("this image's, bound to those words", "").partition(": ")
        check("the bind leaves each one a staged image imports holding its word, the null one among them",
              (bound.split(" of ")[0] == bound.split(" of ")[-1], "Null" in names.split()),
              (True, True))
        off_bound = said({"IOS32_ALLOCATOR_CONSTANTS": "0"}, importer).get(
            "this image's, bound to those words", "")
        check("...and with the switch each is the zeroed word it was",
              off_bound.partition(": ")[0].split(" of ")[0] == off_bound.partition(": ")[0].split(" of ")[-1],
              True)
    # As a deallocator.
    check("a no-copy data made with it holds the guest's bytes and frees none",
          got.get("a data over lent bytes"), "holds them in place, and its end frees nothing")
    check("a block buffer uses the guest's memory where it lies, for it and no other",
          (got.get("a block buffer, block allocator null"), got.get("...and the default one"),
           got.get("...and its block after both")),
          ("the guest's memory where it lies", "a copy of it", "intact"))
    # As the allocator: a device makes nothing. -12700 is CoreMedia's
    # kCMBlockBufferStructureAllocationFailedErr, the host's own answer.
    check("a hand-written creation with it makes nothing, and with the default still does",
          (got.get("an array made with it"), got.get("a data over lent bytes made with it"),
           got.get("memory asked of it")),
          ("nothing, one with the default", "nothing", "none, a block of the default"))
    check("a generated creation with it makes nothing and clears its slots",
          (got.get("a generated creation with it"), got.get("a generated pair with it")),
          ("nothing", "both ends null"))
    check("a creation that answers a status answers the framework's own for it",
          (got.get("a block buffer made with it"), got.get("a generated status with it")),
          ("-12700, the slot null", "-12700, the slot null"))
    check("a generated bridge hands an allocator on as the host's object",
          got.get("a generated creation with malloc's"), "made with the host's")

    off = said({"IOS32_ALLOCATOR_CONSTANTS": "0"})
    check("IOS32_ALLOCATOR_CONSTANTS=0 reads the three that were bound as null and answers no other",
          [off.get(name) for name in ("kCFAllocatorDefault", "kCFAllocatorSystemDefault",
                                      "kCFAllocatorMalloc", "kCFAllocatorMallocZone",
                                      "kCFAllocatorNull", "kCFAllocatorUseContext")],
          ["null", "null", "not answered", "not answered", "null", "not answered"])
    check("...so the null allocator is the default one again, and the block buffer copies",
          (off.get("the null allocator is told apart"), off.get("a block buffer, block allocator null"),
           off.get("a data over lent bytes")),
          ("no", "a copy of it", "holds them in place, and its end frees nothing"))

    bind = read_source("core/src/bridge/objc_bridge.mm")
    loop = bind[bind.index("int ObjCBridge::bindDataSymbols(const Import* asked) {"):]
    check("the bind writes the word where the guest's import sites point, ahead of inspection",
          ("const bool cf_allocator = allocatorConstant(imp.symbol, &allocator_word);" in loop,
           "if (cf_allocator) memory_.write<uint32_t>(addr, allocator_word);" in loop,
           loop.index("allocatorConstant(imp.symbol") < loop.index("named = byInspection(imp.symbol);")),
          (True, True, True))
    check("IOS32_ALLOCATOR_CONSTANTS=0 is read once and is in the notes",
          (bind.count('getenv("IOS32_ALLOCATOR_CONSTANTS")'),
           "`IOS32_ALLOCATOR_CONSTANTS=0`" in (ROOT / "docs" / "debugging.md").read_text()),
          (1, True))
    # The generated side decides by the SDK's own types, so nothing in the
    # table has to change: the first CFAllocatorRef is who makes the object.
    marshal = (ROOT / "core/include/ios32/generated_marshal.h").read_text()
    check("the generated bridges ask it of the first allocator the SDK declares",
          ("bool madeWithNullAllocator(const Arguments<Ps...>& args" in marshal,
           marshal.count("detail::madeWithNullAllocator(args, std::index_sequence_for<Ps...>{})")),
          (True, 3))


@tier("anywhere")
def check_census_claims() -> None:
    """The census can still read the two answers that are not written as names.

    tools/census.py is the work queue, and its one failure mode that costs
    anything is claiming a symbol nobody answers -- so it reads the bridges
    rather than being told what they hold. Two of the spellings it has to read
    are not `sym == "_name"` chains, and both of them broke silently once:

      * A prefix stripped and the tail handed to a small predicate.
        objc_bridge answers the nine pthread mutex and rwlock operations that
        way. When that block was lifted out of dispatch's chain for speed the
        `== "rdlock"` the census looked for became `op_is("rdlock")`, and all
        three rwlock entry points a guest imports came back onto the queue as
        work somebody had already done.

      * A data symbol claimed by the *shape* of its name. bindDataSymbols sizes
        and zeroes every `_kAB...Property`, because the address book itself is
        refused and a property number handed to a refused ABRecordCopyValue is
        a number nothing reads. Twenty-four constants across four apps sat on
        the queue with nothing saying they had been decided.

    Both directions are checked. The real tree has to still be readable -- that
    is the regression that happened -- and a made-up block that spells the same
    thing without meaning it has to claim nothing, because over-claiming is the
    expensive mistake: it takes a real gap off the list and says nothing.
    """
    print("\nthe census reads the bridges")
    sys.path.insert(0, str(ROOT / "tools"))
    import census  # noqa: E402

    sources = census.bridge_sources()
    spelled = census.names_spelled_as_prefix_and_suffix(sources)
    check("the rwlock operations a guest imports are read as answered",
          sorted({"_pthread_rwlock_rdlock", "_pthread_rwlock_wrlock",
                  "_pthread_rwlock_unlock"} - spelled), [])

    # A block of the same shape and no relation to anything, so that what is
    # being tested is the reading and not the tree.
    sample = """
        const char* const tail =
            sym.compare(0, 6, "_taco_") == 0 ? sym.c_str() + 6 : nullptr;
        auto op_is = [&](const char* what) {
            return tail && strcmp(tail, what) == 0;
        };
        if (op_is("pastor") || op_is("carnitas")) { return true; }
    """
    check("a tail tested through a predicate is read as a claim on its arguments",
          sorted(census.names_spelled_as_prefix_and_suffix({"x": sample})),
          ["_taco_carnitas", "_taco_pastor"])
    check("...and a predicate that tests something else claims nothing",
          sorted(census.names_spelled_as_prefix_and_suffix(
              {"x": sample.replace("return tail && strcmp(tail, what) == 0;",
                                   "return strcmp(other, what) == 0;")})), [])
    check("...and a prefix compared but never stripped claims nothing",
          sorted(census.names_spelled_as_prefix_and_suffix(
              {"x": sample.replace("sym.c_str() + 6", "nullptr")})), [])

    shaped = census.data_symbols_claimed_by_pattern(sources)
    check("bindDataSymbols' one claim by shape is read out of it",
          shaped, [("_kAB", "Property")])

    def claimed(s: str) -> bool:
        return any(s.startswith(p) and c in s[len(p):] for p, c in shaped)

    check("a property identifier is answered by that shape",
          claimed("_kABPersonPhoneProperty"), True)
    # The labels are the other half of the AddressBook constants and nothing
    # binds them, so a reader that took the whole `_kAB` family would hide a
    # real gap the day an app imports one.
    check("...and a label constant, which nothing binds, is not",
          claimed("_kABPersonPhoneMobileLabel"), False)

    shape = ('int ObjCBridge::bindDataSymbols(const Import* asked) {\n'
             '  bool taco = imp.symbol.compare(0, 6, "_taco_") == 0 &&\n'
             '              imp.symbol.find("Salsa") != std::string::npos;\n'
             '  if (taco) size = 4;\n'
             '}\n')
    check("a shape whose boolean sizes the bind is a claim",
          census.data_symbols_claimed_by_pattern({"x": shape}),
          [("_taco_", "Salsa")])
    check("...and one whose boolean sizes nothing is not",
          census.data_symbols_claimed_by_pattern(
              {"x": shape.replace("if (taco) size = 4;", "if (taco) noted = true;")}),
          [])


@tier("local")
def check_a_seed_store_missing_an_entity_is_migrated() -> None:
    """A seed store an old Core Data wrote, without a later model's entity, is migrated.

    A guest ships a store with its main model's tables and merges a second
    model's entities in; switching the hash comparison off also switched off
    the migration it asked for, and Core Data answered 134020 "Can't find table
    for entity" for the first of them. m32run --coredata makes both kinds of
    old store with this host's Core Data and opens them through
    seedStoreOptions.
    """
    print("\na seed store missing an entity is migrated")
    out = run_m32run("--coredata")
    check("a store whose hashes only drifted opens, saves and keeps its row",
          field(out, r"a seed store whose hashes drifted: ([a-z ,()0-9-]+)", str),
          "opened, saves, 1 seed row(s)")
    check("...and one without a later entity is migrated: it opens, the entity saves, the row is kept",
          field(out, r"a seed store without a later model's entity: ([a-z ,()0-9'-]+)", str),
          "opened, the new entity saves, 1 seed row(s)")


@tier("local")
def check_a_wide_cstring_reaches_the_guest_whole() -> None:
    """-cStringUsingEncoding: in UTF-16 or UTF-32 hands the guest every unit.

    The method is declared `const char*` for every encoding, and the copy the
    guest is handed was made as a C string's is, up to the first zero byte --
    which in UTF-16 is the second byte of any ASCII letter. A guest that turns
    each name of its scene into 16-bit units this way and hashes them looked
    every object up under the hash of one letter, found none, and drew through
    the null it had instead.

    m32run --widecstring sends the message as the guest does in each encoding
    and reads the units at the address in r0 up to the first that is all
    zero. -getCString:maxLength:encoding: fills the guest's own buffer, which
    needs no copy, and is asked for the same characters.
    """
    print("\na wide C string reaches the guest whole")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--widecstring", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**os.environ, "IOS32_TRACE": "0"})
    if r.returncode != 0:
        raise SystemExit(f"m32run --widecstring failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("a C string of sixteen or thirty-two bits a character"):]
    got = dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))
    narrow = ("in UTF-8", "in ASCII")
    check("a string of single bytes is the string, as it was",
          {k: got.get(k) for k in narrow}, {k: '"some_text"' for k in narrow})
    wide = ("in NSUnicodeStringEncoding", "in UTF-16, little end first",
            "in UTF-16, big end first", "in UTF-32", "in UTF-32, little end first",
            "in UTF-32, big end first")
    check("in an encoding of two or four bytes a character every unit is there",
          {k: got.get(k) for k in wide}, {k: '"some_text"' for k in wide})
    check("an empty string is the ending unit alone",
          got.get("an empty string in UTF-16"), '""')
    check("asked again, the same copy is handed out",
          (got.get("asked again"), got.get("...at the same address")), ('"some_text"', "yes"))
    check("-getCString:maxLength:encoding: writes the units into the guest's buffer",
          (got.get("written into the guest's buffer"), got.get("...in UTF-32")),
          ('"some_text"', '"some_text"'))


@tier("local")
def check_an_empty_policies_array_is_no_policies() -> None:
    """SecTrustCreateWithCertificates with an empty policies array makes its
    trust, and a refused Security call that answers a status answers
    errSecParam.

    The era's Security took an empty array of policies; today's answers -50
    and writes no trust. A game player verifies its licence that way: no trust
    came back, the word left in its local went to SecTrustCopyPublicKey as a
    trust and what that answered to SecKeyRawVerify as a key. Both were
    refused, and a refusal answered zero -- which for SecKeyRawVerify is "the
    signature verified". The licence was a good one, so the wrong path gave
    the device's answer by chance.

    **m32run --protos** makes the call through the generated bridge with a
    certificate of its own, on the host's Security, which answers as the
    phone's does.
    """
    print("\nan empty policies array is no policies")
    out = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--protos", "--classes", "0"],
                         capture_output=True, text=True, timeout=300).stdout
    got = {}
    for line in out.splitlines():
        m = re.match(r"\s+(.+?)\s{2,}(-?\d+)$", line)
        if m:
            got[m.group(1).strip()] = m.group(2)

    def says(*labels):
        return [got.get(label) for label in labels]

    check("an empty array of policies makes a trust, as the era's Security made one",
          says("a trust made with an empty policies array (0)",
               "...a trust is written for it (1)"), ["0", "1"])
    check("...a real one: its certificate's key comes out of it",
          says("...whose certificate's key comes out (1)",
               "...of the certificate's size (128)"), ["1", "128"])
    check("a refused Security call that answers a status answers errSecParam",
          says("a refused SecTrustGetTrustResult (-50)",
               "...a refused SecTrustSetPolicies (-50)"), ["-50", "-50"])
    check("...a Boolean one false, and a call of another framework zero as before",
          says("...a refused Boolean stays false (0)",
               "...and one that is not Security's zero (0)"), ["0", "0"])
    marshal = read_source("core/include/ios32/generated_marshal.h")
    fn = marshal[marshal.index("bool emptyPolicies(const void* p) {"):]
    fn = fn[:fn.index("\n    }\n")]
    check("only the second argument of that one call, and only an array with nothing in it",
          ('if (taken_ != 2 || !symbol_ || strcmp(symbol_, "_SecTrustCreateWithCertificates") != 0)'
           in fn,
           "CFArrayGetCount(static_cast<CFArrayRef>(p)) != 0)" in fn),
          (True, True))
    ans = marshal[marshal.index("uint32_t refusedAnswer() const {"):]
    ans = ans[:ans.index("\n    }\n")]
    check("the status by the return type and the family's name, in both kinds of call",
          ("if constexpr (std::is_same<Ret, int>::value) {" in ans,
           'strncmp(symbol_, "_Sec", 4) == 0' in ans,
           marshal.count("f.ret(f.template refusedAnswer<Ret>());")),
          (True, True, 2))


# Where IOS32_GUEST_MEMORY_SKEW puts the window's base in the second run: the
# low half of a base a simulator on another kernel was seen to give, page
# for page.
_A_SKEWED_BASE = 0x46928000


@tier("local")
def check_a_pointer_into_the_window_comes_back_as_the_guests_word() -> None:
    """A word of the guest's that went out as base + word comes back as the word.

    A `^v` argument goes to the callee as an address in the guest's window,
    the window's base plus the word, so that the callee can read through it;
    +[NSValue valueWithPointer:] keeps exactly that. Where such a pointer
    came back to the guest it was cut to its low 32 bits -- -pointerValue,
    -getValue:, a struct's pointer field, an invocation's argument read back,
    a `void **` filled, a pointer answered through NSInvocation -- which is
    the word only where the base's low half is zero. A Mac's 4 GiB mmap has
    always started on a 4 GiB boundary; a simulator on another kernel put it
    at 0x346928000, and a game that keeps its sounds in a dictionary by
    +valueWithPointer: read every source's name 0x46928000 too far on and
    played nothing ("returned a native pointer the guest cannot read").

    Every one of those roads now asks the window (GuestMemory::holds) and
    hands the guest the address's distance from the base; a host pointer
    outside the window still comes back as its low half. **m32run
    --pointervalue** sends each as the guest does, once with the window
    where the Mac puts it and once with IOS32_GUEST_MEMORY_SKEW moving its
    base off the boundary, where the low half is no longer the word.
    """
    print("\na pointer into the window comes back as the guest's word")
    src = read_source("core/src/bridge/objc_bridge.mm")
    header = read_source("core/include/ios32/guest_memory.h")
    memory = read_source("core/src/guest_memory.cpp")
    narrow = src[src.index("uint32_t narrowPointer(const GuestMemory& m, uint64_t v) {"):]
    narrow = narrow[:narrow.index("\n}\n")]
    check("one rule: an address the window holds is its distance from the base, anything else its low half",
          ("    return m.holds(p) ? m.guestAddressOf(p) : static_cast<uint32_t>(v);" in narrow,
           "return win_.base && at >= from && at - from < kAddressSpace;" in header,
           "return static_cast<uint32_t>(static_cast<const uint8_t*>(p) - win_.base);" in header),
          (True, True, True))
    to_guest = src[src.index("void nativeStructToGuest(const GuestMemory& memory, const std::vector<Field>& fields,"):]
    to_guest = to_guest[:to_guest.index("\n}\n")]
    pointee = src[src.index("uint32_t narrowPointee(ObjCBridge& b, const ArgType& t, uint64_t v) {"):]
    pointee = pointee[:pointee.index("\n}\n")]
    ret = src[src.index("    } else if (ret.is_pointer &&\n"):]
    ret = ret[:ret.index("    } else if (ret.is_pointer) {")]
    invret = src[src.index("    } else if (*ret_enc == '*') {"):]
    invret = invret[:invret.index("} else if (ret_size >= 8 && (*ret_enc == 'q'")]
    getarg = src[src.index("                    } else if (t.is_pointer &&\n                               existingHandleFor("):]
    getarg = getarg[:getarg.index("memory_.write<uint32_t>(gptr, word);")]
    tramp = src[src.index("            // Except a pointer that still lies inside the guest window"):]
    tramp = tramp[:tramp.index("if (a.is_float) {")]
    check("...asked by a struct's pointer fields, a `void **`, a return on both paths, an invocation "
          "read back and a callback's argument",
          ("            const uint32_t g = narrowPointer(memory, v);" in to_guest,
           "    if (t.pointee == &ffi_type_pointer) return narrowPointer(b.memory(), v);" in pointee,
           "cpu.r[0] = memory_.guestAddressOf(reinterpret_cast<const void*>(ret_storage));" in ret,
           "cpu.r[0] = memory_.guestAddressOf(*reinterpret_cast<void**>(buf.data()));" in invret,
           "word = memory_.holds(p) ? guestWordFor(p) : narrowPointer(memory_, cell);" in getarg,
           "if (b->memory().holds(p)) {\n                words.push_back(b->guestWordFor(p));" in tramp,
           len(re.findall(r"\bnativeStructToGuest\((?:memory_|b->memory\(\)|g_bridge->memory\(\)), ", src)),
           src.count("nativeStructToGuest(")),
          (True, True, True, True, True, True, 9, 10))
    check("the skew is read once, rounded to pages and refused at 4 GiB, and given back with the window",
          (memory.count('getenv("IOS32_GUEST_MEMORY_SKEW")'),
           "n >= GuestMemory::kAddressSpace" in memory,
           "    return (asked + page - 1) / page * page;" in memory,
           "    win_.base = static_cast<uint8_t*>(p) + skew;" in memory,
           "    munmap(win_.base - skew_, kAddressSpace + skew_);" in memory),
          (1, True, True, True, True))
    check("the notes say how to ask for it and why",
          ("`IOS32_GUEST_MEMORY_SKEW=N`" in (ROOT / "docs/debugging.md").read_text(),
           "**A window's base is not on a boundary.**" in (ROOT / "docs/architecture.md").read_text()),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return

    def run(**env: str) -> tuple[subprocess.CompletedProcess, dict[str, tuple[str, str]], dict[str, str]]:
        base = {k: v for k, v in os.environ.items() if k != "IOS32_GUEST_MEMORY_SKEW"}
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--pointervalue"],
                           capture_output=True, text=True, timeout=300, env={**base, **env})
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        out = out[out.find("a pointer of the guest's that comes back to it"):]
        said = {label: (want, was)
                for label, want, was in re.findall(r"^  (\S.*?) \((\d)\)\s+(\d)$", out, re.M)}
        hexes = dict(re.findall(r"^  (\S.*?)\s{2,}(0x[0-9a-f]+|0)$", out, re.M))
        return r, said, hexes

    labels = ["+valueWithPointer: answers a value",
              "...which this side holds as base + the word",
              "-pointerValue: the guest's word",
              "-getValue: writes the word",
              "...and nothing past its four bytes",
              "two values of one pointer are equal",
              "...and one of another pointer is not",
              "a host pointer's -pointerValue: its low half, as before",
              "...and its -getValue:",
              "a struct's pointer field: the word",
              "...the int after it",
              "...and nothing past its eight bytes",
              "an invocation's pointer argument is base + the word here",
              "...and the word when the guest reads it",
              "a `void **` filled in the window: the word",
              "...and nothing past the slot's four bytes",
              "...and through NSInvocation",
              "a pointer answered through NSInvocation: the word",
              "a `void **` filled outside it: the low half, as before",
              "...and answered through NSInvocation"]
    for name, env in (("where the Mac puts it", {}),
                      ("off a 4 GiB boundary", {"IOS32_GUEST_MEMORY_SKEW": hex(_A_SKEWED_BASE)})):
        r, said, hexes = run(**env)
        if r.returncode != 0:
            raise SystemExit(f"m32run --pointervalue failed:\n{r.stdout}\n{r.stderr}")
        check(f"with the window's base {name}: every road back hands the guest its word",
              [label for label in labels if label not in said or said[label][0] != said[label][1]], [])
        if env:
            check("...a base whose low half is not zero, by the skew asked for",
                  (int(hexes.get("the window's base, its low half", "0"), 16) != 0,
                   hexes.get("...the skew it was given")),
                  (True, hex(_A_SKEWED_BASE)))
        else:
            check("...and no skew where none was asked for", hexes.get("...the skew it was given"), "0")
    r, _, hexes = run(IOS32_GUEST_MEMORY_SKEW="0x100000000")
    check("a skew of 4 GiB or more is said and not taken",
          (r.returncode, "IOS32_GUEST_MEMORY_SKEW=0x100000000 is not a count of bytes below 4 GiB" in r.stderr,
           hexes.get("...the skew it was given")),
          (0, True, "0"))
