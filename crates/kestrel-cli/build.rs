use std::env;
use std::path::{Path, PathBuf};

fn dylib_filename() -> &'static str {
    if cfg!(target_os = "macos") {
        "libkestrel_core.dylib"
    } else if cfg!(target_os = "windows") {
        "kestrel_core.dll"
    } else {
        "libkestrel_core.so"
    }
}

fn find_profile_dir(out_dir: &Path, dylib_name: &str) -> PathBuf {
    // Support both Cargo build-dir layouts:
    // - legacy (v1): <target>/<profile>/build/<pkg>-<hash>/out
    // - new    (v2): <target>/<profile>/build/<pkg>/<hash>/out
    let build_profile_dir = out_dir
        .ancestors()
        .find(|p| p.file_name().is_some_and(|n| n == "build"))
        .and_then(Path::parent)
        .map(Path::to_path_buf)
        .unwrap_or_else(|| {
            panic!(
                "could not locate <target>/<profile> directory from OUT_DIR={}",
                out_dir.display()
            )
        });

    if build_profile_dir.join(dylib_name).exists() {
        return build_profile_dir;
    }

    // Fallback for split CARGO_BUILD_BUILD_DIR / CARGO_TARGET_DIR setups where
    // OUT_DIR lives outside target/<profile> while cdylib artifacts stay in target/<profile>.
    let workspace_root = env::var_os("CARGO_MANIFEST_DIR")
        .map(PathBuf::from)
        .and_then(|dir| dir.ancestors().nth(2).map(Path::to_path_buf));
    let target_root = env::var_os("CARGO_TARGET_DIR")
        .map(PathBuf::from)
        .map(|dir| {
            if dir.is_absolute() {
                dir
            } else if let Some(root) = &workspace_root {
                root.join(dir)
            } else {
                dir
            }
        })
        .or_else(|| workspace_root.map(|root| root.join("target")));

    if let (Some(target_root), Some(profile_name)) = (target_root, build_profile_dir.file_name()) {
        if let Some(target_triple) = env::var_os("TARGET") {
            if build_profile_dir
                .parent()
                .and_then(Path::file_name)
                .is_some_and(|n| n == target_triple.as_os_str())
            {
                let cross_profile_dir = target_root.join(&target_triple).join(profile_name);
                if cross_profile_dir.join(dylib_name).exists() {
                    return cross_profile_dir;
                }
            }
        }

        let candidate = target_root.join(profile_name);
        if candidate.join(dylib_name).exists() {
            return candidate;
        }
    }

    build_profile_dir
}

fn main() {
    let out_dir = PathBuf::from(env::var("OUT_DIR").expect("OUT_DIR"));
    let dylib_name = dylib_filename();
    let profile_dir = find_profile_dir(&out_dir, dylib_name);

    println!("cargo:rustc-link-search=native={}", profile_dir.display());
    println!("cargo:rustc-link-lib=dylib=kestrel_core");

    #[cfg(target_os = "macos")]
    {
        // Shipped bundle layout: Contents/MacOS/kestrel -> Contents/Frameworks/libkestrel_core.dylib
        println!("cargo:rustc-link-arg=-Wl,-rpath,@executable_path/../Frameworks");
        // Local dev / cargo test fallback (stripped from shipped bundle by scripts/build-app.sh)
        println!("cargo:rustc-link-arg=-Wl,-rpath,{}", profile_dir.display());
    }

    println!("cargo:rerun-if-env-changed=CARGO_TARGET_DIR");
    println!(
        "cargo:rerun-if-changed={}",
        profile_dir.join(dylib_name).display()
    );
}
