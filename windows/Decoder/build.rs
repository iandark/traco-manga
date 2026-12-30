//! Links the libarchive that `prepare.ps1` builds.
use std::env;
use std::path::PathBuf;

fn main() {
    // Cargo reads .cargo/config.toml from the current folder, not from the one of the manifest.
    let features = env::var("CARGO_CFG_TARGET_FEATURE").unwrap_or_default();
    assert!(features.split(',').any(|f| f == "crt-static"), "run cargo in windows/Decoder");
    let architecture = match env::var("CARGO_CFG_TARGET_ARCH").as_deref() {
        Ok("x86_64") => "x64",
        Ok("aarch64") => "arm64",
        other => panic!("unsupported processor: {other:?}"),
    };
    let folder = PathBuf::from(env::var("CARGO_MANIFEST_DIR").unwrap())
        .join("../.build/libraries")
        .join(architecture)
        .join("lib");
    println!("cargo:rerun-if-changed={}", folder.display());
    assert!(folder.is_dir(), "{} not found: run windows/prepare.ps1", folder.display());
    println!("cargo:rustc-link-search=native={}", folder.display());
    for library in ["archive", "lzma", "bz2", "libzs"] {
        println!("cargo:rustc-link-lib=static={library}");
    }
    // What libarchive uses of Windows.
    for library in ["advapi32", "bcrypt"] {
        println!("cargo:rustc-link-lib={library}");
    }
}
