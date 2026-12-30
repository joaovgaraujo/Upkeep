//! Turns the notification area icon (`UpkeepMonitor.exe`, gui\monitor) on and
//! off. It is on while its value in the user's Run key exists, so it is per
//! Windows account and shows up on the Startup page like any other program.

#[cfg(windows)]
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use winreg::enums::{HKEY_CURRENT_USER, KEY_READ, KEY_SET_VALUE};
use winreg::RegKey;

const RUN: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
/// Task Manager's and Upkeep's own "off" switch for Run values.
const APPROVED: &str = r"Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run";
const VALUE: &str = "UpkeepMonitor";

/// The monitor shipped with this copy. None in an older zip layout.
pub fn program() -> Option<PathBuf> {
    let exe = std::env::current_exe()
        .ok()?
        .with_file_name("UpkeepMonitor.exe");
    exe.is_file().then_some(exe)
}

/// The first byte of a StartupApproved value is odd when the item is off.
fn is_off(approved: Option<&[u8]>) -> bool {
    approved.and_then(|b| b.first()).is_some_and(|b| b & 1 == 1)
}

pub fn is_on() -> bool {
    if cfg!(test) {
        return false;
    }
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    let runs = hkcu
        .open_subkey_with_flags(RUN, KEY_READ)
        .and_then(|k| k.get_value::<String, _>(VALUE))
        .is_ok();
    let approved = hkcu
        .open_subkey_with_flags(APPROVED, KEY_READ)
        .and_then(|k| k.get_raw_value(VALUE))
        .ok();
    runs && !is_off(approved.as_ref().map(|v| v.bytes.as_slice()))
}

fn config(exe: &Path, language: &str, old: &str) -> String {
    // Keeps what the user may have added by hand (Hours).
    let mut value = serde_json::from_str::<serde_json::Value>(old)
        .ok()
        .filter(serde_json::Value::is_object)
        .unwrap_or_else(|| serde_json::json!({}));
    value["Exe"] = exe.to_string_lossy().into();
    value["UserMode"] = crate::USER_MODE.into();
    value["Language"] = language.into();
    value.to_string()
}

fn write_config(language: &str) -> Result<(), String> {
    let dir = PathBuf::from(std::env::var_os("LOCALAPPDATA").ok_or("LOCALAPPDATA is not set")?)
        .join("Upkeep");
    std::fs::create_dir_all(&dir).map_err(|e| e.to_string())?;
    let path = dir.join("monitor.json");
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let old = std::fs::read_to_string(&path).unwrap_or_default();
    std::fs::write(path, config(&exe, language, &old)).map_err(|e| e.to_string())
}

fn hidden(program: &Path, arg: &str) -> Command {
    let mut cmd = Command::new(program);
    cmd.arg(arg);
    #[cfg(windows)]
    cmd.creation_flags(0x0800_0000); // CREATE_NO_WINDOW
    cmd
}

/// Starts it as the signed-in user. Upkeep runs as administrator and the
/// monitor must not: Explorer, asked to open a program, starts it with its own
/// rights. A second copy ends by itself.
fn start(program: &Path) -> Result<(), String> {
    let result = if crate::USER_MODE {
        Command::new(program).spawn()
    } else {
        Command::new("explorer.exe").arg(program).spawn()
    };
    result.map(|_| ()).map_err(|e| e.to_string())
}

pub fn set(on: bool, language: &str) -> Result<(), String> {
    let program = program().ok_or("UpkeepMonitor.exe is missing next to Upkeep")?;
    let hkcu = RegKey::predef(HKEY_CURRENT_USER);
    if on {
        write_config(language)?;
        let (run, _) = hkcu.create_subkey(RUN).map_err(|e| e.to_string())?;
        run.set_value(VALUE, &format!("\"{}\"", program.display()))
            .map_err(|e| e.to_string())?;
        if let Ok(key) = hkcu.open_subkey_with_flags(APPROVED, KEY_SET_VALUE) {
            let _ = key.delete_value(VALUE);
        }
        start(&program)
    } else {
        if let Ok(run) = hkcu.open_subkey_with_flags(RUN, KEY_SET_VALUE) {
            let _ = run.delete_value(VALUE);
        }
        hidden(&program, "--quit")
            .spawn()
            .map(|_| ())
            .map_err(|e| e.to_string())
    }
}

/// When Upkeep opens: an update of Upkeep closed the monitor, and a portable
/// copy may have moved.
pub fn resume(language: &str) {
    if is_on() {
        let _ = set(true, language);
    }
}

pub fn language_changed(language: &str) {
    if is_on() {
        let _ = write_config(language);
    }
}

/// After an update run, so the icon does not keep showing installed updates.
pub fn check_again() {
    if is_on() {
        if let Some(program) = program() {
            let _ = hidden(&program, "--check").spawn();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn respects_the_startup_switch() {
        assert!(!is_off(None));
        assert!(!is_off(Some(&[2, 0, 0])));
        assert!(is_off(Some(&[3, 0, 0])));
        assert!(!is_off(Some(&[])));
    }

    #[test]
    fn config_keeps_hand_written_hours() {
        let exe = Path::new(r"C:\Program Files\Upkeep\Upkeep.exe");
        for (old, hours) in [
            (r#"{"Hours":12,"Language":"en"}"#, Some(12)),
            ("{oops", None),
        ] {
            let v: serde_json::Value = serde_json::from_str(&config(exe, "pt-BR", old)).unwrap();
            assert_eq!(v["Exe"], r"C:\Program Files\Upkeep\Upkeep.exe");
            assert_eq!(v["Language"], "pt-BR");
            assert_eq!(v["Hours"].as_u64(), hours);
        }
    }
}
