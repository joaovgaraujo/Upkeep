//! Library crate for the UpdateAll Dashboard. Kept separate from the `bin`
//! target (see `main.rs`) so `cargo test` builds a plain lib test harness
//! that does *not* inherit the `requireAdministrator` manifest embedded into
//! the real executable by `build.rs` — that manifest only applies to `[[bin]]`
//! targets, so keeping the actual logic here lets tests run unelevated.

/// Portable user mode: built with the `portable` feature, the exe runs
/// unelevated and the engine (UPKEEP_USER_MODE=1) skips everything that needs
/// administrator rights instead of asking for them.
pub const USER_MODE: bool = cfg!(feature = "portable");

pub mod advice;
pub mod app;
pub mod capture;
pub mod choices;
pub mod drivers;
pub mod engine;
pub mod i18n;
pub mod monitor;
pub mod optimize;
pub mod pins;
pub mod progress;
pub mod reboot;
pub mod self_update;
pub mod session_log;
pub mod settings;
pub mod system;
pub mod theme;
pub mod updates;
