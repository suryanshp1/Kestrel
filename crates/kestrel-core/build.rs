fn main() {
    #[cfg(target_os = "macos")]
    {
        // Embed an @rpath install name so neither KestrelApp nor kestrel CLI hardcodes a build machine path.
        println!("cargo:rustc-cdylib-link-arg=-Wl,-install_name,@rpath/libkestrel_core.dylib");
    }
}
