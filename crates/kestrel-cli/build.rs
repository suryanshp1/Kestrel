use std::env;
use std::path::PathBuf;

fn main() {
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    // OUT_DIR is <target>/<profile>/build/kestrel-cli-<hash>/out
    let profile_dir = out_dir
        .ancestors()
        .nth(3)
        .expect("target/<profile> directory")
        .to_path_buf();

    println!("cargo:rustc-link-search=native={}", profile_dir.display());
    println!("cargo:rustc-link-lib=dylib=kestrel_core");

    #[cfg(target_os = "macos")]
    {
        // Shipped bundle layout: Contents/MacOS/kestrel -> Contents/Frameworks/libkestrel_core.dylib
        println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../Frameworks");
        // Local dev / cargo test fallback (stripped from shipped bundle by scripts/build-app.sh)
        println!("cargo:rustc-link-arg=-Wl,-rpath,{}", profile_dir.display());
    }

    println!("cargo:rerun-if-changed={}", profile_dir.join("libkestrel_core.dylib").display());
}
