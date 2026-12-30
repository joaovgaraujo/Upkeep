//! The hidden window, the icon and the timer.

use crate::state::{self, CheckResult, Config, State};
use std::cell::RefCell;
use std::io::Read;
use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::mpsc;
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use windows_sys::core::PCWSTR;
use windows_sys::Win32::Foundation::*;
use windows_sys::Win32::Globalization::GetUserDefaultUILanguage;
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Power::{GetSystemPowerStatus, SYSTEM_POWER_STATUS};
use windows_sys::Win32::System::Registry::{RegDeleteKeyValueW, HKEY_CURRENT_USER};
use windows_sys::Win32::System::Threading::*;
use windows_sys::Win32::UI::Shell::*;
use windows_sys::Win32::UI::WindowsAndMessaging::*;

const CLASS: &str = "UpkeepMonitorWindow";
/// Also written by Upkeep (gui\src\monitor.rs) to start it at sign-in.
const RUN_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Run";
const RUN_VALUE: &str = "UpkeepMonitor";

const WM_TRAY: u32 = WM_APP + 1;
const WM_CHECK_DONE: u32 = WM_APP + 2;
const WM_CHECK_NOW: u32 = WM_APP + 3;
/// NIN_SELECT | NINF_KEY, which windows-sys does not define.
const NIN_KEYSELECT: u32 = NIN_SELECT | 1;
const TIMER: usize = 1;
const CMD_OPEN: usize = 1;
const CMD_CHECK: usize = 2;
const CMD_OFF: usize = 3;

/// After sign-in or waking up, leave the PC alone first.
const SETTLE_MS: u32 = 3 * 60 * 1000;
const TICK_MS: u32 = 15 * 60 * 1000;
/// Lets Windows group the wake-up with others.
const TICK_TOLERANCE_MS: u32 = 60 * 1000;
const CHECK_LIMIT: Duration = Duration::from_secs(300);

struct App {
    config: Config,
    state: State,
    dir: PathBuf,
    root: Option<PathBuf>,
    checking: bool,
    /// The user asked for this check, so answer even when nothing is new.
    asked: bool,
    taskbar_created: u32,
}

thread_local! {
    static APP: RefCell<Option<App>> = const { RefCell::new(None) };
}

/// None before start-up, and when Windows calls the window procedure again
/// from inside a call made by `f`.
fn with_app<R>(f: impl FnOnce(&mut App) -> R) -> Option<R> {
    APP.with(|a| a.try_borrow_mut().ok()?.as_mut().map(f))
}

fn wide(text: &str) -> Vec<u16> {
    text.encode_utf16().chain(std::iter::once(0)).collect()
}

/// Copies into a fixed, NUL-terminated field without splitting a character.
fn fill(field: &mut [u16], text: &str) {
    let mut at = 0;
    for c in text.chars() {
        if at + c.len_utf16() >= field.len() {
            break;
        }
        at += c.encode_utf16(&mut field[at..]).len();
    }
    field[at..].fill(0);
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_secs())
}

fn running_window() -> HWND {
    unsafe { FindWindowW(wide(CLASS).as_ptr(), std::ptr::null()) }
}

pub fn quit_running() {
    unsafe {
        let hwnd = running_window();
        if hwnd.is_null() {
            return;
        }
        let mut pid = 0;
        GetWindowThreadProcessId(hwnd, &mut pid);
        let process = OpenProcess(PROCESS_SYNCHRONIZE, 0, pid);
        PostMessageW(hwnd, WM_CLOSE, 0, 0);
        if !process.is_null() {
            WaitForSingleObject(process, 10_000);
            CloseHandle(process);
        }
    }
}

pub fn ask_running_to_check() {
    unsafe {
        let hwnd = running_window();
        if !hwnd.is_null() {
            PostMessageW(hwnd, WM_CHECK_NOW, 0, 0);
        }
    }
}

impl App {
    fn load() -> Option<App> {
        let dir = PathBuf::from(std::env::var_os("LOCALAPPDATA")?).join("Upkeep");
        let exe = std::env::current_exe().ok()?;
        // Next to the .bat when shipped, a few levels below it in a checkout.
        let root = exe
            .ancestors()
            .skip(1)
            .find(|d| d.join("steps").join("Check-Updates.ps1").is_file())
            .map(Path::to_path_buf);
        Some(App {
            config: state::read_json(&dir.join("monitor.json")),
            state: state::read_json(&dir.join("monitor-state.json")),
            dir,
            root,
            checking: false,
            asked: false,
            taskbar_created: 0,
        })
    }

    fn text(&self) -> &'static state::Text {
        let language = self.config.language.to_ascii_lowercase();
        state::text(match language.as_str() {
            // SAFETY: no arguments, no preconditions. 0x16 is Portuguese.
            "" | "system" => unsafe { GetUserDefaultUILanguage() & 0x3ff == 0x16 },
            other => other.starts_with("pt"),
        })
    }

    fn status(&self) -> String {
        let t = self.text();
        if self.checking {
            t.checking.into()
        } else if self.state.last_check == 0 {
            t.never.into()
        } else {
            t.count(self.state.pending.len())
        }
    }

    fn icon_data(&self, hwnd: HWND) -> NOTIFYICONDATAW {
        let mut data = NOTIFYICONDATAW {
            cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
            hWnd: hwnd,
            uID: 1,
            uFlags: NIF_ICON | NIF_MESSAGE | NIF_TIP | NIF_SHOWTIP,
            uCallbackMessage: WM_TRAY,
            ..Default::default()
        };
        let id = if self.state.pending.is_empty() { 1 } else { 2 };
        // SAFETY: LR_SHARED icons belong to the system; nothing to free.
        unsafe {
            data.hIcon = LoadImageW(
                GetModuleHandleW(std::ptr::null()),
                id as PCWSTR,
                IMAGE_ICON,
                GetSystemMetrics(SM_CXSMICON),
                GetSystemMetrics(SM_CYSMICON),
                LR_SHARED,
            );
        }
        fill(&mut data.szTip, &format!("Upkeep: {}", self.status()));
        data
    }

    fn add_icon(&self, hwnd: HWND) -> bool {
        let mut data = self.icon_data(hwnd);
        unsafe {
            // Already there when only the wait for Explorer timed out.
            let ok =
                Shell_NotifyIconW(NIM_ADD, &data) != 0 || Shell_NotifyIconW(NIM_MODIFY, &data) != 0;
            data.Anonymous.uVersion = NOTIFYICON_VERSION_4;
            Shell_NotifyIconW(NIM_SETVERSION, &data);
            ok
        }
    }

    fn refresh_icon(&self, hwnd: HWND) {
        unsafe { Shell_NotifyIconW(NIM_MODIFY, &self.icon_data(hwnd)) };
    }

    fn notify(&self, hwnd: HWND, title: &str, body: &str) {
        let mut data = self.icon_data(hwnd);
        data.uFlags |= NIF_INFO;
        data.dwInfoFlags = NIIF_USER | NIIF_RESPECT_QUIET_TIME;
        fill(&mut data.szInfoTitle, title);
        // An empty text would remove the notification instead of showing it.
        fill(&mut data.szInfo, if body.is_empty() { " " } else { body });
        unsafe { Shell_NotifyIconW(NIM_MODIFY, &data) };
    }

    fn start_check(&mut self, hwnd: HWND, asked: bool) {
        self.asked |= asked;
        if self.checking {
            return;
        }
        let Some(root) = self.root.clone() else {
            return;
        };
        // Upkeep may have changed them since.
        self.config = state::read_json(&self.dir.join("monitor.json"));
        self.checking = true;
        self.refresh_icon(hwnd);
        let user_mode = self.config.user_mode;
        let window = hwnd as usize;
        std::thread::spawn(move || {
            let result = Box::new(run_check(&root, user_mode));
            let raw = Box::into_raw(result);
            // SAFETY: the window takes the box over; if it is gone, take it back.
            unsafe {
                if PostMessageW(window as HWND, WM_CHECK_DONE, 0, raw as LPARAM) == 0 {
                    drop(Box::from_raw(raw));
                }
            }
        });
    }

    fn finish_check(&mut self, hwnd: HWND, result: Result<CheckResult, String>) {
        self.checking = false;
        let asked = std::mem::take(&mut self.asked);
        let fresh = match result {
            // An update is running, or the check failed: the next tick retries.
            Ok(r) if r.status != "busy" => {
                let fresh = self.state.apply(r, now());
                self.state.save(&self.dir.join("monitor-state.json"));
                fresh
            }
            _ => Vec::new(),
        };
        self.refresh_icon(hwnd);
        let t = self.text();
        if !fresh.is_empty() {
            self.notify(hwnd, &t.count(fresh.len()), &t.names(&fresh, 4));
        } else if asked {
            self.notify(hwnd, &self.status(), &t.names(&self.state.pending, 4));
        }
    }

    fn open_upkeep(&self) {
        let beside = self.root.iter().flat_map(|r| {
            ["Upkeep.exe", "Upkeep-NoAdmin.exe"]
                .into_iter()
                .map(|n| r.join(n))
        });
        let Some(exe) = std::iter::once(PathBuf::from(&self.config.exe))
            .chain(beside)
            .find(|p| p.is_file())
        else {
            return;
        };
        // On its own thread: the call lasts as long as the UAC prompt is open.
        std::thread::spawn(move || {
            let file = wide(&exe.to_string_lossy());
            // SAFETY: a NUL-terminated string that outlives the call.
            unsafe {
                ShellExecuteW(
                    std::ptr::null_mut(),
                    std::ptr::null(),
                    file.as_ptr(),
                    std::ptr::null(),
                    std::ptr::null(),
                    SW_SHOWNORMAL,
                );
            }
        });
    }
}

/// Runs the check script hidden and below normal priority.
fn run_check(root: &Path, user_mode: bool) -> Result<CheckResult, String> {
    const FLAGS: u32 = CREATE_NO_WINDOW | BELOW_NORMAL_PRIORITY_CLASS;
    let mut cmd = Command::new("powershell.exe");
    cmd.args([
        "-NoProfile",
        "-NonInteractive",
        "-ExecutionPolicy",
        "Bypass",
        "-File",
    ])
    .arg(root.join("steps").join("Check-Updates.ps1"))
    .args(["-Version", env!("CARGO_PKG_VERSION")])
    .current_dir(std::env::temp_dir())
    .stdin(Stdio::null())
    .stderr(Stdio::null())
    .stdout(Stdio::piped())
    .creation_flags(FLAGS);
    if user_mode {
        cmd.env("UPKEEP_USER_MODE", "1");
    }
    let mut child = cmd.spawn().map_err(|e| e.to_string())?;
    let mut out = child.stdout.take().ok_or("no output")?;
    let (tx, rx) = mpsc::channel();
    std::thread::spawn(move || {
        let mut buf = Vec::new();
        let _ = out.read_to_end(&mut buf);
        let _ = tx.send(buf);
    });
    let output = rx.recv_timeout(CHECK_LIMIT);
    if output.is_err() {
        // The tree: winget would otherwise stay behind.
        let _ = Command::new("taskkill.exe")
            .args(["/T", "/F", "/PID", &child.id().to_string()])
            .creation_flags(CREATE_NO_WINDOW)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
        let _ = child.kill();
    }
    let _ = child.wait();
    state::parse(&String::from_utf8_lossy(&output.map_err(|_| "timed out")?))
}

fn on_battery_saver() -> bool {
    let mut status = SYSTEM_POWER_STATUS::default();
    unsafe { GetSystemPowerStatus(&mut status) != 0 && status.SystemStatusFlag == 1 }
}

fn set_timer(hwnd: HWND, ms: u32) {
    unsafe { SetCoalescableTimer(hwnd, TIMER, ms, None, TICK_TOLERANCE_MS) };
}

unsafe fn show_menu(hwnd: HWND) {
    let Some((t, status, names)) = with_app(|a| {
        let t = a.text();
        (t, a.status(), t.names(&a.state.pending, 10))
    }) else {
        return;
    };
    let menu = CreatePopupMenu();
    let add = |flags: u32, id: usize, label: &str| {
        // "&" would underline the next letter.
        AppendMenuW(menu, flags, id, wide(&label.replace('&', "&&")).as_ptr());
    };
    add(MF_STRING | MF_GRAYED, 0, &status);
    for name in names.lines() {
        add(MF_STRING | MF_GRAYED, 0, &format!("    {name}"));
    }
    AppendMenuW(menu, MF_SEPARATOR, 0, std::ptr::null());
    add(MF_STRING, CMD_OPEN, t.open);
    add(MF_STRING, CMD_CHECK, t.check);
    AppendMenuW(menu, MF_SEPARATOR, 0, std::ptr::null());
    add(MF_STRING, CMD_OFF, t.off);
    SetMenuDefaultItem(menu, CMD_OPEN as u32, 0);

    let mut at = POINT::default();
    GetCursorPos(&mut at);
    // Without this the menu stays open when the user clicks elsewhere.
    SetForegroundWindow(hwnd);
    let chosen = TrackPopupMenuEx(
        menu,
        TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON,
        at.x,
        at.y,
        hwnd,
        std::ptr::null(),
    );
    DestroyMenu(menu);
    match chosen as usize {
        CMD_OPEN => {
            with_app(|a| a.open_upkeep());
        }
        CMD_CHECK => {
            with_app(|a| a.start_check(hwnd, true));
        }
        CMD_OFF => {
            RegDeleteKeyValueW(
                HKEY_CURRENT_USER,
                wide(RUN_KEY).as_ptr(),
                wide(RUN_VALUE).as_ptr(),
            );
            DestroyWindow(hwnd);
        }
        _ => {}
    }
}

unsafe extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        WM_TIMER => {
            set_timer(hwnd, TICK_MS);
            with_app(|a| {
                // Also brings the icon back if Explorer was not ready before.
                a.add_icon(hwnd);
                if a.state.is_due(now(), a.config.hours) && !on_battery_saver() {
                    a.start_check(hwnd, false);
                }
            });
        }
        WM_POWERBROADCAST if wp as u32 == PBT_APMRESUMEAUTOMATIC => set_timer(hwnd, SETTLE_MS),
        WM_TRAY => match (lp & 0xffff) as u32 {
            // Not with the app borrowed: the menu runs its own message loop.
            NIN_SELECT | NIN_KEYSELECT | WM_CONTEXTMENU => show_menu(hwnd),
            NIN_BALLOONUSERCLICK => {
                with_app(|a| a.open_upkeep());
            }
            _ => {}
        },
        WM_CHECK_NOW => {
            with_app(|a| a.start_check(hwnd, false));
        }
        WM_CHECK_DONE => {
            // SAFETY: start_check boxed it for this message only.
            let result = *Box::from_raw(lp as *mut Result<CheckResult, String>);
            with_app(|a| a.finish_check(hwnd, result));
        }
        WM_CLOSE => {
            DestroyWindow(hwnd);
        }
        WM_DESTROY => {
            let data = NOTIFYICONDATAW {
                cbSize: std::mem::size_of::<NOTIFYICONDATAW>() as u32,
                hWnd: hwnd,
                uID: 1,
                ..Default::default()
            };
            Shell_NotifyIconW(NIM_DELETE, &data);
            PostQuitMessage(0);
        }
        _ => {
            // Explorer restarted and lost every icon.
            if msg != 0 && with_app(|a| a.taskbar_created == msg).unwrap_or(false) {
                with_app(|a| a.add_icon(hwnd));
            }
            return DefWindowProcW(hwnd, msg, wp, lp);
        }
    }
    0
}

pub fn run() {
    unsafe {
        // One per session. Kept until the process ends.
        let _mutex = CreateMutexW(std::ptr::null(), 0, wide(r"Local\Upkeep.Monitor").as_ptr());
        if GetLastError() == ERROR_ALREADY_EXISTS {
            return;
        }
        let Some(mut app) = App::load() else {
            return;
        };
        app.taskbar_created = RegisterWindowMessageW(wide("TaskbarCreated").as_ptr());
        APP.with(|a| *a.borrow_mut() = Some(app));

        let class = wide(CLASS);
        let instance = GetModuleHandleW(std::ptr::null());
        let wc = WNDCLASSW {
            lpfnWndProc: Some(wndproc),
            hInstance: instance,
            lpszClassName: class.as_ptr(),
            ..Default::default()
        };
        RegisterClassW(&wc);
        // A hidden top-level window: message-only ones get no broadcasts, so
        // they never hear about Explorer restarting or the PC waking up.
        let hwnd = CreateWindowExW(
            0,
            class.as_ptr(),
            class.as_ptr(),
            0,
            0,
            0,
            0,
            0,
            std::ptr::null_mut(),
            std::ptr::null_mut(),
            instance,
            std::ptr::null(),
        );
        if hwnd.is_null() {
            return;
        }
        // At sign-in Explorer may not have a taskbar yet; the timer retries.
        with_app(|a| a.add_icon(hwnd));
        set_timer(hwnd, SETTLE_MS);

        let mut msg = MSG::default();
        while GetMessageW(&mut msg, std::ptr::null_mut(), 0, 0) > 0 {
            TranslateMessage(&msg);
            DispatchMessageW(&msg);
        }
    }
}
