// asInvoker manifest, icons and version resource. As in ../build.rs, no value
// here may contain Windows' installer-detection words ("update", "setup",
// "install", "patch").
#[cfg(windows)]
fn main() {
    use embed_manifest::manifest::{DpiAwareness, ExecutionLevel};
    use embed_manifest::{embed_manifest, new_manifest};

    embed_manifest(
        new_manifest("UpkeepMonitor")
            .requested_execution_level(ExecutionLevel::AsInvoker)
            .dpi_awareness(DpiAwareness::PerMonitorV2),
    )
    .expect("unable to embed manifest file");

    let mut res = winresource::WindowsResource::new();
    res.set_icon_with_id("../assets/upkeep.ico", "1");
    res.set_icon_with_id("assets/pending.ico", "2");
    res.set("ProductName", "Upkeep");
    res.set("FileDescription", "Upkeep monitor");
    res.set("CompanyName", "joaovguedes");
    res.set(
        "LegalCopyright",
        "Copyright (c) 2026 joaovguedes. MIT licensed.",
    );
    res.set("OriginalFilename", "UpkeepMonitor.exe");
    res.set("InternalName", "UpkeepMonitor");
    if let Err(e) = res.compile() {
        // Without its icon resources the monitor would be invisible.
        panic!("winresource failed: {e}");
    }
    println!("cargo:rerun-if-changed=build.rs");
    println!("cargo:rerun-if-changed=assets/pending.ico");
    println!("cargo:rerun-if-changed=../assets/upkeep.ico");
}

#[cfg(not(windows))]
fn main() {}
