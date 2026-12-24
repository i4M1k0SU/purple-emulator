"""What m32run's probes report about libc and its neighbours: strings, streams, the survey's gaps, XML, SQLite, libm."""

from __future__ import annotations

from pathlib import Path
import ctypes
import os
import re
import struct
import subprocess
import sys
import tempfile

from tests.harness import (M32RUN, M32RUN_JIT, PRIMARY_IMAGE, ROOT, _s3e_code_macho, check, field,
                           m32run_jit_is_stale, read_source)
from tests.harness import tier  # noqa: E402


@tier("local")
def check_handles_read_as_their_class() -> None:
    """A guest that loads from a handle finds the object's class there.

    A handle was a token and a fault to load from. JSONKit compares
    `object->isa` against classes it has cached, and an old compiler sends a
    category's class-method super to the isa of the class it extends: a guest
    read UINavigationBar's from its own +alloc and died touching 0xe0000030.
    """
    print("\nthe word at a handle")
    out = re.sub(r"\033\[[0-9;]*m", "", subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--isawords"],
        capture_output=True, text=True).stdout)
    check("an instance's word is its class's handle",
          "an instance's word is its class's handle: yes" in out, True)
    check("...a class's is its metaclass's",
          "a class's word is its metaclass's handle: yes" in out, True)
    check("...and a handle that read as no class is named when asked for again",
          "a handle asked for again is named if it read as no class: yes" in out, True)
    check("...the root metaclass's is its own",
          "the root metaclass's word is itself: yes" in out, True)
    check("...and a tagged number's and a tagged string's are not the same",
          "a tagged number and a tagged string read as two classes: yes" in out, True)
    check("...and the bridge still does not take a handle for guest memory",
          "a handle is still not guest memory: yes" in out, True)
    # A handle can come back whose object is a handle's number, and
    # object_getClass on it ends the launcher.
    check("...a live handle handed back as an object is itself",
          "a live handle given back is itself: yes" in out, True)
    check("...and a small opaque token is still filed as one",
          "a small token still has a handle: yes" in out, True)
    # A button action can arrive with the UIButton where its encoding says a
    # block, and Block_copy of that takes the launcher down.
    check("...and a non-block where a block was declared goes as its handle",
          "a non-block where a block was declared is its handle: yes" in out, True)
    # An activity may be begun with a nil reason, which iOS 7 took.
    check("an activity begun with no reason is begun, not raised",
          "an activity with no reason is begun: yes" in out, True)


@tier("local")
def check_string_shims() -> None:
    """The string shims, over the cases their bound is for.

    They read the guest's bytes where those bytes lie rather than through a
    copy, which is worth roughly half the cost of a _strcmp trap and puts three
    things at risk that the copy used to settle for free: a string with no
    terminator before the end of its region, one longer than 4 KiB, and
    a destination that overlaps its own source. Ordinary answers are checked
    here too, but those the staged apps make thousands of; these three they may
    never make at all.

    The C++ half of the probe is here for a different reason. A std::string
    keeps its length, its capacity and its owner count in a header in front of
    the characters, so nothing a caller of these shims does can tell a right
    answer from one that is a byte or an owner out -- it simply reads that many
    characters, or frees a block somebody else is still holding. So every entry
    point that answers a size, an index or a bool has a case, and so does every
    one that changes an owner count.
    """
    print("\nstring shims")
    out = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--strings", "--classes", "0"],
        capture_output=True, text=True,
    ).stdout
    out = re.sub(r"\033\[[0-9;]*m", "", out)
    got = dict(re.findall(r"^  (\S.*?)\s\s+(-?\d+|\".*\")$", out, re.M))
    want = {
        # A large malloc starts on a page, as iOS's did: a guest that puts its
        # arena at p + 0x1000 + (p & 0xfff) in a 1 MB + 0x1010 block runs over
        # the next block when p is only 16-byte-aligned.
        "large malloc on a page (0)": "0",
        "small malloc 16-aligned (0)": "0",
        "next block past the large (1)": "1",
        "heap has no overlaps (1)": "1",
        # And every block is as big as the device made it: 16-byte steps to
        # 496 bytes, 512 to 15 KB, pages past that. One guest's TBXML writes an
        # element 32 bytes past a 3200-byte array; the phone's block took it in
        # its slack, and here it was the attribute array calloc'd next.
        "malloc_size of 100 (112)": "112",
        "malloc_size of 3200 (3584)": "3584",
        "...next block past slack (1)": "1",
        "good_size of 3200 (3584)": "3584",
        "malloc_size 15361 (16384)": "16384",
        "...and starts on one (0)": "0",
        # ...and calloc clears that slack, as the device's zones do: the
        # 101st element's unwritten fields are read as null, and a level's
        # attribute walk followed one that held the block's last contents.
        "calloc reused it (1)": "1",
        "...slack left dirty (0)": "0",
        # ...and a block cut from a hole sixteen bytes larger than itself is
        # still its class's size: the sixteen stay free instead of making a
        # 3600-byte block of a 3200-byte request (and a 1552 of a 1500 grown
        # into a free neighbour), and rejoin the hole when the block is freed.
        "3200 in a hole 16 over (3584)": "3584",
        "...and in that hole (1)": "1",
        "1500 grown, 16 over (1536)": "1536",
        "...and where it was (1)": "1",
        "...the 16 rejoin the hole (1)": "1",
        "...and nothing overlaps (1)": "1",
        "strcmp alpha/alphb": "-1",
        "strcmp alpha/alpha": "0",
        "strncmp first 4": "0",
        "strcmp null/alpha": "-97",
        "strcmp null/null": "0",
        "strcasecmp ALPHA/alpha": "0",
        "strchr p": "258",
        "strchr q": "-1",
        "strrchr a": "260",
        "strstr pha": "258",
        "strspn al": "2",
        "strcspn h": "3",
        # No room is no write, not even the terminator, and the buffer may be
        # null: snprintf(NULL, 0, ...) is how C99 asks for a length. A guest
        # that sizes a string that way must not be refused it as a write to
        # address zero.
        "snprintf null, 0 measures": "5",
        "snprintf with no room": "1",
        "...leaves the buffer": '"kept"',
        # __sprintf_chk is bounded by the size the compiler measured, where the
        # real one aborts: a guest that copies something longer than it allowed
        # for into 256 bytes with one would otherwise run through its own frame.
        "sprintf_chk counts it all": "13",
        "...writes what fits": '"0123456"',
        "...and nothing after": '"next"',
        "sprintf_chk unmeasured, all": "7",
        "...and writes it all": '"1234567"',
        # notify(3)'s three deliveries of the caller's choosing. A guest may
        # register a descriptor from a thread at launch; unbridged, that thread
        # stops and the main thread waits on it for good.
        "notify fd registers": "0",
        "...an open descriptor": "1",
        "...that is not readable": "1",
        "...and a token": "1",
        "notify port registers": "0",
        "...with a name": "1",
        "notify signal registers": "0",
        # vm_map with an alignment mask, which WebKit's PageAllocationAligned
        # uses for every GC block. Refused, Titanium's TiCore CRASH()es at
        # 0xbbadbeef before main has finished.
        # A guest may read en0's broadcast address straight into inet_ntoa; a
        # null there is a read of address four.
        "getifaddrs broadcast is set": "1",
        "getifaddrs en0 link address": "1",
        # Every AF_LINK entry has an if_data behind ifa_data, as on Darwin: a
        # guest that totals its device's traffic reads ifi_ibytes through it
        # unasked, and a null was a read of address 0x28.
        "getifaddrs link has if_data": "1",
        "SIOCGIFCONF answers": "1",
        "SIOCGIFCONF en0 link address": "1",
        # inflateReset2 resets a stream and changes its window in one call; a
        # guest that makes it at launch stops there on a trap.
        "inflateReset2 resets": "1",
        # zlib adds to total_out; a guest that zeroes it before each inflate
        # reads it after as what that call produced.
        "total_out zeroed, first": "20",
        "...and the second": "19",
        # A z_stream is a struct the application may copy: to zlib of the era
        # the stream is its `state` pointer, wherever the struct is. The table
        # was keyed on the z_stream's address, and a zip reader that rewinds
        # an entry by initialising a fresh stream in a local, ending the old
        # one and memcpy()ing the local over it had no stream at all: every
        # inflate after the first seek back was Z_STREAM_ERROR, and the font
        # it was reading did not load.
        "an init gives a stream a state of its own": "1",
        "inflateEnd clears the state": "1",
        "a z_stream moved by memcpy inflates": "1",
        "inflateCopy's copy is a stream of its own": "1",
        "a stream is ended once": "1",
        "a z_stream moved by memcpy deflates": "1",
        # deflateInit_ and inflateInit_ are the zlib format, window 15, in
        # both directions: what a guest deflates with one, the other and the
        # host's uncompress inflate. Raw data came out of deflateInit_ once,
        # and a save written with it could not be read back.
        "deflateInit_ answers": "0",
        "deflateBound is zlib's": "1",
        "deflateInit_ makes zlib": "1",
        "...host uncompress takes it": "1",
        "...and guest inflateInit_": "1",
        # The long forms take the window the guest names: -15 raw, 31 gzip,
        # and 47 for inflate reads the wrapper off the data.
        "deflateInit2_ -15 makes raw": "1",
        "...inflateInit2_ -15 takes": "1",
        "...and inflateInit_ does not": "0",
        "deflateInit2_ 31 makes gzip": "1",
        "...inflateInit2_ 31 takes": "1",
        "inflateInit2_ 47 takes gzip": "1",
        "...and 47 takes zlib": "1",
        # A deflate stream is not inflate's, and is ended as what it is.
        "inflate of a deflate stream": "-2",
        "...deflateEnd ends it": "0",
        # Z_VERSION_ERROR, against the guest's z_stream of 56 bytes.
        "inflateInit_, another size": "-6",
        "...and another version": "-6",
        "compress, then inflateInit_": "1",
        "vm_map 16 KB at 16 KB": "0",
        "...aligned": "1",
        "...and writable": "1",
        # 5000 bytes of one character. A string is read to its terminator,
        # however far past 4096 bytes that is, so the run and its own tail
        # differ at the tail's terminator.
        "strcspn past 4096 bytes": "5000",
        "strcmp of a run and its tail": "113",
        # Eight characters and no terminator before the region ends. The bound
        # is the only thing that stops the read, and the shim has to behave as
        # though a terminator sat exactly there.
        "strlen at the region end": "8",
        "strcmp unterminated/zzzzzzzz": "0",
        "strcmp unterminated/zzzzzzz": "122",
        "strcpy": '"alpha"',
        # dst+1 <- dst, so the write runs over the bytes still to be read.
        "strcpy onto its own source": '"aabcdef"',
        "strcat": '"abalpha"',
        "strncat stops at n": '"abcd"',
        "strlcpy needed length": "5",
        "strlcpy wrote": '"al"',
        "strtol -42abc": "-42",
        "strtol stopped at": "773",
        "atoi 123": "123",
        # ---- the C++ string bridges
        #
        # A std::string keeps its length in a header in front of the
        # characters rather than in the characters, so every answer below is a
        # reading of that header and a mistake in it is silent: a size one
        # short truncates whatever the guest then copies, and it truncates it
        # without an error anywhere.
        "string from a C string": '"alpha"',
        "size": "5",
        "length": "5",
        "empty": "0",
        "c_str is the data pointer": "1",
        "_M_iend is data plus size": "1",
        "const rbegin is the end": "1",
        "const rend is the start": "1",
        # npos, which is the whole reason these are worth a case each. The
        # guest's is the largest 32-bit size_type and reads back as -1; the
        # host's is the largest 64-bit one, and narrowing that would read back
        # as -1 as well. The two hits either side are what say the position
        # itself was never widened.
        "find pha": "2",
        "find zz is npos": "-1",
        "find from past the end": "-1",
        "rfind a": "4",
        "find_last_of aeiou": "4",
        "find_last_of z is npos": "-1",
        # The const subscript answers an address, so what is checked is the
        # character there: 'h', which is 104.
        "const operator[] 3": "104",
        # compare answers the difference of the lengths when the common part
        # matches, and the sign of the first difference otherwise. Both are
        # negative here, and the third case is the one where the strings agree
        # as far as the shorter goes.
        "compare 1,3 with lph": "0",
        "compare 0,5 with alphb": "-1",
        "compare 0,2 with al then more": "-1",
        "operator+= a C string": '"alphabet"',
        "operator+= a character": '"alphabet!"',
        "size after two appends": "9",
        "operator= a C string": '"hello world"',
        "insert at 5": '"hello, world"',
        "replace 0,5": '"goodbye, world"',
        "resize down to 7": '"goodbye"',
        "size after resize": "7",
        # The mutable subscript hands out a reference, so it has to unshare
        # first and mark the representation as handed out -- which libstdc++
        # spells as a refcount of -1, and which is the only evidence from
        # outside that the unsharing happened at all.
        "refcount after operator[]": "-1",
        "size after clear": "0",
        "empty after clear": "1",
        # replace over four iterators, whose fifth argument arrives on the
        # stack. The first two are addresses inside the string's own
        # characters; a pair from anywhere else would become an enormous
        # offset, so the refusal is as much of the answer as the edit is.
        "replace over iterators": '"aXYef"',
        "replace refuses stray iters": "1",
        # The same range replaced by the whole of another std::string, which
        # answers the string, and by the string itself -- read whole before
        # anything of it is written.
        "replace(it, it, string)": '"a0123ef"',
        "...answers the string": "1",
        "...by the string itself": '"a0123ef0123ef"',
        # _S_create answers a header with a capacity and a refcount and no
        # length: its caller sets the length once it knows how much it copied.
        # The capacity has to be the block that is really there, and the
        # doubling is what keeps a loop of appends from reallocating on every
        # character.
        "_S_create capacity": "5",
        "_S_create refcount": "0",
        "_S_create doubles past old": "12",
        "_M_refdata is rep plus 12": "1",
        "_M_set_length wrote a length": "3",
        "_M_set_length terminated": "0",
        # _M_dispose takes one owner away and frees only when the one it took
        # was the last; two going in is the case where nothing may be freed.
        "_M_dispose kept a shared rep": "1",
        "_S_copy_chars": '"0123450123"',
        # _M_copy, _M_move and _M_assign are gcc 4.2's statics under every
        # edit: one assignment for a count of one, traits' copy, move and
        # assign past that. The move overlaps its own source and is read whole
        # first. A count of nothing touches neither address, and a run that is
        # not mapped is refused rather than read.
        "_M_copy of one": '"0123456780"',
        "_M_copy of three": '"0123401280"',
        "_M_move over itself": '"0012301280"',
        "_M_assign of three": '"001230xxx0"',
        "_M_assign of one": '"001230xxxy"',
        "_M_copy of none is taken": "1",
        "_M_copy from nowhere refused": "1",
        # _S_empty_rep() for a guest that imports the function and not the
        # storage (this probe's image): one address all session, a header of
        # zeroes, never disposed, and still zero once a string that pointed at
        # it has been given characters of its own.
        "_S_empty_rep is one address": "1",
        "_S_empty_rep reads as empty": "0",
        "assigned over _S_empty_rep": '"grown"',
        "_S_empty_rep left empty": "0",
        "_Alloc_hider stored it": "1",
        "_M_check_length allows it": "1",
        # std::wstring, whose lengths are in characters and not in bytes. Every
        # one of these would be four times out if that were confused, which is
        # the one mistake the wide family invites that the narrow one does not.
        "wstring from wide characters": '"wide"',
        "wstring length in characters": "4",
        "wstring append": '"widening"',
        "wstring length after append": "8",
        # The wide statics: _S_copy_chars over const_iterators -- the form a
        # guest's own range constructor calls -- and over iterators, then the
        # same three as above with a character of four bytes.
        "wide _S_copy_chars, const its": '"0123450123"',
        "wide _S_copy_chars, iterators": '"2323450123"',
        "wide _M_copy of one": '"2323450122"',
        "wide _M_copy of three": '"2301250122"',
        "wide _M_move over itself": '"2230150122"',
        "wide _M_assign of two": '"2230150xx2"',
        # operator=(wchar_t): the string becomes that one character.
        "wstring = one character": '"Z"',
        # The rest of the family the 1,346-app survey found, and the narrow
        # iterator forms beside it. The leaked mark after a handed-out pointer
        # is what makes the next copy clone, as libstdc++'s _M_leak does.
        "wstring length via length()": "8",
        "wstring empty()": "0",
        # _M_iend() is end() as a const_iterator: four bytes a character on.
        "wstring _M_iend is the end": "1",
        # A reverse_iterator comes back through the caller's buffer, the
        # string second: the caller reads the slot it passed, and finds nothing
        # there when the iterator goes to r0.
        "wstring const rbegin is end": "1",
        "wstring rend is the start": "1",
        "wstring rend leaves it leaked": "1",
        "wstring [2] is the d": "1",
        "...and leaves it leaked": "1",
        "wstring += s": '"widenings"',
        "wstring erase(begin + 1)": '"wdenings"',
        "...answers an iterator at 1": "1",
        "wstring insert(begin + 1, I)": '"wIdenings"',
        "wstring replace(0, 2, WI)": '"WIdenings"',
        "wstring replace(it, it, 3, x)": '"xxxdenings"',
        "a default wstring is empty": "0",
        "swap moves them across": "10",
        "clear empties it": "0",
        # A wide string filled a character at a time after reserve(): right
        # before, and quadratic -- each push_back read the string out of
        # guest memory and wrote it back.
        "push_back after reserve": "70000",
        "...stays in reserve's room": "1",
        "...first, middle and last": "1",
        "...then a terminator": "0",
        "...in under five seconds": "1",
        "push_back to a copy: original": "70000",
        "...the copy is one longer": "70001",
        "...in its own representation": "1",
        "push_back to a full one": '"full!"',
        "...insert left it leaked": "1",
        "string = z is one character": "1",
        "string max_size": "1073741820",
        "wstring find n": "4",
        "wstring find q is npos": "-1",
        "wstring find ning": "4",
        "wstring compare equal": "0",
        "wstring compare shorter": "3",
        "wstring substr": '"ing"',
        "wstring substr length": "3",
        # The standard exception classes. A throw needs three things at once --
        # a vptr the guest dispatches what() through, a type_info graph a catch
        # can walk, and a message that survives being copied -- and none of the
        # three is any use without the other two.
        "runtime_error vptr": "1",
        "vtable names its type_info": "1",
        "its base is std::exception": "1",
        "the destructor slot is a trap": "1",
        "the what slot is a trap": "1",
        "runtime_error what": '"boom"',
        "a copy shares the message": "1",
        "and counts the new owner": "1",
        "the copy gave its count back": "0",
        "what after the copy went": '"boom"',
        "bad_alloc what": '"std::bad_alloc"',
        "exception what": '"std::exception"',
    }
    check("every string shim answered", [k for k in want if k not in got], [])
    check("every answer is the one the copy gave",
          {k: got[k] for k in want if k in got and got[k] != want[k]}, {})
    check("strncpy pads to n with zeros",
          re.search(r'strncpy pads to n\s+"(\S*)" then 0 0 0', out) is not None, True)
    check("a narrow erase(it) and insert(it, c) edit at the iterator",
          re.search(r'string erase\(begin\), insert\(begin, N\) = "Narrow"', out) is not None, True)


@tier("local")
def check_libc_formats_answer_as_ios_9_did() -> None:
    """printf, scanf, strtod, strtol, setlocale and nl_langinfo answer as iOS 9's libc did.

    tools/devprobe asked an iPhone 5 on iOS 9.0.2 (cases/libc_format.m,
    libc_numbers.m and libc_locale.m), and every expectation below is a line
    of what it answered, written the way `m32run --libcformat` writes the same
    call made through the bridge. What the device said and the bridge had not:

    - %hhd and %hd cut the int they are passed to a char or a short (%hhd of
      300 is "44"), %n writes the count at its length's width, %s and %ls of
      NULL are "(null)", %p takes a width, %5% pads the %, a letter that is no
      conversion is the letter, and positional arguments (%2$s) are read;
    - the wide conversions are a byte a character in the C locale, and a
      character with no byte there fails the call (-1, the buffer empty);
    - under FPSCR as a thread starts it, with FZ, a subnormal double prints
      as a zero and strtod reads a decimal one as a zero; a hexadecimal one
      ("0x1p-1074") and strtof's keep their subnormals;
    - strtof and scanf's %f round once, to a float; strtod, strtof and atof say
      ERANGE, strtol EINVAL for nothing to convert or a bad base;
    - a long is four bytes: strtol, strtoul, atoi and atol stop at 32 bits,
      and so do -[NSString integerValue] and -[NSScanner scanInteger:];
    - setlocale takes "C" and "POSIX" and nothing else, and nl_langinfo
      answers the C locale's strings.

    A few lines are not the device's but libc's own source, where the probe
    asks something the device was not asked: FreeBSD's composite locale names
    and EINVAL for a category out of range, asprintf's NULL after a failure,
    and a subnormal printed without FZ (what the host prints, which is the
    device's strtod answer under FZ0DN0 too).
    """
    print("\nlibc's formats, numbers and locale, as iOS 9 answered them")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--libcformat"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        check("m32run --libcformat runs", r.stderr.strip()[-400:], "")
        return
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    got = dict(ln[2:].split("\t", 1) for ln in out.splitlines() if ln.startswith("  ") and "\t" in ln)

    def same(what: str, want: dict[str, str]) -> None:
        check(what, {k: got.get(k) for k in want if got.get(k) != want[k]}, {})

    printf = {
        'printf:%hhd|300': '2 "44" terminated',
        'printf:%hhd|-1': '2 "-1" terminated',
        'printf:%hhd|128': '4 "-128" terminated',
        'printf:%hhu|300': '2 "44" terminated',
        'printf:%hhu|-1': '3 "255" terminated',
        'printf:%hhx|0x1ff': '2 "ff" terminated',
        'printf:%hd|70000': '4 "4464" terminated',
        'printf:%hd|32768': '6 "-32768" terminated',
        'printf:%hu|-1': '5 "65535" terminated',
        'printf:%hx|0x12345': '4 "2345" terminated',
        'printf:%d %lld %d|1, 0x200000003LL, 4': '14 "1 8589934595 4" terminated',
        'printf:[%*d]|-6, 42': '8 "[42    ]" terminated',
        'printf:[%.*d]|-4, 42': '4 "[42]" terminated',
        'printf:[%5%]|0': '7 "[    %]" terminated',
        'printf:[%%]|0': '3 "[%]" terminated',
        'printf:[%p]|(void *)0': '5 "[0x0]" terminated',
        'printf:[%20p]|(void *)0x1234': '22 "[              0x1234]" terminated',
        'printf:[%y]|1': '3 "[y]" terminated',
        'printf:[%k]|1': '3 "[k]" terminated',
        'printf:[%|1': '1 "[" terminated',
        'printf:[%hhs]|"ab"': '4 "[ab]" terminated',
        'printf:[%c]|0': '3 "[\\u0000]" terminated',
        'printf:%2$s %1$d|42, "x"': '4 "x 42" terminated',
        'printf:%1$d %1$d %2$d|7, 8': '5 "7 7 8" terminated',
        'printf:%3$d %1$d %2$d|1, 2, 3': '5 "3 1 2" terminated',
        'printf:%2$*1$d||6, 42': '7 "    42|" terminated',
        'printf:%1$.*2$f||bitsDouble(0x3ff8000000000000ULL), 3': '6 "1.500|" terminated',
        'printf:%2$lld %1$d|1, 0x200000003LL': '12 "8589934595 1" terminated',
        'printf:%2$f %1$d|1, bitsDouble(0x3ff8000000000000ULL)': '10 "1.500000 1" terminated',
        'printf:[%s]|(char *)NULL': '8 "[(null)]" terminated',
        'printf:[%.3s]|(char *)NULL': '5 "[(nu]" terminated',
        'printf:[%ls]|(wchar_t *)NULL': '8 "[(null)]" terminated',
        'printf:[%ls]|{0xe9,0x65e5,0x1f600};LC_CTYPE=C': '-1 "" terminated',
        'printf:[%S]|{0xe9,0x65e5,0x1f600};LC_CTYPE=C': '-1 "" terminated',
        'printf:[%.2ls]|{0xe9,0x65e5,0x1f600};LC_CTYPE=C': '-1 "" terminated',
        'printf:[%ls]|L"abc";LC_CTYPE=C': '5 "[abc]" terminated',
        'printf:[%5ls]|L"abc";LC_CTYPE=C': '7 "[  abc]" terminated',
        "printf:[%lc]|'x';LC_CTYPE=C": '3 "[x]" terminated',
        'printf:[%lc]|0xe9;LC_CTYPE=C': '3 "[\\u00e9]" terminated',
        'printf:[%C]|0x65e5;LC_CTYPE=C': '-1 "" terminated',
        'printf:[%lc]|0;LC_CTYPE=C': '3 "[\\u0000]" terminated',
    }
    double = {
        'printf:double:denormMax.%e.launch': '12 "0.000000e+00" terminated',
        'printf:double:denormMax.%g.launch': '1 "0" terminated',
        'printf:double:denormMax.%a.launch': '6 "0x0p+0" terminated',
        'printf:double:denormMax.%.3a.launch': '10 "0x0.000p+0" terminated',
        'printf:double:denormMax.%#g.launch': '7 "0.00000" terminated',
        'printf:double:denormMax.%.17g.launch': '1 "0" terminated',
        'printf:double:denormMax.%-+12.4g|.launch': '13 "+0          |" terminated',
        'printf:double:denormMin.%e.launch': '12 "0.000000e+00" terminated',
        'printf:double:denormMin.%g.launch': '1 "0" terminated',
        'printf:double:denormMin.%a.launch': '6 "0x0p+0" terminated',
        'printf:double:denormMin.%.3a.launch': '10 "0x0.000p+0" terminated',
        'printf:double:denormMin.%#g.launch': '7 "0.00000" terminated',
        'printf:double:denormMin.%.17g.launch': '1 "0" terminated',
        'printf:double:denormMin.%-+12.4g|.launch': '13 "+0          |" terminated',
        'printf:double:DBL_MIN.%e.launch': '13 "2.225074e-308" terminated',
        'printf:double:DBL_MIN.%g.launch': '12 "2.22507e-308" terminated',
        'printf:double:DBL_MIN.%a.launch': '9 "0x1p-1022" terminated',
        'printf:double:DBL_MIN.%.3a.launch': '13 "0x1.000p-1022" terminated',
        'printf:double:DBL_MIN.%#g.launch': '12 "2.22507e-308" terminated',
        'printf:double:DBL_MIN.%.17g.launch': '23 "2.2250738585072014e-308" terminated',
        'printf:double:DBL_MIN.%-+12.4g|.launch': '13 "+2.225e-308 |" terminated',
    }
    double_plain = {
        'printf:double:denormMax.%e.FZ0DN0': '13 "2.225074e-308" terminated',
        'printf:double:denormMax.%g.FZ0DN0': '12 "2.22507e-308" terminated',
        'printf:double:denormMax.%a.FZ0DN0': '23 "0x1.ffffffffffffep-1023" terminated',
        'printf:double:denormMax.%.3a.FZ0DN0': '13 "0x2.000p-1023" terminated',
        'printf:double:denormMax.%#g.FZ0DN0': '12 "2.22507e-308" terminated',
        'printf:double:denormMax.%.17g.FZ0DN0': '23 "2.2250738585072009e-308" terminated',
        'printf:double:denormMax.%-+12.4g|.FZ0DN0': '13 "+2.225e-308 |" terminated',
        'printf:double:denormMin.%e.FZ0DN0': '13 "4.940656e-324" terminated',
        'printf:double:denormMin.%g.FZ0DN0': '12 "4.94066e-324" terminated',
        'printf:double:denormMin.%a.FZ0DN0': '9 "0x1p-1074" terminated',
        'printf:double:denormMin.%.3a.FZ0DN0': '13 "0x1.000p-1074" terminated',
        'printf:double:denormMin.%#g.FZ0DN0': '12 "4.94066e-324" terminated',
        'printf:double:denormMin.%.17g.FZ0DN0': '23 "4.9406564584124654e-324" terminated',
        'printf:double:denormMin.%-+12.4g|.FZ0DN0': '13 "+4.941e-324 |" terminated',
        'printf:double:DBL_MIN.%e.FZ0DN0': '13 "2.225074e-308" terminated',
        'printf:double:DBL_MIN.%g.FZ0DN0': '12 "2.22507e-308" terminated',
        'printf:double:DBL_MIN.%a.FZ0DN0': '9 "0x1p-1022" terminated',
        'printf:double:DBL_MIN.%.3a.FZ0DN0': '13 "0x1.000p-1022" terminated',
        'printf:double:DBL_MIN.%#g.FZ0DN0': '12 "2.22507e-308" terminated',
        'printf:double:DBL_MIN.%.17g.FZ0DN0': '23 "2.2250738585072014e-308" terminated',
        'printf:double:DBL_MIN.%-+12.4g|.FZ0DN0': '13 "+2.225e-308 |" terminated',
    }
    count = {
        'printf:abc%hhn|&fence': '3 a5a5a5a5 03 a5a5a5a5',
        'printf:abc%hn|&fence': '3 a5a5a5a5 0300 a5a5a5a5',
        'printf:abc%n|&fence': '3 a5a5a5a5 03000000 a5a5a5a5',
        'printf:abc%ln|&fence': '3 a5a5a5a5 03000000 a5a5a5a5',
        'printf:abc%lln|&fence': '3 a5a5a5a5 0300000000000000 a5a5a5a5',
        'printf:abc%jn|&fence': '3 a5a5a5a5 0300000000000000 a5a5a5a5',
        'printf:abc%zn|&fence': '3 a5a5a5a5 03000000 a5a5a5a5',
        'printf:abc%qn|&fence': '3 a5a5a5a5 0300000000000000 a5a5a5a5',
    }
    scanf = {
        'scanf:%f|1.00000005960464478': '1 19 a5a5a5a5 0100803f a5a5a5a5',
        'scanf:%f|1e-40': '1 5 a5a5a5a5 c2160100 a5a5a5a5',
        'scanf:%f|0.1': '1 3 a5a5a5a5 cdcccc3d a5a5a5a5',
        'scanf:%lf|0.1': '1 3 a5a5a5a5 9a9999999999b93f a5a5a5a5',
        'scanf:%lf|1e-310': '1 6 a5a5a5a5 0000000000000000 a5a5a5a5',
        'scanf:%ls|abc': '1 3 a5a5a5a5 61000000620000006300000000000000 a5a5a5a5',
        'scanf:%lc|x': '1 1 a5a5a5a5 78000000 a5a5a5a5',
        'scanf:%hhd|300': '1 3 a5a5a5a5 2c a5a5a5a5',
        'scanf:%lf|1e-310.FZ0DN0': '1 6 a5a5a5a5 2be6708b68120000 a5a5a5a5',
        'scanf:%d %d%hhn|12 34 tail': '2 a5a5a5a5 05 a5a5a5a5',
        'scanf:%d %*d%lln|12 34': '1 a5a5a5a5 0500000000000000 a5a5a5a5',
    }
    strtod = {
        'strtod:1e-310': 'launch 0x0000000000000000 6 34 FZ0DN0 0x000012688b70e62b 6 34',
        'strtod:4.9e-324': 'launch 0x0000000000000000 8 34 FZ0DN0 0x0000000000000001 8 34',
        'strtod:2.4703282292062327e-324': 'launch 0x0000000000000000 23 34 FZ0DN0 0x0000000000000000 23 34',
        'strtod:2.4703282292062328e-324': 'launch 0x0000000000000000 23 34 FZ0DN0 0x0000000000000001 23 34',
        'strtod:1e-400': 'launch 0x0000000000000000 6 34 FZ0DN0 0x0000000000000000 6 34',
        'strtod:1e309': 'launch 0x7ff0000000000000 5 34 FZ0DN0 0x7ff0000000000000 5 34',
        'strtod:1.7976931348623159e308': 'launch 0x7ff0000000000000 22 34 FZ0DN0 0x7ff0000000000000 22 34',
        'strtod:2.2250738585072011e-308': 'launch 0x0000000000000000 23 34 FZ0DN0 0x000fffffffffffff 23 34',
        'strtod:2.2250738585072014e-308': 'launch 0x0010000000000000 23 0 FZ0DN0 0x0010000000000000 23 0',
        'strtod:0x1p-1074': 'launch 0x0000000000000001 9 0 FZ0DN0 0x0000000000000001 9 0',
        'strtod:0x1p-1075': 'launch 0x0000000000000000 9 34 FZ0DN0 0x0000000000000000 9 34',
        'strtod:0.1': 'launch 0x3fb999999999999a 3 0 FZ0DN0 0x3fb999999999999a 3 0',
        'strtod:nan(0x7)': 'launch 0x7ff8000000000007 8 0 FZ0DN0 0x7ff8000000000007 8 0',
        'strtod:-0': 'launch 0x8000000000000000 2 0 FZ0DN0 0x8000000000000000 2 0',
        'strtod:1,5': 'launch 0x3ff0000000000000 1 0 FZ0DN0 0x3ff0000000000000 1 0',
        'strtod:': 'launch 0x0000000000000000 0 0 FZ0DN0 0x0000000000000000 0 0',
    }
    strtof = {
        'strtof:1e-40': 'launch 0x000116c2 5 34 FZ0DN0 0x000116c2 5 34',
        'strtof:1.4e-45': 'launch 0x00000001 7 34 FZ0DN0 0x00000001 7 34',
        'strtof:1e-46': 'launch 0x00000000 5 34 FZ0DN0 0x00000000 5 34',
        'strtof:7e-46': 'launch 0x00000000 5 34 FZ0DN0 0x00000000 5 34',
        'strtof:7.1e-46': 'launch 0x00000001 7 34 FZ0DN0 0x00000001 7 34',
        'strtof:1e39': 'launch 0x7f800000 4 34 FZ0DN0 0x7f800000 4 34',
        'strtof:3.4028236e38': 'launch 0x7f800000 12 34 FZ0DN0 0x7f800000 12 34',
        'strtof:1.00000005960464478': 'launch 0x3f800001 19 0 FZ0DN0 0x3f800001 19 0',
        'strtof:1.1754942e-38': 'launch 0x007fffff 13 34 FZ0DN0 0x007fffff 13 34',
        'strtof:0x1.ffffffp127': 'launch 0x7f800000 14 34 FZ0DN0 0x7f800000 14 34',
        'strtof:0x1p-150': 'launch 0x00000000 8 34 FZ0DN0 0x00000000 8 34',
        'strtof:nan(0x7)': 'launch 0x7fc00007 8 0 FZ0DN0 0x7fc00007 8 0',
        'strtof:0.1': 'launch 0x3dcccccd 3 0 FZ0DN0 0x3dcccccd 3 0',
    }
    strtold = {
        'strtold:0.1': 'launch 0x3fb999999999999a 3 0 FZ0DN0 0x3fb999999999999a 3 0',
        'strtold:1e-310': 'launch 0x0000000000000000 6 34 FZ0DN0 0x000012688b70e62b 6 34',
        'strtold:1e309': 'launch 0x7ff0000000000000 5 34 FZ0DN0 0x7ff0000000000000 5 34',
        'strtold:nan(0x7)': 'launch 0x7ff8000000000007 8 0 FZ0DN0 0x7ff8000000000007 8 0',
        'strtold:  12abc': 'launch 0x4028000000000000 4 0 FZ0DN0 0x4028000000000000 4 0',
    }
    atof = {
        'atof:0.1': '0x3fb999999999999a 0',
        'atof:1e-310': '0x0000000000000000 34',
        'atof:1e309': '0x7ff0000000000000 34',
        'atof:nan(0x7)': '0x7ff8000000000007 0',
        'atof:  12abc': '0x4028000000000000 0',
    }
    strtol = {
        'strtol:2147483647,10': 'strtol 2147483647 10 0 strtoul 2147483647 10 0 strtoll 2147483647 10 0 strtoull 2147483647 10 0',
        'strtol:2147483648,10': 'strtol 2147483647 10 34 strtoul 2147483648 10 0 strtoll 2147483648 10 0 strtoull 2147483648 10 0',
        'strtol:-2147483648,10': 'strtol -2147483648 11 0 strtoul 2147483648 11 0 strtoll -2147483648 11 0 strtoull 18446744071562067968 11 0',
        'strtol:-2147483649,10': 'strtol -2147483648 11 34 strtoul 2147483647 11 0 strtoll -2147483649 11 0 strtoull 18446744071562067967 11 0',
        'strtol:4294967295,10': 'strtol 2147483647 10 34 strtoul 4294967295 10 0 strtoll 4294967295 10 0 strtoull 4294967295 10 0',
        'strtol:4294967296,10': 'strtol 2147483647 10 34 strtoul 4294967295 10 34 strtoll 4294967296 10 0 strtoull 4294967296 10 0',
        'strtol:-4294967296,10': 'strtol -2147483648 11 34 strtoul 4294967295 11 34 strtoll -4294967296 11 0 strtoull 18446744069414584320 11 0',
        'strtol:9223372036854775807,10': 'strtol 2147483647 19 34 strtoul 4294967295 19 34 strtoll 9223372036854775807 19 0 strtoull 9223372036854775807 19 0',
        'strtol:9223372036854775808,10': 'strtol 2147483647 19 34 strtoul 4294967295 19 34 strtoll 9223372036854775807 19 34 strtoull 9223372036854775808 19 0',
        'strtol:-9223372036854775809,10': 'strtol -2147483648 20 34 strtoul 4294967295 20 34 strtoll -9223372036854775808 20 34 strtoull 9223372036854775807 20 0',
        'strtol:18446744073709551615,10': 'strtol 2147483647 20 34 strtoul 4294967295 20 34 strtoll 9223372036854775807 20 34 strtoull 18446744073709551615 20 0',
        'strtol:18446744073709551616,10': 'strtol 2147483647 20 34 strtoul 4294967295 20 34 strtoll 9223372036854775807 20 34 strtoull 18446744073709551615 20 34',
        'strtol:9999999999999999999999,10': 'strtol 2147483647 22 34 strtoul 4294967295 22 34 strtoll 9223372036854775807 22 34 strtoull 18446744073709551615 22 34',
        'strtol:,10': 'strtol 0 0 22 strtoul 0 0 22 strtoll 0 0 22 strtoull 0 0 22',
        'strtol:  +,10': 'strtol 0 0 22 strtoul 0 0 22 strtoll 0 0 22 strtoull 0 0 22',
        'strtol:\\xef\\xbc\\x91,10': 'strtol 0 0 22 strtoul 0 0 22 strtoll 0 0 22 strtoull 0 0 22',
        'strtol:-1,10': 'strtol -1 2 0 strtoul 4294967295 2 0 strtoll -1 2 0 strtoull 18446744073709551615 2 0',
        'strtol:1_000,10': 'strtol 1 1 0 strtoul 1 1 0 strtoll 1 1 0 strtoull 1 1 0',
        'strtol:12,1': 'strtol 0 0 22 strtoul 0 0 22 strtoll 0 0 22 strtoull 0 0 22',
        'strtol:12,37': 'strtol 0 0 22 strtoul 0 0 22 strtoll 0 0 22 strtoull 0 0 22',
        'strtol:  -0x1f,16': 'strtol -31 7 0 strtoul 4294967265 7 0 strtoll -31 7 0 strtoull 18446744073709551585 7 0',
        'strtol:0x10,0': 'strtol 16 4 0 strtoul 16 4 0 strtoll 16 4 0 strtoull 16 4 0',
        'strtol:08,0': 'strtol 0 1 0 strtoul 0 1 0 strtoll 0 1 0 strtoull 0 1 0',
    }
    atoi = {
        'atoi:2147483648': 'atoi 2147483647 atol 2147483647',
        'atoi:-2147483649': 'atoi -2147483648 atol -2147483648',
        'atoi:99999999999': 'atoi 2147483647 atol 2147483647',
        'atoi: 12abc': 'atoi 12 atol 12',
        'atoi:-': 'atoi 0 atol 0',
        'atoi:0x10': 'atoi 0 atol 0',
        'atoi:+-1': 'atoi 0 atol 0',
    }
    setlocale = {
        'locale.setlocale:LC_ALL,NULL': '"C"',
        'locale.setlocale:LC_ALL,""': '"C"',
        'locale.setlocale:C': '"C" "C" "C"',
        'locale.setlocale:POSIX': '"POSIX" "POSIX" "C/C/C/POSIX/C/C"',
        'locale.setlocale:en_US.UTF-8': 'null null "C"',
        'locale.setlocale:ja_JP.UTF-8': 'null null "C"',
        'locale.setlocale:ja_JP.SJIS': 'null null "C"',
        'locale.setlocale:ja_JP.eucJP': 'null null "C"',
        'locale.setlocale:fr_FR': 'null null "C"',
        'locale.setlocale:fr_FR.UTF-8': 'null null "C"',
        'locale.setlocale:de_DE.ISO8859-1': 'null null "C"',
        'locale.setlocale:UTF-8': 'null null "C"',
        'locale.setlocale:en_US': 'null null "C"',
        'locale.setlocale:ja': 'null null "C"',
        'locale.setlocale:bogus': 'null null "C"',
        'locale.setlocale:C.UTF-8': 'null null "C"',
        'locale.setlocale:en_US.utf8': 'null null "C"',
    }
    langinfo = {
        'locale.nl_langinfo:C.CODESET': '"US-ASCII"',
        'locale.nl_langinfo:C.D_T_FMT': '"%a %b %e %H:%M:%S %Y"',
        'locale.nl_langinfo:C.D_FMT': '"%m/%d/%y"',
        'locale.nl_langinfo:C.T_FMT': '"%H:%M:%S"',
        'locale.nl_langinfo:C.T_FMT_AMPM': '"%I:%M:%S %p"',
        'locale.nl_langinfo:C.AM_STR': '"AM"',
        'locale.nl_langinfo:C.PM_STR': '"PM"',
        'locale.nl_langinfo:C.DAY_1': '"Sunday"',
        'locale.nl_langinfo:C.ABDAY_1': '"Sun"',
        'locale.nl_langinfo:C.MON_1': '"January"',
        'locale.nl_langinfo:C.ABMON_1': '"Jan"',
        'locale.nl_langinfo:C.MON_12': '"December"',
        'locale.nl_langinfo:C.RADIXCHAR': '"."',
        'locale.nl_langinfo:C.THOUSEP': '""',
        'locale.nl_langinfo:C.YESEXPR': '"^[yY]"',
        'locale.nl_langinfo:C.NOEXPR': '"^[nN]"',
        'locale.nl_langinfo:C.CRNCYSTR': '""',
        'locale.nl_langinfo:C.ERA': '""',
        'locale.nl_langinfo:C.ALT_DIGITS': '""',
        'locale.nl_langinfo:C.unknown:9999': '""',
    }

    same("printf narrows, counts, positions and pads as the device did", printf)
    same("...prints a subnormal as zero under FZ, as the device did", double)
    same("...and the subnormal itself without it", double_plain)
    same("%n writes the count at its length's width", count)
    same("scanf rounds a float once, stores wide and %n at their widths, and reads a "
         "subnormal as zero under FZ", scanf)
    same("strtod: zero for a decimal subnormal under FZ, the bits of a hexadecimal one, "
         "and ERANGE", strtod)
    same("strtof: one rounding, its subnormals kept, and ERANGE", strtof)
    same("strtold is strtod", strtold)
    same("atof is strtod too, errno and all", atof)
    same("strtol and strtoul stop at 32 bits, with ERANGE and EINVAL", strtol)
    same("atoi and atol stop at 32 bits as strtol does", atoi)
    # -[NSString integerValue] and -[NSScanner scanInteger:] are -intValue and
    # -scanInt: on a 32-bit Foundation, which stop at INT_MAX and INT_MIN; the
    # slot is four bytes, with its fence intact. -longLongValue is the 64-bit
    # answer the device gave beside them.
    numbers = {
        'numbers:2147483648': 'integerValue 2147483647 longLongValue 2147483648 '
                              'scanInteger 1 2147483647 10 a5a5a5a5 a5a5a5a5',
        'numbers:-2147483649': 'integerValue -2147483648 longLongValue -2147483649 '
                               'scanInteger 1 -2147483648 11 a5a5a5a5 a5a5a5a5',
        'numbers:9223372036854775808': 'integerValue 2147483647 longLongValue 9223372036854775807 '
                                       'scanInteger 1 2147483647 19 a5a5a5a5 a5a5a5a5',
        'numbers: 12abc': 'integerValue 12 longLongValue 12 scanInteger 1 12 3 a5a5a5a5 a5a5a5a5',
    }
    same("NSString's integerValue and NSScanner's scanInteger: are an int's", numbers)
    same("setlocale takes C and POSIX and no other name", setlocale)
    same("nl_langinfo answers the C locale's strings", langinfo)
    check("libc's own: a composite name, a category out of range, asprintf after a failure",
          [got.get(k) for k in ("locale.setlocale:C/C/C/POSIX/C/C", "locale.setlocale:C/POSIX",
                                "locale.setlocale:7,C", "printf.asprintf:[%C]|0x65e5")],
          ['"C/C/C/POSIX/C/C" "POSIX"', '"C/POSIX/POSIX/POSIX/POSIX/POSIX"', "null 22", "-1 0"])


@tier("local")
def check_sqlite() -> None:
    """The SQLite bridge, over a database that lives in memory.

    Not whether SQLite works. What the bridge decides is how long a handle
    means anything and who owns the bytes behind an answer, and both of those
    are invisible from the SQL: a connection, a statement, a function context
    and each of that function's arguments arrive as handles, and the last two
    are worth nothing the moment the call they were made for returns. A stale
    one resolving to a pointer SQLite has moved on from would be a use of freed
    memory that no query would ever report.

    The callbacks are the other half, and the one where a wrong answer looks
    like a right one. sqlite3_exec used not to pass the guest's row callback on
    at all -- it ran the statement with no callback and returned SQLITE_OK,
    which is exactly what a query that visited every row returns. So the two
    exec cases below differ only in the word the guest registered alongside its
    callback, and the answers differ because the callback really ran and really
    saw it.
    """
    print("\nSQLite")
    out = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--sqlite", "--classes", "0"],
        capture_output=True, text=True,
    ).stdout
    out = re.sub(r"\033\[[0-9;]*m", "", out)
    got = dict(re.findall(r"^  (\S.*?)\s\s+(-?\d+)$", out, re.M))
    # The declared type of a column, which the column readers' prefix used to
    # claim and decline.
    # A guest may ask VPNConfigurationEnableVPNType before its delegate
    # launches, and an unbridged import stops it there.
    check("the iOS 6 VPN configuration API is answered as a system with none",
          bool(re.search(r"^  VPNConfiguration answered as none\s+yes$", out, re.M)), True)
    m = re.search(r"^  column_decltype of b\s+(\S+)$", out, re.M)
    check("a result column names the table it came from, and the table its column's type",
          (bool(re.search(r"^  \.\.\.whose column comes from table\s+t$", out, re.M)),
           bool(re.search(r"^  \.\.\.declares its type and its key\s+INTEGER 0$", out, re.M))),
          (True, True))
    check("column_decltype is answered with the declared type",
          m and m.group(1), "TEXT")
    want = {
        # SQLITE_FCNTL_FILE_POINTER hands a stand-in whose methods reach the
        # host file's; a guest may sync through pMethods->xSync.
        "FILE_POINTER hands a v1 stand-in": "1",
        "...whose xSync reaches the file": "0",
        "...and whose xFileSize answers": "1",
        # pthread_once calls its initialiser and answers zero, whatever the
        # initialiser left in r0; a guest that checks the answer aborts on
        # anything else.
        "pthread_once after its initialiser": "0",
        "...whose initialiser ran, once": "1",
        "...a second call runs nothing": "1",
        # SQLITE_OK, and a handle rather than the host pointer behind it.
        "open :memory:": "0",
        "open handed back a handle": "1",
        "exec create and three inserts": "0",
        "prepare a select": "0",
        # The name is copied out of guest memory before SQLite is shown it.
        "parameter index of :low": "1",
        "parameter index of a name it has not": "0",
        # A statement that has not stepped has no row, and SQLITE_ROW is 100.
        "data_count before a row": "0",
        "bind :low = 1": "0",
        "step": "100",
        "data_count on a row": "2",
        "clear_bindings": "0",
        # The guest must get its own handle back, not a second one onto the
        # same statement -- that is what it will finalize with.
        "next_stmt names the one prepared": "1",
        "next_stmt after it is nothing": "0",
        # And a handle naming no statement must not be read as the null that
        # means "start at the beginning".
        "next_stmt from a stale handle": "0",
        "interrupt is answered": "1",
        # The connection a statement belongs to is the handle open gave out.
        "db_handle is the connection's handle": "1",
        "finalize": "0",
        "get_table": "0",
        "free_table is answered": "1",
        # The host's library is initialised long before the guest runs, so a
        # threading mode is agreed to rather than refused as misuse.
        "config of a threading mode is agreed to": "0",
        "initialize": "0",
        "extended_result_codes on": "0",
        "db_config ENABLE_FKEY on": "0",
        "...and it says so": "1",
        # The UTF-16 readers: unbridged, the first row a guest reads with them
        # stops its thread.
        "column_bytes16 of a, e-acute": "4",
        "...text16 is a, e-acute, then 0": "1",
        "...and name16 is the name": "1",
        # sqlite3_sleep answers with the milliseconds it was asked for and the
        # row callback's first argument is the guest's own word, so the guest
        # decides whether its callback says go on (0) or stop (1). SQLITE_ABORT
        # is 4: the exec stopped because the guest said so.
        "exec whose rows say go on": "0",
        "exec whose first row says stop": "4",
        "register a scalar function": "0",
        # An aggregate registers and runs: one row (SQLITE_ROW, 100) whose
        # value is NULL (5), because its xFinal set none.
        "register an aggregate": "0",
        "the aggregate runs over the table": "100",
        "...and its final set no result": "5",
        # "SELECT ?;" is nine UTF-16 units, so the tail starts at the tenth;
        # é, t, é is five bytes of UTF-8.
        "prepare16_v2": "0",
        "...its tail is the unit after ;": "9",
        "bind_text16": "0",
        "...read back as UTF-8 bytes": "5",
        "prepare a call of it": "0",
        "step it": "100",
        # The guest function was entered, and it was entered with the argument
        # count and an argv it could have read.
        "the guest function saw two arguments": "2",
        "...through an argv in the guest heap": "1",
        "finalize it": "0",
        "register a busy handler": "0",
        "clear it again": "0",
        # A commit hook that answers 1 turns the commit into
        # SQLITE_CONSTRAINT_COMMITHOOK, and the next registration answers the
        # word the first was given.
        "register a commit hook": "0",
        "...and a commit it refuses": "531",
        "...answering the word it was given before": "1",
        # An update hook entered as bzero(arg, op): an insert is op 18, and so
        # eighteen bytes of the marker.
        "register an update hook": "0",
        "...and an insert under it": "0",
        "...which told the hook it was an insert": "18",
        "...and answers the word before it": "1",
        "a rollback hook, and a rollback under it": "0",
        "the 32-bit soft heap limit is answered": "1",
        # The plain questions: unbridged, sqlite3_get_autocommit stops a guest.
        "autocommit outside a transaction": "1",
        "errstr(1) names an error": "1",
        "a :memory: connection is not read-only": "0",
        "a SELECT is a read-only statement": "1",
        "table_column_metadata of t.a": "0",
        # SQLITE_ERROR, with the message left where the guest can read it --
        # and left there by the free the guest is obliged to make, because the
        # pointer it holds is this side's cell and not SQLite's block.
        "exec of something that is not SQL": "1",
        "...left its message in the guest's heap": "1",
        "...which sqlite3_free is answered for": "1",
        "...and which is still there afterwards": "1",
        # Every one of these is a handle from a call that has ended. SQLITE_NULL
        # is 5, and a null pointer is what a value that holds nothing reads as.
        "a stale value read as a type": "5",
        "...as an int": "0",
        "...as text": "0",
        "...as a blob": "0",
        "...for its length": "0",
        "a stale context's user data": "0",
        # Answered rather than acted on: none of these may reach SQLite with a
        # context it has finished with, and none may decline either.
        "a result set on a stale context": "1",
        "...and an error": "1",
        "...and a null": "1",
        # SQLITE_ERROR, and the extended code agrees with the plain one for a
        # table that is not there.
        "prepare of nonsense": "1",
        "extended_errcode": "1",
        "errcode agrees with it": "1",
        "close": "0",
        # The sweep at a session's end closes only what the guest still holds.
        # A number something closed for the guest -- an NSFileHandle's
        # -closeFile -- and the kernel gave to a file of the host's is left
        # open; such a number can have gone to a descriptor SQLite guards, and
        # closing that ends the process (EXC_GUARD).
        "fd closed for the guest stays the host's": "1",
        "...and one the guest kept is closed": "1",
    }
    check("every SQLite entry point answered", [k for k in want if k not in got], [])
    check("every answer is the one SQLite's own contract gives",
          {k: got[k] for k in want if k in got and got[k] != want[k]}, {})
    # Not pinned to a number: SQLITE_THREADSAFE is a property of how the host
    # built its library -- macOS reports 2, a serialized build reports 1 -- and
    # what has to come back is the library's own answer rather than a zero from
    # a bridge that never asked it.
    check("threadsafe is the host library's own answer",
          got.get("threadsafe") in ("1", "2"), True)
    check("a sleep answers with the time it was asked for",
          got.get("sleep(5) says it slept 5"), "5")
    check("get_table answers the names and then every row, in one block",
          re.findall(r"^  get_table's answer\s+(.*)$", out, re.M), ["3 x 2: a,b,1,one,2,two,3,three"])


@tier("local")
def check_sized_constants() -> None:
    """Framework constants the guest holds in fewer bytes than this host does.

    The failure this exists for is the quiet one. An import with no bridge is a
    fault with the symbol's name on it; a constant bound to the wrong number is
    a wrong number with nothing attached, and it goes on being wrong for as
    long as the app runs. So every value below is read back out of guest memory
    at the width the guest reads it, and compared against what a 32-bit iOS
    really holds -- not against what this narrowing happens to compute, which
    would only prove the code agrees with itself.

    CGRectInfinite is the one that makes the point. Its fields are written in
    terms of CGFLOAT_MAX, which CGBase.h defines as DBL_MAX on a 64-bit host
    and FLT_MAX on the guest, so the host's copy is about 1.8e308 and a plain
    cast to float gives infinity. A rectangle of infinite width has a right
    edge of NaN, and every CGRectContainsPoint against it answers no. The
    32-bit framework holds +-FLT_MAX/2 and FLT_MAX, and that is what is pinned.

    The UIKit half is fed the doubles UIKit holds rather than read from a
    framework, because this harness is a Mac and there is no UIKit on it in any
    form. Two lines check that the absence is handled by leaving the trap alone
    rather than by inventing a plausible number. The font weights are read live
    all the same: they turn out to belong to UIFoundation, which AppKit loads
    too, so a Mac holds the same 0.23 and 0.4 a phone does.
    """
    print("\nframework constants that change width")
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--dataconst"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --dataconst failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    def printed(label: str) -> str:
        # Two spaces at least, because several labels are a name plus a word
        # about how it was asked for, and one space is inside a label as often
        # as it is after one.
        return field(out, rf"(?m)^  {re.escape(label)}\s\s+(.*?)\s*$", str)

    # A constant no import names, asked of dlsym through a framework's handle:
    # Chartboost's NSSQLiteStoreType, in an app that never links CoreData.
    check("dlsym through a framework handle answers a constant nothing imports",
          printed("dlsym NSSQLiteStoreType, a framework handle"), "SQLite")
    check("...but not through the default one, where the guest's exports come first",
          printed("dlsym NSSQLiteStoreType, the default handle"), "no cell")
    check("...and never for a function, which Mono's p/invoke fallback needs",
          printed("dlsym NSLog, a framework handle"), "no cell")
    # A guest may resolve IOKit's master port by name beside the functions it
    # reads the battery through, and read the word unchecked.
    check("...and IOKit's master port is a cell holding the null port",
          printed("dlsym kIOMasterPortDefault, the default handle"), "a cell holding zero")

    # basic_string's npos. A guest that compares against it folds the -1 into
    # the comparison; one that takes it by reference -- make_pair(npos, 0) --
    # imports the symbol, and an import nothing binds keeps its trap, which
    # reads as zero. A split that ends on {npos, 0} then never ends.
    npos_labels = ("std::string::npos", "std::wstring::npos",
                   "std::__1::string::npos", "std::__1::wstring::npos")
    check("npos is size_type's -1, at both widths and in both libraries",
          [printed(label) for label in npos_labels], ["4294967295"] * 4)
    check("...and a name that is not npos is not answered as one",
          printed("std::string::_Rep::_S_terminal, not npos"), "not answered")
    check("the bind's last pass names a variable and not a function",
          [printed("a static member is a variable"), printed("...and so is a facet's id"),
           printed("...and a table"), printed("...a member function is not"),
           printed("...nor a function with no arguments"), printed("...nor a C name")],
          ["std::string::npos", "std::numpunct<char>::id", "vtable for std::exception",
           "not a variable", "not a variable", "not a variable"])
    check("...and finds none left reading as 0 in the staged image",
          (printed("C++ variables this image is left reading as 0"),
           "it reads as 0 whatever the library defined it as" in out),
          ("0", False))
    import os
    off = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--dataconst"],
        capture_output=True, text=True, env={**os.environ, "IOS32_STRING_NPOS": "0"},
    )
    off_out = re.sub(r"\033\[[0-9;]*m", "", off.stdout)
    check("IOS32_STRING_NPOS=0 leaves all four as the traps they were",
          [field(off_out, rf"(?m)^  {re.escape(label)}\s\s+(.*?)\s*$", str)
           for label in npos_labels], ["not answered"] * 4)
    bind = read_source("core/src/bridge/objc_bridge.mm")
    loop = bind[bind.index("int ObjCBridge::bindDataSymbols() {"):]
    check("the bind writes the constant where the guest's import sites point",
          ("const bool has_string_constant = basicStringConstant(imp.symbol, &string_constant);"
           in loop,
           "if (has_string_constant) memory_.write<uint32_t>(addr, string_constant);" in loop,
           loop.index("basicStringConstant(imp.symbol") < loop.index("named = byInspection(imp.symbol);")),
          (True, True, True))
    check("...says every C++ variable it left, after everything that binds one",
          loop.index("for (const std::string& symbol : unansweredCxxVariables()) {")
          > loop.index("std::vector<const Import*> empty_tables;"), True)
    check("IOS32_STRING_NPOS=0 is read once and is in the notes",
          ('getenv("IOS32_STRING_NPOS")' in bind,
           "`IOS32_STRING_NPOS=0`" in (ROOT / "docs" / "debugging.md").read_text()),
          (True, True))

    def f32(x: float) -> float:
        return struct.unpack("<f", struct.pack("<f", x))[0]

    def floats(label: str) -> tuple:
        # Nine significant digits round-trip through a float32 exactly, so
        # reading each one back through the same width is lossless and the
        # comparison is against the number itself rather than its spelling.
        return tuple(f32(float(w)) for w in printed(label).split())

    FLT_MAX = f32(3.4028234663852886e38)
    INF = float("inf")

    # CoreGraphics is linked here, so these two are the framework's own value
    # narrowed and nothing else.
    check("_CGRectNull is the guest's {{inf, inf}, {0, 0}}",
          floats("_CGRectNull"), (INF, INF, 0.0, 0.0))
    # QuartzCore's identity, sixteen floats on the guest's side -- the constant
    # 53 of the first corpus's 191 apps import.
    check("_CATransform3DIdentity is sixteen floats, the identity",
          floats("_CATransform3DIdentity"),
          tuple(1.0 if i % 5 == 0 else 0.0 for i in range(16)))
    # Constants that are the same bytes on both sides, compared with this
    # host's own copy: the IPv6 addresses, CoreMedia's ranges and timings,
    # and CFNetwork's error domains.
    same = dict(re.findall(r"(?m)^  (_\w+)\s{2,}(the host's bytes|DIFFERENT bytes|not exported here)$",
                           out))
    check("constants of the same width are the host's own bytes",
          sorted(k for k, v in same.items() if v != "the host's bytes"), [])
    check("...and all eight of them were asked", len(same), 8)
    check("_CGRectInfinite is the guest's CGFLOAT_MAX and not an infinity",
          floats("_CGRectInfinite"),
          (-FLT_MAX / 2, -FLT_MAX / 2, FLT_MAX, FLT_MAX))
    # And the doubles those were narrowed from are still what the expectation
    # was derived from. Asked of the framework directly, so the day Apple
    # changes one this says so instead of the arithmetic silently agreeing.
    cg = ctypes.CDLL("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics")
    host_rects = {}
    for name in ("CGRectNull", "CGRectInfinite"):
        host_rects[name] = tuple((ctypes.c_double * 4).in_dll(cg, name))
    check("this host's CGRectNull still reads {inf, inf, 0, 0}",
          host_rects["CGRectNull"], (INF, INF, 0.0, 0.0))
    check("this host's CGRectInfinite is still written in DBL_MAX",
          host_rects["CGRectInfinite"],
          (-sys.float_info.max / 2, -sys.float_info.max / 2,
           sys.float_info.max, sys.float_info.max))

    check("_UIFontWeightMedium, live out of UIFoundation",
          floats("_UIFontWeightMedium"), (f32(0.23),))
    check("_UIFontWeightBold, live out of UIFoundation",
          floats("_UIFontWeightBold"), (f32(0.4),))

    # Eight bytes on both sides, so the answer is the host's own word. -1 is
    # what NSURLSessionTransferSizeUnknown is, and the whole of what a guest
    # compares an expected content length against.
    check("_NSURLSessionTransferSizeUnknown is -1 in a full eight bytes",
          field(out, r"_NSURLSessionTransferSizeUnknown\s\s+(\d+)"),
          0xFFFFFFFFFFFFFFFF)
    foundation = ctypes.CDLL("/System/Library/Frameworks/Foundation.framework/Foundation")
    check("_NSFoundationVersionNumber is this host's, to the last bit",
          field(out, r"_NSFoundationVersionNumber\s\s+\d+  as a double (\S+)", float),
          ctypes.c_double.in_dll(foundation, "NSFoundationVersionNumber").value)

    # A Mac has no UIKit, and the right answer to a value nothing here knows is
    # the import trap that was already there.
    check("an absent UIKit leaves the struct alone",
          printed("_UIEdgeInsetsZero unasked"), "not exported here")
    check("an absent UIKit leaves the scalar alone",
          printed("_UIWindowLevelAlert unasked"), "not exported here")

    # Given UIKit's own doubles, what the guest reads back.
    check("_UIEdgeInsetsZero is four guest floats",
          floats("_UIEdgeInsetsZero"), (0.0, 0.0, 0.0, 0.0))
    check("_UIOffsetZero is two", floats("_UIOffsetZero"), (0.0, 0.0))
    check("_UILayoutFittingExpandedSize keeps its ten thousand",
          floats("_UILayoutFittingExpandedSize"), (10000.0, 10000.0))
    check("_UITableViewAutomaticDimension is -1 and not half of one",
          floats("_UITableViewAutomaticDimension"), (-1.0,))
    check("the three window levels",
          (floats("_UIWindowLevelNormal") + floats("_UIWindowLevelAlert")
           + floats("_UIWindowLevelStatusBar")),
          (0.0, 2000.0, 1000.0))
    check("_UIScrollViewDecelerationRateNormal rounds to a guest float",
          floats("_UIScrollViewDecelerationRateNormal"), (f32(0.998),))
    check("_UIAccessibilityTraitLink stays a whole uint64",
          field(out, r"_UIAccessibilityTraitLink\s\s+(\d+)"), 2)
    check("_UIAccessibilityScreenChangedNotification is a uint32 and not a string",
          field(out, r"_UIAccessibilityScreenChangedNotification\s\s+(\d+)"), 1000)
    # Measured with dlsym on the simulator: UIBackgroundTaskInvalid is 0, not
    # the NSUIntegerMax its name suggests. The second line is the sentinel it
    # is usually assumed to be, because truncating an NSUInteger is only
    # obviously right for a small one -- and the guest's own NSUIntegerMax is
    # four bytes of ones, which is exactly the low half of the host's.
    check("_UIBackgroundTaskInvalid is 0",
          field(out, r"_UIBackgroundTaskInvalid\s\s+(\d+)"), 0)
    check("an NSUInteger sentinel truncates to the guest's own",
          field(out, r"_UIBackgroundTaskInvalid were it NSUIntegerMax\s\s+(\d+)"),
          0xFFFFFFFF)

    # The last link, which every line above steps over: the address of what was
    # allocated is what the guest's own import site holds. A bind that wrote
    # the right bytes and then wrote the address nowhere passes all of the
    # above and leaves the guest reading a trap.
    #
    # The staged app imports none of the constants this covers, and CGRectZero
    # -- answered long before them and read in exactly the same way -- is what
    # makes the link checkable on a staged app at all. `m32run --dataconst` on
    # an image that imports one is where a new name appears at a site: an image
    # that reads CGRectNull has the inf at its site.
    def at_site(label: str) -> tuple:
        addr, _, values = printed(label).partition(" -> ")
        return (int(addr, 16) != 0, tuple(f32(float(w)) for w in values.split()))

    check("_CGRectZero reaches its import site", at_site("_CGRectZero"),
          (True, (0.0, 0.0, 0.0, 0.0)))
    check("_CGSizeZero reaches its import site", at_site("_CGSizeZero"),
          (True, (0.0, 0.0)))
    check("_CGPointZero reaches its import site", at_site("_CGPointZero"),
          (True, (0.0, 0.0)))


@tier("mac")
def check_constants_no_header_declares_are_written_here() -> None:
    """Two framework constants no header of today's declares are written down, not read by name.

    MapKit's MKCoordinateRegionInvalid and GLKit's GLKMatrix2Identity were read out of the host's
    frameworks with dlsym, like every constant of the same width beside them; but neither is in a
    header of the SDK, so the read asked the host for what it never published -- and today's GLKit
    does not export the second at all, so a guest that imports it was left an import trap. Both are
    written into the table of sized constants now (bindSizedConstant, writtenSizedConstant), and
    **m32run --written-constants** prints the bytes written.

    MapKit on a Mac exports the region, and it has to be the same thirty-two bytes, NaNs and all:
    {-180, -180} for the centre, kCLLocationCoordinate2DInvalid's, and two quiet NaNs for the
    span. GLKMatrix2Identity is exported by nothing here, so it is held to what the headers say it
    is: GLKMathTypes.h lays a GLKMatrix2 out as four floats, m00 m01 m10 m11, and
    GLKMatrix3GetMatrix2 (GLKMatrix3.h) takes m[0], m[1], m[3] and m[4] of a GLKMatrix3 -- which
    for GLKit's own GLKMatrix3Identity, read here, is the 2x2 identity. Where GLKit does export it,
    it is compared too.
    """
    print("\nconstants no header declares are written here")
    names = ["_MKCoordinateRegionInvalid", "_GLKMatrix2Identity", "_kCMTimeZero"]
    r = subprocess.run([str(M32RUN), "--written-constants", *names], capture_output=True,
                       text=True, timeout=30)
    check("m32run --written-constants answers", r.returncode, 0)
    said = dict(line.split("\t", 1) for line in r.stdout.splitlines() if "\t" in line)
    check("...and a constant the host still answers is not one of them",
          said.get("_kCMTimeZero"), "none")
    mapkit = ctypes.CDLL("/System/Library/Frameworks/MapKit.framework/MapKit")
    region = bytes((ctypes.c_uint8 * 32).in_dll(mapkit, "MKCoordinateRegionInvalid"))
    check("this host's MapKit holds {-180, -180} and two quiet NaNs",
          struct.unpack("<4Q", region),
          (0xC066800000000000, 0xC066800000000000, 0x7FF8000000000000, 0x7FF8000000000000))
    check("_MKCoordinateRegionInvalid is MapKit's own thirty-two bytes",
          said.get("_MKCoordinateRegionInvalid"), region.hex())
    glkit = ctypes.CDLL("/System/Library/Frameworks/GLKit.framework/GLKit")
    three = tuple((ctypes.c_float * 9).in_dll(glkit, "GLKMatrix3Identity"))
    two = struct.pack("<4f", three[0], three[1], three[3], three[4])
    check("GLKMatrix3GetMatrix2 of GLKit's GLKMatrix3Identity is the 2x2 identity",
          struct.unpack("<4f", two), (1.0, 0.0, 0.0, 1.0))
    check("_GLKMatrix2Identity is that", said.get("_GLKMatrix2Identity"), two.hex())
    try:
        exported = bytes((ctypes.c_uint8 * 16).in_dll(glkit, "GLKMatrix2Identity"))
    except ValueError:
        exported = None
    if exported is not None:
        check("...and GLKit's own, where it exports one", said.get("_GLKMatrix2Identity"),
              exported.hex())
    # And that the bind writes these and asks the host for nothing, by its text: the bind itself
    # is reached only through a staged image's imports (check_sized_constants, local).
    src = read_source("core/src/bridge/objc_bridge.mm")
    bind = src[src.index("uint32_t ObjCBridge::bindSizedConstant(const std::string& symbol,"):]
    bind = bind[:bind.index("\n}\n")]
    check("the bind takes a written value before it asks dlsym",
          bind.index("if (!host) host = c->written;")
          < bind.index("if (!host) host = dlsym(RTLD_DEFAULT, c->symbol + 1);"), True)


@tier("mac")
def check_the_cf_hashes_are_corefoundations_own() -> None:
    """CFHashBytes and CFStringHashCString are computed here, and agree with CoreFoundation's.

    The bridge answered a guest's call of either by finding CoreFoundation's own with dlsym and
    calling it: both are exported, but declared only in CoreFoundation's private headers. A guest
    may keep what a hash answers -- a table of its own laid out by it, a value written to a file --
    so the bridge's own (core/include/ios32/cf_hash.h, CoreFoundation's published algorithm) has
    to be the same number, narrowed to the guest's 32 bits, to the bit. **m32run --cf-hash** asks
    both of the same bytes: none, short runs and long ones, lengths either side of 96 (past which
    the string hash reads only its first, middle and last 32) and of 80, ASCII text, any bytes,
    bytes with the top bit set, and each byte above 0x7F alone.

    What CFStringHashCString makes of a byte above 0x7F depends on the process's system encoding,
    which CoreFoundation reads from __CF_USER_TEXT_ENCODING as it starts: the byte's character in
    an encoding it converts by its own table (MacRoman, for one), the byte itself in the rest
    (MacJapanese, UTF-8). So this runs once as the process is, and once with each encoding
    CFStringGetListOfAvailableEncodings names as the system encoding; the ones CoreFoundation will
    not take for one leave it at MacRoman, which is said rather than counted.
    """
    print("\nthe CF hashes agree with CoreFoundation's own")

    def asked(env: dict | None = None) -> tuple[str, dict]:
        r = subprocess.run([str(M32RUN), "--cf-hash"], capture_output=True, text=True, timeout=30,
                           env=env)
        rows = dict(line.split("\t", 1) for line in r.stdout.splitlines() if "\t" in line)
        return rows.get("system encoding", "?"), rows

    def all_agree(rows: dict) -> bool:
        tallies = [rows.get(k, "0/1").split("/") for k in
                   ("CFHashBytes", "CFStringHashCString", "...each byte above 0x7F alone")]
        return all(a == b and int(a) > 0 for a, b in tallies)

    _, own = asked()
    check("as the process is: every hash agrees",
          [own.get(k) for k in ("CFHashBytes", "CFStringHashCString",
                                "...each byte above 0x7F alone")],
          ["185/185", "185/185", "128/128"])
    listed = subprocess.run([str(M32RUN), "--cf-hash", "list"], capture_output=True, text=True,
                            timeout=30).stdout.split()
    check("CoreFoundation lists the encodings it has", len(listed) > 50, True)
    env = {k: v for k, v in os.environ.items() if k != "__CF_USER_TEXT_ENCODING"}
    took, disagreed = [], []
    for encoding in listed:
        env["__CF_USER_TEXT_ENCODING"] = f"{os.getuid():#x}:{encoding}:0"
        system, rows = asked(env)
        if int(system, 16) != int(encoding, 16):
            continue
        took.append(int(encoding, 16))
        if not all_agree(rows):
            disagreed.append((encoding, rows))
    # MacRoman, MacJapanese, MacCyrillic, the four single byte encodings CoreFoundation keeps
    # out of its own table, ASCII and UTF-8: the cases cf_hash.h tells apart.
    check("each of the encodings cf_hash.h tells apart was taken as the system encoding",
          sorted({0x0, 0x1, 0x7, 0x15, 0x21, 0x22, 0x26, 0x600, 0x08000100} - set(took)), [])
    check("...and with every encoding taken, every hash agrees", disagreed, [])
    print(f"  {len(took)} of {len(listed)} encodings were taken as the system encoding")
    # Held by its text as well, because the answers above are the same either way: what this
    # replaced is how the bridge reached them.
    cg = read_source("core/src/bridge/cg_bridge.mm")
    arm = cg[cg.index('    if (sym == "_CFHashBytes" || sym == "_CFStringHashCString") {'):]
    arm = arm[:arm.index("        return true;\n    }")]
    check("the bridge answers both with cf_hash.h and finds neither by name",
          ("ios32::cfStringHashCString(bytes, n)" in arm, "ios32::cfHashBytes(bytes, n)" in arm,
           "dlsym" in arm),
          (True, True, False))


def _own_answers(mode: str) -> dict[str, str]:
    """What `m32run --dh` or `--nfc` printed, a row a label: "agreed/asked" for each tally, a count
    for each "...of them" line. A row "declined" or a differing case is said on lines of its own."""
    r = subprocess.run([str(M32RUN), mode], capture_output=True, text=True, timeout=600)
    if r.returncode != 0:
        print(r.stdout[-2000:], r.stderr[-2000:])
    for line in r.stdout.splitlines():
        if line.startswith("  ") or line.startswith("declined"):
            print(" ", line.strip())
    return dict(line.split("\t", 1) for line in r.stdout.splitlines() if "\t" in line and not line.startswith(" "))


def _all_agreed(rows: dict[str, str], labels: dict[str, int]) -> list[tuple[str, str]]:
    """The tallies of `labels` that did not agree in every case they asked, or asked fewer than the
    number beside each."""
    wrong = []
    for label, least in labels.items():
        agreed, _, asked = rows.get(label, "0/0").partition("/")
        if agreed != asked or int(asked or 0) < least:
            wrong.append((label, rows.get(label, "missing")))
    return wrong


@tier("mac")
def check_commoncryptos_diffie_hellman_is_answered_here() -> None:
    """CCDHCreate and its three companions are answered by the bridge, as CommonCrypto answers them.

    The bridge opened CommonCrypto and called its Diffie-Hellman by name: no header of the SDK
    declares it. Today's CommonCrypto exports the four functions and no group -- the guest's
    kCCDHRFC3526Group5 was read as nought, and every CCDHCreate answered NULL -- and its CCDHCreate
    takes the number 1 for RFC 3526's 1536-bit group. The bridge now answers all four itself: the
    group is a token of its own, and the arithmetic is rust/crates/ios32-dh's. **m32run --dh** calls
    them as a guest does and holds what they answer to CommonCrypto's own, which it opens: keys
    made by each and exchanged both ways, whose secrets have to be the same bytes and the same
    length; the shape of a public key; and each argument CommonCrypto refuses or measures -- a null
    one, buffers of every size around 192 bytes, a peer's key of no bytes, 0, 1, p - 2, p - 1, p,
    p + 1, longer than the prime with and without leading zeros, and a key before any is made --
    by what each returns, what length it writes and whether it writes the buffer.
    """
    print("\nCommonCrypto's Diffie-Hellman is answered by the bridge, as CommonCrypto answers it")
    rows = _own_answers("--dh")
    check("CommonCrypto's own is there to compare with", rows.get("CommonCrypto's own"), None)
    check("every tally agrees in every case",
          _all_agreed(rows, {"CCDHCreate answers a key for the group, and none for anything else": 1,
                             "a secret is the same, made from either side": 400,
                             "a public key is the prime's 192 bytes, as CommonCrypto's is": 400,
                             "what CCDHGenerateKey and CCDHComputeKey return and write, case by case": 39,
                             "a released key is no key": 1}), [])
    print(f"  secrets shorter than 192 bytes among the exchanges: "
          f"{rows.get('...of them, secrets shorter than 192 bytes', '?')}")
    # Held by its text as well, because the answers above are the same either way: what this
    # replaced is how the bridge reached them.
    libc = read_source("core/src/bridge/libc_bridge.mm")
    arm = libc[libc.index('    if (sym == "_CCDHCreate" || sym == "_CCDHRelease"'):]
    arm = arm[:arm.index("    // ---- the one-app stretch of libc")]
    bind = read_source("core/src/bridge/objc_bridge.mm")
    check("the bridge answers them with the Rust core and opens no CommonCrypto for them",
          ("ios32_dh_shared_secret(" in arm, "ios32_dh_public_key(" in arm, "dlopen" in arm, "dlsym" in arm,
           "if (dh_group) memory_.write<uint32_t>(addr, opaqueHandle(LibcBridge::dhGroupToken()));" in bind,
           "kCCDHRFC3526Group5\")" in bind),
          (True, True, False, False, True, False))


@tier("mac")
def check_icus_nfc_is_answered_with_published_calls() -> None:
    """unorm2_getNFCInstance and its three companions are answered with what the SDK publishes.

    The bridge looked up ICU's unorm2 functions by name and called them; unorm2.h is not one of the
    SDK's headers. It answers them now with CFStringTransform's "Any-NFC" -- ICU's normaliser,
    reached through Core Foundation's public call, where CFStringNormalize leaves a precomposed
    Hangul syllable and a following jamo apart and does not know Unicode 16's compositions -- and
    with the properties uchar.h publishes (u_getCombiningClass, u_getIntPropertyValue,
    u_hasBinaryProperty), from which the boundary before a character and ICU's quick-check scan
    are worked out as ICU works them out of its own data. **m32run --nfc** calls them as a guest
    does and holds what they answer to ICU's own unorm2, handed the strings as the bridge used to
    hand them: every code point alone (lone surrogates among them) and the numbers either side of
    the code points; 200,000 strings made of every character that is not inert under some form,
    letters that compose, Hangul's jamo and syllables, kana and their voicing marks, the scripts
    that reorder or join, emoji and their joiners and lone surrogates; and destinations of every
    size around the result, none, a status that is already a failure or a warning, a string the
    guest terminated and no string. A destination is held up to the result's terminator, and that
    the bridge wrote nothing past it: ICU works in the destination itself where the string fits in
    it and may leave there what it made on the way, which is no part of its answer. Past an
    overflow the length and the status are held, and that the bridge wrote nothing, where ICU may
    leave a part of its result.
    """
    print("\nICU's NFC is answered with published calls, as ICU answers it")
    rows = _own_answers("--nfc")
    check("ICU's own is there to compare with", rows.get("ICU's own"), None)
    check("every tally agrees in every case",
          _all_agreed(rows, {"unorm2_getNFCInstance answers an instance, and none past a failure": 1,
                             "unorm2_hasBoundaryBefore, every code point and the numbers past them": 0x110000 + 6,
                             "unorm2_normalize, every code point alone": 0x110000,
                             "unorm2_spanQuickCheckYes, every code point alone": 0x110000,
                             "unorm2_normalize, strings of what normalisation acts on": 200000,
                             "unorm2_spanQuickCheckYes, the same strings": 200000,
                             "unorm2_normalize and unorm2_spanQuickCheckYes, argument by argument": 100000}), [])
    print(f"  overflows compared: {rows.get('...of them, overflows', '?')}, of which ICU wrote part of its "
          f"result into {rows.get('...of those, where ICU wrote part of its result', '?')}")
    print(f"  results compared in full: {rows.get('results compared in full', '?')}, past whose terminator ICU "
          f"left what it made on the way in "
          f"{rows.get('...of them, where ICU left what it made on the way past the terminator', '?')}")
    icu = read_source("core/src/bridge/libc_bridge.mm")
    arms = icu[icu.index('    if (sym == "_unorm2_getNFCInstance") {'):]
    arms = arms[:arms.index("    // A second expression of the same pattern, with no text set: its own")]
    check("the bridge answers them with icunfc and asks ICU for none of unorm2",
          ("icunfc::normalize(" in arms, "icunfc::spanQuickCheckYes(" in arms, "icunfc::boundaryBefore(" in arms,
           "unorm2_" in re.sub(r'sym == "_unorm2_\w+"', "", arms)),
          (True, True, True, False))
    helpers = icu[icu.index("namespace icunfc {"):icu.index("}  // namespace icunfc")]
    check("...and icunfc asks ICU only for what uchar.h publishes",
          sorted(set(re.findall(r'icuEntry\("(\w+)"\)', helpers))),
          ["u_getCombiningClass", "u_getIntPropertyValue", "u_hasBinaryProperty"])


@tier("local")
def check_libm() -> None:
    """The maths shims, answered through the registers a guest really uses.

    A libm entry point the bridge does not answer is not a wrong number, it is
    a dead guest thread: a Mono worker stops mid-run on `no bridge for _exp2`,
    and the six checked here are what remained when one guest's imports were
    diffed against the bridge's list. Each is called the way the guest calls it
    -- a double split across r0 and r1, a float in r0 alone, modf's integral
    part written back through a pointer, and div's whole answer written through
    the address the caller passes ahead of its arguments -- because an answer
    arrived at through the wrong registers reads exactly like a missing shim
    until something audible depends on it. The arguments are chosen so every
    answer is one a person can check: exp2(10) is 1024, asin(1/2) is pi/6, and
    rint(2.5) is 2 rather than 3, which is the half-to-even rule the C library
    follows and a hand-rolled round would not.
    """
    print("\nlibm shims")
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--libm"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --libm failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    for sym, want in (("_exp2", "1024.000000"), ("_rint", "2.000000"),
                      ("_log2", "3.000000"), ("_asinf", "0.523599"),
                      ("_log2f", "3.000000"), ("_truncf", "-2.000000")):
        check(sym, field(out, rf"{sym} = (\S+)", str), want)
    # A float's integral part is four bytes. A shim that writes the eight a
    # double needs reaches past the caller's variable into whatever follows it.
    modff = re.search(r"_modff = (\S+), whole (\S+), guard (\w+)", out)
    check("_modff splits the value and stays inside four bytes",
          modff and modff.groups(), ("-0.750000", "-2.000000", "intact"))
    # div_t is a struct of two words, so it comes back through the address the
    # caller passes in r0, ahead of the numerator and the divisor -- not in r0
    # and r1. The shim had it the other way round, read the address as the
    # numerator, and left the caller's div_t as stack garbage. Mono builds the
    # deadline of every timed wait out of two of these (_wapi_calc_timeout), so
    # a hundred-millisecond poll in mono_thread_suspend_all_other_threads came
    # out sixty-eight years long and -applicationWillTerminate: never returned.
    # 7 / -2 is -3 remainder 1: C truncates toward zero, and the sign of the
    # remainder follows the numerator.
    for sym in ("_div", "_ldiv"):
        got = re.search(rf"{sym}\(7, -2\) = quot (-?\d+) rem (-?\d+), r0 (.+?), "
                        r"guard (\w+)", out)
        check(f"{sym} answers through the caller's div_t",
              got and got.groups(), ("-3", "1", "the caller's buffer", "intact"))


@tier("local")
def check_digests() -> None:
    """The incremental CommonCrypto shims, against a frame shaped like a caller's.

    CC_SHA1_Final(md, ctx) does not lead with its context the way Init and
    Update do, and taking the first argument as the context for all three fed
    the host's crypto library the caller's twenty-byte digest buffer to
    finalise into. That writes a whole context there -- past the buffer, into
    whatever the caller spilled behind it -- and answers with a digest that was
    never written. So this checks both halves: the published "abc" vectors, and
    that nothing past the digest moved.
    """
    print("\ncommoncrypto digests")
    r = subprocess.run(
        [str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--digest"],
        capture_output=True, text=True,
    )
    if r.returncode != 0:
        raise SystemExit(f"m32run --digest failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    want = {
        "MD5": "900150983cd24fb0d6963f7d28e17f72",
        "SHA1": "a9993e364706816aba3e25717850c26c9cd0d89d",
        "SHA256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    }
    got = {algo: (digest, guard) for algo, digest, guard in
           re.findall(r'(\w+)\("abc"\) = ([0-9a-f]+), guard (\w+)', out)}
    for algo, digest in want.items():
        answer, guard = got.get(algo, ("missing", "missing"))
        check(f'{algo} of "abc"', answer, digest)
        check(f"{algo} leaves the caller's frame alone", guard, "intact")


@tier("local")
def check_most_significant_word_multiplies() -> None:
    """SMMLS and the rounding forms are lowered and compute what the ARM ARM says.

    Only SMMUL and SMMLA were lowered. A guest whose mixer has an SMMLS in
    the function that draws its frame had the record UNSUPPORTED, and
    stopped the first time it played a sound. The R forms are the same family,
    and an app that uses one is as likely as not to use the others.
    """
    print("\nmost-significant-word multiplies")
    import capstone as cs  # noqa: PLC0415
    from tools.m32 import ir as irmod  # noqa: PLC0415
    md = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_THUMB)
    md.detail = True
    # smmls r1, r2, r1, r3 -- as a guest's mixer has it.
    instruction = next(iter(md.disasm(bytes.fromhex("62fb0131"), 0x1000)))
    rec = irmod.lower(instruction, True)
    check("smmls lowers to SMMLS with ra in rs",
          (instruction.mnemonic, rec.op == irmod.OP["SMMLS"], rec.rd, rec.rn, rec.rm, rec.rs),
          ("smmls", True, 1, 2, 1, 3))
    out = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--dsp"],
                         capture_output=True, text=True).stdout
    out = re.sub(r"\033\[[0-9;]*m", "", out)
    got = dict(re.findall(r"^  (\S.*?)\s\s+= (0x[0-9a-f]+|0)$", out, re.M))
    check("each form computes its top word",
          {k: v for k, v in got.items() if k.startswith("smm")},
          {"smmul 0x40000000*3": "0", "smmulr 0x40000000*3": "0x1",
           "smmla +5": "0x5", "smmlar +5": "0x6",
           "smmls 5-": "0x4", "smmlsr 5-": "0x4",
           "smmls 0-(-2*min)": "0xffffffff"})
    # The rest of SMLAxy, B the low halfword and T the high: an armv6 guest with
    # an SMLABT stops on it otherwise.
    arm = cs.Cs(cs.CS_ARCH_ARM, cs.CS_MODE_ARM)
    arm.detail = True
    instruction = next(iter(arm.disasm(bytes.fromhex("c20100e1"), 0x1000)))  # smlabt r0, r2, r1, r0
    rec = irmod.lower(instruction, False)
    check("smlabt lowers to SMLABT with ra in rs",
          (instruction.mnemonic, rec.op == irmod.OP["SMLABT"], rec.rd, rec.rn, rec.rm, rec.rs),
          ("smlabt", True, 0, 2, 1, 0))
    three = ("smlabt 3*7+100", "smlatb 5*2+100", "smlatt 5*7+100", "smlatt -1*3")
    check("...and the three compute their halves",
          {k: got.get(k) for k in three},
          {"smlabt 3*7+100": "0x79", "smlatb 5*2+100": "0x6e",
           "smlatt 5*7+100": "0x87", "smlatt -1*3": "0xfffffffd"})
    # And the rest of the family, taken whole rather than one at a time: a
    # guest's mixer uses SMLAWB as well.
    check("...and the word-by-halfword, dual and 64-bit forms compute theirs",
          {k: v for k, v in got.items()
           if k.startswith(("smulw", "smlaw", "smuad", "smusd", "smlsd", "smlaltt"))},
          {"smulwb 0x40000*3": "0xc", "smulwt 0x40000*7": "0x1c",
           "smlawb +100": "0x70", "smlawt -1*0x40000+100": "0x60",
           "smuad 3*2+5*7": "0x29", "smuadx 3*7+5*2": "0x1f",
           "smusd 3*2-5*7": "0xffffffe3", "smlsdx 3*7-5*2+100": "0x6f"})
    wide = re.search(r"^  smlaltt carries\s+= (\S+)$", out, re.M)
    check("...and the 64-bit one carries into its high word",
          wide and wide.group(1), "0x1:0x22")
    # The doubleword exclusive pair, which IL2CPP's 64-bit Interlocked
    # operations are built on: unlowered, an IL2CPP guest stops on an LDREXD at
    # launch.
    instruction = next(iter(md.disasm(bytes.fromhex("d9e87f23"), 0x1000)))  # ldrexd r2, r3, [r9]
    rec = irmod.lower(instruction, True)
    check("ldrexd lowers with its second register in rs",
          (instruction.mnemonic, rec.op == irmod.OP["LDREXD"], rec.rd, rec.rs, rec.rn),
          ("ldrexd", True, 2, 3, 9))
    instruction = next(iter(md.disasm(bytes.fromhex("c9e87c01"), 0x1000)))  # strexd r12, r0, r1, [r9]
    rec = irmod.lower(instruction, True)
    check("...and strexd with its status in rd and its pair in rm and rs",
          (instruction.mnemonic, rec.op == irmod.OP["STREXD"], rec.rd, rec.rm, rec.rs, rec.rn),
          ("strexd", True, 12, 0, 1, 9))
    check("...and the pair reads, stores through its reservation and fails without one",
          ("ldrexd reads 0x11223344:0x55667788" in out,
           "strexd stores with status 0, leaving 0xbbbbaaaa0000" in out,
           "strexd without a reservation: status 1" in out),
          (True, True, True))
    # TPIDRURO: `mrc p15, 0, Rt, c13, c0, 3`, the thread's TSD array, which
    # Unity's IL2CPP reads to reach a pthread key without the call. Three IL2CPP
    # guests stopped on it before their delegate ran. TPIDRURW beside it, c13 c0
    # 2, is the thread's word an iPhone 5 lets a program read and write
    # (check_the_processor_answers_as_the_iphone_did); every other coprocessor
    # read -- MIDR's here -- is one the device raises SIGILL for, and stays
    # unsupported.
    instruction = next(iter(md.disasm(bytes.fromhex("1dee702f"), 0x1000)))  # mrc p15,0,r2,c13,c0,3
    rec = irmod.lower(instruction, True)
    check("mrc of TPIDRURO lowers with its destination in rd",
          (instruction.mnemonic, rec.op == irmod.OP["MRC_TPIDRURO"], rec.rd), ("mrc", True, 2))
    instruction = next(iter(md.disasm(bytes.fromhex("1dee500f"), 0x1000)))  # mrc p15,0,r0,c13,c0,2
    rec = irmod.lower(instruction, True)
    check("...and of TPIDRURW likewise",
          (rec.op == irmod.OP["MRC_TPIDRURW"], rec.rd), (True, 0))
    instruction = next(iter(md.disasm(bytes.fromhex("10ee100f"), 0x1000)))  # mrc p15,0,r0,c0,c0,0
    check("...and any other mrc does not",
          irmod.lower(instruction, True).op == irmod.OP["UNSUPPORTED"], True)
    check("...and reads the array pthread_setspecific writes, and back",
          ("tpidruro names an array: yes" in out,
           "slot 0 is the thread's own block: yes" in out,
           "setspecific's value is at the key's slot: 0xc0ffee" in out,
           "getspecific reads the slot: 0xbeef" in out,
           "a deleted key's slot is cleared: 0" in out),
          (True,) * 5)
    # MRS and MSR of APSR: clang spills NZCV across a split 64-bit compare,
    # and a guest compiled that way stops on `mrs r0, apsr` where it is not
    # lowered.
    instruction = next(iter(md.disasm(bytes.fromhex("eff30080"), 0x1000)))  # mrs r0, apsr
    rec = irmod.lower(instruction, True)
    check("mrs of APSR lowers with its destination in rd",
          (instruction.mnemonic, rec.op == irmod.OP["MRS"], rec.rd), ("mrs", True, 0))
    instruction = next(iter(md.disasm(bytes.fromhex("80f30088"), 0x1000)))  # msr apsr_nzcvq, r0
    rec = irmod.lower(instruction, True)
    check("...and msr apsr_nzcvq with its source in rm, writing the flags",
          (instruction.mnemonic, rec.op == irmod.OP["MSR"], rec.rm, rec.extra & 1), ("msr", True, 0, 1))
    instruction = next(iter(md.disasm(bytes.fromhex("80f30084"), 0x1000)))  # msr apsr_g, r0
    check("...and msr apsr_g writing none of them",
          irmod.lower(instruction, True).extra & 1, 0)
    # With the user mode below them, 0x10 in the low five bits, as an iPhone 5 reads APSR.
    check("...and they move NZCV out and back",
          ("mrs reads n.c. as 0xa0000010" in out,
           "msr nzcvq writes nzcv 0110" in out,
           "msr g leaves nzcv 0110" in out),
          (True, True, True))
    # SSAT and USAT: the shifted rm clamped to `imm` bits. IL2CPP colour code
    # packs channels with `usat r0, #4, r0`.
    check("...and SSAT and USAT clamp",
          {k: v for k, v in got.items() if "sat" in k},
          {"usat4 300": "0xf", "usat4 -5": "0", "usat8 200": "0xc8",
           "ssat8 300": "0x7f", "ssat8 -300": "0xffffff80", "ssat16 -5": "0xfffffffb",
           "ssat32 min": "0x80000000", "ssat8 0x7f00 asr 8": "0x7f"})
    # An inline `svc #0x80` with r12 = SYS_ptrace: a guest's PT_DENY_ATTACH.
    # Answered as success; an unknown call still stops.
    svcs = dict(re.findall(r"^  (svc \S+)\s+(.*)$", out, re.M))
    check("...and an inline ptrace trap answers success, an unknown one stops",
          (svcs.get("svc ptrace"), svcs.get("svc unknown", "").startswith("not run")),
          ("= 0 c0", True))
    # An inline kill(): the kernel reads the signal first, so a number that is
    # no signal is EINVAL with the carry set, whoever it was for. A guest that
    # makes it with a pointer for the signal after a shader failed to link
    # went on from the error on a device; stopped, its thread was gone.
    kills = dict(re.findall(r"^  (svckill \S.*?)\s\s+(\S.*)$", out, re.M))
    check("...and an inline kill with no signal in it answers EINVAL and goes on",
          (kills.get("svckill no signal"), kills.get("svckill signal 32"),
           kills.get("svckill other, no signal")),
          ("= 0x16 c1", "= 0x16 c1", "= 0x16 c1"))
    check("...signal 0 finds this process and no other, which is not its to signal",
          (kills.get("svckill signal 0"), kills.get("svckill signal 0, pid 0"),
           kills.get("svckill signal 0, other"), kills.get("svckill other")),
          ("= 0 c0", "= 0 c0", "= 0x3 c1", "= 0x1 c1"))
    check("...and a real signal sent to itself still stops the run",
          kills.get("svckill itself"), "not run")
    kill = read_source("core/src/interpreter/host_record.cpp")
    kill = kill[kill.index("case 37: {  // SYS_kill"):]
    kill = kill[:kill.index("case 24:  // SYS_getuid")]
    check("...the signal read before the pid, as the kernel reads it",
          kill.index("if (sig < 0 || sig >= 32) answer = 22;")
          < kill.index("else if (sig == 0) answer = mine ? 0 : 3;")
          < kill.index("else if (!mine) answer = 1;") < kill.index("else break;"), True)
    # A guest may make sysctl(KERN_PROC_PID) inline for P_TRACED.
    check("...and an inline sysctl of its own process answers a zero kinfo_proc",
          (field(out, r"svc sysctl own proc\s+(.+)", str), field(out, r"svc sysctl other\s+(.+)", str)),
          ("= 0 c0, 492 bytes, all zero", "0x2 c1"))
    # PKHTB: a guest packs halfwords with `pkhtb r0, r2, r5, asr #8` as it
    # draws, and unlowered the frame stops on it.
    check("...and PKHTB packs the top half over the shifted bottom",
          {k: v for k, v in got.items() if k.startswith("pkhtb")},
          {"pkhtb asr 8": "0x1234bbcc", "pkhtb asr 16": "0x12348000",
           "pkhtb no shift": "0x1234ffff"})
    # ARMv6's parallel adds and subtracts and SEL. RVCT's strlen is
    # `uadd8 ip, r3, r6; sel ip, r7, r6`: the bytes of "CB\0A" leave GE 1011
    # and SEL marks the zero with 0xff. And APSR.Q, which the register file
    # keeps beside GE and the probe clears before each: QADD and QDSUB set it
    # where they saturate, as an iPhone 5's do, and no parallel form sets it,
    # QADD8 and UQSUB16 that clamp included.
    want_par = {"uadd8 strlen": "= 0x40ff4142 ge b q 0", "sel strlen": "= 0xff0000 ge b q 0",
                 "uadd8 carries": "= 0x1000100 ge 5 q 0", "sel by those": "= 0x11bb33dd ge 5 q 0",
                 "usub8 borrows": "= 0xff000102 ge 7 q 0", "sasx": "= 0x60001 ge f q 0",
                 "ssub16 negative": "= 0xffff0002 ge 3 q 0", "uqsub16 clamps": "= 0x2 ge 3 q 0",
                 "qadd8 clamps": "= 0x7f80027f ge 3 q 0", "shadd16 halves": "= 0xffff0001 ge 3 q 0",
                 "uhsax": "= 0x10004 ge 3 q 0", "usad8": "= 0x8 ge 3 q 0", "usada8 +100": "= 0x6c ge 3 q 0",
                 "qadd saturates": "= 0x7fffffff ge 3 q 1",
                 "qdsub doubles first": "= 0x80000001 ge 3 q 1"}
    check("...and the parallel adds and subtracts set GE, and SEL reads it",
          dict(re.findall(r"^  (\S.*?)\s\s+(= \S+ ge \S+ q \d)$", out, re.M)), want_par)
    # MRS reads GE in 19:16, Q in 27 and the user mode's 0x10 in 4:0; MSR APSR_g writes GE, and
    # APSR_nzcvq writes Q and leaves GE.
    check("...and MRS and MSR APSR_g carry GE in bits 19:16",
          ("mrs reads ge 5 as 0x50010, msr g writes ge a" in out,
           "mrs reads ge 5 and q as 0x8050010, msr nzcvq writes q 0 and leaves ge 5" in out), (True, True))
    # UMAAL: IL2CPP code has `umaal r4, r2, r1, r3`. Both accumulators are added
    # unsigned, and the largest inputs fill the 64 bits exactly.
    umaals = dict(re.findall(r"^  (umaal \S+)\s+(.*)$", out, re.M))
    check("...and UMAAL adds both halves to the product",
          umaals, {"umaal small": "= 0:0x17",
                   "umaal largest": "= 0xffffffff:0xffffffff"})
    # The same bytes through the C++ lowering, which is what a device runs. An
    # image build sets the two against each other only on what the staged
    # apps contain, and none of them contains any of these.
    def both(hexbytes: str, thumb: bool) -> tuple[str, str]:
        mode = cs.CS_MODE_THUMB if thumb else cs.CS_MODE_ARM
        dis = cs.Cs(cs.CS_ARCH_ARM, mode)
        dis.detail = True
        r = irmod.lower(next(iter(dis.disasm(bytes.fromhex(hexbytes), 0x1000))), thumb)
        py = (f"op {r.op} rd {r.rd} rn {r.rn} rm {r.rm} rs {r.rs} imm {r.imm:#x} "
              f"shift {r.shift_type}/{r.shift_amt} flags {r.flags:#x}")
        cxx = subprocess.run([str(M32RUN), "--lower-bytes", hexbytes,
                              "thumb" if thumb else "arm"],
                             capture_output=True, text=True).stdout.strip()
        return cxx, py
    for hexbytes, thumb, what in (("1dee702f", True, "mrc TPIDRURO"),
                                  ("1dee500f", True, "mrc TPIDRURW"),
                                  ("700f1dee", False, "ARM mrc TPIDRURO"),
                                  ("d9e87f23", True, "ldrexd"),
                                  ("c9e87c01", True, "strexd"),
                                  ("c20100e1", False, "smlabt"),
                                  ("863923e1", False, "ARM smlawb"),
                                  ("e10220e1", False, "ARM smulwt"),
                                  ("31f200e7", False, "ARM smuadx"),
                                  ("513200e7", False, "ARM smlsd"),
                                  ("a20341e1", False, "ARM smlaltb"),
                                  ("720341e7", False, "ARM smlsldx"),
                                  ("36fb0933", True, "smlawb"),
                                  ("31fb12f0", True, "smulwt"),
                                  ("c2fbc301", True, "smlald"),
                                  ("84f30400", True, "usat"),
                                  ("0af30802", True, "ssat"),
                                  ("5104a7e6", False, "ARM ssat with asr"),
                                  ("c2ea2520", True, "pkhtb"),
                                  ("550482e6", False, "ARM pkhtb"),
                                  ("e1fb6342", True, "umaal"),
                                  ("914342e0", False, "ARM umaal"),
                                  ("920f51e6", False, "ARM uadd8"),
                                  ("b20f81e6", False, "ARM sel"),
                                  ("113280e7", False, "ARM usada8"),
                                  ("510062e1", False, "ARM qdsub"),
                                  ("720f51e6", False, "ARM usub16"),
                                  ("81fa42f0", True, "uadd8"),
                                  ("a1fa82f0", True, "sel"),
                                  ("71fb02f0", True, "usad8"),
                                  ("82fa91f0", True, "qdadd"),
                                  ("faeecc7a", True, "vcvt.f32.s32 s15, s15, #8"),
                                  ("cc0abaee", False, "ARM vcvt.f32.s32 #8"),
                                  ("ef0abeee", False, "ARM vcvt.s32.f32 #1"),
                                  ("cc0bbbee", False, "ARM vcvt.f64.u32 #8")):
        cxx, py = both(hexbytes, thumb)
        check(f"the C++ lowers {what} as the Python does", cxx, py)
    # And run: the scalar fixed-point VCVT, which only had a vector op, so that
    # `vcvt.f32.s32 s15, s15, #8` stopped a guest on "SIMD not lowered".
    blob = bytearray(_s3e_code_macho(mod_init=0x1900))
    struct.pack_into("<I", blob, blob.index(b"s3e_code") + 36, 0x30)
    blob[0x900:0x930] = b"\0" * 0x30
    blob[0x900:0x924] = bytes.fromhex(
        "10402de9"      # 0x1900 push {r4, lr}
        "030ca0e3"      # 0x1904 mov r0, #0x300
        "100a00ee"      # 0x1908 vmov s0, r0
        "cc0abaee"      # 0x190c vcvt.f32.s32 s0, s0, #8   -> 3.0
        "ef0abeee"      # 0x1910 vcvt.s32.f32 s0, s0, #1   -> 6
        "100a10ee"      # 0x1914 vmov r0, s0
        "060050e3"      # 0x1918 cmp r0, #6
        "1080bd08"      # 0x191c popeq {r4, pc}
        "f000f0e7")     # 0x1920 udf
    with tempfile.TemporaryDirectory() as tmp:
        src, img = Path(tmp) / "fix.bin", Path(tmp) / "fix.i32"
        src.write_bytes(bytes(blob))
        built = subprocess.run([str(M32RUN), "--build-image", str(src), str(img)],
                               capture_output=True, text=True)
        ran = subprocess.run([str(M32RUN), str(img), "--classes", "0", "--no-bridge"],
                             capture_output=True, text=True)
        out = re.sub(r"\033\[[0-9;]*m", "", ran.stdout + ran.stderr)
        m = re.search(r"\[ 0\] 0x00001900  (\S.*?)\s{2,}", out)
        check("...and a scalar fixed-point VCVT scales by its fraction bits both ways",
              (built.returncode, m.group(1) if m else out[-300:]), (0, "returned"))


@tier("local")
def check_survey_gaps() -> None:
    """The imports the compatibility survey found unanswered, now answered.

    tools/compat/static_survey.py ranked every import nothing answered by how
    many of the first corpus's 191 apps need it, and they are being closed in
    that order. m32run --survey calls each one the way a guest does and prints
    what came back, read at the guest's widths.
    """
    print("\nsurvey gaps")
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--survey"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"m32run --survey failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)
    check("...nothing in it was declined", re.findall(r"(?m)^  (\S+)\s+declined", out), [])

    def printed(label: str) -> str:
        return field(out, rf"(?m)^  {re.escape(label)}\s\s+(.*?)\s*$", str)

    def ints(label: str) -> list[int]:
        return [int(w) for w in printed(label).split()]

    # 2009-02-13 23:31:30 UTC: the nine fields, then tm_gmtoff; tm_zone names the zone.
    feb13 = [30, 31, 23, 13, 1, 109, 5, 43, 0, 0]
    check("gmtime_r writes the caller's cell and answers it",
          (printed("gmtime_r answers its cell"), ints("gmtime_r fields"), printed("gmtime_r's zone")),
          ("512", feb13, "UTC"))
    check("...answers NULL with no cell to write", printed("gmtime_r with no cell"), "-1")
    check("...and reads time_t as the signed long it is on the guest",
          ints("gmtime_r of a day before 1970"), [0, 0, 0, 31, 11, 69])
    check("localtime_r is the same conversion in the local zone",
          (printed("localtime_r answers its cell"), ints("localtime_r fields"), printed("localtime_r's zone")),
          ("512", feb13, "UTC"))
    # The guest's libc and the Mac's step rand_r the same way.
    import ctypes
    state = ctypes.c_uint(1)
    first = ctypes.CDLL(None).rand_r(ctypes.byref(state))
    check("rand_r steps the caller's own state, as the guest's libc did",
          (printed("rand_r from 1"), printed("rand_r's state after"),
           printed("rand_r with no state")),
          (str(first), str(ctypes.c_int(state.value).value), "0"))

    # The small libc ones.
    def says(*labels: str) -> list[str]:
        return [printed(k) for k in labels]
    check("getgid and getegid are mobile's group",
          says("getgid", "getegid"), ["501", "501"])
    check("getlogin is mobile, and fnmatch matches by the shell's rules",
          says("getlogin", "fnmatch(*.png, a.png)", "fnmatch(*.png, a.jpg)"),
          ["mobile", "0", "1"])
    check("mbstowcs counts as the C locale does, a character a byte",
          says("mbstowcs(nihongo) count"), ["6"])
    check("wmemcmp compares four-byte characters",
          says("wmemcmp(abcd, abce, 3)", "wmemcmp(abcd, abce, 4) < 0"), ["0", "1"])
    check("OSAtomicAdd64 carries into the high word",
          says("OSAtomicAdd64(1) over 0xffffffff"), ["4294967296"])
    # GCC's out-of-line __sync builtins, which one engine counts its
    # references with: fetch_and_op answers before, op_and_fetch after, a failed
    # bool cas 0, a val cas the old value, test_and_set the old value.
    check("the __sync builtins answer the value each form promises",
          says("__sync_4 fetch_and_add, add_and_fetch, failed bool cas, val cas, "
               "test_and_set, final"), ["10 20 0 20 7 3"])
    # 0x11223344: byte 1 |= 0x80 -> 0x1122b344; the high half - 0x22 ->
    # 0x1100b344; byte 0 released -> 0x1100b300.
    check("...and the narrow ones change only their own bytes",
          says("__sync_1 and _2 on their own bytes"), ["0x1100b300"])
    # NORMAL when fresh, RECURSIVE once set, and EINVAL -- 22, as the result --
    # for a type there is no such thing as.
    check("a mutex attribute keeps its type",
          says("mutexattr type fresh, after settype(RECURSIVE), settype(7)"), ["0 2 22"])
    check("swprintf formats into wide characters",
          says("swprintf(n=%d, 42) length", "swprintf's text"), ["4", "n=42"])
    check("zError names zlib's codes", says("zError(-3)"), ["data error"])
    check("__mulodi4 multiplies and says when it overflowed",
          says("__mulodi4 6*7, then 2^62*4"), ["42 0 1"])
    check("ether_ntoa spells an address the way BSD does",
          says("ether_ntoa"), ["0:1b:63:aa:f:ff"])
    check("alGetString answers the implementation's strings and error names",
          says("alGetString(AL_VERSION)", "alGetString(AL_INVALID_ENUM)"), ["1.1", "Invalid Enum"])
    # An iPhone 5 on iOS 9.0.2 (tools/devprobe's fw.openal.alGetString), and
    # macOS 26.7's framework: an enum there is no string for is a null, and
    # AL_INVALID_ENUM for the next alGetError, which the AL bridge answers.
    check("...and an enum there is no string for, a null and AL_INVALID_ENUM, once",
          says("alGetString(0x1234), alGetError twice"), ["null 0xa002 0"])
    # Apple's OpenAL's own, measured through the bridge on macOS 26.7 -- but
    # for the vendor, an iPhone 5's on iOS 9.0.2 (macOS's is "Apple Computer
    # Inc.") -- and the extension lists the engine backend's
    # alIsExtensionPresent and alcIsExtensionPresent answer from: a guest
    # reads the same names it is told are there. AL_EXTENSIONS was empty while
    # the framework answered AL_EXT_OFFSET present.
    al_ext = ("AL_EXT_OFFSET AL_EXT_LINEAR_DISTANCE AL_EXT_EXPONENT_DISTANCE AL_EXT_float32 "
              "AL_EXT_STATIC_BUFFER AL_EXT_SOURCE_NOTIFICATIONS AL_EXT_SOURCE_SPATIALIZATION")
    alc_ext = ("ALC_EXT_CAPTURE ALC_ENUMERATION_EXT ALC_EXT_MAC_OSX ALC_EXT_ASA ALC_EXT_ASA_DISTORTION "
               "ALC_EXT_ASA_ROGER_BEEP")
    eng = read_source("core/src/al_engine.mm")
    lists = [re.sub(r'"\s*"', "", m) for m in re.findall(r'constexpr const char kAlc?Extensions\[\] =\s*"(.*?)";', eng, re.S)]
    check("...the framework's vendor, renderer and extensions, the lists the engine answers from",
          says("alGetString(AL_VENDOR), (AL_RENDERER)", "alGetString(AL_EXTENSIONS)", "alcGetString(ALC_EXTENSIONS)")
          + lists,
          ["Apple Inc., Software", al_ext, alc_ext, al_ext, alc_ext])
    # An iPhone 5 on iOS 9 (tools/devprobe, fw.openal.alcGetString.noDevice):
    # the device is "Default Audio Device", and there is no extension list
    # without a device -- a null, where a list was answered all the same.
    check("...the default device's name is iOS's, and no device has no extension list",
          says("alcGetString(ALC_DEFAULT_DEVICE_SPECIFIER)", "alcGetString(ALC_EXTENSIONS) of no device"),
          ["Default Audio Device", "null"])
    check("SCErrorString(0) is Success!, and getchar is EOF",
          says("SCErrorString(0)", "getchar at no console is EOF"), ["Success!", "1"])
    check("stpcpy answers the terminator and swab swaps pairs",
          says("stpcpy answers the terminator", "swab of abcdef"), ["3", "badcfe"])
    check("mbrtowc and mbsrtowcs convert by the C locale's one byte, one character",
          says("mbrtowc of x", "mbrtowc's character", "mbsrtowcs of hi", "mbsrtowcs leaves no source"),
          ["1", "120", "2", "0"])
    check("putenv's string becomes the variable getenv answers",
          says("getenv after putenv"), ["yes"])
    check("__atomic_compare_exchange fails, updates expected, then succeeds",
          says("__atomic_compare_exchange miss, hit, value"), ["0 1 9"])
    check("OSAtomicEnqueue and Dequeue are a LIFO that empties to null",
          says("OSAtomicDequeue is last in, first out", "OSAtomicDequeue of none"), ["1", "0"])
    check("valloc is page aligned; __fpclassify, __isnanf and cabsf answer",
          says("valloc is page aligned", "__fpclassify(1.0) is FP_NORMAL", "__isnanf(nan)", "cabsf(3, 4)"),
          ["1", "4", "1", "1084227584"])
    check("getrlimit reads the limits; argc is the one launched; bootstrap_look_up is refused",
          says("getrlimit(NOFILE)", "its soft limit is set", "argc", "bootstrap_look_up is refused"),
          ["0", "1", "1", "1102"])
    check("nftw stops with the callback's answer, else walks to the end",
          says("nftw stops with the callback's answer", "nftw walks to the end"), ["1", "0"])
    check("tmpnam names something not yet there; getipnodebyname answers localhost",
          says("tmpnam names something not yet there", "getipnodebyname(localhost)"), ["1", "4 127.1"])
    check("OpenAL's global state reads back in every type: inverse distance clamped, 343.3, 1",
          says("an AL context is current", "alGetInteger(AL_DISTANCE_MODEL)",
               "alGetFloat(AL_SPEED_OF_SOUND) x10", "alGetDouble(AL_DOPPLER_FACTOR) is one"),
          ["1", "53250", "3433", "1"])
    # Two alSourcef calls come before the device is opened. What they raised
    # was the answer to the first alGetError of the context made afterwards
    # (40964, AL_INVALID_OPERATION, on this host), and an engine that asks
    # after its first alGenBuffers gave up its audio there.
    check("an AL error raised with no context is not the first context's",
          printed("alGetError in a first context"), "0")
    al = read_source("core/src/bridge/al_bridge.mm")
    made = al[al.index('if (sym == "_alcMakeContextCurrent") {'):]
    made = made[:made.index("\n    }\n")]
    check("...dropped where a context becomes current, the library's own copy read out too",
          ("if (made && now && !carried) {" in made,
           "if (held_error_ && held_without_context_) {" in made,
           "if (ALenum left = AL_GetError())" in made,
           'getenv("IOS32_AL_NO_CONTEXT_ERROR")' in made,
           "held_without_context_ = AL_cGetCurrentContext() == nullptr;" in al),
          (True, True, True, True, True))
    check("...and the switch is documented",
          "`IOS32_AL_NO_CONTEXT_ERROR=0`" in (ROOT / "docs/debugging.md").read_text(), True)
    check("alSourceiv and alSource3i arrive in order and read back",
          says("alSourceiv then alGetSourceiv", "alSource3i then alGetSource3f"), ["1", "1 2 3"])
    check("alSourcePlayv and alSourceStopv reach every name: AL_PLAYING, then AL_STOPPED",
          says("alSourcePlayv: the second's state", "alSourceStopv: the second's state",
               "no AL error on the way"), ["4114", "4116", "0"])
    # A failed decode handed to alBufferData is OpenAL's AL_INVALID_VALUE
    # (0xa003) for the next alGetError, not the end of the guest's call: a
    # loader that did not check stopped half way through its loading phase.
    check("alBufferData of nothing is refused with AL_INVALID_VALUE",
          printed("alBufferData of nothing is AL_INVALID_VALUE"), str(0xA003))
    # alcGetProcAddress answers a trap for a name OpenAL has, so that the call
    # comes back to the bridge under it, and NULL for one it could not have:
    # the library's lookup is a list of its own entry points. A trap for a
    # string of one control character was an import nobody could answer, and
    # the thread that called it through its own null check stopped there.
    check("alcGetProcAddress answers a name OpenAL has, and NULL for one it could not",
          says("alcGetProcAddress of an extension", "...of a control character",
               "...of another library's", "...of nothing"), ["1", "0", "0", "0"])
    check("an AL error the bridge read on the way in is the guest's next alGetError, once",
          says("alGetError after a bad name and one call more", "...and asked again"),
          ["40961", "0"])
    # alcMakeContextCurrent with a word that is no context: one engine hands
    # over the context it draws with after every frame. Translated to the
    # null it has no pointer for, that was "no context current", granted (1),
    # and the next alSourceStop raised an error; so did every call after it.
    # Refused, the context stays, ALC_INVALID_CONTEXT (0xa002) is the next
    # alcGetError's answer and only that one's, and the source stops.
    check("alcMakeContextCurrent of what is no context is refused, the current one left current",
          says("alcMakeContextCurrent(a stranger)", "...the context still current",
               "...alcGetError after it, twice", "...a source stopped after it"),
          ["0", "1", f"{0xA002} 0", "0"])
    check("...and so is the device's own token, and a context that was destroyed",
          says("alcMakeContextCurrent(the device)", "alcMakeContextCurrent(one destroyed)"),
          [f"0 1 {0xA002}", f"0 1 {0xA002}"])
    check("...with no AL error of their own; and no token at all still makes none current",
          says("no AL error from the refusals", "alcMakeContextCurrent(none)"), ["0", "1 0"])
    # alcDestroyContext of one context of two, a source in each. The destroy
    # makes the context current to delete its sources, and asked there about
    # every source this side knew: the other context's are no sources in it,
    # so they were forgotten and AL_INVALID_NAME (40961) was the guest's next
    # alGetError -- the row above read 40961 for the context it destroys. The
    # source made in the other context (1), the context that stays still
    # current (1), nothing from AL or ALC; its source a source that plays
    # (AL_PLAYING, 4114); the destroyed one's gone.
    check("alcDestroyContext takes the context's own sources and leaves no error behind",
          says("alcDestroyContext of another context", "...the source of the one that stays",
               "...and the source of the one destroyed"),
          ["1 1 0 0", "1 4114 0", "0"])
    # The framework faults when it is handed a context a second time, or one
    # that went with its device: which contexts are live is this side's record.
    # Nothing changes, ALC_INVALID_CONTEXT is the next alcGetError and only
    # that one, and AL has nothing; the close answers 1.
    check("...and a context destroyed twice, or after its device was closed, is no context",
          says("a second alcDestroyContext of it", "alcDestroyContext after its device"),
          [f"1 {0xA002} 0 0", f"1 {0xA002}"])
    check("alcGetString's device list ends in two nulls",
          says("alcGetString's device list ends twice"), ["1"])
    # Measured with the framework's output capturer, not read back: a zero
    # handed to Apple's OpenAL as it is is refused without an error and the
    # listener plays on at the thousandth before it (a guest heard through a
    # muted crawl; CocosDenshion's mute).
    check("a listener gain of zero is silence the framework renders, and reads back as zero",
          says("a listener gain of a thousandth is heard", "...and one of zero after it is not",
               "...and reads back as the zero it was"),
          ["1", "1", "0"])
    # The framework's alIsSource raises AL_INVALID_NAME for a deleted name, and
    # the bridge asks it after every delete to keep its books; that error was
    # the guest's next alGetError (SoundEngine asserts on one).
    check("a delete that went through leaves no error, and one of nothing is still AL_INVALID_NAME",
          says("no AL error from the gains", "...and a delete of no source is the guest's error"),
          ["0", "40961"])
    check("NSDecimal's arithmetic is Foundation's own over the guest's twenty bytes",
          says("NSDecimalAdd", "15 + 2.5", "15 / 2.5", "2.5 ^ 2", "2.5 x 10^-1",
               "NSDecimalCompare(15, 2.5)", "NSDecimalDivide by zero"),
          ["0", "17.5", "6", "6.25", "0.25", "1", "4"])
    check("an audio sample buffer's list is the guest's shape, its bytes in the guest's heap",
          says("CMAudioFormatDescriptionCreate", "GetAudioBufferList's size, asked first",
               "...is one buffer's worth", "GetAudioBufferList", "its list: n, channels, bytes, data",
               "too small a list is refused", "GetSampleTimingInfoArray", "...entries"),
          ["0", "0", "16", "0", "1 2 400 1..143 1", "-12737", "0", "1"])
    check("IOKit as a sandboxed app finds it: a master port, a dictionary, nothing matching",
          says("IOMasterPort", "IOServiceMatching makes a dictionary", "IOServiceGetMatchingServices",
               "...and nothing matches"), ["0", "1", "0", "0"])
    check("ICU's properties and a locale's case mapping are ICU's own",
          says("u_charDirection of alef is R or AL", "u_getIntPropertyValue(a, UCHAR_SCRIPT) is Latin",
               "u_toupper(a)", "u_strToUpper in Turkish: length", "...its first is a dotted capital I"),
          ["1", "25", "65", "8", "1"])
    check("the caption style is the person's, its behavior written back",
          says("caption size is positive", "...and its behavior was written", "caption colour is a colour"),
          ["1", "1", "1"])
    check("a shared preferences domain is under the mobile user's Preferences",
          says("CPCopySharedResourcesPreferencesDomainForDomain"),
          ["/var/mobile/Library/Preferences/com.apple.springboard"])
    check("an IOSurface's mirror is written back on unlock and read again on a lock",
          says("IOSurfaceCreate", "IOSurfaceGetAllocSize covers it", "IOSurfaceLock", "IOSurfaceUnlock",
               "a read-only lock sees the write"), ["1", "1", "0", "0", "1"])
    check("a proxy auto-configuration is answered through the guest's callback, from its loop",
          says("CFNetworkExecuteProxyAutoConfigurationURL gives a source",
               "...whose callback ran with the guest's info"), ["1", "answered"])
    check("the C locale's wide conversions: one byte each, and a number read to where it stops",
          says("wcrtomb(A)", "wcrtomb of a wide one fails", "wctob(0x3042) is EOF", "wcstod(2.5e3x)",
               "...stops at the x", "wcstof(2.5e3x)"), ["1", "1", "1", "2500", "5", "2500"])
    check("bzip2 decompresses through the guest's own bz_stream, across two calls",
          says("BZ2_bzDecompressInit", "BZ2_bzDecompress twice: rc, rc, total, same", "BZ2_bzDecompressEnd"),
          ["0", "0 4 200 1", "0"])
    check("MapKit's union passes over the null rect; points per metre at the equator",
          says("MKMapRectUnion(null, r)", "MKMapPointsPerMeterAtLatitude(0) x1000"), ["10 20 30 40", "6698"])
    check("GLKMatrix4Invert inverts a scale and a translation and says it could",
          says("GLKMatrix4Invert: diagonal, translation, ok"), ["0.5 0.25 0.125 -0.5 -0.5 -0.375 1"])
    check("os_log makes a log and keeps debug off",
          says("os_log_create", "os_log_type_enabled(debug)"), ["1", "0"])
    check("ICU's word breaks and a regex clone are ICU's own",
          says("ubrk word breaks: following 0, 2; preceding 5", "uregex_clone answers a second handle"),
          ["2 3 3", "1"])
    check("CFURLComponents' character sets are Foundation's URL sets",
          says("URLHostAllowedCharacterSet keeps a and drops /"), ["1"])
    check("vImageBuffer_Init makes the guest's buffer out of its own heap",
          says("vImageBuffer_Init: rc, h, w, rowBytes>=16, in the heap"), ["0 2 4 1 1"])
    check("getc_unlocked's inline count lands in the handle page and every character reaches __srget",
          says("getc_unlocked through __srget"), ["hi -1 0"])
    check("SHA-512 runs incrementally over the guest's context",
          says("SHA-512(abc) begins"), ["ddaf35a1"])
    check("a 64-bit compare-and-swap, the mach calendar clock, memset_pattern4",
          says("OSAtomicCompareAndSwap64 miss, hit, value", "clock_get_time(CALENDAR) is now",
               "memset_pattern4 over ten"), ["0 1 9", "1", "1 1 2"])
    check("btowc widens a byte to itself and EOF to WEOF, as ctype<wchar_t>'s widen table needs",
          says("btowc(A)", "btowc(0xe9)", "btowc(EOF) is WEOF"), ["65", "233", "1"])
    check("the mach calendar clock tells its resolution and its lack of an alarm, as the kernel does",
          says("clock_get_attributes: res kr ns, alarm kr ns, count 0 kr"), ["0 1000 0 0 5"])
    check("a DNS answer parses into the guest's ns_msg and ns_rr",
          says("ns_initparse", "...id and answer count", "ns_parserr(answer, 0)", "...name, type, ttl, address"),
          ["0", "4660 1", "0", "a 1 60 10.7"])
    check("vDSP splits, joins and finds the largest through the guest's split complex",
          says("vDSP_ctoz: re[0..1], im[0..1]", "vDSP_ztoc gives them back", "vDSP_maxvi: value, index"),
          ["0 2 1 3", "1", "99 5"])
    check("a libxml2 document is walked by the guest through its mirror, and XPath answers mirrors",
          says("xml mirror: root, child, its text, next", "xmlGetProp(root, x)", "xmlNodeGetContent(second b)",
               "xpath //b: count, second is the mirror", "xpath count(//b)", "xmlAddChild: the mirror's last is it",
               "xmlStrlen(four)"),
          ["a b hi b 1", "1", "yo", "2 1", "2", "1", "4"])
    check("CoreMIDI is reached", says("MIDIGetNumberOfDestinations answers"), ["1"])
    check("dlsym answers a function a bridge answers with its trap, and nothing else",
          says("dlsym of a bridged function is its trap", "dlsym of an unknown one is still null"), ["1", "0"])
    # A guest string is read to the end of its region, not to 4096 bytes.
    check("the string shims read a guest string past 4096 bytes",
          says("strstr finds a needle past 4096 bytes", "strchr finds a byte past 4096 bytes",
               "strcpy copies a string past 4096 bytes whole",
               "strdup copies a string past 4096 bytes whole"), ["1", "1", "1", "1"])
    # The variable, not the slot that points at it: the guest's own code
    # dereferences the slot twice, and RegexKitLite's dlsym once.
    check("...and a constant the image imports with the variable it was bound to",
          says("dlsym of an imported constant is its variable"), ["1"])
    check("a system framework opened by path answers its functions through the bridges",
          says("dlopen of a system framework by path answers",
               "dlsym from it of a function the host has is its trap",
               "dlsym from it of an unknown one is null",
               "dlopen of a path outside /System/Library still fails"), ["1", "1", "0", "0"])
    # MonoTouch's ObjCRuntime binds sel_registerName from /usr/lib/libobjc.dylib
    # by path; a MonoTouch guest stops at launch when that open fails.
    check("...and a system library under /usr/lib the same way",
          says("dlopen of /usr/lib/libobjc.dylib answers",
               "...and sel_registerName from it is its trap"), ["1", "1"])
    # Mono's [DllImport("sqlite3")] tries libsqlite3.dylib by its leaf name,
    # which dyld finds in /usr/lib; not found, the launch throws
    # DllNotFoundException.
    check("...and a /usr/lib library by its leaf name, but not one the system lacks",
          says("dlopen of a /usr/lib library by its leaf name answers",
               "...and sqlite3_open_v2 from it is its trap",
               "...but a leaf name the system lacks still fails"), ["1", "1", "0"])
    # The Facebook SDK resolves ACAccountStore by its symbol.
    check("...and a framework class by its symbol with the class",
          says("dlsym of a class symbol is the class objc_getClass gives",
               "...and of a class nobody has, null"), ["1", "0"])
    # A guest may retry an fopen for as long as errno reads 0 after it.
    check("a failed fopen sets the guest's errno",
          says("a failed fopen answers null with ENOENT (2) in errno"), ["2"])
    # A guest that reads a line until EOF or '\n' from the null a failed
    # fopen answered was handed NULs for ever: getc answered 0.
    unissued = ("getc of a stream never issued", "...fgetc of one",
                "...feof of one is set", "...ferror of one is set", "...fgets of one",
                "...fseek of one", "...ftell of one", "...ungetc to one",
                "...fclose of one", "...and errno after them",
                "...a handle that is not null either",
                "...but fflush(NULL) is every stream")
    check("a stream nobody opened is at its end, not a source of NULs",
          says(*unissued),
          ["-1", "-1", "1", "1", "0", "-1", "-1", "-1", "-1", "9", "-1", "0"])
    import os
    off = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--survey"],
                         capture_output=True, text=True,
                         env={**os.environ, "IOS32_UNISSUED_STREAM_EOF": "0"})
    off_out = re.sub(r"\033\[[0-9;]*m", "", off.stdout + off.stderr)
    check("IOS32_UNISSUED_STREAM_EOF=0: a character read from one is a NUL, as it was",
          [field(off_out, rf"(?m)^  {re.escape(label)}\s\s+(.*?)\s*$", str)
           for label in unissued],
          ["0", "0", "0", "0", "0", "0", "-1", "0", "0", "0", "0", "0"])
    stdio = read_source("core/src/bridge/libc_bridge.mm")
    check("IOS32_UNISSUED_STREAM_EOF=0 is read once and is in the notes",
          ('getenv("IOS32_UNISSUED_STREAM_EOF")' in stdio,
           "`IOS32_UNISSUED_STREAM_EOF=0`" in (ROOT / "docs" / "debugging.md").read_text()),
          (True, True))
    # A length read one word past the end of a guest's own offset table is
    # a negative number on one run and a heap pointer on the next; the
    # device's fread stops at the end of the file either way, and so does the
    # bridge's. The probe's file is 64 bytes and its count 0 - 0x1000.
    check("fread past the end of a file and of guest memory answers the file's bytes",
          says("fread of a count past the file and the memory answers the file's bytes",
               "...the last of them arrived, and nothing after it",
               "...but more in the file than the memory can take is refused"),
          ["64", "1", "1"])
    # A runtime's own directory walker calls readdir's old system call, into a
    # small buffer, until it answers 0. A device answered NULL for the base
    # with -1, after reading the block.
    check("getdirentries packs the kernel's records and goes on from the last call to 0",
          says("getdirentries names, sorted", "...a directory's type and a file's",
               "...every record whole, at the old layout", "...and the call after the last block",
               "...seeking to a block's base reads it again"),
          [". .. a.rms bb ccc sub", "4 8", "1", "0", "1"])
    check("...and refuses a base it cannot write and a buffer with no room, as the kernel does",
          says("...with no base to write, EFAULT (14)", "...with no room for a record, EINVAL (22)"),
          ["-1 14", "-1 22"])
    # 0x00400000 is FE_UPWARD and 0x10 FE_INEXACT; num prints decimal.
    check("<fenv.h> saves, restores and reports on the guest's own FPSCR",
          says("fesetround(FE_UPWARD) answers", "fegetround after it",
               "fegetenv saved the mode",
               "fesetenv of the default puts round-to-nearest back",
               "fesetenv of the saved one restores upward",
               "fetestexcept sees a raised FE_INEXACT", "and feclearexcept clears it"),
          ["0", "4194304", "4194304", "0", "4194304", "16", "0"])
    check("the wide stdio round-trips Japanese through a file, and scans and reads at once",
          says("swprintf keeps the yen sign", "fwprintf writes six characters",
               "fgetws reads it back as characters", "swscanf reads two numbers",
               "aio_read is done when it returns", "aio_return says how much it read",
               "...and it read the file"),
          ["1", "6", "1", "1", "0", "4", "1"])
    # A guest may stamp its log with wcsftime as it launches, and stops there
    # when it has no bridge.
    check("wcsftime answers strftime's text as wide characters",
          says("wcsftime of %Y-%m-%d", "...as wide characters", "...and none into too little room"),
          ["10", "1", "0"])
    check("fgetwc reads a character at a time, multi-byte ones whole, then WEOF",
          says("fgetwc reads the fifth character whole", "...and WEOF at the end",
               "fputwc answers the character it wrote", "...and fgetwc reads it back"),
          ["1", "1", "1", "1"])
    check("DNS-SD browses on the daemon, and a TXT record is read where it lies",
          says("DNSServiceBrowse answers", "...with a socket to select on", "TXTRecordGetCount",
               "TXTRecordGetItemAtIndex(1) is x, one byte, in the record",
               "TXTRecordGetValuePtr(a) points at bcd"),
          ["0", "1", "2", "1", "1"])
    check("a CFNetService copies, its TXT record round-trips, and a stream pair reaches it",
          says("CFNetServiceCreateCopy keeps the name", "a TXT dictionary comes back from its data",
               "CFStreamCreatePairWithSocketToNetService hands out both streams"),
          ["1", "1", "1"])
    # A guest may watch its peers' TXT records. A monitor on no run loop starts
    # synchronously and would wait inside the bridge for ever.
    check("a CFNetServiceMonitor is made, refused a start off any run loop, and starts on one",
          says("CFNetServiceMonitorCreate makes a monitor", "CFNetServiceMonitorStart off any run loop",
               "...and on one"),
          ["1", "0", "1"])
    # A guest may dlsym SCDynamicStoreCreate; what is in the store here is the
    # Mac's own network, so there is none.
    check("the dynamic store is answered as one that could not be opened",
          says("SCDynamicStoreCreate answers with no store",
               "...and a value read from none is NULL"),
          ["1", "1"])
    check("integer powers, the key manager, the C-locale multibyte calls, isfinitef and the 64-bit step",
          says("__powisf2(2, -2) is a quarter", "__powidf2(3, 3) is 27", "keymgr keeps a pointer by key",
               "wctomb(A) is one byte, wctomb(a hiragana) is refused",
               "wcsrtombs converts two and leaves src null", "__isfinitef(inf) is 0",
               "OSAtomicIncrement64 carries into the high word"),
          ["1", "1", "1", "1", "1", "0", "1"])
    # RFC 1319's and RFC 1320's own test vectors.
    check("CC_MD2 and CC_MD4 hash as the RFCs say",
          (field(out, r"CC_MD2\(abc\) = ([0-9a-f]+)", str), field(out, r"CC_MD4\(abc\) = ([0-9a-f]+)", str)),
          ("da853b0d3f88d99b30283a69e6ded6bb", "a448017aaf21d8525fc10ae87aa6729d"))
    check("ecvt gives the digits and where the point goes",
          field(out, r'ecvt\(3\.14159, 3\) = "([^"]*)" decpt (-?\d+)', str), "314")
    check("CoreFoundation's no-copy constructors lend the guest's bytes rather than taking them",
          says("CFDataCreateWithBytesNoCopy over guest bytes", "CFStringCreateWithCStringNoCopy over guest bytes",
               "...and released without the host freeing them"),
          ["1", "1", "1"])
    # A dictionary's two callbacks arguments decide its two sides apart:
    # a cache may keep plain structs under string keys, and CFType value
    # callbacks would retain one and take the launcher down.
    check("a dictionary's keys and values are objects or plain words as its callbacks say",
          says("a dictionary of plain values keeps the guest's word",
               "...and one of plain keys too", "...and the CFType one still holds objects"),
          ["1", "1", "1"])
    # A guest's map may keep its values with value callbacks of its own,
    # [value retain] and [value release]; unrun, each value dies the moment
    # the code that made it lets go, and the launch stops on a send to a
    # dead one.
    check("...and a guest's own value retain and release are run, the retain's answer kept",
          says("a guest's own value retain is run and its answer kept"), ["1"])
    # A guest may append a plist's dictionaries onto an array whose callbacks
    # are its own (a CFRetain thunk). Appended whole, the array keeps host
    # addresses, the guest reads back their low halves, and the next
    # CFDictionaryGetValue dies in CoreFoundation's type check.
    check("an array's values cross one at a time, appended arrays too, through a guest's own retain",
          says("an object array appended to a plain one arrives as the guest's handles",
               "...and into one with a guest's own retain, through it"), ["1", "1"])
    check("...and a copy is the kind of container its source was, a copy of nothing refused",
          says("a copy of a plain array is plain too",
               "a copy of nothing is refused, and an object array still copied"), ["1", "1"])
    check("...and a set runs a guest's own retain and release too",
          says("a set with a guest's own retain holds what it answers, and empties"), ["1"])
    # A text layout may read one past each line break; 32-bit CF read on, a
    # tagged-pointer string here raised and ended the session.
    check("a string read past its end answers U+0000 rather than raising",
          says("a character past a string's end is nothing, and a run past it ends in nothing"), ["1"])
    # An engine compared a line key with no string in it: CoreFoundation read
    # the null's isa and the launcher went with it.
    check("...and a null string compares as the empty one",
          says("a null string compares as the empty one"), ["1"])
    # A guest can be handed an NSMutableDictionary where a plain-keyed one had
    # been, and the address would still say "plain keys".
    check("...and a plain container is forgotten when it goes",
          says("...and a plain container is forgotten when it goes"), ["1"])
    # AFNetworking wraps a certificate as CFArrayCreate(NULL, &cert, 1, NULL)
    # and hands it to SecTrustCreateWithCertificates, which read the handle in
    # it as a certificate and took the launcher down.
    check("a plain array of handles reaches a framework as its objects, and nothing else changes",
          says("a plain array of handles reaches a framework as its objects",
               "...and one of anything else as it is"), ["1", "1"])
    marshal = read_source("core/include/ios32/generated_marshal.h")
    # Not every CoreFoundation call, as it was: one that reads an array as its
    # contents (CFStringCreateByCombiningStrings) was handed the guest's words.
    # m32run --gen joins such an array.
    check("...for every generated call but CoreFoundation's own container calls",
          ("if (an_object) p = const_cast<void*>(f.objectsIfPlain(p));" in marshal,
           "if (!objc_.anyPlainContainers() || actsOnTheContainer(symbol_)) return p;"
           in marshal,
           'for (const char* family : {"Array", "Dictionary", "Set", "Bag"}) {' in marshal,
           'strncmp(symbol_, "_CF", 3) == 0' in marshal),
          (True, True, True, False))
    # The standard callbacks are zeroed cells after the bind, so they are told
    # by address; the staged app imports none of them, so this is read off the
    # source.
    cg = read_source("core/src/bridge/cg_bridge.mm")
    fn = cg[cg.index("auto holdsObjects = [&](uint32_t cb, std::initializer_list<const char*> standard) {"):]
    fn = fn[:fn.index("\n    };\n")]
    check("...the standard callbacks known by the address they were bound at",
          "if (objc.boundDataSymbolAddress(name) == cb) return true;" in fn
          and "if (retain || uint64_t(cb) + 20 > memory.regionEnd(cb)) return Loader::isTrap(retain);"
          in fn, True)
    # And a struct with no retain whose copyDescription or equal is the
    # framework's: ownership handed over, of objects. RegexKitLite's capture
    # arrays are made that way; held as plain words, a host copy of one retained
    # a guest address and ended the launcher.
    check("...and one with no retain but CFEqual or CFCopyDescription holds objects",
          ("return Loader::isTrap(memory.read<uint32_t>(cb + 12)) ||" in fn,
           "Loader::isTrap(memory.read<uint32_t>(cb + 16));" in fn,
           says("an array handed its values' ownership holds them as objects")),
          (True, True, ["1"]))
    check("...and every CF collection reads its callbacks that way",
          cg.count("holdsObjects(a.u(), {") + cg.count("holdsObjects(\n            a.u(), {")
          + cg.count("holdsObjects(value_callbacks, {") + cg.count("holdsObjects(callbacks, {"), 6)
    check("hstrerror names the resolver's error",
          field(out, r'hstrerror\(HOST_NOT_FOUND\) = "([^"]*)"', str), "Unknown host")
    check("tsearch, tfind and tdelete keep a tree in the guest's heap with the guest's comparison",
          says("tfind(x) is the node keyed x", "tfind(q) is null", "tdelete(c) answers", "...and c is gone"),
          ["x", "0", "1", "0"])
    check("mergesort is stable over elements compared where they lie",
          says("mergesort, stable"), ["apple fig fig* kiwi pear"])
    check("fls, a 64-bit arithmetic shift, lldiv and strtoumax",
          says("fls(0x90), __ashrdi3(-64, 3)", "lldiv(17, 5)", "strtoumax of 2^64-1 fills both halves"),
          ["8 4294967288 -8", "3 2", "1"])
    check("wide search and conversion: wcsstr and wcstol",
          says("wcsstr finds wor at 6", "wcstol(-42x)"), ["6", "-42"])
    # mach_wait_until, a sleep to a deadline in mach_absolute_time's ticks: one
    # already past is KERN_SUCCESS at once. It was an import trap.
    check("mach_wait_until answers KERN_SUCCESS",
          says("mach_wait_until(1)"), ["0"])
    # The long long forms answer in r0 and r1, and say where they stopped.
    check("...and wcstoull and wcstoll past 32 bits",
          says("wcstoull(2^64-1), chars read", "wcstoll(-5000000000)"),
          ["ffffffffffffffff 20", "-5000000000"])
    check("bzip2 compresses and decompresses through the guest's streams",
          says("bzip2 round trip: rc, rc, out, same"), ["4 4 100 1"])
    check("ICU composes to NFC and splits a mixed paragraph into its runs",
          says("unorm2_normalize(e + acute)", "ubidi_countRuns over ab + two Hebrew"), ["1 00e9", "2"])
    check("the push parser builds a document the guest finds at myDoc, and enters its SAX table",
          says("xmlParseChunk, whole and terminated", "push parser: wellFormed, root",
               "SAX startElement ran with the user data"), ["0", "1 r", "started"])
    check("xmlTextWriter writes the guest's document to a file",
          says("xmlTextWriter wrote"), ['<a k="v">hi</a>'])
    check("the reader over a document by pointer answers its attributes",
          says("reader: first attribute's local name", "reader: GetAttribute(b)"), ["b", "1"])
    check("JavaScriptCore evaluates a script and calls a function made from source",
          says("JSEvaluateScript(6 * 7), its type", "JSObjectCallAsFunction(a + 1, 42)"), ["42 3", "43"])
    check("simd's inverses read and write the guest's padded columns",
          says("__invert_f2(diag 2, 4)", "__invert_f3(diag 2, 2, 8)"), ["0.5 0 0 0.25", "0.5 0.5 0.125"])
    check("fts walks preorder, file, postorder through mirrored entries",
          says("fts: name:info below the root"), ["d:1 f:8 d:6"])
    check("glob finds what matches, sorted, into a glob_t the guest frees",
          says("glob *.txt", "glob's count", "glob's first"), ["0", "2", "a.txt"])
    check("scandir sorts by alphasort, answered by name",
          says("scandir with alphasort"), [".,..,a.txt,b.txt,c.dat"])
    check("basename and dirname by BSD's rules, into storage of their own",
          says("basename of /a/b/c.txt/", "dirname of /a/b/c.txt", "basename of nothing"),
          ["c.txt", "/a/b", "."])
    check("strnlen stops at the bound or the terminator",
          says("strnlen of hello, at most 3", "strnlen of hello, at most 10"), ["3", "5"])
    check("umask is the guest's own, starting at 022",
          says("umask's first answer", "umask's second answer"), [str(0o22), str(0o77)])
    check("realpath canonicalises into a buffer it allocates",
          printed("realpath of /tmp/../tmp"), "/private/tmp")
    # The host's ticks in the host's timebase, so a guest converting
    # CVGetCurrentHostTime or an AudioTimeStamp's mHostTime gets it right.
    check("mach_absolute_time is the host's clock in the host's timebase",
          printed("mach_timebase_info is the host's, and mach_absolute_time its clock"), "1")
    interpreter = read_source("core/src/interpreter.cpp")
    check("...and the interpreter's fast path answers the same ticks",
          "case FastImport::MachAbsoluteTime: {" in interpreter and "put64(mach_absolute_time());" in interpreter, True)
    # Office's PathStripToRootW finds a path's root among the mount points;
    # answered none, every path the guest opens is "not fully qualified".
    check("getfsstat answers a phone's three mounts, as many as fit",
          says("getfsstat counts the mounts", "getfsstat's mounts", "...and into room for one, one"),
          ["3", "/:hfs,/dev:devfs,/private/var:hfs", "1"])
    check("...and statfs names the mount a path is on, numbers and all",
          says("statfs of /tmp is mounted on", "statfs of /usr/lib is mounted on"),
          ["/private/var 1", "/"])
    check("syscall grants PT_DENY_ATTACH, answers getpid, and refuses the rest",
          says("syscall ptrace deny-attach", "syscall getpid is getpid",
               "syscall of nothing answered"), ["0", "1", "-1"])
    check("localeconv is the C locale's",
          says("localeconv decimal point", "localeconv frac_digits"), [".", "127"])
    check("CaptiveNetwork tells an app nothing, as iOS 12 does",
          printed("CNCopySupportedInterfaces"), "0")
    check("the Mach-O swap helpers swap words and leave names alone",
          says("swap_mach_header", "swap_section"),
          [f"{-822415874} {12 << 24} {9 << 24}", f"__text {0x1000 << 8}"])
    check("sysctlnametomib numbers hw.machine as sysctl is asked it",
          says("sysctlnametomib hw.machine", "...its numbers"), ["0", "6 1"])
    check("getpwuid and getgrgid answer from storage of their own, the same each time",
          says("getpwuid(0)", "...the same storage again", "getgrgid(0)"),
          ["root 0", "1", "wheel"])
    check("CC_MD4 is MD4", printed("CC_MD4 of abc"), "a448017aaf21d8525fc10ae87aa6729d")
    check("thread_policy_set, pid_for_task and mig's reply port",
          says("thread_policy_set", "pid_for_task", "...is the process",
               "mig_get_reply_port is a port", "pthread_sigmask"), ["0", "0", "1", "1", "0"])
    check("setjmp is armv7's own layout, and longjmp follows what was written into it",
          says("setjmp lays the registers out as armv7 does",
               "...and longjmp goes where the words were rewritten to",
               "...and refuses a buffer nothing filled"), ["1", "1", "1"])
    check("BSD's spellings, popcount, the wide spans, seed48 and setgid",
          says("rindex finds the last slash", "bcmp of the first four",
               "...and of all five differs", "__popcountsi2", "wcsspn", "wcscspn",
               "seed48 answers the seed before", "setgid of someone else"),
          ["3", "0", "1", "9", "3", "2", "1", "-1"])
    check("wcstok hands out each token in place, keeps its place in the caller's "
          "pointer and ends on null",
          says("wcstok walks the tokens", "...and leaves no place behind",
               "...and has nothing more to give"),
          ["+2:ab+5:c+8:d", "0", "0"])
    check("erand48, the map rect overlap, the normal matrix and ios_base's constants",
          says("erand48 is the host's over the same seed", "MKMapRectIntersectsRect, overlapping",
               "...and apart", "GLKMatrix3InvertAndTranspose moves the term across",
               "ios_base::trunc and basefield have their values",
               "csqrt(-4) is 2i, cabs(3+4i) is 5, i squared is -1"),
          ["1", "1", "0", "1", "1", "1"])
    # A guest may read its levels with `in >> std::hex`.
    check("memccpy, rwlock attributes, strmode and random()'s state",
          says("memccpy stops after its character", "pthread_rwlockattr_init",
               "strmode of a directory", "setstate answers initstate's array"),
          ["3", "0", "drwxr-xr-x", "1"])
    check("operator>> with an ios_base manipulator hands it the basic_ios",
          says("in >> manipulator answers the stream",
               "...having handed the manipulator its basic_ios"), ["1", "1"])
    check("funopen's stream reaches the guest's read, write, seek and close",
          says("funopen writes, seeks and reads through the guest's functions"), ["1"])
    # A file the guest opened gets what fprintf, fputc, putc and fputs write
    # into it, not the log: TinyXML's SaveFile kept only what gcc had made
    # into fwrite, and the guest read back an 11-byte save.
    check("fprintf, fputc, putc and fputs write into the guest's own file",
          says("fprintf into a file answers its length", "...and they all reach the file"),
          ["3", "1"])
    # A guest may chown its Application Support to getuid()/getgid() -- 501 --
    # and exit() on EPERM. A file given to its own owner is a no-op.
    check("chown to the guest's own uid and gid succeeds",
          says("chown to the guest's own ids"), ["0"])
    # A file the guest made is the guest's own by stat too: Office's WLM
    # mapping compares a share's owner with geteuid() and gave the share up as
    # a stranger's, and the guest mapped its empty header as the size.
    check("stat names the guest as the owner of what it made",
          says("stat's owner is the one getuid answers"), ["1"])
    # The copy-based MAP_SHARED writes a mapping back before another mapping
    # of the same file reads it (Realm), and only of that file: a guest with
    # five shared mappings of 1-4 MB had all of them written back for every
    # mmap.
    check("a second mapping of a file sees the first's bytes, and another file is left",
          says("a second mapping of a file sees the first's bytes, and another file is left"), ["1"])
    # vm_remap with copy FALSE makes the second range a view of the first's
    # pages. Kamcord's TPCircularBuffer is built that way; refused, its audio
    # ring was never made, its recording never finished, and a guest's
    # "watch your play" button waited for a video that never came.
    check("vm_remap with copy FALSE shares the pages, and an unmap ends the sharing",
          says("a ring buffer's mirror is its pages, and lets go when given back"), ["1"])
    # Moving a __block struct to the heap runs its copy helper: under ARC
    # that is what retains `__block id x` into the heap copy. Without it
    # an object dies under the async block it was handed to.
    check("a __block variable moved to the heap runs its own copy helper",
          says("a moved __block runs its copy helper"), ["1"])
    # An inner block can capture a flag through the heap copy, which forwards to
    # itself; moved a second time, the flag is two variables, and a main thread
    # waiting on the first copy waits for ever.
    check("...and a heap __block captured again is the same variable",
          says("a heap __block captured again is the same variable"), ["1"])
    # ...and what that helper asks for, BLOCK_BYREF_CALLER | OBJECT (131), is
    # the store alone, as the runtime answers it: retained, every MRC __block
    # object would leak now that the helper runs.
    libc_src = read_source("core/src/bridge/libc_bridge.mm")
    assign = libc_src[libc_src.index('if (sym == "__Block_object_assign") {'):]
    assign = assign[:assign.index('if (sym == "__Block_object_dispose")')]
    check("...and a byref caller's store is not a retain",
          assign.index("} else if ((kind & 128u) != 0) {") <
          assign.index("} else if ((kind & 7u) == 3 && object) {"), True)
    check("thread_policy_get answers the defaults, inside the room it was given",
          says("thread_policy_get", "...answers the defaults"), ["0", "1"])
    check("vm_read copies mapped memory and refuses the null page",
          says("vm_read of mapped memory", "...the copy", "vm_read of the null page"),
          ["0", "readable 9", "1"])
    check("vm_region_recurse walks the guest's own regions",
          says("vm_region_recurse", "...finds the scratch region", "...its protection",
               "...past every region"), ["0", "1", "3", "1"])
    # The page under the caller's stack is reported as a guard: a region of its
    # own, one page, no access. A runtime finds the low end of a stack it did
    # not make by walking down from pthread_get_stackaddr_np until vm_region
    # says so; with the stacks one mapped run it walked to the bottom of the
    # address space, was told KERN_INVALID_ADDRESS, and aborted.
    check("vm_region reports a guard page under the caller's stack",
          says("the main context's stack is the run", "vm_region a page under the stack",
               "vm_region a byte under the stack"),
          ["1", "0, the page under the stack, prot 0 max 7, memory",
           "0, the page under the stack, prot 0 max 7, memory"])
    check("...and the stack above it as the memory it is",
          says("vm_region at the stack's low end", "vm_region a page under its top"),
          ["0, a region of the stack, prot 3 max 3, memory"] * 2)
    entry = read_source("core/src/bridge/objc_bridge/dispatch_objc_entry_points.mm")
    asks = entry[entry.index('if (sym == "_pthread_get_stackaddr_np" || '
                             'sym == "_pthread_get_stacksize_np") {'):]
    asks = asks[:asks.index("r.handled = true;")]
    region = read_source("core/src/bridge/libc_bridge/call_files_mmap_dl.mm")
    region = region[region.index('if (sym == "_vm_region_recurse" ||'):]
    region = region[:region.index("const GuestMemory::Region* found = nullptr;")]
    check("...by the bounds pthread_get_stackaddr_np and pthread_get_stacksize_np answer from",
          ("guestStackBounds(sp, &low, &top);" in asks, "current_thread_" in asks,
           "objc.guestStackBounds(cpu.sp(), &low, &top);" in region),
          (True, False, True))
    check("sqlite3_mprintf answers printf and SQLite's own quoting conversions",
          says("sqlite3_mprintf", "sqlite3_snprintf %w"),
          ["name='it''s' 42 NULL 'x'  3.14%", 'a""b'])
    check("pthread_main_np says the main context is the main thread",
          printed("pthread_main_np on the main context"), "1")
    check("symlink makes a link, and readdir_r walks into the caller's entry to a null result",
          says("symlink", "...what it points at", "readdir_r", "...ends with a null result"),
          ["0", "x.txt", ". .. x.txt y", "0"])
    # A DIR is guest memory whose first word is the descriptor: the SDK's dirfd
    # is a macro, `((dirp)->__dd_fd)`, and a guest built with it loads the word
    # and hands it to fchdir. A handle that named nothing mapped faulted there.
    check("a DIR handle is memory whose first word is the stream's descriptor, which fchdir takes",
          says("a DIR's first word is its dirfd", "...which fchdir takes",
               "a second DIR has its own"), ["yes", "0", "yes"])
    check("...and closedir gives the descriptor up, zeroes the slot and leaves it to be taken again",
          says("closed: first word, fchdir, errno", "...and its slot is taken again"),
          ["0 -1 9", "1"])
    libc_h = read_source("core/include/ios32/libc_bridge.h")
    check("the DIR slots are a DIR each, clear of the FILE slots, and mapped",
          ("static constexpr uint32_t kDirHandleStride = 0x50u;" in libc_h,
           "kFileHandleBase + kFileHandlePage + 0x100 <= kDirHandleBase" in libc_h,
           "memory_.mapRange(LibcBridge::kDirHandleBase, LibcBridge::kDirHandlePage, "
           "kProtRead | kProtWrite, &err);"
           in read_source("core/src/bridge/objc_bridge/lifecycle_native_classes.mm")),
          (True, True, True))
    check("tmpfile opens a stream", printed("tmpfile is a stream"), "1")
    # get_etext, get_edata and get_end, out of the image's own header: the
    # first addresses past __TEXT,__text, __DATA,__data and __DATA's sections.
    # Two engines size a scan of their own code by get_etext.
    check("get_etext, get_edata and get_end answer the image's own ends",
          (printed("get_etext is past __TEXT,__text"), printed("get_edata is past __DATA,__data"),
           printed("get_end is no lower than get_edata")), ("1", "1", "1"))
    # A path through the guest's home has its .. taken out as text, because
    # the bundle there is a link and the kernel takes .. from its target --
    # the directory of every app, with no Documents in it. A guest that opens
    # its save database as <bundle>/../Documents threw at launch.
    check("a path through the guest's home folds .. as a device's home would",
          [printed(f"home fold: {k}") for k in
           ("bundle/../Documents", "./ and two ..", "out of the home", "not the home")],
          ["/t/h/Documents/record.db", "/t/h/Library/x", "(as it is)", "(as it is)"])
    sqlite = read_source("core/src/bridge/libc_bridge/call_sqlite.mm")
    i = sqlite.index('if (sym == "_sqlite3_open" || sym == "_sqlite3_open_v2") {')
    check("...in every open, the database's among them",
          "if (std::string sys; guestSystemPath(path, &sys)) path = sys;" in sqlite[i:i + 800], True)
    # fileno's macro reads the FILE's descriptor in place, a short at 14. The
    # handles were consecutive numbers in one zeroed page, so every stream's
    # read as 0 and fstat on it said the file was empty.
    check("each stream is a FILE of its own, holding its descriptor",
          (printed("two streams are a FILE apart"), printed("the FILE holds its descriptor"),
           printed("stdout's FILE holds 1")), ("1", "1", "1"))
    check("...which fstat answers for, with the file's size",
          (printed("fstat of the FILE's descriptor"), printed("...is the file's size")), ("0", "12"))
    check("...and a closed stream's FILE holds none until it is opened again",
          (printed("a closed FILE holds none"), printed("...and is the next one opened")), ("-1", "1"))
    # length, then the name's reference (offset from itself, length), the
    # type, the modification time at eight bytes rather than the host's
    # sixteen, the size -- and the name itself after the fixed part.
    check("getattrlist is re-laid at the guest's width",
          says("getattrlist", "...length, name ref, type, mtime", "...size", "...name"),
          ["0", "40 28 6 1 1234567890 0", "12", "x.txt"])

    # CoreFoundation.
    check("a CFSet of plain pointers holds the guest's words, once each",
          says("plain CFSet count", "...contains the second", "...GetValue is the word",
               "...applier visits each once", "...after a remove"), ["2", "1", "1", "2", "1"])
    check("...and one made with callbacks holds objects, equal ones once",
          printed("CFType set of two equal strings"), "1")
    check("a plain CFArray keeps the guest's words through append, insert and set",
          says("plain CFArray keeps a word", "...first index of 20", "...contains 40",
               "...after insert and set"), ["10", "2", "0", "5 30 10 25"])
    check("CFArraySortValues and BSearchValues enter a guest comparator",
          says("CFArraySortValues by strcmp", "CFArrayBSearchValues for fig",
               "...for something after them all"), ["apple fig pear", "1", "3"])
    check("a CFBag counts, and a character set is found in a string",
          says("CFBag counts a member twice", "CFStringFindCharacterFromSet",
               "...the range it found"), ["2", "1", "3 1"])
    # What the corpus imports and nothing answered: a bag's members as often
    # as each is in it, an allocator of the guest's own making, a timer's
    # context with the guest's info.
    check("CFBagGetValues and CFBagApplyFunction give each member as often as it is there",
          says("CFBagGetValues: the twice, the once", "CFBagApplyFunction visits"), ["2 1", "2 1"])
    check("CFAllocatorCreate answers an allocator of guest memory",
          says("CFAllocatorCreate answers an allocator", "...whose memory is the guest's"), ["1", "1"])
    check("CFRunLoopTimerGetContext gives back the guest's info and nothing it did not keep",
          printed("CFRunLoopTimerGetContext: v, info, rest"), "0 0x5157 0")
    check("a number formatter writes the value at the guest's width for its type",
          says("CFNumberFormatterGetValueFromString", "...as a CFIndex"), ["1", "12345"])
    check("CFHashBytes, the allocator on the guest's heap, the encodings list",
          says("CFHashBytes is CoreFoundation's", "CFAllocatorReallocate keeps the bytes",
               "available encodings, as many as the host's"), ["1", "kept", "1"])
    check("a Gregorian date by value, and a calendar decomposed one letter at a time",
          says("CFGregorianDateIsValid", "...of a thirteenth month",
               "CFCalendarDecomposeAbsoluteTime", "...the CF epoch as y M d"),
          ["1", "0", "1", "2001 1 1"])
    check("a posted notification reaches a guest observer",
          printed("CFNotificationCenterPostNotification reached the observer"), "1")
    check("a property list reads from a stream that was made",
          says("CFPropertyListCreateFromStream, keys", "...in the XML format"), ["1", "100"])
    check("a stream that was made opens and reads; one never made is still refused",
          says("CFReadStreamOpen of a memory stream", "...CFReadStreamRead", "...what it read",
               "...at its end, the status", "CFReadStreamOpen of a stream never made"),
          ["1", "5", "hello", "5", "0"])
    check("an HTTP request is parsed as a server reads one",
          says("CFHTTPMessageAppendBytes", "...IsHeaderComplete", "...method and URL"),
          ["1", "1", "GET /index.html"])
    check("...and a response built and serialised as a server writes one",
          says("CFHTTPMessageGetResponseStatusCode", "...serialised"),
          ["200", "HTTP/1.1 200 OK||Content-Length: 2||||hi"])
    check("CFHost resolves a name through the host's resolver",
          says("CFHostStartInfoResolution of localhost", "...addresses", "...resolved"),
          ["1", "1", "1"])
    check("a CFRunLoopTimer's, observer's and descriptor's callout is the guest's",
          says("CFRunLoopTimer's callout had its info",
               "CFRunLoopObserver's callout had an activity",
               "CFFileDescriptor's callout, ready to read"), ["1", "1", "1"])
    check("...and send on a pipe is ENOTSOCK, the kernel's answer, not EBADF",
          says("send on a pipe fails with ENOTSOCK (38)"), ["38"])

    # The engine that draws one image over such a provider in every drawRect:
    # states the size of its own struct, not of its frame buffer.
    # The CoreGraphics chain is the device's and the simulator's, not this
    # host's, so what it does is read rather than run.
    direct = read_source("core/src/bridge/cg_bridge/call_text_and_the_rest.mm")
    direct = direct[direct.index('if (sym == "_CGDataProviderCreateSequential"'):]
    direct = direct[:direct.index('if (sym == "_MKCoordinateRegionForMapRect")')]
    by_pointer = direct[direct.index("if (direct && get) {"):direct.index("const uint32_t rewind")]
    check("a direct data provider with a getBytePointer is a provider over the guest's "
          "bytes at the pointer it answers, the kind an image lengthens and a draw refreshes",
          ("objc.callGuestPointer(get, {info}, {}, &answered, &said)" in by_pointer,
           "makeGuestProvider(memory, bytes_at, told)" in by_pointer,
           "give((void*)over);" in by_pointer),
          (True, True, True))
    check("...the stated size held to the guest's memory and never nothing",
          ("std::min<uint64_t>({size > 0 ? static_cast<uint64_t>(size) : 1, room, 64u << 20})"
           in by_pointer), True)
    check("...asked once, inside the call, with the access ended and the info kept",
          ("objc.callGuestPointer(release_pointer, {info, bytes_at}" in by_pointer,
           "callGuestPointer(release, " in by_pointer, "dispatch_" in by_pointer),
          (True, False, False))
    rest = direct[direct.index("const uint32_t rewind"):]
    check("...and a null pointer, or no getBytePointer, is read through getBytesAtPosition as before",
          ("if (over) {" in by_pointer, "callGuestPointer(get_at, " in rest,
           "CGDataProviderCreateWithCFData" in rest), (True, True, True))
    check("a CGFunction's evaluator is guest code, handed the guest's own floats",
          says("CGFunctionCreate", "...its evaluator was given the guest's input"), ["1", "1"])
    check("SecureTransport's I/O goes through the guest's functions and its connection word",
          says("SSLSetIOFuncs", "SSLSetConnection", "...SSLGetConnection gives it back",
               "...SSLHandshake fails rather than hangs",
               "...after writing through the guest's function"), ["0", "0", "1", "1", "1"])
    # vImage's own answer, which for the doubled thirty is fifty-nine: a
    # native call with the same arguments says the same.
    check("vImage convolves and multiplies the guest's pixels where they are",
          says("vImageBoxConvolve_ARGB8888", "...the averages",
               "vImageMatrixMultiply_ARGB8888", "...doubled"),
          ["0", "10 30 50", "0", "0 59 120"])

    # The C++ libraries' strings.
    check("libc++'s string appends, erases, finds, inserts and replaces",
          says("libc++ append(n, c)", "...erase(1, 2)", "...rfind('!')", "...insert and replace",
               "...compare(0, 3, HEL, 3)", "...compare(0, 3, HEX)", "...find(lo)"),
          ["hello!!!", "hlo!!!", "5", "HELlo!!!", "0", "-1", "3"])
    check("...inserts at an iterator and answers the new character's address",
          says("...insert at an iterator", "...which answers the new character"), ["XHELlo!!!", "1"])
    check("...__grow_by makes room and keeps the characters for the caller",
          says("...__grow_by makes it long", "...with room for thirty", "...and the same characters"),
          ["1", "1", "XHELlo!!!"])
    check("...copies out, finds a set, and builds a substring",
          says("...copy(dst, 3, 1)", "...copied", "...find_first_of(Hl, 2)",
               "...a substring constructed", "...append(str, 0, 1)"),
          ["3", "HEL", "4", "ELl", "ELlX"])
    check("...and a string that is not guest memory is the guest's fault, not a SIGBUS",
          says("...a copy of a null string is refused", "...and so is a null this"), ["1", "1"])
    check("libc++'s wstring keeps one character short and grows past it",
          says("wstring of one stays short", "...two make it long", "...push_back and append",
               "...find(c)", "...compare(abc) of ababc", "...a copy, resized", "...assigned back"),
          ["1", "1", "ababc", "4", "-1", "ababczz", "ababc"])
    check("libstdc++'s string finds what is not in a set, compares and replaces",
          says("libstdc++ find_first_not_of(hel)", "...find_last_not_of(dl)",
               "...find_last_not_of('d')", "...compare(0, 5, hello)", "..._M_replace_aux(0, 1, 2, J)"),
          ["4", "8", "9", "0", "JJello world"])
    check("...appends itself, inserts, copies out and constructs from characters",
          says("...append(self, 0, 2), insert(0, 2, -)", "...copy(dst, 4, 2)", "...copied out",
               "..._S_construct(3, x)", "...capacity holds the size"),
          ["--JJello worldJJ", "4", "JJel", "xxx", "1"])
    check("libstdc++'s wstring is the same header with four-byte characters",
          says("libstdc++ wstring(abca, 4), push_back(z)", "...reserve(64)", "...rfind(a)"),
          ["abcaz", "1", "3"])

    # The C++ runtime's small parts.
    check("to_string and operator+ build libc++ strings in the caller's room",
          says("to_string(-42)", "to_string(3.5)", "to_string(2^33 - 1)", "const char* + string"),
          ["-42", "3.500000", "8589934591", "abcd"])
    # The wide name was matched over one character too few and never taken.
    check("to_wstring builds a libc++ wstring in the caller's room, short for one "
          "character and long from two",
          says("to_wstring answers the caller's room", "to_wstring(-1234)", "to_wstring(7)",
               "to_wstring(2^33 - 1)"),
          ["1", "long -1234", "short 7", "long 8589934591"])
    check("libstdc++'s has_facet says yes for each facet use_facet answers",
          printed("has_facet, messages<char> first"), "1111111")
    check("basic_ios<wchar_t>::fill() widens a space once, remembers it, and reads "
          "back what fill(c) set",
          printed("wide fill(): first, kept, init, fill(c), then"), "32 32 1 32 12354")
    # rdbuf() const was not bridged, and a launch that asked for it stopped.
    check("basic_ios<wchar_t>'s const readers answer the buffer, the state, and "
          "what the state says",
          printed("wide rdstate good eof fail bad ! void*, clear eof eof+fail, then rdbuf"),
          "010000s 201000s 6011010 1")
    check("stoll answers the number and how much of the string it took",
          says("stoll(123abc)", "...characters it took"), ["123", "3"])
    check("stoi reads in the base it is given, and stod answers a double",
          says("stoi(123abc, 16)", "stod(123abc) is 123.0 in r0:r1"), [str(0x123abc), "1"])
    check("<chrono>'s clocks and hardware_concurrency",
          says("steady_clock::now goes forward", "system_clock::now is microseconds since 1970",
               "hardware_concurrency"), ["1", "1", "2"])
    check("std::sort over ints and over unsigned long longs",
          says("std::sort of ints", "...of unsigned long longs, in order"), ["-7 -1 2 3 9", "1"])
    check("the fundamental and standard type_infos are records with their names",
          says("typeinfo for unsigned int", "typeinfo for std::bad_cast"), ["j", "St8bad_cast"])
    check("std::bad_cast is built with its vtable and says what it is",
          says("std::bad_cast's vptr is its vtable's", "...what()"), ["1", "std::bad_cast"])
    check("libc++'s recursive_mutex and condition_variable are the pthread ones",
          says("recursive_mutex::try_lock while held by its owner",
               "condition_variable::notify_all with nobody waiting"), ["1", "1"])

    # libdispatch.
    check("dispatch_walltime is the timespec plus the delta, on dispatch_time's clock",
          (printed("dispatch_walltime of a timespec"), printed("dispatch_walltime of now")),
          (str(1234567890 * 10**9 + 5 + 1000), "dispatch_time's now"))
    check("the function forms run on their queue, a group's leaving it as it ends",
          [printed(k) for k in ("group count while it is queued", "counter before the drain",
                                "counter after the drain", "group count after it ran",
                                "counter after apply_f of 3", "counter after sync_f")],
          ["1", "0", "4", "0", "7", "8"])
    check("contexts, a queue's specific by key, and the default qos class",
          [printed(k) for k in ("dispatch_get_context", "dispatch_queue_get_specific",
                                "...for a key never set", "dispatch_queue_get_qos_class")],
          [str(0x1234), str(0x88), "0", str(0x15)])
    check("an initially inactive queue waits for dispatch_activate, qos or not",
          [printed(k) for k in ("qos keeps the inactive attribute", "inactive queue ran",
                                "...and after dispatch_activate")],
          ["1", "0", "1"])
    runs = re.findall(r"(?m)^  (?:data source runs while suspended|\.\.\.after the resume|"
                      r"two merges, runs|a merge of nothing, runs|\.\.\.with get_data)"
                      r"\s\s+(\d+)", out)
    # Parse's PFMultiProcessFileLock opens its lock file O_EXLOCK; the second
    # opener blocked inside the bridge, and the holder could never make the
    # trap that let it go. The wait is now tried without blocking and retried
    # with the turn given up.
    check("a lock taken with open, or by flock, is waited for and then held",
          [printed(k) for k in ("open O_EXLOCK has it once let go",
                                "...and holds it against another",
                                "flock LOCK_EX has it once let go")],
          ["1", "1", "0"])
    # Office's Win32 layer asks F_GETLK of every file it opens and F_GETPATH of
    # its caches; refused with EINVAL, its runtime cache ends the launch.
    check("fcntl's pointer commands copy their structs across",
          [printed(k) for k in ("fcntl F_GETLK answers the lock as free", "...F_SETLK takes it",
                                "...F_GETPATH names the file",
                                "...and F_DUPFD's copy is the guest's to close")],
          ["1", "0", "ios32-lock-probe", "1"])
    lib = read_source("core/src/bridge/libc_bridge.mm")
    op = lib[lib.index('    if (sym == "_open") {'):]
    op = op[:op.index('    if (sym == "_openat") {')]
    # With IOS32_ERRNOWATCH on, the open line's NSLog reset errno and every
    # failed open told the guest 0 -- a watch that changed what it watched.
    check("...and a failed open keeps its errno past the watch's line",
          "const int failed_with = errno;" in op and "if (fd < 0) return fail(failed_with);" in op, True)
    check("...waiting outside the bridge, the turn given up between tries",
          ("fd = ::open(path.c_str(), flags | O_NONBLOCK, mode);" in op,
           "objc.yieldGuestTurn(0.01);" in op),
          (True, True))
    check("bzip2's file interface writes and reads back, and its buffers round-trip",
          [printed(k) for k in ("BZ2_bzWriteClose counted in", "BZ2_bzRead, end of stream",
                                "BZ2_bzRead read back", "BZ2_bzBuffToBuff round trip")],
          ["12", "1", "hello, bzip2", "hello, bzip2"])
    check("a DATA_ADD source delivers what was merged, coalesced, once resumed",
          runs, ["0", "1", "3", "2", "7", "2"])
    check("...and testcancel says when it has been cancelled",
          (printed("testcancel before"), printed("testcancel after")), ("0", "1"))
    check("dispatch_data is copied, sized, mapped, cut, joined and walked",
          [printed(k) for k in ("dispatch_data_get_size", "dispatch_data_create_map",
                                "subrange then concat", "dispatch_data_apply",
                                "...regions it was shown")],
          ["12", "hello, world (12)", "worldhello, world", "1", "1"])
    check("dispatch_io writes a file, reads it back and calls its handlers on the queue",
          [printed(k) for k in ("dispatch_io_write's handler ran",
                                "dispatch_io_read's handler ran",
                                "the file dispatch_io wrote", "dispatch_read of five bytes")],
          ["1", "2", "hello, world", "hello"])

    # What a later crawl's apps called and were not answered: each stopped the
    # thread that called it with "no bridge for".
    check("__clzsi2 counts a word's leading zeros, all thirty-two of zero's",
          printed("__clzsi2 of 1, 0x10000, 1<<31, 0"), "31 15 0 32")
    check("__ashldi3 shifts across the two halves",
          printed("__ashldi3 by 40, and by 1"), "10000000000 300000002")
    check("arc4random_stir and sync are answered and do nothing",
          printed("arc4random_stir and sync come back"), "1")
    # times() is the host's, so its tick is the host's: 100 on Darwin, where
    # every name but five was refused and a clock divided by -1 ran backwards.
    # By number, as the guest asks: CHILD_MAX, NGROUPS_MAX, VERSION, LINE_MAX,
    # 2_VERSION, TZNAME_MAX, IOV_MAX, GETGR_R_SIZE_MAX, GETPW_R_SIZE_MAX,
    # HOST_NAME_MAX, LOGIN_NAME_MAX, THREAD_KEYS_MAX, THREADS, ATEXIT_MAX, PASS_MAX.
    names = (2, 4, 8, 15, 17, 27, 56, 70, 71, 72, 73, 86, 96, 107, 131)
    # The ones an iPhone 5 on iOS 9.0.2 was asked (tools/devprobe, os_machine.m)
    # are what it answered, whatever this host says; the others are the host's.
    # CHILD_MAX is the one the two disagree on: 950 there, thousands on a Mac.
    device = {2: 950, 4: 16, 8: 200112, 15: 2048, 27: 255, 56: 1024, 71: 4096,
              72: 255, 73: 255, 86: 512, 96: 200112, 107: 2**31 - 1}
    check("sysconf(_SC_CLK_TCK) is the tick the host's times() counts in",
          (ints("sysconf(_SC_CLK_TCK)"), os.sysconf("SC_CLK_TCK")), ([100], 100))
    check("...the limits and versions the C library answers are a device's where "
          "one was asked, and the host's held to a 32-bit long where none was",
          ints("sysconf: the library's"),
          [device.get(n, min(os.sysconf(n), 2**31 - 1)) for n in names])
    # 256 KB of arguments, as many streams as files, an 8 KB least stack, and
    # of the four data models only ILP32 with a 64-bit off_t.
    check("...a 32-bit device's own numbers are the device's, not this machine's",
          ints("sysconf: the device's own"),
          [262144, 256, 8192, -1, 1, -1, -1, -1, 1, -1, -1])
    # The memory in pages is an iPhone 5's: 1,064,304,640 bytes, a gigabyte
    # less what its kernel kept.
    check("...the page size, the files, the processors and the memory are an iPhone 5's",
          ints("sysconf: the answers it had"), [4096, 256, 2, 2, 259840])
    # _SC_TIMERS: -1 and errno still 0. Name 0 and name 132: -1 and EINVAL (22).
    check("...an option Darwin has not is -1 with errno left, and a name that is none EINVAL",
          printed("sysconf: no option, no name"), "-1 0, -1 22, -1 22")
    # Darwin has never implemented it: -1 with ENOSYS (78), the int untouched.
    # A count read out of the bridge's own table would be an answer no device
    # gave, down a branch no guest has run.
    check("sem_getvalue is ENOSYS as it is on a device, and leaves the int alone",
          printed("sem_getvalue: answer, errno, int"), "-1 78 -7")
    check("putw writes the int's four bytes to the guest's file",
          printed("putw of 0x64636261, and the file"), "0 abcd")
    check("gzputs writes a line and gzgets reads one to the newline or the room, then null",
          printed("gzputs, then gzgets four times"), "18 first line/ sec ond/ (null)")
    check("getwd fills its buffer with what getcwd answers",
          says("getwd answers its buffer", "...with what getcwd says"), ["1", "1"])
    check("fchdir goes where an open descriptor is, and refuses one that is not open",
          says("fchdir to an open directory", "fchdir of no descriptor, errno"), ["0", "-1 9"])
    # The second line is the library's own answer, measured on the host: a
    # directory without REMOVEFILE_RECURSIVE is passed over and answered 0.
    check("removefile removes a file, leaves a directory without the recursive flag, "
          "takes the tree with it, and says ENOENT for nothing",
          says("removefile of a file, and it is gone", "removefile of a full directory",
               "...asked to recurse, and it is gone", "...and of nothing, errno"),
          ["0 1", "0 0 1", "0 1", "-1 2"])
    check("gethostent walks the host's table into a guest hostent",
          says("gethostent reaches 127.0.0.1 localhost", "...every entry a whole hostent"),
          ["1", "1"])
    # strlen stands in for the derived function and measures the facet: 2.
    check("collate<char>::hash goes through the facet's own do_hash",
          printed("collate::hash calls a derived do_hash"), "2")
    check("free_list::_M_get answers past a word holding the size, in a block that big",
          printed("free_list::_M_get(100): word, room"), "100 1")
    # Two firings with the context naming the first cell, one after it was
    # pointed at the second, and none once the function was taken away.
    check("a source's handler set by function is called with the source's context "
          "as it is at each firing",
          says("event_handler_f: cells, get_data", "...and with the function taken away"),
          ["2 1 4", "2 1"])
    objc_src = read_source("core/src/bridge/objc_bridge.mm")
    check("...from a literal that is not freed when it has run once",
          ("dispatch_calls_.erase(call);" in objc_src,
           "dispatch_source_calls_[call] = cpu.r[0];" in objc_src),
          (True, True))
    check("CFStringAppendFormatAndArguments reads the guest's va_list a word at a time",
          says("CFStringAppendFormatAndArguments", "...an immutable string is left",
               "...by the variadic form too"),
          ["obj42-cstr|obj", "1", "1"])


@tier("local")
def check_the_shipped_libxml2() -> None:
    """The libxml2 the launcher ships as guest code, and what it answers.

    Thirty-seven of the first corpus's apps link /usr/lib/libxml2.2.dylib and
    read its tree as memory, at the 32-bit offsets their headers gave them, so
    the answer is the library itself: built for armv7 from its source by
    tools/guestlibs/build_libxml2.sh, shipped in the bundle, loaded beside an
    app that links it (kShippedLibraries). m32run --lib loads it the same way
    and --xml drives it through its exports, reading nodes at those offsets.
    """
    print("\nthe shipped libxml2")
    import gzip
    shipped = ROOT / "ios32/GuestLibraries/libxml2.2.guestlib"
    raw = shipped.read_bytes()
    # App Store Connect turns away a bundle holding a library that is not the
    # app's own code; a gzip stream is not one.
    check("it ships gzipped, not as a Mach-O the App Store would refuse",
          (raw[:2], gzip.decompress(raw)[:4]), (b"\x1f\x8b", b"\xce\xfa\xed\xfe"))
    check("...with its copyright notice beside it",
          "Daniel Veillard" in (ROOT / "ios32/GuestLibraries/libxml2-Copyright.txt")
          .read_text(), True)
    runtime = read_source("core/host/guest_runtime.mm")
    check("the launcher loads it for an app that links libxml2.2.dylib",
          '{"libxml2.2.dylib", @"libxml2.2"}' in runtime, True)
    # ホスト版 leaves it to the host's library through the bridge's tree
    # mirror -- but only for an app every one of whose libxml2 names the bridge
    # answers, and the environment a crawl sets wins over the setting.
    i = runtime.index('if (!strcmp(shipped.install_name, "libxml2.2.dylib")) {')
    gate = runtime[i:runtime.index("NSString* src = [hostBundle() pathForResource:", i)]
    check("...unless ホスト版 leaves it to the host's library, the environment first",
          ('const char* which = getenv("IOS32_LIBXML2");' in gate,
           'const bool host = which ? !strcmp(which, "host") : g_host_libxml2;' in gate),
          (True, True))
    check("...and only when every name the app binds to libxml2 has an answer here",
          ("if (img.str(b[i].lib_off) != shipped.install_name) continue;" in gate,
           "if (!LibcBridge::answersLibxml2(sym)) unanswered.insert(std::move(sym));" in gate,
           "for (const Image* lib : s->libraries) ask(*lib);" in gate,
           "if (host && unanswered.empty()) {" in gate,
           gate.count("continue;"), "launcher's own copy is loaded instead" in gate),
          (True, True, True, True, 2, True))
    check("...the setting set beside the expanded screen, before every launch",
          ("+ (void)setHostLibxml2:(BOOL)host { g_host_libxml2 = host; }" in runtime,
           "BOOL g_host_libxml2 = NO;" in runtime),
          (True, True))
    model = read_source("ios32/LauncherModel.swift")
    i = model.index("        Ios32Runtime.setExpandedScreen(want)")
    check("...which the launcher hands over from the person's choice",
          "Ios32Runtime.setHostLibxml2(libxml2 == .host)"
          in model[i:model.index("let ok = Ios32Runtime.launch(app,", i)], True)
    check("...and puts back with the other settings",
          ("choose(libxml2: .shipped)" in model[model.index("func resetSettings()"):
                                                 model.index("var settingsAreDefault")],
           "&& libxml2 == .shipped" in model,
           'private static let libxml2Key = "setting.libxml2"' in model),
          (True, True, True))
    view = read_source("ios32/LauncherView.swift")
    i = view.index("private var settings: some View {")
    check("...from a section of its own on the settings screen",
          ("libxml2Section" in view[i:view.index(".launcherTitle(\"設定\")", i)],
           'Picker("libxml2",' in view,
           "ForEach(Libxml2Choice.allCases) { Text($0.label).tag($0) }" in view),
          (True, True, True))

    image = ROOT / "build/libxml2.2.i32"
    if not image.exists() or image.stat().st_mtime < shipped.stat().st_mtime \
            or image.stat().st_mtime < M32RUN.stat().st_mtime:
        with tempfile.TemporaryDirectory() as tmp:
            dylib = Path(tmp) / "libxml2.2.dylib"
            dylib.write_bytes(gzip.decompress(raw))
            subprocess.run([str(M32RUN), "--build-image", str(dylib), str(image)],
                           check=True, capture_output=True)
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--lib", str(image),
                        "--xml"], capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"m32run --xml failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    def printed(label: str) -> str:
        return field(out, rf"(?m)^  {re.escape(label)}\s\s+(.*?)\s*$", str)

    check("nothing it called stopped", re.findall(r"(?m)^  \S+ stopped: .*$", out), [])
    # What the ホスト版 gate asks of each name: a function with a row, an
    # allocator hook, a schema function nothing here answers, and nonsense.
    check("the bridge says which libxml2 names it answers by itself",
          [printed(f"host answers {n}") for n in
           ("_xmlReadMemory", "_xmlFree", "_xmlSchemaFree", "_xmlNoSuchName")],
          ["yes", "yes", "no", "no"])
    check("a document is read from memory, and its root read as a node",
          (printed("xmlReadMemory"), printed("root"), printed("its elements")),
          ("a document", "feed (type 1)", "entry entry meta"))
    check("...attributes and text come back, entities resolved and UTF-8 kept",
          (printed("xmlGetProp(id) of the first"),
           printed("content of the second title"),
           printed("content of the first title")),
          ("1", "two & more", "e4b880"))
    check("...a prefixed element carries its namespace",
          printed("x:meta's namespace"), "x urn:x")
    check("XPath answers node sets, predicates and registered prefixes",
          (printed("xpath //entry"), printed("xpath //entry[@id='2']/title"),
           printed("xpath //x:meta")),
          ("type 1, 2 nodes", "1 nodes, two & more", "1 nodes, meta"))
    check("a document is written back out",
          printed("xmlDocDumpMemory"), '178 bytes, <?xml version="1.0" e')
    check("a Shift_JIS document comes out as UTF-8, through iconv",
          printed("a Shift_JIS document's text"), "e4b880e38182")
    check("the HTML parser forgives unclosed tags",
          printed("htmlReadMemory"), "html, 4 elements under it")
    check("the streaming reader walks the same document",
          printed("xmlTextReader"), "15 reads, 6 element starts")
    check("a feed of 500 items parses whole",
          field(out, r"(?m)^  \d+ bytes: (\d+) elements", int), 3003)

    sys.path.insert(0, str(ROOT / "tools"))
    import census
    _, imports = census.shipped_library("libxml2.2.dylib")
    answers = census.Answers()
    check("every import the library makes has an answer",
          [s for s in sorted(imports) if s not in answers.exact
           and not census.answered_by_text(s, answers.text)
           and s not in answers.spelled
           and not any(s.startswith(p) for p in answers.prefixes)], [])



@tier("local")
def check_dyld_answers_through_its_traps() -> None:
    """dyld_get_program_sdk_version and its three kin answer through their traps, and dlsym finds them.

    libdyld's since iOS 6 and in no public header, they are what UIKit asks
    to choose between an old behaviour and a new one, and a guest's code, or
    a library it links, asks them the same way, by import or through dlsym.
    They had no bridge: the import was refused and the guest call that made
    it ended there. They are answered from the header in guest memory -- the
    executable's, or the one the guest hands over -- packed 0xXXXXYYZZ: the
    command's version for the minimum and its sdk for the SDK. An image with
    no such command, or whose sdk is nought, has a minimum of 0, as dyld
    answered; the executable's SDK is then its Info.plist's
    DTPlatformVersion as the launcher read it (guestLinkedSdkTold), the
    bridge's one link SDK, and another image's 0. A header that is not a
    32-bit Mach-O one, or whose commands run past what is mapped, is 0.
    m32run --dyld-versions calls each through its trap, with headers made in
    guest memory, and asks dlsym for each name.
    """
    print("\ndyld answers through its traps")
    if not PRIMARY_IMAGE.exists():
        check("the dyld probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--dyld-versions"],
                       capture_output=True, text=True, timeout=120)
    if r.returncode != 0:
        raise SystemExit(f"m32run --dyld-versions failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)

    def said(label: str):
        m = re.search(r"(?m)^  " + re.escape(label) + r" +(\S.*)$", out)
        return m.group(1).strip() if m else None

    check("an image's SDK and minimum are its LC_VERSION_MIN_IPHONEOS's sdk and version",
          said("a header with the command: sdk, min"), "0x00060100 0x00040301")
    check("...0 and 0 without one, a minimum alone where its sdk is nought, and 0 for what is "
          "no 32-bit header or runs past what is mapped",
          [said(k) for k in ("a header without one", "one whose sdk is nought", "a 64-bit header",
                             "commands past what is mapped", "no header at all")],
          ["0x00000000 0x00000000", "0x00000000 0x00030000"] + ["0x00000000 0x00000000"] * 3)
    own = said("the executable has the command")
    fields = said("...its own fields")
    check("the program's are its own header's, the same through dyld_get_sdk_version of it, "
          "whatever its Info.plist says",
          (said("the program's, no DTPlatformVersion"), said("the program's, DTPlatformVersion 4.3"),
           said("...through its header")),
          (fields, fields, fields) if own == "yes" else
          ("0x00000000 0x00000000", "0x00040300 0x00000000", "0x00040300 0x00000000"))
    check("...and without the command the program's SDK is its Info.plist's DTPlatformVersion, "
          "its minimum 0",
          (said("without the command, DTPlatformVersion 10.3"),
           said("without the command, no DTPlatformVersion")),
          ("0x000a0300 0x00000000", "0x00000000 0x00000000")
          if own == "yes" and said("without the command") is None else (None, None))
    check("dlsym finds each of the four as its trap",
          said("dlsym of each"), "the trap the trap the trap the trap")

@tier("local")
def check_a_closed_page_faults_to_the_guests_port() -> None:
    """A fault in a page the guest closed is answered by the guest's own handler.

    A runtime that binds lazily maps a page with no access and points every
    unbound slot into it, sets a Mach exception port for EXC_BAD_ACCESS and
    receives on it from a thread of its own. The first load through a slot
    faults; the thread reads the fault address out of the exception state,
    moves the faulted thread's registers and replies, and the thread goes on.
    Protection was never enforced and the port was taken and forgotten, so the
    load read zero and the runtime went on with a null where a constant
    belonged.

    m32run --guardfault runs the exchange as a guest runs it: the load is a
    guest instruction and the handler a guest thread, both assembled into the
    probe and lowered where the interpreter arrives in them, and every Mach
    call goes through its trap. The arms that must not change are in it too --
    with no port nothing is closed and the load reads what it always read, a
    fault nowhere near the page is still a fault, and a handler that refuses
    leaves the fault standing.
    """
    print("\na fault in a page the guest closed")
    if not PRIMARY_IMAGE.exists():
        check("the guard-fault probe's app is staged", False, True)
        return
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--guardfault"],
                       capture_output=True, text=True)
    if r.returncode != 0:
        raise SystemExit(f"m32run --guardfault failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout + r.stderr)

    def said(prefix: str):
        m = re.search(r"(?m)^  " + re.escape(prefix) + r"(.*)$", out)
        return m.group(1).strip() if m else None

    check("an anonymous mapping with no access is placed on a host page",
          said("the page is on a host page boundary: "), "yes")
    # Nothing is enforced for a guest that set no port: the record is kept and
    # every page stays open, which is every guest there was before this.
    check("with no port the load reads zero and nothing is closed",
          said("with no port set the load "), "returns, reading 0; 0 host page(s) closed")
    check("...and there is no old port to read back",
          said("before any is set there are "), "0 old port(s) (KERN_SUCCESS)")
    check("setting an EXC_BAD_ACCESS port closes the page",
          said("the port is set "),
          "(KERN_SUCCESS) and the page is closed: 1 host page(s), the slot in one")
    check("...and the port is read back as it was set",
          said("...and read back: "),
          "1 port(s), the one set, mask 0x2 behaviour 1 flavour 1")
    check("the handler is a guest thread, and started",
          said("the handler thread "), "started")
    # The handler moved r0, the load's base, and left the pc: the load was
    # made again and read the word it was pointed at.
    check("a load through the closed page completes with what the handler gave it",
          said("the load through the closed page "), "returns with 0x600df00d")
    check("...the message is exception_raise as the kernel lays it out",
          said("the handler served "),
          "1 exception(s): id 2401, 76 bytes, thread as mach_thread_self names it, "
          "task 0x1, exception 1, 2 codes 0x2 and the address touched")
    check("...the exception state carries the fault address",
          said("...the exception state gave the fault address: "), "yes (KERN_SUCCESS)")
    check("...the thread state is the thread's as it stood at the load",
          said("...the thread state gave the pc of the load: "), "yes")
    check("...and the reply goes to the port the message named",
          said("...and it replied id "),
          "2501, 36 bytes, to the port the message named: yes")
    check("a thread whose pc the handler moved goes on there",
          said("sent to another routine the thread "), "returns with what it computed")
    check("a store is answered as a load is",
          said("a store through the closed page "),
          "returns and lands where the handler said")
    # A task-wide port is how a crash reporter installs itself. It is kept and
    # read back, and not raised on, so it closes nothing.
    check("the task's port alone is kept but closes nothing and raises nothing",
          said("with only the task's port "),
          "(KERN_SUCCESS, read back as set) 0 host page(s) are closed and a load on "
          "a thread of its own finished with 0, 0 served")
    # And what must not change. A fault the guest did not arrange is not its
    # handler's to answer, and a handler that says no has not dealt with it.
    check("a wild load is still a fault, and is not raised",
          said("a wild load is a "),
          "guest memory fault touching what it touched, and 0 were raised for it")
    check("a handler that refuses leaves the fault standing",
          said("refused by the handler the load is a "),
          "guest memory fault at the load touching the slot")
    # How many host pages lie wholly inside the span is the host's page size
    # and where the span fell; what is checked is that some were closed and
    # the same ones opened.
    shut = re.search(r"mprotect to none closes (\d+) host page\(s\) of an open span and "
                     r"mprotect back opens (\d+)", out)
    check("mprotect closes a page and opens it again",
          (bool(shut) and int(shut.group(1)) > 0 and shut.group(1) == shut.group(2),
           said("...which reads as memory again: ")),
          (True, "yes"))
    # Write access to an image's text was refused on the device -- the
    # segment's maximum protection is r-x -- and a guest that asks before it
    # patches its own code depends on the no: told yes, it stores into pages
    # the host keeps read-only and dies there.
    check("mprotect refuses to make text writable, and grants what text has",
          said("mprotect of a text page to rwx answers "),
          "-1, errno 13; to r-x 0, errno 0")
    check("...and still opens a span the guest mapped",
          said("...of a span the guest mapped to rw- "), "0, errno 0")
    check("vm_protect answers KERN_PROTECTION_FAILURE for the same, but not with VM_PROT_COPY",
          said("vm_protect of the text page to rw- answers "),
          "2, with VM_PROT_COPY 0, to r-x 0, and of the mapped span to rw- 0")
    check("...and nothing was opened by the asking",
          said("...and the text page is still not writable: "), "yes")
    check("with the port taken away the page is open again",
          said("with the port taken away the load "),
          "returns, reading 0; 0 host page(s) closed")
    check("a closed page given back is opened before it is handed out again",
          (said("unmapped while closed: "), said("...and the next mapping is memory: ")),
          ("1 host page(s) closed before, 0 after", "yes"))
    check("three faults were answered and none was left",
          said("3 fault(s) answered by the guest's handler in all"), "")

    # Where each piece is, so that one taken out is missed by name.
    run = read_source("core/src/interpreter.cpp")
    pad = run[run.index("StopReason Interpreter::runInner(uint64_t max_steps) {"):]
    pad = pad[:pad.index("g_fault_armed = 1;")]
    check("the interpreter asks only on the landing pad of a fault",
          ("if (!answerGuardFault()) return StopReason::MemoryFault;" in pad,
           run.count("answerGuardFault()") == 2),
          (True, True))
    answer = run[run.index("bool Interpreter::answerGuardFault() {"):]
    answer = answer[:answer.index("\n}\n")]
    check("...for a fault at an instruction it was executing, outside compiled code",
          ("if (!hook || inCompiled()) return false;" in answer,
           "if (r15 != pc + (thumb ? 4u : 8u)) return false;" in answer),
          (True, True))
    objc = read_source("core/src/bridge/objc_bridge.mm")
    raise_ = objc[objc.index("bool ObjCBridge::raiseGuardFault(Interpreter& interpreter, GuardFault* fault) {"):]
    raise_ = raise_[:raise_.index("\n}\n")]
    check("the bridge declines at once for a guest with no port",
          raise_.index("if (!exceptions.armed() ||") < raise_.index("BridgeSection section(*this);"),
          True)
    check("...raises only for a page the guest closed, and waits with nothing held",
          ("if (!libc_.closedByGuest(fault->addr)) return false;" in raise_,
           "const int held = leaveBridgeForGuestRun();" in raise_,
           "enterBridgeAfterGuestRun(held);" in raise_),
          (True, True, True))
    park = objc[objc.index("// ---- sleeping, on a worker"):]
    park = park[:park.index("// The five remaining bridges, tried in turn")]
    check("a receive with a message waiting is not parked",
          ("libc_.machExceptions().pending(memory_.read<uint32_t>(cpu.sp()))" in park,
           "if (current_thread_ && !mach_message_waiting &&" in park),
          (True, True))
    libc = read_source("core/src/bridge/libc_bridge.mm")
    check("the protection kept is no access, from mmap, mprotect and vm_protect",
          ("const bool closed = prot == 0 && (flags & kMapAnon);" in libc,
           libc.count("mappings_.protect(addr, length, prot == 0);") == 1,
           libc.count("mappings_.protect(addr, size, prot == 0);") == 1),
          (True, True, True))
    check("...and enforced for exactly as long as a port would be raised on",
          libc.count("mappings_.enforce(mach_exceptions_.armed());"), 1)
    # A thread's port goes with the thread: a slot's port is its next
    # thread's too, and that thread must not inherit a port it never set.
    gone = objc[objc.index("hosted_live_.fetch_sub(1, std::memory_order_relaxed);") - 600:
                objc.index("hosted_live_.fetch_sub(1, std::memory_order_relaxed);")]
    check("a thread's exception port is taken away as the thread ends",
          "libc_.machExceptions().setThread(t->port, MachExceptions::Port{});" in gone,
          True)
    exc = read_source("core/include/ios32/mach_exceptions.h")
    port_for = exc[exc.index("Port portFor(uint32_t context) const {"):]
    port_for = port_for[:port_for.index("\n    }\n")]
    check("only a thread's own port is raised on, not the task's",
          ("task_" in port_for, "bool any = false;" in exc), (False, True))
    # The four questions of the window's ledger (rust/crates/ios32-guest-memory), each
    # asking the one count before it looks at a bit: the rule the C++ ledger
    # had as `closed_count_.load(std::memory_order_relaxed) != 0` in each of
    # its four, deleted with it.
    window = (ROOT / "rust/crates/ios32-guest-memory/src/window.rs").read_text()
    check("a closed page is not there for bridge code bounding a pointer",
          (window.count("        if self.any_closed() {\n"),
           "        self.closed_count.load(Ordering::Relaxed) != 0\n" in window,
           "return !self.page_closed(a >> self.page_shift);" in window,
           "return self.first_closed(offset, end) >= end;" in window),
          (4, True, True, True))


def _heapbits(binary: Path = M32RUN, **env: str) -> dict[str, str]:
    """What `m32run --heapbits` said, by label; `binary` is m32run-jit for the JIT's lines."""
    base = {k: v for k, v in os.environ.items()
            if k not in ("IOS32_LOW_MALLOC", "IOS32_LARGE_FREED_ZERO", "IOS32_QUARANTINE")}
    r = subprocess.run([str(binary), str(PRIMARY_IMAGE), "--heapbits", "--classes", "0"],
                       capture_output=True, text=True, timeout=300, env={**base, **env})
    if r.returncode != 0:
        raise SystemExit(f"{binary.name} --heapbits failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("a heap pointer's high bits"):]
    said = dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))
    report = re.search(r"(?m)^  the report says: (.*)$", out)
    said["the report says"] = report.group(1) if report else ""
    return said


def _backtrace(**env: str) -> dict[str, str]:
    """What `m32run --backtrace` said, by label."""
    base = {k: v for k, v in os.environ.items() if k != "IOS32_GUEST_BACKTRACE"}
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--backtrace", "--classes", "0"],
                       capture_output=True, text=True, timeout=300, env={**base, **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --backtrace failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("the guest's own backtrace"):]
    return dict(re.findall(r"^  (\S.*?)\s\s+(\S.*)$", out, re.M))


@tier("local")
def check_a_read_of_a_pipe_lends_the_turn() -> None:
    """A read that waits for a writer does not keep the writer out of the bridge.

    A regular file's read waits for the disk. A pipe's waits for whoever
    writes it, and a guest that reads a pipe of its own is waiting for another
    thread of the guest's: a board game's chess engine sits in fgets on a
    stream it made of a pipe with fdopen, and the interface writes it a
    command when the player moves. fgets was made inside the bridge like every
    stdio call, so it held the bridge while it waited and the write could not
    be made -- "waiting N s to enter the bridge ... the last import trap was
    _fgets", for as long as the app was up.

    fgets, fgetc and getc, fread, getline, getdelim and fgetln on a stream
    whose descriptor is a pipe, a socket or a character device, and read on
    such a descriptor, wait with the turn lent and read into memory of the
    bridge's that is copied to the guest afterwards. Not a descriptor in
    non-blocking mode, and not a stream that already holds the answer.
    **m32run --piperead** reads on one thread and writes on another through
    dispatch; IOS32_PIPE_READS_LENT=0 is the arm in which the writer waits for
    a watchdog.
    """
    print("\na read of a pipe lends the turn")
    src = read_source("core/src/bridge/libc_bridge.mm")
    lent = src[src.index("auto readStreamLent = [&](FILE* f, auto&& buffered, auto&& read) -> int {"):]
    lent = lent[:lent.index("\n    };\n")]
    check("the read is made between lending the turn and taking it back",
          lent.index("const ObjCBridge::LentTurn lent = objc.lendGuestTurn();")
          < lent.index("if (there) read();") < lent.index("objc.regainGuestTurn(lent);"), True)
    check("...only for a stream that waits for a writer and does not hold the answer",
          (lent.index("if (!waitsForAWriter(::fileno(f))) return 0;")
           < lent.index("const ObjCBridge::LentTurn lent"),
           "if (f->_r > 0 && buffered(" in lent), (True, True))
    waits = src[src.index("auto waitsForAWriter = [&](int fd) -> bool {"):]
    waits = waits[:waits.index("\n    };\n")]
    check("...which is a pipe, a socket or a character device left in blocking mode",
          ("if (!S_ISFIFO(st.st_mode) && !S_ISSOCK(st.st_mode) && !S_ISCHR(st.st_mode)) return false;"
           in waits, "return flags >= 0 && !(flags & O_NONBLOCK);" in waits), (True, True))
    arrived = src[src.index("auto inputArrived = [&](int fd) -> bool {"):]
    arrived = arrived[:arrived.index("\n    };\n")]
    check("...and the wait is in slices that the end of the session ends",
          ("const int got = ::poll(&p, 1, 100);" in arrived,
           "if (objc.isShutDown()) return false;" in arrived), (True, True))
    check("every stdio read of a line, a character or a count asks, and read does",
          (src.count("readStreamLent(") >= 5, src.count("waitsForAWriter(") >= 2),
          (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a read of a pipe nobody has written yet"

    def lines(env_changes: dict[str, str]) -> dict[str, str]:
        env = dict(os.environ)
        env.pop("IOS32_PIPE_READS_LENT", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--piperead"],
                           capture_output=True, text=True, env=env, timeout=120)
        if r.returncode != 0:
            raise SystemExit(f"m32run --piperead failed:\n{r.stdout}\n{r.stderr}")
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$", out[out.find(title):], re.M))

    on = lines({})
    off = lines({"IOS32_PIPE_READS_LENT": "0"})
    check("the two arms are the two asked",
          (on.get("such a read lends the turn"),
           off.get("such a read lends the turn")), ("yes", "no"))
    got_in = "the writer got in inside a second, wrote 3; read "
    check("the writer gets in while another thread waits in fgets, and its line is read",
          on.get("a: fgets"), got_in + '"go\\n"')
    check("...and in fgetc, fread, getline and read",
          (on.get("b: fgetc"), on.get("c: fread of three"), on.get("d: getline"),
           on.get("e: read")),
          (got_in + '"g"', got_in + '"3 go\\n"', got_in + '"3 go\\n"', got_in + '"3 go\\n"'))
    kept_out = "the writer got in after seconds, wrote 3; read "
    check("without it the writer waits until the watchdog has written the pipe",
          (off.get("a: fgets"), off.get("b: fgetc"), off.get("c: fread of three"),
           off.get("d: getline"), off.get("e: read")),
          (kept_out + '"late\\n"', kept_out + '"l"', kept_out + '"3 lat"',
           kept_out + '"5 late\\n"', kept_out + '"5 late\\n"'))
    check("a second line is read from what the stream holds, either way",
          (on.get("f: two lines written"), off.get("f: two lines written")),
          ("one\\n, two\\n", "one\\n, two\\n"))
    check("...and an empty pipe in non-blocking mode answers EAGAIN at once, either way",
          (on.get("g: an empty one, O_NONBLOCK"), off.get("g: an empty one, O_NONBLOCK")),
          ("-1, EAGAIN, at once", "-1, EAGAIN, at once"))


@tier("local")
def check_a_close_writes_nothing_a_stream_held() -> None:
    """close() of a descriptor a stream sits on writes nothing the stream held.

    close(2) is the kernel's and knows nothing of stdio: what a stream made
    over the descriptor with fdopen still held in its buffer was lost with the
    descriptor. The bridge keeps such a stream and closes it with the
    descriptor, so that the number does not stay in its table, and fclose
    alone writes the buffer first. A chess engine run as a thread writes its
    banner to a stream over a pipe and never flushes it; the interface closes
    both ends of that pipe when the game is changed, the read end first -- so
    the buffer was written into a pipe with no reader, and SIGPIPE ended the
    launcher without a line.

    The stream is purged before it is closed. And a pipe made for the guest is
    deaf to SIGPIPE, as its sockets are, so a write of the guest's own into a
    pipe whose reader has gone answers EPIPE. **m32run --pipeclose** makes
    the pipes through the bridge.
    """
    print("\na close of a descriptor writes nothing its stream held")
    src = read_source("core/src/bridge/libc_bridge.mm")
    body = src[src.index('if (sym == "_close") {'):]
    body = body[:body.index('if (sym == "_read" || sym == "_write") {')]
    check("the stream over the descriptor is purged before it is closed",
          0 < body.find("::fpurge(f);") < body.find("::fclose(f);"), True)
    pipe = src[src.index('if (sym == "_pipe") {'):]
    pipe = pipe[:pipe.index("ret32(cpu, static_cast<uint32_t>(rc));")]
    check("both ends of a pipe made for the guest are deaf to SIGPIPE",
          ("::fcntl(fds[0], F_SETNOSIGPIPE, 1);" in pipe,
           "::fcntl(fds[1], F_SETNOSIGPIPE, 1);" in pipe), (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a close of a descriptor a stream sits on"
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--pipeclose"],
                       capture_output=True, text=True, timeout=120)
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    got = dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$", out[out.find(title):], re.M))
    check("the reader of the pipe gets nothing of what the stream held",
          got.get("a: its reader open"), 'close answered 0; the reader got 0 bytes ""')
    check("with the reader closed first the close answers 0",
          got.get("b: its reader closed first"), "close answered 0")
    check("a write into a pipe with no reader answers EPIPE",
          got.get("c: a write with no reader"), "-1, EPIPE")
    check("...and the process is not ended by SIGPIPE",
          (r.returncode, got.get("and the process")), (0, "lived"))


@tier("local")
def check_a_cfsocket_with_no_callbacks_is_made() -> None:
    """CFSocketCreate with no callbacks makes a socket, as the device did.

    Every CFSocketCreate was answered NULL, because a CFSocket is a run-loop
    source that calls back into the guest. One made with kCFSocketNoCallBack
    calls nothing back: a card game's connection makes one, connects it with
    CFSocketConnectToAddress and a timeout, and from then on uses the
    descriptor CFSocketGetNative answers with recv and setsockopt, and
    CFSocketSendData, CFSocketIsValid and CFSocketInvalidate. Handed NULL it
    said it could not reach its server, three times, and offered to retry.

    That one is made now. The descriptor is opened by the libc bridge's own
    socket(), so it is the guest's as one the guest opened is; the host's
    socket is made over it with CFSocketCreateWithNative and told not to close
    it; and _CFSocketInvalidate, written by hand for this, closes it through
    the libc bridge's close(). One that asks for a callback is NULL as before.
    **m32run --cfsocket** talks to a listener of its own on 127.0.0.1;
    IOS32_CFSOCKET_PLAIN=0 is the arm that answers NULL.
    """
    print("\na CFSocket with no callbacks is made")
    src = read_source("core/src/bridge/objc_bridge.mm")
    create = src[src.index('    if (sym == "_CFSocketCreate") {'):]
    create = create[:create.index('    if (sym == "_CFSocketCreate" || sym == "_CFSocketCreateWithNative" ||')]
    check("only one that asks for no callbacks, and the switch refuses that too",
          ("memory_.read<uint32_t>(sp) != 0;" in create,
           "if (plain && !asked_for_callbacks) {" in create,
           'getenv("IOS32_CFSOCKET_PLAIN")' in create), (True, True, True))
    check("the descriptor is the libc bridge's, and the host's socket does not close it",
          (0 < create.find('libc_.call("_socket", interpreter, *this, &why);')
           < create.find("CFSocketCreateWithNative(kCFAllocatorDefault, fd,")
           < create.find("~static_cast<CFOptionFlags>(kCFSocketCloseOnInvalidate)")
           < create.find("plain_sockets_.emplace((const void*)made, fd);")), True)
    gone = src[src.index('    if (sym == "_CFSocketInvalidate") {'):]
    gone = gone[:gone.index("    }  // and on into case 112")]
    check("an invalidation is made with the turn lent, and then the libc bridge closes",
          (0 < gone.find("callOutsideTheBridge(*this, true, [&] { CFSocketInvalidate(socket); });")
           < gone.find("plain_sockets_.erase(it);")
           < gone.find('libc_.call("_close", interpreter, *this, &why);')), True)
    check("...of a token that is a socket",
          ('noteRefusedToken("_CFSocketInvalidate", 1, word);' in gone,
           "if (tokenKindDiffers(token, CFSocketGetTypeID())) {" in gone), (True, True))
    gen = read_source("core/src/bridge/generated_bridges.mm")
    check("the generated table leaves the invalidation to that, and keeps the rest",
          ['"_CFSocket%s"' % n in gen for n in ("Invalidate", "ConnectToAddress", "GetNative",
                                               "SendData", "IsValid")],
          [False, True, True, True, True])
    check("what the session ends holding is invalidated before the descriptors are closed",
          0 < src.find("    for (const auto& entry : plain_sockets_) {")
          < src.find("    libc_.closeOpenFiles();"), True)
    check("the switch is in docs/debugging.md",
          "`IOS32_CFSOCKET_PLAIN=0`" in read_source("docs/debugging.md"), True)
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    title = "a CFSocket made with no callbacks"

    def lines(env_changes: dict[str, str]) -> tuple[int, dict[str, str]]:
        env = dict(os.environ)
        env.pop("IOS32_CFSOCKET_PLAIN", None)
        env.update(env_changes)
        r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--cfsocket"],
                           capture_output=True, text=True, env=env, timeout=120)
        out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
        return r.returncode, dict(re.findall(r"^  (\S.{0,26}?)\s\s+(\S.*)$",
                                             out[out.find(title):], re.M))

    code, on = lines({})
    off_code, off = lines({"IOS32_CFSOCKET_PLAIN": "0"})
    check("the two arms are the two asked",
          (on.get("one with no callbacks is"), off.get("one with no callbacks is")),
          ("made", "answered NULL"))
    check("one with no callbacks is a socket",
          on.get("a: created"), "a socket")
    check("...that connects to a listener within its timeout",
          on.get("b: connected, 3 s allowed"), "answered 0; the listener accepted")
    check("...whose descriptor sends and receives through the libc bridge",
          on.get("c: its descriptor"), 'send 4, the peer read "ping"; recv 4 "pong"')
    check("...and that sends data itself",
          on.get("d: CFSocketSendData"), 'answered 0; the peer read "data"')
    check("it is valid until it is invalidated",
          on.get("e: valid"), "1, and 0 once invalidated")
    check("...which closes the descriptor: a send is EBADF and the peer reads the end",
          (on.get("f: a send once invalidated"), on.get("g: the host's descriptor")),
          ("-1, EBADF; the peer read (the end)", "closed"))
    check("...once, whatever is invalidated and released after",
          (on.get("i: invalidated again"), code, on.get("and the process")),
          ("answered", 0, "lived"))
    check("one that asks to be called back is NULL, either way",
          (on.get("h: one with a callback"), off.get("h: one with a callback")),
          ("NULL", "NULL"))
    check("with IOS32_CFSOCKET_PLAIN=0 every one is NULL, as it was",
          (off.get("a: created"), off.get("b: connected, 3 s allowed"), off_code,
           off.get("and the process")), ("NULL", "no socket", 0, "lived"))


def _tzdatabase(root: str | None, **env: str) -> tuple[dict[str, str], str]:
    """What `m32run --tzdatabase` said, by label, and what it logged.

    `root` is what the run is told the iOS system volume is; None leaves it
    with this host's own root.
    """
    base = {k: v for k, v in os.environ.items()
            if k not in ("IPHONE_SIMULATOR_ROOT", "IOS32_SYSROOT", "IOS32_TZ_HOST")}
    if root is not None:
        base["IPHONE_SIMULATOR_ROOT"] = root
    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--tzdatabase", "--classes", "0"],
                       capture_output=True, text=True, timeout=300,
                       env={**base, "IOS32_TRACE": "0", **env})
    if r.returncode != 0:
        raise SystemExit(f"m32run --tzdatabase failed:\n{r.stdout}\n{r.stderr}")
    out = re.sub(r"\033\[[0-9;]*m", "", r.stdout)
    out = out[out.index("the time zone database"):]
    return dict(re.findall(r'^  (\S.{0,44}?)\s\s+(\d+|".*")$', out, re.M)), r.stderr


_TZ_TREE = ("the directory is listed (1)",
            "...with its +VERSION (1)",
            "...and a zone, UTC (1)",
            "...and a directory of zones (1)",
            "stat: a directory (1)",
            "...and a zone in it a file (1)",
            "access finds the directory (1)",
            "+VERSION opens (1)",
            "a zone opens and reads: TZif (1)",
            "...and one a directory down (1)",
            "...which is listed too (1)",
            "the file manager: there, a directory (1)")


@tier("local")
def check_the_time_zone_database_is_the_devices() -> None:
    """/usr/share/zoneinfo is a directory a guest can list, as on a device.

    Every device has the time zone database there: TZif files, directories of
    them, and a +VERSION. A runtime with time zone code of its own opens
    +VERSION, lists the directory and reads the zones, and one such runtime
    takes the listing without a check: told the directory was not there it
    read a null array and its game ended as its first world loaded.

    Under the simulator a path is answered from the iOS system volume where
    that volume has the path's own directory (systemRootPath). A volume with a
    /usr/share and no zoneinfo in it therefore said the directory was missing
    -- /usr/share is there, zoneinfo is not in it -- and said nothing about
    the files inside, whose directory it does not have, so those were the
    host's and opened. open("/usr/share/zoneinfo/+VERSION") succeeded and
    opendir("/usr/share/zoneinfo") failed.

    Where the volume has no such directory the whole tree is the host's now,
    the directory with its files. **m32run --tzdatabase** asks as a guest
    does -- opendir and readdir, stat, access, open and read, and the file
    manager -- under a root of this check's making: one with a /usr/share and
    nothing in it, where everything is found and a zone reads "TZif"; the
    same with IOS32_TZ_HOST=0, where the directory is missing and +VERSION
    opens all the same, as it was; one with a zoneinfo of its own, which is
    asked for all of it; and none. A name beside the database that the root
    does not have stays absent.
    """
    print("\nthe time zone database is the device's")
    src = read_source("core/src/bridge/libc_bridge.mm")
    fn = src[src.index("static bool systemRootPath(const std::string& path, std::string* out) {"):]
    fn = fn[:fn.index("\n}\n")]
    check("the database is asked about before the rule of the path's own directory",
          (0 < fn.find('static const char kZoneinfo[] = "/usr/share/zoneinfo";')
           < fn.find("::stat((root + kZoneinfo).c_str(), &tz) != 0 || !S_ISDIR(tz.st_mode)")
           < fn.find("const size_t slash = path.find_last_of('/');")), True)
    check("...the directory or a path under it, and no name that only starts like it",
          "(path.size() == sizeof kZoneinfo - 1 || path[sizeof kZoneinfo - 1] == '/')" in fn,
          True)
    check("the switch is read there and is in docs/debugging.md",
          ('getenv("IOS32_TZ_HOST")' in fn,
           "`IOS32_TZ_HOST=0`" in read_source("docs/debugging.md")), (True, True))
    if not PRIMARY_IMAGE.exists():
        check("the probe's app is staged", False, True)
        return
    if not Path("/usr/share/zoneinfo/America/New_York").exists():
        check("this host has a time zone database to answer with", False, True)
        return
    with tempfile.TemporaryDirectory(prefix="ios32-sysroot-") as made:
        root = str(Path(made).resolve())
        (Path(root) / "usr/share").mkdir(parents=True)
        got, log = _tzdatabase(root)
        off, off_log = _tzdatabase(root, IOS32_TZ_HOST="0")
    for line in _TZ_TREE:
        check(line, got.get(line), "1")
    check("...and it is said once, where the root had no such directory",
          log.count("the simulator's iOS root has no /usr/share/zoneinfo; the time zone "
                    "database is the host's"), 1)
    check("nothing is in it that only a root could have",
          (got.get("a file only the root has opens (1)"),
           got.get("...and is in the listing (1)")), ("0", "0"))
    check("a name beside the database that the root lacks is absent still",
          (got.get("the host has /usr/share/locale (1)"),
           got.get("...which the guest is told is absent (1)"),
           got.get("...as a file beside the zones' name (1)")), ("1", "1", "1"))
    check("IOS32_TZ_HOST=0: the directory is missing, as it was",
          [off.get(line) for line in ("the directory is listed (1)", "stat: a directory (1)",
                                      "access finds the directory (1)",
                                      "the file manager: there, a directory (1)")],
          ["0"] * 4)
    check("...while the files in it open, the two answers one tree had",
          (off.get("+VERSION opens (1)"), off.get("a zone opens and reads: TZif (1)"),
           "the time zone database is the host's" in off_log), ("1", "1", False))
    with tempfile.TemporaryDirectory(prefix="ios32-sysroot-") as made:
        root = str(Path(made).resolve())
        (Path(root) / "usr/share/zoneinfo").mkdir(parents=True)
        (Path(root) / "usr/share/zoneinfo/Only-In-The-Root").write_bytes(b"TZif2" + bytes(39))
        own, own_log = _tzdatabase(root)
    check("a root with a zoneinfo of its own answers for all of it",
          [own.get(line) for line in ("the directory is listed (1)", "stat: a directory (1)",
                                      "a file only the root has opens (1)",
                                      "...and is in the listing (1)")],
          ["1"] * 4)
    check("...and nothing of the host's is in it",
          (own.get("...with its +VERSION (1)"), own.get("...and a zone, UTC (1)"),
           own.get("+VERSION opens (1)"), own.get("a zone opens and reads: TZif (1)"),
           "the time zone database is the host's" in own_log),
          ("0", "0", "0", "0", False))
    none, _ = _tzdatabase(None)
    check("with no root at all it is this host's, as it always was",
          [none.get(line) for line in _TZ_TREE], ["1"] * len(_TZ_TREE))


@tier("local")
def check_backtrace_walks_the_guests_frames() -> None:
    """backtrace() answers the guest's call chain, as Darwin's armv7 one did.

    It answered no frames, on the grounds that the frames were the
    interpreter's and that every caller was a crash reporter. Neither holds.
    The guest's stack is guest memory, with r7 pointing at a pair -- the
    caller's r7 and the return address -- in every function that keeps a
    frame; and an IL2CPP runtime answers Assembly.GetExecutingAssembly() with
    the innermost frame of a backtrace that is outside its core library. With
    no frames that is the core library, and a game that enumerates "its own"
    types walked mscorlib into an open generic and died on the null.

    m32run --backtrace writes frame records on the main context's stack and
    calls backtrace with r7, lr and sp as a caller leaves them: the first
    entry is where the call returns to, the rest the records' return
    addresses, to the size of the buffer; a record not above the one before,
    a misaligned one, a register that is no frame pointer and a chain on some
    other stack each end the walk where the library's ended.
    """
    print("\nbacktrace walks the guest's frames")
    if not PRIMARY_IMAGE.exists() or not M32RUN.exists():
        check("the backtrace probe's app is staged", False, True)
        return
    got = _backtrace()
    lr, ra1, ra2 = "0x12345", "0x23457", "0x34568"
    check("the chain is the return address, then each record's, as saved",
          got.get("a chain of two records, room for eight"), f"3: {lr} {ra1} {ra2}")
    check("...cut to the buffer's size, and nothing written past it",
          (got.get("...room for two"), got.get("...room for one"), got.get("...room for none")),
          (f"2: {lr} {ra1}", f"1: {lr}", "0:"))
    check("a record that is not above the one before ends the walk",
          (got.get("a record below the one before"), got.get("a record that is its own caller")),
          (f"2: {lr} {ra1}",) * 2)
    check("...and so does a misaligned one",
          got.get("a misaligned record"), f"2: {lr} {ra1}")
    check("a register that is no frame pointer gives the return address alone",
          (got.get("r7 not a frame pointer"), got.get("r7 null")), (f"1: {lr}",) * 2)
    check("a chain on some other stack is not followed, as the library's walk stayed on the thread's",
          got.get("records outside the caller's stack"), f"1: {lr}")
    check("a record flush against the stack's top is read",
          got.get("the outermost record at the stack's top"), f"3: {lr} {ra1} {ra2}")
    check("backtrace_symbols answers a line an address, in a block the guest frees",
          (got.get("backtrace_symbols of those"), got.get("...in a block malloc knows")),
          ("0 ??? 0x00012345 0x12345 + 0 | 1 ??? 0x00023457 0x23457 + 0 | "
           "2 ??? 0x00034568 0x34568 + 0", "yes"))
    # The reports' "called from" is the same walk without the stack's bounds:
    # a chain is worth printing whatever stack it is on.
    check("the reports' chain is the same walk, over any stack",
          (got.get("the reports' chain from the same r7"),
           got.get("...and from the other stack")),
          (f"; called from {ra1} {ra2}",) * 2)
    off = _backtrace(IOS32_GUEST_BACKTRACE="0")
    check("IOS32_GUEST_BACKTRACE=0 answers no frames, as before",
          (off.get("a chain of two records, room for eight"), off.get("...room for one"),
           off.get("the reports' chain from the same r7")),
          ("0:", "0:", f"; called from {ra1} {ra2}"))
    on = _backtrace(IOS32_GUEST_BACKTRACE="1")
    check("IOS32_GUEST_BACKTRACE=1 is the default",
          on.get("a chain of two records, room for eight"), f"3: {lr} {ra1} {ra2}")

    turn = read_source("core/src/bridge/objc_bridge/turn.mm")
    check("there is one walker, and the reports and backtrace all use it",
          (turn.count("vm_read_overwrite(mach_task_self()"),
           "return walkGuestFrames(memory_.base(), fp, lo, hi, out, cap);" in turn,
           "guestFrameReturns(fp, 0, kAnyFrame, frames, 24);" in turn,
           "walkGuestFrames(memory.base(), c.r[7], 0, kAnyFrame, frames, 16);" in turn,
           "objc.guestFrameReturns(cpu.r[7], low, top, pcs.data() + 1, cap - 1);"
           in read_source("core/src/bridge/libc_bridge/call_env_pthread_iconv_regex.mm")),
          (1, True, True, True, True))
    check("the switch is in the debugging notes",
          "`IOS32_GUEST_BACKTRACE=0`" in read_source("docs/debugging.md"), True)


@tier("local")
def check_a_block_reallocated_to_no_bytes_is_a_new_block() -> None:
    """realloc(p, 0) answers a new block of the smallest size and frees p.

    The standard lets realloc with a size of zero answer NULL or a pointer
    that can be freed. Darwin has always answered the pointer: its realloc
    allocates "a minimum size object" and frees the original once that has
    succeeded, and its zones do the same. GuestHeap::realloc freed the block
    and answered 0, which a guest written against Darwin reads as the
    allocation having failed.

    **m32run --heapbits** asks through _realloc and _malloc_zone_realloc: a
    block of the heap's smallest size that is not the old one, the old one
    gone, and realloc(NULL, 0) a block as it was. CFAllocatorReallocate keeps
    CoreFoundation's own answer for a new size of zero, which is NULL.
    """
    print("\na block reallocated to no bytes is a new block")
    got = _heapbits()
    check("realloc(p, 0) is a new block of the smallest size",
          got.get("a block reallocated to no bytes is"), "a new block of 16 bytes")
    check("...and p is freed",
          got.get("...and malloc_size of the block it was"), "0")
    check("...and the same through a zone, and for no block at all",
          (got.get("...and through a zone"), got.get("...and nothing reallocated to no bytes")),
          ("a new block", "a new block"))
    heap = read_source("core/src/bridge/libc_bridge.mm")
    k = heap.index("uint32_t GuestHeap::realloc(uint32_t addr, uint32_t size) {")
    body = heap[k:heap.index("\n}\n", k)]
    check("...allocated before the old block is freed, as Darwin does it",
          "const uint32_t fresh = allocLocked(0);\n        if (fresh) freeLocked(addr);\n"
          "        return fresh;" in body, True)
    cf = read_source("core/src/bridge/cg_bridge.mm")
    k = cf.index('sym == "_CFAllocatorAllocate" || sym == "_CFAllocatorReallocate" ||')
    check("CFAllocatorReallocate to a size of zero deallocates and answers NULL",
          "if (!size) {\n                if (p) libc.heap().free(p);\n                ret(0);"
          in cf[k:k + 1600], True)


@tier("local")
def check_a_heap_pointer_has_bit_30_clear() -> None:
    """malloc hands out blocks below 0x40000000 first, as a device's did.

    A 32-bit iOS process took its heap from the bottom of its address space,
    under the stacks and the shared region at 0x30000000, so no heap pointer
    of the era had bit 30 or bit 31 set -- and a guest can depend on that
    without knowing it does. A pool allocator brought over from a console
    whose uncached mirror of RAM is the same address with bit 30 set clears
    that bit of every pointer it is given back and then reads the block's
    header from the word in front. On a phone the mask did nothing.
    Here the arena was at 0x50000000, the pool at 0x50003000, and the first
    free read its header at 0x10005d0c, where nothing is.

    The arena has a low part now, 212 MB from 0x20000000, that fresh blocks
    are cut from first; the 768 MB at 0x50000000 is where they come from once
    it is used up. One heap, one free list and one hold-back over the two.

    m32run --heapbits takes blocks every way a guest asks for them and runs
    the mask and the load, in ARM and in Thumb, by the interpreter and the
    JIT, on a pointer into a 5 MB block; then it uses the low arena up and
    asks the heap the same things about a block from above. With
    IOS32_LOW_MALLOC=0 there is the one arena above, and the routine faults.
    The JIT's two lines are build/m32run-jit's, the binary the JIT is in.
    """
    print("\na heap pointer has bit 30 clear")
    routine = [f"{engine} {mode} bic #0x40000000 then ldr [r1, #-4]"
               for engine in ("interpreter", "jit") for mode in ("arm", "thumb")]
    asks = ("malloc of 48 bytes", "malloc of 5 MB", "calloc", "realloc")
    note = re.compile(r"the address it touched is not mapped at all; with bit 30 set it is in "
                      r"a live block of 16777216 bytes at 0x[0-9a-f]+ \+12, as a heap pointer "
                      r"whose bit 30 the guest cleared would be")

    got = _heapbits()
    check("build/m32run-jit is there and no older than what it is built from",
          m32run_jit_is_stale(), "")
    jit = _heapbits(M32RUN_JIT) if M32RUN_JIT.exists() else {}
    check("m32run runs the routine by the interpreter alone, and m32run-jit by both",
          ([r for r in routine if r in got], [r for r in routine if r in jit]),
          (routine[:2], routine))
    check("...and the JIT reads the word, where it was read by the C++ JIT and by the Rust one alike",
          ([jit.get(r) for r in routine[2:]], "jit unavailable" in jit), (["returns the marker"] * 2, False))
    got.update({r: jit.get(r) for r in routine[2:]})
    check("the low arena is there by default, 212 MB in front of the 768",
          (got.get("the low arena"), got.get("the two arenas hold, in megabytes")),
          ("on", "980"))
    check("the first blocks have bits 30 and 31 clear, however they are asked for",
          tuple(got.get(f"{a}: bits 30 and 31 clear") for a in asks), ("yes",) * 4)
    check("...and the last block of the arena still grows where it is",
          got.get("the last block of its arena grows where it is"), "yes")
    check("a pointer with bit 30 masked off still reads the word in front of it",
          [got.get(r) for r in routine], ["returns the marker"] * 4)
    # 212 MB less the 5 MB block is twelve blocks of 16 MB and part of one.
    check("the low arena is used up before a block comes from the one above",
          (got.get("16 MB blocks from the low arena before one is not"),
           got.get("...and that one is from"),
           got.get("...as a 1 MB and a 64 KB block are in their turn")),
          ("12", "the arena above", "the arena above, the arena above"))
    check("...and what is left of it still goes to a block that fits",
          got.get("a 256-byte block after those is from"), "the low arena")
    check("a block above is the heap's as one below is: sized, placed and taken back",
          (got.get("malloc_size of the 1 MB block above"),
           got.get("the fault report's word for a block below"),
           got.get("...for one above"),
           got.get("malloc_size of the block above once it is freed"),
           got.get("...and the report's word for it then")),
          ("1048576", "is in a live block", "is in a live block", "0",
           "is in a freed block still held back"))
    check("a block that outgrows the low arena moves above with what it held",
          (got.get("that block grown to 1 MB is in"),
           got.get("...and malloc_size of where it was")),
          ("the arena above, with its bytes", "0"))
    check("a large block freed above is zeroed as one below is",
          (got.get("a 64 KB block above is from"),
           got.get("...and is zero once it is freed and let go")),
          ("the arena above", "yes"))
    check("the books add up over both arenas", got.get("the books"), "0 overlaps")
    check("a block above still has the bit, and the fault report says what the address is",
          (got.get("the routine on a pointer into a block above"),
           bool(note.fullmatch(got.get("the report says", "")))),
          ("faults", True))

    off = _heapbits(IOS32_LOW_MALLOC="0")
    jit_off = _heapbits(M32RUN_JIT, IOS32_LOW_MALLOC="0") if M32RUN_JIT.exists() else {}
    off.update({r: jit_off.get(r) for r in routine[2:]})
    check("IOS32_LOW_MALLOC=0 is the one arena there was",
          (off.get("the low arena"), off.get("the two arenas hold, in megabytes"),
           off.get("16 MB blocks from the low arena before one is not"),
           off.get("a 256-byte block after those is from")),
          ("off", "768", "0", "the arena above"))
    check("...where every block has bit 30",
          tuple(off.get(f"{a}: bits 30 and 31 clear") for a in asks), ("no",) * 4)
    check("...and the mask sends the load to an address nothing is at",
          [off.get(r) for r in routine],
          ["is a guest memory fault at the pointer with bit 30 cleared, less four"] * 2
          + ["not run, the word is not there to load"] * 2)
    check("...which the fault report names, and the books still add up",
          (bool(note.fullmatch(off.get("the report says", ""))), off.get("the books")),
          (True, "0 overlaps"))
    on = _heapbits(IOS32_LOW_MALLOC="1")
    check("IOS32_LOW_MALLOC=1 is the default",
          (on.get("the low arena"), on.get(routine[0])), ("on", "returns the marker"))

    hdr = read_source("core/include/ios32/objc_bridge.h")
    check("the low arena is above the libraries and a gap clear of the thread stacks",
          ("constexpr uint32_t kLowMallocBase = kLibraryBase + kLibrarySize;" in hdr,
           "kGuestThreadStackBase - kLowMallocGuard - kLowMallocBase;" in hdr,
           "static_assert(((kLowMallocBase + kLowMallocSize - 1) & 0xC0000000u) == 0," in hdr),
          (True, True, True))
    objc = read_source("core/src/bridge/objc_bridge.mm")
    check("...mapped and handed to the heap only when it is on",
          ("if (low_malloc)\n"
           "        memory_.mapRange(kLowMallocBase, kLowMallocSize, kProtRead | kProtWrite, &err);"
           in objc,
           "low_malloc ? kLowMallocBase : 0, low_malloc ? kLowMallocSize : 0);" in objc),
          (True, True))
    libc = read_source("core/src/bridge/libc_bridge.mm")
    alloc = libc[libc.index("uint32_t GuestHeap::placeLocked(uint32_t need, uint32_t align) {"):]
    alloc = alloc[:alloc.index("\n}\n")]
    check("a hole is looked for first, then the low arena, then the one above",
          (alloc.index("if (pick != by_size_.end()) {") < alloc.index("for (Arena& a : arenas_) {"),
           "arenas_[0] = Arena{low_base, low_base, low_size};"
           in read_source("core/include/ios32/libc_bridge.h")),
          (True, True))
    # A class Swift lays out at run time is in a block of malloc's, which is
    # below the object heap now: "at run time" is "in no image".
    check("a class in a low block is still one made at run time",
          ("const bool made_at_run_time = pastEveryImage(guest_class);" in objc,
           "constexpr bool pastEveryImage(uint32_t addr) "
           "{ return addr >= kLibraryBase + kLibrarySize; }"
           in read_source("core/include/ios32/image.h")),
          (True, True))
    check("the switch is read once and is in the notes",
          (libc.count('getenv("IOS32_LOW_MALLOC")'),
           "`IOS32_LOW_MALLOC=0`" in (ROOT / "docs" / "debugging.md").read_text()),
          (1, True))


@tier("local")
def check_a_write_the_page_will_not_take_is_refused_by_every_path() -> None:
    """An import the loop answers itself, writing into a page it may not.

    regionEnd says a page is mapped, not that it may be written: the null page
    of an image whose __TEXT starts at 0x1000 is mapped read and execute. The
    library's bodies (rust/crates/ios32-interpreter/src/imports.rs) touch guest
    memory only through the listed accesses, so a page that will not take the
    write is a refusal, in one sentence, by the bridge's door and by the loop,
    interpreter and JIT alike. Before, a string's body wrote through the host's
    address: from the bridge, which runs without the pad, the host died; from
    the loop, which runs with it, the pad was jumped to over the Rust frames
    and the guest stopped with a memory fault.
    """
    print("\na write into a page that will not take it")

    def run(binary) -> tuple[int, list[str]]:
        r = subprocess.run([str(binary), str(PRIMARY_IMAGE), "--classes", "0", "--import-fault"], capture_output=True,
                           text=True, timeout=300)
        return r.returncode, re.sub(r"\033\[[0-9;]*m", "", r.stdout).splitlines()

    rc, lines = run(M32RUN)
    bridge = [ln for ln in lines if re.match(r"  _\S+ +bridge +", ln)]
    loop = [ln for ln in lines if re.match(r"  _\S+ +interpreter +", ln)]
    check("each writing import into a read-only page is refused by the bridge's door, as a fault, and the host "
          "goes on",
          (rc, len(bridge) >= 18, [ln for ln in bridge if ": a guest access faulted (called from " not in ln]),
          (0, True, []))
    check("...and from the loop: answered with no stop into a page that takes it, and into the one that does not "
          "declined, stopped once and refused in the same words",
          (len(loop), [ln for ln in loop if not re.search(
              r"writable: 0 stop\(s\), returned; read-only: 1 stop\(s\), refused: \S+: a guest access faulted", ln)]),
          (len(bridge), []))
    check("...with the last line saying so",
          lines[-1:], [f"  {len(bridge)} imports into a read-only page: refused alike by every path, "
                       "and the host still here"])
    stale = m32run_jit_is_stale()
    if not stale:
        rc, lines = run(M32RUN_JIT)
        jitted = [ln for ln in lines if re.match(r"  _\S+ +JIT +", ln)]
        check("...and alike through the JIT",
              (rc, len(jitted), [ln for ln in jitted if "read-only: 1 stop(s), refused: " not in ln]),
              (0, len(bridge), []))
    rs = read_source("rust/crates/ios32-interpreter/src/imports.rs")
    body = rs[rs.index("unsafe fn strings("):rs.index("/// libstdc++'s `std::string::compare`")]
    check("the string bodies touch the guest through the listed accesses alone, and hold nothing with a "
          "destructor",
          ([w for w in ("ptr::copy", "write_bytes", "strnlen(", "memcmp(", "memchr(", "strstr(", "env.host(")
            if w in rs], "impl Drop" in rs, "memory::st8(base" in body),
          ([], False, True))


@tier("local")
def check_the_network_interfaces_are_asked_through_the_bridge_as_the_device_probe_asks() -> None:
    """m32run --netnames asks the network interfaces as the device probe's net_ifname.m does, and says nothing of this host's addresses.

    Advertising and analytics components of the era made an identifier of
    the Wi-Fi hardware address: if_nametoindex("en0"), nil where it is 0, and
    then the six bytes after the name in the sockaddr_dl that follows the
    route table's first if_msghdr (CTL_NET, AF_ROUTE, NET_RT_IFLIST), or
    en0's link entry in getifaddrs, or SIOCGIFCONF's. On a host without an
    en0 -- x86Sim's Linux -- the bridge, which asked the host's
    if_nametoindex, answered 0, the component answered nil and the game it
    was in died. What the device answers is tools/devprobe's net.ifname lines
    (cases/net_ifname.m), asked in a launch of their own
    (`devprobe://?only=net.ifname`); m32run --netnames
    (core/host/m32run/probe_netnames.cpp) asks the same, call for call,
    through the traps and the bridge, and prints each answer as the case's
    own line, so that compare.py lays the two runs side by side. Held here:
    the two ask the same names, the probe says the case's lines in the case's
    order as one run of net.ifname alone that compare.py reads, and every
    hardware address a guest is given is the constant iOS 7 and later answer
    (or none, or zeros) -- this Mac's own, and its IP addresses, appear
    nowhere in what it says. What Purple Emulator answers, line for line, is
    held to the device's run by
    check_the_network_interfaces_answer_as_the_device_did
    (tests/checks/devprobe_memory.py).
    """
    print("\nthe network interfaces, asked through the bridge as the device probe asks them")
    import json

    def names_in(text: str) -> list[str]:
        at = text.index("kInterfaceNames[] = {")
        return re.findall(r'"(\w*)"', text[at:text.index("};", at)])

    case = read_source("tools/devprobe/cases/net_ifname.m")
    probe = read_source("core/host/m32run/probe_netnames.cpp")
    asked = names_in(case)
    check("the probe asks if_nametoindex the case's names, in its order, an interface that is not "
          "there and the empty string among them",
          (names_in(probe), "en0" in asked, asked[-2:]), (asked, True, ["nosuch0", ""]))

    r = subprocess.run([str(M32RUN), str(PRIMARY_IMAGE), "--classes", "0", "--netnames"],
                       capture_output=True, text=True, timeout=300)
    said = [raw[len("NETNAME "):] for raw in r.stdout.splitlines() if raw.startswith("NETNAME ")]
    try:
        objs = [json.loads(x) for x in said]
    except ValueError as e:
        objs = []
        print(f"  a line is not JSON: {e}")
    if r.returncode != 0 or len(objs) < 3:
        print((r.stdout + r.stderr)[-3000:])
    check("m32run --netnames runs and says lines", (r.returncode, len(objs) > 30), (0, True))
    if len(objs) < 3:
        return
    meta, done, lines = objs[0], objs[-1], objs[1:-1]
    order = next((x["value"]["order"] for x in lines if x.get("case") == "net.ifname.getifaddrs"), [])
    expected = ([f"net.ifname.if_nametoindex.{n or 'empty'}" for n in asked]
                + [f"net.ifname.if_indextoname.{i}" for i in range(21)]
                + ["net.ifname.if_nameindex", "net.ifname.getifaddrs"]
                + [f"net.ifname.getifaddrs.{n or 'empty'}" for n in order]
                + ["net.ifname.sysctl.NET_RT_IFLIST.en0", "net.ifname.sysctl.NET_RT_IFLIST.0",
                   "net.ifname.ioctl.SIOCGIFCONF"])
    check("its lines are the case's, in the case's order, each of kind device with a value and ok, "
          "between a meta line of a run asking for net.ifname alone and its end",
          ([x.get("case") for x in lines], {(x.get("kind"), "value" in x, isinstance(x.get("ok"), bool))
                                            for x in lines},
           meta.get("meta"), meta.get("only"), meta.get("entries"), done),
          (expected, {("device", True, True)}, "devprobe", "net.ifname",
           ["net_ifname_index", "net_ifname_lists"], {"done": len(lines)}))
    with tempfile.TemporaryDirectory() as d:
        run = Path(d) / "emu.jsonl"
        run.write_text("\n".join(said) + "\n")
        cmp = subprocess.run([sys.executable, str(ROOT / "tools/devprobe/compare.py"), str(run), str(run)],
                             capture_output=True, text=True, timeout=60)
    check("compare.py reads them as one run asking for net.ifname alone, the same as itself",
          (cmp.returncode, "asking for net.ifname alone" in cmp.stdout,
           bool(re.search(rf"(?m)^0 of {len(lines)} cases differ$", cmp.stdout))), (0, True, True))

    def kinds(o: object) -> list[str]:
        if isinstance(o, dict):
            return ([o["address"]] if "address" in o else []) + [k for v in o.values() for k in kinds(v)]
        if isinstance(o, list):
            return [k for v in o for k in kinds(v)]
        return []

    found = [k for x in lines for k in kinds(x.get("value"))]
    check("every hardware address a guest is given is 02:00:00:00:00:00, as every iOS since 7 answers, "
          "or none at all, and getifaddrs and the route table give at least one",
          (sorted(set(found) - {"02:00:00:00:00:00", "none", "zero"}), "02:00:00:00:00:00" in found),
          ([], True))
    ifconfig = subprocess.run(["/sbin/ifconfig", "-a"], capture_output=True, text=True).stdout
    macs = {m.lower() for m in re.findall(r"\bether ([0-9a-fA-F:]{17})\b", ifconfig)} - {"00:00:00:00:00:00"}
    ips = set(re.findall(r"\binet (\d+\.\d+\.\d+\.\d+)\b", ifconfig)) - {"127.0.0.1"}
    text = r.stdout.lower()
    leaked = sorted(m for m in macs if m in text or m.replace(":", "") in text) + sorted(
        ip for ip in ips if re.search(rf"(?<![\d.]){re.escape(ip)}(?![\d.])", r.stdout))
    check("...and none of this host's hardware or IP addresses is in anything it says", leaked, [])
