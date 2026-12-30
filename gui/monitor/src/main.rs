//! Upkeep's icon in the notification area.
//!
//! A plain Win32 program that waits for messages. A few times a day it starts
//! `steps\Check-Updates.ps1`, which only looks, and shows a notification when
//! there is something it has not announced before. It never installs anything
//! and runs as the signed-in user; opening Upkeep shows the usual UAC prompt.
//!
//! `--quit`  closes the running monitor and waits for it (installer, self-update)
//! `--check` asks the running monitor to check now (Upkeep, after a run)
#![windows_subsystem = "windows"]

mod state;

#[cfg(windows)]
mod tray;

#[cfg(windows)]
fn main() {
    match std::env::args().nth(1).as_deref() {
        Some("--quit") => tray::quit_running(),
        Some("--check") => tray::ask_running_to_check(),
        _ => tray::run(),
    }
}

#[cfg(not(windows))]
fn main() {}
