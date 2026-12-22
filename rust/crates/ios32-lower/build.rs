//! Where the linker finds capstone for this crate's own tests, and for the tests of a crate that
//! depends on it.
//!
//! Only a search path, on an Apple system: `build/third_party/macos`, where the Makefile builds
//! capstone from its submodule (`make third-party-macos`, which `make rust-check` asks for first).
//! Nothing here names the library: the one static library of the workspace must leave `cs_*`
//! undefined, for the executable that links it to resolve against the capstone it links already --
//! a second copy inside it would define every one of them twice. The name is given where a test
//! binary is the thing being linked, under `cfg(test)`.
//!
//! On Linux, where the workspace is built for its checks alone, the capstone is the one the Python
//! tools use: the binding pip installs (`pip install capstone==5.0.9`) carries the library itself,
//! the same release's decoder, as `capstone/lib/libcapstone.so`. It is found by asking a Python for
//! its `capstone` -- `IOS32_PYTHON`, or `python3` -- and a release other than 5.0.9, or none, stops
//! the build with a message that says so: the lowering is byte for byte what that release answers.
//! The release is the one pip installed, as the package's metadata says it: the binding's own
//! `capstone.__version__` is made of numbers written into its source, which 5.0.9 left at 5.0.7.
//! The library is linked by name into what links this crate, which on Linux is a check; and so that
//! a check finds it when it runs, it is named in `OUT_DIR` as its soname too, which cargo puts on
//! the library path of what it runs (and the run path of this crate's own tests says).

use std::env;
use std::path::{Path, PathBuf};
use std::process::Command;

/// The release the lowering reads, as pip names it.
const CAPSTONE: &str = "5.0.9";

fn main() {
    println!("cargo:rerun-if-changed=build.rs");
    let linux = env::var("CARGO_CFG_TARGET_OS").is_ok_and(|os| os == "linux");
    if !linux {
        if let Ok(dir) = env::var("CARGO_MANIFEST_DIR") {
            println!("cargo:rustc-link-search=native={dir}/../../../build/third_party/macos");
        }
        return;
    }
    // Built on another system for Linux, the crate is only checked -- no Linux test is linked, and
    // that system's capstone is not one a Linux executable could load.
    if !cfg!(target_os = "linux") {
        return;
    }
    let lib = pip_capstone();
    let out = PathBuf::from(env::var("OUT_DIR").expect("cargo sets OUT_DIR"));
    // The library's soname is libcapstone.so.5, which is what a check that links it asks for.
    for name in ["libcapstone.so", "libcapstone.so.5"] {
        let link = out.join(name);
        if link.symlink_metadata().is_ok() {
            std::fs::remove_file(&link).unwrap_or_else(|e| panic!("{}: {e}", link.display()));
        }
        std::os::unix::fs::symlink(&lib, &link).unwrap_or_else(|e| panic!("{}: {e}", link.display()));
    }
    println!("cargo:rerun-if-env-changed=IOS32_PYTHON");
    println!("cargo:rerun-if-changed={}", lib.display());
    println!("cargo:rustc-link-search=native={}", out.display());
    println!("cargo:rustc-link-lib=dylib=capstone");
    println!("cargo:rustc-link-arg=-Wl,-rpath,{}", out.display());
}

/// The libcapstone.so of the pip package `capstone` of the Python that is asked, which is 5.0.9.
fn pip_capstone() -> PathBuf {
    let python = env::var("IOS32_PYTHON").unwrap_or_else(|_| "python3".to_owned());
    let asked = Command::new(&python)
        .args([
            "-c",
            "import capstone, importlib.metadata, os; print(importlib.metadata.version('capstone')); \
             print(os.path.dirname(capstone.__file__))",
        ])
        .output();
    let said = match asked {
        Ok(out) if out.status.success() => String::from_utf8_lossy(&out.stdout).into_owned(),
        Ok(out) => panic!(
            "\n\nios32-lower is checked on Linux against the capstone the Python tools use, and {python} has none:\n\
             {}\nInstall it with `{python} -m pip install capstone=={CAPSTONE}`, or name a Python that has it in \
             IOS32_PYTHON.\n",
            String::from_utf8_lossy(&out.stderr).trim_end()
        ),
        Err(e) => panic!(
            "\n\nios32-lower is checked on Linux against the capstone the Python tools use, and {python} could not \
             be run ({e}). Name a Python with capstone {CAPSTONE} in IOS32_PYTHON.\n"
        ),
    };
    let mut lines = said.lines();
    let (version, package) = (lines.next().unwrap_or(""), lines.next().unwrap_or(""));
    assert!(
        version == CAPSTONE,
        "\n\nios32-lower reads capstone {CAPSTONE}, and the capstone of {python} is {version} ({package}). Install \
         that release with `{python} -m pip install capstone=={CAPSTONE}`.\n"
    );
    let lib = Path::new(package).join("lib/libcapstone.so");
    assert!(
        lib.is_file(),
        "\n\nthe capstone {CAPSTONE} of {python} has no {}: the library is what the checks link.\n",
        lib.display()
    );
    lib
}
