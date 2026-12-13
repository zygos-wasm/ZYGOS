use std::env;
use std::path::PathBuf;

fn main() {
    if let Ok(lib_dir) = env::var("ZYGOS_LIB_DIR") {
        println!("cargo:rustc-link-search=native={}", lib_dir);
    }

    if let Ok(manifest_dir) = env::var("CARGO_MANIFEST_DIR") {
        let base = PathBuf::from(manifest_dir);
        for rel in ["../../../zig-out/lib", "../../../zig-out/bin"] {
            let candidate = base.join(rel);
            if candidate.exists() {
                println!("cargo:rustc-link-search=native={}", candidate.display());
            }
        }
    }

    println!("cargo:rustc-link-lib=zygos");
}
