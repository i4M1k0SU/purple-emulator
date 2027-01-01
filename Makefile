# The host tools and the fixtures the suite reads. The app is not built here.
#
# ios32.xcodeproj builds the thing a person installs -- the SwiftUI launcher,
# for the simulator and for a device alike -- and it is the only thing that
# does. This file builds m32run (the macOS harness the tests drive), the shader
# translator, the per-app images, and the statically recompiled C that m32run
# links when RECOMPILER=1.
#
# It used to build an iOS app too: `sim`, `dev` and `sim-asan` hand-assembled a
# single-guest .app around core/host/ios_main.mm, as a bench with UIKit around
# it. Two toolchains building the same sources meant two lists of what to
# build, two Info.plists and two answers to every question about which binary
# was running -- and the second answer was routinely the stale one. The bench
# is gone; the Xcode project is the answer.

CXX      ?= clang++
# -fno-strict-aliasing is not optional here: the interpreter type-puns the
# register file constantly (NEON lanes are read as bytes out of the same
# storage the scalar ops write as doubles), and at -O2 the compiler is entitled
# to assume those accesses cannot alias.
#
# -O2 rather than -O3, and with the jump table rather than without: both were
# measured against the interpreter on the functions a real profile of a staged
# game is made of. -O3 came out level with -O2 (101.2 against 101.8 M instructions/s on the
# IDCT, either side of the noise on three repetitions), and -fno-jump-tables --
# which turns the 180-way opcode switch into a comparison tree, and is worth
# trying because the single indirect branch is the classic interpreter
# bottleneck -- came out 6% behind it. Neither is left in.
CXXFLAGS ?= -std=c++17 -O2 -g -Wall -Wextra -Wno-unused-parameter -fno-strict-aliasing
# capstone's headers are its submodule's, and libffi's are the three its
# configure would make (third_party/libffi-config): see "capstone and libffi"
# below.
INCLUDES  = -Icore/include -I$(BUILD)/gen -I$(LIBFFI_CONFIG) -I$(CAPSTONE)/include \
            -I$(shell xcrun --sdk macosx --show-sdk-path)/usr/include/libxml2
BUILD     = build

CORE_SRC  = core/src/guest_memory.cpp core/src/image.cpp core/src/interpreter.cpp \
            core/src/recompiler_runtime.cpp core/src/glsl_msl.cpp \
            core/src/standins.cpp core/src/bridge/taken_names.cpp \
            core/src/lower/macho.cpp
# The JIT's host side, deliberately outside CORE_SRC: the class that owns the
# code buffer and runs the Rust JIT (rust/crates/ios32-jit), and the buffer.
# Of the buffer's two backends one asks libSystem for
# pthread_jit_write_protect_np, which is __API_UNAVAILABLE(ios) and genuinely
# absent from the device's, and is compiled for macOS alone; the other, two
# views of the same pages, is what the simulator and a device are to have.
# Each file is whole under IOS32_JIT. ios32.xcodeproj lists both, and its
# build setting of that name is 0: the app has them only where it is built
# with IOS32_JIT=1. m32run does not link them: they are in build/m32run-jit, a
# second harness that is m32run with the JIT. Four objects are that binary's own
# -- these two files', and two compiled again with -DIOS32_JIT=1: m32run.cpp,
# which is what turns its JIT arms on, and interpreter.cpp, whose slices have
# a JIT to run in only there (the branch is in Interpreter::runRust, what is
# made of a fault inside a block in the fault handler and on runInner's pad,
# and none of it is compiled at all for m32run or for the app as the project
# builds it) -- and everything else it links is m32run's.
JIT_SRC   = core/src/jit.cpp core/src/jit_host.cpp
JIT_AGAIN = core/src/interpreter.cpp $(HOST_SRC)
JIT_OBJ   = $(patsubst %.cpp,$(BUILD)/jit/%.o,$(JIT_SRC) $(JIT_AGAIN))
CORE_MM   = core/src/bridge/objc_bridge.mm core/src/bridge/libc_bridge.mm core/src/bridge/gles_bridge.mm \
            core/src/bridge/al_bridge.mm core/src/bridge/audio_bridge.mm \
            core/src/bridge/cg_bridge.mm core/src/bridge/xml_bridge.mm core/src/metal_gl.mm core/src/bridge/generated_bridges.mm \
            core/src/al_engine.mm core/src/gl_diff.mm
HAND_MM   = $(filter-out core/src/bridge/generated_bridges.mm,$(CORE_MM))
# capstone and libffi are not here: they are built (THIRD_PARTY_MACOS), so
# each executable that links them names them among what it is made of, and is
# linked again when one of them is built again.
LDLIBS    = -lz -lxml2 -lcompression -framework Foundation -framework OpenAL -framework AudioToolbox -framework CoreAudio -framework CoreGraphics \
            -framework CoreText -framework CoreVideo -framework CoreMedia -framework Security \
            -framework AVFoundation -framework ImageIO \
            -framework CoreServices -framework Accelerate -framework GLKit -framework CoreData -lsqlite3 \
            -framework JavaScriptCore
HOST_SRC  = core/host/m32run.cpp
# Probes that need Objective-C and a framework m32run.cpp does not import.
HOST_MM   = core/host/coredata_probe.mm core/host/websql_probe.mm core/host/storekit_probe.mm \
            core/host/calendar_probe.mm core/host/kvc_probe.mm core/host/eratext_probe.mm \
            core/host/public_api_probe.mm core/host/containers_probe.mm
CORE_OBJ  = $(patsubst %.cpp,$(BUILD)/%.o,$(CORE_SRC)) \
            $(patsubst %.mm,$(BUILD)/%.o,$(CORE_MM))
HOST_MM_OBJ = $(patsubst %.mm,$(BUILD)/%.o,$(HOST_MM))
HOST_OBJ  = $(patsubst %.cpp,$(BUILD)/%.o,$(HOST_SRC)) $(HOST_MM_OBJ)

# The generated C is host-independent -- it is the guest's code, not ours -- so
# it is produced once and compiled for whichever target needs it.
GEN_C     := $(BUILD)/gen/guest.c
GEN_TABLE := $(BUILD)/gen/guest_table.c
GEN_MAC   := $(BUILD)/gen/mac/guest.o $(BUILD)/gen/mac/guest_table.o

# The tools need capstone. The `python3` first on PATH is Xcode's when make is
# run from a build phase, and that one does not have it -- which showed up as
# an import error halfway through recompiling an app rather than as anything
# about the environment. Resolved once, to an absolute path, so the answer does
# not depend on who is calling.
# python3.14 first: it is the release the suite is run with and docs/building.md asks
# for, and a package manager's plain python3 may be a newer one that has no
# capstone (Homebrew's became 3.15).
PYTHON := $(shell for p in python3.14 python3 /opt/homebrew/bin/python3.14 /opt/homebrew/bin/python3 /usr/local/bin/python3; do \
    command -v "$$p" >/dev/null 2>&1 || continue; \
    "$$p" -c 'import capstone' >/dev/null 2>&1 && { command -v "$$p"; break; }; \
  done)
ifeq ($(PYTHON),)
PYTHON := python3
$(warning no python3 with capstone found; the recompiler will not run)
endif

# The app the image, the recorded image, the recompiler and the analysis
# targets are of: the one named on the command line (`make image
# APP=apps/Name.app/Name`), or else the one the private overlay's fixtures.toml
# names for the part `primary` (tools/fixtures.py). Nothing in the tree names
# an app: which apps a checkout has under apps/ is its person's. With neither,
# APP is empty and a target that needs it says so and stops (need-app).
#
# The image is named by the part and not by the app, so that nothing that reads
# it -- m32run by hand, the suite (tests/harness.py, PRIMARY_IMAGE), the
# manifest -- has to know which app it is.
#
# Asked only where the reader is: a make run in another directory with -f
# this file (a check's, with an apps/ of its own) has no tools/ to ask.
ifeq ($(origin APP),undefined)
APP := $(if $(wildcard tools/fixtures.py),$(shell $(PYTHON) -m tools.fixtures where primary))
endif
IMAGE     ?= $(BUILD)/fixtures/primary.i32

# The first line of every rule that reads $(APP): with no app it stops there,
# before anything is run, and says how to name one. Expanded when the rule is
# about to run, so a target that does not need the app never asks. A target
# that would build something else first has app-named first among what it is
# made of, so that it stops before that.
need-app = $(if $(strip $(APP)),,$(error make $(MAKECMDGOALS) needs an app: name one on the command line, \
  make $(MAKECMDGOALS) APP=apps/<name>.app/<executable>, or give the part primary one in private/fixtures.toml \
  (python3 -m tools.fixtures parts)))

.PHONY: app-named
app-named:
	$(need-app)

.PHONY: all clean image run analyze isa closure test compdb generate-bridges rust-check rust-check-linux \
	rust-check-apple jit-check licenses FORCE

# `make` means `make all`, said outright.
#
# It used to mean `make build/glslc`, because a .PHONY line is a special target
# and make skips those when it picks a default goal -- so the first real rule
# below became it, and the shader translator is that rule. Plain `make` then
# relinked nothing else, and a `make | grep error` after editing the bridge or
# the interpreter compiled none of what was edited and reported no errors,
# truthfully. An afternoon of interpreter measurements were four runs of the
# same unchanged binary before the tell turned up: deleting the step counter
# left the instruction count intact.
.DEFAULT_GOAL := all

# ------------------------------------------------------- capstone and libffi
#
# The two libraries of someone else's that the core links: capstone, which the
# lowering reads every ARM and Thumb instruction through, and libffi, which
# the bridge calls a framework's functions and methods with and makes the
# closures a framework calls back into the guest through. Each is a git
# submodule at the commit of a release (.gitmodules; after a clone, `git
# submodule update --init`), and is built here from its source, one release
# one way, into a static library for each Apple system it goes into:
# build/third_party/macos/ for m32run, the check tools and the Rust side's
# tests on a Mac, and iphoneos/ and iphonesimulator/ for the app, whose build
# phase "Build capstone and libffi" asks for its SDK's. Nothing of it is built
# on Linux, where the Rust side's tests link the capstone pip installs
# (rust/crates/ios32-lower/build.rs).
#
# capstone is the release the Python tools' binding is (pip install
# capstone==5.0.9): the two implementations of the code map have to agree
# instruction for instruction, which they can only do as the same decoder --
# a different patch release is a different oracle. ARM only, and not
# CAPSTONE_DIET: the diet build drops `mnemonic`, `op_str`, `groups` and
# `regs_read`/`regs_write`, which is most of what the walk reads. There is no
# code generation step -- capstone checks its TableGen output in -- so this is
# the files and the flags capstone's own Makefile compiles for
# CAPSTONE_ARCHS=arm. That Makefile is not run: it reads CC and CFLAGS from
# the environment, and a build phase's environment is the app's; nor is
# capstone's make.sh, which sets no deployment target.
#
# libffi is built with FFI_EXEC_TRAMPOLINE_TABLE, as its configure has it for
# every arm64 Apple system: a closure is a slot of a page of trampolines that
# is the library's own text, remapped, so a device makes one without the right
# to map code. The release's tag has no configure and nothing of what it
# makes, so those three headers are in third_party/libffi-config, filled in
# for arm64 Apple systems, each saying at its head what it holds and why; the
# sources are what libffi's Makefile.am compiles for aarch64
# (libffi_la_SOURCES, and src/aarch64's ffi.c and sysv.S), with the flags its
# configure gives clang.
#
# Built at the deployment targets of what links them: the project's
# IPHONEOS_DEPLOYMENT_TARGET for the app, 16.0 (the suite holds the two
# together), and macOS 26.0, which is what m32run is built for. Every flag is said here, the SDK and the target
# included, and nothing is read from the environment. ZERO_AR_DATE makes an
# archive the same bytes from the same objects.
CAPSTONE         = third_party/capstone
LIBFFI           = third_party/libffi
LIBFFI_CONFIG    = third_party/libffi-config
THIRD_PARTY      = $(BUILD)/third_party
THIRD_PARTY_SDKS = macos iphoneos iphonesimulator
THIRD_PARTY_MACOS = $(THIRD_PARTY)/macos/libcapstone.a $(THIRD_PARTY)/macos/libffi.a
# xcrun's name of each SDK, and the target each is built for.
TP_SDK_macos              = macosx
TP_SDK_iphoneos           = iphoneos
TP_SDK_iphonesimulator    = iphonesimulator
TP_TARGET_macos           = arm64-apple-macos26.0
TP_TARGET_iphoneos        = arm64-apple-ios16.0
TP_TARGET_iphonesimulator = arm64-apple-ios16.0-simulator
CAPSTONE_SRC    = cs.c utils.c SStream.c MCInstrDesc.c MCRegisterInfo.c MCInst.c Mapping.c \
                  arch/ARM/ARMDisassembler.c arch/ARM/ARMInstPrinter.c arch/ARM/ARMMapping.c \
                  arch/ARM/ARMModule.c
CAPSTONE_CFLAGS = -O3 -std=gnu99 -fPIC -Wall -Wwrite-strings -Wmissing-prototypes \
                  -DCAPSTONE_USE_SYS_DYN_MEM -DCAPSTONE_HAS_ARM -I$(CAPSTONE)/include
LIBFFI_SRC      = src/prep_cif.c src/types.c src/raw_api.c src/java_raw_api.c src/closures.c src/tramp.c \
                  src/aarch64/ffi.c src/aarch64/sysv.S
# -Wno-deprecated-declarations: src/java_raw_api.c, libffi's own, calls the Java raw
# API that its ffi.h marks deprecated, and a build of it from nothing says so on
# every SDK; the warning is libffi's to answer, not this tree's.
LIBFFI_CFLAGS   = -O3 -Wall -Wno-deprecated-declarations -fexceptions -I$(LIBFFI_CONFIG) -I$(LIBFFI)/include

.PHONY: third-party $(addprefix third-party-,$(THIRD_PARTY_SDKS))
third-party: $(addprefix third-party-,$(THIRD_PARTY_SDKS))

# The rules of one SDK: $(1) is its directory's name.
define third-party-sdk
third-party-$(1): $(THIRD_PARTY)/$(1)/libcapstone.a $(THIRD_PARTY)/$(1)/libffi.a

$(THIRD_PARTY)/$(1)/capstone/%.o: $(CAPSTONE)/%.c
	@mkdir -p $$(@D)
	xcrun --sdk $(TP_SDK_$(1)) clang -target $(TP_TARGET_$(1)) $$(CAPSTONE_CFLAGS) -MMD -MP -c -o $$@ $$<

$(THIRD_PARTY)/$(1)/libffi/%.o: $(LIBFFI)/%.c
	@mkdir -p $$(@D)
	xcrun --sdk $(TP_SDK_$(1)) clang -target $(TP_TARGET_$(1)) $$(LIBFFI_CFLAGS) -MMD -MP -c -o $$@ $$<

$(THIRD_PARTY)/$(1)/libffi/%.o: $(LIBFFI)/%.S
	@mkdir -p $$(@D)
	xcrun --sdk $(TP_SDK_$(1)) clang -target $(TP_TARGET_$(1)) $$(LIBFFI_CFLAGS) -MMD -MP -c -o $$@ $$<

$(THIRD_PARTY)/$(1)/libcapstone.a: $(patsubst %.c,$(THIRD_PARTY)/$(1)/capstone/%.o,$(CAPSTONE_SRC))
	@rm -f $$@
	ZERO_AR_DATE=1 xcrun libtool -static -o $$@ $$^

$(THIRD_PARTY)/$(1)/libffi.a: $(patsubst %,$(THIRD_PARTY)/$(1)/libffi/%.o,$(basename $(LIBFFI_SRC)))
	@rm -f $$@
	ZERO_AR_DATE=1 xcrun libtool -static -o $$@ $$^

-include $(patsubst %.c,$(THIRD_PARTY)/$(1)/capstone/%.d,$(CAPSTONE_SRC)) \
	$(patsubst %,$(THIRD_PARTY)/$(1)/libffi/%.d,$(basename $(LIBFFI_SRC)))
endef

# A submodule that is not checked out has no source to build, and a library
# of it is that sentence and not make's "No rule to make target".
THIRD_PARTY_MISSING = $(strip $(if $(wildcard $(CAPSTONE)/cs.c),,$(CAPSTONE)) \
                              $(if $(wildcard $(LIBFFI)/src/prep_cif.c),,$(LIBFFI)))
ifeq ($(THIRD_PARTY_MISSING),)
$(foreach sdk,$(THIRD_PARTY_SDKS),$(eval $(call third-party-sdk,$(sdk))))
else
$(foreach sdk,$(THIRD_PARTY_SDKS),$(eval third-party-$(sdk): $(THIRD_PARTY)/$(sdk)/libcapstone.a))
$(THIRD_PARTY)/%.a:
	@echo "$(THIRD_PARTY_MISSING) is not checked out: capstone and libffi are git submodules (git submodule update --init)" >&2
	@exit 1
endif

# ------------------------------------------------------------- the Rust core
#
# The compute-only parts of the core are a Cargo workspace under rust/, and
# one crate of it, ios32-core, is a static library: the only one, because a
# Rust static library carries the standard library and two of them in one
# executable define it twice. Every host tool that includes a part that has
# moved links it; see docs/architecture.md.
#
# Cargo decides what is out of date, so the rule runs every time, and cargo
# leaves the library's date alone when nothing changed: make then relinks
# nothing. --locked because the crates are the ones rust/Cargo.lock pins, at
# its versions and checksums: cargo fetches them from crates.io the first time
# and keeps them in its own cache, not in the repository; rustup installs the
# toolchain and targets rust-toolchain.toml names the same way.
CARGO      ?= cargo
RUST_HOST   = aarch64-apple-darwin
RUST_DIR    = $(BUILD)/rust
RUST_LIB    = $(RUST_DIR)/$(RUST_HOST)/release/libios32_core.a
# The same library with the JIT in it (the Cargo feature `jit`: ios32-jit and
# its C ABI), which m32run-jit links: built apart, so that it never stands
# where the one above is expected. The app's own, for the SDK at hand, is
# built into the same two directories by the project (Build the Rust core):
# build/rust-jit where IOS32_JIT is 1.
RUST_JIT_DIR = $(BUILD)/rust-jit
RUST_JIT_LIB = $(RUST_JIT_DIR)/$(RUST_HOST)/release/libios32_core.a
CARGO_RUN   = $(CARGO)
# The library calls capstone -- its lowering reads capstone's decodes -- and
# does not contain it, so whatever links the library links the capstone beside
# it: m32run does among what it is made of (THIRD_PARTY_MACOS), as it did for
# the C++ lowering, and a tool that links no capstone of its own names this
# after the library.
RUST_CAPSTONE = $(THIRD_PARTY)/macos/libcapstone.a
# And it asks CoreFoundation for the two things the .ipa reader needs of it --
# a name composed and folded, the executable an Info.plist names
# (rust/crates/ios32-unzip/src/foundation.rs) -- which a tool that links it for
# another part takes with it too, the library being one object. So is
# libcompression, which packs and expands an image
# (rust/crates/ios32-core/src/packed.rs). m32run has CoreFoundation through
# Foundation; a tool that links neither names the two here.
RUST_FRAMEWORKS = -framework CoreFoundation -lcompression
CARGO_FLAGS = --locked --manifest-path rust/Cargo.toml

$(RUST_LIB): FORCE
	$(CARGO_RUN) build $(CARGO_FLAGS) --release --target $(RUST_HOST) -p ios32-core \
		--target-dir $(RUST_DIR)

$(RUST_JIT_LIB): FORCE
	$(CARGO_RUN) build $(CARGO_FLAGS) --release --target $(RUST_HOST) -p ios32-core \
		--features jit --target-dir $(RUST_JIT_DIR)

FORCE:

# What the suite asks of the Rust side: formatted as rustfmt.toml has it,
# nothing clippy minds, its own tests, and the JIT in the library only when
# the feature asks for it -- read from the symbols, both ways round. One test
# is run a second time, alone and as the library is built: what the JIT's
# loop costs between two blocks is counted in host instructions, which are
# the process's and a release build's (rust/crates/ios32-jit/src/run.rs).
#
# In two halves, by where they can run. rust-check-linux is what arm64 Linux
# runs -- rustfmt, clippy over the workspace with the feature `jit` and
# without, and every crate's tests -- into build/rust-linux, linking the
# capstone the Python tools' binding carries (pip install capstone==5.0.9;
# ios32-lower's build script finds it through IOS32_PYTHON, the Python found
# above). On a Mac the tests link the capstone built here (RUST_CAPSTONE),
# which is built first. rust-check-apple is what only an Apple system can: the tests built
# for it alone (RUST_APPLE_TESTS), clippy over what only it compiles, the
# loop's cost, and the library's symbols. rust-check is both on a Mac: the
# first half for the Mac, whose tests are the Apple ones too, and the rest of
# the second. See docs/architecture.md, "Where the Rust side is checked".
#
# The tests built for Apple's systems alone, each with its reason beside it in
# the source: what CoreFoundation answers (ios32-unzip's foundation, and the
# C ABI of the .ipa reader, which asks it), an image packed with Apple's
# libcompression (ios32-core's packed), and what Apple's libm answers,
# held to a Mac's record of the bridge and to an iPhone's
# (ios32-interpreter's imports). The loop's cost is run on its own.
RUST_APPLE_TESTS = -p ios32-unzip -p ios32-core -p ios32-interpreter -- \
	foundation::tests:: unzip::tests:: packed::tests:: \
	imports::tests::every_case_is_answered_as_the_bridge_answered_it \
	imports::tests::the_loop_answers_what_the_bridge_answered_or_leaves_it_to_the_bridge \
	imports::tests::libm_answers_as_the_iphone_did_but_where_its_last_bit_is_its_own \
	imports::tests::the_rounding_functions_round_and_raise_as_the_iphone_did_under_each_mode
RUST_LINUX_DIR = $(BUILD)/rust-linux

# clippy, with and without the feature `jit`, into the target directory $(1).
define rust-clippy
$(CARGO_RUN) clippy $(CARGO_FLAGS) --workspace --all-targets --target-dir $(1) -- -D warnings
$(CARGO_RUN) clippy $(CARGO_FLAGS) --workspace --all-targets --features jit --target-dir $(1) \
	-- -D warnings
endef

# The first half, into $(1).
define rust-check-anywhere
$(CARGO_RUN) fmt --manifest-path rust/Cargo.toml --all --check
$(call rust-clippy,$(1))
$(CARGO_RUN) test $(CARGO_FLAGS) --workspace --target-dir $(1)
endef

# What only a Mac means: the loop's cost, and the symbols.
define rust-check-mac
$(CARGO_RUN) test $(CARGO_FLAGS) --release -p ios32-jit --target-dir $(RUST_DIR) what_the_loop_costs
@if nm $(RUST_LIB) 2>/dev/null | grep -i jit; then \
	echo "$@: $(RUST_LIB) has JIT symbols with the feature off"; exit 1; fi
@nm $(RUST_JIT_LIB) 2>/dev/null | grep -q ' T _ios32_jit_' || { \
	echo "$@: $(RUST_JIT_LIB) has no JIT symbols with the feature on"; exit 1; }
endef

rust-check-linux: export IOS32_PYTHON := $(PYTHON)
rust-check-linux:
	@test "`uname -s`/`uname -m`" = Linux/aarch64 || \
		{ echo "$@: for arm64 Linux, and this is `uname -s`/`uname -m`"; exit 1; }
	$(call rust-check-anywhere,$(RUST_LINUX_DIR))
	@echo "rust-check-linux: all good"

rust-check-apple: $(RUST_LIB) $(RUST_JIT_LIB) $(RUST_CAPSTONE)
	@test "`uname -s`" = Darwin || { echo "$@: for a Mac, and this is `uname -s`"; exit 1; }
	$(call rust-clippy,$(RUST_DIR))
	$(CARGO_RUN) test $(CARGO_FLAGS) --target-dir $(RUST_DIR) $(RUST_APPLE_TESTS)
	$(rust-check-mac)
	@echo "rust-check-apple: all good"

rust-check: $(RUST_LIB) $(RUST_JIT_LIB) $(RUST_CAPSTONE)
	$(call rust-check-anywhere,$(RUST_DIR))
	$(rust-check-mac)
	@echo "rust-check: all good"

# Where the JIT is and where it is not, read from the symbols: none with `jit`
# in its name in m32run -- not the emitter's, and not the two libSystem calls
# only a JIT makes -- and the JIT's own in m32run-jit.
jit-check: $(BUILD)/m32run $(BUILD)/m32run-jit
	@if nm $(BUILD)/m32run 2>/dev/null | grep -i jit; then \
		echo "jit-check: $(BUILD)/m32run has JIT symbols"; exit 1; fi
	@nm $(BUILD)/m32run-jit 2>/dev/null | grep -q ' T __ZN5ios323Jit' || { \
		echo "jit-check: $(BUILD)/m32run-jit has no JIT in it"; exit 1; }
	@echo "jit-check: all good"

# The shader translator, standalone. Its output goes straight into Apple's
# `metal`, which is how the tests check a translation without a GPU in sight.
$(BUILD)/glslc: tools/glslc.cpp core/src/glsl_msl.cpp core/include/ios32/glsl_msl.h \
		core/include/ios32/glsl_corpus.h core/include/ios32/rust/glsl.h $(RUST_LIB) $(RUST_CAPSTONE)
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) $(INCLUDES) -o $@ tools/glslc.cpp core/src/glsl_msl.cpp \
		$(RUST_LIB) $(RUST_CAPSTONE) $(RUST_FRAMEWORKS)

# The PVRTC decoder against the GPU's own, standalone: m32run has no Metal
# device and this needs nothing of m32run's. The formats are deprecated on
# macOS and are the ones under test.
$(BUILD)/pvrtc_check: tools/pvrtc_check.mm core/include/ios32/pvrtc_decode.h \
		core/include/ios32/rust/pvrtc.h core/host/frozen.h $(RUST_LIB) $(RUST_CAPSTONE)
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) -Wno-deprecated-declarations -fno-objc-arc $(INCLUDES) -o $@ \
		tools/pvrtc_check.mm $(RUST_LIB) $(RUST_CAPSTONE) $(RUST_FRAMEWORKS) \
		-framework Foundation -framework Metal

# What a plain sampler2D is handed for a depth texture, against the GPU, for
# the same reason: the view metal_gl.mm makes is a question for a device.
$(BUILD)/depth_view_check: tools/depth_view_check.mm
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) -fno-objc-arc -o $@ \
		tools/depth_view_check.mm -framework Foundation -framework Metal

# The draw a multisample resolve is copied with, against the GPU, for the same
# reason again: the shader is the one metal_gl.mm compiles.
$(BUILD)/resolve_copy_check: tools/resolve_copy_check.mm core/include/ios32/metal_resolve_copy.h
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) -fno-objc-arc $(INCLUDES) -o $@ \
		tools/resolve_copy_check.mm -framework Foundation -framework Metal

# What a translated program that reads its colour attachment
# (GL_EXT_shader_framebuffer_fetch) and one that takes dFdy draw, against the
# GPU, for the same reason: the MSL is the translator's, and only a device
# runs it. See tools/framebuffer_fetch_check.mm.
$(BUILD)/framebuffer_fetch_check: tools/framebuffer_fetch_check.mm core/src/glsl_msl.cpp \
		core/include/ios32/glsl_msl.h core/include/ios32/glsl_corpus.h core/include/ios32/rust/glsl.h $(RUST_LIB) \
		$(RUST_CAPSTONE)
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) -fno-objc-arc $(INCLUDES) -o $@ tools/framebuffer_fetch_check.mm core/src/glsl_msl.cpp \
		$(RUST_LIB) $(RUST_CAPSTONE) $(RUST_FRAMEWORKS) -framework Foundation -framework Metal

# A texture read back whatever its storage, against the GPU, for the same
# reason: glReadPixels and glCopyTexSubImage2D read through the function this
# gives a private texture.
$(BUILD)/texture_read_check: tools/texture_read_check.mm core/include/ios32/metal_texture_read.h
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) -fno-objc-arc $(INCLUDES) -o $@ \
		tools/texture_read_check.mm -framework Foundation -framework Metal

# The Metal arm of OpenGL ES against the GPU, called as a guest calls it. The
# renderer and the bridge's GL half are stubs in m32run, so the two are compiled
# again here as the app has them: over the iOS SDK's GL headers, which are only
# headers and name no platform of their own, and over the little of UIKit they
# name (tools/metal_gl_host). Everything else is m32run's objects. The GL
# functions they forward to when Metal is not chosen are weak and not there.
# See tools/metal_gl_check.mm.
METAL_GL_DIR  = $(BUILD)/metal_gl_host
METAL_GL_SRC  = tools/metal_gl_check.mm core/src/metal_gl.mm core/src/bridge/gles_bridge.mm
METAL_GL_OBJ  = $(patsubst %.mm,$(METAL_GL_DIR)/%.o,$(METAL_GL_SRC))
METAL_GL_CORE = $(filter-out $(patsubst %.mm,$(BUILD)/%.o,$(METAL_GL_SRC) core/src/gl_diff.mm),$(CORE_OBJ))

$(METAL_GL_DIR)/include/OpenGLES:
	@mkdir -p $(@D)
	ln -sfn "$$(xcrun --sdk iphonesimulator --show-sdk-path)/System/Library/Frameworks/OpenGLES.framework/Headers" $@

$(METAL_GL_DIR)/%.o: %.mm Makefile | $(METAL_GL_DIR)/include/OpenGLES
	@mkdir -p $(@D)
	$(CXX) $(CXXFLAGS) -Wno-deprecated-declarations -DGLES_SILENCE_DEPRECATION -fno-objc-arc -MMD -MP \
		-Itools/metal_gl_host -I$(METAL_GL_DIR)/include $(INCLUDES) \
		-include tools/metal_gl_host/prefix.h -c -o $@ $<

-include $(METAL_GL_OBJ:.o=.d)

$(BUILD)/metal_gl_check: $(METAL_GL_OBJ) $(METAL_GL_CORE) $(RUST_LIB) $(THIRD_PARTY_MACOS)
	$(CXX) $(CXXFLAGS) -o $@ $^ $(LDLIBS) -framework Metal -framework QuartzCore -framework IOSurface \
		-Wl,-undefined,dynamic_lookup

# The app's one answer of its JIT, standalone, with a phone played for it: the
# file the app compiles (core/host/jit_probe.c, as a build with the JIT has
# it) and the code buffer it asks, and nothing else of the core. m32run links
# neither. See tools/jit_state_check.cpp.
$(BUILD)/jit_state_check: tools/jit_state_check.cpp core/host/jit_probe.c core/host/jit_probe.h \
		core/src/jit_host.cpp core/include/ios32/jit_host.h
	@mkdir -p $(BUILD)/jit_state
	$(CC) -O2 -g -Wall -Wextra -DIOS32_JIT=1 -DJIT_PROBE_TEST=1 -c -o $(BUILD)/jit_state/jit_probe.o \
		core/host/jit_probe.c
	$(CXX) $(CXXFLAGS) -DIOS32_JIT=1 $(INCLUDES) -o $@ tools/jit_state_check.cpp core/src/jit_host.cpp \
		$(BUILD)/jit_state/jit_probe.o

# The rule the launcher's system information adds the GPU's time up by,
# standalone: the header the app compiles and nothing else. m32run has no
# Metal device and links none of it. See tools/gpu_time_check.cpp.
$(BUILD)/gpu_time_check: tools/gpu_time_check.cpp core/include/ios32/gpu_time.h
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) $(INCLUDES) -o $@ tools/gpu_time_check.cpp

# Makes a standalone app of a 32-bit one (docs/standalone.md): the code the
# add-on's installer runs on a device, as a command for a Mac.
$(BUILD)/standalone: $(addprefix tweak/standalone/,main.swift CopiesDirectory.swift MachO.swift \
		MovedSlice.swift HomeMenu.swift Entitlements.swift Signature.swift Standalone.swift)
	@mkdir -p $(BUILD)
	xcrun --sdk macosx swiftc -O -swift-version 5 -module-cache-path $(BUILD)/swift-module-cache -o $@ $^

# What that readout says, run: the one Swift file of the launcher's that
# only computes, as the app compiles it, with a main of the check's. The
# compiler's module cache is kept under build/ with everything else. See
# tools/system_info_check.swift.
$(BUILD)/system_info_check: tools/system_info_check.swift ios32/SystemInfo.swift
	@mkdir -p $(BUILD)
	xcrun --sdk macosx swiftc -O -module-cache-path $(BUILD)/swift-module-cache -o $@ \
		ios32/SystemInfo.swift tools/system_info_check.swift

# What NSLog leaves in the log's file while a debugger is attached: with the
# NSLog a build of the app with the JIT has, compiled as the app compiles it,
# and with Foundation's alone, which is the fault. See
# tools/log_under_debugger_check.mm.
$(BUILD)/log_under_debugger_check: tools/log_under_debugger_check.mm \
		core/host/log_under_debugger.h
	@mkdir -p $(BUILD)
	$(CXX) $(CXXFLAGS) -fno-objc-arc -DIOS32_LOG_UNDER_DEBUGGER -o $@ \
		tools/log_under_debugger_check.mm -framework Foundation
	$(CXX) $(CXXFLAGS) -fno-objc-arc -o $@-foundation \
		tools/log_under_debugger_check.mm -framework Foundation

all: $(BUILD)/m32run $(BUILD)/m32run-jit $(BUILD)/glslc $(BUILD)/pvrtc_check \
	$(BUILD)/depth_view_check $(BUILD)/resolve_copy_check $(BUILD)/texture_read_check \
	$(BUILD)/framebuffer_fetch_check $(BUILD)/metal_gl_check $(BUILD)/jit_state_check \
	$(BUILD)/gpu_time_check $(BUILD)/system_info_check $(BUILD)/log_under_debugger_check \
	$(BUILD)/standalone compile_commands.json

# clangd/LSP needs to know about -Icore/include; nothing here depends on `bear`.
compile_commands.json: Makefile
	@printf '[\n' > $@
	@printf '  {"directory": "%s", "file": "%s", "command": "$(CXX) $(CXXFLAGS) $(INCLUDES) -c %s"},\n' \
		$(foreach s,$(CORE_SRC) $(HOST_SRC) $(JIT_SRC),"$(CURDIR)" "$(CURDIR)/$(s)" "$(CURDIR)/$(s)") \
		| sed '$$ s/,$$//' >> $@
	@printf ']\n' >> $@
	@echo "wrote $@"

compdb: compile_commands.json

# ------------------------------------------------------- the generated bridges
#
# core/src/bridge/generated_bridges.mm is checked in, not built here: it takes three clang
# parses of the SDK and a minute and a half, and it only changes when the SDK
# or the hand-written bridges do.
generate-bridges:
	$(PYTHON) tools/generate_bridges.py --emit

# What is checked on every build is cheaper and matters more: that no generated
# bridge answers to a symbol a hand-written one already claims.
#
# Several of the hand-written ones are deliberately *not* the SDK's behaviour --
# _CFSocketCreate answers NULL on purpose, every GL entry point is redirected to
# Metal, _usleep on a worker parks the cooperative thread. Dispatch tries them
# first, so an overlap would not change what runs; it would leave a generated
# entry sitting in the table looking like coverage, and the next person to move
# the order around would find out the hard way. A failure, not a warning.
$(BUILD)/generated_bridges.checked: core/src/bridge/generated_bridges.mm $(HAND_MM) tools/generate_bridges.py
	@mkdir -p $(@D)
	$(PYTHON) tools/generate_bridges.py --check
	@touch $@

$(BUILD)/core/src/bridge/generated_bridges.o: $(BUILD)/generated_bridges.checked

# ------------------------------------------- the names the frameworks took since
#
# Which names a framework gave its older classes with iOS 10 and later, read from the headers of the iOS SDK
# there is, and made again when that is another one. The Mac's build and the app's both read it; the project's
# phase "List the names the frameworks took" asks for it. See tools/generate_taken_names.py.
.PHONY: taken-names
taken-names: $(BUILD)/gen/taken_names.inc
$(BUILD)/gen/taken_names.inc: tools/generate_taken_names.py $(BUILD)/gen/ios-sdk
	$(PYTHON) tools/generate_taken_names.py --sdk iphoneos $@
# Which SDK that is. Written again only where it is another, as an SDK's files may be older than what was made of
# the one before.
$(BUILD)/gen/ios-sdk: FORCE
	@mkdir -p $(@D)
	@xcrun --sdk iphoneos --show-sdk-build-version | cmp -s - $@ || xcrun --sdk iphoneos --show-sdk-build-version > $@
$(BUILD)/core/src/bridge/taken_names.o: $(BUILD)/gen/taken_names.inc

# --------------------------------------------------------- the licences' list
#
# What Settings > Licenses shows, made of what the build is made of: the project's phase "List the licences"
# has it written into the bundle. It reads the crates a build of the Rust core has fetched, and the toolchain.
# The tool wants a Python with tomllib (3.11) and none with capstone, so where PYTHON is only the python3 on
# PATH, which in a build phase is Xcode's, too old, another is looked for.
LICENSES ?= $(BUILD)/Licenses.json
licenses:
	@for p in "$(PYTHON)" python3.14 python3.13 python3.12 python3.11 /opt/homebrew/bin/python3 /usr/local/bin/python3; do \
	  "$$p" -c 'import tomllib' >/dev/null 2>&1 && exec "$$p" tools/licenses.py "$(LICENSES)"; \
	done; echo "error: tools/licenses.py reads TOML, which takes Python 3.11 or later, and there is none" >&2; exit 1

ifeq ($(RECOMPILER),1)
MAC_EXTRA = $(GEN_MAC)
else
MAC_EXTRA =
endif

$(BUILD)/m32run: $(CORE_OBJ) $(HOST_OBJ) $(MAC_EXTRA) $(RUST_LIB) $(THIRD_PARTY_MACOS)
	@mkdir -p $(@D)
	$(CXX) $(CXXFLAGS) -o $@ $^ $(LDLIBS)

# m32run with the block JIT: see JIT_SRC. The suite's JIT checks run this one,
# and hold it to be no older than what it was built from. The Rust library it
# links is the one with the JIT in it, and never both: two of them in one
# executable define the standard library twice. And one interpreter.o, its
# own (JIT_AGAIN): m32run's is every core object's but that one.
JIT_CORE_OBJ = $(filter-out $(BUILD)/core/src/interpreter.o,$(CORE_OBJ))
$(BUILD)/m32run-jit: $(JIT_CORE_OBJ) $(HOST_MM_OBJ) $(JIT_OBJ) $(MAC_EXTRA) $(RUST_JIT_LIB) $(THIRD_PARTY_MACOS)
	@mkdir -p $(@D)
	$(CXX) $(CXXFLAGS) -o $@ $^ $(LDLIBS)

$(BUILD)/jit/%.o: %.cpp
	@mkdir -p $(@D)
	$(CXX) $(CXXFLAGS) -DIOS32_JIT=1 $(INCLUDES) -MMD -MP -c -o $@ $<

$(BUILD)/%.o: %.cpp
	@mkdir -p $(@D)
	$(CXX) $(CXXFLAGS) $(INCLUDES) -MMD -MP -c -o $@ $<

$(BUILD)/%.o: %.mm
	@mkdir -p $(@D)
	$(CXX) $(CXXFLAGS) -fno-objc-arc $(INCLUDES) -MMD -MP -c -o $@ $<

-include $(CORE_OBJ:.o=.d) $(HOST_OBJ:.o=.d) $(JIT_OBJ:.o=.d)

image: $(IMAGE)

# Every module the image is built from, not just the entry point: a lowering
# or code-map change that does not relink the image is a change that silently
# does not take effect.
IMAGE_DEPS = tools/m32/image.py tools/m32/macho.py tools/m32/disassembler.py \
             tools/m32/ir.py tools/m32/objc32.py core/include/ios32/ir_opcodes.def

$(IMAGE): $(APP) $(IMAGE_DEPS)
	$(need-app)
	@mkdir -p $(@D)
	$(PYTHON) -m tools.m32.image $(APP) -o $@

# The image the frozen records' corpus, words and runs lines are of (tools/frozen.py's
# recorded_image): the staged binary lowered by the tools/m32 of the commit the
# interpreter's record was made at, RECORDED_LOWERING in tools/frozen.py. A change to
# the lowering moves $(IMAGE) and its SHA-256; this one stays the bytes the records
# name, so they are still held over it. See docs/architecture.md, "Frozen answers".
RECORDED_LOWERING = $(shell sed -n 's/^RECORDED_LOWERING = "\([0-9a-f]*\)"$$/\1/p' tools/frozen.py)
RECORDED_IMAGE = $(BUILD)/frozen/recorded.i32

.PHONY: recorded-image
recorded-image: $(RECORDED_IMAGE)

# A clone without that commit (a shallow one) makes nothing, says so, and goes on: the
# checks that hold the records over the image skip without it.
$(RECORDED_IMAGE): $(APP) tools/frozen.py
	$(need-app)
	@if git cat-file -e "$(RECORDED_LOWERING)^{commit}" 2>/dev/null; then \
	  rm -rf "$(BUILD)/frozen/lowering" && mkdir -p "$(BUILD)/frozen/lowering" && \
	  git archive $(RECORDED_LOWERING) tools core/include/ios32 | tar -x -C "$(BUILD)/frozen/lowering" && \
	  (cd "$(BUILD)/frozen/lowering" && $(PYTHON) -m tools.m32.image "$(abspath $(APP))" -o "$(abspath $@)") && \
	  rm -rf "$(BUILD)/frozen/lowering"; \
	else \
	  echo "note: $(RECORDED_LOWERING) is not in this clone, so the image the frozen records name is not made"; \
	fi

analyze:
	$(need-app)
	$(PYTHON) -m tools.m32.analyze $(APP)

isa:
	$(need-app)
	$(PYTHON) -m tools.m32.isa $(APP) -n 40

# Which imports an app needs that the bridges do not answer, without running
# it. `make closure` is the whole binary; the useful question is usually a
# screen, which takes the class it starts from:
#     $(PYTHON) -m tools.m32.closure APP -c SomeViewController --nib its.nib
closure:
	$(need-app)
	$(PYTHON) -m tools.m32.closure $(APP) --all

run: app-named $(BUILD)/m32run $(IMAGE)
	./$(BUILD)/m32run $(IMAGE)

test: app-named $(BUILD)/m32run $(IMAGE)
	$(PYTHON) -m tests.run_tests

clean:
	rm -rf $(BUILD)


# ---- static recompilation
# The generated C is the interpreter's second opinion: the tests compare
# against it, and m32run links it when RECOMPILER=1. Building it is slow (12 MB of
# C), so it is its own target rather than a dependency of anything.
recompiler-mac: $(GEN_MAC)
.PHONY: recompiler-mac

RECOMPILER_DEPS = tools/m32/recompiler.py tools/m32/ir.py tools/m32/disassembler.py

$(GEN_C) $(GEN_TABLE): $(APP) $(RECOMPILER_DEPS)
	$(need-app)
	@mkdir -p $(BUILD)/gen
	$(PYTHON) -m tools.m32.recompiler $(APP) -o $(GEN_C) -t $(GEN_TABLE)

$(BUILD)/gen/mac/%.o: $(BUILD)/gen/%.c
	@mkdir -p $(@D)
	$(CC) -O1 -g0 -fno-strict-aliasing -MMD -MP $(INCLUDES) -c -o $@ $<

# The generated objects depend on recompiler_runtime.h like everything else. Without
# this a change to that header leaves 12 MB of translated guest compiled
# against the old one -- which is how a memory watch that had just been wired
# into the compiled store path reported that nothing writes an address that is
# written during initialisation.
-include $(GEN_MAC:.o=.d)

# ---- per-app images
#
# None of this reaches the host any more. The app bundle used to carry a staged
# copy of every guest under apps/ along with its statically recompiled C, and
# it carries neither now: an app gets onto a phone the way a person puts it
# there -- Add, a share sheet, or the Files app -- and is converted and
# interpreted on the device. That is the only path there has ever been for an
# app somebody added, and it is now the only path there is, which means it is
# the one that gets exercised.
#
# apps/ stays exactly where it is and keeps earning its place: it is what the
# suite reads (tests/run_tests.py opens these payloads directly), it is what
# the images below are built from, and it is where a person testing this picks
# an app to install from. What it is not any more is an input to the host.
#
# So what is left here is the images. One per app, because the tests compare
# them byte for byte against the C++ on-device builder -- that comparison is
# the only evidence the two implementations of the container format agree --
# and because the image manifest (tools/image_manifest.py) fingerprints them. The per-app
# translation, the generated registry and the staging into the bundle are gone
# with the apps they were for; recompiler.py's --prefix and the weak registry in
# guest_runtime.mm are still there, which is what a host that carries linked-in
# translations again would be built out of.
# An app is `apps/<name>.app` with nothing between, which is what the
# launcher itself keeps in its Documents directory, and so where an app copied
# off a phone arrives. (Until 2026-08-24 it was
# `apps/<bundle id>/Payload/<name>.app`; nothing reads that shape any more.)
#
# Asked of the shell rather than of $(wildcard), and the spaced names dropped
# there: make's list separator is the space, so `apps/First Second.app/` comes
# back from wildcard as two words and there is no spaced entry left for a
# filter to remove. The filter below removed nothing, `make apps` then tried to
# build apps/Second.app/Second, and died three images in -- with the image
# manifest half regenerated from a mix of two lowering revisions, which is the
# kind of half-done that looks done.
# And only the directories that hold a bundle. apps/ is where a person parks
# things -- an app's Application Support and Preferences, copied off a phone,
# are that app's own data, sitting beside it -- and a directory with no
# Info.plist under it resolved to `/`, which the builder was then asked to read.
# -L because apps/ may be a link to wherever the bundles are kept (or hold
# links to them): find does not descend a link it is given, and a link is not
# -type d, so without it a linked apps/ lists nothing and `make apps` builds
# nothing while saying it succeeded.
APP_IDS   := $(shell find -L apps -mindepth 1 -maxdepth 1 -type d ! -name '* *' \
                       -exec sh -c '[ -f "$$1/Info.plist" ]' _ {} \; \
                       -exec basename {} \; 2>/dev/null | sort)
# An image is built under the bundle's own name: build/apps/Name.app/guest.i32
# from apps/Name.app.
app-bundle = apps/$(1)
# The executable the bundle names, falling back to the bundle's own name --
# which is what the loader does, and the two differ often enough to matter.
# The answer is only believed when it names a file that is really there:
# PlistBuddy reports a missing plist on stdout rather than stderr, and that
# sentence contains a colon, which make reads as a second rule.
# Double quotes around the bundle, not single: a bundle's name can have an
# apostrophe in it (`Somebody's Game.app`), and an apostrophe inside a
# single-quoted fragment ends the quote and leaves the shell reading to end of
# file.
app-binary = $(shell b="$(call app-bundle,$(1))"; n=; \
    [ -f "$$b/Info.plist" ] && \
      n=`/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$$b/Info.plist" 2>/dev/null`; \
    [ -n "$$n" ] && [ -f "$$b/$$n" ] || n=`basename "$$b" .app`; echo "$$b/$$n")

# An app that says it wants no translation.
#
# The marker used to keep an app out of the recompiler, and nothing is
# recompiled at build time any more -- so what it means now is the one thing it
# still decides: whether that app's image is held to the recompiler's
# completeness check. That check asks whether every function the binary
# declares came out with IR to translate, which is a question only a
# translation has to answer. An app nobody is going to translate is not
# answerable to it, and refusing to build its image over a gap that only a
# recompiler would mind is what kept one app out of the launcher entirely.
#
# It is still data about that app rather than a list here that would have to be
# kept in step, it still lives beside the payload, and it still survives the
# app being moved in and out of the tree.
interpreted-marker = $(call app-bundle,$(1))/../interpreted
INTERPRETED_IDS := $(strip $(foreach i,$(BUILDABLE_IDS),\
                 $(if $(wildcard $(call interpreted-marker,$(i))),$(i))))

# Only the names make can spell. A target with a space in it is not something
# make has any way to express -- the space is its separator -- so an app whose
# bundle carries one is left out of the batch rule rather than silently
# building the wrong thing. It still builds through the launcher, which reads
# the directory rather than a makefile, and `make image APP=...` still takes it
# by hand. The dropping happens where APP_IDS is built, because by the time a
# list reaches make a spaced name is already two names; the count is kept so
# that `make apps` can say how many it is not building rather than leaving a
# person to notice the absence.
SPACED_COUNT := $(shell find -L apps -mindepth 1 -maxdepth 1 -type d -name '* *' \
                          2>/dev/null | wc -l | tr -d ' ')
BUILDABLE_IDS := $(APP_IDS)
APP_PRODUCTS := $(foreach i,$(BUILDABLE_IDS),$(BUILD)/apps/$(i)/guest.i32)

# Quoted, because an app is named by its bundle and a bundle's name may have
# an apostrophe in it: the apostrophe opened a quote the shell then looked for
# the end of, and `make apps` stopped on that app with a syntax error rather
# than on anything about the app. Double quotes and not single ones, for the
# same reason.
$(BUILD)/apps/%/guest.i32: $(IMAGE_DEPS)
	@mkdir -p "$(@D)"
	$(PYTHON) -m tools.m32.image "$(call app-binary,$*)" -o "$@" \
	  $(if $(filter $*,$(INTERPRETED_IDS)),--no-verify,)

# The guest binary itself, which no pattern can name because finding it means
# reading the bundle's Info.plist.
$(foreach i,$(BUILDABLE_IDS),$(eval $(BUILD)/apps/$(i)/guest.i32: \
    $(call app-binary,$(i))))

.PHONY: apps
# $(IMAGE) too, though it belongs to no app here: it is what m32run and the
# benchmark are pointed at by hand, and it is the one image nothing a developer
# routinely types rebuilds. An opcode added to ir_opcodes.def renumbers every record
# after it, so a stale one reads as a different instruction stream entirely --
# which cost a measurement session before it was noticed as renumbering rather
# than as a result. With no app for it (need-app) the rest is built, and the
# two images are said not to be.
apps: $(APP_PRODUCTS) $(if $(strip $(APP)),$(IMAGE) $(RECORDED_IMAGE)) $(BUILD)/generated_bridges.checked
	@test "$(SPACED_COUNT)" = 0 || echo "note: $(SPACED_COUNT) bundle(s)\
 under apps/ have a space in the name and are not built here; use make image\
 APP=... for those"
	@test -n "$(strip $(APP))" || echo "note: no app is named for the part\
 primary (private/fixtures.toml), so $(IMAGE) and $(RECORDED_IMAGE) are not made"

# The images' fingerprints, kept with what says which apps they are of -- in
# the private overlay, as the payloads they are built from are not in the
# tree. See tools/image_manifest.py.
.PHONY: image-manifest
image-manifest:
	$(PYTHON) tools/image_manifest.py


# What the installed apps import that nothing here answers.
#
# Kept as a target rather than a note in a report because the answer moves
# every time a bridge is added, and because the honest version of the question
# is not a grep: see tools/census.py, which probes the data symbols on the
# simulator the launcher runs on. Wants a booted simulator with the launcher
# installed.
# Over every bundle in apps/, and writing what it finds into the private
# overlay's docs/gaps/ (tools/census.py, GAPS), which names the apps it was
# run over. That directory is this program's output and used to be a paste of
# it, which went stale in the one
# direction that costs -- opengl-es.txt named thirty-two ES 3.0 entry points
# for two days after all thirty-two were answered. `--simulator` is still there
# for a run against exactly what a phone has staged.
.PHONY: census
census:
	@$(PYTHON) tools/census.py --write apps/*.app

# What the apps' SIMD asks for that the lowering does not answer.
#
# The sibling of the census above, and here for the same reason: an
# instruction ir.py does not lower becomes NEON_TODO and stops the guest
# thread where it stands, so the app draws nothing and the log names exactly
# one encoding. Repairing that one encoding has never converged -- see
# tools/simd_census.py. Reads apps/ directly, so it needs no simulator and no
# launcher.
.PHONY: simd-census
simd-census:
	@$(PYTHON) tools/simd_census.py

# Which GL surface the apps use, and which of it this side answers.
#
# The third of these, and the one with no gaps left at all: 202 GL entry points
# across the 27 apps, all 202 answered. The last thirty-two were one app's
# OpenGL ES 3.0 and are answered now; two more were never GL at all and were
# the pattern's fault. What is left is the kind of gap where a call is answered
# and answered *differently* -- one game's white screen was
# glDisable(GL_LIGHTING) forwarded to a driver that refuses it, and GL errors
# are sticky, so the next caller of glGetError took the blame. See
# tools/gl_census.py.
#
# `--enums` reads the constants each app passes as well, which is the half a
# symbol list cannot show and the half that found GL_LIGHTING. It disassembles
# every binary, so it is slow; the entry-point half is not.
.PHONY: gl-census
gl-census:
	@$(PYTHON) tools/gl_census.py
